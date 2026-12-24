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

/** 是否为本项目自有文本：全大写错误码与友好文案可原样展示；其余可能是内核原文。 */
export function isOwnErrorText(value: string): boolean {
  if (value.length === 0) return false;
  if (/^[A-Z][A-Z0-9_]{1,63}$/.test(value)) return true;
  const codes: string[] = Object.keys(FRIENDLY_ERROR_TEXT);
  for (let i = 0; i < codes.length; i++) {
    if (FRIENDLY_ERROR_TEXT[codes[i]] === value) return true;
  }
  return false;
}

/** 展示用错误文本：自有文案与错误码原样显示；其余（可能含节点名、域名或凭据）统一省略。 */
export function safeErrorDisplay(value: string, lang: string): string {
  if (value.length === 0) return '';
  if (isOwnErrorText(value)) return value;
  return L(lang, '已报告（详情已省略）', 'reported (details omitted)');
}
