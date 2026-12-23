import test from 'node:test';
import assert from 'node:assert/strict';
import {
  existsSync,
  lstatSync,
  mkdirSync,
  mkdtempSync,
  readdirSync,
  readFileSync,
  rmSync,
  statSync,
  symlinkSync,
  truncateSync,
  writeFileSync,
} from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';

import {
  readCachedModelsPayload,
  writeCachedModelsPayload,
} from '../lib/domains/system.js';
import {
  mountMiniAppTools,
  resolveSafeDynamicSkillTarget,
} from '../lib/miniapp-tools.js';

const IS_POSIX = process.platform !== 'win32';

function createMockCtx() {
  const registeredTools = new Map();
  const sections = new Map();
  const toolsService = {
    register(spec) {
      if (registeredTools.has(spec.name)) {
        throw new Error(`already registered: ${spec.name}`);
      }
      registeredTools.set(spec.name, spec);
      return () => {
        if (registeredTools.get(spec.name) === spec) {
          registeredTools.delete(spec.name);
        }
      };
    },
  };
  const systemPromptService = {
    getSectionOrder: () => 65,
    section(spec) {
      sections.set(spec.name, spec);
      return () => sections.delete(spec.name);
    },
  };
  const ctx = {
    get(name) {
      if (name === 'tools') return toolsService;
      if (name === 'systemPrompt') return systemPromptService;
      return null;
    },
    inject(deps, cb) {
      if (deps.includes('tools')) cb({ tools: toolsService });
      if (deps.includes('systemPrompt')) cb({ systemPrompt: systemPromptService });
      return () => {};
    },
  };
  return { ctx, registeredTools, sections };
}

async function waitForCondition(predicate, timeoutMs = 2000) {
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    if (predicate()) return true;
    await new Promise((r) => setTimeout(r, 15));
  }
  return Boolean(predicate());
}

async function withModelsCacheEnv(cacheFile, fn) {
  const prevCache = process.env.GBRIDGE_MODELS_CACHE_FILE;
  const prevHome = process.env.DSH_HOME;
  const prevLocal = process.env.GBRIDGE_LOCAL_ANDROID;
  process.env.GBRIDGE_MODELS_CACHE_FILE = cacheFile;
  try {
    return await fn();
  } finally {
    if (prevCache === undefined) delete process.env.GBRIDGE_MODELS_CACHE_FILE;
    else process.env.GBRIDGE_MODELS_CACHE_FILE = prevCache;
    if (prevHome === undefined) delete process.env.DSH_HOME;
    else process.env.DSH_HOME = prevHome;
    if (prevLocal === undefined) delete process.env.GBRIDGE_LOCAL_ANDROID;
    else process.env.GBRIDGE_LOCAL_ANDROID = prevLocal;
  }
}

const SAMPLE_MODELS_PAYLOAD = {
  catalog: {
    groups: [{ provider: 'openai', models: [{ id: 'gpt-4o', name: 'GPT-4o' }] }],
  },
  providers: ['openai'],
  configurable: ['openai'],
};

const SAMPLE_MINIAPP_FILES = {
  'index.tsx': 'export default function App() { return null; }\n',
};

const SAMPLE_SKILL_CATALOG = {
  apps: [{ id: 'demo-app', name: 'Demo', fileCount: 1 }],
  skills: [
    {
      appId: 'demo-app',
      appName: 'Demo',
      id: 'ping',
      name: 'Ping',
      description: 'Health check skill',
      mode: 'headless',
    },
  ],
};

// ---------------------------------------------------------------------------
// 1. system.js disk cache read/write hardening
// ---------------------------------------------------------------------------

