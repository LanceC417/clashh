import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { stripTypeScriptTypes } from 'node:module';
import test from 'node:test';

const root = new URL('../entry/src/main/ets/', import.meta.url);
const read = path => readFileSync(new URL(path, root), 'utf8');
const plain = source => stripTypeScriptTypes(source.replace(/^import[\s\S]*?;\n/gm, '').replace(/\bexport /g, ''));
const kit = new Function(plain(read('desktop/DesktopKit.ets')) +
  ';return { errorText, localizeErrorText, displayError, errorReason, safeErrorDisplay, FRIENDLY_ERROR_TEXT };')();
const chinese = /[\u3000-\u303f\u4e00-\u9fff\uff00-\uffef]/;

test('every friendly error code has an English text and still shows Chinese to Chinese users', () => {
  for (const [code, zh] of Object.entries(kit.FRIENDLY_ERROR_TEXT)) {
    const error = new Error(code);
    assert.equal(kit.displayError(error, 'zh'), zh);
    const en = kit.displayError(error, 'en');
    assert.doesNotMatch(en, chinese, code);
    assert.notEqual(en, code);
    // 会话状态里保存的是已转换的中文文案，显示时仍须能换成英文。
    assert.equal(kit.safeErrorDisplay(kit.errorText(error), 'en'), en);
  }
});

test('fixed Chinese messages thrown by the core, RPC host and view models are translated, names are kept', () => {
  const thrown = [];
  for (const file of ['viewmodel/ProxyViewModel.ets', 'entryability/ClashVpnAbility.ets']) {
    for (const match of read(file).matchAll(/new Error\(([^;]*)\);/g)) {
      for (const literal of match[1].matchAll(/'([^']*[\u4e00-\u9fff][^']*)'/g)) thrown.push(literal[1]);
    }
  }
  assert.ok(thrown.length >= 8);
  const go = ['供应商名称无效', '缺少供应商名称', '供应商不存在: Ghost'];
  for (const text of [...thrown, ...go]) {
    assert.doesNotMatch(kit.localizeErrorText(text, 'en'), chinese, text);
    assert.equal(kit.localizeErrorText(text, 'zh'), text);
  }
  assert.match(kit.localizeErrorText('供应商不存在: 香港 01', 'en'), /香港 01/);
  assert.match(kit.localizeErrorText('本地代理启动失败：port busy', 'en'), /^Local proxy.*port busy$/);
  assert.equal(kit.localizeErrorText('dial tcp: refused', 'en'), 'dial tcp: refused');
});

test('session errors show our own fixed text, translate rollback notes and still hide foreign detail', () => {
  const composed = '内核未确认虚拟网卡已启动，请检查系统授权与配置。（TUN 回滚未确认: secret.example）';
  assert.match(kit.safeErrorDisplay(composed, 'zh'), /请检查系统授权与配置.*TUN 回滚未确认/);
  assert.doesNotMatch(kit.safeErrorDisplay(composed, 'zh'), /secret/);
  assert.doesNotMatch(kit.safeErrorDisplay(composed, 'en'), chinese);
  assert.doesNotMatch(kit.safeErrorDisplay(composed, 'en'), /secret|omitted\)$/);
  assert.doesNotMatch(kit.safeErrorDisplay('系统 VPN 正在启动或停止，请稍候。（本地宿主恢复未确认）', 'en'), chinese);
  const failed = kit.safeErrorDisplay('本地代理启动失败：node secret.example', 'zh');
  assert.match(failed, /^本地代理启动失败/); assert.doesNotMatch(failed, /secret/);
  assert.equal(kit.safeErrorDisplay('node secret.example', 'en'), 'reported (details omitted)');
});

test('failure reasons drop the wrapper code, stay bounded and vanish when there is none', () => {
  assert.match(kit.errorReason(new Error('DESKTOP_RULE_APPLY_FAILED_RESTORED: proxy [X] not found'), 'en'), /proxy \[X\] not found$/);
  assert.doesNotMatch(kit.errorReason(new Error('DESKTOP_RULE_APPLY_FAILED_RESTORED: proxy [X] not found'), 'en'), /RESTORED/);
  assert.doesNotMatch(kit.errorReason(new Error('DESKTOP_DRAFT_TOO_LARGE'), 'en'), chinese);
  assert.match(kit.errorReason(new Error('DESKTOP_DRAFT_TOO_LARGE'), 'zh'), chinese);
  assert.ok(kit.errorReason(new Error('x\n'.repeat(4000)), 'zh').length < 300);
  assert.doesNotMatch(kit.errorReason(new Error('a\nb'), 'zh'), /\n/);
  assert.equal(kit.errorReason(undefined, 'zh'), '');
});

test('desktop pages never print an untranslated error and editor failures include their reason', () => {
  for (const page of ['ConfigPage', 'ProxyPage', 'MonitorPage', 'OverviewPage', 'SettingsPage', 'TrafficPage']) {
    // 控制台日志不属于界面文案。
    const shown = read('desktop/' + page + '.ets').split('\n').filter(line => !line.includes('console.')).join('\n');
    assert.doesNotMatch(shown, /'\)?\s*\+\s*errorText\(|Error = errorText\(/, page);
  }
  const page = read('desktop/ConfigPage.ets');
  assert.doesNotMatch(page, /catch \(_\) \{\s*(if \([^)]*\) )?this\.notify\('error'/);
});
