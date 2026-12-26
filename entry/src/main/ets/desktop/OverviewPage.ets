import { common } from '@kit.AbilityKit';
import { ProxyViewModel } from '../viewmodel/ProxyViewModel';
import { queryExitIp, ExitInfo } from '../service/ExitIp';
import { desktopCore, DesktopCoreSnapshot, MULTIPLE_ACTIVE_EGRESSES } from '../desktop/DesktopCoreService';
import { palette, DesktopPalette, L, formatRate, formatBytes, formatDuration, modeLabel, displayError, safeErrorDisplay } from '../desktop/DesktopKit';

@Component
export struct OverviewPage {
  @Prop lang: string = 'zh';
  @Prop dark: boolean = false;
  @Prop fontScale: number = 1.0;
  @Prop compact: boolean = false;
  @Prop @Watch('onVisibilityChanged') active: boolean = true;
  @StorageProp('ClashH.appForeground') @Watch('onVisibilityChanged') appForeground: boolean = true;
  @StorageProp('ClashH.autoCheckExitIp') @Watch('onAutoCheckChanged') autoCheckExitIp: boolean = false;
  @State snap: DesktopCoreSnapshot = desktopCore.state();
  onNavigate: (tab: string) => void = (tab: string): void => {};
  @State private selectedKind: string = 'tun';
  @State private modeBusy: boolean = false;
  @State private chooseGlobal: boolean = false;
  @State private modeError: string = '';
  private pageAlive: boolean = false;
  private modeVM: ProxyViewModel = new ProxyViewModel();
  @State private ipInfo: ExitInfo | null = null;
  @State private ipBusy: boolean = false;
  @State private ipError: string = '';
  private ipEpoch: number = 0;
  private autoIpTimer: number = -1;
  private autoAttemptedRoute: string = '';
  private ipRouteKey(state: DesktopCoreSnapshot): string {
    return state.phase + '|' + state.kind + '|' + state.startedAt.toString() + '|' + state.profileId + '|' + state.mode + '|' + (state.routeSignature || state.selectedRoute);
  }
  private listener: (state: DesktopCoreSnapshot) => void = (state: DesktopCoreSnapshot): void => {
    if (this.ipRouteKey(state) !== this.ipRouteKey(this.snap)) {
      this.stopAutoIpTimer();
      this.autoAttemptedRoute = '';
      this.ipEpoch++;
      this.ipInfo = null; this.ipError = ''; this.ipBusy = false;
    }
    if (this.snap.profileId !== state.profileId || this.snap.mode !== state.mode) this.chooseGlobal = false;
    this.snap = state;
    if (state.phase === "connected" && state.kind.length > 0) this.selectedKind = state.kind;
    this.scheduleAutoIp();
  };

  aboutToAppear(): void { this.pageAlive = true; desktopCore.subscribe(this.listener); }

  aboutToDisappear(): void { this.pageAlive = false; this.stopAutoIpTimer(); this.ipEpoch++; this.modeVM.cancelRefresh(); desktopCore.unsubscribe(this.listener); }

  private p(): DesktopPalette { return palette(this.dark); }

  private fs(base: number): number { return Math.round(base * this.fontScale); }

  private phaseTitle(): string {
    if (this.snap.phase === 'unconfigured') return L(this.lang, '尚未配置', 'No profile');
    if (this.snap.phase === 'connected') return L(this.lang, '网络已连接', 'Connected');
    if (this.snap.phase === 'connecting') return L(this.lang, '正在连接…', 'Connecting…');
    if (this.snap.phase === 'disconnecting') return L(this.lang, '正在断开…', 'Disconnecting…');
    if (this.snap.phase === 'error') return L(this.lang, '连接未建立', 'Connection issue');
    return L(this.lang, '当前未连接', 'Not connected');
  }

