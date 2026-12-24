// DesktopPlatformService：PC 专属增强能力的唯一状态与生命周期入口。
// 所有系统接口仅在 2in1 + 对应 API 可用性探测通过后调用；任何一项失败都独立降级，不影响本地代理或主界面。
// 用户选择保存在独立桌面偏好；恢复窗口期间从不写偏好，只有显式操作成功（或已处于目标状态）才写。
import { autoStartupManager, common } from '@kit.AbilityKit';
import { BusinessError, deviceInfo } from '@kit.BasicServicesKit';
import { KeyCode, inputConsumer } from '@kit.InputKit';
import { image } from '@kit.ImageKit';
import { statusBarManager } from '@kit.DeskTopExtensionKit';
import {
  EffectiveLanguage, DesktopFlagsLoadResult, PlatformFlagKey,
  STATUS_BAR_REQUESTED_KEY, HOTKEY_REQUESTED_KEY, loadDesktopPlatformFlags, saveDesktopPlatformFlag,
  readSavedApplicationLanguage, resolveEffectiveLanguage, writeLanguageMirror
} from './DesktopPlatformShared';
import { bindTextLanguage } from './DesktopTextLanguage';

export type DesktopPlatformState = 'unknown' | 'checking' | 'available' | 'unavailable' | 'error' | 'disabled';

export interface DesktopPlatformSnapshot {
  is2in1: boolean;
  isApi14: boolean;
  isApi26: boolean;
  statusBarRequested: boolean;
  statusBarState: DesktopPlatformState;
  statusBarRegistered: boolean;
  statusBarBusy: boolean;
  statusBarMessage: string;
  hotkeyRequested: boolean;
  hotkeyState: DesktopPlatformState;
  hotkeyBusy: boolean;
  hotkeyActiveCount: number;
  hotkeyMessage: string;
  lastHotkeyAction: string;
  lastHotkeyAt: number;
  autoStartupState: DesktopPlatformState;
  autoStartupBusy: boolean;
  autoStartupSupported: boolean;
  autoStartupEnabled: boolean;
  autoStartupQueried: boolean;
  autoStartupMessage: string;
}

export const DESKTOP_HOTKEY_COUNT: number = 7;

class DesktopHotkeyBinding {
  readonly id: string;
  readonly tab: string;
  readonly options: inputConsumer.HotkeyOptions;
  callback: ((event: inputConsumer.HotkeyOptions) => void) | null = null;
  active: boolean = false;
  constructor(id: string, tab: string, finalKey: number) {
    this.id = id;
    this.tab = tab;
    this.options = { preKeys: [KeyCode.KEYCODE_CTRL_LEFT, KeyCode.KEYCODE_SHIFT_LEFT], finalKey: finalKey, isRepeat: false };
  }
}

const DESKTOP_SHORTCUT_HINTS: string[] = [
  'Ctrl+Shift+H', 'Ctrl+Shift+1', 'Ctrl+Shift+2', 'Ctrl+Shift+3', 'Ctrl+Shift+4', 'Ctrl+Shift+5', 'Ctrl+Shift+6'
];

function errorCodeOf(error: Object): number {
  const code = (error as BusinessError).code;
  return typeof code === 'number' ? code : 0;
}

/** 状态文案同时保存两种语言，展示时才选取：切换语言后已有的提示也会一起更新。 */
class PlatformText {
  readonly zh: string;
  readonly en: string;
  constructor(zh: string, en: string) { this.zh = zh; this.en = en; }
  plus(next: PlatformText): PlatformText { return new PlatformText(this.zh + next.zh, this.en + next.en); }
  static join(parts: PlatformText[]): PlatformText {
    return new PlatformText(parts.map((part: PlatformText): string => part.zh).join('；'),
      parts.map((part: PlatformText): string => part.en).join('; '));
  }
}
const NO_TEXT: PlatformText = new PlatformText('', '');

function describeError(action: PlatformText, error: Object): PlatformText {
  const code = errorCodeOf(error);
  if (code === 1010710003) return action.plus(new PlatformText('失败：系统调用过于频繁，请稍后重试', ' failed: too many system calls; try again shortly.'));
  if (code === 1010710004) return action.plus(new PlatformText('失败：当前无前台窗口，请先显示 ClashH 主窗口后重试', ' failed: no window is in the foreground. Show the ClashH main window and retry.'));
  if (code === 801) return action.plus(new PlatformText('失败：当前设备或系统不支持此能力', ' failed: this device or system does not support the feature.'));
  if (code === 16000050) return action.plus(new PlatformText('失败：系统内部错误，请稍后重试', ' failed: internal system error; try again later.'));
  const message = (error as BusinessError).message;
  return action.plus(new PlatformText('失败' + (code !== 0 ? '（' + code + '）' : '') + (message ? '：' + message : ''),
    ' failed' + (code !== 0 ? ' (' + code + ')' : '') + (message ? ': ' + message : '')));
}

class DesktopPlatformServiceImpl {
  private listeners: Set<(snapshot: DesktopPlatformSnapshot) => void> = new Set();
  private context: common.UIAbilityContext | null = null;
  private initialized: boolean = false;
  private disposed: boolean = false;
  private suspended: boolean = false;
  private sessionId: number = 0;
  private windowEpoch: number = 0;
  private initializeTask: Promise<void> | null = null;
  private initializeGeneration: number = 0;
  private revealHandler: (() => void) | null = null;
  private language: EffectiveLanguage = 'zh';
  private languageVersion: number = 0;
  private languageMirrorQueue: Promise<void> = Promise.resolve();
  private flagsLoaded: boolean = false;

