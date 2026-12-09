import { common } from '@kit.AbilityKit';
import { fileIo } from '@kit.CoreFileKit';
import { util } from '@kit.ArkTS';

export interface MonthlyProfileTraffic {
  profileId: string;
  upload: number;
  download: number;
}

export interface MonthlyTrafficSnapshot {
  month: string;
  rows: MonthlyProfileTraffic[];
}

interface SavedMonthlyTraffic {
  version: number;
  month: string;
  rows: MonthlyProfileTraffic[];
}

export interface TrafficCounters {
  up: number;
  down: number;
}

export function localTrafficMonth(at: number): string {
  const date = new Date(at);
  const month = date.getMonth() + 1;
  return String(date.getFullYear()) + '-' + (month < 10 ? '0' : '') + String(month);
}

/** A disk read can lag the extension's most recent live observation during flush. */
export function keepLatestMonthlySnapshot(memory: MonthlyTrafficSnapshot, disk: MonthlyTrafficSnapshot,
  at: number): MonthlyTrafficSnapshot {
  const month = localTrafficMonth(at);
  if (memory.month !== month) return disk.month === month ? disk : { month: '', rows: [] };
  if (disk.month !== month) return memory;
  const diskBehind = memory.rows.some((row: MonthlyProfileTraffic): boolean => {
    const persisted = disk.rows.find((item: MonthlyProfileTraffic): boolean => item.profileId === row.profileId);
    return !persisted || persisted.upload < row.upload || persisted.download < row.download;
  });
  return diskBehind ? memory : disk;
}

function validBytes(value: number): boolean {
  return Number.isSafeInteger(value) && value >= 0;
}

/** Only count two known cumulative counter readings for one profile in one local month. */
export class MonthlyTrafficAccumulator {
  private month: string = '';
  private rows: MonthlyProfileTraffic[] = [];
  private profileId: string = '';
  private previous: TrafficCounters | null = null;

  restore(snapshot: MonthlyTrafficSnapshot): void {
    this.month = snapshot.month;
    this.rows = snapshot.rows.map((row: MonthlyProfileTraffic): MonthlyProfileTraffic => ({
      profileId: row.profileId, upload: row.upload, download: row.download
    }));
    this.previous = null;
    this.profileId = '';
  }

  private advanceMonth(at: number): boolean {
    const month = localTrafficMonth(at);
    if (month === this.month) return false;
    this.month = month;
    this.rows = [];
    this.previous = null;
    return true;
  }

  begin(profileId: string, counters: TrafficCounters | null, at: number): boolean {
    const rolled = this.advanceMonth(at);
    this.profileId = profileId;
    this.previous = counters && validBytes(counters.up) && validBytes(counters.down) ? counters : null;
    return rolled;
  }

  observe(profileId: string, counters: TrafficCounters, at: number): boolean {
    const rolled = this.advanceMonth(at);
    if (!profileId || !validBytes(counters.up) || !validBytes(counters.down)) return rolled;
    if (!this.previous || this.profileId !== profileId) {
      this.profileId = profileId;
      this.previous = counters;
      return rolled;
    }
    // Explicit resets are bracketed by the producer. Ignore backwards samples rather than double-count.
    if (counters.up < this.previous.up || counters.down < this.previous.down) return rolled;
    const upload = counters.up - this.previous.up;
    const download = counters.down - this.previous.down;
    this.previous = counters;
    if (upload === 0 && download === 0) return rolled;
    const row = this.rows.find((item: MonthlyProfileTraffic) => item.profileId === profileId);
    if (row) {
      row.upload = Math.min(Number.MAX_SAFE_INTEGER, row.upload + upload);
      row.download = Math.min(Number.MAX_SAFE_INTEGER, row.download + download);
    } else {
      this.rows.push({ profileId, upload, download });
    }
    return true;
  }

  snapshot(at: number): MonthlyTrafficSnapshot {
    this.advanceMonth(at);
    return { month: this.month, rows: this.rows.map((row: MonthlyProfileTraffic): MonthlyProfileTraffic => ({
      profileId: row.profileId, upload: row.upload, download: row.download
    })) };
  }
}

