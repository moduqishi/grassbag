/**
 * Streaming RPC client from iOS NodeMobile DSH Worker -> Swift `IosRuntimeController`
 * (`GbIshContainer` iSH-ARM64 Alpine Linux process & PTY execution).
 */
import crypto from 'node:crypto';
import http from 'node:http';
import { buildGuestEnvironment, hostPathToGuest, translateArgForGuest } from './ios-path-map.mjs';

export const MAX_NDJSON_LINE_BYTES = 512 * 1024; // 512 KiB
const MAX_ERROR_BODY_BYTES = 64 * 1024; // 64 KiB

function rpcConfig() {
  const port = Number(process.env.IOS_NATIVE_RPC_PORT || 0);
  const token = process.env.IOS_NATIVE_RPC_TOKEN || '';
  if (!port || !token) {
    throw new Error('iOS native container RPC is not configured (IOS_NATIVE_RPC_PORT / IOS_NATIVE_RPC_TOKEN missing)');
  }
  return { port, token };
}

export function postNativeJson(pathname, payload, timeoutMs = 15_000) {
  const { port, token } = rpcConfig();
  const body = Buffer.from(JSON.stringify(payload), 'utf8');
  return new Promise((resolve, reject) => {
    const req = http.request(
      {
        host: '127.0.0.1',
        port,
        path: pathname,
        method: 'POST',
        timeout: timeoutMs,
        headers: {
          'content-type': 'application/json',
          'content-length': body.length,
          authorization: `Bearer ${token}`,
        },
      },
      (res) => {
        const chunks = [];
        res.on('data', (c) => chunks.push(c));
        res.on('end', () => {
          const text = Buffer.concat(chunks).toString('utf8');
          try {
            resolve({ statusCode: res.statusCode || 500, body: JSON.parse(text || '{}') });
          } catch {
            resolve({ statusCode: res.statusCode || 500, body: { ok: false, error: text } });
          }
        });
      },
    );
    req.on('timeout', () => req.destroy(new Error(`iOS RPC ${pathname} timed out`)));
    req.on('error', reject);
    req.end(body);
  });
}

/**
 * Execute an argv command inside the iSH-ARM64 Alpine Linux guest with real-time
 * NDJSON stdout/stderr streaming and process-group signal cancellation.
 */
