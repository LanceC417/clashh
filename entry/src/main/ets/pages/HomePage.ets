import { showClashToast } from '../common/ClashPopup';
// HomePage：首页（仪表盘）
// 品牌与连接 → 流量总览（实时与本月）→ 代理模式与节点。

import { HomeViewModel, HomeState } from '../viewmodel/HomeViewModel';
import { EdgeToEdgeScroll, ScrollInsets } from '../common/EdgeToEdgeScroll';
import { immersiveRootTitle, ROOT_TITLE_HEIGHT } from '../common/ImmersiveDestinationTitle';
import { BreakpointFunction2D } from '../common/breakpoint/BreakPointSystem2D';
import { HomeProxySection } from '../components/HomeProxySection';
import { ProfileMonthlyTrafficSection } from '../components/ProfileMonthlyTrafficCard';
import { common } from '@kit.AbilityKit';
import { backgroundKeeper } from '../service/BackgroundKeeper';
import { recoverVpnIfNeeded } from '../service/VpnRecovery';
import { VpnControlService } from '../service/VpnControlService';
import { refreshAllCards } from '../service/CardStateStore';
import { warmUpCore } from '../service/CoreSession';
import { ProfileRepository } from '../service/ProfileRepository';
import { SessionTrafficState, TrafficSessionService } from '../service/TrafficSessionService';

// 首页内容宽度：窄屏满宽，宽屏居中限宽
const PageWidth = BreakpointFunction2D<string>({
  ['xs']: { ['hsm']: '100%', ['hmd']: '100%', ['hlg']: '100%' },
  ['sm']: { ['hsm']: '100%', ['hmd']: '100%', ['hlg']: '100%' },
  ['wide']: { ['hsm']: '100%', ['hmd']: '100%', ['hlg']: '100%' },
  ['md']: { ['hsm']: '100%', ['hmd']: '100%', ['hlg']: '100%' },
  ['lg']: { ['hsm']: '720vp', ['hmd']: '720vp', ['hlg']: '720vp' },
  ['xl']: { ['hsm']: '840vp', ['hmd']: '840vp', ['hlg']: '840vp' },
});

@Component
export struct HomePage {
  @StorageLink('currentWidthBreakpoint') widthBp: number = 1;
  @StorageLink('currentHeightBreakpoint') heightBp: number = 1;
  @StorageLink('ClashH.foregroundEpoch') @Watch('onForegroundEpoch') foregroundEpoch: number = 0;
  @StorageLink('ClashH.appForeground') @Watch('onAppForegroundChanged') appForeground: boolean = true;
  @StorageLink('ClashH.networkLossEpoch') @Watch('onNetworkLoss') networkLossEpoch: number = 0;
  @Prop @Watch('onActiveChanged') active: boolean = true;
  @State private scrollInsets: ScrollInsets = { top: 0, bottom: 0 };
  private readonly edgeToEdge = new EdgeToEdgeScroll((insets: ScrollInsets): void => { this.scrollInsets = insets; });
  @Prop dockClearance: number = 0;
  private readonly rootTitle: NavigationTitleOptions = immersiveRootTitle();
  /** 跳配置页（无配置 CTA / 订阅行用），由 Index 传入并切换 Tab。 */
  private onGoConfig: () => void = () => {};

  private readonly trafficService: TrafficSessionService = TrafficSessionService.getInstance();
  @State private traffic: SessionTrafficState = this.trafficService.currentState();
  private readonly receiveTraffic: (value: SessionTrafficState) => void = (value: SessionTrafficState): void => {
    this.traffic = value;
  };

  private vm: HomeViewModel = new HomeViewModel();
  /** 普通核对只在后台执行，只有实际重连才占用连接按钮。 */
  private recoveryCheckInFlight: boolean = false;
  @State private reconnecting: boolean = false;
  @State private connectError: string = '';
  private warmUpStarted: boolean = false;
  private lastRecoveryAttempt: number = 0;
  @State state: HomeState = {
    // 首帧还没有任何证据：先显示「状态核对中」，不能假装「未连接」。
    connected: false, connecting: false, checking: true,
    up: 0, down: 0, upTotal: 0, downTotal: 0,
    currentNode: '', currentProfile: '', version: ''
  };

  aboutToAppear(): void {
    this.trafficService.subscribe(this.receiveTraffic);
    this.vm.onStateChange = (s: HomeState) => {
      this.state = {
        connected: s.connected, connecting: this.state.connecting,
        // 未知/核对中必须一路透传：不能把 checking 丢掉后显示成「已连接」或「未连接」。
        checking: s.checking ?? false,
        up: s.up, down: s.down, upTotal: s.upTotal, downTotal: s.downTotal,
        currentNode: s.currentNode, currentProfile: s.currentProfile, version: s.version
      };
    };
    if (this.active && this.appForeground) {
      const context = this.getUIContext().getHostContext() as common.UIAbilityContext;
      this.vm.start(context);
    }
    if (this.appForeground) {
      this.recoverIfNeeded();
      this.warmUpCoreInBackground();
    }
  }

