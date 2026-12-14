import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { delimiter, dirname, isAbsolute, join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';

const repo = fileURLToPath(new URL('../', import.meta.url));
const guard = fileURLToPath(new URL('./dsh-compat/loopback-only.cjs', import.meta.url));
const packageName = '@deepseek-ai/dsh';
const registry = 'https://registry.npmjs.org';
// Exact dist.integrity from the public registry for each reviewed DeepSeek release.
// npm ci also checks the transitive archives against the isolated lockfile.
const integrities = Object.freeze({
  '0.2.2-rc.5': 'sha512-cNbp12tLYLUTXaVli7zwwMjzmmEVCD1PRldg4oKtXM4+lFYckcaliMS2PU/FoThB4iAN/fKOSID0nrtRZU4Gjw==',
  '0.3.0-rc.1': 'sha512-phmaf91dmom0fQ7aHhLz37fV8jl6NAbpZYCUd3/g8AJ6ifwRvly5bWRr9nzgoAFPJ/n0SGiGgJG9ksaSLmWPKA==',
  '0.3.0-rc.2': 'sha512-BJ0uIr5IzKTt3ngON6wwzl1SNTTmU4PMFmPO3lpaxOGgfk7Mrk765Xie+Wptmm7lK9wWVs004+iVaTmuPkAM/A==',
});
const nodeFiles = [
  'runtime/shims/miniapp-profile.test.mjs',
  'packages/dsh-gbridge/test/web-admission.test.mjs',
  'packages/dsh-gbridge/test/presets-and-plugins.test.mjs',
  'packages/dsh-gbridge/test/queue-next.test.mjs',
  'packages/dsh-gbridge/test/queue-steer.test.mjs',
  'packages/dsh-gbridge/test/todo-guidance.test.mjs',
  'packages/dsh-gbridge/test/miniapp-result-contract.test.mjs',
  'packages/dsh-gbridge/test/miniapp-tools.test.mjs',
  'packages/dsh-gbridge/test/miniapp-workflow.test.mjs',
];
export const requiredNodeProfiles = Object.freeze(
  ['slim (uds)', 'full (uds)', 'desktop (web)'].map(mode =>
    'first and subsequent miniapp_list keep the same profile and socket: ' + mode),
);
export const requiredPresetSelection = 'use the real preset registry, not inactive profile bundle copies';
export const requiredNode = Object.freeze([
  ...requiredNodeProfiles,
  'live DSH preset availability is not overwritten by a disabled SDK bundle',
  'web host: only the live owner supplied by the authenticated route is authoritative',
  'queue-next: pinned DSH agent loop, durable single splice, retained active turn and claim order',
  'DSH AgentLoop: each identical prompt crosses a mid-open follow cut once',
  'real DSH todo_write: reject non-arrays with one correction, never replay or erase',
  'pinned Cordis + DSH tool pipeline + spill policy retain every miniapp result exactly once',
]);
export const requiredFlutter = Object.freeze([
  'DSH tools → real stream → Flutter receiver → TSX draft, review and skill response',
  'DSH miniapp_call_skill rejects nonlocal JSON steps, commits one checked batch',
  ...[false, true].map(full => `GrassBagApp: real full-screen installed project → persistent edit (full=${full})`),
]);
const json = path => JSON.parse(readFileSync(path, 'utf8'));
const privateDir = path => mkdirSync(path, { mode: 0o700 });

function requireVersion(version) {
  assert.ok(Object.hasOwn(integrities, version), 'Use one of the reviewed exact DSH versions: ' + Object.keys(integrities).join(', '));
}

export function verifyFixtureLock(lock, version) {
  requireVersion(version);
  const { packages } = lock;
  assert.equal(packages[''].dependencies[packageName], version, 'Fixture root ID/version changed');
  const dsh = packages['node_modules/' + packageName];
  assert.equal(dsh.version, version);
  assert.equal(dsh.resolved, `${registry}/${packageName}/-/dsh-${version}.tgz`);
  assert.equal(dsh.integrity, integrities[version], 'DSH archive integrity differs from the reviewed release');
  for (const [key, entry] of Object.entries(packages)) {
    if (!key) continue;
    assert.ok(!entry.link, 'A local link is not an isolated dependency: ' + key);
    if (entry.inBundle === true) {
      const parent = key.slice(0, key.lastIndexOf('/node_modules/'));
      assert.ok(key.includes('/node_modules/') && packages[parent], 'Missing containing npm tarball: ' + key);
      continue;
    }
    const url = new URL(entry.resolved);
    assert.ok(url.origin === registry && !url.username && !url.password && !url.search &&
      !url.hash && url.pathname.endsWith('.tgz'), 'Only public npm tarballs are allowed: ' + key);
    assert.match(entry.integrity ?? '', /^sha(?:512|1)-[A-Za-z0-9+/]+=*$/, 'Missing npm integrity: ' + key);
  }
}

export function verifyNodeReport(tap) {
  function count(label) {
    const val = tap.match(new RegExp('^# ' + label + ' (\\d+)$', 'm'))?.[1];
    assert.notEqual(val, undefined, 'No Node test summary for ' + label);
    return Number(val);
  }
  for (const label of ['fail', 'cancelled', 'skipped', 'todo']) assert.equal(count(label), 0, label);
  assert.equal(count('tests'), count('pass'));
  const passed = [...tap.matchAll(/^ok \d+ - (.+)$/gm)].map(m => m[1]);
  for (const name of requiredNode) assert.ok(passed.includes(name), 'Missing real Node contract: ' + name);
  // TAP nests the list → select → fresh readback test under each real
  // profile. A passing parent (or the same child under another profile)
  // isn't evidence that all three transports actually ran that contract.
  const profiles = new Map(tap.split(/^# Subtest: /m).slice(1).map(section => {
    const [name, ...lines] = section.split('\n');
    const children = lines.flatMap(line => {
      const result = /^[ \t]+ok \d+ - (.+)$/.exec(line);
      return result ? [result[1]] : [];
    });
    return [name, children];
  }));
  for (const profile of requiredNodeProfiles) {
    assert.ok(profiles.get(profile)?.includes(requiredPresetSelection),
      'Missing real preset selection/readback in: ' + profile);
  }
  return count('pass');
}

