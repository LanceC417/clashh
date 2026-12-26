// DesktopCoreService：通过真实 LocalSocket RPC 管理两种接入方式；UI 不直接操作内核或持久化网络设置。
import { common } from '@kit.AbilityKit';
import { preferences } from '@kit.ArkData';
import { ClashClient, ClashClientState, RpcMethod, RpcResult, ConnectionInfo, Proxy, ProxyGroup, isProxyGroup } from 'proxy_core';
import { ensureCoreProfile, resetWarmUp } from '../service/CoreSession';
import { VpnControlService } from '../service/VpnControlService';
import { isOwnVpnActive } from '../service/VpnNetworkStatus';
import { ProfileRepository } from '../service/ProfileRepository';
import { RuntimeCoreSettings, loadRuntimeSettings } from '../service/RuntimeSettings';
import { errorText } from './DesktopKit';
import { detachDesktopLocalCoreClient, isDesktopLocalHostSuspended, reattachRunningTun, releaseDesktopLocalHostForTun, resumeDesktopLocalHostAfterTun } from './DesktopLocalHost';

export type DesktopPhase = 'unconfigured' | 'disconnected' | 'checking' | 'connecting' | 'connected' | 'disconnecting' | 'error';
export type DesktopAccessKind = 'tun' | 'local';

export interface DesktopCoreSnapshot {
  phase: DesktopPhase;
  kind: string;
  profileId: string;
  profileName: string;
  mode: string;
  port: number;
  startedAt: number;
  error: string;
  up: number;
  down: number;
  sessionUp: number;
  sessionDown: number;
  connections: number;
  /** 活动连接实际出口的汇总；无证据为空，多出口使用明确的汇总标记。 */
  currentNode: string;
  /** 用户在当前模式下实际选中的节点/策略（来自内核 QueryProxyGroup），不随活动连接增删而漂移。 */
  selectedRoute: string;
  /** 所有策略组选择及加载代际；用于让旧探测结果失效，不是实际出口。 */
  routeSignature?: string;
  version: string;
  memory: number;
  activeConnections: ConnectionInfo[];
  connectionsFailed?: boolean;
  rateUpHistory: number[];
  rateDownHistory: number[];
  lastSampleAt: number;
}

interface TunnelStatePayload {
  running?: boolean;
  profileId?: string;
  localRunning?: boolean;
  localStartedAt?: number;
  localMixedPort?: number;
  configRevision?: number;
}

interface LocalProxyReply {
  status?: string;
  running?: boolean;
  profileId?: string;
  startedAt?: number;
  mixedPort?: number;
  listenAddress?: string;
}

interface RatePayload { up?: number; down?: number; }
interface ConnectionsPayload { uploadTotal?: number; downloadTotal?: number; connections?: ConnectionInfo[] | null; }
interface ProxyPayload { mode?: string; proxies?: Record<string, Proxy>; matchTarget?: string; }
interface VersionPayload { version?: string; }
interface MemoryPayload { memory?: number; heapInuse?: number; inuse?: number; }

export const MULTIPLE_ACTIVE_EGRESSES: string = '__multiple_active_egresses__';

/** 不从 GLOBAL 或所选策略推测实际流量；只有每条连接的叶子链才是证据。 */
export function activeEgressSummary(active: ConnectionInfo[]): string {
  const exits: string[] = [];
  let unknown = false;
  for (const item of active) {
    const leaf = item.chains && item.chains.length > 0 ? item.chains[0] : '';
    if (typeof leaf !== 'string' || leaf.trim().length === 0) { unknown = true; continue; }
    if (!exits.includes(leaf)) exits.push(leaf);
  }
  if (exits.length > 1 || (exits.length > 0 && unknown)) return MULTIPLE_ACTIVE_EGRESSES;
  return exits.length === 1 ? exits[0] : '';
}

export function selectedRouteOf(mode: string, matchTarget: string, map: Record<string, Proxy>): string {
  if (mode === 'direct') return 'DIRECT';
  let name = mode === 'global' ? 'GLOBAL' : matchTarget;
  if (name.length === 0) return '';
  const visited: string[] = [];
  for (let depth = 0; depth < 32; depth++) {
    if (visited.includes(name)) return '';
    visited.push(name);
    const entry = map[name];
    if (entry === undefined) return name === 'DIRECT' || name === 'REJECT' ? name : '';
    if (!entry.now || entry.now.length === 0) return name;
    name = entry.now;
  }
  return '';
}

export function proxySelectionSignature(mode: string, revision: number, map: Record<string, Proxy>): string {
  const values = Object.keys(map).sort().filter((name: string): boolean => typeof map[name].now === 'string')
    .map((name: string): string => JSON.stringify([name, map[name].now]));
  return JSON.stringify([mode, revision, values]);
}

const HISTORY_CAPACITY = 36;
const TUN_HANDOFF_RELEASE_TIMEOUT_MS = 6000;
const TUN_HANDOFF_RELEASE_RETRY_MS = 100;

function sleep(ms: number): Promise<void> {
  return new Promise<void>((resolve: () => void) => { setTimeout(resolve, ms); });
}

function initialSnapshot(): DesktopCoreSnapshot {
  return {
    phase: 'disconnected', kind: '', profileId: '', profileName: '', mode: '', port: 0, startedAt: 0, error: '',
    up: 0, down: 0, sessionUp: 0, sessionDown: 0, connections: 0, currentNode: '', selectedRoute: '', version: '', memory: 0,
    activeConnections: [], rateUpHistory: [], rateDownHistory: [], lastSampleAt: 0
  };
}

