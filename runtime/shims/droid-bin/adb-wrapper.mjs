#!/usr/bin/env node
/**
 * Smart GrassBag container `adb` wrapper (`/opt/shims/droid-bin/adb`):
 *  1. Ensures persistent `/root/.android` directory (0700) so wireless pairing keys
 *     (`adbkey` + `adbkey.pub`) persist across app restarts and container updates,
 *     shared identically between container CLI/agents and GrassBag's native pairing UI.
 *  2. Delegates all native `adb` operations directly to pre-installed `/usr/bin/adb`
 *     (Android Platform Tools 34.0.4) whenever a real ADB device is connected or for
 *     transport commands (`pair`, `connect`, `disconnect`, `forward`, `push`, `pull`, etc.).
 *  3. Transparently bridges `adb devices`, `adb get-state`, `adb get-serialno`, and
 *     non-interactive `adb shell <cmd...>` through GrassBag's authorized Shizuku channel
 *     (`shizuku-local`) when no TCP/USB `adbd` device is attached!
 */
import { spawnSync } from 'node:child_process';
import { chmodSync, existsSync, mkdirSync } from 'node:fs';
import { request } from 'node:http';
import { createConnection } from 'node:net';
import { join } from 'node:path';

const REAL_ADB_CANDIDATES = [
  process.env.GRASSBAG_REAL_ADB_BIN || '',
  '/usr/bin/adb',
  '/usr/lib/android-sdk/platform-tools/adb',
].filter(Boolean);

function resolveRealAdb() {
  for (const candidate of REAL_ADB_CANDIDATES) {
    if (existsSync(candidate)) return candidate;
  }
  return null;
}

function ensureAndroidKeyDir(env) {
  const home = env.HOME || '/root';
  const androidDir = join(home, '.android');
  try {
    mkdirSync(androidDir, { recursive: true, mode: 0o700 });
    chmodSync(androidDir, 0o700);
  } catch {
    // Ignore permission errors in restricted test sandboxes
  }
}

function callDroidBridge(action, args = [], timeoutMs = 4000) {
  const socketPath = process.env.DROID_BRIDGE_SOCKET;
  const token = process.env.DROID_BRIDGE_TOKEN;
  if (!socketPath || !token) return Promise.resolve(null);
  const body = JSON.stringify({ action, args, stdin: '' });
  return new Promise((resolve) => {
    let settled = false;
    const done = (val) => {
      if (settled) return;
      settled = true;
      resolve(val);
    };
    const req = request(
      {
        socketPath,
        path: '/v1/droid',
        method: 'POST',
        timeout: timeoutMs,
        headers: {
          'content-type': 'application/json',
          'content-length': Buffer.byteLength(body),
          authorization: `Bearer ${token}`,
        },
      },
      (res) => {
        const chunks = [];
        res.on('data', (c) => chunks.push(c));
        res.on('error', () => done(null));
        res.on('close', () => {
          if (!res.complete) done(null);
        });
        res.on('end', () => {
          try {
            const parsed = JSON.parse(Buffer.concat(chunks).toString('utf8') || '{}');
            done({ statusCode: res.statusCode || 500, body: parsed });
          } catch {
            done(null);
          }
        });
      },
    );
    req.on('timeout', () => {
      req.destroy();
      done(null);
    });
    req.on('error', () => done(null));
    req.end(body);
  });
}

function parseAdbGlobalArgs(argv) {
  let serial = null;
  let i = 0;
  const flagsWithArg = new Set(['-s', '-t', '-H', '-P', '-L']);
  while (i < argv.length) {
    const tok = argv[i];
    if (tok === '-s' && i + 1 < argv.length) {
      serial = argv[i + 1];
      i += 2;
      continue;
    }
    if (flagsWithArg.has(tok) && i + 1 < argv.length) {
      i += 2;
      continue;
    }
    if (tok === '-d' || tok === '-e' || tok === '-a') {
      i += 1;
      continue;
    }
    break;
  }
  return {
    serial,
    subcommand: argv[i] || '',
    subArgs: argv.slice(i + 1),
  };
}

function hasAttachedRealDevice(devicesStdout) {
  const lines = String(devicesStdout || '')
    .split(/\r?\n/)
    .map((l) => l.trim())
    .filter((l) => l.length > 0 && !l.startsWith('List of devices') && !l.startsWith('* '));
  return lines.some((l) => /\s+(device|recovery|sideload)(\s|$)/.test(l));
}