  private phaseDetail(): string {
    if (this.snap.phase === 'unconfigured') return L(this.lang, '导入配置后即可连接', 'Import a profile to connect');
    if (this.snap.phase === 'connected') {
      return this.snap.kind === 'local'
        ? L(this.lang, '本机应用可通过 HTTP / SOCKS5 回环代理访问网络', 'Loopback HTTP / SOCKS5 proxy is ready for local apps')
        : L(this.lang, '虚拟网卡已由内核与系统确认', 'Virtual network adapter confirmed by the core');
    }
    if (this.snap.phase === 'connecting') return L(this.lang, '等待内核与接入状态确认', 'Waiting for core and transport confirmation');
    if (this.snap.phase === 'disconnecting') return L(this.lang, '正在释放旧会话与接入状态', 'Releasing the previous session and transport');
    if (this.snap.phase === 'error') return L(this.lang, '请检查错误说明，或打开诊断查看内核状态', 'Review the error or inspect diagnostics for core status');
    return L(this.lang, '选择接入方式开始；所有状态来自真实内核', 'Choose an access method; every state comes from the live core');
  }

  private stopAutoIpTimer(): void {
    if (this.autoIpTimer !== -1) { clearTimeout(this.autoIpTimer); this.autoIpTimer = -1; }
  }

  private onVisibilityChanged(): void {
    if (!this.active || !this.appForeground) {
      this.stopAutoIpTimer();
      this.ipEpoch++; this.ipBusy = false;
      return;
    }
    this.scheduleAutoIp();
  }

  private onAutoCheckChanged(): void {
    this.stopAutoIpTimer();
    this.autoAttemptedRoute = '';
    if (!this.autoCheckExitIp) { this.ipEpoch++; this.ipBusy = false; return; }
    this.scheduleAutoIp();
  }

  /** 默认关闭；显式授权后每个稳定路由仅一次，离页/后台不请求，失败不重试、不切备用。 */
  private scheduleAutoIp(): void {
    if (!this.pageAlive || !this.active || !this.appForeground || !this.autoCheckExitIp ||
      this.snap.phase !== 'connected' || this.ipBusy || this.autoIpTimer !== -1) return;
    const route = this.ipRouteKey(this.snap);
    if (route === this.autoAttemptedRoute) return;
    this.autoIpTimer = setTimeout((): void => {
      this.autoIpTimer = -1;
      if (!this.pageAlive || !this.active || !this.appForeground || !this.autoCheckExitIp ||
        this.snap.phase !== 'connected' || this.ipRouteKey(this.snap) !== route) return;
      this.autoAttemptedRoute = route;
      void this.checkExit();
    }, 800);
  }

  private egressText(): string {
    return this.snap.currentNode === MULTIPLE_ACTIVE_EGRESSES ? L(this.lang, '多个出口 / 含未归因连接', 'Multiple / partly unattributed')
      : this.snap.currentNode || L(this.lang, '尚无活动连接证据', 'No active-flow evidence');
  }

  /** 手动检查或已明确开启的前台检查；备用来源只能由用户再次点击。 */
  private async checkExit(backup: boolean = false): Promise<void> {
    if (!this.pageAlive || !this.active || !this.appForeground || this.ipBusy || this.snap.phase !== 'connected') return;
    const port = this.snap.kind === 'local' ? this.snap.port : 0;
    if (this.snap.kind === 'local' && port <= 0) return;
    const epoch = ++this.ipEpoch;
    this.ipBusy = true; this.ipInfo = null; this.ipError = '';
    try {
      const result = await queryExitIp(backup, this.lang === 'en', port);
      if (this.ipEpoch === epoch) this.ipInfo = result;
    } catch (_) {
      if (this.ipEpoch === epoch) this.ipError = L(this.lang, '检测失败，请手动重试。', 'Check failed. Retry manually.');
    } finally { if (this.ipEpoch === epoch) this.ipBusy = false; }
  }

  private modeText(): string { return modeLabel(this.snap.mode, this.lang); }

