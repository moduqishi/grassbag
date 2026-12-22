import test from 'node:test';
import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import {
  chmodSync,
  existsSync,
  lstatSync,
  mkdirSync,
  mkdtempSync,
  readdirSync,
  readFileSync,
  readlinkSync,
  realpathSync,
  rmSync,
  symlinkSync,
  truncateSync,
  writeFileSync,
} from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { PassThrough, Readable } from 'node:stream';
import { createGbridgeCore } from '../lib/index.js';
import {
  atomicWriteContainedFile,
  fallbackEphemeralScratchDiff,
  fallbackGitDiff,
  readBoundedLineWindowWithEncoding,
  readRegularWorkspaceFileBounded,
  readRegularWorkspaceFileWindow,
} from '../lib/domains/workspace.js';

function makeMockRes() {
  return {
    statusCode: 200,
    headers: {},
    bodyChunks: [],
    bodyText: '',
    writableEnded: false,
    destroyed: false,
    setHeader(k, v) {
      this.headers[k.toLowerCase()] = v;
    },
    writeHead(status, hdrs = {}) {
      this.statusCode = status;
      for (const [k, v] of Object.entries(hdrs)) {
        this.headers[k.toLowerCase()] = v;
      }
    },
    end(chunk = '') {
      const buf = typeof chunk === 'string' ? Buffer.from(chunk, 'utf8') : Buffer.from(chunk);
      this.bodyChunks.push(buf);
      this.bodyText += buf.toString('utf8');
      this.writableEnded = true;
    },
    buffer() {
      return Buffer.concat(this.bodyChunks);
    },
    json() {
      return JSON.parse(this.bodyText || '{}');
    },
  };
}

async function invokeCoreHttp(core, method, path, { body, token = 'r51-tok' } = {}) {
  const payload = body !== undefined ? Buffer.from(JSON.stringify(body), 'utf8') : Buffer.alloc(0);
  const req = Object.assign(Readable.from(payload.length > 0 ? [payload] : []), {
    method,
    url: `/gbridge/v1${path}`,
    headers: {
      host: '127.0.0.1:3081',
      authorization: `Bearer ${token}`,
      ...(body !== undefined ? { 'content-type': 'application/json', 'content-length': String(payload.length) } : {}),
    },
    socket: { remoteAddress: '127.0.0.1' },
  });
  const res = makeMockRes();
  await core.handleHttp(req, res, { mode: 'lan', bearerToken: token, lanPort: 3081 });
  return res;
}

function makeWorkspaceHarness(t) {
  const root = mkdtempSync(join(tmpdir(), 'gb-r51-a5-ws-'));
  const dshHome = mkdtempSync(join(tmpdir(), 'gb-r51-a5-home-'));
  const rawWsDir = join(root, 'workspace');
  const rawOutsideDir = join(root, 'outside');
  mkdirSync(rawWsDir, { recursive: true });
  mkdirSync(rawOutsideDir, { recursive: true });
  const wsDir = realpathSync(rawWsDir);
  const outsideDir = realpathSync(rawOutsideDir);

  const ownerPeer = { principal: { kind: 'owner' } };
  const ctx = {
    get(key) {
      if (key === 'workspaceRegistry') {
        return {
          list: () => [{ id: 'ws-r51', path: wsDir, title: 'R51HardeningWs', sessionIds: [] }],
          archivedSessionIds: [],
          pinnedSessionIds: [],
        };
      }
      if (key === 'connection') {
        return { browserPeer: ownerPeer };
      }
      return undefined;
    },
  };
  const core = createGbridgeCore(ctx, { dshHome, token: 'r51-tok' });
  t.after(() => {
    core.dispose?.();
    rmSync(root, { recursive: true, force: true });
    rmSync(dshHome, { recursive: true, force: true });
  });
  return { root: realpathSync(root), wsDir, outsideDir, core };
}

function encodeUtf16BeWithBom(text) {
  const le = Buffer.from(text, 'utf16le');
  le.swap16();
  return Buffer.concat([Buffer.from([0xfe, 0xff]), le]);
}

function tryCreateFifo(fifoPath) {
  if (process.platform === 'win32') return false;
  try {
    execFileSync('mkfifo', [fifoPath], { stdio: 'ignore' });
    return true;
  } catch {
    return false;
  }
}

