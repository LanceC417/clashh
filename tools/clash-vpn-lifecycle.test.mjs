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
const stop = service.slice(service.indexOf('  static async stop('), service.indexOf('  private static vpnWant('));
const bindStop = new Function('connectGate', 'VpnSessionStore', 'ClashClient', 'ClashClientState', 'RpcMethod',
  'backgroundKeeper', 'VpnControlService', asScript('class Lifecycle {' + stop + '}') + '\nreturn Lifecycle.stop;');

const pending = () => {
  let resolve;
  const promise = new Promise(fn => { resolve = fn; });
  return { promise, resolve };
};

test('explicit stop cannot write a disconnected intent or stop the tunnel during a start', async () => {
  const gate = new VpnConnectGate();
  assert.equal(gate.beginConnect(), true);
  let writes = 0;
  const disconnect = bindStop(gate, class { async write() { writes++; } });
  await assert.rejects(disconnect({}), /VPN 正在切换/);
  assert.equal(writes, 0);
  assert.equal(gate.isConnecting(), true);
});

test('explicit stop holds the shared gate until teardown completes', async () => {
  const gate = new VpnConnectGate();
  const ready = pending();
  const events = [];
  const disconnect = bindStop(gate,
    class { async write() { events.push('write-intent'); } },
    { getInstance: () => ({ getState: () => 'connected', request: () => ready.promise,
      disconnect: async () => { events.push('disconnect'); } }) },
    { Connected: 'connected' }, { StopClash: 14 },
    { stop: async () => { events.push('keeper'); } },
    { settleNetwork: async () => { events.push('settle'); }, scheduleCoreRelease: () => { events.push('timer'); } });
  const stopped = disconnect({});
  assert.equal(gate.beginConnect(), false);
  await assert.rejects(disconnect({}), /VPN 正在切换/);
  ready.resolve();
  await stopped;
  assert.deepEqual(events, ['write-intent', 'disconnect', 'keeper', 'settle', 'timer']);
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
