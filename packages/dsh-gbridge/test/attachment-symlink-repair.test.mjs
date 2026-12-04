import test from 'node:test';
import assert from 'node:assert/strict';
import { createHash } from 'node:crypto';
import {
  existsSync,
  lstatSync,
  mkdirSync,
  mkdtempSync,
  readFileSync,
  readlinkSync,
  rmSync,
  symlinkSync,
  writeFileSync,
} from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { Readable } from 'node:stream';

import {
  registerChatAndInteractionsDomain,
  repairAllBrokenAttachmentSymlinks,
  repairBrokenAttachmentSymlinksForDigest,
} from '../lib/domains/chat.js';
import { GbridgeError } from '../lib/http-util.js';

function createMiniRouter() {
  const routes = [];
  return {
    get(pattern, handler) { routes.push({ method: 'GET', pattern, handler }); },
    post(pattern, handler) { routes.push({ method: 'POST', pattern, handler }); },
    put(pattern, handler) { routes.push({ method: 'PUT', pattern, handler }); },
    patch(pattern, handler) { routes.push({ method: 'PATCH', pattern, handler }); },
    delete(pattern, handler) { routes.push({ method: 'DELETE', pattern, handler }); },
    find(method, pattern) {
      return routes.find((r) => r.method === method && r.pattern === pattern);
    },
  };
}

function createFakeRes() {
  return {
    statusCode: 0,
    headers: {},
    body: null,
    writeHead(status, headers = {}) {
      this.statusCode = status;
      this.headers = headers;
    },
    end(payload) {
      this.body = payload;
    },
  };
}

test('repairBrokenAttachmentSymlinksForDigest converts legacy guest-absolute /root symlinks to relative symlinks', () => {
  const dshHome = mkdtempSync(join(tmpdir(), 'gb-att-repair-'));
  try {
    const payload = Buffer.from('PK\x03\x04xiaomajiang-preset-export-zip-bytes');
    const sha256 = createHash('sha256').update(payload).digest('hex');
    const shard = sha256.slice(0, 2);
    const attRoot = join(dshHome, 'attachments', 'v1');
    const objDir = join(attRoot, 'file-objects', shard);
    const filesDir = join(attRoot, 'files', shard, sha256);
    mkdirSync(objDir, { recursive: true });
    mkdirSync(filesDir, { recursive: true });

    const realFile = join(filesDir, 'xiaomajiang-preset-export.zip');
    writeFileSync(realFile, payload);

    // Simulate legacy unpatched tawcroot bind-mount link_fallback_v1 guest-absolute symlink
    const objPath = join(objDir, sha256);
    symlinkSync(`/root/.dsh/attachments/v1/files/${shard}/${sha256}/xiaomajiang-preset-export.zip`, objPath);

    // Before repair: symlink exists via lstat, but fails to open because `/root` does not exist on host
    assert.equal(lstatSync(objPath).isSymbolicLink(), true);

    const count = repairBrokenAttachmentSymlinksForDigest(dshHome, sha256);
    assert.equal(count, 1);

    // After repair: relative symlink resolves cleanly to the exact original payload
    assert.equal(lstatSync(objPath).isSymbolicLink(), true);
    assert.equal(
      readlinkSync(objPath),
      `../../files/${shard}/${sha256}/xiaomajiang-preset-export.zip`,
    );
    assert.deepEqual(readFileSync(objPath), payload);

    // Idempotent second pass
    assert.equal(repairBrokenAttachmentSymlinksForDigest(dshHome, sha256), 0);
  } finally {
    rmSync(dshHome, { recursive: true, force: true });
  }
});

