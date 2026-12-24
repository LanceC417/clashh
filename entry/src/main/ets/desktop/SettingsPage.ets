import { DesktopHelpTip } from './DesktopHelpTip';
import { bundleManager, common } from '@kit.AbilityKit';
import { PrivacyPolicyView } from '../components/PrivacyPolicyView';
import { showClashToast } from '../common/ClashPopup';
import { deviceInfo } from '@kit.BasicServicesKit';
import { uiMaterial } from '@kit.ArkUI';
import { picker } from '@kit.CoreFileKit';
import { Profile, ProfileType } from 'proxy_core';
import { BackupDocument, BackupService } from '../service/BackupService';
import { ProfileRepository, ProfileStoreData } from '../service/ProfileRepository';
import { RuntimeCoreSettings } from '../service/RuntimeSettings';
import {
  DesktopPalette,
  DesktopPrefsData,
  DEFAULT_DESKTOP_PREFS,
  normalizePrefs,
  FONT_CHOICES,
  L,
  displayError,
  errorText,
  safeErrorDisplay,
  formatBytes,
  formatDateTime,
  modeLabel,
  palette,
  resetDesktopPrefs
} from './DesktopKit';
import { desktopCore, DesktopCoreSnapshot, readDesktopNetworkSettings } from './DesktopCoreService';
import { desktopTrafficLedger } from './DesktopTrafficLedger';
import { DesktopPlatformControls } from './DesktopPlatformControls';
import {
  CacheClearResult,
  DirectoryUsage,
  clearDirectoryContents,
  measureDirectory,
  parseMixedPort,
  parseDesktopMtu
} from './DesktopSettingsService';

interface ChoiceOption {
  value: string;
  zh: string;
  en: string;
}

interface SettingsSection {
  key: string;
  index: string;
  zh: string;
  en: string;
}

const SETTINGS_SECTIONS: SettingsSection[] = [
  { key: 'appearance', index: '01', zh: '外观与语言', en: 'Appearance & language' },
  { key: 'platform', index: '02', zh: '电脑端增强', en: 'Desktop enhancements' },
  { key: 'network', index: '03', zh: '网络与内核', en: 'Network & core' },
  { key: 'backup', index: '04', zh: '备份与还原', en: 'Backup & restore' },
  { key: 'data', index: '05', zh: '数据管理', en: 'Data & storage' }
];

const THEME_OPTIONS: ChoiceOption[] = [
  { value: 'auto', zh: '跟随系统', en: 'System' },
  { value: 'light', zh: '浅色', en: 'Light' },
  { value: 'dark', zh: '深色', en: 'Dark' }
];

const LANGUAGE_OPTIONS: ChoiceOption[] = [
  { value: 'auto', zh: '跟随系统', en: 'System' },
  { value: 'zh', zh: '简体中文', en: '简体中文' },
  { value: 'en', zh: 'English', en: 'English' }
];

const MODE_OPTIONS: ChoiceOption[] = [
  { value: '', zh: '沿用配置', en: 'Profile default' },
  { value: 'rule', zh: '规则 · rule', en: 'Rule · rule' },
  { value: 'global', zh: '全局 · global', en: 'Global · global' },
  { value: 'direct', zh: '直连 · direct', en: 'Direct · direct' }
];

const RESTORE_MODE_OPTIONS: ChoiceOption[] = [
  { value: 'merge', zh: '合并恢复', en: 'Merge' },
  { value: 'replace', zh: '替换恢复', en: 'Replace' }
];

@Component
export struct SettingsPage {
  @Prop lang: string = 'zh';
  @Prop dark: boolean = false;
  @Prop fontScale: number = 1.0;
  @Prop compact: boolean = false;
  @Prop active: boolean = true;
  // 不从父组件经 @Prop 传递原生 Context（对象会被观测包装，filesDir 等原生 getter 不可靠）；各页自行取宿主 UIAbility 上下文。
  private context: common.UIAbilityContext = this.getUIContext().getHostContext() as common.UIAbilityContext;
  @Prop theme: string = 'auto';
  @Prop language: string = 'auto';
  @Prop petEnabled: boolean = true;
  onPetChange: (v: boolean) => void = (v: boolean): void => {};
  onThemeChange: (v: string) => void = (v: string): void => {};
  onLanguageChange: (v: string) => void = (v: string): void => {};
  onFontChange: (v: number) => void = (v: number): void => {};
  /** 由 Shell 统一串行持久化并替换全量偏好；未传入时保留本页独立重置的兼容路径。 */
  onResetPrefs: (() => Promise<void>) | undefined = undefined;

  @State private section: string = '';
  @StorageLink('ClashH.autoCheckExitIp') private autoCheckExitIp: boolean = false;
  @State private appVersion: string = '';
  // 系统材质是原生实例，不能做响应式代理。算力等级由系统自适应。
  private nativeSheetMaterial: SystemUiMaterial | undefined = undefined;
  @State private ledgerBusy: boolean = false;
  @State private ledgerMessage: string = '';
  @State private ledgerError: boolean = false;
  @State private snap: DesktopCoreSnapshot = desktopCore.state();

  // 初始为 false，aboutToAppear 才能发起首次加载；加载期间再由 loadNetwork 置 true。
  @State private netLoading: boolean = false;
  @State private netSaving: boolean = false;
  @State private netLoadError: string = '';
  @State private netError: string = '';
  @State private netSuccess: string = '';
  @State private mode: string = '';
  @State private portText: string = '';
  @State private mtuText: string = '1400';
  @State private savedMtu: number = 1400;
  @State private dnsText: string = '';
  @State private domesticDirect: boolean = true;

  @State private backupBusy: boolean = false;
  @State private backupPassword: string = '';
  @State private backupConfirm: string = '';
  @State private restorePassword: string = '';
  // 密文不参与渲染，不能用 @State 包装：ArkUI 的响应式代理会破坏 Uint8Array 的原生内部槽，
  // 使系统加密桥接在 parseBackupHeader/slice 时拒绝该值。界面只观察 hasSelectedBackup。
  private encryptedBackup: Uint8Array | null = null;
  @State private hasSelectedBackup: boolean = false;
  @State private preview: BackupDocument | null = null;
  @State private restoreMode: string = 'merge';
  @State private exportError: string = '';
  @State private exportNotice: string = '';
  @State private exportNoticeTone: string = 'success';
  @State private restoreError: string = '';
  @State private restoreNotice: string = '';
  @State private restoreNoticeTone: string = 'info';

  // 同上：初始不处于加载态，避免首次 refreshData 被自身门禁挡回。
  @State private dataLoading: boolean = false;
  @State private dataError: string = '';
  @State private filesUsage: DirectoryUsage | null = null;
  @State private cacheUsage: DirectoryUsage | null = null;
  @State private profilesLoaded: boolean = false;
  @State private profilesError: string = '';
  @State private profiles: Profile[] = [];
  @State private currentProfile: string = '';
  @State private showProfileList: boolean = false;
  @State private deletingUid: string = '';
  @State private cacheBusy: boolean = false;
  @State private cacheError: string = '';
  @State private cacheNotice: string = '';
  @State private prefsBusy: boolean = false;
  @State private prefsError: string = '';
  @State private prefsNotice: string = '';

  private coreListener: (state: DesktopCoreSnapshot) => void = (state: DesktopCoreSnapshot): void => {
    this.snap = state;
  };

  aboutToAppear(): void {
    this.context = this.getUIContext().getHostContext() as common.UIAbilityContext;
    this.nativeSheetMaterial = this.makeSheetMaterial();
    try {
      const bundle = bundleManager.getBundleInfoForSelfSync(bundleManager.BundleFlag.GET_BUNDLE_INFO_DEFAULT);
      this.appVersion = 'v' + bundle.versionName + ' (' + String(bundle.versionCode) + ')';
    } catch (_) {}
    desktopCore.subscribe(this.coreListener);
    this.snap = desktopCore.state();
    void this.loadNetwork();
    void this.refreshData();
  }

  aboutToDisappear(): void {
    desktopCore.unsubscribe(this.coreListener);
    this.resetBackupState();
  }

  private p(): DesktopPalette {
    return palette(this.dark);
  }

  private fs(base: number): number {
    return Math.round(base * this.fontScale);
  }

  private toneForeground(tone: string): string {
    const pal = this.p();
    if (tone === 'success') return pal.success;
    if (tone === 'danger') return pal.danger;
    if (tone === 'warning') return pal.warning;
    return pal.accent;
  }

  private toneBackground(tone: string): string {
    const pal = this.p();
    if (tone === 'success') return pal.successSoft;
    if (tone === 'danger') return pal.dangerSoft;
    if (tone === 'warning') return pal.warningSoft;
    return pal.accentSoft;
  }

  private failureDetail(error: Object | null | undefined): string {
    const raw = displayError(error, this.lang);
    return raw.length > 0 ? raw : L(this.lang, '未知错误', 'Unknown error');
  }

  private isLocalConnected(): boolean {
    return this.snap.phase === 'connected' && this.snap.kind === 'local';
  }

  private isTunConnected(): boolean {
    return this.snap.phase === 'connected' && this.snap.kind === 'tun';
  }

  private coreBusy(): boolean {
    return this.snap.phase === 'connecting' || this.snap.phase === 'disconnecting' || this.snap.phase === 'checking';
  }

  private coreStatusText(): string {
    const phase = this.snap.phase;
    if (phase === 'connected') {
      return this.snap.kind === 'tun'
        ? L(this.lang, 'TUN 已连接', 'TUN connected')
        : L(this.lang, '本地代理已连接', 'Local proxy connected');
    }
    if (phase === 'connecting') return L(this.lang, '正在连接', 'Connecting');
    if (phase === 'disconnecting') return L(this.lang, '正在断开', 'Disconnecting');
    if (phase === 'checking') return L(this.lang, '正在检查', 'Checking');
    if (phase === 'error') return L(this.lang, '内核错误', 'Core error');
    return L(this.lang, '未连接', 'Disconnected');
  }

  private coreStatusTone(): string {
    if (this.snap.phase === 'connected') return 'success';
    if (this.snap.phase === 'error') return 'danger';
    if (this.coreBusy()) return 'warning';
    return 'info';
  }

  private switchSection(key: string): void {
    if (this.backupBusy || this.netSaving || this.cacheBusy || this.prefsBusy || this.deletingUid.length > 0) return;
    if (this.section === key) { this.closeSection(); return; }
    if (this.section === 'backup') this.resetBackupState();
    this.section = key;
    if (key === 'network') void this.loadNetwork();
  }

  private closeSection(): void {
    if (this.backupBusy || this.netSaving || this.cacheBusy || this.prefsBusy || this.deletingUid.length > 0) return;
    if (this.section === 'backup') this.resetBackupState();
    if (this.section === 'network') void this.loadNetwork();
    this.section = '';
  }

  // 外观与语言：只发出选择，由 Shell 负责实际应用与持久化。
  private themeLabel(value: string): string {
    for (let i = 0; i < THEME_OPTIONS.length; i++) {
      if (THEME_OPTIONS[i].value === value) return L(this.lang, THEME_OPTIONS[i].zh, THEME_OPTIONS[i].en);
    }
    return value;
  }

  private languageLabel(value: string): string {
    for (let i = 0; i < LANGUAGE_OPTIONS.length; i++) {
      if (LANGUAGE_OPTIONS[i].value === value) return L(this.lang, LANGUAGE_OPTIONS[i].zh, LANGUAGE_OPTIONS[i].en);
    }
    return value;
  }

  private fontOptionLabel(value: number): string {
    const pct = Math.round(value * 100).toString() + '%';
    if (value < 1) return L(this.lang, '紧凑 ', 'Compact ') + pct;
    if (value === 1) return L(this.lang, '标准 ', 'Standard ') + pct;
    if (Math.abs(value - 1.1) < 0.0001) return L(this.lang, '舒适 ', 'Comfort ') + pct;
    return L(this.lang, '大号 ', 'Large ') + pct;
  }

  private canResetFont(): boolean {
    return Math.abs(this.fontScale - 1.0) > 0.0001;
  }

  // 网络与内核：读写 RuntimeSettings，通过桌面核心应用，失败不伪装成功。
  private clearNetMessages(): void {
    this.netError = '';
    this.netSuccess = '';
  }

  // 导出快照与替换恢复都会接触设置存储；网络设置落盘或 TUN 重载期间不得并发写入。
  private canStartBackup(): boolean {
    return !this.backupBusy && !this.netSaving && !this.netLoading && !this.dataLoading && this.deletingUid.length === 0;
  }

  private async loadNetwork(): Promise<void> {
    if (this.netLoading || this.netSaving) return;
    this.netLoading = true;
    this.netLoadError = '';
    this.clearNetMessages();
    try {
      const settings: RuntimeCoreSettings = await readDesktopNetworkSettings(this.context);
      this.mode = settings.mode === 'rule' || settings.mode === 'global' || settings.mode === 'direct' ? settings.mode : '';
      this.portText = settings.mixedPort.toString();
      this.savedMtu = settings.mtu ?? 1400;
      this.mtuText = String(this.savedMtu);
      this.dnsText = settings.dns;
      this.domesticDirect = settings.domesticDirect;
    } catch (error) {
      this.netLoadError = this.failureDetail(error);
    } finally {
      this.netLoading = false;
    }
  }

  private setMode(value: string): void {
    if (this.netSaving) return;
    this.mode = value;
    this.clearNetMessages();
  }

  private canApplyNetwork(): boolean {
    return !this.netSaving && !this.netLoading && !this.backupBusy && this.netLoadError.length === 0 && !this.isLocalConnected() && !this.coreBusy();
  }

