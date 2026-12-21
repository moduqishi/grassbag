import test from 'node:test';
import assert from 'node:assert/strict';
import {
  existsSync,
  lstatSync,
  mkdirSync,
  mkdtempSync,
  readdirSync,
  readFileSync,
  realpathSync,
  rmSync,
  symlinkSync,
  writeFileSync,
} from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import {
  mountMiniAppTools,
  resolveSafeDynamicSkillTarget,
} from '../lib/miniapp-tools.js';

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

const SAMPLE_CATALOG = {
  apps: [{ id: 'notes', name: '便签', fileCount: 2 }],
  skills: [
    {
      appId: 'notes',
      appName: '便签',
      id: 'add_note',
      name: '记便签',
      description: '保存一条便签',
      mode: 'headless',
    },
  ],
};

test('syncDynamicSkillFile normally creates and updates SKILL.md atomically without stray temp files', async () => {
  const tempHome = mkdtempSync(join(tmpdir(), 'gb-r45-ok-home-'));
  try {
    const debugLogs = [];
    const { ctx } = createMockCtx();
    const state = mountMiniAppTools(ctx, {
      hub: { clients: new Map(), publish() {} },
      dshHome: tempHome,
      logger: { debug: (msg) => debugLogs.push(String(msg)) },
    });

    const skillDir = join(tempHome, 'skills', 'grassbag-miniapp-skills');
    const skillFile = join(skillDir, 'SKILL.md');

    state.updateCatalog(SAMPLE_CATALOG);
    const created = await waitForCondition(
      () => existsSync(skillFile) && readFileSync(skillFile, 'utf8').includes('记便签'),
    );
    assert.equal(created, true, 'SKILL.md should be created on normal sync');
    assert.deepEqual(readdirSync(skillDir), ['SKILL.md'], 'no stray temp files should remain');
    assert.equal(debugLogs.length, 0);

    // Subsequent update atomically replaces SKILL.md
    state.updateCatalog({
      apps: [{ id: 'notes', name: '便签', fileCount: 3 }],
      skills: [
        {
          appId: 'notes',
          appName: '便签',
          id: 'list_notes',
          name: '查看便签',
          description: '列出最近便签',
          mode: 'headless',
        },
      ],
    });
    const updated = await waitForCondition(
      () => readFileSync(skillFile, 'utf8').includes('查看便签'),
    );
    assert.equal(updated, true, 'SKILL.md should be updated atomically');
    assert.deepEqual(readdirSync(skillDir), ['SKILL.md'], 'no stray temp files should remain after update');
    assert.equal(lstatSync(skillFile).isFile(), true);
    assert.equal(lstatSync(skillFile).isSymbolicLink(), false);

    // Direct helper returns canonical real paths inside baseReal
    const resolved = await resolveSafeDynamicSkillTarget(tempHome);
    assert.equal(resolved.baseReal, realpathSync(tempHome));
    assert.equal(resolved.dirReal, realpathSync(skillDir));
    assert.equal(resolved.targetPath, join(realpathSync(skillDir), 'SKILL.md'));

    state.dispose();
  } finally {
    rmSync(tempHome, { recursive: true, force: true });
  }
});

