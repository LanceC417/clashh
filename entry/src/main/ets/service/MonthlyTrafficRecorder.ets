// 月流量账本：设备本地月口径、跨月缺口、单调月守卫与单写者落盘。
//
// 规则（与 docs/architecture/app-traffic-attribution.md 的“月账本规则”一致）：
// - 月份按设备本地时间计算，月初切换；月名格式 YYYY-MM。
// - 跨月后的首个采样只能把“上次采样→本次采样”的增量记为 gap（fromMonth/toMonth
//   均已知、字节数已知，但无法证明落在哪个月），绝不把整段增量静默计入新月份。
// - 系统时钟回退时保持已记录的更高月份与当月行，不清账、不覆盖；月份只向前推进。
// - 账本读取失败时保留原文件并重试，绝不以零账本写回；持续损坏则改名备份后重新开始。
// - 单写者（VPN 扩展）合并写：5s 节流、失败保留待写数据并定时重试、stop 时 flush 重试，
//   临时文件 + fsync + 原子 rename。
// - 展示/汇总不依赖配置仍存在：账本行 union 当前配置，已删除配置按稳定 ID 保留最后名称（无名称则使用通用标签），总额不变。

import { common } from '@kit.AbilityKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { fileIo } from '@kit.CoreFileKit';

/** 每个配置在本月的字节数。profileId 是配置仓库的稳定 uid。 */
export interface MonthlyProfileTraffic {
  profileId: string;
  upload: number;
  download: number;
}

/** 跨月采样缺口：上次采样与本次采样跨过本地月边界，字节数已知但无法归属到某一个月。 */
export interface MonthlyTrafficGap {
  profileId: string;
  fromMonth: string;
  toMonth: string;
  upload: number;
  download: number;
  /** 固定为 MONTHLY_GAP_REASON；持久化以便未来新增原因时不误读。 */
  reason: string;
}

export interface MonthlyTrafficSnapshot {
  month: string;
  rows: MonthlyProfileTraffic[];
  gaps: MonthlyTrafficGap[];
}

interface SavedMonthlyTraffic extends MonthlyTrafficSnapshot {
  version: number;
  month: string;
  rows: MonthlyProfileTraffic[];
  gaps: MonthlyTrafficGap[];
}

export interface TrafficCounters {
  up: number;
  down: number;
}

/** 展示用配置引用（只取展示所需字段，不要求配置仍存在于仓库）。 */
export interface MonthlyTrafficProfileRef {
  uid: string;
  name: string;
}

/** 索引内仅存展示元数据；不修改单写者流量账本，也不保存订阅/节点凭据。 */
export interface RetiredTrafficProfile extends MonthlyTrafficProfileRef {
  month: string;
}

/** 删除或整体替换时，在同一个配置索引事务内保留当月最后名称。 */
export function recordRetiredTrafficProfiles(old: RetiredTrafficProfile[] | undefined,
  retired: MonthlyTrafficProfileRef[], at: number): RetiredTrafficProfile[] {
  const month = localTrafficMonth(at);
  let effectiveMonth = month;
  const names: Map<string, RetiredTrafficProfile> = new Map();
  if (Array.isArray(old)) {
    old.forEach((item: RetiredTrafficProfile): void => {
      if (item && typeof item.uid === 'string' && /^[a-z0-9_-]{1,80}$/i.test(item.uid) &&
        typeof item.name === 'string' && item.name.length > 0 && item.name.length <= 80 &&
        typeof item.month === 'string' && isMonthKey(item.month) && item.month >= month) {
        if (item.month > effectiveMonth) effectiveMonth = item.month;
        names.set(item.uid, item);
      }
    });
  }
  retired.forEach((item: MonthlyTrafficProfileRef): void => {
    if (typeof item.uid === 'string' && /^[a-z0-9_-]{1,80}$/i.test(item.uid) &&
      typeof item.name === 'string' && item.name.length > 0 && item.name.length <= 80) {
      names.delete(item.uid);
      names.set(item.uid, { uid: item.uid, name: item.name, month: effectiveMonth });
    }
  });
  // 不支持按名称去重，限制仅为展示元数据大小，不影响账本字节数。
  return Array.from(names.values()).filter(item => item.month === effectiveMonth).slice(-512);
}


