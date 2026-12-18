import assert from 'node:assert/strict';
import { test } from 'node:test';
import { execFile } from 'node:child_process';
import { promisify } from 'node:util';
import { fileURLToPath } from 'node:url';
import { dirname, join } from 'node:path';

const execFileAsync = promisify(execFile);
const SHIM_PATH = join(dirname(fileURLToPath(import.meta.url)), 'android-shim.mjs');

async function runWithMockFetch(scriptBody) {
  const runner = `
    const calls = [];
    let handler = null;
    globalThis.fetch = async (input, init) => {
      const url = typeof input === 'string' ? input : (input?.url ?? String(input));
      const method = (init?.method ?? input?.method ?? 'GET').toUpperCase();
      const hdrs = new Headers(init?.headers !== undefined ? init.headers : (input?.headers ?? undefined));
      calls.push({ url, method, headers: Object.fromEntries(hdrs.entries()) });
      return handler(input, init, calls.length);
    };
    await import(${JSON.stringify(SHIM_PATH)});
    ${scriptBody}
  `;
  const { stdout } = await execFileAsync(process.execPath, ['--input-type=module', '-e', runner], {
    timeout: 15000,
    env: { ...process.env, GBRIDGE_LOCAL_ANDROID: '1' },
  });
  return JSON.parse(stdout.trim());
}

test('android-shim never retries non-idempotent POST requests on transport failure', async () => {
  const res = await runWithMockFetch(`
    handler = async () => {
      const err = new TypeError('fetch failed');
      err.cause = Object.assign(new Error('socket hang up'), { code: 'ECONNRESET' });
      throw err;
    };
    let threw = false;
    try {
      await globalThis.fetch('https://api.deepseek.com/v1/messages', {
        method: 'POST',
        headers: { authorization: 'Bearer sk-test', 'content-type': 'application/json' },
        body: JSON.stringify({ model: 'deepseek-chat' }),
      });
    } catch {
      threw = true;
    }
    console.log(JSON.stringify({ threw, calls }));
  `);
  assert.equal(res.threw, true);
  assert.equal(res.calls.length, 1);
  assert.equal(res.calls[0].method, 'POST');
});

test('android-shim retries safe GET Request and preserves all original Request headers', async () => {
  const res = await runWithMockFetch(`
    handler = async (_input, _init, attempt) => {
      if (attempt === 1) {
        const err = new TypeError('fetch failed');
        err.cause = Object.assign(new Error('ECONNRESET'), { code: 'ECONNRESET' });
        throw err;
      }
      return new Response('ok', { status: 200 });
    };
    const req = new Request('https://api.deepseek.com/v1/models', {
      method: 'GET',
      headers: {
        authorization: 'Bearer sk-keep-header',
        'x-custom-trace': 'trace-99',
      },
    });
    const resp = await globalThis.fetch(req);
    console.log(JSON.stringify({ status: resp.status, calls }));
  `);
  assert.equal(res.status, 200);
  assert.equal(res.calls.length, 2);
  assert.equal(res.calls[1].method, 'GET');
  assert.equal(res.calls[1].headers.authorization, 'Bearer sk-keep-header');
  assert.equal(res.calls[1].headers['x-custom-trace'], 'trace-99');
  assert.equal(res.calls[1].headers.connection, 'close');
});

test('android-shim never retries fetch(Request) when Request method is POST', async () => {
  const res = await runWithMockFetch(`
    handler = async () => {
      const err = new TypeError('fetch failed');
      err.cause = Object.assign(new Error('other side closed'), { code: 'UND_ERR_SOCKET' });
      throw err;
    };
    const req = new Request('https://api.deepseek.com/v1/chat/completions', {
      method: 'POST',
      headers: { authorization: 'Bearer sk-post' },
    });
    let threw = false;
    try {
      await globalThis.fetch(req);
    } catch {
      threw = true;
    }
    console.log(JSON.stringify({ threw, calls }));
  `);
  assert.equal(res.threw, true);
  assert.equal(res.calls.length, 1);
  assert.equal(res.calls[0].method, 'POST');
});

