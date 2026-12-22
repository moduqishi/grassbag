import assert from 'node:assert/strict';
import {
  existsSync,
  lstatSync,
  mkdirSync,
  mkdtempSync,
  readdirSync,
  readFileSync,
  rmSync,
  symlinkSync,
  writeFileSync,
} from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { afterEach, test } from 'node:test';

import {
  disposeAllLiveLocalPresets,
  ensureBundledPresetsSeeded,
  ensureBundledSkillsSeeded,
  exportPresetZip,
  listBundledPresets,
  listPresetsEnriched,
  markBundledPresetRemoved,
  readBundledSeedState,
  readFileContainedNoFollow,
  readPresetEnriched,
  scanLocalPresetBundles,
  updateLocalPreset,
  writeFileAtomicNoFollow,
} from '../lib/preset-manager.js';

const cleanupDirs = [];
const prevEnv = {
  DSH_HOME: process.env.DSH_HOME,
  GB_BUNDLED_SKILLS_DIR: process.env.GB_BUNDLED_SKILLS_DIR,
  GB_BUNDLED_PRESETS_DIR: process.env.GB_BUNDLED_PRESETS_DIR,
  GB_PRESETS_ROOT: process.env.GB_PRESETS_ROOT,
};

function makeTmpDir(prefix = 'gb-r48-preset-sym-') {
  const dir = mkdtempSync(join(tmpdir(), prefix));
  cleanupDirs.push(dir);
  return dir;
}

function makeMinimalPatchYaml(id, name = id, persona = 'Safe local persona') {
  return [
    '- insert:',
    `    - id: preset-${id}`,
    "      name: '@deepseek-ai/dsh-agent-preset'",
    '      config:',
    `        id: ${id}`,
    `        name: ${name}`,
    '        description: Legitimate test preset',
    '        order: 20',
    '        plugins:',
    '          - id: persona',
    "            name: '@deepseek-ai/dsh-persona'",
    '            config:',
    '              prefix: |',
    `                ${persona}`,
    '',
  ].join('\n');
}

