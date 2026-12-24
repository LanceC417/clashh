import { common } from '@kit.AbilityKit';
import { cryptoFramework } from '@kit.CryptoArchitectureKit';
import { fileIo } from '@kit.CoreFileKit';
import { util } from '@kit.ArkTS';
import { parseConfigContentAsync } from './ProfileInput';

// One replaceable entry per layer. Bump when parser semantics or snapshot format changes.
// Never use timestamps as a content identity: rescue/rollback can replace the same UID.
const PARSED = '/profile-parsed.cache';
const DISPLAY = '/profile-display.cache';
const VERSION = '1';
const MAX_PARSED = 24 * 1024 * 1024;
const MAX_DISPLAY = 512 * 1024;

interface CurrentIndex {
  current: string;
}

export interface ParsedProfile {
  config: Record<string, Object | undefined>;
  key: string;
  hit: boolean;
}

async function digest(value: string): Promise<string> {
  if (!canIUse('SystemCapability.Security.CryptoFramework.MessageDigest')) return '';
  try {
    // @SuppressWarnings syscap
    const md = cryptoFramework.createMd('SHA256');
    // @SuppressWarnings syscap
    await md.update({ data: new util.TextEncoder().encodeInto(value) });
    // @SuppressWarnings syscap
    const result = await md.digest();
    return new util.Base64Helper().encodeToStringSync(result.data);
  } catch (_) {
    return '';
  }
}

async function sourceKey(uid: string, content: string): Promise<string> {
  return digest(VERSION + '\n' + uid + '\n' + content);
}

async function readEntry(path: string, key: string, limit: number): Promise<string> {
  if (!key) return '';
  try {
    if ((await fileIo.stat(path)).size > limit) return '';
    const text = await fileIo.readText(path);
    if (!text.startsWith(key + '\n')) return '';
    const end = text.indexOf('\n', key.length + 1);
    if (end < 0) return '';
    const body = text.slice(end + 1);
    const checksum = await digest(body);
    return checksum && checksum === text.slice(key.length + 1, end) ? body : '';
  } catch (_) {
    return '';
  }
}

async function writeEntry(path: string, key: string, body: string, limit: number): Promise<void> {
  if (!key || !body || body.length > limit) return;
  const temp = path + '.tmp';
  try {
    const checksum = await digest(body);
    if (!checksum) return;
    const data = new util.TextEncoder().encodeInto(key + '\n' + checksum + '\n' + body);
    if (data.byteLength > limit) return;
    const file = await fileIo.open(temp, fileIo.OpenMode.CREATE | fileIo.OpenMode.TRUNC | fileIo.OpenMode.WRITE_ONLY);
    try {
      if (await fileIo.write(file.fd, data.buffer) !== data.byteLength) throw new Error('short cache write');
    } finally {
      await fileIo.close(file);
    }
    await fileIo.rename(temp, path);
  } catch (_) {
    try { await fileIo.unlink(temp); } catch (_) {}
  }
}

// Called under the extension's mutation queue. Capture only raw parser output,
// before sanitization, DNS, selected proxies and mode are applied to the fresh object.
export async function parseProfileCached(dir: string, uid: string, content: string): Promise<ParsedProfile> {
  const key = await sourceKey(uid, content);
  const body = await readEntry(dir + PARSED, key, MAX_PARSED);
  if (body) {
    try {
      const config = JSON.parse(body) as Record<string, Object | undefined>;
      if (config && typeof config === 'object' && !Array.isArray(config)) return { config, key, hit: true };
    } catch (_) {}
  }
  const config = await parseConfigContentAsync(content);
  if (key && config && typeof config === 'object' && !Array.isArray(config)) {
    try { await writeEntry(dir + PARSED, key, JSON.stringify(config), MAX_PARSED); } catch (_) {}
  }
  return { config, key, hit: false };
}

// Read-only cold start path. Never acquire a preview lease or start the VPN here.
export async function readProxyDisplay(context: common.Context): Promise<string> {
  try {
    const dir = context.filesDir + '/profiles/';
    if ((await fileIo.stat(dir + 'index.json')).size > 1024 * 1024) return '';
    const uid = (JSON.parse(await fileIo.readText(dir + 'index.json')) as CurrentIndex).current;
    if (!uid || !/^[a-zA-Z0-9_-]{1,80}$/.test(uid)) return '';
    const path = dir + uid + '.yaml';
    if ((await fileIo.stat(path)).size > 10 * 1024 * 1024) return '';
    const content = await fileIo.readText(path);
    return await readEntry(context.cacheDir + DISPLAY, await sourceKey(uid, content), MAX_DISPLAY);
  } catch (_) {
    return '';
  }
}

let displayWrites: Promise<void> = Promise.resolve();

export function saveProxyDisplay(dir: string, key: string, body: string): void {
  displayWrites = displayWrites.then(() => writeEntry(dir + DISPLAY, key, body, MAX_DISPLAY));
}

export async function clearProfileCache(dir: string): Promise<void> {
  await displayWrites;
  for (const suffix of [PARSED, DISPLAY, PARSED + '.tmp', DISPLAY + '.tmp']) {
    try { await fileIo.unlink(dir + suffix); } catch (_) {}
  }
}
