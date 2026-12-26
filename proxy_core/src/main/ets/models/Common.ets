// 通用数据模型（流量/日志/IP 等）

import { I18n } from '../common/I18n';
import { ConnectionInfo } from './Connection';

/** 实时流量 */
export interface TrafficInfo {
  /** 上行字节/秒 */
  up: number;
  /** 下行字节/秒 */
  down: number;
}

/** 总流量 */
export interface TotalTrafficInfo {
  /** 总上行字节 */
  upTotal: number;
  /** 总下行字节 */
  downTotal: number;
}

/** 内存占用（MB） */
export interface MemoryInfo {
  /** 已用 */
  inuse: number;
  /** 系统限制 */
  oslimit?: number;
}

/** 日志级别 */
export enum LogLevel {
  Debug = 'debug',
  Info = 'info',
  Warning = 'warning',
  Error = 'error',
  Silent = 'silent'
}

/** 单条日志 */
export interface LogInfo {
  /** 级别 */
  level: LogLevel;
  /** 时间（RFC3339） */
  time: string;
  /** 模块 */
  type: string;
  /** 内容 */
  payload: string;
}

/** IP 信息 */
export interface IpInfo {
  /** IP 地址 */
  ip: string;
  /** 国家代码 */
  countryCode: string;
  /** 国家 */
  country: string;
  /** 城市 */
  city?: string;
}

// ---------------------------------------------------------------------------
// 流量统计（v0.2.0 流量页新增，全部为增量导出，既有结构不动）
// 计数语义与 proxy_core/src/flclash/trafficstats 对齐，见该包文档。
// ---------------------------------------------------------------------------

/** 未知出口：chains 为空时使用，不伪造为 DIRECT。 */
export const TRAFFIC_UNKNOWN_EGRESS: string = 'Unknown';
/** 未知规则：rule 为空时使用。 */
export const TRAFFIC_UNKNOWN_RULE: string = 'Unknown';
/** 已关闭账本分组数超限时的兜底分组。 */
export function trafficOverflowGroup(): string {
  return I18n.t('traffic_overflow_group');
}
/**
 * 已关闭账本每个维度的分组上界。
 * 只存“分组键 + 字节累加”，不存 host/IP/浏览历史，不做遥测。
 */
export const TRAFFIC_MAX_CLOSED_GROUPS: number = 64;
/**
 * App 归因不可用时的统一说明。
 * TUN 场景下内核没有可复现的特权进程映射（process/uid 为空），此时归因未知，
 * 不按域名或主机名猜测 App，不把 OS 级统计谎称为 VPN 字节。
 */
export function appAttributionUnavailableReason(): string {
  return I18n.t('app_attribution_unavailable_reason');
}

/** 单条连接的一次观测（ConnectionInfo 的计数投影）。 */
export interface FlowSample {
  /** 连接唯一标识（对应内核 Tracker UUID，重连会更换） */
  id: string;
  /** 代理链，如 ['DIRECT'] 或 ['Selector', 'hk-01'] */
  chains: string[];
  /** 匹配到的规则类型字面值，如 DomainSuffix/GeoIP/Match；空为未知 */
  rule: string;
  /** 该连接累计上行字节 */
  upload: number;
  /** 该连接累计下行字节 */
  download: number;
  /** 是否带可复现的 App 归因（process/processPath 非空） */
  hasAppAttribution: boolean;
}

/** 单个分组的字节累加。 */
export interface TrafficGroupBytes {
  /** 上行字节 */
  upload: number;
  /** 下行字节 */
  download: number;
  /** 流数 */
  flows: number;
}

/** 一次聚合的结果。 */
export interface TrafficBreakdown {
  /** 按实际出口分（链尾元素） */
  byEgress: Record<string, TrafficGroupBytes>;
  /** 按匹配规则分 */
  byRule: Record<string, TrafficGroupBytes>;
  /** 有 App 归因的字节 */
  appAttributed: TrafficGroupBytes;
  /** 无 App 归因的字节 */
  unattributed: TrafficGroupBytes;
  /** 总流数 */
  totalFlows: number;
}