  private networkBannerText(): string {
    if (this.isTunConnected()) {
      return L(this.lang,
        'TUN 已连接：应用时先保存到本机，再请求运行中的内核重载；重载失败会尝试恢复旧设置，不会显示为已生效。',
        'TUN is connected: Apply saves locally, then asks the running core to reload. A failed reload attempts to restore previous settings and is not shown as applied.');
    }
    if (this.isLocalConnected()) {
      return L(this.lang,
        '本地代理已连接：应用设置前请先在概览页断开本地代理。当前修改尚未写入内核。',
        'Local proxy is connected: disconnect it on Overview before applying network settings. Nothing has been written to the core.');
    }
    if (this.coreBusy()) {
      return L(this.lang, '内核正在切换连接状态，请等待操作完成后再应用。', 'The core is changing state. Wait until it finishes before applying.');
    }
    if (this.snap.phase === 'error') {
      const detail = this.snap.error.length > 0 ? safeErrorDisplay(this.snap.error, this.lang) : L(this.lang, '未知内核错误', 'unknown core error');
      return L(this.lang, '内核当前处于错误状态：', 'The core is in an error state: ') + detail;
    }
    return L(this.lang,
      '当前未连接：应用只会保存为下次连接的默认设置，不会启动 VPN 或本地代理。',
      'Not connected: Apply only saves the defaults for the next connection. It does not start the VPN or local proxy.');
  }

  private networkBannerTone(): string {
    if (this.snap.phase === 'error') return 'danger';
    if (this.isLocalConnected() || this.coreBusy()) return 'warning';
    return 'info';
  }

  private networkFailure(error: Object | null | undefined, reloadAttempted: boolean): string {
    const key = error ? ((error as Error).message || String(error)) : '';
    if (key === 'PORT_RANGE') {
      return L(this.lang, '端口无效：mixed-port 必须是 1024–65535 的整数。', 'Invalid port: mixed-port must be an integer from 1024 to 65535.');
    }
    if (key === 'MTU_RANGE' || key === 'DESKTOP_MTU_RANGE') return L(this.lang, 'MTU 必须为 1280–1500 的整数。', 'MTU must be an integer between 1280 and 1500.');
    if (key === 'DESKTOP_MTU_RECONNECT_REQUIRED') return L(this.lang, '修改 MTU 前请先断开 TUN，保存后重新连接。', 'Disconnect TUN before changing MTU, then save and reconnect.');
    if (key === 'MODE_INVALID') {
      return L(this.lang, '代理模式无效，请重新选择。', 'Invalid proxy mode. Select rule, global, direct or profile default.');
    }
    if (key === 'DESKTOP_DISCONNECT_FIRST') {
      return L(this.lang, '本地代理已连接，请先断开本地代理，再应用网络设置。', 'Disconnect the local proxy before applying network settings.');
    }
    if (key === 'DESKTOP_BUSY') {
      return L(this.lang, '桌面核心正忙，请等待当前连接操作结束后重试。', 'The desktop core is busy. Wait for the current connection operation and try again.');
    }
    if (key === 'DESKTOP_NOT_ATTACHED') {
      return L(this.lang, '桌面核心尚未绑定运行上下文，无法应用设置。', 'The desktop core has no attached runtime context and cannot apply settings.');
    }
    if (reloadAttempted && desktopCore.state().phase === 'error') {
      return L(this.lang, '运行设置应用或回滚未确认：', 'Applying or restoring runtime settings was not confirmed: ') + this.failureDetail(error);
    }
    return L(this.lang, '无法保存或应用网络设置：', 'Could not save or apply network settings: ') + this.failureDetail(error);
  }

  private async applyNetwork(): Promise<void> {
    if (this.netSaving || this.netLoading) return;
    this.clearNetMessages();
    let port = 0;
    let mtu = 1400;
    try {
      port = parseMixedPort(this.portText);
      mtu = parseDesktopMtu(this.mtuText);
      if (this.isTunConnected() && mtu !== this.savedMtu) throw new Error('DESKTOP_MTU_RECONNECT_REQUIRED');
      if (this.mode !== '' && this.mode !== 'rule' && this.mode !== 'global' && this.mode !== 'direct') {
        throw new Error('MODE_INVALID');
      }
    } catch (error) {
      this.netError = this.networkFailure(error, false);
      return;
    }
    const settings: RuntimeCoreSettings = {
      mode: this.mode,
      mixedPort: port,
      mtu: mtu,
      dns: this.dnsText.trim(),
      domesticDirect: this.domesticDirect
    };
    this.netSaving = true;
    let reloadAttempted = false;
    try {
      const live = desktopCore.state();
      reloadAttempted = live.phase === 'connected' && live.kind === 'tun';
      await desktopCore.applyDesktopSettings(settings, reloadAttempted);
      this.savedMtu = mtu;
      this.netError = '';
      this.netSuccess = reloadAttempted
        ? L(this.lang, '网络设置已保存，并已请求运行中的 TUN 内核重载。', 'Network settings were saved and a reload of the running TUN core was requested.')
        : L(this.lang, '网络设置已保存到本机；当前没有运行中的内核被重载。', 'Network settings were saved locally. No running core was reloaded.');
    } catch (error) {
      this.netSuccess = '';
      this.netError = this.networkFailure(error, reloadAttempted);
    } finally {
      this.netSaving = false;
    }
  }

  // 备份与还原：密码和密文仅驻留内存，离开备份分区或页面即清除。
  private backupFailure(error: Object | null | undefined): string {
    const key = errorText(error);
    let message = '';
    if (key === 'backup_password_rule') {
      message = L(this.lang, '备份密码须为 10–128 个字符，且去除首尾空白后仍至少 10 个字符。', 'Use 10–128 characters; after trimming leading and trailing whitespace, at least 10 characters must remain.');
    } else if (key === 'backup_auth_failed') {
      message = L(this.lang, '密码不正确，或加密备份已损坏、被截断或修改。本次输入的密码已清除，可重新输入原密码重试；若确认密码无误仍失败，则文件无法解密，请改用未损坏的备份。', 'The password is incorrect, or the encrypted backup was damaged, truncated or modified. The password from this attempt was cleared, so you can re-enter the original password to retry. If it still fails with the correct password, the file cannot be decrypted; use an intact backup.');
    } else if (key === 'backup_invalid') {
      message = L(this.lang, '不是有效的 ClashH 加密备份，或文件为空、已损坏、内容校验失败；还原未被应用。', 'This is not a valid ClashH encrypted backup, or the file is empty, damaged or failed content validation; restore was not applied.');
    } else if (key === 'backup_unsupported') {
      message = L(this.lang, '此备份版本暂不受支持。', 'This backup version is not supported.');
    } else if (key === 'backup_too_large') {
      message = L(this.lang, '备份超过大小或数量限制（最多 128 份配置、单份配置不超过 10 MiB、加密信封总计不超过 24 MiB）。', 'The backup exceeds the limits (up to 128 profiles, each up to 10 MiB, and at most 24 MiB for the encrypted payload).');
    } else if (key === 'backup_crypto_unsupported') {
      message = L(this.lang, '当前设备缺少备份所需的系统加密能力，无法加密或解密；不会降级为明文备份。', 'This device lacks the system crypto capabilities required for backups. Encryption and decryption are unavailable, and there is no plaintext fallback.');
    } else if (key === 'backup_encryption_failed') {
      message = L(this.lang, '备份加密失败，未生成可用的备份文件。', 'Encrypting the backup failed; no usable backup file was produced.');
    } else if (key === 'backup_requires_offline') {
      message = L(this.lang, '需要完全离线：请先断开当前连接（包括本地代理或 VPN），等待连接或断开流程结束，再重试还原。', 'Completely offline is required: disconnect any active connection (local proxy or VPN), wait for the transition to finish, then retry the restore.');
    } else if (key === 'backup_busy') {
      message = L(this.lang, '配置仓库正忙，请等待其他配置操作结束后重试。', 'The profile store is busy. Wait for other profile operations to finish and retry.');
    } else if (key === 'backup_settings_rollback_failed') {
      message = L(this.lang, '替换恢复失败，且本机设置回滚未成功：设置可能仍含备份值或只写入了一部分，不能视为已恢复原状。请先核对本机实际设置与配置，再决定是否手动修正；不要把它当作恢复成功。', 'Replace restore failed and rolling back local settings also failed. Settings may still contain backup values or be only partly written, so the original state is not confirmed. Check the actual local settings and profiles before correcting them manually; do not treat this restore as successful.');
    } else if (key === 'profile_repo_index_save_failed') {
      message = L(this.lang, '配置索引提交失败，不能视为恢复成功。合并模式不会改动既有索引内容；替换模式已尝试写回原设置（若写回也失败会另报回滚失败）。仓库会尝试保留或恢复原索引，但若当前配置列表缺失、与恢复前不同或无法读取，说明回滚未完成，请先重新读取核对实际状态，不要继续批量修改。', 'Committing the profile index failed, so this is not a successful restore. Merge does not change existing index contents; Replace attempted to write back the original settings (a failed write-back is reported separately as a rollback failure). The repository tries to keep or recover the original index, but if the current profile list is missing, unreadable or differs from before the restore, rollback did not complete. Reload and verify the actual state before making further changes.');
    } else if (key === 'backup_write_failed') {
      message = L(this.lang, '备份文件写入或同步失败；所选位置可能留下不完整或损坏的文件，请勿将其当作有效备份，请检查存储空间和位置后重新导出。', 'Writing or syncing the backup file failed. The chosen location may contain an incomplete or damaged file; do not treat it as a valid backup. Check storage and the location, then export again.');
    }
    if (message.length > 0) return message;
    return L(this.lang, '备份操作失败：', 'Backup operation failed: ') + this.failureDetail(error);
  }

  private clearSelectedBackup(): void {
    if (this.encryptedBackup !== null) {
      this.encryptedBackup.fill(0);
      this.encryptedBackup = null;
    }
    this.hasSelectedBackup = false;
    this.restorePassword = '';
    this.preview = null;
    this.restoreMode = 'merge';
  }

  private resetBackupState(): void {
    this.clearSelectedBackup();
    this.backupPassword = '';
    this.backupConfirm = '';
    this.exportError = '';
    this.exportNotice = '';
    this.restoreError = '';
    this.restoreNotice = '';
    this.restoreNoticeTone = 'info';
  }

  private async exportBackup(): Promise<void> {
    if (!this.canStartBackup()) return;
    this.exportError = '';
    this.exportNotice = '';
    if (this.backupPassword !== this.backupConfirm) {
      this.exportError = L(this.lang, '两次输入的备份密码不一致。', 'The backup passwords do not match.');
      return;
    }
    if (this.backupPassword.trim().length === 0) {
      this.exportError = this.backupFailure(new Error('backup_password_rule'));
      return;
    }
    let encrypted: Uint8Array | null = null;
    this.backupBusy = true;
    try {
      const service = new BackupService(this.context);
      const payload = await service.exportBytes(this.backupPassword);
      encrypted = payload;
      const options = new picker.DocumentSaveOptions();
      options.newFileNames = ['ClashH-backup.chbk'];
      options.fileSuffixChoices = ['ClashH|.chbk'];
      const result: string[] = await new picker.DocumentViewPicker(this.context).save(options);
      if (result.length === 0) {
        this.exportNoticeTone = 'info';
        this.exportNotice = L(this.lang, '已取消保存，未写出备份文件；临时密文已清除。', 'Save cancelled. No backup file was written and temporary ciphertext was cleared.');
        return;
      }
      await service.writeFile(result[0], payload);
      this.exportNoticeTone = 'success';
      this.exportNotice = L(this.lang,
        '加密备份已导出。请妥善保管密码与文件，密码不会被保存，也无法找回。',
        'Encrypted backup exported. Keep the password and file safe; the password is not stored and cannot be recovered.');
    } catch (error) {
      this.exportNotice = '';
      this.exportError = this.backupFailure(error);
    } finally {
      if (encrypted !== null) encrypted.fill(0);
      encrypted = null;
      this.backupPassword = '';
      this.backupConfirm = '';
      this.backupBusy = false;
    }
  }

  private async selectBackup(): Promise<void> {
    if (this.backupBusy) return;
    this.resetBackupState();
    this.backupBusy = true;
    try {
      const options = new picker.DocumentSelectOptions();
      options.maxSelectNumber = 1;
      const result: string[] = await new picker.DocumentViewPicker(this.context).select(options);
      if (result.length === 0) {
        this.restoreNoticeTone = 'info';
        this.restoreNotice = L(this.lang, '未选择备份文件。', 'No backup file selected.');
        return;
      }
      const service = new BackupService(this.context);
      const encrypted = await service.readFile(result[0]);
      if (encrypted.length === 0) {
        encrypted.fill(0);
        throw new Error('backup_invalid');
      }
      this.encryptedBackup = encrypted;
      this.hasSelectedBackup = true;
      this.restoreNoticeTone = 'info';
      this.restoreNotice = L(this.lang,
        '已读取加密备份。请输入创建备份时的原密码，解密后只会显示预览，不会立即写入。',
        'Encrypted backup loaded. Enter the original password to decrypt a preview only; nothing is written yet.');
    } catch (error) {
      this.clearSelectedBackup();
      this.restoreNotice = '';
      this.restoreError = this.backupFailure(error);
    } finally {
      this.backupBusy = false;
    }
  }

  private async decryptBackup(): Promise<void> {
    if (this.backupBusy || this.preview !== null) return;
    const encrypted = this.encryptedBackup;
    if (encrypted === null) return;
    this.restoreError = '';
    this.restoreNotice = '';
    this.backupBusy = true;
    try {
      const service = new BackupService(this.context);
      const doc: BackupDocument = await service.importBytes(encrypted, this.restorePassword);
      encrypted.fill(0);
      this.encryptedBackup = null;
      this.hasSelectedBackup = false;
      this.restoreMode = 'merge';
      this.preview = doc;
      this.restoreNoticeTone = 'info';
      this.restoreNotice = L(this.lang, '解密成功。当前仅为预览，选择恢复方式并确认后才会写入本机。', 'Decryption succeeded. This is only a preview; choose a restore mode and confirm before anything is written.');
    } catch (error) {
      this.restoreNotice = '';
      this.restoreError = this.backupFailure(error);
    } finally {
      this.restorePassword = '';
      this.backupBusy = false;
    }
  }

