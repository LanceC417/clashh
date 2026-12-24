// 顶层滚动内容与原生沉浸光感 Dock 分层；进入任何子页时只保留该子页。

import { DividerMode, HdsTabs, hdsMaterial } from '@kit.UIDesignKit';
import { EdgeToEdgeScroll, ScrollInsets } from '../common/EdgeToEdgeScroll';
import { HomePage } from './HomePage';
import { ConfigurationPage } from './ConfigurationPage';
import { MorePage } from './MorePage';
import { I18n } from 'proxy_core';
import { DESKTOP_DEVICE } from '../common/DesktopDevice';
import { DESKTOP_RAIL_WIDTH, desktopOverviewWidth, desktopProxyWidth, useDesktopRail, useDesktopSplit } from '../common/DesktopLayout';

/** 本版只展示首页、配置、工具。 */
const TAB_HOME = 0;
const TAB_CONFIG = 1;
const TAB_TOOLS = 2;
const DOCK_HEIGHT = 52;
// 与 HMTrans 的原生悬浮标签栏保持同样的垂直布局。
const DOCK_BOTTOM_MARGIN = 24;
const DOCK_HOST_HEIGHT = 88;
const DOCK_CONTENT_GAP = 20;
const DOCK_GRADIENT_HEIGHT = 88;
const DOCK_SIDE_MARGIN = 16;
const DOCK_MIN_SIDE_MARGIN = 8;
const DOCK_WIDTH = 228;
const DOCK_ITEM_WIDTH = 66;
const DOCK_MIN_ITEM_WIDTH = 44;

// Register before either page binds the preference. Never opt in on upgrade.
PersistentStorage.persistProp('ClashH.autoCheckExitIp', false);

@Entry
@Component
struct Index {
  @State currentIndex: number = 0;
  @State private desktopWindowWidth: number = 0;
  @State private configDestinationVisible: boolean = false;
  @State private toolDestinationVisible: boolean = false;
  @State private dockSafeAreaExtension: number = 0;
  @State private dockViewportWidth: number = DOCK_WIDTH + 2 * DOCK_SIDE_MARGIN;
  private readonly dockViewport = new EdgeToEdgeScroll((insets: ScrollInsets): void => {
    this.dockSafeAreaExtension = insets.bottom;
  });

  private dockMaterialType: hdsMaterial.MaterialType = hdsMaterial.MaterialType.ADAPTIVE;
  private dockMaterialLevel: hdsMaterial.MaterialLevel = hdsMaterial.MaterialLevel.ADAPTIVE;

  aboutToAppear(): void {
    try {
      const materials = hdsMaterial.getSystemMaterialTypes();
      if (materials.includes(hdsMaterial.MaterialType.IMMERSIVE)) {
        this.dockMaterialType = hdsMaterial.MaterialType.IMMERSIVE;
        this.dockMaterialLevel = hdsMaterial.MaterialLevel.EXQUISITE;
      }
      // 不支持沉浸式材质的设备使用系统自适应，不指定较低档位。
    } catch (_) {
      // 未知能力交给系统自适应，不用自绘磨砂兜底。
    }
  }

  private dockClearance(): number {
    // 页面已经自己计入滚动视口的底部安全区；这里只给 Dock 侵入安全内容区的高度。
    if (this.desktopRail()) return 20;
    return Math.max(0, DOCK_HEIGHT + DOCK_BOTTOM_MARGIN + DOCK_CONTENT_GAP - this.dockSafeAreaExtension);
  }

  private updateDockViewport(area: Area): void {
    this.dockViewport.measureScroll(area);
    const width = Math.floor(Number.parseFloat('' + area.width));
    if (Number.isFinite(width) && width > 0 && this.dockViewportWidth !== width) {
      this.dockViewportWidth = width;
    }
  }

  private dockSideMargin(): number {
    return Math.min(DOCK_SIDE_MARGIN,
      Math.max(DOCK_MIN_SIDE_MARGIN, Math.floor((this.dockViewportWidth - DOCK_WIDTH) / 2)));
  }