/** 展示行：known=false 表示配置已删除或信息不可用，但仍计入总额。 */
export interface MonthlyTrafficDisplayRow {
  profileId: string;
  name: string;
  known: boolean;
  upload: number;
  download: number;
}

/** 月演进结果（纯函数返回值：便于单测跨月与时钟回退规则）。 */
export interface LedgerMonthResolution {
  /** 记账应使用的月份：前移取新月份；回退保持已记录月份。 */
  month: string;
  /** 本地月首次比已记录月更新（需要清空本月行并落盘新月份）。 */
  rolledForward: boolean;
  /** 本地月比已记录月更旧（时钟回退）：保持账本，不清空。 */
  rolledBack: boolean;
  /** 跨月前的月份；rolledForward 时用于给下一段增量标注 gap。 */
  previousMonth: string;
}

export const MONTHLY_GAP_REASON: string = 'month-boundary';

const MONTH_PATTERN: RegExp = /^\d{4}-(0[1-9]|1[0-2])$/;
const MAX_MONTHLY_GAPS: number = 32;
const FILE_NAME: string = '/traffic_monthly.json';
const LEDGER_VERSION: number = 2;
/** 扩展进程合并写间隔：1s 采样不会变成 1s 一次 fsync+rename。 */
const WRITE_COALESCE_MS: number = 5000;
/** 写盘失败后的重试间隔；失败期间 pending 数据保留在内存。 */
const WRITE_RETRY_MS: number = 5000;
/** 首次读取失败后的重试间隔；期间拒绝以零账本覆盖文件。 */
const LOAD_RETRY_MS: number = 5000;
/** 连续读取失败次数达到该值才把文件视为损坏并改名备份，避免 IO 抖动误伤。 */
const MAX_LOAD_ATTEMPTS: number = 3;
const FLUSH_RETRY_MS: number = 200;
const FLUSH_MAX_ATTEMPTS: number = 3;

export function localTrafficMonth(at: number): string {
  const date = new Date(at);
  const month = date.getMonth() + 1;
  return String(date.getFullYear()) + '-' + (month < 10 ? '0' : '') + String(month);
}

function safeAt(at: number): number {
  return Number.isFinite(at) && at > 0 ? at : Date.now();
}

function isMonthKey(month: string): boolean {
  return MONTH_PATTERN.test(month);
}

function validBytes(value: number): boolean {
  return Number.isSafeInteger(value) && value >= 0;
}

function copyRow(row: MonthlyProfileTraffic): MonthlyProfileTraffic {
  return { profileId: row.profileId, upload: row.upload, download: row.download };
}

function copyGap(gap: MonthlyTrafficGap): MonthlyTrafficGap {
  return {
    profileId: gap.profileId, fromMonth: gap.fromMonth, toMonth: gap.toMonth,
    upload: gap.upload, download: gap.download, reason: gap.reason
  };
}

function copyRows(rows: MonthlyProfileTraffic[]): MonthlyProfileTraffic[] {
  return rows.map((row: MonthlyProfileTraffic): MonthlyProfileTraffic => copyRow(row));
}

function copyGaps(gaps: MonthlyTrafficGap[]): MonthlyTrafficGap[] {
  return gaps.map((gap: MonthlyTrafficGap): MonthlyTrafficGap => copyGap(gap));
}

function emptySnapshot(): MonthlyTrafficSnapshot {
  return { month: '', rows: [], gaps: [] };
}

function copySnapshot(snapshot: MonthlyTrafficSnapshot): MonthlyTrafficSnapshot {
  return { month: snapshot.month, rows: copyRows(snapshot.rows), gaps: copyGaps(snapshot.gaps) };
}

