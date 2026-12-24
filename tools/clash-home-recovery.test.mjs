import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { stripTypeScriptTypes } from 'node:module';
import test from 'node:test';

const read = file => readFileSync(new URL('../entry/src/main/ets/' + file, import.meta.url), 'utf8');
const home = read('pages/HomePage.ets');
const safeErrorMessageFrom = home.indexOf('function safeErrorMessage(');
const safeErrorMessage = new Function(stripTypeScriptTypes(
  home.slice(safeErrorMessageFrom, home.indexOf('\n}\n', safeErrorMessageFrom) + 2)) + '\nreturn safeErrorMessage;')();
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

test('missing profile routes only a disconnected user to configuration', async () => {
  let routed = 0;
  let started = 0;
  await method({isConnecting: () => false}).call({
    state: {connected:false,connecting:false}, reconnecting:false,
    needsConfig: () => true, onGoConfig: () => { routed++; },
    startVpn: async () => { started++; }
  });
  assert.equal(routed,1);
  assert.equal(started,0);
});

test('cached connected status cannot suppress foreground recovery when the system VPN is gone', async()=>{
 const source=home.slice(home.indexOf('  private async recoverIfNeeded('),from);
 for(const active of [false,true]) {
  const calls=[];
  const recover=new Function('isOwnVpnActive','backgroundKeeper','recoverVpnIfNeeded',
   stripTypeScriptTypes('class Fixture { '+source+' }')+';return Fixture.prototype.recoverIfNeeded;')(
    async()=>active,{start:async()=>calls.push('keeper')},async()=>calls.push('probe'));
  const vm={refreshNow:async()=>{}};
  const page={vm,state:{connected:true},lastRecoveryAttempt:0,appForeground:true,
    getUIContext:()=>({getHostContext:()=>({})})};
  await recover.call(page);
  assert.deepEqual(calls,[active?'keeper':'probe']);
  assert.equal(page.recoveryCheckInFlight,false);
 }
});
test('temporary contention only shows a toast, genuine connection failures keep the error detail', async()=>{
 const source=home.slice(home.indexOf('  private async startVpn('),home.indexOf('  private async stopVpn('));
 for(const reason of ['subscription_operation_busy','vpn_busy','load_failed']) {
  const calls=[];
  const start=new Function('VpnControlService','I18n','refreshAllCards','isOwnVpnActive','sanitizeLogPayload','safeErrorMessage',
   stripTypeScriptTypes('class Fixture { '+source+' }')+';return Fixture.prototype.startVpn;')(
    {start:async()=>{throw Error(reason)}},{t:(k,v)=>v?k+' '+v:k},()=>{},async()=>false,s=>s,safeErrorMessage);
  const page={vm:{confirmStopped:()=>calls.push('stopped')},updateConnecting:v=>calls.push(v),
    getUIContext:()=>({getHostContext:()=>({})}),toast:s=>calls.push(s),connectError:'old'};
  await start.call(page);
  const failed=reason==='load_failed';
  assert.equal(page.connectError,failed?'home_connect_failed load_failed':'');
  assert.deepEqual(calls,failed?[true,page.connectError,'stopped',false]:[true,reason,false]);
 }
});

test('cold start reserves the profile for recovery before starting a disconnected preview', async () => {
  const source = home.slice(home.indexOf('  private async recoverIfNeeded('), from);
  for (const connected of [false, true]) {
    const events = [];
    const page = {
      vm: {refreshNow: async () => {}}, state: {connected: false}, active: true,
      lastRecoveryAttempt: 0, appForeground: true, previewReady: false,
      getUIContext: () => ({getHostContext: () => ({})}),
      warmUpCoreInBackground: () => events.push('preview')
    };
    const recover = new Function('recoverVpnIfNeeded',
      stripTypeScriptTypes('class Fixture { '+source+' }')+';return Fixture.prototype.recoverIfNeeded;')(
      async () => {
        assert.equal(page.previewReady, false);
        events.push('recovery');
        page.state.connected = connected;
      });
    await recover.call(page);
    assert.equal(page.previewReady, true);
    assert.deepEqual(events, connected ? ['recovery'] : ['recovery','preview']);
  }
});
