import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { stripTypeScriptTypes } from 'node:module';
import test from 'node:test';

const root = new URL('../entry/src/main/ets/', import.meta.url);
const read = name => readFileSync(new URL(name, root), 'utf8');
const plain = s => stripTypeScriptTypes(s.replace(/^import[\s\S]*?;\n/gm, '').replace(/\bexport /g, ''));
const load = (file, names, bindings = {}) => new Function(...Object.keys(bindings), plain(read(file)) + ';return {' + names + '}')(...Object.values(bindings));
const context = { filesDir: '/fixture', applicationInfo: { name: 'com.example.clashh' } };
const draftApi = loadRuntimeSettings => load('desktop/DesktopConfigDraft.ets',
  'normalizeDesktopDraftMixedPort,loadDesktopDraftMixedPort,DESKTOP_DRAFT_DEFAULT_MIXED_PORT', {
    ProfileOperationQueue: class { async run(operation) { return operation(); } },
    fileIo: {}, util: {}, loadRuntimeSettings
  });

test('draft mixed-port normalization accepts only actual TCP port range integers and falls back safely', () => {
  const api = draftApi(async () => { throw new Error('must not be called'); });
  assert.equal(api.DESKTOP_DRAFT_DEFAULT_MIXED_PORT, 7890);
  for (const port of [1024, 2080, 7890, 65535]) assert.equal(api.normalizeDesktopDraftMixedPort(port), port);
  for (const port of [undefined, null, '7890', 0, 80, 1023, -1, 65536, 99999, 7890.5, NaN, Infinity, -Infinity, true, {}, []]) {
    assert.equal(api.normalizeDesktopDraftMixedPort(port), 7890, 'unsafe draft port ' + String(port) + ' must fall back');
  }
});

test('draft validation reads the real runtime settings source and falls back when persistence is invalid or unavailable', async () => {
  const values = new Map([['mixedPort', 2080]]);
  let fail = false;
  const preferences = { async getPreferences() { return { async get(key, fallback) {
    if (fail) throw new Error('preferences unavailable');
    return values.has(key) ? values.get(key) : fallback;
  } }; } };
  const runtime = load('service/RuntimeSettings.ets', 'loadRuntimeSettings', { preferences, deviceInfo: { deviceType: '2in1' } });
  const api = draftApi(runtime.loadRuntimeSettings);
  assert.equal(await api.loadDesktopDraftMixedPort(context), 2080);
  for (const [stored, expected] of [[1024, 1024], [65535, 65535], ['8080', 8080], [70000, 7890], [1023, 7890], [-1, 7890],
    [0, 7890], [7890.5, 7890], [NaN, 7890], [Infinity, 7890], ['not-a-port', 7890]]) {
    values.set('mixedPort', stored);
    assert.equal(await api.loadDesktopDraftMixedPort(context), expected, 'stored runtime mixedPort ' + String(stored));
  }
  values.set('mixedPort', 2080); fail = true;
  const originalWarn = console.warn; const logged = [];
  console.warn = (...args) => { logged.push(args.join(' ')); };
  try { assert.equal(await api.loadDesktopDraftMixedPort(context), 7890); } finally { console.warn = originalWarn; }
  assert.ok(logged.some(line => line.includes('[RuntimeSettings]')), 'real preference failure must take the runtime loader fallback');
  for (const rejection of [undefined, null, new Error('runtime rejected')]) {
    const unavailable = draftApi(() => Promise.reject(rejection));
    assert.equal(await unavailable.loadDesktopDraftMixedPort(context), 7890);
  }
});

