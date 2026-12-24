import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { stripTypeScriptTypes } from 'node:module';
import test from 'node:test';

const workspace = new URL('../', import.meta.url);
const read = path => readFileSync(new URL(path, workspace), 'utf8');
const readMany = (...paths) => paths.map(read);
const go = name => read('proxy_core/src/flclash/' + name);
const hostSource = read('entry/src/main/ets/entryability/ClashVpnAbility.ets');
const vmSource = read('entry/src/main/ets/viewmodel/ProxyViewModel.ets');
const dtsSource = read('proxy_core/src/main/cpp/types/libflclash/Index.d.ts');
const rpcSource = read('proxy_core/src/main/ets/core/RpcProtocol.ets');
const desktopPageSource = read('entry/src/main/ets/desktop/ProxyPage.ets');
const socketServiceSource = read('proxy_core/src/main/ets/core/SocketProxyService.ets');

const normalizeSpace = value => value.trim().replace(/\s+/g, ' ');

/** Take one literal brace-balanced block, without attempting to parse ArkTS/Go. */
function blockAt(source, open) {
  let depth = 0;
  let quote = '';
  for (let i = open; i < source.length; i++) {
    const ch = source[i];
    const next = source[i + 1];
    if (quote) {
      if (quote !== '`' && ch === '\\') { i++; continue; }
      if (ch === quote) quote = '';
      continue;
    }
    if (ch === '/' && next === '/') { i = source.indexOf('\n', i + 2); if (i < 0) break; continue; }
    if (ch === '/' && next === '*') { i = source.indexOf('*/', i + 2) + 1; continue; }
    if (ch === '\'' || ch === '"' || ch === '`') { quote = ch; continue; }
    if (ch === '{') depth++;
    if (ch === '}') { depth--; if (depth === 0) return source.slice(open, i + 1); }
  }
  throw new Error('Unclosed block in source fixture');
}

function methodSource(source, marker) {
  const start = source.indexOf(marker);
  assert.notEqual(start, -1, 'missing method marker: ' + marker);
  const open = source.indexOf('{', start + marker.length);
  assert.notEqual(open, -1, 'missing method body: ' + marker);
  return source.slice(start, open) + blockAt(source, open);
}

function goFunction(source, name) {
  const [receiver, method] = name.includes('.') ? name.split('.') : ['', name];
  const signature = receiver ? 'func (r *' + receiver + ') ' + method + '(' : 'func ' + name + '(';
  const start = source.indexOf(signature);
  assert.notEqual(start, -1, 'missing Go function: ' + name);
  const open = source.indexOf('{', start);
  return source.slice(start, open) + blockAt(source, open);
}

// Execute the shipped parser and polling methods, not a copied model. The only substitutes
// are native exports, timers and transport at their existing method boundaries.
const releaseSource = methodSource(hostSource, 'override releaseClient(clientId: number): void');
const observeSource = methodSource(hostSource, 'private observeLogs(client: socket.LocalSocketConnection): void');
const pollSource = methodSource(hostSource, 'private async pollNativeLogs(epoch: number): Promise<void>');
const stopSource = methodSource(hostSource, 'private stopObservingLogs(): void');
const pollingClassJs = stripTypeScriptTypes([
  'class LogPollHarness extends Base {',
  '  logPollTimer: number = -1;',
  '  logPollClient: socket.LocalSocketConnection | null = null;',
  '  logPollBusy: boolean = false;',
  '  logPollEpoch: number = 0;',
  releaseSource, observeSource, pollSource, stopSource,
  '}'
].join('\n'));

