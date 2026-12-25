import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { stripTypeScriptTypes } from 'node:module';
import test from 'node:test';

const root = new URL('../entry/src/main/ets/', import.meta.url);
const read = path => readFileSync(new URL(path, root), 'utf8');
const plain = source => stripTypeScriptTypes(source.replace(/^import .*;\n/gm, '').replace(/\bexport /g, ''));
const kit = new Function(plain(read('desktop/DesktopKit.ets')) + ';return { palette, normalizePrefs, DEFAULT_DESKTOP_PREFS, FONT_CHOICES, LOG_INTERVALS, DESKTOP_PREFS_NAME, L, formatBytes, formatRate, formatDuration, modeLabel, errorText };')();

function luminance(hex) {
  const linear = [1, 3, 5].map(i => parseInt(hex.slice(i, i + 2), 16) / 255).map(v => v <= 0.04045 ? v / 12.92 : ((v + 0.055) / 1.055) ** 2.4);
  return 0.2126 * linear[0] + 0.7152 * linear[1] + 0.0722 * linear[2];
}
function contrast(a, b) { const x = luminance(a), y = luminance(b); return (Math.max(x, y) + 0.05) / (Math.min(x, y) + 0.05); }

test('desktop palettes keep primary and secondary copy legible in light and dark themes', () => {
  assert.notEqual(kit.palette(false).bg, kit.palette(true).bg);
  for (const dark of [false, true]) {
    const p = kit.palette(dark);
    assert.equal(p.dark, dark);
    assert.ok(contrast(p.text, p.bg) >= 12, 'primary text on workspace background');
    for (const surface of ['bg', 'surface', 'surfaceAlt']) {
      assert.ok(contrast(p.text, p[surface]) >= 12, dark + ' primary on ' + surface);
      assert.ok(contrast(p.secondary, p[surface]) >= 6, dark + ' secondary on ' + surface);
      assert.ok(contrast(p.muted, p[surface]) >= 4.5, dark + ' muted on ' + surface + ' meets WCAG AA for small text');
      for (const semantic of ['accent', 'success', 'warning', 'danger']) {
        assert.ok(contrast(p[semantic], p[surface]) >= 4.5, dark + ' ' + semantic + ' on ' + surface);
      }
    }
    assert.ok(contrast('#FFFFFF', p.heroStart) >= 7, 'hero start accepts white copy');
    assert.ok(contrast('#FFFFFF', p.heroEnd) >= 7, 'hero end accepts white copy');
  }
});

test('desktop preferences are separate, validated and default safely without changing mobile appearance', () => {
  const d = kit.DEFAULT_DESKTOP_PREFS;
  assert.equal(kit.DESKTOP_PREFS_NAME, 'clashh_desktop');
  assert.deepEqual({ ...d }, { theme: 'auto', language: 'auto', fontSize: 1, density: 'comfortable', logAuto: true, logInterval: 2, logLevel: 'all', logMask: true });
  assert.deepEqual(kit.FONT_CHOICES, [0.9, 1.0, 1.1, 1.25]);
  assert.deepEqual(kit.LOG_INTERVALS, [1, 2, 5, 10, 30]);
  const bad = kit.normalizePrefs({ theme: 'neon', language: 'fr', fontSize: 1.5, density: 'tiny', logAuto: 'true', logInterval: 3, logLevel: 'verbose', logMask: 0 });
  assert.deepEqual({ ...bad }, { theme: 'auto', language: 'auto', fontSize: 1, density: 'comfortable', logAuto: false, logInterval: 2, logLevel: 'all', logMask: true });
  const good = kit.normalizePrefs({ theme: 'dark', language: 'en', fontSize: 1.25, density: 'compact', logAuto: false, logInterval: 30, logLevel: 'error', logMask: false });
  assert.deepEqual({ ...good }, { theme: 'dark', language: 'en', fontSize: 1.25, density: 'compact', logAuto: false, logInterval: 30, logLevel: 'error', logMask: false });
  assert.equal(d.theme, 'auto'); assert.equal(d.fontSize, 1);
  const source = read('desktop/DesktopKit.ets');
  assert.match(source, /const store = await preferences\.getPreferences\(context, \{ name: DESKTOP_PREFS_NAME \}\)/);
  assert.doesNotMatch(source, /ClashH\.theme|ClashH\.language|clashh_settings/);
  assert.match(read('pages/DesktopShell.ets'), /saveDesktopPrefs/);
  assert.doesNotMatch(source, /diagnosticsConsent/);
  assert.equal(Object.hasOwn(d, 'diagnosticsConsent'), false);
});