/** 取实际出口：链尾元素；空链返回 Unknown（不猜 DIRECT）。 */
export function trafficEgressOf(chains: string[]): string {
  if (!chains || chains.length === 0) {
    return TRAFFIC_UNKNOWN_EGRESS;
  }
  const last: string = chains[chains.length - 1];
  if (!last) {
    return TRAFFIC_UNKNOWN_EGRESS;
  }
  return last;
}

/** 归一化规则名；空返回 Unknown。 */
export function trafficRuleOf(rule: string): string {
  if (!rule) {
    return TRAFFIC_UNKNOWN_RULE;
  }
  return rule;
}

/** 空分组。 */
function emptyTrafficGroup(): TrafficGroupBytes {
  return { upload: 0, download: 0, flows: 0 };
}

/**
 * 对“同一时刻的一组连接样本”求和。
 * 每样本只计一次（含多跳链：样本本身已是单条 Tracker 的累计值，不按 chains 长度放大）。
 */
export function aggregateTrafficFlows(samples: FlowSample[]): TrafficBreakdown {
  const byEgress: Record<string, TrafficGroupBytes> = {};
  const byRule: Record<string, TrafficGroupBytes> = {};
  const appAttributed: TrafficGroupBytes = emptyTrafficGroup();
  const unattributed: TrafficGroupBytes = emptyTrafficGroup();
  for (const s of samples) {
    const egress: string = trafficEgressOf(s.chains);
    const rule: string = trafficRuleOf(s.rule);
    const g: TrafficGroupBytes = byEgress[egress] ?? emptyTrafficGroup();
    g.upload += s.upload;
    g.download += s.download;
    g.flows += 1;
    byEgress[egress] = g;
    const gr: TrafficGroupBytes = byRule[rule] ?? emptyTrafficGroup();
    gr.upload += s.upload;
    gr.download += s.download;
    gr.flows += 1;
    byRule[rule] = gr;
    if (s.hasAppAttribution) {
      appAttributed.upload += s.upload;
      appAttributed.download += s.download;
      appAttributed.flows += 1;
    } else {
      unattributed.upload += s.upload;
      unattributed.download += s.download;
      unattributed.flows += 1;
    }
  }
  return { byEgress, byRule, appAttributed, unattributed, totalFlows: samples.length };
}

/** 合并两组同维度分组（展示用：活跃最新 + 已关闭冻结）。 */
export function mergeTrafficGroupMaps(
  a: Record<string, TrafficGroupBytes>,
  b: Record<string, TrafficGroupBytes>
): Record<string, TrafficGroupBytes> {
  const out: Record<string, TrafficGroupBytes> = {};
  for (const k of Object.keys(a)) {
    const v: TrafficGroupBytes = a[k];
    out[k] = { upload: v.upload, download: v.download, flows: v.flows };
  }
  for (const k of Object.keys(b)) {
    const v: TrafficGroupBytes = b[k];
    const g: TrafficGroupBytes = out[k] ?? emptyTrafficGroup();
    g.upload += v.upload;
    g.download += v.download;
    g.flows += v.flows;
    out[k] = g;
  }
  return out;
}

/** 把 ConnectionInfo 投影为计数样本；归因只看 process/processPath，不猜测。 */
export function flowSampleFromConnection(conn: ConnectionInfo): FlowSample {
  const process: string = conn.metadata?.process ?? '';
  const processPath: string = conn.metadata?.processPath ?? '';
  return {
    id: conn.id ?? '',
    chains: conn.chains ?? [],
    rule: conn.rule ?? '',
    upload: conn.upload ?? 0,
    download: conn.download ?? 0,
    hasAppAttribution: process.length > 0 || processPath.length > 0
  };
}

/** 有界累加：分组数超限时并入“其他”，字节不丢失。 */
function addBoundedTrafficGroup(
  m: Record<string, TrafficGroupBytes>,
  key: string,
  up: number,
  down: number
): Record<string, TrafficGroupBytes> {
  let k: string = key;
  if (m[k] === undefined && Object.keys(m).length >= TRAFFIC_MAX_CLOSED_GROUPS) {
    k = trafficOverflowGroup();
  }
  const g: TrafficGroupBytes = m[k] ?? emptyTrafficGroup();
  g.upload += up;
  g.download += down;
  g.flows += 1;
  m[k] = g;
  return m;
}

