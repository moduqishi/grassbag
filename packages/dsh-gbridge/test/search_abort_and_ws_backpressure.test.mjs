import test from 'node:test';
import assert from 'node:assert/strict';
import { EventEmitter } from 'node:events';
import { createServer, request as httpRequest } from 'node:http';
import {
  chmodSync,
  existsSync,
  mkdirSync,
  mkdtempSync,
  readFileSync,
  rmSync,
  symlinkSync,
  writeFileSync,
} from 'node:fs';
import { join } from 'node:path';
import { tmpdir } from 'node:os';

import {
  MAX_REGEX_LENGTH,
  createSearchLimiter,
  searchWorkspaceContent,
} from '../lib/workspace-search.js';
import { GbridgeWsConnection } from '../lib/ws-server.js';
import {
  DEFAULT_WS_BACKPRESSURE_HARD_BYTES,
  DEFAULT_WS_BACKPRESSURE_SOFT_BYTES,
  StreamHub,
} from '../lib/stream-hub.js';
import { createGbridgeCore, PREFIX } from '../lib/index.js';

function isPidAlive(pid) {
  try {
    process.kill(pid, 0);
    return true;
  } catch (err) {
    return err?.code === 'EPERM';
  }
}

async function waitForFile(filePath, timeoutMs = 6000) {
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    if (existsSync(filePath)) {
      const content = readFileSync(filePath, 'utf8').trim();
      if (content) return content;
    }
    await new Promise((r) => setTimeout(r, 15));
  }
  return '';
}

function createFakeWs({ writableLength = 0, backpressureDurationMs = 0 } = {}) {
  const emitter = new EventEmitter();
  const sent = [];
  const closeCalls = [];
  let terminated = false;
  emitter.closed = false;
  emitter.socket = { writableLength };
  Object.defineProperty(emitter, 'bufferedAmount', {
    get() {
      return emitter.socket.writableLength;
    },
    configurable: true,
  });
  emitter.backpressureDurationMs = backpressureDurationMs;
  emitter.sendJson = (obj) => {
    if (emitter.closed) return false;
    sent.push(obj);
    return true;
  };
  emitter.sendText = (raw) => {
    if (emitter.closed) return false;
    sent.push(JSON.parse(raw));
    return true;
  };
  emitter.ping = () => true;
  emitter.close = (code, reason) => {
    closeCalls.push({ code, reason });
    emitter.closed = true;
    emitter.emit('close', code, reason);
  };
  emitter.terminate = () => {
    terminated = true;
    emitter.closed = true;
    emitter.emit('close', 1006, 'terminated');
  };
  return {
    ws: emitter,
    sent,
    closeCalls,
    get terminated() {
      return terminated;
    },
  };
}

