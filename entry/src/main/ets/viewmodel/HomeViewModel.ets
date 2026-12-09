// HomeViewModel：首页数据模型
// 通过 ClashClient（RPC）与内核通信，轮询流量、节点状态

import { ClashClient, ClashClientState, RpcMethod } from 'proxy_core';
import { common } from '@kit.AbilityKit';
import { ProfileRepository, ProfileStoreData } from '../service/ProfileRepository';
import { TrafficSessionService } from '../service/TrafficSessionService';
import { isOwnVpnActive } from '../service/VpnNetworkStatus';
import { VpnPresence } from '../service/VpnPresence';

/** 首页状态 */
export interface HomeState {
  /** 是否已连接 */
  connected: boolean;
  /** 连接中 */
  connecting: boolean;
  checking?: boolean;
  /** 上行速率（B/s） */
  up: number;
  /** 下行速率（B/s） */
  down: number;
  /** 总上行（B） */
  upTotal: number;
  /** 总下行（B） */
  downTotal: number;
  /** 当前节点名 */
  currentNode: string;
  /** 当前配置名 */
  currentProfile: string;
  /** 内核版本 */
  version: string;
}

/** 隧道状态响应 */
interface TunnelResponse {
  running: boolean;
}

interface VersionResponse {
  version: string;
}

interface ProxiesResponse {
  proxies?: Record<string, ProxyStatus>;
}

interface ProxyStatus {
  name: string;
  now?: string;
  all?: string[];
  type: string;
}

export class HomeViewModel {
  private client: ClashClient;
  private service: TrafficSessionService = TrafficSessionService.getInstance();
  private timer: number = -1;
  private repository: ProfileRepository | null = null;
  private context: common.Context | null = null;
  private presence: VpnPresence = new VpnPresence();
  private refreshPromise: Promise<void> | null = null;
  private lastState: HomeState = {
    connected: false, connecting: false,
    up: 0, down: 0, upTotal: 0, downTotal: 0,
    currentNode: '', currentProfile: '', version: ''
  };

  /** 状态监听回调 */
  onStateChange: ((state: HomeState) => void) | null = null;

  constructor() {
    this.client = ClashClient.getInstance();
  }

  /** 启动轮询（流量数字唯一来源是共享会话服务，与流量页同源） */
  start(context: common.Context): void {
    if (this.timer >= 0) return;
    this.context = context;
    this.repository = new ProfileRepository(context);
    this.service.start(context);
    this.refreshTraffic();
    this.timer = setInterval(() => {
      this.refreshTraffic();
    }, 1000);
  }

  /** 由连接按钮触发的立即刷新。 */
  async refreshNow(): Promise<void> {
    await this.refreshTraffic();
  }

  /** 停止轮询（只减会话服务引用计数，不丢会话） */
  stop(): void {
    if (this.timer >= 0) {
      clearInterval(this.timer);
      this.timer = -1;
      this.service.stop();
    }
  }

  /** 刷新实时流量 */
  private async refreshTraffic(): Promise<void> {
    if (this.refreshPromise) {
      return this.refreshPromise;
    }
    this.refreshPromise = this.performRefresh();
    try {
      await this.refreshPromise;
    } finally {
      this.refreshPromise = null;
    }
  }

