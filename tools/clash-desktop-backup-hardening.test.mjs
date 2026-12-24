// 备份加固回归：直接执行真实的 BackupService、BackupCrypto、DesktopCoreService 和设置页纯逻辑。
// Node 测试只替代宿主 API（文件、偏好、系统加密桥接与 RPC 边界），不替代被测业务判断。
import assert from 'node:assert/strict';
import { createCipheriv, createDecipheriv, pbkdf2Sync, randomBytes } from 'node:crypto';
import { readFileSync } from 'node:fs';
import { stripTypeScriptTypes } from 'node:module';
import test from 'node:test';

const SOURCE_ROOT = new URL('../entry/src/main/ets/', import.meta.url);
const readSource = path => readFileSync(new URL(path, SOURCE_ROOT), 'utf8');
const plain = source => stripTypeScriptTypes(source.replace(/^import[\s\S]*?from [^;]+;\n/gm, '').replace(/\bexport /g, ''));
const formatSource = readSource('service/BackupFormat.ts');
const formatCode = plain(formatSource);
const formatApi = new Function(formatCode + ';return {buildBackupHeader,parseBackupHeader,backupPayloadFits,validBackupPassword,validBackupSettings,BACKUP_MAX_FILE,BACKUP_MAX_PAYLOAD,BACKUP_MAX_PROFILES,BACKUP_MAX_PROFILE_BYTES,BACKUP_HEADER_SIZE,BACKUP_TAG_SIZE};')();

const DEFAULT_OLD = Object.freeze({ language: 'auto', theme: 'auto', dns: '', mixedPort: 7890, mode: '', domesticDirect: true });
const SETTING_KEYS = Object.freeze(['language', 'theme', 'dns', 'mixedPort', 'mode', 'domesticDirect']);
const GOOD_PASSWORD = 'correct-horse-battery-staple';
const firstNonZero = bytes => { for (let i = 0; i < bytes.length; i++) if (bytes[i] !== 0) return i; return -1; };
const assertZero = (bytes, label) => { assert.ok(bytes instanceof Uint8Array, label + ': expected Uint8Array'); assert.equal(firstNonZero(bytes), -1, label + ': sensitive bytes were not cleared'); };
const copyText = value => Object.fromEntries(SETTING_KEYS.map(key => [key, value[key]]));

const nativeTextDecoder = {
  create(encoding, options) {
    const decoder = new globalThis.TextDecoder(encoding, options);
    return { decodeToString: input => decoder.decode(input) };
  }
};
const nativeUtil = {
  TextEncoder: class { encodeInto(value) { return new globalThis.TextEncoder().encode(value); } },
  TextDecoder: nativeTextDecoder
};
function recordingUtil(buffers) {
  return {
    TextEncoder: class { encodeInto(value) { const bytes = new globalThis.TextEncoder().encode(value); buffers.push(bytes); return bytes; } },
    TextDecoder: nativeTextDecoder
  };
}

const backupServiceCode = plain(readSource('service/BackupService.ets'));
/**
 * Isolated production-service module. Preferences are an in-memory Map only because ArkData is unavailable to Node;
 * repository timing, calls and failures are explicit so ordering can be asserted without inventing a successful commit.
 */
function createServiceHarness(options = {}) {
  const state = new Map(Object.entries(options.oldSettings ?? DEFAULT_OLD));
  const writes = [];
  const events = [];
  const encoderBuffers = [];
  const repoCalls = [];
  let commits = 0, lastCommit = null, snapshots = 0, flushes = 0, warmUps = 0, warmResets = 0;
  let gate = false;
  const prefs = {
    async get(key, fallback) { events.push('settings:get:' + key); return state.has(key) ? state.get(key) : fallback; },
    async put(key, value) {
      writes.push({ op: 'put', key, value }); events.push('settings:put:' + key);
      if (options.onPut) options.onPut(key, value, writes);
      state.set(key, value);
    },
    async flush() {
      flushes += 1; writes.push({ op: 'flush' }); events.push('settings:flush');
      if (options.onFlush) options.onFlush(flushes, writes);
    }
  };
  const snapshot = options.snapshot ?? {
    current: 'p1', entries: [{ profile: { uid: 'p1', name: 'Saved profile', type: 'local' }, content: 'synthetic YAML' }]
  };
  class Repository {
    constructor(context) { this.context = context; }
    async snapshotForBackup() { snapshots += 1; if (options.snapshotError) throw options.snapshotError; return snapshot; }
    async restoreFromBackup(profiles, replace, before) {
      repoCalls.push({ type: 'begin', replace });
      try {
        await before();
        events.push('repo:after-before');
        if (options.afterBefore) await options.afterBefore(profiles, replace);
        commits += 1; lastCommit = { profiles, replace }; repoCalls.push({ type: 'commit', replace }); events.push('repo:commit');
      } catch (error) { repoCalls.push({ type: 'abort', replace }); events.push('repo:abort'); throw error; }
    }
  }
  class VpnSessionStore { constructor(context) { this.context = context; } async read() { const desired = typeof options.desired === 'function' ? options.desired() : options.desired; return { desired: desired ?? false }; } }
  const VpnControlService = { isConnecting() { return typeof options.connecting === 'function' ? Boolean(options.connecting()) : Boolean(options.connecting); } };
  const fileIo = options.fileIo ?? { OpenMode: { READ_ONLY: 1, READ_WRITE: 2, CREATE: 4, TRUNC: 8 } };
  const util = recordingUtil(encoderBuffers);
  const sealBackup = options.sealBackup ?? (async () => { throw new Error('unexpected sealBackup'); });
  const openBackup = options.openBackup ?? (async () => { throw new Error('unexpected openBackup'); });
  const beginProfileRestore = () => { if (gate) return false; gate = true; events.push('gate:begin'); return true; };
  const endProfileRestore = () => { gate = false; events.push('gate:end'); };
  const awaitWarmUp = async () => { warmUps += 1; events.push('service:awaitWarmUp'); };
  const resetWarmUp = () => { warmResets += 1; events.push('service:resetWarmUp'); };
  const isOwnVpnActive = async () => typeof options.active === 'function' ? options.active() : (options.active ?? false);
  const inspectConfigContent = content => options.inspectConfig ? options.inspectConfig(content) : { valid: true };
  const preferences = { async getPreferences() { return prefs; } };
  const Uint8ArrayImpl = options.Uint8Array ?? Uint8Array;
  const factory = new Function('preferences', 'fileIo', 'util', 'ProfileRepository', 'sealBackup', 'openBackup', 'beginProfileRestore', 'endProfileRestore', 'VpnControlService', 'VpnSessionStore', 'isOwnVpnActive', 'awaitWarmUp', 'resetWarmUp', 'inspectConfigContent', 'Uint8Array',
    formatCode + '\n' + backupServiceCode + '\nreturn { BackupService, setBackupExtraOfflineGuard, setBackupFaultInjectorForTest };');
  const api = factory(preferences, fileIo, util, Repository, sealBackup, openBackup, beginProfileRestore, endProfileRestore, VpnControlService, VpnSessionStore, isOwnVpnActive, awaitWarmUp, resetWarmUp, inspectConfigContent, Uint8ArrayImpl);
  const service = new api.BackupService({ filesDir: '/synthetic/app/files', cacheDir: '/synthetic/app/cache' });
  const doc = options.doc ?? {
    version: 1, createdAt: Date.now(),
    profiles: { current: 'p1', entries: [{ profile: { uid: 'p1', name: 'Saved profile', type: 'local' }, content: 'synthetic YAML' }] },
    settings: { language: 'en-US', theme: 'dark', dns: '1.1.1.1', mixedPort: 9999, mode: 'global', domesticDirect: false }
  };
  return {
    service, doc, writes, events, encoderBuffers, repoCalls,
    values: () => Object.fromEntries(state),
    stats: () => ({ commits, snapshots, flushes, warmUps, warmResets }),
    gate: () => gate, lastCommit: () => lastCommit,
    setFaultInjector: injector => api.setBackupFaultInjectorForTest(injector),
    setGuard: guard => api.setBackupExtraOfflineGuard(guard)
  };
}
async function rejection(promise, expectedMessage) {
  try { await promise; } catch (error) { assert.equal(error.message, expectedMessage); return error; }
  assert.fail('expected rejection with ' + expectedMessage);
}

