import test from 'node:test';
import assert from 'node:assert/strict';
import { createHash } from 'node:crypto';
import {
  existsSync,
  mkdirSync,
  mkdtempSync,
  readFileSync,
  rmSync,
  symlinkSync,
  utimesSync,
  writeFileSync,
} from 'node:fs';
import { createRequire } from 'node:module';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { Readable } from 'node:stream';
import { createGbridgeCore } from '../lib/index.js';
import { EphemeralSessionManager } from '../lib/ephemeral-sessions.js';

function sha256(bufOrText) {
  return createHash('sha256').update(bufOrText).digest('hex');
}

function writeProjcacheDoc(dshHome, sid, { cwd = '/project', prompt = 'secret prompt', response = 'secret reply' } = {}) {
  const dir = join(dshHome, 'storages', 'session_projcache', 'sessions');
  mkdirSync(dir, { recursive: true });
  const file = join(dir, `${sid}.json`);
  const doc = {
    version: 1,
    record: {
      identity: {
        formatVersion: 2,
        createdAt: Date.now(),
        cwd,
        isSeeded: false,
        inheritedEventCount: 0,
      },
      rows: {
        workingDirectory: { ver: 1, seq: 1, val: cwd },
        titleInput: { ver: 1, seq: 1, val: { first: { text: prompt } } },
        titleSnapshot: { ver: 1, seq: 1, val: { title: prompt.slice(0, 20) } },
        turnOutline: { ver: 1, seq: 2, val: [{ prompt, response }] },
        systemSections: { ver: 1, seq: 0, val: [{ text: 'system prompt section' }] },
      },
    },
  };
  writeFileSync(file, `${JSON.stringify(doc)}\n`, 'utf8');
  return file;
}

function writeRequestImage(dshHome, variantHex, bytes = Buffer.from('fake-jpeg-bytes')) {
  const prefix = variantHex.slice(0, 2);
  const bucket = join(dshHome, 'cache', 'attachments', 'request-images', prefix);
  mkdirSync(bucket, { recursive: true });
  const file = join(bucket, variantHex);
  writeFileSync(file, bytes);
  return { file, bucket };
}

function writeAttachmentObject(dshHome, data) {
  const buf = Buffer.isBuffer(data) ? data : Buffer.from(data);
  const hex = sha256(buf);
  const prefix = hex.slice(0, 2);
  const bucket = join(dshHome, 'attachments', 'v1', 'objects', prefix);
  mkdirSync(bucket, { recursive: true });
  const file = join(bucket, hex);
  writeFileSync(file, buf);
  return { hex, file, bucket };
}

function writeFilesV3Index(dshHome, records) {
  const dir = join(dshHome, 'llm-deepseek');
  mkdirSync(dir, { recursive: true });
  const file = join(dir, 'files-v3.json');
  writeFileSync(file, `${JSON.stringify({ formatVersion: 3, records }, null, 2)}\n`, 'utf8');
  return file;
}

/**
 * Simulates DSH's `@deepseek-ai/dsh-session-projection-cache` + `dsh-storage-domain`
 * serialized write chain + `session/disposed` async `flushSoft(session, 'detach')` behavior.
 */
