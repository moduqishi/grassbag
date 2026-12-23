import test from 'node:test';
import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import { createServer, request as httpRequest } from 'node:http';
import { mkdirSync, mkdtempSync, rmSync, symlinkSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { tmpdir } from 'node:os';
import { Readable } from 'node:stream';
import { deflateRawSync, gzipSync } from 'node:zlib';

import { listArchiveFile, readArchiveEntry } from '../lib/archive-inspector.js';
import { createGbridgeCore, PREFIX } from '../lib/index.js';

// ── Minimal ZIP & TAR builders for self-contained deterministic fixtures ─────

function crc32(buf) {
  let c = 0xffffffff;
  for (let i = 0; i < buf.length; i++) {
    c ^= buf[i];
    for (let k = 0; k < 8; k++) {
      c = (c & 1) ? (0xedb88320 ^ (c >>> 1)) : (c >>> 1);
    }
  }
  return (c ^ 0xffffffff) >>> 0;
}

function buildZip(entries) {
  const localParts = [];
  const centralParts = [];
  let offset = 0;

  for (const item of entries) {
    const nameBuf = Buffer.from(item.name, 'utf8');
    const raw = Buffer.isBuffer(item.data) ? item.data : Buffer.from(item.data ?? '', 'utf8');
    const method = item.deflate ? 8 : 0;
    const comp = method === 8 ? deflateRawSync(raw) : raw;
    const crc = crc32(raw);

    const local = Buffer.alloc(30);
    local.writeUInt32LE(0x04034b50, 0);
    local.writeUInt16LE(20, 4);
    local.writeUInt16LE(0x0800, 6); // UTF-8 flag
    local.writeUInt16LE(method, 8);
    local.writeUInt32LE(crc, 14);
    local.writeUInt32LE(comp.length, 18);
    local.writeUInt32LE(raw.length, 22);
    local.writeUInt16LE(nameBuf.length, 26);
    localParts.push(local, nameBuf, comp);

    const central = Buffer.alloc(46);
    central.writeUInt32LE(0x02014b50, 0);
    central.writeUInt16LE(20, 4);
    central.writeUInt16LE(20, 6);
    central.writeUInt16LE(0x0800, 8);
    central.writeUInt16LE(method, 10);
    central.writeUInt32LE(crc, 16);
    central.writeUInt32LE(comp.length, 20);
    central.writeUInt32LE(raw.length, 24);
    central.writeUInt16LE(nameBuf.length, 28);
    central.writeUInt32LE(offset, 42);
    centralParts.push(central, nameBuf);

    offset += local.length + nameBuf.length + comp.length;
  }

  const centralBuf = Buffer.concat(centralParts);
  const eocd = Buffer.alloc(22);
  eocd.writeUInt32LE(0x06054b50, 0);
  eocd.writeUInt16LE(entries.length, 8);
  eocd.writeUInt16LE(entries.length, 10);
  eocd.writeUInt32LE(centralBuf.length, 12);
  eocd.writeUInt32LE(offset, 16);

  return Buffer.concat([...localParts, centralBuf, eocd]);
}

function buildTar(entries) {
  const blocks = [];
  for (const item of entries) {
    const data = Buffer.isBuffer(item.data) ? item.data : Buffer.from(item.data ?? '', 'utf8');
    const isDir = item.isDir === true || item.name.endsWith('/');
    const hdr = Buffer.alloc(512, 0);
    Buffer.from(item.name, 'utf8').copy(hdr, 0, 0, 100);
    Buffer.from(isDir ? '0000755\0' : '0000644\0', 'ascii').copy(hdr, 100);
    Buffer.from('0000000\0', 'ascii').copy(hdr, 108);
    Buffer.from('0000000\0', 'ascii').copy(hdr, 116);
    Buffer.from(`${(isDir ? 0 : data.length).toString(8).padStart(11, '0')}\0`, 'ascii').copy(hdr, 124);
    Buffer.from(`${Math.floor(Date.now() / 1000).toString(8).padStart(11, '0')}\0`, 'ascii').copy(hdr, 136);
    hdr.fill(0x20, 148, 156); // checksum placeholder
    hdr[156] = isDir ? 0x35 : 0x30; // '5' or '0'
    Buffer.from('ustar\0', 'ascii').copy(hdr, 257);
    Buffer.from('00', 'ascii').copy(hdr, 263);

    let sum = 0;
    for (let i = 0; i < 512; i++) sum += hdr[i];
    Buffer.from(`${sum.toString(8).padStart(6, '0')}\0 `, 'ascii').copy(hdr, 148);
    blocks.push(hdr);

    if (!isDir && data.length > 0) {
      blocks.push(data);
      const rem = data.length % 512;
      if (rem !== 0) blocks.push(Buffer.alloc(512 - rem, 0));
    }
  }
  blocks.push(Buffer.alloc(1024, 0));
  return Buffer.concat(blocks);
}

function rawReq(port, path, { method = 'GET', cookie = 'dsh-auth=ok' } = {}) {
  return new Promise((resolve, reject) => {
    const req = httpRequest({
      host: '127.0.0.1',
      port,
      path: `${PREFIX}${path}`,
      method,
      headers: { cookie },
    }, (res) => {
      const chunks = [];
      res.on('data', (c) => chunks.push(c));
      res.on('end', () => {
        const body = Buffer.concat(chunks);
        let json = null;
        if ((res.headers['content-type'] || '').includes('application/json')) {
          json = JSON.parse(body.toString('utf8'));
        }
        resolve({ status: res.statusCode, headers: res.headers, body, json });
      });
    });
    req.on('error', reject);
    req.end();
  });
}

test('archive-inspector lists and extracts ZIP, TAR, TAR.GZ, GZIP and enforces zip-slip & bomb caps', async (t) => {
  const dir = mkdtempSync(join(tmpdir(), 'gbridge-arch-'));
  t.after(() => rmSync(dir, { recursive: true, force: true }));

  // 1. ZIP (STORED + DEFLATE + UTF-8 + zip-slip entry)
  const zipPath = join(dir, 'sample.zip');
  const zipBuf = buildZip([
    { name: 'docs/', data: '', deflate: false },
    { name: 'docs/说明.md', data: '# 你好 GrassBag\n\n支持压缩包内联预览。', deflate: true },
    { name: 'hello.txt', data: 'plain stored entry', deflate: false },
    { name: '../evil.txt', data: 'should-be-filtered', deflate: false },
  ]);
  writeFileSync(zipPath, zipBuf);

  const zipListing = await listArchiveFile(zipPath);
  assert.equal(zipListing.format, 'zip');
  const zipPaths = zipListing.entries.map((e) => e.path);
  assert.ok(zipPaths.includes('docs/说明.md'));
  assert.ok(zipPaths.includes('hello.txt'));
  assert.ok(!zipPaths.some((p) => p.includes('evil.txt')));

  const mdExtracted = await readArchiveEntry(zipPath, 'docs/说明.md');
  assert.equal(mdExtracted.bytes.toString('utf8'), '# 你好 GrassBag\n\n支持压缩包内联预览。');
  const storedExtracted = await readArchiveEntry(zipPath, 'hello.txt');
  assert.equal(storedExtracted.bytes.toString('utf8'), 'plain stored entry');

  // Zip-slip rejection
  await assert.rejects(
    () => readArchiveEntry(zipPath, '../evil.txt'),
    (err) => err && err.status === 400,
  );

  // Zip-bomb streaming cap
  const bombZipPath = join(dir, 'bomb.zip');
  writeFileSync(bombZipPath, buildZip([
    { name: 'huge.txt', data: Buffer.alloc(64 * 1024, 0x41), deflate: true },
  ]));
  await assert.rejects(
    () => readArchiveEntry(bombZipPath, 'huge.txt', { maxBytes: 4096 }),
    (err) => err && err.status === 413,
  );

  // 2. TAR + TAR.GZ
  const tarBuf = buildTar([
    { name: 'web/', isDir: true },
    { name: 'web/index.html', data: '<h1>TAR OK</h1>' },
  ]);
  const tarPath = join(dir, 'bundle.tar');
  const tgzPath = join(dir, 'bundle.tar.gz');
  writeFileSync(tarPath, tarBuf);
  writeFileSync(tgzPath, gzipSync(tarBuf));

  const tarList = await listArchiveFile(tarPath);
  assert.equal(tarList.format, 'tar');
  assert.ok(tarList.entries.some((e) => e.path === 'web/index.html'));
  const tarHtml = await readArchiveEntry(tarPath, 'web/index.html');
  assert.equal(tarHtml.bytes.toString('utf8'), '<h1>TAR OK</h1>');

  const tgzList = await listArchiveFile(tgzPath);
  assert.equal(tgzList.format, 'tar.gz');
  assert.ok(tgzList.entries.some((e) => e.path === 'web/index.html'));
  const tgzHtml = await readArchiveEntry(tgzPath, 'web/index.html');
  assert.equal(tgzHtml.bytes.toString('utf8'), '<h1>TAR OK</h1>');

  // 3. Standalone GZIP
  const gzPath = join(dir, 'app.log.gz');
  writeFileSync(gzPath, gzipSync(Buffer.from('2026-12-04 INFO ready\n', 'utf8')));
  const gzList = await listArchiveFile(gzPath);
  assert.equal(gzList.format, 'gzip');
  assert.equal(gzList.entries.length, 1);
  assert.equal(gzList.entries[0].path, 'app.log');
  const gzData = await readArchiveEntry(gzPath, 'app.log');
  assert.equal(gzData.bytes.toString('utf8'), '2026-12-04 INFO ready\n');
});

test('workspace endpoints handle UTF-16 BOM text, >2MB streamed pagination, archive list/entry, and non-image chat attachment stream', async (t) => {
  const wsDir = mkdtempSync(join(tmpdir(), 'gbridge-ws-preview-'));
  const outsideDir = mkdtempSync(join(tmpdir(), 'gbridge-ws-outside-'));
  t.after(() => {
    rmSync(wsDir, { recursive: true, force: true });
    rmSync(outsideDir, { recursive: true, force: true });
  });

  // UTF-16 LE BOM text file
  const utf16Le = Buffer.concat([
    Buffer.from([0xff, 0xfe]),
    Buffer.from('Hello UTF-16\n第二行测试\n', 'utf16le'),
  ]);
  writeFileSync(join(wsDir, 'windows-note.txt'), utf16Le);

  // > 2MB log file to verify streaming pagination without HTTP 413
  const bigLines = [];
  for (let i = 1; i <= 26000; i++) {
    bigLines.push(`2026-12-04T00:00:00Z INFO line=${i} payload=${'x'.repeat(68)}`);
  }
  writeFileSync(join(wsDir, 'large.log'), bigLines.join('\n') + '\n', 'utf8');

  // ZIP inside workspace & secret ZIP outside workspace
  const archiveBytes = buildZip([
    { name: 'src/index.html', data: '<!doctype html><title>Demo</title><h1>Hi</h1>', deflate: true },
  ]);
  writeFileSync(join(wsDir, 'release.zip'), archiveBytes);
  writeFileSync(join(outsideDir, 'secret.zip'), archiveBytes);

  const gw = {
    claimsEndpoint: (ep) => ep === 'session/page' || ep === 'session/attachment',
    collectSrcClaims: () => ['session/page', 'session/attachment'],
    operatorPeer: () => ({ id: 'op' }),
    async dispatchRpc(endpoint, payload) {
      if (endpoint === 'session/attachment') {
        // Simulate DSH 0.2.2-rc.5 refusing non-image attachment via session/attachment
        return { ok: false, error: { code: 'session/attachment-not-image', message: 'Not an image' } };
      }
      if (endpoint === 'session/page') {
        return {
          ok: true,
          value: {
            records: [
              {
                type: 'event',
                event: {
                  type: 'user/message',
                  data: {
                    content: [
                      {
                        type: 'file',
                        attachment: {
                          attachmentId: 'att-zip-1',
                          filename: 'release.zip',
                          mediaType: 'application/zip',
                          bytes: archiveBytes.length,
                        },
                      },
                    ],
                  },
                },
              },
            ],
          },
        };
      }
      return { ok: false, error: { code: 'unsupported', message: endpoint } };
    },
  };

  const ctx = {
    get: (k) => ({
      typertGateway: gw,
      typert: { local: { list: () => [] } },
      connection: { admit: () => ({ peer: { id: 'op' } }) },
      webServer: { host: '127.0.0.1', port: 3080 },
      workspaceRegistry: {
        list: () => [{ id: 'ws-1', path: wsDir, title: 'Preview WS', sessionIds: ['s1'] }],
      },
      attachments: {
        readFileStream(ref) {
          assert.equal(ref.attachmentId, 'att-zip-1');
          return Readable.from([archiveBytes]);
        },
      },
    })[k],
    logger: { warn: () => {} },
  };

  const core = createGbridgeCore(ctx, { bootId: 'boot-preview-test' });
  const server = createServer((req, res) => core.handleHttp(req, res, { mode: 'webServer' }));
  await new Promise((r) => server.listen(0, '127.0.0.1', r));
  const { port } = server.address();
  t.after(() => { core.dispose(); server.closeAllConnections?.(); server.close(); });

  const encWs = 'ws-1';

  // 1. UTF-16 LE BOM decoded cleanly as text (not binary!)
  const utf16Res = await rawReq(port, `/workspaces/${encWs}/files/read?path=windows-note.txt`);
  assert.equal(utf16Res.status, 200);
  assert.ok(!utf16Res.json.file.binary);
  assert.ok(utf16Res.json.file.text.includes('Hello UTF-16'));
  assert.ok(utf16Res.json.file.text.includes('第二行测试'));

  // 2. Large (>2MB) log file streams paginated window without 413
  const bigRes = await rawReq(port, `/workspaces/${encWs}/files/read?path=large.log&offset=1001&limit=50`);
  assert.equal(bigRes.status, 200);
  assert.ok(!bigRes.json.file.binary);
  assert.equal(bigRes.json.file.eof, false);
  assert.equal(bigRes.json.file.lines, 50);
  assert.ok(bigRes.json.file.bytes > 2 * 1024 * 1024);
  assert.ok(bigRes.json.file.text.includes('line=1001'));
  assert.ok(bigRes.json.file.text.includes('line=1050'));

  // 3. Archive list & entry extraction
  const listRes = await rawReq(port, `/workspaces/${encWs}/files/archive/list?path=release.zip`);
  assert.equal(listRes.status, 200);
  assert.equal(listRes.json.archive.format, 'zip');
  assert.equal(listRes.json.archive.entries.length, 1);
  assert.equal(listRes.json.archive.entries[0].path, 'src/index.html');

  const entryRes = await rawReq(
    port,
    `/workspaces/${encWs}/files/archive/entry?path=release.zip&entry=${encodeURIComponent('src/index.html')}`,
  );
  assert.equal(entryRes.status, 200);
  assert.equal(entryRes.body.toString('utf8'), '<!doctype html><title>Demo</title><h1>Hi</h1>');

  // 4. Workspace root confinement on archive endpoints
  const escapeRes = await rawReq(
    port,
    `/workspaces/${encWs}/files/archive/list?path=${encodeURIComponent('../' + outsideDir.split('/').pop() + '/secret.zip')}`,
  );
  assert.equal(escapeRes.status, 403);

  // 5. Non-image chat attachment streaming fallback via verified session/page ref + ctx.attachments.readFileStream
  const attRes = await rawReq(port, `/attachments/att-zip-1?sessionId=s1`);
  assert.equal(attRes.status, 200);
  assert.equal(attRes.headers['content-type'], 'application/zip');
  assert.equal(Buffer.compare(attRes.body, archiveBytes), 0);
});

function buildPaxRecord(key, value) {
  const body = Buffer.from(` ${key}=${value}\n`, 'utf8');
  let len = body.length + 1;
  while (String(len).length + body.length !== len) {
    len = String(len).length + body.length;
  }
  return Buffer.concat([Buffer.from(String(len), 'ascii'), body]);
}

function buildTarHeader({ name, size, typeFlag = '0' }) {
  const hdr = Buffer.alloc(512, 0);
  Buffer.from(name, 'utf8').copy(hdr, 0, 0, 100);
  Buffer.from(typeFlag === '5' ? '0000755\0' : '0000644\0', 'ascii').copy(hdr, 100);
  Buffer.from('0000000\0', 'ascii').copy(hdr, 108);
  Buffer.from('0000000\0', 'ascii').copy(hdr, 116);
  Buffer.from(`${size.toString(8).padStart(11, '0')}\0`, 'ascii').copy(hdr, 124);
  Buffer.from(`${Math.floor(Date.now() / 1000).toString(8).padStart(11, '0')}\0`, 'ascii').copy(hdr, 136);
  hdr.fill(0x20, 148, 156);
  hdr[156] = typeFlag.charCodeAt(0);
  Buffer.from('ustar\0', 'ascii').copy(hdr, 257);
  Buffer.from('00', 'ascii').copy(hdr, 263);
  let sum = 0;
  for (let i = 0; i < 512; i++) sum += hdr[i];
  Buffer.from(`${sum.toString(8).padStart(6, '0')}\0 `, 'ascii').copy(hdr, 148);
  return hdr;
}

function padTarData(buf) {
  const rem = buf.length % 512;
  return rem === 0 ? buf : Buffer.concat([buf, Buffer.alloc(512 - rem, 0)]);
}

test('archive-inspector parses UTF-8 PAX headers (Chinese paths + size override) and skips effPadded blocks cleanly', async (t) => {
  const dir = mkdtempSync(join(tmpdir(), 'gbridge-tar-pax-'));
  t.after(() => rmSync(dir, { recursive: true, force: true }));

  const firstPayload = Buffer.from('A'.repeat(700) + '\n中文内容结束\n', 'utf8'); // > 512 bytes (2 blocks)
  const secondPayload = Buffer.from('第二份文件：验证 effPadded 块跳过无错位\n', 'utf8');
  const thirdPayload = Buffer.from('negative-pax-size-fallback-ok', 'utf8');

  // Entry 1: PAX header has UTF-8 Chinese path BEFORE size=firstPayload.length,
  // while the ustar header sets rawSize = 0 (forces effSize + effPadded skipping!).
  const pax1 = Buffer.concat([
    buildPaxRecord('path', '文档/中文目录/长文件名说明.md'),
    buildPaxRecord('size', String(firstPayload.length)),
  ]);
  // Entry 2: follows Entry 1 directly; only reachable if Entry 1 skipped effPadded (1024 bytes), not rawSize (0).
  const pax2 = buildPaxRecord('path', '文档/后续文件-正常解析.txt');
  // Entry 3: invalid negative PAX size must be ignored in favor of valid ustar rawSize.
  const pax3 = Buffer.concat([
    buildPaxRecord('path', '文档/非法大小回退.txt'),
    buildPaxRecord('size', '-999'),
  ]);

  const tarBuf = Buffer.concat([
    buildTarHeader({ name: 'PaxHeader/1', size: pax1.length, typeFlag: 'x' }),
    padTarData(pax1),
    buildTarHeader({ name: 'placeholder1', size: 0, typeFlag: '0' }),
    padTarData(firstPayload),

    buildTarHeader({ name: 'PaxHeader/2', size: pax2.length, typeFlag: 'x' }),
    padTarData(pax2),
    buildTarHeader({ name: 'placeholder2', size: secondPayload.length, typeFlag: '0' }),
    padTarData(secondPayload),

    buildTarHeader({ name: 'PaxHeader/3', size: pax3.length, typeFlag: 'x' }),
    padTarData(pax3),
    buildTarHeader({ name: 'placeholder3', size: thirdPayload.length, typeFlag: '0' }),
    padTarData(thirdPayload),

    Buffer.alloc(1024, 0),
  ]);

  const tarPath = join(dir, 'pax-utf8-size.tar');
  const tgzPath = join(dir, 'pax-utf8-size.tar.gz');
  writeFileSync(tarPath, tarBuf);
  writeFileSync(tgzPath, gzipSync(tarBuf));

  for (const archivePath of [tarPath, tgzPath]) {
    const listing = await listArchiveFile(archivePath);
    assert.deepEqual(
      listing.entries.map((e) => ({ path: e.path, size: e.size })),
      [
        { path: '文档/中文目录/长文件名说明.md', size: firstPayload.length },
        { path: '文档/后续文件-正常解析.txt', size: secondPayload.length },
        { path: '文档/非法大小回退.txt', size: thirdPayload.length },
      ],
    );

    const extracted1 = await readArchiveEntry(archivePath, '文档/中文目录/长文件名说明.md');
    assert.equal(Buffer.compare(extracted1.bytes, firstPayload), 0);

    const extracted2 = await readArchiveEntry(archivePath, '文档/后续文件-正常解析.txt');
    assert.equal(Buffer.compare(extracted2.bytes, secondPayload), 0);

    const extracted3 = await readArchiveEntry(archivePath, '文档/非法大小回退.txt');
    assert.equal(Buffer.compare(extracted3.bytes, thirdPayload), 0);
  }
});

function buildTarHeaderWithRawSize({ name, sizeBytes, typeFlag = '0' }) {
  const hdr = Buffer.alloc(512, 0);
  Buffer.from(name, 'utf8').copy(hdr, 0, 0, 100);
  Buffer.from(typeFlag === '5' ? '0000755\0' : '0000644\0', 'ascii').copy(hdr, 100);
  Buffer.from('0000000\0', 'ascii').copy(hdr, 108);
  Buffer.from('0000000\0', 'ascii').copy(hdr, 116);
  sizeBytes.copy(hdr, 124, 0, 12);
  Buffer.from(`${Math.floor(Date.now() / 1000).toString(8).padStart(11, '0')}\0`, 'ascii').copy(hdr, 136);
  hdr.fill(0x20, 148, 156);
  hdr[156] = typeFlag.charCodeAt(0);
  Buffer.from('ustar\0', 'ascii').copy(hdr, 257);
  Buffer.from('00', 'ascii').copy(hdr, 263);
  let sum = 0;
  for (let i = 0; i < 512; i++) sum += hdr[i];
  Buffer.from(`${sum.toString(8).padStart(6, '0')}\0 `, 'ascii').copy(hdr, 148);
  return hdr;
}

test('archive-inspector rejects negative and >53-bit GNU base-256 TAR header values while accepting valid positive base-256', async (t) => {
  const dir = mkdtempSync(join(tmpdir(), 'gbridge-tar-b256-'));
  t.after(() => rmSync(dir, { recursive: true, force: true }));

  // 1. Valid positive GNU base-256 size (0x80 prefix)
  const payload = Buffer.from('base256-ok-payload', 'utf8');
  const posSize = Buffer.alloc(12, 0);
  posSize[0] = 0x80;
  posSize.writeUInt32BE(payload.length, 8);
  const validPath = join(dir, 'pos-b256.tar');
  writeFileSync(validPath, Buffer.concat([
    buildTarHeaderWithRawSize({ name: 'ok.txt', sizeBytes: posSize, typeFlag: '0' }),
    padTarData(payload),
    Buffer.alloc(1024, 0),
  ]));
  const validList = await listArchiveFile(validPath);
  assert.equal(validList.entries.length, 1);
  assert.equal(validList.entries[0].size, payload.length);
  const validExtracted = await readArchiveEntry(validPath, 'ok.txt');
  assert.equal(validExtracted.bytes.toString('utf8'), 'base256-ok-payload');

  // 2. Negative GNU base-256 two's complement (0xFF prefix)
  const negSize = Buffer.alloc(12, 0xff);
  const negPath = join(dir, 'neg-b256.tar');
  writeFileSync(negPath, Buffer.concat([
    buildTarHeaderWithRawSize({ name: 'neg.txt', sizeBytes: negSize, typeFlag: '0' }),
    Buffer.alloc(1024, 0),
  ]));
  await assert.rejects(
    () => listArchiveFile(negPath),
    (err) => err && err.status === 422,
  );
  await assert.rejects(
    () => readArchiveEntry(negPath, 'neg.txt'),
    (err) => err && err.status === 422,
  );

  // 3. Overflow GNU base-256 (> Number.MAX_SAFE_INTEGER - 511)
  const hugeSize = Buffer.alloc(12, 0);
  hugeSize[0] = 0x80;
  hugeSize.writeBigUInt64BE(BigInt(Number.MAX_SAFE_INTEGER), 4);
  const hugePath = join(dir, 'huge-b256.tar');
  writeFileSync(hugePath, Buffer.concat([
    buildTarHeaderWithRawSize({ name: 'huge.txt', sizeBytes: hugeSize, typeFlag: '0' }),
    Buffer.alloc(1024, 0),
  ]));
  await assert.rejects(
    () => listArchiveFile(hugePath),
    (err) => err && err.status === 413,
  );
  await assert.rejects(
    () => readArchiveEntry(hugePath, 'huge.txt'),
    (err) => err && err.status === 413,
  );
});

test('archive-inspector extractTarEntry skips non-regular entries (dir, symlink, hardlink) instead of returning empty buffers', async (t) => {
  const dir = mkdtempSync(join(tmpdir(), 'gbridge-tar-regular-'));
  t.after(() => rmSync(dir, { recursive: true, force: true }));

  const realPayload = Buffer.from('real-regular-file-content', 'utf8');
  const tarBuf = Buffer.concat([
    buildTarHeader({ name: 'only-dir/', size: 0, typeFlag: '5' }),
    buildTarHeader({ name: 'only-symlink', size: 0, typeFlag: '2' }),
    buildTarHeader({ name: 'only-hardlink', size: 0, typeFlag: '1' }),
    // Same-name symlink before real regular file: extraction must skip symlink and read the real file
    buildTarHeader({ name: 'shadowed.txt', size: 0, typeFlag: '2' }),
    buildTarHeader({ name: 'shadowed.txt', size: realPayload.length, typeFlag: '0' }),
    padTarData(realPayload),
    Buffer.alloc(1024, 0),
  ]);
  const tarPath = join(dir, 'non-regular.tar');
  writeFileSync(tarPath, tarBuf);

  await assert.rejects(
    () => readArchiveEntry(tarPath, 'only-dir'),
    (err) => err && err.status === 404,
  );
  await assert.rejects(
    () => readArchiveEntry(tarPath, 'only-symlink'),
    (err) => err && err.status === 404,
  );
  await assert.rejects(
    () => readArchiveEntry(tarPath, 'only-hardlink'),
    (err) => err && err.status === 404,
  );

  const extracted = await readArchiveEntry(tarPath, 'shadowed.txt');
  assert.equal(extracted.bytes.toString('utf8'), 'real-regular-file-content');
  assert.equal(extracted.size, realPayload.length);
});

test('archive-inspector isolates global PAX headers (g) from per-entry PAX headers (x)', async (t) => {
  const dir = mkdtempSync(join(tmpdir(), 'gbridge-tar-gpax-'));
  t.after(() => rmSync(dir, { recursive: true, force: true }));

  const file1Payload = Buffer.from('plain-file-after-global-pax', 'utf8');
  const file2Payload = Buffer.from('pax-x-file-protected-from-global-pax', 'utf8');

  // Global PAX header ('g') with malicious path & size must NOT pollute subsequent entries
  const globalPax = Buffer.concat([
    buildPaxRecord('comment', 'git-archive-metadata'),
    buildPaxRecord('path', 'polluted/wrong.txt'),
    buildPaxRecord('size', '999999'),
  ]);
  // Per-entry PAX header ('x') followed by another global PAX ('g') before the file header
  const entryPax = Buffer.concat([
    buildPaxRecord('path', 'docs/per-entry.txt'),
    buildPaxRecord('size', String(file2Payload.length)),
  ]);
  const globalPax2 = Buffer.concat([
    buildPaxRecord('path', 'polluted/overwrite.txt'),
    buildPaxRecord('size', '0'),
  ]);

  const tarBuf = Buffer.concat([
    buildTarHeader({ name: 'pax_global_header', size: globalPax.length, typeFlag: 'g' }),
    padTarData(globalPax),
    buildTarHeader({ name: 'normal.txt', size: file1Payload.length, typeFlag: '0' }),
    padTarData(file1Payload),

    buildTarHeader({ name: 'PaxHeader/2', size: entryPax.length, typeFlag: 'x' }),
    padTarData(entryPax),
    buildTarHeader({ name: 'pax_global_header_2', size: globalPax2.length, typeFlag: 'g' }),
    padTarData(globalPax2),
    buildTarHeader({ name: 'placeholder', size: 0, typeFlag: '0' }),
    padTarData(file2Payload),

    Buffer.alloc(1024, 0),
  ]);

  const tarPath = join(dir, 'global-pax.tar');
  writeFileSync(tarPath, tarBuf);

  const listing = await listArchiveFile(tarPath);
  assert.deepEqual(
    listing.entries.map((e) => ({ path: e.path, size: e.size })),
    [
      { path: 'normal.txt', size: file1Payload.length },
      { path: 'docs/per-entry.txt', size: file2Payload.length },
    ],
  );

  const ext1 = await readArchiveEntry(tarPath, 'normal.txt');
  assert.equal(ext1.bytes.toString('utf8'), 'plain-file-after-global-pax');
  const ext2 = await readArchiveEntry(tarPath, 'docs/per-entry.txt');
  assert.equal(ext2.bytes.toString('utf8'), 'pax-x-file-protected-from-global-pax');
});

test('archive-inspector enforces ZIP central directory scan cap and rejects out-of-bounds localHeaderOffset', async (t) => {
  const dir = mkdtempSync(join(tmpdir(), 'gbridge-zip-bounds-'));
  t.after(() => rmSync(dir, { recursive: true, force: true }));

  // 1. ZIP with >50,000 central directory records triggers cap and sets truncated: true
  const totalRecords = 50_005;
  const nameBuf = Buffer.from('a.txt', 'utf8');
  const local = Buffer.alloc(30);
  local.writeUInt32LE(0x04034b50, 0);
  local.writeUInt16LE(20, 4);
  local.writeUInt16LE(nameBuf.length, 26);
  const localPart = Buffer.concat([local, nameBuf]);

  const cdTemplate = Buffer.alloc(46 + nameBuf.length);
  cdTemplate.writeUInt32LE(0x02014b50, 0);
  cdTemplate.writeUInt16LE(20, 4);
  cdTemplate.writeUInt16LE(20, 6);
  cdTemplate.writeUInt16LE(nameBuf.length, 28);
  cdTemplate.writeUInt32LE(0, 42);
  nameBuf.copy(cdTemplate, 46);

  const cdSize = cdTemplate.length * totalRecords;
  const manyZipBuf = Buffer.alloc(localPart.length + cdSize + 22);
  localPart.copy(manyZipBuf, 0);
  for (let i = 0; i < totalRecords; i++) {
    cdTemplate.copy(manyZipBuf, localPart.length + i * cdTemplate.length);
  }
  const eocdOff = localPart.length + cdSize;
  manyZipBuf.writeUInt32LE(0x06054b50, eocdOff);
  manyZipBuf.writeUInt16LE(totalRecords, eocdOff + 8);
  manyZipBuf.writeUInt16LE(totalRecords, eocdOff + 10);
  manyZipBuf.writeUInt32LE(cdSize, eocdOff + 12);
  manyZipBuf.writeUInt32LE(localPart.length, eocdOff + 16);

  const manyZipPath = join(dir, 'many-records.zip');
  writeFileSync(manyZipPath, manyZipBuf);

  const manyList = await listArchiveFile(manyZipPath, { maxEntries: 60_000 });
  assert.equal(manyList.format, 'zip');
  assert.equal(manyList.truncated, true);
  assert.equal(manyList.entries.length, 50_000);
  assert.equal(manyList.totalEntries, totalRecords);

  // 2. ZIP with out-of-bounds localHeaderOffset (localHeaderOffset + 30 > size)
  const oobZipBuf = buildZip([{ name: 'oob.txt', data: 'hello', deflate: false }]);
  // Find central directory header (PK\x01\x02) and patch localHeaderOffset (offset +42) to size - 10
  const cdSigIdx = oobZipBuf.indexOf(Buffer.from([0x50, 0x4b, 0x01, 0x02]));
  assert.ok(cdSigIdx >= 0);
  oobZipBuf.writeUInt32LE(oobZipBuf.length - 10, cdSigIdx + 42);

  const oobZipPath = join(dir, 'oob-local-header.zip');
  writeFileSync(oobZipPath, oobZipBuf);

  await assert.rejects(
    () => readArchiveEntry(oobZipPath, 'oob.txt'),
    (err) => err && err.status === 422,
  );
});

test('archive-inspector rejects symlink archives and non-regular files (directories & FIFOs) via single O_NOFOLLOW|O_NONBLOCK fd', async (t) => {
  const dir = mkdtempSync(join(tmpdir(), 'gbridge-arch-safe-fd-'));
  t.after(() => rmSync(dir, { recursive: true, force: true }));

  const realZip = join(dir, 'real.zip');
  writeFileSync(realZip, buildZip([{ name: 'hello.txt', data: 'safe-content', deflate: true }]));

  // 1. Symlink archive rejected with ELOOP / 403
  const symZip = join(dir, 'link.zip');
  symlinkSync(realZip, symZip);
  await assert.rejects(
    () => listArchiveFile(symZip),
    (err) => err && err.code === 'ELOOP' && err.status === 403,
  );
  await assert.rejects(
    () => readArchiveEntry(symZip, 'hello.txt'),
    (err) => err && err.code === 'ELOOP' && err.status === 403,
  );

  // 2. Directory rejected with EISDIR / 400
  const dirZip = join(dir, 'dir.zip');
  mkdirSync(dirZip);
  await assert.rejects(
    () => listArchiveFile(dirZip),
    (err) => err && err.status === 400 && (err.code === 'EISDIR' || err.code === 'ENOTREG'),
  );
  await assert.rejects(
    () => readArchiveEntry(dirZip, 'hello.txt'),
    (err) => err && err.status === 400 && (err.code === 'EISDIR' || err.code === 'ENOTREG'),
  );

  // 3. Unnamed .gz containing a TAR exercises single-fd stream reuse across readGzipPrefix + tar scan
  const unnamedTarGz = join(dir, 'unnamed-bundle.gz');
  const tarBuf = buildTar([{ name: 'nested/note.txt', data: 'single-fd-tar-gz-ok' }]);
  writeFileSync(unnamedTarGz, gzipSync(tarBuf));
  const unnamedList = await listArchiveFile(unnamedTarGz);
  assert.equal(unnamedList.format, 'tar.gz');
  assert.ok(unnamedList.entries.some((e) => e.path === 'nested/note.txt'));
  const unnamedEntry = await readArchiveEntry(unnamedTarGz, 'nested/note.txt');
  assert.equal(unnamedEntry.bytes.toString('utf8'), 'single-fd-tar-gz-ok');

  // 4. POSIX FIFO rejected immediately without blocking (O_NONBLOCK)
  if (process.platform !== 'win32') {
    const fifoZip = join(dir, 'trap.zip');
    let fifoCreated = false;
    try {
      execFileSync('mkfifo', [fifoZip], { stdio: 'ignore' });
      fifoCreated = true;
    } catch {
      fifoCreated = false;
    }
    if (fifoCreated) {
      const start = performance.now();
      await assert.rejects(
        () => listArchiveFile(fifoZip),
        (err) => err && err.code === 'ENOTREG' && err.status === 400,
      );
      await assert.rejects(
        () => readArchiveEntry(fifoZip, 'hello.txt'),
        (err) => err && err.code === 'ENOTREG' && err.status === 400,
      );
      assert.ok(performance.now() - start < 1000, 'FIFO rejection must not block');
    }
  }
});

test('workspace archive endpoints map symlink (403), directory/FIFO (400), and missing file (404) safely', async (t) => {
  const wsDir = mkdtempSync(join(tmpdir(), 'gbridge-ws-arch-sec-'));
  const outsideDir = mkdtempSync(join(tmpdir(), 'gbridge-ws-arch-out-'));
  t.after(() => {
    rmSync(wsDir, { recursive: true, force: true });
    rmSync(outsideDir, { recursive: true, force: true });
  });

  const zipBytes = buildZip([{ name: 'a.txt', data: 'payload', deflate: false }]);
  writeFileSync(join(wsDir, 'ok.zip'), zipBytes);
  writeFileSync(join(outsideDir, 'outside.zip'), zipBytes);
  symlinkSync(join(wsDir, 'ok.zip'), join(wsDir, 'sym-in.zip'));
  symlinkSync(join(outsideDir, 'outside.zip'), join(wsDir, 'sym-out.zip'));
  mkdirSync(join(wsDir, 'folder.zip'));

  let hasFifo = false;
  if (process.platform !== 'win32') {
    try {
      execFileSync('mkfifo', [join(wsDir, 'pipe.zip')], { stdio: 'ignore' });
      hasFifo = true;
    } catch {
      hasFifo = false;
    }
  }

  const gw = {
    claimsEndpoint: () => false,
    collectSrcClaims: () => [],
    operatorPeer: () => ({ id: 'op' }),
    async dispatchRpc() {
      return { ok: false, error: { code: 'unsupported', message: 'unsupported' } };
    },
  };
  const ctx = {
    get: (k) => ({
      typertGateway: gw,
      typert: { local: { list: () => [] } },
      connection: { admit: () => ({ peer: { id: 'op' } }) },
      webServer: { host: '127.0.0.1', port: 3080 },
      workspaceRegistry: {
        list: () => [{ id: 'ws-sec', path: wsDir, title: 'Sec WS', sessionIds: ['s-sec'] }],
      },
    })[k],
    logger: { warn: () => {} },
  };

  const core = createGbridgeCore(ctx, { bootId: 'boot-arch-sec-test' });
  const server = createServer((req, res) => core.handleHttp(req, res, { mode: 'webServer' }));
  await new Promise((r) => server.listen(0, '127.0.0.1', r));
  const { port } = server.address();
  t.after(() => { core.dispose(); server.closeAllConnections?.(); server.close(); });

  for (const symName of ['sym-in.zip', 'sym-out.zip']) {
    const listSym = await rawReq(port, `/workspaces/ws-sec/files/archive/list?path=${symName}`);
    assert.equal(listSym.status, 403);
    assert.equal(listSym.json?.error?.code, 'gbridge/symlink_not_allowed');

    const entrySym = await rawReq(port, `/workspaces/ws-sec/files/archive/entry?path=${symName}&entry=a.txt`);
    assert.equal(entrySym.status, 403);
    assert.equal(entrySym.json?.error?.code, 'gbridge/symlink_not_allowed');
  }

  const listDir = await rawReq(port, '/workspaces/ws-sec/files/archive/list?path=folder.zip');
  assert.equal(listDir.status, 400);
  assert.equal(listDir.json?.error?.code, 'gbridge/not_a_regular_file');

  const entryDir = await rawReq(port, '/workspaces/ws-sec/files/archive/entry?path=folder.zip&entry=a.txt');
  assert.equal(entryDir.status, 400);
  assert.equal(entryDir.json?.error?.code, 'gbridge/not_a_regular_file');

  const listMissing = await rawReq(port, '/workspaces/ws-sec/files/archive/list?path=missing.zip');
  assert.equal(listMissing.status, 404);
  assert.equal(listMissing.json?.error?.code, 'gbridge/file_not_found');

  const entryMissing = await rawReq(port, '/workspaces/ws-sec/files/archive/entry?path=missing.zip&entry=a.txt');
  assert.equal(entryMissing.status, 404);
  assert.equal(entryMissing.json?.error?.code, 'gbridge/file_not_found');

  if (hasFifo) {
    const listFifo = await rawReq(port, '/workspaces/ws-sec/files/archive/list?path=pipe.zip');
    assert.equal(listFifo.status, 400);
    assert.equal(listFifo.json?.error?.code, 'gbridge/not_a_regular_file');

    const entryFifo = await rawReq(port, '/workspaces/ws-sec/files/archive/entry?path=pipe.zip&entry=a.txt');
    assert.equal(entryFifo.status, 400);
    assert.equal(entryFifo.json?.error?.code, 'gbridge/not_a_regular_file');
  }
});
