import { showClashToast } from '../common/ClashPopup';
// ProxyPage：代理页
// 功能：模式切换（规则/全局/直连），代理组列表、节点选择、测速、搜索。
//
// 测速语义：这里只做“延迟探测”（HealthCheck/BatchHealthCheck 的客户端封装），
// 不是节点健康检查；延迟数字只代表一次探测结果，节点能否使用仍由 alive 等字段决定。
// 因此旧结果只能显示为“旧”，不能伪装成刚测出的新结果，也不能据此判断节点健康。

import { ProxyViewModel, DELAY_GOOD_MS, DELAY_FAIR_MS, DelayDisplay } from '../viewmodel/ProxyViewModel';
import { ProxyGroup, Proxy } from 'proxy_core';
import { common } from '@kit.AbilityKit';
import { isWidePhoneBreakpoint } from '../common/breakpoint/BreakPointSystem2D';

// Index 里的 HdsTabs 开了 barOverlap，TabContent 会延伸到悬浮 Dock 之下。
// 列表底部必须让出 Dock 高度（barHeight 52）+ 底部边距（手机 8）+ 材质渐变余量，
// 否则滚动到底部时最后几个节点被 Dock 遮住。与配置页列表的 104 保持一致。
const DOCK_BOTTOM_INSET = 104;

// 测速结果超过新鲜期后需要把“ms 旧”标出来；只做本地重绘，不轮询 RPC。
const DELAY_DISPLAY_TICK_MS = 30000;

@Component
export struct ProxyPage {
  @StorageLink('currentWidthBreakpoint') widthBp: number = 1;
  @StorageLink('currentHeightBreakpoint') heightBp: number = 1;
  @Prop @Watch('onActiveChanged') active: boolean = false;

  private vm: ProxyViewModel = new ProxyViewModel();
  @State loading: boolean = false;
  @State error: string = '';
  @State hasProfile: boolean = false;
  @State groups: ProxyGroup[] = [];
  @State proxies: Record<string, Proxy> = {};
  @State mode: string = 'rule';
  @State keyword: string = '';
  @State testingNames: string[] = [];
  @State testingGroup: string = '';
  @State expandedNames: string[] = [];
  /** 测速展示用的本地时钟：只驱动“旧结果”文案，不发起任何请求。 */
  @State delayNow: number = Date.now();
  private delayTicker: number = -1;

  /** 模式选项 */
  private modes: string[] = ['rule', 'global', 'direct'];

  aboutToAppear(): void {
    this.vm.onChange = () => {
      this.syncViewState();
    };
    if (this.active) {
      this.startDelayTicker();
      this.refresh();
    }
  }

  onActiveChanged(): void {
    if (this.active) {
      this.startDelayTicker();
      this.refresh();
    } else {
      // 离开代理页就停止轮询/重绘；回来时由 refresh 重新对齐。
      this.stopDelayTicker();
      this.vm.stopPolling();
    }
  }

  aboutToDisappear(): void {
    this.stopDelayTicker();
    this.vm.stopPolling();
  }

  private startDelayTicker(): void {
    if (this.delayTicker >= 0) {
      return;
    }
    this.delayTicker = setInterval(() => {
      // 每 30s 刷新一次展示时钟：让超过 5 分钟的结果变成“旧”，不触碰内核。
      this.delayNow = Date.now();
    }, DELAY_DISPLAY_TICK_MS);
  }

  private stopDelayTicker(): void {
    if (this.delayTicker >= 0) {
      clearInterval(this.delayTicker);
      this.delayTicker = -1;
    }
  }

  private refresh(): void {
    const context = this.getUIContext().getHostContext() as common.UIAbilityContext;
    // 已有代理列表时静默刷新：切回本页不闪 loading，后台更新数据。
    this.vm.refresh(context, this.vm.groups.length > 0);
  }

  private syncViewState(): void {
    this.loading = this.vm.loading;
    this.error = this.vm.error;
    this.hasProfile = this.vm.hasProfile;
    this.groups = Array.from(this.vm.groups);
    this.proxies = this.vm.proxies;
    this.mode = this.vm.mode;
    this.keyword = this.vm.keyword;
    this.testingNames = Array.from(this.vm.testing);
    this.testingGroup = this.vm.testingGroup;
    this.expandedNames = Array.from(this.vm.expanded);
    // 强制刷新测速展示时钟：测速完成/失败后立即反映最新状态（含 stale 重判）。
    this.delayNow = Date.now();
  }

  private filteredGroups(): ProxyGroup[] {
    const keyword = this.keyword.trim().toLowerCase();
    if (keyword.length === 0) return this.groups;
    return this.groups.filter((group: ProxyGroup) => {
      if (group.name.toLowerCase().includes(keyword)) return true;
      return group.all.some((name: string) => name.toLowerCase().includes(keyword));
    });
  }

  private async selectProxy(groupName: string, proxyName: string): Promise<void> {
    try {
      await this.vm.selectProxy(groupName, proxyName);
      this.toast('已选择：' + proxyName);
    } catch (error) {
      // 内核/持久化失败时 selection 未被改动；错误文本已带“切换失败”前缀。
      const message = (error as Error).message;
      this.toast(message.indexOf('切换失败') === 0 ? message : '切换失败：' + message);
    }
  }