function createMockDshContextWithProjcache(dshHome, { delayBeforePutMs = 0 } = {}) {
  const listeners = new Map();
  const records = new Map();
  const dirty = new Map();
  let chain = Promise.resolve();
  const projDir = join(dshHome, 'storages', 'session_projcache', 'sessions');

  const emit = (eventName, ...args) => {
    for (const fn of listeners.get(eventName) ?? []) {
      fn(...args);
    }
  };

  const enqueue = (job) => {
    const res = chain.then(job);
    chain = res.then(() => {}, () => {});
    return res;
  };

  const table = {
    get: (key) => records.get(key),
    put: (key, val) =>
      enqueue(async () => {
        mkdirSync(projDir, { recursive: true });
        writeFileSync(join(projDir, `${key}.json`), `${JSON.stringify({ version: 1, record: val })}\n`, 'utf8');
        records.set(key, val);
        emit('domain/changed', {
          domain: 'session_projcache',
          table: 'sessions',
          key,
          operation: 'put',
          value: val,
        });
      }),
    delete: (key) =>
      enqueue(async () => {
        if (!records.has(key)) return false;
        rmSync(join(projDir, `${key}.json`), { force: true });
        records.delete(key);
        emit('domain/changed', {
          domain: 'session_projcache',
          table: 'sessions',
          key,
          operation: 'deleted',
        });
        return true;
      }),
    deleteMany: (keys) =>
      enqueue(async () => {
        let count = 0;
        for (const key of new Set(keys)) {
          if (!records.has(key)) continue;
          rmSync(join(projDir, `${key}.json`), { force: true });
          records.delete(key);
          count += 1;
        }
        return count;
      }),
  };

  const sessionProjectionCache = {
    table,
    dirty,
    async flushSoft(session) {
      if (delayBeforePutMs > 0) {
        await new Promise((r) => setTimeout(r, delayBeforePutMs));
      }
      await table.put(session.id, {
        identity: {
          formatVersion: 2,
          createdAt: Date.now(),
          cwd: session.header?.cwd || '',
          isSeeded: false,
          inheritedEventCount: 0,
        },
        rows: {
          workingDirectory: { ver: 1, seq: 1, val: session.header?.cwd || '' },
          turnOutline: { ver: 1, seq: 1, val: [{ prompt: 'late flush secret', response: 'late flush reply' }] },
        },
      });
    },
  };

  const sessionsMap = new Map();
  const sessionsSvc = {
    store: sessionsMap,
    get: (sid) => sessionsMap.get(sid)?.session,
    list: () => [...sessionsMap.values()].map((e) => e.session),
    mountLiveSession(sid, cwd) {
      const session = {
        id: sid,
        header: { id: sid, cwd },
        snapshotEvents: () => [],
      };
      sessionsMap.set(sid, {
        session,
        detach() {
          if (!sessionsMap.has(sid)) return;
          sessionsMap.delete(sid);
          emit('session/disposed', session);
        },
      });
      return session;
    },
  };

  const attachmentsSvc = {
    async readImageRequest(ref, target) {
      const variantHex = sha256(`${ref.attachmentId}:${target?.width ?? 1024}x${target?.height ?? 1024}`);
      writeRequestImage(dshHome, variantHex, Buffer.from(`resized-${variantHex.slice(0, 8)}`));
      return {
        variantId: `sha256:${variantHex}`,
        attachment: ref,
        data: Buffer.from('resized'),
        mediaType: 'image/jpeg',
        bytes: 7,
        width: 512,
        height: 512,
      };
    },
  };

  const services = new Map([
    ['connection', { admit: () => ({ peer: { id: 'test-peer' } }) }],
    ['sessions', sessionsSvc],
    ['sessionProjectionCache', sessionProjectionCache],
    ['attachments', attachmentsSvc],
  ]);

  const ctx = {
    get: (name) => services.get(name),
    on(eventName, fn, opts = {}) {
      const list = listeners.get(eventName) ?? [];
      if (opts.prepend) list.unshift(fn);
      else list.push(fn);
      listeners.set(eventName, list);
      return () => {
        const cur = listeners.get(eventName) ?? [];
        const idx = cur.indexOf(fn);
        if (idx >= 0) cur.splice(idx, 1);
      };
    },
    inject(deps, cb) {
      if (Array.isArray(deps) && deps.includes('attachments')) {
        cb({ attachments: attachmentsSvc, get: (n) => services.get(n) });
      }
      return () => {};
    },
    parallel: async () => [],
    logger: { debug() {}, info() {}, warn() {}, error() {} },
  };

  // Register DSH's `session/disposed` listener BEFORE `dsh-gbridge` attaches its guards
  // (exact production plugin startup order).
  ctx.on('session/disposed', (session) => {
    void sessionProjectionCache.flushSoft(session);
  });

  return { ctx, sessionsSvc, sessionProjectionCache, attachmentsSvc, table, records, dirty };
}

async function callJson(core, method, path, body = undefined) {
  const buf = body !== undefined ? Buffer.from(JSON.stringify(body), 'utf8') : Buffer.alloc(0);
  const req = Readable.from(buf.length > 0 ? [buf] : []);
  req.method = method;
  req.url = `/gbridge/v1/${path.replace(/^\//, '')}`;
  req.headers = {
    host: '127.0.0.1:13080',
    cookie: 'dsh-auth=ok',
    ...(body !== undefined ? { 'content-type': 'application/json' } : {}),
  };
  req.socket = { remoteAddress: '127.0.0.1' };
  const chunks = [];
  const res = {
    statusCode: 200,
    headers: {},
    setHeader(k, v) { this.headers[k.toLowerCase()] = v; },
    writeHead(code, hdrs = {}) {
      this.statusCode = code;
      for (const [k, v] of Object.entries(hdrs)) this.headers[k.toLowerCase()] = v;
    },
    write(chunk) {
      chunks.push(Buffer.isBuffer(chunk) ? chunk : Buffer.from(String(chunk)));
    },
    end(chunk) {
      if (chunk !== undefined && chunk !== null) {
        chunks.push(Buffer.isBuffer(chunk) ? chunk : Buffer.from(String(chunk)));
      }
      const raw = Buffer.concat(chunks).toString('utf8');
      this.json = raw ? JSON.parse(raw) : null;
    },
  };
  await core.handleHttp(req, res);
  return { statusCode: res.statusCode, json: res.json };
}