test('R51-A5: readRegularWorkspaceFileBounded rejects symlinks, dangling symlinks, dirs, FIFOs, and oversized files with O_NOFOLLOW', async (t) => {
  const { wsDir, outsideDir } = makeWorkspaceHarness(t);

  const regularFile = join(wsDir, 'small.txt');
  writeFileSync(regularFile, 'hello bounded world', 'utf8');
  const outsideFile = join(outsideDir, 'secret.txt');
  writeFileSync(outsideFile, 'OUTSIDE_SECRET', 'utf8');

  const internalLink = join(wsDir, 'internal-link.txt');
  const escapeLink = join(wsDir, 'escape-link.txt');
  const danglingLink = join(wsDir, 'dangling-link.txt');
  symlinkSync('small.txt', internalLink);
  symlinkSync(outsideFile, escapeLink);
  symlinkSync('./does-not-exist.txt', danglingLink);

  const subDir = join(wsDir, 'subdir');
  mkdirSync(subDir, { recursive: true });

  // Regular file within cap succeeds
  const { buffer, stat } = await readRegularWorkspaceFileBounded(regularFile, 1024, { withStat: true });
  assert.equal(buffer.toString('utf8'), 'hello bounded world');
  assert.equal(stat.size, Buffer.byteLength('hello bounded world'));

  // Bounded head read with rejectIfExceeds: false returns exact prefix
  const prefix = await readRegularWorkspaceFileBounded(regularFile, 5, { rejectIfExceeds: false });
  assert.equal(prefix.toString('utf8'), 'hello');

  // Exceeding cap rejects with 413 gbridge/file_too_large
  await assert.rejects(
    () => readRegularWorkspaceFileBounded(regularFile, 5),
    (err) => err?.status === 413 && err?.code === 'gbridge/file_too_large',
  );

  // Valid internal symlink, escaping symlink, and dangling symlink are all refused
  for (const symPath of [internalLink, escapeLink, danglingLink]) {
    await assert.rejects(
      () => readRegularWorkspaceFileBounded(symPath, 1024),
      (err) => err?.status === 403 && err?.code === 'gbridge/symlink_not_allowed',
    );
  }

  // Directory rejected with 400 not_a_regular_file
  await assert.rejects(
    () => readRegularWorkspaceFileBounded(subDir, 1024),
    (err) => err?.status === 400 && err?.code === 'gbridge/not_a_regular_file',
  );

  // Missing file rejected with 404 file_not_found
  await assert.rejects(
    () => readRegularWorkspaceFileBounded(join(wsDir, 'missing.txt'), 1024),
    (err) => err?.status === 404 && err?.code === 'gbridge/file_not_found',
  );

  // FIFO rejected without blocking thanks to O_NONBLOCK + fh.stat().isFile()
  const fifoPath = join(wsDir, 'test.fifo');
  if (tryCreateFifo(fifoPath)) {
    await assert.rejects(
      () => readRegularWorkspaceFileBounded(fifoPath, 1024),
      (err) => err?.status === 400 && err?.code === 'gbridge/not_a_regular_file',
    );
  }
});

