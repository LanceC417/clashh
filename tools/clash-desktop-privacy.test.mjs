import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { stripTypeScriptTypes } from 'node:module';
import test from 'node:test';

const root = new URL('../entry/src/main/ets/desktop/', import.meta.url);
const read = name => readFileSync(new URL(name, root), 'utf8');
const plain = source => stripTypeScriptTypes(source.replace(/^import[\s\S]*?;\n/gm, '').replace(/\bexport /g, ''));
const MULTIPLE = '__multiple_active_egresses__';

function privacy() {
  return new Function(plain(read('DesktopPrivacy.ets')) + ';return {redactDesktopLogPayload,safeDiagnosticVersion,safeDiagnosticError};')();
}

function monitor() {
  const source = read('DesktopMonitorService.ets').replace(/^export \{[\s\S]*?\} from '[^']+';\n/gm, '');
  const symbols = {
    ...privacy(), sanitizeLogPayload: () => { throw new Error('legacy best-effort sanitizer must not be used by strict monitor export'); },
    errorText: e => String(e), formatDateTime: value => 'T' + value, modeLabel: (mode, lang) => lang === 'en' ? mode.toUpperCase() : '模式:' + mode,
    MULTIPLE_ACTIVE_EGRESSES: MULTIPLE, IDataSource: class {}
  };
  return new Function(...Object.keys(symbols), plain(source) + ';return {buildDiagnosticsText,parseMonitorLog};')(...Object.values(symbols));
}

const base = {
  phase: 'connected', kind: 'local', profileId: 'id-secret', profileName: '企业订阅 alice@example.com',
  mode: 'rule', port: 7890, startedAt: 1700000000000, error: '', up: 1, down: 2, sessionUp: 3, sessionDown: 4,
  connections: 3, currentNode: 'Tokyo ss://secret-node@203.0.113.8', selectedRoute: 'lab-node.internal.example',
  routeSignature: 'secret-signature', version: 'clashh-native-isolated', memory: 1024, activeConnections: [],
  rateUpHistory: [1], rateDownHistory: [2], lastSampleAt: 1700000000000
};

test('diagnostic export emits only fixed states, counts and safe tokens, never profile/route/egress names', () => {
  const { buildDiagnosticsText } = monitor();
  const secrets = ['企业订阅','alice','example.com','lab-node','internal','Tokyo','ss://','secret-node','203.0.113.8','id-secret','secret-signature'];
  for (const lang of ['zh','en']) {
    const text = buildDiagnosticsText({...base, error: 'dial ss://user:password@node.example.com failed token=topsecret'}, lang, 1700000005000);
    for (const secret of secrets) assert.equal(text.includes(secret), false, lang + ' omitted ' + secret);
    for (const fragment of ['password','topsecret','ss://','node.example.com']) assert.equal(text.includes(fragment),false);
    assert.match(text,/^phase: connected$/m);
    assert.match(text,/^access: local$/m);
    assert.match(text,/^port: 7890$/m);
    assert.match(text,/^profile: (\[已省略\]|\[omitted\])$/m);
    assert.match(text,/^selectedRoute: (\[已省略\]|\[omitted\])$/m);
    assert.match(text,/^activeFlowEgress: (\[已省略\]|\[omitted\])$/m);
    assert.match(text,/^coreVersion: clashh-native-isolated$/m);
    assert.match(text,/^activeConnections: 3$/m);
    assert.match(text,/^sessionStartedAt: T1700000000000$/m);
    assert.match(text,/^lastError: (已报告（详情已省略）|reported \(details omitted\))$/m);
  }
});

test('diagnostic export whitelists enums, version/error tokens and sentinel without passing arbitrary values', () => {
  const { buildDiagnosticsText } = monitor();
  const weird = {...base, phase:'connected\nprofile: spoof', kind:'tun-evil', mode:'rule; token=x', port:-1, connections:1.5, startedAt:NaN,
    version:'version https://secret.example', error:'DESKTOP_LOCAL_STOP_UNCONFIRMED', profileName:'', selectedRoute:'', currentNode:''};
  const text = buildDiagnosticsText(weird, 'en', 1700000005000);
  assert.match(text,/^phase: not reported$/m);
  assert.match(text,/^access: \[omitted\]$/m);
  assert.match(text,/^port: not reported$/m);
  assert.match(text,/^mode: \[omitted\]$/m);
  assert.match(text,/^profile: not reported$/m);
  assert.match(text,/^selectedRoute: not reported$/m);
  assert.match(text,/^activeFlowEgress: not reported$/m);
  assert.match(text,/^coreVersion: \[omitted\]$/m);
  assert.match(text,/^lastError: DESKTOP_LOCAL_STOP_UNCONFIRMED$/m);
  assert.match(text,/^activeConnections: not reported$/m);
  assert.match(text,/^sessionStartedAt: not reported$/m);
  const upper = buildDiagnosticsText({...base, mode:'direct', kind:'tun', currentNode:''}, 'en', 7);
  assert.match(upper,/^mode: DIRECT \(direct\)$/m);
  assert.match(upper,/^access: tun$/m);
  const mixed = buildDiagnosticsText({...base, currentNode:MULTIPLE, error:'DESKTOP_BUSY'}, 'zh', 7);
  assert.match(mixed,/^activeFlowEgress: multiple \/ partly unattributed$/m);
  assert.match(mixed,/^lastError: DESKTOP_BUSY$/m);
  for (const badVersion of ['version https://a','v1/../../etc','x y','x'.repeat(81),'']) assert.equal(privacy().safeDiagnosticVersion(badVersion),'');
  for (const badCode of ['dial tcp host:443','lowercase','A','A-B','A B','A'.repeat(65),'https://x']) assert.equal(privacy().safeDiagnosticError(badCode),'');
});

