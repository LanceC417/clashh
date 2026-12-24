// DesktopMonitorService：真实网络探测、脱敏诊断导出与日志解析；不保存凭据、不自动发起探测。
import { common } from '@kit.AbilityKit';
import { fileIo, picker } from '@kit.CoreFileKit';
import { util } from '@kit.ArkTS';
import { connection, http } from '@kit.NetworkKit';
import { sanitizeLogPayload } from '../service/DiagSanitize';
import { ProbeTarget } from './DesktopSiteCatalog';
import { DesktopCoreSnapshot, MULTIPLE_ACTIVE_EGRESSES } from './DesktopCoreService';
import { errorText, formatDateTime, modeLabel } from './DesktopKit';
import { safeDiagnosticError, safeDiagnosticVersion } from './DesktopPrivacy';

// 目录单独维护；保留原有导入路径，页面/调用方仍可从本服务取得真实目标与分类元数据。
// 与现有 TrafficSessionService 的类型转发写法一致，兼容 ArkTS 编译器。
export { MONITOR_TARGETS, PROBE_CATEGORIES, ProbeCategory, ProbeTarget } from './DesktopSiteCatalog';

export type ProbeStatus = 'idle' | 'running' | 'ok' | 'http_error' | 'dns' | 'proxy' | 'connect' |
  'tls' | 'timeout' | 'http' | 'cancelled' | 'failed';

export interface ProbeRoute {
  kind: 'local' | 'tun';
  port: number;
}

export interface ProbeOutcome {
  targetId: string;
  status: ProbeStatus;
  httpStatus: number;
  latencyMs: number;
  dnsMs: number;
  tcpMs: number;
  tlsMs: number;
  httpMs: number;
  errorCode: number;
  errorDetail: string;
  checkedAt: number;
  stale: boolean;
}


export function emptyProbeOutcome(targetId: string, status: ProbeStatus = 'idle'): ProbeOutcome {
  return {
    targetId: targetId, status: status, httpStatus: 0, latencyMs: -1, dnsMs: -1, tcpMs: -1, tlsMs: -1,
    httpMs: -1, errorCode: 0, errorDetail: '', checkedAt: 0, stale: false
  };
}

interface ErrorWithCode extends Error {
  code?: number | string;
}

function validTiming(value: number | undefined): number {
  return typeof value === 'number' && Number.isFinite(value) && value > 0 ? value : 0;
}

function failureStatus(code: number): ProbeStatus {
  if (code === 2300005) return 'proxy';
  if (code === 2300006) return 'dns';
  if (code === 2300007) return 'connect';
  if (code === 2300028) return 'timeout';
  if (code === 2300001 || code === 2300003 || code === 2300008 || code === 2300009 || code === 2300016 ||
    code === 2300018 || code === 2300047 || code === 2300052 || code === 2300061) return 'http';
  if (code === 2300058 || code === 2300059 || code === 2300060 || code === 2300077) return 'tls';
  return 'failed';
}

function requestOptions(route: ProbeRoute): http.HttpRequestOptions {
  if (route.kind === 'local') {
    const proxy: connection.HttpProxy = { host: '127.0.0.1', port: route.port, exclusionList: [] };
    return {
      method: http.RequestMethod.GET,
      usingProxy: proxy,
      usingCache: false,
      connectTimeout: 5000,
      readTimeout: 7000,
      expectDataType: http.HttpDataType.STRING,
      usingProtocol: http.HttpProtocol.HTTP1_1,
      reuseConnections: false,
      maxRedirects: 0,
      maxLimit: 2 * 1024 * 1024
    };
  }
  return {
    method: http.RequestMethod.GET,
    usingProxy: false,
    usingCache: false,
    connectTimeout: 5000,
    readTimeout: 7000,
    expectDataType: http.HttpDataType.STRING,
    usingProtocol: http.HttpProtocol.HTTP1_1,
    reuseConnections: false,
    maxRedirects: 0,
    maxLimit: 2 * 1024 * 1024
  };
}

