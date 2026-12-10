import test from 'node:test';
import assert from 'node:assert/strict';
import { createServer } from 'node:http';
import { existsSync, mkdtempSync, readFileSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';
import vm from 'node:vm';

import {
  MODELS_DEV_CACHE_FILENAME,
  buildIndexedCatalog,
  enrichModelEntryWithCatalog,
  ensureModelsDevCatalog,
  lookupModelSpecFromCatalog,
  parseModelsDevCatalog,
  resetModelsDevCatalogForTest,
  searchModelSuggestionsFromCatalog,
  seedModelsDevCatalogForTest,
} from '../lib/models-dev.js';
import {
  MODELS_DEV_API_PATH,
  apply,
  createGbridgeCore,
} from '../lib/index.js';
import { renderPairingDashboardHtml } from '../lib/pairing-ui.js';

const PKG_DIR = dirname(dirname(fileURLToPath(import.meta.url)));

const SAMPLE_MODELS_DEV_JSON = {
  openrouter: {
    id: 'openrouter',
    name: 'OpenRouter',
    models: {
      'anthropic/claude-sonnet-4-5': {
        id: 'anthropic/claude-sonnet-4-5',
        name: 'Anthropic: Claude Sonnet 4.5 (OR)',
        reasoning: true,
        modalities: { input: ['text'], output: ['text'] },
        limit: { context: 128000, output: 16000 },
      },
    },
  },
  anthropic: {
    id: 'anthropic',
    name: 'Anthropic',
    models: {
      'claude-sonnet-4-5': {
        id: 'claude-sonnet-4-5',
        name: 'Claude Sonnet 4.5',
        family: 'claude-4',
        reasoning: true,
        reasoning_options: { effort: ['low', 'medium', 'high'] },
        tool_call: true,
        modalities: { input: ['text', 'image', 'pdf'], output: ['text'] },
        limit: { context: 200000, output: 64000 },
        cost: { input: 3, output: 15, cache_read: 0.3, cache_write: 3.75 },
      },
    },
  },
  deepseek: {
    id: 'deepseek',
    name: 'DeepSeek',
    models: {
      'deepseek-reasoner': {
        id: 'deepseek-reasoner',
        name: 'DeepSeek R1',
        family: 'deepseek-thinking',
        reasoning: true,
        tool_call: true,
        modalities: { input: ['text'], output: ['text'] },
        limit: { context: 131072, output: 65536 },
      },
    },
  },
  customvendor: {
    id: 'customvendor',
    name: 'Custom Vendor',
    models: {
      'super-coder-x1': {
        id: 'super-coder-x1',
        name: 'Super Coder X1',
        reasoning: true,
        reasoning_options: { effort: ['minimal', 'high', 'xhigh', 'invalid-level'] },
        modalities: { input: ['text', 'image'], output: ['text'] },
        limit: { context: 524288, output: 98304 },
      },
    },
  },
};

test('models-dev parser, fuzzy matcher, primary-vendor preference, and schema-strict enrichment', () => {
  const specs = parseModelsDevCatalog(SAMPLE_MODELS_DEV_JSON);
  const catalog = buildIndexedCatalog(specs);

  // 1. Primary vendor (`anthropic`) beats aggregator (`openrouter`) and handles version dots, tags, and date suffixes
  const hit1 = lookupModelSpecFromCatalog(catalog, 'anthropic/claude-sonnet-4.5:thinking');
  assert.ok(hit1);
  assert.equal(hit1.providerId, 'anthropic');
  assert.equal(hit1.name, 'Claude Sonnet 4.5');
  assert.equal(hit1.contextWindow, 200000);
  assert.equal(hit1.maxTokens, 64000);
  assert.equal(hit1.supportsImage, true);

  const hitDated = lookupModelSpecFromCatalog(catalog, 'claude-sonnet-4-5-20250929');
  assert.ok(hitDated);
  assert.equal(hitDated.id, 'claude-sonnet-4-5');

  // 2. Suggestions deduplicate canonical models and rank exact/prefix matches first
  const suggestions = searchModelSuggestionsFromCatalog(catalog, 'claude-sonnet-4.5', { limit: 5 });
  assert.ok(suggestions.length >= 1);
  assert.equal(suggestions[0].id, 'claude-sonnet-4-5');
  assert.equal(suggestions[0].providerId, 'anthropic');

  // 3. `llm-pi-ai` enrichment strictly produces valid `PiAiModelProfile` fields (filtering unknown effort names & empty compat)
  const piAiEnriched = enrichModelEntryWithCatalog(
    { id: 'super-coder-x1', compat: {} },
    { catalog, settingsNs: 'llm-pi-ai', mode: 'settings', overwrite: false },
  );
  assert.equal(piAiEnriched.changed, true);
  assert.equal(piAiEnriched.entry.name, 'Super Coder X1');
  assert.equal(piAiEnriched.entry.contextWindow, 524288);
  assert.equal(piAiEnriched.entry.maxTokens, 98304);
  assert.deepEqual(piAiEnriched.entry.input, ['text', 'image']);
  assert.deepEqual(piAiEnriched.entry.reasoningEfforts, {
    off: null,
    minimal: 'minimal',
    high: 'high',
    xhigh: 'xhigh',
  });
  assert.equal('compat' in piAiEnriched.entry, false, 'empty compat {} must be stripped');
  assert.equal('inputModalities' in piAiEnriched.entry, false, 'llm-pi-ai uses input, not inputModalities');

  // Existing user-set capacities stay intact when overwrite=false, and update when overwrite=true
  const preserved = enrichModelEntryWithCatalog(
    { id: 'super-coder-x1', name: 'My Coder', contextWindow: 65536, maxTokens: 8192, input: ['text'] },
    { catalog, settingsNs: 'llm-pi-ai', mode: 'settings', overwrite: false },
  );
  assert.equal(preserved.entry.name, 'My Coder');
  assert.equal(preserved.entry.contextWindow, 65536);
  assert.equal(preserved.entry.maxTokens, 8192);
  assert.deepEqual(preserved.entry.input, ['text']);

  const overwritten = enrichModelEntryWithCatalog(
    { id: 'super-coder-x1', name: 'My Coder', contextWindow: 65536, maxTokens: 8192, input: ['text'] },
    { catalog, settingsNs: 'llm-pi-ai', mode: 'settings', overwrite: true },
  );
  assert.equal(overwritten.entry.name, 'Super Coder X1');
  assert.equal(overwritten.entry.contextWindow, 524288);
  assert.equal(overwritten.entry.maxTokens, 98304);
  assert.deepEqual(overwritten.entry.input, ['text', 'image']);

  // 4. `llm-deepseek` enrichment uses `inputModalities` and NEVER emits `reasoningEfforts` or `input`
  const dsEnriched = enrichModelEntryWithCatalog(
    { id: 'deepseek-reasoner', description: 'custom desc' },
    { catalog, settingsNs: 'llm-deepseek', mode: 'settings', overwrite: false },
  );
  assert.equal(dsEnriched.changed, true);
  assert.equal(dsEnriched.entry.name, 'DeepSeek R1');
  assert.equal(dsEnriched.entry.contextWindow, 131072);
  assert.equal(dsEnriched.entry.maxTokens, 65536);
  assert.deepEqual(dsEnriched.entry.inputModalities, ['text']);
  assert.equal(dsEnriched.entry.description, 'custom desc');
  assert.equal('reasoningEfforts' in dsEnriched.entry, false);
  assert.equal('input' in dsEnriched.entry, false);
});

test('models-dev disk cache persistence and zero-network offline fallback', async () => {
  resetModelsDevCatalogForTest();
  const tempHome = mkdtempSync(join(tmpdir(), 'gbridge-models-dev-'));
  try {
    let fetchCount = 0;
    const cat1 = await ensureModelsDevCatalog({
      forceRefresh: true,
      dshHome: tempHome,
      fetcher: async () => {
        fetchCount += 1;
        return {
          ok: true,
          status: 200,
          json: async () => SAMPLE_MODELS_DEV_JSON,
        };
      },
    });
    assert.equal(fetchCount, 1);
    assert.equal(cat1.source, 'models.dev');
    const cacheFile = join(tempHome, MODELS_DEV_CACHE_FILENAME);
    assert.equal(existsSync(cacheFile), true);

    // Cold reload from disk cache without hitting network
    resetModelsDevCatalogForTest();
    const cat2 = await ensureModelsDevCatalog({
      dshHome: tempHome,
      fetcher: async () => {
        throw new Error('offline network failure');
      },
    });
    assert.equal(cat2.source, 'disk-cache');
    const customHit = lookupModelSpecFromCatalog(cat2, 'super-coder-x1');
    assert.ok(customHit);
    assert.equal(customHit.contextWindow, 524288);

    // Completely empty home + offline network still resolves mainstream models via builtin fallback
    resetModelsDevCatalogForTest();
    const emptyHome = mkdtempSync(join(tmpdir(), 'gbridge-models-empty-'));
    try {
      const cat3 = await ensureModelsDevCatalog({
        dshHome: emptyHome,
        fetcher: async () => {
          throw new Error('air-gapped');
        },
      });
      assert.equal(cat3.source, 'builtin-fallback');
      const fbHit = lookupModelSpecFromCatalog(cat3, 'gemini-2.5-pro');
      assert.ok(fbHit);
      assert.equal(fbHit.contextWindow, 1048576);
      assert.equal(fbHit.supportsImage, true);
    } finally {
      rmSync(emptyHome, { recursive: true, force: true });
    }
  } finally {
    resetModelsDevCatalogForTest();
    rmSync(tempHome, { recursive: true, force: true });
  }
});

test('POST /gbridge/v1/providers/discover and /models/autocomplete enrich bare models and mutate DSH settings cleanly', async () => {
  seedModelsDevCatalogForTest(SAMPLE_MODELS_DEV_JSON);

  const settingsStore = {
    'llm-pi-ai': {
      ns: 'llm-pi-ai',
      revision: 3,
      user: {
        providers: {
          myrelay: {
            displayName: 'My Relay',
            baseURL: 'https://relay.example/v1',
            api: 'openai-completions',
            models: [
              { id: 'claude-sonnet-4-5' },
              { id: 'deepseek-reasoner', name: 'deepseek-reasoner' },
            ],
          },
          openai: {
            apiKeyEnv: 'OPENAI_API_KEY',
          },
        },
      },
      value: {
        providers: {
          myrelay: {
            displayName: 'My Relay',
            baseURL: 'https://relay.example/v1',
            api: 'openai-completions',
            models: [
              { id: 'claude-sonnet-4-5', input: [], compat: {} },
              { id: 'deepseek-reasoner', name: 'deepseek-reasoner', input: [], compat: {} },
            ],
          },
          openai: {
            apiKeyEnv: 'OPENAI_API_KEY',
            models: [],
          },
        },
      },
    },
  };

  const mutateCalls = [];
  let simulateConflictOnce = true;

  const mockGateway = {
    has(ep) {
      return ['llm/discoverModels', 'settings/describe', 'settings/mutate'].includes(ep);
    },
    async call(ep, args) {
      if (ep === 'llm/discoverModels') {
        // Upstream `/v1/models` returns bare IDs without capacities or modalities
        return [
          { id: 'claude-sonnet-4-5', name: 'claude-sonnet-4-5' },
          { id: 'super-coder-x1' },
        ];
      }
      if (ep === 'settings/describe') {
        return { namespaces: Object.values(settingsStore) };
      }
      if (ep === 'settings/mutate') {
        if (simulateConflictOnce && args.expectedRevision !== undefined) {
          simulateConflictOnce = false;
          const err = new Error('section changed since it was read');
          err.status = 409;
          throw err;
        }
        mutateCalls.push(args);
        const nsObj = settingsStore[args.ns];
        for (const op of args.ops) {
          if (op.op === 'set' && op.path[0] === 'providers' && op.path[2] === 'models') {
            const route = op.path[1];
            nsObj.user.providers[route].models = op.value;
            nsObj.value.providers[route].models = op.value;
            nsObj.revision += 1;
          }
        }
        return { revision: nsObj.revision };
      }
      throw new Error(`unexpected gateway call: ${ep}`);
    },
  };

  const mockCtx = {
    get(key) {
      if (key === 'connection') return { admit: () => ({ peer: { id: 'test-peer' } }) };
      return null;
    },
    logger: { info() {}, warn() {}, error() {} },
  };
  const core = createGbridgeCore(mockCtx, { gateway: mockGateway, logger: mockCtx.logger });
  const srv = createServer((req, res) => core.handleHttp(req, res, { mode: 'webServer' }));
  await new Promise((resolve) => srv.listen(0, '127.0.0.1', resolve));

  try {
    const base = `http://127.0.0.1:${srv.address().port}/gbridge/v1`;

    // 1. POST /providers/discover automatically enriches bare `/v1/models` results
    const discRes = await fetch(`${base}/providers/discover`, {
      method: 'POST',
      headers: { 'content-type': 'application/json' },
      body: JSON.stringify({
        settingsNs: 'llm-pi-ai',
        request: { baseURL: 'https://relay.example/v1', api: 'openai-completions' },
      }),
    });
    assert.equal(discRes.status, 200);
    const discJson = await discRes.json();
    assert.equal(discJson.models.length, 2);
    assert.deepEqual(discJson.models[0], {
      id: 'claude-sonnet-4-5',
      name: 'Claude Sonnet 4.5',
      contextWindow: 200000,
      maxTokens: 64000,
      inputModalities: ['text', 'image'],
    });
    assert.deepEqual(discJson.models[1], {
      id: 'super-coder-x1',
      name: 'Super Coder X1',
      contextWindow: 524288,
      maxTokens: 98304,
      inputModalities: ['text', 'image'],
    });

    // 2. GET /models/autocomplete query + inspectProviders
    const queryRes = await fetch(`${base}/models/autocomplete?q=super-coder`);
    assert.equal(queryRes.status, 200);
    const queryJson = await queryRes.json();
    assert.equal(queryJson.match.id, 'super-coder-x1');
    assert.equal(queryJson.suggestions[0].contextWindow, 524288);

    const inspectRes = await fetch(`${base}/models/autocomplete?inspectProviders=1`);
    assert.equal(inspectRes.status, 200);
    const inspectJson = await inspectRes.json();
    const relayReport = inspectJson.providers.find((p) => p.provider === 'myrelay');
    assert.ok(relayReport);
    assert.equal(relayReport.enrichableCount, 2);

    // 3. Built-in catalog provider without explicit `models` array preserves inheritance when addModelIds is empty
    const builtinApplyRes = await fetch(`${base}/models/autocomplete`, {
      method: 'POST',
      headers: { 'content-type': 'application/json' },
      body: JSON.stringify({
        action: 'applyProvider',
        settingsNs: 'llm-pi-ai',
        provider: 'openai',
      }),
    });
    assert.equal(builtinApplyRes.status, 200);
    const builtinApplyJson = await builtinApplyRes.json();
    assert.equal(builtinApplyJson.inheritsBuiltinCatalog, true);
    assert.equal(builtinApplyJson.mutated, false);
    assert.equal(mutateCalls.length, 0);

    // 4. applyProvider enriches existing models + adds requested model with conflict-retry recovery
    const applyRes = await fetch(`${base}/models/autocomplete`, {
      method: 'POST',
      headers: { 'content-type': 'application/json' },
      body: JSON.stringify({
        action: 'applyProvider',
        settingsNs: 'llm-pi-ai',
        provider: 'myrelay',
        addModelIds: ['super-coder-x1'],
      }),
    });
    assert.equal(applyRes.status, 200);
    const applyJson = await applyRes.json();
    assert.equal(applyJson.mutated, true);
    assert.equal(applyJson.addedCount, 1);
    assert.equal(applyJson.updatedCount, 3);
    assert.equal(applyJson.totalModels, 3);
    assert.equal(mutateCalls.length, 1);

    const savedModels = settingsStore['llm-pi-ai'].user.providers.myrelay.models;
    assert.equal(savedModels.length, 3);
    assert.equal(savedModels[0].name, 'Claude Sonnet 4.5');
    assert.equal(savedModels[0].contextWindow, 200000);
    assert.deepEqual(savedModels[0].input, ['text', 'image']);
    assert.deepEqual(savedModels[0].reasoningEfforts, {
      off: null,
      low: 'low',
      medium: 'medium',
      high: 'high',
    });
    assert.equal(savedModels[2].id, 'super-coder-x1');
    assert.equal(savedModels[2].maxTokens, 98304);
  } finally {
    resetModelsDevCatalogForTest();
    core.dispose();
    await new Promise((resolve) => srv.close(resolve));
  }
});

test('apply(ctx) wraps ctx.llm.discoverModels reversibly and registers /api/gbridge/models-dev on connection.fetch', async () => {
  seedModelsDevCatalogForTest(SAMPLE_MODELS_DEV_JSON);

  const effectDisposers = [];
  const registeredFetchRoutes = new Map();
  const originalDiscover = async (_ns, _req) => [{ id: 'claude-sonnet-4-5' }];
  const mockLlm = {
    discoverModels: originalDiscover,
  };
  const mockConnection = {
    fetch: {
      register(spec) {
        registeredFetchRoutes.set(spec.path, spec);
        return () => registeredFetchRoutes.delete(spec.path);
      },
    },
  };

  let providedGbridge = null;
  const mockCtx = {
    logger: { info() {}, warn() {}, error() {} },
    llm: mockLlm,
    connection: mockConnection,
    get(key) {
      if (key === 'llm') return mockLlm;
      if (key === 'connection') return mockConnection;
      return null;
    },
    provide(name, svc) {
      if (name === 'gbridge') providedGbridge = svc;
    },
    effect(fn) {
      const cleanup = fn();
      if (typeof cleanup === 'function') effectDisposers.push(cleanup);
    },
    inject(deps, cb) {
      if (deps.includes('llm') || deps.includes('connection')) {
        cb(mockCtx);
      }
    },
  };

  apply(mockCtx, { lanEnabled: false, mdns: false });

  try {
    // 1. ctx.llm.discoverModels is transparently wrapped and enriches bare models for DSH Web/Desktop
    assert.notEqual(mockLlm.discoverModels, originalDiscover);
    const enriched = await mockLlm.discoverModels('llm-pi-ai', { baseURL: 'https://relay.example/v1' });
    assert.equal(enriched.length, 1);
    assert.equal(enriched[0].name, 'Claude Sonnet 4.5');
    assert.equal(enriched[0].contextWindow, 200000);
    assert.equal(enriched[0].maxTokens, 64000);
    assert.deepEqual(enriched[0].inputModalities, ['text', 'image']);

    // 2. `/api/gbridge/models-dev` is registered on `connection.fetch` and answers GET & POST
    const route = registeredFetchRoutes.get(MODELS_DEV_API_PATH);
    assert.ok(route, 'expected /api/gbridge/models-dev to be registered on connection.fetch');
    const getResp = await route.fetch(new Request(`http://gbridge.local${MODELS_DEV_API_PATH}?q=deepseek-reasoner`));
    assert.equal(getResp.status, 200);
    const getJson = await getResp.json();
    assert.equal(getJson.match.name, 'DeepSeek R1');
    assert.equal(getJson.match.maxTokens, 65536);

    const postResp = await route.fetch(
      new Request(`http://gbridge.local${MODELS_DEV_API_PATH}`, {
        method: 'POST',
        headers: { 'content-type': 'application/json' },
        body: JSON.stringify({
          action: 'enrich',
          settingsNs: 'llm-pi-ai',
          models: [{ id: 'super-coder-x1' }],
        }),
      }),
    );
    assert.equal(postResp.status, 200);
    const postJson = await postResp.json();
    assert.equal(postJson.updatedCount, 1);
    assert.equal(postJson.models[0].contextWindow, 524288);

    // 3. Cordis `gbridge` service exposes `lookupModelSpec` & `autoCompleteModels`
    assert.ok(providedGbridge);
    const spec = await providedGbridge.lookupModelSpec('claude-sonnet-4-5');
    assert.equal(spec.contextWindow, 200000);
  } finally {
    resetModelsDevCatalogForTest();
    while (effectDisposers.length > 0) {
      const dispose = effectDisposers.pop();
      dispose();
    }
  }

  // Original `llm.discoverModels` and `connection.fetch` registration are cleanly restored on dispose
  assert.equal(mockLlm.discoverModels, originalDiscover);
  assert.equal(registeredFetchRoutes.has(MODELS_DEV_API_PATH), false);
});

test('lib/client.js registers settings.models.provider-card and settings.models.footer and renders cleanly', () => {
  const src = readFileSync(join(PKG_DIR, 'lib/client.js'), 'utf8');
  let loadedEntry = null;
  const sandbox = {
    window: {
      __ModuleLoader__: {
        load(entry) { loadedEntry = entry; },
      },
    },
    globalThis: {},
    navigator: { language: 'zh-CN' },
    document: { documentElement: { lang: 'zh-CN' }, baseURI: 'http://127.0.0.1:3080/' },
    URL,
    URLSearchParams,
    setTimeout,
    clearTimeout,
    setInterval,
    clearInterval,
  };
  vm.runInNewContext(src, sandbox);
  assert.ok(loadedEntry && loadedEntry.id === 'dsh-gbridge');

  const fakeReact = {
    createElement: (type, props, ...children) => ({ type, props, children }),
    useState: (init) => [typeof init === 'function' ? init() : init, () => {}],
    useEffect: () => {},
    useCallback: (fn) => fn,
  };
  const mod = loadedEntry.factory((id) => {
    if (id === 'react') return fakeReact;
    throw new Error(`unexpected require(${id})`);
  });

  const registered = [];
  const fakeCtx = {
    slots: {
      inject(_slotName, fn) { fn(); },
      register(opts, comp) {
        registered.push({ opts, comp });
        return () => {};
      },
    },
  };
  mod.apply(fakeCtx);

  const piAiCard = registered.find(
    (r) => r.opts.name === 'settings.models.provider-card' && r.opts.key === 'llm-pi-ai',
  );
  const deepseekCard = registered.find(
    (r) => r.opts.name === 'settings.models.provider-card' && r.opts.key === 'llm-deepseek',
  );
  const footerSlot = registered.find((r) => r.opts.name === 'settings.models.footer');

  assert.ok(piAiCard && typeof piAiCard.comp === 'function', 'must register provider-card for llm-pi-ai');
  assert.ok(deepseekCard && typeof deepseekCard.comp === 'function', 'must register provider-card for llm-deepseek');
  assert.ok(footerSlot && typeof footerSlot.comp === 'function', 'must register settings.models.footer');

  // Dormant unconfigured catalog rows & deepseek-account return null (zero visual noise)
  assert.equal(
    piAiCard.comp({
      provider: { provider: 'openai', displayName: 'OpenAI', settingsNs: 'llm-pi-ai', settingsPath: ['providers', 'openai'], active: false },
      configured: false,
      keyConfigured: false,
    }),
    null,
  );
  assert.equal(
    deepseekCard.comp({
      provider: { provider: 'deepseek-account', displayName: 'DeepSeek Account', settingsNs: 'llm-deepseek', settingsPath: [], active: true },
      configured: true,
      keyConfigured: true,
    }),
    null,
  );

  // Configured provider card renders valid React element tree
  const renderedCard = piAiCard.comp({
    provider: {
      provider: 'myrelay',
      displayName: 'My Relay',
      settingsNs: 'llm-pi-ai',
      settingsPath: ['providers', 'myrelay'],
      active: true,
      declared: true,
    },
    configured: true,
    keyConfigured: true,
  });
  assert.ok(renderedCard && renderedCard.type === 'div');

  const renderedFooter = footerSlot.comp({});
  assert.ok(renderedFooter && renderedFooter.type === 'div');

  // Standalone `/gbridge/ui` dashboard HTML also includes the 1-click models.dev auto-complete card
  const html = renderPairingDashboardHtml({ hostName: 'Mac', endpoints: [] });
  assert.ok(html.includes('autocomplete-models-btn'));
  assert.ok(html.includes('models.dev'));
});