/** gap 只追加不修改，按完整内容去重合并即可保留磁盘滞后期间的标注。 */
export function mergeMonthlyGaps(first: MonthlyTrafficGap[], second: MonthlyTrafficGap[]): MonthlyTrafficGap[] {
  const merged: MonthlyTrafficGap[] = [];
  const seen: Set<string> = new Set<string>();
  const append = (gap: MonthlyTrafficGap): void => {
    const key = gap.profileId + '|' + gap.fromMonth + '|' + gap.toMonth + '|' +
      String(gap.upload) + '|' + String(gap.download) + '|' + gap.reason;
    if (seen.has(key)) {
      return;
    }
    seen.add(key);
    merged.push(copyGap(gap));
  };
  first.forEach(append);
  second.forEach(append);
  return merged;
}

/**
 * 月演进纯函数：本地月前移则换月；回退则保持已记录月份（不清账）；两者都没有变化时原样返回。
 * 账本月份非法（例如旧版本从未写过）时只做初始化，不算跨月。
 */
export function resolveLedgerMonth(recordedMonth: string, at: number): LedgerMonthResolution {
  const clockMonth: string = localTrafficMonth(safeAt(at));
  if (!isMonthKey(recordedMonth)) {
    return { month: clockMonth, rolledForward: false, rolledBack: false, previousMonth: '' };
  }
  if (clockMonth > recordedMonth) {
    return { month: clockMonth, rolledForward: true, rolledBack: false, previousMonth: recordedMonth };
  }
  if (clockMonth < recordedMonth) {
    return { month: recordedMonth, rolledForward: false, rolledBack: true, previousMonth: recordedMonth };
  }
  return { month: recordedMonth, rolledForward: false, rolledBack: false, previousMonth: recordedMonth };
}

/**
 * 内存快照与磁盘快照择新（UI 进程使用；扩展进程写盘有节流，磁盘可能滞后）。
 * 月份单调：取 clock、memory、disk 三者中最新的月份；时钟回退时不会把已累计月份清空。
 * gap 信息只追加，始终合并保留。
 */
export function keepLatestMonthlySnapshot(memory: MonthlyTrafficSnapshot, disk: MonthlyTrafficSnapshot,
  at: number): MonthlyTrafficSnapshot {
  const clockMonth: string = localTrafficMonth(safeAt(at));
  let target: string = clockMonth;
  if (isMonthKey(memory.month) && memory.month > target) {
    target = memory.month;
  }
  if (isMonthKey(disk.month) && disk.month > target) {
    target = disk.month;
  }
  const memoryCurrent: boolean = isMonthKey(memory.month) && memory.month === target;
  const diskCurrent: boolean = isMonthKey(disk.month) && disk.month === target;
  if (!memoryCurrent && !diskCurrent) {
    return emptySnapshot();
  }
  if (memoryCurrent && !diskCurrent) {
    return copySnapshot(memory);
  }
  if (!memoryCurrent) {
    return copySnapshot(disk);
  }
  const diskBehind: boolean = memory.rows.some((row: MonthlyProfileTraffic): boolean => {
    const persisted = disk.rows.find((item: MonthlyProfileTraffic): boolean => item.profileId === row.profileId);
    return !persisted || persisted.upload < row.upload || persisted.download < row.download;
  });
  const chosen: MonthlyTrafficSnapshot = diskBehind ? memory : disk;
  return { month: chosen.month, rows: copyRows(chosen.rows), gaps: mergeMonthlyGaps(memory.gaps, disk.gaps) };
}

/**
 * 磁盘快照的展示投影：读失败由调用方标记为未知（month=''）。
 * - 磁盘月份更新（时钟回退）：保留该账本（它是唯一可信数据）；
 * - 已进入新月份但扩展还没采样：显示新月份空账本，不回退显示旧月；
 * - 月份一致：原样返回。
 */