/** 事务旧值必须真实读取；不能采用运行时读取失败时的默认值进行回滚。 */
export async function readDesktopNetworkSettings(context: common.Context): Promise<RuntimeCoreSettings> {
  try {
    const store = await preferences.getPreferences(context, { name: 'clashh_settings' });
    const mixedPort = Number(await store.get('mixedPort', 7890));
    const dns = String(await store.get('dns', ''));
    const mode = String(await store.get('mode', ''));
    const domesticDirect = Boolean(await store.get('domesticDirect', true));
    const mtu = Number(await store.get('desktopMtu', 1400));
    if (!Number.isInteger(mixedPort) || mixedPort < 1024 || mixedPort > 65535 ||
      !Number.isInteger(mtu) || mtu < 1280 || mtu > 1500 ||
      (mode !== '' && mode !== 'rule' && mode !== 'global' && mode !== 'direct')) throw new Error('DESKTOP_SETTINGS_INVALID_BASELINE');
    return { mixedPort: mixedPort, dns: dns, mode: mode, domesticDirect: domesticDirect, mtu: mtu };
  } catch (error) {
    throw error as Error;
  }
}

/** 原子写入共享的运行时设置（显式网络设置，不是移动端外观偏好）。 */
export async function saveDesktopNetworkSettings(context: common.Context, data: RuntimeCoreSettings): Promise<void> {
  try {
    if (!Number.isInteger(data.mixedPort) || data.mixedPort < 1024 || data.mixedPort > 65535) {
      throw new Error('PORT_RANGE');
    }
    const checkedMtu = data.mtu ?? 1400;
    if (!Number.isInteger(checkedMtu) || checkedMtu < 1280 || checkedMtu > 1500) throw new Error('DESKTOP_MTU_RANGE');
    const mode = data.mode === 'rule' || data.mode === 'global' || data.mode === 'direct' ? data.mode : '';
    const store = await preferences.getPreferences(context, { name: 'clashh_settings' });
    await store.put('mixedPort', data.mixedPort);
    await store.put('dns', data.dns.trim());
    await store.put('mode', mode);
    await store.put('domesticDirect', data.domesticDirect);
    await store.put('desktopMtu', checkedMtu);
    await store.flush();
  } catch (error) {
    throw error as Error;
  }
}

/** 连续这么多次状态查询失败才判定连接异常；偶发超时不丢弃已确认的会话与流量基线。 */
const STATE_FAILURE_LIMIT: number = 3;

export class DesktopCoreService {
  private static shared: DesktopCoreService | null = null;
  private snapshot: DesktopCoreSnapshot = initialSnapshot();
  private listeners: Set<(state: DesktopCoreSnapshot) => void> = new Set();
  private logListeners: Set<(result: RpcResult) => void> = new Set();
  private context: common.UIAbilityContext | null = null;
  private client: ClashClient = ClashClient.getInstance();
  private timer: number = -1;
  private polling: boolean = false;
  private disposed: boolean = false;
  private ticks: number = 0;
  private sawTotals: boolean = false;
  private prevRawUp: number = 0;
  private prevRawDown: number = 0;
  /** 内核可能仍有回环监听，或本地启停结果尚未得到确认。只有正面证据才能清零。 */
  private localListenerMayBeActive: boolean = false;
  /** TUN 启动被调用过，或 TUN 仍可能占用 VPN 扩展：必须先确认它已释放，桌面本地宿主才能重建。 */
  private tunHandoffPending: boolean = false;
  /** 最近一次 TUN 停止已被 VpnControlService 正面确认；用于失败重试时区分「再停 TUN」和「只补做 warm 清理」。 */
  private tunStopConfirmed: boolean = false;
  private rateSamplesUp: number[] = [];
  private rateSamplesDown: number[] = [];
  private refreshSequence: number = 0;
  private stateFailures: number = 0;
  private stateEpoch: number = 0;
  /** 会话代际：每次 init 递增。延迟清理（onDestroy）必须只在代际未变时生效。 */
  private sessionGeneration: number = 0;
  private rpcMessageBridge: ((result: RpcResult) => void) | null = null;

  static getInstance(): DesktopCoreService {
    if (DesktopCoreService.shared === null) DesktopCoreService.shared = new DesktopCoreService();
    return DesktopCoreService.shared;
  }

  state(): DesktopCoreSnapshot { return this.snapshot; }

  subscribe(listener: (state: DesktopCoreSnapshot) => void): void {
    this.listeners.add(listener);
    listener(this.snapshot);
  }

  unsubscribe(listener: (state: DesktopCoreSnapshot) => void): void {
    this.listeners.delete(listener);
  }

  subscribeLogs(listener: (result: RpcResult) => void): void {
    this.logListeners.add(listener);
    if (this.rpcMessageBridge === null) {
      this.rpcMessageBridge = (result: RpcResult): void => {
        this.logListeners.forEach((fn: (result: RpcResult) => void) => { fn(result); });
      };
      this.client.onMessage(this.rpcMessageBridge);
    }
  }

  unsubscribeLogs(listener: (result: RpcResult) => void): void {
    this.logListeners.delete(listener);
  }

  // 与账本通过能力注入关联，避免核心/账本模块循环依赖。
  private beforeDisconnect: (() => Promise<void>) | null = null;
  private finalizingDisconnect: boolean = false;
  setFinalTrafficSample(hook: (() => Promise<void>) | null): void { this.beforeDisconnect = hook; }