const coreCode = plain(readSource('desktop/DesktopCoreService.ets'));
const QUERY_TUNNEL_STATE = 37;
const CORE_CONNECTED = 'connected';
/** Load the actual desktop service; only the platform RPC client and host suspension probe are external. */
function createCoreHarness(options = {}) {
  const requests = [];
  let suspended = options.suspended ?? false;
  const client = {
    getState: () => options.clientState ?? CORE_CONNECTED,
    async request(method, params, timeout) {
      requests.push({ method, params, timeout });
      if (options.request) return await options.request(method, params, timeout);
      return JSON.stringify({ localRunning: false, running: false });
    },
    onMessage() {}, offMessage() {}
  };
  const Core = new Function('ClashClient', 'ClashClientState', 'RpcMethod', 'isDesktopLocalHostSuspended',
    coreCode + '\nreturn DesktopCoreService;')({ getInstance: () => client }, { Connected: CORE_CONNECTED }, { QueryTunnelState: QUERY_TUNNEL_STATE }, () => suspended);
  const core = new Core();
  core.snapshot.phase = options.phase ?? 'disconnected';
  core.snapshot.kind = options.kind ?? '';
  core.localListenerMayBeActive = options.marker ?? false;
  core.tunHandoffPending = options.tunHandoffPending ?? false;
  return { core, requests, setSuspended: value => { suspended = value; }, client };
}