export function projectMonthlySnapshot(saved: MonthlyTrafficSnapshot, at: number): MonthlyTrafficSnapshot {
  if (!isMonthKey(saved.month)) {
    return emptySnapshot();
  }
  const clockMonth: string = localTrafficMonth(safeAt(at));
  if (saved.month === clockMonth) {
    return copySnapshot(saved);
  }
  if (saved.month > clockMonth) {
    return copySnapshot(saved);
  }
  return { month: clockMonth, rows: [], gaps: [] };
}

/** 汇总账本行（不依赖配置仓库：已删除配置的字节仍计入总额）。 */
export function monthlyTrafficTotals(rows: MonthlyProfileTraffic[]): TrafficCounters {
  let up: number = 0;
  let down: number = 0;
  rows.forEach((row: MonthlyProfileTraffic): void => {
    up = Math.min(Number.MAX_SAFE_INTEGER, up + row.upload);
    down = Math.min(Number.MAX_SAFE_INTEGER, down + row.download);
  });
  return { up: up, down: down };
}

export function monthlyGapTotals(gaps: MonthlyTrafficGap[]): TrafficCounters {
  let up: number = 0;
  let down: number = 0;
  gaps.forEach((gap: MonthlyTrafficGap): void => {
    up = Math.min(Number.MAX_SAFE_INTEGER, up + gap.upload);
    down = Math.min(Number.MAX_SAFE_INTEGER, down + gap.download);
  });
  return { up: up, down: down };
}

/**
 * 账本行 union 当前配置：先按配置仓库顺序列出当前配置（未用流量为 0），
 * 再把账本中存在、但当前配置列表里没有的行追加为 known=false 的占位行。
 * 已删除配置的行与字节仍参与总额，不会因删除配置而消失。
 */
export function monthlyTrafficDisplayRows(rows: MonthlyProfileTraffic[], profiles: MonthlyTrafficProfileRef[],
  unknownLabel: string, retired: MonthlyTrafficProfileRef[] = [], deletedSuffix: string = ''): MonthlyTrafficDisplayRow[] {
  const bytes: Map<string, MonthlyProfileTraffic> = new Map<string, MonthlyProfileTraffic>();
  rows.forEach((row: MonthlyProfileTraffic): void => {
    bytes.set(row.profileId, copyRow(row));
  });
  const known: Set<string> = new Set<string>();
  const display: MonthlyTrafficDisplayRow[] = [];
  profiles.forEach((profile: MonthlyTrafficProfileRef): void => {
    if (known.has(profile.uid)) {
      return;
    }
    known.add(profile.uid);
    const persisted = bytes.get(profile.uid);
    display.push({
      profileId: profile.uid, name: profile.name, known: true,
      upload: persisted ? persisted.upload : 0,
      download: persisted ? persisted.download : 0
    });
  });
  const missing: MonthlyTrafficDisplayRow[] = [];
  const retiredNames: Map<string, string> = new Map();
  if (Array.isArray(retired)) {
    retired.forEach((item: MonthlyTrafficProfileRef) => {
      if (item && typeof item.uid === 'string' && typeof item.name === 'string' &&
        item.name.length > 0 && item.name.length <= 80) retiredNames.set(item.uid, item.name);
    });
  }
  rows.forEach((row: MonthlyProfileTraffic): void => {
    if (known.has(row.profileId)) {
      return;
    }
    known.add(row.profileId);
    missing.push({
      profileId: row.profileId,
      name: retiredNames.has(row.profileId) ? (retiredNames.get(row.profileId) ?? '') + deletedSuffix : '',
      known: false, upload: row.upload, download: row.download
    });
  });
  missing.sort((a: MonthlyTrafficDisplayRow, b: MonthlyTrafficDisplayRow): number => {
    const delta: number = (b.upload + b.download) - (a.upload + a.download);
    if (delta !== 0) {
      return delta;
    }
    if (a.profileId < b.profileId) {
      return -1;
    }
    return a.profileId > b.profileId ? 1 : 0;
  });
  let unnamed = 0;
  const unnamedCount = missing.filter((item: MonthlyTrafficDisplayRow) => item.name.length === 0).length;
  missing.forEach((row: MonthlyTrafficDisplayRow): void => {
    // 历史版本没有保存名称：使用普通标签，多个无名记录才加序号，不展示内部 ID。
    if (row.name.length === 0) row.name = unknownLabel + (unnamedCount > 1 ? ' ' + String(++unnamed) : '');
    display.push(row);
  });
  return display;
}

