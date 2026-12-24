import { bindExtensionTextLanguage } from '../desktop/DesktopTextLanguage';
import { waitForNetworkEvidence } from '../service/VpnPresence';
// ClashVpnAbility：系统 VPN 扩展与 mihomo 内核的宿主进程。

import { VpnExtensionAbility, socket, vpnExtension } from '@kit.NetworkKit';
import { Want, common } from '@kit.AbilityKit';
import { deviceInfo } from '@kit.BasicServicesKit';
import { applyDesktopRuleOverride, validDesktopRuleOverride } from '../utils/DesktopRuleOverride';
import { applyDesktopConfigOverride, validDesktopConfigOverride } from '../utils/DesktopConfigOverride';
import { fileIo } from '@kit.CoreFileKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { sanitizeSubscriptionConfig } from '../utils/ConfigSanitizer';
import { parseProfileCached } from '../service/ProfileCache';
import {
  defaultDnsConfig, defaultTunConfig, normalizeSnifferConfig, withDefaults
} from '../utils/ConfigDefaults';
import { VpnMutationQueue } from '../service/VpnMutationQueue';
import { isOwnVpnActive } from '../service/VpnNetworkStatus';
import { pushVpnGoneToForms } from '../service/CardDisconnectPush';
import { applyDomesticDirectRules } from '../service/DomesticDirectRules';
import { parseRuntimeProxySnapshot, resolveGlobalExit } from '../service/GlobalExitPolicy';
import { MonthlyTrafficRecorder, MonthlyTrafficSnapshot, TrafficCounters } from '../service/MonthlyTrafficRecorder';
import {
  AppState,
  I18n,
  SocketProxyService,
  ClashVpnService,
  RpcMethod,
  RpcRequest,
  RpcResult,
  SESSION_ANCHOR_VERSION,
  SessionAnchor
} from 'proxy_core';
// Go NAPI 在 InitializeModule 阶段动态生成导出表。命名空间导入避免 ArkTS
// 在模块实例化时提前校验动态导出名，导致整个 VPN 扩展加载失败。
import * as Native from 'libflclash.so';

const initClash: (homeDir: string) => boolean = Native.initClash;
const installSocketProtection: (callback: (id: number, fd: number) => void) => boolean = Native.installSocketProtection;
const pauseSocketProtection: (vpnGone: boolean) => void = Native.pauseSocketProtection;
const completeSocketProtection: (id: number, confirmed: boolean) => void = Native.completeSocketProtection;
const startTun: (fd: number) => boolean = Native.startTun;
const getTunStartupStatus: () => string = Native.getTunStartupStatus;
const getTunDiagnostics: () => string = Native.getTunDiagnostics;
const stopTun: () => void = Native.stopTun;
const startListener: () => boolean | string = Native.startListener;
const stopListener: () => void = Native.stopListener;
const validateConfig: (params: string) => Promise<string> = Native.validateConfig;
const updateConfig: (params: string) => Promise<string> = Native.updateConfig;
const getTraffic: () => string = Native.getTraffic;
const getTotalTraffic: () => string = Native.getTotalTraffic;
const resetTraffic: () => void = Native.resetTraffic;
const getProxies: () => string = Native.getProxies;
const changeProxy: (params: string) => Promise<string> = Native.changeProxy;
const asyncTestDelay: (params: string) => Promise<string> = Native.asyncTestDelay;
const getConnections: () => string = Native.getConnections;
const closeConnections: () => boolean = Native.closeConnections;
const closeConnection: (connectionId: string) => boolean = Native.closeConnection;
const getExternalProviders: () => string = Native.getExternalProviders;
const getVpnOptions: () => string = Native.getVpnOptions;
const getVersion: () => string = Native.getVersion;
const getMemory: () => Promise<string> = Native.getMemory;
const getRequestList: () => string = Native.getRequestList;
const clearRequestList: () => void = Native.clearRequestList;
const updateDns: (dnsList: string) => Promise<void> = Native.updateDns;
const startLog: () => void = Native.startLog;
const stopLog: () => void = Native.stopLog;
const drainLogs: (maxItems?: number, maxBytes?: number) => string = Native.drainLogs;
const updateProvider: (name: string) => Promise<void> = Native.updateProvider;

console.info('[NativeBridge] NAPI 导出数量: ' + Object.keys(Native).length.toString());

const TAG = 'ClashVpnAbility';
// Mihomo warns that HTTP test URLs may be intercepted or fail repeated HEAD requests.
const DEFAULT_TEST_URL = 'https://www.gstatic.com/generate_204';

interface ChangeProxyRequest {
  'group-name': string;
  'proxy-name': string;
}

interface DelayRequest {
  'proxy-name': string;
  timeout: number;
  'test-url': string;
}

/** 内核连接总量计数（getConnections 同瞬 payload 的子集，会话锚点用）。 */
interface ConnectionsCounter {
  uploadTotal?: number;
  downloadTotal?: number;
}

interface TrafficAccountingSample {
  connections: string;
  monthly: MonthlyTrafficSnapshot;
  anchor: SessionAnchor | null;
}

interface TunnelStateResponse {
  running: boolean;
  /** 内核当前已应用的配置 ID，空串表示尚未加载。UI 用它避免重复 Load。 */
  profileId: string;
  /** 当前已应用的运行参数签名（mode + mixedPort + domesticDirect），变了才需要重载配置。 */
  optionsSig: string;
  /** 仅本机代理监听器（无 TUN）的运行态；与虚拟网卡 running 分开报告。 */
  localRunning?: boolean;
  localStartedAt?: number;
  localMixedPort?: number;
  configRevision?: number;
}

interface LocalProxyStateResponse {
  status: string;
  running: boolean;
  profileId: string;
  startedAt: number;
  mixedPort: number;
  listenAddress: string;
}

/** 影响配置内容的运行参数签名：只包含 loadProfile 会合并进配置的字段。 */
function optionsSignature(state: OptionState): string {
  return JSON.stringify([state.mode ?? '', state.mixedPort ?? 0, state.domesticDirect !== false, state.mtu ?? 1400]);
}

/** QueryProxyGroup 响应：ClashBox 内核返回裸代理表，这里包装出真实模式。 */
interface ProxiesEnvelope {
  profileCacheKey: string;
  matchTarget: string;
  proxies: Record<string, Object>;
  mode: string;
}

interface CoreVersionResponse {
  version: string;
}

interface RuntimeResponse {
  milliseconds: number;
}

interface OptionState {
  mode?: string;
  mixedPort?: number;
  dns?: string;
  /** 规则模式下是否补国内直连规则；undefined 视为开启。 */
  domesticDirect?: boolean;
  /** 仅电脑端；VPN 网卡与内核保持一致，运行时不得热修改。 */
  mtu?: number;
}

interface ConfigExtendedParams {
  'is-patch': boolean;
  'is-compatible': boolean;
  'selected-map': Record<string, string>;
  'override-dns': boolean;
  'test-url': string;
}

interface UpdateConfigRequest {
  'profile-id': string;
  config: Record<string, Object | undefined>;
  params: ConfigExtendedParams;
}

interface GeoXUrls {
  mmdb: string;
  asn: string;
  geoip: string;
  geosite: string;
}

interface GeoResource {
  fileName: string;
}

interface ListenerStartStatus {
  ok: boolean;
  reason?: string;
  /** 原生自检实际使用的 mixed 端口；旧内核不返回时由选项端口兜底。 */
  mixedPort?: number;
}

interface ConfigStatusResult {
  status?: string;
  error?: string;
  message?: string;
}