/**
 * 会话级账本：总量（Total 采样）+ 活跃快照 + 内核全量历史 -> 已关闭冻结 + 残差。
 *
 * - 活跃连接按 ID 记住“最近一次累计值”（覆盖，不跨 tick 累加）。
 * - 消失的 ID 按最终值冻结进 closedByEgress/closedByRule（有界）：
 *   优先用内核全量历史（GetRequestList，经 RequestNotify 逐流 Join，含轮询间隙
 *   开合并关的短连接与最后一次采样之后的字节）；历史缺失时（如请求记录被清空）
 *   回退到最后一次活跃快照值。总量权威，明细缺失的字节进残差行，不伪造明细。
 * - 残差 = 会话总量 - 活跃最新 - 已关闭冻结（钳制 >=0）。
 * - Total 回退（全局 Reset）视为新会话：自动重定基线并清空账本。
 * - 会话身份由调用方绑定（bindSession，profileId@vpnStartEpoch），与页面生命周期
 *   无关：后打开的页面用持久化基线回放同一会话，首页与流量页天然一致；
 *   会话切换（重连/换配置/内核重启）时只重定基线，不调用全局 Reset。
 */
/** 已冻结 ID 集合上界（防请求记录反复清空/重建时的无界增长）。 */
export const TRAFFIC_MAX_FROZEN_IDS: number = 2048;

/** 已冻结流的逐 ID 贡献（支持快照/历史竞态回滚）。 */
export interface FrozenFlowContribution {
  egress: string;
  rule: string;
  upload: number;
  download: number;
}

/** 会话字节基线（持久化回放用，仅总量键值）。 */
export interface SessionByteBaseline {
  upload: number;
  download: number;
}

/** 返回去掉指定键的新表（ArkTS 不支持 delete）。 */
export function omitRecordKey<V>(src: Record<string, V>, key: string): Record<string, V> {
  const out: Record<string, V> = {};
  for (const k of Object.keys(src)) {
    if (k !== key) {
      out[k] = src[k];
    }
  }
  return out;
}

/** 分组表的深拷贝（ArkTS 不支持对象 spread）。 */
export function copyTrafficGroupMap(
  src: Record<string, TrafficGroupBytes>): Record<string, TrafficGroupBytes> {
  const out: Record<string, TrafficGroupBytes> = {};
  for (const k of Object.keys(src)) {
    const g: TrafficGroupBytes = src[k];
    const c: TrafficGroupBytes = { upload: g.upload, download: g.download, flows: g.flows };
    out[k] = c;
  }
  return out;
}

export class TrafficSessionLedger {
  private baselineUp: number = 0;
  private baselineDown: number = 0;
  private initialized: boolean = false;
  private sessionId: string = '';
  private lastActive: Record<string, FlowSample> = {};
  private closedEgress: Record<string, TrafficGroupBytes> = {};
  private closedRule: Record<string, TrafficGroupBytes> = {};
  private frozenIds: Record<string, boolean> = {};
  private frozenOrder: string[] = [];
  private frozenContrib: Record<string, FrozenFlowContribution> = {};
  // 暂缓关闭：单 tick 内无法区分“快照/历史竞态中新加入的存活流”与
  // “轮询间隙已关闭的短连接”，统一延迟一轮冻结；存活流复活即取消。
  // pendingSample 存 id->暂缓时的最佳样本（历史终值优先，缺失用快照）。
  private pendingSample: Record<string, FlowSample> = {};
  private seenAttributed: boolean = false;

