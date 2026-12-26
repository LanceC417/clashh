import assert from 'node:assert/strict';
import {readFileSync} from 'node:fs';
import {stripTypeScriptTypes} from 'node:module';
import test from 'node:test';

const read = file => readFileSync(new URL('../entry/src/main/ets/' + file + '.ets', import.meta.url), 'utf8');
const plain = file => stripTypeScriptTypes(read(file).replace(/^import[\s\S]*?;\n/gm, '').replace(/\bexport /g, ''));
const load = bindings => new Function(...Object.keys(bindings),
  plain('viewmodel/MainProxyPlan') + plain('viewmodel/ProxyViewModel') +
  ';return {parseConnections, ConnectionListStore, mainProxyPlan, ProxyViewModel};')(...Object.values(bindings));
const I18n = {t: key => key};
const {parseConnections, ConnectionListStore, mainProxyPlan} = load({I18n});

test('idle mihomo snapshots clear old rows, retain counters and recover after a failed read', () => {
  const store = new ConnectionListStore();
  store.applySnapshot('[{"id":"old"}]', 1);
  for (const raw of ['{}','{"connections":{}}','{"connections":1}','null','bad-json']) {
    assert.throws(() => store.applySnapshot(raw, 2));
    store.failLoad('read failed');
    assert.equal(store.state.stale, true);
    assert.equal(store.connectionCount(), 1);
  }
  store.applySnapshot('{"connections":null,"uploadTotal":12,"downloadTotal":34,"memory":0}', 3);
  assert.deepEqual(store.state, {connections:[], uploadTotal:12, downloadTotal:34,
    stale:false, loading:false, loaded:true, error:'', lastSuccessAt:3});
  assert.deepEqual(parseConnections('{"connections":[]}').connections, []);
});

test('manual refresh clears error backoff and invokes the existing loader once', () => {
  const page = read('pages/ConnectionsPage');
  const method = page.slice(page.indexOf('  private refreshManually()'), page.indexOf('  async refresh()'));
  const refreshManually = new Function(stripTypeScriptTypes('class Page {' + method + '}') +
    ';return Page.prototype.refreshManually;')();
  let calls = 0;
  const view = {nextRetryAt:Date.now()+3000,refresh(){calls++;assert.equal(this.nextRetryAt,0);}};
  refreshManually.call(view);
  assert.equal(calls,1);
});

const table = () => ({
  GLOBAL:{name:'GLOBAL',type:'Selector',now:'DIRECT',all:['DIRECT','REJECT','A']},
  DIRECT:{name:'DIRECT',type:'Direct'}, REJECT:{name:'REJECT',type:'Reject'}, A:{name:'A',type:'Socks5'}
});
test('unconfigured GLOBAL is selectable without claiming a rule exit or changing direct mode', () => {
  const proxies = table();
  const groups = [proxies.GLOBAL];
  const rule = mainProxyPlan(groups, proxies, 'rule', 'GLOBAL', '');
  assert.deepEqual(rule.groups, groups);
  assert.equal(rule.main, '');
  assert.equal(rule.routes.get('GLOBAL').canPin, false);
  assert.equal(rule.routes.get('GLOBAL').main, false);
  assert.deepEqual(mainProxyPlan(groups, proxies, 'direct', '', '').groups, []);
  assert.deepEqual(mainProxyPlan(groups, proxies, 'direct', '', '', true).groups, groups);
  delete proxies.A;
  assert.deepEqual(mainProxyPlan(groups, proxies, 'rule', '', '').groups, []);
});

