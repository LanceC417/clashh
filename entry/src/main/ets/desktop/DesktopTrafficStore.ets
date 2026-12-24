// DesktopTrafficStore：桌面流量账本的 ArkData relationalStore 存储层。
// 本文件只负责真实 SQLite 表、绑定参数、事务和读取；业务校验与文档映射在 DesktopTrafficLedger。
import { common } from '@kit.AbilityKit';
import { relationalStore } from '@kit.ArkData';
import { errorText } from './DesktopKit';

export const DESKTOP_TRAFFIC_DB_NAME: string = 'desktop_traffic_ledger.db';
export const DESKTOP_TRAFFIC_DB_SCHEMA_VERSION: number = 1;
// 采样审计仅用于幂等重放和故障排查；长期历史保存在小时/日聚合桶中。
export const TRAFFIC_SAMPLE_AUDIT_RETENTION_MS: number = 7 * 24 * 60 * 60 * 1000;
const MAX_SAFE_BYTES: number = 9007199254740991;
// 单个落盘计数（桶总量或任一明细）的统一硬上限 2^52 字节。它低于 MAX_SAFE_INTEGER/2，
// 使校验中最多两个合法计数的加法仍是安全整数；聚合展示超出此额度时另行饱和。
export const TRAFFIC_BYTE_LIMIT: number = 4503599627370496;
const BUCKET_CHUNK: number = 1500;
const DETAIL_CHUNK: number = 1800;
const NAME_CHUNK: number = 2000;
const SAMPLE_CHUNK: number = 1000;

export const TRAFFIC_GRANULARITY_HOURLY: string = 'hourly';
export const TRAFFIC_GRANULARITY_DAILY: string = 'daily';

export interface TrafficStoreBucketRow {
  bucketId: string;
  granularity: string;
  startMs: number;
  uploadBytes: number;
  downloadBytes: number;
  generation: number;
}

export interface TrafficStoreProfileRow {
  bucketId: string;
  profileId: string;
  uploadBytes: number;
  downloadBytes: number;
  generation: number;
}

export interface TrafficStoreEgressRow {
  bucketId: string;
  egressLabel: string;
  uploadBytes: number;
  downloadBytes: number;
  generation: number;
}

export interface TrafficStoreNameRow {
  profileId: string;
  displayName: string;
  generation: number;
}

/** sampleId 由 episode + 内核累计计数器确定；同一观测重放使用 INSERT OR IGNORE 去重。 */
export interface TrafficStoreSampleRow {
  sampleId: string;
  sampledAt: number;
  bucketId: string;
  episodeKey: string;
  profileId: string;
  uploadBytes: number;
  downloadBytes: number;
  egressUploadBytes: number;
  egressDownloadBytes: number;
}

export interface TrafficStoreStateRow {
  schemaVersion: number;
  ledgerVersion: number;
  anchorAt: number;
  lastSyncAt: number;
  updatedAt: number;
  generation: number;
}

export interface TrafficStoreSnapshot {
  state: TrafficStoreStateRow;
  buckets: TrafficStoreBucketRow[];
  profileBytes: TrafficStoreProfileRow[];
  egressBytes: TrafficStoreEgressRow[];
  names: TrafficStoreNameRow[];
}

/** 待提交的完整聚合快照。generation / updatedAt 由存储层在事务内决定。 */
export interface TrafficStoreCommit {
  ledgerVersion: number;
  anchorAt: number;
  lastSyncAt: number;
  buckets: TrafficStoreBucketRow[];
  profileBytes: TrafficStoreProfileRow[];
  egressBytes: TrafficStoreEgressRow[];
  names: TrafficStoreNameRow[];
  samples: TrafficStoreSampleRow[];
}

/** 正常运行时的增量事务：只携带自上次提交后变更的绝对行、被滚入日桶移除的小时桶 ID 和幂等审计样本。 */
export interface TrafficStoreIncremental {
  ledgerVersion: number;
  anchorAt: number;
  lastSyncAt: number;
  buckets: TrafficStoreBucketRow[];
  profileBytes: TrafficStoreProfileRow[];
  egressBytes: TrafficStoreEgressRow[];
  names: TrafficStoreNameRow[];
  removedBucketIds: string[];
  samples: TrafficStoreSampleRow[];
}