  private statusBarState: DesktopPlatformState = 'unknown';
  private statusBarRegistered: boolean = false;
  private statusBarBusy: boolean = false;
  private statusBarMessage: PlatformText = NO_TEXT;
  private statusBarRequested: boolean = false;
  private statusBarTaskId: number = 0;
  private whiteIcon: image.PixelMap | null = null;
  private blackIcon: image.PixelMap | null = null;

  private hotkeyState: DesktopPlatformState = 'unknown';
  private hotkeyBusy: boolean = false;
  private hotkeyMessage: PlatformText = NO_TEXT;
  private hotkeyUsable: boolean = false;
  private hotkeyRequested: boolean = false;
  private hotkeyEpoch: number = 0;
  private hotkeyTaskId: number = 0;
  private lastHotkeyAction: string = '';
  private lastHotkeyAt: number = 0;
  private readonly hotkeyBindings: DesktopHotkeyBinding[] = [
    new DesktopHotkeyBinding('show', '', KeyCode.KEYCODE_H),
    new DesktopHotkeyBinding('overview', 'overview', KeyCode.KEYCODE_1),
    new DesktopHotkeyBinding('proxy', 'proxy', KeyCode.KEYCODE_2),
    new DesktopHotkeyBinding('config', 'config', KeyCode.KEYCODE_3),
    new DesktopHotkeyBinding('monitor', 'monitor', KeyCode.KEYCODE_4),
    new DesktopHotkeyBinding('traffic', 'traffic', KeyCode.KEYCODE_5),
    new DesktopHotkeyBinding('settings', 'settings', KeyCode.KEYCODE_6)
  ];

  private autoStartupState: DesktopPlatformState = 'unknown';
  private autoStartupBusy: boolean = false;
  private autoStartupTaskId: number = 0;
  private autoStartupSupported: boolean = false;
  private autoStartupEnabled: boolean = false;
  private autoStartupQueried: boolean = false;
  private autoStartupMessage: PlatformText = NO_TEXT;

  private is2in1Device(): boolean {
    try { return deviceInfo.deviceType === '2in1'; } catch (_) { return false; }
  }

  private apiAtLeast(level: number): boolean {
    try { return deviceInfo.sdkApiVersion >= level; } catch (_) { return false; }
  }

  private usesApi26(): boolean {
    try { return deviceInfo.sdkApiVersion >= 26 && deviceInfo.apiAvailable('26.0.0'); } catch (_) { return false; }
  }

  private activeHotkeyCount(): number {
    let count = 0;
    for (const binding of this.hotkeyBindings) { if (binding.active) count += 1; }
    return count;
  }

  private localized(text: PlatformText): string { return this.language === 'en' ? text.en : text.zh; }

  state(): DesktopPlatformSnapshot {
    return {
      is2in1: this.is2in1Device(),
      isApi14: this.apiAtLeast(14),
      isApi26: this.usesApi26(),
      statusBarRequested: this.statusBarRequested,
      statusBarState: this.statusBarState,
      statusBarRegistered: this.statusBarRegistered,
      statusBarBusy: this.statusBarBusy,
      statusBarMessage: this.localized(this.statusBarMessage),
      hotkeyRequested: this.hotkeyRequested,
      hotkeyState: this.hotkeyState,
      hotkeyBusy: this.hotkeyBusy,
      hotkeyActiveCount: this.activeHotkeyCount(),
      hotkeyMessage: this.localized(this.hotkeyMessage),
      lastHotkeyAction: this.lastHotkeyAction,
      lastHotkeyAt: this.lastHotkeyAt,
      autoStartupState: this.autoStartupState,
      autoStartupBusy: this.autoStartupBusy,
      autoStartupSupported: this.autoStartupSupported,
      autoStartupEnabled: this.autoStartupEnabled,
      autoStartupQueried: this.autoStartupQueried,
      autoStartupMessage: this.localized(this.autoStartupMessage)
    };
  }

  shortcutHints(): string[] { return DESKTOP_SHORTCUT_HINTS.slice(); }

  subscribe(listener: (snapshot: DesktopPlatformSnapshot) => void): void {
    this.listeners.add(listener);
    listener(this.state());
  }

  unsubscribe(listener: (snapshot: DesktopPlatformSnapshot) => void): void { this.listeners.delete(listener); }

  private emit(): void {
    const snapshot = this.state();
    this.listeners.forEach((listener: (value: DesktopPlatformSnapshot) => void) => { listener(snapshot); });
  }

  private sessionValid(session: number): boolean { return !this.disposed && session === this.sessionId; }

  private windowValid(session: number, epoch: number): boolean {
    return this.sessionValid(session) && epoch === this.windowEpoch && !this.suspended;
  }

  private resetForNewSession(): void {
    this.disposed = false;
    this.initialized = false;
    this.suspended = false;
    this.windowEpoch = 0;
    this.hotkeyEpoch = 0;
    this.hotkeyTaskId += 1;
    this.statusBarTaskId += 1;
    this.autoStartupTaskId += 1;
    this.initializeTask = null;
    this.initializeGeneration += 1;
    this.flagsLoaded = false;
    this.statusBarState = 'unknown';
    this.statusBarRegistered = false;
    this.statusBarBusy = false;
    this.statusBarMessage = NO_TEXT;
    this.statusBarRequested = false;
    this.hotkeyState = 'unknown';
    this.hotkeyBusy = false;
    this.hotkeyMessage = NO_TEXT;
    this.hotkeyUsable = false;
    this.hotkeyRequested = false;
    this.lastHotkeyAction = '';
    this.lastHotkeyAt = 0;
    for (const binding of this.hotkeyBindings) { binding.callback = null; binding.active = false; }
    this.autoStartupState = 'unknown';
    this.autoStartupBusy = false;
    this.autoStartupSupported = false;
    this.autoStartupEnabled = false;
    this.autoStartupQueried = false;
    this.autoStartupMessage = NO_TEXT;
  }

