import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { stripTypeScriptTypes } from 'node:module';
import test from 'node:test';
const read = name => readFileSync(new URL('../entry/src/main/ets/service/' + name, import.meta.url), 'utf8');
const plain = text => stripTypeScriptTypes(text.replace(/^import[\s\S]*?;\n/gm,'').replace(/^export /gm,''));
const deferred = () => { let resolve, reject; const promise = new Promise((a,b)=>{resolve=a;reject=b}); return {promise,resolve,reject}; };
function fixture({desired=true, active=false, rejectCleanup=false}={}) {
  const lease = new Function(plain(read('ProfileOperationLease.ets'))+';return {tryAcquireProfileLease,ownsProfileLease,releaseProfileLease,acquireConnectionLease,waitForPreviewReadLease};')();
  const restore = new Function('tryAcquireProfileLease','ownsProfileLease','releaseProfileLease',plain(read('BackupRestoreGate.ets'))+';return {isProfileRestoreInProgress,beginProfileRestore,endProfileRestore};')(
    lease.tryAcquireProfileLease,lease.ownsProfileLease,lease.releaseProfileLease);
  const queueClass = new Function(plain(read('SubscriptionPolicy.ets'))+';return ProfileOperationQueue;')();
  const connectGate = new (new Function(plain(read('VpnPresence.ets'))+';return VpnConnectGate;')())();
  const i18n={t:k=>k};
  const profile={uid:'p',type:'remote',url:'https://example.invalid',name:'P',updated:1,autoUpdate:true};
  const events=[]; const calls=[]; const downloadStarted=deferred(); const download=deferred(); const loadStarted=deferred(); const load=deferred(); const startReached=deferred(); const tun=deferred();
  let rescue=false, failLoad=false;
  const repoCode=plain(read('ProfileRepository.ets'));
  const Repo = new Function('ProfileOperationQueue','I18n','ProfileType','fileIo','isProfileRestoreInProgress','inspectSubscriptionUrl',
    'tryAcquireProfileLease','ownsProfileLease','releaseProfileLease','shouldCheckSubscription',repoCode+';return ProfileRepository;')(
      queueClass,i18n,{Remote:'remote',Local:'local'},{readText:async()=> 'old'},
      restore.isProfileRestoreInProgress,()=>({valid:true,secure:true}),lease.tryAcquireProfileLease,lease.ownsProfileLease,lease.releaseProfileLease,()=>true);
  const repo=new Repo({filesDir:'/fixture'});
  repo.listInternal=async()=>({profiles:[profile],current:'p'});
  repo.ensureSubscriptionUrl=()=>{};
  repo.exists=async()=>false;
  repo.download=async()=>{events.push('download');downloadStarted.resolve();return await download.promise;};
  repo.saveIndex=async()=>{};
  repo.removeQuietly=async()=>{};
  repo.listForPresentation=async()=>({store:{profiles:[profile],current:'p'},rescueUids:rescue?['p']:[],cleanupUids:[]});
  const srv=read('VpnControlService.ets');
  const method=srv.slice(srv.indexOf('  static async start('),srv.indexOf('\n  /**\n   * 释放保活'));
  const mockSvc={awaitReleaseIdle:async()=>{},settleNetwork:async()=>{},vpnWant:()=>({})};
  const cleanup=async event=>{
    events.push(event);
    if(rejectCleanup) return Promise.reject();
  };
  const client={
    getState:()=> 'connected',
    request:async(name,args)=>{calls.push(name); if(name==='Load'){loadStarted.resolve(); if(failLoad)throw Error('load failed'); return await load.promise;} if(name==='StartClash'){startReached.resolve();return await tun.promise;}},
    disconnect:()=>cleanup('disconnect')
  };
  const Session=class {async read(){return {desired,profileId:'p'}} async write(v){events.push('intent:'+v.desired)}};
  const helperStart = srv.indexOf('function safeErrorMessage(');
  const safeErrorMessage = new Function(stripTypeScriptTypes(srv.slice(helperStart, srv.indexOf('\n}\n', helperStart) + 2))+';return safeErrorMessage;')();
  const start = new Function('safeErrorMessage','VpnControlService','isProfileRestoreInProgress','connectGate','ClashClient','hilog','TAG','isOwnVpnActive',
    'acquireConnectionLease','releaseProfileLease','ProfileRepository','I18n','VpnSessionStore','cancelCoreRelease','ClashClientState',
    'loadRuntimeSettings','RpcMethod','backgroundKeeper','runVpnStepBeforeDeadline','vpnExtension','VPN_FAILURE_CLEANUP_MS','resetWarmUp',
    stripTypeScriptTypes('class Lifecycle {'+method+'}')+';return Lifecycle.start;')(
      safeErrorMessage,mockSvc,restore.isProfileRestoreInProgress,connectGate,{getInstance:()=>client},{info:()=>{},warn:()=>{}},'test',async()=>active,
      lease.acquireConnectionLease,lease.releaseProfileLease,function(){return repo;},i18n,Session,()=>{},
      {Connected:'connected'},async()=>({}),{SetOptionState:'SetOptionState',Load:'Load',StartClash:'StartClash'},
      {start:async()=>events.push('keeper-start'),stop:()=>cleanup('keeper-stop')},
      async step=>{await step();return true;},
      {stopVpnExtensionAbility:()=>cleanup('extension-stop')},100,()=>{});
  return {lease,restore,repo,events,calls,downloadStarted,download,loadStarted,load,startReached,tun,start,failLoad:()=>{failLoad=true},setRescue:()=>{rescue=true}};
}
test('real startup method holds shared lease through Load and StartClash; actual update cannot download',async()=>{
 const f=fixture();
 const started=f.start({});
 await f.loadStarted.promise;
 await assert.rejects(f.repo.update({uid:'p'}),/subscription_operation_busy/);
 assert.equal(f.restore.beginProfileRestore(),false);
 assert.deepEqual(f.events,['intent:true']);
 f.load.resolve(); await f.startReached.promise;
 await assert.rejects(f.repo.update({uid:'p'},false,true),/subscription_operation_busy/);
 assert.deepEqual(f.calls,['SetOptionState','Load','StartClash']);
 f.tun.resolve(); await started;
 const next=f.lease.tryAcquireProfileLease(); assert.notEqual(next,0); f.lease.releaseProfileLease(next);
});
test('actual subscription update blocks startup until settled; rejected startup never disconnects other operation',async()=>{
 const f=fixture();
 const updating=f.repo.update({uid:'p'});
 await f.downloadStarted.promise;
 await assert.rejects(f.start({},false,true),/subscription_operation_busy/);
 await assert.rejects(f.start({},true),/subscription_operation_busy/);
 assert.deepEqual(f.events,['download']); assert.deepEqual(f.calls,[]);
 f.download.reject(Error('scripted download failure'));
 await assert.rejects(updating);
 const next=f.lease.tryAcquireProfileLease(); assert.notEqual(next,0); f.lease.releaseProfileLease(next);
});
test('failed startup releases lease before next operation; rescue state blocks actual Load and StartClash',async()=>{
 const f=fixture();f.failLoad();
 await assert.rejects(f.start({}),/load failed/);
 assert.deepEqual(f.calls,['SetOptionState','Load']); assert.ok(f.events.includes('disconnect'));
 const next=f.lease.tryAcquireProfileLease();assert.notEqual(next,0);f.lease.releaseProfileLease(next);
 const blocked=fixture();blocked.setRescue();
 await assert.rejects(blocked.start({},true),/subscription_rescue_required/);
 assert.deepEqual(blocked.calls,[]);
});
test('empty cleanup rejections preserve the original VPN failure and roll back manual intent',async()=>{
 const f=fixture({rejectCleanup:true});
 f.failLoad();
 await assert.rejects(f.start({}),/load failed/);
 assert.ok(f.events.includes('extension-stop'));
 assert.ok(f.events.includes('intent:false'));
 const next=f.lease.tryAcquireProfileLease();
 assert.notEqual(next,0);
 f.lease.releaseProfileLease(next);
});
test('expired token cannot release a new lease, and restore blocks all ordinary leases',()=>{
 const f=fixture();const old=f.lease.tryAcquireProfileLease();f.lease.releaseProfileLease(old);
 const current=f.lease.tryAcquireProfileLease();f.lease.releaseProfileLease(old);
 assert.equal(f.lease.ownsProfileLease(current),true);assert.equal(f.restore.beginProfileRestore(),false);
 f.lease.releaseProfileLease(current);assert.equal(f.restore.beginProfileRestore(),true);
 assert.equal(f.lease.tryAcquireProfileLease(),0);f.restore.endProfileRestore();
});

