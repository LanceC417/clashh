import { DesktopHelpTip } from './DesktopHelpTip';
// MonitorPage：桌面监控页。连接/日志/诊断来自真实桌面核心；网站测试仅在用户点击后发起真实 HTTPS 请求。
import { common } from '@kit.AbilityKit';
import { pasteboard } from '@kit.BasicServicesKit';
import { ClashClient, ClashClientState, ConnectionInfo, RpcMethod, RpcResult } from 'proxy_core';
import { redactDesktopLogPayload } from './DesktopPrivacy';
import { desktopCore, DesktopCoreSnapshot, MULTIPLE_ACTIVE_EGRESSES } from './DesktopCoreService';
import { DesktopPalette, displayError, errorText, formatBytes, formatRate, formatTime, L, LOG_INTERVALS, modeLabel, palette, safeErrorDisplay } from './DesktopKit';
import { buildDiagnosticsText, emptyProbeOutcome, exportDiagnostics, LogIndexDataSource, LogViewEntry, matchesLogLevel, MonitorLogEntry, parseMonitorLog, probeErrorOutcome, ProbeOutcome, ProbeRoute, ProbeSession, ProbeStatus } from './DesktopMonitorService';
import { MONITOR_TARGETS, PROBE_CATEGORIES, ProbeCategory, ProbeCategoryInfo, ProbeTarget, selectProbeTargets } from './DesktopSiteCatalog';

type MonitorTab = 'connections' | 'logs' | 'diagnostics' | 'tests';
type LogLinkState = 'off' | 'starting' | 'live' | 'unavailable' | 'error';

interface MonitorTabItem {
  id: MonitorTab;
  zh: string;
  en: string;
}

interface ProbeRow {
  target: ProbeTarget;
  outcome: ProbeOutcome;
}

interface ProbeRouteIdentity {
  access: string;
  port: number;
  startedAt: number;
  profileId: string;
  mode: string;
  node: string;
}

interface MonitorErrorWithCode extends Error {
  code?: number | string;
}

const MONITOR_TABS: MonitorTabItem[] = [
  { id: 'connections', zh: '连接', en: 'Connections' },
  { id: 'logs', zh: '日志', en: 'Logs' },
  { id: 'diagnostics', zh: '诊断', en: 'Diagnostics' },
  { id: 'tests', zh: '网站测试', en: 'Site tests' }
];
const LOG_LEVEL_FILTERS: string[] = ['all', 'debug', 'info', 'warning', 'error'];
const MAX_LOG_ROWS: number = 500;
const PROBE_CONCURRENCY: number = 2;

function initialProbeRows(): ProbeRow[] {
  const rows: ProbeRow[] = [];
  for (let i = 0; i < MONITOR_TARGETS.length; i++) {
    rows.push({ target: MONITOR_TARGETS[i], outcome: emptyProbeOutcome(MONITOR_TARGETS[i].id) });
  }
  return rows;
}

@Component
export struct MonitorPage {
  @Prop lang: string = 'zh';
  @Prop dark: boolean = false;
  @Prop fontScale: number = 1.0;
  @Prop compact: boolean = false;
  @Prop wide: boolean = false;
  @Prop @Watch('onActiveChanged') active: boolean = true;
  // 不从父组件经 @Prop 传递原生 Context（对象会被观测包装，filesDir 等原生 getter 不可靠）；各页自行取宿主 UIAbility 上下文。
  private context: common.UIAbilityContext = this.getUIContext().getHostContext() as common.UIAbilityContext;

  @Prop initialTab: string = 'connections';
  @State private tab: MonitorTab = 'connections';
  @State private snap: DesktopCoreSnapshot = desktopCore.state();
  // 连接操作
  @State private connectionQuery: string = '';
  @State private connBusy: boolean = false;
  @State private connNotice: string = '';
  @State private connError: string = '';
  // 日志显示与订阅
  @State private logStatus: LogLinkState = 'off';
  @State private logError: string = '';
  @Prop initialLogAuto: boolean = true;
  @Prop initialLogInterval: number = 2;
  @Prop initialLogMask: boolean = true;
  @Prop initialLogLevel: string = 'all';
  onLogPrefsChanged: (auto: boolean, interval: number, level: string, mask: boolean) => void = () => {};
  @StorageProp('ClashH.appForeground') @Watch('onActiveChanged') appForeground: boolean = true;
  @State private logAuto: boolean = true;
  @State private logInterval: number = 2;
  @State private logPaused: boolean = false;
  @State private logMask: boolean = true;
  @State private logLevel: string = 'all';
  @State private logQuery: string = '';
  @State private logStoredCount: number = 0;
  @State private logShownCount: number = 0;
  // 诊断导出
  @State private diagBusy: boolean = false;
  @State private diagNotice: string = '';
  @State private diagError: string = '';
  // 网站测试
  @State private probeRows: ProbeRow[] = initialProbeRows();
  @State private probeCategory: string = "all";
  @State private probeRunning: boolean = false;
  @State private probeStartedAt: number = 0;
  @State private probeFinishedAt: number = 0;

  private client: ClashClient = ClashClient.getInstance();
  private logSource: LogIndexDataSource = new LogIndexDataSource();
  private logEntries: MonitorLogEntry[] = [];
  private logBuffer: MonitorLogEntry[] = [];
  private logNextId: number = 1;
  private logTimer: number = -1;
  private logObserverAttached: boolean = false;
  private logCoreReady: boolean = false;
  private logQueue: Promise<void> = Promise.resolve();
  private lastRouteIdentity: ProbeRouteIdentity = { access: '', port: 0, startedAt: 0, profileId: '', mode: '', node: '' };
  private probeSession: ProbeSession | null = null;
  private probeEpoch: number = 0;

  private snapshotListener = (state: DesktopCoreSnapshot): void => {
    this.handleSnapshot(state);
  };

  private logPushListener = (result: RpcResult): void => {
    this.receiveLogPush(result);
  };

  private clientStateListener = (state: ClashClientState): void => {
    this.handleClientState(state);
  };

  aboutToAppear(): void {
    this.context = this.getUIContext().getHostContext() as common.UIAbilityContext;
    this.tab = this.initialTab === 'tests' ? 'tests' : 'connections';
    this.logAuto = this.initialLogAuto;
    this.logInterval = this.initialLogInterval;
    this.logLevel = this.initialLogLevel;
    this.logMask = this.initialLogMask;
    this.lastRouteIdentity = this.routeIdentity(this.snap);
    this.client.onStateChange(this.clientStateListener);
    desktopCore.subscribe(this.snapshotListener);
  }

  aboutToDisappear(): void {
    desktopCore.unsubscribe(this.snapshotListener);
    this.client.offStateChange(this.clientStateListener);
    this.logPaused = true;
    this.logBuffer = [];
    this.syncLogSubscription();
    this.cancelProbes();
  }

  onActiveChanged(): void {
    if (!this.active || !this.appForeground) this.cancelProbes();
    this.syncLogSubscription();
  }

  private p(): DesktopPalette { return palette(this.dark); }
  private fs(base: number): number { return Math.round(base * this.fontScale); }
  private isConnected(): boolean { return this.snap.phase === 'connected'; }

  private phaseText(): string {
    switch (this.snap.phase) {
      case 'connected': return L(this.lang, '已连接', 'Connected');
      case 'checking': return L(this.lang, '检查中', 'Checking');
      case 'connecting': return L(this.lang, '连接中', 'Connecting');
      case 'disconnecting': return L(this.lang, '断开中', 'Disconnecting');
      case 'error': return L(this.lang, '核心异常', 'Core error');
      default: return L(this.lang, '未连接', 'Disconnected');
    }
  }

  private phaseColor(): string {
    const p = this.p();
    if (this.snap.phase === 'connected') return p.success;
    if (this.snap.phase === 'error') return p.danger;
    if (this.snap.phase === 'disconnected' || this.snap.phase === 'unconfigured') return p.muted;
    return p.warning;
  }

  private phaseSoft(): string {
    const p = this.p();
    if (this.snap.phase === 'connected') return p.successSoft;
    if (this.snap.phase === 'error') return p.dangerSoft;
    if (this.snap.phase === 'disconnected' || this.snap.phase === 'unconfigured') return p.surfaceAlt;
    return p.warningSoft;
  }

  private kindText(kind: string): string {
    if (kind === 'tun') return L(this.lang, 'TUN 隧道接管', 'TUN tunnel');
    if (kind === 'local') return L(this.lang, '本地代理', 'Local proxy');
    return L(this.lang, '未知（核心未报告）', 'Unknown (not reported)');
  }

  private toneText(tone: string): string {
    const p = this.p();
    if (tone === 'danger') return p.danger;
    if (tone === 'success') return p.success;
    if (tone === 'warning') return p.warning;
    return p.accentStrong;
  }

  private toneSoft(tone: string): string {
    const p = this.p();
    if (tone === 'danger') return p.dangerSoft;
    if (tone === 'success') return p.successSoft;
    if (tone === 'warning') return p.warningSoft;
    return p.accentSoft;
  }

  @Builder
  private banner(text: string, tone: string) {
    Row() {
      Text(text).fontSize(this.fs(12)).fontColor(this.toneText(tone)).layoutWeight(1)
    }
    .width('100%').padding({ left: 12, right: 12, top: 9, bottom: 9 })
    .backgroundColor(this.toneSoft(tone)).borderRadius(9).border({ width: 1, color: this.toneText(tone) })
  }

  @Builder
  private pageHeader() {
    Row({ space: 12 }) {
      Column({ space: 3 }) {
        Text(L(this.lang, '监控', 'Monitor')).fontSize(this.fs(25)).fontWeight(FontWeight.Bold).fontColor(this.p().text)
        Text(L(this.lang, '连接、日志、诊断与按需网络探测', 'Connections, logs, diagnostics and on-demand network probes'))
          .fontSize(this.fs(13)).fontColor(this.p().secondary)
      }.alignItems(HorizontalAlign.Start).layoutWeight(1)
      Row({ space: 6 }) {
        Text('●').fontSize(this.fs(10)).fontColor(this.phaseColor())
        Text(this.phaseText()).fontSize(this.fs(12)).fontWeight(FontWeight.Medium).fontColor(this.phaseColor())
      }.padding({ left: 10, right: 10, top: 5, bottom: 5 }).backgroundColor(this.phaseSoft()).borderRadius(999)
    }
    .width('100%').padding({ left: this.compact ? 18 : 26, right: this.compact ? 18 : 26, top: 20, bottom: 12 })
    .alignItems(VerticalAlign.Center).constraintSize({ maxWidth: 1680 })
  }

  @Builder
  private tabButton(item: MonitorTabItem) {
    Column({ space: 7 }) {
      Text(L(this.lang, item.zh, item.en)).fontSize(this.fs(14))
        .fontWeight(this.tab === item.id ? FontWeight.Bold : FontWeight.Medium)
        .fontColor(this.tab === item.id ? this.p().accent : this.p().secondary)
        .padding({ top: 5, bottom: 3 })
      Row().width('100%').height(2).backgroundColor(this.tab === item.id ? this.p().accent : Color.Transparent)
    }.width(this.lang === 'en' ? (item.id === 'logs' ? 48 : 98) : (item.id === 'tests' ? 64 : 34))
      .onClick(() => { this.selectTab(item.id); }).focusable(true)
      .accessibilityText(L(this.lang, item.zh, item.en))
  }

