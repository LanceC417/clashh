import { AppearanceChoice } from '../components/AppearanceChoice';
import { showClashToast, showClashDialog, clashDialogMaterial, clashDialogWidth } from '../common/ClashPopup';
// SettingsPage：设置页，使用原生 Navigation 栈式标题栏。

import { immersiveRootTitle, ROOT_TITLE_HEIGHT } from '../common/ImmersiveDestinationTitle';
import { deviceInfo } from '@kit.BasicServicesKit';
import { ConfigurationConstant } from '@kit.AbilityKit';
import { preferences } from '@kit.ArkData';
import { common } from '@kit.AbilityKit';
import { i18n } from '@kit.LocalizationKit';
import { promptAction, window, uiMaterial } from '@kit.ArkUI';
import { ClashClient, ClashClientState, I18n, RpcMethod } from 'proxy_core';

type SettingAction = 'language' | 'theme' | 'dns' | 'port' | 'domestic' | 'about';

interface SettingsEditorArgs {
  title: string;
  description: string;
  placeholder: string;
  value: string;
  numeric: boolean;
  width: Dimension;
  onChange: (value: string) => void;
  onCancel: () => void;
  onSave: () => void;
}

/** 保留系统对话框外壳，内容允许在软键盘压缩可用区域时滚动。 */
@Builder
function SettingsEditorDialog(args: SettingsEditorArgs) {
  Scroll() {
    Column({ space: 16 }) {
      Column({ space: 8 }) {
        Text(args.title)
          .width('100%').textAlign(TextAlign.Center)
          .fontSize(20).fontWeight(FontWeight.Bold)
          .fontColor($r('sys.color.font_primary'))
        Text(args.description)
          .width('100%').textAlign(TextAlign.Center)
          .fontSize(14).fontColor($r('sys.color.font_secondary'))
      }.width('100%')

      TextInput({ placeholder: args.placeholder, text: args.value })
        .width('100%')
        .type(args.numeric ? InputType.Number : InputType.Normal)
        .maxLength(args.numeric ? 5 : 1024)
        .enterKeyType(EnterKeyType.Done)
        .height(48).fontSize(args.numeric ? 18 : 15).padding(12).borderRadius(12)
        .fontColor($r('sys.color.font_primary'))
        .placeholderColor($r('sys.color.font_secondary'))
        .backgroundColor($r('app.color.dialog_input_fill'))
        .onChange((value: string) => args.onChange(value))
        .onSubmit(() => args.onSave())

      Divider().width('100%').color($r('sys.color.font_tertiary')).opacity(0.22)
      Row({ space: 12 }) {
        Button($r('app.string.common_cancel'), { buttonStyle: ButtonStyleMode.TEXTUAL }).layoutWeight(1).height(48)
          .fontColor($r('sys.color.font_primary'))
          .onClick(() => args.onCancel())
        Divider().vertical(true).height(20).color($r('sys.color.font_tertiary')).opacity(0.35)
          .hitTestBehavior(HitTestMode.None)
        Button($r('app.string.common_save'), { buttonStyle: ButtonStyleMode.TEXTUAL }).layoutWeight(1).height(48)
          .fontColor($r('app.color.brand'))
          .onClick(() => args.onSave())
      }.width('100%')
    }.width('100%').padding({ top: 22, bottom: 20, left: 20, right: 20 })
  }
    .width(args.width)
    .constraintSize({ maxWidth: 480 })
    .scrollBar(BarState.Auto)
}

const SETTINGS_MODAL_TINT: Resource = $r('app.color.settings_modal_glass_tint');
const STORE_NAME = 'clashh_settings';
const KEY_LANGUAGE = 'language';
const KEY_THEME = 'theme';
const KEY_DNS = 'dns';
const KEY_PORT = 'mixedPort';
const KEY_DOMESTIC_DIRECT = 'domesticDirect';
const KEY_MODE = 'mode';
const SETTINGS_COPY_KEYS: string[] = [
  'settings_page_title',
  'settings_group_general',
  'settings_group_appearance',
  'settings_group_advanced',
  'settings_group_about',
  'settings_item_language',
  'settings_item_theme',
  'ip_auto',
  'ip_auto_hint',
  'settings_item_dns',
  'settings_item_port',
  'settings_item_domestic',
  'about_title',
  'settings_language_zh',
  'settings_follow_system',
  'settings_theme_light',
  'settings_theme_dark',
  'settings_default',
  'settings_off',
  'settings_domestic_current_invalid',
  'settings_domestic_rule_valid',
  'experience_settings_hint',
  'settings_pick_language',
  'settings_pick_theme',
  'settings_dns_title',
  'settings_port_title',
  'settings_dns_desc',
  'settings_port_desc',
  'settings_dns_placeholder',
  'settings_dns_save_failed',
  'settings_dns_reset',
  'settings_dns_saved',
  'settings_port_invalid',
  'settings_port_save_failed',
  'settings_domestic_enabled',
  'settings_domestic_disabled',
  'settings_domestic_inactive',
  'settings_domestic_rule_only'
];

