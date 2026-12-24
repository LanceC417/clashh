// 本机加密备份：只使用系统选择器，不联网、不恢复 VPN 意图或流量账本。
import { common } from '@kit.AbilityKit';
import { preferences } from '@kit.ArkData';
import { fileIo } from '@kit.CoreFileKit';
import { util } from '@kit.ArkTS';
import { ProfileRepository, ProfileBackupSnapshot } from './ProfileRepository';
import { BACKUP_MAX_FILE, BACKUP_MAX_PAYLOAD, BACKUP_MAX_PROFILES, BackupSettings, validBackupSettings, validBackupPassword, validBackupUid, validBackupProfile, validBackupTimestamp, backupPayloadFits, BACKUP_MAX_PROFILE_BYTES } from './BackupFormat';
import { sealBackup, openBackup } from './BackupCrypto';
import { beginProfileRestore, endProfileRestore } from './BackupRestoreGate';
import { VpnControlService } from './VpnControlService';
import { VpnSessionStore } from './VpnSessionStore';
import { isOwnVpnActive } from './VpnNetworkStatus';
import { awaitWarmUp, resetWarmUp } from './CoreSession';
import { inspectConfigContent } from './ProfileInput';

export interface BackupDocument {
  version: number;
  createdAt: number;
  profiles: ProfileBackupSnapshot;
  settings: BackupSettings;
}

/** 桌面本地代理不经过系统 VPN；由桌面宿主注册额外的真实离线检查，手机路径保持空。 */
export type BackupExtraOfflineGuard = () => Promise<void>;
let extraOfflineGuard: BackupExtraOfflineGuard | null = null;

export function setBackupExtraOfflineGuard(guard: BackupExtraOfflineGuard | null): void {
  extraOfflineGuard = guard;
}

/** 仅用于测试回滚分支的故障点；不接收密码、设置值或文件内容。 */
export type BackupFaultPoint = 'after_settings_applied' | 'before_settings_rollback';
export type BackupFaultInjector = (point: BackupFaultPoint) => void;
// 默认关闭，仅在当前进程内生效，不持久化，也没有任何界面入口。生产路径不注册时行为完全不变。
let backupFaultInjector: BackupFaultInjector | null = null;

export function setBackupFaultInjectorForTest(injector: BackupFaultInjector | null): void {
  backupFaultInjector = injector;
}

function injectBackupFault(point: BackupFaultPoint): void {
  if (backupFaultInjector !== null) backupFaultInjector(point);
}

export class BackupService {
  private context: common.UIAbilityContext;
  constructor(context: common.UIAbilityContext) { this.context = context; }

  private async settings(): Promise<BackupSettings> {
    try {
      const s = await preferences.getPreferences(this.context, { name: 'clashh_settings' });
      const result: BackupSettings = { language: String(await s.get('language', 'auto')), theme: String(await s.get('theme', 'auto')),
        dns: String(await s.get('dns', '')), mixedPort: Number(await s.get('mixedPort', 7890)),
        mode: String(await s.get('mode', '')), domesticDirect: Boolean(await s.get('domesticDirect', true)) };
      if (extraOfflineGuard !== null) result.desktopMtu = Number(await s.get('desktopMtu', 1400));
      return result;
    } catch (error) {
      // 上层负责提示/回滚，保留原始异常，不能将失败当成成功。
      throw error as Error;
    }
  }

  private async putSettings(value: BackupSettings, requireSupported: boolean): Promise<void> {
    if (requireSupported && !validBackupSettings(value)) throw new Error('backup_invalid');
    // 仅六个通用键和可选 PC MTU；旧备份未含 MTU 时保留本机值，手机始终忽略。
    const whitelisted: BackupSettings = {
      language: value.language, theme: value.theme, dns: value.dns,
      mixedPort: value.mixedPort, mode: value.mode, domesticDirect: value.domesticDirect
    };
    try {
      const s = await preferences.getPreferences(this.context, { name: 'clashh_settings' });
      await s.put('language', whitelisted.language);
      await s.put('theme', whitelisted.theme);
      await s.put('dns', whitelisted.dns);
      await s.put('mixedPort', whitelisted.mixedPort);
      await s.put('mode', whitelisted.mode);
      await s.put('domesticDirect', whitelisted.domesticDirect);
      if (extraOfflineGuard !== null && value.desktopMtu !== undefined) await s.put('desktopMtu', value.desktopMtu);
      await s.flush();
    } catch (error) {
      // 上层负责提示/回滚，保留原始异常，不能将失败当成成功。
      throw error as Error;
    }
  }

  async exportBytes(password: string): Promise<Uint8Array> {
    if (!validBackupPassword(password)) throw new Error('backup_password_rule');
    const doc: BackupDocument = { version: 1, createdAt: Date.now(),
      profiles: await new ProfileRepository(this.context).snapshotForBackup(BACKUP_MAX_PAYLOAD), settings: await this.settings() };
    this.validate(doc);
    const plain = new util.TextEncoder().encodeInto(JSON.stringify(doc));
    try {
      if (!backupPayloadFits(plain.byteLength)) throw new Error('backup_too_large');
      return await sealBackup(plain, password);
    } finally { plain.fill(0); }
  }

