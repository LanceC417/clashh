import { DesktopHelpTip } from './DesktopHelpTip';
// TrafficPage：桌面「流量」页。只展示本机 ClashH 接管流量的真实持久化账本；
// 未接入的应用归因不猜测，残差/未知出口不分配给任何节点或配置。
import { common } from '@kit.AbilityKit';
import { picker } from '@kit.CoreFileKit';
import { ProfileRepository, ProfileStoreData } from '../service/ProfileRepository';
import {
  desktopTrafficLedger,
  DesktopTrafficDocument,
  DesktopTrafficState,
  TRAFFIC_HOUR_RETENTION_DAYS,
  TrafficChartSlot,
  TrafficEgressBucket,
  TrafficImportResult,
  TrafficProfileBucket,
  TrafficRangeTotals,
  trafficChartSlots,
  trafficDayFloor,
  trafficHasRolledDailyInRange,
  trafficRangeTotals,
  trafficNodesForProfile
} from './DesktopTrafficLedger';
import { DesktopPalette, L, displayError, errorText, formatBytes, formatDateTime, formatTime, palette } from './DesktopKit';

interface RangeBounds {
  from: number;
  to: number;
}

interface RangeChoice {
  key: string;
  zh: string;
  en: string;
}

interface TrafficMetricItem {
  key: string;
  label: string;
  value: string;
  detail: string;
  color: string;
}

const RANGE_CHOICES: RangeChoice[] = [
  { key: 'today', zh: '今天', en: 'Today' },
  { key: '7d', zh: '7 天', en: '7 days' },
  { key: '30d', zh: '30 天', en: '30 days' },
  { key: 'all', zh: '全部', en: 'All' },
  { key: 'custom', zh: '自定义', en: 'Custom' }
];
const DAY_MS: number = 86400000;
const CHART_MAX_BARS: number = 36;

@Component
export struct TrafficPage {
  @Prop lang: string = 'zh';
  @Prop dark: boolean = false;
  @Prop fontScale: number = 1.0;
  @Prop compact: boolean = false;
  @Prop active: boolean = true;
  // 不从父组件经 @Prop 传递原生 Context（对象会被观测包装，filesDir 等原生 getter 不可靠）；各页自行取宿主 UIAbility 上下文。
  private context: common.UIAbilityContext = this.getUIContext().getHostContext() as common.UIAbilityContext;
  @State state: DesktopTrafficState = desktopTrafficLedger.state();
  @State liveNames: Record<string, string> = {};
  @State rangeKey: string = 'today';
  @State chartHourly: boolean = true;
  @State dimension: string = 'profile';
  @State selectedTrafficProfile: string = '';
  @State detailFilter: string = '';
  @State customFromText: string = '';
  @State customToText: string = '';
  @State customFromMs: number = 0;
  @State customToMs: number = 0;
  @State customError: string = '';
  @State refreshing: boolean = false;
  @State exporting: boolean = false;
  @State importing: boolean = false;
  @State clearing: boolean = false;
  @State actionMessage: string = '';
  @State actionError: string = '';
  private listener: (state: DesktopTrafficState) => void = (state: DesktopTrafficState): void => { this.state = state; };

  aboutToAppear(): void {
    this.context = this.getUIContext().getHostContext() as common.UIAbilityContext;
    const today: number = trafficDayFloor(Date.now());
    if (this.customFromText.length === 0) this.customFromText = this.dateInput(today);
    if (this.customToText.length === 0) this.customToText = this.dateInput(today);
    if (this.customFromMs === 0) this.customFromMs = today;
    if (this.customToMs === 0) this.customToMs = today;
    desktopTrafficLedger.subscribe(this.listener);
    void this.loadProfiles();
  }

  aboutToDisappear(): void {
    desktopTrafficLedger.unsubscribe(this.listener);
  }

  private p(): DesktopPalette { return palette(this.dark); }

  private fs(base: number): number { return Math.round(base * this.fontScale); }

  private controlHeight(base: number): number { return Math.round((base + 8) * this.fontScale); }

  private pad(): number { return this.compact ? 14 : 18; }

  private padH(): number { return this.compact ? 18 : 26; }

  private two(n: number): string { return n < 10 ? '0' + n.toString() : n.toString(); }

  private dateInput(ms: number): string {
    const d: Date = new Date(ms);
    return d.getFullYear().toString() + '-' + this.two(d.getMonth() + 1) + '-' + this.two(d.getDate());
  }

  private fileStamp(ms: number): string {
    const d: Date = new Date(ms);
    return d.getFullYear().toString() + this.two(d.getMonth() + 1) + this.two(d.getDate()) + '-' +
      this.two(d.getHours()) + this.two(d.getMinutes()) + this.two(d.getSeconds());
  }

  private shiftDay(ms: number, delta: number): number {
    const d: Date = new Date(ms);
    d.setDate(d.getDate() + delta);
    d.setHours(0, 0, 0, 0);
    return d.getTime();
  }

  private parseDate(text: string): number {
    const trimmed: string = text.trim();
    const parts: string[] = trimmed.split('-');
    if (!/^\d{4}-\d{2}-\d{2}$/.test(trimmed) || parts.length !== 3) return NaN;
    const y: number = Number(parts[0]);
    const m: number = Number(parts[1]);
    const day: number = Number(parts[2]);
    if (!Number.isInteger(y) || !Number.isInteger(m) || !Number.isInteger(day) || y < 2000 || y > 2200) return NaN;
    const d: Date = new Date(y, m - 1, day);
    if (d.getFullYear() !== y || d.getMonth() !== m - 1 || d.getDate() !== day) return NaN;
    d.setHours(0, 0, 0, 0);
    return d.getTime();
  }

  private rangeBounds(): RangeBounds {
    const today: number = trafficDayFloor(Date.now());
    if (this.rangeKey === '7d') return { from: this.shiftDay(today, -6), to: this.shiftDay(today, 1) };
    if (this.rangeKey === '30d') return { from: this.shiftDay(today, -29), to: this.shiftDay(today, 1) };
    if (this.rangeKey === 'all') return { from: 0, to: Number.MAX_SAFE_INTEGER };
    if (this.rangeKey === 'custom') {
      const from: number = trafficDayFloor(this.customFromMs);
      const to: number = this.shiftDay(trafficDayFloor(this.customToMs), 1);
      return { from: from, to: to > from ? to : from + DAY_MS };
    }
    return { from: today, to: this.shiftDay(today, 1) };
  }

  private earliestRecordedDay(doc: DesktopTrafficDocument, now: number): number {
    let earliest: number = doc.anchorAt > 0 ? doc.anchorAt : now;
    for (const b of doc.hourly) earliest = Math.min(earliest, b.start);
    for (const b of doc.daily) earliest = Math.min(earliest, b.start);
    return trafficDayFloor(earliest);
  }

  private chartBounds(): RangeBounds {
    const now: number = Date.now();
    const today: number = trafficDayFloor(now);
    const b: RangeBounds = this.rangeBounds();
    if (this.rangeKey === 'all') {
      return { from: this.earliestRecordedDay(this.state.doc, now), to: this.shiftDay(today, 1) };
    }
    return b;
  }

  private totals(): TrafficRangeTotals {
    const b: RangeBounds = this.rangeBounds();
    return trafficRangeTotals(this.state.doc, b.from, b.to);
  }

  private slots(): TrafficChartSlot[] {
    const b: RangeBounds = this.chartBounds();
    return trafficChartSlots(this.state.doc, b.from, b.to, this.chartHourly, CHART_MAX_BARS);
  }

  private hourlyRolledNotice(): boolean {
    const b: RangeBounds = this.chartBounds();
    return this.chartHourly && trafficHasRolledDailyInRange(this.state.doc, b.from, b.to);
  }

  private hasData(): boolean {
    return this.state.doc.hourly.length > 0 || this.state.doc.daily.length > 0;
  }

  private slotMax(slots: TrafficChartSlot[]): number {
    let max: number = 1;
    for (const slot of slots) max = Math.max(max, slot.upload + slot.download);
    return max;
  }

  private hasChartData(slots: TrafficChartSlot[]): boolean {
    for (const slot of slots) {
      if (slot.upload > 0 || slot.download > 0) return true;
    }
    return false;
  }

  private share(value: number, total: number): string {
    if (total <= 0 || value <= 0) return '0%';
    return Math.max(1, Math.min(100, Math.round(value / total * 100))).toString() + '%';
  }

  private barHeight(value: number, max: number): number {
    if (value <= 0) return 0;
    return Math.max(1, Math.round(value / max * 116));
  }

  private rangeLabel(choice: RangeChoice): string { return L(this.lang, choice.zh, choice.en); }

  private selectRange(key: string): void {
    this.detailFilter = ''; this.selectedTrafficProfile = '';
    this.rangeKey = key;
    this.chartHourly = key === 'today';
    this.actionMessage = '';
    this.actionError = '';
    if (key === 'custom') this.customError = '';
  }

