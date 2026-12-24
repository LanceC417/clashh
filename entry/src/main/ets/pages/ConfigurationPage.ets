import { DESKTOP_DEVICE, desktopActivate } from '../common/DesktopDevice';
import { showClashToast, showClashDialog } from '../common/ClashPopup';
// ConfigurationPage：配置页
// 功能：订阅列表、扫码/链接/文件导入、新建、启用/更新/删除

import { immersiveDestinationTitle, immersiveRootTitle, observeDestinationVisibility, ROOT_TITLE_HEIGHT } from '../common/ImmersiveDestinationTitle';
import { ClashClient, I18n, Profile, ProfileType } from 'proxy_core';
import { SymbolGlyphModifier, uiMaterial } from '@kit.ArkUI';
import { BusinessError, deviceInfo } from '@kit.BasicServicesKit';
import { scanBarcode, scanCore } from '@kit.ScanKit';
import { picker } from '@kit.CoreFileKit';
import { common } from '@kit.AbilityKit';
import { ProfileRepository, ProfileStoreData, ProfilePresentationData } from '../service/ProfileRepository';
import { VpnControlService, VpnStopResult } from '../service/VpnControlService';
import { inspectSubscriptionUrl, isHttpSubscription, normalizeProfileInput, shouldRestoreCurrentProfile } from '../service/ProfileInput';
import { isShareLinkPayload, ShareLinkConvertError } from '../service/ShareLinkParser';
import { isProfileRestoreInProgress } from '../service/BackupRestoreGate';
import { canAutomaticallyCheck, subscriptionRowKey, sortProfilesForPresentation } from '../service/SubscriptionPresentation';
import { ensureCoreProfile } from '../service/CoreSession';
import { refreshAllCards } from '../service/CardStateStore';
import { tryAcquireProfileLease, releaseProfileLease } from '../service/ProfileOperationLease';
import { EdgeToEdgeScroll, ScrollInsets } from '../common/EdgeToEdgeScroll';
import { isWidePhoneBreakpoint } from '../common/breakpoint/BreakPointSystem2D';


// 编辑、更新与置顶采用 API 26 原生交互材质；删除保留明确红色，不以半透明冲淡风险。
function profileSwipeMaterial(danger: boolean): SystemUiMaterial | undefined {
  if (danger) return undefined;
  if (deviceInfo.apiAvailable('26.0.0')) {
    try {
      if (uiMaterial.isImmersiveMaterialSupported()) {
        return new uiMaterial.ImmersiveMaterial({ style: uiMaterial.ImmersiveStyle.ULTRA_THIN,
          interactive: true, lightEffect: {} });
      }
    } catch (_) { /* 无材质能力时保留原生按钮，不叠加模拟光感。 */ }
  }
  return undefined;
}

@Component
export struct ConfigurationPage {
  private configurationTitle: NavigationTitleOptions = immersiveRootTitle();
  private readonly fileImportIcon: SymbolGlyphModifier =
    new SymbolGlyphModifier($r('sys.symbol.doc_text_badge_arrow_up'));
  private readonly qrImportIcon: SymbolGlyphModifier = new SymbolGlyphModifier($r('sys.symbol.qrcode'));
  private readonly saveIcon: SymbolGlyphModifier = new SymbolGlyphModifier($r('sys.symbol.checkmark'));
  private destinationTitle: NavigationTitleOptions = immersiveDestinationTitle();
  @StorageLink('currentWidthBreakpoint') widthBp: number = 1;
  @Prop @Watch('onActiveChanged') active: boolean = false;
  @State private scrollInsets: ScrollInsets = { top: 0, bottom: 0 };
  private readonly edgeToEdge = new EdgeToEdgeScroll((insets: ScrollInsets): void => { this.scrollInsets = insets; });
  @Prop dockClearance: number = 0;
  private readonly profileScroller: ListScroller = new ListScroller();
  @State private pinChanging: boolean = false;
  private swipeBusy: boolean = false;
  private client: ClashClient = ClashClient.getInstance();
  private pathStack: NavPathStack = new NavPathStack();
  onDestinationVisibilityChanged: (visible: boolean) => void = () => {};
  @StorageLink('ClashH.profileChangeEpoch') @Watch('onProfileChanged') profileChangeEpoch: number = 0;
  @StorageLink('ClashH.appForeground') @Watch('onForegroundChanged') appForeground: boolean = true;
  @State automaticChanging: boolean = false;
  @State rescueUids: string[] = [];
  @State cleanupUids: string[] = [];
  @State cleaningUid: string = '';
  @State recoveringUid: string = '';
  private refreshEpoch: number = 0;
  private pageAlive: boolean = false;
  @State profiles: Profile[] = [];
  @State currentUid: string = '';
  @State urlInput: string = '';
  @State loading: boolean = false;
  @State editingUid: string = '';
  @State editingName: string = '';
  @State editingUrl: string = '';
  @State editingDesc: string = '';
  @State savingMetadata: boolean = false;
  @State loadError: string = '';
  private repository: ProfileRepository | null = null;

  aboutToAppear(): void {
    this.pageAlive = true;
    observeDestinationVisibility(this.pathStack, this.onDestinationVisibilityChanged);
    this.refresh();
  }

  aboutToDisappear(): void {
    this.pageAlive = false;
    ++this.refreshEpoch;
  }

  onActiveChanged(): void {
    ++this.refreshEpoch;
    if (this.active && this.appForeground) void this.refresh();
  }

  onForegroundChanged(): void {
    ++this.refreshEpoch;
    if (this.pageAlive && this.active && this.appForeground) void this.refresh();
  }

  onProfileChanged(): void {
    if (this.pageAlive && this.active && this.appForeground) void this.refresh();
  }