  async importBytes(bytes: Uint8Array, password: string): Promise<BackupDocument> {
    if (!validBackupPassword(password)) throw new Error('backup_password_rule');
    const plain = await openBackup(bytes, password);
    try {
      const doc = JSON.parse(util.TextDecoder.create('utf-8', { fatal: true }).decodeToString(plain)) as BackupDocument;
      this.validate(doc);
      return doc;
    } catch (error) {
      // 校验得出的超限是明确错误，不能被 JSON 解码的兜底误报为格式损坏。
      if ((error as Error).message === 'backup_too_large') throw error as Error;
      throw new Error('backup_invalid');
    } finally { plain.fill(0); }
  }

  /** 只测量 UTF-8 长度；明文编码副本用完立即清零，不保留引用。 */
  private encodedLength(value: string): number {
    const encoded = new util.TextEncoder().encodeInto(value);
    try { return encoded.byteLength; } finally { encoded.fill(0); }
  }

  private validate(doc: BackupDocument): void {
    if (!doc || doc.version !== 1 || !validBackupTimestamp(doc.createdAt) || !validBackupSettings(doc.settings) ||
      !doc.profiles || !Array.isArray(doc.profiles.entries) || doc.profiles.entries.length === 0 ||
      doc.profiles.entries.length > BACKUP_MAX_PROFILES) throw new Error('backup_invalid');
    const seen = new Set<string>();
    for (const entry of doc.profiles.entries) {
      if (!entry || !validBackupProfile(entry.profile) || !validBackupUid(entry.profile.uid) || seen.has(entry.profile.uid) ||
        typeof entry.content !== 'string' ||
        this.encodedLength(entry.content) > BACKUP_MAX_PROFILE_BYTES || !inspectConfigContent(entry.content).valid) throw new Error('backup_invalid');
      seen.add(entry.profile.uid);
    }
    if (typeof doc.profiles.current !== 'string') throw new Error('backup_invalid');
    if (doc.profiles.current !== '' && !seen.has(doc.profiles.current)) throw new Error('backup_invalid');
    const bytes = new util.TextEncoder().encodeInto(JSON.stringify(doc));
    try {
      if (!backupPayloadFits(bytes.byteLength)) throw new Error('backup_too_large');
    } finally { bytes.fill(0); }
  }

  private async assertOffline(): Promise<void> {
    if (VpnControlService.isConnecting() || await isOwnVpnActive() !== false ||
      (await new VpnSessionStore(this.context).read()).desired) throw new Error('backup_requires_offline');
    if (extraOfflineGuard !== null) await extraOfflineGuard();
  }

  async restore(doc: BackupDocument, replace: boolean): Promise<void> {
    this.validate(doc);
    if (!beginProfileRestore()) throw new Error('backup_busy');
    try {
      await awaitWarmUp();
      await this.assertOffline();
      const oldSettings = await this.settings();
      let settingsChanged = false;
      try {
        await new ProfileRepository(this.context).restoreFromBackup(doc.profiles, replace, async (): Promise<void> => {
          await this.assertOffline();
          if (replace) {
            settingsChanged = true;
            await this.putSettings(doc.settings, true);
            injectBackupFault('after_settings_applied');
          }
        });
      } catch (error) {
        if (settingsChanged) {
          try {
            injectBackupFault('before_settings_rollback');
            // 回滚写回先前快照，不要求旧值恰好能作为合法备份值；仍只触碰固定六键。
            await this.putSettings(oldSettings, false);
          } catch (_) { throw new Error('backup_settings_rollback_failed'); }
        }
        throw error as Error;
      }
      resetWarmUp();
    } finally { endProfileRestore(); }
  }

  async readFile(uri: string): Promise<Uint8Array> {
    let data: Uint8Array | null = null;
    try {
      const f = await fileIo.open(uri, fileIo.OpenMode.READ_ONLY);
      try {
        const stat = await fileIo.stat(f.fd);
        if (!Number.isInteger(stat.size) || stat.size <= 0) throw new Error('backup_invalid');
        if (stat.size > BACKUP_MAX_FILE) throw new Error('backup_too_large');
        const buffer = new Uint8Array(stat.size);
        data = buffer;
        let offset = 0;
        while (offset < buffer.length) {
          const chunk = new ArrayBuffer(Math.min(256 * 1024, buffer.length - offset));
          try {
            const read = await fileIo.read(f.fd, chunk);
            if (read <= 0 || read > chunk.byteLength) throw new Error('backup_invalid');
            buffer.set(new Uint8Array(chunk, 0, read), offset);
            offset += read;
          } finally { new Uint8Array(chunk).fill(0); }
        }
        return buffer;
      } finally { await fileIo.close(f); }
    } catch (error) {
      // 读取、关闭失败都不得把未完成或已失效的密文缓冲留给调用方。
      if (data !== null) data.fill(0);
      throw error as Error;
    }
  }

  async writeFile(uri: string, bytes: Uint8Array): Promise<void> {
    if (bytes.length === 0) throw new Error('backup_invalid');
    if (bytes.length > BACKUP_MAX_FILE) throw new Error('backup_too_large');
    try {
      const f = await fileIo.open(uri, fileIo.OpenMode.READ_WRITE | fileIo.OpenMode.CREATE | fileIo.OpenMode.TRUNC);
      try {
        let offset = 0;
        while (offset < bytes.length) {
          const part = bytes.slice(offset, Math.min(offset + 256 * 1024, bytes.length));
          try {
            const written = await fileIo.write(f.fd, part.buffer as ArrayBuffer);
            if (written <= 0 || written > part.length) throw new Error('backup_write_failed');
            offset += written;
          } finally { part.fill(0); }
        }
        await fileIo.fsync(f.fd);
      } finally { await fileIo.close(f); }
    } catch (error) {
      throw error as Error;
    }
  }
}
