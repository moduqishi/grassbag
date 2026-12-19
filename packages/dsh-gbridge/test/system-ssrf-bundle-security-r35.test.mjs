import test from 'node:test';
import assert from 'node:assert/strict';
import { createServer } from 'node:http';
import { mkdtempSync, mkdirSync, rmSync, symlinkSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';

import { Router, sendError, sendJson } from '../lib/http-util.js';
import {
  isBlockedMarketOrRegistryHost,
  isValidNpmBundleName,
  registerSystemDomain,
  resolveBundleDirectory,
  resolveBundlePackageAsync,
  validateHttpMarketUrl,
} from '../lib/domains/system.js';

async function startSystemServer({ gateway, ctx }) {
  const router = new Router();
  registerSystemDomain(router, { ctx, gateway });
  const peer = { id: 'p-r35-security', signal: new AbortController().signal };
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

// ---------------------------------------------------------------------------
// 1. isBlockedMarketOrRegistryHost & validateHttpMarketUrl SSRF hardening
// ---------------------------------------------------------------------------
test('isBlockedMarketOrRegistryHost blocks loopback, unspecified, link-local, metadata, and IPv4-mapped variants while allowing public hosts', () => {
  const blockedHosts = [
    '',
    '   ',
    // Cloud metadata & link-local (inherited from isLinkLocalOrMetadataHost)
    'metadata.google.internal',
    'METADATA.GOOGLE.INTERNAL.',
    'metadata.goog',
    '169.254.169.254',
    '169.254.0.1',
    '[fe80::1]',
    'fe80::1%eth0',
    '[febf:ffff::1]',
    '[::ffff:169.254.169.254]',
    '[::ffff:a9fe:a9fe]',
    '[::ffff:0:169.254.169.254]',
    '[::169.254.169.254]',
    // Loopback IPv4 & localhost / *.localhost
    'localhost',
    'LOCALHOST',
    'localhost.',
    'sub.localhost',
    'a.b.localhost.',
    '127.0.0.1',
    '127.0.0.0',
    '127.1.2.3',
    '127.255.255.254',
    // Loopback IPv6 & IPv4-mapped/translated/compatible loopback
    '::1',
    '[::1]',
    '0:0:0:0:0:0:0:1',
    '::ffff:127.0.0.1',
    '[::ffff:127.0.0.1]',
    '::ffff:7f00:1',
    '::ffff:127.255.0.1',
    '::ffff:0:127.0.0.1',
    '::127.0.0.1',
    // Unspecified IPv4 & IPv6
    '0.0.0.0',
    '0.1.2.3',
    '0.255.255.255',
    '::',
    '[::]',
    '0:0:0:0:0:0:0:0',
    '::ffff:0.0.0.0',
    '[::ffff:0:0.0.0.0]',
    // Malformed IPv6
    '[:::1]',
  ];

  for (const host of blockedHosts) {
    assert.equal(isBlockedMarketOrRegistryHost(host), true, `expected host "${host}" to be blocked`);
  }

  const allowedHosts = [
    'registry.npmjs.org',
    'registry.npmmirror.com',
    'market.example.com',
    'localhost.example.com',
    'mylocalhost.com',
    '127.example.com',
    '0.example.com',
    '1.1.1.1',
    '8.8.8.8',
    '[2001:db8::1]',
  ];

  for (const host of allowedHosts) {
    assert.equal(isBlockedMarketOrRegistryHost(host), false, `expected host "${host}" to be allowed`);
  }
});

test('validateHttpMarketUrl rejects control characters, userinfo credentials, and blocked SSRF hosts', () => {
  const invalidUrls = [
    // Control chars (including before/after trim)
    'https://registry.npmjs.org/\x00',
    'https://registry.npmjs.org/\r\nX-Test: 1',
    '\nhttps://registry.npmjs.org/',
    'https://registry.npmjs.org/\t',
    'https://registry.npmjs.org/\x1f',
    'https://registry.npmjs.org/\x7f',
    // Userinfo credentials
    'https://user:pass@registry.npmjs.org/',
    'https://user@registry.npmjs.org/',
    'https://:secret@registry.npmjs.org/',
    'http://admin:1234@market.example.com/index.json',
    // Loopback / localhost / *.localhost / alternate numeric encodings
    'http://127.0.0.1:8080/index.json',
    'http://127.255.255.254/index.json',
    'http://localhost/index.json',
    'https://api.localhost/index.json',
    'http://[::1]:3000/index.json',
    'http://[::ffff:127.0.0.1]/index.json',
    'http://[::ffff:7f00:1]/index.json',
    'http://0x7f000001/index.json',
    'http://2130706433/index.json',
    'http://127.1/index.json',
    // Unspecified addresses
    'http://0.0.0.0/index.json',
    'http://0.1.2.3/index.json',
    'http://0/index.json',
    'http://[::]/index.json',
    'http://[::ffff:0.0.0.0]/index.json',
    // Cloud metadata & link-local
    'http://169.254.169.254/latest/meta-data/',
    'http://metadata.google.internal/computeMetadata/v1/',
    'http://[fe80::1]/index.json',
    'http://[::ffff:169.254.169.254]/index.json',
    // Non-http(s) protocols
    'file:///etc/passwd',
    'ftp://registry.npmjs.org/',
  ];

  for (const badUrl of invalidUrls) {
    assert.throws(
      () => validateHttpMarketUrl(badUrl),
      (err) => err?.status === 400 && err?.code === 'gbridge/validation_error',
      `expected validateHttpMarketUrl to reject "${badUrl}" with 400 gbridge/validation_error`,
    );
  }

  assert.equal(validateHttpMarketUrl('https://registry.npmjs.org'), 'https://registry.npmjs.org');
  assert.equal(validateHttpMarketUrl(' https://registry.npmmirror.com/ '), 'https://registry.npmmirror.com/');
  assert.equal(validateHttpMarketUrl('http://market.example.com:8080/index.json'), 'http://market.example.com:8080/index.json');
});

// ---------------------------------------------------------------------------
// 2. handleListBundleVersions & market routes SSRF protection
// ---------------------------------------------------------------------------
test('GET /plugins/bundle-versions and /plugins/bundles/:name/versions validate registry query via validateHttpMarketUrl', async (t) => {
  const rpcCalls = [];
  const gateway = {
    has: (ep) => ep === 'pluginManager/listVersions',
    async call(ep, args) {
      rpcCalls.push({ ep, args });
      return { versions: ['1.0.0', '1.1.0'] };
    },
  };
  const ctx = { get: () => null, logger: { warn: () => {}, debug: () => {} } };
  const srv = await startSystemServer({ gateway, ctx });
  t.after(() => srv.close());

  const badRegistries = [
    'http://127.0.0.1:8080',
    'http://localhost:4873',
    'http://foo.localhost:4873',
    'http://[::1]:4873',
    'http://[::ffff:127.0.0.1]:4873',
    'http://0.0.0.0:4873',
    'http://[::]:4873',
    'http://169.254.169.254/latest/meta-data/',
    'http://metadata.google.internal/',
    'https://user:pass@registry.npmjs.org',
    'file:///etc/passwd',
    'https://registry.npmjs.org/\r\nX-Injected: 1',
    'https://registry.npmjs.org/\x00',
  ];

  for (const badReg of badRegistries) {
    const before = rpcCalls.length;
    const encoded = encodeURIComponent(badReg);

    const r1 = await fetch(`${srv.baseUrl}/plugins/bundle-versions?name=demo-plugin&registry=${encoded}`);
    assert.equal(r1.status, 400, `/plugins/bundle-versions must reject registry=${badReg}`);
    assert.equal((await r1.json())?.error?.code, 'gbridge/validation_error');

    const r2 = await fetch(`${srv.baseUrl}/plugins/bundles/demo-plugin/versions?registry=${encoded}`);
    assert.equal(r2.status, 400, `/plugins/bundles/:name/versions must reject registry=${badReg}`);
    assert.equal((await r2.json())?.error?.code, 'gbridge/validation_error');

    assert.equal(rpcCalls.length, before, `gateway must not be called for invalid registry=${badReg}`);
  }

  // Empty or omitted registry succeeds without options.registry
  const rNoReg = await fetch(`${srv.baseUrl}/plugins/bundle-versions?name=demo-plugin`);
  assert.equal(rNoReg.status, 200);
  assert.deepEqual(rpcCalls.at(-1)?.args, { name: 'demo-plugin' });

  const rEmptyReg = await fetch(`${srv.baseUrl}/plugins/bundle-versions?name=demo-plugin&registry=`);
  assert.equal(rEmptyReg.status, 200);
  assert.deepEqual(rpcCalls.at(-1)?.args, { name: 'demo-plugin' });

  // Valid public registry succeeds and forwards trimmed URL
  const validReg = 'https://registry.npmmirror.com';
  const rValid = await fetch(
    `${srv.baseUrl}/plugins/bundles/demo-plugin/versions?registry=${encodeURIComponent(` ${validReg} `)}`,
  );
  assert.equal(rValid.status, 200);
  assert.deepEqual(rpcCalls.at(-1)?.args, {
    name: 'demo-plugin',
    options: { registry: validReg },
  });
});

test('GET /plugins/bundle-versions rejects invalid registry even when pluginManager/listVersions is unavailable', async (t) => {
  const gateway = {
    has: () => false,
    async call() {
      throw new Error('should not call gateway');
    },
  };
  const ctx = { get: () => null, logger: { warn: () => {}, debug: () => {} } };
  const srv = await startSystemServer({ gateway, ctx });
  t.after(() => srv.close());

  const resp = await fetch(
    `${srv.baseUrl}/plugins/bundle-versions?name=demo-plugin&registry=${encodeURIComponent('http://127.0.0.1:9000')}`,
  );
  assert.equal(resp.status, 400);
  assert.equal((await resp.json())?.error?.code, 'gbridge/validation_error');
});

test('market routes reject SSRF/userinfo/control-char URLs via shared validateHttpMarketUrl', async (t) => {
  const rpcCalls = [];
  const gateway = {
    has: () => true,
    async call(ep, args) {
      rpcCalls.push({ ep, args });
      return { ok: true };
    },
  };
  const ctx = { get: () => null, logger: { warn: () => {}, debug: () => {} } };
  const srv = await startSystemServer({ gateway, ctx });
  t.after(() => srv.close());

  for (const badUrl of [
    'http://127.0.0.1:8080/index.json',
    'http://localhost/index.json',
    'http://[::ffff:127.0.0.1]/index.json',
    'http://169.254.169.254/latest/meta-data/',
    'https://user:pass@market.example.com/index.json',
    'https://market.example.com/index.json\n',
  ]) {
    const before = rpcCalls.length;
    const r = await fetch(`${srv.baseUrl}/plugins/market/indexes`, {
      method: 'PUT',
      headers: { 'content-type': 'application/json' },
      body: JSON.stringify({ urls: [badUrl] }),
    });
    assert.equal(r.status, 400, `expected 400 for ${badUrl}`);
    assert.equal((await r.json())?.error?.code, 'gbridge/validation_error');
    assert.equal(rpcCalls.length, before);
  }
});

// ---------------------------------------------------------------------------
// 3. isValidNpmBundleName & symlink boundary checks in bundle resolution
// ---------------------------------------------------------------------------
test('isValidNpmBundleName strictly accepts valid unscoped or @scope/pkg names and rejects traversal/malformed names', () => {
  const validNames = [
    'dsh-gbridge',
    'demo-plugin',
    'lodash.merge',
    'pkg_1',
    'a',
    '@deepseek-ai/dsh-demo',
    '@scope/pkg.name_1-beta',
    '@a/b',
  ];
  for (const name of validNames) {
    assert.equal(isValidNpmBundleName(name), true, `expected "${name}" to be valid`);
  }

  const invalidNames = [
    '',
    ' ',
    ' demo-plugin',
    'demo-plugin ',
    null,
    undefined,
    123,
    '/',
    '/etc/passwd',
    '/demo-plugin',
    '.',
    '..',
    './demo-plugin',
    '../demo-plugin',
    '.hidden',
    '_hidden',
    '-leading-dash',
    'foo..bar',
    'foo/bar',
    'a/b/c',
    '@scope',
    '@scope/',
    '@/pkg',
    '@scope/pkg/extra',
    '@scope/.hidden',
    '@scope/..',
    '@../pkg',
    '@./pkg',
    'demo-plugin/',
    'demo\\plugin',
    'demo-plugin\0',
    'demo\nplugin',
    'demo\rplugin',
    'demo\x1fplugin',
    'demo\x7fplugin',
    'A'.repeat(215),
    'a'.repeat(215),
    'UpperCasePkg',
  ];
  for (const name of invalidNames) {
    assert.equal(isValidNpmBundleName(name), false, `expected "${String(name)}" to be invalid`);
  }
});

test('resolveBundleDirectory and resolveBundlePackageAsync block node_modules symlink escapes and invalid package names', async (t) => {
  const tmpBase = mkdtempSync(join(tmpdir(), 'gb-r35-bundle-sec-'));
  t.after(() => rmSync(tmpBase, { recursive: true, force: true }));

  const nmDir = join(tmpBase, 'node_modules');
  const outsideDir = join(tmpBase, 'outside-secret');
  const siblingPrefixDir = join(tmpBase, 'node_modules_evil');
  mkdirSync(nmDir, { recursive: true });
  mkdirSync(outsideDir, { recursive: true });
  mkdirSync(join(siblingPrefixDir, 'evil-pkg'), { recursive: true });

  // External target with package.json & secret README
  writeFileSync(join(outsideDir, 'package.json'), JSON.stringify({ name: 'escaped', version: '9.9.9' }));
  writeFileSync(join(outsideDir, 'README.md'), 'TOP-SECRET-OUTSIDE');
  writeFileSync(join(siblingPrefixDir, 'evil-pkg', 'package.json'), JSON.stringify({ name: 'evil-pkg', version: '9.9.9' }));

  // Normal unscoped & scoped bundles inside node_modules
  const safeUnscoped = join(nmDir, 'safe-plugin');
  mkdirSync(safeUnscoped, { recursive: true });
  writeFileSync(join(safeUnscoped, 'package.json'), JSON.stringify({ name: 'safe-plugin', version: '1.0.0' }));
  writeFileSync(join(safeUnscoped, 'README.md'), '# Safe Plugin');

  const safeScoped = join(nmDir, '@deepseek-ai', 'safe-scoped');
  mkdirSync(safeScoped, { recursive: true });
  writeFileSync(join(safeScoped, 'package.json'), JSON.stringify({ name: '@deepseek-ai/safe-scoped', version: '2.0.0' }));

  // Internal symlink staying strictly within node_modules (e.g. pnpm .pnpm layout)
  const pnpmTarget = join(nmDir, '.pnpm', 'internal-link@1.0.0', 'node_modules', 'internal-link');
  mkdirSync(pnpmTarget, { recursive: true });
  writeFileSync(join(pnpmTarget, 'package.json'), JSON.stringify({ name: 'internal-link', version: '1.0.0' }));
  symlinkSync(pnpmTarget, join(nmDir, 'internal-link'), 'dir');

  // Attack 1: direct bundle symlink pointing outside node_modules
  symlinkSync(outsideDir, join(nmDir, 'escaped-pkg'), 'dir');

  // Attack 2: symlink pointing to prefix-collision sibling dir (node_modules_evil/evil-pkg)
  symlinkSync(join(siblingPrefixDir, 'evil-pkg'), join(nmDir, 'prefix-escaped'), 'dir');

  // Attack 3: scoped package symlink pointing outside node_modules
  mkdirSync(join(nmDir, '@evil'), { recursive: true });
  symlinkSync(outsideDir, join(nmDir, '@evil', 'escaped-scoped'), 'dir');

  // Attack 4: entire @scope directory symlinked outside node_modules
  const outsideScope = join(tmpBase, 'outside-scope');
  mkdirSync(join(outsideScope, 'pkg'), { recursive: true });
  writeFileSync(join(outsideScope, 'pkg', 'package.json'), JSON.stringify({ name: '@outside-scope/pkg', version: '1.0.0' }));
  symlinkSync(outsideScope, join(nmDir, '@outside-scope'), 'dir');

  // Attack 5: real bundle directory inside node_modules, but package.json symlinked outside
  const pkgJsonLinkDir = join(nmDir, 'pkgjson-link');
  mkdirSync(pkgJsonLinkDir, { recursive: true });
  symlinkSync(join(outsideDir, 'package.json'), join(pkgJsonLinkDir, 'package.json'), 'file');

  // Legitimate bundles resolve properly
  assert.equal(resolveBundleDirectory('safe-plugin', [nmDir]), safeUnscoped);
  assert.equal((await resolveBundlePackageAsync('safe-plugin', [nmDir]))?.pkg?.version, '1.0.0');

  assert.equal(resolveBundleDirectory('@deepseek-ai/safe-scoped', [nmDir]), safeScoped);
  assert.equal((await resolveBundlePackageAsync('@deepseek-ai/safe-scoped', [nmDir]))?.pkg?.version, '2.0.0');

  assert.equal(resolveBundleDirectory('internal-link', [nmDir]), join(nmDir, 'internal-link'));
  assert.equal((await resolveBundlePackageAsync('internal-link', [nmDir]))?.pkg?.version, '1.0.0');

  // All symlink escape vectors MUST return null
  for (const escapedName of [
    'escaped-pkg',
    'prefix-escaped',
    '@evil/escaped-scoped',
    '@outside-scope/pkg',
    'pkgjson-link',
  ]) {
    assert.equal(resolveBundleDirectory(escapedName, [nmDir]), null, `sync resolve must block ${escapedName}`);
    assert.equal(await resolveBundlePackageAsync(escapedName, [nmDir]), null, `async resolve must block ${escapedName}`);
  }

  // Malformed bundle names MUST return null even if target paths exist
  for (const badName of [
    '/etc/passwd',
    '.',
    '..',
    '../outside-secret',
    'safe-plugin/sub',
    '@deepseek-ai/safe-scoped/extra',
    'safe-plugin\0',
  ]) {
    assert.equal(resolveBundleDirectory(badName, [nmDir]), null, `sync resolve must reject invalid name ${badName}`);
    assert.equal(await resolveBundlePackageAsync(badName, [nmDir]), null, `async resolve must reject invalid name ${badName}`);
  }

  // End-to-end HTTP routes cannot read outside files via symlinked bundle
  const gateway = { has: () => false, async call() { return null; } };
  const ctx = {
    get: (k) => (k === 'profileContext' ? { dir: tmpBase } : null),
    logger: { warn: () => {}, debug: () => {} },
  };
  const srv = await startSystemServer({ gateway, ctx });
  t.after(() => srv.close());

  const escapedDetail = await fetch(`${srv.baseUrl}/plugins/bundle-detail?name=escaped-pkg`);
  assert.equal(escapedDetail.status, 200);
  const escapedDetailJson = await escapedDetail.json();
  assert.equal(escapedDetailJson?.detail?.status, 'none');

  const escapedFile = await fetch(`${srv.baseUrl}/plugins/detail-file?bundle=escaped-pkg&path=README.md`);
  assert.equal(escapedFile.status, 404);

  const safeDetail = await fetch(`${srv.baseUrl}/plugins/bundle-detail?name=safe-plugin`);
  assert.equal(safeDetail.status, 200);
  const safeDetailJson = await safeDetail.json();
  assert.equal(safeDetailJson?.detail?.status, 'found');
  assert.equal(safeDetailJson?.detail?.markdown, '# Safe Plugin');
});