  private toast(message: string): void {
    try {
      showClashToast(this.getUIContext(), message);
    } catch (error) {
      console.warn('[ProxyPage] 显示提示失败: ' + (error as Error).message);
    }
  }

  /** 测速展示文本：状态统一由 ProxyViewModel.delayDisplay 归并，页面不重复判 staleness。 */
  delayText(name: string): string {
    const display: DelayDisplay = this.vm.delayDisplay(name, this.delayNow);
    if (display.state === 'fresh') {
      return display.value > 0 ? display.value + 'ms' : '超时';
    }
    if (display.state === 'stale') {
      // 旧结果仍显示数值，但必须标“旧”，不能冒充新测速结果。
      return (display.value > 0 ? display.value + 'ms' : '超时') + '·旧';
    }
    if (display.state === 'timeout') {
      return '超时';
    }
    return '--';
  }

  /** 测速结果着色：只有“新鲜”的结果才用阈值色，旧结果/未知一律弱化。 */
  delayColor(name: string): ResourceColor {
    const display: DelayDisplay = this.vm.delayDisplay(name, this.delayNow);
    if (display.state === 'timeout') return $r('app.color.error');
    if (display.state !== 'fresh') return $r('app.color.text_tertiary');
    if (display.value <= DELAY_GOOD_MS) return $r('app.color.success');
    if (display.value <= DELAY_FAIR_MS) return $r('app.color.warning');
    return $r('app.color.error');
  }

  /** 节点图标（按类型） */
  nodeIcon(type: string): string {
    const map: Record<string, string> = {
      'Shadowsocks': '🛰️',
      'Vmess': '🔮',
      'Vless': '💠',
      'Trojan': '🐴',
      'Hysteria': '🌀',
      'Hysteria2': '🌀',
      'Tuic': '⚡',
      'WireGuard': '🔒',
      'Direct': '🌐',
      'Reject': '🚫'
    };
    return map[type] ?? '📡';
  }

  build() {
    Column({ space: 0 }) {
      // 顶栏：模式切换 + 搜索
      if (isWidePhoneBreakpoint(this.widthBp)) {
        Row({ space: 10 }) {
          this.ModeSelector()
          this.SearchField()
        }.padding({ left: 12, right: 12, top: 12 }).width('100%').alignItems(VerticalAlign.Center)
      } else {
        Column({ space: 8 }) {
          this.ModeSelector()
          this.SearchField()
        }.padding({ left: 12, right: 12, top: 12 }).width('100%')
      }
      Text('点节点右侧数字可单独测速：只测延迟，不代表节点健康')
        .fontSize(11)
        .fontColor($r('app.color.text_tertiary'))
        .padding({ left: 12, right: 12, top: 2, bottom: 2 })
        .width('100%')

      // 代理组列表
      if (this.loading) {
        Column({ space: 10 }) {
          LoadingProgress().width(28).height(28)
          Text('正在加载配置与节点…')
            .fontSize(13)
            .fontColor($r('app.color.text_tertiary'))
        }
        .width('100%')
        .layoutWeight(1)
        .justifyContent(FlexAlign.Center)
      } else if (this.filteredGroups().length === 0) {
        Column() {
          SymbolGlyph(this.hasProfile ? $r('sys.symbol.exclamationmark_circle') : $r('sys.symbol.doc_text'))
            .fontSize(28)
            .fontColor([$r('app.color.text_tertiary')])
          Text(this.emptyMessage())
            .fontSize(13)
            .fontColor($r('app.color.text_tertiary'))
            .margin({ top: 8 })
          if (this.hasProfile && this.error.length > 0) {
            Button('重新加载')
              .height(32)
              .fontSize(12)
              .type(ButtonType.Capsule)
              .margin({ top: 12 })
              .onClick(() => this.refresh())
          }
        }
        .width('100%')
        .layoutWeight(1)
        .justifyContent(FlexAlign.Center)
      } else {
        Scroll() {
          Column({ space: 10 }) {
            ForEach(this.filteredGroups(), (group: ProxyGroup) => {
              this.GroupCard(group)
            }, (g: ProxyGroup) => g.name + ':' + (g.now ?? ''))
          }
          .padding({ left: 12, right: 12, top: 12, bottom: DOCK_BOTTOM_INSET })
          .width('100%')
        }
        .layoutWeight(1)
        .scrollBar(BarState.Off)
        .align(Alignment.Top)
      }
    }
    .width('100%')
    .height('100%')
    .backgroundColor($r('app.color.background'))
  }

