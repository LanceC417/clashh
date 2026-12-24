import { clearProfileCache } from './ProfileCache';
import { common } from '@kit.AbilityKit';
import { util } from '@kit.ArkTS';
import { BusinessError } from '@kit.BasicServicesKit';
import { fileIo } from '@kit.CoreFileKit';
import { http } from '@kit.NetworkKit';
import { I18n, Profile, ProfileType, SubscriptionInfo } from 'proxy_core';
import { convertShareLinks, isShareLinkPayload, ShareLinkResult } from './ShareLinkParser';
import {
  checkDownloadSize, inspectConfigContentAsync, parseConfigContentAsync, inspectIndexContent, inspectSubscriptionUrl, parseContentLength, planIndexRecovery, subscriptionResponseIssue,
  RecoveredProfile
} from './ProfileInput';
import { ProfileOperationQueue, parseSubscriptionQuota, shouldCheckSubscription } from './SubscriptionPolicy';
import { ensureCoreProfile, awaitWarmUp, resetWarmUp, validateDesktopDraft, loadDesktopDraftRules } from './CoreSession';
import { isProfileRestoreInProgress, beginProfileRestore, endProfileRestore } from './BackupRestoreGate';
import { VpnControlService } from './VpnControlService';
import { VpnSessionStore } from './VpnSessionStore';
import { isOwnVpnActive } from './VpnNetworkStatus';
import { sanitizeLogPayload } from './DiagSanitize';
import { validBackupProfile } from './BackupFormat';
import { tryAcquireProfileLease, ownsProfileLease, releaseProfileLease } from './ProfileOperationLease';
import { applyDesktopRuleOverride, validDesktopRuleOverride } from '../utils/DesktopRuleOverride';
import { applyDesktopConfigOverride, validDesktopConfigOverride } from '../utils/DesktopConfigOverride';
import { sanitizeSubscriptionConfig } from '../utils/ConfigSanitizer';
import { loadDesktopDraftMixedPort } from '../desktop/DesktopConfigDraft';
import { RetiredTrafficProfile, recordRetiredTrafficProfiles } from './MonthlyTrafficRecorder';

export interface ProfileStoreData {
  profiles: Profile[];
  current: string;
  retiredTrafficProfiles?: RetiredTrafficProfile[];
}

export interface ProfilePresentationData { store: ProfileStoreData; rescueUids: string[]; cleanupUids: string[]; }

export interface ProfileBackupEntry { profile: Profile; content: string; }
export interface ProfileBackupSnapshot { current: string; entries: ProfileBackupEntry[]; }
const profileQueue = new ProfileOperationQueue();

const MAX_CONFIG_SIZE = 10 * 1024 * 1024;
/**
 * 订阅站点常按 User-Agent 选择返回格式：未知 UA 可能只返回空 proxies 的 YAML 壳。
 * 主用 Clash.Meta 通用 UA；内容校验失败时依次尝试常见客户端 UA，最后尝试返回
 * base64 分享链接的 v2ray 系 UA（由 normalizeSubscription 转换成 YAML）。
 */
const SUBSCRIPTION_USER_AGENTS: string[] = [
  'clash.meta',
  'ClashMetaForAndroid/2.11.0.Meta',
  'clash-verge/v1.7.7',
  'Clash/1.10.0',
  'ClashH/0.2.0', // 保留既有客户端 UA，避免升级破坏旧订阅
  'v2rayNG/1.9.0'
];
/** 索引只存元数据，超过这个大小按损坏处理，避免损坏文件把内存撑爆。 */
const MAX_INDEX_FILE_SIZE = 1024 * 1024;

/** 保留稳定结果码供页面判断回滚状态，同时附上最初的失败原因。 */
function desktopApplyFailure(code: string, cause: Error): Error {
  const reason: string = cause.message ?? '';
  return new Error(reason.length > 0 ? code + ': ' + reason : code);
}

/**
 * 配置文件与元数据仓库。配置本体保存在 filesDir/profiles/{uid}.yaml，供 Go 内核直接读取。
 * 索引写入使用「临时文件 + fsync + rename」原子替换，并保留 index.json.bak：
 * 写一半崩溃时旧索引仍然可用，最坏情况也能从 profiles/*.yaml 重建最小索引。
 */
export class ProfileRepository {
  private context: common.Context;
  private downloadedQuota: SubscriptionInfo | undefined = undefined;
  private profilesDir: string;
  private indexPath: string;
  private tempIndexPath: string;
  private backupIndexPath: string;
  private corruptIndexPath: string;
  /** 最近一次索引降级/恢复的说明，由页面取走后清空；正常时为空串。 */
  private lastIndexWarning: string = '';
  /** 记录上次提示过的恢复问题：重复损坏仍会写日志，但只向页面提示一次，避免反复弹 toast。 */
  private recoveryLogKey: string = '';

  constructor(context: common.Context) {
    this.context = context;
    this.profilesDir = `${context.filesDir}/profiles`;
    this.indexPath = `${this.profilesDir}/index.json`;
    this.tempIndexPath = `${this.profilesDir}/index.json.tmp`;
    this.backupIndexPath = `${this.profilesDir}/index.json.bak`;
    this.corruptIndexPath = `${this.profilesDir}/index.json.corrupt`;
  }

  async list(): Promise<ProfileStoreData> {
    return profileQueue.run(async (): Promise<ProfileStoreData> => {
      return this.listInternal();
    });
  }

  /** 展示救援状态必须读取磁盘，不能依赖可能未能保存的 lastCheckResult。 */
  async listForPresentation(): Promise<ProfilePresentationData> {
    return profileQueue.run(async (): Promise<ProfilePresentationData> => {
      const store = await this.listInternal();
      const rescueUids: string[] = [];
      const cleanupUids: string[] = [];
      for (const profile of store.profiles) {
        if (await this.exists(this.profilePath(profile.uid) + '.last-good')) {
          if (await this.isCommittedSnapshot(profile)) cleanupUids.push(profile.uid);
          else rescueUids.push(profile.uid);
        }
      }
      return { store, rescueUids, cleanupUids };
    });
  }

  /** 同进程所有配置写入和 VPN 启动共用非等待租约，队列内绝不等待另一租约。 */
  private async withMutation<T>(operation: (token: number) => Promise<T>, callerToken: number = 0,
    automatic: boolean = false): Promise<T> {
    const token = callerToken || tryAcquireProfileLease(automatic);
    if (!token || !ownsProfileLease(token)) throw new Error(I18n.t('subscription_operation_busy'));
    try { return await operation(token); }
    finally { if (!callerToken) releaseProfileLease(token); }
  }

  private async isCommittedSnapshot(profile: Profile): Promise<boolean> {
    if (!profile.updateCommitId || !/^[a-z0-9_-]{1,100}$/i.test(profile.updateCommitId)) return false;
    try {
      const path = this.profilePath(profile.uid);
      if (await fileIo.readText(path + '.last-good.commit') !== profile.updateCommitId) return false;
      const expected = await this.readTextIfExists(path + '.last-good.applied', MAX_CONFIG_SIZE);
      const actual = await this.readTextIfExists(path, MAX_CONFIG_SIZE);
      return expected !== undefined && actual !== undefined && actual === expected &&
        (await inspectConfigContentAsync(actual)).valid;
    } catch (_) { return false; }
  }

  private async clearCommittedSnapshot(profile: Profile): Promise<void> {
    if (!(await this.isCommittedSnapshot(profile))) throw new Error(I18n.t('subscription_rescue_required'));
    const path = this.profilePath(profile.uid) + '.last-good';
    try {
      if (await this.exists(path)) await fileIo.unlink(path);
    } catch (error) {
      throw error as Error;
    }
    if (await this.exists(path)) throw new Error(I18n.t('subscription_cleanup_failed'));
    // 副本删除后只余提交标记和新正文校验副本；即使辅助文件清理失败也不会变成救援状态。
    await this.removeQuietly(path + '.commit');
    await this.removeQuietly(path + '.applied');
  }

  async cleanupLastGood(uid: string): Promise<void> {
    return profileQueue.run(async (): Promise<void> => {
      return this.withMutation(async (): Promise<void> => {
        const store = await this.listInternal();
        const profile = store.profiles.find((item: Profile) => item.uid === uid);
        if (!profile) throw new Error(I18n.t('profile_repo_not_found'));
        try { await this.clearCommittedSnapshot(profile); }
        catch (_) { throw new Error(I18n.t('subscription_cleanup_failed')); }
      });
    });
  }

  private async assertRescueOffline(): Promise<void> {
    if (VpnControlService.isConnecting() || await isOwnVpnActive() !== false ||
      (await new VpnSessionStore(this.context).read()).desired) {
      throw new Error(I18n.t('backup_requires_offline'));
    }
  }