test('ephemeral exit clears session_projcache even when session/disposed triggers async flushSoft, and deletes request-images + empty buckets + files-v3 index', async (t) => {
  const root = mkdtempSync(join(tmpdir(), 'gb-cache-race-ephem-'));
  const dshHome = join(root, 'dsh-home');
  const scratch = join(root, 'scratch');
  mkdirSync(dshHome, { recursive: true });
  t.after(() => rmSync(root, { recursive: true, force: true }));

  const { ctx, sessionsSvc, sessionProjectionCache, attachmentsSvc } = createMockDshContextWithProjcache(dshHome);

  // Pre-existing persistent session + its own projcache + shared image + request-image
  const permSid = 'perm-session-1';
  const sharedImg = writeAttachmentObject(dshHome, Buffer.from('shared-image-bytes'));
  const sharedVariantHex = sha256('shared-variant-for-perm-1');
  const sharedReqImg = writeRequestImage(dshHome, sharedVariantHex, Buffer.from('shared-resized-jpeg'));
  const permProjFile = writeProjcacheDoc(dshHome, permSid, { cwd: join(root, 'real-project'), prompt: 'normal chat' });
  const permTranscriptDir = join(dshHome, 'sessions', 'real-project');
  mkdirSync(permTranscriptDir, { recursive: true });
  writeFileSync(
    join(permTranscriptDir, `${permSid}.jsonl`),
    JSON.stringify({ type: 'message', attachmentId: `sha256:${sharedImg.hex}` }) + '\n',
  );
  const scopeHex = sha256('deepseek-scope');
  writeFilesV3Index(dshHome, [
    {
      scope: scopeHex,
      attachmentId: `sha256:${sharedImg.hex}`,
      variantId: `sha256:${sharedVariantHex}`,
      fileId: 'file-shared',
      bytes: 123,
      createdAt: Date.now() - 10_000,
      expiresAt: Date.now() + 3600_000,
    },
  ]);

  const gateway = {
    has: (ep) => ['session/create', 'session/cancel', 'session/delete', 'session/list'].includes(ep),
    resolvePeer: () => ({ id: 'test-peer' }),
    openRemoteEvents: () => null,
    call: async (ep, args) => {
      if (ep === 'session/create') {
        const sid = 'ephem-race-1';
        sessionsSvc.mountLiveSession(sid, args.cwd);
        return { sessionId: sid, cwd: args.cwd };
      }
      if (ep === 'session/list') return [];
      return { ok: true };
    },
  };

  const core = createGbridgeCore(ctx, {
    gateway,
    dshHome,
    ephemeralRootDir: scratch,
    ephemeralOrphanTtlMs: 0,
    autoUpdaterOptions: { enabled: false },
  });
  t.after(() => core.dispose());

  // 1. Create ephemeral session (snapshots baseline request-images containing `sharedVariantHex`).
  const created = await callJson(core, 'POST', 'sessions', { ephemeral: true });
  assert.equal(created.statusCode, 201);
  const { sessionId: ephemSid, cwd: ephemCwd, ephemeralLease } = created.json.session;

  // 2. Simulate ephemeral session creating:
  //    - projcache entry + .deleting / .bak sidecars + an armed dirty interval timer
  //    - private uploaded image -> readImageRequest (observed by our hook!) + files-v3 entry
  //    - unmapped generated image in request-images (e.g. non-DeepSeek provider)
  //    - also reusing the pre-existing `sharedImg` (borrowed!)
  const ephemProjFile = writeProjcacheDoc(dshHome, ephemSid, {
    cwd: ephemCwd,
    prompt: 'my private ephemeral question',
    response: 'private answer',
  });
  const ephemBakFile = `${ephemProjFile}.bak.202612260745`;
  writeFileSync(ephemBakFile, '{}');
  let dirtyTimerFired = false;
  const armedTimer = setTimeout(() => { dirtyTimerFired = true; }, 25);
  sessionProjectionCache.dirty.set(sessionsSvc.get(ephemSid), { pending: 1, timer: armedTimer });

  const privBytes = Buffer.from('private-ephemeral-photo');
  const privHex = core.ephemeralSessions.trackAttachmentBuffer(ephemSid, privBytes);
  const privObj = writeAttachmentObject(dshHome, privBytes);
  assert.equal(privObj.hex, privHex);
  const privReqResult = await attachmentsSvc.readImageRequest(
    { attachmentId: `sha256:${privHex}`, mediaType: 'image/jpeg', bytes: privBytes.length, width: 1200, height: 900 },
    { width: 1024, height: 1024 },
  );
  const privVariantHex = privReqResult.variantId.slice('sha256:'.length);
  const privReqBucket = join(dshHome, 'cache', 'attachments', 'request-images', privVariantHex.slice(0, 2));
  const privReqFile = join(privReqBucket, privVariantHex);

  // Also add an unmapped provider request-image written during this ephemeral session
  const unmappedVarHex = sha256('unmapped-claude-request-image');
  const unmappedReq = writeRequestImage(dshHome, unmappedVarHex, Buffer.from('unmapped-jpeg'));

  // Update files-v3.json to include both shared and private records
  writeFilesV3Index(dshHome, [
    {
      scope: scopeHex,
      attachmentId: `sha256:${sharedImg.hex}`,
      variantId: `sha256:${sharedVariantHex}`,
      fileId: 'file-shared',
      bytes: 123,
      createdAt: Date.now() - 10_000,
      expiresAt: Date.now() + 3600_000,
    },
    {
      scope: scopeHex,
      attachmentId: `sha256:${privHex}`,
      variantId: `sha256:${privVariantHex}`,
      fileId: 'file-private',
      bytes: 456,
      createdAt: Date.now(),
      expiresAt: Date.now() + 3600_000,
    },
  ]);

  // Also reference the shared image inside ephemeral session (must be treated as borrowed)
  core.ephemeralSessions.trackAttachmentBuffer(ephemSid, Buffer.from('shared-image-bytes'));

  assert.equal(existsSync(ephemProjFile), true);
  assert.equal(existsSync(privReqFile), true);
  assert.equal(existsSync(unmappedReq.file), true);

  // 3. Exit temporary chat -> triggers teardown -> session/disposed -> async flushSoft race!
  const closed = await callJson(core, 'DELETE', `sessions/${ephemSid}?ephemeral=true`, { ephemeralLease });
  assert.equal(closed.statusCode, 200);
  assert.equal(closed.json.deleted, true);

  // Wait past the old dirtyTimer window to confirm it was cancelled and no late flush recreated files
  await new Promise((r) => setTimeout(r, 40));

  assert.equal(dirtyTimerFired, false, 'dirty interval timer must be cancelled before teardown');
  assert.equal(existsSync(ephemProjFile), false, 'ephemeral session_projcache JSON must be completely deleted even with session/disposed async flush');
  assert.equal(existsSync(ephemBakFile), false, 'ephemeral session_projcache .bak sidecar must be deleted');
  assert.equal(sessionProjectionCache.table.get(ephemSid), undefined, 'in-memory projection cache must be evicted');
  assert.equal(existsSync(privObj.file), false, 'exclusive ephemeral attachment object must be deleted');
  assert.equal(existsSync(privReqFile), false, 'ephemeral request-image must be deleted');
  assert.equal(existsSync(privReqBucket), false, 'empty 2-hex bucket dir for private request-image must be removed');
  assert.equal(existsSync(unmappedReq.file), false, 'unmapped ephemeral request-image must be deleted');
  assert.equal(existsSync(unmappedReq.bucket), false, 'empty 2-hex bucket dir for unmapped request-image must be removed');

  // Verify persistent session and shared image are 100% preserved!
  assert.equal(existsSync(permProjFile), true, 'persistent session_projcache must be 100% preserved');
  assert.equal(existsSync(sharedImg.file), true, 'shared persistent attachment object must be 100% preserved');
  assert.equal(existsSync(sharedReqImg.file), true, 'shared persistent request-image must be 100% preserved');

  const remainingV3 = JSON.parse(readFileSync(join(dshHome, 'llm-deepseek', 'files-v3.json'), 'utf8')).records;
  assert.equal(remainingV3.length, 1, 'private record must be scrubbed from files-v3.json');
  assert.equal(remainingV3[0].fileId, 'file-shared', 'shared persistent record must remain in files-v3.json');
});

