import test from 'node:test';
import assert from 'node:assert/strict';
import { createHash, randomBytes } from 'node:crypto';
import { PassThrough } from 'node:stream';

import { createGbridgeCore } from '../lib/index.js';
import {
  admitRequest,
  lanCookieNameForPort,
  signLanCookieValue,
  validateSameOriginRequest,
} from '../lib/http-util.js';
import { upgradeWebSocket } from '../lib/ws-server.js';

const WS_GUID = '258EAFA5-E914-47DA-95CA-C5AB0DC85B11';
const VALID_WS_KEY = 'dGhlIHNhbXBsZSBub25jZQ==';
const EXPECTED_WS_ACCEPT = createHash('sha1').update(`${VALID_WS_KEY}${WS_GUID}`).digest('base64');

function makeOwner(controller = new AbortController()) {
  return { id: 'owner-r38', principal: { kind: 'owner' }, signal: controller.signal };
}

function makeFakeSocket() {
  const socket = new PassThrough();
  const chunks = [];
  socket.on('data', (c) => chunks.push(c));
  socket.setNoDelay = () => socket;
  const getOutput = () => Buffer.concat(chunks).toString('utf8');
  return { socket, getOutput };
}

function makeWsHeaders(extra = {}) {
  return {
    host: '127.0.0.1:3081',
    upgrade: 'websocket',
    connection: 'Upgrade',
    'sec-websocket-key': VALID_WS_KEY,
    'sec-websocket-version': '13',
    ...extra,
  };
}

function runHandleUpgrade(core, req, opts) {
  const { socket, getOutput } = makeFakeSocket();
  core.handleUpgrade(req, socket, Buffer.alloc(0), opts);
  const output = getOutput();
  try { socket.destroy(); } catch { /* ignore */ }
  return output;
}

test('validateSameOriginRequest and admitRequest fail closed when Host is missing/invalid or Origin is malformed/non-http(s)', (t) => {
  const prevAllowed = process.env.GB_ALLOWED_ORIGINS;
  delete process.env.GB_ALLOWED_ORIGINS;
  t.after(() => {
    if (prevAllowed === undefined) delete process.env.GB_ALLOWED_ORIGINS;
    else process.env.GB_ALLOWED_ORIGINS = prevAllowed;
  });

  const lanToken = 'r38-lan-token-secret-0123456789';
  const cookie = `${lanCookieNameForPort(3081)}=${signLanCookieValue(lanToken)}`;

  // 1) Origin present but Host missing or malformed -> MUST fail-closed 403 (fixes fail-open gap)
  for (const badHostHeaders of [
    { origin: 'http://127.0.0.1:3081' },
    { origin: 'http://evil.example' },
    { origin: 'http://127.0.0.1:3081', host: '' },
    { origin: 'http://127.0.0.1:3081', host: '   ' },
    { origin: 'http://127.0.0.1:3081', host: '127.0.0.1:3081\r\nX-Evil: 1' },
    { origin: 'http://127.0.0.1:3081', host: 'user@127.0.0.1:3081' },
    { origin: 'http://127.0.0.1:3081', host: '127.0.0.1:3081/path' },
    { origin: 'http://127.0.0.1:3081', host: ['127.0.0.1:3081'] },
  ]) {
    const direct = validateSameOriginRequest({ method: 'GET', headers: badHostHeaders });
    assert.equal(direct.ok, false);
    assert.equal(direct.status, 403);

    const admitted = admitRequest(
      { method: 'GET', headers: { cookie, ...badHostHeaders } },
      { mode: 'lan', bearerToken: lanToken, lanPort: 3081 },
    );
    assert.equal(admitted.ok, false);
    assert.equal(admitted.status, 403);
  }

  // 2) Malformed / control-char / non-http(s) / Origin: null / cross-origin -> 403
  for (const badOrigin of [
    'null',
    '',
    '   ',
    'file://127.0.0.1:3081',
    'javascript://127.0.0.1:3081',
    'ws://127.0.0.1:3081',
    'http://evil.example',
    'http://127.0.0.1:9999',
    'http://127.0.0.1:3081\r\nX-Injected: 1',
    'http://127.0.0.1:3081\0bad',
    'http://user@127.0.0.1:3081',
    'http://127.0.0.1:3081/extra',
    'http://127.0.0.1:3081?q=1',
    ['http://127.0.0.1:3081'],
  ]) {
    const res = admitRequest(
      { method: 'POST', headers: { cookie, host: '127.0.0.1:3081', origin: badOrigin } },
      { mode: 'lan', bearerToken: lanToken, lanPort: 3081 },
    );
    assert.equal(res.ok, false, `Origin ${JSON.stringify(badOrigin)} must be rejected`);
    assert.equal(res.status, 403);
  }

  // 3) Same-host http/https, IPv6, and default port normalization -> allowed
  for (const okHeaders of [
    { host: '127.0.0.1:3081', origin: 'http://127.0.0.1:3081', 'sec-fetch-site': 'same-origin' },
    { host: '[::1]:3081', origin: 'http://[::1]:3081', 'sec-fetch-site': 'same-origin' },
    { host: 'example.com:443', origin: 'https://example.com', 'sec-fetch-site': 'same-origin' },
    { host: 'example.com:80', origin: 'http://example.com', 'sec-fetch-site': 'same-origin' },
  ]) {
    const res = admitRequest(
      { method: 'POST', headers: { cookie, ...okHeaders } },
      { mode: 'lan', bearerToken: lanToken, lanPort: 3081 },
    );
    assert.equal(res.ok, true, `Valid same-origin headers ${JSON.stringify(okHeaders)} must pass`);
  }

  // 4) Explicit GB_ALLOWED_ORIGINS allowlist requires valid Host and allows cross-site fetch metadata; '*' is ignored
  process.env.GB_ALLOWED_ORIGINS = '*, https://console.example.com/';
  const allowedByList = admitRequest(
    {
      method: 'POST',
      headers: {
        cookie,
        host: '127.0.0.1:3081',
        origin: 'https://console.example.com',
        'sec-fetch-site': 'cross-site',
      },
    },
    { mode: 'lan', bearerToken: lanToken, lanPort: 3081 },
  );
  assert.equal(allowedByList.ok, true);

  const allowedOriginMissingHost = admitRequest(
    {
      method: 'POST',
      headers: {
        cookie,
        origin: 'https://console.example.com',
      },
    },
    { mode: 'lan', bearerToken: lanToken, lanPort: 3081 },
  );
  assert.equal(allowedOriginMissingHost.ok, false);
  assert.equal(allowedOriginMissingHost.status, 403);

  const unlistedWithWildcard = admitRequest(
    {
      method: 'POST',
      headers: {
        cookie,
        host: '127.0.0.1:3081',
        origin: 'https://evil.example',
      },
    },
    { mode: 'lan', bearerToken: lanToken, lanPort: 3081 },
  );
  assert.equal(unlistedWithWildcard.ok, false);
  assert.equal(unlistedWithWildcard.status, 403);
});