  private applyCustom(): void {
    const from: number = this.parseDate(this.customFromText);
    const to: number = this.parseDate(this.customToText);
    if (!Number.isFinite(from) || !Number.isFinite(to)) {
      this.customError = L(this.lang, '请输入有效日期，格式为 YYYY-MM-DD。', 'Enter valid dates in YYYY-MM-DD format.');
      return;
    }
    if (to < from) {
      this.customError = L(this.lang, '结束日期不能早于开始日期。', 'The end date cannot be earlier than the start date.');
      return;
    }
    const today: number = trafficDayFloor(Date.now());
    if (from > today) {
      this.customError = L(this.lang, '开始日期不能晚于今天。', 'The start date cannot be later than today.');
      return;
    }
    this.customFromMs = from;
    this.customToMs = Math.min(to, today);
    this.customError = '';
    const days: number = Math.round((this.customToMs - this.customFromMs) / DAY_MS) + 1;
    this.chartHourly = days <= 3;
  }

  private profileName(id: string): string {
    const live: string | undefined = this.liveNames[id];
    if (live !== undefined && live.length > 0) return live;
    const saved: string | undefined = this.state.doc.profileNames[id];
    if (saved !== undefined && saved.length > 0) return saved;
    return id.length > 0 ? id : L(this.lang, '未知配置', 'Unknown profile');
  }

  private async loadProfiles(): Promise<void> {
    try {
      const store: ProfileStoreData = await new ProfileRepository(this.context).list();
      const next: Record<string, string> = {};
      for (const p of store.profiles) next[p.uid] = p.name;
      this.liveNames = next;
    } catch (e) {
      console.warn('[TrafficPage] profile names unavailable: ' + errorText(e));
    }
  }

  private async refreshNow(): Promise<void> {
    if (this.refreshing || this.importing || this.exporting || this.clearing || !this.state.loaded) return;
    this.refreshing = true;
    this.actionMessage = '';
    this.actionError = '';
    try {
      await this.loadProfiles();
      await desktopTrafficLedger.sampleNow();
      if (!this.state.sampling) {
        this.actionMessage = L(this.lang, '当前未在采样；历史账本仍可查看。连接 ClashH 后会自动继续记录。', 'Sampling is paused; recorded history remains available and resumes after ClashH connects.');
      }
    } catch (e) {
      this.actionError = L(this.lang, '刷新失败：', 'Refresh failed: ') + displayError(e, this.lang);
    } finally {
      this.refreshing = false;
    }
  }

  private async pickImportFile(): Promise<void> {
    if (this.importing || this.exporting || this.clearing || !this.state.loaded) return;
    this.importing = true;
    this.actionMessage = '';
    this.actionError = '';
    try {
      const options: picker.DocumentSelectOptions = new picker.DocumentSelectOptions();
      options.maxSelectNumber = 1;
      const uris: string[] = await new picker.DocumentViewPicker(this.context).select(options);
      if (uris.length === 0 || uris[0].length === 0) {
        this.actionMessage = L(this.lang, '未选择文件，已取消导入。', 'No file selected; import cancelled.');
        return;
      }
      // 选择器已返回：先释放选择阶段的忙状态，确认对话框的次级按钮才会启动事务导入。
      this.importing = false;
      this.confirmImport(uris[0]);
    } catch (e) {
      this.actionError = L(this.lang, '无法打开文件选择器：', 'Unable to open the file picker: ') + displayError(e, this.lang);
    } finally {
      this.importing = false;
    }
  }

  private confirmImport(uri: string): void {
    if (this.importing || this.exporting || this.clearing || uri.length === 0) return;
    const p: DesktopPalette = this.p();
    this.getUIContext().showAlertDialog({
      title: L(this.lang, '用所选 JSON 替换本地流量账本？', 'Replace the local traffic ledger with the selected JSON?'),
      message: L(this.lang, '将先校验所选导出文件，再完整替换当前数据库账本的小时/日汇总、配置与实际出口明细，并采用文件中的采样锚点。当前记录会被覆盖且不可恢复。只替换本地流量账本，不会修改配置、连接状态、内核计数或其它账本；校验或写入失败时数据库事务回滚，保留当前记录。', 'The selected export is validated first, then it replaces the entire database ledger: hourly/daily totals, profile and actual-egress detail, and the sampling anchor from the file. Current records will be overwritten and cannot be recovered. Only this local traffic ledger changes; profiles, connections, core counters and other ledgers are untouched. If validation or writing fails, the database transaction rolls back and current records are kept.'),
      autoCancel: true,
      alignment: DialogAlignment.Center,
      primaryButton: {
        value: L(this.lang, '取消', 'Cancel'), fontColor: p.secondary, action: (): void => {}
      },
      secondaryButton: {
        value: L(this.lang, '验证并替换', 'Validate and replace'), fontColor: p.danger,
        action: (): void => { void this.importLedger(uri); }
      }
    });
  }

  private async importLedger(uri: string): Promise<void> {
    if (this.importing || this.exporting || this.clearing) return;
    this.importing = true;
    this.actionMessage = '';
    this.actionError = '';
    try {
      const imported: TrafficImportResult = await desktopTrafficLedger.importSnapshot(uri);
      await this.loadProfiles();
      this.rangeKey = 'all';
      this.chartHourly = false;
      this.actionMessage = L(this.lang,
        '导入成功：已替换本地数据库账本并切换为全部时间范围，共 ' + imported.bucketCount.toString() + ' 个汇总桶，合计 ' + formatBytes(imported.upload + imported.download) + '。',
        'Import complete: the database ledger was replaced and the range switched to All. ' + imported.bucketCount.toString() + ' summary buckets, ' + formatBytes(imported.upload + imported.download) + ' in total.');
    } catch (e) {
      this.actionError = L(this.lang, '导入失败，当前账本未被替换：', 'Import failed; the current ledger was not replaced: ') + this.friendlyImportError(e);
    } finally {
      this.importing = false;
    }
  }

  private friendlyImportError(error: Object | null | undefined): string {
    const raw: string = errorText(error);
    if (raw === 'TRAFFIC_IMPORT_INVALID_JSON') return L(this.lang, '所选文件不是有效的 JSON 文本，未导入。', 'The selected file is not valid JSON text; nothing was imported.') + ' (' + raw + ')';
    if (raw === 'TRAFFIC_IMPORT_UNSUPPORTED_FORMAT') return L(this.lang, '所选文件不是 ClashH 流量账本导出或兼容的旧账本格式，未导入。', 'The selected file is not a ClashH traffic-ledger export or compatible legacy ledger; nothing was imported.') + ' (' + raw + ')';
    if (raw === 'TRAFFIC_LEDGER_INVALID_HEADER' || raw === 'TRAFFIC_LEDGER_INVALID_BUCKET' || raw === 'TRAFFIC_LEDGER_INVALID_PROFILE' || raw === 'TRAFFIC_LEDGER_INVALID_EGRESS' || raw === 'TRAFFIC_LEDGER_INVALID_NAMES') {
      return L(this.lang, '账本内容校验失败：格式版本、时间桶、整数流量或归因明细不一致，未导入。', 'Ledger validation failed: the format version, time buckets, integer counters or attribution detail are inconsistent; nothing was imported.') + ' (' + raw + ')';
    }
    if (raw.startsWith('TRAFFIC_IMPORT_READ_FAILED')) return L(this.lang, '无法读取所选文件，请检查文件是否仍在原位置及访问权限。', 'Could not read the selected file; check that it is still available and accessible.') + ' (' + raw + ')';
    if (raw === 'TRAFFIC_IMPORT_TOO_LARGE') return L(this.lang, '所选账本文件超过 8 MB 上限，未读取也未导入。', 'The selected ledger exceeds the 8 MB limit; it was not read or imported.') + ' (' + raw + ')';
    if (raw.startsWith('TRAFFIC_DB_')) return L(this.lang, '本地账本数据库未能提交导入，事务已回滚，原有记录保留。', 'The local ledger database could not commit the import; the transaction rolled back and existing records were kept.') + ' (' + raw + ')';
    if (raw === 'TRAFFIC_LEDGER_NOT_LOADED' || raw === 'TRAFFIC_LEDGER_BUSY') return L(this.lang, '本地账本当前未就绪或正在执行其它操作，请稍后重试。', 'The local ledger is not ready or is busy with another operation; try again shortly.') + ' (' + raw + ')';
    return displayError(error, this.lang);
  }

  private async exportLedger(): Promise<void> {
    if (this.exporting || this.importing || this.clearing || !this.hasData()) return;
    this.exporting = true;
    this.actionMessage = '';
    this.actionError = '';
    try {
      const options: picker.DocumentSaveOptions = new picker.DocumentSaveOptions();
      options.newFileNames = ['ClashH-traffic-' + this.fileStamp(Date.now()) + '.json'];
      options.fileSuffixChoices = ['ClashH traffic|.json'];
      const result: string[] = await new picker.DocumentViewPicker(this.context).save(options);
      if (result.length === 0 || result[0].length === 0) {
        this.actionMessage = L(this.lang, '未选择保存位置，已取消导出。', 'No save location selected; export cancelled.');
        return;
      }
      const written: number = await desktopTrafficLedger.exportSnapshot(result[0]);
      this.actionMessage = L(this.lang, '已导出完整账本 JSON（', 'Exported complete ledger JSON (') + formatBytes(written) +
        L(this.lang, '）到所选文件。', ') to the selected file.');
    } catch (e) {
      this.actionError = L(this.lang, '导出失败，未确认写入所选文件：', 'Export failed; the selected file could not be confirmed as written: ') + this.friendlyWriteError(e);
    } finally {
      this.exporting = false;
    }
  }