// 任意探测异常都收敛为本次目标的可展示失败；绝不让工作协程带着某个目标退出后仍留下“测试中”。
export function probeErrorOutcome(targetId: string, startedAt: number, error: Object): ProbeOutcome {
  const outcome = emptyProbeOutcome(targetId, 'failed');
  outcome.checkedAt = Date.now();
  outcome.latencyMs = Math.max(0, outcome.checkedAt - startedAt);
  const failure = error as ErrorWithCode;
  const rawCode = failure.code;
  const code = typeof rawCode === 'number' && Number.isFinite(rawCode) ? rawCode : 0;
  outcome.errorCode = code;
  outcome.status = failureStatus(code);
  outcome.errorDetail = sanitizeLogPayload(errorText(error)).replace(/[\r\n]+/g, ' ').slice(0, 180);
  return outcome;
}

// 一次用户点击对应一个会话；取消时销毁仍活动的真实 HTTP 请求。
export class ProbeSession {
  private requests: http.HttpRequest[] = [];
  private cancelled: boolean = false;

  cancel(): void {
    this.cancelled = true;
    const active: http.HttpRequest[] = this.requests.slice();
    this.requests = [];
    for (let i = 0; i < active.length; i++) {
      try {
        active[i].destroy();
      } catch (error) {
        const ignored: string = errorText(error);
        void ignored;
      }
    }
  }

  private release(request: http.HttpRequest): void {
    const index = this.requests.indexOf(request);
    if (index >= 0) this.requests.splice(index, 1);
    try {
      request.destroy();
    } catch (error) {
      const ignored: string = errorText(error);
      void ignored;
    }
  }

  private readTiming(response: http.HttpResponse, outcome: ProbeOutcome): void {
    // 系统返回的是从发出请求起的累计时间点。只有相邻累计点均有效且单调才换算为阶段增量；
    // 缺少前提点时为 -1（界面显示未细分），不把累计值或包含多个阶段的值冒充某一阶段耗时。
    try {
      const timing = response.performanceTiming;
      if (!timing) return;
      const dns = validTiming(timing.dnsTiming);
      const tcp = validTiming(timing.tcpTiming);
      const tls = validTiming(timing.tlsTiming);
      const total = validTiming(timing.totalTiming);
      if (dns > 0) outcome.dnsMs = Math.round(dns);
      if (dns > 0 && tcp >= dns) outcome.tcpMs = Math.round(tcp - dns);
      if (tcp > 0 && tls >= tcp) outcome.tlsMs = Math.round(tls - tcp);
      if (tls > 0 && total >= tls) outcome.httpMs = Math.round(total - tls);
    } catch (error) {
      const ignored: string = errorText(error);
      void ignored;
    }
  }

  async probe(target: ProbeTarget, route: ProbeRoute): Promise<ProbeOutcome> {
    const startedAt = Date.now();
    const outcome = emptyProbeOutcome(target.id);
    if (this.cancelled) {
      outcome.status = 'cancelled';
      outcome.checkedAt = startedAt;
      return outcome;
    }
    if (route.kind === 'local' && (route.port <= 0 || route.port > 65535)) {
      outcome.status = 'proxy';
      outcome.errorDetail = 'LOCAL_PROXY_PORT_UNAVAILABLE';
      outcome.checkedAt = startedAt;
      return outcome;
    }
    // createHttp/参数组装/系统读数也可能同步抛错；全部在任何阶段内捕获，保证返回真实结果或错误分类。
    let request: http.HttpRequest | null = null;
    try {
      request = http.createHttp();
      const activeRequest: http.HttpRequest = request;
      this.requests.push(activeRequest);
      const response = await activeRequest.request(target.url, requestOptions(route));
      outcome.checkedAt = Date.now();
      outcome.latencyMs = Math.max(0, outcome.checkedAt - startedAt);
      if (this.cancelled) {
        outcome.status = 'cancelled';
        return outcome;
      }
      const code = Number(response.responseCode);
      outcome.httpStatus = Number.isFinite(code) ? code : 0;
      outcome.status = code >= 200 && code < 400 ? 'ok' : 'http_error';
      // 已收到 HTTP 响应就不能因为计时读取失败而改写成请求失败；未报告的阶段保持 -1。
      this.readTiming(response, outcome);
      return outcome;
    } catch (error) {
      outcome.checkedAt = Date.now();
      outcome.latencyMs = Math.max(0, outcome.checkedAt - startedAt);
      if (this.cancelled) {
        outcome.status = 'cancelled';
        return outcome;
      }
      const mapped = probeErrorOutcome(target.id, startedAt, error as Object);
      outcome.status = mapped.status;
      outcome.errorCode = mapped.errorCode;
      outcome.errorDetail = mapped.errorDetail;
      return outcome;
    } finally {
      if (request !== null) this.release(request);
    }
  }
}

