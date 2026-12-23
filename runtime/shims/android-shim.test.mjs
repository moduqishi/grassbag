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

test('android-shim EXDEV temp sibling includes cryptographic random entropy across string, Buffer, and URL paths', async () => {
  const { tmpdir } = await import('node:os');
  const { pathToFileURL } = await import('node:url');
  const dstDir = join(tmpdir(), 'gb-exdev-entropy-dir');
  const targetStr = join(dstDir, 'probe.bin');

  const runner = `
    import { pathToFileURL } from 'node:url';
    const shim = await import(${JSON.stringify(SHIM_PATH)});
    const targetStr = ${JSON.stringify(targetStr)};
    const fromStr = Array.from({ length: 12 }, () => shim.makeExdevTempSibling(targetStr));
    const fromBuf = shim.makeExdevTempSibling(Buffer.from(targetStr));
    const fromUrl = shim.makeExdevTempSibling(pathToFileURL(targetStr));
    console.log(JSON.stringify({ fromStr, fromBuf, fromUrl }));
  `;
  const { stdout } = await execFileAsync(process.execPath, ['--input-type=module', '-e', runner], {
    timeout: 15000,
    env: { ...process.env, GBRIDGE_LOCAL_ANDROID: '1' },
  });
  const res = JSON.parse(stdout.trim());
  const pattern = /^\.probe\.bin\.gb-exdev-\d+-\d+-[0-9a-f]{16}\.tmp$/;
  const all = [...res.fromStr, res.fromBuf, res.fromUrl];
  const randomSuffixes = new Set();
  for (const p of all) {
    assert.equal(dirname(p), dstDir);
    const base = p.slice(dstDir.length + 1);
    assert.match(base, pattern, `expected randomized EXDEV sibling name, got ${base}`);
    randomSuffixes.add(base.slice(-20, -4));
  }
  assert.equal(randomSuffixes.size, all.length, 'each EXDEV temp path must carry distinct 64-bit random hex entropy');
  assert.ok(pathToFileURL(targetStr).href.startsWith('file://'));
});