  private confirmClear(): void {
    if (this.clearing || this.exporting || this.importing || !this.hasData()) return;
    const p: DesktopPalette = this.p();
    this.getUIContext().showAlertDialog({
      title: L(this.lang, '清理本地流量历史？', 'Clear local traffic history?'),
      message: L(this.lang, '将删除本账本记录的全部小时/日流量并重设采样锚点，操作不可恢复。只清理本地历史，不会断开连接、关闭连接或重置内核与其它账本。', 'All hourly/daily usage recorded in this ledger will be deleted and the sampling anchor reset. This cannot be undone. It only clears local history; it does not disconnect, close connections or reset the core or other ledgers.'),
      autoCancel: true,
      alignment: DialogAlignment.Center,
      primaryButton: {
        value: L(this.lang, '取消', 'Cancel'), fontColor: p.secondary, action: (): void => {}
      },
      secondaryButton: {
        value: L(this.lang, '清理并重设锚点', 'Clear and reset anchor'), fontColor: p.danger,
        action: (): void => { void this.clearLedger(); }
      }
    });
  }

  private confirmClearSelectedRange(): void {
    if (this.rangeKey === 'all' || !this.hasData() || this.clearing || this.exporting || this.importing) return;
    const bounds = this.rangeBounds();
    this.getUIContext().showAlertDialog({
      title: L(this.lang, '清理当前选定日期？', 'Clear selected dates?'),
      message: L(this.lang, '仅删除当前日期范围内的本地流量和审计明细，其他日期保留，不影响连接。不可撤销。', 'Only local usage and audit details in this date range will be removed. Other days and connections remain unchanged. This is irreversible.'),
      autoCancel: true, alignment: DialogAlignment.Center,
      primaryButton: { value: L(this.lang, '取消', 'Cancel'), fontColor: this.p().secondary, action: (): void => {} },
      secondaryButton: { value: L(this.lang, '清理所选日期', 'Clear selected dates'), fontColor: this.p().danger, action: (): void => { void this.clearSelectedRange(bounds.from, bounds.to); } }
    });
  }

  private async clearSelectedRange(fromMs: number, toMs: number): Promise<void> {
    if (this.clearing || this.exporting || this.importing) return;
    this.clearing = true;
    this.actionMessage = ''; this.actionError = '';
    try {
      await desktopTrafficLedger.clearDateRange(fromMs, toMs);
      this.actionMessage = L(this.lang, '已清理所选日期，其他历史保留。', 'Selected dates cleared; other history retained.');
    } catch (e) {
      this.actionError = L(this.lang, '日期清理失败：', 'Date cleanup failed: ') + this.friendlyWriteError(e);
    } finally { this.clearing = false; }
  }

  private async clearLedger(): Promise<void> {
    if (this.clearing || this.exporting || this.importing) return;
    this.clearing = true;
    this.actionMessage = '';
    this.actionError = '';
    try {
      await desktopTrafficLedger.clearHistory();
      this.actionMessage = L(this.lang, '已清理本地流量历史并重设采样锚点；后续仅记录新流量。', 'Local traffic history cleared and the sampling anchor reset; only new traffic will be recorded.');
    } catch (e) {
      this.actionError = L(this.lang, '清理失败，数据库回滚，原账本保留：', 'Clear failed; the database rolled back and the original ledger was kept: ') + this.friendlyWriteError(e);
    } finally {
      this.clearing = false;
    }
  }

  private statusColor(): string {
    if (this.state.lastSampleError.length > 0 || this.state.historyError.length > 0 || this.state.storageError.length > 0) return this.p().warning;
    return this.state.sampling ? this.p().success : this.p().muted;
  }

  private statusText(): string {
    if (this.state.sampling) {
      if (this.state.lastSampleError.length > 0) return L(this.lang, '采样出现异常，保留上次已确认账本并自动重试', 'Sampling issue; last confirmed ledger kept while retrying');
      return L(this.lang, '正在采样 · 本机 ClashH 内核真实总量与连接累计', 'Sampling live local ClashH totals and per-connection counters');
    }
    if (this.state.corePhase === 'connecting') return L(this.lang, '正在连接；内核确认后自动开始采样', 'Connecting; sampling starts after the core confirms');
    if (this.state.corePhase === 'disconnecting') return L(this.lang, '正在断开；历史账本保留', 'Disconnecting; recorded history is retained');
    if (this.state.corePhase === 'error') return L(this.lang, '内核连接异常，采样已暂停；历史账本保留', 'Core connection issue; sampling paused and history retained');
    return L(this.lang, '当前未连接：采样暂停，历史账本仍可查看', 'Not connected: sampling paused; history remains available');
  }

  private friendlyStorageError(): string {
    const raw: string = this.state.storageError;
    if (raw.startsWith('TRAFFIC_DB_')) {
      return L(this.lang, '本地账本数据库读写或事务未完成，已停止写入以保护现有记录。', 'The local ledger database read, write or transaction did not complete; writes stopped to protect existing records.') + ' (' + raw + ')';
    }
    if (raw === 'TRAFFIC_LEDGER_INVALID_JSON' || raw === 'TRAFFIC_LEDGER_INVALID_HEADER' ||
      raw === 'TRAFFIC_LEDGER_INVALID_BUCKET' || raw === 'TRAFFIC_LEDGER_INVALID_PROFILE' || raw === 'TRAFFIC_LEDGER_INVALID_EGRESS' ||
      raw === 'TRAFFIC_LEDGER_INVALID_NAMES') {
      return L(this.lang, '本地旧版流量账本备份或已有历史数据校验失败（损坏或版本不兼容），未替换现有记录。', 'Validation failed for the legacy traffic-ledger backup or existing history (corrupt or incompatible); existing records were not replaced.') + ' (' + raw + ')';
    }
    return raw.length > 0 ? raw : L(this.lang, '未返回具体存储错误。', 'No specific storage error was returned.');
  }

  private friendlyWriteError(error: Object | null | undefined): string {
    const raw: string = errorText(error);
    if (raw.startsWith('TRAFFIC_LEGACY_CLEANUP_FAILED')) {
      return L(this.lang, '账本清理已提交，但旧版 JSON 备份未能移除；数据库记录不受影响，下次清理时会再次尝试。', 'The ledger cleanup committed, but the legacy JSON backup could not be removed; database records are unaffected and removal will be retried on the next cleanup.') + ' (' + raw + ')';
    }
    if (raw.startsWith('TRAFFIC_EXPORT_WRITE_FAILED')) {
      return L(this.lang, '无法写入所选目标文件，请检查文件名、访问权限或剩余空间。', 'Could not write the selected destination file; check its name, access permission or available space.') + ' (' + raw + ')';
    }
    if (raw === 'TRAFFIC_EXPORT_NO_TARGET') return L(this.lang, '未取得可写的目标文件，未导出。', 'No writable destination file was provided; nothing was exported.') + ' (' + raw + ')';
    if (raw === 'TRAFFIC_LEDGER_NOT_PERSISTED') {
      return L(this.lang, '最新数据尚未确认写入本地数据库，本次未导出，避免生成与账本不一致的副本。', 'The latest data is not yet confirmed as committed to the local database; nothing was exported, avoiding a copy inconsistent with the ledger.') + ' (' + raw + ')';
    }
    if (raw.startsWith('TRAFFIC_DB_')) {
      return L(this.lang, '本地账本数据库未完成该操作，事务已回滚，原有记录保留。', 'The local ledger database did not complete the operation; the transaction rolled back and existing records were kept.') + ' (' + raw + ')';
    }
    if (raw === 'TRAFFIC_LEDGER_NOT_LOADED' || raw === 'TRAFFIC_LEDGER_BUSY') return L(this.lang, '账本未就绪或正忙，请稍后重试，未改动已有记录。', 'The ledger is not ready or is busy; try again shortly. Existing records were not changed.') + ' (' + raw + ')';
    return raw.length > 0 ? displayError(error, this.lang) : L(this.lang, '未返回具体错误。', 'No specific error was returned.');
  }

  private legacyNoticeText(): string {
    const raw: string = this.state.storageNotice;
    if (raw.startsWith('TRAFFIC_LEGACY_CLEANUP_FAILED')) {
      return L(this.lang, '新版数据库账本已生效，但旧版 JSON 备份未能移除；数据库记录不受影响，也不会再读取该备份。下次清理时会再次尝试移除。', 'The new database ledger is active, but the old JSON backup could not be removed. Database records are unaffected and the backup is no longer read; its removal will be retried on the next cleanup.') + ' (' + raw + ')';
    }
    return raw;
  }

  private friendlySampleError(): string {
    const raw: string = this.state.lastSampleError;
    if (raw === 'TRAFFIC_COUNTERS_REBASED') return L(this.lang, '检测到内核计数回退，已重设采样基线；回退前未确认的字节未计入。', 'Core counters moved backwards; the sampling baseline was reset and unconfirmed bytes were not counted.');
    if (raw === 'TRAFFIC_COUNTER_MISMATCH') return L(this.lang, '连接明细增量与内核总量不一致，该方向字节保留在未归因中，未分摊给节点。', 'Connection detail increments did not match core totals; those bytes stay unattributed rather than being assigned to nodes.');
    if (raw === 'TRAFFIC_CHANNEL_UNAVAILABLE') return L(this.lang, '内核控制通道暂不可达，保留上次成功账本并自动重试。', 'The core control channel is unavailable; the last successful ledger is kept while retrying.');
    if (raw === 'TRAFFIC_INVALID_RESPONSE' || raw === 'TRAFFIC_INVALID_COUNTERS') return L(this.lang, '内核返回的流量数据无效，本次未计入并自动重试。', 'The core returned invalid traffic data; this sample was not counted and will retry.');
    return L(this.lang, '本次采样失败，保留上次成功账本并自动重试：', 'Sampling failed; the last successful ledger is kept while retrying: ') + raw;
  }