  private previewNames(): string {
    const doc = this.preview;
    if (doc === null) return '';
    const entries = doc.profiles.entries;
    const names: string[] = [];
    const limit = entries.length > 4 ? 4 : entries.length;
    for (let i = 0; i < limit; i++) {
      const name = entries[i].profile.name;
      names.push(name.length > 0 ? name : entries[i].profile.uid);
    }
    let text = names.join(' · ');
    if (entries.length > limit) {
      text += L(this.lang, ' 等 ' + entries.length.toString() + ' 份', ' and ' + entries.length.toString() + ' total');
    }
    return text;
  }

  private previewModeText(): string {
    const doc = this.preview;
    if (doc === null) return '';
    const mode = doc.settings.mode.length === 0 ? L(this.lang, '沿用配置', 'profile default') : modeLabel(doc.settings.mode, this.lang);
    const direct = doc.settings.domesticDirect ? L(this.lang, '开启', 'on') : L(this.lang, '关闭', 'off');
    const language = doc.settings.language === 'auto' ? L(this.lang, '跟随系统', 'system') : (doc.settings.language === 'zh-CN' ? L(this.lang, '简体中文', 'Simplified Chinese') : 'English');
    const theme = doc.settings.theme === 'auto' ? L(this.lang, '跟随系统', 'system') : (doc.settings.theme === 'light' ? L(this.lang, '浅色', 'light') : L(this.lang, '深色', 'dark'));
    const dns = doc.settings.dns.length === 0 ? L(this.lang, '留空', 'empty') : doc.settings.dns;
    return L(this.lang,
      '备份内通用设置（仅替换模式写回）：模式 ' + mode + ' · DNS ' + dns + ' · mixed-port ' + doc.settings.mixedPort.toString() + ' · 国内直连 ' + direct + ' · 通用语言键 ' + language + ' · 通用主题键 ' + theme + (doc.settings.desktopMtu === undefined ? '' : ' · MTU ' + String(doc.settings.desktopMtu)),
      'Generic settings in backup (written only in Replace mode): mode ' + mode + ' · DNS ' + dns + ' · mixed-port ' + doc.settings.mixedPort.toString() + ' · domestic direct ' + direct + ' · generic language key ' + language + ' · generic theme key ' + theme + (doc.settings.desktopMtu === undefined ? '' : ' · MTU ' + String(doc.settings.desktopMtu)));
  }

  private restoreModeHint(): string {
    if (this.restoreMode === 'replace') {
      return L(this.lang,
        '替换：覆盖本机配置列表，并仅将备份中的六项通用设置写回通用设置存储（language、theme、dns、mixedPort、mode、domesticDirect），及备份中存在的可选桌面 MTU。当前桌面外观偏好（Shell 独立管理的主题、语言、字号、密度等）不在此次替换范围，通用语言/主题键不会改变当前界面外观。不会自动连接 VPN、启动本地代理，也不会还原或清空流量账本。',
        'Replace: overwrites the local profile list and writes back only six generic settings from the backup to generic settings storage (language, theme, dns, mixedPort, mode, domesticDirect), plus optional desktop MTU when present. Current desktop appearance preferences (theme, language, font size and density managed separately by the Shell) are out of scope; the generic language/theme keys do not change the current UI appearance. No VPN or local proxy is started or connected, and traffic ledgers are neither restored nor cleared.');
    }
    return L(this.lang,
      '合并：保留本机现有配置与全部设置，将备份中的配置作为导入项添加并关闭其自动更新；不写入备份里的任何设置键，不覆盖既有设置。不会自动连接 VPN 或启动本地代理，也不会还原流量账本。',
      'Merge: keeps existing local profiles and all settings, adds backup profiles as imported entries and disables their auto-update. No settings keys from the backup are written and existing settings are never overwritten. No VPN or local proxy is started or connected and traffic ledgers are not restored.');
  }

  private confirmRestore(): void {
    if (!this.canStartBackup() || this.preview === null) return;
    const replacing = this.restoreMode === 'replace';
    const title = replacing
      ? L(this.lang, '确认替换恢复？', 'Replace local data?')
      : L(this.lang, '确认合并恢复？', 'Merge backup profiles?');
    const message = replacing
      ? L(this.lang, '将用备份替换本机配置列表，并写回备份内六项通用设置及可选桌面 MTU：language、theme、dns、mixedPort、mode、domesticDirect，。网络相关键会立即成为本机已保存值（当前离线，不会触发连接或内核重载）。\n\n当前桌面外观偏好、VPN 意图与流量账本不在此次恢复范围。覆盖不能自动撤销；替换中途失败时服务会尝试写回原设置，若回滚也失败将明确报错且不会显示成功。', 'This replaces the local profile list and writes back only the six generic settings from the backup: language, theme, dns, mixedPort, mode and domesticDirect, plus the optional desktop MTU when present. Network-related keys become saved local values immediately (the app is offline, so no connection or core reload is triggered).\n\nCurrent desktop appearance preferences, VPN intent and traffic ledgers are out of scope. Overwriting cannot be undone automatically; if the replacement fails midway the service tries to write back the original settings, and if rollback also fails it reports an explicit error and never claims success.')
      : L(this.lang, '保留本机现有配置与全部设置，将备份中的配置作为导入项添加并关闭其自动更新。\n\n不会写入备份里的设置键，不覆盖既有设置；不会自动连接 VPN 或启动本地代理，也不会还原流量账本。', 'Existing local profiles and all settings stay in place. Backup profiles are added as imported entries with auto-update disabled.\n\nNo settings keys from the backup are written and existing settings are not overwritten. No VPN or local proxy is started or connected and traffic ledgers are not restored.');
    this.getUIContext().showAlertDialog({
      title: title,
      message: message,
      autoCancel: true,
      alignment: DialogAlignment.Center,
      primaryButton: {
        value: L(this.lang, '取消', 'Cancel'),
        fontColor: this.p().secondary,
        action: (): void => {}
      },
      secondaryButton: {
        value: replacing ? L(this.lang, '确认替换恢复', 'Replace and restore') : L(this.lang, '确认合并恢复', 'Merge and restore'),
        fontColor: replacing ? this.p().danger : this.p().accent,
        action: (): void => { void this.performRestore(); }
      }
    });
  }

  private async performRestore(): Promise<void> {
    const doc = this.preview;
    if (!this.canStartBackup() || doc === null) return;
    const replace = this.restoreMode === 'replace';
    this.backupBusy = true;
    this.restoreError = '';
    this.restoreNotice = '';
    try {
      const service = new BackupService(this.context);
      try {
        await service.restore(doc, replace);
      } catch (error) {
        this.restoreNotice = '';
        this.restoreError = this.backupFailure(error);
        if (errorText(error) === 'backup_settings_rollback_failed') {
          // 回滚失败时重新读取已落盘的值，让表单展示真实状态，而不是继续显示旧快照或误报已还原。
          await this.loadNetwork();
        }
        return;
      }
      // 服务已成功返回；之后的异常只能归因于界面刷新，不能再报成备份还原失败或成功。
      this.preview = null;
      this.restoreMode = 'merge';
      this.restoreNoticeTone = 'info';
      this.restoreNotice = L(this.lang, '备份服务已完成还原，正在重新读取网络设置、配置列表与占用…', 'The backup service finished restoring. Reloading network settings, profiles and usage…');
      try {
        await this.loadNetwork();
        this.showProfileList = true;
        await this.refreshData();
        const refreshProblems: string[] = [];
        if (this.netLoadError.length > 0) {
          refreshProblems.push(L(this.lang, '网络设置：', 'Network settings: ') + this.netLoadError);
        }
        if (this.dataError.length > 0) refreshProblems.push(this.dataError);
        if (this.profilesError.length > 0) {
          refreshProblems.push(L(this.lang, '配置列表：', 'Profiles: ') + this.profilesError);
        }
        if (refreshProblems.length > 0) {
          this.restoreNoticeTone = 'warning';
          this.restoreNotice = L(this.lang,
            '备份服务已报告还原完成，但部分本机状态未能重新读取：' + refreshProblems.join('；') + '。请以实际读取结果为准，使用“重新测量”或“放弃修改并重新读取”核对；不要重复还原。',
            'The backup service reported a completed restore, but some local state could not be reloaded: ' + refreshProblems.join('; ') + '. Treat the actual read results as authoritative; use Remeasure or Discard changes and reload to verify. Do not restore again.');
        } else {
          this.restoreNoticeTone = 'success';
          this.restoreNotice = replace
            ? L(this.lang, '替换恢复已完成：配置列表已替换，备份内六项受支持的通用设置已写回，网络设置、配置列表与占用已重新读取。桌面外观偏好、VPN 连接状态与流量账本未被此次备份恢复更改。', 'Replace restore finished: the profile list was replaced, the six supported generic settings were written back, and network settings, profiles and usage were reloaded. Desktop appearance preferences, VPN state and traffic ledgers were not changed by this backup restore.')
            : L(this.lang, '合并恢复已完成：备份配置已作为导入项添加，本机设置保持不变；配置列表、网络设置与占用已重新读取。未写入备份设置，也未更改 VPN 连接状态或流量账本。', 'Merge restore finished: backup profiles were added as imported entries and local settings stayed unchanged; profiles, network settings and usage were reloaded. No backup settings were written and VPN state and traffic ledgers were not changed.');
        }
      } catch (error) {
        this.restoreNoticeTone = 'warning';
        this.restoreNotice = L(this.lang,
          '还原已由备份服务完成，但刷新页面状态时发生错误：' + displayError(error, this.lang) + '。不要重复还原；请重新读取或重新测量核对实际状态。',
          'The backup service completed the restore, but refreshing page state failed: ' + displayError(error, this.lang) + '. Do not restore again; reload or remeasure to verify the actual state.');
      }
    } finally {
      this.backupBusy = false;
    }
  }

  // 数据管理：真实遍历目录、真实配置仓库；清缓存仅限 cacheDir，删除配置逐项确认。
  private async refreshData(): Promise<void> {
    if (this.dataLoading) return;
    this.dataLoading = true;
    this.dataError = '';
    this.profilesError = '';
    const errors: string[] = [];
    try {
      this.filesUsage = await measureDirectory(this.context.filesDir);
    } catch (error) {
      this.filesUsage = null;
      errors.push(L(this.lang, '应用文件目录：', 'App files: ') + this.failureDetail(error));
    }
    try {
      this.cacheUsage = await measureDirectory(this.context.cacheDir);
    } catch (error) {
      this.cacheUsage = null;
      errors.push(L(this.lang, '缓存目录：', 'Cache: ') + this.failureDetail(error));
    }
    try {
      const repository = new ProfileRepository(this.context);
      const store: ProfileStoreData = await repository.list();
      this.profiles = store.profiles;
      this.currentProfile = store.current;
      this.profilesLoaded = true;
    } catch (error) {
      this.profiles = [];
      this.profilesLoaded = false;
      this.profilesError = this.failureDetail(error);
    }
    this.dataError = errors.join(' · ');
    this.dataLoading = false;
  }

  private usageValue(usage: DirectoryUsage | null): string {
    if (usage === null && this.dataLoading) return L(this.lang, '测量中…', 'Measuring…');
    if (usage === null) return L(this.lang, '未知', 'Unknown');
    return (usage.complete ? '' : '≥ ') + formatBytes(usage.bytes);
  }

  private usageDetail(usage: DirectoryUsage | null, kind: string): string {
    if (usage === null) {
      if (this.dataLoading) {
        return kind === 'files'
          ? L(this.lang, '正在遍历应用文件目录并测量占用…', 'Walking the app files directory to measure usage…')
          : L(this.lang, '正在遍历缓存目录并测量占用…', 'Walking the cache directory to measure usage…');
      }
      return kind === 'files'
        ? L(this.lang, '未能测量应用文件目录，占用未知。', 'App files directory could not be measured; usage is unknown.')
        : L(this.lang, '未能测量缓存目录，占用未知。', 'Cache directory could not be measured; usage is unknown.');
    }
    let text = L(this.lang, usage.files.toString() + ' 个文件 · ' + usage.directories.toString() + ' 个子目录', usage.files.toString() + ' files · ' + usage.directories.toString() + ' folders');
    if (!usage.complete) {
      if (usage.skipped > 0) {
        text += L(this.lang, ' · ' + usage.skipped.toString() + ' 项未计入（符号链接、无法读取或触及扫描上限），以上为下限', ' · ' + usage.skipped.toString() + (usage.skipped === 1 ? ' entry' : ' entries') + ' not counted (symlink, unreadable entry or scan cap); this is a lower bound');
      } else {
        text += L(this.lang, ' · 达到单次扫描上限，尚有未遍历项，以上为下限', ' · Scan cap reached with entries left to walk; this is a lower bound');
      }
    } else if (usage.skipped > 0) {
      text += L(this.lang, ' · ' + usage.skipped.toString() + ' 个符号链接未跟随', ' · ' + usage.skipped.toString() + (usage.skipped === 1 ? ' symlink' : ' symlinks') + ' not followed');
    }
    return text;
  }

  private profileCountText(): string {
    if (this.dataLoading && !this.profilesLoaded) return L(this.lang, '读取中…', 'Loading…');
    if (!this.profilesLoaded) return L(this.lang, '未知', 'Unknown');
    return L(this.lang, this.profiles.length.toString() + ' 份配置', this.profiles.length.toString() + (this.profiles.length === 1 ? ' profile' : ' profiles'));
  }

  private profileTypeLabel(type: ProfileType): string {
    if (type === ProfileType.Local) return L(this.lang, '本地', 'Local');
    if (type === ProfileType.Remote) return L(this.lang, '远程', 'Remote');
    if (type === ProfileType.Merge) return L(this.lang, '合并', 'Merge');
    return L(this.lang, '脚本', 'Script');
  }

