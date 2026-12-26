import assert from 'node:assert/strict';
import { readFileSync, existsSync } from 'node:fs';
import { stripTypeScriptTypes } from 'node:module';
import test from 'node:test';
const root = new URL('../entry/src/main/ets/', import.meta.url);
const read = path => readFileSync(new URL(path, root), 'utf8');
function method(source, name) {
  const match = source.match(new RegExp('  (?:private )?(?:async )?' + name + '\\([^\\n]*'));
  assert.ok(match, name);
  const begin = source.indexOf('{', match.index);
  let depth = 1;
  let end = begin + 1;
  // Production methods below contain no brace-bearing strings or templates except render keys.
  while (depth > 0 && end < source.length) {
    if (source[end] === '{') depth++;
    if (source[end] === '}') depth--;
    end++;
  }
  return source.slice(match.index, end);
}
const settings = read('pages/SettingsPage.ets');
const backup = read('pages/BackupPage.ets');
// The production constant must be passed into extraction rather than inventing a different save key.
const keyLanguage = settings.match(/const KEY_LANGUAGE = '([^']+)'/)[1];
function makeLanguagePage({index=2, saved=true, throws=false} = {}) {
  const writes = [], preferred = [], toasts = [], runtime = [], storage = [];
  const Fixture = new Function('showClashDialog','I18n','i18n','SETTINGS_MODAL_TINT','$r','KEY_LANGUAGE','AppStorage',
    stripTypeScriptTypes('class Fixture {' + method(settings,'chooseLanguage') + '}') + ';return Fixture;')(
      async () => ({index}), {t:key => key}, {System:{setAppPreferredLanguage:value => { if(throws) throw Error('system'); preferred.push(value); },getSystemLanguage:()=> 'en-US'}},null,x=>x,keyLanguage,{setOrCreate:(k,v)=>storage.push([k,v])});
  const page = new Fixture();
  Object.assign(page,{language:'zh-CN',pageText:k=>k,refreshPageCopy:()=>{},getUIContext:()=>({getHostContext:()=>({getApplicationContext:()=>({setLanguage:value=>runtime.push(value)})})}),toast:message=>toasts.push(message),saveKey:async(key,value)=>{writes.push([key,value]);return saved;}});
  page.pickLanguage = () => page.chooseLanguage(index);
  return {page,writes,preferred,toasts,runtime,storage};
}
test('language selection persists and applies valid choice without navigation or cached success toast', async () => {
  const f=makeLanguagePage(); await f.page.pickLanguage();
  assert.equal(f.page.language,'en-US'); assert.deepEqual(f.writes,[['language','en-US']]);
  assert.deepEqual(f.preferred,['en-US']); assert.deepEqual(f.runtime,['en-US']); assert.deepEqual(f.storage,[['ClashH.runtimeFollowLocale','']]);
});
test('follow-system does not unconditionally show a restart message', async () => {
  const f=makeLanguagePage({index:0}); await f.page.pickLanguage();
  assert.equal(f.page.language,'auto'); assert.deepEqual(f.preferred,['default']);
  assert.deepEqual(f.toasts,[]); assert.deepEqual(f.runtime,['en-US']); assert.deepEqual(f.storage,[['ClashH.runtimeFollowLocale','en-US']]);
});
test('language cancelled choice or failed preference save never switches current language', async () => {
  const cancelled=makeLanguagePage({index:-1}); await cancelled.page.pickLanguage();
  assert.deepEqual(cancelled.writes,[]); assert.deepEqual(cancelled.preferred,[]);
  const failed=makeLanguagePage({saved:false}); await failed.page.pickLanguage();
  assert.equal(failed.page.language,'zh-CN'); assert.deepEqual(failed.preferred,[]);
});
test('system language failure restores persisted selection without changing displayed preference', async () => {
  const f=makeLanguagePage({throws:true}); await f.page.pickLanguage();
  assert.deepEqual(f.writes,[['language','en-US'],['language','zh-CN']]); assert.equal(f.page.language,'zh-CN');
});
test('actual configuration callback rebinds the service resource manager', () => {
  const source=read('entryability/EntryAbility.ets'); const events=[]; const values=new Map([['ClashH.localeEpoch',4]]);
  const Fixture=new Function('I18n','AppStorage',stripTypeScriptTypes('class Fixture {'+method(source,'onConfigurationUpdate')+'}')+';return Fixture;')(
    {init:manager=>events.push(['manager',manager])}, {get:key=>values.get(key),setOrCreate:(key,value)=>{values.set(key,value);events.push(['epoch',value]);}});
  const page=new Fixture(); Object.assign(page,{context:{resourceManager:'current'},updateSystemBarAppearance:()=>{}});
  page.onConfigurationUpdate({colorMode:0}); assert.deepEqual(events,[['manager','current'],['epoch',5]]);
});
test('settings presentation binds native resources and reads actual preferences rather than retained row models', () => {
  const Fixture=new Function('$r',stripTypeScriptTypes('class Fixture {'+method(settings,'settingValue')+'}')+';return Fixture;')(x=>x);
  const page=new Fixture(); Object.assign(page,{pageText:k=>k,language:'zh-CN',theme:'dark',customDns:'',mixedPort:'7890',domesticDirect:true,runtimeMode:'rule'});
  assert.equal(page.settingValue('language'),'settings_language_zh');
  assert.equal(page.settingValue('theme'),'settings_theme_dark');
  page.language='auto';page.theme='auto';
  assert.equal(page.settingValue('language'),'settings_follow_system');
  assert.equal(page.settingValue('theme'),'settings_follow_system');
  assert.match(settings,/Text\(this\.settingValue\(action\)\)/);
  assert.doesNotMatch(settings,/ForEach\(this\.groups\(\)/);
  assert.doesNotMatch(method(settings,'chooseLanguage'),/pushPath|pop\(|loadContent|router|settings_language_follow_restart/);
});
function backupFixture(names, deps = {}) {
  const Fixture=new Function('I18n','picker','common','showClashDialog','showClashToast','refreshAllCards','$r',
    stripTypeScriptTypes('class Fixture {'+names.map(n=>method(backup,n)).join('\n')+'}')+';return Fixture;')(
      {t:key=>key},deps.picker??{}, {}, deps.showDialog??(async()=>({index:1})),()=>{},async()=>{},x=>x);
  const page=new Fixture(); Object.assign(page,{busy:false,flow:'choose',password:'',confirmation:'',preview:null,status:'',encryptedBackup:null,restoreFileSelected:false,
    getUIContext:()=>({getHostContext:()=>({})}),fail:error=>{page.status=error.message;},service:()=>deps.service??{}});
  return page;
}
test('starting export is an isolated operation and wipes old restore state', () => {
  const page=backupFixture(['beginExport','resetFlow','clearSelectedFile']); const bytes=Uint8Array.of(1,2,3);
  Object.assign(page,{encryptedBackup:bytes,restoreFileSelected:true,password:'old',confirmation:'old',preview:{}});
  page.beginExport(); assert.equal(page.flow,'export'); assert.equal(page.preview,null); assert.deepEqual([...bytes],[0,0,0]);
  assert.equal(page.password,''); assert.equal(page.confirmation,'');
});
test('restoring chooses file before asking for password and does not decrypt or write data', async () => {
  const calls=[]; const bytes=Uint8Array.of(2,3);
  const page=backupFixture(['selectBackup','clearSelectedFile'],{picker:{DocumentSelectOptions:class{},DocumentViewPicker:class{async select(){calls.push('select');return ['private-uri'];}}},service:{readFile:async uri=>{calls.push('read');return bytes;}}});
  await page.selectBackup(); assert.deepEqual(calls,['select','read']); assert.equal(page.flow,'restore');
  assert.equal(page.restoreFileSelected,true); assert.equal(page.password,''); assert.equal(page.preview,null);
});
test('cancelled restore picker keeps export/restore state and never pretends success', async () => {
  const page=backupFixture(['selectBackup','clearSelectedFile'],{picker:{DocumentSelectOptions:class{},DocumentViewPicker:class{async select(){return [];}}}});
  await page.selectBackup(); assert.equal(page.flow,'choose'); assert.equal(page.restoreFileSelected,false); assert.equal(page.status,'');
});
test('correct password decrypts to preview only, wipes selected ciphertext and password', async () => {
  const bytes=Uint8Array.of(1,2); const preview={profiles:{entries:[]}}; let called=0;
  const page=backupFixture(['importBackup','clearSelectedFile'],{service:{importBytes:async (actual,password)=>{called++;assert.equal(actual,bytes);assert.equal(password,'secret');return preview;}}});
  Object.assign(page,{flow:'restore',password:'secret',encryptedBackup:bytes,restoreFileSelected:true});
  await page.importBackup(); assert.equal(called,1);assert.equal(page.preview,preview);assert.equal(page.password,'');assert.equal(page.restoreFileSelected,false);
  assert.deepEqual([...bytes],[0,0]);
});
test('wrong password keeps selected encrypted file for retry without changing current configuration', async () => {
  const bytes=Uint8Array.of(1,2); const page=backupFixture(['importBackup','clearSelectedFile'],{service:{importBytes:async()=>{throw Error('backup_auth_failed');}}});
  Object.assign(page,{flow:'restore',password:'wrong',encryptedBackup:bytes,restoreFileSelected:true});
  await page.importBackup();assert.equal(page.preview,null);assert.equal(page.status,'backup_auth_failed');assert.equal(page.password,'');assert.equal(page.encryptedBackup,bytes);assert.equal(page.restoreFileSelected,true);
});
test('restore writes only after confirmation; cancelled confirmation keeps preview for user decision', async () => {
  const calls=[]; const preview={profiles:{entries:[]}};
  const cancelled=backupFixture(['restore'],{showDialog:async()=>({index:0}),service:{restore:async()=>calls.push('write')}});
  Object.assign(cancelled,{flow:'restore',preview});await cancelled.restore(true); assert.deepEqual(calls,[]); assert.equal(cancelled.preview,preview);
  const confirmed=backupFixture(['restore'],{service:{restore:async(doc,replace)=>calls.push([doc,replace])}});
  const prevStorage = globalThis.AppStorage;
  const store = new Map();
  globalThis.AppStorage = { get: k => store.get(k), setOrCreate: (k, v) => store.set(k, v) };
  try {
    Object.assign(confirmed,{flow:'restore',preview}); await confirmed.restore(false);
    assert.deepEqual(calls,[[preview,false]]);assert.equal(confirmed.preview,null);assert.equal(confirmed.flow,'choose');assert.equal(confirmed.status,'backup_restore_success');
    assert.equal(store.get('ClashH.profileChangeEpoch'), 1);
  } finally {
    if (prevStorage === undefined) delete globalThis.AppStorage; else globalThis.AppStorage = prevStorage;
  }
});
test('backup flow back resets secrets but does not leave during active file or crypto work', () => {
  const page=backupFixture(['handleBack','resetFlow','clearSelectedFile']);Object.assign(page,{flow:'restore',password:'secret',busy:true});
  assert.equal(page.handleBack(),true);assert.equal(page.flow,'restore');page.busy=false;
  assert.equal(page.handleBack(),true);assert.equal(page.flow,'choose');assert.equal(page.password,'');assert.equal(page.handleBack(),false);
});
test('export cancel never reports success and always clears password and encrypted bytes', async () => {
  const bytes=Uint8Array.of(4,5);let wrote=false;
  const page=backupFixture(['exportBackup'],{picker:{DocumentSaveOptions:class{},DocumentViewPicker:class{async save(){return [];}}},service:{exportBytes:async()=>bytes,writeFile:async()=>{wrote=true;}}});
  Object.assign(page,{flow:'export',password:'long-secret',confirmation:'long-secret',status:'old-success'});
  await page.exportBackup();assert.equal(wrote,false);assert.equal(page.status,'');assert.equal(page.password,'');assert.equal(page.confirmation,'');assert.deepEqual([...bytes],[0,0]);
});
test('separate UI branches do not present export confirmation input inside restore workflow', () => {
  const exportStart=backup.indexOf('  private exportForm()');const restoreStart=backup.indexOf('  private restoreForm()');
  assert.ok(exportStart>0&&restoreStart>exportStart);
  const restoreUI=backup.slice(restoreStart,backup.indexOf('\n  build()',restoreStart));
  assert.doesNotMatch(restoreUI,/this\.confirmation|backup_confirm_password|exportBackup/);
  assert.match(restoreUI,/backup_original_password/);assert.match(restoreUI,/backup_decrypt/);
  assert.match(backup,/this\.flow === 'choose'/);assert.match(backup,/this\.flow === 'export'/);
});

// Native Select owns highlighting and dismissal; invalid selections must not persist.
for (const [methodName, field, values] of [
  ['chooseLanguage', 'language', ['auto','zh-CN','en-US']],
  ['chooseTheme', 'theme', ['auto','light','dark']]
]) {
  test(methodName+' keeps actual saved choice when Select is dismissed', async () => {
    const Fixture=new Function(stripTypeScriptTypes('class Fixture {'+method(settings,methodName)+'}')+';return Fixture;')();
    for(const value of values) {
      const page=new Fixture(); Object.assign(page,{[field]:value,saveKey:assert.fail});
      await page[methodName](-1); assert.equal(page[field],value);
      await page[methodName](3); assert.equal(page[field],value);
    }
    assert.match(settings,/selectedIndex: theme \? \['auto', 'light', 'dark'\]\.indexOf\(this\.theme\)/);
    assert.match(settings,/\['auto', 'zh-CN', 'en-US'\]\.indexOf\(this\.language\)/);
    const choice = read('components/AppearanceChoice.ets');
    assert.match(choice,/bindMenu\(this\.ChoicesMenu, \{ placement: Placement\.Bottom, systemMaterial: this\.menuMaterial/);
    assert.match(choice,/\.selected\(index === this\.selectedIndex\)/);
    assert.doesNotMatch(choice,/backgroundColor|borderRadius/);
    assert.doesNotMatch(settings,/✓|✅/);
  });
}

// 关于页复用已验证的原生渐进模糊标题栏与滚动安全区，不让标识从遮挡的标题下开始。
test('About title and scroll use edge-to-edge native title style with measured safe insets', () => {
  const about=read('pages/AboutPage.ets'); const title=read('common/ImmersiveDestinationTitle.ets');
  assert.match(about,/destinationTitle: NavigationTitleOptions = immersiveRootTitle\(\)/);
  assert.match(title,/options\.backgroundColor = undefined/);
  assert.match(title,/ScrollEffectType\.GRADUAL_BLUR/);
  assert.match(about,/top: ROOT_TITLE_HEIGHT \+ this\.scrollInsets\.top/);
  assert.match(about,/edgeToEdge\.measureScroll/);assert.match(about,/edgeToEdge\.measureSafe/);
  assert.match(about,/\.align\(Alignment.Top\)/);
});

test('About renders combined project/core, actual version, owner and grouped link rows with disclaimer in header', () => {
  const about=read('pages/AboutPage.ets');
  assert.match(about,/about_project/); assert.match(about,/Span\('ClashH'\).*fontWeight\(FontWeight.Medium\)/); assert.match(about,/Span\(' · mihomo'\)/);
  assert.match(about,/about_version[^\n]*this\.appVersion/);
  assert.match(about,/about_stack[^\n]*ArkTS · ArkUI · NAPI/);
  assert.match(about,/about_author[^\n]*LanceC417/);
  assert.ok(about.indexOf('about_disclaimer')<about.indexOf('about_project'));
  assert.doesNotMatch(about,/ClashH Team|ArkTS \/ HarmonyOS \/ NAPI/);
  const links=about.slice(about.indexOf('  ProjectLink('),about.indexOf('  InfoItem('));
  assert.match(links,/sys\.symbol\.chevron_right/);assert.doesNotMatch(links,/Button\(label/);
  assert.equal((about.match(/\.backgroundColor\(\$r\('sys\.color\.comp_background_primary'\)\)/g)||[]).length,1);
});

test('return to system English immediately uses scoped English resources even if global resource manager remains Chinese', async () => {
  const keys = ['settings_page_title','settings_item_language','settings_follow_system'];
  const combos=[]; const config={locale:'zh-CN',colorMode:0};
  const manager = { getOverrideConfiguration:()=>({...config}),getOverrideResourceManager: c=>{combos.push(c.locale);return {getStringByNameSync:k=>c.locale+':'+k};} };
  const Fixture=new Function('SETTINGS_COPY_KEYS','i18n','I18n','showClashDialog','SETTINGS_MODAL_TINT','$r','KEY_LANGUAGE','AppStorage',
    stripTypeScriptTypes('class Fixture {'+method(settings,'refreshPageCopy')+method(settings,'pageText')+method(settings,'chooseLanguage')+'}')+';return Fixture;')(
      keys,{System:{getSystemLanguage:()=> 'en-US',setAppPreferredLanguage:()=>{}}},{t:k=>'zh-CN:'+k},async()=>({index:0}),null,x=>x,'language',{setOrCreate:()=>{}});
  const page=new Fixture();
  Object.assign(page,{language:'zh-CN',pageCopy:{},getUIContext:()=>({getHostContext:()=>({resourceManager:manager,getApplicationContext:()=>({setLanguage:()=>{}})})}),saveKey:async()=>true});
  page.refreshPageCopy(); assert.equal(page.pageText('settings_page_title'),'zh-CN:settings_page_title');
  await page.chooseLanguage(0); assert.equal(page.language,'auto');assert.equal(page.pageText('settings_page_title'),'en-US:settings_page_title');
  assert.deepEqual(combos,['zh-CN','en-US']); assert.equal(config.locale,'zh-CN');
});

test('current launcher icon and transparent logo are separate and consistent across app and website', () => {
  const media=new URL('../AppScope/resources/base/media/',import.meta.url);
  const app=readFileSync(new URL('../AppScope/app.json5',import.meta.url),'utf8');
  const module=readFileSync(new URL('../entry/src/main/module.json5',import.meta.url),'utf8');
  const about=read('pages/AboutPage.ets'), home=read('pages/HomePage.ets');
  const icon = readFileSync(new URL('clashh_icon.png',media));
  const logo = readFileSync(new URL('clashh_logo.png',media));
  assert.notDeepEqual(icon,logo);
  assert.equal(existsSync(new URL('blue_cat_white_round.png',media)),false);
  for(const img of [icon, logo]) {
    assert.equal(img.readUInt32BE(16),1024); assert.equal(img.readUInt32BE(20),1024);
    assert.equal(img[25],6); // RGBA; transparent Logo remains distinct from launcher.
  }
  assert.deepEqual(readFileSync(new URL('../website/public/brand/clashh-logo.png',import.meta.url)),logo);
  assert.equal(existsSync(new URL('../website/public/brand/box-cat.png',import.meta.url)),false);
  assert.equal(existsSync(new URL('../website/public/brand/cat-mark.png',import.meta.url)),false);
  assert.deepEqual(readFileSync(new URL('../website/public/favicon.png',import.meta.url)),icon);
  assert.match(app,/\$media:launcher_layered/);
  assert.match(module,/"icon": "\$media:launcher_layered"/);
  const layered=JSON.parse(readFileSync(new URL('launcher_layered.json',media),'utf8'))['layered-image'];
  assert.deepEqual(layered,{background:'$media:launcher_background',foreground:'$media:launcher_foreground'});
  for(const [name,alpha] of [['launcher_background.png',false],['launcher_foreground.png',true]]) {
    const img=readFileSync(new URL(name,media));
    assert.equal(img.readUInt32BE(16),1024); assert.equal(img.readUInt32BE(20),1024);
    assert.equal(img[25],alpha?6:2);
    assert.deepEqual(img,readFileSync(new URL('../entry/src/main/resources/base/media/'+name,import.meta.url)));
  }
  assert.match(module,/startWindowIcon": "\$media:clashh_startup/);
  const startup=readFileSync(new URL('clashh_startup.png',media));
  assert.equal(startup.readUInt32BE(16),256); assert.equal(startup.readUInt32BE(20),256);
  assert.equal(startup[25],6); // 独立小尺寸透明启动图标，桌面和应用内标识不动。
  assert.match(about,/app.media.clashh_logo/);assert.match(home,/app.media.clashh_logo/);
  assert.doesNotMatch(about,/Text\('ClashH'\)|box_cat_round/);
});

test('language names are autonyms in every resource configuration', () => {
  for (const locale of ['base', 'zh_CN', 'en_US']) {
    const file = new URL('../entry/src/main/resources/'+locale+'/element/string.json',import.meta.url);
    const strings = JSON.parse(readFileSync(file,'utf8')).string;
    assert.equal(strings.find(s=>s.name==='settings_language_zh').value,'简体中文');
  }
  assert.match(settings, /'简体中文', 'English'/);
  assert.match(method(settings,'settingValue'), /return 'English'/);
});


test('appearance trigger uses the same readable brand foreground for value and arrow', () => {
  const choice = read('components/AppearanceChoice.ets');
  assert.equal((choice.match(/app\.color\.brand_text/g) ?? []).length, 2);
  assert.match(choice, /Text\(this.label\).*sys\.color\.font_primary/);
  const luminance = (argb) => [0.2126, 0.7152, 0.0722].reduce((sum, weight, i) => {
    const x = parseInt(argb.slice(-6).slice(i * 2, i * 2 + 2), 16) / 255;
    return sum + weight * (x <= 0.04045 ? x / 12.92 : ((x + 0.055) / 1.055) ** 2.4);
  }, 0);
  for (const [mode, surface] of [['base', '#FFFFFF'], ['dark', '#202224']]) {
    const file = new URL('../entry/src/main/resources/' + mode + '/element/color.json', import.meta.url);
    const rgb = JSON.parse(readFileSync(file, 'utf8')).color.find(c => c.name === 'brand_text').value;
    const colors = [luminance(rgb), luminance(surface)];
    assert.ok((Math.max(...colors) + 0.05) / (Math.min(...colors) + 0.05) >= 4.5);
  }
});
