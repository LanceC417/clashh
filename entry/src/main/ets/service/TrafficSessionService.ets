// TrafficSessionService：应用级共享流量会话服务（单例，引用计数）。
//
// QA 会话真相修复：会计绑定到真实隧道/会话生命周期，而非页面或首次快照。
// - 会话身份 = 扩展进程在 startCore 成功点写入的不可变锚点 sessionId
//   （profileId@startedAtMs，见 writeSessionAnchor），不再用挂钟反推纪元；
//   UI 进程重启、切页、息屏恢复都不改变；重连/换配置必然产生新锚点。
// - 总量权威 = QueryConnections 同瞬 uploadTotal/downloadTotal（含已关闭）；
// - 已关闭明细 = GetRequestList 全量历史（内核 RequestNotify 逐流 Join，含轮询间隙
//   开合并关的短连接与最后一次采样之后的字节），按 ID 精确一次冻结，多跳单 Tracker 只计一次；
// - 基线按会话持久化（filesDir/traffic_sessions.json，仅会话键与字节数，无端点无日志），
//   后打开的页面回放同一会话，首页与流量页天然一致；
// - 只重定基线，不调用全局 Reset；残差钳制 >=0；App 归因只看 process/processPath，
//   OHOS 上内核恒为空（process_other.go 平台不支持），此时显式 Unknown，不猜测。
// 全部输入来自既有 RPC，不新增 RPC，不改内核，不存 host/IP/进程名。

import { isOwnVpnActive } from './VpnNetworkStatus';
import { VpnControlService } from './VpnControlService';
import { common } from '@kit.AbilityKit';
import { fileIo } from '@kit.CoreFileKit';
import { MonthlyProfileTraffic, MonthlyTrafficGap, MonthlyTrafficSnapshot, keepLatestMonthlySnapshot, readMonthlyTraffic } from './MonthlyTrafficRecorder';
import {
  appAttributionUnavailableReason,
  ClashClient,
  I18n,
  ClashClientState,
  ConnectionInfo,
  FlowSample,
  RpcMethod,
  SessionAnchor,
  SESSION_ANCHOR_VERSION,
  SessionByteBaseline,
  SessionResolution,
  TrafficGroupBytes,
  TrafficSessionLedger,
  aggregateTrafficFlows,
  flowSampleFromConnection,
  mergeTrafficGroupMaps,
  omitRecordKey,
  resolveSessionAnchor
} from 'proxy_core';

export { MonthlyProfileTraffic, MonthlyTrafficGap } from './MonthlyTrafficRecorder';

/** 隧道状态响应（与 ClashVpnAbility 一致）。 */
interface TunnelState {
  running: boolean;
  profileId?: string;
}

/** VPN 运行时间响应。 */
interface RuntimeResponse {
  milliseconds: number;
}

/** 连接快照 payload（总量与活跃同瞬）。 */
interface ConnectionsPayload {
  downloadTotal: number;
  uploadTotal: number;
  connections?: ConnectionInfo[];
}

/** 实时速率 payload。 */
interface TrafficAccountingSample {
  connections: string;
  monthly: MonthlyTrafficSnapshot;
  anchor: SessionAnchor | null;
}

interface TrafficNowPayload {
  up: number;
  down: number;
}

/** 展示用维度行。 */
export interface SessionTrafficDimension {
  name: string;
  upload: number;
  download: number;
  flows: number;
}

/** 会话级流量状态（首页与流量页的共同唯一来源）。 */
export interface SessionTrafficState {
  connected: boolean;
  /** 会话身份 profileId@vpnStartEpochSec；未连接时为空串。 */
  sessionId: string;
  up: number;
  down: number;
  sessionUp: number;
  sessionDown: number;
  trafficMonth: string;
  monthlyTraffic: MonthlyProfileTraffic[];
  /** 本月跨月采样缺口（字节已知、月份无法归属，未计入月度行） */
  monthlyGaps: MonthlyTrafficGap[];
  byEgress: SessionTrafficDimension[];
  byRule: SessionTrafficDimension[];
  residualUp: number;
  residualDown: number;
  activeFlows: number;
  closedFlows: number;
  appAttributionAvailable: boolean;
  appAttributionReason: string;
  attributedUp: number;
  attributedDown: number;
  unattributedUp: number;
  unattributedDown: number;
  /** 本次刷新短错/未知：会话字段为上次已知值，不是归零 */
  stale: boolean;
  /** 短错原因（仅用于提示/日志，空串表示正常） */
  lastError: string;
  /** 月账本暂不可读或 RPC 尚未就绪：monthlyTraffic 可能是上次已知值 */
  monthlyStale: boolean;
}

