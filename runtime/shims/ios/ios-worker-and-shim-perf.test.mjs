import assert from 'node:assert/strict';
import childProcess from 'node:child_process';
import { EventEmitter } from 'node:events';
import fs from 'node:fs';
import http from 'node:http';
import net from 'node:net';
import os from 'node:os';
import path from 'node:path';
import test from 'node:test';
import { fileURLToPath } from 'node:url';

import {
  ALWAYS_DISABLED_IOS_PLUGINS,
  SLIM_DISABLED_IOS_PLUGINS,
  buildIosCordisPatchYaml,
  getIosDisabledPlugins,
  handleWorkerControlMessage,
  isIosFullWebUiEnabled,
} from './ios-engine-worker.mjs';

import {
  MAX_NATIVE_JSON_RESPONSE_BYTES,
  postNativeJson,
  spawnIshCommand,
} from './ios-ish-rpc.mjs';

import {
  DEFAULT_INLINE_MAX_OLD_MB,
  DEFAULT_INLINE_MAX_YOUNG_MB,
  MAX_INLINE_MAX_OLD_MB,
  MIN_INLINE_MAX_OLD_MB,
  createSupervisorServer,
  readJsonBody,
  resolveInlineWorkerResourceLimits,
  runInlineNodeScript,
  startEngineWorker,
  stopActiveWorker,
} from './ios-node-supervisor.mjs';

import {
  DEFAULT_RG_MAX_FILE_BYTES,
  RG_FILE_CONCURRENCY,
  getIshConcurrencyState,
  getIshMaxConcurrency,
  isNativeRgCommand,
  parseRipgrepArgs,
  setIshMaxConcurrency,
} from './ios-shim.mjs';

const shimsDir = path.dirname(fileURLToPath(import.meta.url));
const repoRoot = path.resolve(shimsDir, '..', '..', '..');

function execFilePromise(file, args, options = {}) {
  return new Promise((resolve) => {
    childProcess.execFile(file, args, options, (err, stdout, stderr) => {
      resolve({ err, stdout, stderr });
    });
  });
}

function execPromise(command, options = {}) {
  return new Promise((resolve) => {
    childProcess.exec(command, options, (err, stdout, stderr) => {
      resolve({ err, stdout, stderr });
    });
  });
}

