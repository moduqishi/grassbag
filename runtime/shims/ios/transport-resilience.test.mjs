import assert from 'node:assert/strict';
import { execFile, execFileSync } from 'node:child_process';
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import http from 'node:http';
import https from 'node:https';
import net from 'node:net';
import { tmpdir } from 'node:os';
import { dirname, join } from 'node:path';
import { test } from 'node:test';
import tls from 'node:tls';
import { fileURLToPath } from 'node:url';
import { promisify } from 'node:util';
import {
  classifyTransportError,
  ensureNoProxyHasLoopback,
  isPermanentTlsError,
  isPreConnectOrPreTlsError,
  normalizeProxyUrl,
  purgeIdleNodeHttpAgents,
  redactProxyForLog,
  resetTransportPools,
  sanitizeProcessProxyEnv,
} from './transport-resilience.mjs';
import { handleWorkerControlMessage } from './ios-engine-worker.mjs';
import { createSupervisorServer } from './ios-node-supervisor.mjs';

const execFileAsync = promisify(execFile);
const __dirname = dirname(fileURLToPath(import.meta.url));
const ANDROID_SHIM_PATH = join(__dirname, '..', 'android-shim.mjs');
const IOS_SHIM_PATH = join(__dirname, 'ios-shim.mjs');

function generateLoopbackTestCertPair(dir, cn = '127.0.0.1') {
  const keyPath = join(dir, `${cn}-key.pem`);
  const certPath = join(dir, `${cn}-cert.pem`);
  const cfgPath = join(dir, `${cn}-openssl.cnf`);
  writeFileSync(
    cfgPath,
    [
      '[req]',
      'distinguished_name = dn',
      'x509_extensions = v3_ext',
      'prompt = no',
      '[dn]',
      `CN = ${cn}`,
      '[v3_ext]',
      'basicConstraints = critical,CA:TRUE',
      'keyUsage = critical,digitalSignature,keyEncipherment,keyCertSign',
      'extendedKeyUsage = serverAuth',
      'subjectAltName = IP:127.0.0.1,DNS:localhost',
    ].join('\n'),
  );
  execFileSync(
    'openssl',
    [
      'req',
      '-x509',
      '-newkey',
      'rsa:2048',
      '-nodes',
      '-sha256',
      '-days',
      '1',
      '-keyout',
      keyPath,
      '-out',
      certPath,
      '-config',
      cfgPath,
    ],
    { stdio: 'pipe' },
  );
  return {
    keyPath,
    certPath,
    key: readFileSync(keyPath),
    cert: readFileSync(certPath),
  };
}

/**
 * Starts a raw TCP server that intercepts TLS connections:
 * - For the first `failBeforeTlsCount` connections, aborts BEFORE TLS handshake finishes
 *   (`mode: 'fin'` -> exact Node error "Client network socket disconnected before secure TLS connection was established (ECONNRESET)",
 *    `mode: 'rst'` -> hard TCP RST "read ECONNRESET" during ClientHello).
 * - For subsequent connections, upgrades the socket via `tls.TLSSocket` into an `http.Server`
 *   that handles the real HTTPS request cleanly!
 */