  private async performRefresh(): Promise<void> {
    const currentProfile = await this.currentProfileName();
    const systemVpnActive = await isOwnVpnActive();
    let coreRunning: boolean | null = null;
    try {
      // 网卡已经不存在且控制通道尚未连上时，不为仪表刷新反复尝试打开 Socket。
      if (systemVpnActive !== false && this.client.getState() !== ClashClientState.Connected && this.context) {
        await this.client.connect(this.context);
      }
      if (this.client.getState() === ClashClientState.Connected) {
        const raw = await this.client.request(RpcMethod.QueryTunnelState, ['core-only'], 1800);
        const tunnel = JSON.parse(raw) as TunnelResponse;
        coreRunning = typeof tunnel.running === 'boolean' ? tunnel.running : null;
      }
    } catch (_) {
      console.warn('[HomeViewModel] VPN 控制通道本轮未响应');
    }
    const connected = this.presence.update(systemVpnActive, coreRunning);
    if (!connected) {
      this.emitDisconnected(currentProfile, this.presence.isChecking());
      return;
    }
    this.emit({
      connected: true, connecting: false, checking: this.presence.isChecking(),
      up: this.lastState.up, down: this.lastState.down,
      upTotal: this.lastState.upTotal, downTotal: this.lastState.downTotal,
      currentNode: this.lastState.currentNode, currentProfile,
      version: this.lastState.version
    });
    if (systemVpnActive === false || coreRunning !== true) {
      return;
    }
    try {
      const versionRaw = await this.client.request(RpcMethod.GetVersion);
      const proxiesRaw = await this.client.request(RpcMethod.QueryProxyGroup);
      const version = JSON.parse(versionRaw) as VersionResponse;
      const proxies = JSON.parse(proxiesRaw) as ProxiesResponse;
      const currentNode = this.findCurrentNode(proxies);
      // 流量数字唯一来源：共享会话服务（会话总量，与流量页同源、同会话、同基线）。
      // 服务尚未完成首轮刷新时沿用上次值，避免连接瞬间闪零。
      const session = this.service.currentState();
      const up: number = session.connected ? session.up : this.lastState.up;
      const down: number = session.connected ? session.down : this.lastState.down;
      const upTotal: number = session.connected ? session.sessionUp : this.lastState.upTotal;
      const downTotal: number = session.connected ? session.sessionDown : this.lastState.downTotal;
      this.emit({
        connected: true,
        connecting: false,
        up,
        down,
        upTotal,
        downTotal,
        currentNode,
        currentProfile,
        version: version.version
      });
    } catch (e) {
      console.warn('[HomeViewModel] 流量或节点信息暂不可用: ' + (e as Error).message);
    }
  }

  private emitDisconnected(currentProfile: string, checking: boolean): void {
    this.emit({
      connected: false, connecting: false, checking,
      up: 0, down: 0, upTotal: 0, downTotal: 0,
      currentNode: '', currentProfile, version: ''
    });
  }

  private emit(state: HomeState): void {
    this.lastState = state;
    this.onStateChange?.(state);
  }

  private findCurrentNode(response: ProxiesResponse): string {
    const proxyMap = response.proxies ?? response as Record<string, ProxyStatus>;
    const groups = Object.values(proxyMap).filter((proxy: ProxyStatus) =>
      proxy.name !== 'GLOBAL' && proxy.now !== undefined);
    const referenced: Set<string> = new Set();
    groups.forEach((proxy: ProxyStatus) => {
      proxy.all?.forEach((name: string) => referenced.add(name));
    });
    const root = groups.find((proxy: ProxyStatus) => !referenced.has(proxy.name)) ?? groups[0];
    if (root?.now) {
      return this.resolveNode(proxyMap, root.now, new Set());
    }
    return proxyMap['GLOBAL']?.now ?? '';
  }

  private resolveNode(proxyMap: Record<string, ProxyStatus>, name: string, visited: Set<string>): string {
    if (visited.has(name)) {
      return name;
    }
    visited.add(name);
    const proxy = proxyMap[name];
    return proxy?.now ? this.resolveNode(proxyMap, proxy.now, visited) : name;
  }

  private async currentProfileName(): Promise<string> {
    if (!this.repository) {
      return '';
    }
    try {
      const store: ProfileStoreData = await this.repository.list();
      const profile = store.profiles.find(item => item.uid === store.current);
      return profile?.name ?? '';
    } catch (error) {
      console.warn('[HomeViewModel] 读取当前配置名失败: ' + (error as Error).message);
      return '';
    }
  }
}