  async refresh(): Promise<void> {
    const epoch = ++this.refreshEpoch;
    try {
      const repository = this.getRepository();
      const presentation: ProfilePresentationData = await repository.listForPresentation();
      const data: ProfileStoreData = presentation.store;
      if (!this.pageAlive || epoch !== this.refreshEpoch) return;
      this.profiles = data.profiles;
      this.rescueUids = presentation.rescueUids;
      this.cleanupUids = presentation.cleanupUids;
      this.currentUid = data.current;
      this.loadError = '';
      // 索引损坏后从备份/配置文件恢复时提示一次，避免用户以为配置被清空。
      const warning = repository.takeIndexWarning();
      if (warning.length > 0) {
        this.toast(warning);
      }
    } catch (e) {
      if (!this.pageAlive || epoch !== this.refreshEpoch) return;
      // 只记录错误类型，不记录订阅地址等私密端点。
      console.error('[ConfigurationPage] 读取配置失败: ' + (e as Error).message);
      this.loadError = (e as Error).message;
    }
  }

  // 当前选中的订阅与置顶独立：右滑只改排序，不启用配置。
  sortedProfiles(): Profile[] {
    return sortProfilesForPresentation(this.profiles, this.currentUid);
  }

  /** 解析扫描结果：兼容订阅地址与 ss/vmess/vless/trojan/hysteria/tuic/anytls 分享链接 */
  parseScanResult(rawValue: string): string {
    return normalizeProfileInput(rawValue);
  }

  /** 扫码导入（调用 @kit.ScanKit） */
  async scanQR(): Promise<void> {
    try {
      // Default Scan Kit UI uses system-scoped camera access. No app CAMERA permission.
      if (!canIUse('SystemCapability.Multimedia.Scan.Core')) {
        this.toast(I18n.t('config_scan_unsupported'));
        return;
      }
      const options: scanBarcode.ScanOptions = {
        scanTypes: [scanCore.ScanType.QR_CODE],
        enableMultiMode: true,
        enableAlbum: true
      };
      const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
      if (canIUse('SystemCapability.Multimedia.Scan.ScanBarcode')) {
        if (deviceInfo.apiAvailable('26.0.0') && !scanCore.isDefaultScanSupported()) {
          this.toast(I18n.t('config_scan_unsupported'));
          return;
        }
        const result = await scanBarcode.startScanForResult(ctx, options);
        // Only consume decoded text; no raw camera frame or selected image is stored by ClashH.
        const url = this.parseScanResult(result.originalValue);
        if (url) {
          this.urlInput = url;
          this.toast(I18n.t('config_scan_recognized'));
        } else {
          this.toast(I18n.t('config_scan_invalid'));
        }
      } else {
        this.toast(I18n.t('config_scan_unsupported'));
      }
    } catch (e) {
      const err = e as BusinessError;
      this.toast(I18n.t('config_scan_failed', err.message));
    }
  }

  /** 从链接导入：HTTPS 走订阅下载，节点分享链接在本地转成 Clash 配置 */
  async importFromUrl(): Promise<void> {
    if (this.loading) return;
    const value = normalizeProfileInput(this.urlInput);
    if (!value) {
      this.toast(I18n.t('config_enter_link'));
      return;
    }
    const subscription = isHttpSubscription(value);
    if (!subscription && !isShareLinkPayload(value)) {
      this.toast(I18n.t('config_unrecognized_link'));
      return;
    }
    let allowInsecureHttp = false;
    if (subscription) {
      const urlInfo = inspectSubscriptionUrl(value);
      if (!urlInfo.valid) {
        if (!urlInfo.secure && urlInfo.host.length > 0) {
          // http 只在用户明确确认风险后才放行，不做静默降级。
          const riskConfirmed = await this.confirm(I18n.t('config_http_risk_import'));
          if (!riskConfirmed) {
            this.toast(I18n.t('config_import_cancelled'));
            return;
          }
          allowInsecureHttp = true;
        } else {
          this.toast(urlInfo.reason);
          return;
        }
      }
    }
    this.loading = true;
    try {
      const repository = this.getRepository();
      const profile = subscription
        ? await repository.importFromUrl(value, allowInsecureHttp)
        : await repository.importFromShareLinks(value);
      // 发布已落盘的配置变化，让首页立即丢弃旧配置的连接错误。
      this.profileChangeEpoch += 1;
      await this.activateProfile(profile.uid, I18n.t('config_import_enabled', profile.name));
      this.urlInput = '';
    } catch (e) {
      this.showImportFailure(e as Error);
    } finally {
      this.loading = false;
      await this.refresh();
    }
  }

  async importFromFile(): Promise<void> {
    try {
      const documentPicker = new picker.DocumentViewPicker();
      const result = await documentPicker.select({ maxSelectNumber: 1 });
      if (result.length > 0) {
        const profile = await this.getRepository().importFromFile(result[0]);
        this.profileChangeEpoch += 1;
        await this.activateProfile(profile.uid, I18n.t('config_import_enabled', profile.name));
        await this.refresh();
      }
    } catch (e) {
      this.showImportFailure(e as Error);
    }
  }

  async useProfile(uid: string): Promise<void> {
    if (uid === this.currentUid) return; // 重复点击当前卡片不重载内核。
    if (this.recoveringUid.length > 0 || this.hasRescue(uid)) {
      this.toast(I18n.t('subscription_rescue_hint')); return;
    }
    await this.activateProfile(uid, I18n.t('config_enabled'));
  }

