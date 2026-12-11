import { showClashToast } from '../common/ClashPopup';
// HomeProxySection：首页代理区
// 复用 ProxyViewModel（与原代理页同一套逻辑，不另起状态）：
// 模式切换（规则、全局、直连等宽）、当前订阅、代理组/选中节点、延迟动作。
// 页面打开只刷新列表，不自动全量测速；延迟分 loading/新鲜/陈旧/不可用/超时四态展示。
// 不使用 blur/不透明垫底冒充玻璃，仅用 container_background 卡片；无自建 timer 轮询。

import { ProxyViewModel } from '../viewmodel/ProxyViewModel';
import { ProxyGroup, Proxy } from 'proxy_core';
import { common } from '@kit.AbilityKit';

// 内核 history 样本超过该时长即视为陈旧（ms）。
const STALE_AFTER_MS = 5 * 60 * 1000;
// 延迟着色阈值（ms），与原代理页保持一致。
const DELAY_GOOD_MS = 280;
const DELAY_FAIR_MS = 660;

@Component
export struct HomeProxySection {
  @Prop @Watch('onActiveChanged') active: boolean = false;
  /** 当前订阅名（由首页 HomeViewModel 提供，本组件不再另读仓库）。 */
  @Prop currentProfile: string = '';
  /** 无配置 CTA / 订阅行点击：跳配置页，由 Index 传入并切换 Tab。 */
  private onGoConfig: () => void = () => {};

  private vm: ProxyViewModel = new ProxyViewModel();
  /** 内层按钮点击时刻（ClickEvent 无 stopPropagation，用时间窗抑制行冒泡）。 */
  private lastInnerClick: number = 0;

  private markInnerClick(): void {
    this.lastInnerClick = Date.now();
  }

  private rowToggle(name: string): void {
    if (Date.now() - this.lastInnerClick < 350) {
      return;
    }
    this.vm.toggleGroup(name);
  }

  private nodeSelect(group: string, name: string): void {
    if (Date.now() - this.lastInnerClick < 350) {
      return;
    }
    this.selectProxy(group, name);
  }
  private modes: string[] = ['rule', 'global', 'direct'];

  @State loading: boolean = false;
  @State waitingForCore: boolean = false;
  @State error: string = '';
  @State hasProfile: boolean = false;
  @State groups: ProxyGroup[] = [];
  @State proxies: Record<string, Proxy> = {};
  /** 本次会话最近一次测速结果，测速结束时立即生效，不等内核 history。 */
  @State delays: Record<string, number> = {};
  @State mode: string = 'rule';
  @State testingNames: string[] = [];
  @State testingGroup: string = '';
  @State expandedNames: string[] = [];

  aboutToAppear(): void {
    this.vm.onChange = () => {
      this.syncViewState();
    };
    if (this.active) {
      this.refresh();
    }
  }

  onActiveChanged(): void {
    if (this.active) {
      this.refresh();
    } else {
      // 离开首页就停止测速轮询，回来时由 refresh 重新对齐。
      this.vm.stopPolling();
    }
  }

  aboutToDisappear(): void {
    this.vm.stopPolling();
  }

  private refresh(): void {
    const context = this.getUIContext().getHostContext() as common.UIAbilityContext;
    // 已有代理列表时静默刷新：切回本页不闪 loading，后台更新数据。
    this.vm.refresh(context, this.vm.groups.length > 0);
  }

  private retry(): void {
    const context = this.getUIContext().getHostContext() as common.UIAbilityContext;
    this.vm.refresh(context, false);
  }

  private syncViewState(): void {
    this.loading = this.vm.loading;
    this.error = this.vm.error;
    this.waitingForCore = this.vm.waitingForCore;
    this.hasProfile = this.vm.hasProfile;
    this.groups = Array.from(this.vm.groups);
    this.proxies = this.vm.proxies;
    // 必须拷贝成新对象：@State 只有引用变化才会触发重建。
    this.delays = this.copyDelays(this.vm.delays);
    this.mode = this.vm.mode;
    this.testingNames = Array.from(this.vm.testing);
    this.testingGroup = this.vm.testingGroup;
    this.expandedNames = Array.from(this.vm.expanded);
    // 首次加载保持 VM 的空集合；后续刷新只同步用户自己的展开选择。
  }

  private copyDelays(source: Record<string, number>): Record<string, number> {
    const copy: Record<string, number> = {};
    const keys = Object.keys(source);
    for (let i = 0; i < keys.length; i++) {
      copy[keys[i]] = source[keys[i]];
    }
    return copy;
  }

  private async selectProxy(groupName: string, proxyName: string): Promise<void> {
    try {
      await this.vm.selectProxy(groupName, proxyName);
      this.toast('已选择：' + proxyName);
    } catch (error) {
      this.toast('切换失败：' + (error as Error).message);
    }
  }

  private toast(message: string): void {
    try {
      showClashToast(this.getUIContext(), message);
    } catch (error) {
      console.warn('[HomeProxySection] 显示提示失败: ' + (error as Error).message);
    }
  }