test('R51-A5: GET /workspaces/:id/files/read rejects symlinks, dangling symlinks, >16MiB binary, >64MiB text, and protects diff fallbacks', async (t) => {
  const { wsDir, outsideDir, core } = makeWorkspaceHarness(t);

  const realTxt = join(wsDir, 'real.txt');
  const outsideFile = join(outsideDir, 'secret.txt');
  writeFileSync(realTxt, 'safe-content\nline2\n', 'utf8');
  writeFileSync(outsideFile, 'TOP_SECRET', 'utf8');
  symlinkSync('real.txt', join(wsDir, 'internal-symlink.txt'));
  symlinkSync('./missing-target.txt', join(wsDir, 'dangling-symlink.txt'));
  symlinkSync(outsideFile, join(wsDir, 'escape-symlink.txt'));

  // Sparse oversized files (>16 MiB binary, >64 MiB text)
  const hugeBin = join(wsDir, 'huge.bin');
  writeFileSync(hugeBin, Buffer.alloc(0));
  truncateSync(hugeBin, 16 * 1024 * 1024 + 1024);

  const hugeTxt = join(wsDir, 'huge.log');
  writeFileSync(hugeTxt, Buffer.alloc(0));
  truncateSync(hugeTxt, 64 * 1024 * 1024 + 1024);

  // Over 2 MiB file triggers bounded helper 413 when called directly with 2 MiB cap
  const over2MiB = join(wsDir, 'over-2m.txt');
  writeFileSync(over2MiB, Buffer.alloc(2 * 1024 * 1024 + 16, 0x61));
  await assert.rejects(
    () => readRegularWorkspaceFileBounded(over2MiB, 2 * 1024 * 1024),
    (err) => err?.status === 413 && err?.code === 'gbridge/file_too_large',
  );

  // Regular file read works
  const okRes = await invokeCoreHttp(core, 'GET', '/workspaces/ws-r51/files/read?path=real.txt');
  assert.equal(okRes.statusCode, 200);
  assert.equal(okRes.json().file.text, 'safe-content\nline2\n'.replace(/\n$/, '\n'));

  // Internal symlink & dangling symlink refused for both text and binary reads
  for (const sym of ['internal-symlink.txt', 'dangling-symlink.txt']) {
    const textRes = await invokeCoreHttp(core, 'GET', `/workspaces/ws-r51/files/read?path=${encodeURIComponent(sym)}`);
    assert.equal(textRes.statusCode, 403, `text read on ${sym} must be 403`);
    assert.equal(textRes.json().error?.code, 'gbridge/symlink_not_allowed');

    const binRes = await invokeCoreHttp(core, 'GET', `/workspaces/ws-r51/files/read?path=${encodeURIComponent(sym)}&binary=true`);
    assert.equal(binRes.statusCode, 403, `binary read on ${sym} must be 403`);
    assert.equal(binRes.json().error?.code, 'gbridge/symlink_not_allowed');
  }

  // Escaping symlink still rejected with 403 path_outside_workspace
  const escRes = await invokeCoreHttp(core, 'GET', '/workspaces/ws-r51/files/read?path=escape-symlink.txt');
  assert.equal(escRes.statusCode, 403);
  assert.equal(escRes.json().error?.code, 'gbridge/path_outside_workspace');

  // >16 MiB binary rejected with 413
  const bigBinRes = await invokeCoreHttp(core, 'GET', '/workspaces/ws-r51/files/read?path=huge.bin&binary=true');
  assert.equal(bigBinRes.statusCode, 413);
  assert.equal(bigBinRes.json().error?.code, 'gbridge/file_too_large');

  // >64 MiB text rejected with 413
  const bigTxtRes = await invokeCoreHttp(core, 'GET', '/workspaces/ws-r51/files/read?path=huge.log');
  assert.equal(bigTxtRes.statusCode, 413);
  assert.equal(bigTxtRes.json().error?.code, 'gbridge/file_too_large');

  // fallbackEphemeralScratchDiff handles symlinks & >64 KiB files via bounded fd read without reading symlink target
  const scratchDir = mkdtempSync(join(tmpdir(), 'gb-r51-scratch-'));
  t.after(() => rmSync(scratchDir, { recursive: true, force: true }));
  writeFileSync(join(scratchDir, 'ok.txt'), 'a\nb\n', 'utf8');
  writeFileSync(join(scratchDir, 'over64k.txt'), 'x'.repeat(65 * 1024), 'utf8');
  symlinkSync('ok.txt', join(scratchDir, 'sym-ok.txt'));
  const scratchDiff = await fallbackEphemeralScratchDiff(scratchDir, 'uncommitted');
  const byPath = new Map(scratchDiff.files.map((f) => [f.path, f]));
  assert.equal(byPath.get('ok.txt')?.additions, 3);
  assert.equal(byPath.get('over64k.txt')?.oversized, true);
  assert.equal(byPath.get('sym-ok.txt')?.patch, 'Symlink added');

  // fallbackGitDiff handles untracked symlinks & >64 KiB files via bounded fd read
  const gitDir = mkdtempSync(join(tmpdir(), 'gb-r51-git-'));
  t.after(() => rmSync(gitDir, { recursive: true, force: true }));
  execFileSync('git', ['init', '-q'], { cwd: gitDir });
  writeFileSync(join(gitDir, 'small.txt'), 'hello\n', 'utf8');
  writeFileSync(join(gitDir, 'big65k.txt'), 'y'.repeat(66 * 1024), 'utf8');
  symlinkSync(outsideFile, join(gitDir, 'untracked-escape-sym.txt'));
  const gitDiff = await fallbackGitDiff(gitDir, 'uncommitted');
  const gitByPath = new Map(gitDiff.files.map((f) => [f.path, f]));
  assert.equal(gitByPath.get('big65k.txt')?.oversized, true);
  assert.equal(gitByPath.get('untracked-escape-sym.txt')?.patch, 'Symlink added');
  assert.doesNotMatch(gitByPath.get('untracked-escape-sym.txt')?.patch || '', /OUTSIDE_SECRET/);
});

