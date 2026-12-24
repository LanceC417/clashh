import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { stripTypeScriptTypes } from 'node:module';
import test from 'node:test';

// 电脑端增强的回归契约：只读真实产品源码、在内存中替换系统 SDK。
// 本文件不启动应用、不访问真实扩展、不构建、不安装；实机结果仍是最终验收依据。
const sourceRoot = new URL('../entry/src/main/ets/', import.meta.url);
const read = path => readFileSync(new URL(path, sourceRoot), 'utf8');
const serviceSource = read('desktop/DesktopPlatformService.ets');
const controlsSource = read('desktop/DesktopPlatformControls.ets');
const sharedSource = read('desktop/DesktopPlatformShared.ets');
const extensionSource = read('statusservice/ClashStatusBarAbility.ets');
const panelSource = read('pages/StatusBarPanel.ets');
const withoutModuleSyntax = text => text.replace(/^import[\s\S]*?from\s+'[^']+';\s*$/gm, '').replace(/\bexport /g, '');

// 与本地 API 26 SDK 中的热键键值一致；只注入服务使用的绑定常量。
const KeyCode = Object.freeze({
  KEYCODE_CTRL_LEFT: 2072,
  KEYCODE_SHIFT_LEFT: 2047,
  KEYCODE_H: 2024,
  KEYCODE_1: 2001,
  KEYCODE_2: 2002,
  KEYCODE_3: 2003,
  KEYCODE_4: 2004,
  KEYCODE_5: 2005,
  KEYCODE_6: 2006
});
const shortcutKeys = [
  KeyCode.KEYCODE_H,
  KeyCode.KEYCODE_1,
  KeyCode.KEYCODE_2,
  KeyCode.KEYCODE_3,
  KeyCode.KEYCODE_4,
  KeyCode.KEYCODE_5,
  KeyCode.KEYCODE_6
];

const serviceExecutable = stripTypeScriptTypes(withoutModuleSyntax(serviceSource));
const textLanguageExecutable = stripTypeScriptTypes(withoutModuleSyntax(read('desktop/DesktopTextLanguage.ets')));
const sharedExecutable = stripTypeScriptTypes(withoutModuleSyntax(sharedSource));

function deferred() {
  let resolve;
  let reject;
  const promise = new Promise((res, rej) => { resolve = res; reject = rej; });
  return { promise, resolve, reject };
}

function sdkError(code, message = '') {
  const error = new Error(message);
  error.code = code;
  return error;
}

async function flushMicrotasks(turns = 8) {
  for (let i = 0; i < turns; i += 1) await Promise.resolve();
}

function mockPreferences(data = {}) {
  const names = new Map();
  for (const [name, values] of Object.entries(data.names || {})) names.set(name, new Map(Object.entries(values)));
  const calls = data.calls || [];
  return {
    names, calls,
    async getPreferences(_context, options) {
      calls.push(['prefs.get', options.name]);
      if (data.loadFail) throw sdkError(15500000, 'preference unavailable');
      if (!names.has(options.name)) names.set(options.name, new Map());
      const values = names.get(options.name);
      const pending = new Map();
      return {
        async get(key, fallback) { calls.push(['prefs.read', options.name, key]); if (data.readFail && data.readFail(key)) throw sdkError(15500000, 'read failed'); return values.has(key) ? values.get(key) : fallback; },
        async put(key, value) { calls.push(['prefs.put', options.name, key, value]); pending.set(key, value); },
        async flush() { calls.push(['prefs.flush', options.name]); if (data.saveFail) throw sdkError(15500000, 'flush failed'); for (const [key, value] of pending) values.set(key, value); pending.clear(); }
      };
    }
  };
}

function mockFileIo(data = {}) {
  const files = new Map(Object.entries(data.files || {}));
  const calls = data.calls || [];
  const fdFiles = new Map();
  let nextFd = 1;
  const OpenMode = { READ_ONLY: 0, WRITE_ONLY: 1, CREATE: 2, TRUNC: 3 };
  return {
    OpenMode, files, calls,
    accessSync(path) { calls.push(['file.access', path]); return files.has(path); },
    readTextSync(path) { calls.push(['file.readText', path]); if (!files.has(path)) throw new Error('ENOENT'); return files.get(path); },
    unlinkSync(path) { calls.push(['file.unlink', path]); files.delete(path); },
    async open(path, mode) { calls.push(['file.open', path, mode]); const fd = nextFd++; fdFiles.set(fd, path); files.set(path, ''); return { fd, path }; },
    async write(fd, text) { calls.push(['file.write', fd, text]); const path = fdFiles.get(fd); files.set(path, (files.get(path) || '') + text); return text.length; },
    async fsync(fd) { calls.push(['file.fsync', fd]); },
    async close(file) { calls.push(['file.close', file.fd]); fdFiles.delete(file.fd); },
    async rename(from, to) { calls.push(['file.rename', from, to]); if (data.renameFail) throw sdkError(13900002, 'rename failed'); if (!files.has(from)) throw new Error('ENOENT'); files.set(to, files.get(from)); files.delete(from); }
  };
}

function createPlatformHarness(options = {}) {
  const calls = [];
  const behavior = {
    statusProbe: () => true,
    add: () => {},
    remove: () => {},
    updateMenu: () => {},
    systemHotkeys: () => [],
    hotkeyOn: () => {},
    hotkeyOff: () => {},
    autoSupported: () => true,
    autoStatus: () => true,
    ...options.behavior
  };
  const preferencesMock = options.preferences || mockPreferences();
  const fileMock = options.fileIo || mockFileIo();
  options = { ...options, preferences: preferencesMock, fileIo: fileMock };
  const storage = new Map(Object.entries(options.storage || {}));
  const AppStorage = {
    get(key) { calls.push(['storage.get', key]); return storage.get(key); },
    setOrCreate(key, value) { calls.push(['storage.set', key, value]); storage.set(key, value); return true; }
  };
  const deviceInfo = {
    deviceType: options.deviceType || '2in1',
    sdkApiVersion: options.sdkApiVersion === undefined ? 26 : options.sdkApiVersion,
    apiAvailable(version) {
      calls.push(['device.apiAvailable', version]);
      return options.apiAvailable ? options.apiAvailable(version) : version === '26.0.0';
    }
  };
  const statusBarManager = {
    async isStatusBarCapabilitySupported(ctx) {
      calls.push(['status.probe', ctx]);
      return behavior.statusProbe(ctx);
    },
    addToStatusBar(ctx, item) {
      calls.push(['status.add', ctx, item]);
      return behavior.add(ctx, item);
    },
    removeFromStatusBar(ctx) {
      calls.push(['status.remove', ctx]);
      return behavior.remove(ctx);
    },
    updateStatusBarMenu(ctx, menus) {
      calls.push(['status.updateMenu', ctx, menus]);
      return behavior.updateMenu(ctx, menus);
    }
  };
  const autoApi = {
    isAutoStartupSupported() { calls.push(['autostart.supported']); return behavior.autoSupported(); },
    async getAutoStartupStatusForSelf() { calls.push(['autostart.get']); return behavior.autoStatus(); }
  };
  // 任何未预期的写入/未知接口都会留下证据并抛错，防止测试替身默默接受新调用。
  const autoStartupManager = new Proxy(autoApi, {
    get(target, property) {
      if (typeof property === 'string' && !(property in target)) {
        calls.push(['autostart.unknown', property]);
        throw new Error('unexpected autoStartupManager API: ' + property);
      }
      return Reflect.get(target, property, target);
    }
  });

  const pixels = [];
  const imageSources = [];
  const image = {
    createImageSource(bytes) {
      const id = new Uint8Array(bytes)[0];
      calls.push(['image.createSource', id]);
      const source = {
        id,
        released: false,
        pixel: null,
        async createPixelMap() {
          calls.push(['image.createPixelMap', id]);
          const pixel = {
            id,
            released: false,
            release() {
              pixel.released = true;
              calls.push(['pixel.release', id]);
              return Promise.resolve();
            }
          };
          source.pixel = pixel;
          pixels.push(pixel);
          return pixel;
        },
        async release() {
          source.released = true;
          calls.push(['image.releaseSource', id]);
        }
      };
      imageSources.push(source);
      return source;
    }
  };
  const rawIcons = new Map([
    ['clashh_statusbar_white.png', Uint8Array.of(1)],
    ['clashh_statusbar_black.png', Uint8Array.of(2)]
  ]);
  const context = options.context || {
    filesDir: '/data/storage/el2/base/haps/entry/files',
    resourceManager: {
      getOverrideConfiguration() { return { locale: 'system', colorMode: 1 }; },
      getOverrideResourceManager(config) { calls.push(['resources.override', config.locale]); return { locale: config.locale }; },
      getRawFileContentSync(name) {
        calls.push(['rawfile.read', name]);
        const bytes = rawIcons.get(name);
        if (!bytes) throw sdkError(901, 'missing raw file ' + name);
        return bytes;
      }
    }
  };

  const subscriptions = [];
  // Shared helper tests reuse the same normalized/real persistence semantics without native ArkData.
  if (options.exposeHelpers) options.exposeHelpers({ exports: sharedExecutable, run: (names) => { const args = [mockPreferences(options.preferences || {}), mockFileIo(options.fileIo || {})]; const f = new Function('preferences', 'fileIo', sharedExecutable + '\nreturn { ' + names.join(', ') + ' };'); return f(...args); } });
  const inputConsumer = {
    async getAllSystemHotkeys() { calls.push(['hotkeys.reserved']); return behavior.systemHotkeys(); },
    on(type, opts, callback) {
      calls.push(['hotkeys.on', type, opts, callback]);
      behavior.hotkeyOn(type, opts, callback);
      subscriptions.push({ type, options: opts, callback });
    },
    off(type, opts, callback) {
      calls.push(['hotkeys.off', type, opts, callback]);
      behavior.hotkeyOff(type, opts, callback);
      const index = subscriptions.findIndex(entry => entry.callback === callback);
      if (index >= 0) subscriptions.splice(index, 1);
    }
  };

  const factory = new Function(
    'autoStartupManager', 'deviceInfo', 'KeyCode', 'inputConsumer', 'image', 'statusBarManager', 'AppStorage', 'canIUse', 'preferences', 'fileIo', 'I18n',
    sharedExecutable + '\n' + textLanguageExecutable + '\n' + serviceExecutable + '\nreturn { desktopPlatformService, DESKTOP_HOTKEY_COUNT };'
  );
  const canIUse = capability => {
    assert.equal(capability, 'SystemCapability.PCService.StatusBarManager');
    return options.statusBarSyscap !== false;
  };
  const exported = factory(autoStartupManager, deviceInfo, KeyCode, inputConsumer, image, statusBarManager, AppStorage, canIUse, options.preferences || mockPreferences(), options.fileIo || mockFileIo(),
    { init(manager) { calls.push(['i18n.init', manager.locale]); } });
  const call = name => calls.filter(entry => entry[0] === name);
  const fireHotkey = finalKey => {
    const live = subscriptions.filter(entry => entry.options.finalKey === finalKey);
    for (const entry of live) entry.callback(entry.options);
    return live.length;
  };
  return {
    preferencesMock, fileMock, shared: { executable: sharedExecutable },
    service: exported.desktopPlatformService,
    hotkeyCount: exported.DESKTOP_HOTKEY_COUNT,
    calls, call, behavior, storage, context, pixels, imageSources, subscriptions, fireHotkey
  };
}

// ---------- 设备/API 门槛与状态栏扩展 ----------

