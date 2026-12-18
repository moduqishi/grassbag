import test from 'node:test';
import assert from 'node:assert/strict';
import { createHash } from 'node:crypto';
import { mkdtempSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { Readable } from 'node:stream';
import { gzipSync } from 'node:zlib';
import { createGbridgeCore } from '../lib/index.js';
import { createPluginAutoUpdater } from '../lib/plugin-auto-update.js';

function makeMockRes() {
  return {
    statusCode: 200,
    headers: {},
    bodyText: '',
    writableEnded: false,
    destroyed: false,
    setHeader(k, v) {
      this.headers[k.toLowerCase()] = v;
    },
    writeHead(status, hdrs = {}) {
      this.statusCode = status;
      for (const [k, v] of Object.entries(hdrs)) {
        this.headers[k.toLowerCase()] = v;
      }
    },
    end(chunk = '') {
      this.bodyText += typeof chunk === 'string' ? chunk : Buffer.from(chunk).toString('utf8');
      this.writableEnded = true;
    },
    json() {
      return JSON.parse(this.bodyText || '{}');
    },
  };
}

async function invokeCoreHttp(core, method, path, { body, token = 'test-tok' } = {}) {
  const payload = body !== undefined ? Buffer.from(JSON.stringify(body), 'utf8') : Buffer.alloc(0);
  const req = Object.assign(Readable.from(payload.length > 0 ? [payload] : []), {
    method,
    url: `/gbridge/v1${path}`,
    headers: {
      host: '127.0.0.1:3081',
      authorization: `Bearer ${token}`,
      ...(body !== undefined ? { 'content-type': 'application/json', 'content-length': String(payload.length) } : {}),
    },
    socket: { remoteAddress: '127.0.0.1' },
  });
  const res = makeMockRes();
  await core.handleHttp(req, res, { mode: 'lan', bearerToken: token, lanPort: 3081 });
  return res;
}

test('remote PC mutations: settings/mutate fallback, defaultOptions excluding auto, permissionPresets/set fallback, and unmatched /plan hint', async () => {
  const dshHome = mkdtempSync(join(tmpdir(), 'gb-remote-mut-'));
  try {
    let selectedDefaultPreset = 'standard';
    let defaultPermission = 'workspace-write';
    const mutateCalls = [];
    const permSetCalls = [];

    const endpoints = {
      'session/list': async () => ({ items: [] }),
      'session/prompt': async () => ({ ok: true }),
      'settings/describe': async () => ({
        namespaces: [
          { ns: 'agent-preset-registry', revision: 3, writable: true, value: { selectedDefault: selectedDefaultPreset } },
          { ns: 'permission', revision: 2, writable: true, value: { defaultPreset: defaultPermission } },
        ],
      }),
      // Intentionally omit `settings/update` (DSH 0.3.0 only exposes `settings/mutate` & `settings/replace`)
      'settings/mutate': async (args) => {
        mutateCalls.push(args);
        for (const op of args.ops || []) {
          if (args.ns === 'agent-preset-registry' && op.op === 'set' && op.path?.[0] === 'selectedDefault') {
            selectedDefaultPreset = op.value;
          }
          if (args.ns === 'permission' && op.op === 'set' && op.path?.[0] === 'defaultPreset') {
            defaultPermission = op.value;
          }
        }
        return {
          revision: 4,
          value: args.ns === 'agent-preset-registry'
            ? { selectedDefault: selectedDefaultPreset }
            : { defaultPreset: defaultPermission },
        };
      },
      'agentPresets/list': async () => ({
        presets: [
          { id: 'standard', name: 'Standard', enabled: true },
          { id: 'minimal', name: 'Minimal', enabled: true },
        ],
      }),
      'permissionPresets/catalog': async () => ({
        defaultPreset: defaultPermission,
        options: [
          { value: 'read-only', name: '只读' },
          { value: 'workspace-write', name: '工作区读写' },
          { value: 'auto', name: '自动' },
          { value: 'danger-full-access', name: '完全权限' },
        ],
        defaultOptions: [
          { value: 'read-only', name: '只读' },
          { value: 'workspace-write', name: '工作区读写' },
          { value: 'danger-full-access', name: '完全权限' },
        ],
      }),
      'commands/execute': async ({ line }) => {
        if (line.startsWith('/plan')) return undefined; // unmatched in minimal preset
        if (line.startsWith('/permission')) return { matched: false };
        return { kind: 'success', text: 'ok' };
      },
      'permissionPresets/set': async (args) => {
        permSetCalls.push(args);
        return { currentValue: args.request.preset };
      },
    };

    const ownerPeer = { principal: { kind: 'owner' } };
    const ctx = {
      get(key) {
        if (key === 'typertGateway') {
          return {
            claimsEndpoint: (ep) => Object.prototype.hasOwnProperty.call(endpoints, ep),
            collectSrcClaims: () => Object.keys(endpoints),
            invoke: async ({ namespace, method, args }) => endpoints[`${namespace}/${method}`](args),
          };
        }
        if (key === 'connection') {
          return { browserPeer: ownerPeer };
        }
        return undefined;
      },
    };

    const core = createGbridgeCore(ctx, { dshHome, token: 'test-tok' });
    try {
      // 1. Settings manifest excludes 'auto' from permission.defaultPreset while keeping it in permissionPresets
      const manifestRes = await invokeCoreHttp(core, 'GET', '/settings/manifest');
      assert.equal(manifestRes.statusCode, 200);
      const dyn = manifestRes.json().dynamicOptions;
      assert.equal(dyn['permission.defaultPreset'].some((o) => o.value === 'auto'), false);
      assert.equal(dyn.permissionPresets.some((o) => o.value === 'auto'), true);

      // 2. PATCH /settings falls back from settings/update to settings/mutate path ops
      const patchRes = await invokeCoreHttp(core, 'PATCH', '/settings', {
        body: { ns: 'permission', patch: { defaultPreset: 'read-only' } },
      });
      assert.equal(patchRes.statusCode, 200);
      assert.equal(defaultPermission, 'read-only');
      assert.equal(mutateCalls.length, 1);

      // 3. POST /presets/select updates selectedDefault via settings/mutate and GET /presets reads it via settings/describe
      const selRes = await invokeCoreHttp(core, 'POST', '/presets/select', {
        body: { agentPreset: 'minimal' },
      });
      assert.equal(selRes.statusCode, 200);
      assert.equal(selectedDefaultPreset, 'minimal');

      const listPresetsRes = await invokeCoreHttp(core, 'GET', '/presets');
      assert.equal(listPresetsRes.statusCode, 200);
      assert.equal(listPresetsRes.json().selectedDefault, 'minimal');

      // 4. PUT /sessions/:id/permission falls back cleanly when commands/execute returns matched: false
      const permRes = await invokeCoreHttp(core, 'PUT', '/sessions/sess-remote-1/permission', {
        body: { preset: 'auto' },
      });
      assert.equal(permRes.statusCode, 200);
      assert.equal(permRes.json().ok, true);
      assert.equal(permRes.json().preset, 'auto');
      assert.equal(permSetCalls.length, 1);
      assert.deepEqual(permSetCalls[0], { request: { sessionId: 'sess-remote-1', preset: 'auto' } });

      // 5. POST /sessions/:id/commands detects unmatched `/plan` and returns actionable Chinese hint instead of ok: true
      const planRes = await invokeCoreHttp(core, 'POST', '/sessions/sess-remote-1/commands', {
        body: { command: '/plan' },
      });
      assert.equal(planRes.statusCode, 200);
      const planBody = planRes.json();
      assert.equal(planBody.ok, false);
      assert.equal(planBody.unmatched, true);
      assert.match(planBody.message, /计划模式/);
    } finally {
      core.dispose();
    }
  } finally {
    rmSync(dshHome, { recursive: true, force: true });
  }
});

test('plugin-auto-update: verifies SHA256SUMS.txt, blocks tampered tarballs, defers while busy, HMR swaps with rollback, and updates registry plugins', async () => {
  const dshHome = mkdtempSync(join(tmpdir(), 'gb-autoupdate-'));
  try {
    const fakeTgzBytes = gzipSync(Buffer.from('verified-gbridge-0.2.12-tarball-payload', 'utf8'));
    const validSha = createHash('sha256').update(fakeTgzBytes).digest('hex');
    const prevTgzPath = join(dshHome, 'prev-gbridge.tgz');
    writeFileSync(prevTgzPath, gzipSync(Buffer.from('previous-0.2.11', 'utf8')));

    let releaseShaInSums = validSha;
    let serveCorruptedBytes = false;
    let remoteBridgeVer = '0.2.12';
    let failNextInstall = false;
    const pmOps = [];

    const mockFetch = async (url) => {
      const u = String(url);
      if (u.endsWith('/releases/latest')) {
        return new Response(JSON.stringify({
          tag_name: 'v1.9.0',
          body: `Release notes\n<!-- grassbag-pc-gbridge-v1 version=${remoteBridgeVer} sha256=${releaseShaInSums} -->`,
          assets: [
            {
              name: 'dsh-gbridge.tgz',
              browser_download_url: 'https://github.com/moduqishi/grassbag/releases/download/v1.9.0/dsh-gbridge.tgz',
            },
            {
              name: 'SHA256SUMS.txt',
              browser_download_url: 'https://github.com/moduqishi/grassbag/releases/download/v1.9.0/SHA256SUMS.txt',
            },
          ],
        }), { status: 200, headers: { 'content-type': 'application/json' } });
      }
      if (u.endsWith('/SHA256SUMS.txt')) {
        return new Response(`${releaseShaInSums}  dsh-gbridge.tgz\n`, { status: 200 });
      }
      if (u.endsWith('/dsh-gbridge.tgz')) {
        const bytes = serveCorruptedBytes
          ? gzipSync(Buffer.from('TAMPERED-PAYLOAD', 'utf8'))
          : fakeTgzBytes;
        return new Response(bytes, { status: 200 });
      }
      return new Response('not found', { status: 404 });
    };

    let communityPluginVer = '1.0.0';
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
          source: prevTgzPath,
        },
        {
          name: 'dsh-plugin-demo',
          version: communityPluginVer,
          installed: true,
          enabled: true,
          availability: 'profile',
          removable: true,
          update: 'registry',
        },
      ],
      listVersions: async (name) => {
        assert.equal(name, 'dsh-plugin-demo');
        return {
          installed: communityPluginVer,
          versions: [
            { version: '2.0.0-alpha.1', prerelease: true, bundle: true },
            { version: '1.2.0', prerelease: false, bundle: true },
            { version: '1.3.0', prerelease: false, bundle: true, incompatible: 'requires dsh 9.0' },
          ],
        };
      },
      updateBundle: async (name, version) => {
        pmOps.push(['updateBundle', name, version]);
        communityPluginVer = version;
        return { application: 'applied' };
      },
      removeBundle: async (name) => {
        pmOps.push(['removeBundle', name]);
        return { application: 'applied' };
      },
      installBundle: async (spec, opts) => {
        pmOps.push(['installBundle', spec, Boolean(opts?.enabled)]);
        if (failNextInstall) {
          failNextInstall = false;
          return { application: 'failed', error: 'simulated install failure' };
        }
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

    // A) Managed Android container NEVER enables self-update
    const androidUpdater = createPluginAutoUpdater({
      ctx,
      hub,
      bridgeVersion: '0.2.11',
      isLocalAndroid: true,
      dshHome,
      fetchImpl: mockFetch,
      enableTimers: false,
    });
    const androidStatus = await androidUpdater.getStatus({ check: true });
    assert.equal(androidStatus.selfUpdateSupported, false);
    assert.equal(androidStatus.registryUpdateSupported, false);
    androidUpdater.dispose();

    // B) PC profile host updater
    const updater = createPluginAutoUpdater({
      ctx,
      hub,
      bridgeVersion: '0.2.11',
      isLocalAndroid: false,
      dshHome,
      fetchImpl: mockFetch,
      enableTimers: false,
    });

    try {
      // 1. No-downgrade check when GitHub release has older 0.2.10
      remoteBridgeVer = '0.2.10';
      let st = await updater.checkForUpdates();
      assert.equal(st.bridgeUpdate.updateAvailable, false);
      assert.equal(st.pluginUpdates.length, 1);
      assert.equal(st.pluginUpdates[0].latestVersion, '1.2.0'); // skips alpha & incompatible 1.3.0!
      assert.equal(st.pluginUpdates[0].updateAvailable, true);

      // 2. Tampered tarball MUST be rejected by SHA-256 verification before touching pluginManager
      remoteBridgeVer = '0.2.12';
      serveCorruptedBytes = true;
      await updater.checkForUpdates();
      await assert.rejects(
        () => updater.applyUpdates({ target: 'bridge' }),
        /SHA-256 verification failed/,
      );
      assert.equal(pmOps.length, 0);

      // 3. Busy active turn defers bridge self-swap (`staged-waiting-idle`)
      serveCorruptedBytes = false;
      hub.activeTurns.set('sess-busy', { turnId: 't1' });
      const deferredRes = await updater.applyUpdates({ target: 'bridge' });
      assert.equal(deferredRes.bridge.waitingForIdle, true);
      assert.equal(pmOps.length, 0);

      // 4. Simulated HMR install failure triggers automatic rollback to previous tarball!
      hub.activeTurns.clear();
      failNextInstall = true;
      await assert.rejects(
        () => updater.applyUpdates({ target: 'bridge' }),
        /simulated install failure/,
      );
      assert.deepEqual(
        pmOps.map((op) => [op[0], op[0] === 'installBundle' && op[1] === prevTgzPath ? 'ROLLBACK' : op[1]]),
        [
          ['removeBundle', 'dsh-gbridge'],
          ['installBundle', pmOps[1][1]],
          ['installBundle', 'ROLLBACK'],
        ],
      );
      pmOps.length = 0;

      // 5. Full idle update (`target: 'all'`) updates registry plugin to 1.2.0 AND HMR-swaps dsh-gbridge!
      const okRes = await updater.applyUpdates({ target: 'all' });
      assert.equal(okRes.ok, true);
      assert.equal(okRes.plugins.length, 1);
      assert.equal(okRes.plugins[0].toVersion, '1.2.0');
      assert.equal(okRes.bridge.ok, true);
      assert.equal(pmOps[0][0], 'updateBundle');
      assert.equal(pmOps[0][2], '1.2.0');
      assert.equal(pmOps[1][0], 'removeBundle');
      assert.equal(pmOps[2][0], 'installBundle');
    } finally {
      updater.dispose();
    }
  } finally {
    rmSync(dshHome, { recursive: true, force: true });
  }
});
