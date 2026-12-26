import { DESKTOP_DEVICE } from '../common/DesktopDevice';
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
import { ClashClient, ClashClientState, ConnectionInfo, I18n, RpcMethod } from 'proxy_core';
import { SymbolGlyphModifier } from '@kit.ArkUI';
import { pasteboard } from '@kit.BasicServicesKit';
import { common } from '@kit.AbilityKit';
import bundleManager from '@ohos.bundle.bundleManager';
import { systemShare } from '@kit.ShareKit';
import { uniformTypeDescriptor } from '@kit.ArkData';
import { diagnosticSnapshot } from '../service/DiagnosticSnapshot';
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
  private readonly refreshIcon: SymbolGlyphModifier = new SymbolGlyphModifier($r('sys.symbol.arrow_clockwise'));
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
  @StorageLink('ClashH.appForeground') @Watch('syncVisibility') appForeground: boolean = true;
  private pageShown: boolean = false;
  @State reportPreview: string = '';
  @State reportBuilding: boolean = false;
  private timer: number = -1;
  /** 刷新失败后的退避截止时间：避免每秒都打 RPC，同时保持自动重试。 */
  private nextRetryAt: number = 0;

  aboutToAppear(): void {}

  private setPageShown(shown: boolean): void {
    this.pageShown = shown;
    this.syncVisibility();
  }

  syncVisibility(): void {
    if (this.pageShown && this.appForeground) {
      if (this.timer < 0) {
        void this.refresh();
        this.timer = setInterval(() => { void this.refresh(); }, 1000);
      }
    } else if (this.timer >= 0) {
      clearInterval(this.timer);
      this.timer = -1;
    }
  }

  aboutToDisappear(): void {
    this.setPageShown(false);
    this.reportPreview = '';
  }

  private syncFromStore(): void {
    this.items = this.store.state.connections;
    this.stale = this.store.state.stale;
    this.loaded = this.store.state.loaded;
    this.lastSuccessAt = this.store.state.lastSuccessAt;
  }

  private refreshManually(): void {
    this.nextRetryAt = 0;
    void this.refresh();
  }

  async refresh(): Promise<void> {
    if (!this.pageShown || !this.appForeground) return;
    this.kernelConnected = this.client.getState() === ClashClientState.Connected;
    if (!this.kernelConnected) {
      // 内核未连接不是“零连接”：保留上次列表，标记 stale，重连后自动刷新。
      this.store.failLoad(I18n.t('core_not_connected'));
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
      // 真实连接失败必须展示出来（带时间，列表上方可刷新），但保留上次列表与计数。
      this.lastError = I18n.t('connections_refresh_failed', (error as Error).message);
      this.errorAt = this.clockTime();
      this.store.failLoad(this.lastError);
      this.nextRetryAt = Date.now() + 3000;
    }
    this.syncFromStore();
  }

  async closeAll(): Promise<void> {
    if (this.client.getState() !== ClashClientState.Connected) {
      this.toast(I18n.t('core_not_connected'));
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
      this.toast(I18n.t('connections_closed_all'));
      await this.refresh();
    } catch (error) {
      this.lastError = I18n.t('connections_close_all_failed', (error as Error).message);
      this.errorAt = this.clockTime();
      this.toast(this.lastError);
    }
  }

  async closeOne(id: string): Promise<void> {
    if (this.client.getState() !== ClashClientState.Connected) {
      this.toast(I18n.t('core_not_connected'));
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
      this.toast(I18n.t('connections_closed_one'));
      await this.refresh();
    } catch (error) {
      this.lastError = I18n.t('connections_close_one_failed', (error as Error).message);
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
        ? { label: I18n.t('diag_check_vpn_interface'), ok: true, detail: I18n.t('diag_vpn_registered') }
        : active === false
          ? { label: I18n.t('diag_check_vpn_interface'), ok: false, detail: I18n.t('diag_vpn_unregistered') }
          : { label: I18n.t('diag_check_vpn_interface'), ok: null, detail: I18n.t('diag_vpn_query_failed') });
    } catch (error) {
      results.push({
        label: I18n.t('diag_check_vpn_interface'), ok: null,
        detail: I18n.t('diag_query_error', (error as Error).message)
      });
    }
    const linked = this.client.getState() === ClashClientState.Connected;
    results.push(linked
      ? { label: I18n.t('diag_check_core'), ok: true, detail: I18n.t('diag_core_connected') }
      : { label: I18n.t('diag_check_core'), ok: false, detail: I18n.t('core_not_connected') });
    if (linked) {
      try {
        const raw = await this.client.request(RpcMethod.QueryTunnelState, [], 5000);
        const state = JSON.parse(raw) as TunnelStateResponse;
        // 只展示 running 布尔态：profileId 是内部标识，节点名/目的地一律不进诊断。
        results.push(state.running
          ? { label: I18n.t('diag_check_tunnel'), ok: true, detail: I18n.t('diag_tunnel_running') }
          : { label: I18n.t('diag_check_tunnel'), ok: false, detail: I18n.t('diag_tunnel_stopped') });
      } catch (error) {
        results.push({
          label: I18n.t('diag_check_tunnel'), ok: null,
          detail: I18n.t('diag_query_failed', (error as Error).message)
        });
      }
    } else {
      results.push({ label: I18n.t('diag_check_tunnel'), ok: null, detail: I18n.t('diag_tunnel_unavailable') });
    }
    let up = 0;
    let down = 0;
    this.items.forEach((item: ConnectionInfo) => {
      up += item.upload;
      down += item.download;
    });
    results.push({
      label: I18n.t('diag_check_connections'),
      ok: null,
      detail: I18n.t('diag_connections_summary', this.items.length, this.formatBytes(up), this.formatBytes(down))
    });
    if (this.stale) {
      results.push({ label: I18n.t('diag_check_connection_list'), ok: null, detail: I18n.t('diag_stale_previous') });
    }
    this.checks = results;
    this.checksAt = this.clockTime();
    this.checking = false;
  }

  // 先生成固定字段预览；复制/分享只能使用当前预览，绝不导出原始错误或日志。
  async previewReport(): Promise<void> {
    if (this.reportBuilding) return;
    this.reportBuilding = true;
    this.reportPreview = '';
    try {
      let appVersion = '';
      try {
        const info = bundleManager.getBundleInfoForSelfSync(bundleManager.BundleFlag.GET_BUNDLE_INFO_DEFAULT);
        appVersion = info.versionName + ' (' + String(info.versionCode) + ')';
      } catch (_) {}
      const active = await isOwnVpnActive().catch((): boolean | null => null);
      let up = 0;
      let down = 0;
      this.items.forEach((item: ConnectionInfo) => { up += item.upload; down += item.download; });
      const snapshot = diagnosticSnapshot({ appVersion, vpnActive: active,
        coreConnected: this.client.getState() === ClashClientState.Connected,
        connectionCount: this.items.length, uploadBytes: up, downloadBytes: down, stale: this.stale });
      if (this.pageShown && this.appForeground) this.reportPreview = snapshot;
    } finally {
      this.reportBuilding = false;
    }
  }

  async copyReport(): Promise<void> {
    if (!this.reportPreview) return;
    try {
      await pasteboard.getSystemPasteboard().setData(pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, this.reportPreview));
      this.toast($r('app.string.diag_copy_ok'));
    } catch (_) {
      this.toast(I18n.t('experience_export_failed'));
    }
  }

  async shareReport(): Promise<void> {
    if (!this.reportPreview) return;
    try {
      const data = new systemShare.SharedData({ utd: uniformTypeDescriptor.UniformDataType.PLAIN_TEXT,
        title: I18n.t('diag_report_title'), content: this.reportPreview });
      const controller = new systemShare.ShareController(data);
      await controller.show(this.getUIContext().getHostContext() as common.UIAbilityContext, {
        anchor: 'diagnosticShare', previewMode: systemShare.SharePreviewMode.DETAIL,
        selectionMode: systemShare.SelectionMode.SINGLE
      });
    } catch (_) {
      this.toast(I18n.t('experience_export_failed'));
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
    return I18n.t('diag_last_success', pad(date.getHours()) + ':' + pad(date.getMinutes()) + ':' + pad(date.getSeconds()));
  }

  private emptyTitle(): string {
    if (!this.kernelConnected) {
      return I18n.t('connections_empty_core_down');
    }
    if (this.lastError.length > 0 && !this.loaded) {
      return I18n.t('connections_empty_load_failed');
    }
    return I18n.t('connections_empty_none');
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
    return $r('sys.color.font_tertiary');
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
                Text(I18n.t('connections_stale_banner', this.lastSuccessText()))
                  .fontSize(11).fontColor($r('sys.color.font_secondary')).layoutWeight(1)
              }.width('100%')
            }
          }
          if (DESKTOP_DEVICE || this.items.length > 0) {
            ListItem() {
              Row() {
                if (this.items.length > 0) {
                  Text(this.stale ? I18n.t('connections_active_header_stale', this.items.length) : I18n.t('connections_active_header', this.items.length))
                    .fontSize(13).fontWeight(FontWeight.Medium).fontColor($r('sys.color.font_secondary')).layoutWeight(1)
                } else {
                  Blank()
                }
                if (DESKTOP_DEVICE) {
                  Button($r('app.string.common_refresh'), { type: ButtonType.Normal })
                    .buttonStyle(ButtonStyleMode.TEXTUAL).height(40)
                    .enabled(this.kernelConnected)
                    .onClick(() => { this.refreshManually(); })
                }
                if (this.items.length > 0) {
                  Button($r('app.string.connections_close_all'), { type: ButtonType.Normal })
                    .buttonStyle(ButtonStyleMode.TEXTUAL).height(40)
                    .onClick(() => { this.closeAll(); })
                }
              }.width('100%')
            }
          }
          if (this.items.length === 0) {
            ListItem() {
              Column({ space: 6 }) {
                Text(this.emptyTitle()).fontSize(14).fontColor($r('sys.color.font_tertiary'))
                if (this.lastSuccessAt > 0 && !this.loaded) {
                  Text(this.lastSuccessText()).fontSize(11).fontColor($r('sys.color.font_tertiary'))
                }
              }.width('100%').padding({ top: 24, bottom: 24 })
            }
          } else {
            ForEach(this.items, (item: ConnectionInfo) => {
              ListItem() {
                this.ConnectionRow(item)
              }
            }, (item: ConnectionInfo) => item.id)
          }
        }
        .padding({ left: 12, right: 12, top: 12, bottom: 24 })
        .width('100%')
        .constraintSize({ maxWidth: DESKTOP_DEVICE ? 1440 : 960 })
        .layoutWeight(1)
        .scrollBar(DESKTOP_DEVICE ? BarState.Auto : BarState.Off)
      }.width('100%').height('100%').alignItems(HorizontalAlign.Center)
    }
    .onShown(() => this.setPageShown(true))
    .onHidden(() => this.setPageShown(false))
    .title($r('app.string.connections_title'), this.destinationTitle)
    .menus(DESKTOP_DEVICE ? [] : [{
      value: $r('app.string.common_refresh'),
      symbolIcon: this.refreshIcon,
      isEnabled: this.kernelConnected,
      action: () => { this.refreshManually(); }
    }])
    .hideBackButton(false)
    .width('100%').height('100%').backgroundColor($r('sys.color.background_secondary'))
  }

  @Builder
  private DiagCard() {
    Column({ space: 8 }) {
      Row() {
        Text($r('app.string.diag_section_title'))
          .fontSize(13).fontWeight(FontWeight.Medium)
          .fontColor($r('sys.color.font_primary')).layoutWeight(1)
        if (this.checksAt.length > 0) {
          Text(this.checksAt).fontSize(11).fontColor($r('sys.color.font_tertiary'))
        }
      }.width('100%')
      ForEach(this.checks, (check: DiagCheck) => {
        Row({ space: 8 }) {
          Text('●').fontSize(11).fontColor(this.checkColor(check.ok))
          Text(check.label).fontSize(12).fontColor($r('sys.color.font_secondary')).width(96)
          Text(check.detail).fontSize(12).fontColor($r('sys.color.font_primary')).layoutWeight(1)
        }.width('100%')
      }, (check: DiagCheck) => check.label)
      if (this.checks.length === 0) {
        Text($r('app.string.diag_hint'))
          .fontSize(11).fontColor($r('sys.color.font_tertiary')).width('100%')
      }
      Row({ space: 8 }) {
        Button(this.checking ? $r('app.string.diag_checking') : $r('app.string.diag_run_checks'))
          .height(32).fontSize(12).type(ButtonType.Capsule).layoutWeight(1)
          .enabled(!this.checking)
          .onClick(() => this.runChecks())
        Button($r('app.string.experience_preview'))
          .height(32).fontSize(12).type(ButtonType.Capsule).layoutWeight(1)
          .backgroundColor($r('app.color.button_container_background'))
          .fontColor($r('sys.color.font_primary'))
          .enabled(!this.reportBuilding)
          .onClick(() => this.previewReport())
      }.width('100%')
      if (this.reportPreview.length > 0) {
        Text($r('app.string.experience_preview_hint')).fontSize(11).fontColor($r('sys.color.font_secondary')).width('100%')
        Text(this.reportPreview).fontSize(12).copyOption(CopyOptions.None).width('100%')
        Row({ space: 8 }) {
          Button($r('app.string.diag_copy_report')).layoutWeight(1).constraintSize({ minHeight: 44 })
            .onClick(() => { this.copyReport(); })
          Button($r('app.string.experience_share')).id('diagnosticShare').layoutWeight(1).constraintSize({ minHeight: 44 })
            .onClick(() => { this.shareReport(); })
          Button($r('app.string.experience_close_preview')).layoutWeight(1).constraintSize({ minHeight: 44 })
            .onClick(() => { this.reportPreview = ''; })
        }.width('100%')
      }
    }
    .padding(12).width('100%')
    .backgroundColor($r('sys.color.comp_background_primary')).borderRadius(10)
  }

  @Builder
  private ErrorCard() {
    Column({ space: 6 }) {
      Text($r('app.string.connections_recent_failure', this.errorAt)).fontSize(11).fontColor($r('app.color.error')).width('100%')
      Text(this.lastError)
        .fontSize(12).fontColor($r('sys.color.font_primary')).width('100%')
    }
    .padding(12).width('100%').alignItems(HorizontalAlign.Start)
    .backgroundColor($r('sys.color.comp_background_primary')).borderRadius(10)
  }

  @Builder
  private ConnectionRow(item: ConnectionInfo) {
    Column({ space: 6 }) {
      Row() {
        Text(this.host(item)).fontSize(14).fontWeight(FontWeight.Medium).layoutWeight(1)
        Text(item.metadata.network.toUpperCase()).fontSize(11).fontColor($r('sys.color.font_secondary'))
      }.width('100%')
      Text(item.chains.join(' → ') + (item.rule ? ' · ' + item.rule : '')).fontSize(11).fontColor($r('sys.color.font_tertiary'))
      Row() {
        Text('↑' + this.formatBytes(item.upload)).fontSize(11).fontColor($r('app.color.speed_up_icon'))
        Text(' ↓' + this.formatBytes(item.download)).fontSize(11).fontColor($r('app.color.speed_down_icon')).margin({ left: 8 })
        Blank()
        Text(this.startTime(item)).fontSize(11).fontColor($r('sys.color.font_tertiary'))
      }.width('100%')
      if (this.expandedId === item.id) {
        Column({ space: 4 }) {
          this.DetailLine($r('app.string.connections_detail_type'), item.metadata.network.toUpperCase() + ' / ' + item.metadata.type)
          this.DetailLine($r('app.string.connections_detail_rule'), item.rule || 'MATCH')
          this.DetailLine($r('app.string.connections_detail_match'), this.rulePayload(item))
          this.DetailLine($r('app.string.connections_detail_port'), item.metadata.destinationPort || '--')
          this.DetailLine($r('app.string.connections_detail_process'), item.metadata.process || item.metadata.inboundName || '--')
          Row({ space: 8 }) {
            Button($r('app.string.connections_close_one')).height(30).fontSize(12).type(ButtonType.Capsule)
              .backgroundColor($r('app.color.button_container_background'))
              .fontColor($r('app.color.error'))
              .onClick(() => this.closeOne(item.id))
            Button($r('app.string.connections_collapse')).height(30).fontSize(12).type(ButtonType.Capsule)
              .backgroundColor($r('app.color.button_container_background'))
              .fontColor($r('sys.color.font_primary'))
              .onClick(() => { this.expandedId = ''; })
          }.width('100%').margin({ top: 4 })
        }
        .width('100%')
        .padding({ top: 8 })
      } else {
        Text($r('app.string.connections_details')).fontSize(11).fontColor($r('app.color.brand'))
          .width('100%').textAlign(TextAlign.End)
          .onClick(() => { this.expandedId = item.id; })
      }
    }
    // 注意：卡片整体不挂 onClick，展开/收起只走“详情/收起”入口，
    // 避免内层按钮点击冒泡导致状态反复横跳。
    .padding(12).width('100%').backgroundColor($r('sys.color.comp_background_primary')).borderRadius(10)
  }

  @Builder
  private DetailLine(label: ResourceStr, value: string) {
    Row() {
      Text(label).fontSize(12).fontColor($r('sys.color.font_secondary')).width(72)
      Text(value).fontSize(12).fontColor($r('sys.color.font_primary')).layoutWeight(1)
        .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
    }.width('100%')
  }
}