test('delayed session/disposed flushSoft finishing 30ms AFTER purgeSession returns is caught and evicted via domain/changed guard', async (t) => {
  const root = mkdtempSync(join(tmpdir(), 'gb-cache-late-flush-'));
  const dshHome = join(root, 'dsh-home');
  const scratch = join(root, 'scratch');
  mkdirSync(dshHome, { recursive: true });
  t.after(() => rmSync(root, { recursive: true, force: true }));

  // Delay flushSoft put by 30ms (simulating slow sessions.flush before table.put)
  const { ctx, sessionsSvc, sessionProjectionCache } = createMockDshContextWithProjcache(dshHome, {
    delayBeforePutMs: 30,
  });

  const gateway = {
    has: (ep) => ['session/create', 'session/cancel', 'session/delete', 'session/list'].includes(ep),
    resolvePeer: () => ({ id: 'test-peer' }),
    openRemoteEvents: () => null,
    call: async (ep, args) => {
      if (ep === 'session/create') {
        const sid = 'ephem-delayed-1';
        sessionsSvc.mountLiveSession(sid, args.cwd);
        return { sessionId: sid, cwd: args.cwd };
      }
      return [];
    },
  };

  const core = createGbridgeCore(ctx, {
    gateway,
    dshHome,
    ephemeralRootDir: scratch,
    ephemeralOrphanTtlMs: 0,
    autoUpdaterOptions: { enabled: false },
  });
  t.after(() => core.dispose());

  const created = await callJson(core, 'POST', 'sessions', { ephemeral: true });
  assert.equal(created.statusCode, 201);
  const { sessionId: ephemSid, ephemeralLease } = created.json.session;

  const closed = await callJson(core, 'DELETE', `sessions/${ephemSid}?ephemeral=true`, { ephemeralLease });
  assert.equal(closed.statusCode, 200);

  // Wait for the 30ms delayed flushSoft to land AND our domain/changed reactive guard to evict it
  await new Promise((r) => setTimeout(r, 80));

  const projPath = join(dshHome, 'storages', 'session_projcache', 'sessions', `${ephemSid}.json`);
  assert.equal(existsSync(projPath), false, 'late flushSoft write after purge must be immediately evicted');
  assert.equal(sessionProjectionCache.table.get(ephemSid), undefined, 'in-memory table entry must be evicted');
});

