import test from 'node:test';
import assert from 'node:assert/strict';
import { EventEmitter } from 'node:events';
import { execFileSync } from 'node:child_process';
import {
  existsSync,
  mkdtempSync,
  mkdirSync,
  readFileSync,
  rmSync,
  statSync,
  symlinkSync,
  writeFileSync,
} from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { Readable } from 'node:stream';

import { StreamHub } from '../lib/stream-hub.js';
import { buildCapabilities } from '../lib/domains/meta.js';
import { createGbridgeCore } from '../lib/index.js';

function createFakeWs() {
  const emitter = new EventEmitter();
  const sent = [];
  const receivedAt = [];
  emitter.closed = false;
  emitter.socket = { writableLength: 0 };
  emitter.sendJson = (obj) => {
    sent.push(obj);
    receivedAt.push(Date.now());
  };
  emitter.sendText = (raw) => {
    sent.push(JSON.parse(raw));
    receivedAt.push(Date.now());
  };
  emitter.ping = () => {};
  emitter.close = () => {
    emitter.closed = true;
    emitter.emit('close');
  };
  emitter.terminate = () => {
    emitter.closed = true;
    emitter.emit('close');
  };
  return { ws: emitter, sent, receivedAt };
}

function makeHttpReq(method, url, { headers = {}, body } = {}) {
  const payload = body === undefined
    ? Buffer.alloc(0)
    : (Buffer.isBuffer(body) ? body : Buffer.from(typeof body === 'string' ? body : JSON.stringify(body)));
  const stream = Readable.from(payload.length > 0 ? [payload] : []);
  stream.method = method;
  stream.url = url;
  stream.headers = {
    'content-type': 'application/json',
    ...headers,
  };
  stream.socket = { remoteAddress: '127.0.0.1' };
  return stream;
}

function makeHttpRes() {
  const chunks = [];
  const res = {
    statusCode: 200,
    headers: {},
    headersSent: false,
    writableEnded: false,
    writeHead(code, hdrs = {}) {
      this.statusCode = code;
      this.headers = { ...this.headers, ...hdrs };
      this.headersSent = true;
    },
    end(data) {
      if (data) chunks.push(Buffer.isBuffer(data) ? data : Buffer.from(String(data)));
      this.writableEnded = true;
    },
    get bodyText() {
      return Buffer.concat(chunks).toString('utf8');
    },
    get json() {
      return JSON.parse(this.bodyText || '{}');
    },
  };
  return res;
}

function initGitWorkspace(prefix) {
  const rootDir = mkdtempSync(join(tmpdir(), prefix));
  const repoDir = join(rootDir, 'repo');
  mkdirSync(repoDir, { recursive: true });
  execFileSync('git', ['init'], { cwd: repoDir, stdio: 'ignore' });
  execFileSync('git', ['config', 'user.name', 'TestUser'], { cwd: repoDir, stdio: 'ignore' });
  execFileSync('git', ['config', 'user.email', 'test@example.com'], { cwd: repoDir, stdio: 'ignore' });
  writeFileSync(join(repoDir, 'a.txt'), 'line1\nline2\nline3\n', 'utf8');
  writeFileSync(join(repoDir, 'b.txt'), 'beta-v1\n', 'utf8');
  writeFileSync(join(repoDir, 'remove_me.txt'), 'to-be-deleted\n', 'utf8');
  execFileSync('git', ['add', '-A'], { cwd: repoDir, stdio: 'ignore' });
  execFileSync('git', ['commit', '-m', 'init'], { cwd: repoDir, stdio: 'ignore' });
  return { rootDir, repoDir };
}

