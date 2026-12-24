import { bundleManager, common } from '@kit.AbilityKit';
import { window } from '@kit.ArkUI';
import { desktopCore, DesktopCoreSnapshot } from '../desktop/DesktopCoreService';
import { DesktopPrefsData, DEFAULT_DESKTOP_PREFS, loadDesktopPrefs, saveDesktopPrefs, resetDesktopPrefs, palette, DesktopPalette, L } from '../desktop/DesktopKit';
import { DesktopCatPet } from '../desktop/DesktopCatPet';
import { OverviewPage } from '../desktop/OverviewPage';
import { ProxyPage } from '../desktop/ProxyPage';
import { ConfigPage } from '../desktop/ConfigPage';
import { MonitorPage } from '../desktop/MonitorPage';
import { TrafficPage } from '../desktop/TrafficPage';
import { SettingsPage } from '../desktop/SettingsPage';
import { desktopPlatformService } from '../desktop/DesktopPlatformService';

PersistentStorage.persistProp('ClashH.autoCheckExitIp', false);

interface NavItem {
  key: string;
  index: string;
  zh: string;
  en: string;
  hintZh: string;
  hintEn: string;
}

const NAV_ITEMS: NavItem[] = [
  { key: 'overview', index: '01', zh: '概览', en: 'Overview', hintZh: '连接状态与实时概览', hintEn: 'Connection and live overview' },
  { key: 'proxy', index: '02', zh: '代理', en: 'Proxy', hintZh: '代理组、节点与延迟', hintEn: 'Groups, nodes and latency' },
  { key: 'config', index: '03', zh: '配置', en: 'Profiles', hintZh: '订阅、文件与规则', hintEn: 'Subscriptions, files and rules' },
  { key: 'monitor', index: '04', zh: '监控', en: 'Monitor', hintZh: '连接、日志与诊断', hintEn: 'Connections, logs and diagnostics' },
  { key: 'traffic', index: '05', zh: '流量', en: 'Traffic', hintZh: '本机接管流量账本', hintEn: 'Local ClashH traffic ledger' },
  { key: 'settings', index: '06', zh: '设置', en: 'Settings', hintZh: '网络、外观与备份', hintEn: 'Network, appearance and backup' }
];

@Entry
@Component
struct DesktopShell {
  @State prefs: DesktopPrefsData = DEFAULT_DESKTOP_PREFS;
  @State loaded: boolean = false;
  @State activeTab: string = 'overview';
  @State monitorStartTab: string = 'connections';
  @State winWidth: number = 1280;
  @State winHeight: number = 820;
  @State snap: DesktopCoreSnapshot = desktopCore.state();
  @State appVersion: string = '';
  @StorageProp('ClashH.desktop.systemDark') systemDark: boolean = false;
  @StorageProp('ClashH.desktop.systemLanguage') @Watch('onSystemLanguageChanged') systemLanguage: string = 'zh';
  // PC 全局快捷键由 DesktopPlatformService 处理；这里只响应已通过系统校验的导航事件。
  @StorageLink('ClashH.desktop.hotkeyEpoch') @Watch('onHotkeyEpoch') hotkeyEpoch: number = 0;
  @StorageLink('ClashH.desktop.hotkeyTab') hotkeyTab: string = 'overview';
  private abilityContext: common.UIAbilityContext | null = null;
  // 所有桌面偏好写入（含恢复默认）都经过同一串行队列；旧快照晚落盘不会覆盖新选择或全量重置结果。
  private prefsSaveQueue: Promise<void> = Promise.resolve();
  private appWindow: window.Window | null = null;
  private sizeListener: (size: window.Size) => void = (size: window.Size): void => {
    if (size.width > 0) this.winWidth = this.getUIContext().px2vp(size.width);
    if (size.height > 0) this.winHeight = this.getUIContext().px2vp(size.height);
  };
  private coreListener: (state: DesktopCoreSnapshot) => void = (state: DesktopCoreSnapshot): void => { this.snap = state; };

  aboutToAppear(): void {
    // 使用组件所在窗口的宿主 UIAbility 上下文；遗留 getContext 在此入口下取不到可写的 filesDir。
    this.abilityContext = this.getUIContext().getHostContext() as common.UIAbilityContext;
    try {
      const info = bundleManager.getBundleInfoForSelfSync(bundleManager.BundleFlag.GET_BUNDLE_INFO_DEFAULT);
      this.appVersion = info.versionName.length > 0 ? 'v' + info.versionName : '';
    } catch (_) {}
    desktopCore.subscribe(this.coreListener);
    void this.loadPrefs();
    void this.attachWindow();
  }

