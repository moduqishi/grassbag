import test from 'node:test';
import assert from 'node:assert/strict';
import { createServer } from 'node:http';
import { execFileSync } from 'node:child_process';
import { mkdtempSync, mkdirSync, rmSync, symlinkSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';

import { Router, sendError, sendJson } from '../lib/http-util.js';
import { registerSystemDomain, scanClientEntrySlots } from '../lib/domains/system.js';

async function startSystemServer({ gateway, ctx, dnsLookup = undefined, pluginAutoUpdater = null }) {
  const router = new Router();
  registerSystemDomain(router, { ctx, gateway, dnsLookup, pluginAutoUpdater });
  const peer = { id: 'p-r49-a2-security', signal: new AbortController().signal };
  const server = createServer(async (req, res) => {
    try {
      const u = new URL(req.url, 'http://127.0.0.1');
      const rel = u.pathname.replace(/^\/gbridge\/v1/, '') || '/';
      const matched = router.match(req.method, rel);
      if (matched.kind !== 'match') {
        sendJson(res, 404, { v: 1, error: { code: 'gbridge/not_found', message: 'not found' } });
        return;
      }
      await matched.route.handler(req, res, {
        params: matched.params,
        searchParams: u.searchParams,
        peer,
        mode: 'lan',
      });
    } catch (err) {
      sendError(res, err);
    }
  });
  await new Promise((resolve) => server.listen(0, '127.0.0.1', resolve));
  const { port } = server.address();
  return {
    baseUrl: `http://127.0.0.1:${port}/gbridge/v1`,
    close: () => new Promise((resolve) => {
      server.closeAllConnections?.();
      server.close(() => resolve());
    }),
  };
}

function tryCreateFifo(fifoPath) {
  if (process.platform === 'win32') return false;
  try {
    execFileSync('mkfifo', [fifoPath], { stdio: 'ignore' });
    return true;
  } catch {
    return false;
  }
}

// ---------------------------------------------------------------------------
// 1. POST /plugins/bundles/:name/update: SSRF / DNS / validation / sanitization
// ---------------------------------------------------------------------------
test('POST /plugins/bundles/:name/update rejects SSRF/userinfo/DNS-rebinding options.registry, non-plain options, and invalid name/version without calling gateway', async (t) => {
  const rpcCalls = [];
  const gateway = {
    has: (ep) => ep === 'pluginManager/listVersions' || ep === 'pluginManager/updateBundle',
    async call(ep, args) {
      rpcCalls.push({ ep, args });
      if (ep === 'pluginManager/listVersions') {
        return { installed: '1.0.0', versions: ['1.2.0', '1.1.0'] };
      }
      if (ep === 'pluginManager/updateBundle') {
        return { ok: true, updated: args };
      }
      return null;
    },
  };
  const dnsLookup = async (host) => {
    if (host === 'registry.npmjs.org' || host === 'registry.npmmirror.com') {
      return [{ address: '104.16.25.34', family: 4 }];
    }
    if (host === 'rebind-private.example.test') {
      return [
        { address: '93.184.216.34', family: 4 },
        { address: '10.0.0.42', family: 4 },
      ];
    }
    if (host === 'rebind-imds.example.test') {
      return [{ address: '169.254.169.254', family: 4 }];
    }
    if (host === 'rebind-loopback.example.test') {
      return [{ address: '127.0.0.1', family: 4 }];
    }
    throw Object.assign(new Error(`ENOTFOUND ${host}`), { code: 'ENOTFOUND' });
  };
  const ctx = { get: () => null, logger: { warn: () => {}, debug: () => {} } };
  const srv = await startSystemServer({ gateway, ctx, dnsLookup });
  t.after(() => srv.close());

  const postUpdate = async (nameSegment, rawBody) => {
    const resp = await fetch(`${srv.baseUrl}/plugins/bundles/${nameSegment}/update`, {
      method: 'POST',
      headers: { 'content-type': 'application/json' },
      body: typeof rawBody === 'string' ? rawBody : JSON.stringify(rawBody),
    });
    return { status: resp.status, json: await resp.json() };
  };

  // 1a. Malicious / SSRF / userinfo / DNS-rebinding options.registry & sibling URL options
  const badOptionPayloads = [
    { version: '1.2.0', options: { registry: 'http://127.0.0.1:8080' } },
    { version: '1.2.0', options: { registry: 'http://localhost:4873' } },
    { version: '1.2.0', options: { registry: 'http://[::1]:4873' } },
    { version: '1.2.0', options: { registry: 'http://169.254.169.254/latest/meta-data' } },
    { version: '1.2.0', options: { registry: 'http://100.100.100.200/latest/meta-data' } },
    { version: '1.2.0', options: { registry: 'http://[fd00:ec2::254]/latest/meta-data' } },
    { version: '1.2.0', options: { registry: 'http://10.0.0.1:4873' } },
    { version: '1.2.0', options: { registry: 'http://192.168.1.1:4873' } },
    { version: '1.2.0', options: { registry: 'file:///etc/passwd' } },
    { version: '1.2.0', options: { registry: 'ftp://registry.npmjs.org/' } },
    { version: '1.2.0', options: { registry: 'https://user:pass@registry.npmjs.org' } },
    { version: '1.2.0', options: { registry: 'https://rebind-private.example.test/' } },
    { version: '1.2.0', options: { registry: 'https://rebind-imds.example.test/' } },
    { version: '1.2.0', options: { registry: 'https://rebind-loopback.example.test/' } },
    { version: '1.2.0', options: { registry: 'https://nxdomain.example.test/' } },
    { version: '1.2.0', options: { registry: 'https://registry.npmjs.org/\r\nX-Injected: 1' } },
    { version: '1.2.0', options: { registry: '   ' } },
    { version: '1.2.0', options: { registry: 12345 } },
    // Sibling URL fields in options
    { version: '1.2.0', options: { url: 'http://127.0.0.1:8080/evil.tgz' } },
    { version: '1.2.0', options: { tarballUrl: 'http://169.254.169.254/latest/meta-data' } },
    { version: '1.2.0', options: { proxy: 'http://127.0.0.1:9000' } },
    { version: '1.2.0', options: { registries: ['https://registry.npmjs.org', 'http://127.0.0.1:8080'] } },
    { version: '1.2.0', options: { registries: 'https://registry.npmjs.org' } },
    // Non-plain-object options
    { version: '1.2.0', options: null },
    { version: '1.2.0', options: ['https://registry.npmjs.org'] },
    { version: '1.2.0', options: 'https://registry.npmjs.org' },
    { version: '1.2.0', options: 123 },
    { version: '1.2.0', options: true },
  ];

  for (const payload of badOptionPayloads) {
    const before = rpcCalls.length;
    const res = await postUpdate('demo-plugin', payload);
    assert.equal(
      res.status,
      400,
      `expected 400 for payload ${JSON.stringify(payload)}, got ${res.status}`,
    );
    assert.equal(res.json?.error?.code, 'gbridge/validation_error');
    assert.equal(
      rpcCalls.length,
      before,
      `gateway must not be called for invalid payload ${JSON.stringify(payload)}`,
    );
  }

  // 1b. Invalid params.name (whitespace / control chars / traversal / malformed)
  for (const badName of [
    encodeURIComponent(' '),
    encodeURIComponent(' demo-plugin'),
    encodeURIComponent('demo-plugin '),
    encodeURIComponent('demo plugin'),
    encodeURIComponent('demo\nplugin'),
    encodeURIComponent('demo\x00plugin'),
    encodeURIComponent('../evil'),
    encodeURIComponent('UpperCasePkg'),
  ]) {
    const before = rpcCalls.length;
    const res = await postUpdate(badName, { version: '1.2.0' });
    assert.equal(res.status, 400, `expected 400 for bad name segment ${badName}`);
    assert.equal(res.json?.error?.code, 'gbridge/validation_error');
    assert.equal(rpcCalls.length, before, `gateway must not be called for bad name ${badName}`);
  }

  // 1c. Invalid body.version (non-string, control chars, whitespace anomalies, flags, URLs)
  for (const badVersion of [
    123,
    true,
    ['1.0.0'],
    { version: '1.0.0' },
    '   ',
    '1.0.0 --registry=http://127.0.0.1:8080',
    '1.0.0\r\nX-Test: 1',
    '1.0.0\x00',
    '1.0.0\t2',
    '--registry=http://127.0.0.1:8080',
    'http://127.0.0.1:8080/evil.tgz',
    'file:///etc/passwd',
    '../../etc/passwd',
    '1.0.0/extra',
  ]) {
    const before = rpcCalls.length;
    const res = await postUpdate('demo-plugin', { version: badVersion });
    assert.equal(res.status, 400, `expected 400 for bad version ${JSON.stringify(badVersion)}`);
    assert.equal(res.json?.error?.code, 'gbridge/validation_error');
    assert.equal(rpcCalls.length, before, `gateway must not be called for bad version ${JSON.stringify(badVersion)}`);
  }

  // 1d. Valid normal update without options succeeds (and resolves latest via listVersions)
  const okNoOpts = await postUpdate('demo-plugin', {});
  assert.equal(okNoOpts.status, 200);
  assert.equal(rpcCalls.at(-2)?.ep, 'pluginManager/listVersions');
  assert.deepEqual(rpcCalls.at(-2)?.args, { name: 'demo-plugin' });
  assert.equal(rpcCalls.at(-1)?.ep, 'pluginManager/updateBundle');
  assert.deepEqual(rpcCalls.at(-1)?.args, { name: 'demo-plugin', version: '1.2.0' });

  // 1e. Valid public registry & scoped bundle succeeds; prototype pollution keys are stripped cleanly
  const rawProtoPayload = JSON.stringify({
    version: '1.2.3-rc.1',
    options: {
      registry: ' https://registry.npmjs.org ',
      force: true,
      nested: { keep: 'ok' },
    },
  }).replace(
    '"force":true',
    '"__proto__":{"r49Polluted":true},"constructor":{"r49Polluted":true},"prototype":{"r49Polluted":true},"force":true',
  ).replace(
    '"keep":"ok"',
    '"__proto__":{"r49NestedPolluted":true},"keep":"ok"',
  );

  const okWithReg = await postUpdate(encodeURIComponent('@deepseek-ai/demo-plugin'), rawProtoPayload);
  assert.equal(okWithReg.status, 200);
  const updateCall = rpcCalls.at(-1);
  assert.equal(updateCall?.ep, 'pluginManager/updateBundle');
  assert.equal(updateCall?.args?.name, '@deepseek-ai/demo-plugin');
  assert.equal(updateCall?.args?.version, '1.2.3-rc.1');
  assert.deepEqual(updateCall?.args?.options, {
    registry: 'https://registry.npmjs.org',
    force: true,
    nested: { keep: 'ok' },
  });
  assert.equal(Object.hasOwn(updateCall.args.options, '__proto__'), false);
  assert.equal(Object.hasOwn(updateCall.args.options, 'constructor'), false);
  assert.equal(Object.hasOwn(updateCall.args.options, 'prototype'), false);
  assert.equal(Object.hasOwn(updateCall.args.options.nested, '__proto__'), false);
  assert.equal(({}).r49Polluted, undefined);
  assert.equal(({}).r49NestedPolluted, undefined);
});

// ---------------------------------------------------------------------------
// 2. handleReadBundleDetail disk fallback: symlink escape, >2 MiB OOM, FIFO
// ---------------------------------------------------------------------------
test('handleReadBundleDetail disk fallback blocks outside README symlinks, rejects >2 MiB READMEs, skips non-regular/FIFO READMEs, and reads valid regular READMEs', async (t) => {
  const tmpBase = mkdtempSync(join(tmpdir(), 'gb-r49-readme-sec-'));
  t.after(() => rmSync(tmpBase, { recursive: true, force: true }));

  const nmDir = join(tmpBase, 'node_modules');
  const outsideSecret = join(tmpBase, 'secret-outside.txt');
  mkdirSync(nmDir, { recursive: true });
  writeFileSync(outsideSecret, 'TOP-SECRET-OUTSIDE-README-CONTENT');

  // Bundle 1: README.md is a symlink to outside secret file
  const symlinkBundleDir = join(nmDir, 'symlink-readme-pkg');
  mkdirSync(symlinkBundleDir, { recursive: true });
  writeFileSync(join(symlinkBundleDir, 'package.json'), JSON.stringify({ name: 'symlink-readme-pkg', version: '1.0.0' }));
  symlinkSync(outsideSecret, join(symlinkBundleDir, 'README.md'), 'file');

  // Bundle 2: README.zh-CN.md is a symlink to outside secret, while README.md is a legitimate regular file
  const partialSymlinkDir = join(nmDir, 'partial-symlink-pkg');
  mkdirSync(partialSymlinkDir, { recursive: true });
  writeFileSync(join(partialSymlinkDir, 'package.json'), JSON.stringify({ name: 'partial-symlink-pkg', version: '1.0.0' }));
  symlinkSync(outsideSecret, join(partialSymlinkDir, 'README.zh-CN.md'), 'file');
  writeFileSync(join(partialSymlinkDir, 'README.md'), '# Safe Fallback README');

  // Bundle 3: Oversized README.md (> 2 MiB)
  const hugeBundleDir = join(nmDir, 'huge-readme-pkg');
  mkdirSync(hugeBundleDir, { recursive: true });
  writeFileSync(join(hugeBundleDir, 'package.json'), JSON.stringify({ name: 'huge-readme-pkg', version: '1.0.0' }));
  writeFileSync(join(hugeBundleDir, 'README.md'), Buffer.alloc(2 * 1024 * 1024 + 1, 0x41));

  // Bundle 4: Normal regular README.md inside bundle
  const validBundleDir = join(nmDir, 'valid-readme-pkg');
  mkdirSync(validBundleDir, { recursive: true });
  writeFileSync(join(validBundleDir, 'package.json'), JSON.stringify({ name: 'valid-readme-pkg', version: '1.0.0' }));
  writeFileSync(join(validBundleDir, 'README.md'), '# Legitimate Plugin\nSafe content.');

  // Bundle 5: README.md is a directory (non-regular file)
  const dirReadmeBundleDir = join(nmDir, 'dir-readme-pkg');
  mkdirSync(join(dirReadmeBundleDir, 'README.md'), { recursive: true });
  writeFileSync(join(dirReadmeBundleDir, 'package.json'), JSON.stringify({ name: 'dir-readme-pkg', version: '1.0.0' }));

  // Bundle 6: README.md is a FIFO named pipe (POSIX)
  const fifoBundleDir = join(nmDir, 'fifo-readme-pkg');
  mkdirSync(fifoBundleDir, { recursive: true });
  writeFileSync(join(fifoBundleDir, 'package.json'), JSON.stringify({ name: 'fifo-readme-pkg', version: '1.0.0' }));
  const fifoCreated = tryCreateFifo(join(fifoBundleDir, 'README.md'));

  const gateway = { has: () => false, async call() { return null; } };
  const ctx = {
    get: (k) => (k === 'profileContext' ? { dir: tmpBase } : null),
    logger: { warn: () => {}, debug: () => {} },
  };
  const srv = await startSystemServer({ gateway, ctx });
  t.after(() => srv.close());

  // 2a. Outside symlink README is rejected and never leaks content
  for (const url of [
    `${srv.baseUrl}/plugins/bundle-detail?name=symlink-readme-pkg`,
    `${srv.baseUrl}/plugins/bundles/symlink-readme-pkg/detail`,
  ]) {
    const resp = await fetch(url);
    assert.equal(resp.status, 200);
    const json = await resp.json();
    assert.equal(json?.detail?.status, 'none');
    assert.equal(JSON.stringify(json).includes('TOP-SECRET-OUTSIDE-README-CONTENT'), false);
  }

  // 2b. Outside symlink README.zh-CN.md is skipped; falls back safely to regular README.md
  const partialResp = await fetch(`${srv.baseUrl}/plugins/bundle-detail?name=partial-symlink-pkg`);
  assert.equal(partialResp.status, 200);
  const partialJson = await partialResp.json();
  assert.equal(partialJson?.detail?.status, 'found');
  assert.equal(partialJson?.detail?.path, 'README.md');
  assert.equal(partialJson?.detail?.markdown, '# Safe Fallback README');

  // 2c. Oversized (> 2 MiB) README.md is rejected and never returned
  const hugeResp = await fetch(`${srv.baseUrl}/plugins/bundle-detail?name=huge-readme-pkg`);
  assert.equal(hugeResp.status, 200);
  const hugeJson = await hugeResp.json();
  assert.equal(hugeJson?.detail?.status, 'none');
  assert.equal(hugeJson?.detail?.markdown, undefined);

  // 2d. Normal regular README.md is returned cleanly
  const validResp = await fetch(`${srv.baseUrl}/plugins/bundles/valid-readme-pkg/detail`);
  assert.equal(validResp.status, 200);
  const validJson = await validResp.json();
  assert.equal(validJson?.detail?.status, 'found');
  assert.equal(validJson?.detail?.origin, 'disk');
  assert.equal(validJson?.detail?.path, 'README.md');
  assert.equal(validJson?.detail?.markdown, '# Legitimate Plugin\nSafe content.');

  // 2e. Directory README.md is skipped cleanly
  const dirResp = await fetch(`${srv.baseUrl}/plugins/bundle-detail?name=dir-readme-pkg`);
  assert.equal(dirResp.status, 200);
  assert.equal((await dirResp.json())?.detail?.status, 'none');

  // 2f. FIFO README.md is skipped without blocking
  if (fifoCreated) {
    const fifoResp = await fetch(`${srv.baseUrl}/plugins/bundle-detail?name=fifo-readme-pkg`, {
      signal: AbortSignal.timeout(2000),
    });
    assert.equal(fifoResp.status, 200);
    assert.equal((await fifoResp.json())?.detail?.status, 'none');
  }
});

// ---------------------------------------------------------------------------
// 3. scanClientEntrySlots: bounded 256_000-byte read & non-regular/FIFO safety
// ---------------------------------------------------------------------------
test('scanClientEntrySlots performs bounded 256_000-byte reads on huge entries and safely skips non-regular/FIFO/outside files', async (t) => {
  const tmpBase = mkdtempSync(join(tmpdir(), 'gb-r49-client-scan-'));
  t.after(() => rmSync(tmpBase, { recursive: true, force: true }));

  // 3a. Huge (> 3 MiB) client entry: head slots within 256 KiB are detected; tail slots past 256 KiB are NOT read
  const hugeBundleDir = join(tmpBase, 'huge-client-pkg');
  mkdirSync(hugeBundleDir, { recursive: true });
  const headCode = [
    'const PANEL_ID = "head-panel";',
    'registerSlot({ name: "sidebar.panellist", id: PANEL_ID });',
    'registerSlot({ name: "settings.section", id: "head-settings" });',
    '\n',
  ].join('\n');
  const paddingBytes = 300_000;
  const tailCode = [
    '\nregisterSlot({ name: "topbar.tailOnly", id: "tail-panel" });',
    'registerSlot({ name: "settings.section", id: "tail-settings" });',
    '\n',
  ].join('\n');
  const extraTailPadding = Buffer.alloc(3 * 1024 * 1024, 0x20);
  writeFileSync(
    join(hugeBundleDir, 'client.js'),
    Buffer.concat([
      Buffer.from(headCode, 'utf8'),
      Buffer.alloc(paddingBytes, 0x20),
      Buffer.from(tailCode, 'utf8'),
      extraTailPadding,
    ]),
  );

  const scanned = await scanClientEntrySlots(hugeBundleDir, {
    exports: { './client': './client.js' },
  });
  assert.deepEqual(scanned.clientSlots.sort(), ['settings.section', 'sidebar.panellist']);
  assert.deepEqual(scanned.clientPanelIds, ['head-panel']);
  assert.deepEqual(scanned.clientSettingsSectionIds, ['head-settings']);
  assert.equal(scanned.clientSlots.includes('topbar.tailOnly'), false);
  assert.equal(scanned.clientSettingsSectionIds.includes('tail-settings'), false);

  // 3b. Non-regular entry (directory) returns empty safely
  const dirEntryBundle = join(tmpBase, 'dir-entry-pkg');
  mkdirSync(join(dirEntryBundle, 'client-dir'), { recursive: true });
  const dirScanned = await scanClientEntrySlots(dirEntryBundle, {
    exports: { './client': './client-dir' },
  });
  assert.deepEqual(dirScanned, { clientSlots: [], clientPanelIds: [], clientSettingsSectionIds: [] });

  // 3c. Outside symlink entry is blocked and returns empty
  const outsideJs = join(tmpBase, 'outside-client.js');
  writeFileSync(outsideJs, 'registerSlot({ name: "sidebar.panellist", id: "leaked" });');
  const symlinkEntryBundle = join(tmpBase, 'symlink-entry-pkg');
  mkdirSync(symlinkEntryBundle, { recursive: true });
  symlinkSync(outsideJs, join(symlinkEntryBundle, 'client.js'), 'file');
  const symlinkScanned = await scanClientEntrySlots(symlinkEntryBundle, {
    exports: { './client': './client.js' },
  });
  assert.deepEqual(symlinkScanned, { clientSlots: [], clientPanelIds: [], clientSettingsSectionIds: [] });

  // 3d. FIFO client entry does not block and returns empty
  const fifoEntryBundle = join(tmpBase, 'fifo-entry-pkg');
  mkdirSync(fifoEntryBundle, { recursive: true });
  const fifoClientPath = join(fifoEntryBundle, 'client.fifo');
  if (tryCreateFifo(fifoClientPath)) {
    const fifoResult = await Promise.race([
      scanClientEntrySlots(fifoEntryBundle, { exports: { './client': './client.fifo' } }),
      new Promise((_, reject) => setTimeout(() => reject(new Error('scanClientEntrySlots blocked on FIFO')), 2000)),
    ]);
    assert.deepEqual(fifoResult, { clientSlots: [], clientPanelIds: [], clientSettingsSectionIds: [] });
  }
});