function valuesBucket(): relationalStore.ValuesBucket {
  const bucket: relationalStore.ValuesBucket = {};
  return bucket;
}

function schemaStatements(): string[] {
  // 仅使用实机已验证可建表的简单列约束；整数范围、唯一性、引用与残差上限由 Ledger 校验后写事务执行。
  const statements: string[] = [];
  statements.push('CREATE TABLE IF NOT EXISTS traffic_state (' +
    'id INTEGER PRIMARY KEY, ' +
    'schema_version INTEGER NOT NULL, ' +
    'ledger_version INTEGER NOT NULL, ' +
    'anchor_at INTEGER NOT NULL, ' +
    'last_sync_at INTEGER NOT NULL, ' +
    'updated_at INTEGER NOT NULL, ' +
    'generation INTEGER NOT NULL' +
    ')');
  statements.push('CREATE TABLE IF NOT EXISTS traffic_buckets (' +
    'bucket_id TEXT PRIMARY KEY, ' +
    'granularity TEXT NOT NULL, ' +
    'start_ms INTEGER NOT NULL, ' +
    'upload_bytes INTEGER NOT NULL, ' +
    'download_bytes INTEGER NOT NULL, ' +
    'generation INTEGER NOT NULL' +
    ')');
  statements.push('CREATE TABLE IF NOT EXISTS traffic_profile_bytes (' +
    'bucket_id TEXT NOT NULL, ' +
    'profile_id TEXT NOT NULL, ' +
    'upload_bytes INTEGER NOT NULL, ' +
    'download_bytes INTEGER NOT NULL, ' +
    'generation INTEGER NOT NULL, ' +
    'PRIMARY KEY (bucket_id, profile_id)' +
    ')');
  statements.push('CREATE TABLE IF NOT EXISTS traffic_egress_bytes (' +
    'bucket_id TEXT NOT NULL, ' +
    'egress_label TEXT NOT NULL, ' +
    'upload_bytes INTEGER NOT NULL, ' +
    'download_bytes INTEGER NOT NULL, ' +
    'generation INTEGER NOT NULL, ' +
    'PRIMARY KEY (bucket_id, egress_label)' +
    ')');
  statements.push('CREATE TABLE IF NOT EXISTS traffic_profile_names (' +
    'profile_id TEXT PRIMARY KEY, ' +
    'display_name TEXT NOT NULL, ' +
    'generation INTEGER NOT NULL' +
    ')');
  statements.push('CREATE TABLE IF NOT EXISTS traffic_samples (' +
    'sample_id TEXT PRIMARY KEY, ' +
    'sampled_at INTEGER NOT NULL, ' +
    'bucket_id TEXT NOT NULL, ' +
    'episode_key TEXT NOT NULL, ' +
    'profile_id TEXT NOT NULL, ' +
    'upload_bytes INTEGER NOT NULL, ' +
    'download_bytes INTEGER NOT NULL, ' +
    'egress_upload_bytes INTEGER NOT NULL, ' +
    'egress_download_bytes INTEGER NOT NULL' +
    ')');
  statements.push('CREATE INDEX IF NOT EXISTS idx_traffic_buckets_generation ON traffic_buckets (generation)');
  statements.push('CREATE INDEX IF NOT EXISTS idx_traffic_profile_bytes_generation ON traffic_profile_bytes (generation)');
  statements.push('CREATE INDEX IF NOT EXISTS idx_traffic_egress_bytes_generation ON traffic_egress_bytes (generation)');
  statements.push('CREATE INDEX IF NOT EXISTS idx_traffic_profile_names_generation ON traffic_profile_names (generation)');
  statements.push('CREATE INDEX IF NOT EXISTS idx_traffic_samples_sampled_at ON traffic_samples (sampled_at)');
  return statements;
}

export class DesktopTrafficStore {
  private rdb: relationalStore.RdbStore | null = null;