function emptySessionTrafficState(): SessionTrafficState {
  return {
    connected: false, sessionId: '',
    up: 0, down: 0, sessionUp: 0, sessionDown: 0,
    trafficMonth: '', monthlyTraffic: [], monthlyGaps: [],
    byEgress: [], byRule: [],
    residualUp: 0, residualDown: 0,
    activeFlows: 0, closedFlows: 0,
    appAttributionAvailable: false,
    appAttributionReason: appAttributionUnavailableReason(),
    attributedUp: 0, attributedDown: 0,
    unattributedUp: 0, unattributedDown: 0,
    stale: false, lastError: '', monthlyStale: false
  };
}

export function sessionTrafficRowsOf(groups: Record<string, TrafficGroupBytes>): SessionTrafficDimension[] {
  const rows: SessionTrafficDimension[] = Object.keys(groups).map((name: string) => {
    const g: TrafficGroupBytes = groups[name];
    const row: SessionTrafficDimension = {
      name: name, upload: g.upload, download: g.download, flows: g.flows };
    return row;
  });
  rows.sort((a: SessionTrafficDimension, b: SessionTrafficDimension) =>
    (b.upload + b.download) - (a.upload + a.download));
  return rows;
}

/** 持久化基线文件版本。 */
const SESSION_BASELINES_VERSION: number = 1;
/** 持久化保留的最近会话数（仅会话键与字节数，有界）。 */
const MAX_STORED_SESSIONS: number = 8;

/** 持久化会话条目（仅字节与落盘时间，无端点无日志）。 */
interface StoredSessionEntry {
  upload: number;
  download: number;
  at: number;
}

interface StoredBaselines {
  v: number;
  sessions: Record<string, StoredSessionEntry>;
}

export class TrafficSessionService {
  private static instance: TrafficSessionService | null = null;

  static getInstance(): TrafficSessionService {
    if (!TrafficSessionService.instance) {
      TrafficSessionService.instance = new TrafficSessionService();
    }
    return TrafficSessionService.instance;
  }

  private client: ClashClient = ClashClient.getInstance();
  private context: common.Context | null = null;
  private timer: number = -1;
  private refCount: number = 0;
  private ledger: TrafficSessionLedger = new TrafficSessionLedger();
  private baselines: Record<string, SessionByteBaseline> = {};
  /** 跨进程会话锚点缓存（扩展进程在 VPN 启动成功点写入，见 writeSessionAnchor）。 */
  private anchor: SessionAnchor | null = null;
  private monthlySnapshot: MonthlyTrafficSnapshot = { month: '', rows: [], gaps: [] };
  /** 月账本读取是否处于未知态（保留上次已知值，不归零） */
  private monthlyStale: boolean = false;
  /** UI 进程账本文件读取节流：5s 内不重复读盘 */
  private lastMonthlyDiskReadAt: number = 0;
  /** 最近一次 RPC 月快照时间；连接中优先用扩展进程快照，不读盘 */
  private lastMonthlyRpcAt: number = 0;
  private readonly monthlyDiskReadIntervalMs: number = 5000;

  /** 未连接时的统一空状态（ArkTS 不支持对象 spread，逐字段构造）。 */
  private disconnectedState(): SessionTrafficState {
    const s: SessionTrafficState = emptySessionTrafficState();
    s.connected = false;
    s.trafficMonth = this.monthlySnapshot.month;
    s.monthlyTraffic = this.monthlySnapshot.rows;
    s.monthlyGaps = this.monthlySnapshot.gaps;
    s.monthlyStale = this.monthlyStale;
    return s;
  }

  /** 短错/未知态：保留上次已知会话字段，只标记 stale，不把流量或月累计归零。 */
  private staleState(reason: string): SessionTrafficState {
    const prev: SessionTrafficState = this.lastState;
    return {
      connected: prev.connected,
      sessionId: prev.sessionId,
      up: prev.up,
      down: prev.down,
      sessionUp: prev.sessionUp,
      sessionDown: prev.sessionDown,
      trafficMonth: this.monthlySnapshot.month,
      monthlyTraffic: this.monthlySnapshot.rows,
      monthlyGaps: this.monthlySnapshot.gaps,
      byEgress: prev.byEgress,
      byRule: prev.byRule,
      residualUp: prev.residualUp,
      residualDown: prev.residualDown,
      activeFlows: prev.activeFlows,
      closedFlows: prev.closedFlows,
      appAttributionAvailable: prev.appAttributionAvailable,
      appAttributionReason: prev.appAttributionReason,
      attributedUp: prev.attributedUp,
      attributedDown: prev.attributedDown,
      unattributedUp: prev.unattributedUp,
      unattributedDown: prev.unattributedDown,
      stale: true,
      lastError: reason,
      monthlyStale: this.monthlyStale
    };
  }

