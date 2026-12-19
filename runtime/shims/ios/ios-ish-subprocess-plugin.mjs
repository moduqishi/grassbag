/**
 * GrassBag iOS Dual-Layer Subprocess Plugin (`ios-ish-subprocess-plugin.mjs`)
 *
 * Implements `@deepseek-ai/dsh-subprocess` (`SubprocessRuntime`) for `@deepseek-ai/dsh`:
 * - Shell scripts, `apk`, `git`, `python3`, `curl`, `rg`, and POSIX CLI tools execute
 *   inside the embedded `iSH-ARM64` Alpine Linux 3.21 container with shared bind-mounted
 *   workspace (`/root` <-> `<ApplicationSupport>/grassbag-runtime/home`).
 * - Interactive WebUI / bridge terminals stream directly from an iSH-ARM64 Alpine PTY session.
 */
import crypto from 'node:crypto';
import fs from 'node:fs';
import http from 'node:http';
import path from 'node:path';
import { PassThrough } from 'node:stream';
import {
  SubprocessExecutableNotFoundError,
  SubprocessRuntime,
  scrubbedParentEnv,
} from '@deepseek-ai/dsh-subprocess';
import { postNativeJson, spawnIshCommand } from './ios-ish-rpc.mjs';
import { executeIosBuiltinArgv, isBuiltinCommand } from './ios-builtin-commands.mjs';
import { buildGuestEnvironment, hostPathToGuest } from './ios-path-map.mjs';
import { IOS_CONFINE_MARKER } from './ios-sandbox-plugin.mjs';
import {
  acquireIshSlot,
  createNativeRgChildProcess,
  isNativeRgCommand,
} from './ios-shim.mjs';

export const IOS_ISH_DISABLED_MESSAGE =
  '当前版本为轻量化模式（已默认关闭 iSH），如需终端命令请连接远程主机';

export const MAX_STDIN_BYTES = 16 * 1024 * 1024;
export const MAX_NDJSON_LINE_BYTES = 2 * 1024 * 1024;

export function isIshDisabled(env = process.env) {
  return (
    env?.GRASSBAG_IOS_ISH_AVAILABLE === '0' ||
    env?.GRASSBAG_IOS_EXECUTOR_MODE === 'nodemobile-only'
  );
}

class TailCollector {
  chunks = [];
  bytes = 0;
  total = 0;

  constructor(maxBytes) {
    this.maxBytes = Math.max(0, maxBytes ?? 256 * 1024);
  }

  push(chunk) {
    const buf = Buffer.isBuffer(chunk) ? chunk : Buffer.from(String(chunk), 'utf8');
    if (buf.length === 0) return;
    this.chunks.push(buf);
    this.bytes += buf.length;
    this.total += buf.length;
    while (this.bytes > this.maxBytes && this.chunks.length > 0) {
      const over = this.bytes - this.maxBytes;
      const head = this.chunks[0];
      if (head.length <= over) {
        this.chunks.shift();
        this.bytes -= head.length;
      } else {
        this.chunks[0] = head.subarray(over);
        this.bytes -= over;
      }
    }
  }

  readFrom(fromByte = 0) {
    const windowStart = this.total - this.bytes;
    const buffer = Buffer.concat(this.chunks);
    const lossy = fromByte < windowStart;
    return {
      text: (lossy ? buffer : buffer.subarray(Math.max(0, fromByte - windowStart))).toString('utf8'),
      nextOffset: this.total,
      lossy,
    };
  }
}

function createOutputSink(mode, inheritStream) {
  if (mode === 'pipe') {
    const stream = new PassThrough();
    return { stream, write: (b) => stream.write(b), end: () => stream.end() };
  }
  if (mode === 'inherit') {
    return { write: (b) => inheritStream.write(b), end() {} };
  }
  const collector = new TailCollector(mode?.maxBytes);
  return { collector, write: (b) => collector.push(b), end() {} };
}

