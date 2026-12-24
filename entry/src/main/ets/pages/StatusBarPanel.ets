// 状态栏快捷面板：独立扩展进程；仅显示快捷键说明，不持有或操作主应用的连接与代理。
@Entry
@Component
struct StatusBarPanel {
  @LocalStorageProp('language') language: string = 'zh';
  private readonly accent: string = '#67B7FF';
  private readonly textColor: string = '#F2F7FF';
  private readonly secondary: string = '#B8C7D9';
  private readonly muted: string = '#8FA5BD';

  private tr(zh: string, en: string): string { return this.language === 'en' ? en : zh; }

  @Builder
  private pageChip(key: string, label: string) {
    Row({ space: 7 }) {
      Text(key).fontSize(11).fontWeight(FontWeight.Bold).fontColor('#0B1828').width(20).height(20)
        .textAlign(TextAlign.Center).backgroundColor(this.accent).borderRadius(6)
      Text(label).fontSize(13).fontWeight(FontWeight.Medium).fontColor(this.textColor).maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
    }.height(32).padding({ left: 8, right: 10 }).backgroundColor('#172B41').borderRadius(9)
    .border({ width: 1, color: '#2A4057' })
  }

  build() {
    Stack() {
      Column({ space: 10 }) {
        Row({ space: 8 }) {
          Text('C').fontSize(15).fontWeight(FontWeight.Bold).fontColor('#0B1828').width(26).height(26)
            .textAlign(TextAlign.Center).backgroundColor(this.accent).borderRadius(8)
          Text('ClashH').fontSize(15).fontWeight(FontWeight.Bold).fontColor(this.textColor)
          Text(this.tr('桌面快捷面板  ·  HarmonyOS PC', 'Desktop quick panel  ·  HarmonyOS PC')).fontSize(11).fontColor(this.secondary).layoutWeight(1)
          Text('2in1').fontSize(10).fontWeight(FontWeight.Medium).fontColor(this.accent).padding({ left: 7, right: 7, top: 3, bottom: 3 })
            .backgroundColor('#183552').borderRadius(10)
        }.width('100%').height(28).alignItems(VerticalAlign.Center)

        Row({ space: 10 }) {
          Column({ space: 4 }) {
            Text(this.tr('回到控制台  /  BACK TO CLASHH', 'BACK TO CLASHH  /  MAIN WINDOW')).fontSize(10).fontWeight(FontWeight.Medium).fontColor(this.accent)
              .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
            Text('Ctrl + Shift + H').fontSize(22).fontWeight(FontWeight.Bold).fontColor(this.textColor)
            Text(this.tr('唤起主窗口 · 右键点击状态栏图标也可显示 ClashH', 'Reveal the main window · Right-click the status bar icon to show ClashH'))
              .fontSize(11).fontColor(this.secondary).lineHeight(16).maxLines(2).textOverflow({ overflow: TextOverflow.Ellipsis })
          }.alignItems(HorizontalAlign.Start).layoutWeight(1)
          Column({ space: 2 }) {
            Text('H').fontSize(20).fontWeight(FontWeight.Bold).fontColor(this.accent)
            Text('SHOW').fontSize(8).fontWeight(FontWeight.Bold).fontColor(this.secondary)
          }.width(42).height(52).justifyContent(FlexAlign.Center).backgroundColor('#1D3A56').borderRadius(11).border({ width: 1, color: '#315573' })
        }.width('100%').height(86).padding({ left: 14, right: 12 }).alignItems(VerticalAlign.Center)
        .linearGradient({ angle: 118, colors: [['#17344F', 0.0], ['#112338', 1.0]] }).borderRadius(13).border({ width: 1, color: '#2D4D69' })

        Row() {
          Text(this.tr('页面快捷切换', 'Quick page switching')).fontSize(12).fontWeight(FontWeight.Bold).fontColor(this.textColor).layoutWeight(1)
          Text('Ctrl + Shift + ' + this.tr('数字', 'number')).fontSize(10).fontColor(this.muted)
        }.width('100%').height(20).alignItems(VerticalAlign.Center)

        Row({ space: 6 }) {
          this.pageChip('1', this.tr('概览', 'Overview'))
          this.pageChip('2', this.tr('代理', 'Proxy'))
          this.pageChip('3', this.tr('配置', 'Profiles'))
        }.width('100%').height(32)
        Row({ space: 6 }) {
          this.pageChip('4', this.tr('监控', 'Monitor'))
          this.pageChip('5', this.tr('流量', 'Traffic'))
          this.pageChip('6', this.tr('设置', 'Settings'))
        }.width('100%').height(32)

        Row({ space: 7 }) {
          Text('i').fontSize(10).fontWeight(FontWeight.Bold).fontColor(this.accent).width(16).height(16).textAlign(TextAlign.Center)
            .backgroundColor('#183552').borderRadius(8)
          Text(this.tr('快捷键由主应用提供，冲突时会单独降级；连接与实时状态以主窗口为准，关闭面板不会断开代理。',
            'Shortcuts are provided by the main app and fall back individually on conflicts. The main window is authoritative for connections and live status; closing this panel does not disconnect the proxy.'))
            .fontSize(10).fontColor(this.muted).lineHeight(15).layoutWeight(1)
        }.width('100%').alignItems(VerticalAlign.Top)
      }.width('100%').height('100%').padding({ left: 14, right: 14, top: 12, bottom: 11 }).justifyContent(FlexAlign.SpaceBetween)
    }.width('100%').height('100%').backgroundColor('#0B1828')
  }
}