  async open(context: common.Context): Promise<void> {
    if (this.rdb !== null) return;
    let db: relationalStore.RdbStore | null = null;
    try {
      const config: relationalStore.StoreConfig = {
        name: DESKTOP_TRAFFIC_DB_NAME,
        securityLevel: relationalStore.SecurityLevel.S1
      };
      db = await relationalStore.getRdbStore(context, config);
      // DDL 逐条在显式事务外执行并自动提交；部分表已落盘时，下一次启动的 IF NOT EXISTS 可继续补齐。
      // 只把聚合读写、清理与导入放在显式事务中。每条 SQL 均为单语句，不含自增主键和维护性插入。
      const statements: string[] = schemaStatements();
      for (let i = 0; i < statements.length; i++) {
        try {
          await db.executeSql(statements[i]);
        } catch (statementError) {
          throw new Error('TRAFFIC_DB_SCHEMA_FAILED: statement ' + i.toString() + ': ' + errorText(statementError));
        }
      }
      this.rdb = db;
    } catch (e) {
      if (db !== null) {
        try { await db.close(); } catch (closeError) {
          console.warn('[DesktopTrafficStore] close after open failure: ' + errorText(closeError));
        }
      }
      throw new Error(errorText(e));
    }
  }

  async close(): Promise<void> {
    try {
      const db: relationalStore.RdbStore | null = this.rdb;
      this.rdb = null;
      if (db !== null) await db.close();
    } catch (error) {
      throw error as Error;
    }
  }

  private requireStore(): relationalStore.RdbStore {
    if (this.rdb === null) throw new Error('TRAFFIC_DB_NOT_OPEN');
    return this.rdb;
  }

  private async batchReplace(tx: relationalStore.Transaction, table: string,
    rows: relationalStore.ValuesBucket[], chunkSize: number): Promise<void> {
    try {
      let offset: number = 0;
      while (offset < rows.length) {
        const part: relationalStore.ValuesBucket[] = rows.slice(offset, Math.min(offset + chunkSize, rows.length));
        const inserted: number = await tx.batchInsertWithConflictResolution(table, part,
          relationalStore.ConflictResolution.ON_CONFLICT_REPLACE);
        if (inserted !== part.length) {
          throw new Error('TRAFFIC_DB_BATCH_FAILED: ' + table + ' expected ' + part.length.toString() + ' got ' + inserted.toString());
        }
        offset += part.length;
      }
    } catch (error) {
      throw error as Error;
    }
  }

  private async insertSamples(tx: relationalStore.Transaction, rows: relationalStore.ValuesBucket[]): Promise<void> {
    try {
      let offset: number = 0;
      while (offset < rows.length) {
        const part: relationalStore.ValuesBucket[] = rows.slice(offset, Math.min(offset + SAMPLE_CHUNK, rows.length));
        const inserted: number = await tx.batchInsertWithConflictResolution('traffic_samples', part,
          relationalStore.ConflictResolution.ON_CONFLICT_IGNORE);
        if (inserted < 0 || inserted > part.length) {
          throw new Error('TRAFFIC_DB_SAMPLE_INSERT_FAILED: ' + inserted.toString());
        }
        offset += part.length;
      }
    } catch (error) {
      throw error as Error;
    }
  }

  private async nextGeneration(tx: relationalStore.Transaction): Promise<number> {
    try {
      const rs: relationalStore.ResultSet = await tx.querySql('SELECT generation FROM traffic_state WHERE id = ?', [1]);
      try {
        if (!rs.goToNextRow()) return 1;
        const previous: number = rs.getLong(0);
        if (!Number.isSafeInteger(previous) || previous < 1 || previous >= MAX_SAFE_BYTES) {
          throw new Error('TRAFFIC_DB_GENERATION_INVALID');
        }
        return previous + 1;
      } finally {
        rs.close();
      }
    } catch (error) {
      throw error as Error;
    }
  }

