import test from 'node:test';
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { createHash } from 'node:crypto';
import { chmodSync, existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, statSync, writeFileSync } from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const HERE = path.dirname(fileURLToPath(import.meta.url));
const REPO = path.resolve(HERE, '..');
const REAL_SCRIPT = path.join(REPO, 'scripts/check-desktop-native-artifact.py');
const REAL_MANIFEST = path.join(REPO, 'proxy_core/libs/arm64-v8a/libflclash.build.json');
const REAL_BINARY = path.join(REPO, 'proxy_core/libs/arm64-v8a/libflclash.so');
const PYTHON = process.env.PYTHON || 'python3';

const sha256 = data => createHash('sha256').update(data).digest('hex');

function shellQuote(value) {
  return "'" + value.replaceAll("'", "'\\''") + "'";
}

function buildInfo(version = 'go1.24.5') {
  return [
    'proxy_core/libs/arm64-v8a/libflclash.so: ' + version,
    '\tpath\tclashh/core',
    '\tmod\tclashh/core\t(devel)\t',
    '\tbuild\t-buildmode=c-shared',
    '\tbuild\t-compiler=gc',
    '\tbuild\t-tags=ohos,with_gvisor',
    '\tbuild\tCGO_ENABLED=1',
    '\tbuild\tGOOS=openharmony',
    '\tbuild\tGOARCH=arm64',
    '\tbuild\tGOARM64=v8.0',
    '',
  ].join('\n');
}

function git(root, args) {
  const result = spawnSync('git', ['-c', 'core.hooksPath=/dev/null', ...args], {
    cwd: root,
    encoding: 'utf8',
    env: { ...process.env, GIT_CONFIG_NOSYSTEM: '1', HOME: root, GIT_TERMINAL_PROMPT: '0' },
  });
  assert.equal(result.error, undefined, 'git must be executable');
  assert.equal(result.status, 0, 'git ' + args.join(' ') + ' failed: ' + result.stderr);
  return result.stdout.trim();
}

function createFixture(t) {
  const root = mkdtempSync(path.join(os.tmpdir(), 'clashh-native-artifact-'));
  t.after(() => rmSync(root, { recursive: true, force: true }));

  const files = {
    '.gitignore': 'proxy_core/libs/\nproxy_core/src/flclash/core/\nentry/build/\n',
    'proxy_core/src/flclash/main_cgo.go': 'package main\n\nfunc bridgeMarker() {}\n',
    'proxy_core/src/flclash/hub.go': 'package main\n\nfunc handler() {}\n',
    'proxy_core/src/flclash/tun/tun.go': 'package tun\n\nconst fixture = true\n',
    'proxy_core/src/flclash/build.sh': '#!/bin/sh\nexit 0\n',
    'proxy_core/src/flclash/init_core.sh': '#!/bin/sh\nexit 0\n',
    'proxy_core/src/flclash/go.mod': 'module clashh/core\n\ngo 1.20\n',
    'proxy_core/src/flclash/go.sum': '',
    'proxy_core/src/flclash/prepare_ohos_tun_overlay.py': 'VALUE = 1\n',
    'proxy_core/src/flclash/test_ohos_tun_overlay.py': 'VALUE = 2\n',
    'proxy_core/src/flclash/main_test.go': 'package main\n\n// test-only source is not an input\n',
    'kernel/upstream.sh': 'MIHOMO_COMMIT="fixture"\n',
    'kernel/patches/0001-request-notify.patch': 'fixture patch\n',
    'kernel/README.md': 'fixture documentation\n',
  };
  for (const [relative, body] of Object.entries(files)) {
    const full = path.join(root, relative);
    mkdirSync(path.dirname(full), { recursive: true });
    writeFileSync(full, body);
  }
  git(root, ['init', '-q', '-b', 'main']);
  git(root, ['config', 'user.name', 'Native Gate Test']);
  git(root, ['config', 'user.email', 'native-gate@example.invalid']);
  git(root, ['add', '--', ...Object.keys(files)]);
  git(root, ['commit', '-q', '-m', 'fixture pinned native source']);
  const commit = git(root, ['rev-parse', 'HEAD']);

  const binaryDir = path.join(root, 'proxy_core/libs/arm64-v8a');
  mkdirSync(binaryDir, { recursive: true });
  const binary = Buffer.from('\x7fELF fixture bytes\nInitializeModule\ndrainLogs\nupdateProvider\nstartLog\n', 'utf8');
  const binaryPath = path.join(binaryDir, 'libflclash.so');
  writeFileSync(binaryPath, binary);

  const fakeBin = path.join(root, 'fake-bin');
  mkdirSync(fakeBin);
  const infoPath = path.join(fakeBin, 'go-build-info.txt');
  writeFileSync(infoPath, buildInfo());
  const fakeGo = path.join(fakeBin, 'go');
  writeFileSync(fakeGo, '#!/bin/sh\nif [ "$1" = "version" ] && [ "$2" = "-m" ]; then\n  cat ' + shellQuote(infoPath) + '\n  exit 0\nfi\nexit 2\n');
  chmodSync(fakeGo, 0o755);

  const scriptDir = path.join(root, 'scripts');
  mkdirSync(scriptDir);
  const scriptPath = path.join(scriptDir, 'check-desktop-native-artifact.py');
  const originalScript = readFileSync(REAL_SCRIPT, 'utf8');
  const pinned = Object.fromEntries(Object.entries(files).filter(([name]) =>
    /^(proxy_core\/src\/flclash|kernel)\//.test(name) && /\.(go|sh|py|mod|sum|patch)$/.test(name) &&
    !name.endsWith('_test.go')).map(([name, body]) => [name, sha256(body)]));
  let fixtureScript = originalScript.replace(/^PINNED_INPUTS = \{[\s\S]*?^\}/m, 'PINNED_INPUTS = ' + JSON.stringify(pinned));
  fixtureScript = fixtureScript.replace(/^PINNED_BINARY_SHA256 = "[0-9a-f]{64}"$/m, 'PINNED_BINARY_SHA256 = "' + sha256(binary) + '"');
  assert.notEqual(fixtureScript, originalScript, 'fixture must substitute the reviewed source and binary pins in its isolated script copy');
  writeFileSync(scriptPath, fixtureScript);
  chmodSync(scriptPath, 0o755);

  const manifestPath = path.join(binaryDir, 'libflclash.build.json');
  const invoke = (args = []) => spawnSync(PYTHON, ['-B', scriptPath, ...args], {
    cwd: root,
    encoding: 'utf8',
    env: { ...process.env, HOME: root, PATH: fakeBin + path.delimiter + process.env.PATH },
  });
  return { root, commit, scriptPath, binaryPath, binary, infoPath, manifestPath, invoke };
}