  /**
   * EntryAbility: loadContent 成功且隐私已接受后、以及每次窗口重建/恢复时调用 init(context)。
   * 同一存活窗口的并发调用共享任务；onMainWindowDestroyed 后即使旧任务尚未结束，也会开启新的窗口令牌并
   * 重新读取已保存偏好，旧任务不能再写状态、占 busy 锁或清掉新任务。
   */
  init(context: common.UIAbilityContext): Promise<void> {
    this.context = context;
    if (this.disposed) { this.sessionId += 1; this.resetForNewSession(); }
    if (this.suspended) return this.activateWindow(context);
    if (this.initialized) { return this.initializeTask !== null ? this.initializeTask : Promise.resolve(); }
    return this.activateWindow(context);
  }

  private activateWindow(context: common.UIAbilityContext): Promise<void> {
    if (this.disposed) return Promise.resolve();
    this.initialized = true;
    this.suspended = false;
    const session = this.sessionId;
    const epoch = ++this.windowEpoch;
    const generation = ++this.initializeGeneration;
    // 旧窗口的异步启用/清理任务全部失效；热键监听在销毁时已释放，若有残留则本窗口继续重试。
    this.hotkeyEpoch += 1;
    this.hotkeyTaskId += 1;
    this.hotkeyBusy = false;
    this.statusBarTaskId += 1;
    this.statusBarBusy = false;
    this.autoStartupTaskId += 1;
    this.autoStartupBusy = false;
    const task = this.activateWindowInternal(session, epoch, context, generation);
    this.initializeTask = task;
    return task;
  }

  private async activateWindowInternal(session: number, epoch: number, context: common.UIAbilityContext, generation: number): Promise<void> {
    try {
      const savedLanguage: string = await readSavedApplicationLanguage(context);
      if (!this.windowValid(session, epoch)) return;
      void this.syncAppLanguage(savedLanguage);
      const persisted: DesktopFlagsLoadResult = await loadDesktopPlatformFlags(context);
      if (!this.windowValid(session, epoch)) return;
      this.flagsLoaded = persisted.status !== 'unavailable';
      this.statusBarRequested = this.flagsLoaded ? persisted.flags.statusBarRequested : false;
      this.hotkeyRequested = this.flagsLoaded ? persisted.flags.hotkeyRequested : false;
      // 探测本身只读；即使偏好加载失败也显示真实设备能力，但不会自动注册或订阅。
      const supported: boolean = await this.probeStatusBar(session, epoch, context);
      if (!this.windowValid(session, epoch)) return;
      if (supported && this.statusBarRequested) {
        await this.registerStatusBarInternal(false);
      } else if (supported) {
        this.statusBarMessage = this.flagsLoaded ? new PlatformText('用户已关闭状态栏图标；可随时重新注册', 'The status bar icon was turned off by you; it can be added again at any time.') : new PlatformText('无法读取桌面偏好，已暂停自动注册；可手动重试', 'Desktop preferences could not be read, so automatic registration is paused. You can retry manually.');
        this.emit();
      }
      if (!this.windowValid(session, epoch)) return;
      await this.refreshAutoStartup();
      if (!this.windowValid(session, epoch)) return;
      if (this.hotkeyRequested) {
        await this.enableHotkeysInternal(false);
      } else if (!this.flagsLoaded) {
        this.hotkeyState = 'error';
        this.hotkeyUsable = false;
        this.hotkeyMessage = new PlatformText('无法读取桌面偏好，已暂停自动启用全局热键；可手动重试', 'Desktop preferences could not be read, so global shortcuts were not enabled automatically. You can retry manually.');
        this.emit();
      } else {
        this.setClosedHotkeyState(new PlatformText('已按保存的设置关闭全局快捷键', 'Global shortcuts are off, as saved in your settings.'));
      }
    } catch (error) {
      if (this.windowValid(session, epoch)) {
        this.statusBarMessage = describeError(new PlatformText('桌面平台能力初始化', 'Initializing desktop features'), error as Object);
        this.emit();
      }
    } finally {
      if (this.initializeGeneration === generation && session === this.sessionId) this.initializeTask = null;
    }
  }

  private setClosedHotkeyState(message: PlatformText): void {
    this.hotkeyUsable = false;
    if (!this.is2in1Device()) {
      this.hotkeyState = 'unavailable';
      this.hotkeyMessage = new PlatformText('全局热键增强仅适用于 2in1 设备', 'Global shortcuts are only available on 2-in-1 devices.');
    } else if (!this.apiAtLeast(14)) {
      this.hotkeyState = 'unavailable';
      this.hotkeyMessage = new PlatformText('全局热键订阅需要 API 14 或更高版本', 'Global shortcuts require API 14 or later.');
    } else {
      this.hotkeyState = 'disabled';
      this.hotkeyMessage = message;
    }
    this.emit();
  }