  @Builder
  private rangeButton(choice: RangeChoice) {
    Button(this.rangeLabel(choice))
      .fontSize(this.fs(12)).fontWeight(this.rangeKey === choice.key ? FontWeight.Medium : FontWeight.Normal)
      .fontColor(this.rangeKey === choice.key ? this.p().accentStrong : this.p().secondary)
      .backgroundColor(this.rangeKey === choice.key ? this.p().surface : this.p().input)
      .border({ width: 1, color: this.rangeKey === choice.key ? this.p().border : Color.Transparent })
      .height(this.controlHeight(30)).borderRadius(6).padding({ left: 9, right: 9 })
      .onClick((): void => { this.selectRange(choice.key); })
  }

  @Builder
  private dateField(label: string, value: string, isStart: boolean) {
    Column({ space: 4 }) {
      Text(label).fontSize(this.fs(11)).fontColor(this.p().muted)
      TextInput({ text: value, placeholder: 'YYYY-MM-DD' })
        .type(InputType.Normal).maxLength(10).fontSize(this.fs(13)).fontColor(this.p().text)
        .placeholderColor(this.p().muted).backgroundColor(this.p().input)
        .border({ width: 1, color: this.p().border, radius: 8 })
        .height(this.controlHeight(30)).padding({ left: 10, right: 10 }).width('100%')
        .onChange((next: string): void => {
          if (isStart) this.customFromText = next; else this.customToText = next;
          this.customError = '';
        })
    }.alignItems(HorizontalAlign.Start).layoutWeight(1)
  }

  @Builder
  private customRange() {
    Column({ space: 8 }) {
      if (this.compact) {
        Column({ space: 8 }) {
          Row() { this.dateField(L(this.lang, '开始日期（含）', 'Start date (inclusive)'), this.customFromText, true) }.width('100%')
          Row() { this.dateField(L(this.lang, '结束日期（含）', 'End date (inclusive)'), this.customToText, false) }.width('100%')
          Button(L(this.lang, '应用日期范围', 'Apply date range')).fontSize(this.fs(12)).fontWeight(FontWeight.Medium)
            .fontColor(this.p().accentStrong).backgroundColor(this.p().accentSoft).height(this.controlHeight(30)).borderRadius(8)
            .onClick((): void => { this.applyCustom(); })
        }.width('100%').alignItems(HorizontalAlign.Start)
      } else {
        Row({ space: 10 }) {
          this.dateField(L(this.lang, '开始日期（含）', 'Start date (inclusive)'), this.customFromText, true)
          this.dateField(L(this.lang, '结束日期（含）', 'End date (inclusive)'), this.customToText, false)
          Button(L(this.lang, '应用', 'Apply')).fontSize(this.fs(12)).fontWeight(FontWeight.Medium)
            .fontColor(this.p().accentStrong).backgroundColor(this.p().accentSoft).height(this.controlHeight(32)).borderRadius(8)
            .padding({ left: 18, right: 18 }).margin({ top: 18 })
            .onClick((): void => { this.applyCustom(); })
        }.width('100%').alignItems(VerticalAlign.Bottom)
      }
      if (this.customError.length > 0) {
        Text(this.customError).fontSize(this.fs(12)).fontColor(this.p().danger).width('100%')
      }
      Text(L(this.lang, '按本地日期闭区间统计，按小时图适合最近数日；更早数据保留为按日。', 'Uses inclusive local calendar dates. The hourly chart suits recent days; older data is kept as daily totals.'))
        .fontSize(this.fs(11)).fontColor(this.p().muted).width('100%').lineHeight(this.fs(16))
    }.width('100%').alignItems(HorizontalAlign.Start)
  }

  @Builder
  private statusBar() {
    Column({ space: 8 }) {
      Row({ space: 8 }) {
        Row().width(7).height(7).borderRadius(4).backgroundColor(this.statusColor())
        Text(this.statusText()).fontSize(this.fs(12)).fontColor(this.state.lastSampleError.length > 0 ? this.p().warning : this.p().secondary)
          .layoutWeight(1).maxLines(2).textOverflow({ overflow: TextOverflow.Ellipsis })
        DesktopHelpTip({ message: L(this.lang, '账本保存在应用沙箱的关系型数据库（relationalStore），每次同步在事务中提交小时/日汇总、配置与实际出口明细及保留 7 天的审计样本；数据库写入失败时保留已确认记录并自动重试。可将完整账本导出为所选位置的 JSON；导入会先校验再在事务内完整替换本地账本、采用文件中的采样锚点并重置采样基线，校验或提交失败则保留原账本。', 'The ledger is stored in the app sandbox using a relational database (relationalStore). Each sync commits hourly/daily totals, profile and actual-egress detail, and audit samples retained for 7 days in a transaction; on a database write failure, confirmed records are retained and the write retries automatically. Export writes the complete ledger as JSON to a chosen destination. Import validates first, then replaces the entire local ledger in a transaction using the file anchor and resetting the sampling baseline; failed validation or commit keeps the original ledger.') + '\n\n' + L(this.lang, '清理须二次确认，仅重设本账本锚点并删除本数据库账本、明细与样本，不调用内核 Reset，不影响内核累计、其它页面或移动端月账本。', 'Clearing requires confirmation and only resets this ledger anchor and deletes this database ledger, its detail and samples. It does not call core Reset and does not affect core counters, other pages or the mobile monthly ledger.'), title: L(this.lang, '账本存储与清理范围', 'Ledger storage and clearing'), lang: this.lang, dark: this.dark, fontScale: this.fontScale })
      }.width('100%').alignItems(VerticalAlign.Center)
      if (this.state.historyError.length > 0) {
        Text(L(this.lang, '连接历史暂时不可用：活跃连接仍可确认，新关闭或短连接的字节可能只计入总量并保留为未归因。', 'Connection history is temporarily unavailable: active flows can still be confirmed, while bytes from newly closed or short flows may only be counted in totals and stay unattributed.'))
          .fontSize(this.fs(11)).fontColor(this.p().warning).width('100%').lineHeight(this.fs(16))
      }
      if (this.state.lastSampleError.length > 0 && this.state.lastSampleError !== 'TRAFFIC_COUNTERS_REBASED') {
        Text(this.friendlySampleError()).fontSize(this.fs(11)).fontColor(this.p().warning).width('100%').lineHeight(this.fs(16))
      }
    }.width('100%').alignItems(HorizontalAlign.Start)
  }

  @Builder
  private actionButton(label: string, color: string, bg: string, borderColor: string, enabled: boolean, fill: boolean, action: () => void) {
    Button(label).fontSize(this.fs(12)).fontWeight(FontWeight.Medium).fontColor(enabled ? color : this.p().muted)
      .backgroundColor(enabled ? bg : this.p().surfaceAlt).border({ width: 1, color: enabled ? borderColor : this.p().border })
      .height(this.controlHeight(30)).borderRadius(8).padding({ left: fill ? 6 : 12, right: fill ? 6 : 12 })
      .layoutWeight(fill ? 1 : 0).enabled(enabled).opacity(enabled ? 1 : 0.72).onClick(action)
  }

  @Builder
  private toolbarActions(stacked: boolean) {
    if (stacked) {
      Column({ space: 8 }) {
        Row({ space: 8 }) {
          this.actionButton(this.exporting ? L(this.lang, '导出中…', 'Exporting…') : L(this.lang, '导出 JSON', 'Export JSON'),
            this.p().accentStrong, this.p().accentSoft, this.p().accentSoft,
            !this.exporting && !this.importing && !this.clearing && this.hasData() && this.state.loaded, true, (): void => { void this.exportLedger(); })
          this.actionButton(this.importing ? L(this.lang, '导入中…', 'Importing…') : L(this.lang, '导入 JSON', 'Import JSON'),
            this.p().secondary, this.p().surfaceAlt, this.p().border,
            !this.importing && !this.exporting && !this.clearing && this.state.loaded, true, (): void => { void this.pickImportFile(); })
        }.width('100%').alignItems(VerticalAlign.Center)
        Row() {
          this.actionButton(this.clearing ? L(this.lang, '清理中…', 'Clearing…') : L(this.lang, '清理历史', 'Clear history'),
            this.p().danger, this.p().dangerSoft, this.p().dangerSoft,
            !this.clearing && !this.exporting && !this.importing && this.hasData() && this.state.loaded, true, (): void => { this.confirmClear(); })
          this.actionButton(L(this.lang, '清理所选日期', 'Clear selected dates'), this.p().danger, this.p().dangerSoft, this.p().dangerSoft,
            this.rangeKey !== 'all' && !this.clearing && !this.exporting && !this.importing && this.hasData() && this.state.loaded, true, (): void => { this.confirmClearSelectedRange(); })
        }.width('100%').alignItems(VerticalAlign.Center)
      }.width('100%')
    } else {
      Row({ space: 8 }) {
        this.actionButton(this.exporting ? L(this.lang, '导出中…', 'Exporting…') : L(this.lang, '导出 JSON', 'Export JSON'),
          this.p().accentStrong, this.p().accentSoft, this.p().accentSoft,
          !this.exporting && !this.importing && !this.clearing && this.hasData() && this.state.loaded, false, (): void => { void this.exportLedger(); })
        this.actionButton(this.importing ? L(this.lang, '导入中…', 'Importing…') : L(this.lang, '导入 JSON', 'Import JSON'),
          this.p().secondary, this.p().surfaceAlt, this.p().border,
          !this.importing && !this.exporting && !this.clearing && this.state.loaded, false, (): void => { void this.pickImportFile(); })
        this.actionButton(this.clearing ? L(this.lang, '清理中…', 'Clearing…') : L(this.lang, '清理历史', 'Clear history'),
          this.p().danger, this.p().dangerSoft, this.p().dangerSoft,
          !this.clearing && !this.exporting && !this.importing && this.hasData() && this.state.loaded, false, (): void => { this.confirmClear(); })
          this.actionButton(L(this.lang, '清理所选日期', 'Clear selected dates'), this.p().danger, this.p().dangerSoft, this.p().dangerSoft,
            this.rangeKey !== 'all' && !this.clearing && !this.exporting && !this.importing && this.hasData() && this.state.loaded, false, (): void => { this.confirmClearSelectedRange(); })
      }.alignItems(VerticalAlign.Center)
    }
  }