function createHarness(deps = {}) {
  const state = { started: 0, stopped: 0, sent: [], drains: [], timers: [], baseReleases: [], nextTimer: 1 };
  class Base {
    releaseClient(clientId) { state.baseReleases.push(clientId); }
    async sendClient(target, frame) {
      state.sent.push({ target, frame });
      if (deps.send) return deps.send(target, frame, state);
    }
  }
  const timerApi = {
    setInterval(fn, ms) {
      const timer = { id: state.nextTimer++, fn, ms, cleared: false };
      state.timers.push(timer);
      return timer.id;
    },
    clearInterval(id) {
      const timer = state.timers.find(candidate => candidate.id === id);
      assert.ok(timer, 'clearInterval must name a timer created by observeLogs');
      timer.cleared = true;
    }
  };
  const Factory = new Function('Base', 'TAG', 'console', 'setInterval', 'clearInterval', 'startLog', 'stopLog', 'drainLogs', 'RpcMethod',
    '"use strict";\n' + pollingClassJs + '\nreturn LogPollHarness;')(Base, 'ClashVpn', deps.console || console, timerApi.setInterval, timerApi.clearInterval,
    () => { state.started++; }, () => { state.stopped++; },
    (...args) => { state.drains.push(args); return deps.drain ? deps.drain(args, state) : '[]'; },
    { SetLogObserver: 22 });
  return { harness: new Factory(), state };
}

const flush = async () => { for (let i = 0; i < 3; i++) await new Promise(resolve => setImmediate(resolve)); };
function deferred() {
  let resolve; let reject;
  const promise = new Promise((ok, fail) => { resolve = ok; reject = fail; });
  return { promise, resolve, reject };
}