  /**
   * 首页一出现就在后台预热内核（拉扩展 + 连 Socket + 应用配置），
   * 用户点「连接」时就只剩建 TUN 一步。失败无副作用，连接流程会自己重来。
   */
  private warmUpCoreInBackground(): void {
    if (this.warmUpStarted) {
      return;
    }
    this.warmUpStarted = true;
    const context = this.getUIContext().getHostContext() as common.UIAbilityContext;
    void (async (): Promise<void> => {
      try {
        const store = await new ProfileRepository(context).list();
        if (store.current.length > 0) {
          warmUpCore(context, store.current);
        }
      } catch (error) {
        console.warn('[HomePage] 预热读取配置失败: ' + (error as Error).message);
      }
    })();
  }

  onActiveChanged(): void {
    if (this.active && this.appForeground) {
      const context = this.getUIContext().getHostContext() as common.UIAbilityContext;
      this.vm.start(context);
      this.recoverIfNeeded();
      this.refreshWarmUp();
    } else {
      this.vm.stop();
    }
  }

  /**
   * 断开后回到前台时重新预热一次。
   * 一次进程内只预热一次（warmUpCore 内部幂等），断开时会 resetWarmUp，
   * 所以这里可以在每次「重新可见且未连接」时安全地再触发一次。
   */
  private refreshWarmUp(): void {
    if (this.state.connected) {
      return;
    }
    this.warmUpStarted = false;
    this.warmUpCoreInBackground();
  }

  aboutToDisappear(): void {
    this.trafficService.unsubscribe(this.receiveTraffic);
    this.vm.stop();
  }

  onForegroundEpoch(): void {
    if (this.appForeground) {
      this.recoverIfNeeded();
    }
  }

  onAppForegroundChanged(): void {
    if (this.appForeground) {
      if (this.active) {
        const context = this.getUIContext().getHostContext() as common.UIAbilityContext;
        this.vm.start(context);
      }
      this.recoverIfNeeded();
    } else {
      this.vm.stop();
    }
  }

  onNetworkLoss(): void {
    this.recoverIfNeeded();
  }

  /** 回到 App 后先核对系统 VPN，再依据上次用户意图自动恢复。 */
  private async recoverIfNeeded(): Promise<void> {
    if (this.recoveryCheckInFlight || this.state.connecting) {
      return;
    }
    this.recoveryCheckInFlight = true;
    try {
      const context = this.getUIContext().getHostContext() as common.UIAbilityContext;
      await this.vm.refreshNow();
      if (this.state.connected) {
        await backgroundKeeper.start(context);
        return;
      }
      if (Date.now() - this.lastRecoveryAttempt < (this.appForeground ? 5000 : 30000)) {
        return;
      }
      this.lastRecoveryAttempt = Date.now();
      // 与 netLost / continuousTaskCancel / 冷启动共用同一入口：
      // 先推「恢复中…」，恢复失败才让卡片落到「已断开 · 点此恢复」。
      await recoverVpnIfNeeded(context, (running: boolean): void => {
        this.reconnecting = running;
      });
      await this.vm.refreshNow();
    } catch (error) {
      console.error('[HomePage] 自动恢复检查失败: ' + (error as Error).message);
    } finally {
      this.recoveryCheckInFlight = false;
    }
  }

  async onToggleConnect(): Promise<void> {
    if (this.reconnecting || this.state.connecting || VpnControlService.isConnecting()) {
      return;
    }
    if (this.state.connected) {
      await this.stopVpn();
    } else {
      await this.startVpn();
    }
  }

  // 连接/断开的完整流程收敛到 VpnControlService，桌面卡片 call 事件复用同一套语义。
  private async startVpn(automatic: boolean = false): Promise<void> {
    if (!automatic) this.connectError = '';
    this.updateConnecting(true);
    const context = this.getUIContext().getHostContext() as common.UIAbilityContext;
    try {
      await VpnControlService.start(context, automatic);
      await this.vm.refreshNow();
    } catch (e) {
      if (!automatic) {
        const detail: string = ((e as Error).message || '请重试').split('\n')[0].trim().substring(0, 100);
        this.connectError = '连接失败：' + detail;
        this.toast(this.connectError);
      } else {
        console.error('[HomePage] 自动恢复失败: ' + (e as Error).message);
      }
      // 失败后立刻对齐一次：checking 必须结束，不能停在「连接中/核对中」。
      await this.vm.refreshNow();
    } finally {
      this.updateConnecting(false);
      void refreshAllCards(context, false);
    }
  }