  private async probeStatusBar(session: number, epoch: number, context: common.UIAbilityContext): Promise<boolean> {
    if (!this.windowValid(session, epoch)) return false;
    if (!this.is2in1Device()) {
      this.statusBarState = 'unavailable';
      this.statusBarMessage = new PlatformText('状态栏扩展仅适用于 2in1 设备', 'The status bar extension is only available on 2-in-1 devices.');
      this.emit();
      return false;
    }
    if (!this.usesApi26()) {
      this.statusBarState = 'unavailable';
      this.statusBarMessage = new PlatformText('状态栏能力探测需要 API 26（HarmonyOS 7）', 'Status bar detection requires API 26 (HarmonyOS 7).');
      this.emit();
      return false;
    }
    this.statusBarState = 'checking';
    this.emit();
    try {
      let supported: boolean = false;
      if (canIUse('SystemCapability.PCService.StatusBarManager')) supported = await statusBarManager.isStatusBarCapabilitySupported(context);
      if (!this.windowValid(session, epoch)) return false;
      if (!supported) {
        this.statusBarState = 'unavailable';
        this.statusBarMessage = new PlatformText('系统报告当前设备不支持状态栏接入', 'The system reports that this device does not support status bar icons.');
        return false;
      }
      this.statusBarState = 'available';
      this.statusBarMessage = new PlatformText('系统状态栏能力可用', 'The system status bar is available.');
      return true;
    } catch (error) {
      if (!this.windowValid(session, epoch)) return false;
      this.statusBarState = 'error';
      this.statusBarMessage = describeError(new PlatformText('检测状态栏能力', 'Checking status bar support'), error as Object);
      return false;
    }
  }

  private async loadStatusBarIcons(context: common.UIAbilityContext): Promise<void> {
    if (this.whiteIcon === null) {
      let bytes: Uint8Array;
      try {
        bytes = context.resourceManager.getRawFileContentSync('clashh_statusbar_white.png');
      } catch (_) {
        throw new Error('STATUS_BAR_ICON_RESOURCE_UNAVAILABLE');
      }
      const source = image.createImageSource(bytes.buffer);
      let pixelMap: image.PixelMap;
      try {
        pixelMap = await source.createPixelMap();
      } finally {
        try { await source.release(); } catch (_) { }
      }
      if (this.disposed) { try { await pixelMap.release(); } catch (_) { }
        return;
      }
      this.whiteIcon = pixelMap;
    }
    if (this.blackIcon === null) {
      let bytes: Uint8Array;
      try {
        bytes = context.resourceManager.getRawFileContentSync('clashh_statusbar_black.png');
      } catch (_) {
        throw new Error('STATUS_BAR_ICON_RESOURCE_UNAVAILABLE');
      }
      const source = image.createImageSource(bytes.buffer);
      let pixelMap: image.PixelMap;
      try {
        pixelMap = await source.createPixelMap();
      } finally {
        try { await source.release(); } catch (_) { }
      }
      if (this.disposed) { try { await pixelMap.release(); } catch (_) { }
        return;
      }
      this.blackIcon = pixelMap;
    }
  }

  private buildStatusBarMenu(): Array<statusBarManager.StatusBarGroupMenu> {
    const menuItem: statusBarManager.StatusBarMenuItem = {
      title: this.language === 'en' ? 'Show ClashH' : '显示 ClashH',
      menuAction: { abilityName: 'EntryAbility', moduleName: 'entry' }
    };
    const group: statusBarManager.StatusBarGroupMenu = [menuItem];
    return [group];
  }

  private buildStatusBarItem(): statusBarManager.StatusBarItem {
    const white = this.whiteIcon;
    const black = this.blackIcon;
    if (white === null || black === null) throw new Error('STATUS_BAR_ICON_NOT_READY');
    return {
      icons: { white: white, black: black },
      quickOperation: { title: 'ClashH', height: 300, abilityName: 'ClashStatusBarAbility', moduleName: 'entry', loadingStatus: false },
      statusBarGroupMenu: this.buildStatusBarMenu(),
      hoverTips: 'ClashH · Ctrl+Shift+H'
    };
  }

  private persistWarning(): PlatformText { return new PlatformText('（启用偏好未保存，重启后可能恢复默认）', ' (Your choice to enable this was not saved and may reset after a restart.)'); }

  private async saveChoice(key: PlatformFlagKey, value: boolean): Promise<boolean> {
    const saved: boolean = await saveDesktopPlatformFlag(this.context, key, value);
    if (!saved) console.warn('[DesktopPlatformService] preference was not saved: ' + key);
    return saved;
  }

  /** 显式启用状态栏。只有系统确认注册（或本来已注册）才提交偏好；暂不支持/失败不改写已保存选择。 */
  async registerStatusBar(): Promise<void> {
    if (this.disposed) return;
    this.statusBarRequested = true;
    await this.registerStatusBarInternal(true);
  }

