import assert from 'node:assert/strict';
import { createHash } from 'node:crypto';
import { readFileSync } from 'node:fs';
import { stripTypeScriptTypes } from 'node:module';
import test from 'node:test';

const source = readFileSync(new URL('../entry/src/main/ets/service/ProfileCache.ets', import.meta.url), 'utf8');
const script = stripTypeScriptTypes(source.replace(/^import .*;$/gm, '').replace(/\bexport /g, ''));
const context = {filesDir: '/files', cacheDir: '/cache'};
const yaml = '{"mode":"rule","proxies":[{"name":"新加坡","password":"fixture"}]}';

function fixture() {
  const files = new Map([['/files/profiles/index.json','{"current":"A"}'], ['/files/profiles/A.yaml',yaml]]);
  const io = {
    OpenMode: {}, stat: async p => ({ size: Buffer.byteLength(files.get(p)) }),
    readText: async p => files.get(p), open: async p => ({fd:p}), close: async () => {},
    write: async (p,b) => { files.set(p,Buffer.from(b).toString()); return b.byteLength; },
    rename: async (from,to) => { files.set(to,files.get(from)); files.delete(from); },
    unlink: async p => files.delete(p)
  };
  const crypto = {createMd(algorithm) {
    const hash = createHash(algorithm);
    return {update: async b => hash.update(b.data), digest: async () => ({data:hash.digest()})};
  }};
  const util = {
    TextEncoder: class {encodeInto(s) {return new TextEncoder().encode(s);}},
    Base64Helper: class {encodeToStringSync(b) {return b.toString('base64');}}
  };
  let calls = 0;
  const load = new Function('fileIo','cryptoFramework','util','parseConfigContentAsync','canIUse',
    script + '\nreturn {parseProfileCached,readProxyDisplay,saveProxyDisplay,clearProfileCache,flush:()=>displayWrites}');
  const api = load(io,crypto,util,async body => {calls++; return JSON.parse(body);},()=>true);
  return {...api, io, files, crypto, calls:()=>calls,
    parse:(text=yaml,id='A')=>api.parseProfileCached(context.cacheDir,id,text)};
}

test('parsed profile is pristine across mode switches, content changes and rollback invalidate it',async()=>{
  const f=fixture();
  const cold=await f.parse();
  assert.equal(cold.hit,false);
  cold.config.mode='global';
  cold.config.proxies[0].name='modified';
  const warm=await f.parse();
  assert.equal(warm.hit,true);
  assert.deepEqual(warm.config,JSON.parse(yaml));
  assert.equal(f.calls(),1);
  const changed=yaml.replace('新加坡','香港');
  assert.equal((await f.parse(changed)).config.proxies[0].name,'香港');
  assert.equal((await f.parse()).hit,false);
  assert.equal((await f.parse(yaml,'B')).hit,false);
  await assert.rejects(f.parse('invalid'));
});

test('cache corruption, unavailable storage and unavailable hash never block the original parser',async()=>{
  const f=fixture();
  await f.parse();
  const path='/cache/profile-parsed.cache';
  f.files.set(path,f.files.get(path).replace('rule','fake'));
  assert.equal((await f.parse()).config.mode,'rule');
  f.files.set(path,'truncated');
  f.io.write=async()=>0;
  assert.equal((await f.parse()).hit,false);
  assert.equal(f.files.has(path+'.tmp'),false);
  f.crypto.createMd=()=>{throw Error('unavailable');};
  assert.equal((await f.parse()).key,'');
  assert.equal(f.calls(),4);
});

test('display cache uses the active profile and exact content, preserves last write, clears both layers',async()=>{
  const f=fixture();
  const {key}=await f.parse();
  f.saveProxyDisplay('/cache',key,'first');
  f.saveProxyDisplay('/cache',key,'last');
  await f.flush();
  assert.equal(await f.readProxyDisplay(context),'last');
  f.files.set('/files/profiles/A.yaml',yaml+' ');
  assert.equal(await f.readProxyDisplay(context),'');
  f.files.set('/files/profiles/B.yaml',yaml);
  f.files.set('/files/profiles/index.json','{"current":"B"}');
  assert.equal(await f.readProxyDisplay(context),'');
  await f.clearProfileCache('/cache');
  assert.equal([...f.files.keys()].some(k=>k.startsWith('/cache/')),false);
});
