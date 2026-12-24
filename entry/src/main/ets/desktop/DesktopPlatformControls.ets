// DesktopPlatformControls：电脑端增强的独立控制卡片。仅展示系统真实状态；失败不阻断代理与主界面。
import { common } from '@kit.AbilityKit';
import { DesktopPalette, L, formatTime, palette } from './DesktopKit';
import {
  DesktopPlatformSnapshot,
  DesktopPlatformState,
  DESKTOP_HOTKEY_COUNT,
  desktopPlatformService
} from './DesktopPlatformService';
import {
  canRegisterStatusBar, canRemoveStatusBar, canRefreshStatusBar,
  canEnableHotkeys, canDisableHotkeys, canQueryAutoStartup
} from './DesktopPlatformShared';

@Component
export struct DesktopPlatformControls {
  @Prop lang: string = 'zh';
  @Prop dark: boolean = false;
  @Prop compact: boolean = false;
  @Prop embeddedInSheet: boolean = false;
  // 由 SettingsPage 传入全局字号比例；默认 1.0，兼容未传参的旧挂载。
  @Prop fontScale: number = 1.0;
  @State private snapshot: DesktopPlatformSnapshot = desktopPlatformService.state();
  private context: common.UIAbilityContext | null = null;
  private platformListener: (snapshot: DesktopPlatformSnapshot) => void = (snapshot: DesktopPlatformSnapshot): void => {
    this.snapshot = snapshot;
  };

  aboutToAppear(): void {
    this.context = this.getUIContext().getHostContext() as common.UIAbilityContext;
    desktopPlatformService.subscribe(this.platformListener);
    this.snapshot = desktopPlatformService.state();
    void desktopPlatformService.init(this.context).catch((error: Error): void => {
      // 服务内部已把各能力错误转换为状态；这里只记录意外错误，不把异常抛到 UI。
      console.warn('[DesktopPlatformControls] init failed: ' + (error ? error.message : 'unknown'));
    });
  }

  aboutToDisappear(): void {
    desktopPlatformService.unsubscribe(this.platformListener);
  }

  private p(): DesktopPalette { return palette(this.dark); }
  /** 所有显式字号的唯一缩放入口：四舍五入到整数 fp，避免 125% 等比例产生半像素文字。 */
  private fs(base: number): number { return Math.round(base * this.fontScale); }
  /** 文本行高、固定框、内边距与间距使用同一缩放比例，但不经字号入口。 */
  private scaled(base: number): number { return Math.round(base * this.fontScale); }
  /** 按钮高度随字号增长，同时保留垂直内边距，不让文字被固定 36vp 截断。 */
  private buttonHeight(): number { return Math.max(this.scaled(36), this.fs(12) + this.scaled(18)); }
  private gap(): number { return this.scaled(this.compact ? 12 : 16); }
  private pad(): number { return this.scaled(this.compact ? 14 : 18); }

  // 纯函数同时用于按钮 enabled 与 opacity，并供纯 Node 回归测试直接加载。
  private mayRegister(): boolean { return canRegisterStatusBar(this.snapshot.is2in1, this.snapshot.isApi26, this.snapshot.statusBarBusy, this.snapshot.statusBarRegistered, this.snapshot.statusBarState); }
  private mayRemove(): boolean { return canRemoveStatusBar(this.snapshot.is2in1, this.snapshot.isApi26, this.snapshot.statusBarBusy, this.snapshot.statusBarRegistered); }
  private mayRefresh(): boolean { return canRefreshStatusBar(this.snapshot.is2in1, this.snapshot.isApi26, this.snapshot.statusBarBusy, this.snapshot.statusBarState); }
  private mayEnableHotkeys(): boolean { return canEnableHotkeys(this.snapshot.is2in1, this.snapshot.isApi14, this.snapshot.hotkeyBusy, this.snapshot.hotkeyState); }
  private mayDisableHotkeys(): boolean { return canDisableHotkeys(this.snapshot.is2in1, this.snapshot.isApi14, this.snapshot.hotkeyBusy, this.snapshot.hotkeyState, this.snapshot.hotkeyActiveCount, this.snapshot.hotkeyRequested); }
  private mayQueryAutoStartup(): boolean { return canQueryAutoStartup(this.snapshot.is2in1, this.snapshot.isApi26, this.snapshot.autoStartupBusy, this.snapshot.autoStartupState, this.snapshot.autoStartupSupported); }

