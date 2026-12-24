import { PrivacyPolicyLink } from '../components/PrivacyPolicyView';
// AboutPage：关于
import { immersiveRootTitle, ROOT_TITLE_HEIGHT } from '../common/ImmersiveDestinationTitle';
import { EdgeToEdgeScroll, ScrollInsets } from '../common/EdgeToEdgeScroll';
import { bundleManager, common } from '@kit.AbilityKit';
import { I18n } from 'proxy_core';
import { showClashToast } from '../common/ClashPopup';

const CLASHH_SOURCE = 'https://github.com/LanceC417/clashh';

@Component
export struct AboutPage {
  private destinationTitle: NavigationTitleOptions = immersiveRootTitle();
  @State private scrollInsets: ScrollInsets = { top: 0, bottom: 0 };
  private readonly edgeToEdge = new EdgeToEdgeScroll((insets: ScrollInsets): void => { this.scrollInsets = insets; });
  // 版本与构建号来自当前安装包；查询失败时显示未知，不拿源码分支当安装版本。
  @State private appVersion: string = '';

  aboutToAppear(): void {
    try {
      const info =
        bundleManager.getBundleInfoForSelfSync(bundleManager.BundleFlag.GET_BUNDLE_INFO_DEFAULT);
      if (info.versionName.length > 0) {
        this.appVersion = 'v' + info.versionName + ' (' + String(info.versionCode) + ')';
      }
    } catch {
      // 查询失败不影响来源与许可入口。
    }
  }

  private async openProjectPage(url: string): Promise<void> {
    try {
      const context = this.getUIContext().getHostContext() as common.UIAbilityContext;
      // 只打开代码内的公开项目链接，不拼接设备或订阅信息。
      await context.openLink(url, { appLinkingOnly: false });
    } catch (_) {
      showClashToast(this.getUIContext(), I18n.t('experience_link_failed'));
    }
  }

  build() {
    NavDestination() {
      Stack({ alignContent: Alignment.Top }) {
        Scroll() {
          Column({ space: 12 }) {
            Column({ space: 8 }) {
              Image($r('app.media.clashh_logo')).width(80).height(80).objectFit(ImageFit.Contain)
              Text($r('app.string.about_disclaimer'))
                .fontSize(12).fontColor($r('sys.color.font_tertiary'))
                .width('100%').textAlign(TextAlign.Center)
            }.padding({ top: 20, bottom: 12, left: 8, right: 8 }).width('100%')
            // 与设置页一致：一张连续信息卡，而不是每条独立卡片或大按钮。
            Column({ space: 0 }) {
              this.ProjectInfo()
              this.InfoItem($r('app.string.about_version'), this.appVersion || I18n.t('common_unknown'))
              this.InfoItem($r('app.string.about_stack'), 'ArkTS · ArkUI · NAPI')
              this.InfoItem($r('app.string.about_license'), 'GPL-3.0')
              this.InfoItem($r('app.string.about_author'), 'LanceC417')
              Divider().color($r('sys.color.font_tertiary')).opacity(0.15)
                .margin({ left: 14, right: 14 })
              PrivacyPolicyLink()
              Divider().color($r('sys.color.font_tertiary')).opacity(0.15).margin({ left: 14, right: 14 })
              this.ProjectLink($r('app.string.experience_source'), CLASHH_SOURCE)
              this.ProjectLink($r('app.string.experience_provenance'), CLASHH_SOURCE + '/blob/main/docs/notes/kernel-provenance.md')
              this.ProjectLink($r('app.string.experience_license'), CLASHH_SOURCE + '/blob/main/NOTICE.md')
              this.ProjectLink($r('app.string.experience_changelog'), CLASHH_SOURCE + '/tree/main/docs/release-notes')
            }.width('100%').backgroundColor($r('sys.color.comp_background_primary')).borderRadius(16).clip(true)
          }.padding({ left: 12, right: 12, top: ROOT_TITLE_HEIGHT + this.scrollInsets.top + 12,
            bottom: this.scrollInsets.bottom + 24 })
            .width('100%').constraintSize({ maxWidth: 720 }).alignItems(HorizontalAlign.Start)
        }
        .width(LayoutPolicy.matchParent).height(LayoutPolicy.matchParent)
        .ignoreLayoutSafeArea([LayoutSafeAreaType.SYSTEM], [LayoutSafeAreaEdge.TOP, LayoutSafeAreaEdge.BOTTOM])
        .align(Alignment.Top)
        .scrollBar(BarState.Off).clipContent(ContentClipMode.BOUNDARY)
        .onAreaChange((_: Area, area: Area) => { this.edgeToEdge.measureScroll(area); })
      }
      .width('100%').height('100%')
      .onAreaChange((_: Area, area: Area) => { this.edgeToEdge.measureSafe(area); })
    }
    .title($r('app.string.about_title'), this.destinationTitle)
    .hideBackButton(false)
    .width('100%').height('100%').backgroundColor($r('sys.color.background_secondary'))
  }

  @Builder
  ProjectLink(label: Resource, url: string) {
    Row({ space: 12 }) {
      Text(label).fontSize(15).fontColor($r('sys.color.font_primary')).layoutWeight(1)
      SymbolGlyph($r('sys.symbol.chevron_right')).fontSize(15).fontColor([$r('sys.color.font_secondary')])
    }.width('100%').constraintSize({ minHeight: 48 }).padding({ left: 14, right: 14, top: 10, bottom: 10 })
      .accessibilityText(label)
      .onClick(() => { void this.openProjectPage(url); })
  }

  @Builder
  ProjectInfo() {
    Row({ space: 12 }) {
      Text($r('app.string.about_project')).fontSize(15).fontColor($r('sys.color.font_primary')).layoutWeight(1)
      Text() {
        Span('ClashH').fontColor($r('sys.color.font_primary')).fontWeight(FontWeight.Medium)
        Span(' · mihomo').fontColor($r('sys.color.font_secondary'))
      }.fontSize(13).textAlign(TextAlign.End).constraintSize({ maxWidth: '68%' })
    }.width('100%').constraintSize({ minHeight: 48 }).padding({ left: 14, right: 14, top: 10, bottom: 10 })
  }

  @Builder
  InfoItem(label: Resource, value: string) {
    Row({ space: 12 }) {
      Text(label).fontSize(15).fontColor($r('sys.color.font_primary')).layoutWeight(1)
      Text(value).fontSize(13).fontColor($r('sys.color.font_secondary')).textAlign(TextAlign.End)
        .constraintSize({ maxWidth: '68%' })
    }.width('100%').constraintSize({ minHeight: 48 }).padding({ left: 14, right: 14, top: 10, bottom: 10 })
  }
}