  @Builder
  private tabBar() {
    Row({ space: 18 }) {
      ForEach(MONITOR_TABS, (item: MonitorTabItem) => { this.tabButton(item) }, (item: MonitorTabItem) => item.id)
      Blank()
    }.width('100%').padding({ left: this.compact ? 18 : 26, right: this.compact ? 18 : 26 })
      .border({ width: { bottom: 1 }, color: this.p().border })
  }

  build() {
    Column() {
      this.pageHeader()
      this.tabBar()
      Column() {
        if (this.tab === 'connections') {
          this.connectionsPane()
        } else if (this.tab === 'logs') {
          this.logsPane()
        } else if (this.tab === 'diagnostics') {
          this.diagnosticsPane()
        } else {
          this.probesPane()
        }
      }
      .width('100%').layoutWeight(1)
      .padding({ left: this.compact ? 18 : 26, right: this.compact ? 18 : 26, top: 14, bottom: 16 })
    }.width('100%').height('100%').backgroundColor(this.p().bg)
  }

  private selectTab(id: MonitorTab): void {
    if (this.tab === id) return;
    this.tab = id;
    this.syncLogSubscription();
  }

  // ————————————————————————— 连接 —————————————————————————

  private connectionHost(conn: ConnectionInfo): string {
    const meta = conn.metadata;
    if (!meta) return '—';
    if (meta.host && meta.host.length > 0) return meta.host;
    if (meta.destinationIP && meta.destinationIP.length > 0) return meta.destinationIP;
    if (meta.remoteDestination && meta.remoteDestination.length > 0) return meta.remoteDestination;
    return '—';
  }

  private connectionDestination(conn: ConnectionInfo): string {
    const meta = conn.metadata;
    if (!meta) return '';
    const host = meta.host && meta.host.length > 0 ? meta.host : '';
    const ip = meta.destinationIP && meta.destinationIP.length > 0 ? meta.destinationIP : '';
    if (host.length > 0 && ip.length > 0 && host !== ip) return ip;
    const port = meta.destinationPort && meta.destinationPort.length > 0 ? ':' + meta.destinationPort : '';
    return ip + port;
  }

  private connectionRule(conn: ConnectionInfo): string {
    const rule = conn.rule && conn.rule.length > 0 ? conn.rule : '—';
    const payload = conn.rulePayload && conn.rulePayload.length > 0 ? ' · ' + conn.rulePayload : '';
    return rule + payload;
  }

  private connectionChains(conn: ConnectionInfo): string {
    if (!conn.chains || conn.chains.length === 0) return '—';
    return conn.chains.join(' → ');
  }

  private connectionStarted(conn: ConnectionInfo): string {
    if (!conn.start) return '—';
    const parsed = Date.parse(conn.start);
    return Number.isFinite(parsed) ? formatTime(parsed, true) : '—';
  }

  private optionalRate(value: number | undefined): string | null {
    return typeof value === 'number' && Number.isFinite(value) && value >= 0 ? formatRate(value) : null;
  }

  private confirmCloseConnection(conn: ConnectionInfo): void {
    if (this.connBusy || !this.isConnected()) return;
    const p = this.p();
    const host = this.connectionHost(conn);
    this.getUIContext().showAlertDialog({
      title: L(this.lang, '关闭此连接？', 'Close this connection?'),
      message: L(this.lang, '将向正在运行的核心发送 CloseConnection，仅关闭这条活动连接：' + host + '。不会修改规则或配置。',
        'This sends CloseConnection to the running core for this active connection only: ' + host + '. Rules and profiles are not changed.'),
      autoCancel: true, alignment: DialogAlignment.Center,
      primaryButton: { value: L(this.lang, '取消', 'Cancel'), fontColor: p.secondary, action: () => {} },
      secondaryButton: { value: L(this.lang, '确认关闭', 'Close'), fontColor: p.danger, action: () => { void this.closeOneConnection(conn.id); } }
    });
  }

  private confirmClearConnections(): void {
    if (this.connBusy || !this.isConnected() || this.snap.activeConnections.length === 0) return;
    const p = this.p();
    const count = this.snap.activeConnections.length;
    this.getUIContext().showAlertDialog({
      title: L(this.lang, '关闭全部活动连接？', 'Close all active connections?'),
      message: L(this.lang, '将向正在运行的核心发送 ClearConnections，关闭全部 ' + count + ' 条活动连接。客户端之后新建的连接不受影响，规则和配置不会修改。',
        'This sends ClearConnections to the running core for all ' + count + ' active connections. Later connections are unaffected; rules and profiles are not changed.'),
      autoCancel: true, alignment: DialogAlignment.Center,
      primaryButton: { value: L(this.lang, '取消', 'Cancel'), fontColor: p.secondary, action: () => {} },
      secondaryButton: { value: L(this.lang, '全部关闭', 'Close all'), fontColor: p.danger, action: () => { void this.clearAllConnections(); } }
    });
  }

  private async refreshConnections(): Promise<void> {
    if (this.connBusy || !this.isConnected()) return;
    this.connBusy = true;
    this.connNotice = '';
    this.connError = '';
    try {
      await desktopCore.refreshOnce();
    } finally {
      this.connBusy = false;
    }
  }

  private async refreshAfterConnectionChange(): Promise<void> {
    try {
      await desktopCore.refreshOnce();
    } catch (error) {
      const ignored: string = errorText(error);
      void ignored;
    }
  }

  private async closeOneConnection(id: string): Promise<void> {
    if (this.connBusy) return;
    if (id.length === 0) { this.connError = L(this.lang, '连接标识为空，未发送关闭请求。', 'Empty connection id; no close request was sent.'); return; }
    this.connNotice = '';
    this.connError = '';
    if (this.client.getState() !== ClashClientState.Connected) {
      this.connError = L(this.lang, '控制通道未连接，无法关闭连接。', 'Control channel is not connected; cannot close the connection.');
      return;
    }
    this.connBusy = true;
    try {
      await this.client.request(RpcMethod.CloseConnection, [id]);
      this.connNotice = L(this.lang, '核心已接受关闭请求，列表将随下一次真实快照刷新。', 'The core accepted the close request; the list refreshes with the next live snapshot.');
      await this.refreshAfterConnectionChange();
    } catch (error) {
      this.connError = L(this.lang, '关闭连接失败：', 'Failed to close connection: ') + displayError(error, this.lang);
    } finally {
      this.connBusy = false;
    }
  }

  private async clearAllConnections(): Promise<void> {
    if (this.connBusy) return;
    this.connNotice = '';
    this.connError = '';
    if (this.client.getState() !== ClashClientState.Connected) {
      this.connError = L(this.lang, '控制通道未连接，无法关闭全部连接。', 'Control channel is not connected; cannot close all connections.');
      return;
    }
    this.connBusy = true;
    try {
      await this.client.request(RpcMethod.ClearConnections);
      this.connNotice = L(this.lang, '核心已接受全部关闭请求，列表将随下一次真实快照刷新。', 'The core accepted the clear request; the list refreshes with the next live snapshot.');
      await this.refreshAfterConnectionChange();
    } catch (error) {
      this.connError = L(this.lang, '关闭全部连接失败：', 'Failed to clear connections: ') + displayError(error, this.lang);
    } finally {
      this.connBusy = false;
    }
  }

  @Builder
  private connectionActions(conn: ConnectionInfo) {
    Button(L(this.lang, '关闭', 'Close'))
      .height(this.fs(28)).padding({ left: 10, right: 10 }).borderRadius(7)
      .fontSize(this.fs(12)).fontColor(this.p().danger).backgroundColor(this.p().dangerSoft)
      .enabled(this.isConnected() && !this.connBusy && !this.snap.connectionsFailed)
      .opacity(this.isConnected() && !this.connBusy ? 1 : 0.45)
      .onClick(() => { this.confirmCloseConnection(conn); })
  }

  @Builder
  private connectionTraffic(conn: ConnectionInfo, compactView: boolean) {
    Column({ space: 2 }) {
      Text('↑ ' + formatBytes(conn.upload) + '   ↓ ' + formatBytes(conn.download))
        .fontSize(this.fs(12)).fontColor(this.p().text).textAlign(compactView ? TextAlign.Start : TextAlign.End)
      if (this.optionalRate(conn.curUpload) !== null || this.optionalRate(conn.curDownload) !== null) {
        Text('↑ ' + (this.optionalRate(conn.curUpload) ?? '—') + '   ↓ ' + (this.optionalRate(conn.curDownload) ?? '—'))
          .fontSize(this.fs(11)).fontColor(this.p().muted).textAlign(compactView ? TextAlign.Start : TextAlign.End)
      }
      Text(L(this.lang, '累计 ↑ 上传 / ↓ 下载', 'Total ↑ up / ↓ down')).fontSize(this.fs(10)).fontColor(this.p().muted)
    }.alignItems(compactView ? HorizontalAlign.Start : HorizontalAlign.End)
  }

  @Builder
  private compactConnectionCard(conn: ConnectionInfo) {
    Column({ space: 8 }) {
      Row({ space: 8 }) {
        Column({ space: 2 }) {
          Text(this.connectionHost(conn)).fontSize(this.fs(14)).fontWeight(FontWeight.Medium).fontColor(this.p().text)
            .maxLines(2).textOverflow({ overflow: TextOverflow.Ellipsis })
          if (this.connectionDestination(conn).length > 0) {
            Text(this.connectionDestination(conn)).fontSize(this.fs(11)).fontColor(this.p().muted)
              .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
          }
        }.layoutWeight(1).alignItems(HorizontalAlign.Start)
        this.connectionActions(conn)
      }.width('100%').alignItems(VerticalAlign.Top)
      Text(L(this.lang, '规则', 'Rule') + '  ' + this.connectionRule(conn)).fontSize(this.fs(12)).fontColor(this.p().secondary)
      Text(L(this.lang, '链路', 'Chain') + '  ' + this.connectionChains(conn)).fontSize(this.fs(12)).fontColor(this.p().secondary)
      Row({ space: 8 }) {
        Column() { this.connectionTraffic(conn, true) }.layoutWeight(1).alignItems(HorizontalAlign.Start)
        Text(L(this.lang, '开始 ', 'Since ') + this.connectionStarted(conn)).fontSize(this.fs(11)).fontColor(this.p().muted)
      }.width('100%').alignItems(VerticalAlign.Bottom)
    }.width('100%').padding(12).backgroundColor(this.p().surface).borderRadius(12)
    .border({ width: 1, color: this.p().border }).alignItems(HorizontalAlign.Start)
  }

  private connectionApp(conn: ConnectionInfo): string {
    return conn.metadata && conn.metadata.process && conn.metadata.process.length > 0
      ? conn.metadata.process : L(this.lang, '未归属', 'Unknown');
  }