async function startFlakyPreTlsHttpsServer({ key, cert, failBeforeTlsCount = 2, mode = 'fin', onRequest }) {
  let tcpConnections = 0;
  let tlsEstablished = 0;
  let httpRequests = 0;

  const httpServer = http.createServer((req, res) => {
    httpRequests += 1;
    const chunks = [];
    req.on('data', (c) => chunks.push(c));
    req.on('end', () => {
      const body = Buffer.concat(chunks).toString('utf8');
      onRequest(req, res, { body, tcpConnections, tlsEstablished, httpRequests });
    });
  });

  const tcpServer = net.createServer((rawSocket) => {
    tcpConnections += 1;
    const connNum = tcpConnections;
    rawSocket.on('error', () => {});
    if (connNum <= failBeforeTlsCount) {
      rawSocket.once('data', () => {
        if (mode === 'rst' && typeof rawSocket.resetAndDestroy === 'function') {
          rawSocket.resetAndDestroy();
        } else {
          rawSocket.end();
        }
      });
      return;
    }
    const tlsSock = new tls.TLSSocket(rawSocket, {
      isServer: true,
      key,
      cert,
    });
    tlsSock.on('error', () => {});
    tlsSock.once('secure', () => {
      tlsEstablished += 1;
    });
    httpServer.emit('connection', tlsSock);
  });

  await new Promise((resolve) => tcpServer.listen(0, '127.0.0.1', resolve));
  const { port } = tcpServer.address();
  return {
    port,
    getStats: () => ({ tcpConnections, tlsEstablished, httpRequests }),
    close: () =>
      new Promise((resolve) => {
        httpServer.close();
        tcpServer.close(() => resolve());
      }),
  };
}

async function runSubprocessWithShim(shimPath, scriptBody, extraEnv = {}) {
  const runner = `
    await import(${JSON.stringify(shimPath)});
    ${scriptBody}
  `;
  const { stdout, stderr } = await execFileAsync(process.execPath, ['--input-type=module', '-e', runner], {
    timeout: 15_000,
    env: {
      ...process.env,
      GBRIDGE_LOCAL_ANDROID: '1',
      GBRIDGE_LOCAL_IOS: '1',
      GBRIDGE_TEST_ALLOW_LOOPBACK_FETCH_RETRY: '1',
      GBRIDGE_FETCH_RETRY_DELAYS_MS: '15,30,45',
      ...extraEnv,
    },
  });
  return { result: JSON.parse(stdout.trim()), stderr };
}

