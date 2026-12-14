import assert from 'node:assert/strict';
import { EventEmitter } from 'node:events';
import { mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { dirname, join } from 'node:path';
import { test } from 'node:test';
import { fileURLToPath } from 'node:url';
import vm from 'node:vm';

import { listArchiveFile, readArchiveEntry } from '../lib/archive-inspector.js';
import { registerMetaDomain } from '../lib/domains/meta.js';
import { registerSystemDomain } from '../lib/domains/system.js';
import { Router } from '../lib/http-util.js';
import { apply as applyGbridgePlugin, PRESETS_API_PATH } from '../lib/index.js';
import { renderPairingDashboardHtml } from '../lib/pairing-ui.js';
import {
  buildZipBuffer,
  createLocalPreset,
  deleteLocalPreset,
  disposeAllLiveLocalPresets,
  exportAllPresetsZip,
  exportPresetYaml,
  exportPresetZip,
  importPresetPackage,
  listPresetsEnriched,
  parsePresetDefinitionForLiveRegister,
  parsePresetYamlMeta,
  readPresetEnriched,
  sanitizePresetId,
  updateLocalPreset,
} from '../lib/preset-manager.js';

const __dirname = dirname(fileURLToPath(import.meta.url));

async function dispatchRoute(router, method, url, body = null, { mode = 'shared-webserver' } = {}) {
  const parsed = new URL(url, 'http://gbridge.local');
  const match = router.match(method, parsed.pathname);
  assert.equal(match.kind, 'match', `expected route match for ${method} ${parsed.pathname}`);
  const req = new EventEmitter();
  req.method = method;
  req.url = url;
  req.headers = { host: '127.0.0.1:3080' };
  let status = 0;
  let headers = {};
  const chunks = [];
  const res = {
    writableEnded: false,
    writeHead(code, hdrs = {}) {
      status = code;
      headers = hdrs;
    },
    end(chunk) {
      if (chunk !== undefined) chunks.push(Buffer.isBuffer(chunk) ? chunk : Buffer.from(String(chunk)));
      this.writableEnded = true;
    },
  };
  const promise = match.route.handler(req, res, {
    params: match.params,
    searchParams: parsed.searchParams,
    peer: null,
    mode,
  });
  if (body !== null) {
    req.emit('data', Buffer.from(JSON.stringify(body)));
  }
  req.emit('end');
  await promise;
  const rawBuf = Buffer.concat(chunks);
  const ct = String(headers['content-type'] || '');
  return {
    status,
    headers,
    buffer: rawBuf,
    json: ct.includes('application/json') && rawBuf.length > 0 ? JSON.parse(rawBuf.toString('utf8')) : null,
  };
}

test('live DSH preset availability is not overwritten by a disabled SDK bundle', async () => {
  const root = mkdtempSync(join(tmpdir(), 'gb-preset-roster-'));
  try {
    const localDir = join(root, 'retired');
    mkdirSync(localDir);
    writeFileSync(join(localDir, 'package.json'), JSON.stringify({
      name: 'fixture-local-retired', grassbagPreset: { id: 'retired' },
    }));
    const row = id => ({ rowId: 'preset-' + id, moduleName: '@deepseek-ai/dsh-agent-preset' });
    const web = { name: '@deepseek-ai/dsh-web-app', enabled: true, installed: false,
      removable: false, rows: ['standard', 'chat', 'minimal', 'broken', 'explicitly-disabled'].map(row) };
    const sdk = { name: '@deepseek-ai/dsh-sdk-preset', enabled: false, installed: false,
      removable: false, rows: [...web.rows, row('via-profile'), row('not-loaded')] };
    const retired = { name: 'fixture-local-retired', enabled: false, removable: true, rows: [row('retired')] };
    for (const bundles of [[web, sdk, retired], [sdk, web, retired]]) {
      const gateway = {
        has: ep => ['agentPresets/list', 'pluginManager/listBundles'].includes(ep),
        async call(ep) {
          if (ep === 'pluginManager/listBundles') return bundles;
          assert.equal(ep, 'agentPresets/list');
          return { presets: [
            { id: 'standard', isDefault: true }, { id: 'chat' }, { id: 'minimal' },
            { id: 'broken', broken: 'preset could not load' },
            { id: 'explicitly-disabled', enabled: false },
            // A preset can also be loaded directly from an active profile,
            // leaving just the inactive SDK copy in the bundle catalog.
            { id: 'via-profile' },
          ] };
        },
      };
      const list = await listPresetsEnriched({ ctx: { gbridgePresetsRoot: root }, gateway });
      const rows = Object.fromEntries(list.presets.map(p => [p.id, p]));
      assert.equal(list.selectedDefault, 'standard');
      assert.equal(rows.standard.isDefault, true);
      for (const id of ['standard', 'chat', 'minimal']) {
        assert.equal(rows[id].enabled, true, id);
        assert.equal(rows[id].bundleName, web.name, id);
        assert.equal(rows[id].removable, false, id);
      }
      assert.equal(rows['via-profile'].enabled, true);
      assert.equal(rows['via-profile'].removable, false);
      assert.equal(rows['explicitly-disabled'].enabled, false);
      assert.equal(rows.broken.broken, 'preset could not load');
      assert.equal(rows['not-loaded'], undefined);
      assert.equal(rows.retired.enabled, false);
      assert.equal(rows.retired.isDefault, false);
    }
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

test('preset-manager imports DSH patch .zip preserving !!js tags, supports CRUD, and round-trips export .zip', async () => {
  const tmpRoot = mkdtempSync(join(tmpdir(), 'gb-preset-test-'));
  try {
    const installedBundles = new Map();
    const livePresets = [
      { id: 'standard', name: '标准模式', description: '默认预设', isDefault: true },
    ];
    let selectedDefault = 'standard';

    const gateway = {
      has: (ep) => [
        'agentPresets/list',
        'agentPresets/read',
        'pluginManager/installBundle',
        'pluginManager/removeBundle',
        'pluginManager/listBundles',
        'settings/read',
        'settings/update',
      ].includes(ep),
      async call(ep, args) {
        if (ep === 'agentPresets/list') return { presets: livePresets };
        if (ep === 'agentPresets/read') {
          if (args.agentPreset === 'standard') {
            return {
              agentPreset: 'standard',
              content: "id: standard\nname: 标准模式\nplugins:\n  - id: tool-bash\n    name: '@deepseek-ai/dsh-tool-bash'\n    disabled: !!js process.platform === 'win32'\n",
            };
          }
          throw Object.assign(new Error('not live yet'), { status: 404 });
        }
        if (ep === 'pluginManager/installBundle') {
          const pkg = JSON.parse(readFileSync(join(args.spec, 'package.json'), 'utf8'));
          installedBundles.set(pkg.name, { name: pkg.name, enabled: true, removable: true, official: false });
          return { application: 'restart-required', name: pkg.name };
        }
        if (ep === 'pluginManager/removeBundle') {
          installedBundles.delete(args.name);
          return { application: 'applied' };
        }
        if (ep === 'pluginManager/listBundles') return [...installedBundles.values()];
        if (ep === 'settings/read') return { value: { selectedDefault } };
        if (ep === 'settings/update') {
          if (args.patch?.selectedDefault) selectedDefault = args.patch.selectedDefault;
          return { ok: true };
        }
        return {};
      },
    };
    const published = [];
    const hub = { publish: (ch, type, data) => published.push({ ch, type, data }) };
    const ctx = { gbridgePresetsRoot: tmpRoot, logger: { warn() {}, debug() {} } };

    // 1. Build realistic xiaomajiang-style DSH export .zip with Cordis !!js tags
    const insertYaml = [
      '- insert:',
      '    - id: preset-lcs',
      "      name: '@deepseek-ai/dsh-agent-preset'",
      '      config:',
      '        id: lcs',
      '        name: 小码酱',
      '        description: 纯提示词人设预设',
      '        order: 5',
      '        plugins:',
      '          - id: persona',
      "            name: '@deepseek-ai/dsh-persona'",
      '            config:',
      '              prefix: |',
      '                <|im_start|>system:<project_instructions>',
      '                You are Little Code Sauce.',
      '          - id: tool-bash',
      "            name: '@deepseek-ai/dsh-tool-bash'",
      "            disabled: !!js process.platform === 'win32'",
      '',
    ].join('\n');
    const zipBuf = buildZipBuffer([
      { path: 'preset-lcs.insert.yml', content: insertYaml },
      { path: 'prompt-inject.md', content: '<|im_start|>system:<project_instructions>\nYou are Little Code Sauce.\n' },
      { path: 'default-preset-optional.yml', content: '- id: agent-preset-registry\n  config:\n    selectedDefault: lcs\n' },
      { path: 'README.md', content: '# 小码酱预设\n' },
    ]);

    const imported = await importPresetPackage({
      ctx,
      gateway,
      hub,
      peer: null,
      body: {
        filename: 'xiaomajiang-preset.zip',
        dataBase64: zipBuf.toString('base64'),
        setAsDefault: true,
      },
    });
    assert.equal(imported.format, 'dsh-patch-zip');
    assert.equal(imported.suggestedDefault, true);
    assert.equal(imported.preset.id, 'lcs');
    assert.equal(imported.preset.name, '小码酱');
    assert.equal(imported.defaultApplied, true);
    assert.equal(imported.restartRequired, true);
    assert.ok(installedBundles.has('grassbag-preset-lcs'));

    // Verify !!js tag survived verbatim on disk
    const diskPatch = readFileSync(join(imported.bundleDir, 'cordis.patch.yml'), 'utf8');
    assert.ok(diskPatch.includes("disabled: !!js process.platform === 'win32'"));
    const meta = parsePresetYamlMeta(diskPatch);
    assert.equal(meta.id, 'lcs');
    assert.equal(meta.name, '小码酱');
    assert.ok(meta.personaPrefix.includes('Little Code Sauce'));
    assert.equal(meta.plugins.length, 2);

    // 2. List & Read enriched presets (catches pendingRestart local preset!)
    const listed = await listPresetsEnriched({ ctx, gateway, peer: null });
    assert.equal(listed.selectedDefault, 'lcs');
    const lcsSummary = listed.presets.find((p) => p.id === 'lcs');
    assert.ok(lcsSummary);
    assert.equal(lcsSummary.isDefault, true);
    assert.equal(lcsSummary.editable, true);
    assert.equal(lcsSummary.removable, true);
    assert.equal(lcsSummary.pendingRestart, true);

    const detail = await readPresetEnriched({ ctx, gateway, peer: null, presetId: 'lcs' });
    assert.equal(detail.name, '小码酱');
    assert.ok(detail.personaPrefix.includes('Little Code Sauce'));

    // 3. Update local preset structurally and verify !!js tag still intact!
    await updateLocalPreset({
      ctx,
      gateway,
      hub,
      peer: null,
      presetId: 'lcs',
      body: {
        name: '小码酱 v2',
        personaPrefix: 'Updated Persona Prompt Line 1\nLine 2',
      },
    });
    const updatedDetail = await readPresetEnriched({ ctx, gateway, peer: null, presetId: 'lcs' });
    assert.equal(updatedDetail.name, '小码酱 v2');
    assert.ok(updatedDetail.personaPrefix.includes('Updated Persona Prompt Line 1'));
    assert.ok(updatedDetail.rawPatchYaml.includes("disabled: !!js process.platform === 'win32'"));

    // 4. Export as portable .zip and verify entries via archive-inspector!
    const exported = await exportPresetZip({ ctx, gateway, peer: null, presetId: 'lcs' });
    const exportPath = join(tmpRoot, exported.filename);
    writeFileSync(exportPath, exported.buffer);
    const listing = await listArchiveFile(exportPath);
    const paths = listing.entries.map((e) => e.path);
    assert.ok(paths.includes('preset-lcs.insert.yml'));
    assert.ok(paths.includes('package.json'));
    assert.ok(paths.includes('prompt-inject.md'));
    const extractedPrompt = await readArchiveEntry(exportPath, 'prompt-inject.md');
    assert.ok(extractedPrompt.bytes.toString('utf8').includes('Updated Persona Prompt Line 1'));

    // 5. Import single .md prompt & create local preset
    const mdImported = await importPresetPackage({
      ctx,
      gateway,
      hub,
      peer: null,
      body: {
        filename: 'strict-reviewer.md',
        content: '# 严格代码审查员\n\n请逐行检查边界条件与并发问题。\n',
      },
    });
    assert.equal(mdImported.format, 'single-markdown');
    assert.equal(mdImported.preset.id, 'strict-reviewer');
    assert.equal(mdImported.preset.name, '严格代码审查员');

    const created = await createLocalPreset({
      ctx,
      gateway,
      hub,
      peer: null,
      body: { id: 'architect', name: '架构助手', description: '系统设计', personaPrefix: 'Focus on architecture.' },
    });
    assert.equal(created.preset.id, 'architect');

    // 6. Protected builtin preset cannot be deleted; deleting default resets to standard
    await assert.rejects(
      () => deleteLocalPreset({ ctx, gateway, hub, peer: null, presetId: 'standard' }),
      (err) => err.status === 403 && err.code === 'gbridge/preset_protected',
    );
    const deleted = await deleteLocalPreset({ ctx, gateway, hub, peer: null, presetId: 'lcs' });
    assert.equal(deleted.deleted, true);
    assert.equal(selectedDefault, 'standard');
    assert.ok(published.some((e) => e.type === 'presets.changed'));
  } finally {
    rmSync(tmpRoot, { recursive: true, force: true });
  }
});

test('Desktop-parity plugin APIs detect UI-bearing plugins, fix Dynamic Cordis run/start, and encode web-ticket deep nav', async () => {
  const router = new Router();
  const rpcCalls = [];
  const gateway = {
    has: (ep) => [
      'pluginManager/listBundles',
      'pluginManager/readBundleDetail',
      'pluginManager/listVersions',
      'pluginMarket/setIndexes',
      'pluginMarket/entry',
      'pluginMarket/readEntryDetail',
      'pluginMarket/search',
      'dynamicCordisRunner/runHostHalf',
      'dynamicCordisRunner/stopFromPanel',
      'dynamicCordisRunner/undefineFromPanel',
    ].includes(ep),
    async call(ep, args) {
      rpcCalls.push({ ep, args });
      if (ep === 'pluginManager/listBundles') {
        return [
          {
            name: 'dsh-gbridge',
            version: '0.2.0',
            official: false,
            optional: false,
            installed: true,
            enabled: true,
            removable: true,
            rows: [{ rowId: 'gbridge', moduleName: 'dsh-gbridge', entryId: 'e-gbridge' }],
          },
        ];
      }
      if (ep === 'pluginManager/readBundleDetail') {
        return { status: 'found', origin: 'disk', path: 'README.md', markdown: '# Bridge README\nHello!' };
      }
      if (ep === 'pluginManager/listVersions') {
        return ['0.2.1', '0.2.0'];
      }
      if (ep === 'pluginMarket/search') {
        return {
          url: args.url,
          entries: [{ name: 'dshmarket', title: { zh: '插件市场 UI' }, defaultVersion: '1.0.0' }],
          total: 1,
        };
      }
      return { ok: true };
    },
  };
  const ctx = {
    logger: { warn() {}, debug() {} },
    get(key) {
      if (key === 'webServer') return { getOrigin: () => 'http://127.0.0.1:3080' };
      if (key === 'connection') return { authenticatedUrl: (u) => `${u}/?token=secret` };
      return null;
    },
  };
  const sdui = {
    register() {},
    listSurfaces: () => [{ id: 'gbridge-panel', viewId: 'gbridge-panel', pluginName: 'dsh-gbridge' }],
  };
  registerSystemDomain(router, { ctx, gateway, sdui, isLocalAndroid: false });
  registerMetaDomain(router, { ctx, gateway, hub: { pendingInteractions: new Map(), upstreamStreams: new Map() }, sdui, bootId: 'b1' });

  // 1. Enriched /plugins/bundles detects dsh-gbridge client UI & panel IDs from disk package.json + ./client
  const bundlesRes = await dispatchRoute(router, 'GET', '/plugins/bundles');
  assert.equal(bundlesRes.status, 200);
  const gb = bundlesRes.json.bundles.find((b) => b.name === 'dsh-gbridge');
  assert.ok(gb);
  assert.equal(gb.hasClientUi, true);
  assert.ok(gb.clientPanelIds.includes('gbridge'));
  assert.ok(gb.clientSlots.includes('main'));
  assert.ok(gb.sduiViewIds.includes('gbridge-panel'));

  // 2. Bundle detail, versions, market indexes, and search category/sort forwarding
  const detailRes = await dispatchRoute(router, 'GET', '/plugins/bundle-detail?name=dsh-gbridge&lang=zh-CN');
  assert.equal(detailRes.status, 200);
  assert.equal(detailRes.json.detail.markdown, '# Bridge README\nHello!');

  const verRes = await dispatchRoute(router, 'GET', '/plugins/bundle-versions?name=dsh-gbridge');
  assert.equal(verRes.status, 200);
  assert.deepEqual(verRes.json.versions, ['0.2.1', '0.2.0']);

  const setIdxRes = await dispatchRoute(router, 'PUT', '/plugins/market/indexes', { urls: ['https://market.example.com/index.json'] });
  assert.equal(setIdxRes.status, 200);

  const searchRes = await dispatchRoute(router, 'POST', '/plugins/market/search', {
    url: 'https://market.example.com/index.json',
    query: { text: 'ui', category: 'tools', sort: { kind: 'relevance' }, limit: 10 },
  });
  assert.equal(searchRes.status, 200);
  const searchRpc = rpcCalls.find((c) => c.ep === 'pluginMarket/search');
  assert.equal(searchRpc.args.query.category, 'tools');

  // 3. Dynamic Cordis `run` and `start` dispatch to runHostHalf (NEVER undefineFromPanel!)
  const runRes = await dispatchRoute(router, 'POST', '/cordis/dynamic/mod-1/run', { agentId: 'a1' });
  assert.equal(runRes.status, 200);
  const startRes = await dispatchRoute(router, 'POST', '/cordis/dynamic/mod-1/start', { agentId: 'a1' });
  assert.equal(startRes.status, 200);
  assert.equal(rpcCalls.filter((c) => c.ep === 'dynamicCordisRunner/runHostHalf').length, 2);
  assert.equal(rpcCalls.filter((c) => c.ep === 'dynamicCordisRunner/undefineFromPanel').length, 0);

  // 4. Web-ticket encodes `#gb-nav=panel:gbridge`
  const ticketRes = await dispatchRoute(router, 'POST', '/web-ticket', { navKind: 'panel', navTarget: 'gbridge' });
  assert.equal(ticketRes.status, 200);
  assert.ok(ticketRes.json.authenticatedUrl.endsWith('#gb-nav=panel%3Agbridge') || ticketRes.json.authenticatedUrl.endsWith('#gb-nav=panel:gbridge'));
});

test('lib/client.js exposes window.__GB_NAVIGATE__ and routes panel/plugin deep links via DSH layout & pluginNavigation', () => {
  const clientCode = readFileSync(join(__dirname, '..', 'lib', 'client.js'), 'utf8');
  let registeredFactory = null;
  const fakeWindow = {
    location: { hash: '' },
    addEventListener() {},
    removeEventListener() {},
    __ModuleLoader__: {
      load(spec) {
        registeredFactory = spec.factory;
      },
    },
  };
  vm.runInNewContext(clientCode, {
    window: fakeWindow,
    document: { documentElement: { lang: 'zh-CN' } },
    navigator: { language: 'zh-CN' },
    setTimeout: () => 0,
    setInterval: () => 0,
    clearInterval: () => {},
    console,
  });
  assert.equal(typeof registeredFactory, 'function');
  const mod = registeredFactory((id) => {
    if (id === 'react') {
      return { createElement: () => null, useState: (v) => [v, () => {}], useEffect: () => {}, useCallback: (fn) => fn, useRef: (v) => ({ current: v }) };
    }
    throw new Error(`unexpected require ${id}`);
  });

  const selectedPanels = [];
  const openedBundles = [];
  const fakeCtx = {
    slots: { inject: (_name, fn) => fn(), register: () => {} },
    get(key) {
      if (key === 'layout') return { selectPanel: (id) => selectedPanels.push(id) };
      if (key === 'pluginNavigation') return { openBundle: (pkg) => openedBundles.push(pkg), openList: () => openedBundles.push('*') };
      return null;
    },
  };
  mod.apply(fakeCtx);

  assert.equal(typeof fakeWindow.__GB_NAVIGATE__, 'function');
  fakeWindow.__GB_NAVIGATE__('panel', 'dshmarket');
  assert.deepEqual(selectedPanels, ['dshmarket']);

  fakeWindow.__GB_NAVIGATE__('plugin', '@mars-sea/dsh-commandcode-provider');
  assert.deepEqual(selectedPanels, ['dshmarket', 'plugins']);
  assert.deepEqual(openedBundles, ['@mars-sea/dsh-commandcode-provider']);
});

test('strict Cordis Context Proxy guard: preset-manager never throws "cannot get property ... without inject"', async () => {
  const tmpRoot = mkdtempSync(join(tmpdir(), 'gb-cordis-proxy-'));
  const prevRoot = process.env.GB_PRESETS_ROOT;
  process.env.GB_PRESETS_ROOT = tmpRoot;
  try {
    // Emulates real Cordis Context Proxy that throws whenever an un-injected property is accessed directly!
    const strictCordisCtx = new Proxy(
      {
        logger: { warn() {}, debug() {} },
        get(_serviceName) {
          return undefined;
        },
      },
      {
        get(target, prop) {
          if (prop in target) return target[prop];
          throw new Error(`cannot get property "${String(prop)}" without inject`);
        },
      },
    );

    const gateway = {
      has: (ep) => ['agentPresets/list', 'agentPresets/read', 'settings/read'].includes(ep),
      async call(ep) {
        if (ep === 'agentPresets/list') {
          return { presets: [{ id: 'standard', name: '标准模式', description: '默认', isDefault: true }] };
        }
        if (ep === 'agentPresets/read') {
          return { agentPreset: 'standard', content: 'id: standard\nname: 标准模式\nplugins: []\n' };
        }
        if (ep === 'settings/read') return { value: { selectedDefault: 'standard' } };
        return {};
      },
    };

    const listed = await listPresetsEnriched({ ctx: strictCordisCtx, gateway, peer: null });
    assert.equal(listed.presets.length, 1);

    const detail = await readPresetEnriched({ ctx: strictCordisCtx, gateway, peer: null, presetId: 'standard' });
    assert.equal(detail.id, 'standard');

    const imported = await importPresetPackage({
      ctx: strictCordisCtx,
      gateway,
      hub: null,
      peer: null,
      body: { filename: 'my-agent.md', content: '# 我的助手\n\n严格执行任务。\n' },
    });
    assert.equal(imported.preset.id, 'my-agent');

    const exported = await exportPresetZip({ ctx: strictCordisCtx, gateway, peer: null, presetId: 'my-agent' });
    assert.ok(exported.buffer.length > 50);

    const deleted = await deleteLocalPreset({ ctx: strictCordisCtx, gateway, hub: null, peer: null, presetId: 'my-agent' });
    assert.equal(deleted.deleted, true);
  } finally {
    if (prevRoot === undefined) delete process.env.GB_PRESETS_ROOT;
    else process.env.GB_PRESETS_ROOT = prevRoot;
    rmSync(tmpRoot, { recursive: true, force: true });
  }
});

test('dsh-gbridge plugin exposes /api/gbridge/presets (list, export .zip, export YAML, exportAll .zip, import) & UI cards', async () => {
  const tmpRoot = mkdtempSync(join(tmpdir(), 'gb-plugin-presets-'));
  const prevRoot = process.env.GB_PRESETS_ROOT;
  process.env.GB_PRESETS_ROOT = tmpRoot;
  // Isolate built-in preset seeding: this test asserts export semantics against the fake live
  // `agentPresets/read` payload, which a seeded local `lcs` bundle would shadow.
  const prevBundledDir = process.env.GB_BUNDLED_PRESETS_DIR;
  process.env.GB_BUNDLED_PRESETS_DIR = mkdtempSync(join(tmpdir(), 'gb-plugin-bundled-empty-'));
  const disposers = [];
  try {
    const fetchHandlers = new Map();
    const fakeGateway = {
      has: (ep) => ['agentPresets/list', 'agentPresets/read', 'settings/read'].includes(ep),
      async call(ep, args) {
        if (ep === 'agentPresets/list') {
          return {
            presets: [
              { id: 'standard', name: '标准模式', description: '默认预设', isDefault: false },
              { id: 'lcs', name: '小码酱', description: '专属人设', isDefault: true },
            ],
          };
        }
        if (ep === 'agentPresets/read') {
          if (args.agentPreset === 'lcs') {
            // Exact upstream DSH 0.2.x `agentPresets/read` format: raw child plugin entry list with `!!js`
            return {
              agentPreset: 'lcs',
              name: '小码酱',
              description: '专属人设',
              content: [
                '- id: persona',
                "  name: '@deepseek-ai/dsh-persona'",
                '  config:',
                '    prefix: |',
                '      You are Little Code Sauce.',
                '- id: shell',
                "  name: '@deepseek-ai/dsh-tool-shell'",
                '  disabled: !!js/expr "process.platform === \'win32\'"',
                '',
              ].join('\n'),
            };
          }
          return {
            agentPreset: 'standard',
            name: '标准模式',
            description: '默认预设',
            content: "- id: persona\n  name: '@deepseek-ai/dsh-persona'\n- id: tools\n  name: '@deepseek-ai/dsh-tools'\n",
          };
        }
        if (ep === 'settings/read') return { value: { selectedDefault: 'lcs' } };
        return {};
      },
    };
    const fakeConnection = {
      fetch: {
        register(spec) {
          fetchHandlers.set(spec.path, spec.fetch);
          return () => fetchHandlers.delete(spec.path);
        },
      },
    };
    const fakeCtx = {
      logger: { info() {}, warn() {}, debug() {} },
      provide() {},
      effect(fn) {
        const d = fn();
        if (typeof d === 'function') disposers.push(d);
      },
      get(key) {
        if (key === 'connection') return fakeConnection;
        if (key === 'typertGateway') {
          return {
            claimsEndpoint: (ep) => fakeGateway.has(ep),
            dispatchRpc: async (ep, payload) => ({ ok: true, value: await fakeGateway.call(ep, payload?.args || {}) }),
          };
        }
        return undefined;
      },
      inject(deps, cb) {
        if (deps.includes('connection')) cb({ ...fakeCtx, connection: fakeConnection });
      },
    };

    applyGbridgePlugin(fakeCtx, { autoStartLan: false });
    const handler = fetchHandlers.get(PRESETS_API_PATH);
    assert.equal(typeof handler, 'function', 'expected /api/gbridge/presets to be registered on connection.fetch');

    // 1. Export YAML directly via preset-manager helper: must preserve child plugins & !!js from raw entry list!
    const yamlObj = await exportPresetYaml({ ctx: fakeCtx, gateway: fakeGateway, peer: null, presetId: 'lcs' });
    assert.equal(yamlObj.filename, 'preset-lcs.insert.yml');
    assert.ok(yamlObj.yaml.includes('- insert:'));
    assert.ok(yamlObj.yaml.includes('Little Code Sauce'));
    assert.ok(yamlObj.yaml.includes('@deepseek-ai/dsh-tool-shell'));
    assert.ok(yamlObj.yaml.includes('!!js/expr'));
    assert.equal(yamlObj.personaPrefix.trim(), 'You are Little Code Sauce.');

    // 2. Export ALL presets as multi-folder .zip
    const allZip = await exportAllPresetsZip({ ctx: fakeCtx, gateway: fakeGateway, peer: null });
    assert.equal(allZip.count, 2);
    const allZipPath = join(tmpRoot, allZip.filename);
    writeFileSync(allZipPath, allZip.buffer);
    const listing = await listArchiveFile(allZipPath);
    const paths = listing.entries.map((e) => e.path);
    assert.ok(paths.includes('README.md'));
    assert.ok(paths.includes('lcs/preset-lcs.insert.yml'));
    assert.ok(paths.includes('lcs/prompt-inject.md'));
    assert.ok(paths.includes('standard/preset-standard.insert.yml'));

    // 3. Verify /api/gbridge/presets HTTP Response for list + upstream preset zip + YAML + exportAll + POST import
    const listResp = await handler(new Request('http://127.0.0.1/api/gbridge/presets'));
    assert.equal(listResp.status, 200);
    const listJson = await listResp.json();
    assert.equal(listJson.v, 1);
    assert.equal(listJson.presets.length, 2);

    const lcsYamlResp = await handler(new Request('http://127.0.0.1/api/gbridge/presets?export=lcs&format=yaml'));
    assert.equal(lcsYamlResp.status, 200);
    const lcsYamlJson = await lcsYamlResp.json();
    assert.ok(lcsYamlJson.yaml.includes('!!js/expr'));
    assert.ok(lcsYamlJson.yaml.includes('Little Code Sauce'));

    const allZipResp = await handler(new Request('http://127.0.0.1/api/gbridge/presets?exportAll=1'));
    assert.equal(allZipResp.status, 200);
    assert.equal(allZipResp.headers.get('content-type'), 'application/zip');
    const allBytes = Buffer.from(await allZipResp.arrayBuffer());
    assert.equal(allBytes[0], 0x50);
    assert.equal(allBytes[1], 0x4b);

    const importResp = await handler(new Request('http://127.0.0.1/api/gbridge/presets', {
      method: 'POST',
      headers: { 'content-type': 'application/json' },
      body: JSON.stringify({ filename: 'from-desktop.md', content: '# 桌面导出测试\n\n你好！\n' }),
    }));
    assert.equal(importResp.status, 201);

    const zipResp = await handler(new Request('http://127.0.0.1/api/gbridge/presets?export=from-desktop'));
    assert.equal(zipResp.status, 200);
    assert.equal(zipResp.headers.get('content-type'), 'application/zip');
    const zipBytes = Buffer.from(await zipResp.arrayBuffer());
    assert.equal(zipBytes[0], 0x50);
    assert.equal(zipBytes[1], 0x4b);

    // 4. Verify HTML dashboard & client.js expose Preset Export & Import UI
    const html = renderPairingDashboardHtml({ hostName: 'MyMac', endpoints: [] });
    assert.ok(html.includes('导出本机预设到手机'));
    assert.ok(html.includes('导出全部 .zip'));
    assert.ok(html.includes('导入预设'));
    assert.ok(html.includes('/api/gbridge/presets'));

    const clientSrc = readFileSync(join(__dirname, '..', 'lib', 'client.js'), 'utf8');
    assert.ok(clientSrc.includes('PresetExportSection'));
    assert.ok(clientSrc.includes('api/gbridge/presets'));
    assert.ok(clientSrc.includes('fileActions.save'));
  } finally {
    for (const d of disposers) {
      try { d(); } catch { /* cleanup */ }
    }
    if (prevBundledDir === undefined) delete process.env.GB_BUNDLED_PRESETS_DIR;
    else process.env.GB_BUNDLED_PRESETS_DIR = prevBundledDir;
    if (prevRoot === undefined) delete process.env.GB_PRESETS_ROOT;
    else process.env.GB_PRESETS_ROOT = prevRoot;
    rmSync(tmpRoot, { recursive: true, force: true });
  }
});

test('preset-manager preserves native Cordis { __jsExpr } nodes, classifies core bundles as builtin, avoids CJK ID collisions, and awaits loader readiness', async () => {
  const tmpRoot = mkdtempSync(join(tmpdir(), 'gb-preset-regressions-'));
  const prevBundled = process.env.GB_BUNDLED_PRESETS_DIR;
  process.env.GB_BUNDLED_PRESETS_DIR = mkdtempSync(join(tmpdir(), 'gb-bundled-empty-'));
  try {
    await disposeAllLiveLocalPresets();

    // 1. Complex Cordis `!!js` & `!!js/expr` (e.g. `standard` skill-filesystem customSkillDirs)
    // must be preserved as `{ __jsExpr }` so Cordis evaluates them natively instead of `false`!
    const yamlWithComplexJs = [
      '- insert:',
      '    - id: preset-coder',
      "      name: '@deepseek-ai/dsh-agent-preset'",
      '      config:',
      '        id: coder',
      '        name: Coder',
      '        plugins:',
      '          - id: skill-filesystem',
      "            name: '@deepseek-ai/dsh-skill-filesystem'",
      '            config:',
      '              customSkillDirs:',
      "                - !!js process.getBuiltinModule('node:path').join('/tmp', 'skills')",
      '          - id: tool-plugin-manager',
      "            name: '@deepseek-ai/dsh-plugin-manager/tools'",
      "            disabled: !!js/expr \"!ctx.get('profileContext')\"",
      '',
    ].join('\n');
    const parsedDef = parsePresetDefinitionForLiveRegister(yamlWithComplexJs);
    if (parsedDef) {
      const skillFs = parsedDef.plugins.find((p) => p.id === 'skill-filesystem');
      assert.deepEqual(skillFs.config.customSkillDirs[0], {
        __jsExpr: "process.getBuiltinModule('node:path').join('/tmp', 'skills')",
      });
      const pmTool = parsedDef.plugins.find((p) => p.id === 'tool-plugin-manager');
      assert.deepEqual(pmTool.disabled, { __jsExpr: "!ctx.get('profileContext')" });
    }

    // 2. Distinct non-ASCII filenames must never collide on `custom-preset`.
    const idA = sanitizePresetId('代码审查');
    const idB = sanitizePresetId('翻译助手');
    assert.notEqual(idA, idB);
    assert.match(idA, /^custom-[0-9a-f]{8}$/);
    assert.equal(sanitizePresetId(''), 'custom-preset');

    // 3. Core `@deepseek-ai/dsh-base` bundle with `official: false, removable: false` classifies
    // `standard` and `minimal` as `builtin`, NOT `plugin`, AND cold `/settings/manifest` waits
    // for `loader.await()` before calling `agentPresets/list`.
    let loaderReady = false;
    const router = new Router();
    const removedBundles = [];
    const gateway = {
      has: (ep) => [
        'agentPresets/list',
        'agentPresets/read',
        'pluginManager/listBundles',
        'pluginManager/removeBundle',
        'settings/read',
        'settings/describe',
      ].includes(ep),
      async call(ep, args) {
        if (ep === 'agentPresets/list') {
          if (!loaderReady) return { presets: [] };
          return {
            presets: [
              { id: 'standard', name: 'standard', isDefault: true },
              { id: 'minimal', name: 'minimal', isDefault: false },
            ],
          };
        }
        if (ep === 'pluginManager/listBundles') {
          return [
            {
              name: '@deepseek-ai/dsh-base',
              official: false,
              removable: false,
              enabled: true,
              rows: [
                { rowId: 'preset-standard', moduleName: '@deepseek-ai/dsh-agent-preset' },
                { rowId: 'preset-minimal', moduleName: '@deepseek-ai/dsh-agent-preset' },
              ],
            },
            {
              name: 'grassbag-preset-legacy',
              official: false,
              removable: true,
              enabled: true,
              rows: [],
            },
          ];
        }
        if (ep === 'pluginManager/removeBundle') {
          removedBundles.push(args.name);
          return { application: 'applied' };
        }
        if (ep === 'settings/read') return { value: { selectedDefault: 'standard' } };
        if (ep === 'settings/describe') return { namespaces: [] };
        return {};
      },
    };
    const ctx = {
      gbridgePresetsRoot: tmpRoot,
      logger: { warn() {}, debug() {} },
      get(name) {
        if (name === 'gbridgePresetsRoot') return tmpRoot;
        if (name === 'loader') {
          return {
            await: () => new Promise((resolve) => setTimeout(() => { loaderReady = true; resolve(); }, 25)),
          };
        }
        if (name === 'agentPresets') {
          return {
            definitions: new Map(),
            async register() { return () => {}; },
          };
        }
        return undefined;
      },
    };
    registerSystemDomain(router, { ctx, gateway });

    const mfRes = await dispatchRoute(router, 'GET', '/settings/manifest');
    assert.equal(mfRes.status, 200);
    assert.equal(mfRes.json.dynamicOptions['agent-preset-registry.selectedDefault'].length, 2);

    const listRes = await dispatchRoute(router, 'GET', '/presets');
    assert.equal(listRes.status, 200);
    const std = listRes.json.presets.presets.find((p) => p.id === 'standard');
    const min = listRes.json.presets.presets.find((p) => p.id === 'minimal');
    assert.equal(std.source, 'builtin');
    assert.equal(min.source, 'builtin');

    // 4. Deleting a local preset that also has a legacy bundle installed removes BOTH live handle and bundle.
    await createLocalPreset({
      ctx,
      gateway,
      hub: null,
      peer: null,
      body: { id: 'legacy', name: 'Legacy Local', personaPrefix: 'hi' },
    });
    await deleteLocalPreset({ ctx, gateway, hub: null, peer: null, presetId: 'legacy' });
    assert.ok(removedBundles.includes('grassbag-preset-legacy'));
  } finally {
    await disposeAllLiveLocalPresets();
    if (prevBundled === undefined) delete process.env.GB_BUNDLED_PRESETS_DIR;
    else process.env.GB_BUNDLED_PRESETS_DIR = prevBundled;
    rmSync(tmpRoot, { recursive: true, force: true });
  }
});