  /** 短错时：连接过的保留上次值；从未连接过则仍是真实的未连接状态，不制造 stale。 */
  private emitUnavailable(reason: string): void {
    if (this.lastState.connected) {
      this.emit(this.staleState(reason));
    } else {
      this.emit(this.disconnectedState());
    }
  }

  /** 账本文件每 5s 最多读一次；连接中且 RPC 月快照可用时完全不读盘。 */
  private async refreshMonthlyFromDisk(now: number): Promise<void> {
    if (!this.context) {
      return;
    }
    this.lastMonthlyDiskReadAt = now;
    const disk: MonthlyTrafficSnapshot = await readMonthlyTraffic(this.context);
    if (disk.month === '') {
      // 读取失败/损坏：保留上次已知账本与展示值，不把本月写成 0。
      this.monthlyStale = true;
      return;
    }
    this.monthlyStale = false;
    this.monthlySnapshot = keepLatestMonthlySnapshot(this.monthlySnapshot, disk, now);
  }

  /** 未连接时，仅当月账本确实变化才推送，避免每秒重复 emit 造成页面重绘。 */
  private monthlyStateChanged(previous: SessionTrafficState): boolean {
    if (previous.trafficMonth !== this.monthlySnapshot.month ||
      previous.monthlyGaps.length !== this.monthlySnapshot.gaps.length ||
      previous.monthlyStale !== this.monthlyStale) {
      return true;
    }
    const rows: MonthlyProfileTraffic[] = this.monthlySnapshot.rows;
    if (previous.monthlyTraffic.length !== rows.length) {
      return true;
    }
    for (let i = 0; i < rows.length; i++) {
      const before: MonthlyProfileTraffic = previous.monthlyTraffic[i];
      const row: MonthlyProfileTraffic = rows[i];
      if (before.profileId !== row.profileId || before.upload !== row.upload || before.download !== row.download) {
        return true;
      }
    }
    return false;
  }

  private baselinesLoaded: boolean = false;
  private lastUp: number = 0;
  private lastDown: number = 0;
  private lastState: SessionTrafficState = emptySessionTrafficState();
  private listeners: ((state: SessionTrafficState) => void)[] = [];
  private refreshPromise: Promise<void> | null = null;

  /** 启动（引用计数；首个启动者触发立即刷新与 1s 轮询）。 */
  start(context: common.Context): void {
    this.context = context;
    this.refCount += 1;
    if (this.timer >= 0) {
      this.emit(this.lastState);
      return;
    }
    this.refreshNow();
    this.timer = setInterval(() => {
      this.refreshNow();
    }, 1000);
  }

  /** 停止（引用计数归零才停轮询；账本与基线保留在内存，会话不丢失）。 */
  stop(): void {
    if (this.refCount > 0) {
      this.refCount -= 1;
    }
    if (this.refCount === 0 && this.timer >= 0) {
      clearInterval(this.timer);
      this.timer = -1;
    }
  }

  subscribe(cb: (state: SessionTrafficState) => void): void {
    if (!this.listeners.includes(cb)) {
      this.listeners.push(cb);
    }
    cb(this.lastState);
  }

  unsubscribe(cb: (state: SessionTrafficState) => void): void {
    this.listeners = this.listeners.filter((item) => item !== cb);
  }

  currentState(): SessionTrafficState {
    return this.lastState;
  }