/** 内核返回的稳定中文错误码/文本在 ArkTS 边界按当前语言替换。 */
function localizeCoreError(message: string): string {
  const text = message.trim();
  if (text === '没有可用的全局出口节点') {
    return I18n.t('global_exit_unavailable');
  }
  if (text === '已保存的全局出口节点不可用') {
    return I18n.t('global_saved_exit_unavailable');
  }
  if (text === '参数错误') {
    return I18n.t('core_error_invalid_params');
  }
  const missingGroup = text.match(/^代理组不存在: (.+)$/);
  if (missingGroup !== null && missingGroup.length > 1) {
    return I18n.t('core_error_proxy_group_missing', missingGroup[1]);
  }
  const notSelectable = text.match(/^不是可切换的代理组: (.+)$/);
  if (notSelectable !== null && notSelectable.length > 1) {
    return I18n.t('core_error_proxy_group_not_selectable', notSelectable[1]);
  }
  const unsupported = text.match(/^不支持的方法: (.+)$/);
  if (unsupported !== null && unsupported.length > 1) {
    return I18n.t('rpc_unsupported_method', unsupported[1]);
  }
  if (text === '缺少切换参数') {
    return I18n.t('core_error_missing_switch_params');
  }
  if (text === '切换参数过大') {
    return I18n.t('core_error_switch_params_too_large');
  }
  if (text === '缺少配置参数') {
    return I18n.t('core_error_missing_config_params');
  }
  if (text === '配置参数过大') {
    return I18n.t('core_error_config_params_too_large');
  }
  if (text === '缺少配置 id') {
    return I18n.t('core_error_missing_config_id');
  }
  if (text === '配置 id 无效') {
    return I18n.t('core_error_invalid_config_id');
  }
  if (text === '配置不存在') {
    return I18n.t('core_error_config_not_found');
  }
  if (text === '缺少 DNS 参数') {
    return I18n.t('core_error_missing_dns_params');
  }
  if (text === 'DNS 列表过长') {
    return I18n.t('core_error_dns_list_too_long');
  }
  if (text === '内核尚未初始化') {
    return I18n.t('core_error_not_initialized');
  }
  if (text === 'RPC 请求格式错误') {
    return I18n.t('rpc_invalid_request');
  }
  if (text === '服务端繁忙，请稍后重试') {
    return I18n.t('rpc_server_busy');
  }
  if (text === 'RPC 响应过大') {
    return I18n.t('core_error_rpc_response_too_large');
  }
  return message;
}

function localizeConfigResult(raw: string): string {
  try {
    const parsed = JSON.parse(raw) as ConfigStatusResult;
    if (parsed.status === 'invalid' && typeof parsed.error === 'string') {
      parsed.error = localizeCoreError(parsed.error);
      return JSON.stringify(parsed);
    }
  } catch (_) {
    return raw;
  }
  return raw;
}

/** 内核只返回稳定中文原因码，界面文案在 ArkTS 边界按当前语言替换。 */
function localizeListenerReason(reason: string): string {
  if (reason === '配置尚未加载') {
    return I18n.t('core_listener_no_config');
  }
  if (reason === '监听器状态序列化失败') {
    return I18n.t('core_listener_status_serialize_failed');
  }
  const mixed = reason.match(/^mixed 端口 (\d+) 未监听$/);
  if (mixed !== null && mixed.length > 1) {
    return I18n.t('core_listener_mixed_unavailable', Number(mixed[1]));
  }
  return reason;
}

/** 新内核返回 JSON 状态，旧预编译内核返回 boolean；两者都归一成 ok/reason。 */
function listenerStartStatus(value: boolean | string): ListenerStartStatus {
  if (value === true) {
    return { ok: true };
  }
  if (value === false) {
    return { ok: false, reason: I18n.t('core_start_failed') };
  }
  try {
    const parsed = JSON.parse(value) as ListenerStartStatus;
    const rawReason: string | undefined = parsed.reason;
    return {
      ok: parsed.ok === true,
      reason: rawReason !== undefined ? localizeListenerReason(rawReason) : undefined,
      mixedPort: typeof parsed.mixedPort === 'number' && parsed.mixedPort > 0 ? parsed.mixedPort : undefined
    };
  } catch (error) {
    return { ok: false, reason: I18n.t('core_listener_status_unparseable') };
  }
}

/**
 * 预编译内核的 startListener 成功时仅返回 true，不携带端口。TCP 三次握手只能说明
 * 端口在监听，不能证明代理入口可用；因此仅对本机回环执行 SOCKS5 无认证方法协商，
 * 必须收到 05 00 的协议应答才报告成功，随后立即关闭探测连接。
 */
async function probeLoopbackListener(port: number): Promise<boolean> {
  if (port < 1 || port > 65535) {
    return false;
  }
  const probe: socket.TCPSocket = socket.constructTCPSocketInstance();
  let handshakeTimer: number = -1;
  let accepted: boolean = false;
  try {
    await probe.connect({ address: { address: '127.0.0.1', port: port, family: 1 }, timeout: 1500 });
    const handshake: Promise<boolean> = new Promise<boolean>((resolve: (ok: boolean) => void): void => {
      probe.on('message', (info: socket.SocketMessageInfo): void => {
        const reply: Uint8Array = new Uint8Array(info.message);
        if (reply.length >= 2) {
          resolve(reply[0] === 5 && reply[1] === 0);
        }
      });
      handshakeTimer = setTimeout((): void => { resolve(false); }, 1500);
    });
    await probe.send({ data: new Uint8Array([5, 1, 0]).buffer });
    accepted = await handshake;
  } catch (_) {
    accepted = false;
  }
  if (handshakeTimer !== -1) clearTimeout(handshakeTimer);
  try { await probe.close(); } catch (_) {}
  return accepted;
}

interface ProfileSelectionEntry {
  uid: string;
  proxySelected?: Record<string, string>;
  desktopRuleOverride?: string[];
  desktopConfigOverride?: Record<string, Object | undefined>;
}

interface ProfileSelectionStore {
  profiles: ProfileSelectionEntry[];
}

export default class ClashVpnAbility extends VpnExtensionAbility {
  private proxyService: SocketProxyService | null = null;

  async onCreate(want: Want): Promise<void> {
    console.info(TAG, 'onCreate 启动 VPN 服务');
    try {
      AppState.init(this.context.filesDir);
      bindExtensionTextLanguage(this.context);
      const vpnService = new ClashVpnServiceImpl(this.context);
      this.proxyService = new SocketProxyService(this.context, vpnService);
      await this.proxyService.startService();
      console.info(TAG, 'VPN 服务启动成功');
    } catch (error) {
      console.error(TAG, 'VPN 服务启动失败: ' + (error as Error).message);
    }
  }

  async onDestroy(): Promise<void> {
    console.info(TAG, 'onDestroy 停止 VPN 服务');
    // 最先推：扩展销毁后系统随时可能回收本进程，卡片不能停在「已连接」。
    // 不 await，避免拖慢销毁流程；失败也无所谓，还有卡片定时刷新兜底。
    void pushVpnGoneToForms(this.context);
    try {
      if (this.proxyService) {
        await this.proxyService.destroy();
      }
    } catch (error) {
      console.error(TAG, 'VPN 服务销毁失败: ' + (error as Error).message);
    } finally {
      this.proxyService = null;
    }
  }
}

/** 在 VPN 扩展进程内直接分发 RPC 到 Go NAPI，避免重复的第二层 Unix Socket。 */
export class ClashVpnServiceImpl extends ClashVpnService {
  private coreInitialized: boolean = false;
  private coreVersion: string = '';
  private readonly mutationQueue: VpnMutationQueue = new VpnMutationQueue();
  private running: boolean = false;
  private startedAt: number = 0;
  /** 仅本机代理（无 TUN）的真实运行态，必须与原生 listener 的启停结果一致。 */
  private localListenerRunning: boolean = false;
  private localStartedAt: number = 0;
  private localMixedPort: number = 0;
  private trafficSessionAnchor: SessionAnchor | null = null;
  private optionState: OptionState = {};
  private loadedProfileId: string = '';
  private monthlyTraffic: MonthlyTrafficRecorder;
  private monthlyTimer: number = -1;
  private lastMonthlyObservation: number = 0;
  private monthlySwitchingProfile: boolean = false;
  private monthlyAppliedProfileId: string = '';
  /** 上次 Load 时应用的运行参数签名，用来判断「能不能跳过重载」。 */
  private loadedOptionsSig: string = '';
  /** 内核当前实际生效的代理模式，供 UI 展示，避免把默认值误当成真实值。 */
  private currentMode: string = '';
  private profileCacheKey: string = '';
  private matchTarget: string = '';
  private configRevision: number = 0;
  private appliedConfigRequest: string = '';
  private appliedDnsOverride: string = '';

