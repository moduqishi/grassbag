import test from 'node:test';
import assert from 'node:assert/strict';
import { createServer as createHttpServer, request as httpRequest } from 'node:http';
import { Duplex, PassThrough } from 'node:stream';

import {
  buildUpstreamWebHeaders,
  proxyHttpToLocalWebServer,
  proxyUpgradeToLocalWebServer,
} from '../lib/index.js';

function listenServer(server, host = '127.0.0.1', port = 0) {
  return new Promise((resolve, reject) => {
    server.once('error', reject);
    server.listen(port, host, () => {
      server.removeListener('error', reject);
      const addr = server.address();
      resolve(typeof addr === 'object' && addr ? addr.port : 0);
    });
  });
}

function closeServer(server) {
  return new Promise((resolve) => {
    try {
      server.closeAllConnections?.();
    } catch {
      // ignore
    }
    try {
      server.close(() => resolve());
    } catch {
      resolve();
    }
  });
}

function httpGet(port, path) {
  return new Promise((resolve, reject) => {
    const req = httpRequest({ host: '127.0.0.1', port, path }, (res) => {
      const chunks = [];
      res.on('data', (c) => chunks.push(c));
      res.on('end', () => {
        resolve({
          statusCode: res.statusCode,
          headers: res.headers,
          body: Buffer.concat(chunks).toString('utf8'),
        });
      });
    });
    req.on('error', reject);
    req.end();
  });
}

async function runRejectedUpgrade(req) {
  let connectCalled = false;
  const entry = { upstreamCookies: new Map(), proxiedSockets: new Set() };
  const client = new PassThrough();
  const chunks = [];
  client.on('data', (c) => chunks.push(c));
  const ended = new Promise((r) => {
    client.once('finish', r);
    client.once('close', r);
  });

  await proxyUpgradeToLocalWebServer(
    req,
    client,
    Buffer.alloc(0),
    entry,
    { connection: {} },
    { port: 43210 },
    {
      connectTimeoutMs: 500,
      connectImpl: () => {
        connectCalled = true;
        throw new Error('connectImpl must not be called for rejected upgrade');
      },
    },
  );
  await ended;
  return {
    connectCalled,
    response: Buffer.concat(chunks).toString('utf8'),
    trackedSockets: entry.proxiedSockets.size,
  };
}

test('buildUpstreamWebHeaders strips hop-by-hop, forged forwarding headers, invalid RFC 7230 names, and control characters', () => {
  const req = {
    headers: {
      host: '192.168.1.50:3081',
      authorization: 'Bearer secret',
      'proxy-authorization': 'Basic Zm9vOmJhcg==',
      'proxy-authenticate': 'Basic',
      connection: 'keep-alive, X-Hop-Secret',
      'keep-alive': 'timeout=5',
      'x-hop-secret': 'must-drop',
      te: 'trailers',
      trailers: 'x-checksum',
      'transfer-encoding': 'chunked',
      upgrade: 'websocket',
      'x-forwarded-for': '127.0.0.1',
      'X-Forwarded-Host': 'evil.example',
      'x-forwarded-proto': 'https',
      'x-forwarded-port': '443',
      'x-real-ip': '10.0.0.1',
      forwarded: 'for=127.0.0.1;proto=https',
      via: '1.1 evil-proxy',
      'bad header': 'space-in-name',
      'x-crlf\r\nname': 'injected',
      'x-nul\0name': 'nul',
      'x-evil-crlf': 'ok\r\nX-Injected: 1',
      'x-evil-lf': 'ok\nX-Injected: 1',
      'x-evil-nul': 'ok\0bad',
      'x-mixed-array': ['safe-1', 'bad\r\nline', 'safe-2', 'nul\0val'],
      referer: 'http://192.168.1.50:3081/chat\r\nX-Injected: 1',
      cookie: 'theme=dark; bad=a\r\nb; gbridge-lan-auth-3081=lan; dsh-auth=forged',
      'x-safe': 'preserved',
    },
  };

  const out = buildUpstreamWebHeaders(req, { port: 4321 }, 'dsh-auth=trusted');

  assert.equal(out.host, '127.0.0.1:4321');
  assert.equal(out['x-safe'], 'preserved');
  assert.deepEqual(out['x-mixed-array'], ['safe-1', 'safe-2']);
  assert.equal(out.cookie, 'theme=dark; dsh-auth=trusted');

  for (const stripped of [
    'authorization',
    'proxy-authorization',
    'proxy-authenticate',
    'connection',
    'keep-alive',
    'x-hop-secret',
    'te',
    'trailers',
    'transfer-encoding',
    'upgrade',
    'x-forwarded-for',
    'x-forwarded-host',
    'X-Forwarded-Host',
    'x-forwarded-proto',
    'x-forwarded-port',
    'x-real-ip',
    'forwarded',
    'via',
    'bad header',
    'x-crlf\r\nname',
    'x-nul\0name',
    'x-evil-crlf',
    'x-evil-lf',
    'x-evil-nul',
    'referer',
  ]) {
    assert.equal(out[stripped], undefined, `header ${JSON.stringify(stripped)} must be stripped`);
  }

  // Tainted upstreamCookie with CRLF/NUL must also be rejected.
  const taintedCookieOut = buildUpstreamWebHeaders(
    { headers: { host: '192.168.1.50:3081' } },
    { port: 4321 },
    'dsh-auth=abc\r\nX-Injected: 1',
  );
  assert.equal(taintedCookieOut.cookie, undefined);

  // allowUpgrade preserves valid Upgrade + normalized Connection: Upgrade while still stripping smuggling/forwarding headers.
  const upgradeOut = buildUpstreamWebHeaders(
    {
      headers: {
        host: '192.168.1.50:3081',
        connection: 'Upgrade, X-Hop-Drop',
        upgrade: 'websocket',
        'x-hop-drop': 'nope',
        'transfer-encoding': 'chunked',
        'x-forwarded-for': '127.0.0.1',
        'sec-websocket-key': 'dGhlIHNhbXBsZSBub25jZQ==',
        'sec-websocket-version': '13',
      },
    },
    { port: 4321 },
    '',
    { allowUpgrade: true },
  );
  assert.equal(upgradeOut.upgrade, 'websocket');
  assert.equal(upgradeOut.connection, 'Upgrade');
  assert.equal(upgradeOut['sec-websocket-key'], 'dGhlIHNhbXBsZSBub25jZQ==');
  assert.equal(upgradeOut['x-hop-drop'], undefined);
  assert.equal(upgradeOut['transfer-encoding'], undefined);
  assert.equal(upgradeOut['x-forwarded-for'], undefined);
});