function shellQuoteArg(arg) {
  if (/^[A-Za-z0-9_./:@%+=,-]+$/.test(arg)) return arg;
  return `'${String(arg).replace(/'/g, `'\\''`)}'`;
}

/**
 * Strip standard `adb shell` leading options (`-n`, `-T`, `-t`, `-x`, `-e <escape>`,
 * attached `-e<escape>`, combined short flags like `-nT`, and `--` separator) so they
 * are never forwarded verbatim to remote `sh -c`.
 */
function stripAdbShellLeadingOptions(args) {
  let i = 0;
  while (i < args.length) {
    const tok = args[i];
    if (tok === '--') {
      i += 1;
      break;
    }
    if (tok === '-n' || tok === '-T' || tok === '-t' || tok === '-x') {
      i += 1;
      continue;
    }
    if (tok === '-e') {
      i += i + 1 < args.length ? 2 : 1;
      continue;
    }
    if (tok.startsWith('-e') && tok.length > 2) {
      i += 1;
      continue;
    }
    if (tok.startsWith('-') && tok.length > 2 && !tok.startsWith('--')) {
      const rest = tok.slice(1);
      let j = 0;
      let validCombo = true;
      let consumesNext = false;
      while (j < rest.length) {
        const ch = rest[j];
        if (ch === 'n' || ch === 'T' || ch === 't' || ch === 'x') {
          j += 1;
          continue;
        }
        if (ch === 'e') {
          if (j + 1 === rest.length) {
            consumesNext = true;
          }
          j = rest.length;
          break;
        }
        validCombo = false;
        break;
      }
      if (validCombo) {
        i += consumesNext && i + 1 < args.length ? 2 : 1;
        continue;
      }
    }
    break;
  }
  return args.slice(i);
}

const rawArgs = process.argv.slice(2);
const env = {
  ...process.env,
  HOME: process.env.HOME || '/root',
};
ensureAndroidKeyDir(env);

const realAdb = resolveRealAdb();
const { serial, subcommand, subArgs } = parseAdbGlobalArgs(rawArgs);

function isShizukuBridgeReady(st) {
  return (
    st?.shizukuAuthorized === true &&
    st?.shizukuHealthy !== false &&
    st?.shizukuShellHealthy !== false
  );
}

async function queryShizukuBridgeStatus() {
  const res = await callDroidBridge('adb_status', [], 3800);
  if (!res || res.statusCode < 200 || res.statusCode >= 300 || res.body?.ok === false) {
    return null;
  }
  return res.body;
}

const rawExecTimeout = Number.parseInt(process.env.GRASSBAG_ADB_EXEC_TIMEOUT_MS || '', 10);
const SHIZUKU_EXEC_TIMEOUT_MS =
  Number.isFinite(rawExecTimeout) && rawExecTimeout > 0 ? rawExecTimeout : 60_000;

async function execViaShizukuBridge(cmdTokens) {
  if (!Array.isArray(cmdTokens) || cmdTokens.length === 0) return null;
  const cmdString = cmdTokens.length === 1 ? cmdTokens[0] : cmdTokens.map(shellQuoteArg).join(' ');
  const res = await callDroidBridge('adb_exec', [cmdString], SHIZUKU_EXEC_TIMEOUT_MS);
  if (!res || !res.body) return null;
  return res.body;
}

function isAdbServerListening(env) {
  if (env.GRASSBAG_REAL_ADB_BIN) return Promise.resolve(true);
  const port = Number.parseInt(env.ANDROID_ADB_SERVER_PORT || '5037', 10) || 5037;
  return new Promise((resolve) => {
    const sock = createConnection({ host: '127.0.0.1', port });
    const done = (ok) => {
      sock.destroy();
      resolve(ok);
    };
    sock.setTimeout(120);
    sock.once('connect', () => done(true));
    sock.once('timeout', () => done(false));
    sock.once('error', () => done(false));
  });
}

// 1. `adb devices [-l]`: skip spawning `/usr/bin/adb` when `:5037` adb server is not even running
//    and Shizuku is ready (avoids 2.5s cold `adb start-server` + 35MB idle daemon!).
if (subcommand === 'devices' && (!serial || serial === 'shizuku-local')) {
  let realOut = 'List of devices attached\n';
  let realErr = '';
  let realCode = 0;
  const serverUp = realAdb ? await isAdbServerListening(env) : false;
  if (realAdb && serverUp) {
    const proc = spawnSync(realAdb, rawArgs, { env, encoding: 'utf8' });
    realOut = proc.stdout || '';
    realErr = proc.stderr || '';
    realCode = proc.status ?? 1;
  }
  if (realErr) process.stderr.write(realErr);
  if (hasAttachedRealDevice(realOut)) {
    process.stdout.write(realOut);
    process.exit(realCode);
  }
  const st = await queryShizukuBridgeStatus();
  if (isShizukuBridgeReady(st)) {
    const longFmt = subArgs.includes('-l');
    const header = realOut.trim().length > 0 ? realOut.replace(/\s+$/, '') : 'List of devices attached';
    const line = longFmt
      ? 'shizuku-local          device product:grassbag model:Shizuku_Bridge device:android transport_id:1'
      : 'shizuku-local\tdevice';
    process.stdout.write(`${header}\n${line}\n\n`);
    process.exit(0);
  }
  if (!realAdb) {
    console.error('adb: pre-installed /usr/bin/adb binary not found and Shizuku is not authorized');
    process.exit(127);
  }
  process.stdout.write(realOut);
  process.exit(realCode);
}

// 2. `adb get-state` / `adb get-serialno` / `adb shell <cmd...>`:
//    Only probe `/usr/bin/adb devices` when `:5037` adb server is already listening!
if (
  (subcommand === 'shell' || subcommand === 'get-state' || subcommand === 'get-serialno') &&
  (!serial || serial === 'shizuku-local')
) {
  let hasReal = false;
  if (realAdb && serial !== 'shizuku-local' && (await isAdbServerListening(env))) {
    const probe = spawnSync(realAdb, ['devices'], { env, encoding: 'utf8' });
    hasReal = probe.status === 0 && hasAttachedRealDevice(probe.stdout || '');
  }
  if (!hasReal) {
    const st = await queryShizukuBridgeStatus();
    if (isShizukuBridgeReady(st)) {
      if (subcommand === 'get-state') {
        process.stdout.write('device\n');
        process.exit(0);
      }
      if (subcommand === 'get-serialno') {
        process.stdout.write('shizuku-local\n');
        process.exit(0);
      }
      if (subcommand === 'shell') {
        const shellCmdTokens = stripAdbShellLeadingOptions(subArgs);
        if (shellCmdTokens.length > 0) {
          const execRes = await execViaShizukuBridge(shellCmdTokens);
          if (execRes) {
            if (typeof execRes.stdout === 'string' && execRes.stdout.length > 0) {
              process.stdout.write(execRes.stdout);
            } else if (typeof execRes.output === 'string' && execRes.output.length > 0) {
              process.stdout.write(execRes.output);
            }
            if (typeof execRes.stderr === 'string' && execRes.stderr.length > 0) {
              process.stderr.write(execRes.stderr);
            }
            if (execRes.ok === false && !execRes.stderr && execRes.error) {
              console.error(String(execRes.error));
            }
            const code = Number.isInteger(execRes.exitCode) ? execRes.exitCode : (execRes.ok === false ? 1 : 0);
            process.exit(code);
          }
          if (serial === 'shizuku-local') {
            console.error(
              'adb: Shizuku 桥接执行超时或连接中断（shizuku-local），请检查 Shizuku 服务状态后重试',
            );
            process.exit(1);
          }
        }
      }
    } else if (st?.shizukuAuthorized === true) {
      const diag =
        st.lastError ||
        'Shizuku 已授权但服务进程无响应（可能被系统后台冻结），请重启 Shizuku 服务或改用无线调试直接配对 (droid-adb pair <port> <code>)';
      console.error(`adb: ${diag}`);
      process.exit(1);
    } else if (serial === 'shizuku-local') {
      console.error(
        'adb: Shizuku 桥接未就绪或连接中断（shizuku-local），请确认 Shizuku 已启动并授权',
      );
      process.exit(1);
    }
  }
}

if (!realAdb) {
  console.error('adb: pre-installed /usr/bin/adb not found inside container');
  process.exit(127);
}

const child = spawnSync(realAdb, rawArgs, {
  stdio: 'inherit',
  env,
});
if (child.error) {
  console.error(`adb: ${child.error.message}`);
  process.exit(1);
}
process.exit(child.status ?? 0);