test('workspace search: AbortSignal kills rg child process (including SIGTERM->SIGKILL fallback) with zero zombie residue', async (t) => {
  const outerDir = mkdtempSync(join(tmpdir(), 'gbridge-search-abort-rg-'));
  t.after(() => rmSync(outerDir, { recursive: true, force: true }));

  const wsDir = join(outerDir, 'ws');
  mkdirSync(wsDir, { recursive: true });
  writeFileSync(join(wsDir, 'a.txt'), 'needle\n', 'utf8');

  // 1) Normal mock `rg` exits on SIGTERM when aborted
  const pidFile1 = join(outerDir, 'rg-term.pid');
  const mockRgTerm = join(outerDir, 'mock-rg-term.mjs');
  writeFileSync(
    mockRgTerm,
    `#!${process.execPath}
import { writeFileSync } from 'node:fs';
writeFileSync(${JSON.stringify(pidFile1)}, String(process.pid), 'utf8');
setInterval(() => {}, 1000);
`,
    'utf8',
  );
  chmodSync(mockRgTerm, 0o755);

  const ac1 = new AbortController();
  const p1 = searchWorkspaceContent(wsDir, {
    q: 'needle',
    rgPath: mockRgTerm,
    timeoutMs: 12000,
    signal: ac1.signal,
  });
  try {
    const pid1 = Number(await waitForFile(pidFile1));
    assert.ok(pid1 > 0, 'expected mock rg PID to be recorded');
    assert.equal(isPidAlive(pid1), true);

    const t0 = Date.now();
    ac1.abort();
    await assert.rejects(
      () => p1,
      (err) => err?.status === 499 && err?.code === 'gbridge/search_aborted',
    );
    assert.ok(Date.now() - t0 < 1500, 'abort must reject promptly');
    assert.equal(isPidAlive(pid1), false, 'rg child process must be reaped after abort');
  } finally {
    ac1.abort();
    await p1.catch(() => {});
  }

  // 2) Stubborn mock `rg` ignoring SIGTERM must be killed via SIGKILL escalation
  const pidFile2 = join(outerDir, 'rg-kill.pid');
  const mockRgStubborn = join(outerDir, 'mock-rg-stubborn.mjs');
  writeFileSync(
    mockRgStubborn,
    `#!${process.execPath}
import { writeFileSync } from 'node:fs';
process.on('SIGTERM', () => {});
writeFileSync(${JSON.stringify(pidFile2)}, String(process.pid), 'utf8');
setInterval(() => {}, 1000);
`,
    'utf8',
  );
  chmodSync(mockRgStubborn, 0o755);

  const ac2 = new AbortController();
  const p2 = searchWorkspaceContent(wsDir, {
    q: 'needle',
    rgPath: mockRgStubborn,
    timeoutMs: 12000,
    signal: ac2.signal,
  });
  try {
    const pid2 = Number(await waitForFile(pidFile2));
    assert.ok(pid2 > 0, 'expected stubborn mock rg PID to be recorded');
    assert.equal(isPidAlive(pid2), true);

    const t1 = Date.now();
    ac2.abort();
    await assert.rejects(
      () => p2,
      (err) => err?.status === 499 && err?.code === 'gbridge/search_aborted',
    );
    assert.ok(Date.now() - t1 < 1500, 'SIGKILL fallback abort must reject promptly');
    assert.equal(isPidAlive(pid2), false, 'SIGTERM-ignoring child must be terminated by SIGKILL');
  } finally {
    ac2.abort();
    await p2.catch(() => {});
  }

  // 3) Timeout on stubborn child also escalates to SIGKILL and leaves zero zombie process
  const pidFile3 = join(outerDir, 'rg-timeout.pid');
  const mockRgTimeout = join(outerDir, 'mock-rg-timeout.mjs');
  writeFileSync(
    mockRgTimeout,
    `#!${process.execPath}
import { writeFileSync } from 'node:fs';
process.on('SIGTERM', () => {});
writeFileSync(${JSON.stringify(pidFile3)}, String(process.pid), 'utf8');
setInterval(() => {}, 1000);
`,
    'utf8',
  );
  chmodSync(mockRgTimeout, 0o755);

  const timed = await searchWorkspaceContent(wsDir, {
    q: 'needle',
    rgPath: mockRgTimeout,
    timeoutMs: 120,
  });
  assert.equal(timed.truncated, true);
  const pid3 = Number(await waitForFile(pidFile3, 500));
  if (pid3 > 0) {
    assert.equal(isPidAlive(pid3), false, 'timed out rg child must not survive');
  }
});