@Component
export struct SettingsPage {
  private destinationTitle: NavigationTitleOptions = immersiveRootTitle();
  onOpenAbout: () => void = () => {};
  @State language: string = 'auto';
  @State private pageCopy: Record<string, string> = {};
  @StorageLink('ClashH.localeEpoch') @Watch('onPageLocaleChanged') private localeEpoch: number = 0;
  @State theme: string = 'auto';
  @State customDns: string = '';
  @State mixedPort: string = '7890';
  @State domesticDirect: boolean = true;
  @State runtimeMode: string = '';
  @State dnsInput: string = '';
  @State portInput: string = '';

  @StorageLink('ClashH.autoCheckExitIp') autoCheckExitIp: boolean = false;
  private store: preferences.Preferences | null = null;
  private savingEditor: boolean = false;
  private client: ClashClient = ClashClient.getInstance();
  private activeEditor: 'dns' | 'port' | undefined = undefined;
  private editorDialogId: number = -1;
  private editorGeneration: number = 0;
  private closeEditorWhenReady: boolean = false;
  private togglingDomestic: boolean = false;

  async aboutToAppear(): Promise<void> {
    await this.loadSettings();
  }

  aboutToDisappear(): void {
    this.closeEditor();
    ++this.editorGeneration;
    this.activeEditor = undefined;
    this.editorDialogId = -1;
    this.closeEditorWhenReady = false;
  }

  async loadSettings(): Promise<void> {
    try {
      const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
      this.store = await preferences.getPreferences(ctx, { name: STORE_NAME });
      this.language = String(await this.store.get(KEY_LANGUAGE, 'auto'));
      this.theme = String(await this.store.get(KEY_THEME, 'auto'));
      this.customDns = String(await this.store.get(KEY_DNS, ''));
      this.mixedPort = String(await this.store.get(KEY_PORT, '7890'));
      this.domesticDirect = Boolean(await this.store.get(KEY_DOMESTIC_DIRECT, true));
      this.runtimeMode = String(await this.store.get(KEY_MODE, '')).trim().toLowerCase();
      this.applyTheme(this.theme);
      this.refreshPageCopy();
    } catch (e) {
      console.error('[Settings] 加载失败:', (e as Error).message);
    }
  }

  /** 当前导航页可能仍持有旧的资源配置。仅为这一个页读取指定语言的原生资源，
   * 不修改全局资源管理器或系统跟随设置，也不用跳转页面来刷新。 */
  private refreshPageCopy(): void {
    try {
      const context = this.getUIContext().getHostContext() as common.UIAbilityContext;
      const manager = context.resourceManager;
      const locale: string = this.language === 'auto' ? i18n.System.getSystemLanguage() : this.language;
      const configuration = manager.getOverrideConfiguration();
      configuration.locale = locale;
      const scoped = manager.getOverrideResourceManager(configuration);
      const copy: Record<string, string> = {};
      for (const key of SETTINGS_COPY_KEYS) {
        copy[key] = scoped.getStringByNameSync(key);
      }
      this.pageCopy = copy;
    } catch (error) {
      console.warn('[Settings] 当前页语言资源更新失败: ' + (error as Error).message);
      this.pageCopy = {};
    }
  }

  private onPageLocaleChanged(): void {
    this.refreshPageCopy();
  }

  private pageText(key: string): string {
    return this.pageCopy[key] ?? I18n.t(key);
  }

  async saveKey(key: string, value: string | number | boolean): Promise<boolean> {
    if (!this.store) return false;
    try {
      await this.store.put(key, value);
      await this.store.flush();
      return true;
    } catch (e) {
      console.error('[Settings] 保存失败:', (e as Error).message);
      return false;
    }
  }

