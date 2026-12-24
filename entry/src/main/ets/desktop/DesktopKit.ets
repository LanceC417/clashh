// DesktopKit：桌面专属设计令牌、双语帮助函数与独立偏好存储（不写入移动端外观键）。
import { common } from '@kit.AbilityKit';
import { preferences } from '@kit.ArkData';

export const DESKTOP_PREFS_NAME = 'clashh_desktop';
export const FONT_CHOICES: number[] = [0.9, 1.0, 1.1, 1.25];
export const LOG_INTERVALS: number[] = [1, 2, 5, 10, 30];

export interface DesktopPrefsData {
  theme: string;
  language: string;
  fontSize: number;
  density: string;
  logAuto: boolean;
  logInterval: number;
  logLevel: string;
  logMask: boolean;
  petEnabled: boolean;
}

export const DEFAULT_DESKTOP_PREFS: DesktopPrefsData = {
  theme: 'auto',
  language: 'auto',
  fontSize: 1.0,
  density: 'comfortable',
  logAuto: true,
  logInterval: 2,
  logLevel: 'all',
  logMask: true,
  petEnabled: true
};

export function L(lang: string, zh: string, en: string): string {
  return lang === 'en' ? en : zh;
}

export function clampNumber(value: number, min: number, max: number): number {
  return Math.max(min, Math.min(max, value));
}

export function normalizePrefs(raw: DesktopPrefsData): DesktopPrefsData {
  const theme = raw.theme === 'light' || raw.theme === 'dark' ? raw.theme : 'auto';
  const language = raw.language === 'zh' || raw.language === 'en' ? raw.language : 'auto';
  const fontSize = FONT_CHOICES.indexOf(raw.fontSize) >= 0 ? raw.fontSize : 1.0;
  const density = raw.density === 'compact' ? 'compact' : 'comfortable';
  const logLevel = ['all', 'debug', 'info', 'warning', 'error'].indexOf(raw.logLevel) >= 0 ? raw.logLevel : 'all';
  const logInterval = LOG_INTERVALS.indexOf(raw.logInterval) >= 0 ? raw.logInterval : 2;
  return {
    theme: theme, language: language, fontSize: fontSize, density: density,
    logAuto: raw.logAuto === true, logInterval: logInterval, logLevel: logLevel,
    logMask: raw.logMask !== false, petEnabled: raw.petEnabled !== false
  };
}

export async function loadDesktopPrefs(context: common.Context): Promise<DesktopPrefsData> {
  try {
    const store = await preferences.getPreferences(context, { name: DESKTOP_PREFS_NAME });
    const raw: DesktopPrefsData = {
      theme: String(await store.get('theme', 'auto')),
      language: String(await store.get('language', 'auto')),
      fontSize: Number(await store.get('fontSize', 1.0)),
      density: String(await store.get('density', 'comfortable')),
      logAuto: Boolean(await store.get('logAuto', true)),
      logInterval: Number(await store.get('logInterval', 2)),
      logLevel: String(await store.get('logLevel', 'all')),
      logMask: Boolean(await store.get('logMask', true)),
      petEnabled: Boolean(await store.get('petEnabled', true))
    };
    return normalizePrefs(raw);
  } catch (error) {
    console.warn('[DesktopPrefs] load failed: ' + (error as Error).message);
    return normalizePrefs(DEFAULT_DESKTOP_PREFS);
  }
}

export async function saveDesktopPrefs(context: common.Context, data: DesktopPrefsData): Promise<void> {
  try {
    const normalized = normalizePrefs(data);
    const store = await preferences.getPreferences(context, { name: DESKTOP_PREFS_NAME });
    await store.put('theme', normalized.theme);
    await store.put('language', normalized.language);
    await store.put('fontSize', normalized.fontSize);
    await store.put('density', normalized.density);
    await store.put('logAuto', normalized.logAuto);
    await store.put('logInterval', normalized.logInterval);
    await store.put('logLevel', normalized.logLevel);
    await store.put('logMask', normalized.logMask);
    await store.put('petEnabled', normalized.petEnabled);
    await store.flush();
  } catch (error) {
    throw error as Error;
  }
}