test('core.handleUpgrade blocks CSWSH on webServer and LAN cookie upgrades while preserving native/Bearer/UDS compatibility', (t) => {
  const prevAllowed = process.env.GB_ALLOWED_ORIGINS;
  delete process.env.GB_ALLOWED_ORIGINS;
  t.after(() => {
    if (prevAllowed === undefined) delete process.env.GB_ALLOWED_ORIGINS;
    else process.env.GB_ALLOWED_ORIGINS = prevAllowed;
  });

  const owner = makeOwner();
  const ctx = {
    get(name) {
      if (name === 'connection') {
        return {
          operator: owner,
          admit: () => ({ peer: owner }),
        };
      }
      return undefined;
    },
  };
  const core = createGbridgeCore(ctx, { logger: { info() {}, warn() {}, error() {}, debug() {} } });
  t.after(() => core.dispose());

  // --- A) webServer mode (DSH 0.3 hostPeer) ---
  for (const evilHeaders of [
    makeWsHeaders({ origin: 'https://evil.example', 'sec-fetch-site': 'cross-site' }),
    makeWsHeaders({ origin: 'http://127.0.0.1:9999', 'sec-fetch-site': 'same-site' }),
    makeWsHeaders({ origin: 'null' }),
    makeWsHeaders({ origin: 'file://127.0.0.1:3081' }),
    makeWsHeaders({ host: undefined, origin: 'http://127.0.0.1:3081' }),
    makeWsHeaders({ 'sec-fetch-site': 'cross-site' }),
    makeWsHeaders({ 'sec-fetch-site': 'same-site' }),
    makeWsHeaders({ 'sec-fetch-site': 'same-site', 'sec-fetch-mode': 'navigate' }),
  ]) {
    const out = runHandleUpgrade(
      core,
      { method: 'GET', url: '/gbridge/v1/stream', headers: evilHeaders },
      { mode: 'webServer', hostPeer: owner },
    );
    assert.match(out, /^HTTP\/1\.1 403 Forbidden\r\n/, `Expected 403 for webServer headers ${JSON.stringify(evilHeaders)}, got: ${out}`);
  }

  // webServer: same-origin browser upgrade succeeds
  const webSameOriginOut = runHandleUpgrade(
    core,
    {
      method: 'GET',
      url: '/gbridge/v1/stream',
      headers: makeWsHeaders({ origin: 'http://127.0.0.1:3081', 'sec-fetch-site': 'same-origin' }),
    },
    { mode: 'webServer', hostPeer: owner },
  );
  assert.match(webSameOriginOut, /^HTTP\/1\.1 101 Switching Protocols\r\n/);
  assert.ok(webSameOriginOut.includes(`Sec-WebSocket-Accept: ${EXPECTED_WS_ACCEPT}\r\n`));

  // webServer: native Flutter/CLI client without Origin or Sec-Fetch-Site succeeds
  const webNativeOut = runHandleUpgrade(
    core,
    { method: 'GET', url: '/gbridge/v1/stream', headers: makeWsHeaders() },
    { mode: 'webServer', hostPeer: owner },
  );
  assert.match(webNativeOut, /^HTTP\/1\.1 101 Switching Protocols\r\n/);

  // webServer: explicit GB_ALLOWED_ORIGINS allowlist succeeds with valid Host
  process.env.GB_ALLOWED_ORIGINS = 'https://proxy.example.com';
  const webAllowlistOut = runHandleUpgrade(
    core,
    {
      method: 'GET',
      url: '/gbridge/v1/stream',
      headers: makeWsHeaders({ origin: 'https://proxy.example.com', 'sec-fetch-site': 'cross-site' }),
    },
    { mode: 'webServer', hostPeer: owner },
  );
  assert.match(webAllowlistOut, /^HTTP\/1\.1 101 Switching Protocols\r\n/);
  delete process.env.GB_ALLOWED_ORIGINS;

  // --- B) webServer mode (DSH 0.2 legacy connection.admit) ---
  const legacyCrossOriginOut = runHandleUpgrade(
    core,
    {
      method: 'GET',
      url: '/gbridge/v1/stream',
      headers: makeWsHeaders({ origin: 'https://evil.example' }),
    },
    { mode: 'webServer' },
  );
  assert.match(legacyCrossOriginOut, /^HTTP\/1\.1 403 Forbidden\r\n/);

  const legacyNativeOut = runHandleUpgrade(
    core,
    { method: 'GET', url: '/gbridge/v1/stream', headers: makeWsHeaders() },
    { mode: 'webServer' },
  );
  assert.match(legacyNativeOut, /^HTTP\/1\.1 101 Switching Protocols\r\n/);

  // --- C) LAN mode (cookie vs Bearer token) ---
  const lanToken = 'r38-lan-ws-token-abcdef0123456789';
  const lanCookie = `${lanCookieNameForPort(3081)}=${signLanCookieValue(lanToken)}`;

  for (const evilLanHeaders of [
    makeWsHeaders({ cookie: lanCookie, origin: 'https://evil.example', 'sec-fetch-site': 'cross-site' }),
    makeWsHeaders({ cookie: lanCookie, origin: 'http://127.0.0.1:9999', 'sec-fetch-site': 'same-site' }),
    makeWsHeaders({ cookie: lanCookie, host: undefined, origin: 'http://127.0.0.1:3081' }),
    makeWsHeaders({ cookie: lanCookie, 'sec-fetch-site': 'same-site', 'sec-fetch-mode': 'navigate' }),
  ]) {
    const out = runHandleUpgrade(
      core,
      { method: 'GET', url: '/gbridge/v1/stream', headers: evilLanHeaders },
      { mode: 'lan', bearerToken: lanToken, lanPort: 3081 },
    );
    assert.match(out, /^HTTP\/1\.1 403 Forbidden\r\n/, `Expected 403 for LAN cookie headers ${JSON.stringify(evilLanHeaders)}`);
  }

  // LAN cookie + same-origin -> 101
  const lanCookieSameOriginOut = runHandleUpgrade(
    core,
    {
      method: 'GET',
      url: '/gbridge/v1/stream',
      headers: makeWsHeaders({ cookie: lanCookie, origin: 'http://127.0.0.1:3081', 'sec-fetch-site': 'same-origin' }),
    },
    { mode: 'lan', bearerToken: lanToken, lanPort: 3081 },
  );
  assert.match(lanCookieSameOriginOut, /^HTTP\/1\.1 101 Switching Protocols\r\n/);

  // LAN Bearer token direct connection -> allowed even with cross-origin headers
  const lanBearerOut = runHandleUpgrade(
    core,
    {
      method: 'GET',
      url: '/gbridge/v1/stream',
      headers: makeWsHeaders({
        authorization: `Bearer ${lanToken}`,
        origin: 'https://cross-origin-client.example',
        'sec-fetch-site': 'cross-site',
      }),
    },
    { mode: 'lan', bearerToken: lanToken, lanPort: 3081 },
  );
  assert.match(lanBearerOut, /^HTTP\/1\.1 101 Switching Protocols\r\n/);

  // --- D) UDS mode -> exempt from browser Origin/Sec-Fetch-Site checks ---
  const udsToken = 'r38-uds-token-9876543210';
  const udsOut = runHandleUpgrade(
    core,
    {
      method: 'GET',
      url: '/gbridge/v1/stream',
      headers: makeWsHeaders({
        authorization: `Bearer ${udsToken}`,
        origin: 'https://anything.example',
        'sec-fetch-site': 'cross-site',
      }),
    },
    { mode: 'uds', bearerToken: udsToken },
  );
  assert.match(udsOut, /^HTTP\/1\.1 101 Switching Protocols\r\n/);
});