  /**
   * 启用/切换配置：必须等内核 Load 成功后才把 current 持久化。
   * 失败时把索引 current 复原为原配置并尽力让内核重新加载原配置；
   * 新导入的配置本体已经保存，不会因为启用失败而丢失。
   */
  private async activateProfile(uid: string, successMessage: string): Promise<void> {
    if (isProfileRestoreInProgress()) { this.toast(I18n.t('backup_requires_offline')); return; }
    const repository = this.getRepository();
    const context = this.getUIContext().getHostContext() as common.UIAbilityContext;
    const lease = tryAcquireProfileLease();
    if (lease === 0) { this.toast(I18n.t('subscription_operation_busy')); return; }
    let previousUid = '';
    let loadAttempted = false;
    try {
      // 租约覆盖读取实际当前配置、内核加载、提交选择及失败回滚。
      const presentation = await repository.listForPresentation();
      previousUid = presentation.store.current;
      if (!presentation.store.profiles.some((item: Profile) => item.uid === uid)) {
        throw new Error(I18n.t('profile_repo_not_found'));
      }
      if (presentation.rescueUids.includes(uid)) throw new Error(I18n.t('subscription_rescue_required'));
      loadAttempted = true;
      this.client = await ensureCoreProfile(context, uid, true, false, lease);
      await repository.setCurrent(uid, lease);
      this.profileChangeEpoch += 1;
      this.currentUid = uid;
      this.toast(successMessage);
    } catch (e) {
      const message = (e as Error).message;
      const hadPrevious = loadAttempted && shouldRestoreCurrentProfile(previousUid, uid);
      let previousRestored = false;
      if (hadPrevious) {
        try {
          await repository.setCurrent(previousUid, lease);
          this.client = await ensureCoreProfile(context, previousUid, true, false, lease);
          this.currentUid = previousUid;
          previousRestored = true;
        } catch (_) {
          // 保持真实仓库选择，不对未经确认的回滚显示成功。
        }
      }
      this.showActivationFailure(message, previousRestored);
    } finally {
      releaseProfileLease(lease);
      // 只有内核加载、索引提交或回滚都已结束，才从真实仓库刷新两种尺寸的桌面卡片。
      if (loadAttempted) void refreshAllCards(context, false);
      await this.refresh();
    }
  }

  /** 分享链接批量导入失败时，逐条列出每一行的失败原因（对话框可滚动，不丢弃明细）。 */
  private describeImportFailure(error: Error): string {
    if (error instanceof ShareLinkConvertError && error.errors.length > 0) {
      const lines: string[] = [];
      for (let i = 0; i < error.errors.length; i++) {
        const item = error.errors[i];
        const scheme = item.scheme.length > 0 ? item.scheme : I18n.t('config_unknown_scheme');
        const prefix = item.line > 0 ? I18n.t('config_line_prefix', item.line, scheme) : '';
        lines.push(prefix + item.reason);
      }
      return I18n.t('config_import_share_errors', error.errors.length) + lines.join('\n');
    }
    return error.message.length > 0 ? error.message : I18n.t('config_unknown_error');
  }

  /** 导入失败用对话框展示完整原因（含逐条分享链接错误），toast 放不下多行文本。 */
  private showImportFailure(error: Error): void {
    const message = this.describeImportFailure(error);
    console.error('[ConfigurationPage] 导入失败: ' + message);
    try {
      showClashDialog(this.getUIContext(), {
        title: I18n.t('config_import_failed_title'),
        message: message,
        buttons: [{ text: I18n.t('config_got_it'), color: '#E84026' }]
      }).catch(() => {});
    } catch (dialogError) {
      this.toast(I18n.t('config_import_failed_toast', message));
    }
  }

  private showActivationFailure(message: string, hadPrevious: boolean): void {
    const hint = hadPrevious ? I18n.t('config_activation_kept_previous') : I18n.t('config_activation_saved');
    try {
      showClashDialog(this.getUIContext(), {
        title: I18n.t('config_activation_failed_title'),
        message: message + '\n' + hint,
        buttons: [{ text: I18n.t('config_got_it'), color: '#E84026' }]
      }).catch(() => {});
    } catch (dialogError) {
      this.toast(I18n.t('config_activation_failed_toast', message));
    }
  }

  async updateProfile(profile: Profile): Promise<void> {
    if (this.cleaningUid.length > 0 || this.hasCleanup(profile.uid)) {
      this.toast(I18n.t('subscription_cleanup_pending')); return;
    }
    if (this.recoveringUid.length > 0 || this.hasRescue(profile.uid)) {
      this.toast(I18n.t('subscription_rescue_hint')); return;
    }
    let allowInsecureHttp = false;
    const profileUrl = profile.url;
    if (profile.type === ProfileType.Remote && profileUrl !== undefined) {
      const urlInfo = inspectSubscriptionUrl(profileUrl);
      if (!urlInfo.valid) {
        if (!urlInfo.secure && urlInfo.host.length > 0) {
          const riskConfirmed = await this.confirm(I18n.t('config_http_risk_update'));
          if (!riskConfirmed) {
            this.toast(I18n.t('config_update_cancelled'));
            return;
          }
          allowInsecureHttp = true;
        } else {
          this.toast(urlInfo.reason);
          return;
        }
      }
    }
    try {
      await this.getRepository().update(profile, allowInsecureHttp);
    } catch (e) {
      console.error('[ConfigurationPage] 更新订阅失败:', (e as Error).message);
      this.toast(I18n.t('config_update_failed', (e as Error).message));
      await this.refresh();
      return;
    }
    await this.refresh();
    this.toast(I18n.t(this.hasCleanup(profile.uid) ? 'subscription_cleanup_pending' : 'config_updated'));
  }

  hasRescue(uid: string): boolean {
    return this.rescueUids.includes(uid);
  }

  hasCleanup(uid: string): boolean {
    return this.cleanupUids.includes(uid);
  }