// ── 仅内存故障点：默认关闭、调用时机、回滚成功与回滚失败 ─────────────────────
test('fault injector is null by default, has no UI entry and clearing it restores normal behavior', async () => {
  const source = readSource('service/BackupService.ets');
  assert.match(source, /let backupFaultInjector: BackupFaultInjector \| null = null;/);
  assert.match(source, /if \(backupFaultInjector !== null\) backupFaultInjector\(point\);/);
  assert.equal((source.match(/setBackupFaultInjectorForTest\(/g) || []).length, 1, 'only the exported test hook changes the injector');
  assert.doesNotMatch(readSource('desktop/SettingsPage.ets'), /BackupFaultInjector|setBackupFaultInjectorForTest|backupFaultInjector/);
  const h = createServiceHarness();
  await h.service.restore(h.doc, false);
  assert.deepEqual(h.values(), DEFAULT_OLD, 'fresh module has no injected failure and merge keeps settings');
  assert.equal(h.stats().commits, 1);
  const points = [];
  h.setFaultInjector(point => { points.push(point); if (point === 'after_settings_applied') throw new Error('synthetic-injected-failure'); });
  await rejection(h.service.restore(h.doc, true), 'synthetic-injected-failure');
  assert.deepEqual(points, ['after_settings_applied', 'before_settings_rollback'], 'rollback still runs and reaches its own observation point');
  assert.deepEqual(h.values(), DEFAULT_OLD, 'automatic rollback still restores settings');
  assert.equal(h.stats().commits, 1, 'failed replacement did not commit');
  assert.equal(h.gate(), false);
  h.setFaultInjector(null);
  await h.service.restore(h.doc, true);
  assert.deepEqual(points, ['after_settings_applied', 'before_settings_rollback'], 'cleared injector is not called again');
  assert.deepEqual(h.values(), h.doc.settings);
  assert.equal(h.stats().commits, 2);
  assert.equal(h.gate(), false);
});

test('after_settings_applied fires after all six backup values are written and before rollback restores old values', async () => {
  const h = createServiceHarness();
  const seen = {};
  h.setFaultInjector(point => {
    h.events.push('fault:' + point);
    seen[point] = { values: h.values(), writes: h.writes.length, flushes: h.stats().flushes };
    if (point === 'after_settings_applied') throw new Error('synthetic-after-apply');
  });
  await rejection(h.service.restore(h.doc, true), 'synthetic-after-apply');
  assert.deepEqual(Object.keys(seen), ['after_settings_applied', 'before_settings_rollback']);
  assert.deepEqual(seen.after_settings_applied.values, copyText(h.doc.settings), 'all forward settings are already stored at the first point');
  assert.equal(seen.after_settings_applied.flushes, 1);
  assert.deepEqual(seen.before_settings_rollback.values, copyText(h.doc.settings), 'rollback point is before any old value is rewritten');
  assert.equal(seen.before_settings_rollback.writes, seen.after_settings_applied.writes, 'no write happens between the two points');
  const after = h.events.indexOf('fault:after_settings_applied');
  const abort = h.events.indexOf('repo:abort');
  const rollback = h.events.indexOf('fault:before_settings_rollback');
  assert.ok(after >= 0 && after < abort && abort < rollback, 'apply fault → repository abort → rollback fault');
  assert.equal(h.stats().flushes, 2, 'forward flush plus rollback flush');
  assert.deepEqual(h.values(), DEFAULT_OLD);
  assert.equal(h.stats().commits, 0);
  assert.equal(h.stats().warmResets, 0);
  assert.equal(h.gate(), false, 'restore gate is released even when rollback runs');
});

test('before_settings_rollback injection failure reports rollback_failed and does not claim settings were restored', async () => {
  const h = createServiceHarness();
  const points = [];
  h.setFaultInjector(point => {
    points.push(point);
    if (point === 'after_settings_applied') throw new Error('synthetic-primary');
    if (point === 'before_settings_rollback') throw new Error('synthetic-injected-rollback');
  });
  const error = await rejection(h.service.restore(h.doc, true), 'backup_settings_rollback_failed');
  assert.ok(error instanceof Error);
  assert.deepEqual(points, ['after_settings_applied', 'before_settings_rollback']);
  assert.deepEqual(h.values(), copyText(h.doc.settings), 'actual state still holds backup values when rollback fails');
  assert.equal(h.stats().flushes, 1);
  assert.equal(h.stats().commits, 0);
  assert.equal(h.stats().warmResets, 0);
  assert.equal(h.gate(), false);
});

test('repository failure after apply rolls back settings and preserves the original commit error', async () => {
  const h = createServiceHarness({ afterBefore() { throw new Error('synthetic-index-commit'); } });
  const points = [];
  h.setFaultInjector(point => { points.push(point); });
  await rejection(h.service.restore(h.doc, true), 'synthetic-index-commit');
  assert.deepEqual(points, ['after_settings_applied', 'before_settings_rollback']);
  assert.deepEqual(h.values(), DEFAULT_OLD);
  assert.equal(h.stats().flushes, 2);
  assert.equal(h.stats().commits, 0);
  assert.equal(h.gate(), false);
});

test('partial forward settings write rolls back all six keys and preserves the original storage error', async () => {
  let failed = false;
  const h = createServiceHarness({
    onPut(key, value) {
      if (!failed && key === 'mixedPort' && value === 9999) { failed = true; throw new Error('synthetic-settings-write'); }
    }
  });
  await rejection(h.service.restore(h.doc, true), 'synthetic-settings-write');
  assert.equal(failed, true);
  assert.deepEqual(h.values(), DEFAULT_OLD);
  assert.deepEqual(h.writes.filter(item => item.op === 'put').map(item => item.key), ['language', 'theme', 'dns', 'mixedPort', ...SETTING_KEYS]);
  assert.equal(h.stats().flushes, 1, 'failed forward write never flushed; only rollback flushed');
  assert.equal(h.stats().commits, 0);
  assert.equal(h.stats().warmResets, 0);
  assert.equal(h.gate(), false);
});

test('forward flush failure still triggers rollback and keeps the original flush error', async () => {
  const h = createServiceHarness({ onFlush(attempt) { if (attempt === 1) throw new Error('synthetic-settings-flush'); } });
  await rejection(h.service.restore(h.doc, true), 'synthetic-settings-flush');
  assert.deepEqual(h.values(), DEFAULT_OLD);
  assert.equal(h.stats().flushes, 2);
  assert.equal(h.stats().commits, 0);
  assert.equal(h.gate(), false);
});

test('rollback flush failure is classified as backup_settings_rollback_failed rather than a restored state', async () => {
  const h = createServiceHarness({
    afterBefore() { throw new Error('synthetic-commit-after-settings'); },
    onFlush(attempt) { if (attempt === 2) throw new Error('synthetic-rollback-flush'); }
  });
  await rejection(h.service.restore(h.doc, true), 'backup_settings_rollback_failed');
  assert.equal(h.stats().flushes, 2);
  assert.equal(h.stats().commits, 0);
  assert.equal(h.gate(), false);
  // in-memory puts ran, but flush failed: the UI must treat persisted state as unconfirmed, not report success.
});

test('rollback writes back prior values even when they are not valid backup values, still touching only six keys', async () => {
  const legacy = { language: 'legacy', theme: 'sepia', dns: 'legacy-dns', mixedPort: 7890, mode: 'legacy-mode', domesticDirect: true };
  assert.equal(formatApi.validBackupSettings(legacy), false);
  const h = createServiceHarness({ oldSettings: legacy, afterBefore() { throw new Error('synthetic-index-commit'); } });
  await rejection(h.service.restore(h.doc, true), 'synthetic-index-commit');
  assert.deepEqual(h.values(), legacy, 'requireSupported=false permits restoring the previous snapshot');
  assert.equal(h.stats().flushes, 2);
  const keys = new Set(h.writes.filter(item => item.op === 'put').map(item => item.key));
  assert.deepEqual([...keys].sort(), [...SETTING_KEYS].sort());
});

test('replace never writes unknown backup fields, desktop preferences, VPN intent or ledger keys', async () => {
  const oldProtected = { ...DEFAULT_OLD, vpnDesired: true, ledgerEntries: 42, desktopPrefs: '{"theme":"dark"}' };
  const h = createServiceHarness({ oldSettings: oldProtected });
  const extended = Object.assign({}, h.doc.settings, { vpnDesired: false, ledgerEntries: 0, newLedgerRows: [1, 2, 3], desktopPrefs: 'overwritten?', unknownKey: 'ignored' });
  h.doc.settings = extended;
  await h.service.restore(h.doc, true);
  const final = h.values();
  for (const key of SETTING_KEYS) assert.equal(final[key], h.doc.settings[key]);
  assert.equal(final.vpnDesired, true); assert.equal(final.ledgerEntries, 42); assert.equal(final.desktopPrefs, '{"theme":"dark"}');
  assert.equal(Object.hasOwn(final, 'newLedgerRows'), false); assert.equal(Object.hasOwn(final, 'unknownKey'), false);
  const puts = h.writes.filter(item => item.op === 'put');
  assert.deepEqual(puts.map(item => item.key), SETTING_KEYS);
  assert.equal(h.stats().commits, 1); assert.equal(h.gate(), false);
});

test('merge never writes settings and never invokes settings rollback points even when repository commit fails', async () => {
  const h = createServiceHarness({ afterBefore() { throw new Error('synthetic-merge-commit'); } });
  const points = [];
  h.setFaultInjector(point => { points.push(point); });
  await rejection(h.service.restore(h.doc, false), 'synthetic-merge-commit');
  assert.deepEqual(points, []);
  assert.deepEqual(h.values(), DEFAULT_OLD);
  assert.equal(h.writes.length, 0);
  assert.equal(h.stats().commits, 0);
  assert.equal(h.stats().warmResets, 0);
  assert.equal(h.gate(), false);
});

// ── 离线门禁：真实 DesktopCoreService 的本地代理/TUN 判定，并接入真实 BackupService ─────────────
test('desktop guard rejects connected, busy, host-suspended and TUN-handoff states before issuing RPC', async () => {
  const blocked = [
    { phase: 'connecting', kind: 'local', clientState: 'disconnected' },
    { phase: 'disconnecting', kind: 'local', clientState: CORE_CONNECTED, marker: true },
    { phase: 'connected', kind: 'local', clientState: 'disconnected' },
    { phase: 'connected', kind: 'tun', clientState: CORE_CONNECTED },
    { phase: 'disconnected', kind: '', clientState: 'disconnected', suspended: true },
    { phase: 'error', kind: '', clientState: 'disconnected', tunHandoffPending: true }
  ];
  for (const options of blocked) {
    const c = createCoreHarness(options);
    await rejection(c.core.assertOfflineForRestore(), 'backup_requires_offline');
    assert.equal(c.requests.length, 0, JSON.stringify(options));
  }
});

test('desktop guard fails closed when the control channel is lost with a possible local listener; confirmed idle channel permits restore', async () => {
  for (const clientState of ['disconnected', 'connecting']) {
    const lost = createCoreHarness({ clientState, marker: true });
    await rejection(lost.core.assertOfflineForRestore(), 'backup_requires_offline');
    assert.equal(lost.core.localListenerMayBeActive, true, 'unknown listener is never silently declared offline');
    assert.equal(lost.requests.length, 0);
  }
  const idle = createCoreHarness({ clientState: 'disconnected', marker: false });
  await idle.core.assertOfflineForRestore();
  assert.equal(idle.requests.length, 0);
  assert.equal(idle.core.localListenerMayBeActive, false);
});

test('desktop guard requires kernel localRunning and running to be strictly false; missing, non-boolean, malformed or failed RPC rejects', async () => {
  const payloads = [
    { localRunning: true, running: false }, { localRunning: false, running: true }, { localRunning: true, running: true },
    { localRunning: false }, { running: false }, {},
    { localRunning: null, running: false }, { localRunning: 0, running: false }, { localRunning: false, running: 'false' }, { localRunning: false, running: 0 }
  ];
  for (const payload of payloads) {
    const c = createCoreHarness({ clientState: CORE_CONNECTED, marker: true, request: () => JSON.stringify(payload) });
    await rejection(c.core.assertOfflineForRestore(), 'backup_requires_offline');
    assert.deepEqual(c.requests, [{ method: QUERY_TUNNEL_STATE, params: [], timeout: 2000 }]);
    assert.equal(c.core.localListenerMayBeActive, true, 'uncertain payload must not clear the armed marker: ' + JSON.stringify(payload));
  }
  for (const raw of ['null', '[]', 'true', '42', '"offline"', '', '{broken', undefined]) {
    const c = createCoreHarness({ clientState: CORE_CONNECTED, marker: true, request: () => raw });
    await rejection(c.core.assertOfflineForRestore(), 'backup_requires_offline');
    assert.equal(c.requests.length, 1); assert.equal(c.core.localListenerMayBeActive, true);
  }
  const rpcDown = createCoreHarness({ clientState: CORE_CONNECTED, marker: true, request: () => { throw new Error('synthetic-rpc-down'); } });
  await rejection(rpcDown.core.assertOfflineForRestore(), 'backup_requires_offline');
  assert.equal(rpcDown.requests.length, 1); assert.equal(rpcDown.core.localListenerMayBeActive, true);
});

test('desktop guard clears uncertainty only on explicit false for both local listener and TUN', async () => {
  const c = createCoreHarness({ clientState: CORE_CONNECTED, marker: true, request: () => JSON.stringify({ localRunning: false, running: false, extra: 'ignored' }) });
  await c.core.assertOfflineForRestore();
  assert.deepEqual(c.requests, [{ method: QUERY_TUNNEL_STATE, params: [], timeout: 2000 }]);
  assert.equal(c.core.localListenerMayBeActive, false);
  await c.core.assertOfflineForRestore();
  assert.equal(c.requests.length, 2, 'confirmed-offline core can be checked again without losing certainty');
});

test('BackupService restore enforces the registered desktop core guard for active local proxy, TUN and lost-channel uncertainty', async () => {
  const cases = [
    { name: 'local listener actively running', core: { clientState: CORE_CONNECTED, marker: true, request: () => JSON.stringify({ localRunning: true, running: false }) }, rpc: 1 },
    { name: 'TUN actively running', core: { clientState: CORE_CONNECTED, request: () => JSON.stringify({ localRunning: false, running: true }) }, rpc: 1 },
    { name: 'disconnected control channel with possible listener', core: { clientState: 'disconnected', marker: true }, rpc: 0 },
    { name: 'marked TUN handoff pending', core: { clientState: 'disconnected', tunHandoffPending: true }, rpc: 0 }
  ];
  for (const item of cases) {
    const desktop = createCoreHarness(item.core);
    const backup = createServiceHarness();
    backup.setGuard(async () => { await desktop.core.assertOfflineForRestore(); });
    await rejection(backup.service.restore(backup.doc, true), 'backup_requires_offline');
    assert.equal(desktop.requests.length, item.rpc, item.name);
    assert.deepEqual(backup.values(), DEFAULT_OLD, item.name);
    assert.equal(backup.writes.length, 0, item.name + ': rejected before any preference write');
    assert.equal(backup.stats().commits, 0, item.name);
    assert.equal(backup.gate(), false, item.name);
  }
});

test('registered desktop guard permits restore after confirmed local proxy and TUN shutdown, without starting either', async () => {
  const desktop = createCoreHarness({ clientState: CORE_CONNECTED, marker: true });
  let guardCalls = 0;
  const backup = createServiceHarness();
  backup.setGuard(async () => { guardCalls += 1; await desktop.core.assertOfflineForRestore(); });
  await backup.service.restore(backup.doc, true);
  assert.equal(guardCalls, 2, 'guard runs before restore and again inside the commit callback');
  assert.equal(desktop.requests.length, 2);
  assert.equal(desktop.core.localListenerMayBeActive, false);
  assert.deepEqual(backup.values(), copyText(backup.doc.settings));
  assert.equal(backup.stats().commits, 1);
  // The core harness exposes only query/state methods: any attempt to start VPN/local proxy would fail this test.
});

// ── 真实 BackupCrypto 驱动：Node 仅替代系统加密桥接；观察生产代码返回/传入的每个临时缓冲 ─────────
const cryptoCode = plain(readSource('service/BackupCrypto.ets'));
function trackingBytes() {
  const allocated = [];
  class TrackedUint8Array extends Uint8Array { constructor(...args) { super(...args); allocated.push(this); } }
  return { Ctor: TrackedUint8Array, allocated };
}
function createCryptoHarness(options = {}) {
  const captures = { pbkdf: [], updateInputs: [], encryptFinals: [], decryptBlocks: [], decryptFinals: [] };
  const encoderBuffers = [];
  const util = recordingUtil(encoderBuffers);
  const fail = options.fail ?? {};
  const framework = {
    CryptoMode: { ENCRYPT_MODE: 1, DECRYPT_MODE: 2 },
    createKdf() { return { async generateSecret(spec) {
      if (fail.pbkdf) throw fail.pbkdf;
      const data = new Uint8Array(pbkdf2Sync(spec.password, spec.salt, spec.iterations, spec.keySize, 'sha256'));
      captures.pbkdf.push(data); return { data };
    } }; },
    createSymKeyGenerator() { return { async convertKey(bytes) {
      if (fail.convertKey) throw fail.convertKey;
      return { data: new Uint8Array(bytes.data) };
    } }; },
    createRandom() { return { generateRandomSync(size) { return { data: new Uint8Array(randomBytes(size)) }; } }; },
    createCipher() {
      let mode; let cipher; let held = [];
      return {
        async init(whichMode, key, params) {
          if (fail.cipherInit) throw fail.cipherInit;
          mode = whichMode; held = [];
          if (mode === 1) { cipher = createCipheriv('aes-256-gcm', key.data, params.iv.data); cipher.setAAD(params.aad.data); }
          else { cipher = createDecipheriv('aes-256-gcm', key.data, params.iv.data); cipher.setAAD(params.aad.data); cipher.setAuthTag(params.authTag.data); }
        },
        async update(input) {
          captures.updateInputs.push(input.data);
          const out = new Uint8Array(cipher.update(input.data));
          if (mode === 1) return { data: out };
          const hold = options.holdDecryptTail ?? 0;
          if (hold > 0 && out.length > hold) {
            held.push(Buffer.from(out.subarray(out.length - hold)));
            const prefix = out.slice(0, out.length - hold); captures.decryptBlocks.push(prefix); return { data: prefix };
          }
          captures.decryptBlocks.push(out); return { data: out };
        },
        async doFinal() {
          if (mode === 1) {
            if (fail.encryptFinal) throw fail.encryptFinal;
            const data = new Uint8Array(Buffer.concat([cipher.final(), cipher.getAuthTag()])); captures.encryptFinals.push(data); return { data };
          }
          const tail = cipher.final();
          const data = new Uint8Array(held.length > 0 ? Buffer.concat([tail, ...held]) : tail);
          captures.decryptFinals.push(data); return { data };
        }
      };
    }
  };
  const api = new Function('cryptoFramework', 'util', 'canIUse', 'Uint8Array', formatCode + '\n' + cryptoCode + '\nreturn { sealBackup, openBackup };')(framework, util, options.canIUse ?? (() => true), options.Uint8Array ?? Uint8Array);
  return { api, captures, encoderBuffers };
}
const PLAINTEXT = 'synthetic-document-secret-that-must-not-leak';
function sensitiveDocument(label) {
  return new TextEncoder().encode(JSON.stringify({ marker: label, secret: PLAINTEXT, padding: 'A'.repeat(310000) }));
}

test('sealBackup clears encoded password, PBKDF output and every plaintext chunk copy while leaving caller input intact', async () => {
  const crypto = createCryptoHarness();
  const input = sensitiveDocument('seal-success'); const original = input.slice();
  const sealed = await crypto.api.sealBackup(input, GOOD_PASSWORD);
  assert.deepEqual(input, original, 'caller owns and clears its plaintext buffer');
  assert.equal(crypto.encoderBuffers.length, 1); assertZero(crypto.encoderBuffers[0], 'encoded password');
  assert.equal(crypto.captures.pbkdf.length, 1); assert.equal(crypto.captures.pbkdf[0].length, 32); assertZero(crypto.captures.pbkdf[0], 'PBKDF2 output');
  assert.equal(crypto.captures.updateInputs.length, 2, 'plaintext spans two encryption chunks');
  for (const part of crypto.captures.updateInputs) assertZero(part, 'plaintext encryption chunk');
  assert.equal(sealed.length, input.length + formatApi.BACKUP_HEADER_SIZE + formatApi.BACKUP_TAG_SIZE);
  assert.equal(Buffer.from(sealed).includes(Buffer.from(PLAINTEXT)), false);
});

test('sealBackup clears sensible temporary plaintext/PBKDF state on KDF, key-conversion and cipher failures', async () => {
  const pbkdfFailure = createCryptoHarness({ fail: { pbkdf: new Error('synthetic-pbkdf-failure') } });
  await rejection(pbkdfFailure.api.sealBackup(sensitiveDocument('pbkdf-fail'), GOOD_PASSWORD), 'synthetic-pbkdf-failure');
  assert.equal(pbkdfFailure.encoderBuffers.length, 1); assertZero(pbkdfFailure.encoderBuffers[0], 'password after KDF throw');
  const convertFailure = createCryptoHarness({ fail: { convertKey: new Error('synthetic-key-convert-failure') } });
  await rejection(convertFailure.api.sealBackup(sensitiveDocument('convert-fail'), GOOD_PASSWORD), 'synthetic-key-convert-failure');
  assertZero(convertFailure.encoderBuffers[0], 'password after key conversion failure');
  assert.equal(convertFailure.captures.pbkdf.length, 1); assertZero(convertFailure.captures.pbkdf[0], 'KDF bytes after key conversion failure');
  const finalFailure = createCryptoHarness({ fail: { encryptFinal: new Error('synthetic-cipher-final-failure') } });
  await rejection(finalFailure.api.sealBackup(sensitiveDocument('final-fail'), GOOD_PASSWORD), 'synthetic-cipher-final-failure');
  assertZero(finalFailure.encoderBuffers[0], 'password after cipher failure'); assertZero(finalFailure.captures.pbkdf[0], 'PBKDF after cipher failure');
  assert.equal(finalFailure.captures.updateInputs.length, 2); for (const part of finalFailure.captures.updateInputs) assertZero(part, 'plaintext chunk after cipher failure');
});

test('openBackup returns authenticated plaintext to its caller and clears framework plaintext blocks plus held-back final bytes', async () => {
  const sealed = await createCryptoHarness().api.sealBackup(sensitiveDocument('open-success'), GOOD_PASSWORD);
  const crypto = createCryptoHarness({ holdDecryptTail: 16 });
  const opened = await crypto.api.openBackup(sealed, GOOD_PASSWORD);
  assert.deepEqual(opened, sensitiveDocument('open-success'));
  assert.ok(crypto.captures.decryptBlocks.length >= 2, 'multiple framework update results were consumed');
  for (const block of crypto.captures.decryptBlocks) assertZero(block, 'framework decrypt update plaintext');
  assert.equal(crypto.captures.decryptFinals.length, 1); assert.equal(crypto.captures.decryptFinals[0].length, 32, 'nonempty doFinal plaintext (16 held bytes per chunk) was exercised');
  assertZero(crypto.captures.decryptFinals[0], 'framework decrypt final plaintext');
  for (const secret of crypto.encoderBuffers) assertZero(secret, 'password encoding during open');
  for (const derived of crypto.captures.pbkdf) assertZero(derived, 'PBKDF output during open');
  opened.fill(0);
});

test('openBackup wipes its destination buffer and framework plaintext on wrong password or tampered ciphertext/tag', async () => {
  const sealed = await createCryptoHarness().api.sealBackup(sensitiveDocument('open-failure'), GOOD_PASSWORD);
  const variants = [
    { name: 'wrong password', bytes: sealed, password: 'wrong-passphrase-value' },
    { name: 'tampered ciphertext', bytes: sealed.map((byte, i) => i === formatApi.BACKUP_HEADER_SIZE + 5 ? byte ^ 1 : byte), password: GOOD_PASSWORD },
    { name: 'tampered authentication tag', bytes: sealed.map((byte, i) => i === sealed.length - 1 ? byte ^ 1 : byte), password: GOOD_PASSWORD }
  ];
  for (const variant of variants) {
    const tracking = trackingBytes();
    const crypto = createCryptoHarness({ Uint8Array: tracking.Ctor, holdDecryptTail: 16 });
    await rejection(crypto.api.openBackup(variant.bytes, variant.password), 'backup_auth_failed');
    assert.equal(tracking.allocated.length, 1, variant.name + ': exactly one destination buffer');
    assert.equal(tracking.allocated[0].length, variant.bytes.length - formatApi.BACKUP_HEADER_SIZE - formatApi.BACKUP_TAG_SIZE);
    assertZero(tracking.allocated[0], variant.name + ': destination plaintext');
    for (const block of crypto.captures.decryptBlocks) assertZero(block, variant.name + ': update plaintext');
    for (const derived of crypto.captures.pbkdf) assertZero(derived, variant.name + ': derived bytes');
    for (const secret of crypto.encoderBuffers) assertZero(secret, variant.name + ': encoded password');
  }
});

// ── 真实 BackupService 导出/导入：错误分类、Encoded 明文缓冲清零、密码不落盘 ─────────────────
test('exportBytes rejects weak passwords before snapshot/encryption and returns the real sealed bytes while wiping its plaintext', async () => {
  const failSeal = createServiceHarness({ sealBackup: async () => { assert.fail('must not encrypt with weak password'); } });
  for (const weak of ['', '123456789', '          ', 'x'.repeat(129)]) await rejection(failSeal.service.exportBytes(weak), 'backup_password_rule');
  assert.equal(failSeal.stats().snapshots, 0); assert.equal(failSeal.encoderBuffers.length, 0);
  const sealed = new Uint8Array([9, 8, 7, 6]);
  let captured = null;
  const h = createServiceHarness({ sealBackup: async (plain, password) => { captured = { plain, password, json: new TextDecoder().decode(plain) }; return sealed; } });
  const result = await h.service.exportBytes(GOOD_PASSWORD);
  assert.equal(result, sealed); assert.equal(captured.password, GOOD_PASSWORD);
  assert.equal(h.stats().snapshots, 1); assert.equal(h.writes.length, 0, 'export writes no preferences or files');
  const exported = JSON.parse(captured.json);
  assert.equal(exported.version, 1); assert.ok(Number.isSafeInteger(exported.createdAt));
  assert.deepEqual(exported.settings, DEFAULT_OLD); assert.deepEqual(exported.profiles, h.doc.profiles);
  assertZero(captured.plain, 'plaintext handed to encryption');
  assert.ok(h.encoderBuffers.length >= 3, 'content validation and plaintext encodings were observed');
  for (const buffer of h.encoderBuffers) assertZero(buffer, 'temporary JSON/profile encoding');
});

test('exportBytes propagates seal/snapshot errors without writing preferences and wipes all encoded plaintext including on real cipher failure', async () => {
  const crypto = createCryptoHarness({ fail: { encryptFinal: new Error('synthetic-encryption-final') } });
  const h = createServiceHarness({ sealBackup: crypto.api.sealBackup });
  const error = await rejection(h.service.exportBytes(GOOD_PASSWORD), 'synthetic-encryption-final');
  assert.equal(error.message.includes(GOOD_PASSWORD), false);
  assert.equal(h.writes.length, 0); assert.equal(h.stats().snapshots, 1);
  assert.ok(h.encoderBuffers.length >= 1); for (const buffer of h.encoderBuffers) assertZero(buffer, 'service encoding after seal failure');
  assert.equal(crypto.encoderBuffers.length, 1); assertZero(crypto.encoderBuffers[0], 'password after cipher failure');
  assertZero(crypto.captures.pbkdf[0], 'PBKDF bytes after cipher failure');
  assert.ok(crypto.captures.updateInputs.length >= 1); for (const part of crypto.captures.updateInputs) assertZero(part, 'encryption plaintext chunk after failure');
  const snapshotFailure = createServiceHarness({ snapshotError: new Error('synthetic-snapshot-read'), sealBackup: async () => { assert.fail('no encryption without a snapshot'); } });
  await rejection(snapshotFailure.service.exportBytes(GOOD_PASSWORD), 'synthetic-snapshot-read');
  assert.equal(snapshotFailure.stats().snapshots, 1); assert.equal(snapshotFailure.encoderBuffers.length, 0); assert.equal(snapshotFailure.writes.length, 0);
});

test('exportBytes rejects an aggregate payload above the real 24 MiB limit as backup_too_large and clears every encoded copy', async () => {
  const nineMiB = 'a'.repeat(9 * 1024 * 1024);
  const entries = ['p1', 'p2', 'p3'].map((uid, index) => ({ profile: { uid, name: 'Profile ' + index, type: 'local' }, content: nineMiB }));
  const h = createServiceHarness({ snapshot: { current: 'p1', entries }, sealBackup: async () => { assert.fail('oversized payload must not reach encryption'); } });
  await rejection(h.service.exportBytes(GOOD_PASSWORD), 'backup_too_large');
  assert.equal(h.stats().snapshots, 1); assert.equal(h.writes.length, 0);
  assert.ok(h.encoderBuffers.length >= 4, 'three profile byte counts and final aggregate JSON were encoded');
  for (const buffer of h.encoderBuffers) assertZero(buffer, 'large temporary encoding');
});

test('importBytes lets authentication/availability failures through unchanged and never persists or logs a password', async () => {
  for (const code of ['backup_auth_failed', 'backup_crypto_unsupported']) {
    let opened = 0;
    const h = createServiceHarness({ openBackup: async () => { opened += 1; throw new Error(code); } });
    const error = await rejection(h.service.importBytes(new Uint8Array([1, 2, 3]), GOOD_PASSWORD), code);
    assert.equal(opened, 1); assert.equal(error.message.includes(GOOD_PASSWORD), false);
    assert.equal(h.writes.length, 0); assert.deepEqual(h.values(), DEFAULT_OLD);
  }
  let invalidOpened = 0;
  const weak = createServiceHarness({ openBackup: async () => { invalidOpened += 1; return new Uint8Array([1]); } });
  await rejection(weak.service.importBytes(new Uint8Array([1]), 'short'), 'backup_password_rule'); assert.equal(invalidOpened, 0);
  assert.doesNotMatch(readSource('service/BackupService.ets'), /console\.(log|info|warn|error|debug)|hilog\.|password[,}]\s*$/, 'production service has no password logging');
  assert.doesNotMatch(readSource('service/BackupService.ets'), /preferences\.\w+s*\([^)]*password/i);
});