test('proxyUpgradeToLocalWebServer enforces non-empty Host and same-origin http/https Origin', async () => {
  // 1) Missing Host (even with Origin present) must NOT silently skip Origin check -> 400
  for (const badHostHeaders of [
    { origin: 'http://127.0.0.1:3081', upgrade: 'websocket' },
    { host: '', origin: 'http://127.0.0.1:3081', upgrade: 'websocket' },
    { host: '   ', upgrade: 'websocket' },
    { host: '127.0.0.1:3081\r\nX-Evil: 1', upgrade: 'websocket' },
    { host: 'user@127.0.0.1:3081', upgrade: 'websocket' },
    { host: '127.0.0.1:3081/path', upgrade: 'websocket' },
  ]) {
    const res = await runRejectedUpgrade({
      method: 'GET',
      url: '/ws',
      httpVersion: '1.1',
      headers: badHostHeaders,
    });
    assert.equal(res.connectCalled, false);
    assert.match(res.response, /^HTTP\/1\.1 400 Bad Request\r\n/);
    assert.equal(res.trackedSockets, 0);
  }

  // 2) Invalid / non-http(s) / cross-origin Origin -> 403
  for (const badOrigin of [
    'javascript://127.0.0.1:3081',
    'file://127.0.0.1:3081',
    'ftp://127.0.0.1:3081',
    'ws://127.0.0.1:3081',
    'null',
    '',
    'http://evil.example:3081',
    'http://127.0.0.1:9999',
    'http://127.0.0.1:3081\r\nX-Evil: 1',
    'http://user@127.0.0.1:3081',
    'http://127.0.0.1:3081/extra',
  ]) {
    const res = await runRejectedUpgrade({
      method: 'GET',
      url: '/ws',
      httpVersion: '1.1',
      headers: { host: '127.0.0.1:3081', origin: badOrigin, upgrade: 'websocket' },
    });
    assert.equal(res.connectCalled, false, `Origin ${JSON.stringify(badOrigin)} must be rejected before connect`);
    assert.match(res.response, /^HTTP\/1\.1 403 Forbidden\r\n/);
    assert.equal(res.trackedSockets, 0);
  }

  // 3) Valid same-origin https:// Origin with matching Host succeeds and writes clean HTTP/1.1 Upgrade
  const upstreamReceived = [];
  const fakeUpstream = new Duplex({
    read() {},
    write(chunk, _enc, cb) {
      upstreamReceived.push(Buffer.from(chunk));
      cb();
    },
  });
  const clientSocket = new Duplex({
    read() {},
    write(_chunk, _enc, cb) {
      cb();
    },
  });
  const entry = { upstreamCookies: new Map(), proxiedSockets: new Set() };

  await proxyUpgradeToLocalWebServer(
    {
      method: 'GET',
      url: '/ws?room=1',
      httpVersion: '1.1',
      headers: {
        host: '192.168.1.10:3081',
        origin: 'https://192.168.1.10:3081',
        connection: 'Upgrade',
        upgrade: 'websocket',
        'x-forwarded-for': '127.0.0.1',
        'x-injected': 'foo\r\nEvil: bar',
      },
    },
    clientSocket,
    Buffer.alloc(0),
    entry,
    { connection: {} },
    { port: 43210 },
    {
      connectTimeoutMs: 500,
      connectImpl: () => {
        queueMicrotask(() => fakeUpstream.emit('connect'));
        return fakeUpstream;
      },
    },
  );
  await new Promise((r) => setTimeout(r, 20));
  const rawReq = Buffer.concat(upstreamReceived).toString('utf8');
  assert.match(rawReq, /^GET \/ws\?room=1 HTTP\/1\.1\r\n/);
  assert.match(rawReq, /\r\nhost: 127\.0\.0\.1:43210\r\n/);
  assert.match(rawReq, /\r\norigin: http:\/\/127\.0\.0\.1:43210\r\n/);
  assert.match(rawReq, /\r\nupgrade: websocket\r\n/);
  assert.match(rawReq, /\r\nconnection: Upgrade\r\n/);
  assert.equal(rawReq.includes('x-forwarded-for'), false);
  assert.equal(rawReq.includes('Evil: bar'), false);

  clientSocket.destroy();
  fakeUpstream.destroy();
});

