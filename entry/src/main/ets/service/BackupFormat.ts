// 版本化的加密备份信封与恢复前的数据校验；本模块不持有文件、口令或 VPN 状态。
// 上限指最终 UTF-8 JSON 明文信封（含元数据及转义），不是原始 YAML 总量。
export const BACKUP_MAX_PAYLOAD = 24 * 1024 * 1024;
export const BACKUP_MAX_PROFILES = 128;
export const BACKUP_MAX_PROFILE_BYTES = 10 * 1024 * 1024;
export const BACKUP_VERSION = 1;
export const BACKUP_KDF_ITERATIONS = 600000;
export const BACKUP_SALT_SIZE = 16;
export const BACKUP_IV_SIZE = 12;
export const BACKUP_TAG_SIZE = 16;
export const BACKUP_HEADER_SIZE = 5 + BACKUP_SALT_SIZE + BACKUP_IV_SIZE;
export const BACKUP_MAX_FILE = BACKUP_HEADER_SIZE + BACKUP_MAX_PAYLOAD + BACKUP_TAG_SIZE;
const MAGIC: number[] = [67, 72, 66, 75]; // CHBK

export interface BackupHeader {
  salt: Uint8Array;
  iv: Uint8Array;
  authenticated: Uint8Array;
}

export function buildBackupHeader(salt: Uint8Array, iv: Uint8Array): Uint8Array {
  if (salt.length !== BACKUP_SALT_SIZE || iv.length !== BACKUP_IV_SIZE) {
    throw new Error('backup_invalid');
  }
  const result = new Uint8Array(BACKUP_HEADER_SIZE);
  result.set(MAGIC);
  result[4] = BACKUP_VERSION;
  result.set(salt, 5);
  result.set(iv, 5 + BACKUP_SALT_SIZE);
  return result;
}

export function parseBackupHeader(data: Uint8Array): BackupHeader {
  if (data.length <= BACKUP_HEADER_SIZE + BACKUP_TAG_SIZE || data.length > BACKUP_MAX_FILE ||
    MAGIC.some((byte: number, i: number) => byte !== data[i])) {
    throw new Error('backup_invalid');
  }
  if (data[4] !== BACKUP_VERSION) throw new Error('backup_unsupported');
  return {
    salt: data.slice(5, 5 + BACKUP_SALT_SIZE),
    iv: data.slice(5 + BACKUP_SALT_SIZE, BACKUP_HEADER_SIZE),
    authenticated: data.slice(0, BACKUP_HEADER_SIZE)
  };
}

export interface BackupSettings {
  language: string;
  theme: string;
  dns: string;
  mixedPort: number;
  mode: string;
  domesticDirect: boolean;
  /** 可选 PC 专属字段，旧版 v1 忽略；不改变手机参数。 */
  desktopMtu?: number;
}

export function validBackupSettings(settings: BackupSettings | null | undefined): boolean {
  if (!settings || typeof settings !== 'object') return false;
  const port = settings.mixedPort;
  return ['auto', 'zh-CN', 'en-US'].includes(settings.language) &&
    ['auto', 'light', 'dark'].includes(settings.theme) &&
    typeof settings.dns === 'string' && settings.dns.length <= 1024 &&
    Number.isInteger(port) && port >= 1024 && port <= 65535 &&
    ['', 'rule', 'global', 'direct'].includes(settings.mode) &&
    typeof settings.domesticDirect === 'boolean' &&
    (settings.desktopMtu === undefined || (Number.isInteger(settings.desktopMtu) && settings.desktopMtu >= 1280 && settings.desktopMtu <= 1500));
}

export function validBackupUid(uid: string): boolean {
  return typeof uid === 'string' && /^[a-z0-9][a-z0-9_-]{0,79}$/i.test(uid) &&
    uid !== 'constructor' && uid !== 'prototype';
}

export function validBackupPassword(password: string): boolean {
  // 导出时拒绝空白或容易误操作的超短口令；不裁剪用户键入的口令。
  return password.length >= 10 && password.length <= 128 && password.trim().length >= 10;
}

export function countBackupConflicts(existing: string[], incoming: string[]): number {
  const index = new Set<string>(existing);
  return incoming.filter((uid: string) => index.has(uid)).length;
}

