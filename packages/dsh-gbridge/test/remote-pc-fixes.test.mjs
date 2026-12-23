import test from 'node:test';
import assert from 'node:assert/strict';
import { createServer, request as httpRequest } from 'node:http';
import { Readable } from 'node:stream';
import { mkdtempSync, existsSync, readFileSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';

import { createGbridgeCore, startLanBridgeListener, PREFIX } from '../lib/index.js';
import {
  autoCompleteProviderModelsInSettings,
  inspectProvidersAutoCompleteStatus,
} from '../lib/models-dev.js';

function createMockHttpPair(method, url, body = undefined) {
  const raw = body !== undefined ? Buffer.from(JSON.stringify(body), 'utf8') : Buffer.alloc(0);
  const req = Object.assign(Readable.from(raw.length > 0 ? [raw] : []), {
    method,
    url,
    headers: {
      host: '127.0.0.1:3080',
      authorization: 'Bearer mock-test-token',
      ...(body !== undefined ? { 'content-type': 'application/json', 'content-length': String(raw.length) } : {}),
    },
    socket: { remoteAddress: '127.0.0.1' },
  });
  let statusCode = 200;
  const headers = {};
  const chunks = [];
  const res = {
    writableEnded: false,
    headersSent: false,
    setHeader(k, v) {
      headers[String(k).toLowerCase()] = v;
    },
    writeHead(code, hdrs = {}) {
      statusCode = code;
      this.headersSent = true;
      for (const [k, v] of Object.entries(hdrs)) {
        headers[String(k).toLowerCase()] = v;
      }
    },
    write(chunk) {
      chunks.push(Buffer.isBuffer(chunk) ? chunk : Buffer.from(String(chunk)));
    },
    end(chunk) {
      if (chunk !== undefined) this.write(chunk);
      this.writableEnded = true;
    },
    json() {
      return JSON.parse(Buffer.concat(chunks).toString('utf8'));
    },
    get status() {
      return statusCode;
    },
  };
  return { req, res };
}

test('empty catalog.groups NEVER poisons disk cache or collapses /bootstrap modelsBudgetMs to 20ms', async () => {
  const tempHome = mkdtempSync(join(tmpdir(), 'gb-empty-models-'));
  const prevDshHome = process.env.DSH_HOME;
  process.env.DSH_HOME = tempHome;
  try {
    let catalogReady = false;
    const fakeGateway = {
      peerReady: true,
      listEndpoints: () => ['session/list', 'session/modelCatalog', 'llm/listProviders', 'llm/listConfigurableProviders'],
      has: (ep) => ['session/list', 'session/modelCatalog', 'llm/listProviders', 'llm/listConfigurableProviders'].includes(ep),
      call: async (ep) => {
        if (ep === 'session/list') return [];
        if (ep === 'llm/listProviders') return [{ id: 'openai', displayName: 'OpenAI' }];
        if (ep === 'llm/listConfigurableProviders') return [{ id: 'openai', settingsNs: 'llm-pi-ai' }];
        if (ep === 'session/modelCatalog') {
          if (!catalogReady) {
            return { groups: [], routableProviders: [] };
          }
          // Simulate 90ms desktop catalog aggregation (would have timed out under poisoned 20ms budget!)
          await new Promise((r) => setTimeout(r, 90));
          return {
            groups: [
              {
                id: 'zcode-start-plan',
                name: 'ZCode Start Plan',
                models: [{ id: 'claude-sonnet-4-5', name: 'Claude Sonnet 4.5' }],
              },
            ],
            routableProviders: ['zcode-start-plan'],
            default: { provider: 'zcode-start-plan', model: 'claude-sonnet-4-5' },
          };
        }
        return {};
      },
    };
    const core = createGbridgeCore(
      { logger: { info() {}, warn() {}, error() {}, debug() {} } },
      { gateway: fakeGateway, dshHome: tempHome, token: 'mock-test-token' },
    );
    try {
      // 1. Cold call while plugins are still loading returns empty groups -> must NOT write disk cache!
      const p1 = createMockHttpPair('GET', `${PREFIX}/models`);
      await core.handleHttp(p1.req, p1.res);
      assert.equal(p1.res.status, 200);
      assert.equal(p1.res.json().catalog.groups.length, 0);
      assert.equal(existsSync(join(tempHome, '.gbridge-models-cache.json')), false);

      // 2. Next /bootstrap call after plugins mount gets full 650ms budget (not 20ms!) and returns live models!
      catalogReady = true;
      const p2 = createMockHttpPair('GET', `${PREFIX}/bootstrap`);
      await core.handleHttp(p2.req, p2.res);
      assert.equal(p2.res.status, 200);
      const boot = p2.res.json();
      assert.equal(boot.modelsOk, true);
      assert.notEqual(boot.modelsDeferred, true);
      assert.equal(boot.models.catalog.groups.length, 1);
      assert.equal(boot.models.catalog.groups[0].id, 'zcode-start-plan');
      const cachePath = join(tempHome, '.gbridge-models-cache.json');
      const deadline = Date.now() + 3000;
      let cachedJson = null;
      while (Date.now() < deadline) {
        try {
          const parsed = JSON.parse(readFileSync(cachePath, 'utf8'));
          if (parsed?.catalog?.groups?.[0]?.id === 'zcode-start-plan') {
            cachedJson = parsed;
            break;
          }
        } catch (err) {
          if (err?.code !== 'ENOENT' && !(err instanceof SyntaxError)) throw err;
        }
        await new Promise((r) => setTimeout(r, 15));
      }
      assert.equal(existsSync(cachePath), true);
      assert.equal(cachedJson?.catalog?.groups?.[0]?.id, 'zcode-start-plan');
    } finally {
      core.dispose();
    }
  } finally {
    if (prevDshHome === undefined) delete process.env.DSH_HOME;
    else process.env.DSH_HOME = prevDshHome;
    rmSync(tempHome, { recursive: true, force: true });
  }
});

test('Desktop LAN Bridge (:3081) reverse-proxies loopback Official WebUI and relays /account/completeCallback safely', async () => {
  let oauthCompleted = false;
  const upstreamWeb = createServer((req, res) => {
    const u = new URL(req.url || '/', 'http://127.0.0.1');
    if (u.pathname === '/' && u.searchParams.get('token') === 'dsh-internal-loopback-secret') {
      res.writeHead(302, {
        'set-cookie': 'dsh-auth-local=ok-cookie-1; Path=/; HttpOnly',
        location: '/',
      });
      res.end();
      return;
    }
    const cookie = String(req.headers.cookie || '');
    if (u.pathname === '/oauth/deepseek/callback') {
      oauthCompleted = u.searchParams.get('code') === 'ds_code_777';
      res.writeHead(302, { location: '/' });
      res.end();
      return;
    }
    if (!cookie.includes('dsh-auth-local=ok-cookie-1')) {
      res.writeHead(401, { 'content-type': 'text/plain' });
      res.end('missing upstream dsh cookie');
      return;
    }
    if (u.pathname === '/plugins/events') {
      res.writeHead(200, { 'content-type': 'text/event-stream; charset=utf-8' });
      res.end('data: {"graph":{"clientModules":["dshmarket"]}}\n\n');
      return;
    }
    if (u.pathname === '/' || u.pathname === '/assets/app.js') {
      res.writeHead(200, {
        'content-type': u.pathname.endsWith('.js') ? 'application/javascript' : 'text/html; charset=utf-8',
      });
      res.end(u.pathname.endsWith('.js') ? 'console.log("dsh-webui");' : '<!doctype html><title>DSH Desktop WebUI</title>');
      return;
    }
    res.writeHead(404);
    res.end('not found');
  });

  await new Promise((resolve) => upstreamWeb.listen(0, '127.0.0.1', resolve));
  const upstreamPort = upstreamWeb.address().port;

  const ctx = {
    logger: { info() {}, warn() {}, error() {}, debug() {} },
    get(key) {
      if (key === 'webServer') {
        return { getOrigin: () => `http://127.0.0.1:${upstreamPort}` };
      }
      if (key === 'clientModules') {
        return [{ name: 'dshmarket' }];
      }
      if (key === 'connection') {
        return {
          authenticatedUrl: (base) => `${base.replace(/\/$/, '')}/?token=dsh-internal-loopback-secret`,
        };
      }
      if (key === 'profileContext') {
        return { name: 'desktop' };
      }
      return undefined;
    },
  };
  const fakeGateway = {
    ctx,
    peerReady: true,
    listEndpoints: () => ['account/getState', 'account/startSignIn', 'session/list'],
    has: (ep) => ['account/getState', 'account/startSignIn', 'session/list'].includes(ep),
    call: async (ep, args) => {
      if (ep === 'account/startSignIn') {
        return {
          attempt: {
            id: 'att-1',
            phase: 'pending',
            callbackOrigin: args.callbackOrigin,
            loginSource: args.loginSource,
            authorizeUrl: `https://chat.deepseek.com/oauth?redirect_uri=${encodeURIComponent(`${args.callbackOrigin}/oauth/deepseek/callback`)}`,
          },
        };
      }
      if (ep === 'account/getState') {
        return oauthCompleted ? { status: 'signed-in' } : { status: 'signed-out' };
      }
      return [];
    },
  };

  const core = createGbridgeCore(ctx, { gateway: fakeGateway });
  const lan = startLanBridgeListener(core, {
    host: '127.0.0.1',
    port: 0,
    token: 'lan-secret-token-999',
    logger: ctx.logger,
  });

  try {
    const { port: lanPort } = await lan.ready;
    assert.ok(lanPort > 0);

    // 1. Unauthenticated /plugins/events remains LAN discovery SSE!
    const discoveryRes = await fetch(`http://127.0.0.1:${lanPort}/plugins/events`);
    assert.equal(discoveryRes.status, 200);
    const discoveryText = await discoveryRes.text();
    assert.ok(discoveryText.includes('"hasGbridge":true'));

    // 2. Capabilities & POST /web-ticket succeed on LAN mode when loopback webServer has frontend!
    const capsRes = await fetch(`http://127.0.0.1:${lanPort}${PREFIX}/capabilities`, {
      headers: { authorization: 'Bearer lan-secret-token-999' },
    });
    const caps = await capsRes.json();
    assert.equal(caps.bridgeMode, 'lan');
    assert.equal(caps.domains.webTicket.ok, true);
    assert.ok(typeof caps.host.timeZone === 'string' && caps.host.timeZone.length > 0);

    const ticketRes = await fetch(`http://127.0.0.1:${lanPort}${PREFIX}/web-ticket`, {
      method: 'POST',
      headers: {
        authorization: 'Bearer lan-secret-token-999',
        'content-type': 'application/json',
        host: `127.0.0.1:${lanPort}`,
      },
      body: JSON.stringify({ navKind: 'plugin', navTarget: 'dshmarket' }),
    });
    assert.equal(ticketRes.status, 200);
    const ticket = await ticketRes.json();
    assert.ok(ticket.authenticatedUrl.includes(`127.0.0.1:${lanPort}/?token=lan-secret-token-999`));
    assert.ok(ticket.authenticatedUrl.includes('#gb-nav=plugin:dshmarket'));

    // 3. Exchange LAN launch token -> cookie, then load HTML `/` & `/assets/app.js` & authenticated `/plugins/events`!
    const exch = await fetch(`http://127.0.0.1:${lanPort}/?token=lan-secret-token-999`, {
      redirect: 'manual',
    });
    assert.equal(exch.status, 303);
    const lanCookie = (exch.headers.get('set-cookie') || '').split(';')[0];
    assert.ok(lanCookie.startsWith(`gbridge-lan-auth-${lanPort}=`));

    const htmlRes = await fetch(`http://127.0.0.1:${lanPort}/`, {
      headers: { cookie: lanCookie, accept: 'text/html' },
    });
    assert.equal(htmlRes.status, 200);
    assert.ok((await htmlRes.text()).includes('DSH Desktop WebUI'));

    const jsRes = await fetch(`http://127.0.0.1:${lanPort}/assets/app.js`, {
      headers: { cookie: lanCookie },
    });
    assert.equal(jsRes.status, 200);
    assert.ok((await jsRes.text()).includes('dsh-webui'));

    const authedSseRes = await fetch(`http://127.0.0.1:${lanPort}/plugins/events`, {
      headers: { cookie: lanCookie },
    });
    assert.equal(authedSseRes.status, 200);
    assert.ok((await authedSseRes.text()).includes('dshmarket'));

    // 4. Remote DeepSeek OAuth: startSignIn uses actual ephemeral port & completeCallback relays safely
    const startRes = await fetch(`http://127.0.0.1:${lanPort}${PREFIX}/account/startSignIn`, {
      method: 'POST',
      headers: { authorization: 'Bearer lan-secret-token-999', 'content-type': 'application/json' },
      body: '{}',
    });
    const startJson = await startRes.json();
    assert.equal(startJson.result.attempt.callbackOrigin, `http://127.0.0.1:${upstreamPort}`);
    assert.equal(startJson.result.attempt.loginSource, 'desktop');

    // SSRF guard: wrong port must be rejected with 403!
    const ssrfRes = await fetch(`http://127.0.0.1:${lanPort}${PREFIX}/account/completeCallback`, {
      method: 'POST',
      headers: { authorization: 'Bearer lan-secret-token-999', 'content-type': 'application/json' },
      body: JSON.stringify({ callbackUrl: `http://127.0.0.1:${upstreamPort + 1}/oauth/deepseek/callback?code=evil` }),
    });
    assert.equal(ssrfRes.status, 403);

    // Valid loopback callback completes sign-in!
    const cbRes = await fetch(`http://127.0.0.1:${lanPort}${PREFIX}/account/completeCallback`, {
      method: 'POST',
      headers: { authorization: 'Bearer lan-secret-token-999', 'content-type': 'application/json' },
      body: JSON.stringify({
        callbackUrl: `http://127.0.0.1:${upstreamPort}/oauth/deepseek/callback?code=ds_code_777&state=ok`,
      }),
    });
    assert.equal(cbRes.status, 200);
    const cbJson = await cbRes.json();
    assert.equal(cbJson.ok, true);
    assert.equal(cbJson.account.state.status, 'signed-in');
  } finally {
    await lan.dispose({ immediate: true });
    core.dispose();
    await new Promise((resolve) => upstreamWeb.close(resolve));
  }
});

test('POST /sessions handles Windows drive paths and models-dev supports customProviders', async () => {
  const tempHome = mkdtempSync(join(tmpdir(), 'gb-mdev-custom-'));
  let capturedCreateArgs = null;
  const fakeGateway = {
    peerReady: true,
    listEndpoints: () => ['session/create', 'agentPresets/list'],
    has: (ep) => ep === 'session/create' || ep === 'agentPresets/list',
    call: async (ep, args) => {
      if (ep === 'agentPresets/list') return [{ id: 'standard', name: 'Standard' }];
      if (ep === 'session/create') {
        capturedCreateArgs = args;
        return { sessionId: 'win-sess-1', cwd: 'C:\\Users\\alice\\repo' };
      }
      return {};
    },
  };
  const core = createGbridgeCore(
    { logger: { info() {}, warn() {}, error() {}, debug() {} } },
    { gateway: fakeGateway, token: 'mock-test-token', dshHome: tempHome },
  );
  try {
    const pair = createMockHttpPair('POST', `${PREFIX}/sessions`, {
      workspaceId: 'C:\\Users\\alice\\repo',
      autoCreateWorkspace: false,
    });
    await core.handleHttp(pair.req, pair.res);
    assert.equal(pair.res.status, 201, JSON.stringify(pair.res.json()));
    const reqInner = capturedCreateArgs?.request ?? capturedCreateArgs;
    assert.equal(reqInner.workspaceId, undefined);
    assert.equal(reqInner.cwd, 'C:\\Users\\alice\\repo');
  } finally {
    core.dispose();
  }

  // Also verify models-dev customProviders array auto-completion!
  let mutatedCall = null;
  const settingsNsState = {
    ns: 'llm-pi-ai',
    revision: 3,
    user: {
      customProviders: [
        {
          id: 'my-relay',
          displayName: 'My Relay',
          api: 'openai-completions',
          baseURL: 'https://api.openai.com/v1',
          models: [{ id: 'gpt-4o' }],
        },
      ],
    },
    value: {
      customProviders: [
        {
          id: 'my-relay',
          displayName: 'My Relay',
          api: 'openai-completions',
          baseURL: 'https://api.openai.com/v1',
          models: [{ id: 'gpt-4o' }],
        },
      ],
    },
  };
  const settingsGw = {
    has: (ep) => ep === 'settings/describe' || ep === 'settings/mutate',
    call: async (ep, args) => {
      if (ep === 'settings/describe') return { namespaces: [settingsNsState] };
      if (ep === 'settings/mutate') {
        mutatedCall = args;
        return { ok: true };
      }
      return {};
    },
  };
  const fakeFetcher = async () => ({
    ok: true,
    json: async () => ({
      openai: {
        id: 'openai',
        name: 'OpenAI',
        models: {
          'gpt-4o': {
            id: 'gpt-4o',
            name: 'GPT-4o',
            limit: { context: 128000, output: 16384 },
            modalities: { input: ['text', 'image'], output: ['text'] },
            reasoning: false,
            tool_call: true,
          },
        },
      },
    }),
  });
  try {
    const status = await inspectProvidersAutoCompleteStatus({
      gateway: settingsGw,
      dshHome: tempHome,
      fetcher: fakeFetcher,
    });
    const found = status.providers.find((p) => p.provider === 'my-relay');
    assert.ok(found, 'expected customProviders array route to be inspected');
    assert.deepEqual(found.settingsPath, ['customProviders', '0']);
    assert.equal(found.enrichableCount, 1);

    const applied = await autoCompleteProviderModelsInSettings({
      gateway: settingsGw,
      settingsNs: 'llm-pi-ai',
      provider: 'my-relay',
      dshHome: tempHome,
      fetcher: fakeFetcher,
    });
    assert.equal(applied.mutated, true);
    assert.equal(applied.updatedCount, 1);
    assert.deepEqual(mutatedCall.ops[0].path, ['customProviders']);
    assert.equal(mutatedCall.ops[0].value[0].models[0].contextWindow, 128000);
  } finally {
    rmSync(tempHome, { recursive: true, force: true });
  }
});
