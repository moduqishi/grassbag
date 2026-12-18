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
