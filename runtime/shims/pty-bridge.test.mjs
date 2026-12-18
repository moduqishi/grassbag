import assert from 'node:assert/strict';
import { spawn } from 'node:child_process';
import { existsSync, mkdtempSync, readFileSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { dirname, join } from 'node:path';
import { test } from 'node:test';
import { fileURLToPath } from 'node:url';

const BRIDGE_PATH = join(dirname(fileURLToPath(import.meta.url)), 'pty-bridge.mjs');

function isPidAlive(pid) {
  if (!Number.isInteger(pid) || pid <= 1) return false;
  try {
    process.kill(pid, 0);
    return true;
  } catch (err) {
    return err?.code === 'EPERM';
  }
}

async function waitForFilePid(filePath, timeoutMs = 5000) {
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    if (existsSync(filePath)) {
      const text = readFileSync(filePath, 'utf8').trim();
      const pid = Number.parseInt(text, 10);
      if (Number.isInteger(pid) && pid > 1) return pid;
    }
    await new Promise((r) => setTimeout(r, 20));
  }
  throw new Error(`Timed out waiting for PID file: ${filePath}`);
}

async function waitForPidDead(pid, timeoutMs = 2000) {
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    if (!isPidAlive(pid)) return true;
    await new Promise((r) => setTimeout(r, 20));
  }
  return !isPidAlive(pid);
}

test('pty-bridge catches stdout EPIPE and kills detached child process group including stubborn grandchild', async () => {
  const dir = mkdtempSync(join(tmpdir(), 'gb-pty-epipe-'));
  const shellPidFile = join(dir, 'shell.pid');
  const grandPidFile = join(dir, 'grand.pid');
  let shellPid = null;
  let grandPid = null;
  let bridge = null;

  try {
    bridge = spawn(process.execPath, [BRIDGE_PATH, '/bin/sh', dir, '80', '24'], {
      stdio: ['pipe', 'pipe', 'pipe'],
      env: { ...process.env },
    });

    let stderrText = '';
    bridge.stderr.on('data', (chunk) => {
      stderrText += chunk.toString('utf8');
    });

    const exitPromise = new Promise((resolve) => {
      bridge.once('exit', (code, signal) => resolve({ code, signal }));
    });

    // Spawn a stubborn grandchild in the same detached process group (`set +m` ensures bash/sh
    // keeps children in the detached group `-shellPid` on both macOS and Linux) that traps
    // SIGTERM/SIGHUP and ignores its own stdout EPIPE, so only pty-bridge's SIGKILL can reap it.
    const grandchildCode = [
      "process.on('SIGTERM', () => {});",
      "process.on('SIGHUP', () => {});",
      "process.stdout.on('error', () => {});",
      `require('node:fs').writeFileSync(${JSON.stringify(grandPidFile)}, String(process.pid));`,
      "setInterval(() => { try { process.stdout.write('spam-line\\n'); } catch {} }, 15);",
    ].join(' ');
    const cmd = [
      'set +m',
      `echo $$ > ${JSON.stringify(shellPidFile)}`,
      `${JSON.stringify(process.execPath)} -e ${JSON.stringify(grandchildCode)} &`,
      '',
    ].join('\n');
    bridge.stdin.write(cmd);

    shellPid = await waitForFilePid(shellPidFile);
    grandPid = await waitForFilePid(grandPidFile);
    assert.equal(isPidAlive(shellPid), true, 'shell process should be alive before EPIPE');
    assert.equal(isPidAlive(grandPid), true, 'stubborn grandchild should be alive before EPIPE');

    // Close parent's read end of stdout pipe to trigger EPIPE on pty-bridge's process.stdout.
    bridge.stdout.destroy();

    const { code, signal } = await exitPromise;
    assert.equal(signal, null, `expected clean exit without signal, got ${signal}`);
    assert.equal(code, 0, `expected exit code 0 on stdout EPIPE, got ${code}; stderr=${stderrText}`);
    assert.doesNotMatch(stderrText, /Unhandled 'error' event|Error: write EPIPE/i);

    assert.equal(await waitForPidDead(shellPid), true, `shell pid ${shellPid} leaked after EPIPE`);
    assert.equal(await waitForPidDead(grandPid), true, `grandchild pid ${grandPid} leaked after EPIPE`);
  } finally {
    if (bridge && bridge.exitCode === null) {
      try { bridge.kill('SIGKILL'); } catch {}
    }
    if (shellPid && isPidAlive(shellPid)) {
      try { process.kill(-shellPid, 'SIGKILL'); } catch {}
      try { process.kill(shellPid, 'SIGKILL'); } catch {}
    }
    if (grandPid && isPidAlive(grandPid)) {
      try { process.kill(grandPid, 'SIGKILL'); } catch {}
    }
    rmSync(dir, { recursive: true, force: true });
  }
});