test('R51-A5: large single-line (>4 MiB without newlines) is memory-safely truncated with truncated: true, and multi-line pagination stays exact', async (t) => {
  const { wsDir, core } = makeWorkspaceHarness(t);

  // 1. >4.5 MiB single-line minified payload with zero newlines
  const singleLinePath = join(wsDir, 'minified-bundle.js');
  const singleLineSize = 4.5 * 1024 * 1024;
  writeFileSync(singleLinePath, 'A'.repeat(singleLineSize), 'utf8');

  const singleRes = await invokeCoreHttp(core, 'GET', '/workspaces/ws-r51/files/read?path=minified-bundle.js&offset=1&limit=200');
  assert.equal(singleRes.statusCode, 200);
  const singleFile = singleRes.json().file;
  assert.equal(singleFile.truncated, true);
  assert.equal(singleFile.lines, 1);
  assert.equal(singleFile.bytes, singleLineSize);
  assert.ok(singleFile.text.length > 0 && singleFile.text.length <= 256 * 1024, `expected bounded single line <= 256 KiB, got ${singleFile.text.length}`);
  assert.equal(singleFile.text, 'A'.repeat(singleFile.text.length));

  // 2. Multi-line >2 MiB file whose combined window exceeds 2 MiB window cap -> truncated: true & eof: false
  const manyLongLinesPath = join(wsDir, 'many-long-lines.txt');
  const longLine = 'B'.repeat(240 * 1024);
  writeFileSync(manyLongLinesPath, Array.from({ length: 12 }, (_, idx) => `${idx + 1}:${longLine}`).join('\n') + '\n', 'utf8');

  const winCapRes = await invokeCoreHttp(core, 'GET', '/workspaces/ws-r51/files/read?path=many-long-lines.txt&offset=1&limit=100');
  assert.equal(winCapRes.statusCode, 200);
  const winFile = winCapRes.json().file;
  assert.equal(winFile.truncated, true);
  assert.equal(winFile.eof, false);
  assert.ok(winFile.text.length <= 2 * 1024 * 1024, `window must stay <= 2 MiB, got ${winFile.text.length}`);

  // 3. Normal multi-line >2 MiB file with CRLF & LF -> exact [offset, offset + limit) pagination & eof accuracy
  const totalLines = 28000;
  const multiPath = join(wsDir, 'normal-large.log');
  const linePayload = 'z'.repeat(70);
  const content = Array.from({ length: totalLines }, (_, idx) => `LINE_${idx + 1}_${linePayload}`).join('\r\n') + '\r\n';
  writeFileSync(multiPath, content, 'utf8');

  const midRes = await invokeCoreHttp(core, 'GET', '/workspaces/ws-r51/files/read?path=normal-large.log&offset=12345&limit=30');
  assert.equal(midRes.statusCode, 200);
  const midFile = midRes.json().file;
  assert.equal(midFile.truncated, false);
  assert.equal(midFile.eof, false);
  assert.equal(midFile.lines, 30);
  const midLines = midFile.text.split('\n');
  assert.equal(midLines.length, 30);
  assert.equal(midLines[0], `LINE_12345_${linePayload}`);
  assert.equal(midLines[29], `LINE_12374_${linePayload}`);

  const tailRes = await invokeCoreHttp(core, 'GET', `/workspaces/ws-r51/files/read?path=normal-large.log&offset=${totalLines - 9}&limit=10`);
  assert.equal(tailRes.statusCode, 200);
  const tailFile = tailRes.json().file;
  assert.equal(tailFile.truncated, false);
  assert.equal(tailFile.eof, true);
  assert.equal(tailFile.lines, 10);
  const tailLines = tailFile.text.split('\n');
  assert.equal(tailLines[0], `LINE_${totalLines - 9}_${linePayload}`);
  assert.equal(tailLines[9], `LINE_${totalLines}_${linePayload}`);
});