test('ordinary persistent session permanent DELETE fixes session/disposed projcache race and cleans exclusive request-images without touching surviving sessions', async (t) => {
  const root = mkdtempSync(join(tmpdir(), 'gb-cache-persistent-del-'));
  const dshHome = join(root, 'dsh-home');
  const scratch = join(root, 'scratch');
  mkdirSync(dshHome, { recursive: true });
  t.after(() => rmSync(root, { recursive: true, force: true }));

  const { ctx, sessionsSvc, sessionProjectionCache } = createMockDshContextWithProjcache(dshHome);

  const doomedSid = 'perm-doomed-1';
  const survivorSid = 'perm-survivor-1';
  sessionsSvc.mountLiveSession(doomedSid, join(root, 'proj'));
  sessionsSvc.mountLiveSession(survivorSid, join(root, 'proj'));

  const doomedImg = writeAttachmentObject(dshHome, Buffer.from('doomed-only-img'));
  const sharedImg = writeAttachmentObject(dshHome, Buffer.from('shared-perm-img'));
  const doomedVarHex = sha256('doomed-variant-1');
  const sharedVarHex = sha256('shared-variant-1');
  const doomedReq = writeRequestImage(dshHome, doomedVarHex);
  const sharedReq = writeRequestImage(dshHome, sharedVarHex);

  const sessDir = join(dshHome, 'sessions', 'proj');
  mkdirSync(sessDir, { recursive: true });
  writeFileSync(
    join(sessDir, `${doomedSid}.jsonl`),
    JSON.stringify({ attachmentId: `sha256:${doomedImg.hex}` }) + '\n' +
    JSON.stringify({ attachmentId: `sha256:${sharedImg.hex}` }) + '\n',
  );
  writeFileSync(
    join(sessDir, `${survivorSid}.jsonl`),
    JSON.stringify({ attachmentId: `sha256:${sharedImg.hex}` }) + '\n',
  );

  const doomedProj = writeProjcacheDoc(dshHome, doomedSid, { cwd: join(root, 'proj'), prompt: 'doomed prompt' });
  const survivorProj = writeProjcacheDoc(dshHome, survivorSid, { cwd: join(root, 'proj'), prompt: 'survivor prompt' });

  const scopeHex = sha256('scope');
  writeFilesV3Index(dshHome, [
    {
      scope: scopeHex,
      attachmentId: `sha256:${doomedImg.hex}`,
      variantId: `sha256:${doomedVarHex}`,
      fileId: 'file-doomed',
      bytes: 10,
      createdAt: Date.now() - 5_000,
      expiresAt: Date.now() + 3600_000,
    },
    {
      scope: scopeHex,
      attachmentId: `sha256:${sharedImg.hex}`,
      variantId: `sha256:${sharedVarHex}`,
      fileId: 'file-shared',
      bytes: 20,
      createdAt: Date.now() - 5_000,
      expiresAt: Date.now() + 3600_000,
    },
  ]);

  const gateway = {
    has: (ep) => ['session/cancel', 'session/delete', 'session/list'].includes(ep),
    resolvePeer: () => ({ id: 'test-peer' }),
    openRemoteEvents: () => null,
    call: async (ep) => (ep === 'session/list' ? [] : { ok: true }),
  };

  const core = createGbridgeCore(ctx, {
    gateway,
    dshHome,
    ephemeralRootDir: scratch,
    ephemeralOrphanTtlMs: 0,
    autoUpdaterOptions: { enabled: false },
  });
  t.after(() => core.dispose());

  const delRes = await callJson(core, 'DELETE', `sessions/${doomedSid}`);
  assert.equal(delRes.statusCode, 200);
  assert.equal(delRes.json.deleted, true);

  assert.equal(existsSync(doomedProj), false, 'deleted persistent session projcache must NOT remain after session/disposed flush');
  assert.equal(sessionProjectionCache.table.get(doomedSid), undefined);
  assert.equal(existsSync(doomedImg.file), false, 'exclusive attachment of deleted persistent session must be removed');
  assert.equal(existsSync(doomedReq.file), false, 'exclusive request-image of deleted persistent session must be removed');
  assert.equal(existsSync(doomedReq.bucket), false, 'empty bucket dir must be removed');

  assert.equal(existsSync(survivorProj), true, 'surviving persistent session projcache must remain untouched');
  assert.equal(existsSync(sharedImg.file), true, 'shared attachment must remain untouched');
  assert.equal(existsSync(sharedReq.file), true, 'shared request-image must remain untouched');
});