  private stateLabel(state: DesktopPlatformState): string {
    if (state === 'checking') return L(this.lang, '检测中', 'Checking');
    if (state === 'disabled') return L(this.lang, '已停用', 'Disabled');
    if (state === 'available') return L(this.lang, '可用', 'Available');
    if (state === 'unavailable') return L(this.lang, '系统不支持', 'Unsupported');
    if (state === 'error') return L(this.lang, '需要处理', 'Needs attention');
    return L(this.lang, '尚未检测', 'Not checked');
  }

  private stateColor(state: DesktopPlatformState): string {
    if (state === 'available') return this.p().success;
    if (state === 'error') return this.p().danger;
    if (state === 'checking' || state === 'unavailable') return this.p().warning;
    return this.p().muted;
  }

  private stateBackground(state: DesktopPlatformState): string {
    if (state === 'available') return this.p().successSoft;
    if (state === 'error') return this.p().dangerSoft;
    if (state === 'checking' || state === 'unavailable') return this.p().warningSoft;
    return this.p().surfaceAlt;
  }

  private hotkeyActionName(action: string): string {
    if (action === 'show') return L(this.lang, '显示主窗口', 'Show main window');
    if (action === 'overview') return L(this.lang, '切换到概览', 'Open Overview');
    if (action === 'proxy') return L(this.lang, '切换到代理', 'Open Proxy');
    if (action === 'config') return L(this.lang, '切换到配置', 'Open Profiles');
    if (action === 'monitor') return L(this.lang, '切换到监控', 'Open Monitor');
    if (action === 'traffic') return L(this.lang, '切换到流量', 'Open Traffic');
    if (action === 'settings') return L(this.lang, '切换到设置', 'Open Settings');
    return action;
  }

  private hotkeyHintRows(): string[] {
    const labels: string[] = [
      L(this.lang, '显示主窗口', 'Show main window'),
      L(this.lang, '概览', 'Overview'),
      L(this.lang, '代理', 'Proxy'),
      L(this.lang, '配置', 'Profiles'),
      L(this.lang, '监控', 'Monitor'),
      L(this.lang, '流量', 'Traffic'),
      L(this.lang, '设置', 'Settings')
    ];
    const shortcuts = desktopPlatformService.shortcutHints();
    const rows: string[] = [];
    for (let i = 0; i < shortcuts.length && i < labels.length; i += 1) {
      rows.push(shortcuts[i] + '  ·  ' + labels[i]);
    }
    return rows;
  }

  private statusBarDetail(): string {
    if (this.snapshot.statusBarMessage.length > 0) return this.snapshot.statusBarMessage;
    return L(this.lang,
      '在系统状态栏展示 ClashH 图标。左键打开快捷面板，右键菜单可回到主窗口。',
      'Adds a ClashH icon to the system status bar. Left-click opens a quick panel; right-click can reveal the main window.');
  }

  private hotkeyDetail(): string {
    if (this.snapshot.hotkeyMessage.length > 0) return this.snapshot.hotkeyMessage;
    return L(this.lang,
      '全局快捷键在应用进程存活时生效，不会冷启动应用；被系统或其他应用占用时仅停用对应组合。',
      'Global shortcuts work while the app process is alive and do not cold-start it. A reserved combination is skipped without disabling the others.');
  }

  private autoStartupDetail(): string {
    if (this.snapshot.autoStartupMessage.length > 0) return this.snapshot.autoStartupMessage;
    return L(this.lang,
      '这里只读取系统记录，不会修改开机自启开关。',
      'This page only reads the system record; it never changes the auto-startup switch.');
  }

