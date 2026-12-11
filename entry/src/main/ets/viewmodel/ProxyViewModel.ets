// ProxyViewModel：代理页 / 工具页数据模型
// 负责获取代理组、切换节点、延迟（测速，不是健康检查）以及请求记录/连接列表的状态归并。
//
// 本文件后半部分导出可直接本地单测的纯逻辑（parseChangeProxyResult、readDelayValue、
// readBatchDelayValues、batchHealthCheckTimeoutMs、DelayTestBook、resolveDelayDisplay、
// RequestHistoryStore、ConnectionListStore）。页面只做渲染与用户操作入口，避免把
// 分页/上限/错误保留/返回值解析等规则散落在 @Component 里而无法测试。

import { ClashClient, ConnectionInfo, RpcMethod, ProxyGroup, Proxy, isProxyGroup } from 'proxy_core';
import { common } from '@kit.AbilityKit';
import { ProfileRepository, ProfileStoreData } from '../service/ProfileRepository';
import { ensureCoreProfile } from '../service/CoreSession';
import { saveRuntimeMode } from '../service/RuntimeSettings';

/** /proxies 响应结构 */
interface ProxiesResponse {
  proxies?: Record<string, Proxy>;
  mode?: string;
}

/** 延迟测速响应（内核返回 {"name":..,"value":..} 或 {"delay":..}，单位毫秒） */
interface DelayResponse {
  name?: string;
  value?: number;
  delay?: number;
}

/** ChangeProxy 返回值（VpnAbility 成功时返回 {"status":"ok"}，内核本身成功返回空串） */
interface ChangeProxyResponse {
  status?: string;
  error?: string;
  message?: string;
}

/** 连接列表响应（mihomo /connections 结构） */
interface ConnectionsPayload {
  connections?: ConnectionInfo[];
  uploadTotal?: number;
  downloadTotal?: number;
}

// ===== 可测纯逻辑：常量 =====

/** 内核请求记录上限（proxy_core/src/flclash/hub.go maxRequestList=1000，超出裁掉最旧）。 */
export const REQUEST_HISTORY_KERNEL_LIMIT: number = 1000;
/** 请求记录每页展示条数：内核最多 1000 条，客户端分页避免一次渲染上千行。 */
export const REQUEST_HISTORY_PAGE_SIZE: number = 100;
/** 单节点测速时内核超时：VpnAbility testDelay 固定传 timeout:5000。 */
export const KERNEL_DELAY_TIMEOUT_MS: number = 5000;
/** 内核批量测速每轮节点数：VpnAbility testDelayBatch 固定 batchSize=8。 */
export const KERNEL_DELAY_BATCH_SIZE: number = 8;
/** 延迟结果新鲜期，与首页 HomeProxySection 的 5 分钟一致。 */
export const DELAY_STALE_AFTER_MS: number = 5 * 60 * 1000;
/** 延迟着色阈值（ms），与 HomeProxySection 一致；本文件导出给代理页复用。 */
export const DELAY_GOOD_MS: number = 280;
export const DELAY_FAIR_MS: number = 660;

/** 延迟展示四态：测速中 / 新鲜 / 陈旧 / 超时 / 从未测过。 */
export type DelayDisplayState = 'testing' | 'fresh' | 'stale' | 'timeout' | 'unknown';

/** 延迟展示结果：state 决定文案与着色，value 仅在 fresh/stale 时表示毫秒数。 */
export interface DelayDisplay {
  state: DelayDisplayState;
  value: number;
}

/** resolveDelayDisplay 的输入。 */
export interface DelayStateInput {
  /** 该节点当前是否在测速。 */
  testing: boolean;
  /** 本次会话最近一次本地测速结果（-1/0 表示超时）。 */
  localDelay?: number;
  /** 本地测速结果时间戳（毫秒）。 */
  localAt?: number;
  /** 内核 history 最后一条的延迟（毫秒，-1 表示超时）。 */
  historyDelay?: number;
  /** 内核 history 最后一条的时间戳（毫秒）。 */
  historyTime?: number;
  /** 当前时间（毫秒）。 */
  now: number;
}

/**
 * 单节点测速（延迟探测，不是健康检查）的客户端超时：必须比内核实际超时宽，
 * 否则会先于内核误报超时。内核 5s + RPC/排队余量 3s。
 */
