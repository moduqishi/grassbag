#!/usr/bin/env node
/**
 * GrassBag macOS Managed Headless DSH Core Launcher
 *
 * Boots either:
 *   1. DSH Desktop Core (`DeepSeek Harness.app` embedded Node + `app.asar/dsh`, reusing
 *      `~/.dsh/profiles/desktop` or falling back to `web` profile if Desktop was never opened)
 *   2. DSH CLI Core (`@deepseek-ai/dsh` installed via npm / Homebrew / nvm / pnpm / volta,
 *      booting `--profile web`)
 *
 * Zero external configuration required:
 *   - Injects GrassBag's bundled `dsh-gbridge` cleanly via `--patch` / `patchFiles`
 *     (disabling any older `id: gbridge` entry in the user's profile to prevent conflicts)
 *   - Uses a per-boot `GBRIDGE_TOKEN` on loopback `127.0.0.1:0` (OS-assigned free port)
 *   - Disables redundant LAN port (:3081) & mDNS (`GBRIDGE_LAN_ENABLED=0`, `GBRIDGE_MDNS=0`)
 *     so it never collides with an open DSH Desktop window or another `dsh web` instance
 *   - Emits a single machine-readable `GRASSBAG_READY <json>` line on stdout once ready
 *   - Cleanly shuts down on SIGTERM, SIGINT, or parent stdin/PID death (zero orphan processes)
 */

import { existsSync, mkdirSync, readFileSync, unlinkSync, writeFileSync } from 'node:fs';
import { spawn } from 'node:child_process';
import { delimiter, dirname, join, resolve } from 'node:path';
import { homedir, tmpdir } from 'node:os';
import { pathToFileURL } from 'node:url';

export function parseCliArgs(argv) {
  const opts = {};
  for (let i = 0; i < argv.length; i += 1) {
    const tok = argv[i];
    if (!tok.startsWith('--')) continue;
    const key = tok.slice(2);
    const next = argv[i + 1];
    if (!next || next.startsWith('--')) {
      opts[key] = 'true';
    } else {
      opts[key] = next;
      i += 1;
    }
  }
  return opts;
}

export function buildGrassBagPatchYaml(gbridgeEntryPath, { disableExistingGbridge = true } = {}) {
  const safePath = JSON.stringify(resolve(gbridgeEntryPath));
  const lines = ['# GrassBag managed local macOS Cordis overlay'];
  if (disableExistingGbridge) {
    lines.push('- id: gbridge');
    lines.push('  disabled: true');
  }
  lines.push('- insert:');
  lines.push('  - id: grassbag-managed-gbridge');
  lines.push(`    name: ${safePath}`);
  return `${lines.join('\n')}\n`;
}

export function extractDshWebUrlFromLine(line) {
  if (typeof line !== 'string' || !line) return null;
  const m = line.match(/https?:\/\/(?:127\.0\.0\.1|localhost|\[::1\]):(\d+)(?:\/[^\s]*)?/i);
  if (!m) return null;
  const port = Number(m[1]);
  if (!Number.isInteger(port) || port <= 0 || port > 65535) return null;
  const proto = m[0].toLowerCase().startsWith('https://') ? 'https:' : 'http:';
  return { url: `${proto}//127.0.0.1:${port}`, port };
}

export function profileHasGbridgeEntry(profileDir) {
  try {
    const pkgPath = join(profileDir, 'package.json');
    if (existsSync(pkgPath)) {
      const pkg = JSON.parse(readFileSync(pkgPath, 'utf8'));
      const bundles = pkg?.dsh?.profile?.bundles;
      if (Array.isArray(bundles) && bundles.some((b) => String(b).includes('dsh-gbridge'))) {
        return true;
      }
    }
    const patchPath = join(profileDir, 'cordis.patch.yml');
    if (existsSync(patchPath)) {
      const raw = readFileSync(patchPath, 'utf8');
      if (/\bid:\s*gbridge\b/.test(raw) || raw.includes('dsh-gbridge')) {
        return true;
      }
    }
  } catch {
    // Ignore unreadable profile metadata and default to safe non-disable insert.
  }
  return false;
}

function readPackageVersionSafe(pkgJsonPath) {
  try {
    if (!existsSync(pkgJsonPath)) return '';
    const pkg = JSON.parse(readFileSync(pkgJsonPath, 'utf8'));
    return typeof pkg?.version === 'string' ? pkg.version.trim() : '';
  } catch {
    return '';
  }
}

