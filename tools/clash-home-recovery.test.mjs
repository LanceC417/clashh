import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { stripTypeScriptTypes } from 'node:module';
import test from 'node:test';

const read = file => readFileSync(new URL('../entry/src/main/ets/' + file, import.meta.url), 'utf8');
const home = read('pages/HomePage.ets');
const from = home.indexOf('  async onToggleConnect(');
const to = home.indexOf('  // 连接/断开', from);
const method = new Function('VpnControlService',
  stripTypeScriptTypes('class Fixture { ' + home.slice(from, to) + ' }') + '\nreturn Fixture.prototype.onToggleConnect;');
test('a passive foreground check neither disables the control nor swallows a disconnect', async () => {
  assert.match(home, /\.enabled\(!this\.state\.connecting && !this\.reconnecting\)/);
  let stops = 0;
  await method({isConnecting: () => false}).call({
    state: {connected: true, connecting: false},
    recovering: true, recoveryCheckInFlight: true, reconnecting: false,
    stopVpn: async () => { stops++; }
  });
  assert.equal(stops, 1);
});
test('in-flight reconnection still prevents overlapping manual mutations', async () => {
  let starts = 0;
  await method({isConnecting: () => true}).call({
    state: {connected: false, connecting: false}, reconnecting: true,
    startVpn: async () => { starts++; }
  });
  assert.equal(starts, 0);
});
test('automatic start rechecks durable intent under the mutation gate before writing', () => {
  const service = read('service/VpnControlService.ets');
  const start = service.slice(service.indexOf('  static async start('), service.indexOf('  /**\n   * 释放保活'));
  assert.match(start, /beginConnect\(\)[\s\S]*if \(automatic\)[\s\S]*session\.read\(\)[\s\S]*!intent\.desired[\s\S]*return;[\s\S]*session\.write/);
});