test('non-2in1 devices degrade every PC enhancement without touching status-bar, hotkey or auto-startup APIs', async () => {
  const h = createPlatformHarness({ deviceType: 'phone' });
  assert.equal(h.service.state().is2in1, false);
  await h.service.init(h.context);
  const snapshot = h.service.state();
  assert.equal(snapshot.is2in1, false);
  assert.equal(snapshot.statusBarState, 'unavailable');
  assert.equal(snapshot.statusBarMessage, '状态栏扩展仅适用于 2in1 设备');
  assert.equal(snapshot.statusBarRegistered, false);
  assert.equal(snapshot.statusBarBusy, false);
  assert.equal(snapshot.hotkeyState, 'unavailable');
  assert.equal(snapshot.hotkeyActiveCount, 0);
  assert.equal(snapshot.hotkeyBusy, false);
  assert.equal(snapshot.autoStartupState, 'unavailable');
  assert.equal(snapshot.autoStartupSupported, false);
  assert.equal(snapshot.autoStartupEnabled, false);
  assert.equal(snapshot.autoStartupQueried, false);
  assert.equal(snapshot.autoStartupBusy, false);
  for (const name of ['status.probe', 'status.add', 'status.remove', 'rawfile.read', 'hotkeys.reserved', 'hotkeys.on', 'autostart.supported', 'autostart.get']) {
    assert.equal(h.call(name).length, 0, name + ' must stay untouched on non-2in1');
  }
});

test('API 26 status-bar and auto-startup access requires both sdkApiVersion 26 and deviceInfo.apiAvailable(26.0.0)', async () => {
  for (const scenario of [
    { sdkApiVersion: 26, apiAvailable: version => version === '26.0.0' && false, expectLookups: true },
    { sdkApiVersion: 25, apiAvailable: () => true, expectLookups: false }
  ]) {
    const h = createPlatformHarness(scenario);
    await h.service.init(h.context);
    const snapshot = h.service.state();
    assert.equal(snapshot.is2in1, true);
    assert.equal(snapshot.isApi26, false);
    assert.equal(snapshot.statusBarState, 'unavailable');
    assert.match(snapshot.statusBarMessage, /API 26/);
    assert.equal(snapshot.autoStartupState, 'unavailable');
    assert.match(snapshot.autoStartupMessage, /API 26/);
    assert.equal(snapshot.autoStartupSupported, false);
    assert.equal(snapshot.autoStartupQueried, false);
    assert.equal(snapshot.autoStartupBusy, false);
    // 热键属于独立能力，不被 API 26 门槛一并关掉。
    assert.equal(snapshot.hotkeyState, 'available');
    assert.equal(snapshot.hotkeyActiveCount, 7);
    assert.equal(h.call('status.probe').length, 0);
    assert.equal(h.call('rawfile.read').length, 0);
    assert.equal(h.call('autostart.supported').length, 0);
    assert.equal(h.call('autostart.get').length, 0);
    const lookups = h.call('device.apiAvailable').map(entry => entry[1]);
    if (scenario.expectLookups) {
      assert.ok(lookups.length > 0, 'an API 26 SDK still asks the running system whether 26.0.0 is available');
      assert.ok(lookups.every(version => version === '26.0.0'));
    } else {
      assert.deepEqual(lookups, [], 'sdkApiVersion below 26 short-circuits before calling apiAvailable');
    }
  }
});

test('hotkeys require 2in1 and API 14 while remaining independent from the API 26 status-bar and auto-startup gates', async () => {
  const h = createPlatformHarness({ sdkApiVersion: 13 });
  await h.service.init(h.context);
  const snapshot = h.service.state();
  assert.equal(snapshot.is2in1, true);
  assert.equal(snapshot.hotkeyState, 'unavailable');
  assert.equal(snapshot.hotkeyMessage, '全局热键订阅需要 API 14 或更高版本');
  assert.equal(snapshot.hotkeyActiveCount, 0);
  assert.equal(snapshot.hotkeyBusy, false);
  assert.equal(h.call('hotkeys.reserved').length, 0);
  assert.equal(h.call('hotkeys.on').length, 0);
  assert.equal(snapshot.statusBarState, 'unavailable');
  assert.equal(snapshot.autoStartupState, 'unavailable');
});

test('missing PC status-bar system capability never invokes the native API and leaves other capabilities available', async () => {
  const h = createPlatformHarness({ statusBarSyscap: false });
  await h.service.init(h.context);
  const state = h.service.state();
  assert.equal(state.statusBarState, 'unavailable');
  assert.equal(state.statusBarRegistered, false);
  assert.equal(h.call('status.probe').length, 0);
  assert.equal(h.call('status.add').length, 0);
  assert.equal(state.hotkeyActiveCount, 7);
  assert.equal(state.autoStartupState, 'available');
});

test('false or rejected status-bar capability probes degrade only status bar and initialization still reaches autostart and hotkeys', async () => {
  const unsupported = createPlatformHarness({ behavior: { statusProbe: () => false } });
  await unsupported.service.init(unsupported.context);
  let snapshot = unsupported.service.state();
  assert.equal(snapshot.statusBarState, 'unavailable');
  assert.equal(snapshot.statusBarMessage, '系统报告当前设备不支持状态栏接入');
  assert.equal(snapshot.statusBarRegistered, false);
  assert.equal(snapshot.statusBarBusy, false);
  assert.equal(unsupported.call('status.add').length, 0);
  assert.equal(unsupported.call('rawfile.read').length, 0);
  assert.equal(snapshot.autoStartupState, 'available');
  assert.equal(snapshot.autoStartupEnabled, true);
  assert.equal(snapshot.autoStartupQueried, true);
  assert.equal(snapshot.hotkeyState, 'available');
  assert.equal(snapshot.hotkeyActiveCount, 7);

  const rejected = createPlatformHarness({ behavior: { statusProbe: () => { throw sdkError(801, 'not supported'); } } });
  await rejected.service.init(rejected.context);
  snapshot = rejected.service.state();
  assert.equal(snapshot.statusBarState, 'error');
  assert.equal(snapshot.statusBarMessage, '检测状态栏能力失败：当前设备或系统不支持此能力');
  assert.equal(snapshot.statusBarRegistered, false);
  assert.equal(snapshot.statusBarBusy, false);
  assert.equal(rejected.call('status.add').length, 0);
  assert.equal(snapshot.autoStartupState, 'available');
  assert.equal(snapshot.autoStartupQueried, true);
  assert.equal(snapshot.hotkeyState, 'available');
  assert.equal(snapshot.hotkeyActiveCount, 7);
});

test('status-bar registration encodes the real icons, quick panel target and menu, then remove and re-register both work', async () => {
  const h = createPlatformHarness();
  await h.service.init(h.context);
  let snapshot = h.service.state();
  assert.equal(snapshot.statusBarState, 'available');
  assert.equal(snapshot.statusBarRegistered, true);
  assert.equal(snapshot.statusBarBusy, false);
  assert.match(snapshot.statusBarMessage, /^状态栏图标已注册/);
  assert.deepEqual(h.call('rawfile.read').map(entry => entry[1]), ['clashh_statusbar_white.png', 'clashh_statusbar_black.png']);
  assert.deepEqual(h.call('image.createSource').map(entry => entry[1]), [1, 2]);
  assert.deepEqual(h.imageSources.map(source => source.released), [true, true]);
  assert.deepEqual(h.pixels.map(pixel => pixel.released), [false, false]);
  const added = h.call('status.add');
  assert.equal(added.length, 1);
  assert.equal(added[0][1], h.context);
  assert.deepEqual(added[0][2], {
    icons: { white: h.pixels[0], black: h.pixels[1] },
    quickOperation: {
      title: 'ClashH', height: 300, abilityName: 'ClashStatusBarAbility', moduleName: 'entry', loadingStatus: false
    },
    statusBarGroupMenu: [[{
      title: '显示 ClashH',
      menuAction: { abilityName: 'EntryAbility', moduleName: 'entry' }
    }]],
    hoverTips: 'ClashH · Ctrl+Shift+H'
  });

  await h.service.removeStatusBar();
  snapshot = h.service.state();
  assert.equal(snapshot.statusBarRegistered, false);
  assert.equal(snapshot.statusBarState, 'available');
  assert.equal(snapshot.statusBarBusy, false);
  assert.equal(snapshot.statusBarMessage, '已从系统状态栏移除');
  assert.equal(h.call('status.remove').length, 1);
  assert.equal(h.call('status.remove')[0][1], h.context);
  assert.deepEqual(h.pixels.map(pixel => pixel.released), [false, false]);

  await h.service.registerStatusBar();
  snapshot = h.service.state();
  assert.equal(snapshot.statusBarRegistered, true);
  assert.equal(snapshot.statusBarState, 'available');
  assert.equal(snapshot.statusBarBusy, false);
  assert.match(snapshot.statusBarMessage, /^状态栏图标已注册/);
  assert.equal(h.call('status.add').length, 2);
  assert.deepEqual(h.call('rawfile.read').length, 2, 'decoded icons are reused while cached');
  assert.deepEqual(h.call('image.createSource').length, 2);
});

test('status-bar add failure reports the mapped foreground error without claiming registration, and a later retry succeeds', async () => {
  const h = createPlatformHarness();
  h.behavior.add = () => { throw sdkError(1010710004, 'no foreground window'); };
  await h.service.init(h.context);
  let snapshot = h.service.state();
  assert.equal(snapshot.statusBarState, 'error');
  assert.equal(snapshot.statusBarRegistered, false);
  assert.equal(snapshot.statusBarBusy, false);
  assert.equal(snapshot.statusBarMessage, '注册状态栏图标失败：当前无前台窗口，请先显示 ClashH 主窗口后重试');
  assert.equal(h.call('status.add').length, 1);
  assert.equal(snapshot.autoStartupState, 'available');
  assert.equal(snapshot.autoStartupQueried, true);
  assert.equal(snapshot.hotkeyState, 'available');
  assert.equal(snapshot.hotkeyActiveCount, 7);

  h.behavior.add = () => {};
  await h.service.registerStatusBar();
  snapshot = h.service.state();
  assert.equal(snapshot.statusBarState, 'available');
  assert.equal(snapshot.statusBarRegistered, true);
  assert.equal(snapshot.statusBarBusy, false);
  assert.match(snapshot.statusBarMessage, /^状态栏图标已注册/);
  assert.equal(h.call('status.add').length, 2);
  assert.equal(h.call('status.probe').length, 2, 'an errored capability state is re-probed before retry');
  assert.equal(h.call('rawfile.read').length, 2);
});

test('failed status-bar removal preserves registration and the real error even during main-window cleanup', async () => {
  const h = createPlatformHarness();
  await h.service.init(h.context);
  h.behavior.remove = () => { throw sdkError(1010710004, 'no foreground window'); };
  await h.service.removeStatusBar();
  let snapshot = h.service.state();
  assert.equal(snapshot.statusBarRegistered, true);
  assert.equal(snapshot.statusBarState, 'error');
  assert.equal(snapshot.statusBarBusy, false);
  assert.equal(snapshot.statusBarMessage, '移除状态栏图标失败：当前无前台窗口，请先显示 ClashH 主窗口后重试');
  assert.equal(snapshot.hotkeyActiveCount, 7, 'status-bar failure does not tear down shortcuts');

  await h.service.onMainWindowDestroyed();
  snapshot = h.service.state();
  assert.equal(h.call('status.remove').length, 2);
  assert.equal(snapshot.statusBarRegistered, true);
  assert.equal(snapshot.statusBarState, 'error');
  assert.match(snapshot.statusBarMessage, /^移除状态栏图标失败：当前无前台窗口/);
  assert.doesNotMatch(snapshot.statusBarMessage, /已清理/);
  assert.equal(snapshot.hotkeyActiveCount, 0);
});

