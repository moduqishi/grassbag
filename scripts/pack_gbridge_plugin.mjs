import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import crypto from 'node:crypto';
import { execFileSync } from 'node:child_process';
import { fileURLToPath } from 'node:url';

const ROOT_DIR = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const DEFAULT_PLUGIN_DIR = path.join(ROOT_DIR, 'packages', 'dsh-gbridge');

export const REQUIRED_TARBALL_ENTRIES = [
  'package/package.json',
  'package/cordis.patch.yml',
  'package/icon.svg',
  'package/lib/index.js',
  'package/lib/client.js',
  'package/lib/content-contract.js',
  'package/lib/diagnostics.js',
  'package/lib/ephemeral-sessions.js',
  'package/lib/ephemeral-sqlite-purge.js',
  'package/lib/gateway.js',
  'package/lib/stream-hub.js',
  'package/lib/ws-server.js',
  'package/lib/normalizer.js',
  'package/lib/workspace-search.js',
  'package/lib/domains/chat.js',
  'package/lib/domains/meta.js',
  'package/lib/domains/system.js',
  'package/lib/domains/workspace.js',
  'package/lib/qr-svg.js',
  'package/lib/pairing-ui.js',
  'package/lib/plugin-auto-update.js',
  'package/lib/preset-manager.js',
  'package/lib/models-dev.js',
  'package/lib/miniapp-tools.js',
  'package/lib/miniapp-validator.js',
  'package/lib/miniapp-scaffold.js',
  'package/lib/miniapp-packager.js',
  'package/presets/xiaomajiang/package.json',
  'package/presets/xiaomajiang/cordis.patch.yml',
  'package/presets/xiaomajiang/preset.definition.json',
  'package/presets/xiaomajiang/prompt-inject.md',
  'package/skills/grassbag-miniapp-builder/SKILL.md',
  'package/locale/zh.json',
  'package/locale/en.json',
];

export function validateTarballEntries(rawEntries) {
  const entries = rawEntries instanceof Set ? rawEntries : new Set(rawEntries);
  const entryList = [...entries];
  if (entryList.some((entry) => entry.startsWith('package/test/'))) {
    const forbiddenTests = entryList.filter((entry) => entry.startsWith('package/test/'));
    throw new Error(
      `dsh-gbridge.tgz must not include development test files under package/test/ (found ${forbiddenTests.length}: ${forbiddenTests.slice(0, 5).join(', ')})`,
    );
  }
  for (const reqEntry of REQUIRED_TARBALL_ENTRIES) {
    if (!entries.has(reqEntry)) {
      throw new Error(`dsh-gbridge.tgz missing required entry: ${reqEntry}`);
    }
  }
  for (const entry of entries) {
    if (entry.includes('.DS_Store') || entry.includes('node_modules/')) {
      throw new Error(`dsh-gbridge.tgz contains disallowed file: ${entry}`);
    }
  }
}

function parseArgs(argv) {
  const options = {};
  for (let i = 0; i < argv.length; i += 1) {
    const token = argv[i];
    if (!token.startsWith('--')) continue;
    const key = token.slice(2);
    const next = argv[i + 1];
    if (!next || next.startsWith('--')) {
      options[key] = 'true';
    } else {
      options[key] = next;
      i += 1;
    }
  }
  return options;
}

export function packGbridgePlugin({
  pluginDir = DEFAULT_PLUGIN_DIR,
  outPath,
} = {}) {
  const pkg = JSON.parse(fs.readFileSync(path.join(pluginDir, 'package.json'), 'utf8'));
  if (pkg.private === true) {
    throw new Error('packages/dsh-gbridge/package.json must not be marked private');
  }
  const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), 'gbridge-pack-'));
  let createdOutDir = null;
  try {
    const packStdout = execFileSync(
      'npm',
      ['pack', '--pack-destination', tmpDir],
      { cwd: pluginDir, encoding: 'utf8', env: { ...process.env, COPYFILE_DISABLE: '1' } },
    ).trim();
    const tgzFiles = fs.readdirSync(tmpDir).filter((f) => f.endsWith('.tgz'));
    const generated = tgzFiles[0] || packStdout.split('\n').pop()?.trim();
    if (!generated) {
      throw new Error('npm pack did not emit a .tgz archive');
    }
    const generatedPath = path.join(tmpDir, generated);
    const listOut = execFileSync('tar', ['-tzf', generatedPath], { encoding: 'utf8' });
    const entries = new Set(listOut.split(/\r?\n/).filter(Boolean));
    validateTarballEntries(entries);

    let finalOut;
    if (outPath) {
      finalOut = path.resolve(outPath);
    } else {
      createdOutDir = fs.mkdtempSync(path.join(os.tmpdir(), 'gbridge-pack-out-'));
      finalOut = path.join(createdOutDir, 'dsh-gbridge.tgz');
    }
    fs.mkdirSync(path.dirname(finalOut), { recursive: true });
    fs.copyFileSync(generatedPath, finalOut);

    const bytes = fs.statSync(finalOut).size;
    const sha256 = crypto.createHash('sha256').update(fs.readFileSync(finalOut)).digest('hex');
    return {
      outPath: finalOut,
      fileName: path.basename(finalOut),
      version: pkg.version,
      bytes,
      sha256,
      entriesCount: entries.size,
    };
  } catch (err) {
    if (createdOutDir) {
      fs.rmSync(createdOutDir, { recursive: true, force: true });
    }
    throw err;
  } finally {
    fs.rmSync(tmpDir, { recursive: true, force: true });
  }
}

function main() {
  const opts = parseArgs(process.argv.slice(2));
  const outPath = opts.out || path.join(os.tmpdir(), 'dsh-gbridge.tgz');
  const result = packGbridgePlugin({ outPath });
  if (opts['github-output']) {
    const lines = [
      `plugin_name=${result.fileName}`,
      `plugin_path=${result.outPath}`,
      `plugin_sha=${result.sha256}`,
      `plugin_bytes=${result.bytes}`,
      `plugin_version=${result.version}`,
    ];
    fs.appendFileSync(opts['github-output'], `${lines.join('\n')}\n`, 'utf8');
  }
  process.stdout.write(`${JSON.stringify(result)}\n`);
}

if (process.argv[1] && path.resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  try {
    main();
  } catch (err) {
    process.stderr.write(`${err instanceof Error ? err.message : String(err)}\n`);
    process.exitCode = 1;
  }
}
