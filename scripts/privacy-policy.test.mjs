import { test } from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { stripTypeScriptTypes } from 'node:module';
const ets = new URL('../entry/src/main/ets/', import.meta.url);
const read = p => readFileSync(new URL(p, ets), 'utf8');

async function harness(initial = 0, fail = false, readFail = false) {
  let value = initial, persisted = initial, writes = 0;
  const code = read('common/FirstLaunchPrivacy.ets').replace(/^import .*;$/gm, '');
  const source = `
let value = ${initial}, persisted = ${initial}, writes = 0;
const store = { getSync() { if (${readFail}) throw Error('read'); return value; },
 async put(k,v) { value=v; writes++; },
 async flush() { if (${fail}) throw Error('flush'); persisted=value; } };
const preferences = { getPreferencesSync() { return store; }, async getPreferences() { return store; },
 removePreferencesFromCacheSync() { value=persisted; } };
${stripTypeScriptTypes(code, { mode: 'strip' })}
export const inspect = () => ({ value, persisted, writes });
`;
  return import('data:text/javascript;base64,' + Buffer.from(source).toString('base64'));
}

test('fresh install and stale version remain gated; reading failure is fail-closed', async () => {
  for (const n of [0, 2]) assert.equal((await harness(n)).hasAcceptedPrivacy({}), false);
  assert.equal((await harness(1, false, true)).hasAcceptedPrivacy({}), false);
});
test('explicit accept persists current version; re-open is authorized', async () => {
  const h = await harness();
  assert.equal(h.hasAcceptedPrivacy({}), false);
  await h.acceptPrivacy({});
  assert.deepEqual(h.inspect(), { value: 1, persisted: 1, writes: 1 });
  assert.equal(h.hasAcceptedPrivacy({}), true);
});
test('flush rejection leaves the gate closed and can retry', async () => {
  const h = await harness(0, true);
  await assert.rejects(h.acceptPrivacy({}));
  assert.equal(h.hasAcceptedPrivacy({}), false);
  assert.equal(h.inspect().persisted, 0);
});
test('entry chooses consent before mounting Index; complete policy is reused and decline has no route', () => {
  const a = read('entryability/EntryAbility.ets'), v = read('components/PrivacyPolicyView.ets');
  assert.match(a, /loadContent\((?:this\.privacyAccepted|hasAcceptedPrivacy\(this\.context\)) \? \(this\.desktopDesignPreview \? 'pages\/DesktopShell' : 'pages\/Index'\) : 'pages\/PrivacyConsent'/);
  assert.match(read('pages/PrivacyConsent.ets'), /PrivacyPolicyView\(\{ consent: true \}\)/);
  assert.match(read('pages/PrivacyPolicy.ets'), /PrivacyPolicyView\(\{ consent: false \}\)/);
  assert.ok(v.indexOf('await acceptPrivacy(context)') < v.indexOf('if (!hasAcceptedPrivacy(context))'));
  assert.ok(v.indexOf('if (!hasAcceptedPrivacy(context))') < v.indexOf('await router.replaceUrl'));
  assert.match(v, /this\.declined = true; this\.failed = false/);
  assert.equal((v.match(/router\.replaceUrl\(/g)||[]).length, 1);
  assert.match(v, /app.string.privacy_policy_body/);
});

test('VPN startup, subscriptions and widget call are gated', () => {
  const a = read('entryability/EntryAbility.ets');
  assert.match(a,/if \(!this\.privacyAccepted \|\| this\.privacyBusinessStarted\) return/);
  assert.match(a,/if \(this\.privacyAccepted\) subscriptionAutoCheck\.resume/);
  assert.match(a,/if \(!this\.privacyAccepted \|\| !hasAcceptedPrivacy\(this\.context\)\) return/);
  assert.match(read('entryability/ClashFormAbility.ets'), /if \(!hasAcceptedPrivacy\(this\.context\)\) return/);
});

test('default system scanner uses camera/album safely without app CAMERA or full-media access', () => {
  const manifest = readFileSync(new URL('../entry/src/main/module.json5', import.meta.url), 'utf8');
  const page = read('pages/ConfigurationPage.ets');
  assert.doesNotMatch(manifest, /ohos\.permission\.(CAMERA|READ_IMAGEVIDEO|WRITE_IMAGEVIDEO)/);
  assert.doesNotMatch(page, /requestPermissionsFromUser|abilityAccessCtrl|ohos\.permission\.CAMERA/);
  assert.match(page, /enableAlbum:\s*true/);
  assert.match(page, /scanBarcode\.startScanForResult\(ctx, options\)/);
  assert.match(page, /result\.originalValue/);
  for (const lang of ['base', 'zh_CN', 'en_US']) {
    const resource = JSON.parse(readFileSync(new URL('../entry/src/main/resources/'+lang+'/element/string.json', import.meta.url), 'utf8'));
    assert.ok(!resource.string.some(s => ['perm_camera_reason','config_camera_required'].includes(s.name)));
    const policy=resource.string.find(s=>s.name==='privacy_policy_body').value;
    if (lang==='en_US') {
      assert.match(policy, /Images or video \(QR code recognition\)/);
      assert.match(policy, /receives only the decoded text/);
      assert.match(policy, /does not separately request camera permission or full album access/);
      assert.match(policy, /only after you confirm the import/);
    } else {
      assert.match(policy, /图片或视频（二维码识别）/);
      assert.match(policy, /仅接收解码后的文本/);
      assert.match(policy, /不单独申请相机权限或全相册访问权限/);
      assert.match(policy, /你确认导入后才/);
    }
  }
});

function mockDefaultScan({api26=true, supported=true, capability=true, text='https://example.invalid/sub', rejects=false}={}) {
  const page = read('pages/ConfigurationPage.ets');
  const src = page.slice(page.indexOf('  async scanQR()'), page.indexOf('  /** 从链接导入')).trim().replace('async scanQR()', 'async function scanQR()');
  const calls = [], toasts = [];
  const ctx = {};
  const scanCore = { ScanType:{QR_CODE:1}, isDefaultScanSupported(){calls.push('query'); return supported} };
  const scanBarcode = {async startScanForResult(actual, opts){
    assert.equal(actual,ctx);
    assert.deepEqual(opts,{scanTypes:[1],enableMultiMode:true,enableAlbum:true});
    calls.push('scan');
    if(rejects) throw Error('cancelled');
    return {originalValue:text, privateImageData:'must not be used'};
  }};
  const run=new Function('canIUse','deviceInfo','scanCore','scanBarcode','I18n',
      stripTypeScriptTypes(src)+';return scanQR;')(
      ()=>capability,{apiAvailable:()=>api26},scanCore,scanBarcode,{t:key=>key});
  const pageMock = {urlInput:'original',getUIContext:()=>({getHostContext:()=>ctx}),parseScanResult(value){
    calls.push('decoded');
    return value.startsWith('https://')?value:'';
  },toast:key=>toasts.push(key)};
  return {run:()=>run.call(pageMock),page:pageMock,calls,toasts};
}
test('API 26 invokes authorized system scanner and reads only decoded text; API 23 does not call new capability API', async () => {
  for(const api26 of [true,false]) {
    const h=mockDefaultScan({api26});
    await h.run();
    assert.deepEqual(h.calls,api26?['query','scan','decoded']:['scan','decoded']);
    assert.equal(h.page.urlInput,'https://example.invalid/sub');
    assert.deepEqual(h.toasts,['config_scan_recognized']);
  }
});
test('unsupported or cancelled scan never imports or overwrites existing input', async()=>{
  const unsupported=mockDefaultScan({supported:false});
  await unsupported.run();
  assert.deepEqual(unsupported.calls,['query']);
  assert.equal(unsupported.page.urlInput,'original');
  const noCapability=mockDefaultScan({capability:false});
  await noCapability.run();
  assert.deepEqual(noCapability.calls,[]);
  const cancelled=mockDefaultScan({rejects:true});
  await cancelled.run();
  assert.deepEqual(cancelled.calls,['query','scan']);
  assert.equal(cancelled.page.urlInput,'original');
  const invalid=mockDefaultScan({text:'not a configuration'});
  await invalid.run();
  assert.equal(invalid.page.urlInput,'original');
  assert.deepEqual(invalid.toasts,['config_scan_invalid']);
});
