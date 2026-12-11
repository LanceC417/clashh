// ProfileInput：配置导入相关策略的纯函数（订阅地址安全、下载大小、YAML 结构、索引校验与恢复）。
// 这里不接触文件、网络和 UI，方便在 hypium 中用合成数据直接测试；
// ProfileRepository 只负责副作用，所有判断规则统一复用本文件。

import { parseYaml } from '../utils/YamlParser';

const SUPPORTED_SCHEMES: string[] = [
  'ss://', 'vmess://', 'vless://', 'trojan://', 'hysteria://', 'hysteria2://',
  'tuic://', 'wireguard://', 'http://', 'https://'
];

export function normalizeProfileInput(rawValue: string): string {
  const value = rawValue.trim();
  if (value.length === 0) return '';
  const normalized = value.toLowerCase();
  for (const scheme of SUPPORTED_SCHEMES) {
    if (normalized.startsWith(scheme)) return value;
  }
  return value;
}

export function isHttpSubscription(value: string): boolean {
  const normalized = value.trim().toLowerCase();
  return normalized.startsWith('https://') || normalized.startsWith('http://');
}

// ---------------------------------------------------------------------------
// 订阅地址：默认只接受 HTTPS；http 必须由用户明确确认风险后才允许使用。
// ---------------------------------------------------------------------------

export interface SubscriptionUrlInfo {
  /** 是否可以继续下载（http 仅在 allowInsecureHttp=true 时为 true）。 */
  valid: boolean;
  /** 是否使用 HTTPS。 */
  secure: boolean;
  /** 可信的主机标识：不含 user:pass、端口、路径、查询参数与锚点；无法解析时为空串。 */
  host: string;
  /** 面向用户的中文原因；通过时为空串。 */
  reason: string;
}

/** 从 scheme:// 之后的部分提取主机标识，去掉凭据、端口、路径、查询与锚点。 */
export function hostOfAuthority(rest: string): string {
  let authority = rest;
  const cut = firstIndexOfAny(authority, '/?#');
  if (cut >= 0) {
    authority = authority.substring(0, cut);
  }
  const at = authority.lastIndexOf('@');
  if (at >= 0) {
    authority = authority.substring(at + 1);
  }
  if (authority.length === 0) {
    return '';
  }
  if (authority.charAt(0) === '[') {
    const close = authority.indexOf(']');
    return close > 1 ? authority.substring(1, close).trim().toLowerCase() : '';
  }
  const colon = authority.indexOf(':');
  if (colon >= 0) {
    authority = authority.substring(0, colon);
  }
  return authority.trim().toLowerCase();
}

function firstIndexOfAny(value: string, chars: string): number {
  let result = -1;
  for (let i = 0; i < chars.length; i++) {
    const index = value.indexOf(chars.charAt(i));
    if (index >= 0 && (result < 0 || index < result)) {
      result = index;
    }
  }
  return result;
}

/**
 * 检查订阅地址策略。
 * 默认只接受 https；http 只有调用方在用户确认风险后传 allowInsecureHttp=true 才放行。
 */
export function inspectSubscriptionUrl(rawValue: string, allowInsecureHttp: boolean = false): SubscriptionUrlInfo {
  const value = rawValue.trim();
  if (value.length === 0) {
    return { valid: false, secure: false, host: '', reason: '订阅地址不能为空' };
  }
  const lower = value.toLowerCase();
  const secure = lower.startsWith('https://');
  const insecure = lower.startsWith('http://');
  if (!secure && !insecure) {
    return { valid: false, secure: false, host: '', reason: '订阅地址必须以 https:// 开头' };
  }
  const prefixLength = secure ? 'https://'.length : 'http://'.length;
  const host = hostOfAuthority(value.substring(prefixLength));
  if (host.length === 0) {
    return { valid: false, secure: secure, host: '', reason: '订阅地址缺少主机名' };
  }
  if (!secure && !allowInsecureHttp) {
    return {
      valid: false,
      secure: false,
      host: host,
      reason: '订阅地址使用 http 明文传输，订阅凭据可能被窃听；如确认风险，请选择继续使用'
    };
  }
  return { valid: true, secure: secure, host: host, reason: '' };
}

// ---------------------------------------------------------------------------
// 下载大小：Content-Length 提前判断 + 流式接收时按已收字节数再次判断。
// ---------------------------------------------------------------------------

export interface DownloadSizeVerdict {
  exceeded: boolean;
  /** 面向用户的中文原因；未超限时为空串。 */
  reason: string;
}

export function formatMegabytes(bytes: number): string {
  const mb = bytes / (1024 * 1024);
  return mb % 1 === 0 ? `${mb}` : mb.toFixed(1);
}