  /**
   * 绑定会话身份。会话切换时只重定基线、清空账本，不调全局 Reset。
   * @param sessionId profileId@vpnStartEpochSec，空串表示未知（调用方应视为未连接）。
   * @param persistedBase 该会话持久化的基线（UI 进程重启后回放，保证后打开页面一致）。
   * @returns 是否发生了会话切换。
   */
  bindSession(sessionId: string, curUp: number, curDown: number,
    persistedBase?: SessionByteBaseline | null): boolean {
    if (this.initialized && this.sessionId === sessionId) {
      return false;
    }
    this.sessionId = sessionId;
    let baseUp: number = persistedBase?.upload ?? curUp;
    let baseDown: number = persistedBase?.download ?? curDown;
    // 持久化基线若大于当前总量（中途发生过全局 Reset），钳制为当前值，不出现负累计。
    if (baseUp > curUp) {
      baseUp = curUp;
    }
    if (baseDown > curDown) {
      baseDown = curDown;
    }
    this.baselineUp = baseUp;
    this.baselineDown = baseDown;
    this.initialized = true;
    this.lastActive = {};
    this.pendingSample = {};
    this.closedEgress = {};
    this.closedRule = {};
    this.frozenIds = {};
    this.frozenOrder = [];
    this.frozenContrib = {};
    this.seenAttributed = false;
    return true;
  }

  /** 当前绑定的会话身份（空串表示尚未绑定）。 */
  boundSessionId(): string {
    return this.sessionId;
  }

  /**
   * 输入一次“同瞬”采样。
   * uploadTotal/downloadTotal 必须来自与快照同 payload 的
   * Snapshot.UploadTotal/DownloadTotal，避免分开两次 RPC 的竞态。
   */
  observe(uploadTotal: number, downloadTotal: number, active: FlowSample[]): void {
    if (!this.initialized || uploadTotal < this.baselineUp || downloadTotal < this.baselineDown) {
      // 新会话：首次观测，或全局 Reset 导致计数回退。
      this.baselineUp = uploadTotal;
      this.baselineDown = downloadTotal;
      this.initialized = true;
      this.lastActive = {};
      this.pendingSample = {};
      this.frozenIds = {};
      this.frozenOrder = [];
      this.frozenContrib = {};
      this.closedEgress = {};
      this.closedRule = {};
      this.seenAttributed = false;
    }
    const seen: Record<string, boolean> = {};
    for (const s of active) {
      seen[s.id] = true;
      this.lastActive[s.id] = s;
      if (s.hasAppAttribution) {
        this.seenAttributed = true;
      }
    }
    for (const id of Object.keys(this.lastActive)) {
      if (!seen[id]) {
        this.freezeClosed(this.lastActive[id]);
        this.lastActive = omitRecordKey(this.lastActive, id);
      }
    }
  }

  /** 把已关闭连接的最终值并入分维度账本（有界），记录逐 ID 贡献以支持竞态回滚。 */
  private freezeClosed(s: FlowSample): void {
    if (this.frozenIds[s.id]) {
      return;
    }
    const egress: string = trafficEgressOf(s.chains);
    const rule: string = trafficRuleOf(s.rule);
    this.closedEgress = addBoundedTrafficGroup(this.closedEgress, egress, s.upload, s.download);
    this.closedRule = addBoundedTrafficGroup(this.closedRule, rule, s.upload, s.download);
    this.frozenIds[s.id] = true;
    this.frozenOrder.push(s.id);
    const contrib: FrozenFlowContribution = {
      egress: egress, rule: rule, upload: s.upload, download: s.download };
    this.frozenContrib[s.id] = contrib;
    // 有界：逐出最老的冻结 ID 哨兵（其字节已计入分组总量，只丢“防重”标记；
    // 内核 ID 为 UUID 永不复用，被逐出的 ID 不会重现，不会重复冻结）。
    while (this.frozenOrder.length > TRAFFIC_MAX_FROZEN_IDS) {
      const oldest: string = this.frozenOrder.shift() as string;
      this.frozenIds = omitRecordKey(this.frozenIds, oldest);
      this.frozenContrib = omitRecordKey(this.frozenContrib, oldest);
    }
  }

