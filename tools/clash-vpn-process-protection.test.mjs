import test from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';

const file = path => readFileSync(new URL('../' + path, import.meta.url), 'utf8');

test('HarmonyOS requires process protection before any forwarding listener can start', () => {
  const src = file('entry/src/main/ets/entryability/ClashVpnAbility.ets');
  const start = src.slice(src.indexOf('private async startCore('), src.indexOf('private async waitForNativeTunnel('));
  assert.match(start, /await this\.protectProcess\(\);\s*\} catch \(_\) \{\s*throw new Error\([^\n]*TUN-PROTECT/);
  assert.ok(start.indexOf('await this.protectProcess()') < start.indexOf('startListener()'));
  assert.ok(start.indexOf('startListener()') < start.indexOf('startTun(tunFd)'));
  assert.ok(start.indexOf('await this.waitForNativeTunnel()') < start.indexOf('this.running = true'));
  assert.match(start, /await super\.stopVpn\(\);\n\s*await this\.clearProtectionIfVpnGone\(\);\n\s*throw new Error/);
  assert.doesNotMatch(start, /setFdMap/);
  assert.ok(start.indexOf('installSocketProtection(') < start.indexOf('this.getTunFd()'));
  assert.match(src, /await this\.protect\(fd\)/);
  assert.match(src, /completeSocketProtection\(id, confirmed\)/);

  const service = file('proxy_core/src/main/ets/core/ClashVpnService.ets');
  assert.match(service, /await this\.vpnConnection\.protectProcessNet\(\)/);
});

test('native startup stays synchronous while outbound protection uses a threadsafe bridge', () => {
  const entry = file('proxy_core/src/flclash/main_cgo.go');
  const startup = entry.slice(entry.indexOf('func startTun('), entry.indexOf('func getTunStartupStatus('));
  assert.match(startup, /return StartTUN\(int\(tunFd\)\)/);
  assert.doesNotMatch(startup, /ThreadsafeFunction|ValueOf|markSocket/);
  assert.doesNotMatch(file('proxy_core/src/flclash/hub.go'), /initSocketHook|removeSocketHook/);
  assert.doesNotMatch(file('proxy_core/src/flclash/lib_linux.go'), /DefaultSocketHook|fdWaiters/);
  assert.match(entry, /dialer\.DefaultSocketHook = protectOutboundSocket/);
  const bridge = file('proxy_core/src/flclash/socket_protection_ohos.go');
  assert.match(bridge, /napi_create_threadsafe_function/);
  assert.match(bridge, /F_DUPFD_CLOEXEC/);
});

test('VPN DNS still goes to the virtual resolver without replacing proxy policy', () => {
  const service = file('proxy_core/src/main/ets/core/ClashVpnService.ets');
  const src = file('entry/src/main/ets/entryability/ClashVpnAbility.ets');
  assert.match(service, /dnsAddresses: \[DEFAULT_DNS\]/);
  assert.match(src, /'dns-hijack'\] = \['any:53', 'tcp:\/\/any:53'\]/);
  assert.match(src, /hasUsableDns\(rawConfig\['dns'\]\)/);
  assert.match(src, /rawConfig\['mode'\] = appliedMode/);
});