  @Builder
  private sectionToolbar() {
    Column({ space: 12 }) {
      this.statusBar()
      if (this.compact) {
        Column({ space: 10 }) {
          Column({ space: 3 }) {
            Text(this.state.doc.lastSyncAt > 0
              ? L(this.lang, '最近同步  ', 'Last synced  ') + formatDateTime(this.state.doc.lastSyncAt)
              : L(this.lang, '最近同步  —', 'Last synced  —')).fontSize(this.fs(11)).fontColor(this.p().muted).maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
            Text(L(this.lang, '账本起点  ', 'Anchor  ') + formatDateTime(this.state.doc.anchorAt))
              .fontSize(this.fs(11)).fontColor(this.p().muted).maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
          }.alignItems(HorizontalAlign.Start).width('100%')
          this.toolbarActions(true)
        }.width('100%').alignItems(HorizontalAlign.Start)
      } else {
        Row({ space: 12 }) {
          Column({ space: 3 }) {
            Text(this.state.doc.lastSyncAt > 0
              ? L(this.lang, '最近同步  ', 'Last synced  ') + formatDateTime(this.state.doc.lastSyncAt)
              : L(this.lang, '最近同步  —', 'Last synced  —')).fontSize(this.fs(11)).fontColor(this.p().muted).maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
            Text(L(this.lang, '账本起点  ', 'Anchor  ') + formatDateTime(this.state.doc.anchorAt))
              .fontSize(this.fs(11)).fontColor(this.p().muted).maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
          }.alignItems(HorizontalAlign.Start).layoutWeight(1)
          this.toolbarActions(false)
        }.width('100%').alignItems(VerticalAlign.Center)
      }
    }.width('100%').padding(this.pad()).backgroundColor(this.p().surface).borderRadius(12).border({ width: 1, color: this.p().border })
  }

  @Builder
  private banner(message: string, color: string, bg: string) {
    Row({ space: 8 }) {
      Text('!').fontSize(this.fs(12)).fontWeight(FontWeight.Bold).fontColor(color).width(22).height(22)
        .textAlign(TextAlign.Center).borderRadius(11).backgroundColor(bg)
      Text(message).fontSize(this.fs(12)).fontColor(color).layoutWeight(1).lineHeight(this.fs(18))
    }.width('100%').padding({ left: 12, right: 12, top: 10, bottom: 10 }).backgroundColor(bg).borderRadius(10)
    .border({ width: 1, color: color }).alignItems(VerticalAlign.Top)
  }

  /** 指标模型随账本快照实时计算。不要把这些值传给按值参数的 @Builder，否则清理/导入后数值卡片不会刷新。 */
  private metricItems(): TrafficMetricItem[] {
    const t: TrafficRangeTotals = this.totals();
    const p: DesktopPalette = this.p();
    return [
      { key: 'download', label: L(this.lang, '累计下载', 'Total download'), value: formatBytes(t.download), detail: L(this.lang, '所选范围下行总量', 'Total download in range'), color: p.text },
      { key: 'upload', label: L(this.lang, '累计上传', 'Total upload'), value: formatBytes(t.upload), detail: L(this.lang, '所选范围上行总量', 'Total upload in range'), color: p.text },
      { key: 'total', label: L(this.lang, '合计流量', 'Total traffic'), value: formatBytes(t.download + t.upload), detail: L(this.lang, '上下行合计 · 仅 ClashH', 'Upload + download · ClashH only'), color: p.text }
    ];
  }

  private metricKey(item: TrafficMetricItem): string {
    return item.key + '|' + item.value + '|' + item.color + '|' + this.lang + '|' + this.dark.toString() + '|' + this.fontScale.toString();
  }

  @Builder
  private metricTile(item: TrafficMetricItem) {
    Column({ space: 5 }) {
      Text(item.label).fontSize(this.fs(12)).fontWeight(FontWeight.Medium).fontColor(this.p().secondary).maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
      Text(item.value).fontSize(this.fs(this.compact ? 21 : 24)).fontWeight(FontWeight.Bold).fontColor(item.color).maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
      Text(item.detail).fontSize(this.fs(11)).fontColor(this.p().muted).maxLines(2).textOverflow({ overflow: TextOverflow.Ellipsis })
    }.alignItems(HorizontalAlign.Start).padding({ left: this.compact ? 13 : 16, right: this.compact ? 13 : 16, top: 12, bottom: 12 })
    .layoutWeight(1).backgroundColor(this.p().surface).borderRadius(12).border({ width: 1, color: this.p().border })
  }

  @Builder
  private metricsGrid() {
    Row({ space: 12 }) {
      ForEach(this.metricItems(), (item: TrafficMetricItem): void => { this.metricTile(item); }, (item: TrafficMetricItem): string => this.metricKey(item))
    }.width('100%').alignItems(VerticalAlign.Top)
  }

  @Builder
  private chartToggle(label: string, hourly: boolean) {
    Button(label).fontSize(this.fs(11)).fontWeight(this.chartHourly === hourly ? FontWeight.Medium : FontWeight.Normal)
      .fontColor(this.chartHourly === hourly ? this.p().accentStrong : this.p().secondary)
      .backgroundColor(this.chartHourly === hourly ? this.p().accentSoft : this.p().surfaceAlt)
      .height(this.controlHeight(26)).borderRadius(7).padding({ left: 10, right: 10 })
      .onClick((): void => { this.chartHourly = hourly; })
  }

  @Builder
  private chartLegend() {
    Row({ space: 14 }) {
      Row({ space: 5 }) {
        Row().width(8).height(8).borderRadius(2).backgroundColor(this.p().chartDown)
        Text(L(this.lang, '下载', 'Download')).fontSize(this.fs(11)).fontColor(this.p().secondary)
      }
      Row({ space: 5 }) {
        Row().width(8).height(8).borderRadius(2).backgroundColor(this.p().chartUp)
        Text(L(this.lang, '上传', 'Upload')).fontSize(this.fs(11)).fontColor(this.p().secondary)
      }
    }
  }

  @Builder
  private chartBars(slots: TrafficChartSlot[], max: number) {
    Row({ space: 2 }) {
      ForEach(slots, (slot: TrafficChartSlot, index: number) => {
        Column() {
          if (slot.upload > 0) {
            Row().width('100%').height(this.barHeight(slot.upload, max)).backgroundColor(this.p().chartUp).borderRadius({ topLeft: 2, topRight: 2 })
          }
          if (slot.download > 0) {
            Row().width('100%').height(this.barHeight(slot.download, max)).backgroundColor(this.p().chartDown).borderRadius({ bottomLeft: 2, bottomRight: 2 })
          }
        }.layoutWeight(1).height(116).justifyContent(FlexAlign.End).alignItems(HorizontalAlign.Center)
      }, (slot: TrafficChartSlot, index: number): string => index.toString() + '-' + slot.start.toString())
    }.width('100%').height(116).alignItems(VerticalAlign.Bottom).border({ width: { bottom: 1 }, color: this.p().border }).padding({ bottom: 2 })
  }

  private axisLabel(slot: TrafficChartSlot | undefined): string {
    if (slot === undefined) return '';
    const startDay: number = trafficDayFloor(slot.start);
    const endDay: number = trafficDayFloor(Math.max(slot.start, slot.end - 1));
    const sameDay: boolean = startDay === endDay && !this.chartHourly;
    if (this.chartHourly) {
      const spansDays: boolean = trafficDayFloor(slot.end - 1) !== startDay;
      if (spansDays) return this.shortDate(slot.start);
      return formatTime(slot.start);
    }
    if (slot.end - slot.start > DAY_MS * 1.5) return this.shortDate(slot.start) + ' – ' + this.shortDate(slot.end - 1);
    return sameDay ? this.shortDate(slot.start) : this.shortDate(slot.start) + ' – ' + this.shortDate(slot.end - 1);
  }

  private shortDate(ms: number): string {
    const d: Date = new Date(ms);
    return (d.getMonth() + 1).toString().padStart(2, '0') + '-' + d.getDate().toString().padStart(2, '0');
  }