  private async captureFinalTraffic(): Promise<void> {
    const hook = this.beforeDisconnect;
    if (hook === null || this.snapshot.phase !== 'connected') return;
    this.finalizingDisconnect = true;
    let timer: number = -1;
    try {
      // 核心关闭不能无限等待统计；仍保持真实 connected 状态供最后一次采样对账。
      await Promise.race([hook(), new Promise<void>((resolve): void => { timer = setTimeout(resolve, 4000); })]);
    } catch (_) { /* 统计失败不阻止用户断开。账本服务保留真实错误状态。 */ }
    finally { if (timer !== -1) clearTimeout(timer); this.finalizingDisconnect = false; }
  }

  isBusy(): boolean {
    return this.finalizingDisconnect || this.snapshot.phase === 'connecting' || this.snapshot.phase === 'disconnecting';
  }

  /**
   * 备份恢复的离线门禁：本地代理没有系统 VPN 网卡/持久意图，必须额外询问真实内核状态。
   * 操作进行中、已连接或 RPC 无法确认时一律拒绝；已发起本地监听却丢失控制通道时，
   * 即使界面已显示断开/出错也不能推断监听已停止，只有内核明确报告两种接入均未运行才放行。
   */
  async assertOfflineForRestore(): Promise<void> {
    if (this.isBusy() || this.snapshot.phase === 'connected' || isDesktopLocalHostSuspended() || this.tunHandoffPending) {
      throw new Error('backup_requires_offline');
    }
    if (this.client.getState() !== ClashClientState.Connected) {
      if (this.localListenerMayBeActive) throw new Error('backup_requires_offline');
      return;
    }
    let tunnel: TunnelStatePayload;
    try {
      const raw = await this.client.request(RpcMethod.QueryTunnelState, [], 2000);
      const parsed: Object | null = JSON.parse(raw) as Object | null;
      if (parsed === null || typeof parsed !== 'object') throw new Error('backup_requires_offline');
      tunnel = parsed as TunnelStatePayload;
    } catch (_) {
      throw new Error('backup_requires_offline');
    }
    // 缺字段、非布尔值或任一接入未明确停止，都不能当成离线证据。
    if (tunnel.localRunning !== false || tunnel.running !== false) throw new Error('backup_requires_offline');
    this.localListenerMayBeActive = false;
  }

  currentGeneration(): number { return this.sessionGeneration; }

  init(context: common.UIAbilityContext): void {
    this.sessionGeneration++;
    this.disposed = false;
    this.context = context;
    if (this.timer === -1) {
      this.timer = setInterval(() => { void this.tick(); }, 1000);
    }
    void this.tick();
  }

  /** expectedGeneration >= 0 时只在代际未变时生效；旧会话的延迟清理不得销毁已重新 init 的新会话。 */
  dispose(expectedGeneration: number = -1): void {
    if (expectedGeneration >= 0 && expectedGeneration !== this.sessionGeneration) return;
    this.disposed = true;
    this.stateEpoch++;
    if (this.timer !== -1) { clearInterval(this.timer); this.timer = -1; }
    if (this.rpcMessageBridge !== null) {
      this.client.offMessage(this.rpcMessageBridge);
      this.rpcMessageBridge = null;
    }
    this.logListeners.clear();
    // 退出时向真实内核请求停掉本机监听器，再释放客户端控制通道。
    void this.releaseForExit();
  }

  private async releaseForExit(): Promise<void> {
    try {
      if (this.client.getState() === ClashClientState.Connected && this.localListenerMayBeActive) {
        await this.client.request(RpcMethod.StopLocalProxy, [], 2000);
        this.localListenerMayBeActive = false;
      }
    } catch (_) {}
    detachDesktopLocalCoreClient();
  }

  private publish(next: DesktopCoreSnapshot): void {
    this.snapshot = next;
    this.listeners.forEach((fn: (state: DesktopCoreSnapshot) => void) => { fn(next); });
  }

  private patch(patch: Partial<DesktopCoreSnapshot>): void {
    if (patch.phase === 'connecting' || patch.phase === 'disconnecting') this.stateEpoch++;
    const next: DesktopCoreSnapshot = {
      phase: patch.phase !== undefined ? patch.phase : this.snapshot.phase,
      kind: patch.kind !== undefined ? patch.kind : this.snapshot.kind,
      profileId: patch.profileId !== undefined ? patch.profileId : this.snapshot.profileId,
      profileName: patch.profileName !== undefined ? patch.profileName : this.snapshot.profileName,
      mode: patch.mode !== undefined ? patch.mode : this.snapshot.mode,
      port: patch.port !== undefined ? patch.port : this.snapshot.port,
      startedAt: patch.startedAt !== undefined ? patch.startedAt : this.snapshot.startedAt,
      error: patch.error !== undefined ? patch.error : this.snapshot.error,
      up: patch.up !== undefined ? patch.up : this.snapshot.up,
      down: patch.down !== undefined ? patch.down : this.snapshot.down,
      sessionUp: patch.sessionUp !== undefined ? patch.sessionUp : this.snapshot.sessionUp,
      sessionDown: patch.sessionDown !== undefined ? patch.sessionDown : this.snapshot.sessionDown,
      connections: patch.connections !== undefined ? patch.connections : this.snapshot.connections,
      currentNode: patch.currentNode !== undefined ? patch.currentNode : this.snapshot.currentNode,
      selectedRoute: patch.selectedRoute !== undefined ? patch.selectedRoute : this.snapshot.selectedRoute,
      routeSignature: patch.routeSignature !== undefined ? patch.routeSignature : (patch.selectedRoute === '' ? '' : this.snapshot.routeSignature),
      version: patch.version !== undefined ? patch.version : this.snapshot.version,
      memory: patch.memory !== undefined ? patch.memory : this.snapshot.memory,
      connectionsFailed: patch.connectionsFailed ?? (patch.activeConnections !== undefined ? false : this.snapshot.connectionsFailed),
      activeConnections: patch.activeConnections !== undefined ? patch.activeConnections : this.snapshot.activeConnections,
      rateUpHistory: patch.rateUpHistory !== undefined ? patch.rateUpHistory : this.snapshot.rateUpHistory,
      rateDownHistory: patch.rateDownHistory !== undefined ? patch.rateDownHistory : this.snapshot.rateDownHistory,
      lastSampleAt: patch.lastSampleAt !== undefined ? patch.lastSampleAt : this.snapshot.lastSampleAt
    };
    this.publish(next);
  }