const FILE_NAME: string = '/traffic_monthly.json';

async function readSaved(path: string): Promise<SavedMonthlyTraffic | null> {
  if (!await fileIo.access(path)) return null;
  const stored = JSON.parse(await fileIo.readText(path)) as SavedMonthlyTraffic;
  if (!stored || stored.version !== 1 || !/^\d{4}-\d{2}$/.test(stored.month) || !Array.isArray(stored.rows)) {
    throw new Error('Invalid traffic ledger');
  }
  const seen = new Set<string>();
  for (const row of stored.rows) {
    if (!row || typeof row.profileId !== 'string' || !row.profileId || seen.has(row.profileId) ||
        !validBytes(row.upload) || !validBytes(row.download)) throw new Error('Invalid traffic ledger row');
    seen.add(row.profileId);
  }
  return stored;
}

/** Reader only. An empty month means the ledger could not be read, not zero usage. */
export async function readMonthlyTraffic(context: common.Context): Promise<MonthlyTrafficSnapshot> {
  const month = localTrafficMonth(Date.now());
  try {
    const saved = await readSaved(context.filesDir + FILE_NAME);
    return { month, rows: saved && saved.month === month ? saved.rows : [] };
  } catch (_) {
    return { month: '', rows: [] };
  }
}

/** Single writer owned by the VPN extension, never the UI process. */
export class MonthlyTrafficRecorder {
  private readonly ledger: MonthlyTrafficAccumulator = new MonthlyTrafficAccumulator();
  private readonly path: string;
  private loaded: boolean = false;
  private pending: string = '';
  private writing: Promise<void> | null = null;

  constructor(context: common.Context) {
    this.path = context.filesDir + FILE_NAME;
  }

  async load(): Promise<void> {
    if (this.loaded) return;
    try {
      const saved = await readSaved(this.path);
      if (saved) this.ledger.restore({ month: saved.month, rows: saved.rows });
      this.loaded = true;
    } catch (_) {
      console.warn('[MonthlyTrafficRecorder] 本月流量账本暂不可读取，未覆盖原文件');
    }
  }

  begin(profileId: string, counters: TrafficCounters | null, at: number): void {
    if (this.loaded && this.ledger.begin(profileId, counters, at)) this.markDirty(at);
  }

  observe(profileId: string, counters: TrafficCounters, at: number): void {
    if (this.loaded && this.ledger.observe(profileId, counters, at)) this.markDirty(at);
    if (this.pending && !this.writing) this.write();
  }

  currentSnapshot(at: number): MonthlyTrafficSnapshot {
    return this.loaded ? this.ledger.snapshot(at) : { month: '', rows: [] };
  }

  private markDirty(at: number): void {
    const snapshot = this.ledger.snapshot(at);
    const stored: SavedMonthlyTraffic = { version: 1, month: snapshot.month, rows: snapshot.rows };
    this.pending = JSON.stringify(stored);
    if (!this.writing) this.write();
  }

  private write(): void {
    this.writing = this.drain();
  }

  private async drain(): Promise<void> {
    try {
      while (this.pending) {
        const serialized = this.pending;
        const temporary = this.path + '.tmp';
        const f = await fileIo.open(temporary, fileIo.OpenMode.WRITE_ONLY |
          fileIo.OpenMode.CREATE | fileIo.OpenMode.TRUNC);
        try {
          const bytes = new util.TextEncoder().encodeInto(serialized);
          const written = await fileIo.write(f.fd, bytes.buffer);
          if (written !== bytes.byteLength) throw new Error('Incomplete traffic ledger write');
          await fileIo.fsync(f.fd);
        } finally {
          await fileIo.close(f);
        }
        await fileIo.rename(temporary, this.path);
        if (this.pending === serialized) this.pending = '';
      }
    } catch (_) {
      console.warn('[MonthlyTrafficRecorder] 本月流量账本写入失败，保留未落盘数据并等待重试');
    } finally {
      this.writing = null;
    }
  }

  async flush(): Promise<void> {
    if (!this.writing && this.pending) this.write();
    if (this.writing) await this.writing;
  }
}