  /**
   * 回滚一次误冻结：流在快照之后加入历史、下一 tick 又出现在活跃集中
   * （两次 RPC 非同瞬的竞态），说明它并未关闭，从已关闭账本中精确扣回。
   */
  private unfreezeClosed(id: string): void {
    const contrib = this.frozenContrib[id];
    if (!contrib) {
      return;
    }
    const g: TrafficGroupBytes | undefined = this.closedEgress[contrib.egress];
    if (g) {
      g.upload = Math.max(0, g.upload - contrib.upload);
      g.download = Math.max(0, g.download - contrib.download);
      g.flows = Math.max(0, g.flows - 1);
    }
    const gr: TrafficGroupBytes | undefined = this.closedRule[contrib.rule];
    if (gr) {
      gr.upload = Math.max(0, gr.upload - contrib.upload);
      gr.download = Math.max(0, gr.download - contrib.download);
      gr.flows = Math.max(0, gr.flows - 1);
    }
    this.frozenIds = omitRecordKey(this.frozenIds, id);
    this.frozenContrib = omitRecordKey(this.frozenContrib, id);
    this.frozenOrder = this.frozenOrder.filter((x: string) => x !== id);
  }

  /**
   * 输入一次“同会话”采样：总量 + 活跃快照 + 内核全量历史。
   * 历史来自 GetRequestList（逐流 Join，含轮询间隙开合并关的短连接与最后一次
   * 采样之后的字节），其最终值优先于快照值；历史缺失的已消失 ID 回退快照值。
   * 新消失的 ID 暂缓一轮再冻结（单 tick 内短连接与竞态新流不可区分），
   * 总量权威不受影响，待定字节暂计入残差。
   */
  observeWithHistory(uploadTotal: number, downloadTotal: number,
    active: FlowSample[], history: FlowSample[]): void {
    if (!this.initialized || uploadTotal < this.baselineUp || downloadTotal < this.baselineDown) {
      // 新会话：首次观测，或全局 Reset 导致计数回退。
      this.baselineUp = uploadTotal;
      this.baselineDown = downloadTotal;
      this.initialized = true;
      this.lastActive = {};
      this.pendingSample = {};
      this.closedEgress = {};
      this.closedRule = {};
      this.frozenIds = {};
      this.frozenOrder = [];
      this.frozenContrib = {};
      this.seenAttributed = false;
    }
    const historyById: Record<string, FlowSample> = {};
    for (const s of history) {
      if (!historyById[s.id]) {
        historyById[s.id] = s;
      }
      if (s.hasAppAttribution) {
        this.seenAttributed = true;
      }
    }
    const nextActive: Record<string, FlowSample> = {};
    for (const s of active) {
      nextActive[s.id] = s;
      if (s.hasAppAttribution) {
        this.seenAttributed = true;
      }
      // 上一 tick 误冻结（快照/历史竞态）且本 tick 仍活跃：精确扣回。
      if (this.frozenIds[s.id]) {
        this.unfreezeClosed(s.id);
      }
    }
    // 上一轮暂缓的 ID：仍未出现在活跃集中则正式冻结。
    // 历史给出更新的终值则以新的为准；历史缺失则用暂缓时的快照。
    for (const id of Object.keys(this.pendingSample)) {
      if (nextActive[id]) {
        continue;
      }
      let latest: FlowSample | undefined = this.pendingSample[id];
      if (historyById[id]) {
        latest = historyById[id];
      }
      if (latest) {
        this.freezeClosed(latest);
      }
    }
    this.pendingSample = {};
    // 本轮新消失的 ID：全部暂缓一轮。单 tick 内短连接与竞态新流不可区分：
    // 存活流下一轮复活即取消，关闭流下一轮用最新终值冻结。
    for (const id of Object.keys(historyById)) {
      if (nextActive[id] || this.frozenIds[id] || this.pendingSample[id]) {
        continue;
      }
      this.pendingSample[id] = historyById[id];
    }
    // 活跃集中消失、历史中也没有（如请求记录被清空）：暂缓，用最后快照值。
    for (const id of Object.keys(this.lastActive)) {
      if (nextActive[id] || historyById[id] || this.frozenIds[id] || this.pendingSample[id]) {
        continue;
      }
      this.pendingSample[id] = this.lastActive[id];
    }
    this.lastActive = nextActive;
  }