  /** 用户确认救援后取消已掉线的自动重连意图；持久化失败时绝不修改配置。 */
  private async prepareRescueOffline(): Promise<void> {
    if (VpnControlService.isConnecting() || await isOwnVpnActive() !== false) {
      throw new Error(I18n.t('backup_requires_offline'));
    }
    const session = new VpnSessionStore(this.context);
    if ((await session.read()).desired) {
      try {
        await session.write({ desired: false, profileId: '' });
        if ((await session.read()).desired) throw new Error('intent-not-cleared');
      } catch (_) {
        throw new Error(I18n.t('subscription_rescue_failed'));
      }
    }
    await this.assertRescueOffline();
  }

  /** 显式恢复救援快照：从不启动 TUN，任何验证失败都保留快照以便重试。 */
  async recoverLastGood(uid: string): Promise<void> {
    if (!beginProfileRestore()) throw new Error(I18n.t('backup_busy'));
    try {
      await VpnControlService.waitForProfileRestoreIdle();
      await awaitWarmUp();
      await this.prepareRescueOffline();
      await profileQueue.run(async (): Promise<void> => {
        await this.assertRescueOffline();
        const store = await this.listInternal();
        const profile = store.profiles.find((item: Profile) => item.uid === uid);
        if (!profile || !/^[a-z0-9][a-z0-9_-]{0,79}$/i.test(uid)) {
          throw new Error(I18n.t('profile_repo_not_found'));
        }
        if (await this.isCommittedSnapshot(profile)) throw new Error(I18n.t('subscription_cleanup_required'));
        const lastGood = this.profilePath(uid) + '.last-good';
        const previous = await this.readTextIfExists(lastGood, MAX_CONFIG_SIZE);
        if (previous === undefined || !(await inspectConfigContentAsync(previous)).valid) {
          throw new Error(I18n.t('subscription_rescue_missing'));
        }
        let previewTouched = false;
        try {
          await this.writeProfileContent(uid, previous, true);
          if (await fileIo.readText(this.profilePath(uid)) !== previous) {
            throw new Error(I18n.t('subscription_rescue_failed'));
          }
          await this.assertRescueOffline();
          previewTouched = true;
          await ensureCoreProfile(this.context as common.UIAbilityContext, uid, true, true);
          // 验证非当前配置不能暗中改变用户当前选择的内核预览。
          if (store.current.length > 0 && store.current !== uid) {
            await ensureCoreProfile(this.context as common.UIAbilityContext, store.current, true, true);
          }
          await this.assertRescueOffline();
          profile.lastCheckResult = 'failed-retained';
          profile.updateCommitId = undefined;
          await this.saveIndex(store);
          // 恢复被确认、索引提交后才删除唯一快照；删除失败仍保持受保护并可重试。
          await fileIo.unlink(lastGood);
          if (await this.exists(lastGood)) throw new Error(I18n.t('subscription_rescue_failed'));
          await this.removeQuietly(lastGood + '.commit');
          await this.removeQuietly(lastGood + '.applied');
          resetWarmUp();
        } catch (_) {
          if (previewTouched && store.current.length > 0 && store.current !== uid) {
            try {
              await ensureCoreProfile(this.context as common.UIAbilityContext, store.current, true, true);
            } catch (_) { /* 快照仍保留；下一次恢复会重新验证。 */ }
          }
          throw new Error(I18n.t('subscription_rescue_failed'));
        }
      });
    } finally { endProfileRestore(); }
  }

  /** 手动创建或将订阅另存为独立本地配置；不改远程原文，不自动连接。 */
  async createDesktopLocal(name: string, content: string): Promise<Profile> {
    return profileQueue.run(async (): Promise<Profile> => {
      return this.withMutation(async (leaseToken: number): Promise<Profile> => {
        if (isProfileRestoreInProgress()) throw new Error(I18n.t('backup_requires_offline'));
        const title = name.trim();
        if (title.length === 0 || title.length > 80) throw new Error('DESKTOP_PROFILE_NAME_INVALID');
        await this.validateDesktopContent(content, leaseToken);
        const uid = this.newUid();
        const profile: Profile = { uid: uid, type: ProfileType.Local, name: title, file: uid + '.yaml', updated: Date.now() };
        await this.saveNewProfile(profile, content);
        return profile;
      });
    });
  }

  /** 仅修改本地源文件。离线检查在共享变更租约内执行，禁止与连接、恢复或更新交错。
   * expectedContent 是编辑开始时的正文；过期草稿不能覆盖外部修改。 */
  async updateDesktopLocal(uid: string, name: string, content: string, expectedContent: string,
    assertOffline: () => Promise<void>): Promise<Profile> {
    return profileQueue.run(async (): Promise<Profile> => {
      return this.withMutation(async (leaseToken: number): Promise<Profile> => {
        if (isProfileRestoreInProgress()) throw new Error('backup_requires_offline');
        await assertOffline();
        await this.assertRescueOffline();
        const store = await this.listInternal();
        const profile = store.profiles.find((item: Profile): boolean => item.uid === uid);
        if (!profile || profile.type !== ProfileType.Local) throw new Error('DESKTOP_LOCAL_PROFILE_REQUIRED');
        const title = name.trim();
        if (title.length === 0 || title.length > 80) throw new Error('DESKTOP_PROFILE_NAME_INVALID');
        const path = this.profilePath(uid);
        const lastGood = path + '.last-good';
        if (await this.exists(lastGood)) throw new Error('DESKTOP_RULE_PROFILE_UNAVAILABLE');
        const previous = await fileIo.readText(path);
        if (previous !== expectedContent) throw new Error('DESKTOP_DRAFT_CONFLICT');
        await this.validateConfigContent(content);
        const parsed = await parseConfigContentAsync(content);
        applyDesktopConfigOverride(parsed, profile.desktopConfigOverride);
        applyDesktopRuleOverride(parsed, profile.desktopRuleOverride);
        sanitizeSubscriptionConfig(parsed, await loadDesktopDraftMixedPort(this.context));
        await validateDesktopDraft(this.context as common.UIAbilityContext, JSON.stringify(parsed), leaseToken);
        await assertOffline();
        const original = JSON.parse(JSON.stringify(profile)) as Profile;
        const transactionId = this.newUid();
        let touched = false;
        let reloadAttempted = false;
        let committed = false;
        try {
          await this.writeText(lastGood + '.commit', transactionId, true);
          await this.writeText(lastGood + '.applied', content, true);
          await this.writeText(lastGood, previous, true);
          if (await fileIo.readText(lastGood) !== previous ||
            await fileIo.readText(lastGood + '.applied') !== content ||
            await fileIo.readText(lastGood + '.commit') !== transactionId) throw new Error('DESKTOP_LOCAL_SNAPSHOT_FAILED');
          touched = true;
          await this.writeProfileContent(uid, content);
          if (await fileIo.readText(path) !== content) throw new Error('DESKTOP_LOCAL_WRITE_FAILED');
          if (store.current === uid) {
            reloadAttempted = true;
            await ensureCoreProfile(this.context as common.UIAbilityContext, uid, true, false, leaseToken);
          }
          profile.name = title;
          profile.updated = Date.now();
          profile.updateCommitId = transactionId;
          await this.saveIndex(store);
          committed = true;
          resetWarmUp();
          try { await this.clearCommittedSnapshot(profile); } catch (_) { /* visible cleanup protection */ }
          return profile;
        } catch (error) {
          if (committed) throw new Error('DESKTOP_LOCAL_COMMITTED_CLEANUP_PENDING');
          let restored = true;
          if (touched) {
            try { await this.writeProfileContent(uid, previous, true); } catch (_) { /* verify actual bytes below */ }
            try { restored = await fileIo.readText(path) === previous; } catch (_) { restored = false; }
            if (restored && reloadAttempted) {
              try { await ensureCoreProfile(this.context as common.UIAbilityContext, uid, true, false, leaseToken); }
              catch (_) { restored = false; }
            }
            store.profiles = store.profiles.map((item: Profile): Profile => item.uid === uid ? original : item);
            try { await this.saveIndex(store); } catch (_) { restored = false; }
          }
          if (restored) {
            await this.removeQuietly(lastGood);
            if (!(await this.exists(lastGood))) {
              await this.removeQuietly(lastGood + '.commit');
              await this.removeQuietly(lastGood + '.applied');
            }
          }
          throw desktopApplyFailure(restored ? 'DESKTOP_LOCAL_SAVE_FAILED_RESTORED' : 'DESKTOP_LOCAL_ROLLBACK_FAILED', error as Error);
        }
      });
    });
  }