/**
 * 月累加器（纯内存、无 IO）：只统计同一配置、同一本地月内两个已知累计计数之间的增量。
 * 跨月首个可计量增量进入 gaps，而不是新月份行；时钟回退只保持月份。
 */
export class MonthlyTrafficAccumulator {
  private month: string = '';
  private rows: MonthlyProfileTraffic[] = [];
  private gaps: MonthlyTrafficGap[] = [];
  private profileId: string = '';
  private previous: TrafficCounters | null = null;
  /** 已跨月但还没见到可计量的下一采样；下一段增量只能记为缺口。 */
  private pendingGapFromMonth: string = '';

  restore(snapshot: MonthlyTrafficSnapshot): void {
    this.month = isMonthKey(snapshot.month) ? snapshot.month : '';
    this.rows = copyRows(snapshot.rows);
    this.gaps = copyGaps(snapshot.gaps);
    this.previous = null;
    this.profileId = '';
    this.pendingGapFromMonth = '';
  }

  /** 推进月份；返回本次是否发生月前移（调用方据此落盘新月份）。 */
  private roll(at: number): LedgerMonthResolution {
    const resolution: LedgerMonthResolution = resolveLedgerMonth(this.month, at);
    if (resolution.rolledForward) {
      this.month = resolution.month;
      this.rows = [];
      this.gaps = [];
      if (this.previous && this.pendingGapFromMonth.length === 0) {
        this.pendingGapFromMonth = resolution.previousMonth;
      }
    } else if (!isMonthKey(this.month)) {
      this.month = resolution.month;
    }
    return resolution;
  }

  /** 显式重定基线（启动/停止/Reset/切配置）：此前区间不算账；返回月份是否前移。 */
  begin(profileId: string, counters: TrafficCounters | null, at: number): boolean {
    const resolution: LedgerMonthResolution = this.roll(at);
    this.profileId = profileId;
    this.previous = counters && validBytes(counters.up) && validBytes(counters.down)
      ? { up: counters.up, down: counters.down } : null;
    this.pendingGapFromMonth = '';
    return resolution.rolledForward;
  }

  /** 记账一次累计计数采样；返回账本（行/缺口/月份）是否发生变化。 */
  observe(profileId: string, counters: TrafficCounters, at: number): boolean {
    if (!profileId || !validBytes(counters.up) || !validBytes(counters.down)) {
      return false;
    }
    const resolution: LedgerMonthResolution = this.roll(at);
    let changed: boolean = resolution.rolledForward;
    const crossedBoundary: boolean = this.pendingGapFromMonth.length > 0;
    const gapFromMonth: string = this.pendingGapFromMonth;
    if (!this.previous || this.profileId !== profileId) {
      this.profileId = profileId;
      this.previous = { up: counters.up, down: counters.down };
      this.pendingGapFromMonth = '';
      return changed;
    }
    // 显式重置由生产者用 begin() 括起；意外回退样本忽略且不移动基线，避免重复计数。
    if (counters.up < this.previous.up || counters.down < this.previous.down) {
      return changed;
    }
    const upload: number = counters.up - this.previous.up;
    const download: number = counters.down - this.previous.down;
    this.previous = { up: counters.up, down: counters.down };
    if (upload === 0 && download === 0) {
      if (crossedBoundary) {
        this.pendingGapFromMonth = '';
      }
      return changed;
    }
    if (crossedBoundary) {
      // 无法证明这段字节属于旧月还是新月：单独记为缺口，不计入任何月份行。
      this.gaps.push({
        profileId: profileId, fromMonth: gapFromMonth, toMonth: this.month,
        upload: upload, download: download, reason: MONTHLY_GAP_REASON
      });
      if (this.gaps.length > MAX_MONTHLY_GAPS) {
        this.gaps = this.gaps.slice(this.gaps.length - MAX_MONTHLY_GAPS);
      }
      this.pendingGapFromMonth = '';
      return true;
    }
    const row = this.rows.find((item: MonthlyProfileTraffic): boolean => item.profileId === profileId);
    if (row) {
      row.upload = Math.min(Number.MAX_SAFE_INTEGER, row.upload + upload);
      row.download = Math.min(Number.MAX_SAFE_INTEGER, row.download + download);
    } else {
      this.rows.push({ profileId: profileId, upload: upload, download: download });
    }
    return true;
  }

