import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import http from 'node:http';
import os from 'node:os';
import path from 'node:path';
import { execFileSync } from 'node:child_process';
import { fileURLToPath } from 'node:url';
import { executeIosBuiltinArgv, executeIosShellScript, isBuiltinCommand } from '../runtime/shims/ios/ios-builtin-commands.mjs';

const ROOT_DIR = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const BUILD_VENDORS_SH = path.join(ROOT_DIR, 'runtime/scripts/build-ios-vendors.sh');
const PODSPEC_PATH = path.join(
  ROOT_DIR,
  'app/ios/LocalPackages/GrassBagIosContainer/GrassBagIosContainer.podspec',
);
const PODFILE_PATH = path.join(ROOT_DIR, 'app/ios/Podfile');
const SOURCES_DIR = path.join(ROOT_DIR, 'app/ios/LocalPackages/GrassBagIosContainer/Sources');
const PYTHON_BRIDGE_H = path.join(SOURCES_DIR, 'include/GbPythonBridge.h');
const PYTHON_BRIDGE_M = path.join(SOURCES_DIR, 'GbPythonBridge.m');
const ISH_BRIDGE_H = path.join(SOURCES_DIR, 'include/GbIshBridge.h');
const NODE_BRIDGE_H = path.join(SOURCES_DIR, 'include/GbNodeMobileBridge.h');
const HTTP_SERVER_SWIFT = path.join(SOURCES_DIR, 'IosLocalHttpServer.swift');

function parseDryRun(args) {
  const out = execFileSync('bash', [BUILD_VENDORS_SH, ...args, '--dry-run'], {
    encoding: 'utf8',
    stdio: ['ignore', 'pipe', 'pipe'],
  });
  const map = {};
  for (const line of out.trim().split('\n')) {
    const eq = line.indexOf('=');
    if (eq > 0) {
      map[line.slice(0, eq)] = line.slice(eq + 1);
    }
  }
  return map;
}

function getIosSimSdkPath() {
  if (process.platform !== 'darwin') return null;
  try {
    const out = execFileSync('xcrun', ['--sdk', 'iphonesimulator', '--show-sdk-path'], {
      encoding: 'utf8',
      stdio: ['ignore', 'pipe', 'ignore'],
    }).trim();
    return out || null;
  } catch {
    return null;
  }
}

test('build-ios-vendors.sh pins PEP 730 Python-Apple-support with SHA-256, stdlib pruning, and --with-python/--skip-python', () => {
  const script = fs.readFileSync(BUILD_VENDORS_SH, 'utf8');
  assert.match(script, /PYTHON_VERSION="3\.13\.17"/);
  assert.match(script, /PYTHON_SUPPORT_TAG="3\.13-b19"/);
  assert.match(script, /PYTHON_SUPPORT_SHA256="[0-9a-f]{64}"/);
  assert.match(script, /beeware\/Python-Apple-support\/releases\/download/);
  assert.match(script, /\$PY_STDLIB_OUT\/test/);
  assert.match(script, /\$PY_STDLIB_OUT\/idlelib/);
  assert.match(script, /\$PY_STDLIB_OUT\/tkinter/);
  assert.match(script, /\$PY_STDLIB_OUT\/ensurepip/);
  assert.match(script, /__pycache__/);

  assert.equal(parseDryRun(['--with-python']).SKIP_PYTHON, '0');
  assert.equal(parseDryRun(['--with-python']).GRASSBAG_HAS_PYTHON, '1');
  assert.equal(parseDryRun(['--skip-python']).SKIP_PYTHON, '1');
  assert.equal(parseDryRun(['--skip-python']).GRASSBAG_HAS_PYTHON, '0');
  assert.equal(parseDryRun(['--with-python', '--skip-python']).SKIP_PYTHON, '1');
  assert.equal(parseDryRun(['--skip-python', '--with-python']).SKIP_PYTHON, '0');

  const help = execFileSync('bash', [BUILD_VENDORS_SH, '--help'], { encoding: 'utf8' });
  assert.match(help, /--with-python/);
  assert.match(help, /--skip-python/);
});