  private canDeleteProfile(): boolean {
    return this.deletingUid.length === 0 && !this.dataLoading && !this.backupBusy && (this.snap.phase === 'disconnected' || this.snap.phase === 'unconfigured');
  }

  private confirmDeleteProfile(profile: Profile): void {
    if (!this.canDeleteProfile()) return;
    const name = profile.name.length > 0 ? profile.name : profile.uid;
    this.getUIContext().showAlertDialog({
      title: L(this.lang, '删除这份本机配置？', 'Delete this local profile?'),
      message: L(this.lang, '将删除：' + name + '\n\n仅在确认已断开时允许删除，无法自动撤销。建议先在“备份与还原”中导出备份。不会删除应用设置或其他配置。', 'Delete: ' + name + '\n\nDeletion requires a confirmed offline state and cannot be undone automatically. Export a backup first if needed. App settings and other profiles are not deleted.'),
      autoCancel: true,
      alignment: DialogAlignment.Center,
      primaryButton: {
        value: L(this.lang, '取消', 'Cancel'),
        fontColor: this.p().secondary,
        action: (): void => {}
      },
      secondaryButton: {
        value: L(this.lang, '确认删除此配置', 'Delete profile'),
        fontColor: this.p().danger,
        action: (): void => { void this.deleteProfile(profile); }
      }
    });
  }

  private async deleteProfile(profile: Profile): Promise<void> {
    if (!this.canDeleteProfile()) return;
    this.deletingUid = profile.uid;
    this.cacheError = '';
    this.cacheNotice = '';
    try {
      const repository = new ProfileRepository(this.context);
      await repository.deleteDesktop(profile, async (): Promise<void> => { await desktopCore.assertOfflineForRestore(); });
      this.cacheNotice = L(this.lang, '已删除本机配置；应用设置与其他数据未受影响。', 'Local profile deleted. App settings and other data were not affected.');
    } catch (error) {
      this.cacheError = L(this.lang, '删除配置失败：', 'Could not delete profile: ') + this.failureDetail(error);
    } finally {
      this.deletingUid = '';
      await this.refreshData();
    }
  }

  private confirmClearCache(): void {
    if (this.cacheBusy || this.dataLoading) return;
    this.getUIContext().showAlertDialog({
      title: L(this.lang, '清理应用缓存？', 'Clear app cache?'),
      message: L(this.lang, '仅删除本应用的缓存目录内容，不改动 filesDir 中的配置、备份偏好或流量账本。缓存可重新生成，其他应用不受影响。', 'Only this app cache directory will be cleared. Profiles, backup preferences and traffic ledgers in filesDir are not touched. Cache may be regenerated; other apps are unaffected.'),
      autoCancel: true,
      alignment: DialogAlignment.Center,
      primaryButton: {
        value: L(this.lang, '取消', 'Cancel'),
        fontColor: this.p().secondary,
        action: (): void => {}
      },
      secondaryButton: {
        value: L(this.lang, '确认清理缓存', 'Clear cache'),
        fontColor: this.p().warning,
        action: (): void => { void this.clearCache(); }
      }
    });
  }

  private async clearCache(): Promise<void> {
    if (this.cacheBusy || this.dataLoading) return;
    this.cacheBusy = true;
    this.cacheError = '';
    this.cacheNotice = '';
    try {
      const result: CacheClearResult = await clearDirectoryContents(this.context.cacheDir);
      this.cacheNotice = L(this.lang,
        '已清理缓存：' + formatBytes(result.bytes) + '，' + result.files.toString() + ' 个文件、' + result.directories.toString() + ' 个目录、' + result.links.toString() + ' 个符号链接。',
        'Cache cleared: ' + formatBytes(result.bytes) + ', including ' + result.files.toString() + ' files, ' + result.directories.toString() + ' folders and ' + result.links.toString() + ' symlinks.');
    } catch (error) {
      this.cacheError = L(this.lang, '缓存未完全清理：', 'Cache was not fully cleared: ') + this.failureDetail(error);
    } finally {
      this.cacheBusy = false;
      await this.refreshData();
    }
  }

  private async resetPreferences(): Promise<void> {
    if (this.prefsBusy) return;
    this.prefsBusy = true;
    this.prefsError = '';
    this.prefsNotice = '';
    try {
      let defaults: DesktopPrefsData = normalizePrefs(JSON.parse(JSON.stringify(DEFAULT_DESKTOP_PREFS)) as DesktopPrefsData);
      if (this.onResetPrefs !== undefined) {
        await this.onResetPrefs();
      } else {
        defaults = await resetDesktopPrefs(this.context);
        this.onThemeChange(defaults.theme);
        this.onLanguageChange(defaults.language);
        this.onFontChange(defaults.fontSize);
      }
      this.prefsNotice = L(this.lang,
        '桌面偏好已恢复默认：' + this.themeLabel(defaults.theme) + '主题，语言' + this.languageLabel(defaults.language) + '，字号 ' + Math.round(defaults.fontSize * 100).toString() + '%。此操作不清除用户配置、流量账本或缓存。',
        'Desktop preferences restored: ' + this.themeLabel(defaults.theme) + ' theme, language ' + this.languageLabel(defaults.language) + ', ' + Math.round(defaults.fontSize * 100).toString() + '% text. Profiles, traffic ledgers and cache were not cleared.');
    } catch (error) {
      this.prefsError = L(this.lang, '恢复默认桌面偏好失败：', 'Could not reset desktop preferences: ') + this.failureDetail(error);
    } finally {
      this.prefsBusy = false;
    }
  }

  // ---------- 声明式界面 ----------
  @Builder
  private pageHeader() {
    Row({ space: 12 }) {
      Column({ space: 4 }) {
        Text(L(this.lang, '设置', 'Settings'))
          .fontSize(this.fs(25)).fontWeight(FontWeight.Bold).fontColor(this.p().text)
        Text(L(this.lang, '外观、内核默认参数与本机数据管理', 'Appearance, core defaults and local data management'))
          .fontSize(this.fs(13)).fontColor(this.p().secondary).lineHeight(this.fs(19))
      }.alignItems(HorizontalAlign.Start).layoutWeight(1)
      Row({ space: 6 }) {
        Text('●').fontSize(this.fs(9)).fontColor(this.toneForeground(this.coreStatusTone()))
        Text(this.coreStatusText()).fontSize(this.fs(12)).fontWeight(FontWeight.Medium)
          .fontColor(this.toneForeground(this.coreStatusTone())).maxLines(1)
      }
      .padding({ left: 10, right: 10, top: 6, bottom: 6 })
      .backgroundColor(this.toneBackground(this.coreStatusTone()))
      .border({ width: 1, color: this.p().border }).borderRadius(18)
      .alignItems(VerticalAlign.Center)
    }.width('100%').alignItems(VerticalAlign.Center)
  }

  @Builder
  private sectionTab(item: SettingsSection) {
    Button() {
      Row({ space: 7 }) {
        Text(item.index).fontSize(this.fs(11)).fontWeight(FontWeight.Medium)
          .fontColor(this.section === item.key ? this.p().accent : this.p().muted)
        Text(L(this.lang, item.zh, item.en)).fontSize(this.fs(13))
          .fontWeight(this.section === item.key ? FontWeight.Bold : FontWeight.Medium)
          .fontColor(this.section === item.key ? this.p().accent : this.p().secondary)
      }.alignItems(VerticalAlign.Center)
    }
    .type(ButtonType.Normal).height(38).padding({ left: 13, right: 13 })
    .margin({ right: 8, bottom: 8 }).borderRadius(9)
    .backgroundColor(this.section === item.key ? this.p().accentSoft : this.p().surface)
    .border({ width: 1, color: this.section === item.key ? this.p().accent : this.p().border })
    .enabled(!this.backupBusy).opacity(this.backupBusy && this.section !== item.key ? 0.5 : 1)
    .stateEffect(true).focusable(true)
    .onClick((): void => { this.switchSection(item.key); })
  }

  @Builder
  private sectionTabs() {
    Flex({ wrap: FlexWrap.Wrap }) {
      ForEach(SETTINGS_SECTIONS, (item: SettingsSection): void => {
        this.sectionTab(item);
      }, (item: SettingsSection): string => item.key)
    }.width('100%')
  }

  @Builder
  private sectionIntro(subtitle: string) {
    Text(subtitle).fontSize(this.fs(12)).fontColor(this.p().secondary).lineHeight(this.fs(18)).width('100%')
  }

  @Builder
  private toneBox(message: string, tone: string) {
    Row() {
      Text(message).fontSize(this.fs(12)).fontColor(this.toneForeground(tone))
        .lineHeight(this.fs(18)).width('100%')
    }
    .width('100%').padding({ left: 11, right: 11, top: 9, bottom: 9 })
    .backgroundColor(this.toneBackground(tone)).borderRadius(9)
    .alignItems(VerticalAlign.Top)
  }

  @Builder
  private preferenceText(title: string, hint: string) {
    Column({ space: 3 }) {
      Text(title).fontSize(this.fs(14)).fontWeight(FontWeight.Medium).fontColor(this.p().text)
      Text(hint).fontSize(this.fs(12)).fontColor(this.p().muted).lineHeight(this.fs(18))
    }.width('100%').alignItems(HorizontalAlign.Start)
  }

  @Builder
  private cardDivider() {
    Divider().strokeWidth(1).color(this.p().border).width('100%')
  }

  // 这些文案读取组件状态 this.lang；不把已本地化字符串作为 @Builder 值参数传入，避免运行时切换语言后缓存旧文案。
  @Builder
  private appearanceHeader() {
    Column({ space: 4 }) {
      Row({ space: 7 }) {
        Text(L(this.lang, '外观与语言', 'Appearance & language')).fontSize(this.fs(18)).fontWeight(FontWeight.Bold).fontColor(this.p().text)
        DesktopHelpTip({ message: L(this.lang, '外观设置即时生效并保存在本机。', 'Appearance changes apply immediately and are saved locally.'), title: L(this.lang, '外观设置', 'Appearance settings'), lang: this.lang, dark: this.dark, fontScale: this.fontScale })
      }.alignItems(VerticalAlign.Center)
    }.width('100%').alignItems(HorizontalAlign.Start)
  }

  @Builder
  private themePreferenceText() {
    Column({ space: 3 }) {
      Text(L(this.lang, '界面主题', 'Appearance')).fontSize(this.fs(14)).fontWeight(FontWeight.Medium).fontColor(this.p().text)
      Text(L(this.lang, '跟随系统会使用设备当前的明暗外观。', 'System follows the current light or dark appearance of the device.'))
        .fontSize(this.fs(12)).fontColor(this.p().muted).lineHeight(this.fs(18))
    }.width('100%').alignItems(HorizontalAlign.Start)
  }

  @Builder
  private languagePreferenceText() {
    Column({ space: 3 }) {
      Text(L(this.lang, '界面语言', 'Language')).fontSize(this.fs(14)).fontWeight(FontWeight.Medium).fontColor(this.p().text)
      Text(L(this.lang, '决定桌面页面的中文或英文文案；跟随系统随设备语言设置。', 'Controls Chinese or English desktop copy. System follows the device language setting.'))
        .fontSize(this.fs(12)).fontColor(this.p().muted).lineHeight(this.fs(18))
    }.width('100%').alignItems(HorizontalAlign.Start)
  }

  @Builder
  private textSizePreferenceText() {
    Column({ space: 3 }) {
      Row({ space: 7 }) {
        Text(L(this.lang, '界面字号', 'Text size')).fontSize(this.fs(14)).fontWeight(FontWeight.Medium).fontColor(this.p().text)
        DesktopHelpTip({ message: L(this.lang, '调整后作用于整个桌面界面，包括导航、表格与所有页面内容。', 'Changes the text size across the entire desktop workspace, including navigation, tables and every page.'), title: L(this.lang, '界面字号说明', 'Text size scope'), lang: this.lang, dark: this.dark, fontScale: this.fontScale })
      }.alignItems(VerticalAlign.Center)
    }.width('100%').alignItems(HorizontalAlign.Start)
  }

  private selectThemeOptions(): SelectOption[] {
    return THEME_OPTIONS.map((item: ChoiceOption): SelectOption => ({ value: L(this.lang, item.zh, item.en) }));
  }

  private selectLanguageOptions(): SelectOption[] {
    return LANGUAGE_OPTIONS.map((item: ChoiceOption): SelectOption => ({ value: L(this.lang, item.zh, item.en) }));
  }

  private selectFontOptions(): SelectOption[] {
    return FONT_CHOICES.map((value: number): SelectOption => ({ value: this.fontOptionLabel(value) }));
  }