  snapshot(at: number): MonthlyTrafficSnapshot {
    this.roll(at);
    return { month: this.month, rows: copyRows(this.rows), gaps: copyGaps(this.gaps) };
  }
}

async function readSaved(path: string): Promise<SavedMonthlyTraffic | null> {
  try {
    if (!await fileIo.access(path)) {
      return null;
    }
    const stored = JSON.parse(await fileIo.readText(path)) as SavedMonthlyTraffic;
    if (!stored || (stored.version !== 1 && stored.version !== 2) || !isMonthKey(stored.month) ||
      !Array.isArray(stored.rows)) {
      throw new Error('Invalid traffic ledger');
    }
    const rows: MonthlyProfileTraffic[] = [];
    const seen: Set<string> = new Set<string>();
    for (const row of stored.rows) {
      if (!row || typeof row.profileId !== 'string' || !row.profileId || seen.has(row.profileId) ||
        !validBytes(row.upload) || !validBytes(row.download)) {
        throw new Error('Invalid traffic ledger row');
      }
      seen.add(row.profileId);
      rows.push({ profileId: row.profileId, upload: row.upload, download: row.download });
    }
    let gaps: MonthlyTrafficGap[] = [];
    if (stored.version === 2) {
      if (!Array.isArray(stored.gaps)) {
        throw new Error('Invalid traffic ledger gaps');
      }
      for (const gap of stored.gaps) {
        if (!gap || typeof gap.profileId !== 'string' || !gap.profileId || !isMonthKey(gap.fromMonth) ||
          !isMonthKey(gap.toMonth) || gap.fromMonth > gap.toMonth || !validBytes(gap.upload) ||
          !validBytes(gap.download) || typeof gap.reason !== 'string' || !gap.reason) {
          throw new Error('Invalid traffic ledger gap');
        }
        gaps.push(copyGap(gap));
      }
      if (gaps.length > MAX_MONTHLY_GAPS) {
        gaps = gaps.slice(gaps.length - MAX_MONTHLY_GAPS);
      }
    }
    return { version: LEDGER_VERSION, month: stored.month, rows: rows, gaps: gaps };
  } catch (error) {
    // 上层负责提示/回滚，保留原始异常，不能将失败当成成功。
    throw error as Error;
  }
}

/** 只读：空 month 表示账本无法读取，而不是本月 0 用量。 */
export async function readMonthlyTraffic(context: common.Context): Promise<MonthlyTrafficSnapshot> {
  try {
    const saved = await readSaved(context.filesDir + FILE_NAME);
    if (!saved) {
      return { month: localTrafficMonth(Date.now()), rows: [], gaps: [] };
    }
    return projectMonthlySnapshot(saved, Date.now());
  } catch (_) {
    return emptySnapshot();
  }
}

interface PendingMonthlyBegin {
  profileId: string;
  counters: TrafficCounters | null;
  at: number;
}

function flushDelay(ms: number): Promise<void> {
  return new Promise<void>((resolve) => {
    setTimeout(() => {
      resolve();
    }, ms);
  });
}

