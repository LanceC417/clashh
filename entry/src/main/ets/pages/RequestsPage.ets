import { showClashToast } from '../common/ClashPopup';
// RequestsPage：展示内核记录的最近连接请求。
//
// 数据流约定（与内核 hub.go 的 maxRequestList=1000 对齐）：
// - 只在用户进入页面 / 点击“刷新”时按需拉取，不做定时轮询，也不在 build 或
//   任意状态变化时拉取，避免高频 RPC 和界面抖动；
// - 清空只能由用户显式点击“清空记录”触发，刷新/进入页面绝不调用 ClearRequestList；
// - 拉取失败/短错必须保留上次列表并提示错误，不能把列表清空后显示成“无记录”；
// - 客户端按 100 条分页展示，超出时点“加载更多”；内核自身只保留最新 1000 条。

import { immersiveDestinationTitle } from '../common/ImmersiveDestinationTitle';
import { ClashClient, ClashClientState, ConnectionInfo, RpcMethod } from 'proxy_core';
import { REQUEST_HISTORY_KERNEL_LIMIT, RequestHistoryStore } from '../viewmodel/ProxyViewModel';

@Component
export struct RequestsPage {
  private destinationTitle: NavigationTitleOptions = immersiveDestinationTitle();
  private client: ClashClient = ClashClient.getInstance();
  private store: RequestHistoryStore = new RequestHistoryStore();
  @State items: ConnectionInfo[] = [];
  @State total: number = 0;
  @State visible: number = 0;
  @State loaded: boolean = false;
  @State loading: boolean = false;
  @State stale: boolean = false;
  @State error: string = '';
  @State hasMore: boolean = false;
  @State kernelConnected: boolean = false;
  @State lastSuccessAt: number = 0;

  aboutToAppear(): void {
    // 用户进入页面 → 按需拉取一次；页面内没有任何自动轮询。
    this.load();
  }

  private syncFromStore(): void {
    this.items = this.store.visibleRecords();
    this.total = this.store.state.total;
    this.visible = this.store.state.visible;
    this.loaded = this.store.state.loaded;
    this.loading = this.store.state.loading;
    this.stale = this.store.state.stale;
    this.error = this.store.state.error;
    this.hasMore = this.store.hasMore();
    this.lastSuccessAt = this.store.state.lastSuccessAt;
  }

  /** 只在用户进入页面或点击刷新时调用。 */
  async load(): Promise<void> {
    this.kernelConnected = this.client.getState() === ClashClientState.Connected;
    if (!this.kernelConnected) {
      // 内核未连接不是“没有记录”：保留已有列表，只提示当前读不到。
      this.store.failLoad('内核未连接');
      this.syncFromStore();
      return;
    }
    if (!this.store.beginLoad()) {
      return;
    }
    this.syncFromStore();
    try {
      const raw = await this.client.request(RpcMethod.GetRequestList);
      this.store.applyLoad(raw, Date.now());
    } catch (error) {
      // 超时/短错不得把列表当成“无记录”展示：保留上次数据并显示错误。
      this.store.failLoad('读取请求记录失败: ' + (error as Error).message);
    }
    this.syncFromStore();
  }

  /** 只有用户点击“清空记录”才会走到这里。 */
  async clear(): Promise<void> {
    this.kernelConnected = this.client.getState() === ClashClientState.Connected;
    if (!this.kernelConnected) {
      this.toast('内核未连接，无法清空');
      return;
    }
    try {
      await this.client.request(RpcMethod.ClearRequestList);
      this.store.markCleared(Date.now());
      this.syncFromStore();
      this.toast('已清空内核请求记录');
    } catch (error) {
      const message = '清空失败: ' + (error as Error).message;
      this.store.failLoad(message);
      this.syncFromStore();
      this.toast(message);
    }
  }

  private showMore(): void {
    this.store.showMore();
    this.syncFromStore();
  }

  private toast(message: string): void {
    try {
      showClashToast(this.getUIContext(), message);
    } catch (error) {
      console.warn('[RequestsPage] 显示提示失败: ' + (error as Error).message);
    }
  }

  private lastSuccessText(): string {
    if (this.lastSuccessAt <= 0) {
      return '';
    }
    const date = new Date(this.lastSuccessAt);
    const pad = (value: number): string => value < 10 ? '0' + value : String(value);
    return '最近成功 ' + pad(date.getHours()) + ':' + pad(date.getMinutes()) + ':' + pad(date.getSeconds());
  }

  host(item: ConnectionInfo): string {
    return item.metadata.host || item.metadata.sniffHost || item.metadata.destinationIP || '--';
  }

  chain(item: ConnectionInfo): string {
    return item.chains.length > 0 ? item.chains.join(' → ') : 'DIRECT';
  }

  startTime(item: ConnectionInfo): string {
    return item.start.length >= 19 ? item.start.substring(11, 19) : item.start;
  }