  private resetSessionCounters(): void {
    this.stateFailures = 0;
    this.sawTotals = false;
    this.prevRawUp = 0;
    this.prevRawDown = 0;
    this.rateSamplesUp = [];
    this.rateSamplesDown = [];
  }

  private requireContext(): common.UIAbilityContext {
    if (this.context === null) throw new Error('DESKTOP_NOT_ATTACHED');
    return this.context;
  }

  private async currentProfileName(profileId: string = ''): Promise<string> {
    if (this.context === null) return '';
    try {
      const store = await new ProfileRepository(this.context).list();
      const current = store.profiles.find((p) => p.uid === (profileId || store.current));
      return current ? current.name : store.current;
    } catch (_) { return ''; }
  }

  /** 真实应用用户选择的运行时设置；启动本地代理或重连前调用。 */
  async applyDesktopSettings(settings: RuntimeCoreSettings, reloadRunning: boolean = false): Promise<void> {
    const ctx = this.requireContext();
    if (this.isBusy()) throw new Error('DESKTOP_BUSY');
    const current = this.snapshot;
    if (current.phase === 'connected' && current.kind === 'local') {
      // 已运行的回环代理不能静默换配；要求用户先断开，由 UI 给出二次确认。
      throw new Error('DESKTOP_DISCONNECT_FIRST');
    }
    if (!Number.isInteger(settings.mixedPort) || settings.mixedPort < 1024 || settings.mixedPort > 65535) throw new Error('PORT_RANGE');
    const needsReload = reloadRunning && current.phase === 'connected' && current.kind === 'tun';
    let coreAttempted = false;
    this.patch({ phase: 'connecting', error: '' });
    let previous: RuntimeCoreSettings;
    try {
      previous = await readDesktopNetworkSettings(ctx);
      if (current.phase === 'connected' && current.kind === 'tun' && (previous.mtu ?? 1400) !== (settings.mtu ?? 1400)) throw new Error('DESKTOP_MTU_RECONNECT_REQUIRED');
    } catch (error) {
      this.patch({ phase: current.phase, error: current.error });
      throw error as Error;
    }
    try {
      await saveDesktopNetworkSettings(ctx, settings);
      if (needsReload) {
        coreAttempted = true;
        await this.client.request(RpcMethod.SetOptionState, [JSON.stringify(settings), false], 30000);
        await this.refreshOnce();
        if (this.snapshot.phase !== 'connected') throw new Error('DESKTOP_RELOAD_NOT_CONFIRMED');
      } else {
        this.patch({ phase: current.phase, error: current.error });
      }
    } catch (e) {
      let detail = errorText(e);
      let restored = true;
      try { await saveDesktopNetworkSettings(ctx, previous); } catch (rollbackError) {
        restored = false;
        detail += ' / preferences rollback: ' + errorText(rollbackError);
      }
      if (coreAttempted) {
        try {
          await this.client.request(RpcMethod.SetOptionState, [JSON.stringify(previous), false], 30000);
          await this.refreshOnce();
          if (this.snapshot.phase !== 'connected') throw new Error('DESKTOP_ROLLBACK_NOT_CONFIRMED');
        } catch (rollbackError) {
          restored = false;
          detail += ' / core rollback: ' + errorText(rollbackError);
        }
      }
      if (!restored) {
        this.patch({ phase: 'error', error: 'DESKTOP_SETTINGS_ROLLBACK_FAILED: ' + detail });
        throw new Error('DESKTOP_SETTINGS_ROLLBACK_FAILED: ' + detail);
      }
      if (!coreAttempted) this.patch({ phase: current.phase, error: current.error });
      throw new Error('DESKTOP_SETTINGS_RESTORED: ' + detail);
    }
  }