export async function resetDesktopPrefs(context: common.Context): Promise<DesktopPrefsData> {
  const defaults = normalizePrefs(JSON.parse(JSON.stringify(DEFAULT_DESKTOP_PREFS)) as DesktopPrefsData);
  await saveDesktopPrefs(context, defaults);
  return defaults;
}

export interface DesktopPalette {
  dark: boolean;
  bg: string;
  sidebar: string;
  surface: string;
  raised: string;
  surfaceAlt: string;
  border: string;
  borderStrong: string;
  text: string;
  secondary: string;
  muted: string;
  accent: string;
  accentStrong: string;
  accentSoft: string;
  success: string;
  successSoft: string;
  warning: string;
  warningSoft: string;
  danger: string;
  dangerSoft: string;
  input: string;
  hover: string;
  navSelected: string;
  focus: string;
  overlay: string;
  heroStart: string;
  heroEnd: string;
  chartDown: string;
  chartUp: string;
}

const LIGHT: DesktopPalette = {
  dark: false, bg: '#F3F6F9', sidebar: '#FFFFFF', surface: '#FFFFFF', raised: '#FFFFFF',
  surfaceAlt: '#F2F5F8', border: '#E0E6EE', borderStrong: '#C9D2DD', text: '#1D2633', secondary: '#4B5D72',
  muted: '#5D6F84', accent: '#155EEF', accentStrong: '#0D47C7', accentSoft: '#E8F0FF', success: '#087A55',
  successSoft: '#E4F6EE', warning: '#955600', warningSoft: '#FFF1D6', danger: '#AD3648', dangerSoft: '#FDECEA',
  input: '#F4F7FA', hover: '#F0F4FA', navSelected: '#E5EEFF', focus: '#0A57D0', overlay: '#66121C2E',
  heroStart: '#12345B', heroEnd: '#1A5791', chartDown: '#2673FA', chartUp: '#C9761D'
};
const DARK: DesktopPalette = {
  dark: true, bg: '#0D131B', sidebar: '#111923', surface: '#172230', raised: '#1C2A3B',
  surfaceAlt: '#1A2736', border: '#2B3B4E', borderStrong: '#3B4E64', text: '#F0F5FB', secondary: '#B2C0D0',
  muted: '#8D9FB3', accent: '#6FA8FF', accentStrong: '#A9C9FF', accentSoft: '#1B3555', success: '#5AD49B',
  successSoft: '#143B2E', warning: '#F5B95E', warningSoft: '#42321B', danger: '#FF9188', dangerSoft: '#482725',
  input: '#111B27', hover: '#213144', navSelected: '#1C3554', focus: '#8FBFFF', overlay: '#99050910',
  heroStart: '#15273D', heroEnd: '#1E4267', chartDown: '#72ABFF', chartUp: '#FFC15C'
};

export function palette(dark: boolean): DesktopPalette {
  return dark ? DARK : LIGHT;
}

export function formatBytes(value: number): string {
  if (!Number.isFinite(value) || value <= 0) return '0 B';
  const units: string[] = ['B', 'KB', 'MB', 'GB', 'TB'];
  let v = value;
  let i = 0;
  while (v >= 1024 && i < units.length - 1) { v /= 1024; i++; }
  return (i === 0 ? Math.round(v).toString() : v.toFixed(v >= 100 ? 0 : v >= 10 ? 1 : 2)) + ' ' + units[i];
}

export function formatRate(value: number): string {
  return formatBytes(value) + '/s';
}

export function formatDuration(ms: number): string {
  if (!Number.isFinite(ms) || ms <= 0) return '00:00:00';
  const total = Math.floor(ms / 1000);
  const h = Math.floor(total / 3600);
  const m = Math.floor((total % 3600) / 60);
  const s = total % 60;
  return h.toString().padStart(2, '0') + ':' + m.toString().padStart(2, '0') + ':' + s.toString().padStart(2, '0');
}

