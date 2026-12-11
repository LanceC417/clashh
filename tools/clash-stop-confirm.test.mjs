import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { stripTypeScriptTypes } from 'node:module';
import test from 'node:test';

const read = file => readFileSync(new URL('../entry/src/main/ets/' + file, import.meta.url), 'utf8');
const src = read('pages/HomePage.ets');
const begin = src.indexOf('  private async stopVpn(');
const end = src.indexOf('  private updateConnecting(', begin);
const bind = new Function('VpnControlService', 'refreshAllCards', stripTypeScriptTypes(
  'class Fixture {\n' + src.slice(begin, end) + '\n}') + '\nreturn Fixture.prototype.stopVpn;');

async function stop(confirmation) {
  const actions = [];
  const bindStop = bind({stop: async () => ({warnings: [], confirmed: confirmation})}, () => {});
  await bindStop.call({
    updateConnecting(b) { actions.push(b ? 'loading' : 'finished'); },
    getUIContext: () => ({getHostContext: () => ({})}),
    toast: () => {},
    vm: {
      confirmStopped() { actions.push('disconnected'); },
      async refreshNow() { actions.push('verify'); }
    }
  });
  return actions;
}

test('confirmed teardown updates the button before removing loading', async () =>
  assert.deepEqual(await stop(true), ['loading', 'disconnected', 'finished']));
test('unconfirmed teardown never publishes an optimistic disconnected state', async () =>
  assert.deepEqual(await stop(false), ['loading', 'verify', 'finished']));
test('a poll started before confirmation cannot overwrite the confirmed disconnect', () => {
  const vm = read('viewmodel/HomeViewModel.ets');
  assert.match(vm, /confirmStopped\(\)[\s\S]*this\.observationEpoch\+\+;[\s\S]*this\.presence\.update\(false, false\);/);
  assert.match(vm, /await this\.refreshProxyInfo\(now, force\);\s*\}\s*if \(epoch !== this\.observationEpoch\) return;/);
});