test('NAPI log exports are synchronous and contain no cross-thread callback bridge', () => {
  const main = go('main_cgo.go');
  const start = goFunction(main, 'startLog');
  const stop = goFunction(main, 'stopLog');
  const drain = goFunction(main, 'drainLogs');
  assert.equal(normalizeSpace(start), 'func startLog(env js.Env, this js.Value, args []js.Value) any { handleStartLog() return nil }');
  assert.equal(normalizeSpace(stop), 'func stopLog(env js.Env, this js.Value, args []js.Value) any { handleStopLog() return nil }');
  assert.match(drain, /maxItems := defaultLogDrainItems\s+maxBytes := defaultLogDrainBytes/);
  assert.equal((drain.match(/napi\.GetValueInt32\(/g) || []).length, 2);
  assert.match(drain, /if len\(args\) > 0 \{[\s\S]*?v > 0 \{\s*maxItems = int\(v\)/);
  assert.match(drain, /if len\(args\) > 1 \{[\s\S]*?v > 0 \{\s*maxBytes = int\(v\)/);
  assert.match(drain, /return handleDrainLogs\(maxItems, maxBytes\)\s*\}\s*$/);
  assert.doesNotMatch(drain, /\.(?:Call|CallThreadsafeFunction|CreateThreadsafeFunction)\s*\(/);
  for (const name of ['startLog', 'stopLog', 'drainLogs', 'updateProvider']) {
    assert.match(main, new RegExp('entry\\.Export\\("' + name + '", js\\.AsCallback\\(' + name + '\\)\\)'));
  }
  const nativeBridge = readMany('proxy_core/src/flclash/main_cgo.go', 'proxy_core/src/flclash/hub.go', 'proxy_core/src/flclash/log_ring.go').join('\n');
  assert.doesNotMatch(nativeBridge, /\.CreateThreadsafeFunction\s*\(|\.CallThreadsafeFunction\s*\(|\bjs\.TsFunc\b/);
  assert.match(dtsSource, /export const startLog:\s*\(\)\s*=>\s*void;/);
  assert.match(dtsSource, /export const stopLog:\s*\(\)\s*=>\s*void;/);
  assert.match(dtsSource, /export const drainLogs:\s*\(maxItems\?: number, maxBytes\?: number\)\s*=>\s*string;/);
  assert.match(dtsSource, /export const updateProvider:\s*\(name: string\)\s*=>\s*Promise<void>;/);
  assert.match(hostSource, /const startLog:\s*\(\)\s*=>\s*void\s*=\s*Native\.startLog;/);
  assert.match(hostSource, /const stopLog:\s*\(\)\s*=>\s*void\s*=\s*Native\.stopLog;/);
  assert.match(hostSource, /const drainLogs:\s*\(maxItems\?: number, maxBytes\?: number\)\s*=>\s*string\s*=\s*Native\.drainLogs;/);
  assert.match(hostSource, /const updateProvider:\s*\(name: string\)\s*=>\s*Promise<void>\s*=\s*Native\.updateProvider;/);
});

test('native ring contract is bounded, FIFO, truncation-safe and releases drained slots', () => {
  const ring = go('log_ring.go');
  for (const pattern of [/logRingCapacity = 512/, /logRingMaxBytes = 1 << 20/, /maxLogPayloadBytes = 8 << 10/, /defaultLogDrainItems = 128/, /defaultLogDrainBytes = 256 << 10/, /logTruncationMarker\s*=\s*"…\[truncated\]"/]) assert.match(ring, pattern);
  assert.match(ring, /type logRing struct \{\s*mu\s+sync\.Mutex\s+entries\s+\[\]string\s+head\s+int\s+size\s+int\s+bytes\s+int\s+dropped\s+uint64\s*\}/);
  const goBody = name => normalizeSpace(goFunction(ring, name).replace(/\/\/[^\n]*/g, ''));
  const push = goBody('logRing.push');
  assert.match(push, /if len\(data\) == 0 \|\| len\(data\) > logRingMaxBytes \{ return false \}/);
  assert.match(push, /r\.mu\.Lock\(\)\s*defer r\.mu\.Unlock\(\)/);
  assert.match(push, /for r\.size > 0 && r\.bytes\+len\(data\) > logRingMaxBytes \{\s*r\.dropOldestLocked\(\)/);
  assert.match(push, /if r\.size == len\(r\.entries\) \{\s*r\.dropOldestLocked\(\)/);
  assert.match(push, /tail := \(r\.head \+ r\.size\) % len\(r\.entries\)\s*r\.entries\[tail\] = data\s*r\.size\+\+\s*r\.bytes \+= len\(data\)/);
  const evict = goBody('logRing.dropOldestLocked');
  assert.match(evict, /old := r\.entries\[r\.head\]\s*r\.entries\[r\.head\] = ""\s*r\.head = \(r\.head \+ 1\) % len\(r\.entries\)\s*r\.size--\s*r\.bytes -= len\(old\)\s*r\.dropped\+\+/);
  const drain = goBody('logRing.drain');
  assert.match(drain, /if maxItems <= 0 \{ maxItems = defaultLogDrainItems \}\s*if maxItems > logRingCapacity \{ maxItems = logRingCapacity \}\s*if maxBytes <= 0 \{ maxBytes = defaultLogDrainBytes \}/);
  assert.match(drain, /if r\.size == 0 \{ return nil \}/);
  assert.match(drain, /for r\.size > 0 && len\(items\) < maxItems \{[\s\S]*?next := r\.entries\[r\.head\]\s+if len\(items\) > 0 && total\+len\(next\) > maxBytes \{\s*break\s*\}/);
  assert.match(drain, /r\.entries\[r\.head\] = ""\s*r\.head = \(r\.head \+ 1\) % len\(r\.entries\)\s*r\.size--\s*r\.bytes -= len\(next\)/);
  const clear = goBody('logRing.clear');
  assert.match(clear, /r\.mu\.Lock\(\)\s*defer r\.mu\.Unlock\(\)/);
  assert.match(clear, /r\.entries = make\(\[\]string, logRingCapacity\)\s*r\.head, r\.size, r\.bytes, r\.dropped = 0, 0, 0, 0/);
  const encode = normalizeSpace(goFunction(ring, 'encodeLogBatch'));
  assert.match(encode, /if len\(items\) == 0 \{ return "\[\]" \}/);
  assert.match(encode, /return "\[" \+ strings\.Join\(items, ","\) \+ "\]"/);
  const truncate = normalizeSpace(goFunction(ring, 'truncateLogPayload'));
  assert.match(truncate, /cutoff := maxLogPayloadBytes - len\(logTruncationMarker\)\s*for cutoff > 0 && !utf8\.RuneStart\(payload\[cutoff\]\) \{\s*cutoff--\s*\}/);
  const message = normalizeSpace(goFunction(ring, 'encodeLogMessage'));
  assert.match(message, /json\.Marshal\(Message\{Type: strings\.ToLower\(level\), Payload: truncateLogPayload\(payload\)\}\)/);
});

test('polling drains bounded native batches and forwards each log as one legacy message frame', async () => {
  const logs = [{ type: 'info', payload: 'first line\n"quoted" 中文' }, { type: 'warning', payload: 'second' }];
  const rt = createHarness({ drain: (args, state) => state.drains.length === 1 ? JSON.stringify(logs) : '[]' });
  const client = { clientId: 7 };
  rt.harness.observeLogs(client);
  assert.equal(rt.state.started, 1);
  assert.equal(rt.state.stopped, 1);
  assert.equal(rt.state.timers.length, 1);
  assert.equal(rt.state.timers[0].ms, 200);
  assert.deepEqual(rt.state.drains, [[64, 131072]], 'initial poll runs immediately with the 64-message/128-KiB budget');
  await flush();
  assert.equal(rt.state.sent.length, logs.length);
  assert.deepEqual(rt.state.sent.map(item => item.target), [client, client]);
  assert.deepEqual(rt.state.sent.map(item => item.frame), logs.map(log => ({ key: 0, method: 22, result: JSON.stringify(log) })));
  for (let index = 0; index < rt.state.sent.length; index++) {
    const item = rt.state.sent[index];
    assert.equal(typeof item.frame.result, 'string', 'legacy payload remains one encoded JSON string');
    const parsed = JSON.parse(item.frame.result);
    assert.deepEqual(parsed, logs[index], 'result parses back to one log object, not a wrapped array or double-encoded string');
    assert.equal(Array.isArray(parsed), false);
  }
  assert.equal(rt.state.sent[0].frame.result, JSON.stringify(logs[0]));
  assert.equal(rt.harness.logPollBusy, false);
  rt.state.timers[0].fn();
  await flush();
  assert.equal(rt.state.drains.length, 2);
  assert.equal(rt.state.sent.length, 2, 'an empty drain emits no frames');
  assert.equal(rt.harness.logPollBusy, false);
});

test('only one native drain is in flight; timer ticks cannot interleave frames or start another drain', async () => {
  const gates = [deferred(), deferred(), deferred()];
  const batches = [
    [{ type: 'info', payload: 'one' }, { type: 'warning', payload: 'two' }],
    [{ type: 'debug', payload: 'three' }]
  ];
  const rt = createHarness({
    drain: (args, state) => JSON.stringify(batches[state.drains.length - 1]),
    send: (target, frame, state) => gates[state.sent.length - 1].promise
  });
  const client = { clientId: 5 };
  rt.harness.observeLogs(client);
  assert.equal(rt.state.drains.length, 1);
  assert.equal(rt.state.sent.length, 1);
  assert.equal(rt.harness.logPollBusy, true);
  rt.state.timers[0].fn(); rt.state.timers[0].fn();
  await flush();
  assert.equal(rt.state.drains.length, 1, 'busy poll rejects timer re-entry');
  assert.equal(rt.state.sent.length, 1, 'second log waits for the first frame send');
  gates[0].resolve(); await flush();
  assert.equal(rt.state.drains.length, 1, 'remaining batch items do not call drain again');
  assert.equal(rt.state.sent.length, 2);
  assert.equal(rt.harness.logPollBusy, true);
  rt.state.timers[0].fn(); await flush();
  assert.equal(rt.state.drains.length, 1);
  gates[1].resolve(); await flush();
  assert.equal(rt.harness.logPollBusy, false);
  rt.state.timers[0].fn(); await flush();
  assert.equal(rt.state.drains.length, 2);
  assert.equal(rt.state.sent.length, 3);
  gates[2].resolve(); await flush();
  assert.equal(rt.harness.logPollBusy, false);
  assert.deepEqual(rt.state.sent.map(item => JSON.parse(item.frame.result)), [...batches[0], ...batches[1]]);
  assert.ok(rt.state.sent.every(item => item.target === client && item.frame.key === 0 && item.frame.method === 22));
  assert.deepEqual(rt.state.drains, [[64, 131072], [64, 131072]]);
});

test('switching clients invalidates the old epoch and releaseClient stops only its active subscription', async () => {
  const oldGate = deferred();
  const rt = createHarness({
    drain: (args, state) => {
      if (state.drains.length === 1) return JSON.stringify([{ type: 'info', payload: 'old-1' }, { type: 'info', payload: 'old-2' }]);
      if (state.drains.length === 2) return JSON.stringify([{ type: 'error', payload: 'new-1' }]);
      return '[]';
    },
    send: (target, frame, state) => state.sent.filter(item => item.target.clientId === 1).length === 1 && target.clientId === 1 ? oldGate.promise : undefined
  });
  const oldClient = { clientId: 1 }; const newClient = { clientId: 2 };
  rt.harness.observeLogs(oldClient);
  assert.equal(rt.state.sent.length, 1);
  assert.equal(rt.state.drains.length, 1);
  assert.equal(rt.harness.logPollBusy, true);
  rt.harness.observeLogs(newClient);
  assert.equal(rt.state.started, 2);
  assert.equal(rt.state.stopped, 2);
  assert.equal(rt.state.timers[0].cleared, true);
  assert.equal(rt.state.timers[1].cleared, false);
  await flush();
  assert.equal(rt.state.drains.length, 2);
  assert.equal(rt.harness.logPollClient, newClient);
  assert.equal(rt.harness.logPollBusy, false);
  assert.deepEqual(rt.state.sent.map(item => item.target.clientId), [1, 2]);
  oldGate.resolve(); await flush();
  assert.deepEqual(rt.state.sent.map(item => JSON.parse(item.frame.result).payload), ['old-1', 'new-1'], 'stale send completion cannot emit old-2');
  assert.equal(rt.harness.logPollBusy, false, 'old generation finally block cannot unlock new generation');
  rt.state.timers[0].fn(); await flush();
  assert.equal(rt.state.drains.length, 2, 'late or queued old timer is ignored by its captured epoch');
  rt.harness.releaseClient(99);
  assert.equal(rt.state.timers[1].cleared, false);
  assert.equal(rt.harness.logPollClient, newClient);
  assert.equal(rt.state.stopped, 2);
  rt.harness.releaseClient(newClient.clientId);
  assert.equal(rt.state.timers[1].cleared, true);
  assert.equal(rt.harness.logPollTimer, -1);
  assert.equal(rt.harness.logPollClient, null);
  assert.equal(rt.harness.logPollBusy, false);
  assert.equal(rt.state.stopped, 3);
  assert.deepEqual(rt.state.baseReleases, [99, 2], 'override always calls the base release after stopping matching polling');
  rt.state.timers[1].fn(); await flush();
  assert.equal(rt.state.drains.length, 2, 'released client has no further native drain');
  assert.equal(rt.state.sent.length, 2);
});

test('poll failures reset busy and allow a later timer to deliver logs; socket close releases polling hooks', async () => {
  const outcomes = ['not-json', new Error('drain exploded'), JSON.stringify([{ type: 'info', payload: 'failed-send' }]), JSON.stringify([{ type: 'info', payload: 'recovered' }])];
  const errors = []; let sendAttempts = 0;
  const rt = createHarness({
    console: { error: (...args) => errors.push(args) },
    drain: () => { const next = outcomes.shift(); if (next instanceof Error) throw next; return next; },
    send: () => { sendAttempts++; return sendAttempts === 1 ? Promise.reject(new Error('client closed')) : undefined; }
  });
  rt.harness.observeLogs({ clientId: 3 }); await flush();
  assert.equal(rt.harness.logPollBusy, false);
  assert.equal(errors.length, 1); assert.equal(sendAttempts, 0);
  rt.state.timers[0].fn(); await flush();
  assert.equal(rt.harness.logPollBusy, false);
  assert.equal(errors.length, 2); assert.equal(sendAttempts, 0);
  rt.state.timers[0].fn(); await flush();
  assert.equal(rt.harness.logPollBusy, false);
  assert.equal(errors.length, 3); assert.equal(sendAttempts, 1);
  rt.state.timers[0].fn(); await flush();
  assert.equal(rt.harness.logPollBusy, false);
  assert.equal(sendAttempts, 2);
  assert.equal(errors.length, 3, 'successful retry emits no error');
  assert.deepEqual(rt.state.sent.map(item => JSON.parse(item.frame.result).payload), ['failed-send', 'recovered']);
  assert.match(errors[0][1], /not-json|Unexpected token|JSON/);
  assert.match(errors[1][1], /drain exploded/);
  assert.match(errors[2][1], /client closed/);

  const service = socketServiceSource;
  const serviceStart = methodSource(service, 'async startService(): Promise<void>');
  assert.match(serviceStart, /client\.on\('close',[\s\S]*?this\.vpnService\.releaseClient\(client\.clientId\)/, 'the socket close handler must call the overridden release hook');
  const serviceDestroy = methodSource(service, 'async destroy(): Promise<void>');
  assert.match(serviceDestroy, /this\.vpnService\.releaseClient\(client\.clientId\)[\s\S]*?this\.vpnService\.stopVpn\(\)/, 'destroy releases polling before stopping the core');
  const release = releaseSource;
  assert.ok(release.indexOf('this.stopObservingLogs()') < release.indexOf('super.releaseClient(clientId)'), 'subscription is stopped before base transport state is discarded');
});

test('UpdateProvider native contract rejects invalid names and missing providers and propagates provider.Update errors', () => {
  const hub = go('hub.go'); const main = go('main_cgo.go'); const ipc = go('ipc.go'); const contracts = go('pure_contracts.go');
  const update = goFunction(hub, 'handleUpdateProvider');
  assert.match(update, /if !validNativeID\(name\) \{\s*return fmt\.Errorf\("供应商名称无效"\)\s*\}/);
  assert.match(update, /provider, ok := tunnel\.Providers\(\)\[name\]/);
  assert.match(update, /if !ok \|\| provider == nil \{\s*return fmt\.Errorf\("供应商不存在: %s", name\)\s*\}/);
  assert.match(update, /return provider\.Update\(\)\s*\}\s*$/);
  assert.equal((update.match(/provider\.Update\(\)/g) || []).length, 1, 'the real provider result is returned directly, never replaced with nil');
  const valid = goFunction(contracts, 'validNativeID');
  assert.match(valid, /return len\(id\) > 0 && len\(id\) <= MaxNativeIDBytes/);
  assert.match(contracts, /MaxNativeIDBytes = 512/);
  const napi = goFunction(main, 'updateProvider');
  assert.match(napi, /promise := env\.NewPromise\(\)/);
  assert.match(napi, /if len\(args\) < 1 \{\s*promise\.Reject\("缺少供应商名称"\)\s*return promise\s*\}/);
  assert.match(napi, /name, _ := napi\.GetValueStringUtf8\(env\.Env, args\[0\]\.Value\)/);
  assert.match(napi, /if !validNativeID\(name\) \{\s*promise\.Reject\("供应商名称无效"\)\s*return promise\s*\}/);
  const asyncTail = napi.slice(napi.indexOf('go func()'));
  assert.match(asyncTail, /if err := handleUpdateProvider\(name\); err != nil \{\s*promise\.Reject\(err\.Error\(\)\)\s*return\s*\}\s*promise\.Resolve\(nil\)/);
  const rpcCase = ipc.slice(ipc.indexOf('case UpdateProvider:'), ipc.indexOf('case VpnOptions:'));
  assert.match(rpcCase, /if len\(request\.Params\) > 0 \{/);
  assert.match(rpcCase, /name, _ := request\.Params\[0\]\.\(string\)/);
  assert.match(rpcCase, /if err := handleUpdateProvider\(name\); err != nil \{\s*ret\.Error = err\.Error\(\)\s*\} else \{\s*ret\.Result = `\{"status":"ok"\}`\s*\}/);
  assert.match(rpcCase, /\} else \{\s*ret\.Error = "缺少供应商名称"\s*\}/);
  assert.doesNotMatch(rpcCase, /ret\.Error\s*=\s*""|ret\.Result\s*=\s*`\{"status":"ok"\}`[^}]*ret\.Error/);
});

test('RpcMethod numeric ordinals align with Go IPC and host bindings use the real update and log methods', () => {
  const rpcEnum = rpcSource.slice(rpcSource.indexOf('export enum RpcMethod'), rpcSource.indexOf('}', rpcSource.indexOf('export enum RpcMethod')) + 1);
  const tsOrdinals = new Map([...rpcEnum.matchAll(/^\s*(\w+)\s*=\s*(\d+),?/gm)].map(match => [match[1], Number(match[2])]));
  const goConst = go('ipc.go').slice(go('ipc.go').indexOf('const (', go('ipc.go').indexOf('type ClashRpcType')));
  const goEnum = goConst.slice(0, goConst.indexOf('\n)'));
  const goNames = [];
  for (const line of goEnum.split('\n')) {
    const match = /^\s*(\w+)(?:\s+ClashRpcType\s*=\s*iota)?\s*$/.exec(line);
    if (match) goNames.push(match[1]);
  }
  assert.equal(goNames[0], 'QueryTrafficNow');
  assert.ok(goNames.includes('GetMemory'));
  for (let ordinal = 0; ordinal <= goNames.indexOf('GetMemory'); ordinal++) assert.equal(tsOrdinals.get(goNames[ordinal]), ordinal, 'Go/ArkTS ordinal mismatch for ' + goNames[ordinal]);
  assert.equal(tsOrdinals.get('UpdateProvider'), 7);
  assert.equal(tsOrdinals.get('SetLogObserver'), 22);
  assert.equal(tsOrdinals.get('StopLogObserver'), 23);
  assert.match(vmSource, /RpcMethod\.UpdateProvider/);
  assert.match(hostSource, /case RpcMethod\.UpdateProvider:/);
  assert.match(hostSource, /case RpcMethod\.SetLogObserver:[\s\S]*?case RpcMethod\.StopLogObserver:[\s\S]*?case RpcMethod\.VpnOptions:/);
});

test('UpdateProvider result parser requires an explicit ok and preserves kernel error or message text', () => {
  const parserTs = methodSource(vmSource, 'export function parseUpdateProviderResult(raw: string): void').replace(/^export /, '');
  const parseResult = new Function(stripTypeScriptTypes(parserTs) + '; return parseUpdateProviderResult;')();
  assert.equal(parseResult('  {"status":"ok"}\n'), undefined);
  assert.equal(parseResult('{"status":"ok","ignored":true}'), undefined);
  for (const raw of ['', '   ', 'not-json', '{']) assert.throws(() => parseResult(raw), { message: '供应商更新未确认：内核返回了无法解析的结果' });
  for (const raw of ['null', 'true', '42', '"ok"']) assert.throws(() => parseResult(raw), { message: '供应商更新未确认：内核返回了异常结果' });
  assert.throws(() => parseResult('{"status":"OK"}'), { message: '供应商更新未确认：内核未返回 ok 状态' });
  assert.throws(() => parseResult('{"status":"failed","error":"   "}'), { message: '供应商更新未确认：内核未返回 ok 状态' });
  assert.throws(() => parseResult('{"status":"failed","error":"provider HTTP 503"}'), { message: 'provider HTTP 503' });
  assert.throws(() => parseResult('{"status":"failed","error":"first","message":"second"}'), { message: 'first' });
  assert.throws(() => parseResult('{"status":"failed","error":42,"message":"fallback message"}'), { message: 'fallback message' });
  assert.throws(() => parseResult('[]'), { message: '供应商更新未确认：内核未返回 ok 状态' });
});

test('desktop updateProvider awaits the real RPC, mutates only after ok and surfaces errors unchanged', async () => {
  const rawUpdate = methodSource(vmSource, 'async updateProvider(name: string): Promise<boolean>').replace('async updateProvider(', 'async function updateProvider(');
  const parserTs = methodSource(vmSource, 'export function parseUpdateProviderResult(raw: string): void').replace(/^export /, '');
  const parseResult = new Function(stripTypeScriptTypes(parserTs) + '; return parseUpdateProviderResult;')();
  const update = new Function('RpcMethod', 'PROVIDER_UPDATE_TIMEOUT_MS', 'parseUpdateProviderResult',
    stripTypeScriptTypes(rawUpdate) + '; return updateProvider;')({ UpdateProvider: 7 }, 120000, parseResult);
  function context(request, options = {}) {
    const stats = { calls: [], resets: 0, notifies: 0, readbacks: [], syncs: 0, warnings: [] };
    const ctx = {
      refreshEpoch: 41, loading: true, waitingForCore: true, error: 'stale error', delays: { old: 12 }, delayAt: { old: 34 }, testingGroup: 'old',
      delayBook: { reset() { stats.resets++; } }, syncTesting() { stats.syncs++; }, notify() { stats.notifies++; },
      client: { request(...args) { stats.calls.push(args); return request(...args); } },
      async queryGroups(epoch, client) { stats.readbacks.push([epoch, client]); if (options.failReadback) throw new Error('readback failed'); }
    };
    return { ctx, stats };
  }
  const ok = context(async () => ' {"status":"ok"} ');
  assert.equal(await update.call(ok.ctx, '  Everyday  '), true);
  assert.deepEqual(ok.stats.calls, [[7, ['Everyday'], 120000]], 'real RPC id, trimmed provider name and the long download timeout are used');
  assert.equal(ok.ctx.refreshEpoch, 42); assert.equal(ok.stats.resets, 1); assert.equal(ok.stats.notifies, 2, 'one notification after confirmation and one after readback');
  assert.equal(ok.stats.syncs, 1); assert.deepEqual(ok.stats.readbacks, [[42, ok.ctx.client]]);
  assert.equal(ok.ctx.loading, false); assert.equal(ok.ctx.waitingForCore, false); assert.equal(ok.ctx.error, ''); assert.equal(ok.ctx.testingGroup, '');
  assert.deepEqual(ok.ctx.delays, {}); assert.deepEqual(ok.ctx.delayAt, {});

  const readbackFailure = context(async () => '{"status":"ok"}', { failReadback: true });
  const warnings = []; const oldWarn = console.warn; console.warn = (...args) => warnings.push(args);
  try { assert.equal(await update.call(readbackFailure.ctx, 'Everyday'), false); } finally { console.warn = oldWarn; }
  assert.equal(readbackFailure.ctx.refreshEpoch, 42, 'native confirmation is retained even when the follow-up group query fails');
  assert.equal(warnings.length, 1); assert.match(warnings[0][0], /readback failed/);

  const realFailure = context(async () => { throw new Error('供应商不存在: Ghost'); });
  await assert.rejects(update.call(realFailure.ctx, 'Ghost'), { message: '供应商不存在: Ghost' });
  assert.equal(realFailure.ctx.refreshEpoch, 41); assert.equal(realFailure.ctx.loading, true); assert.equal(realFailure.ctx.error, 'stale error');
  assert.equal(realFailure.stats.resets, 0); assert.equal(realFailure.stats.notifies, 0); assert.equal(realFailure.stats.readbacks.length, 0);
  assert.deepEqual(realFailure.ctx.delays, { old: 12 });

  const notConfirmed = context(async () => '{"status":"failed","error":"subscription returned HTTP 503"}');
  await assert.rejects(update.call(notConfirmed.ctx, 'Everyday'), { message: 'subscription returned HTTP 503' });
  assert.equal(notConfirmed.ctx.refreshEpoch, 41); assert.equal(notConfirmed.stats.resets, 0); assert.equal(notConfirmed.stats.calls.length, 1);

  const missing = context(async () => '{"status":"ok"}');
  await assert.rejects(update.call(missing.ctx, ' \t '), { message: '缺少供应商名称' });
  assert.equal(missing.stats.calls.length, 0); assert.equal(missing.ctx.refreshEpoch, 41);
});

test('desktop proxy page exposes update only for updatable sources and received RPC errors stay visible', () => {
  const capability = methodSource(desktopPageSource, 'private canUpdateProvider(provider: ProviderView): boolean');
  assert.match(capability, /this\.providerCanUpdate\(provider\)/);
  const updateHandler = methodSource(desktopPageSource, 'private async updateProviderResource(provider: ProviderView): Promise<void>');
  assert.match(updateHandler, /if \(!this\.canUpdateProvider\(provider\)\) return;/);
  assert.match(updateHandler, /this\.updatingProvider = providerName/);
  assert.match(updateHandler, /const groupsRefreshed: boolean = await this\.vm\.updateProvider\(providerName\)/);
  assert.match(updateHandler, /catch \(e\) \{[\s\S]*?this\.actionError = L\(this\.lang, '更新资源失败：', 'Could not update resource: '\) \+ displayError\(e, this\.lang\)/);
  assert.match(updateHandler, /finally \{[\s\S]*?this\.updatingProvider = ''/);
  assert.ok(updateHandler.indexOf('await this.vm.updateProvider') < updateHandler.indexOf('await this.loadProviders()'), 'providers are reread only after the kernel confirmation');
  assert.match(desktopPageSource, /this\.updatingProvider\.length === 0/);
  assert.match(desktopPageSource, /\.enabled\(this\.canUpdateProvider\(/);
});