  private async registerStatusBarInternal(explicit: boolean): Promise<void> {
    const context = this.context;
    if (this.disposed || context === null) {
      if (this.disposed) return;
      this.statusBarState = 'error';
      this.statusBarMessage = new PlatformText('主窗口上下文不可用，无法注册状态栏', 'The main window is unavailable, so the status bar icon cannot be added.');
      this.emit();
      return;
    }
    if (this.statusBarBusy) return;
    const session = this.sessionId;
    const epoch = this.windowEpoch;
    const taskId = ++this.statusBarTaskId;
    const valid = (): boolean => this.windowValid(session, epoch) && taskId === this.statusBarTaskId;
    this.statusBarBusy = true;
    this.statusBarMessage = new PlatformText('正在注册状态栏图标…', 'Adding the status bar icon…');
    this.emit();
    try {
      if (this.statusBarState !== 'available') {
        const supported = await this.probeStatusBar(session, epoch, context);
        if (!supported || !valid()) return;
      }
      if (this.statusBarRegistered) {
        this.statusBarState = 'available';
        this.statusBarMessage = new PlatformText('状态栏图标已注册', 'The status bar icon is registered.');
        if (explicit) { const saved: boolean = await this.saveChoice(STATUS_BAR_REQUESTED_KEY, true); this.flagsLoaded = this.flagsLoaded || saved; if (!saved) this.statusBarMessage = this.statusBarMessage.plus(this.persistWarning()); }
        return;
      }
      await this.loadStatusBarIcons(context);
      if (!valid()) return;
      const item = this.buildStatusBarItem();
      if (canIUse('SystemCapability.PCService.StatusBarManager')) { statusBarManager.addToStatusBar(context, item); }
      else { throw new Error('STATUS_BAR_CAPABILITY_UNAVAILABLE'); }
      this.statusBarRegistered = true;
      this.statusBarState = 'available';
      this.statusBarMessage = new PlatformText('状态栏图标已注册：左键打开快捷面板，右键可显示 ClashH', 'The status bar icon is registered. Left-click opens the quick panel; right-click can show ClashH.');
      if (explicit) {
        const saved: boolean = await this.saveChoice(STATUS_BAR_REQUESTED_KEY, true);
        this.flagsLoaded = this.flagsLoaded || saved;
        if (!saved) this.statusBarMessage = this.statusBarMessage.plus(this.persistWarning());
      }
    } catch (error) {
      if (!valid()) return;
      this.statusBarRegistered = false;
      this.statusBarState = 'error';
      this.statusBarMessage = describeError(new PlatformText('注册状态栏图标', 'Adding the status bar icon'), error as Object);
    } finally {
      if (valid()) { this.statusBarBusy = false; this.emit(); }
    }
  }

  /** 用户主动移除。仅系统确认移除（或本来未注册）才保存关闭；失败保留真实状态与旧偏好。 */
  async removeStatusBar(): Promise<void> {
    if (this.disposed) return;
    await this.removeStatusBarInternal(true);
  }

  private async removeStatusBarInternal(explicit: boolean): Promise<boolean> {
    const context = this.context;
    if (this.disposed || context === null || this.statusBarBusy) return false;
    const session = this.sessionId;
    const epoch = this.windowEpoch;
    const taskId = ++this.statusBarTaskId;
    const ownWindow = (): boolean => this.sessionValid(session) && epoch === this.windowEpoch && taskId === this.statusBarTaskId;
    const valid = (): boolean => this.windowValid(session, epoch) && taskId === this.statusBarTaskId;
    this.statusBarBusy = true;
    this.emit();
    let removed = false;
    try {
      if (!this.statusBarRegistered) {
        if (explicit) this.statusBarRequested = false;
        removed = true;
        this.statusBarMessage = explicit ? new PlatformText('状态栏图标当前未注册，已保存关闭选择', 'The status bar icon is not registered; your choice to keep it off was saved.') : new PlatformText('主窗口已销毁，无需清理状态栏图标', 'The main window was closed; there was no status bar icon to remove.');
      } else {
        if (canIUse('SystemCapability.PCService.StatusBarManager')) { statusBarManager.removeFromStatusBar(context); }
        else { throw new Error('STATUS_BAR_CAPABILITY_UNAVAILABLE'); }
        if (!ownWindow()) return false;
        this.statusBarRegistered = false;
        if (explicit) this.statusBarRequested = false;
        removed = true;
        this.statusBarState = 'available';
        this.statusBarMessage = explicit ? new PlatformText('已从系统状态栏移除', 'Removed from the system status bar.') : new PlatformText('状态栏图标已清理', 'The status bar icon was removed.');
      }
      if (explicit) {
        const saved: boolean = await this.saveChoice(STATUS_BAR_REQUESTED_KEY, false);
        this.flagsLoaded = this.flagsLoaded || saved;
        if (!saved) this.statusBarMessage = this.statusBarMessage.plus(new PlatformText('（停用偏好未保存，重启后可能重新注册）', ' (Your choice to turn this off was not saved; the icon may return after a restart.)'));
      }
    } catch (error) {
      if (!ownWindow()) return false;
      this.statusBarState = 'error';
      this.statusBarMessage = describeError(new PlatformText('移除状态栏图标', 'Removing the status bar icon'), error as Object);
      removed = false;
    } finally {
      if (ownWindow()) { this.statusBarBusy = false; this.emit(); }
    }
    return removed;
  }

  /** 仅重新探测，不改变已保存选择，也不自动注册/启用。 */
  async refreshAll(): Promise<void> {
    const context = this.context;
    if (this.disposed || context === null) return;
    const session = this.sessionId;
    const epoch = this.windowEpoch;
    if (this.statusBarBusy || this.suspended) return;
    const supported = await this.probeStatusBar(session, epoch, context);
    if (!this.windowValid(session, epoch)) return;
    if (supported && !this.statusBarRegistered) {
      this.statusBarMessage = this.statusBarRequested ? new PlatformText('系统状态栏能力可用；图标当前未注册', 'The system status bar is available; the icon is not registered.') : new PlatformText('系统状态栏能力可用；图标已关闭，可随时重新注册', 'The system status bar is available; the icon is off and can be added again at any time.');
    }
    await this.refreshAutoStartup();
    if (this.windowValid(session, epoch)) this.emit();
  }

  private async updateMenuIfRegistered(): Promise<void> {
    const context = this.context;
    if (!this.statusBarRegistered || context === null || this.disposed) return;
    try {
      if (canIUse('SystemCapability.PCService.StatusBarManager')) {
        statusBarManager.updateStatusBarMenu(context, this.buildStatusBarMenu());
      }
    } catch (error) {
      console.warn('[DesktopPlatformService] status bar menu language update failed: ' + (error ? JSON.stringify(error) : 'unknown'));
    }
  }