test('R51-A5: large UTF-16BE streamed window reads accurately, cleans up streams/fds on early break, and forwards rs error to swapper', async (t) => {
  const { wsDir, core } = makeWorkspaceHarness(t);

  // Build a >2.2 MiB UTF-16BE file with BOM and multilingual lines
  const lines = [];
  for (let i = 1; i <= 16000; i++) {
    lines.push(`BE_LINE_${i}_中文测试_${'Q'.repeat(55)}`);
  }
  const utf16BeBuf = encodeUtf16BeWithBom(lines.join('\n') + '\n');
  assert.ok(utf16BeBuf.length > 2 * 1024 * 1024);
  const utf16BePath = join(wsDir, 'large-utf16be.txt');
  writeFileSync(utf16BePath, utf16BeBuf);

  // 1. HTTP paginated read triggers early break after 20 lines
  const res = await invokeCoreHttp(core, 'GET', '/workspaces/ws-r51/files/read?path=large-utf16be.txt&offset=501&limit=20');
  assert.equal(res.statusCode, 200);
  const file = res.json().file;
  assert.equal(file.binary, undefined);
  assert.equal(file.truncated, false);
  assert.equal(file.eof, false);
  assert.equal(file.lines, 20);
  const gotLines = file.text.split('\n');
  assert.equal(gotLines[0], `BE_LINE_501_中文测试_${'Q'.repeat(55)}`);
  assert.equal(gotLines[19], `BE_LINE_520_中文测试_${'Q'.repeat(55)}`);

  // 2. Repeated early-break reads must not leak file descriptors or hang
  for (let round = 0; round < 12; round++) {
    const win = await readRegularWorkspaceFileWindow(utf16BePath, {
      encoding: 'utf16be',
      offset: 1 + round * 10,
      limit: 5,
    });
    assert.equal(win.lines, 5);
    assert.equal(win.eof, false);
    assert.equal(win.truncated, false);
  }

  // 3. Upstream rs error in UTF-16BE branch forwards to swapper, rejects cleanly, and destroys rs
  const mockRs = new PassThrough();
  const firstChunk = encodeUtf16BeWithBom('row1\nrow2\n').subarray(2);
  const promise = readBoundedLineWindowWithEncoding(mockRs, {
    encoding: 'utf16be',
    offset: 1,
    limit: 100,
  });
  mockRs.write(firstChunk);
  const injectedErr = Object.assign(new Error('EIO simulated read failure'), { code: 'EIO' });
  setImmediate(() => {
    mockRs.emit('error', injectedErr);
  });
  await assert.rejects(() => promise, (err) => err === injectedErr);
  assert.equal(mockRs.destroyed, true, 'source ReadStream must be destroyed after UTF-16BE error');
});