export function singleDelayProbeTimeoutMs(): number {
  return KERNEL_DELAY_TIMEOUT_MS + 3000;
}

/**
 * 批量测速客户端超时：VpnAbility 每 8 个一批串行执行，每批最坏 5s，
 * 因此超时 = 批次数 * (5s + 批内开销 1.5s) + 固定 RPC 余量 3s。
 * 节点越多批次越多；不能沿用固定的 30s+ 假设，否则会提前超时。
 */
export function batchHealthCheckTimeoutMs(nodeCount: number): number {
  const count = nodeCount > 0 ? nodeCount : 1;
  const rounds = Math.ceil(count / KERNEL_DELAY_BATCH_SIZE);
  return rounds * (KERNEL_DELAY_TIMEOUT_MS + 1500) + 3000;
}

/**
 * 校验 ChangeProxy 的返回值。
 * 契约：内核成功返回空串；VpnAbility 将其转成 {"status":"ok"}；失败时 VpnAbility 直接抛错。
 * 这里再兜一层，只有明确的 ok/success 或空串算成功，避免“失败也写本地 selection”。
 */
export function parseChangeProxyResult(raw: string): void {
  const text = raw.trim();
  if (text.length === 0) return;
  if (text === 'ok' || text === 'success') return;
  let parsed: Object | null | undefined = undefined;
  try {
    parsed = JSON.parse(text) as Object | null;
  } catch (error) {
    throw new Error('切换失败：内核返回无法解析');
  }
  if (parsed === undefined || parsed === null || typeof parsed !== 'object') {
    throw new Error('切换失败：内核返回异常');
  }
  const data = parsed as ChangeProxyResponse;
  const status = typeof data.status === 'string' ? data.status : '';
  if (status === 'ok' || status === 'success') return;
  let detail = '';
  if (typeof data.error === 'string') {
    detail = data.error;
  } else if (typeof data.message === 'string') {
    detail = data.message;
  }
  if (detail.length === 0) {
    detail = '内核未确认切换结果';
  }
  throw new Error(detail);
}


/**
 * 解析单节点测速响应：非正数/无法解析一律按超时 -1。
 * 旧内核字段为 delay，ClashBox 为 value，两者都兼容。
 */
export function readDelayValue(raw: string): number {
  try {
    const data = JSON.parse(raw) as DelayResponse;
    return normalizeDelay(data.value, data.delay);
  } catch (error) {
    return -1;
  }
}

function normalizeDelay(value: number | undefined, delay: number | undefined): number {
  const resolved = typeof value === 'number' && value > 0 ? value
    : (typeof delay === 'number' ? delay : -1);
  return resolved > 0 ? resolved : -1;
}

/**
 * 解析批量测速响应：按请求顺序返回，长度固定为 expectedCount。
 * 元素可能是 {"value":..} / {"delay":..} / 数字 / JSON 字符串（VpnAbility 原样透传），
 * 缺失或非法一律 -1（超时），绝不能把 undefined 当成有效延迟。
 */
export function readBatchDelayValues(raw: string, expectedCount: number): number[] {
  const count = expectedCount > 0 ? expectedCount : 0;
  const values: number[] = [];
  for (let i = 0; i < count; i++) {
    values.push(-1);
  }
  let list: DelayResponse[] = [];
  try {
    list = JSON.parse(raw) as DelayResponse[];
  } catch (error) {
    return values;
  }
  if (!Array.isArray(list)) {
    return values;
  }
  const size = Math.min(count, list.length);
  for (let i = 0; i < size; i++) {
    values[i] = readBatchItem(list[i]);
  }
  return values;
}

/**
 * 批量结果元素可能被 VpnAbility 原样透传为 JSON 字符串（数组元素是字符串），
 * 也可能是 {"value":..}/{"delay":..} 对象；两种都要解析，缺失/非法一律 -1（超时）。
 */
function readBatchItem(item: DelayResponse): number {
  const value = typeof item.value === 'number' ? item.value : -1;
  const delay = typeof item.delay === 'number' ? item.delay : -1;
  const resolved = value > 0 ? value : delay;
  if (resolved > 0) {
    return resolved;
  }
  // 字符串元素走到这里：String() 还原原始 JSON 文本；对象元素得到 "[object Object]"。
  const text = String(item);
  if (text.length > 1 && text.charAt(0) === '{') {
    return readDelayValue(text);
  }
  return -1;
}