/** declaredLength < 0 表示响应头没有可用的 Content-Length。 */
export function checkDownloadSize(declaredLength: number, receivedBytes: number, maxBytes: number): DownloadSizeVerdict {
  const limit = maxBytes > 0 ? maxBytes : 1;
  if (declaredLength > limit || receivedBytes > limit) {
    return { exceeded: true, reason: `配置文件超过 ${formatMegabytes(limit)} MB 限制` };
  }
  return { exceeded: false, reason: '' };
}

/** 从响应头对象读取 Content-Length；缺失或格式非法时返回 -1，交给流式大小检查兜底。 */
export function parseContentLength(header: Object | undefined): number {
  if (header === undefined) {
    return -1;
  }
  try {
    const map = header as Record<string, Object | undefined>;
    let raw = map['content-length'];
    if (raw === undefined) {
      raw = map['Content-Length'];
    }
    if (raw === undefined) {
      return -1;
    }
    // 头字段可能被网络层给成字符串或数字，先收窄类型，避免把对象直接拼成 "[object Object]"。
    let text = '';
    if (typeof raw === 'string') {
      text = raw.trim();
    } else if (typeof raw === 'number') {
      text = raw.toString().trim();
    } else {
      return -1;
    }
    if (text.length === 0 || !/^[0-9]+$/.test(text)) {
      return -1;
    }
    const value = Number.parseInt(text, 10);
    return Number.isNaN(value) ? -1 : value;
  } catch (error) {
    return -1;
  }
}

// ---------------------------------------------------------------------------
// YAML 结构校验：解析真实内容，拒绝空壳、注释掉的假关键字与顶层非映射。
// 真正的可用性仍由内核 Load 决定，这里只拦明显坏文件。
// ---------------------------------------------------------------------------

export interface ConfigContentCheck {
  valid: boolean;
  /** 面向用户的中文原因；通过时为空串。 */
  reason: string;
  proxyCount: number;
  providerCount: number;
}

export function inspectConfigContent(content: string): ConfigContentCheck {
  if (content.trim().length === 0) {
    return invalidConfig('配置内容为空');
  }
  // yaml 库在遇到空文档/只有注释时会返回 null，这里用联合类型如实表达，避免 NullPointerException。
  let root: Record<string, Object | undefined> | null | undefined = undefined;
  try {
    root = parseYaml(content);
  } catch (error) {
    return invalidConfig('不是合法的 YAML 文本');
  }
  if (root === undefined || root === null || typeof root !== 'object' || Array.isArray(root)) {
    return invalidConfig('配置顶层必须是 "键: 值" 映射结构');
  }
  const map = root as Record<string, Object | undefined>;
  const proxies = map['proxies'];
  let proxyCount = 0;
  if (proxies !== undefined && proxies !== null) {
    if (!Array.isArray(proxies)) {
      return invalidConfig('proxies 必须是 YAML 列表');
    }
    proxyCount = proxies.length;
  }
  const providers = map['proxy-providers'];
  let providerCount = 0;
  if (providers !== undefined && providers !== null) {
    if (typeof providers !== 'object' || Array.isArray(providers)) {
      return invalidConfig('proxy-providers 必须是 YAML 映射');
    }
    providerCount = Object.keys(providers as Record<string, Object>).length;
  }
  if (proxyCount === 0 && providerCount === 0) {
    return invalidConfig('配置中没有可用的 proxies 或 proxy-providers（可能只有注释或空壳内容）');
  }
  return { valid: true, reason: '', proxyCount: proxyCount, providerCount: providerCount };
}

function invalidConfig(reason: string): ConfigContentCheck {
  return { valid: false, reason: reason, proxyCount: 0, providerCount: 0 };
}

// ---------------------------------------------------------------------------
// 索引检查与崩溃恢复：只做解析/判定，不读写文件。
// ---------------------------------------------------------------------------

const MAX_INDEX_ENTRIES = 5000;

export interface IndexInspection {
  valid: boolean;
  /** 面向用户的中文原因；通过时为空串。 */
  reason: string;
  profileCount: number;
  current: string;
}