test('syncDynamicSkillFile blocks skills directory symlink pointing outside dshHome (and non-directory skills)', async () => {
  const tempHome = mkdtempSync(join(tmpdir(), 'gb-r45-skills-sym-home-'));
  const outsideDir = mkdtempSync(join(tmpdir(), 'gb-r45-skills-sym-out-'));
  const tempHomeFile = mkdtempSync(join(tmpdir(), 'gb-r45-skills-file-home-'));
  try {
    symlinkSync(outsideDir, join(tempHome, 'skills'));

    await assert.rejects(
      () => resolveSafeDynamicSkillTarget(tempHome),
      /unsafe directory: skills/,
    );

    const debugLogs = [];
    const { ctx } = createMockCtx();
    const state = mountMiniAppTools(ctx, {
      hub: { clients: new Map(), publish() {} },
      dshHome: tempHome,
      logger: { debug: (msg) => debugLogs.push(String(msg)) },
    });

    state.updateCatalog(SAMPLE_CATALOG);
    const logged = await waitForCondition(() => debugLogs.some((m) => m.includes('unsafe directory: skills')));
    assert.equal(logged, true, 'expected symlink rejection to be logged');
    assert.equal(existsSync(join(outsideDir, 'grassbag-miniapp-skills')), false, 'must not create subdir outside dshHome');
    assert.deepEqual(readdirSync(outsideDir), [], 'outside directory must remain untouched');
    state.dispose();

    // Non-directory file at <dshHome>/skills must also be rejected
    writeFileSync(join(tempHomeFile, 'skills'), 'not-a-dir', 'utf8');
    await assert.rejects(
      () => resolveSafeDynamicSkillTarget(tempHomeFile),
      /unsafe directory: skills/,
    );
  } finally {
    rmSync(tempHome, { recursive: true, force: true });
    rmSync(outsideDir, { recursive: true, force: true });
    rmSync(tempHomeFile, { recursive: true, force: true });
  }
});

test('syncDynamicSkillFile blocks grassbag-miniapp-skills directory symlink pointing outside dshHome', async () => {
  const tempHome = mkdtempSync(join(tmpdir(), 'gb-r45-appdir-sym-home-'));
  const outsideDir = mkdtempSync(join(tmpdir(), 'gb-r45-appdir-sym-out-'));
  const sentinelPath = join(outsideDir, 'SKILL.md');
  try {
    writeFileSync(sentinelPath, 'ORIGINAL_OUTSIDE_CONTENT', 'utf8');
    mkdirSync(join(tempHome, 'skills'), { recursive: true });
    symlinkSync(outsideDir, join(tempHome, 'skills', 'grassbag-miniapp-skills'));

    await assert.rejects(
      () => resolveSafeDynamicSkillTarget(tempHome),
      /unsafe directory: grassbag-miniapp-skills/,
    );

    const debugLogs = [];
    const { ctx } = createMockCtx();
    const state = mountMiniAppTools(ctx, {
      hub: { clients: new Map(), publish() {} },
      dshHome: tempHome,
      logger: { debug: (msg) => debugLogs.push(String(msg)) },
    });

    state.updateCatalog(SAMPLE_CATALOG);
    const logged = await waitForCondition(
      () => debugLogs.some((m) => m.includes('unsafe directory: grassbag-miniapp-skills')),
    );
    assert.equal(logged, true, 'expected grassbag-miniapp-skills symlink rejection to be logged');
    assert.equal(
      readFileSync(sentinelPath, 'utf8'),
      'ORIGINAL_OUTSIDE_CONTENT',
      'outside SKILL.md must not be overwritten',
    );
    assert.deepEqual(readdirSync(outsideDir), ['SKILL.md'], 'no temp files may be created in outside dir');
    state.dispose();
  } finally {
    rmSync(tempHome, { recursive: true, force: true });
    rmSync(outsideDir, { recursive: true, force: true });
  }
});