test('android-shim EXDEV rename fallback (sync & async) preserves regular files, symlinks, and directory trees safely', async () => {
  const {
    mkdtempSync,
    mkdirSync,
    writeFileSync,
    readFileSync,
    symlinkSync,
    lstatSync,
    readlinkSync,
    existsSync,
    readdirSync,
    chmodSync,
    rmSync,
  } = await import('node:fs');
  const { tmpdir } = await import('node:os');
  const root = mkdtempSync(join(tmpdir(), 'gb-exdev-types-'));
  const srcDir = join(root, 'src');
  const dstDir = join(root, 'dst');
  const canaryFile = join(root, 'canary.txt');
  mkdirSync(srcDir, { recursive: true });
  mkdirSync(dstDir, { recursive: true });
  try {
    writeFileSync(canaryFile, 'CANARY_UNTOUCHED');
    const bigPayload = Buffer.alloc(150 * 1024, 0x5a);
    bigPayload.write('EXDEV-MULTI-CHUNK-HEAD', 0, 'utf8');
    bigPayload.write('EXDEV-MULTI-CHUNK-TAIL', bigPayload.length - 22, 'utf8');

    for (const modeName of ['sync', 'async']) {
      const filePath = join(srcDir, `${modeName}-file.bin`);
      writeFileSync(filePath, bigPayload);
      chmodSync(filePath, 0o750);

      symlinkSync(canaryFile, join(srcDir, `${modeName}-link`));
      symlinkSync('./non-existent-dangling-target', join(srcDir, `${modeName}-dangling`));

      const treeSrc = join(srcDir, `${modeName}-tree`);
      mkdirSync(join(treeSrc, 'nested/deep'), { recursive: true });
      writeFileSync(join(treeSrc, 'root.txt'), `${modeName}-root`);
      writeFileSync(join(treeSrc, 'nested/deep/leaf.txt'), `${modeName}-leaf`);
      symlinkSync(canaryFile, join(treeSrc, 'nested/canary-link'));
      symlinkSync('../missing', join(treeSrc, 'nested/dangling-link'));
    }

    const runner = `
      import fs from 'node:fs';
      import { join } from 'node:path';
      const srcDir = ${JSON.stringify(srcDir)};
      const dstDir = ${JSON.stringify(dstDir)};
      const toStr = (p) => (Buffer.isBuffer(p) ? p.toString('utf8') : String(p));
      const makeExdev = () => Object.assign(new Error('EXDEV: cross-device link'), { code: 'EXDEV' });

      const realRenameSync = fs.renameSync.bind(fs);
      fs.renameSync = (oldPath, newPath) => {
        if (toStr(oldPath).startsWith(srcDir)) throw makeExdev();
        return realRenameSync(oldPath, newPath);
      };
      const realRenameAsync = fs.promises.rename.bind(fs.promises);
      fs.promises.rename = async (oldPath, newPath) => {
        if (toStr(oldPath).startsWith(srcDir)) throw makeExdev();
        return realRenameAsync(oldPath, newPath);
      };

      await import(${JSON.stringify(SHIM_PATH)});

      fs.renameSync(join(srcDir, 'sync-file.bin'), join(dstDir, 'sync-file.bin'));
      fs.renameSync(join(srcDir, 'sync-link'), join(dstDir, 'sync-link'));
      fs.renameSync(join(srcDir, 'sync-dangling'), join(dstDir, 'sync-dangling'));
      fs.renameSync(join(srcDir, 'sync-tree'), join(dstDir, 'sync-tree'));

      await fs.promises.rename(join(srcDir, 'async-file.bin'), join(dstDir, 'async-file.bin'));
      await fs.promises.rename(join(srcDir, 'async-link'), join(dstDir, 'async-link'));
      await fs.promises.rename(join(srcDir, 'async-dangling'), join(dstDir, 'async-dangling'));
      await fs.promises.rename(join(srcDir, 'async-tree'), join(dstDir, 'async-tree'));
      console.log(JSON.stringify({ ok: true }));
    `;
    const { stdout } = await execFileAsync(process.execPath, ['--input-type=module', '-e', runner], {
      timeout: 15000,
      env: { ...process.env, GBRIDGE_LOCAL_ANDROID: '1', GBRIDGE_DSH_BOOT: '1' },
    });
    assert.equal(JSON.parse(stdout.trim()).ok, true);

    for (const modeName of ['sync', 'async']) {
      const movedFile = join(dstDir, `${modeName}-file.bin`);
      assert.equal(readFileSync(movedFile).equals(bigPayload), true);
      assert.equal(lstatSync(movedFile).mode & 0o777, 0o750);
      assert.equal(existsSync(join(srcDir, `${modeName}-file.bin`)), false);

      const movedLink = join(dstDir, `${modeName}-link`);
      assert.equal(lstatSync(movedLink).isSymbolicLink(), true);
      assert.equal(readlinkSync(movedLink), canaryFile);

      const movedDangling = join(dstDir, `${modeName}-dangling`);
      assert.equal(lstatSync(movedDangling).isSymbolicLink(), true);
      assert.equal(readlinkSync(movedDangling), './non-existent-dangling-target');

      const movedTree = join(dstDir, `${modeName}-tree`);
      assert.equal(readFileSync(join(movedTree, 'root.txt'), 'utf8'), `${modeName}-root`);
      assert.equal(readFileSync(join(movedTree, 'nested/deep/leaf.txt'), 'utf8'), `${modeName}-leaf`);
      assert.equal(lstatSync(join(movedTree, 'nested/canary-link')).isSymbolicLink(), true);
      assert.equal(readlinkSync(join(movedTree, 'nested/canary-link')), canaryFile);
      assert.equal(lstatSync(join(movedTree, 'nested/dangling-link')).isSymbolicLink(), true);
      assert.equal(readlinkSync(join(movedTree, 'nested/dangling-link')), '../missing');
      assert.equal(existsSync(join(srcDir, `${modeName}-tree`)), false);
    }

    assert.equal(readFileSync(canaryFile, 'utf8'), 'CANARY_UNTOUCHED');
    assert.equal(
      readdirSync(dstDir).filter((name) => name.includes('.gb-exdev-')).length,
      0,
      'no temporary EXDEV sibling files should remain in destination directory',
    );
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

test('android-shim EXDEV rename fallback never follows or clobbers pre-placed symlinks on EEXIST collisions (sync & async)', async () => {
  const {
    mkdtempSync,
    mkdirSync,
    writeFileSync,
    readFileSync,
    symlinkSync,
    lstatSync,
    readlinkSync,
    existsSync,
    rmSync,
  } = await import('node:fs');
  const { tmpdir } = await import('node:os');
  const root = mkdtempSync(join(tmpdir(), 'gb-exdev-symlink-race-'));
  const srcDir = join(root, 'src');
  const dstDir = join(root, 'dst');
  const victimFile = join(root, 'victim.txt');
  mkdirSync(srcDir, { recursive: true });
  mkdirSync(dstDir, { recursive: true });
  try {
    writeFileSync(victimFile, 'SENSITIVE_VICTIM_CONTENT');
    writeFileSync(join(srcDir, 'sync-file.txt'), 'new-sync-payload');
    writeFileSync(join(srcDir, 'async-file.txt'), 'new-async-payload');
    mkdirSync(join(srcDir, 'sync-dir'), { recursive: true });
    writeFileSync(join(srcDir, 'sync-dir/a.txt'), 'dir-sync-data');
    mkdirSync(join(srcDir, 'async-dir'), { recursive: true });
    writeFileSync(join(srcDir, 'async-dir/a.txt'), 'dir-async-data');
    writeFileSync(join(srcDir, 'exhaust-sync.txt'), 'should-stay-in-src-sync');
    writeFileSync(join(srcDir, 'exhaust-async.txt'), 'should-stay-in-src-async');

    const runner = `
      import fs from 'node:fs';
      import { join } from 'node:path';
      const shim = await import(${JSON.stringify(SHIM_PATH)});
      const srcDir = ${JSON.stringify(srcDir)};
      const dstDir = ${JSON.stringify(dstDir)};
      const victimFile = ${JSON.stringify(victimFile)};

      // 1. Sync & async file + directory collision on attempt #1 against a pre-placed symlink -> must retry safely!
      const traps = {};
      for (const name of ['sync-file.txt', 'async-file.txt', 'sync-dir', 'async-dir']) {
        const trapPath = join(dstDir, '.' + name + '.gb-exdev-trap.tmp');
        fs.symlinkSync(victimFile, trapPath);
        traps[name] = trapPath;
      }

      const makeCollideOnce = (trapPath) => {
        let calls = 0;
        return (target) => {
          calls++;
          if (calls === 1) return trapPath;
          return shim.makeExdevTempSibling(target);
        };
      };

      shim.exdevRenameFallbackSync(
        join(srcDir, 'sync-file.txt'),
        join(dstDir, 'sync-file.txt'),
        makeCollideOnce(traps['sync-file.txt']),
      );
      await shim.exdevRenameFallbackAsync(
        join(srcDir, 'async-file.txt'),
        join(dstDir, 'async-file.txt'),
        makeCollideOnce(traps['async-file.txt']),
      );
      shim.exdevRenameFallbackSync(
        join(srcDir, 'sync-dir'),
        join(dstDir, 'sync-dir'),
        makeCollideOnce(traps['sync-dir']),
      );
      await shim.exdevRenameFallbackAsync(
        join(srcDir, 'async-dir'),
        join(dstDir, 'async-dir'),
        makeCollideOnce(traps['async-dir']),
      );

      // 2. Persistent EEXIST collision exhausting all retries must throw EEXIST without deleting trap or source.
      const permanentTrap = join(dstDir, '.permanent.gb-exdev-trap.tmp');
      fs.symlinkSync(victimFile, permanentTrap);
      let syncExhaustCode = null;
      try {
        shim.exdevRenameFallbackSync(
          join(srcDir, 'exhaust-sync.txt'),
          join(dstDir, 'exhaust-sync.txt'),
          () => permanentTrap,
        );
      } catch (err) {
        syncExhaustCode = err?.code ?? null;
      }
      let asyncExhaustCode = null;
      try {
        await shim.exdevRenameFallbackAsync(
          join(srcDir, 'exhaust-async.txt'),
          join(dstDir, 'exhaust-async.txt'),
          () => permanentTrap,
        );
      } catch (err) {
        asyncExhaustCode = err?.code ?? null;
      }

      console.log(JSON.stringify({ traps, permanentTrap, syncExhaustCode, asyncExhaustCode }));
    `;
    const { stdout } = await execFileAsync(process.execPath, ['--input-type=module', '-e', runner], {
      timeout: 15000,
      env: { ...process.env, GBRIDGE_LOCAL_ANDROID: '1' },
    });
    const res = JSON.parse(stdout.trim());

    assert.equal(readFileSync(victimFile, 'utf8'), 'SENSITIVE_VICTIM_CONTENT');
    for (const trapPath of [...Object.values(res.traps), res.permanentTrap]) {
      assert.equal(lstatSync(trapPath).isSymbolicLink(), true, 'pre-placed symlink trap must remain intact');
      assert.equal(readlinkSync(trapPath), victimFile);
    }
    assert.equal(readFileSync(join(dstDir, 'sync-file.txt'), 'utf8'), 'new-sync-payload');
    assert.equal(readFileSync(join(dstDir, 'async-file.txt'), 'utf8'), 'new-async-payload');
    assert.equal(readFileSync(join(dstDir, 'sync-dir/a.txt'), 'utf8'), 'dir-sync-data');
    assert.equal(readFileSync(join(dstDir, 'async-dir/a.txt'), 'utf8'), 'dir-async-data');
    assert.equal(res.syncExhaustCode, 'EEXIST');
    assert.equal(res.asyncExhaustCode, 'EEXIST');
    assert.equal(existsSync(join(srcDir, 'exhaust-sync.txt')), true);
    assert.equal(existsSync(join(srcDir, 'exhaust-async.txt')), true);
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

test('android-shim GBSNAP01 reader rejects symlinks, FIFOs, oversized/growing files, and malformed bounds without crashing', async () => {
  const {
    mkdtempSync,
    mkdirSync,
    writeFileSync,
    readFileSync,
    symlinkSync,
    rmSync,
  } = await import('node:fs');
  const { tmpdir } = await import('node:os');
  const root = mkdtempSync(join(tmpdir(), 'gb-snap-read-hardening-'));
  const realSnap = join(root, 'real-snap.bin');
  const symlinkSnap = join(root, 'symlink-snap.bin');
  const fifoSnap = join(root, 'fifo-snap.bin');
  const oversizedSnap = join(root, 'oversized-snap.bin');
  const bootSlot = join(root, 'slot');
  try {
    // Helper to build raw GBSNAP01 buffer
    const buildSnap = (headerObj, bodyBuf = Buffer.alloc(0), overrideHeaderLen = null) => {
      const hdrBuf = Buffer.from(JSON.stringify(headerObj), 'utf8');
      const lenBuf = Buffer.allocUnsafe(4);
      lenBuf.writeUInt32LE(overrideHeaderLen ?? hdrBuf.length, 0);
      return Buffer.concat([Buffer.from('GBSNAP01', 'ascii'), lenBuf, hdrBuf, bodyBuf]);
    };

    const validBody = Buffer.from('export const x = 1;\n', 'utf8');
    const validKey = 'test-key-v1';
    const validBuf = buildSnap(
      {
        v: 2,
        key: validKey,
        resolves: {},
        modules: [['file:///slot/a.js', 'module', validBody.length]],
        manifestSlices: [],
      },
      validBody,
    );
    writeFileSync(realSnap, validBuf);
    symlinkSync(realSnap, symlinkSnap);
    writeFileSync(oversizedSnap, Buffer.concat([validBuf, Buffer.alloc(4096, 0x41)]));

    // Create a real FIFO (named pipe) on POSIX to verify O_NONBLOCK + isFile() never hangs!
    let hasFifo = false;
    try {
      await execFileAsync('mkfifo', [fifoSnap], { timeout: 5000 });
      hasFifo = true;
    } catch {}

    const runner = `
      import fs from 'node:fs';
      const shim = await import(${JSON.stringify(SHIM_PATH)});
      const key = ${JSON.stringify(validKey)};

      const validRes = shim.readAndParseBootSnapshotSync(${JSON.stringify(realSnap)}, key);
      const symlinkRes = shim.readAndParseBootSnapshotSync(${JSON.stringify(symlinkSnap)}, key);
      const fifoRes = ${hasFifo} ? shim.readAndParseBootSnapshotSync(${JSON.stringify(fifoSnap)}, key) : null;
      const oversizedRes = shim.readAndParseBootSnapshotSync(${JSON.stringify(oversizedSnap)}, key, { maxBytes: 1024 });

      const buildSnap = (headerObj, bodyBuf = Buffer.alloc(0), overrideHeaderLen = null) => {
        const hdrBuf = Buffer.from(JSON.stringify(headerObj), 'utf8');
        const lenBuf = Buffer.allocUnsafe(4);
        lenBuf.writeUInt32LE(overrideHeaderLen ?? hdrBuf.length, 0);
        return Buffer.concat([Buffer.from('GBSNAP01', 'ascii'), lenBuf, hdrBuf, bodyBuf]);
      };
      const body = Buffer.from('export const y = 2;', 'utf8');

      // 1. headerLen exceeding maxHeaderBytes cap
      const hugeHdr = buildSnap(
        { v: 2, key, resolves: {}, modules: [['file:///a.js', 'module', body.length]], manifestSlices: [] },
        body,
      );
      const hugeHdrRes = shim.parseBootSnapshotBuffer(hugeHdr, key, { maxHeaderBytes: 32 });

      // 2. headerLen out-of-bounds beyond buffer length
      const oobHdr = buildSnap({ v: 2, key, modules: [] }, body, 0x7fffffff);
      const oobHdrRes = shim.parseBootSnapshotBuffer(oobHdr, key);

      // 3. modules.length exceeding maxModules cap
      const manyModules = Array.from({ length: 10 }, (_, i) => [\`file:///m\${i}.js\`, 'module', 1]);
      const tooManyModsBuf = buildSnap(
        { v: 2, key, resolves: {}, modules: manyModules, manifestSlices: [] },
        Buffer.alloc(10, 0x20),
      );
      const tooManyModsRes = shim.parseBootSnapshotBuffer(tooManyModsBuf, key, { maxModules: 5 });

      // 4. module byteLen out of bounds / negative / non-integer
      const oobModBuf = buildSnap(
        { v: 2, key, resolves: {}, modules: [['file:///a.js', 'module', body.length + 100]], manifestSlices: [] },
        body,
      );
      const negModBuf = buildSnap(
        { v: 2, key, resolves: {}, modules: [['file:///a.js', 'module', -5]], manifestSlices: [] },
        body,
      );
      const oobManifestBuf = buildSnap(
        {
          v: 2,
          key,
          resolves: {},
          modules: [['file:///a.js', 'module', body.length]],
          manifestSlices: [['/slot/package.json', 999]],
        },
        body,
      );
      const trailingGarbageBuf = Buffer.concat([
        buildSnap({ v: 2, key, resolves: {}, modules: [['file:///a.js', 'module', body.length]], manifestSlices: [] }, body),
        Buffer.from('EXTRA'),
      ]);

      console.log(JSON.stringify({
        validLoaded: Boolean(validRes && validRes.snapModules.size === 1),
        symlinkRes,
        fifoRes,
        oversizedRes,
        hugeHdrRes,
        oobHdrRes,
        tooManyModsRes,
        oobModRes: shim.parseBootSnapshotBuffer(oobModBuf, key),
        negModRes: shim.parseBootSnapshotBuffer(negModBuf, key),
        oobManifestRes: shim.parseBootSnapshotBuffer(oobManifestBuf, key),
        trailingGarbageRes: shim.parseBootSnapshotBuffer(trailingGarbageBuf, key),
      }));
    `;
    const { stdout } = await execFileAsync(process.execPath, ['--input-type=module', '-e', runner], {
      timeout: 15000,
      env: { ...process.env, GBRIDGE_LOCAL_ANDROID: '1' },
    });
    const res = JSON.parse(stdout.trim());
    assert.equal(res.validLoaded, true);
    assert.equal(res.symlinkRes, null, 'symlink snapshot must be rejected via O_NOFOLLOW');
    assert.equal(res.fifoRes, null, 'FIFO snapshot must be rejected non-blockingly via O_NONBLOCK + isFile()');
    assert.equal(res.oversizedRes, null, 'snapshot exceeding maxBytes must be rejected');
    assert.equal(res.hugeHdrRes, null, 'snapshot exceeding maxHeaderBytes must be rejected');
    assert.equal(res.oobHdrRes, null, 'snapshot with out-of-bounds headerLen must be rejected');
    assert.equal(res.tooManyModsRes, null, 'snapshot exceeding maxModules must be rejected');
    assert.equal(res.oobModRes, null, 'module entry exceeding payload bounds must be rejected');
    assert.equal(res.negModRes, null, 'negative module length must be rejected');
    assert.equal(res.oobManifestRes, null, 'manifest slice exceeding payload bounds must be rejected');
    assert.equal(res.trailingGarbageRes, null, 'snapshot with trailing unconsumed bytes must be rejected');

    // Concurrent growth guard: fstat reports small size (<= maxBytes) while readSync streams > maxBytes!
    const growthRunner = `
      import fs from 'node:fs';
      const target = ${JSON.stringify(oversizedSnap)};
      const origFstat = fs.fstatSync.bind(fs);
      fs.fstatSync = (fd) => {
        const st = origFstat(fd);
        return Object.assign(Object.create(Object.getPrototypeOf(st)), st, {
          size: 128,
          isFile: () => true,
        });
      };
      const shim = await import(${JSON.stringify(SHIM_PATH)});
      const res = shim.readFileBoundedSync(target, 512);
      console.log(JSON.stringify({ res }));
    `;
    const { stdout: growthOut } = await execFileAsync(process.execPath, ['--input-type=module', '-e', growthRunner], {
      timeout: 15000,
      env: { ...process.env, GBRIDGE_LOCAL_ANDROID: '1' },
    });
    assert.equal(JSON.parse(growthOut.trim()).res, null, 'concurrent file growth beyond maxBytes must abort bounded read');

    // End-to-end boot degradation: symlinked snapshot pointing to poisoned snapshot must be skipped & target preserved!
    mkdirSync(join(bootSlot, 'node_modules/demo-pkg'), { recursive: true });
    writeFileSync(join(bootSlot, 'package.json'), JSON.stringify({ name: 'slot-root', type: 'module' }));
    writeFileSync(
      join(bootSlot, 'node_modules/demo-pkg/package.json'),
      JSON.stringify({ name: 'demo-pkg', version: '1.0.0', type: 'module', exports: { '.': './index.js' } }),
    );
    writeFileSync(join(bootSlot, 'node_modules/demo-pkg/index.js'), 'export const val = "LIVE_DISK_VALUE";\n');
    writeFileSync(join(bootSlot, 'entry.mjs'), 'import { val } from "demo-pkg"; export { val };\n');

    const poisonedTarget = join(root, 'poisoned-target.bin');
    const bootSnapLink = join(root, 'boot-snap-link.bin');
    writeFileSync(poisonedTarget, 'POISONED_SENTINEL_MUST_NOT_BE_CLOBBERED');
    symlinkSync(poisonedTarget, bootSnapLink);

    const bootRunner = `
      await import(${JSON.stringify(SHIM_PATH)});
      const mod = await import(${JSON.stringify(join(bootSlot, 'entry.mjs'))});
      process.stderr.write('dsh web: http://127.0.0.1:13080/?token=symlink-boot\\n');
      console.log(JSON.stringify({ val: mod.val }));
    `;
    const { stdout: bootOut } = await execFileAsync(process.execPath, ['--input-type=module', '-e', bootRunner], {
      timeout: 15000,
      env: {
        ...process.env,
        GBRIDGE_LOCAL_ANDROID: '1',
        GBRIDGE_DSH_BOOT: '1',
        GBRIDGE_ZOD_DEDUPE_ROOT: bootSlot,
        GBRIDGE_BOOT_SNAPSHOT_FILE: bootSnapLink,
        GBRIDGE_BOOT_SNAPSHOT_SYNC_FLUSH: '1',
      },
    });
    assert.equal(JSON.parse(bootOut.trim()).val, 'LIVE_DISK_VALUE');
    assert.equal(
      readFileSync(poisonedTarget, 'utf8'),
      'POISONED_SENTINEL_MUST_NOT_BE_CLOBBERED',
      'atomic snapshot write must replace symlink without writing through to symlink target',
    );
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

test('android-shim GBSNAP01 writer uses randomized exclusive temp files, 0o600 permissions, symlink collision safety, and clean roundtrip', async () => {
  const {
    mkdtempSync,
    mkdirSync,
    writeFileSync,
    readFileSync,
    symlinkSync,
    lstatSync,
    readlinkSync,
    readdirSync,
    rmSync,
  } = await import('node:fs');
  const { tmpdir } = await import('node:os');
  const root = mkdtempSync(join(tmpdir(), 'gb-snap-write-hardening-'));
  const victimFile = join(root, 'victim-snap.txt');
  const syncSnapOut = join(root, 'sync-snap.bin');
  const asyncSnapOut = join(root, 'async-snap.bin');
  const roundtripSlot = join(root, 'slot');
  const roundtripSnap = join(root, 'roundtrip-snap.bin');
  try {
    writeFileSync(victimFile, 'DO_NOT_TOUCH_SNAPSHOT_VICTIM');

    const runner = `
      import fs from 'node:fs';
      import { join } from 'node:path';
      const shim = await import(${JSON.stringify(SHIM_PATH)});
      const root = ${JSON.stringify(root)};
      const victimFile = ${JSON.stringify(victimFile)};
      const syncSnapOut = ${JSON.stringify(syncSnapOut)};
      const asyncSnapOut = ${JSON.stringify(asyncSnapOut)};

      // 1. Temp path entropy check
      const temps = Array.from({ length: 10 }, () => shim.makeBootSnapshotTempPath(syncSnapOut));

      // 2. Sync & async write with attempt #1 colliding against pre-placed symlink -> must retry & preserve victim + 0o600
      const syncTrap = join(root, 'sync-snap.bin.tmp.trap');
      const asyncTrap = join(root, 'async-snap.bin.tmp.trap');
      fs.symlinkSync(victimFile, syncTrap);
      fs.symlinkSync(victimFile, asyncTrap);

      const syncPayload = [Buffer.from('GBSNAP01', 'ascii'), Buffer.from('SYNC_PAYLOAD')];
      const asyncPayload = [Buffer.from('GBSNAP01', 'ascii'), Buffer.from('ASYNC_PAYLOAD')];

      let syncCalls = 0;
      shim.writeBootSnapshotBuffersSync(syncSnapOut, syncPayload, (target) => {
        syncCalls++;
        return syncCalls === 1 ? syncTrap : shim.makeBootSnapshotTempPath(target);
      });

      let asyncCalls = 0;
      await shim.writeBootSnapshotBuffersAsync(asyncSnapOut, asyncPayload, (target) => {
        asyncCalls++;
        return asyncCalls === 1 ? asyncTrap : shim.makeBootSnapshotTempPath(target);
      });

      // 3. Exhausted symlink collision must throw EEXIST without removing trap
      const permanentTrap = join(root, 'perm-snap.tmp.trap');
      fs.symlinkSync(victimFile, permanentTrap);
      let syncExhaustCode = null;
      try {
        shim.writeBootSnapshotBuffersSync(join(root, 'never.bin'), syncPayload, () => permanentTrap);
      } catch (err) {
        syncExhaustCode = err?.code ?? null;
      }
      let asyncExhaustCode = null;
      try {
        await shim.writeBootSnapshotBuffersAsync(join(root, 'never2.bin'), asyncPayload, () => permanentTrap);
      } catch (err) {
        asyncExhaustCode = err?.code ?? null;
      }

      // 4. Write failure mid-flush must close fd and clean up temp file
      const origWritevSync = fs.writevSync.bind(fs);
      let cleanupTempPath = null;
      let writeErrThrown = false;
      fs.writevSync = () => {
        throw Object.assign(new Error('ENOSPC: simulated disk full'), { code: 'ENOSPC' });
      };
      try {
        shim.writeBootSnapshotBuffersSync(join(root, 'failed-write.bin'), syncPayload, (target) => {
          cleanupTempPath = shim.makeBootSnapshotTempPath(target);
          return cleanupTempPath;
        });
      } catch {
        writeErrThrown = true;
      } finally {
        fs.writevSync = origWritevSync;
      }

      console.log(JSON.stringify({
        temps,
        syncTrap,
        asyncTrap,
        permanentTrap,
        syncExhaustCode,
        asyncExhaustCode,
        writeErrThrown,
        cleanupTempExists: cleanupTempPath ? fs.existsSync(cleanupTempPath) : null,
      }));
    `;
    const { stdout } = await execFileAsync(process.execPath, ['--input-type=module', '-e', runner], {
      timeout: 15000,
      env: { ...process.env, GBRIDGE_LOCAL_ANDROID: '1' },
    });
    const res = JSON.parse(stdout.trim());

    const suffixes = new Set();
    for (const t of res.temps) {
      assert.match(t, /\.tmp\.\d+\.[0-9a-f]{16}$/, `expected random hex suffix in ${t}`);
      suffixes.add(t.slice(-16));
    }
    assert.equal(suffixes.size, res.temps.length);
    assert.equal(readFileSync(victimFile, 'utf8'), 'DO_NOT_TOUCH_SNAPSHOT_VICTIM');
    for (const trap of [res.syncTrap, res.asyncTrap, res.permanentTrap]) {
      assert.equal(lstatSync(trap).isSymbolicLink(), true);
      assert.equal(readlinkSync(trap), victimFile);
    }
    assert.equal(readFileSync(syncSnapOut, 'utf8'), 'GBSNAP01SYNC_PAYLOAD');
    assert.equal(readFileSync(asyncSnapOut, 'utf8'), 'GBSNAP01ASYNC_PAYLOAD');
    assert.equal(lstatSync(syncSnapOut).mode & 0o777, 0o600, 'sync snapshot must be restricted to 0o600');
    assert.equal(lstatSync(asyncSnapOut).mode & 0o777, 0o600, 'async snapshot must be restricted to 0o600');
    assert.equal(res.syncExhaustCode, 'EEXIST');
    assert.equal(res.asyncExhaustCode, 'EEXIST');
    assert.equal(res.writeErrThrown, true);
    assert.equal(res.cleanupTempExists, false, 'failed snapshot write must unlink its temporary file');

    // End-to-end boot roundtrip verifying 0o600 permission on flushed snapshot + successful Boot #2 replay
    mkdirSync(join(roundtripSlot, 'node_modules/rt-pkg'), { recursive: true });
    writeFileSync(join(roundtripSlot, 'package.json'), JSON.stringify({ name: 'rt-root', type: 'module' }));
    writeFileSync(
      join(roundtripSlot, 'node_modules/rt-pkg/package.json'),
      JSON.stringify({ name: 'rt-pkg', version: '1.0.0', type: 'module', exports: { '.': './index.js' } }),
    );
    writeFileSync(join(roundtripSlot, 'node_modules/rt-pkg/index.js'), 'export const val = "RT_SNAPSHOT_OK";\n');
    writeFileSync(join(roundtripSlot, 'entry.mjs'), 'import { val } from "rt-pkg"; export { val };\n');

    const runRoundtripBoot = async () => {
      const rtRunner = `
        await import(${JSON.stringify(SHIM_PATH)});
        const mod = await import(${JSON.stringify(join(roundtripSlot, 'entry.mjs'))});
        process.stderr.write('dsh web: http://127.0.0.1:13080/?token=rt\\n');
        console.log(JSON.stringify({ val: mod.val }));
      `;
      const { stdout: rtOut } = await execFileAsync(process.execPath, ['--input-type=module', '-e', rtRunner], {
        timeout: 15000,
        env: {
          ...process.env,
          GBRIDGE_LOCAL_ANDROID: '1',
          GBRIDGE_DSH_BOOT: '1',
          GBRIDGE_ZOD_DEDUPE_ROOT: roundtripSlot,
          GBRIDGE_BOOT_SNAPSHOT_FILE: roundtripSnap,
          GBRIDGE_BOOT_SNAPSHOT_SYNC_FLUSH: '1',
        },
      });
      return JSON.parse(rtOut.trim());
    };

    const boot1 = await runRoundtripBoot();
    assert.equal(boot1.val, 'RT_SNAPSHOT_OK');
    assert.equal(lstatSync(roundtripSnap).mode & 0o777, 0o600, 'flushed boot snapshot must have 0o600 permissions');
    assert.equal(
      readdirSync(root).filter((f) => f.startsWith('roundtrip-snap.bin.tmp.')).length,
      0,
      'no leftover snapshot temp files after flush',
    );

    writeFileSync(join(roundtripSlot, 'node_modules/rt-pkg/index.js'), 'export const val = "SHOULD_REPLAY_SNAP";\n');
    const boot2 = await runRoundtripBoot();
    assert.equal(boot2.val, 'RT_SNAPSHOT_OK', 'Boot #2 must replay hardened 0o600 GBSNAP01 snapshot');
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});
