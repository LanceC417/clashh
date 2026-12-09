// AboutPage：关于
import { immersiveDestinationTitle } from '../common/ImmersiveDestinationTitle';
import bundleManager from '@ohos.bundle.bundleManager';

@Component
export struct AboutPage {
  private destinationTitle: NavigationTitleOptions = immersiveDestinationTitle();
  // 应用版本号：运行时向系统查询，与包元数据保持一致，避免硬编码过期。
  @State private appVersion: string = 'v0.2.0';

  aboutToAppear(): void {
    try {
      const info =
        bundleManager.getBundleInfoForSelfSync(bundleManager.BundleFlag.GET_BUNDLE_INFO_DEFAULT);
      if (info.versionName.length > 0) {
        this.appVersion = 'v' + info.versionName;
      }
    } catch {
      // 查询失败时保留编译期缺省，不影响页面展示。
    }
  }

  build() {
    NavDestination() {
      Scroll() {
        Column({ space: 8 }) {
          Column({ space: 8 }) {
            Image($r('app.media.box_cat_round')).width(72).height(72).borderRadius(36)
            Text('ClashH').fontSize(22).fontWeight(FontWeight.Bold)
            Text(this.appVersion).fontSize(13).fontColor($r('app.color.text_tertiary'))
          }.padding({ top: 24, bottom: 16 }).width('100%')
          this.InfoItem('项目', 'ClashH')
          this.InfoItem('内核', 'mihomo')
          this.InfoItem('技术栈', 'ArkTS / HarmonyOS / NAPI')
          this.InfoItem('开源', 'GPL-3.0')
          this.InfoItem('作者', 'ClashH Team')
          Text('仅供学习研究使用，请勿用于非法用途。')
            .fontSize(12).fontColor($r('app.color.text_tertiary'))
            .padding({ top: 12, left: 12, right: 12 })
        }.padding({ left: 12, right: 12, top: 12, bottom: 24 })
          .width('100%').alignItems(HorizontalAlign.Start)
      }.width('100%').constraintSize({ maxWidth: 720 }).scrollBar(BarState.Off)
    }
    .title('关于', this.destinationTitle)
    .hideBackButton(false)
    .width('100%').height('100%').backgroundColor($r('app.color.background'))
  }

  @Builder
  InfoItem(label: string, value: string) {
    Row() {
      Text(label).fontSize(13).fontColor($r('app.color.text_tertiary')).width(72)
      Text(value).fontSize(13).fontColor($r('app.color.text_primary')).layoutWeight(1)
    }.padding(12).width('100%').backgroundColor($r('app.color.container_background')).borderRadius(8)
  }
}