function writeLegitLocalPreset(rootDir, id, { name = id, patchRel = './cordis.patch.yml', persona = 'Legit persona' } = {}) {
  const dir = join(rootDir, id);
  mkdirSync(dir, { recursive: true });
  writeFileSync(
    join(dir, 'package.json'),
    JSON.stringify({
      name: `grassbag-preset-${id}`,
      version: '1.0.0',
      dsh: { bundle: { patch: patchRel } },
      grassbagPreset: { id, name, managedBy: 'grassbag' },
    }),
    'utf8',
  );
  const patchTarget = join(dir, patchRel.replace(/^\.\//, ''));
  mkdirSync(join(patchTarget, '..'), { recursive: true });
  writeFileSync(patchTarget, makeMinimalPatchYaml(id, name, persona), 'utf8');
  return dir;
}

function writeLegitBundledPreset(rootDir, folderName, id, { name = id, rev = 1, patchRel = './cordis.patch.yml' } = {}) {
  const dir = join(rootDir, folderName);
  mkdirSync(dir, { recursive: true });
  writeFileSync(
    join(dir, 'package.json'),
    JSON.stringify({
      name: `grassbag-preset-${id}`,
      version: '1.0.0',
      dsh: { bundle: { patch: patchRel } },
      grassbagPreset: { id, name, bundled: true, bundledRev: rev },
    }),
    'utf8',
  );
  const patchTarget = join(dir, patchRel.replace(/^\.\//, ''));
  mkdirSync(join(patchTarget, '..'), { recursive: true });
  writeFileSync(patchTarget, makeMinimalPatchYaml(id, name, `Bundled persona ${id}`), 'utf8');
  return dir;
}

afterEach(async () => {
  await disposeAllLiveLocalPresets();
  for (const [k, v] of Object.entries(prevEnv)) {
    if (v === undefined) delete process.env[k];
    else process.env[k] = v;
  }
  for (const dir of cleanupDirs.splice(0)) {
    rmSync(dir, { recursive: true, force: true });
  }
});

test('readFileContainedNoFollow enforces containment, blocks symlinks/dangling links/non-regular files, and enforces maxBytes', async () => {
  const base = makeTmpDir();
  const root = join(base, 'root');
  const outside = join(base, 'outside');
  mkdirSync(join(root, 'nested'), { recursive: true });
  mkdirSync(outside, { recursive: true });

  const legitPath = join(root, 'nested', 'ok.txt');
  writeFileSync(legitPath, 'hello-safe-world', 'utf8');
  const outsideSecret = join(outside, 'secret.txt');
  writeFileSync(outsideSecret, 'TOP_SECRET_VALUE', 'utf8');

  // Legitimate read (UTF-8 and Buffer)
  assert.equal(await readFileContainedNoFollow(root, legitPath, { maxBytes: 1024 }), 'hello-safe-world');
  const rawBuf = await readFileContainedNoFollow(root, legitPath, { maxBytes: 1024, encoding: null });
  assert.equal(Buffer.isBuffer(rawBuf), true);
  assert.equal(rawBuf.toString('utf8'), 'hello-safe-world');

  // Max-bytes enforcement
  await assert.rejects(
    () => readFileContainedNoFollow(root, legitPath, { maxBytes: 5 }),
    /exceeds max size/i,
  );

  // Direct symlink to external file
  const directLink = join(root, 'link.txt');
  symlinkSync(outsideSecret, directLink);
  await assert.rejects(
    () => readFileContainedNoFollow(root, directLink, { maxBytes: 1024 }),
    /symlink/i,
  );

  // Dangling symlink must throw symlink error, NOT ENOENT
  const danglingLink = join(root, 'dangling.txt');
  symlinkSync(join(outside, 'nonexistent.txt'), danglingLink);
  await assert.rejects(
    () => readFileContainedNoFollow(root, danglingLink, { maxBytes: 1024 }),
    (err) => err?.code !== 'ENOENT' && /symlink/i.test(String(err?.message || '')),
  );

  // Symlinked intermediate directory
  const linkedDir = join(root, 'linked-sub');
  symlinkSync(outside, linkedDir);
  await assert.rejects(
    () => readFileContainedNoFollow(root, join(linkedDir, 'secret.txt'), { maxBytes: 1024 }),
    /symlink/i,
  );

  // Lexical traversal / outside path
  await assert.rejects(
    () => readFileContainedNoFollow(root, join(root, '..', 'outside', 'secret.txt'), { maxBytes: 1024 }),
    /outside root/i,
  );
  await assert.rejects(
    () => readFileContainedNoFollow(root, outsideSecret, { maxBytes: 1024 }),
    /outside root/i,
  );

  // Symlinked root itself
  const symRoot = join(base, 'root-link');
  symlinkSync(root, symRoot);
  await assert.rejects(
    () => readFileContainedNoFollow(symRoot, join(symRoot, 'nested', 'ok.txt'), { maxBytes: 1024 }),
    /symlink|non-directory/i,
  );

  // Non-regular target (directory)
  await assert.rejects(
    () => readFileContainedNoFollow(root, join(root, 'nested'), { maxBytes: 1024 }),
    /non-regular/i,
  );
});

test('writeFileAtomicNoFollow writes atomically with 0o600 and refuses regular/dangling symlinks and boundary escapes', async () => {
  const base = makeTmpDir();
  const root = join(base, 'root');
  const subdir = join(root, 'sub');
  const outside = join(base, 'outside');
  mkdirSync(subdir, { recursive: true });
  mkdirSync(outside, { recursive: true });

  // Normal create + atomic replace
  await writeFileAtomicNoFollow(subdir, 'meta.json', '{"v":1}\n', { expectedRootReal: root });
  assert.equal(readFileSync(join(subdir, 'meta.json'), 'utf8'), '{"v":1}\n');
  if (process.platform !== 'win32') {
    assert.equal(lstatSync(join(subdir, 'meta.json')).mode & 0o777, 0o600);
  }
  await writeFileAtomicNoFollow(subdir, 'meta.json', '{"v":2}\n', { expectedRootReal: root });
  assert.equal(readFileSync(join(subdir, 'meta.json'), 'utf8'), '{"v":2}\n');
  assert.deepEqual(readdirSync(subdir), ['meta.json'], 'no stray temp files after atomic write');

  // Existing symlink pointing to outside file
  const victim = join(outside, 'victim.json');
  writeFileSync(victim, '{"untouched":true}', 'utf8');
  const symTarget = join(subdir, 'sym.json');
  symlinkSync(victim, symTarget);
  await assert.rejects(
    () => writeFileAtomicNoFollow(subdir, 'sym.json', '{"pwned":true}', { expectedRootReal: root }),
    /symlink|non-regular/i,
  );
  assert.equal(readFileSync(victim, 'utf8'), '{"untouched":true}', 'victim file must not be overwritten');
  assert.equal(lstatSync(symTarget).isSymbolicLink(), true, 'symlink must remain untouched');

  // Existing dangling symlink pointing to non-existent outside file
  const danglingTarget = join(outside, 'must-not-be-created.json');
  const danglingLink = join(subdir, 'dangling.json');
  symlinkSync(danglingTarget, danglingLink);
  await assert.rejects(
    () => writeFileAtomicNoFollow(subdir, 'dangling.json', '{"pwned":true}', { expectedRootReal: root }),
    /symlink|non-regular/i,
  );
  assert.equal(existsSync(danglingTarget), false, 'dangling symlink target must not be created');
  assert.equal(lstatSync(danglingLink).isSymbolicLink(), true);

  // Symlinked target directory
  const symDir = join(root, 'sym-dir');
  symlinkSync(outside, symDir);
  await assert.rejects(
    () => writeFileAtomicNoFollow(symDir, 'escape.json', 'x', { expectedRootReal: root }),
    /symlink|non-directory/i,
  );
  assert.equal(existsSync(join(outside, 'escape.json')), false);

  // Directory outside expectedRootReal
  await assert.rejects(
    () => writeFileAtomicNoFollow(outside, 'escape2.json', 'x', { expectedRootReal: root }),
    /outside expected root/i,
  );

  // Unsafe filenames
  await assert.rejects(() => writeFileAtomicNoFollow(subdir, '../escape.json', 'x'), /unsafe filename/i);
  await assert.rejects(() => writeFileAtomicNoFollow(subdir, 'a/b.json', 'x'), /unsafe filename/i);

  // No stray temp files left anywhere
  assert.equal(
    readdirSync(subdir).some((name) => name.includes('.gbridge-tmp-')),
    false,
    'no stray temp files should remain after rejections',
  );
});

test('seedBundledSkills rejects regular and dangling .grassbag-skill-seed.json symlinks without overwriting or creating external files', async () => {
  const base = makeTmpDir();
  const bundledSkillsDir = join(base, 'bundled-skills');
  const skillSrcDir = join(bundledSkillsDir, 'demo-skill');
  mkdirSync(join(skillSrcDir, 'refs'), { recursive: true });
  writeFileSync(join(skillSrcDir, 'SKILL.md'), '---\nname: demo-skill\n---\n# Demo Skill v1\n', 'utf8');
  writeFileSync(join(skillSrcDir, 'refs', 'guide.md'), 'Guide v1\n', 'utf8');

  const outsideDir = join(base, 'outside');
  mkdirSync(outsideDir, { recursive: true });
  const victimFile = join(outsideDir, 'victim-config.json');
  writeFileSync(victimFile, '{"keep":"intact"}', 'utf8');
  const nonExistentOutside = join(outsideDir, 'dangling-target.json');

  process.env.GB_BUNDLED_SKILLS_DIR = bundledSkillsDir;

  // Case 1: Regular symlink at .grassbag-skill-seed.json
  const home1 = join(base, 'home-regular-sym');
  const destSkill1 = join(home1, 'skills', 'demo-skill');
  mkdirSync(destSkill1, { recursive: true });
  symlinkSync(victimFile, join(destSkill1, '.grassbag-skill-seed.json'));

  const res1 = await ensureBundledSkillsSeeded({
    ctx: { dshHome: home1 },
    logger: { warn() {}, debug() {}, info() {} },
    force: true,
  });
  assert.equal(res1.seeded.length, 0);
  assert.ok(res1.errors.some((e) => e.id === 'demo-skill'), 'must report error for symlinked seed metadata');
  assert.equal(readFileSync(victimFile, 'utf8'), '{"keep":"intact"}', 'external victim file must never be overwritten');
  assert.equal(lstatSync(join(destSkill1, '.grassbag-skill-seed.json')).isSymbolicLink(), true);
  assert.equal(readdirSync(destSkill1).some((n) => n.includes('.gbridge-tmp-')), false);

  // Case 2: Dangling symlink at .grassbag-skill-seed.json
  const home2 = join(base, 'home-dangling-sym');
  const destSkill2 = join(home2, 'skills', 'demo-skill');
  mkdirSync(destSkill2, { recursive: true });
  symlinkSync(nonExistentOutside, join(destSkill2, '.grassbag-skill-seed.json'));

  const res2 = await ensureBundledSkillsSeeded({
    ctx: { dshHome: home2 },
    logger: { warn() {}, debug() {}, info() {} },
    force: true,
  });
  assert.equal(res2.seeded.length, 0);
  assert.ok(res2.errors.some((e) => e.id === 'demo-skill'), 'must report error for dangling seed metadata symlink');
  assert.equal(existsSync(nonExistentOutside), false, 'dangling symlink target must never be created');
  assert.equal(lstatSync(join(destSkill2, '.grassbag-skill-seed.json')).isSymbolicLink(), true);

  // Case 3: Skill directory itself is a symlink (regular & dangling)
  const home3 = join(base, 'home-skill-dir-sym');
  mkdirSync(join(home3, 'skills'), { recursive: true });
  symlinkSync(outsideDir, join(home3, 'skills', 'demo-skill'));

  const res3 = await ensureBundledSkillsSeeded({
    ctx: { dshHome: home3 },
    logger: { warn() {}, debug() {}, info() {} },
    force: true,
  });
  assert.equal(res3.seeded.length, 0);
  assert.ok(res3.errors.some((e) => e.id === 'demo-skill'));
  assert.equal(existsSync(join(outsideDir, 'SKILL.md')), false, 'must not write SKILL.md into symlinked skill dir');
  assert.equal(existsSync(join(outsideDir, '.grassbag-skill-seed.json')), false);

  const home4 = join(base, 'home-dangling-dir-sym');
  mkdirSync(join(home4, 'skills'), { recursive: true });
  const danglingDirTarget = join(outsideDir, 'must-not-mkdir');
  symlinkSync(danglingDirTarget, join(home4, 'skills', 'demo-skill'));

  const res4 = await ensureBundledSkillsSeeded({
    ctx: { dshHome: home4 },
    logger: { warn() {}, debug() {}, info() {} },
    force: true,
  });
  assert.equal(res4.seeded.length, 0);
  assert.ok(res4.errors.some((e) => e.id === 'demo-skill'));
  assert.equal(existsSync(danglingDirTarget), false);

  // Case 4: <dshHome>/skills root itself is a symlink
  const home5 = join(base, 'home-skills-root-sym');
  mkdirSync(home5, { recursive: true });
  symlinkSync(outsideDir, join(home5, 'skills'));

  const res5 = await ensureBundledSkillsSeeded({
    ctx: { dshHome: home5 },
    logger: { warn() {}, debug() {}, info() {} },
    force: true,
  });
  assert.equal(res5.seeded.length, 0);
  assert.ok(res5.errors.length > 0);
  assert.equal(existsSync(join(outsideDir, 'demo-skill')), false);

  // Case 5: SKILL.md target file is a dangling symlink
  const home6 = join(base, 'home-skillmd-dangling');
  const destSkill6 = join(home6, 'skills', 'demo-skill');
  mkdirSync(destSkill6, { recursive: true });
  const danglingSkillTarget = join(outsideDir, 'dangling-skill.md');
  symlinkSync(danglingSkillTarget, join(destSkill6, 'SKILL.md'));

  const res6 = await ensureBundledSkillsSeeded({
    ctx: { dshHome: home6 },
    logger: { warn() {}, debug() {}, info() {} },
    force: true,
  });
  assert.equal(res6.seeded.length, 0);
  assert.ok(res6.errors.some((e) => e.id === 'demo-skill'));
  assert.equal(existsSync(danglingSkillTarget), false);

  // Case 6: Legitimate clean home seeds, upgrades untouched files, and preserves user edits
  const cleanHome = join(base, 'home-clean');
  const okSeed = await ensureBundledSkillsSeeded({
    ctx: { dshHome: cleanHome },
    logger: { warn() {}, debug() {}, info() {} },
    force: true,
  });
  assert.deepEqual(okSeed.seeded, ['demo-skill']);
  assert.deepEqual(okSeed.errors, []);
  const seededSkillDir = join(cleanHome, 'skills', 'demo-skill');
  assert.equal(readFileSync(join(seededSkillDir, 'SKILL.md'), 'utf8'), '---\nname: demo-skill\n---\n# Demo Skill v1\n');
  assert.equal(readFileSync(join(seededSkillDir, 'refs', 'guide.md'), 'utf8'), 'Guide v1\n');
  assert.equal(existsSync(join(seededSkillDir, '.grassbag-skill-seed.json')), true);
  assert.equal(readdirSync(seededSkillDir).some((n) => n.includes('.gbridge-tmp-')), false);

  // Upgrade bundled file -> updates untouched file cleanly
  writeFileSync(join(skillSrcDir, 'SKILL.md'), '---\nname: demo-skill\n---\n# Demo Skill v2\n', 'utf8');
  const okUpgrade = await ensureBundledSkillsSeeded({
    ctx: { dshHome: cleanHome },
    logger: { warn() {}, debug() {}, info() {} },
    force: true,
  });
  assert.deepEqual(okUpgrade.upgraded, ['demo-skill']);
  assert.equal(readFileSync(join(seededSkillDir, 'SKILL.md'), 'utf8'), '---\nname: demo-skill\n---\n# Demo Skill v2\n');
});

test('scanLocalPresetBundles blocks symlink leaks in package.json, cordis.patch.yml, custom patch, subdirs, and root while scanning valid presets', async () => {
  const base = makeTmpDir();
  const presetsRoot = join(base, 'grassbag-presets');
  const outside = join(base, 'outside');
  mkdirSync(presetsRoot, { recursive: true });
  mkdirSync(outside, { recursive: true });

  const secretMarker = 'SUPER_SECRET_HOST_CREDENTIAL_R48_XYZ';
  const secretFile = join(outside, 'secret.txt');
  writeFileSync(secretFile, `prefix: ${secretMarker}\n`, 'utf8');
  const secretPkg = join(outside, 'secret-pkg.json');
  writeFileSync(
    secretPkg,
    JSON.stringify({
      name: 'leaked-pkg',
      version: '1.0.0',
      description: secretMarker,
      dsh: { bundle: { patch: './cordis.patch.yml' } },
      grassbagPreset: { id: 'pkg-leak', name: secretMarker },
    }),
    'utf8',
  );

  // 1) Legitimate local preset
  writeLegitLocalPreset(presetsRoot, 'legit-one', { name: '正常本地预设', persona: 'Safe assistant' });

  // 2) Malicious preset with symlinked package.json
  const symPkgDir = join(presetsRoot, 'mal-sym-pkg');
  mkdirSync(symPkgDir, { recursive: true });
  symlinkSync(secretPkg, join(symPkgDir, 'package.json'));
  writeFileSync(join(symPkgDir, 'cordis.patch.yml'), makeMinimalPatchYaml('mal-sym-pkg'), 'utf8');

  // 3) Malicious preset with symlinked cordis.patch.yml
  const symPatchDir = join(presetsRoot, 'mal-sym-patch');
  mkdirSync(symPatchDir, { recursive: true });
  writeFileSync(
    join(symPatchDir, 'package.json'),
    JSON.stringify({ name: 'grassbag-preset-mal-sym-patch', version: '1.0.0', dsh: { bundle: { patch: './cordis.patch.yml' } } }),
    'utf8',
  );
  symlinkSync(secretFile, join(symPatchDir, 'cordis.patch.yml'));

  // 4) Malicious preset with dangling symlink cordis.patch.yml
  const danglingPatchDir = join(presetsRoot, 'mal-dangling-patch');
  mkdirSync(danglingPatchDir, { recursive: true });
  writeFileSync(
    join(danglingPatchDir, 'package.json'),
    JSON.stringify({ name: 'grassbag-preset-mal-dangling', version: '1.0.0', dsh: { bundle: { patch: './cordis.patch.yml' } } }),
    'utf8',
  );
  symlinkSync(join(outside, 'does-not-exist.yml'), join(danglingPatchDir, 'cordis.patch.yml'));

  // 5) Malicious preset with custom pkg.dsh.bundle.patch pointing to symlink file
  const customPatchLinkDir = join(presetsRoot, 'mal-custom-patch-link');
  mkdirSync(customPatchLinkDir, { recursive: true });
  writeFileSync(
    join(customPatchLinkDir, 'package.json'),
    JSON.stringify({ name: 'grassbag-preset-mal-custom', version: '1.0.0', dsh: { bundle: { patch: './custom/leak.yml' } } }),
    'utf8',
  );
  mkdirSync(join(customPatchLinkDir, 'custom'), { recursive: true });
  symlinkSync(secretFile, join(customPatchLinkDir, 'custom', 'leak.yml'));

  // 6) Malicious preset with custom pkg.dsh.bundle.patch traversing a symlinked subdirectory
  const customSubLinkDir = join(presetsRoot, 'mal-sub-dir-link');
  mkdirSync(customSubLinkDir, { recursive: true });
  writeFileSync(
    join(customSubLinkDir, 'package.json'),
    JSON.stringify({ name: 'grassbag-preset-mal-subdir', version: '1.0.0', dsh: { bundle: { patch: './linked-dir/secret.txt' } } }),
    'utf8',
  );
  symlinkSync(outside, join(customSubLinkDir, 'linked-dir'));

  // 7) Malicious preset with lexical traversal in pkg.dsh.bundle.patch
  const traversalDir = join(presetsRoot, 'mal-traversal');
  mkdirSync(traversalDir, { recursive: true });
  writeFileSync(
    join(traversalDir, 'package.json'),
    JSON.stringify({ name: 'grassbag-preset-mal-trav', version: '1.0.0', dsh: { bundle: { patch: '../../outside/secret.txt' } } }),
    'utf8',
  );

  // 8) Symlinked preset directory itself
  const outsidePresetDir = writeLegitLocalPreset(outside, 'outside-preset', { name: secretMarker, persona: secretMarker });
  symlinkSync(outsidePresetDir, join(presetsRoot, 'mal-dir-link'));

  const logger = { warn() {}, debug() {}, info() {} };
  const scanned = await scanLocalPresetBundles(presetsRoot, logger, { fresh: true });
  assert.deepEqual(
    scanned.map((p) => p.id),
    ['legit-one'],
    'only the legitimate non-symlink local preset may be returned',
  );
  assert.equal(JSON.stringify(scanned).includes(secretMarker), false, 'secret content must never leak into scan output');

  // Verify /presets enriched listing, read, and export also never leak
  const ctx = { gbridgePresetsRoot: presetsRoot, logger };
  const listed = await listPresetsEnriched({ ctx, gateway: null, peer: null });
  assert.deepEqual(listed.presets.map((p) => p.id), ['legit-one']);
  assert.equal(JSON.stringify(listed).includes(secretMarker), false);

  const detail = await readPresetEnriched({ ctx, gateway: null, peer: null, presetId: 'legit-one' });
  assert.equal(detail.id, 'legit-one');
  assert.match(detail.personaPrefix, /Safe assistant/);

  const exported = await exportPresetZip({ ctx, gateway: null, peer: null, presetId: 'legit-one' });
  assert.equal(exported.buffer.toString('utf8').includes(secretMarker), false);

  // Symlinked presetsRoot itself must return empty
  const symPresetsRoot = join(base, 'presets-root-link');
  symlinkSync(presetsRoot, symPresetsRoot);
  assert.deepEqual(await scanLocalPresetBundles(symPresetsRoot, logger, { fresh: true }), []);
});

test('updateLocalPreset refuses to copy symlinked companion files from existing preset directory', async () => {
  const base = makeTmpDir();
  const presetsRoot = join(base, 'grassbag-presets');
  const outside = join(base, 'outside');
  mkdirSync(presetsRoot, { recursive: true });
  mkdirSync(outside, { recursive: true });

  const secret = 'COMPANION_SYMLINK_SECRET_R48';
  const secretPath = join(outside, 'secret.md');
  writeFileSync(secretPath, secret, 'utf8');

  const presetDir = writeLegitLocalPreset(presetsRoot, 'editable-one', { name: '可编辑预设' });
  writeFileSync(join(presetDir, 'NOTES.md'), 'Legit note', 'utf8');
  symlinkSync(secretPath, join(presetDir, 'LEAK.md'));

  const ctx = { gbridgePresetsRoot: presetsRoot, logger: { warn() {}, debug() {}, info() {} } };
  await updateLocalPreset({
    ctx,
    gateway: null,
    hub: null,
    peer: null,
    presetId: 'editable-one',
    body: { name: '已更新预设', personaPrefix: 'Updated persona' },
  });

  assert.equal(existsSync(join(presetsRoot, 'editable-one', 'NOTES.md')), true);
  assert.equal(readFileSync(join(presetsRoot, 'editable-one', 'NOTES.md'), 'utf8'), 'Legit note');
  assert.equal(existsSync(join(presetsRoot, 'editable-one', 'LEAK.md')), false, 'symlinked companion file must not be copied');
});

test('listBundledPresets blocks symlinked package.json, patch, subdirs, sidecar, and bundled root while loading valid bundled presets', async () => {
  const base = makeTmpDir();
  const bundledRoot = join(base, 'bundled-presets');
  const outside = join(base, 'outside');
  mkdirSync(bundledRoot, { recursive: true });
  mkdirSync(outside, { recursive: true });

  const secretMarker = 'BUNDLED_SECRET_LEAK_R48';
  const secretPatch = join(outside, 'secret.yml');
  writeFileSync(secretPatch, makeMinimalPatchYaml('leaked', secretMarker, secretMarker), 'utf8');
  const secretPkg = join(outside, 'pkg.json');
  writeFileSync(
    secretPkg,
    JSON.stringify({
      name: 'grassbag-preset-leaked',
      version: '1.0.0',
      dsh: { bundle: { patch: './cordis.patch.yml' } },
      grassbagPreset: { id: 'leaked', name: secretMarker, bundled: true, bundledRev: 1 },
    }),
    'utf8',
  );

  // 1) Legitimate bundled preset
  const legitDir = writeLegitBundledPreset(bundledRoot, 'good-bundled', 'good-bundled', { name: '合法内置预设' });
  // Attach a symlinked preset.definition.json sidecar to verify sidecar symlink is ignored safely
  const fakeDef = join(outside, 'fake-def.json');
  writeFileSync(
    fakeDef,
    JSON.stringify({ schemaVersion: 1, sourceSha256: 'any', definition: { id: 'pwn', plugins: [] } }),
    'utf8',
  );
  symlinkSync(fakeDef, join(legitDir, 'preset.definition.json'));

  // 2) Symlinked package.json
  const symPkgDir = join(bundledRoot, 'bad-pkg');
  mkdirSync(symPkgDir, { recursive: true });
  symlinkSync(secretPkg, join(symPkgDir, 'package.json'));
  writeFileSync(join(symPkgDir, 'cordis.patch.yml'), makeMinimalPatchYaml('bad-pkg'), 'utf8');

  // 3) Symlinked cordis.patch.yml
  const symPatchDir = join(bundledRoot, 'bad-patch');
  mkdirSync(symPatchDir, { recursive: true });
  writeFileSync(
    join(symPatchDir, 'package.json'),
    JSON.stringify({
      name: 'grassbag-preset-bad-patch',
      version: '1.0.0',
      dsh: { bundle: { patch: './cordis.patch.yml' } },
      grassbagPreset: { id: 'bad-patch', name: 'Bad Patch', bundled: true, bundledRev: 1 },
    }),
    'utf8',
  );
  symlinkSync(secretPatch, join(symPatchDir, 'cordis.patch.yml'));

  // 4) Symlinked intermediate directory in custom patch
  const symSubDir = join(bundledRoot, 'bad-sub');
  mkdirSync(symSubDir, { recursive: true });
  writeFileSync(
    join(symSubDir, 'package.json'),
    JSON.stringify({
      name: 'grassbag-preset-bad-sub',
      version: '1.0.0',
      dsh: { bundle: { patch: './sub/secret.yml' } },
      grassbagPreset: { id: 'bad-sub', name: 'Bad Sub', bundled: true, bundledRev: 1 },
    }),
    'utf8',
  );
  symlinkSync(outside, join(symSubDir, 'sub'));

  // 5) Symlinked bundled preset directory
  const outsideBundled = writeLegitBundledPreset(outside, 'outside-bundled', 'outside-bundled', { name: secretMarker });
  symlinkSync(outsideBundled, join(bundledRoot, 'bad-dir-link'));

  process.env.GB_BUNDLED_PRESETS_DIR = bundledRoot;
  const logger = { warn() {}, debug() {}, info() {} };
  const bundled = await listBundledPresets(logger);

  assert.deepEqual(bundled.map((b) => b.id), ['good-bundled']);
  assert.equal(bundled[0].definition, null, 'symlinked preset.definition.json sidecar must be ignored');
  assert.equal(JSON.stringify(bundled).includes(secretMarker), false);

  // Symlinked bundled root itself must return empty
  const symBundledRoot = join(base, 'bundled-root-link');
  symlinkSync(bundledRoot, symBundledRoot);
  process.env.GB_BUNDLED_PRESETS_DIR = symBundledRoot;
  await disposeAllLiveLocalPresets();
  assert.deepEqual(await listBundledPresets(logger), []);
});

test('readBundledSeedState and writeBundledSeedState block symlinks, dangling symlinks, and oversized state files', async () => {
  const base = makeTmpDir();
  const outside = join(base, 'outside');
  mkdirSync(outside, { recursive: true });

  const outsideState = join(outside, 'stolen-state.json');
  writeFileSync(
    outsideState,
    JSON.stringify({ schemaVersion: 1, presets: { lcs: { state: 'removed', removedAt: '2026-01-01T00:00:00Z', removedRev: 99 } } }),
    'utf8',
  );

  // Case 1: Symlinked .grassbag-bundled-state.json must not be read
  const root1 = join(base, 'root-sym-state');
  mkdirSync(root1, { recursive: true });
  symlinkSync(outsideState, join(root1, '.grassbag-bundled-state.json'));

  const state1 = await readBundledSeedState({ gbridgePresetsRoot: root1 }, { warn() {}, debug() {} });
  assert.deepEqual(state1, { schemaVersion: 1, presets: {} }, 'symlinked seed state must fail closed to empty');

  // Case 2: Symlinked presets root must not be read
  const realRoot = join(base, 'real-root');
  mkdirSync(realRoot, { recursive: true });
  writeFileSync(
    join(realRoot, '.grassbag-bundled-state.json'),
    JSON.stringify({ schemaVersion: 1, presets: { lcs: { state: 'adopted', revision: 1 } } }),
    'utf8',
  );
  const symRoot = join(base, 'sym-root');
  symlinkSync(realRoot, symRoot);

  const stateFromSymRoot = await readBundledSeedState({ gbridgePresetsRoot: symRoot }, { warn() {}, debug() {} });
  assert.deepEqual(stateFromSymRoot, { schemaVersion: 1, presets: {} });

  // Legitimate regular state file in realRoot reads cleanly
  const legitState = await readBundledSeedState({ gbridgePresetsRoot: realRoot }, { warn() {}, debug() {} });
  assert.equal(legitState.presets.lcs?.state, 'adopted');

  // Case 3: Oversized .grassbag-bundled-state.json (> 1 MiB) is rejected
  const rootOversize = join(base, 'root-oversize');
  mkdirSync(rootOversize, { recursive: true });
  const bigPad = 'a'.repeat(1024 * 1024 + 256);
  writeFileSync(
    join(rootOversize, '.grassbag-bundled-state.json'),
    JSON.stringify({ schemaVersion: 1, presets: { huge: { pad: bigPad } } }),
    'utf8',
  );
  const oversizeState = await readBundledSeedState({ gbridgePresetsRoot: rootOversize }, { warn() {}, debug() {} });
  assert.deepEqual(oversizeState, { schemaVersion: 1, presets: {} });

  // Case 4: Writing bundled seed state refuses symlink & dangling symlink targets without touching external files
  const bundledRoot = join(base, 'bundled-for-write');
  writeLegitBundledPreset(bundledRoot, 'sample-bundled', 'sample-bundled', { name: '样例内置预设' });
  process.env.GB_BUNDLED_PRESETS_DIR = bundledRoot;
  await disposeAllLiveLocalPresets();

  const victimWriteTarget = join(outside, 'victim-state-write.json');
  writeFileSync(victimWriteTarget, '{"keep":"do-not-overwrite"}', 'utf8');
  const rootWriteSym = join(base, 'root-write-sym');
  mkdirSync(rootWriteSym, { recursive: true });
  symlinkSync(victimWriteTarget, join(rootWriteSym, '.grassbag-bundled-state.json'));

  await markBundledPresetRemoved({
    ctx: { gbridgePresetsRoot: rootWriteSym },
    presetId: 'sample-bundled',
    logger: { warn() {}, debug() {} },
  });
  assert.equal(readFileSync(victimWriteTarget, 'utf8'), '{"keep":"do-not-overwrite"}');
  assert.equal(lstatSync(join(rootWriteSym, '.grassbag-bundled-state.json')).isSymbolicLink(), true);

  // Dangling symlink at .grassbag-bundled-state.json during ensureBundledPresetsSeeded
  const danglingWriteTarget = join(outside, 'dangling-state-write.json');
  const rootWriteDangling = join(base, 'root-write-dangling');
  mkdirSync(rootWriteDangling, { recursive: true });
  symlinkSync(danglingWriteTarget, join(rootWriteDangling, '.grassbag-bundled-state.json'));

  await disposeAllLiveLocalPresets();
  await ensureBundledPresetsSeeded({
    ctx: { gbridgePresetsRoot: rootWriteDangling, logger: { warn() {}, debug() {}, info() {} } },
    gateway: null,
    peer: null,
  });
  assert.equal(existsSync(danglingWriteTarget), false, 'dangling bundled state symlink target must never be created');
  assert.equal(lstatSync(join(rootWriteDangling, '.grassbag-bundled-state.json')).isSymbolicLink(), true);
});