  private async stopVpn(): Promise<void> {
    this.updateConnecting(true);
    const context = this.getUIContext().getHostContext() as common.UIAbilityContext;
    try {
      const result = await VpnControlService.stop(context);
      if (result.confirmed) {
        this.vm.confirmStopped();
      } else {
        // The system has not yet confirmed teardown; don't flash a false state.
        await this.vm.refreshNow();
      }
      result.warnings.forEach((warning: string) => this.toast(warning));
    } catch (e) {
      this.toast((e as Error).message);
    } finally {
      this.updateConnecting(false);
      void refreshAllCards(context, false);
    }
  }

  private updateConnecting(connecting: boolean): void {
    this.state = {
      connected: this.state.connected,
      connecting, checking: this.state.checking,
      up: this.state.up,
      down: this.state.down,
      upTotal: this.state.upTotal,
      downTotal: this.state.downTotal,
      currentNode: this.state.currentNode,
      currentProfile: this.state.currentProfile,
      version: this.state.version
    };
  }

  /** 状态行优先级：连接中 > 证据未知 > 已连接 > 未连接。 */
  private connectionStatus(): ResourceStr {
    if (this.state.connecting || this.reconnecting) {
      return $r('app.string.home_connecting');
    }
    if (this.state.checking) {
      return $r('app.string.home_checking');
    }
    return this.state.connected ? '已连接' : '未连接';
  }

  private toast(message: string): void {
    try {
      showClashToast(this.getUIContext(), message);
    } catch (error) {
      console.warn('[HomePage] 显示提示失败: ' + (error as Error).message);
    }
  }

  formatSpeed(b: number): string {
    if (b < 1024) return b.toFixed(0) + ' B/s';
    if (b < 1024 * 1024) return (b / 1024).toFixed(1) + ' KB/s';
    if (b < 1024 * 1024 * 1024) return (b / 1024 / 1024).toFixed(1) + ' MB/s';
    return (b / 1024 / 1024 / 1024).toFixed(2) + ' GB/s';
  }

  formatBytes(b: number): string {
    if (b < 1024) return b.toFixed(0) + ' B';
    if (b < 1024 * 1024) return (b / 1024).toFixed(1) + ' KB';
    if (b < 1024 * 1024 * 1024) return (b / 1024 / 1024).toFixed(1) + ' MB';
    return (b / 1024 / 1024 / 1024).toFixed(2) + ' GB';
  }

  @Builder
  private BrandTitle() {
    Row() {
      Column({ space: 4 }) {
        Text('ClashH').fontSize(22).fontWeight(FontWeight.Bold).fontColor($r('app.color.text_primary'))
        Text(this.state.currentProfile || $r('app.string.home_no_profile')).fontSize(13)
          .fontColor($r('app.color.text_secondary')).maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
      }.alignItems(HorizontalAlign.Start).layoutWeight(1)
      Image($r('app.media.box_cat_round')).width(44).height(44).borderRadius(22)
    }
    .width(PageWidth(this.widthBp, this.heightBp)).constraintSize({ maxWidth: 840 })
    .padding({ left: 16, right: 16 })
    .height(ROOT_TITLE_HEIGHT)
    .alignItems(VerticalAlign.Center)
  }

  build() {
    Navigation() {
      this.HomeRoot()
    }
    .mode(NavigationMode.Stack)
    .title({ builder: this.BrandTitle, height: ROOT_TITLE_HEIGHT }, this.rootTitle)
    .titleMode(NavigationTitleMode.Mini)
    .hideBackButton(true)
    .hideToolBar(true)
    .width('100%').height('100%')
    .backgroundColor($r('app.color.background'))
  }