  @Builder private appearancePane() {
    Column({ space: 12 }) {
      Row() { Text(L(this.lang, '外观', 'Appearance')).fontSize(this.fs(17)).fontWeight(FontWeight.Bold).fontColor(this.p().text) }.height(34).width('100%')
      Row() {
        Text(L(this.lang, '主题', 'Theme')).fontSize(this.fs(13)).fontColor(this.p().text).layoutWeight(1)
        Select(this.selectThemeOptions()).selected(THEME_OPTIONS.findIndex((item: ChoiceOption): boolean => item.value === this.theme))
          .value(this.themeLabel(this.theme)).font({ size: this.fs(13) }).height(34).backgroundColor(this.p().input).fontColor(this.p().text).menuBackgroundColor(this.p().surface).optionBgColor(this.p().surface).optionFontColor(this.p().text)
          .onSelect((index: number): void => { if (index >= 0 && index < THEME_OPTIONS.length) this.onThemeChange(THEME_OPTIONS[index].value); })
      }.width('100%')
      this.cardDivider()
      Row() {
        Text(L(this.lang, '语言', 'Language')).fontSize(this.fs(13)).fontColor(this.p().text).layoutWeight(1)
        Select(this.selectLanguageOptions()).selected(LANGUAGE_OPTIONS.findIndex((item: ChoiceOption): boolean => item.value === this.language))
          .value(this.languageLabel(this.language)).font({ size: this.fs(13) }).height(34).backgroundColor(this.p().input).fontColor(this.p().text).menuBackgroundColor(this.p().surface).optionBgColor(this.p().surface).optionFontColor(this.p().text)
          .onSelect((index: number): void => { if (index >= 0 && index < LANGUAGE_OPTIONS.length) this.onLanguageChange(LANGUAGE_OPTIONS[index].value); })
      }.width('100%')
      this.cardDivider()
      Row() {
        Text(L(this.lang, '字号', 'Text size')).fontSize(this.fs(13)).fontColor(this.p().text).layoutWeight(1)
        Select(this.selectFontOptions()).selected(FONT_CHOICES.indexOf(this.fontScale))
          .value(this.fontOptionLabel(this.fontScale)).font({ size: this.fs(13) }).height(34).backgroundColor(this.p().input).fontColor(this.p().text).menuBackgroundColor(this.p().surface).optionBgColor(this.p().surface).optionFontColor(this.p().text)
          .onSelect((index: number): void => { if (index >= 0 && index < FONT_CHOICES.length) this.onFontChange(FONT_CHOICES[index]); })
      }.width('100%')
      this.cardDivider()
      Row() {
        Text(L(this.lang, '猫猫桌宠', 'Cat mascot')).fontSize(this.fs(13)).fontColor(this.p().text).layoutWeight(1)
        Toggle({ type: ToggleType.Switch, isOn: this.petEnabled }).selectedColor(this.p().accent)
          .onChange((on: boolean): void => { this.onPetChange(on); })
      }.width('100%')
      Row({ space: 6 }) {
        Text(L(this.lang, '窗口尺寸变化不改变字号。', 'Window size does not change text size.')).fontSize(this.fs(11)).fontColor(this.p().muted).layoutWeight(1)
        Button(L(this.lang, '恢复默认字号', 'Reset text size')).type(ButtonType.Normal).height(32).fontSize(this.fs(11))
          .fontColor(this.p().accent).backgroundColor(this.p().input).borderRadius(7).enabled(this.canResetFont())
          .onClick((): void => { this.onFontChange(1.0); })
      }.width('100%')
    }.width('100%').padding(18).backgroundColor(this.p().surface).borderRadius(14)
      .border({ width: 1, color: this.p().border }).alignItems(HorizontalAlign.Start).constraintSize({ minHeight: this.compact ? 0 : Math.max(358, Math.ceil(358 * this.fontScale)) })
  }

  @Builder private shortAction(label: string, action: () => void, danger: boolean = false) {
    Button(label).type(ButtonType.Normal).height(34).fontSize(this.fs(13)).fontWeight(FontWeight.Medium)
      .fontColor(danger ? this.p().danger : this.p().accent).backgroundColor(this.p().input)
      .borderRadius(8).padding({ left: 10, right: 10 }).enabled(!this.backupBusy && !this.ledgerBusy)
      .onClick(action)
  }

  @Builder private summaryLine(name: string, value: string) {
    Row({ space: 8 }) {
      Text(name).fontSize(this.fs(13)).fontColor(this.p().text).layoutWeight(1)
      Text(value).fontSize(this.fs(12)).fontColor(this.p().secondary).maxLines(2)
        .textOverflow({ overflow: TextOverflow.Ellipsis }).textAlign(TextAlign.End)
    }.width('100%').height(35).alignItems(VerticalAlign.Center).border({ width: { bottom: 1 }, color: this.p().border })
  }

  @Builder private networkSummary() {
    Column({ space: 12 }) {
      Row() {
        Text(L(this.lang, '网络与内核', 'Network & core')).fontSize(this.fs(17)).fontWeight(FontWeight.Bold).fontColor(this.p().text)
        Blank()
        this.shortAction(this.section === 'network' ? L(this.lang, '收起', 'Close') : L(this.lang, '编辑', 'Edit'), (): void => { this.switchSection('network'); })
      }.width('100%')
      Row({ space: 8 }) {
        Text(L(this.lang, '代理模式', 'Routing mode')).fontSize(this.fs(13)).fontColor(this.p().text).layoutWeight(1)
        Text(this.mode.length > 0 ? modeLabel(this.mode, this.lang) : L(this.lang, '沿用配置', 'Profile default')).fontSize(this.fs(12)).fontColor(this.p().secondary).maxLines(2)
          .textOverflow({ overflow: TextOverflow.Ellipsis }).textAlign(TextAlign.End)
      }.width('100%').height(35).alignItems(VerticalAlign.Center).border({ width: { bottom: 1 }, color: this.p().border })
      Row({ space: 8 }) {
        Text(L(this.lang, '混合端口', 'Mixed port')).fontSize(this.fs(13)).fontColor(this.p().text).layoutWeight(1)
        Text(this.netLoading ? '…' : this.portText || '—').fontSize(this.fs(12)).fontColor(this.p().secondary).maxLines(2)
          .textOverflow({ overflow: TextOverflow.Ellipsis }).textAlign(TextAlign.End)
      }.width('100%').height(35).alignItems(VerticalAlign.Center).border({ width: { bottom: 1 }, color: this.p().border })
      Row({ space: 8 }) {
        Text('DNS').fontSize(this.fs(13)).fontColor(this.p().text).layoutWeight(1)
        Text(this.dnsText.length > 0 ? this.dnsText : L(this.lang, '沿用配置', 'Profile default')).fontSize(this.fs(12)).fontColor(this.p().secondary).maxLines(2)
          .textOverflow({ overflow: TextOverflow.Ellipsis }).textAlign(TextAlign.End)
      }.width('100%').height(35).alignItems(VerticalAlign.Center).border({ width: { bottom: 1 }, color: this.p().border })
      Row({ space: 8 }) {
        Text(L(this.lang, '国内直连', 'Domestic direct')).fontSize(this.fs(13)).fontColor(this.p().text).layoutWeight(1)
        Text(this.domesticDirect ? L(this.lang, '开启', 'On') : L(this.lang, '关闭', 'Off')).fontSize(this.fs(12)).fontColor(this.p().secondary).maxLines(2)
          .textOverflow({ overflow: TextOverflow.Ellipsis }).textAlign(TextAlign.End)
      }.width('100%').height(35).alignItems(VerticalAlign.Center).border({ width: { bottom: 1 }, color: this.p().border })
      Text(L(this.lang, '修改后显式应用，由内核确认。', 'Changes are applied explicitly and confirmed by the core.')).fontSize(this.fs(11)).fontColor(this.p().muted)
    }.width('100%').padding(18).backgroundColor(this.p().surface).borderRadius(14)
      .border({ width: 1, color: this.p().border }).alignItems(HorizontalAlign.Start).constraintSize({ minHeight: this.compact ? 0 : Math.max(358, Math.ceil(358 * this.fontScale)) })
  }

  @Builder private platformSummary() {
    Column({ space: 12 }) {
      Row() {
        Text(L(this.lang, '电脑端增强', 'Desktop enhancements')).fontSize(this.fs(17)).fontWeight(FontWeight.Bold).fontColor(this.p().text)
        Blank()
        this.shortAction(this.section === 'platform' ? L(this.lang, '收起', 'Close') : L(this.lang, '管理', 'Manage'), (): void => { this.switchSection('platform'); })
      }.width('100%')
      this.summaryLine(L(this.lang, '状态栏', 'Status bar'), L(this.lang, '查看与设置', 'View & configure'))
      this.summaryLine(L(this.lang, '快捷键', 'Hotkeys'), L(this.lang, '查看与设置', 'View & configure'))
      this.summaryLine(L(this.lang, '开机自启', 'Auto start'), L(this.lang, '系统能力查询', 'System capability check'))
      Text(L(this.lang, '系统不支持的能力会明确显示，不模拟成功。', 'Unsupported system capabilities are identified, not simulated.')).fontSize(this.fs(11)).fontColor(this.p().muted)
    }.width('100%').padding(18).backgroundColor(this.p().surface).borderRadius(14)
      .border({ width: 1, color: this.p().border }).alignItems(HorizontalAlign.Start).constraintSize({ minHeight: this.compact ? 0 : Math.max(266, Math.ceil(266 * this.fontScale)) })
  }

  private confirmClearLedger(): void {
    if (this.ledgerBusy) return;
    this.getUIContext().showAlertDialog({
      title: L(this.lang, '清理本地流量历史？', 'Clear local traffic history?'),
      message: L(this.lang, '仅清理本地流量账本，重置采样锚点；不会断开连接或删除配置。不可恢复。', 'Clears only the local traffic ledger and resets its sampling anchor; connections and profiles remain. This cannot be undone.'),
      primaryButton: { value: L(this.lang, '取消', 'Cancel'), action: (): void => {} },
      secondaryButton: { value: L(this.lang, '确认清理', 'Clear'), fontColor: this.p().danger, action: (): void => { void this.clearLedger(); } }
    });
  }

  private async clearLedger(): Promise<void> {
    if (this.ledgerBusy) return;
    this.ledgerBusy = true; this.ledgerMessage = '';
    try {
      await desktopTrafficLedger.clearHistory();
      this.ledgerError = false; this.ledgerMessage = L(this.lang, '流量历史已清理', 'Traffic history cleared');
    } catch (e) {
      this.ledgerError = true; this.ledgerMessage = L(this.lang, '清理失败：', 'Clear failed: ') + displayError(e, this.lang);
    } finally { this.ledgerBusy = false; }
  }

  @Builder private backupDataSummary() {
    Column({ space: 12 }) {
      Row() { Text(L(this.lang, '备份与本地数据', 'Backup & local data')).fontSize(this.fs(17)).fontWeight(FontWeight.Bold).fontColor(this.p().text) }.height(34).width('100%')
      Row() {
        Text(L(this.lang, '备份与还原', 'Backup & restore')).fontSize(this.fs(13)).fontColor(this.p().text).layoutWeight(1)
        this.shortAction(this.section === 'backup' ? L(this.lang, '收起', 'Close') : L(this.lang, '管理', 'Manage'), (): void => { this.switchSection('backup'); })
      }.width('100%')
      this.cardDivider()
      Row() {
        Text(L(this.lang, '流量记录', 'Traffic records')).fontSize(this.fs(13)).fontColor(this.p().text).layoutWeight(1)
        this.shortAction(L(this.lang, '清理', 'Clear'), (): void => { this.confirmClearLedger(); }, true)
      }.width('100%')
      this.cardDivider()
      Row() {
        Text(L(this.lang, '配置、缓存与偏好', 'Profiles, cache & preferences')).fontSize(this.fs(13)).fontColor(this.p().text).layoutWeight(1)
        this.shortAction(this.section === 'data' ? L(this.lang, '收起', 'Close') : L(this.lang, '管理', 'Manage'), (): void => { this.switchSection('data'); })
      }.width('100%')
      Text(L(this.lang, '本地数据长期保存，按明确范围手动清理。', 'Local records persist until explicitly cleared.')).fontSize(this.fs(11)).fontColor(this.p().muted)
      if (this.ledgerMessage.length > 0) {
        Text(this.ledgerMessage).fontSize(this.fs(12)).fontColor(this.ledgerError ? this.p().danger : this.p().success)
      }
    }.width('100%').padding(18).backgroundColor(this.p().surface).borderRadius(14)
      .border({ width: 1, color: this.p().border }).alignItems(HorizontalAlign.Start).constraintSize({ minHeight: this.compact ? 0 : Math.max(266, Math.ceil(266 * this.fontScale)) })
  }

