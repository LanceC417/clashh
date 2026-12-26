// LogsPage：订阅 Go 内核日志并在页面生命周期内展示。

import { immersiveDestinationTitle } from '../common/ImmersiveDestinationTitle';
import { ClashClient, ClashClientState, I18n, RpcMethod, RpcResult } from 'proxy_core';
import { sanitizeLogPayload } from '../service/DiagSanitize';

type LogLevel = 'debug' | 'info' | 'warning' | 'error';

interface LogItem {
  id: number;
  level: LogLevel;
  time: string;
  payload: string;
}

/** 内核日志字段：实际 .so 推 logLevel/payload/time，旧实现推 type/payload，这里做兼容。 */
interface CoreLogMessage {
  type?: string;
  logLevel?: string;
  payload?: string;
  time?: number | string;
}

/** 内核封装层日志可能是中文稳定文本，展示前按当前语言替换；无法识别的日志保持原样。 */
function localizeCoreLog(payload: string): string {
  const initPrefix = 'ClashH 内核初始化完成，homeDir=';
  if (payload.startsWith(initPrefix)) {
    return I18n.t('core_log_init_done', payload.substring(initPrefix.length));
  }
  const invalidFdPrefix = 'TUN fd 无效(';
  const invalidFdMarker = ')，拒绝启动 TUN';
  if (payload.startsWith(invalidFdPrefix) && payload.endsWith(invalidFdMarker)) {
    const fd = Number(payload.substring(invalidFdPrefix.length, payload.length - invalidFdMarker.length));
    return I18n.t('core_log_invalid_tun_fd', fd);
  }
  if (payload.startsWith('TUN 启动参数: ')) {
    const match = payload.match(/^TUN 启动参数: device=(.+?) stack=(.+?) dnsHijack=(.+?) mtu=(\d+)$/);
    if (match !== null && match.length > 4) {
      return I18n.t('core_log_tun_params', match[1], match[2], match[3], Number(match[4]));
    }
  }
  if (payload.startsWith('启动 TUN 失败: ')) {
    return I18n.t('core_log_tun_start_failed', payload.substring('启动 TUN 失败: '.length));
  }
  const stoppedPrefix = 'TUN 启动完成时已停止，释放 fd=';
  if (payload.startsWith(stoppedPrefix)) {
    return I18n.t('core_log_tun_stopped_during_start', Number(payload.substring(stoppedPrefix.length)));
  }
  const startedPrefix = 'TUN 隧道已启动，fd=';
  if (payload.startsWith(startedPrefix)) {
    return I18n.t('core_log_tun_started', Number(payload.substring(startedPrefix.length)));
  }
  const listenerMixedPrefix = '[Listener] mixed 端口 ';
  const listenerMixedMarker = ' 未监听: ';
  if (payload.startsWith(listenerMixedPrefix)) {
    const at = payload.indexOf(listenerMixedMarker);
    if (at > listenerMixedPrefix.length) {
      const port = Number(payload.substring(listenerMixedPrefix.length, at));
      const detail = payload.substring(at + listenerMixedMarker.length);
      return I18n.t('core_log_listener_mixed_unavailable', port, detail);
    }
  }
  if (payload === 'TUN 隧道已停止') {
    return I18n.t('core_log_tun_stopped');
  }
  if (payload === '日志回调已注册') {
    return I18n.t('core_log_callback_registered');
  }
  if (payload === '[Listener] 代理监听器已启动') {
    return I18n.t('core_log_listener_started');
  }
  if (payload === '[Listener] 代理监听器已停止') {
    return I18n.t('core_log_listener_stopped');
  }
  if (payload === '[Listener] 配置尚未加载，跳过监听器更新') {
    return I18n.t('core_log_listener_no_config');
  }
  if (payload.startsWith('读取配置失败: ')) {
    return I18n.t('core_log_read_config_failed', payload.substring('读取配置失败: '.length));
  }
  if (payload.startsWith('解析配置失败: ')) {
    return I18n.t('core_log_parse_config_failed', payload.substring('解析配置失败: '.length));
  }
  const releasePrefix = '释放 NAPI 回调失败: status=';
  if (payload.startsWith(releasePrefix)) {
    return I18n.t('core_log_release_callback_failed', Number(payload.substring(releasePrefix.length)));
  }
  if (payload === 'startTun 缺少 fd 参数') {
    return I18n.t('core_log_start_tun_missing_fd');
  }
  const startTunFdPrefix = 'startTun 收到无效 fd: ';
  if (payload.startsWith(startTunFdPrefix)) {
    return I18n.t('core_log_start_tun_invalid_fd', Number(payload.substring(startTunFdPrefix.length)));
  }
  const setStateLenPrefix = 'setState 参数长度无效: ';
  if (payload.startsWith(setStateLenPrefix)) {
    return I18n.t('core_log_set_state_invalid_length', Number(payload.substring(setStateLenPrefix.length)));
  }
  if (payload.startsWith('setState 解析失败: ')) {
    return I18n.t('core_log_set_state_parse_failed', payload.substring('setState 解析失败: '.length));
  }
  const startLogPrefix = 'startLog 创建回调失败: status=';
  if (payload.startsWith(startLogPrefix)) {
    return I18n.t('core_log_start_log_callback_failed', Number(payload.substring(startLogPrefix.length)));
  }
  if (payload === 'startIpc 收到无效路径') {
    return I18n.t('core_log_start_ipc_invalid_path');
  }
  if (payload.startsWith('startTUN 解析 IPv4 地址失败: ')) {
    return I18n.t('core_log_start_tun_ipv4_failed',
      payload.substring('startTUN 解析 IPv4 地址失败: '.length));
  }
  if (payload.startsWith('startTUN 解析 IPv6 地址失败: ')) {
    return I18n.t('core_log_start_tun_ipv6_failed',
      payload.substring('startTUN 解析 IPv6 地址失败: '.length));
  }
  if (payload.startsWith('startTUN 启动失败: ')) {
    return I18n.t('core_log_start_tun_failed', payload.substring('startTUN 启动失败: '.length));
  }
  return payload;
}

