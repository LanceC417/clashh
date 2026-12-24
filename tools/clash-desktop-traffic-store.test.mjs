import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { stripTypeScriptTypes } from 'node:module';
import { DatabaseSync } from 'node:sqlite';
import test from 'node:test';

// 只读真实 ArkTS 源码：Store 使用 node:sqlite 执行真实 SQL，Ledger 使用纯逻辑/服务级桩验证。
const ETS_ROOT = new URL('../entry/src/main/ets/', import.meta.url);
const storeSource = readFileSync(new URL('desktop/DesktopTrafficStore.ets', ETS_ROOT), 'utf8');
const ledgerSource = readFileSync(new URL('desktop/DesktopTrafficLedger.ets', ETS_ROOT), 'utf8');
const pageSource = readFileSync(new URL('desktop/TrafficPage.ets', ETS_ROOT), 'utf8');
const proxyCommonSource = readFileSync(new URL('../proxy_core/src/main/ets/models/Common.ets', import.meta.url), 'utf8');

function plain(source) {
  const withoutImports = source.replace(/^import\s[\s\S]*?from\s+['"][^'"]+['"];\r?\n/gm, '');
  return stripTypeScriptTypes(withoutImports).replace(/\bexport\s+/g, '');
}

function testErrorText(error) {
  return error instanceof Error ? error.message : String(error);
}

function makeStoreModule(relationalStore) {
  return new Function('relationalStore', 'errorText',
    plain(storeSource) + '\nreturn { schemaStatements, DesktopTrafficStore, DESKTOP_TRAFFIC_DB_NAME, ' +
    'DESKTOP_TRAFFIC_DB_SCHEMA_VERSION, TRAFFIC_SAMPLE_AUDIT_RETENTION_MS, TRAFFIC_GRANULARITY_HOURLY, TRAFFIC_GRANULARITY_DAILY, TRAFFIC_BYTE_LIMIT };'
  )(relationalStore, testErrorText);
}

// 真实 SQLite 内存库 + ArkData relationalStore API 形状适配器。批量写入用逐行绑定参数执行，保持 REPLACE/IGNORE 语义。
function createSqliteHarness() {
  const db = new DatabaseSync(':memory:');
  const calls = {
    getRdbConfigs: [], ddls: [], transactions: [], batches: [], batchResults: [], executes: [], queries: [],
    commits: 0, rollbacks: 0, closedStores: 0, openedResultSets: 0, openResultSets: 0,
    failSchemaAt: -1, failExecuteFragment: ''
  };

  class SqliteResultSet {
    constructor(rows) {
      this.rows = rows;
      this.cursor = -1;
      this.closed = false;
      calls.openedResultSets += 1;
      calls.openResultSets += 1;
    }
    goToNextRow() {
      if (this.closed) throw new Error('result set already closed');
      this.cursor += 1;
      return this.cursor < this.rows.length;
    }
    valueAt(index) {
      if (this.closed) throw new Error('result set already closed');
      if (this.cursor < 0 || this.cursor >= this.rows.length) throw new Error('result set cursor is not on a row');
      const keys = Object.keys(this.rows[this.cursor]);
      return this.rows[this.cursor][keys[index]];
    }
    getLong(index) {
      const value = this.valueAt(index);
      if (typeof value === 'bigint') return Number(value);
      if (typeof value !== 'number') throw new TypeError('getLong column is not an integer: ' + String(value));
      return value;
    }
    getString(index) {
      const value = this.valueAt(index);
      if (typeof value !== 'string') throw new TypeError('getString column is not text: ' + String(value));
      return value;
    }
    close() {
      if (!this.closed) {
        this.closed = true;
        calls.openResultSets -= 1;
      }
    }
  }

  class SqliteTransaction {
    constructor(type) {
      this.type = type;
      this.finished = false;
      calls.transactions.push(type);
      db.exec(type === 1 ? 'BEGIN IMMEDIATE' : 'BEGIN DEFERRED');
    }
    async execute(sql, args = []) {
      calls.executes.push({ sql, args: [...args] });
      if (calls.failExecuteFragment && sql.includes(calls.failExecuteFragment)) {
        throw new Error('injected execute failure: ' + calls.failExecuteFragment);
      }
      // ArkData Transaction.execute returns a ValueType result; DML affected-row count is used by incremental state guards.
      return Number(db.prepare(sql).run(...args).changes);
    }
    async querySql(sql, args = []) {
      calls.queries.push({ sql, args: [...args], type: this.type });
      return new SqliteResultSet(db.prepare(sql).all(...args));
    }
    async batchInsertWithConflictResolution(table, rows, conflict) {
      calls.batches.push({ table, count: rows.length, conflict });
      const verb = conflict === 5 ? 'REPLACE' : 'IGNORE';
      let inserted = 0;
      try {
        for (const row of rows) {
          const keys = Object.keys(row);
          const params = keys.map((key) => {
            const value = row[key];
            if (value === undefined) throw new TypeError('undefined cannot be bound for column ' + key);
            return value;
          });
          const sql = 'INSERT OR ' + verb + ' INTO ' + table + ' (' + keys.join(', ') + ') VALUES (' + keys.map(() => '?').join(', ') + ')';
          inserted += Number(db.prepare(sql).run(...params).changes);
        }
      } finally {
        calls.batchResults.push({ table, inserted });
      }
      return inserted;
    }
    async commit() {
      if (this.finished) throw new Error('transaction already finished');
      db.exec('COMMIT');
      this.finished = true;
      calls.commits += 1;
    }
    async rollback() {
      if (this.finished) return;
      db.exec('ROLLBACK');
      this.finished = true;
      calls.rollbacks += 1;
    }
  }

  const adapter = {
    async executeSql(sql) {
      const index = calls.ddls.length;
      calls.ddls.push(sql);
      if (calls.failSchemaAt === index) {
        calls.failSchemaAt = -1;
        throw new Error('SQLite: Generic error. Possible causes: Insert failed or the updated data does not exist.');
      }
      db.exec(sql);
    },
    async createTransaction(options) {
      return new SqliteTransaction(options.transactionType);
    },
    async close() {
      calls.closedStores += 1;
    }
  };

  const relationalStore = {
    SecurityLevel: { S1: 1, S2: 2 },
    TransactionType: { DEFERRED: 0, IMMEDIATE: 1 },
    ConflictResolution: { ON_CONFLICT_IGNORE: 4, ON_CONFLICT_REPLACE: 5 },
    async getRdbStore(context, config) {
      calls.getRdbConfigs.push({ context, config: { ...config } });
      return adapter;
    }
  };
  const storeApi = makeStoreModule(relationalStore);
  return { db, calls, relationalStore, storeApi };
}

function sqliteAll(db, sql, ...args) {
  return db.prepare(sql).all(...args).map((row) => ({ ...row }));
}

function schemaObjects(db) {
  return sqliteAll(db, "SELECT type, name, tbl_name FROM sqlite_master WHERE name NOT LIKE 'sqlite_%' ORDER BY type, name");
}

const HOUR_MS = 60 * 60 * 1000;
const H10 = new Date(2026, 0, 15, 10, 0, 0, 0).getTime();
const H11 = H10 + HOUR_MS;
const H12 = H11 + HOUR_MS;
const H13 = H12 + HOUR_MS;
const H14 = H13 + HOUR_MS;
const HID10 = 'hour:' + H10;
const HID11 = 'hour:' + H11;
const DAY15 = new Date(2026, 0, 15, 0, 0, 0, 0).getTime();
const DAY_PREV = new Date(2025, 11, 31, 0, 0, 0, 0).getTime();
const DID15 = 'day:' + DAY15;
const T0 = H10;
const T1 = H10 + 12345;

function makeSample(id, sampledAt, overrides = {}) {
  return {
    sampleId: id, sampledAt, bucketId: HID10, episodeKey: 'tun|cfg-alpha|1000', profileId: 'cfg-alpha',
    uploadBytes: 10, downloadBytes: 20, egressUploadBytes: 10, egressDownloadBytes: 20, ...overrides
  };
}

function fullCommit(samples = []) {
  return {
    ledgerVersion: 1,
    anchorAt: T0,
    lastSyncAt: T1,
    buckets: [
      { bucketId: HID10, granularity: 'hourly', startMs: H10, uploadBytes: 5432, downloadBytes: 1730000, generation: 99 },
      { bucketId: DID15, granularity: 'daily', startMs: DAY15, uploadBytes: 100, downloadBytes: 200, generation: 77 }
    ],
    profileBytes: [
      { bucketId: HID10, profileId: 'cfg-alpha', uploadBytes: 5000, downloadBytes: 1600000, generation: 99 },
      { bucketId: DID15, profileId: 'cfg-alpha', uploadBytes: 100, downloadBytes: 200, generation: 99 }
    ],
    egressBytes: [
      { bucketId: HID10, egressLabel: 'Node Tokyo', uploadBytes: 2000, downloadBytes: 600000, generation: 99 },
      { bucketId: HID10, egressLabel: 'DIRECT', uploadBytes: 3000, downloadBytes: 1000000, generation: 99 }
    ],
    names: [{ profileId: 'cfg-alpha', displayName: 'Home profile', generation: 99 }],
    samples
  };
}