/**
 * 延迟展示状态归并。
 * 优先级与首页 HomeProxySection 保持一致：测速中 > 本地测速结果 > 内核 history。
 * 本地结果超过新鲜期时 state=stale（旧值仍显示，但不能伪装成新结果）。
 */
export function resolveDelayDisplay(input: DelayStateInput): DelayDisplay {
  if (input.testing) {
    return { state: 'testing', value: -1 };
  }
  if (typeof input.localDelay === 'number') {
    const local = input.localDelay;
    if (local > 0) {
      const at = typeof input.localAt === 'number' ? input.localAt : input.now;
      const stale = input.now - at > DELAY_STALE_AFTER_MS;
      return { state: stale ? 'stale' : 'fresh', value: local };
    }
    return { state: 'timeout', value: local };
  }
  if (typeof input.historyDelay === 'number') {
    const history = input.historyDelay;
    if (history > 0) {
      const at = typeof input.historyTime === 'number' ? input.historyTime : 0;
      const stale = at <= 0 || input.now - at > DELAY_STALE_AFTER_MS;
      return { state: stale ? 'stale' : 'fresh', value: history };
    }
    return { state: 'timeout', value: history };
  }
  return { state: 'unknown', value: -1 };
}

/**
 * 测速请求守卫：同一节点可能有并发/晚到响应，旧结果不能覆盖新结果，
 * 也不能提前结束新请求的“测速中”状态。
 */
export class DelayTestBook {
  private sequence: number = 0;
  /** key -> 进行中的 token（0 表示无）。 */
  private pendingToken: Record<string, number> = {};
  /** key -> 已采纳的 token（0 表示无）。 */
  private appliedToken: Record<string, number> = {};
  /** key -> 最近采纳的延迟（毫秒，-1 表示超时）。 */
  private lastValues: Record<string, number> = {};

  /** 开始一次单节点测速，返回本次 token。 */
  begin(key: string): number {
    this.sequence += 1;
    this.pendingToken[key] = this.sequence;
    return this.sequence;
  }

  /** 开始一次批量测速，整批共用同一个 token。 */
  beginMany(keys: string[]): number {
    this.sequence += 1;
    for (let i = 0; i < keys.length; i++) {
      this.pendingToken[keys[i]] = this.sequence;
    }
    return this.sequence;
  }

  isTesting(key: string): boolean {
    return this.tokenOf(this.pendingToken[key]) > 0;
  }

  testingKeys(): string[] {
    const keys = Object.keys(this.pendingToken);
    const testing: string[] = [];
    for (let i = 0; i < keys.length; i++) {
      if (this.tokenOf(this.pendingToken[keys[i]]) > 0) {
        testing.push(keys[i]);
      }
    }
    return testing;
  }

  /**
   * 提交一次测速结果；返回 true 表示该结果已采纳。
   * 若同一节点有更新的测速仍在进行，或已采纳过更新的结果，则丢弃（旧值不能当新结果）。
   */
  finish(key: string, token: number, delay: number): boolean {
    const pending = this.tokenOf(this.pendingToken[key]);
    if (pending > token) {
      return false;
    }
    if (pending === token) {
      this.pendingToken[key] = 0;
    }
    const applied = this.tokenOf(this.appliedToken[key]);
    if (applied > token) {
      return false;
    }
    this.appliedToken[key] = token;
    this.lastValues[key] = delay > 0 ? delay : -1;
    return true;
  }

  lastValue(key: string): number {
    return typeof this.lastValues[key] === 'number' ? this.lastValues[key] : -1;
  }

  reset(): void {
    this.pendingToken = {};
    this.appliedToken = {};
    this.lastValues = {};
  }

  private tokenOf(value: number | undefined): number {
    return typeof value === 'number' && value > 0 ? value : 0;
  }
}

/** 请求记录页面状态。 */
export interface RequestHistoryState {
  /** 展示用记录：最新在前。 */
  records: ConnectionInfo[];
  /** 内核当前保存条数（不超过 1000）。 */
  total: number;
  /** 当前允许展示的条数（分页）。 */
  visible: number;
  /** 是否至少成功加载过一次。 */
  loaded: boolean;
  loading: boolean;
  /** 本次刷新失败但保留了上次数据。 */
  stale: boolean;
  error: string;
  lastSuccessAt: number;
}