test('R51-A5: mutate create rejects dangling/valid symlinks (409 on overwrite:false, 403 on overwrite:true) and PUT content refuses symlinks', async (t) => {
  const { wsDir, outsideDir, core } = makeWorkspaceHarness(t);

  const realTarget = join(wsDir, 'existing-real.txt');
  writeFileSync(realTarget, 'precious-original', 'utf8');
  const outsideTarget = join(outsideDir, 'outside-victim.txt');
  writeFileSync(outsideTarget, 'outside-original', 'utf8');

  const danglingIn = join(wsDir, 'dangling-in.txt');
  const validIn = join(wsDir, 'valid-in.txt');
  const danglingOut = join(wsDir, 'dangling-out.txt');
  symlinkSync('./never-created.txt', danglingIn);
  symlinkSync('existing-real.txt', validIn);
  symlinkSync(join(outsideDir, 'never-created-outside.txt'), danglingOut);

  assert.equal(existsSync(danglingIn), false);
  assert.equal(lstatSync(danglingIn).isSymbolicLink(), true);

  // 1. mutate create on dangling symlink with overwrite: false MUST return 409 (not silently overwrite!)
  const createDanglingNoOverwrite = await invokeCoreHttp(core, 'POST', '/workspaces/ws-r51/files/mutate', {
    body: { action: 'create', path: 'dangling-in.txt', content: 'pwned', overwrite: false },
  });
  assert.equal(createDanglingNoOverwrite.statusCode, 409);
  assert.equal(createDanglingNoOverwrite.json().error?.code, 'gbridge/file_exists');
  assert.equal(lstatSync(danglingIn).isSymbolicLink(), true);
  assert.equal(readlinkSync(danglingIn), './never-created.txt');
  assert.equal(existsSync(join(wsDir, 'never-created.txt')), false);

  // 2. mutate create on dangling symlink with overwrite: true MUST still refuse symlink (403)
  const createDanglingOverwrite = await invokeCoreHttp(core, 'POST', '/workspaces/ws-r51/files/mutate', {
    body: { action: 'create', path: 'dangling-in.txt', content: 'pwned', overwrite: true },
  });
  assert.equal(createDanglingOverwrite.statusCode, 403);
  assert.equal(createDanglingOverwrite.json().error?.code, 'gbridge/symlink_not_allowed');
  assert.equal(lstatSync(danglingIn).isSymbolicLink(), true);
  assert.equal(existsSync(join(wsDir, 'never-created.txt')), false);

  // 3. mutate create on valid internal symlink: 409 on overwrite:false, 403 on overwrite:true; target untouched
  const createValidNoOverwrite = await invokeCoreHttp(core, 'POST', '/workspaces/ws-r51/files/mutate', {
    body: { action: 'create', path: 'valid-in.txt', content: 'pwned', overwrite: false },
  });
  assert.equal(createValidNoOverwrite.statusCode, 409);
  const createValidOverwrite = await invokeCoreHttp(core, 'POST', '/workspaces/ws-r51/files/mutate', {
    body: { action: 'create', path: 'valid-in.txt', content: 'pwned', overwrite: true },
  });
  assert.equal(createValidOverwrite.statusCode, 403);
  assert.equal(readFileSync(realTarget, 'utf8'), 'precious-original');

  // 4. mutate create on escaping dangling symlink -> 403 path_outside_workspace
  const createEscapeDangling = await invokeCoreHttp(core, 'POST', '/workspaces/ws-r51/files/mutate', {
    body: { action: 'create', path: 'dangling-out.txt', content: 'pwned', overwrite: false },
  });
  assert.equal(createEscapeDangling.statusCode, 403);
  assert.equal(createEscapeDangling.json().error?.code, 'gbridge/path_outside_workspace');
  assert.equal(existsSync(join(outsideDir, 'never-created-outside.txt')), false);

  // 5. PUT /files/content refuses both dangling and valid symlinks
  for (const sym of ['dangling-in.txt', 'valid-in.txt']) {
    const putSym = await invokeCoreHttp(core, 'PUT', '/workspaces/ws-r51/files/content', {
      body: { path: sym, content: 'pwned' },
    });
    assert.equal(putSym.statusCode, 403, `PUT ${sym} must be rejected with 403`);
    assert.equal(putSym.json().error?.code, 'gbridge/symlink_not_allowed');
  }
  assert.equal(readFileSync(realTarget, 'utf8'), 'precious-original');

  // 6. mutate mkdir & rename verify parent realpath containment and reject symlink targets for mkdir
  const mkdirOnSym = await invokeCoreHttp(core, 'POST', '/workspaces/ws-r51/files/mutate', {
    body: { action: 'mkdir', path: 'dangling-in.txt' },
  });
  assert.equal(mkdirOnSym.statusCode, 403);

  const mkdirOk = await invokeCoreHttp(core, 'POST', '/workspaces/ws-r51/files/mutate', {
    body: { action: 'mkdir', path: 'nested/sub/dir' },
  });
  assert.equal(mkdirOk.statusCode, 201);
  assert.equal(existsSync(join(wsDir, 'nested', 'sub', 'dir')), true);

  const createNormal = await invokeCoreHttp(core, 'POST', '/workspaces/ws-r51/files/mutate', {
    body: { action: 'create', path: 'nested/a.txt', content: 'hello' },
  });
  assert.equal(createNormal.statusCode, 201);

  const renameOk = await invokeCoreHttp(core, 'POST', '/workspaces/ws-r51/files/mutate', {
    body: { action: 'rename', path: 'nested/a.txt', newPath: 'moved-parent/deep/b.txt' },
  });
  assert.equal(renameOk.statusCode, 200);
  assert.equal(readFileSync(join(wsDir, 'moved-parent', 'deep', 'b.txt'), 'utf8'), 'hello');
});