  @Builder
  private ModeSelector() {
    Row({ space: isWidePhoneBreakpoint(this.widthBp) ? 4 : 8 }) {
      ForEach(this.modes, (mode: string) => {
        Text(this.modeLabel(mode))
          .fontSize(13)
          .fontColor(this.mode === mode ? Color.White : $r('app.color.text_secondary'))
          .padding({ left: isWidePhoneBreakpoint(this.widthBp) ? 11 : 14,
            right: isWidePhoneBreakpoint(this.widthBp) ? 11 : 14,
            top: 6, bottom: 6 })
          .backgroundColor(this.mode === mode ? $r('app.color.brand') : $r('app.color.button_container_background'))
          .borderRadius(16)
          .onClick(() => { this.vm.setMode(mode); })
      })
    }
  }

  @Builder
  private SearchField() {
    TextInput({ placeholder: $r('app.string.proxy_search'), text: this.keyword })
      .width(isWidePhoneBreakpoint(this.widthBp) ? undefined : '100%')
      .layoutWeight(isWidePhoneBreakpoint(this.widthBp) ? 1 : 0)
      .height(36)
      .fontSize(13)
      .onChange((v: string) => {
        this.vm.keyword = v;
        this.keyword = v;
      })
  }

  emptyMessage(): string {
    if (!this.hasProfile) return '请先在配置页导入并选择配置';
    if (this.error.length > 0) return '配置加载失败：' + this.error;
    return '当前配置中没有代理组';
  }

  /** 模式文案 */
  modeLabel(mode: string): string {
    if (mode === 'rule') return this.getStr('app.string.proxy_mode_rule');
    if (mode === 'global') return this.getStr('app.string.proxy_mode_global');
    return this.getStr('app.string.proxy_mode_direct');
  }

  getStr(key: string): string {
    try {
      return (this.getUIContext().getHostContext() as common.UIAbilityContext)
        .resourceManager.getStringByNameSync(key.split('.').pop() as string);
    } catch (error) {
      console.warn('[ProxyPage] 读取文案失败: ' + (error as Error).message);
      return key;
    }
  }

  /** 代理组卡片 */
  @Builder
  GroupCard(group: ProxyGroup) {
    Column({ space: 0 }) {
      // 组头（点击展开/收起）
      Row() {
        Text(group.icon ?? '📁')
          .fontSize(16)
        Text(group.name)
          .fontSize(14)
          .fontWeight(FontWeight.Medium)
          .margin({ left: 8 })
          .layoutWeight(1)
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
        // 当前选中
        Text(group.now ?? '--')
          .fontSize(11)
          .fontColor($r('app.color.text_secondary'))
          .margin({ right: 8 })
          .maxLines(1)
        // 批量测速：进行中显示转圈（测速 ≠ 健康检查）
        if (this.testingGroup === group.name) {
          Row({ space: 5 }) {
            LoadingProgress().width(14).height(14)
              .color($r('app.color.text_primary'))
            Text($r('app.string.proxy_latency_testing'))
              .fontSize(11)
              .fontColor($r('app.color.text_secondary'))
          }
          .height(26)
          .padding({ left: 10, right: 10 })
          .borderRadius(13)
          .backgroundColor($r('app.color.button_container_background'))
        } else {
          Button($r('app.string.proxy_latency_test'))
            .height(26)
            .fontSize(11)
            .type(ButtonType.Capsule)
            .backgroundColor($r('app.color.button_container_background'))
            .fontColor($r('app.color.text_primary'))
            .onClick(() => { this.vm.testGroup(group); })
        }
        // 展开箭头
        Text(this.expandedNames.includes(group.name) ? '▾' : '▸')
          .fontSize(14)
          .fontColor($r('app.color.text_tertiary'))
          .margin({ left: 6 })
      }
      .width('100%')
      .padding(12)
      .onClick(() => this.vm.toggleGroup(group.name))

      // 成员列表
      if (this.expandedNames.includes(group.name)) {
        ForEach(group.all, (name: string) => {
          this.NodeRow(group, name)
        }, (n: string) => n)
      }
    }
    .width('100%')
    .backgroundColor($r('app.color.container_background'))
    .borderRadius(14)
    .clip(true)
    .alignItems(HorizontalAlign.Start)
  }

  /** 节点行 */
  @Builder
  NodeRow(group: ProxyGroup, name: string) {
    Row({ space: 8 }) {
      Text(this.nodeIcon((this.proxies[name] as Proxy)?.type ?? ''))
        .fontSize(14)
      Text(name)
        .fontSize(13)
        .layoutWeight(1)
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .fontColor((group.now === name) ? $r('app.color.brand') : $r('app.color.text_primary'))
      if (this.testingNames.includes(name)) {
        LoadingProgress().width(14).height(14)
      } else {
        Text(this.delayText(name))
          .fontSize(11)
          .fontColor(this.delayColor(name))
          .onClick(() => { this.vm.testDelay(name); })
      }
      if (group.now === name) {
        SymbolGlyph($r('sys.symbol.checkmark'))
          .fontSize(15)
          .fontColor([$r('app.color.brand')])
      }
    }
    .width('100%')
    .padding({ left: 12, right: 12, top: 9, bottom: 9 })
    .backgroundColor((group.now === name) ? $r('app.color.selected_background') : Color.Transparent)
    .onClick(() => { this.selectProxy(group.name, name); })
  }
}