/**
 * 请求记录状态归并：
 * - 成功加载：保留最新在前、按内核上限截断，并重置分页到第一页（保留用户已展开的页数）；
 * - 失败/短错：保留上次数据并标记 stale，绝不清空成“无记录”；
 * - 清空只由用户显式触发（markCleared）。
 */
export class RequestHistoryStore {
  state: RequestHistoryState = {
    records: [], total: 0, visible: REQUEST_HISTORY_PAGE_SIZE,
    loaded: false, loading: false, stale: false, error: '', lastSuccessAt: 0
  };

  beginLoad(): boolean {
    if (this.state.loading) {
      return false;
    }
    this.state.loading = true;
    this.state.error = '';
    return true;
  }

  /** 应用一次成功响应；解析失败会抛错（调用方转 failLoad，旧数据保持不变）。 */
  applyLoad(raw: string, now: number): void {
    const records = parseRequestHistory(raw);
    const visible = Math.min(
      Math.max(this.state.visible, REQUEST_HISTORY_PAGE_SIZE),
      records.length
    );
    this.state.records = records;
    this.state.total = records.length;
    this.state.visible = visible;
    this.state.loaded = true;
    this.state.loading = false;
    this.state.stale = false;
    this.state.error = '';
    this.state.lastSuccessAt = now;
  }

  failLoad(message: string): void {
    this.state.loading = false;
    this.state.error = message;
    // 已有数据时只是“上次结果”，不能因为刷新失败把列表当成空。
    this.state.stale = this.state.loaded;
  }

  /** 用户显式清空成功：立即清空本地，不等待下一次刷新。 */
  markCleared(now: number): void {
    this.state.records = [];
    this.state.total = 0;
    this.state.visible = REQUEST_HISTORY_PAGE_SIZE;
    this.state.loaded = true;
    this.state.loading = false;
    this.state.stale = false;
    this.state.error = '';
    this.state.lastSuccessAt = now;
  }

  showMore(): void {
    this.state.visible = Math.min(this.state.visible + REQUEST_HISTORY_PAGE_SIZE, this.state.records.length);
  }

  hasMore(): boolean {
    return this.state.records.length > this.state.visible;
  }

  visibleRecords(): ConnectionInfo[] {
    return this.state.records.slice(0, this.state.visible);
  }

  reset(): void {
    this.state = {
      records: [], total: 0, visible: REQUEST_HISTORY_PAGE_SIZE,
      loaded: false, loading: false, stale: false, error: '', lastSuccessAt: 0
    };
  }
}

/**
 * 解析内核请求记录（JSON 数组，追加顺序：旧 -> 新），返回最新在前的展示顺序。
 * 超过内核上限（1000）时只保留最新 1000 条，与内核裁剪规则一致。
 */
export function parseRequestHistory(raw: string): ConnectionInfo[] {
  const text = raw.trim();
  if (text.length === 0 || text === 'EOF') {
    throw new Error('内核未返回请求记录');
  }
  let parsed: Object | null | undefined = undefined;
  try {
    parsed = JSON.parse(text) as Object | null;
  } catch (error) {
    throw new Error('请求记录格式无法解析');
  }
  if (parsed === undefined || parsed === null || !Array.isArray(parsed)) {
    throw new Error('请求记录格式异常：不是数组');
  }
  const list = parsed as ConnectionInfo[];
  const kept = list.length > REQUEST_HISTORY_KERNEL_LIMIT
    ? list.slice(list.length - REQUEST_HISTORY_KERNEL_LIMIT)
    : list;
  const records: ConnectionInfo[] = [];
  for (let i = kept.length - 1; i >= 0; i--) {
    records.push(kept[i]);
  }
  return records;
}


/** 连接列表快照（保留内核 totals，错误时用于“保留上次数据”）。 */
export interface ConnectionSnapshot {
  connections: ConnectionInfo[];
  uploadTotal: number;
  downloadTotal: number;
}

/** 连接列表页面状态。 */
export interface ConnectionListState {
  connections: ConnectionInfo[];
  uploadTotal: number;
  downloadTotal: number;
  loaded: boolean;
  loading: boolean;
  stale: boolean;
  error: string;
  lastSuccessAt: number;
}

/**
 * 连接列表状态归并：
 * - 成功：整体替换为内核快照；
 * - 失败/内核未连接：保留上次列表与计数，标记 stale，绝不清空、不把连接数归零；
 * - 关闭单条/全部成功时才由调用方显式收缩本地列表。
 */