@Component
export struct LogsPage {
  private destinationTitle: NavigationTitleOptions = immersiveDestinationTitle();
  @State level: string = 'info';
  @State items: LogItem[] = [];
  // 脱敏显示默认开启：日志正文里的订阅地址/IP 只显示类型占位。原始数据不受影响，关闭即看原文。
  @State maskOn: boolean = true;

  @StorageLink('ClashH.appForeground') @Watch('syncVisibility') appForeground: boolean = true;
  @StorageLink('ClashH.toolsTabActive') @Watch('syncVisibility') toolsTabActive: boolean = true;
  private pageShown: boolean = false;
  private observing: boolean = false;
  private observerQueue: Promise<void> = Promise.resolve();

  private client: ClashClient = ClashClient.getInstance();
  private messageHandler: (result: RpcResult) => void = (result: RpcResult) => this.onCoreMessage(result);
  levels: string[] = ['debug', 'info', 'warning', 'error'];

  aboutToAppear(): void {}

  private setPageShown(shown: boolean): void {
    this.pageShown = shown;
    this.syncVisibility();
  }

  syncVisibility(): void {
    // 本地消息处理先停；异步内核订阅请求串行，避免旧 Stop 在新 Set 之后落地。
    const wanted = this.pageShown && this.appForeground && this.toolsTabActive !== false;
    if (wanted && !this.observing) {
      this.client.onMessage(this.messageHandler);
      this.observing = true;
    } else if (!wanted && this.observing) {
      this.client.offMessage(this.messageHandler);
      this.observing = false;
    }
    this.observerQueue = this.observerQueue.then(async (): Promise<void> => {
      if (this.client.getState() !== ClashClientState.Connected) return;
      const current = this.pageShown && this.appForeground && this.toolsTabActive !== false;
      await this.client.request(current ? RpcMethod.SetLogObserver : RpcMethod.StopLogObserver);
    }).catch((): void => {
      // 订阅失败不输出可能包含端点或凭据的原始错误。
      console.warn('[LogsPage] 日志订阅状态更新失败');
    });
  }

  aboutToDisappear(): void {
    this.setPageShown(false);
  }

  colorForLevel(level: string): ResourceColor {
    if (level === 'error') return $r('app.color.error');
    if (level === 'warning') return $r('app.color.warning');
    if (level === 'debug') return $r('sys.color.font_secondary');
    return $r('sys.color.font_primary');
  }

  filteredItems(): LogItem[] {
    const threshold = this.levelIndex(this.level);
    return this.items.filter((item: LogItem) => this.levelIndex(item.level) >= threshold);
  }

  displayPayload(item: LogItem): string {
    const localized = localizeCoreLog(item.payload);
    return this.maskOn ? sanitizeLogPayload(localized) : localized;
  }

  private nextLogId: number = 0;

  private onCoreMessage(result: RpcResult): void {
    if (!this.observing || result.method !== RpcMethod.SetLogObserver || !result.result) {
      return;
    }
    try {
      const message = JSON.parse(result.result) as CoreLogMessage;
      const levelText: string = message.logLevel ?? message.type ?? 'info';
      const item: LogItem = {
        id: ++this.nextLogId,
        level: this.normalizeLevel(levelText),
        time: this.messageTime(message.time),
        payload: message.payload ?? ''
      };
      const updated = this.items.concat(item);
      this.items = updated.length > 500 ? updated.slice(updated.length - 500) : updated;
    } catch (error) {
      console.error('[LogsPage] 日志格式错误: ' + (error as Error).message);
    }
  }