  /** 单事务：快照差异替换聚合表 + 幂等追加样本；任一步失败全部回滚，旧账本保持可见。 */
  async replaceSnapshot(input: TrafficStoreCommit, replaceSamples: boolean = false, deleteSamplesFrom: number = 0, deleteSamplesTo: number = 0): Promise<number> {
    const db: relationalStore.RdbStore = this.requireStore();
    let tx: relationalStore.Transaction | null = null;
    try {
      tx = await db.createTransaction({ transactionType: relationalStore.TransactionType.IMMEDIATE });
      const generation: number = await this.nextGeneration(tx);
      const now: number = Date.now();
      await tx.execute('INSERT OR REPLACE INTO traffic_state (id, schema_version, ledger_version, anchor_at, last_sync_at, updated_at, generation) VALUES (?, ?, ?, ?, ?, ?, ?)',
        [1, DESKTOP_TRAFFIC_DB_SCHEMA_VERSION, input.ledgerVersion, input.anchorAt, input.lastSyncAt, now, generation]);

      const bucketRows: relationalStore.ValuesBucket[] = [];
      for (const row of input.buckets) {
        const values: relationalStore.ValuesBucket = valuesBucket();
        values['bucket_id'] = row.bucketId;
        values['granularity'] = row.granularity;
        values['start_ms'] = row.startMs;
        values['upload_bytes'] = row.uploadBytes;
        values['download_bytes'] = row.downloadBytes;
        values['generation'] = generation;
        bucketRows.push(values);
      }
      await this.batchReplace(tx, 'traffic_buckets', bucketRows, BUCKET_CHUNK);

      const profileRows: relationalStore.ValuesBucket[] = [];
      for (const row of input.profileBytes) {
        const values: relationalStore.ValuesBucket = valuesBucket();
        values['bucket_id'] = row.bucketId;
        values['profile_id'] = row.profileId;
        values['upload_bytes'] = row.uploadBytes;
        values['download_bytes'] = row.downloadBytes;
        values['generation'] = generation;
        profileRows.push(values);
      }
      await this.batchReplace(tx, 'traffic_profile_bytes', profileRows, DETAIL_CHUNK);

      const egressRows: relationalStore.ValuesBucket[] = [];
      for (const row of input.egressBytes) {
        const values: relationalStore.ValuesBucket = valuesBucket();
        values['bucket_id'] = row.bucketId;
        values['egress_label'] = row.egressLabel;
        values['upload_bytes'] = row.uploadBytes;
        values['download_bytes'] = row.downloadBytes;
        values['generation'] = generation;
        egressRows.push(values);
      }
      await this.batchReplace(tx, 'traffic_egress_bytes', egressRows, DETAIL_CHUNK);

      const nameRows: relationalStore.ValuesBucket[] = [];
      for (const row of input.names) {
        const values: relationalStore.ValuesBucket = valuesBucket();
        values['profile_id'] = row.profileId;
        values['display_name'] = row.displayName;
        values['generation'] = generation;
        nameRows.push(values);
      }
      await this.batchReplace(tx, 'traffic_profile_names', nameRows, NAME_CHUNK);

      // 新快照就是完整事实：只有本代号写入的行保留，旧行在其他事务中不可见。
      await tx.execute('DELETE FROM traffic_profile_bytes WHERE generation <> ?', [generation]);
      await tx.execute('DELETE FROM traffic_egress_bytes WHERE generation <> ?', [generation]);
      await tx.execute('DELETE FROM traffic_profile_names WHERE generation <> ?', [generation]);
      await tx.execute('DELETE FROM traffic_buckets WHERE generation <> ?', [generation]);

      if (replaceSamples) {
        await tx.execute('DELETE FROM traffic_samples');
      } else {
        const sampleRows: relationalStore.ValuesBucket[] = [];
        for (const row of input.samples) {
          const values: relationalStore.ValuesBucket = valuesBucket();
          values['sample_id'] = row.sampleId;
          values['sampled_at'] = row.sampledAt;
          values['bucket_id'] = row.bucketId;
          values['episode_key'] = row.episodeKey;
          values['profile_id'] = row.profileId;
          values['upload_bytes'] = row.uploadBytes;
          values['download_bytes'] = row.downloadBytes;
          values['egress_upload_bytes'] = row.egressUploadBytes;
          values['egress_download_bytes'] = row.egressDownloadBytes;
          sampleRows.push(values);
        }
        await this.insertSamples(tx, sampleRows);
        await tx.execute('DELETE FROM traffic_samples WHERE sampled_at < ?', [now - TRAFFIC_SAMPLE_AUDIT_RETENTION_MS]);
        if (deleteSamplesFrom > 0 && deleteSamplesTo > deleteSamplesFrom) {
          await tx.execute('DELETE FROM traffic_samples WHERE sampled_at >= ? AND sampled_at < ?', [deleteSamplesFrom, deleteSamplesTo]);
        }
      }
      await tx.commit();
      return generation;
    } catch (e) {
      let detail: string = errorText(e);
      if (tx !== null) {
        try { await tx.rollback(); } catch (rollbackError) {
          detail += ' / rollback: ' + errorText(rollbackError);
        }
      }
      throw new Error('TRAFFIC_DB_WRITE_FAILED: ' + detail);
    }
  }