for (const automatic of [false,true]) {
 test(`${automatic?'recovery':'manual connect'} gets priority when foreground preview finishes`, async()=>{
  const f=fixture();
  const preview=await f.lease.waitForPreviewReadLease(()=>true);
  const started=f.start({},automatic);
  await new Promise(resolve=>setImmediate(resolve));
  assert.deepEqual(f.events,[]); assert.deepEqual(f.calls,[]);
  assert.equal(f.lease.ownsProfileLease(preview),true);
  f.lease.releaseProfileLease(preview);
  assert.equal(f.lease.tryAcquireProfileLease(true),0);
  await f.loadStarted.promise;
  assert.deepEqual(f.events,['intent:true']);
  f.load.resolve();f.tun.resolve();await started;
  assert.deepEqual(f.calls,['SetOptionState','Load','StartClash']);
 });
}
test('an automatic subscription check hands off to startup after the repository queue settles',async()=>{
 const f=fixture();
 const updating=f.repo.update({uid:'p'},false,true);
 await f.downloadStarted.promise;
 const connecting=f.start({},true);
 await new Promise(resolve=>setImmediate(resolve));
 assert.deepEqual(f.events,['download']);
 f.download.resolve('old');await updating;
 f.load.resolve();f.tun.resolve();await connecting;
 assert.deepEqual(f.calls,['SetOptionState','Load','StartClash']);
});
test('a timed-out connection cannot take ownership after a late preview release',async()=>{
 const {lease}=fixture();
 const preview=await lease.waitForPreviewReadLease(()=>true);
 const waiting=lease.acquireConnectionLease(5);
 assert.equal(await lease.acquireConnectionLease(),0);
 assert.equal(await waiting,0);
 assert.equal(lease.ownsProfileLease(preview),true);
 lease.releaseProfileLease(preview);
 const next=lease.tryAcquireProfileLease();
 assert.notEqual(next,0);lease.releaseProfileLease(next);
});
test('automatic recovery rechecks intent and network after waiting for preview',async()=>{
 for(const status of [{desired:false},{active:true},{active:null}]) {
  const f=fixture(status);
  const preview=await f.lease.waitForPreviewReadLease(()=>true);
  const connecting=f.start({},true);
  await new Promise(resolve=>setImmediate(resolve));
  f.lease.releaseProfileLease(preview);
  f.load.resolve();f.tun.resolve();await connecting;
  assert.deepEqual(f.calls,[]); assert.deepEqual(f.events,[]);
  assert.notEqual(f.lease.tryAcquireProfileLease(),0);
 }
});
