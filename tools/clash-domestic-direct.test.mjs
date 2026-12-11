import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { stripTypeScriptTypes } from 'node:module';
import test from 'node:test';

const src = readFileSync(new URL('../entry/src/main/ets/service/DomesticDirectRules.ets', import.meta.url), 'utf8');
const apply = new Function(stripTypeScriptTypes(src.replace(/^export /gm, '')) + '\nreturn applyDomesticDirectRules;')();

test('automatic GeoIP rule does not resolve a domain using the local resolver before route selection', () => {
  const result = apply(['DOMAIN,fixture.invalid,PROXY', 'MATCH,PROXY']);
  assert.equal(result.rules[0], 'DOMAIN,fixture.invalid,PROXY');
  assert.ok(result.insertedRules.includes('GEOIP,CN,DIRECT,no-resolve'));
  assert.equal(result.rules.at(-1), 'MATCH,PROXY');
});

test('automatic rule composition preserves the subscription’s explicit resolving GeoIP choice', () => {
  const original = ['GEOSITE,cn,DIRECT', 'GEOIP,CN,DIRECT', 'MATCH,PROXY'];
  const result = apply(original);
  assert.ok(result.rules.includes('GEOIP,CN,DIRECT'));
  assert.equal(result.insertedRules.some(rule => rule.startsWith('GEOIP,')), false);
  assert.deepEqual(result.rules.filter(rule => !result.insertedRules.includes(rule)), original);
});