test('state snapshots are fresh and subscriptions receive transitions until unsubscribed', async () => {
  const h = createPlatformHarness();
  await h.service.init(h.context);
  const first = h.service.state();
  const second = h.service.state();
  assert.notEqual(first, second);
  assert.deepEqual(first, second);
  first.statusBarRegistered = false;
  first.hotkeyActiveCount = 99;
  assert.equal(h.service.state().statusBarRegistered, true, 'mutating a returned snapshot cannot corrupt the service');
  assert.equal(h.service.state().hotkeyActiveCount, 7);

  const seen = [];
  const listener = snapshot => seen.push(snapshot);
  h.service.subscribe(listener);
  assert.equal(seen.length, 1);
  assert.equal(seen[0].statusBarRegistered, true);
  await h.service.removeStatusBar();
  assert.ok(seen.length >= 3, 'busy transition and completion are observed');
  assert.equal(seen.at(-1).statusBarRegistered, false);
  assert.equal(seen.at(-1).statusBarBusy, false);
  const count = seen.length;
  h.service.unsubscribe(listener);
  await h.service.registerStatusBar();
  assert.equal(seen.length, count);
  assert.equal(h.service.state().statusBarRegistered, true);
});

// ---------- 全局快捷键：绑定、逐项降级、回调与释放 ----------

test('hotkey bindings register Ctrl+Shift+H plus digits 1 through 6 in order with non-repeat options', async () => {
  const h = createPlatformHarness();
  assert.deepEqual(h.service.shortcutHints(), ['Ctrl+Shift+H', 'Ctrl+Shift+1', 'Ctrl+Shift+2', 'Ctrl+Shift+3', 'Ctrl+Shift+4', 'Ctrl+Shift+5', 'Ctrl+Shift+6']);
  const hints = h.service.shortcutHints();
  hints.push('mutated');
  assert.equal(h.service.shortcutHints().length, 7, 'hint callers get a copy');

  await h.service.init(h.context);
  const reserved = h.call('hotkeys.reserved');
  const on = h.call('hotkeys.on');
  assert.equal(reserved.length, 1);
  assert.equal(on.length, 7);
  assert.ok(h.calls.findIndex(entry => entry[0] === 'hotkeys.reserved') < h.calls.findIndex(entry => entry[0] === 'hotkeys.on'));
  on.forEach((entry, index) => {
    assert.equal(entry[1], 'hotkeyChange');
    assert.deepEqual(entry[2], {
      preKeys: [KeyCode.KEYCODE_CTRL_LEFT, KeyCode.KEYCODE_SHIFT_LEFT],
      finalKey: shortcutKeys[index],
      isRepeat: false
    });
    assert.equal(typeof entry[3], 'function');
  });
  assert.equal(new Set(on.map(entry => entry[2])).size, 7, 'each binding owns its own options object');
  assert.deepEqual(h.subscriptions.map(entry => entry.options.finalKey), shortcutKeys);
  const snapshot = h.service.state();
  assert.equal(snapshot.hotkeyState, 'available');
  assert.equal(snapshot.hotkeyActiveCount, 7);
  assert.equal(snapshot.hotkeyBusy, false);
  assert.equal(snapshot.hotkeyMessage, '全部全局热键已启用');
});

test('system reservation matching ignores modifier order, and per-combination conflicts keep successful bindings active', async () => {
  const h = createPlatformHarness({
    behavior: {
      systemHotkeys: () => [
        { preKeys: [KeyCode.KEYCODE_SHIFT_LEFT, KeyCode.KEYCODE_CTRL_LEFT], finalKey: KeyCode.KEYCODE_H, isRepeat: false },
        { preKeys: [KeyCode.KEYCODE_CTRL_LEFT], finalKey: KeyCode.KEYCODE_1, isRepeat: false }
      ],
      hotkeyOn: (_type, options) => {
        if (options.finalKey === KeyCode.KEYCODE_1) throw sdkError(401, 'permission denied');
        if (options.finalKey === KeyCode.KEYCODE_2) throw sdkError(4200003);
        if (options.finalKey === KeyCode.KEYCODE_3) throw sdkError(801);
        if (options.finalKey === KeyCode.KEYCODE_4) throw sdkError(4200002);
      }
    }
  });
  await h.service.init(h.context);
  const on = h.call('hotkeys.on');
  assert.deepEqual(on.map(entry => entry[2].finalKey), [KeyCode.KEYCODE_1, KeyCode.KEYCODE_2, KeyCode.KEYCODE_3, KeyCode.KEYCODE_4, KeyCode.KEYCODE_5, KeyCode.KEYCODE_6], 'H is reserved; wrong-modifier system entries do not reserve matching final keys');
  assert.deepEqual(h.subscriptions.map(entry => entry.options.finalKey), [KeyCode.KEYCODE_5, KeyCode.KEYCODE_6]);
  const snapshot = h.service.state();
  assert.equal(snapshot.hotkeyState, 'available');
  assert.equal(snapshot.hotkeyActiveCount, 2);
  assert.equal(snapshot.hotkeyBusy, false);
  assert.equal(snapshot.hotkeyMessage,
    '已启用 2/7 项；Ctrl+Shift+H 已被系统占用；订阅 Ctrl+Shift+1失败（401）：permission denied；' +
    'Ctrl+Shift+2 已被其他应用订阅；Ctrl+Shift+3 当前系统不支持；Ctrl+Shift+4 已被系统占用');
});

test('non-801 reservation lookup failure does not block per-binding hotspot registration', async () => {
  const h = createPlatformHarness();
  h.behavior.systemHotkeys = () => { throw sdkError(401, 'preflight denied'); };
  await h.service.init(h.context);
  assert.equal(h.call('hotkeys.reserved').length, 1);
  assert.equal(h.call('hotkeys.on').length, 7);
  assert.equal(h.subscriptions.length, 7);
  const snapshot = h.service.state();
  assert.equal(snapshot.hotkeyState, 'available');
  assert.equal(snapshot.hotkeyActiveCount, 7);
  assert.equal(snapshot.hotkeyMessage, '全部全局热键已启用');
});

test('when every binding is rejected with 801 hotkeys degrade to unavailable and disabling does not misreport enabled state', async () => {
  const h = createPlatformHarness();
  h.behavior.hotkeyOn = () => { throw sdkError(801, 'unsupported'); };
  await h.service.init(h.context);
  let snapshot = h.service.state();
  assert.equal(h.call('hotkeys.on').length, 7);
  assert.equal(snapshot.hotkeyState, 'unavailable');
  assert.equal(snapshot.hotkeyActiveCount, 0);
  assert.equal(snapshot.hotkeyBusy, false);
  assert.equal(snapshot.hotkeyMessage, '当前设备不支持全局热键订阅');
  await h.service.disableHotkeys();
  snapshot = h.service.state();
  assert.equal(h.call('hotkeys.off').length, 0);
  assert.equal(snapshot.hotkeyState, 'unavailable');
  assert.equal(snapshot.hotkeyMessage, '全局热键已停用');
});

test('when every combination is denied hotkeys enter error with each reason and a later enable retries successfully', async () => {
  const h = createPlatformHarness();
  h.behavior.hotkeyOn = () => { throw sdkError(4200002); };
  await h.service.init(h.context);
  let snapshot = h.service.state();
  assert.equal(snapshot.hotkeyState, 'error');
  assert.equal(snapshot.hotkeyActiveCount, 0);
  assert.equal(snapshot.hotkeyBusy, false);
  const failures = snapshot.hotkeyMessage.split('；');
  assert.equal(failures.length, 7);
  assert.ok(failures.every(message => message.endsWith(' 已被系统占用')));
  assert.equal(h.call('hotkeys.on').length, 7);

  h.behavior.hotkeyOn = () => {};
  await h.service.enableHotkeys();
  snapshot = h.service.state();
  assert.equal(h.call('hotkeys.on').length, 14);
  assert.equal(snapshot.hotkeyState, 'available');
  assert.equal(snapshot.hotkeyActiveCount, 7);
  assert.equal(snapshot.hotkeyMessage, '全部全局热键已启用');
  assert.equal(h.subscriptions.length, 7);
});

test('callbacks reveal the existing window or advance the tab epoch, and a throwing reveal handler is contained', async () => {
  const h = createPlatformHarness({ storage: { 'ClashH.desktop.hotkeyEpoch': 40 } });
  await h.service.enableHotkeys();
  const reveals = [];
  h.service.setWindowRevealHandler(() => reveals.push('show'));
  const before = Date.now();
  assert.equal(h.fireHotkey(KeyCode.KEYCODE_H), 1);
  let snapshot = h.service.state();
  assert.deepEqual(reveals, ['show']);
  assert.equal(snapshot.lastHotkeyAction, 'show');
  assert.ok(snapshot.lastHotkeyAt >= before && snapshot.lastHotkeyAt <= Date.now());
  assert.equal(h.storage.get('ClashH.desktop.hotkeyTab'), undefined);
  assert.equal(h.storage.get('ClashH.desktop.hotkeyEpoch'), 40);

  h.fireHotkey(KeyCode.KEYCODE_4);
  snapshot = h.service.state();
  assert.equal(snapshot.lastHotkeyAction, 'monitor');
  assert.equal(h.storage.get('ClashH.desktop.hotkeyTab'), 'monitor');
  assert.equal(h.storage.get('ClashH.desktop.hotkeyEpoch'), 41);
  h.fireHotkey(KeyCode.KEYCODE_6);
  assert.equal(h.storage.get('ClashH.desktop.hotkeyTab'), 'settings');
  assert.equal(h.storage.get('ClashH.desktop.hotkeyEpoch'), 42);
  h.fireHotkey(KeyCode.KEYCODE_2);
  assert.equal(h.storage.get('ClashH.desktop.hotkeyTab'), 'proxy');
  assert.equal(h.storage.get('ClashH.desktop.hotkeyEpoch'), 43);

  h.service.setWindowRevealHandler(() => { throw new Error('window is gone'); });
  assert.doesNotThrow(() => h.fireHotkey(KeyCode.KEYCODE_H));
  snapshot = h.service.state();
  assert.equal(snapshot.lastHotkeyAction, 'show');
  assert.equal(reveals.length, 1);
  assert.equal(h.storage.get('ClashH.desktop.hotkeyEpoch'), 43);
  h.service.setWindowRevealHandler(() => reveals.push('recovered'));
  h.fireHotkey(KeyCode.KEYCODE_H);
  assert.deepEqual(reveals, ['show', 'recovered'], 'the subscription stays alive after one handler throws');
});

test('rechecking hotkeys keeps every already active shortcut responsive', async () => {
  const h = createPlatformHarness();
  await h.service.enableHotkeys();
  const reveals = [];
  h.service.setWindowRevealHandler(() => reveals.push('show'));
  await h.service.enableHotkeys();
  h.fireHotkey(KeyCode.KEYCODE_H);
  h.fireHotkey(KeyCode.KEYCODE_4);
  assert.deepEqual(reveals, ['show']);
  assert.equal(h.storage.get('ClashH.desktop.hotkeyTab'), 'monitor');
});

