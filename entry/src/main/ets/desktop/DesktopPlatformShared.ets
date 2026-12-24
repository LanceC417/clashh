import { common } from '@kit.AbilityKit';
import { preferences } from '@kit.ArkData';
import { fileIo } from '@kit.CoreFileKit';

/**
 * Shared by the main process and the status-bar extension. Only the main process writes preferences
 * and the language mirror; the extension reads the mirror as a plain file and never opens ArkData.
 */
export const PLATFORM_PREFS_NAME: string = 'clashh_desktop_platform';
export type EffectiveLanguage = 'zh' | 'en';
export type PlatformFlagKey = 'statusBarRequested' | 'hotkeyRequested';
export const STATUS_BAR_REQUESTED_KEY: PlatformFlagKey = 'statusBarRequested';
export const HOTKEY_REQUESTED_KEY: PlatformFlagKey = 'hotkeyRequested';
export const LANGUAGE_MIRROR_FILE: string = 'clashh_desktop_language.mirror';
export const APP_PREFS_NAME: string = 'clashh_desktop';
export const APP_LANGUAGE_KEY: string = 'language';

export type FlagLoadStatus = 'loaded' | 'first_run' | 'unavailable';

export interface DesktopPlatformFlags {
  statusBarRequested: boolean;
  hotkeyRequested: boolean;
}

export interface DesktopFlagsLoadResult {
  flags: DesktopPlatformFlags;
  status: FlagLoadStatus;
}

/** Only an explicitly stored boolean false disables a capability. Missing or damaged values default on. */
export function normalizeRequestedFlag(value: preferences.ValueType | undefined | null): boolean {
  return value === false || value === 'false' ? false : true;
}

export function resolveEffectiveLanguage(savedLanguage: string | undefined | null, systemLanguage: string | undefined | null): EffectiveLanguage {
  if (savedLanguage === 'zh' || savedLanguage === 'en') {
    return savedLanguage;
  }
  return typeof systemLanguage === 'string' && systemLanguage.toLowerCase().startsWith('en') ? 'en' : 'zh';
}

/** Effective language handed to the mirror writer. Valid saved choices win; otherwise use the system locale. */
export function resolveLanguageChoice(savedLanguage: string | undefined | null, systemLanguage: string | undefined | null): EffectiveLanguage {
  return resolveEffectiveLanguage(savedLanguage, systemLanguage);
}

/** Reads flags independently from phone UI preferences. A failed read is fail-closed and never writes. */
export async function loadDesktopPlatformFlags(context: common.Context | null): Promise<DesktopFlagsLoadResult> {
  if (context === null || context === undefined) {
    return { flags: { statusBarRequested: false, hotkeyRequested: false }, status: 'unavailable' };
  }
  try {
    const store: preferences.Preferences = await preferences.getPreferences(context, { name: PLATFORM_PREFS_NAME });
    const statusValue: preferences.ValueType = await store.get(STATUS_BAR_REQUESTED_KEY, true);
    const hotkeyValue: preferences.ValueType = await store.get(HOTKEY_REQUESTED_KEY, true);
    return {
      flags: {
        statusBarRequested: normalizeRequestedFlag(statusValue),
        hotkeyRequested: normalizeRequestedFlag(hotkeyValue)
      },
      status: 'loaded'
    };
  } catch (error) {
    console.warn('[DesktopPlatformShared] preference load failed: ' + (error ? JSON.stringify(error) : 'unknown'));
    return { flags: { statusBarRequested: false, hotkeyRequested: false }, status: 'unavailable' };
  }
}

/** Persists only the chosen key and flushes it. Returns false on any failure; callers keep runtime truth. */
export async function saveDesktopPlatformFlag(context: common.Context | null, key: PlatformFlagKey, value: boolean): Promise<boolean> {
  if (context === null || context === undefined) {
    return false;
  }
  try {
    const store: preferences.Preferences = await preferences.getPreferences(context, { name: PLATFORM_PREFS_NAME });
    await store.put(key, value);
    await store.flush();
    return true;
  } catch (error) {
    console.warn('[DesktopPlatformShared] preference save failed: ' + (error ? JSON.stringify(error) : 'unknown'));
    return false;
  }
}

