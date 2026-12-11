import { showClashToast } from '../common/ClashPopup';
// ConnectionsPage：连接管理 + 网络诊断。
//
// 工具页内“连接详情与网络诊断优先”：本页顶部是用户触发的基础检查与脱敏诊断
// 输出，下方是实时连接列表与单条详情。
// DNS / 端口 / 国内直连只在设置页（SettingsPage）维护，本页不再重复；
// 流量总览归首页，本页只保留连接维度的聚合统计（不重复流量页）。
//
// 数据口径与错误处理：
// - 连接列表/计数只来自内核 /connections（本地控制通道），不能拿系统 VPN 网卡状态
//   推导成“连接数”；两者口径不同，页内通过诊断检查分别展示；
// - 刷新失败/短错/内核未连接时必须保留上次列表与计数并标记 stale，绝不清空；
// - 关闭单条/全部是用户显式操作，成功后才收缩本地列表；失败只提示错误，不动列表。

import { immersiveDestinationTitle } from '../common/ImmersiveDestinationTitle';
import { ClashClient, ClashClientState, ConnectionInfo, RpcMethod } from 'proxy_core';
import { pasteboard } from '@kit.BasicServicesKit';
import { isOwnVpnActive } from '../service/VpnNetworkStatus';
import { maskHost } from '../service/DiagSanitize';
import { ConnectionListStore } from '../viewmodel/ProxyViewModel';

interface TunnelStateResponse {
  running: boolean;
  profileId?: string;
}

interface VersionPayload {
  version?: string;
}

interface DiagCheck {
  label: string;
  ok: boolean | null;
  detail: string;
}

@Component
export struct ConnectionsPage {
  private destinationTitle: NavigationTitleOptions = immersiveDestinationTitle();
  private client: ClashClient = ClashClient.getInstance();
  private store: ConnectionListStore = new ConnectionListStore();
  @State items: ConnectionInfo[] = [];
  @State expandedId: string = '';
  @State lastError: string = '';
  @State errorAt: string = '';
  @State checks: DiagCheck[] = [];
  @State checking: boolean = false;
  @State checksAt: string = '';
  @State stale: boolean = false;
  @State loaded: boolean = false;
  @State kernelConnected: boolean = false;
  @State lastSuccessAt: number = 0;
  private timer: number = -1;
  /** 刷新失败后的退避截止时间：避免每秒都打 RPC，同时保持自动重试。 */
  private nextRetryAt: number = 0;

  aboutToAppear(): void {
    this.refresh();
    this.timer = setInterval(() => this.refresh(), 1000);
  }

  aboutToDisappear(): void {
    if (this.timer >= 0) {
      clearInterval(this.timer);
      this.timer = -1;
    }
  }

  private syncFromStore(): void {
    this.items = this.store.state.connections;
    this.stale = this.store.state.stale;
    this.loaded = this.store.state.loaded;
    this.lastSuccessAt = this.store.state.lastSuccessAt;
  }

  async refresh(): Promise<void> {
    this.kernelConnected = this.client.getState() === ClashClientState.Connected;
    if (!this.kernelConnected) {
      // 内核未连接不是“零连接”：保留上次列表，标记 stale，重连后自动刷新。
      this.store.failLoad('内核未连接');
      this.syncFromStore();
      return;
    }
    if (Date.now() < this.nextRetryAt) {
      return;
    }
    if (!this.store.beginLoad()) {
      return;
    }
    try {
      const raw = await this.client.request(RpcMethod.QueryConnections);
      this.store.applySnapshot(raw, Date.now());
      this.lastError = '';
      this.errorAt = '';
      this.nextRetryAt = 0;
    } catch (error) {
      // 真实连接失败必须展示出来（带时间与重试），但保留上次列表与计数。
      this.lastError = '连接列表刷新失败: ' + (error as Error).message;
      this.errorAt = this.clockTime();
      this.store.failLoad(this.lastError);
      this.nextRetryAt = Date.now() + 3000;
    }
    this.syncFromStore();
  }