  networkColor(network: string): ResourceColor {
    return network.toLowerCase() === 'tcp' ? $r('app.color.success') : $r('app.color.warning');
  }

  build() {
    NavDestination() {
      Column() {
        // 顶部操作栏：统计 + 刷新 + 清空。清空按钮只在内核已连接且有记录时可点。
        Row({ space: 6 }) {
          Column({ space: 2 }) {
            Text(this.total > 0 ? '共 ' + this.total + ' 条' : '请求记录')
              .fontSize(13).fontWeight(FontWeight.Medium)
              .fontColor($r('app.color.text_primary'))
            Text('内核最多保留最近 ' + REQUEST_HISTORY_KERNEL_LIMIT + ' 条' +
              (this.stale ? ' · 当前显示上次结果' : ''))
              .fontSize(11).fontColor($r('app.color.text_tertiary'))
          }.layoutWeight(1).alignItems(HorizontalAlign.Start)
          Button(this.loading ? '刷新中…' : '刷新', { type: ButtonType.Normal })
            .buttonStyle(ButtonStyleMode.TEXTUAL).height(40).fontSize(12)
            .enabled(!this.loading)
            .onClick(() => { this.load(); })
          Button('清空记录', { type: ButtonType.Normal })
            .buttonStyle(ButtonStyleMode.TEXTUAL).height(40).fontSize(12)
            .enabled(!this.loading && this.kernelConnected && this.total > 0)
            .onClick(() => { this.clear(); })
        }
        .width('100%').padding({ left: 12, right: 12, top: 6, bottom: 6 })

        if (this.error.length > 0) {
          this.ErrorBanner()
        }

        if (this.items.length === 0) {
          Column({ space: 8 }) {
            if (this.loading) {
              LoadingProgress().width(26).height(26)
                .color($r('app.color.text_primary'))
              Text('正在读取请求记录…').fontSize(13).fontColor($r('app.color.text_tertiary'))
            } else if (this.error.length > 0) {
              Text(this.kernelConnected ? '读取失败，可点击“刷新”重试' : '内核未连接，无法读取请求记录')
                .fontSize(13).fontColor($r('app.color.text_secondary'))
              if (this.lastSuccessAt > 0) {
                Text(this.lastSuccessText() + '（当前显示上次结果）')
                  .fontSize(11).fontColor($r('app.color.text_tertiary'))
              }
            } else {
              Text(this.loaded ? '暂无请求记录' : '暂无数据')
                .fontSize(14).fontColor($r('app.color.text_tertiary'))
            }
          }.width('100%').layoutWeight(1).justifyContent(FlexAlign.Center)
        } else {
          List({ space: 4 }) {
            ForEach(this.items, (item: ConnectionInfo) => {
              ListItem() {
                Column({ space: 4 }) {
                  Row() {
                    Text(item.metadata.network.toUpperCase()).fontSize(11)
                      .fontColor(this.networkColor(item.metadata.network)).fontWeight(FontWeight.Bold).width(48)
                    Text(item.rule || 'MATCH').fontSize(11).fontColor($r('app.color.text_tertiary')).layoutWeight(1)
                    Text(this.chain(item)).fontSize(11).fontColor($r('app.color.brand')).maxLines(1)
                    Text(this.startTime(item)).fontSize(11).fontColor($r('app.color.text_tertiary')).margin({ left: 8 })
                  }.width('100%')
                  Text(this.host(item)).fontSize(12).fontColor($r('app.color.text_primary')).maxLines(1)
                    .textOverflow({ overflow: TextOverflow.Ellipsis })
                }.padding(10).width('100%').backgroundColor($r('app.color.container_background')).borderRadius(8)
              }
            }, (item: ConnectionInfo, index: number) => 'request-' + index)
            if (this.hasMore) {
              ListItem() {
                Button('加载更多（已显示 ' + this.visible + ' / ' + this.total + '）', { type: ButtonType.Normal })
                  .buttonStyle(ButtonStyleMode.TEXTUAL).height(40).fontSize(12)
                  .onClick(() => { this.showMore(); })
              }
            }
          }.padding({ left: 12, right: 12, top: 6, bottom: 24 }).layoutWeight(1).scrollBar(BarState.Off)
        }
      }
      .width('100%').height('100%')
      .constraintSize({ maxWidth: 960 })
    }
    .title('请求记录', this.destinationTitle)
    .hideBackButton(false)
    .width('100%').height('100%').backgroundColor($r('app.color.background'))
  }

  @Builder
  private ErrorBanner() {
    Row({ space: 8 }) {
      Text(this.error).fontSize(11).fontColor($r('app.color.error')).layoutWeight(1)
      if (this.kernelConnected) {
        Button('重试', { type: ButtonType.Capsule })
          .height(28).fontSize(11)
          .backgroundColor($r('app.color.button_container_background'))
          .fontColor($r('app.color.text_primary'))
          .onClick(() => { this.load(); })
      }
    }
    .width('100%').padding({ left: 12, right: 12, top: 6, bottom: 6 })
  }
}
