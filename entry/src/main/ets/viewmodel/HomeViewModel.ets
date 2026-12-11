// HomeViewModel：首页数据模型
// 通过 ClashClient（RPC）与内核通信，轮询流量、节点状态

import { ClashClient, ClashClientState, RpcMethod } from 'proxy_core';
import { common } from '@kit.AbilityKit';
import { ProfileRepository, ProfileStoreData } from '../service/ProfileRepository';
import { TrafficSessionService } from '../service/TrafficSessionService';
import { isOwnVpnActive } from '../service/VpnNetworkStatus';
import { VpnPresence } from '../service/VpnPresence';

/** 代理/节点信息查询节流间隔：首页每秒刷新仪表，但版本/代理组不需要每秒查。 */
export const HOME_PROXY_INFO_INTERVAL_MS: number = 5000;
/** 当前配置名读取节流间隔：配置索引是文件 IO，不跟 1s 轮询。 */
export const HOME_PROFILE_NAME_INTERVAL_MS: number = 5000;

/**
 * 节流判断：距离上次刷新不足 interval 时返回 false，避免高频重复请求。
 * lastAt<=0 表示从未刷新；系统时间回拨（now<lastAt）时允许刷新一次以重建基线。
 */
export function shouldRefreshThrottled(now: number, lastAt: number, intervalMs: number): boolean {
  if (lastAt <= 0) {
    return true;
  }
  if (now < lastAt) {
    return true;
  }
  return now - lastAt >= intervalMs;
}

/** 新值为空时保留上一次的非空值（失败/瞬时空数据不得覆盖有效展示）。 */
export function keepLastNonEmpty(previous: string, next: string): string {
  return next.length > 0 ? next : previous;
}

/** 首页节点/版本信息快照。 */
export interface ProxyInfoSnapshot {
  currentNode: string;
  version: string;
}

/**
 * 首页节点/版本信息缓存：查询失败或内核暂时返回空节点时保留上次值，
 * 只标记 stale/错误，避免首页在网络抖动时把节点名闪成空。
 */
export class ProxyInfoCache {
  private current: ProxyInfoSnapshot = { currentNode: '', version: '' };
  private lastSuccessAt: number = 0;
  private error: string = '';
  private stale: boolean = false;

  snapshot(): ProxyInfoSnapshot {
    return this.current;
  }

  isStale(): boolean {
    return this.stale;
  }

  lastError(): string {
    return this.error;
  }

  successAt(): number {
    return this.lastSuccessAt;
  }

  applySuccess(currentNode: string, version: string, now: number): void {
    const nextNode = keepLastNonEmpty(this.current.currentNode, currentNode);
    const nextVersion = keepLastNonEmpty(this.current.version, version);
    // 内核已连接但暂时拿不到节点（配置刚加载/代理组未就绪）时保留上次节点并标记 stale。
    this.stale = currentNode.length === 0 && nextNode.length > 0;
    this.current = { currentNode: nextNode, version: nextVersion };
    this.lastSuccessAt = now;
    this.error = '';
  }

  applyFailure(message: string): void {
    // 失败保留上次数据，只标记 stale/错误；绝不能清空成未连接/无节点。
    this.error = message;
    this.stale = true;
  }

  reset(): void {
    this.current = { currentNode: '', version: '' };
    this.lastSuccessAt = 0;
    this.error = '';
    this.stale = false;
  }
}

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
  /** 节点/版本是否为上次成功结果（本次查询失败或内核暂空）。HomePage 可使用，忽略也不影响旧契约。 */
  proxyStale?: boolean;
  /** 最近一次节点/版本刷新错误（成功时为空）。 */
  proxyError?: string;
}

/** 隧道状态响应 */
interface TunnelResponse {
  running: boolean;
}

interface VersionResponse {
  version: string;
}

interface ProxiesResponse {
  mode?: string;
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
  /** 节点/版本缓存与节流时间戳：失败保留旧数据，成功才更新。 */
  private infoCache: ProxyInfoCache = new ProxyInfoCache();
  private lastProxyInfoAt: number = 0;
  /** 当前配置名缓存与节流时间戳：读取失败保留上次名字。 */
  private lastProfileName: string = '';
  private lastProfileNameAt: number = 0;
  /** 由连接按钮触发的强制刷新：本次立即查询，不受节流限制。 */
  private forceRefresh: boolean = false;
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

  /**
   * 由连接按钮触发的立即刷新：绕过节流查询一次节点/版本/配置名。
   * 若刚好有刷新在飞，强制标记会保留到下一轮（最多 1s）而不是并发打两遍 RPC。
   */
  async refreshNow(): Promise<void> {
    this.forceRefresh = true;
    await this.refreshTraffic();
  }

  /** 手动断开已获系统确认：废弃旧轮询并立即对齐首页。 */
  confirmStopped(): void {
    this.observationEpoch++;
    this.presence.update(false, false);
    this.lastProxyInfoAt = 0;
    this.emitDisconnected(this.lastState.currentProfile, false);
  }