  async closeAll(): Promise<void> {
    if (this.client.getState() !== ClashClientState.Connected) {
      this.toast('内核未连接');
      return;
    }
    try {
      await this.client.request(RpcMethod.ClearConnections);
      // 用户显式关闭全部成功：先收缩本地列表与计数，再刷新对齐内核。
      this.store.markCleared(Date.now());
      this.expandedId = '';
      this.lastError = '';
      this.errorAt = '';
      this.nextRetryAt = 0;
      this.syncFromStore();
      this.toast('已关闭全部连接');
      await this.refresh();
    } catch (error) {
      this.lastError = '关闭全部连接失败: ' + (error as Error).message;
      this.errorAt = this.clockTime();
      this.toast(this.lastError);
    }
  }

  async closeOne(id: string): Promise<void> {
    if (this.client.getState() !== ClashClientState.Connected) {
      this.toast('内核未连接');
      return;
    }
    try {
      await this.client.request(RpcMethod.CloseConnection, [id]);
      // 关闭成功才移除该条；后续刷新失败也保留“已关闭”的本地事实。
      this.store.removeOne(id);
      if (this.expandedId === id) {
        this.expandedId = '';
      }
      this.syncFromStore();
      this.toast('已关闭该连接');
      await this.refresh();
    } catch (error) {
      this.lastError = '关闭连接失败: ' + (error as Error).message;
      this.errorAt = this.clockTime();
      this.toast(this.lastError);
    }
  }

  // 用户触发的基础检查：每一步都是真实查询，结果即时展示。
  // 只读优先：不修改任何内核/VPN 状态。
  async runChecks(): Promise<void> {
    if (this.checking) {
      return;
    }
    this.checking = true;
    const results: DiagCheck[] = [];
    try {
      const active = await isOwnVpnActive();
      results.push(active === true
        ? { label: '系统 VPN 网卡', ok: true, detail: '系统已登记本应用 VPN 网卡' }
        : active === false
          ? { label: '系统 VPN 网卡', ok: false, detail: '系统未登记本应用 VPN 网卡' }
          : { label: '系统 VPN 网卡', ok: null, detail: '系统查询失败，状态未知' });
    } catch (error) {
      results.push({ label: '系统 VPN 网卡', ok: null, detail: '查询异常: ' + (error as Error).message });
    }
    const linked = this.client.getState() === ClashClientState.Connected;
    results.push(linked
      ? { label: '内核连接', ok: true, detail: 'LocalSocket 已连接' }
      : { label: '内核连接', ok: false, detail: '内核未连接' });
    if (linked) {
      try {
        const raw = await this.client.request(RpcMethod.QueryTunnelState, [], 5000);
        const state = JSON.parse(raw) as TunnelStateResponse;
        // 只展示 running 布尔态：profileId 是内部标识，节点名/目的地一律不进诊断。
        results.push(state.running
          ? { label: '隧道运行', ok: true, detail: '隧道运行中' }
          : { label: '隧道运行', ok: false, detail: '隧道已停止' });
      } catch (error) {
        results.push({ label: '隧道运行', ok: null, detail: '查询失败: ' + (error as Error).message });
      }
    } else {
      results.push({ label: '隧道运行', ok: null, detail: '内核未连接，无法查询' });
    }
    let up = 0;
    let down = 0;
    this.items.forEach((item: ConnectionInfo) => {
      up += item.upload;
      down += item.download;
    });
    results.push({
      label: '活跃连接',
      ok: null,
      detail: this.items.length + ' 条 · 上行 ' + this.formatBytes(up) + ' / 下行 ' + this.formatBytes(down)
    });
    if (this.stale) {
      results.push({ label: '连接列表', ok: null, detail: '上次结果（刷新失败，可能不是实时）' });
    }
    this.checks = results;
    this.checksAt = this.clockTime();
    this.checking = false;
  }