function collectStdin(mode, { signal, maxBytes = MAX_STDIN_BYTES } = {}) {
  const limit = Math.max(0, Number.isFinite(maxBytes) ? maxBytes : MAX_STDIN_BYTES);
  if (!mode || mode === 'ignore') return { stream: undefined, textPromise: Promise.resolve(Buffer.alloc(0)) };
  if (typeof mode === 'object' && mode.data !== undefined) {
    const buf = Buffer.isBuffer(mode.data) ? mode.data : Buffer.from(String(mode.data), 'utf8');
    if (buf.length > limit) {
      return {
        stream: undefined,
        textPromise: Promise.reject(new RangeError(`stdin exceeded maximum size of ${limit} bytes`)),
      };
    }
    return { stream: undefined, textPromise: Promise.resolve(buf) };
  }
  const stream = new PassThrough();
  const parts = [];
  let totalBytes = 0;
  let settled = false;

  const textPromise = new Promise((resolve, reject) => {
    const cleanup = () => {
      signal?.removeEventListener('abort', onAbort);
    };
    const settleResolve = (buf) => {
      if (settled) return;
      settled = true;
      cleanup();
      resolve(buf);
    };
    const settleReject = (err) => {
      if (settled) return;
      settled = true;
      cleanup();
      reject(err);
    };
    const onAbort = () => {
      parts.length = 0;
      settleResolve(Buffer.alloc(0));
      if (!stream.destroyed) {
        stream.destroy();
      }
    };

    // Keep an error listener attached so writes after destroy() never raise unhandled 'error' events.
    stream.on('error', () => settleResolve(Buffer.concat(parts)));

    if (signal?.aborted) {
      onAbort();
      return;
    }

    signal?.addEventListener('abort', onAbort, { once: true });

    stream.on('data', (c) => {
      if (settled) return;
      const buf = Buffer.isBuffer(c) ? c : Buffer.from(c);
      totalBytes += buf.length;
      if (totalBytes > limit) {
        parts.length = 0;
        settleReject(new RangeError(`stdin exceeded maximum size of ${limit} bytes`));
        if (!stream.destroyed) {
          stream.destroy();
        }
        return;
      }
      parts.push(buf);
    });
    stream.once('end', () => settleResolve(Buffer.concat(parts)));
    stream.once('close', () => settleResolve(Buffer.concat(parts)));
  });
  return { stream, textPromise };
}

function stripConfineArgv(argv) {
  if (Array.isArray(argv) && argv[0] === IOS_CONFINE_MARKER) {
    const sep = argv.indexOf('--');
    if (sep >= 0 && sep + 1 < argv.length) {
      return argv.slice(sep + 1);
    }
  }
  return argv;
}

export class GrassBagIosIshSubprocessRuntime extends SubprocessRuntime {
  running = new Set();

  constructor(ctx) {
    super(ctx);
    ctx.effect(() => () => this.disposeAll(), 'grassbag ios-ish subprocess teardown');
  }

  async disposeAll() {
    const active = [...this.running];
    for (const h of active) {
      try {
        await h.terminate();
      } catch {}
    }
    await Promise.allSettled(active.map((h) => h.done));
  }

  async resolveExecutable(command) {
    if (!command || typeof command !== 'string') {
      throw new SubprocessExecutableNotFoundError('empty command');
    }
    if (command.startsWith('/')) return command;
    const base = path.basename(command);
    if (base === 'bash' || base === 'sh') return '/bin/sh';
    if (isIshDisabled(process.env) && isBuiltinCommand(base)) {
      return `/usr/local/bin/${base}`;
    }
    return `/usr/bin/env`;
  }

  async terminalEnvironment() {
    return {
      platform: 'posix',
      defaultShell: '/bin/sh',
    };
  }