export function verifyFlutterReport(lines) {
  const names = new Map();
  const passed = new Set();
  let finished = false;
  for (const line of lines.split('\n')) {
    if (!line.startsWith('{')) continue;
    const event = JSON.parse(line);
    if (event.type === 'testStart') names.set(event.test.id, event.test.name);
    if (event.type === 'testDone' && !event.hidden) {
      assert.equal(event.skipped, false, 'Flutter DSH test skipped: ' + names.get(event.testID));
      assert.equal(event.result, 'success', 'Flutter DSH test failed: ' + names.get(event.testID));
      passed.add(names.get(event.testID));
    }
    if (event.type === 'done') finished = event.success === true;
  }
  assert.ok(finished, 'Incomplete Flutter machine report');
  for (const name of requiredFlutter) assert.ok(passed.has(name), 'Missing real Flutter contract: ' + name);
  return passed.size;
}

function environment(home, tmp) {
  return {
    PATH: [dirname(process.execPath), process.env.PATH].filter(Boolean).join(delimiter),
    HOME: home, TMPDIR: tmp, TMP: tmp, TEMP: tmp, CI: 'true', FLUTTER_SUPPRESS_ANALYTICS: 'true',
  };
}

function invoke(bin, args, cwd, env, { capture = false, timeout = 600_000 } = {}) {
  const child = spawnSync(bin, args, {
    cwd, env, timeout, encoding: 'utf8', maxBuffer: 12 * 1024 * 1024,
    stdio: capture ? ['ignore', 'pipe', 'pipe'] : ['ignore', 'inherit', 'inherit'],
  });
  if (child.error || child.status !== 0) {
    if (capture) console.error((child.stdout + child.stderr).slice(-32_000));
    throw child.error ?? new Error(bin + ' failed: ' + (child.status ?? child.signal));
  }
  return child.stdout;
}