  // 脱敏诊断输出：只含状态、数量、聚合流量与错误文本，不含订阅地址、
  // 节点服务器地址/IP、规则匹配值等可定位到私密端点的内容。
  async copyReport(): Promise<void> {
    const lines: string[] = [];
    lines.push('ClashH 诊断（已脱敏，不含节点地址与订阅信息）');
    lines.push('时间：' + this.clockTime());
    lines.push('应用版本：v0.2.0');
    lines.push('内核版本：' + await this.coreVersion());
    const active = await isOwnVpnActive().catch((): boolean | null => null);
    lines.push('系统 VPN 网卡：' + (active === true ? '已登记' : active === false ? '未登记' : '查询失败'));
    lines.push('内核连接：' + (this.client.getState() === ClashClientState.Connected ? '已连接' : '未连接'));
    let up = 0;
    let down = 0;
    this.items.forEach((item: ConnectionInfo) => {
      up += item.upload;
      down += item.download;
    });
    lines.push('活跃连接：' + this.items.length + ' 条（上行 ' + this.formatBytes(up) +
      ' / 下行 ' + this.formatBytes(down) + '）');
    if (this.stale) {
      lines.push('连接列表：上次结果（刷新失败，可能不是实时）' + this.lastSuccessText());
    }
    this.checks.forEach((check: DiagCheck) => {
      lines.push('检查·' + check.label + '：' + check.detail);
    });
    lines.push('最近错误：' + (this.lastError.length > 0 ? this.errorAt + ' ' + this.lastError : '无'));
    const report = lines.join(String.fromCharCode(10));
    try {
      const board = pasteboard.getSystemPasteboard();
      await board.setData(pasteboard.createPlainTextData(report));
      this.toast($r('app.string.diag_copy_ok'));
    } catch (error) {
      this.toast('复制失败: ' + (error as Error).message);
    }
  }

  private async coreVersion(): Promise<string> {
    if (this.client.getState() !== ClashClientState.Connected) {
      return '内核未连接';
    }
    try {
      const raw = await this.client.request(RpcMethod.GetVersion, [], 5000);
      const parsed = JSON.parse(raw) as VersionPayload;
      return parsed.version ?? '未知';
    } catch (error) {
      return '查询失败';
    }
  }

  private clockTime(): string {
    const date = new Date();
    const pad = (value: number): string => value < 10 ? '0' + value : String(value);
    return pad(date.getHours()) + ':' + pad(date.getMinutes()) + ':' + pad(date.getSeconds());
  }

  private lastSuccessText(): string {
    if (this.lastSuccessAt <= 0) {
      return '';
    }
    const date = new Date(this.lastSuccessAt);
    const pad = (value: number): string => value < 10 ? '0' + value : String(value);
    return '（最近成功 ' + pad(date.getHours()) + ':' + pad(date.getMinutes()) + ':' + pad(date.getSeconds()) + '）';
  }

  private emptyTitle(): string {
    if (!this.kernelConnected) {
      return '内核未连接，无法读取连接列表';
    }
    if (this.lastError.length > 0 && !this.loaded) {
      return '连接列表读取失败，可点击“刷新”重试';
    }
    return '暂无活跃连接';
  }

  private toast(message: string | Resource): void {
    try {
      showClashToast(this.getUIContext(), message);
    } catch (error) {
      console.warn('[ConnectionsPage] 显示提示失败: ' + (error as Error).message);
    }
  }

  host(item: ConnectionInfo): string {
    return item.metadata.host || item.metadata.sniffHost || item.metadata.destinationIP || '--';
  }

  rulePayload(item: ConnectionInfo): string {
    if (!item.rulePayload) {
      return '--';
    }
    // 规则匹配值常为域名/IP，展示时只保留脱敏形状。
    return maskHost(item.rulePayload);
  }

  startTime(item: ConnectionInfo): string {
    return item.start.length >= 19 ? item.start.substring(11, 19) : item.start;
  }

  formatBytes(b: number): string {
    if (b < 1024) return b + ' B';
    if (b < 1024 * 1024) return (b / 1024).toFixed(1) + ' KB';
    return (b / 1024 / 1024).toFixed(1) + ' MB';
  }