  /**
   * 增量提交：仅 upsert 调用方捕获的变更行，样本幂等追加，同一 IMMEDIATE 事务内推进同步时间。
   * 行值为内存累计的绝对快照而非加法表达式，提交成功但确认丢失时重放不会重复计量；generation 仅随全量替换递增。
   * 旧小时桶滚入日桶时，在同事务内按主键删除该小时桶及其明细，不会留下半个账本。
   */
  async appendIncremental(input: TrafficStoreIncremental): Promise<number> {
    const db: relationalStore.RdbStore = this.requireStore();
    let tx: relationalStore.Transaction | null = null;
    try {
      tx = await db.createTransaction({ transactionType: relationalStore.TransactionType.IMMEDIATE });
      const generation: number = await this.readGeneration(tx);
      if (!Number.isSafeInteger(generation) || generation < 1) throw new Error('TRAFFIC_DB_GENERATION_INVALID');
      const now: number = Date.now();
      const changed: relationalStore.ValueType = await tx.execute(
        'UPDATE traffic_state SET ledger_version = ?, anchor_at = ?, last_sync_at = ?, updated_at = ? WHERE id = ?',
        [input.ledgerVersion, input.anchorAt, input.lastSyncAt, now, 1]);
      if (typeof changed !== 'number' || changed !== 1) throw new Error('TRAFFIC_DB_STATE_UPDATE_FAILED');
      const bucketRows: relationalStore.ValuesBucket[] = [];
      for (const row of input.buckets) {
        const values: relationalStore.ValuesBucket = valuesBucket();
        values['bucket_id'] = row.bucketId;
        values['granularity'] = row.granularity;
        values['start_ms'] = row.startMs;
        values['upload_bytes'] = row.uploadBytes;
        values['download_bytes'] = row.downloadBytes;
        values['generation'] = generation;
        bucketRows.push(values);
      }
      await this.batchReplace(tx, 'traffic_buckets', bucketRows, BUCKET_CHUNK);
      const profileRows: relationalStore.ValuesBucket[] = [];
      for (const row of input.profileBytes) {
        const values: relationalStore.ValuesBucket = valuesBucket();
        values['bucket_id'] = row.bucketId;
        values['profile_id'] = row.profileId;
        values['upload_bytes'] = row.uploadBytes;
        values['download_bytes'] = row.downloadBytes;
        values['generation'] = generation;
        profileRows.push(values);
      }
      await this.batchReplace(tx, 'traffic_profile_bytes', profileRows, DETAIL_CHUNK);
      const egressRows: relationalStore.ValuesBucket[] = [];
      for (const row of input.egressBytes) {
        const values: relationalStore.ValuesBucket = valuesBucket();
        values['bucket_id'] = row.bucketId;
        values['egress_label'] = row.egressLabel;
        values['upload_bytes'] = row.uploadBytes;
        values['download_bytes'] = row.downloadBytes;
        values['generation'] = generation;
        egressRows.push(values);
      }
      await this.batchReplace(tx, 'traffic_egress_bytes', egressRows, DETAIL_CHUNK);
      const nameRows: relationalStore.ValuesBucket[] = [];
      for (const row of input.names) {
        const values: relationalStore.ValuesBucket = valuesBucket();
        values['profile_id'] = row.profileId;
        values['display_name'] = row.displayName;
        values['generation'] = generation;
        nameRows.push(values);
      }
      await this.batchReplace(tx, 'traffic_profile_names', nameRows, NAME_CHUNK);
      const sampleRows: relationalStore.ValuesBucket[] = [];
      for (const row of input.samples) {
        const values: relationalStore.ValuesBucket = valuesBucket();
        values['sample_id'] = row.sampleId;
        values['sampled_at'] = row.sampledAt;
        values['bucket_id'] = row.bucketId;
        values['episode_key'] = row.episodeKey;
        values['profile_id'] = row.profileId;
        values['upload_bytes'] = row.uploadBytes;
        values['download_bytes'] = row.downloadBytes;
        values['egress_upload_bytes'] = row.egressUploadBytes;
        values['egress_download_bytes'] = row.egressDownloadBytes;
        sampleRows.push(values);
      }
      await this.insertSamples(tx, sampleRows);
      // 墓碑最后应用：若捕获脏行后并发滚桶把同一 ID 加入 removed，最终状态必须是删除而非复活。
      for (const removed of input.removedBucketIds) {
        await tx.execute('DELETE FROM traffic_profile_bytes WHERE bucket_id = ?', [removed]);
        await tx.execute('DELETE FROM traffic_egress_bytes WHERE bucket_id = ?', [removed]);
        await tx.execute('DELETE FROM traffic_buckets WHERE bucket_id = ?', [removed]);
      }
      await tx.execute('DELETE FROM traffic_samples WHERE sampled_at < ?', [now - TRAFFIC_SAMPLE_AUDIT_RETENTION_MS]);
      await tx.commit();
      return generation;
    } catch (e) {
      let detail: string = errorText(e);
      if (tx !== null) {
        try { await tx.rollback(); } catch (rollbackError) { detail += ' / rollback: ' + errorText(rollbackError); }
      }
      throw new Error('TRAFFIC_DB_APPEND_FAILED: ' + detail);
    }
  }