  /**
   * DesktopShell 在语言保存后（setLanguage/resetAllPrefs，以及首次加载后）调用。传入 'zh'/'en'/'auto'；
   * 未传 systemLanguage 时读取 AppStorage 系统语言。更新桌面提示、共用文案、扩展菜单与镜像，绝不写手机语言。
   */
  syncAppLanguage(savedLanguage: string, systemLanguage?: string): Promise<void> {
    const stored: string | undefined = AppStorage.get<string>('ClashH.desktop.systemLanguage');
    const system: string = typeof systemLanguage === 'string' ? systemLanguage : (stored ? stored : 'zh');
    const effective: EffectiveLanguage = resolveEffectiveLanguage(savedLanguage, system);
    const version = ++this.languageVersion;
    const mirrorContext = this.context;
    const changed: boolean = this.language !== effective;
    this.language = effective;
    if (mirrorContext !== null) bindTextLanguage(mirrorContext, effective);
    if (changed) this.emit();
    void this.updateMenuIfRegistered();
    this.languageMirrorQueue = this.languageMirrorQueue.then(async (): Promise<void> => {
      if (version !== this.languageVersion) return;
      await writeLanguageMirror(mirrorContext, effective);
    }).catch((_error: Object): void => { console.warn('[DesktopPlatformService] language mirror queue failed'); });
    return this.languageMirrorQueue;
  }

  /** 注册 Ctrl+Shift+H 与 Ctrl+Shift+1..6；逐项处理冲突并保留成功项。 */
  async enableHotkeys(): Promise<void> {
    if (this.disposed) return;
    this.hotkeyRequested = true;
    await this.enableHotkeysInternal(true);
  }

  private async enableHotkeysInternal(explicit: boolean): Promise<void> {
    if (this.disposed || this.hotkeyBusy) return;
    const session = this.sessionId;
    const epoch = ++this.hotkeyEpoch;
    const taskId = ++this.hotkeyTaskId;
    const valid = (): boolean => this.sessionValid(session) && !this.suspended && epoch === this.hotkeyEpoch && taskId === this.hotkeyTaskId && this.hotkeyRequested;
    this.hotkeyBusy = true;
    this.hotkeyMessage = new PlatformText('正在启用全局热键…', 'Enabling global shortcuts…');
    this.emit();
    let unsupported = false;
    const failures: PlatformText[] = [];
    try {
      if (!this.is2in1Device()) { this.hotkeyState = 'unavailable'; this.hotkeyUsable = false; this.hotkeyMessage = new PlatformText('全局热键增强仅适用于 2in1 设备', 'Global shortcuts are only available on 2-in-1 devices.'); return; }
      if (!this.apiAtLeast(14)) { this.hotkeyState = 'unavailable'; this.hotkeyUsable = false; this.hotkeyMessage = new PlatformText('全局热键订阅需要 API 14 或更高版本', 'Global shortcuts require API 14 or later.'); return; }
      if (this.activeHotkeyCount() === this.hotkeyBindings.length) {
        this.hotkeyState = 'available'; this.hotkeyUsable = true; this.hotkeyMessage = new PlatformText('全部全局热键已启用', 'All global shortcuts are enabled.');
        if (explicit) {
          const saved: boolean = await this.saveChoice(HOTKEY_REQUESTED_KEY, true);
          this.flagsLoaded = this.flagsLoaded || saved;
          if (!saved) this.hotkeyMessage = this.hotkeyMessage.plus(this.persistWarning());
        }
        return;
      }
      let reserved: Array<inputConsumer.HotkeyOptions> = [];
      try { reserved = await inputConsumer.getAllSystemHotkeys(); }
      catch (error) { if (errorCodeOf(error as Object) === 801) { unsupported = true; this.hotkeyUsable = false; } }
      if (!valid()) return;
      for (const binding of this.hotkeyBindings) {
        if (!valid()) return;
        if (binding.active) continue;
        let systemReserved = false;
        for (const systemHotkey of reserved) { if (this.sameCombination(binding.options, systemHotkey)) { systemReserved = true; break; } }
        if (systemReserved) { failures.push(new PlatformText(this.shortcutText(binding) + ' 已被系统占用', this.shortcutText(binding) + ' is reserved by the system')); continue; }
        const callback = (_event: inputConsumer.HotkeyOptions): void => { if (binding.callback === callback) this.handleHotkey(binding); };
        try {
          inputConsumer.on('hotkeyChange', binding.options, callback);
          binding.callback = callback;
          binding.active = true;
          this.hotkeyUsable = true;
        } catch (error) {
          const code = errorCodeOf(error as Object);
          if (code === 801) { unsupported = true; this.hotkeyUsable = false; failures.push(new PlatformText(this.shortcutText(binding) + ' 当前系统不支持', this.shortcutText(binding) + ' is not supported by this system')); }
          else if (code === 4200002) { failures.push(new PlatformText(this.shortcutText(binding) + ' 已被系统占用', this.shortcutText(binding) + ' is reserved by the system')); }
          else if (code === 4200003) { failures.push(new PlatformText(this.shortcutText(binding) + ' 已被其他应用订阅', this.shortcutText(binding) + ' is already used by another app')); }
          else { failures.push(describeError(new PlatformText('订阅 ' + this.shortcutText(binding), 'Registering ' + this.shortcutText(binding)), error as Object)); }
        }
      }
      if (!valid()) return;
      const active = this.activeHotkeyCount();
      if (active > 0) {
        this.hotkeyState = 'available';
        this.hotkeyUsable = true;
        this.hotkeyMessage = active === this.hotkeyBindings.length ? new PlatformText('全部全局热键已启用', 'All global shortcuts are enabled.') : new PlatformText('已启用 ' + active + '/' + this.hotkeyBindings.length + ' 项；', active + '/' + this.hotkeyBindings.length + ' enabled; ').plus(PlatformText.join(failures));
        if (explicit) {
          const saved: boolean = await this.saveChoice(HOTKEY_REQUESTED_KEY, true);
          this.flagsLoaded = this.flagsLoaded || saved;
          if (!saved) this.hotkeyMessage = this.hotkeyMessage.plus(this.persistWarning());
        }
      } else if (unsupported) {
        this.hotkeyState = 'unavailable'; this.hotkeyUsable = false; this.hotkeyMessage = new PlatformText('当前设备不支持全局热键订阅', 'This device does not support global shortcuts.');
      } else {
        this.hotkeyState = 'error'; this.hotkeyUsable = false; this.hotkeyMessage = failures.length > 0 ? PlatformText.join(failures) : new PlatformText('未启用任何全局热键', 'No global shortcuts were enabled.');
      }
    } catch (error) {
      if (valid()) { this.hotkeyState = 'error'; this.hotkeyUsable = false; this.hotkeyMessage = describeError(new PlatformText('启用全局热键', 'Enabling global shortcuts'), error as Object); }
    } finally {
      if (this.sessionValid(session) && !this.suspended && epoch === this.hotkeyEpoch && taskId === this.hotkeyTaskId) { this.hotkeyBusy = false; this.emit(); }
    }
  }

