import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { stripTypeScriptTypes } from 'node:module';
import test from 'node:test';

const root = new URL('../entry/src/main/ets/', import.meta.url);
const file = (source) => readFileSync(new URL(source, root), 'utf8');
const asScript = (source) => stripTypeScriptTypes(source.replace(/^export /gm, ''));
const VpnConnectGate = new Function(asScript(file('service/VpnPresence.ets')) + '\nreturn VpnConnectGate;')();
const waitForNetworkEvidence = new Function(asScript(file('service/VpnPresence.ets')) + '\nreturn waitForNetworkEvidence;')();
const Queue = new Function(asScript(file('service/VpnMutationQueue.ets')) + '\nreturn VpnMutationQueue;')();
const service = file('service/VpnControlService.ets');
const safeErrorMessageFrom = service.indexOf('function safeErrorMessage(');
const safeErrorMessage = new Function(asScript(service.slice(
  safeErrorMessageFrom, service.indexOf('\n}\n', safeErrorMessageFrom) + 2)) + '\nreturn safeErrorMessage;')();
const stop = service.slice(service.indexOf('  static async stop('), service.indexOf('  private static vpnWant('));
const stopStepSource = service.slice(service.indexOf('  private static async stopStep('),
  service.indexOf('  private static async settleNetwork('));
const constants = 'const STOP_STEP_TIMEOUT_MS = 5000;\nconst FORCE_STOP_TIMEOUT_MS = 5000;\nconst hilog = {info:()=>{}};\nconst TAG = \'VpnControlService\';\n';
const I18n = { t: (name) => name };
const bindStop = new Function('connectGate', 'VpnSessionStore', 'ClashClient', 'ClashClientState', 'RpcMethod',
  'backgroundKeeper', 'VpnControlService', 'I18n', 'vpnExtension', 'resetWarmUp', 'cancelCoreRelease',
  asScript(constants + 'class Lifecycle {' + stop + '}') + '\nreturn Lifecycle.stop;');
const stopStep = new Function('I18n', 'safeErrorMessage', asScript('class Lifecycle {' + stopStepSource + '}') + '\nreturn Lifecycle.stopStep;')(I18n, safeErrorMessage);

const pending = () => {
  let resolve;
  const promise = new Promise(fn => { resolve = fn; });
  return { promise, resolve };
};

test('explicit stop cannot write a disconnected intent or stop the tunnel during a start', async () => {
  const gate = new VpnConnectGate();
  assert.equal(gate.beginConnect(), true);
  let writes = 0;
  const disconnect = bindStop(gate, class { async write() { writes++; } }, undefined, undefined, undefined, undefined, undefined, I18n);
  await assert.rejects(disconnect({}), /vpn_busy/);
  assert.equal(writes, 0);
  assert.equal(gate.isConnecting(), true);
});

test('confirmed stop holds the shared gate through teardown and keeps the healthy RPC channel warm', async () => {
  const gate = new VpnConnectGate();
  const ready = pending();
  const events = [];
  const disconnect = bindStop(gate,
    class { async write() { events.push('write-intent'); } },
    { getInstance: () => ({ getState: () => 'connected', request: () => ready.promise,
      disconnect: async () => { events.push('disconnect'); } }) },
    { Connected: 'connected' }, { StopClash: 14 },
    { stop: async () => { events.push('keeper'); } },
    { stopStep, settleNetwork: async () => { events.push('settle'); return true; },
      scheduleCoreRelease: () => { events.push('timer'); } }, I18n);
  const stopped = disconnect({});
  assert.equal(gate.beginConnect(), false);
  await assert.rejects(disconnect({}), /vpn_busy/);
  ready.resolve();
  await stopped;
  assert.deepEqual(events, ['write-intent', 'keeper', 'settle', 'timer']);
  assert.equal(gate.beginConnect(), true);
});

test('a config write finishes before node/mode/stop writes, even if the first request fails', async () => {
  const ready = pending();
  const ops = [];
  const queue = new Queue();
  const first = queue.run(async () => {
    ops.push('load:start');
    await ready.promise;
    ops.push('load:failed');
    throw Error('synthetic parse failure');
  });
  const next = queue.run(async () => {
    ops.push('switch-node');
    return 'selected';
  });
  const after = queue.run(async () => {
    ops.push('stop');
    return 'stopped';
  });
  await Promise.resolve();
  assert.deepEqual(ops, ['load:start']);
  ready.resolve();
  await assert.rejects(first, /synthetic parse failure/);
  assert.equal(await next, 'selected');
  assert.equal(await after, 'stopped');
  assert.deepEqual(ops, ['load:start', 'load:failed', 'switch-node', 'stop']);
});