test('android-shim boot cache uninstalls cleanly on stderr dsh web ready line', async () => {
  const runner = `
    import fs from 'node:fs';
    const origReaddir = fs.readdirSync;
    await import(${JSON.stringify(SHIM_PATH)});
    const wrappedDuringBoot = fs.readdirSync !== origReaddir;
    process.stderr.write('dsh web: http://127.0.0.1:13080/?token=test\\n');
    const restoredAfterBoot = fs.readdirSync === origReaddir;
    console.log(JSON.stringify({ wrappedDuringBoot, restoredAfterBoot }));
  `;
  const { stdout } = await execFileAsync(process.execPath, ['--input-type=module', '-e', runner], {
    timeout: 15000,
    env: { ...process.env, GBRIDGE_LOCAL_ANDROID: '1', GBRIDGE_DSH_BOOT: '1' },
  });
  const res = JSON.parse(stdout.trim());
  assert.equal(res.wrappedDuringBoot, true);
  assert.equal(res.restoredAfterBoot, true);
});

test('android-shim deduplicates nested zod imports to single root zod instance via registerHooks', async () => {
  const { mkdtempSync, mkdirSync, writeFileSync, rmSync } = await import('node:fs');
  const { tmpdir } = await import('node:os');
  const root = mkdtempSync(join(tmpdir(), 'gb-zod-dedupe-'));
  try {
    mkdirSync(join(root, 'node_modules/zod'), { recursive: true });
    writeFileSync(
      join(root, 'package.json'),
      JSON.stringify({ name: 'slot-root', type: 'module' }),
    );
    writeFileSync(
      join(root, 'node_modules/zod/package.json'),
      JSON.stringify({ name: 'zod', version: '4.6.7', type: 'module', exports: { '.': './index.js', './v4': './v4.js' } }),
    );
    writeFileSync(join(root, 'node_modules/zod/index.js'), 'export const tag = "ROOT_ZOD"; export const token = {};\n');
    writeFileSync(join(root, 'node_modules/zod/v4.js'), 'export const v4Tag = "ROOT_ZOD_V4";\n');

    // Two separate nested @deepseek-ai plugins each carrying their own private nested zod copy
    for (const pkg of ['pkg-a', 'pkg-b']) {
      mkdirSync(join(root, `node_modules/@deepseek-ai/${pkg}/node_modules/zod`), { recursive: true });
      writeFileSync(
        join(root, `node_modules/@deepseek-ai/${pkg}/package.json`),
        JSON.stringify({ name: `@deepseek-ai/${pkg}`, type: 'module' }),
      );
      writeFileSync(
        join(root, `node_modules/@deepseek-ai/${pkg}/node_modules/zod/package.json`),
        JSON.stringify({ name: 'zod', version: '4.6.6', type: 'module', exports: { '.': './index.js', './v4': './v4.js' } }),
      );
      writeFileSync(
        join(root, `node_modules/@deepseek-ai/${pkg}/node_modules/zod/index.js`),
        `export const tag = "NESTED_${pkg}"; export const token = {};\n`,
      );
      writeFileSync(
        join(root, `node_modules/@deepseek-ai/${pkg}/node_modules/zod/v4.js`),
        `export const v4Tag = "NESTED_${pkg}_V4";\n`,
      );
      writeFileSync(
        join(root, `node_modules/@deepseek-ai/${pkg}/index.js`),
        'import { tag, token } from "zod"; import { v4Tag } from "zod/v4"; export { tag, token, v4Tag };\n',
      );
    }

    const runner = `
      await import(${JSON.stringify(SHIM_PATH)});
      const a = await import(${JSON.stringify(join(root, 'node_modules/@deepseek-ai/pkg-a/index.js'))});
      const b = await import(${JSON.stringify(join(root, 'node_modules/@deepseek-ai/pkg-b/index.js'))});
      console.log(JSON.stringify({
        tagA: a.tag,
        tagB: b.tag,
        v4A: a.v4Tag,
        v4B: b.v4Tag,
        sameInstance: a.token === b.token,
      }));
    `;
    const { stdout } = await execFileAsync(process.execPath, ['--input-type=module', '-e', runner], {
      timeout: 15000,
      env: { ...process.env, GBRIDGE_LOCAL_ANDROID: '1', GBRIDGE_ZOD_DEDUPE_ROOT: root },
    });
    const res = JSON.parse(stdout.trim());
    assert.equal(res.tagA, 'ROOT_ZOD');
    assert.equal(res.tagB, 'ROOT_ZOD');
    assert.equal(res.v4A, 'ROOT_ZOD_V4');
    assert.equal(res.v4B, 'ROOT_ZOD_V4');
    assert.equal(res.sameInstance, true);
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

test('android-shim Unified Binary Boot Snapshot (GBSNAP01) records, replays modules/manifests, invalidates on mtime, and recovers from corruption', async () => {
  const { mkdtempSync, mkdirSync, writeFileSync, readFileSync, existsSync, rmSync, utimesSync } = await import('node:fs');
  const { tmpdir } = await import('node:os');
  const root = mkdtempSync(join(tmpdir(), 'gb-snap-test-'));
  const snapFile = join(root, 'boot-snapshot.bin');
  try {
    mkdirSync(join(root, 'node_modules/demo-pkg'), { recursive: true });
    writeFileSync(join(root, 'package.json'), JSON.stringify({ name: 'slot-root', type: 'module' }));
    writeFileSync(
      join(root, 'node_modules/demo-pkg/package.json'),
      JSON.stringify({ name: 'demo-pkg', version: '1.0.0', type: 'module', exports: { '.': './index.js' } }),
    );
    writeFileSync(join(root, 'node_modules/demo-pkg/index.js'), 'export const val = "SNAP_V1";\n');
    writeFileSync(join(root, 'entry.mjs'), 'import { val } from "demo-pkg"; export { val };\n');

    const runBoot = async (extraEnv = {}) => {
      const runner = `
        import fs from 'node:fs';
        await import(${JSON.stringify(SHIM_PATH)});
        const mod = await import(${JSON.stringify(join(root, 'entry.mjs'))});
        const pkgTxt = fs.readFileSync(${JSON.stringify(join(root, 'node_modules/demo-pkg/package.json'))}, 'utf8');
        process.stderr.write('dsh web: http://127.0.0.1:13080/?token=snap\\n');
        console.log(JSON.stringify({ val: mod.val, pkgName: JSON.parse(pkgTxt).name }));
      `;
      const { stdout } = await execFileAsync(process.execPath, ['--input-type=module', '-e', runner], {
        timeout: 15000,
        env: {
          ...process.env,
          GBRIDGE_LOCAL_ANDROID: '1',
          GBRIDGE_DSH_BOOT: '1',
          GBRIDGE_ZOD_DEDUPE_ROOT: root,
          GBRIDGE_BOOT_SNAPSHOT_FILE: snapFile,
          GBRIDGE_BOOT_SNAPSHOT_SYNC_FLUSH: '1',
          ...extraEnv,
        },
      });
      return JSON.parse(stdout.trim());
    };

    // Pass 1: records binary snapshot (`GBSNAP01`)
    const r1 = await runBoot();
    assert.equal(r1.val, 'SNAP_V1');
    assert.equal(r1.pkgName, 'demo-pkg');
    assert.equal(existsSync(snapFile), true);
    const snapBytes = readFileSync(snapFile);
    assert.equal(snapBytes.subarray(0, 8).toString('ascii'), 'GBSNAP01');

    // Pass 2: replay directly from snapshot (verify zero-disk replay by mutating file WITHOUT changing root package.json mtime)
    writeFileSync(join(root, 'node_modules/demo-pkg/index.js'), 'export const val = "DISK_SHOULD_BE_BYPASSED";\n');
    const r2 = await runBoot();
    assert.equal(r2.val, 'SNAP_V1', 'expected Boot #2 to serve module directly from GBSNAP01 snapshot');

    // Pass 3: bump root package.json mtime -> snapshot MUST auto-invalidate and read live disk!
    const future = new Date(Date.now() + 10_000);
    utimesSync(join(root, 'package.json'), future, future);
    const r3 = await runBoot();
    assert.equal(r3.val, 'DISK_SHOULD_BE_BYPASSED', 'expected snapshot to invalidate cleanly on mtime change');

    // Pass 4: corrupt snapshot file -> must recover silently without crashing!
    writeFileSync(snapFile, Buffer.from('CORRUPT_GARBAGE'));
    const r4 = await runBoot();
    assert.equal(r4.val, 'DISK_SHOULD_BE_BYPASSED');
    assert.equal(readFileSync(snapFile).subarray(0, 8).toString('ascii'), 'GBSNAP01');
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

test('android-shim recycles Undici global dispatcher and updates live proxy env when GBRIDGE_NET_GEN_FILE changes', async () => {
  const { mkdtempSync, writeFileSync, rmSync } = await import('node:fs');
  const { tmpdir } = await import('node:os');
  const root = mkdtempSync(join(tmpdir(), 'gb-netgen-test-'));
  const netGenFile = join(root, 'net-gen');
  try {
    writeFileSync(netGenFile, JSON.stringify({ gen: '1', proxyUrl: '' }));
    const runner = `
      import fs from 'node:fs';
      const sym = Symbol.for('undici.globalDispatcher.2');
      let closedCount = 0;
      class FakeDispatcher {
        constructor(opts = {}) {
          this.opts = opts;
          this.id = ++FakeDispatcher.seq;
        }
        close() {
          closedCount++;
          return Promise.resolve();
        }
      }
      FakeDispatcher.seq = 0;
      const initial = new FakeDispatcher();
      globalThis[sym] = initial;
      const calls = [];
      globalThis.fetch = async () => {
        calls.push(globalThis[sym].id);
        return { ok: true, status: 200 };
      };
      await import(${JSON.stringify(SHIM_PATH)});
      const idBeforeChange = globalThis[sym].id;
      // Simulate Android Wi-Fi/proxy transition by bumping net-gen with a proxyUrl
      fs.writeFileSync(${JSON.stringify(netGenFile)}, JSON.stringify({
        gen: '2',
        proxyUrl: 'http://127.0.0.1:7890',
        noProxy: '127.0.0.1,localhost',
      }));
      // Next fetch() syncs net-gen synchronously BEFORE dispatching!
      await globalThis.fetch('https://api.deepseek.com/v1/models');
      const after = globalThis[sym];
      console.log(JSON.stringify({
        idBeforeChange,
        idAfterChange: after.id,
        keepAliveTimeout: after.opts?.keepAliveTimeout ?? null,
        closedCount,
        httpProxy: process.env.HTTP_PROXY ?? null,
        nodeUseEnvProxy: process.env.NODE_USE_ENV_PROXY ?? null,
        fetchSeenDispatcherId: calls[0] ?? null,
      }));
    `;
    const { stdout } = await execFileAsync(process.execPath, ['--input-type=module', '-e', runner], {
      timeout: 15000,
      env: {
        ...process.env,
        GBRIDGE_LOCAL_ANDROID: '1',
        GBRIDGE_NET_GEN_FILE: netGenFile,
      },
    });
    const res = JSON.parse(stdout.trim());
    assert.ok(
      res.idAfterChange > res.idBeforeChange,
      `expected dispatcher to be recycled (${res.idBeforeChange} -> ${res.idAfterChange})`,
    );
    assert.equal(res.fetchSeenDispatcherId, res.idAfterChange);
    assert.equal(res.keepAliveTimeout, 15_000);
    assert.ok(res.closedCount >= 1);
    assert.equal(res.httpProxy, 'http://127.0.0.1:7890');
    assert.equal(res.nodeUseEnvProxy, '1');
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

test('android-shim never retries permanent TLS certificate errors on GET', async () => {
  const res = await runWithMockFetch(`
    handler = async () => {
      const err = new TypeError('fetch failed');
      err.cause = Object.assign(new Error('certificate has expired'), { code: 'CERT_HAS_EXPIRED' });
      throw err;
    };
    let threw = false;
    try {
      await globalThis.fetch('https://expired.example.com/v1/models', { method: 'GET' });
    } catch {
      threw = true;
    }
    console.log(JSON.stringify({ threw, calls }));
  `);
  assert.equal(res.threw, true);
  assert.equal(res.calls.length, 1, 'permanent TLS cert errors must fail fast without retrying');
});

test('android-shim recycles real Node Undici Agent + Dispatcher1Wrapper without marking previous Agent UND_ERR_DESTROYED and self-heals closed dispatchers', async () => {
  const { mkdtempSync, writeFileSync, rmSync } = await import('node:fs');
  const { tmpdir } = await import('node:os');
  const root = mkdtempSync(join(tmpdir(), 'gb-real-undici-test-'));
  const netGenFile = join(root, 'net-gen');
  try {
    writeFileSync(netGenFile, JSON.stringify({ gen: '1', proxyUrl: '' }));
    const runner = `
      import fs from 'node:fs';
      await import(${JSON.stringify(SHIM_PATH)});

      // Trigger built-in Undici initialization
      await fetch('data:text/plain,boot');
      const sym2 = Symbol.for('undici.globalDispatcher.2');
      const sym1 = Symbol.for('undici.globalDispatcher.1');
      const cachedOldAgent = globalThis[sym2];
      const oldWrapper = globalThis[sym1];

      // Seed a simulated per-origin pool inside Symbol(clients) to verify pool draining without Agent destruction
      const clientsSym = Reflect.ownKeys(cachedOldAgent).find((k) => String(k) === 'Symbol(clients)');
      let innerPoolClosed = 0;
      if (clientsSym && cachedOldAgent[clientsSym] instanceof Map) {
        cachedOldAgent[clientsSym].set('https://stale.example.com', {
          close() {
            innerPoolClosed++;
            return Promise.resolve();
          },
        });
      }

      // Bump net-gen and trigger non-loopback sync via mocked origin fetch failure or data URL check:
      fs.writeFileSync(${JSON.stringify(netGenFile)}, JSON.stringify({ gen: '2', proxyUrl: '' }));
      // Trigger non-loopback URL (intercepted via invalid port on 192.0.2.1? No, use localhost vs 127.0.0.1? Wait: use custom hosts/abort immediately after syncNetGenSync runs!)
      const ac = new AbortController();
      ac.abort();
      try {
        await fetch('https://example.invalid/ping', { signal: ac.signal });
      } catch {}

      const recycledAgent = globalThis[sym2];
      const recycledWrapper = globalThis[sym1];
      const oldDestroyedAfterRecycle = Boolean(cachedOldAgent.destroyed || cachedOldAgent.closed);

      // Now simulate an external library erroneously closing globalDispatcher.2 -> shim must self-heal before fetch!
      await recycledAgent.close();
      const wasClosedExternally = Boolean(recycledAgent.closed || recycledAgent.destroyed);
      const ac2 = new AbortController();
      ac2.abort();
      try {
        await fetch('https://example.invalid/heal', { signal: ac2.signal });
      } catch {}
      const healedAgent = globalThis[sym2];

      console.log(JSON.stringify({
        agentReplaced: recycledAgent !== cachedOldAgent,
        wrapperReplaced: oldWrapper ? recycledWrapper !== oldWrapper : true,
        innerPoolClosed,
        oldDestroyedAfterRecycle,
        wasClosedExternally,
        healedReplaced: healedAgent !== recycledAgent,
        healedAlive: !healedAgent.destroyed && !healedAgent.closed,
      }));
    `;
    const { stdout } = await execFileAsync(process.execPath, ['--input-type=module', '-e', runner], {
      timeout: 15000,
      env: {
        ...process.env,
        GBRIDGE_LOCAL_ANDROID: '1',
        GBRIDGE_NET_GEN_FILE: netGenFile,
      },
    });
    const res = JSON.parse(stdout.trim());
    assert.equal(res.agentReplaced, true, 'globalDispatcher.2 should be replaced with a fresh Agent');
    assert.equal(res.wrapperReplaced, true, 'Dispatcher1Wrapper on globalDispatcher.1 should re-wrap the new Agent');
    assert.equal(res.innerPoolClosed, 1, 'stale per-origin pool inside previous Agent should be drained');
    assert.equal(res.oldDestroyedAfterRecycle, false, 'previous real Undici Agent must stay alive (never UND_ERR_DESTROYED)');
    assert.equal(res.wasClosedExternally, true);
    assert.equal(res.healedReplaced, true, 'externally closed globalDispatcher.2 should self-heal before fetch');
    assert.equal(res.healedAlive, true);
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

test('android-shim writeAllBuffersSync and writeAllBuffersAsync batch <=256 buffers across >1024 entries and handle short writes', async () => {
  const { mkdtempSync, readFileSync, rmSync } = await import('node:fs');
  const { tmpdir } = await import('node:os');
  const root = mkdtempSync(join(tmpdir(), 'gb-writev-test-'));
  const syncOutFile = join(root, 'sync-out.bin');
  const asyncOutFile = join(root, 'async-out.bin');
  try {
    const runner = `
      import fs from 'node:fs';
      const shim = await import(${JSON.stringify(SHIM_PATH)});

      // Construct 1,300 buffers (> Linux IOV_MAX=1024) including interspersed empty buffers.
      const buffers = [];
      for (let i = 0; i < 1300; i++) {
        if (i % 17 === 0) {
          buffers.push(Buffer.alloc(0));
        } else {
          buffers.push(Buffer.from(\`chunk-\${i}-\${'x'.repeat((i % 23) + 1)}|\`, 'utf8'));
        }
      }
      const expected = Buffer.concat(buffers);

      // 1. Test writeAllBuffersSync with strict IOV_MAX <= 256 guard and simulated short writes.
      const origWritevSync = fs.writevSync.bind(fs);
      const shortCaps = [1, 7, 19, 64, 13, 257, 3, 41];
      let syncCalls = 0;
      let syncMaxBatch = 0;
      fs.writevSync = (fd, batch) => {
        if (batch.length > 256) {
          throw Object.assign(new Error('EINVAL: iovcnt > 256'), { code: 'EINVAL' });
        }
        syncMaxBatch = Math.max(syncMaxBatch, batch.length);
        const cap = shortCaps[syncCalls++ % shortCaps.length];
        const joined = Buffer.concat(batch);
        const slice = joined.subarray(0, Math.min(cap, joined.length));
        return origWritevSync(fd, [slice]);
      };
      const fd = fs.openSync(${JSON.stringify(syncOutFile)}, 'w');
      let syncTotal = 0;
      try {
        syncTotal = shim.writeAllBuffersSync(fd, buffers);
      } finally {
        fs.closeSync(fd);
        fs.writevSync = origWritevSync;
      }

      // 2. Test writeAllBuffersAsync with strict IOV_MAX <= 256 guard and simulated short writes.
      const asyncChunks = [];
      let asyncCalls = 0;
      let asyncMaxBatch = 0;
      const fakeFh = {
        async writev(batch) {
          if (batch.length > 256) {
            throw Object.assign(new Error('EINVAL: iovcnt > 256'), { code: 'EINVAL' });
          }
          asyncMaxBatch = Math.max(asyncMaxBatch, batch.length);
          const cap = shortCaps[(asyncCalls++ + 3) % shortCaps.length];
          const joined = Buffer.concat(batch);
          const slice = joined.subarray(0, Math.min(cap, joined.length));
          asyncChunks.push(slice);
          return { bytesWritten: slice.length, buffers: batch };
        },
      };
      const asyncTotal = await shim.writeAllBuffersAsync(fakeFh, buffers);
      fs.writeFileSync(${JSON.stringify(asyncOutFile)}, Buffer.concat(asyncChunks));

      // 3. Test zero-progress guard throws instead of infinite loop.
      let stallThrew = false;
      try {
        await shim.writeAllBuffersAsync({ async writev() { return { bytesWritten: 0 }; } }, [Buffer.from('abc')]);
      } catch {
        stallThrew = true;
      }

      console.log(JSON.stringify({
        expectedLen: expected.length,
        syncTotal,
        syncCalls,
        syncMaxBatch,
        syncMatches: fs.readFileSync(${JSON.stringify(syncOutFile)}).equals(expected),
        asyncTotal,
        asyncCalls,
        asyncMaxBatch,
        asyncMatches: fs.readFileSync(${JSON.stringify(asyncOutFile)}).equals(expected),
        stallThrew,
      }));
    `;
    const { stdout } = await execFileAsync(process.execPath, ['--input-type=module', '-e', runner], {
      timeout: 15000,
      env: { ...process.env, GBRIDGE_LOCAL_ANDROID: '1' },
    });
    const res = JSON.parse(stdout.trim());
    assert.equal(res.syncTotal, res.expectedLen);
    assert.equal(res.syncMatches, true, 'sync writev short-write output must match byte-for-byte');
    assert.ok(res.syncMaxBatch <= 256 && res.syncMaxBatch > 0, `expected sync batch <= 256, got ${res.syncMaxBatch}`);
    assert.ok(res.syncCalls > 10);
    assert.equal(res.asyncTotal, res.expectedLen);
    assert.equal(res.asyncMatches, true, 'async writev short-write output must match byte-for-byte');
    assert.ok(res.asyncMaxBatch <= 256 && res.asyncMaxBatch > 0, `expected async batch <= 256, got ${res.asyncMaxBatch}`);
    assert.ok(res.asyncCalls > 10);
    assert.equal(res.stallThrew, true, '0-byte writev stall must throw instead of looping forever');
    assert.equal(readFileSync(syncOutFile).equals(readFileSync(asyncOutFile)), true);
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

test('android-shim EXDEV rename fallback supports Buffer paths across renameSync, rename, and promises.rename', async () => {
  const { mkdtempSync, mkdirSync, writeFileSync, readFileSync, existsSync, readdirSync, rmSync } = await import('node:fs');
  const { tmpdir } = await import('node:os');
  const root = mkdtempSync(join(tmpdir(), 'gb-exdev-buf-'));
  const srcDir = join(root, 'src');
  const dstDir = join(root, 'dst');
  mkdirSync(srcDir, { recursive: true });
  mkdirSync(dstDir, { recursive: true });
  try {
    writeFileSync(join(srcDir, 'sync.txt'), 'sync-buffer-payload');
    writeFileSync(join(srcDir, 'cb.txt'), 'cb-buffer-payload');
    writeFileSync(join(srcDir, 'async.txt'), 'async-buffer-payload');

    const runner = `
      import fs from 'node:fs';
      import { join } from 'node:path';
      const srcDir = ${JSON.stringify(srcDir)};
      const dstDir = ${JSON.stringify(dstDir)};

      const toStr = (p) => (Buffer.isBuffer(p) ? p.toString('utf8') : String(p));
      const makeExdev = () => Object.assign(new Error('EXDEV: cross-device link not permitted'), { code: 'EXDEV' });

      // Wrap native rename primitives BEFORE importing android-shim so origRename* throws EXDEV for srcDir -> dstDir.
      const realRenameSync = fs.renameSync.bind(fs);
      fs.renameSync = (oldPath, newPath) => {
        if (toStr(oldPath).startsWith(srcDir)) throw makeExdev();
        return realRenameSync(oldPath, newPath);
      };
      const realRenameCb = fs.rename.bind(fs);
      fs.rename = (oldPath, newPath, cb) => {
        if (toStr(oldPath).startsWith(srcDir)) {
          queueMicrotask(() => cb(makeExdev()));
          return;
        }
        return realRenameCb(oldPath, newPath, cb);
      };
      const realRenameAsync = fs.promises.rename.bind(fs.promises);
      fs.promises.rename = async (oldPath, newPath) => {
        if (toStr(oldPath).startsWith(srcDir)) throw makeExdev();
        return realRenameAsync(oldPath, newPath);
      };

      const shim = await import(${JSON.stringify(SHIM_PATH)});
      const sibling = shim.makeExdevTempSibling(Buffer.from(join(dstDir, 'probe.bin')));

      fs.renameSync(Buffer.from(join(srcDir, 'sync.txt')), Buffer.from(join(dstDir, 'sync.txt')));
      await new Promise((resolve, reject) => {
        fs.rename(Buffer.from(join(srcDir, 'cb.txt')), Buffer.from(join(dstDir, 'cb.txt')), (err) => {
          if (err) reject(err);
          else resolve();
        });
      });
      await fs.promises.rename(Buffer.from(join(srcDir, 'async.txt')), Buffer.from(join(dstDir, 'async.txt')));

      console.log(JSON.stringify({ sibling }));
    `;
    const { stdout } = await execFileAsync(process.execPath, ['--input-type=module', '-e', runner], {
      timeout: 15000,
      env: { ...process.env, GBRIDGE_LOCAL_ANDROID: '1' },
    });
    const res = JSON.parse(stdout.trim());
    assert.ok(res.sibling.startsWith(join(dstDir, '.probe.bin.gb-exdev-')));
    assert.equal(readFileSync(join(dstDir, 'sync.txt'), 'utf8'), 'sync-buffer-payload');
    assert.equal(readFileSync(join(dstDir, 'cb.txt'), 'utf8'), 'cb-buffer-payload');
    assert.equal(readFileSync(join(dstDir, 'async.txt'), 'utf8'), 'async-buffer-payload');
    assert.equal(existsSync(join(srcDir, 'sync.txt')), false);
    assert.equal(existsSync(join(srcDir, 'cb.txt')), false);
    assert.equal(existsSync(join(srcDir, 'async.txt')), false);
    assert.deepEqual(readdirSync(dstDir).sort(), ['async.txt', 'cb.txt', 'sync.txt']);
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});