test('DDL: exactly six tables and five indexes, eleven statements, only PRIMARY KEY and NOT NULL constraints', () => {
  const api = makeStoreModule({});
  const statements = api.schemaStatements();
  assert.equal(statements.length, 11);
  const tableNames = ['traffic_state', 'traffic_buckets', 'traffic_profile_bytes', 'traffic_egress_bytes', 'traffic_profile_names', 'traffic_samples'];
  const expectedColumns = {
    traffic_state: ['id', 'schema_version', 'ledger_version', 'anchor_at', 'last_sync_at', 'updated_at', 'generation'],
    traffic_buckets: ['bucket_id', 'granularity', 'start_ms', 'upload_bytes', 'download_bytes', 'generation'],
    traffic_profile_bytes: ['bucket_id', 'profile_id', 'upload_bytes', 'download_bytes', 'generation'],
    traffic_egress_bytes: ['bucket_id', 'egress_label', 'upload_bytes', 'download_bytes', 'generation'],
    traffic_profile_names: ['profile_id', 'display_name', 'generation'],
    traffic_samples: ['sample_id', 'sampled_at', 'bucket_id', 'episode_key', 'profile_id', 'upload_bytes', 'download_bytes', 'egress_upload_bytes', 'egress_download_bytes']
  };
  const tables = statements.slice(0, 6);
  const indexes = statements.slice(6);
  assert.deepEqual(tables.map((sql) => /^CREATE TABLE IF NOT EXISTS ([a-z_]+) \(/.exec(sql)?.[1]), tableNames);
  assert.equal(new Set(statements).size, 11);
  for (const sql of tables) {
    assert.doesNotMatch(sql, /\b(CHECK|UNIQUE|FOREIGN|REFERENCES|CONSTRAINT|AUTOINCREMENT|DEFAULT|COLLATE|TRIGGER|STRICT|WITHOUT)\b/i);
    const name = /^CREATE TABLE IF NOT EXISTS ([a-z_]+) \(/.exec(sql)[1];
    const body = sql.slice(sql.indexOf('(') + 1, sql.lastIndexOf(')'));
    const columns = [];
    const members = [];
    let depth = 0;
    let memberStart = 0;
    for (let i = 0; i < body.length; i++) {
      if (body[i] === '(') depth += 1;
      if (body[i] === ')') depth -= 1;
      if (body[i] === ',' && depth === 0) {
        members.push(body.slice(memberStart, i).trim());
        memberStart = i + 1;
      }
    }
    members.push(body.slice(memberStart).trim());
    for (const member of members) {
      if (/^PRIMARY KEY \([a-z_]+, [a-z_]+\)$/.test(member)) continue;
      assert.match(member, /^[a-z_]+ (INTEGER|TEXT)( PRIMARY KEY| NOT NULL)$/, 'unexpected constraint in ' + name + ': ' + member);
      assert.doesNotMatch(member, /\b(CHECK|UNIQUE|DEFAULT|COLLATE|REFERENCES|GENERATED)\b/i);
      if (member.includes('PRIMARY KEY') || member.includes('NOT NULL')) columns.push(member.split(' ')[0]);
    }
    assert.deepEqual(columns, expectedColumns[name]);
  }
  assert.equal(indexes.length, 5);
  for (const sql of indexes) {
    assert.match(sql, /^CREATE INDEX IF NOT EXISTS idx_traffic_[a-z_]+ ON traffic_[a-z_]+ \([a-z_]+\)$/);
    assert.doesNotMatch(sql, /\b(WHERE|UNIQUE|DESC|COLLATE)\b/i);
  }
  assert.deepEqual(indexes.map((sql) => / ON ([a-z_]+) \(/.exec(sql)[1]), [
    'traffic_buckets', 'traffic_profile_bytes', 'traffic_egress_bytes', 'traffic_profile_names', 'traffic_samples'
  ]);
});

test('open: S1 named database, eleven DDL statements executed once outside explicit transaction, real objects created', async () => {
  const h = createSqliteHarness();
  const store = new h.storeApi.DesktopTrafficStore();
  const context = { filesDir: '/data/app' };
  await store.open(context);
  assert.equal(h.storeApi.DESKTOP_TRAFFIC_DB_NAME, 'desktop_traffic_ledger.db');
  assert.equal(h.calls.getRdbConfigs.length, 1);
  assert.equal(h.calls.getRdbConfigs[0].context, context);
  assert.deepEqual(h.calls.getRdbConfigs[0].config, { name: 'desktop_traffic_ledger.db', securityLevel: 1 });
  assert.deepEqual(h.calls.ddls, h.storeApi.schemaStatements());
  assert.equal(h.calls.transactions.length, 0, 'DDL must not run inside a transaction');
  assert.equal(h.calls.commits, 0);
  const objects = schemaObjects(h.db);
  assert.equal(objects.filter((row) => row.type === 'table').length, 6);
  assert.equal(objects.filter((row) => row.type === 'index' && row.name.startsWith('idx_traffic_')).length, 5);
  assert.deepEqual(objects.filter((row) => row.type === 'table').map((row) => row.name).sort(), [
    'traffic_buckets', 'traffic_egress_bytes', 'traffic_profile_bytes', 'traffic_profile_names', 'traffic_samples', 'traffic_state'
  ]);
  // 表结构不再含实机拒绝的 CHECK/UNIQUE 约束。
  for (const row of objects.filter((entry) => entry.type === 'table')) {
    const sql = sqliteAll(h.db, 'SELECT sql FROM sqlite_master WHERE name = ?', row.name)[0].sql;
    assert.doesNotMatch(sql, /\b(CHECK|UNIQUE|FOREIGN KEY|REFERENCES)\b/i);
  }
  await store.open(context);
  assert.equal(h.calls.getRdbConfigs.length, 1);
  assert.equal(h.calls.ddls.length, 11);
  await store.close();
  assert.equal(h.calls.closedStores, 1);
});

test('open failure: reports failing DDL index, closes candidate handle, and keeps error code', async () => {
  const h = createSqliteHarness();
  h.calls.failSchemaAt = 1;
  const store = new h.storeApi.DesktopTrafficStore();
  await assert.rejects(() => store.open({ filesDir: '/data/app' }), (error) => {
    assert.match(error.message, /^TRAFFIC_DB_SCHEMA_FAILED: statement 1: SQLite: Generic error/);
    return true;
  });
  assert.equal(h.calls.ddls.length, 2);
  assert.equal(h.calls.closedStores, 1);
  assert.equal(h.calls.transactions.length, 0);
  await assert.rejects(() => store.readSnapshot(), /TRAFFIC_DB_NOT_OPEN/);
  // 重试会重新按顺序执行幂等 DDL，第一张表已存在不阻止补齐其余对象。
  await store.open({ filesDir: '/data/app' });
  assert.equal(h.calls.getRdbConfigs.length, 2);
  assert.equal(h.calls.ddls.length, 13);
  assert.deepEqual(await store.readSnapshot(), null);
});

test('replaceSnapshot/readSnapshot: full integer snapshot commits in one IMMEDIATE transaction and reads in DEFERRED', async () => {
  const h = createSqliteHarness();
  const store = new h.storeApi.DesktopTrafficStore();
  await store.open({ filesDir: '/data/app' });
  const before = Date.now();
  const input = fullCommit([makeSample('sample-fresh', before, { egressUploadBytes: 9, egressDownloadBytes: 17 })]);
  const generation = await store.replaceSnapshot(input);
  const after = Date.now();
  assert.equal(generation, 1);
  assert.equal(h.calls.commits, 1);
  assert.equal(h.calls.rollbacks, 0);
  assert.equal(h.calls.transactions[0], 1);
  // 所有聚合写入均用 REPLACE；审计样本用 IGNORE。
  for (const table of ['traffic_buckets', 'traffic_profile_bytes', 'traffic_egress_bytes', 'traffic_profile_names']) {
    assert.ok(h.calls.batches.some((batch) => batch.table === table && batch.conflict === 5), table);
  }
  assert.ok(h.calls.batches.some((batch) => batch.table === 'traffic_samples' && batch.conflict === 4));
  // 输入 generation 占位值必须被事务 generation 覆盖。
  const rawBucket = sqliteAll(h.db, 'SELECT DISTINCT generation FROM traffic_buckets');
  assert.deepEqual(rawBucket, [{ generation: 1 }]);

  h.calls.transactions.length = 0;
  h.calls.commits = 0;
  const snapshot = await store.readSnapshot();
  assert.deepEqual(h.calls.transactions, [0]);
  assert.equal(h.calls.commits, 1);
  assert.equal(h.calls.rollbacks, 0);
  assert.equal(h.calls.openResultSets, 0, 'all ResultSets must close');
  assert.equal(snapshot.state.schemaVersion, 1);
  assert.equal(snapshot.state.ledgerVersion, 1);
  assert.equal(snapshot.state.anchorAt, T0);
  assert.equal(snapshot.state.lastSyncAt, T1);
  assert.equal(snapshot.state.generation, 1);
  assert.ok(Number.isSafeInteger(snapshot.state.updatedAt) && snapshot.state.updatedAt >= before && snapshot.state.updatedAt <= after);
  assert.deepEqual(snapshot.buckets, [
    { bucketId: DID15, granularity: 'daily', startMs: DAY15, uploadBytes: 100, downloadBytes: 200, generation: 1 },
    { bucketId: HID10, granularity: 'hourly', startMs: H10, uploadBytes: 5432, downloadBytes: 1730000, generation: 1 }
  ]);
  assert.deepEqual(snapshot.profileBytes, [
    { bucketId: DID15, profileId: 'cfg-alpha', uploadBytes: 100, downloadBytes: 200, generation: 1 },
    { bucketId: HID10, profileId: 'cfg-alpha', uploadBytes: 5000, downloadBytes: 1600000, generation: 1 }
  ]);
  assert.deepEqual(snapshot.egressBytes, [
    { bucketId: HID10, egressLabel: 'DIRECT', uploadBytes: 3000, downloadBytes: 1000000, generation: 1 },
    { bucketId: HID10, egressLabel: 'Node Tokyo', uploadBytes: 2000, downloadBytes: 600000, generation: 1 }
  ]);
  assert.deepEqual(snapshot.names, [{ profileId: 'cfg-alpha', displayName: 'Home profile', generation: 1 }]);
  assert.deepEqual(sqliteAll(h.db, 'SELECT sample_id, upload_bytes, download_bytes, egress_upload_bytes, egress_download_bytes FROM traffic_samples'), [
    { sample_id: 'sample-fresh', upload_bytes: 10, download_bytes: 20, egress_upload_bytes: 9, egress_download_bytes: 17 }
  ]);
  assert.equal(typeof sqliteAll(h.db, 'SELECT upload_bytes FROM traffic_buckets WHERE bucket_id = ?', HID10)[0].upload_bytes, 'number');
});

test('generation: increments per commit and older aggregate rows disappear from the next snapshot', async () => {
  const h = createSqliteHarness();
  const store = new h.storeApi.DesktopTrafficStore();
  await store.open({ filesDir: '/data/app' });
  assert.equal(await store.replaceSnapshot(fullCommit()), 1);
  const next = {
    ledgerVersion: 1,
    anchorAt: T1,
    lastSyncAt: T1 + 5000,
    buckets: [{ bucketId: HID11, granularity: 'hourly', startMs: H11, uploadBytes: 9, downloadBytes: 14, generation: 0 }],
    profileBytes: [{ bucketId: HID11, profileId: 'cfg-beta', uploadBytes: 7, downloadBytes: 11, generation: 0 }],
    egressBytes: [{ bucketId: HID11, egressLabel: 'DIRECT', uploadBytes: 7, downloadBytes: 11, generation: 0 }],
    names: [{ profileId: 'cfg-beta', displayName: 'Work profile', generation: 0 }],
    samples: []
  };
  assert.equal(await store.replaceSnapshot(next), 2);
  const snapshot = await store.readSnapshot();
  assert.equal(snapshot.state.generation, 2);
  assert.equal(snapshot.state.anchorAt, T1);
  assert.equal(snapshot.state.lastSyncAt, T1 + 5000);
  assert.deepEqual(snapshot.buckets, [{ bucketId: HID11, granularity: 'hourly', startMs: H11, uploadBytes: 9, downloadBytes: 14, generation: 2 }]);
  assert.deepEqual(snapshot.profileBytes, [{ bucketId: HID11, profileId: 'cfg-beta', uploadBytes: 7, downloadBytes: 11, generation: 2 }]);
  assert.deepEqual(snapshot.egressBytes, [{ bucketId: HID11, egressLabel: 'DIRECT', uploadBytes: 7, downloadBytes: 11, generation: 2 }]);
  assert.deepEqual(snapshot.names, [{ profileId: 'cfg-beta', displayName: 'Work profile', generation: 2 }]);
  for (const table of ['traffic_buckets', 'traffic_profile_bytes', 'traffic_egress_bytes', 'traffic_profile_names']) {
    assert.deepEqual(sqliteAll(h.db, 'SELECT DISTINCT generation AS g FROM ' + table), [{ g: 2 }], table + ' retains only current generation');
  }
  // 相同快照重放是替换而非累加。
  assert.equal(await store.replaceSnapshot(next), 3);
  const replay = await store.readSnapshot();
  assert.equal(replay.buckets.length, 1);
  assert.equal(replay.buckets[0].uploadBytes, 9);
  assert.equal(replay.profileBytes[0].uploadBytes, 7);
  assert.equal(replay.state.generation, 3);
});

test('generation guard: corrupt/non-safe stored generation fails closed and rolls back', async () => {
  const h = createSqliteHarness();
  const store = new h.storeApi.DesktopTrafficStore();
  await store.open({ filesDir: '/data/app' });
  assert.equal(await store.replaceSnapshot(fullCommit()), 1);
  const commitsBefore = h.calls.commits;
  for (const bad of [0, 9007199254740991]) {
    h.db.prepare('UPDATE traffic_state SET generation = ? WHERE id = 1').run(bad);
    const rollbacksBefore = h.calls.rollbacks;
    await assert.rejects(() => store.replaceSnapshot(fullCommit()), (error) => {
      assert.match(error.message, /^TRAFFIC_DB_WRITE_FAILED: TRAFFIC_DB_GENERATION_INVALID/);
      return true;
    });
    assert.equal(h.calls.rollbacks, rollbacksBefore + 1);
    assert.equal(h.calls.commits, commitsBefore);
    assert.equal(h.calls.openResultSets, 0);
    assert.equal(sqliteAll(h.db, 'SELECT generation FROM traffic_state WHERE id = 1')[0].generation, bad);
    assert.equal(sqliteAll(h.db, 'SELECT COUNT(*) AS n FROM traffic_buckets WHERE generation = 1')[0].n, 2);
  }
});
test('audit samples: bounded chunks, idempotent IGNORE, seven-day pruning, and explicit replace on import', async () => {
  const h = createSqliteHarness();
  const store = new h.storeApi.DesktopTrafficStore();
  await store.open({ filesDir: '/data/app' });
  const now = Date.now();
  assert.equal(h.storeApi.TRAFFIC_SAMPLE_AUDIT_RETENTION_MS, 7 * 24 * 60 * 60 * 1000);
  const fresh = [];
  for (let i = 0; i < 2050; i++) fresh.push(makeSample('fresh-' + i, now - i * 10));
  const expired = makeSample('expired-boundary', now - 7 * 24 * 60 * 60 * 1000 - 1);
  const duplicate = makeSample('fresh-0', now);
  const input = [expired, ...fresh, duplicate];
  assert.equal(await store.replaceSnapshot(fullCommit(input)), 1);
  const sampleBatches = h.calls.batches.filter((batch) => batch.table === 'traffic_samples');
  assert.deepEqual(sampleBatches.map((batch) => batch.count), [1000, 1000, 52]);
  assert.ok(sampleBatches.every((batch) => batch.conflict === 4));
  assert.equal(h.calls.batchResults.filter((r) => r.table === 'traffic_samples').reduce((sum, r) => sum + r.inserted, 0), 2051);
  const retained = sqliteAll(h.db, 'SELECT sample_id FROM traffic_samples ORDER BY sampled_at DESC');
  assert.equal(retained.length, 2050);
  assert.ok(!retained.some((row) => row.sample_id === 'expired-boundary'));
  assert.equal(retained.filter((row) => row.sample_id === 'fresh-0').length, 1);
  const decoded = sqliteAll(h.db, 'SELECT * FROM traffic_samples WHERE sample_id = ?', 'fresh-1')[0];
  assert.equal(decoded.sampled_at, now - 10);
  assert.equal(decoded.egress_upload_bytes, 10);
  assert.equal(decoded.egress_download_bytes, 20);
  assert.equal(decoded.episode_key, 'tun|cfg-alpha|1000');
  assert.equal(decoded.profile_id, 'cfg-alpha');

  // 相同样本重放不重复也不删除；replaceSnapshot(false) 是追加幂等而非整表替换。
  const batchesBefore = h.calls.batches.length;
  assert.equal(await store.replaceSnapshot(fullCommit(input)), 2);
  const replayResults = h.calls.batchResults.filter((result) => result.table === 'traffic_samples').slice(3);
  assert.equal(replayResults.length, 3);
  assert.equal(h.calls.batches.length, batchesBefore + 7, 'four aggregate batches plus three sample batches');
  // 唯一一次插入是已超期的 expired-boundary：上次已被清理，重放后又在同事务按 sampled_at 剪除；所有新鲜样本均 IGNORE。
  assert.equal(replayResults.reduce((sum, r) => sum + r.inserted, 0), 1);
  assert.equal(sqliteAll(h.db, 'SELECT COUNT(*) AS n FROM traffic_samples')[0].n, 2050);
  assert.equal(sqliteAll(h.db, 'SELECT COUNT(*) AS n FROM traffic_buckets')[0].n, 2, 'aggregate rows remain healthy on sample-only replay');

  // 导入替换会清除旧审计样本，不能把导入账本和本机新采样混在一个审计历史里。
  assert.equal(await store.replaceSnapshot(fullCommit([makeSample('imported-only', now)]), true), 3);
  // replaceSamples=true 为导入专用：清空本机审计样本，不信任或恢复导入 JSON 内部的样本。
  assert.deepEqual(sqliteAll(h.db, 'SELECT sample_id FROM traffic_samples'), []);
  assert.deepEqual(sqliteAll(h.db, 'SELECT generation FROM traffic_state WHERE id = 1'), [{ generation: 3 }]);
});

test('replaceSnapshot failure: rolls back state, aggregate rows and samples together, then a retry commits', async () => {
  const h = createSqliteHarness();
  const store = new h.storeApi.DesktopTrafficStore();
  await store.open({ filesDir: '/data/app' });
  assert.equal(await store.replaceSnapshot(fullCommit([makeSample('original', Date.now())])), 1);
  const original = await store.readSnapshot();
  const changed = fullCommit([makeSample('must-not-leak', Date.now())]);
  changed.lastSyncAt = T1 + 9000;
  changed.buckets[0].uploadBytes = 999999;
  changed.profileBytes[0].downloadBytes = 42;
  changed.egressBytes[0].egressLabel = 'Replacement egress';
  changed.names[0].displayName = 'Changed name';
  h.calls.failExecuteFragment = 'DELETE FROM traffic_buckets';
  h.calls.queries.length = 0;
  const commitsBefore = h.calls.commits;
  const rollbacksBefore = h.calls.rollbacks;
  await assert.rejects(() => store.replaceSnapshot(changed), (error) => {
    assert.match(error.message, /^TRAFFIC_DB_WRITE_FAILED: injected execute failure: DELETE FROM traffic_buckets/);
    return true;
  });
  assert.equal(h.calls.commits, commitsBefore, 'failed write must not commit');
  assert.equal(h.calls.rollbacks, rollbacksBefore + 1);
  assert.equal(h.calls.openResultSets, 0);
  // state INSERT OR REPLACE、children batch REPLACE、部分 DELETE 已经执行过，但都必须被回滚。
  assert.ok(h.calls.queries.some((q) => q.sql.includes('FROM traffic_state')));
  assert.deepEqual(sqliteAll(h.db, 'SELECT generation, upload_bytes FROM traffic_buckets ORDER BY start_ms'), [
    { generation: 1, upload_bytes: 100 }, { generation: 1, upload_bytes: 5432 }
  ]);
  assert.deepEqual(sqliteAll(h.db, 'SELECT sample_id FROM traffic_samples'), [{ sample_id: 'original' }]);
  h.calls.failExecuteFragment = '';
  const afterFailure = await store.readSnapshot();
  assert.equal(afterFailure.state.generation, 1);
  assert.equal(afterFailure.state.lastSyncAt, original.state.lastSyncAt);
  assert.deepEqual(afterFailure.buckets, original.buckets);
  assert.deepEqual(afterFailure.profileBytes, original.profileBytes);
  assert.deepEqual(afterFailure.egressBytes, original.egressBytes);
  assert.deepEqual(afterFailure.names, original.names);

  assert.equal(await store.replaceSnapshot(changed), 2);
  const retried = await store.readSnapshot();
  assert.equal(retried.state.generation, 2);
  assert.equal(retried.buckets.find((row) => row.bucketId === HID10).uploadBytes, 999999);
  assert.deepEqual(retried.egressBytes.map((row) => row.egressLabel), ['DIRECT', 'Replacement egress']);
  // 普通快照写入幂等追加审计样本；失败尝试未泄漏样本，成功重试保留原样本并追加新样本。
  assert.deepEqual(sqliteAll(h.db, 'SELECT sample_id FROM traffic_samples ORDER BY sample_id'), [
    { sample_id: 'must-not-leak' }, { sample_id: 'original' }
  ]);
});

test('clearAndReset: one IMMEDIATE transaction commits new anchor, zero lastSync, fresh generation and empty tables', async () => {
  const h = createSqliteHarness();
  const store = new h.storeApi.DesktopTrafficStore();
  await store.open({ filesDir: '/data/app' });
  assert.equal(await store.replaceSnapshot(fullCommit([makeSample('before-clear', Date.now())])), 1);
  const before = Date.now();
  assert.equal(await store.clearAndReset(1, T1 + 777), 2);
  const after = Date.now();
  assert.equal(h.calls.transactions[1], 1);
  assert.equal(h.calls.rollbacks, 0);
  assert.equal(h.calls.openResultSets, 0);
  for (const table of ['traffic_samples', 'traffic_profile_bytes', 'traffic_egress_bytes', 'traffic_profile_names', 'traffic_buckets']) {
    assert.equal(sqliteAll(h.db, 'SELECT COUNT(*) AS n FROM ' + table)[0].n, 0, table + ' must be empty after reset');
  }
  const stateRows = sqliteAll(h.db, 'SELECT * FROM traffic_state');
  assert.equal(stateRows.length, 1);
  assert.equal(stateRows[0].generation, 2);
  assert.equal(stateRows[0].ledger_version, 1);
  assert.equal(stateRows[0].schema_version, 1);
  assert.equal(stateRows[0].anchor_at, T1 + 777);
  assert.equal(stateRows[0].last_sync_at, 0);
  assert.ok(stateRows[0].updated_at >= before && stateRows[0].updated_at <= after);
  const snapshot = await store.readSnapshot();
  assert.deepEqual(snapshot, {
    state: { schemaVersion: 1, ledgerVersion: 1, anchorAt: T1 + 777, lastSyncAt: 0, updatedAt: stateRows[0].updated_at, generation: 2 },
    buckets: [], profileBytes: [], egressBytes: [], names: []
  });
  const clearedAt = T1 + 888;
  assert.equal(await store.clearAndReset(1, clearedAt), 3);
  const again = await store.readSnapshot();
  assert.equal(again.state.anchorAt, clearedAt);
  assert.equal(again.state.lastSyncAt, 0);
  assert.equal(again.state.generation, 3);
});

test('clearAndReset failure: rolls back deletes and state replacement, old ledger remains readable', async () => {
  const h = createSqliteHarness();
  const store = new h.storeApi.DesktopTrafficStore();
  await store.open({ filesDir: '/data/app' });
  const sample = makeSample('kept-on-clear-failure', Date.now());
  assert.equal(await store.replaceSnapshot(fullCommit([sample])), 1);
  h.calls.failExecuteFragment = 'DELETE FROM traffic_profile_names';
  await assert.rejects(() => store.clearAndReset(1, Date.now()), (error) => {
    assert.match(error.message, /^TRAFFIC_DB_CLEAR_FAILED: injected execute failure: DELETE FROM traffic_profile_names/);
    return true;
  });
  assert.equal(h.calls.transactions.length, 2);
  assert.equal(h.calls.commits, 1);
  assert.equal(h.calls.rollbacks, 1);
  assert.equal(h.calls.openResultSets, 0);
  h.calls.failExecuteFragment = '';
  const snapshot = await store.readSnapshot();
  assert.equal(snapshot.state.generation, 1);
  assert.equal(snapshot.state.anchorAt, T0);
  assert.equal(snapshot.state.lastSyncAt, T1);
  assert.equal(snapshot.buckets.length, 2);
  assert.equal(snapshot.profileBytes.length, 2);
  assert.equal(snapshot.egressBytes.length, 2);
  assert.equal(snapshot.names.length, 1);
  assert.deepEqual(sqliteAll(h.db, 'SELECT sample_id FROM traffic_samples'), [{ sample_id: 'kept-on-clear-failure' }]);
  assert.equal(await store.clearAndReset(1, T1 + 1000), 2);
  assert.equal((await store.readSnapshot()).buckets.length, 0);
});

test('readSnapshot fail-closed: empty DB is null; orphan rows without state are rejected, and every ResultSet closes', async () => {
  const h = createSqliteHarness();
  const store = new h.storeApi.DesktopTrafficStore();
  await store.open({ filesDir: '/data/app' });
  assert.equal(await store.readSnapshot(), null);
  assert.equal(h.calls.commits, 1);
  assert.equal(h.calls.rollbacks, 0);
  assert.equal(h.calls.openResultSets, 0);
  // 模拟异常数据库残留子行但 state 缺失：不能悄悄新建空账或丢掉已存字节。
  h.db.prepare('INSERT INTO traffic_buckets (bucket_id, granularity, start_ms, upload_bytes, download_bytes, generation) VALUES (?, ?, ?, ?, ?, ?)')
    .run(HID10, 'hourly', H10, 1, 2, 1);
  await assert.rejects(() => store.readSnapshot(), (error) => {
    assert.match(error.message, /^TRAFFIC_DB_READ_FAILED: TRAFFIC_DB_STATE_MISSING/);
    return true;
  });
  assert.equal(h.calls.commits, 1);
  assert.equal(h.calls.rollbacks, 1);
  assert.equal(h.calls.openResultSets, 0);
  // 第二次读取仍必须拒绝，直到调用方显式处理异常库；结果集不得泄漏。
  await assert.rejects(() => store.readSnapshot(), /TRAFFIC_DB_READ_FAILED: TRAFFIC_DB_STATE_MISSING/);
  assert.deepEqual(sqliteAll(h.db, 'SELECT COUNT(*) AS n FROM traffic_buckets')[0], { n: 1 });
  assert.equal(h.calls.openResultSets, 0);
});
// ---------------------------------------------------------------------------
// Ledger 真实源码 + relationalStore/SQLite + 内存文件描述符/RPC 桩。
// 桩只替代系统边界；文档校验、范围汇总、图表、采样规则、事务编排和 JSON 编解码均执行真实 ArkTS。
// ---------------------------------------------------------------------------
function createLedgerHarness(options = {}) {
  const h = createSqliteHarness();
  const files = new Map();
  const handles = new Map();
  const warns = [];
  let nextFd = 1;
  const fsCalls = { open: [], read: [], write: [], fsync: [], close: [], access: [], unlink: [], readText: [] };
  const faults = { failWrite: false, failOpenUri: '', failUnlink: false, maxReadChunk: options.maxReadChunk || 65536, maxWriteChunk: options.maxWriteChunk || 262144 };

  function putFile(uri, content) {
    const bytes = Buffer.isBuffer(content) ? Buffer.from(content) : Buffer.from(String(content), 'utf8');
    files.set(uri, { bytes });
  }
  function readFile(uri) {
    const entry = files.get(uri);
    return entry ? Buffer.from(entry.bytes) : null;
  }
  const mode = { READ_ONLY: 0, READ_WRITE: 2, CREATE: 64, TRUNC: 512 };
  const fileIo = {
    OpenMode: mode,
    async open(uri, flags) {
      fsCalls.open.push({ uri, flags });
      if (uri === faults.failOpenUri) throw new Error('EACCES: simulated open denied');
      if (flags === mode.READ_ONLY) {
        if (!files.has(uri)) throw new Error('ENOENT: no such file or directory, open ' + uri);
        const fd = nextFd++;
        handles.set(fd, { uri, flags, position: 0 });
        return { fd, uri };
      }
      if ((flags & (mode.READ_WRITE | mode.CREATE | mode.TRUNC)) !== (mode.READ_WRITE | mode.CREATE | mode.TRUNC)) {
        throw new Error('simulated unsupported flags ' + flags);
      }
      putFile(uri, Buffer.alloc(0));
      const fd = nextFd++;
      handles.set(fd, { uri, flags, position: 0 });
      return { fd, uri };
    },
    async stat(fd) {
      const handle = handles.get(fd);
      if (!handle || !files.has(handle.uri)) throw new Error('EBADF: stat on closed or missing descriptor');
      return { size: files.get(handle.uri).bytes.length };
    },
    async read(fd, target) {
      const handle = handles.get(fd);
      if (!handle) throw new Error('EBADF: read on closed descriptor');
      const entry = files.get(handle.uri);
      const remaining = entry.bytes.length - handle.position;
      const count = Math.min(remaining, target.byteLength, faults.maxReadChunk);
      fsCalls.read.push({ fd, requested: target.byteLength, count: Math.max(0, count) });
      if (count <= 0) return 0;
      Buffer.from(target).set(entry.bytes.subarray(handle.position, handle.position + count));
      handle.position += count;
      return count;
    },
    async write(fd, source) {
      const handle = handles.get(fd);
      if (!handle) throw new Error('EBADF: write on closed descriptor');
      if (faults.failWrite) throw new Error('EIO: simulated write failure');
      const entry = files.get(handle.uri);
      const part = Buffer.from(source);
      const count = Math.min(part.length, faults.maxWriteChunk);
      if (count <= 0) throw new Error('simulated zero-byte write');
      fsCalls.write.push({ fd, offered: part.length, count });
      entry.bytes = Buffer.concat([entry.bytes, part.subarray(0, count)]);
      handle.position += count;
      return count;
    },
    async fsync(fd) {
      if (!handles.has(fd)) throw new Error('EBADF: fsync on closed descriptor');
      fsCalls.fsync.push(fd);
    },
    async close(file) {
      if (!file || !handles.has(file.fd)) throw new Error('EBADF: close on closed descriptor');
      fsCalls.close.push(file.fd);
      handles.delete(file.fd);
    },
    async access(uri) {
      fsCalls.access.push(uri);
      return files.has(uri);
    },
    async unlink(uri) {
      if (faults.failUnlink) throw new Error('EIO: simulated unlink failure');
      fsCalls.unlink.push(uri);
      if (!files.has(uri)) throw new Error('ENOENT: unlink missing path');
    },
    async readText(uri) {
      fsCalls.readText.push(uri);
      if (!files.has(uri)) throw new Error('ENOENT: legacy readText missing ' + uri);
      return files.get(uri).bytes.toString('utf8');
    }
  };

  class FakeTextEncoder {
    encodeInto(text) {
      return new Uint8Array(Buffer.from(text, 'utf8'));
    }
  }
  const util = {
    TextEncoder: FakeTextEncoder,
    TextDecoder: {
      create(encoding, decoderOptions) {
        const decoder = new globalThis.TextDecoder(encoding, decoderOptions);
        return { decodeToString(bytes) { return decoder.decode(bytes); } };
      }
    }
  };

  const rpcCalls = [];
  const rpc = { handler: null, state: 1 };
  const client = {
    getState() { return rpc.state; },
    async request(method, args, timeout) {
      rpcCalls.push({ method, args, timeout });
      if (rpc.handler === null) throw new Error('unexpected RPC ' + method);
      return await rpc.handler(method, args);
    }
  };
  const ClashClient = { getInstance() { return client; } };
  const ClashClientState = { Connected: 1, Disconnected: 0 };
  const RpcMethod = { QueryConnections: 'QueryConnections', GetRequestList: 'GetRequestList' };

  let coreState = { phase: 'disconnected', kind: 'local', profileId: '', profileName: '', mode: 'rule', startedAt: 0, error: '' };
  const coreListeners = new Set();
  const desktopCore = {
    state() { return { ...coreState }; },
    subscribe(listener) {
      const newListener = !coreListeners.has(listener);
      coreListeners.add(listener);
      if (newListener) listener({ ...coreState });
    },
    unsubscribe(listener) { coreListeners.delete(listener); }
  };
  function setCore(patch, notify = true) {
    coreState = { ...coreState, ...patch };
    if (notify) for (const listener of [...coreListeners]) listener({ ...coreState });
  }

  const silentConsole = { warn(...args) { warns.push(args.join(' ')); } };
  const flowSampleFromConnection = (connection) => ({
    id: connection.id ?? '', chains: connection.chains ?? [], rule: connection.rule ?? '',
    upload: connection.upload ?? 0, download: connection.download ?? 0, hasAppAttribution: false
  });
  const trafficEgressOf = (chains) => Array.isArray(chains) && chains.length > 0 && typeof chains[0] === 'string' && chains[0].length > 0
    ? chains[0] : 'Unknown';
  const timers = [];
  const fakeSetInterval = (callback, delay) => { timers.push({ callback, delay, cancelled: false }); return timers.length; };
  const fakeClearInterval = (id) => { if (timers[id - 1]) timers[id - 1].cancelled = true; };
  const factory = new Function(
    'fileIo', 'util', 'ClashClient', 'ClashClientState', 'RpcMethod', 'TRAFFIC_UNKNOWN_EGRESS', 'TRAFFIC_BYTE_LIMIT',
    'flowSampleFromConnection', 'trafficEgressOf', 'desktopCore', 'errorText',
    'DesktopTrafficStore', 'DESKTOP_TRAFFIC_DB_SCHEMA_VERSION', 'TRAFFIC_GRANULARITY_HOURLY', 'TRAFFIC_GRANULARITY_DAILY',
    'console', 'setInterval', 'clearInterval',
    plain(ledgerSource) + '\nreturn { DESKTOP_TRAFFIC_LEDGER_VERSION, TRAFFIC_EXPORT_FORMAT, TRAFFIC_HOUR_RETENTION_DAYS, ' +
    'TRAFFIC_HOUR_MS, TRAFFIC_IMPORT_MAX_BYTES, trafficFreshDocument, trafficCloneDocument, trafficHourFloor, trafficDayFloor, ' +
    'validateDocument, parseLegacyDocument, parseImportDocument, observeFlows, trafficRangeTotals, trafficProfileNodeKey, trafficNodesForProfile, trafficChartSlots, ' +
    'trafficHasRolledDailyInRange, DesktopTrafficLedgerService, desktopTrafficLedger };'
  );
  const api = factory(fileIo, util, ClashClient, ClashClientState, RpcMethod, 'Unknown', h.storeApi.TRAFFIC_BYTE_LIMIT, flowSampleFromConnection, trafficEgressOf,
    desktopCore, testErrorText, h.storeApi.DesktopTrafficStore, h.storeApi.DESKTOP_TRAFFIC_DB_SCHEMA_VERSION,
    h.storeApi.TRAFFIC_GRANULARITY_HOURLY, h.storeApi.TRAFFIC_GRANULARITY_DAILY, silentConsole, fakeSetInterval, fakeClearInterval);
  return { h, api, files, fsCalls, faults, rpcCalls, rpc, client, desktopCore, setCore, coreListeners, timers, warns, putFile, readFile };
}

function activeCore(overrides = {}) {
  return {
    phase: 'connected', kind: 'local', profileId: 'cfg-alpha', profileName: 'Home profile', mode: 'rule', startedAt: 5000, error: '', ...overrides
  };
}

async function loadService(env, context = { filesDir: '/data/app' }) {
  const service = new env.api.DesktopTrafficLedgerService();
  service.context = context;
  await service.loadLedger();
  assert.equal(service.loaded, true, 'service must load: ' + service.storageError);
  return service;
}

function connectionFor(id, egress, upload, download) {
  return { id, chains: egress === 'Unknown' ? [] : [egress, 'Proxy'], rule: 'Match', upload, download, start: '2026-01-15T00:00:00Z' };
}

function cleanDocument(doc) {
  return JSON.parse(JSON.stringify(doc));
}

function sampleLedgerDoc(anchor = T0) {
  const doc = cleanDocument({ v: 2, anchorAt: anchor, lastSyncAt: T1, hourly: [], daily: [], profileNames: {} });
  doc.hourly.push({
    start: H10, upload: 1000, download: 2000,
    profiles: [{ profileId: 'cfg-alpha', upload: 800, download: 1600 }, { profileId: 'cfg-beta', upload: 100, download: 200 }],
    egress: [{ egress: 'Node Tokyo', upload: 500, download: 1000 }, { egress: 'DIRECT', upload: 200, download: 300 }]
  });
  doc.daily.push({
    start: DAY_PREV, upload: 50, download: 80,
    profiles: [{ profileId: 'cfg-alpha', upload: 50, download: 80 }],
    egress: [{ egress: 'Node Tokyo', upload: 50, download: 80 }]
  });
  doc.profileNames['cfg-alpha'] = 'Home profile';
  doc.profileNames['cfg-beta'] = 'Work profile';
  return doc;
}

test('import/export schema: v2 envelope and direct ledger validate; parser returns an independent document model', () => {
  const env = createLedgerHarness();
  const { api } = env;
  assert.equal(api.DESKTOP_TRAFFIC_LEDGER_VERSION, 2);
  assert.equal(api.TRAFFIC_EXPORT_FORMAT, 'ClashH-desktop-traffic-v2');
  assert.equal(api.TRAFFIC_HOUR_RETENTION_DAYS, 90);
  assert.equal(api.TRAFFIC_HOUR_MS, 3600000);
  assert.equal(api.TRAFFIC_IMPORT_MAX_BYTES, 8 * 1024 * 1024);
  const doc = sampleLedgerDoc();
  const envelope = { format: api.TRAFFIC_EXPORT_FORMAT, exportedAt: 1798000000123, ledger: doc };
  const parsed = api.parseImportDocument(JSON.stringify(envelope));
  assert.deepEqual(parsed, doc);
  assert.notEqual(parsed, doc);
  assert.deepEqual(api.parseImportDocument(JSON.stringify(doc)), doc, 'legacy direct JSON remains importable');
  assert.deepEqual(api.parseLegacyDocument(JSON.stringify(doc)), doc);
  // 缺省 profileNames 规范化为空对象。
  const withoutNames = cleanDocument(doc);
  delete withoutNames.profileNames;
  assert.deepEqual(api.parseLegacyDocument(JSON.stringify(withoutNames)).profileNames, {});
  // 重新编码可再次通过解析，保持稳定格式。
  const reparsed = api.parseImportDocument(JSON.stringify({ format: api.TRAFFIC_EXPORT_FORMAT, exportedAt: Date.now(), ledger: parsed }));
  assert.deepEqual(reparsed, parsed);
});

test('legacy v1 retains group rows and all totals but never attributes those bytes to actual leaf nodes', () => {
  const { api } = createLedgerHarness();
  const original = sampleLedgerDoc();
  original.v = 1;
  const migrated = api.parseImportDocument(JSON.stringify({ format: 'ClashH-desktop-traffic-v1', exportedAt: Date.now(), ledger: original }));
  assert.equal(migrated.v, 2);
  assert.equal(migrated.hourly[0].egress[0].egress, 'legacy-v1:Node Tokyo');
  assert.equal(migrated.hourly[0].egress[0].download, original.hourly[0].egress[0].download);
  const totals = api.trafficRangeTotals(migrated, H10, H11);
  assert.equal(totals.upload, original.hourly[0].upload);
  assert.equal(totals.download, original.hourly[0].download);
  assert.equal(totals.egressUpload, 0);
  assert.equal(totals.egressDownload, 0);
  assert.equal(totals.egress.length, 0);
  assert.deepEqual(api.parseImportDocument(JSON.stringify(migrated)), migrated);
});
test('validation: rejects malformed, unsupported, over-attributed, unknown-egress and prototype-key inputs', () => {
  const env = createLedgerHarness();
  const { api } = env;
  const doc = sampleLedgerDoc();
  const text = JSON.stringify(doc);
  assert.throws(() => api.parseLegacyDocument('{bad json'), /TRAFFIC_LEDGER_INVALID_JSON/);
  assert.throws(() => api.parseImportDocument('{bad json'), /TRAFFIC_IMPORT_INVALID_JSON/);
  for (const bad of ['null', '[]', '42', '"string"']) {
    assert.throws(() => api.parseImportDocument(bad), /TRAFFIC_IMPORT_INVALID_JSON/, bad);
  }
  assert.throws(() => api.parseImportDocument(JSON.stringify({ format: 'other-app-v9', exportedAt: Date.now(), ledger: doc })), /TRAFFIC_IMPORT_UNSUPPORTED_FORMAT/);
  assert.throws(() => api.parseImportDocument(JSON.stringify({ format: api.TRAFFIC_EXPORT_FORMAT, ledger: doc })), /TRAFFIC_IMPORT_UNSUPPORTED_FORMAT/);
  assert.throws(() => api.parseImportDocument(JSON.stringify({ format: api.TRAFFIC_EXPORT_FORMAT, exportedAt: Number.NaN, ledger: doc })), /TRAFFIC_IMPORT_UNSUPPORTED_FORMAT/);
  assert.throws(() => api.parseImportDocument(JSON.stringify({ format: 123, v: 1 })), /TRAFFIC_IMPORT_UNSUPPORTED_FORMAT/);
  assert.throws(() => api.parseLegacyDocument(JSON.stringify({ ...doc, v: 3 })), /TRAFFIC_LEDGER_INVALID_HEADER/);
  assert.throws(() => api.parseLegacyDocument(JSON.stringify({ ...doc, anchorAt: 0 })), /TRAFFIC_LEDGER_INVALID_HEADER/);
  assert.throws(() => api.parseLegacyDocument(JSON.stringify({ ...doc, lastSyncAt: -1 })), /TRAFFIC_LEDGER_INVALID_HEADER/);

  // 任何分项超过权威总量、出现 Unknown 或重复项都必须拒绝，不能静默裁剪。
  const overEgress = cleanDocument(doc);
  overEgress.hourly[0].egress[0].download = 1901;
  assert.throws(() => api.parseLegacyDocument(JSON.stringify(overEgress)), /TRAFFIC_LEDGER_INVALID_EGRESS/);
  const overProfile = cleanDocument(doc);
  overProfile.hourly[0].profiles[0].upload = 1001;
  assert.throws(() => api.parseLegacyDocument(JSON.stringify(overProfile)), /TRAFFIC_LEDGER_INVALID_PROFILE/);
  const unknown = cleanDocument(doc);
  unknown.hourly[0].egress.push({ egress: 'Unknown', upload: 1, download: 1 });
  assert.throws(() => api.parseLegacyDocument(JSON.stringify(unknown)), /TRAFFIC_LEDGER_INVALID_EGRESS/);
  const duplicateEgress = cleanDocument(doc);
  duplicateEgress.hourly[0].egress.push({ egress: 'DIRECT', upload: 0, download: 0 });
  assert.throws(() => api.parseLegacyDocument(JSON.stringify(duplicateEgress)), /TRAFFIC_LEDGER_INVALID_EGRESS/);
  const duplicateBucket = cleanDocument(doc);
  duplicateBucket.hourly.push({ start: H10, upload: 0, download: 0, profiles: [], egress: [] });
  assert.throws(() => api.parseLegacyDocument(JSON.stringify(duplicateBucket)), /TRAFFIC_LEDGER_INVALID_BUCKET/);
  const duplicateProfile = cleanDocument(doc);
  duplicateProfile.hourly[0].profiles.push({ profileId: 'cfg-beta', upload: 0, download: 0 });
  assert.throws(() => api.parseLegacyDocument(JSON.stringify(duplicateProfile)), /TRAFFIC_LEDGER_INVALID_PROFILE/);
  const fractional = cleanDocument(doc);
  fractional.hourly[0].download = 2000.5;
  assert.throws(() => api.parseLegacyDocument(JSON.stringify(fractional)), /TRAFFIC_LEDGER_INVALID_BUCKET/);
  const negative = cleanDocument(doc);
  negative.daily[0].upload = -1;
  assert.throws(() => api.parseLegacyDocument(JSON.stringify(negative)), /TRAFFIC_LEDGER_INVALID_BUCKET/);
  const unsafe = cleanDocument(doc);
  unsafe.hourly[0].upload = Number.MAX_SAFE_INTEGER + 1;
  assert.throws(() => api.parseLegacyDocument(JSON.stringify(unsafe)), /TRAFFIC_LEDGER_INVALID_BUCKET/);

  for (const key of ['__proto__', 'prototype', 'constructor', 'toString']) {
    const names = { 'cfg-alpha': 'Home profile' };
    Object.defineProperty(names, key, { value: 'poison', enumerable: true, configurable: true, writable: true });
    assert.throws(() => api.parseLegacyDocument(JSON.stringify({ ...doc, profileNames: names })), /TRAFFIC_LEDGER_INVALID_NAMES/, key);
  }
  assert.throws(() => api.parseLegacyDocument(JSON.stringify({ ...doc, profileNames: { 'cfg-alpha': 123 } })), /TRAFFIC_LEDGER_INVALID_NAMES/);
  assert.equal(api.parseLegacyDocument(text).hourly[0].upload, 1000, 'valid baseline doc remains unaffected');
});

test('profile-node keys distinguish the same leaf in separate configurations without historical guesswork', () => {
  const { api } = createLedgerHarness();
  const doc = api.trafficFreshDocument(T0);
  doc.hourly.push({start:H10, upload:100, download:200, profiles:[],
    egress:[
      {egress:api.trafficProfileNodeKey('a:1','Tokyo'), upload:10,download:30},
      {egress:api.trafficProfileNodeKey('b','Tokyo'), upload:20,download:40},
      {egress:'Tokyo', upload:7,download:9}
    ]});
  assert.deepEqual(api.trafficNodesForProfile(doc,H10,H11,'a:1'),[{egress:'Tokyo',upload:10,download:30}]);
  assert.deepEqual(api.trafficNodesForProfile(doc,H10,H11,'b'),[{egress:'Tokyo',upload:20,download:40}]);
  assert.deepEqual(api.trafficRangeTotals(doc,H10,H11).egress,[{egress:'Tokyo',upload:37,download:79}]);
});
test('trafficRangeTotals: confirmed profiles and egress aggregate separately; residual bytes are never allocated', () => {
  const env = createLedgerHarness();
  const { api } = env;
  const doc = api.trafficFreshDocument(T0);
  const b1 = {
    start: H10, upload: 100, download: 200,
    profiles: [{ profileId: 'cfg-a', upload: 40, download: 100 }, { profileId: 'cfg-b', upload: 10, download: 20 }],
    egress: [{ egress: 'Node A', upload: 30, download: 80 }]
  };
  const b2 = {
    start: H11, upload: 50, download: 100,
    profiles: [{ profileId: 'cfg-a', upload: 20, download: 50 }],
    egress: [{ egress: 'Node A', upload: 10, download: 30 }, { egress: 'DIRECT', upload: 0, download: 20 }]
  };
  const outside = { start: H11 + HOUR_MS, upload: 9999, download: 9999, profiles: [{ profileId: 'cfg-a', upload: 9999, download: 9999 }], egress: [{ egress: 'Node A', upload: 9999, download: 9999 }] };
  const dailyOutside = { start: DAY_PREV, upload: 7777, download: 7777, profiles: [{ profileId: 'cfg-a', upload: 7777, download: 7777 }], egress: [{ egress: 'DIRECT', upload: 7777, download: 7777 }] };
  doc.hourly.push(b1, b2, outside);
  doc.daily.push(dailyOutside);
  const totals = api.trafficRangeTotals(doc, H10, H11 + HOUR_MS);
  assert.equal(totals.upload, 150);
  assert.equal(totals.download, 300);
  assert.equal(totals.profileUpload, 70);
  assert.equal(totals.profileDownload, 170);
  assert.equal(totals.egressUpload, 40);
  assert.equal(totals.egressDownload, 130);
  assert.deepEqual(totals.profiles, [
    { profileId: 'cfg-a', upload: 60, download: 150 },
    { profileId: 'cfg-b', upload: 10, download: 20 }
  ]);
  assert.deepEqual(totals.egress, [
    { egress: 'Node A', upload: 40, download: 110 },
    { egress: 'DIRECT', upload: 0, download: 20 }
  ]);
  // 明确未被任何分项/出口确认的残差，不得出现虚构分摊条目。
  assert.equal(totals.upload - totals.profileUpload, 80);
  assert.equal(totals.download - totals.profileDownload, 130);
  assert.equal(totals.upload - totals.egressUpload, 110);
  assert.equal(totals.download - totals.egressDownload, 170);
  assert.ok(totals.profiles.every((row) => !['未知', '未归因', 'Unknown', 'residual'].includes(row.profileId)));
  assert.ok(totals.egress.every((row) => !['未知', '未归因', 'Unknown', 'residual'].includes(row.egress)));
  // 区间右开：[H10,H11) 只包含首个小时桶。
  const firstOnly = api.trafficRangeTotals(doc, H10, H11);
  assert.equal(firstOnly.upload, 100);
  assert.equal(firstOnly.download, 200);
  assert.deepEqual(firstOnly.egress.map((row) => row.egress), ['Node A']);
  // 空范围返回零而非对全量作猜测。
  const empty = api.trafficRangeTotals(doc, H11 + HOUR_MS, H11 + HOUR_MS);
  assert.equal(empty.upload, 0);
  assert.equal(empty.download, 0);
  assert.deepEqual(empty.profiles, []);
  assert.deepEqual(empty.egress, []);
});

test('selected date cleanup atomically removes only selected buckets and audit rows', async () => {
  const env = createLedgerHarness();
  const service = await loadService(env);
  const today = env.api.trafficDayFloor(Date.now());
  const yesterday = env.api.trafficDayFloor(today - 3600000);
  const tomorrow = env.api.trafficDayFloor(today + 25 * 3600000);
  const doc = env.api.trafficFreshDocument(yesterday);
  doc.hourly.push({start:yesterday+3600000,upload:5,download:11,profiles:[],egress:[]},
    {start:today+3600000,upload:7,download:23,profiles:[],egress:[]});
  service.doc = doc;
  service.pendingSamples = [makeSample('keep-yesterday', yesterday+3600000), makeSample('delete-today',today+3600000)];
  await service.clearDateRange(today,tomorrow);
  assert.equal(service.doc.hourly.length,1);
  assert.equal(service.doc.hourly[0].start,yesterday+3600000);
  assert.equal(service.doc.hourly[0].download,11);
  const rows=sqliteAll(env.h.db,'SELECT sample_id FROM traffic_samples ORDER BY sample_id');
  assert.deepEqual(rows.map(r=>r.sample_id),['keep-yesterday']);
  await assert.rejects(service.clearDateRange(today+1,tomorrow),/TRAFFIC_DATE_RANGE_INVALID/);
});
test('trafficChartSlots: hourly bars aggregate real buckets, include zero gaps, conserve totals and respect end-exclusive range', () => {
  const env = createLedgerHarness();
  const { api } = env;
  const doc = api.trafficFreshDocument(T0);
  doc.lastSyncAt = T1;
  doc.hourly.push(
    { start: H10, upload: 10, download: 20, profiles: [], egress: [] },
    { start: H11, upload: 5, download: 15, profiles: [], egress: [] },
    { start: H11 + 2 * HOUR_MS, upload: 3, download: 7, profiles: [], egress: [] },
    { start: H11 + 4 * HOUR_MS, upload: 5000, download: 6000, profiles: [], egress: [] }
  );
  const to = H11 + 4 * HOUR_MS;
  const slots = api.trafficChartSlots(doc, H10, to, true, 4);
  assert.ok(slots.length >= 2 && slots.length <= 4);
  assert.equal(slots[0].start, H10);
  assert.equal(slots[slots.length - 1].end, to);
  for (let i = 1; i < slots.length; i++) assert.equal(slots[i].start, slots[i - 1].end, 'slots contiguous');
  for (const slot of slots) {
    assert.ok(slot.end > slot.start);
    assert.ok(Number.isSafeInteger(slot.upload) && slot.upload >= 0);
    assert.ok(Number.isSafeInteger(slot.download) && slot.download >= 0);
  }
  assert.equal(slots.reduce((sum, slot) => sum + slot.upload, 0), 18, 'only buckets inside range; later bucket excluded');
  assert.equal(slots.reduce((sum, slot) => sum + slot.download, 0), 42);
  // maxBars 较大时逐小时；H12 为空桶仍须占位为 0，不以邻居填充。
  const precise = api.trafficChartSlots(doc, H10, to, true, 36);
  // [H10, H15) 是五小时：H10、H11、H12、H13、H14，H15 桶属于右端之外。压缩时最后一格也必须止于 H15。
  assert.equal(slots[slots.length - 1].end, to, 'compressed final slot never extends past the end-exclusive range');
  assert.equal(precise.length, 5);
  assert.deepEqual(precise.map((slot) => slot.start), [H10, H11, H12, H13, H14]);
  assert.deepEqual(precise.map((slot) => slot.upload), [10, 5, 0, 3, 0]);
  assert.deepEqual(precise.map((slot) => slot.download), [20, 15, 0, 7, 0]);
  assert.deepEqual(api.trafficChartSlots(doc, H10, H10, true, 36), []);
  assert.deepEqual(api.trafficChartSlots(doc, to, H10, true, 36), []);
});

test('trafficChartSlots: daily view merges rolled daily and hourly facts without double counting or inventing history', () => {
  const env = createLedgerHarness();
  const { api } = env;
  const doc = api.trafficFreshDocument(T0);
  doc.lastSyncAt = T1;
  const day2 = DAY15 + 86400000;
  const day3 = day2 + 86400000;
  doc.daily.push(
    { start: DAY_PREV, upload: 40, download: 60, profiles: [], egress: [] },
    { start: DAY15, upload: 100, download: 200, profiles: [], egress: [] }
  );
  doc.hourly.push(
    { start: H10, upload: 10, download: 20, profiles: [], egress: [] },
    { start: H10 + 13 * HOUR_MS, upload: 5, download: 15, profiles: [], egress: [] }
  );
  const from = DAY15;
  const to = day3;
  const slots = api.trafficChartSlots(doc, from, to, false, 36);
  assert.equal(slots.length, 2, 'one slot per natural day when maxBars permits');
  assert.deepEqual(slots.map((slot) => slot.start), [DAY15, day2]);
  assert.deepEqual(slots.map((slot) => slot.end), [day2, day3]);
  assert.deepEqual(slots.map((slot) => slot.upload), [115, 0], 'rolled daily plus today hourly; absent day stays zero');
  assert.deepEqual(slots.map((slot) => slot.download), [235, 0]);
  assert.equal(api.trafficHasRolledDailyInRange(doc, from, to), true);
  assert.equal(api.trafficHasRolledDailyInRange(doc, day3, day3 + 86400000), false);
  assert.equal(api.trafficHasRolledDailyInRange(doc, DAY_PREV, DAY15), true);
  // 窄宽度压缩柱数仍保持总量守恒，并且最多 maxBars 个槽位。
  // 日视图压缩到一根柱：应合并两天并保持日账与小时分桶的总量；已滚动日账不会出现在小时图，小时图由前一项单测验证。
  const compressed = api.trafficChartSlots(doc, from, to, false, 1);
  assert.ok(compressed.length > 0 && compressed.length <= 3);
  assert.equal(compressed.reduce((sum, slot) => sum + slot.upload, 0), 115);
  assert.equal(compressed.reduce((sum, slot) => sum + slot.download, 0), 235);
});
// __SERVICE_TESTS__

test('sampleNow: native nil history and nil active list are successful empty samples, malformed history remains degraded', async () => {
  const env = createLedgerHarness();
  const service = await loadService(env);
  env.setCore(activeCore(), false);
  let total = 0;
  let history = 'null';
  env.rpc.handler = async (method) => method === 'QueryConnections'
    ? JSON.stringify({uploadTotal: total, downloadTotal: total * 2, connections: null}) : history;
  await service.sampleNow();
  assert.equal(service.state().historyError, '');
  assert.equal(service.state().lastSampleError, '');
  total = 10;
  await service.sampleNow();
  assert.equal(service.state().historyError, '');
  assert.equal(env.api.trafficRangeTotals(service.state().doc, 0, Number.MAX_SAFE_INTEGER).upload, 10);
  for (const invalid of ['{}', '"null"', 'false', '1', '{broken']) {
    history = invalid;
    await service.sampleNow();
    assert.notEqual(service.state().historyError, '', invalid + ' must not pretend empty success');
  }
  history = '[]';
  await service.sampleNow();
  assert.equal(service.state().historyError, '', 'a later healthy empty response clears the warning');
  env.rpc.handler = async (method) => {
    if (method === 'GetRequestList') throw new Error('RPC_HISTORY_FAILED');
    return JSON.stringify({uploadTotal: 11, downloadTotal: 22, connections: []});
  };
  await service.sampleNow();
  assert.equal(service.state().historyError, 'RPC_HISTORY_FAILED');
  assert.equal(env.api.trafficRangeTotals(service.state().doc, 0, Number.MAX_SAFE_INTEGER).upload, 11,
    'history failure does not discard authoritative totals');
});

test('sampleNow: malformed non-array active connections do not advance the authoritative anchor', async () => {
  const env = createLedgerHarness();
  const service = await loadService(env);
  env.setCore(activeCore(), false);
  env.rpc.handler = async (method) => method === 'QueryConnections'
    ? JSON.stringify({uploadTotal: 0, downloadTotal: 0, connections: []}) : 'null';
  await service.sampleNow();
  env.rpc.handler = async () => JSON.stringify({uploadTotal: 200, downloadTotal: 300, connections: {invalid: true}});
  await service.sampleNow();
  assert.equal(service.state().lastSampleError, 'TRAFFIC_INVALID_CONNECTIONS');
  assert.equal(service.baselineUp, 0);
  assert.equal(service.state().doc.hourly.length, 0);
});

test('closed short flows: final counters in the current sample window are attributed once and persisted', async () => {
  const env = createLedgerHarness();
  const service = await loadService(env);
  const core = activeCore();
  service.applySample(core, 100, 200, [], [], '');
  // Deterministic observation window; the production path always sets this from its successful sample timestamp.
  const now = Date.now();
  service.doc.lastSyncAt = now - 1000;
  const short = {...connectionFor('short', 'Tokyo', 10, 30), start: new Date(now - 500).toISOString()};
  service.applySample(core, 110, 230, [], [short], '');
  let totals = env.api.trafficRangeTotals(service.state().doc, 0, Number.MAX_SAFE_INTEGER);
  assert.deepEqual(totals.egress, [{egress: 'Tokyo', upload: 10, download: 30}]);
  assert.equal(totals.upload, 10);
  assert.equal(totals.download, 30);
  service.applySample(core, 110, 230, [], [short], '');
  totals = env.api.trafficRangeTotals(service.state().doc, 0, Number.MAX_SAFE_INTEGER);
  assert.deepEqual(totals.egress, [{egress: 'Tokyo', upload: 10, download: 30}], 'history replay is not counted twice');
  await service.flush(true);
  const persisted = await service.store.readSnapshot();
  assert.equal(persisted.egressBytes[0].egressLabel, env.api.trafficProfileNodeKey(core.profileId, 'Tokyo'));
  assert.equal(persisted.egressBytes[0].uploadBytes, 10);
  assert.equal(persisted.egressBytes[0].downloadBytes, 30);
  assert.equal(sqliteAll(env.h.db, 'SELECT COUNT(*) AS n FROM traffic_samples')[0].n, 1);
});

test('already-tracked active flow growth is attributed across samples, not only on first observation', async () => {
  const env = createLedgerHarness();
  const service = await loadService(env);
  const core = activeCore();
  // 首次采样只建立会话基线与流基线，不产生归因。
  service.applySample(core, 100, 200, [connectionFor('live', 'Tokyo', 100, 200)], [], '');
  assert.equal(env.api.trafficRangeTotals(service.state().doc, 0, Number.MAX_SAFE_INTEGER).egress.length, 0);
  // 同一活跃流继续增长：增量必须归因到同一出口，而不是静默落入残差。
  service.applySample(core, 300, 500, [connectionFor('live', 'Tokyo', 300, 500)], [], '');
  let totals = env.api.trafficRangeTotals(service.state().doc, 0, Number.MAX_SAFE_INTEGER);
  assert.deepEqual(totals.egress, [{egress: 'Tokyo', upload: 200, download: 300}], 'cross-sample growth must be attributed to the same egress');
  assert.equal(totals.upload, 200);
  assert.equal(totals.download, 300);
  assert.equal(service.state().lastSampleError, '', 'attribution must not silently degrade to residual');
  // 再增长一次，确认持续归因，而不是只在首次观测时记账。
  service.applySample(core, 500, 800, [connectionFor('live', 'Tokyo', 500, 800)], [], '');
  totals = env.api.trafficRangeTotals(service.state().doc, 0, Number.MAX_SAFE_INTEGER);
  assert.deepEqual(totals.egress, [{egress: 'Tokyo', upload: 400, download: 600}]);
  assert.equal(service.state().lastSampleError, '');
});

test('short-flow safety: pre-anchor, missing/future start and over-budget terminal counts remain explicit residual', async () => {
  for (const scenario of ['old', 'missing', 'future', 'over-budget']) {
    const env = createLedgerHarness();
    const service = await loadService(env);
    const core = activeCore();
    service.applySample(core, 100, 200, [], [], '');
    const now = Date.now();
    service.doc.lastSyncAt = now - 1000;
    const start = scenario === 'old' ? new Date(now - 2000).toISOString()
      : scenario === 'missing' ? ''
      : scenario === 'future' ? new Date(now + 60000).toISOString() : new Date(now - 500).toISOString();
    const terminal = {...connectionFor(scenario, 'Tokyo', scenario === 'over-budget' ? 1000 : 10, 30), start};
    service.applySample(core, 110, 230, [], [terminal], '');
    const totals = env.api.trafficRangeTotals(service.state().doc, 0, Number.MAX_SAFE_INTEGER);
    assert.equal(totals.upload, 10, scenario);
    assert.equal(totals.download, 30, scenario);
    assert.equal(totals.egressUpload, 0, scenario);
    assert.equal(totals.egressDownload, scenario === 'over-budget' ? 30 : 0, scenario);
  }
});

test('sampling restart and counter reset seed closed history without re-crediting old connection totals', async () => {
  const env = createLedgerHarness();
  const service = await loadService(env);
  const core = activeCore();
  const terminal = {...connectionFor('old', 'Tokyo', 500, 700), start: new Date(Date.now() - 60000).toISOString()};
  service.applySample(core, 500, 700, [], [terminal], '');
  service.applySample(core, 500, 700, [], [terminal], '');
  assert.equal(service.state().doc.hourly.length, 0);
  service.applySample(core, 0, 0, [], [terminal], '');
  assert.equal(service.state().lastSampleError, 'TRAFFIC_COUNTERS_REBASED');
  service.applySample(core, 10, 20, [], [terminal], '');
  const totals = env.api.trafficRangeTotals(service.state().doc, 0, Number.MAX_SAFE_INTEGER);
  assert.equal(totals.upload, 10);
  assert.equal(totals.download, 20);
  assert.deepEqual(totals.egress, []);
});


test('application attribution is explicitly capability-limited and never inferred from domains or OS-wide usage', () => {
  assert.match(pageSource, /当前普通应用权限无法可靠将连接归属映射为应用名称/);
  assert.match(pageSource, /受平台限制 \/ 未归因，不猜测/);
  assert.doesNotMatch(ledgerSource, /getUid(?:Rx|Tx)Bytes|getBundleNameByUid|metadata\.host/);
});

test('ability lifecycle: sampling happens before TrafficPage opens, and duplicate starts use one timer and core observer', async () => {
  const env = createLedgerHarness();
  const service = new env.api.DesktopTrafficLedgerService();
  const context = {filesDir: '/data/app'};
  let up = 0, down = 0;
  let history = [];
  env.rpc.handler = async method => method === 'QueryConnections'
    ? JSON.stringify({uploadTotal:up,downloadTotal:down,connections:null}) : JSON.stringify(history);
  await Promise.all([service.start(context), service.start(context)]);
  assert.equal(env.timers.length, 1);
  assert.equal(env.coreListeners.size, 1);
  // Page is never created: the core's connected event starts a true baseline.
  env.setCore(activeCore());
  await service.sampleNow();
  const now = Date.now();
  service.doc.lastSyncAt = now - 1000;
  up = 4096; down = 8192;
  history = [{...connectionFor('before-page', 'DIRECT',up,down), start:new Date(now - 500).toISOString()}];
  env.timers[0].callback();
  await service.sampleNow();
  const observed = service.state();
  assert.equal(env.api.trafficRangeTotals(observed.doc,0,Number.MAX_SAFE_INTEGER).download,8192);
  assert.deepEqual(env.api.trafficRangeTotals(observed.doc,0,Number.MAX_SAFE_INTEGER).egress,
    [{egress:'DIRECT',upload:4096,download:8192}]);
  // Only now subscribe as if the app navigated to its traffic page.
  let pageState;
  service.subscribe(state => { pageState = state; });
  assert.equal(env.api.trafficRangeTotals(pageState.doc,0,Number.MAX_SAFE_INTEGER).download,8192);
  assert.doesNotMatch(pageSource, /desktopTrafficLedger\.start\(/);
  await service.stop();
  assert.equal(env.timers[0].cancelled,true);
  assert.equal(env.coreListeners.size,0);
  assert.equal(service.store,null);
  assert.equal(sqliteAll(env.h.db,'SELECT download_bytes FROM traffic_buckets')[0].download_bytes,8192);
});

test('final sample drains in-flight reads and flushes the last counter increment before disconnect', async () => {
  const env = createLedgerHarness();
  const service = new env.api.DesktopTrafficLedgerService();
  await service.start({filesDir:'/data/app'});
  let total = 0;
  env.rpc.handler = async method => method === 'QueryConnections'
    ? JSON.stringify({uploadTotal:total,downloadTotal:total,connections:[]}) : 'null';
  env.setCore(activeCore());
  await service.sampleNow();
  total = 1024;
  await service.finalSampleBeforeDisconnect();
  assert.equal(sqliteAll(env.h.db,'SELECT upload_bytes FROM traffic_buckets')[0].upload_bytes,1024);
  env.setCore({phase:'disconnected'});
  await service.stop();
  assert.equal(env.timers[0].cancelled,true);
  assert.equal(env.coreListeners.size,0);
  // Idempotent shutdown cannot re-add or re-open anything.
  await service.stop();
  assert.equal(sqliteAll(env.h.db,'SELECT upload_bytes FROM traffic_buckets')[0].upload_bytes,1024);
});

test('same-session TUN settings reload preserves ledger anchor, true new connection clears it', async () => {
  const env = createLedgerHarness();
  const service = await loadService(env);
  const core = activeCore({kind:'tun'});
  service.applySample(core,10,20,[],[],'');
  service.applyCoreState(core,false);
  const original = service.episodeKey;
  service.applyCoreState({...core,phase:'connecting'},false);
  assert.equal(service.episodeKey,original);
  service.applyCoreState(core,false);
  service.applySample(core,30,50,[],[],'');
  const totals=env.api.trafficRangeTotals(service.state().doc,0,Number.MAX_SAFE_INTEGER);
  assert.equal(totals.upload,20);
  assert.equal(totals.download,30);
  service.applyCoreState({...core,phase:'connecting',startedAt:0},false);
  assert.equal(service.episodeKey,'');
  service.applySample({...core,startedAt:6000},70,100,[],[],'');
  assert.equal(env.api.trafficRangeTotals(service.state().doc,0,Number.MAX_SAFE_INTEGER).download,30);
});

test('publishing without an open traffic page never copies the ledger', async () => {
  const env = createLedgerHarness();
  const service = await loadService(env);
  const core = activeCore();
  let reads = 0;
  service.applySample(core, 0, 0, [], [], '');
  const hourly = service.doc.hourly;
  service.doc.hourly = new Proxy(hourly, { get(target, key) { if (key === 'map') reads += 1; return Reflect.get(target, key); } });
  service.publish();
  assert.equal(reads, 0);
});

test('state snapshots copy only changed buckets and never expose the live ledger', async () => {
  const env = createLedgerHarness();
  const service = await loadService(env);
  service.doc = sampleLedgerDoc();
  const core = activeCore();
  service.applySample(core, 0, 0, [], [], '');
  service.applySample(core, 10, 20, [], [], '');
  const before = service.state().doc;
  service.applySample(core, 15, 30, [], [], '');
  const after = service.state().doc;
  const last = after.hourly.length - 1;
  assert.equal(before.hourly[last].upload, 10, 'published snapshots stay immutable');
  assert.equal(after.hourly[last].upload, 15);
  assert.notEqual(after.hourly[last], service.doc.hourly[last]);
  const rows = [...before.hourly, ...before.daily];
  const same = [...after.hourly, ...after.daily].filter(row => rows.includes(row));
  assert.equal(same.length, rows.length - 1, 'unchanged history is reused');
  assert.deepEqual(cleanDocument(after), cleanDocument(service.doc));
});