function expectSuccess(result, pattern) {
  assert.equal(result.error, undefined);
  assert.equal(result.status, 0, 'stderr: ' + result.stderr);
  if (pattern) assert.match(result.stdout, pattern);
}

function expectFailure(result, pattern) {
  assert.equal(result.error, undefined);
  assert.equal(result.status, 1, 'expected gate rejection; stdout=' + result.stdout + ' stderr=' + result.stderr);
  assert.match(result.stderr, pattern);
}

function recordFixture(f) {
  expectSuccess(f.invoke(['--record']), /provenance recorded:/);
  return readFileSync(f.manifestPath, 'utf8');
}

test('actual repository passes the read-only native provenance gate without rewriting its receipt', () => {
  const beforeManifest = statSync(REAL_MANIFEST, { bigint: true });
  const beforeBinary = statSync(REAL_BINARY, { bigint: true });
  const manifestBytes = readFileSync(REAL_MANIFEST);
  const result = spawnSync(PYTHON, ['-B', REAL_SCRIPT], { cwd: REPO, encoding: 'utf8' });
  expectSuccess(result, /^Desktop native input verified: [0-9a-f]{64}\n$/);
  const afterManifest = statSync(REAL_MANIFEST, { bigint: true });
  const afterBinary = statSync(REAL_BINARY, { bigint: true });
  assert.equal(afterManifest.mtimeNs, beforeManifest.mtimeNs);
  assert.equal(afterManifest.size, beforeManifest.size);
  assert.deepEqual(readFileSync(REAL_MANIFEST), manifestBytes, 'normal verification never rewrites the local receipt');
  assert.equal(afterBinary.mtimeNs, beforeBinary.mtimeNs);
  assert.equal(afterBinary.size, beforeBinary.size);
  const manifest = JSON.parse(manifestBytes.toString('utf8'));
  assert.equal(manifest.schema, 1);
  assert.equal(manifest.sha256, result.stdout.trim().split(': ')[1]);
  assert.match(manifest.go_source_revision, /^4cc311343032838945172eb0611f2abaf776aea0$/);
});