  /**
   * 延迟四态：testing（测速中）/ fresh（新鲜）/ stale（陈旧）/ unknown（不可用，从未测过）
   * / timeout（超时，含内核失败样本 delay=0 与本地 -1）。
   * 本地本次会话测速结果一律视为新鲜；只有内核 history 才可能陈旧。
   */
  delayState(name: string): string {
    if (this.testingNames.includes(name)) {
      return 'testing';
    }
    const local = this.delays[name];
    if (typeof local === 'number') {
      return local <= 0 ? 'timeout' : 'fresh';
    }
    const p = this.proxies[name];
    if (!p || !p.history || p.history.length === 0) {
      return 'unknown';
    }
    const last = p.history[p.history.length - 1];
    if (last.delay <= 0) {
      return 'timeout';
    }
    return (Date.now() - last.time > STALE_AFTER_MS) ? 'stale' : 'fresh';
  }

  /** 延迟显示文本：优先用最近一次测速结果，其次回落到内核 history。 */
  delayText(name: string): string {
    const state = this.delayState(name);
    if (state === 'unknown') {
      return '--';
    }
    if (state === 'timeout') {
      return this.getStr('app.string.home_delay_timeout');
    }
    const value = this.delayValue(name) as number;
    if (state === 'stale') {
      return value + 'ms' + this.getStr('app.string.home_delay_stale');
    }
    return value + 'ms';
  }

  /** 取节点延迟毫秒数：本地测速结果优先，内核 history 作为冷启动时的来源。 */
  private delayValue(name: string): number | undefined {
    const local = this.delays[name];
    if (typeof local === 'number' && local > 0) {
      return local;
    }
    const p = this.proxies[name];
    if (!p || !p.history || p.history.length === 0) {
      return undefined;
    }
    return p.history[p.history.length - 1].delay;
  }

  /** 节点图标（按类型，与原代理页一致）。 */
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

  /** 模式文案（复用代理页文案资源）。 */
  modeLabel(mode: string): string {
    if (mode === 'rule') {
      return this.getStr('app.string.proxy_mode_rule');
    }
    if (mode === 'global') {
      return this.getStr('app.string.proxy_mode_global');
    }
    return this.getStr('app.string.proxy_mode_direct');
  }

  /**
   * 模式注解：规则模式下各组独立选择（组头显示的是该组的选中，而非全局出口）；
   * 全局模式下突出出口节点；直连模式下流量不经过代理。
   */
  modeHint(): Resource {
    if (this.mode === 'global') {
      return $r('app.string.home_mode_hint_global');
    }
    if (this.mode === 'direct') {
      return $r('app.string.home_mode_hint_direct');
    }
    return $r('app.string.home_mode_hint_rule');
  }

  getStr(key: string): string {
    try {
      return (this.getUIContext().getHostContext() as common.UIAbilityContext)
        .resourceManager.getStringByNameSync(key.split('.').pop() as string);
    } catch (error) {
      console.warn('[HomeProxySection] 读取文案失败: ' + (error as Error).message);
      return key;
    }
  }

  build() {
    Column({ space: 10 }) {
      this.ModeRow()

      Column() {
        Text(this.modeHint())
          .fontSize(11)
          .fontColor($r('app.color.text_secondary'))
          .width('100%')
          .padding({ left: 16, right: 16, top: 14 })

        // 当前订阅行，点击跳配置页管理。
        Row({ space: 8 }) {
          Text($r('app.string.home_profile'))
            .fontSize(12)
            .fontColor($r('app.color.text_secondary'))
          Text(this.currentProfile || $r('app.string.home_no_profile'))
            .fontSize(13)
            .layoutWeight(1)
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .fontColor($r('app.color.text_secondary'))
          SymbolGlyph($r('sys.symbol.chevron_right'))
            .fontSize(14)
            .fontColor([$r('app.color.text_secondary')])
        }
        .width('100%').padding({ left: 16, right: 16, top: 8, bottom: 12 })
        .onClick(() => this.onGoConfig())

        Divider().color($r('app.color.divider')).strokeWidth(1)
        if (this.loading) {
          Row({ space: 10 }) {
            LoadingProgress().width(20).height(20)
            Text($r('app.string.home_proxy_loading'))
              .fontSize(13)
              .fontColor($r('app.color.text_secondary'))
          }
          .padding(16)
          .width('100%')
          .justifyContent(FlexAlign.Center)
        } else if (this.groups.length === 0 && (this.waitingForCore || this.error.length > 0)) {
          Column({ space: 10 }) {
            Text(this.waitingForCore ? $r('app.string.home_proxy_waiting') : $r('app.string.home_proxy_load_failed'))
              .fontSize(13)
              .fontColor($r('app.color.text_secondary'))
              .textAlign(TextAlign.Center)
            Button($r('app.string.home_proxy_retry'))
              .height(32)
              .fontSize(12)
              .type(ButtonType.Capsule)
              .onClick(() => this.retry())
          }
          .padding(16)
          .width('100%')
          .alignItems(HorizontalAlign.Center)
        } else if (!this.hasProfile) {
          Column({ space: 10 }) {
            Text($r('app.string.home_no_profile'))
              .fontSize(13)
              .fontColor($r('app.color.text_secondary'))
            Button($r('app.string.home_go_config'))
              .height(34)
              .fontSize(13)
              .type(ButtonType.Capsule)
              .onClick(() => this.onGoConfig())
          }
          .padding(16)
          .width('100%')
          .alignItems(HorizontalAlign.Center)
        } else if (this.groups.length === 0) {
          Column({ space: 10 }) {
            Text($r('app.string.home_proxy_empty'))
              .fontSize(13)
              .fontColor($r('app.color.text_secondary'))
          }
          .padding(16)
          .width('100%')
          .alignItems(HorizontalAlign.Center)
        } else {
          ForEach(this.groups, (group: ProxyGroup, index: number) => {
            if (index > 0) {
              Divider().color($r('app.color.divider')).strokeWidth(1)
            }
            this.GroupRows(group)
          }, (g: ProxyGroup) => `${g.name}:${g.now ?? ''}:${g.all.join('\u0001')}`)
        }
      }
      .width('100%')
      .backgroundColor($r('app.color.container_background'))
      .borderRadius(16)
      .clip(true)
    }
    .width('100%')
    .alignItems(HorizontalAlign.Start)
  }