  async connectLocal(): Promise<void> {
    if (this.isBusy() || this.snapshot.phase === 'connected') return;
    if (VpnControlService.isConnecting()) { this.patch({ phase: 'error', error: 'VPN_BUSY' }); return; }
    let ctx: common.UIAbilityContext;
    try { ctx = this.requireContext(); } catch (e) { this.patch({ phase: 'error', error: errorText(e) }); return; }
    this.patch({ phase: 'connecting', kind: 'local', error: '', port: 0, startedAt: 0 });
    if (this.tunHandoffPending || isDesktopLocalHostSuspended()) {
      try {
        await this.releaseTunForHandoff(ctx, '桌面本地代理启动前释放旧 TUN');
      } catch (e) {
        this.patch({ phase: 'error', kind: 'tun', port: 0, error: errorText(e), up: 0, down: 0 });
        return;
      }
    }
    try {
      const store = await new ProfileRepository(ctx).list();
      if (!store.current || !store.profiles.some((profile) => profile.uid === store.current)) {
        this.patch({ phase: 'unconfigured', kind: '', profileId: '', profileName: '', error: '' });
        return;
      }
      const current = store.profiles.find((p) => p.uid === store.current);
      const profileName = current ? current.name : store.current;
      if (this.snapshot.profileId !== store.current) this.resetSessionCounters();
      this.patch({ profileId: store.current, profileName: profileName });
      await ensureCoreProfile(ctx, store.current, true);
      const settings = await loadRuntimeSettings(ctx);
      const options: Record<string, Object> = {
        'mode': settings.mode.length > 0 ? settings.mode : 'rule',
        'mixedPort': settings.mixedPort,
        'domesticDirect': settings.domesticDirect,
        'mtu': settings.mtu ?? 1400
      };
      if (settings.dns.length > 0) options['dns'] = settings.dns;
      await this.client.request(RpcMethod.SetOptionState, [JSON.stringify(options), false], 30000);
      // 从发起启动起，必须由停止成功或内核的未运行状态正面销账；RPC 断开不等于监听已停止。
      this.localListenerMayBeActive = true;
      const raw = await this.client.request(RpcMethod.StartLocalProxy, [], 30000);
      const reply = JSON.parse(raw) as LocalProxyReply;
      if (reply.running !== true || reply.mixedPort === undefined || reply.mixedPort <= 0) {
        throw new Error('LOCAL_NOT_CONFIRMED');
      }
      if (reply.profileId !== store.current) throw new Error('LOCAL_PROFILE_MISMATCH');
      this.resetSessionCounters();
      this.patch({ phase: 'connected', kind: 'local', port: reply.mixedPort, startedAt: reply.startedAt ?? Date.now(),
        profileId: store.current, profileName: profileName, error: '', up: 0, down: 0, sessionUp: 0, sessionDown: 0,
        connections: 0, activeConnections: [], currentNode: '', selectedRoute: '', rateUpHistory: [], rateDownHistory: [] });
      await this.refreshOnce();
    } catch (e) {
      try {
        await this.client.request(RpcMethod.StopLocalProxy, [], 3000);
        this.localListenerMayBeActive = false;
      } catch (_) { /* 未获停止确认，保留不确定标记，备份门禁继续拒绝。 */ }
      detachDesktopLocalCoreClient();
      resetWarmUp();
      this.patch({ phase: 'error', kind: 'local', port: 0, error: errorText(e), up: 0, down: 0 });
    }
  }

  async connectTun(): Promise<void> {
    if (this.isBusy() || this.snapshot.phase === 'connected') return;
    if (VpnControlService.isConnecting()) { this.patch({ phase: 'error', kind: 'tun', error: 'VPN_BUSY' }); return; }
    let ctx: common.UIAbilityContext;
    try { ctx = this.requireContext(); } catch (e) { this.patch({ phase: 'error', error: errorText(e) }); return; }
    this.patch({ phase: 'connecting', kind: 'tun', error: '', port: 0, startedAt: 0 });
    if (this.tunHandoffPending || isDesktopLocalHostSuspended()) {
      try {
        await this.releaseTunForHandoff(ctx, '重新连接 TUN 前释放旧会话');
      } catch (e) {
        this.patch({ phase: 'error', kind: 'tun', port: 0, error: errorText(e), up: 0, down: 0 });
        return;
      }
    }
    let tunStartAttempted: boolean = false;
    try {
      const store = await new ProfileRepository(ctx).list();
      if (!store.current || !store.profiles.some((profile) => profile.uid === store.current)) {
        this.patch({ phase: 'unconfigured', kind: '', profileId: '', profileName: '', error: '' });
        return;
      }
      const current = store.profiles.find((p) => p.uid === store.current);
      if (this.snapshot.profileId !== store.current) this.resetSessionCounters();
      const profileName = current ? current.name : store.current;
      this.patch({ profileId: store.current, profileName: profileName });
      // VPN 扩展与 UI 自托管 RPC 共用同一个 socket 路径。仅当旧 server 已关闭并解除绑定、
      // 且所有排队中的 UI 预览连接都已结束后，才允许启动扩展；释放失败必须留在错误态。
      await releaseDesktopLocalHostForTun();
      // UI 宿主已确认停服并解除绑定，旧的本地回环启停不确定性随宿主一起销账。
      this.localListenerMayBeActive = false;
      // 只有真实连接意图已写入的流程才取得回滚责任；恢复互斥/租约忙等前置拒绝不能据此去 stop 别的会话。
      await VpnControlService.start(ctx, false, false, () => {
        tunStartAttempted = true;
        this.tunHandoffPending = true;
        this.tunStopConfirmed = false;
      });
      const raw = await this.client.request(RpcMethod.QueryTunnelState, [], 5000);
      const tunnel = JSON.parse(raw) as TunnelStatePayload;
      if (tunnel.running !== true) throw new Error('TUN_NOT_CONFIRMED');
      this.resetSessionCounters();
      this.patch({ phase: 'connected', kind: 'tun', port: 0, startedAt: Date.now(), profileId: tunnel.profileId ?? store.current,
        profileName: profileName, error: '', up: 0, down: 0, sessionUp: 0, sessionDown: 0, connections: 0,
        activeConnections: [], currentNode: '', selectedRoute: '', rateUpHistory: [], rateDownHistory: [] });
      await this.refreshOnce();
    } catch (e) {
      let message = errorText(e);
      if (tunStartAttempted) {
        try {
          await this.releaseTunForHandoff(ctx, '桌面 TUN 启动失败回滚');
        } catch (cleanupError) {
          // 保留原始启动错误，同时明确回滚尚未确认；挂起状态不因界面进入 error 而解除。
          message = message + '（TUN 回滚未确认: ' + errorText(cleanupError) + '）';
        }
      } else if (!resumeDesktopLocalHostAfterTun()) {
        // 未写入连接意图的前置拒绝不会占用扩展；补回被本次失败预备关闭的本地宿主所有权。
        message = message + '（本地宿主恢复未确认）';
      }
      this.patch({ phase: 'error', kind: 'tun', port: 0, error: message, up: 0, down: 0 });
    }
  }