export function formatTime(epochMs: number, withSeconds: boolean = false): string {
  if (!epochMs || epochMs <= 0) return '—';
  const d = new Date(epochMs);
  const p = (n: number): string => n.toString().padStart(2, '0');
  const base = p(d.getHours()) + ':' + p(d.getMinutes());
  return withSeconds ? base + ':' + p(d.getSeconds()) : base;
}

export function formatDateTime(epochMs: number): string {
  if (!epochMs || epochMs <= 0) return '—';
  const d = new Date(epochMs);
  return d.getFullYear() + '-' + (d.getMonth() + 1).toString().padStart(2, '0') + '-' + d.getDate().toString().padStart(2, '0') + ' ' + formatTime(epochMs);
}

export function modeLabel(mode: string, lang: string): string {
  if (mode === 'global') return L(lang, '全局', 'Global');
  if (mode === 'direct') return L(lang, '直连', 'Direct');
  if (mode === 'rule') return L(lang, '规则', 'Rule');
  return mode || L(lang, '未知', 'Unknown');
}

/** 本项目自有的友好错误文案：键为内部错误码，值为可直接展示的安全文本。 */
const FRIENDLY_ERROR_TEXT: Record<string, string> = {
    'DESKTOP_NO_PROFILE': '请先在“配置”页导入并选择一个有效配置。',
    'PORT_RANGE': '端口必须在 1024–65535 之间。',
    'DESKTOP_BUSY': '当前有操作正在进行，请稍候。',
    'DESKTOP_DISCONNECT_FIRST': '请先断开当前本地代理，再应用网络设置。',
    'DESKTOP_NOT_ATTACHED': '桌面服务尚未就绪，请稍后重试。',
    'LOCAL_NOT_CONFIRMED': '内核未确认本地代理入口可用，请检查配置与监听端口。',
    'LOCAL_PROFILE_MISMATCH': '配置在启动期间发生变化，本地代理已回滚。',
    'TUN_NOT_CONFIRMED': '内核未确认虚拟网卡已启动，请检查系统授权与配置。',
    'VPN_BUSY': '系统 VPN 正在启动或停止，请稍候。',
    'CORE_CHANNEL_LOST': '与内核的控制通道已断开，请确认断开后重新连接。',
    'DESKTOP_LOCAL_STOP_NOT_CONFIRMED': '内核尚未确认本地代理已停止，请重试断开。',
    'DESKTOP_CORE_CHANNEL_LOST': '与内核的控制通道已断开，请确认断开后重新连接。',
    'DESKTOP_TUNNEL_STATE_INVALID': '内核未返回可确认的连接状态，请重试或检查诊断。',
    'DESKTOP_MTU_RECONNECT_REQUIRED': '修改 MTU 前请先断开虚拟网卡。',
    'DESKTOP_MTU_RANGE': 'MTU 必须为 1280–1500 的整数。',
    'DISCONNECT_NOT_CONFIRMED': '系统尚未确认旧会话完全释放，请重试断开。'
};

export function errorText(error: Object | null | undefined): string {
  if (!error) return '';
  const msg = (error as Error).message;
  const raw: string = msg ? msg : String(error);
  return FRIENDLY_ERROR_TEXT[raw] !== undefined ? FRIENDLY_ERROR_TEXT[raw] : raw;
}