  private requestSwitch(kind: string): void {
    if (desktopCore.isBusy()) return;
    if (this.snap.phase === 'unconfigured' || this.snap.phase === 'disconnected') { this.selectedKind = kind; return; }
    if (this.snap.phase !== 'connected') return;
    const p = this.p();
    if (this.snap.phase === 'connected' && this.snap.kind !== kind) {
      this.getUIContext().showAlertDialog({
        title: L(this.lang, '切换接入方式？', 'Switch access method?'),
        message: L(this.lang, '切换前会停止当前代理会话。配置、节点选择和规则不会被修改。', 'The current proxy session will stop first. Profiles, node choices and rules stay unchanged.'),
        autoCancel: true,
        alignment: DialogAlignment.Center,
        primaryButton: {
          value: L(this.lang, '取消', 'Cancel'), fontColor: p.secondary, action: (): void => {}
        },
        secondaryButton: {
          value: L(this.lang, '断开并切换', 'Switch'), fontColor: p.accent,
          action: (): void => { void desktopCore.switchTo(kind); }
        }
      });
      return;
    }
    void desktopCore.switchTo(kind);
  }

  private retry(): void {
    if (this.snap.kind === 'tun' || (this.snap.kind.length === 0 && this.selectedKind === 'tun')) void desktopCore.connectTun();
    else void desktopCore.connectLocal();
  }

  private maxRate(): number {
    let max = 1;
    for (let i = 0; i < this.snap.rateDownHistory.length; i++) max = Math.max(max, this.snap.rateDownHistory[i]);
    for (let i = 0; i < this.snap.rateUpHistory.length; i++) max = Math.max(max, this.snap.rateUpHistory[i]);
    return max;
  }

  private canMode(): boolean {
    return this.snap.profileId.length > 0 && !desktopCore.isBusy() && !this.modeBusy &&
      (this.snap.phase === 'connected' || this.snap.phase === 'disconnected');
  }

  private requestMode(target: string): void {
    if (!this.canMode() || target === this.snap.mode) return;
    this.modeError = '';
    this.chooseGlobal = false;
    if (this.snap.phase === 'connected') {
      this.getUIContext().showAlertDialog({
        title: L(this.lang, '切换代理模式？', 'Switch routing mode?'),
        message: L(this.lang, '应用新模式时内核重新加载配置，现有连接可能短暂中断。', 'Applying the mode reloads the core configuration and may briefly interrupt connections.'),
        primaryButton: { value: L(this.lang, '取消', 'Cancel'), action: (): void => {} },
        secondaryButton: { value: L(this.lang, '切换', 'Switch'), action: (): void => { void this.applyMode(target); } }
      });
      return;
    }
    void this.applyMode(target);
  }

  private async applyMode(target: string): Promise<void> {
    if (!this.canMode()) return;
    this.modeBusy = true;
    const profileId = this.snap.profileId;
    try {
      const context = this.getUIContext().getHostContext() as common.UIAbilityContext;
      await this.modeVM.refresh(context, true);
      if (!this.pageAlive || this.snap.profileId !== profileId || !this.modeVM.hasProfile || this.modeVM.profileKey !== profileId || this.modeVM.error.length > 0) {
        throw new Error(this.modeVM.error || 'PROFILE_CHANGED');
      }
      if (target === 'global' && this.modeVM.needsGlobalChoice()) {
        this.chooseGlobal = true;
        return;
      }
      await this.modeVM.setMode(target);
      await desktopCore.refreshOnce();
    } catch (e) {
      this.modeError = L(this.lang, '切换失败：', 'Switch failed: ') + displayError(e, this.lang);
    } finally { this.modeBusy = false; }
  }

  private stateColor(): string {
    if (this.snap.phase === 'connected') return this.p().success;
    if (this.snap.phase === 'error') return this.p().danger;
    return this.p().muted;
  }

  @Builder private accessButton(kind: string, name: string) {
    Button(name).type(ButtonType.Normal).height(34).fontSize(this.fs(13))
      .fontColor((this.snap.phase === 'connected' ? this.snap.kind : this.selectedKind) === kind ? this.p().accent : this.p().secondary)
      .fontWeight((this.snap.phase === 'connected' ? this.snap.kind : this.selectedKind) === kind ? FontWeight.Medium : FontWeight.Regular)
      .backgroundColor((this.snap.phase === 'connected' ? this.snap.kind : this.selectedKind) === kind ? this.p().surface : this.p().input)
      .borderRadius(7).padding({ left: 10, right: 10 }).enabled(!desktopCore.isBusy())
      .onClick((): void => { this.requestSwitch(kind); })
  }

