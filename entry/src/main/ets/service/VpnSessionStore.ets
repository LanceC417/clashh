import { common } from '@kit.AbilityKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { fileIo } from '@kit.CoreFileKit';

export interface VpnSessionIntent {
  desired: boolean;
  profileId: string;
}

const DEFAULT_INTENT: VpnSessionIntent = { desired: false, profileId: '' };
let sessionWriteQueue: Promise<void> = Promise.resolve();

/** 用户的连接意图持久化在应用文件目录，供 UI 与 VPN 扩展进程共同读取。 */
export class VpnSessionStore {
  private path: string;

  constructor(context: common.Context) {
    this.path = `${context.filesDir}/vpn_session.json`;
  }

  async read(): Promise<VpnSessionIntent> {
    try {
      const value = JSON.parse(await fileIo.readText(this.path)) as VpnSessionIntent;
      if (typeof value.desired === 'boolean' && typeof value.profileId === 'string') {
        return value;
      }
    } catch (error) {
      // 首次启动没有文件；损坏的状态不能触发自动连接。
    }
    return DEFAULT_INTENT;
  }

  write(intent: VpnSessionIntent): Promise<void> {
    const task = sessionWriteQueue.then(() => this.writeInternal(intent));
    sessionWriteQueue = task.catch(() => {});
    return task;
  }

  private async writeInternal(intent: VpnSessionIntent): Promise<void> {
    const tempPath = `${this.path}.tmp`;
    let file: fileIo.File | undefined;
    try {
      file = await fileIo.open(tempPath,
        fileIo.OpenMode.WRITE_ONLY | fileIo.OpenMode.CREATE | fileIo.OpenMode.TRUNC);
      await fileIo.write(file.fd, JSON.stringify(intent));
      await fileIo.fsync(file.fd);
      await fileIo.close(file);
      file = undefined;
      try {
        await fileIo.rename(tempPath, this.path);
      } catch (error) {
        // 个别文件系统不允许 rename 覆盖已有文件：退回“先删旧文件再改名”。
        if ((error as BusinessError).code !== 13900015) {
          throw error as Error;
        }
        try {
          await fileIo.unlink(this.path);
        } catch (unlinkError) {
          // 目标不存在时 unlink 会失败，继续尝试 rename 即可。
        }
        await fileIo.rename(tempPath, this.path);
      }
    } catch (error) {
      throw error as Error;
    } finally {
      if (file) {
        try {
          await fileIo.close(file);
        } catch (closeError) {
          console.warn('[VpnSessionStore] 关闭临时文件失败: ' + (closeError as Error).message);
        }
      }
    }
  }
}