test('retrying the missing shortcuts keeps the ones enabled earlier responsive', async () => {
  let rejectDigit = true;
  const h = createPlatformHarness({ behavior: { hotkeyOn: (...args) => {
    if (rejectDigit && JSON.stringify(args).includes(String(KeyCode.KEYCODE_4))) throw sdkError(4200003);
  } } });
  await h.service.enableHotkeys();
  assert.match(h.service.state().hotkeyMessage, /6\/7/);
  rejectDigit = false;
  await h.service.enableHotkeys();
  const reveals = [];
  h.service.setWindowRevealHandler(() => reveals.push('show'));
  h.fireHotkey(KeyCode.KEYCODE_H);
  h.fireHotkey(KeyCode.KEYCODE_4);
  assert.deepEqual(reveals, ['show']);
  assert.equal(h.storage.get('ClashH.desktop.hotkeyTab'), 'monitor');
});

test('disabling releases every active subscription, stale callbacks are ignored, and enabling again restores all seven', async () => {
  const h = createPlatformHarness();
  await h.service.init(h.context);
  const firstOn = h.call('hotkeys.on');
  assert.equal(firstOn.length, 7);
  let reveals = 0;
  h.service.setWindowRevealHandler(() => { reveals += 1; });
  await h.service.disableHotkeys();
  const off = h.call('hotkeys.off');
  assert.equal(off.length, 7);
  for (let i = 0; i < 7; i += 1) {
    assert.equal(off[i][1], 'hotkeyChange');
    assert.deepEqual(off[i][2], firstOn[i][2]);
    assert.equal(off[i][3], firstOn[i][3]);
  }
  assert.equal(h.subscriptions.length, 0);
  let snapshot = h.service.state();
  assert.equal(snapshot.hotkeyActiveCount, 0);
  assert.equal(snapshot.hotkeyState, 'disabled');
  assert.equal(snapshot.hotkeyMessage, '全局热键已停用');
  firstOn[0][3](firstOn[0][2]);
  firstOn[3][3](firstOn[3][2]);
  assert.equal(reveals, 0);
  assert.equal(h.storage.get('ClashH.desktop.hotkeyTab'), undefined);
  assert.equal(h.storage.get('ClashH.desktop.hotkeyEpoch'), undefined);
  assert.equal(h.service.state().lastHotkeyAction, '');

  await h.service.disableHotkeys();
  assert.equal(h.call('hotkeys.off').length, 7, 'repeated disable is a no-op');
  await h.service.enableHotkeys();
  assert.equal(h.call('hotkeys.on').length, 14);
  assert.equal(h.subscriptions.length, 7);
  snapshot = h.service.state();
  assert.equal(snapshot.hotkeyState, 'available');
  assert.equal(snapshot.hotkeyActiveCount, 7);
  assert.equal(snapshot.hotkeyMessage, '全部全局热键已启用');
  firstOn[0][3](firstOn[0][2]);
  firstOn[3][3](firstOn[3][2]);
  assert.equal(reveals, 0, 'callbacks from the previous epoch stay inert after re-enable');
  assert.equal(h.storage.get('ClashH.desktop.hotkeyEpoch'), undefined);
  h.fireHotkey(KeyCode.KEYCODE_H);
  h.fireHotkey(KeyCode.KEYCODE_4);
  assert.equal(reveals, 1);
  assert.equal(h.storage.get('ClashH.desktop.hotkeyTab'), 'monitor');
  assert.equal(h.storage.get('ClashH.desktop.hotkeyEpoch'), 1);
});

test('a failed unregistration keeps only the failed binding active and a retry can finish cleanly', async () => {
  const h = createPlatformHarness();
  await h.service.init(h.context);
  h.behavior.hotkeyOff = (_type, options) => {
    if (options.finalKey === KeyCode.KEYCODE_4) throw sdkError(16000050, 'busy');
  };
  await h.service.disableHotkeys();
  let snapshot = h.service.state();
  assert.equal(h.call('hotkeys.off').length, 7);
  assert.equal(snapshot.hotkeyActiveCount, 1);
  assert.equal(snapshot.hotkeyState, 'error');
  assert.equal(snapshot.hotkeyBusy, false);
  assert.equal(snapshot.hotkeyMessage, '注销 Ctrl+Shift+4失败：系统内部错误，请稍后重试');
  assert.deepEqual(h.subscriptions.map(entry => entry.options.finalKey), [KeyCode.KEYCODE_4]);

  h.behavior.hotkeyOff = () => {};
  await h.service.disableHotkeys();
  snapshot = h.service.state();
  assert.equal(h.call('hotkeys.off').length, 8);
  assert.equal(h.subscriptions.length, 0);
  assert.equal(snapshot.hotkeyActiveCount, 0);
  assert.equal(snapshot.hotkeyState, 'disabled');
  assert.equal(snapshot.hotkeyMessage, '全局热键已停用');
});

// ---------- 主窗口销毁、进程退出与恢复 ----------

test('window-stage destroy releases hotkeys and status bar, clears the reveal owner, and the next init restores both', async () => {
  const h = createPlatformHarness();
  await h.service.init(h.context);
  const firstOn = h.call('hotkeys.on');
  const savedShow = firstOn[0][3];
  const savedMonitor = firstOn[3][3];
  let reveals = 0;
  h.service.setWindowRevealHandler(() => { reveals += 1; });
  await h.service.onMainWindowDestroyed();
  let snapshot = h.service.state();
  assert.equal(h.call('hotkeys.off').length, 7);
  assert.equal(h.call('status.remove').length, 1);
  assert.equal(h.subscriptions.length, 0);
  assert.equal(snapshot.statusBarRegistered, false);
  assert.equal(snapshot.statusBarState, 'available');
  assert.equal(snapshot.statusBarBusy, false);
  assert.equal(snapshot.statusBarMessage, '主窗口已销毁，状态栏图标已清理');
  assert.equal(snapshot.hotkeyActiveCount, 0);
  assert.equal(snapshot.hotkeyState, 'disabled');
  assert.equal(snapshot.hotkeyBusy, false);
  assert.equal(snapshot.hotkeyMessage, '主窗口已销毁，全局热键已释放');
  savedShow({});
  savedMonitor({});
  assert.equal(reveals, 0, 'the reveal handler was cleared before release');
  assert.equal(h.storage.get('ClashH.desktop.hotkeyTab'), undefined);
  assert.equal(h.service.state().lastHotkeyAction, '');

  h.service.setWindowRevealHandler(() => { reveals += 1; });
  await h.service.init(h.context);
  snapshot = h.service.state();
  assert.equal(h.call('status.add').length, 2);
  assert.equal(h.call('rawfile.read').length, 2, 'window resume reuses decoded icons');
  assert.equal(h.call('hotkeys.on').length, 14);
  assert.equal(h.subscriptions.length, 7);
  assert.equal(snapshot.statusBarRegistered, true);
  assert.equal(snapshot.statusBarState, 'available');
  assert.match(snapshot.statusBarMessage, /^状态栏图标已注册/);
  assert.equal(snapshot.hotkeyState, 'available');
  assert.equal(snapshot.hotkeyActiveCount, 7);
  assert.equal(snapshot.hotkeyMessage, '全部全局热键已启用');
  assert.equal(reveals, 0);
  h.fireHotkey(KeyCode.KEYCODE_H);
  assert.equal(reveals, 1, 'the resumed window owns the new reveal callback');
});

test('dispose synchronously releases subscriptions, hotkeys, status bar and icon pixel maps, and repeated dispose is inert', async () => {
  const h = createPlatformHarness();
  await h.service.init(h.context);
  const firstOn = h.call('hotkeys.on');
  let reveals = 0;
  h.service.setWindowRevealHandler(() => { reveals += 1; });
  const notifications = [];
  h.service.subscribe(snapshot => notifications.push(snapshot));
  assert.equal(h.pixels.map(pixel => pixel.released).join(','), 'false,false');
  h.service.dispose();
  const snapshot = h.service.state();
  assert.equal(h.call('hotkeys.off').length, 7);
  assert.equal(h.call('status.remove').length, 1);
  assert.deepEqual(h.call('pixel.release').map(entry => entry[1]), [1, 2]);
  assert.deepEqual(h.pixels.map(pixel => pixel.released), [true, true]);
  assert.equal(h.subscriptions.length, 0);
  assert.equal(snapshot.statusBarRegistered, false);
  assert.equal(snapshot.hotkeyActiveCount, 0);
  assert.equal(snapshot.statusBarBusy, false);
  assert.equal(snapshot.hotkeyBusy, false);
  assert.equal(snapshot.autoStartupBusy, false);

  firstOn[0][3](firstOn[0][2]);
  assert.equal(reveals, 0, 'old callbacks are invalid after disposal');
  const notificationCount = notifications.length;
  h.service.dispose();
  assert.equal(h.call('hotkeys.off').length, 7, 'second dispose does not repeat cleanup');
  assert.equal(h.call('status.remove').length, 1);
  assert.equal(h.call('pixel.release').length, 2);
  await h.service.refreshAutoStartup();
  assert.equal(notifications.length, notificationCount, 'unsubscribed UI listeners receive no late emissions');
  assert.equal(h.call('autostart.get').length, 1, 'disposed service ignores refresh');
});

test('dispose during a pending capability probe invalidates that attempt, and a fresh init starts a new usable session', async () => {
  const h = createPlatformHarness();
  const gate = deferred();
  h.behavior.statusProbe = () => gate.promise;
  const pendingInit = h.service.init(h.context);
  await flushMicrotasks();
  assert.equal(h.call('status.probe').length, 1);
  assert.equal(h.service.state().statusBarState, 'checking');
  h.service.dispose();
  gate.resolve(true);
  await pendingInit;
  let snapshot = h.service.state();
  assert.equal(snapshot.statusBarRegistered, false);
  assert.equal(snapshot.hotkeyActiveCount, 0);
  assert.equal(snapshot.statusBarBusy, false);
  assert.equal(snapshot.hotkeyBusy, false);
  assert.equal(snapshot.autoStartupBusy, false);
  assert.equal(h.call('rawfile.read').length, 0);
  assert.equal(h.call('status.add').length, 0);
  assert.equal(h.call('autostart.supported').length, 0);
  assert.equal(h.call('hotkeys.reserved').length, 0);
  assert.equal(h.call('hotkeys.on').length, 0);

  h.behavior.statusProbe = () => true;
  await h.service.init(h.context);
  snapshot = h.service.state();
  assert.equal(h.call('status.probe').length, 2);
  assert.equal(snapshot.statusBarRegistered, true);
  assert.equal(snapshot.statusBarState, 'available');
  assert.equal(snapshot.hotkeyActiveCount, 7);
  assert.equal(snapshot.autoStartupQueried, true);
});

// ---------- 开机自启：只读自己的系统记录 ----------

