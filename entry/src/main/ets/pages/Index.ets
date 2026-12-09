// 顶层滚动内容与原生沉浸光感 Dock 分层；进入任何子页时只保留该子页。

import { DividerMode, HdsTabs, hdsMaterial } from '@kit.UIDesignKit';
import { isPhoneBreakpoint } from '../common/breakpoint/BreakPointSystem2D';
import { HomePage } from './HomePage';
import { ConfigurationPage } from './ConfigurationPage';
import { MorePage } from './MorePage';

/** 本版只展示首页、配置、工具。 */
const TAB_HOME = 0;
const TAB_CONFIG = 1;
const TAB_TOOLS = 2;
const DOCK_HEIGHT = 52;
const DOCK_COMPACT_MARGIN = 8;
const DOCK_WIDE_MARGIN = 24;
const DOCK_CONTENT_GAP = 16;
const DOCK_GRADIENT_HEIGHT = 88;
const DOCK_SIDE_MARGIN = 16;

@Entry
@Component
struct Index {
  @StorageLink('currentWidthBreakpoint') widthBp: number = 1;
  @State currentIndex: number = 0;
  @State private configDestinationVisible: boolean = false;
  @State private toolDestinationVisible: boolean = false;

  private dockMaterialType: hdsMaterial.MaterialType = hdsMaterial.MaterialType.ADAPTIVE;
  private dockMaterialLevel: hdsMaterial.MaterialLevel = hdsMaterial.MaterialLevel.ADAPTIVE;

  aboutToAppear(): void {
    try {
      const materials = hdsMaterial.getSystemMaterialTypes();
      // AV/系统版本可能对最高档的采样阴影作矩形裁切。柔和档仍由系统绘制沉浸光感。
      if (materials.includes(hdsMaterial.MaterialType.IMMERSIVE)) {
        this.dockMaterialType = hdsMaterial.MaterialType.IMMERSIVE;
        this.dockMaterialLevel = hdsMaterial.MaterialLevel.GENTLE;
      }
    } catch (_) {
      // 未知能力交给系统自适应，不用自绘磨砂兜底。
    }
  }

  private dockBottomMargin(): number {
    return isPhoneBreakpoint(this.widthBp) ? DOCK_COMPACT_MARGIN : DOCK_WIDE_MARGIN;
  }

  private dockClearance(): number {
    // Dock 锚定在正常布局的底部安全区；系统手势条不再重复加到滚动尾距。
    return DOCK_HEIGHT + this.dockBottomMargin() + DOCK_CONTENT_GAP;
  }

  private showDock(): boolean {
    return this.currentIndex === TAB_HOME ||
      (this.currentIndex === TAB_CONFIG && !this.configDestinationVisible) ||
      (this.currentIndex === TAB_TOOLS && !this.toolDestinationVisible);
  }

  /** 卡片 router 事件进入应用时，由 EntryAbility.onNewWant 置位，强制回到首页 Tab。 */
  @StorageLink('ClashH.openHomeEpoch') @Watch('onOpenHome') openHomeEpoch: number = 0;

  private onOpenHome(): void {
    this.currentIndex = TAB_HOME;
  }

  /** 使用系统 Symbol，选中态与文字共享品牌色。 */
  @Builder
  TabBuilder(index: number, icon: Resource, label: string) {
    Column({ space: 1 }) {
      SymbolGlyph(icon)
        .fontSize(20)
        .fontColor([this.currentIndex === index ? $r('app.color.brand') : $r('app.color.text_tertiary')])
      Text(label)
        .fontSize(10)
        .fontWeight(this.currentIndex === index ? FontWeight.Medium : FontWeight.Normal)
        .fontColor(this.currentIndex === index ? $r('app.color.brand') : $r('app.color.text_secondary'))
    }
    .width(84)
    .height(44)
    .justifyContent(FlexAlign.Center)
    .backgroundColor(Color.Transparent)
    .onClick(() => { this.currentIndex = index; })
    .accessibilityText(label)
    .accessibilityDescription(`切换到${label}页面`)
  }

  @Builder
  private TransparentTab() {
    Column()
      .width('100%').height('100%')
      .backgroundColor(Color.Transparent)
      .hitTestBehavior(HitTestMode.None)
  }

  @Builder
  private MainDock() {
    HdsTabs({ barPosition: BarPosition.End, index: this.currentIndex }) {
      TabContent() { this.TransparentTab() }
        .backgroundColor(Color.Transparent)
        .tabBar(this.TabBuilder(TAB_HOME, $r('sys.symbol.house_fill'), '首页'))
      TabContent() { this.TransparentTab() }
        .backgroundColor(Color.Transparent)
        .tabBar(this.TabBuilder(TAB_CONFIG, $r('sys.symbol.doc_text_fill'), '配置'))
      TabContent() { this.TransparentTab() }
        .backgroundColor(Color.Transparent)
        .tabBar(this.TabBuilder(TAB_TOOLS, $r('sys.symbol.square_grid_2x2'), '工具'))
    }
    // 浮动胶囊尺寸归 HDS；透明宿主贴合视口，避免局部视口裁切原生采样与阴影。
    .width('100%').height('100%')
    .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.BOTTOM])
    .backgroundColor(Color.Transparent)
    .hitTestBehavior(HitTestMode.Transparent)
    .vertical(false)
    .barMode(BarMode.Fixed)
    .barHeight(DOCK_HEIGHT)
    .barOverlap(true)
    .divider({ mode: DividerMode.NONE })
    .scrollable(false)
    .animationDuration(220)
    .barFloatingStyle({
      barWidth: { smallWidth: 264, mediumWidth: 306, largeWidth: 354 },
      barSideMargin: DOCK_SIDE_MARGIN,
      barBottomMargin: this.dockBottomMargin(),
      gradientMask: { maskColor: Color.Transparent, maskHeight: DOCK_GRADIENT_HEIGHT },
      adaptToHandedness: false,
      systemMaterialEffect: {
        materialType: this.dockMaterialType,
        materialLevel: this.dockMaterialLevel
      },
      thermoCtrl: true
    })
    .onChange((index: number) => {
      if (index !== this.currentIndex) {
        this.currentIndex = index;
      }
    })
  }

  build() {
    Stack({ alignContent: Alignment.Bottom }) {
      Stack({ alignContent: Alignment.Top }) {
        HomePage({
          active: this.currentIndex === TAB_HOME,
          dockClearance: this.dockClearance(),
          onGoConfig: () => { this.currentIndex = TAB_CONFIG; }
        })
          .visibility(this.currentIndex === TAB_HOME ? Visibility.Visible : Visibility.None)
        ConfigurationPage({
          active: this.currentIndex === TAB_CONFIG,
          dockClearance: this.dockClearance(),
          onDestinationVisibilityChanged: (visible: boolean) => { this.configDestinationVisible = visible; }
        })
          .visibility(this.currentIndex === TAB_CONFIG ? Visibility.Visible : Visibility.None)
        MorePage({
          dockClearance: this.dockClearance(),
          onDestinationVisibilityChanged: (visible: boolean) => { this.toolDestinationVisible = visible; }
        })
          .visibility(this.currentIndex === TAB_TOOLS ? Visibility.Visible : Visibility.None)
      }
      .width('100%').height('100%')

      if (this.showDock()) {
        this.MainDock()
      }
    }
    .width('100%').height('100%')
    .backgroundColor($r('app.color.background'))
    .expandSafeArea([SafeAreaType.SYSTEM, SafeAreaType.CUTOUT], [SafeAreaEdge.TOP, SafeAreaEdge.BOTTOM])
  }
}
