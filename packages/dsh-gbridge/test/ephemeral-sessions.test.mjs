import test from 'node:test';
import assert from 'node:assert/strict';
import { createHash } from 'node:crypto';
import { existsSync, mkdirSync, mkdtempSync, rmSync, symlinkSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { Readable } from 'node:stream';
import { zstdCompressSync } from 'node:zlib';

import { createGbridgeCore } from '../lib/index.js';

function createHttpReq(method, pathWithQuery, { body = null, rawBody = null, headers = {} } = {}) {
  const buf = rawBody
    ? Buffer.from(rawBody)
    : (body !== null ? Buffer.from(JSON.stringify(body), 'utf8') : Buffer.alloc(0));
  const stream = Readable.from(buf.length > 0 ? [buf] : []);
  stream.method = method;
  stream.url = pathWithQuery;
  stream.headers = {
    host: '127.0.0.1:13080',
    cookie: 'dsh-auth=ok',
    ...(body !== null && !rawBody ? { 'content-type': 'application/json' } : {}),
    ...headers,
  };
  stream.socket = { remoteAddress: '127.0.0.1' };
  return stream;
}

function createHttpRes() {
  const headers = {};
  const chunks = [];
  return {
    statusCode: 200,
    headers,
    setHeader(k, v) {
      headers[String(k).toLowerCase()] = v;
    },
    writeHead(status, hdrs = {}) {
      this.statusCode = status;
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
      this.rawBody = Buffer.concat(chunks);
      try {
        this.json = this.rawBody.length > 0 ? JSON.parse(this.rawBody.toString('utf8')) : null;
      } catch {
        this.json = null;
      }
    },
  };
}

function writeFakeAttachment(dshHome, bytes, filename = null) {
  const hex = createHash('sha256').update(bytes).digest('hex').toLowerCase();
  const prefix = hex.slice(0, 2);
  const attRoot = join(dshHome, 'attachments', 'v1');
  if (filename) {
    const objDir = join(attRoot, 'file-objects', prefix);
    const filesDir = join(attRoot, 'files', prefix, hex);
    mkdirSync(objDir, { recursive: true });
    mkdirSync(filesDir, { recursive: true });
    const objFile = join(objDir, hex);
    writeFileSync(objFile, bytes);
    const linkPath = join(filesDir, filename);
    if (!existsSync(linkPath)) {
      symlinkSync(`../../../file-objects/${prefix}/${hex}`, linkPath);
    }
    return { hex, objFile, filesDir };
  }
  const imgDir = join(attRoot, 'objects', prefix);
  mkdirSync(imgDir, { recursive: true });
  const imgFile = join(imgDir, hex);
  writeFileSync(imgFile, bytes);
  return { hex, imgFile };
}

test('ephemeral session isolates scratch cwd, hides from all listings, and physically shreds transcripts, files & attachments on close', async (t) => {
  const sandboxRoot = mkdtempSync(join(tmpdir(), 'gb-ephem-test-'));
  const dshHome = join(sandboxRoot, 'dsh-home');
  const ephemeralRootDir = join(sandboxRoot, 'grassbag-ephemeral');
  const normalWorkspaceDir = join(sandboxRoot, 'my-project');
  mkdirSync(dshHome, { recursive: true });
  mkdirSync(normalWorkspaceDir, { recursive: true });
  t.after(() => {
    rmSync(sandboxRoot, { recursive: true, force: true });
  });

  // Pre-existing attachment from a normal conversation MUST NOT be deleted when ephemeral session closes!
  const preExistingBytes = Buffer.from('pre-existing-shared-attachment-bytes', 'utf8');
  const preExisting = writeFakeAttachment(dshHome, preExistingBytes, 'keep-me.txt');

  const sessionsInDsh = new Map([
    [
      'session-normal-1',
      {
        sessionId: 'session-normal-1',
        title: 'Normal Project Session',
        cwd: normalWorkspaceDir,
        updatedAt: 1000,
      },
    ],
  ]);
  const archivedSessionIds = [];
  const pinnedSessionIds = [];
  const rpcCalls = [];
  let createdSeq = 0;

  const endpoints = new Set([
    'session/list',
    'session/create',
    'session/prompt',
    'session/cancel',
    'session/search',
    'workspace/create',
    'workspace/archiveSession',
    'workspace/unarchiveSession',
    'workspace/unpinSession',
    'fileUploads/upload',
    'terminal/create',
    'terminal/close',
    'job/kill',
  ]);

  const gateway = {
    ready: true,
    peerReady: true,
    has: (ep) => endpoints.has(ep),
    listEndpoints: () => [...endpoints],
    countEndpoints: () => endpoints.size,
    resolvePeer: () => ({ id: 'test-peer' }),
    openRemoteEvents: () => null,
    call: async (ep, args) => {
      rpcCalls.push({ ep, args });
      if (ep === 'session/list') {
        return [...sessionsInDsh.values()];
      }
      if (ep === 'workspace/create') {
        throw new Error('workspace/create MUST NOT be called for ephemeral sessions!');
      }
      if (ep === 'session/create') {
        const sid = `session-ephem-${++createdSeq}`;
        const cwd = args.cwd;
        sessionsInDsh.set(sid, {
          sessionId: sid,
          title: 'Secret Ephemeral Prompt',
          cwd,
          updatedAt: 2000,
        });
        // Simulate DSH writing multi-frame Zstd session log + a spawned child subagent session!
        const slug = `--${String(cwd).replace(/[^a-zA-Z0-9_-]/g, '-')}--`;
        const sessDir = join(dshHome, 'sessions', slug, sid);
        const childSid = `${sid}-subagent-1`;
        const childDir = join(dshHome, 'sessions', slug, childSid);
        mkdirSync(sessDir, { recursive: true });
        mkdirSync(childDir, { recursive: true });
        sessionsInDsh.set(childSid, {
          sessionId: childSid,
          title: 'Secret Child Subagent',
          cwd,
          updatedAt: 2001,
        });
        const toolGeneratedImg = writeFakeAttachment(dshHome, Buffer.from('tool-screenshot-png-bytes'));
        const jsonlLine = `${JSON.stringify({
          seq: 1,
          type: 'tool_result',
          data: { content: [{ type: 'image', attachment: { attachmentId: toolGeneratedImg.hex } }] },
        })}\n`;
        writeFileSync(join(sessDir, 'session.jsonl.zstd'), zstdCompressSync(Buffer.from(jsonlLine, 'utf8')));
        writeFileSync(join(childDir, 'session.jsonl.zstd'), zstdCompressSync(Buffer.from('{"seq":1}\n', 'utf8')));
        return { sessionId: sid, cwd, _toolImgPath: toolGeneratedImg.imgFile };
      }
      if (ep === 'fileUploads/upload') {
        const buf = Buffer.from(args.request.data, 'base64');
        const stored = writeFakeAttachment(dshHome, buf, args.request.name || 'secret.bin');
        return { receiptId: `rcpt-${stored.hex.slice(0, 12)}` };
      }
      if (ep === 'session/prompt') {
        for (const part of [...(args.content ?? []), ...(args.attachments ?? [])]) {
          if (part && part.data) {
            writeFakeAttachment(dshHome, Buffer.from(part.data, 'base64'));
          }
        }
        return { accepted: true };
      }
      if (ep === 'session/search') {
        return [...sessionsInDsh.values()].map((s) => ({
          sessionId: s.sessionId,
          title: s.title,
          cwd: s.cwd,
        }));
      }
      if (ep === 'workspace/archiveSession') {
        if (!archivedSessionIds.includes(args.sessionId)) {
          archivedSessionIds.push(args.sessionId);
        }
        return { ok: true };
      }
      if (ep === 'workspace/unarchiveSession') {
        const idx = archivedSessionIds.indexOf(args.sessionId);
        if (idx >= 0) archivedSessionIds.splice(idx, 1);
        return { ok: true };
      }
      if (ep === 'terminal/create') {
        return { id: args.request?.id || 'term-ephem-1' };
      }
      return { ok: true };
    },
  };

  const ctx = {
    get: (name) => {
      if (name === 'connection') {
        return { admit: () => ({ peer: { id: 'test-peer' } }) };
      }
      if (name === 'workspaceRegistry') {
        return {
          list: () => [{ id: 'ws-main', path: normalWorkspaceDir, title: 'my-project', sessionIds: ['session-normal-1'] }],
          archivedSessionIds,
          pinnedSessionIds,
        };
      }
      return undefined;
    },
  };

  const core = createGbridgeCore(ctx, {
    gateway,
    dshHome,
    ephemeralRootDir,
    ephemeralOrphanTtlMs: 60_000,
  });
  t.after(() => core.dispose());

  // 1. Create ephemeral session -> isolated scratch dir, NO workspace/create!
  const createRes = createHttpRes();
  await core.handleHttp(
    createHttpReq('POST', '/gbridge/v1/sessions', {
      body: {
        ephemeral: true,
        workspaceId: 'ws-main',
        cwd: normalWorkspaceDir,
        title: 'Should Not Persist Title',
      },
    }),
    createRes,
  );
  assert.equal(createRes.statusCode, 201);
  const ephemSession = createRes.json.session;
  const ephemSid = ephemSession.sessionId;
  const ephemCwd = ephemSession.cwd;
  assert.equal(ephemSession.ephemeral, true);
  assert.ok(ephemCwd.includes('grassbag-ephemeral') && ephemCwd.includes('ephem-'));
  assert.ok(existsSync(ephemCwd));
  assert.equal(rpcCalls.some((c) => c.ep === 'workspace/create'), false);
  assert.equal(rpcCalls.some((c) => c.ep === 'session/rename'), false);

  // Simulate AI writing files into the temporary session's working directory + opening a terminal.
  const generatedSecretFile = join(ephemCwd, 'secret-report.md');
  writeFileSync(generatedSecretFile, '# Top Secret Ephemeral Report\n');
  assert.equal(existsSync(generatedSecretFile), true);

  const termRes = createHttpRes();
  await core.handleHttp(
    createHttpReq('POST', '/gbridge/v1/terminals', {
      body: { sessionId: ephemSid, id: 'term-ephem-1' },
    }),
    termRes,
  );
  assert.equal(termRes.statusCode, 201);

  // 2. Upload a new binary attachment + pre-existing attachment + inline image!
  const uploadedBytes = Buffer.from('ephemeral-uploaded-document-pdf-bytes', 'utf8');
  const uploadedHex = createHash('sha256').update(uploadedBytes).digest('hex').toLowerCase();
  const uploadRes = createHttpRes();
  await core.handleHttp(
    createHttpReq('POST', `/gbridge/v1/uploads?sessionId=${encodeURIComponent(ephemSid)}&filename=secret.pdf`, {
      rawBody: uploadedBytes,
      headers: { 'content-type': 'application/pdf' },
    }),
    uploadRes,
  );
  assert.equal(uploadRes.statusCode, 200);
  const uploadedObjPath = join(dshHome, 'attachments', 'v1', 'file-objects', uploadedHex.slice(0, 2), uploadedHex);
  assert.equal(existsSync(uploadedObjPath), true);

  // Also upload the pre-existing shared bytes in ephemeral chat -> must NOT delete pre-existing blob on teardown!
  const sharedUploadRes = createHttpRes();
  await core.handleHttp(
    createHttpReq('POST', `/gbridge/v1/uploads?sessionId=${encodeURIComponent(ephemSid)}&filename=keep-me.txt`, {
      rawBody: preExistingBytes,
      headers: { 'content-type': 'text/plain' },
    }),
    sharedUploadRes,
  );
  assert.equal(sharedUploadRes.statusCode, 200);

  // Send message with inline base64 PNG image
  const inlineImgBytes = Buffer.from('ephemeral-inline-camera-photo-bytes', 'utf8');
  const inlineImgHex = createHash('sha256').update(inlineImgBytes).digest('hex').toLowerCase();
  const msgRes = createHttpRes();
  await core.handleHttp(
    createHttpReq('POST', `/gbridge/v1/sessions/${encodeURIComponent(ephemSid)}/messages`, {
      body: {
        text: 'Analyze this private photo',
        attachments: [
          {
            name: 'photo.png',
            mimeType: 'image/png',
            data: inlineImgBytes.toString('base64'),
          },
        ],
      },
    }),
    msgRes,
  );
  assert.equal(msgRes.statusCode, 200);
  const inlineImgPath = join(dshHome, 'attachments', 'v1', 'objects', inlineImgHex.slice(0, 2), inlineImgHex);
  assert.equal(existsSync(inlineImgPath), true);

  // 3. Verify ephemeral session & scratch workspace are 100% hidden from listings, bootstrap, overview & search!
  for (const checkPath of [
    '/gbridge/v1/sessions?includeArchived=true',
    '/gbridge/v1/bootstrap',
    '/gbridge/v1/overview',
    '/gbridge/v1/workspaces',
    '/gbridge/v1/sessions/search?q=Secret',
  ]) {
    const r = createHttpRes();
    await core.handleHttp(createHttpReq('GET', checkPath), r);
    assert.equal(r.statusCode, 200);
    const bodyText = r.rawBody.toString('utf8');
    assert.equal(bodyText.includes(ephemSid), false, `${checkPath} leaked ephemeral session ID`);
    assert.equal(bodyText.includes('grassbag-ephemeral'), false, `${checkPath} leaked ephemeral scratch path`);
    if (checkPath === '/gbridge/v1/overview') {
      assert.equal(r.json.sessionsCount, 1);
    }
  }

  // Verify StreamHub suppresses public `host` channel broadcasts for `api-session/*` on ephemeral sessions!
  const seqBefore = core.hub.seq;
  core.hub._handleHostEventFrame({
    type: 'emit',
    event: 'api-session/updated',
    args: [{ sessionId: ephemSid, cwd: ephemCwd }],
  });
  assert.equal(core.hub.seq, seqBefore);

  // Verify forking an ephemeral session is rejected cleanly.
  const forkRes = createHttpRes();
  await core.handleHttp(
    createHttpReq('POST', `/gbridge/v1/sessions/${encodeURIComponent(ephemSid)}/fork`, { body: {} }),
    forkRes,
  );
  assert.equal(forkRes.statusCode, 400);

  // 4. Close the ephemeral session -> 100% physical deletion of session logs, child subagent logs,
  //    scratch directory files, uploaded attachments, inline images, and tool-generated screenshot!
  const delRes = createHttpRes();
  await core.handleHttp(
    createHttpReq('DELETE', `/gbridge/v1/sessions/${encodeURIComponent(ephemSid)}?ephemeral=true`),
    delRes,
  );
  assert.equal(delRes.statusCode, 200);
  assert.equal(delRes.json.ephemeral, true);
  assert.equal(delRes.json.purged.purged, true);

  assert.equal(existsSync(ephemCwd), false, 'ephemeral scratch workDir must be physically deleted');
  assert.equal(existsSync(generatedSecretFile), false, 'files inside ephemeral workDir must be deleted');
  assert.equal(existsSync(uploadedObjPath), false, 'ephemeral uploaded file blob must be deleted');
  assert.equal(
    existsSync(join(dshHome, 'attachments', 'v1', 'files', uploadedHex.slice(0, 2), uploadedHex)),
    false,
    'ephemeral uploaded file symlink dir must be deleted',
  );
  assert.equal(existsSync(inlineImgPath), false, 'ephemeral inline image blob must be deleted');
  assert.equal(existsSync(ephemSession._toolImgPath), false, 'tool-generated screenshot blob must be deleted');
  assert.equal(existsSync(join(dshHome, 'sessions')), true);
  // Neither main ephemeral session nor child subagent session directories may remain on disk!
  const remainingSlugs = existsSync(join(dshHome, 'sessions'))
    ? (await import('node:fs/promises')).readdir(join(dshHome, 'sessions'))
    : [];
  assert.deepEqual(await remainingSlugs, []);
  // Pre-existing shared attachment MUST remain untouched!
  assert.equal(existsSync(preExisting.objFile), true, 'pre-existing attachment must NOT be deleted');
  // `archivedSessionIds` must be scrubbed clean (zero residual UUIDs)!
  assert.deepEqual(archivedSessionIds, []);
  // Session PTY terminal was automatically closed!
  assert.equal(rpcCalls.some((c) => c.ep === 'terminal/close' && c.args?.id === 'term-ephem-1'), true);
});

test('boot crash-recovery sweep shreds orphaned dead-PID ephemeral artifacts and orphan TTL sweeps abandoned WS sessions', async (t) => {
  const sandboxRoot = mkdtempSync(join(tmpdir(), 'gb-ephem-crash-'));
  const dshHome = join(sandboxRoot, 'dsh-home');
  const ephemeralRootDir = join(sandboxRoot, 'grassbag-ephemeral');
  const registryDir = join(ephemeralRootDir, '.registry');
  const orphanToken = 'ephem-deadbeef-1111-2222-3333';
  const orphanWorkDir = join(ephemeralRootDir, orphanToken);
  const orphanSessionDir = join(dshHome, 'sessions', `--tmp-${orphanToken}--`, 'session-crashed-1');
  mkdirSync(registryDir, { recursive: true });
  mkdirSync(orphanWorkDir, { recursive: true });
  mkdirSync(orphanSessionDir, { recursive: true });
  t.after(() => {
    rmSync(sandboxRoot, { recursive: true, force: true });
  });

  writeFileSync(join(orphanWorkDir, 'crashed-artifact.txt'), 'secret');
  writeFileSync(join(orphanSessionDir, 'session.jsonl'), '{"seq":1}\n');
  const crashedAtt = writeFakeAttachment(dshHome, Buffer.from('crashed-ephem-attachment', 'utf8'), 'crash.txt');

  // Simulate registry marker left behind by a dead PID (`99999999`).
  writeFileSync(
    join(registryDir, `${orphanToken}.json`),
    JSON.stringify({
      v: 1,
      pid: 99999999,
      bootId: 'old-dead-boot',
      sessionId: 'session-crashed-1',
      workDir: orphanWorkDir,
      token: orphanToken,
      dshHome,
      createdAtMs: Date.now() - 10_000,
      createdDigests: [crashedAtt.hex],
    }),
  );

  const gateway = {
    ready: true,
    peerReady: true,
    has: (ep) => ep === 'session/create' || ep === 'session/list' || ep === 'session/delete',
    listEndpoints: () => ['session/create', 'session/list', 'session/delete'],
    countEndpoints: () => 3,
    resolvePeer: () => ({ id: 'peer' }),
    openRemoteEvents: () => null,
    call: async (ep, args) => {
      if (ep === 'session/create') return { sessionId: 'session-ttl-1', cwd: args.cwd };
      if (ep === 'session/list') return [];
      return { ok: true };
    },
  };

  // Booting `createGbridgeCore` immediately sweeps the dead-PID orphan!
  const core = createGbridgeCore(
    {
      get: (name) => (name === 'connection' ? { admit: () => ({ peer: { id: 'peer' } }) } : undefined),
    },
    {
      gateway,
      dshHome,
      ephemeralRootDir,
      ephemeralOrphanTtlMs: 35,
    },
  );
  t.after(() => core.dispose());

  assert.equal(existsSync(orphanWorkDir), false);
  assert.equal(existsSync(orphanSessionDir), false);
  assert.equal(existsSync(crashedAtt.objFile), false);

  // Create an ephemeral session that never attaches a WS subscriber -> auto-purges after 35ms orphan TTL!
  const createRes = createHttpRes();
  await core.handleHttp(
    createHttpReq('POST', '/gbridge/v1/sessions', { body: { ephemeral: true } }),
    createRes,
  );
  assert.equal(createRes.statusCode, 201);
  const ttlWorkDir = createRes.json.session.cwd;
  writeFileSync(join(ttlWorkDir, 'unsubscribed.txt'), 'temp');
  assert.equal(existsSync(ttlWorkDir), true);

  await new Promise((r) => setTimeout(r, 90));
  assert.equal(existsSync(ttlWorkDir), false, 'abandoned unsubscribed ephemeral session must auto-purge');
});
