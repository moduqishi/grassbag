// SPDX-FileCopyrightText: 2026 moduqishi
// SPDX-License-Identifier: MIT
import assert from 'node:assert/strict';
import { createHash, randomBytes } from 'node:crypto';
import { readFile, writeFile, rename, unlink } from 'node:fs/promises';
import { createServer } from 'node:http';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { exerciseCore } from './core-turn.mjs';

const work = process.argv[2];
const pin = JSON.parse(await readFile(new URL('./fixture-lock.json', import.meta.url), 'utf8'));
const report = {
  platform: process.platform, arch: process.arch, node: process.version,
  mobile: process.versions.mobile ?? null, jitless: process.execArgv.includes('--jitless'),
  limited: process.permission?.has('child') === false && process.permission?.has('addons') === false,
};

async function run() {
  assert.equal(process.versions.node, pin.node);
  assert.equal(process.version, 'v' + pin.node);
  assert.ok(report.jitless && report.limited);
  assert.ok(process.execArgv.includes('--no-global-search-paths'));
  const path = join(work, 'synthetic-input');
  await writeFile(path, 'GrassBag 临时样本', {flag: 'wx', mode: 0o600});
  assert.equal(await readFile(path, 'utf8'), 'GrassBag 临时样本');
  await unlink(path);
  report.fs = true;
  report.hash = createHash('sha256').update('abc').digest('hex');
  const { DatabaseSync } = await import('node:sqlite');
  const db = new DatabaseSync(':memory:');
  try {
    report.sqlite = db.prepare('select 7 as n').get().n;
  } finally {
    db.close();
  }

  // This is an HTTP runtime smoke test, not a replacement for DSH/gbridge authentication.
  // Only a fresh nonce is accepted; neither credentials nor user data enter the test.
  const auth = 'Bearer ' + randomBytes(32).toString('hex');
  const server = createServer({requestTimeout: 3000, headersTimeout: 2000}, (req, res) => {
    const ok = req.method === 'GET' && req.url === '/fixture' && req.headers.authorization === auth;
    res.writeHead(ok ? 200 : 401, {'cache-control':'no-store', connection:'close'});
    res.end(ok ? 'ok' : '');
  });
  await new Promise((resolve, reject) => server.once('error', reject).listen(0, '127.0.0.1', resolve));
  try {
    const url = 'http://127.0.0.1:' + server.address().port + '/fixture';
    report.loopback = [];
    for (const value of ['Bearer bad', auth]) {
      const res = await fetch(url, {
        headers:{authorization: value}, redirect: 'error', signal: AbortSignal.timeout(3500),
      });
      report.loopback.push(res.status);
      assert.equal(await res.text(), value === auth ? 'ok' : '');
    }
    assert.deepEqual(report.loopback, [401, 200]);
  } finally {
    server.closeAllConnections();
    await new Promise(resolve => server.close(resolve));
  }
  const project = fileURLToPath(new URL('./node-core/', import.meta.url));
  report.core = await exerciseCore(project, pin);
}

try {
  await run();
  report.ok = true;
} catch (error) {
  report.ok = false;
  report.error = error?.code ?? error?.name;
  process.exitCode = 1;
  if (process.platform !== 'ios') console.error(error);
}
await writeFile(join(work, 'node.tmp'), JSON.stringify(report), {flag:'wx', mode:0o600});
await rename(join(work, 'node.tmp'), join(work, 'node.json'));
