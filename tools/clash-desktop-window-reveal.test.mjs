import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { stripTypeScriptTypes } from 'node:module';
import test from 'node:test';

const entryPath = new URL('../entry/src/main/ets/entryability/EntryAbility.ets', import.meta.url);
const entrySource = readFileSync(entryPath, 'utf8');
const start = entrySource.indexOf('  /** 主窗口已显示时置顶');
const end = entrySource.indexOf('  private desktopSystemLanguage(): string {', start);
assert.ok(start > 0 && end > start, 'extract desktop reveal state machine from production EntryAbility');
const helperStart = entrySource.indexOf('function desktopRevealErrorText');
const helperEnd = entrySource.indexOf('\n}', helperStart) + 2;
const compiled = stripTypeScriptTypes(entrySource.slice(helperStart, helperEnd) + '\nclass EntryRevealRuntime {\n' + entrySource.slice(start, end) + '\n}');

function harness(mainWin) {
  const logs = [];
  const hilog = { warn: (...args) => logs.push(String(args[2]).replace('%{public}s', String(args[3]))) };
  const window = { WindowStatusType: { UNDEFINED: 0, FULL_SCREEN: 1, MAXIMIZE: 2, MINIMIZE: 3, FLOATING: 4, SPLIT_SCREEN: 5 } };
  const Runtime = new Function('window', 'hilog', 'TAG', compiled + ';return EntryRevealRuntime;')(window, hilog, 'EntryAbility');
  return Object.assign(new Runtime(), { mainWindow: mainWin, desktopRevealPending: false, desktopRevealInFlight: false, logs });
}
function fakeWindow(status, outcomes = {}) {
  const calls = [];
  return {
    calls, status, getWindowStatus() { calls.push('status'); if (outcomes.statusError) throw outcomes.statusError; return this.status; },
    async restore() { calls.push('restore'); if (outcomes.restoreError) throw outcomes.restoreError; this.status = outcomes.restoreResult ?? 4; },
    async showWindow() { calls.push('showWindow'); if (outcomes.showError) throw outcomes.showError; }
  };
}

test('window reveal uses restore for a minimized 2in1 main window instead of showWindow-only', async () => {
  const win = fakeWindow(3); const ctx = harness(win); ctx.desktopRevealPending = true;
  await ctx.flushDesktopReveal();
  assert.deepEqual(win.calls, ['status', 'restore']);
  assert.equal(win.status, 4); assert.equal(ctx.desktopRevealPending, false); assert.equal(ctx.desktopRevealInFlight, false);
});
test('window reveal raises an already visible window and remains pending until the async restore succeeds', async () => {
  const win = fakeWindow(2); const ctx = harness(win);
  ctx.requestDesktopReveal(); await new Promise(resolve => setImmediate(resolve));
  assert.deepEqual(win.calls, ['status', 'showWindow']); assert.equal(ctx.desktopRevealPending, false);
  let release; const gate = new Promise(resolve => { release = resolve; });
  const minimized = fakeWindow(3); minimized.restore = async () => { minimized.calls.push('restore'); await gate; };
  ctx.mainWindow = minimized; ctx.requestDesktopReveal(); assert.equal(ctx.desktopRevealInFlight, true);
  assert.equal(ctx.desktopRevealPending, true); await ctx.flushDesktopReveal(); // concurrent request must not double-restore
  assert.deepEqual(minimized.calls, ['status', 'restore']); release(); await new Promise(resolve => setImmediate(resolve));
  assert.equal(ctx.desktopRevealPending, false); assert.equal(ctx.desktopRevealInFlight, false);
});
test('restore rejection before foreground stays pending, falls back safely and retries on foreground', async () => {
  const win = fakeWindow(3, { restoreError: Object.assign(new Error('not foreground'), { code: 1300003 }) }); const ctx = harness(win);
  await ctx.flushDesktopReveal(); assert.equal(ctx.desktopRevealPending, false, 'no pending request means no window command'); assert.deepEqual(win.calls, []);
  ctx.requestDesktopReveal(); await new Promise(resolve => setImmediate(resolve));
  assert.deepEqual(win.calls, ['status', 'restore', 'showWindow']); assert.equal(ctx.desktopRevealPending, true);
  assert.match(ctx.logs.join(' '), /desktop restore unavailable: not foreground/);
  delete win.restoreError; win.calls.length = 0; win.restore = async function() { this.calls.push('restore'); this.status = 4; };
  await ctx.flushDesktopReveal(); assert.deepEqual(win.calls, ['status', 'restore']); assert.equal(ctx.desktopRevealPending, false);
});
test('restore unavailability and empty rejection reasons never block fallback reveal', async () => {
  const nullReason = { message: '', code: 801 };
  const win = fakeWindow(3, { restoreError: nullReason }); const ctx = harness(win);
  win.showWindow = async function() { this.calls.push('showWindow'); throw null; };
  await ctx.flushDesktopReveal.call(Object.assign(ctx, { desktopRevealPending: true }));
  assert.deepEqual(win.calls, ['status', 'restore', 'showWindow']); assert.equal(ctx.desktopRevealPending, true);
  assert.match(ctx.logs.join(' '), /desktop restore unavailable: unknown|desktop restore unavailable: \[object Object\]/);
  assert.match(ctx.logs.join(' '), /desktop reveal fallback unavailable: unknown/);
  assert.equal(ctx.desktopRevealInFlight, false);
});
test('window status failure or destroyed window never reports reveal success', async () => {
  const error = new Error('status unsupported'); const win = fakeWindow(2, { statusError: error }); const ctx = harness(win);
  ctx.desktopRevealPending = true; await ctx.flushDesktopReveal();
  assert.deepEqual(win.calls, ['status', 'restore']); assert.equal(ctx.desktopRevealPending, false); assert.match(ctx.logs.join(' '), /window status unavailable: status unsupported/);
  const showFailure = fakeWindow(1, { showError: new Error('destroyed') }); const second = harness(showFailure);
  second.desktopRevealPending = true; await second.flushDesktopReveal(); assert.equal(second.desktopRevealPending, true); assert.equal(second.desktopRevealInFlight, false);
  const gone = harness(undefined); gone.desktopRevealPending = true; await gone.flushDesktopReveal(); assert.equal(gone.desktopRevealInFlight, false);
});
test('EntryAbility routes new wants, hotkey reveal and foreground retry through the restore helper, clearing on destroy', () => {
  assert.match(entrySource, /this\.requestDesktopReveal\(\);/);
  assert.doesNotMatch(entrySource, /mainWin\.showWindow\(\)\.catch|existingMainWindow\.showWindow\(\)\.catch/);
  assert.match(entrySource, /if \(this\.desktopRevealPending\) void this\.flushDesktopReveal\(\);/);
  assert.match(entrySource, /this\.desktopRevealPending = false;[\s\S]*?this\.windowStage = undefined;/);
  assert.match(entrySource, /await mainWin\.restore\(\)/);
});