test('system.js disk cache writes atomically with 0600 file mode, 0700 parent dir, and reads back cleanly', async () => {
  const baseDir = mkdtempSync(join(tmpdir(), 'gb-r52-sys-ok-'));
  const cacheDir = join(baseDir, 'nested-cache');
  const cachePath = join(cacheDir, 'models-cache.json');
  try {
    await withModelsCacheEnv(cachePath, async () => {
      await writeCachedModelsPayload({ payload: SAMPLE_MODELS_PAYLOAD });

      assert.equal(existsSync(cachePath), true, 'cache file should be written');
      assert.deepEqual(readdirSync(cacheDir), ['models-cache.json'], 'no stray .tmp files should remain');
      assert.equal(lstatSync(cachePath).isFile(), true);
      assert.equal(lstatSync(cachePath).isSymbolicLink(), false);

      if (IS_POSIX) {
        assert.equal(statSync(cachePath).mode & 0o777, 0o600, 'cache file must be created with 0o600');
        assert.equal(statSync(cacheDir).mode & 0o777, 0o700, 'newly created cache dir must be 0o700');
      }

      const hit = readCachedModelsPayload();
      assert.ok(hit, 'disk cache read should hit');
      assert.equal(hit.cached, true);
      assert.deepEqual(hit.catalog, SAMPLE_MODELS_PAYLOAD.catalog);
      assert.deepEqual(hit.providers, ['openai']);
      assert.deepEqual(hit.configurable, ['openai']);
    });
  } finally {
    rmSync(baseDir, { recursive: true, force: true });
  }
});

test('system.js disk cache reader rejects symlink, directory, and >16 MiB oversized files safely', async () => {
  const baseDir = mkdtempSync(join(tmpdir(), 'gb-r52-sys-read-'));
  const outsideDir = mkdtempSync(join(tmpdir(), 'gb-r52-sys-read-out-'));
  try {
    // 1) Symlink cache file pointing to valid JSON outside must be rejected
    const outsideJson = join(outsideDir, 'valid-models.json');
    writeFileSync(
      outsideJson,
      JSON.stringify({ v: 1, savedAt: Date.now(), ...SAMPLE_MODELS_PAYLOAD }),
      'utf8',
    );
    const symlinkCache = join(baseDir, 'models-symlink.json');
    symlinkSync(outsideJson, symlinkCache);

    await withModelsCacheEnv(symlinkCache, () => {
      assert.equal(readCachedModelsPayload(), null, 'must refuse symlink disk cache file');
    });

    // 2) Directory at cachePath must safely return null
    const dirCache = join(baseDir, 'models-dir.json');
    mkdirSync(dirCache);
    await withModelsCacheEnv(dirCache, () => {
      assert.equal(readCachedModelsPayload(), null, 'must refuse directory as cache file');
    });

    // 3) Oversized file (> 16 MiB) must be rejected without crashing
    const hugeCache = join(baseDir, 'models-huge.json');
    writeFileSync(hugeCache, '{"v":1}', 'utf8');
    truncateSync(hugeCache, 16 * 1024 * 1024 + 64);
    await withModelsCacheEnv(hugeCache, () => {
      assert.equal(readCachedModelsPayload(), null, 'must reject >16 MiB cache file');
    });
  } finally {
    rmSync(baseDir, { recursive: true, force: true });
    rmSync(outsideDir, { recursive: true, force: true });
  }
});