test('pty-bridge re-entrant cleanup keeps 90ms timer refd and SIGKILLs stubborn detached process group', async () => {
  const dir = mkdtempSync(join(tmpdir(), 'gb-pty-reentry-'));
  const shellPidFile = join(dir, 'shell.pid');
  const grandPidFile = join(dir, 'grand.pid');
  let shellPid = null;
  let grandPid = null;
  let bridge = null;

  try {
    bridge = spawn(process.execPath, [BRIDGE_PATH, '/bin/sh', dir, '80', '24'], {
      stdio: ['pipe', 'pipe', 'pipe'],
      env: { ...process.env },
    });

    bridge.stdout.resume();
    let stderrText = '';
    bridge.stderr.on('data', (chunk) => {
      stderrText += chunk.toString('utf8');
    });

    const exitPromise = new Promise((resolve) => {
      bridge.once('exit', (code, signal) => resolve({ code, signal }));
    });

    const grandchildCode = [
      "process.on('SIGTERM', () => {});",
      "process.on('SIGHUP', () => {});",
      `require('node:fs').writeFileSync(${JSON.stringify(grandPidFile)}, String(process.pid));`,
      'setInterval(() => {}, 1000);',
    ].join(' ');
    const cmd = [
      'set +m',
      `echo $$ > ${JSON.stringify(shellPidFile)}`,
      `${JSON.stringify(process.execPath)} -e ${JSON.stringify(grandchildCode)} &`,
      '',
    ].join('\n');
    bridge.stdin.write(cmd);

    shellPid = await waitForFilePid(shellPidFile);
    grandPid = await waitForFilePid(grandPidFile);
    assert.equal(isPidAlive(grandPid), true);

    // Trigger overlapping teardown events (stdin end + SIGTERM + SIGHUP) to verify idempotent
    // `cleaningUp` guard and ref'd 90ms SIGKILL escalation.
    bridge.stdin.end();
    bridge.kill('SIGTERM');
    bridge.kill('SIGHUP');

    const { code, signal } = await exitPromise;
    assert.equal(signal, null);
    assert.equal(code, 0, `expected exit code 0, got ${code}; stderr=${stderrText}`);
    assert.equal(await waitForPidDead(shellPid), true, `shell pid ${shellPid} leaked after teardown`);
    assert.equal(await waitForPidDead(grandPid), true, `grandchild pid ${grandPid} leaked after teardown`);
  } finally {
    if (bridge && bridge.exitCode === null) {
      try { bridge.kill('SIGKILL'); } catch {}
    }
    if (shellPid && isPidAlive(shellPid)) {
      try { process.kill(-shellPid, 'SIGKILL'); } catch {}
      try { process.kill(shellPid, 'SIGKILL'); } catch {}
    }
    if (grandPid && isPidAlive(grandPid)) {
      try { process.kill(grandPid, 'SIGKILL'); } catch {}
    }
    rmSync(dir, { recursive: true, force: true });
  }
});

test('pty-bridge safely ignores writes after child shell exits without uncaught stdin errors', async () => {
  const dir = mkdtempSync(join(tmpdir(), 'gb-pty-stdin-'));
  let bridge = null;
  try {
    bridge = spawn(process.execPath, [BRIDGE_PATH, '/bin/sh', dir, '80', '24'], {
      stdio: ['pipe', 'pipe', 'pipe'],
      env: { ...process.env },
    });
    bridge.stdout.resume();
    let stderrText = '';
    bridge.stderr.on('data', (chunk) => {
      stderrText += chunk.toString('utf8');
    });
    const exitPromise = new Promise((resolve) => {
      bridge.once('exit', (code, signal) => resolve({ code, signal }));
    });
    bridge.stdin.on('error', () => {});
    bridge.stdin.write('exit 0\n');
    // Write trailing chunks while child is shutting down to verify try/catch + error listener guard.
    for (let i = 0; i < 5; i++) {
      try {
        bridge.stdin.write(`echo trailing-${i}\n`);
      } catch {}
    }
    const { code, signal } = await exitPromise;
    assert.equal(signal, null);
    assert.equal(code, 0, `expected exit code 0, got ${code}; stderr=${stderrText}`);
    assert.doesNotMatch(stderrText, /Unhandled 'error' event|EPIPE|ERR_STREAM/i);
  } finally {
    if (bridge && bridge.exitCode === null) {
      try { bridge.kill('SIGKILL'); } catch {}
    }
    rmSync(dir, { recursive: true, force: true });
  }
});
