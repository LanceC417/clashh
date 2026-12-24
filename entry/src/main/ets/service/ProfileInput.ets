// ProfileInput：配置导入相关策略的纯函数（订阅地址安全、下载大小、YAML 结构、索引校验与恢复）。
// 这里不接触文件、网络和 UI，方便在 hypium 中用合成数据直接测试；
// ProfileRepository 只负责副作用，所有判断规则统一复用本文件。

import { taskpool } from '@kit.ArkTS';
import { I18n } from 'proxy_core';
import { parseYaml } from '../utils/YamlParser';

const SUPPORTED_SCHEMES: string[] = [
  'ss://', 'vmess://', 'vless://', 'trojan://', 'hysteria://', 'hysteria2://',
  'tuic://', 'anytls://', 'wireguard://', 'http://', 'https://'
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
  /** 面向用户的原因；通过时为空串。 */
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
    return { valid: false, secure: false, host: '', reason: I18n.t('profile_url_empty') };
  }
  const lower = value.toLowerCase();
  const secure = lower.startsWith('https://');
  const insecure = lower.startsWith('http://');
  if (!secure && !insecure) {
    return { valid: false, secure: false, host: '', reason: I18n.t('profile_url_https_required') };
  }
  const prefixLength = secure ? 'https://'.length : 'http://'.length;
  const host = hostOfAuthority(value.substring(prefixLength));
  if (host.length === 0) {
    return { valid: false, secure: secure, host: '', reason: I18n.t('profile_url_missing_host') };
  }
  if (!secure && !allowInsecureHttp) {
    return {
      valid: false,
      secure: false,
      host: host,
      reason: I18n.t('profile_url_http_insecure')
    };
  }
  return { valid: true, secure: secure, host: host, reason: '' };
}

// ---------------------------------------------------------------------------
// 下载大小：Content-Length 提前判断 + 流式接收时按已收字节数再次判断。
// ---------------------------------------------------------------------------

export interface DownloadSizeVerdict {
  exceeded: boolean;
  /** 面向用户的原因；未超限时为空串。 */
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
    return { exceeded: true, reason: I18n.t('profile_download_too_large', formatMegabytes(limit)) };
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
  /** 面向用户的原因；通过时为空串。 */
  reason: string;
  proxyCount: number;
  providerCount: number;
}

/** 只识别明确的非 Clash 响应格式；不保存正文、链接或节点字段。 */
export function subscriptionResponseIssue(content: string): string {
  const text = content.trim();
  if (/^(?:<!doctype\s+html|<html(?:\s|>)|<head(?:\s|>)|<body(?:\s|>))/i.test(text)) {
    return I18n.t('profile_response_html');
  }
  if (text.startsWith('{') || text.startsWith('[')) {
    try {
      const root = JSON.parse(text) as Object | null;
      if (root !== null && typeof root === 'object' && !Array.isArray(root)) {
        const map = root as Record<string, Object | undefined>;
        // Clash JSON 也合法；优先保留它，不把包含附加 outbounds 字段的 Clash 内容误拒。
        if (map['proxies'] !== undefined || map['proxy-providers'] !== undefined) return '';
        if (Array.isArray(map['outbounds']) || Array.isArray(map['inbounds'])) {
          return I18n.t('profile_response_xray');
        }
      }
    } catch (_) { /* 非 JSON 交给真实 YAML 检查，不泄露原文。 */ }
  }
  return '';
}

@Concurrent
export function parseConfigContent(content: string): Record<string, Object | undefined> {
  return parseYaml(content);
}

export async function parseConfigContentAsync(content: string): Promise<Record<string, Object | undefined>> {
  try {
    return await taskpool.execute(parseConfigContent, content) as Record<string, Object | undefined>;
  } catch (error) {
    throw error as Error;
  }
}

@Concurrent
export function inspectConfigContent(content: string): ConfigContentCheck {
  if (content.trim().length === 0) {
    return { valid: false, reason: I18n.t('profile_content_empty'), proxyCount: 0, providerCount: 0 };
  }
  // yaml 库在遇到空文档/只有注释时会返回 null，这里用联合类型如实表达，避免 NullPointerException。
  let root: Record<string, Object | undefined> | null | undefined = undefined;
  try {
    root = parseYaml(content);
  } catch (error) {
    return { valid: false, reason: I18n.t('profile_content_invalid_yaml'), proxyCount: 0, providerCount: 0 };
  }
  if (root === undefined || root === null || typeof root !== 'object' || Array.isArray(root)) {
    return { valid: false, reason: I18n.t('profile_content_top_mapping'), proxyCount: 0, providerCount: 0 };
  }
  const map = root as Record<string, Object | undefined>;
  const proxies = map['proxies'];
  let proxyCount = 0;
  if (proxies !== undefined && proxies !== null) {
    if (!Array.isArray(proxies)) {
      return { valid: false, reason: I18n.t('profile_content_proxies_list'), proxyCount: 0, providerCount: 0 };
    }
    proxyCount = proxies.length;
  }
  const providers = map['proxy-providers'];
  let providerCount = 0;
  if (providers !== undefined && providers !== null) {
    if (typeof providers !== 'object' || Array.isArray(providers)) {
      return { valid: false, reason: I18n.t('profile_content_providers_mapping'), proxyCount: 0, providerCount: 0 };
    }
    providerCount = Object.keys(providers as Record<string, Object>).length;
  }
  if (proxyCount === 0 && providerCount === 0) {
    return { valid: false, reason: I18n.t('profile_content_no_proxies'), proxyCount: 0, providerCount: 0 };
  }
  return { valid: true, reason: '', proxyCount: proxyCount, providerCount: providerCount };
}