test('syncDynamicSkillFile blocks SKILL.md symlink (live or dangling) and directory targets', async () => {
  const tempHome = mkdtempSync(join(tmpdir(), 'gb-r45-file-sym-home-'));
  const outsideDir = mkdtempSync(join(tmpdir(), 'gb-r45-file-sym-out-'));
  const tempHomeDangling = mkdtempSync(join(tmpdir(), 'gb-r45-file-dangle-home-'));
  const tempHomeDir = mkdtempSync(join(tmpdir(), 'gb-r45-file-dir-home-'));
  try {
    const outsideTarget = join(outsideDir, 'victim.txt');
    writeFileSync(outsideTarget, 'DO_NOT_TOUCH', 'utf8');

    const skillDir = join(tempHome, 'skills', 'grassbag-miniapp-skills');
    mkdirSync(skillDir, { recursive: true });
    symlinkSync(outsideTarget, join(skillDir, 'SKILL.md'));

    await assert.rejects(
      () => resolveSafeDynamicSkillTarget(tempHome),
      /unsafe SKILL\.md target/,
    );

    const debugLogs = [];
    const { ctx } = createMockCtx();
    const state = mountMiniAppTools(ctx, {
      hub: { clients: new Map(), publish() {} },
      dshHome: tempHome,
      logger: { debug: (msg) => debugLogs.push(String(msg)) },
    });

    state.updateCatalog(SAMPLE_CATALOG);
    const logged = await waitForCondition(() => debugLogs.some((m) => m.includes('unsafe SKILL.md target')));
    assert.equal(logged, true, 'expected SKILL.md symlink rejection to be logged');
    assert.equal(readFileSync(outsideTarget, 'utf8'), 'DO_NOT_TOUCH', 'outside symlink target must remain intact');
    assert.equal(lstatSync(join(skillDir, 'SKILL.md')).isSymbolicLink(), true, 'symlink itself must not be replaced');
    assert.deepEqual(readdirSync(skillDir), ['SKILL.md'], 'no stray temp files should remain');
    state.dispose();

    // Dangling symlink at SKILL.md must also be rejected
    const danglingSkillDir = join(tempHomeDangling, 'skills', 'grassbag-miniapp-skills');
    mkdirSync(danglingSkillDir, { recursive: true });
    const danglingTarget = join(outsideDir, 'nonexistent-victim.txt');
    symlinkSync(danglingTarget, join(danglingSkillDir, 'SKILL.md'));
    await assert.rejects(
      () => resolveSafeDynamicSkillTarget(tempHomeDangling),
      /unsafe SKILL\.md target/,
    );
    assert.equal(existsSync(danglingTarget), false);

    // Directory at SKILL.md must also be rejected
    const dirTarget = join(tempHomeDir, 'skills', 'grassbag-miniapp-skills', 'SKILL.md');
    mkdirSync(dirTarget, { recursive: true });
    await assert.rejects(
      () => resolveSafeDynamicSkillTarget(tempHomeDir),
      /unsafe SKILL\.md target/,
    );
    assert.equal(lstatSync(dirTarget).isDirectory(), true);
  } finally {
    rmSync(tempHome, { recursive: true, force: true });
    rmSync(outsideDir, { recursive: true, force: true });
    rmSync(tempHomeDangling, { recursive: true, force: true });
    rmSync(tempHomeDir, { recursive: true, force: true });
  }
});

test('syncDynamicSkillFile rejects empty, whitespace, NUL, and control-character dshHome values', async () => {
  const tempParent = mkdtempSync(join(tmpdir(), 'gb-r45-bad-home-'));
  try {
    const invalidHomes = [
      '',
      '   ',
      `${tempParent}/evil\x00home`,
      `${tempParent}/evil\nhome`,
      `${tempParent}/evil\rhome`,
      `${tempParent}/evil\x07home`,
      `${tempParent}/evil\x7fhome`,
    ];

    for (const badHome of invalidHomes) {
      await assert.rejects(
        () => resolveSafeDynamicSkillTarget(badHome),
        /invalid dshHome/,
        `resolveSafeDynamicSkillTarget should reject ${JSON.stringify(badHome)}`,
      );

      const debugLogs = [];
      const { ctx } = createMockCtx();
      const state = mountMiniAppTools(ctx, {
        hub: { clients: new Map(), publish() {} },
        dshHome: badHome,
        logger: { debug: (msg) => debugLogs.push(String(msg)) },
      });

      state.updateCatalog(SAMPLE_CATALOG);
      const logged = await waitForCondition(() => debugLogs.some((m) => m.includes('invalid dshHome')));
      assert.equal(logged, true, `mountMiniAppTools should reject invalid dshHome ${JSON.stringify(badHome)}`);
      state.dispose();
    }

    assert.deepEqual(readdirSync(tempParent), [], 'no directories should be created under tempParent');
  } finally {
    rmSync(tempParent, { recursive: true, force: true });
  }
});