  /** 停止轮询（只减会话服务引用计数，不丢会话） */
  stop(): void {
    if (this.timer >= 0) {
      clearInterval(this.timer);
      this.timer = -1;
      this.forceRefresh = false;
      this.service.stop();
    }
  }

  /** 刷新实时流量 */
  private async refreshTraffic(): Promise<void> {
    if (this.refreshPromise) {
      return this.refreshPromise;
    }
    const force = this.forceRefresh;
    this.forceRefresh = false;
    this.refreshPromise = this.performRefresh(force);
    try {
      await this.refreshPromise;
    } finally {
      this.refreshPromise = null;
    }
  }

  private observationEpoch: number = 0;

  private async performRefresh(force: boolean): Promise<void> {
    const epoch = this.observationEpoch;
    const now = Date.now();
    const currentProfile = await this.currentProfileName(now, force);
    const systemVpnActive = await isOwnVpnActive();
    if (epoch !== this.observationEpoch) return;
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
    if (epoch !== this.observationEpoch) return;
    const connected = this.presence.update(systemVpnActive, coreRunning);
    if (!connected) {
      // 重连后立刻允许查询一次节点，不等节流窗口。
      this.lastProxyInfoAt = 0;
      this.emitDisconnected(currentProfile, this.presence.isChecking());
      return;
    }
    if (systemVpnActive !== false && coreRunning === true) {
      // 版本/代理组查询 5s 一次；失败保留缓存并标记 stale。
      await this.refreshProxyInfo(now, force);
    }
    if (epoch !== this.observationEpoch) return;
    this.emitConnected(currentProfile, this.presence.isChecking());
  }

  /** 查询节点/版本（带节流）：失败只标记 stale，不清空上次数据。 */
  private async refreshProxyInfo(now: number, force: boolean): Promise<void> {
    if (!force && !shouldRefreshThrottled(now, this.lastProxyInfoAt, HOME_PROXY_INFO_INTERVAL_MS)) {
      return;
    }
    this.lastProxyInfoAt = now;
    try {
      const versionRaw = await this.client.request(RpcMethod.GetVersion);
      const proxiesRaw = await this.client.request(RpcMethod.QueryProxyGroup);
      const version = JSON.parse(versionRaw) as VersionResponse;
      const proxies = JSON.parse(proxiesRaw) as ProxiesResponse;
      const currentNode = this.findCurrentNode(proxies);
      this.infoCache.applySuccess(currentNode, version.version, now);
    } catch (e) {
      console.warn('[HomeViewModel] 节点/版本信息暂不可用: ' + (e as Error).message);
      this.infoCache.applyFailure((e as Error).message);
    }
  }

  private emitConnected(currentProfile: string, checking: boolean): void {
    const info = this.infoCache.snapshot();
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
      checking,
      up,
      down,
      upTotal,
      downTotal,
      currentNode: info.currentNode,
      currentProfile,
      version: info.version,
      proxyStale: this.infoCache.isStale(),
      proxyError: this.infoCache.lastError()
    });
  }

  private emitDisconnected(currentProfile: string, checking: boolean): void {
    this.emit({
      connected: false, connecting: false, checking,
      up: 0, down: 0, upTotal: 0, downTotal: 0,
      currentNode: '', currentProfile, version: '',
      proxyStale: false, proxyError: ''
    });
  }

  private emit(state: HomeState): void {
    this.lastState = state;
    this.onStateChange?.(state);
  }

  private findCurrentNode(response: ProxiesResponse): string {
    const proxyMap = response.proxies ?? response as Record<string, ProxyStatus>;
    if (response.mode === 'direct') {
      return 'DIRECT';
    }
    if (response.mode === 'global') {
      const selected = proxyMap['GLOBAL']?.now ?? '';
      return selected ? this.resolveNode(proxyMap, selected, new Set()) : '';
    }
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

  /** 读取当前配置名（带节流）：失败保留上次名字，成功才更新。 */
  private async currentProfileName(now: number, force: boolean): Promise<string> {
    if (!this.repository) {
      return this.lastProfileName;
    }
    if (!force && !shouldRefreshThrottled(now, this.lastProfileNameAt, HOME_PROFILE_NAME_INTERVAL_MS)) {
      return this.lastProfileName;
    }
    this.lastProfileNameAt = now;
    try {
      const store: ProfileStoreData = await this.repository.list();
      const profile = store.profiles.find(item => item.uid === store.current);
      const name = profile?.name ?? '';
      // 成功读文件时以文件为准（确实没有配置就显示空）；失败才保留上次。
      this.lastProfileName = name;
      return name;
    } catch (error) {
      console.warn('[HomeViewModel] 读取当前配置名失败: ' + (error as Error).message);
      return this.lastProfileName;
    }
  }
}