test('workspace search: Node fallback honors AbortSignal, prevents symlink directory loops, and returns 400 on invalid/overlong regex & bad glob', async (t) => {
  const outerDir = mkdtempSync(join(tmpdir(), 'gbridge-search-node-hardening-'));
  t.after(() => rmSync(outerDir, { recursive: true, force: true }));

  const wsDir = join(outerDir, 'ws');
  mkdirSync(join(wsDir, 'dirA', 'nested'), { recursive: true });
  mkdirSync(join(wsDir, 'dirB'), { recursive: true });
  writeFileSync(join(wsDir, 'dirA', 'nested', 'hit.txt'), 'FIND_ME_HERE\n', 'utf8');

  // Create directory symlink cycles: self, parent, and mutual loopA <-> loopB
  symlinkSync('.', join(wsDir, 'dirA', 'self-loop'));
  symlinkSync('..', join(wsDir, 'dirA', 'nested', 'parent-loop'));
  symlinkSync(join(wsDir, 'dirB'), join(wsDir, 'dirA', 'to-dirB'));
  symlinkSync(join(wsDir, 'dirA'), join(wsDir, 'dirB', 'to-dirA'));
  symlinkSync('loopB', join(wsDir, 'loopA'));
  symlinkSync('loopA', join(wsDir, 'loopB'));

  // Traversal with symlink cycles completes cleanly without infinite recursion
  const res = await searchWorkspaceContent(wsDir, {
    q: 'FIND_ME_HERE',
    engine: 'node',
    timeoutMs: 2000,
  });
  assert.equal(res.ok, true);
  assert.equal(res.engine, 'node');
  assert.equal(res.matches.length, 1);
  assert.equal(res.matches[0].path, 'dirA/nested/hit.txt');

  // Explicit symlink loop path returns 400 gbridge/symlink_loop (not 500)
  await assert.rejects(
    () => searchWorkspaceContent(wsDir, { q: 'FIND_ME_HERE', path: 'loopA', engine: 'node' }),
    (err) => err?.status === 400 && err?.code === 'gbridge/symlink_loop',
  );

  // Overlong regex returns 400 gbridge/invalid_regex (not 500)
  await assert.rejects(
    () => searchWorkspaceContent(wsDir, { q: 'a'.repeat(MAX_REGEX_LENGTH + 1), regex: true, engine: 'node' }),
    (err) => err?.status === 400 && err?.code === 'gbridge/invalid_regex',
  );

  // Invalid regex syntax returns 400 gbridge/invalid_regex
  await assert.rejects(
    () => searchWorkspaceContent(wsDir, { q: '(unclosed[class', regex: true, engine: 'node' }),
    (err) => err?.status === 400 && err?.code === 'gbridge/invalid_regex',
  );

  // Malformed glob character range returns 400 gbridge/invalid_glob (not 500)
  await assert.rejects(
    () => searchWorkspaceContent(wsDir, { q: 'FIND_ME_HERE', glob: '[z-a].txt', engine: 'node' }),
    (err) => err?.status === 400 && err?.code === 'gbridge/invalid_glob',
  );

  // Pre-aborted AbortSignal on Node fallback fails immediately with 499 gbridge/search_aborted
  const preAborted = new AbortController();
  preAborted.abort();
  await assert.rejects(
    () => searchWorkspaceContent(wsDir, { q: 'FIND_ME_HERE', engine: 'node', signal: preAborted.signal }),
    (err) => err?.status === 499 && err?.code === 'gbridge/search_aborted',
  );

  // Mid-flight abort during Node fallback traversal over many files
  const manyDir = join(wsDir, 'many');
  mkdirSync(manyDir, { recursive: true });
  for (let i = 0; i < 120; i++) {
    writeFileSync(join(manyDir, `file-${String(i).padStart(3, '0')}.txt`), `line ${i}\n`.repeat(50), 'utf8');
  }
  const midAc = new AbortController();
  const midPromise = searchWorkspaceContent(wsDir, {
    q: 'NEVER_MATCH_TOKEN',
    path: 'many',
    engine: 'node',
    signal: midAc.signal,
  });
  setImmediate(() => midAc.abort());
  await assert.rejects(
    () => midPromise,
    (err) => err?.status === 499 && err?.code === 'gbridge/search_aborted',
  );
});