  // ArkUI @Builder 的值参数不会随 @State 自动刷新；能力状态、提示与事实行均直接内联，
  // 保证失败的注册/停用反馈与按钮、计数始终来自同一个最新快照。
  @Builder
  private statusCard() {
    Column({ space: this.scaled(12) }) {
      Row({ space: this.scaled(10) }) {
        Text('01').fontSize(this.fs(11)).fontWeight(FontWeight.Bold).fontColor(this.p().accent)
          .width(this.scaled(28)).height(this.scaled(28)).textAlign(TextAlign.Center).backgroundColor(this.p().accentSoft).borderRadius(this.scaled(8))
        Column({ space: this.scaled(2) }) {
          Text(L(this.lang, '系统状态栏', 'System status bar')).fontSize(this.fs(15)).fontWeight(FontWeight.Bold).fontColor(this.p().text)
          Text(L(this.lang, '2in1 电脑端 · 系统级快捷入口', '2in1 PC · System quick entry')).fontSize(this.fs(11)).fontColor(this.p().muted).lineHeight(this.fs(17))
        }.alignItems(HorizontalAlign.Start).layoutWeight(1)
        Text(this.stateLabel(this.snapshot.statusBarState)).fontSize(this.fs(11)).fontWeight(FontWeight.Medium).fontColor(this.stateColor(this.snapshot.statusBarState))
          .padding({ left: this.scaled(10), right: this.scaled(10), top: this.scaled(5), bottom: this.scaled(5) }).backgroundColor(this.stateBackground(this.snapshot.statusBarState)).borderRadius(this.scaled(14))
          .border({ width: 1, color: this.p().border })
      }.width('100%').alignItems(VerticalAlign.Center)
      Text(this.statusBarDetail()).fontSize(this.fs(12)).fontColor(this.snapshot.statusBarState === 'error' ? this.p().danger : this.p().secondary)
        .lineHeight(this.fs(18)).width('100%').padding({ left: this.scaled(11), right: this.scaled(11), top: this.scaled(9), bottom: this.scaled(9) })
        .backgroundColor(this.snapshot.statusBarState === 'error' ? this.p().dangerSoft : this.p().surfaceAlt).borderRadius(this.scaled(9))
      Row({ space: this.scaled(10) }) {
        Text(L(this.lang, '当前注册状态', 'Registration')).fontSize(this.fs(12)).fontColor(this.p().muted).layoutWeight(1)
        Text(this.snapshot.statusBarRegistered ? L(this.lang, '已注册到状态栏', 'Registered') : L(this.lang, '未注册', 'Not registered')).fontSize(this.fs(12)).fontWeight(FontWeight.Medium)
          .fontColor(this.snapshot.statusBarRegistered ? this.p().success : this.p().text)
      }.width('100%').padding({ top: this.scaled(8), bottom: this.scaled(8) }).alignItems(VerticalAlign.Center)
      if (!this.snapshot.is2in1) {
        Text(L(this.lang, '当前不是 2in1 设备，状态栏增强不会自动注册；主界面、代理功能不受影响。',
          'This is not a 2in1 device, so status bar enhancements will not be registered. The main UI and proxy remain unaffected.'))
          .fontSize(this.fs(12)).fontColor(this.p().secondary).lineHeight(this.fs(18)).width('100%')
      } else if (!this.snapshot.isApi26) {
        Text(L(this.lang, '状态栏能力探测依赖 API 26；请以系统升级后的能力检测结果为准。',
          'Status bar capability detection requires API 26. Availability depends on the system update and capability probe.'))
          .fontSize(this.fs(12)).fontColor(this.p().secondary).lineHeight(this.fs(18)).width('100%')
      }
      Flex({ wrap: FlexWrap.Wrap }) {
        Button(this.snapshot.statusBarRegistered ? L(this.lang, '已注册', 'Registered') :
          (this.snapshot.statusBarState === 'error' ? L(this.lang, '重试注册', 'Retry') : L(this.lang, '注册状态栏图标', 'Add to status bar')))
          .type(ButtonType.Normal).height(this.buttonHeight()).fontSize(this.fs(12)).fontWeight(FontWeight.Medium)
          .fontColor(this.dark ? '#0D1B2C' : '#FFFFFF').backgroundColor(this.p().accent).borderRadius(this.scaled(9))
          .padding({ left: this.scaled(14), right: this.scaled(14) }).margin({ right: this.scaled(8), bottom: this.scaled(6) }).stateEffect(true).focusable(true)
          .enabled(this.mayRegister())
          .opacity(this.mayRegister() ? 1 : 0.45)
          .onClick((): void => {
            void desktopPlatformService.registerStatusBar().catch((error: Error): void => {
              console.warn('[DesktopPlatformControls] register failed: ' + (error ? error.message : 'unknown'));
            });
          })
        Button(L(this.lang, '移除图标', 'Remove icon')).type(ButtonType.Normal).height(this.buttonHeight()).fontSize(this.fs(12)).fontWeight(FontWeight.Medium)
          .fontColor(this.p().text).backgroundColor(this.p().input).borderRadius(this.scaled(9)).padding({ left: this.scaled(14), right: this.scaled(14) })
          .margin({ right: this.scaled(8), bottom: this.scaled(6) }).border({ width: 1, color: this.p().border }).stateEffect(true).focusable(true)
          .enabled(this.mayRemove())
          .opacity(this.mayRemove() ? 1 : 0.45)
          .onClick((): void => {
            void desktopPlatformService.removeStatusBar().catch((error: Error): void => {
              console.warn('[DesktopPlatformControls] remove failed: ' + (error ? error.message : 'unknown'));
            });
          })
        Button(L(this.lang, '重新检测', 'Check again')).type(ButtonType.Normal).height(this.buttonHeight()).fontSize(this.fs(12)).fontWeight(FontWeight.Medium)
          .fontColor(this.p().secondary).backgroundColor(this.p().input).borderRadius(this.scaled(9)).padding({ left: this.scaled(14), right: this.scaled(14) })
          .margin({ right: this.scaled(8), bottom: this.scaled(6) }).border({ width: 1, color: this.p().border }).stateEffect(true).focusable(true)
          .enabled(this.mayRefresh())
          .opacity(this.mayRefresh() ? 1 : 0.45)
          .onClick((): void => {
            void desktopPlatformService.refreshAll().catch((error: Error): void => {
              console.warn('[DesktopPlatformControls] refresh failed: ' + (error ? error.message : 'unknown'));
            });
          })
      }.width('100%')
    }.width('100%').padding(this.pad()).backgroundColor(this.embeddedInSheet ? Color.Transparent : this.p().surface).borderRadius(this.scaled(14))
    .border({ width: this.embeddedInSheet ? 0 : 1, color: this.p().border }).alignItems(HorizontalAlign.Start)
  }