  @Builder private modeButton(mode: string) {
    Button(modeLabel(mode, this.lang)).type(ButtonType.Normal).height(34).fontSize(this.fs(13))
      .fontColor(this.snap.mode === mode ? this.p().accent : this.p().secondary)
      .fontWeight(this.snap.mode === mode ? FontWeight.Medium : FontWeight.Regular)
      .backgroundColor(this.snap.mode === mode ? this.p().surface : this.p().input)
      .padding({ left: 10, right: 10 }).borderRadius(7).enabled(this.canMode())
      .onClick((): void => { this.requestMode(mode); })
  }

  @Builder private utilityButton(title: string, action: () => void) {
    Button(title).type(ButtonType.Normal).fontSize(this.fs(13)).fontWeight(FontWeight.Medium).fontColor(this.p().text)
      .padding({ left: 12, right: 12 }).height(36).borderRadius(8).backgroundColor(this.p().input)
      .border({ width: 1, color: this.p().border, radius: 8 }).onClick(action)
  }

  @Builder private statePill() {
    Row({ space: 6 }) {
      Row().width(7).height(7).borderRadius(4).backgroundColor(this.stateColor())
      Text(this.phaseTitle()).fontSize(this.fs(12)).fontWeight(FontWeight.Medium).fontColor(this.stateColor())
    }.padding({ left: 10, right: 10, top: 6, bottom: 6 })
      .backgroundColor(this.snap.phase === 'connected' ? this.p().successSoft : this.p().surfaceAlt).borderRadius(20)
  }

  @Builder private connectionCard() {
    Column({ space: 15 }) {
      this.statePill()
      Row({ space: 12 }) {
        Column({ space: 5 }) {
          Text(this.snap.phase === 'connected' ? L(this.lang, '正在运行', 'Running') : this.phaseTitle())
            .fontSize(this.fs(28)).fontWeight(FontWeight.Bold).fontColor(this.p().text).maxLines(2)
          Text(this.snap.profileName || this.snap.profileId || L(this.lang, '先导入可用配置', 'Import a valid profile'))
            .fontSize(this.fs(12)).fontColor(this.p().muted).maxLines(2).textOverflow({ overflow: TextOverflow.Ellipsis })
        }.layoutWeight(1).alignItems(HorizontalAlign.Start)
        Button(this.snap.phase === 'connected' ? L(this.lang, '断开连接', 'Disconnect')
          : this.snap.phase === 'unconfigured' ? L(this.lang, '导入配置', 'Import')
          : desktopCore.isBusy() ? L(this.lang, '处理中…', 'Working…') : L(this.lang, '连接', 'Connect'))
          .type(ButtonType.Normal).fontSize(this.fs(14)).fontWeight(FontWeight.Bold).fontColor('#FFFFFF')
          .backgroundColor(this.snap.phase === 'connected' ? this.p().danger : this.snap.phase === 'unconfigured' ? this.p().accent : this.p().success).height(42).borderRadius(9)
          .padding({ left: 16, right: 16 }).enabled(!desktopCore.isBusy()).onClick((): void => {
            if (this.snap.phase === 'connected') void desktopCore.disconnect();
            else if (this.snap.phase === 'unconfigured') this.onNavigate('config');
            else if (this.snap.phase === 'error') this.retry();
            else if (this.selectedKind === 'tun') void desktopCore.connectTun();
            else void desktopCore.connectLocal();
          })
      }.width('100%').alignItems(VerticalAlign.Center)
      Divider().color(this.p().border)
      Flex({ justifyContent: FlexAlign.SpaceBetween, alignItems: ItemAlign.Center, wrap: FlexWrap.Wrap }) {
        Text(L(this.lang, '接入方式', 'Access method')).fontSize(this.fs(14)).fontWeight(FontWeight.Medium).fontColor(this.p().text)
          .margin({ right: 8, top: 5, bottom: 5 })
        Row({ space: 2 }) {
          this.accessButton('tun', L(this.lang, '虚拟网卡 TUN', 'Virtual TUN'))
          this.accessButton('local', L(this.lang, '本地代理', 'Local proxy'))
        }.padding(3).backgroundColor(this.p().input).borderRadius(9)
      }.width('100%')
      Text((this.snap.phase === 'connected' ? this.snap.kind : this.selectedKind) === 'tun'
        ? L(this.lang, '使用系统 VPN 接管流量，需系统授权。', 'System VPN requires device authorization.')
        : L(this.lang, '仅监听本机 HTTP / SOCKS5，不更改系统代理。', 'Loopback HTTP / SOCKS5 only; no system proxy changes.'))
        .fontSize(this.fs(12)).fontColor(this.p().muted)
    }.width('100%').padding(18).alignItems(HorizontalAlign.Start).backgroundColor(this.p().surface)
      .borderRadius(14).border({ width: 1, color: this.p().border }).constraintSize({ minHeight: 220 })
  }