  private chartGranularityNote(slots: TrafficChartSlot[]): string {
    if (slots.length === 0) return '';
    const first: TrafficChartSlot = slots[0];
    if (this.chartHourly) {
      const hours: number = Math.max(1, Math.round((first.end - first.start) / 3600000));
      if (hours > 1) return L(this.lang, '每点合计 ' + hours.toString() + ' 小时', 'Each point totals ' + hours.toString() + ' hours');
      return L(this.lang, '每点 1 小时', '1 hour per point');
    }
    const daysCount: number = Math.max(1, Math.round((first.end - first.start) / DAY_MS));
    if (daysCount > 1) return L(this.lang, '每点合计 ' + daysCount.toString() + ' 天', 'Each point totals ' + daysCount.toString() + ' days');
    return L(this.lang, '每点 1 天', '1 day per point');
  }

  @Builder
  private chartCard() {
    Column({ space: 12 }) {
      Row({ space: 8 }) {
        Column({ space: 3 }) {
          Row({ space: 7 }) {
            Text(L(this.lang, '流量趋势', 'Traffic trend')).fontSize(this.fs(16)).fontWeight(FontWeight.Bold).fontColor(this.p().text)
            DesktopHelpTip({ message: L(this.lang, '折线各点为所选范围内按 ' + (this.chartHourly ? '小时' : '日') + '汇总的真实字节；无记录的小时不补造数据。', 'Each point shows real bytes aggregated ' + (this.chartHourly ? 'hourly' : 'daily') + ' in range; unrecorded hours are not fabricated.'), title: L(this.lang, '趋势统计方式', 'Trend aggregation'), lang: this.lang, dark: this.dark, fontScale: this.fontScale })
          }.alignItems(VerticalAlign.Center)
          Text(this.chartGranularityNote(this.slots())).fontSize(this.fs(11)).fontColor(this.p().muted).maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
        }.alignItems(HorizontalAlign.Start).layoutWeight(1)
        Row({ space: 3 }) {
          ForEach(RANGE_CHOICES, (choice: RangeChoice) => { this.rangeButton(choice) }, (choice: RangeChoice): string => choice.key)
        }.padding(3).borderRadius(9).backgroundColor(this.p().input)
      }.width('100%').alignItems(VerticalAlign.Center)
      if (this.rangeKey === 'custom') this.customRange()
      Row({ space: 12 }) {
        this.chartLegend()
        Blank()
        this.chartToggle(L(this.lang, '按小时', 'Hourly'), true)
        this.chartToggle(L(this.lang, '按日', 'Daily'), false)
        Text(L(this.lang, '下载 ↓ / 上传 ↑', 'Download ↓ / Upload ↑')).fontSize(this.fs(11)).fontColor(this.p().muted).maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
      }.width('100%')
      if (!this.hasChartData(this.slots())) {
        Column({ space: 8 }) {
          Text('— — —').fontSize(this.fs(18)).fontColor(this.p().borderStrong).letterSpacing(3)
          Text(L(this.lang, '所选范围内暂无已记录的 ClashH 流量', 'No recorded ClashH traffic in the selected range yet'))
            .fontSize(this.fs(12)).fontColor(this.p().muted).textAlign(TextAlign.Center).maxLines(2)
          if (this.state.sampling) {
            Text(L(this.lang, '连接产生流量后将按采样小时自动计入', 'Traffic will appear here automatically as connections are sampled'))
              .fontSize(this.fs(11)).fontColor(this.p().muted).textAlign(TextAlign.Center)
          }
        }.width('100%').height(128).justifyContent(FlexAlign.Center).backgroundColor(this.p().surface).borderRadius(10)
      } else {
        TrafficTrendChart({ slots: this.slots(), dark: this.dark })
        Row() {
          Text(this.axisLabel(this.slots()[0])).fontSize(this.fs(10)).fontColor(this.p().muted)
          Blank()
          Text(this.axisLabel(this.slots()[Math.floor(this.slots().length / 2)])).fontSize(this.fs(10)).fontColor(this.p().muted)
          Blank()
          Text(this.axisLabel(this.slots()[this.slots().length - 1])).fontSize(this.fs(10)).fontColor(this.p().muted)
        }.width('100%').padding({ left: 2, right: 2 })
      }
      if (this.hourlyRolledNotice()) {
        Text(L(this.lang, '小时明细仅保留最近 ' + TRAFFIC_HOUR_RETENTION_DAYS.toString() + ' 天，更早的已汇总为日数据；按小时图不包含这些旧数据，总量与按日图仍包含。', 'Hourly detail is kept for the latest ' + TRAFFIC_HOUR_RETENTION_DAYS.toString() + ' days; older data is rolled into daily totals. The hourly chart omits those older bytes, while totals and daily charts include them.'))
          .fontSize(this.fs(11)).fontColor(this.p().warning).width('100%').lineHeight(this.fs(16))
      }
    }.alignItems(HorizontalAlign.Start).padding(this.pad()).width('100%').backgroundColor(this.p().surface).borderRadius(14).border({ width: 1, color: this.p().border })
  }

  @Builder
  private distributionToggle(label: string, key: string) {
    Button(label).fontSize(this.fs(11)).fontWeight(this.dimension === key ? FontWeight.Medium : FontWeight.Normal)
      .fontColor(this.dimension === key ? this.p().accentStrong : this.p().secondary)
      .backgroundColor(this.dimension === key ? this.p().accentSoft : this.p().surfaceAlt)
      .height(this.controlHeight(26)).borderRadius(7).padding({ left: 9, right: 9 })
      .onClick((): void => { this.dimension = key; this.detailFilter = ''; this.selectedTrafficProfile = ''; })
  }

  @Builder
  private egressRow(row: TrafficEgressBucket, total: number) {
    Column({ space: 5 }) {
      Row({ space: 6 }) {
        Text(row.egress).fontSize(this.fs(13)).fontWeight(FontWeight.Medium).fontColor(this.p().text)
          .layoutWeight(2).maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
        Text('↓ ' + formatBytes(row.download)).fontSize(this.fs(12)).fontColor(this.p().chartDown).layoutWeight(1).maxLines(1)
        Text('↑ ' + formatBytes(row.upload)).fontSize(this.fs(12)).fontColor(this.p().chartUp).layoutWeight(1).maxLines(1)
      }.width('100%').alignItems(VerticalAlign.Center)
      Row() {
        Row().width(this.share(row.upload + row.download, total)).height(4).borderRadius(2).backgroundColor(this.p().accent)
      }.width('100%').height(4).borderRadius(2).backgroundColor(this.p().surfaceAlt)
    }.width('100%').alignItems(HorizontalAlign.Start)
  }

  @Builder
  private profileRow(row: TrafficProfileBucket, total: number) {
    Column({ space: 5 }) {
      Row({ space: 6 }) {
        Column({ space: 1 }) {
          Text(this.profileName(row.profileId)).fontSize(this.fs(13)).fontWeight(FontWeight.Medium).fontColor(this.p().text)
            .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
          if (this.profileName(row.profileId) !== row.profileId) {
            Text(row.profileId).fontSize(this.fs(10)).fontColor(this.p().muted).maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
          }
        }.alignItems(HorizontalAlign.Start).layoutWeight(2)
        Text('↓ ' + formatBytes(row.download)).fontSize(this.fs(12)).fontColor(this.p().chartDown).layoutWeight(1).maxLines(1)
        Text('↑ ' + formatBytes(row.upload)).fontSize(this.fs(12)).fontColor(this.p().chartUp).layoutWeight(1).maxLines(1)
      }.width('100%').alignItems(VerticalAlign.Center)
      Row() {
        Row().width(this.share(row.upload + row.download, total)).height(4).borderRadius(2).backgroundColor(this.p().accent)
      }.width('100%').height(4).borderRadius(2).backgroundColor(this.p().surfaceAlt)
    }.width('100%').alignItems(HorizontalAlign.Start)
  }

  @Builder
  private unknownRow(download: number, upload: number, total: number) {
    Column({ space: 5 }) {
      Row({ space: 6 }) {
        Text(L(this.lang, '未归因 / 未知', 'Unattributed / unknown')).fontSize(this.fs(13)).fontWeight(FontWeight.Medium)
          .fontColor(this.p().warning).layoutWeight(2).maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
        Text('↓ ' + formatBytes(download)).fontSize(this.fs(12)).fontColor(this.p().warning).layoutWeight(1).maxLines(1)
        Text('↑ ' + formatBytes(upload)).fontSize(this.fs(12)).fontColor(this.p().warning).layoutWeight(1).maxLines(1)
      }.width('100%').alignItems(VerticalAlign.Center)
      Row() {
        Row().width(this.share(download + upload, total)).height(4).borderRadius(2).backgroundColor(this.p().warning)
      }.width('100%').height(4).borderRadius(2).backgroundColor(this.p().surfaceAlt)
    }.width('100%').alignItems(HorizontalAlign.Start)
  }

  @Builder
  private breakLine() {
    Row().width('100%').height(1).backgroundColor(this.p().border).margin({ top: 2, bottom: 2 })
  }

  private profileNodes(): TrafficEgressBucket[] {
    const b = this.rangeBounds();
    return trafficNodesForProfile(this.state.doc, b.from, b.to, this.selectedTrafficProfile);
  }

  private selectedProfileBytes(): number {
    const row = this.totals().profiles.find((p: TrafficProfileBucket): boolean => p.profileId === this.selectedTrafficProfile);
    return row ? row.upload + row.download : 0;
  }