  @Builder
  private hotkeyCard() {
    Column({ space: this.scaled(12) }) {
      Row({ space: this.scaled(10) }) {
        Text('02').fontSize(this.fs(11)).fontWeight(FontWeight.Bold).fontColor(this.p().accent)
          .width(this.scaled(28)).height(this.scaled(28)).textAlign(TextAlign.Center).backgroundColor(this.p().accentSoft).borderRadius(this.scaled(8))
        Column({ space: this.scaled(2) }) {
          Text(L(this.lang, '全局快捷键', 'Global shortcuts')).fontSize(this.fs(15)).fontWeight(FontWeight.Bold).fontColor(this.p().text)
          Text(L(this.lang, '窗口唤起与页面切换 · 逐项订阅与降级', 'Window reveal and navigation · Per-combination fallback')).fontSize(this.fs(11)).fontColor(this.p().muted).lineHeight(this.fs(17))
        }.alignItems(HorizontalAlign.Start).layoutWeight(1)
        Text(this.stateLabel(this.snapshot.hotkeyState)).fontSize(this.fs(11)).fontWeight(FontWeight.Medium).fontColor(this.stateColor(this.snapshot.hotkeyState))
          .padding({ left: this.scaled(10), right: this.scaled(10), top: this.scaled(5), bottom: this.scaled(5) }).backgroundColor(this.stateBackground(this.snapshot.hotkeyState)).borderRadius(this.scaled(14))
          .border({ width: 1, color: this.p().border })
      }.width('100%').alignItems(VerticalAlign.Center)
      Text(this.hotkeyDetail()).fontSize(this.fs(12)).fontColor(this.snapshot.hotkeyState === 'error' ? this.p().danger : this.p().secondary)
        .lineHeight(this.fs(18)).width('100%').padding({ left: this.scaled(11), right: this.scaled(11), top: this.scaled(9), bottom: this.scaled(9) })
        .backgroundColor(this.snapshot.hotkeyState === 'error' ? this.p().dangerSoft : this.p().surfaceAlt).borderRadius(this.scaled(9))
      Row({ space: this.scaled(18) }) {
        Column({ space: this.scaled(2) }) {
          Text(L(this.lang, '已启用快捷键', 'Enabled shortcuts')).fontSize(this.fs(11)).fontColor(this.p().muted)
          Text(this.snapshot.hotkeyActiveCount + ' / ' + DESKTOP_HOTKEY_COUNT).fontSize(this.fs(20)).fontWeight(FontWeight.Bold)
            .fontColor(this.snapshot.hotkeyState === 'available' && this.snapshot.hotkeyActiveCount > 0 ? this.p().success : this.p().secondary)
        }.alignItems(HorizontalAlign.Start)
        Divider().vertical(true).height(this.scaled(36)).strokeWidth(1).color(this.p().border)
        Column({ space: this.scaled(2) }) {
          Text(L(this.lang, '本次会话最近触发', 'Last triggered this session')).fontSize(this.fs(11)).fontColor(this.p().muted)
          Text(this.snapshot.lastHotkeyAt > 0 ? this.hotkeyActionName(this.snapshot.lastHotkeyAction) + ' · ' + formatTime(this.snapshot.lastHotkeyAt, true) : L(this.lang, '尚未触发', 'Not triggered yet'))
            .fontSize(this.fs(12)).fontWeight(FontWeight.Medium).fontColor(this.p().text)
        }.alignItems(HorizontalAlign.Start).layoutWeight(1)
      }.width('100%').alignItems(VerticalAlign.Center)
      Flex({ wrap: FlexWrap.Wrap }) {
        ForEach(this.hotkeyHintRows(), (hint: string): void => {
          Text(hint).fontSize(this.fs(12)).fontColor(this.p().secondary).padding({ left: this.scaled(10), right: this.scaled(10), top: this.scaled(6), bottom: this.scaled(6) })
            .backgroundColor(this.p().input).borderRadius(this.scaled(8)).border({ width: 1, color: this.p().border })
            .margin({ right: this.scaled(8), bottom: this.scaled(8) })
        }, (hint: string): string => hint)
      }.width('100%')
      Flex({ wrap: FlexWrap.Wrap }) {
        Button(this.snapshot.hotkeyActiveCount === DESKTOP_HOTKEY_COUNT ? L(this.lang, '复查快捷键', 'Recheck shortcuts') :
          (this.snapshot.hotkeyActiveCount > 0 ? L(this.lang, '重试未启用项', 'Retry remaining') : L(this.lang, '启用快捷键', 'Enable shortcuts')))
          .type(ButtonType.Normal).height(this.buttonHeight()).fontSize(this.fs(12)).fontWeight(FontWeight.Medium)
          .fontColor(this.dark ? '#0D1B2C' : '#FFFFFF').backgroundColor(this.p().accent).borderRadius(this.scaled(9))
          .padding({ left: this.scaled(14), right: this.scaled(14) }).margin({ right: this.scaled(8), bottom: this.scaled(6) }).stateEffect(true).focusable(true)
          .enabled(this.mayEnableHotkeys())
          .opacity(this.mayEnableHotkeys() ? 1 : 0.45)
          .onClick((): void => {
            void desktopPlatformService.enableHotkeys().catch((error: Error): void => {
              console.warn('[DesktopPlatformControls] enable hotkeys failed: ' + (error ? error.message : 'unknown'));
            });
          })
        Button(L(this.lang, '停用全部快捷键', 'Disable all shortcuts')).type(ButtonType.Normal).height(this.buttonHeight()).fontSize(this.fs(12)).fontWeight(FontWeight.Medium)
          .fontColor(this.p().text).backgroundColor(this.p().input).borderRadius(this.scaled(9)).padding({ left: this.scaled(14), right: this.scaled(14) })
          .margin({ right: this.scaled(8), bottom: this.scaled(6) }).border({ width: 1, color: this.p().border }).stateEffect(true).focusable(true)
          .enabled(this.mayDisableHotkeys())
          .opacity(this.mayDisableHotkeys() ? 1 : 0.45)
          .onClick((): void => {
            void desktopPlatformService.disableHotkeys().catch((error: Error): void => {
              console.warn('[DesktopPlatformControls] disable hotkeys failed: ' + (error ? error.message : 'unknown'));
            });
          })
      }.width('100%')
    }.width('100%').padding(this.pad()).backgroundColor(this.embeddedInSheet ? Color.Transparent : this.p().surface).borderRadius(this.scaled(14))
    .border({ width: this.embeddedInSheet ? 0 : 1, color: this.p().border }).alignItems(HorizontalAlign.Start)
  }