  spawn(spec) {
    if (spec.signal?.aborted) {
      throw spec.signal.reason ?? new Error('aborted');
    }
    const rawArgv = stripConfineArgv(spec.argv);
    if (!Array.isArray(rawArgv) || rawArgv.length === 0) {
      throw new TypeError('argv must be a non-empty array');
    }

    // Normalize `/bin/bash` to `/bin/sh` automatically when `bash` hasn't been installed via `apk add bash` yet;
    // the Alpine wrapper handles `/bin/bash` if installed or falls back to BusyBox `/bin/sh`!
    const argv = [...rawArgv];
    const env = { ...scrubbedParentEnv(), ...(spec.env || {}) };
    const abort = new AbortController();
    const onParentAbort = () => abort.abort();
    spec.signal?.addEventListener('abort', onParentAbort, { once: true });

    const stdin = collectStdin(spec.stdio?.stdin ?? 'ignore', {
      signal: abort.signal,
      maxBytes: MAX_STDIN_BYTES,
    });
    const out = createOutputSink(spec.stdio?.stdout ?? { maxBytes: 256 * 1024 }, process.stdout);
    const err = createOutputSink(spec.stdio?.stderr ?? { maxBytes: 256 * 1024 }, process.stderr);

    let remoteHandle = null;
    let killSignal = null;
    const startedAt = Date.now();

    const done = (async () => {
      let releaseSlot = null;
      try {
        let stdinBuf;
        try {
          stdinBuf = await stdin.textPromise;
        } catch (stdinErr) {
          const msg =
            stdinErr instanceof Error && stdinErr.message
              ? stdinErr.message
              : 'stdin stream error';
          err.write(Buffer.from(`${msg}\n`, 'utf8'));
          return { exitCode: 1, signal: null };
        }
        if (abort.signal.aborted) {
          return { exitCode: null, signal: killSignal || 'SIGTERM' };
        }
        if (isNativeRgCommand(argv[0])) {
          const child = createNativeRgChildProcess(argv.slice(1).map(String), {
            cwd: spec.cwd || process.cwd(),
            env,
            signal: abort.signal,
          });
          remoteHandle = {
            kill: (sig = 'SIGTERM') => child.kill(sig),
          };
          child.stdout.on('data', (chunk) => out.write(chunk));
          child.stderr.on('data', (chunk) => err.write(chunk));
          if (stdinBuf && stdinBuf.length > 0) {
            child.stdin.end(stdinBuf);
          } else {
            child.stdin.end();
          }
          return await new Promise((resolve) => {
            let finished = false;
            const complete = (code, sig) => {
              if (finished) return;
              finished = true;
              resolve({ exitCode: code ?? null, signal: sig ?? null });
            };
            child.once('close', (code, sig) => complete(code, sig));
            child.once('error', () => complete(1, null));
          });
        }
        if (isIshDisabled(process.env)) {
          const builtinRes = await executeIosBuiltinArgv(argv, {
            cwd: spec.cwd || process.cwd(),
            env,
            stdin: stdinBuf,
            signal: abort.signal,
            disabledNotice: IOS_ISH_DISABLED_MESSAGE,
          });
          if (builtinRes.stdout && builtinRes.stdout.length > 0) {
            out.write(builtinRes.stdout);
          }
          if (builtinRes.stderr && builtinRes.stderr.length > 0) {
            err.write(builtinRes.stderr);
          }
          return { exitCode: builtinRes.exitCode, signal: null };
        }
        try {
          releaseSlot = await acquireIshSlot(abort.signal);
        } catch {
          return { exitCode: null, signal: killSignal || 'SIGTERM' };
        }
        if (abort.signal.aborted) {
          return { exitCode: null, signal: killSignal || 'SIGTERM' };
        }
        try {
          remoteHandle = spawnIshCommand({
            argv,
            cwd: spec.cwd || process.cwd(),
            env,
            stdinData: stdinBuf,
            signal: abort.signal,
            onStdout: (chunk) => out.write(chunk),
            onStderr: (chunk) => err.write(chunk),
          });
        } catch (spawnErr) {
          const msg =
            spawnErr instanceof Error && spawnErr.message
              ? spawnErr.message
              : IOS_ISH_DISABLED_MESSAGE;
          err.write(Buffer.from(`${msg}\n`, 'utf8'));
          return { exitCode: 127, signal: null };
        }
        return await remoteHandle.done;
      } finally {
        releaseSlot?.();
        spec.signal?.removeEventListener('abort', onParentAbort);
        out.end();
        err.end();
      }
    })();

    const handle = {
      pid: Math.max(2, (startedAt % 30000) + 2),
      stdin: stdin.stream,
      stdout: out.stream,
      stderr: err.stream,
      readStdout: out.collector ? (offset = 0) => out.collector.readFrom(offset) : undefined,
      readStderr: err.collector ? (offset = 0) => err.collector.readFrom(offset) : undefined,
      done,
      kill(sig = 'SIGTERM') {
        killSignal = sig;
        if (remoteHandle) remoteHandle.kill(sig);
        abort.abort();
      },
      async terminate() {
        killSignal = 'SIGTERM';
        if (remoteHandle) remoteHandle.kill('SIGTERM');
        abort.abort();
        await done;
      },
    };

    this.running.add(handle);
    done.finally(() => this.running.delete(handle));
    return handle;
  }

