import test from 'node:test';
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { mkdtempSync, rmSync } from 'node:fs';
import { fileURLToPath } from 'node:url';
import {
  requiredNode, requiredFlutter, verifyFixtureLock, verifyNodeReport, verifyFlutterReport,
} from './dsh-compatibility.mjs';

const dsh = '@deepseek-ai/dsh';
const version = '0.2.2-rc.5';
const core = {
  version,
  resolved: 'https://registry.npmjs.org/@deepseek-ai/dsh/-/dsh-0.2.2-rc.5.tgz',
  integrity: 'sha512-cNbp12tLYLUTXaVli7zwwMjzmmEVCD1PRldg4oKtXM4+lFYckcaliMS2PU/FoThB4iAN/fKOSID0nrtRZU4Gjw==',
};
function lock(coreEntry, extras = {}) {
  return { packages: {
    '': { dependencies: { [dsh]: version } },
    ['node_modules/' + dsh]: coreEntry,
    ...extras,
  } };
}

test('compatibility fixtures require the exact official package and checksum', () => {
  verifyFixtureLock(lock(core), version);
  for (const candidate of [
    { ...core, version: '0.3.0-rc.1' },
    { ...core, resolved: 'https://example.invalid/dsh.tgz' },
    { ...core, integrity: '' },
  ]) assert.throws(() => verifyFixtureLock(lock(candidate), version));
  assert.throws(() => verifyFixtureLock(lock(core), 'latest'));
  assert.throws(() => verifyFixtureLock(lock(core, {
    'node_modules/plugin': { link: true, resolved: './arbitrary' },
  }), version), /isolated dependency/);
  assert.throws(() => verifyFixtureLock(lock(core, {
    'node_modules/plugin': { integrity: core.integrity, resolved: 'https://example.invalid/plugin.tgz' },
  }), version), /public npm tarballs/);
});

test('a green-looking Node report is not a compatibility pass if a real case is absent or skipped', () => {
  const tap = (tests, skipped) => [
    ...tests.map((name, i) => `ok ${i + 1} - ${name}`),
    `# tests ${tests.length}`, `# pass ${tests.length}`, '# fail 0',
    '# cancelled 0', `# skipped ${skipped}`, '# todo 0',
  ].join('\n');
  assert.equal(verifyNodeReport(tap(requiredNode, 0)), requiredNode.length);
  assert.throws(() => verifyNodeReport(tap(requiredNode, 1)), /skipped/);
  assert.throws(() => verifyNodeReport(tap(requiredNode.slice(1), 0)), /Missing real Node contract/);
});

test('Flutter proof demands four actual successful tool/app tests, not hidden loads or skips', () => {
  const machine = (tests, skippedId) => [
    { type: 'testStart', test: { id: -1, name: 'loading fake file' } },
    { type: 'testDone', testID: -1, hidden: true, skipped: false, result: 'success' },
    ...tests.flatMap((name, id) => [
      { type: 'testStart', test: { id, name } },
      { type: 'testDone', testID: id, hidden: false, skipped: id === skippedId, result: 'success' },
    ]),
    { type: 'done', success: true },
  ].map(e => JSON.stringify(e)).join('\n');
  assert.equal(verifyFlutterReport(machine(requiredFlutter)), 4);
  assert.throws(() => verifyFlutterReport(machine(requiredFlutter, 1)), /skipped/);
  assert.throws(() => verifyFlutterReport(machine([])), /Missing real Flutter contract/);
});

test('offline preloader refuses a nonlocal dial or socket before it reaches Node', () => {
  const work = mkdtempSync('/tmp/gb-dsh-guard-');
  try {
    const guard = fileURLToPath(new URL('./dsh-compat/loopback-only.cjs', import.meta.url));
    const result = spawnSync(process.execPath, ['-e', `
      const net = require('node:net'), assert = require('node:assert/strict');
      net.Socket.prototype.connect = () => { throw new Error('reached native dial') };
      net.Server.prototype.listen = () => { throw new Error('reached native bind') };
      require(process.argv[1]);
      assert.throws(() => new net.Socket().connect(80, '192.0.2.1'), /private fixture socket/);
      assert.throws(() => new net.Socket().connect('/tmp/not-a-fixture.sock'), /private fixture socket/);
      assert.throws(() => net.createServer().listen(0, '0.0.0.0'), /private fixture socket/);
      assert.throws(() => new net.Socket().connect(80, '127.0.0.1'), /reached native dial/);
      assert.throws(() => net.createServer().listen(process.env.GRASSBAG_DSH_SOCKET_ROOT + '/private.sock'), /reached native bind/);
    `, guard], { env: { GRASSBAG_DSH_SOCKET_ROOT: work }, encoding: 'utf8' });
    assert.equal(result.status, 0, result.stderr);
  } finally {
    rmSync(work, { recursive: true, force: true });
  }
});

test('npm acquisition can only dial the official registry on 443 and cannot bind', () => {
  const guard = fileURLToPath(new URL('./dsh-compat/loopback-only.cjs', import.meta.url));
  const result = spawnSync(process.execPath, ['-e', `
    const net = require('node:net'), assert = require('node:assert/strict');
    net.Socket.prototype.connect = () => { throw new Error('reached native dial') };
    net.Server.prototype.listen = () => { throw new Error('reached native bind') };
    require(process.argv[1]);
    assert.throws(() => new net.Socket().connect(443, 'example.invalid'), /registry only/);
    assert.throws(() => new net.Socket().connect(80, 'registry.npmjs.org'), /registry only/);
    assert.throws(() => net.createServer().listen(0, '127.0.0.1'), /registry only/);
    assert.throws(() => new net.Socket().connect(443, 'registry.npmjs.org'), /reached native dial/);
  `, guard], { env: { GRASSBAG_DSH_REGISTRY_PREPARE: '1' }, encoding: 'utf8' });
  assert.equal(result.status, 0, result.stderr);
});