  /**
   * 日志采用有界原生环形缓冲 + 本线程轮询拉取。旧 libflclash.so 的 TSFN
   * 回调会跨线程传递失效的 napi_value；新桥不再创建任何 JS 回调。
   */
  private logPollTimer: number = -1;
  private logPollClient: socket.LocalSocketConnection | null = null;
  private logPollBusy: boolean = false;
  private logPollEpoch: number = 0;

  constructor(context: common.Context) {
    super(context);
    this.monthlyTraffic = new MonthlyTrafficRecorder(context);
  }

  /** 订阅者断开或服务销毁时立即停掉轮询与原生日志订阅，不能等下一次显式 Stop。 */
  override releaseClient(clientId: number): void {
    const active: socket.LocalSocketConnection | null = this.logPollClient;
    if (active !== null && active.clientId === clientId) {
      this.stopObservingLogs();
    }
    super.releaseClient(clientId);
  }

  async init(): Promise<void> {
    if (this.coreInitialized) {
      return;
    }
    await this.ensureGeoResources();
    this.coreInitialized = initClash(this.context.filesDir);
    if (!this.coreInitialized) {
      throw new Error(I18n.t('core_init_failed'));
    }
    // 互审后已不再捆绑旧内核；显示实际 NAPI 返回的构建标识。
    try {
      const native = JSON.parse(getVersion()) as CoreVersionResponse;
      if (typeof native.version === 'string' && native.version.length > 0) {
        this.coreVersion = 'mihomo · ' + native.version;
      }
    } catch (_) {}
    AppState.setCoreVersion(this.coreVersion);
    console.info(TAG, 'mihomo 内核初始化成功');
  }

  /**
   * 将随 HAP 打包的 Geo 数据复制到 mihomo homeDir。
   * 按文件大小判断版本，既支持首次离线启动，也避免每次启动重复复制约 42 MB 数据。
   */
  private async ensureGeoResources(): Promise<void> {
    const resources: GeoResource[] = [
      { fileName: 'geoip.metadb' },
      { fileName: 'GeoIP.dat' },
      { fileName: 'GeoSite.dat' },
      { fileName: 'ASN.mmdb' }
    ];
    for (const resource of resources) {
      const sourcePath = `${this.context.resourceDir}/${resource.fileName}`;
      const targetPath = `${this.context.filesDir}/${resource.fileName}`;
      try {
        const sourceStat = await fileIo.stat(sourcePath);
        let needsCopy = true;
        try {
          const targetStat = await fileIo.stat(targetPath);
          needsCopy = targetStat.size !== sourceStat.size;
        } catch (error) {
          needsCopy = true;
        }
        if (needsCopy) {
          await fileIo.copyFile(sourcePath, targetPath);
        }
      } catch (error) {
        throw new Error(I18n.t('core_geo_init_failed', resource.fileName, (error as Error).message));
      }
    }
  }

  override async stopVpn(): Promise<void> {
    const t0 = Date.now();
    const lap = (label: string): void => {
      console.info(TAG, '[timing] nativeStop.' + label + ' +' + String(Date.now() - t0) + 'ms');
    };
    this.stopObservingLogs();
    lap('log');
    if (this.localListenerRunning) {
      this.stopLocalProxy();
    }
    pauseSocketProtection(false);
    if (this.running) {
      this.captureMonthlyTraffic();
      stopTun();
      lap('tun');
      stopListener();
      lap('listener');
      this.captureMonthlyTraffic();
      if (this.monthlyTimer >= 0) {
        clearInterval(this.monthlyTimer);
        this.monthlyTimer = -1;
      }
      this.running = false;
      this.startedAt = 0;
      this.trafficSessionAnchor = null;
      AppState.setCoreRunning(false);
    }
    await super.stopVpn();
    lap('system');
    await this.clearProtectionIfVpnGone();
    lap('protection');
    await this.monthlyTraffic.flush();
    lap('traffic');
  }

  private captureMonthlyTraffic(counters?: TrafficCounters, at: number = Date.now()): void {
    if (!this.running || this.monthlySwitchingProfile || !this.monthlyAppliedProfileId) return;
    const sample = counters ?? this.readNativeConnectionCounters();
    if (sample) {
      this.monthlyTraffic.observe(this.monthlyAppliedProfileId, sample, at);
      this.lastMonthlyObservation = at;
    }
  }

  private readNativeConnectionCounters(): TrafficCounters | null {
    try {
      return this.readConnectionCounters(getConnections());
    } catch (_) {
      return null;
    }
  }

  private readConnectionCounters(raw: string): TrafficCounters | null {
    try {
      const payload = JSON.parse(raw) as ConnectionsCounter;
      const up = payload.uploadTotal ?? -1;
      const down = payload.downloadTotal ?? -1;
      if (Number.isSafeInteger(up) && up >= 0 && Number.isSafeInteger(down) && down >= 0) {
        return { up, down };
      }
    } catch (_) {
      // An invalid native payload cannot establish a counter baseline.
    }
    return null;
  }

  private trafficAccountingSample(): string {
    // A and C use the same native byte snapshot. The UI must not compare a fresh
    // session counter with an older asynchronously persisted monthly snapshot.
    const connections: string = getConnections();
    const at = Date.now();
    const counters = this.readConnectionCounters(connections);
    if (counters) this.captureMonthlyTraffic(counters, at);
    const sample: TrafficAccountingSample = {
      connections, monthly: this.monthlyTraffic.currentSnapshot(at), anchor: this.trafficSessionAnchor
    };
    return JSON.stringify(sample);
  }

  private async clearProtectionIfVpnGone(): Promise<void> {
    const gone = await waitForNetworkEvidence(async (): Promise<boolean | null> => {
      const active = await isOwnVpnActive();
      return active === null ? null : !active;
    }, 350, 100);
    if (gone) {
      pauseSocketProtection(true);
    }
  }

  /**
   * 单帧 RPC 分发：分帧、半包/粘包、并发上限与错误帧由 ClashVpnService 基类统一处理。
   */
  override async handleFrame(client: socket.LocalSocketConnection, request: RpcRequest): Promise<void> {
    const result: RpcResult = { key: request.key, method: request.method };
    try {
      if (this.isTrafficMutation(request.method)) {
        result.result = await this.mutationQueue.run((): Promise<string> => this.dispatch(client, request));
      } else {
        result.result = await this.dispatch(client, request);
      }
    } catch (error) {
      result.error = localizeCoreError(error instanceof Error ? error.message : String(error));
      console.error(TAG, 'RPC ' + RpcMethod[request.method] + ' 失败: ' + result.error);
    }
    await this.sendClient(client, result);
  }
  private isTrafficMutation(method: RpcMethod): boolean {
    // Load、DNS 和设置共用 this.optionState / loadedProfileId。节点切换也必须
    // 等配置应用完成，否则会改到上一份代理组。测速和状态查询不排队。
    switch (method) {
      case RpcMethod.Load:
      case RpcMethod.PreviewProfile:
      case RpcMethod.QueryAppliedProfile:
      case RpcMethod.StartClash:
      case RpcMethod.StopClash:
      case RpcMethod.StartLocalProxy:
      case RpcMethod.StopLocalProxy:
      case RpcMethod.SetOptionState:
      case RpcMethod.SetSystemDns:
      case RpcMethod.ChangeProxy:
        return true;
      default:
        return false;
    }
  }