test('repairAllBrokenAttachmentSymlinks heals valid guest links and unlinks dangling ones', () => {
  const dshHome = mkdtempSync(join(tmpdir(), 'gb-att-repair-all-'));
  try {
    const attRoot = join(dshHome, 'attachments', 'v1');
    const shard = 'aa';
    const goodHash = 'a'.repeat(64);
    const deadHash = 'b'.repeat(64);
    mkdirSync(join(attRoot, 'file-objects', shard), { recursive: true });
    mkdirSync(join(attRoot, 'file-objects', 'bb'), { recursive: true });
    mkdirSync(join(attRoot, 'files', shard, goodHash), { recursive: true });

    const goodTarget = join(attRoot, 'files', shard, goodHash, 'sample.zip');
    writeFileSync(goodTarget, Buffer.from('good-data'));
    const goodLink = join(attRoot, 'file-objects', shard, goodHash);
    symlinkSync(`/root/.dsh/attachments/v1/files/${shard}/${goodHash}/sample.zip`, goodLink);

    const deadLink = join(attRoot, 'file-objects', 'bb', deadHash);
    symlinkSync(`/root/.dsh/attachments/v1/files/bb/${deadHash}/missing.zip`, deadLink);

    const repaired = repairAllBrokenAttachmentSymlinks(dshHome);
    assert.equal(repaired, 2);
    assert.equal(readlinkSync(goodLink), `../../files/${shard}/${goodHash}/sample.zip`);
    assert.equal(readFileSync(goodLink, 'utf8'), 'good-data');
    assert.equal(existsSync(deadLink), false);

    // Second pass is a clean no-op
    assert.equal(repairAllBrokenAttachmentSymlinks(dshHome), 0);
  } finally {
    rmSync(dshHome, { recursive: true, force: true });
  }
});

test('POST /uploads automatically repairs broken guest symlink and retries once on ATTACHMENT_WRITE_FAILED', async () => {
  const dshHome = mkdtempSync(join(tmpdir(), 'gb-upload-retry-'));
  const prevDshHome = process.env.DSH_HOME;
  process.env.DSH_HOME = dshHome;
  try {
    const payload = Buffer.from('duplicate-upload-zip-content');
    const sha256 = createHash('sha256').update(payload).digest('hex');
    const shard = sha256.slice(0, 2);
    const attRoot = join(dshHome, 'attachments', 'v1');
    mkdirSync(join(attRoot, 'file-objects', shard), { recursive: true });
    mkdirSync(join(attRoot, 'files', shard, sha256), { recursive: true });
    writeFileSync(join(attRoot, 'files', shard, sha256, 'xiaomajiang-preset-export.zip'), payload);
    const objPath = join(attRoot, 'file-objects', shard, sha256);
    symlinkSync(`/root/.dsh/attachments/v1/files/${shard}/${sha256}/xiaomajiang-preset-export.zip`, objPath);

    let uploadCalls = 0;
    const router = createMiniRouter();
    registerChatAndInteractionsDomain(router, {
      ctx: { logger: { warn() {} } },
      gateway: {
        async call(endpoint, args) {
          assert.equal(endpoint, 'fileUploads/upload');
          uploadCalls++;
          // First attempt observes broken symlink and throws exact upstream error
          if (uploadCalls === 1) {
            throw new GbridgeError(400, 'gbridge/upstream_error', 'Unable to persist attachment.', {
              endpoint: 'fileUploads/upload',
              upstreamCode: 'session/attachment-invalid',
              upstreamDetails: { reason: 'ATTACHMENT_WRITE_FAILED' },
            });
          }
          // Second attempt after auto-repair must see a readable relative symlink
          assert.deepEqual(readFileSync(objPath), payload);
          return {
            receiptId: 'rcpt-repaired-1',
            file: {
              attachmentId: `sha256:${sha256}`,
              name: args.request.name,
              bytes: payload.length,
            },
          };
        },
      },
      hub: {},
      normalizer: {},
    });

    const route = router.find('POST', '/uploads');
    assert.ok(route);
    const req = Readable.from([payload]);
    req.headers = { 'content-type': 'application/zip' };
    const res = createFakeRes();

    await route.handler(req, res, {
      searchParams: new URLSearchParams({
        sessionId: 'sess-1',
        filename: 'xiaomajiang-preset-export.zip',
      }),
      peer: '127.0.0.1',
    });

    assert.equal(uploadCalls, 2);
    assert.equal(res.statusCode, 200);
    const parsed = JSON.parse(res.body.toString('utf8'));
    assert.equal(parsed.receiptId, 'rcpt-repaired-1');
  } finally {
    if (prevDshHome === undefined) delete process.env.DSH_HOME;
    else process.env.DSH_HOME = prevDshHome;
    rmSync(dshHome, { recursive: true, force: true });
  }
});