test('proxyUpgradeToLocalWebServer rejects smuggled method, url, and httpVersion with 400 before connecting', async () => {
  const invalidCases = [
    // Bad method
    { method: '', url: '/ws', httpVersion: '1.1' },
    { method: 'GET /admin', url: '/ws', httpVersion: '1.1' },
    { method: 'GET\r\nX-Evil: 1', url: '/ws', httpVersion: '1.1' },
    { method: 'GET\0', url: '/ws', httpVersion: '1.1' },
    // Bad url
    { method: 'GET', url: '', httpVersion: '1.1' },
    { method: 'GET', url: 'ws', httpVersion: '1.1' },
    { method: 'GET', url: 'http://evil.com/ws', httpVersion: '1.1' },
    { method: 'GET', url: '//evil.com/ws', httpVersion: '1.1' },
    { method: 'GET', url: '/\\evil.com/ws', httpVersion: '1.1' },
    { method: 'GET', url: '/ws\r\nX-Injected: 1', httpVersion: '1.1' },
    { method: 'GET', url: '/ws\nX-Injected: 1', httpVersion: '1.1' },
    { method: 'GET', url: '/ws\0', httpVersion: '1.1' },
    { method: 'GET', url: '/ws HTTP/1.1', httpVersion: '1.1' },
    // Bad httpVersion
    { method: 'GET', url: '/ws', httpVersion: '1.0' },
    { method: 'GET', url: '/ws', httpVersion: '2.0' },
    { method: 'GET', url: '/ws', httpVersion: '1.1\r\nX-Evil: 1' },
    { method: 'GET', url: '/ws', httpVersion: '' },
  ];

  for (const tc of invalidCases) {
    const res = await runRejectedUpgrade({
      ...tc,
      headers: { host: '127.0.0.1:3081', upgrade: 'websocket' },
    });
    assert.equal(res.connectCalled, false, `invalid upgrade ${JSON.stringify(tc)} must not connect upstream`);
    assert.match(res.response, /^HTTP\/1\.1 400 Bad Request\r\n/, `expected 400 for ${JSON.stringify(tc)}`);
    assert.equal(res.trackedSockets, 0);
  }
});