test('system.js disk cache writer refuses symlink target, directory target, and symlink parent dir with zero .tmp residue', async () => {
  const baseDir = mkdtempSync(join(tmpdir(), 'gb-r52-sys-write-'));
  const outsideDir = mkdtempSync(join(tmpdir(), 'gb-r52-sys-write-out-'));
  try {
    // 1) Target file is a symlink to external sensitive file
    const victimFile = join(outsideDir, 'sensitive.txt');
    writeFileSync(victimFile, 'SENSITIVE_ORIGINAL_SECRET', 'utf8');
    const symlinkTarget = join(baseDir, 'models-cache.json');
    symlinkSync(victimFile, symlinkTarget);

    await withModelsCacheEnv(symlinkTarget, async () => {
      await writeCachedModelsPayload({ payload: SAMPLE_MODELS_PAYLOAD });
    });

    assert.equal(readFileSync(victimFile, 'utf8'), 'SENSITIVE_ORIGINAL_SECRET', 'external file must stay intact');
    assert.equal(lstatSync(symlinkTarget).isSymbolicLink(), true, 'symlink target must not be replaced');
    assert.deepEqual(readdirSync(baseDir), ['models-cache.json'], 'no .tmp files may remain after rejection');

    // 2) Target file is a directory
    const dirSub = join(baseDir, 'dir-case');
    const dirTarget = join(dirSub, 'models-cache.json');
    mkdirSync(dirTarget, { recursive: true });
    await withModelsCacheEnv(dirTarget, async () => {
      await writeCachedModelsPayload({ payload: SAMPLE_MODELS_PAYLOAD });
    });
    assert.equal(lstatSync(dirTarget).isDirectory(), true);
    assert.deepEqual(readdirSync(dirSub), ['models-cache.json'], 'no .tmp files may remain for dir target');

    // 3) Parent directory itself is a symlink pointing outside
    const parentLink = join(baseDir, 'linked-parent');
    symlinkSync(outsideDir, parentLink);
    const cacheInLinkedParent = join(parentLink, 'escaped-cache.json');
    await withModelsCacheEnv(cacheInLinkedParent, async () => {
      await writeCachedModelsPayload({ payload: SAMPLE_MODELS_PAYLOAD });
    });
    assert.equal(existsSync(join(outsideDir, 'escaped-cache.json')), false, 'must not write through symlink parent dir');
    assert.deepEqual(readdirSync(outsideDir), ['sensitive.txt'], 'outside dir must have no new files or .tmp residue');
  } finally {
    rmSync(baseDir, { recursive: true, force: true });
    rmSync(outsideDir, { recursive: true, force: true });
  }
});

// ---------------------------------------------------------------------------
// 2. miniapp-tools.js ZIP packaging & dynamic SKILL.md atomic write hardening
// ---------------------------------------------------------------------------

test('miniapp_package writes archive atomically with 0600 mode and 0700 newly created parent dirs', async () => {
  const tempHome = mkdtempSync(join(tmpdir(), 'gb-r52-pkg-ok-home-'));
  const workDir = mkdtempSync(join(tmpdir(), 'gb-r52-pkg-ok-work-'));
  try {
    const { ctx, registeredTools } = createMockCtx();
    const state = mountMiniAppTools(ctx, {
      hub: { clients: new Map(), publish() {} },
      dshHome: tempHome,
      workspaceRoot: workDir,
    });
    const pkgTool = registeredTools.get('miniapp_package');

    const res = await pkgTool.execute(
      { files: SAMPLE_MINIAPP_FILES, outputPath: 'out/nested/demo.scripting' },
      {},
    );
    assert.equal(res.ok, true);
    assert.equal(res.outputPath, 'out/nested/demo.scripting');

    const outDir = join(workDir, 'out');
    const nestedDir = join(outDir, 'nested');
    const outFile = join(nestedDir, 'demo.scripting');
    assert.equal(existsSync(outFile), true);
    assert.deepEqual(readdirSync(nestedDir), ['demo.scripting'], 'no stray .tmp files should remain');
    assert.equal(lstatSync(outFile).isFile(), true);
    assert.equal(lstatSync(outFile).isSymbolicLink(), false);

    if (IS_POSIX) {
      assert.equal(statSync(outFile).mode & 0o777, 0o600, 'packaged ZIP must be 0o600');
      assert.equal(statSync(outDir).mode & 0o777, 0o700, 'newly created intermediate dir must be 0o700');
      assert.equal(statSync(nestedDir).mode & 0o777, 0o700, 'newly created leaf dir must be 0o700');
    }

    state.dispose();
  } finally {
    rmSync(tempHome, { recursive: true, force: true });
    rmSync(workDir, { recursive: true, force: true });
  }
});