  aboutToDisappear(): void {
    desktopCore.unsubscribe(this.coreListener);
    if (this.appWindow !== null) {
      try { this.appWindow.off('windowSizeChange', this.sizeListener); } catch (_) {}
    }
  }

  private async loadPrefs(): Promise<void> {
    if (this.abilityContext === null) return;
    this.prefs = await loadDesktopPrefs(this.abilityContext);
    this.loaded = true;
    // 状态栏菜单与扩展读取的桌面语言镜像始终跟随已生效的全局语言选择。
    await desktopPlatformService.syncAppLanguage(this.prefs.language, this.systemLanguage);
  }

  private onSystemLanguageChanged(): void {
    if (this.loaded) void desktopPlatformService.syncAppLanguage(this.prefs.language, this.systemLanguage);
  }

  private async attachWindow(): Promise<void> {
    if (this.abilityContext === null) return;
    try {
      const win = await window.getLastWindow(this.abilityContext);
      this.appWindow = win;
      const rect = win.getWindowProperties().windowRect;
      if (rect.width > 0) this.winWidth = this.getUIContext().px2vp(rect.width);
      if (rect.height > 0) this.winHeight = this.getUIContext().px2vp(rect.height);
      win.on('windowSizeChange', this.sizeListener);
    } catch (_) {}
  }

  private p(): DesktopPalette { return palette(this.darkMode()); }

  private darkMode(): boolean {
    if (this.prefs.theme === 'dark') return true;
    if (this.prefs.theme === 'light') return false;
    return this.systemDark;
  }

  private lang(): string {
    if (this.prefs.language === 'zh' || this.prefs.language === 'en') return this.prefs.language;
    return this.systemLanguage === 'en' ? 'en' : 'zh';
  }

  private compact(): boolean { return this.winWidth > 0 && this.winWidth < 1180; }

  private narrowNav(): boolean { return this.winWidth > 0 && this.winWidth < 760; }

  private sidebarWidth(): number { return this.narrowNav() ? 68 : this.compact() ? 172 : 196; }

  private copyPrefs(theme: string, language: string, fontSize: number): DesktopPrefsData {
    return {
      theme: theme, language: language, fontSize: fontSize, density: this.prefs.density,
      logAuto: this.prefs.logAuto, logInterval: this.prefs.logInterval, logLevel: this.prefs.logLevel,
      logMask: this.prefs.logMask, petEnabled: this.prefs.petEnabled
    };
  }

  private snapshotPrefs(data: DesktopPrefsData): DesktopPrefsData {
    return { theme: data.theme, language: data.language, fontSize: data.fontSize, density: data.density,
      logAuto: data.logAuto, logInterval: data.logInterval, logLevel: data.logLevel, logMask: data.logMask,
      petEnabled: data.petEnabled };
  }

  private persist(next: DesktopPrefsData): void {
    this.prefs = this.snapshotPrefs(next);
    const context: common.UIAbilityContext | null = this.abilityContext;
    if (context === null) return;
    const snapshot: DesktopPrefsData = this.snapshotPrefs(next);
    const task: Promise<void> = this.prefsSaveQueue.then((): Promise<void> => saveDesktopPrefs(context, snapshot));
    this.prefsSaveQueue = task.catch((error: Error): void => { console.warn('[DesktopPrefs] save failed: ' + error.message); });
  }

  private resetAllPrefs(): Promise<void> {
    const context: common.UIAbilityContext | null = this.abilityContext;
    if (context === null) return Promise.reject(new Error('DESKTOP_NOT_ATTACHED'));
    const task: Promise<void> = this.prefsSaveQueue.then(async (): Promise<void> => {
      const defaults: DesktopPrefsData = await resetDesktopPrefs(context);
      this.prefs = this.snapshotPrefs(defaults);
      await desktopPlatformService.syncAppLanguage(defaults.language, this.systemLanguage);
    });
    this.prefsSaveQueue = task.catch((error: Error): void => { console.warn('[DesktopPrefs] reset failed: ' + error.message); });
    return task;
  }

  private setLogPrefs(auto: boolean, interval: number, level: string, mask: boolean): void {
    const next = this.snapshotPrefs(this.prefs);
    next.logAuto = auto;
    next.logInterval = interval;
    next.logLevel = level;
    next.logMask = mask;
    this.persist(next);
  }

  private setPetEnabled(value: boolean): void {
    const next = this.snapshotPrefs(this.prefs);
    next.petEnabled = value;
    this.persist(next);
  }