function writeTempPatchFile(gbridgeEntryPath, { disableExistingGbridge }) {
  const dir = join(tmpdir(), 'grassbag-mac-dsh');
  mkdirSync(dir, { recursive: true, mode: 0o700 });
  const filePath = join(dir, `patch-${process.pid}-${Date.now()}.yml`);
  const yaml = buildGrassBagPatchYaml(gbridgeEntryPath, { disableExistingGbridge });
  writeFileSync(filePath, yaml, { mode: 0o600 });
  return filePath;
}

function cleanupFileSilent(filePath) {
  if (!filePath) return;
  try {
    if (existsSync(filePath)) unlinkSync(filePath);
  } catch {
    // Ignore cleanup errors on exit.
  }
}

function emitReady(payload) {
  process.stdout.write(`GRASSBAG_READY ${JSON.stringify(payload)}\n`);
}

function installParentWatchdog(parentPid, onParentGone) {
  const ppid = Number(parentPid);
  if (!Number.isInteger(ppid) || ppid <= 1) return null;
  const timer = setInterval(() => {
    try {
      process.kill(ppid, 0);
    } catch {
      clearInterval(timer);
      onParentGone();
    }
  }, 2500);
  timer.unref?.();
  return timer;
}

async function waitForBridgeCapabilities(baseUrl, token, timeoutMs = 15000) {
  const deadline = Date.now() + timeoutMs;
  const headers = token ? { Authorization: `Bearer ${token}` } : {};
  let lastStatus = 0;
  while (Date.now() < deadline) {
    try {
      const resp = await fetch(`${baseUrl}/gbridge/v1/capabilities`, {
        headers,
        signal: AbortSignal.timeout(1500),
      });
      lastStatus = resp.status;
      if (resp.ok) {
        const json = await resp.json().catch(() => ({}));
        return { ok: true, caps: json };
      }
    } catch {
      // Wait and retry until ready.
    }
    await new Promise((r) => setTimeout(r, 180));
  }
  return { ok: false, lastStatus };
}