test('ios-engine-worker disables 70+ redundant UI/HMR/telemetry plugins in slim mode while preserving core plugins', () => {
  const slimDisabled = getIosDisabledPlugins({ fullWebUi: false });
  const slimSet = new Set(slimDisabled);

  assert.ok(slimDisabled.length >= 70, `expected >= 70 disabled plugins in slim mode, got ${slimDisabled.length}`);
  assert.equal(slimDisabled.length, slimSet.size, 'disabled plugin list must not contain duplicates');

  for (const mustDisable of [
    'subprocess',
    'sandbox',
    'modules',
    'resources',
    'hmr',
    'client-hmr',
    'otel',
    'session-telemetry-otel',
    'desktop-product-telemetry',
    'product-analytics',
    'session-log-deepseek',
    'cordis-client-runner',
    'cordis-inspect-providers',
    'preset-cordis',
    'preset-ptc',
    'ui-layout',
    'ui-sidebar',
    'ui-settings',
    'ui-workspace',
  ]) {
    assert.ok(slimSet.has(mustDisable), `slim mode must disable ${mustDisable}`);
  }

  for (const mustKeep of [
    'ptc-runtime',
    'workspace-controller',
    'attachment-local',
    'dsh-gbridge',
    'mcp-manager',
    'llm-pi-ai',
    'plugin-manager',
    'cordis-host-runner',
    'deliverables',
    'schedules',
  ]) {
    assert.equal(slimSet.has(mustKeep), false, `slim mode must preserve ${mustKeep}`);
  }

  const fullDisabled = getIosDisabledPlugins({ fullWebUi: true });
  const fullSet = new Set(fullDisabled);
  assert.equal(fullDisabled.length, ALWAYS_DISABLED_IOS_PLUGINS.length);
  assert.equal(fullSet.has('modules'), false, 'full WebUI mode must re-enable modules');
  assert.equal(fullSet.has('ui-layout'), false, 'full WebUI mode must re-enable ui-layout');
  assert.equal(fullSet.has('otel'), true, 'full WebUI mode still disables otel');
  assert.equal(fullSet.has('hmr'), true, 'full WebUI mode still disables hmr');

  assert.equal(isIosFullWebUiEnabled({}), false);
  assert.equal(isIosFullWebUiEnabled({ GB_IOS_FULL_WEBUI: '1' }), true);
  assert.equal(isIosFullWebUiEnabled({ GB_IOS_FULL_WEBUI: '0' }), false);
  assert.equal(isIosFullWebUiEnabled({}, { fullWebUi: true }), true);

  assert.ok(SLIM_DISABLED_IOS_PLUGINS.length >= 55);

  const yaml = buildIosCordisPatchYaml({
    subprocessPluginPath: '/shims/sub.mjs',
    sandboxPluginPath: '/shims/sbx.mjs',
    bridgePluginPath: '',
    documentsDir: '/docs',
    workspaceDir: '/ws',
    fullWebUi: false,
  });
  assert.match(yaml, /# Auto-generated.*\(slim\)/);
  assert.match(yaml, /- id: modules\n  disabled: true/);
  assert.match(yaml, /- id: hmr\n  disabled: true/);
  assert.match(yaml, /- id: workspace-controller\n  config:\n    documentsDirectory: "\/docs"/);
  assert.match(yaml, /- id: attachment-local\n  config:\n    imageCompressionConcurrency: 1/);
  assert.match(yaml, /- id: sandbox-ios\n      name: "\/shims\/sbx\.mjs"/);
  assert.match(yaml, /- id: subprocess-ios\n      name: "\/shims\/sub\.mjs"/);
});

test('ios-shim enforces options.timeout with SIGTERM -> SIGKILL escalation and Node error metadata', async () => {
  const token = 'test-timeout-token';
  const kills = [];
  const activeStreams = new Map();

  const server = http.createServer((req, res) => {
    let body = '';
    req.setEncoding('utf8');
    req.on('data', (c) => {
      body += c;
    });
    req.on('end', () => {
      const json = JSON.parse(body || '{}');
      if (req.url === '/v1/ish/exec-stream') {
        res.writeHead(200, { 'Content-Type': 'application/x-ndjson', Connection: 'close' });
        res.write(`${JSON.stringify({ type: 'stdout', dataBase64: Buffer.from('started\n').toString('base64') })}\n`);
        activeStreams.set(json.jobId, { res, argv: json.argv });
        return;
      }
      if (req.url === '/v1/ish/kill') {
        kills.push({ jobId: json.jobId, signal: json.signal });
        const entry = activeStreams.get(json.jobId);
        // Simulate stubborn guest: ignores SIGTERM, only exits on SIGKILL (except "unresponsive" case)
        if (entry && json.signal === 'SIGKILL' && !String(entry.argv?.join(' ')).includes('unresponsive')) {
          activeStreams.delete(json.jobId);
          try {
            entry.res.write(`${JSON.stringify({ type: 'exit', exitCode: 137, signal: 'SIGKILL' })}\n`);
            entry.res.end();
          } catch {}
        }
        res.writeHead(200, { 'Content-Type': 'application/json' }).end(JSON.stringify({ ok: true }));
        return;
      }
      res.writeHead(404).end();
    });
  });

  await new Promise((resolve) => server.listen(0, '127.0.0.1', resolve));
  const { port } = server.address();
  const prevPort = process.env.IOS_NATIVE_RPC_PORT;
  const prevTok = process.env.IOS_NATIVE_RPC_TOKEN;
  try {
    process.env.IOS_NATIVE_RPC_PORT = String(port);
    process.env.IOS_NATIVE_RPC_TOKEN = token;

    // Case 1: stubborn guest ignores SIGTERM, exits on SIGKILL escalation
    const res1 = await execFilePromise('/bin/sleep', ['30'], {
      timeout: 60,
      _sigkillGraceMs: 50,
    });
    assert.ok(res1.err, 'timed-out execFile must return error');
    assert.equal(res1.err.killed, true);
    assert.equal(res1.err.signal, 'SIGTERM');
    assert.equal(res1.err.code, null);
    assert.equal(res1.stdout, 'started\n');
    const sigs1 = kills.map((k) => k.signal);
    assert.ok(sigs1.includes('SIGTERM'), `expected SIGTERM in ${JSON.stringify(sigs1)}`);
    assert.ok(sigs1.includes('SIGKILL'), `expected SIGKILL escalation in ${JSON.stringify(sigs1)}`);

    // Case 2: completely unresponsive stream still force-settles via exec() timeout
    kills.length = 0;
    const res2 = await execPromise('sleep 999 # unresponsive', {
      timeout: 60,
      _sigkillGraceMs: 40,
    });
    assert.ok(res2.err, 'unresponsive timed-out exec must return error');
    assert.equal(res2.err.killed, true);
    assert.equal(res2.err.signal, 'SIGTERM');
    assert.ok(kills.some((k) => k.signal === 'SIGTERM'));
    assert.ok(kills.some((k) => k.signal === 'SIGKILL'));
  } finally {
    for (const { res } of activeStreams.values()) {
      try {
        res.destroy();
      } catch {}
    }
    if (prevPort === undefined) delete process.env.IOS_NATIVE_RPC_PORT;
    else process.env.IOS_NATIVE_RPC_PORT = prevPort;
    if (prevTok === undefined) delete process.env.IOS_NATIVE_RPC_TOKEN;
    else process.env.IOS_NATIVE_RPC_TOKEN = prevTok;
    await new Promise((resolve) => server.close(resolve));
  }
});

test('ios-shim supports AbortSignal cancellation both mid-flight and pre-aborted', async () => {
  const token = 'test-abort-token';
  let execCount = 0;
  let killCount = 0;
  const openRes = [];

  const server = http.createServer((req, res) => {
    let body = '';
    req.setEncoding('utf8');
    req.on('data', (c) => {
      body += c;
    });
    req.on('end', () => {
      if (req.url === '/v1/ish/exec-stream') {
        execCount += 1;
        openRes.push(res);
        res.writeHead(200, { 'Content-Type': 'application/x-ndjson' });
        res.write(`${JSON.stringify({ type: 'stdout', dataBase64: Buffer.from('running\n').toString('base64') })}\n`);
        return;
      }
      if (req.url === '/v1/ish/kill') {
        killCount += 1;
        for (const r of openRes.splice(0)) {
          try {
            r.end();
          } catch {}
        }
        res.writeHead(200, { 'Content-Type': 'application/json' }).end(JSON.stringify({ ok: true }));
        return;
      }
      res.writeHead(404).end();
    });
  });

  await new Promise((resolve) => server.listen(0, '127.0.0.1', resolve));
  const { port } = server.address();
  const prevPort = process.env.IOS_NATIVE_RPC_PORT;
  const prevTok = process.env.IOS_NATIVE_RPC_TOKEN;
  try {
    process.env.IOS_NATIVE_RPC_PORT = String(port);
    process.env.IOS_NATIVE_RPC_TOKEN = token;

    // Pre-aborted signal must not spawn in iSH at all
    const preAc = new AbortController();
    preAc.abort();
    const preRes = await execFilePromise('/bin/echo', ['never'], { signal: preAc.signal });
    assert.ok(preRes.err);
    assert.equal(preRes.err.killed, true);
    assert.equal(preRes.err.code, 'ABORT_ERR');
    assert.equal(preRes.err.name, 'AbortError');
    assert.equal(execCount, 0);

    // Mid-flight abort invokes /v1/ish/kill
    const ac = new AbortController();
    setTimeout(() => ac.abort(), 50);
    const midRes = await execFilePromise('/bin/sleep', ['30'], {
      signal: ac.signal,
      _sigkillGraceMs: 40,
    });
    assert.ok(midRes.err);
    assert.equal(midRes.err.killed, true);
    assert.equal(midRes.err.code, 'ABORT_ERR');
    assert.equal(execCount, 1);
    assert.ok(killCount >= 1);
  } finally {
    for (const r of openRes) {
      try {
        r.destroy();
      } catch {}
    }
    if (prevPort === undefined) delete process.env.IOS_NATIVE_RPC_PORT;
    else process.env.IOS_NATIVE_RPC_PORT = prevPort;
    if (prevTok === undefined) delete process.env.IOS_NATIVE_RPC_TOKEN;
    else process.env.IOS_NATIVE_RPC_TOKEN = prevTok;
    await new Promise((resolve) => server.close(resolve));
  }
});

test('ios-shim intercepts rg and /usr/local/bin/rg natively in NodeMobile with 0% iSH RPC traffic', async () => {
  assert.equal(isNativeRgCommand('rg'), true);
  assert.equal(isNativeRgCommand('/usr/local/bin/rg'), true);
  assert.equal(isNativeRgCommand('/usr/bin/git'), false);

  let unexpectedRpcHits = 0;
  const trapServer = http.createServer((req, res) => {
    unexpectedRpcHits += 1;
    res.writeHead(500).end('rg must never hit iSH RPC');
  });
  await new Promise((resolve) => trapServer.listen(0, '127.0.0.1', resolve));
  const { port } = trapServer.address();

  const tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'gb-ios-native-rg-'));
  const prevPort = process.env.IOS_NATIVE_RPC_PORT;
  const prevTok = process.env.IOS_NATIVE_RPC_TOKEN;
  try {
    process.env.IOS_NATIVE_RPC_PORT = String(port);
    process.env.IOS_NATIVE_RPC_TOKEN = 'trap-token';

    fs.mkdirSync(path.join(tmp, 'src'), { recursive: true });
    fs.mkdirSync(path.join(tmp, '.git'), { recursive: true });
    fs.mkdirSync(path.join(tmp, 'node_modules', 'pkg'), { recursive: true });
    fs.mkdirSync(path.join(tmp, 'dist'), { recursive: true });

    fs.writeFileSync(
      path.join(tmp, 'src', 'app.ts'),
      'const greeting = "Hello World";\nconst match1 = "foo.bar[0]+";\nconst match2 = "hello again";\n',
      'utf8',
    );
    fs.writeFileSync(
      path.join(tmp, 'src', 'app.test.ts'),
      'const greeting = "Hello Test";\n',
      'utf8',
    );
    fs.writeFileSync(
      path.join(tmp, 'src', 'cjk.txt'),
      '你好世界 hello 结束\n',
      'utf8',
    );
    fs.writeFileSync(path.join(tmp, '.secret.txt'), 'hello hidden\n', 'utf8');
    fs.writeFileSync(path.join(tmp, '.git', 'HEAD'), 'hello git\n', 'utf8');
    fs.writeFileSync(path.join(tmp, 'node_modules', 'pkg', 'index.js'), 'hello dep\n', 'utf8');
    fs.writeFileSync(path.join(tmp, 'dist', 'out.js'), 'hello dist\n', 'utf8');
    fs.writeFileSync(path.join(tmp, 'src', 'bin.dat'), Buffer.from([0x68, 0x65, 0x6c, 0x6c, 0x6f, 0x00, 0x01]));

    // 1. --version
    const verRes = await execFilePromise('rg', ['--version'], { cwd: tmp });
    assert.equal(verRes.err, null);
    assert.match(verRes.stdout, /ripgrep/i);

    // 2. --files (ignores .git, node_modules, hidden by default)
    const filesRes = await execFilePromise('/usr/local/bin/rg', ['--files'], { cwd: tmp });
    assert.equal(filesRes.err, null);
    const listed = filesRes.stdout.trim().split('\n').sort();
    assert.equal(listed.includes('src/app.ts'), true);
    assert.equal(listed.includes('.secret.txt'), false);
    assert.equal(listed.some((f) => f.includes('.git')), false);
    assert.equal(listed.some((f) => f.includes('node_modules')), false);

    // 3. --files --hidden includes dotfiles but still ignores .git and node_modules
    const hiddenRes = await execFilePromise('rg', ['--files', '--hidden'], { cwd: tmp });
    assert.equal(hiddenRes.err, null);
    const hiddenListed = hiddenRes.stdout.trim().split('\n');
    assert.equal(hiddenListed.includes('.secret.txt'), true);
    assert.equal(hiddenListed.some((f) => f.includes('.git')), false);
    assert.equal(hiddenListed.some((f) => f.includes('node_modules')), false);

    // 4. -n -i with --glob include & exclude + --max-count
    const searchRes = await execFilePromise(
      '/usr/local/bin/rg',
      ['-n', '-i', '--glob', '*.ts', '--glob', '!*.test.ts', '--max-count', '1', 'hello'],
      { cwd: tmp },
    );
    assert.equal(searchRes.err, null);
    const matchLines = searchRes.stdout.trim().split('\n');
    assert.equal(matchLines.length, 1);
    assert.equal(matchLines[0], 'src/app.ts:1:const greeting = "Hello World";');

    // 5. -F fixed strings (literal regex chars) + -l files-with-matches
    const fixedRes = await execFilePromise('rg', ['-F', '-l', 'foo.bar[0]+'], { cwd: tmp });
    assert.equal(fixedRes.err, null);
    assert.equal(fixedRes.stdout.trim(), 'src/app.ts');

    // 6. --json NDJSON with exact CJK UTF-8 byte offsets
    const jsonRes = await execFilePromise(
      'rg',
      ['--json', '--ignore-case', '--glob=!dist/**', '--', 'hello', 'src/cjk.txt'],
      { cwd: tmp },
    );
    assert.equal(jsonRes.err, null);
    const evt = JSON.parse(jsonRes.stdout.trim());
    assert.equal(evt.type, 'match');
    assert.equal(evt.data.line_number, 1);
    assert.equal(evt.data.submatches.length, 1);
    assert.equal(evt.data.submatches[0].match.text, 'hello');
    // '你好世界 ' = 4 CJK chars * 3 bytes + 1 space = 13 bytes
    assert.equal(evt.data.submatches[0].start, 13);
    assert.equal(evt.data.submatches[0].end, 18);

    // 7. No match returns exit code 1
    const missRes = await execFilePromise('rg', ['definitely-no-match-xyz'], { cwd: tmp });
    assert.ok(missRes.err);
    assert.equal(missRes.err.code, 1);

    // 8. Invalid regex returns exit code 2
    const badRe = await execFilePromise('rg', ['[unclosed'], { cwd: tmp });
    assert.ok(badRe.err);
    assert.equal(badRe.err.code, 2);

    assert.equal(unexpectedRpcHits, 0, 'native rg path must never invoke iSH RPC');
  } finally {
    if (prevPort === undefined) delete process.env.IOS_NATIVE_RPC_PORT;
    else process.env.IOS_NATIVE_RPC_PORT = prevPort;
    if (prevTok === undefined) delete process.env.IOS_NATIVE_RPC_TOKEN;
    else process.env.IOS_NATIVE_RPC_TOKEN = prevTok;
    fs.rmSync(tmp, { recursive: true, force: true });
    await new Promise((resolve) => trapServer.close(resolve));
  }
});