test('record only materialises a missing receipt matching reviewed pins and is idempotent/non-writing afterwards', t => {
  const f = createFixture(t);
  expectFailure(f.invoke(), /provenance missing/);
  assert.equal(existsSync(f.manifestPath), false);
  const recorded = recordFixture(f);
  const manifest = JSON.parse(recorded);
  assert.equal(manifest.schema, 1);
  assert.equal(manifest.go_source_revision, '4cc311343032838945172eb0611f2abaf776aea0');
  assert.equal(manifest.sha256, sha256(f.binary));
  assert.ok(manifest.inputs['proxy_core/src/flclash/main_cgo.go']);
  assert.ok(manifest.inputs['proxy_core/src/flclash/test_ohos_tun_overlay.py']);
  assert.equal(manifest.inputs['proxy_core/src/flclash/main_test.go'], undefined);
  assert.equal(manifest.inputs['kernel/README.md'], undefined);
  expectSuccess(f.invoke(), /Desktop native input verified/);
  const before = statSync(f.manifestPath, { bigint: true });
  expectSuccess(f.invoke(['--record']), /existing provenance left unchanged/);
  const after = statSync(f.manifestPath, { bigint: true });
  assert.equal(after.mtimeNs, before.mtimeNs);
  assert.equal(readFileSync(f.manifestPath, 'utf8'), recorded);
});

test('new test files and unrelated docs are explicitly excluded while build-helper Python remains pinned', t => {
  const f = createFixture(t);
  recordFixture(f);
  // Explicit exclusions: Go test files (tracked or new) and non-input documentation.
  writeFileSync(path.join(f.root, 'proxy_core/src/flclash/bridge_test.go'), 'package main\n');
  writeFileSync(path.join(f.root, 'proxy_core/src/flclash/main_test.go'), 'package main\n// edited test\n');
  writeFileSync(path.join(f.root, 'kernel/README.md'), 'edited documentation\n');
  writeFileSync(path.join(f.root, 'kernel/notes.md'), 'notes are not inputs\n');
  expectSuccess(f.invoke(), /Desktop native input verified/);
  // Every non-test Go file and every configured build-recipe suffix is an input, including untracked files.
  for (const [relative, body, message] of [
    ['proxy_core/src/flclash/extra_unregistered.go', 'package main\n', /unregistered native input\(s\): proxy_core\/src\/flclash\/extra_unregistered\.go/],
    ['proxy_core/src/flclash/extra_helper.py', 'VALUE = 3\n', /unregistered native input\(s\): proxy_core\/src\/flclash\/extra_helper\.py/],
  ]) {
    writeFileSync(path.join(f.root, relative), body);
    expectFailure(f.invoke(), message);
    expectFailure(f.invoke(['--record']), message);
    rmSync(path.join(f.root, relative));
  }
  expectSuccess(f.invoke(), /Desktop native input verified/);
});

test('committed and untracked non-test Go additions cannot be laundered; an unrelated descendant HEAD keeps using the pinned native tree', t => {
  const f = createFixture(t);
  const receipt = recordFixture(f);
  // Advancing HEAD with an unrelated commit is normal in review follow-ups; native provenance still rests on the pinned commit.
  writeFileSync(path.join(f.root, 'follow-up.txt'), 'documentation only\n');
  git(f.root, ['add', '--', 'follow-up.txt']);
  git(f.root, ['commit', '-q', '-m', 'unrelated follow-up']);
  expectSuccess(f.invoke(), /Desktop native input verified/);

  const latePath = path.join(f.root, 'proxy_core/src/flclash/late.go');
  writeFileSync(latePath, 'package main\n');
  expectFailure(f.invoke(), /unregistered native input\(s\): proxy_core\/src\/flclash\/late\.go/);
  expectFailure(f.invoke(['--record']), /unregistered native input\(s\): proxy_core\/src\/flclash\/late\.go/);
  assert.equal(readFileSync(f.manifestPath, 'utf8'), receipt);
  rmSync(latePath);
  // Even a commit carrying a new source file is drift, not permission to rewrite authority.
  writeFileSync(latePath, 'package main\n');
  git(f.root, ['add', '--', 'proxy_core/src/flclash/late.go']);
  git(f.root, ['commit', '-q', '-m', 'unreviewed native source']);
  expectFailure(f.invoke(), /unregistered native input\(s\): proxy_core\/src\/flclash\/late\.go/);
  expectFailure(f.invoke(['--record']), /unregistered native input\(s\): proxy_core\/src\/flclash\/late\.go/);
  assert.equal(readFileSync(f.manifestPath, 'utf8'), receipt);
});

test('identical reviewed contents remain verifiable after a clean squash or unrelated commit history', t => {
  const f = createFixture(t);
  recordFixture(f);
  git(f.root, ['checkout', '-q', '--orphan', 'unrelated-history']);
  git(f.root, ['commit', '-q', '-m', 'orphan commit']);
  expectSuccess(f.invoke(), /Desktop native input verified:/);
  expectSuccess(f.invoke(['--record']), /existing provenance left unchanged/);
});