test('workspace search: bounded concurrency limiter caps parallel rg runs, aborts queued waiters, and rejects overload with 429', async (t) => {
  const outerDir = mkdtempSync(join(tmpdir(), 'gbridge-search-limiter-'));
  t.after(() => rmSync(outerDir, { recursive: true, force: true }));

  const wsDir = join(outerDir, 'ws');
  mkdirSync(wsDir, { recursive: true });
  writeFileSync(join(wsDir, 'f.txt'), 'token\n', 'utf8');

  const activeLogPath = join(outerDir, 'events.log');
  const mockRg = join(outerDir, 'slow-rg.mjs');
  writeFileSync(
    mockRg,
    `#!${process.execPath}
import { appendFileSync } from 'node:fs';
appendFileSync(${JSON.stringify(activeLogPath)}, 'START ' + process.pid + '\\n', 'utf8');
setTimeout(() => {
  appendFileSync(${JSON.stringify(activeLogPath)}, 'END ' + process.pid + '\\n', 'utf8');
  process.stdout.write(JSON.stringify({
    type: 'match',
    data: {
      path: { text: 'f.txt' },
      lines: { text: 'token\\n' },
      line_number: 1,
      submatches: [{ match: { text: 'token' }, start: 0, end: 5 }],
    },
  }) + '\\n');
  process.exit(0);
}, 140);
`,
    'utf8',
  );
  chmodSync(mockRg, 0o755);

  const limiter = createSearchLimiter({ maxConcurrent: 2, maxQueue: 2 });

  // Launch 2 active + 2 queued + 1 overflow (5th must immediately reject 429)
  const q1 = searchWorkspaceContent(wsDir, { q: 'token', rgPath: mockRg, limiter });
  const q2 = searchWorkspaceContent(wsDir, { q: 'token', rgPath: mockRg, limiter });
  const abortQueued = new AbortController();
  const q3QueuedAborted = searchWorkspaceContent(wsDir, {
    q: 'token',
    rgPath: mockRg,
    limiter,
    signal: abortQueued.signal,
  });
  const q4QueuedOk = searchWorkspaceContent(wsDir, { q: 'token', rgPath: mockRg, limiter });

  assert.equal(limiter.active, 2);
  assert.equal(limiter.queued, 2);

  // 5th concurrent search exceeds maxConcurrent + maxQueue -> immediate 429
  await assert.rejects(
    () => searchWorkspaceContent(wsDir, { q: 'token', rgPath: mockRg, limiter }),
    (err) => err?.status === 429 && err?.code === 'gbridge/search_overloaded',
  );

  // Abort q3 while waiting in queue -> immediately rejects 499 and shrinks queue without spawning rg!
  abortQueued.abort();
  await assert.rejects(
    () => q3QueuedAborted,
    (err) => err?.status === 499 && err?.code === 'gbridge/search_aborted',
  );
  assert.equal(limiter.queued, 1);

  const [r1, r2, r4] = await Promise.all([q1, q2, q4QueuedOk]);
  assert.equal(r1.totalMatches, 1);
  assert.equal(r2.totalMatches, 1);
  assert.equal(r4.totalMatches, 1);
  assert.equal(limiter.active, 0);
  assert.equal(limiter.queued, 0);

  // Verify peak concurrent processes never exceeded 2 and only 3 processes spawned (q3 was never spawned!)
  const lines = readFileSync(activeLogPath, 'utf8').trim().split('\n').filter(Boolean);
  let cur = 0;
  let peak = 0;
  let starts = 0;
  for (const line of lines) {
    if (line.startsWith('START ')) {
      starts += 1;
      cur += 1;
      if (cur > peak) peak = cur;
    } else if (line.startsWith('END ')) {
      cur -= 1;
    }
  }
  assert.equal(starts, 3, 'aborted queued search must never spawn rg');
  assert.ok(peak <= 2, `peak concurrency exceeded maxConcurrent=2: got ${peak}`);
});