  /** 桌面允许离线删除当前/最后配置；同一租约内再次确认实际内核与 VPN 均停止。 */
  async deleteDesktop(profile: Profile, assertOffline: () => Promise<void>): Promise<void> {
    return profileQueue.run(async (): Promise<void> => {
      return this.withMutation(async (): Promise<void> => {
        if (isProfileRestoreInProgress()) throw new Error('backup_requires_offline');
        await assertOffline();
        await this.assertRescueOffline();
        if (await this.exists(this.profilePath(profile.uid) + '.last-good')) throw new Error('DESKTOP_RULE_PROFILE_UNAVAILABLE');
        await this.deleteInternal(profile);
        resetWarmUp();
      });
    });
  }

  /** 草稿校验只读：结构 + 内核配置解析；真正生效仍由用户显式应用。 */
  async checkDesktopContent(content: string): Promise<void> {
    return profileQueue.run(async (): Promise<void> => {
      return this.withMutation(async (leaseToken: number): Promise<void> => {
        await this.validateDesktopContent(content, leaseToken);
      });
    });
  }

  private async validateDesktopContent(content: string, leaseToken: number): Promise<void> {
    await this.validateConfigContent(content);
    const parsed = await parseConfigContentAsync(content);
    sanitizeSubscriptionConfig(parsed, await loadDesktopDraftMixedPort(this.context));
    await validateDesktopDraft(this.context as common.UIAbilityContext, JSON.stringify(parsed), leaseToken);
  }

  /** 先结构/内核检查，再试应用当前配置，最后提交元数据；原始 YAML 始终不改。
   * 不当前运行的配置只落独立规则元数据，不切换当前配置。 */
  async applyDesktopRules(uid: string, rules: string[] | undefined): Promise<void> {
    return profileQueue.run(async (): Promise<void> => {
      return this.withMutation(async (leaseToken: number): Promise<void> => {
        if (isProfileRestoreInProgress() || !validDesktopRuleOverride(rules)) throw new Error('DESKTOP_RULE_OVERRIDE_INVALID');
        const store = await this.listInternal();
        const profile = store.profiles.find((item: Profile): boolean => item.uid === uid);
        if (!profile || await this.exists(this.profilePath(uid) + '.last-good')) throw new Error('DESKTOP_RULE_PROFILE_UNAVAILABLE');
        const old = profile.desktopRuleOverride;
        const raw = await fileIo.readText(this.profilePath(uid));
        const parsed = await parseConfigContentAsync(raw);
        applyDesktopConfigOverride(parsed, profile.desktopConfigOverride);
        applyDesktopRuleOverride(parsed, rules);
        sanitizeSubscriptionConfig(parsed, await loadDesktopDraftMixedPort(this.context));
        await validateDesktopDraft(this.context as common.UIAbilityContext, JSON.stringify(parsed), leaseToken);
        let attempted = false;
        let saveAttempted = false;
        try {
          if (store.current === uid) {
            attempted = true;
            await loadDesktopDraftRules(this.context as common.UIAbilityContext, uid,
              JSON.stringify({ uid: uid, desktopRuleOverride: rules, desktopConfigOverride: profile.desktopConfigOverride }), leaseToken);
          }
          profile.desktopRuleOverride = rules === undefined ? undefined : rules.slice();
          saveAttempted = true;
          await this.saveIndex(store);
          await this.confirmDesktopRulesSaved(uid, rules);
        } catch (error) {
          profile.desktopRuleOverride = old;
          let restored = true;
          if (saveAttempted) {
            try { await this.saveIndex(store); await this.confirmDesktopRulesSaved(uid, old); } catch (_) { restored = false; }
          }
          if (attempted) {
            try { await loadDesktopDraftRules(this.context as common.UIAbilityContext, uid,
              JSON.stringify({ uid: uid, desktopRuleOverride: old, desktopConfigOverride: profile.desktopConfigOverride }), leaseToken); } catch (_) { restored = false; }
          }
          throw desktopApplyFailure(restored ? 'DESKTOP_RULE_APPLY_FAILED_RESTORED' : 'DESKTOP_RULE_ROLLBACK_FAILED', error as Error);
        }
      });
    });
  }

  /** Safe independent per-profile override; subscription body remains untouched. */
  async applyDesktopConfigOverrides(uid: string, override: Record<string, Object | undefined> | undefined): Promise<Profile> {
    return profileQueue.run(async (): Promise<Profile> => {
      return this.withMutation(async (leaseToken: number): Promise<Profile> => {
        if (isProfileRestoreInProgress() || !validDesktopConfigOverride(override)) throw new Error('DESKTOP_CONFIG_OVERRIDE_INVALID');
        const store = await this.listInternal();
        const profile = store.profiles.find((item: Profile): boolean => item.uid === uid);
        if (!profile || await this.exists(this.profilePath(uid) + '.last-good')) throw new Error('DESKTOP_RULE_PROFILE_UNAVAILABLE');
        const old = profile.desktopConfigOverride;
        const parsed = await parseConfigContentAsync(await fileIo.readText(this.profilePath(uid)));
        applyDesktopConfigOverride(parsed, override);
        applyDesktopRuleOverride(parsed, profile.desktopRuleOverride);
        sanitizeSubscriptionConfig(parsed, await loadDesktopDraftMixedPort(this.context));
        await validateDesktopDraft(this.context as common.UIAbilityContext, JSON.stringify(parsed), leaseToken);
        let attempted = false;
        let saveAttempted = false;
        try {
          if (store.current === uid) {
            attempted = true;
            await loadDesktopDraftRules(this.context as common.UIAbilityContext, uid,
              JSON.stringify({ uid: uid, desktopRuleOverride: profile.desktopRuleOverride, desktopConfigOverride: override }), leaseToken);
          }
          const next = JSON.parse(JSON.stringify(profile)) as Profile;
          next.desktopConfigOverride = override === undefined ? undefined : JSON.parse(JSON.stringify(override)) as Record<string, Object | undefined>;
          store.profiles = store.profiles.map((item: Profile): Profile => item.uid === uid ? next : item);
          saveAttempted = true;
          await this.saveIndex(store);
          // Verify the primary index itself, not cached presentation data or a fallback backup.
          return await this.confirmDesktopOverrideSaved(uid, override);
        } catch (error) {
          store.profiles = store.profiles.map((item: Profile): Profile => item.uid === uid ? profile : item);
          let restored = true;
          if (saveAttempted) try {
            await this.saveIndex(store);
            await this.confirmDesktopOverrideSaved(uid, old);
          } catch (_) { restored = false; }
          if (attempted) try {
            await loadDesktopDraftRules(this.context as common.UIAbilityContext, uid,
              JSON.stringify({ uid: uid, desktopRuleOverride: profile.desktopRuleOverride, desktopConfigOverride: old }), leaseToken);
          } catch (_) { restored = false; }
          throw desktopApplyFailure(restored ? 'DESKTOP_CONFIG_APPLY_FAILED_RESTORED' : 'DESKTOP_CONFIG_ROLLBACK_FAILED', error as Error);
        }
      });
    });
  }

  /** 直接回读主索引确认独立规则已落盘，不以写入调用的返回为准。 */
  private async confirmDesktopRulesSaved(uid: string, expected: string[] | undefined): Promise<void> {
    const raw = await this.readTextIfExists(this.indexPath, MAX_INDEX_FILE_SIZE);
    if (raw === undefined || !inspectIndexContent(raw).valid) throw new Error('DESKTOP_RULE_READBACK_FAILED');
    const persisted = (JSON.parse(raw) as ProfileStoreData).profiles.find((item: Profile): boolean => item.uid === uid);
    if (persisted === undefined || JSON.stringify(persisted.desktopRuleOverride) !== JSON.stringify(expected)) {
      throw new Error('DESKTOP_RULE_READBACK_FAILED');
    }
  }

  private async confirmDesktopOverrideSaved(uid: string, expected: Record<string, Object | undefined> | undefined): Promise<Profile> {
    const raw = await this.readTextIfExists(this.indexPath, MAX_INDEX_FILE_SIZE);
    if (raw === undefined || !inspectIndexContent(raw).valid) throw new Error('DESKTOP_CONFIG_READBACK_FAILED');
    const store = JSON.parse(raw) as ProfileStoreData;
    const persisted = store.profiles.find((item: Profile): boolean => item.uid === uid);
    if (persisted === undefined || !validDesktopConfigOverride(persisted.desktopConfigOverride)) throw new Error('DESKTOP_CONFIG_READBACK_FAILED');
    const actual = persisted.desktopConfigOverride;
    if (actual?.['log-level'] !== expected?.['log-level'] || actual?.['unified-delay'] !== expected?.['unified-delay']) {
      throw new Error('DESKTOP_CONFIG_READBACK_FAILED');
    }
    return persisted;
  }