function createWorkspaceCore(rootDir, repoDir) {
  const gateway = {
    ready: true,
    peerReady: true,
    resolvePeer: () => ({ id: 'peer-ckpt' }),
    listEndpoints: () => [],
    countEndpoints: () => 0,
    has: () => false,
    call: async () => null,
  };
  const ctx = {
    get(key) {
      if (key === 'connection') {
        return {
          allowsRemoteAuthorities: false,
          admit: () => ({ peer: { id: 'peer-ckpt' } }),
        };
      }
      if (key === 'workspaceRegistry') {
        return {
          list: () => [{ id: 'ws-1', path: repoDir, title: 'Repo', sessionIds: [] }],
          archivedSessionIds: [],
          pinnedSessionIds: [],
        };
      }
      return undefined;
    },
    logger: { info() {}, warn() {}, debug() {}, error() {} },
  };
  return createGbridgeCore(ctx, {
    gateway,
    bootId: 'boot-ckpt-test',
    bridgeVersion: '0.2.11',
    dshHome: join(rootDir, 'dsh-home'),
  });
}

test('capabilities advertises toolOutputCoalesceMs=100, checkpointDiff, and checkpointPartialRestore', () => {
  const mockGateway = {
    has: (ep) => ep === 'session/list' || ep === 'session/prompt' || ep === 'workspace/create',
    listEndpoints: () => ['session/list', 'session/prompt', 'workspace/create'],
  };
  const caps = buildCapabilities({
    ctx: { get: () => undefined },
    gateway: mockGateway,
    bridgeVersion: '0.2.11',
    bootId: 'boot-cap-1',
    phoneState: { active: false, reason: 'disabled' },
    isLocalAndroid: false,
  });

  assert.equal(caps.transport.coalesceMs, 16);
  assert.equal(caps.transport.toolOutputCoalesceMs, 100);
  assert.equal(caps.capabilities.toolOutputCoalesceMs, 100);
  assert.equal(caps.capabilities.checkpointDiff, true);
  assert.equal(caps.capabilities.checkpointPartialRestore, true);
  assert.ok(caps.domains.files.features.includes('checkpointDiff'));
  assert.ok(caps.domains.files.features.includes('checkpointPartialRestore'));
});

test('dual-track throttling coalesces 1s high-frequency job.output into <=12 frames and flushes bulk before terminal event', async () => {
  const hub = new StreamHub({ bootId: 'boot-bulk-throttle' });
  try {
    const conn = createFakeWs();
    hub.attachClient(conn.ws);
    conn.ws.emit(
      'message',
      JSON.stringify({
        op: 'hello',
        v: 1,
        clientId: 'client-bulk',
        coalesceMs: 16,
        toolOutputCoalesceMs: 100,
        channels: ['job:s1:j1'],
      }),
      false,
    );
    assert.ok(conn.sent.find((f) => f.op === 'welcome'));

    // Emit 80 chunks over ~800ms (every ~10ms), then immediately emit terminal `job.done`.
    const expectedParts = [];
    for (let i = 0; i < 80; i++) {
      const part = `line-${i}\n`;
      expectedParts.push(part);
      hub.publish('job:s1:j1', 'job.output', { jobId: 'j1', chunk: part }, { isDelta: true });
      await new Promise((r) => setTimeout(r, 10));
    }
    // Emit final tail chunk and immediately emit terminal event WITHOUT waiting 100ms!
    const tailPart = 'FINAL-TAIL-LINE\n';
    expectedParts.push(tailPart);
    hub.publish('job:s1:j1', 'job.output', { jobId: 'j1', chunk: tailPart }, { isDelta: true });
    hub.publish('job:s1:j1', 'job.done', { jobId: 'j1', status: 'completed', exitCode: 0 });

    const jobFrames = conn.sent.filter((f) => f.channel === 'job:s1:j1');
    const outputFrames = jobFrames.filter((f) => f.type === 'job.output');
    const doneIndex = jobFrames.findIndex((f) => f.type === 'job.done');

    assert.ok(doneIndex >= 0, 'job.done must be delivered');
    assert.equal(doneIndex, jobFrames.length - 1, 'job.done must arrive strictly AFTER all flushed job.output frames');
    assert.ok(
      outputFrames.length <= 12,
      `expected <= 12 coalesced job.output frames in ~800ms, got ${outputFrames.length}`,
    );
    assert.ok(outputFrames.length >= 2, `expected multiple coalesced frames, got ${outputFrames.length}`);

    const combined = outputFrames.map((f) => f.data.chunk).join('');
    assert.equal(combined, expectedParts.join(''), 'zero characters may be dropped or reordered');

    // Verify strictly ascending seq across all delivered frames.
    for (let i = 1; i < jobFrames.length; i++) {
      assert.ok(jobFrames[i].seq > jobFrames[i - 1].seq, 'wire seq must be strictly ascending');
    }
  } finally {
    hub.dispose();
  }
});