  async disconnect(): Promise<void> {
    if (this.isBusy()) return;
    let ctx: common.UIAbilityContext;
    try { ctx = this.requireContext(); } catch (e) { this.patch({ phase: 'error', error: errorText(e) }); return; }
    const kind = this.snapshot.kind;
    const phase = this.snapshot.phase;
    if (phase !== 'connected' && !(phase === 'error' && kind.length > 0)) {
      if (phase === 'error') this.patch({ phase: 'disconnected', kind: '', error: '' });
      return;
    }
    await this.captureFinalTraffic();
    this.patch({ phase: 'disconnecting', error: '', up: 0, down: 0 });
    try {
      if (kind === 'tun') {
        await this.releaseTunForHandoff(ctx, '桌面断开 TUN');
      } else if (this.tunHandoffPending || isDesktopLocalHostSuspended()) {
        await this.releaseTunForHandoff(ctx, '桌面断开前清理 TUN 交接');
      } else {
        try {
          const stopped = JSON.parse(await this.client.request(RpcMethod.StopLocalProxy, [], 8000)) as LocalProxyReply;
          if (stopped.running !== false) throw new Error('DESKTOP_LOCAL_STOP_NOT_CONFIRMED');
          this.localListenerMayBeActive = false;
        } catch (_) {
          throw new Error('DESKTOP_LOCAL_STOP_NOT_CONFIRMED');
        }
        detachDesktopLocalCoreClient();
        resetWarmUp();
      }
      this.resetSessionCounters();
      this.patch({ phase: 'disconnected', kind: '', port: 0, startedAt: 0, connections: 0, activeConnections: [],
        currentNode: '', selectedRoute: '', rateUpHistory: [], rateDownHistory: [], error: '' });
    } catch (e) {
      this.patch({ phase: 'error', error: errorText(e) });
    }
  }

  /**
   * 释放 TUN 并对齐 UI 进程的交接状态；返回即代表扩展已确认退出、warm RPC 已断开、UI 宿主可重建。
   * 任何一步未确认都抛错，界面不得据此显示「已断开本地成功切换」。
   */
  private async finishTunCleanupForLocal(ctx: common.UIAbilityContext, reason: string): Promise<void> {
    await releaseDesktopLocalHostForTun();
    // UI 宿主释放已成功；只要交接尚未完成，suspended/pending 仍会挡住备份恢复。
    this.localListenerMayBeActive = false;
    if (this.tunHandoffPending) {
      let released: boolean = false;
      const deadline: number = Date.now() + TUN_HANDOFF_RELEASE_TIMEOUT_MS;
      while (Date.now() < deadline) {
        // normal stop 仅在系统 VPN 已停后保留 20s warm 扩展；这里主动取消 timer 并确认扩展退出，不能等自动回收。
        released = await VpnControlService.releaseWarmCore(ctx, reason);
        if (released) break;
        await sleep(TUN_HANDOFF_RELEASE_RETRY_MS);
      }
      if (!released) throw new Error('TUN_CLEANUP_PENDING');
    }
    if (!resumeDesktopLocalHostAfterTun()) throw new Error('LOCAL_HOST_RELEASE_PENDING');
    this.tunHandoffPending = false;
    this.tunStopConfirmed = false;
  }

  /** 连接/切换/断开共用：需要时先让真实 stop 正面确认 TUN 已停，再完成 warm/UI 宿主回收。 */
  private async releaseTunForHandoff(ctx: common.UIAbilityContext, reason: string): Promise<void> {
    if (!this.tunHandoffPending && isDesktopLocalHostSuspended()) {
      const active = await isOwnVpnActive();
      if (active === null) throw new Error('DESKTOP_VPN_STATE_UNKNOWN');
      if (active) { this.tunHandoffPending = true; this.tunStopConfirmed = false; }
    }
    if (this.tunHandoffPending && !this.tunStopConfirmed) {
      const result = await VpnControlService.stop(ctx);
      if (!result.confirmed) {
        throw new Error(result.warnings.length > 0 ? result.warnings.join('; ') : 'DISCONNECT_NOT_CONFIRMED');
      }
      this.tunStopConfirmed = true;
    }
    await this.finishTunCleanupForLocal(ctx, reason);
  }

  /** 切换接入方式：先确认旧会话释放，再由真实启动流程确认新会话。 */
  async switchTo(kind: string): Promise<void> {
    if (this.isBusy()) return;
    if (this.snapshot.phase === 'connected') {
      if (this.snapshot.kind === kind) return;
      await this.disconnect();
      const phaseAfterDisconnect: string = this.snapshot.phase;
      if (phaseAfterDisconnect !== 'disconnected') return;
    }
    if (kind === 'local') await this.connectLocal(); else await this.connectTun();
  }