test('ios-shim enforces bounded iSH concurrency semaphore and thermal throttling to 1', async () => {
  assert.equal(getIshMaxConcurrency({}), 2);
  assert.equal(getIshMaxConcurrency({ GB_IOS_THERMAL_THROTTLE: '1' }), 1);
  assert.equal(getIshMaxConcurrency({ GB_IOS_THERMAL_STATE: 'serious' }), 1);
  assert.equal(getIshMaxConcurrency({ GB_IOS_THERMAL_STATE: 'critical' }), 1);
  assert.equal(getIshMaxConcurrency({ GB_IOS_ISH_MAX_CONCURRENT: '3' }), 3);

  const token = 'test-semaphore-token';
  let inFlight = 0;
  let maxInFlight = 0;
  let totalStarted = 0;

  const server = http.createServer((req, res) => {
    let body = '';
    req.setEncoding('utf8');
    req.on('data', (c) => {
      body += c;
    });
    req.on('end', () => {
      const json = JSON.parse(body || '{}');
      if (req.url === '/v1/ish/exec-stream') {
        totalStarted += 1;
        inFlight += 1;
        if (inFlight > maxInFlight) maxInFlight = inFlight;
        res.writeHead(200, { 'Content-Type': 'application/x-ndjson', Connection: 'close' });
        setTimeout(() => {
          inFlight -= 1;
          const label = json.argv?.[1] || 'ok';
          res.write(`${JSON.stringify({ type: 'stdout', dataBase64: Buffer.from(`${label}\n`).toString('base64') })}\n`);
          res.write(`${JSON.stringify({ type: 'exit', exitCode: 0, signal: null })}\n`);
          res.end();
        }, 55);
        return;
      }
      res.writeHead(200, { 'Content-Type': 'application/json' }).end(JSON.stringify({ ok: true }));
    });
  });

  await new Promise((resolve) => server.listen(0, '127.0.0.1', resolve));
  const { port } = server.address();
  const prevPort = process.env.IOS_NATIVE_RPC_PORT;
  const prevTok = process.env.IOS_NATIVE_RPC_TOKEN;
  try {
    process.env.IOS_NATIVE_RPC_PORT = String(port);
    process.env.IOS_NATIVE_RPC_TOKEN = token;

    // 1. Default maxConcurrent = 2 caps 5 simultaneous spawns at 2 in-flight
    setIshMaxConcurrency(2);
    maxInFlight = 0;
    const batch2 = await Promise.all(
      [1, 2, 3, 4, 5].map((i) => execFilePromise('/bin/echo', [`job-${i}`])),
    );
    assert.equal(maxInFlight, 2, `expected peak concurrency 2, got ${maxInFlight}`);
    for (let i = 0; i < batch2.length; i += 1) {
      assert.equal(batch2[i].err, null);
      assert.equal(batch2[i].stdout, `job-${i + 1}\n`);
    }

    // 2. Thermal-throttled maxConcurrent = 1 serializes all iSH spawns strictly
    setIshMaxConcurrency(1);
    maxInFlight = 0;
    totalStarted = 0;
    const ac = new AbortController();
    const p1 = execFilePromise('/bin/echo', ['first']);
    const p2QueuedCanceled = execFilePromise('/bin/echo', ['canceled-in-queue'], { signal: ac.signal });
    const p3 = execFilePromise('/bin/echo', ['third']);
    // Cancel p2 while it is queued behind p1
    setTimeout(() => ac.abort(), 15);
    const [r1, r2, r3] = await Promise.all([p1, p2QueuedCanceled, p3]);
    assert.equal(maxInFlight, 1, `expected peak concurrency 1 under throttle, got ${maxInFlight}`);
    assert.equal(r1.err, null);
    assert.equal(r1.stdout, 'first\n');
    assert.ok(r2.err);
    assert.equal(r2.err.code, 'ABORT_ERR');
    assert.equal(r2.err.killed, true);
    assert.equal(r3.err, null);
    assert.equal(r3.stdout, 'third\n');
    assert.equal(totalStarted, 2, 'canceled queued command must never be dispatched to iSH');
    assert.deepEqual(getIshConcurrencyState(), { active: 0, queued: 0, maxConcurrent: 1 });
  } finally {
    setIshMaxConcurrency(null);
    if (prevPort === undefined) delete process.env.IOS_NATIVE_RPC_PORT;
    else process.env.IOS_NATIVE_RPC_PORT = prevPort;
    if (prevTok === undefined) delete process.env.IOS_NATIVE_RPC_TOKEN;
    else process.env.IOS_NATIVE_RPC_TOKEN = prevTok;
    await new Promise((resolve) => server.close(resolve));
  }
});

