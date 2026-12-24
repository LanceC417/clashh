import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { stripTypeScriptTypes } from 'node:module';
import test from 'node:test';

const workspace = new URL('../', import.meta.url);
const read = path => readFileSync(new URL(path, workspace), 'utf8');
const plain = source => stripTypeScriptTypes(source.replace(/^import[\s\S]*?;\n/gm, '').replace(/\bexport /g, ''));
const socketSource = read('proxy_core/src/main/ets/core/SocketProxyService.ets');
const localHostSource = read('entry/src/main/ets/desktop/DesktopLocalHost.ets');
const quietConsole = { info() {}, warn() {}, error() {} };
const tick = () => new Promise(resolve => setImmediate(resolve));
const defer = () => { let resolve; let reject; const promise = new Promise((ok, fail) => { resolve = ok; reject = fail; }); return { promise, resolve, reject }; };
const errorWithCode = (message, code) => Object.assign(new Error(message), { code });

function createWorld() {
  const W = { fs: new Map(), active: new Map(), opened: new Map(), held: new Map(), nextFd: 10, nextIno: 100, hooks: {} };
  W.stats = { probes: [], probeCloses: 0, unlinks: [], binds: [], closeCalls: 0, initCalls: 0, stopCalls: 0, events: [] };
  W.allocIno = () => W.nextIno++;
  W.socket = {
    constructLocalSocketServerInstance: () => new FakeServer(W),
    constructLocalSocketInstance: () => new FakeProbe(W),
  };
  const fileIo = {
    OpenMode: { READ_WRITE: 2, CREATE: 64 },
    openSync(path) {
      let entry = W.fs.get(path);
      if (!entry) { entry = { ino: W.allocIno(), kind: 'lock' }; W.fs.set(path, entry); }
      const fd = W.nextFd++;
      const handle = { fd, path, ino: entry.ino, locked: false };
      handle.tryLock = exclusive => {
        assert.equal(exclusive, true);
        if (W.held.has(handle.ino)) throw errorWithCode('Operation would block', 13900034);
        W.held.set(handle.ino, fd); handle.locked = true;
      };
      handle.unlock = () => { if (W.held.get(handle.ino) === fd) W.held.delete(handle.ino); handle.locked = false; };
      W.opened.set(fd, handle); return handle;
    },
    closeSync(target) {
      const fd = typeof target === 'number' ? target : target.fd;
      const handle = W.opened.get(fd); if (!handle) return;
      handle.unlock(); W.opened.delete(fd);
    },
    async access(path) { return W.fs.has(path); },
    async stat(path) { const entry = W.fs.get(path); if (!entry) throw new Error('No such file: ' + path); return { ino: entry.ino, size: 0 }; },
    async unlink(path) { W.stats.unlinks.push({ path, ino: W.fs.get(path)?.ino }); W.fs.delete(path); },
  };
  W.fileIo = fileIo;
  W.compileService = () => new Function('socket', 'fileIo', 'console', '"use strict";\n' + plain(socketSource) + '\nreturn SocketProxyService;')(W.socket, W.fileIo, quietConsole);
  const Service = W.compileService();
  W.newService = (name = 'service', ServiceClass = Service) => {
    const vpn = {
      initCalls: 0, stopCalls: 0,
      async init() { this.initCalls++; W.stats.initCalls++; W.stats.events.push(name + ':init'); },
      async stopVpn() { this.stopCalls++; W.stats.stopCalls++; W.stats.events.push(name + ':stop'); },
      onRemoteMessageRequest() { return Promise.resolve(); }, releaseClient() {},
    };
    return { vpn, service: new ServiceClass({ filesDir: '/sandbox' }, vpn) };
  };
  return W;
}