test('miniapp_package blocks intermediate parent symlink escaping workspace (live and dangling) without creating external dirs', async () => {
  const tempHome = mkdtempSync(join(tmpdir(), 'gb-r52-pkg-sym-home-'));
  const workDir = mkdtempSync(join(tmpdir(), 'gb-r52-pkg-sym-work-'));
  const outsideDir = mkdtempSync(join(tmpdir(), 'gb-r52-pkg-sym-out-'));
  try {
    // Live symlink pointing outside workspace
    symlinkSync(outsideDir, join(workDir, 'ext-link'));
    // Dangling symlink pointing to non-existent directory outside workspace
    const danglingTarget = join(outsideDir, 'should-never-exist');
    symlinkSync(danglingTarget, join(workDir, 'dangling-link'));
    // Regular file as intermediate path segment
    writeFileSync(join(workDir, 'not-a-dir'), 'file', 'utf8');

    const { ctx, registeredTools } = createMockCtx();
    const state = mountMiniAppTools(ctx, {
      hub: { clients: new Map(), publish() {} },
      dshHome: tempHome,
      workspaceRoot: workDir,
    });
    const pkgTool = registeredTools.get('miniapp_package');

    const resLive = await pkgTool.execute(
      { files: SAMPLE_MINIAPP_FILES, outputPath: 'ext-link/sub1/sub2/app.scripting' },
      {},
    );
    assert.equal(resLive.ok, false);
    assert.equal(resLive.code, 'UNSAFE_OUTPUT_PATH');
    assert.equal(existsSync(join(outsideDir, 'sub1')), false, 'must not create subdirs outside workspace via live symlink');

    const resDangling = await pkgTool.execute(
      { files: SAMPLE_MINIAPP_FILES, outputPath: 'dangling-link/sub/app.scripting' },
      {},
    );
    assert.equal(resDangling.ok, false);
    assert.equal(resDangling.code, 'UNSAFE_OUTPUT_PATH');
    assert.equal(existsSync(danglingTarget), false, 'must not create target dir via dangling symlink');
    assert.deepEqual(readdirSync(outsideDir), [], 'outside directory must remain completely empty');

    const resFileSeg = await pkgTool.execute(
      { files: SAMPLE_MINIAPP_FILES, outputPath: 'not-a-dir/app.scripting' },
      {},
    );
    assert.equal(resFileSeg.ok, false);
    assert.equal(resFileSeg.code, 'UNSAFE_OUTPUT_PATH');

    state.dispose();
  } finally {
    rmSync(tempHome, { recursive: true, force: true });
    rmSync(workDir, { recursive: true, force: true });
    rmSync(outsideDir, { recursive: true, force: true });
  }
});

test('miniapp_package rejects symlink and directory finalTarget without modifying external target or leaving .tmp files', async () => {
  const tempHome = mkdtempSync(join(tmpdir(), 'gb-r52-pkg-tgt-home-'));
  const workDir = mkdtempSync(join(tmpdir(), 'gb-r52-pkg-tgt-work-'));
  const outsideDir = mkdtempSync(join(tmpdir(), 'gb-r52-pkg-tgt-out-'));
  try {
    const victimFile = join(outsideDir, 'victim.scripting');
    writeFileSync(victimFile, 'DO_NOT_OVERWRITE', 'utf8');

    const distDir = join(workDir, 'dist');
    mkdirSync(distDir, { recursive: true });
    const symlinkTarget = join(distDir, 'evil.scripting');
    symlinkSync(victimFile, symlinkTarget);

    const dirTarget = join(distDir, 'as-dir.scripting');
    mkdirSync(dirTarget);

    const { ctx, registeredTools } = createMockCtx();
    const state = mountMiniAppTools(ctx, {
      hub: { clients: new Map(), publish() {} },
      dshHome: tempHome,
      workspaceRoot: workDir,
    });
    const pkgTool = registeredTools.get('miniapp_package');

    const resSym = await pkgTool.execute(
      { files: SAMPLE_MINIAPP_FILES, outputPath: 'dist/evil.scripting' },
      {},
    );
    assert.equal(resSym.ok, false);
    assert.equal(resSym.code, 'UNSAFE_OUTPUT_PATH');
    assert.equal(readFileSync(victimFile, 'utf8'), 'DO_NOT_OVERWRITE', 'symlink target file must not be tampered');
    assert.equal(lstatSync(symlinkTarget).isSymbolicLink(), true, 'symlink itself must remain untouched');

    const resDir = await pkgTool.execute(
      { files: SAMPLE_MINIAPP_FILES, outputPath: 'dist/as-dir.scripting' },
      {},
    );
    assert.equal(resDir.ok, false);
    assert.equal(resDir.code, 'UNSAFE_OUTPUT_PATH');
    assert.equal(lstatSync(dirTarget).isDirectory(), true);

    assert.deepEqual(readdirSync(distDir).sort(), ['as-dir.scripting', 'evil.scripting'], 'no .tmp files may remain');

    state.dispose();
  } finally {
    rmSync(tempHome, { recursive: true, force: true });
    rmSync(workDir, { recursive: true, force: true });
    rmSync(outsideDir, { recursive: true, force: true });
  }
});