  @Builder private fact(name: string, value: string, color: string) {
    Row({ space: 8 }) {
      Text(name).fontSize(this.fs(13)).fontWeight(FontWeight.Medium).fontColor(this.p().text)
      Text(value).fontSize(this.fs(13)).fontColor(color).layoutWeight(1).maxLines(2)
        .textOverflow({ overflow: TextOverflow.Ellipsis }).textAlign(TextAlign.End)
    }.width('100%').padding({ top: 9, bottom: 9 }).border({ width: { bottom: 1 }, color: this.p().border })
  }

  @Builder private configurationCard() {
    Column({ space: 9 }) {
      Row() {
        Text(L(this.lang, '当前配置', 'Active profile')).fontSize(this.fs(17)).fontWeight(FontWeight.Bold).fontColor(this.p().text)
        Blank()
        this.utilityButton(L(this.lang, '管理', 'Manage'), (): void => { this.onNavigate('config'); })
      }.width('100%')
      Row({ space: 8 }) {
        Text(L(this.lang, '使用配置', 'Profile')).fontSize(this.fs(13)).fontWeight(FontWeight.Medium).fontColor(this.p().text)
        Text(this.snap.profileName || this.snap.profileId || L(this.lang, '尚未导入', 'Not imported')).fontSize(this.fs(13)).fontColor(this.p().text).layoutWeight(1).maxLines(2)
          .textOverflow({ overflow: TextOverflow.Ellipsis }).textAlign(TextAlign.End)
      }.width('100%').padding({ top: 9, bottom: 9 }).border({ width: { bottom: 1 }, color: this.p().border })
      Row({ space: 8 }) {
        Text(L(this.lang, '所选节点', 'Selected node')).fontSize(this.fs(13)).fontWeight(FontWeight.Medium).fontColor(this.p().text)
        Text(this.snap.selectedRoute || '—').fontSize(this.fs(13)).fontColor(this.p().text).layoutWeight(1).maxLines(2)
          .textOverflow({ overflow: TextOverflow.Ellipsis }).textAlign(TextAlign.End)
      }.width('100%').padding({ top: 9, bottom: 9 }).border({ width: { bottom: 1 }, color: this.p().border })
      Flex({ wrap: FlexWrap.Wrap, justifyContent: FlexAlign.SpaceBetween, alignItems: ItemAlign.Center }) {
        Text(L(this.lang, '代理模式', 'Routing mode')).fontSize(this.fs(13)).fontWeight(FontWeight.Medium).fontColor(this.p().text)
          .margin({ right: 8, top: 5, bottom: 5 })
        Row({ space: 2 }) {
          this.modeButton('rule')
          this.modeButton('global')
          this.modeButton('direct')
        }.padding(3).backgroundColor(this.p().input).borderRadius(9)
      }.width('100%')
      if (this.modeBusy) { Text(L(this.lang, '正在应用…', 'Applying…')).fontSize(this.fs(12)).fontColor(this.p().muted) }
      if (this.chooseGlobal) {
        Text(L(this.lang, '请在代理页的 GLOBAL 组选择出口，再切换到全局模式。',
          'Choose an exit in the GLOBAL group on the Proxy page, then switch to Global.'))
          .fontSize(this.fs(12)).fontColor(this.p().secondary)
        this.utilityButton(L(this.lang, '选择全局出口', 'Choose global exit'), (): void => { this.onNavigate('proxy'); })
      }
      if (this.modeError.length > 0) { Text(this.modeError).fontSize(this.fs(12)).fontColor(this.p().danger) }
      Text(L(this.lang, '接入方式与代理模式独立设置', 'Access and routing mode are independent')).fontSize(this.fs(12)).fontColor(this.p().muted)
    }.width('100%').padding(18).alignItems(HorizontalAlign.Start).backgroundColor(this.p().surface)
      .borderRadius(14).border({ width: 1, color: this.p().border }).constraintSize({ minHeight: 220 })
  }