class FakeServer {
  constructor(W) { this.W = W; this.callbacks = new Map(); this.active = false; this.address = ''; this.ino = null; }
  async listen(options) {
    this.address = options.address; this.W.stats.events.push('listen-enter');
    if (this.W.hooks.listen) await this.W.hooks.listen(this, this.W);
    if (this.W.active.has(this.address) || this.W.fs.has(this.address)) throw errorWithCode('Address already in use', 2301098);
    this.ino = this.W.allocIno(); this.active = true;
    this.W.fs.set(this.address, { ino: this.ino, kind: 'socket' }); this.W.active.set(this.address, this);
    this.W.stats.binds.push({ address: this.address, ino: this.ino }); this.W.stats.events.push('bound');
  }
  on(event, callback) { if (this.W.hooks.onRegister) this.W.hooks.onRegister(event, this, callback); this.callbacks.set(event, callback); }
  off(event) { this.callbacks.delete(event); }
  async close() {
    this.W.stats.closeCalls++; if (this.W.hooks.close) await this.W.hooks.close(this, this.W);
    this.active = false; if (this.W.active.get(this.address) === this) this.W.active.delete(this.address);
    this.W.stats.events.push('closed');
  }
}

class FakeProbe {
  constructor(W) { this.W = W; }
  async connect(options) {
    this.W.stats.probes.push({ address: options.address.address, timeout: options.timeout });
    if (this.W.hooks.probe) return this.W.hooks.probe(options, this.W);
    if (this.W.active.has(options.address.address)) return;
    const entry = this.W.fs.get(options.address.address);
    if (entry?.kind === 'socket') throw errorWithCode('Connection refused', 2301111);
    throw errorWithCode('Cannot assign requested address', 2301099);
  }
  async close() { this.W.stats.probeCloses++; if (this.W.hooks.probeClose) throw this.W.hooks.probeClose; }
}

const SOCKET = '/sandbox/ClashH.sock';
const LOCK = '/sandbox/.ClashH.rpc.lock';

test('live RPC probe rejects without cleanup/rebind and releases only the failed attempt lease', async () => {
  const w = createWorld(); const liveIno = 900;
  w.fs.set(SOCKET, { ino: liveIno, kind: 'socket' }); w.active.set(SOCKET, { externalLive: true });
  const a = w.newService('a');
  await assert.rejects(a.service.startService(), /检测到存活的 RPC 监听/);
  assert.equal(w.stats.probes.length, 1); assert.equal(w.stats.probes[0].timeout, 800); assert.equal(w.stats.probeCloses, 1);
  assert.equal(a.vpn.initCalls, 0); assert.equal(w.stats.binds.length, 0); assert.equal(w.stats.unlinks.length, 0);
  assert.equal(w.fs.get(SOCKET).ino, liveIno); assert.equal(w.held.size, 0); assert.equal(w.fs.has(LOCK), true);
  await a.service.destroy(); // DesktopLocalHost 的失败回滚也必须无害
  assert.equal(w.fs.get(SOCKET).ino, liveIno); assert.equal(w.stats.unlinks.length, 0); assert.equal(w.held.size, 0);
  assert.equal(a.vpn.stopCalls, 0, '被存活监听拒绝的候选从未初始化内核，不得 stopVpn');
});

test('confirmed stale socket is cleaned under the lease and normal destroy releases both socket and lock', async () => {
  const w = createWorld(); w.fs.set(SOCKET, { ino: 777, kind: 'socket' });
  const a = w.newService('a'); await a.service.startService();
  assert.equal(w.stats.unlinks.length, 1); assert.equal(w.stats.unlinks[0].ino, 777);
  assert.equal(w.fs.get(SOCKET).ino, w.stats.binds[0].ino); assert.equal(w.active.has(SOCKET), true);
  assert.equal(w.held.size, 1); assert.deepEqual([...w.held.values()], [10]);
  await a.service.destroy();
  assert.equal(w.active.has(SOCKET), false); assert.equal(w.fs.has(SOCKET), false);
  assert.equal(w.fs.has(LOCK), true, '锁侧车文件永不 unlink，避免替换 inode 后分裂互斥域');
  assert.equal(w.held.size, 0); assert.equal(w.opened.size, 0); assert.equal(a.vpn.stopCalls, 1);
});

