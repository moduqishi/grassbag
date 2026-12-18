/**
 * Streaming RPC client from iOS NodeMobile DSH Worker -> Swift `IosRuntimeController`
 * (`GbIshContainer` iSH-ARM64 Alpine Linux process & PTY execution).
 */
import crypto from 'node:crypto';
import http from 'node:http';
import { buildGuestEnvironment, hostPathToGuest, translateArgForGuest } from './ios-path-map.mjs';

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

  const killRemote = (sigName = 'SIGTERM') => {
    postNativeJson('/v1/ish/kill', { jobId, signal: sigName }, 4_000).catch(() => {});
  };

  const done = new Promise((resolve) => {
    const finish = (outcome) => {
      if (settled) return;
      settled = true;
      if (signal) signal.removeEventListener('abort', onAbort);
      resolve(outcome);
    };

    const onAbort = () => {
      aborted = true;
      killRemote('SIGTERM');
      setTimeout(() => {
        if (!settled) finish({ exitCode: null, signal: 'SIGTERM' });
      }, 450).unref?.();
    };

    if (signal?.aborted) {
      finish({ exitCode: null, signal: 'SIGTERM' });
      return;
    }
    signal?.addEventListener('abort', onAbort, { once: true });

    const req = http.request(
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
        if ((res.statusCode || 500) >= 400) {
          const errChunks = [];
          res.on('data', (c) => errChunks.push(c));
          res.on('end', () => {
            const msg = Buffer.concat(errChunks).toString('utf8') || `iSH container HTTP ${res.statusCode}`;
            onStderr?.(Buffer.from(`${msg}\n`, 'utf8'));
            finish({ exitCode: 126, signal: null });
          });
          return;
        }

        let lineBuf = '';
        let exitOutcome = null;

        const handleLine = (line) => {
          const trimmed = line.trim();
          if (!trimmed) return;
          try {
            const evt = JSON.parse(trimmed);
            if (evt.type === 'stdout' && typeof evt.dataBase64 === 'string') {
              onStdout?.(Buffer.from(evt.dataBase64, 'base64'));
            } else if (evt.type === 'stderr' && typeof evt.dataBase64 === 'string') {
              onStderr?.(Buffer.from(evt.dataBase64, 'base64'));
            } else if (evt.type === 'exit') {
              exitOutcome = aborted
                ? { exitCode: null, signal: 'SIGTERM' }
                : {
                    exitCode: typeof evt.exitCode === 'number' ? evt.exitCode : 0,
                    signal: evt.signal || null,
                  };
            } else if (evt.type === 'error') {
              onStderr?.(Buffer.from(`${evt.error || 'iSH execution failed'}\n`, 'utf8'));
              exitOutcome = { exitCode: typeof evt.exitCode === 'number' ? evt.exitCode : 127, signal: null };
            }
          } catch {}
        };

        res.setEncoding('utf8');
        res.on('data', (chunk) => {
          lineBuf += chunk;
          let idx;
          while ((idx = lineBuf.indexOf('\n')) >= 0) {
            const line = lineBuf.slice(0, idx);
            lineBuf = lineBuf.slice(idx + 1);
            handleLine(line);
          }
        });
        res.on('end', () => {
          if (lineBuf.trim().length > 0) handleLine(lineBuf);
          if (exitOutcome) {
            finish(exitOutcome);
          } else if (aborted) {
            finish({ exitCode: null, signal: 'SIGTERM' });
          } else {
            onStderr?.(Buffer.from('iSH stream ended unexpectedly without exit event\n', 'utf8'));
            finish({ exitCode: 1, signal: null });
          }
        });
        res.on('close', () => {
          if (settled) return;
          if (lineBuf.trim().length > 0) handleLine(lineBuf);
          if (exitOutcome) {
            finish(exitOutcome);
          } else if (aborted) {
            finish({ exitCode: null, signal: 'SIGTERM' });
          } else {
            onStderr?.(Buffer.from('iSH stream closed unexpectedly without exit event\n', 'utf8'));
            finish({ exitCode: 1, signal: null });
          }
        });
        res.on('error', (err) => {
          if (!aborted) {
            onStderr?.(Buffer.from(`iSH stream error: ${err.message}\n`, 'utf8'));
          }
          finish(aborted ? { exitCode: null, signal: 'SIGTERM' } : { exitCode: 1, signal: null });
        });
      },
    );

    req.on('error', (err) => {
      if (!aborted) {
        onStderr?.(Buffer.from(`iSH RPC connection error: ${err.message}\n`, 'utf8'));
      }
      finish(aborted ? { exitCode: null, signal: 'SIGTERM' } : { exitCode: 127, signal: null });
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
