import test from 'node:test';
import assert from 'node:assert/strict';
import { createServer } from 'node:http';
import { execFileSync } from 'node:child_process';
import { lstatSync, mkdtempSync, mkdirSync, rmSync, symlinkSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';

import { Router, sendError, sendJson } from '../lib/http-util.js';
import {
  readRegularFileBytesBounded,
  registerSystemDomain,
} from '../lib/domains/system.js';

async function startSystemServer({ gateway, ctx, dnsLookup = undefined }) {
  const router = new Router();
  registerSystemDomain(router, { ctx, gateway, dnsLookup });
  const peer = { id: 'p-r50-a2-security', signal: new AbortController().signal };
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
// 1. POST /plugins/inspect & POST /plugins/install: URL / proxy / registries SSRF,
//    nested options, prototype pollution stripping, and spec hardening
// ---------------------------------------------------------------------------
test('POST /plugins/inspect and POST /plugins/install block all URL/proxy/registries SSRF vectors, strip prototype pollution keys, and harden spec parsing', async (t) => {
  const rpcCalls = [];
  const gateway = {
    has: () => true,
    async call(ep, args) {
      rpcCalls.push({ ep, args });
      return { ok: true, received: args };
    },
  };
  const dnsLookup = async (host) => {
    if (
      host === 'registry.npmjs.org' ||
      host === 'registry.npmmirror.com' ||
      host === 'cdn.example.test' ||
      host === 'proxy.example.test'
    ) {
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

  const postJson = async (endpoint, rawBody) => {
    const resp = await fetch(`${srv.baseUrl}${endpoint}`, {
      method: 'POST',
      headers: { 'content-type': 'application/json' },
      body: typeof rawBody === 'string' ? rawBody : JSON.stringify(rawBody),
    });
    return { status: resp.status, json: await resp.json() };
  };

  const urlFields = [
    'registry',
    'registryUrl',
    'url',
    'tarball',
    'tarballUrl',
    'marketUrl',
    'indexUrl',
    'proxy',
    'httpProxy',
    'httpsProxy',
  ];

  const badUrls = [
    'http://127.0.0.1:8080/evil',
    'http://169.254.169.254/latest/meta-data/',
    'http://100.100.100.200/latest/meta-data/',
    'http://[fd00:ec2::254]/latest/meta-data/',
    'http://10.0.0.1:4873/',
    'https://rebind-private.example.test/pkg.tgz',
    'https://rebind-imds.example.test/pkg.tgz',
    'https://rebind-loopback.example.test/pkg.tgz',
    'https://user:pass@registry.npmjs.org/',
    'file:///etc/passwd',
    'ftp://registry.npmjs.org/pkg.tgz',
    '   ',
  ];

  // 1a. Reject bad URLs across ALL top-level and options URL/proxy keys + registries + nested objects/arrays
  const badPayloads = [];
  for (const field of urlFields) {
    badPayloads.push({ spec: 'my-plugin', [field]: badUrls[0] });
    badPayloads.push({ spec: 'my-plugin', [field]: badUrls[1] });
    badPayloads.push({ spec: 'my-plugin', [field]: badUrls[5] });
    badPayloads.push({ spec: 'my-plugin', [field]: badUrls[9] });
    badPayloads.push({ spec: 'my-plugin', [field]: 12345 });
    badPayloads.push({ spec: 'my-plugin', options: { [field]: badUrls[0] } });
    badPayloads.push({ spec: 'my-plugin', options: { [field]: badUrls[2] } });
    badPayloads.push({ spec: 'my-plugin', options: { [field]: badUrls[6] } });
    badPayloads.push({ spec: 'my-plugin', options: { [field]: badUrls[10] } });
    badPayloads.push({ spec: 'my-plugin', options: { [field]: badUrls[11] } });
    badPayloads.push({ spec: 'my-plugin', options: { nested: { [field]: badUrls[1] } } });
    badPayloads.push({ spec: 'my-plugin', options: { targets: [{ [field]: badUrls[7] }] } });
  }
  for (const badUrl of badUrls) {
    badPayloads.push({ spec: 'my-plugin', registries: ['https://registry.npmjs.org', badUrl] });
    badPayloads.push({ spec: 'my-plugin', options: { registries: ['https://registry.npmjs.org', badUrl] } });
  }
  badPayloads.push(
    { spec: 'my-plugin', registries: 'https://registry.npmjs.org' },
    { spec: 'my-plugin', options: { registries: 'https://registry.npmjs.org' } },
    { spec: 'my-plugin', options: { registries: [123] } },
    { spec: 'my-plugin', options: { nested: { registries: ['http://127.0.0.1:4873'] } } },
    // Non-plain options
    { spec: 'my-plugin', options: null },
    { spec: 'my-plugin', options: ['https://registry.npmjs.org'] },
    { spec: 'my-plugin', options: 'https://registry.npmjs.org' },
    { spec: 'my-plugin', options: 42 },
  );

  // 1b. Malicious spec forms: package-prefixed URLs, DNS rebinding, illegal protocols, local paths, flag injection
  const badSpecs = [
    'pkg@http://127.0.0.1:8080/a.tgz',
    'pkg@http://localhost:4873/a.tgz',
    'pkg@https://169.254.169.254/latest/meta-data/',
    '@scope/pkg@http://169.254.169.254/latest/meta-data/',
    '@scope/pkg@http://100.100.100.200/latest/meta-data/',
    '@scope/pkg@http://[fd00:ec2::254]/a.tgz',
    '@scope/pkg@https://rebind-private.example.test/a.tgz',
    'pkg@https://rebind-imds.example.test/a.tgz',
    'pkg@https://user:pass@cdn.example.test/a.tgz',
    'pkg@//169.254.169.254/evil.tgz',
    'pkg@git+http://10.0.0.1/repo.git',
    'pkg@git+https://github.com/org/repo.git',
    'pkg@file:///etc/passwd',
    'pkg@FILE:///etc/passwd',
    'pkg@file:../secret',
    'pkg@ftp://cdn.example.test/a.tgz',
    'pkg@npm:other@http://127.0.0.1/a.tgz',
    'pkg@/etc/passwd',
    'pkg@./local-pkg',
    'pkg@../secret',
    'pkg@~/foo',
    'pkg@C:\\Windows\\System32',
    'pkg@ http://127.0.0.1:8080/a.tgz',
    'pkg@',
    'file:///etc/passwd',
    'FILE:///etc/passwd',
    'file:./local-pkg',
    '/etc/passwd',
    './local-pkg',
    '../secret',
    '~/foo',
    '~',
    '.',
    '..',
    'C:\\Users\\victim\\pkg.tgz',
    'D:/evil/pkg.tgz',
    'subdir\\evil.tgz',
    'subdir/evil.tgz',
    '--registry=http://127.0.0.1:8080',
    'my-plugin@1.0.0 --registry=http://127.0.0.1:8080',
    '   ',
    '',
    12345,
  ];
  for (const spec of badSpecs) {
    badPayloads.push({ spec });
  }

  for (const endpoint of ['/plugins/inspect', '/plugins/install']) {
    for (const payload of badPayloads) {
      const before = rpcCalls.length;
      const res = await postJson(endpoint, payload);
      assert.equal(
        res.status,
        400,
        `expected ${endpoint} to reject ${JSON.stringify(payload)} with 400, got ${res.status}`,
      );
      assert.equal(res.json?.error?.code, 'gbridge/validation_error');
      assert.equal(
        rpcCalls.length,
        before,
        `gateway must not be called on ${endpoint} for ${JSON.stringify(payload)}`,
      );
    }

    // Non-object JSON body rejected with 400
    const beforeArr = rpcCalls.length;
    const arrRes = await postJson(endpoint, '["not-an-object"]');
    assert.equal(arrRes.status, 400);
    assert.equal(arrRes.json?.error?.code, 'gbridge/validation_error');
    assert.equal(rpcCalls.length, beforeArr);
  }

  // 1c. Prototype pollution keys stripped at top-level, in options, and in nested objects/arrays;
  //     valid public URLs and legitimate npm/URL specs pass through cleanly.
  const rawProtoPayload = JSON.stringify({
    spec: '@scope/my-plugin@1.2.3',
    registryUrl: ' https://registry.npmjs.org ',
    proxy: 'https://proxy.example.test:8443',
    registries: [' https://registry.npmjs.org ', 'https://registry.npmmirror.com'],
    options: {
      registry: ' https://registry.npmmirror.com ',
      tarballUrl: 'https://cdn.example.test/pkgs/my-plugin-1.2.3.tgz',
      httpProxy: 'https://proxy.example.test:8080',
      httpsProxy: 'https://proxy.example.test:8443',
      registries: ['https://registry.npmjs.org'],
      force: true,
      nested: { keep: 'ok' },
    },
  })
    .replace(
      '"spec":"@scope/my-plugin@1.2.3"',
      '"__proto__":{"r50TopPolluted":true},"constructor":{"r50TopPolluted":true},"prototype":{"r50TopPolluted":true},"spec":"@scope/my-plugin@1.2.3"',
    )
    .replace(
      '"force":true',
      '"__proto__":{"r50OptPolluted":true},"constructor":{"r50OptPolluted":true},"prototype":{"r50OptPolluted":true},"force":true',
    )
    .replace(
      '"keep":"ok"',
      '"__proto__":{"r50NestedPolluted":true},"keep":"ok"',
    );

  for (const endpoint of ['/plugins/inspect', '/plugins/install']) {
    const res = await postJson(endpoint, rawProtoPayload);
    assert.equal(res.status, 200, `expected 200 on ${endpoint} for valid sanitized payload`);
    const call = rpcCalls.at(-1);
    assert.equal(call?.args?.spec, '@scope/my-plugin@1.2.3');
    assert.equal(call?.args?.registryUrl, 'https://registry.npmjs.org');
    assert.equal(call?.args?.proxy, 'https://proxy.example.test:8443');
    assert.deepEqual(call?.args?.registries, ['https://registry.npmjs.org', 'https://registry.npmmirror.com']);
    assert.equal(call?.args?.options?.registry, 'https://registry.npmmirror.com');
    assert.equal(call?.args?.options?.tarballUrl, 'https://cdn.example.test/pkgs/my-plugin-1.2.3.tgz');
    assert.equal(call?.args?.options?.httpProxy, 'https://proxy.example.test:8080');
    assert.equal(call?.args?.options?.httpsProxy, 'https://proxy.example.test:8443');
    assert.deepEqual(call?.args?.options?.registries, ['https://registry.npmjs.org']);
    assert.deepEqual(call?.args?.options?.nested, { keep: 'ok' });

    assert.equal(Object.hasOwn(call.args, '__proto__'), false);
    assert.equal(Object.hasOwn(call.args, 'constructor'), false);
    assert.equal(Object.hasOwn(call.args, 'prototype'), false);
    assert.equal(Object.hasOwn(call.args.options, '__proto__'), false);
    assert.equal(Object.hasOwn(call.args.options, 'constructor'), false);
    assert.equal(Object.hasOwn(call.args.options, 'prototype'), false);
    assert.equal(Object.hasOwn(call.args.options.nested, '__proto__'), false);
    assert.equal(({}).r50TopPolluted, undefined);
    assert.equal(({}).r50OptPolluted, undefined);
    assert.equal(({}).r50NestedPolluted, undefined);
  }

  // 1d. Legitimate npm specs & public URL specs (including package-prefixed public URLs) succeed
  const goodSpecs = [
    'my-plugin',
    'my-plugin@1.2.3',
    'my-plugin@latest',
    '@scope/my-plugin',
    '@scope/my-plugin@1.2.3',
    '@scope/my-plugin@^1.2.3-rc.1',
    'https://cdn.example.test/pkgs/demo-1.0.0.tgz',
    'my-plugin@https://cdn.example.test/pkgs/demo-1.0.0.tgz',
    '@scope/my-plugin@https://cdn.example.test/pkgs/demo-1.0.0.tgz',
  ];
  for (const endpoint of ['/plugins/inspect', '/plugins/install']) {
    for (const spec of goodSpecs) {
      const res = await postJson(endpoint, { spec });
      assert.equal(res.status, 200, `expected ${endpoint} to allow valid spec ${spec}`);
      assert.equal(rpcCalls.at(-1)?.args?.spec, spec);
    }
  }
});

// ---------------------------------------------------------------------------
// 2. GET /plugins/detail-file & readRegularFileBytesBounded:
//    symlink blocking, docPath escape blocking, >2 MiB limit, FIFO/non-regular safety,
//    and fd-level TOCTOU (dev/ino & O_NOFOLLOW)
// ---------------------------------------------------------------------------
test('GET /plugins/detail-file blocks symlinks, docPath escapes, >2 MiB files, directories, and FIFOs while serving valid files', async (t) => {
  const tmpBase = mkdtempSync(join(tmpdir(), 'gb-r50-detail-file-sec-'));
  t.after(() => rmSync(tmpBase, { recursive: true, force: true }));

  const nmDir = join(tmpBase, 'node_modules');
  const outsideDir = join(tmpBase, 'outside-secret-dir');
  mkdirSync(nmDir, { recursive: true });
  mkdirSync(outsideDir, { recursive: true });
  const outsideSecret = join(outsideDir, 'secret.txt');
  writeFileSync(outsideSecret, 'TOP-SECRET-OUTSIDE-DETAIL-ASSET');
  writeFileSync(join(outsideDir, 'README.md'), '# Outside README');

  const bundleDir = join(nmDir, 'demo-plugin');
  mkdirSync(join(bundleDir, 'docs'), { recursive: true });
  mkdirSync(join(bundleDir, 'subdir'), { recursive: true });
  writeFileSync(join(bundleDir, 'package.json'), JSON.stringify({ name: 'demo-plugin', version: '1.0.0' }));
  writeFileSync(join(bundleDir, 'README.md'), '# Demo Plugin');
  writeFileSync(join(bundleDir, 'docs', 'guide.md'), '# Guide');

  // Valid regular binary file (PNG-like header + NUL bytes)
  const pngBytes = Buffer.from([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a, 0x00, 0x01, 0x02, 0x03]);
  writeFileSync(join(bundleDir, 'docs', 'logo.png'), pngBytes);

  // Exact 2 MiB file (must be allowed)
  const exact2MiB = Buffer.alloc(2 * 1024 * 1024, 0x42);
  writeFileSync(join(bundleDir, 'exact-2mib.bin'), exact2MiB);

  // Oversized 2 MiB + 1 byte file (must be rejected with 413)
  writeFileSync(join(bundleDir, 'over-2mib.bin'), Buffer.alloc(2 * 1024 * 1024 + 1, 0x43));

  // Symlink pointing outside bundle
  symlinkSync(outsideSecret, join(bundleDir, 'outside-link.txt'), 'file');

  // Symlink pointing inside bundle (O_NOFOLLOW / lstat must also block direct symlink target)
  symlinkSync(join(bundleDir, 'docs', 'logo.png'), join(bundleDir, 'inside-link.png'), 'file');

  // Symlinked directory inside bundle pointing outside bundle (tests docPath baseDir escape & relPath dir escape)
  symlinkSync(outsideDir, join(bundleDir, 'docs-escape-link'), 'dir');

  // FIFO named pipe (POSIX)
  const fifoPath = join(bundleDir, 'pipe.txt');
  const fifoCreated = tryCreateFifo(fifoPath);

  const gateway = { has: () => false, async call() { return null; } };
  const ctx = {
    get: (k) => (k === 'profileContext' ? { dir: tmpBase } : null),
    logger: { warn: () => {}, debug: () => {} },
  };
  const srv = await startSystemServer({ gateway, ctx });
  t.after(() => srv.close());

  // 2a. Outside symlink blocked (404) and never leaks secret
  const outsideLinkResp = await fetch(`${srv.baseUrl}/plugins/detail-file?bundle=demo-plugin&path=outside-link.txt`);
  assert.equal(outsideLinkResp.status, 404);
  assert.equal((await outsideLinkResp.text()).includes('TOP-SECRET-OUTSIDE-DETAIL-ASSET'), false);

  // 2b. Inside symlink blocked (404)
  const insideLinkResp = await fetch(`${srv.baseUrl}/plugins/detail-file?bundle=demo-plugin&path=inside-link.png`);
  assert.equal(insideLinkResp.status, 404);

  // 2c. Symlinked directory in path blocked (404)
  const dirEscapePathResp = await fetch(`${srv.baseUrl}/plugins/detail-file?bundle=demo-plugin&path=docs-escape-link/secret.txt`);
  assert.equal(dirEscapePathResp.status, 404);
  assert.equal((await dirEscapePathResp.text()).includes('TOP-SECRET-OUTSIDE-DETAIL-ASSET'), false);

  // 2d. docPath symlink baseDir escape blocked (404)
  const docEscapeResp = await fetch(
    `${srv.baseUrl}/plugins/detail-file?bundle=demo-plugin&document=docs-escape-link/README.md&path=secret.txt`,
  );
  assert.equal(docEscapeResp.status, 404);
  assert.equal((await docEscapeResp.text()).includes('TOP-SECRET-OUTSIDE-DETAIL-ASSET'), false);

  // 2e. docPath empty / slash-only / dot escape blocked
  for (const qs of [
    'bundle=demo-plugin&document=&path=demo-plugin/README.md',
    'bundle=demo-plugin&document=/&path=demo-plugin/README.md',
    'bundle=demo-plugin&document=../outside-secret-dir/README.md&path=secret.txt',
  ]) {
    const r = await fetch(`${srv.baseUrl}/plugins/detail-file?${qs}`);
    assert.equal(r.status, 400, `expected 400 for query ${qs}, got ${r.status}`);
  }
  const dotDocResp = await fetch(`${srv.baseUrl}/plugins/detail-file?bundle=demo-plugin&document=.&path=demo-plugin/README.md`);
  assert.equal(dotDocResp.status, 404);

  // 2f. Oversized (> 2 MiB) rejected with 413
  const overResp = await fetch(`${srv.baseUrl}/plugins/detail-file?bundle=demo-plugin&path=over-2mib.bin`);
  assert.equal(overResp.status, 413);
  assert.equal((await overResp.json())?.error?.code, 'gbridge/file_too_large');

  // 2g. Directory rejected with 400
  const dirResp = await fetch(`${srv.baseUrl}/plugins/detail-file?bundle=demo-plugin&path=subdir`);
  assert.equal(dirResp.status, 400);
  assert.equal((await dirResp.json())?.error?.code, 'gbridge/validation_error');

  // 2h. FIFO rejected with 400 without blocking
  if (fifoCreated) {
    const fifoResp = await fetch(`${srv.baseUrl}/plugins/detail-file?bundle=demo-plugin&path=pipe.txt`, {
      signal: AbortSignal.timeout(2000),
    });
    assert.equal(fifoResp.status, 400);
    assert.equal((await fifoResp.json())?.error?.code, 'gbridge/validation_error');
  }

  // 2i. Normal valid files (nested docPath + exact 2 MiB binary) succeed cleanly
  const validPngResp = await fetch(
    `${srv.baseUrl}/plugins/detail-file?bundle=demo-plugin&document=docs/guide.md&path=logo.png`,
  );
  assert.equal(validPngResp.status, 200);
  assert.equal(validPngResp.headers.get('content-type'), 'image/png');
  assert.deepEqual(Buffer.from(await validPngResp.arrayBuffer()), pngBytes);

  const exactResp = await fetch(`${srv.baseUrl}/plugins/detail-file?bundle=demo-plugin&path=exact-2mib.bin`);
  assert.equal(exactResp.status, 200);
  assert.equal((await exactResp.arrayBuffer()).byteLength, 2 * 1024 * 1024);
});

test('readRegularFileBytesBounded enforces O_NOFOLLOW, expectedStat dev/ino match, FIFO non-blocking, and maxBytes cap directly', async (t) => {
  const tmpBase = mkdtempSync(join(tmpdir(), 'gb-r50-fd-read-'));
  t.after(() => rmSync(tmpBase, { recursive: true, force: true }));

  const regularPath = join(tmpBase, 'regular.bin');
  const otherPath = join(tmpBase, 'other.bin');
  const dirPath = join(tmpBase, 'dir');
  const linkPath = join(tmpBase, 'link.bin');
  const payload = Buffer.from([0x00, 0x01, 0x02, 0xff, 0xfe, 0xfd]);

  writeFileSync(regularPath, payload);
  writeFileSync(otherPath, Buffer.from('different-file'));
  mkdirSync(dirPath);
  symlinkSync(regularPath, linkPath, 'file');

  // Valid read with matching expectedStat succeeds
  const regStat = lstatSync(regularPath);
  const readBack = await readRegularFileBytesBounded(regularPath, 1024, { expectedStat: regStat });
  assert.deepEqual(readBack, payload);

  // Exact byte limit succeeds; maxBytes - 1 rejects with 413
  const exactRead = await readRegularFileBytesBounded(regularPath, payload.length);
  assert.deepEqual(exactRead, payload);
  await assert.rejects(
    () => readRegularFileBytesBounded(regularPath, payload.length - 1),
    (err) => err?.status === 413 && err?.code === 'gbridge/file_too_large',
  );

  // TOCTOU expectedStat dev/ino mismatch rejects with 404
  const otherStat = lstatSync(otherPath);
  await assert.rejects(
    () => readRegularFileBytesBounded(regularPath, 1024, { expectedStat: otherStat }),
    (err) => err?.status === 404 && err?.code === 'gbridge/not_found',
  );

  // Directory rejects with 400
  await assert.rejects(
    () => readRegularFileBytesBounded(dirPath, 1024),
    (err) => err?.status === 400 && err?.code === 'gbridge/validation_error',
  );

  // Symlink rejected by O_NOFOLLOW with 404 (POSIX)
  if (process.platform !== 'win32') {
    await assert.rejects(
      () => readRegularFileBytesBounded(linkPath, 1024),
      (err) => err?.status === 404 && err?.code === 'gbridge/not_found',
    );
  }

  // FIFO rejected with 400 without blocking (O_NONBLOCK + fh.stat().isFile())
  const fifoPath = join(tmpBase, 'direct.fifo');
  if (tryCreateFifo(fifoPath)) {
    await assert.rejects(
      () => Promise.race([
        readRegularFileBytesBounded(fifoPath, 1024),
        new Promise((_, reject) => setTimeout(() => reject(new Error('readRegularFileBytesBounded blocked on FIFO')), 2000)),
      ]),
      (err) => err?.status === 400 && err?.code === 'gbridge/validation_error',
    );
  }
});