  applyTheme(theme: string): void {
    try {
      const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
      let mode: ConfigurationConstant.ColorMode;
      if (theme === 'dark') mode = ConfigurationConstant.ColorMode.COLOR_MODE_DARK;
      else if (theme === 'light') mode = ConfigurationConstant.ColorMode.COLOR_MODE_LIGHT;
      else mode = ConfigurationConstant.ColorMode.COLOR_MODE_NOT_SET;
      ctx.setColorMode(mode);
    } catch (e) {
      console.warn('[Settings] setColorMode 失败:', (e as Error).message);
    }
  }

  onItemClick(action: SettingAction): void {
    switch (action) {
      case 'dns': this.openDnsEditor(); break;
      case 'port': this.openPortEditor(); break;
      case 'domestic': this.toggleDomesticDirect(); break;
      case 'about': this.onOpenAbout(); break;
    }
  }

  private async chooseLanguage(index: number): Promise<void> {
    try {
      const choices: string[] = ['auto', 'zh-CN', 'en-US'];
      if (index < 0 || index >= choices.length) return;
      const nextLanguage: string = choices[index];
      const previousLanguage: string = this.language;
      if (!await this.saveKey(KEY_LANGUAGE, nextLanguage)) return;
      try {
        i18n.System.setAppPreferredLanguage(nextLanguage === 'auto' ? 'default' : nextLanguage);
        // default 持久化偏好仅保证冷启动生效；运行中的应用另用原生全局配置切换。
        const context = this.getUIContext().getHostContext() as common.UIAbilityContext;
        const effective = nextLanguage === 'auto' ? i18n.System.getSystemLanguage() : nextLanguage;
        context.getApplicationContext().setLanguage(effective);
        AppStorage.setOrCreate<string>('ClashH.runtimeFollowLocale', nextLanguage === 'auto' ? effective : '');
        this.language = nextLanguage;
        // 不等待框架异步配置更新；当前页用实际目标语言读取本地资源。
        this.refreshPageCopy();
      } catch (error) {
        await this.saveKey(KEY_LANGUAGE, previousLanguage);
        try {
          i18n.System.setAppPreferredLanguage(previousLanguage === 'auto' ? 'default' : previousLanguage);
        } catch (_) {}
        throw error as Error;
      }
    } catch (error) {
      console.warn('[Settings] 切换语言失败: ' + (error as Error).message);
    }
  }

  private async chooseTheme(index: number): Promise<void> {
    try {
      const choices: string[] = ['auto', 'light', 'dark'];
      if (index < 0 || index >= choices.length) return;
      const nextTheme: string = choices[index];
      if (!await this.saveKey(KEY_THEME, nextTheme)) return;
      this.theme = nextTheme;
      this.applyTheme(this.theme);
      this.toast(I18n.t('settings_theme_switched', this.themeLabel(this.theme)));
    } catch (error) {
      console.warn('[Settings] 切换主题失败: ' + (error as Error).message);
    }
  }

  private selectMaterial(): SystemUiMaterial | undefined {
    try {
      if (deviceInfo.sdkApiVersion >= 26 && deviceInfo.apiAvailable('26.0.0') && uiMaterial.isImmersiveMaterialSupported()) {
        return new uiMaterial.ImmersiveMaterial({
          style: uiMaterial.ImmersiveStyle.THICK
        });
      }
    } catch (_) {}
    return undefined;
  }

  @Builder
  private AppearanceRow(theme: boolean) {
    AppearanceChoice({
      label: this.pageText(theme ? 'settings_item_theme' : 'settings_item_language'),
      choices: theme ? [
        this.pageText('settings_follow_system'), this.pageText('settings_theme_light'), this.pageText('settings_theme_dark')
      ] : [this.pageText('settings_follow_system'), '简体中文', 'English'],
      selectedIndex: theme ? ['auto', 'light', 'dark'].indexOf(this.theme) :
        ['auto', 'zh-CN', 'en-US'].indexOf(this.language),
      menuMaterial: this.selectMaterial(),
      onSelect: (index: number) => { if (theme) this.chooseTheme(index); else this.chooseLanguage(index); }
    })
  }

  private async editorWidth(): Promise<Dimension> {
    const ui = this.getUIContext();
    try {
      const context = ui.getHostContext();
      if (context) {
        const host = await window.getLastWindow(context);
        const widthPx = host.getWindowProperties().windowRect.width;
        if (widthPx > 0) {
          return Math.min(480, Math.round(ui.px2vp(widthPx) * 0.88));
        }
      }
    } catch (_) {
      // 当前窗口还没有可读的大小时，交给原生对话框按窗口比例计算。
    }
    return clashDialogWidth(ui);
  }

