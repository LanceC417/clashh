import { common } from '@kit.AbilityKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { util } from '@kit.ArkTS';
import { fileIo } from '@kit.CoreFileKit';
import { ProfileOperationQueue } from '../service/SubscriptionPolicy';
import { loadRuntimeSettings } from '../service/RuntimeSettings';

export interface DesktopConfigDraft {
  schema: number;
  uid: string;
  name: string;
  body: string;
  baseline: string;
  savedAt: number;
}
const draftQueue = new ProfileOperationQueue();
const MAX_DRAFT_BYTES: number = 12 * 1024 * 1024;
export const DESKTOP_DRAFT_DEFAULT_MIXED_PORT: number = 7890;

/** 草稿校验只接受用户可实际保存的整数端口；其余值回退到与宿主相同的安全默认端口。 */
export function normalizeDesktopDraftMixedPort(port: number): number {
  return Number.isInteger(port) && port >= 1024 && port <= 65535 ? port : DESKTOP_DRAFT_DEFAULT_MIXED_PORT;
}

/**
 * 读取内核 Load/连接相同的运行时设置来源。读取失败时内核使用 7890，
 * 校验也使用同一回退，避免对象维度与实际应用不一致。
 */
export async function loadDesktopDraftMixedPort(context: common.Context): Promise<number> {
  try {
    const runtime = await loadRuntimeSettings(context);
    return normalizeDesktopDraftMixedPort(runtime.mixedPort);
  } catch (_) {
    return DESKTOP_DRAFT_DEFAULT_MIXED_PORT;
  }
}

/** App-private persistent editor drafts; never loaded into the core or included in logs. */
export class DesktopConfigDraftStore {
  private directory: string;
  constructor(context: common.Context) { this.directory = context.filesDir + '/desktop-drafts'; }
  private path(key: string): string {
    if (!/^(new|source-[a-z0-9][a-z0-9_-]{0,79}|rules-[a-z0-9][a-z0-9_-]{0,79})$/i.test(key)) {
      throw new Error('DESKTOP_DRAFT_KEY_INVALID');
    }
    return this.directory + '/' + key + '.json';
  }
  async read(key: string): Promise<DesktopConfigDraft | undefined> {
    return draftQueue.run(async (): Promise<DesktopConfigDraft | undefined> => {
      const path = this.path(key);
      if (!(await fileIo.access(path))) return undefined;
      if ((await fileIo.stat(path)).size > MAX_DRAFT_BYTES) throw new Error('DESKTOP_DRAFT_TOO_LARGE');
      const raw = JSON.parse(await fileIo.readText(path)) as DesktopConfigDraft;
      if (raw.schema !== 1 || typeof raw.uid !== 'string' || typeof raw.name !== 'string' ||
        raw.name.length > 80 || typeof raw.body !== 'string' || typeof raw.baseline !== 'string' ||
        !Number.isFinite(raw.savedAt) || raw.savedAt < 0) throw new Error('DESKTOP_DRAFT_INVALID');
      if (key !== 'new' && key !== 'source-' + raw.uid && key !== 'rules-' + raw.uid ||
        key === 'new' && raw.uid.length > 0) throw new Error('DESKTOP_DRAFT_ID_MISMATCH');
      return raw;
    });
  }
  async write(key: string, draft: DesktopConfigDraft): Promise<void> {
    return draftQueue.run(async (): Promise<void> => {
      const path = this.path(key);
      if (draft.schema !== 1 || draft.name.length > 80 ||
        (key !== 'new' && key !== 'source-' + draft.uid && key !== 'rules-' + draft.uid) ||
        (key === 'new' && draft.uid.length > 0)) throw new Error('DESKTOP_DRAFT_INVALID');
      const content = JSON.stringify(draft);
      if (new util.TextEncoder().encodeInto(content).byteLength > MAX_DRAFT_BYTES) throw new Error('DESKTOP_DRAFT_TOO_LARGE');
      if (!(await fileIo.access(this.directory))) await fileIo.mkdir(this.directory);
      const temporary = path + '.tmp';
      let file: fileIo.File | undefined;
      try {
        file = await fileIo.open(temporary, fileIo.OpenMode.CREATE | fileIo.OpenMode.WRITE_ONLY | fileIo.OpenMode.TRUNC);
        await fileIo.write(file.fd, content);
        await fileIo.fsync(file.fd);
        await fileIo.close(file);
        file = undefined;
        // Some file providers refuse rename-over-existing. Keep a durable copy before that fallback.
        try { await fileIo.rename(temporary, path); }
        catch (error) {
          const code = (error as BusinessError).code;
          if (code !== 13900015 || !(await fileIo.access(path))) throw error as Error;
          const previous = await fileIo.readText(path);
          const backup = path + '.bak';
          await fileIo.copyFile(path, backup);
          if (await fileIo.readText(backup) !== previous) throw new Error('DESKTOP_DRAFT_BACKUP_FAILED');
          try {
            await fileIo.unlink(path);
            await fileIo.rename(temporary, path);
          } catch (_) {
            try { await fileIo.copyFile(backup, path); } catch (_) { /* backup is retained for recovery */ }
            throw new Error('DESKTOP_DRAFT_REPLACE_FAILED');
          }
          try { await fileIo.unlink(backup); } catch (_) { /* harmless app-private recovery copy */ }
        }
      } finally {
        if (file !== undefined) await fileIo.close(file);
        try { if (await fileIo.access(temporary)) await fileIo.unlink(temporary); } catch (_) { /* no secrets logged */ }
      }
    });
  }
  async remove(key: string): Promise<void> {
    return draftQueue.run(async (): Promise<void> => {
      const path = this.path(key);
      if (await fileIo.access(path)) await fileIo.unlink(path);
    });
  }
}