  checkColor(ok: boolean | null): ResourceColor {
    if (ok === true) return $r('app.color.success');
    if (ok === false) return $r('app.color.error');
    return $r('app.color.text_tertiary');
  }

  build() {
    NavDestination() {
      Column() {
        // 诊断卡片与错误横幅包在 ListItem 里，保证长连接列表仍走 List 懒加载。
        List({ space: 8 }) {
          ListItem() {
            this.DiagCard()
          }
          if (this.lastError.length > 0) {
            ListItem() {
              this.ErrorCard()
            }
          }
          if (this.stale && this.items.length > 0) {
            ListItem() {
              Row() {
                Text('刷新失败，以下为上次结果' + this.lastSuccessText() + '，正在自动重试')
                  .fontSize(11).fontColor($r('app.color.text_secondary')).layoutWeight(1)
              }.width('100%')
            }
          }
          if (this.items.length === 0) {
            ListItem() {
              Column({ space: 6 }) {
                Text(this.emptyTitle()).fontSize(14).fontColor($r('app.color.text_tertiary'))
                if (this.lastSuccessAt > 0 && !this.loaded) {
                  Text(this.lastSuccessText()).fontSize(11).fontColor($r('app.color.text_tertiary'))
                }
              }.width('100%').padding({ top: 24, bottom: 24 })
            }
          } else {
            ListItem() {
              Row() {
                Text('活跃连接 · ' + this.items.length + (this.stale ? ' · 上次结果' : ''))
                  .fontSize(13).fontWeight(FontWeight.Medium).fontColor($r('app.color.text_secondary')).layoutWeight(1)
                Button('刷新', { type: ButtonType.Normal })
                  .buttonStyle(ButtonStyleMode.TEXTUAL).height(40)
                  .onClick(() => {
                    this.nextRetryAt = 0;
                    this.refresh();
                  })
                Button('关闭全部', { type: ButtonType.Normal })
                  .buttonStyle(ButtonStyleMode.TEXTUAL).height(40)
                  .onClick(() => { this.closeAll(); })
              }.width('100%')
            }
            ForEach(this.items, (item: ConnectionInfo) => {
              ListItem() {
                this.ConnectionRow(item)
              }
            }, (item: ConnectionInfo) => item.id)
          }
        }
        .padding({ left: 12, right: 12, top: 12, bottom: 24 })
        .width('100%')
        .constraintSize({ maxWidth: 960 })
        .layoutWeight(1)
        .scrollBar(BarState.Off)
      }.width('100%').height('100%').alignItems(HorizontalAlign.Center)
    }
    .title('连接详情', this.destinationTitle)
    .hideBackButton(false)
    .width('100%').height('100%').backgroundColor($r('app.color.background'))
  }

  @Builder
  private DiagCard() {
    Column({ space: 8 }) {
      Row() {
        Text($r('app.string.diag_section_title'))
          .fontSize(13).fontWeight(FontWeight.Medium)
          .fontColor($r('app.color.text_primary')).layoutWeight(1)
        if (this.checksAt.length > 0) {
          Text(this.checksAt).fontSize(11).fontColor($r('app.color.text_tertiary'))
        }
      }.width('100%')
      ForEach(this.checks, (check: DiagCheck) => {
        Row({ space: 8 }) {
          Text('●').fontSize(11).fontColor(this.checkColor(check.ok))
          Text(check.label).fontSize(12).fontColor($r('app.color.text_secondary')).width(96)
          Text(check.detail).fontSize(12).fontColor($r('app.color.text_primary')).layoutWeight(1)
        }.width('100%')
      }, (check: DiagCheck) => check.label)
      if (this.checks.length === 0) {
        Text('点“运行检查”核对 VPN 网卡、内核与隧道状态；检查只读，不改变连接。')
          .fontSize(11).fontColor($r('app.color.text_tertiary')).width('100%')
      }
      Row({ space: 8 }) {
        Button(this.checking ? '检查中…' : $r('app.string.diag_run_checks'))
          .height(32).fontSize(12).type(ButtonType.Capsule).layoutWeight(1)
          .enabled(!this.checking)
          .onClick(() => this.runChecks())
        Button($r('app.string.diag_copy_report'))
          .height(32).fontSize(12).type(ButtonType.Capsule).layoutWeight(1)
          .backgroundColor($r('app.color.button_container_background'))
          .fontColor($r('app.color.text_primary'))
          .onClick(() => this.copyReport())
      }.width('100%')
    }
    .padding(12).width('100%')
    .backgroundColor($r('app.color.container_background')).borderRadius(10)
  }