test('both android-shim and ios-shim transparently recover POST LLM turn from real pre-TLS FIN ECONNRESET without weakening TLS verification', async () => {
  const dir = mkdtempSync(join(tmpdir(), 'gb-tls-fin-repro-'));
  try {
    const creds = generateLoopbackTestCertPair(dir, 'trusted-local');
    for (const [label, shimPath] of [
      ['android-shim', ANDROID_SHIM_PATH],
      ['ios-shim', IOS_SHIM_PATH],
    ]) {
      const receivedBodies = [];
      const srv = await startFlakyPreTlsHttpsServer({
        key: creds.key,
        cert: creds.cert,
        failBeforeTlsCount: 2,
        mode: 'fin',
        onRequest: (req, res, { body, tcpConnections }) => {
          receivedBodies.push({ method: req.method, url: req.url, body });
          const out = JSON.stringify({ ok: true, tcpConnections, echoed: JSON.parse(body) });
          res.writeHead(200, { 'content-type': 'application/json', 'content-length': Buffer.byteLength(out) });
          res.end(out);
        },
      });
      try {
        const { result, stderr } = await runSubprocessWithShim(
          shimPath,
          `
          const resp = await fetch('https://127.0.0.1:${srv.port}/v1/messages', {
            method: 'POST',
            headers: { 'content-type': 'application/json', 'x-test-client': ${JSON.stringify(label)} },
            body: JSON.stringify({ model: 'deepseek-chat', messages: [{ role: 'user', content: 'hi' }] }),
          });
          const data = await resp.json();
          console.log(JSON.stringify({ status: resp.status, data }));
          `,
          { NODE_EXTRA_CA_CERTS: creds.certPath },
        );
        const stats = srv.getStats();
        assert.equal(result.status, 200, `${label} should recover with HTTP 200`);
        assert.equal(result.data.ok, true);
        assert.equal(result.data.echoed.model, 'deepseek-chat');
        assert.equal(stats.tcpConnections, 3, `${label} expected 2 pre-TLS FIN aborts + 1 successful TLS connect`);
        assert.equal(stats.httpRequests, 1, `${label} server must receive POST request exactly once`);
        assert.equal(receivedBodies.length, 1);
        assert.match(stderr, /pre_tls_handshake_reset/);
        assert.match(stderr, /\[grassbag-transport\] recovered/);
      } finally {
        await srv.close();
      }
    }
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

test('tls.connect pre-handshake hook enables safe POST recovery on hard TCP RST during ClientHello', async () => {
  const dir = mkdtempSync(join(tmpdir(), 'gb-tls-rst-repro-'));
  try {
    const creds = generateLoopbackTestCertPair(dir, 'trusted-rst');
    const srv = await startFlakyPreTlsHttpsServer({
      key: creds.key,
      cert: creds.cert,
      failBeforeTlsCount: 1,
      mode: 'rst',
      onRequest: (_req, res, { body }) => {
        const out = JSON.stringify({ ok: true, payload: JSON.parse(body) });
        res.writeHead(200, { 'content-type': 'application/json', 'content-length': Buffer.byteLength(out) });
        res.end(out);
      },
    });
    try {
      const { result, stderr } = await runSubprocessWithShim(
        ANDROID_SHIM_PATH,
        `
        const resp = await fetch('https://127.0.0.1:${srv.port}/v1/chat/completions', {
          method: 'POST',
          headers: { 'content-type': 'application/json' },
          body: JSON.stringify({ turn: 42 }),
        });
        console.log(JSON.stringify({ status: resp.status, data: await resp.json() }));
        `,
        { NODE_EXTRA_CA_CERTS: creds.certPath },
      );
      const stats = srv.getStats();
      assert.equal(result.status, 200);
      assert.equal(result.data.payload.turn, 42);
      assert.equal(stats.tcpConnections, 2);
      assert.equal(stats.httpRequests, 1);
      assert.match(stderr, /pre_tls_handshake_reset/);
    } finally {
      await srv.close();
    }
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

test('POST is NEVER retried after TLS handshake succeeds and server receives body (nor mid-stream after headers)', async () => {
  const dir = mkdtempSync(join(tmpdir(), 'gb-post-tls-safety-'));
  try {
    const creds = generateLoopbackTestCertPair(dir, 'trusted-post-tls');

    // Case A: Real TLS completes, server reads POST body, then destroys socket before sending headers
    let postHits = 0;
    const dropAfterBodySrv = https.createServer({ key: creds.key, cert: creds.cert }, (req, res) => {
      postHits += 1;
      req.resume();
      req.once('end', () => {
        res.socket?.destroy();
      });
    });
    await new Promise((resolve) => dropAfterBodySrv.listen(0, '127.0.0.1', resolve));
    const portA = dropAfterBodySrv.address().port;

    // Case B: Real TLS completes, server sends 200 headers + first SSE chunk, then drops socket mid-stream
    let streamHits = 0;
    const dropMidStreamSrv = https.createServer({ key: creds.key, cert: creds.cert }, (req, res) => {
      streamHits += 1;
      req.resume();
      req.once('end', () => {
        res.writeHead(200, { 'content-type': 'text/event-stream' });
        res.write('data: {"chunk":1}\n\n');
        setTimeout(() => {
          res.socket?.destroy();
        }, 20);
      });
    });
    await new Promise((resolve) => dropMidStreamSrv.listen(0, '127.0.0.1', resolve));
    const portB = dropMidStreamSrv.address().port;

    try {
      const { result } = await runSubprocessWithShim(
        ANDROID_SHIM_PATH,
        `
        let postThrew = false;
        try {
          await fetch('https://127.0.0.1:${portA}/v1/messages', {
            method: 'POST',
            body: JSON.stringify({ nonIdempotent: true }),
          });
        } catch {
          postThrew = true;
        }

        const streamResp = await fetch('https://127.0.0.1:${portB}/v1/messages', {
          method: 'POST',
          body: JSON.stringify({ stream: true }),
        });
        let streamReadFailed = false;
        try {
          await streamResp.text();
        } catch {
          streamReadFailed = true;
        }
        console.log(JSON.stringify({ postThrew, streamStatus: streamResp.status, streamReadFailed }));
        `,
        { NODE_EXTRA_CA_CERTS: creds.certPath },
      );

      assert.equal(result.postThrew, true);
      assert.equal(postHits, 1, 'POST dropped after TLS established MUST NOT be retried');
      assert.equal(result.streamStatus, 200);
      assert.equal(result.streamReadFailed, true);
      assert.equal(streamHits, 1, 'POST streaming response dropped mid-body MUST NOT be retried');
    } finally {
      await new Promise((resolve) => dropAfterBodySrv.close(resolve));
      await new Promise((resolve) => dropMidStreamSrv.close(resolve));
    }
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

test('untrusted TLS certificate fails fast on attempt 1 (zero retries, zero TLS verification bypass)', async () => {
  const dir = mkdtempSync(join(tmpdir(), 'gb-untrusted-tls-'));
  try {
    const untrustedCreds = generateLoopbackTestCertPair(dir, 'untrusted');
    let connections = 0;
    const srv = https.createServer({ key: untrustedCreds.key, cert: untrustedCreds.cert }, (_req, res) => {
      res.writeHead(200);
      res.end('should-never-reach');
    });
    srv.on('connection', () => {
      connections += 1;
    });
    await new Promise((resolve) => srv.listen(0, '127.0.0.1', resolve));
    const { port } = srv.address();
    try {
      const { result } = await runSubprocessWithShim(
        IOS_SHIM_PATH,
        `
        let errCode = '';
        let errMsg = '';
        try {
          await fetch('https://127.0.0.1:${port}/v1/messages', { method: 'POST', body: '{}' });
        } catch (err) {
          errCode = err?.cause?.code || err?.code || '';
          errMsg = err?.cause?.message || err?.message || '';
        }
        console.log(JSON.stringify({ errCode, errMsg }));
        `,
      );
      assert.ok(
        result.errCode === 'DEPTH_ZERO_SELF_SIGNED_CERT' || /self-signed|certificate/i.test(result.errMsg),
        `expected TLS cert verification failure, got code=${result.errCode} msg=${result.errMsg}`,
      );
      assert.equal(connections, 1, 'permanent TLS certificate failure must never retry');
    } finally {
      await new Promise((resolve) => srv.close(resolve));
    }
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

test('pre-TLS retry respects AbortSignal cancellation and enforces max retry cap', async () => {
  const dir = mkdtempSync(join(tmpdir(), 'gb-abort-and-cap-'));
  try {
    const creds = generateLoopbackTestCertPair(dir, 'cap');
    // Server always closes before TLS completes
    const srv = await startFlakyPreTlsHttpsServer({
      key: creds.key,
      cert: creds.cert,
      failBeforeTlsCount: 99,
      mode: 'fin',
      onRequest: (_req, res) => {
        res.writeHead(200);
        res.end('never');
      },
    });
    try {
      // 1. Cap at 1 initial + 3 retries = 4 total TCP connections
      const { result: capRes } = await runSubprocessWithShim(
        ANDROID_SHIM_PATH,
        `
        let causeMsg = '';
        let causeCode = '';
        try {
          await fetch('https://127.0.0.1:${srv.port}/v1/messages', { method: 'POST', body: '{}' });
        } catch (err) {
          causeMsg = err?.cause?.message || err?.message || '';
          causeCode = err?.cause?.code || err?.code || '';
        }
        console.log(JSON.stringify({ causeCode, causeMsg }));
        `,
        { NODE_EXTRA_CA_CERTS: creds.certPath },
      );
      assert.equal(capRes.causeCode, 'ECONNRESET');
      assert.match(capRes.causeMsg, /before secure TLS connection was established/i);
      assert.equal(srv.getStats().tcpConnections, 4, 'must cap at 1 initial + 3 retries = 4 attempts');

      // 2. AbortSignal cancels during backoff sleep before retry 2
      const beforeAbortConns = srv.getStats().tcpConnections;
      const { result: abortRes } = await runSubprocessWithShim(
        IOS_SHIM_PATH,
        `
        const ac = new AbortController();
        setTimeout(() => ac.abort(Object.assign(new Error('user_cancelled'), { name: 'AbortError' })), 40);
        let abortedName = '';
        try {
          await fetch('https://127.0.0.1:${srv.port}/v1/messages', {
            method: 'POST',
            body: '{}',
            signal: ac.signal,
          });
        } catch (err) {
          abortedName = err?.name || '';
        }
        console.log(JSON.stringify({ abortedName }));
        `,
        {
          NODE_EXTRA_CA_CERTS: creds.certPath,
          GBRIDGE_FETCH_RETRY_DELAYS_MS: '500,500,500',
        },
      );
      assert.equal(abortRes.abortedName, 'AbortError');
      assert.equal(
        srv.getStats().tcpConnections - beforeAbortConns,
        1,
        'aborted request during retry backoff must stop immediately after attempt 1',
      );
    } finally {
      await srv.close();
    }
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

test('proxy URL normalization, loopback NO_PROXY guard, credential redaction, and error classifiers work cleanly', () => {
  assert.equal(normalizeProxyUrl('https://127.0.0.1:7890'), 'http://127.0.0.1:7890');
  assert.equal(normalizeProxyUrl('https://localhost:7890'), 'http://localhost:7890');
  assert.equal(normalizeProxyUrl('https://[::1]:7890'), 'http://[::1]:7890');
  assert.equal(normalizeProxyUrl('127.0.0.1:7890'), 'http://127.0.0.1:7890');
  assert.equal(normalizeProxyUrl('https://proxy.corp.example:443'), 'https://proxy.corp.example');
  assert.equal(normalizeProxyUrl('https://proxy.corp.example:8443'), 'https://proxy.corp.example:8443');
  assert.equal(normalizeProxyUrl('http://127.0.0.1:99999'), '');
  assert.equal(normalizeProxyUrl(''), '');

  assert.equal(ensureNoProxyHasLoopback(''), '127.0.0.1,localhost,::1');
  assert.equal(ensureNoProxyHasLoopback('corp.internal, localhost'), '127.0.0.1,localhost,::1,corp.internal');

  assert.equal(redactProxyForLog('http://alice:supersecret@127.0.0.1:7890'), 'http://127.0.0.1:7890');
  assert.equal(redactProxyForLog(''), 'off');

  const env = {
    HTTPS_PROXY: 'https://127.0.0.1:7890',
    HTTP_PROXY: '127.0.0.1:7890',
    ALL_PROXY: 'https://localhost:7890',
  };
  assert.equal(sanitizeProcessProxyEnv(env), true);
  assert.equal(env.HTTPS_PROXY, 'http://127.0.0.1:7890');
  assert.equal(env.HTTP_PROXY, 'http://127.0.0.1:7890');
  assert.equal(env.ALL_PROXY, 'http://localhost:7890');
  assert.equal(env.NO_PROXY, '127.0.0.1,localhost,::1');
  assert.equal(env.no_proxy, '127.0.0.1,localhost,::1');

  const preTlsErr = new TypeError('fetch failed');
  preTlsErr.cause = Object.assign(
    new Error('Client network socket disconnected before secure TLS connection was established'),
    { code: 'ECONNRESET' },
  );
  assert.equal(isPreConnectOrPreTlsError(preTlsErr), true);
  assert.equal(classifyTransportError(preTlsErr).reason, 'pre_tls_handshake_reset');

  const postTlsErr = new TypeError('fetch failed');
  postTlsErr.cause = Object.assign(new Error('socket hang up'), { code: 'ECONNRESET' });
  assert.equal(isPreConnectOrPreTlsError(postTlsErr), false);

  const certErr = new TypeError('fetch failed');
  certErr.cause = Object.assign(new Error('certificate has expired'), { code: 'CERT_HAS_EXPIRED' });
  assert.equal(isPermanentTlsError(certErr), true);
  assert.equal(isPreConnectOrPreTlsError(certErr), false);
});

test('resetTransportPools drains custom dispatchers, purges only idle globalAgent freeSockets, and iOS supervisor forwards /v1/worker/network-changed', async () => {
  // 1. Custom dispatcher draining (e.g. @deepseek-ai/dsh-http-proxy undici Agent)
  const clientsSym = Symbol('clients');
  let customPoolClosed = 0;
  const customDispatcher = {
    [clientsSym]: new Map([
      [
        'https://api.deepseek.com',
        {
          close() {
            customPoolClosed += 1;
            return Promise.resolve();
          },
        },
      ],
    ]),
  };
  resetTransportPools(null, { force: true, extraDispatcher: customDispatcher });
  assert.equal(customPoolClosed, 1);
  assert.equal(customDispatcher[clientsSym].size, 0);

  // 2. Idle https.globalAgent.freeSockets purging without touching active sockets
  let idleDestroyed = 0;
  let activeDestroyed = 0;
  const fakeIdleSock = {
    destroyed: false,
    destroy() {
      this.destroyed = true;
      idleDestroyed += 1;
    },
  };
  const fakeActiveSock = {
    destroyed: false,
    destroy() {
      this.destroyed = true;
      activeDestroyed += 1;
    },
  };
  https.globalAgent.freeSockets['test.example:443:'] = [fakeIdleSock];
  https.globalAgent.sockets['test.example:443:'] = [fakeActiveSock];
  try {
    const purged = purgeIdleNodeHttpAgents();
    assert.ok(purged >= 1);
    assert.equal(idleDestroyed, 1);
    assert.equal(activeDestroyed, 0, 'active sockets must never be destroyed');
  } finally {
    delete https.globalAgent.freeSockets['test.example:443:'];
    delete https.globalAgent.sockets['test.example:443:'];
  }

  // 3. iOS supervisor /v1/worker/network-changed -> worker postMessage -> handleWorkerControlMessage
  const posted = [];
  const fakeWorker = {
    postMessage(msg) {
      posted.push(msg);
    },
  };
  const token = 'test-net-token-123';
  const srv = createSupervisorServer(token, { getActiveWorker: () => fakeWorker });
  await new Promise((resolve) => srv.listen(0, '127.0.0.1', resolve));
  const { port } = srv.address();
  try {
    const resp = await fetch(`http://127.0.0.1:${port}/v1/worker/network-changed`, {
      method: 'POST',
      headers: {
        authorization: `Bearer ${token}`,
        'content-type': 'application/json',
      },
      body: JSON.stringify({
        reason: 'foreground_resume',
        proxyUrl: 'https://127.0.0.1:7890',
        noProxy: 'corp.local',
      }),
    });
    assert.equal(resp.status, 200);
    const json = await resp.json();
    assert.equal(json.ok, true);
    assert.equal(json.workerNotified, true);
    assert.equal(posted.length, 1);
    assert.equal(posted[0].type, 'network_changed');
    assert.equal(posted[0].proxyUrl, 'http://127.0.0.1:7890');
    assert.equal(posted[0].noProxy, '127.0.0.1,localhost,::1,corp.local');

    // Verify handleWorkerControlMessage invokes onNetworkChangedFn and replies cleanly
    const workerReplies = [];
    let handledInfo = null;
    const handled = handleWorkerControlMessage(posted[0], {
      postMessage: (m) => workerReplies.push(m),
      onNetworkChangedFn: (m) => {
        handledInfo = m;
        return true;
      },
    });
    assert.equal(handled, true);
    assert.equal(handledInfo.reason, 'foreground_resume');
    assert.equal(workerReplies[0].type, 'network_changed_result');
    assert.equal(workerReplies[0].recycled, true);
  } finally {
    await new Promise((resolve) => srv.close(resolve));
  }
});
