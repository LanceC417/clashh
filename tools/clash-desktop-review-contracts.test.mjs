import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { stripTypeScriptTypes } from 'node:module';
import test from 'node:test';
const root = new URL('../', import.meta.url);
const read = path => readFileSync(new URL(path, root), 'utf8');
const ets = path => read('entry/src/main/ets/' + path);
const plain = source => stripTypeScriptTypes(source.replace(/^import[\s\S]*?;\n/gm, '').replace(/\bexport /g, ''));
const old = { mixedPort:7890, dns:'', mode:'rule', domesticDirect:true, mtu:1400 };
const next = { mixedPort:8890, dns:'1.1.1.1', mode:'global', domesticDirect:false, mtu:1400 };
function persisted(settings){const {mtu,...rest}=settings;return {...rest,desktopMtu:mtu}}

function coreHarness({rejectRead=false, rejectFirst=false, failRollback=false}={}) {
  const map = persisted(old);
  let writes=0, calls=0;
  const preferences = { async getPreferences() {
    if (rejectRead && writes === 0) throw Error('read failure');
    return { async get(k,d){return map[k]??d}, async put(k,v){writes++;map[k]=v}, async flush(){} };
  }};
  const requests=[];
  const client={ getState:()=> 'connected', async request(method,params){
    requests.push([method,params]); calls++;
    if (rejectFirst && calls === 1 || failRollback && calls === 2) throw Error('reload failure');
    return '{"status":"ok"}';
  }};
  const C = new Function('ClashClient','ClashClientState','RpcMethod','preferences','errorText',
    plain(ets('desktop/DesktopCoreService.ets')) + ';return DesktopCoreService;')({getInstance:()=>client},
      {Connected:'connected'}, {SetOptionState:25}, preferences, e=>e.message);
  const c=new C();
  c.context={}; c.snapshot.phase='connected'; c.snapshot.kind='tun';
  c.refreshOnce=async()=>{c.patch({phase:'connected'})};
  return { c, map, requests, writes:()=>writes };
}
test('native chain order is actual leaf then selector(s), including direct and unknown',()=>{
  const code=read('proxy_core/src/main/ets/models/Common.ets');
  const fn=code.match(/export function trafficEgressOf\([^]*?\n}/)[0];
  const egress=new Function('TRAFFIC_UNKNOWN_EGRESS',plain(fn)+';return trafficEgressOf;')('Unknown');
  assert.equal(egress(['Lab Provider Fetch 2','Lab Provider Group','GLOBAL']),'Lab Provider Fetch 2');
  assert.equal(egress(['DIRECT']),'DIRECT');
  assert.equal(egress([]),'Unknown');
});
test('desktop settings successful application saves and confirms once',async()=>{
  const h=coreHarness();
  await h.c.applyDesktopSettings(next,true);
  assert.deepEqual(h.map,persisted(next));
  assert.equal(h.requests.length,1);
  assert.equal(h.c.snapshot.phase,'connected');
});
test('desktop settings reload failure restores both old preferences and old core request',async()=>{
  const h=coreHarness({rejectFirst:true});
  await assert.rejects(h.c.applyDesktopSettings(next,true),/DESKTOP_SETTINGS_RESTORED/);
  assert.deepEqual(h.map,persisted(old));
  assert.equal(h.requests.length,2);
  assert.deepEqual(JSON.parse(h.requests[1][1][0]),old);
  assert.equal(h.c.snapshot.phase,'connected');
});
test('desktop settings cannot mutate when original preferences could not be read',async()=>{
  const h=coreHarness({rejectRead:true});
  await assert.rejects(h.c.applyDesktopSettings(next,true),/read failure/);
  assert.equal(h.writes(),0);
  assert.equal(h.requests.length,0);
  assert.deepEqual(h.map,persisted(old));
  assert.equal(h.c.snapshot.phase,'connected');
});
test('desktop settings rollback failure is explicit rather than a connected success',async()=>{
  const h=coreHarness({rejectFirst:true,failRollback:true});
  await assert.rejects(h.c.applyDesktopSettings(next,true),/DESKTOP_SETTINGS_ROLLBACK_FAILED/);
  assert.equal(h.c.snapshot.phase,'error');
  assert.deepEqual(h.map,persisted(old));
});
test('site selection is catalog-bound and distinguishes one, category, all and invalid',()=>{
  const api=new Function(plain(ets('desktop/DesktopSiteCatalog.ets'))+';return {selectProbeTargets,MONITOR_TARGETS};')();
  assert.equal(api.selectProbeTargets().length,api.MONITOR_TARGETS.length);
  assert.equal(api.selectProbeTargets('ai').length,6);
  assert.deepEqual(api.selectProbeTargets('','chatgpt').map(x=>x.id),['chatgpt']);
  assert.equal(api.selectProbeTargets('bad').length,0);
  assert.equal(api.selectProbeTargets('media','chatgpt').length,0);
});
test('independent rule override retains source fields and order; inherited rules are untouched',()=>{
  const api=new Function(plain(ets('utils/DesktopRuleOverride.ts'))+';return {validDesktopRuleOverride,applyDesktopRuleOverride};')();
  let source={proxies:[{name:'A'}], rules:['MATCH,DIRECT'], 'mixed-port':8890};
  const local=['DOMAIN-SUFFIX,example.com,A','MATCH,DIRECT'];
  api.applyDesktopRuleOverride(source,local);
  assert.deepEqual(source.rules,local);
  assert.deepEqual(source.proxies,[{name:'A'}]);
  assert.equal(source['mixed-port'],8890);
  assert.notEqual(source.rules,local);
  const refreshed={proxies:[{name:'A'},{name:'B'}],rules:['MATCH,B']};
  api.applyDesktopRuleOverride(refreshed,local);
  assert.deepEqual(refreshed.rules,local);
  assert.equal(refreshed.proxies.length,2);
  const inherited={rules:['MATCH,B']};
  api.applyDesktopRuleOverride(inherited,undefined);
  assert.deepEqual(inherited.rules,['MATCH,B']);
  assert.throws(()=>api.applyDesktopRuleOverride(inherited,['MATCH,DIRECT\nINJECT']),/DESKTOP_RULE_OVERRIDE_INVALID/);
  assert.equal(api.validDesktopRuleOverride([]),true);
  assert.equal(api.validDesktopRuleOverride(Array(2001).fill('MATCH,DIRECT')),false);
  assert.equal(api.validDesktopRuleOverride({rules:[]}),false);
});

test('MTU change while TUN is running must not apply or write until disconnected', async () => {
  const h=coreHarness();
  await assert.rejects(h.c.applyDesktopSettings({...next,mtu:1450},true),/DESKTOP_MTU_RECONNECT_REQUIRED/);
  assert.equal(h.writes(),0);
  assert.equal(h.requests.length,0);
  assert.deepEqual(h.map,persisted(old));
  h.c.snapshot.phase='disconnected';h.c.snapshot.kind='';
  await h.c.applyDesktopSettings({...next,mtu:1450},false);
  assert.equal(h.map.desktopMtu,1450);
  assert.equal(h.requests.length,0);
});