  @Builder private trendChart() {
    Column({ space: 12 }) {
      Row() {
        Text(L(this.lang, '实时流量', 'Live traffic')).fontSize(this.fs(17)).fontWeight(FontWeight.Bold).fontColor(this.p().text)
        Blank()
        this.utilityButton(L(this.lang, '完整统计 →', 'Full statistics →'), (): void => { this.onNavigate('traffic'); })
      }.width('100%')
      Row({ space: 10 }) {
        Column({ space: 5 }) {
          Text(L(this.lang, '↓ 实时下载', '↓ Live download')).fontSize(this.fs(13)).fontColor(this.p().chartDown)
          Text(formatRate(this.snap.down)).fontSize(this.fs(26)).fontWeight(FontWeight.Bold).fontColor(this.p().chartDown)
        }.layoutWeight(1).alignItems(HorizontalAlign.Start)
        Column({ space: 5 }) {
          Text(L(this.lang, '↑ 实时上传', '↑ Live upload')).fontSize(this.fs(13)).fontColor(this.p().chartUp)
          Text(formatRate(this.snap.up)).fontSize(this.fs(26)).fontWeight(FontWeight.Bold).fontColor(this.p().chartUp)
        }.layoutWeight(1).alignItems(HorizontalAlign.Start)
      }.width('100%')
      DesktopLiveLine({ down: this.snap.rateDownHistory, up: this.snap.rateUpHistory, dark: this.dark })
      Row() {
        Text(L(this.lang, '最近 36 次采样', 'Latest 36 samples')).fontSize(this.fs(11)).fontColor(this.p().muted)
        Blank()
        Text(L(this.lang, '现在', 'Now')).fontSize(this.fs(11)).fontColor(this.p().muted)
      }.width('100%')
      Divider().color(this.p().border)
      Row({ space: 8 }) {
        Text(L(this.lang, '活动连接 ', 'Active ') + (this.snap.connectionsFailed ? '—' : this.snap.connections.toString())).fontSize(this.fs(12)).fontColor(this.p().secondary)
        Blank()
        Text(L(this.lang, '本次接管流量 ', 'Session ') + formatBytes(this.snap.sessionUp + this.snap.sessionDown)).fontSize(this.fs(12)).fontColor(this.p().secondary)
      }.width('100%')
    }.width('100%').padding(18).alignItems(HorizontalAlign.Start).backgroundColor(this.p().surface)
      .borderRadius(14).border({ width: 1, color: this.p().border })
  }