  @Builder
  private ModeRow() {
    Row({ space: 10 }) {
      ForEach(this.modes, (mode: string) => {
        Button(this.modeLabel(mode), { type: ButtonType.Normal })
          .layoutWeight(1)
          .height(48)
          .borderRadius(14)
          .fontSize(15)
          .fontWeight(FontWeight.Medium)
          .fontColor(this.mode === mode ? Color.White : $r('app.color.text_primary'))
          .backgroundColor(this.mode === mode ? $r('app.color.brand') : $r('app.color.container_background'))
          .accessibilityChecked(this.mode === mode)
          .onClick(() => { this.vm.setMode(mode); })
      }, (m: string) => m)
    }
    .width('100%')
    .alignItems(VerticalAlign.Center)
  }

  /** 代理组卡片（与原代理页同构：组头展开/收起 + 单测组 + 成员行）。 */
  @Builder
  GroupRows(group: ProxyGroup) {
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
        // 当前选中：规则模式下为该组的选中，非全局出口。
        Text(group.now ?? '--')
          .fontSize(11)
          .fontColor($r('app.color.text_secondary'))
          .margin({ right: 8 })
          .constraintSize({ maxWidth: '28%' })
          .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
        // 测速按钮：批量测速进行中时显示转圈（内层点击不触发组展开）。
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
          .onClick(() => {
            this.markInnerClick();
          })
        } else {
          Button($r('app.string.proxy_latency_test'))
            .height(26)
            .fontSize(11)
            .type(ButtonType.Capsule)
            .backgroundColor($r('app.color.button_container_background'))
            .fontColor($r('app.color.text_primary'))
            .onClick(() => {
              this.markInnerClick();
              this.vm.testGroup(group);
            })
        }
        // 展开箭头
        Text(this.expandedNames.includes(group.name) ? '▾' : '▸')
          .fontSize(14)
          .fontColor($r('app.color.text_secondary'))
          .margin({ left: 6 })
      }
      .width('100%')
      .padding(12)
      .onClick(() => this.rowToggle(group.name))

      // 成员列表
      if (this.expandedNames.includes(group.name)) {
        ForEach(group.all, (name: string) => {
          this.NodeRow(group, name)
        }, (n: string) => n)
      }
    }
    .width('100%')
    .alignItems(HorizontalAlign.Start)
  }

  /** 节点行：点行切换节点；点延迟只测该单个节点（不触发切换）。 */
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
      if (this.delayState(name) === 'testing') {
        LoadingProgress().width(14).height(14)
      } else {
        Text(this.delayText(name))
          .fontSize(11)
          .fontColor(this.delayColor(name))
          .onClick(() => {
            this.markInnerClick();
            this.vm.testDelay(name);
          })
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
    .onClick(() => {
      this.nodeSelect(group.name, name);
    })
  }

  /** 延迟颜色：不可用灰 / 超时红 / 陈旧弱化 / 新鲜按阈值绿黄红。 */
  delayColor(name: string): ResourceColor {
    const state = this.delayState(name);
    if (state === 'unknown' || state === 'stale') {
      return $r('app.color.text_secondary');
    }
    if (state === 'timeout') {
      return $r('app.color.error');
    }
    const delay = this.delayValue(name);
    if (delay === undefined) {
      return $r('app.color.text_secondary');
    }
    if (delay <= DELAY_GOOD_MS) {
      return $r('app.color.success');
    }
    if (delay <= DELAY_FAIR_MS) {
      return $r('app.color.warning');
    }
    return $r('app.color.error');
  }
}