test('GbIshBridge.m and GbNodeMobileBridge.m enforce native concurrency, memory cap, and on-demand timer invariants', () => {
  const ishBridgeSrc = fs.readFileSync(
    path.join(repoRoot, 'app', 'ios', 'LocalPackages', 'GrassBagIosContainer', 'Sources', 'GbIshBridge.m'),
    'utf8',
  );
  const nodeBridgeSrc = fs.readFileSync(
    path.join(repoRoot, 'app', 'ios', 'LocalPackages', 'GrassBagIosContainer', 'Sources', 'GbNodeMobileBridge.m'),
    'utf8',
  );

  // GbIshBridge.m checks
  assert.match(ishBridgeSrc, /static pthread_mutex_t g_spawnMutex = PTHREAD_MUTEX_INITIALIZER;/);
  assert.match(ishBridgeSrc, /gb_ish_destroy_unstarted_task\s*\(/);
  assert.match(ishBridgeSrc, /384ULL \* 1024ULL \* 1024ULL/);
  assert.match(ishBridgeSrc, /\* 0\.30/);
  assert.doesNotMatch(ishBridgeSrc, /\* 0\.72/);
  assert.match(ishBridgeSrc, /1500ULL \* NSEC_PER_MSEC/);
  assert.doesNotMatch(ishBridgeSrc, /250 \* NSEC_PER_MSEC/);
  assert.match(ishBridgeSrc, /dispatch_suspend\(g_memTimer\)/);
  assert.match(ishBridgeSrc, /dispatch_resume\(g_memTimer\)/);
  assert.match(ishBridgeSrc, /UIApplicationDidEnterBackgroundNotification/);
  assert.match(ishBridgeSrc, /UIApplicationWillEnterForegroundNotification/);
  assert.match(ishBridgeSrc, /DISPATCH_SOURCE_TYPE_MEMORYPRESSURE/);

  // GbNodeMobileBridge.m checks
  assert.match(nodeBridgeSrc, /@"--max-old-space-size=128"/);
  assert.match(nodeBridgeSrc, /@"--expose-gc"/);
  assert.doesNotMatch(nodeBridgeSrc, /--max-old-space-size=768/);
});

test('ios-shim parseRipgrepArgs supports attached short flags, -v/--invert-match, and 4 MiB / concurrency 4 defaults', async () => {
  assert.equal(DEFAULT_RG_MAX_FILE_BYTES, 4 * 1024 * 1024);
  assert.equal(RG_FILE_CONCURRENCY, 4);

  const parsed1 = parseRipgrepArgs(['-m5', '-eFOO', '-tjs', '-A2', 'src']);
  assert.equal(parsed1.maxCount, 5);
  assert.deepEqual(parsed1.patterns, ['FOO']);
  assert.deepEqual(parsed1.includeTypes, ['js']);
  assert.deepEqual(parsed1.paths, ['src']);

  const parsed2 = parseRipgrepArgs(['-inm3', '-Tmd', '-v', '-nA2', '-B1', '-C3', 'bar']);
  assert.equal(parsed2.caseMode, 'insensitive');
  assert.equal(parsed2.lineNumber, true);
  assert.equal(parsed2.maxCount, 3);
  assert.deepEqual(parsed2.excludeTypes, ['md']);
  assert.equal(parsed2.invertMatch, true);
  assert.deepEqual(parsed2.patterns, ['bar']);

  const parsed3 = parseRipgrepArgs(['--invert-match', '--max-filesize=10M', '-e-dash']);
  assert.equal(parsed3.invertMatch, true);
  assert.equal(parsed3.maxFileSizeBytes, 10 * 1024 * 1024);
  assert.deepEqual(parsed3.patterns, ['-dash']);

  const parsed4 = parseRipgrepArgs(['-nA', '2', 'needle', 'dir']);
  assert.equal(parsed4.lineNumber, true);
  assert.deepEqual(parsed4.patterns, ['needle']);
  assert.deepEqual(parsed4.paths, ['dir']);

  const tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'gb-ios-rg-flags-'));
  try {
    fs.writeFileSync(path.join(tmp, 'a.js'), 'alpha\nbeta foo\ngamma\nfoo two\n', 'utf8');
    fs.writeFileSync(path.join(tmp, 'b.txt'), 'foo text\n', 'utf8');

    const resAttached = await execFilePromise('rg', ['-n', '-m1', '-eFOO', '-i', '-tjs', '-A2'], { cwd: tmp });
    assert.equal(resAttached.err, null);
    assert.equal(resAttached.stdout.trim(), 'a.js:2:beta foo');

    const resInvert = await execFilePromise('rg', ['-nv', 'foo', 'a.js'], { cwd: tmp });
    assert.equal(resInvert.err, null);
    assert.equal(resInvert.stdout.trim(), '1:alpha\n3:gamma');
  } finally {
    fs.rmSync(tmp, { recursive: true, force: true });
  }
});