export class ConnectionListStore {
  state: ConnectionListState = {
    connections: [], uploadTotal: 0, downloadTotal: 0,
    loaded: false, loading: false, stale: false, error: '', lastSuccessAt: 0
  };

  beginLoad(): boolean {
    if (this.state.loading) {
      return false;
    }
    this.state.loading = true;
    this.state.error = '';
    return true;
  }

  applySnapshot(raw: string, now: number): void {
    const snapshot = parseConnections(raw);
    this.state.connections = snapshot.connections;
    this.state.uploadTotal = snapshot.uploadTotal;
    this.state.downloadTotal = snapshot.downloadTotal;
    this.state.loaded = true;
    this.state.loading = false;
    this.state.stale = false;
    this.state.error = '';
    this.state.lastSuccessAt = now;
  }

  failLoad(message: string): void {
    this.state.loading = false;
    this.state.error = message;
    // 保留上次数据；只有从未成功加载时才没有可展示内容。
    this.state.stale = this.state.loaded;
  }

  /** 用户显式关闭全部成功。 */
  markCleared(now: number): void {
    this.state.connections = [];
    this.state.uploadTotal = 0;
    this.state.downloadTotal = 0;
    this.state.loaded = true;
    this.state.loading = false;
    this.state.stale = false;
    this.state.error = '';
    this.state.lastSuccessAt = now;
  }

  /** 单条关闭成功：只移除该条，其余列表与计数保持不变。 */
  removeOne(id: string): boolean {
    const next: ConnectionInfo[] = [];
    let removed = false;
    for (let i = 0; i < this.state.connections.length; i++) {
      const item = this.state.connections[i];
      if (item.id === id) {
        removed = true;
        continue;
      }
      next.push(item);
    }
    if (removed) {
      this.state.connections = next;
    }
    return removed;
  }

  connectionCount(): number {
    return this.state.connections.length;
  }

  reset(): void {
    this.state = {
      connections: [], uploadTotal: 0, downloadTotal: 0,
      loaded: false, loading: false, stale: false, error: '', lastSuccessAt: 0
    };
  }
}

/**
 * 解析内核连接列表：标准结构为 {connections:[], uploadTotal, downloadTotal}；
 * 也容忍直接返回数组（旧内核/简化实现），此时 totals 记为 0。
 */
export function parseConnections(raw: string): ConnectionSnapshot {
  const text = raw.trim();
  if (text.length === 0 || text === 'EOF') {
    throw new Error('内核未返回连接列表');
  }
  let parsed: Object | null | undefined = undefined;
  try {
    parsed = JSON.parse(text) as Object | null;
  } catch (error) {
    throw new Error('连接列表格式无法解析');
  }
  if (parsed === undefined || parsed === null) {
    throw new Error('连接列表格式异常');
  }
  if (Array.isArray(parsed)) {
    return { connections: parsed as ConnectionInfo[], uploadTotal: 0, downloadTotal: 0 };
  }
  if (typeof parsed !== 'object') {
    throw new Error('连接列表格式异常：不是对象');
  }
  const response = parsed as ConnectionsPayload;
  if (!Array.isArray(response.connections)) {
    throw new Error('连接列表格式异常：缺少 connections');
  }
  const uploadTotal = typeof response.uploadTotal === 'number' ? response.uploadTotal : 0;
  const downloadTotal = typeof response.downloadTotal === 'number' ? response.downloadTotal : 0;
  return { connections: response.connections, uploadTotal, downloadTotal };
}


// ===== 以下为带 UI 状态的数据模型 =====

// 内核单节点测速超时见 KERNEL_DELAY_TIMEOUT_MS（VpnAbility 传 timeout:5000）。
// 测速期间轮询内核 history 的间隔，让结果边测边显示。
const POLL_INTERVAL_MS = 1200;
// 扩展启动可能等待系统许可；首页不能一直显示加载动画。
const GROUP_LOADING_DISPLAY_MS = 5000;

export class ProxyViewModel {
  private client: ClashClient;
  private repository: ProfileRepository | null = null;
  private profileUid: string = '';
  private context: common.Context | null = null;

