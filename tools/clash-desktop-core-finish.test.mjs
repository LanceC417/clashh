import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { stripTypeScriptTypes } from 'node:module';
import test from 'node:test';
const root = new URL('../entry/src/main/ets/', import.meta.url);
const read = name => readFileSync(new URL(name, root), 'utf8');
const plain = source => stripTypeScriptTypes(source.replace(/^import[\s\S]*?;\n/gm, '').replace(/\bexport /g, ''));
const RPC = {QueryTunnelState:1,QueryTrafficNow:0,QueryConnections:9,QueryProxyGroup:3,GetVersion:33,GetMemory:34,StopLocalProxy:36};
function coreHarness(overrides={}, extraSymbols={}) {
  let detached=0;
  const base = {
    [RPC.QueryTunnelState]: JSON.stringify({running:false,localRunning:true,profileId:'a',localStartedAt:123,localMixedPort:7890,configRevision:1}),
    [RPC.QueryTrafficNow]: '{"up":10,"down":20}',
    [RPC.QueryConnections]: '{"connections":[],"uploadTotal":0,"downloadTotal":0}',
    [RPC.QueryProxyGroup]: '{"mode":"rule","matchTarget":"REJECT","proxies":{"GLOBAL":{"now":"DIRECT"},"DIRECT":{},"REJECT":{}}}',
    [RPC.GetVersion]: '{"version":"test"}', [RPC.GetMemory]:'{"inuse":2}',
    [RPC.StopLocalProxy]:'{"running":false}'
  };
  const client = { getState:()=> 'connected', async request(method, params){
    const result=overrides[method] ?? base[method];
    if(typeof result==='function') return result(params);
    if(result instanceof Error) throw result;
    return result;
  }};
  const symbols={ClashClient:{getInstance:()=>client},ClashClientState:{Connected:'connected'},RpcMethod:RPC,
    preferences:{}, errorText:e=>e.message, detachDesktopLocalCoreClient:()=>{detached++},
    isDesktopLocalHostSuspended:()=>false, resetWarmUp:()=>{},
    reattachRunningTun:async()=>false, VpnControlService:{isConnecting:()=>false}, ...extraSymbols};
  const api = new Function(...Object.keys(symbols), plain(read('desktop/DesktopCoreService.ets'))+
    ';return {DesktopCoreService,activeEgressSummary,selectedRouteOf,proxySelectionSignature,MULTIPLE_ACTIVE_EGRESSES};')(...Object.values(symbols));
  const c=new api.DesktopCoreService();
  c.context={}; c.snapshot.phase='connected'; c.snapshot.kind='local'; c.snapshot.profileId='a'; c.snapshot.profileName='A'; c.snapshot.startedAt=123;
  return {c,client,api,detached:()=>detached};
}
test('actual egress needs active-flow leaf evidence and never selected GLOBAL fallback',async()=>{
  const {c}=coreHarness();
  await c.refreshOnce();
  assert.equal(c.state().currentNode,'');
  assert.equal(c.state().selectedRoute,'REJECT');
  assert.equal(c.state().connections,0);
});
test('multiple and partially unattributed flows cannot masquerade as a single actual exit',()=>{
  const {api}=coreHarness();
  assert.equal(api.activeEgressSummary([]),'');
  assert.equal(api.activeEgressSummary([{chains:['A','GROUP']},{chains:['A','OTHER'] }]),'A');
  assert.equal(api.activeEgressSummary([{chains:['A']},{chains:['B']}]),api.MULTIPLE_ACTIVE_EGRESSES);
  assert.equal(api.activeEgressSummary([{chains:['A']},{chains:[]}]),api.MULTIPLE_ACTIVE_EGRESSES);
  assert.equal(api.activeEgressSummary([{chains:[]}]),'');
});
test('selection resolves mode and nested groups without unrelated GLOBAL or cycles',()=>{
  const {api}=coreHarness(); const map={GLOBAL:{now:'DIRECT'},A:{now:'B'},B:{now:'NODE'},NODE:{},DIRECT:{},LOOP:{now:'LOOP'}};
  assert.equal(api.selectedRouteOf('rule','A',map),'NODE');
  assert.equal(api.selectedRouteOf('rule','REJECT',map),'REJECT');
  assert.equal(api.selectedRouteOf('rule','',map),'');
  assert.equal(api.selectedRouteOf('rule','MISSING',map),'');
  assert.equal(api.selectedRouteOf('rule','LOOP',map),'');
  assert.equal(api.selectedRouteOf('global','A',map),'DIRECT');
  assert.equal(api.selectedRouteOf('direct','A',map),'DIRECT');
});
test('probe signature covers non-primary group choices and config apply generation, not key order',()=>{
  const {api}=coreHarness(); const f=api.proxySelectionSignature;
  const a={A:{now:'ONE'},B:{now:'TWO'},NODE:{}};
  assert.equal(f('rule',1,a),f('rule',1,{NODE:{},B:{now:'TWO'},A:{now:'ONE'}}));
  assert.notEqual(f('rule',1,a),f('rule',1,{...a,B:{now:'THREE'}}));
  assert.notEqual(f('rule',1,a),f('rule',2,a));
});
test('failed local stop keeps error/uncertainty and does not detach control channel',async()=>{
  const {c,detached}=coreHarness({[RPC.StopLocalProxy]:new Error('timeout')});
  c.localListenerMayBeActive=true;
  await c.disconnect();
  assert.equal(c.state().phase,'error');
  assert.equal(c.localListenerMayBeActive,true);
  assert.equal(detached(),0);
});
test('unconfirmed stop reply is not success; confirmed false may release',async()=>{
  const failed=coreHarness({[RPC.StopLocalProxy]:'{"running":true}'});
  failed.c.localListenerMayBeActive=true;
  await failed.c.disconnect();
  assert.equal(failed.c.state().phase,'error');
  assert.equal(failed.detached(),0);
  const ok=coreHarness(); ok.c.localListenerMayBeActive=true;
  await ok.c.disconnect();
  assert.equal(ok.c.state().phase,'disconnected');
  assert.equal(ok.detached(),1);
});
test('refresh begun before disconnect cannot resurrect connected state',async()=>{
  let release;
  const waiting=new Promise(resolve=>release=resolve);
  const {c}=coreHarness({[RPC.QueryConnections]:()=>waiting});
  const refresh=c.refreshOnce();
  await new Promise(resolve=>setImmediate(resolve));
  await c.disconnect();
  release('{"connections":[{"chains":["OLD"]}],"uploadTotal":100,"downloadTotal":200}');
  await refresh;
  assert.equal(c.state().phase,'disconnected');
  assert.equal(c.state().currentNode,'');
  assert.equal(c.state().activeConnections.length,0);
});
test('RPC channel loss invalidates live numbers rather than leaving connected stale state',async()=>{
  const {c,client}=coreHarness();
  c.snapshot.up=999; c.snapshot.currentNode='OLD'; c.snapshot.activeConnections=[{chains:['OLD']}];
  client.getState=()=> 'disconnected';
  await c.tick();
  assert.equal(c.state().phase,'error'); assert.equal(c.state().up,0); assert.equal(c.state().currentNode,'');
});
const TUN_RUNNING='{"running":true,"localRunning":false,"profileId":"a"}';
test('first tick after a UI restart reattaches a TUN that is still running',async()=>{
  let connected=false;
  const {c,client}=coreHarness({[RPC.QueryTunnelState]:TUN_RUNNING},{reattachRunningTun:async()=>{connected=true;return true;}});
  client.getState=()=>connected?'connected':'disconnected';
  c.snapshot.phase='disconnected'; c.snapshot.kind='';
  await c.tick();
  assert.equal(c.state().phase,'connected'); assert.equal(c.state().kind,'tun'); assert.equal(c.tunHandoffPending,true);
});
test('reattach is withdrawn once the user starts another connection and never runs during a VPN start',async()=>{
  let wanted=null; let calls=0;
  const {c,client}=coreHarness({},{reattachRunningTun:async(_client,_ctx,stillWanted)=>{calls++;assert.equal(stillWanted(),true);wanted=stillWanted;return false;}});
  client.getState=()=>'disconnected'; c.snapshot.phase='disconnected';
  await c.tick();
  assert.equal(calls,1);
  c.patch({phase:'connecting'});
  assert.equal(wanted(),false);
  const busy=coreHarness({},{VpnControlService:{isConnecting:()=>true},reattachRunningTun:async()=>{throw Error('must not run');}});
  busy.client.getState=()=>'disconnected'; busy.c.snapshot.phase='disconnected';
  await busy.c.tick();
});
test('transient state-query timeouts keep the confirmed session; repeated ones report an error',async()=>{
  let fail=true;
  const good=JSON.stringify({running:false,localRunning:true,profileId:'a',localStartedAt:123,localMixedPort:7890});
  const {c}=coreHarness({[RPC.QueryTunnelState]:()=>{if(fail)throw Error('timeout');return good;}});
  await c.refreshOnce(); await c.refreshOnce();
  assert.equal(c.state().phase,'connected');
  fail=false; await c.refreshOnce(); fail=true;
  await c.refreshOnce(); await c.refreshOnce();
  assert.equal(c.state().phase,'connected','a success restarts the count');
  await c.refreshOnce();
  assert.equal(c.state().phase,'error'); assert.equal(c.state().error,'timeout');
});
test('malformed active list and rejected sample RPCs do not fabricate live values or reject unhandled',async()=>{
  const {c}=coreHarness({[RPC.QueryTrafficNow]:new Error('rate failed'),[RPC.QueryConnections]:'{"connections":{"bad":true}}',[RPC.QueryProxyGroup]:new Error('proxy failed')});
  await c.refreshOnce();
  assert.equal(c.state().up,0); assert.equal(c.state().connections,0); assert.equal(c.state().currentNode,'');
});
test('runtime preview stops before all config application and selected-map mutations',()=>{
  const source=read('entryability/ClashVpnAbility.ets');
  const start=source.indexOf('  private async loadProfile('), end=source.indexOf('  private async applyLoadedConfig',start);
  const builder=source.slice(start,end);
  assert.match(builder,/if \(!previewOnly\) await this\.init\(\)/);
  assert.ok(builder.indexOf('if (previewOnly) return this.configPreviewResponse')<builder.indexOf('const changingProfile'));
  assert.doesNotMatch(builder.slice(0,builder.indexOf('if (previewOnly) return this.configPreviewResponse')),/await updateConfig|saveSelected|writeText|fileIo\.write/);
  assert.match(source,/this\.appliedConfigRequest = encodedRequest/);
  assert.match(source,/if \(encoded\.length > 200000/);
  const client=read('service/CoreSession.ets').split('export async function previewDesktopProfile')[1].split('export async function queryDesktopAppliedProfile')[0];
  assert.match(client,/RpcMethod\.PreviewProfile/); assert.doesNotMatch(client,/RpcMethod\.Load|StartClash|StartLocalProxy/);
});
test('MTU is bounded and shared by desktop TUN core + OS interface; connected MTU changes are rejected',()=>{
  const host=read('entryability/ClashVpnAbility.ets');
  assert.match(host,/options\.mtu < 1280 \|\| options\.mtu > 1500/);
  assert.match(host,/if \(deviceInfo\.deviceType === '2in1'\) config\.mtu = this\.optionState\.mtu \?\? 1400/);
  assert.match(host,/tunConfig\['mtu'\] = options\.mtu \?\? 1400/);
  assert.match(host,/this\.running[\s\S]*?DESKTOP_MTU_RECONNECT_REQUIRED/);
  const core=read('desktop/DesktopCoreService.ets');
  assert.match(core,/current\.kind === 'tun'[\s\S]*?previous\.mtu[\s\S]*?DESKTOP_MTU_RECONNECT_REQUIRED/);
});
test('automatic IP is opt-in, visible/foreground only, one attempt per stable route and no fallback retry',()=>{
  const page=read('desktop/OverviewPage.ets');
  assert.match(page,/@StorageProp\('ClashH\.autoCheckExitIp'\)[^\n]+false/);
  const auto=page.slice(page.indexOf('  private scheduleAutoIp()'),page.indexOf('  private egressText()'));
  for(const check of ['!this.pageAlive','!this.active','!this.appForeground','!this.autoCheckExitIp','this.autoAttemptedRoute']) assert.ok(auto.includes(check),check);
  assert.match(auto,/}, 800\)/); assert.match(auto,/void this\.checkExit\(\)/); assert.doesNotMatch(auto,/checkExit\(true\)/);
  assert.match(page,/void this\.checkExit\(true\)/,'backup is a distinct user action');
});