/** 单写者（VPN 扩展进程）账本记录器；UI 进程只用 readMonthlyTraffic 只读。 */
export class MonthlyTrafficRecorder {
  private readonly ledger: MonthlyTrafficAccumulator = new MonthlyTrafficAccumulator();
  private readonly path: string;
  private loaded: boolean = false;
  private loading: boolean = false;
  private loadAttempts: number = 0;
  private loadRetryTimer: number = -1;
  /** 账本曾读失败时暂存显式基线，读取成功后回放，保证不因读错误丢账。 */
  private pendingBegin: PendingMonthlyBegin | null = null;
  private pending: string = '';
  private writing: Promise<void> | null = null;
  private writeTimer: number = -1;
  private disposed: boolean = false;

  constructor(context: common.Context) {
    this.path = context.filesDir + FILE_NAME;
  }

  dispose(): void {
    this.disposed = true;
    this.cancelScheduledWrite();
    if (this.loadRetryTimer >= 0) {
      clearTimeout(this.loadRetryTimer);
      this.loadRetryTimer = -1;
    }
  }

  async load(): Promise<void> {
    if (this.loaded || this.loading || this.disposed) {
      return;
    }
    this.loading = true;
    let needsRetry: boolean = false;
    try {
      const saved = await readSaved(this.path);
      if (saved) {
        this.ledger.restore({ month: saved.month, rows: saved.rows, gaps: saved.gaps });
      }
      this.loaded = true;
      this.loadAttempts = 0;
      if (this.loadRetryTimer >= 0) {
        clearTimeout(this.loadRetryTimer);
        this.loadRetryTimer = -1;
      }
      const pending: PendingMonthlyBegin | null = this.pendingBegin;
      this.pendingBegin = null;
      if (pending && this.ledger.begin(pending.profileId, pending.counters, pending.at)) {
        this.markDirty(pending.at);
      }
    } catch (_) {
      this.loadAttempts += 1;
      console.warn('[MonthlyTrafficRecorder] 本月流量账本暂不可读取（第 ' + String(this.loadAttempts) +
        ' 次），保留原文件，未以零账本覆盖');
      if (this.loadAttempts >= MAX_LOAD_ATTEMPTS) {
        needsRetry = !(await this.quarantineUnreadable());
      } else {
        needsRetry = true;
      }
    } finally {
      this.loading = false;
    }
    if (needsRetry && !this.disposed) {
      this.scheduleLoadRetry();
    }
  }

  /**
   * 连续多次读失败才视为损坏：把原文件改名备份（不删除、不覆盖），
   * 然后以空账本继续，避免一个坏文件永久停记账；rename 也失败时返回 false 交由调用方重试。
   */
  private async quarantineUnreadable(): Promise<boolean> {
    const backup: string = this.path + '.corrupt.' + String(Date.now());
    try {
      await fileIo.rename(this.path, backup);
    } catch (_) {
      console.warn('[MonthlyTrafficRecorder] 损坏账本备份失败，继续保留原文件并重试读取');
      this.loadAttempts = 0;
      return false;
    }
    console.warn('[MonthlyTrafficRecorder] 账本连续不可读，已备份到 ' + backup + ' 并以空账本继续');
    this.loadAttempts = 0;
    this.ledger.restore(emptySnapshot());
    this.loaded = true;
    const pending: PendingMonthlyBegin | null = this.pendingBegin;
    this.pendingBegin = null;
    if (pending && this.ledger.begin(pending.profileId, pending.counters, pending.at)) {
      this.markDirty(pending.at);
    }
    return true;
  }

  private scheduleLoadRetry(): void {
    if (this.loaded || this.loading || this.disposed || this.loadRetryTimer >= 0) {
      return;
    }
    this.loadRetryTimer = setTimeout(() => {
      this.loadRetryTimer = -1;
      void this.load();
    }, LOAD_RETRY_MS);
  }