test('ios-engine-worker handleWorkerControlMessage handles gc, thermal, and shutdown', () => {
  const replies = [];
  const concurrencyCalls = [];
  const fakeEnv = {};
  let exitedCode = null;
  let gcCount = 0;

  // gc when exposed
  assert.equal(
    handleWorkerControlMessage(
      { type: 'gc', reason: 'pressure', requestId: 'req-1' },
      {
        postMessage: (m) => replies.push(m),
        gcFn: () => () => {
          gcCount += 1;
        },
        memoryUsageFn: () => ({ rss: 1234 }),
      },
    ),
    true,
  );
  assert.equal(gcCount, 1);
  assert.deepEqual(replies.pop(), {
    type: 'gc_result',
    requestId: 'req-1',
    reason: 'pressure',
    invoked: true,
    memoryUsage: { rss: 1234 },
  });

  // gc when unavailable
  handleWorkerControlMessage(
    { type: 'gc', reason: 'pressure', requestId: 'req-2' },
    {
      postMessage: (m) => replies.push(m),
      gcFn: () => undefined,
      memoryUsageFn: () => ({ rss: 5678 }),
    },
  );
  assert.equal(replies.pop().invoked, false);

  // thermal throttle >= 2 -> 1, < 2 -> null (and updates GB_IOS_THERMAL_THROTTLE)
  handleWorkerControlMessage(
    { type: 'thermal', level: 2 },
    {
      postMessage: (m) => replies.push(m),
      setIshMaxConcurrencyFn: (v) => {
        concurrencyCalls.push(v);
        return v ?? 2;
      },
      env: fakeEnv,
    },
  );
  assert.equal(fakeEnv.GB_IOS_THERMAL_THROTTLE, '1');
  assert.deepEqual(replies.pop(), { type: 'thermal_result', level: 2, maxConcurrent: 1 });

  handleWorkerControlMessage(
    { type: 'thermal', level: 0 },
    {
      postMessage: (m) => replies.push(m),
      setIshMaxConcurrencyFn: (v) => {
        concurrencyCalls.push(v);
        return v ?? 2;
      },
      env: fakeEnv,
    },
  );
  assert.equal(fakeEnv.GB_IOS_THERMAL_THROTTLE, '0');
  assert.deepEqual(replies.pop(), { type: 'thermal_result', level: 0, maxConcurrent: 2 });
  assert.deepEqual(concurrencyCalls, [1, null]);

  // shutdown
  handleWorkerControlMessage(
    { type: 'shutdown' },
    {
      exitFn: (c) => {
        exitedCode = c;
      },
    },
  );
  assert.equal(exitedCode, 0);
});