  /** 单事务重设锚点并删除聚合、名称与样本；不触碰内核计数器。 */
  async clearAndReset(ledgerVersion: number, anchorAt: number): Promise<number> {
    const db: relationalStore.RdbStore = this.requireStore();
    let tx: relationalStore.Transaction | null = null;
    try {
      tx = await db.createTransaction({ transactionType: relationalStore.TransactionType.IMMEDIATE });
      const generation: number = await this.nextGeneration(tx);
      const now: number = Date.now();
      await tx.execute('INSERT OR REPLACE INTO traffic_state (id, schema_version, ledger_version, anchor_at, last_sync_at, updated_at, generation) VALUES (?, ?, ?, ?, ?, ?, ?)',
        [1, DESKTOP_TRAFFIC_DB_SCHEMA_VERSION, ledgerVersion, anchorAt, 0, now, generation]);
      await tx.execute('DELETE FROM traffic_samples');
      await tx.execute('DELETE FROM traffic_profile_bytes');
      await tx.execute('DELETE FROM traffic_egress_bytes');
      await tx.execute('DELETE FROM traffic_profile_names');
      await tx.execute('DELETE FROM traffic_buckets');
      await tx.commit();
      return generation;
    } catch (e) {
      let detail: string = errorText(e);
      if (tx !== null) {
        try { await tx.rollback(); } catch (rollbackError) { detail += ' / rollback: ' + errorText(rollbackError); }
      }
      throw new Error('TRAFFIC_DB_CLEAR_FAILED: ' + detail);
    }
  }

  private async readGeneration(tx: relationalStore.Transaction): Promise<number> {
    try {
      const rs: relationalStore.ResultSet = await tx.querySql('SELECT generation FROM traffic_state WHERE id = ?', [1]);
      try {
        if (!rs.goToNextRow()) throw new Error('TRAFFIC_DB_STATE_ROW_MISSING');
        return rs.getLong(0);
      } finally {
        rs.close();
      }
    } catch (error) {
      throw error as Error;
    }
  }

  private async readBuckets(tx: relationalStore.Transaction): Promise<TrafficStoreBucketRow[]> {
    try {
      const rows: TrafficStoreBucketRow[] = [];
      const rs: relationalStore.ResultSet = await tx.querySql(
        'SELECT bucket_id, granularity, start_ms, upload_bytes, download_bytes, generation FROM traffic_buckets ORDER BY start_ms, granularity, bucket_id');
      try {
        while (rs.goToNextRow()) {
          rows.push({
            bucketId: rs.getString(0), granularity: rs.getString(1), startMs: rs.getLong(2),
            uploadBytes: rs.getLong(3), downloadBytes: rs.getLong(4), generation: rs.getLong(5)
          });
        }
      } finally { rs.close(); }
      return rows;
    } catch (error) {
      throw error as Error;
    }
  }

  private async readProfiles(tx: relationalStore.Transaction): Promise<TrafficStoreProfileRow[]> {
    try {
      const rows: TrafficStoreProfileRow[] = [];
      const rs: relationalStore.ResultSet = await tx.querySql(
        'SELECT bucket_id, profile_id, upload_bytes, download_bytes, generation FROM traffic_profile_bytes ORDER BY bucket_id, profile_id');
      try {
        while (rs.goToNextRow()) {
          rows.push({
            bucketId: rs.getString(0), profileId: rs.getString(1), uploadBytes: rs.getLong(2),
            downloadBytes: rs.getLong(3), generation: rs.getLong(4)
          });
        }
      } finally { rs.close(); }
      return rows;
    } catch (error) {
      throw error as Error;
    }
  }