  @Builder private egressCard() {
    Column({ space: 9 }) {
      Row() {
        Text(L(this.lang, '网络状态', 'Network status')).fontSize(this.fs(17)).fontWeight(FontWeight.Bold).fontColor(this.p().text)
        Blank()
        this.utilityButton(L(this.lang, '网站测试', 'Website tests'), (): void => { this.onNavigate('website-tests'); })
      }.width('100%')
      Row({ space: 8 }) {
        Text(L(this.lang, '内核状态', 'Core status')).fontSize(this.fs(13)).fontWeight(FontWeight.Medium).fontColor(this.p().text)
        Text(this.snap.phase === 'connected' ? L(this.lang, '运行中', 'Running') : this.phaseTitle()).fontSize(this.fs(13)).fontColor(this.stateColor()).layoutWeight(1).maxLines(2)
          .textOverflow({ overflow: TextOverflow.Ellipsis }).textAlign(TextAlign.End)
      }.width('100%').padding({ top: 9, bottom: 9 }).border({ width: { bottom: 1 }, color: this.p().border })
      Row({ space: 8 }) {
        Text(L(this.lang, '当前出口', 'Active egress')).fontSize(this.fs(13)).fontWeight(FontWeight.Medium).fontColor(this.p().text)
        Text(this.egressText()).fontSize(this.fs(13)).fontColor(this.p().text).layoutWeight(1).maxLines(2)
          .textOverflow({ overflow: TextOverflow.Ellipsis }).textAlign(TextAlign.End)
      }.width('100%').padding({ top: 9, bottom: 9 }).border({ width: { bottom: 1 }, color: this.p().border })
      Row({ space: 7 }) {
        Column({ space: 4 }) {
          Text(L(this.lang, '出口 IP', 'Exit IP')).fontSize(this.fs(13)).fontWeight(FontWeight.Medium).fontColor(this.p().text)
          Text(this.autoCheckExitIp ? L(this.lang, '已开启前台自动检测 · ipwho.is', 'Foreground auto-check enabled · ipwho.is') : L(this.lang, '手动检测 · ipwho.is，不自动请求第三方', 'Manual · ipwho.is, no automatic requests'))
            .fontSize(this.fs(11)).fontColor(this.p().muted).maxLines(2)
        }.layoutWeight(1).alignItems(HorizontalAlign.Start)
        Text(this.ipInfo ? this.ipInfo.ip : this.ipBusy ? L(this.lang, '检测中…', 'Checking…') : L(this.lang, '尚未检测', 'Not checked'))
          .fontSize(this.fs(12)).fontColor(this.p().secondary).maxLines(2).textOverflow({ overflow: TextOverflow.Ellipsis })
        Button(this.ipBusy ? L(this.lang, '检测中', 'Checking') : L(this.lang, '检测', 'Check')).type(ButtonType.Normal)
          .fontSize(this.fs(13)).fontColor(this.p().accent).backgroundColor(Color.Transparent).height(34)
          .padding({ left: 6, right: 6 }).enabled(!this.ipBusy && this.snap.phase === 'connected')
          .onClick((): void => { void this.checkExit(); })
      }.width('100%').alignItems(VerticalAlign.Center)
      if (this.ipInfo) { Text(this.ipInfo.place).fontSize(this.fs(12)).fontColor(this.p().secondary) }
      if (this.ipError.length > 0) {
        Row({ space: 8 }) {
          Text(this.ipError).fontSize(this.fs(12)).fontColor(this.p().danger).layoutWeight(1)
          Button(L(this.lang, '备用查询（Amazon）', 'Try backup (Amazon)')).type(ButtonType.Normal)
            .fontSize(this.fs(12)).fontColor(this.p().accent).backgroundColor(Color.Transparent)
            .enabled(!this.ipBusy && this.snap.phase === 'connected').onClick((): void => { void this.checkExit(true); })
        }.width('100%')
      }
    }.width('100%').padding(18).alignItems(HorizontalAlign.Start).backgroundColor(this.p().surface)
      .borderRadius(14).border({ width: 1, color: this.p().border }).constraintSize({ minHeight: this.compact ? 220 : 342 })
  }