export function inspectIndexContent(content: string | undefined): IndexInspection {
  if (content === undefined || content.trim().length === 0) {
    return invalidIndex('配置索引不存在或为空');
  }
  // JSON.parse 对 null/数字等顶层值也可能成功，这里如实表达可空结果再逐项检查。
  let parsed: Object | null | undefined = undefined;
  try {
    parsed = JSON.parse(content) as Object | null;
  } catch (error) {
    return invalidIndex('配置索引不是合法的 JSON');
  }
  if (parsed === undefined || parsed === null || typeof parsed !== 'object' || Array.isArray(parsed)) {
    return invalidIndex('配置索引顶层必须是对象');
  }
  const map = parsed as Record<string, Object | undefined>;
  const rawProfiles = map['profiles'];
  if (!Array.isArray(rawProfiles)) {
    return invalidIndex('配置索引缺少 profiles 列表');
  }
  if (rawProfiles.length > MAX_INDEX_ENTRIES) {
    return invalidIndex('配置索引条目数量异常');
  }
  const seen: Set<string> = new Set<string>();
  for (let i = 0; i < rawProfiles.length; i++) {
    const item = rawProfiles[i] as Object | undefined;
    if (item === undefined || item === null || typeof item !== 'object' || Array.isArray(item)) {
      return invalidIndex(`配置索引第 ${i + 1} 项格式错误`);
    }
    const entry = item as Record<string, Object | undefined>;
    const uid = entry['uid'];
    const name = entry['name'];
    if (typeof uid !== 'string' || uid.length === 0) {
      return invalidIndex(`配置索引第 ${i + 1} 项缺少 uid`);
    }
    if (typeof name !== 'string') {
      return invalidIndex(`配置索引第 ${i + 1} 项缺少名称`);
    }
    if (seen.has(uid)) {
      return invalidIndex(`配置索引第 ${i + 1} 项 uid 重复`);
    }
    seen.add(uid);
  }
  const rawCurrent = map['current'];
  const current = typeof rawCurrent === 'string' ? rawCurrent : '';
  return { valid: true, reason: '', profileCount: rawProfiles.length, current: current };
}

function invalidIndex(reason: string): IndexInspection {
  return { valid: false, reason: reason, profileCount: 0, current: '' };
}

export interface RecoveredProfile {
  uid: string;
  file: string;
}

/** 从 profiles 目录的文件名恢复索引条目；只认安全的 {uid}.yaml，排序保证幂等。 */
export function recoverProfileFiles(fileNames: string[]): RecoveredProfile[] {
  const result: RecoveredProfile[] = [];
  const seen: Set<string> = new Set<string>();
  const sorted = fileNames.slice().sort();
  for (let i = 0; i < sorted.length; i++) {
    const match = /^([A-Za-z0-9][A-Za-z0-9_-]*)\.yaml$/.exec(sorted[i]);
    if (match === null) {
      continue;
    }
    const uid = match[1];
    if (seen.has(uid)) {
      continue;
    }
    seen.add(uid);
    result.push({ uid: uid, file: `${uid}.yaml` });
  }
  return result;
}

export interface IndexRecoveryPlan {
  /** use-index | restore-backup | rebuild | empty */
  action: string;
  /** 面向用户/日志的中文说明。 */
  reason: string;
  /** action=rebuild 时按文件名恢复出的条目。 */
  profiles: RecoveredProfile[];
}

/**
 * 决定索引如何恢复：
 * 1. 主索引有效：直接使用；
 * 2. 主索引损坏但 index.json.bak 有效：从备份恢复；
 * 3. 都不可用但 profiles/*.yaml 存在：按文件名重建最小索引；
 * 4. 否则按空库处理（不清空任何配置文件）。
 */
export function planIndexRecovery(indexText: string | undefined, backupText: string | undefined,
  fileNames: string[]): IndexRecoveryPlan {
  const index = inspectIndexContent(indexText);
  if (index.valid) {
    return { action: 'use-index', reason: '', profiles: [] };
  }
  const backup = inspectIndexContent(backupText);
  if (backup.valid) {
    return {
      action: 'restore-backup',
      reason: `配置索引损坏（${index.reason}），已从备份 index.json.bak 恢复`,
      profiles: []
    };
  }
  const recovered = recoverProfileFiles(fileNames);
  if (recovered.length > 0) {
    return {
      action: 'rebuild',
      reason: `配置索引损坏（${index.reason}）且备份不可用，已从 ${recovered.length} 个配置文件重建索引`,
      profiles: recovered
    };
  }
  const reason = indexText === undefined && backupText === undefined
    ? '尚未导入配置'
    : `配置索引损坏（${index.reason}），且没有可恢复的配置文件`;
  return { action: 'empty', reason: reason, profiles: [] };
}

/**
 * 启用/切换配置失败时是否需要复原当前配置指针。
 * 全新导入（之前没有当前配置）或启用的是同一配置时无需回滚；
 * 切换场景必须回到旧配置，避免索引停在未成功加载的配置上。
 */
export function shouldRestoreCurrentProfile(previousUid: string, attemptedUid: string): boolean {
  return previousUid.length > 0 && previousUid !== attemptedUid;
}