  private async dispatch(client: socket.LocalSocketConnection, request: RpcRequest): Promise<string> {
    // 说明：这里只做分发，性能相关的时间戳在各分支里按需打印。
    switch (request.method) {
      case RpcMethod.QueryTrafficNow:
        return getTraffic();
      case RpcMethod.QueryTunnelState:
        // 首页已经查询系统网卡。独立返回扩展自身状态，不把同一系统快照重复计为两份证据。
        if (request.params[0] === 'core-only') {
          return JSON.stringify({ running: this.running, localRunning: this.localListenerRunning });
        }
        const systemVpnActive = await isOwnVpnActive();
        return JSON.stringify({
          running: this.running && systemVpnActive !== false,
          profileId: this.loadedProfileId,
          optionsSig: this.loadedOptionsSig,
          configRevision: this.configRevision,
          localRunning: this.localListenerRunning,
          localStartedAt: this.localListenerRunning ? this.localStartedAt : 0,
          localMixedPort: this.localListenerRunning ? this.localMixedPort : 0
        } as TunnelStateResponse);
      case RpcMethod.StartLocalProxy:
        return await this.startLocalProxy();
      case RpcMethod.StopLocalProxy:
        return this.stopLocalProxy();
      case RpcMethod.QueryTrafficTotal:
        return getTotalTraffic();
      case RpcMethod.QueryProxyGroup:
        return this.queryProxyGroups();
      case RpcMethod.QueryProviders:
        return getExternalProviders();
      case RpcMethod.UpdateProvider:
        await updateProvider(this.stringParam(request, 0, '订阅资源名称'));
        return '{"status":"ok"}';
      case RpcMethod.ChangeProxy:
        const changeResult: string = await changeProxy(JSON.stringify({
          'group-name': this.stringParam(request, 0, I18n.t('rpc_param_group')),
          'proxy-name': this.stringParam(request, 1, I18n.t('rpc_param_proxy'))
        } as ChangeProxyRequest)) as string;
        // ClashBox 内核成功时返回空字符串，失败时返回错误文本。
        // 不转成 RPC 错误的话，UI 会误以为已切换。
        if (changeResult.length > 0) {
          throw new Error(changeResult);
        }
        return '{"status":"ok"}';
      case RpcMethod.HealthCheck:
        return this.testDelay(this.stringParam(request, 0, I18n.t('rpc_param_proxy')));
      case RpcMethod.HealthCheckBatch:
        return this.testDelayBatch(request);
      case RpcMethod.QueryConnections:
        return request.params[0] === 'with-monthly' ? this.trafficAccountingSample() : getConnections();
      case RpcMethod.CloseConnection:
        closeConnection(this.stringParam(request, 0, I18n.t('rpc_param_connection')));
        return '{"status":"ok"}';
      case RpcMethod.ClearConnections:
        closeConnections();
        return '{"status":"ok"}';
      case RpcMethod.Load:
        return this.loadProfile(this.stringParam(request, 0, I18n.t('rpc_param_profile')), '',
          typeof request.params[1] === 'string' ? request.params[1] as string : '');
      case RpcMethod.PreviewProfile:
        if (deviceInfo.deviceType !== '2in1') throw new Error('DESKTOP_PREVIEW_UNSUPPORTED');
        const previewId = this.stringParam(request, 0, I18n.t('rpc_param_profile'));
        if (!/^[A-Za-z0-9_-]+$/.test(previewId)) throw new Error('DESKTOP_PREVIEW_PROFILE_INVALID');
        const previewOptions = JSON.parse(this.stringParam(request, 2, 'runtime options')) as OptionState;
        if (previewOptions === null || typeof previewOptions !== 'object') throw new Error('DESKTOP_PREVIEW_OPTIONS_INVALID');
        this.validateDesktopOptions(previewOptions);
        return this.loadProfile(previewId, '', typeof request.params[1] === 'string' ? request.params[1] as string : '', true, previewOptions);
      case RpcMethod.QueryAppliedProfile:
        if (deviceInfo.deviceType !== '2in1') throw new Error('DESKTOP_PREVIEW_UNSUPPORTED');
        return this.configPreviewResponse(this.appliedConfigRequest, this.loadedProfileId, this.appliedDnsOverride, 'applied-request');
      case RpcMethod.StartClash:
        return this.startCore();
      case RpcMethod.StopClash:
        await this.stopVpn();
        return '{"status":"ok"}';
      case RpcMethod.ValidConfig:
        return localizeConfigResult(await validateConfig(this.stringParam(request, 0, I18n.t('rpc_param_config'))));
      case RpcMethod.Reset:
        this.captureMonthlyTraffic();
        resetTraffic();
        this.monthlyTraffic.begin(this.monthlyAppliedProfileId, this.readNativeConnectionCounters(), Date.now());
        return '{"status":"ok"}';
      case RpcMethod.SetLogObserver:
        this.observeLogs(client);
        return '{"status":"ok"}';
      case RpcMethod.StopLogObserver:
        this.stopObservingLogs();
        return '{"status":"ok"}';
      case RpcMethod.VpnOptions:
        return getVpnOptions();
      case RpcMethod.SetOptionState:
        hilog.info(0x0000, TAG, '[timing] options.enter +0ms');
        const optionState = this.stringParam(request, 0, I18n.t('rpc_param_options'));
        const options = JSON.parse(optionState) as OptionState;
        this.validateDesktopOptions(options);
        if (this.running && deviceInfo.deviceType === '2in1' && options.mtu !== undefined && options.mtu !== (this.optionState.mtu ?? 1400)) throw new Error('DESKTOP_MTU_RECONNECT_REQUIRED');
        const previousState = this.optionState;
        const nextState: OptionState = {
          mode: options.mode ?? this.optionState.mode,
          mixedPort: options.mixedPort ?? this.optionState.mixedPort,
          dns: options.dns ?? this.optionState.dns,
          domesticDirect: options.domesticDirect ?? this.optionState.domesticDirect,
          mtu: deviceInfo.deviceType === '2in1' ? (options.mtu ?? this.optionState.mtu) : undefined
        };
        // 第二个参数为 true 时表示「调用方马上会自己 Load」，
        // 不要在这里顺手重载一次，否则连接流程会连做两次配置解析（实测多花 1.3s）。
        const skipReload = request.params.length > 1 && request.params[1] === true;
        const shouldReload = !skipReload && this.coreInitialized && this.loadedProfileId.length > 0 &&
          (options.mode !== undefined || options.mixedPort !== undefined ||
            options.domesticDirect !== undefined || options.mtu !== undefined);
        let stateApplied = false;
        try {
          let inheritedGlobalExit = '';
          const nextMode = (nextState.mode ?? '').trim().toLowerCase();
          if (shouldReload && nextMode === 'global') {
            // 必须在重载前读取仍处于当前模式的真实代理表：重载后规则组会回到
            // 配置默认值，无法再知道用户刚才在规则模式选中的是哪个出口。
            inheritedGlobalExit = await this.resolveGlobalModeSwitch(this.loadedProfileId);
          }
          this.optionState = nextState;
          stateApplied = true;
          if (shouldReload) {
            await this.loadProfile(this.loadedProfileId, inheritedGlobalExit);
          } else if (this.coreInitialized && options.dns !== undefined) {
            await updateDns(options.dns);
            this.appliedDnsOverride = options.dns;
            this.configRevision++;
          }
          return '{"status":"ok"}';
        } catch (error) {
          // 重载失败（包括全局出口不可用）时内核仍处于旧模式，运行参数也必须保持一致。
          if (stateApplied) this.optionState = previousState;
          if (error instanceof Error) throw error;
          throw new Error(String(error));
        }
      case RpcMethod.GetVpnRunTime:
        return JSON.stringify({
          milliseconds: this.running ? Date.now() - this.startedAt : 0
        } as RuntimeResponse);
      case RpcMethod.VpnConfigInited:
      case RpcMethod.RegisterOnMessage:
        return '{"status":"ok"}';
      case RpcMethod.SetSystemDns:
        const dnsOverride = request.params[0];
        if (typeof dnsOverride !== 'string') {
          throw new Error(I18n.t('rpc_dns_must_be_string'));
        }
        await updateDns(dnsOverride);
        this.appliedDnsOverride = dnsOverride;
        this.configRevision++;
        return '{"status":"ok"}';
      case RpcMethod.GetVersion:
        return JSON.stringify({
          version: this.coreVersion.length > 0 ? this.coreVersion : I18n.t('core_version_unknown')
        } as CoreVersionResponse);
      case RpcMethod.GetMemory:
        return await getMemory();
      case RpcMethod.GetRequestList:
        return getRequestList();
      case RpcMethod.ClearRequestList:
        clearRequestList();
        return '{"status":"ok"}';
      default:
        throw new Error(I18n.t('rpc_unsupported_method', request.method));
    }
  }