/** Main-process-only read of the language choice saved by DesktopShell. Leaves phone preferences untouched. */
export async function readSavedApplicationLanguage(context: common.Context | null): Promise<string> {
  if (context === null || context === undefined) {
    return 'auto';
  }
  try {
    const store: preferences.Preferences = await preferences.getPreferences(context, { name: APP_PREFS_NAME });
    const value: preferences.ValueType = await store.get(APP_LANGUAGE_KEY, 'auto');
    return typeof value === 'string' ? value : 'auto';
  } catch (error) {
    console.warn('[DesktopPlatformShared] language load failed: ' + (error ? JSON.stringify(error) : 'unknown'));
    return 'auto';
  }
}

function mirrorPath(context: common.Context | null): string {
  if (context === null || context === undefined || typeof context.filesDir !== 'string' || context.filesDir.length === 0) {
    return '';
  }
  return context.filesDir + '/' + LANGUAGE_MIRROR_FILE;
}

/** Main-process single writer: temp file, fsync, close, atomic rename. The temp file is removed on failure. */
export async function writeLanguageMirror(context: common.Context | null, language: EffectiveLanguage): Promise<boolean> {
  const target: string = mirrorPath(context);
  if (target.length === 0) {
    return false;
  }
  const temp: string = target + '.tmp';
  let file: fileIo.File | null = null;
  try {
    const opened: fileIo.File = await fileIo.open(temp, fileIo.OpenMode.WRITE_ONLY | fileIo.OpenMode.CREATE | fileIo.OpenMode.TRUNC);
    file = opened;
    await fileIo.write(opened.fd, language === 'en' ? 'en' : 'zh');
    await fileIo.fsync(opened.fd);
    await fileIo.close(opened);
    file = null;
    await fileIo.rename(temp, target);
    return true;
  } catch (error) {
    console.warn('[DesktopPlatformShared] language mirror write failed: ' + (error ? JSON.stringify(error) : 'unknown'));
    if (file !== null) {
      try { await fileIo.close(file); } catch (closeError) { console.warn('[DesktopPlatformShared] mirror close failed'); }
    }
    try { if (fileIo.accessSync(temp)) { fileIo.unlinkSync(temp); } } catch (cleanupError) { console.warn('[DesktopPlatformShared] mirror cleanup failed'); }
    return false;
  }
}

/** The mirrored desktop language, or undefined when the desktop app never saved a readable one. */
export function readSavedLanguageMirror(context: common.Context | null): EffectiveLanguage | undefined {
  const target: string = mirrorPath(context);
  if (target.length === 0) {
    return undefined;
  }
  try {
    if (!fileIo.accessSync(target)) {
      return undefined;
    }
    const value: string = fileIo.readTextSync(target).trim();
    return value === 'en' || value === 'zh' ? value : undefined;
  } catch (error) {
    console.warn('[DesktopPlatformShared] language mirror read failed');
    return undefined;
  }
}

/** Read-only extension-side lookup. Any missing/corrupt mirror safely falls back to Chinese. */
export function readLanguageMirror(context: common.Context | null): EffectiveLanguage {
  return readSavedLanguageMirror(context) ?? 'zh';
}

// Positional primitives avoid ArkTS structural typing when called with the service snapshot in ArkUI.
export function canRegisterStatusBar(is2in1: boolean, isApi26: boolean, busy: boolean, registered: boolean, state: string): boolean {
  return is2in1 && isApi26 && !busy && !registered && (state === 'available' || state === 'error');
}

export function canRemoveStatusBar(is2in1: boolean, isApi26: boolean, busy: boolean, registered: boolean): boolean {
  return is2in1 && isApi26 && !busy && registered;
}

export function canRefreshStatusBar(is2in1: boolean, isApi26: boolean, busy: boolean, state: string): boolean {
  return is2in1 && isApi26 && !busy && (state === 'available' || state === 'error');
}

export function canEnableHotkeys(is2in1: boolean, isApi14: boolean, busy: boolean, state: string): boolean {
  return is2in1 && isApi14 && !busy && (state === 'available' || state === 'error' || state === 'disabled');
}

export function canDisableHotkeys(is2in1: boolean, isApi14: boolean, busy: boolean, state: string, activeCount: number, requested: boolean): boolean {
  return is2in1 && isApi14 && !busy && (state === 'available' || state === 'error') && (activeCount > 0 || requested);
}

export function canQueryAutoStartup(is2in1: boolean, isApi26: boolean, busy: boolean, state: string, supported: boolean): boolean {
  return is2in1 && isApi26 && !busy && (state === 'available' || state === 'error') && supported;
}