test('R51-A5: atomicWriteContainedFile enforces realBase containment, rejects symlinks/dirs, uses exclusive temp open, and leaves zero .tmp residue on failure', async (t) => {
  const { wsDir, outsideDir } = makeWorkspaceHarness(t);

  // 1. Normal exclusive atomic write creates nested parents, preserves content, and leaves zero .tmp files
  const targetFile = join(wsDir, 'deep', 'notes.txt');
  const st1 = await atomicWriteContainedFile(wsDir, targetFile, Buffer.from('v1-content', 'utf8'));
  assert.equal(st1.size, Buffer.byteLength('v1-content'));
  assert.equal(readFileSync(targetFile, 'utf8'), 'v1-content');
  assert.deepEqual(
    readdirSync(join(wsDir, 'deep')).filter((n) => n.includes('.gb-write-')),
    [],
  );

  // Overwriting regular file updates content cleanly and leaves zero .tmp files
  const st2 = await atomicWriteContainedFile(wsDir, targetFile, Buffer.from('v2-updated', 'utf8'));
  assert.equal(st2.size, Buffer.byteLength('v2-updated'));
  assert.equal(readFileSync(targetFile, 'utf8'), 'v2-updated');
  assert.deepEqual(
    readdirSync(join(wsDir, 'deep')).filter((n) => n.includes('.gb-write-')),
    [],
  );

  // 2. Rejects symlink and dangling symlink targets with zero .tmp files left behind
  const symTarget = join(wsDir, 'deep', 'sym.txt');
  const danglingTarget = join(wsDir, 'deep', 'dangling.txt');
  symlinkSync('notes.txt', symTarget);
  symlinkSync('./missing.txt', danglingTarget);

  for (const badTarget of [symTarget, danglingTarget]) {
    await assert.rejects(
      () => atomicWriteContainedFile(wsDir, badTarget, Buffer.from('nope', 'utf8')),
      (err) => err?.status === 403 && err?.code === 'gbridge/symlink_not_allowed',
    );
  }
  assert.deepEqual(
    readdirSync(join(wsDir, 'deep')).filter((n) => n.includes('.gb-write-')),
    [],
  );

  // 3. Rejects target escaping realBase (including via symlinked parent dir)
  const escapeDirLink = join(wsDir, 'escape-dir');
  symlinkSync(outsideDir, escapeDirLink, 'dir');
  await assert.rejects(
    () => atomicWriteContainedFile(wsDir, join(escapeDirLink, 'pwn.txt'), Buffer.from('escape', 'utf8')),
    (err) => err?.status === 403 && err?.code === 'gbridge/path_outside_workspace',
  );
  assert.equal(existsSync(join(outsideDir, 'pwn.txt')), false);

  // 4. Rejects directory target with 400 and leaves zero .tmp files
  const dirTarget = join(wsDir, 'deep', 'as-dir');
  mkdirSync(dirTarget);
  await assert.rejects(
    () => atomicWriteContainedFile(wsDir, dirTarget, Buffer.from('nope', 'utf8')),
    (err) => err?.status === 400 && err?.code === 'gbridge/not_a_regular_file',
  );
  assert.deepEqual(
    readdirSync(join(wsDir, 'deep')).filter((n) => n.includes('.gb-write-')),
    [],
  );

  // 5. Failure during exclusive temp file creation in read-only parent (POSIX non-root) leaves zero .tmp files
  if (process.platform !== 'win32' && typeof process.getuid === 'function' && process.getuid() !== 0) {
    const roDir = join(wsDir, 'readonly-dir');
    mkdirSync(roDir, { recursive: true });
    chmodSync(roDir, 0o555);
    t.after(() => {
      try { chmodSync(roDir, 0o755); } catch {}
    });
    await assert.rejects(
      () => atomicWriteContainedFile(wsDir, join(roDir, 'cannot-write.txt'), Buffer.from('fail', 'utf8')),
      (err) => err?.code === 'EACCES' || err?.code === 'EPERM',
    );
    assert.deepEqual(readdirSync(roDir), []);
  }
});