test('byte, rate, duration and error formatting never fabricates a positive reading', () => {
  for (const invalid of [0, -1, NaN, Infinity, -Infinity]) { assert.equal(kit.formatBytes(invalid), '0 B'); assert.equal(kit.formatRate(invalid), '0 B/s'); assert.equal(kit.formatDuration(invalid), '00:00:00'); }
  assert.equal(kit.formatBytes(1023), '1023 B');
  assert.equal(kit.formatBytes(1536), '1.50 KB');
  assert.equal(kit.formatBytes(10 * 1024), '10.0 KB');
  assert.equal(kit.formatBytes(100 * 1024), '100 KB');
  assert.equal(kit.formatBytes(1024 ** 2), '1.00 MB');
  assert.equal(kit.formatBytes(1024 ** 4), '1.00 TB');
  assert.equal(kit.formatBytes(1024 ** 5), '1024 TB');
  assert.equal(kit.formatRate(1536), '1.50 KB/s');
  assert.equal(kit.formatDuration(3661000), '01:01:01');
  assert.equal(kit.L('zh', '连接', 'Connect'), '连接'); assert.equal(kit.L('en', '连接', 'Connect'), 'Connect');
  assert.equal(kit.modeLabel('rule', 'zh'), '规则'); assert.equal(kit.modeLabel('global', 'en'), 'Global'); assert.equal(kit.modeLabel('', 'en'), 'Unknown');
  assert.equal(kit.errorText(new Error('DESKTOP_NO_PROFILE')), '请先在“配置”页导入并选择一个有效配置。');
  assert.equal(kit.errorText(new Error('DESKTOP_DISCONNECT_FIRST')), '请先断开当前本地代理，再应用网络设置。');
  assert.equal(kit.errorText(new Error('raw kernel failure')), 'raw kernel failure');
  assert.equal(kit.errorText(null), '');
});