/** 大型订阅的完整 YAML 解析放到后台线程，避免 UI 主线程触发 THREAD_BLOCK_6S。 */
export async function inspectConfigContentAsync(content: string): Promise<ConfigContentCheck> {
  try {
    return await taskpool.execute(inspectConfigContent, content) as ConfigContentCheck;
  } catch (error) {
    throw error as Error;
  }
}

// ---------------------------------------------------------------------------
// 索引检查与崩溃恢复：只做解析/判定，不读写文件。
// ---------------------------------------------------------------------------

const MAX_INDEX_ENTRIES = 5000;

export interface IndexInspection {
  valid: boolean;
  /** 面向用户的原因；通过时为空串。 */
  reason: string;
  profileCount: number;
  current: string;
}

export function inspectIndexContent(content: string | undefined): IndexInspection {
  if (content === undefined || content.trim().length === 0) {
    return invalidIndex(I18n.t('profile_index_missing'));
  }
  // JSON.parse 对 null/数字等顶层值也可能成功，这里如实表达可空结果再逐项检查。
  let parsed: Object | null | undefined = undefined;
  try {
    parsed = JSON.parse(content) as Object | null;
  } catch (error) {
    return invalidIndex(I18n.t('profile_index_invalid_json'));
  }
  if (parsed === undefined || parsed === null || typeof parsed !== 'object' || Array.isArray(parsed)) {
    return invalidIndex(I18n.t('profile_index_top_object'));
  }
  const map = parsed as Record<string, Object | undefined>;
  const rawProfiles = map['profiles'];
  if (!Array.isArray(rawProfiles)) {
    return invalidIndex(I18n.t('profile_index_missing_profiles'));
  }
  if (rawProfiles.length > MAX_INDEX_ENTRIES) {
    return invalidIndex(I18n.t('profile_index_too_many'));
  }
  const seen: Set<string> = new Set<string>();
  for (let i = 0; i < rawProfiles.length; i++) {
    const item = rawProfiles[i] as Object | undefined;
    if (item === undefined || item === null || typeof item !== 'object' || Array.isArray(item)) {
      return invalidIndex(I18n.t('profile_index_item_invalid', i + 1));
    }
    const entry = item as Record<string, Object | undefined>;
    const uid = entry['uid'];
    const name = entry['name'];
    const desktopRules = entry['desktopRuleOverride'];
    if (desktopRules !== undefined && (!Array.isArray(desktopRules) || desktopRules.length > 2000 ||
      desktopRules.some((rule: Object): boolean => typeof rule !== 'string' || rule.trim().length === 0 || rule.length > 1024 || /[\r\n\x00]/.test(rule)))) {
      return invalidIndex(I18n.t('profile_index_item_invalid', i + 1));
    }
    const desktopConfig = entry['desktopConfigOverride'];
    if (desktopConfig !== undefined) {
      if (desktopConfig === null || typeof desktopConfig !== 'object' || Array.isArray(desktopConfig)) {
        return invalidIndex(I18n.t('profile_index_item_invalid', i + 1));
      }
      const fields = desktopConfig as Record<string, Object | undefined>;
      for (const key of Object.keys(fields)) {
        const valid = key === 'log-level'
          ? typeof fields[key] === 'string' && ['silent', 'error', 'warning', 'info', 'debug'].indexOf(fields[key] as string) >= 0
          : key === 'unified-delay' && typeof fields[key] === 'boolean';
        if (!valid) return invalidIndex(I18n.t('profile_index_item_invalid', i + 1));
      }
    }
    const pinnedAt = entry['pinnedAt'];
    if (pinnedAt !== undefined && (typeof pinnedAt !== 'number' || !Number.isSafeInteger(pinnedAt) ||
      pinnedAt < 0 || pinnedAt > 8640000000000000)) {
      return invalidIndex(I18n.t('profile_index_item_invalid', i + 1));
    }
    if (typeof uid !== 'string' || uid.length === 0) {
      return invalidIndex(I18n.t('profile_index_item_missing_uid', i + 1));
    }
    if (typeof name !== 'string') {
      return invalidIndex(I18n.t('profile_index_item_missing_name', i + 1));
    }
    if (seen.has(uid)) {
      return invalidIndex(I18n.t('profile_index_item_duplicate_uid', i + 1));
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
      reason: I18n.t('profile_index_recovered_backup', index.reason),
      profiles: []
    };
  }
  const recovered = recoverProfileFiles(fileNames);
  if (recovered.length > 0) {
    return {
      action: 'rebuild',
      reason: I18n.t('profile_index_rebuilt', index.reason, recovered.length),
      profiles: recovered
    };
  }
  const reason = indexText === undefined && backupText === undefined
    ? I18n.t('profile_index_none_imported')
    : I18n.t('profile_index_corrupted_unrecoverable', index.reason);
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
