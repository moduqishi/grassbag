import test from 'node:test';
import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import { createServer } from 'node:http';
import { mkdirSync, mkdtempSync, readFileSync, rmSync, symlinkSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { dirname, join } from 'node:path';
import { Readable } from 'node:stream';
import { fileURLToPath } from 'node:url';
import vm from 'node:vm';
import { zstdCompressSync } from 'node:zlib';

import { createGbridgeCore } from '../lib/index.js';
import {
  autoCompleteProviderModelsInSettings,
  enrichModelEntryWithCatalog,
  ensureModelsDevCatalog,
  lookupModelSpecFromCatalog,
  resetModelsDevCatalogForTest,
  seedModelsDevCatalogForTest,
} from '../lib/models-dev.js';
import { StreamHub } from '../lib/stream-hub.js';
import { SessionNormalizer } from '../lib/normalizer.js';
import { InboxSpliceTracker } from '../lib/inbox-queue.js';
import { admitRequest, lanCookieNameForPort, signLanCookieValue } from '../lib/http-util.js';
import { listArchiveFile, readArchiveEntry } from '../lib/archive-inspector.js';
import { decodeConcatenatedZstdAsync, scanZstdFrames } from '../lib/session-image-repair.js';
import { sanitizeDnsLabel } from '../lib/mdns.js';
import { renderQrSvg } from '../lib/qr-svg.js';

const __dirname = dirname(fileURLToPath(import.meta.url));

function makeHttpReq(method, urlPath, { body = null, headers = {} } = {}) {
  const buf = body !== null ? Buffer.from(JSON.stringify(body), 'utf8') : Buffer.alloc(0);
  const req = Readable.from(buf.length > 0 ? [buf] : []);
  req.method = method;
  req.url = urlPath;
  req.headers = {
    host: '127.0.0.1:3080',
    ...(body !== null ? { 'content-type': 'application/json' } : {}),
    ...headers,
  };
  req.socket = { remoteAddress: '127.0.0.1' };
  return req;
}

function makeHttpRes() {
  const headers = {};
  const chunks = [];
  return {
    statusCode: 200,
    headers,
    headersSent: false,
    writableEnded: false,
    setHeader(k, v) {
      headers[String(k).toLowerCase()] = v;
    },
    writeHead(code, hdrs = {}) {
      this.statusCode = code;
      this.headersSent = true;
      for (const [k, v] of Object.entries(hdrs)) {
        headers[String(k).toLowerCase()] = v;
      }
    },
    write(chunk) {
      chunks.push(Buffer.isBuffer(chunk) ? chunk : Buffer.from(String(chunk)));
    },
    end(chunk) {
      if (chunk !== undefined && chunk !== null) {
        chunks.push(Buffer.isBuffer(chunk) ? chunk : Buffer.from(String(chunk)));
      }
      this.writableEnded = true;
      this.rawBody = Buffer.concat(chunks);
      try {
        this.json = this.rawBody.length > 0 ? JSON.parse(this.rawBody.toString('utf8')) : null;
      } catch {
        this.json = null;
      }
    },
  };
}

test('models-dev deterministic lookup prevents false positives, infers baseURL vendor, prunes schemas, and backs off offline', async () => {
  try {
    const catalog = seedModelsDevCatalogForTest({
      openai: {
        id: 'openai',
        name: 'OpenAI',
        models: {
          'gpt-4o': {
            id: 'gpt-4o',
            name: 'GPT-4o',
            modalities: { input: ['text', 'image'], output: ['text'] },
            limit: { context: 128000, output: 16384 },
          },
          'o3': {
            id: 'o3',
            name: 'o3',
            reasoning: true,
            modalities: { input: ['text', 'image'], output: ['text'] },
            limit: { context: 200000, output: 100000 },
          },
        },
      },
      deepseek: {
        id: 'deepseek',
        name: 'DeepSeek',
        models: {
          'deepseek-chat': {
            id: 'deepseek-chat',
            name: 'DeepSeek V3',
            reasoning: false,
            modalities: { input: ['text'], output: ['text'] },
            limit: { context: 128000, output: 8192 },
          },
          'deepseek-r1': {
            id: 'deepseek-r1',
            name: 'DeepSeek R1',
            reasoning: true,
            modalities: { input: ['text'], output: ['text'] },
            limit: { context: 128000, output: 64000 },
          },
        },
      },
      alibaba: {
        id: 'alibaba',
        name: 'Alibaba DashScope',
        models: {
          'qwen-max': {
            id: 'qwen-max',
            name: 'Qwen Max (DashScope)',
            modalities: { input: ['text'], output: ['text'] },
            limit: { context: 131072, output: 8192 },
          },
        },
      },
      openrouter: {
        id: 'openrouter',
        name: 'OpenRouter',
        models: {
          'qwen/qwen-max': {
            id: 'qwen/qwen-max',
            name: 'Qwen Max (OpenRouter)',
            modalities: { input: ['text'], output: ['text'] },
            limit: { context: 65536, output: 8192 },
          },
        },
      },
      zai: {
        id: 'zai',
        name: 'Z.AI',
        models: {
          'glm-4.6': {
            id: 'glm-4.6',
            name: 'GLM-4.6',
            modalities: { input: ['text'], output: ['text'] },
            limit: { context: 200000, output: 128000 },
          },
        },
      },
      meta: {
        id: 'meta',
        name: 'Meta',
        models: {
          'llama-4-scout-17b-16e-instruct': {
            id: 'llama-4-scout-17b-16e-instruct',
            name: 'Llama 4 Scout',
            modalities: { input: ['text', 'image'], output: ['text'] },
            limit: { context: 1048576, output: 16384 },
          },
        },
      },
    });

    // 1. Partial prefixes, distinct major/minor versions, and transcribe/embedding models MUST NOT false-match!
    assert.equal(lookupModelSpecFromCatalog(catalog, 'gp'), null);
    assert.equal(lookupModelSpecFromCatalog(catalog, 'glm-4'), null);
    assert.equal(lookupModelSpecFromCatalog(catalog, 'gpt-4o-transcribe'), null);
    assert.equal(lookupModelSpecFromCatalog(catalog, 'gpt-4o-tts'), null);
    assert.equal(lookupModelSpecFromCatalog(catalog, 'gpt-4o-realtime-preview'), null);

    // 2. Date-stamped & vendor-path release IDs match deterministically
    assert.equal(lookupModelSpecFromCatalog(catalog, 'deepseek-r1-0528')?.id, 'deepseek-r1');
    assert.equal(lookupModelSpecFromCatalog(catalog, 'meta-llama/llama-4-scout-17b-16e')?.id, 'llama-4-scout-17b-16e-instruct');

    // 3. baseURL hostname hints disambiguate DashScope vs OpenRouter
    const dashHit = lookupModelSpecFromCatalog(catalog, 'qwen-max', {
      baseURL: 'https://dashscope.aliyuncs.com/compatible-mode/v1',
    });
    assert.equal(dashHit?.providerId, 'alibaba');
    assert.equal(dashHit?.contextWindow, 131072);

    const orHit = lookupModelSpecFromCatalog(catalog, 'qwen-max', {
      baseURL: 'https://openrouter.ai/api/v1',
    });
    assert.equal(orHit?.providerId, 'openrouter');
    assert.equal(orHit?.contextWindow, 65536);

    // 4. llm-deepseek overwrite=true downgrades stale image budget, while llm-pi-ai prunes nested compat & stale reasoningEfforts
    const dsEnriched = enrichModelEntryWithCatalog(
      {
        id: 'deepseek-chat',
        inputModalities: ['text', 'image'],
        imagePixelBudget: 2048 * 2048,
        imageMaxBytes: 10 * 1024 * 1024,
      },
      { catalog, settingsNs: 'llm-deepseek', overwrite: true },
    );
    assert.deepEqual(dsEnriched.entry.inputModalities, ['text']);
    assert.equal(dsEnriched.entry.imagePixelBudget, undefined);
    assert.equal(dsEnriched.entry.imageMaxBytes, undefined);

    const piEnriched = enrichModelEntryWithCatalog(
      {
        id: 'deepseek-chat',
        reasoning: true,
        reasoningEfforts: ['low', 'high'],
        compat: { chatTemplateKwargs: {}, nestedEmpty: { inner: {} } },
      },
      { catalog, settingsNs: 'llm-pi-ai', overwrite: true },
    );
    assert.equal(piEnriched.entry.reasoning, undefined);
    assert.equal(piEnriched.entry.reasoningEfforts, undefined);
    assert.equal(piEnriched.entry.compat, undefined);

    // 5. llm-pi-ai `modelOverrides` enrichment strips forbidden `id` field per PiAiModelOverride schema
    let mutatedOps = null;
    const mockGateway = {
      has: (ep) => ep === 'settings/read' || ep === 'settings/mutate',
      call: async (ep, args) => {
        if (ep === 'settings/read') {
          return {
            revision: 3,
            value: {
              providers: {
                openai: {
                  apiKeyEnv: 'OPENAI_API_KEY',
                  modelOverrides: {
                    'o3': {},
                  },
                },
              },
            },
          };
        }
        if (ep === 'settings/mutate') {
          mutatedOps = args.ops;
          return { revision: 4 };
        }
        return null;
      },
    };
    const applied = await autoCompleteProviderModelsInSettings({
      gateway: mockGateway,
      settingsNs: 'llm-pi-ai',
      provider: 'openai',
    });
    assert.equal(applied.mutated, true);
    assert.equal(applied.updatedCount, 1);
    const overrideOp = mutatedOps.find((op) => op.path.join('.') === 'providers.openai.modelOverrides');
    assert.ok(overrideOp, 'must mutate modelOverrides in place without clobbering built-in catalog');
    assert.equal(overrideOp.value.o3.id, undefined, 'PiAiModelOverride must not carry an id property');
    assert.equal(overrideOp.value.o3.reasoning, undefined, 'PiAiModelOverride uses reasoningEfforts, not reasoning');
    assert.equal(overrideOp.value.o3.reasoningEfforts?.high, 'high');
    assert.equal(overrideOp.value.o3.contextWindow, 200000);

    // 6. Offline negative-cache backoff prevents repeated slow network fetches for 2 minutes
    const tmpHome = mkdtempSync(join(tmpdir(), 'gb-models-backoff-'));
    try {
      resetModelsDevCatalogForTest();
      let fetchCalls = 0;
      seedModelsDevCatalogForTest(null, {
        fetcher: async () => {
          fetchCalls += 1;
          throw new Error('ENETUNREACH');
        },
      });
      const fb1 = await ensureModelsDevCatalog({ dshHome: tmpHome, maxWaitMs: 500 });
      assert.equal(fb1.source, 'builtin-fallback');
      assert.equal(fetchCalls, 1);

      const t0 = Date.now();
      const fb2 = await ensureModelsDevCatalog({ dshHome: tmpHome, maxWaitMs: 500 });
      const elapsed = Date.now() - t0;
      assert.equal(fb2.source, 'builtin-fallback');
      assert.equal(fetchCalls, 1, 'must skip network fetch during negative-cache backoff window');
      assert.ok(elapsed < 50, `expected <50ms negative-cache fast return, took ${elapsed}ms`);
    } finally {
      rmSync(tmpHome, { recursive: true, force: true });
    }
  } finally {
    resetModelsDevCatalogForTest();
  }
});

test('StreamHub purgeSession null-slot safety, channelGapSeq resume watermark, Normalizer live durationMs, and InboxSpliceTracker steer retention', async () => {
  const gateway = {
    ready: true,
    peerReady: true,
    has: () => false,
    listEndpoints: () => [],
    countEndpoints: () => 0,
    resolvePeer: () => ({ id: 'p1' }),
    openRemoteEvents: () => null,
  };
  const normalizer = new SessionNormalizer();
  const hub = new StreamHub({ bootId: 'boot-test-1', gateway, normalizer });

  try {
    // 1. Publish events across two sessions, purge session A, then verify hello replay & ring wraparound never throw on null slots!
    const anchorFrame = hub.publish('host', 'host.ready', {});
    hub.publish('session:s-drop', 'session.event', { kind: 'turn_start' });
    const keptFrame = hub.publish('session:s-keep', 'session.event', { kind: 'turn_start' });
    hub.publish('session:s-drop', 'session.event', { kind: 'text_delta', text: 'secret' });
    hub.purgeSession('s-drop');

    const sentFrames = [];
    const clientWs = {
      readyState: 1,
      bufferedAmount: 0,
      handlers: {},
      on(ev, fn) { this.handlers[ev] = fn; },
      sendJson(obj) { sentFrames.push(obj); },
      sendText(raw) { sentFrames.push(JSON.parse(raw)); },
      close() { this.readyState = 3; },
    };
    hub.attachClient(clientWs, { mode: 'uds' });
    await clientWs.handlers.message(JSON.stringify({
      op: 'hello',
      v: 1,
      lastBootId: 'boot-test-1',
      resumeFromSeq: anchorFrame.seq,
      channels: ['session:s-keep'],
    }));
    const welcome = sentFrames.find((f) => f.op === 'welcome');
    assert.ok(welcome);
    assert.equal(welcome.resumed, true);
    assert.equal(sentFrames.some((f) => f.seq === keptFrame.seq), true);

    // Push >2005 frames to force ring buffer wraparound past the nulled slots without throwing TypeError
    for (let i = 0; i < 2005; i++) {
      hub.publish('host', 'ping.tick', { i });
    }

    // 2. channelGapSeq forces `resumed: false` for a lagging client even AFTER a second client re-subscribes to the channel!
    const fBeforeGap = hub.publish('session:s-gap', 'session.event', { step: 1 });
    // Simulate upstream stream teardown while client 1 goes offline, followed by client 2 re-subscribing
    hub._recordChannelGap('session:s-gap');
    const client2Ws = {
      readyState: 1,
      bufferedAmount: 0,
      handlers: {},
      on(ev, fn) { this.handlers[ev] = fn; },
      sendJson() {},
      sendText() {},
      close() {},
    };
    hub.attachClient(client2Ws, { mode: 'uds' });
    await client2Ws.handlers.message(JSON.stringify({
      op: 'hello',
      v: 1,
      channels: ['session:s-gap'],
    }));
    // Notice `tornDownChannels` had `session:s-gap` cleared when client 2 subscribed,
    // yet client 1 resuming from `fBeforeGap.seq` MUST STILL get `resumed: false` via `channelGapSeq`!
    const client1Frames = [];
    const client1ReconnectWs = {
      readyState: 1,
      bufferedAmount: 0,
      handlers: {},
      on(ev, fn) { this.handlers[ev] = fn; },
      sendJson(obj) { client1Frames.push(obj); },
      sendText(raw) { client1Frames.push(JSON.parse(raw)); },
      close() {},
    };
    hub.attachClient(client1ReconnectWs, { mode: 'uds' });
    await client1ReconnectWs.handlers.message(JSON.stringify({
      op: 'hello',
      v: 1,
      lastBootId: 'boot-test-1',
      resumeFromSeq: fBeforeGap.seq,
      channels: ['session:s-gap'],
    }));
    const reconnectWelcome = client1Frames.find((f) => f.op === 'welcome');
    assert.equal(reconnectWelcome.resumed, false, 'channelGapSeq must prevent silent event loss across re-subscription');

    // 3. Live incremental SessionNormalizer retains subagentSessionId and computes durationMs on tool/result
    const startTurns = normalizer.normalizeEvents(
      'sess-live',
      [
        {
          seq: 10,
          timestamp: 1000,
          type: 'tool/call',
          data: { callId: 'c-sub', name: 'subagent', args: { prompt: 'audit' }, subagentSessionId: 'child-99' },
        },
      ],
      { incremental: true, activeTurnId: 'turn-live' },
    );
    assert.equal(startTurns[0].steps[0].subagentSessionId, 'child-99');

    const endTurns = normalizer.normalizeEvents(
      'sess-live',
      [
        {
          seq: 11,
          timestamp: 1450,
          type: 'tool/result',
          data: { callId: 'c-sub', name: 'subagent', output: 'done' },
        },
      ],
      { incremental: true, activeTurnId: 'turn-live' },
    );
    assert.equal(endTurns[0].steps[0].subagentSessionId, 'child-99');
    assert.equal(endTurns[0].steps[0].durationMs, 450);

    // 4. InboxSpliceTracker retains claimed user steer IDs even after non-user system notices traverse next-step
    const tracker = new InboxSpliceTracker();
    tracker.applyEvent({
      type: 'agent/inbox/spliced',
      data: {
        target: 'next-step',
        start: 0,
        removedCount: 0,
        inserted: [{ id: 'steer-user-1', source: 'user', message: { role: 'user', content: [{ type: 'text', text: 'steer' }] } }],
      },
    });
    // User steer gets claimed while a non-user system notice enters next-step
    tracker.applyEvent({
      type: 'agent/inbox/spliced',
      data: {
        target: 'next-step',
        start: 0,
        removedCount: 1,
        inserted: [{ id: 'sys-notice-2', source: 'system', message: { role: 'user', content: [{ type: 'text', text: 'budget warning' }] } }],
      },
    });
    // System notice drains too
    tracker.applyEvent({
      type: 'agent/inbox/spliced',
      data: {
        target: 'next-step',
        start: 0,
        removedCount: 1,
        inserted: [],
      },
    });
    assert.equal(tracker.isClaimedNextStep('steer-user-1'), true);
    assert.equal(tracker.isClaimedNextStep('sys-notice-2'), false);
  } finally {
    hub.dispose();
  }
});

test('security guards: /providers/discover baseUrl alias, /web-ticket forged Host, /plugins/detail-file symlink escape, /git/push remote flags, checkpoint index safety, and Sec-Fetch-Site CSRF', async (t) => {
  const sandbox = mkdtempSync(join(tmpdir(), 'gb-sec-hardening-'));
  t.after(() => rmSync(sandbox, { recursive: true, force: true }));

  // Set up fake node_modules bundle + outside secret file + symlink inside bundle
  const profileDir = join(sandbox, 'profile');
  const bundleDir = join(profileDir, 'node_modules', 'demo-plugin');
  const siblingBundleDir = join(profileDir, 'node_modules', 'demo-plugin-secret');
  mkdirSync(bundleDir, { recursive: true });
  mkdirSync(siblingBundleDir, { recursive: true });
  writeFileSync(join(bundleDir, 'package.json'), JSON.stringify({ name: 'demo-plugin', version: '1.0.0' }));
  writeFileSync(join(bundleDir, 'README.md'), '# Demo\n');
  writeFileSync(join(bundleDir, 'safe.png'), Buffer.from([0x89, 0x50, 0x4e, 0x47]));
  const outsideSecret = join(siblingBundleDir, 'secret.txt');
  writeFileSync(outsideSecret, 'TOP_SECRET_TOKEN');
  symlinkSync(outsideSecret, join(bundleDir, 'leak-link.txt'));

  // Set up real git repo for git/push validation & checkpoint restore index safety
  const repoDir = join(sandbox, 'repo');
  mkdirSync(repoDir, { recursive: true });
  execFileSync('git', ['init'], { cwd: repoDir });
  execFileSync('git', ['config', 'user.name', 'Test'], { cwd: repoDir });
  execFileSync('git', ['config', 'user.email', 'test@local'], { cwd: repoDir });
  writeFileSync(join(repoDir, 'app.txt'), 'v1\n');
  execFileSync('git', ['add', 'app.txt'], { cwd: repoDir });
  execFileSync('git', ['commit', '-m', 'init'], { cwd: repoDir });

  let discoverCalled = false;
  const gateway = {
    ready: true,
    peerReady: true,
    resolvePeer: () => ({ id: 'peer-sec' }),
    listEndpoints: () => ['settings/describe', 'llm/discoverModels'],
    countEndpoints: () => 2,
    openRemoteEvents: () => null,
    has: (ep) => ep === 'settings/describe' || ep === 'llm/discoverModels',
    call: async (ep) => {
      if (ep === 'settings/describe') {
        return {
          namespaces: [
            {
              ns: 'llm-pi-ai',
              value: {
                providers: {
                  corp: {
                    baseURL: 'https://llm.corp.internal/v1',
                    apiKeyEnv: 'CORP_SECRET_KEY',
                  },
                },
              },
            },
          ],
        };
      }
      if (ep === 'llm/discoverModels') {
        discoverCalled = true;
        return [];
      }
      return null;
    },
  };

  const ctx = {
    get(key) {
      if (key === 'profileContext') return { name: 'web', dir: profileDir };
      if (key === 'webServer') return { host: '127.0.0.1', port: 13080, getOrigin: () => 'http://127.0.0.1:13080' };
      if (key === 'connection') {
        return {
          allowsRemoteAuthorities: false,
          admit: () => ({ peer: { id: 'peer-sec' } }),
          authenticatedUrl: (base) => `${base}/?token=dsh-master-token`,
        };
      }
      if (key === 'credentials') {
        return { resolve: async () => 'sk-corp-live-secret' };
      }
      if (key === 'workspaceRegistry') {
        return { list: () => [{ id: 'ws-repo', path: repoDir, title: 'repo', sessionIds: [] }] };
      }
      return undefined;
    },
  };

  const core = createGbridgeCore(ctx, { gateway, dshHome: join(sandbox, 'dsh-home') });
  t.after(() => core.dispose());

  // 1. POST /providers/discover rejects `request.baseUrl` / `request.apiBase` credential exfiltration to evil host
  for (const field of ['baseUrl', 'apiBase']) {
    const res = makeHttpRes();
    await core.handleHttp(
      makeHttpReq('POST', '/gbridge/v1/providers/discover', {
        body: {
          settingsNs: 'llm-pi-ai',
          apiKeyEnv: 'CORP_SECRET_KEY',
          request: { [field]: 'https://evil.attacker.example/v1', api: 'openai-completions' },
        },
      }),
      res,
    );
    assert.equal(res.statusCode, 403, `must reject smuggled request.${field} with 403`);
    assert.equal(discoverCalled, false);
  }

  // 2. POST /web-ticket rejects forged `Host: evil.attacker.example` when !allowsRemoteAuthorities
  const ticketRes = makeHttpRes();
  await core.handleHttp(
    makeHttpReq('POST', '/gbridge/v1/web-ticket', {
      body: {},
      headers: { host: 'evil.attacker.example:8443' },
    }),
    ticketRes,
  );
  assert.equal(ticketRes.statusCode, 200);
  assert.equal(ticketRes.json.authenticatedUrl, 'http://127.0.0.1:13080/?token=dsh-master-token');

  // 3. GET /plugins/detail-file allows in-bundle files and blocks symlink escapes + `document=..`
  const okDetailRes = makeHttpRes();
  await core.handleHttp(
    makeHttpReq('GET', '/gbridge/v1/plugins/detail-file?bundle=demo-plugin&path=safe.png'),
    okDetailRes,
  );
  assert.equal(okDetailRes.statusCode, 200);

  const symlinkDetailRes = makeHttpRes();
  await core.handleHttp(
    makeHttpReq('GET', '/gbridge/v1/plugins/detail-file?bundle=demo-plugin&path=leak-link.txt'),
    symlinkDetailRes,
  );
  assert.equal(symlinkDetailRes.statusCode, 404, 'must reject symlink pointing outside bundle directory');

  const docTraversalRes = makeHttpRes();
  await core.handleHttp(
    makeHttpReq('GET', '/gbridge/v1/plugins/detail-file?bundle=demo-plugin&document=../demo-plugin-secret/README.md&path=secret.txt'),
    docTraversalRes,
  );
  assert.equal(docTraversalRes.statusCode, 400, 'must reject .. in document parameter');

  // 4. POST /workspaces/:id/git/push blocks `--receive-pack` flag injection and arbitrary URLs
  for (const badRemote of ['--receive-pack=touch /tmp/pwn', '-u', 'https://evil.example/repo.git', 'ext::sh -c pwn']) {
    const pushRes = makeHttpRes();
    await core.handleHttp(
      makeHttpReq('POST', '/gbridge/v1/workspaces/ws-repo/git/push', {
        body: { remote: badRemote },
      }),
      pushRes,
    );
    assert.equal(pushRes.statusCode, 400);
    assert.equal(pushRes.json?.error?.code, 'gbridge/invalid_git_remote');
  }

  // 5. Shadow checkpoint restore materializes working tree WITHOUT wiping user's staged `.git/index`!
  writeFileSync(join(repoDir, 'app.txt'), 'v2-checkpoint\n');
  const ckptCreateRes = makeHttpRes();
  await core.handleHttp(
    makeHttpReq('POST', '/gbridge/v1/workspaces/ws-repo/checkpoints', { body: { label: 'snap-v2' } }),
    ckptCreateRes,
  );
  assert.equal(ckptCreateRes.statusCode, 201);
  const ckptId = ckptCreateRes.json.checkpoint.id;

  // Stage a change in `.git/index`, then modify working tree to v3, then restore `snap-v2`
  writeFileSync(join(repoDir, 'staged.txt'), 'keep-staged-in-index\n');
  execFileSync('git', ['add', 'staged.txt'], { cwd: repoDir });
  writeFileSync(join(repoDir, 'app.txt'), 'v3-broken\n');

  const ckptRestoreRes = makeHttpRes();
  await core.handleHttp(
    makeHttpReq('POST', '/gbridge/v1/workspaces/ws-repo/checkpoints/restore', {
      body: { id: ckptId, skipAutoBackup: true },
    }),
    ckptRestoreRes,
  );
  assert.equal(ckptRestoreRes.statusCode, 200);
  assert.equal(readFileSync(join(repoDir, 'app.txt'), 'utf8'), 'v2-checkpoint\n');
  const cachedIndexFiles = execFileSync('git', ['diff', '--cached', '--name-only'], { cwd: repoDir, encoding: 'utf8' });
  assert.ok(cachedIndexFiles.includes('staged.txt'), 'live .git/index staged entries must not be wiped by checkpoint restore');

  // 6. Sec-Fetch-Site: same-site cross-port cookie CSRF is rejected, while duplicate cookies resolve valid token
  const lanToken = 'lan-secret-token-xyz-987654';
  const validCookie = `${lanCookieNameForPort(3081)}=${signLanCookieValue(lanToken)}`;
  const sameSiteCsrf = admitRequest(
    {
      method: 'POST',
      headers: {
        cookie: validCookie,
        'sec-fetch-site': 'same-site',
      },
      socket: { remoteAddress: '192.168.1.25' },
    },
    { mode: 'lan', bearerToken: lanToken, lanPort: 3081 },
  );
  assert.equal(sameSiteCsrf.ok, false);
  assert.equal(sameSiteCsrf.status, 403);

  const dupCookieAuth = admitRequest(
    {
      method: 'GET',
      headers: {
        cookie: `${lanCookieNameForPort(3081)}=stale.bad; ${validCookie}`,
        'sec-fetch-site': 'same-origin',
      },
      socket: { remoteAddress: '192.168.1.25' },
    },
    { mode: 'lan', bearerToken: lanToken, lanPort: 3081 },
  );
  assert.equal(dupCookieAuth.ok, true);
});

test('archive-inspector bounds, Zstd skippable frames, mDNS CJK label truncation, QR XML escaping, hot-reload dispose, and client/locale contracts', async (t) => {
  const dir = mkdtempSync(join(tmpdir(), 'gb-misc-hardening-'));
  t.after(() => rmSync(dir, { recursive: true, force: true }));

  // 1. Spoofed STORED ZIP entry claiming uncompressedSize=4 but compressedSize=2MB is blocked with 413 before allocation
  const spoofZipPath = join(dir, 'spoof.zip');
  const nameBuf = Buffer.from('bomb.bin', 'utf8');
  const localHdr = Buffer.alloc(30);
  localHdr.writeUInt32LE(0x04034b50, 0);
  localHdr.writeUInt16LE(0, 8); // method 0 = STORED
  localHdr.writeUInt32LE(2 * 1024 * 1024, 18);
  localHdr.writeUInt32LE(4, 22);
  localHdr.writeUInt16LE(nameBuf.length, 26);
  const cdHdr = Buffer.alloc(46);
  cdHdr.writeUInt32LE(0x02014b50, 0);
  cdHdr.writeUInt16LE(0, 10); // method 0 = STORED
  cdHdr.writeUInt32LE(2 * 1024 * 1024, 20); // compressedSize = 2MB
  cdHdr.writeUInt32LE(4, 24); // spoofed uncompressedSize = 4B
  cdHdr.writeUInt16LE(nameBuf.length, 28);
  cdHdr.writeUInt32LE(0, 42);
  const cdOffset = localHdr.length + nameBuf.length + 16;
  const eocd = Buffer.alloc(22);
  eocd.writeUInt32LE(0x06054b50, 0);
  eocd.writeUInt16LE(1, 8);
  eocd.writeUInt16LE(1, 10);
  eocd.writeUInt32LE(cdHdr.length + nameBuf.length, 12);
  eocd.writeUInt32LE(cdOffset, 16);
  writeFileSync(spoofZipPath, Buffer.concat([localHdr, nameBuf, Buffer.alloc(16), cdHdr, nameBuf, eocd]));

  await assert.rejects(
    () => readArchiveEntry(spoofZipPath, 'bomb.bin', { maxBytes: 1024 }),
    (err) => err?.status === 413,
  );

  // 2. Oversized TAR GNU LongLink (`L`) metadata block (>64KB) rejects cleanly with 413
  const badTarPath = join(dir, 'longlink.tar');
  const tarHdr = Buffer.alloc(512, 0);
  tarHdr.write('././@LongLink', 0, 'ascii');
  tarHdr.write((128 * 1024).toString(8).padStart(11, '0') + '\0', 124, 'ascii'); // 128KB > 64KB cap
  tarHdr[156] = 'L'.charCodeAt(0);
  writeFileSync(badTarPath, Buffer.concat([tarHdr, Buffer.alloc(1024, 0)]));
  await assert.rejects(
    () => listArchiveFile(badTarPath),
    (err) => err?.status === 413,
  );

  // 3. RFC 8878 Zstd skippable metadata frames (`0x184D2A50`) are skipped cleanly by scanZstdFrames & decodeConcatenatedZstdAsync
  const skipPayload = Buffer.from('gbridge-meta', 'utf8');
  const skipFrame = Buffer.alloc(8 + skipPayload.length);
  skipFrame.writeUInt32LE(0x184D2A50, 0);
  skipFrame.writeUInt32LE(skipPayload.length, 4);
  skipPayload.copy(skipFrame, 8);
  const dataFrame1 = zstdCompressSync(Buffer.from('{"seq":1}\n', 'utf8'));
  const dataFrame2 = zstdCompressSync(Buffer.from('{"seq":2}\n', 'utf8'));
  const combinedZstd = Buffer.concat([skipFrame, dataFrame1, skipFrame, dataFrame2]);
  assert.equal(scanZstdFrames(combinedZstd).frames.length, 2);
  assert.equal(await decodeConcatenatedZstdAsync(combinedZstd), '{"seq":1}\n{"seq":2}\n');

  // 4. mDNS sanitizeDnsLabel strips trailing `.local` and never produces invalid UTF-8 replacement characters
  assert.equal(sanitizeDnsLabel('StudioMac.local'), 'StudioMac');
  const truncatedCjk = sanitizeDnsLabel('这是一台名字非常非常非常非常非常非常长的苹果电脑工作站.local', 'DSH', 42);
  assert.ok(Buffer.byteLength(truncatedCjk, 'utf8') <= 42);
  assert.equal(truncatedCjk.includes('\uFFFD'), false);

  // 5. QR SVG escapes dark/light attributes against XML injection
  const svg = renderQrSvg('https://grassbag.local', { dark: '#000" onload="alert(1)', light: '<script>' });
  assert.equal(svg.includes('onload="alert(1)"'), false);
  assert.equal(svg.includes('<script>'), false);
  assert.ok(svg.includes('&quot;'));

  // 6. EphemeralSessionManager hot-reload dispose releases _runtimeDeps & cleanupHooks without shredding active session
  const gateway = {
    ready: true,
    peerReady: true,
    has: () => false,
    listEndpoints: () => [],
    countEndpoints: () => 0,
    resolvePeer: () => ({ id: 'p1' }),
    openRemoteEvents: () => null,
  };
  const core1 = createGbridgeCore({}, {
    gateway,
    dshHome: join(dir, 'dsh-ephem'),
    ephemeralRootDir: join(dir, 'ephem-root'),
  });
  const alloc = core1.ephemeralSessions.allocateScratchDir();
  core1.ephemeralSessions.registerSession('ephem-hot-1', alloc);
  core1.dispose({ preserveActiveEphemeral: true });
  assert.equal(core1.ephemeralSessions._runtimeDeps, null);
  assert.equal(core1.ephemeralSessions.cleanupHooks.length, 0);

  const core2 = createGbridgeCore({}, {
    gateway,
    dshHome: join(dir, 'dsh-ephem'),
    ephemeralRootDir: join(dir, 'ephem-root'),
  });
  assert.equal(core2.ephemeralSessions.isEphemeralSession('ephem-hot-1'), true);
  core2.dispose();

  // 7. Locale files include `meta.title` + `meta.description`, and client.js injects dark-theme CSS + scrollable MainPairingPage
  const zhJson = JSON.parse(readFileSync(join(__dirname, '..', 'locale', 'zh.json'), 'utf8'));
  const enJson = JSON.parse(readFileSync(join(__dirname, '..', 'locale', 'en.json'), 'utf8'));
  assert.ok(zhJson.meta?.title && zhJson.meta?.description);
  assert.ok(enJson.meta?.title && enJson.meta?.description);

  const clientSrc = readFileSync(join(__dirname, '..', 'lib', 'client.js'), 'utf8');
  assert.ok(clientSrc.includes('body[data-ds-dark-theme]'));
  assert.ok(clientSrc.includes('--dsh-frame-top-clearance'));
  assert.ok(clientSrc.includes('StandaloneModelsCalibrateCard'));
  assert.ok(clientSrc.includes('createPortal'));

  // Execute client.js in a VM sandbox to verify clean slot registration and render tree
  let loadedSpec = null;
  const fakeStyleNodes = [];
  const fakeWin = {
    location: { hash: '' },
    addEventListener() {},
    removeEventListener() {},
    matchMedia: () => ({ matches: true }),
    __ModuleLoader__: {
      load(spec) { loadedSpec = spec; },
    },
  };
  const fakeDoc = {
    hidden: false,
    documentElement: { lang: 'zh-CN', dataset: {}, getAttribute: () => null },
    body: {
      dataset: { dsDarkTheme: '1' },
      hasAttribute: (k) => k === 'data-ds-dark-theme',
      getAttribute: (k) => (k === 'data-ds-dark-theme' ? '1' : null),
    },
    head: {
      appendChild(node) { fakeStyleNodes.push(node); },
    },
    getElementById: () => null,
    createElement: (tag) => ({ tagName: tag, id: '', textContent: '', remove() {} }),
    addEventListener() {},
    removeEventListener() {},
  };
  vm.runInNewContext(clientSrc, {
    window: fakeWin,
    document: fakeDoc,
    navigator: { language: 'zh-CN' },
    setTimeout: () => 0,
    clearTimeout: () => {},
    setInterval: () => 0,
    clearInterval: () => {},
    console,
  });
  assert.ok(loadedSpec);
  const reactStub = {
    createElement: (type, props, ...children) => ({ type, props: props || {}, children }),
    useState: (init) => [typeof init === 'function' ? init() : init, () => {}],
    useEffect: () => {},
    useRef: (init) => ({ current: init }),
    useCallback: (fn) => fn,
  };
  const slots = [];
  const cleanups = [];
  const mod = loadedSpec.factory((dep) => {
    if (dep === 'react') return reactStub;
    if (dep === 'react-dom') return { createPortal: (node) => node };
    return null;
  });
  mod.apply({
    slots: {
      inject(_name, fn) { fn(); },
      register(spec, component) { slots.push({ ...spec, component: component || spec.render }); },
    },
    effect(fn) {
      const cleanup = fn();
      if (typeof cleanup === 'function') cleanups.push(cleanup);
    },
  });
  assert.equal(fakeStyleNodes.length, 1, 'must inject dark/light scoped CSS via ctx.effect');
  const mainSlot = slots.find((s) => s.name === 'main');
  assert.ok(mainSlot);
  const mainTree = mainSlot.component({});
  assert.equal(mainTree.props.style.height, '100%');
  assert.equal(mainTree.props.style.overflowY, 'auto');
  assert.ok(String(mainTree.props.style.padding).includes('--dsh-frame-top-clearance'));
  for (const fn of cleanups) fn();
});