async function bootDesktopCore(opts) {
  const dshHome = process.env.DSH_HOME || join(homedir(), '.dsh');
  const appResources = opts['app-resources'];
  const gbridgeEntry = opts['gbridge-entry'];
  const requestedPort = String(opts.port || '0');
  const parentPid = opts['parent-pid'];

  if (!appResources || !gbridgeEntry) {
    throw new Error('desktop mode requires --app-resources and --gbridge-entry');
  }

  const runtimeDir = join(appResources, 'app.asar', 'dsh');
  const primaryRuntime = join(appResources, 'runtime', 'primary-runtime');
  const pnpmMjs = join(primaryRuntime, 'dependencies', 'pnpm', 'bin', 'pnpm.mjs');
  const runtimeBin = join(appResources, 'runtime', 'bin');
  const desktopProfileDir = join(dshHome, 'profiles', 'desktop');
  const hasDesktopProfile = existsSync(join(desktopProfileDir, 'package.json'));

  const dshPkgPath = join(runtimeDir, 'node_modules', '@deepseek-ai', 'dsh', 'package.json');
  const detectedDshVersion =
    readPackageVersionSafe(dshPkgPath) || readPackageVersionSafe(join(runtimeDir, 'package.json'));

  process.env.DSH_PRIMARY_RUNTIME = primaryRuntime;

  // If `~/.dsh/profiles/desktop` does not exist yet (user installed DeepSeek Harness.app but
  // never opened it once), transparently boot embedded `@deepseek-ai/dsh` with `--profile web`.
  if (!hasDesktopProfile) {
    const embeddedBin = join(runtimeDir, 'node_modules', '@deepseek-ai', 'dsh', 'lib', 'bin.js');
    return bootCliChildCore({
      nodeBin: process.execPath,
      nodeArgsPrefix: ['--expose-internals'],
      dshBin: embeddedBin,
      gbridgeEntry,
      profile: 'web',
      port: requestedPort,
      parentPid,
      engineKind: 'desktop',
      dshVersionHint: detectedDshVersion,
      extraEnv: {
        ELECTRON_RUN_AS_NODE: '1',
        DSH_DESKTOP_NODE_EXECUTABLE: process.execPath,
        DSH_PRIMARY_RUNTIME: primaryRuntime,
        PATH: `${runtimeBin}${delimiter}${process.env.PATH ?? ''}`,
      },
    });
  }

  const disableExisting = profileHasGbridgeEntry(desktopProfileDir);
  const patchFile = writeTempPatchFile(gbridgeEntry, { disableExistingGbridge: disableExisting });
  let cleaned = false;
  const cleanupPatch = () => {
    if (!cleaned) {
      cleaned = true;
      cleanupFileSilent(patchFile);
    }
  };

  try {
    const bootUrl = pathToFileURL(
      join(runtimeDir, 'node_modules', '@deepseek-ai', 'dsh-app-boot', 'lib', 'index.js'),
    ).href;
    const profileBootUrl = pathToFileURL(
      join(runtimeDir, 'node_modules', '@deepseek-ai', 'dsh', 'lib', 'profile-boot.js'),
    ).href;

    const { loadLayeredEnv, loadProfileDirectory, reportSkippedBundles } = await import(bootUrl);
    const { runProfile } = await import(profileBootUrl);

    const profile = loadProfileDirectory('dsh', desktopProfileDir, dshPkgPath);
    reportSkippedBundles('dsh', profile);

    const app = await runProfile({
      environment: loadLayeredEnv('dsh'),
      profile: 'desktop',
      resolvedProfile: { profile, installAnchor: dshPkgPath },
      patchFiles: [patchFile],
      args: ['--no-open', '--host', '127.0.0.1', '--port', requestedPort],
      ...(existsSync(pnpmMjs)
        ? {
            packageManager: {
              command: process.execPath,
              args: ['--expose-internals', pnpmMjs],
              env: {
                ELECTRON_RUN_AS_NODE: '1',
                DSH_DESKTOP_NODE_EXECUTABLE: process.execPath,
                PATH: `${runtimeBin}${delimiter}${process.env.PATH ?? ''}`,
              },
            },
          }
        : {}),
    });

    const port = Number(app?.ctx?.webServer?.port || 0);
    const proto = app?.ctx?.webServer?.protocol || 'http:';
    if (!port) {
      throw new Error('DSH Desktop core booted without binding a loopback webServer port');
    }
    const baseUrl = `${proto}//127.0.0.1:${port}`;
    const token = process.env.GBRIDGE_TOKEN || '';
    const check = await waitForBridgeCapabilities(baseUrl, token, 15000);
    if (!check.ok) {
      throw new Error(`gbridge capabilities check failed on ${baseUrl} (HTTP ${check.lastStatus})`);
    }

    emitReady({
      url: baseUrl,
      port,
      profile: 'desktop',
      engineKind: 'desktop',
      dshVersion: check.caps?.dshVersion || detectedDshVersion || '',
      bridgeVersion: check.caps?.bridgeVersion || '',
      pid: process.pid,
    });

    let shuttingDown = false;
    const shutdown = async () => {
      if (shuttingDown) return;
      shuttingDown = true;
      cleanupPatch();
      try {
        await app.shutdown?.shutdown?.(0);
      } catch {
        // Ignore shutdown errors.
      }
      process.exit(0);
    };

    process.on('SIGTERM', () => void shutdown());
    process.on('SIGINT', () => void shutdown());
    process.stdin.resume();
    process.stdin.on('end', () => void shutdown());
    installParentWatchdog(parentPid, () => void shutdown());
  } catch (err) {
    cleanupPatch();
    throw err;
  }
}