  @Builder
  private autoStartupCard() {
    Column({ space: this.scaled(12) }) {
      Row({ space: this.scaled(10) }) {
        Text('03').fontSize(this.fs(11)).fontWeight(FontWeight.Bold).fontColor(this.p().accent)
          .width(this.scaled(28)).height(this.scaled(28)).textAlign(TextAlign.Center).backgroundColor(this.p().accentSoft).borderRadius(this.scaled(8))
        Column({ space: this.scaled(2) }) {
          Text(L(this.lang, '开机自启', 'Launch at startup')).fontSize(this.fs(15)).fontWeight(FontWeight.Bold).fontColor(this.p().text)
          Text(L(this.lang, 'API 26 · 仅查询系统记录', 'API 26 · Read-only system status')).fontSize(this.fs(11)).fontColor(this.p().muted).lineHeight(this.fs(17))
        }.alignItems(HorizontalAlign.Start).layoutWeight(1)
        Text(this.stateLabel(this.snapshot.autoStartupState)).fontSize(this.fs(11)).fontWeight(FontWeight.Medium).fontColor(this.stateColor(this.snapshot.autoStartupState))
          .padding({ left: this.scaled(10), right: this.scaled(10), top: this.scaled(5), bottom: this.scaled(5) }).backgroundColor(this.stateBackground(this.snapshot.autoStartupState)).borderRadius(this.scaled(14))
          .border({ width: 1, color: this.p().border })
      }.width('100%').alignItems(VerticalAlign.Center)
      Text(this.autoStartupDetail()).fontSize(this.fs(12)).fontColor(this.snapshot.autoStartupState === 'error' ? this.p().danger : this.p().secondary)
        .lineHeight(this.fs(18)).width('100%').padding({ left: this.scaled(11), right: this.scaled(11), top: this.scaled(9), bottom: this.scaled(9) })
        .backgroundColor(this.snapshot.autoStartupState === 'error' ? this.p().dangerSoft : this.p().surfaceAlt).borderRadius(this.scaled(9))
      Row({ space: this.scaled(10) }) {
        Text(L(this.lang, '系统记录的开机自启状态', 'Recorded auto-startup state')).fontSize(this.fs(12)).fontColor(this.p().muted).layoutWeight(1)
        Text(!this.snapshot.autoStartupSupported ? L(this.lang, '系统不支持', 'Unsupported') :
          (!this.snapshot.autoStartupQueried ? L(this.lang, '等待查询', 'Not queried') :
            (this.snapshot.autoStartupEnabled ? L(this.lang, '已开启', 'Enabled') : L(this.lang, '未开启', 'Disabled')))).fontSize(this.fs(12)).fontWeight(FontWeight.Medium)
          .fontColor(this.snapshot.autoStartupQueried && this.snapshot.autoStartupEnabled ? this.p().success : this.p().text)
      }.width('100%').padding({ top: this.scaled(8), bottom: this.scaled(8) }).alignItems(VerticalAlign.Center)
      Text(L(this.lang,
        'ClashH 不提供在此页面打开自启的开关。如需启用，请前往系统设置中 ClashH 的应用启动／开机自启选项手动允许（入口名称以设备为准），然后返回此处重新查询。',
        'ClashH cannot toggle auto-startup on this page. To enable it, allow ClashH in system settings under app startup or launch-at-login options (wording varies by device), then come back and query again.'))
        .fontSize(this.fs(12)).fontColor(this.p().secondary).lineHeight(this.fs(19)).width('100%')
      Flex({ wrap: FlexWrap.Wrap }) {
        Button(L(this.lang, '查询系统记录', 'Query system status')).type(ButtonType.Normal).height(this.buttonHeight()).fontSize(this.fs(12)).fontWeight(FontWeight.Medium)
          .fontColor(this.p().text).backgroundColor(this.p().input).borderRadius(this.scaled(9)).padding({ left: this.scaled(14), right: this.scaled(14) })
          .margin({ right: this.scaled(8), bottom: this.scaled(6) }).border({ width: 1, color: this.p().border }).stateEffect(true).focusable(true)
          .enabled(this.mayQueryAutoStartup())
          .opacity(this.mayQueryAutoStartup() ? 1 : 0.45)
          .onClick((): void => {
            void desktopPlatformService.refreshAutoStartup().catch((error: Error): void => {
              console.warn('[DesktopPlatformControls] auto startup query failed: ' + (error ? error.message : 'unknown'));
            });
          })
      }.width('100%')
    }.width('100%').padding(this.pad()).backgroundColor(this.embeddedInSheet ? Color.Transparent : this.p().surface).borderRadius(this.scaled(14))
    .border({ width: this.embeddedInSheet ? 0 : 1, color: this.p().border }).alignItems(HorizontalAlign.Start)
  }