test('HTTP GET /workspaces/:id/files/search aborts cleanly on client disconnect without leaking server errors', async (t) => {
  const outerDir = mkdtempSync(join(tmpdir(), 'gbridge-http-search-abort-'));
  t.after(() => rmSync(outerDir, { recursive: true, force: true }));

  const wsDir = join(outerDir, 'ws');
  mkdirSync(wsDir, { recursive: true });
  for (let i = 0; i < 60; i++) {
    writeFileSync(join(wsDir, `doc-${i}.txt`), `hello ${i}\n`.repeat(200), 'utf8');
  }

  let unhandledErrors = 0;
  const ctx = {
    get: (k) => ({
      typertGateway: { listEndpoints: () => [], has: () => false },
      typert: { local: { list: () => [] } },
      connection: { admit: () => ({ peer: { id: 'op' } }) },
      webServer: { host: '127.0.0.1', port: 3080 },
      workspaceRegistry: {
        list: () => [{ id: 'ws-abort', path: wsDir, title: 'Abort WS', sessionIds: [] }],
      },
    })[k],
    logger: {
      warn: () => {},
      error: () => { unhandledErrors += 1; },
    },
  };

  const core = createGbridgeCore(ctx, { bootId: 'boot-http-abort' });
  const server = createServer((req, res) => core.handleHttp(req, res, { mode: 'webServer' }));
  await new Promise((r) => server.listen(0, '127.0.0.1', r));
  const { port } = server.address();
  t.after(() => {
    core.dispose();
    server.closeAllConnections?.();
    server.close();
  });

  // Destroy client socket right after sending HTTP request
  await new Promise((resolve) => {
    const req = httpRequest({
      host: '127.0.0.1',
      port,
      path: `${PREFIX}/workspaces/ws-abort/files/search?q=NO_SUCH_NEEDLE_XYZ`,
      method: 'GET',
      headers: { cookie: 'dsh-auth=ok' },
    });
    req.on('error', () => resolve());
    req.on('close', () => resolve());
    req.end();
    setTimeout(() => req.destroy(), 5);
  });

  await new Promise((r) => setTimeout(r, 80));
  assert.equal(unhandledErrors, 0, 'client disconnect during search must not trigger server error logs');

  // Verify subsequent normal search still succeeds with 200
  const okRes = await new Promise((resolve, reject) => {
    const req = httpRequest({
      host: '127.0.0.1',
      port,
      path: `${PREFIX}/workspaces/ws-abort/files/search?q=${encodeURIComponent('hello 10')}&maxResults=5`,
      method: 'GET',
      headers: { cookie: 'dsh-auth=ok' },
    }, (res) => {
      const chunks = [];
      res.on('data', (c) => chunks.push(c));
      res.on('end', () => resolve({ status: res.statusCode, json: JSON.parse(Buffer.concat(chunks).toString('utf8')) }));
    });
    req.on('error', reject);
    req.end();
  });
  assert.equal(okRes.status, 200);
  assert.equal(okRes.json.ok, true);
  assert.ok(okRes.json.totalMatches > 0);
});

test('GbridgeWsConnection exposes bufferedAmount and tracks backpressureDurationMs until drain', async () => {
  const fakeSocket = new EventEmitter();
  fakeSocket.destroyed = false;
  fakeSocket.writableLength = 0;
  fakeSocket.setTimeout = () => {};
  fakeSocket.setNoDelay = () => {};
  fakeSocket.write = (buf) => {
    fakeSocket.writableLength += buf.length;
    return false; // simulate kernel send buffer full
  };
  fakeSocket.end = () => { fakeSocket.destroyed = true; };
  fakeSocket.destroy = () => { fakeSocket.destroyed = true; };

  const conn = new GbridgeWsConnection(fakeSocket, null);
  assert.equal(conn.bufferedAmount, 0);
  assert.equal(conn.backpressureDurationMs, 0);

  const ok = conn.sendText('hello backpressure');
  assert.equal(ok, false);
  assert.ok(conn.bufferedAmount > 0);

  await new Promise((r) => setTimeout(r, 30));
  assert.ok(conn.backpressureDurationMs >= 20, `expected backpressureDurationMs >= 20, got ${conn.backpressureDurationMs}`);

  let sawDrain = false;
  conn.once('drain', () => { sawDrain = true; });
  fakeSocket.writableLength = 0;
  fakeSocket.emit('drain');

  assert.equal(sawDrain, true);
  assert.equal(conn.bufferedAmount, 0);
  assert.equal(conn.backpressureDurationMs, 0);
  conn.close(1000, 'done');
});