  @Builder
  editorBody(args: SettingsEditorArgs) {
    SettingsEditorDialog(args)
  }

  private async openEditor(kind: 'dns' | 'port'): Promise<void> {
    if (this.activeEditor !== undefined || this.savingEditor) return;
    const isDns: boolean = kind === 'dns';
    const label: string = isDns ? this.pageText('settings_dns_title') : this.pageText('settings_port_title');
    this.activeEditor = kind;
    this.closeEditorWhenReady = false;
    const generation: number = ++this.editorGeneration;
    try {
      const width: Dimension = await this.editorWidth();
      const args: SettingsEditorArgs = {
        title: label,
        description: isDns ? this.pageText('settings_dns_desc') : this.pageText('settings_port_desc'),
        placeholder: isDns ? this.pageText('settings_dns_placeholder') : '7890',
        value: isDns ? this.dnsInput : this.portInput,
        numeric: !isDns,
        width: typeof width === 'number' ? width : '100%',
        onChange: (value: string) => {
          if (isDns) this.dnsInput = value;
          else this.portInput = value;
        },
        onCancel: () => this.closeEditor(),
        onSave: () => {
          if (isDns) this.saveDns();
          else this.savePort();
        }
      };
      // options.builder 原生宿主支持 systemMaterial；ComponentContent 重载不会绘制材质底和边缘。
      const options: promptAction.CustomDialogOptions = {
        builder: () => { this.editorBody(args); },
        alignment: DialogAlignment.Center,
        width: width,
        cornerRadius: 32,
        maskColor: '#66000000',
        isModal: true,
        autoCancel: false,
        showInSubWindow: false,
        keyboardAvoidMode: KeyboardAvoidMode.DEFAULT,
        onDidDisappear: () => this.finishEditor(generation)
      };
      const material = clashDialogMaterial(SETTINGS_MODAL_TINT);
      if (material !== undefined) {
        options.systemMaterial = material;
      } else {
        options.backgroundColor = $r('sys.color.comp_background_primary');
        options.backgroundBlurStyle = BlurStyle.NONE;
      }
      const id: number = await this.getUIContext().getPromptAction().openCustomDialog(options);
      if (generation === this.editorGeneration && this.activeEditor === kind) {
        this.editorDialogId = id;
        if (this.closeEditorWhenReady) this.closeEditor();
      } else {
        try { this.getUIContext().getPromptAction().closeCustomDialog(id); } catch (_) {}
      }
    } catch (error) {
      this.finishEditor(generation);
      console.error('[Settings] 打开' + label + '失败: ' + (error as Error).message);
      this.toast(I18n.t('settings_open_failed', label));
    }
  }

  openDnsEditor(): void {
    if (this.activeEditor !== undefined || this.savingEditor) return;
    this.dnsInput = this.customDns;
    this.openEditor('dns');
  }

  async saveDns(): Promise<void> {
    if (this.savingEditor || this.activeEditor !== 'dns') return;
    const value = this.dnsInput.trim();
    const previousDns = this.customDns;
    this.savingEditor = true;
    try {
      if (!(await this.saveKey(KEY_DNS, value))) {
        this.toast(this.pageText('settings_dns_save_failed'));
        return;
      }
      this.customDns = value;
      this.closeEditor();
      if (!(await this.applyCoreSettings())) {
        this.customDns = previousDns;
        await this.saveKey(KEY_DNS, previousDns);
        return;
      }
      this.toast(this.customDns === '' ? this.pageText('settings_dns_reset') : this.pageText('settings_dns_saved'));
    } finally {
      this.savingEditor = false;
    }
  }

  openPortEditor(): void {
    if (this.activeEditor !== undefined || this.savingEditor) return;
    this.portInput = this.mixedPort;
    this.openEditor('port');
  }

  async savePort(): Promise<void> {
    if (this.savingEditor || this.activeEditor !== 'port') return;
    const value = this.portInput.trim();
    const port = Number(value);
    if (!/^[0-9]{4,5}$/.test(value) || port < 1024 || port > 65535) {
      this.toast(this.pageText('settings_port_invalid'));
      return;
    }
    const previousPort = this.mixedPort;
    this.savingEditor = true;
    try {
      if (!(await this.saveKey(KEY_PORT, port))) {
        this.toast(this.pageText('settings_port_save_failed'));
        return;
      }
      this.mixedPort = String(port);
      this.closeEditor();
      if (!(await this.applyCoreSettings())) {
        this.mixedPort = previousPort;
        await this.saveKey(KEY_PORT, Number(previousPort));
        return;
      }
      this.toast(I18n.t('settings_port_saved', this.mixedPort));
    } finally {
      this.savingEditor = false;
    }
  }