test('importBytes wipes decrypted plaintext on malformed UTF-8/JSON or invalid schema and maps those failures to backup_invalid', async () => {
  const base = createServiceHarness().doc;
  const goodBytes = new TextEncoder().encode(JSON.stringify(base));
  const cases = [
    { name: 'malformed JSON', bytes: new TextEncoder().encode('{"version":1,'), inspect: undefined },
    { name: 'invalid UTF-8', bytes: new Uint8Array([0xff, 0xfe, 0xfd]), inspect: undefined },
    { name: 'invalid schema', bytes: new TextEncoder().encode(JSON.stringify({ ...base, version: 2 })), inspect: undefined },
    { name: 'invalid config content', bytes: goodBytes.slice(), inspect: () => ({ valid: false }) }
  ];
  for (const item of cases) {
    const h = createServiceHarness({ openBackup: async () => item.bytes, inspectConfig: item.inspect });
    await rejection(h.service.importBytes(new Uint8Array([7, 7]), GOOD_PASSWORD), 'backup_invalid');
    assertZero(item.bytes, item.name + ': decrypted plaintext');
    assert.equal(h.writes.length, 0); assert.equal(h.stats().snapshots, 0);
  }
  const h = createServiceHarness({ openBackup: async () => goodBytes });
  const restored = await h.service.importBytes(new Uint8Array([7, 7]), GOOD_PASSWORD);
  assert.deepEqual(restored, base); assertZero(goodBytes, 'valid import plaintext after parsing');
  assert.equal(h.writes.length, 0); assert.equal(h.stats().snapshots, 0);
});