test('StreamHub WS backpressure: soft threshold sheds bulk deltas, protects control/terminal frames, and recovers after drain', () => {
  assert.equal(DEFAULT_WS_BACKPRESSURE_SOFT_BYTES, 2 * 1024 * 1024);
  assert.equal(DEFAULT_WS_BACKPRESSURE_HARD_BYTES, 8 * 1024 * 1024);

  const hub = new StreamHub({ bootId: 'boot-bp-soft' });
  try {
    const slow = createFakeWs({ writableLength: 0 });
    const fast = createFakeWs({ writableLength: 0 });
    hub.attachClient(slow.ws, { mode: 'lan' });
    hub.attachClient(fast.ws, { mode: 'lan' });

    for (const c of [slow, fast]) {
      c.ws.emit(
        'message',
        JSON.stringify({
          op: 'hello',
          v: 1,
          clientId: c === slow ? 'slow-mobile' : 'fast-desktop',
          coalesceMs: 0,
          channels: ['session:s1', 'job:s1:j1', 'terminal:t1'],
        }),
        false,
      );
    }

    // Push slow client above 2 MiB soft threshold (but below 8 MiB hard threshold)
    slow.ws.socket.writableLength = 3 * 1024 * 1024;

    // Emit high-volume bulk deltas (job.output, tool.output, term.data)
    hub.publish('job:s1:j1', 'job.output', { jobId: 'j1', chunk: 'bulk-job-1\n' }, { isDelta: true });
    hub.publish('session:s1', 'tool.output', { callId: 'c1', chunk: 'bulk-tool-1\n' }, { isDelta: true });
    hub.publish('terminal:t1', 'term.data', { terminalId: 't1', chunk: 'bulk-term-1\n' }, { isDelta: true });

    // Emit critical terminal & control frames while slow client is congested
    hub.publish('session:s1', 'turn.done', { sessionId: 's1', turnId: 't1' });
    hub.publish('job:s1:j1', 'job.done', { jobId: 'j1', status: 'completed', exitCode: 0 });
    slow.ws.emit('message', JSON.stringify({ op: 'ping', id: 'p-1' }), false);

    // Slow client must STILL be connected (soft threshold sheds, does not hard-kill before graceMs)
    assert.equal(slow.ws.closed, false);
    assert.equal(slow.closeCalls.length, 0);

    // Bulk deltas MUST be shed for slow client, while fast sibling receives ALL of them
    assert.equal(slow.sent.filter((f) => f.type === 'job.output').length, 0);
    assert.equal(slow.sent.filter((f) => f.type === 'tool.output').length, 0);
    assert.equal(slow.sent.filter((f) => f.type === 'term.data').length, 0);

    assert.equal(fast.sent.filter((f) => f.type === 'job.output').length, 1);
    assert.equal(fast.sent.filter((f) => f.type === 'tool.output').length, 1);
    assert.equal(fast.sent.filter((f) => f.type === 'term.data').length, 1);

    // Advisory backpressure notice emitted once (rate-limited) with resync metadata
    const bpNotices = slow.sent.filter((f) => f.type === 'stream.backpressure');
    assert.equal(bpNotices.length, 1);
    assert.equal(bpNotices[0].data.level, 'soft');
    assert.equal(bpNotices[0].data.action, 'bulk_shed');
    assert.equal(bpNotices[0].data.resyncRequired, true);
    assert.ok(bpNotices[0].data.droppedThroughSeq > 0);

    // Critical control & terminal frames MUST still reach slow client
    assert.ok(slow.sent.some((f) => f.type === 'turn.done'), 'turn.done must be protected under soft backpressure');
    assert.ok(slow.sent.some((f) => f.type === 'job.done'), 'job.done must be protected under soft backpressure');
    assert.ok(slow.sent.some((f) => f.op === 'pong' && f.id === 'p-1'), 'pong must be protected');

    // Once slow client drains below soft threshold, bulk delivery resumes normally
    slow.ws.socket.writableLength = 0;
    hub.publish('job:s1:j1', 'job.output', { jobId: 'j1', chunk: 'recovered-chunk\n' }, { isDelta: true });
    const recovered = slow.sent.filter((f) => f.type === 'job.output');
    assert.equal(recovered.length, 1);
    assert.equal(recovered[0].data.chunk, 'recovered-chunk\n');
  } finally {
    hub.dispose();
  }
});