  private navIcon(key: string): Resource {
    if (key === "overview") return $r("sys.symbol.house_fill");
    if (key === "proxy") return $r("sys.symbol.connection");
    if (key === "config") return $r("sys.symbol.doc_text_fill");
    if (key === "monitor") return $r("sys.symbol.paperplane_fill");
    if (key === "traffic") return $r("sys.symbol.connection");
    return $r("sys.symbol.gearshape_fill");
  }

  private setTheme(value: string): void {
    this.persist(this.copyPrefs(value, this.prefs.language, this.prefs.fontSize));
  }

  private setLanguage(value: string): void {
    this.persist(this.copyPrefs(this.prefs.theme, value, this.prefs.fontSize));
    void desktopPlatformService.syncAppLanguage(value, this.systemLanguage);
  }

  private setFont(value: number): void {
    this.persist(this.copyPrefs(this.prefs.theme, this.prefs.language, value));
  }

  private fs(base: number): number { return Math.round(base * this.prefs.fontSize); }

  private statusText(): string {
    if (this.snap.phase === 'unconfigured') return L(this.lang(), '未配置', 'No profile');
    if (this.snap.phase === 'connected') return this.snap.kind === 'tun' ? L(this.lang(), '已连接 · TUN', 'Connected · TUN') : L(this.lang(), '已连接 · 本地代理', 'Connected · Local');
    if (this.snap.phase === 'connecting') return L(this.lang(), '正在连接…', 'Connecting…');
    if (this.snap.phase === 'disconnecting') return L(this.lang(), '正在断开…', 'Disconnecting…');
    if (this.snap.phase === 'error') return L(this.lang(), '连接异常', 'Connection issue');
    return L(this.lang(), '未连接', 'Disconnected');
  }

  private statusColor(): string {
    if (this.snap.phase === 'connected') return this.p().success;
    if (this.snap.phase === 'error') return this.p().danger;
    if (this.snap.phase === 'connecting' || this.snap.phase === 'disconnecting') return this.p().warning;
    return this.p().muted;
  }

  private go(tab: string): void {
    if (tab === 'website-tests') {
      this.monitorStartTab = 'tests';
      this.activeTab = 'monitor';
    } else {
      if (tab === 'monitor' && this.activeTab !== 'monitor') this.monitorStartTab = 'connections';
      this.activeTab = tab;
    }
  }

  private onHotkeyEpoch(): void {
    const target: string = this.hotkeyTab;
    for (const item of NAV_ITEMS) {
      if (item.key === target) {
        this.go(target);
        return;
      }
    }
  }

  @Builder
  private navButton(item: NavItem) {
    Button() {
      Row({ space: 10 }) {
        if (item.key === 'traffic') {
          Row({ space: 2 }) {
            ForEach([11, 18, 13, 15], (h: number) => {
              Row().width(2).height(h).borderRadius(1).backgroundColor(this.activeTab === item.key ? this.p().accent : this.p().secondary)
            }, (h: number) => h.toString())
          }.height(20).width(19).alignItems(VerticalAlign.Bottom).justifyContent(FlexAlign.Center)
        } else if (item.key === 'monitor') {
          Image(this.activeTab === item.key ? $r('app.media.desktop_monitor_active') :
            (this.darkMode() ? $r('app.media.desktop_monitor_dark') : $r('app.media.desktop_monitor_light')))
            .width(this.fs(19)).height(this.fs(19))
        } else {
          SymbolGlyph(this.navIcon(item.key)).fontSize(this.fs(19))
            .fontColor([this.activeTab === item.key ? this.p().accent : this.p().secondary])
        }
        if (!this.narrowNav()) {
          Text(L(this.lang(), item.zh, item.en)).fontSize(this.fs(15))
            .fontWeight(this.activeTab === item.key ? FontWeight.Bold : FontWeight.Medium)
            .fontColor(this.activeTab === item.key ? this.p().accent : this.p().secondary)
            .layoutWeight(1).maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
        }
      }.width('100%').justifyContent(this.narrowNav() ? FlexAlign.Center : FlexAlign.Start)
    }.type(ButtonType.Normal).height(46).width('100%')
    .padding({ left: this.narrowNav() ? 0 : 12, right: this.narrowNav() ? 0 : 8 })
    .borderRadius(10).backgroundColor(this.activeTab === item.key ? this.p().navSelected : Color.Transparent)
    .accessibilityText(L(this.lang(), item.zh, item.en)).stateEffect(true).focusable(true)
    .onClick(() => { this.go(item.key); })
  }

