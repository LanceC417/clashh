import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { stripTypeScriptTypes } from 'node:module';
import test from 'node:test';

// 本轮能力补全的纯函数/静态契约回归；真实网络、关系型数据库与平台扩展须在最终设备验收中验证。
const root = new URL('../entry/src/main/ets/', import.meta.url);
const read = path => readFileSync(new URL(path, root), 'utf8');
const plain = source => stripTypeScriptTypes(source.replace(/^import .*;\n/gm, '').replace(/\bexport /g, ''));

test('desktop site catalog exposes five categories and 34 distinct real public HTTPS targets', () => {
  const catalog = new Function(plain(read('desktop/DesktopSiteCatalog.ets')) + ';return { MONITOR_TARGETS, PROBE_CATEGORIES };')();
  const { MONITOR_TARGETS: targets, PROBE_CATEGORIES: categories } = catalog;
  assert.deepEqual(categories.map(c => c.id), ['productivity', 'social', 'ai', 'media', 'common']);
  assert.equal(targets.length, 34);
  assert.equal(new Set(targets.map(t => t.id)).size, 34, 'stable unique target ids');
  assert.equal(new Set(targets.map(t => t.url)).size, 34, 'distinct target URLs');
  const count = Object.fromEntries(categories.map(c => [c.id, 0]));
  for (const target of targets) {
    assert.ok(Object.hasOwn(count, target.category), target.id + ' uses a declared category');
    count[target.category] += 1;
    assert.ok(target.nameZh.length > 0 && target.nameEn.length > 0, 'bilingual display names');
    const url = new URL(target.url);
    assert.equal(url.protocol, 'https:');
    assert.equal(url.hostname, target.host);
    assert.equal(url.username, '');
    assert.equal(url.password, '');
    assert.equal(url.search, '');
    assert.equal(url.hash, '');
    assert.match(target.host, /^(?:[a-z0-9](?:[a-z0-9-]*[a-z0-9])?\.)+[a-z]{2,}$/i);
    assert.notEqual(target.host, 'localhost');
  }
  assert.deepEqual(count, { productivity: 7, social: 7, ai: 6, media: 7, common: 7 });
});

test('desktop site probing does not schedule background requests or relax manual/account-free constraints', () => {
  const monitorPage = read('desktop/MonitorPage.ets');
  const service = read('desktop/DesktopMonitorService.ets');
  const catalog = read('desktop/DesktopSiteCatalog.ets');
  // 目录仅声明数据，模块求值时不能自行探测或引用网络 API。
  assert.equal(/http\.|fetch\(|socket\.|setInterval\(/.test(catalog), false);
  // ProbeSession 请求选项：仅 GET，不跟随重定向，不缓存响应，不附加 Cookie/凭据/自定义头。
  assert.match(service, /method:\s*http\.RequestMethod\.GET/);
  assert.match(service, /usingCache:\s*false/);
  assert.match(service, /reuseConnections:\s*false/);
  assert.match(service, /maxRedirects:\s*0/);
  assert.match(service, /maxLimit:\s*2\s*\*\s*1024\s*\*\s*1024/);
  assert.doesNotMatch(service, /RequestMethod\.POST/);
  assert.doesNotMatch(service, /headers\s*:/);
  assert.doesNotMatch(service, /setInterval\(|setTimeout\(/);
  assert.match(service, /cancel\(\): void/);
  assert.match(monitorPage, /runProbes\(/);
});