  async refreshNow(): Promise<void> {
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
    if (!this.context) {
      this.emit(this.disconnectedState());
      return;
    }
    const nowMs: number = Date.now();
    const token = VpnControlService.observationToken();
    if (token < 0) return;
    const recentRpcMonthly: boolean = this.lastMonthlyRpcAt > 0 && nowMs - this.lastMonthlyRpcAt < 3000;
    // 连接中且 RPC 月快照可用时不读账本文件；否则最多 5s 读一次，避免 UI 进程每秒读盘。
    if (!recentRpcMonthly && nowMs - this.lastMonthlyDiskReadAt >= this.monthlyDiskReadIntervalMs) {
      await this.refreshMonthlyFromDisk(nowMs);
    }
    if (token !== VpnControlService.observationToken()) return;
    // Publish a usable (or expired) monthly bucket before potentially slow RPC reconnect
    // while disconnected. Page readers do not need to wait for a live tunnel.
    if (!this.lastState.connected && this.monthlyStateChanged(this.lastState)) {
      this.emit(this.disconnectedState());
    }
    let probedActive: boolean | null = null;
    if (this.client.getState() !== ClashClientState.Connected) {
      // 仅在确有活动 VPN 时接回控制通道。离线的每秒采样不能替下一次连接抢开 Socket。
      const active = await isOwnVpnActive();
      probedActive = active;
      if (token !== VpnControlService.observationToken()) return;
      if (active !== true) {
        if (active === false && (!this.hasEmittedState || this.lastState.connected || this.lastState.stale || this.monthlyStateChanged(this.lastState))) {
          this.hasEmittedState = true;
          this.emit(this.disconnectedState());
        }
        return;
      }
      try {
        await this.client.connect(this.context);
        if (token !== VpnControlService.observationToken()) return;
      } catch (e) {
        if (token !== VpnControlService.observationToken()) return;
        console.warn('[TrafficSessionService] 内核未连接: ' + (e as Error).message);
        // 短错：连接过的保留上次值/未知态，不把流量或月累计归零。
        this.emitUnavailable(I18n.t('traffic_core_disconnected', (e as Error).message));
        return;
      }
    }
    try {
      const tunnelRaw = await this.client.request(RpcMethod.QueryTunnelState, [], 5000);
      if (token !== VpnControlService.observationToken()) return;
      const tunnel = JSON.parse(tunnelRaw) as TunnelState;
      if (!tunnel.running) {
        if (probedActive === true || !this.hasEmittedState || this.lastState.connected || this.lastState.stale || this.monthlyStateChanged(this.lastState)) {
          this.hasEmittedState = true;
          this.emit(this.disconnectedState());
        }
        return;
      }
      let runtimeMs: number | null = null;
      try {
        const runtimeRaw = await this.client.request(RpcMethod.GetVpnRunTime, [], 5000);
        const runtime = JSON.parse(runtimeRaw) as RuntimeResponse;
        runtimeMs = runtime.milliseconds ?? null;
      } catch (e) {
        console.warn('[TrafficSessionService] 运行时间不可用: ' + (e as Error).message);
      }
      // 同 payload 内含总量 + 活跃快照 + 会话锚点：二者同瞬，无竞态。
      const connRaw = await this.client.request(RpcMethod.QueryConnections, ['with-monthly'], 5000);
      if (token !== VpnControlService.observationToken()) return;
      const sample = JSON.parse(connRaw) as TrafficAccountingSample;
      if (!sample.anchor) {
        await this.loadAnchor();
      }
      // A standalone legacy response can still show session traffic, but must not
      // mix its counter with a stale monthly snapshot collected independently.
      if (sample.monthly && sample.monthly.month && sample.monthly.month.length > 0) {
        // 扩展进程账本快照与连接总量同瞬，是月累计的权威来源；
        // 月份部分用单调守卫，避免时钟回退把已累计月份清空。
        this.monthlySnapshot = keepLatestMonthlySnapshot(this.monthlySnapshot, sample.monthly, nowMs);
        this.lastMonthlyRpcAt = nowMs;
        this.monthlyStale = false;
      } else {
        // 旧版响应或账本尚未就绪：保留上次已知值，不把本月累计显示成 0。
        this.monthlyStale = true;
      }
      const payload = JSON.parse(sample.connections ?? connRaw) as ConnectionsPayload;
      // A tracks the whole open tunnel even if C assigns bytes to subsequent profiles.
      // Treat only the same live RPC anchor as authoritative across a hot switch.
      const anchor = sample.anchor ?? this.anchor;
      const profileId = sample.anchor?.profileId ?? tunnel.profileId ?? '';
      const upTotal: number = payload.uploadTotal ?? 0;
      const downTotal: number = payload.downloadTotal ?? 0;
      await this.ensureBaselinesLoaded();
      // m01272：会话身份只认生产层锚点（VPN 启动成功点写入，不可变），
      // 不再用挂钟反推纪元；基线取锚点启动字节，晚加入/重启不丢字节。
      const sessionNowMs: number = Date.now();
      let resolution: SessionResolution | null = resolveSessionAnchor({
        tunnelRunning: true, profileId: profileId,
        runtimeMs: runtimeMs, nowMs: sessionNowMs,
        anchor: anchor, persisted: null,
        curUp: upTotal, curDown: downTotal
      });
      if (!resolution) {
        // 会话尚未就绪（锚点/基线暂不可得）：保留上次已知值并标记未知，不归零当月累计。
        this.emitUnavailable(I18n.t('traffic_session_not_ready'));
        return;
      }
      if (!resolution.anchored) {
        // legacy 路径：用持久化基线回放（若有），否则以当前总量为基线。
        const persisted = this.baselines[resolution.sessionId] ?? null;
        if (persisted) {
          const retry: SessionResolution | null = resolveSessionAnchor({
            tunnelRunning: true, profileId: profileId,
            runtimeMs: runtimeMs, nowMs: sessionNowMs,
            anchor: anchor, persisted: persisted,
            curUp: upTotal, curDown: downTotal
          });
          if (retry) {
            resolution = retry;
          }
        }
      }
      if (resolution.staleAnchor) {
        console.warn('[TrafficSessionService] 会话锚点过期（隧道换过而锚点没换），回退纪元路径');
      }
      const sessionId: string = resolution.sessionId;
      const base: SessionByteBaseline = { upload: resolution.baseUp, download: resolution.baseDown };
      const rotated: boolean = this.ledger.bindSession(sessionId, upTotal, downTotal, base);
      if (rotated) {
        // 新会话（或 UI 进程首次见到已知会话）：落盘基线，后打开的页面回放同一会话。
        this.baselines[sessionId] = base;
        this.trimBaselines();
        void this.saveBaselines();
      }
      const active: ConnectionInfo[] = payload.connections ?? [];
      let history: ConnectionInfo[] = [];
      try {
        const histRaw = await this.client.request(RpcMethod.GetRequestList, [], 8000);
        history = JSON.parse(histRaw) as ConnectionInfo[];
        if (!Array.isArray(history)) {
          history = [];
        }
      } catch (e) {
        // 历史缺失不影响总量权威：已关闭明细退化为快照差分 + 残差行。
        console.warn('[TrafficSessionService] 请求历史暂不可用: ' + (e as Error).message);
      }
      if (token !== VpnControlService.observationToken()) return;
      const activeSamples: FlowSample[] = active.map(flowSampleFromConnection);
      const historySamples: FlowSample[] = history.map(flowSampleFromConnection);
      this.ledger.observeWithHistory(upTotal, downTotal, activeSamples, historySamples);
      try {
        const nowRaw = await this.client.request(RpcMethod.QueryTrafficNow, [], 5000);
        const now = JSON.parse(nowRaw) as TrafficNowPayload;
        this.lastUp = now.up ?? 0;
        this.lastDown = now.down ?? 0;
      } catch (e) {
        console.warn('[TrafficSessionService] 速率暂不可用: ' + (e as Error).message);
      }
      if (token !== VpnControlService.observationToken()) return;
      this.emit(this.buildState(true, sessionId, upTotal, downTotal));
    } catch (e) {
      if (token !== VpnControlService.observationToken()) return;
      console.error('[TrafficSessionService] 刷新失败: ' + (e as Error).message);
      // 短错/超时：保留上次会话值与月累计，标记 stale；下次成功刷新自动恢复。
      this.emitUnavailable(I18n.t('traffic_refresh_failed', (e as Error).message));
    }
  }