// 诊断只读取真实快照中的固定枚举、数量与白名单令牌；配置名、节点名、出口、目标与原始错误正文从不进入导出。
export function buildDiagnosticsText(snapshot: DesktopCoreSnapshot, lang: string, now: number): string {
  const unknown = lang === 'en' ? 'not reported' : '未报告';
  const omitted = lang === 'en' ? '[omitted]' : '[已省略]';
  const phases: string[] = ['unconfigured', 'disconnected', 'checking', 'connecting', 'connected', 'disconnecting', 'error'];
  const accesses: string[] = ['local', 'tun'];
  const modes: string[] = ['rule', 'global', 'direct'];
  const phase = phases.indexOf(snapshot.phase) >= 0 ? snapshot.phase : unknown;
  const access = accesses.indexOf(snapshot.kind) >= 0 ? snapshot.kind : (snapshot.kind.length > 0 ? omitted : unknown);
  const port = Number.isInteger(snapshot.port) && snapshot.port > 0 && snapshot.port <= 65535 ? String(snapshot.port) : unknown;
  const mode = modes.indexOf(snapshot.mode) >= 0 ? modeLabel(snapshot.mode, lang) + ' (' + snapshot.mode + ')' : (snapshot.mode.length > 0 ? omitted : unknown);
  const profile = snapshot.profileName.length > 0 ? omitted : unknown;
  const selectedRoute = snapshot.selectedRoute.length > 0 ? omitted : unknown;
  const activeFlowEgress = snapshot.currentNode === MULTIPLE_ACTIVE_EGRESSES ? 'multiple / partly unattributed' :
    (snapshot.currentNode.length > 0 ? omitted : unknown);
  const version = safeDiagnosticVersion(snapshot.version);
  const errorCode = safeDiagnosticError(snapshot.error);
  const lastError = snapshot.error.length === 0 ? 'none' : (errorCode.length > 0 ? errorCode :
    (lang === 'en' ? 'reported (details omitted)' : '已报告（详情已省略）'));
  const connections = Number.isInteger(snapshot.connections) && snapshot.connections >= 0 ? String(snapshot.connections) : unknown;
  const started = Number.isFinite(snapshot.startedAt) && snapshot.startedAt > 0 && !Number.isNaN(new Date(snapshot.startedAt).getTime()) ?
    formatDateTime(snapshot.startedAt) : unknown;
  const lines: string[] = [];
  lines.push('ClashH Desktop · ' + (lang === 'en' ? 'sanitized diagnostics' : '脱敏诊断信息'));
  lines.push((lang === 'en' ? 'Generated at (local): ' : '生成时间（本地）：') + formatDateTime(now));
  lines.push(lang === 'en' ? 'Local generation only; this text is not uploaded.' : '仅在本地生成，不上传。');
  lines.push(lang === 'en' ? 'Strict allowlist: profile/node names, egress names, destinations, URLs, raw errors, logs and credentials are omitted.' : '严格白名单：不包含配置名、节点名、出口名、目标地址、订阅地址、原始错误、日志或凭据。');
  lines.push('phase: ' + phase);
  lines.push('access: ' + access);
  lines.push('port: ' + port);
  lines.push('mode: ' + mode);
  lines.push('profile: ' + profile);
  lines.push('selectedRoute: ' + selectedRoute);
  lines.push('activeFlowEgress: ' + activeFlowEgress);
  lines.push('coreVersion: ' + (version.length > 0 ? version : (snapshot.version.length > 0 ? omitted : unknown)));
  lines.push('lastError: ' + lastError);
  lines.push('activeConnections: ' + connections);
  lines.push('sessionStartedAt: ' + started);
  return lines.join('\n') + '\n';
}