test('importBytes preserves backup_too_large from validation instead of misreporting corrupt JSON, and still wipes oversized plaintext', async () => {
  const nineMiB = 'b'.repeat(9 * 1024 * 1024);
  const entries = ['p1', 'p2', 'p3'].map(uid => ({ profile: { uid, name: uid, type: 'local' }, content: nineMiB }));
  const oversizedDoc = { version: 1, createdAt: Date.now(), profiles: { current: 'p1', entries }, settings: createServiceHarness().doc.settings };
  const plain = new Uint8Array(new TextEncoder().encode(JSON.stringify(oversizedDoc)));
  assert.ok(plain.length > formatApi.BACKUP_MAX_PAYLOAD);
  const h = createServiceHarness({ openBackup: async () => plain });
  await rejection(h.service.importBytes(new Uint8Array([1, 2, 3]), GOOD_PASSWORD), 'backup_too_large');
  assertZero(plain, 'oversized decrypted payload');
  assert.equal(h.writes.length, 0); assert.equal(h.stats().commits, 0);
  assert.ok(h.encoderBuffers.length >= 4); for (const encoded of h.encoderBuffers) assertZero(encoded, 'oversized validation encoding');
});

test('real encryption round-trip through BackupService returns only the document, wipes decrypted bytes and never writes settings or password', async () => {
  const enc = createCryptoHarness();
  const tracking = trackingBytes();
  const dec = createCryptoHarness({ Uint8Array: tracking.Ctor, holdDecryptTail: 16 });
  const h = createServiceHarness({ sealBackup: enc.api.sealBackup, openBackup: dec.api.openBackup });
  const sealed = await h.service.exportBytes(GOOD_PASSWORD);
  assert.ok(sealed.length > formatApi.BACKUP_HEADER_SIZE + formatApi.BACKUP_TAG_SIZE);
  assert.equal(Buffer.from(sealed).includes(Buffer.from('Saved profile')), false);
  assert.equal(Buffer.from(sealed).includes(Buffer.from(PLAINTEXT)), false);
  assert.equal(h.writes.length, 0); assert.equal(h.stats().snapshots, 1);
  for (const buffer of h.encoderBuffers) assertZero(buffer, 'exported JSON or profile bytes');
  assertZero(enc.encoderBuffers[0], 'export password bytes'); assertZero(enc.captures.pbkdf[0], 'export PBKDF bytes');
  for (const part of enc.captures.updateInputs) assertZero(part, 'export plaintext encryption copy');
  const opened = await h.service.importBytes(sealed.slice(), GOOD_PASSWORD);
  assert.equal(opened.version, 1); assert.ok(Number.isSafeInteger(opened.createdAt) && opened.createdAt > 0);
  assert.deepEqual(opened.settings, DEFAULT_OLD); assert.deepEqual(opened.profiles, h.doc.profiles);
  assert.equal(tracking.allocated.length, 1); assertZero(tracking.allocated[0], 'service-cleared decrypted payload');
  for (const block of dec.captures.decryptBlocks) assertZero(block, 'import decrypt update plaintext');
  for (const block of dec.captures.decryptFinals) assertZero(block, 'import decrypt final plaintext');
  assertZero(dec.encoderBuffers[0], 'import password bytes'); assertZero(dec.captures.pbkdf[0], 'import PBKDF bytes');
  assert.equal(h.writes.length, 0, 'import is pure; restore is a separate explicit action'); assert.equal(h.stats().commits, 0);
  assert.equal(JSON.stringify(opened).includes(GOOD_PASSWORD), false, 'password is not part of the backup document');
  const wrongTracking = trackingBytes();
  const wrong = createServiceHarness({ openBackup: createCryptoHarness({ Uint8Array: wrongTracking.Ctor, holdDecryptTail: 16 }).api.openBackup });
  await rejection(wrong.service.importBytes(sealed.slice(), 'wrong-passphrase-value'), 'backup_auth_failed');
  assert.equal(wrongTracking.allocated.length, 1); assertZero(wrongTracking.allocated[0], 'wrong-password destination buffer');
  assert.equal(wrong.writes.length, 0); assert.equal(wrong.stats().commits, 0); assert.deepEqual(wrong.values(), DEFAULT_OLD);
});