  @Builder
  private profileNodeDetail() {
    Column({ space: 8 }) {
      Row({ space: 8 }) {
        Text(this.profileName(this.selectedTrafficProfile)).fontSize(this.fs(13)).fontWeight(FontWeight.Bold)
          .layoutWeight(1).fontColor(this.p().text)
        Button(L(this.lang, '返回配置排行', 'Back to profiles')).fontSize(this.fs(11))
          .onClick(() => { this.selectedTrafficProfile = ''; })
      }.width('100%')
      if (this.profileNodes().length === 0) {
        Text(L(this.lang, '没有可确认的配置与节点关联历史。旧数据不会重新分摊。', 'No confirmed profile-node history. Older unlinked data is not redistributed.'))
          .fontSize(this.fs(12)).fontColor(this.p().muted)
      }
      ForEach(this.profileNodes(), (row: TrafficEgressBucket) => {
        this.egressRow(row, this.selectedProfileBytes())
      }, (row: TrafficEgressBucket): string => row.egress + ':' + row.upload.toString() + ':' + row.download.toString())
    }.width('100%').padding(10).backgroundColor(this.p().surfaceAlt).borderRadius(8).alignItems(HorizontalAlign.Start)
  }

  private detailIds(): string[] {
    if (this.dimension === 'profile') return this.totals().profiles.map((row: TrafficProfileBucket): string => row.profileId);
    if (this.dimension === 'egress') return this.totals().egress.map((row: TrafficEgressBucket): string => row.egress);
    return [];
  }

  private detailOptions(): SelectOption[] {
    const all = this.dimension === 'profile' ? L(this.lang, '全部配置', 'All profiles') :
      this.dimension === 'egress' ? L(this.lang, '全部节点', 'All nodes') : L(this.lang, '全部应用', 'All apps');
    const options: SelectOption[] = [{ value: all }];
    for (const id of this.detailIds()) options.push({ value: this.dimension === 'profile' ? this.profileName(id) : id });
    return options;
  }

  @Builder
  private breakdownCard() {
    Column({ space: 12 }) {
      Row() {
        Row({ space: 7 }) {
          Text(L(this.lang, '流量明细', 'Traffic details')).fontSize(this.fs(17)).fontWeight(FontWeight.Bold).fontColor(this.p().text)
          DesktopHelpTip({ message: this.dimension === 'egress' ? L(this.lang, '按 mihomo 实际叶子节点统计，同一连接只计一次；旧版策略组归因、无法确认的短连接及其它未知字节归入未归因，原历史记录保留于导出。', 'Counts each connection once by the actual mihomo leaf node. Legacy group attribution, unconfirmed short flows and other unknown bytes remain unattributed; original legacy records are preserved in exports.') : this.dimension === 'profile' ? L(this.lang, '按采样时桌面核心确认的稳定配置 ID 汇总；名称仅用于显示，删除配置后仍保留其 ID 历史。未确认配置的字节不计入任何配置。', 'Aggregated by the stable profile ID confirmed by the desktop core at sampling time. Names are display-only; an ID keeps its history after deletion. Bytes without a confirmed profile are never assigned to one.') : L(this.lang, '应用归因受平台权限限制，不按域名猜测。', 'App attribution is limited by platform permissions; identities are never guessed from domains.'), title: L(this.lang, '流量归因方式', 'Traffic attribution'), lang: this.lang, dark: this.dark, fontScale: this.fontScale })
        }.alignItems(VerticalAlign.Center)
        Blank()
        Row({ space: 3 }) {
          this.distributionToggle(L(this.lang, '按配置', 'By profile'), 'profile')
          this.distributionToggle(L(this.lang, '按节点', 'By node'), 'egress')
          this.distributionToggle(L(this.lang, '按应用', 'By app'), 'app')
        }.padding(3).backgroundColor(this.p().input).borderRadius(9)
      }.width('100%').alignItems(VerticalAlign.Center)
      Row({ space: 10 }) {
        Select(this.detailOptions()).selected(Math.max(0, this.detailIds().indexOf(this.detailFilter) + 1))
          .value(this.detailFilter.length > 0 && this.detailIds().includes(this.detailFilter) ?
            (this.dimension === 'profile' ? this.profileName(this.detailFilter) : this.detailFilter) : this.detailOptions()[0].value)
          .font({ size: this.fs(13) }).height(32).backgroundColor(this.p().input).fontColor(this.p().text)
          .enabled(this.dimension !== 'app' && this.detailIds().length > 0)
          .onSelect((index: number): void => { this.detailFilter = index > 0 ? this.detailIds()[index - 1] || '' : ''; this.selectedTrafficProfile = ''; })
        Text(L(this.lang, '时间范围与上方趋势一致', 'Same date range as the trend above')).fontSize(this.fs(11)).fontColor(this.p().muted)
      }.width('100%').alignItems(VerticalAlign.Center)
      Row({ space: 10 }) {
        Text(this.dimension === 'profile' ? L(this.lang, '配置', 'Profile') : this.dimension === 'egress' ? L(this.lang, '节点', 'Node') : L(this.lang, '应用', 'App')).fontSize(this.fs(12)).fontColor(this.p().secondary).layoutWeight(2)
        Text(L(this.lang, '下载', 'Download')).fontSize(this.fs(12)).fontColor(this.p().secondary).layoutWeight(1)
        Text(L(this.lang, '上传', 'Upload')).fontSize(this.fs(12)).fontColor(this.p().secondary).layoutWeight(1)
      }.width('100%').padding(10).backgroundColor(this.p().input)
      if (this.dimension === 'egress') {
        if (this.totals().egress.length === 0) {
          Column({ space: 6 }) {
            Text(L(this.lang, '暂无可确认的实际出口明细', 'No confirmed actual-egress detail yet')).fontSize(this.fs(12)).fontColor(this.p().secondary).width('100%')
            Text(L(this.lang, '只有内核连接记录确认的实际出口字节才会列在这里；总量不会凭空分配给节点。', 'Only bytes confirmed by kernel connection records are listed here; totals are never divided among nodes without evidence.'))
              .fontSize(this.fs(11)).fontColor(this.p().muted).width('100%').lineHeight(this.fs(16))
          }.width('100%').padding({ top: 6, bottom: 4 }).alignItems(HorizontalAlign.Start)
        } else {
          Column({ space: 11 }) {
            ForEach(this.totals().egress.filter((row: TrafficEgressBucket): boolean => this.detailFilter.length === 0 || !this.detailIds().includes(this.detailFilter) || row.egress === this.detailFilter), (row: TrafficEgressBucket) => {
              this.egressRow(row, this.totals().upload + this.totals().download)
            }, (row: TrafficEgressBucket): string => row.egress)
          }.width('100%').alignItems(HorizontalAlign.Start)
        }
        if ((this.detailFilter.length === 0 || !this.detailIds().includes(this.detailFilter)) && this.totals().download + this.totals().upload > this.totals().egressDownload + this.totals().egressUpload) {
          if (this.totals().egress.length > 0) this.breakLine()
          this.unknownRow(
            Math.max(0, this.totals().download - this.totals().egressDownload),
            Math.max(0, this.totals().upload - this.totals().egressUpload),
            this.totals().download + this.totals().upload)
        }
      } else if (this.dimension === 'profile') {
        if (this.totals().profiles.length === 0) {
          Text(L(this.lang, '所选范围内暂无已归因到配置的记录', 'No usage attributed to a profile in this range')).fontSize(this.fs(12)).fontColor(this.p().secondary)
            .width('100%').padding({ top: 6, bottom: 4 })
        } else {
          Column({ space: 11 }) {
            ForEach(this.totals().profiles.filter((row: TrafficProfileBucket): boolean => this.detailFilter.length === 0 || !this.detailIds().includes(this.detailFilter) || row.profileId === this.detailFilter), (row: TrafficProfileBucket) => {
              Column({ space: 4 }) {
                this.profileRow(row, this.totals().upload + this.totals().download)
                Button(L(this.lang, '查看此配置节点', 'View nodes for profile')).fontSize(this.fs(11))
                  .onClick(() => { this.selectedTrafficProfile = row.profileId; })
              }.width('100%')
            }, (row: TrafficProfileBucket): string => row.profileId + ':' + row.upload.toString() + ':' + row.download.toString())
          }.width('100%').alignItems(HorizontalAlign.Start)
        }
        if ((this.detailFilter.length === 0 || !this.detailIds().includes(this.detailFilter)) && this.totals().upload + this.totals().download > this.totals().profileUpload + this.totals().profileDownload) {
          if (this.totals().profiles.length > 0) this.breakLine()
          this.unknownRow(
            Math.max(0, this.totals().download - this.totals().profileDownload),
            Math.max(0, this.totals().upload - this.totals().profileUpload),
            this.totals().download + this.totals().upload)
        }
        if (this.selectedTrafficProfile.length > 0) { this.profileNodeDetail(); }
      }
      if (this.dimension === 'app') {
        Text(L(this.lang, '当前普通应用权限无法可靠将连接归属映射为应用名称，暂不提供按应用统计；不会按域名猜测应用。', 'Current ordinary-app permissions do not provide a reliable connection-to-app-name mapping. Per-app statistics are unavailable; app identities are never guessed from domains.'))
          .fontSize(this.fs(12)).fontColor(this.p().secondary)
        this.unknownRow(this.totals().download, this.totals().upload, this.totals().download + this.totals().upload)
      }
      Row().width('100%').height(1).backgroundColor(this.p().border)
      Row({ space: 8 }) {
        Text(L(this.lang, '应用归因', 'App attribution')).fontSize(this.fs(11)).fontWeight(FontWeight.Medium).fontColor(this.p().secondary)
        Text(L(this.lang, '受平台限制 / 未归因，不猜测', 'Platform limited / unattributed, never guessed')).fontSize(this.fs(11)).fontColor(this.p().muted)
          .layoutWeight(1).maxLines(2).textOverflow({ overflow: TextOverflow.Ellipsis })
      }.width('100%').alignItems(VerticalAlign.Top)
    }.alignItems(HorizontalAlign.Start).padding(this.pad()).width('100%').backgroundColor(this.p().surface).borderRadius(14).border({ width: 1, color: this.p().border })
  }