  /** 会话累计总量（已减基线，钳制 >=0）。 */
  sessionTotals(uploadTotal: number, downloadTotal: number): TrafficGroupBytes {
    let up: number = uploadTotal - this.baselineUp;
    let down: number = downloadTotal - this.baselineDown;
    if (up < 0) {
      up = 0;
    }
    if (down < 0) {
      down = 0;
    }
    return { upload: up, download: down, flows: 0 };
  }

  /** 当前活跃样本（最近一次累计值，调用方只读）。 */
  activeSamples(): FlowSample[] {
    return Object.keys(this.lastActive).map((id: string) => this.lastActive[id]);
  }

  /** 当前活跃快照的明细。 */
  activeBreakdown(): TrafficBreakdown {
    return aggregateTrafficFlows(this.activeSamples());
  }

  /** 当前活跃流数。 */
  activeFlowCount(): number {
    return Object.keys(this.lastActive).length;
  }

  /** 已关闭冻结账本（按出口，调用方只读）。 */
  closedByEgress(): Record<string, TrafficGroupBytes> {
    return copyTrafficGroupMap(this.closedEgress);
  }

  /** 已关闭冻结账本（按规则，调用方只读）。 */
  closedByRule(): Record<string, TrafficGroupBytes> {
    return copyTrafficGroupMap(this.closedRule);
  }

  /** 已关闭冻结的总流数。 */
  closedFlowCount(): number {
    let n: number = 0;
    for (const k of Object.keys(this.closedEgress)) {
      n += this.closedEgress[k].flows;
    }
    return n;
  }

  /** 会话内是否见过可复现的 App 归因。 */
  seenAppAttribution(): boolean {
    return this.seenAttributed;
  }

  /** 未被活跃/已关闭明细覆盖的会话字节（短连接与轮询间隙，显式未知）。 */
  residual(uploadTotal: number, downloadTotal: number): TrafficGroupBytes {
    const session: TrafficGroupBytes = this.sessionTotals(uploadTotal, downloadTotal);
    let activeUp: number = 0;
    let activeDown: number = 0;
    for (const id of Object.keys(this.lastActive)) {
      activeUp += this.lastActive[id].upload;
      activeDown += this.lastActive[id].download;
    }
    let closedUp: number = 0;
    let closedDown: number = 0;
    for (const k of Object.keys(this.closedEgress)) {
      closedUp += this.closedEgress[k].upload;
      closedDown += this.closedEgress[k].download;
    }
    let up: number = session.upload - activeUp - closedUp;
    let down: number = session.download - activeDown - closedDown;
    if (up < 0) {
      up = 0;
    }
    if (down < 0) {
      down = 0;
    }
    return { upload: up, download: down, flows: 0 };
  }
}

// ---------------------------------------------------------------------------
// 会话身份（v0.2.0 QA）
// ---------------------------------------------------------------------------

export function trafficSessionIdOf(profileId: string, vpnStartEpochSec: number): string {
  if (!profileId || !vpnStartEpochSec || vpnStartEpochSec <= 0) {
    return '';
  }
  return profileId + '@' + Math.floor(vpnStartEpochSec);
}

export function trafficEpochSecOf(runtimeMs: number, nowMs: number): number {
  if (!runtimeMs || runtimeMs < 0 || !nowMs || nowMs <= 0 || runtimeMs > nowMs) {
    return 0;
  }
  return Math.floor((nowMs - runtimeMs) / 1000);
}

// ---------------------------------------------------------------------------
// 会话锚点（m01272 会话真相第二轮）
// 扩展进程在 VPN 启动成功点一次性写入不可变锚点；UI 侧只认锚点，不再用
// 挂钟反推纪元。锚点 sessionId 在隧道存续期内恒定，UI 进程重启、后打开
// 页面、切页恢复都回放同一会话；重连/换配置必然产生新锚点。
// ---------------------------------------------------------------------------

/** 会话锚点版本号。 */
export const SESSION_ANCHOR_VERSION: number = 1;
/** 锚点纪元与运行时间允许的最大漂移（超过则判锚点过期，走 legacy 回退）。 */
export const SESSION_ANCHOR_MAX_DRIFT_MS: number = 120000;