test('unknown/timed-out probe is fail-closed and leaves the path and socket untouched', async () => {
  for (const failure of [errorWithCode('probe timeout', 2301102), new Error('unclassified probe failure')]) {
    const w = createWorld(); w.fs.set(SOCKET, { ino: 888, kind: 'socket' });
    w.hooks.probe = () => { throw failure; };
    const a = w.newService();
    await assert.rejects(a.service.startService(), /无法确认已有 RPC socket 是否存活/);
    assert.equal(w.stats.probeCloses, 1); assert.equal(w.stats.unlinks.length, 0); assert.equal(w.stats.binds.length, 0);
    assert.equal(w.fs.get(SOCKET).ino, 888); assert.equal(w.held.size, 0);
  }
});

test('same-process module guard rejects a second host without touching the leader lease', async () => {
  const w = createWorld(); const gate = defer();
  let first = true; w.hooks.listen = async () => { if (first) { first = false; await gate.promise; } };
  const a = w.newService('a'); const b = w.newService('b');
  const pa = a.service.startService(); while (w.stats.events.at(-1) !== 'listen-enter') await tick();
  await assert.rejects(b.service.startService(), /本进程已有 RPC 宿主持有或正在申请独占租约/);
  assert.equal(w.held.size, 1); assert.equal(w.stats.probes.length, 0); await b.service.destroy();
  assert.equal(b.vpn.stopCalls, 0); assert.equal(w.held.size, 1); gate.resolve(); await pa;
  assert.equal(w.active.has(SOCKET), true); assert.equal(w.fs.get(SOCKET).ino, w.stats.binds[0].ino);
  await a.service.destroy(); assert.equal(w.held.size, 0); assert.equal(w.fs.has(SOCKET), false);
});

test('cross-process style file lease blocks a concurrent starter before probe, init, bind or deleting the leader path', async () => {
  const w = createWorld(); const gate = defer(); let first = true;
  w.hooks.listen = async () => { if (first) { first = false; await gate.promise; } };
  const a = w.newService('a'); const b = w.newService('b', w.compileService());
  const pa = a.service.startService(); while (w.stats.events.at(-1) !== 'listen-enter') await tick();
  const pb = b.service.startService();
  await assert.rejects(pb, /无法取得 RPC 宿主独占锁/);
  assert.equal(b.vpn.initCalls, 0); assert.equal(w.stats.probes.length, 0); assert.equal(w.stats.binds.length, 0);
  assert.equal(w.held.size, 1);
  await b.service.destroy(); // 失败者不能释放赢家租约或触碰内核
  assert.equal(b.vpn.stopCalls, 0); assert.equal(w.held.size, 1); gate.resolve(); await pa;
  assert.equal(w.fs.get(SOCKET).ino, w.stats.binds[0].ino); assert.equal(w.active.has(SOCKET), true);
  const c = w.newService('c', w.compileService());
  await assert.rejects(c.service.startService(), /无法取得 RPC 宿主独占锁/);
  assert.equal(w.stats.probes.length, 0, '锁竞争在探活/内核初始化前结束'); assert.equal(c.vpn.initCalls, 0);
  await a.service.destroy(); assert.equal(w.held.size, 0); assert.equal(w.fs.has(SOCKET), false);
});

test('listener close failure retains lease/socket/object for retry; inode replacement by a stranger is never unlinked', async () => {
  const w = createWorld(); const a = w.newService('a'); await a.service.startService();
  w.hooks.close = () => { throw new Error('close busy'); };
  await assert.rejects(a.service.destroy(), /关闭监听失败/);
  assert.equal(w.held.size, 1); assert.equal(w.fs.has(SOCKET), true); assert.equal(a.vpn.stopCalls, 0);
  w.hooks.close = null; await a.service.destroy();
  assert.equal(w.held.size, 0); assert.equal(w.fs.has(SOCKET), false); assert.equal(a.vpn.stopCalls, 1);
  const b = w.newService('b'); await b.service.startService();
  const oldIno = w.fs.get(SOCKET).ino; const stranger = w.allocIno();
  w.fs.set(SOCKET, { ino: stranger, kind: 'socket' }); w.active.set(SOCKET, { externalLive: true });
  const unlinksBefore = w.stats.unlinks.length; await b.service.destroy();
  assert.notEqual(oldIno, stranger); assert.equal(w.stats.unlinks.length, unlinksBefore);
  assert.equal(w.fs.get(SOCKET).ino, stranger); assert.equal(w.held.size, 0);
});