/** 与 FRIENDLY_ERROR_TEXT 同键的英文文案。 */
const FRIENDLY_ERROR_TEXT_EN: Record<string, string> = {
    'DESKTOP_NO_PROFILE': 'Import and select a valid profile on the Profiles page first.',
    'PORT_RANGE': 'The port must be between 1024 and 65535.',
    'DESKTOP_BUSY': 'Another operation is in progress. Please wait.',
    'DESKTOP_DISCONNECT_FIRST': 'Disconnect the local proxy before applying network settings.',
    'DESKTOP_NOT_ATTACHED': 'The desktop service is not ready yet. Try again shortly.',
    'LOCAL_NOT_CONFIRMED': 'The core did not confirm that the local proxy is reachable. Check the profile and listening port.',
    'LOCAL_PROFILE_MISMATCH': 'The profile changed during startup, so the local proxy was rolled back.',
    'TUN_NOT_CONFIRMED': 'The core did not confirm that the virtual network adapter started. Check system permission and the profile.',
    'VPN_BUSY': 'The system VPN is starting or stopping. Please wait.',
    'CORE_CHANNEL_LOST': 'The control channel to the core was lost. Confirm it is disconnected, then reconnect.',
    'DESKTOP_LOCAL_STOP_NOT_CONFIRMED': 'The core has not confirmed that the local proxy stopped. Try disconnecting again.',
    'DESKTOP_CORE_CHANNEL_LOST': 'The control channel to the core was lost. Confirm it is disconnected, then reconnect.',
    'DESKTOP_TUNNEL_STATE_INVALID': 'The core did not return a usable connection state. Retry or check diagnostics.',
    'DESKTOP_MTU_RECONNECT_REQUIRED': 'Disconnect the virtual network adapter before changing the MTU.',
    'DESKTOP_MTU_RANGE': 'The MTU must be a whole number from 1280 to 1500.',
    'DISCONNECT_NOT_CONFIRMED': 'The system has not confirmed that the previous session was released. Try disconnecting again.'
};

interface BilingualText {
  key: string;
  zh: string;
  en: string;
}

/** 编辑类错误码的说明，只在展示时使用；errorText 仍返回原始错误码，供页面判断回滚与冲突状态。 */
const EDITOR_ERROR_TEXT: BilingualText[] = [
  { key: 'DESKTOP_DRAFT_TOO_LARGE', zh: '草稿超过 12 MB 上限。', en: 'The draft exceeds the 12 MB limit.' },
  { key: 'DESKTOP_DRAFT_INVALID', zh: '草稿内容已损坏，或名称超过 80 个字符。', en: 'The draft is damaged, or its name is longer than 80 characters.' },
  { key: 'DESKTOP_DRAFT_ID_MISMATCH', zh: '草稿不属于当前配置。', en: 'The draft belongs to another profile.' },
  { key: 'DESKTOP_DRAFT_WRITE_FAILED', zh: '草稿未能完整写入，请检查剩余空间。', en: 'The draft could not be written completely. Check free space.' },
  { key: 'DESKTOP_DRAFT_BACKUP_FAILED', zh: '替换草稿前未能确认备份。', en: 'The backup could not be confirmed before replacing the draft.' },
  { key: 'DESKTOP_DRAFT_REPLACE_FAILED', zh: '草稿文件替换失败', en: 'Replacing the draft file failed' },
  { key: 'DESKTOP_RULE_DUPLICATE', zh: '已有相同规则。', en: 'The same rule already exists.' },
  { key: 'DESKTOP_RULE_LIMIT', zh: '规则已达 2000 条上限。', en: 'The 2,000-rule limit has been reached.' },
  { key: 'DESKTOP_RULE_PORT_INVALID', zh: '端口或端口范围无效。', en: 'The port or port range is invalid.' },
  { key: 'DESKTOP_RULE_TARGET_INVALID', zh: '策略在当前配置中不存在。', en: 'The policy does not exist in this profile.' },
  { key: 'DESKTOP_RULE_VALUE_INVALID', zh: '匹配值为空、过长或含有逗号、换行。', en: 'The match value is empty, too long, or contains a comma or line break.' },
  { key: 'DESKTOP_RULE_INDEX_INVALID', zh: '规则列表已变化，请重新选择。', en: 'The rule list changed. Select the rule again.' },
  { key: 'DESKTOP_RULE_OVERRIDE_INVALID', zh: '独立规则格式无效。', en: 'The rule override is invalid.' },
  { key: 'DESKTOP_RULE_PROFILE_UNAVAILABLE', zh: '配置不存在，或有尚未处理的恢复副本。', en: 'The profile is missing or has a pending recovery copy.' },
  { key: 'DESKTOP_RULE_READBACK_FAILED', zh: '保存后回读不一致。', en: 'The saved rules did not match when read back.' },
  { key: 'DESKTOP_CONFIG_READBACK_FAILED', zh: '保存后回读不一致。', en: 'The saved settings did not match when read back.' },
  { key: 'DESKTOP_CONFIG_OVERRIDE_INVALID', zh: '独立参数无效。', en: 'The profile settings are invalid.' },
  { key: 'DESKTOP_PROFILE_NAME_INVALID', zh: '名称不能为空，且不超过 80 个字符。', en: 'The name must contain 1 to 80 characters.' },
  { key: 'DESKTOP_LOCAL_PROFILE_REQUIRED', zh: '只能编辑本地配置。', en: 'Only local profiles can be edited.' },
  { key: 'DESKTOP_LOCAL_WRITE_FAILED', zh: '配置文件写入后回读不一致。', en: 'The profile file did not match when read back.' },
  { key: 'DESKTOP_LOCAL_SNAPSHOT_FAILED', zh: '未能建立安全副本。', en: 'The safety copy could not be created.' },
  { key: 'DESKTOP_PREVIEW_TOO_LARGE', zh: '预览内容过大。', en: 'The preview is too large.' },
  { key: 'DESKTOP_PREVIEW_EMPTY', zh: '内核没有返回可预览的内容。', en: 'The core returned nothing to preview.' },
  { key: 'DESKTOP_PREVIEW_UNSUPPORTED', zh: '当前内核不支持预览。', en: 'The current core does not support previews.' }
];