export async function exportDiagnostics(context: common.UIAbilityContext, content: string): Promise<boolean> {
  try {
    const now = new Date();
    const pad = (value: number): string => value.toString().padStart(2, '0');
    const stamp = now.getFullYear().toString() + pad(now.getMonth() + 1) + pad(now.getDate()) + '-' +
      pad(now.getHours()) + pad(now.getMinutes()) + pad(now.getSeconds());
    const options = new picker.DocumentSaveOptions();
    options.newFileNames = ['ClashH-diagnostics-' + stamp + '.txt'];
    options.fileSuffixChoices = ['Diagnostics|.txt'];
    const result = await new picker.DocumentViewPicker(context).save(options);
    if (result.length === 0) return false;
    const bytes = new util.TextEncoder().encodeInto(content);
    const file = await fileIo.open(result[0], fileIo.OpenMode.READ_WRITE | fileIo.OpenMode.CREATE | fileIo.OpenMode.TRUNC);
    try {
      let offset = 0;
      while (offset < bytes.length) {
        const part = bytes.slice(offset, Math.min(offset + 256 * 1024, bytes.length));
        const written = await fileIo.write(file.fd, part.buffer as ArrayBuffer);
        if (written <= 0) throw new Error('diagnostics_write_failed');
        offset += written;
      }
      await fileIo.fsync(file.fd);
    } finally {
      await fileIo.close(file);
    }
    return true;
  } catch (error) {
    throw error as Error;
  }
}

// —— 日志：真实 key=0 推送的解析；原样仅保存在本页内存，渲染时按脱敏开关处理。 ——
export interface CoreLogPush {
  type?: string;
  logLevel?: string;
  payload?: string;
  time?: number | string;
}

export interface MonitorLogEntry {
  id: number;
  level: string;
  time: string;
  payload: string;
}

export interface LogViewEntry {
  id: number;
  level: string;
  time: string;
  payload: string;
}

export function normalizeLogLevel(value: string): string {
  const level = value.toLowerCase();
  if (level === 'error' || level === 'fatal') return 'error';
  if (level === 'warning' || level === 'warn') return 'warning';
  if (level === 'debug' || level === 'trace') return 'debug';
  return 'info';
}

export function logLevelRank(filter: string): number {
  if (filter === 'debug') return 0;
  if (filter === 'warning') return 2;
  if (filter === 'error') return 3;
  return 1;
}

export function matchesLogLevel(level: string, filter: string): boolean {
  if (filter === 'all') return true;
  return logLevelRank(normalizeLogLevel(level)) >= logLevelRank(filter);
}

function clockOf(date: Date): string {
  const pad = (value: number): string => value.toString().padStart(2, '0');
  return pad(date.getHours()) + ':' + pad(date.getMinutes()) + ':' + pad(date.getSeconds());
}

function logClock(value: number | string | undefined, now: Date): string {
  if (typeof value === 'number' && Number.isFinite(value) && value > 0) {
    const ms = value > 100000000000 ? value : value * 1000;
    const date = new Date(ms);
    return Number.isNaN(date.getTime()) ? clockOf(now) : clockOf(date);
  }
  if (typeof value === 'string' && value.length > 0) {
    const date = new Date(value);
    if (!Number.isNaN(date.getTime())) return clockOf(date);
    if (value.length >= 19) return value.substring(11, 19);
  }
  return clockOf(now);
}

export function parseMonitorLog(raw: string, id: number): MonitorLogEntry | null {
  try {
    const message = JSON.parse(raw) as CoreLogPush;
    if (!message) return null;
    const levelRaw = typeof message.logLevel === 'string' && message.logLevel.length > 0 ? message.logLevel :
      (typeof message.type === 'string' && message.type.length > 0 ? message.type : 'info');
    const payload = typeof message.payload === 'string' ? message.payload.slice(0, 8192) : '';
    return { id: id, level: normalizeLogLevel(levelRaw), time: logClock(message.time, new Date()), payload: payload };
  } catch (error) {
    const ignored: string = errorText(error);
    void ignored;
    return null;
  }
}

// LazyForEach 数据源：只通知重载可见行，500 条上限不会构建 500 个常驻节点。
export class LogIndexDataSource implements IDataSource {
  private items: LogViewEntry[] = [];
  private listeners: DataChangeListener[] = [];

  totalCount(): number { return this.items.length; }
  getData(index: number): LogViewEntry { return this.items[index]; }
  registerDataChangeListener(listener: DataChangeListener): void {
    if (!this.listeners.includes(listener)) this.listeners.push(listener);
  }
  unregisterDataChangeListener(listener: DataChangeListener): void {
    this.listeners = this.listeners.filter((item: DataChangeListener) => item !== listener);
  }
  setItems(items: LogViewEntry[]): void {
    this.items = items;
    for (let i = 0; i < this.listeners.length; i++) this.listeners[i].onDataReloaded();
  }
}