  async cleanupProfile(profile: Profile): Promise<void> {
    if (this.cleaningUid.length > 0 || this.recoveringUid.length > 0) return;
    this.cleaningUid = profile.uid;
    try {
      const confirmed = await this.confirm(I18n.t('subscription_cleanup_confirm'));
      if (!confirmed) return;
      await this.getRepository().cleanupLastGood(profile.uid);
      this.toast(I18n.t('subscription_cleanup_success'));
    } catch (error) {
      this.toast(I18n.t('subscription_cleanup_action_failed', (error as Error).message));
    } finally {
      await this.refresh();
      this.cleaningUid = '';
    }
  }

  async restoreProfile(profile: Profile): Promise<void> {
    if (this.recoveringUid.length > 0) return;
    this.recoveringUid = profile.uid;
    try {
      const confirmed = await this.confirm(I18n.t('subscription_rescue_confirm'));
      if (!confirmed) return;
      await this.getRepository().recoverLastGood(profile.uid);
      this.toast(I18n.t('subscription_rescue_success'));
    } catch (error) {
      this.toast(I18n.t('subscription_rescue_action_failed', (error as Error).message));
    } finally {
      // 以文件系统实际状态重读，绝不因一次异常就隐藏仍保留的救援入口。
      await this.refresh();
      this.recoveringUid = '';
    }
  }

  async toggleAutomatic(profile: Profile): Promise<void> {
    if (this.automaticChanging || this.recoveringUid.length > 0) return;
    if (!canAutomaticallyCheck(profile)) {
      this.toast(I18n.t('subscription_auto_https_only'));
      return;
    }
    this.automaticChanging = true;
    try {
      const repository = this.getRepository();
      const data = await repository.list();
      const current = data.profiles.find((item: Profile) => item.uid === profile.uid);
      if (!current) throw new Error(I18n.t('profile_repo_not_found'));
      if (!canAutomaticallyCheck(current)) throw new Error(I18n.t('subscription_auto_https_only'));
      await repository.setAutomatic(current.uid, current.autoUpdate !== true);
    } catch (error) { this.toast((error as Error).message); }
    finally {
      await this.refresh();
      this.automaticChanging = false;
    }
  }

  subscriptionText(profile: Profile): string {
    const info = profile.extra;
    if (!info) return I18n.t('subscription_quota_unknown');
    const remaining = info.total > 0
      ? (Math.max(0, info.total - info.upload - info.download) / (1024 * 1024 * 1024)).toFixed(2) + ' GiB'
      : I18n.t('common_unknown');
    const expires = info.expire > 0 ? new Date(info.expire * 1000).toLocaleDateString() : I18n.t('common_unknown');
    return I18n.t('subscription_quota', remaining, expires);
  }

  checkText(profile: Profile): string {
    const at = profile.lastCheckAt ? new Date(profile.lastCheckAt).toLocaleString() : I18n.t('common_unknown');
    return I18n.t('subscription_last_check', at,
      I18n.t('subscription_result_' + (profile.lastCheckResult ?? 'never').replace('-', '_')));
  }

  async deleteProfile(profile: Profile): Promise<void> {
    if (this.recoveringUid.length > 0 || this.hasRescue(profile.uid)) {
      this.toast(I18n.t('subscription_rescue_hint')); return;
    }
    const confirmed = await this.confirm(I18n.t('config_delete_confirm', profile.name));
    if (!confirmed) return;
    try {
      if (profile.uid === this.currentUid) {
        // 删除当前配置前必须先停止 VPN，否则内核会继续使用已删除的 YAML。
        const context = this.getUIContext().getHostContext() as common.UIAbilityContext;
        let result: VpnStopResult;
        try {
          result = await VpnControlService.stop(context);
        } catch (error) {
          this.toast(I18n.t('config_stop_vpn_failed', (error as Error).message));
          return;
        }
        result.warnings.forEach((warning: string) => this.toast(warning));
        if (!result.confirmed) {
          this.toast(I18n.t('config_vpn_not_confirmed'));
          return;
        }
      }
      await this.getRepository().delete(profile);
      this.profileChangeEpoch += 1;
      await this.refresh();
      this.toast(I18n.t('config_deleted'));
    } catch (error) {
      this.toast(I18n.t('config_delete_failed', (error as Error).message));
    }
  }

  openProfile(profile: Profile): void {
    // 列表项的 p 是渲染时捕获的旧对象，改名后可能仍是旧值；
    // 一律以 this.profiles 里的最新数据为准，避免详情页回填旧名称。
    const latest = this.profiles.find((item: Profile) => item.uid === profile.uid) ?? profile;
    this.editingUid = latest.uid;
    this.editingName = latest.name;
    this.editingUrl = latest.url ?? '';
    this.editingDesc = latest.desc ?? '';
    this.pathStack.pushPathByName('profile-detail', null);
  }

  editingProfile(): Profile | undefined {
    return this.profiles.find((profile: Profile) => profile.uid === this.editingUid);
  }

  async saveProfileMetadata(): Promise<void> {
    if (this.savingMetadata) return;
    let allowInsecureHttp = false;
    const editing = this.editingProfile();
    if (editing !== undefined && editing.type === ProfileType.Remote) {
      const urlInfo = inspectSubscriptionUrl(this.editingUrl);
      if (!urlInfo.valid) {
        if (!urlInfo.secure && urlInfo.host.length > 0) {
          const riskConfirmed = await this.confirm(I18n.t('config_http_risk_import'));
          if (!riskConfirmed) {
            this.toast(I18n.t('config_edit_cancelled'));
            return;
          }
          allowInsecureHttp = true;
        } else {
          this.toast(urlInfo.reason);
          return;
        }
      }
    }
    this.savingMetadata = true;
    try {
      await this.getRepository().updateMetadata(
        this.editingUid, this.editingName, this.editingUrl, this.editingDesc, allowInsecureHttp);
      this.profileChangeEpoch += 1;
      await this.refresh();
      this.toast(I18n.t('config_metadata_saved'));
      this.pathStack.pop();
    } catch (error) {
      this.toast(I18n.t('config_save_failed', (error as Error).message));
    } finally {
      this.savingMetadata = false;
    }
  }