/** 内核、RPC 宿主与视图模型抛出的固定中文句子；长句在前，避免先命中其前缀。 */
const FIXED_ERROR_TEXT: BilingualText[] = [
  { key: '', zh: '本地代理启动失败：内核未通过回环 SOCKS5 握手确认入口可用', en: 'Local proxy did not start: the core did not pass the loopback SOCKS5 check' },
  { key: '', zh: '本地代理启动失败：内核状态已变化', en: 'Local proxy did not start: the core state changed' },
  { key: '', zh: '本地代理未启动：虚拟网卡正在运行', en: 'Local proxy did not start: the virtual network adapter is running' },
  { key: '', zh: '本地代理未启动：请先选择并加载配置', en: 'Local proxy did not start: select and load a profile first' },
  { key: '', zh: '虚拟网卡未启动：请先断开当前本地代理', en: 'Virtual network adapter did not start: disconnect the local proxy first' },
  { key: '', zh: '供应商更新未确认：内核返回了无法解析的结果', en: 'Provider update not confirmed: the core returned an unreadable result' },
  { key: '', zh: '供应商更新未确认：内核返回了异常结果', en: 'Provider update not confirmed: the core returned an unexpected result' },
  { key: '', zh: '供应商更新未确认：内核未返回 ok 状态', en: 'Provider update not confirmed: the core did not return an ok status' },
  { key: '', zh: '缺少供应商名称', en: 'The provider name is missing' },
  { key: '', zh: '供应商名称无效', en: 'The provider name is invalid' },
  { key: '', zh: '本地代理启动失败', en: 'Local proxy did not start' }
];
const LOCAL_START_FAILED_ZH: string = '本地代理启动失败：';
const LOCAL_START_FAILED_EN: string = 'Local proxy did not start: ';
const PROVIDER_MISSING_ZH: string = '供应商不存在: ';
const LOCAL_HOST_NOTE_ZH: string = '（本地宿主恢复未确认）';
const LOCAL_HOST_NOTE_EN: string = ' (local host recovery not confirmed)';
const TUN_ROLLBACK_NOTE: RegExp = /^([\s\S]*)（TUN 回滚未确认: ([\s\S]*)）$/;

/**
 * 把已生成的错误文本换成界面语言。只替换本项目自己的错误码与固定句子（可嵌在组合信息中），
 * 节点名、供应商名和内核原文保持不变。
 */
