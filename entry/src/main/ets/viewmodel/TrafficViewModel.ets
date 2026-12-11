// TrafficViewModel：流量页数据模型（共享会话服务的薄订阅层）。
// 数字的唯一来源是 TrafficSessionService：会话身份绑定隧道真实纪元，
// 总量权威、已关闭明细来自内核全量历史；切页/后打开/恢复都不重置会话。
// 计数语义见 TrafficSessionService 与 proxy_core 通用账本。

import { TrafficGroupBytes } from 'proxy_core';
import { common } from '@kit.AbilityKit';
import {
  MonthlyProfileTraffic,
  MonthlyTrafficGap,
  SessionTrafficDimension,
  SessionTrafficState,
  TrafficSessionService
} from '../service/TrafficSessionService';

/** 展示用维度行。 */
export interface TrafficDimensionRow {
  /** 分组名（出口名 / 规则名） */
  name: string;
  /** 上行字节 */
  upload: number;
  /** 下行字节 */
  download: number;
  /** 流数 */
  flows: number;
}

/** 流量页状态。 */
export interface TrafficPageState {
  /** 内核是否已连接 */
  connected: boolean;
  /** 会话身份（profileId@vpnStartEpochSec），未连接时为空串 */
  sessionId: string;
  /** 上行速率（B/s） */
  up: number;
  /** 下行速率（B/s） */
  down: number;
  /** 会话累计上行（B） */
  sessionUp: number;
  /** 会话累计下行（B） */
  sessionDown: number;
  /** 按实际出口分（活跃最新 + 已关闭冻结合并，按总量降序） */
  byEgress: TrafficDimensionRow[];
  /** 按匹配规则分（活跃最新 + 已关闭冻结合并，按总量降序） */
  byRule: TrafficDimensionRow[];
  /** 未被明细覆盖的会话字节：轮询间隙开合并关的短连接，显式未知 */
  residualUp: number;
  /** 未被明细覆盖的会话字节（下行） */
  residualDown: number;
  /** 当前活跃流数 */
  activeFlows: number;
  /** 已关闭冻结流数 */
  closedFlows: number;
  /** 会话内是否见过可复现的 App 归因 */
  appAttributionAvailable: boolean;
  /** 归因不可用时的统一说明 */
  appAttributionReason: string;
  /** 有归因字节上行（仅当前活跃流中真实带归因的部分） */
  attributedUp: number;
  /** 有归因字节下行 */
  attributedDown: number;
  /** 无归因字节上行 */
  unattributedUp: number;
  /** 无归因字节下行 */
  unattributedDown: number;
  /** 月账本月份（YYYY-MM）；空串表示账本未知 */
  trafficMonth?: string;
  /** 本月每配置用量（含已删除配置的行；汇总不依赖当前配置仍存在） */
  monthlyTraffic?: MonthlyProfileTraffic[];
  /** 跨月采样缺口（字节已知、月份无法归属，未计入月度行） */
  monthlyGaps?: MonthlyTrafficGap[];
  /** 本次刷新处于短错/未知态：会话字段为上次已知值而非归零 */
  stale?: boolean;
  /** 短错原因（空串表示正常） */
  lastError?: string;
  /** 月账本暂不可读/未就绪：monthlyTraffic 可能为上次已知值 */
  monthlyStale?: boolean;
}

function toRows(rows: SessionTrafficDimension[]): TrafficDimensionRow[] {
  return rows.map((r: SessionTrafficDimension) => {
    const row: TrafficDimensionRow = {
      name: r.name, upload: r.upload, download: r.download, flows: r.flows };
    return row;
  });
}

function toPageState(s: SessionTrafficState): TrafficPageState {
  return {
    connected: s.connected, sessionId: s.sessionId,
    up: s.up, down: s.down, sessionUp: s.sessionUp, sessionDown: s.sessionDown,
    byEgress: toRows(s.byEgress), byRule: toRows(s.byRule),
    residualUp: s.residualUp, residualDown: s.residualDown,
    activeFlows: s.activeFlows, closedFlows: s.closedFlows,
    appAttributionAvailable: s.appAttributionAvailable,
    appAttributionReason: s.appAttributionReason,
    attributedUp: s.attributedUp, attributedDown: s.attributedDown,
    unattributedUp: s.unattributedUp, unattributedDown: s.unattributedDown,
    trafficMonth: s.trafficMonth,
    monthlyTraffic: s.monthlyTraffic,
    monthlyGaps: s.monthlyGaps,
    stale: s.stale,
    lastError: s.lastError,
    monthlyStale: s.monthlyStale
  };
}

/** 分组表转展示行（按总量降序，保留导出以兼容既有调用）。 */
export function trafficRowsOf(groups: Record<string, TrafficGroupBytes>): TrafficDimensionRow[] {
  const rows: TrafficDimensionRow[] = Object.keys(groups).map((name: string) => {
    const g: TrafficGroupBytes = groups[name];
    const row: TrafficDimensionRow = {
      name: name, upload: g.upload, download: g.download, flows: g.flows };
    return row;
  });
  rows.sort((a: TrafficDimensionRow, b: TrafficDimensionRow) =>
    (b.upload + b.download) - (a.upload + a.download));
  return rows;
}

export class TrafficViewModel {
  private service: TrafficSessionService = TrafficSessionService.getInstance();
  private listener: ((state: SessionTrafficState) => void) | null = null;

  /** 状态监听回调 */
  onStateChange: ((state: TrafficPageState) => void) | null = null;

  /** 启动订阅（引用计数，账本与会话保留，会话不丢失） */
  start(context: common.Context): void {
    if (!this.listener) {
      this.listener = (s: SessionTrafficState) => {
        this.onStateChange?.(toPageState(s));
      };
    }
    this.service.subscribe(this.listener);
    this.service.start(context);
  }

  /** 停止订阅（只减引用计数，不丢会话） */
  stop(): void {
    if (this.listener) {
      this.service.unsubscribe(this.listener);
    }
    this.service.stop();
  }

  /** 立即刷新一次（合并并发调用） */
  async refreshNow(): Promise<void> {
    await this.service.refreshNow();
  }
}