function prepare(fixture, version) {
  // Never write into an existing install, npm cache, or a user's DSH home.
  privateDir(fixture);
  const scratch = join(fixture, '.prepare-only');
  privateDir(scratch);
  const env = {
    ...environment(scratch, scratch),
    npm_config_cache: join(scratch, 'cache'),
    npm_config_userconfig: join(scratch, 'user.npmrc'),
    npm_config_globalconfig: join(scratch, 'global.npmrc'),
    npm_config_registry: registry + '/',
    NODE_OPTIONS: '--require ' + JSON.stringify(guard),
    GRASSBAG_DSH_REGISTRY_PREPARE: '1',
    GIT_ALLOW_PROTOCOL: '',
  };
  for (const path of [env.npm_config_userconfig, env.npm_config_globalconfig]) writeFileSync(path, '');
  writeFileSync(join(fixture, 'package.json'),
    JSON.stringify({ private: true, dependencies: { [packageName]: version } }) + '\n');
  const flags = ['--ignore-scripts', '--no-audit', '--no-fund', '--strict-ssl', '--engine-strict'];
  try {
    invoke('npm', ['install', '--package-lock-only', ...flags], fixture, env);
    verifyFixtureLock(json(join(fixture, 'package-lock.json')), version);
    invoke('npm', ['ci', ...flags], fixture, env);
  } finally {
    rmSync(scratch, { force: true, recursive: true });
  }
}

function run(fixture, version) {
  verifyFixtureLock(json(join(fixture, 'package-lock.json')), version);
  const pkg = json(join(fixture, 'node_modules', packageName, 'package.json'));
  assert.equal(pkg.name, packageName);
  assert.equal(pkg.version, version);
  assert.ok(existsSync(join(repo, 'app/.dart_tool/package_config.json')),
    'Prepare Flutter dependencies in app/ first (flutter pub get), outside the offline test phase');

  // Keep the socket names comfortably below both Linux and macOS sun_path limits.
  const scratch = mkdtempSync('/tmp/gb-dsh-');
  try {
    const home = join(scratch, 'home');
    privateDir(home);
    const env = {
      ...environment(home, scratch),
      DSH_HOME: home, XDG_CONFIG_HOME: join(home, 'config'), XDG_DATA_HOME: join(home, 'data'),
      GRASSBAG_DSH_TEST_ROOT: fixture, GRASSBAG_DSH_TEST_UDS: '1',
      GRASSBAG_DSH_SOCKET_ROOT: scratch,
      NODE_OPTIONS: '--require ' + JSON.stringify(guard),
    };
    const tap = invoke(process.execPath, ['--test', '--test-reporter=tap', ...nodeFiles], repo, env,
      { capture: true, timeout: 240_000 });
    const nodePassed = verifyNodeReport(tap);
    console.log(`DSH ${version}: Node ${nodePassed} passed, no skips (real Web, private UDS, presets, tools, queue)`);
    const machine = invoke('flutter', ['--no-version-check', 'test', '--no-pub', '--machine',
      'test/mini_app_dsh_contract_test.dart'], join(repo, 'app'), env, { capture: true, timeout: 300_000 });
    const flutterPassed = verifyFlutterReport(machine);
    console.log(`DSH ${version}: Flutter ${flutterPassed} passed, no skips (real tool pipeline, scripted model)`);
  } finally {
    rmSync(scratch, { force: true, recursive: true });
  }
}

function main([op, version, fixture, ...rest]) {
  assert.ok(['prepare', 'run', 'check'].includes(op) && !rest.length &&
    (op === 'check' ? !fixture : fixture && isAbsolute(fixture)),
  'Usage: node scripts/dsh-compatibility.mjs check VERSION | [prepare|run] VERSION /absolute/isolated-fixture');
  requireVersion(version);
  const need = json(join(repo, 'runtime/runtime-lock.json')).nodeVersion;
  assert.equal(process.versions.node, need, 'Use the exact Node version in runtime/runtime-lock.json');
  if (op === 'prepare') return prepare(fixture, version);
  if (op === 'run') return run(fixture, version);
  const scratch = mkdtempSync('/tmp/gb-dsh-deps-');
  try {
    const target = join(scratch, 'dsh');
    prepare(target, version);
    run(target, version);
  } finally {
    rmSync(scratch, { force: true, recursive: true });
  }
}

if (process.argv[1] && resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  try { main(process.argv.slice(2)); } catch (e) { console.error(e.message); process.exitCode = 1; }
}