test('tampered or deleted pinned sources are rejected and record cannot overwrite the receipt', t => {
  const f = createFixture(t);
  const receipt = recordFixture(f);
  const sourcePath = path.join(f.root, 'proxy_core/src/flclash/main_cgo.go');
  const original = readFileSync(sourcePath, 'utf8');
  writeFileSync(sourcePath, original + '// uncommitted tamper\n');
  expectFailure(f.invoke(), /tampered native input\(s\): proxy_core\/src\/flclash\/main_cgo\.go/);
  expectFailure(f.invoke(['--record']), /tampered native input\(s\): proxy_core\/src\/flclash\/main_cgo\.go/);
  assert.equal(readFileSync(f.manifestPath, 'utf8'), receipt);
  writeFileSync(sourcePath, original);
  expectSuccess(f.invoke(), /Desktop native input verified/);

  const removedPath = path.join(f.root, 'proxy_core/src/flclash/tun/tun.go');
  const removedOriginal = readFileSync(removedPath, 'utf8');
  rmSync(removedPath);
  expectFailure(f.invoke(), /missing pinned native input\(s\): proxy_core\/src\/flclash\/tun\/tun\.go/);
  expectFailure(f.invoke(['--record']), /missing pinned native input\(s\): proxy_core\/src\/flclash\/tun\/tun\.go/);
  assert.equal(readFileSync(f.manifestPath, 'utf8'), receipt);
  writeFileSync(removedPath, removedOriginal);
  expectSuccess(f.invoke(), /Desktop native input verified/);
});

test('binary bytes and embedded build metadata are pinned: record cannot bless a changed binary or wrong Go target', t => {
  const f = createFixture(t);
  const receipt = recordFixture(f);
  const changed = Buffer.from(f.binary);
  changed[changed.length - 1] ^= 0x01;
  writeFileSync(f.binaryPath, changed);
  expectFailure(f.invoke(), /native binary SHA-256 [0-9a-f]{64} does not match reviewed pin/);
  expectFailure(f.invoke(['--record']), /native binary SHA-256 [0-9a-f]{64} does not match reviewed pin/);
  assert.equal(readFileSync(f.manifestPath, 'utf8'), receipt);
  // Deleting the receipt does not turn record into a hash-laundering authority.
  rmSync(f.manifestPath);
  expectFailure(f.invoke(['--record']), /native binary SHA-256 [0-9a-f]{64} does not match reviewed pin/);
  assert.equal(existsSync(f.manifestPath), false);
  writeFileSync(f.binaryPath, f.binary);
  expectFailure(f.invoke(), /provenance missing/);

  writeFileSync(f.infoPath, buildInfo('go1.24.6'));
  expectFailure(f.invoke(['--record']), /toolchain go1\.24\.6 != pinned go1\.24\.5/);
  assert.equal(existsSync(f.manifestPath), false);
  expectFailure(f.invoke(), /toolchain go1\.24\.6 != pinned go1\.24\.5/);
  writeFileSync(f.infoPath, buildInfo().replace('GOARCH=arm64', 'GOARCH=amd64'));
  expectFailure(f.invoke(['--record']), /build setting GOARCH=amd64 != pinned arm64/);
  assert.equal(existsSync(f.manifestPath), false);
  writeFileSync(f.infoPath, buildInfo());
  recordFixture(f);
  expectSuccess(f.invoke(), /Desktop native input verified/);
});

test('stale, malformed or duplicate-key sidecars fail closed and record never overwrites them', t => {
  const f = createFixture(t);
  const receipt = recordFixture(f);
  const manifest = JSON.parse(receipt);
  manifest.sha256 = '0'.repeat(64);
  const tampered = JSON.stringify(manifest, null, 2) + '\n';
  writeFileSync(f.manifestPath, tampered);
  expectFailure(f.invoke(), /provenance differs from reviewed source\/binary pins/);
  expectFailure(f.invoke(['--record']), /refusing --record: existing provenance differs/);
  assert.equal(readFileSync(f.manifestPath, 'utf8'), tampered);

  writeFileSync(f.manifestPath, '{"schema":1,"schema":1}\n');
  expectFailure(f.invoke(), /duplicate key: schema/);
  expectFailure(f.invoke(['--record']), /duplicate key: schema/);
  assert.equal(readFileSync(f.manifestPath, 'utf8'), '{"schema":1,"schema":1}\n');

  writeFileSync(f.manifestPath, '{not-json\n');
  expectFailure(f.invoke(), /unreadable JSON/);
  expectFailure(f.invoke(['--record']), /unreadable JSON/);
  assert.equal(readFileSync(f.manifestPath, 'utf8'), '{not-json\n');
  writeFileSync(f.manifestPath, receipt);
  expectSuccess(f.invoke(), /Desktop native input verified/);
});