  /** 代理组列表 */
  groups: ProxyGroup[] = [];
  /** 全部代理（含节点） */
  proxies: Record<string, Proxy> = {};
  /**
   * 本次会话最近一次测速结果（毫秒，-1 表示超时）。
   * 内核 /proxies 的 history 由测速协程异步写入，测速刚结束时可能还查不到；
   * 这里直接用 RPC 返回值兜底，保证 loading 一结束就能看到数字。
   */
  delays: Record<string, number> = {};
  /** 本地测速结果的时间戳（毫秒）：用于把超过新鲜期的旧结果标记为 stale。 */
  private delayAt: Record<string, number> = {};
  /** 测速请求守卫：晚到的旧结果不得覆盖新结果。 */
  private delayBook: DelayTestBook = new DelayTestBook();
  /** 当前模式 */
  mode: string = 'rule';
  /** 搜索关键字 */
  keyword: string = '';
  /** 测速中的节点 */
  testing: Set<string> = new Set();
  /** 展开的组 */
  expanded: Set<string> = new Set();
  /** 页面加载状态与可展示错误。 */
  loading: boolean = false;
  error: string = '';
  hasProfile: boolean = false;
  waitingForCore: boolean = false;
  private refreshEpoch: number = 0;

  /** 数据变化回调 */
  onChange: (() => void) | null = null;

  /** 测速期间的 history 轮询定时器（-1 表示未启动）。 */
  private polling: number = -1;
  private pollBusy: boolean = false;

  constructor() {
    this.client = ClashClient.getInstance();
  }

  /** 刷新代理列表；silent=true 时已有旧数据，不进 loading，后台静默更新。 */
  async refresh(context: common.UIAbilityContext, silent: boolean = false): Promise<void> {
    const epoch = ++this.refreshEpoch;
    this.context = context;
    this.loading = !silent && this.groups.length === 0;
    this.error = '';
    this.waitingForCore = false;
    this.notify();
    const loadingTimer = setTimeout(() => {
      if (epoch === this.refreshEpoch) {
        this.loading = false;
        this.waitingForCore = this.groups.length === 0;
        this.notify();
      }
    }, GROUP_LOADING_DISPLAY_MS);
    try {
      const repository = new ProfileRepository(context);
      const store: ProfileStoreData = await repository.list();
      if (epoch !== this.refreshEpoch) {
        return;
      }
      this.repository = repository;
      this.hasProfile = store.current.length > 0;
      if (store.current !== this.profileUid) {
        // 配置切换后旧配置的节点/测速结果全部失效，避免显示上一份配置的旧值。
        this.delays = {};
        this.delayAt = {};
        this.delayBook.reset();
        this.syncTesting();
        this.testingGroup = '';
        this.groups = [];
        this.proxies = {};
        this.expanded.clear();
        this.profileUid = store.current;
        this.notify();
      }
      if (!this.hasProfile) {
        return;
      }
      const client = await ensureCoreProfile(context, store.current);
      if (epoch !== this.refreshEpoch) {
        return;
      }
      await this.queryGroups(epoch, client);
      if (epoch === this.refreshEpoch) {
        this.client = client;
      }
    } catch (e) {
      if (epoch === this.refreshEpoch) {
        this.error = (e as Error).message;
        console.error('[ProxyViewModel] 刷新失败:', this.error);
        // 已确认是同一配置时保留已加载的代理组。
      }
    } finally {
      clearTimeout(loadingTimer);
      if (epoch === this.refreshEpoch) {
        this.loading = false;
        this.waitingForCore = false;
        this.notify();
      }
    }
  }

  /** 切换 mihomo 运行模式。 */
  async setMode(mode: string): Promise<void> {
    try {
      await this.client.request(RpcMethod.SetOptionState, [JSON.stringify({ mode })]);
      this.mode = mode;
      // 持久化，避免重启后回到配置文件里的模式。
      if (this.context) {
        await saveRuntimeMode(this.context, mode);
      } else {
        console.warn('[ProxyViewModel] context 未就绪，模式切换未持久化，重启后将回到旧模式');
      }
      this.notify();
    } catch (error) {
      console.error('[ProxyViewModel] 模式切换失败:', (error as Error).message);
    }
  }