  private buildState(connected: boolean, sessionId: string,
    upTotal: number, downTotal: number): SessionTrafficState {
    const active = this.ledger.activeBreakdown();
    const session = this.ledger.sessionTotals(upTotal, downTotal);
    const residual = this.ledger.residual(upTotal, downTotal);
    const mergedEgress = mergeTrafficGroupMaps(active.byEgress, this.ledger.closedByEgress());
    const mergedRule = mergeTrafficGroupMaps(active.byRule, this.ledger.closedByRule());
    const attribution = aggregateTrafficFlows(this.ledger.activeSamples());
    return {
      connected,
      sessionId,
      up: this.lastUp,
      down: this.lastDown,
      sessionUp: session.upload,
      sessionDown: session.download,
      trafficMonth: this.monthlySnapshot.month,
      monthlyTraffic: this.monthlySnapshot.rows,
      monthlyGaps: this.monthlySnapshot.gaps,
      byEgress: sessionTrafficRowsOf(mergedEgress),
      byRule: sessionTrafficRowsOf(mergedRule),
      residualUp: residual.upload,
      residualDown: residual.download,
      activeFlows: this.ledger.activeFlowCount(),
      closedFlows: this.ledger.closedFlowCount(),
      appAttributionAvailable: this.ledger.seenAppAttribution(),
      appAttributionReason: appAttributionUnavailableReason(),
      attributedUp: attribution.appAttributed.upload,
      attributedDown: attribution.appAttributed.download,
      unattributedUp: attribution.unattributed.upload,
      unattributedDown: attribution.unattributed.download,
      stale: false,
      lastError: '',
      monthlyStale: this.monthlyStale
    };
  }