  @Builder
  private sidebar() {
    Column() {
      Row({ space: 3 }) {
        Image($r('app.media.clashh_logo')).width(this.narrowNav() ? 48 : 56).height(this.narrowNav() ? 48 : 56)
          .objectFit(ImageFit.Contain)
        if (!this.narrowNav()) {
          Column({ space: 1 }) {
            Text('ClashH').fontSize(this.fs(19)).fontWeight(FontWeight.Bold).fontColor(this.p().text)
            Text(this.appVersion || L(this.lang(), '版本未知', 'Unknown version')).fontSize(this.fs(11)).fontColor(this.p().muted)
          }.alignItems(HorizontalAlign.Start)
        }
      }.width('100%').padding({ left: this.narrowNav() ? 0 : 3, top: 18, bottom: 16 })
        .justifyContent(this.narrowNav() ? FlexAlign.Center : FlexAlign.Start)
      Column({ space: 4 }) {
        ForEach(NAV_ITEMS, (item: NavItem) => { this.navButton(item); }, (item: NavItem) => item.key)
      }.width('100%').padding({ left: this.narrowNav() ? 7 : 12, right: this.narrowNav() ? 7 : 12 })
      Blank()
      if (this.prefs.petEnabled && this.winHeight >= 540) {
        DesktopCatPet({ lang: this.lang(), dark: this.darkMode(), fontScale: this.prefs.fontSize,
          connected: this.snap.phase === 'connected', narrow: this.narrowNav() })
      }
    }.width(this.sidebarWidth()).height('100%').backgroundColor(this.p().sidebar)
      .border({ width: { right: 1 }, color: this.p().border }).clip(true)
  }

  build() {
    Row() {
      this.sidebar()
      Column() {
      Column() {
        if (!this.loaded) {
          Column({ space: 12 }) {
            LoadingProgress().width(32).height(32).color(this.p().accent)
            Text(L(this.lang(), '正在加载桌面工作区…', 'Loading desktop workspace…')).fontSize(14).fontColor(this.p().secondary)
          }.width('100%').height('100%').justifyContent(FlexAlign.Center)
        } else if (this.activeTab === 'overview') {
          OverviewPage({ lang: this.lang(), dark: this.darkMode(), fontScale: this.prefs.fontSize, compact: this.winWidth < 850, active: true, onNavigate: (tab: string): void => { this.go(tab); } })
        } else if (this.activeTab === 'proxy' && this.abilityContext !== null) {
          ProxyPage({ lang: this.lang(), dark: this.darkMode(), fontScale: this.prefs.fontSize, compact: this.winWidth < 1000, active: true, onNavigate: (tab: string): void => { this.go(tab); } })
        } else if (this.activeTab === 'config' && this.abilityContext !== null) {
          ConfigPage({ lang: this.lang(), dark: this.darkMode(), fontScale: this.prefs.fontSize, compact: this.compact(), active: true })
        } else if (this.activeTab === 'monitor' && this.abilityContext !== null) {
          MonitorPage({ lang: this.lang(), dark: this.darkMode(), fontScale: this.prefs.fontSize, compact: this.compact(), active: true,
            wide: this.winWidth >= 1460, initialTab: this.monitorStartTab, initialLogAuto: this.prefs.logAuto, initialLogInterval: this.prefs.logInterval, initialLogLevel: this.prefs.logLevel, initialLogMask: this.prefs.logMask,
            onLogPrefsChanged: (auto: boolean, interval: number, level: string, mask: boolean): void => { this.setLogPrefs(auto, interval, level, mask); } })
        } else if (this.activeTab === 'traffic' && this.abilityContext !== null) {
          TrafficPage({ lang: this.lang(), dark: this.darkMode(), fontScale: this.prefs.fontSize, compact: this.compact(), active: true })
        } else if (this.activeTab === 'settings' && this.abilityContext !== null) {
          SettingsPage({ lang: this.lang(), dark: this.darkMode(), fontScale: this.prefs.fontSize, compact: this.winWidth < 900, active: true, theme: this.prefs.theme, language: this.prefs.language, petEnabled: this.prefs.petEnabled, onPetChange: (v: boolean): void => { this.setPetEnabled(v); }, onThemeChange: (v: string): void => { this.setTheme(v); }, onLanguageChange: (v: string): void => { this.setLanguage(v); }, onFontChange: (v: number): void => { this.setFont(v); }, onResetPrefs: (): Promise<void> => this.resetAllPrefs() })
        }
      }.width('100%').constraintSize({ maxWidth: 1240 }).height('100%').backgroundColor(this.p().bg)
      }.layoutWeight(1).height('100%').alignItems(HorizontalAlign.Center).backgroundColor(this.p().bg)
    }.width('100%').height('100%').backgroundColor(this.p().bg)
  }
}