  private closeEditor(): void {
    if (this.activeEditor === undefined) return;
    if (this.editorDialogId < 0) {
      this.closeEditorWhenReady = true;
      return;
    }
    const generation = this.editorGeneration;
    try {
      this.getUIContext().getPromptAction().closeCustomDialog(this.editorDialogId);
    } catch (error) {
      console.warn('[Settings] 关闭编辑弹窗失败: ' + (error as Error).message);
      this.finishEditor(generation);
    }
  }

  private finishEditor(generation: number): void {
    if (generation !== this.editorGeneration) return;
    this.activeEditor = undefined;
    this.editorDialogId = -1;
    this.closeEditorWhenReady = false;
  }

  /** 规则模式下开启/关闭国内直连；连接中通过 SetOptionState 重载配置。 */
  async toggleDomesticDirect(): Promise<void> {
    if (this.togglingDomestic) return;
    this.togglingDomestic = true;
    const previousValue = this.domesticDirect;
    const nextValue = !this.domesticDirect;
    try {
      if (!(await this.saveKey(KEY_DOMESTIC_DIRECT, nextValue))) {
        this.toast(I18n.t('settings_apply_failed', this.pageText('settings_domestic_title')));
        return;
      }
      this.domesticDirect = nextValue;
      const label = this.domesticDirect ? this.pageText('settings_domestic_enabled') : this.pageText('settings_domestic_disabled');
      const inactiveMode = this.runtimeMode === 'global' || this.runtimeMode === 'direct';
      const modeHint = inactiveMode ? this.pageText('settings_domestic_inactive') : this.pageText('settings_domestic_rule_only');
      if (this.client.getState() !== ClashClientState.Connected) {
        this.toast(I18n.t('settings_domestic_connect_later', label, modeHint));
        return;
      }
      try {
        await this.client.request(RpcMethod.SetOptionState,
          [JSON.stringify({ domesticDirect: this.domesticDirect })], 30000);
        this.toast(label + modeHint);
      } catch (error) {
        this.domesticDirect = previousValue;
        await this.saveKey(KEY_DOMESTIC_DIRECT, previousValue);
        this.toast(I18n.t('settings_apply_failed', (error as Error).message));
      }
    } finally {
      this.togglingDomestic = false;
    }
  }

  private async applyCoreSettings(): Promise<boolean> {
    if (this.client.getState() !== ClashClientState.Connected) {
      return true;
    }
    try {
      await this.client.request(RpcMethod.SetOptionState, [JSON.stringify({
        mixedPort: Number(this.mixedPort),
        dns: this.customDns
      })], 30000);
      return true;
    } catch (error) {
      this.toast(I18n.t('settings_apply_core_failed', (error as Error).message));
      return false;
    }
  }

  private toast(message: string): void {
    try {
      showClashToast(this.getUIContext(), message);
    } catch (error) {
      console.warn('[Settings] 显示提示失败: ' + (error as Error).message);
    }
  }

  themeLabel(theme: string): string {
    if (theme === 'light') return this.pageText('settings_theme_light');
    if (theme === 'dark') return this.pageText('settings_theme_dark');
    return this.pageText('settings_follow_system');
  }

  // 当前设置值读取有效语言的资源快照及真实偏好。
  private settingValue(action: SettingAction): string {
    switch (action) {
      case 'language':
        if (this.language === 'zh-CN') return this.pageText('settings_language_zh');
        if (this.language === 'en-US') return 'English';
        return this.pageText('settings_follow_system');
      case 'theme':
        if (this.theme === 'light') return this.pageText('settings_theme_light');
        if (this.theme === 'dark') return this.pageText('settings_theme_dark');
        return this.pageText('settings_follow_system');
      case 'dns':
        return this.customDns === '' ? this.pageText('settings_default') : this.customDns;
      case 'port':
        return this.mixedPort;
      case 'domestic':
        if (!this.domesticDirect) return this.pageText('settings_off');
        return this.runtimeMode === 'global' || this.runtimeMode === 'direct' ?
          this.pageText('settings_domestic_current_invalid') : this.pageText('settings_domestic_rule_valid');
      case 'about':
        return '';
    }
  }