  /** 包装代理表并附带真实运行模式，兼容仓库源码版 { proxies, mode } 与 ClashBox 裸表两种结构。 */
  private queryProxyGroups(): string {
    const raw: string = getProxies();
    try {
      const parsed = JSON.parse(raw) as Record<string, Object>;
      if (parsed['proxies'] !== undefined) {
        parsed['matchTarget'] = this.matchTarget;
        parsed['profileCacheKey'] = this.profileCacheKey;
        return JSON.stringify(parsed);
      }
      return JSON.stringify({ proxies: parsed, profileCacheKey: this.profileCacheKey, matchTarget: this.matchTarget, mode: this.currentMode || 'rule' } as ProxiesEnvelope);
    } catch (error) {
      console.warn(TAG, '包装代理列表失败: ' + (error as Error).message);
      return raw;
    }
  }

  /**
   * 切到全局模式前按当前真实状态解析出口：显式保存的 GLOBAL 优先；
   * 否则继承规则主组的有效选择并返回，仅供本次加载注入 selected-map。
   * 无法解析、手动值失效或内置策略作为继承结果时抛出可展示错误，绝不静默直连。
   */
  private async resolveGlobalModeSwitch(profileId: string): Promise<string> {
    const saved: Record<string, string> = await this.loadSelectedMap(profileId);
    const hasManual = typeof saved['GLOBAL'] === 'string' && saved['GLOBAL'].length > 0;
    let proxies: Record<string, Object> | null = null;
    try {
      proxies = parseRuntimeProxySnapshot(getProxies());
    } catch (error) {
      console.warn(TAG, '读取运行中的代理表失败: ' + (error as Error).message);
    }
    if (proxies === null) {
      throw new Error(I18n.t(hasManual ? 'global_saved_exit_unavailable' : 'global_exit_unavailable'));
    }
    const decision = resolveGlobalExit(proxies, saved);
    if (decision.source === 'manual') return '';
    if (decision.source === 'inherited') return decision.name;
    if (decision.source === 'saved-unavailable') {
      throw new Error(I18n.t('global_saved_exit_unavailable'));
    }
    throw new Error(I18n.t('global_exit_unavailable'));
  }

  private resetLocalProxyState(): void {
    this.localListenerRunning = false;
    this.localStartedAt = 0;
    this.localMixedPort = 0;
  }

  private localProxyState(): string {
    const state: LocalProxyStateResponse = {
      status: 'ok',
      running: this.localListenerRunning,
      profileId: this.loadedProfileId,
      startedAt: this.localListenerRunning ? this.localStartedAt : 0,
      mixedPort: this.localListenerRunning ? this.localMixedPort : 0,
      listenAddress: '127.0.0.1'
    };
    return JSON.stringify(state);
  }

  /**
   * 电脑端仅本机代理：不申请 VPN 授权、不创建或附加 TUN，只运行已加载配置的
   * 回环 HTTP/SOCKS 监听器。出站不受 VPN protect 回调约束（保护回调仅对 TUN
   * 回环防护必需），因此先清理上一次 TUN 可能留下的强制保护状态。
   */
  private async startLocalProxy(): Promise<string> {
    await this.init();
    if (this.running) {
      throw new Error('本地代理未启动：虚拟网卡正在运行');
    }
    if (this.localListenerRunning) {
      return this.localProxyState();
    }
    const profileId = this.loadedProfileId;
    if (profileId.length === 0) {
      throw new Error('本地代理未启动：请先选择并加载配置');
    }
    pauseSocketProtection(true);
    const rawListenerResult: boolean | string = startListener();
    const listenerStatus = listenerStartStatus(rawListenerResult);
    if (!listenerStatus.ok) {
      try { stopListener(); } catch (_) {}
      this.resetLocalProxyState();
      const reason = listenerStatus.reason && listenerStatus.reason.length > 0 ? '：' + listenerStatus.reason : '';
      throw new Error('本地代理启动失败' + reason);
    }
    // 旧版预编译桥只返回布尔值，端口取自已应用的运行参数；无论返回值形式如何，
    // 都以真实回环协议握手确认入口可用，失败则收回本次启动的监听器，不报告已连接。
    const port = listenerStatus.mixedPort ?? this.optionState.mixedPort ?? 0;
    const listening = port > 0 && port <= 65535 ? await probeLoopbackListener(port) : false;
    if (this.running || this.loadedProfileId !== profileId || !listening) {
      try { stopListener(); } catch (_) {}
      this.resetLocalProxyState();
      throw new Error(listening ? '本地代理启动失败：内核状态已变化' : '本地代理启动失败：内核未通过回环 SOCKS5 握手确认入口可用');
    }
    this.localListenerRunning = true;
    this.localStartedAt = Date.now();
    this.localMixedPort = port;
    return this.localProxyState();
  }

  /** 仅停止本机监听器；保留已加载配置与 RPC 服务，供下一次安全重启。 */
  private stopLocalProxy(): string {
    try {
      if (this.localListenerRunning) {
        stopListener();
      }
    } finally {
      this.resetLocalProxyState();
    }
    return this.localProxyState();
  }

  private async startCore(): Promise<string> {
    await this.init();
    if (this.localListenerRunning) {
      throw new Error('虚拟网卡未启动：请先断开当前本地代理');
    }
    if (this.running) {
      const systemVpnActive = await isOwnVpnActive();
      if (systemVpnActive !== false) {
        return JSON.stringify({ status: 'ok', running: true });
      }
      console.warn(TAG, '内核仍标记为运行，但系统 VPN 网卡已消失；重建隧道');
      await this.stopVpn();
    }
    const t0 = Date.now();
    const lap = (stage: string): void => {
      hilog.info(0x0000, TAG, '[timing] start.%{public}s +%{public}dms', stage, Date.now() - t0);
    };
    lap('enter');
    // Arm the fail-closed gate before creating the system VPN. Each callback
    // carries a duplicate FD scoped to this socket, not a reusable raw FD.
    if (installSocketProtection((id: number, fd: number): void => {
      void this.confirmSocketProtection(id, fd);
    }) !== true) {
      throw new Error(I18n.t('vpn_protect_enable_failed'));
    }
    let tunFd: number = -1;
    try {
      tunFd = await this.getTunFd();
    } catch (error) {
      pauseSocketProtection(false);
      await this.clearProtectionIfVpnGone();
      throw error as Error;
    }
    lap('getTunFd');
    if (tunFd < 0) {
      pauseSocketProtection(false);
      await this.clearProtectionIfVpnGone();
      throw new Error(I18n.t('vpn_tun_create_failed'));
    }
    try {
      // The OS binds this extension's outgoing traffic outside its own VPN.
      // Fail closed before any listener/TUN start if that guarantee is absent.
      try {
        await this.protectProcess();
      } catch (error) {
        if ((error as Error).message === I18n.t('vpn_process_protect_timeout')) throw error as Error;
        throw new Error(I18n.t('vpn_process_protect_failed'));
      }
      lap('protected');
      // Capture the starting core counters before either listener or TUN can handle a packet.
      await this.monthlyTraffic.load();
      const startingCounters = this.readNativeConnectionCounters();
      this.monthlyTraffic.begin(this.monthlyAppliedProfileId, startingCounters, Date.now());
      lap('counters');
      const listenerStatus = listenerStartStatus(startListener());
      if (!listenerStatus.ok) {
        const reason = listenerStatus.reason && listenerStatus.reason.length > 0
          ? ': ' + listenerStatus.reason : '';
        throw new Error(I18n.t('vpn_listener_start_failed') + reason);
      }
      lap('listener');
      const tunnelStarted: boolean = startTun(tunFd);
      if (tunnelStarted !== true) {
        throw new Error(I18n.t('vpn_tun_attach_failed'));
      }
      await this.waitForNativeTunnel();
      lap('tunReady');
      this.running = true;
      this.startedAt = Date.now();
      this.lastMonthlyObservation = 0;
      let lastTunDiagnosis: string = '';
      this.monthlyTimer = setInterval(() => {
        // The native observation expires after two minutes. No address, DNS
        // name, destination, profile, or payload is included in this event.
        const diagnosis: string = getTunDiagnostics();
        if (diagnosis.length > 0 && lastTunDiagnosis !== diagnosis) {
          lastTunDiagnosis = diagnosis;
          hilog.info(0xD001, 'ClashHTunDiag', '%{public}s', diagnosis);
        }
        // No duplicate native query when the foreground already samples the same counter.
        if (Date.now() - this.lastMonthlyObservation >= 1000) this.captureMonthlyTraffic();
      }, 1000);
      AppState.setCoreRunning(true);
      // 会话锚点（m01272）：VPN 启动成功点绑定不可变会话身份与起始计数。
      // UI 侧只认锚点，重启/晚加入回放同一会话，不再用挂钟反推纪元。
      // best-effort：写入失败不影响隧道建立，UI 回退 legacy 纪元路径。
      await this.writeSessionAnchor(startingCounters);
      lap('anchor');
      return JSON.stringify({ status: 'ok', running: true });
    } catch (error) {
      pauseSocketProtection(false);
      try { stopTun(); } catch (_) {}
      try { stopListener(); } catch (_) {}
      this.running = false;
      this.startedAt = 0;
      if (this.monthlyTimer >= 0) {
        clearInterval(this.monthlyTimer);
        this.monthlyTimer = -1;
      }
      this.trafficSessionAnchor = null;
      AppState.setCoreRunning(false);
      await super.stopVpn();
      await this.clearProtectionIfVpnGone();
      throw new Error((error as Error).message);
    }
  }

