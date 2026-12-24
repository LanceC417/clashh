import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { stripTypeScriptTypes } from 'node:module';
import test from 'node:test';

const read = path => readFileSync(new URL('../entry/src/main/ets/' + path, import.meta.url), 'utf8');
const plain = source => stripTypeScriptTypes(source.replace(/^import .*;\n/gm, '').replace(/\bexport /g, ''));
const { isDesktopDevice, useDesktopRail, useDesktopSplit, DESKTOP_RAIL_WIDTH, DESKTOP_OVERVIEW_WIDTH, desktopOverviewWidth, desktopProxyWidth } =
  new Function(plain(read('common/DesktopLayout.ts')) +
    ';return { isDesktopDevice,useDesktopRail,useDesktopSplit,DESKTOP_RAIL_WIDTH,DESKTOP_OVERVIEW_WIDTH,desktopOverviewWidth,desktopProxyWidth };')();
const Source = new Function(plain(read('viewmodel/HomeProxyListDataSource.ets')) +
  ';return HomeProxyListDataSource;')();

test('only Harmony PC/2in1 enables desktop navigation, not wide mobile/tablet', () => {
  for (const device of ['default', 'phone', 'tablet', 'unknown']) {
    assert.equal(isDesktopDevice(device), false);
    for (const width of [332, 600, 840, 1200, 1920]) {
      assert.equal(useDesktopRail(isDesktopDevice(device), width), false);
      assert.equal(useDesktopSplit(isDesktopDevice(device), width), false);
    }
  }
  assert.equal(isDesktopDevice('2in1'), true);
});
test('narrow, rail and split modes switch with exact live-window thresholds', () => {
  for (const [width, rail, split] of [[332,false,false],[839,false,false],[840,true,false],
    [1039,true,false],[1040,true,true],[1199,true,true],[1200,true,true],[1920,true,true],[600,false,false]]) {
    assert.equal(useDesktopRail(true,width),rail);
    assert.equal(useDesktopSplit(true,width),split);
  }
  assert.equal(useDesktopRail(true,NaN),false);
  assert.equal(useDesktopSplit(true,Infinity),false);
  // 1200vp leaves room for the overview, 16vp column gap, side padding and proxy actions.
  assert.ok(1200-DESKTOP_RAIL_WIDTH-DESKTOP_OVERVIEW_WIDTH-16-40>=560);
  assert.ok(1040-DESKTOP_RAIL_WIDTH-desktopOverviewWidth(1040)-16-40>=480);
  assert.equal(desktopOverviewWidth(1100),300);
  assert.equal(desktopOverviewWidth(1200),360);
  for (const width of [1040, 1100, 1200, 1920, 4000]) {
    assert.equal(desktopProxyWidth(width)+desktopOverviewWidth(width)+16+40, Math.min(width-DESKTOP_RAIL_WIDTH,1440));
    assert.ok(desktopProxyWidth(width)>=480);
  }
});
test('resizing preserves a single proxy data source and only separates the overview', () => {
  const data=new Source(); const events={reload:0,changes:[]};
  data.registerDataChangeListener({onDataReloaded(){events.reload++;},onDataChange(i){events.changes.push(i);}});
  const group={name:'GLOBAL',all:['A','B'],now:'A'}; let delay=-1;
  const update=()=>data.update([group],{},new Set(['GLOBAL']),'',name=>({state:name==='B'&&delay>=0?'fresh':'unknown',value:name==='B'?delay:-1}));
  update(); assert.equal(data.totalCount(),6);
  const original=data.getData(5); events.reload=0;
  data.setSeparateOverview(true); assert.equal(events.reload,1);assert.equal(data.totalCount(),5);
  assert.equal(data.getData(0).kind,'mode');assert.equal(data.getData(4),original);
  delay=80;update();assert.deepEqual(events.changes,[4]);assert.equal(data.getData(4).delay,80);
  data.setSeparateOverview(true);assert.equal(events.reload,1);
  data.setSeparateOverview(false);assert.equal(data.getData(0).kind,'overview');assert.equal(data.getData(5).delay,80);
});
test('sidebar and Dock use one active page tree and the existing deep-link path', () => {
  const index=read('pages/Index.ets');
  for(const component of ['HomePage','ConfigurationPage','MorePage']) assert.equal((index.match(new RegExp(component+'\\(\\{','g'))??[]).length,1);
  assert.match(index,/if \(this\.desktopRail\(\)\) return false/);
  assert.match(index,/this\.measureWindow\(area\)/);
  assert.match(index,/private onOpenHome\(\): void \{\s*this\.currentIndex = TAB_HOME/);
  assert.match(index,/\.focusable\(true\)/);
});
test('PC explicit configuration actions reuse validated swipe operation methods, mobile still uses swipe', () => {
  const config=read('pages/ConfigurationPage.ets');
  assert.match(config,/if \(DESKTOP_DEVICE\) \{\s*this\.DesktopProfileActions\(p\)/);
  const desktop=config.slice(config.indexOf('private DesktopProfileActions'),config.indexOf('  ProfileCard('));
  for(const name of ['edit','update','delete']) assert.match(desktop,new RegExp("profileSwipeAction\\(p, '"+name+"'\\)"));
  assert.match(desktop,/toggleProfilePin\(p\)/);
  assert.match(desktop,/p\.type === ProfileType\.Remote/);
  assert.match(desktop,/!this\.hasRescue\(p\.uid\)/);
  assert.match(config,/\.swipeAction\(this\.profileSwipeOptions\(p\)\)/);
  assert.match(config,/this\.profiles\.length > 0 && !DESKTOP_DEVICE/);
});
test('overview & proxy list render side by side without another view model', () => {
  const proxy=read('components/HomeProxySection.ets');
  assert.match(proxy,/this\.rows\.setSeparateOverview\(this\.splitOverview\)/);
  assert.equal((proxy.match(/new ProxyViewModel\(/g)??[]).length,1);
  assert.match(proxy,/LazyForEach\(this\.rows/);
  assert.match(proxy,/\.scrollBar\(DESKTOP_DEVICE \? BarState.Auto : BarState.Off\)/);
});
test('custom keyboard activation consumes only PC Enter/Space, and fires once on key-up', () => {
  const code=plain(read('common/DesktopDevice.ets'));
  const keyCode={KEYCODE_ENTER:2054,KEYCODE_NUMPAD_ENTER:2119,KEYCODE_SPACE:2050};
  const keyType={Down:0,Up:1};
  const activate=deviceType=>new Function('deviceInfo','isDesktopDevice','KeyCode','KeyType',
    code+';return desktopActivate;')({deviceType},isDesktopDevice,keyCode,keyType);
  let count=0;const action=()=>count++;
  for(const key of Object.values(keyCode)){
    assert.equal(activate('2in1')({keyCode:key,type:0},action),true);
    assert.equal(activate('2in1')({keyCode:key,type:0},action),true);
    assert.equal(activate('2in1')({keyCode:key,type:1},action),true);
  }
  assert.equal(count,3);
  assert.equal(activate('2in1')({keyCode:999,type:1},action),false);
  assert.equal(activate('tablet')({keyCode:2054,type:1},action),false);
  assert.equal(count,3);
});
