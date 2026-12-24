import { DESKTOP_DEVICE } from '../common/DesktopDevice';
// ResourcesPage：展示内核实际存在的 Geo 数据文件，不伪造更新时间。

import { immersiveDestinationTitle } from '../common/ImmersiveDestinationTitle';
import { fileIo } from '@kit.CoreFileKit';
import { common } from '@kit.AbilityKit';
import { I18n } from 'proxy_core';

@Component
export struct ResourcesPage {
  private destinationTitle: NavigationTitleOptions = immersiveDestinationTitle();
  @State geoIp: string = '';
  @State geoSite: string = '';
  @State mmdb: string = '';
  @State asn: string = '';
  @State checkedAt: string = '';

  aboutToAppear(): void {
    this.refreshStatus();
  }

  async refreshStatus(): Promise<void> {
    const context = this.getUIContext().getHostContext() as common.UIAbilityContext;
    // ClashVpnAbility.ensureGeoResources 会把资源复制到 filesDir 根目录。
    const homeDir = context.filesDir;
    this.geoIp = await this.fileStatus(`${homeDir}/GeoIP.dat`);
    this.geoSite = await this.fileStatus(`${homeDir}/GeoSite.dat`);
    this.mmdb = await this.fileStatus(`${homeDir}/geoip.metadb`);
    this.asn = await this.fileStatus(`${homeDir}/ASN.mmdb`);
    const now = new Date();
    const pad = (v: number): string => v < 10 ? `0${v}` : `${v}`;
    this.checkedAt = `${pad(now.getHours())}:${pad(now.getMinutes())}:${pad(now.getSeconds())}`;
  }

  async fileStatus(path: string): Promise<string> {
    try {
      if (!(await fileIo.access(path))) return I18n.t('resources_not_installed');
      const stat = await fileIo.stat(path);
      const date = new Date(stat.mtime * 1000);
      return `${this.formatSize(stat.size)} · ${date.toLocaleDateString()}`;
    } catch (error) {
      return I18n.t('resources_read_failed');
    }
  }

  formatSize(bytes: number): string {
    if (bytes < 1024 * 1024) return `${(bytes / 1024).toFixed(1)} KB`;
    return `${(bytes / 1024 / 1024).toFixed(1)} MB`;
  }

  build() {
    NavDestination() {
      List({ space: 8 }) {
          ListItem() {
            Row() {
              Text(this.checkedAt.length > 0 ? $r('app.string.resources_last_checked', this.checkedAt) : $r('app.string.resources_check_title'))
                .fontSize(12).fontColor($r('sys.color.font_secondary')).layoutWeight(1)
              Button($r('app.string.resources_recheck'), { type: ButtonType.Normal })
                .buttonStyle(ButtonStyleMode.TEXTUAL).height(40).onClick(() => { this.refreshStatus(); })
            }.width('100%')
          }
          ListItem() {
            Row({ space: 12 }) {
              SymbolGlyph($r('sys.symbol.network_acceleration')).fontSize(24).fontColor([$r('app.color.brand')])
              Column({ space: 2 }) {
                Text('GeoIP').fontSize(15).fontWeight(FontWeight.Medium)
                Text($r('app.string.resources_geoip_desc')).fontSize(12).fontColor($r('sys.color.font_tertiary'))
                Text(this.geoIp).fontSize(11).fontColor($r('sys.color.font_tertiary'))
              }.layoutWeight(1).alignItems(HorizontalAlign.Start).justifyContent(FlexAlign.Center)
              Text($r('app.string.resources_managed')).fontSize(11).fontColor($r('sys.color.font_tertiary'))
            }.padding(14).width('100%').backgroundColor($r('sys.color.comp_background_primary')).borderRadius(10)
          }
          ListItem() {
            Row({ space: 12 }) {
              SymbolGlyph($r('sys.symbol.doc_text_badge_magnifyingglass')).fontSize(24).fontColor([$r('app.color.brand')])
              Column({ space: 2 }) {
                Text('GeoSite').fontSize(15).fontWeight(FontWeight.Medium)
                Text($r('app.string.resources_geosite_desc')).fontSize(12).fontColor($r('sys.color.font_tertiary'))
                Text(this.geoSite).fontSize(11).fontColor($r('sys.color.font_tertiary'))
              }.layoutWeight(1).alignItems(HorizontalAlign.Start).justifyContent(FlexAlign.Center)
              Text($r('app.string.resources_managed')).fontSize(11).fontColor($r('sys.color.font_tertiary'))
            }.padding(14).width('100%').backgroundColor($r('sys.color.comp_background_primary')).borderRadius(10)
          }
          ListItem() {
            Row({ space: 12 }) {
              SymbolGlyph($r('sys.symbol.archivebox_fill')).fontSize(24).fontColor([$r('app.color.brand')])
              Column({ space: 2 }) {
                Text('MMDB').fontSize(15).fontWeight(FontWeight.Medium)
                Text($r('app.string.resources_mmdb_desc')).fontSize(12).fontColor($r('sys.color.font_tertiary'))
                Text(this.mmdb).fontSize(11).fontColor($r('sys.color.font_tertiary'))
              }.layoutWeight(1).alignItems(HorizontalAlign.Start).justifyContent(FlexAlign.Center)
              Text($r('app.string.resources_managed')).fontSize(11).fontColor($r('sys.color.font_tertiary'))
            }.padding(14).width('100%').backgroundColor($r('sys.color.comp_background_primary')).borderRadius(10)
          }
          ListItem() {
            Row({ space: 12 }) {
              SymbolGlyph($r('sys.symbol.globe_and_keyboard')).fontSize(24).fontColor([$r('app.color.brand')])
              Column({ space: 2 }) {
                Text('ASN').fontSize(15).fontWeight(FontWeight.Medium)
                Text($r('app.string.resources_asn_desc')).fontSize(12).fontColor($r('sys.color.font_tertiary'))
                Text(this.asn).fontSize(11).fontColor($r('sys.color.font_tertiary'))
              }.layoutWeight(1).alignItems(HorizontalAlign.Start).justifyContent(FlexAlign.Center)
              Text($r('app.string.resources_managed')).fontSize(11).fontColor($r('sys.color.font_tertiary'))
            }.padding(14).width('100%').backgroundColor($r('sys.color.comp_background_primary')).borderRadius(10)
          }
      }.padding({ left: 12, right: 12, top: 12, bottom: 24 }).width('100%')
        .constraintSize({ maxWidth: DESKTOP_DEVICE ? 1440 : 840 }).scrollBar(DESKTOP_DEVICE ? BarState.Auto : BarState.Off)
    }
    .title($r('app.string.resources_title'), this.destinationTitle)
    .hideBackButton(false)
    .width('100%').height('100%').backgroundColor($r('sys.color.background_secondary'))
  }
}