test('syncDynamicSkillFile writes SKILL.md with 0600 mode, 0700 dirs, and blocks symlink dshHome / symlink SKILL.md', async () => {
  const tempRoot = mkdtempSync(join(tmpdir(), 'gb-r52-skill-root-'));
  const outsideDir = mkdtempSync(join(tmpdir(), 'gb-r52-skill-out-'));
  try {
    // 1) Normal write into a fresh dshHome creates 0700 dirs and 0600 SKILL.md
    const freshHome = join(tempRoot, 'fresh-dsh-home');
    const { ctx } = createMockCtx();
    const state = mountMiniAppTools(ctx, {
      hub: { clients: new Map(), publish() {} },
      dshHome: freshHome,
    });

    const skillsDir = join(freshHome, 'skills');
    const appSkillDir = join(skillsDir, 'grassbag-miniapp-skills');
    const skillPath = join(appSkillDir, 'SKILL.md');

    state.updateCatalog(SAMPLE_SKILL_CATALOG);
    const written = await waitForCondition(
      () => existsSync(skillPath) && readFileSync(skillPath, 'utf8').includes('Health check skill'),
    );
    assert.equal(written, true, 'SKILL.md should be created');
    assert.deepEqual(readdirSync(appSkillDir), ['SKILL.md'], 'no stray .tmp files should remain');
    if (IS_POSIX) {
      assert.equal(statSync(freshHome).mode & 0o777, 0o700, 'fresh dshHome dir must be 0o700');
      assert.equal(statSync(skillsDir).mode & 0o777, 0o700, 'skills dir must be 0o700');
      assert.equal(statSync(appSkillDir).mode & 0o777, 0o700, 'grassbag-miniapp-skills dir must be 0o700');
      assert.equal(statSync(skillPath).mode & 0o777, 0o600, 'SKILL.md must be 0o600');
    }
    state.dispose();

    // 2) Symlink dshHome is rejected before creating any subdirectories
    const linkedHome = join(tempRoot, 'linked-dsh-home');
    symlinkSync(outsideDir, linkedHome);
    await assert.rejects(
      () => resolveSafeDynamicSkillTarget(linkedHome),
      /unsafe dshHome/,
    );
    assert.deepEqual(readdirSync(outsideDir), [], 'must not create anything inside symlinked dshHome target');

    // 3) Symlink SKILL.md target is rejected without tampering target or leaving .tmp files
    const symSkillHome = join(tempRoot, 'sym-skill-home');
    const symSkillDir = join(symSkillHome, 'skills', 'grassbag-miniapp-skills');
    mkdirSync(symSkillDir, { recursive: true });
    const victimSkill = join(outsideDir, 'victim-skill.md');
    writeFileSync(victimSkill, 'KEEP_ME', 'utf8');
    symlinkSync(victimSkill, join(symSkillDir, 'SKILL.md'));

    const debugLogs = [];
    const { ctx: ctx2 } = createMockCtx();
    const state2 = mountMiniAppTools(ctx2, {
      hub: { clients: new Map(), publish() {} },
      dshHome: symSkillHome,
      logger: { debug: (msg) => debugLogs.push(String(msg)) },
    });
    state2.updateCatalog(SAMPLE_SKILL_CATALOG);
    const rejected = await waitForCondition(() => debugLogs.some((m) => m.includes('unsafe SKILL.md target')));
    assert.equal(rejected, true, 'symlink SKILL.md write must be rejected');
    assert.equal(readFileSync(victimSkill, 'utf8'), 'KEEP_ME', 'external SKILL.md target must remain untouched');
    assert.deepEqual(readdirSync(symSkillDir), ['SKILL.md'], 'no stray .tmp files may remain');
    state2.dispose();
  } finally {
    rmSync(tempRoot, { recursive: true, force: true });
    rmSync(outsideDir, { recursive: true, force: true });
  }
});