test('boot sweepOrphanedOnBoot cleans historical ephemeral/deleted/orphan projcache and orphaned request-images while 100% preserving surviving persistent sessions and active-turn grace window', async (t) => {
  const root = mkdtempSync(join(tmpdir(), 'gb-cache-boot-sweep-'));
  const dshHome = join(root, 'dsh-home');
  const scratch = join(root, 'scratch');
  mkdirSync(dshHome, { recursive: true });
  t.after(() => rmSync(root, { recursive: true, force: true }));

  // 1. Set up surviving persistent session with transcript & attachment & mapped request-image
  const permSid = 'perm-keep-1';
  const permAtt = writeAttachmentObject(dshHome, Buffer.from('perm-keep-image'));
  const permVarHex = sha256('perm-keep-variant');
  const permReq = writeRequestImage(dshHome, permVarHex);
  const directPermReq = writeRequestImage(dshHome, permAtt.hex);
  const permSessionsDir = join(dshHome, 'sessions', 'my-workspace');
  mkdirSync(permSessionsDir, { recursive: true });
  writeFileSync(
    join(permSessionsDir, `${permSid}.jsonl`),
    JSON.stringify({ attachmentId: `sha256:${permAtt.hex}` }) + '\n',
  );
  const permProj = writeProjcacheDoc(dshHome, permSid, { cwd: join(root, 'my-workspace'), prompt: 'keep me' });

  // 2. Historical leaked projcache files (no registry marker!):
  //    (a) Historical temporary chat projcache with ephemeral sandbox cwd (like the 45 files on device)
  const histEphemProj = writeProjcacheDoc(dshHome, 'hist-ephem-45', {
    cwd: '/data/user/0/dev.grassbag/cache/grassbag-ephemeral/ephem-11111111-2222-4333-8444-555555555555',
    prompt: 'old secret temporary chat',
  });
  //    (b) Historical deleted persistent session ID recorded in deleted-sessions.json (like the 5/16 leaked files)
  const histDeletedSid = 'hist-deleted-perm-5';
  const histDeletedProj = writeProjcacheDoc(dshHome, histDeletedSid, {
    cwd: join(root, 'my-workspace'),
    prompt: 'already deleted persistent chat',
  });
  mkdirSync(join(dshHome, '.grassbag-ephemeral'), { recursive: true });
  writeFileSync(
    join(dshHome, '.grassbag-ephemeral', 'deleted-sessions.json'),
    JSON.stringify({ v: 1, deletedIds: [histDeletedSid], deferredUnarchiveIds: [] }),
  );
  //    (c) Historical orphan projcache whose transcript no longer exists
  const histOrphanProj = writeProjcacheDoc(dshHome, 'hist-orphan-no-transcript', {
    cwd: join(root, 'gone-workspace'),
    prompt: 'orphaned projcache',
  });

  // 3. Historical orphaned request-images (like the 54 leaked files on device!):
  const histUnmappedVar = sha256('hist-ephem-unmapped-image-54');
  const histUnmappedReq = writeRequestImage(dshHome, histUnmappedVar);
  const histMappedOrphanAtt = sha256('deleted-att-no-longer-referenced');
  const histMappedOrphanVar = sha256('hist-ephem-mapped-orphan-variant');
  const histMappedOrphanReq = writeRequestImage(dshHome, histMappedOrphanVar);

  const scopeHex = sha256('scope-boot');
  writeFilesV3Index(dshHome, [
    {
      scope: scopeHex,
      attachmentId: `sha256:${permAtt.hex}`,
      variantId: `sha256:${permVarHex}`,
      fileId: 'file-keep',
      bytes: 100,
      createdAt: Date.now() - 600_000,
      expiresAt: Date.now() + 3600_000,
    },
    {
      scope: scopeHex,
      attachmentId: `sha256:${histMappedOrphanAtt}`,
      variantId: `sha256:${histMappedOrphanVar}`,
      fileId: 'file-orphan',
      bytes: 200,
      createdAt: Date.now() - 600_000,
      expiresAt: Date.now() + 3600_000,
    },
  ]);

  // Run cold-boot sweep (no active sessions)
  const mgr = new EphemeralSessionManager({ dshHome, ephemeralRootDir: scratch, orphanTtlMs: 0 });
  t.after(() => mgr.dispose());

  const sweptMarkers = mgr.sweepOrphanedOnBoot();
  assert.equal(sweptMarkers, 0, 'swept marker count remains strictly registry-marker count');
  assert.ok(mgr.lastCacheSweepStats.deletedProjcacheFiles >= 3);
  assert.ok(mgr.lastCacheSweepStats.deletedRequestImages >= 2);
  assert.equal(mgr.lastCacheSweepStats.scrubbedUploadIndexRecords, 1);

  // All 3 historical leaked projcache files MUST be gone
  assert.equal(existsSync(histEphemProj), false, 'historical ephemeral projcache must be swept');
  assert.equal(existsSync(histDeletedProj), false, 'historical deleted persistent projcache must be swept');
  assert.equal(existsSync(histOrphanProj), false, 'historical orphan projcache must be swept');
  // Surviving persistent session projcache MUST remain
  assert.equal(existsSync(permProj), true, 'surviving persistent session projcache must be preserved');

  // Both historical orphaned request-images + empty buckets MUST be gone
  assert.equal(existsSync(histUnmappedReq.file), false, 'historical unmapped request-image must be swept');
  assert.equal(existsSync(histUnmappedReq.bucket), false, 'empty bucket for unmapped request-image must be removed');
  assert.equal(existsSync(histMappedOrphanReq.file), false, 'historical mapped orphan request-image must be swept');
  assert.equal(existsSync(histMappedOrphanReq.bucket), false, 'empty bucket for mapped orphan request-image must be removed');

  // Surviving persistent session request-images & files-v3 record MUST remain
  assert.equal(existsSync(permReq.file), true, 'surviving persistent mapped request-image must be preserved');
  assert.equal(existsSync(directPermReq.file), true, 'surviving persistent direct-hash request-image must be preserved');
  assert.equal(existsSync(permAtt.file), true, 'surviving persistent attachment object must be preserved');
  const v3After = JSON.parse(readFileSync(join(dshHome, 'llm-deepseek', 'files-v3.json'), 'utf8')).records;
  assert.equal(v3After.length, 1);
  assert.equal(v3After[0].fileId, 'file-keep');

  // 4. Active-session grace window test: when a live session is running, freshly created unmapped
  //    request-images are protected while old ones (>5min) are still swept!
  const freshVar = sha256('in-flight-normal-turn-image');
  const freshReq = writeRequestImage(dshHome, freshVar);
  const oldVar = sha256('stale-old-orphan-image');
  const oldReq = writeRequestImage(dshHome, oldVar);
  const tenMinAgo = new Date(Date.now() - 10 * 60 * 1000);
  utimesSync(oldReq.file, tenMinAgo, tenMinAgo);

  const liveSessionsCtx = {
    get: (name) =>
      name === 'sessions'
        ? { list: () => [{ id: 'active-normal-1', header: { id: 'active-normal-1', cwd: join(root, 'my-workspace') } }] }
        : null,
  };
  mgr.attachRuntimeDeps({ ctx: liveSessionsCtx });
  mgr.sweepOrphanedOnBoot();

  assert.equal(existsSync(freshReq.file), true, 'fresh request-image during active session must be protected by grace window');
  assert.equal(existsSync(oldReq.file), false, 'old unmapped request-image outside grace window must be swept');
  assert.equal(existsSync(oldReq.bucket), false, 'empty bucket for old request-image must be removed');
});