test('upgradeWebSocket strictly enforces RFC 6455 GET method, Connection upgrade token, and 16-byte Base64 Sec-WebSocket-Key', () => {
  // 1) Non-GET methods -> 400
  for (const badMethod of ['POST', 'HEAD', 'PUT', 'DELETE', 'get', '', undefined]) {
    const { socket, getOutput } = makeFakeSocket();
    const ws = upgradeWebSocket(
      { method: badMethod, headers: makeWsHeaders() },
      socket,
      Buffer.alloc(0),
    );
    assert.equal(ws, null, `method ${JSON.stringify(badMethod)} must be rejected`);
    assert.match(getOutput(), /^HTTP\/1\.1 400 Bad WebSocket Upgrade\r\n/);
    socket.destroy();
  }

  // 2) Missing or non-upgrade Connection header -> 400
  for (const badConnection of [undefined, '', 'keep-alive', 'close', 'upgraded', 'my-upgrade']) {
    const { socket, getOutput } = makeFakeSocket();
    const ws = upgradeWebSocket(
      { method: 'GET', headers: makeWsHeaders({ connection: badConnection }) },
      socket,
      Buffer.alloc(0),
    );
    assert.equal(ws, null, `Connection ${JSON.stringify(badConnection)} must be rejected`);
    assert.match(getOutput(), /^HTTP\/1\.1 400 Bad WebSocket Upgrade\r\n/);
    socket.destroy();
  }

  // 3) Invalid Sec-WebSocket-Key (must be 16-byte Base64 /^[A-Za-z0-9+/]{22}==$/) -> 400
  for (const badKey of [
    undefined,
    '',
    'short==',
    'not-base64-at-all-1234==',
    'dGhlIHNhbXBsZSBub25jZQA=', // 23 chars + 1 '='
    'dGhlIHNhbXBsZSBub25jZQ===', // extra '='
    'dGhlIHNhbXBsZSBub25jZQ==\r\nX-Injected: 1',
    'dGhlIHNhbXBsZSBub25jZQ\0==',
    ['dGhlIHNhbXBsZSBub25jZQ=='],
  ]) {
    const { socket, getOutput } = makeFakeSocket();
    const ws = upgradeWebSocket(
      { method: 'GET', headers: makeWsHeaders({ 'sec-websocket-key': badKey }) },
      socket,
      Buffer.alloc(0),
    );
    assert.equal(ws, null, `Sec-WebSocket-Key ${JSON.stringify(badKey)} must be rejected`);
    assert.match(getOutput(), /^HTTP\/1\.1 400 Bad WebSocket Upgrade\r\n/);
    socket.destroy();
  }

  // 4) Valid Connection token lists and random 16-byte Base64 keys -> 101 Switching Protocols
  for (const okConnection of ['Upgrade', 'upgrade', 'keep-alive, Upgrade', ['keep-alive', 'Upgrade']]) {
    const key = randomBytes(16).toString('base64');
    const expectedAccept = createHash('sha1').update(`${key}${WS_GUID}`).digest('base64');
    const { socket, getOutput } = makeFakeSocket();
    const ws = upgradeWebSocket(
      {
        method: 'GET',
        headers: makeWsHeaders({ connection: okConnection, 'sec-websocket-key': key }),
      },
      socket,
      Buffer.alloc(0),
    );
    assert.ok(ws, `Connection ${JSON.stringify(okConnection)} must succeed`);
    const out = getOutput();
    assert.match(out, /^HTTP\/1\.1 101 Switching Protocols\r\n/);
    assert.ok(out.includes(`Sec-WebSocket-Accept: ${expectedAccept}\r\n`));
    ws.close();
    socket.destroy();
  }
});
