import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { stripTypeScriptTypes } from 'node:module';
import test from 'node:test';
const root = new URL('../entry/src/main/ets/', import.meta.url);
const read = name => readFileSync(new URL(name, root), 'utf8');
const plain = s => stripTypeScriptTypes(s.replace(/^import[\s\S]*?;\n/gm, '').replace(/\bexport /g, ''));
const load = (file, names, bindings={}) => new Function(...Object.keys(bindings), plain(read(file)) + ';return {' + names + '}')(...Object.values(bindings));
class ProfileOperationQueue { async run(op) { return op(); } }
const I18n = {t: key=>key};
function repoHarness({reloadFail=false,indexFail=false,writeFail=false,rollbackFail=false,dropIndexWrite=false,mixedPort=7890}={}) {
  const paths = new Map([['/fixture/profiles/a.yaml','old']]);
  const original = {uid:'a',type:'local',name:'Old',updated:1};
  let state = {current:'a',profiles:[{...original}]};
  let saved = structuredClone(state), reloads = 0, writes = 0, indexes = 0;
  const sanitizePorts = [], validatedDrafts = [];
  const fileIo = {async readText(path){if(!paths.has(path)) throw Error('missing');return paths.get(path);},async mkdir(){}};
  const {ProfileRepository} = load('service/ProfileRepository.ets', 'ProfileRepository', {
    ProfileOperationQueue,I18n,ProfileType:{Local:'local',Remote:'remote'},fileIo,
    isProfileRestoreInProgress:()=>false,tryAcquireProfileLease:()=>1,ownsProfileLease:()=>true,releaseProfileLease:()=>{},
    parseConfigContentAsync:async text=>({proxies:[],rules:[text]}),
    sanitizeSubscriptionConfig:(parsed,port)=>{sanitizePorts.push(port);parsed['mixed-port']=port;},
    applyDesktopRuleOverride:()=>{},applyDesktopConfigOverride:()=>{},validDesktopConfigOverride:()=>true,inspectIndexContent:()=>({valid:true}),loadDesktopDraftRules:async()=>{},
    validDesktopRuleOverride:()=>true,
    validateDesktopDraft:async(_context,raw)=>{validatedDrafts.push(raw);},resetWarmUp:()=>{},recordRetiredTrafficProfiles:()=>[],
    loadDesktopDraftMixedPort:async()=>mixedPort,
    ensureCoreProfile:async()=>{reloads++;if(reloadFail && reloads===1 || rollbackFail && reloads>1) throw Error('reload fail');}
  });
  const repo = new ProfileRepository({filesDir:'/fixture'});
  repo.listInternal = async()=>state;
  repo.assertRescueOffline = async()=>{};
  repo.validateConfigContent = async text=>{if(text==='invalid') throw Error('invalid');};
  repo.exists = async path=>paths.has(path);
  repo.newUid = ()=>'transaction';
  repo.writeText = async (path,text)=>{paths.set(path,text);};
  repo.writeProfileContent = async (uid,text)=>{writes++; paths.set('/fixture/profiles/'+uid+'.yaml',text); if(writeFail && writes===1 || rollbackFail && writes>1) throw Error('write fail');};
  repo.saveIndex = async next=>{indexes++;if(indexFail && indexes===1)throw Error('index fail');if(dropIndexWrite && indexes===1)return;saved=structuredClone(next);};
  repo.readTextIfExists = async()=>JSON.stringify(saved);
  repo.clearCommittedSnapshot = async()=>{paths.delete('/fixture/profiles/a.yaml.last-good');};
  repo.removeQuietly = async path=>{paths.delete(path);};
  return {repo, paths, state, original,saved:()=>saved,reloads:()=>reloads,writes:()=>writes,sanitizePorts,validatedDrafts};
}
test('local source edit validates, reloads current preview and preserves identity/overrides',async()=>{
  const h=repoHarness();h.state.profiles[0].desktopRuleOverride=['MATCH,DIRECT'];let offlineChecks=0;
  const result=await h.repo.updateDesktopLocal('a','New','new','old',async()=>{offlineChecks++;});
  assert.equal(result.uid,'a');assert.equal(result.name,'New');assert.deepEqual(result.desktopRuleOverride,['MATCH,DIRECT']);
  assert.equal(h.paths.get('/fixture/profiles/a.yaml'),'new');assert.equal(h.reloads(),1);assert.equal(offlineChecks,2);
  assert.equal(h.saved().current,'a');assert.equal(h.paths.has('/fixture/profiles/a.yaml.last-good'),false);
});
test('stale, remote, invalid and non-offline source edits never touch source',async()=>{
  for (const kind of ['stale','remote','invalid','online']) {
    const h=repoHarness();if(kind==='remote')h.state.profiles[0].type='remote';
    await assert.rejects(h.repo.updateDesktopLocal('a','New',kind==='invalid'?'invalid':'new',kind==='stale'?'stale':'old',async()=>{if(kind==='online')throw Error('offline');}));
    assert.equal(h.paths.get('/fixture/profiles/a.yaml'),'old');assert.equal(h.writes(),0);assert.equal(h.reloads(),0);
  }
});
test('file/index/core failures restore original bytes and metadata',async()=>{
  for (const options of [{writeFail:true},{indexFail:true},{reloadFail:true}]) {
    const h=repoHarness(options);
    await assert.rejects(h.repo.updateDesktopLocal('a','New','new','old',async()=>{}),/RESTORED/);
    assert.equal(h.paths.get('/fixture/profiles/a.yaml'),'old');assert.equal(h.saved().profiles[0].name,'Old');
    assert.equal(h.paths.has('/fixture/profiles/a.yaml.last-good'),false);
  }
});
test('unconfirmed runtime rollback retains safety snapshot and explicit failure',async()=>{
  const h=repoHarness({reloadFail:true,rollbackFail:true});
  await assert.rejects(h.repo.updateDesktopLocal('a','New','new','old',async()=>{}),/ROLLBACK_FAILED/);
  assert.equal(h.paths.get('/fixture/profiles/a.yaml.last-good'),'old');
});
test('safe current deletion supports empty repository but fails closed on offline guard',async()=>{
  const h=repoHarness();let deleted=false;
  h.repo.deleteInternal=async()=>{deleted=true;h.state.current='';h.state.profiles=[];};
  await assert.rejects(h.repo.deleteDesktop(h.original,async()=>{throw Error('local listener running');}));assert.equal(deleted,false);
  await h.repo.deleteDesktop(h.original,async()=>{});assert.equal(deleted,true);assert.equal(h.state.current,'');
});
const rules=load('utils/DesktopRuleEditor.ts','buildDesktopRule,parseDesktopEditableRule,splitDesktopRules,replaceDesktopRule,moveDesktopRule');
test('structured rules validate target and port, edit, search-source order and move without losing advanced lines',()=>{
  assert.equal(rules.buildDesktopRule('DOMAIN-SUFFIX',' example.com ','Route',['DIRECT','Route']),'DOMAIN-SUFFIX,example.com,Route');
  assert.equal(rules.buildDesktopRule('MATCH','','DIRECT',['DIRECT']),'MATCH,DIRECT');
  for(const [type,value,target] of [['DOMAIN','x','Missing'],['DST-PORT','65536','DIRECT'],['DST-PORT','90-80','DIRECT'],['DOMAIN','a,b','DIRECT']])assert.throws(()=>rules.buildDesktopRule(type,value,target,['DIRECT']));
  const lines=rules.splitDesktopRules('DOMAIN,a,DIRECT\n\nAND,((NETWORK,TCP)),DIRECT\nMATCH,DIRECT');
  assert.equal(rules.parseDesktopEditableRule(lines[1]),undefined);
  assert.deepEqual(rules.moveDesktopRule(lines,0,1),[lines[1],lines[0],lines[2]]);
  assert.throws(()=>rules.replaceDesktopRule(lines,-1,lines[0]),/DUPLICATE/);
  assert.equal(rules.replaceDesktopRule(lines,0,'DOMAIN,b,DIRECT')[0],'DOMAIN,b,DIRECT');
});
function draftHarness(){
  const files=new Map(),handles=new Map();let next=1;let failRename=false;
  const fileIo={OpenMode:{CREATE:1,WRITE_ONLY:2,TRUNC:4},async access(p){return files.has(p);},async mkdir(p){files.set(p,'');},async stat(p){return {size:Buffer.byteLength(files.get(p))};},async readText(p){return files.get(p);},async open(p){const fd=next++;handles.set(fd,p);return{fd};},async write(fd,text){files.set(handles.get(fd),text);},async fsync(){},async close(){},async rename(a,b){if(failRename)throw Error('storage');files.set(b,files.get(a));files.delete(a);},async unlink(p){files.delete(p);}};
  const {DesktopConfigDraftStore}=load('desktop/DesktopConfigDraft.ets','DesktopConfigDraftStore',{fileIo,ProfileOperationQueue,util:{TextEncoder:class{encodeInto(s){return Buffer.from(s);}}}});
  return {store:new DesktopConfigDraftStore({filesDir:'/fixture'}),files,setFail:()=>{failRename=true;}};
}
test('drafts survive new service instance, validate identity, and failed replacement preserves saved draft',async()=>{
  const h=draftHarness();const value={schema:1,uid:'a',name:'A',body:'private-yaml',baseline:'old',savedAt:1};
  await h.store.write('source-a',value);assert.deepEqual(await h.store.read('source-a'),value);
  await assert.rejects(h.store.write('../index',{...value}),/KEY_INVALID/);
  await assert.rejects(h.store.write('source-other',value),/INVALID/);
  h.setFail();await assert.rejects(h.store.write('source-a',{...value,body:'new'}));assert.equal((await h.store.read('source-a')).body,'private-yaml');
  await h.store.remove('source-a');assert.equal(await h.store.read('source-a'),undefined);
});
const preview=load('utils/DesktopConfigPreview.ts','redactDesktopConfig,desktopConfigDiff');
test('effective previews redact nested credentials/URLs and compare safety/runtime changes',()=>{
  const source={proxies:[{name:'node',server:'secret.example.invalid',uuid:'secret-id',password:'secret-password'}],
    'proxy-providers':{sub:{url:'https://private.invalid/token'}},mode:'rule'};
  const redacted=preview.redactDesktopConfig(source);
  const text=JSON.stringify(redacted);
  for(const secret of ['secret.example.invalid','secret-id','secret-password','https://private.invalid/token'])assert.equal(text.includes(secret),false);
  assert.equal(source.proxies[0].uuid,'secret-id');
  const diff=preview.desktopConfigDiff(redacted,{...redacted,mode:'global','allow-lan':false});
  assert.match(diff,/\[mode\]/);assert.match(diff,/\[allow-lan\]/);assert.equal(diff.includes('secret-password'),false);
});
test('configuration page uses real read-only previews, separate applied snapshot and refreshes metadata without replacing draft',()=>{
  const page=read('desktop/ConfigPage.ets');
  assert.match(page,/previewDesktopProfile\(this.context, profile.uid\)/);
  assert.match(page,/queryDesktopAppliedProfile\(this.context\)/);
  assert.match(page,/@StorageProp\('ClashH.profileChangeEpoch'\)/);
  assert.match(page,/updateDesktopLocal\(sourceUid/);assert.match(page,/deleteDesktop\(latest/);
  assert.doesNotMatch(page,/if \(profile.uid === this.currentUid\) return L\(this.lang, '当前配置不可删除/);
});
const configOverride=load('utils/DesktopConfigOverride.ts','validDesktopConfigOverride,applyDesktopConfigOverride');
test('per-profile override whitelist allows only actual native log-level/unified-delay fields',()=>{
  assert.equal(configOverride.validDesktopConfigOverride(undefined),true);
  assert.equal(configOverride.validDesktopConfigOverride({'log-level':'debug','unified-delay':true}),true);
  for(const value of [null,[],{'log-level':'all'},{'unified-delay':'true'},{ipv6:true},{'mixed-port':8890},{listeners:[]},{'allow-lan':true},{__proto__:null,constructor:'bad'}])assert.equal(configOverride.validDesktopConfigOverride(value),false);
  const source={mode:'rule','mixed-port':7890};
  configOverride.applyDesktopConfigOverride(source,{'log-level':'warning','unified-delay':false});
  assert.deepEqual(source,{mode:'rule','mixed-port':7890,'log-level':'warning','unified-delay':false});
});
test('per-profile settings transaction preserves source and independent rule metadata',async()=>{
  const h=repoHarness();h.state.profiles[0].desktopRuleOverride=['MATCH,DIRECT'];
  await h.repo.applyDesktopConfigOverrides('a',{'log-level':'debug','unified-delay':true});
  assert.equal(h.paths.get('/fixture/profiles/a.yaml'),'old');
  assert.deepEqual(h.saved().profiles[0].desktopConfigOverride,{'log-level':'debug','unified-delay':true});
  assert.deepEqual(h.saved().profiles[0].desktopRuleOverride,['MATCH,DIRECT']);
});

test('independent parameter apply only returns success after primary readback and detects dropped write', async()=>{
  const h=repoHarness();
  const persisted=await h.repo.applyDesktopConfigOverrides('a',{'log-level':'info','unified-delay':false});
  assert.deepEqual(persisted.desktopConfigOverride,{'log-level':'info','unified-delay':false});
  const dropped=repoHarness({dropIndexWrite:true});
  await assert.rejects(dropped.repo.applyDesktopConfigOverrides('a',{'log-level':'info'}),/FAILED_RESTORED/);
  assert.equal(dropped.saved().profiles[0].desktopConfigOverride,undefined);
});
test('configuration panel reopens latest selected profile rather than captured by-value builder parameter',()=>{
  const page=read('desktop/ConfigPage.ets');
  assert.match(page,/@Builder private parameterDraftPanel\(\)/);
  assert.match(page,/private openParameterDraft\(\): void \{\s*const profile = this.selectedProfile\(\)/);
  assert.match(page,/const persisted = await this.repo\(\).applyDesktopConfigOverrides/);
  assert.match(page,/this.profiles = this.profiles.map\(\(profile: Profile\): Profile => profile.uid === uid \? persisted : profile\)/);
});
test('every desktop draft validation path sanitizes with the configured mixed-port before kernel validation',async()=>{
  for (const entrypoint of ['update','create','check','rules','override']) {
    const h=repoHarness({mixedPort:2080});
    if(entrypoint==='update') await h.repo.updateDesktopLocal('a','New','new','old',async()=>{});
    if(entrypoint==='create') await h.repo.createDesktopLocal('New','new');
    if(entrypoint==='check') await h.repo.checkDesktopContent('new');
    if(entrypoint==='rules') await h.repo.applyDesktopRules('a',['MATCH,DIRECT']);
    if(entrypoint==='override') await h.repo.applyDesktopConfigOverrides('a',{'log-level':'debug'});
    assert.deepEqual(h.sanitizePorts,[2080],entrypoint+' must pass the configured port to sanitizer');
    assert.equal(JSON.parse(h.validatedDrafts[0])['mixed-port'],2080,entrypoint+' must validate the sanitized object');
  }
});

test('default source/applied/diff previews conceal Hysteria, WireGuard and arbitrary provider headers',()=>{
  const fixture={proxies:[{type:'hysteria',auth_str:'SYNTHETIC_AUTH'},
    {type:'wireguard','pre-shared-key':'SYNTHETIC_PSK',privateKey:'SYNTHETIC_PRIVATE'}],
    'proxy-providers':{example:{headers:{'X-API-Key':'SYNTHETIC_KEY','Custom-Header':'SYNTHETIC_CUSTOM'}}},
    unknown:'https://fake:synthetic@example.invalid/path'};
  const text=JSON.stringify(preview.redactDesktopConfig(fixture));
  for(const secret of ['SYNTHETIC_AUTH','SYNTHETIC_PSK','SYNTHETIC_PRIVATE','SYNTHETIC_KEY','SYNTHETIC_CUSTOM','fake:synthetic'])
    assert.ok(!text.includes(secret),secret);
  const diff=preview.desktopConfigDiff(preview.redactDesktopConfig(fixture),{mode:'rule'});
  assert.doesNotMatch(diff,/SYNTHETIC_|fake:synthetic/);
});
test('hiding preview revokes disclosure and changing selection while dialog is open cannot reveal new config',async()=>{
  const src=read('desktop/ConfigPage.ets');
  const clear=src.slice(src.indexOf('  private clearPreview()'),src.indexOf('  private previewShown('));
  const reveal=src.slice(src.indexOf('  private async revealPreview('),src.indexOf('  private async openYamlPreview('));
  const cls=new Function('L',stripTypeScriptTypes('class Harness {'+clear+reveal+'}')+';return Harness;')((_lang,zh)=>zh);
  const h=new cls(); Object.assign(h,{previewReveal:true,previewEpoch:1,selectedUid:'a',pageAlive:true,previewText:'RAW'});
  h.clearPreview();assert.equal(h.previewReveal,false);assert.equal(h.previewText,'');
  let resolve;h.canOperate=()=>true;h.confirmAction=()=>new Promise(r=>{resolve=r;});
  let calls=0;h.openYamlPreview=async()=>{calls++;};
  const pending=h.revealPreview('source');h.clearPreview();h.selectedUid='b';resolve(true);await pending;
  assert.equal(calls,0);assert.equal(h.previewReveal,false);
});