test('proxyHttpToLocalWebServer strips both gbridge-lan-auth and dsh-auth Set-Cookie and sanitizes Location redirects', async () => {
  let upstreamPort = 0;
  const upstream = createHttpServer((req, res) => {
    if (req.url === '/cookies') {
      res.writeHead(200, {
        'set-cookie': [
          'gbridge-lan-auth=fixed; Path=/; HttpOnly',
          'GBRIDGE-LAN-AUTH-3081=fixed2; Path=/',
          'dsh-auth=upstream-secret; Path=/; HttpOnly',
          'DSH-AUTH-Session=upstream2; Path=/',
          'theme=dark; Path=/',
          'locale=zh-CN; Path=/',
        ],
      });
      res.end('ok');
      return;
    }
    const locationMap = {
      '/redir-127': `http://127.0.0.1:${upstreamPort}/chat?id=1#top`,
      '/redir-localhost': `http://localhost:${upstreamPort}/settings`,
      '/redir-ipv6': `http://[::1]:${upstreamPort}/panel?a=1`,
      '/redir-zero': `http://0.0.0.0:${upstreamPort}/login`,
      '/redir-open-loopback': `http://127.0.0.1:${upstreamPort}//evil.com/phish`,
      '/redir-open-triple': `http://localhost:${upstreamPort}///evil.com/phish`,
      '/redir-proto-rel': '//evil.com/phish',
      '/redir-backslash': '/\\evil.com/phish',
      '/redir-js': 'javascript:alert(1)',
      '/redir-js-mixed': '  JaVaScRiPt:alert(1)',
      '/redir-data': 'data:text/html,<script>alert(1)</script>',
      '/redir-file': 'file:///etc/passwd',
      '/redir-safe-rel': '/dashboard?tab=1',
      '/redir-safe-ext': 'https://example.com/docs',
    };
    if (Object.prototype.hasOwnProperty.call(locationMap, req.url)) {
      res.writeHead(302, { location: locationMap[req.url] });
      res.end();
      return;
    }
    res.writeHead(404);
    res.end('not found');
  });
  upstreamPort = await listenServer(upstream);

  const proxyServer = createHttpServer((req, res) => {
    void proxyHttpToLocalWebServer(
      req,
      res,
      { upstreamCookies: new Map() },
      { connection: {} },
      { port: upstreamPort },
      { upstreamTimeoutMs: 3000 },
    );
  });
  const proxyPort = await listenServer(proxyServer);

  try {
    // 1) Set-Cookie isolation
    const cookieRes = await httpGet(proxyPort, '/cookies');
    assert.equal(cookieRes.statusCode, 200);
    assert.deepEqual(cookieRes.headers['set-cookie'], ['theme=dark; Path=/', 'locale=zh-CN; Path=/']);

    // 2) Loopback / bind host rewrites (127.0.0.1, localhost, ::1, 0.0.0.0)
    assert.equal((await httpGet(proxyPort, '/redir-127')).headers.location, '/chat?id=1#top');
    assert.equal((await httpGet(proxyPort, '/redir-localhost')).headers.location, '/settings');
    assert.equal((await httpGet(proxyPort, '/redir-ipv6')).headers.location, '/panel?a=1');
    assert.equal((await httpGet(proxyPort, '/redir-zero')).headers.location, '/login');

    // 3) Open redirect (rewritten or raw // and /\) blocked
    assert.equal((await httpGet(proxyPort, '/redir-open-loopback')).headers.location, undefined);
    assert.equal((await httpGet(proxyPort, '/redir-open-triple')).headers.location, undefined);
    assert.equal((await httpGet(proxyPort, '/redir-proto-rel')).headers.location, undefined);
    assert.equal((await httpGet(proxyPort, '/redir-backslash')).headers.location, undefined);

    // 4) Dangerous schemes blocked
    assert.equal((await httpGet(proxyPort, '/redir-js')).headers.location, undefined);
    assert.equal((await httpGet(proxyPort, '/redir-js-mixed')).headers.location, undefined);
    assert.equal((await httpGet(proxyPort, '/redir-data')).headers.location, undefined);
    assert.equal((await httpGet(proxyPort, '/redir-file')).headers.location, undefined);

    // 5) Safe relative & https external redirects preserved
    assert.equal((await httpGet(proxyPort, '/redir-safe-rel')).headers.location, '/dashboard?tab=1');
    assert.equal((await httpGet(proxyPort, '/redir-safe-ext')).headers.location, 'https://example.com/docs');
  } finally {
    await closeServer(proxyServer);
    await closeServer(upstream);
  }
});

test('proxyHttpToLocalWebServer strips Location containing control characters (e.g. tab/CR/LF/NUL)', async () => {
  // Raw TCP upstream so we can emit a Location header containing a control character (HTAB)
  // that Node's http.Server.writeHead might otherwise normalize or reject.
  const { createServer: createNetServer } = await import('node:net');
  const rawUpstream = createNetServer((sock) => {
    sock.once('data', () => {
      sock.end(
        'HTTP/1.1 302 Found\r\n' +
        'Location: \tjavascript:alert(1)\r\n' +
        'Content-Length: 0\r\n' +
        'Connection: close\r\n\r\n',
      );
    });
  });
  const rawPort = await listenServer(rawUpstream);

  const proxyServer = createHttpServer((req, res) => {
    void proxyHttpToLocalWebServer(
      req,
      res,
      { upstreamCookies: new Map() },
      { connection: {} },
      { port: rawPort },
      { upstreamTimeoutMs: 3000 },
    );
  });
  const proxyPort = await listenServer(proxyServer);

  try {
    const resp = await httpGet(proxyPort, '/ctrl-location');
    assert.equal(resp.statusCode, 302);
    assert.equal(resp.headers.location, undefined);
  } finally {
    await closeServer(proxyServer);
    await closeServer(rawUpstream);
  }
});