  build() {
    Column({ space: this.gap() }) {
      Column({ space: this.scaled(5) }) {
        Row({ space: this.scaled(10) }) {
          if (!this.embeddedInSheet) {
          Text(L(this.lang, '电脑端增强', 'Desktop enhancements')).fontSize(this.fs(20)).fontWeight(FontWeight.Bold).fontColor(this.p().text).layoutWeight(1)
          } else {
            Blank()
          }
          Text('2in1').fontSize(this.fs(11)).fontWeight(FontWeight.Medium).fontColor(this.snapshot.is2in1 ? this.p().accent : this.p().muted)
            .padding({ left: this.scaled(9), right: this.scaled(9), top: this.scaled(4), bottom: this.scaled(4) }).borderRadius(this.scaled(12))
            .backgroundColor(this.snapshot.is2in1 ? this.p().accentSoft : this.p().surfaceAlt)
          Text('API 26').fontSize(this.fs(11)).fontWeight(FontWeight.Medium).fontColor(this.snapshot.isApi26 ? this.p().accent : this.p().muted)
            .padding({ left: this.scaled(9), right: this.scaled(9), top: this.scaled(4), bottom: this.scaled(4) }).borderRadius(this.scaled(12))
            .backgroundColor(this.snapshot.isApi26 ? this.p().accentSoft : this.p().surfaceAlt)
        }.width('100%').alignItems(VerticalAlign.Center)
        Text(L(this.lang,
          '状态栏、全局快捷键与开机自启查询属于独立的 PC 增强能力。系统未授权、能力不可用或注册冲突时，仅对应能力降级，不会断开代理。',
          'The status bar, global shortcuts and auto-startup query are independent PC enhancements. Missing permission, unavailable capability or a registration conflict disables only that enhancement and never disconnects the proxy.'))
          .fontSize(this.fs(12)).fontColor(this.p().secondary).lineHeight(this.fs(19)).width('100%')
      }.width('100%').alignItems(HorizontalAlign.Start)
      this.statusCard()
      this.hotkeyCard()
      this.autoStartupCard()
      Text(L(this.lang,
        '提示：以上结果来自系统能力探测与接口返回值，实际效果以 2in1 设备上的系统策略为准。',
        'Results reflect system capability probes and API return values; actual behavior is subject to the system policy on a 2in1 device.'))
        .fontSize(this.fs(11)).fontColor(this.p().muted).lineHeight(this.fs(17)).width('100%')
    }.width('100%').alignItems(HorizontalAlign.Start)
  }
}