  confirm(message: string): Promise<boolean> {
    return new Promise((resolve) => {
      try {
        showClashDialog(this.getUIContext(), {
          title: message,
          buttons: [
            { text: I18n.t('common_cancel'), color: '#666666' },
            { text: I18n.t('common_confirm'), color: '#E84026' }
          ]
        }).then((res) => resolve(res.index === 1))
          .catch(() => resolve(false));
      } catch (error) {
        resolve(false);
      }
    });
  }

  private getRepository(): ProfileRepository {
    if (!this.repository) {
      const context = this.getUIContext().getHostContext() as common.UIAbilityContext;
      this.repository = new ProfileRepository(context);
    }
    return this.repository;
  }

  private toast(message: string): void {
    try {
      showClashToast(this.getUIContext(), message);
    } catch (error) {
      console.warn('[ConfigurationPage] 显示提示失败: ' + (error as Error).message);
    }
  }

  profileDesc(profile: Profile): string {
    const desc: string = profile.desc ?? '';
    const legacy = desc.match(/^分享链接导入 · (\d+) 个节点$/);
    if (legacy !== null && legacy.length > 1) {
      return I18n.t('share_import_desc', Number(legacy[1]));
    }
    return desc || this.profileTypeText(profile) + ' · ' + this.updatedText(profile);
  }

  profileTypeText(profile: Profile): string {
    return profile.type === ProfileType.Remote ? I18n.t('config_type_remote') : I18n.t('config_type_local');
  }

  updatedText(profile: Profile): string {
    if (!profile.updated) return I18n.t('common_unknown');
    const date = new Date(profile.updated);
    const month = String(date.getMonth() + 1).padStart(2, '0');
    const day = String(date.getDate()).padStart(2, '0');
    const hour = String(date.getHours()).padStart(2, '0');
    const minute = String(date.getMinutes()).padStart(2, '0');
    return `${date.getFullYear()}-${month}-${day} ${hour}:${minute}`;
  }

  build() {
    Navigation(this.pathStack) {
      this.ProfileRoot()
    }
    .mode(NavigationMode.Stack)
    .title($r('app.string.tab_config'), this.configurationTitle)
    .titleMode(NavigationTitleMode.Mini)
    .hideBackButton(true)
    .hideToolBar(true)
    .menus([
      { value: I18n.t('config_import_file'), symbolIcon: this.fileImportIcon, action: () => { this.importFromFile(); } },
      { value: I18n.t('config_scan_qr'), symbolIcon: this.qrImportIcon, action: () => { this.scanQR(); } }
    ])
    .navDestination(this.ProfileDestination)
    .width('100%')
    .height('100%')
    .backgroundColor($r('sys.color.background_secondary'))
  }

  @Builder
  private ProfileRoot() {
    Stack({ alignContent: Alignment.Top }) {
      List({ space: 10, scroller: this.profileScroller }) {
        ListItem() {
          Column({ space: 0 }) {
            Row({ space: 8 }) {
              TextInput({ placeholder: $r('app.string.config_link_placeholder'), text: this.urlInput })
                .layoutWeight(1).height(44).fontSize(14)
                .type(InputType.Normal)
                .enabled(!this.loading)
                .accessibilityText($r('app.string.config_link_placeholder'))
                .onChange((v: string) => { this.urlInput = v; })
              Button($r('app.string.config_import'))
                .height(44).fontSize(14).type(ButtonType.Capsule)
                .enabled(!this.loading)
                .onClick(() => this.importFromUrl())
            }
            .padding({ top: 8, bottom: 4 })
            .width('100%').constraintSize({ maxWidth: DESKTOP_DEVICE ? 1120 : 720 })
            if (this.loading) {
              // 等待远程订阅下载时明确告知用户，不用按钮置灰代替进度反馈。
              Row({ space: 8 }) {
                LoadingProgress().width(20).height(20)
                Text(isHttpSubscription(this.urlInput) ? $r('app.string.config_downloading') :
                  $r('app.string.config_importing')).fontSize(13)
                  .fontColor($r('sys.color.font_secondary'))
              }
              .width('100%').justifyContent(FlexAlign.Center).padding({ top: 8, bottom: 8 })
            }
            if (this.profiles.length > 0 && !DESKTOP_DEVICE) {
              Text($r('app.string.config_swipe_hint')).fontSize(11)
                .fontColor($r('sys.color.font_tertiary')).width('100%').padding({ top: 4, bottom: 6 })
            }
          }
          .width('100%').alignItems(HorizontalAlign.Center)
          .padding({ top: this.scrollInsets.top + ROOT_TITLE_HEIGHT })
        }
        if (this.loadError.length > 0 && this.profiles.length === 0) {
          ListItem() {
          Column({ space: 12 }) {
            Text($r('app.string.config_load_failed_title')).fontSize(14).fontColor($r('app.color.error'))
            Text(this.loadError).fontSize(12).fontColor($r('sys.color.font_tertiary'))
            Button($r('app.string.config_retry'))
              .height(36).fontSize(13).type(ButtonType.Capsule)
              .onClick(() => this.refresh())
          }.width('100%').constraintSize({ minHeight: 160 }).justifyContent(FlexAlign.Center)
          }
        } else if (this.profiles.length === 0) {
          ListItem() {
          Column() {
            Text($r('app.string.config_empty')).fontSize(13).fontColor($r('sys.color.font_tertiary'))
          }.width('100%').constraintSize({ minHeight: 160 }).justifyContent(FlexAlign.Center)
          }
        } else {
          ForEach(this.sortedProfiles(), (p: Profile) => {
            ListItem() {
              this.ProfileCard(p)
            }.width('100%').constraintSize({ maxWidth: DESKTOP_DEVICE ? 1120 : 720 })
              .swipeAction(this.profileSwipeOptions(p))
          // 包含检查结果、自动检查开关与套餐，避免未变化下载复用陈旧卡片。
          }, (p: Profile) => subscriptionRowKey(p, this.hasRescue(p.uid), this.hasCleanup(p.uid)))
        }
      }
      .width(LayoutPolicy.matchParent).height(LayoutPolicy.matchParent)
      .padding({ left: isWidePhoneBreakpoint(this.widthBp) ? 16 : 12,
        right: isWidePhoneBreakpoint(this.widthBp) ? 16 : 12 })
      .alignListItem(ListItemAlign.Center)
      // 原生列表底部偏移不会像假尾项那样再带入一份 List space: 10。
      .contentEndOffset(this.dockClearance + this.scrollInsets.bottom)
      .ignoreLayoutSafeArea([LayoutSafeAreaType.SYSTEM], [LayoutSafeAreaEdge.TOP, LayoutSafeAreaEdge.BOTTOM])
      .clipContent(ContentClipMode.BOUNDARY)
      .scrollBar(DESKTOP_DEVICE ? BarState.Auto : BarState.Off)
      .onAreaChange((_: Area, area: Area) => { this.edgeToEdge.measureScroll(area); })
    }
    .width('100%').height('100%').backgroundColor($r('sys.color.background_secondary'))
    .onAreaChange((_: Area, area: Area) => { this.edgeToEdge.measureSafe(area); })
  }