test('all shipped desktop validation call sites use the configured loader instead of hard-coded 7890', () => {
  const repository = read('service/ProfileRepository.ets');
  const draft = read('desktop/DesktopConfigDraft.ets');
  assert.match(repository, /import \{ loadDesktopDraftMixedPort \} from '\.\.\/desktop\/DesktopConfigDraft';/);
  assert.equal((repository.match(/sanitizeSubscriptionConfig\(/g) || []).length, 4);
  assert.equal((repository.match(/sanitizeSubscriptionConfig\(parsed, await loadDesktopDraftMixedPort\(this\.context\)\)/g) || []).length, 4);
  assert.doesNotMatch(repository, /sanitizeSubscriptionConfig\(parsed,\s*\d+\)/);
  assert.equal((draft.match(/loadRuntimeSettings\(context\)/g) || []).length, 1);
  const checks = new Set(['checkDesktopContent', 'createDesktopLocal', 'updateDesktopLocal', 'applyDesktopRules', 'applyDesktopConfigOverrides']);
  for (const name of checks) assert.ok(repository.includes('async ' + name + '('), 'missing validation entrypoint ' + name);
});

function vpnHarness(options = {}) {
  const warningsLog = [];
  const writes = [];
  const releasedLeases = [];
  let gateInstance;
  class TestGate {
    constructor() { this.connecting = false; this.releasing = false; gateInstance = this; }
    beginConnect() { if (this.connecting || this.releasing) return false; this.connecting = true; return true; }
    finishConnect() { this.connecting = false; }
    beginRelease() { if (this.releasing || this.connecting) return false; this.releasing = true; return true; }
    finishRelease() { this.releasing = false; }
    isConnecting() { return this.connecting; }
    isReleasing() { return this.releasing; }
    observationToken() { return 1; }
  }
  const harness = { get gate() { return gateInstance; }, writes, releasedLeases, warningsLog, warmResets: 0, keeperStops: 0, extensionStarts: 0, extensionStops: 0 };
  const client = {
    connectAttempts: 0, disconnectCalls: 0, getState() { return 'disconnected'; },
    async connect() {
      const plan = options.connectRejections || [];
      const index = this.connectAttempts++;
      if (plan.length > 0) throw plan[Math.min(index, plan.length - 1)];
    },
    async disconnect() { this.disconnectCalls++; },
    async request() { return undefined; }
  };
  harness.client = client;
  class VpnSessionStore {
    constructor(_context) {}
    read() { return Promise.resolve(options.sessionRead || { desired: true, profileId: 'a' }); }
    write(intent) {
      const call = writes.length + 1;
      writes.push({ desired: intent.desired, profileId: intent.profileId });
      if (call === 1 && options.firstWriteFailure) return Promise.reject(options.firstWriteError);
      if (call >= 2 && options.rollbackFailure) return Promise.reject(options.rollbackError);
      return Promise.resolve();
    }
  }
  class ProfileRepository { constructor(_context) {} async listForPresentation() { return { store: { current: 'a', profiles: [{ uid: 'a' }] }, rescueUids: [] }; } }
  const vpnExtension = {
    startVpnExtensionAbility() { harness.extensionStarts++; return options.startFailure ? Promise.reject(options.startFailure.value) : Promise.resolve(); },
    stopVpnExtensionAbility() { harness.extensionStops++; return options.stopFailure ? Promise.reject(options.stopFailure.value) : Promise.resolve(); }
  };
  const realSetTimeout = setTimeout; const realClearTimeout = clearTimeout;
  // core connect retries wait 150 ms; retain real timers for stopStep deadlines while shortening only retry sleeps.
  const fastSetTimeout = (callback, ms) => ms === 150 ? (queueMicrotask(callback), 0) : realSetTimeout(callback, ms);
  const bindings = {
    vpnExtension, ClashClient: { getInstance: () => client }, ClashClientState: { Connected: 'connected' },
    RpcMethod: { SetOptionState: 'SetOptionState', Load: 'Load', StartClash: 'StartClash', StopClash: 'StopClash' },
    hilog: { info() {}, warn(...args) { warningsLog.push(args); } },
    I18n: { t: (key, ...args) => args.length > 0 ? key + '(' + args.join('|') + ')' : key },
    ProfileRepository, VpnSessionStore, backgroundKeeper: { async start() {}, async stop() { harness.keeperStops++; } },
    runVpnStepBeforeDeadline: async task => await task(), isOwnVpnActive: options.isOwnVpnActive || (async () => false),
    resetWarmUp: () => { harness.warmResets++; }, VpnConnectGate: TestGate, waitForNetworkEvidence: async () => true,
    isProfileRestoreInProgress: () => false,
    hasActiveDelayProbes: options.hasActiveDelayProbes || (() => false),
    acquireConnectionLease: async () => options.acquireToken === undefined ? 1 : options.acquireToken,
    tryAcquireProfileLease: () => options.tryToken === undefined ? 1 : options.tryToken,
    releaseProfileLease: token => { releasedLeases.push(token); },
    loadRuntimeSettings: async () => ({ mixedPort: 7890, dns: '', mode: '', domesticDirect: true }),
    setTimeout: fastSetTimeout, clearTimeout: realClearTimeout
  };
  const { VpnControlService } = load('service/VpnControlService.ets', 'VpnControlService', bindings);
  harness.VpnControlService = VpnControlService;
  harness.warnMessages = () => warningsLog.map(args => args[args.length - 1]);
  harness.warnFormats = () => warningsLog.map(args => args[2]);
  return harness;
}

test('empty extension rejection values do not interrupt manual-connect cleanup and intent rollback', async () => {
  const h = vpnHarness({ startFailure: { value: undefined }, stopFailure: { value: null }, connectRejections: [undefined, new Error('real socket error')] });
  await assert.rejects(h.VpnControlService.start(context, false), error => error instanceof Error && error.message === 'real socket error');
  assert.equal(h.client.connectAttempts, 8);
  assert.deepEqual(h.writes, [{ desired: true, profileId: 'a' }, { desired: false, profileId: '' }]);
  assert.equal(h.warmResets, 1); assert.equal(h.keeperStops, 1); assert.equal(h.extensionStops, 1);
  assert.deepEqual(h.releasedLeases, [1]); assert.equal(h.VpnControlService.isConnecting(), false); assert.equal(h.gate.isReleasing(), false);
  assert.ok(h.warnMessages().includes('unknown'), 'empty start/stop rejection values must use the explicit unknown fallback');
  assert.ok(h.warnFormats().includes('启动失败后的清理未完成: %{public}s'));
  assert.ok(h.warnFormats().includes('拉起 VPN 扩展返回异常（可能是保留窗口内重复拉起）: %{public}s'));
});

test('real non-empty system and core error messages are retained while cleanup still rolls back intent', async () => {
  const h = vpnHarness({ startFailure: { value: new Error('extension start denied') }, stopFailure: { value: new Error('system stop denied') },
    connectRejections: [new Error('first real socket error'), undefined, { message: '' }] });
  await assert.rejects(h.VpnControlService.start(context, false), error => error instanceof Error && error.message === 'first real socket error');
  assert.deepEqual(h.writes, [{ desired: true, profileId: 'a' }, { desired: false, profileId: '' }]);
  assert.ok(h.warnMessages().includes('extension start denied')); assert.ok(h.warnMessages().includes('system stop denied'));
  assert.ok(!h.warnMessages().includes('unknown'), 'later empty core rejections must not replace the earlier real error with a generic fallback');
  assert.deepEqual(h.releasedLeases, [1]); assert.equal(h.VpnControlService.isConnecting(), false);
});

test('empty or throwing message getters during core connect keep localized fallback and never skip rollback', async () => {
  const unreadable = { get message() { throw new Error('message getter unavailable'); } };
  for (const automatic of [false, true]) {
    const h = vpnHarness({ connectRejections: [undefined, null, { message: '' }, unreadable] });
    await assert.rejects(h.VpnControlService.start(context, automatic), error => error instanceof Error && error.message === 'vpn_service_not_ready');
    assert.equal(h.client.connectAttempts, 8); assert.equal(h.warmResets, 1); assert.deepEqual(h.releasedLeases, [1]);
    assert.deepEqual(h.writes, automatic ? [{ desired: true, profileId: 'a' }] : [{ desired: true, profileId: 'a' }, { desired: false, profileId: '' }]);
    assert.equal(h.VpnControlService.isConnecting(), false);
  }
});

test('empty rollback write rejection is logged as unknown and original connect error still propagates', async () => {
  const h = vpnHarness({ connectRejections: [new Error('original socket failure')], rollbackFailure: true, rollbackError: undefined });
  await assert.rejects(h.VpnControlService.start(context, false), error => error instanceof Error && error.message === 'original socket failure');
  assert.deepEqual(h.writes, [{ desired: true, profileId: 'a' }, { desired: false, profileId: '' }]);
  assert.ok(h.warnFormats().includes('回滚连接意图失败: %{public}s')); assert.ok(h.warnMessages().includes('unknown'));
  assert.equal(h.warmResets, 1); assert.equal(h.VpnControlService.isConnecting(), false); assert.equal(h.gate.isReleasing(), false);
});

test('empty rejection in releaseWarmCore is contained and still releases the gate and lease', async () => {
  let activeChecks = 0;
  const h = vpnHarness({ isOwnVpnActive: () => { activeChecks++; return Promise.reject(undefined); } });
  assert.equal(await h.VpnControlService.releaseWarmCore(context, 'test release'), false);
  assert.equal(activeChecks, 1); assert.deepEqual(h.releasedLeases, [1]); assert.equal(h.gate.isReleasing(), false);
  assert.ok(h.warnFormats().includes('释放预热内核失败: %{public}s')); assert.ok(h.warnMessages().includes('unknown'));
});

test('stopStep warnings treat empty or throwing error reads as unknown but preserve real messages', async () => {
  const h = vpnHarness(); const warnings = [];
  const unreadable = { get message() { throw new Error('message getter unavailable'); } };
  for (const rejection of [undefined, null, unreadable, { message: '' }]) {
    warnings.length = 0;
    assert.equal(await h.VpnControlService.stopStep(Promise.reject(rejection), 1000, 'intent', warnings), false);
    assert.deepEqual(warnings, ['vpn_step_failed(intent|unknown)']);
  }
  warnings.length = 0;
  assert.equal(await h.VpnControlService.stopStep(Promise.reject(new Error('disk full')), 1000, 'intent', warnings), false);
  assert.deepEqual(warnings, ['vpn_step_failed(intent|disk full)']);
});

const helperMarker = 'function safeErrorMessage(error: Object | null | undefined, fallback: string): string {';
function extractHelper(source) {
  const start = source.indexOf(helperMarker); assert.ok(start >= 0, 'safeErrorMessage must be present');
  const end = source.indexOf('\n}', start); assert.ok(end > start);
  return source.slice(start, end + 2);
}
test('HomePage and VpnControlService contain no remaining direct catch message reads outside the shared null-safe pattern', () => {
  const home = read('pages/HomePage.ets');
  const vpn = read('service/VpnControlService.ets');
  assert.equal(extractHelper(home), extractHelper(vpn));
  for (const [name, source] of [['HomePage', home], ['VpnControlService', vpn]]) {
    assert.equal((source.match(/\.message\b/g) || []).length, 1, name + ' must read message only inside safeErrorMessage');
    assert.doesNotMatch(source, /\?\.message/, name + ' must not use optional chaining with a bare message fallback');
  }
  const helper = extractHelper(home);
  assert.ok(helper.includes('typeof message === \'string\' && message.length > 0 ? message : fallback'));
  assert.ok(helper.includes('catch (_) {') && helper.includes('return fallback;'));
  for (const call of ["safeErrorMessage(error, 'unknown')", "safeErrorMessage(e, '')", "safeErrorMessage(e, I18n.t('common_try_again'))"]) {
    assert.ok(home.includes(call), 'HomePage should use ' + call);
  }
  assert.ok(home.includes("const reason = safeErrorMessage(e, '');"));
  assert.ok(home.includes("reason || I18n.t('common_try_again')"));
  assert.ok(home.includes('if ((await isOwnVpnActive()) === false) this.vm.confirmStopped();'));
  for (const call of ["safeErrorMessage(startError, 'unknown')", "safeErrorMessage(stopError, 'unknown')",
    "safeErrorMessage(sessionError, 'unknown')", "safeErrorMessage(error, 'unknown')", "safeErrorMessage(error, lastMessage)"]) {
    assert.ok(vpn.includes(call), 'VpnControlService should use ' + call);
  }
  assert.ok(vpn.includes("lastMessage = safeErrorMessage(error, lastMessage);"));
  assert.ok(vpn.includes("await new VpnSessionStore(context).write({ desired: false, profileId: '' });"));
});