  async importFromUrl(url: string, allowInsecureHttp: boolean = false): Promise<Profile> {
    return profileQueue.run(async (): Promise<Profile> => {
      return this.withMutation(async (leaseToken: number): Promise<Profile> => {
      if (isProfileRestoreInProgress()) throw new Error(I18n.t('backup_requires_offline'));
      return this.importFromUrlInternal(url, allowInsecureHttp);

      });
    });
  }

  async importFromShareLinks(raw: string): Promise<Profile> {
    return profileQueue.run(async (): Promise<Profile> => {
      return this.withMutation(async (leaseToken: number): Promise<Profile> => {
      if (isProfileRestoreInProgress()) throw new Error(I18n.t('backup_requires_offline'));
      return this.importFromShareLinksInternal(raw);

      });
    });
  }

  async importFromFile(uri: string): Promise<Profile> {
    return profileQueue.run(async (): Promise<Profile> => {
      return this.withMutation(async (leaseToken: number): Promise<Profile> => {
      if (isProfileRestoreInProgress()) throw new Error(I18n.t('backup_requires_offline'));
      return this.importFromFileInternal(uri);

      });
    });
  }

  async setCurrent(uid: string, leaseToken: number = 0): Promise<void> {
    return profileQueue.run(async (): Promise<void> => {
      return this.withMutation(async (leaseToken: number): Promise<void> => {
      if (isProfileRestoreInProgress()) throw new Error(I18n.t('backup_requires_offline'));
      const state = await this.listInternal();
      const selected = state.profiles.find((item: Profile) => item.uid === uid);
      if (selected && await this.exists(this.profilePath(uid) + '.last-good') &&
        !(await this.isCommittedSnapshot(selected))) throw new Error(I18n.t('subscription_rescue_required'));
      return this.setCurrentInternal(uid);

      }, leaseToken);
    });
  }

  async updateMetadata(uid: string, name: string, url: string, desc: string,
    allowInsecureHttp: boolean = false): Promise<Profile> {
    return profileQueue.run(async (): Promise<Profile> => {
      return this.withMutation(async (leaseToken: number): Promise<Profile> => {
      if (isProfileRestoreInProgress()) throw new Error(I18n.t('backup_requires_offline'));
      return this.updateMetadataInternal(uid, name, url, desc, allowInsecureHttp);

      });
    });
  }

  /** 只提交置顶元数据；与更新/恢复共用写边界，不切换当前配置或加载内核。 */
  async setPinned(uid: string, pinned: boolean): Promise<void> {
    return profileQueue.run(async (): Promise<void> => {
      return this.withMutation(async (): Promise<void> => {
        if (isProfileRestoreInProgress()) throw new Error(I18n.t('backup_requires_offline'));
        const state = await this.listInternal();
        const profile = state.profiles.find((item: Profile): boolean => item.uid === uid);
        if (!profile) throw new Error(I18n.t('profile_repo_not_found'));
        // 单调递增，避免同一毫秒连续置顶时排序不确定；不动 updated/检查时间。
        let latest = state.profiles.reduce((value: number, item: Profile): number =>
          Math.max(value, item.pinnedAt ?? 0), 0);
        if (pinned && latest >= 8640000000000000) {
          // 旧备份可含时间上界：在同一事务压缩顺序，保持相对次序并为新置顶留空间。
          const pins = state.profiles.filter((item: Profile): boolean => (item.pinnedAt ?? 0) > 0);
          pins.sort((a: Profile, b: Profile): number => (b.pinnedAt ?? 0) - (a.pinnedAt ?? 0));
          pins.forEach((item: Profile, index: number): void => { item.pinnedAt = pins.length - index; });
          latest = pins.length;
        }
        profile.pinnedAt = pinned ? Math.min(8640000000000000, Math.max(Date.now(), latest + 1)) : 0;
        await this.saveIndex(state);
      });
    });
  }

  async setProxySelection(uid: string, groupName: string, proxyName: string): Promise<void> {
    return profileQueue.run(async (): Promise<void> => {
      return this.withMutation(async (leaseToken: number): Promise<void> => {
      if (isProfileRestoreInProgress()) throw new Error(I18n.t('backup_requires_offline'));
      return this.setProxySelectionInternal(uid, groupName, proxyName);

      });
    });
  }

  async delete(profile: Profile): Promise<void> {
    return profileQueue.run(async (): Promise<void> => {
      return this.withMutation(async (leaseToken: number): Promise<void> => {
      if (isProfileRestoreInProgress()) throw new Error(I18n.t('backup_requires_offline'));
      if (await this.exists(this.profilePath(profile.uid) + '.last-good')) {
        const state = await this.listInternal();
        const actual = state.profiles.find((item: Profile) => item.uid === profile.uid);
        throw new Error(I18n.t(actual && await this.isCommittedSnapshot(actual)
          ? 'subscription_cleanup_required' : 'subscription_rescue_required'));
      }
      await this.deleteInternal(profile);
      await clearProfileCache(this.context.cacheDir);

      });
    });
  }

  /** 取走一次索引降级提示（页面用来提示用户，不重复弹出）。 */
  takeIndexWarning(): string {
    const warning = this.lastIndexWarning;
    this.lastIndexWarning = '';
    return warning;
  }

  private async listInternal(): Promise<ProfileStoreData> {
    await this.ensureDirectory();
    const indexText = await this.readTextIfExists(this.indexPath, MAX_INDEX_FILE_SIZE);
    const backupText = await this.readTextIfExists(this.backupIndexPath, MAX_INDEX_FILE_SIZE);
    // 恢复日志损坏不能阻断原索引的降级恢复；所有权不明确时保留正文。
    const pendingPath = this.profilesDir + '/restore.pending';
    if (await this.exists(pendingPath)) {
      const pendingText = await this.readTextIfExists(pendingPath, MAX_INDEX_FILE_SIZE);
      let pending: string[] | undefined = undefined;
      try {
        const parsed = JSON.parse(pendingText ?? 'null') as string[] | null;
        if (Array.isArray(parsed) && parsed.length <= 128 &&
          parsed.every((uid: string): boolean => typeof uid === 'string' && /^[a-z0-9_-]{1,80}$/i.test(uid))) {
          pending = parsed;
        }
      } catch (_) { /* malformed marker is not authority to delete any file */ }
      if (pending !== undefined && inspectIndexContent(indexText).valid) {
        const committed = JSON.parse(indexText ?? '') as ProfileStoreData;
        for (const uid of pending) {
          if (!committed.profiles.some((item: Profile) => item.uid === uid)) {
            await this.removeQuietly(this.profilePath(uid));
          }
        }
        await this.removeQuietly(pendingPath);
      } else if (pending === undefined) {
        try { await fileIo.rename(pendingPath, pendingPath + '.corrupt'); }
        catch (_) { /* keep diagnostics; normal index recovery still proceeds */ }
      }
      // A valid pending journal with a damaged primary stays for later reconciliation.
    }
    const fileNames = await this.listProfileFileNames();
    const plan = planIndexRecovery(indexText, backupText, fileNames);

    if (plan.action === 'use-index') {
      const store = JSON.parse(indexText ?? '') as ProfileStoreData;
      // 升级前删除的记录可能还在原子索引备份中。只按精确 uid 补充缺失名称，
      // 不用同名猜测、不复活配置、不覆盖已经保存的最后名称。返回的元数据随下次正常索引写入保存。
      if (backupText !== undefined && inspectIndexContent(backupText).valid) {
        const backup = JSON.parse(backupText) as ProfileStoreData;
        const retired = Array.isArray(store.retiredTrafficProfiles) ? store.retiredTrafficProfiles : [];
        const missing = backup.profiles.filter((item: Profile): boolean =>
          !store.profiles.some((live: Profile) => live.uid === item.uid) &&
          !retired.some((record: RetiredTrafficProfile) => record && record.uid === item.uid));
        if (missing.length > 0) {
          store.retiredTrafficProfiles = recordRetiredTrafficProfiles(retired, missing, Date.now());
        }
      }
      // 旧版本允许“有配置但没有当前配置”，这会让首页和代理页看起来像导入失败。
      // 自动选择第一个有效配置，同时修复已被删除的 current 指针。
      if (this.fixCurrent(store)) {
        await this.saveIndex(store);
      }
      return store;
    }

    if (plan.action === 'empty' && indexText === undefined && backupText === undefined) {
      // 全新安装：没有索引也没有备份，属于正常空库，不打警告也不创建文件。
      return { profiles: [], current: '' };
    }

    this.logRecovery(plan.action, plan.reason);
    if (plan.action === 'empty') {
      // 索引损坏且无可恢复的配置文件：保留现场，绝不清空 profiles 目录。
      await this.quarantineIndex();
      return { profiles: [], current: '' };
    }

    await this.quarantineIndex();
    let store: ProfileStoreData;
    if (plan.action === 'restore-backup') {
      store = JSON.parse(backupText ?? '') as ProfileStoreData;
    } else {
      store = this.buildStoreFromRecovered(plan.profiles);
    }
    this.fixCurrent(store);
    await this.saveIndex(store);
    return store;
  }