  @Builder
  private ErrorCard() {
    Column({ space: 6 }) {
      Text('最近失败 · ' + this.errorAt).fontSize(11).fontColor($r('app.color.error')).width('100%')
      Text(this.lastError)
        .fontSize(12).fontColor($r('app.color.text_primary')).width('100%')
      Button($r('app.string.config_retry'))
        .height(30).fontSize(12).type(ButtonType.Capsule)
        .alignSelf(ItemAlign.Start)
        .onClick(() => {
          this.nextRetryAt = 0;
          this.refresh();
        })
    }
    .padding(12).width('100%').alignItems(HorizontalAlign.Start)
    .backgroundColor($r('app.color.container_background')).borderRadius(10)
  }

  @Builder
  private ConnectionRow(item: ConnectionInfo) {
    Column({ space: 6 }) {
      Row() {
        Text(this.host(item)).fontSize(14).fontWeight(FontWeight.Medium).layoutWeight(1)
        Text(item.metadata.network.toUpperCase()).fontSize(11).fontColor($r('app.color.text_secondary'))
      }.width('100%')
      Text(item.chains.join(' → ') + (item.rule ? ' · ' + item.rule : '')).fontSize(11).fontColor($r('app.color.text_tertiary'))
      Row() {
        Text('↑' + this.formatBytes(item.upload)).fontSize(11).fontColor($r('app.color.speed_up_icon'))
        Text(' ↓' + this.formatBytes(item.download)).fontSize(11).fontColor($r('app.color.speed_down_icon')).margin({ left: 8 })
        Blank()
        Text(this.startTime(item)).fontSize(11).fontColor($r('app.color.text_tertiary'))
      }.width('100%')
      if (this.expandedId === item.id) {
        Column({ space: 4 }) {
          this.DetailLine('类型', item.metadata.network.toUpperCase() + ' / ' + item.metadata.type)
          this.DetailLine('规则', item.rule || 'MATCH')
          this.DetailLine('匹配值', this.rulePayload(item))
          this.DetailLine('目标端口', item.metadata.destinationPort || '--')
          this.DetailLine('进程', item.metadata.process || item.metadata.inboundName || '--')
          Row({ space: 8 }) {
            Button('关闭此连接').height(30).fontSize(12).type(ButtonType.Capsule)
              .backgroundColor($r('app.color.button_container_background'))
              .fontColor($r('app.color.error'))
              .onClick(() => this.closeOne(item.id))
            Button('收起').height(30).fontSize(12).type(ButtonType.Capsule)
              .backgroundColor($r('app.color.button_container_background'))
              .fontColor($r('app.color.text_primary'))
              .onClick(() => { this.expandedId = ''; })
          }.width('100%').margin({ top: 4 })
        }
        .width('100%')
        .padding({ top: 8 })
      } else {
        Text('详情').fontSize(11).fontColor($r('app.color.brand'))
          .width('100%').textAlign(TextAlign.End)
          .onClick(() => { this.expandedId = item.id; })
      }
    }
    // 注意：卡片整体不挂 onClick，展开/收起只走“详情/收起”入口，
    // 避免内层按钮点击冒泡导致状态反复横跳。
    .padding(12).width('100%').backgroundColor($r('app.color.container_background')).borderRadius(10)
  }

  @Builder
  private DetailLine(label: string, value: string) {
    Row() {
      Text(label).fontSize(12).fontColor($r('app.color.text_secondary')).width(72)
      Text(value).fontSize(12).fontColor($r('app.color.text_primary')).layoutWeight(1)
        .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
    }.width('100%')
  }
}