  async spawnTerminal(spec) {
    const tabId = `dsh-pty-${crypto.randomUUID()}`;
    const output = new PassThrough();
    const guestCwd = hostPathToGuest(spec.cwd || process.cwd());
    const guestEnv = buildGuestEnvironment({ ...scrubbedParentEnv(), ...(spec.env || {}) });
    const cols = Math.max(20, Math.min(400, Number(spec.cols) || 80));
    const rows = Math.max(8, Math.min(200, Number(spec.rows) || 24));

    const port = Number(process.env.IOS_NATIVE_RPC_PORT || 0);
    const token = process.env.IOS_NATIVE_RPC_TOKEN || '';

    let closed = false;
    let revision = 0;
    let req = null;
    let resStream = null;
    let resolveDone;
    const done = new Promise((r) => {
      resolveDone = r;
    });

    const ishDisabled = isIshDisabled(process.env);

    const onAbort = () => {
      if (!closed && !ishDisabled) {
        postNativeJson('/v1/ish/pty-close', { tabId }, 3_000).catch(() => {});
      }
      finish({ exitCode: null, signal: 'SIGHUP' });
    };

    const finish = (outcome) => {
      if (closed) return;
      closed = true;
      spec.signal?.removeEventListener('abort', onAbort);
      if (resStream && !resStream.destroyed) {
        resStream.destroy();
      }
      if (req && !req.destroyed) {
        req.destroy();
      }
      output.end();
      resolveDone(outcome);
    };

    if (spec.signal?.aborted) {
      finish({ exitCode: null, signal: 'SIGHUP' });
    } else if (ishDisabled) {
      output.write(`${IOS_ISH_DISABLED_MESSAGE}\r\n`);
      finish({ exitCode: 127, signal: null });
    } else if (port && token) {
      const payload = Buffer.from(
        JSON.stringify({ tabId, cwd: guestCwd, cols, rows, env: guestEnv }),
        'utf8',
      );
      req = http.request(
        {
          host: '127.0.0.1',
          port,
          path: '/v1/ish/pty-stream',
          method: 'POST',
          headers: {
            'content-type': 'application/json',
            'content-length': payload.length,
            authorization: `Bearer ${token}`,
          },
        },
        (res) => {
          resStream = res;
          if (closed) {
            res.destroy();
            return;
          }
          const statusCode = res.statusCode ?? 0;
          if (statusCode < 200 || statusCode >= 300) {
            output.write(`iSH terminal stream HTTP error: ${statusCode}\r\n`);
            finish({ exitCode: 1, signal: null });
            return;
          }
          let buf = '';
          res.setEncoding('utf8');
          res.on('data', (chunk) => {
            if (closed) return;
            buf += chunk;
            let idx;
            while ((idx = buf.indexOf('\n')) >= 0) {
              const rawLine = buf.slice(0, idx);
              buf = buf.slice(idx + 1);
              if (Buffer.byteLength(rawLine, 'utf8') > MAX_NDJSON_LINE_BYTES) {
                buf = '';
                output.write(`iSH terminal stream NDJSON line buffer exceeded ${MAX_NDJSON_LINE_BYTES} bytes\r\n`);
                finish({ exitCode: 1, signal: null });
                return;
              }
              const line = rawLine.trim();
              if (!line) continue;
              try {
                const evt = JSON.parse(line);
                if (evt.type === 'data' && typeof evt.dataBase64 === 'string') {
                  revision += 1;
                  output.write(Buffer.from(evt.dataBase64, 'base64'));
                } else if (evt.type === 'error') {
                  const msg =
                    typeof evt.error === 'string' && evt.error.trim()
                      ? evt.error.trim()
                      : IOS_ISH_DISABLED_MESSAGE;
                  output.write(`${msg}\r\n`);
                  finish({ exitCode: typeof evt.exitCode === 'number' ? evt.exitCode : 127, signal: null });
                } else if (evt.type === 'exit') {
                  finish({ exitCode: evt.exitCode ?? 0, signal: null });
                }
              } catch {}
              if (closed) return;
            }
            if (!closed && Buffer.byteLength(buf, 'utf8') > MAX_NDJSON_LINE_BYTES) {
              buf = '';
              output.write(`iSH terminal stream NDJSON line buffer exceeded ${MAX_NDJSON_LINE_BYTES} bytes\r\n`);
              finish({ exitCode: 1, signal: null });
            }
          });
          res.on('end', () => finish({ exitCode: 0, signal: null }));
          res.on('error', () => finish({ exitCode: 1, signal: 'SIGHUP' }));
        },
      );
      req.on('error', (err) => {
        if (closed) return;
        output.write(`iSH terminal stream error: ${err.message}\r\n`);
        finish({ exitCode: 1, signal: null });
      });
      req.end(payload);
    } else {
      output.write(`${IOS_ISH_DISABLED_MESSAGE}\r\n`);
      finish({ exitCode: 127, signal: null });
    }

    if (!closed) {
      spec.signal?.addEventListener('abort', onAbort, { once: true });
    }

    const handle = {
      pid: 1,
      output,
      done,
      async write(data) {
        if (closed) return;
        const b64 = (Buffer.isBuffer(data) ? data : Buffer.from(String(data), 'utf8')).toString('base64');
        await postNativeJson('/v1/ish/pty-write', { tabId, dataBase64: b64 }, 5_000).catch(() => {});
      },
      async resize(nextCols, nextRows) {
        if (closed) return;
        await postNativeJson(
          '/v1/ish/pty-resize',
          {
            tabId,
            cols: Math.max(20, Math.min(400, Number(nextCols) || 80)),
            rows: Math.max(8, Math.min(200, Number(nextRows) || 24)),
          },
          4_000,
        ).catch(() => {});
      },
      async inspectForeground() {
        return undefined;
      },
      async inspectActivity() {
        return { state: 'idle', revision };
      },
      async signalForeground(sig = 'SIGINT') {
        if (closed) return 0;
        await postNativeJson('/v1/ish/pty-signal', { tabId, signal: sig }, 4_000).catch(() => {});
        return 1;
      },
      async terminate() {
        if (!closed && !ishDisabled) {
          await postNativeJson('/v1/ish/pty-close', { tabId }, 4_000).catch(() => {});
        }
        finish({ exitCode: null, signal: 'SIGTERM' });
        await done;
      },
    };

    this.running.add(handle);
    done.finally(() => this.running.delete(handle));
    return handle;
  }
}

export default GrassBagIosIshSubprocessRuntime;