test('fast track keeps turn.delta low-latency while bulk track flushes immediately on >=512 KiB and honors legacy/opt-out hello', async () => {
  const hub = new StreamHub({ bootId: 'boot-fast-vs-bulk' });
  try {
    // 1. Fast track latency check (`turn.delta` with coalesceMs=16, toolOutputCoalesceMs=150)
    const fastConn = createFakeWs();
    hub.attachClient(fastConn.ws);
    fastConn.ws.emit(
      'message',
      JSON.stringify({
        op: 'hello',
        v: 1,
        clientId: 'client-fast',
        coalesceMs: 16,
        toolOutputCoalesceMs: 150,
        channels: ['session:s-fast', 'job:s-fast:j-big'],
      }),
      false,
    );

    const t0 = Date.now();
    hub.publish(
      'session:s-fast',
      'turn.delta',
      { sessionId: 's-fast', chunk: { type: 'text-delta', text: 'hello' } },
      { isDelta: true },
    );
    await new Promise((r) => setTimeout(r, 45));
    const fastIdx = fastConn.sent.findIndex((f) => f.type === 'turn.delta');
    assert.ok(fastIdx >= 0, 'turn.delta must flush well before 150ms bulk window');
    assert.ok(
      fastConn.receivedAt[fastIdx] - t0 < 100,
      `expected fast turn.delta flush < 100ms, got ${fastConn.receivedAt[fastIdx] - t0}ms`,
    );

    // 2. Bulk track >= 512 KiB immediate flush (without waiting 150ms)
    const bigChunk = 'x'.repeat(300 * 1024);
    hub.publish('job:s-fast:j-big', 'job.output', { jobId: 'j-big', chunk: bigChunk }, { isDelta: true });
    assert.equal(
      fastConn.sent.filter((f) => f.type === 'job.output').length,
      0,
      '300 KiB bulk chunk should remain buffered briefly',
    );
    hub.publish('job:s-fast:j-big', 'job.output', { jobId: 'j-big', chunk: bigChunk }, { isDelta: true });
    const bigFrames = fastConn.sent.filter((f) => f.type === 'job.output');
    assert.equal(bigFrames.length, 1, '600 KiB (> 512 KiB) bulk batch must flush immediately');
    assert.equal(bigFrames[0].data.chunk.length, 600 * 1024);

    // 3. Tool output / term.data flush strictly before `turn.done` / `term.exit`
    const termConn = createFakeWs();
    hub.attachClient(termConn.ws);
    termConn.ws.emit(
      'message',
      JSON.stringify({
        op: 'hello',
        v: 1,
        clientId: 'client-term',
        coalesceMs: 16,
        toolOutputCoalesceMs: 300,
        channels: ['session:s-tool', 'terminal:t-1'],
      }),
      false,
    );
    hub.publish('session:s-tool', 'tool.output', { callId: 'c1', chunk: 'part-A|' }, { isDelta: true });
    hub.publish('session:s-tool', 'tool.output', { callId: 'c1', chunk: 'part-B' }, { isDelta: true });
    hub.publish('session:s-tool', 'turn.done', { sessionId: 's-tool', turnId: 't1' });
    const toolSeq = termConn.sent.filter((f) => f.channel === 'session:s-tool' && f.type !== 'session.unavailable');
    assert.equal(toolSeq.length, 2);
    assert.equal(toolSeq[0].type, 'tool.output');
    assert.equal(toolSeq[0].data.chunk, 'part-A|part-B');
    assert.equal(toolSeq[1].type, 'turn.done');

    hub.publish('terminal:t-1', 'term.data', { terminalId: 't-1', chunk: 'out-1|' }, { isDelta: true });
    hub.publish('terminal:t-1', 'term.data', { terminalId: 't-1', chunk: 'out-2' }, { isDelta: true });
    hub.publish('terminal:t-1', 'term.exit', { terminalId: 't-1', code: 0 });
    const termSeq = termConn.sent.filter((f) => f.channel === 'terminal:t-1' && f.type !== 'terminal.unavailable');
    assert.equal(termSeq.length, 2);
    assert.equal(termSeq[0].type, 'term.data');
    assert.equal(termSeq[0].data.chunk, 'out-1|out-2');
    assert.equal(termSeq[1].type, 'term.exit');

    // 4. Explicit opt-out (`toolOutputCoalesceMs <= 16`) and legacy hello (`coalesceMs: 0`) do NOT add bulk delay
    const legacyConn = createFakeWs();
    hub.attachClient(legacyConn.ws);
    legacyConn.ws.emit(
      'message',
      JSON.stringify({ op: 'hello', v: 1, clientId: 'client-legacy', coalesceMs: 0, channels: ['job:s1:j-leg'] }),
      false,
    );
    hub.publish('job:s1:j-leg', 'job.output', { jobId: 'j-leg', chunk: 'instant' }, { isDelta: true });
    assert.equal(legacyConn.sent.filter((f) => f.type === 'job.output').length, 1);

    const optOutConn = createFakeWs();
    hub.attachClient(optOutConn.ws);
    optOutConn.ws.emit(
      'message',
      JSON.stringify({
        op: 'hello',
        v: 1,
        clientId: 'client-optout',
        coalesceMs: 16,
        toolOutputCoalesceMs: 16,
        channels: ['job:s1:j-opt'],
      }),
      false,
    );
    const optStart = Date.now();
    hub.publish('job:s1:j-opt', 'job.output', { jobId: 'j-opt', chunk: 'fast-bulk' }, { isDelta: true });
    await new Promise((r) => setTimeout(r, 45));
    const optIdx = optOutConn.sent.findIndex((f) => f.type === 'job.output');
    assert.ok(optIdx >= 0, 'toolOutputCoalesceMs=16 should flush on fast track without 100ms bulk delay');
    assert.ok(optOutConn.receivedAt[optIdx] - optStart < 90);
  } finally {
    hub.dispose();
  }
});