  /**
   * 切换节点。
   * 失败语义：内核/VpnAbility 明确失败时抛错，且不写本地 selection（页面仍显示旧节点）；
   * 切换成功后的持久化与刷新是 best-effort，失败只记录告警，不能误报“切换失败”。
   */
  async selectProxy(groupName: string, proxyName: string): Promise<void> {
    const raw = await this.client.request(RpcMethod.ChangeProxy, [groupName, proxyName]);
    // 成功时内核返回空串（VpnAbility 转成 {"status":"ok"}）；其他结构按失败处理。
    parseChangeProxyResult(raw);
    // 先落地本地选择：后续刷新失败也不能退回旧节点。
    this.applySelectionLocally(groupName, proxyName);
    this.notify();
    if (this.repository && this.profileUid.length > 0) {
      try {
        await this.repository.setProxySelection(this.profileUid, groupName, proxyName);
      } catch (error) {
        console.warn('[ProxyViewModel] 节点选择持久化失败（内核已切换）: ' + (error as Error).message);
      }
    }
    try {
      await this.queryGroups();
    } catch (error) {
      console.warn('[ProxyViewModel] 切换后刷新代理组失败: ' + (error as Error).message);
    }
    this.notify();
  }

  /** 本地立即落地选择：组对象与 proxies 映射引用同一批对象。 */
  private applySelectionLocally(groupName: string, proxyName: string): void {
    for (let i = 0; i < this.groups.length; i++) {
      if (this.groups[i].name === groupName) {
        this.groups[i].now = proxyName;
      }
    }
  }

  /**
   * 单节点测速（URL 延迟，不是健康检查）：失败必须落 -1（超时），
   * 且只有最新一次测速的返回才会写入 delays，旧结果不能显示成新结果。
   */
  async testDelay(name: string): Promise<number> {
    const token = this.delayBook.begin(name);
    this.syncTesting();
    this.notify();
    let delay = -1;
    try {
      const raw = await this.client.request(RpcMethod.HealthCheck, [name], singleDelayProbeTimeoutMs());
      delay = readDelayValue(raw);
    } catch (e) {
      console.warn('[ProxyViewModel] 测速失败: ' + (e as Error).message);
      delay = -1;
    }
    const applied = this.delayBook.finish(name, token, delay);
    if (applied) {
      this.delays[name] = delay;
      this.delayAt[name] = Date.now();
    }
    this.syncTesting();
    // 先落地结果与 loading 状态，再去对齐内核 history。
    // history 由内核测速协程写入，查得太早会拿到空数据，界面就停在 “--”。
    this.notify();
    try {
      await this.queryGroups();
    } catch (error) {
      console.warn('[ProxyViewModel] 测速后刷新失败: ' + (error as Error).message);
    }
    this.notify();
    return applied ? delay : this.localDelayOf(name);
  }

  /** 批量测速（组内全部节点） */
  testingGroup: string = '';

  async testGroup(group: ProxyGroup): Promise<void> {
    // 进入测速状态，界面把按钮换成转圈；重复点击被忽略。
    if (this.testingGroup.length > 0) return;
    this.testingGroup = group.name;
    const names: string[] = group.all.slice();
    const token = this.delayBook.beginMany(names);
    this.syncTesting();
    this.notify();
    // 整组可能要几十秒，期间轮询 history，节点测完一个就显示一个。
    this.startPolling();
    try {
      const timeout = batchHealthCheckTimeoutMs(names.length);
      const raw = await this.client.request(RpcMethod.HealthCheckBatch, [JSON.stringify(names)], timeout);
      const values = readBatchDelayValues(raw, names.length);
      this.applyBatchResults(names, token, values);
    } catch (e) {
      console.warn('[ProxyViewModel] 批量测速失败: ' + (e as Error).message);
      // 整批失败时逐项落 -1（超时），不能把旧数字当成这次的结果。
      const timeouts: number[] = [];
      for (let i = 0; i < names.length; i++) {
        timeouts.push(-1);
      }
      this.applyBatchResults(names, token, timeouts);
    }
    this.syncTesting();
    this.stopPolling();
    this.testingGroup = '';
    this.notify();
    try {
      await this.queryGroups();
    } catch (error) {
      console.warn('[ProxyViewModel] 批量测速后刷新失败: ' + (error as Error).message);
    }
    this.notify();
  }

  /** 批量结果按 group.all 顺序回填；只有已采纳的结果才写入。 */
  private applyBatchResults(names: string[], token: number, values: number[]): void {
    const now = Date.now();
    for (let i = 0; i < names.length; i++) {
      const value = i < values.length ? values[i] : -1;
      if (this.delayBook.finish(names[i], token, value)) {
        this.delays[names[i]] = value;
        this.delayAt[names[i]] = now;
      }
    }
  }