async function bootCliChildCore({
  nodeBin,
  nodeArgsPrefix = [],
  dshBin,
  gbridgeEntry,
  profile = 'web',
  port = '0',
  parentPid,
  engineKind = 'cli',
  dshVersionHint = '',
  extraEnv = {},
}) {
  const dshHome = process.env.DSH_HOME || join(homedir(), '.dsh');
  const profileDir = join(dshHome, 'profiles', profile);
  const disableExisting = profileHasGbridgeEntry(profileDir);
  const patchFile = writeTempPatchFile(gbridgeEntry, { disableExistingGbridge: disableExisting });
  let cleaned = false;
  const cleanupPatch = () => {
    if (!cleaned) {
      cleaned = true;
      cleanupFileSilent(patchFile);
    }
  };

  const token = process.env.GBRIDGE_TOKEN || '';
  const childEnv = {
    ...process.env,
    ...extraEnv,
    GBRIDGE_LAN_ENABLED: '0',
    GBRIDGE_MDNS: '0',
  };
  if (token) childEnv.GBRIDGE_TOKEN = token;

  const execCmd = nodeBin || dshBin;
  const execArgs = nodeBin
    ? [
        ...nodeArgsPrefix,
        dshBin,
        '--profile',
        profile,
        '--patch',
        patchFile,
        '--no-open',
        '--host',
        '127.0.0.1',
        '--port',
        String(port || '0'),
      ]
    : [
        '--profile',
        profile,
        '--patch',
        patchFile,
        '--no-open',
        '--host',
        '127.0.0.1',
        '--port',
        String(port || '0'),
      ];

  const child = spawn(execCmd, execArgs, {
    env: childEnv,
    stdio: ['ignore', 'pipe', 'pipe'],
  });

  let readyEmitted = false;
  let shuttingDown = false;
  let verifyStarted = false;

  const shutdown = (code = 0) => {
    if (shuttingDown) return;
    shuttingDown = true;
    cleanupPatch();
    try {
      if (child.exitCode === null && !child.killed) {
        child.kill('SIGTERM');
        const killer = setTimeout(() => {
          try {
            if (child.exitCode === null) child.kill('SIGKILL');
          } catch {
            // Ignore.
          }
          process.exit(code);
        }, 3000);
        killer.unref?.();
        return;
      }
    } catch {
      // Ignore.
    }
    process.exit(code);
  };

  const handleOutputChunk = (chunk, isErr) => {
    const text = chunk.toString('utf8');
    if (isErr) {
      process.stderr.write(text);
    } else {
      process.stdout.write(text);
    }
    if (verifyStarted || readyEmitted) return;
    for (const line of text.split(/\r?\n/)) {
      const parsed = extractDshWebUrlFromLine(line);
      if (parsed) {
        verifyStarted = true;
        void (async () => {
          const check = await waitForBridgeCapabilities(parsed.url, token, 15000);
          if (shuttingDown) return;
          if (!check.ok) {
            process.stderr.write(
              `[grassbag-mac-host] gbridge capabilities unavailable on ${parsed.url} (HTTP ${check.lastStatus})\n`,
            );
            shutdown(1);
            return;
          }
          readyEmitted = true;
          emitReady({
            url: parsed.url,
            port: parsed.port,
            profile,
            engineKind,
            dshVersion: check.caps?.dshVersion || dshVersionHint || '',
            bridgeVersion: check.caps?.bridgeVersion || '',
            pid: child.pid || process.pid,
          });
        })();
        break;
      }
    }
  };

  child.stdout?.on('data', (c) => handleOutputChunk(c, false));
  child.stderr?.on('data', (c) => handleOutputChunk(c, true));

  child.on('exit', (code, signal) => {
    cleanupPatch();
    if (!shuttingDown) {
      process.exit(code ?? (signal ? 1 : 0));
    } else {
      process.exit(0);
    }
  });

  child.on('error', (err) => {
    cleanupPatch();
    process.stderr.write(`[grassbag-mac-host] spawn error: ${err?.message || err}\n`);
    process.exit(1);
  });

  process.on('SIGTERM', () => shutdown(0));
  process.on('SIGINT', () => shutdown(0));
  process.stdin.resume();
  process.stdin.on('end', () => shutdown(0));
  installParentWatchdog(parentPid, () => shutdown(0));
}

async function main() {
  const opts = parseCliArgs(process.argv.slice(2));
  const mode = (opts.mode || 'desktop').toLowerCase();
  if (mode === 'desktop') {
    await bootDesktopCore(opts);
    return;
  }
  if (mode === 'cli') {
    const dshBin = opts['dsh-bin'];
    const gbridgeEntry = opts['gbridge-entry'];
    if (!dshBin || !gbridgeEntry) {
      throw new Error('cli mode requires --dsh-bin and --gbridge-entry');
    }
    const cliPkgPath = resolve(dirname(dshBin), '..', 'package.json');
    await bootCliChildCore({
      nodeBin: opts['node-bin'] || '',
      dshBin,
      gbridgeEntry,
      profile: opts.profile || 'web',
      port: String(opts.port || '0'),
      parentPid: opts['parent-pid'],
      engineKind: 'cli',
      dshVersionHint: readPackageVersionSafe(cliPkgPath),
    });
    return;
  }
  throw new Error(`unsupported --mode: ${mode}`);
}

const isDirectEntry =
  process.argv[1] && pathToFileURL(resolve(process.argv[1])).href === import.meta.url;

if (isDirectEntry) {
  main().catch((err) => {
    process.stderr.write(
      `[grassbag-mac-host] fatal: ${err instanceof Error ? err.stack || err.message : String(err)}\n`,
    );
    process.exit(1);
  });
}