test('auto-startup uses only the two read APIs and reflects enabled then disabled system records without writing', async () => {
  const references = [...new Set([...serviceSource.matchAll(/autoStartupManager\.([A-Za-z0-9_]+)/g)].map(match => match[1]))].sort();
  assert.deepEqual(references, ['getAutoStartupStatusForSelf', 'isAutoStartupSupported']);
  assert.doesNotMatch(serviceSource, /autoStartupManager\s*=|setAutoStartup|openAutoStartup|setInterval|setTimeout/);
  const h = createPlatformHarness();
  await h.service.init(h.context);
  assert.equal(h.call('autostart.supported').length, 1);
  assert.equal(h.call('autostart.get').length, 1);
  assert.equal(h.call('autostart.unknown').length, 0);
  assert.deepEqual(h.calls.filter(entry => entry[0].startsWith('autostart.')).map(entry => entry[0]), ['autostart.supported', 'autostart.get']);
  let snapshot = h.service.state();
  assert.equal(snapshot.autoStartupState, 'available');
  assert.equal(snapshot.autoStartupSupported, true);
  assert.equal(snapshot.autoStartupEnabled, true);
  assert.equal(snapshot.autoStartupQueried, true);
  assert.equal(snapshot.autoStartupBusy, false);
  assert.equal(snapshot.autoStartupMessage, '系统记录：ClashH 已开启开机自启');
  assert.equal(snapshot.statusBarRegistered, true);
  assert.equal(snapshot.hotkeyActiveCount, 7);

  h.behavior.autoStatus = () => false;
  await h.service.refreshAutoStartup();
  snapshot = h.service.state();
  assert.equal(h.call('autostart.supported').length, 2);
  assert.equal(h.call('autostart.get').length, 2);
  assert.equal(h.call('autostart.unknown').length, 0);
  assert.equal(snapshot.autoStartupState, 'available');
  assert.equal(snapshot.autoStartupEnabled, false);
  assert.equal(snapshot.autoStartupQueried, true);
  assert.equal(snapshot.autoStartupBusy, false);
  assert.equal(snapshot.autoStartupMessage, '系统记录：ClashH 未开启开机自启');
  assert.equal(snapshot.statusBarRegistered, true, 'querying startup state does not change other enhancements');
  assert.equal(snapshot.hotkeyActiveCount, 7);
});

test('unsupported auto-startup query is unavailable, a rejected query is error with no false queried flag, and other capabilities survive', async () => {
  const unsupported = createPlatformHarness();
  unsupported.behavior.autoSupported = () => false;
  await unsupported.service.refreshAutoStartup();
  let snapshot = unsupported.service.state();
  assert.equal(unsupported.call('autostart.supported').length, 1);
  assert.equal(unsupported.call('autostart.get').length, 0);
  assert.equal(unsupported.call('autostart.unknown').length, 0);
  assert.equal(snapshot.autoStartupState, 'unavailable');
  assert.equal(snapshot.autoStartupSupported, false);
  assert.equal(snapshot.autoStartupEnabled, false);
  assert.equal(snapshot.autoStartupQueried, false);
  assert.equal(snapshot.autoStartupBusy, false);
  assert.equal(snapshot.autoStartupMessage, '系统报告当前设备不支持开机自启查询');

  const failing = createPlatformHarness();
  failing.behavior.autoStatus = () => { throw sdkError(16000050, 'busy'); };
  await failing.service.init(failing.context);
  snapshot = failing.service.state();
  assert.equal(failing.call('autostart.supported').length, 1);
  assert.equal(failing.call('autostart.get').length, 1);
  assert.equal(failing.call('autostart.unknown').length, 0);
  assert.equal(snapshot.autoStartupState, 'error');
  assert.equal(snapshot.autoStartupSupported, true);
  assert.equal(snapshot.autoStartupEnabled, false);
  assert.equal(snapshot.autoStartupQueried, false);
  assert.equal(snapshot.autoStartupBusy, false);
  assert.equal(snapshot.autoStartupMessage, '查询开机自启状态失败：系统内部错误，请稍后重试');
  assert.equal(snapshot.statusBarRegistered, true, 'query failure does not undo status-bar registration');
  assert.equal(snapshot.hotkeyActiveCount, 7, 'query failure does not block hotkeys');

  failing.behavior.autoStatus = () => true;
  await failing.service.refreshAutoStartup();
  snapshot = failing.service.state();
  assert.equal(failing.call('autostart.get').length, 2);
  assert.equal(snapshot.autoStartupState, 'available');
  assert.equal(snapshot.autoStartupEnabled, true);
  assert.equal(snapshot.autoStartupQueried, true);
  assert.equal(snapshot.autoStartupBusy, false);
  assert.equal(snapshot.autoStartupMessage, '系统记录：ClashH 已开启开机自启');
});

// ---------- ArkUI 控件：响应式快照与字号缩放 ----------