  @Builder
  private ProfileDestination(name: string) {
    if (name === 'profile-detail') {
      NavDestination() {
        Scroll() {
          Column({ space: 12 }) {
            Column({ space: 8 }) {
              Text($r('app.string.config_detail_name'))
                .fontSize(12)
                .fontColor($r('sys.color.font_secondary'))
                .width('100%')
              TextInput({ placeholder: $r('app.string.config_name_placeholder'), text: this.editingName })
                .height(42)
                .fontSize(14)
                .onChange((value: string) => { this.editingName = value; })
            }
            .padding(14)
            .width('100%')
            .backgroundColor($r('sys.color.comp_background_primary'))
            .borderRadius(14)

            if (this.editingProfile()?.type === ProfileType.Remote) {
              Column({ space: 8 }) {
                Text($r('app.string.config_subscription_url'))
                  .fontSize(12)
                  .fontColor($r('sys.color.font_secondary'))
                  .width('100%')
                TextInput({ placeholder: 'https://…', text: this.editingUrl })
                  .height(42)
                  .fontSize(13)
                  .type(InputType.Normal)
                  .onChange((value: string) => { this.editingUrl = value; })
                Text($r('app.string.config_url_hint'))
                  .fontSize(11)
                  .fontColor($r('sys.color.font_tertiary'))
                  .width('100%')
              }
              .padding(14)
              .width('100%')
              .backgroundColor($r('sys.color.comp_background_primary'))
              .borderRadius(14)
            }

            Column({ space: 8 }) {
              Text($r('app.string.config_note'))
                .fontSize(12)
                .fontColor($r('sys.color.font_secondary'))
                .width('100%')
              TextArea({ placeholder: $r('app.string.config_optional'), text: this.editingDesc })
                .height(88)
                .fontSize(13)
                .onChange((value: string) => { this.editingDesc = value; })
            }
            .padding(14)
            .width('100%')
            .backgroundColor($r('sys.color.comp_background_primary'))
            .borderRadius(14)

            Column() {
              this.DetailRow($r('app.string.config_detail_type'), this.editingProfile() ? this.profileTypeText(this.editingProfile() as Profile) : '--')
              this.DetailRow($r('app.string.config_detail_file'), this.editingProfile()?.file ?? '--')
              this.DetailRow($r('app.string.config_detail_updated'), this.editingProfile() ? this.updatedText(this.editingProfile() as Profile) : '--')
            }
            .width('100%')
            .backgroundColor($r('sys.color.comp_background_primary'))
            .borderRadius(14)
            .clip(true)

          }
          .padding({ left: 12, right: 12, top: 12, bottom: 24 })
          .width('100%')
          .constraintSize({ maxWidth: DESKTOP_DEVICE ? 1120 : 720 })
        }
        .width('100%')
        .height('100%')
        .align(Alignment.Top)
        .scrollBar(DESKTOP_DEVICE ? BarState.Auto : BarState.Off)
      }
      .title($r('app.string.config_detail_title'), this.destinationTitle)
      .menus([{
        value: this.savingMetadata ? I18n.t('config_saving') : I18n.t('common_save'),
        symbolIcon: this.saveIcon,
        isEnabled: !this.savingMetadata,
        action: () => { this.saveProfileMetadata(); }
      }])
      .hideBackButton(false)
      .width('100%')
      .height('100%')
      .backgroundColor($r('sys.color.background_secondary'))
    }
  }

  @Builder
  private DetailRow(label: ResourceStr, value: string) {
    Row({ space: 12 }) {
      Text(label).fontSize(14).fontColor($r('sys.color.font_primary')).layoutWeight(1)
      Text(value)
        .fontSize(13)
        .fontColor($r('sys.color.font_secondary'))
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
    }
    .height(48)
    .padding({ left: 14, right: 14 })
    .width('100%')
  }

