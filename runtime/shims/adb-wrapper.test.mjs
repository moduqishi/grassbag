import assert from 'node:assert/strict';
import { test } from 'node:test';
import { execFile } from 'node:child_process';
import { chmodSync, mkdtempSync, rmSync, writeFileSync } from 'node:fs';
import { createServer } from 'node:http';
import { tmpdir } from 'node:os';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { promisify } from 'node:util';

const execFileAsync = promisify(execFile);
const WRAPPER_PATH = join(dirname(fileURLToPath(import.meta.url)), 'droid-bin', 'adb-wrapper.mjs');

async function withMockDroidServer(handler, fn) {
  const dir = mkdtempSync(join(tmpdir(), 'gb-adb-wrap-'));
  const sock = join(dir, 'droid.sock');
  const server = createServer((req, res) => {
    const chunks = [];
    req.on('data', (c) => chunks.push(c));
    req.on('end', () => {
      const payload = JSON.parse(Buffer.concat(chunks).toString('utf8') || '{}');
      const reply = handler(payload, req.headers);
      const text = JSON.stringify(reply);
      res.writeHead(200, { 'content-type': 'application/json' });
      res.end(text);
    });
  });
  await new Promise((resolve) => server.listen(sock, resolve));
  try {
    await fn({ dir, sock });
  } finally {
    await new Promise((resolve) => server.close(resolve));
    rmSync(dir, { recursive: true, force: true });
  }
}

test('adb-wrapper bridges adb devices and adb shell through Shizuku when no TCP adbd device is attached', async () => {
  const executedCmds = [];
  await withMockDroidServer(
    (payload, headers) => {
      assert.equal(headers.authorization, 'Bearer test-droid-tok');
      if (payload.action === 'adb_status') {
        return { ok: true, shizukuAuthorized: true, adbConnected: false };
      }
      if (payload.action === 'adb_exec') {
        executedCmds.push(payload.args);
        return { ok: true, stdout: 'package:dev.grassbag.grassbag\n', stderr: '', exitCode: 0 };
      }
      return { ok: false };
    },
    async ({ dir, sock }) => {
      const fakeAdb = join(dir, 'fake-adb');
      writeFileSync(
        fakeAdb,
        '#!/usr/bin/env sh\nif [ "$1" = "devices" ]; then\n  printf "List of devices attached\\n\\n"\n  exit 0\nfi\nprintf "error: no devices/emulators found\\n" >&2\nexit 1\n',
      );
      chmodSync(fakeAdb, 0o755);

      const env = {
        ...process.env,
        HOME: dir,
        GRASSBAG_REAL_ADB_BIN: fakeAdb,
        DROID_BRIDGE_SOCKET: sock,
        DROID_BRIDGE_TOKEN: 'test-droid-tok',
      };

      const devRes = await execFileAsync(process.execPath, [WRAPPER_PATH, 'devices', '-l'], { env });
      assert.match(devRes.stdout, /shizuku-local\s+device\s+product:grassbag/);

      const shellRes = await execFileAsync(
        process.execPath,
        [WRAPPER_PATH, 'shell', 'pm', 'list', 'packages', 'grassbag'],
        { env },
      );
      assert.equal(shellRes.stdout, 'package:dev.grassbag.grassbag\n');
      assert.deepEqual(executedCmds, [['pm list packages grassbag']]);
    },
  );
});

test('adb-wrapper delegates directly to real /usr/bin/adb when a wireless TCP device is connected', async () => {
  let bridgeCalled = false;
  await withMockDroidServer(
    () => {
      bridgeCalled = true;
      return { ok: true, shizukuAuthorized: true };
    },
    async ({ dir, sock }) => {
      const fakeAdb = join(dir, 'fake-adb');
      writeFileSync(
        fakeAdb,
        '#!/usr/bin/env sh\nif [ "$1" = "devices" ]; then\n  printf "List of devices attached\\n127.0.0.1:41555\\tdevice\\n\\n"\n  exit 0\nfi\nprintf "REAL_ADB:%s\\n" "$*"\nexit 0\n',
      );
      chmodSync(fakeAdb, 0o755);

      const env = {
        ...process.env,
        HOME: dir,
        GRASSBAG_REAL_ADB_BIN: fakeAdb,
        DROID_BRIDGE_SOCKET: sock,
        DROID_BRIDGE_TOKEN: 'test-droid-tok',
      };

      const devRes = await execFileAsync(process.execPath, [WRAPPER_PATH, 'devices'], { env });
      assert.match(devRes.stdout, /127\.0\.0\.1:41555\tdevice/);
      assert.doesNotMatch(devRes.stdout, /shizuku-local/);

      const shellRes = await execFileAsync(process.execPath, [WRAPPER_PATH, 'shell', 'id'], { env });
      assert.equal(shellRes.stdout, 'REAL_ADB:shell id\n');
      assert.equal(bridgeCalled, false);
    },
  );
});

test('adb-wrapper refuses to show fake shizuku-local device and fails fast when Shizuku binder is unhealthy', async () => {
  let execCalled = false;
  await withMockDroidServer(
    (payload) => {
      if (payload.action === 'adb_status') {
        return {
          ok: true,
          shizukuRunning: true,
          shizukuAuthorized: true,
          shizukuHealthy: false,
          shizukuShellHealthy: false,
          adbConnected: false,
          lastError: 'Shizuku 服务进程无响应（常见于 OriginOS / Android 17 后台冻结）',
        };
      }
      if (payload.action === 'adb_exec') {
        execCalled = true;
      }
      return { ok: false };
    },
    async ({ dir, sock }) => {
      const fakeAdb = join(dir, 'fake-adb');
      writeFileSync(
        fakeAdb,
        '#!/usr/bin/env sh\nif [ "$1" = "devices" ]; then\n  printf "List of devices attached\\n\\n"\n  exit 0\nfi\nprintf "error: no devices/emulators found\\n" >&2\nexit 1\n',
      );
      chmodSync(fakeAdb, 0o755);

      const env = {
        ...process.env,
        HOME: dir,
        GRASSBAG_REAL_ADB_BIN: fakeAdb,
        DROID_BRIDGE_SOCKET: sock,
        DROID_BRIDGE_TOKEN: 'test-droid-tok',
      };

      const devRes = await execFileAsync(process.execPath, [WRAPPER_PATH, 'devices'], { env });
      assert.doesNotMatch(devRes.stdout, /shizuku-local/);

      await assert.rejects(
        execFileAsync(process.execPath, [WRAPPER_PATH, 'shell', 'echo', 'ok'], { env }),
        (err) => {
          assert.equal(err.code, 1);
          assert.match(err.stderr, /Shizuku 服务进程无响应/);
          return true;
        },
      );
      assert.equal(execCalled, false);
    },
  );
});