test('StreamHub WS backpressure: hard threshold, sustained soft grace timeout, and send-stall timeout gracefully close zombie client with 1013', async () => {
  const hub = new StreamHub({
    bootId: 'boot-bp-hard',
    wsBackpressureSoftBytes: 1024,
    wsBackpressureHardBytes: 4096,
    wsBackpressureGraceMs: 40,
    wsBackpressureStallMs: 50,
  });
  try {
    // 1) Immediate hard-threshold close (>= 4096)
    const hardConn = createFakeWs({ writableLength: 4096 });
    hub.attachClient(hardConn.ws, { mode: 'lan' });
    hardConn.ws.emit(
      'message',
      JSON.stringify({ op: 'hello', v: 1, clientId: 'hard-zombie', channels: ['session:s1'] }),
      false,
    );
    hub.publish('session:s1', 'turn.delta', { sessionId: 's1', chunk: { type: 'text-delta', text: 'x' } }, { isDelta: true });
    assert.equal(hardConn.ws.closed, true);
    assert.equal(hardConn.closeCalls.length, 1);
    assert.equal(hardConn.closeCalls[0].code, 1013);
    assert.match(hardConn.closeCalls[0].reason, /slow consumer/i);
    assert.equal(hardConn.terminated, false);

    // 2) Sustained soft-threshold congestion exceeding graceMs closes zombie cleanly
    const graceConn = createFakeWs({ writableLength: 2048 });
    hub.attachClient(graceConn.ws, { mode: 'lan' });
    graceConn.ws.emit(
      'message',
      JSON.stringify({ op: 'hello', v: 1, clientId: 'grace-zombie', channels: ['job:s1:j1'] }),
      false,
    );
    hub.publish('job:s1:j1', 'job.output', { jobId: 'j1', chunk: 'a' }, { isDelta: true });
    assert.equal(graceConn.ws.closed, false, 'should shed within grace window');
    await new Promise((r) => setTimeout(r, 60));
    hub.publish('job:s1:j1', 'job.output', { jobId: 'j1', chunk: 'b' }, { isDelta: true });
    assert.equal(graceConn.ws.closed, true, 'must close once soft congestion exceeds graceMs');
    assert.equal(graceConn.closeCalls[0].code, 1013);

    // 3) Send-stall timeout swept by heartbeat even when no new frames publish
    const stallConn = createFakeWs({ writableLength: 512, backpressureDurationMs: 100 });
    hub.attachClient(stallConn.ws, { mode: 'lan' });
    stallConn.ws.emit(
      'message',
      JSON.stringify({ op: 'hello', v: 1, clientId: 'stalled-zombie', channels: ['session:s1'] }),
      false,
    );
    hub._sendHeartbeats();
    assert.equal(stallConn.ws.closed, true);
    assert.equal(stallConn.closeCalls[0].code, 1013);
    assert.match(stallConn.closeCalls[0].reason, /stalled/i);
    assert.equal(hub.clients.size, 0, 'all zombie clients must be detached from hub.clients');
  } finally {
    hub.dispose();
  }
});