  // 固定设置项直接声明，避免 ForEach 的旧对象被复用导致语言和选择值不刷新。
  build() {
    NavDestination() {
      Column() {
        List({ space: 10 }) {
          ListItem() {
            Column({ space: 6 }) {
              this.GroupTitle('settings_group_appearance')
              Column({ space: 0 }) {
                this.AppearanceRow(true)
                Divider().color($r('sys.color.comp_divider')).margin({ left: 16, right: 16 })
                this.AppearanceRow(false)
              }.width('100%').backgroundColor($r('sys.color.comp_background_primary')).borderRadius(12).clip(true)
            }.width('100%').alignItems(HorizontalAlign.Start)
          }
          ListItem() {
            Column({ space: 6 }) {
              this.GroupTitle('settings_group_advanced')
              Column({ space: 0 }) {
                Row({ space: 12 }) {
                  Column({ space: 4 }) {
                    Text(this.pageText('ip_auto')).fontSize(15).fontColor($r('sys.color.font_primary'))
                    Text(this.pageText('ip_auto_hint')).fontSize(12).fontColor($r('sys.color.font_secondary'))
                  }.alignItems(HorizontalAlign.Start).layoutWeight(1)
                  Toggle({ type: ToggleType.Switch, isOn: this.autoCheckExitIp })
                    .accessibilityText(this.pageText('ip_auto'))
                    .onChange((enabled: boolean) => { this.autoCheckExitIp = enabled; })
                }.width('100%').padding(14)
                Divider().color($r('sys.color.comp_divider')).margin({ left: 16, right: 16 })
                this.SettingRow($r('sys.symbol.wifi_router_fill'), 'settings_item_dns', 'dns')
                this.SettingRow($r('sys.symbol.connection'), 'settings_item_port', 'port')
                this.SettingRow($r('sys.symbol.network_acceleration'), 'settings_item_domestic', 'domestic')
              }.width('100%').backgroundColor($r('sys.color.comp_background_primary')).borderRadius(12).clip(true)
              Text(this.pageText('experience_settings_hint')).fontSize(12)
                .width('100%').padding({ left: 4, right: 4 }).fontColor($r('sys.color.font_secondary'))
            }.width('100%').alignItems(HorizontalAlign.Start)
          }
          ListItem() {
            Column({ space: 6 }) {
              this.GroupTitle('settings_group_about')
              Column({ space: 0 }) {
                this.SettingRow($r('sys.symbol.info_circle_fill'), 'about_title', 'about')
              }.width('100%').backgroundColor($r('sys.color.comp_background_primary')).borderRadius(12).clip(true)
            }.width('100%').alignItems(HorizontalAlign.Start)
          }
        }
        .padding({ left: 12, right: 12, bottom: 24 }).contentStartOffset(ROOT_TITLE_HEIGHT + 12)
        .width('100%').constraintSize({ maxWidth: 840 }).layoutWeight(1).scrollBar(BarState.Off)
      }.width('100%').height('100%').alignItems(HorizontalAlign.Center)
    }
    .title(this.pageText('settings_page_title'), this.destinationTitle)
    .hideBackButton(false)
    .width('100%')
    .height('100%')
    .backgroundColor($r('sys.color.background_secondary'))
  }

  @Builder
  GroupTitle(title: string) {
    Text(this.pageText(title)).fontSize(12).fontColor($r('sys.color.font_secondary')).width('100%').padding({ left: 4 })
  }

  @Builder
  SettingRow(icon: Resource, title: string, action: SettingAction) {
    Row({ space: 12 }) {
      SymbolGlyph(icon).fontSize(21).fontColor([$r('app.color.brand')])
      Text(this.pageText(title)).fontSize(15).layoutWeight(1).fontColor($r('sys.color.font_primary'))
      Text(this.settingValue(action)).fontSize(13).fontColor($r('sys.color.font_secondary'))
        .constraintSize({ maxWidth: '48%' }).maxLines(2).textOverflow({ overflow: TextOverflow.Ellipsis })
      SymbolGlyph($r('sys.symbol.chevron_right')).fontSize(15).fontColor([$r('sys.color.font_secondary')])
    }.padding(14).width('100%').onClick(() => this.onItemClick(action))
      .accessibilityGroup(true).focusable(true)
  }
}