  private async confirmSocketProtection(id: number, fd: number): Promise<void> {
    let confirmed: boolean = false;
    try {
      await this.protect(fd);
      confirmed = true;
    } catch (_) {
      // No raw FD or endpoint data goes to logs; native denies the dial.
    } finally {
      completeSocketProtection(id, confirmed);
    }
  }

  private async waitForNativeTunnel(): Promise<void> {
    const deadline: number = Date.now() + 5000;
    while (Date.now() < deadline) {
      const state: string = getTunStartupStatus();
      if (state === 'ready') return;
      if (state === 'idle') {
        throw new Error(I18n.t('vpn_tun_idle'));
      }
      if (state === 'failed' || state.startsWith('failed:')) {
        const nativeCode: string = state.slice('failed:'.length);
        const code: string = /^TUN-[A-Z]+$/.test(nativeCode) ? nativeCode : 'TUN-START';
        throw new Error(I18n.t('vpn_tun_create_error', code));
      }
      await new Promise<void>((resolve) => setTimeout(resolve, 100));
    }
    throw new Error(I18n.t('vpn_tun_start_timeout'));
  }

  /**
   * 写入会话锚点（m01272）。调用点：startCore 成功置 running=true 之后。
   * 内容仅会话身份与启动字节（无端点无日志），与 VpnSessionStore 同目录，
   * 供 UI 进程（TrafficSessionService）跨进程读取。内部全部吞错。
   */
  private async writeSessionAnchor(startingCounters: TrafficCounters | null): Promise<void> {
    try {
      if (!this.monthlyAppliedProfileId || this.startedAt <= 0 || !startingCounters) {
        return;
      }
      const sessionId: string = this.monthlyAppliedProfileId + '@' + this.startedAt;
      const startUp: number = startingCounters.up;
      const startDown: number = startingCounters.down;
      const anchor: SessionAnchor = {
        v: SESSION_ANCHOR_VERSION,
        sessionId: sessionId,
        profileId: this.monthlyAppliedProfileId,
        startedAtMs: this.startedAt,
        startUp: startUp >= 0 ? startUp : 0,
        startDown: startDown >= 0 ? startDown : 0
      };
      this.trafficSessionAnchor = anchor;
      const path: string = this.context.filesDir + '/traffic_session_anchor.json';
      const tempPath: string = path + '.tmp';
      let file: fileIo.File | undefined = undefined;
      try {
        file = await fileIo.open(tempPath,
          fileIo.OpenMode.WRITE_ONLY | fileIo.OpenMode.CREATE | fileIo.OpenMode.TRUNC);
        await fileIo.write(file.fd, JSON.stringify(anchor));
        await fileIo.close(file);
        file = undefined;
        await fileIo.rename(tempPath, path);
      } finally {
        if (file) {
          await fileIo.close(file);
        }
      }
    } catch {
      // 锚点是 best-effort：任何失败都不应影响已建立的隧道。
    }
  }

  private validateDesktopOptions(options: OptionState): void {
    if (deviceInfo.deviceType !== '2in1') return;
    if (options.mtu !== undefined && (!Number.isInteger(options.mtu) || options.mtu < 1280 || options.mtu > 1500)) throw new Error('DESKTOP_MTU_RANGE');
    if (options.mixedPort !== undefined && (!Number.isInteger(options.mixedPort) || options.mixedPort < 1024 || options.mixedPort > 65535)) throw new Error('PORT_RANGE');
    if (options.mode !== undefined && !['', 'rule', 'global', 'direct'].includes(options.mode)) throw new Error('DESKTOP_PREVIEW_OPTIONS_INVALID');
  }

  protected buildVpnConfig(): vpnExtension.VpnConfig {
    const config = super.buildVpnConfig();
    if (deviceInfo.deviceType === '2in1') config.mtu = this.optionState.mtu ?? 1400;
    return config;
  }

  /** 有界只读快照；不落盘、不写日志，也不冒充内核内部规范化状态。 */
  private configPreviewResponse(encoded: string, profileId: string, dnsOverride: string, source: string): string {
    // RPC 单帧上限 1 MiB；JSON 再编码及 UTF-8 有额外开销，大配置明确拒绝而非截断。
    if (encoded.length > 200000 || dnsOverride.length > 8192) throw new Error('DESKTOP_PREVIEW_TOO_LARGE');
    const request: Object | null = encoded.length > 0 ? JSON.parse(encoded) as Object : null;
    return JSON.stringify({ profileId: profileId, revision: this.configRevision, source: source,
      request: request, postLoadDnsOverride: dnsOverride });
  }