test('reattaching an active TUN takes stop responsibility before any disconnect handoff',async()=>{
  const {c}=coreHarness({[RPC.QueryTunnelState]:'{"running":true,"localRunning":false,"profileId":"a"}'});
  c.snapshot.kind='tun'; c.tunHandoffPending=false; c.tunStopConfirmed=true;
  await c.refreshOnce();
  assert.equal(c.tunHandoffPending,true);
  assert.equal(c.tunStopConfirmed,false);
});

function hostHarness(ownVpn, options={}) {
  const state={hosts:0,starts:0,connects:0,disconnects:0};
  let connected=false;
  const client={getState:()=>connected?'connected':'disconnected',async connect(){state.connects++;if(options.connectFails)throw Error('connect failed');connected=true},async disconnect(){state.disconnects++;connected=false}};
  class Host {constructor(){state.hosts++} async startService(){state.starts++} async destroy(){}}
  const symbols={ClashClient:{getInstance:()=>client},ClashClientState:{Connected:'connected'},SocketProxyService:Host,
    ClashVpnServiceImpl:class{},isOwnVpnActive:async()=>ownVpn};
  const api=new Function(...Object.keys(symbols),plain(read('desktop/DesktopLocalHost.ets'))+
    ';return {connectDesktopLocalCore,isDesktopLocalHostSuspended,reattachRunningTun};')(...Object.values(symbols));
  return {api,state,client};
}
test('desktop connector reattaches existing own VPN without binding a competing UI host',async()=>{
  const h=hostHarness(true);
  await h.api.connectDesktopLocalCore(h.client,{});
  assert.equal(h.state.hosts,0);assert.equal(h.state.starts,0);assert.equal(h.state.connects,1);
  assert.equal(h.api.isDesktopLocalHostSuspended(),true);
});
test('unknown VPN ownership or failed extension attachment never falls back to starting a UI host',async()=>{
  const unknown=hostHarness(null);
  await assert.rejects(unknown.api.connectDesktopLocalCore(unknown.client,{}),/DESKTOP_VPN_STATE_UNKNOWN/);
  assert.equal(unknown.state.hosts,0);
  const failed=hostHarness(true,{connectFails:true});
  await assert.rejects(failed.api.connectDesktopLocalCore(failed.client,{}),/DESKTOP_TUN_REATTACH_FAILED/);
  assert.equal(failed.state.hosts,0);assert.equal(failed.api.isDesktopLocalHostSuspended(),true);
});
test('automatic reattach only joins a confirmed running VPN, can retry, and never starts a host',async()=>{
  for(const own of [false,null]){
    const h=hostHarness(own);
    assert.equal(await h.api.reattachRunningTun(h.client,{},()=>true),false);
    assert.equal(h.state.hosts,0);assert.equal(h.state.connects,0);assert.equal(h.api.isDesktopLocalHostSuspended(),false);
  }
  const options={connectFails:true}; const h=hostHarness(true,options);
  assert.equal(await h.api.reattachRunningTun(h.client,{},()=>true),false);
  options.connectFails=false;
  assert.equal(await h.api.reattachRunningTun(h.client,{},()=>true),true);
  assert.equal(h.state.hosts,0);assert.equal(h.api.isDesktopLocalHostSuspended(),true);
  const stale=hostHarness(true);
  assert.equal(await stale.api.reattachRunningTun(stale.client,{},()=>false),false);
  assert.equal(stale.state.connects,0);
});
test('confirmed no own VPN permits the existing local host workflow',async()=>{
  const h=hostHarness(false);
  await h.api.connectDesktopLocalCore(h.client,{});
  assert.equal(h.state.hosts,1);assert.equal(h.state.starts,1);assert.equal(h.state.connects,1);
  assert.equal(h.api.isDesktopLocalHostSuspended(),false);
});
test('desktop persisted and draft config overrides share the actual preview and load builder before protected listener policies',()=>{
  const source=read('entryability/ClashVpnAbility.ets');
  const builder=source.split('  private async loadProfile(')[1].split('  private async applyLoadedConfig')[0];
  assert.match(builder,/desktopConfig = envelope\.desktopConfigOverride/);
  assert.match(builder,/desktopConfig = entry\?\.desktopConfigOverride/);
  assert.match(builder,/validDesktopConfigOverride\(desktopConfig\)/);
  assert.ok(builder.indexOf('applyDesktopConfigOverride(rawConfig, desktopConfig)')<builder.indexOf('sanitizeSubscriptionConfig(rawConfig'));
});

test('idle connections clear rows and failures only retain same-session rows without an exit',async()=>{
  let raw='{"connections":[{"id":"one","chains":["A"]}]}';
  const {c}=coreHarness({[RPC.QueryConnections]:()=>raw});
  await c.refreshOnce();
  assert.equal(c.state().currentNode,'A');
  for(const invalid of ['{}','{"connections":1}','null','not-json']){
    raw=invalid;
    await c.refreshOnce();
    assert.equal(c.state().connectionsFailed,true);
    assert.equal(c.state().activeConnections[0].id,'one');
    assert.equal(c.state().currentNode,'');
  }
  raw='{"connections":null,"uploadTotal":24,"downloadTotal":42}';
  await c.refreshOnce();
  assert.equal(c.state().connectionsFailed,false);
  assert.deepEqual(c.state().activeConnections,[]);
  assert.equal(c.state().connections,0);
  c.snapshot.profileId='other';
  c.snapshot.activeConnections=[{id:'other-session'}];
  raw='{}';
  await c.refreshOnce();
  assert.deepEqual(c.state().activeConnections,[]);
});