test('symlink escape defense: never follows symlinks inside session_projcache, request-images, or llm-deepseek', async (t) => {
  const root = mkdtempSync(join(tmpdir(), 'gb-cache-symlink-defense-'));
  const dshHome = join(root, 'dsh-home');
  const scratch = join(root, 'scratch');
  const outside = join(root, 'outside-secrets');
  mkdirSync(dshHome, { recursive: true });
  mkdirSync(outside, { recursive: true });
  t.after(() => rmSync(root, { recursive: true, force: true }));

  const victimProjTarget = join(outside, 'victim-proj.json');
  const victimImgTarget = join(outside, 'victim-img.jpg');
  const victimBucketDir = join(outside, 'victim-bucket');
  const victimBucketFile = join(victimBucketDir, sha256('victim-bucket-entry'));
  const victimV3Target = join(outside, 'victim-v3.json');
  mkdirSync(victimBucketDir, { recursive: true });
  writeFileSync(victimProjTarget, JSON.stringify({ workingDirectory: '/tmp/grassbag-ephemeral/ephem-aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee' }));
  writeFileSync(victimImgTarget, 'DO-NOT-DELETE-IMAGE');
  writeFileSync(victimBucketFile, 'DO-NOT-DELETE-BUCKET-FILE');
  writeFileSync(victimV3Target, JSON.stringify({ formatVersion: 3, records: [] }));

  // Plant symlinked file inside session_projcache/sessions/
  const projDir = join(dshHome, 'storages', 'session_projcache', 'sessions');
  mkdirSync(projDir, { recursive: true });
  symlinkSync(victimProjTarget, join(projDir, 'symlinked-ephem.json'));

  // Plant symlinked file AND symlinked 2-hex bucket dir inside cache/attachments/request-images/
  const reqRoot = join(dshHome, 'cache', 'attachments', 'request-images');
  const linkedFileHash = sha256('symlinked-req-image');
  const linkedFileBucket = join(reqRoot, linkedFileHash.slice(0, 2));
  mkdirSync(linkedFileBucket, { recursive: true });
  symlinkSync(victimImgTarget, join(linkedFileBucket, linkedFileHash));

  const symlinkBucketHex = linkedFileHash.slice(0, 2) === 'ff' ? 'fe' : 'ff';
  symlinkSync(victimBucketDir, join(reqRoot, symlinkBucketHex), 'dir');

  // Plant symlinked llm-deepseek/files-v3.json
  mkdirSync(join(dshHome, 'llm-deepseek'), { recursive: true });
  symlinkSync(victimV3Target, join(dshHome, 'llm-deepseek', 'files-v3.json'));

  const mgr = new EphemeralSessionManager({ dshHome, ephemeralRootDir: scratch, orphanTtlMs: 0 });
  t.after(() => mgr.dispose());

  // Trigger boot sweep
  mgr.sweepOrphanedOnBoot();

  // Trigger direct ephemeral purge too
  const alloc = mgr.allocateScratchDir();
  mgr.registerSession('symlinked-ephem', alloc);
  await mgr.purgeSession('symlinked-ephem', {});

  // External targets MUST be 100% untouched!
  assert.equal(existsSync(victimProjTarget), true, 'symlinked projcache external target must never be deleted');
  assert.equal(readFileSync(victimImgTarget, 'utf8'), 'DO-NOT-DELETE-IMAGE', 'symlinked request-image external target must never be deleted');
  assert.equal(readFileSync(victimBucketFile, 'utf8'), 'DO-NOT-DELETE-BUCKET-FILE', 'symlinked bucket dir external contents must never be deleted');
  assert.equal(existsSync(victimV3Target), true, 'symlinked files-v3.json external target must never be deleted or overwritten');
});