test('platform controls inline live snapshot state in zero-argument builders so registration and hints cannot go stale', () => {
  const builders = [...controlsSource.matchAll(/@Builder\s+private\s+(\w+)\(([^)]*)\)\s*\{/g)]
    .map(match => ({ name: match[1], params: match[2].trim() }));
  assert.equal((controlsSource.match(/@Builder\s+private/g) || []).length, 3, 'comments mentioning @Builder are not declarations');
  assert.deepEqual(builders.map(builder => builder.name), ['statusCard', 'hotkeyCard', 'autoStartupCard']);
  assert.ok(builders.every(builder => builder.params === ''), 'value parameters on @Builder freeze reactive state');
  for (const staleHelper of ['statusChip', 'cardTitle', 'noticeBox', 'factRow']) {
    const helperPattern = new RegExp('(?:private\\s+' + staleHelper + '\\s*\\(|this\\.' + staleHelper + '\\s*\\()');
    assert.doesNotMatch(controlsSource, helperPattern, staleHelper + ' would reintroduce value-parameter builders');
  }
  const invocations = [...controlsSource.matchAll(/this\.(statusCard|hotkeyCard|autoStartupCard)\(([^)]*)\)/g)]
    .map(match => [match[1], match[2]]);
  assert.deepEqual(invocations, [['statusCard', ''], ['hotkeyCard', ''], ['autoStartupCard', '']]);

  const statusCard = controlsSource.slice(controlsSource.indexOf('private statusCard()'), controlsSource.indexOf('private hotkeyCard()'));
  const hotkeyCard = controlsSource.slice(controlsSource.indexOf('private hotkeyCard()'), controlsSource.indexOf('private autoStartupCard()'));
  const autoCard = controlsSource.slice(controlsSource.indexOf('private autoStartupCard()'), controlsSource.indexOf('build()'));
  for (const field of ['statusBarState', 'statusBarRegistered']) {
    assert.ok(statusCard.includes('this.snapshot.' + field), 'statusCard reads ' + field + ' inline');
  }
  for (const field of ['hotkeyState', 'hotkeyActiveCount', 'lastHotkeyAction', 'lastHotkeyAt']) {
    assert.ok(hotkeyCard.includes('this.snapshot.' + field), 'hotkeyCard reads ' + field + ' inline');
  }
  for (const field of ['autoStartupState', 'autoStartupSupported', 'autoStartupEnabled', 'autoStartupQueried']) {
    assert.ok(autoCard.includes('this.snapshot.' + field), 'autoStartupCard reads ' + field + ' inline');
  }
  assert.match(controlsSource, /private statusBarDetail\(\): string \{\s*if \(this\.snapshot\.statusBarMessage\.length > 0\) return this\.snapshot\.statusBarMessage;/);
  assert.match(controlsSource, /private hotkeyDetail\(\): string \{\s*if \(this\.snapshot\.hotkeyMessage\.length > 0\) return this\.snapshot\.hotkeyMessage;/);
  assert.match(controlsSource, /private autoStartupDetail\(\): string \{\s*if \(this\.snapshot\.autoStartupMessage\.length > 0\) return this\.snapshot\.autoStartupMessage;/);
  assert.match(statusCard, /this\.snapshot\.statusBarState === 'error' \? L\(this\.lang, '重试注册', 'Retry'\) : L\(this\.lang, '注册状态栏图标', 'Add to status bar'\)/);
  assert.match(statusCard, /\.enabled\(this\.mayRegister\(\)\)/);
  assert.match(statusCard, /\.enabled\(this\.mayRemove\(\)\)/);
  assert.match(statusCard, /\.enabled\(this\.mayRefresh\(\)\)/);
  assert.match(statusCard, /this\.statusBarDetail\(\)/);
  assert.match(hotkeyCard, /this\.snapshot\.hotkeyActiveCount === DESKTOP_HOTKEY_COUNT \? L\(this\.lang, '复查快捷键', 'Recheck shortcuts'\)/);
  assert.match(hotkeyCard, /\.enabled\(this\.mayEnableHotkeys\(\)\)/);
  assert.match(hotkeyCard, /\.enabled\(this\.mayDisableHotkeys\(\)\)/);
  assert.match(hotkeyCard, /L\(this\.lang, '已启用快捷键', 'Enabled shortcuts'\)/);
  assert.match(hotkeyCard, /this\.hotkeyDetail\(\)/);
  assert.match(autoCard, /!this\.snapshot\.autoStartupQueried \? L\(this\.lang, '等待查询', 'Not queried'\)/);
  assert.match(autoCard, /\.enabled\(this\.mayQueryAutoStartup\(\)\)/);
  assert.match(autoCard, /this\.autoStartupDetail\(\)/);
});

test('platform controls subscribe to the real service, read snapshots directly and route every action through the service', () => {
  assert.match(controlsSource, /import \{[\s\S]*?desktopPlatformService[\s\S]*?\} from '\.\/DesktopPlatformService';/);
  assert.match(controlsSource, /@State private snapshot: DesktopPlatformSnapshot = desktopPlatformService\.state\(\);/);
  assert.match(controlsSource, /private platformListener: \(snapshot: DesktopPlatformSnapshot\) => void = \(snapshot: DesktopPlatformSnapshot\): void => \{\s*this\.snapshot = snapshot;\s*\};/);
  const appear = controlsSource.slice(controlsSource.indexOf('aboutToAppear(): void'), controlsSource.indexOf('aboutToDisappear(): void'));
  assert.match(appear, /this\.context = this\.getUIContext\(\)\.getHostContext\(\) as common\.UIAbilityContext;/);
  assert.match(appear, /desktopPlatformService\.subscribe\(this\.platformListener\);/);
  assert.match(appear, /this\.snapshot = desktopPlatformService\.state\(\);/);
  assert.match(appear, /void desktopPlatformService\.init\(this\.context\)\.catch\(/);
  const disappear = controlsSource.slice(controlsSource.indexOf('aboutToDisappear(): void'), controlsSource.indexOf('private p()'));
  assert.match(disappear, /desktopPlatformService\.unsubscribe\(this\.platformListener\);/);
  for (const action of ['registerStatusBar', 'removeStatusBar', 'refreshAll', 'enableHotkeys', 'disableHotkeys', 'refreshAutoStartup']) {
    assert.match(controlsSource, new RegExp('void desktopPlatformService\\.' + action + '\\(\\)\\.catch\\('), action + ' delegates to the service');
  }
  assert.doesNotMatch(controlsSource, /@kit\.DeskTopExtensionKit|@kit\.InputKit|@kit\.ImageKit|statusBarManager|inputConsumer|autoStartupManager/);
  assert.doesNotMatch(controlsSource, /ClashClient|Router|http\.|socket\./, 'the enhancement card cannot touch proxy transport or navigate itself');
});

test('platform controls route every explicit font size through fs(fontScale) with integer rounding', () => {
  assert.match(controlsSource, /@Prop fontScale: number = 1\.0;/);
  assert.match(controlsSource, /private fs\(base: number\): number \{ return Math\.round\(base \* this\.fontScale\); \}/);
  const allFontCalls = controlsSource.match(/\.fontSize\(/g) || [];
  const scaledCalls = [...controlsSource.matchAll(/\.fontSize\(this\.fs\((\d+(?:\.\d+)?)\)\)/g)];
  assert.equal(allFontCalls.length, 38);
  assert.equal(scaledCalls.length, allFontCalls.length, 'no raw numeric or unscaled fontSize is allowed');
  assert.deepEqual([...new Set(scaledCalls.map(match => Number(match[1])))].sort((a, b) => a - b), [11, 12, 15, 20]);
  assert.doesNotMatch(controlsSource, /\.fontSize\(\s*\d/);
  assert.doesNotMatch(controlsSource, /\.font\(\s*\{/);
  const fsMethod = controlsSource.slice(controlsSource.indexOf('private fs('), controlsSource.indexOf('private scaled('));
  const fsBody = fsMethod.slice(fsMethod.indexOf('{') + 1, fsMethod.lastIndexOf('}')).replace(/this\.fontScale/g, 'scale');
  const fs = new Function('base', 'scale', fsBody);
  const expected = [[1.0, 11, 11], [1.0, 12, 12], [1.0, 15, 15], [1.0, 20, 20], [1.25, 11, 14], [1.25, 12, 15], [1.25, 15, 19], [1.25, 20, 25], [0.9, 11, 10], [0.9, 12, 11], [0.9, 15, 14], [0.9, 20, 18], [1.1, 11, 12], [1.1, 12, 13], [1.1, 15, 17], [1.1, 20, 22]];
  for (const [scale, base, rounded] of expected) {
    const value = fs(base, scale);
    assert.equal(value, rounded, String(base) + ' at ' + scale);
    assert.ok(Number.isInteger(value), 'never emit fractional fp');
  }
});

test('platform controls scale spacing, rows, radii and button height with fontScale and receive the live preference from Settings', () => {
  assert.match(controlsSource, /private scaled\(base: number\): number \{ return Math\.round\(base \* this\.fontScale\); \}/);
  assert.match(controlsSource, /private buttonHeight\(\): number \{ return Math\.max\(this\.scaled\(36\), this\.fs\(12\) \+ this\.scaled\(18\)\); \}/);
  assert.match(controlsSource, /private gap\(\): number \{ return this\.scaled\(this\.compact \? 12 : 16\); \}/);
  assert.match(controlsSource, /private pad\(\): number \{ return this\.scaled\(this\.compact \? 14 : 18\); \}/);
  assert.doesNotMatch(controlsSource, /\.(?:height|width|lineHeight|borderRadius|padding|margin)\(\s*\d/, 'no unscaled numeric layout dimensions');
  const buttons = (controlsSource.match(/\bButton\(/g) || []).length;
  const buttonHeights = (controlsSource.match(/\.height\(this\.buttonHeight\(\)\)/g) || []).length;
  assert.equal(buttons, 6);
  assert.equal(buttonHeights, buttons, 'every action button gets the content-aware scaled height');
  assert.match(controlsSource, /Divider\(\)\.vertical\(true\)\.height\(this\.scaled\(36\)\)/);
  assert.match(controlsSource, /\.lineHeight\(this\.fs\((?:17|18|19)\)\)/);

  const methodNames = ['scaled', 'fs', 'buttonHeight', 'gap', 'pad'];
  const methods = methodNames.map(name => {
    const start = controlsSource.indexOf('private ' + name + '(');
    const open = controlsSource.indexOf('{', start);
    let depth = 0;
    let end = open;
    for (; end < controlsSource.length; end += 1) {
      if (controlsSource[end] === '{') depth += 1;
      if (controlsSource[end] === '}') {
        depth -= 1;
        if (depth === 0) { end += 1; break; }
      }
    }
    return controlsSource.slice(start, end);
  });
  const strippedScaler = stripTypeScriptTypes('class Scaler {\n' + methods.join('\n') + '\n}');
  const Scaler = new Function(strippedScaler + '\nreturn Scaler;')();
  const scaler = new Scaler();
  const expected = [
    [1.0, [11, 12, 15, 20, 36], 16, 18, 36],
    [1.25, [14, 15, 19, 25, 45], 20, 23, 45],
    [0.9, [10, 11, 14, 18, 32], 14, 16, 32],
    [1.1, [12, 13, 17, 22, 40], 18, 20, 40]
  ];
  for (const [scale, fontPx, gap, pad, height] of expected) {
    scaler.fontScale = scale;
    scaler.compact = false;
    assert.deepEqual([11, 12, 15, 20, 36].map(base => scaler.fs(base)), fontPx, 'fs at ' + scale);
    assert.equal(scaler.buttonHeight(), height, 'button height at ' + scale);
    assert.equal(scaler.gap(), gap, 'comfortable gap at ' + scale);
    assert.equal(scaler.pad(), pad, 'comfortable pad at ' + scale);
  }
  scaler.fontScale = 0.9;
  scaler.compact = true;
  assert.equal(scaler.gap(), 11);
  assert.equal(scaler.pad(), 13);
  scaler.fontScale = 1.25;
  assert.equal(scaler.gap(), 15);
  assert.equal(scaler.pad(), 18);

  const settings = read('desktop/SettingsPage.ets');
  assert.match(settings, /@Prop fontScale: number = 1\.0;/);
  assert.match(settings, /DesktopPlatformControls\(\{[^}]*fontScale: this\.fontScale[^}]*\}\)/);
  const shell = read('pages/DesktopShell.ets');
  assert.match(shell, /SettingsPage\(\{[^\n]*fontScale: this\.prefs\.fontSize/);
});

// ---------- 扩展声明与 Ability 生命周期接线 ----------

test('status-bar extension, panel route and main-ability hooks remain wired to the platform service', () => {
  const moduleText = readFileSync(new URL('../module.json5', sourceRoot), 'utf8');
  const extensionStart = moduleText.indexOf('"name": "ClashStatusBarAbility"');
  assert.ok(extensionStart > 0);
  const extension = moduleText.slice(extensionStart, moduleText.indexOf('"requestPermissions"'));
  assert.match(extension, /"srcEntry": "\.\/ets\/statusservice\/ClashStatusBarAbility\.ets"/);
  assert.match(extension, /"type": "statusBarView"/);
  assert.match(extension, /"exported": true/);
  const pages = JSON.parse(read('../resources/base/profile/main_pages.json')).src;
  assert.ok(pages.includes('pages/StatusBarPanel'));
  assert.ok(pages.includes('pages/DesktopShell'));
  const extensionSource = read('statusservice/ClashStatusBarAbility.ets');
  assert.match(extensionSource, /export default class ClashStatusBarAbility extends StatusBarViewExtensionAbility/);
  assert.match(extensionSource, /onSessionCreate\(_want: Want, session: UIExtensionContentSession\): void \{[\s\S]*?readLanguageMirror\(this\.context\)[\s\S]*?new LocalStorage\(initial\)[\s\S]*?session\.loadContent\('pages\/StatusBarPanel', storage\);\s*\}/);
  assert.doesNotMatch(extensionSource, /desktopPlatformService|ClashClient|VpnControlService|http\.|socket\.|Native\./, 'the quick panel never touches proxy credentials or transport');

  const entry = read('entryability/EntryAbility.ets');
  const destroy = entry.slice(entry.indexOf('onDestroy(): void'), entry.indexOf('onWindowStageCreate'));
  assert.match(destroy, /desktopPlatformService\.setWindowRevealHandler\(null\);\s*desktopPlatformService\.dispose\(\);/);
  const windowDestroy = entry.slice(entry.indexOf('onWindowStageDestroy(): void'), entry.indexOf('onConfigurationUpdate('));
  assert.match(windowDestroy, /desktopPlatformService\.onMainWindowDestroyed\(\)\.catch\(/);
  assert.doesNotMatch(windowDestroy, /desktopPlatformService\.dispose\(/, 'window teardown suspends and releases without destroying the process service');
  const load = entry.slice(entry.indexOf('windowStage.loadContent(this.privacyAccepted'), entry.indexOf('this.startWindowTimer = setTimeout'));
  const start = entry.slice(entry.indexOf('private startDesktopPlatform()'), entry.indexOf('private clearStartWindowTimer()'));
  assert.match(load, /if \(this\.privacyAccepted\) this\.startDesktopPlatform\(\)/);
  assert.match(start, /desktopPlatformService\.setWindowRevealHandler\(\(\): void => \{[\s\S]*?this\.requestDesktopReveal\(\);[\s\S]*?desktopPlatformService\.init\(this\.context\)\.catch\(/);
  assert.match(load, /windowStage\.loadContent\(this\.privacyAccepted \? \(this\.desktopDesignPreview \? 'pages\/DesktopShell' : 'pages\/Index'\) : 'pages\/PrivacyConsent'/);
});

// ---------- 审核整改回归：偏好、语言镜像、窗口竞态与按钮 gating ----------

function createSharedProbe(options = {}) {
  const pref = options.preferences || mockPreferences();
  const io = options.fileIo || mockFileIo();
  const names = ['normalizeRequestedFlag', 'resolveEffectiveLanguage', 'loadDesktopPlatformFlags', 'saveDesktopPlatformFlag',
    'readSavedApplicationLanguage', 'writeLanguageMirror', 'readLanguageMirror', 'canRegisterStatusBar', 'canRemoveStatusBar',
    'canRefreshStatusBar', 'canEnableHotkeys', 'canDisableHotkeys', 'canQueryAutoStartup'];
  const factory = new Function('preferences', 'fileIo', sharedExecutable + '\nreturn { ' + names.join(', ') + ' };');
  return { ...factory(pref, io), pref, io };
}

function snapshotPrefs(source) {
  return { names: Object.fromEntries([...source.names].map(([name, values]) => [name, Object.fromEntries(values)])) };
}

test('requested flag normalization defaults on and only explicit false disables; saved language resolves against system locale', () => {
  const s = createSharedProbe();
  for (const value of [undefined, null, true, 'true', 'zh', 1, {}]) assert.equal(s.normalizeRequestedFlag(value), true, String(value));
  for (const value of [false, 'false']) assert.equal(s.normalizeRequestedFlag(value), false, String(value));
  assert.equal(s.resolveEffectiveLanguage('zh', 'en-US'), 'zh', 'explicit saved Chinese wins over English system');
  assert.equal(s.resolveEffectiveLanguage('en', 'zh-CN'), 'en', 'explicit saved English wins over Chinese system');
  assert.equal(s.resolveEffectiveLanguage('auto', 'en-US'), 'en');
  assert.equal(s.resolveEffectiveLanguage(undefined, 'zh-Hans'), 'zh');
  assert.equal(s.resolveEffectiveLanguage('unsupported', 'fr-FR'), 'zh', 'unsupported saved value falls back to app default zh');
  assert.equal(s.resolveEffectiveLanguage('', null), 'zh');
});

test('platform flags load defaults or explicit false independently; read failure is fail-closed and never writes', async () => {
  const fresh = createSharedProbe();
  let result = await fresh.loadDesktopPlatformFlags(fresh.context || {});
  assert.deepEqual(result, { flags: { statusBarRequested: true, hotkeyRequested: true }, status: 'loaded' });
  assert.equal(fresh.pref.calls.some(([kind]) => kind === 'prefs.put' || kind === 'prefs.flush' || kind === 'prefs.getPreferences' && false), false);
  const explicit = mockPreferences({ names: { clashh_desktop_platform: { statusBarRequested: false, hotkeyRequested: true } } });
  const loaded = await createSharedProbe({ preferences: explicit }).loadDesktopPlatformFlags({});
  assert.deepEqual(loaded.flags, { statusBarRequested: false, hotkeyRequested: true });
  const damaged = mockPreferences({ names: { clashh_desktop_platform: { statusBarRequested: 'weird', hotkeyRequested: false } } });
  const normalized = await createSharedProbe({ preferences: damaged }).loadDesktopPlatformFlags({});
  assert.deepEqual(normalized.flags, { statusBarRequested: true, hotkeyRequested: false });
  const failing = mockPreferences({ loadFail: true });
  const failed = await createSharedProbe({ preferences: failing }).loadDesktopPlatformFlags({});
  assert.deepEqual(failed, { flags: { statusBarRequested: false, hotkeyRequested: false }, status: 'unavailable' });
  assert.equal(failing.calls.some(([kind]) => kind === 'prefs.put' || kind === 'prefs.flush'), false);
  assert.deepEqual(await createSharedProbe({ preferences: failing }).loadDesktopPlatformFlags(null), failed);
});

test('save writes only the chosen independent key with flush; flush failure reports false and leaves durable flags intact', async () => {
  const opts = { names: { clashh_desktop_platform: { statusBarRequested: true, hotkeyRequested: true } } };
  const pref = mockPreferences(opts);
  const s = createSharedProbe({ preferences: pref });
  assert.equal(await s.saveDesktopPlatformFlag({}, 'hotkeyRequested', false), true);
  assert.deepEqual(Object.fromEntries(pref.names.get('clashh_desktop_platform')), { statusBarRequested: true, hotkeyRequested: false });
  const writes = pref.calls.filter(([kind]) => kind === 'prefs.put' || kind === 'prefs.flush');
  assert.deepEqual(writes, [['prefs.put', 'clashh_desktop_platform', 'hotkeyRequested', false], ['prefs.flush', 'clashh_desktop_platform']]);
  opts.saveFail = true;
  assert.equal(await s.saveDesktopPlatformFlag({}, 'statusBarRequested', false), false);
  assert.equal(pref.names.get('clashh_desktop_platform').get('statusBarRequested'), true, 'failed flush is not a committed write');
  assert.equal(await s.saveDesktopPlatformFlag(null, 'statusBarRequested', false), false);
});

test('explicit disable/remove survive restart; default first run stays enabled and explicit enable/register persist true', async () => {
  const pref = mockPreferences();
  const h1 = createPlatformHarness({ preferences: pref });
  await h1.service.init(h1.context);
  assert.equal(h1.service.state().hotkeyActiveCount, 7);
  assert.equal(h1.service.state().statusBarRegistered, true);
  assert.equal(pref.names.has('clashh_desktop_platform'), true, 'first automatic run never writes preferences');
  await h1.service.disableHotkeys();
  let state = h1.service.state();
  assert.equal(state.hotkeyState, 'disabled');
  assert.equal(state.hotkeyActiveCount, 0);
  assert.equal(state.hotkeyRequested, false);
  assert.equal(pref.names.get('clashh_desktop_platform').get('hotkeyRequested'), false);
  await h1.service.removeStatusBar();
  assert.equal(h1.service.state().statusBarRegistered, false);
  assert.equal(pref.names.get('clashh_desktop_platform').get('statusBarRequested'), false);
  assert.deepEqual(Object.fromEntries(pref.names.get('clashh_desktop_platform')), { hotkeyRequested: false, statusBarRequested: false });
  assert.equal(pref.names.get('clashh_desktop').size, 0, 'the UI preference namespace is only read for language, never written');
  assert.equal(pref.calls.some(([kind, name]) => (kind === 'prefs.put' || kind === 'prefs.flush') && name === 'clashh_desktop'), false);

  const h2 = createPlatformHarness({ preferences: mockPreferences(snapshotPrefs(pref)) });
  await h2.service.init(h2.context);
  state = h2.service.state();
  assert.equal(h2.call('status.probe').length, 1, 'capability is still probed after explicit close');
  assert.equal(h2.call('status.add').length, 0);
  assert.equal(h2.call('hotkeys.on').length, 0, 'explicitly disabled shortcuts stay off after restart');
  assert.equal(state.statusBarRegistered, false);
  assert.equal(state.statusBarState, 'available');
  assert.match(state.statusBarMessage, /用户已关闭状态栏图标/);
  assert.equal(state.hotkeyState, 'disabled');
  assert.equal(state.hotkeyActiveCount, 0);
  assert.equal(state.hotkeyBusy, false);
  assert.equal(state.hotkeyRequested, false);

  await h2.service.registerStatusBar();
  await h2.service.enableHotkeys();
  state = h2.service.state();
  assert.equal(state.statusBarRegistered, true);
  assert.equal(state.hotkeyActiveCount, 7);
  assert.equal(state.hotkeyState, 'available');
  assert.deepEqual(Object.fromEntries(h2.preferencesMock.names.get('clashh_desktop_platform')), { hotkeyRequested: true, statusBarRequested: true });
  const h3 = createPlatformHarness({ preferences: mockPreferences(snapshotPrefs(h2.preferencesMock)) });
  await h3.service.init(h3.context);
  assert.equal(h3.call('status.add').length, 1);
  assert.equal(h3.call('hotkeys.on').length, 7);
  assert.equal(h3.service.state().statusBarRegistered, true);
  assert.equal(h3.service.state().hotkeyActiveCount, 7);
});

test('temporary disable/unavailable or failed registration does not overwrite the saved preference', async () => {
  const opts = { names: { clashh_desktop_platform: { statusBarRequested: true, hotkeyRequested: true } } };
  const pref = mockPreferences(opts);
  let denyStatus = true;
  const h = createPlatformHarness({ preferences: pref, behavior: { add: () => { if (denyStatus) throw sdkError(1010710004); } } });
  await h.service.init(h.context);
  assert.equal(h.service.state().statusBarState, 'error');
  assert.equal(pref.names.get('clashh_desktop_platform').get('statusBarRequested'), true);
  assert.equal(h.call('prefs.put').length, 0, 'automatic failed registration writes nothing');
  denyStatus = false;
  await h.service.registerStatusBar();
  assert.equal(h.service.state().statusBarRegistered, true);

  opts.saveFail = true;
  await h.service.disableHotkeys();
  assert.equal(h.service.state().hotkeyState, 'disabled');
  assert.equal(h.service.state().hotkeyActiveCount, 0);
  assert.match(h.service.state().hotkeyMessage, /停用偏好未保存/);
  assert.equal(pref.names.get('clashh_desktop_platform').get('hotkeyRequested'), true, 'flush failure keeps last durable true');
  await h.service.enableHotkeys();
  assert.equal(h.service.state().hotkeyActiveCount, 7);
  assert.match(h.service.state().hotkeyMessage, /启用偏好未保存/);
  await h.service.removeStatusBar();
  assert.equal(h.service.state().statusBarRegistered, false);
  assert.equal(pref.names.get('clashh_desktop_platform').get('statusBarRequested'), true);
  assert.match(h.service.state().statusBarMessage, /停用偏好未保存/);
});

test('preference load failure pauses automatic capabilities but still reports real device support and never saves', async () => {
  const pref = mockPreferences({ loadFail: true });
  const h = createPlatformHarness({ preferences: pref });
  await h.service.init(h.context);
  let state = h.service.state();
  assert.equal(state.statusBarState, 'available');
  assert.match(state.statusBarMessage, /无法读取桌面偏好/);
  assert.equal(state.statusBarRequested, false);
  assert.equal(state.hotkeyState, 'error');
  assert.equal(state.hotkeyRequested, false);
  assert.equal(state.hotkeyActiveCount, 0);
  assert.equal(state.hotkeyBusy, false);
  assert.equal(h.call('status.add').length, 0);
  assert.equal(h.call('hotkeys.on').length, 0);
  assert.equal(pref.calls.some(([kind]) => kind === 'prefs.put' || kind === 'prefs.flush'), false);
  await h.service.enableHotkeys();
  state = h.service.state();
  assert.equal(state.hotkeyActiveCount, 7, 'manual retry still works at runtime');
  assert.match(state.hotkeyMessage, /启用偏好未保存/);
  assert.equal(pref.calls.some(([kind]) => kind === 'prefs.put'), false);
});

test('status-bar language follows saved app preference across processes via atomic mirror and live menu update', async () => {
  const appPrefs = mockPreferences({ names: { clashh_desktop: { language: 'en' }, clashh_desktop_platform: { statusBarRequested: true, hotkeyRequested: false } } });
  const h = createPlatformHarness({ preferences: appPrefs });
  await h.service.init(h.context);
  let state = h.service.state();
  assert.equal(state.statusBarRegistered, true);
  let add = h.call('status.add')[0][2];
  assert.equal(add.statusBarGroupMenu[0][0].title, 'Show ClashH');
  assert.equal(add.quickOperation.title, 'ClashH', 'brand name and panel target stay stable');
  await flushMicrotasks(20);
  const mirrorPath = h.context.filesDir + '/clashh_desktop_language.mirror';
  assert.equal(h.fileMock.files.get(mirrorPath), 'en');
  assert.equal(h.fileMock.files.has(mirrorPath + '.tmp'), false, 'rename left no temporary mirror');
  const extensionView = createSharedProbe({ fileIo: h.fileMock });
  assert.equal(extensionView.readLanguageMirror({ filesDir: h.context.filesDir }), 'en');
  assert.deepEqual(h.fileMock.calls.filter(([kind]) => kind === 'file.rename')[0].slice(0, 3), ['file.rename', mirrorPath + '.tmp', mirrorPath]);

  await h.service.syncAppLanguage('zh');
  const updates = h.call('status.updateMenu');
  assert.ok(updates.length >= 1);
  assert.equal(updates.at(-1)[2][0][0].title, '显示 ClashH');
  assert.equal(h.fileMock.files.get(mirrorPath), 'zh');
  assert.equal(extensionView.readLanguageMirror({ filesDir: h.context.filesDir }), 'zh');
  await h.service.syncAppLanguage('auto', 'en-US');
  assert.equal(h.call('status.updateMenu').at(-1)[2][0][0].title, 'Show ClashH');
  assert.equal(h.fileMock.files.get(mirrorPath), 'en');
  await h.service.syncAppLanguage('auto', 'zh-CN');
  assert.equal(h.call('status.updateMenu').at(-1)[2][0][0].title, '显示 ClashH');
  assert.equal(h.fileMock.files.get(mirrorPath), 'zh');
  assert.equal(h.call('prefs.put').filter(entry => entry[1] === 'clashh_desktop').length, 0, 'desktop language sync never writes UI or phone preferences');
  assert.equal(extensionView.readLanguageMirror({ filesDir: '/missing' }), 'zh', 'missing mirror falls back to zh');
  assert.equal(createSharedProbe({ fileIo: mockFileIo({ files: { '/f/clashh_desktop_language.mirror': 'corrupt' } }) }).readLanguageMirror({ filesDir: '/f' }), 'zh');
});

const hasChinese = /[\u3000-\u303f\u4e00-\u9fff\uff00-\uffef]/;
const platformMessages = state => [state.statusBarMessage, state.hotkeyMessage, state.autoStartupMessage];
const englishPrefs = extra => mockPreferences({ names: { clashh_desktop: { language: 'en' } }, ...extra });

test('English users get English desktop-feature messages in success, conflict, failure and teardown states', async () => {
  const failing = () => { throw sdkError(1010710004); };
  const scenarios = [
    {}, { deviceType: 'phone' }, { sdkApiVersion: 12 }, { sdkApiVersion: 20 },
    { behavior: { statusProbe: () => false, autoSupported: () => false } },
    { behavior: { statusProbe: failing, autoStatus: () => { throw sdkError(16000050); }, hotkeyOn: () => { throw sdkError(801); } } },
    { behavior: { add: failing, autoStatus: () => false, hotkeyOn: () => { throw sdkError(4200002); } } },
    { behavior: { add: () => { throw sdkError(1010710003); }, hotkeyOn: () => { throw sdkError(4200003); } } },
    { behavior: { add: () => { throw sdkError(7, 'native reason'); }, hotkeyOn: (_t, o) => { if (o.finalKey === KeyCode.KEYCODE_4) throw sdkError(9, 'native reason'); } } },
    { preferences: englishPrefs({ saveFail: true }) }
  ];
  for (const [index, scenario] of scenarios.entries()) {
    const h = createPlatformHarness({ preferences: englishPrefs(), ...scenario });
    const seen = [];
    h.service.subscribe(state => seen.push(...platformMessages(state)));
    await h.service.init(h.context);
    await h.service.registerStatusBar(); await h.service.enableHotkeys(); await h.service.refreshAll();
    await h.service.removeStatusBar(); await h.service.removeStatusBar(); await h.service.disableHotkeys(); await h.service.refreshAll();
    await h.service.registerStatusBar(); await h.service.enableHotkeys();
    await h.service.onMainWindowDestroyed();
    seen.push(...platformMessages(h.service.state()));
    const spoken = seen.filter(message => message.length > 0);
    assert.ok(spoken.length > 0);
    assert.deepEqual(spoken.filter(message => hasChinese.test(message)), [], 'scenario ' + index);
  }
});

test('existing desktop-feature messages follow a language switch and keep the native reason', async () => {
  const h = createPlatformHarness({ preferences: englishPrefs(), behavior: { add: () => { throw sdkError(7, 'native reason'); } } });
  await h.service.init(h.context);
  assert.match(h.service.state().statusBarMessage, /failed.*7.*native reason/);
  const seen = [];
  h.service.subscribe(state => seen.push(state.hotkeyMessage));
  await h.service.syncAppLanguage('zh');
  assert.equal(seen.at(-1), '全部全局热键已启用', 'subscribers are told about the new language');
  assert.match(h.service.state().statusBarMessage, /失败（7）：native reason/);
  await h.service.syncAppLanguage('en');
  assert.doesNotMatch(seen.at(-1), hasChinese);
});

test('shared resource messages follow the desktop language without changing the app language', async () => {
  const h = createPlatformHarness({ preferences: englishPrefs() });
  await h.service.init(h.context);
  assert.equal(h.call('i18n.init').at(-1)[1], 'en_US');
  await h.service.syncAppLanguage('zh');
  assert.equal(h.call('i18n.init').at(-1)[1], 'zh_CN');
});

test('the VPN extension binds desktop language only when the desktop app has saved one', () => {
  const run = (deviceType, files) => {
    const inits = [];
    const base = { locale: 'system', getOverrideConfiguration: () => ({ locale: 'system' }), getOverrideResourceManager: config => ({ locale: config.locale }) };
    const bind = new Function('fileIo', 'I18n', 'deviceInfo', 'preferences', sharedExecutable + textLanguageExecutable + ';return bindExtensionTextLanguage;')(
      mockFileIo({ files }), { init: manager => inits.push(manager.locale) }, { deviceType }, mockPreferences());
    bind({ filesDir: '/f', resourceManager: base });
    return inits.at(-1);
  };
  const mirror = { '/f/clashh_desktop_language.mirror': 'en' };
  assert.equal(run('2in1', mirror), 'en_US');
  assert.equal(run('2in1', {}), 'system');
  assert.equal(run('phone', mirror), 'system');
});

test('language mirror falls back to zh on rename failure and removes temp without touching old mirror', async () => {
  const io = mockFileIo({ files: { '/f/clashh_desktop_language.mirror': 'zh' }, renameFail: true });
  const s = createSharedProbe({ fileIo: io });
  assert.equal(await s.writeLanguageMirror({ filesDir: '/f' }, 'en'), false);
  assert.equal(io.files.get('/f/clashh_desktop_language.mirror'), 'zh');
  assert.equal(io.files.has('/f/clashh_desktop_language.mirror.tmp'), false);
  assert.equal(s.readLanguageMirror({ filesDir: '/f' }), 'zh');
  assert.equal(await s.writeLanguageMirror(null, 'en'), false);
});

test('window destroyed while initialization is pending: next init starts a fresh recovery and stale probe cannot clobber it', async () => {
  const gate = deferred();
  let probes = 0;
  const h = createPlatformHarness({ behavior: { statusProbe: () => { probes += 1; return probes === 1 ? gate.promise : true; } } });
  const first = h.service.init(h.context);
  await flushMicrotasks();
  assert.equal(probes, 1);
  assert.equal(h.service.state().statusBarState, 'checking');
  assert.equal(h.service.state().hotkeyActiveCount, 0);
  await h.service.onMainWindowDestroyed();
  const second = h.service.init(h.context);
  await flushMicrotasks(20);
  let state = h.service.state();
  assert.equal(probes, 2, 'init after suspended starts a new probe instead of returning the old task');
  assert.equal(state.statusBarRegistered, true);
  assert.equal(state.hotkeyActiveCount, 7);
  assert.equal(state.statusBarBusy, false);
  assert.equal(state.hotkeyBusy, false);
  gate.resolve(false);
  await Promise.all([first, second]);
  state = h.service.state();
  assert.equal(state.statusBarState, 'available', 'late failure from the old window is ignored');
  assert.equal(state.statusBarRegistered, true);
  assert.equal(state.hotkeyState, 'available');
  assert.equal(state.hotkeyActiveCount, 7);
  assert.equal(state.statusBarBusy, false);
  assert.equal(state.hotkeyBusy, false);
});

test('window destroyed and recreated while autostart is pending does not let the stale completion overwrite recovered state', async () => {
  const gate = deferred();
  let queries = 0;
  const h = createPlatformHarness({ behavior: { autoStatus: () => { queries += 1; return queries === 1 ? gate.promise : false; } } });
  const first = h.service.init(h.context);
  await flushMicrotasks(40);
  assert.equal(queries, 1);
  await h.service.onMainWindowDestroyed();
  const second = h.service.init(h.context);
  await flushMicrotasks(20);
  let state = h.service.state();
  assert.equal(queries, 2);
  assert.equal(state.hotkeyActiveCount, 7);
  assert.equal(state.statusBarRegistered, true);
  gate.resolve(true);
  await Promise.all([first, second]);
  await flushMicrotasks();
  state = h.service.state();
  assert.equal(state.autoStartupQueried, true);
  assert.equal(state.autoStartupEnabled, false, 'new window result false wins over stale true');
  assert.equal(state.autoStartupState, 'available');
  assert.equal(state.autoStartupBusy, false);
  assert.equal(state.hotkeyActiveCount, 7);
});

test('pure UI capability helpers disable unsupported, busy, unknown and unknown-window actions while allowing only meaningful retries', () => {
  const s = createSharedProbe();
  assert.equal(s.canRegisterStatusBar(true, true, false, false, 'available'), true);
  assert.equal(s.canRegisterStatusBar(true, true, false, false, 'error'), true, 'retry after real API error');
  for (const state of ['unknown', 'checking', 'unavailable', 'disabled']) assert.equal(s.canRegisterStatusBar(true, true, false, false, state), false, state);
  assert.equal(s.canRegisterStatusBar(true, true, false, true, 'available'), false, 'already registered');
  assert.equal(s.canRegisterStatusBar(true, true, true, false, 'available'), false, 'busy');
  assert.equal(s.canRegisterStatusBar(false, true, false, false, 'available'), false);
  assert.equal(s.canRegisterStatusBar(true, false, false, false, 'available'), false);
  assert.equal(s.canRemoveStatusBar(true, true, false, true), true);
  assert.equal(s.canRemoveStatusBar(true, true, false, false), false);
  assert.equal(s.canRemoveStatusBar(true, true, true, true), false);
  assert.equal(s.canRefreshStatusBar(true, true, false, 'error'), true);
  assert.equal(s.canRefreshStatusBar(true, true, false, 'unavailable'), false);
  assert.equal(s.canRefreshStatusBar(true, true, false, 'checking'), false);
  assert.equal(s.canEnableHotkeys(true, true, false, 'disabled'), true, 'explicitly disabled can be turned back on');
  assert.equal(s.canEnableHotkeys(true, true, false, 'available'), true, 'recheck/retry remaining');
  assert.equal(s.canEnableHotkeys(true, true, false, 'error'), true);
  assert.equal(s.canEnableHotkeys(true, true, false, 'unavailable'), false);
  assert.equal(s.canEnableHotkeys(true, true, false, 'checking'), false);
  assert.equal(s.canEnableHotkeys(true, true, true, 'available'), false, 'busy disables enable');
  assert.equal(s.canEnableHotkeys(true, false, false, 'available'), false, 'API below 14');
  assert.equal(s.canEnableHotkeys(false, true, false, 'available'), false, 'non-2in1');
  assert.equal(s.canDisableHotkeys(true, true, false, 'available', 7, true), true);
  assert.equal(s.canDisableHotkeys(true, true, false, 'available', 0, false), false);
  assert.equal(s.canDisableHotkeys(true, true, false, 'disabled', 0, false), false);
  assert.equal(s.canDisableHotkeys(true, true, false, 'unavailable', 0, true), false);
  assert.equal(s.canDisableHotkeys(true, true, false, 'checking', 7, true), false);
  assert.equal(s.canDisableHotkeys(true, true, true, 'available', 7, true), false, 'busy must not enable stop action');
  assert.equal(s.canDisableHotkeys(true, true, false, 'error', 1, true), true, 'retry cleanup for remaining active binding');
  assert.equal(s.canQueryAutoStartup(true, true, false, 'available', true), true);
  assert.equal(s.canQueryAutoStartup(true, true, false, 'error', true), true);
  assert.equal(s.canQueryAutoStartup(true, true, false, 'available', false), false);
  assert.equal(s.canQueryAutoStartup(true, true, true, 'available', true), false);
  assert.equal(s.canQueryAutoStartup(true, true, false, 'unavailable', false), false);
  assert.equal(s.canQueryAutoStartup(true, false, false, 'available', true), false);
});

test('controls expose disabled glyph for zero active shortcuts and localize extension panel with saved language', () => {
  assert.match(controlsSource, /if \(state === 'disabled'\) return L\(this\.lang, '已停用', 'Disabled'\);/);
  assert.match(controlsSource, /this\.snapshot\.hotkeyState === 'available' && this\.snapshot\.hotkeyActiveCount > 0 \? this\.p\(\)\.success : this\.p\(\)\.secondary/);
  assert.match(extensionSource, /interface StatusBarInitialState \{[\s\S]*?language: EffectiveLanguage;[\s\S]*?\}/);
  assert.match(extensionSource, /new LocalStorage\(initial\)/);
  assert.doesNotMatch(extensionSource, /@kit\.ArkData|preferences\.getPreferences/, 'extension only reads the plain mirror');
  assert.match(panelSource, /@LocalStorageProp\('language'\) language: string = 'zh';/);
  for (const english of ['Desktop quick panel', 'BACK TO CLASHH', 'Reveal the main window', 'Quick page switching', 'Overview', 'Proxy', 'Profiles', 'Monitor', 'Traffic', 'Settings', 'closing this panel does not disconnect the proxy']) {
    assert.ok(panelSource.includes(english), 'English panel contains ' + english);
  }
  for (const chinese of ['桌面快捷面板', '回到控制台', '唤起主窗口', '页面快捷切换', '概览', '代理', '配置', '监控', '流量', '设置', '关闭面板不会断开代理']) {
    assert.ok(panelSource.includes(chinese), 'Chinese panel contains ' + chinese);
  }
  const shell = read('pages/DesktopShell.ets');
  assert.match(shell, /desktopPlatformService\.syncAppLanguage\(/);
});