  private normalizeLevel(level: string): LogLevel {
    const normalized = level.toLowerCase();
    if (normalized === 'error' || normalized === 'fatal') return 'error';
    if (normalized === 'warning' || normalized === 'warn') return 'warning';
    if (normalized === 'debug' || normalized === 'trace') return 'debug';
    return 'info';
  }

  private levelIndex(level: string): number {
    if (level === 'debug') return 0;
    if (level === 'info') return 1;
    if (level === 'warning') return 2;
    return 3;
  }

  /** 内核 time 为 Unix 秒；兼容 RFC3339 字符串，缺失时用本地时间。 */
  private messageTime(value: number | string | undefined): string {
    if (typeof value === 'number' && value > 0) {
      const date = new Date(value * 1000);
      return `${this.twoDigits(date.getHours())}:${this.twoDigits(date.getMinutes())}:${this.twoDigits(date.getSeconds())}`;
    }
    if (typeof value === 'string' && value.length >= 19) {
      return value.substring(11, 19);
    }
    return this.currentTime();
  }

  private currentTime(): string {
    const date = new Date();
    return `${this.twoDigits(date.getHours())}:${this.twoDigits(date.getMinutes())}:${this.twoDigits(date.getSeconds())}`;
  }

  private twoDigits(value: number): string {
    return value < 10 ? `0${value}` : String(value);
  }

  build() {
    NavDestination() {
      Column() {
        Row({ space: 8 }) {
          Row({ space: 4 }) {
            Text($r('app.string.logs_mask_toggle'))
              .fontSize(12)
              .fontColor(this.maskOn ? Color.White : $r('sys.color.font_secondary'))
            Text(this.maskOn ? $r('app.string.logs_on') : $r('app.string.logs_off'))
              .fontSize(12)
              .fontColor(this.maskOn ? Color.White : $r('sys.color.font_secondary'))
          }
          .padding({ left: 12, right: 12, top: 6, bottom: 6 })
          .backgroundColor(this.maskOn ? $r('app.color.brand') : $r('sys.color.comp_background_primary'))
          .borderRadius(14)
          .accessibilityText($r('app.string.logs_mask_toggle'))
          .accessibilityDescription(this.maskOn ? $r('app.string.logs_on') : $r('app.string.logs_off'))
          .onClick(() => { this.maskOn = !this.maskOn; })
          ForEach(this.levels, (lv: string) => {
            Text(lv.toUpperCase())
              .fontSize(12)
              .fontColor(this.level === lv ? Color.White : $r('sys.color.font_secondary'))
              .padding({ left: 12, right: 12, top: 6, bottom: 6 })
              .backgroundColor(this.level === lv ? $r('app.color.brand') : $r('sys.color.comp_background_primary'))
              .borderRadius(14)
              .accessibilityText(lv.toUpperCase())
              .onClick(() => { this.level = lv; })
          })
        }.padding({ left: 12, right: 12, bottom: 8 }).width('100%')

        if (this.items.length > 0) {
          Row() {
            Text($r('app.string.logs_count', this.items.length))
              .fontSize(12).fontColor($r('sys.color.font_secondary')).layoutWeight(1)
            Button($r('app.string.logs_clear'), { type: ButtonType.Normal })
              .buttonStyle(ButtonStyleMode.TEXTUAL).height(40).onClick(() => { this.items = []; })
          }.width('100%').padding({ left: 12, right: 12 })
        }
        if (this.filteredItems().length === 0) {
          Column() {
            Text(this.client.getState() === ClashClientState.Connected ?
              $r('app.string.logs_empty') : $r('app.string.logs_core_unavailable'))
              .fontSize(14).fontColor($r('sys.color.font_secondary'))
          }.width('100%').layoutWeight(1).justifyContent(FlexAlign.Center)
        } else {
          List({ space: 4 }) {
            ForEach(this.filteredItems(), (item: LogItem) => {
              ListItem() {
                Row({ space: 8 }) {
                  Text(item.level.toUpperCase()).fontSize(10).fontColor(this.colorForLevel(item.level)).width(56)
                  Text(item.time).fontSize(11).fontColor($r('sys.color.font_secondary')).width(64)
                  Text(this.displayPayload(item)).fontSize(12).layoutWeight(1).fontColor(this.colorForLevel(item.level))
                }.padding({ left: 12, right: 12, top: 6, bottom: 6 }).width('100%')
              }
            }, (item: LogItem) => String(item.id))
          }.layoutWeight(1).padding({ bottom: 24 }).scrollBar(BarState.Off)
        }
      }
      .width('100%').height('100%')
      .constraintSize({ maxWidth: 960 })
    }
    .onShown(() => this.setPageShown(true))
    .onHidden(() => this.setPageShown(false))
    .title($r('app.string.logs_title'), this.destinationTitle)
    .hideBackButton(false)
    .width('100%').height('100%').backgroundColor($r('sys.color.background_secondary'))
  }
}
