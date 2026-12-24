// First launch and About/Settings always show the same complete local policy.
import { deviceInfo } from '@kit.BasicServicesKit';
import { common } from '@kit.AbilityKit';
import { i18n } from '@kit.LocalizationKit';
import { acceptPrivacy, hasAcceptedPrivacy, PRIVACY_ACCEPTED_EVENT } from '../common/FirstLaunchPrivacy';

@Component
export struct PrivacyPolicyView {
  @Prop consent: boolean = false;
  @Prop embedded: boolean = false;
  @Prop localeOverride: string = '';
  @State policyLanguage: string = 'en';
  @State policyBody: string = '';
  @StorageLink('safeTop') safeTop: number = 0;
  @StorageLink('safeBottom') safeBottom: number = 0;
  @State saving: boolean = false;
  @State declined: boolean = false;
  @State failed: boolean = false;

  aboutToAppear(): void {
    let lang = this.localeOverride;
    if (lang !== 'zh' && lang !== 'en') {
      try { lang = i18n.System.getSystemLanguage().toLowerCase().startsWith('zh') ? 'zh' : 'en'; }
      catch (_) { lang = 'en'; }
    }
    this.selectLanguage(lang);
  }

  private selectLanguage(lang: string): void {
    try {
      const context = this.getUIContext().getHostContext() as common.UIAbilityContext;
      const manager = context.resourceManager;
      const config = manager.getOverrideConfiguration();
      config.locale = lang === 'zh' ? 'zh-CN' : 'en-US';
      const body = manager.getOverrideResourceManager(config).getStringByNameSync('privacy_policy_body');
      if (body.length > 0) {
        this.policyLanguage = lang;
        this.policyBody = body;
      }
    } catch (_) {
      this.policyBody = '';
    }
  }

  private async agree(): Promise<void> {
    if (this.saving) return;
    this.saving = true;
    this.declined = false;
    this.failed = false;
    try {
      const context = this.getUIContext().getHostContext() as common.UIAbilityContext;
      const router = this.getUIContext().getRouter();
      await acceptPrivacy(context);
      if (!hasAcceptedPrivacy(context)) throw new Error('Privacy consent could not be verified');
      context.eventHub.emit(PRIVACY_ACCEPTED_EVENT);
      await router.replaceUrl({ url: deviceInfo.deviceType === '2in1' ? 'pages/DesktopShell' : 'pages/Index' });
    } catch (err) {
      this.failed = true;
    } finally {
      this.saving = false;
    }
  }

  build() {
    Column({ space: 12 }) {
      Column({ space: 8 }) {
        if (this.consent) {
          Text($r('app.string.privacy_welcome'))
            .fontSize(23).fontWeight(FontWeight.Bold).fontColor($r('app.color.privacy_text'))
        }
        if (!this.embedded) {
        Row() {
          if (!this.consent) {
            Button($r('app.string.privacy_back'), { type: ButtonType.Capsule })
              .fontSize(14).fontColor($r('app.color.privacy_text'))
              .backgroundColor($r('app.color.privacy_outline')).height(40)
              .onClick(() => { this.getUIContext().getRouter().back(); })
          }
          Text($r('app.string.privacy_title'))
            .fontSize(19).fontWeight(FontWeight.Bold).fontColor($r('app.color.privacy_text'))
            .layoutWeight(1).textAlign(this.consent ? TextAlign.Center : TextAlign.Start)
            .padding({ left: this.consent ? 0 : 12 })
        }.width('100%')
        }
        if (this.consent) {
          Text($r('app.string.privacy_prompt')).fontSize(14).fontColor($r('app.color.privacy_secondary'))
            .textAlign(TextAlign.Center)
        }
      }.width('100%').padding({ left: 18, right: 18, top: 10 })

      Row({ space: 8 }) {
        Button('简体中文').type(ButtonType.Normal).height(32)
          .backgroundColor(this.policyLanguage === 'zh' ? $r('app.color.privacy_action') : $r('app.color.privacy_outline'))
          .fontColor(this.policyLanguage === 'zh' ? $r('app.color.privacy_on_action') : $r('app.color.privacy_text'))
          .onClick(() => { this.selectLanguage('zh'); })
        Button('English').type(ButtonType.Normal).height(32)
          .backgroundColor(this.policyLanguage === 'en' ? $r('app.color.privacy_action') : $r('app.color.privacy_outline'))
          .fontColor(this.policyLanguage === 'en' ? $r('app.color.privacy_on_action') : $r('app.color.privacy_text'))
          .onClick(() => { this.selectLanguage('en'); })
      }.width('100%').justifyContent(FlexAlign.Center)
      Scroll() {
        Column() {
          Text(this.policyBody.length > 0 ? this.policyBody : $r('app.string.privacy_policy_body'))
            .fontSize(14).lineHeight(24).fontColor($r('app.color.privacy_text')).width('100%')
        }.width('100%').padding(18).backgroundColor($r('app.color.privacy_panel')).borderRadius(18)
      }.width('100%').layoutWeight(1).padding({ left: 18, right: 18 })
        .scrollBar(BarState.Auto).edgeEffect(EdgeEffect.Spring)
      if (this.consent) {
        if (this.declined || this.failed) {
          Text(this.failed ? $r('app.string.privacy_retry') : $r('app.string.privacy_declined'))
            .fontSize(13).fontColor($r('app.color.privacy_secondary')).textAlign(TextAlign.Center)
            .padding({ left: 18, right: 18 })
        }
        Row({ space: 12 }) {
          Button($r('app.string.privacy_decline')).height(46).layoutWeight(1)
            .fontColor($r('app.color.privacy_text')).backgroundColor($r('app.color.privacy_outline'))
            .enabled(!this.saving).onClick(() => { this.declined = true; this.failed = false; })
          Button(this.saving ? $r('app.string.privacy_saving') : $r('app.string.privacy_agree'))
            .height(46).layoutWeight(1).fontColor($r('app.color.privacy_on_action'))
            .backgroundColor($r('app.color.privacy_action')).enabled(!this.saving)
            .onClick(() => { void this.agree(); })
        }.width('100%').padding({ left: 18, right: 18, bottom: 10 })
      }
    }
    .width('100%').height('100%').constraintSize({ maxWidth: 760 })
    .padding({ top: this.safeTop, bottom: this.safeBottom + (this.consent ? 0 : 12) })
    .backgroundColor($r('app.color.privacy_bg'))
  }
}

@Component
export struct PrivacyPolicyLink {
  build() {
    Row({ space: 12 }) {
      Text($r('app.string.privacy_title')).fontSize(15).fontColor($r('sys.color.font_primary')).layoutWeight(1)
      SymbolGlyph($r('sys.symbol.chevron_right')).fontSize(15).fontColor([$r('sys.color.font_secondary')])
    }.width('100%').constraintSize({ minHeight: 48 }).padding({ left: 14, right: 14 })
      .accessibilityText($r('app.string.privacy_title'))
      .onClick(() => { this.getUIContext().getRouter().pushUrl({ url: 'pages/PrivacyPolicy' }).catch(() => {}); })
  }
}