  @Builder
  private networkPane() {
    Column({ space: 16 }) {
      this.sectionIntro(
        L(this.lang, '读取并保存桌面内核的默认参数。应用通过桌面核心执行：未连接时只保存；本地代理连接时需先断开；运行中的 TUN 会请求重载并报告真实结果。', 'Reads and saves desktop core defaults. Apply goes through the desktop core: disconnected only saves; a connected local proxy must be disconnected first; a running TUN requests a reload and reports the real result.')
      )
      this.toneBox(this.networkBannerText(), this.networkBannerTone())
      this.cardDivider()
      if (this.netLoading) {
        Row({ space: 10 }) {
          LoadingProgress().width(20).height(20).color(this.p().accent)
          Text(L(this.lang, '正在读取本机网络设置…', 'Loading local network settings…'))
            .fontSize(this.fs(13)).fontColor(this.p().secondary)
        }.width('100%').padding({ top: 10, bottom: 10 }).alignItems(VerticalAlign.Center)
      } else if (this.netLoadError.length > 0) {
        this.toneBox(L(this.lang, '读取网络设置失败：', 'Could not load network settings: ') + this.netLoadError, 'danger')
        Button(L(this.lang, '重新读取', 'Retry')).type(ButtonType.Normal).height(38)
          .fontSize(this.fs(13)).fontColor(this.p().accent).backgroundColor(this.p().accentSoft)
          .border({ width: 1, color: this.p().border }).borderRadius(9).padding({ left: 14, right: 14 })
          .enabled(!this.netSaving).stateEffect(true).focusable(true).onClick((): void => { void this.loadNetwork(); })
      } else {
        Column({ space: 8 }) {
          this.preferenceText(
            L(this.lang, '代理模式', 'Proxy mode'),
            L(this.lang, '“沿用配置”保留运行时默认；也可显式指定 rule / global / direct，由内核实际执行。', 'Profile default keeps the runtime default. You can explicitly choose rule, global or direct for the core to enforce.')
          )
          Flex({ wrap: FlexWrap.Wrap }) {
            ForEach(MODE_OPTIONS, (item: ChoiceOption): void => {
              Button(L(this.lang, item.zh, item.en)).type(ButtonType.Normal).height(38)
                .fontSize(this.fs(13)).fontWeight(this.mode === item.value ? FontWeight.Medium : FontWeight.Regular)
                .fontColor(this.mode === item.value ? this.p().accent : this.p().secondary)
                .backgroundColor(this.mode === item.value ? this.p().accentSoft : this.p().input)
                .border({ width: 1, color: this.mode === item.value ? this.p().accent : this.p().border }).borderRadius(9)
                .padding({ left: 13, right: 13 }).margin({ right: 8, bottom: 6 })
                .enabled(!this.netSaving).opacity(this.netSaving ? 0.55 : 1).stateEffect(true).focusable(true)
                .onClick((): void => { this.setMode(item.value); })
            }, (item: ChoiceOption): string => 'mode-' + item.value)
          }.width('100%')
        }.width('100%').alignItems(HorizontalAlign.Start)
        Column({ space: 8 }) {
          this.preferenceText(
            L(this.lang, '混合端口 · Mixed port', 'Mixed port'),
            L(this.lang, '仅接受 1024–65535 的十进制整数，作为本机 HTTP / SOCKS 混合代理入口。', 'Accepts a decimal integer from 1024 to 65535 for the local HTTP / SOCKS mixed proxy listener.')
          )
          TextInput({ text: this.portText, placeholder: '7890' })
            .type(InputType.Number).height(40).width(this.compact ? '100%' : 180)
            .fontSize(this.fs(14)).fontColor(this.p().text).placeholderColor(this.p().muted)
            .backgroundColor(this.p().input).border({ width: 1, color: this.p().border }).borderRadius(9)
            .padding({ left: 12, right: 12 }).enabled(!this.netSaving).opacity(this.netSaving ? 0.55 : 1)
            .onChange((value: string): void => {
              if (value === this.portText) return;
              this.portText = value;
              this.clearNetMessages();
            })
        }.width('100%').alignItems(HorizontalAlign.Start)
        Column({ space: 8 }) {
          this.preferenceText(
            L(this.lang, '虚拟网卡 MTU', 'TUN MTU'),
            L(this.lang, '1280–1500，默认 1400。只可在断开 TUN 后修改，下次连接生效；本地代理不受影响。', '1280–1500, default 1400. Disconnect TUN before editing; applies on the next connection and does not affect local proxy.')
          )
          TextInput({ text: this.mtuText, placeholder: '1400' })
            .type(InputType.Number).height(40).width(this.compact ? '100%' : 180)
            .fontSize(this.fs(14)).fontColor(this.p().text).placeholderColor(this.p().muted)
            .backgroundColor(this.p().input).border({ width: 1, color: this.p().border }).borderRadius(9)
            .padding({ left: 12, right: 12 }).enabled(!this.netSaving && !this.isTunConnected())
            .onChange((value: string): void => { this.mtuText = value; this.clearNetMessages(); })
        }.width('100%').alignItems(HorizontalAlign.Start)
        Column({ space: 8 }) {
          this.preferenceText(
            L(this.lang, 'DNS · 可留空', 'DNS · optional'),
            L(this.lang, '可填写自定义 DNS 参数；留空表示不在此处覆盖 DNS 设置。保存时仅去除首尾空白。', 'Enter custom DNS parameters, or leave empty to avoid overriding DNS here. Leading and trailing whitespace is trimmed when saved.')
          )
          TextInput({ text: this.dnsText, placeholder: L(this.lang, '留空（不覆盖）', 'Empty (no override)') })
            .height(40).width(this.compact ? '100%' : 360)
            .fontSize(this.fs(14)).fontColor(this.p().text).placeholderColor(this.p().muted)
            .backgroundColor(this.p().input).border({ width: 1, color: this.p().border }).borderRadius(9)
            .padding({ left: 12, right: 12 }).enabled(!this.netSaving).opacity(this.netSaving ? 0.55 : 1)
            .onChange((value: string): void => {
              if (value === this.dnsText) return;
              this.dnsText = value;
              this.clearNetMessages();
            })
        }.width('100%').alignItems(HorizontalAlign.Start)
        Row({ space: 16 }) {
          Column({ space: 3 }) {
            Text(L(this.lang, '国内直连', 'Domestic direct'))
              .fontSize(this.fs(14)).fontWeight(FontWeight.Medium).fontColor(this.p().text)
            Text(L(this.lang, '由内核按路由模式解释国内直连规则；是否生效取决于当前内核与配置。', 'The core interprets domestic direct rules according to routing mode. Effectiveness depends on the running core and profile.'))
              .fontSize(this.fs(12)).fontColor(this.p().muted).lineHeight(this.fs(18))
          }.layoutWeight(1).alignItems(HorizontalAlign.Start)
          Text(this.domesticDirect ? L(this.lang, '已开启', 'On') : L(this.lang, '已关闭', 'Off'))
            .fontSize(this.fs(12)).fontWeight(FontWeight.Medium)
            .fontColor(this.domesticDirect ? this.p().success : this.p().muted)
          Toggle({ type: ToggleType.Switch, isOn: this.domesticDirect })
            .selectedColor(this.p().accent).switchPointColor(this.p().surface)
            .enabled(!this.netSaving).opacity(this.netSaving ? 0.55 : 1).focusable(true)
            .onChange((isOn: boolean): void => {
              if (isOn === this.domesticDirect) return;
              this.domesticDirect = isOn;
              this.clearNetMessages();
            })
        }.width('100%').alignItems(VerticalAlign.Center)
        if (this.isLocalConnected()) {
          Text(L(this.lang, '本地代理不会在运行中被重载。如设置尚未保存，请先在概览页断开本地代理，再返回此页应用。', 'The local proxy is not reloaded while running. If settings are not yet saved, disconnect it on Overview first, then return here to apply.'))
            .fontSize(this.fs(11)).fontColor(this.p().muted).lineHeight(this.fs(17))
        }
        Text(L(this.lang, 'TUN 能力说明：应用会按要求调用内核重载，但 HarmonyOS PC / 2in1 真机的 TUN 授权、虚拟网卡与降级行为尚未在本次适配中实机验证；如系统不支持，将显示内核真实返回的错误，而非标记为已生效。', 'TUN capability note: Apply requests a core reload as appropriate, but TUN authorization, virtual adapter behavior and fallback on real HarmonyOS PC / 2in1 hardware have not been verified in this adaptation. If the OS does not support it, the real core error is shown instead of claiming success.'))
          .fontSize(this.fs(11)).fontColor(this.p().muted).lineHeight(this.fs(17))
      }
      Text(L(this.lang, '当前 TUN 仅确认 IPv4；IPv6 与局域网共享未开放，避免绕过分流或暴露本机代理端口。', 'TUN currently supports confirmed IPv4 only. IPv6 and LAN sharing remain disabled to avoid bypassing routing or exposing the local listener.')).fontSize(this.fs(12)).fontColor(this.p().muted)
      this.cardDivider()
      Row({ space: 16 }) {
        Column({ space: 3 }) {
          Text(L(this.lang, '切换节点后自动检测 IP', 'Check IP after switching nodes'))
            .fontSize(this.fs(14)).fontWeight(FontWeight.Medium).fontColor(this.p().text)
          Text(L(this.lang, '默认关闭。开启后仅在概览前台、连接中且路由变化稳定时请求 ipwho.is；此偏好即时生效，失败不自动改用备用服务。', 'Off by default. When enabled, only a visible, connected Overview with a stable route change requests ipwho.is. This preference applies immediately; no automatic fallback.'))
            .fontSize(this.fs(12)).fontColor(this.p().muted).lineHeight(this.fs(18))
        }.layoutWeight(1).alignItems(HorizontalAlign.Start)
        Toggle({ type: ToggleType.Switch, isOn: this.autoCheckExitIp })
          .selectedColor(this.p().accent).switchPointColor(this.p().surface)
          .onChange((enabled: boolean): void => { this.autoCheckExitIp = enabled; })
      }.width('100%').alignItems(VerticalAlign.Center)
    }
    .width('100%').alignItems(HorizontalAlign.Start)
  }

  @Builder
  private exportSection() {
    Column({ space: 9 }) {
      Text(L(this.lang, '加密导出', 'Encrypted export')).fontSize(this.fs(15)).fontWeight(FontWeight.Bold).fontColor(this.p().text)
      Text(L(this.lang, '将配置与本机网络设置封装为密码保护的 .chbk 文件。备份包含配置与敏感凭据，请只保存到可信位置。', 'Packages profiles and local network settings into a password-protected .chbk file. Backups contain profiles and sensitive credentials; save only to a trusted location.'))
        .fontSize(this.fs(12)).fontColor(this.p().muted).lineHeight(this.fs(18))
      Text(L(this.lang, '备份密码', 'Backup password')).fontSize(this.fs(12)).fontWeight(FontWeight.Medium).fontColor(this.p().secondary)
      TextInput({ text: this.backupPassword, placeholder: L(this.lang, '输入 10–128 位新密码', 'New password, 10–128 characters') })
        .type(InputType.Password).maxLength(128).height(40).width('100%')
        .fontSize(this.fs(14)).fontColor(this.p().text).placeholderColor(this.p().muted)
        .backgroundColor(this.p().input).border({ width: 1, color: this.p().border }).borderRadius(9).padding({ left: 12, right: 12 })
        .enabled(!this.backupBusy).opacity(this.backupBusy ? 0.55 : 1)
        .onChange((value: string): void => {
          if (value === this.backupPassword) return;
          this.backupPassword = value;
          this.exportError = ''; this.exportNotice = '';
        })
      Text(L(this.lang, '确认备份密码', 'Confirm backup password')).fontSize(this.fs(12)).fontWeight(FontWeight.Medium).fontColor(this.p().secondary)
      TextInput({ text: this.backupConfirm, placeholder: L(this.lang, '再次输入密码', 'Enter the same password again') })
        .type(InputType.Password).maxLength(128).height(40).width('100%')
        .fontSize(this.fs(14)).fontColor(this.p().text).placeholderColor(this.p().muted)
        .backgroundColor(this.p().input).border({ width: 1, color: this.p().border }).borderRadius(9).padding({ left: 12, right: 12 })
        .enabled(!this.backupBusy).opacity(this.backupBusy ? 0.55 : 1)
        .onChange((value: string): void => {
          if (value === this.backupConfirm) return;
          this.backupConfirm = value;
          this.exportError = ''; this.exportNotice = '';
        })
      Text(L(this.lang, '10–128 个字符；去除首尾空白后仍至少 10 个字符。密码仅在本次操作中驻留内存，不持久化、不写入日志；忘记密码无法恢复备份。', '10–128 characters; at least 10 must remain after trimming leading and trailing whitespace. The password stays in memory only for this operation and is never persisted or logged. A forgotten password cannot be recovered.'))
        .fontSize(this.fs(11)).fontColor(this.p().muted).lineHeight(this.fs(17))
      Button(this.backupBusy ? L(this.lang, '正在处理…', 'Working…') : L(this.lang, '导出加密备份', 'Export encrypted backup')).type(ButtonType.Normal).width('100%').height(40)
        .fontSize(this.fs(13)).fontWeight(FontWeight.Medium)
        .fontColor(this.canStartBackup() ? this.p().surface : this.p().muted)
        .backgroundColor(this.canStartBackup() ? this.p().accent : this.p().input)
        .border({ width: 1, color: this.canStartBackup() ? this.p().accent : this.p().border }).borderRadius(9)
        .enabled(this.canStartBackup()).opacity(this.canStartBackup() ? 1 : 0.6).stateEffect(true).focusable(true)
        .onClick((): void => { void this.exportBackup(); })
      if (this.exportError.length > 0) {
        this.toneBox(this.exportError, 'danger')
      }
      if (this.exportNotice.length > 0) {
        this.toneBox(this.exportNotice, this.exportNoticeTone)
      }
    }.width('100%').alignItems(HorizontalAlign.Start)
  }

  @Builder
  private restoreModeButton(item: ChoiceOption) {
    Button(L(this.lang, item.zh, item.en)).type(ButtonType.Normal).height(38)
      .fontSize(this.fs(13)).fontWeight(this.restoreMode === item.value ? FontWeight.Medium : FontWeight.Regular)
      .fontColor(this.restoreMode === item.value ? (item.value === 'replace' ? this.p().danger : this.p().accent) : this.p().secondary)
      .backgroundColor(this.restoreMode === item.value ? (item.value === 'replace' ? this.p().dangerSoft : this.p().accentSoft) : this.p().input)
      .border({ width: 1, color: this.restoreMode === item.value ? (item.value === 'replace' ? this.p().danger : this.p().accent) : this.p().border }).borderRadius(9)
      .padding({ left: 14, right: 14 }).margin({ right: 8, bottom: 6 })
      .enabled(!this.backupBusy).opacity(this.backupBusy ? 0.55 : 1).stateEffect(true).focusable(true)
      .onClick((): void => {
        if (this.backupBusy) return;
        this.restoreMode = item.value;
        this.restoreError = ''; this.restoreNotice = '';
      })
  }

