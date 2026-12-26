import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { stripTypeScriptTypes } from 'node:module';
import test from 'node:test';
const source = readFileSync(new URL('../entry/src/main/ets/service/BackupFormat.ts', import.meta.url), 'utf8');
const api = new Function(stripTypeScriptTypes(source.replace(/\bexport /g, '')) +
  ';return {buildBackupHeader,parseBackupHeader,validBackupPassword,validBackupSettings,validBackupUid,countBackupConflicts,BACKUP_HEADER_SIZE,validBackupProfile,validBackupTimestamp,backupPayloadFits,BACKUP_MAX_PAYLOAD};')();
test('versioned authenticated envelope validates magic, version, salt and length', () => {
 const header = api.buildBackupHeader(new Uint8Array(16), new Uint8Array(12));
 const bytes = new Uint8Array(header.length + 32); bytes.set(header);
 assert.equal(api.parseBackupHeader(bytes).authenticated.length,header.length);
 for (const n of [0,1,4]) { const corrupt = bytes.slice(); corrupt[n] = 99; assert.throws(()=>api.parseBackupHeader(corrupt)); }
 assert.throws(()=>api.parseBackupHeader(header));
 assert.throws(()=>api.buildBackupHeader(new Uint8Array(15),new Uint8Array(12)));
});
test('backup settings validates runtime locale, types and port limits', () => {
 const settings = {language:'zh-CN',theme:'auto',dns:'',mixedPort:7890,mode:'rule',domesticDirect:true};
 assert.equal(api.validBackupSettings(settings),true);
 for (const patch of [{language:'zh_CN'},{mixedPort:0},{mixedPort:65536},{mode:'unexpected'},{domesticDirect:'true'}]) assert.equal(api.validBackupSettings({...settings,...patch}),false);
});
test('password and profile identifiers have strict bounds', () => {
 for(const p of ['', '123456789', ' '.repeat(10), 'x'.repeat(129)]) assert.equal(api.validBackupPassword(p),false);
 assert.equal(api.validBackupPassword('proper-passphrase'),true);
 for(const uid of ['../profile','__proto__','constructor','a/b','']) assert.equal(api.validBackupUid(uid),false);
 assert.equal(api.validBackupUid('profile-123'),true);
 assert.equal(api.countBackupConflicts(['a','b'],['b','c']),1);
});
test('encrypted export and restore has no fetch and no raw plaintext file writes', () => {
 const service = readFileSync(new URL('../entry/src/main/ets/service/BackupService.ets', import.meta.url),'utf8');
 assert.ok(!/http\.create|fetch\(/.test(service));
 assert.match(service,/await sealBackup\(plain, password\)/);
 assert.match(service,/await openBackup\(bytes, password\)/);
 assert.match(service,/await this\.assertOffline\(\)/);
 assert.match(service,/finally \{ endProfileRestore\(\)/);
});

// Run the production crypto adapter with a Node implementation of the documented platform interface.
// This proves wire format/authentication flow, not HarmonyOS device crypto execution.
import { createCipheriv, createDecipheriv, pbkdf2Sync, randomBytes } from 'node:crypto';
const formatCode = stripTypeScriptTypes(source.replace(/\bexport /g,''));
const cryptoSource = readFileSync(new URL('../entry/src/main/ets/service/BackupCrypto.ets',import.meta.url),'utf8')
 .replace(/^import[\s\S]*?from [^;]+;\n/gm,'').replace(/\bexport /g,'');
const framework = {
 createKdf:()=>({generateSecret:async spec=>({data:pbkdf2Sync(spec.password,spec.salt,spec.iterations,spec.keySize,'sha256')})}),
 createSymKeyGenerator:()=>({convertKey:async bytes=>({data:Buffer.from(bytes.data)})}),
 createRandom:()=>({generateRandomSync:size=>({data:new Uint8Array(randomBytes(size))})}),
 CryptoMode:{ENCRYPT_MODE:1,DECRYPT_MODE:2},
 createCipher:()=>{let mode,cipher; return {
  init:async(m,key,params)=>{mode=m; cipher=m===1?createCipheriv('aes-256-gcm',key.data,params.iv.data):createDecipheriv('aes-256-gcm',key.data,params.iv.data);
    cipher.setAAD(params.aad.data); if(m===2)cipher.setAuthTag(params.authTag.data);},
  update:async input=>({data:new Uint8Array(cipher.update(input.data))}),
  doFinal:async()=>({data:new Uint8Array(mode===1?Buffer.concat([cipher.final(),cipher.getAuthTag()]):cipher.final())})
 }; }
};
const nativeUtil={TextEncoder:class{encodeInto(s){return new TextEncoder().encode(s);}}};
function createCryptoApi(canIUse=()=>true, nativeFramework=framework) {
 return new Function('cryptoFramework','util','canIUse',formatCode+'\n'+stripTypeScriptTypes(cryptoSource)+'\nreturn {sealBackup,openBackup};')(nativeFramework,nativeUtil,canIUse);
}
const cryptoApi=createCryptoApi();
test('missing crypto capabilities fail closed before random generation or crypto invocation', async()=>{
 const original=new Uint8Array([1,2,3]);
 const password='strong-test-password';
 const sealed=await cryptoApi.sealBackup(original,password);
 for(const name of ['Kdf','Key.SymKey','Cipher','Rand']){
  const blocked=createCryptoApi(cap=>!cap.endsWith('.'+name),new Proxy(framework,{get(){throw new Error('crypto must not be called');}}));
  await assert.rejects(()=>blocked.sealBackup(original,password),/backup_crypto_unsupported/);
  if(name!=='Rand') await assert.rejects(()=>blocked.openBackup(sealed,password),/backup_auth_failed/);
 }
 // Opening an existing backup does not require a fresh random-number generator.
 const noRandom=createCryptoApi(cap=>!cap.endsWith('.Rand'));
 assert.deepEqual(await noRandom.openBackup(sealed,password),original);
});
test('production crypto roundtrip, wrong password and tampered AAD/cipher/tag fail closed', async()=>{
 const original=new TextEncoder().encode(JSON.stringify({secret:'synthetic-offline-node',list:['a','b']}));
 const sealed=await cryptoApi.sealBackup(original,'strong-test-password');
 assert.ok(!Buffer.from(sealed).includes(Buffer.from('synthetic-offline-node')));
 assert.deepEqual(await cryptoApi.openBackup(sealed,'strong-test-password'),original);
 await assert.rejects(()=>cryptoApi.openBackup(sealed,'wrong-test-password'));
 for(const offset of [5,api.BACKUP_HEADER_SIZE+3,sealed.length-1]){
  const altered=sealed.slice();altered[offset]^=1;
  await assert.rejects(()=>cryptoApi.openBackup(altered,'strong-test-password'));
 }
});
test('production crypto supports payload across multiple streaming chunks', async()=>{
 const original=new Uint8Array(600000).fill(42);
 const encrypted=await cryptoApi.sealBackup(original,'strong-test-password');
 assert.deepEqual(await cryptoApi.openBackup(encrypted,'strong-test-password'),original);
});
const serviceSource=readFileSync(new URL('../entry/src/main/ets/service/BackupService.ets',import.meta.url),'utf8').replace(/^import .*;\n/gm,'').replace(/\bexport /g,'');
function serviceFixture({active=false,desired=false,indexFailure=false,snapshot=null}={}){
 let gate=false,commits=0;
 const values={language:'auto',theme:'auto',dns:'',mixedPort:7890,mode:'',domesticDirect:true};
 const old={...values};
 const prefs={get:async(k,d)=>values[k]??d,put:async(k,v)=>{values[k]=v;},flush:async()=>{}};
 class Repository {async snapshotForBackup(){return snapshot;} async restoreFromBackup(_snapshot,_replace,before){await before();if(indexFailure)throw Error('synthetic-disk-failure');commits++;}}
 const Service=new Function('preferences','ProfileRepository','VpnControlService','VpnSessionStore','isOwnVpnActive','beginProfileRestore','endProfileRestore','awaitWarmUp','resetWarmUp','inspectConfigContentAsync','util',
 formatCode+'\n'+stripTypeScriptTypes(serviceSource)+'\nreturn BackupService;')(
 {getPreferences:async()=>prefs},Repository,{isConnecting:()=>false,waitForProfileRestoreIdle:async()=>{}},class{async read(){return {desired};}},
 async()=>active,()=>{if(gate)return false;gate=true;return true;},()=>{gate=false;},async()=>{},()=>{},async()=>({valid:true}),nativeUtil);
 const service=new Service({});
 const doc={version:1,createdAt:Date.now(),profiles:{current:'p1',entries:[{profile:{uid:'p1',name:'Saved profile',type:'local'},content:'synthetic YAML'}]},
 settings:{language:'en-US',theme:'dark',dns:'1.1.1.1',mixedPort:9999,mode:'global',domesticDirect:false}};
 return{service,doc,values,old,commits:()=>commits,gate:()=>gate};
}
test('production restore rolls back settings if profile index commit fails',async()=>{
 const f=serviceFixture({indexFailure:true});
 await assert.rejects(()=>f.service.restore(f.doc,true));
 assert.deepEqual(f.values,f.old);assert.equal(f.commits(),0);assert.equal(f.gate(),false);
});
test('production restore blocks unknown/active VPN and persistent connection intent',async()=>{
 for(const options of [{active:true},{active:null},{desired:true}]){
  const f=serviceFixture(options);
  await assert.rejects(()=>f.service.restore(f.doc,true));
  assert.deepEqual(f.values,f.old);assert.equal(f.commits(),0);assert.equal(f.gate(),false);
 }
});
test('production merge preserves settings and replacement restores settings without VPN connect',async()=>{
 const merge=serviceFixture();await merge.service.restore(merge.doc,false);
 assert.deepEqual(merge.values,merge.old);assert.equal(merge.commits(),1);
 const replace=serviceFixture();await replace.service.restore(replace.doc,true);
 assert.deepEqual(replace.values,replace.doc.settings);assert.equal(replace.commits(),1);assert.equal(replace.gate(),false);
});

test('profile metadata rejects invalid optional fields and dangerous map keys',()=>{
 const good={uid:'saved-1',name:'A',type:'remote',url:'HTTPS://example.invalid/config',updated:0,
   desc:'memo',proxySelected:{group:'node'},extra:{upload:0,download:1,total:100,expire:0}};
 assert.equal(api.validBackupProfile(good),true);
 const invalid=[{updated:'yesterday'},{updated:-1},{updated:Infinity},{desc:{}},{desc:'x'.repeat(501)},
  {name:''},{name:'x'.repeat(81)},{type:'script'},{url:'ftp://example.invalid/x'},
  {url:'https://example.invalid/\nconfig'},{autoUpdate:'true'},{lastCheckAt:NaN},{lastCheckResult:'bogus'},
  {proxySelected:[]},{proxySelected:{group:42}},{proxySelected:{group:'x'.repeat(513)}},
  {proxySelected:JSON.parse('{"__proto__":"node"}')},
  {extra:{upload:-1,download:1,total:100,expire:0}},
  {extra:{upload:0,download:1,total:100,expire:'forever'}},
  {extra:{upload:0,download:1,total:Number.MAX_SAFE_INTEGER+1,expire:0}}];
 for(const patch of invalid)assert.equal(api.validBackupProfile({...good,...patch}),false,JSON.stringify(patch));
 assert.equal(api.validBackupProfile(JSON.parse('{"uid":"ok","name":"A","type":"local","constructor":{}}')),false);
});
test('the payload limit is final UTF8 JSON bytes including escaped content and metadata',()=>{
 const limit=api.BACKUP_MAX_PAYLOAD;
 assert.equal(api.backupPayloadFits(limit),true);
 assert.equal(api.backupPayloadFits(limit+1),false);
 assert.equal(api.backupPayloadFits(0),false);
 assert.equal(api.backupPayloadFits(NaN),false);
 assert.equal(api.backupPayloadFits(1.5),false);
 const escaped=new TextEncoder().encode(JSON.stringify({content:'"'.repeat(limit/2)}));
 assert.ok(escaped.byteLength>limit);assert.equal(api.backupPayloadFits(escaped.byteLength),false);
 const unicode=new TextEncoder().encode(JSON.stringify({content:'中'.repeat(10)}));
 assert.ok(unicode.byteLength>JSON.stringify({content:'中'.repeat(10)}).length);
});
test('production restore rejects bad metadata before opening the offline gate or touching settings',async()=>{
 for(const patch of [{updated:'broken'},{desc:[]},{proxySelected:{group:42}},
  {extra:{upload:0,download:-1,total:10,expire:0}}]){
  const f=serviceFixture();Object.assign(f.doc.profiles.entries[0].profile,patch);
  await assert.rejects(()=>f.service.restore(f.doc,true));
  assert.equal(f.gate(),false);assert.equal(f.commits(),0);assert.deepEqual(f.values,f.old);
 }
});

test('production export rejects escaped JSON over limit before encryption or any settings writes',async()=>{
 const content='"'.repeat(9*1024*1024);
 const snapshot={current:'p1',entries:[{profile:{uid:'p1',name:'Saved',type:'local'},content},
   {profile:{uid:'p2',name:'Other',type:'local'},content}]};
 const f=serviceFixture({snapshot});
 await assert.rejects(()=>f.service.exportBytes('strong-test-password'),/backup_too_large/);
 assert.deepEqual(f.values,f.old);assert.equal(f.commits(),0);
});
test('encryption rejects oversized final bytes without invoking native cipher',async()=>{
 await assert.rejects(()=>cryptoApi.sealBackup(new Uint8Array(api.BACKUP_MAX_PAYLOAD+1),'strong-test-password'),/backup_too_large/);
});