  private async refreshIdleProfile(): Promise<void> {
    if (this.context === null || (this.snapshot.phase !== 'disconnected' && this.snapshot.phase !== 'unconfigured')) return;
    try {
      const store = await new ProfileRepository(this.context).list();
      if (this.snapshot.phase !== 'disconnected' && this.snapshot.phase !== 'unconfigured') return;
      const selected = store.profiles.find((profile) => profile.uid === store.current);
      const uid = selected ? selected.uid : '';
      const name = selected ? selected.name : '';
      const phase: DesktopPhase = selected ? 'disconnected' : 'unconfigured';
      if (uid !== this.snapshot.profileId || name !== this.snapshot.profileName || phase !== this.snapshot.phase) {
        this.patch({ phase: phase, profileId: uid, profileName: name, error: '' });
      }
    } catch (_) { /* 读取失败不是无配置证据。 */ }
  }

  async tick(): Promise<void> {
    if (this.disposed) return;
    if (this.polling) return;
    this.polling = true;
    try {
      if (this.snapshot.phase === 'connecting' || this.snapshot.phase === 'disconnecting') return;
      if (this.client.getState() !== ClashClientState.Connected) {
        if (this.snapshot.phase === 'connected') {
          this.patch({ phase: 'error', error: 'DESKTOP_CORE_CHANNEL_LOST', up: 0, down: 0, connections: 0,
            activeConnections: [], currentNode: '', selectedRoute: '', rateUpHistory: [], rateDownHistory: [] });
        }
        // 空闲时保持真实断开态，不自动拉起内核或系统 VPN；仅接回已在运行的 VPN，并同步当前仓库选中的配置名称。
        if (this.ticks % 5 === 0) {
          if (await this.reattachTun()) {
            await this.refreshOnce();
            return;
          }
          await this.refreshIdleProfile();
        }
        this.ticks++;
        return;
      }
      await this.refreshOnce();
    } finally {
      this.polling = false;
    }
  }

  private async reattachTun(): Promise<boolean> {
    const context = this.context;
    if (context === null) return false;
    const epoch = this.stateEpoch;
    const stillWanted = (): boolean => !this.disposed && epoch === this.stateEpoch && !VpnControlService.isConnecting();
    if (!stillWanted()) return false;
    return await reattachRunningTun(this.client, context, stillWanted);
  }

