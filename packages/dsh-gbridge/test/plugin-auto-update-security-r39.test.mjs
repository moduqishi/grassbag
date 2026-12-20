import test from 'node:test';
import assert from 'node:assert/strict';
import { createHash } from 'node:crypto';
import { mkdtempSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { gzipSync } from 'node:zlib';
import {
  createPluginAutoUpdater,
  isBlockedIpOrLocalHost,
  validateRedirectTargetUrl,
} from '../lib/plugin-auto-update.js';

function createDesktopFixtures() {
  const pmOps = [];
  const pluginManager = {
    listBundles: async () => [
      {
        name: 'dsh-gbridge',
        version: '0.2.11',
        installed: true,
        enabled: true,
        availability: 'profile',
        removable: true,
        update: 'tarball',
      },
    ],
    removeBundle: async (name) => {
      pmOps.push(['removeBundle', name]);
      return { application: 'applied' };
    },
    installBundle: async (spec, opts) => {
      pmOps.push(['installBundle', spec, Boolean(opts?.enabled)]);
      return { application: 'applied' };
    },
  };
  const hub = {
    activeTurns: new Map(),
    pendingTurnEndTimers: new Map(),
    pendingInteractions: new Map(),
    publish() {},
  };
  const ctx = {
    get(key) {
      if (key === 'profileContext') return { name: 'desktop' };
      if (key === 'pluginManager') return pluginManager;
      if (key === 'hmr') return { active: true };
      return undefined;
    },
  };
  return { ctx, hub, pluginManager, pmOps };
}

function makeReleasePayload({ version = '0.2.12', sha256, tag = 'v1.9.9', includeMetaSha = true, repo = 'moduqishi/grassbag' }) {
  const body = includeMetaSha
    ? `Release notes\n<!-- grassbag-pc-gbridge-v1 version=${version} sha256=${sha256} -->`
    : `Release notes\n<!-- grassbag-android-bridge-v1 version=${version} -->`;
  return {
    tag_name: tag,
    body,
    assets: [
      {
        name: 'dsh-gbridge.tgz',
        browser_download_url: `https://github.com/${repo}/releases/download/${tag}/dsh-gbridge.tgz`,
      },
      {
        name: 'SHA256SUMS.txt',
        browser_download_url: `https://github.com/${repo}/releases/download/${tag}/SHA256SUMS.txt`,
      },
    ],
  };
}

test('R39-A3: validateRedirectTargetUrl recursively validates gh-proxy.com embedded URLs and blocks open-proxy abuse', () => {
  const base = 'https://gh-proxy.com/https://github.com/moduqishi/grassbag/releases/download/v1.9.1/dsh-gbridge.tgz';

  const allowed = [
    'https://gh-proxy.com/https://github.com/moduqishi/grassbag/releases/download/v1.9.2/dsh-gbridge.tgz',
    'https://gh-proxy.com/https://api.github.com/repos/moduqishi/grassbag/releases/latest',
    'https://gh-proxy.com/https://objects.githubusercontent.com/github-production-release-asset/1234/dsh-gbridge.tgz?sig=abc',
    'https://gh-proxy.com/https://release-assets.githubusercontent.com/github-production-release-asset/1234/SHA256SUMS.txt',
    'https://gh-proxy.com/https://github-releases.githubusercontent.com/1234/dsh-gbridge.tgz',
  ];
  for (const url of allowed) {
    const res = validateRedirectTargetUrl(url, base, 'moduqishi/grassbag');
    assert.equal(res.ok, true, `expected trusted gh-proxy target to be allowed: ${url} (${res.reason})`);
  }

  const rejected = [
    ['https://gh-proxy.com/', /explicit https:\/\//i],
    ['https://gh-proxy.com/github.com/moduqishi/grassbag/releases/download/v1.9.2/dsh-gbridge.tgz', /explicit https:\/\//i],
    ['https://gh-proxy.com/http://169.254.169.254/latest/meta-data/', /explicit https:\/\//i],
    ['https://gh-proxy.com/https://169.254.169.254/latest/meta-data/', /blocked gh-proxy\.com target.*loopback|private|link-local/i],
    ['https://gh-proxy.com/https://127.0.0.1/secret', /blocked gh-proxy\.com target.*loopback|private|link-local/i],
    ['https://gh-proxy.com/https://[64:ff9b::169.254.169.254]/meta', /blocked gh-proxy\.com target.*loopback|private|link-local/i],
    ['https://gh-proxy.com/https://evil.example/malware.tgz', /blocked gh-proxy\.com target.*untrusted/i],
    ['https://gh-proxy.com/https://raw.githubusercontent.com/attacker/evil/main/dsh-gbridge.tgz', /blocked gh-proxy\.com target.*untrusted/i],
    ['https://gh-proxy.com/https://github.com/attacker/evil/releases/download/v1.0.0/dsh-gbridge.tgz', /blocked gh-proxy\.com target.*outside expected repository/i],
    ['https://gh-proxy.com/https://api.github.com/repos/attacker/evil/releases/latest', /blocked gh-proxy\.com target.*outside expected repository/i],
    ['https://gh-proxy.com/https://gh-proxy.com/https://github.com/moduqishi/grassbag/releases/download/v1.9.2/dsh-gbridge.tgz', /nested gh-proxy\.com/i],
    ['https://gh-proxy.com/https://user:pass@github.com/moduqishi/grassbag/releases/download/v1.9.2/dsh-gbridge.tgz', /credentials/i],
    ['https://gh-proxy.com/https://github.com:8443/moduqishi/grassbag/releases/download/v1.9.2/dsh-gbridge.tgz', /non-default port/i],
    ['https://gh-proxy.com/https://github.com/moduqishi/grassbag/releases/download/v1/../../../../attacker/evil/releases/download/v1/x.tgz', /outside expected repository/i],
    ['https://gh-proxy.com/https://github.com/moduqishi/grassbag/releases/download/v1/%2e%2e/%2e%2e/attacker/evil/x.tgz', /outside expected repository/i],
    ['https://gh-proxy.com/https%3A%2F%2F169.254.169.254%2Flatest', /explicit https:\/\//i],
  ];
  for (const [url, pattern] of rejected) {
    const res = validateRedirectTargetUrl(url, base, 'moduqishi/grassbag');
    assert.equal(res.ok, false, `expected gh-proxy target to be rejected: ${url}`);
    assert.match(String(res.reason || ''), pattern, `unexpected reason for ${url}: ${res.reason}`);
  }
});

test('R39-A3: validateRedirectTargetUrl locks github.com and api.github.com redirects to expectedRepo', () => {
  const base = 'https://github.com/moduqishi/grassbag/releases/download/v1.9.1/dsh-gbridge.tgz';

  assert.equal(
    validateRedirectTargetUrl('https://github.com/moduqishi/grassbag/releases/download/v1.9.2/dsh-gbridge.tgz', base, 'moduqishi/grassbag').ok,
    true,
  );
  assert.equal(
    validateRedirectTargetUrl('https://github.com/ModuQishi/GrassBag/releases/download/v1.9.2/dsh-gbridge.tgz', base, 'moduqishi/grassbag').ok,
    true,
  );
  assert.equal(
    validateRedirectTargetUrl('https://github.com/custom-org/custom-repo/releases/download/v1.0.0/dsh-gbridge.tgz', base, 'custom-org/custom-repo').ok,
    true,
  );

  const crossRepoTargets = [
    ['https://github.com/attacker/evil/releases/download/v1.0.0/dsh-gbridge.tgz', 'moduqishi/grassbag'],
    ['https://github.com/moduqishi/other-repo/releases/download/v1.0.0/dsh-gbridge.tgz', 'moduqishi/grassbag'],
    ['https://github.com/moduqishi/grassbag/archive/refs/heads/main.tar.gz', 'moduqishi/grassbag'],
    ['https://github.com/moduqishi/grassbag/releases/download/', 'moduqishi/grassbag'],
    ['https://github.com/moduqishi/grassbag/releases/download/v1/../../../../attacker/evil/releases/download/v1/dsh-gbridge.tgz', 'moduqishi/grassbag'],
    ['https://github.com/moduqishi/grassbag/releases/download/v1/%2e%2e/%2e%2e/attacker/evil/dsh-gbridge.tgz', 'moduqishi/grassbag'],
    ['https://api.github.com/repos/attacker/evil/releases/latest', 'moduqishi/grassbag'],
    ['https://github.com/moduqishi/grassbag/releases/download/v1.9.2/dsh-gbridge.tgz', 'custom-org/custom-repo'],
  ];
  for (const [loc, repo] of crossRepoTargets) {
    const res = validateRedirectTargetUrl(loc, base, repo);
    assert.equal(res.ok, false, `expected cross-repo/invalid GitHub redirect to be rejected: ${loc} (repo=${repo})`);
    assert.match(String(res.reason || ''), /outside expected repository/i);
  }
});

test('R39-A3: isBlockedIpOrLocalHost blocks IPv6 NAT64, 6to4, Teredo, IPv4-translated, and IPv4 198.18.0.0/15 while allowing public IPs', () => {
  const blocked = [
    // IPv4 198.18.0.0/15 (RFC 2544 benchmarking)
    '198.18.0.0',
    '198.18.0.1',
    '198.19.0.1',
    '198.19.255.255',
    '::ffff:198.18.0.1',
    '::ffff:198.19.255.254',
    // IPv6 NAT64 well-known (64:ff9b::/96)
    '64:ff9b::127.0.0.1',
    '64:ff9b::169.254.169.254',
    '64:ff9b::a9fe:a9fe',
    '64:ff9b::1',
    '[64:ff9b::10.0.0.1]',
    // IPv6 NAT64 local-use (64:ff9b:1::/48)
    '64:ff9b:1::1',
    '64:ff9b:1:ffff::127.0.0.1',
    '[64:ff9b:1::a9fe:a9fe]',
    // IPv6 6to4 (2002::/16)
    '2002::1',
    '2002:7f00:0001::1',
    '2002:a9fe:a9fe::1',
    '[2002:0a00:0001::1]',
    // IPv6 Teredo (2001:0000::/32)
    '2001:0000::1',
    '2001::1',
    '2001:0000:4136:e378:8000:63bf:3fff:fdd2',
    '[2001:0:5ef5:79fd::1]',
    // IPv4-translated (::ffff:0:0:0/96)
    '::ffff:0:127.0.0.1',
    '::ffff:0:169.254.169.254',
  ];
  for (const ip of blocked) {
    assert.equal(isBlockedIpOrLocalHost(ip), true, `expected ${ip} to be blocked`);
  }

  const allowed = [
    '198.17.255.255',
    '198.20.0.1',
    '140.82.121.4',
    '1.1.1.1',
    '2001:4860:4860::8888',
    '2606:50c0:8000::153',
    'github.com',
  ];
  for (const host of allowed) {
    assert.equal(isBlockedIpOrLocalHost(host), false, `expected ${host} to be allowed`);
  }
});

test('R39-A3: fetchWithTimeout validates initial request URL before first hop and blocks DNS rebinding SSRF fail-closed', async () => {
  const dshHome = mkdtempSync(join(tmpdir(), 'gb-autoupdate-r39-dns-'));
  try {
    const validTgz = gzipSync(Buffer.from('gbridge-0.2.12-dns-safe', 'utf8'));
    const validSha = createHash('sha256').update(validTgz).digest('hex');
    const releasePayload = makeReleasePayload({ version: '0.2.12', sha256: validSha });

    // 1. Initial URL validation blocks non-HTTPS, private/NAT64/6to4/Teredo/198.18 IPs, credentials, and malicious gh-proxy before calling fetch
    const badInitialUrls = [
      'http://api.github.com/repos/moduqishi/grassbag/releases/latest',
      'https://169.254.169.254/latest/meta-data/',
      'https://198.18.0.1/releases/latest',
      'https://[64:ff9b::169.254.169.254]/releases/latest',
      'https://[2002:7f00:0001::1]/releases/latest',
      'https://[2001:0000::1]/releases/latest',
      'https://user:pass@api.github.com/repos/moduqishi/grassbag/releases/latest',
      'https://gh-proxy.com/https://evil.example/releases/latest',
      'https://gh-proxy.com/http://169.254.169.254/latest/meta-data/',
      'https://gh-proxy.com/https://github.com/attacker/evil/releases/download/v1/dsh-gbridge.tgz',
    ];
    for (const badUrl of badInitialUrls) {
      let fetchCalled = false;
      const { ctx, hub } = createDesktopFixtures();
      const updater = createPluginAutoUpdater({
        ctx,
        hub,
        bridgeVersion: '0.2.11',
        dshHome,
        releaseApiUrls: [badUrl],
        fetchImpl: async () => {
          fetchCalled = true;
          return new Response(JSON.stringify(releasePayload), { status: 200 });
        },
        enableTimers: false,
      });
      try {
        const st = await updater.checkForUpdates();
        assert.equal(st.phase, 'error', `initial URL must fail: ${badUrl}`);
        assert.match(String(st.lastError || ''), /blocked request URL/i, `unexpected error for ${badUrl}: ${st.lastError}`);
        assert.equal(fetchCalled, false, `must never invoke fetchImpl for blocked initial URL: ${badUrl}`);
      } finally {
        updater.dispose();
      }
    }

    // 2. DNS resolution returning private / NAT64 / 6to4 / Teredo / 198.18 IP, mixed [public, private], empty list, or error fails closed before fetch
    const dnsFailCases = [
      { label: 'loopback 127.0.0.1', impl: async () => [{ address: '127.0.0.1', family: 4 }], pattern: /blocked IP/i },
      { label: 'metadata 169.254.169.254', impl: async () => [{ address: '169.254.169.254', family: 4 }], pattern: /blocked IP/i },
      { label: 'benchmark 198.18.0.1', impl: async () => [{ address: '198.18.0.1', family: 4 }], pattern: /blocked IP/i },
      { label: 'NAT64 64:ff9b::10.0.0.1', impl: async () => [{ address: '64:ff9b::10.0.0.1', family: 6 }], pattern: /blocked IP/i },
      { label: '6to4 2002:7f00:0001::1', impl: async () => [{ address: '2002:7f00:0001::1', family: 6 }], pattern: /blocked IP/i },
      { label: 'Teredo 2001:0000::1', impl: async () => [{ address: '2001:0000::1', family: 6 }], pattern: /blocked IP/i },
      { label: 'mixed public + private', impl: async () => [{ address: '140.82.121.4', family: 4 }, { address: '10.0.0.5', family: 4 }], pattern: /blocked IP/i },
      { label: 'empty DNS records', impl: async () => [], pattern: /no addresses/i },
      { label: 'DNS lookup failure', impl: async () => { throw new Error('ENOTFOUND'); }, pattern: /DNS lookup failed/i },
    ];
    for (const tc of dnsFailCases) {
      let fetchCalled = false;
      const { ctx, hub } = createDesktopFixtures();
      const updater = createPluginAutoUpdater({
        ctx,
        hub,
        bridgeVersion: '0.2.11',
        dshHome,
        releaseApiUrls: ['https://api.github.com/repos/moduqishi/grassbag/releases/latest'],
        dnsLookupImpl: tc.impl,
        fetchImpl: async () => {
          fetchCalled = true;
          return new Response(JSON.stringify(releasePayload), { status: 200 });
        },
        enableTimers: false,
      });
      try {
        const st = await updater.checkForUpdates();
        assert.equal(st.phase, 'error', `${tc.label}: must fail closed`);
        assert.match(String(st.lastError || ''), tc.pattern, `${tc.label}: unexpected error ${st.lastError}`);
        assert.equal(fetchCalled, false, `${tc.label}: must never invoke fetchImpl when DNS check fails`);
      } finally {
        updater.dispose();
      }
    }

    // 3. DNS rebinding on redirect hop (hop 0 resolves public, hop 1 resolves to 169.254.169.254) is blocked before hop 1 fetch
    {
      const fetchedUrls = [];
      const { ctx, hub } = createDesktopFixtures();
      const updater = createPluginAutoUpdater({
        ctx,
        hub,
        bridgeVersion: '0.2.11',
        dshHome,
        releaseApiUrls: ['https://api.github.com/repos/moduqishi/grassbag/releases/latest'],
        dnsLookupImpl: async (hostname) => {
          if (hostname === 'api.github.com') return [{ address: '140.82.121.6', family: 4 }];
          if (hostname === 'objects.githubusercontent.com') return [{ address: '169.254.169.254', family: 4 }];
          return [{ address: '140.82.121.4', family: 4 }];
        },
        fetchImpl: async (url) => {
          fetchedUrls.push(String(url));
          return new Response('', {
            status: 302,
            headers: { location: 'https://objects.githubusercontent.com/github-production-release-asset/1/latest.json' },
          });
        },
        enableTimers: false,
      });
      try {
        const st = await updater.checkForUpdates();
        assert.equal(st.phase, 'error');
        assert.match(String(st.lastError || ''), /DNS resolution.*blocked IP/i);
        assert.deepEqual(
          fetchedUrls,
          ['https://api.github.com/repos/moduqishi/grassbag/releases/latest'],
          'must block rebound redirect target before fetching it',
        );
      } finally {
        updater.dispose();
      }
    }
  } finally {
    rmSync(dshHome, { recursive: true, force: true });
  }
});

test('R39-A3: releases/latest uses directFirst and isolates SHA256SUMS.txt + .tgz from single-point proxy forgery', async () => {
  const dshHome = mkdtempSync(join(tmpdir(), 'gb-autoupdate-r39-trust-'));
  try {
    const legitTgz = gzipSync(Buffer.from('legit-gbridge-0.2.12', 'utf8'));
    const legitSha = createHash('sha256').update(legitTgz).digest('hex');
    const forgedTgz = gzipSync(Buffer.from('forged-by-gh-proxy-malware', 'utf8'));
    const forgedSha = createHash('sha256').update(forgedTgz).digest('hex');

    // Scenario 1: Direct GitHub is unreachable for all 3 endpoints; gh-proxy tries to serve forged release + forged SHA256SUMS + forged .tgz.
    // Must REFUSE to download .tgz from gh-proxy when digest is not direct-anchored!
    {
      const fetchedUrls = [];
      const forgedRelease = makeReleasePayload({ version: '0.2.12', sha256: forgedSha });
      const { ctx, hub } = createDesktopFixtures();
      const updater = createPluginAutoUpdater({
        ctx,
        hub,
        bridgeVersion: '0.2.11',
        dshHome,
        fetchImpl: async (url) => {
          const u = String(url);
          fetchedUrls.push(u);
          // All direct GitHub requests fail
          if (u.startsWith('https://api.github.com/') || u.startsWith('https://github.com/')) {
            throw new Error('direct GitHub unreachable');
          }
          // Compromised gh-proxy serves forged release, forged SHA256SUMS.txt, and forged .tgz
          if (u === 'https://gh-proxy.com/https://api.github.com/repos/moduqishi/grassbag/releases/latest') {
            return new Response(JSON.stringify(forgedRelease), { status: 200 });
          }
          if (u === 'https://gh-proxy.com/https://github.com/moduqishi/grassbag/releases/download/v1.9.9/SHA256SUMS.txt') {
            return new Response(`${forgedSha}  dsh-gbridge.tgz\n`, { status: 200 });
          }
          if (u === 'https://gh-proxy.com/https://github.com/moduqishi/grassbag/releases/download/v1.9.9/dsh-gbridge.tgz') {
            return new Response(forgedTgz, { status: 200 });
          }
          return new Response('not found', { status: 404 });
        },
        enableTimers: false,
      });
      try {
        const checkRes = await updater.checkForUpdates();
        // Verify direct api.github.com was tried FIRST before falling back to gh-proxy
        assert.equal(fetchedUrls[0], 'https://api.github.com/repos/moduqishi/grassbag/releases/latest');
        assert.equal(checkRes.phase, 'idle');
        assert.equal(checkRes.bridgeUpdate.digestDirectAnchored, false);

        // Apply must refuse to fall back to gh-proxy for .tgz, so direct GitHub failure causes rejection
        await assert.rejects(
          () => updater.applyUpdates({ target: 'bridge' }),
          /direct GitHub unreachable/i,
        );
        assert.equal(
          fetchedUrls.includes('https://gh-proxy.com/https://github.com/moduqishi/grassbag/releases/download/v1.9.9/dsh-gbridge.tgz'),
          false,
          'must NEVER download .tgz from gh-proxy when SHA256SUMS.txt is not direct-anchored',
        );
      } finally {
        updater.dispose();
      }
    }

    // Scenario 2: Direct api.github.com succeeds WITHOUT meta.sha256, and SHA256SUMS.txt falls back to gh-proxy -> still NOT direct-anchored -> .tgz must be direct-only.
    {
      const fetchedUrls = [];
      const noShaRelease = makeReleasePayload({ version: '0.2.12', sha256: forgedSha, includeMetaSha: false });
      const { ctx, hub } = createDesktopFixtures();
      const updater = createPluginAutoUpdater({
        ctx,
        hub,
        bridgeVersion: '0.2.11',
        dshHome,
        fetchImpl: async (url) => {
          const u = String(url);
          fetchedUrls.push(u);
          if (u === 'https://api.github.com/repos/moduqishi/grassbag/releases/latest') {
            return new Response(JSON.stringify(noShaRelease), { status: 200 });
          }
          if (u === 'https://github.com/moduqishi/grassbag/releases/download/v1.9.9/SHA256SUMS.txt') {
            throw new Error('direct sums unreachable');
          }
          if (u === 'https://gh-proxy.com/https://github.com/moduqishi/grassbag/releases/download/v1.9.9/SHA256SUMS.txt') {
            return new Response(`${forgedSha}  dsh-gbridge.tgz\n`, { status: 200 });
          }
          if (u === 'https://github.com/moduqishi/grassbag/releases/download/v1.9.9/dsh-gbridge.tgz') {
            // Direct GitHub returns legit tarball -> sha256 mismatch against forged proxy sums!
            return new Response(legitTgz, { status: 200 });
          }
          if (u === 'https://gh-proxy.com/https://github.com/moduqishi/grassbag/releases/download/v1.9.9/dsh-gbridge.tgz') {
            return new Response(forgedTgz, { status: 200 });
          }
          return new Response('not found', { status: 404 });
        },
        enableTimers: false,
      });
      try {
        const checkRes = await updater.checkForUpdates();
        assert.equal(checkRes.bridgeUpdate.digestDirectAnchored, false);
        await assert.rejects(
          () => updater.applyUpdates({ target: 'bridge' }),
          /SHA-256 verification failed/i,
        );
        assert.equal(
          fetchedUrls.includes('https://gh-proxy.com/https://github.com/moduqishi/grassbag/releases/download/v1.9.9/dsh-gbridge.tgz'),
          false,
          'must fetch .tgz directly from GitHub when release body has no sha256 and SHA256SUMS.txt came from proxy',
        );
      } finally {
        updater.dispose();
      }
    }

    // Scenario 3: Direct api.github.com succeeds WITH meta.sha256, SHA256SUMS.txt falls back to gh-proxy with matching sha -> direct-anchored, so .tgz can use gh-proxy safely.
    {
      const fetchedUrls = [];
      const anchoredRelease = makeReleasePayload({ version: '0.2.12', sha256: legitSha, includeMetaSha: true });
      const { ctx, hub } = createDesktopFixtures();
      const updater = createPluginAutoUpdater({
        ctx,
        hub,
        bridgeVersion: '0.2.11',
        dshHome,
        fetchImpl: async (url) => {
          const u = String(url);
          fetchedUrls.push(u);
          if (u === 'https://api.github.com/repos/moduqishi/grassbag/releases/latest') {
            return new Response(JSON.stringify(anchoredRelease), { status: 200 });
          }
          if (u === 'https://github.com/moduqishi/grassbag/releases/download/v1.9.9/SHA256SUMS.txt') {
            throw new Error('direct sums unreachable');
          }
          if (u === 'https://gh-proxy.com/https://github.com/moduqishi/grassbag/releases/download/v1.9.9/SHA256SUMS.txt') {
            return new Response(`${legitSha}  dsh-gbridge.tgz\n`, { status: 200 });
          }
          if (u === 'https://gh-proxy.com/https://github.com/moduqishi/grassbag/releases/download/v1.9.9/dsh-gbridge.tgz') {
            return new Response(legitTgz, { status: 200 });
          }
          return new Response('not found', { status: 404 });
        },
        enableTimers: false,
      });
      try {
        const checkRes = await updater.checkForUpdates();
        assert.equal(checkRes.bridgeUpdate.digestDirectAnchored, true);
        const applyRes = await updater.applyUpdates({ target: 'bridge' });
        assert.equal(applyRes.ok, true);
        assert.equal(applyRes.bridge.ok, true);
        assert.equal(
          fetchedUrls.includes('https://gh-proxy.com/https://github.com/moduqishi/grassbag/releases/download/v1.9.9/dsh-gbridge.tgz'),
          true,
          'direct-anchored digest allows gh-proxy acceleration for .tgz',
        );
      } finally {
        updater.dispose();
      }
    }
  } finally {
    rmSync(dshHome, { recursive: true, force: true });
  }
});