  /** 将仓库中的 YAML 转成 ClashBox 内核接受的 RawConfig，并立即应用。 */
  private async loadProfile(profileId: string, inheritedGlobalExit: string = '', desktopRulesEnvelope: string = '',
    previewOnly: boolean = false, previewOptions?: OptionState): Promise<string> {
    const options: OptionState = previewOptions ?? this.optionState;
    const t0 = Date.now();
    const lap = (label: string): void => {
      console.info(TAG, '[timing] load.' + label + ' +' + String(Date.now() - t0) + 'ms');
    };
    if (!previewOnly) await this.init();
    lap('init');
    const profilePath = `${this.context.filesDir}/profiles/${profileId}.yaml`;
    let yamlContent = '';
    try {
      yamlContent = await fileIo.readText(profilePath);
    } catch (error) {
      throw new Error(I18n.t('profile_read_failed', (error as Error).message));
    }
    lap('read');
    if (yamlContent.trim().length === 0) {
      throw new Error(I18n.t('vpn_profile_content_empty'));
    }

    let profileKey = '';
    let rawConfig: Record<string, Object | undefined>;
    try {
      const parsed = await parseProfileCached(this.context.cacheDir, profileId, yamlContent);
      rawConfig = parsed.config;
      profileKey = parsed.key;
      lap(parsed.hit ? 'cacheHit' : 'cacheMiss');
    } catch (error) {
      // 不把 yaml 解析器原文带出去：它可能包含出错行中的节点 password/uuid/server。
      throw new Error(I18n.t('vpn_profile_yaml_parse_failed'));
    }
    if (!rawConfig || typeof rawConfig !== 'object') {
      throw new Error(I18n.t('vpn_profile_invalid_yaml'));
    }
    lap('parseYaml');
    if (deviceInfo.deviceType === '2in1') {
      let desktopRules: string[] | undefined;
      let desktopConfig: Record<string, Object | undefined> | undefined;
      if (desktopRulesEnvelope.length > 0) {
        const envelope = JSON.parse(desktopRulesEnvelope) as ProfileSelectionEntry;
        desktopRules = envelope.desktopRuleOverride;
        desktopConfig = envelope.desktopConfigOverride;
      } else {
        try {
          const content = await fileIo.readText(this.context.filesDir + '/profiles/index.json');
          const store = JSON.parse(content) as ProfileSelectionStore;
          const entry = store.profiles.find((item: ProfileSelectionEntry) => item.uid === profileId);
          desktopRules = entry?.desktopRuleOverride;
          desktopConfig = entry?.desktopConfigOverride;
        } catch (_) {
          throw new Error('DESKTOP_RULE_INDEX_UNREADABLE');
        }
      }
      if (!validDesktopRuleOverride(desktopRules)) throw new Error('DESKTOP_RULE_OVERRIDE_INVALID');
      applyDesktopRuleOverride(rawConfig, desktopRules);
      if (!validDesktopConfigOverride(desktopConfig)) throw new Error('DESKTOP_CONFIG_OVERRIDE_INVALID');
      applyDesktopConfigOverride(rawConfig, desktopConfig);
    } else if (desktopRulesEnvelope.length > 0) {
      throw new Error('DESKTOP_RULE_OVERRIDE_UNSUPPORTED');
    }
    sanitizeSubscriptionConfig(rawConfig, options.mixedPort ?? 0);
    // 参考内核并不导出 setState，运行参数应在加载配置时合并，
    // 避免 VPN 扩展因引用不存在的 NAPI 函数而整个加载失败。
    let appliedMode = (options.mode || String(rawConfig['mode'] ?? '')).trim().toLowerCase();
    if (appliedMode !== 'rule' && appliedMode !== 'global' && appliedMode !== 'direct') {
      appliedMode = 'rule';
    }
    // Always send exactly the mode used for rule composition and shown to the UI.
    rawConfig['mode'] = appliedMode;
    // 统一使用内置 HTTPS 源；不接受订阅提供的 http 或自定义地址。
    const geoXUrls: GeoXUrls = {
      'mmdb': 'https://github.com/MetaCubeX/meta-rules-dat/releases/download/latest/geoip.metadb',
      'asn': 'https://github.com/MetaCubeX/meta-rules-dat/releases/download/latest/GeoLite2-ASN.mmdb',
      'geoip': 'https://github.com/MetaCubeX/meta-rules-dat/releases/download/latest/geoip.dat',
      'geosite': 'https://github.com/MetaCubeX/meta-rules-dat/releases/download/latest/geosite.dat'
    };
    rawConfig['geox-url'] = geoXUrls;
    // geodata-loader 未显式指定时必须补默认值：Go 侧 hub.go 对 JSON 直接
    // Unmarshal 到 RawConfig，缺失键会反序列化为空字符串，随后
    // executor.ApplyConfig 里 geodata.SetLoader("") 会覆盖内核默认的
    // memconservative 加载器，导致 GEOSITE 规则报
    // "load GeoSite data error, unable to locate GeoData loader"。
    if (!rawConfig['geodata-loader']) {
      rawConfig['geodata-loader'] = 'memconservative';
    }

    // TUN 字段被内核无条件覆盖，必须每次都完整下发。
    const tunConfig = withDefaults(rawConfig['tun'], defaultTunConfig());
    // A subscription can describe a desktop TUN. On HarmonyOS the protected
    // extension process must not rely on Mixed/System's OS TCP relay.
    tunConfig['enable'] = true;
    tunConfig['stack'] = 'gVisor';
    tunConfig['dns-hijack'] = ['any:53', 'tcp://any:53'];
    tunConfig['auto-route'] = false;
    tunConfig['auto-detect-interface'] = false;
    if (deviceInfo.deviceType === '2in1') tunConfig['mtu'] = options.mtu ?? 1400;
    rawConfig['tun'] = tunConfig;
    // DNS 只有在“开启 + 配了 nameserver”时才算可用。
    // 机场订阅常见 dns.enable: false（本例就是），此时内核退回系统解析器；
    // 鸿蒙 VPN 扩展进程里的系统解析不可靠，而 TUN 又把 53 端口整个劫持给内核，
    // 结果是所有节点域名都解析不出来 —— 表现为整页节点全部超时。
    // 因此这类“关掉的 dns 段”等同于没有，直接换成默认 DNS。
    const hasOwnDns = this.hasUsableDns(rawConfig['dns']);
    if (hasOwnDns) {
      // 自带 DNS 时尊重配置，但仍要保证 proxy-server-nameserver 存在：
      // 节点域名若走代理 DNS，解析请求会绕回隧道自身。
      rawConfig['dns'] = this.ensureProxyServerNameserver(rawConfig['dns']);
    } else {
      rawConfig['dns'] = defaultDnsConfig();
    }
    console.info(TAG, hasOwnDns
      ? '沿用配置自带 DNS，并补全 proxy-server-nameserver'
      : '配置未启用可用 DNS，已改用内置 DNS（fake-ip + 国内 DoH）');
    rawConfig['sniffer'] = normalizeSnifferConfig(rawConfig['sniffer']);
    // 关闭订阅自带的 DNS 监听端口：TUN 的 53 已在进程内劫持，
    // 这个端口只会在本机（甚至 Wi-Fi）上多开一个无需鉴权的解析器。
    const dnsConfig = rawConfig['dns'] as Record<string, Object | undefined> | undefined;
    if (dnsConfig !== undefined) {
      dnsConfig['listen'] = '';
    }

    // 国内直连规则只在规则模式生效，开启后优先于宽泛国内分类规则。
    if (appliedMode === 'rule' && options.domesticDirect !== false) {
      this.injectDomesticDirectRules(rawConfig);
    }

    const selectedMap: Record<string, string> = await this.loadSelectedMap(profileId);
    // 自动继承仅用于本次重载：profile.proxySelected 中没有 GLOBAL 代表用户尚未手动
    // 选择过全局出口。不能把它写回仓库，否则下次会被误当作明确的手动选择。
    const manualGlobal = selectedMap['GLOBAL'];
    if (appliedMode === 'global' && inheritedGlobalExit.length > 0 &&
      (typeof manualGlobal !== 'string' || manualGlobal.length === 0)) {
      selectedMap['GLOBAL'] = inheritedGlobalExit;
    }
    const params: ConfigExtendedParams = {
      'is-patch': false,
      'is-compatible': true,
      'selected-map': selectedMap,
      // 配置自带 dns 段时交给内核沿用配置本身的 DNS，否则用上面补的默认值覆盖。
      'override-dns': !hasOwnDns,
      'test-url': DEFAULT_TEST_URL
    };
    const updateRequest: UpdateConfigRequest = {
      'profile-id': profileId,
      config: rawConfig,
      params
    };
    lap('selectedMap');
    const encodedRequest: string = JSON.stringify(updateRequest);
    lap('stringify');
    if (previewOnly) return this.configPreviewResponse(encodedRequest, profileId, options.dns ?? '', 'prepared-request');
    // Keep global cumulative counters mapped to the actually running profile.
    // Bytes during an async profile handoff are ambiguous; do not attribute them speculatively.
    const changingProfile = this.running && this.monthlyAppliedProfileId !== profileId;
    if (changingProfile) {
      this.captureMonthlyTraffic();
      this.monthlySwitchingProfile = true;
    }
    try {
      const result = await this.applyLoadedConfig(encodedRequest, profileId, appliedMode, lap, changingProfile, rawConfig['rules']);
      this.profileCacheKey = profileKey;
      return result;
    } finally {
      this.monthlySwitchingProfile = false;
      if (changingProfile) {
        this.captureMonthlyTraffic();
      }
    }
  }

  private async applyLoadedConfig(encodedRequest: string, profileId: string, appliedMode: string,
    lap: (label: string) => void, changingProfile: boolean, rules: Object | undefined): Promise<string> {
    const result: string = await updateConfig(encodedRequest);
    lap('nativeUpdate');
    // 两代内核的成功返回值不同：仓库内 shipped 版返回空串，用本仓库 Go 源码重编后返回
    // {"status":"valid"}。只把 {"status":"invalid"...} 当失败，两种产物都能跑。
    if (result.length > 0 && result.indexOf('"status":"invalid"') >= 0) {
      let detail = result;
      try {
        const parsed = JSON.parse(result) as ConfigStatusResult;
        if (typeof parsed.error === 'string') {
          detail = localizeCoreError(parsed.error);
        }
      } catch (_) {
        // 保留原始错误文本，便于诊断非 JSON 的内核响应。
      }
      throw new Error(I18n.t('vpn_profile_load_failed', detail));
    }
    this.monthlyAppliedProfileId = profileId;
    if (changingProfile) {
      const at = Date.now();
      const baseline = this.readNativeConnectionCounters();
      this.monthlyTraffic.begin(profileId, baseline, at);
      this.monthlySwitchingProfile = false;
    }
    if (this.optionState.dns !== undefined) {
      await updateDns(this.optionState.dns);
    }
    this.matchTarget = '';
    if (Array.isArray(rules)) {
      for (const rule of rules as string[]) {
        if (typeof rule === 'string' && /^\s*(MATCH|FINAL)\s*,/i.test(rule)) {
          this.matchTarget = rule.split(',')[1].trim();
          break;
        }
      }
    }
    this.currentMode = appliedMode;
    this.loadedProfileId = profileId;
    // 记下这份配置是按哪组运行参数生成的，连接时用它判断能不能跳过重载。
    this.loadedOptionsSig = optionsSignature(this.optionState);
    this.configRevision++;
    this.appliedConfigRequest = encodedRequest;
    this.appliedDnsOverride = this.optionState.dns ?? '';
    return '{"status":"ok"}';
  }