test('boot sweep protects SQLite-persisted sessions projcache and mapped request-images, and fallback workDir purge clears unlisted child projcache', async (t) => {
  const req = createRequire(import.meta.url);
  let DatabaseSync = null;
  try {
    DatabaseSync = req('node:sqlite')?.DatabaseSync ?? null;
  } catch {
    DatabaseSync = null;
  }
  if (!DatabaseSync) {
    t.skip('node:sqlite unavailable');
    return;
  }

  const root = mkdtempSync(join(tmpdir(), 'gb-cache-sqlite-protect-'));
  const dshHome = join(root, 'dsh-home');
  const scratch = join(root, 'scratch');
  const segmentsDir = join(dshHome, 'sessions', '.segments');
  mkdirSync(segmentsDir, { recursive: true });
  t.after(() => rmSync(root, { recursive: true, force: true }));

  const sqliteSid = 'sqlite-perm-session-1';
  const sqliteAtt = writeAttachmentObject(dshHome, Buffer.from('sqlite-persisted-image'));
  const sqliteVarHex = sha256('sqlite-persisted-variant');
  const sqliteReq = writeRequestImage(dshHome, sqliteVarHex);
  const sqliteProj = writeProjcacheDoc(dshHome, sqliteSid, { cwd: join(root, 'sqlite-proj'), prompt: 'sqlite chat' });
  const orphanProj = writeProjcacheDoc(dshHome, 'sqlite-orphan-session', { cwd: join(root, 'gone'), prompt: 'gone' });
  const orphanVarHex = sha256('sqlite-orphan-variant');
  const orphanReq = writeRequestImage(dshHome, orphanVarHex);

  const sqlitePath = join(segmentsDir, 'sessions.sqlite');
  const db = new DatabaseSync(sqlitePath);
  db.exec('PRAGMA application_id = 1146310723');
  db.exec('PRAGMA user_version = 2');
  db.exec(`
    CREATE TABLE sessions (session_id TEXT PRIMARY KEY, head_segment_id INTEGER NOT NULL, parent_session TEXT, cwd TEXT);
    CREATE TABLE segments (segment_id INTEGER PRIMARY KEY, parent_id INTEGER);
    CREATE TABLE segment_paths (segment_id INTEGER NOT NULL, member_id INTEGER NOT NULL, end_seq INTEGER NOT NULL);
    CREATE TABLE events (segment_id INTEGER NOT NULL, seq INTEGER NOT NULL, codec INTEGER NOT NULL, data TEXT NOT NULL);
  `);
  db.prepare('INSERT INTO segments (segment_id, parent_id) VALUES (1, NULL)').run();
  db.prepare('INSERT INTO sessions (session_id, head_segment_id, parent_session, cwd) VALUES (?, 1, NULL, ?)').run(
    sqliteSid,
    join(root, 'sqlite-proj'),
  );
  db.prepare('INSERT INTO segment_paths (segment_id, member_id, end_seq) VALUES (1, 1, 1)').run();
  db.prepare('INSERT INTO events (segment_id, seq, codec, data) VALUES (1, 0, 0, ?)').run(
    JSON.stringify({ type: 'message', attachmentId: `sha256:${sqliteAtt.hex}` }),
  );
  db.close();

  const scopeHex = sha256('sqlite-scope');
  writeFilesV3Index(dshHome, [
    {
      scope: scopeHex,
      attachmentId: `sha256:${sqliteAtt.hex}`,
      variantId: `sha256:${sqliteVarHex}`,
      fileId: 'file-sqlite-keep',
      bytes: 99,
      createdAt: Date.now() - 10_000,
      expiresAt: Date.now() + 3600_000,
    },
  ]);

  const mgr = new EphemeralSessionManager({ dshHome, ephemeralRootDir: scratch, orphanTtlMs: 0 });
  t.after(() => mgr.dispose());

  // Periodic sweep should NOT run full historical scan
  mgr.sweepOrphanedOnBoot({ periodic: true });
  assert.equal(existsSync(orphanProj), true, 'periodic sweep must skip full historical projcache scan');
  assert.equal(existsSync(orphanReq.file), true, 'periodic sweep must skip full historical request-images scan');

  // Full boot sweep MUST sweep orphans while 100% preserving SQLite-backed session!
  mgr.sweepOrphanedOnBoot();
  assert.equal(existsSync(sqliteProj), true, 'SQLite-persisted session projcache must be 100% preserved');
  assert.equal(existsSync(sqliteReq.file), true, 'SQLite-persisted session mapped request-image must be 100% preserved');
  assert.equal(existsSync(orphanProj), false, 'orphan projcache missing from SQLite & JSONL must be swept');
  assert.equal(existsSync(orphanReq.file), false, 'orphan unmapped request-image must be swept');

  // Fallback workDir-based projcache cleanup on ephemeral exit: unlisted child projcache pointing into workDir
  const alloc = mgr.allocateScratchDir();
  mgr.registerSession('ephem-parent-wd', alloc);
  const unlistedChildProj = writeProjcacheDoc(dshHome, 'unlisted-child-proj', {
    cwd: alloc.workDir,
    prompt: 'child subagent prompt',
  });
  await mgr.purgeSession('ephem-parent-wd', {});
  assert.equal(existsSync(unlistedChildProj), false, 'unlisted projcache pointing to ephemeral workDir must be purged on exit');
  assert.equal(existsSync(sqliteProj), true, 'unrelated SQLite persistent projcache remains untouched');
});