  // 原生滑动先收回再打开详情/确认或重排，避免销毁仍在回弹的 ListItem。
  private collapseProfileSwipe(): Promise<void> {
    return new Promise<void>((resolve: () => void) => {
      let done = false;
      let timer = -1;
      const finish = (): void => {
        if (done) return;
        done = true;
        if (timer >= 0) clearTimeout(timer);
        resolve();
      };
      timer = setTimeout(finish, 500);
      try { this.profileScroller.closeAllSwipeActions({ onFinish: finish }); }
      catch (_) { finish(); }
    });
  }

  async toggleProfilePin(profile: Profile): Promise<void> {
    if (this.pinChanging) return;
    this.pinChanging = true;
    try {
      await this.collapseProfileSwipe();
      const repository = this.getRepository();
      const data = await repository.list();
      const latest = data.profiles.find((item: Profile): boolean => item.uid === profile.uid);
      if (!latest) throw new Error(I18n.t('profile_repo_not_found'));
      await repository.setPinned(latest.uid, (latest.pinnedAt ?? 0) <= 0);
      // 排序偏好不影响连接状态，不发送配置内容变化事件。
      await this.refresh();
    } catch (error) { this.toast((error as Error).message); }
    finally { this.pinChanging = false; }
  }

  private async profileSwipeAction(profile: Profile, action: string): Promise<void> {
    if (this.swipeBusy) return;
    this.swipeBusy = true;
    try {
      await this.collapseProfileSwipe();
      const latest = this.profiles.find((item: Profile): boolean => item.uid === profile.uid);
      if (!latest) return;
      if (action === 'edit') this.openProfile(latest);
      else if (action === 'update') {
        if (latest.type !== ProfileType.Remote) { this.toast(I18n.t('profile_repo_local_no_update')); return; }
        await this.updateProfile(latest);
      } else if (action === 'delete') await this.deleteProfile(latest);
    } finally { this.swipeBusy = false; }
  }

  private profileSwipeOptions(profile: Profile): SwipeActionOptions {
    return {
      edgeEffect: SwipeEdgeEffect.Spring,
      start: { builder: (): void => { this.ProfilePinAction(profile); } },
      end: { builder: (): void => { this.ProfileEditActions(profile); } }
    };
  }

  @Builder
  private ProfileSwipeButton(icon: Resource, label: Resource, danger: boolean, pinAccent: boolean,
    enabled: boolean, action: () => void) {
    Column({ space: 4 }) {
      if (deviceInfo.apiAvailable('26.0.0')) {
        Button() {
          SymbolGlyph(icon).fontSize(19)
            .fontColor([danger ? Color.White : pinAccent ? $r('app.color.brand') : $r('sys.color.font_primary')])
        }
        .width(44).height(44).type(ButtonType.Circle)
        .backgroundColor(danger ? $r('app.color.error') : $r('app.color.button_container_background'))
        .systemMaterial(profileSwipeMaterial(danger))
        .enabled(enabled).onClick(action).accessibilityText(label)
      } else {
        Button() {
          SymbolGlyph(icon).fontSize(19)
            .fontColor([danger ? Color.White : pinAccent ? $r('app.color.brand') : $r('sys.color.font_primary')])
        }
        .width(44).height(44).type(ButtonType.Circle)
        .backgroundColor(danger ? $r('app.color.error') : $r('app.color.button_container_background'))
        .enabled(enabled).onClick(action).accessibilityText(label)
      }
      Text(label).fontSize(10).fontColor($r('sys.color.font_secondary')).maxLines(1)
    }.width(52).justifyContent(FlexAlign.Center).opacity(enabled ? 1 : 0.4)
  }

  @Builder
  private ProfileEditActions(profile: Profile) {
    Row({ space: 8 }) {
      this.ProfileSwipeButton($r('sys.symbol.square_and_pencil'), $r('app.string.config_edit'), false, false,
        !this.savingMetadata, () => { void this.profileSwipeAction(profile, 'edit'); })
      this.ProfileSwipeButton($r('sys.symbol.arrow_clockwise'), $r('app.string.config_update'), false, false,
        profile.type === ProfileType.Remote && !this.hasRescue(profile.uid) && !this.hasCleanup(profile.uid) &&
        this.recoveringUid.length === 0 && this.cleaningUid.length === 0,
        () => { void this.profileSwipeAction(profile, 'update'); })
      this.ProfileSwipeButton($r('sys.symbol.trash'), $r('app.string.config_delete'), true, false,
        !this.hasRescue(profile.uid) && this.recoveringUid.length === 0,
        () => { void this.profileSwipeAction(profile, 'delete'); })
    }.width(188).height('100%').padding({ left: 8, right: 8 }).justifyContent(FlexAlign.Center)
  }

  @Builder
  private ProfilePinAction(profile: Profile) {
    Row() {
      this.ProfileSwipeButton((profile.pinnedAt ?? 0) > 0 ? $r('sys.symbol.pin_slash') : $r('sys.symbol.pin'),
        (profile.pinnedAt ?? 0) > 0 ? $r('app.string.config_unpin') : $r('app.string.config_pin'), false, true,
        !this.pinChanging, () => { void this.toggleProfilePin(profile); })
    }.width(68).height('100%').padding({ left: 8, right: 8 }).justifyContent(FlexAlign.Center)
  }