test('local proxy is confirmed by an actual SOCKS5 negotiation and fails closed when rejected', () => {
  const host = read('entryability/ClashVpnAbility.ets');
  const probe = host.slice(host.indexOf('async function probeLoopbackListener'), host.indexOf('interface ProfileSelectionEntry'));
  assert.match(probe, /await probe\.connect\(/);
  assert.match(probe, /new Uint8Array\(\[5, 1, 0\]\)\.buffer/);
  assert.match(probe, /reply\[0\] === 5 && reply\[1\] === 0/);
  assert.match(probe, /setTimeout\(.*1500/);
  assert.match(probe, /await probe\.close\(\)/);
  const start = host.slice(host.indexOf('private async startLocalProxy'), host.indexOf('private async startCore'));
  assert.match(start, /const rawListenerResult: boolean \| string = startListener\(\)/);
  assert.match(start, /await probeLoopbackListener\(port\)/);
  assert.match(start, /if \(!listenerStatus\.ok\)[\s\S]*?stopListener\(\)/);
  assert.match(start, /if \(this\.running \|\| this\.loadedProfileId !== profileId \|\| !listening\)[\s\S]*?stopListener\(\)[\s\S]*?throw new Error/);
  assert.match(start, /this\.localListenerRunning = true/);
  const stop = host.slice(host.indexOf('private stopLocalProxy'), host.indexOf('private async startCore'));
  assert.match(stop, /stopListener\(\)/); assert.doesNotMatch(stop, /stopTun\(|stopVpn\(/);
  assert.match(host, /if \(this\.localListenerRunning\) \{\s*this\.stopLocalProxy\(\);/);
});

test('inbound policy strips subscription listeners yet explicitly permits only loopback clients', () => {
  const sanitize = new Function(plain(read('utils/ConfigSanitizer.ts')) + ';return sanitizeSubscriptionConfig;')();
  const controlKeys = ['external-controller', 'external-controller-tls', 'external-controller-unix', 'external-controller-pipe', 'external-controller-cors', 'external-controller-routing-mark', 'external-controller-code', 'secret', 'external-ui', 'external-ui-url', 'external-ui-name'];
  const raw = { 'allow-lan': true, 'bind-address': '0.0.0.0', 'lan-allowed-ips': ['0.0.0.0/0'], port: 1080, 'mixed-port': 9090, listeners: [{ name: 'untrusted' }], authentication: ['user:pass'] };
  for (const key of controlKeys) raw[key] = 'https://untrusted.invalid/subscription-controlled';
  sanitize(raw, 7890);
  assert.equal(raw['allow-lan'], false);
  assert.equal(raw['bind-address'], '127.0.0.1');
  assert.deepEqual(raw['lan-allowed-ips'], ['127.0.0.1/32', '::1/128'], 'empty array rejects loopback in the real native filter');
  assert.deepEqual(raw['lan-disallowed-ips'], []);
  assert.equal(raw.port, 0); assert.equal(raw['socks-port'], 0); assert.equal(raw['mixed-port'], 7890);
  assert.equal(raw.listeners, undefined); assert.deepEqual(raw.authentication, []);
  for (const key of controlKeys) {
    assert.equal(raw[key], undefined, key + ' must be cleared');
    assert.equal(Object.prototype.hasOwnProperty.call(JSON.parse(JSON.stringify(raw)), key), false, key + ' must be omitted at runtime');
  }
  sanitize(raw, 80);
  assert.equal(raw['mixed-port'], 7890, 'invalid port falls back to the safe default');
  const hub = read('../../../../proxy_core/src/flclash/hub.go');
  assert.match(hub, /raw\.LanAllowedIPs = \[\]netip\.Prefix\{netip\.MustParsePrefix\("127\.0\.0\.1\/32"\), netip\.MustParsePrefix\("::1\/128"\)\}/);
  assert.doesNotMatch(hub, /raw\.LanAllowedIPs = nil/);
});

test('RPC extensions are additive and rebuilt native bridge drains logs without JS callbacks', () => {
  const rpc = read('../../../../proxy_core/src/main/ets/core/RpcProtocol.ets');
  for (const [name, value] of [['GetMemory', 34], ['StartLocalProxy', 35], ['StopLocalProxy', 36]]) assert.match(rpc, new RegExp(name + ' = ' + value));
  const host = read('entryability/ClashVpnAbility.ets');
  assert.match(host, /export class ClashVpnServiceImpl extends ClashVpnService/);
  const observer = host.slice(host.indexOf('case RpcMethod.SetLogObserver:'), host.indexOf('case RpcMethod.VpnOptions:'));
  assert.match(observer, /this\.observeLogs\(client\)/);
  assert.match(observer, /this\.stopObservingLogs\(\)/);
  assert.doesNotMatch(host, /desktopLogUnavailable/);
  assert.match(host, /const startLog: \(\) => void = Native\.startLog/);
  assert.match(host, /const drainLogs: \(maxItems\?: number, maxBytes\?: number\) => string = Native\.drainLogs/);
  assert.match(host, /drainLogs\(64, 131072\)/);
  assert.match(read('entryability/ClashVpnAbility.ets'), /case RpcMethod\.UpdateProvider:[\s\S]*?await updateProvider\(this\.stringParam/);
  assert.match(read('desktop/DesktopLocalHost.ets'), /new ClashVpnServiceImpl\(context\)/);
  const nativeTypes = read('../../../../proxy_core/src/main/cpp/types/libflclash/Index.d.ts');
  assert.match(nativeTypes, /export const startLog: \(\) => void/);
  assert.match(nativeTypes, /export const drainLogs: \(maxItems\?: number, maxBytes\?: number\) => string/);
  assert.match(nativeTypes, /export const updateProvider: \(name: string\) => Promise<void>/);
  const droot = new URL('../entry/src/main/ets/desktop/', import.meta.url);
  const production = ['DesktopKit.ets','DesktopCoreService.ets','DesktopLocalHost.ets','DesktopTrafficLedger.ets','DesktopMonitorService.ets','DesktopSettingsService.ets','OverviewPage.ets','ProxyPage.ets','ConfigPage.ets','MonitorPage.ets','TrafficPage.ets','SettingsPage.ets'].map(name => readFileSync(new URL(name, droot), 'utf8')).join('\n');
  assert.doesNotMatch(production, /traffic-probe|traffic-control|traffic-debug|early-proxy|debugHttpProbe|debugProbeStarted|writeClient-debug|logcb-debug/);
});

test('desktop core uses real repository and RPC confirmation for local connection and releases it on disconnect', () => {
  const core = read('desktop/DesktopCoreService.ets');
  const local = core.slice(core.indexOf('async connectLocal()'), core.indexOf('async connectTun()'));
  assert.match(local, /new ProfileRepository\(ctx\)\.list\(\)/);
  assert.match(local, /ensureCoreProfile\(ctx, store\.current, true\)/);
  assert.match(local, /RpcMethod\.SetOptionState/);
  assert.match(local, /RpcMethod\.StartLocalProxy/);
  assert.match(local, /reply\.running !== true \|\| reply\.mixedPort === undefined \|\| reply\.mixedPort <= 0/);
  assert.match(local, /reply\.profileId !== store\.current/);
  assert.match(local, /RpcMethod\.StopLocalProxy/);
  assert.doesNotMatch(local, /VpnControlService\.start|startVpnExtensionAbility/);
  assert.match(core, /private async releaseForExit\(\)/);
  const state = read('desktop/DesktopTrafficLedger.ets');
  assert.match(state, /TRAFFIC_UNKNOWN_EGRESS/);
  assert.match(state, /TRAFFIC_HOUR_RETENTION_DAYS: number = 90/);
  // 账本是 ArkData 关系库；持久化由事务化存储层负责，不再走旧的临时文件 fsync/rename。
  assert.match(state, /private store: DesktopTrafficStore \| null = null;/);
  assert.match(state, /candidate = new DesktopTrafficStore\(\);/);
  assert.match(state, /await candidate\.replaceSnapshot\(this\.toStoreCommit\(doc, \[\]\), true\)/);
  const rdb = read('desktop/DesktopTrafficStore.ets');
  assert.match(rdb, /relationalStore\.getRdbStore\(/);
  for (const table of ['traffic_state','traffic_buckets','traffic_profile_bytes','traffic_egress_bytes','traffic_profile_names','traffic_samples']) assert.ok(rdb.includes('CREATE TABLE IF NOT EXISTS ' + table + ' ('), table);
  assert.match(rdb, /await tx\.commit\(\);\s*return generation;\s*\} catch \([^)]*\) \{[\s\S]*?await tx\.rollback\(\)/);
  assert.match(state, /this\.docRevision \+= 1;/);
});

test('settings appearance uses reactive localized native selectors and preserves reset action', () => {
  const page = read('desktop/SettingsPage.ets');
  const pane = page.slice(page.indexOf('private appearancePane()'), page.indexOf('private shortAction('));
  for (const helper of ['selectThemeOptions','selectLanguageOptions','selectFontOptions']) assert.match(page, new RegExp('private ' + helper + '\\(\\)'));
  assert.match(pane, /Text\(L\(this\.lang, '外观', 'Appearance'\)\)/);
  assert.match(pane, /Select\(this\.selectThemeOptions\(\)\)[\s\S]*?onThemeChange\(THEME_OPTIONS\[index\]\.value\)/);
  assert.match(pane, /Select\(this\.selectLanguageOptions\(\)\)[\s\S]*?onLanguageChange\(LANGUAGE_OPTIONS\[index\]\.value\)/);
  assert.match(pane, /Select\(this\.selectFontOptions\(\)\)[\s\S]*?onFontChange\(FONT_CHOICES\[index\]\)/);
  assert.match(pane, /Button\(L\(this\.lang, '恢复默认字号', 'Reset text size'\)\)/);
  assert.doesNotMatch(pane, /onPetChange|猫猫桌宠|Cat mascot/);
  const content = page.slice(page.lastIndexOf('  build()'));
  for (const card of ['appearancePane','networkSummary','platformSummary','backupDataSummary']) assert.match(content, new RegExp('this\\.' + card + '\\(\\)'));
  assert.doesNotMatch(content, /this\.sectionTabs\(\)/);
  assert.equal('petEnabled' in kit.normalizePrefs({...kit.DEFAULT_DESKTOP_PREFS,petEnabled:true}), false);
});

test('site probe route identity follows the selected route, not volatile active-connection exits', () => {
  const core = read('desktop/DesktopCoreService.ets');
  const monitor = read('desktop/MonitorPage.ets');
  const signature = monitor.slice(monitor.indexOf('private routeIdentity('), monitor.indexOf('private probeRouteValid('));
  assert.match(signature, /private routeIdentity\(state: DesktopCoreSnapshot\): ProbeRouteIdentity/);
  const identityStart = signature.indexOf('return {');
  const identity = signature.slice(identityStart, signature.indexOf('};', identityStart));
  assert.match(identity, /state\.selectedRoute/);
  assert.doesNotMatch(identity, /currentNode|state\.connections|activeConnections/);
  assert.match(signature, /if \(prev\.profileId\.length > 0 && next\.profileId\.length > 0 && prev\.profileId !== next\.profileId\) return true;/);
  assert.match(signature, /if \(prev\.node\.length > 0 && next\.node\.length > 0 && prev\.node !== next\.node\) return true;/);
  assert.match(monitor, /private handleSnapshot\(state: DesktopCoreSnapshot\): void \{[\s\S]*?const nextRoute = this\.routeIdentity\(state\);[\s\S]*?const routeChanged = this\.routeChanged\(this\.lastRouteIdentity, nextRoute\);[\s\S]*?if \(routeChanged \|\| \(!this\.probeRouteValid\(\)[\s\S]*?this\.invalidateProbeForRouteChange\(\);/);
  assert.match(core, /selectedRoute: string;/);
  assert.match(core, /let selectedRoute = this\.snapshot\.selectedRoute;/);
  assert.match(core, /selectedRouteOf\(/);
  assert.doesNotMatch(core, /if \(currentNode\.length === 0\) currentNode = matched;/);
  assert.match(core, /activeEgressSummary\(/);
  assert.match(core, /connections: active\.length, currentNode: currentNode, selectedRoute: selectedRoute/);
  // 一个短暂的代理查询失败不应清空已确认的稳定选择；所有会话重置路径都必须清空它。
  assert.equal((core.match(/currentNode: ''/g) || []).length, (core.match(/selectedRoute: ''/g) || []).length);
  // 行视图是按值 @Builder；ForEach 必须用包含结果字段的不可变键触发重绘，不能只用 target.id 或可变对象引用。
  assert.match(monitor, /this\.probeCard\(row\)[\s\S]*?\},\s*\(row: ProbeRow\) => this\.probeRowKey\(row\)\)/);
  const key = monitor.slice(monitor.indexOf('private probeRowKey('), monitor.indexOf('private hasStaleResults('));
  for (const field of ['row.target.id','o.status','o.stale','o.checkedAt','o.httpStatus','o.latencyMs','o.dnsMs','o.tcpMs','o.tlsMs','o.httpMs','o.errorCode','o.errorDetail']) assert.ok(key.includes(field), field);
});

test('desktop entry replaces only the 2in1 route and leaves mobile VPN preview path intact', () => {
  const entry = read('entryability/EntryAbility.ets');
  assert.match(entry, /if \(this\.desktopDesignPreview\) \{[\s\S]*?setCorePreviewConnector\(connectDesktopLocalCore\);[\s\S]*?desktopCore\.init\(this\.context\);[\s\S]*?return;\s*\}/);
  assert.match(entry, /windowStage\.loadContent\(this\.privacyAccepted \? \(this\.desktopDesignPreview \? 'pages\/DesktopShell' : 'pages\/Index'\) : 'pages\/PrivacyConsent'/);
  assert.match(entry, /setCorePreviewConnector\(null\);[\s\S]*?desktopCore\.dispose\([^)]*\)/);
  assert.match(entry, /this\.mainWindow\.maximize\(\)\.catch/);
  const session = read('service/CoreSession.ets');
  assert.match(session, /if \(desktopPreviewConnector !== null\) \{[\s\S]*?await desktopPreviewConnector\(client, context\);[\s\S]*?finally \{\s*previewStart = null;/);
  assert.match(session, /const want: Want = \{[\s\S]*?abilityName: 'ClashVpnAbility',[\s\S]*?previewOnly: true/);
  assert.match(session, /await vpnExtension\.startVpnExtensionAbility\(want\);[\s\S]*?await connectCore\(client, context\)/);
  assert.match(read('../../../../entry/src/main/resources/base/profile/main_pages.json'), /"pages\/DesktopShell"/);
});

test('desktop backup offline gate is registered only for 2in1, fails closed on uncertain core state and is cleared on teardown', () => {
  const backup = read('service/BackupService.ets');
  assert.match(backup, /export type BackupExtraOfflineGuard = \(\) => Promise<void>;/);
  assert.match(backup, /let extraOfflineGuard: BackupExtraOfflineGuard \| null = null;/);
  assert.match(backup, /export function setBackupExtraOfflineGuard\(guard: BackupExtraOfflineGuard \| null\): void \{\s*extraOfflineGuard = guard;\s*\}/);
  assert.match(backup, /private async assertOffline\(\): Promise<void> \{[\s\S]*?await isOwnVpnActive\(\) !== false[\s\S]*?if \(extraOfflineGuard !== null\) await extraOfflineGuard\(\);/);
  assert.equal((backup.match(/await this\.assertOffline\(\)/g) || []).length, 2, 'checked before restore and inside the settings/profile commit callback');
  const core = read('desktop/DesktopCoreService.ets');
  const gate = core.slice(core.indexOf('async assertOfflineForRestore()'), core.indexOf('init(context: common.UIAbilityContext)'));
  assert.match(gate, /if \(this\.isBusy\(\) \|\| this\.snapshot\.phase === 'connected' \|\| isDesktopLocalHostSuspended\(\) \|\| this\.tunHandoffPending\) \{\s*throw new Error\('backup_requires_offline'\);\s*\}/);
  assert.match(core, /private localListenerMayBeActive: boolean = false;/);
  assert.match(gate, /if \(this\.client\.getState\(\) !== ClashClientState\.Connected\) \{\s*if \(this\.localListenerMayBeActive\) throw new Error\('backup_requires_offline'\);\s*return;\s*\}/, 'a lost RPC channel must not prove an unconfirmed local listener is offline');
  assert.match(gate, /const raw = await this\.client\.request\(RpcMethod\.QueryTunnelState, \[\], 2000\);/);
  assert.match(gate, /catch \(_\) \{\s*throw new Error\('backup_requires_offline'\);\s*\}/, 'unknown kernel state must not be treated as offline');
  assert.match(gate, /if \(parsed === null \|\| typeof parsed !== 'object'\) throw new Error\('backup_requires_offline'\);\s*tunnel = parsed as TunnelStatePayload;/, 'a non-object response must not be treated as offline');
  assert.match(gate, /if \(tunnel\.localRunning !== false \|\| tunnel\.running !== false\) throw new Error\('backup_requires_offline'\);\s*this\.localListenerMayBeActive = false;/, 'only explicit false for both kernel access paths clears the uncertainty marker');
  const local = core.slice(core.indexOf('async connectLocal()'), core.indexOf('async connectTun()'));
  assert.match(local, /this\.localListenerMayBeActive = true;\s*(?:\/\/[^\n]*\n\s*)*const raw = await this\.client\.request\(RpcMethod\.StartLocalProxy/, 'the marker is armed before the listener start RPC');
  assert.match(local, /await this\.client\.request\(RpcMethod\.StopLocalProxy, \[\], 3000\);\s*this\.localListenerMayBeActive = false;\s*\} catch \(_\)/, 'failed start clears uncertainty only after the stop RPC succeeds');
  const disconnect = core.slice(core.indexOf('async disconnect()'), core.indexOf('async switchTo('));
  assert.match(disconnect, /JSON\.parse\(await this\.client\.request\(RpcMethod\.StopLocalProxy, \[\], 8000\)\)[\s\S]*?if \(stopped\.running !== false\) throw new Error\('DESKTOP_LOCAL_STOP_NOT_CONFIRMED'\);\s*this\.localListenerMayBeActive = false;/, 'disconnect clears uncertainty only after positive stop confirmation');
  const refresh = core.slice(core.indexOf('async refreshOnce()'));
  assert.match(refresh, /if \(!localActive && !tunActive\) \{\s*this\.localListenerMayBeActive = false;/);
  assert.match(refresh, /if \(localActive\) this\.localListenerMayBeActive = true;/, 'an observed running listener restores the marker even after UI/process reattachment');
  const release = core.slice(core.indexOf('private async releaseForExit()'), core.indexOf('private publish('));
  assert.match(release, /this\.client\.getState\(\) === ClashClientState\.Connected && this\.localListenerMayBeActive/);
  const entry = read('entryability/EntryAbility.ets');
  assert.match(entry, /if \(this\.desktopDesignPreview\) \{[\s\S]*?desktopCore\.init\(this\.context\);\s*setBackupExtraOfflineGuard\(async \(\): Promise<void> => \{ await desktopCore\.assertOfflineForRestore\(\); \}\);/);
  assert.match(entry, /if \(this\.desktopDesignPreview\) \{[\s\S]*?setBackupExtraOfflineGuard\(null\);[\s\S]*?desktopCore\.dispose\([^)]*\);/);
  assert.equal((entry.match(/setBackupExtraOfflineGuard\(/g) || []).length, 2, 'one registration and one teardown; never registered on the mobile path');
});

test('desktop ciphertext stays outside reactive state and backup guidance covers local proxy and VPN', () => {
  const page = read('desktop/SettingsPage.ets');
  assert.match(page, /private encryptedBackup: Uint8Array \| null = null;/);
  assert.doesNotMatch(page, /@State\s+private\s+encryptedBackup/);
  assert.match(page, /this\.encryptedBackup\.fill\(0\);\s*this\.encryptedBackup = null;/);
  assert.match(page, /this\.encryptedBackup\.fill\(0\);\s*this\.encryptedBackup = null;/, 'discard/reselect path zeroes ciphertext');
  assert.match(page, /const doc: BackupDocument = await service\.importBytes\(encrypted, this\.restorePassword\);\s*encrypted\.fill\(0\);\s*this\.encryptedBackup = null;/, 'successful decryption zeroes ciphertext before showing the preview');
  const zhOffline = page.match(/需要完全离线：[^']+/)?.[0] || '';
  assert.match(zhOffline, /本地代理或 VPN/);
  assert.match(page, /The offline gate is enforced by the backup service together with the desktop core/);
  assert.match(page, /不会自动连接 VPN 或启动本地代理/);
});

test('traffic ledger begins with consented desktop service lifetime and not TrafficPage mount; final sampling precedes actual disconnect', () => {
  const entry=read('entryability/EntryAbility.ets');
  const start=entry.slice(entry.indexOf('private startPrivacyBusiness()'),entry.indexOf('onNewWant('));
  assert.match(start,/desktopCore\.init\(this\.context\);[\s\S]*?desktopTrafficLedger\.start\(this\.context\)/);
  assert.match(start,/desktopCore\.setFinalTrafficSample\([\s\S]*?desktopTrafficLedger\.finalSampleBeforeDisconnect/);
  assert.doesNotMatch(read('desktop/TrafficPage.ets'),/desktopTrafficLedger\.start/);
  const core=read('desktop/DesktopCoreService.ets');
  const disconnect=core.slice(core.indexOf('async disconnect()'),core.indexOf('async switchTo('));
  assert.ok(disconnect.indexOf('await this.captureFinalTraffic()')<disconnect.indexOf("phase: 'disconnecting'"));
  assert.match(entry,/desktopTrafficLedger\.stop\(\)[\s\S]*?desktopCore\.dispose\([^)]*\)/);
  // 延迟清理必须只在会话代际未变时生效：代际在 await 之前同步捕获，并原样传给 dispose。
  assert.match(entry,/const closingGeneration: number = desktopCore\.currentGeneration\(\);[\s\S]*?desktopTrafficLedger\.stop\(\)[\s\S]*?desktopCore\.dispose\(closingGeneration\)/);
  assert.match(core,/dispose\(expectedGeneration: number = -1\): void \{\s*if \(expectedGeneration >= 0 && expectedGeneration !== this\.sessionGeneration\) return;/);
  assert.match(core,/init\(context: common\.UIAbilityContext\): void \{\s*this\.sessionGeneration\+\+;/);
});

test('actual monitor snapshot handler cancels active probes immediately on same-identity phase loss',()=>{
  const source=read('desktop/MonitorPage.ets');
  const methods=source.slice(source.indexOf('  private routeIdentity('),source.indexOf('  private canStartProbe('))+
    source.slice(source.indexOf('  private handleSnapshot('),source.indexOf('  private freezeOutcome('));
  const M=new Function(plain('class Harness {\n'+methods+'\n}')+';return Harness;')();
  for(const phase of ['connecting','disconnecting','error','disconnected']){
    const h=new M(); const snap={phase:'connected',kind:'tun',port:0,startedAt:1,profileId:'p',mode:'rule',selectedRoute:'g'};
    Object.assign(h,{snap,lastRouteIdentity:h.routeIdentity(snap),logCoreReady:true,probeRunning:true,probeSession:{},wantsLogs:()=>false});
    let cancelled=0;h.invalidateProbeForRouteChange=()=>{cancelled++;h.probeRunning=false;h.probeSession=null;};
    h.handleSnapshot({...snap,phase}); assert.equal(cancelled,1,phase);
    h.handleSnapshot({...snap,phase}); assert.equal(cancelled,1,'repeated unready snapshots must be inert');
  }
});
test('unknown confirmed-route fields prevent website probing until the route is ready',()=>{
  const source=read('desktop/MonitorPage.ets');
  const method=source.slice(source.indexOf('  private probeRouteValid('),source.indexOf('  private canStartProbe('));
  const M=new Function(plain('class Harness {\n'+method+'\n}')+';return Harness;')();
  const h=new M();const snap={phase:'connected',kind:'local',port:7890,startedAt:1,profileId:'p',mode:'rule',selectedRoute:'g'};
  h.snap=snap;assert.equal(h.probeRouteValid(),true);
  for(const bad of [{profileId:''},{mode:''},{selectedRoute:''},{startedAt:0},{port:0},{phase:'disconnecting'}]){
    h.snap={...snap,...bad};assert.equal(h.probeRouteValid(),false,JSON.stringify(bad));
  }
});
test('applied preview read is gated, releases lease, and never restarts a disconnected host',async()=>{
  const source=read('service/CoreSession.ets');
  const method=source.slice(source.indexOf('export async function queryDesktopAppliedProfile('));
  const calls=[];let restoring=false,lease=1,state='offline',owns=true;
  const client={getState:()=>state,request:async()=>{calls.push('rpc');return JSON.stringify({profileId:'p'});}};
  const run=new Function('isProfileRestoreInProgress','tryAcquireProfileLease','releaseProfileLease','ownsProfileLease','ClashClient','ClashClientState','RpcMethod','I18n',
    plain(method)+';return queryDesktopAppliedProfile;')(()=>restoring,()=>lease,()=>calls.push('release'),()=>owns,{getInstance:()=>client},{Connected:'connected'},{QueryAppliedProfile:1},{t:x=>x});
  assert.equal((await run({})).request,null);assert.deepEqual(calls,['release']);
  restoring=true;await assert.rejects(run({}),/backup_requires_offline/);restoring=false;
  lease=0;await assert.rejects(run({}),/subscription_operation_busy/);lease=1;
  state='connected';owns=false;await assert.rejects(run({}),/subscription_operation_busy/);
  owns=true;assert.equal((await run({})).profileId,'p');assert.deepEqual(calls,['release','release','rpc','release']);
});

test('desktop help uses native hover tips with click fallback and no permanent traffic scope wall',()=>{
  const help=read('desktop/DesktopHelpTip.ets');
  assert.match(help,/bindTips\(this\.opened \? '' : this\.message/);
  assert.match(help,/bindPopup\(this\.opened/);
  assert.match(help,/focusable\(true\)/);
  assert.match(help,/accessibilityDescription\(this\.message\)/);
  const traffic=read('desktop/TrafficPage.ets');
  assert.match(traffic,/DesktopHelpTip\(\{ message: L\(this.lang, '仅统计本机 ClashH/);
  assert.doesNotMatch(traffic,/Text\(L\(this.lang, '口径说明'/);
  assert.match(traffic,/if \(this.hourlyRolledNotice\(\)\) \{/);
  assert.match(traffic,/this\.confirmClearSelectedRange\(\)/);
});


test('desktop sidebar permanently displays actual connection phase; mascot is not exposed in this preview', () => {
  const shell = read('pages/DesktopShell.ets');
  const status = shell.slice(shell.indexOf('private statusColor()'), shell.indexOf('private go('));
  assert.match(status, /phase === 'connected'\) return this\.p\(\)\.success/);
  assert.match(status, /phase === 'checking'[^\n]+phase === 'connecting'[^\n]+phase === 'disconnecting'[^\n]+warning/);
  assert.match(status, /return this\.p\(\)\.danger/);
  assert.match(shell, /backgroundColor\(this\.statusColor\(\)\)/);
  assert.match(shell, /accessibilityText\(this\.statusText\(\)\)/);
  assert.match(shell, /desktopCore\.subscribe\(this\.coreListener\)/);
  assert.doesNotMatch(shell, /DesktopCatPet|setPetEnabled|petEnabled/);
});