test('reads and latency checks are not serialized behind config mutations', () => {
  const source = file('entryability/ClashVpnAbility.ets');
  assert.match(source, /this\.isTrafficMutation\(request\.method\)[\s\S]+this\.mutationQueue\.run[\s\S]+else \{\s*result\.result = await this\.dispatch/);
  const selector = source.slice(source.indexOf('  private isTrafficMutation'), source.indexOf('  private async dispatch'));
  for (const method of ['Load', 'StartClash', 'StopClash', 'SetOptionState', 'SetSystemDns', 'ChangeProxy'])
    assert.match(selector, new RegExp(`case RpcMethod\\.${method}:`));
  assert.doesNotMatch(selector, /QueryTunnelState|QueryTrafficNow|HealthCheck/);
});

test('a hanging network query cannot leave VPN startup or teardown awaiting forever', {timeout: 1000}, async () => {
  const hung = new Promise(() => {});
  const startedAt = performance.now();
  assert.equal(await waitForNetworkEvidence(() => hung, 25, 100), false);
  assert.ok(performance.now() - startedAt < 350);
  assert.equal(await waitForNetworkEvidence(async () => true, 100, 20), true);
});

function pollMethod(path, from, to, gate, network) {
  const source = file(path);
  const body = source.slice(source.indexOf(from), source.indexOf(to, source.indexOf(from)));
  return new Function('VpnControlService', 'isOwnVpnActive', 'ClashClientState', 'RpcMethod',
    asScript('class Sampler {' + body + '}') + '\nreturn Sampler.prototype.performRefresh;')(
      gate, network, { Connected: 'connected' }, { QueryTunnelState: 1 });
}

test('offline traffic polling cannot reopen the socket between stop and the next start', async () => {
  const gate = new VpnConnectGate();
  const actions = [];
  let active = false;
  const poll = pollMethod('service/TrafficSessionService.ets', '  private async performRefresh(',
    '  private buildState(', gate, async () => active);
  const sampler = {
    context: {}, lastState: { connected: false }, lastMonthlyDiskReadAt: Date.now(),
    monthlyDiskReadIntervalMs: 5000, monthlyStateChanged: () => false,
    disconnectedState: () => 'offline', emit: value => actions.push(value),
    client: { getState: () => 'disconnected', connect: async () => actions.push('connect'),
      request: async () => '{"running":false}' }
  };
  await poll.call(sampler);
  active = true;
  gate.beginConnect();
  await poll.call(sampler);
  gate.finishConnect();
  gate.beginRelease();
  await poll.call(sampler);
  gate.finishRelease();
  assert.deepEqual(actions, ['offline']);
  await poll.call(sampler);
  assert.deepEqual(actions, ['offline', 'connect', 'offline']);
});

test('a late active VPN snapshot cannot flash connected across a failed start or stop', async () => {
  for (const phase of ['Connect', 'Release']) {
    const gate = new VpnConnectGate();
    const entered = pending();
    const reply = pending();
    const events = [];
    const poll = pollMethod('viewmodel/HomeViewModel.ets', '  private async performRefresh(',
      '  /** 查询节点/版本', gate, async () => true);
    const vm = {
      observationEpoch: 0, currentProfileName: async () => 'fixture',
      client: { getState: () => 'connected', request: () => { entered.resolve(); return reply.promise; } },
      presence: { update: () => { events.push('update'); return true; }, isChecking: () => false },
      refreshProxyInfo: async () => {}, emitConnected: () => events.push('connected')
    };
    const old = poll.call(vm, false);
    await entered.promise;
    gate['begin' + phase]();
    await poll.call(vm, false);
    gate['finish' + phase]();
    reply.resolve('{"running":true}');
    await old;
    assert.deepEqual(events, []);
    await poll.call(vm, false);
    assert.deepEqual(events, ['update', 'connected']);
  }
});

test('no warm reuse without both a StopClash acknowledgement and confirmed network teardown', async () => {
  for (const problem of ['lost socket', 'failed stop', 'network still active']) {
    const gate = new VpnConnectGate();
    const events = [];
    const client = {
      getState: () => problem === 'lost socket' ? 'disconnected' : 'connected',
      request: async () => { if (problem === 'failed stop') throw Error('timeout'); },
      disconnect: async () => events.push('disconnect')
    };
    const disconnect = bindStop(gate, class { async write() {} }, { getInstance: () => client },
      { Connected: 'connected' }, { StopClash: 14 }, { stop: async () => {} },
      { stopStep, vpnWant: () => ({}), settleNetwork: async () => problem !== 'network still active' || events.includes('destroy'),
        scheduleCoreRelease: () => events.push('keep') }, I18n,
      { stopVpnExtensionAbility: async () => events.push('destroy') },
      () => events.push('reset'), () => events.push('cancel'));
    const result = await disconnect({});
    assert.deepEqual(events, ['disconnect', 'destroy', 'reset', 'cancel'], problem);
    assert.equal(result.forced, true);
    assert.equal(result.confirmed, true);
    assert.equal(gate.isReleasing(), false);
  }
});