  build() {
    Scroll() {
      Column({ space: 14 }) {
        Row() {
          Column({ space: 5 }) {
            Text(L(this.lang, '概览', 'Overview')).fontSize(this.fs(25)).fontWeight(FontWeight.Bold).fontColor(this.p().text)
            Text(L(this.lang, '连接、出口及实时网络状态', 'Connection, egress and live network status')).fontSize(this.fs(13)).fontColor(this.p().secondary)
          }.alignItems(HorizontalAlign.Start).layoutWeight(1)
          this.statePill()
        }.width('100%')
        if (this.snap.phase === 'error' && this.snap.error.length > 0) {
          Row({ space: 8 }) {
            Text(safeErrorDisplay(this.snap.error, this.lang)).fontSize(this.fs(13)).fontColor(this.p().danger).layoutWeight(1)
            this.utilityButton(L(this.lang, '重试', 'Retry'), (): void => { this.retry(); })
            this.utilityButton(L(this.lang, '确认断开', 'Disconnect'), (): void => { void desktopCore.disconnect(); })
          }.width('100%').padding(12).backgroundColor(this.p().dangerSoft).borderRadius(10)
        }
        if (this.compact) {
          Column({ space: 14 }) {
            this.connectionCard()
            this.configurationCard()
            this.trendChart()
            this.egressCard()
          }.width('100%')
        } else {
          Row({ space: 14 }) {
            Column() { this.connectionCard() }.layoutWeight(1)
            Column() { this.configurationCard() }.layoutWeight(1)
          }.width('100%').alignItems(VerticalAlign.Top)
          Row({ space: 14 }) {
            Column() { this.trendChart() }.layoutWeight(1)
            Column() { this.egressCard() }.layoutWeight(1)
          }.width('100%').alignItems(VerticalAlign.Top)
        }
      }.width('100%').padding({ left: this.compact ? 18 : 26, right: this.compact ? 18 : 26, top: 20, bottom: 28 })
        .constraintSize({ maxWidth: 1680 }).alignItems(HorizontalAlign.Start)
    }.width('100%').height('100%').align(Alignment.Top).scrollBar(BarState.Auto).edgeEffect(EdgeEffect.Spring)
  }
}

@Component
struct DesktopLiveLine {
  @Prop @Watch('draw') down: number[] = [];
  @Prop @Watch('draw') up: number[] = [];
  @Prop @Watch('draw') dark: boolean = false;
  private settings: RenderingContextSettings = new RenderingContextSettings(true);
  private ctx: CanvasRenderingContext2D = new CanvasRenderingContext2D(this.settings);
  private ready: boolean = false;

  private draw(): void {
    if (!this.ready) return;
    const w = this.ctx.width; const h = this.ctx.height;
    if (w <= 0 || h <= 0) return;
    const p = palette(this.dark);
    this.ctx.clearRect(0, 0, w, h);
    this.ctx.strokeStyle = p.border;
    this.ctx.lineWidth = 1;
    for (let i = 1; i < 5; i++) {
      const y = h * i / 5;
      this.ctx.beginPath(); this.ctx.moveTo(0, y); this.ctx.lineTo(w, y); this.ctx.stroke();
    }
    let max = 1;
    for (const v of this.down) max = Math.max(max, v);
    for (const v of this.up) max = Math.max(max, v);
    this.plot(this.down, p.chartDown, max, w, h);
    this.plot(this.up, p.chartUp, max, w, h);
  }

  private plot(data: number[], color: string, max: number, w: number, h: number): void {
    if (data.length < 2) return;
    this.ctx.strokeStyle = color; this.ctx.lineWidth = 2; this.ctx.lineJoin = 'round'; this.ctx.beginPath();
    for (let i = 0; i < data.length; i++) {
      const x = 2 + i * (w - 4) / (data.length - 1);
      const y = h - 5 - data[i] / max * (h - 10);
      if (i === 0) this.ctx.moveTo(x, y); else this.ctx.lineTo(x, y);
    }
    this.ctx.stroke();
  }

  build() {
    Canvas(this.ctx).width('100%').height(132)
      .onReady((): void => { this.ready = true; this.draw(); })
      .onAreaChange((): void => { this.draw(); })
  }
}