/** Import data is untrusted even after successful password authentication. */
export function validBackupTimestamp(value: number): boolean {
  return typeof value === 'number' && Number.isSafeInteger(value) && value >= 0 && value <= 8640000000000000;
}

function safeBackupObject(value: Object | undefined): boolean {
  if (!value || typeof value !== 'object' || Array.isArray(value)) return false;
  return !Object.keys(value).some((key: string): boolean =>
    key === '__proto__' || key === 'constructor' || key === 'prototype');
}

export function validBackupProfile(profile: Object | undefined): boolean {
  if (!safeBackupObject(profile)) return false;
  const p = profile as Record<string, Object | undefined>;
  if (!validBackupUid(p['uid'] as string) || typeof p['name'] !== 'string' ||
    (p['name'] as string).trim().length === 0 || (p['name'] as string).length > 80 ||
    (p['type'] !== 'remote' && p['type'] !== 'local')) return false;
  if (p['desc'] !== undefined && (typeof p['desc'] !== 'string' || (p['desc'] as string).length > 500)) return false;
  if (p['pinnedAt'] !== undefined && !validBackupTimestamp(p['pinnedAt'] as number)) return false;
  if (p['updated'] !== undefined && !validBackupTimestamp(p['updated'] as number)) return false;
  if (p['lastCheckAt'] !== undefined && !validBackupTimestamp(p['lastCheckAt'] as number)) return false;
  if (p['autoUpdate'] !== undefined && typeof p['autoUpdate'] !== 'boolean') return false;
  if (p['lastCheckResult'] !== undefined &&
    !['never', 'unchanged', 'updated', 'failed-retained', 'rollback-failed'].includes(p['lastCheckResult'] as string)) return false;
  const url = p['url'];
  if (url !== undefined && (typeof url !== 'string' || (url as string).length > 8192 ||
    /[\x00-\x20\x7f]/.test(url as string))) return false;
  if (p['type'] === 'remote' && (typeof url !== 'string' || !/^https?:\/\//i.test(url))) return false;
  const desktopRules = p['desktopRuleOverride'];
  if (desktopRules !== undefined && (!Array.isArray(desktopRules) || desktopRules.length > 2000 ||
    desktopRules.some((rule: Object): boolean => typeof rule !== 'string' || rule.trim().length === 0 || rule.length > 1024 || /[\r\n\x00]/.test(rule)))) return false;
  const desktopConfig = p['desktopConfigOverride'];
  if (desktopConfig !== undefined) {
    if (!safeBackupObject(desktopConfig)) return false;
    const fields = desktopConfig as Record<string, Object | undefined>;
    for (const key of Object.keys(fields)) {
      if (key === 'log-level') {
        if (typeof fields[key] !== 'string' || !['silent', 'error', 'warning', 'info', 'debug'].includes(fields[key] as string)) return false;
      } else if (key === 'unified-delay') {
        if (typeof fields[key] !== 'boolean') return false;
      } else return false;
    }
  }
  const selected = p['proxySelected'];
  if (selected !== undefined) {
    if (!safeBackupObject(selected)) return false;
    const map = selected as Record<string, Object | undefined>;
    const names = Object.keys(map);
    if (names.length > 256 || names.some((name: string): boolean => name.length === 0 || name.length > 512 ||
      typeof map[name] !== 'string' || (map[name] as string).length === 0 || (map[name] as string).length > 512)) return false;
  }
  const extra = p['extra'];
  if (extra !== undefined) {
    if (!safeBackupObject(extra)) return false;
    const quota = extra as Record<string, Object | undefined>;
    const fields: string[] = ['upload', 'download', 'total', 'expire'];
    for (const field of fields) {
      const value = quota[field] as number;
      if (typeof value !== 'number' || !Number.isSafeInteger(value) || value < 0) return false;
    }
    if ((quota['expire'] as number) > 253402300799) return false;
  }
  return true;
}

/** Apply the same limit at export, import and encryption boundaries. */
export function backupPayloadFits(byteLength: number): boolean {
  return Number.isSafeInteger(byteLength) && byteLength > 0 && byteLength <= BACKUP_MAX_PAYLOAD;
}
