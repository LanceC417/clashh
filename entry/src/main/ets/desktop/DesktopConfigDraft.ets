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
  /** 解析并校验草稿正文；任何损坏统一报 DESKTOP_DRAFT_INVALID，不把正文写进错误信息。 */
  private parse(key: string, text: string): DesktopConfigDraft {
    let raw: DesktopConfigDraft | null;
    try { raw = JSON.parse(text) as DesktopConfigDraft | null; }
    catch (_) { throw new Error('DESKTOP_DRAFT_INVALID'); }
    if (raw === null || typeof raw !== 'object' || raw.schema !== 1 || typeof raw.uid !== 'string' || typeof raw.name !== 'string' ||
      raw.name.length > 80 || typeof raw.body !== 'string' || typeof raw.baseline !== 'string' ||
      !Number.isFinite(raw.savedAt) || raw.savedAt < 0) throw new Error('DESKTOP_DRAFT_INVALID');
    if (key !== 'new' && key !== 'source-' + raw.uid && key !== 'rules-' + raw.uid ||
      key === 'new' && raw.uid.length > 0) throw new Error('DESKTOP_DRAFT_ID_MISMATCH');
    return raw;
  }
  private async readFile(path: string): Promise<string> {
    if ((await fileIo.stat(path)).size > MAX_DRAFT_BYTES) throw new Error('DESKTOP_DRAFT_TOO_LARGE');
    return fileIo.readText(path);
  }
  private isIntact(key: string, text: string): boolean {
    try { this.parse(key, text); return true; } catch (_) { return false; }
  }
  /**
   * 主文件缺失或内容损坏时从替换过程留下的 .bak 恢复。主文件只是暂时读不出（I/O 错误）时直接报错，
   * 避免悄悄给出较旧的正文后又被用户保存覆盖。
   */
  async read(key: string): Promise<DesktopConfigDraft | undefined> {
    return draftQueue.run(async (): Promise<DesktopConfigDraft | undefined> => {
      const path = this.path(key);
      const backup = path + '.bak';
      if (await fileIo.access(path)) {
        const text = await this.readFile(path);
        if (this.isIntact(key, text) || !(await fileIo.access(backup))) return this.parse(key, text);
      } else if (!(await fileIo.access(backup))) {
        return undefined;
      }
      const recovered = this.parse(key, await this.readFile(backup));
      console.warn('[DesktopConfigDraft] draft recovered from backup');
      return recovered;
    });
  }
  /** fileIo.write 可能只写入一部分：循环写完全部字节，无进展即失败，绝不把截断内容当作已保存。 */
  private async writeFully(fd: number, bytes: Uint8Array): Promise<void> {
    let offset: number = 0;
    while (offset < bytes.length) {
      const part: Uint8Array = bytes.slice(offset, Math.min(offset + 256 * 1024, bytes.length));
      const written: number = await fileIo.write(fd, part.buffer as ArrayBuffer);
      if (written <= 0 || written > part.length) throw new Error('DESKTOP_DRAFT_WRITE_FAILED');
      offset += written;
    }
  }
  async write(key: string, draft: DesktopConfigDraft): Promise<void> {
    return draftQueue.run(async (): Promise<void> => {
      const path = this.path(key);
      if (draft.schema !== 1 || draft.name.length > 80 ||
        (key !== 'new' && key !== 'source-' + draft.uid && key !== 'rules-' + draft.uid) ||
        (key === 'new' && draft.uid.length > 0)) throw new Error('DESKTOP_DRAFT_INVALID');
      const bytes: Uint8Array = new util.TextEncoder().encodeInto(JSON.stringify(draft));
      if (bytes.length > MAX_DRAFT_BYTES) throw new Error('DESKTOP_DRAFT_TOO_LARGE');
      if (!(await fileIo.access(this.directory))) await fileIo.mkdir(this.directory);
      const temporary = path + '.tmp';
      const backup = path + '.bak';
      let file: fileIo.File | undefined;
      try {
        file = await fileIo.open(temporary, fileIo.OpenMode.CREATE | fileIo.OpenMode.WRITE_ONLY | fileIo.OpenMode.TRUNC);
        await this.writeFully(file.fd, bytes);
        await fileIo.fsync(file.fd);
        await fileIo.close(file);
        file = undefined;
        // Some file providers refuse rename-over-existing. Keep a durable copy before that fallback.
        try { await fileIo.rename(temporary, path); }
        catch (error) {
          const code = (error as BusinessError).code;
          if (code !== 13900015 || !(await fileIo.access(path))) throw error as Error;
          const previous = await fileIo.readText(path);
          // 已损坏的主文件不能覆盖上次中断后留下的可用备份。
          if (this.isIntact(key, previous) || !(await fileIo.access(backup))) {
            await fileIo.copyFile(path, backup);
            if (await fileIo.readText(backup) !== previous) throw new Error('DESKTOP_DRAFT_BACKUP_FAILED');
          }
          try {
            await fileIo.unlink(path);
            await fileIo.rename(temporary, path);
          } catch (replaceError) {
            try { await fileIo.copyFile(backup, path); } catch (_) { /* read() falls back to the retained backup */ }
            throw new Error('DESKTOP_DRAFT_REPLACE_FAILED: ' + (replaceError as Error).message);
          }
        }
        // 新草稿已就位，旧备份不再需要；删除失败无害，读取时总以完好的主文件为准。
        try { if (await fileIo.access(backup)) await fileIo.unlink(backup); } catch (_) { /* app-private recovery copy */ }
      } finally {
        if (file !== undefined) await fileIo.close(file);
        try { if (await fileIo.access(temporary)) await fileIo.unlink(temporary); } catch (_) { /* no secrets logged */ }
      }
    });
  }
  /** 先删备份再删主文件：中途失败时草稿仍完整保留，不会以旧内容“复活”。 */
  async remove(key: string): Promise<void> {
    return draftQueue.run(async (): Promise<void> => {
      const path = this.path(key);
      if (await fileIo.access(path + '.bak')) await fileIo.unlink(path + '.bak');
      if (await fileIo.access(path)) await fileIo.unlink(path);
    });
  }
}
