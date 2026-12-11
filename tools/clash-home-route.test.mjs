import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { stripTypeScriptTypes } from 'node:module';
import test from 'node:test';

const src = readFileSync(new URL('../entry/src/main/ets/viewmodel/HomeViewModel.ets', import.meta.url), 'utf8');
const begin = src.indexOf('  private findCurrentNode(');
const end = src.indexOf('  /**', begin);
assert.ok(begin >= 0 && end > begin, 'expected HomeViewModel route display methods');
const model = new Function(stripTypeScriptTypes(
  'class Fixture {\n' + src.slice(begin, end) + '\n}'
) + '\nreturn new Fixture();')();
const proxies = {
  'rule-group': { name: 'rule-group', now: 'other-node', all: ['other-node'] },
  'global-group': { name: 'global-group', now: 'global-node', all: ['global-node'] },
  GLOBAL: { name: 'GLOBAL', now: 'global-group', all: ['DIRECT', 'global-group'] }
};

test('home uses the actual GLOBAL selection and unwraps nested groups', () => {
  assert.equal(model.findCurrentNode({ mode: 'global', proxies }), 'global-node');
});
test('home shows the built-in direct route in direct mode, not a saved proxy', () => {
  assert.equal(model.findCurrentNode({ mode: 'direct', proxies }), 'DIRECT');
});
test('home keeps the rule-selection display in rule mode', () => {
  assert.equal(model.findCurrentNode({ mode: 'rule', proxies }), 'other-node');
});