export function spawnIshCommand({
  argv,
  cwd,
  env,
  stdinData = '',
  signal,
  onStdout,
  onStderr,
}) {
  const { port, token } = rpcConfig();
  const jobId = `ish-${crypto.randomUUID()}`;
  const guestCwd = hostPathToGuest(cwd);
  const translatedArgv = argv.map((a) => translateArgForGuest(String(a)));
  const guestEnv = buildGuestEnvironment(env);

  const payload = Buffer.from(
    JSON.stringify({
      jobId,
      argv: translatedArgv,
      cwd: guestCwd,
      env: guestEnv,
      stdinBase64: stdinData
        ? (Buffer.isBuffer(stdinData) ? stdinData : Buffer.from(String(stdinData), 'utf8')).toString('base64')
        : '',
    }),
    'utf8',
  );

  let settled = false;
  let aborted = false;
  let req = null;
  let abortTimer = null;

  const safeOnStdout = (buf) => {
    if (!settled) onStdout?.(buf);
  };
  const safeOnStderr = (buf) => {
    if (!settled) onStderr?.(buf);
  };

  const killRemote = (sigName = 'SIGTERM') => {
    postNativeJson('/v1/ish/kill', { jobId, signal: sigName }, 4_000).catch(() => {});
  };

  const done = new Promise((resolve) => {
    const finish = (outcome) => {
      if (settled) return;
      settled = true;
      if (abortTimer) {
        clearTimeout(abortTimer);
        abortTimer = null;
      }
      if (signal) signal.removeEventListener('abort', onAbort);
      if (req && !req.destroyed) {
        req.destroy();
      }
      resolve(outcome);
    };

    const onAbort = () => {
      aborted = true;
      killRemote('SIGTERM');
      if (req && !req.destroyed) {
        req.destroy();
      }
      abortTimer = setTimeout(() => {
        if (!settled) finish({ exitCode: null, signal: 'SIGTERM' });
      }, 450);
      abortTimer.unref?.();
    };

    if (signal?.aborted) {
      finish({ exitCode: null, signal: 'SIGTERM' });
      return;
    }
    signal?.addEventListener('abort', onAbort, { once: true });

    req = http.request(
      {
        host: '127.0.0.1',
        port,
        path: '/v1/ish/exec-stream',
        method: 'POST',
        headers: {
          'content-type': 'application/json',
          'content-length': payload.length,
          authorization: `Bearer ${token}`,
        },
      },
      (res) => {
        if (settled) {
          res.resume();
          return;
        }
        if ((res.statusCode || 500) >= 400) {
          const errChunks = [];
          let errBytes = 0;
          res.on('data', (c) => {
            if (settled) return;
            if (errBytes < MAX_ERROR_BODY_BYTES) {
              const buf = Buffer.isBuffer(c) ? c : Buffer.from(c);
              const take = buf.subarray(0, MAX_ERROR_BODY_BYTES - errBytes);
              errChunks.push(take);
              errBytes += take.length;
            }
          });
          res.on('end', () => {
            if (settled) return;
            const msg = Buffer.concat(errChunks).toString('utf8') || `iSH container HTTP ${res.statusCode}`;
            safeOnStderr(Buffer.from(`${msg}\n`, 'utf8'));
            finish({ exitCode: 126, signal: null });
          });
          return;
        }

        let lineBuf = '';
        let droppingOversizedLine = false;
        let exitOutcome = null;

        const handleLine = (line) => {
          if (settled) return;
          const trimmed = line.trim();
          if (!trimmed) return;
          if (Buffer.byteLength(trimmed, 'utf8') > MAX_NDJSON_LINE_BYTES) {
            safeOnStderr(Buffer.from('[iSH RPC] Oversized NDJSON stream line truncated (> 512 KiB)\n', 'utf8'));
            return;
          }
          try {
            const evt = JSON.parse(trimmed);
            if (evt.type === 'stdout' && typeof evt.dataBase64 === 'string') {
              safeOnStdout(Buffer.from(evt.dataBase64, 'base64'));
            } else if (evt.type === 'stderr' && typeof evt.dataBase64 === 'string') {
              safeOnStderr(Buffer.from(evt.dataBase64, 'base64'));
            } else if (evt.type === 'exit') {
              exitOutcome = aborted
                ? { exitCode: null, signal: 'SIGTERM' }
                : {
                    exitCode: typeof evt.exitCode === 'number' ? evt.exitCode : 0,
                    signal: evt.signal || null,
                  };
            } else if (evt.type === 'error') {
              safeOnStderr(Buffer.from(`${evt.error || 'iSH execution failed'}\n`, 'utf8'));
              exitOutcome = { exitCode: typeof evt.exitCode === 'number' ? evt.exitCode : 127, signal: null };
            }
          } catch {}
        };

        res.setEncoding('utf8');
        res.on('data', (chunk) => {
          if (settled) return;
          let data = chunk;
          if (droppingOversizedLine) {
            const nlIdx = data.indexOf('\n');
            if (nlIdx < 0) return;
            droppingOversizedLine = false;
            data = data.slice(nlIdx + 1);
          }
          if (!data) return;
          lineBuf += data;
          let idx;
          while ((idx = lineBuf.indexOf('\n')) >= 0) {
            const line = lineBuf.slice(0, idx);
            lineBuf = lineBuf.slice(idx + 1);
            handleLine(line);
            if (settled) return;
          }
          if (Buffer.byteLength(lineBuf, 'utf8') > MAX_NDJSON_LINE_BYTES) {
            lineBuf = '';
            droppingOversizedLine = true;
            safeOnStderr(Buffer.from('[iSH RPC] Oversized NDJSON stream line truncated (> 512 KiB)\n', 'utf8'));
          }
        });
        res.on('end', () => {
          if (settled) return;
          if (!droppingOversizedLine && lineBuf.trim().length > 0) handleLine(lineBuf);
          lineBuf = '';
          if (exitOutcome) {
            finish(exitOutcome);
          } else if (aborted) {
            finish({ exitCode: null, signal: 'SIGTERM' });
          } else {
            safeOnStderr(Buffer.from('iSH stream ended unexpectedly without exit event\n', 'utf8'));
            finish({ exitCode: 1, signal: null });
          }
        });
        res.on('close', () => {
          if (settled) return;
          if (!droppingOversizedLine && lineBuf.trim().length > 0) handleLine(lineBuf);
          lineBuf = '';
          if (exitOutcome) {
            finish(exitOutcome);
          } else if (aborted) {
            finish({ exitCode: null, signal: 'SIGTERM' });
          } else {
            safeOnStderr(Buffer.from('iSH stream closed unexpectedly without exit event\n', 'utf8'));
            finish({ exitCode: 1, signal: null });
          }
        });
        res.on('error', (err) => {
          if (settled) return;
          if (!aborted) {
            safeOnStderr(Buffer.from(`iSH stream error: ${err.message}\n`, 'utf8'));
          }
          finish(aborted ? { exitCode: null, signal: 'SIGTERM' } : { exitCode: 1, signal: null });
        });
      },
    );

    req.on('error', (err) => {
      if (settled) return;
      if (!aborted) {
        safeOnStderr(Buffer.from(`iSH RPC connection error: ${err.message}\n`, 'utf8'));
      }
      finish(aborted ? { exitCode: null, signal: 'SIGTERM' } : { exitCode: 127, signal: null });
    });

    req.on('close', () => {
      if (!settled && aborted) {
        finish({ exitCode: null, signal: 'SIGTERM' });
      }
    });

    req.end(payload);
  });

  return {
    jobId,
    done,
    kill: (sig = 'SIGTERM') => {
      aborted = true;
      killRemote(sig);
    },
  };
}