  @Builder
  private restoreSection() {
    Column({ space: 9 }) {
      Text(L(this.lang, '从加密备份还原', 'Restore from encrypted backup')).fontSize(this.fs(15)).fontWeight(FontWeight.Bold).fontColor(this.p().text)
      Text(L(this.lang, '需选择 .chbk 文件并输入创建时密码，解密后先预览再决定恢复方式。备份密码从不保存。', 'Choose a .chbk file and enter the password used when it was created. Decrypt to preview first, then choose how to restore. The backup password is never stored.'))
        .fontSize(this.fs(12)).fontColor(this.p().muted).lineHeight(this.fs(18))
      if (this.preview === null) {
        if (!this.hasSelectedBackup) {
          Button(this.backupBusy ? L(this.lang, '正在处理…', 'Working…') : L(this.lang, '选择加密备份文件', 'Choose encrypted backup')).type(ButtonType.Normal).width('100%').height(40)
            .fontSize(this.fs(13)).fontWeight(FontWeight.Medium).fontColor(this.p().accent).backgroundColor(this.p().accentSoft)
            .border({ width: 1, color: this.p().border }).borderRadius(9)
            .enabled(!this.backupBusy).opacity(this.backupBusy ? 0.55 : 1).stateEffect(true).focusable(true)
            .onClick((): void => { void this.selectBackup(); })
        } else {
          this.toneBox(L(this.lang, '已读取加密备份，尚未解密或写入。请输入原密码；解密仅生成预览。', 'Encrypted backup loaded, not yet decrypted or written. Enter its original password; decryption only creates a preview.'), 'info')
          TextInput({ text: this.restorePassword, placeholder: L(this.lang, '输入创建备份时的原密码', 'Original backup password') })
            .type(InputType.Password).maxLength(128).height(40).width('100%')
            .fontSize(this.fs(14)).fontColor(this.p().text).placeholderColor(this.p().muted)
            .backgroundColor(this.p().input).border({ width: 1, color: this.p().border }).borderRadius(9).padding({ left: 12, right: 12 })
            .enabled(!this.backupBusy).opacity(this.backupBusy ? 0.55 : 1)
            .onChange((value: string): void => {
              if (value === this.restorePassword) return;
              this.restorePassword = value; this.restoreError = ''; this.restoreNotice = '';
            })
          Button(this.backupBusy ? L(this.lang, '正在解密…', 'Decrypting…') : L(this.lang, '解密并预览', 'Decrypt & preview')).type(ButtonType.Normal).width('100%').height(40)
            .fontSize(this.fs(13)).fontWeight(FontWeight.Medium)
            .fontColor(this.backupBusy ? this.p().muted : this.p().surface)
            .backgroundColor(this.backupBusy ? this.p().input : this.p().accent)
            .border({ width: 1, color: this.backupBusy ? this.p().border : this.p().accent }).borderRadius(9)
            .enabled(!this.backupBusy).opacity(this.backupBusy ? 0.6 : 1).stateEffect(true).focusable(true)
            .onClick((): void => { void this.decryptBackup(); })
          Button(L(this.lang, '重新选择其他备份文件', 'Choose a different backup file')).type(ButtonType.Normal).width('100%').height(36)
            .fontSize(this.fs(12)).fontColor(this.p().secondary).backgroundColor(this.p().input)
            .border({ width: 1, color: this.p().border }).borderRadius(9)
            .enabled(!this.backupBusy).opacity(this.backupBusy ? 0.55 : 1).stateEffect(true).focusable(true)
            .onClick((): void => { void this.selectBackup(); })
        }
      } else {
        Column({ space: 5 }) {
          Text(L(this.lang, '解密预览 · 尚未写入本机', 'Decrypted preview · not written locally')).fontSize(this.fs(13)).fontWeight(FontWeight.Medium).fontColor(this.p().success)
          Text(L(this.lang, this.preview.profiles.entries.length.toString() + ' 份配置', this.preview.profiles.entries.length.toString() + (this.preview.profiles.entries.length === 1 ? ' profile' : ' profiles')) + L(this.lang, ' · 创建于 ', ' · created ') + formatDateTime(this.preview.createdAt))
            .fontSize(this.fs(13)).fontColor(this.p().text).fontWeight(FontWeight.Medium)
          if (this.previewNames().length > 0) {
            Text(this.previewNames()).fontSize(this.fs(12)).fontColor(this.p().secondary).maxLines(2).textOverflow({ overflow: TextOverflow.Ellipsis })
          }
          Text(this.previewModeText()).fontSize(this.fs(12)).fontColor(this.p().secondary).lineHeight(this.fs(18))
        }.width('100%').padding(12).alignItems(HorizontalAlign.Start)
        .backgroundColor(this.p().surfaceAlt).border({ width: 1, color: this.p().border }).borderRadius(10)
        Text(L(this.lang, '选择恢复方式', 'Choose restore mode')).fontSize(this.fs(12)).fontWeight(FontWeight.Medium).fontColor(this.p().secondary)
        Flex({ wrap: FlexWrap.Wrap }) {
          ForEach(RESTORE_MODE_OPTIONS, (item: ChoiceOption): void => {
            this.restoreModeButton(item);
          }, (item: ChoiceOption): string => item.value)
        }.width('100%')
        Text(this.restoreModeHint()).fontSize(this.fs(12)).fontColor(this.restoreMode === 'replace' ? this.p().danger : this.p().secondary).lineHeight(this.fs(18))
        Button(this.backupBusy ? L(this.lang, '正在还原…', 'Restoring…') : (this.restoreMode === 'replace' ? L(this.lang, '替换恢复…', 'Replace and restore…') : L(this.lang, '合并恢复…', 'Merge and restore…'))).type(ButtonType.Normal).width('100%').height(40)
          .fontSize(this.fs(13)).fontWeight(FontWeight.Medium)
          .fontColor(this.canStartBackup() ? this.p().surface : this.p().muted)
          .backgroundColor(this.canStartBackup() ? (this.restoreMode === 'replace' ? this.p().danger : this.p().accent) : this.p().input)
          .border({ width: 1, color: this.canStartBackup() ? (this.restoreMode === 'replace' ? this.p().danger : this.p().accent) : this.p().border }).borderRadius(9)
          .enabled(this.canStartBackup()).opacity(this.canStartBackup() ? 1 : 0.6).stateEffect(true).focusable(true)
          .onClick((): void => { this.confirmRestore(); })
        Button(L(this.lang, '重新选择备份文件', 'Choose another backup')).type(ButtonType.Normal).width('100%').height(36)
          .fontSize(this.fs(12)).fontColor(this.p().secondary).backgroundColor(this.p().input)
          .border({ width: 1, color: this.p().border }).borderRadius(9)
          .enabled(!this.backupBusy).opacity(this.backupBusy ? 0.55 : 1).stateEffect(true).focusable(true)
          .onClick((): void => { void this.selectBackup(); })
      }
      if (this.restoreError.length > 0) {
        this.toneBox(this.restoreError, 'danger')
      }
      if (this.restoreNotice.length > 0) {
        this.toneBox(this.restoreNotice, this.restoreNoticeTone)
      }
      Text(L(this.lang, '离线门禁由备份服务与桌面核心共同检查：本地代理或 VPN 处于连接、切换或其他占用状态时拒绝还原。恢复后不会自动连接 VPN 或启动本地代理，也不会还原流量账本；若写入失败，将显示服务返回的真实错误。替换中途失败时服务会尝试写回原设置；若回滚也失败，将明确提示设置状态未确认，而不会显示恢复成功。', 'The offline gate is enforced by the backup service together with the desktop core: restore is rejected while a local proxy or VPN is connected, changing state or otherwise busy. Restore never auto-connects a VPN or local proxy and does not restore traffic ledgers. Real service errors are shown if writing fails. If a replacement fails midway the service tries to write back the original settings; if rollback also fails, it explicitly reports that the resulting state is unconfirmed and never claims success.'))
        .fontSize(this.fs(11)).fontColor(this.p().muted).lineHeight(this.fs(17))
    }.width('100%').alignItems(HorizontalAlign.Start)
  }

  @Builder
  private backupPane() {
    Column({ space: 16 }) {
      this.sectionIntro(
        L(this.lang, '使用系统文件选择器读写 .chbk，加解密与恢复均由备份服务完成。预览只读；确认前不会改动本机数据。', 'Uses the system file picker for .chbk files; the backup service performs encryption, decryption and restore. Preview is read-only; nothing local changes before confirmation.')
      )
      if (this.backupBusy) {
        Row({ space: 10 }) {
          LoadingProgress().width(18).height(18).color(this.p().accent)
          Text(L(this.lang, '备份操作进行中，完成前其他备份控件已禁用…', 'A backup operation is running. Other backup controls are disabled until it finishes…'))
            .fontSize(this.fs(12)).fontColor(this.p().secondary)
        }.width('100%').padding({ left: 11, right: 11, top: 8, bottom: 8 }).backgroundColor(this.p().accentSoft).borderRadius(9)
      }
      this.cardDivider()
      if (this.compact) {
        Column({ space: 16 }) {
          this.exportSection()
          this.cardDivider()
          this.restoreSection()
        }.width('100%').alignItems(HorizontalAlign.Start)
      } else {
        Row({ space: 0 }) {
          Column() { this.exportSection() }.layoutWeight(1).padding({ right: 22 })
          Column() { this.restoreSection() }.layoutWeight(1).padding({ left: 22 })
        }.width('100%').alignItems(VerticalAlign.Top)
      }
    }
    .width('100%').alignItems(HorizontalAlign.Start)
  }

  @Builder
  private usageRow(title: string, hint: string, value: string, detail: string) {
    Column({ space: 4 }) {
      Row({ space: 12 }) {
        Column({ space: 2 }) {
          Text(title).fontSize(this.fs(14)).fontWeight(FontWeight.Medium).fontColor(this.p().text)
          Text(hint).fontSize(this.fs(12)).fontColor(this.p().muted).lineHeight(this.fs(18))
        }.layoutWeight(1).alignItems(HorizontalAlign.Start)
        Text(value).fontSize(this.fs(17)).fontWeight(FontWeight.Bold).fontColor(this.p().text)
      }.width('100%').alignItems(VerticalAlign.Top)
      Text(detail).fontSize(this.fs(11)).fontColor(this.p().muted).lineHeight(this.fs(17)).width('100%')
    }.width('100%').alignItems(HorizontalAlign.Start)
  }