test('GET /checkpoints/:checkpointId/diff is strictly read-only, computes modified/added/deleted diffs, and enforces 128KiB/1MiB caps', async (t) => {
  const { rootDir, repoDir } = initGitWorkspace('gbridge-ckpt-diff-');
  const core = createWorkspaceCore(rootDir, repoDir);
  t.after(() => {
    core.dispose();
    rmSync(rootDir, { recursive: true, force: true });
  });

  // Create checkpoint C1
  const createRes = makeHttpRes();
  await core.handleHttp(
    makeHttpReq('POST', '/gbridge/v1/workspaces/ws-1/checkpoints', { body: { label: 'baseline' } }),
    createRes,
  );
  assert.equal(createRes.statusCode, 201);
  const ckptId = createRes.json.checkpoint.id;

  // Mutate workspace after C1: modify a.txt, delete remove_me.txt, add new_file.txt
  writeFileSync(join(repoDir, 'a.txt'), 'line1\nline2-edited\nline3\nline4-added\n', 'utf8');
  rmSync(join(repoDir, 'remove_me.txt'));
  writeFileSync(join(repoDir, 'new_file.txt'), 'brand-new-1\nbrand-new-2\n', 'utf8');

  const beforeMtimeA = statSync(join(repoDir, 'a.txt')).mtimeMs;
  const beforeIndex = readFileSync(join(repoDir, '.git', 'index'));

  // Query read-only diff
  const diffRes = makeHttpRes();
  await core.handleHttp(
    makeHttpReq('GET', `/gbridge/v1/workspaces/ws-1/checkpoints/${encodeURIComponent(ckptId)}/diff`),
    diffRes,
  );
  assert.equal(diffRes.statusCode, 200);
  const payload = diffRes.json;
  assert.equal(payload.checkpointId, ckptId);
  assert.equal(payload.truncated, false);

  const byPath = new Map(payload.files.map((f) => [f.path, f]));
  assert.equal(byPath.size, 3);
  assert.equal(byPath.get('a.txt').status, 'modified');
  assert.equal(byPath.get('a.txt').additions, 2);
  assert.equal(byPath.get('a.txt').deletions, 1);
  assert.ok(byPath.get('a.txt').diff.includes('+line2-edited'));
  assert.equal(byPath.get('remove_me.txt').status, 'deleted');
  assert.equal(byPath.get('remove_me.txt').deletions, 1);
  assert.equal(byPath.get('new_file.txt').status, 'added');
  assert.equal(byPath.get('new_file.txt').additions, 2);
  assert.ok(byPath.get('new_file.txt').diff.includes('+brand-new-1'));

  // Verify strictly read-only: workspace content, mtime, and .git/index unchanged!
  assert.equal(statSync(join(repoDir, 'a.txt')).mtimeMs, beforeMtimeA);
  assert.equal(readFileSync(join(repoDir, 'a.txt'), 'utf8'), 'line1\nline2-edited\nline3\nline4-added\n');
  assert.equal(existsSync(join(repoDir, 'remove_me.txt')), false);
  assert.deepEqual(readFileSync(join(repoDir, '.git', 'index')), beforeIndex);

  // Verify 404 on unknown checkpoint
  const notFoundRes = makeHttpRes();
  await core.handleHttp(
    makeHttpReq('GET', '/gbridge/v1/workspaces/ws-1/checkpoints/ckpt-does-not-exist/diff'),
    notFoundRes,
  );
  assert.equal(notFoundRes.statusCode, 404);
  assert.equal(notFoundRes.json.error.code, 'gbridge/checkpoint_not_found');

  // Verify truncation caps: 1 file > 128 KiB and total > 1 MiB across 10 large files
  const hugeLine = `${'A'.repeat(250)}\n`;
  const hugeContent = hugeLine.repeat(700); // ~175 KiB per file
  for (let i = 0; i < 10; i++) {
    writeFileSync(join(repoDir, `big-${i}.txt`), hugeContent, 'utf8');
  }
  const bigDiffRes = makeHttpRes();
  await core.handleHttp(
    makeHttpReq('GET', `/gbridge/v1/workspaces/ws-1/checkpoints/${encodeURIComponent(ckptId)}/diff`),
    bigDiffRes,
  );
  assert.equal(bigDiffRes.statusCode, 200);
  const bigPayload = bigDiffRes.json;
  assert.equal(bigPayload.truncated, true);
  assert.ok(Buffer.byteLength(bigPayload.diff, 'utf8') <= 1024 * 1024, 'combined diff must not exceed 1 MiB');
  for (const f of bigPayload.files) {
    assert.ok(
      Buffer.byteLength(f.diff, 'utf8') <= 128 * 1024,
      `single file diff for ${f.path} must not exceed 128 KiB`,
    );
  }
  const big0 = bigPayload.files.find((f) => f.path === 'big-0.txt');
  assert.ok(big0 && big0.truncated === true);
});