  @Builder
  private HomeRoot() {
    Stack({ alignContent: Alignment.Top }) {
      Scroll() {
        Column({ space: 12 }) {
          // 连接控制卡片（按钮 + 状态）
          Row() {
            Column({ space: 4 }) {
              Text(this.state.connected ? (this.state.currentNode || '已连接') :
                (this.state.currentProfile || $r('app.string.home_no_profile'))).fontSize(15).fontWeight(FontWeight.Medium).fontColor($r('app.color.text_primary')).maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
              Text(this.connectionStatus()).fontSize(11).fontColor($r('app.color.text_secondary'))
              if (!this.state.connected && !this.state.connecting && this.connectError.length > 0) {
                Text(this.connectError).fontSize(11).fontColor($r('app.color.error'))
                  .maxLines(3).textOverflow({ overflow: TextOverflow.Ellipsis })
              }
            }.layoutWeight(1).alignItems(HorizontalAlign.Start).justifyContent(FlexAlign.Center)
            Button((this.state.connecting || this.reconnecting) ? $r('app.string.home_connecting') :
              (this.state.connected ? $r('app.string.home_disconnect') : $r('app.string.home_connect')))
              .type(ButtonType.Capsule).height(36).fontSize(14).fontWeight(FontWeight.Medium)
              .backgroundColor(this.state.connected ? $r('app.color.error') : $r('app.color.brand'))
              .fontColor(Color.White).padding({ left: 20, right: 20 })
              .enabled(!this.state.connecting && !this.reconnecting)
              .onClick(() => this.onToggleConnect())
          }
          .padding(16).width('100%').borderRadius(16)
          .backgroundColor($r('app.color.container_background'))
          .alignItems(VerticalAlign.Center)

          this.TrafficCard()

          HomeProxySection({
            active: this.active && this.appForeground,
            currentProfile: this.state.currentProfile,
            onGoConfig: () => this.onGoConfig()
          })

        }
        .padding({ left: 16, right: 16, top: ROOT_TITLE_HEIGHT + this.scrollInsets.top + 8,
          bottom: this.dockClearance + this.scrollInsets.bottom })
        .width(PageWidth(this.widthBp, this.heightBp))
        .constraintSize({ maxWidth: 840 })
      }
      .width(LayoutPolicy.matchParent).height(LayoutPolicy.matchParent)
      .backgroundColor($r('app.color.background'))
      // 扩展滚动视口本身，而非仅扩展背景绘制。首尾留白属于可滚动内容。
      .ignoreLayoutSafeArea([LayoutSafeAreaType.SYSTEM], [LayoutSafeAreaEdge.TOP, LayoutSafeAreaEdge.BOTTOM])
      .align(Alignment.Top).scrollBar(BarState.Off)
      .clipContent(ContentClipMode.BOUNDARY)
      .onAreaChange((_: Area, area: Area) => { this.edgeToEdge.measureScroll(area); })
    }
    .width('100%').height('100%')
    .onAreaChange((_: Area, area: Area) => { this.edgeToEdge.measureSafe(area); })
  }

  @Builder
  private TrafficCard() {
    Column({ space: 10 }) {
      Row({ space: 4 }) {
        Text($r('app.string.home_traffic'))
          .fontSize(17).fontWeight(FontWeight.Medium).fontColor($r('app.color.text_primary')).layoutWeight(1)
        // 资源对象不能直接和字符串拼接（会变成 [object Object]），标题与数值分开渲染。
        Text($r('app.string.home_session_total'))
          .fontSize(11).fontColor($r('app.color.text_secondary'))
          .maxLines(1)
        Text(this.formatBytes(this.state.connected && this.traffic.connected ? this.traffic.sessionUp + this.traffic.sessionDown : 0))
          .fontSize(11).fontColor($r('app.color.text_secondary'))
          .maxLines(1)
      }.width('100%').alignItems(VerticalAlign.Center)
      Row() {
        Column({ space: 4 }) {
          Text(this.formatSpeed(this.state.connected ? this.traffic.up : 0))
            .fontSize(20)
            .fontWeight(FontWeight.Bold)
            .fontColor($r('app.color.speed_up_icon'))
            .maxLines(1)
          Text($r('app.string.home_upload'))
            .fontSize(11).fontColor($r('app.color.text_secondary'))
        }.layoutWeight(1).alignItems(HorizontalAlign.Start)
        Column({ space: 4 }) {
          Text(this.formatSpeed(this.state.connected ? this.traffic.down : 0))
            .fontSize(20)
            .fontWeight(FontWeight.Bold)
            .fontColor($r('app.color.speed_down_icon'))
            .maxLines(1)
          Text($r('app.string.home_download'))
            .fontSize(11).fontColor($r('app.color.text_secondary'))
        }.layoutWeight(1).alignItems(HorizontalAlign.Start)
      }.width('100%')
      Divider().color($r('app.color.divider')).strokeWidth(1).margin({ top: 4, bottom: 4 })
      ProfileMonthlyTrafficSection({
        active: this.active && this.appForeground,
        month: this.traffic.trafficMonth,
        monthly: this.traffic.monthlyTraffic,
        gaps: this.traffic.monthlyGaps
      })
    }
    .padding(16)
    .width('100%')
    .backgroundColor($r('app.color.container_background'))
    .borderRadius(16)
    .alignItems(HorizontalAlign.Start)
  }
}