/** VPN 启动成功点写入的不可变会话锚点（仅身份与字节数，无端点无日志）。 */
export interface SessionAnchor {
  v: number;
  sessionId: string;
  profileId: string;
  startedAtMs: number;
  startUp: number;
  startDown: number;
}

/** 会话决议输入（全部来自既有 RPC 与锚点文件，无新增 RPC）。 */
export interface SessionResolveInput {
  tunnelRunning: boolean;
  profileId: string;
  /** GetVpnRunTime 毫秒数；不可用传 null（此时只能信任有效锚点）。 */
  runtimeMs: number | null;
  nowMs: number;
  anchor: SessionAnchor | null;
  persisted: SessionByteBaseline | null;
  curUp: number;
  curDown: number;
}

/** 会话决议输出：身份 + 基线（已钳制 <= 当前总量）。 */
export interface SessionResolution {
  sessionId: string;
  baseUp: number;
  baseDown: number;
  anchored: boolean;
  staleAnchor: boolean;
}

/**
 *将会话绑定到生产层锚点，而非挂钟反推。
 * - 锚点有效（版本/配置一致/纪元为正）且运行时间 corroborate 未超漂移：
 *   直接采用锚点身份与启动字节，晚加入/重启回放不丢字节；
 * - 锚点过期（隧道换过而锚点没换）：staleAnchor=true，回退 legacy 纪元；
 * - 无锚点：legacy（纪元反推 + 持久化基线/首次快照），行为与此前一致；
 * - 隧道未运行/无配置/纪元不可推：返回 null（调用方视为未连接）。
 */
export function resolveSessionAnchor(input: SessionResolveInput): SessionResolution | null {
  if (!input.tunnelRunning || !input.profileId) {
    return null;
  }
  const a: SessionAnchor | null = input.anchor;
  if (a && a.v === SESSION_ANCHOR_VERSION && a.sessionId &&
    a.profileId === input.profileId && a.startedAtMs > 0) {
    let fresh: boolean = true;
    if (input.runtimeMs !== null && input.runtimeMs >= 0) {
      const expected: number = input.nowMs - a.startedAtMs;
      let drift: number = input.runtimeMs - expected;
      if (drift < 0) {
        drift = -drift;
      }
      fresh = drift <= SESSION_ANCHOR_MAX_DRIFT_MS;
    }
    if (fresh) {
      let baseUp: number = a.startUp >= 0 ? a.startUp : 0;
      let baseDown: number = a.startDown >= 0 ? a.startDown : 0;
      if (baseUp > input.curUp) {
        baseUp = input.curUp;
      }
      if (baseDown > input.curDown) {
        baseDown = input.curDown;
      }
      const res: SessionResolution = {
        sessionId: a.sessionId, baseUp: baseUp, baseDown: baseDown,
        anchored: true, staleAnchor: false };
      return res;
    }
    const legacyStale: SessionResolution | null = resolveLegacySession(input);
    if (legacyStale) {
      legacyStale.staleAnchor = true;
    }
    return legacyStale;
  }
  return resolveLegacySession(input);
}

function resolveLegacySession(input: SessionResolveInput): SessionResolution | null {
  if (input.runtimeMs === null) {
    return null;
  }
  const epoch: number = trafficEpochSecOf(input.runtimeMs, input.nowMs);
  if (!epoch) {
    return null;
  }
  const sessionId: string = trafficSessionIdOf(input.profileId, epoch);
  if (!sessionId) {
    return null;
  }
  let baseUp: number = input.persisted?.upload ?? input.curUp;
  let baseDown: number = input.persisted?.download ?? input.curDown;
  if (baseUp > input.curUp) {
    baseUp = input.curUp;
  }
  if (baseDown > input.curDown) {
    baseDown = input.curDown;
  }
  const res: SessionResolution = {
    sessionId: sessionId, baseUp: baseUp, baseDown: baseDown,
    anchored: false, staleAnchor: false };
  return res;
}