test('POST /checkpoints/restore supports path-scoped partial restore, auto-backup, traversal blocking, and legacy full restore', async (t) => {
  const { rootDir, repoDir } = initGitWorkspace('gbridge-ckpt-partial-');
  const outsideFile = join(rootDir, 'outside-secret.txt');
  writeFileSync(outsideFile, 'do-not-touch\n', 'utf8');
  const core = createWorkspaceCore(rootDir, repoDir);
  t.after(() => {
    core.dispose();
    rmSync(rootDir, { recursive: true, force: true });
  });

  // Create checkpoint C1
  const createRes = makeHttpRes();
  await core.handleHttp(
    makeHttpReq('POST', '/gbridge/v1/workspaces/ws-1/checkpoints', { body: { label: 'snap-1' } }),
    createRes,
  );
  assert.equal(createRes.statusCode, 201);
  const ckptId = createRes.json.checkpoint.id;

  // Modify a.txt & b.txt, delete remove_me.txt, add extra_keep.txt & extra_drop.txt
  writeFileSync(join(repoDir, 'a.txt'), 'a-modified\n', 'utf8');
  writeFileSync(join(repoDir, 'b.txt'), 'b-modified-keep\n', 'utf8');
  rmSync(join(repoDir, 'remove_me.txt'));
  writeFileSync(join(repoDir, 'extra_keep.txt'), 'keep-this-new-file\n', 'utf8');
  writeFileSync(join(repoDir, 'extra_drop.txt'), 'drop-this-new-file\n', 'utf8');

  // Create a symlink escaping outside workspace root
  symlinkSync(outsideFile, join(repoDir, 'escape-link.txt'));

  // 1. Reject path traversal, absolute paths, .git paths, and symlink escapes
  for (const badPath of [
    '../outside-secret.txt',
    'sub/../../outside-secret.txt',
    '/etc/passwd',
    '~/secret.txt',
    '.git/config',
    'escape-link.txt',
  ]) {
    const badRes = makeHttpRes();
    await core.handleHttp(
      makeHttpReq('POST', '/gbridge/v1/workspaces/ws-1/checkpoints/restore', {
        body: { id: ckptId, paths: [badPath] },
      }),
      badRes,
    );
    assert.equal(badRes.statusCode, 403, `expected 403 for dangerous path: ${badPath}`);
    assert.equal(badRes.json.error.code, 'gbridge/path_outside_workspace');
  }
  assert.equal(readFileSync(outsideFile, 'utf8'), 'do-not-touch\n');

  // 2. Partial restore ONLY a.txt, remove_me.txt, and extra_drop.txt
  const partialRes = makeHttpRes();
  await core.handleHttp(
    makeHttpReq('POST', '/gbridge/v1/workspaces/ws-1/checkpoints/restore', {
      body: { id: ckptId, paths: ['a.txt', 'remove_me.txt', 'extra_drop.txt'] },
    }),
    partialRes,
  );
  assert.equal(partialRes.statusCode, 200);
  const partialJson = partialRes.json;
  assert.equal(partialJson.restored, true);
  assert.equal(partialJson.partial, true);
  assert.deepEqual(partialJson.restoredPaths, ['a.txt', 'remove_me.txt', 'extra_drop.txt']);
  assert.ok(partialJson.autoBackup?.id, 'partial restore must create an automatic pre-restore backup');
  assert.equal(partialJson.backupCheckpointId, partialJson.autoBackup.id);

  // Selected files were restored to C1 state (and extra_drop.txt was removed)
  assert.equal(readFileSync(join(repoDir, 'a.txt'), 'utf8'), 'line1\nline2\nline3\n');
  assert.equal(readFileSync(join(repoDir, 'remove_me.txt'), 'utf8'), 'to-be-deleted\n');
  assert.equal(existsSync(join(repoDir, 'extra_drop.txt')), false);

  // Unselected files remain 100% untouched!
  assert.equal(readFileSync(join(repoDir, 'b.txt'), 'utf8'), 'b-modified-keep\n');
  assert.equal(readFileSync(join(repoDir, 'extra_keep.txt'), 'utf8'), 'keep-this-new-file\n');

  // 3. Legacy full restore (omitting `paths`) restores everything including b.txt & removes extra_keep.txt
  rmSync(join(repoDir, 'escape-link.txt'));
  const fullRes = makeHttpRes();
  await core.handleHttp(
    makeHttpReq('POST', '/gbridge/v1/workspaces/ws-1/checkpoints/restore', {
      body: { id: ckptId },
    }),
    fullRes,
  );
  assert.equal(fullRes.statusCode, 200);
  assert.equal(fullRes.json.partial, false);
  assert.equal(readFileSync(join(repoDir, 'b.txt'), 'utf8'), 'beta-v1\n');
  assert.equal(existsSync(join(repoDir, 'extra_keep.txt')), false);
});