  private shortcutText(binding: DesktopHotkeyBinding): string {
    const index = this.hotkeyBindings.indexOf(binding);
    return index >= 0 && index < DESKTOP_SHORTCUT_HINTS.length ? DESKTOP_SHORTCUT_HINTS[index] : binding.id;
  }

  private sameCombination(left: inputConsumer.HotkeyOptions, right: inputConsumer.HotkeyOptions): boolean {
    if (left.finalKey !== right.finalKey) return false;
    const a = left.preKeys.slice().sort((x: number, y: number) => x - y);
    const b = right.preKeys.slice().sort((x: number, y: number) => x - y);
    if (a.length !== b.length) return false;
    for (let i = 0; i < a.length; i += 1) { if (a[i] !== b[i]) return false; }
    return true;
  }

  private handleHotkey(binding: DesktopHotkeyBinding): void {
    // 有效性由订阅自身决定（注销后 callback 置空），不绑定某次启用操作的代次；复查会跳过已生效项，不能让它们失效。
    if (!this.sessionValid(this.sessionId) || this.suspended || !this.hotkeyRequested) return;
    this.lastHotkeyAction = binding.id;
    this.lastHotkeyAt = Date.now();
    if (binding.tab.length > 0) {
      const previous = AppStorage.get<number>('ClashH.desktop.hotkeyEpoch');
      AppStorage.setOrCreate<string>('ClashH.desktop.hotkeyTab', binding.tab);
      AppStorage.setOrCreate<number>('ClashH.desktop.hotkeyEpoch', typeof previous === 'number' ? previous + 1 : 1);
    } else if (this.revealHandler !== null) { try { this.revealHandler(); } catch (_) { } }
    this.emit();
  }

  setWindowRevealHandler(handler: (() => void) | null): void { this.revealHandler = handler; }

  private releaseAllHotkeys(): PlatformText[] {
    const failures: PlatformText[] = [];
    for (const binding of this.hotkeyBindings) {
      if (!binding.active) continue;
      try {
        if (binding.callback === null) throw new Error('HOTKEY_CALLBACK_MISSING');
        inputConsumer.off('hotkeyChange', binding.options, binding.callback);
        binding.active = false;
        binding.callback = null;
      } catch (error) { failures.push(describeError(new PlatformText('注销 ' + this.shortcutText(binding), 'Releasing ' + this.shortcutText(binding)), error as Object)); }
    }
    return failures;
  }

  /** 用户主动停用，并取消仍在等待预检结果的启用操作。全部注销成功才保存 false。 */
  async disableHotkeys(): Promise<void> {
    if (this.disposed) return;
    const session = this.sessionId;
    this.hotkeyEpoch += 1;
    const taskId = ++this.hotkeyTaskId;
    this.hotkeyBusy = true;
    const failures = this.releaseAllHotkeys();
    if (failures.length > 0) {
      this.hotkeyState = 'error';
      this.hotkeyUsable = this.activeHotkeyCount() > 0;
      this.hotkeyMessage = PlatformText.join(failures);
      if (session === this.sessionId) { this.hotkeyBusy = false; this.emit(); }
      return;
    }
    this.hotkeyRequested = false;
    this.hotkeyUsable = false;
    if (!this.is2in1Device() || !this.apiAtLeast(14) || this.hotkeyState === 'unavailable') {
      this.hotkeyState = 'unavailable';
      this.hotkeyMessage = new PlatformText('全局热键已停用', 'Global shortcuts are disabled.');
    } else {
      this.hotkeyState = 'disabled';
      this.hotkeyMessage = new PlatformText('全局热键已停用', 'Global shortcuts are disabled.');
      const saved: boolean = await this.saveChoice(HOTKEY_REQUESTED_KEY, false);
      this.flagsLoaded = this.flagsLoaded || saved;
      if (!saved) this.hotkeyMessage = this.hotkeyMessage.plus(new PlatformText('（停用偏好未保存，重启后可能恢复启用）', ' (Your choice to turn this off was not saved; shortcuts may return after a restart.)'));
    }
    if (this.sessionValid(session) && taskId === this.hotkeyTaskId) { this.hotkeyBusy = false; this.emit(); }
  }