  private async importFromUrlInternal(url: string, allowInsecureHttp: boolean = false): Promise<Profile> {
    this.ensureSubscriptionUrl(url, allowInsecureHttp);
    const content = await this.download(url);
    const uid = this.newUid();
    const profile: Profile = {
      uid,
      type: ProfileType.Remote,
      name: this.nameFromUrl(url),
      file: `${uid}.yaml`,
      url,
      updated: Date.now(),
      extra: this.downloadedQuota
    };
    await this.saveNewProfile(profile, content);
    return profile;
  }

  /**
   * 从分享链接导入（ss / vmess / vless / trojan / hysteria2 / tuic / anytls）。
   * 链接本身不含订阅地址，转换出的 YAML 按本地配置保存。
   * 任何一条链接无效都会整体失败，不写入半份配置。
   */
  private async importFromShareLinksInternal(raw: string): Promise<Profile> {
    const result: ShareLinkResult = convertShareLinks(raw);
    const uid = this.newUid();
    const profile: Profile = {
      uid,
      type: ProfileType.Local,
      name: this.nameFromShareLinks(result),
      file: `${uid}.yaml`,
      desc: I18n.t('share_import_desc', result.count),
      updated: Date.now()
    };
    await this.saveNewProfile(profile, result.yaml);
    return profile;
  }

  private async importFromFileInternal(uri: string): Promise<Profile> {
    await this.ensureDirectory();
    // 先读取现有索引，再写入新的 YAML。顺序反过来的话，list() 会在索引尚未写入时
    // 把刚复制进来的文件当成“孤立配置”重建索引，导致同一 uid 出现两条记录。
    const store = await this.listInternal();
    const uid = this.newUid();
    const destination = this.profilePath(uid);
    let source: fileIo.File | undefined = undefined;
    try {
      source = await fileIo.open(uri, fileIo.OpenMode.READ_ONLY);
      // 先看源文件大小再复制，避免把超大文件完整拷进沙箱后才报错。
      const sourceStat = await fileIo.stat(source.fd);
      if (sourceStat.size > MAX_CONFIG_SIZE) {
        throw new Error(I18n.t('profile_repo_too_large'));
      }
      await fileIo.copyFile(source.fd, destination);
    } catch (error) {
      throw new Error(I18n.t('profile_repo_read_failed', (error as Error).message));
    } finally {
      if (source) {
        await this.closeFile(source);
      }
    }

    try {
      const content = await fileIo.readText(destination);
      const normalized = await this.normalizeSubscription(content);
      if (normalized !== content) {
        await this.writeText(destination, normalized);
      }
      const profile: Profile = {
        uid,
        type: ProfileType.Local,
        name: this.nameFromUri(uri),
        file: `${uid}.yaml`,
        updated: Date.now()
      };
      store.profiles.push(profile);
      if (store.current.length === 0) {
        store.current = profile.uid;
      }
      await this.saveIndex(store);
      return profile;
    } catch (error) {
      if (await this.exists(destination)) {
        try {
          await fileIo.unlink(destination);
        } catch (unlinkError) {
          console.warn('[ProfileRepository] 清理无效配置失败: ' + (unlinkError as Error).message);
        }
      }
      throw new Error((error as Error).message);
    }
  }

  async update(profile: Profile, allowInsecureHttp: boolean = false, automatic: boolean = false): Promise<Profile> {
    return profileQueue.run(async (): Promise<Profile> => {
      return this.withMutation(async (leaseToken: number): Promise<Profile> => {
      if (isProfileRestoreInProgress()) throw new Error(I18n.t('backup_requires_offline'));
      const store = await this.listInternal();
      const current = store.profiles.find((item: Profile) => item.uid === profile.uid);
      if (!current || current.type !== ProfileType.Remote || !current.url) {
        throw new Error(I18n.t('profile_repo_local_no_update'));
      }
      const subscriptionUrl = inspectSubscriptionUrl(current.url);
      if (automatic && (current.autoUpdate !== true || !subscriptionUrl.valid || !subscriptionUrl.secure ||
        !shouldCheckSubscription(current.lastCheckAt, Date.now()))) return current;
      this.ensureSubscriptionUrl(current.url, allowInsecureHttp);
      const lastGood = this.profilePath(current.uid) + '.last-good';
      // 上次恢复未确认（也可能是提交后强杀）的快照不能被下一次下载覆盖。
      // 没有证明正文与运行状态已经恢复前，保守拒绝本次更新并保留唯一救援副本。
      if (await this.exists(lastGood)) {
        if (await this.isCommittedSnapshot(current)) {
          try { await this.clearCommittedSnapshot(current); }
          catch (_) { throw new Error(I18n.t('subscription_cleanup_failed')); }
        } else throw new Error(I18n.t('subscription_rollback_failed'));
      }
      const original = JSON.parse(JSON.stringify(current)) as Profile;
      const previous = await fileIo.readText(this.profilePath(current.uid));
      const checkedAt = Date.now();
      let committed = false;
      let transactionId = '';
      let writeAttempted = false;
      let reloadAttempted = false;
      try {
        const content = await this.download(current.url);
        if (isProfileRestoreInProgress()) throw new Error(I18n.t('backup_requires_offline'));
        const quota = this.downloadedQuota;
        const unchanged = content === previous;
        if (!unchanged) {
          // 本次更新的已知可用正文单独保存，回滚绝不覆写这份快照。
          transactionId = this.newUid();
          await this.writeText(lastGood + '.commit', transactionId, true);
          if (await fileIo.readText(lastGood + '.commit') !== transactionId) throw new Error(I18n.t('subscription_rollback_failed'));
          // 提交身份还绑定已验证新正文，索引保存的异常窗口也不能误删唯一旧副本。
          await this.writeText(lastGood + '.applied', content, true);
          if (await fileIo.readText(lastGood + '.applied') !== content) throw new Error(I18n.t('subscription_rollback_failed'));
          await this.writeText(lastGood, previous, true);
          if (await fileIo.readText(lastGood) !== previous) {
            throw new Error(I18n.t('subscription_rollback_failed'));
          }
          writeAttempted = true;
          await this.writeProfileContent(current.uid, content);
          if (await fileIo.readText(this.profilePath(current.uid)) !== content) {
            throw new Error(I18n.t('subscription_rollback_failed'));
          }
          if (store.current === current.uid) {
            reloadAttempted = true;
            await ensureCoreProfile(this.context as common.UIAbilityContext, current.uid, true, false, leaseToken);
          }
        }
        current.lastCheckAt = checkedAt;
        current.lastCheckResult = unchanged ? 'unchanged' : 'updated';
        current.extra = quota;
        if (!unchanged) current.updated = Date.now();
        if (transactionId.length > 0) current.updateCommitId = transactionId;
        await this.saveIndex(store);
        committed = true;
        if (transactionId.length > 0) {
          try { await this.clearCommittedSnapshot(current); }
          catch (_) { /* 已提交内容绝不回滚：展示层由磁盘+提交身份显示清理待处理。 */ }
        }
        return current;
      } catch (error) {
        if (committed) throw error as Error;
        // 文件写入可能已 unlink 旧正文后抛错，不能靠“函数返回成功”判断是否修改过。
        let restored = true;
        if (writeAttempted) {
          let bytesRetained = false;
          try { bytesRetained = await fileIo.readText(this.profilePath(current.uid)) === previous; }
          catch (_) { /* 缺失或不可读时必须进入恢复，不能声称原文件仍在。 */ }
          if (!bytesRetained) {
            try { await this.writeProfileContent(current.uid, previous, true); }
            catch (_) { /* 最终以实际正文核验，不以写入调用返回值推断。 */ }
          }
          try { restored = await fileIo.readText(this.profilePath(current.uid)) === previous; }
          catch (_) { restored = false; }
          if (restored && reloadAttempted && store.current === current.uid) {
            try { await ensureCoreProfile(this.context as common.UIAbilityContext, current.uid, true, false, leaseToken); }
            catch (_) { restored = false; }
          }
        }
        original.lastCheckAt = checkedAt;
        original.lastCheckResult = restored ? 'failed-retained' : 'rollback-failed';
        store.profiles = store.profiles.map((item: Profile) => item.uid === current.uid ? original : item);
        try { await this.saveIndex(store); } catch { restored = false; }
        if (restored) {
          await this.removeQuietly(lastGood);
          if (!(await this.exists(lastGood))) {
            await this.removeQuietly(lastGood + '.commit');
            await this.removeQuietly(lastGood + '.applied');
          }
        }
        throw new Error(I18n.t(restored ? 'subscription_failed_retained' : 'subscription_rollback_failed'));
      }

      }, 0, automatic);
    });
  }