  private dockWidth(): number {
    // 与 HMTrans 一样用 228vp，只在极窄分屏里收窄。
    return Math.min(DOCK_WIDTH,
      Math.max(DOCK_MIN_ITEM_WIDTH * 3 + 24, this.dockViewportWidth - 2 * this.dockSideMargin()));
  }

  private dockItemWidth(): number {
    return Math.min(DOCK_ITEM_WIDTH, Math.floor((this.dockWidth() - 24) / 3));
  }

  private desktopRail(): boolean {
    return useDesktopRail(DESKTOP_DEVICE, this.desktopWindowWidth);
  }

  private desktopSplit(): boolean {
    return useDesktopSplit(DESKTOP_DEVICE, this.desktopWindowWidth);
  }

  private measureWindow(area: Area): void {
    const width = Math.floor(Number.parseFloat('' + area.width));
    if (Number.isFinite(width) && width > 0 && width !== this.desktopWindowWidth) {
      this.desktopWindowWidth = width;
    }
  }

  private showDock(): boolean {
    if (this.desktopRail()) return false;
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
  TabBuilder(index: number, icon: Resource, label: Resource, labelKey: string) {
    Column({ space: 1 }) {
      SymbolGlyph(icon)
        .fontSize(20)
        .fontColor([this.currentIndex === index ? $r('app.color.brand') : $r('sys.color.font_tertiary')])
      Text(label)
        .fontSize(10)
        .fontWeight(this.currentIndex === index ? FontWeight.Medium : FontWeight.Normal)
        .fontColor(this.currentIndex === index ? $r('app.color.brand') : $r('sys.color.font_secondary'))
    }
    .width(this.dockItemWidth())
    .height(44)
    .justifyContent(FlexAlign.Center)
    .backgroundColor(Color.Transparent)
    .onClick(() => { this.currentIndex = index; })
    .accessibilityText(label)
    .accessibilityDescription(I18n.t('tab_switch_desc', I18n.t(labelKey)))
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
        .tabBar(this.TabBuilder(TAB_HOME, $r('sys.symbol.house_fill'), $r('app.string.tab_home'), 'tab_home'))
      TabContent() { this.TransparentTab() }
        .backgroundColor(Color.Transparent)
        .tabBar(this.TabBuilder(TAB_CONFIG, $r('sys.symbol.doc_text_fill'), $r('app.string.tab_config'), 'tab_config'))
      TabContent() { this.TransparentTab() }
        .backgroundColor(Color.Transparent)
        .tabBar(this.TabBuilder(TAB_TOOLS, $r('sys.symbol.square_grid_2x2'), $r('app.string.tab_more'), 'tab_more'))
    }
    // 固定高度只负责胶囊和材质采样；真实底边由可扩展的外层视口负责。
    .width('100%').height(DOCK_HOST_HEIGHT)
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
      barWidth: { smallWidth: this.dockWidth(), mediumWidth: this.dockWidth(), largeWidth: this.dockWidth() },
      barSideMargin: this.dockSideMargin(),
      barBottomMargin: DOCK_BOTTOM_MARGIN,
      gradientMask: { maskColor: Color.Transparent, maskHeight: DOCK_GRADIENT_HEIGHT },
      adaptToHandedness: false,
      systemMaterialEffect: {
        materialType: this.dockMaterialType,
        materialLevel: this.dockMaterialLevel
      }
    })
    .onChange((index: number) => {
      if (index !== this.currentIndex) {
        this.currentIndex = index;
      }
    })
  }

  @Builder
  private DesktopNavItem(index: number, icon: Resource, label: Resource, labelKey: string) {
    Button({ type: ButtonType.Normal }) {
      Row({ space: 12 }) {
        SymbolGlyph(icon).fontSize(20)
          .fontColor([this.currentIndex === index ? $r('app.color.brand_text') : $r('sys.color.font_secondary')])
        Text(label).fontSize(15)
          .fontWeight(this.currentIndex === index ? FontWeight.Medium : FontWeight.Normal)
          .fontColor(this.currentIndex === index ? $r('app.color.brand_text') : $r('sys.color.font_primary'))
          .layoutWeight(1).maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
      }.width('100%').alignItems(VerticalAlign.Center)
    }
    .height(46).width('100%').padding({ left: 12, right: 12 })
    .borderRadius(12)
    .backgroundColor(this.currentIndex === index ? $r('app.color.selected_background') : Color.Transparent)
    .accessibilityText(label)
    .accessibilityDescription(I18n.t('tab_switch_desc', I18n.t(labelKey)))
    .accessibilitySelected(this.currentIndex === index)
    .focusable(true)
    .onClick(() => { this.currentIndex = index; })
  }

  @Builder
  private DesktopRail() {
    Column({ space: 8 }) {
      Row({ space: 10 }) {
        Image($r('app.media.clashh_logo')).width(32).height(32).objectFit(ImageFit.Contain)
        Text('ClashH').fontSize(20).fontWeight(FontWeight.Bold).fontColor($r('sys.color.font_primary'))
      }.height(56).width('100%').padding({ left: 8 })
      this.DesktopNavItem(TAB_HOME, $r('sys.symbol.house_fill'), $r('app.string.tab_home'), 'tab_home')
      this.DesktopNavItem(TAB_CONFIG, $r('sys.symbol.doc_text_fill'), $r('app.string.tab_config'), 'tab_config')
      this.DesktopNavItem(TAB_TOOLS, $r('sys.symbol.square_grid_2x2'), $r('app.string.tab_more'), 'tab_more')
      Blank()
    }
    .width(DESKTOP_RAIL_WIDTH).height('100%')
    .padding({ left: 12, right: 12, top: 8, bottom: 16 })
    .backgroundColor($r('sys.color.comp_background_primary'))
    .border({ width: { right: 1 }, color: $r('sys.color.comp_divider') })
  }

  build() {
    Stack({ alignContent: Alignment.Bottom }) {
      Row() {
        if (this.desktopRail()) {
          this.DesktopRail()
        }
        Stack({ alignContent: Alignment.Top }) {
          HomePage({
            active: this.currentIndex === TAB_HOME,
            dockClearance: this.dockClearance(),
            desktopSplit: this.desktopSplit(),
            desktopOverviewWidth: desktopOverviewWidth(this.desktopWindowWidth),
            desktopProxyWidth: desktopProxyWidth(this.desktopWindowWidth),
            desktopRail: this.desktopRail(),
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
        .layoutWeight(1).height('100%')
        .onAreaChange((_: Area, area: Area) => { this.dockViewport.measureSafe(area); })
      }
      .width('100%').height('100%')
      .onAreaChange((_: Area, area: Area) => { this.measureWindow(area); })

      if (this.showDock()) {
        // HMTrans 整个窗口为布局全屏；这里仅给 Dock 同样的底边，不改页面顶部和弹窗。
        // 不要直接给固定 88vp 的 HdsTabs 扩展底边：固定高度的节点不能可靠地扩展下边布局。
        Stack({ alignContent: Alignment.Bottom }) {
          this.MainDock()
        }
        .width(LayoutPolicy.matchParent).height(LayoutPolicy.matchParent)
        .ignoreLayoutSafeArea([LayoutSafeAreaType.SYSTEM], [LayoutSafeAreaEdge.BOTTOM])
        .hitTestBehavior(HitTestMode.Transparent)
        .onAreaChange((_: Area, area: Area) => { this.updateDockViewport(area); })
      }
    }
    .width('100%').height('100%')
    .backgroundColor($r('sys.color.background_secondary'))
    .expandSafeArea([SafeAreaType.SYSTEM, SafeAreaType.CUTOUT], [SafeAreaEdge.TOP, SafeAreaEdge.BOTTOM])
  }
}
