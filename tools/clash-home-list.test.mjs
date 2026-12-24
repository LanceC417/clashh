import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { stripTypeScriptTypes } from 'node:module';
import test from 'node:test';

const source = readFileSync(new URL('../entry/src/main/ets/viewmodel/HomeProxyListDataSource.ets', import.meta.url), 'utf8');
const DataSource = new Function(stripTypeScriptTypes(source.replace(/^import .*;\n/gm, '').replace(/\bexport /g, '')) +
  '\nreturn HomeProxyListDataSource;')();

function fixture(count = 5000) {
  const names = Array.from({ length: count }, (_, i) => `Synthetic node ${i}`);
  const groups = ['GLOBAL', 'Select'].map(name => ({ name, all: names, now: names[0], type: 'Selector' }));
  const data = new DataSource();
  const events = { reloads: 0, changes: [] };
  data.registerDataChangeListener({ onDataReloaded() { events.reloads++; }, onDataChange(i) { events.changes.push(i); } });
  const delays = {};
  let probes = 0;
  const update = (open = new Set(['GLOBAL', 'Select']), testing = '') => {
    probes = 0;
    data.update(groups, {}, open, testing, name => { probes++; return delays[name] ?? { state: 'unknown', value: -1 }; });
  };
  return { data, groups, names, events, delays, update, probes: () => probes };
}

test('large collapsed subscriptions keep only group headers; expansion retains every node', () => {
  const f = fixture();
  f.update(new Set());
  assert.equal(f.data.totalCount(), 5);
  assert.equal(f.probes(), 0);
  f.update();
  assert.equal(f.data.totalCount(), 10005);
  assert.equal(f.probes(), 5000, 'resolve shared node latency only once per update');
  assert.equal(new Set(Array.from({ length: f.data.totalCount() }, (_, i) => f.data.getData(i).id)).size, 10005);
});

test('unchanged polling retains keys and emits no row updates', () => {
  const f = fixture(); f.update();
  const before = f.data.getData(4);
  f.events.reloads = 0; f.events.changes = [];
  f.update();
  assert.equal(f.events.reloads, 0);
  assert.deepEqual(f.events.changes, []);
  assert.equal(f.data.getData(4), before);
});

test('one latency result updates only its two occurrences across a large subscription', () => {
  const f = fixture(); f.update();
  f.events.reloads = 0; f.events.changes = [];
  f.delays[f.names[42]] = { state: 'fresh', value: 123 };
  f.update();
  assert.equal(f.events.reloads, 0);
  assert.equal(f.events.changes.length, 2);
  for (const index of f.events.changes) {
    const item = f.data.getData(index);
    assert.equal(item.name, f.names[42]);
    assert.equal(item.delay, 123);
    assert.equal(item.revision, 1);
  }
});

test('selection changes refresh the header and both affected node rows without rebuilding the group', () => {
  const f = fixture(); f.update(new Set(['GLOBAL']));
  f.events.reloads = 0; f.events.changes = [];
  f.groups[0].now = f.names[42];
  f.update(new Set(['GLOBAL']));
  assert.equal(f.events.reloads, 0);
  assert.equal(f.events.changes.length, 3);
  assert.equal(f.data.getData(4).selected, false);
  assert.equal(f.data.getData(46).selected, true);
});

test('switching subscriptions discards old node identities and preserves final card rounding', () => {
  const f = fixture(); f.update();
  f.groups.splice(0, 2, { name: 'New group', all: ['Different node'], now: 'Different node' });
  f.update(new Set(['New group']));
  assert.equal(f.data.totalCount(), 5);
  assert.equal(f.data.getData(4).name, 'Different node');
  assert.equal(f.data.getData(4).last, true);
});

test('startup snapshot keeps only collapsed group routes and live data replaces it',()=>{
  const f=fixture(2);
  const route={main:true,pinned:true,canPin:true,follows:false,followers:3,exit:'SG',dynamic:false};
  const group={name:'Main',all:['SG','hidden-node'],now:'SG',type:'Selector'};
  f.data.update([group],{},new Set(['Main']),'Main',()=>({state:'fresh',value:12345}),new Map([['Main',route]]));
  const body=f.data.snapshot('rule');
  assert.doesNotMatch(body,/hidden-node|12345/);
  const cold=new DataSource();
  assert.equal(cold.preview(body),'rule');
  assert.equal(cold.totalCount(),4);
  assert.equal(cold.getData(3).expanded,false);
  assert.equal(cold.getData(3).testing,false);
  assert.equal(cold.getData(3).route.followers,3);
  cold.update([{...group,now:'HK'}],{},new Set(),'',()=>{});
  assert.equal(cold.getData(3).current,'HK');
  assert.equal(cold.preview('{"mode":"global","groups":[{}]}'),'');
  assert.equal(cold.getData(3).current,'HK');
});