  async setAutomatic(uid: string, enabled: boolean): Promise<void> {
    return profileQueue.run(async (): Promise<void> => {
      return this.withMutation(async (leaseToken: number): Promise<void> => {
      if (isProfileRestoreInProgress()) throw new Error(I18n.t('backup_requires_offline'));
      const store = await this.listInternal();
      const item = store.profiles.find((value: Profile) => value.uid === uid);
      if (!item || item.type !== ProfileType.Remote) {
        throw new Error(I18n.t('profile_repo_local_no_update'));
      }
      const url = inspectSubscriptionUrl(item.url ?? '');
      if (enabled && (!url.valid || !url.secure)) {
        throw new Error(I18n.t('subscription_https_required'));
      }
      item.autoUpdate = enabled;
      await this.saveIndex(store);

      });
    });
  }

  async snapshotForBackup(maxTotalBytes: number): Promise<ProfileBackupSnapshot> {
    return profileQueue.run(async (): Promise<ProfileBackupSnapshot> => {
      const store = await this.listInternal();
      const entries: ProfileBackupEntry[] = [];
      let total = 0;
      for (const profile of store.profiles) {
        const stat = await fileIo.stat(this.profilePath(profile.uid));
        total += stat.size;
        if (stat.size > MAX_CONFIG_SIZE || total > maxTotalBytes) throw new Error(I18n.t('profile_repo_too_large'));
        entries.push({ profile: JSON.parse(JSON.stringify(profile)) as Profile,
          content: await fileIo.readText(this.profilePath(profile.uid)) });
      }
      return { current: store.current, entries };
    });
  }

  async restoreFromBackup(snapshot: ProfileBackupSnapshot, replace: boolean,
    beforeCommit?: () => Promise<void>): Promise<void> {
    return profileQueue.run(async (): Promise<void> => {
      if (!isProfileRestoreInProgress()) throw new Error(I18n.t('backup_requires_offline'));
      if (!snapshot || !Array.isArray(snapshot.entries) || snapshot.entries.length === 0 ||
        snapshot.entries.length > 128) throw new Error(I18n.t('backup_invalid'));
      const previous = await this.listInternal();
      if (replace) {
        for (const old of previous.profiles) {
          if (await this.exists(this.profilePath(old.uid) + '.last-good')) {
            throw new Error(I18n.t(await this.isCommittedSnapshot(old) ? 'subscription_cleanup_required' : 'subscription_rescue_required'));
          }
        }
      }
      const next: ProfileStoreData = { current: replace ? '' : previous.current,
        profiles: replace ? [] : previous.profiles.slice() };
      if (replace) {
        next.retiredTrafficProfiles = recordRetiredTrafficProfiles(previous.retiredTrafficProfiles,
          previous.profiles, Date.now());
      } else if (previous.retiredTrafficProfiles !== undefined) {
        next.retiredTrafficProfiles = previous.retiredTrafficProfiles;
      }
      const staged: string[] = [];
      const seen = new Set<string>();
      let total = 0;
      try {
        for (const entry of snapshot.entries) {
          const p = entry.profile;
          if (!validBackupProfile(p)) throw new Error(I18n.t('backup_invalid'));
          if (!p || typeof p.uid !== 'string' || seen.has(p.uid) || typeof p.name !== 'string' ||
            p.name.length === 0 || p.name.length > 80 || typeof entry.content !== 'string' ||
            (p.type !== ProfileType.Remote && p.type !== ProfileType.Local)) throw new Error(I18n.t('backup_invalid'));
          seen.add(p.uid);
          const size = new util.TextEncoder().encodeInto(entry.content).byteLength;
          total += size;
          if (size > MAX_CONFIG_SIZE || total > 24 * 1024 * 1024) throw new Error(I18n.t('profile_repo_too_large'));
          const content = await this.normalizeSubscription(entry.content);
          const uid = this.newUid();
          const imported: Profile = { uid, name: p.name, type: p.type, file: uid + '.yaml',
            url: p.type === ProfileType.Remote ? p.url : undefined, desc: p.desc,
            updated: p.updated, pinnedAt: p.pinnedAt, proxySelected: p.proxySelected, desktopRuleOverride: p.desktopRuleOverride, desktopConfigOverride: p.desktopConfigOverride, extra: p.extra, autoUpdate: false };
          if (imported.type === ProfileType.Remote) this.ensureSubscriptionUrl(imported.url ?? '', true);
          staged.push(uid);
          await this.writeText(this.profilesDir + '/restore.pending', JSON.stringify(staged), true);
          await this.writeProfileContent(uid, content);
          next.profiles.push(imported);
          if (!next.current && p.uid === snapshot.current) next.current = uid;
        }
        if (!next.current) next.current = next.profiles[0].uid;
        if (beforeCommit) await beforeCommit();
        await this.saveIndex(next);
      } catch (error) {
        for (const uid of staged) await this.removeQuietly(this.profilePath(uid));
        await this.removeQuietly(this.profilesDir + '/restore.pending');
        throw error as Error;
      }
      await this.removeQuietly(this.profilesDir + '/restore.pending');
      // 旧正文仅在新索引提交后清理；回收前先移为非 YAML，损坏索引重建也不复活。
      if (replace) {
        await clearProfileCache(this.context.cacheDir);
        for (const old of previous.profiles) {
          const path = this.profilePath(old.uid);
          if (await this.exists(path)) {
            try { await fileIo.rename(path, path + '.retired'); } catch (_) { /* retain old data if cleanup unavailable */ }
            await this.removeQuietly(path + '.retired');
          }
        }
        try { await this.writeText(this.backupIndexPath, JSON.stringify(next), true); } catch (_) { /* main index committed */ }
      }
    });
  }

  private async setCurrentInternal(uid: string): Promise<void> {
    const store = await this.listInternal();
    if (!store.profiles.some((profile: Profile) => profile.uid === uid)) {
      throw new Error(I18n.t('profile_repo_not_found'));
    }
    store.current = uid;
    await this.saveIndex(store);
  }

  /** 编辑配置元数据。远程配置可同时修改订阅地址，本地配置只修改名称与备注。 */
  private async updateMetadataInternal(uid: string, name: string, url: string, desc: string,
    allowInsecureHttp: boolean = false): Promise<Profile> {
    const normalizedName = name.trim();
    const normalizedUrl = url.trim();
    const normalizedDesc = desc.trim();
    if (normalizedName.length === 0) {
      throw new Error(I18n.t('profile_repo_name_empty'));
    }
    if (normalizedName.length > 80) {
      throw new Error(I18n.t('profile_repo_name_too_long'));
    }
    if (normalizedDesc.length > 500) {
      throw new Error(I18n.t('profile_repo_desc_too_long'));
    }

    const store = await this.listInternal();
    const profile = store.profiles.find((item: Profile) => item.uid === uid);
    if (!profile) {
      throw new Error(I18n.t('profile_repo_not_found'));
    }
    if (profile.type === ProfileType.Remote) {
      this.ensureSubscriptionUrl(normalizedUrl, allowInsecureHttp);
    }

    const updated: Profile = {
      autoUpdate: normalizedUrl === profile.url ? profile.autoUpdate : false,
      lastCheckAt: normalizedUrl === profile.url ? profile.lastCheckAt : undefined,
      lastCheckResult: normalizedUrl === profile.url ? profile.lastCheckResult : undefined,
      uid: profile.uid,
      type: profile.type,
      name: normalizedName,
      desc: normalizedDesc.length > 0 ? normalizedDesc : undefined,
      file: profile.file,
      url: profile.type === ProfileType.Remote ? normalizedUrl : profile.url,
      updated: profile.updated,
      extra: normalizedUrl === profile.url ? profile.extra : undefined,
      proxySelected: profile.proxySelected,
      desktopRuleOverride: profile.desktopRuleOverride,
      desktopConfigOverride: profile.desktopConfigOverride,
      updateCommitId: profile.updateCommitId
    };
    store.profiles = store.profiles.map((item: Profile) => item.uid === uid ? updated : item);
    await this.saveIndex(store);
    return updated;
  }

  /** 保存某个配置中代理组的节点选择，防止重载配置时回到默认节点。 */
  private async setProxySelectionInternal(uid: string, groupName: string, proxyName: string): Promise<void> {
    const store = await this.listInternal();
    const profile = store.profiles.find((item: Profile) => item.uid === uid);
    if (!profile) {
      throw new Error(I18n.t('profile_repo_not_found'));
    }
    const selected: Record<string, string> = profile.proxySelected ?? {};
    selected[groupName] = proxyName;
    profile.proxySelected = selected;
    await this.saveIndex(store);
  }