  begin(profileId: string, counters: TrafficCounters | null, at: number): void {
    if (!this.loaded) {
      this.pendingBegin = { profileId: profileId, counters: counters, at: at };
      if (!this.loading) {
        void this.load();
      }
      return;
    }
    if (this.ledger.begin(profileId, counters, at)) {
      this.markDirty(at);
    }
  }

  observe(profileId: string, counters: TrafficCounters, at: number): void {
    if (!this.loaded) {
      // 账本不可读期间不写零；基线保存在 pendingBegin/内存里，读取成功后的首个增量会补记
      // （同月补记，跨月则记为 gap）。
      return;
    }
    if (this.ledger.observe(profileId, counters, at)) {
      this.markDirty(at);
    }
  }

  currentSnapshot(at: number): MonthlyTrafficSnapshot {
    return this.loaded ? this.ledger.snapshot(at) : emptySnapshot();
  }

  private markDirty(at: number): void {
    if (!this.loaded) {
      return;
    }
    const snapshot: MonthlyTrafficSnapshot = this.ledger.snapshot(at);
    const stored: SavedMonthlyTraffic = {
      version: LEDGER_VERSION, month: snapshot.month, rows: snapshot.rows, gaps: snapshot.gaps
    };
    this.pending = JSON.stringify(stored);
    this.scheduleWrite(WRITE_COALESCE_MS);
  }

  private scheduleWrite(delayMs: number): void {
    if (this.writeTimer >= 0 || this.writing) {
      return;
    }
    this.writeTimer = setTimeout(() => {
      this.writeTimer = -1;
      this.write();
    }, delayMs);
  }

  private cancelScheduledWrite(): void {
    if (this.writeTimer >= 0) {
      clearTimeout(this.writeTimer);
      this.writeTimer = -1;
    }
  }

  private write(): void {
    if (this.writing || !this.pending) {
      return;
    }
    this.writing = this.drain();
  }

  private async drain(): Promise<void> {
    let failed: boolean = false;
    try {
      while (this.pending) {
        const serialized: string = this.pending;
        const temporary: string = this.path + '.tmp';
        const f = await fileIo.open(temporary, fileIo.OpenMode.WRITE_ONLY |
          fileIo.OpenMode.CREATE | fileIo.OpenMode.TRUNC);
        try {
          await fileIo.write(f.fd, serialized);
          await fileIo.fsync(f.fd);
        } finally {
          await fileIo.close(f);
        }
        try {
          await fileIo.rename(temporary, this.path);
        } catch (error) {
          // 个别文件系统不允许 rename 覆盖已有文件：退回“先删旧文件再改名”。
          if ((error as BusinessError).code !== 13900015) {
            throw error as Error;
          }
          try {
            await fileIo.unlink(this.path);
          } catch (unlinkError) {
            // 目标不存在时继续尝试 rename。
          }
          await fileIo.rename(temporary, this.path);
        }
        if (this.pending === serialized) {
          this.pending = '';
        }
      }
    } catch (_) {
      failed = true;
      console.warn('[MonthlyTrafficRecorder] 本月流量账本写入失败，保留未落盘数据并定时重试');
    } finally {
      this.writing = null;
    }
    if (failed && this.pending && !this.disposed) {
      this.scheduleWrite(WRITE_RETRY_MS);
    }
  }

  /** 停止 VPN 前调用：取消失败重试定时器并立即重试，最多 3 次，失败数据仍保留在 pending。 */
  async flush(): Promise<void> {
    this.cancelScheduledWrite();
    for (let attempt = 0; attempt < FLUSH_MAX_ATTEMPTS; attempt++) {
      if (this.writing) {
        await this.writing;
      }
      if (this.pending) {
        this.write();
        if (this.writing) {
          await this.writing;
        }
      }
      if (!this.pending) {
        return;
      }
      if (attempt < FLUSH_MAX_ATTEMPTS - 1) {
        await flushDelay(FLUSH_RETRY_MS);
      }
    }
    console.warn('[MonthlyTrafficRecorder] flush 未能在停止前落盘，数据保留在内存等待下次重试');
  }
}