  @Builder
  private profileRow(profile: Profile) {
    Row({ space: 10 }) {
      Column({ space: 3 }) {
        Row({ space: 6 }) {
          Text(profile.name.length > 0 ? profile.name : profile.uid).fontSize(this.fs(13)).fontWeight(FontWeight.Medium)
            .fontColor(this.p().text).maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis }).layoutWeight(1)
          if (profile.uid === this.currentProfile) {
            Text(L(this.lang, '当前', 'Current')).fontSize(this.fs(10)).fontWeight(FontWeight.Medium)
              .fontColor(this.p().accent).backgroundColor(this.p().accentSoft).padding({ left: 6, right: 6, top: 2, bottom: 2 }).borderRadius(5)
          }
        }.width('100%').alignItems(VerticalAlign.Center)
        Text(this.profileTypeLabel(profile.type) + ' · ' + profile.uid).fontSize(this.fs(11)).fontColor(this.p().muted).maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
      }.layoutWeight(1).alignItems(HorizontalAlign.Start)
      Button(this.deletingUid === profile.uid ? L(this.lang, '删除中…', 'Deleting…') : L(this.lang, '删除', 'Delete')).type(ButtonType.Normal).height(30)
        .fontSize(this.fs(12)).fontWeight(FontWeight.Medium).fontColor(this.p().danger).backgroundColor(this.p().dangerSoft)
        .border({ width: 1, color: this.p().border }).borderRadius(8).padding({ left: 10, right: 10 })
        .enabled(this.canDeleteProfile() && this.deletingUid === '').opacity(this.deletingUid === profile.uid ? 0.6 : (this.canDeleteProfile() ? 1 : 0.45))
        .stateEffect(true).focusable(true).onClick((): void => { this.confirmDeleteProfile(profile); })
    }.width('100%').padding({ left: 12, right: 10, top: 8, bottom: 8 }).alignItems(VerticalAlign.Center)
  }

  @Builder
  private dataPane() {
    Column({ space: 16 }) {
      this.sectionIntro(
        L(this.lang, '占用由本应用真实目录遍历得出；配置数量来自本机配置仓库。清理只作用于明确声明的范围，不把未知占用显示为零。', 'Usage comes from real directory walks of this app; profile count comes from the local profile store. Cleanup is scoped explicitly and unknown usage is never shown as zero.')
      )
      this.cardDivider()
      Column({ space: 12 }) {
        this.usageRow(
          L(this.lang, '应用文件目录', 'App files directory'),
          L(this.lang, 'filesDir · 配置、会话与账本等持久数据', 'filesDir · persistent profiles, sessions, ledgers and related data'),
          this.usageValue(this.filesUsage), this.usageDetail(this.filesUsage, 'files')
        )
        this.cardDivider()
        this.usageRow(
          L(this.lang, '应用缓存目录', 'App cache directory'),
          L(this.lang, 'cacheDir · 可重新生成的临时缓存', 'cacheDir · regenerable temporary cache'),
          this.usageValue(this.cacheUsage), this.usageDetail(this.cacheUsage, 'cache')
        )
      }.width('100%').padding(14).alignItems(HorizontalAlign.Start).backgroundColor(this.p().surfaceAlt).border({ width: 1, color: this.p().border }).borderRadius(11)
      if (this.dataError.length > 0) {
        this.toneBox(L(this.lang, '目录测量未完全成功：', 'Directory measurement was incomplete: ') + this.dataError, 'danger')
      }
      Column({ space: 8 }) {
        Row({ space: 12 }) {
          Column({ space: 3 }) {
            Row({ space: 7 }) {
              Text(L(this.lang, '本机配置', 'Local profiles')).fontSize(this.fs(14)).fontWeight(FontWeight.Medium).fontColor(this.p().text)
              DesktopHelpTip({ message: L(this.lang, '由配置仓库读取；逐项删除属于真实删除操作，不会直接删除底层文件。', 'Read from the profile store. Deleting one entry is a real delete operation and never unlinks store files directly.'), title: L(this.lang, '本机配置管理', 'Local profile management'), lang: this.lang, dark: this.dark, fontScale: this.fontScale })
            }.alignItems(VerticalAlign.Center)
          }.layoutWeight(1).alignItems(HorizontalAlign.Start)
          Text(this.profileCountText()).fontSize(this.fs(17)).fontWeight(FontWeight.Bold).fontColor(this.p().text)
        }.width('100%').alignItems(VerticalAlign.Top)
        if (this.profilesError.length > 0) {
          this.toneBox(L(this.lang, '配置列表读取失败：', 'Could not read profiles: ') + this.profilesError, 'danger')
        }
        Flex({ wrap: FlexWrap.Wrap }) {
          Button(this.showProfileList ? L(this.lang, '收起配置明细', 'Hide profile details') : L(this.lang, '查看配置明细', 'View profile details')).type(ButtonType.Normal).height(32)
            .fontSize(this.fs(12)).fontWeight(FontWeight.Medium).fontColor(this.p().accent).backgroundColor(this.p().accentSoft)
            .border({ width: 1, color: this.p().border }).borderRadius(8).padding({ left: 11, right: 11 }).margin({ right: 8, bottom: 6 })
            .enabled(this.profilesLoaded && this.deletingUid === '' && !this.backupBusy).opacity(this.profilesLoaded && this.deletingUid === '' && !this.backupBusy ? 1 : 0.5)
            .stateEffect(true).focusable(true).onClick((): void => { this.showProfileList = !this.showProfileList; })
        }.width('100%')
        if (this.showProfileList && this.profilesLoaded) {
          if (this.profiles.length === 0) {
            Row() {
              Text(L(this.lang, '当前没有本机配置。可通过配置页导入或创建，或从备份还原。', 'There are no local profiles. Import or create one on the Profiles page, or restore a backup.'))
                .fontSize(this.fs(12)).fontColor(this.p().muted).lineHeight(this.fs(18))
            }.width('100%').padding(14).backgroundColor(this.p().surfaceAlt).borderRadius(10)
          } else {
            Column() {
              ForEach(this.profiles, (profile: Profile): void => {
                this.profileRow(profile);
              }, (profile: Profile): string => profile.uid)
            }.width('100%').backgroundColor(this.p().surfaceAlt).border({ width: 1, color: this.p().border }).borderRadius(10)
          }
        }
      }.width('100%').alignItems(HorizontalAlign.Start)
      this.cardDivider()
      Text(L(this.lang, '维护操作', 'Maintenance')).fontSize(this.fs(14)).fontWeight(FontWeight.Medium).fontColor(this.p().text)
      Flex({ wrap: FlexWrap.Wrap }) {
        Button(this.dataLoading ? L(this.lang, '正在测量…', 'Measuring…') : L(this.lang, '重新测量', 'Measure again')).type(ButtonType.Normal).height(36)
          .fontSize(this.fs(12)).fontWeight(FontWeight.Medium).fontColor(this.p().secondary).backgroundColor(this.p().input)
          .border({ width: 1, color: this.p().border }).borderRadius(9).padding({ left: 12, right: 12 }).margin({ right: 8, bottom: 6 })
          .enabled(!this.dataLoading && !this.cacheBusy).opacity(!this.dataLoading && !this.cacheBusy ? 1 : 0.5)
          .stateEffect(true).focusable(true).onClick((): void => { void this.refreshData(); })
        Button(this.cacheBusy ? L(this.lang, '正在清理缓存…', 'Clearing cache…') : L(this.lang, '清理应用缓存', 'Clear app cache')).type(ButtonType.Normal).height(36)
          .fontSize(this.fs(12)).fontWeight(FontWeight.Medium).fontColor(this.p().warning).backgroundColor(this.p().warningSoft)
          .border({ width: 1, color: this.p().border }).borderRadius(9).padding({ left: 12, right: 12 }).margin({ right: 8, bottom: 6 })
          .enabled(!this.cacheBusy && !this.dataLoading).opacity(!this.cacheBusy && !this.dataLoading ? 1 : 0.5)
          .stateEffect(true).focusable(true).onClick((): void => { this.confirmClearCache(); })
        Button(this.prefsBusy ? L(this.lang, '正在重置偏好…', 'Resetting preferences…') : L(this.lang, '恢复默认桌面偏好', 'Reset desktop preferences')).type(ButtonType.Normal).height(36)
          .fontSize(this.fs(12)).fontWeight(FontWeight.Medium).fontColor(this.p().secondary).backgroundColor(this.p().input)
          .border({ width: 1, color: this.p().border }).borderRadius(9).padding({ left: 12, right: 12 }).margin({ right: 8, bottom: 6 })
          .enabled(!this.prefsBusy).opacity(this.prefsBusy ? 0.5 : 1).stateEffect(true).focusable(true)
          .onClick((): void => { void this.resetPreferences(); })
      }.width('100%')
      Row({ space: 7 }) {
        Text(L(this.lang, '清理范围', 'Cleanup scope')).fontSize(this.fs(12)).fontColor(this.p().muted)
        DesktopHelpTip({ message: L(this.lang, '清理缓存仅清空 cacheDir 的子项，保留根目录；不会删除 filesDir 中的配置或用户数据。恢复默认桌面偏好只重置主题、语言、字号、布局与日志偏好，不清除配置、缓存或流量账本。删除本机配置仅在展开明细后逐项确认，应用内不提供一键清空全部配置。', 'Cache cleanup clears only children of cacheDir and keeps the root; it does not delete profiles or user data in filesDir. Resetting desktop preferences only restores theme, language, text size, density and log preferences; profiles, cache and traffic ledgers stay. Local profiles can only be deleted individually after expanding details; there is no clear-all-profiles action.'), title: L(this.lang, '本地数据清理范围', 'Local data cleanup scope'), lang: this.lang, dark: this.dark, fontScale: this.fontScale })
      }.alignItems(VerticalAlign.Center)
      if (this.cacheError.length > 0) {
        this.toneBox(this.cacheError, 'danger')
      }
      if (this.cacheNotice.length > 0) {
        this.toneBox(this.cacheNotice, 'success')
      }
      if (this.prefsError.length > 0) {
        this.toneBox(this.prefsError, 'danger')
      }
      if (this.prefsNotice.length > 0) {
        this.toneBox(this.prefsNotice, 'success')
      }
    }
    .width('100%').alignItems(HorizontalAlign.Start)
  }

  private makeSheetMaterial(): SystemUiMaterial | undefined {
    if (deviceInfo.apiAvailable('26.0.0')) {
      try {
        if (uiMaterial.isImmersiveMaterialSupported()) {
          return new uiMaterial.ImmersiveMaterial({
            style: uiMaterial.ImmersiveStyle.THICK,
            applyShadow: true
          });
        }
      } catch (_) {}
    }
    return undefined;
  }

  private managementTitle(): string {
    if (this.section === 'about') return L(this.lang, '关于 ClashH', 'About ClashH');
    if (this.section === 'privacy') return L(this.lang, '隐私政策', 'Privacy policy');
    if (this.section === 'network') return L(this.lang, '网络与内核', 'Network & core');
    if (this.section === 'platform') return L(this.lang, '电脑端增强', 'Desktop enhancements');
    if (this.section === 'backup') return L(this.lang, '备份与还原', 'Backup & restore');
    if (this.section === 'data') return L(this.lang, '数据管理', 'Data & storage');
    return L(this.lang, '设置', 'Settings');
  }

  @Builder private networkSheetFooter() {
    Column({ space: 8 }) {
      if (this.netError.length > 0) this.toneBox(this.netError, 'danger')
      if (this.netSuccess.length > 0) this.toneBox(this.netSuccess, 'success')
      Divider().color(this.p().border)
      Row({ space: 10 }) {
        Blank()
        Button(L(this.lang, '取消', 'Cancel')).type(ButtonType.Normal)
          .height(Math.max(36, this.fs(14) + 20)).fontSize(this.fs(13))
          .fontColor(this.p().text).backgroundColor(this.p().input).borderRadius(8)
          .padding({ left: 20, right: 20 }).enabled(!this.netSaving)
          .onClick(() => { this.closeSection(); })
        Button(this.netSaving ? L(this.lang, '正在应用…', 'Applying…') : L(this.lang, '应用', 'Apply'))
          .type(ButtonType.Normal).height(Math.max(36, this.fs(14) + 20)).fontSize(this.fs(13)).fontWeight(FontWeight.Medium)
          .fontColor(this.canApplyNetwork() ? '#FFFFFF' : this.p().muted)
          .backgroundColor(this.canApplyNetwork() ? this.p().accent : this.p().input)
          .borderRadius(8).padding({ left: 20, right: 20 }).enabled(this.canApplyNetwork())
          .onClick((): void => { void this.applyNetwork(); })
      }.width('100%').alignItems(VerticalAlign.Center)
    }.width('100%').padding({ left: 20, right: 20, top: 4, bottom: 16 }).alignItems(HorizontalAlign.Start)
  }

  private async openPublicLink(url: string): Promise<void> {
    try { await this.context.openLink(url, { appLinkingOnly: false }); }
    catch (_) { showClashToast(this.getUIContext(), L(this.lang, '无法打开链接', 'Could not open link')); }
  }

  @Builder private aboutLink(label: string, url: string) {
    Row({ space: 8 }) {
      Text(label).fontColor(this.p().text).fontSize(this.fs(14)).layoutWeight(1)
      SymbolGlyph($r('sys.symbol.chevron_right')).fontSize(this.fs(15)).fontColor([this.p().secondary])
    }.width('100%').constraintSize({ minHeight: 44 }).alignItems(VerticalAlign.Center)
      .onClick(() => { void this.openPublicLink(url); }).accessibilityText(label)
  }

  @Builder private aboutPane() {
    Column({ space: 12 }) {
      Row({ space: 12 }) {
        Image($r('app.media.clashh_logo')).width(54).height(54).objectFit(ImageFit.Contain)
        Column({ space: 4 }) {
          Text('ClashH').fontSize(this.fs(20)).fontWeight(FontWeight.Bold).fontColor(this.p().text)
          Text(this.appVersion || L(this.lang, '未知版本', 'Unknown version')).fontSize(this.fs(13)).fontColor(this.p().secondary)
        }.alignItems(HorizontalAlign.Start).layoutWeight(1)
      }.width('100%')
      Text(L(this.lang, '基于 mihomo 的独立开源网络代理客户端，不提供代理服务器或订阅服务。', 'An independent open-source proxy client based on mihomo. It does not provide proxy servers or subscriptions.'))
        .fontSize(this.fs(13)).fontColor(this.p().secondary).width('100%')
      this.summaryLine(L(this.lang, '开源许可证', 'License'), 'GPL-3.0')
      this.summaryLine(L(this.lang, '开发者', 'Developer'), 'LanceC417')
      this.aboutLink(L(this.lang, '源代码', 'Source code'), 'https://github.com/LanceC417/clashh')
      this.aboutLink(L(this.lang, '开源许可与声明', 'Open-source notices'), 'https://github.com/LanceC417/clashh/blob/main/NOTICE.md')
      this.aboutLink(L(this.lang, '版本记录', 'Release notes'), 'https://github.com/LanceC417/clashh/tree/main/docs/release-notes')
    }.width('100%').alignItems(HorizontalAlign.Start)
  }

  @Builder private managementSheet() {
    Column({ space: 0 }) {
      if (this.section === 'privacy') {
        PrivacyPolicyView({ consent: false, embedded: true, localeOverride: this.lang })
      } else {
      Scroll() {
        Column() {
          if (this.section === 'network') this.networkPane()
          else if (this.section === 'platform') DesktopPlatformControls({ lang: this.lang, dark: this.dark, fontScale: this.fontScale, compact: this.compact, embeddedInSheet: true })
          else if (this.section === 'backup') this.backupPane()
          else if (this.section === 'data') this.dataPane()
          else if (this.section === 'about') this.aboutPane()
        }.width('100%').padding({ left: 20, right: 20, top: 6, bottom: 16 })
      }.width('100%').layoutWeight(1).align(Alignment.Top).scrollBar(BarState.Auto).edgeEffect(EdgeEffect.Spring)
      if (this.section === 'network') this.networkSheetFooter()
      }
    }.width('100%').height('100%')
  }

  build() {
    Scroll() {
      Column({ space: 14 }) {
        this.pageHeader()
        if (this.compact) {
          Column({ space: 14 }) {
            this.appearancePane()
            this.networkSummary()
            this.platformSummary()
            this.backupDataSummary()
          }.width('100%')
        } else {
          Row({ space: 14 }) {
            Column() { this.appearancePane() }.layoutWeight(1)
            Column() { this.networkSummary() }.layoutWeight(1)
          }.width('100%').alignItems(VerticalAlign.Top)
          Row({ space: 14 }) {
            Column() { this.platformSummary() }.layoutWeight(1)
            Column() { this.backupDataSummary() }.layoutWeight(1)
          }.width('100%').alignItems(VerticalAlign.Top)
        }
        Row({ space: 10 }) {
          Text(this.appVersion).fontColor(this.p().muted).fontSize(this.fs(12))
          Blank()
          this.shortAction(L(this.lang, '关于', 'About'), (): void => { this.switchSection('about'); })
          this.shortAction(L(this.lang, '隐私政策', 'Privacy policy'), (): void => { this.switchSection('privacy'); })
        }.width('100%').alignItems(VerticalAlign.Center)
      }.width('100%').padding({ left: this.compact ? 18 : 26, right: this.compact ? 18 : 26, top: 20, bottom: 28 })
        .constraintSize({ maxWidth: 1680 }).alignItems(HorizontalAlign.Start)
    }.width('100%').height('100%').align(Alignment.Top).scrollBar(BarState.Auto).edgeEffect(EdgeEffect.Spring)
      .backgroundColor(this.p().bg)
      .bindSheet(this.section.length > 0, this.managementSheet(), {
        preferType: SheetType.CENTER, width: 720, height: 680, dragBar: false, showClose: true,
        title: { title: this.managementTitle() },
        maskColor: '#22000000',
        systemMaterial: this.nativeSheetMaterial,
        backgroundColor: this.nativeSheetMaterial === undefined ? this.p().surface : undefined,
        onWillDismiss: (action: DismissSheetAction): void => {
          if (!this.backupBusy && !this.netSaving && !this.cacheBusy && !this.prefsBusy && this.deletingUid.length === 0) { this.closeSection(); action.dismiss(); }
        }
      })
  }
}