  @Builder
  private DesktopProfileActions(p: Profile) {
    // Mouse/keyboard users must not need touch-only swipe gestures.
    Flex({ wrap: FlexWrap.Wrap, justifyContent: FlexAlign.Start }) {
      Button((p.pinnedAt ?? 0) > 0 ? $r('app.string.config_unpin') : $r('app.string.config_pin'))
        .buttonStyle(ButtonStyleMode.TEXTUAL).height(36).enabled(!this.pinChanging && !this.swipeBusy)
        .onClick(() => { void this.toggleProfilePin(p); })
      Button($r('app.string.config_edit')).buttonStyle(ButtonStyleMode.TEXTUAL).height(36)
        .enabled(!this.savingMetadata && !this.swipeBusy)
        .onClick(() => { void this.profileSwipeAction(p, 'edit'); })
      Button($r('app.string.config_update')).buttonStyle(ButtonStyleMode.TEXTUAL).height(36)
        .enabled(!this.swipeBusy && p.type === ProfileType.Remote && !this.hasRescue(p.uid) &&
          !this.hasCleanup(p.uid) && this.recoveringUid.length === 0 && this.cleaningUid.length === 0)
        .onClick(() => { void this.profileSwipeAction(p, 'update'); })
      Button($r('app.string.config_delete')).buttonStyle(ButtonStyleMode.TEXTUAL).height(36)
        .fontColor($r('app.color.error'))
        .enabled(!this.swipeBusy && !this.hasRescue(p.uid) && this.recoveringUid.length === 0)
        .onClick(() => { void this.profileSwipeAction(p, 'delete'); })
    }.width('100%')
  }

  @Builder
  ProfileCard(p: Profile) {
    Column({ space: 6 }) {
      // 卡片主体负责切换；自动检查、恢复与清理按钮放在兄弟区域，
      // 避免点击功能按钮时同时切换当前配置。
      Row({ space: 10 }) {
        SymbolGlyph(p.type === ProfileType.Remote ? $r('sys.symbol.link') : $r('sys.symbol.doc_text'))
          .fontSize(21)
          .fontColor([$r('app.color.brand')])
        Column({ space: 3 }) {
          Row({ space: 6 }) {
            Text(p.name).fontSize(14).fontWeight(FontWeight.Medium).maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
            if ((p.pinnedAt ?? 0) > 0) {
              SymbolGlyph($r('sys.symbol.pin_fill')).fontSize(11).fontColor([$r('app.color.brand')])
                .accessibilityText($r('app.string.config_pinned'))
            }
            if (p.uid === this.currentUid) {
              Text($r('app.string.config_current')).fontSize(10).fontColor(Color.White)
                .padding({ left: 6, right: 6, top: 2, bottom: 2 }).backgroundColor($r('app.color.brand')).borderRadius(8)
            }
          }
          if (p.type === ProfileType.Remote) {
            Text(this.subscriptionText(p)).fontSize(11).fontColor($r('sys.color.font_secondary'))
            Text(this.checkText(p)).fontSize(10).fontColor($r('sys.color.font_tertiary'))
          } else {
            Text($r('app.string.subscription_auto_local_hint'))
              .fontSize(10).fontColor($r('sys.color.font_tertiary')).width('100%')
          }
          Text(this.profileDesc(p)).fontSize(11).fontColor($r('sys.color.font_tertiary'))
            .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
        }.alignItems(HorizontalAlign.Start).layoutWeight(1)
      }
      .width('100%')
      .accessibilityDescription(p.uid === this.currentUid ?
        $r('app.string.config_current') : $r('app.string.config_enable'))
      .focusable(DESKTOP_DEVICE)
      .onKeyEvent((event: KeyEvent): boolean => desktopActivate(event, () => { void this.useProfile(p.uid); }))
      .onClick(() => { void this.useProfile(p.uid); })

      if (DESKTOP_DEVICE) {
        this.DesktopProfileActions(p)
      }

      if (p.type === ProfileType.Remote || this.hasCleanup(p.uid) || this.hasRescue(p.uid)) {
        Column({ space: 3 }) {
          if (p.type === ProfileType.Remote) {
            Button(!canAutomaticallyCheck(p) ? $r('app.string.subscription_auto_https_only') :
              p.autoUpdate === true ? $r('app.string.subscription_auto_on') : $r('app.string.subscription_auto_off'))
              .buttonStyle(ButtonStyleMode.TEXTUAL).fontSize(11)
              .enabled(!this.automaticChanging && this.recoveringUid.length === 0 && canAutomaticallyCheck(p))
              .accessibilityDescription($r('app.string.subscription_auto_hint'))
              .onClick(() => this.toggleAutomatic(p))
            Text($r('app.string.subscription_auto_visible_hint')).fontSize(10)
              .fontColor($r('sys.color.font_tertiary')).width('100%')
          }
          if (this.hasCleanup(p.uid)) {
            Text($r('app.string.subscription_cleanup_pending')).fontSize(11).fontColor($r('app.color.warning'))
            Button(this.cleaningUid === p.uid ? $r('app.string.subscription_cleanup_running') :
              $r('app.string.subscription_cleanup_action'))
              .buttonStyle(ButtonStyleMode.TEXTUAL).fontSize(12)
              .enabled(this.cleaningUid.length === 0 && this.recoveringUid.length === 0)
              .accessibilityDescription($r('app.string.subscription_cleanup_confirm'))
              .onClick(() => { void this.cleanupProfile(p); })
          } else if (this.hasRescue(p.uid)) {
            Text($r('app.string.subscription_rescue_hint')).fontSize(11).fontColor($r('app.color.warning'))
            Button(this.recoveringUid === p.uid ? $r('app.string.subscription_rescue_running') :
              $r('app.string.subscription_rescue_action'))
              .buttonStyle(ButtonStyleMode.TEXTUAL).fontSize(12)
              .enabled(this.recoveringUid.length === 0)
              .accessibilityDescription($r('app.string.subscription_rescue_confirm'))
              .onClick(() => { void this.restoreProfile(p); })
          }
        }.alignItems(HorizontalAlign.Start).width('100%').padding({ left: 31 })
      }
    }
    .alignItems(HorizontalAlign.Start).padding(12).width('100%')
    .backgroundColor($r('sys.color.comp_background_primary')).borderRadius(14)
    .border({ width: 1, color: p.uid === this.currentUid ? $r('app.color.brand') : Color.Transparent })
  }
}