  async refreshOnce(): Promise<void> {
    if (this.client.getState() !== ClashClientState.Connected || this.disposed) return;
    const epoch = this.stateEpoch;
    const sequence = ++this.refreshSequence;
    try {
      const tunnelRaw = await this.client.request(RpcMethod.QueryTunnelState, [], 2500);
      if (this.disposed || epoch !== this.stateEpoch || sequence !== this.refreshSequence) return;
      const tunnel = JSON.parse(tunnelRaw) as TunnelStatePayload;
      if (tunnel === null || typeof tunnel !== 'object' || typeof tunnel.running !== 'boolean' || typeof tunnel.localRunning !== 'boolean') throw new Error('DESKTOP_TUNNEL_STATE_INVALID');
      this.stateFailures = 0;
      const localActive = tunnel.localRunning === true;
      const tunActive = tunnel.running === true;
      if (!localActive && !tunActive) {
        this.localListenerMayBeActive = false;
        if (this.snapshot.phase === 'connected') {
          this.patch({ phase: 'disconnected', kind: '', port: 0, startedAt: 0, up: 0, down: 0, connections: 0,
            activeConnections: [], currentNode: '', selectedRoute: '', rateUpHistory: [], rateDownHistory: [] });
          this.resetSessionCounters();
        }
        await this.refreshIdleProfile();
        return;
      }
      const kind = tunActive ? 'tun' : 'local';
      if (localActive) this.localListenerMayBeActive = true;
      // UI 重建/重新附着观察到的 TUN 也必须取得停止责任，不能依赖本进程曾经 start。
      if (tunActive) { this.tunHandoffPending = true; this.tunStopConfirmed = false; }
      const profileId = tunnel.profileId && tunnel.profileId.length > 0 ? tunnel.profileId : this.snapshot.profileId;
      const profileName = profileId === this.snapshot.profileId && this.snapshot.profileName.length > 0
        ? this.snapshot.profileName : await this.currentProfileName(profileId);
      const startedAt = kind === 'local' ? (tunnel.localStartedAt ?? this.snapshot.startedAt)
        : (this.snapshot.kind === 'tun' && this.snapshot.profileId === profileId ? this.snapshot.startedAt || Date.now() : Date.now());
      const port = kind === 'local' ? (tunnel.localMixedPort ?? this.snapshot.port) : 0;
      if (this.snapshot.profileId !== profileId || this.snapshot.kind !== kind) this.resetSessionCounters();
      // Attach rejection handlers immediately: a slow earlier RPC must not leave later rejected promises unhandled.
      const ratePromise = this.client.request(RpcMethod.QueryTrafficNow, [], 1800).catch((): string => 'null');
      const connPromise = this.client.request(RpcMethod.QueryConnections, [], 3000).catch((): string => 'null');
      const proxyPromise = this.client.request(RpcMethod.QueryProxyGroup, [], 3000).catch((): string => 'null');
      let up = 0;
      let down = 0;
      try {
        const rate = JSON.parse(await ratePromise) as RatePayload;
        up = typeof rate.up === 'number' && Number.isFinite(rate.up) && rate.up >= 0 ? rate.up : 0;
        down = typeof rate.down === 'number' && Number.isFinite(rate.down) && rate.down >= 0 ? rate.down : 0;
      } catch (_) {}
      let sessionUp = this.snapshot.sessionUp;
      let sessionDown = this.snapshot.sessionDown;
      let active: ConnectionInfo[] = [];
      let connectionsFailed = true;
      let currentNode = '';
      let mode = this.snapshot.mode;
      let selectedRoute = this.snapshot.selectedRoute;
      let routeSignature = this.snapshot.routeSignature ?? '';
      try {
        const connectionRaw = await connPromise;
        if (this.disposed || epoch !== this.stateEpoch || sequence !== this.refreshSequence) return;
        const payload = JSON.parse(connectionRaw) as ConnectionsPayload;
        if (payload.connections !== null && !Array.isArray(payload.connections)) throw new Error('INVALID_CONNECTION_LIST');
        const rawUp = typeof payload.uploadTotal === 'number' && Number.isFinite(payload.uploadTotal) && payload.uploadTotal >= 0 ? payload.uploadTotal : this.prevRawUp;
        const rawDown = typeof payload.downloadTotal === 'number' && Number.isFinite(payload.downloadTotal) && payload.downloadTotal >= 0 ? payload.downloadTotal : this.prevRawDown;
        if (!this.sawTotals) {
          this.sawTotals = true; this.prevRawUp = rawUp; this.prevRawDown = rawDown;
        } else {
          if (rawUp >= this.prevRawUp) sessionUp += rawUp - this.prevRawUp;
          if (rawDown >= this.prevRawDown) sessionDown += rawDown - this.prevRawDown;
          this.prevRawUp = rawUp; this.prevRawDown = rawDown;
        }
        active = payload.connections ?? [];
        currentNode = activeEgressSummary(active);
        connectionsFailed = false;
      } catch (_) {
        // Keep the last list only within this session. Stale rows are not live egress evidence.
        if (this.snapshot.kind === kind && this.snapshot.profileId === profileId && this.snapshot.startedAt === startedAt) {
          active = this.snapshot.activeConnections;
        }
      }
      try {
        const payload = JSON.parse(await proxyPromise) as ProxyPayload;
        mode = payload.mode ?? mode;
        const map: Record<string, Proxy> = payload.proxies ?? (payload as Record<string, Proxy>);
        const matched = selectedRouteOf(mode, payload.matchTarget ?? '', map);
        // 明确的规则/直连目标不回落至无关 GLOBAL；查询失败才保留上次确认值。
        selectedRoute = matched;
        routeSignature = proxySelectionSignature(mode, tunnel.configRevision ?? 0, map);
      } catch (_) {}
      if (this.disposed || epoch !== this.stateEpoch || sequence !== this.refreshSequence) return;
      this.rateSamplesUp.push(up); this.rateSamplesDown.push(down);
      if (this.rateSamplesUp.length > HISTORY_CAPACITY) this.rateSamplesUp.shift();
      if (this.rateSamplesDown.length > HISTORY_CAPACITY) this.rateSamplesDown.shift();
      let version = this.snapshot.version;
      let memory = this.snapshot.memory;
      if (version.length === 0 || this.ticks % 20 === 0) {
        try {
          const v = JSON.parse(await this.client.request(RpcMethod.GetVersion, [], 1500)) as VersionPayload;
          version = v.version ?? version;
        } catch (_) {}
      }
      if (this.ticks % 5 === 0) {
        try {
          const rawMem = await this.client.request(RpcMethod.GetMemory, [], 1500);
          const m = JSON.parse(rawMem) as MemoryPayload;
          // 原生 getMemory 的 inuse 单位为 MiB；页面格式化的是字节。
          if (typeof m.inuse === 'number' && Number.isFinite(m.inuse) && m.inuse >= 0) {
            memory = Math.round(m.inuse * 1024 * 1024);
          } else {
            memory = m.memory ?? m.heapInuse ?? memory;
          }
        } catch (_) {}
      }
      if (this.disposed || epoch !== this.stateEpoch || sequence !== this.refreshSequence) return;
      this.ticks++;
      this.patch({ phase: 'connected', kind: kind, profileId: profileId, profileName: profileName, mode: mode,
        port: port, startedAt: startedAt, error: '', up: up, down: down, sessionUp: sessionUp, sessionDown: sessionDown,
        connectionsFailed: connectionsFailed,
        connections: active.length, currentNode: currentNode, selectedRoute: selectedRoute, routeSignature: routeSignature, version: version, memory: memory, activeConnections: active,
        rateUpHistory: this.rateSamplesUp.slice(), rateDownHistory: this.rateSamplesDown.slice(), lastSampleAt: Date.now() });
    } catch (e) {
      if (this.disposed || epoch !== this.stateEpoch || sequence !== this.refreshSequence) return;
      this.stateFailures++;
      if (this.snapshot.phase === 'connected' && this.stateFailures >= STATE_FAILURE_LIMIT) {
        this.patch({ phase: 'error', error: errorText(e), up: 0, down: 0, connections: 0, activeConnections: [], currentNode: '', selectedRoute: '' });
      }
    }
  }
}

export const desktopCore: DesktopCoreService = DesktopCoreService.getInstance();