test('failure after bind closes own listener, removes only own stale path and releases lease for retry', async () => {
  const w = createWorld(); const a = w.newService('a');
  w.hooks.onRegister = () => { throw new Error('register failed'); };
  await assert.rejects(a.service.startService(), /register failed/);
  assert.equal(w.stats.closeCalls, 1); assert.equal(w.active.has(SOCKET), false); assert.equal(w.fs.has(SOCKET), false);
  assert.equal(w.stats.unlinks.length, 1); assert.equal(w.held.size, 0);
  w.hooks.onRegister = null; await a.service.startService();
  assert.equal(w.active.has(SOCKET), true); assert.equal(w.fs.get(SOCKET).ino, w.stats.binds.at(-1).ino);
  await a.service.destroy(); assert.equal(w.held.size, 0);
});

test('synchronous client cleanup error after listener close still removes own socket and releases the host lease', async () => {
  const w = createWorld(); const a = w.newService('a'); await a.service.startService();
  const server = w.active.get(SOCKET); assert.ok(server.callbacks.get('connect'));
  const fakeClient = { clientId: 7, on() {}, off() {}, close: async () => {} };
  server.callbacks.get('connect')(fakeClient);
  const release = a.vpn.releaseClient; a.vpn.releaseClient = () => { throw new Error('release failed'); };
  await assert.rejects(a.service.destroy(), /release failed/);
  assert.equal(w.active.has(SOCKET), false); assert.equal(w.fs.has(SOCKET), false); assert.equal(w.held.size, 0);
  assert.equal(a.vpn.stopCalls, 0, '同步清理异常不应伪装成 stopVpn 成功');
  a.vpn.releaseClient = release; await a.service.destroy();
  assert.equal(a.vpn.stopCalls, 1); assert.equal(w.held.size, 0); assert.equal(w.fs.has(LOCK), true);
});

test('bind failure after probe-to-listen race releases lease but never deletes the rival socket', async () => {
  const w = createWorld(); const rivalIno = w.allocIno(); const rival = { ino: rivalIno, kind: 'socket' };
  w.hooks.listen = async () => { w.fs.set(SOCKET, rival); w.active.set(SOCKET, { externalLive: true }); };
  const a = w.newService('a');
  await assert.rejects(a.service.startService(), /Address already in use/);
  assert.equal(w.stats.probes.length, 0, '起点无文件，竞争者在探活后抢先绑定');
  assert.equal(w.stats.unlinks.length, 0); assert.equal(w.fs.get(SOCKET), rival); assert.equal(w.active.has(SOCKET), true);
  assert.equal(w.held.size, 0);
});

// 真实 DesktopLocalHost.ets：只替换 transport/native/TUN 网卡查询边界。
function createDesktopHarness() {
  const S = { hosts: [], starts: 0, destroys: 0, connects: 0, connected: false, startHook: null, destroyHook: null, ownVpn: async () => false };
  class Host {
    constructor() { this.running = false; S.hosts.push(this); }
    async startService() { S.starts++; if (S.startHook) await S.startHook(this); this.running = true; }
    async destroy() { S.destroys++; if (S.destroyHook) await S.destroyHook(this); this.running = false; }
  }
  const client = {
    getState: () => S.connected ? 'connected' : 'disconnected',
    async connect() { S.connects++; S.connected = true; },
    async disconnect() { S.connected = false; },
  };
  const symbols = { ClashClient: { getInstance: () => client }, ClashClientState: { Connected: 'connected' }, SocketProxyService: Host,
    ClashVpnServiceImpl: class {}, isOwnVpnActive: () => S.ownVpn(), console: quietConsole };
  const api = new Function(...Object.keys(symbols), '"use strict";\n' + plain(localHostSource) +
    ';return {connectDesktopLocalCore,detachDesktopLocalCoreClient,releaseDesktopLocalHostForTun,resumeDesktopLocalHostAfterTun,isDesktopLocalHostSuspended,isDesktopLocalHostStarted};')(...Object.values(symbols));
  return { S, api, client };
}