  private async deleteInternal(profile: Profile): Promise<void> {
    const store = await this.listInternal();
    // 以仓库最新名称为准，不使用可能已改名的 UI 旧对象。
    const removed = store.profiles.filter((item: Profile) => item.uid === profile.uid);
    store.retiredTrafficProfiles = recordRetiredTrafficProfiles(store.retiredTrafficProfiles, removed, Date.now());
    store.profiles = store.profiles.filter((item: Profile) => item.uid !== profile.uid);
    if (store.current === profile.uid) {
      store.current = store.profiles.length > 0 ? store.profiles[0].uid : '';
    }
    // 先保存索引再删文件：中途崩溃最多留下一个孤立 yaml，不会出现“索引里有、文件没了”。
    await this.saveIndex(store);
    const path = this.profilePath(profile.uid);
    if (await this.exists(path)) {
      try {
        await fileIo.unlink(path);
      } catch (error) {
        console.warn('[ProfileRepository] 删除配置文件失败: ' + (error as Error).message);
      }
    }
  }

  private async saveNewProfile(profile: Profile, content: string): Promise<void> {
    await this.ensureDirectory();
    // 同样先读索引再写 YAML：避免 list() 把尚未登记的新文件当成孤立配置重建索引。
    const store = await this.listInternal();
    await this.writeProfileContent(profile.uid, content);
    store.profiles.push(profile);
    if (store.current.length === 0) {
      store.current = profile.uid;
    }
    await this.saveIndex(store);
  }

  /**
   * 原子写入配置正文：临时文件 + fsync + 备份 + rename。
   * 订阅更新失败时保留旧 YAML，避免 TRUNC 覆盖后留下半份配置。
   */
  private async writeProfileContent(uid: string, content: string, restoring: boolean = false): Promise<void> {
    const target = this.profilePath(uid);
    const temporary = `${target}.tmp`;
    const backup = restoring ? `${target}.last-good` : `${target}.bak`;
    let targetUnlinked = false;
    try {
      await this.writeText(temporary, content, true);
      if (!restoring && await this.exists(target)) {
        try {
          await fileIo.copyFile(target, backup);
        } catch (backupError) {
          // 无法创建回退副本时禁止进入破坏性的 unlink 回退。
          throw backupError as Error;
        }
      }
      try {
        await fileIo.rename(temporary, target);
      } catch (renameError) {
        if ((renameError as BusinessError).code !== 13900015) {
          throw renameError as Error;
        }
        if (await this.exists(target) && !(await this.exists(backup))) {
          throw new Error(I18n.t('subscription_rollback_failed'));
        }
        try {
          await fileIo.unlink(target);
          targetUnlinked = true;
        } catch (unlinkError) {
          // 目标不存在时继续尝试 rename。
        }
        await fileIo.rename(temporary, target);
      }
    } catch (error) {
      // 覆盖式 rename 的退回路径已删掉旧文件；从本次刚写的备份恢复。
      if (targetUnlinked && await this.exists(backup)) {
        try {
          await fileIo.copyFile(backup, target);
        } catch (restoreError) {
          console.warn('[ProfileRepository] 恢复配置备份失败: ' + (restoreError as Error).message);
        }
      }
      await this.removeQuietly(temporary);
      throw error as Error;
    }
  }

  /**
   * 下载订阅：默认 HTTPS；流式接收并按 Content-Length / 已收字节数双重限额，
   * 不把完整响应读进内存后再判断大小；错误信息不包含带凭据或 token 的 URL。
   * 先用标准 Clash UA；若响应内容不是可用配置，再依次尝试备用 UA。
   */
  private async download(url: string): Promise<string> {
    let firstContentError: Error | undefined = undefined;
    for (let i = 0; i < SUBSCRIPTION_USER_AGENTS.length; i++) {
      const content = await this.requestSubscription(url, SUBSCRIPTION_USER_AGENTS[i]);
      try {
        // 在 try 内等待异步 YAML 校验，失败时才能继续尝试下一个 UA。
        return await this.normalizeSubscription(content);
      } catch (error) {
        const contentError = error instanceof Error ? error : new Error(String(error));
        if (firstContentError === undefined) {
          firstContentError = contentError;
        }
        // 仅内容不符合时重试下一个 UA；网络、超时、大小与重定向错误已由
        // requestSubscription 直接抛出，不会重复请求。
      }
    }
    throw firstContentError ?? new Error(I18n.t('profile_content_empty'));
  }

  /** 用指定 User-Agent 下载一次订阅正文，并保留本次响应的流量用量头。 */
  private async requestSubscription(url: string, userAgent: string): Promise<string> {
    this.downloadedQuota = undefined;
    const request = http.createHttp();
    const chunks: ArrayBuffer[] = [];
    let receivedBytes = 0;
    let sizeProblem = '';
    try {
      request.on('headersReceive', (header: Object) => {
        const quota = parseSubscriptionQuota(header);
        this.downloadedQuota = quota === undefined ? undefined : {
          upload: quota.upload, download: quota.download, total: quota.total, expire: quota.expire
        };
        if (sizeProblem.length > 0) {
          return;
        }
        const verdict = checkDownloadSize(parseContentLength(header), 0, MAX_CONFIG_SIZE);
        if (verdict.exceeded) {
          sizeProblem = verdict.reason;
          request.destroy();
        }
      });
      request.on('dataReceive', (chunk: ArrayBuffer) => {
        if (sizeProblem.length > 0) {
          return;
        }
        receivedBytes += chunk.byteLength;
        const verdict = checkDownloadSize(-1, receivedBytes, MAX_CONFIG_SIZE);
        if (verdict.exceeded) {
          sizeProblem = verdict.reason;
          request.destroy();
          return;
        }
        chunks.push(chunk);
      });
      const responseCode = await request.requestInStream(url, {
        method: http.RequestMethod.GET,
        connectTimeout: 15000,
        readTimeout: 30000,
        usingCache: false,
        maxRedirects: 0,
        header: { 'User-Agent': userAgent }
      });
      if (sizeProblem.length > 0) {
        throw new Error(sizeProblem);
      }
      if (responseCode >= 300 && responseCode < 400) {
        throw new Error(I18n.t('profile_repo_redirect_blocked'));
      }
      if (responseCode < 200 || responseCode >= 300) {
        throw new Error(I18n.t('profile_repo_http_status', String(responseCode)));
      }
    } catch (error) {
      if (sizeProblem.length > 0) {
        throw new Error(sizeProblem);
      }
      const detail = this.safeErrorMessage(error);
      // 网络层超时不是订阅格式错误；在本地化提示中区分两者，不暴露订阅地址。
      const rawMessage = ((error as Error).message ?? '').toLowerCase();
      if (rawMessage.includes('timeout') || rawMessage.includes('timed out')) {
        console.error('[ProfileRepository] 订阅下载超时');
        throw new Error(I18n.t('profile_repo_download_timeout'));
      }
      console.error('[ProfileRepository] 订阅下载失败: ' + detail);
      throw new Error(I18n.t('profile_repo_download_failed', detail));
    } finally {
      request.destroy();
    }
    // 网络与大小限制都通过后再做配置语义校验：内容不合格时直接提示内容问题，
    // 不会被“下载配置失败”前缀掩盖，也避免把校验错误当成网络错误记日志。
    return this.decodeChunks(chunks);
  }

  private decodeChunks(chunks: ArrayBuffer[]): string {
    let total = 0;
    for (let i = 0; i < chunks.length; i++) {
      total += chunks[i].byteLength;
    }
    const merged = new Uint8Array(total);
    let offset = 0;
    for (let i = 0; i < chunks.length; i++) {
      merged.set(new Uint8Array(chunks[i]), offset);
      offset += chunks[i].byteLength;
    }
    return util.TextDecoder.create('utf-8').decodeToString(merged);
  }

  /** 脱敏后的错误文本：URL 会被替换成 [url]，避免把 user:pass / query token 带进日志和界面。 */
  private safeErrorMessage(error: Object): string {
    const raw = (error as Error).message ?? '';
    const sanitized = sanitizeLogPayload(raw).trim();
    return sanitized.length > 0 ? sanitized : I18n.t('profile_repo_network_failed');
  }

  /** 订阅正文可能是 Clash YAML，也可能是（base64 编码的）分享链接列表，后者先转成 YAML。 */
  private async normalizeSubscription(content: string): Promise<string> {
    if (content.length === 0) {
      throw new Error(I18n.t('profile_content_empty'));
    }
    if (content.length > MAX_CONFIG_SIZE) {
      throw new Error(I18n.t('profile_repo_too_large'));
    }
    if (isShareLinkPayload(content)) {
      return convertShareLinks(content).yaml;
    }
    const responseIssue = subscriptionResponseIssue(content);
    if (responseIssue.length > 0) throw new Error(responseIssue);
    await this.validateConfigContent(content);
    return content;
  }