  private async readEgress(tx: relationalStore.Transaction): Promise<TrafficStoreEgressRow[]> {
    try {
      const rows: TrafficStoreEgressRow[] = [];
      const rs: relationalStore.ResultSet = await tx.querySql(
        'SELECT bucket_id, egress_label, upload_bytes, download_bytes, generation FROM traffic_egress_bytes ORDER BY bucket_id, egress_label');
      try {
        while (rs.goToNextRow()) {
          rows.push({
            bucketId: rs.getString(0), egressLabel: rs.getString(1), uploadBytes: rs.getLong(2),
            downloadBytes: rs.getLong(3), generation: rs.getLong(4)
          });
        }
      } finally { rs.close(); }
      return rows;
    } catch (error) {
      throw error as Error;
    }
  }

  private async readNames(tx: relationalStore.Transaction): Promise<TrafficStoreNameRow[]> {
    try {
      const rows: TrafficStoreNameRow[] = [];
      const rs: relationalStore.ResultSet = await tx.querySql(
        'SELECT profile_id, display_name, generation FROM traffic_profile_names ORDER BY profile_id');
      try {
        while (rs.goToNextRow()) {
          rows.push({ profileId: rs.getString(0), displayName: rs.getString(1), generation: rs.getLong(2) });
        }
      } finally { rs.close(); }
      return rows;
    } catch (error) {
      throw error as Error;
    }
  }

  /** 一个读事务内读取同一代快照；null 仅表示从未初始化，不代表读写异常。 */
  async readSnapshot(): Promise<TrafficStoreSnapshot | null> {
    const db: relationalStore.RdbStore = this.requireStore();
    let tx: relationalStore.Transaction | null = null;
    try {
      tx = await db.createTransaction({ transactionType: relationalStore.TransactionType.DEFERRED });
      let state: TrafficStoreStateRow | null = null;
      const rs: relationalStore.ResultSet = await tx.querySql(
        'SELECT schema_version, ledger_version, anchor_at, last_sync_at, updated_at, generation FROM traffic_state WHERE id = ?', [1]);
      try {
        if (rs.goToNextRow()) {
          state = {
            schemaVersion: rs.getLong(0), ledgerVersion: rs.getLong(1), anchorAt: rs.getLong(2),
            lastSyncAt: rs.getLong(3), updatedAt: rs.getLong(4), generation: rs.getLong(5)
          };
        }
      } finally { rs.close(); }
      if (state === null) {
        const orphanRs: relationalStore.ResultSet = await tx.querySql(
          'SELECT (SELECT COUNT(*) FROM traffic_buckets) + (SELECT COUNT(*) FROM traffic_profile_bytes) + ' +
          '(SELECT COUNT(*) FROM traffic_egress_bytes) + (SELECT COUNT(*) FROM traffic_profile_names) + ' +
          '(SELECT COUNT(*) FROM traffic_samples)');
        let count: number = 0;
        try { if (orphanRs.goToNextRow()) count = orphanRs.getLong(0); } finally { orphanRs.close(); }
        if (count !== 0) throw new Error('TRAFFIC_DB_STATE_MISSING');
        await tx.commit();
        return null;
      }
      const buckets: TrafficStoreBucketRow[] = await this.readBuckets(tx);
      const profiles: TrafficStoreProfileRow[] = await this.readProfiles(tx);
      const egress: TrafficStoreEgressRow[] = await this.readEgress(tx);
      const names: TrafficStoreNameRow[] = await this.readNames(tx);
      await tx.commit();
      return { state: state, buckets: buckets, profileBytes: profiles, egressBytes: egress, names: names };
    } catch (e) {
      let detail: string = errorText(e);
      if (tx !== null) {
        try { await tx.rollback(); } catch (rollbackError) { detail += ' / rollback: ' + errorText(rollbackError); }
      }
      throw new Error('TRAFFIC_DB_READ_FAILED: ' + detail);
    }
  }
}