  /** 在宽泛国内分类规则之前补国内直连，保留此前的具体域名规则。 */
  private injectDomesticDirectRules(config: Record<string, Object | undefined>): void {
    const value = config['rules'];
    if (value === undefined || value === null) {
      return;
    }
    const rules = value as string[];
    if (!Array.isArray(rules)) {
      return;
    }
    const result = applyDomesticDirectRules(rules);
    if (result.insertedRules.length === 0) {
      return;
    }
    config['rules'] = result.rules;
    console.info(TAG, '已注入国内直连规则: ' + result.insertedRules.join(' | '));
    if (result.uncertainChinaRuleSet) {
      console.warn(TAG, '检测到名称含 CN/China 的 RULE-SET，已在该规则前插入国内直连规则；请检查复杂规则集是否包含自定义例外');
    }
  }

  /** 判断配置里的 dns 段是否真的可用：必须显式开启，且至少配置了一个 nameserver。 */
  private hasUsableDns(value: Object | undefined): boolean {
    if (value === undefined || value === null) {
      return false;
    }
    const dns = value as Record<string, Object | undefined>;
    // 订阅里常见 enable: false，或只写了 enhanced-mode 却没开 DNS，这些都不能用。
    if (String(dns['enable']) !== 'true') {
      return false;
    }
    const nameservers = dns['nameserver'] as Object[];
    return Array.isArray(nameservers) && nameservers.length > 0;
  }

  /** 配置自带 DNS 时补上 proxy-server-nameserver，避免节点域名解析请求绕回隧道自身。 */
  private ensureProxyServerNameserver(value: Object | undefined): Record<string, Object | undefined> {
    const dns = (value ?? {}) as Record<string, Object | undefined>;
    const existing = dns['proxy-server-nameserver'] as Object[];
    if (Array.isArray(existing) && existing.length > 0) {
      return dns;
    }
    const defaults = defaultDnsConfig();
    dns['proxy-server-nameserver'] = defaults['proxy-server-nameserver'];
    if (dns['default-nameserver'] === undefined) {
      dns['default-nameserver'] = defaults['default-nameserver'];
    }
    return dns;
  }

  private async loadSelectedMap(profileId: string): Promise<Record<string, string>> {
    try {
      const content = await fileIo.readText(`${this.context.filesDir}/profiles/index.json`);
      const store = JSON.parse(content) as ProfileSelectionStore;
      const profile = store.profiles.find((item: ProfileSelectionEntry) => item.uid === profileId);
      return profile?.proxySelected ?? {};
    } catch (error) {
      console.warn(TAG, '读取节点选择失败，将使用配置默认值: ' + (error as Error).message);
      return {};
    }
  }

  private async testDelay(proxyName: string): Promise<string> {
    const raw = await asyncTestDelay(JSON.stringify({
      'proxy-name': proxyName,
      timeout: 5000,
      'test-url': DEFAULT_TEST_URL
    } as DelayRequest));
    try {
      const result = JSON.parse(raw) as Record<string, Object>;
      const reported = result['failure'];
      const categories: string[] = ['ok', 'timeout', 'dns', 'tls', 'dial', 'eof', 'other', 'cancelled', 'invalid', 'missing'];
      const category = typeof reported === 'string' && categories.includes(reported) ? reported : 'legacy';
      const elapsed = typeof result['elapsedMs'] === 'number' ? result['elapsedMs'] as number : -1;
      const stage = result['phase'];
      const phases: string[] = ['proxy-dial', 'http-connect', 'tls-handshake', 'http-write', 'http-response', 'http-response-started', 'complete'];
      const phase = typeof stage === 'string' && phases.includes(stage) ? stage : 'unknown';
      hilog.info(0xD001, 'ClashHDelayProbe', 'result=%{public}s elapsed=%{public}dms phase=%{public}s', category, elapsed, phase);
    } catch (_) {
      hilog.warn(0xD001, 'ClashHDelayProbe', 'malformed probe response');
    }
    return raw;
  }

  private async testDelayBatch(request: RpcRequest): Promise<string> {
    const encoded = this.stringParam(request, 0, I18n.t('rpc_param_batch'));
    const names = JSON.parse(encoded) as string[];
    // 分批测速：上百节点同时发起会形成并发风暴，挤占内核 RPC 通道拖慢其它请求。
    const batchSize = 8;
    const delays: string[] = [];
    for (let i = 0; i < names.length; i += batchSize) {
      const chunk = names.slice(i, i + batchSize);
      const results = await Promise.all(chunk.map(async (name: string) => this.testDelay(name)));
      for (const result of results) {
        delays.push(result);
      }
    }
    return '[' + delays.join(',') + ']';
  }

  private observeLogs(client: socket.LocalSocketConnection): void {
    // 切换订阅者时先让旧一代失效，避免旧 drain 的异步发送串入新订阅。
    this.stopObservingLogs();
    const epoch: number = this.logPollEpoch;
    this.logPollClient = client;
    this.logPollBusy = false;
    startLog();
    this.logPollTimer = setInterval((): void => {
      this.pollNativeLogs(epoch).catch((error: Error): void => {
        console.error(TAG, '拉取内核日志失败: ' + error.message);
      });
    }, 200);
    // 首帧立即拉取，随后由定时器分批排空；不阻塞本次 RPC 的应答。
    this.pollNativeLogs(epoch).catch((error: Error): void => {
      console.error(TAG, '拉取内核日志失败: ' + error.message);
    });
  }

  /** 把原生日志按现有单条推送契约转发给界面；没有订阅时不能继续向旧客户端发送。 */
  private async pollNativeLogs(epoch: number): Promise<void> {
    if (epoch !== this.logPollEpoch || this.logPollBusy || this.logPollClient === null) return;
    const target: socket.LocalSocketConnection = this.logPollClient;
    this.logPollBusy = true;
    try {
      // 单次最多 64 条 / 128KiB；每帧仅一条日志，远低于 RPC 帧上限。
      const raw: string = drainLogs(64, 131072);
      if (epoch !== this.logPollEpoch || raw.length === 0 || raw === '[]') return;
      const batch: Object[] = JSON.parse(raw) as Object[];
      for (let i = 0; i < batch.length; i++) {
        if (epoch !== this.logPollEpoch) return;
        const encoded: string = JSON.stringify(batch[i]);
        await this.sendClient(target, {
          key: 0,
          method: RpcMethod.SetLogObserver,
          result: encoded
        });
      }
    } catch (error) {
      console.error(TAG, '拉取内核日志失败: ' + (error instanceof Error ? error.message : String(error)));
    } finally {
      if (epoch === this.logPollEpoch) this.logPollBusy = false;
    }
  }

  private stopObservingLogs(): void {
    this.logPollEpoch++;
    if (this.logPollTimer !== -1) {
      clearInterval(this.logPollTimer);
      this.logPollTimer = -1;
    }
    this.logPollClient = null;
    this.logPollBusy = false;
    stopLog();
  }

  private stringParam(request: RpcRequest, index: number, name: string): string {
    const value = request.params[index];
    if (typeof value !== 'string' || value.length === 0) {
      throw new Error(I18n.t('rpc_param_empty', name));
    }
    return value;
  }

}