test('ios-ish-subprocess-plugin reuses native rg fast path and iSH concurrency semaphore', async () => {
  const { registerHooks } = await import('node:module');
  const stubUrl =
    'data:text/javascript,' +
    encodeURIComponent(
      'export class SubprocessExecutableNotFoundError extends Error {}\n' +
        'export class SubprocessRuntime { constructor(ctx) { this.ctx = ctx; } }\n' +
        'export function scrubbedParentEnv() { return { PATH: "/usr/bin:/bin" }; }\n',
    );
  const sandboxStubUrl =
    'data:text/javascript,' +
    encodeURIComponent(
      'export class SandboxProvider { constructor(ctx) { this.ctx = ctx; } }\n' +
        'export function writableRoots() { return []; }\n',
    );
  const hook = registerHooks({
    resolve(specifier, context, nextResolve) {
      if (specifier === '@deepseek-ai/dsh-subprocess') {
        return { url: stubUrl, format: 'module', shortCircuit: true };
      }
      if (specifier === '@deepseek-ai/dsh-sandbox') {
        return { url: sandboxStubUrl, format: 'module', shortCircuit: true };
      }
      return nextResolve(specifier, context);
    },
  });

  let inFlight = 0;
  let maxInFlight = 0;
  let rpcHits = 0;
  const server = http.createServer((req, res) => {
    let body = '';
    req.setEncoding('utf8');
    req.on('data', (c) => {
      body += c;
    });
    req.on('end', () => {
      const json = JSON.parse(body || '{}');
      if (req.url === '/v1/ish/exec-stream') {
        rpcHits += 1;
        inFlight += 1;
        if (inFlight > maxInFlight) maxInFlight = inFlight;
        res.writeHead(200, { 'Content-Type': 'application/x-ndjson', Connection: 'close' });
        setTimeout(() => {
          inFlight -= 1;
          const label = json.argv?.[1] || 'ok';
          res.write(`${JSON.stringify({ type: 'stdout', dataBase64: Buffer.from(`${label}\n`).toString('base64') })}\n`);
          res.write(`${JSON.stringify({ type: 'exit', exitCode: 0, signal: null })}\n`);
          res.end();
        }, 45);
        return;
      }
      res.writeHead(200, { 'Content-Type': 'application/json' }).end(JSON.stringify({ ok: true }));
    });
  });
  await new Promise((resolve) => server.listen(0, '127.0.0.1', resolve));
  const { port } = server.address();

  const tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'gb-ios-subproc-plugin-'));
  const prevPort = process.env.IOS_NATIVE_RPC_PORT;
  const prevTok = process.env.IOS_NATIVE_RPC_TOKEN;
  try {
    fs.writeFileSync(path.join(tmp, 'sample.txt'), 'hello plugin\nworld\n', 'utf8');
    process.env.IOS_NATIVE_RPC_PORT = String(port);
    process.env.IOS_NATIVE_RPC_TOKEN = 'subproc-test-token';

    const { GrassBagIosIshSubprocessRuntime } = await import(`./ios-ish-subprocess-plugin.mjs?t=${Date.now()}`);
    const runtime = new GrassBagIosIshSubprocessRuntime({ effect() {} });

    // 1. rg must hit native fast path with 0 iSH RPC hits
    const rgHandle = runtime.spawn({
      argv: ['rg', '-n', 'hello', 'sample.txt'],
      cwd: tmp,
    });
    const rgOutcome = await rgHandle.done;
    assert.equal(rgOutcome.exitCode, 0);
    assert.equal(rgHandle.readStdout(0).text.trim(), '1:hello plugin');
    assert.equal(rpcHits, 0, 'subprocess plugin rg must not hit iSH RPC');

    // 2. Non-rg commands share acquireIshSlot semaphore (maxConcurrent = 1)
    setIshMaxConcurrency(1);
    const ac = new AbortController();
    const h1 = runtime.spawn({ argv: ['/bin/echo', 'one'], cwd: tmp });
    const h2 = runtime.spawn({ argv: ['/bin/echo', 'two-cancel'], cwd: tmp, signal: ac.signal });
    const h3 = runtime.spawn({ argv: ['/bin/echo', 'three'], cwd: tmp });
    setTimeout(() => ac.abort(), 12);
    const [o1, o2, o3] = await Promise.all([h1.done, h2.done, h3.done]);
    assert.equal(maxInFlight, 1);
    assert.equal(o1.exitCode, 0);
    assert.equal(h1.readStdout(0).text.trim(), 'one');
    assert.equal(o2.exitCode, null);
    assert.equal(o2.signal, 'SIGTERM');
    assert.equal(o3.exitCode, 0);
    assert.equal(h3.readStdout(0).text.trim(), 'three');
    assert.equal(rpcHits, 2, 'canceled queued subprocess must never hit iSH RPC');
    assert.deepEqual(getIshConcurrencyState(), { active: 0, queued: 0, maxConcurrent: 1 });
  } finally {
    setIshMaxConcurrency(null);
    hook.deregister();
    if (prevPort === undefined) delete process.env.IOS_NATIVE_RPC_PORT;
    else process.env.IOS_NATIVE_RPC_PORT = prevPort;
    if (prevTok === undefined) delete process.env.IOS_NATIVE_RPC_TOKEN;
    else process.env.IOS_NATIVE_RPC_TOKEN = prevTok;
    fs.rmSync(tmp, { recursive: true, force: true });
    await new Promise((resolve) => server.close(resolve));
  }
});

