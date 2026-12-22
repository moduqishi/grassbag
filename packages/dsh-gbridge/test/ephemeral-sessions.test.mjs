import test from 'node:test';
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { createHash } from 'node:crypto';
import { existsSync, mkdirSync, mkdtempSync, readdirSync, readFileSync, renameSync, rmSync, symlinkSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { Readable } from 'node:stream';
import { zstdCompressSync } from 'node:zlib';

import { createGbridgeCore } from '../lib/index.js';
import { offlineDsh } from './dsh-test-context.mjs';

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
  const ordinarySibling = join(dshHome, 'sessions', `--tmp-${orphanToken}--`, 'normal-keep');
  mkdirSync(ordinarySibling, { recursive: true });
  writeFileSync(join(ordinarySibling, 'ordinary.jsonl'), 'keep');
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
  assert.equal(existsSync(join(ordinarySibling, 'ordinary.jsonl')), true, 'crash recovery must preserve unrelated siblings');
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

test('real DSH strict Zod codecs (zero jsonSchema): temporary chat prompt, follow, page, api-session/error & scratch file preview work end-to-end', async (t) => {
  const sandboxRoot = mkdtempSync(join(tmpdir(), 'gb-ephem-strict-zod-'));
  const dshHome = join(sandboxRoot, 'dsh-home');
  const unwritableRoot = join(sandboxRoot, 'blocked-file-not-dir');
  mkdirSync(dshHome, { recursive: true });
  writeFileSync(unwritableRoot, 'not-a-directory');
  t.after(() => {
    rmSync(sandboxRoot, { recursive: true, force: true });
  });

  // Mimic real `@deepseek-ai/dsh-typert-generator` strict Zod codecs (`codec.create()`, NO `.jsonSchema`!).
  const makeZodField = (optional = false) => ({
    isOptional: () => optional,
  });
  const makeStrictZodCodec = (typeSymbol, shapeObj, validateFn) => ({
    mode: 'strict',
    typeSymbol,
    create: () => ({
      shape: shapeObj,
      parse: (val) => {
        validateFn(val);
        return val;
      },
    }),
  });

  const strictDescriptors = new Map([
    [
      'session/create',
      {
        namespace: 'session',
        method: 'create',
        parameters: [
          {
            name: 'request',
            wire: 'request',
            source: 'json',
            codec: makeStrictZodCodec(
              '@deepseek-ai/dsh-api-session-controller/types#SessionCreateRequest',
              {
                workspaceId: makeZodField(true),
                cwd: makeZodField(true),
                sessionId: makeZodField(true),
                agentPreset: makeZodField(true),
              },
              (v) => {
                assert.equal(typeof v, 'object');
              },
            ),
          },
        ],
      },
    ],
    [
      'session/prompt',
      {
        namespace: 'session',
        method: 'prompt',
        parameters: [
          {
            name: 'request',
            wire: 'request',
            source: 'json',
            codec: makeStrictZodCodec(
              '@deepseek-ai/dsh-api-session-controller/types#SessionPromptRequest',
              {
                requestId: makeZodField(false),
                sessionId: makeZodField(false),
                mode: makeZodField(false),
                content: makeZodField(false),
                clientTimeZone: makeZodField(true),
              },
              (v) => {
                assert.equal(typeof v?.requestId, 'string', 'session/prompt requires requestId');
                assert.equal(typeof v?.sessionId, 'string', 'session/prompt requires sessionId');
                assert.ok(v?.mode === 'queue' || v?.mode === 'steer', `invalid mode: ${v?.mode}`);
                assert.ok(Array.isArray(v?.content) && v.content.length > 0, 'session/prompt requires content[]');
                assert.equal(Object.hasOwn(v, 'text'), false, 'session/prompt must NOT send legacy text field');
              },
            ),
          },
        ],
      },
    ],
    [
      'session/follow',
      {
        namespace: 'session',
        method: 'follow',
        mode: 'stream',
        parameters: [
          {
            name: 'request',
            wire: 'request',
            source: 'json',
            codec: makeStrictZodCodec(
              '@deepseek-ai/dsh-api-session-controller/types#SessionFollowRequest',
              {
                address: makeZodField(false),
                assistantStream: makeZodField(true),
                maxMessages: makeZodField(true),
                turnWindow: makeZodField(true),
              },
              (v) => {
                assert.equal(v?.address?.kind, 'session', 'session/follow requires address.kind=session');
                assert.equal(typeof v?.address?.sessionId, 'string');
                assert.equal(Object.hasOwn(v, 'activate'), false, 'session/follow must NOT send undeclared activate');
              },
            ),
          },
        ],
      },
    ],
    [
      'session/page',
      {
        namespace: 'session',
        method: 'page',
        parameters: [
          {
            name: 'request',
            wire: 'request',
            source: 'json',
            codec: makeStrictZodCodec(
              '@deepseek-ai/dsh-api-session-controller/types#SessionPageRequest',
              {
                address: makeZodField(false),
                throughSeq: makeZodField(false),
                beforeSeq: makeZodField(true),
                maxMessages: makeZodField(true),
                turnWindow: makeZodField(true),
              },
              (v) => {
                assert.equal(v?.address?.kind, 'session', 'session/page requires address');
                assert.equal(Number.isSafeInteger(v?.throughSeq), true, 'session/page requires integer throughSeq');
              },
            ),
          },
        ],
      },
    ],
  ]);

  let lastFollowReq = null;
  let lastPromptReq = null;
  let lastPageReq = null;

  const typertGateway = {
    claimsEndpoint: (ep) => strictDescriptors.has(ep) || ep === 'session/projections' || ep === 'session/list',
    collectSrcClaims: () => [...strictDescriptors.keys(), 'session/projections', 'session/list'],
    operatorPeer: () => ({ id: 'strict-peer' }),
    async dispatchRpc(ep, payload) {
      const desc = strictDescriptors.get(ep);
      if (desc) {
        const param = desc.parameters[0];
        assert.ok(Object.hasOwn(payload.args, param.wire), `${ep} missing wire ${param.wire}`);
        param.codec.create().parse(payload.args[param.wire]);
      }
      if (ep === 'session/create') {
        const req = payload.args.request;
        // Simulate first cwd failure if under unwritable root, succeeding on fallback root!
        if (String(req.cwd || '').startsWith(unwritableRoot)) {
          return {
            ok: false,
            error: { code: 'gateway/internal', message: 'ENOENT: failed to ensure project directory' },
          };
        }
        return { ok: true, value: { sessionId: 'ephem-strict-1' } };
      }
      if (ep === 'session/prompt') {
        lastPromptReq = payload.args.request;
        return { ok: true, value: { accepted: true } };
      }
      if (ep === 'session/projections') {
        return { ok: true, value: { asOfSeq: 3, values: {} } };
      }
      if (ep === 'session/page') {
        lastPageReq = payload.args.request;
        return { ok: true, value: { records: [], hasMore: false } };
      }
      if (ep === 'session/list') {
        return { ok: true, value: [] };
      }
      return { ok: true, value: {} };
    },
    async stream({ namespace, method, args }) {
      const ep = `${namespace}/${method}`;
      const desc = strictDescriptors.get(ep);
      if (desc) {
        const param = desc.parameters[0];
        assert.ok(Object.hasOwn(args, param.wire), `${ep} stream missing wire ${param.wire}`);
        param.codec.create().parse(args[param.wire]);
      }
      if (ep === 'session/follow') {
        lastFollowReq = args.request;
        return (async function* () {
          yield {
            type: 'snapshot',
            header: { id: args.request.address.sessionId, version: 4, createdAt: 1, isSeeded: false },
            cursor: -1,
            records: [],
            hasMore: false,
            projections: { asOfSeq: -1, values: {} },
          };
        })();
      }
      return (async function* () {})();
    },
  };

  const prevEnvRoot = process.env.GBRIDGE_EPHEMERAL_ROOT;
  process.env.GBRIDGE_EPHEMERAL_ROOT = unwritableRoot;
  t.after(() => {
    if (prevEnvRoot === undefined) delete process.env.GBRIDGE_EPHEMERAL_ROOT;
    else process.env.GBRIDGE_EPHEMERAL_ROOT = prevEnvRoot;
  });

  const ctx = {
    get: (k) => {
      if (k === 'typertGateway') return typertGateway;
      if (k === 'typert') {
        return {
          local: {
            get: (ep) => strictDescriptors.get(ep),
            list: () => [...strictDescriptors.values()],
          },
        };
      }
      if (k === 'connection') return { operator: { id: 'strict-peer' }, admit: () => ({ peer: { id: 'strict-peer' } }) };
      if (k === 'workspaceRegistry') return { list: () => [], archivedSessionIds: [], pinnedSessionIds: [] };
      return undefined;
    },
  };

  const core = createGbridgeCore(ctx, {
    dshHome,
    ephemeralOrphanTtlMs: 60_000,
  });
  t.after(() => core.dispose());

  // 1. Create temporary session -> automatically falls back to `<dshHome>/.grassbag-ephemeral/ephem-*`!
  const createRes = createHttpRes();
  await core.handleHttp(
    createHttpReq('POST', '/gbridge/v1/sessions', { body: { ephemeral: true } }),
    createRes,
  );
  assert.equal(createRes.statusCode, 201);
  const ephemSid = createRes.json.session.sessionId;
  const ephemCwd = createRes.json.session.cwd;
  assert.equal(ephemSid, 'ephem-strict-1');
  assert.ok(ephemCwd.includes('.grassbag-ephemeral'), `expected fallback root in ${ephemCwd}`);
  writeFileSync(join(ephemCwd, 'sandbox-note.md'), '# Scratch File Preview OK\n');

  // 2. Send prompt -> uses strict `{ requestId, sessionId, mode: 'queue', content: [...] }` envelope!
  const promptRes = createHttpRes();
  await core.handleHttp(
    createHttpReq('POST', `/gbridge/v1/sessions/${ephemSid}/messages`, {
      body: { text: '你好，临时聊天测试', clientRequestId: 'turn-ephem-1' },
    }),
    promptRes,
  );
  assert.equal(promptRes.statusCode, 200);
  assert.equal(lastPromptReq?.sessionId, ephemSid);
  assert.equal(lastPromptReq?.mode, 'queue');
  assert.deepEqual(lastPromptReq?.content, [{ type: 'text', text: '你好，临时聊天测试' }]);

  // 3. Subscribe `session:<ephemSid>` -> opens `session/follow` with `{ address, assistantStream: true }`!
  const wsFrames = [];
  const fakeWs = {
    closed: false,
    socket: { writableLength: 0 },
    on() {},
    ping() {},
    close() { this.closed = true; },
    terminate() { this.closed = true; },
    sendJson(obj) { wsFrames.push(obj); },
    sendText(raw) { wsFrames.push(JSON.parse(raw)); },
  };
  core.hub.attachClient(fakeWs);
  core.hub._onClientMessage(
    [...core.hub.clients.values()][0],
    {
      op: 'hello',
      v: 1,
      clientId: 'ephem-ws-1',
      coalesceMs: 0,
      channels: ['host', `session:${ephemSid}`],
    },
  );
  await new Promise((r) => setTimeout(r, 30));
  assert.deepEqual(lastFollowReq, {
    address: { kind: 'session', sessionId: ephemSid },
    assistantStream: true,
  });

  // 4. `api-session/error` & `api-session/status` deliver to `session:<ephemSid>` WITHOUT leaking on `host`!
  core.hub._handleHostEventFrame({
    type: 'emit',
    event: 'api-session/status',
    args: [ephemSid, true],
  });
  core.hub._handleHostEventFrame({
    type: 'emit',
    event: 'api-session/error',
    args: [ephemSid, 'Model API key invalid'],
  });
  assert.equal(
    wsFrames.some((f) => f.channel === 'host' && JSON.stringify(f).includes(ephemSid)),
    false,
    'host channel must never leak ephemeral session ID',
  );
  assert.equal(
    wsFrames.some((f) => f.channel === `session:${ephemSid}` && f.type === 'session.status' && f.data?.running === true),
    true,
    'session:<id> must receive session.status for ephemeral session',
  );
  assert.equal(
    wsFrames.some((f) => f.channel === `session:${ephemSid}` && f.type === 'turn.error' && f.data?.message === 'Model API key invalid'),
    true,
    'session:<id> must receive turn.error when api-session/error fires',
  );

  // 5. `GET /sessions/:id/turns` supplies `address` + required `throughSeq`!
  const turnsRes = createHttpRes();
  await core.handleHttp(createHttpReq('GET', `/gbridge/v1/sessions/${ephemSid}/turns`), turnsRes);
  assert.equal(turnsRes.statusCode, 200);
  assert.equal(lastPageReq?.address?.sessionId, ephemSid);
  assert.equal(lastPageReq?.throughSeq, 3);

  // 6. File preview inside active ephemeral scratch dir succeeds while arbitrary `/tmp` remains 403!
  const fileRes = createHttpRes();
  await core.handleHttp(
    createHttpReq('GET', `/gbridge/v1/workspaces/${ephemSid}/files/read?path=sandbox-note.md`),
    fileRes,
  );
  assert.equal(fileRes.statusCode, 200);
  assert.ok(String(fileRes.json?.file?.text || '').includes('Scratch File Preview OK'));

  const outsideTmpRes = createHttpRes();
  await core.handleHttp(
    createHttpReq('GET', `/gbridge/v1/workspaces/${encodeURIComponent(sandboxRoot)}/files/tree`),
    outsideTmpRes,
  );
  assert.equal(outsideTmpRes.statusCode, 403);
});

test('DELETE /sessions/:id physically deletes persistent session files, child subagent transcripts & exclusive attachments while preserving workspace cwd and shared attachments', async (t) => {
  const sandboxRoot = mkdtempSync(join(tmpdir(), 'gb-perm-del-test-'));
  const dshHome = join(sandboxRoot, 'dsh-home');
  const projectDir = join(sandboxRoot, 'user-project');
  mkdirSync(dshHome, { recursive: true });
  mkdirSync(projectDir, { recursive: true });
  const userProjectFile = join(projectDir, 'important.ts');
  writeFileSync(userProjectFile, 'export const keep = true;\n', 'utf8');
  t.after(() => {
    rmSync(sandboxRoot, { recursive: true, force: true });
  });

  // 1. Exclusive attachment (only referenced by `sess-to-delete`) -> MUST be deleted!
  const exclusiveAtt = writeFakeAttachment(dshHome, Buffer.from('exclusive-chat-screenshot-bytes'), 'shot.png');
  // 2. Shared attachment (referenced by BOTH `sess-to-delete` and surviving `sess-keep`) -> MUST be preserved!
  const sharedAtt = writeFakeAttachment(dshHome, Buffer.from('shared-fork-attachment-bytes'), 'shared.png');

  const slug = `--${projectDir.replace(/[^a-zA-Z0-9_-]/g, '-')}--`;
  const delDir = join(dshHome, 'sessions', slug, 'sess-to-delete');
  const childSubDir = join(dshHome, 'sessions', slug, 'subagent-of-deleted');
  const keepDir = join(dshHome, 'sessions', slug, 'sess-keep');
  mkdirSync(delDir, { recursive: true });
  mkdirSync(childSubDir, { recursive: true });
  mkdirSync(keepDir, { recursive: true });

  const delTranscript = [
    JSON.stringify({
      seq: 1,
      type: 'user/message',
      data: {
        message: {
          content: [
            { type: 'image', attachment: { attachmentId: exclusiveAtt.hex } },
            { type: 'image', attachment: { attachmentId: sharedAtt.hex } },
          ],
        },
      },
    }),
    JSON.stringify({
      seq: 2,
      type: 'tool/result',
      data: { subagentSessionId: 'subagent-of-deleted' },
    }),
  ].join('\n') + '\n';
  writeFileSync(join(delDir, 'events.jsonl.zstd'), zstdCompressSync(Buffer.from(delTranscript, 'utf8')));
  writeFileSync(join(childSubDir, 'events.jsonl'), `${JSON.stringify({ seq: 1, type: 'turn/end' })}\n`, 'utf8');
  writeFileSync(
    join(keepDir, 'events.jsonl.zstd'),
    zstdCompressSync(
      Buffer.from(
        `${JSON.stringify({
          seq: 1,
          type: 'user/message',
          data: { message: { content: [{ type: 'image', attachment: { attachmentId: sharedAtt.hex } }] } },
        })}\n`,
        'utf8',
      ),
    ),
  );

  const archivedIds = new Set();
  const pinnedIds = new Set(['sess-to-delete', 'sess-keep']);
  const wsSessionIds = ['sess-to-delete', 'subagent-of-deleted', 'sess-keep'];
  const sessionsInMemory = [
    { sessionId: 'sess-to-delete', title: 'Delete Me', cwd: projectDir, updatedAt: 100 },
    { sessionId: 'subagent-of-deleted', title: 'Child Subagent', cwd: projectDir, parentSessionId: 'sess-to-delete', updatedAt: 101 },
    { sessionId: 'sess-keep', title: 'Surviving Chat', cwd: projectDir, updatedAt: 200 },
  ];

  const endpoints = new Set([
    'session/list',
    'session/cancel',
    'workspace/archiveSession',
    'workspace/unarchiveSession',
    'workspace/unpinSession',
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
      if (ep === 'session/list') return sessionsInMemory;
      if (ep === 'workspace/archiveSession') {
        archivedIds.add(args.sessionId);
        return { ok: true };
      }
      if (ep === 'workspace/unarchiveSession') {
        archivedIds.delete(args.sessionId);
        return { ok: true };
      }
      if (ep === 'workspace/unpinSession') {
        pinnedIds.delete(args.sessionId);
        return { ok: true };
      }
      return { ok: true };
    },
  };
  const fakeWorkspace = {
    workspaceId: 'ws-1',
    name: 'user-project',
    rootDir: projectDir,
    sessionIds: wsSessionIds,
    detachSession(sid) {
      const idx = this.sessionIds.indexOf(sid);
      if (idx >= 0) this.sessionIds.splice(idx, 1);
    },
  };
  const ctx = {
    get(key) {
      if (key === 'connection') {
        return { admit: () => ({ peer: { id: 'test-peer' } }) };
      }
      if (key === 'workspaceRegistry') {
        return {
          list: () => [fakeWorkspace],
          archivedSessionIds: [...archivedIds],
          pinnedSessionIds: [...pinnedIds],
        };
      }
      return undefined;
    },
  };

  const core = createGbridgeCore(ctx, {
    gateway,
    dshHome,
    ephemeralRootDir: join(sandboxRoot, 'ephem'),
    ephemeralOrphanTtlMs: 60_000,
  });
  t.after(() => core.dispose());

  const delRes = createHttpRes();
  await core.handleHttp(createHttpReq('DELETE', '/gbridge/v1/sessions/sess-to-delete'), delRes);
  assert.equal(delRes.statusCode, 200);
  assert.equal(delRes.json?.deleted, true);
  assert.equal(delRes.json?.purged?.deletedSessionDirs, 2);
  assert.equal(delRes.json?.purged?.deletedAttachments, 1);

  // Deleted session directory AND its child subagent directory are physically gone from disk:
  assert.equal(existsSync(delDir), false, 'deleted session directory must be physically removed');
  assert.equal(existsSync(childSubDir), false, 'child subagent session directory must be physically removed');
  // Exclusive attachment blob + symlink dir are physically gone:
  assert.equal(existsSync(exclusiveAtt.objFile), false, 'exclusive attachment blob must be removed');
  assert.equal(existsSync(exclusiveAtt.filesDir), false, 'exclusive attachment symlink dir must be removed');

  // Surviving session, shared attachment, and user project workspace files remain 100% intact!
  assert.equal(existsSync(keepDir), true, 'surviving session directory must remain intact');
  assert.equal(existsSync(sharedAtt.objFile), true, 'shared attachment referenced by surviving session must remain intact');
  assert.equal(existsSync(userProjectFile), true, 'user workspace files must NEVER be touched');

  // Deleted session is NOT left behind in archived list, pinned list, workspaceRegistry, or GET /sessions?includeArchived=true!
  assert.equal(archivedIds.has('sess-to-delete'), false);
  assert.equal(pinnedIds.has('sess-to-delete'), false);
  assert.equal(wsSessionIds.includes('sess-to-delete'), false);

  const listRes = createHttpRes();
  await core.handleHttp(createHttpReq('GET', '/gbridge/v1/sessions?includeArchived=true'), listRes);
  assert.equal(listRes.statusCode, 200);
  const remainingIds = (listRes.json?.sessions ?? []).map((s) => s.sessionId);
  assert.deepEqual(remainingIds, ['sess-keep']);
});

test('completeness audit: ephemeral purge protects shared attachments, clears session_projcache, ignores symlink cycles, survives Cordis hot-reload, and an unattended timed question stays host-owned', async (t) => {
  const sandboxRoot = mkdtempSync(join(tmpdir(), 'gb-audit-complete-'));
  const dshHome = join(sandboxRoot, 'dsh-home');
  const ephemRoot = join(sandboxRoot, 'ephem');
  mkdirSync(dshHome, { recursive: true });
  t.after(() => rmSync(sandboxRoot, { recursive: true, force: true }));

  const sharedBytes = Buffer.from('shared-across-temp-and-normal-chat');
  const exclusiveBytes = Buffer.from('exclusive-to-temp-chat-only');

  let openStreamCalledWith = null;
  let hostEventsResolve = null;
  const gateway = {
    ready: true,
    resolvePeer: () => ({ id: 'peer-1' }),
    has: (ep) => [
      'session/create',
      'session/list',
      'session/cancel',
      'workspace/archiveSession',
      'workspace/unarchiveSession',
      'workspace/unpinSession',
      'userQuestions/attachWait',
    ].includes(ep),
    call: async (ep) => {
      if (ep === 'session/create') return { sessionId: 'ephem-shared-att-1' };
      if (ep === 'session/list') return { items: [] };
      return { ok: true };
    },
    openRemoteEvents: () => (async function* () {
      yield {
        type: 'request',
        event: 'user-questions/request',
        eventId: 'uq-timed-1',
        agentId: 'sess-normal-keep',
        request: {
          sessionId: 'sess-normal-keep',
          questions: [{ question: 'Pick one?' }],
          wait: { timed: true, callId: 'call-timed-99' },
        },
      };
      await new Promise((r) => { hostEventsResolve = r; });
    })(),
    openStream: async (ep, args) => {
      if (ep === 'userQuestions/attachWait') {
        openStreamCalledWith = args;
        return (async function* () {
          yield { ok: true };
        })();
      }
      return (async function* () {})();
    },
  };

  const ctx = {
    get: (k) => (k === 'connection' ? { operator: { id: 'peer-1' }, admit: () => ({ peer: { id: 'peer-1' } }) } : undefined),
  };

  const core1 = createGbridgeCore(ctx, {
    gateway,
    dshHome,
    ephemeralRootDir: ephemRoot,
    ephemeralOrphanTtlMs: 60_000,
  });

  // 1. Relaying a question with no connected UI must not suspend DSH's timer.
  core1.hub.startHostEventPump();
  await new Promise((r) => setImmediate(r));
  const [question] = core1.hub.listPendingInteractions();
  assert.equal(question.id, 'uq-timed-1');
  assert.deepEqual(question.payload.wait, { timed: true, callId: 'call-timed-99' });
  assert.equal(openStreamCalledWith, null);

  // 2. Create Temporary Chat and track both a shared attachment and an exclusive attachment BEFORE write
  const createRes = createHttpRes();
  await core1.handleHttp(createHttpReq('POST', '/gbridge/v1/sessions', { body: { ephemeral: true } }), createRes);
  assert.equal(createRes.statusCode, 201);
  const ephemSid = createRes.json.session.sessionId;
  const ephemCwd = createRes.json.session.cwd;

  core1.ephemeralSessions.trackAttachmentBuffer(ephemSid, sharedBytes);
  core1.ephemeralSessions.trackAttachmentBuffer(ephemSid, exclusiveBytes);

  const sharedAtt = writeFakeAttachment(dshHome, sharedBytes, 'shared.txt');
  const exclusiveAtt = writeFakeAttachment(dshHome, exclusiveBytes, 'exclusive.txt');

  // Surviving persistent session also references `sharedAtt.hex`, and ephemeral dir contains a symlink loop + projcache!
  const normalDir = join(dshHome, 'sessions', 'proj-slug', 'sess-normal-keep');
  const ephemSessionDir = join(dshHome, 'sessions', 'ephem-slug', ephemSid);
  const projCacheDir = join(dshHome, 'storages', 'session_projcache', 'sessions');
  mkdirSync(normalDir, { recursive: true });
  mkdirSync(ephemSessionDir, { recursive: true });
  mkdirSync(projCacheDir, { recursive: true });
  writeFileSync(join(normalDir, '0.jsonl'), JSON.stringify({ attachmentId: sharedAtt.hex }) + '\n');
  writeFileSync(join(ephemSessionDir, '0.jsonl'), JSON.stringify({ attachmentId: exclusiveAtt.hex }) + '\n');
  symlinkSync(ephemSessionDir, join(ephemSessionDir, 'cycle-loop'));
  const projCacheFile = join(projCacheDir, `${ephemSid}.json`);
  writeFileSync(projCacheFile, JSON.stringify({ sessionId: ephemSid }));

  // 3. Simulate Cordis hot-reload: `core1.dispose({ preserveActiveEphemeral: true })` -> `core2` adopts active Temporary Chat!
  hostEventsResolve?.();
  core1.dispose({ preserveActiveEphemeral: true });
  assert.equal(existsSync(ephemCwd), true, 'Cordis hot-reload must NOT shred active Temporary Chat workspace');

  const core2 = createGbridgeCore(ctx, {
    gateway,
    dshHome,
    ephemeralRootDir: ephemRoot,
    ephemeralOrphanTtlMs: 60_000,
  });
  t.after(() => core2.dispose());
  assert.equal(core2.ephemeralSessions.isEphemeralSession(ephemSid), true);
  assert.equal(existsSync(ephemCwd), true);

  // 4. Purge Temporary Chat on `core2`: exclusive attachment + projcache + scratch dir are shredded, shared attachment survives!
  const delRes = createHttpRes();
  await core2.handleHttp(createHttpReq('DELETE', `/gbridge/v1/sessions/${ephemSid}?ephemeral=true`), delRes);
  assert.equal(delRes.statusCode, 200);
  assert.equal(existsSync(ephemCwd), false);
  assert.equal(existsSync(ephemSessionDir), false);
  assert.equal(existsSync(projCacheFile), false, 'DSH session_projcache entry must be deleted');
  assert.equal(existsSync(exclusiveAtt.objFile), false, 'exclusive ephemeral attachment must be shredded');
  assert.equal(existsSync(sharedAtt.objFile), true, 'shared attachment referenced by normal session must NOT be deleted');
});

test('POST /sessions/:id/fork with replaceEphemeral=true rolls back Temporary Chat in place without leaking old transcript or workspace', async (t) => {
  const sandboxRoot = mkdtempSync(join(tmpdir(), 'gbridge-ephem-fork-replace-'));
  const dshHome = join(sandboxRoot, 'dsh-home');
  const ephemRoot = join(sandboxRoot, 'ephem');
  mkdirSync(dshHome, { recursive: true });
  t.after(() => rmSync(sandboxRoot, { recursive: true, force: true }));

  const forkCalls = [];
  const gateway = {
    ready: true,
    peerReady: true,
    countEndpoints: () => 8,
    listEndpoints: () => [
      'session/create',
      'session/list',
      'session/fork',
      'session/cancel',
      'workspace/archiveSession',
      'workspace/unarchiveSession',
      'workspace/unpinSession',
    ],
    resolvePeer: () => ({ id: 'peer-1' }),
    openRemoteEvents: () => null,
    has: (ep) => [
      'session/create',
      'session/list',
      'session/fork',
      'session/cancel',
      'workspace/archiveSession',
      'workspace/unarchiveSession',
      'workspace/unpinSession',
    ].includes(ep),
    call: async (ep, args) => {
      if (ep === 'session/create') return { sessionId: 'ephem-orig-1' };
      if (ep === 'session/fork') {
        forkCalls.push(args);
        return { sessionId: 'ephem-rolled-back-2' };
      }
      if (ep === 'session/list') {
        return {
          items: [
            { sessionId: 'ephem-orig-1', title: 'Temp 1' },
            { sessionId: 'ephem-rolled-back-2', title: 'Temp 2' },
          ],
        };
      }
      return { ok: true };
    },
  };
  const ctx = {
    get: (k) => (k === 'connection' ? { operator: { id: 'peer-1' }, admit: () => ({ peer: { id: 'peer-1' } }) } : undefined),
  };
  const core = createGbridgeCore(ctx, {
    gateway,
    dshHome,
    ephemeralRootDir: ephemRoot,
    ephemeralOrphanTtlMs: 60_000,
  });
  t.after(() => core.dispose());

  // 1. Create ephemeral session + transcript dir + tracked attachment
  const createRes = createHttpRes();
  await core.handleHttp(createHttpReq('POST', '/gbridge/v1/sessions', { body: { ephemeral: true } }), createRes);
  assert.equal(createRes.statusCode, 201);
  const origSid = createRes.json.session.sessionId;
  const scratchCwd = createRes.json.session.cwd;

  const attBytes = Buffer.from('temp-chat-recalled-image-bytes');
  core.ephemeralSessions.trackAttachmentBuffer(origSid, attBytes);
  const trackedAtt = writeFakeAttachment(dshHome, attBytes, 'recalled.png');

  const origDir = join(dshHome, 'sessions', 'ephem-slug', origSid);
  const nextDir = join(dshHome, 'sessions', 'ephem-slug', 'ephem-rolled-back-2');
  mkdirSync(origDir, { recursive: true });
  mkdirSync(nextDir, { recursive: true });
  writeFileSync(join(origDir, '0.jsonl'), '{"seq":1}\n');
  writeFileSync(join(nextDir, '0.jsonl'), '{"seq":0}\n');

  // 2. Normal fork without replaceEphemeral is STILL blocked (400)!
  const blockedRes = createHttpRes();
  await core.handleHttp(
    createHttpReq('POST', `/gbridge/v1/sessions/${origSid}/fork`, { body: { atSeq: 4 } }),
    blockedRes,
  );
  assert.equal(blockedRes.statusCode, 400);

  // 3. In-place rollback fork with replaceEphemeral=true succeeds, deletes origDir, keeps scratchCwd & attachment alive for newSid!
  const replaceRes = createHttpRes();
  await core.handleHttp(
    createHttpReq('POST', `/gbridge/v1/sessions/${origSid}/fork`, {
      body: { atSeq: 4, replaceEphemeral: true },
    }),
    replaceRes,
  );
  assert.equal(replaceRes.statusCode, 200);
  assert.equal(replaceRes.json.result.sessionId, 'ephem-rolled-back-2');
  assert.deepEqual(forkCalls, [{ sessionId: 'ephem-orig-1', atSeq: 4 }]);
  assert.equal(existsSync(origDir), false, 'superseded ephemeral transcript dir must be shredded immediately');
  assert.equal(existsSync(nextDir), true, 'rolled-back ephemeral transcript dir must remain live');
  assert.equal(existsSync(scratchCwd), true, 'shared ephemeral scratch workDir must remain live');
  assert.equal(existsSync(trackedAtt.objFile), true, 'tracked attachment must survive for rolled-back session');
  assert.equal(core.ephemeralSessions.isEphemeralSession('ephem-rolled-back-2'), true);

  // Both old and new ephemeral IDs stay hidden from `/sessions`!
  const listRes = createHttpRes();
  await core.handleHttp(createHttpReq('GET', '/gbridge/v1/sessions'), listRes);
  assert.equal(listRes.statusCode, 200);
  assert.deepEqual(listRes.json.sessions, []);

  // 4. Exiting temporary chat (`DELETE /sessions/ephem-rolled-back-2`) shreds everything cleanly!
  const delRes = createHttpRes();
  await core.handleHttp(createHttpReq('DELETE', '/gbridge/v1/sessions/ephem-rolled-back-2?ephemeral=true'), delRes);
  assert.equal(delRes.statusCode, 200);
  assert.equal(existsSync(nextDir), false);
  assert.equal(existsSync(scratchCwd), false);
  assert.equal(existsSync(trackedAtt.objFile), false);
});

test('ephemeral purge pre-harvests transcript digests before session/delete, tracks upload response digests, recovers broken symlinks, and isolates references & feedback', async (t) => {
  const root = mkdtempSync(join(tmpdir(), 'gbridge-ephem-att-zero-trace-'));
  const dshHome = join(root, 'dsh');
  const ephemRoot = join(root, 'ephem');
  mkdirSync(dshHome, { recursive: true });
  t.after(() => rmSync(root, { recursive: true, force: true }));

  const transcodedBytes = Buffer.from('transcoded-camera-photo-from-transcript');
  const uploadResultBytes = Buffer.from('dsh-stored-upload-distinct-digest');
  const brokenLinkUploadBytes = Buffer.from('upload-that-had-dangling-symlink');
  const sharedBytes = Buffer.from('shared-with-normal-session-must-keep');

  const sharedAtt = writeFakeAttachment(dshHome, sharedBytes, 'shared.png');
  // Create a dangling/broken symlink under `file-objects` for `brokenLinkUploadBytes` BEFORE creating the session!
  const brokenHex = createHash('sha256').update(brokenLinkUploadBytes).digest('hex');
  const brokenObjDir = join(dshHome, 'attachments', 'v1', 'file-objects', brokenHex.slice(0, 2));
  mkdirSync(brokenObjDir, { recursive: true });
  symlinkSync('/nonexistent/target/broken-blob', join(brokenObjDir, brokenHex));

  // Surviving normal session references `sharedAtt.hex`
  const normalDir = join(dshHome, 'sessions', 'normal-ws', 'sess-keep-1');
  mkdirSync(normalDir, { recursive: true });
  writeFileSync(
    join(normalDir, '0.jsonl'),
    JSON.stringify({ seq: 1, attachmentId: sharedAtt.hex }) + '\n',
  );

  const feedbackWrites = [];
  let ephemDirToDeleteOnRpc = '';
  let uploadResultAtt = null;
  let repairedUploadedAtt = null;

  const gateway = {
    has: (ep) => [
      'session/create',
      'session/delete',
      'session/cancel',
      'session/list',
      'fileUploads/upload',
      'fileReferences/list',
      'sessionReferenceResolver/candidates',
      'messageFeedback/list',
      'messageFeedback/put',
      'messageFeedback/delete',
    ].includes(ep),
    call: async (ep, args) => {
      if (ep === 'session/create') return { sessionId: 'ephem-att-1' };
      if (ep === 'fileUploads/upload') {
        // Simulate DSH writing the repaired upload AND returning a distinct stored digest (`uploadResultAtt.hex`)
        rmSync(join(brokenObjDir, brokenHex), { force: true });
        repairedUploadedAtt = writeFakeAttachment(dshHome, brokenLinkUploadBytes, 'reattached.bin');
        uploadResultAtt = writeFakeAttachment(dshHome, uploadResultBytes, 'doc.pdf');
        return {
          receiptId: 'rcpt-ephem-1',
          attachmentId: uploadResultAtt.hex,
        };
      }
      if (ep === 'session/delete') {
        // Simulate real DSH `session/delete` immediately removing the session dir BEFORE post-delete scan!
        if (ephemDirToDeleteOnRpc && existsSync(ephemDirToDeleteOnRpc)) {
          rmSync(ephemDirToDeleteOnRpc, { recursive: true, force: true });
        }
        return { ok: true };
      }
      if (ep === 'session/list') return { items: [{ sessionId: 'sess-keep-1', title: 'Normal' }] };
      if (ep === 'fileReferences/list') return [{ path: 'scratch.txt', kind: 'file' }];
      if (ep === 'sessionReferenceResolver/candidates') {
        return [{ sessionId: 'sess-keep-1', title: 'Secret Normal Chat' }];
      }
      if (ep === 'messageFeedback/put' || ep === 'messageFeedback/delete') {
        feedbackWrites.push({ ep, args });
        return { ok: true };
      }
      return { ok: true };
    },
  };
  const ctx = {
    get: (k) => (k === 'connection' ? { operator: { id: 'peer-1' }, admit: () => ({ peer: { id: 'peer-1' } }) } : undefined),
  };
  const core = createGbridgeCore(ctx, {
    gateway,
    dshHome,
    ephemeralRootDir: ephemRoot,
    ephemeralOrphanTtlMs: 60_000,
  });
  t.after(() => core.dispose());

  // 1. Create ephemeral session
  const createRes = createHttpRes();
  await core.handleHttp(createHttpReq('POST', '/gbridge/v1/sessions', { body: { ephemeral: true } }), createRes);
  assert.equal(createRes.statusCode, 201);
  const sid = createRes.json.session.sessionId;
  const scratchCwd = createRes.json.session.cwd;

  // 2. Upload file whose previous entry was a dangling symlink (must still be tracked!) and whose response returns a distinct digest
  const upRes = createHttpRes();
  await core.handleHttp(
    createHttpReq('POST', `/gbridge/v1/uploads?sessionId=${sid}&filename=reattached.bin`, {
      rawBody: brokenLinkUploadBytes,
      headers: { 'content-type': 'application/octet-stream' },
    }),
    upRes,
  );
  assert.equal(upRes.statusCode, 200);

  // Also track `sharedBytes` in the ephemeral session (must be protected on purge!)
  core.ephemeralSessions.trackAttachmentBuffer(sid, sharedBytes);

  // Write newly-created transcoded attachment & transcript referencing it (never pre-tracked via upload!)
  const transcodedAtt = writeFakeAttachment(dshHome, transcodedBytes, 'camera.jpg');
  ephemDirToDeleteOnRpc = join(dshHome, 'sessions', 'ephem-slug', sid);
  mkdirSync(ephemDirToDeleteOnRpc, { recursive: true });
  writeFileSync(
    join(ephemDirToDeleteOnRpc, '0.jsonl'),
    JSON.stringify({ seq: 1, attachmentId: transcodedAtt.hex }) + '\n',
  );

  // 3. `/references` on ephemeral session must NEVER leak normal historical sessions!
  const refRes = createHttpRes();
  await core.handleHttp(createHttpReq('GET', `/gbridge/v1/sessions/${sid}/references`), refRes);
  assert.equal(refRes.statusCode, 200);
  assert.deepEqual(refRes.json.sessions, []);
  assert.equal(refRes.json.files.length, 1);

  // 4. `/feedback` on ephemeral session must NEVER persist to DSH `messageFeedback/put`!
  const fbRes = createHttpRes();
  await core.handleHttp(
    createHttpReq('PUT', `/gbridge/v1/sessions/${sid}/feedback`, {
      body: { messageId: 'm-1', rating: 'positive' },
    }),
    fbRes,
  );
  assert.equal(fbRes.statusCode, 200);
  assert.equal(fbRes.json.ephemeral, true);
  assert.deepEqual(feedbackWrites, []);

  // 5. Purge ephemeral session: `session/delete` wipes `ephemDirToDeleteOnRpc` during RPC,
  //    yet pre-scan MUST have harvested `transcodedAtt.hex` AND shredded all 3 exclusive blobs!
  const delRes = createHttpRes();
  await core.handleHttp(createHttpReq('DELETE', `/gbridge/v1/sessions/${sid}?ephemeral=true`), delRes);
  assert.equal(delRes.statusCode, 200);
  assert.equal(existsSync(scratchCwd), false);
  assert.equal(existsSync(transcodedAtt.objFile), false, 'transcript-only transcoded image must be shredded despite eager session/delete');
  assert.equal(existsSync(uploadResultAtt.objFile), false, 'upload response attachmentId must be shredded');
  assert.equal(existsSync(repairedUploadedAtt.objFile), false, 'repaired dangling-symlink upload must be shredded');
  assert.equal(existsSync(sharedAtt.objFile), true, 'attachment shared with surviving persistent session must be preserved');
});

test('crash-recovery sweepOrphanedOnBoot harvests transcript attachment digests before shredding orphaned session dirs', async (t) => {
  const root = mkdtempSync(join(tmpdir(), 'gbridge-ephem-crash-att-'));
  const dshHome = join(root, 'dsh');
  const ephemRoot = join(root, 'ephem');
  mkdirSync(join(ephemRoot, '.registry'), { recursive: true });
  t.after(() => rmSync(root, { recursive: true, force: true }));

  const orphanAttBytes = Buffer.from('crash-orphaned-temp-attachment-bytes');
  const orphanAtt = writeFakeAttachment(dshHome, orphanAttBytes, 'crash.png');
  const existing = writeFakeAttachment(dshHome, Buffer.from('borrowed before crash'), 'kept.txt');
  const ordinary = writeFakeAttachment(dshHome, Buffer.from('normal chat at crash'), 'ordinary.txt');
  const ordinaryDir = join(dshHome, 'sessions', 'ordinary', 'other-session');
  mkdirSync(ordinaryDir, {recursive:true});
  writeFileSync(join(ordinaryDir, '0.jsonl'), JSON.stringify({attachmentId:'sha256:' + ordinary.hex}));
  const token = 'ephem-crash-12345678';
  const workDir = join(ephemRoot, token);
  mkdirSync(workDir, { recursive: true });

  // Orphaned session transcript on disk referencing `orphanAtt.hex` (NOT listed in `.registry` `createdDigests`)
  const orphanSessDir = join(dshHome, 'sessions', `slug-${token}`, 'ephem-dead-1');
  mkdirSync(orphanSessDir, { recursive: true });
  writeFileSync(
    join(orphanSessDir, '0.jsonl'),
    [orphanAtt, existing, ordinary].map(ref => JSON.stringify({attachmentId:'sha256:' + ref.hex})).join('\n'),
  );
  writeFileSync(
    join(ephemRoot, '.registry', `${token}.json`),
    JSON.stringify({
      v: 1,
      pid: 999999,
      bootId: 'dead-boot',
      sessionId: 'ephem-dead-1',
      workDir,
      token,
      dshHome,
      createdAtMs: Date.now() - 10_000,
      createdDigests: [],
      borrowedDigests: [existing.hex],
    }),
  );

  const core = createGbridgeCore(
    { get: () => undefined },
    {
      gateway: { has: () => false, call: async () => null },
      dshHome,
      ephemeralRootDir: ephemRoot,
      ephemeralOrphanTtlMs: 60_000,
    },
  );
  t.after(() => core.dispose());

  assert.equal(existsSync(workDir), false, 'orphaned workDir must be swept on boot');
  assert.equal(existsSync(orphanSessDir), false, 'orphaned transcript dir must be swept on boot');
  assert.equal(existsSync(existing.objFile), true);
  assert.equal(existsSync(ordinary.objFile), true);
  assert.equal(existsSync(orphanAtt.objFile), false, 'orphaned transcript attachment blob must be harvested & shredded on boot');
});

test('working-directory/access guard & HTTP ensureWorkDir self-heal missing active ephemeral dirs, while purged sessions return 410 and never resurrect', async (t) => {
  const root = mkdtempSync(join(tmpdir(), 'gbridge-ephem-wd-heal-'));
  const dshHome = join(root, 'dsh');
  const ephemRoot = join(root, 'grassbag-ephemeral');
  mkdirSync(dshHome, { recursive: true });
  t.after(() => rmSync(root, { recursive: true, force: true }));

  const wdListeners = [];
  let promptCalls = 0;
  let commandCalls = 0;
  let scratchCwd = '';

  const ctx = {
    get: (name) => (name === 'connection' ? { admit: () => ({ peer: { id: 'peer' } }) } : undefined),
    on: (event, fn) => {
      if (event === 'working-directory/access') {
        wdListeners.push(fn);
        return () => {
          const idx = wdListeners.indexOf(fn);
          if (idx >= 0) wdListeners.splice(idx, 1);
        };
      }
      return () => {};
    },
    workingDirectory: {
      get: (session) => session?.header?.cwd ?? '',
    },
  };

  const runWorkingDirectoryWaterfall = async (agent) => {
    const dispatch = async (idx) => {
      if (idx < wdListeners.length) {
        return wdListeners[idx]({ agent, path: null, signal: new AbortController().signal }, () => dispatch(idx + 1));
      }
      const dir = agent.session.header.cwd;
      if (!existsSync(dir)) {
        throw new Error(`working-directory: directory does not exist: ${JSON.stringify(dir)}`);
      }
      return dir;
    };
    return dispatch(0);
  };

  const gateway = {
    ready: true,
    peerReady: true,
    has: (ep) => ['session/create', 'session/prompt', 'commands/execute', 'session/delete', 'session/list'].includes(ep),
    listEndpoints: () => ['session/create', 'session/prompt', 'commands/execute', 'session/delete', 'session/list'],
    countEndpoints: () => 5,
    resolvePeer: () => ({ id: 'peer' }),
    openRemoteEvents: () => null,
    call: async (ep, args) => {
      if (ep === 'session/create') {
        scratchCwd = args.cwd;
        return { sessionId: 'ephem-heal-1', cwd: args.cwd };
      }
      if (ep === 'session/prompt') {
        promptCalls += 1;
        assert.equal(existsSync(scratchCwd), true, 'scratch workDir must exist before session/prompt executes');
        return { accepted: true };
      }
      if (ep === 'commands/execute') {
        commandCalls += 1;
        return { result: { kind: 'ok', text: 'ok' } };
      }
      if (ep === 'session/list') return [];
      return { ok: true };
    },
  };

  const core = createGbridgeCore(ctx, {
    gateway,
    dshHome,
    ephemeralRootDir: ephemRoot,
    ephemeralOrphanTtlMs: 60_000,
  });
  t.after(() => core.dispose());

  // 1. Create active ephemeral session
  const createRes = createHttpRes();
  await core.handleHttp(createHttpReq('POST', '/gbridge/v1/sessions', { body: { ephemeral: true } }), createRes);
  assert.equal(createRes.statusCode, 201);
  const sid = createRes.json.session.sessionId;
  assert.equal(sid, 'ephem-heal-1');
  assert.equal(existsSync(scratchCwd), true);

  // 2. Simulate external `/tmp` wipe deleting the entire scratch root & dir while session is still active!
  rmSync(ephemRoot, { recursive: true, force: true });
  assert.equal(existsSync(scratchCwd), false);

  // 3. DSH `working-directory/access` waterfall must synchronously recreate scratchCwd BEFORE stat!
  const ensuredPath = await runWorkingDirectoryWaterfall({
    session: { id: sid, header: { cwd: scratchCwd } },
  });
  assert.equal(ensuredPath, scratchCwd);
  assert.equal(existsSync(scratchCwd), true, 'working-directory/access hook must recreate missing active scratch dir');

  // 4. Delete scratch dir externally again -> HTTP POST /messages must also self-heal before calling session/prompt!
  rmSync(scratchCwd, { recursive: true, force: true });
  assert.equal(existsSync(scratchCwd), false);
  const msgRes = createHttpRes();
  await core.handleHttp(
    createHttpReq('POST', `/gbridge/v1/sessions/${sid}/messages`, { body: { text: 'hello after /tmp wipe' } }),
    msgRes,
  );
  assert.equal(msgRes.statusCode, 200);
  assert.equal(promptCalls, 1);
  assert.equal(existsSync(scratchCwd), true);

  // 5. Explicitly close ephemeral session -> shreds scratch dir and rejects subsequent prompts/commands with 410!
  const delRes = createHttpRes();
  await core.handleHttp(createHttpReq('DELETE', `/gbridge/v1/sessions/${sid}?ephemeral=true`), delRes);
  assert.equal(delRes.statusCode, 200);
  assert.equal(existsSync(scratchCwd), false);

  const expiredMsgRes = createHttpRes();
  await core.handleHttp(
    createHttpReq('POST', `/gbridge/v1/sessions/${sid}/messages`, { body: { text: 'late message' } }),
    expiredMsgRes,
  );
  assert.equal(expiredMsgRes.statusCode, 410);
  assert.equal(expiredMsgRes.json?.error?.code, 'gbridge/ephemeral_expired');
  assert.equal(promptCalls, 1, 'purged ephemeral session must NOT reach session/prompt');
  assert.equal(existsSync(scratchCwd), false, 'purged ephemeral session must NEVER recreate scratch dir');

  const expiredCmdRes = createHttpRes();
  await core.handleHttp(
    createHttpReq('POST', `/gbridge/v1/sessions/${sid}/commands`, { body: { line: '/status' } }),
    expiredCmdRes,
  );
  assert.equal(expiredCmdRes.statusCode, 410);
  assert.equal(expiredCmdRes.json?.error?.code, 'gbridge/ephemeral_expired');
  assert.equal(commandCalls, 0);

  // Even direct working-directory/access on an explicitly purged session must NEVER resurrect its scratch dir!
  await assert.rejects(
    () => runWorkingDirectoryWaterfall({ session: { id: sid, header: { cwd: scratchCwd } } }),
    /working-directory: directory does not exist/,
  );
  assert.equal(existsSync(scratchCwd), false);
});

test('delayed purgeSession on old forked ephemeral session NEVER destroys surviving forked workDir, and terminal:<sid>:<termId> keeps ephemeral session alive', async (t) => {
  const root = mkdtempSync(join(tmpdir(), 'gbridge-ephem-fork-term-'));
  const dshHome = join(root, 'dsh');
  const ephemRoot = join(root, 'grassbag-ephemeral');
  mkdirSync(dshHome, { recursive: true });
  t.after(() => rmSync(root, { recursive: true, force: true }));

  let createdCwd = '';
  let createSeq = 0;
  const gateway = {
    ready: true,
    peerReady: true,
    has: (ep) => ['session/create', 'session/fork', 'session/list', 'session/delete', 'terminal/attach'].includes(ep),
    listEndpoints: () => ['session/create', 'session/fork', 'session/list', 'session/delete', 'terminal/attach'],
    countEndpoints: () => 5,
    resolvePeer: () => ({ id: 'peer' }),
    openRemoteEvents: () => null,
    openStream: async () => (async function* () {})(),
    call: async (ep, args) => {
      if (ep === 'session/create') {
        createSeq += 1;
        createdCwd = args.cwd;
        return { sessionId: `ephem-s-${createSeq}`, cwd: args.cwd };
      }
      if (ep === 'session/fork') {
        return { sessionId: 'ephem-s-1-forked', cwd: createdCwd };
      }
      if (ep === 'session/list') {
        return [
          { sessionId: 'ephem-s-1', cwd: createdCwd },
          { sessionId: 'ephem-s-1-forked', cwd: createdCwd },
        ];
      }
      return { ok: true };
    },
  };

  const core = createGbridgeCore(
    { get: (name) => (name === 'connection' ? { admit: () => ({ peer: { id: 'peer' } }) } : undefined) },
    {
      gateway,
      dshHome,
      ephemeralRootDir: ephemRoot,
      ephemeralOrphanTtlMs: 45,
    },
  );
  t.after(() => core.dispose());

  // 1. Create ephemeral session, attach terminal:<sid>:<termId> ONLY (no session:<sid> sub) -> must NOT purge!
  const createRes = createHttpRes();
  await core.handleHttp(createHttpReq('POST', '/gbridge/v1/sessions', { body: { ephemeral: true } }), createRes);
  assert.equal(createRes.statusCode, 201);
  const oldSid = createRes.json.session.sessionId;
  const sharedWorkDir = createRes.json.session.cwd;

  const fakeWs = {
    closed: false,
    socket: { writableLength: 0 },
    on() {},
    ping() {},
    close() { this.closed = true; },
    terminate() { this.closed = true; },
    sendJson() {},
    sendText() {},
  };
  core.hub.attachClient(fakeWs);
  const clientRec = [...core.hub.clients.values()][0];
  core.hub._onClientMessage(clientRec, {
    op: 'hello',
    v: 1,
    clientId: 'term-ws-1',
    coalesceMs: 0,
    channels: [`terminal:${oldSid}:term-1`],
  });

  await new Promise((r) => setTimeout(r, 95));
  assert.equal(existsSync(sharedWorkDir), true, 'terminal:<sid>:<termId> subscriber must keep ephemeral workDir alive');

  // 2. Fork ephemeral session in-place -> oldSid replaced by ephem-s-1-forked sharing `sharedWorkDir`
  const forkRes = createHttpRes();
  await core.handleHttp(
    createHttpReq('POST', `/gbridge/v1/sessions/${oldSid}/fork`, { body: { replaceEphemeral: true } }),
    forkRes,
  );
  assert.equal(forkRes.statusCode, 200);
  const newSid = forkRes.json.result.sessionId;
  assert.equal(newSid, 'ephem-s-1-forked');
  core.hub._onClientMessage(clientRec, {
    op: 'subscribe',
    channels: [`session:${newSid}`],
  });

  // 3. Delayed purge of oldSid (e.g. client race) MUST NOT delete `sharedWorkDir` or touch `newSid`!
  await core.ephemeralSessions.purgeSession(oldSid);
  assert.equal(existsSync(sharedWorkDir), true, 'purging old forked session must NOT delete surviving forked session workDir');
  assert.equal(core.ephemeralSessions.records.has(newSid), true, 'surviving forked session must remain registered');

  // 4. Unsubscribing `session:<newSid>` triggers clean orphan auto-purge after TTL!
  core.hub._onClientMessage(clientRec, {
    op: 'unsubscribe',
    channels: [`session:${newSid}`, `terminal:${oldSid}:term-1`],
  });
  await new Promise((r) => setTimeout(r, 95));
  assert.equal(existsSync(sharedWorkDir), false, 'ephemeral workDir must still auto-purge once all subscribers leave');
});

test('AI deleting its own ephemeral sandbox root mid-turn (rm -rf, file collision, strict Cordis proxy, header.id) is prevented by systemPrompt context and healed by working-directory/access', async (t) => {
  const root = mkdtempSync(join(tmpdir(), 'gbridge-ephem-ai-rm-'));
  const dshHome = join(root, 'dsh');
  const ephemRoot = join(root, 'grassbag-ephemeral');
  mkdirSync(dshHome, { recursive: true });
  t.after(() => rmSync(root, { recursive: true, force: true }));

  const wdHooks = [];
  const promptContexts = [];
  let scratchCwd = '';

  const workingDirectorySvc = {
    get: (session) => session?.header?.cwd ?? '',
  };
  const systemPromptSvc = {
    getContextOrder: () => 40,
    context: (entry) => {
      promptContexts.push(entry);
      return () => {
        const idx = promptContexts.indexOf(entry);
        if (idx >= 0) promptContexts.splice(idx, 1);
      };
    },
  };

  // Strict Cordis Context Proxy that throws if bare `ctx.workingDirectory` is read without inject!
  const rawCtx = {
    get: (name) => {
      if (name === 'connection') return { admit: () => ({ peer: { id: 'peer' } }) };
      if (name === 'workingDirectory') return workingDirectorySvc;
      if (name === 'systemPrompt') return systemPromptSvc;
      return undefined;
    },
    on: (event, fn, opts) => {
      if (event === 'working-directory/access') {
        wdHooks.push({ fn, opts });
        return () => {
          const idx = wdHooks.findIndex((h) => h.fn === fn);
          if (idx >= 0) wdHooks.splice(idx, 1);
        };
      }
      return () => {};
    },
    inject: (deps, cb) => {
      if (Array.isArray(deps) && deps.includes('workingDirectory')) {
        cb({ workingDirectory: workingDirectorySvc, get: rawCtx.get });
      }
      if (Array.isArray(deps) && deps.includes('systemPrompt')) {
        cb({ systemPrompt: systemPromptSvc, get: rawCtx.get });
      }
      return () => {};
    },
  };
  const strictProxyCtx = new Proxy(rawCtx, {
    get(target, prop, receiver) {
      if (prop === 'workingDirectory' || prop === 'systemPrompt') {
        throw new Error(`cannot get property ${String(prop)} without inject`);
      }
      return Reflect.get(target, prop, receiver);
    },
  });

  const gateway = {
    ready: true,
    peerReady: true,
    has: (ep) => ['session/create', 'session/delete', 'session/list'].includes(ep),
    listEndpoints: () => ['session/create', 'session/delete', 'session/list'],
    countEndpoints: () => 3,
    resolvePeer: () => ({ id: 'peer' }),
    openRemoteEvents: () => null,
    call: async (ep, args) => {
      if (ep === 'session/create') {
        scratchCwd = args.cwd;
        return { sessionId: 'ephem-ai-rm-1', cwd: args.cwd };
      }
      if (ep === 'session/list') return [];
      return { ok: true };
    },
  };

  const core = createGbridgeCore(strictProxyCtx, {
    gateway,
    dshHome,
    ephemeralRootDir: ephemRoot,
    ephemeralOrphanTtlMs: 60_000,
  });
  t.after(() => core.dispose());

  // Listener must be registered with `{ prepend: true, global: true }`!
  assert.equal(wdHooks.length, 1);
  assert.equal(wdHooks[0].opts?.prepend, true);
  assert.equal(wdHooks[0].opts?.global, true);

  // Create ephemeral session
  const createRes = createHttpRes();
  await core.handleHttp(createHttpReq('POST', '/gbridge/v1/sessions', { body: { ephemeral: true } }), createRes);
  assert.equal(createRes.statusCode, 201);
  assert.equal(existsSync(scratchCwd), true);

  // 1. systemPrompt.context injects sandbox-root deletion guard ONLY for ephemeral session, '' for normal!
  const guardCtx = promptContexts.find((c) => c.name === 'grassbag:ephemeral-sandbox-guard');
  assert.ok(guardCtx, 'ephemeral sandbox guard systemPrompt context must be registered');
  const ephemPromptText = guardCtx.text({
    agent: { session: { header: { id: 'ephem-ai-rm-1', cwd: scratchCwd } } },
  });
  assert.ok(ephemPromptText.includes(scratchCwd) && ephemPromptText.includes('NEVER remove'));
  const normalPromptText = guardCtx.text({
    agent: { session: { header: { id: 'normal-sess-1', cwd: '/Users/test/project' } } },
  });
  assert.equal(normalPromptText, '', 'normal sessions must receive zero extra prompt tokens');

  // 2. Simulate AI creating a file, then running `rm -rf <scratchCwd>` (and even deleting `.registry`)!
  writeFileSync(join(scratchCwd, 'created-by-ai.txt'), 'hello');
  rmSync(ephemRoot, { recursive: true, force: true });
  assert.equal(existsSync(scratchCwd), false);

  // Immediately run DSH's `working-directory/access` waterfall with ONLY `agent.session.header.id`!
  await wdHooks[0].fn(
    { agent: { session: { header: { id: 'ephem-ai-rm-1', cwd: scratchCwd } } }, path: null },
    async () => {
      assert.equal(existsSync(scratchCwd), true, 'scratchCwd must be recreated before stat');
      return scratchCwd;
    },
  );

  // 3. Also heal if `<scratchCwd>` was replaced by a regular file collision!
  rmSync(scratchCwd, { recursive: true, force: true });
  writeFileSync(scratchCwd, 'not-a-directory');
  await wdHooks[0].fn(
    { agent: { session: { header: { id: 'ephem-ai-rm-1', cwd: scratchCwd } } }, path: null },
    async () => {
      const { statSync: fsStatSync } = await import('node:fs');
      assert.equal(fsStatSync(scratchCwd).isDirectory(), true, 'file collision must be replaced with 0o700 directory');
      return scratchCwd;
    },
  );

  // 4. Explicit close STILL shreds everything cleanly!
  const delRes = createHttpRes();
  await core.handleHttp(createHttpReq('DELETE', '/gbridge/v1/sessions/ephem-ai-rm-1?ephemeral=true'), delRes);
  assert.equal(delRes.statusCode, 200);
  assert.equal(existsSync(scratchCwd), false);
});


function isolatedHost(t, call, { isLocalAndroid = false, modernPrompt = false, services = {} } = {}) {
  const root = mkdtempSync(join(tmpdir(), 'gb-ephem-gate-'));
  const dshHome = join(root, 'dsh');
  const scratch = join(root, 'grassbag-ephemeral');
  const calls = [];
  const gateway = {
    ...(modernPrompt ? { typert: { local: { get: ep => ep === 'session/prompt' ? {
      parameters: [{ codec: { jsonSchema: { type: 'object', properties: { requestId: {}, content: {} } } } }],
    } : undefined } } } : {}),
    ready: true, peerReady: true,
    has: (ep) => (ep === 'session/state' && (!!services.agents || !!services.runtime)) || ['session/create', 'session/list', 'session/prompt', 'session/delete', 'fileUploads/upload'].includes(ep),
    listEndpoints: () => ['session/create', 'session/list', 'session/prompt', 'session/delete'],
    resolvePeer: () => ({ id: 'fixture' }), openRemoteEvents: () => null,
    call: async (ep, args) => {
      calls.push(ep);
      if (ep === 'session/list') return [];
      return call(ep, args, dshHome);
    },
  };
  const core = createGbridgeCore({
    get: (n) => services[n] ?? services.runtime?.get(n) ?? (n === 'connection' ? { admit: () => ({ peer: { id: 'fixture' } }) } : undefined),
  }, { gateway, dshHome, isLocalAndroid, ephemeralRootDir: scratch, ephemeralOrphanTtlMs: 60000 });
  t.after(() => { core.dispose(); rmSync(root, { recursive: true, force: true }); });
  const request = async (method, path, body = {}) => {
    const res = createHttpRes();
    await core.handleHttp(createHttpReq(method, '/gbridge/v1/' + path, { body }), res);
    return res;
  };
  return { root, core, dshHome, scratch, calls, request };
}

test('temporary intent rejects stale or ordinary IDs before prompt, command, attachment, queue or deletion', async (t) => {
  const { request, calls } = isolatedHost(t, () => ({ ok: true }));
  for (const [method, path] of [
    ['POST', 'sessions/normal/messages'],
    ['POST', 'sessions/normal/commands'],
    ['PATCH', 'sessions/normal/queue'],
    ['POST', 'sessions/normal/cancel'],
    ['POST', 'uploads'],
  ]) {
    const res = await request(method, path + '?ephemeral=true&sessionId=normal', { sessionId: 'normal' });
    assert.equal(res.statusCode, 410, path);
    assert.equal(res.json.error.code, 'gbridge/ephemeral_expired');
  }
  const del = await request('DELETE', 'sessions/normal?ephemeral=true');
  assert.equal(del.statusCode, 200);
  assert.equal(del.json.deleted, false);
  assert.equal(calls.some((ep) => /prompt|delete|queue|execute|upload/i.test(ep)), false);
});

test('temporary creation never acknowledges invalid identity, workspace or scratch and cleans failed allocations', async (t) => {
  const responses = [
    {}, { sessionId: 'existing', workspaceId: 'persistent' },
    { sessionId: 'other', cwd: '/a/normal/project' },
  ];
  const { request, core, scratch } = isolatedHost(t, (ep) => ep === 'session/create' ? responses.shift() : {});
  while (responses.length) {
    const res = await request('POST', 'sessions', { ephemeral: true });
    assert.equal(res.statusCode, 409);
    assert.equal(res.json.error.code, 'gbridge/ephemeral_unsupported');
    assert.equal(core.ephemeralSessions.records.size, 0);
    assert.deepEqual(readdirSync(scratch).filter((n) => n.startsWith('ephem-')), []);
  }
});

test('temporary cleanup waits for in-flight upload and never unlinks another profile or similar cwd', async (t) => {
  let uploaded;
  let release;
  let started;
  const began = new Promise((resolve) => { started = resolve; });
  const gate = new Promise((resolve) => { release = resolve; });
  const { request, core, scratch, root } = isolatedHost(t, async (ep, args, home) => {
    if (ep === 'session/create') return { sessionId: 'private', cwd: args.cwd };
    if (ep === 'fileUploads/upload') {
      started();
      await gate;
      uploaded = writeFakeAttachment(home, Buffer.from(args.request.data, 'base64'), 'late.txt');
      return { receiptId: 'receipt', sha256: uploaded.hex };
    }
    return {};
  });
  const created = await request('POST', 'sessions', { ephemeral: true });
  assert.equal(created.statusCode, 201);
  const cwd = created.json.session.cwd;
  const similar = cwd + '-project';
  mkdirSync(similar);
  assert.equal(core.ephemeralSessions._findRecordForSessionOrCwd('not-a-child', similar), null);
  const hiddenAlias = join(cwd, 'symlink-to-ordinary');
  symlinkSync(similar, hiddenAlias, 'dir');
  assert.equal(Boolean(core.ephemeralSessions._findRecordForSessionOrCwd('not-a-child', hiddenAlias)), false);
  assert.equal(Boolean(core.ephemeralSessions._findRecordForSessionOrCwd('unknown', join(cwd, 'missing'))), false);
  const upload = request('POST', 'uploads?sessionId=private&ephemeral=true', {
    sessionId: 'private', data: Buffer.from('late synthetic file').toString('base64'),
  });
  await began;
  const closing = request('DELETE', 'sessions/private?ephemeral=true');
  await new Promise((resolve) => setImmediate(resolve));
  release();
  await Promise.all([upload, closing]);
  assert.equal(existsSync(uploaded.objFile), false);
  assert.equal(existsSync(cwd), false);

  const foreign = 'ephem-11111111-2222-4333-8444-555555555555';
  mkdirSync(join(scratch, foreign));
  mkdirSync(join(scratch, '.registry'), { recursive: true });
  writeFileSync(join(scratch, '.registry', foreign + '.json'), JSON.stringify({
    token: foreign, pid: 9999999, dshHome: join(root, 'different-host'), workDir: join(scratch, foreign),
  }));
  core.ephemeralSessions.sweepOrphanedOnBoot();
  assert.equal(existsSync(join(scratch, foreign)), true);
  assert.equal(existsSync(similar), true);
});

test('a replaced scratch symlink is rejected without writing into its target', async (t) => {
  const { request, root, calls } = isolatedHost(t, (ep, args) =>
    ep === 'session/create' ? { sessionId: 'private-link', cwd: args.cwd } : {});
  const created = await request('POST', 'sessions', { ephemeral: true });
  const cwd = created.json.session.cwd;
  const other = join(root, 'user-project');
  mkdirSync(other);
  writeFileSync(join(other, 'keep'), 'safe');
  rmSync(cwd, { recursive: true });
  symlinkSync(other, cwd, 'dir');
  const res = await request('POST', 'sessions/private-link/messages?ephemeral=true', { text: 'synthetic' });
  assert.equal(res.statusCode, 410);
  assert.equal(calls.includes('session/prompt'), false);
  await request('DELETE', 'sessions/private-link?ephemeral=true');
  assert.equal(existsSync(join(other, 'keep')), true);
});

test('stop targets only a live temporary owner', async (t) => {
  const { request, calls } = isolatedHost(t, (ep, args) => {
    if (ep === 'session/create') return { sessionId: 'owner-stop', cwd: args.cwd };
    if (ep === 'session/cancel') return { accepted: true };
    return {};
  });
  const { ephemeralLease } = (await request('POST', 'sessions', { ephemeral: true })).json.session;
  const route = 'sessions/owner-stop/cancel';
  const isolated = route + '?ephemeral=true';
  const body = { ephemeralLease };
  const stops = () => calls.filter(ep => ep === 'session/cancel').length;
  assert.equal((await request('POST', isolated, {...body, ephemeralLease: 'stale'})).statusCode, 410);
  assert.equal((await request('POST', isolated, {})).statusCode, 410);
  assert.equal((await request('POST', route, {})).statusCode, 410);
  assert.equal((await request('POST', route, body)).statusCode, 410);
  assert.equal((await request('POST', isolated, { ...body, clearQueue: true })).statusCode, 410);
  assert.equal(stops(), 0);
  const response = await request('POST', isolated, body);
  assert.equal(response.statusCode, 200);
  assert.equal(response.json.result.accepted, true);
  assert.equal(JSON.stringify(response.json).includes(ephemeralLease), false);
  assert.equal(stops(), 1);
  await request('DELETE', 'sessions/owner-stop?ephemeral=true', { ephemeralLease });
  const countAfterExit = stops();
  assert.equal((await request('POST', isolated, body)).statusCode, 410);
  assert.equal(stops(), countAfterExit);
});

test('native emergency stop is local, authenticated, stop-only and returns no queue', async (t) => {
  const { core, request, calls } = isolatedHost(t, (ep, args) => {
    if (ep === 'session/create') return { sessionId: 'active-local', cwd: args.cwd };
    if (ep === 'session/cancel') return { accepted: true, extra: 'never forward' };
    return {};
  }, { isLocalAndroid: true });
  await request('POST', 'sessions', { ephemeral: true });
  const route = 'sessions/active-local/cancel?source=native-emergency';
  async function stop(mode, { body = {}, auth = true, local = true } = {}) {
    const req = createHttpReq('POST', '/gbridge/v1/' + route, {
      body, headers: { cookie: '', ...(auth ? { authorization: 'Bearer fixture' } : {}) },
    });
    if (!local) req.socket.remoteAddress = '192.0.2.20';
    const res = createHttpRes();
    await core.handleHttp(req, res, { mode, bearerToken: 'fixture' });
    return res;
  }
  assert.equal((await request('POST', route, {})).statusCode, 403);
  assert.equal((await stop('uds', {auth: false})).statusCode, 401);
  assert.equal((await stop('lan', {local: false})).statusCode, 403);
  assert.equal((await stop('uds', {body: {clearQueue: true}})).statusCode, 403);
  assert.equal(calls.includes('session/cancel'), false);
  for (const mode of ['uds', 'lan']) {
    const result = await stop(mode);
    assert.equal(result.statusCode, 200);
    assert.deepEqual(result.json, {v: 1, result: {accepted: true}});
  }
  assert.deepEqual(calls.filter(ep => ep === 'session/cancel' || ep === 'session/updateQueue'),
    ['session/cancel', 'session/cancel']);
});

test('temporary proof and delivery receipts are scoped, payload-free, and never persisted', async (t) => {
  const { request, calls, scratch } = isolatedHost(t, (ep, args) => {
    if (ep === 'session/create') return { sessionId: 'owned', cwd: args.cwd };
    if (ep === 'session/prompt') return args.requestId === 'r1' ? { accepted: true } : {};
    return {};
  });
  const { cwd, ephemeralLease } = (await request('POST', 'sessions', { ephemeral: true })).json.session;
  assert.match(ephemeralLease, /^[a-z0-9-]{36}$/i);
  const body = { ephemeralLease, text: 'synthetic-only', clientRequestId: 'r1' };
  const path = 'sessions/owned/messages?ephemeral=true';
  const proofPath = 'sessions/owned/ephemeral?requestId=r1';
  const wrong = await request('POST', path, { ...body, ephemeralLease: 'stale' });
  assert.equal(wrong.statusCode, 409);
  assert.equal(calls.includes('session/prompt'), false);
  assert.equal((await request('GET', proofPath)).json.delivery, undefined);
  assert.equal((await request('POST', path, body)).statusCode, 200);
  assert.equal((await request('POST', path, { ...body, mode: 'interrupt' })).json.duplicate, true);
  assert.equal(calls.filter((ep) => ep === 'session/prompt').length, 1);
  const proof = await request('GET', proofPath);
  assert.deepEqual(proof.json, {
    v: 1, sessionId: 'owned', ephemeral: true, ephemeralLease, requestId: 'r1', delivery: 'accepted',
  });
  await request('POST', path, { ...body, clientRequestId: 'unknown-receipt' });
  assert.equal((await request('GET', 'sessions/owned/ephemeral?requestId=unknown-receipt')).json.delivery, 'unknown');
  const markerDir = join(scratch, '.registry');
  for (const name of readdirSync(markerDir)) {
    const contents = readFileSync(join(markerDir, name), 'utf8');
    for (const hint of ['unknown-receipt', ephemeralLease, 'synthetic-only']) {
      assert.equal(contents.includes(hint), false);
    }
  }
  const close = 'sessions/owned?ephemeral=true';
  assert.equal((await request('DELETE', close, { ephemeralLease: 'stale' })).json.deleted, false);
  assert.equal(existsSync(cwd), true);
  assert.equal((await request('DELETE', close, { ephemeralLease })).json.deleted, true);
  assert.equal((await request('GET', proofPath)).statusCode, 410);
  assert.equal(existsSync(cwd), false);
  assert.equal(existsSync(markerDir), false);
});

async function waitForRemoval(path) {
  const stopAt = Date.now() + 2000;
  while (existsSync(path) && Date.now() < stopAt) {
    await new Promise((resolve) => setTimeout(resolve, 20));
  }
  assert.equal(existsSync(path), false);
}

test('abrupt app loss expires a streaming session even with late events, but a live owner keeps it', async (t) => {
  const { request, core, root } = isolatedHost(t, (ep, args) =>
    ep === 'session/create' ? { sessionId: 'streaming', cwd: args.cwd } : {});
  const mgr = core.ephemeralSessions;
  mgr.orphanTtlMs = 100;
  const { cwd } = (await request('POST', 'sessions', { ephemeral: true })).json.session;
  writeFileSync(join(root, 'regular-file'), 'safe');
  mgr.noteChannelSubscribed('streaming', 'session:streaming');
  mgr.noteSubscriberChange('streaming', { isTurnActive: true });
  await new Promise((resolve) => setTimeout(resolve, 160));
  assert.equal(existsSync(cwd), true);
  mgr.noteChannelUnsubscribed('streaming', 'session:streaming');
  const deadline = mgr.records.get('streaming').expiresAt;
  const timer = setInterval(() => mgr.touchActivity('streaming'), 15);
  try {
    await new Promise((resolve) => setTimeout(resolve, 30));
    assert.equal(mgr.records.get('streaming')?.expiresAt ?? deadline, deadline);
    await waitForRemoval(cwd);
  } finally {
    clearInterval(timer);
  }
  assert.equal((await request('GET', 'sessions/streaming/ephemeral')).statusCode, 410);
  assert.equal(existsSync(join(root, 'regular-file')), true);
});

test('a failed Cordis reload does not indefinitely retain the handoff without a successor', async (t) => {
  const { request, core, scratch } = isolatedHost(t, (ep, args) =>
    ep === 'session/create' ? { sessionId: 'abandoned', cwd: args.cwd } : {});
  core.ephemeralSessions.orphanTtlMs = 80;
  const { cwd } = (await request('POST', 'sessions', { ephemeral: true })).json.session;
  core.ephemeralSessions.noteChannelSubscribed('abandoned', 'session:abandoned');
  core.dispose({ preserveActiveEphemeral: true });
  assert.equal(existsSync(cwd), true);
  await waitForRemoval(cwd);
  assert.equal(existsSync(join(scratch, '.registry')), false);
});


test('rc.3 temporary attachment cleanup waits for image admission and preserves referenced blobs', async (t) => {
  const started = Promise.withResolvers(), finish = Promise.withResolvers();
  t.after(finish.resolve);
  const sourceImage = Buffer.from('synthetic photo before normalization');
  const shared = Buffer.from('other temp still owns this blob');
  let ordinary, borrowed, normalized, fileCopy, sessionCwd;
  let creates = 0;
  const {request, core, dshHome} = isolatedHost(t, async (op, args, home) => {
    if (op === 'session/create') {
      if (++creates === 1) sessionCwd = args.cwd;
      return {sessionId: creates === 1 ? 'image-temp' : 'other-temp', cwd: args.cwd};
    }
    if (op === 'fileUploads/upload') {
      fileCopy = writeFakeAttachment(home, Buffer.from('synthetic stored file digest'), 'private.txt');
      return {receiptId: 'fixture-file', file: {attachmentId: 'sha256:' + fileCopy.hex}};
    }
    if (op === 'session/prompt') {
      assert.equal(args.content.find(p => p.type === 'image').data, sourceImage.toString('base64'));
      started.resolve();
      await finish.promise;
      normalized = writeFakeAttachment(home, Buffer.from('synthetic normalized JPEG digest'));
      const transcript = join(home, 'sessions', 'workspace', 'image-temp');
      mkdirSync(transcript, { recursive: true });
      writeFileSync(join(transcript, '0.jsonl'), [normalized, ordinary, borrowed].map(ref =>
        JSON.stringify({type: 'user/message', attachmentId: 'sha256:' + ref.hex})).join('\n'));
      return {accepted: true};
    }
    return {};
  }, {modernPrompt: true});
  const first = await request('POST', 'sessions', {ephemeral: true});
  const second = await request('POST', 'sessions', {ephemeral: true});
  assert.equal(first.statusCode, 201);
  assert.equal(second.statusCode, 201);
  const lease = first.json.session.ephemeralLease;
  ordinary = writeFakeAttachment(dshHome, Buffer.from('identical image in ordinary chat'));
  const ordinaryDir = join(dshHome, 'sessions', 'workspace', 'ordinary');
  mkdirSync(ordinaryDir, {recursive:true});
  writeFileSync(join(ordinaryDir, '0.jsonl'), JSON.stringify({attachmentId: 'sha256:' + ordinary.hex}));
  core.ephemeralSessions.trackAttachmentBuffer('image-temp', shared);
  borrowed = writeFakeAttachment(dshHome, shared);
  core.ephemeralSessions.trackAttachmentBuffer('other-temp', shared);
  const uploaded = await request('POST', 'uploads?sessionId=image-temp&ephemeral=true', {
    data: Buffer.from('raw upload hash differs').toString('base64'),
  });
  assert.equal(uploaded.statusCode, 200);
  const send = request('POST', 'sessions/image-temp/messages?ephemeral=true', {
    attachments: [{type:'image', mimeType:'image/jpeg', data:sourceImage.toString('base64')}],
    ephemeralLease: lease, text:'synthetic photo',
  });
  await Promise.race([started.promise, send.then(res => assert.fail('no admission: '+res.statusCode))]);
  const close = request('DELETE', 'sessions/image-temp?ephemeral=true', {ephemeralLease:lease});
  try {
    await new Promise(resolve => setImmediate(resolve));
    assert.equal(existsSync(sessionCwd), true);
    assert.equal(core.ephemeralSessions.records.get('image-temp').pendingUploads.size, 1);
  } finally { finish.resolve(); }
  const [sent, closed] = await Promise.all([send, close]);
  assert.equal(sent.statusCode, 200);
  assert.equal(closed.json.deleted, true);
  assert.equal(existsSync(sessionCwd), false);
  assert.equal(existsSync(normalized.imgFile), false);
  assert.equal(existsSync(fileCopy.objFile), false);
  assert.equal(existsSync(ordinary.imgFile), true);
  assert.equal(existsSync(ordinaryDir), true);
  assert.equal(existsSync(borrowed.imgFile), true);
  await request('DELETE', 'sessions/other-temp?ephemeral=true',
    {ephemeralLease: second.json.session.ephemeralLease});
  assert.equal(existsSync(borrowed.imgFile), false);
  assert.equal(existsSync(ordinary.imgFile), true);
});


test('temporary staging validates the owner, never claims pre-existing objects or forwards the lease', async t => {
  const bytes = Buffer.from('same existing document');
  let existing;
  const {request, dshHome, calls} = isolatedHost(t, async (ep, args) => {
    if (ep === 'session/create') return {sessionId: 'file-temp', cwd: args.cwd};
    if (ep === 'fileUploads/upload') {
      assert.deepEqual(args, {agentId: 'file-temp', request: {name: 'notes.txt', data: bytes.toString('base64')}});
      return {receiptId: 'ok', file: {attachmentId: 'sha256:' + existing.hex}};
    }
    return {};
  });
  existing = writeFakeAttachment(dshHome, bytes, 'notes.txt');
  const caps = await request('GET', 'capabilities');
  assert.ok(caps.json.domains.chat.features.includes('ephemeralAttachmentCleanup'));
  const created = await request('POST', 'sessions', {ephemeral: true});
  const lease = created.json.session.ephemeralLease;
  const path = 'uploads?sessionId=file-temp&ephemeral=true';
  const body = {request: {name:'notes.txt', data:bytes.toString('base64')}};
  const rejected = await request('POST', path, {...body, ephemeralLease:'stale-only'});
  assert.equal(rejected.statusCode, 409);
  assert.equal(calls.includes('fileUploads/upload'), false);
  const staged = await request('POST', path, {...body, ephemeralLease:lease});
  assert.equal(staged.statusCode, 200);
  const transcript = join(dshHome, 'sessions', 'workspace', 'file-temp');
  mkdirSync(transcript, {recursive:true});
  writeFileSync(join(transcript, '0.jsonl'), JSON.stringify({attachmentId:'sha256:' + existing.hex}));
  await request('DELETE', 'sessions/file-temp?ephemeral=true', {ephemeralLease:lease});
  assert.deepEqual(readFileSync(existing.objFile), bytes);
  assert.equal(existsSync(transcript), false);
});

async function temporaryModelFixture(t) {
  const peer = { id: 'owner', principal: { kind: 'owner' } };
  const defaults = [];
  const log = [];
  const state = { active: true, cursor: 4, running: false, queue: [], pendingInput: [] };
  const agent = {
    session: { id: 'private-switch', seq: 5, header: {} },
    status: 'idle', inbox: { nextStep: [], nextTurn: [] },
    model: {
      select: selection => { log.push(selection); agent.session.seq++; state.cursor++; },
      current: () => log.at(-1),
    },
  };
  const services = {
    connection: { admit: () => ({ peer }) },
    agents: new Map([['private-switch', agent]]),
    agentDefaultModel: { saveSelection: choice => defaults.push(choice) },
    llm: {
      isModelInCatalog: async (provider, model) => provider === 'test' && ['one', 'two'].includes(model),
      resolveCallConfig: async selection => {
        if (selection.reasoningEffort === 'invalid') throw new Error('unsupported');
      },
    },
  };
  const { request, calls, core } = isolatedHost(t, (ep, args) => {
    if (ep === 'session/create') {
      agent.session.header.cwd = args.cwd;
      return { sessionId: 'private-switch', cwd: args.cwd };
    }
    if (ep === 'session/state') return state;
    if (ep === 'session/selectModel' || ep.includes('settings')) defaults.push(args);
    return {};
  }, { services });
  const created = await request('POST', 'sessions', { ephemeral: true });
  const caps = (await request('GET', 'capabilities')).json;
  assert(caps.domains.chat.features.includes('ephemeralSessionModel'));
  const choose = (overrides = {}, id = 'private-switch') =>
    request('PUT', 'sessions/' + id + '/temporary-model', {
      provider: 'test', model: 'one', bootId: caps.bootId,
      ephemeralLease: created.json.session.ephemeralLease, ...overrides,
    });
  return { choose, agent, state, calls, core, log, services, defaults, request, peer };
}

test('temporary model applies repeated choices only to the leased live writer, never host defaults', async t => {
  const { choose, log, defaults, calls, request } = await temporaryModelFixture(t);
  for (const selection of [{ model: 'one' }, { model: 'two', reasoningEffort: 'high' }, { model: 'one' }]) {
    const res = await choose(selection);
    assert.equal(res.statusCode, 200, JSON.stringify(res.json));
    assert.deepEqual(res.json, {
      v: 1, sessionId: 'private-switch', ephemeral: true,
      result: { selected: { provider: 'test', ...selection } },
    });
    assert.deepEqual(log.at(-1), res.json.result.selected);
  }
  assert.equal(log.length, 3);
  assert.equal((await request('PUT', 'sessions/private-switch/model', { model: 'two' })).statusCode, 409);
  assert.equal((await request('POST', 'sessions/private-switch/commands?ephemeral=true', { line: '/model test/two' })).statusCode, 409);
  assert.deepEqual(defaults, []);
  assert.equal(calls.includes('session/selectModel'), false);
});

test('temporary model refuses stale leases, other sessions, busy or uncertain inputs, and unsupported routes', async t => {
  const { choose, log, defaults, agent, state, peer } = await temporaryModelFixture(t);
  assert.equal((await choose({}, 'ordinary')).statusCode, 410);
  assert.equal((await choose({ ephemeralLease: 'wrong' })).statusCode, 410);
  assert.equal((await choose({ bootId: 'old' })).statusCode, 409);
  assert.equal((await choose({ model: 'not-in-catalog' })).statusCode, 409);
  assert.equal((await choose({ reasoningEffort: 'invalid' })).statusCode, 409);
  assert.equal((await choose({ model: {} })).statusCode, 400);
  for (const [target, key, value] of [
    [state, 'running', true], [state, 'active', false], [state, 'queue', null],
    [state, 'queue', [{}]], [state, 'pendingInput', ['approval']], [state, 'cursor', 3],
    [agent, 'status', 'running'], [agent.inbox, 'nextStep', [{}]], [agent.inbox, 'nextTurn', [{}]],
    [agent.session.header, 'cwd', '/other'],
  ]) {
    const old = target[key];
    target[key] = value;
    assert.equal((await choose()).statusCode, 409, key);
    target[key] = old;
  }
  peer.principal.kind = 'guest';
  assert.equal((await choose()).statusCode, 403);
  assert.deepEqual(log, []);
  assert.deepEqual(defaults, []);
});

test('temporary model revalidates the writer and lease after admission and requires read-back', async t => {
  const { choose, log, defaults, agent, core, services } = await temporaryModelFixture(t);
  services.llm.resolveCallConfig = async () => { agent.session.seq++; };
  assert.equal((await choose()).statusCode, 409);
  agent.session.seq--;
  services.llm.resolveCallConfig = async () => { services.agents.set('private-switch', { ...agent }); };
  assert.equal((await choose()).statusCode, 409);
  services.agents.set('private-switch', agent);
  const record = core.ephemeralSessions.records.get('private-switch');
  const lease = record.lease;
  services.llm.resolveCallConfig = async () => { record.lease = 'new'; };
  assert.equal((await choose()).statusCode, 410);
  record.lease = lease;
  assert.deepEqual(log, []);
  services.llm.resolveCallConfig = async () => {};
  agent.model.current = () => ({ provider: 'test', model: 'two' });
  assert.equal((await choose()).statusCode, 409);
  assert.deepEqual(defaults, []);
});

test('temporary model: legacy catalogs require exact membership, modern denial is authoritative', async t => {
  const { choose, log, defaults, services, request } = await temporaryModelFixture(t);
  const llm = services.llm;
  llm.listProviders = () => [{ id: 'test' }];
  llm.listModels = async provider => [{ provider, id: 'one' }];
  llm.isModelInCatalog = async () => false;
  assert.equal((await choose()).statusCode, 409);
  llm.isModelInCatalog = async () => { throw new Error('offline'); };
  assert.equal((await choose()).statusCode, 409);
  delete llm.isModelInCatalog;
  assert.equal((await choose({ provider: 'wrong' })).statusCode, 409);
  assert.equal((await choose({ model: 'missing' })).statusCode, 409);
  for (const entries of [null, [{ id: 'one' }], [{ id: 'one', provider: 'other' }],
    [{ id: 'one', provider: 'test' }, { id: 'one', provider: 'test' }]]) {
    llm.listModels = async () => entries;
    assert.equal((await choose()).statusCode, 409);
  }
  delete llm.listModels;
  const caps = (await request('GET', 'capabilities')).json;
  assert(!caps.domains.chat.features.includes('ephemeralSessionModel'));
  assert.equal((await choose()).statusCode, 409);
  assert.deepEqual(log, []);
  assert.deepEqual(defaults, []);
});

test('temporary model: pinned DSH requires catalog proof and leaves the ordinary writer untouched', {
  skip: !process.env.GRASSBAG_DSH_TEST_ROOT,
}, async t => {
  const { ctx, load } = await offlineDsh(process.env.GRASSBAG_DSH_TEST_ROOT, { agent: true });
  t.after(() => ctx.fiber.dispose());
  const { LlmAdapter } = await load('dsh-llm');
  class OfflineModels extends LlmAdapter {
    async listModels(provider) {
      return ['one', 'two'].map(id => ({ id, name: id, provider }));
    }
    async *stream() { throw new Error('no external model calls in this test'); }
  }
  ctx.get('llm').registerAdapter(['fixture'], new OfflineModels());
  const model = { provider: 'fixture', model: 'one' };
  const normal = await ctx.get('agentLoop').create('ordinary', model);
  const peer = { id: 'owner', principal: { kind: 'owner' } };
  const sid = 'private-in-memory';
  const { request, calls } = isolatedHost(t, async (ep, args) => {
    if (ep === 'session/create') {
      await ctx.get('agentLoop').create(sid, model, { cwd: args.cwd });
      return { sessionId: sid };
    }
    if (ep === 'session/state') {
      const agent = ctx.get('agents').get(sid);
      return { active: true, cursor: agent.session.seq - 1, running: agent.status === 'running',
        queue: [...agent.inbox.nextStep, ...agent.inbox.nextTurn], pendingInput: [] };
    }
    return {};
  }, { services: { runtime: ctx, connection: { admit: () => ({ peer }) } } });
  const caps = (await request('GET', 'capabilities')).json;
  const create = await request('POST', 'sessions', { ephemeral: true });
  assert.equal(create.statusCode, 201);
  const agent = ctx.get('agents').get(sid);
  const llm = ctx.get('llm');
  if (typeof llm.isModelInCatalog !== 'function' &&
      (typeof llm.listProviders !== 'function' || typeof llm.listModels !== 'function')) {
    // A runtime without either authoritative route must remain unsupported.
    assert(!caps.domains.chat.features.includes('ephemeralSessionModel'));
    const denied = await request('PUT', 'sessions/' + sid + '/temporary-model', {
      ephemeralLease: create.json.session.ephemeralLease, bootId: caps.bootId, provider: 'fixture', model: 'two',
    });
    assert.equal(denied.statusCode, 409);
    assert.equal(denied.json.error.code, 'gbridge/ephemeral_model_selection_unsupported');
    assert.equal(agent.session.snapshotEvents().length, 0);
    assert.equal(normal.session.snapshotEvents().length, 0);
    assert.equal(calls.includes('session/selectModel'), false);
    return;
  }
  assert(caps.domains.chat.features.includes('ephemeralSessionModel'));
  for (const id of ['two', 'one']) {
    const res = await request('PUT', 'sessions/' + sid + '/temporary-model', {
      ephemeralLease: create.json.session.ephemeralLease, bootId: caps.bootId, provider: 'fixture', model: id,
    });
    assert.equal(res.statusCode, 200, JSON.stringify(res.json));
    assert.equal(agent.model.current().model, id);
    assert.equal(normal.model.current().model, 'one');
  }
  assert.deepEqual(agent.session.snapshotEvents().map(e => e.type), ['model/selection', 'model/selection']);
  assert.equal(normal.session.snapshotEvents().length, 0);
  assert.equal(calls.includes('session/selectModel'), false);
});

test('stock DSH without session/delete advertises ephemeralAttachmentCleanup and shreds SQLite segment store, FTS5 query index, tool spills, live memory, and attachments', async t => {
  const { DatabaseSync } = await import('node:sqlite');
  const sandbox = mkdtempSync(join(tmpdir(), 'gb-sqlite-ephem-'));
  const dshHome = join(sandbox, 'dsh-home');
  const ephemeralRootDir = join(sandbox, 'ephem-root');
  const spillRoot = join(sandbox, 'dsh-spill-test');
  const segmentsDir = join(dshHome, 'sessions', '.segments');
  const storagesDir = join(dshHome, 'storages');
  mkdirSync(segmentsDir, { recursive: true });
  mkdirSync(storagesDir, { recursive: true });
  mkdirSync(spillRoot, { recursive: true });
  t.after(() => rmSync(sandbox, { recursive: true, force: true }));

  const sqlitePath = join(segmentsDir, 'sessions.sqlite');
  const db = new DatabaseSync(sqlitePath);
  db.exec(`
    PRAGMA application_id = 1146310723;
    PRAGMA user_version = 3;
    CREATE TABLE segments (
      segment_id INTEGER PRIMARY KEY,
      segment_uuid TEXT NOT NULL UNIQUE,
      parent_id INTEGER REFERENCES segments(segment_id),
      base_seq INTEGER NOT NULL
    ) STRICT;
    CREATE TABLE segment_paths (
      segment_id INTEGER NOT NULL REFERENCES segments(segment_id),
      member_id INTEGER NOT NULL REFERENCES segments(segment_id),
      end_seq INTEGER NOT NULL,
      PRIMARY KEY(segment_id, member_id)
    ) STRICT, WITHOUT ROWID;
    CREATE TRIGGER segments_index_paths AFTER INSERT ON segments BEGIN
      INSERT INTO segment_paths VALUES (NEW.segment_id, NEW.segment_id, 9007199254740991);
      INSERT INTO segment_paths SELECT NEW.segment_id, NEW.parent_id, NEW.base_seq WHERE NEW.parent_id IS NOT NULL;
      INSERT INTO segment_paths SELECT NEW.segment_id, member_id, end_seq
        FROM segment_paths WHERE segment_id = NEW.parent_id AND member_id != NEW.parent_id;
    END;
    CREATE TRIGGER paths_no_delete BEFORE DELETE ON segment_paths
      BEGIN SELECT RAISE(ABORT, 'segment ancestry is immutable'); END;
    CREATE TABLE sessions (
      session_key INTEGER PRIMARY KEY,
      session_id TEXT NOT NULL UNIQUE,
      header TEXT NOT NULL,
      head_segment_id INTEGER NOT NULL UNIQUE REFERENCES segments(segment_id),
      inherited_count INTEGER NOT NULL,
      parent_session TEXT GENERATED ALWAYS AS (CASE WHEN json_valid(header) THEN header ->> '$.parentSession' END) VIRTUAL,
      cwd TEXT GENERATED ALWAYS AS (CASE WHEN json_valid(header) THEN header ->> '$.cwd' END) VIRTUAL
    ) STRICT;
    CREATE TABLE cold_segments (
      segment_id INTEGER PRIMARY KEY REFERENCES segments(segment_id),
      archive TEXT NOT NULL UNIQUE,
      sha256 TEXT NOT NULL,
      bytes INTEGER NOT NULL
    ) STRICT;
    CREATE TABLE events (
      event_no INTEGER PRIMARY KEY,
      segment_id INTEGER NOT NULL REFERENCES segments(segment_id),
      seq INTEGER NOT NULL,
      type TEXT NOT NULL,
      time INTEGER NOT NULL,
      codec INTEGER NOT NULL,
      data ANY NOT NULL,
      UNIQUE(segment_id, seq)
    ) STRICT;
    CREATE TRIGGER events_no_delete BEFORE DELETE ON events BEGIN SELECT RAISE(ABORT, 'events are append-only'); END;
    CREATE TABLE llm_calls (
      segment_id INTEGER NOT NULL,
      seq INTEGER NOT NULL,
      provider TEXT NOT NULL,
      PRIMARY KEY(segment_id, seq)
    ) STRICT, WITHOUT ROWID;
  `);

  const queryPath = join(dshHome, 'session-query.sqlite');
  const queryDb = new DatabaseSync(queryPath);
  queryDb.exec(`
    PRAGMA application_id = 1146308689;
    PRAGMA user_version = 8;
    CREATE TABLE search_state (singleton INTEGER PRIMARY KEY, global_generation INTEGER NOT NULL) STRICT;
    INSERT INTO search_state VALUES (1, 1);
    CREATE TABLE persisted_sessions (id TEXT PRIMARY KEY, revision TEXT NOT NULL, generation INTEGER NOT NULL) STRICT;
    CREATE VIRTUAL TABLE persisted_docs USING fts5(text, session_id UNINDEXED);
    CREATE TEMP TABLE live_sessions (id TEXT PRIMARY KEY, fingerprint TEXT NOT NULL, persisted INTEGER NOT NULL, generation INTEGER NOT NULL) STRICT;
    CREATE VIRTUAL TABLE temp.live_docs USING fts5(text, session_id UNINDEXED);
  `);
  t.after(() => {
    try { db.close(); } catch {}
    try { queryDb.close(); } catch {}
  });

  const keepAtt = writeFakeAttachment(dshHome, Buffer.from('ordinary-keep-attachment'), 'keep.txt');
  const ephemOnlyAtt = writeFakeAttachment(dshHome, Buffer.from('secret-sqlite-ephem-attachment'), 'secret.txt');
  const liveOnlyAtt = writeFakeAttachment(dshHome, Buffer.from('secret-live-ram-attachment'), 'ram.png');

  db.prepare('INSERT INTO segments (segment_id, segment_uuid, parent_id, base_seq) VALUES (?, ?, ?, ?)').run(1, 'seg-normal', null, 0);
  db.prepare('INSERT INTO sessions (session_id, header, head_segment_id, inherited_count) VALUES (?, ?, ?, ?)').run(
    'normal-sid',
    JSON.stringify({ id: 'normal-sid', cwd: '/work/project' }),
    1,
    0,
  );
  db.prepare('INSERT INTO events (segment_id, seq, type, time, codec, data) VALUES (?, ?, ?, ?, ?, ?)').run(
    1,
    0,
    'user/message',
    Date.now(),
    0,
    JSON.stringify({ attachmentId: `sha256:${keepAtt.hex}`, text: 'keep me' }),
  );
  const normalRoute = join(segmentsDir, `${createHash('sha256').update('normal-sid').digest('hex')}.json`);
  writeFileSync(normalRoute, JSON.stringify({ id: 'normal-sid', database: sqlitePath }));

  queryDb.prepare('INSERT INTO persisted_sessions VALUES (?, ?, ?)').run('normal-sid', 'rev1', 1);
  queryDb.prepare('INSERT INTO persisted_docs (text, session_id) VALUES (?, ?)').run('ordinary searchable text', 'normal-sid');

  let disposedAgentScope = false;
  const liveSessionsStore = new Map();
  const liveAgentsStore = new Map();
  const publishedRoutes = new Set(['normal-sid']);

  const services = {
    spill: { root: spillRoot },
    sessions: {
      store: liveSessionsStore,
      get: (id) => liveSessionsStore.get(id)?.session,
      list: () => [...liveSessionsStore.values()].map((e) => e.session),
    },
    agents: {
      store: liveAgentsStore,
      get: (id) => liveAgentsStore.get(id),
    },
    sessionPersistence: {
      publishedRoutes,
      sqlite: {
        path: sqlitePath,
        ready: Promise.resolve(db),
        database: async () => db,
        writers: new Map(),
        pendingCreates: new Set(),
        chains: new Map(),
      },
    },
    sessionQuery: {
      config: { path: queryPath },
      _db: queryDb,
      _globalGeneration: 1,
      _serialized: async (_sig, fn) => fn(),
    },
  };

  const gatewayEndpoints = new Set([
    'session/create',
    'session/prompt',
    'workspace/archiveSession',
    'workspace/unarchiveSession',
    'workspace/unpinSession',
    'fileUploads/upload',
  ]);
  let createdWorkDir = '';
  const core = createGbridgeCore(
    {
      get: (name) =>
        services[name] ??
        (name === 'connection' ? { admit: () => ({ peer: { id: 'owner', principal: { kind: 'owner' } } }) } : undefined),
    },
    {
      dshHome,
      ephemeralRootDir,
      gateway: {
        ready: true,
        peerReady: true,
        has: (ep) => gatewayEndpoints.has(ep),
        listEndpoints: () => [...gatewayEndpoints],
        resolvePeer: () => ({ id: 'owner', principal: { kind: 'owner' } }),
        openRemoteEvents: () => null,
        call: async (ep, args) => {
          if (ep === 'session/create') {
            createdWorkDir = args.cwd;
            const sid = 'ephem-sqlite-1';
            const childSid = 'ephem-sqlite-1-sub';
            db.prepare('INSERT INTO segments (segment_id, segment_uuid, parent_id, base_seq) VALUES (?, ?, ?, ?)').run(2, 'seg-ephem', null, 0);
            db.prepare('INSERT INTO sessions (session_id, header, head_segment_id, inherited_count) VALUES (?, ?, ?, ?)').run(
              sid,
              JSON.stringify({ id: sid, cwd: args.cwd }),
              2,
              0,
            );
            const compressedPayload = zstdCompressSync(
              Buffer.from(JSON.stringify({ attachmentId: `sha256:${ephemOnlyAtt.hex}`, secret: 'top-secret-chat', childSessionId: 'normal-sid' }), 'utf8'),
            );
            db.prepare('INSERT INTO events (segment_id, seq, type, time, codec, data) VALUES (?, ?, ?, ?, ?, ?)').run(
              2,
              0,
              'user/message',
              Date.now(),
              1,
              compressedPayload,
            );
            db.prepare('INSERT INTO llm_calls (segment_id, seq, provider) VALUES (?, ?, ?)').run(2, 0, 'deepseek');

            db.prepare('INSERT INTO segments (segment_id, segment_uuid, parent_id, base_seq) VALUES (?, ?, ?, ?)').run(3, 'seg-ephem-sub', 2, 1);
            db.prepare('INSERT INTO sessions (session_id, header, head_segment_id, inherited_count) VALUES (?, ?, ?, ?)').run(
              childSid,
              JSON.stringify({ id: childSid, parentSession: sid, cwd: args.cwd }),
              3,
              1,
            );

            for (const id of [sid, childSid]) {
              const hash = createHash('sha256').update(id).digest('hex');
              publishedRoutes.add(id);
              writeFileSync(join(segmentsDir, `${hash}.json`), JSON.stringify({ id, database: sqlitePath }));
              const lockDir = join(`${sqlitePath}.session-locks`, hash);
              mkdirSync(lockDir, { recursive: true });
              writeFileSync(join(lockDir, 'session.lock'), '');
              const spillSessionDir = join(spillRoot, `session-${hash.slice(0, 12)}`);
              mkdirSync(spillSessionDir, { recursive: true });
              writeFileSync(join(spillSessionDir, 'tool-1.txt'), 'spilled secret tool output');
            }

            queryDb.prepare('INSERT INTO persisted_sessions VALUES (?, ?, ?)').run(sid, 'rev-e', 2);
            queryDb.prepare('INSERT INTO persisted_docs (text, session_id) VALUES (?, ?)').run('top-secret-chat', sid);
            queryDb.prepare('INSERT INTO temp.live_sessions VALUES (?, ?, ?, ?)').run(sid, 'fp-e', 1, 3);
            queryDb.prepare('INSERT INTO temp.live_docs (text, session_id) VALUES (?, ?)').run('top-secret-live', sid);

            writeFileSync(
              join(storagesDir, 'session_projcache.json'),
              JSON.stringify({ 'normal-sid': { title: 'Keep' }, [sid]: { title: 'Secret' } }),
            );
            writeFileSync(
              join(storagesDir, 'message_feedback.json'),
              JSON.stringify({ 'normal-sid:m1': { rating: 'positive' }, [`${sid}:m1`]: { rating: 'negative' } }),
            );

            const liveSession = {
              id: sid,
              header: { id: sid, cwd: args.cwd },
              snapshotEvents: () => [{ seq: 1, type: 'tool/result', data: { attachmentId: `sha256:${liveOnlyAtt.hex}`, childSessionId: 'normal-live' } }],
            };
            liveSessionsStore.set(sid, {
              id: sid,
              session: liveSession,
              detach: () => liveSessionsStore.delete(sid),
            });
            liveAgentsStore.set(sid, {
              id: sid,
              session: liveSession,
              scope: {
                dispose: async () => {
                  disposedAgentScope = true;
                  liveAgentsStore.delete(sid);
                  liveSessionsStore.delete(sid);
                },
              },
            });
            return { sessionId: sid, cwd: args.cwd };
          }
          return {};
        },
      },
    },
  );
  t.after(() => core.dispose());

  const invoke = async (method, path, body = {}) => {
    const req = createHttpReq(method, `/gbridge/v1/${path}`, { body });
    const res = createHttpRes();
    await core.handleHttp(req, res);
    return res;
  };

  // 1. Verify ephemeralAttachmentCleanup is true WITHOUT session/delete RPC!
  const caps = await invoke('GET', 'capabilities');
  assert.equal(caps.statusCode, 200);
  assert.ok(caps.json.domains.chat.features.includes('ephemeralAttachmentCleanup'));

  // 2. Create ephemeral session and write scratch file + in-memory feedback
  const created = await invoke('POST', 'sessions', { ephemeral: true });
  assert.equal(created.statusCode, 201);
  const lease = created.json.session.ephemeralLease;
  writeFileSync(join(createdWorkDir, 'draft.txt'), 'temporary scratch content');

  const fbPut = await invoke('PUT', 'sessions/ephem-sqlite-1/feedback', {
    messageId: 'msg-1',
    rating: 'up',
  });
  assert.equal(fbPut.statusCode, 200);
  const fbGet = await invoke('GET', 'sessions/ephem-sqlite-1/feedback');
  assert.equal(fbGet.json.items.length, 1);
  assert.equal(fbGet.json.items[0].rating, 'positive');

  // A token in the name of an unrelated path is not proof of ownership.
  // Keep these as independent paths: a live session, an ordinary SQLite
  // session and a transcript with a different ID in a similarly-named slug.
  const ownedNested = join(createdWorkDir, 'nested');
  mkdirSync(ownedNested);
  liveSessionsStore.set('owned-nested', {
    session: { id: 'owned-nested', header: { cwd: ownedNested } },
  });
  db.prepare('INSERT INTO segments VALUES (4, ?, NULL, 0)').run('seg-cwd-only');
  db.prepare('INSERT INTO sessions (session_id, header, head_segment_id, inherited_count) VALUES (?, ?, 4, 0)')
    .run('owned-by-cwd', JSON.stringify({ id: 'owned-by-cwd', cwd: ownedNested }));
  const similarCwd = createdWorkDir + '-ordinary';
  mkdirSync(similarCwd);
  const ordinaryFile = join(similarCwd, 'original.txt');
  writeFileSync(ordinaryFile, 'ordinary');
  db.prepare('UPDATE sessions SET header = ? WHERE session_id = ?').run(
    JSON.stringify({ id: 'normal-sid', cwd: similarCwd }), 'normal-sid',
  );
  liveSessionsStore.set('normal-live', {
    session: { id: 'normal-live', header: { cwd: similarCwd } },
  });
  const slug = join(dshHome, 'sessions', `project-${createdWorkDir.split('/').pop()}-ordinary`);
  const ordinaryTranscript = join(slug, 'ordinary-transcript', '0.jsonl');
  mkdirSync(join(slug, 'ordinary-transcript'), { recursive: true });
  writeFileSync(ordinaryTranscript, '{"text":"keep me"}\n');
  const privateTranscript = join(slug, 'ephem-sqlite-1', '0.jsonl');
  mkdirSync(join(slug, 'ephem-sqlite-1'), { recursive: true });
  writeFileSync(privateTranscript, '{"text":"private"}\n');

  // 3. Delete ephemeral session and verify zero traces anywhere!
  const del = await invoke('DELETE', 'sessions/ephem-sqlite-1?ephemeral=true', { ephemeralLease: lease });
  assert.equal(del.statusCode, 200);
  assert.equal(disposedAgentScope, true);
  assert.equal(liveSessionsStore.has('ephem-sqlite-1'), false);
  assert.equal(liveAgentsStore.has('ephem-sqlite-1'), false);
  assert.equal(existsSync(createdWorkDir), false);

  // SQLite rows, segments, events, derived rows, triggers, route markers, and locks
  const remainingSessions = db.prepare('SELECT session_id FROM sessions').all().map((r) => r.session_id);
  assert.deepEqual({
    sqlite: remainingSessions,
    live: liveSessionsStore.has('normal-live'),
    privateNested: liveSessionsStore.has('owned-nested'),
    ordinaryTranscript: existsSync(ordinaryTranscript),
    ordinaryRoute: existsSync(normalRoute),
    ordinaryFile: existsSync(ordinaryFile),
    ordinaryQuery: queryDb.prepare('SELECT count(*) AS c FROM persisted_sessions WHERE id = ?').get('normal-sid').c,
    privateTranscript: existsSync(privateTranscript),
  }, {
    sqlite: ['normal-sid'], live: true, privateNested: false, ordinaryTranscript: true, ordinaryRoute: true,
    ordinaryFile: true, ordinaryQuery: 1, privateTranscript: false,
  });
  assert.equal(db.prepare('SELECT count(*) AS c FROM segments WHERE segment_id IN (2, 3)').get().c, 0);
  assert.equal(db.prepare('SELECT count(*) AS c FROM events WHERE segment_id IN (2, 3)').get().c, 0);
  assert.equal(db.prepare('SELECT count(*) AS c FROM llm_calls WHERE segment_id IN (2, 3)').get().c, 0);
  // Triggers must still be intact and enforced after cleanup!
  assert.throws(() => db.prepare('DELETE FROM events WHERE segment_id = 1').run(), /append-only/);
  assert.throws(() => db.prepare('DELETE FROM segment_paths WHERE segment_id = 1').run(), /immutable/);

  for (const goneId of ['ephem-sqlite-1', 'ephem-sqlite-1-sub']) {
    const hash = createHash('sha256').update(goneId).digest('hex');
    assert.equal(existsSync(join(segmentsDir, `${hash}.json`)), false);
    assert.equal(existsSync(join(`${sqlitePath}.session-locks`, hash)), false);
    assert.equal(existsSync(join(spillRoot, `session-${hash.slice(0, 12)}`)), false);
    assert.equal(publishedRoutes.has(goneId), false);
  }
  assert.equal(existsSync(normalRoute), true);
  assert.equal(db.prepare('SELECT count(*) AS c FROM events WHERE segment_id = 1').get().c, 1);
  assert.equal(readFileSync(ordinaryFile, 'utf8'), 'ordinary');

  // FTS5 query index must have zero hits for ephemeral text while keeping ordinary session
  assert.equal(queryDb.prepare("SELECT count(*) AS c FROM persisted_docs WHERE persisted_docs MATCH '\"top-secret-chat\"'").get().c, 0);
  assert.equal(queryDb.prepare("SELECT count(*) AS c FROM temp.live_docs WHERE live_docs MATCH '\"top-secret-live\"'").get().c, 0);
  assert.equal(queryDb.prepare('SELECT count(*) AS c FROM persisted_sessions WHERE id = ?').get('ephem-sqlite-1').c, 0);
  assert.equal(queryDb.prepare('SELECT count(*) AS c FROM persisted_sessions WHERE id = ?').get('normal-sid').c, 1);

  // Attachments: ephemeral SQLite & live-RAM attachments deleted; ordinary session's attachment intact!
  assert.equal(existsSync(ephemOnlyAtt.objFile), false);
  assert.equal(existsSync(liveOnlyAtt.objFile), false);
  assert.equal(existsSync(keepAtt.objFile), true);

  // Flat storages scrubbed
  const projJson = JSON.parse(readFileSync(join(storagesDir, 'session_projcache.json'), 'utf8'));
  assert.deepEqual(Object.keys(projJson), ['normal-sid']);
  const fbJson = JSON.parse(readFileSync(join(storagesDir, 'message_feedback.json'), 'utf8'));
  assert.deepEqual(Object.keys(fbJson), ['normal-sid:m1']);
});

function simulateStoppedWriter(marker) {
  const previous = JSON.parse(readFileSync(marker,'utf8'));
  delete previous.checksum;
  previous.pid = 99999999;
  previous.bootId = 'dead-boot';
  previous.checksum = createHash('sha256').update(JSON.stringify(previous)).digest('hex');
  writeFileSync(marker,JSON.stringify(previous));
}

for (const scenario of ['exit', 'recovery']) {
  test('temporary ownership boundary on ' + scenario + ': clear workspace and owned copies, preserve real external edits', async t => {
    let number = 0;
    let upload;
    const { request, core, root, scratch, dshHome } = isolatedHost(t, (ep, args, home) => {
      if (ep === 'session/create') return {sessionId: 'private-' + (++number), cwd: args.cwd};
      if (ep === 'fileUploads/upload') {
        upload = writeFakeAttachment(home, Buffer.from(args.request.data, 'base64'), 'original.txt');
        return {receiptId: 'staged', sha256: upload.hex};
      }
      return {};
    });
    const {session: first} = (await request('POST', 'sessions', {ephemeral:true})).json;
    const {session: second} = (await request('POST', 'sessions', {ephemeral:true})).json;
    const manager = core.ephemeralSessions;
    const {token} = manager.records.get('private-1');
    const marker = join(scratch, '.registry', token + '.json');
    const project = join(root, 'real-project');
    const originals = join(root, 'originals');
    const index = join(dshHome, 'storages', 'session_projcache', 'sessions');
    const transcripts = join(dshHome, 'sessions', 'offline');
    const similar = join(dshHome, 'sessions', 'ordinary-' + token + '-checkout', 'public-1');
    const unmarked = join(scratch, 'ephem-77777777-0000-4444-8888-999999999999');
    for (const dir of [project, originals, index, transcripts, similar, unmarked]) mkdirSync(dir, {recursive:true});
    for (const dir of [first.cwd, project]) {
      const nested = join(dir,'nested');
      mkdirSync(nested);
      writeFileSync(join(nested,'created'), 'new');
      writeFileSync(join(dir,'edited'), 'old');
      writeFileSync(join(dir,'edited'), 'updated');
    }
    symlinkSync(project, join(first.cwd,'linked-project'), 'dir');
    const original = join(originals,'original.txt');
    writeFileSync(original, 'synthetic external original');
    symlinkSync(original, join(first.cwd,'linked-original'), 'file');
    for (const dir of [second.cwd, similar, unmarked]) writeFileSync(join(dir,'keep'), 'independent');
    const uploaded = await request('POST', 'uploads?sessionId=private-1&ephemeral=true', {
      ephemeralLease:first.ephemeralLease,
      request:{name:'original.txt',data:readFileSync(original).toString('base64')},
    });
    assert.equal(uploaded.statusCode,200);
    assert.ok(existsSync(upload.objFile));
    const transcript = join(transcripts,'private-1.jsonl');
    const projection = join(index,'private-1.json');
    writeFileSync(transcript,JSON.stringify({attachmentId:'sha256:' + upload.hex}));
    writeFileSync(projection,'synthetic');
    if (scenario === 'exit') {
      assert.equal((await request('DELETE', 'sessions/private-1?ephemeral=true', {ephemeralLease:first.ephemeralLease})).statusCode,200);
    } else {
      // Preserve ownership metadata; simulate a verified-dead writer.
      const record = manager.records.get('private-1');
      clearTimeout(record.orphanTimer);
      manager.records.delete('private-1');
      simulateStoppedWriter(marker);
      manager.sweepOrphanedOnBoot();
      manager.sweepOrphanedOnBoot();
    }
    for (const path of [first.cwd, transcript, projection, marker, upload.objFile, upload.filesDir]) {
      assert.equal(existsSync(path),false,'owned artifact remains: ' + path);
    }
    assert.equal(readFileSync(join(project,'nested','created'),'utf8'),'new');
    assert.equal(readFileSync(join(project,'edited'),'utf8'),'updated');
    assert.equal(readFileSync(original,'utf8'),'synthetic external original');
    for (const dir of [second.cwd, similar, unmarked]) {
      assert.equal(existsSync(join(dir,'keep')),true,'unowned path touched: ' + dir);
    }
  });
}

for (const mode of ['exit', 'shutdown', 'boot']) {
  for (const change of ['missing', 'broken', 'changed-id', 'replaced-folder', 'linked-marker', 'linked-storage']) {
    test('temporary cleanup stops on uncertain owner: ' + mode + ' / ' + change, async t => {
      const { request, core, root, scratch, dshHome, calls } = isolatedHost(t, (ep, args) =>
        ep === 'session/create' ? {sessionId:'private-1',cwd:args.cwd} : {});
      const {session} = (await request('POST','sessions',{ephemeral:true})).json;
      const manager = core.ephemeralSessions;
      const record = manager.records.get('private-1');
      const marker = join(scratch,'.registry',record.token + '.json');
      const outside = join(root,'external');
      mkdirSync(outside);
      mkdirSync(dshHome,{recursive:true});
      if (change === 'linked-storage') symlinkSync(outside,join(dshHome,'sessions'),'dir');
      else mkdirSync(join(dshHome,'sessions'),{recursive:true});
      const ordinary = join(dshHome,'sessions','public.jsonl');
      const temporary = join(dshHome,'sessions','private-1.jsonl');
      writeFileSync(ordinary,'real edit');
      writeFileSync(temporary,'synthetic transcript');
      if (mode === 'boot') {
        clearTimeout(record.orphanTimer);
        manager.records.delete('private-1');
        simulateStoppedWriter(marker);
      }
      const meta = JSON.parse(readFileSync(marker,'utf8'));
      if (change === 'changed-id') meta.sessionId = 'public';
      writeFileSync(marker,JSON.stringify(meta));
      if (change === 'broken') writeFileSync(marker,'truncated {');
      if (change === 'missing') rmSync(marker);
      if (change === 'linked-marker') {
        const externalMarker = join(outside,'other.json');
        renameSync(marker,externalMarker);
        symlinkSync(externalMarker,marker);
      }
      if (change === 'replaced-folder') {
        renameSync(session.cwd,join(outside,'previous'));
        mkdirSync(session.cwd);
      }
      const sentinel = join(session.cwd,'owner');
      writeFileSync(sentinel,'keep');
      if (mode === 'boot') manager.sweepOrphanedOnBoot();
      if (mode === 'shutdown') core.dispose();
      if (mode === 'exit') {
        const close = await request('DELETE','sessions/private-1?ephemeral=true',{ephemeralLease:session.ephemeralLease});
        assert.equal(close.statusCode,409);
        assert.equal(calls.includes('session/delete'),false);
      }
      assert.equal(existsSync(sentinel),true);
      assert.equal(readFileSync(ordinary,'utf8'),'real edit');
      assert.equal(readFileSync(temporary,'utf8'),'synthetic transcript');
      assert.equal(existsSync(marker),change !== 'missing');
    });
  }
}
test('temporary cleanup never guesses ownership from a subagent-looking ordinary ID or user text', async t => {
  const {request, dshHome} = isolatedHost(t, (ep,args) =>
    ep === 'session/create' ? {sessionId:'leased',cwd:args.cwd} : {});
  const {session} = (await request('POST','sessions',{ephemeral:true})).json;
  const root = join(dshHome,'sessions','public');
  mkdirSync(root,{recursive:true});
  writeFileSync(join(root,'leased.jsonl'),JSON.stringify({childSessionId:'ordinary'}));
  for (const id of ['leased-subagent-independent','ordinary']) writeFileSync(join(root,id+'.jsonl'),'keep');
  await request('DELETE','sessions/leased?ephemeral=true',{ephemeralLease:session.ephemeralLease});
  assert.equal(existsSync(join(root,'leased.jsonl')),false);
  for (const id of ['leased-subagent-independent','ordinary']) assert.equal(readFileSync(join(root,id+'.jsonl'),'utf8'),'keep');
});

test('temporary recovery confirms the isolated writer process ended before cleaning actual registered artifacts', t => {
  const {root,dshHome,scratch,core} = isolatedHost(t,()=>({}));
  const script = [
    "import {EphemeralSessionManager} from " + JSON.stringify(new URL('../lib/ephemeral-sessions.js',import.meta.url).href) + ";",
    "import {mkdirSync,writeFileSync} from 'node:fs';",
    "import {join} from 'node:path';",
    "const [dshHome,ephemeralRootDir,root] = process.argv.slice(1);",
    "const mgr = new EphemeralSessionManager({dshHome,ephemeralRootDir});",
    "const rec = mgr.registerSession('child-fixture',mgr.allocateScratchDir());",
    "writeFileSync(join(root,'external.txt'),'updated');",
    "writeFileSync(join(rec.workDir,'private.txt'),'private');",
    "mkdirSync(join(dshHome,'sessions'),{recursive:true});",
    "writeFileSync(join(dshHome,'sessions','child-fixture.jsonl'),'private');",
    "const hex = mgr.trackAttachmentBuffer(rec.sessionId,Buffer.from('private'));",
    "const dir = join(dshHome,'attachments','v1','objects',hex.slice(0,2));",
    "mkdirSync(dir,{recursive:true});",
    "writeFileSync(join(dir,hex),'private');",
    "writeFileSync(join(root,'receipt.json'),JSON.stringify([rec.workDir,join(dir,hex)]));",
    // Bypass exit listeners in the synthetic writer. No host or user process is stopped.
    "process.reallyExit(0);",
  ].join('\n');
  const child = spawnSync(process.execPath,['--input-type=module','-e',script,dshHome,scratch,root],{encoding:'utf8',timeout:10000});
  assert.equal(child.status,0,child.stderr);
  const owned = [...JSON.parse(readFileSync(join(root,'receipt.json'),'utf8')),join(dshHome,'sessions','child-fixture.jsonl')];
  for (const item of owned) assert.equal(existsSync(item),true);
  assert.equal(core.ephemeralSessions.sweepOrphanedOnBoot(),1);
  for (const item of owned) assert.equal(existsSync(item),false);
  assert.equal(readFileSync(join(root,'external.txt'),'utf8'),'updated');
  assert.equal(core.ephemeralSessions.sweepOrphanedOnBoot(),0);
});

test('temporary recovery never treats a different plugin boot ID as a dead process', async t => {
  const {request,core} = isolatedHost(t, (ep,args) =>
    ep === 'session/create' ? {sessionId:'live-writer',cwd:args.cwd} : {});
  const {session} = (await request('POST','sessions',{ephemeral:true})).json;
  const mgr=core.ephemeralSessions;
  clearTimeout(mgr.records.get('live-writer').orphanTimer);
  mgr.records.delete('live-writer');
  mgr.bootId='another-plugin';
  assert.equal(mgr.sweepOrphanedOnBoot(),0);
  assert.equal(existsSync(session.cwd),true);
});

test('temporary legacy marker without matching session proof is reported, not removed', async t => {
  const {request,core,scratch,dshHome} = isolatedHost(t, (ep,args) =>
    ep === 'session/create' ? {sessionId:'fresh',cwd:args.cwd} : {});
  const token='ephem-old-unproven';
  const workDir=join(scratch,token);
  mkdirSync(workDir);
  mkdirSync(join(scratch,'.registry'),{recursive:true});
  const marker=join(scratch,'.registry',token+'.json');
  writeFileSync(marker,JSON.stringify({v:1,pid:99999999,bootId:'old',dshHome,sessionId:'ordinary',token,workDir,createdAtMs:1}));
  const saved=join(dshHome,'sessions','public','ordinary');
  mkdirSync(saved,{recursive:true});
  writeFileSync(join(saved,'keep'),'public');
  assert.equal(core.ephemeralSessions.sweepOrphanedOnBoot(),0);
  const created=await request('POST','sessions',{ephemeral:true});
  assert.equal(created.json.session.ephemeralCleanupPending,true);
  assert.equal(existsSync(workDir),true);
  assert.equal(existsSync(marker),true);
  assert.equal(readFileSync(join(saved,'keep'),'utf8'),'public');
});

test('ancestor symlink (macOS /var -> /private/var semantics) allows v1 recovery and fallback allocation, while direct symlinks are rejected', async (t) => {
  const { EphemeralSessionManager } = await import('../lib/ephemeral-sessions.js');
  const outer = mkdtempSync(join(tmpdir(), 'gb-ephem-ancestor-link-'));
  const realBase = join(outer, 'real-base');
  const linkBase = join(outer, 'link-base');
  const victimDir = join(outer, 'victim');
  mkdirSync(realBase, { recursive: true });
  mkdirSync(victimDir, { recursive: true });
  writeFileSync(join(victimDir, 'secret.txt'), 'must-not-delete');
  symlinkSync(realBase, linkBase, 'dir');
  t.after(() => rmSync(outer, { recursive: true, force: true }));

  // 1. v1 marker stored through an ancestor symlink (link-base -> real-base) sweeps cleanly.
  const logicalDshHome = join(linkBase, 'dsh-home');
  const logicalEphemRoot = join(linkBase, 'ephem-root');
  const tokenOk = 'ephem-ancestor-v1-ok';
  const workDirOk = join(logicalEphemRoot, tokenOk);
  const sessDirOk = join(logicalDshHome, 'sessions', `slug-${tokenOk}`, 'sid-v1-ok');
  mkdirSync(join(logicalEphemRoot, '.registry'), { recursive: true });
  mkdirSync(workDirOk, { recursive: true });
  mkdirSync(sessDirOk, { recursive: true });
  writeFileSync(join(workDirOk, 'temp.txt'), 'bye');
  writeFileSync(
    join(logicalEphemRoot, '.registry', `${tokenOk}.json`),
    JSON.stringify({
      v: 1,
      pid: 99999999,
      bootId: 'dead-boot',
      sessionId: 'sid-v1-ok',
      workDir: workDirOk,
      token: tokenOk,
      dshHome: logicalDshHome,
      createdAtMs: Date.now() - 5_000,
      createdDigests: [],
    }),
  );

  // 2. v1 marker whose workDir itself is a symlink to victimDir MUST be rejected.
  const tokenSymWork = 'ephem-v1-sym-work';
  const workDirSym = join(logicalEphemRoot, tokenSymWork);
  const sessDirSym = join(logicalDshHome, 'sessions', `slug-${tokenSymWork}`, 'sid-v1-sym');
  symlinkSync(victimDir, workDirSym, 'dir');
  mkdirSync(sessDirSym, { recursive: true });
  writeFileSync(
    join(logicalEphemRoot, '.registry', `${tokenSymWork}.json`),
    JSON.stringify({
      v: 1,
      pid: 99999999,
      bootId: 'dead-boot',
      sessionId: 'sid-v1-sym',
      workDir: workDirSym,
      token: tokenSymWork,
      dshHome: logicalDshHome,
      createdAtMs: Date.now() - 5_000,
      createdDigests: [],
    }),
  );

  const mgr = new EphemeralSessionManager({
    dshHome: logicalDshHome,
    ephemeralRootDir: logicalEphemRoot,
  });
  t.after(() => mgr.dispose());

  const swept = mgr.sweepOrphanedOnBoot();
  assert.equal(swept, 1);
  assert.equal(existsSync(workDirOk), false, 'legitimate ancestor-symlink v1 workDir must be swept');
  assert.equal(existsSync(sessDirOk), false, 'legitimate ancestor-symlink v1 transcript must be swept');
  assert.equal(existsSync(join(victimDir, 'secret.txt')), true, 'symlinked v1 workDir target must never be touched');
  assert.equal(mgr.cleanupPending, true, 'rejected symlinked v1 marker must keep cleanupPending=true');

  // 3. allocateScratchDir({ preferFallbackRoot: true }) works through ancestor symlink
  const fbAlloc = mgr.allocateScratchDir({ preferFallbackRoot: true });
  assert.ok(fbAlloc.workDir.startsWith(mgr.realFallbackRootDir), 'fallback allocation must succeed under ancestor symlink');
  assert.equal(existsSync(fbAlloc.workDir), true);
  mgr.abortPendingAllocation(fbAlloc);
  assert.equal(existsSync(fbAlloc.workDir), false);

  // 4. Direct symlink on fallbackEphemeralRootDir itself must be rejected (falls back to primaryRoot)
  const symlinkFbHome = join(linkBase, 'dsh-sym-fb');
  const primaryForSymFb = join(linkBase, 'primary-for-sym-fb');
  mkdirSync(symlinkFbHome, { recursive: true });
  symlinkSync(victimDir, join(symlinkFbHome, '.grassbag-ephemeral'), 'dir');
  const mgr2 = new EphemeralSessionManager({
    dshHome: symlinkFbHome,
    ephemeralRootDir: primaryForSymFb,
  });
  t.after(() => mgr2.dispose());
  const alloc2 = mgr2.allocateScratchDir({ preferFallbackRoot: true });
  assert.ok(!alloc2.workDir.startsWith(victimDir), 'must never allocate inside symlinked fallback root');
  assert.ok(alloc2.workDir.startsWith(mgr2.realEphemeralRootDir), 'must skip symlinked fallback root and use primary root');
  mgr2.abortPendingAllocation(alloc2);
});

test('temporary workspace end-to-end: writable, survives turn completion & session refreshes, visible across multi-turn tree/read/changes/references, blocks symlink escape, purges only on exit', async (t) => {
  const sandboxRoot = mkdtempSync(join(tmpdir(), 'gb-ephem-e2e-vis-'));
  const dshHome = join(sandboxRoot, 'dsh-home');
  const ephemRoot = join(sandboxRoot, 'ephem-root');
  const persistentWs = join(sandboxRoot, 'persistent-ws');
  const outsideDir = join(sandboxRoot, 'outside-secret');
  mkdirSync(dshHome, { recursive: true });
  mkdirSync(ephemRoot, { recursive: true });
  mkdirSync(persistentWs, { recursive: true });
  mkdirSync(outsideDir, { recursive: true });
  writeFileSync(join(persistentWs, 'persistent-only.txt'), 'DO NOT LEAK PERSISTENT WS\n', 'utf8');
  writeFileSync(join(outsideDir, 'secret.txt'), 'TOP SECRET OUTSIDE\n', 'utf8');
  t.after(() => {
    rmSync(sandboxRoot, { recursive: true, force: true });
  });

  let createdCwd = '';
  const ephemSid = 'ephem-e2e-vis-1';
  const permHistory = [];

  const endpoints = {
    'session/create': async (args) => {
      createdCwd = args?.cwd || '';
      return { sessionId: ephemSid, cwd: createdCwd };
    },
    'session/list': async () => [
      { sessionId: 'normal-sess-1', title: '普通会话', cwd: persistentWs, updatedAt: Date.now() },
      { sessionId: ephemSid, title: '临时聊天', cwd: createdCwd, updatedAt: Date.now() },
    ],
    'session/page': async () => ({ records: [], hasMore: false }),
    'session/delete': async () => ({ ok: true }),
    'workspace/list': async () => [
      { workspaceId: 'ws-persist', path: persistentWs, title: 'Persistent', sessionIds: ['normal-sess-1'] },
    ],
    'commands/execute': async (args) => {
      permHistory.push(args?.line || '');
      return { matched: true, result: { kind: 'success', text: 'ok' } };
    },
    // Deliberately return persistent workspace entries if mistakenly called for an ephemeral session!
    'workspaceFiles/list': async () => ({
      path: '',
      entries: [{ name: 'persistent-only.txt', type: 'file', path: 'persistent-only.txt' }],
    }),
    'workspaceFiles/read': async () => ({
      path: 'persistent-only.txt',
      text: 'DO NOT LEAK PERSISTENT WS\n',
      eof: true,
    }),
    'fileReferences/list': async () => [],
    'sessionReferenceResolver/candidates': async () => [
      { sessionId: 'normal-sess-1', title: '普通会话', cwd: persistentWs },
    ],
  };

  const gateway = {
    has: (ep) => Object.prototype.hasOwnProperty.call(endpoints, ep),
    call: async (ep, args) => {
      if (!endpoints[ep]) throw new Error(`unexpected rpc ${ep}`);
      return endpoints[ep](args);
    },
  };
  const ctx = {
    get: (k) => (k === 'connection' ? { operator: { id: 'peer-1' }, admit: () => ({ peer: { id: 'peer-1' } }) } : undefined),
  };

  const core = createGbridgeCore(ctx, {
    gateway,
    dshHome,
    ephemeralRootDir: ephemRoot,
    ephemeralOrphanTtlMs: 60_000,
  });
  t.after(() => core.dispose());

  // 1. Create temporary session with workspace-write permission
  const createRes = createHttpRes();
  await core.handleHttp(
    createHttpReq('POST', '/gbridge/v1/sessions', {
      body: { ephemeral: true, permission: 'workspace-write' },
    }),
    createRes,
  );
  assert.equal(createRes.statusCode, 201);
  assert.equal(createRes.json?.session?.sessionId, ephemSid);
  assert.equal(createRes.json?.session?.ephemeral, true);
  assert.ok(createdCwd && existsSync(createdCwd), 'temporary scratch dir must be created');
  assert.deepEqual(permHistory, ['/permission workspace-write']);

  // Keep active subscriber attached (simulating active Temporary Chat screen)
  core.ephemeralSessions.noteChannelSubscribed(ephemSid, `session:${ephemSid}`);

  // 2. Turn 1 writes files into the temporary workspace (both via tool disk write and HTTP write/mutate APIs)
  writeFileSync(join(createdCwd, 'index.html'), '<h1>Hello Temp</h1>\n<p>Turn 1</p>\n', 'utf8');
  writeFileSync(join(createdCwd, 'empty.txt'), '', 'utf8');
  const writeApiRes = createHttpRes();
  await core.handleHttp(
    createHttpReq('PUT', `/gbridge/v1/workspaces/${ephemSid}/files/content`, {
      body: { path: 'src/app.js', content: 'export const turn = 1;\n' },
    }),
    writeApiRes,
  );
  assert.equal(writeApiRes.statusCode, 200);
  assert.equal(writeApiRes.json?.saved, true);

  // 3. Simulate turn completion + sessions/workspaces refresh (must NOT delete temporary workspace!)
  core.ephemeralSessions.noteSubscriberChange(ephemSid, { isTurnActive: false });
  const listRes = createHttpRes();
  await core.handleHttp(createHttpReq('GET', '/gbridge/v1/sessions'), listRes);
  assert.equal(listRes.statusCode, 200);
  assert.equal(listRes.json?.sessions?.some((s) => s.id === ephemSid), false, 'ephemeral session must stay hidden from /sessions');
  assert.equal(existsSync(join(createdCwd, 'index.html')), true, 'turn 1 artifact must survive turn completion and /sessions refresh');

  // 4. Verify tree, read, changes, search, and @references all see the temporary workspace (NEVER persistent workspace!)
  const treeRes = createHttpRes();
  await core.handleHttp(createHttpReq('GET', `/gbridge/v1/workspaces/${ephemSid}/files/tree`), treeRes);
  assert.equal(treeRes.statusCode, 200);
  const rawTreeEntries = Array.isArray(treeRes.json?.entries)
    ? treeRes.json.entries
    : (treeRes.json?.entries?.entries || []);
  const treeNames = rawTreeEntries.map((e) => e.name).sort();
  assert.deepEqual(treeNames, ['empty.txt', 'index.html', 'src']);
  assert.equal(treeNames.includes('persistent-only.txt'), false, 'must never fall back to persistent workspace');

  const readRes = createHttpRes();
  await core.handleHttp(
    createHttpReq('GET', `/gbridge/v1/workspaces/${ephemSid}/files/read?path=index.html`),
    readRes,
  );
  assert.equal(readRes.statusCode, 200);
  assert.ok(String(readRes.json?.file?.text || '').includes('Hello Temp'));

  const changesRes = createHttpRes();
  await core.handleHttp(createHttpReq('GET', `/gbridge/v1/workspaces/${ephemSid}/files/changes`), changesRes);
  assert.equal(changesRes.statusCode, 200);
  assert.equal(changesRes.json?.changes?.source, 'ephemeral-scratch');
  const changedPaths = (changesRes.json?.changes?.files || []).map((f) => f.path).sort();
  assert.deepEqual(changedPaths, ['empty.txt', 'index.html', 'src/app.js']);
  const htmlChange = changesRes.json.changes.files.find((f) => f.path === 'index.html');
  assert.equal(htmlChange?.status, 'added');
  assert.ok((htmlChange?.additions || 0) >= 2);
  assert.ok(String(htmlChange?.patch || '').includes('+<h1>Hello Temp</h1>'));

  const refRes = createHttpRes();
  await core.handleHttp(createHttpReq('GET', `/gbridge/v1/sessions/${ephemSid}/references?q=app`), refRes);
  assert.equal(refRes.statusCode, 200);
  assert.deepEqual(refRes.json?.sessions, [], 'ephemeral @references must never leak persistent sessions');
  assert.deepEqual(
    (refRes.json?.files || []).map((f) => f.path),
    ['src/app.js'],
    'ephemeral @references must fall back to active temporary scratch files when fileReferences/list is empty',
  );

  // 5. Turn 2 modifies Turn 1 artifact and creates a new file -> both remain visible and readable
  writeFileSync(join(createdCwd, 'src', 'app.js'), 'export const turn = 2;\n', 'utf8');
  const mutateRes = createHttpRes();
  await core.handleHttp(
    createHttpReq('POST', `/gbridge/v1/workspaces/${ephemSid}/files/mutate`, {
      body: { action: 'create', path: 'turn2.md', content: '# Round 2\n' },
    }),
    mutateRes,
  );
  assert.equal(mutateRes.statusCode, 201);

  const readTurn2Res = createHttpRes();
  await core.handleHttp(
    createHttpReq('GET', `/gbridge/v1/workspaces/${ephemSid}/files/read?path=src/app.js`),
    readTurn2Res,
  );
  assert.equal(readTurn2Res.statusCode, 200);
  assert.ok(String(readTurn2Res.json?.file?.text || '').includes('turn = 2'));

  const changesTurn2Res = createHttpRes();
  await core.handleHttp(createHttpReq('GET', `/gbridge/v1/workspaces/${ephemSid}/files/changes`), changesTurn2Res);
  assert.deepEqual(
    (changesTurn2Res.json?.changes?.files || []).map((f) => f.path).sort(),
    ['empty.txt', 'index.html', 'src/app.js', 'turn2.md'],
  );

  // 6. Security red line: path traversal and escaping symlinks inside temporary workspace MUST be rejected
  symlinkSync(join(outsideDir, 'secret.txt'), join(createdCwd, 'escape-link.txt'));
  const travRes = createHttpRes();
  await core.handleHttp(
    createHttpReq('GET', `/gbridge/v1/workspaces/${ephemSid}/files/read?path=${encodeURIComponent('../outside-secret/secret.txt')}`),
    travRes,
  );
  assert.equal(travRes.statusCode, 403);
  assert.equal(travRes.json?.error?.code, 'gbridge/path_outside_workspace');

  const symReadRes = createHttpRes();
  await core.handleHttp(
    createHttpReq('GET', `/gbridge/v1/workspaces/${ephemSid}/files/read?path=escape-link.txt`),
    symReadRes,
  );
  assert.equal(symReadRes.statusCode, 403);
  assert.equal(symReadRes.json?.error?.code, 'gbridge/path_outside_workspace');

  const symWriteRes = createHttpRes();
  await core.handleHttp(
    createHttpReq('PUT', `/gbridge/v1/workspaces/${ephemSid}/files/content`, {
      body: { path: 'escape-link.txt', content: 'HACKED' },
    }),
    symWriteRes,
  );
  assert.equal(symWriteRes.statusCode, 403);
  assert.equal(readFileSync(join(outsideDir, 'secret.txt'), 'utf8'), 'TOP SECRET OUTSIDE\n');

  // Escaping symlink must also be excluded from changes & references
  const changesWithSymRes = createHttpRes();
  await core.handleHttp(createHttpReq('GET', `/gbridge/v1/workspaces/${ephemSid}/files/changes`), changesWithSymRes);
  assert.equal(
    (changesWithSymRes.json?.changes?.files || []).some((f) => f.path.includes('escape-link')),
    false,
  );
  const refsWithSymRes = createHttpRes();
  await core.handleHttp(createHttpReq('GET', `/gbridge/v1/sessions/${ephemSid}/references?q=escape`), refsWithSymRes);
  assert.deepEqual(refsWithSymRes.json?.files, []);

  // 7. Explicit exit purges scratch dir completely and returns 410 afterwards
  const delRes = createHttpRes();
  await core.handleHttp(createHttpReq('DELETE', `/gbridge/v1/sessions/${ephemSid}?ephemeral=true`), delRes);
  assert.equal(delRes.statusCode, 200);
  assert.equal(existsSync(createdCwd), false, 'temporary scratch dir must be shredded on exit');

  const afterExitTree = createHttpRes();
  await core.handleHttp(createHttpReq('GET', `/gbridge/v1/workspaces/${ephemSid}/files/tree`), afterExitTree);
  assert.equal(afterExitTree.statusCode, 410);
  assert.equal(afterExitTree.json?.error?.code, 'gbridge/ephemeral_expired');
});