  private emit(state: SessionTrafficState): void {
    this.lastState = state;
    this.listeners.forEach((cb) => cb(state));
  }

  private baselinesPath(): string {
    return (this.context as common.Context).filesDir + '/traffic_sessions.json';
  }

  /**
   * 读取跨进程会话锚点（m01272）。扩展进程在 startCore 成功后写入，
   * 与 VpnSessionStore 同目录，UI 侧每轮刷新时重读（锚点可能晚于 UI 出现）。
   * 解析成功才覆盖缓存；读取失败保留旧缓存（隧道未运行时调用方本就视为未连接）。
   */
  private async loadAnchor(): Promise<void> {
    if (!this.context) {
      return;
    }
    const path: string = (this.context as common.Context).filesDir + '/traffic_session_anchor.json';
    try {
      if (await fileIo.access(path)) {
        const parsed = JSON.parse(await fileIo.readText(path)) as SessionAnchor;
        if (parsed && parsed.v === SESSION_ANCHOR_VERSION && parsed.sessionId &&
          parsed.profileId && parsed.startedAtMs > 0) {
          this.anchor = parsed;
        }
      }
    } catch (e) {
      console.warn('[TrafficSessionService] 会话锚点读取失败（保留缓存）: ' + (e as Error).message);
    }
  }

  private async ensureBaselinesLoaded(): Promise<void> {
    if (this.baselinesLoaded || !this.context) {
      return;
    }
    this.baselinesLoaded = true;
    try {
      if (await fileIo.access(this.baselinesPath())) {
        const content = await fileIo.readText(this.baselinesPath());
        const stored = JSON.parse(content) as StoredBaselines;
        if (stored && stored.v === SESSION_BASELINES_VERSION && stored.sessions) {
          for (const k of Object.keys(stored.sessions)) {
            const v = stored.sessions[k];
            if (v && v.upload >= 0 && v.download >= 0) {
              const base: SessionByteBaseline = { upload: v.upload, download: v.download };
              this.baselines[k] = base;
            }
          }
        }
      }
    } catch (e) {
      console.warn('[TrafficSessionService] 读取会话基线失败: ' + (e as Error).message);
    }
  }

  private trimBaselines(): void {
    const keys = Object.keys(this.baselines);
    if (keys.length <= MAX_STORED_SESSIONS) {
      return;
    }
    for (let i = 0; i < keys.length - MAX_STORED_SESSIONS; i++) {
      this.baselines = omitRecordKey(this.baselines, keys[i]);
    }
  }

  private hasEmittedState: boolean = false;
  private baselinesWriteQueue: Promise<void> = Promise.resolve();

  private saveBaselines(): Promise<void> {
    if (!this.context) {
      return Promise.resolve();
    }
    const task = this.baselinesWriteQueue.then(async (): Promise<void> => {
      if (!this.context) {
        return;
      }
      try {
        const sessions: Record<string, StoredSessionEntry> = {};
        const now: number = Date.now();
        for (const k of Object.keys(this.baselines)) {
          const entry: StoredSessionEntry = {
            upload: this.baselines[k].upload, download: this.baselines[k].download, at: now };
          sessions[k] = entry;
        }
        const stored: StoredBaselines = { v: SESSION_BASELINES_VERSION, sessions };
        const path: string = this.baselinesPath();
        const tempPath: string = path + '.tmp';
        const file: fileIo.File = await fileIo.open(tempPath,
          fileIo.OpenMode.WRITE_ONLY | fileIo.OpenMode.CREATE | fileIo.OpenMode.TRUNC);
        try {
          await fileIo.write(file.fd, JSON.stringify(stored));
        } finally {
          await fileIo.close(file).catch(() => {
          });
        }
        await fileIo.rename(tempPath, path);
      } catch (e) {
        console.warn('[TrafficSessionService] 保存会话基线失败: ' + (e as Error).message);
      }
    });
    this.baselinesWriteQueue = task;
    return task;
  }
}