test('DesktopLocalHost deduplicates pending connects/one host, then reuses it and releases before a fresh host', async () => {
  const h = createDesktopHarness(); const gate = defer();
  h.S.startHook = async () => { await gate.promise; };
  const pending = [h.api.connectDesktopLocalCore(h.client, {}), h.api.connectDesktopLocalCore(h.client, {}), h.api.connectDesktopLocalCore(h.client, {})];
  await tick(); assert.equal(h.S.hosts.length, 1); assert.equal(h.S.starts, 1);
  gate.resolve(); await Promise.all(pending);
  assert.equal(h.S.connects, 1); assert.equal(h.api.isDesktopLocalHostSuspended(), false); assert.equal(h.api.isDesktopLocalHostStarted(), true);
  await h.api.connectDesktopLocalCore(h.client, {}); assert.equal(h.S.hosts.length, 1); assert.equal(h.S.connects, 1);
  await h.api.releaseDesktopLocalHostForTun();
  assert.equal(h.api.isDesktopLocalHostStarted(), false); assert.equal(h.api.isDesktopLocalHostSuspended(), true);
  assert.equal(h.S.destroys, 1); assert.equal(h.S.hosts[0].running, false);
  assert.equal(h.api.resumeDesktopLocalHostAfterTun(), true);
  await h.api.connectDesktopLocalCore(h.client, {});
  assert.equal(h.S.hosts.length, 2); assert.equal(h.S.starts, 2); assert.equal(h.S.connects, 2);
});

test('DesktopLocalHost propagates start failure without duplicate host; failed cleanup blocks rebuild until stale destroy succeeds', async () => {
  const h = createDesktopHarness(); h.S.startHook = async () => { throw new Error('LIVE_RPC_CONFLICT'); };
  await assert.rejects(h.api.connectDesktopLocalCore(h.client, {}), /LIVE_RPC_CONFLICT/);
  assert.equal(h.S.hosts.length, 1); assert.equal(h.S.destroys, 1); assert.equal(h.S.connects, 0);
  assert.equal(h.api.isDesktopLocalHostStarted(), false); assert.equal(h.S.hosts[0].running, false);
  h.S.destroyHook = async () => { throw new Error('CLEANUP_FAILED'); };
  await assert.rejects(h.api.connectDesktopLocalCore(h.client, {}), /LIVE_RPC_CONFLICT/);
  assert.equal(h.S.hosts.length, 2); assert.equal(h.S.destroys, 2);
  await assert.rejects(h.api.connectDesktopLocalCore(h.client, {}), /CLEANUP_FAILED/);
  assert.equal(h.S.hosts.length, 2, '旧宿主释放未确认时不得再造第三个'); assert.equal(h.S.destroys, 3);
  h.S.destroyHook = null; h.S.startHook = null;
  await h.api.connectDesktopLocalCore(h.client, {});
  assert.equal(h.S.hosts.length, 3); assert.equal(h.S.connects, 1); assert.equal(h.api.isDesktopLocalHostStarted(), true);
});

test('DesktopLocalHost keeps TUN suspended state closed when release fails and only resumes after confirmed destroy', async () => {
  const h = createDesktopHarness(); await h.api.connectDesktopLocalCore(h.client, {});
  let failures = 1; h.S.destroyHook = async () => { if (failures-- > 0) throw new Error('CLOSE_FAILED'); };
  await assert.rejects(h.api.releaseDesktopLocalHostForTun(), /CLOSE_FAILED/);
  assert.equal(h.api.isDesktopLocalHostSuspended(), true); assert.equal(h.api.isDesktopLocalHostStarted(), true);
  assert.equal(h.api.resumeDesktopLocalHostAfterTun(), false);
  await assert.rejects(h.api.connectDesktopLocalCore(h.client, {}), /DESKTOP_LOCAL_HOST_SUSPENDED/);
  assert.equal(h.S.hosts.length, 1);
  await h.api.releaseDesktopLocalHostForTun();
  assert.equal(h.api.isDesktopLocalHostStarted(), false); assert.equal(h.api.resumeDesktopLocalHostAfterTun(), true);
});