  private syncTesting(): void {
    const keys = this.delayBook.testingKeys();
    const next: Set<string> = new Set();
    for (let i = 0; i < keys.length; i++) {
      next.add(keys[i]);
    }
    this.testing = next;
  }

  private localDelayOf(name: string): number {
    return typeof this.delays[name] === 'number' ? this.delays[name] : -1;
  }

  /**
   * 页面展示用的延迟：本地新结果 > 本地旧结果 > 内核 history；
   * state=stale 表示数值是旧结果（超过 DELAY_STALE_AFTER_MS），不能显示成新测速值。
   */
  delayDisplay(name: string, now: number): DelayDisplay {
    const proxy = this.proxies[name];
    let historyDelay: number | undefined = undefined;
    let historyTime: number | undefined = undefined;
    if (proxy !== undefined && proxy.history !== undefined && proxy.history.length > 0) {
      const last = proxy.history[proxy.history.length - 1];
      historyDelay = last.delay;
      historyTime = last.time;
    }
    const localDelay = typeof this.delays[name] === 'number' ? this.delays[name] : undefined;
    const localAt = typeof this.delayAt[name] === 'number' ? this.delayAt[name] : undefined;
    return resolveDelayDisplay({
      testing: this.testing.has(name),
      localDelay: localDelay,
      localAt: localAt,
      historyDelay: historyDelay,
      historyTime: historyTime,
      now: now
    });
  }

  /** 测速期间轮询内核 history，让结果边测边显示。 */
  private startPolling(): void {
    this.stopPolling();
    this.polling = setInterval(() => {
      this.pollOnce();
    }, POLL_INTERVAL_MS);
  }

  /** 页面离开或测速结束时停止轮询，避免后台空转。 */
  stopPolling(): void {
    if (this.polling !== -1) {
      clearInterval(this.polling);
      this.polling = -1;
      this.pollBusy = false;
    }
  }

  private async pollOnce(): Promise<void> {
    if (this.pollBusy) {
      return;
    }
    this.pollBusy = true;
    try {
      await this.queryGroups();
      this.notify();
    } catch (error) {
      // 轮询失败不打扰用户，下一轮会重试。
      console.warn('[ProxyViewModel] 测速轮询失败: ' + (error as Error).message);
    } finally {
      this.pollBusy = false;
    }
  }

  /** 过滤后的代理组 */
  filteredGroups(): ProxyGroup[] {
    if (!this.keyword.trim()) return this.groups;
    const kw = this.keyword.trim().toLowerCase();
    return this.groups.filter(g => {
      // 组名或成员名包含关键字
      if (g.name.toLowerCase().includes(kw)) return true;
      return g.all.some(n => n.toLowerCase().includes(kw));
    });
  }

  /** 展开/收起组 */
  toggleGroup(name: string): void {
    if (this.expanded.has(name)) {
      this.expanded.delete(name);
    } else {
      this.expanded.add(name);
    }
    this.notify();
  }

  /**
   * 首页默认展开首个相关组、其余保持折叠；已手动展开时不覆盖。
   * 纯增量方法，不改变既有刷新/测速/切换行为。
   */
  ensureDefaultExpanded(): void {
    if (this.expanded.size > 0 || this.groups.length === 0) {
      return;
    }
    this.expanded.add(this.groups[0].name);
    this.notify();
  }

  private notify(): void {
    this.onChange?.();
  }

  private async queryGroups(epoch: number = this.refreshEpoch, client: ClashClient = this.client): Promise<void> {
    const raw = await client.request(RpcMethod.QueryProxyGroup);
    if (epoch !== this.refreshEpoch) {
      return;
    }
    const data = JSON.parse(raw) as ProxiesResponse;
    // ClashBox 的 NAPI 直接返回代理映射；mihomo HTTP API 则包在 proxies 字段中。
    // 同时兼容两种结构，避免配置已经加载却被界面误判为空。
    const proxyMap = data.proxies ?? data as Record<string, Proxy>;
    this.proxies = proxyMap;
    this.mode = data.mode ?? this.mode;
    this.groups = Object.values(proxyMap)
      .filter((proxy: Proxy) => isProxyGroup(proxy.type))
      .map((proxy: Proxy) => proxy as ProxyGroup);
  }
}