  /** 解析真实 YAML 结构，不再用字符串包含判断；空壳/注释掉的假关键字都会被拒绝。 */
  private async validateConfigContent(content: string): Promise<void> {
    if (content.length === 0) {
      throw new Error(I18n.t('profile_content_empty'));
    }
    if (content.length > MAX_CONFIG_SIZE) {
      throw new Error(I18n.t('profile_repo_too_large'));
    }
    const startedAt = Date.now();
    const check = await inspectConfigContentAsync(content);
    console.info(`[ProfileRepository] 配置结构校验完成，耗时 ${Date.now() - startedAt} ms`);
    if (!check.valid) {
      throw new Error(I18n.t('profile_repo_invalid_yaml', check.reason));
    }
  }

  private ensureSubscriptionUrl(url: string, allowInsecureHttp: boolean): void {
    const info = inspectSubscriptionUrl(url, allowInsecureHttp);
    if (!info.valid) {
      throw new Error(info.reason);
    }
  }

  private async ensureDirectory(): Promise<void> {
    if (!(await this.exists(this.profilesDir))) {
      try {
        await fileIo.mkdir(this.profilesDir, true);
      } catch (error) {
        if (!(await this.exists(this.profilesDir))) {
          throw new Error(I18n.t('profile_repo_mkdir_failed', (error as Error).message));
        }
      }
    }
  }

  /**
   * 原子保存索引：先写同目录临时文件并 fsync，再备份旧索引为 index.json.bak，
   * 最后 rename 覆盖。任何一步失败都不会破坏现有 index.json。
   */
  private async saveIndex(store: ProfileStoreData): Promise<void> {
    const content = JSON.stringify(store);
    if (new util.TextEncoder().encodeInto(content).byteLength > MAX_INDEX_FILE_SIZE) {
      throw new Error(I18n.t('profile_repo_too_large'));
    }
    let indexRemoved = false;
    try {
      await this.writeText(this.tempIndexPath, content, true);
      if (await this.exists(this.indexPath)) {
        try {
          await fileIo.copyFile(this.indexPath, this.backupIndexPath);
        } catch (backupError) {
          // 备份失败不阻断保存：旧索引还在，下次成功保存会重新生成备份。
          throw backupError as Error;
        }
      }
      try {
        await fileIo.rename(this.tempIndexPath, this.indexPath);
      } catch (renameError) {
        // 个别文件系统不允许 rename 覆盖已有文件：退回“先删旧文件再改名”。
        // 这个短暂窗口内崩溃会丢主索引，但 index.json.bak 仍在，下次启动自动恢复。
        const code = (renameError as BusinessError).code;
        if (code !== 13900015) {
          throw renameError as Error;
        }
        if (await this.exists(this.indexPath)) {
          await fileIo.unlink(this.indexPath);
          indexRemoved = true;
        }
        await fileIo.rename(this.tempIndexPath, this.indexPath);
      }
    } catch (error) {
      if (indexRemoved && await this.exists(this.backupIndexPath)) {
        try { await fileIo.copyFile(this.backupIndexPath, this.indexPath); } catch (_) { /* startup recovery retains backup */ }
      }
      console.error('[ProfileRepository] 保存配置索引失败: ' + (error as Error).message);
      await this.removeQuietly(this.tempIndexPath);
      throw new Error(I18n.t('profile_repo_index_save_failed'));
    }
  }

  /** 只允许 rename 成功后写入完成；requiredSync=true 时在关闭前 fsync。 */
  private async writeText(path: string, content: string, requiredSync: boolean = false): Promise<void> {
    let file: fileIo.File | undefined = undefined;
    try {
      file = await fileIo.open(path,
        fileIo.OpenMode.WRITE_ONLY | fileIo.OpenMode.CREATE | fileIo.OpenMode.TRUNC);
      await fileIo.write(file.fd, content);
      if (requiredSync) {
        await fileIo.fsync(file.fd);
      }
    } catch (error) {
      throw new Error(I18n.t('profile_repo_write_failed', (error as Error).message));
    } finally {
      if (file) {
        await this.closeFile(file);
      }
    }
  }

  private async readTextIfExists(path: string, maxSize: number): Promise<string | undefined> {
    if (!(await this.exists(path))) {
      return undefined;
    }
    try {
      const stat = await fileIo.stat(path);
      if (stat.size > maxSize) {
        console.warn('[ProfileRepository] 索引文件异常过大，按损坏处理: ' + path);
        return '';
      }
      return await fileIo.readText(path);
    } catch (error) {
      // 读失败与“文件不存在”必须区分：返回空串按损坏处理，让 list() 走备份恢复/重建，
      // 而不是误判为全新空库（那样既不会清空数据，也不会尝试恢复用户配置）。
      console.warn('[ProfileRepository] 读取索引文件失败，按损坏处理: ' + (error as Error).message);
      return '';
    }
  }

  private async listProfileFileNames(): Promise<string[]> {
    try {
      return await fileIo.listFile(this.profilesDir);
    } catch (error) {
      console.warn('[ProfileRepository] 列出配置文件失败: ' + (error as Error).message);
      return [];
    }
  }

  /** 把损坏的索引移到 index.json.corrupt 留作现场，配置文件本身不动。 */
  private async quarantineIndex(): Promise<void> {
    try {
      if (!(await this.exists(this.indexPath))) {
        return;
      }
      await this.removeQuietly(this.corruptIndexPath);
      await fileIo.rename(this.indexPath, this.corruptIndexPath);
      console.warn('[ProfileRepository] 损坏的配置索引已保留为 index.json.corrupt，配置文件未删除');
    } catch (error) {
      console.warn('[ProfileRepository] 隔离损坏索引失败: ' + (error as Error).message);
    }
  }

  private async removeQuietly(path: string): Promise<void> {
    try {
      if (await this.exists(path)) {
        await fileIo.unlink(path);
      }
    } catch (error) {
      console.warn('[ProfileRepository] 清理文件失败: ' + (error as Error).message);
    }
  }

  private logRecovery(action: string, message: string): void {
    // 每次读取到损坏都落一条日志（便于排查反复损坏/文件缺失），但同类提示只向页面抛一次，避免连续弹 toast。
    console.warn('[ProfileRepository] ' + message);
    const key = action + '|' + message;
    if (this.recoveryLogKey !== key) {
      this.recoveryLogKey = key;
      this.lastIndexWarning = message;
    }
  }

  private buildStoreFromRecovered(recovered: RecoveredProfile[]): ProfileStoreData {
    const profiles: Profile[] = [];
    for (let i = 0; i < recovered.length; i++) {
      const item = recovered[i];
      profiles.push({
        uid: item.uid,
        type: ProfileType.Local,
        name: I18n.t('profile_repo_recovered_name', i + 1),
        file: item.file,
        updated: 0
      });
    }
    return {
      profiles: profiles,
      current: profiles.length > 0 ? profiles[0].uid : ''
    };
  }

  private fixCurrent(store: ProfileStoreData): boolean {
    if (store.profiles.length > 0 &&
      !store.profiles.some((profile: Profile) => profile.uid === store.current)) {
      store.current = store.profiles[0].uid;
      return true;
    }
    return false;
  }

  private async exists(path: string): Promise<boolean> {
    try {
      return await fileIo.access(path);
    } catch (error) {
      return false;
    }
  }

  private async closeFile(file: fileIo.File): Promise<void> {
    try {
      await fileIo.close(file);
    } catch (error) {
      console.warn('[ProfileRepository] 关闭文件失败: ' + (error as Error).message);
    }
  }

  private profilePath(uid: string): string {
    return `${this.profilesDir}/${uid}.yaml`;
  }

  private newUid(): string {
    return `${Date.now()}-${Math.floor(Math.random() * 1000000)}`;
  }

  /** 名称只取可信、无凭据的主机标识，绝不用整条 URL 或可能含路径的字符串。 */
  private nameFromUrl(url: string): string {
    const info = inspectSubscriptionUrl(url, true);
    return info.host.length > 0 ? info.host : I18n.t('profile_repo_remote_default');
  }

  private nameFromShareLinks(result: ShareLinkResult): string {
    if (result.count === 1 && result.firstName.length > 0) {
      return result.firstName;
    }
    return result.firstName.length > 0 ?
      I18n.t('profile_repo_share_multi', result.firstName, result.count) : I18n.t('profile_repo_share_default');
  }

  private nameFromUri(uri: string): string {
    const encoded = uri.substring(uri.lastIndexOf('/') + 1);
    try {
      const decoded = decodeURIComponent(encoded);
      return decoded.length > 0 ? decoded : I18n.t('config_type_local');
    } catch (error) {
      return encoded.length > 0 ? encoded : I18n.t('config_type_local');
    }
  }
}