  /** EntryAbility.onWindowStageDestroy 调用：释放热键并移除图标，但保留偏好供新窗口恢复。 */
  async onMainWindowDestroyed(): Promise<void> {
    if (this.disposed) return;
    const session = this.sessionId;
    const epoch = ++this.windowEpoch;
    this.suspended = true;
    this.hotkeyEpoch += 1;
    this.hotkeyTaskId += 1;
    this.hotkeyBusy = false;
    this.statusBarTaskId += 1;
    this.statusBarBusy = false;
    this.autoStartupTaskId += 1;
    this.autoStartupBusy = false;
    this.revealHandler = null;
    const failures = this.releaseAllHotkeys();
    if (failures.length > 0) {
      this.hotkeyUsable = this.activeHotkeyCount() > 0;
      this.hotkeyState = 'error';
      this.hotkeyMessage = PlatformText.join(failures);
    } else if (this.hotkeyState !== 'unavailable') {
      this.hotkeyUsable = false;
      this.hotkeyState = 'disabled';
      this.hotkeyMessage = new PlatformText('主窗口已销毁，全局热键已释放', 'The main window was closed and global shortcuts were released.');
    }
    this.emit();
    if (this.statusBarRegistered) {
      const removed: boolean = await this.removeStatusBarInternal(false);
      if (removed && !this.disposed && session === this.sessionId && epoch === this.windowEpoch && this.suspended) {
        this.statusBarMessage = new PlatformText('主窗口已销毁，状态栏图标已清理', 'The main window was closed and the status bar icon was removed.');
        this.emit();
      }
    }
  }

  /** 仅查询系统当前状态；官方 API 未提供程序化开启/关闭接口，不伪造写入能力。 */
  async refreshAutoStartup(): Promise<void> {
    if (this.disposed || this.autoStartupBusy) return;
    const session = this.sessionId;
    const epoch = this.windowEpoch;
    const valid = (): boolean => this.windowValid(session, epoch);
    if (!this.is2in1Device()) { this.autoStartupState = 'unavailable'; this.autoStartupMessage = new PlatformText('开机自启查询仅适用于 2in1 设备', 'Startup status is only available on 2-in-1 devices.'); this.emit(); return; }
    if (!this.usesApi26()) { this.autoStartupState = 'unavailable'; this.autoStartupMessage = new PlatformText('开机自启查询需要 API 26（HarmonyOS 7）', 'Startup status requires API 26 (HarmonyOS 7).'); this.emit(); return; }
    const taskId = ++this.autoStartupTaskId;
    this.autoStartupBusy = true;
    this.autoStartupMessage = new PlatformText('正在查询系统开机自启记录…', 'Checking the system startup record…');
    this.emit();
    try {
      const supported = autoStartupManager.isAutoStartupSupported();
      if (!valid() || taskId !== this.autoStartupTaskId) return;
      this.autoStartupSupported = supported;
      if (!supported) {
        this.autoStartupState = 'unavailable'; this.autoStartupEnabled = false; this.autoStartupQueried = false;
        this.autoStartupMessage = new PlatformText('系统报告当前设备不支持开机自启查询', 'The system reports that this device does not support startup status queries.');
        return;
      }
      const enabled = await autoStartupManager.getAutoStartupStatusForSelf();
      if (!valid() || taskId !== this.autoStartupTaskId) return;
      this.autoStartupEnabled = enabled; this.autoStartupQueried = true; this.autoStartupState = 'available';
      this.autoStartupMessage = enabled ? new PlatformText('系统记录：ClashH 已开启开机自启', 'System record: ClashH is set to start automatically.') : new PlatformText('系统记录：ClashH 未开启开机自启', 'System record: ClashH is not set to start automatically.');
    } catch (error) {
      if (!valid() || taskId !== this.autoStartupTaskId) return;
      this.autoStartupQueried = false; this.autoStartupState = 'error';
      this.autoStartupMessage = describeError(new PlatformText('查询开机自启状态', 'Checking startup status'), error as Object);
    } finally {
      if (valid() && taskId === this.autoStartupTaskId) { this.autoStartupBusy = false; this.emit(); }
    }
  }

  private releaseIcons(): void {
    const white = this.whiteIcon;
    const black = this.blackIcon;
    this.whiteIcon = null;
    this.blackIcon = null;
    if (white !== null) { try { white.release().catch((_error: BusinessError) => { }); } catch (_) { } }
    if (black !== null) { try { black.release().catch((_error: BusinessError) => { }); } catch (_) { } }
  }

  dispose(): void {
    if (this.disposed) return;
    this.disposed = true;
    this.sessionId += 1;
    this.windowEpoch += 1;
    this.hotkeyEpoch += 1;
    this.hotkeyTaskId += 1;
    this.statusBarTaskId += 1;
    this.autoStartupTaskId += 1;
    this.revealHandler = null;
    this.listeners.clear();
    this.releaseAllHotkeys();
    const context = this.context;
    if (context !== null && this.statusBarRegistered) {
      try { if (canIUse('SystemCapability.PCService.StatusBarManager')) statusBarManager.removeFromStatusBar(context); } catch (_) { }
    }
    this.statusBarRegistered = false;
    this.releaseIcons();
    this.context = null;
    this.initialized = false;
    this.suspended = false;
    this.initializeTask = null;
    this.flagsLoaded = false;
    this.statusBarBusy = false;
    this.hotkeyBusy = false;
    this.autoStartupBusy = false;
  }
}

export const desktopPlatformService: DesktopPlatformServiceImpl = new DesktopPlatformServiceImpl();
