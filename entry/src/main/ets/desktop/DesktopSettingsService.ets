// 桌面设置页的本地数据工具：真实目录测量/清理与端口输入校验，不访问网络、不改用户配置。
import { fileIo } from '@kit.CoreFileKit';

export interface DirectoryUsage {
  bytes: number;
  files: number;
  directories: number;
  skipped: number;
  complete: boolean;
}

export interface CacheClearResult {
  files: number;
  directories: number;
  links: number;
  bytes: number;
}

const MAX_SCAN_ENTRIES = 50000;

/**
 * 只统计真实普通文件字节数；不跟随符号链接，不跨出传入目录。
 * 子项读取失败或触及扫描上限时 complete=false，页面必须把结果标为下限而不是精确值。
 */
export async function measureDirectory(root: string): Promise<DirectoryUsage> {
  if (root.trim().length === 0) throw new Error('DIRECTORY_EMPTY');
  const result: DirectoryUsage = { bytes: 0, files: 0, directories: 0, skipped: 0, complete: true };
  const pending: string[] = [root];
  let inspected = 0;
  while (pending.length > 0) {
    const dir = pending.pop();
    if (dir === undefined) continue;
    let names: string[] = [];
    try {
      names = await fileIo.listFile(dir);
    } catch (error) {
      if (dir === root) throw error as Error;
      result.skipped += 1;
      result.complete = false;
      continue;
    }
    for (const name of names) {
      if (inspected >= MAX_SCAN_ENTRIES) {
        result.complete = false;
        return result;
      }
      inspected += 1;
      const child = dir + '/' + name;
      try {
        const info = await fileIo.lstat(child);
        if (info.isSymbolicLink()) {
          result.skipped += 1;
          result.complete = false;
          continue;
        }
        if (info.isDirectory()) {
          result.directories += 1;
          pending.push(child);
        } else {
          result.files += 1;
          if (info.size > 0) result.bytes += info.size;
        }
      } catch (_) {
        result.skipped += 1;
        result.complete = false;
      }
    }
  }
  return result;
}

async function removeEntry(path: string, totals: CacheClearResult): Promise<void> {
  try {
    const info = await fileIo.lstat(path);
    if (info.isSymbolicLink()) {
      await fileIo.unlink(path);
      totals.links += 1;
      return;
    }
    if (info.isDirectory()) {
      const names = await fileIo.listFile(path);
      for (const name of names) {
        await removeEntry(path + '/' + name, totals);
      }
      await fileIo.rmdir(path);
      totals.directories += 1;
      return;
    }
    await fileIo.unlink(path);
    totals.files += 1;
    if (info.size > 0) totals.bytes += info.size;
  } catch (error) {
    throw error as Error;
  }
}

/**
 * 仅清空传入目录的子项，保留根目录；调用方只应传入本应用 context.cacheDir。
 * 不跟随符号链接；任一子项删除失败会抛出真实错误，已完成的部分由页面重新测量。
 */
export async function clearDirectoryContents(root: string): Promise<CacheClearResult> {
  try {
    if (root.trim().length === 0 || root === '/') throw new Error('CACHE_DIRECTORY_INVALID');
    const totals: CacheClearResult = { files: 0, directories: 0, links: 0, bytes: 0 };
    const names = await fileIo.listFile(root);
    for (const name of names) {
      await removeEntry(root + '/' + name, totals);
    }
    return totals;
  } catch (error) {
    throw error as Error;
  }
}

/** 只接受十进制整数的 1024..65535，不把空串/小数/科学计数法当端口。 */
export function parseMixedPort(raw: string): number {
  const text = raw.trim();
  if (!/^\d+$/.test(text)) throw new Error('PORT_RANGE');
  const value = Number(text);
  if (!Number.isInteger(value) || value < 1024 || value > 65535) throw new Error('PORT_RANGE');
  return value;
}

/** 仅接受 1280..1500 的 MTU，不把空白、小数或超大帧当作可应用值。 */
export function parseDesktopMtu(raw: string): number {
  const text = raw.trim();
  if (!/^\d+$/.test(text)) throw new Error('MTU_RANGE');
  const value = Number(text);
  if (!Number.isInteger(value) || value < 1280 || value > 1500) throw new Error('MTU_RANGE');
  return value;
}
