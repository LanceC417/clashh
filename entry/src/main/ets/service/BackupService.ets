// 本机加密备份：只使用系统选择器，不联网、不恢复 VPN 意图或流量账本。
import { common, ConfigurationConstant } from '@kit.AbilityKit';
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
import { inspectConfigContentAsync } from './ProfileInput';

export interface BackupDocument {
  version: number;
  createdAt: number;
  profiles: ProfileBackupSnapshot;
  settings: BackupSettings;
}

export class BackupService {
  private context: common.UIAbilityContext;
  constructor(context: common.UIAbilityContext) { this.context = context; }

  private async settings(): Promise<BackupSettings> {
    try {
      const s = await preferences.getPreferences(this.context, { name: 'clashh_settings' });
      return { language: String(await s.get('language', 'auto')), theme: String(await s.get('theme', 'auto')),
        dns: String(await s.get('dns', '')), mixedPort: Number(await s.get('mixedPort', 7890)),
        mode: String(await s.get('mode', '')), domesticDirect: Boolean(await s.get('domesticDirect', true)) };
    } catch (error) {
      // 上层负责提示/回滚，保留原始异常，不能将失败当成成功。
      throw error as Error;
    }
  }

  private async putSettings(value: BackupSettings): Promise<void> {
    try {
      const s = await preferences.getPreferences(this.context, { name: 'clashh_settings' });
      await s.put('language', value.language);
      await s.put('theme', value.theme);
      await s.put('dns', value.dns);
      await s.put('mixedPort', value.mixedPort);
      await s.put('mode', value.mode);
      await s.put('domesticDirect', value.domesticDirect);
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
    const plain = await this.validate(doc);
    try {
      return await sealBackup(plain, password);
    } finally { plain.fill(0); }
  }

  async importBytes(bytes: Uint8Array, password: string): Promise<BackupDocument> {
    if (!validBackupPassword(password)) throw new Error('backup_password_rule');
    const plain = await openBackup(bytes, password);
    try {
      const doc = JSON.parse(util.TextDecoder.create('utf-8', { fatal: true }).decodeToString(plain)) as BackupDocument;
      const checked = await this.validate(doc);
      checked.fill(0);
      return doc;
    } catch (_) { throw new Error('backup_invalid'); } finally { plain.fill(0); }
  }

  private async validate(doc: BackupDocument): Promise<Uint8Array> {
    if (!doc || doc.version !== 1 || !validBackupTimestamp(doc.createdAt) || !validBackupSettings(doc.settings) ||
      !doc.profiles || !Array.isArray(doc.profiles.entries) || doc.profiles.entries.length === 0 ||
      doc.profiles.entries.length > BACKUP_MAX_PROFILES) throw new Error('backup_invalid');
    const seen = new Set<string>();
    const encoder = new util.TextEncoder();
    for (const entry of doc.profiles.entries) {
      if (!entry || !validBackupProfile(entry.profile) || !validBackupUid(entry.profile.uid) || seen.has(entry.profile.uid) ||
        typeof entry.content !== 'string' ||
        encoder.encodeInto(entry.content).byteLength > BACKUP_MAX_PROFILE_BYTES) throw new Error('backup_invalid');
      const check = await inspectConfigContentAsync(entry.content);
      if (!check.valid) throw new Error('backup_invalid');
      seen.add(entry.profile.uid);
    }
    if (typeof doc.profiles.current !== 'string') throw new Error('backup_invalid');
    if (doc.profiles.current !== '' && !seen.has(doc.profiles.current)) throw new Error('backup_invalid');
    const bytes = encoder.encodeInto(JSON.stringify(doc));
    if (!backupPayloadFits(bytes.byteLength)) {
      bytes.fill(0);
      throw new Error('backup_too_large');
    }
    return bytes;
  }

  private applyRestoredTheme(theme: string): void {
    try {
      let mode: ConfigurationConstant.ColorMode;
      if (theme === 'dark') mode = ConfigurationConstant.ColorMode.COLOR_MODE_DARK;
      else if (theme === 'light') mode = ConfigurationConstant.ColorMode.COLOR_MODE_LIGHT;
      else mode = ConfigurationConstant.ColorMode.COLOR_MODE_NOT_SET;
      this.context.getApplicationContext().setColorMode(mode);
    } catch (_) {}
  }

  private async assertOffline(): Promise<void> {
    if (VpnControlService.isConnecting() || await isOwnVpnActive() !== false ||
      (await new VpnSessionStore(this.context).read()).desired) throw new Error('backup_requires_offline');
  }

  async restore(doc: BackupDocument, replace: boolean): Promise<void> {
    (await this.validate(doc)).fill(0);
    if (!beginProfileRestore()) throw new Error('backup_busy');
    try {
      await VpnControlService.waitForProfileRestoreIdle();
      await awaitWarmUp();
      await this.assertOffline();
      const oldSettings = await this.settings();
      let settingsChanged = false;
      try {
        await new ProfileRepository(this.context).restoreFromBackup(doc.profiles, replace, async (): Promise<void> => {
          await this.assertOffline();
          if (replace) {
            settingsChanged = true;
            await this.putSettings(doc.settings);
          }
        });
      } catch (error) {
        if (settingsChanged) {
          try { await this.putSettings(oldSettings); } catch (_) { throw new Error('backup_settings_rollback_failed'); }
        }
        throw error as Error;
      }
      if (replace) {
        this.applyRestoredTheme(doc.settings.theme);
      }
      resetWarmUp();
    } finally { endProfileRestore(); }
  }

  async readFile(uri: string): Promise<Uint8Array> {
    try {
      const f = await fileIo.open(uri, fileIo.OpenMode.READ_ONLY);
      try {
        const stat = await fileIo.stat(f.fd);
        if (stat.size <= 0 || stat.size > BACKUP_MAX_FILE) throw new Error('backup_too_large');
        const data = new Uint8Array(stat.size);
        let offset = 0;
        while (offset < data.length) {
          const chunk = new ArrayBuffer(Math.min(256 * 1024, data.length - offset));
          const read = await fileIo.read(f.fd, chunk);
          if (read <= 0) throw new Error('backup_invalid');
          data.set(new Uint8Array(chunk, 0, read), offset);
          offset += read;
        }
        return data;
      } finally { await fileIo.close(f); }
    } catch (error) {
      throw error as Error;
    }
  }

  async writeFile(uri: string, bytes: Uint8Array): Promise<void> {
    try {
      const f = await fileIo.open(uri, fileIo.OpenMode.READ_WRITE | fileIo.OpenMode.CREATE | fileIo.OpenMode.TRUNC);
      try {
        let offset = 0;
        while (offset < bytes.length) {
          const part = bytes.slice(offset, Math.min(offset + 256 * 1024, bytes.length));
          const written = await fileIo.write(f.fd, part.buffer as ArrayBuffer);
          if (written <= 0) throw new Error('backup_write_failed');
          offset += written;
        }
        await fileIo.fsync(f.fd);
      } finally { await fileIo.close(f); }
    } catch (error) {
      throw error as Error;
    }
  }
}