test('ios-node-supervisor startEngineWorker validates config, enforces generation fence, and stopActiveWorker clears killTimer', async () => {
  const tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'gb-ios-sup-gen-'));
  const makeCfg = (name) => ({
    homeDir: path.join(tmp, `${name}-home`),
    dshHome: path.join(tmp, `${name}-dsh`),
    engineDir: path.join(tmp, `${name}-engine`),
    bridgeToken: 'tok',
  });

  const createdWorkers = [];
  class FakeWorker extends EventEmitter {
    constructor(entry, opts) {
      super();
      this.entry = entry;
      this.opts = opts;
      this.stdout = null;
      this.stderr = null;
      this.terminateCount = 0;
      this.shutdownMessages = 0;
      this.shutdownDelayMs = opts?.workerData?._shutdownDelayMs ?? 15;
      this.ignoreShutdown = Boolean(opts?.workerData?._ignoreShutdown);
      createdWorkers.push(this);
      if (typeof opts?.workerData?._onConstruct === 'function') {
        opts.workerData._onConstruct(this);
      }
    }
    postMessage(msg) {
      if (msg?.type === 'shutdown') {
        this.shutdownMessages += 1;
        if (!this.ignoreShutdown) {
          setTimeout(() => this.emit('exit', 0), this.shutdownDelayMs);
        }
      }
    }
    terminate() {
      this.terminateCount += 1;
      setImmediate(() => this.emit('exit', 1));
      return Promise.resolve(1);
    }
  }

  try {
    // 1. Missing required fields rejected with 400 before touching active worker
    await assert.rejects(
      () => startEngineWorker({}, { WorkerCtor: FakeWorker }),
      (err) => err.statusCode === 400 && /homeDir/.test(err.message),
    );
    await assert.rejects(
      () => startEngineWorker({ homeDir: tmp }, { WorkerCtor: FakeWorker }),
      (err) => err.statusCode === 400 && /dshHome/.test(err.message),
    );
    assert.equal(createdWorkers.length, 0);

    // 2. Start initial worker (w0), then race two concurrent startEngineWorker calls while w0 shuts down
    const r0 = await startEngineWorker({ ...makeCfg('w0'), _shutdownDelayMs: 40 }, { WorkerCtor: FakeWorker });
    assert.equal(r0.ok, true);
    const w0 = createdWorkers[0];

    const [r1, r2] = await Promise.all([
      startEngineWorker(makeCfg('w1'), { WorkerCtor: FakeWorker }),
      startEngineWorker(makeCfg('w2'), { WorkerCtor: FakeWorker }),
    ]);
    assert.equal(r1.ok, false);
    assert.equal(r1.superseded, true);
    assert.equal(r2.ok, true);
    assert.equal(w0.shutdownMessages, 1, 'initial worker should only be shut down once');
    assert.equal(createdWorkers.length, 2, 'superseded start must not spawn an orphan Worker');

    // 3. stopActiveWorker clears killTimer on normal exit (no spurious terminate after killTimeoutMs)
    const wActive = createdWorkers[1];
    await stopActiveWorker({ killTimeoutMs: 60 });
    await new Promise((r) => setTimeout(r, 90));
    assert.equal(wActive.shutdownMessages, 1);
    assert.equal(wActive.terminateCount, 0, 'normal exit must clear killTimer and avoid terminate()');

    // 4. Hung worker ignoring shutdown is terminated once when killTimer fires
    const rHung = await startEngineWorker({ ...makeCfg('whung'), _ignoreShutdown: true }, { WorkerCtor: FakeWorker });
    assert.equal(rHung.ok, true);
    const wHung = createdWorkers[2];
    await stopActiveWorker({ killTimeoutMs: 40 });
    await new Promise((r) => setTimeout(r, 60));
    assert.equal(wHung.terminateCount, 1, 'hung worker must be force-terminated once');

    // 5. Generation mismatch detected immediately after new Worker() triggers immediate terminate()
    const rRace = await startEngineWorker(
      {
        ...makeCfg('wrace'),
        _onConstruct: () => {
          // Simulate a concurrent stop arriving during construction
          stopActiveWorker({ killTimeoutMs: 40 });
        },
      },
      { WorkerCtor: FakeWorker },
    );
    assert.equal(rRace.ok, false);
    assert.equal(rRace.superseded, true);
    const wRace = createdWorkers[3];
    assert.equal(wRace.terminateCount, 1, 'superseded constructed worker must be terminated immediately');
  } finally {
    await stopActiveWorker({ killTimeoutMs: 50 });
    fs.rmSync(tmp, { recursive: true, force: true });
  }
});

test('ios-node-supervisor readJsonBody handles aborted/close/invalid JSON (400) and /v1/worker/install-dsh avoids 409 deadlock', async () => {
  // 1. Direct unit tests for readJsonBody
  const abortedReq = new EventEmitter();
  const pAbort = readJsonBody(abortedReq);
  abortedReq.emit('data', Buffer.from('{"partial":'));
  abortedReq.emit('aborted');
  await assert.rejects(pAbort, (err) => err.aborted === true && err.code === 'ECONNRESET');

  const closedReq = new EventEmitter();
  closedReq.complete = false;
  const pClose = readJsonBody(closedReq);
  closedReq.emit('data', Buffer.from('{"partial":'));
  closedReq.emit('close');
  await assert.rejects(pClose, (err) => err.aborted === true && err.code === 'ECONNRESET');

  const badJsonReq = new EventEmitter();
  const pBad = readJsonBody(badJsonReq);
  badJsonReq.emit('data', Buffer.from('{not-json'));
  badJsonReq.emit('end');
  await assert.rejects(pBad, (err) => err.statusCode === 400);

  // 2. HTTP integration tests for 400 on bad JSON & /v1/worker/install-dsh mid-body disconnect recovery
  const token = 'r18-install-deadlock-token';
  let installCalls = 0;
  const server = createSupervisorServer(token, {
    onEvent: () => {},
    installDsh: async ({ version, stageDir }) => {
      installCalls += 1;
      return { ok: true, version, stageDir };
    },
  });
  await new Promise((resolve) => server.listen(0, '127.0.0.1', resolve));
  const { port } = server.address();
  const base = `http://127.0.0.1:${port}`;
  const headers = { authorization: `Bearer ${token}`, 'content-type': 'application/json' };

  try {
    // Malformed JSON -> 400 (not 500)
    const badRes = await fetch(`${base}/v1/worker/thermal`, {
      method: 'POST',
      headers,
      body: '{invalid-json',
    });
    assert.equal(badRes.status, 400);

    // Missing homeDir on /v1/worker/start -> 400
    const missingCfgRes = await fetch(`${base}/v1/worker/start`, {
      method: 'POST',
      headers,
      body: JSON.stringify({}),
    });
    assert.equal(missingCfgRes.status, 400);

    // Abruptly disconnect raw TCP client mid-body on /v1/worker/install-dsh
    await new Promise((resolve, reject) => {
      const sock = net.connect({ host: '127.0.0.1', port }, () => {
        sock.write(
          `POST /v1/worker/install-dsh HTTP/1.1\r\n` +
            `Host: 127.0.0.1:${port}\r\n` +
            `Authorization: Bearer ${token}\r\n` +
            `Content-Type: application/json\r\n` +
            `Content-Length: 200\r\n` +
            `\r\n` +
            `{"version":"1.2.3","stageDir":"/tmp/half`,
        );
        setTimeout(() => {
          sock.destroy();
          resolve();
        }, 30);
      });
      sock.on('error', reject);
    });
    await new Promise((r) => setTimeout(r, 40));

    // Invalid install payload (400) must also never leak activeInstall
    const badInstall = await fetch(`${base}/v1/worker/install-dsh`, {
      method: 'POST',
      headers,
      body: JSON.stringify({ version: '1.2.3' }),
    });
    assert.equal(badInstall.status, 400);

    // Subsequent valid install MUST succeed with 200 (not 409 install_in_progress!)
    const okInstall = await fetch(`${base}/v1/worker/install-dsh`, {
      method: 'POST',
      headers,
      body: JSON.stringify({ version: '1.2.3', stageDir: '/tmp/stage' }),
    });
    assert.equal(okInstall.status, 200);
    const okBody = await okInstall.json();
    assert.equal(okBody.ok, true);
    assert.equal(installCalls, 1);

    const healthRes = await fetch(`${base}/v1/health`, { headers: { authorization: `Bearer ${token}` } });
    const health = await healthRes.json();
    assert.equal(health.installInProgress, false);
  } finally {
    await new Promise((resolve) => server.close(resolve));
  }
});