test('masked desktop logs retain only allowlisted words and collapse bare domains, node names, URIs, tokens and numbers', () => {
  const { redactDesktopLogPayload } = privacy();
  const payload = 'INFO [TCP] Tokyo-Node.internal.corp --> api.secret.example:443 match Match using ClashH Test Group[Lab HTTP Upstream] ss://YWVzMTIz@203.0.113.8:8388 vless://550e8400-e29b-41d4-a716-446655440000 Password=hunter2 ApiKey=sk-live-7f3a Bearer eyJhbGciOiJIUzI1NiJ9';
  const masked = redactDesktopLogPayload(payload, 'zh');
  const lower = masked.toLowerCase();
  for (const secret of ['tokyo','node','internal','corp','api','secret','example','443','clashh','test','group','lab','upstream','ss','ywvz','203.0.113.8','vless','550e8400','e29b','password','hunter2','apikey','sk-live','7f3a','bearer','eyjh','http']) {
    assert.equal(lower.includes(secret), false, 'redacted '+secret+' in '+masked);
  }
  assert.ok(masked.includes('info tcp'));
  assert.ok(masked.includes('using'));
  assert.ok(masked.includes('match'));
  assert.ok(masked.includes('[已脱敏]'));
  // 输出只有白名单英文词与固定占位符，不包含原文标点、URI 或任何未知 token。
  const words = lower.replaceAll('[已脱敏]','').match(/[a-z]+/g) || [];
  assert.ok(words.length > 0);
  for (const word of words) assert.ok(['info','tcp','using','match'].includes(word), 'unexpected emitted word '+word);
  assert.doesNotMatch(masked.replaceAll('[已脱敏]',''),/[0-9:/@#=\[\]-]/);
  assert.equal(redactDesktopLogPayload('纯中文节点名与目标','zh'),'[已脱敏]');
  assert.equal(redactDesktopLogPayload('纯中文节点名与目标','en'),'[redacted]');
  assert.equal(redactDesktopLogPayload('','zh'),'');
  assert.equal(redactDesktopLogPayload('x'.repeat(8000),'zh'),'[已脱敏]');
  const long = redactDesktopLogPayload(Array(150).fill('match').join(' '),'en');
  assert.ok(long.length <= 404, 'bounded masked view length '+long.length);
});

test('desktop privacy uses strict mask by default and does not claim best-effort replacement or expose dead consent state', () => {
  const source = read('MonitorPage.ets'); const service = read('DesktopMonitorService.ets'); const kit=read('DesktopKit.ets');
  assert.match(source, /initialLogMask: boolean = true/);
  assert.match(source, /this\.logMask \? redactDesktopLogPayload\(entry\.payload, this\.lang\) : entry\.payload/);
  assert.doesNotMatch(source, /sanitizeLogPayload/);
  assert.doesNotMatch(source, /best-effort|尽力而为|不保证移除/);
  assert.match(source, /严格白名单/);
  assert.doesNotMatch(service,/profile: \+ clean/);
  assert.doesNotMatch(service,/selectedRoute: \+ clean/);
  assert.doesNotMatch(service,/activeFlowEgress:.*clean\(snapshot/);
  assert.doesNotMatch(service,/sanitizeLogPayload\(value\)/);
  const exportFn=service.slice(service.indexOf('export function buildDiagnosticsText'),service.indexOf('export async function exportDiagnostics'));
  assert.doesNotMatch(exportFn,/sanitizeLogPayload|profileName\.slice|selectedRoute\.slice|snapshot\.currentNode\.slice/);
  assert.doesNotMatch(kit,/diagnosticsConsent/);
  assert.doesNotMatch(readFileSync(new URL('../pages/DesktopShell.ets',root),'utf8'),/diagnosticsConsent/);
});
