import { DESKTOP_DEVICE } from '../common/DesktopDevice';
// Render only authoritative VPN session totals. Detailed ledger dimensions remain internal.
import { immersiveDestinationTitle } from '../common/ImmersiveDestinationTitle';
import { TrafficViewModel, TrafficPageState } from '../viewmodel/TrafficViewModel';
import { common } from '@kit.AbilityKit';

@Component
struct TrafficCard {
  @BuilderParam content: () => void;

  build() {
    Column() {
      this.content();
    }.width('100%').padding(12).backgroundColor($r('sys.color.comp_background_primary')).borderRadius(10);
  }
}

@Component
export struct TrafficPage {
  private destinationTitle: NavigationTitleOptions = immersiveDestinationTitle();
  private vm: TrafficViewModel = new TrafficViewModel();
  @StorageLink('ClashH.appForeground') @Watch('syncVisibility') appForeground: boolean = true;
  private pageShown: boolean = false;
  @State state: TrafficPageState = {
    connected: false, sessionId: '',
    up: 0, down: 0, sessionUp: 0, sessionDown: 0,
    byEgress: [], byRule: [],
    residualUp: 0, residualDown: 0,
    activeFlows: 0, closedFlows: 0,
    appAttributionAvailable: false,
    appAttributionReason: '',
    attributedUp: 0, attributedDown: 0,
    unattributedUp: 0, unattributedDown: 0
  };

  aboutToAppear(): void {
    this.vm.onStateChange = (s: TrafficPageState) => {
      this.state = s;
    };
  }

  private setPageShown(shown: boolean): void {
    this.pageShown = shown;
    this.syncVisibility();
  }

  syncVisibility(): void {
    if (this.pageShown && this.appForeground) {
      this.vm.start(this.getUIContext().getHostContext() as common.UIAbilityContext);
    } else {
      this.vm.stop();
    }
  }

  aboutToDisappear(): void {
    this.setPageShown(false);
  }

  formatBytes(b: number): string {
    if (b < 1024) {
      return `${b} B`;
    }
    if (b < 1024 * 1024) {
      return `${(b / 1024).toFixed(1)} KB`;
    }
    if (b < 1024 * 1024 * 1024) {
      return `${(b / 1024 / 1024).toFixed(1)} MB`;
    }
    return `${(b / 1024 / 1024 / 1024).toFixed(2)} GB`;
  }

  @Builder
  private directionTotal(label: Resource, bytes: number, color: ResourceColor) {
    Column({ space: 4 }) {
      Text(label).fontSize(13).fontColor($r('sys.color.font_tertiary'))
      Text(this.formatBytes(bytes)).fontSize(18).fontWeight(FontWeight.Medium).fontColor(color)
    }.layoutWeight(1).alignItems(HorizontalAlign.Start)
  }

  build() {
    NavDestination() {
      if (!this.state.connected) {
        Column() {
          Text($r('app.string.traffic_connect_hint')).fontSize(14).fontColor($r('sys.color.font_tertiary'))
            .textAlign(TextAlign.Center)
        }.width('100%').layoutWeight(1).justifyContent(FlexAlign.Center)
          .padding({ left: 18, right: 18 })
      } else {
        Scroll() {
          Column() {
            TrafficCard() {
              Column({ space: 6 }) {
                Text($r('app.string.traffic_session_total'))
                  .fontSize(14).fontWeight(FontWeight.Medium).fontColor($r('sys.color.font_tertiary'))
                Text(this.formatBytes(this.state.sessionUp + this.state.sessionDown))
                  .fontSize(30).fontWeight(FontWeight.Bold).maxLines(1).minFontSize(20)
              }.width('100%').alignItems(HorizontalAlign.Start)
              Row({ space: 16 }) {
                this.directionTotal($r('app.string.home_upload'), this.state.sessionUp, $r('app.color.speed_up_icon'))
                this.directionTotal($r('app.string.home_download'), this.state.sessionDown, $r('app.color.speed_down_icon'))
              }.width('100%').margin({ top: 18 })
            }
          }.width('100%').padding({ left: 12, right: 12, top: 12, bottom: 24 })
        }.width('100%').layoutWeight(1).scrollBar(DESKTOP_DEVICE ? BarState.Auto : BarState.Off)
      }
    }
    .onShown(() => this.setPageShown(true))
    .onHidden(() => this.setPageShown(false))
    .title($r('app.string.traffic_page_title'), this.destinationTitle)
    .hideBackButton(false)
    .width('100%').height('100%').backgroundColor($r('sys.color.background_secondary'))
  }
}