  private filteredConnections(): ConnectionInfo[] {
    const q = this.connectionQuery.trim().toLowerCase();
    if (!this.isConnected()) return [];
    return this.snap.activeConnections.filter((c: ConnectionInfo): boolean => q.length === 0 ||
      (this.connectionHost(c) + ' ' + this.connectionRule(c) + ' ' + this.connectionApp(c) + ' ' +
      this.connectionChains(c)).toLowerCase().includes(q));
  }

  @Builder
  private wideConnectionRow(conn: ConnectionInfo) {
    Row({ space: 8 }) {
      Text(this.connectionHost(conn)).fontSize(this.fs(13)).fontWeight(FontWeight.Medium).fontColor(this.p().text)
        .maxLines(2).textOverflow({ overflow: TextOverflow.Ellipsis }).layoutWeight(2)
      Text(this.connectionApp(conn)).fontSize(this.fs(12)).fontColor(this.p().secondary).maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis }).layoutWeight(1)
      Text(formatBytes(conn.download)).fontSize(this.fs(12)).fontColor(this.p().text).layoutWeight(1)
      Text(formatBytes(conn.upload)).fontSize(this.fs(12)).fontColor(this.p().text).layoutWeight(1)
      Text(this.connectionRule(conn)).fontSize(this.fs(12)).fontColor(this.p().secondary).layoutWeight(2).maxLines(2).textOverflow({ overflow: TextOverflow.Ellipsis })
      Text(this.connectionChains(conn)).fontSize(this.fs(12)).fontColor(this.p().secondary).layoutWeight(2).maxLines(2).textOverflow({ overflow: TextOverflow.Ellipsis })
      Row() { this.connectionActions(conn) }.width(this.fs(68)).justifyContent(FlexAlign.End)
    }.width('100%').padding({ left: 10, right: 10, top: 10, bottom: 10 })
      .border({ width: { bottom: 1 }, color: this.p().border }).alignItems(VerticalAlign.Center)
  }

  @Builder
  private connectionTableHeader() {
    Row({ space: 8 }) {
      Text(L(this.lang, '目标', 'Target')).fontSize(this.fs(12)).fontColor(this.p().secondary).layoutWeight(2)
      Text(L(this.lang, '应用', 'App')).fontSize(this.fs(12)).fontColor(this.p().secondary).layoutWeight(1)
      Text(L(this.lang, '下载', 'Download')).fontSize(this.fs(12)).fontColor(this.p().secondary).layoutWeight(1)
      Text(L(this.lang, '上传', 'Upload')).fontSize(this.fs(12)).fontColor(this.p().secondary).layoutWeight(1)
      Text(L(this.lang, '规则', 'Rule')).fontSize(this.fs(12)).fontColor(this.p().secondary).layoutWeight(2)
      Text(L(this.lang, '代理', 'Proxy')).fontSize(this.fs(12)).fontColor(this.p().secondary).layoutWeight(2)
      Text(L(this.lang, '操作', 'Action')).fontSize(this.fs(12)).fontColor(this.p().secondary).width(this.fs(68)).textAlign(TextAlign.End)
    }.width('100%').padding(10).backgroundColor(this.p().input)
  }

  @Builder
  private connectionsPane() {
    Scroll() {
      Column({ space: 12 }) {
        Row({ space: 10 }) {
          Column({ space: 3 }) {
            Text(L(this.lang, '活动连接', 'Active connections')).fontSize(this.fs(17)).fontWeight(FontWeight.Bold).fontColor(this.p().text)
            Text(L(this.lang, '仅展示本次会话接管流量', 'Traffic handled in this session only')).fontSize(this.fs(12)).fontColor(this.p().secondary)
          }.layoutWeight(1).alignItems(HorizontalAlign.Start)
          TextInput({ placeholder: L(this.lang, '搜索目标或规则', 'Search target or rule'), text: this.connectionQuery })
            .width(this.compact ? 130 : 190).height(34).fontSize(this.fs(12)).fontColor(this.p().text)
            .backgroundColor(this.p().surface).border({ width: 1, color: this.p().border }).borderRadius(8)
            .onChange((value: string) => { this.connectionQuery = value; })
          Button(L(this.lang, '刷新', 'Refresh')).type(ButtonType.Normal)
            .height(this.fs(34)).padding({ left: 12, right: 12 }).borderRadius(9).fontSize(this.fs(12))
            .fontColor(this.p().accent).backgroundColor(this.p().input)
            .enabled(this.isConnected() && !this.connBusy)
            .onClick(() => { void this.refreshConnections(); })
          Button(L(this.lang, '断开全部', 'Close all')).type(ButtonType.Normal)
            .height(this.fs(34)).padding({ left: 12, right: 12 }).borderRadius(9).fontSize(this.fs(12))
            .fontColor(this.p().danger).backgroundColor(this.p().input)
            .enabled(this.isConnected() && !this.connBusy && !this.snap.connectionsFailed && this.snap.activeConnections.length > 0)
            .onClick(() => { this.confirmClearConnections(); })
        }.width('100%').alignItems(VerticalAlign.Center)
        if (this.snap.connectionsFailed) {
          this.banner(L(this.lang, '连接列表刷新失败，已有记录可能过期。请点“刷新”重试。',
            'Could not load connections. Previous results may be stale. Select Refresh to retry.'), 'danger')
        }
        if (this.connNotice.length > 0) { this.banner(this.connNotice, 'success') }
        if (this.connError.length > 0) { this.banner(this.connError, 'danger') }
        Divider().color(this.p().border)
        this.connectionTableHeader()
        if (this.snap.connectionsFailed && this.snap.activeConnections.length === 0) {
          Blank().height(12)
        } else if (this.filteredConnections().length === 0) {
          Text(this.connectionQuery.trim().length > 0 && this.isConnected() ?
            L(this.lang, '没有匹配的连接', 'No matching connections') : L(this.lang, '暂无活动连接', 'No active connections'))
            .fontSize(this.fs(13)).fontColor(this.p().secondary).width('100%').padding(12).textAlign(TextAlign.End)
          if (this.snap.phase === 'error' && this.snap.error.length > 0) {
            Text(safeErrorDisplay(this.snap.error, this.lang)).fontSize(this.fs(12)).fontColor(this.p().danger)
          }
        } else {
          ForEach(this.filteredConnections(), (conn: ConnectionInfo) => {
            this.wideConnectionRow(conn)
          }, (conn: ConnectionInfo) => conn.id + ':' + conn.download.toString() + ':' + conn.upload.toString())
        }
      }.width('100%').padding(18).backgroundColor(this.p().surface).border({ width: 1, color: this.p().border }).borderRadius(13).alignItems(HorizontalAlign.Start)
    }.width('100%').layoutWeight(1).align(Alignment.Top).scrollBar(BarState.Auto).edgeEffect(EdgeEffect.Spring)
  }

  // ————————————————————————— 日志 —————————————————————————

  private wantsLogs(): boolean {
    return this.active && this.appForeground && !this.logPaused && this.tab === 'logs';
  }

  private clearLogTimer(): void {
    if (this.logTimer !== -1) { clearInterval(this.logTimer); this.logTimer = -1; }
  }

  private armLogTimer(): void {
    this.clearLogTimer();
    if (!this.logAuto || !this.wantsLogs()) return;
    this.logTimer = setInterval(() => { this.flushLogs(); }, this.logInterval * 1000);
  }

  private syncLogSubscription(): void {
    const wanted = this.wantsLogs();
    const wasAttached = this.logObserverAttached;
    if (wanted) {
      if (!wasAttached) this.client.onMessage(this.logPushListener);
      this.logObserverAttached = true;
      this.logError = '';
      this.logStatus = this.client.getState() === ClashClientState.Connected ? 'starting' : 'unavailable';
      this.armLogTimer();
    } else {
      if (wasAttached) this.client.offMessage(this.logPushListener);
      this.logObserverAttached = false;
      this.clearLogTimer();
      this.logBuffer = [];
      this.logStatus = 'off';
      this.logError = '';
      if (!wasAttached) return;
    }
    const client = this.client;
    this.logQueue = this.logQueue.then(async (): Promise<void> => {
      const nowWanted = this.wantsLogs();
      if (client.getState() !== ClashClientState.Connected) {
        if (nowWanted) this.logStatus = 'unavailable';
        return;
      }
      await client.request(nowWanted ? RpcMethod.SetLogObserver : RpcMethod.StopLogObserver);
      if (nowWanted && this.wantsLogs()) this.logStatus = 'live';
      else if (!nowWanted) this.logStatus = 'off';
    }).catch((error: Object) => {
      if (this.wantsLogs()) {
        this.logStatus = 'error';
        this.logError = safeErrorDisplay(errorText(error), this.lang);
      }
    });
  }

  private receiveLogPush(result: RpcResult): void {
    if (!this.logObserverAttached || !this.wantsLogs()) return;
    if (result.key !== 0 || result.method !== RpcMethod.SetLogObserver || !result.result || result.result.length === 0) return;
    const entry = parseMonitorLog(result.result, this.logNextId);
    if (!entry) return;
    this.logNextId++;
    this.logBuffer.push(entry);
    if (this.logBuffer.length > MAX_LOG_ROWS) this.logBuffer.splice(0, this.logBuffer.length - MAX_LOG_ROWS);
  }

  private rebuildLogView(): void {
    const view: LogViewEntry[] = [];
    const query = this.logQuery.trim().toLowerCase();
    for (let i = 0; i < this.logEntries.length; i++) {
      const entry = this.logEntries[i];
      if (!matchesLogLevel(entry.level, this.logLevel)) continue;
      // 开启脱敏时只渲染固定白名单词，绝不在原文上做局部替换；关闭后按用户显式选择显示原文。
      const payload = this.logMask ? redactDesktopLogPayload(entry.payload, this.lang) : entry.payload;
      if (query.length > 0 && payload.toLowerCase().indexOf(query) < 0) continue;
      view.push({ id: entry.id, level: entry.level, time: entry.time, payload: payload.length > 0 ? payload : '—' });
    }
    this.logShownCount = view.length;
    this.logStoredCount = this.logEntries.length;
    this.logSource.setItems(view);
  }

  private flushLogs(): void {
    if (this.logBuffer.length === 0) {
      this.logStoredCount = this.logEntries.length;
      return;
    }
    const combined = this.logEntries.concat(this.logBuffer);
    this.logEntries = combined.length > MAX_LOG_ROWS ? combined.slice(combined.length - MAX_LOG_ROWS) : combined;
    this.logBuffer = [];
    this.rebuildLogView();
  }

  private clearLogDisplay(): void {
    this.logEntries = [];
    this.logBuffer = [];
    this.rebuildLogView();
  }

  private toggleLogPause(): void {
    this.logPaused = !this.logPaused;
    if (this.logPaused) this.logBuffer = [];
    this.syncLogSubscription();
  }

  private persistLogPrefs(): void {
    this.onLogPrefsChanged(this.logAuto, this.logInterval, this.logLevel, this.logMask);
  }

  private toggleLogAuto(): void {
    this.logAuto = !this.logAuto;
    this.persistLogPrefs();
    if (this.logAuto) this.armLogTimer(); else this.clearLogTimer();
  }

  private chooseLogInterval(seconds: number): void {
    if (LOG_INTERVALS.indexOf(seconds) < 0) return;
    this.logInterval = seconds;
    this.persistLogPrefs();
    if (this.logAuto && this.wantsLogs()) this.armLogTimer();
  }

  private setLogLevel(level: string): void {
    if (LOG_LEVEL_FILTERS.indexOf(level) < 0) return;
    this.logLevel = level;
    this.persistLogPrefs();
    this.rebuildLogView();
  }

  private toggleLogMask(): void {
    this.logMask = !this.logMask;
    this.persistLogPrefs();
    this.rebuildLogView();
  }

  private onLogQuery(value: string): void {
    this.logQuery = value;
    this.rebuildLogView();
  }

  private logStatusText(): string {
    if (this.logPaused) return L(this.lang, '已暂停接收', 'Paused');
    if (this.tab !== 'logs') return L(this.lang, '未在此页接收', 'Not receiving on this page');
    if (!this.active) return L(this.lang, '页面非活动', 'Page inactive');
    if (this.logStatus === 'starting') return L(this.lang, '正在启动日志订阅…', 'Starting log subscription…');
    if (this.logStatus === 'live') return L(this.lang, '已订阅核心日志（key=0）', 'Subscribed to core logs (key=0)');
    if (this.logStatus === 'unavailable') return L(this.lang, '核心未连接，未订阅', 'Core not connected; not subscribed');
    if (this.logStatus === 'error') return L(this.lang, '日志订阅失败', 'Log subscription failed');
    return L(this.lang, '未订阅', 'Not subscribed');
  }

  private logStatusColor(): string {
    const p = this.p();
    if (this.logStatus === 'live' && !this.logPaused) return p.success;
    if (this.logStatus === 'error') return p.danger;
    if (this.logStatus === 'starting' && !this.logPaused) return p.warning;
    return p.muted;
  }

  private intervalLabel(seconds: number): string {
    return seconds === 1 ? L(this.lang, '实时 · 1秒', 'Live · 1s') : L(this.lang, seconds.toString() + '秒', seconds.toString() + 's');
  }

  private levelLabel(level: string): string {
    if (level === 'debug') return L(this.lang, '调试', 'Debug');
    if (level === 'info') return L(this.lang, '信息', 'Info');
    if (level === 'warning') return L(this.lang, '警告', 'Warning');
    if (level === 'error') return L(this.lang, '错误', 'Error');
    return L(this.lang, '全部', 'All');
  }

  private logLevelColor(level: string): string {
    const p = this.p();
    if (level === 'error') return p.danger;
    if (level === 'warning') return p.warning;
    if (level === 'debug') return p.muted;
    return p.accentStrong;
  }

  private logLevelSoft(level: string): string {
    const p = this.p();
    if (level === 'error') return p.dangerSoft;
    if (level === 'warning') return p.warningSoft;
    if (level === 'debug') return p.surfaceAlt;
    return p.accentSoft;
  }

  private chipOutline(active: boolean): string {
    return active ? this.p().accent : this.p().border;
  }

  private chipFill(active: boolean): string {
    return active ? this.p().accentSoft : this.p().surface;
  }

  private chipInk(active: boolean): string {
    return active ? this.p().accentStrong : this.p().secondary;
  }

  @Builder
  private logRow(item: LogViewEntry) {
    ListItem() {
      Row({ space: 8 }) {
        Text(item.time).fontSize(this.fs(11)).fontColor(this.p().muted).width(this.fs(62)).padding({ top: 1 })
        Text(item.level.toUpperCase()).fontSize(this.fs(10)).fontWeight(FontWeight.Bold)
          .fontColor(this.logLevelColor(item.level)).backgroundColor(this.logLevelSoft(item.level))
          .textAlign(TextAlign.Center).width(this.fs(58)).padding({ top: 2, bottom: 2 }).borderRadius(4)
        Text(item.payload).fontSize(this.fs(12)).fontColor(this.p().text).layoutWeight(1)
          .maxLines(this.compact ? 5 : 4).textOverflow({ overflow: TextOverflow.Ellipsis })
      }.width('100%').alignItems(VerticalAlign.Top).padding({ left: 8, right: 8, top: 7, bottom: 7 })
    }.width('100%').backgroundColor(this.p().surface)
  }

  @Builder
  private logsPane() {
    Column({ space: 10 }) {
      Column({ space: 8 }) {
        Flex({ wrap: FlexWrap.Wrap, alignItems: ItemAlign.Center }) {
          Row({ space: 6 }) {
            Text('●').fontSize(this.fs(10)).fontColor(this.logStatusColor())
            Text(this.logStatusText()).fontSize(this.fs(12)).fontWeight(FontWeight.Medium).fontColor(this.logStatusColor())
            DesktopHelpTip({ message: this.lang === 'zh' ? '说明：内核日志先写入原生有界内存缓冲，再由主窗口分批拉取并通过 SetLogObserver 显示；缓冲有容量上限且不落盘。本页没有磁盘日志读取或删除接口，脱敏仅作用于显示。' : 'Note: core logs go into a bounded in-memory native buffer, then the main window drains them in batches for display via SetLogObserver. The buffer is capped and not persisted. This page has no API to read or delete disk logs; masking only affects the display.', title: L(this.lang, '日志来源与保留', 'Log source and retention'), lang: this.lang, dark: this.dark, fontScale: this.fontScale })
            Text(L(this.lang, ' · 显示 ' + this.logShownCount + ' / 已缓存 ' + this.logStoredCount + ' / 上限 ' + MAX_LOG_ROWS, ' · showing ' + this.logShownCount + ' / stored ' + this.logStoredCount + ' / max ' + MAX_LOG_ROWS))
              .fontSize(this.fs(12)).fontColor(this.p().secondary)
          }.margin({ right: 10, bottom: 4 })
          Button(this.logPaused ? L(this.lang, '恢复接收', 'Resume') : L(this.lang, '暂停', 'Pause'))
            .height(this.fs(30)).padding({ left: 11, right: 11 }).borderRadius(8).fontSize(this.fs(12))
            .fontColor(this.p().text).backgroundColor(this.p().surface).border({ width: 1, color: this.p().borderStrong })
            .margin({ right: 6, bottom: 4 }).onClick(() => { this.toggleLogPause(); })
          Button(this.logAuto ? L(this.lang, '自动合批：开', 'Auto batch: on') : L(this.lang, '自动合批：关', 'Auto batch: off'))
            .height(this.fs(30)).padding({ left: 11, right: 11 }).borderRadius(8).fontSize(this.fs(12))
            .fontColor(this.logAuto ? this.p().accentStrong : this.p().secondary).backgroundColor(this.logAuto ? this.p().accentSoft : this.p().surface)
            .border({ width: 1, color: this.chipOutline(this.logAuto) }).margin({ right: 6, bottom: 4 })
            .onClick(() => { this.toggleLogAuto(); })
          Button(L(this.lang, '手动刷新', 'Flush now')).height(this.fs(30)).padding({ left: 11, right: 11 }).borderRadius(8).fontSize(this.fs(12))
            .fontColor(this.p().text).backgroundColor(this.p().surface).border({ width: 1, color: this.p().borderStrong })
            .enabled(this.wantsLogs() && this.logStatus === 'live').opacity(this.wantsLogs() && this.logStatus === 'live' ? 1 : 0.45)
            .margin({ right: 6, bottom: 4 }).onClick(() => { this.flushLogs(); })
          Button(this.logMask ? L(this.lang, '脱敏：开', 'Mask: on') : L(this.lang, '脱敏：关', 'Mask: off'))
            .height(this.fs(30)).padding({ left: 11, right: 11 }).borderRadius(8).fontSize(this.fs(12))
            .fontColor(this.logMask ? this.p().success : this.p().warning).backgroundColor(this.logMask ? this.p().successSoft : this.p().warningSoft)
            .border({ width: 1, color: this.logMask ? this.p().success : this.p().warning }).margin({ right: 6, bottom: 4 })
            .onClick(() => { this.toggleLogMask(); })
          Button(L(this.lang, '清空显示', 'Clear view')).height(this.fs(30)).padding({ left: 11, right: 11 }).borderRadius(8).fontSize(this.fs(12))
            .fontColor(this.p().danger).backgroundColor(this.p().surface).border({ width: 1, color: this.p().borderStrong })
            .enabled(this.logStoredCount > 0 || this.logBuffer.length > 0).opacity(this.logStoredCount > 0 || this.logBuffer.length > 0 ? 1 : 0.45)
            .margin({ bottom: 4 }).onClick(() => { this.clearLogDisplay(); })
        }.width('100%')
        Flex({ wrap: FlexWrap.Wrap, alignItems: ItemAlign.Center }) {
          Text(L(this.lang, '合批间隔', 'Batch interval') + '  ').fontSize(this.fs(12)).fontColor(this.p().muted).margin({ right: 2, bottom: 4 })
          ForEach(LOG_INTERVALS, (seconds: number) => {
            Button(this.intervalLabel(seconds)).height(this.fs(27)).padding({ left: 9, right: 9 }).borderRadius(7).fontSize(this.fs(11))
              .fontColor(this.chipInk(this.logInterval === seconds)).backgroundColor(this.chipFill(this.logInterval === seconds))
              .border({ width: 1, color: this.chipOutline(this.logInterval === seconds) }).margin({ right: 5, bottom: 4 })
              .onClick(() => { this.chooseLogInterval(seconds); })
          }, (seconds: number) => seconds.toString())
          Text(L(this.lang, '  级别（最低）', '  Level (minimum)')).fontSize(this.fs(12)).fontColor(this.p().muted).margin({ bottom: 4 })
          ForEach(LOG_LEVEL_FILTERS, (level: string) => {
            Button(this.levelLabel(level)).height(this.fs(27)).padding({ left: 9, right: 9 }).borderRadius(7).fontSize(this.fs(11))
              .fontColor(this.chipInk(this.logLevel === level)).backgroundColor(this.chipFill(this.logLevel === level))
              .border({ width: 1, color: this.chipOutline(this.logLevel === level) }).margin({ left: 5, bottom: 4 })
              .onClick(() => { this.setLogLevel(level); })
          }, (level: string) => level)
        }.width('100%')
        TextInput({ text: this.logQuery, placeholder: L(this.lang, '按文本过滤当前显示的日志…', 'Filter visible log text…') })
          .height(this.fs(34)).fontSize(this.fs(12)).fontColor(this.p().text).backgroundColor(this.p().input)
          .placeholderColor(this.p().muted).placeholderFont({ size: this.fs(12) }).borderRadius(8)
          .border({ width: 1, color: this.p().border }).padding({ left: 10, right: 10 })
          .onChange((value: string) => { this.onLogQuery(value); })
      }.width('100%').padding(this.compact ? 10 : 12).backgroundColor(this.p().surface).borderRadius(12).border({ width: 1, color: this.p().border })
      if (this.logError.length > 0) { this.banner(L(this.lang, '日志订阅错误：', 'Log subscription error: ') + this.logError, 'danger') }
      if (this.logPaused) { this.banner(L(this.lang, '日志已暂停：已停止接收并丢弃未合批的缓冲，已显示条目保留；点击“恢复接收”会重新订阅。', 'Logs are paused: receiving is stopped and unbatched buffer is dropped while visible entries remain. Resume to subscribe again.'), 'warning') }
      Text(L(this.lang, this.logAuto ? '自动合批每 ' + this.logInterval + ' 秒刷新一次；“实时”即 1 秒合批。清空只清本页内存显示，不删除磁盘日志；暂停会丢弃未合批缓冲。' : '自动合批已关闭：日志仍在接收并进入最多 500 条的未刷新缓冲，点击“手动刷新”才写入显示；暂停会丢弃未合批缓冲。', this.logAuto ? 'Auto batches every ' + this.logInterval + 's; Live means 1s batching. Clear only wipes this page memory, not disk logs; pause drops unbatched buffer.' : 'Auto is off: logs are still received into a pending buffer of at most 500 entries and shown only on Flush now; pause drops the unbatched buffer.'))
        .fontSize(this.fs(11)).fontColor(this.p().muted)
      if (this.logMask) {
        Text(L(this.lang, '脱敏开启时仅保留白名单内的级别、协议与通用动作词；IP、域名、节点名、URI、参数与凭据等其余内容统一折叠为“已脱敏”。关闭脱敏将直接显示核心推送的原始内容，可能含目标地址与节点名。', 'With masking on, only allowlisted severity, protocol and generic action words remain; IPs, domains, node names, URIs, parameters and credentials are collapsed to [redacted]. Turning masking off shows raw core payloads, which may contain destinations and node names.'))
          .fontSize(this.fs(11)).fontColor(this.p().muted)
      }
      if (this.logStoredCount === 0) {
        Column({ space: 5 }) {
          Text(this.logPaused ? L(this.lang, '日志接收已暂停', 'Log receiving is paused') : L(this.lang, '尚无已显示的日志', 'No log entries displayed yet'))
            .fontSize(this.fs(14)).fontWeight(FontWeight.Medium).fontColor(this.p().text)
          Text(this.logPaused ? L(this.lang, '点击“恢复接收”重新建立核心订阅；若核心未连接则不会收到日志。', 'Select Resume to subscribe again; no logs arrive while the core is disconnected.') : L(this.lang, '进入本页且核心已连接时自动订阅；每到达一个合批间隔或点击“手动刷新”后才追加显示。', 'The page subscribes automatically when active and the core is ready; entries appear on each batch interval or Flush now.'))
            .fontSize(this.fs(12)).fontColor(this.p().secondary)
        }.width('100%').layoutWeight(1).justifyContent(FlexAlign.Center).backgroundColor(this.p().surface).borderRadius(12)
        .border({ width: 1, color: this.p().border })
      } else {
        Column() {
          Row({ space: 8 }) {
            Text(L(this.lang, '时间', 'Time')).fontSize(this.fs(11)).fontColor(this.p().muted).width(this.fs(62))
            Text(L(this.lang, '级别', 'Level')).fontSize(this.fs(11)).fontColor(this.p().muted).width(this.fs(58))
            Text(L(this.lang, '消息', 'Message')).fontSize(this.fs(11)).fontColor(this.p().muted).layoutWeight(1)
          }.width('100%').padding({ left: 8, right: 8, top: 7, bottom: 7 }).backgroundColor(this.p().surfaceAlt)
          List({ space: 0 }) {
            LazyForEach(this.logSource, (item: LogViewEntry) => {
              this.logRow(item)
            }, (item: LogViewEntry) => item.id.toString())
          }.width('100%').layoutWeight(1).cachedCount(8).scrollBar(BarState.Auto).edgeEffect(EdgeEffect.Spring)
          .divider({ strokeWidth: 1, color: this.p().border })
        }.width('100%').layoutWeight(1).backgroundColor(this.p().surface).borderRadius(12).border({ width: 1, color: this.p().border }).clip(true)
      }
    }.width('100%').height('100%')
  }

  // ————————————————————————— 诊断 —————————————————————————

  private unknownText(): string { return L(this.lang, '未知（核心未报告）', 'Unknown (not reported)'); }

  private diagVersion(): string { return this.snap.version.length > 0 ? this.snap.version : this.unknownText(); }
  private diagPort(): string { return this.snap.port > 0 ? this.snap.port.toString() : L(this.lang, '未知（未报告）', 'Unknown (not reported)'); }
  private diagMode(): string { return this.snap.mode.length > 0 ? modeLabel(this.snap.mode, this.lang) + ' (' + this.snap.mode + ')' : this.unknownText(); }
  private diagProfile(): string { return this.snap.profileName.length > 0 ? this.snap.profileName : this.unknownText(); }
  private diagLastError(): string { return this.snap.error.length > 0 ? safeErrorDisplay(this.snap.error, this.lang) : L(this.lang, '无', 'None'); }
  private diagMemory(): string { return this.snap.memory > 0 ? formatBytes(this.snap.memory) : this.unknownText(); }

  private async copyDiagnostics(): Promise<void> {
    if (this.diagBusy) return;
    this.diagBusy = true;
    this.diagNotice = '';
    this.diagError = '';
    try {
      const text = buildDiagnosticsText(this.snap, this.lang, Date.now());
      await pasteboard.getSystemPasteboard().setData(pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, text));
      this.diagNotice = L(this.lang, '脱敏诊断已复制到系统剪贴板；未上传网络。', 'Sanitized diagnostics copied to the system clipboard; nothing was uploaded.');
    } catch (error) {
      this.diagError = L(this.lang, '复制诊断失败：', 'Failed to copy diagnostics: ') + displayError(error, this.lang);
    } finally {
      this.diagBusy = false;
    }
  }

  private async saveDiagnostics(): Promise<void> {
    if (this.diagBusy) return;
    this.diagBusy = true;
    this.diagNotice = '';
    this.diagError = '';
    try {
      const text = buildDiagnosticsText(this.snap, this.lang, Date.now());
      const saved = await exportDiagnostics(this.context, text);
      if (saved) this.diagNotice = L(this.lang, '脱敏诊断文本已由系统文件选择器保存到本地；未上传网络。', 'Sanitized diagnostics saved locally through the system document picker; nothing was uploaded.');
    } catch (error) {
      const detail = error as MonitorErrorWithCode;
      const code = detail && detail.code !== undefined ? ' [' + String(detail.code) + ']' : '';
      this.diagError = L(this.lang, '导出诊断失败：', 'Failed to export diagnostics: ') + displayError(error, this.lang) + code;
    } finally {
      this.diagBusy = false;
    }
  }

  @Builder
  private diagRow(label: string, value: string, tone: string) {
    Row({ space: 10 }) {
      Text(label).fontSize(this.fs(12)).fontColor(this.p().muted).width(this.fs(this.compact ? 104 : 150))
      Text(value).fontSize(this.fs(13)).fontColor(tone === 'normal' ? this.p().text : this.toneText(tone)).fontWeight(FontWeight.Medium)
        .layoutWeight(1).maxLines(3).textOverflow({ overflow: TextOverflow.Ellipsis })
    }.width('100%').padding({ top: 9, bottom: 9, left: 12, right: 12 }).alignItems(VerticalAlign.Top)
    .border({ width: { bottom: 1 }, color: this.p().border })
  }

  @Builder
  private diagnosticsPane() {
    Scroll() {
      Column({ space: 12 }) {
        Row({ space: 10 }) {
          Column({ space: 3 }) {
            Row({ space: 7 }) {
              Text(L(this.lang, '桌面核心诊断快照', 'Desktop core diagnostic snapshot')).fontSize(this.fs(16)).fontWeight(FontWeight.Medium).fontColor(this.p().text)
              DesktopHelpTip({ message: L(this.lang, '以下字段直接来自已订阅的真实快照，仅供本机查看。复制与导出采用严格白名单：配置名、所选策略与节点名、活动出口名、错误正文和凭据全部省略，仅保留枚举状态、数量、白名单版本标识和安全错误码；不上传网络。', 'These fields come directly from the live subscribed snapshot and stay on this device. Copy/export use a strict allowlist: profile names, selected policies and node names, active egress names, raw error details and credentials are omitted; only enum states, counts, allowlisted version tokens and safe error codes remain. Nothing is uploaded.') + '\n\n' + L(this.lang, '说明：快照约每秒采样，连接断开或核心重启时部分字段可能为空或暂时滞后，这表示核心未报告，不代表指标为零。诊断不运行新的核心命令。', 'Note: snapshots sample about once per second; fields may be empty or briefly stale across disconnects or restarts, meaning not reported rather than zero. Diagnostics run no new core commands.'), title: L(this.lang, '诊断快照与脱敏', 'Diagnostic scope and redaction'), lang: this.lang, dark: this.dark, fontScale: this.fontScale })
            }.alignItems(VerticalAlign.Center)
          }.layoutWeight(1).alignItems(HorizontalAlign.Start)
          if (!this.compact) {
            Row({ space: 8 }) {
              Button(L(this.lang, '复制脱敏诊断', 'Copy sanitized')).height(this.fs(34)).padding({ left: 12, right: 12 }).borderRadius(9).fontSize(this.fs(12))
                .fontColor(this.p().accentStrong).backgroundColor(this.p().accentSoft).border({ width: 1, color: this.p().accent })
                .enabled(!this.diagBusy).opacity(this.diagBusy ? 0.45 : 1).onClick(() => { void this.copyDiagnostics(); })
              Button(L(this.lang, '导出 .txt', 'Export .txt')).height(this.fs(34)).padding({ left: 12, right: 12 }).borderRadius(9).fontSize(this.fs(12))
                .fontColor(this.p().secondary).backgroundColor(this.p().surface).border({ width: 1, color: this.p().borderStrong })
                .enabled(!this.diagBusy).opacity(this.diagBusy ? 0.45 : 1).onClick(() => { void this.saveDiagnostics(); })
            }.alignItems(VerticalAlign.Center)
          }
        }.width('100%').alignItems(VerticalAlign.Center)
        if (this.compact) {
          Flex({ wrap: FlexWrap.Wrap, alignItems: ItemAlign.Center }) {
            Button(L(this.lang, '复制脱敏诊断', 'Copy sanitized')).height(this.fs(34)).padding({ left: 12, right: 12 }).borderRadius(9).fontSize(this.fs(12))
              .fontColor(this.p().accentStrong).backgroundColor(this.p().accentSoft).border({ width: 1, color: this.p().accent })
              .enabled(!this.diagBusy).opacity(this.diagBusy ? 0.45 : 1).margin({ right: 8, bottom: 6 }).onClick(() => { void this.copyDiagnostics(); })
            Button(L(this.lang, '导出 .txt', 'Export .txt')).height(this.fs(34)).padding({ left: 12, right: 12 }).borderRadius(9).fontSize(this.fs(12))
              .fontColor(this.p().secondary).backgroundColor(this.p().surface).border({ width: 1, color: this.p().borderStrong })
              .enabled(!this.diagBusy).opacity(this.diagBusy ? 0.45 : 1).margin({ bottom: 6 }).onClick(() => { void this.saveDiagnostics(); })
          }.width('100%')
        }
        if (this.diagNotice.length > 0) { this.banner(this.diagNotice, 'success') }
        if (this.diagError.length > 0) { this.banner(this.diagError, 'danger') }
        Column() {
          this.diagRow(L(this.lang, '核心阶段', 'Core phase'), this.phaseText() + ' · ' + this.snap.phase, this.snap.phase === 'error' ? 'danger' : (this.snap.phase === 'connected' ? 'success' : 'normal'))
          this.diagRow(L(this.lang, '接入方式', 'Access path'), this.kindText(this.snap.kind), 'normal')
          this.diagRow(L(this.lang, '本地端口', 'Local port'), this.diagPort(), 'normal')
          this.diagRow(L(this.lang, '代理模式', 'Proxy mode'), this.diagMode(), 'normal')
          this.diagRow(L(this.lang, '核心版本', 'Core version'), this.diagVersion(), 'normal')
          this.diagRow(L(this.lang, '当前配置', 'Active profile'), this.diagProfile(), 'normal')
          this.diagRow(L(this.lang, '所选节点 / 策略', 'Selected node / policy'), this.snap.selectedRoute || this.unknownText(), 'normal')
          this.diagRow(L(this.lang, '活动连接出口', 'Active-flow egress'), this.snap.currentNode === MULTIPLE_ACTIVE_EGRESSES ? L(this.lang, '多个出口 / 含未归因连接', 'Multiple / partly unattributed') : this.snap.currentNode || this.unknownText(), 'normal')
          this.diagRow(L(this.lang, '最近错误', 'Last error'), this.diagLastError(), this.snap.error.length > 0 ? 'danger' : 'normal')
          this.diagRow(L(this.lang, '活动连接数', 'Active connections'), this.snap.connectionsFailed ? '—' : this.snap.connections.toString(), 'normal')
          this.diagRow(L(this.lang, '核心内存占用', 'Core memory usage'), this.diagMemory(), 'normal')
        }.width('100%').backgroundColor(this.p().surface).borderRadius(12).border({ width: 1, color: this.p().border }).padding({ top: 2, bottom: 2 }).clip(true)
      }.width('100%').constraintSize({ maxWidth: 1680 }).padding({ bottom: 16 }).alignItems(HorizontalAlign.Start)
    }.width('100%').layoutWeight(1).align(Alignment.Top).scrollBar(BarState.Auto).edgeEffect(EdgeEffect.Spring)
  }

  // ————————————————————————— 网站测试 —————————————————————————

  private routeIdentity(state: DesktopCoreSnapshot): ProbeRouteIdentity {
    const access = state.kind === 'local' || state.kind === 'tun' ? state.kind : '';
    return {
      access: access, port: access === 'local' && state.port > 0 ? state.port : 0, startedAt: state.startedAt,
      profileId: state.profileId, mode: state.mode, node: state.routeSignature || state.selectedRoute
    };
  }

  // 只比较真实路由身份：配置、用户选择的节点、规则模式、接入方式或本地端口。
  // 当前活动连接的观察出口（currentNode）随流量抖动、统计/版本刷新、快照短暂 error 均不是路由变化。
  private routeChanged(prev: ProbeRouteIdentity, next: ProbeRouteIdentity): boolean {
    if (prev.access !== next.access) return true;
    if (prev.access === 'local' && prev.port > 0 && next.port > 0 && prev.port !== next.port) return true;
    if (prev.startedAt > 0 && next.startedAt > 0 && prev.startedAt !== next.startedAt) return true;
    if (prev.profileId.length > 0 && next.profileId.length > 0 && prev.profileId !== next.profileId) return true;
    if (prev.mode.length > 0 && next.mode.length > 0 && prev.mode !== next.mode) return true;
    if (prev.node.length > 0 && next.node.length > 0 && prev.node !== next.node) return true;
    return false;
  }

  // 首次出现或短暂缺失的字段视为核心上报的补充/缺口，不冒充路由切换；
  // 记住最后一次已知值，这样“已知 A → 缺失 → 已知 B”仍会识别为真实变化。
  private rememberRoute(prev: ProbeRouteIdentity, next: ProbeRouteIdentity, changed: boolean): ProbeRouteIdentity {
    if (changed) return next;
    return {
      access: next.access,
      port: next.port > 0 ? next.port : (next.access === prev.access ? prev.port : 0),
      startedAt: next.startedAt > 0 ? next.startedAt : prev.startedAt,
      profileId: next.profileId.length > 0 ? next.profileId : prev.profileId,
      mode: next.mode.length > 0 ? next.mode : prev.mode,
      node: next.node.length > 0 ? next.node : prev.node
    };
  }

  private probeRouteValid(): boolean {
    if (this.snap.phase !== 'connected' || this.snap.profileId.length === 0 ||
      this.snap.startedAt <= 0 || this.snap.mode.length === 0 ||
      (this.snap.routeSignature || this.snap.selectedRoute).length === 0) return false;
    if (this.snap.kind === 'tun') return true;
    if (this.snap.kind === 'local') return this.snap.port > 0 && this.snap.port <= 65535;
    return false;
  }

  private canStartProbe(): boolean {
    if (!this.active || !this.appForeground || this.probeBusy() || !this.probeRouteValid()) return false;
    return this.client.getState() === ClashClientState.Connected;
  }

  // ClashClient 状态通知比约一秒的快照轮询更及时；通道重建时旧的日志订阅闭包已失效，必须重新 SetLogObserver。
  private handleClientState(state: ClashClientState): void {
    if (state === ClashClientState.Connected) {
      if ((this.wantsLogs() || this.logObserverAttached) &&
        (this.logStatus === 'unavailable' || this.logStatus === 'error')) {
        this.syncLogSubscription();
      }
      return;
    }
    if (this.probeRunning || this.probeSession !== null || this.hasAnyProbeResult()) {
      this.invalidateProbeForRouteChange();
    }
    if (this.wantsLogs()) {
      this.logStatus = 'unavailable';
      this.logError = '';
    }
  }

  private handleSnapshot(state: DesktopCoreSnapshot): void {
    const wasReady = this.probeRouteValid();
    this.snap = state;
    const nextRoute = this.routeIdentity(state);
    const routeChanged = this.routeChanged(this.lastRouteIdentity, nextRoute);
    this.lastRouteIdentity = this.rememberRoute(this.lastRouteIdentity, nextRoute, routeChanged);
    if (routeChanged || (!this.probeRouteValid() && (wasReady || this.probeRunning || this.probeSession !== null))) this.invalidateProbeForRouteChange();
    const ready = state.phase === 'connected';
    if (ready !== this.logCoreReady) {
      this.logCoreReady = ready;
      if ((this.wantsLogs() || this.logObserverAttached) &&
        !(ready && (this.logStatus === 'starting' || this.logStatus === 'live'))) {
        this.syncLogSubscription();
      }
    }
  }

  private freezeOutcome(outcome: ProbeOutcome, stale: boolean): ProbeOutcome {
    return {
      targetId: outcome.targetId, status: outcome.status === 'running' ? 'cancelled' : outcome.status,
      httpStatus: outcome.httpStatus, latencyMs: outcome.latencyMs, dnsMs: outcome.dnsMs, tcpMs: outcome.tcpMs,
      tlsMs: outcome.tlsMs, httpMs: outcome.httpMs, errorCode: outcome.errorCode, errorDetail: outcome.errorDetail,
      checkedAt: outcome.checkedAt, stale: stale
    };
  }

  private invalidateProbeForRouteChange(): void {
    const wasActive = this.probeRunning || this.probeSession !== null || this.hasRunningProbeRow();
    this.probeEpoch++;
    const session = this.probeSession;
    this.probeSession = null;
    if (session) session.cancel();
    this.probeRunning = false;
    if (wasActive) this.probeFinishedAt = Date.now();
    this.probeRows = this.probeRows.map((row: ProbeRow): ProbeRow => {
      if (row.outcome.status === 'idle') return row;
      return { target: row.target, outcome: this.freezeOutcome(row.outcome, true) };
    });
  }

  private hasRunningProbeRow(): boolean {
    for (let i = 0; i < this.probeRows.length; i++) {
      if (this.probeRows[i].outcome.status === 'running') return true;
    }
    return false;
  }

  private probeBusy(): boolean {
    return this.probeRunning || this.hasRunningProbeRow() || this.probeSession !== null;
  }

  private cancelProbes(): void {
    const session = this.probeSession;
    if (!this.probeBusy()) return;
    this.probeEpoch++;
    this.probeSession = null;
    if (session) session.cancel();
    this.probeRunning = false;
    this.probeFinishedAt = Date.now();
    // 只把仍未完成的“测试中”行收敛为已取消；已完成/失败的行及其真实数据、stale 标记原样保留。
    this.probeRows = this.probeRows.map((row: ProbeRow): ProbeRow => {
      if (row.outcome.status !== 'running') return row;
      return { target: row.target, outcome: this.freezeOutcome(row.outcome, row.outcome.stale) };
    });
  }

  private clearProbeResults(): void {
    if (this.probeBusy()) return;
    this.probeEpoch++;
    this.probeRows = initialProbeRows();
    this.probeStartedAt = 0;
    this.probeFinishedAt = 0;
  }

  private setProbeRunning(targetId: string, epoch: number): void {
    if (this.probeEpoch !== epoch) return;
    this.probeRows = this.probeRows.map((row: ProbeRow): ProbeRow => {
      if (row.target.id !== targetId) return row;
      const running = emptyProbeOutcome(targetId, 'running');
      return { target: row.target, outcome: running };
    });
  }

  private setProbeResult(outcome: ProbeOutcome, epoch: number): void {
    if (this.probeEpoch !== epoch) return;
    this.probeRows = this.probeRows.map((row: ProbeRow): ProbeRow => {
      if (row.target.id !== outcome.targetId) return row;
      return { target: row.target, outcome: outcome };
    });
  }

  private fallbackProbeOutcome(targetId: string, startedAt: number): ProbeOutcome {
    const outcome = emptyProbeOutcome(targetId, 'failed');
    outcome.checkedAt = Date.now();
    outcome.latencyMs = Math.max(0, outcome.checkedAt - startedAt);
    outcome.errorDetail = 'PROBE_RESULT_UNAVAILABLE';
    return outcome;
  }

  private finalizeProbeRun(epoch: number, session: ProbeSession): void {
    if (this.probeEpoch !== epoch || this.probeSession !== session) return;
    this.probeSession = null;
    this.probeRunning = false;
    this.probeFinishedAt = Date.now();
    // 防御：仅当两个工作协程都已退出后仍遗留 running 行（异常中断）才把它明确标为失败，绝不停在“测试中”。
    let repaired = false;
    const rows = this.probeRows.map((row: ProbeRow): ProbeRow => {
      if (row.outcome.status !== 'running') return row;
      repaired = true;
      return { target: row.target, outcome: this.fallbackProbeOutcome(row.target.id, this.probeStartedAt > 0 ? this.probeStartedAt : Date.now()) };
    });
    if (repaired) this.probeRows = rows;
  }

  private async runProbes(category: string = '', targetId: string = ''): Promise<void> {
    if (!this.canStartProbe()) return;
    const targets: ProbeTarget[] = selectProbeTargets(category, targetId);
    if (targets.length === 0) return;
    const routeKind: 'local' | 'tun' = this.snap.kind === 'tun' ? 'tun' : 'local';
    const route: ProbeRoute = { kind: routeKind, port: this.snap.port };
    const epoch = ++this.probeEpoch;
    const session = new ProbeSession();
    this.probeSession = session;
    this.probeRunning = true;
    this.probeStartedAt = Date.now();
    this.probeFinishedAt = 0;
    const ids: Set<string> = new Set<string>(targets.map((target: ProbeTarget): string => target.id));
    this.probeRows = this.probeRows.map((row: ProbeRow): ProbeRow => ids.has(row.target.id)
      ? { target: row.target, outcome: emptyProbeOutcome(row.target.id) } : row);
    let cursor = 0;
    let settled = 0;
    const worker = async (): Promise<void> => {
      try {
        while (cursor < targets.length) {
          if (this.probeEpoch !== epoch) return;
          if (!this.active || !this.appForeground || !this.probeRouteValid() ||
            this.client.getState() !== ClashClientState.Connected) {
            this.invalidateProbeForRouteChange();
            return;
          }
          const index = cursor;
          cursor++;
          const target = targets[index];
          const startedAt = Date.now();
          try {
            this.setProbeRunning(target.id, epoch);
            let outcome: ProbeOutcome;
            try {
              outcome = await session.probe(target, route);
            } catch (error) {
              // 服务内部已捕获网络异常；这里仍逐目标兜底，任何意外异常只影响该目标且工作协程继续下一个。
              outcome = probeErrorOutcome(target.id, startedAt, error as Object);
            }
            if (this.probeEpoch !== epoch) return;
          if (!this.active || !this.appForeground || !this.probeRouteValid() ||
            this.client.getState() !== ClashClientState.Connected) {
            this.invalidateProbeForRouteChange();
            return;
          }
            if (outcome.status === 'idle' || outcome.status === 'running') {
              outcome = this.fallbackProbeOutcome(target.id, startedAt);
            }
            this.setProbeResult(outcome, epoch);
          } catch (error) {
            if (this.probeEpoch !== epoch) return;
            try {
              this.setProbeResult(probeErrorOutcome(target.id, startedAt, error as Object), epoch);
            } catch (ignoredError) {
              const ignored: string = errorText(ignoredError);
              void ignored;
            }
          }
        }
      } finally {
        settled++;
        // 只有两个协程都真正退出才结束本轮；Promise.all 提前拒绝也不会让另一个协程留下被禁用的取消按钮。
        if (settled === PROBE_CONCURRENCY) this.finalizeProbeRun(epoch, session);
      }
    };
    const jobs: Promise<void>[] = [worker(), worker()];
    try {
      await Promise.all(jobs);
    } catch (error) {
      const ignored: string = errorText(error);
      void ignored;
    }
  }

  // probeCard 是按值接收行的 @Builder；ForEach 的键必须包含渲染字段，否则同 id 的旧节点不会随 outcome 替换而刷新。
  private probeRowKey(row: ProbeRow): string {
    const o = row.outcome;
    return row.target.id + '|' + o.status + '|' + (o.stale ? 'stale' : 'fresh') + '|' + o.checkedAt.toString() + '|' +
      o.httpStatus.toString() + '|' + o.latencyMs.toString() + '|' + o.dnsMs.toString() + '|' + o.tcpMs.toString() + '|' +
      o.tlsMs.toString() + '|' + o.httpMs.toString() + '|' + o.errorCode.toString() + '|' + o.errorDetail;
  }

  private hasStaleResults(): boolean {
    for (let i = 0; i < this.probeRows.length; i++) {
      if (this.probeRows[i].outcome.stale) return true;
    }
    return false;
  }

  private hasAnyProbeResult(): boolean {
    for (let i = 0; i < this.probeRows.length; i++) {
      if (this.probeRows[i].outcome.status !== 'idle') return true;
    }
    return false;
  }

  private probeCompletedCount(): number {
    let count = 0;
    for (let i = 0; i < this.probeRows.length; i++) {
      const status = this.probeRows[i].outcome.status;
      if (status !== 'idle' && status !== 'running' && status !== 'cancelled') count++;
    }
    return count;
  }

  private probeOkCount(): number {
    let count = 0;
    for (let i = 0; i < this.probeRows.length; i++) {
      if (this.probeRows[i].outcome.status === 'ok') count++;
    }
    return count;
  }

  private probeFailureCount(): number {
    let count = 0;
    for (let i = 0; i < this.probeRows.length; i++) {
      const status = this.probeRows[i].outcome.status;
      if (status !== 'idle' && status !== 'running' && status !== 'ok' && status !== 'cancelled') count++;
    }
    return count;
  }

  private categoryLabel(category: ProbeCategory): string {
    switch (category) {
      case 'productivity': return L(this.lang, '工作效率', 'Productivity');
      case 'social': return L(this.lang, '通信社交', 'Communication & social');
      case 'ai': return L(this.lang, '人工智能', 'AI');
      case 'media': return L(this.lang, '影音娱乐', 'Media & entertainment');
      default: return L(this.lang, '常用', 'Everyday');
    }
  }

  private categoryInfoLabel(info: ProbeCategoryInfo): string {
    return L(this.lang, info.nameZh, info.nameEn);
  }

  private categoryCount(category: ProbeCategory): number {
    let count = 0;
    for (let i = 0; i < MONITOR_TARGETS.length; i++) {
      if (MONITOR_TARGETS[i].category === category) count++;
    }
    return count;
  }

  private probeRunningCount(): number {
    let count = 0;
    for (let i = 0; i < this.probeRows.length; i++) {
      if (this.probeRows[i].outcome.status === 'running') count++;
    }
    return count;
  }

  private probeStatusLabel(status: ProbeStatus): string {
    switch (status) {
      case 'running': return L(this.lang, '测试中…', 'Testing…');
      case 'ok': return L(this.lang, '收到 HTTP 响应', 'HTTP response received');
      case 'http_error': return L(this.lang, 'HTTP 状态异常', 'HTTP error status');
      case 'dns': return L(this.lang, 'DNS 解析失败', 'DNS resolution failed');
      case 'proxy': return L(this.lang, '本地代理连接失败', 'Local proxy connection failed');
      case 'connect': return L(this.lang, '连接建立失败（TCP/TLS 未细分）', 'Connect failed (TCP/TLS not separated)');
      case 'tls': return L(this.lang, 'TLS / 证书校验失败', 'TLS / certificate verification failed');
      case 'timeout': return L(this.lang, '请求超时', 'Request timed out');
      case 'http': return L(this.lang, 'HTTP 协议 / 响应异常', 'HTTP protocol / response error');
      case 'cancelled': return L(this.lang, '已取消', 'Cancelled');
      case 'failed': return L(this.lang, '请求失败', 'Request failed');
      default: return L(this.lang, '未测试', 'Not tested');
    }
  }

  private probeStatusColor(status: ProbeStatus): string {
    const p = this.p();
    if (status === 'ok') return p.success;
    if (status === 'http_error') return p.warning;
    if (status === 'running') return p.accentStrong;
    if (status === 'idle' || status === 'cancelled') return p.muted;
    return p.danger;
  }

  private probeHint(): string {
    if (this.probeRunning) return L(this.lang, '正在对固定公开目标发起真实 HTTPS GET（每个请求仅一次，不跟随重定向，不携带 Cookie 或账户信息）。可随时取消。', 'Running real HTTPS GETs to fixed public targets (one request each, no redirects, no cookies or account data). You can cancel.');
    if (this.snap.phase === 'error') return L(this.lang, '核心快照暂时异常：不会开始新测试；已完成的结果保留自上次确认的路由，恢复后若配置、模式、节点或接入发生变化会标为过期。', 'Core snapshot is temporarily unavailable: no new test starts. Completed results remain from the last confirmed route and become stale if connectivity, profile, mode or node changes.');
    if (this.snap.phase !== 'connected') return L(this.lang, '核心未连接：不会发起任何探测，也不会把系统直连结果当作代理结果。请先连接核心。', 'Core is disconnected: no probes run and system direct traffic is never reported as a proxy result. Connect the core first.');
    if (this.snap.kind === 'local') {
      if (this.snap.port <= 0 || this.snap.port > 65535) return L(this.lang, '本地代理端口未报告或无效：测试已停用，避免误走系统直连。', 'Local proxy port was not reported or is invalid: testing is disabled to avoid accidental direct traffic.');
      return L(this.lang, '点击后才发起请求；将显式通过本机 Clash 端口 127.0.0.1:' + this.snap.port + ' 发起 HTTPS GET，不修改规则或节点。', 'Nothing runs until clicked. HTTPS GETs are explicitly sent through local Clash port 127.0.0.1:' + this.snap.port + '; rules and nodes are untouched.');
    }
    return L(this.lang, '点击后才发起请求；将通过已连接的 TUN 路由发起 HTTPS GET，实际出口由当前核心规则决定，不修改规则或节点。', 'Nothing runs until clicked. HTTPS GETs go through the connected TUN route; actual egress depends on current core rules, which are not modified.');
  }

  @Builder
  private phaseChip(label: string, ms: number) {
    Text(ms >= 0 ? label + ' ' + ms.toString() + ' ms' : label + ' ' + L(this.lang, '未细分', 'n/a'))
      .fontSize(this.fs(11)).fontColor(ms >= 0 ? this.p().secondary : this.p().muted)
      .backgroundColor(ms >= 0 ? this.p().surfaceAlt : this.p().input).borderRadius(6)
      .padding({ left: 8, right: 8, top: 4, bottom: 4 }).margin({ right: 6, bottom: 4 })
      .border({ width: 1, color: ms >= 0 ? this.p().border : this.p().border })
  }

  @Builder
  private probeCard(row: ProbeRow) {
    Column({ space: 8 }) {
      Row({ space: 8 }) {
        Column({ space: 3 }) {
          Text(this.lang === 'en' ? row.target.nameEn : row.target.nameZh).fontSize(this.fs(14)).fontWeight(FontWeight.Medium)
            .fontColor(this.p().text).maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
          Text(row.target.host).fontSize(this.fs(11)).fontColor(this.p().muted).maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
        }.layoutWeight(1).alignItems(HorizontalAlign.Start)
        Button(L(this.lang, '测试', 'Test')).type(ButtonType.Normal).fontSize(this.fs(11)).height(this.fs(30))
          .fontColor(this.p().accent).backgroundColor(this.p().input).borderRadius(7)
          .enabled(this.canStartProbe()).onClick((): void => { void this.runProbes('', row.target.id); })
      }.width('100%').alignItems(VerticalAlign.Center)
      Row() {
        Text(this.probeStatusLabel(row.outcome.status)).fontSize(this.fs(12)).fontWeight(FontWeight.Medium).fontColor(this.probeStatusColor(row.outcome.status)).layoutWeight(1)
        if (row.outcome.status === 'ok' || row.outcome.status === 'http_error') {
          Text('HTTP ' + row.outcome.httpStatus.toString() + ' · ' + row.outcome.latencyMs.toString() + ' ms').fontSize(this.fs(11)).fontColor(this.p().secondary)
        } else if (row.outcome.latencyMs >= 0) {
          Text(row.outcome.latencyMs.toString() + ' ms').fontSize(this.fs(11)).fontColor(this.p().secondary)
        } else {
          Text('—').fontSize(this.fs(11)).fontColor(this.p().muted)
        }
      }.width('100%')
      if (row.outcome.stale) {
        Text(L(this.lang, '已过期：配置、模式、节点或接入路由在本次结果之后发生变化，请重新测试。', 'Stale: profile, mode, node or access route changed after this result; test again.'))
          .fontSize(this.fs(11)).fontColor(this.p().warning)
      }
      if (row.outcome.status !== 'idle' && row.outcome.status !== 'running' && row.outcome.status !== 'cancelled') {
        Flex({ wrap: FlexWrap.Wrap, alignItems: ItemAlign.Center }) {
          this.phaseChip('DNS', row.outcome.dnsMs)
          this.phaseChip('TCP', row.outcome.tcpMs)
          this.phaseChip('TLS', row.outcome.tlsMs)
          this.phaseChip('HTTP', row.outcome.httpMs)
        }.width('100%')
      }
      if ((row.outcome.status !== 'idle' && row.outcome.status !== 'running' && row.outcome.status !== 'ok' && row.outcome.status !== 'cancelled') || row.outcome.errorDetail.length > 0) {
        if (row.outcome.errorCode > 0 || row.outcome.errorDetail.length > 0) {
          Text((row.outcome.errorCode > 0 ? L(this.lang, '系统错误码 ', 'System code ') + row.outcome.errorCode.toString() + '  ' : '') + (row.outcome.errorDetail.length > 0 ? row.outcome.errorDetail : ''))
            .fontSize(this.fs(11)).fontColor(this.p().muted).maxLines(3).textOverflow({ overflow: TextOverflow.Ellipsis })
        }
      }
    }.width('100%').padding(this.compact ? 10 : 12).backgroundColor(this.p().surface).borderRadius(11)
    .border({ width: 1, color: row.outcome.stale ? this.p().warning : this.p().border }).alignItems(HorizontalAlign.Start)
  }

  @Builder
  private probesPane() {
    Scroll() {
      Column({ space: 12 }) {
        Column({ space: 4 }) {
          Row({ space: 7 }) {
            Text(L(this.lang, '网站可达性测试', 'Website reachability test')).fontSize(this.fs(16)).fontWeight(FontWeight.Medium).fontColor(this.p().text)
            DesktopHelpTip({ message: L(this.lang, '范围与隐私：仅探测上列 34 个公开官网入口地址的 HTTPS GET（每目标一次，不跟随重定向）；不发 Cookie、账户、令牌或本地隐私，不自动切换节点、不改规则。系统 HTTP 组件接收响应（上限 2 MB），本页不保存、不解码、不展示、不上传响应正文；结果仅表示所测路径下的 HTTP 状态与耗时，登录后的能力未测试。DNS/TCP/TLS/HTTP 阶段耗时来自系统 PerformanceTiming 的累计时间点换算，系统未提供、为 0 或缺少前置点时明确标为“未细分”；失败分类来自系统错误码，无法细分时如实说明，不推测阶段数据。', 'Scope and privacy: HTTPS GET only to the 34 listed public official landing URLs (one request per target, redirects not followed); no cookies, accounts, tokens or local private data, no automatic node switching or rule changes. The system HTTP component receives the response (2 MB cap); this page never stores, decodes, displays or uploads the response body. Results are only HTTP status and latency on the tested path; logged-in capabilities are not tested. DNS/TCP/TLS/HTTP durations are derived from cumulative system PerformanceTiming checkpoints; unavailable/zero values or missing predecessor checkpoints are shown as n/a. Failures are classified from system error codes without fabricated stage timings.'), title: L(this.lang, '测试范围与隐私', 'Test scope and privacy'), lang: this.lang, dark: this.dark, fontScale: this.fontScale })
          }.alignItems(VerticalAlign.Center)
          Text(L(this.lang, '五类固定公开站点仅作本次按需探测，不代表当前可达；已收到响应 ' + this.probeOkCount() + ' · 异常/失败 ' + this.probeFailureCount() + ' · 已完成 ' + this.probeCompletedCount() + '/' + this.probeRows.length + (this.probeRunningCount() > 0 ? ' · 测试中 ' + this.probeRunningCount() : ''), 'Five fixed public categories, probed on demand only, not a reachability claim; responses ' + this.probeOkCount() + ' · errors/failures ' + this.probeFailureCount() + ' · completed ' + this.probeCompletedCount() + '/' + this.probeRows.length + (this.probeRunningCount() > 0 ? ' · testing ' + this.probeRunningCount() : '')))
            .fontSize(this.fs(12)).fontColor(this.p().secondary)
        }.width('100%').alignItems(HorizontalAlign.Start)
        Flex({ wrap: FlexWrap.Wrap, alignItems: ItemAlign.Center }) {
          Button(L(this.lang, '全部', 'All')).type(ButtonType.Normal).fontSize(this.fs(12)).height(34)
            .fontColor(this.probeCategory === 'all' ? this.p().accent : this.p().secondary)
            .backgroundColor(this.probeCategory === 'all' ? this.p().accentSoft : Color.Transparent)
            .borderRadius(8).margin({ right: 4, bottom: 4 }).onClick((): void => { this.probeCategory = 'all'; })
          ForEach(PROBE_CATEGORIES, (info: ProbeCategoryInfo) => {
            Button(this.categoryInfoLabel(info)).type(ButtonType.Normal).fontSize(this.fs(12)).height(34)
              .fontColor(this.probeCategory === info.id ? this.p().accent : this.p().secondary)
              .backgroundColor(this.probeCategory === info.id ? this.p().accentSoft : Color.Transparent)
              .borderRadius(8).margin({ right: 4, bottom: 4 }).onClick((): void => { this.probeCategory = info.id; })
          }, (info: ProbeCategoryInfo) => info.id)
        }.width('100%')
        Text(this.probeHint()).fontSize(this.fs(12)).fontColor(this.p().secondary).lineHeight(this.fs(19))
        Flex({ wrap: FlexWrap.Wrap, alignItems: ItemAlign.Center }) {
          Button(L(this.lang, '测试全部', 'Test all')).height(this.fs(36)).padding({ left: 14, right: 14 }).borderRadius(9).fontSize(this.fs(13))
            .fontColor(this.p().surface).backgroundColor(this.p().accent).margin({ right: 8, bottom: 6 })
            .enabled(this.canStartProbe()).opacity(this.canStartProbe() ? 1 : 0.45).onClick(() => { void this.runProbes(); })
          Button(L(this.lang, '取消测试', 'Cancel tests')).height(this.fs(36)).padding({ left: 14, right: 14 }).borderRadius(9).fontSize(this.fs(13))
            .fontColor(this.p().danger).backgroundColor(this.p().surface).border({ width: 1, color: this.p().borderStrong })
            .enabled(this.probeBusy()).opacity(this.probeBusy() ? 1 : 0.45).margin({ right: 8, bottom: 6 }).onClick(() => { this.cancelProbes(); })
          Button(L(this.lang, '清空结果', 'Clear results')).height(this.fs(36)).padding({ left: 14, right: 14 }).borderRadius(9).fontSize(this.fs(13))
            .fontColor(this.p().secondary).backgroundColor(this.p().surface).border({ width: 1, color: this.p().borderStrong })
            .enabled(!this.probeBusy() && this.hasAnyProbeResult()).opacity(!this.probeBusy() && this.hasAnyProbeResult() ? 1 : 0.45)
            .margin({ bottom: 6 }).onClick(() => { this.clearProbeResults(); })
        }.width('100%')
        if (this.probeStartedAt > 0) {
          Text(L(this.lang, '最近一次开始：', 'Last started: ') + formatTime(this.probeStartedAt, true) + (this.probeFinishedAt > 0 ? L(this.lang, ' · 结束：', ' · finished: ') + formatTime(this.probeFinishedAt, true) + ' · 用时 ' + Math.max(0, this.probeFinishedAt - this.probeStartedAt).toString() + ' ms' : ''))
            .fontSize(this.fs(11)).fontColor(this.p().muted)
        }
        if (this.hasStaleResults()) { this.banner(L(this.lang, '配置、模式、节点或接入路由已变化：旧结果保留但已标为过期（含已取消的旧请求），请重新测试。新测试只使用当前已连接的接入路径。', 'Profile, mode, node or access route changed: old results are kept but marked stale (including cancelled old requests); test again. New tests use only the current connected access path.'), 'warning') }
        ForEach(PROBE_CATEGORIES, (info: ProbeCategoryInfo) => {
          if (this.probeCategory === 'all' || this.probeCategory === info.id) {
            Column({ space: 7 }) {
              Row() {
                Text(this.categoryInfoLabel(info) + ' · ' + this.categoryCount(info.id).toString())
                  .fontSize(this.fs(15)).fontWeight(FontWeight.Medium).fontColor(this.p().text)
                Blank()
                Button(L(this.lang, '测试本组', 'Test group')).type(ButtonType.Normal).fontSize(this.fs(12)).height(30)
                  .fontColor(this.p().accent).backgroundColor(this.p().input).borderRadius(7)
                  .enabled(this.canStartProbe()).onClick((): void => { void this.runProbes(info.id); })
              }.width('100%')
              Flex({ wrap: FlexWrap.Wrap, alignItems: ItemAlign.Start }) {
                ForEach(this.probeRows.filter((row: ProbeRow): boolean => row.target.category === info.id), (row: ProbeRow) => {
                  Column() { this.probeCard(row) }.width(this.compact ? '48%' : this.wide ? '19%' : '32%').margin({ right: '1%', bottom: 8 })
                }, (row: ProbeRow) => this.probeRowKey(row))
              }.width('100%')
            }.width('100%').alignItems(HorizontalAlign.Start)
          }
        }, (item: ProbeCategoryInfo) => item.id)
      }.width('100%').constraintSize({ maxWidth: 1680 }).padding({ bottom: 16 }).alignItems(HorizontalAlign.Start)
    }.width('100%').layoutWeight(1).align(Alignment.Top).scrollBar(BarState.Auto).edgeEffect(EdgeEffect.Spring)
  }
}