  @Builder
  private header() {
    Row({ space: 12 }) {
      Column({ space: 4 }) {
        Row({ space: 7 }) {
          Text(L(this.lang, '流量', 'Traffic')).fontSize(this.fs(25)).fontWeight(FontWeight.Bold).fontColor(this.p().text)
          DesktopHelpTip({ message: L(this.lang, '仅统计本机 ClashH 内核实际接管的流量（本地代理仅含使用该回环端口的连接，虚拟网卡仅含经其接管的流量），不是全设备流量；不包含绕过 ClashH 的直连。从首次成功采样起按差分计量，首次基线之前的字节不计；后续字节按采样时刻归入本地小时桶，周期约 1 秒，应用退出或采样暂停期间不能保证逐小时完整。本地账本与运营商/订阅计费无关。', 'Only traffic actually handled by the local ClashH core is counted (loopback proxy: connections using that port; virtual adapter: traffic routed through it). This is not whole-device usage and excludes traffic bypassing ClashH. Counting begins with the first successful sample baseline; earlier bytes are not counted. Later bytes are bucketed by local hour at about once per second; exact hourly coverage is not guaranteed while the app is closed or sampling is paused. This local ledger is unrelated to carrier or subscription billing.'), title: L(this.lang, '流量统计口径', 'Traffic scope'), lang: this.lang, dark: this.dark, fontScale: this.fontScale })
        }.alignItems(VerticalAlign.Center)
        Text(L(this.lang, '本机 ClashH 接管流量的历史账本与归因边界', 'Persistent ledger for traffic handled by ClashH on this device')).fontSize(this.fs(13)).fontColor(this.p().secondary).maxLines(2)
      }.alignItems(HorizontalAlign.Start).layoutWeight(1)
      Button(this.refreshing ? L(this.lang, '刷新中…', 'Refreshing…') : L(this.lang, '刷新', 'Refresh'))
        .fontSize(this.fs(12)).fontWeight(FontWeight.Medium).fontColor(this.p().secondary).backgroundColor(this.p().surface)
        .border({ width: 1, color: this.p().border }).height(this.controlHeight(32)).borderRadius(9).padding({ left: 14, right: 14 })
        .enabled(!this.refreshing && !this.exporting && !this.importing && !this.clearing && this.state.loaded).opacity(!this.refreshing && !this.exporting && !this.importing && !this.clearing && this.state.loaded ? 1 : 0.6)
        .onClick((): void => { void this.refreshNow(); })
    }.width('100%').alignItems(VerticalAlign.Center)
  }

  @Builder
  private loadingState() {
    Column({ space: 12 }) {
      LoadingProgress().width(28).height(28).color(this.p().accent)
      Text(L(this.lang, '正在读取本地流量账本数据库…', 'Loading the local traffic ledger database…')).fontSize(this.fs(13)).fontColor(this.p().secondary)
    }.width('100%').height(240).justifyContent(FlexAlign.Center)
  }

  @Builder
  private loadErrorState() {
    Column({ space: 12 }) {
      Text(L(this.lang, '无法读取本地流量账本数据库', 'Unable to read the local traffic ledger database')).fontSize(this.fs(17)).fontWeight(FontWeight.Bold).fontColor(this.p().danger)
      Text(this.friendlyStorageError()).fontSize(this.fs(12)).fontColor(this.p().secondary).lineHeight(this.fs(18)).textAlign(TextAlign.Center)
      Text(L(this.lang, '已停止写入，不会新建空白账本覆盖现有记录。请检查应用存储空间后重试；若仍失败，请保留当前数据并记录上方错误代码。', 'Writes have stopped; an empty ledger will not be created over existing records. Check available storage and retry; if it still fails, keep the current data and note the error code above.'))
        .fontSize(this.fs(11)).fontColor(this.p().muted).lineHeight(this.fs(16)).textAlign(TextAlign.Center)
      Button(L(this.lang, '重试读取', 'Retry')).fontSize(this.fs(13)).fontWeight(FontWeight.Medium).fontColor(this.p().accentStrong)
        .backgroundColor(this.p().accentSoft).height(this.controlHeight(32)).borderRadius(8).padding({ left: 18, right: 18 })
        .enabled(!this.state.loading).onClick((): void => { desktopTrafficLedger.retryLoad(); })
    }.width('100%').padding(24).backgroundColor(this.p().surface).borderRadius(12).border({ width: 1, color: this.p().border }).alignItems(HorizontalAlign.Center)
  }

  @Builder
  private content() {
    Column({ space: 14 }) {
      if (this.state.storageError.length > 0) {
        this.banner(L(this.lang, '本地账本写入失败：', 'Failed to save the local ledger: ') + this.friendlyStorageError() +
          L(this.lang, ' 最近的已确认记录仍保留，后续采样周期会自动重试或可在刷新、导出时重新提交。', ' Recently confirmed records are retained; later sampling cycles retry automatically, or you can resubmit with Refresh or Export.'), this.p().danger, this.p().dangerSoft)
      }
      if (this.state.storageNotice.length > 0) {
        this.banner(this.legacyNoticeText(), this.p().warning, this.p().warningSoft)
      }
      if (this.actionError.length > 0) this.banner(this.actionError, this.p().danger, this.p().dangerSoft)
      if (this.actionMessage.length > 0) {
        Row({ space: 8 }) {
          Text('✓').fontSize(this.fs(12)).fontWeight(FontWeight.Bold).fontColor(this.p().success)
          Text(this.actionMessage).fontSize(this.fs(12)).fontColor(this.p().success).layoutWeight(1).lineHeight(this.fs(18))
        }.width('100%').padding({ left: 12, right: 12, top: 10, bottom: 10 }).backgroundColor(this.p().successSoft).borderRadius(10).alignItems(VerticalAlign.Top)
      }
      this.metricsGrid()
      this.chartCard()
      this.breakdownCard()
      this.sectionToolbar()
    }.width('100%')
  }

  build() {
    Scroll() {
      Column({ space: 14 }) {
        this.header()
        if (this.state.loading || !this.state.loaded && this.state.storageError.length === 0) {
          this.loadingState()
        } else if (!this.state.loaded && this.state.storageError.length > 0) {
          this.loadErrorState()
        } else {
          this.content()
        }
      }.width('100%').padding({ left: this.padH(), right: this.padH(), top: 20, bottom: 28 }).constraintSize({ maxWidth: 1680 })
    }.width('100%').height('100%').align(Alignment.Top).scrollBar(BarState.Auto).edgeEffect(EdgeEffect.Spring).backgroundColor(this.p().bg)
  }
}

@Component
struct TrafficTrendChart {
  @Prop @Watch('draw') slots: TrafficChartSlot[] = [];
  @Prop @Watch('draw') dark: boolean = false;
  private settings: RenderingContextSettings = new RenderingContextSettings(true);
  private ctx: CanvasRenderingContext2D = new CanvasRenderingContext2D(this.settings);
  private ready: boolean = false;

  private draw(): void {
    if (!this.ready || this.ctx.width <= 0 || this.ctx.height <= 0) return;
    const w = this.ctx.width;
    const h = this.ctx.height;
    const p = palette(this.dark);
    this.ctx.clearRect(0, 0, w, h);
    this.ctx.strokeStyle = p.border;
    this.ctx.lineWidth = 1;
    for (let i = 0; i <= 4; i++) {
      const y = 8 + (h - 16) * i / 4;
      this.ctx.beginPath(); this.ctx.moveTo(0, y); this.ctx.lineTo(w, y); this.ctx.stroke();
    }
    let max = 1;
    for (const slot of this.slots) max = Math.max(max, slot.download, slot.upload);
    for (let series = 0; series < 2; series++) {
      this.ctx.strokeStyle = series === 0 ? p.chartDown : p.chartUp;
      this.ctx.lineWidth = 2;
      this.ctx.beginPath();
      for (let i = 0; i < this.slots.length; i++) {
        const x = 3 + (w - 6) * i / Math.max(1, this.slots.length - 1);
        const y = h - 8 - (h - 16) * (series === 0 ? this.slots[i].download : this.slots[i].upload) / max;
        if (i === 0) this.ctx.moveTo(x, y); else this.ctx.lineTo(x, y);
        if (this.slots.length === 1) { this.ctx.arc(x, y, 2, 0, 2 * Math.PI); }
      }
      this.ctx.stroke();
    }
  }

  build() {
    Canvas(this.ctx).width('100%').height(135)
      .onReady((): void => { this.ready = true; this.draw(); })
      .onAreaChange((): void => { this.draw(); })
  }
}