test('only explicit GLOBAL selection unlocks node-only switching, scoped to the active profile', async () => {
  const proxies = table();
  const saved = {};
  const calls = [];
  let current = 'one';
  const client = {async request(method, args) {
    calls.push(method);
    if (method === 'ChangeProxy') {
      assert.deepEqual(args,['GLOBAL','A']);
      proxies.GLOBAL.now = args[1];
      return '{"status":"ok"}';
    }
    if (method === 'SetOptionState') {
      assert.equal(saved[current], 'A');
      return '{"status":"ok"}';
    }
    return JSON.stringify({proxies, mode:calls.includes('SetOptionState') ? 'global' : 'rule'});
  }};
  const {ProxyViewModel} = load({
    I18n, ClashClient:{getInstance:()=>client}, isProxyGroup:t=>t==='Selector',
    RpcMethod:{ChangeProxy:'ChangeProxy',QueryProxyGroup:'QueryProxyGroup',SetOptionState:'SetOptionState'},
    waitForPreviewReadLease:async()=>1,releaseProfileLease:()=>{},ensureCoreProfile:async()=>client,
    notifyProxyModeChanged:()=>{},saveRuntimeMode:async()=>{},
    ProfileRepository:class {
      async list(){return {current,profiles:[{uid:current,proxySelected:{GLOBAL:saved[current]}}]};}
      async setProxySelection(id,group,node){assert.equal(group,'GLOBAL');saved[id]=node;}
    }
  });
  const vm = new ProxyViewModel();
  await vm.refresh({});
  assert.equal(vm.needsGlobalChoice(),true);
  assert.deepEqual(calls,['QueryProxyGroup']);
  await vm.selectProxy('GLOBAL','A');
  assert.equal(vm.needsGlobalChoice(),false);
  await vm.setMode('global');
  assert.equal(vm.mode,'global');
  calls.length = 0;
  current = 'two';
  await vm.refresh({});
  assert.equal(vm.needsGlobalChoice(),true, 'runtime now alone is not a saved choice');
  saved.two = 'removed';
  await vm.refresh({});
  assert.equal(vm.needsGlobalChoice(),true);
  saved.two = 'DIRECT';
  await vm.refresh({});
  assert.equal(vm.needsGlobalChoice(),false, 'preserve explicit choices');
});

test('failed GLOBAL persistence and late profile changes cannot select the wrong exit', async () => {
  let change = async () => '{"status":"ok"}';
  const {ProxyViewModel} = load({I18n, RpcMethod:{ChangeProxy:1},
    ClashClient:{getInstance:()=>({request:()=>change()})}});
  const vm = new ProxyViewModel();
  vm.profileUid = 'one';
  vm.proxies = table();
  vm.groups = [vm.proxies.GLOBAL];
  vm.savedGlobal = 'DIRECT';
  let saves = 0;
  vm.repository = {async setProxySelection(){saves++;throw Error('storage unavailable');}};
  await assert.rejects(vm.selectProxy('GLOBAL','A'), /global_choice_save_failed/);
  assert.equal(vm.needsGlobalChoice(), true);
  assert.equal(vm.mode, 'rule');
  let finish;
  change = () => new Promise(resolve => {finish = resolve;});
  const pending = vm.selectProxy('GLOBAL','A');
  vm.profileUid = 'two';
  vm.proxies = table();
  vm.groups = [vm.proxies.GLOBAL];
  finish('{"status":"ok"}');
  await pending;
  assert.equal(vm.proxies.GLOBAL.now,'DIRECT');
  assert.equal(saves,1);
});

test('tapping Global opens a node-only selector without applying a mode until a choice exists', async () => {
  const src = read('components/HomeProxySection');
  const method = src.slice(src.indexOf('  private async setMode('),src.indexOf('  private toast('));
  const setMode = new Function('I18n', stripTypeScriptTypes('class Home {' + method + '}') +
    ';return Home.prototype.setMode;')(I18n);
  for (const mode of ['rule','direct']) {
    const events = [];
    const vm = {expanded:new Set(),needsGlobalChoice:()=>true,
      toggleGroup(name){this.expanded.add(name);},setMode:async target=>events.push(target)};
    const page = {vm,mode,toast:key=>events.push(key),syncViewState:()=>{}};
    await setMode.call(page,'global');
    await setMode.call(page,'global');
    assert.equal(vm.expanded.has('GLOBAL'),true);
    assert.equal(page.pickingGlobal,true);
    assert.deepEqual(events,['global_choice_hint','global_choice_hint']);
    vm.needsGlobalChoice = ()=>false;
    await setMode.call(page,'global');
    assert.equal(events.at(-1),'global');
    assert.equal(page.switching,false);
  }
});