test('ios-node-supervisor runInlineNodeScript injects bounded resourceLimits into inline Worker', async () => {
  assert.deepEqual(resolveInlineWorkerResourceLimits({ env: {} }), {
    maxOldGenerationSizeMb: DEFAULT_INLINE_MAX_OLD_MB,
    maxYoungGenerationSizeMb: DEFAULT_INLINE_MAX_YOUNG_MB,
  });
  assert.deepEqual(
    resolveInlineWorkerResourceLimits({
      env: { GB_IOS_INLINE_WORKER_MAX_OLD_MB: '9999', GB_IOS_INLINE_WORKER_MAX_YOUNG_MB: '1' },
    }),
    {
      maxOldGenerationSizeMb: MAX_INLINE_MAX_OLD_MB,
      maxYoungGenerationSizeMb: 8,
    },
  );
  assert.deepEqual(
    resolveInlineWorkerResourceLimits({
      resourceLimits: { maxOldGenerationSizeMb: 10, maxYoungGenerationSizeMb: 999 },
    }),
    {
      maxOldGenerationSizeMb: MIN_INLINE_MAX_OLD_MB,
      maxYoungGenerationSizeMb: 32,
    },
  );

  const res = await runInlineNodeScript({
    argv: ['-p', "JSON.stringify(require('node:worker_threads').resourceLimits)"],
    resourceLimits: { maxOldGenerationSizeMb: 96, maxYoungGenerationSizeMb: 16 },
    timeoutMs: 10_000,
  });
  assert.equal(res.ok, true, res.stderr);
  assert.equal(res.exitCode, 0);
  const limits = JSON.parse(res.stdout.trim());
  assert.equal(limits.maxOldGenerationSizeMb, 96);
  assert.equal(limits.maxYoungGenerationSizeMb, 16);
});

test('ios-ish-rpc postNativeJson enforces response size cap and handles premature close, and spawnIshCommand.kill converges done', async () => {
  assert.equal(MAX_NATIVE_JSON_RESPONSE_BYTES, 2 * 1024 * 1024);

  const openStreams = [];
  const server = http.createServer((req, res) => {
    let body = '';
    req.setEncoding('utf8');
    req.on('data', (c) => {
      body += c;
    });
    req.on('end', () => {
      if (req.url === '/v1/test/oversize') {
        res.writeHead(200, { 'Content-Type': 'application/json' });
        res.end(JSON.stringify({ data: 'x'.repeat(8 * 1024) }));
        return;
      }
      if (req.url === '/v1/test/premature-close') {
        res.writeHead(200, { 'Content-Type': 'application/json', 'Content-Length': '500' });
        res.write('{"partial":true');
        setTimeout(() => {
          res.socket?.destroy();
        }, 15);
        return;
      }
      if (req.url === '/v1/ish/exec-stream') {
        openStreams.push(res);
        res.writeHead(200, { 'Content-Type': 'application/x-ndjson' });
        res.write(`${JSON.stringify({ type: 'stdout', dataBase64: Buffer.from('alive\n').toString('base64') })}\n`);
        // Intentionally never ends stream to test kill() convergence
        return;
      }
      if (req.url === '/v1/ish/kill') {
        // Intentionally ignore kill and do not close exec-stream
        res.writeHead(200, { 'Content-Type': 'application/json' }).end(JSON.stringify({ ok: true }));
        return;
      }
      res.writeHead(404).end();
    });
  });

  await new Promise((resolve) => server.listen(0, '127.0.0.1', resolve));
  const { port } = server.address();
  const prevPort = process.env.IOS_NATIVE_RPC_PORT;
  const prevTok = process.env.IOS_NATIVE_RPC_TOKEN;
  try {
    process.env.IOS_NATIVE_RPC_PORT = String(port);
    process.env.IOS_NATIVE_RPC_TOKEN = 'rpc-hardening-token';

    // 1. Oversized JSON response rejected with ERR_RESPONSE_TOO_LARGE
    await assert.rejects(
      () => postNativeJson('/v1/test/oversize', {}, 5_000, { maxResponseBytes: 1024 }),
      (err) => err.code === 'ERR_RESPONSE_TOO_LARGE',
    );

    // 2. Prematurely closed response rejected with ECONNRESET instead of hanging
    await assert.rejects(
      () => postNativeJson('/v1/test/premature-close', {}, 5_000),
      (err) => err.code === 'ECONNRESET' || /closed|socket hang up/i.test(err.message),
    );

    // 3. spawnIshCommand.kill('SIGTERM') converges done via abortTimer even when stream ignores kill
    const hTerm = spawnIshCommand({
      argv: ['/bin/sleep', '60'],
      cwd: os.tmpdir(),
      env: {},
      abortGraceMs: 60,
    });
    setTimeout(() => hTerm.kill('SIGTERM'), 20);
    const outTerm = await hTerm.done;
    assert.deepEqual(outTerm, { exitCode: null, signal: 'SIGTERM' });

    // 4. spawnIshCommand.kill('SIGKILL') destroys req and converges done promptly
    const hKill = spawnIshCommand({
      argv: ['/bin/sleep', '60'],
      cwd: os.tmpdir(),
      env: {},
      abortGraceMs: 300,
    });
    setTimeout(() => hKill.kill('SIGKILL'), 20);
    const outKill = await hKill.done;
    assert.deepEqual(outKill, { exitCode: null, signal: 'SIGKILL' });
  } finally {
    for (const r of openStreams) {
      try {
        r.destroy();
      } catch {}
    }
    if (prevPort === undefined) delete process.env.IOS_NATIVE_RPC_PORT;
    else process.env.IOS_NATIVE_RPC_PORT = prevPort;
    if (prevTok === undefined) delete process.env.IOS_NATIVE_RPC_TOKEN;
    else process.env.IOS_NATIVE_RPC_TOKEN = prevTok;
    await new Promise((resolve) => server.close(resolve));
  }
});