export function localizeErrorText(value: string, lang: string): string {
  let text: string = value;
  for (const item of EDITOR_ERROR_TEXT) {
    if (text === item.key) return L(lang, item.zh, item.en);
    if (text.startsWith(item.key + ': ')) {
      text = L(lang, item.zh + '：', item.en + ': ') + text.slice(item.key.length + 2);
      break;
    }
  }
  const codes: string[] = Object.keys(FRIENDLY_ERROR_TEXT);
  if (codes.indexOf(text) >= 0) return L(lang, FRIENDLY_ERROR_TEXT[text], FRIENDLY_ERROR_TEXT_EN[text]);
  if (lang !== 'en') return text;
  const note: RegExpMatchArray | null = text.match(TUN_ROLLBACK_NOTE);
  if (note !== null) text = note[1] + ' (TUN rollback not confirmed: ' + note[2] + ')';
  text = text.split(LOCAL_HOST_NOTE_ZH).join(LOCAL_HOST_NOTE_EN);
  for (const code of codes) text = text.split(FRIENDLY_ERROR_TEXT[code]).join(FRIENDLY_ERROR_TEXT_EN[code]);
  if (text.startsWith(PROVIDER_MISSING_ZH)) return 'Provider not found: ' + text.slice(PROVIDER_MISSING_ZH.length);
  for (const item of FIXED_ERROR_TEXT) text = text.split(item.zh).join(item.en);
  if (text.startsWith('Local proxy did not start：')) text = LOCAL_START_FAILED_EN + text.slice(LOCAL_START_FAILED_EN.length - 1);
  return text;
}

/** 页面展示用错误文本，跟随界面语言。需要判断错误码时仍使用 errorText。 */
export function displayError(error: Object | null | undefined, lang: string): string {
  return localizeErrorText(errorText(error), lang);
}

/** 附在固定失败提示后的原因：去掉外层结果码、折叠换行并限制长度；没有原因时返回空串。 */
export function errorReason(error: Object | null | undefined, lang: string): string {
  const raw: string = errorText(error).replace(/^DESKTOP_[A-Z_]+_(?:RESTORED|ROLLBACK_FAILED)(?:: |$)/, '');
  const text: string = localizeErrorText(raw, lang).replace(/\s+/g, ' ').trim();
  if (text.length === 0) return '';
  return L(lang, '原因：', ' Reason: ') + (text.length > 240 ? text.slice(0, 240) + '…' : text);
}

/** 是否为本项目自有文本：全大写错误码与固定文案可原样展示；其余可能是内核原文。 */
export function isOwnErrorText(value: string): boolean {
  if (value.length === 0) return false;
  if (/^[A-Z][A-Z0-9_]{1,63}$/.test(value)) return true;
  const codes: string[] = Object.keys(FRIENDLY_ERROR_TEXT);
  for (let i = 0; i < codes.length; i++) {
    if (FRIENDLY_ERROR_TEXT[codes[i]] === value) return true;
  }
  return FIXED_ERROR_TEXT.some((item: BilingualText): boolean => item.zh === value);
}

/** 展示用错误文本：自有文案与错误码按界面语言显示；其余（可能含节点名、域名或凭据）统一省略。 */
export function safeErrorDisplay(value: string, lang: string): string {
  if (value.length === 0) return '';
  if (isOwnErrorText(value)) return localizeErrorText(value, lang);
  const note: RegExpMatchArray | null = value.match(TUN_ROLLBACK_NOTE);
  if (note !== null) {
    const cleanup: string = safeErrorDisplay(note[2], lang);
    return safeErrorDisplay(note[1], lang) + L(lang, '（TUN 回滚未确认：' + cleanup + '）', ' (TUN rollback not confirmed: ' + cleanup + ')');
  }
  if (value.endsWith(LOCAL_HOST_NOTE_ZH)) {
    return safeErrorDisplay(value.slice(0, value.length - LOCAL_HOST_NOTE_ZH.length), lang) + L(lang, LOCAL_HOST_NOTE_ZH, LOCAL_HOST_NOTE_EN);
  }
  const omitted: string = L(lang, '已报告（详情已省略）', 'reported (details omitted)');
  return value.startsWith(LOCAL_START_FAILED_ZH) ? L(lang, LOCAL_START_FAILED_ZH, LOCAL_START_FAILED_EN) + omitted : omitted;
}