test('desktop optional MTU: reject malformed, preserve old v1, ignore on mobile', async () => {
  const base = {...DEFAULT_OLD };
  for (const value of [1279, 1501, 1400.5, '1400', null]) {
    assert.equal(formatApi.validBackupSettings({...base, desktopMtu: value}), false);
  }
  assert.equal(formatApi.validBackupSettings({...base, desktopMtu: 1280}), true);
  assert.equal(formatApi.validBackupSettings(base), true);
  const desktop = createServiceHarness({oldSettings:{...base, desktopMtu:1360}});
  desktop.setGuard(async()=>{});
  await desktop.service.restore(desktop.doc, true);
  assert.equal(desktop.values().desktopMtu, 1360);
  desktop.doc.settings.desktopMtu=1480;
  await desktop.service.restore(desktop.doc,true);
  assert.equal(desktop.values().desktopMtu,1480);
  const mobile=createServiceHarness();
  mobile.doc.settings.desktopMtu=1500;
  await mobile.service.restore(mobile.doc,true);
  assert.equal(Object.hasOwn(mobile.values(),'desktopMtu'),false);
});
test('desktop MTU restored on failed replacement, merge does not write it', async () => {
  const h=createServiceHarness({oldSettings:{...DEFAULT_OLD, desktopMtu:1360}, afterBefore(){throw Error('commit failure')}});
  h.setGuard(async()=>{});
  h.doc.settings.desktopMtu=1500;
  await rejection(h.service.restore(h.doc,true),'commit failure');
  assert.equal(h.values().desktopMtu,1360);
  assert.deepEqual(h.writes.filter(i=>i.key==='desktopMtu').map(i=>i.value),[1500,1360]);
  const merge=createServiceHarness({oldSettings:{...DEFAULT_OLD,desktopMtu:1360}});
  merge.setGuard(async()=>{});
  merge.doc.settings.desktopMtu=1500;
  await merge.service.restore(merge.doc,false);
  assert.equal(merge.values().desktopMtu,1360);
  assert.equal(merge.writes.length,0);
});