test('GrassBagIosContainer.podspec and Podfile embed Python.xcframework lazily without eager linking', () => {
  const podspec = fs.readFileSync(PODSPEC_PATH, 'utf8');
  assert.match(podspec, /Vendor', 'Python\.xcframework'/);
  assert.match(podspec, /vendored_frameworks << 'Vendor\/Python\.xcframework'/);
  assert.match(podspec, /preprocessor_defs << 'GRASSBAG_HAS_PYTHON=1'/);
  assert.match(podspec, /GrassBagIosPython/);
  assert.equal(
    /-weak_framework\s+Python|-framework\s+Python/.test(podspec),
    false,
    'Podspec must never eagerly link Python.framework',
  );

  const podfile = fs.readFileSync(PODFILE_PATH, 'utf8');
  assert.match(podfile, /\(\?:NodeMobile\|Python\)/);
  assert.match(podfile, /'Python'/);
});

test('GbPythonBridge.{h,m} enforces lazy dlopen, GIL serialization, timeout interrupt, sandbox confinement, and zero Python.h include', () => {
  const header = fs.readFileSync(PYTHON_BRIDGE_H, 'utf8');
  const impl = fs.readFileSync(PYTHON_BRIDGE_M, 'utf8');

  assert.match(header, /@interface GbPythonBridge : NSObject/);
  assert.match(header, /statusDictionary/);
  assert.match(header, /executeRequest:/);

  // Never eagerly include Python.h (must compile when Python.xcframework is absent)
  assert.equal(/#(?:include|import)\s*[<"]Python\.h[>"]/.test(impl), false);
  // Lazy dlopen + dlsym Stable ABI symbols
  assert.match(impl, /dlopen\(/);
  assert.match(impl, /RTLD_NOW \| RTLD_GLOBAL/);
  assert.match(impl, /"Py_InitializeEx"/);
  assert.match(impl, /"PyGILState_Ensure"/);
  assert.match(impl, /"PyGILState_Release"/);
  assert.match(impl, /"PyErr_SetInterrupt"/);
  assert.match(impl, /"PyRun_SimpleString"/);
  // Serial queue + timeout timer + sandbox root confinement
  assert.match(impl, /DISPATCH_QUEUE_SERIAL/);
  assert.match(impl, /DISPATCH_SOURCE_TYPE_TIMER/);
  assert.match(impl, /gb_path_within_roots/);
  assert.match(impl, /outside sandbox root/);
  // Clear Chinese degradation message when Python.xcframework is missing
  assert.match(impl, /当前安装包未内嵌原生 Python 3 运行时/);
});

test('GbPythonBridge.m releases main GIL via PyEval_SaveThread, guards timeout with _Atomic BOOL, clears residual SIGINT, and caps output at 2 MiB', () => {
  const impl = fs.readFileSync(PYTHON_BRIDGE_M, 'utf8');

  // 1. PyEval_SaveThread symbol loading and one-time main GIL release after initialize_ex(0)
  assert.match(impl, /typedef\s+void\s*\*\(\*gb_py_eval_save_thread_fn\)\(void\);/);
  assert.match(impl, /GB_LOAD_PY_SYM\(\s*eval_save_thread\s*,\s*"PyEval_SaveThread"\s*,\s*gb_py_eval_save_thread_fn\s*\)/);
  assert.match(impl, /BOOL\s+_mainGilReleased;/);
  assert.match(impl, /_api\.eval_save_thread\(\)/);
  const initIdx = impl.indexOf('_api.initialize_ex(0);');
  const saveThreadIdx = impl.indexOf('_api.eval_save_thread()');
  assert.ok(initIdx > 0 && saveThreadIdx > initIdx, 'PyEval_SaveThread must be called after Py_InitializeEx(0)');

  // 2. Atomic timeout & completion flags with no unsynchronized __block BOOL didTimeout
  assert.match(impl, /#include\s*<stdatomic\.h>/);
  assert.match(impl, /_Atomic\s+BOOL\s+didTimeout;/);
  assert.match(impl, /_Atomic\s+BOOL\s+finished;/);
  assert.equal(/__block\s+BOOL\s+didTimeout/.test(impl), false, 'didTimeout must not be an unsynchronized __block BOOL');
  assert.match(impl, /dispatch_sync\(self->_timerQueue,\s*\^\{\}\);/);
  assert.match(impl, /"PyErr_CheckSignals"/);
  const clearCalls = impl.match(/gb_clear_pending_python_interrupt\(&self->_api\);/g) || [];
  assert.ok(
    clearCalls.length >= 2,
    'residual SIGINT must be cleared both before and after execution while holding the GIL',
  );

  // 3. Hard 2 MiB stdout/stderr cap with Chinese truncation notice
  assert.match(impl, /_GB_MAX_OUTPUT_BYTES\s*=\s*2\s*\*\s*1024\s*\*\s*1024/);
  assert.match(impl, /\[输出已截断：超过 2 MiB 上限\]/);
  assert.match(impl, /class _GbLimitedBuffer\(io\.BytesIO\):/);
});

test('embedded _gb_py_harness enforces 2 MiB cap on stdout, stderr, and buffer writes with UTF-8 safety', (t) => {
  let hasPython3 = false;
  try {
    execFileSync('python3', ['--version'], { stdio: 'ignore' });
    hasPython3 = true;
  } catch {
    hasPython3 = false;
  }
  if (!hasPython3) {
    t.skip('python3 not available on this host');
    return;
  }

  const impl = fs.readFileSync(PYTHON_BRIDGE_M, 'utf8');
  const startMarker = 'static const char *const kGbPythonHarnessSource =\n';
  const startIdx = impl.indexOf(startMarker);
  assert.ok(startIdx > 0, 'kGbPythonHarnessSource marker must exist');
  const endIdx = impl.indexOf(';\n', startIdx + startMarker.length);
  assert.ok(endIdx > startIdx, 'kGbPythonHarnessSource terminator must exist');

  // Reconstruct the C string literal lines into Python source.
  const rawBlock = impl.slice(startIdx + startMarker.length, endIdx);
  const pyHarness = rawBlock
    .split('\n')
    .map((line) => line.trim())
    .filter((line) => line.startsWith('"') && line.endsWith('"'))
    .map((line) => JSON.parse(line))
    .join('');

  const driver = [
    pyHarness,
    'import json, sys',
    'harness = sys.modules["_gb_py_harness"]',
    'LIMIT = 2 * 1024 * 1024',
    // 1) Normal small output is not truncated
    'r_ok = json.loads(harness.exec_request(json.dumps({"args": ["-c", "print(\'hello\')"]})))',
    'assert r_ok["exitCode"] == 0 and r_ok["stdout"] == "hello\\n" and r_ok["stderr"] == ""',
    // 2) Oversized stdout (3 MiB) is truncated to <= 2 MiB + notice
    'r_out = json.loads(harness.exec_request(json.dumps({"args": ["-c", "print(\'A\' * (3 * 1024 * 1024))"]})))',
    'assert r_out["exitCode"] == 0',
    'assert "[输出已截断：超过 2 MiB 上限]" in r_out["stdout"]',
    'assert len(r_out["stdout"].encode("utf-8")) <= LIMIT + 128',
    'assert r_out["stderr"] == ""',
    // 3) Oversized stderr (3 MiB) is independently capped
    'r_err = json.loads(harness.exec_request(json.dumps({"args": ["-c", "import sys; sys.stderr.write(\'E\' * (3 * 1024 * 1024))"]})))',
    'assert r_err["exitCode"] == 0',
    'assert "[输出已截断：超过 2 MiB 上限]" in r_err["stderr"]',
    'assert len(r_err["stderr"].encode("utf-8")) <= LIMIT + 128',
    // 4) Oversized raw buffer write is capped
    'r_buf = json.loads(harness.exec_request(json.dumps({"args": ["-c", "import sys; sys.stdout.buffer.write(b\'B\' * (3 * 1024 * 1024))"]})))',
    'assert r_buf["exitCode"] == 0',
    'assert "[输出已截断：超过 2 MiB 上限]" in r_buf["stdout"]',
    'assert len(r_buf["stdout"].encode("utf-8")) <= LIMIT + 128',
    // 5) Multi-byte UTF-8 boundary does not error or exceed cap
    'r_utf8 = json.loads(harness.exec_request(json.dumps({"args": ["-c", "import sys; sys.stdout.write(\'汉\' * (1024 * 1024))"]})))',
    'assert r_utf8["exitCode"] == 0',
    'assert "[输出已截断：超过 2 MiB 上限]" in r_utf8["stdout"]',
    'assert len(r_utf8["stdout"].encode("utf-8")) <= LIMIT + 128',
    'print("PY_HARNESS_CAP_OK")',
  ].join('\n');

  const out = execFileSync('python3', ['-c', driver], { encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe'] });
  assert.match(out, /PY_HARNESS_CAP_OK/);
});

test('IosLocalHttpServer.swift exposes /v1/python/status and /v1/python/exec strictly behind Bearer authentication', () => {
  const src = fs.readFileSync(HTTP_SERVER_SWIFT, 'utf8');
  const authIdx = src.indexOf('Self.constantTimeEqual(auth, expectedAuth)');
  const routeIdx = src.indexOf('Self.handlePythonRoute(req, clientFd: fd)');
  assert.ok(authIdx > 0);
  assert.ok(routeIdx > authIdx, '/v1/python/* dispatch must happen after Bearer auth');
  assert.match(src, /"\/v1\/python\/status"/);
  assert.match(src, /"\/v1\/python\/exec"/);
  assert.match(src, /NSClassFromString\("GbPythonBridge"\)/);
});

test('macOS/Xcode syntax check for GbPythonBridge.m and Swift typecheck with GbPythonBridge.h', (t) => {
  const sdk = getIosSimSdkPath();
  if (!sdk) {
    t.skip('Xcode iphonesimulator SDK not available on this host');
    return;
  }

  execFileSync(
    'xcrun',
    [
      '--sdk',
      'iphonesimulator',
      'clang',
      '-fsyntax-only',
      '-fobjc-arc',
      '-arch',
      'arm64',
      '-mios-simulator-version-min=15.0',
      '-Wall',
      '-Wextra',
      `-I${SOURCES_DIR}`,
      PYTHON_BRIDGE_M,
    ],
    { stdio: 'pipe' },
  );

  const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), 'gb-ios-py-typecheck-'));
  const bridgingHeader = path.join(tmpDir, 'bridging.h');
  try {
    fs.writeFileSync(
      bridgingHeader,
      `#import "${ISH_BRIDGE_H}"\n#import "${NODE_BRIDGE_H}"\n#import "${PYTHON_BRIDGE_H}"\n`,
      'utf8',
    );
    const swiftFiles = fs
      .readdirSync(SOURCES_DIR)
      .filter((f) => f.endsWith('.swift'))
      .map((f) => path.join(SOURCES_DIR, f));

    execFileSync(
      'xcrun',
      [
        '--sdk',
        'iphonesimulator',
        'swiftc',
        '-typecheck',
        '-target',
        'arm64-apple-ios15.0-simulator',
        '-sdk',
        sdk,
        '-import-objc-header',
        bridgingHeader,
        '-Xcc',
        '-DGRASSBAG_HAS_ISH=0',
        ...swiftFiles,
      ],
      { stdio: 'pipe' },
    );
  } finally {
    fs.rmSync(tmpDir, { recursive: true, force: true });
  }
});

test('end-to-end python3 builtin pipeline, script, env scrubbing, and degradation against mock /v1/python/exec', async () => {
  assert.equal(isBuiltinCommand('python'), true);
  assert.equal(isBuiltinCommand('python3'), true);

  const tmp = fs.realpathSync(fs.mkdtempSync(path.join(os.tmpdir(), 'gb-py-e2e-')));
  const token = 'e2e-py-secret-token';
  let capturedEnv = null;

  const server = http.createServer((req, res) => {
    if (req.headers.authorization !== `Bearer ${token}`) {
      res.writeHead(401, { 'content-type': 'application/json' });
      res.end(JSON.stringify({ ok: false, error: 'unauthorized' }));
      return;
    }
    const chunks = [];
    req.on('data', (c) => chunks.push(c));
    req.on('end', () => {
      const payload = JSON.parse(Buffer.concat(chunks).toString('utf8') || '{}');
      capturedEnv = payload.env;
      const stdin = payload.stdinBase64 ? Buffer.from(payload.stdinBase64, 'base64').toString('utf8') : '';
      res.writeHead(200, { 'content-type': 'application/json' });
      if (req.url === '/v1/python/exec' && payload.args?.[0] === '-m' && payload.args?.[1] === 'json.tool') {
        res.end(
          JSON.stringify({
            ok: true,
            available: true,
            exitCode: 0,
            stdout: `${JSON.stringify(JSON.parse(stdin), null, 4)}\n`,
            stderr: '',
          }),
        );
        return;
      }
      res.end(JSON.stringify({ ok: true, available: true, exitCode: 0, stdout: 'ok\n', stderr: '' }));
    });
  });

  await new Promise((resolve) => server.listen(0, '127.0.0.1', resolve));
  const { port } = server.address();

  try {
    const res = await executeIosShellScript(`echo '{"k":123}' | python3 -m json.tool`, {
      cwd: tmp,
      env: {
        IOS_NATIVE_RPC_PORT: String(port),
        IOS_NATIVE_RPC_TOKEN: token,
        CUSTOM_FLAG: 'yes',
      },
    });
    assert.equal(res.exitCode, 0);
    assert.deepEqual(JSON.parse(res.stdout.toString('utf8')), { k: 123 });
    assert.equal(capturedEnv.CUSTOM_FLAG, 'yes');
    assert.equal(capturedEnv.IOS_NATIVE_RPC_TOKEN, undefined, 'RPC token must be scrubbed from forwarded Python env');

    const directRes = await executeIosBuiltinArgv(['python3', '-c', 'print(1)'], {
      cwd: tmp,
      env: {
        IOS_NATIVE_RPC_PORT: String(port),
        IOS_NATIVE_RPC_TOKEN: token,
      },
    });
    assert.equal(directRes.handled, true);
    assert.equal(directRes.exitCode, 0);
    assert.equal(directRes.stdout.toString('utf8'), 'ok\n');
  } finally {
    fs.rmSync(tmp, { recursive: true, force: true });
    await new Promise((resolve) => server.close(resolve));
  }
});

test('embedded _gb_py_harness isolates host sensitive os.environ keys during _gb_exec and restores unconditionally in finally (R54-A1)', (t) => {
  let hasPython3 = false;
  try {
    execFileSync('python3', ['--version'], { stdio: 'ignore' });
    hasPython3 = true;
  } catch {
    hasPython3 = false;
  }
  if (!hasPython3) {
    t.skip('python3 not available on this host');
    return;
  }

  const impl = fs.readFileSync(PYTHON_BRIDGE_M, 'utf8');
  const startMarker = 'static const char *const kGbPythonHarnessSource =\n';
  const startIdx = impl.indexOf(startMarker);
  assert.ok(startIdx > 0, 'kGbPythonHarnessSource marker must exist');
  const endIdx = impl.indexOf(';\n', startIdx + startMarker.length);
  assert.ok(endIdx > startIdx, 'kGbPythonHarnessSource terminator must exist');

  const rawBlock = impl.slice(startIdx + startMarker.length, endIdx);
  const pyHarness = rawBlock
    .split('\n')
    .map((line) => line.trim())
    .filter((line) => line.startsWith('"') && line.endsWith('"'))
    .map((line) => JSON.parse(line))
    .join('');

  const driver = [
    pyHarness,
    'import json, os, sys',
    'harness = sys.modules["_gb_py_harness"]',
    'host_secrets = {',
    '    "IOS_NATIVE_RPC_TOKEN": "host-rpc-secret",',
    '    "IOS_NATIVE_RPC_PORT": "18888",',
    '    "IOS_SUPERVISOR_TOKEN": "host-sup-secret",',
    '    "GRASSBAG_IOS_SUPERVISOR_TOKEN": "host-gb-sup-secret",',
    '    "GRASSBAG_SYNC_TOKEN": "host-sync-secret",',
    '    "GBRIDGE_AUTH_TOKEN": "host-gbridge-secret",',
    '    "OPENAI_API_KEY": "sk-host-key",',
    '    "SIGNING_KEY": "host-signing-key",',
    '    "APP_SECRET": "host-app-secret",',
    '    "DB_PASSWORD": "host-db-password",',
    '    "SESSION_COOKIE": "host-cookie",',
    '    "CLOUD_CREDENTIAL": "host-cred",',
    '}',
    'for k, v in host_secrets.items():',
    '    os.environ[k] = v',
    'os.environ["HOST_SAFE_VAR"] = "keep-host-safe"',
    // 1) Normal execution: sensitive host env and smuggled overlay secrets are hidden, safe overlay visible
    'inspect_code = "import json, os; print(json.dumps(dict(os.environ)))"',
    'r1 = json.loads(harness.exec_request(json.dumps({',
    '    "args": ["-c", inspect_code],',
    '    "env": {',
    '        "CUSTOM_SAFE": "overlay-ok",',
    '        "SMUGGLED_TOKEN": "nope",',
    '        "SMUGGLED_KEY": "nope",',
    '        "DYLD_INSERT_LIBRARIES": "/tmp/bad.dylib",',
    '    },',
    '})))',
    'assert r1["exitCode"] == 0, r1',
    'seen_env = json.loads(r1["stdout"])',
    'for k in host_secrets:',
    '    assert k not in seen_env, f"leaked host secret: {k}"',
    'for k in ("SMUGGLED_TOKEN", "SMUGGLED_KEY", "DYLD_INSERT_LIBRARIES"):',
    '    assert k not in seen_env, f"leaked smuggled overlay secret: {k}"',
    'assert seen_env.get("CUSTOM_SAFE") == "overlay-ok"',
    'assert seen_env.get("HOST_SAFE_VAR") == "keep-host-safe"',
    // Verify host os.environ is fully restored after normal exit
    'for k, v in host_secrets.items():',
    '    assert os.environ.get(k) == v, f"host secret not restored after normal exit: {k}"',
    'assert os.environ.get("HOST_SAFE_VAR") == "keep-host-safe"',
    'assert "CUSTOM_SAFE" not in os.environ',
    // 2) Exception / mutation path: os.environ still unconditionally restored in finally
    'r2 = json.loads(harness.exec_request(json.dumps({',
    '    "args": ["-c", "import os; os.environ[\\"TEMP_MUTATION\\"] = \\"dirty\\"; os.environ.pop(\\"HOST_SAFE_VAR\\", None); raise RuntimeError(\\"boom\\")"],',
    '    "env": {"CUSTOM_SAFE": "temp"},',
    '})))',
    'assert r2["exitCode"] == 1',
    'for k, v in host_secrets.items():',
    '    assert os.environ.get(k) == v, f"host secret not restored after exception: {k}"',
    'assert os.environ.get("HOST_SAFE_VAR") == "keep-host-safe"',
    'assert "TEMP_MUTATION" not in os.environ',
    'assert "CUSTOM_SAFE" not in os.environ',
    'print("PY_ENV_ISOLATION_OK")',
  ].join('\n');

  const out = execFileSync('python3', ['-c', driver], { encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe'] });
  assert.match(out, /PY_ENV_ISOLATION_OK/);
});
