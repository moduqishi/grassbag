import test from 'node:test';
import assert from 'node:assert/strict';
import { mkdirSync, mkdtempSync, realpathSync, rmSync, symlinkSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { Readable } from 'node:stream';
import { createGbridgeCore } from '../lib/index.js';
import { resolveContainedRpcPath } from '../lib/domains/workspace.js';

function makeMockRes() {
  const chunks = [];
  return {
    statusCode: 200,
    headers: {},
    bodyText: '',
    bodyBuf: Buffer.alloc(0),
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
      chunks.push(buf);
      this.bodyBuf = Buffer.concat(chunks);
      this.bodyText = this.bodyBuf.toString('utf8');
      this.writableEnded = true;
    },
    json() {
      return JSON.parse(this.bodyText || '{}');
    },
  };
}

async function invokeCoreHttp(core, method, path, { body, token = 'test-tok' } = {}) {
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

function makeTestCore({ dshHome, workspaces = [], endpoints = [] }) {
  const calls = [];
  const ownerPeer = { principal: { kind: 'owner' } };
  const ctx = {
    get(key) {
      if (key === 'workspaceRegistry') {
        return {
          list: () => workspaces,
          archivedSessionIds: [],
          pinnedSessionIds: [],
        };
      }
      if (key === 'typertGateway') {
        return {
          claimsEndpoint: (ep) => endpoints.includes(ep),
          collectSrcClaims: () => [...endpoints],
          operatorPeer: () => ownerPeer,
          async dispatchRpc(ep, payload) {
            calls.push({ ep, args: payload?.args });
            if (ep === 'workspaceFiles/list') {
              return { ok: true, value: [{ name: 'ok.txt', path: payload?.args?.path, kind: 'file' }] };
            }
            if (ep === 'workspaceFiles/read') {
              return { ok: true, value: { path: payload?.args?.path, content: 'hello' } };
            }
            if (ep === 'workspaceFiles/readBytes') {
              return { ok: true, value: { data: Buffer.from('BIN', 'utf8'), mimeType: 'application/octet-stream' } };
            }
            if (ep === 'officeKit/render' || ep === 'officeToPdf/render') {
              return { ok: true, value: Buffer.from('%PDF-1.7\n%mock', 'utf8') };
            }
            return { ok: true, value: { ok: true } };
          },
        };
      }
      if (key === 'connection') {
        return { browserPeer: ownerPeer };
      }
      return undefined;
    },
  };
  const core = createGbridgeCore(ctx, { dshHome, token: 'test-tok' });
  return { core, calls };
}

function setupWorkspaceFixture(t) {
  const root = mkdtempSync(join(tmpdir(), 'gb-rpc-confine-'));
  const dshHome = mkdtempSync(join(tmpdir(), 'gb-rpc-confine-home-'));
  t.after(() => {
    rmSync(root, { recursive: true, force: true });
    rmSync(dshHome, { recursive: true, force: true });
  });

  const wsDir = realpathSync(mkdirSync(join(root, 'ws-a'), { recursive: true }) || join(root, 'ws-a'));
  const outsideDir = realpathSync(mkdirSync(join(root, 'outside'), { recursive: true }) || join(root, 'outside'));
  mkdirSync(join(wsDir, 'docs'), { recursive: true });
  mkdirSync(join(wsDir, 'src'), { recursive: true });
  const docFile = join(wsDir, 'docs', 'report.docx');
  const textFile = join(wsDir, 'src', 'hello.txt');
  const outsideFile = join(outsideDir, 'secret.txt');
  const outsideDoc = join(outsideDir, 'secret.docx');
  writeFileSync(docFile, 'mock-docx');
  writeFileSync(textFile, 'hello world');
  writeFileSync(outsideFile, 'top-secret');
  writeFileSync(outsideDoc, 'secret-docx');

  // Escaping symlinks (file, directory, dangling) + safe internal symlink
  symlinkSync(outsideFile, join(wsDir, 'escape-file.txt'));
  symlinkSync(outsideDoc, join(wsDir, 'escape-doc.docx'));
  symlinkSync(outsideDir, join(wsDir, 'escape-dir'));
  symlinkSync(join(outsideDir, 'nonexistent.txt'), join(wsDir, 'dangling-escape.txt'));
  symlinkSync(docFile, join(wsDir, 'internal-doc-link.docx'));
  symlinkSync(textFile, join(wsDir, 'internal-txt-link.txt'));
  symlinkSync(join(wsDir, 'src'), join(wsDir, 'internal-dir-link'));

  return { root, dshHome, wsDir, outsideDir, docFile, textFile, outsideFile, outsideDoc };
}

test('resolveContainedRpcPath enforces NUL, traversal, fail-closed virtual root, and symlink confinement', (t) => {
  const { wsDir, docFile, outsideFile } = setupWorkspaceFixture(t);

  // NUL bytes rejected in both physical and virtual workspaces
  for (const dirPath of [wsDir, '', null]) {
    for (const bad of ['\0', 'docs/a\0b.txt', 'a\0']) {
      assert.throws(
        () => resolveContainedRpcPath(dirPath, bad, { allowEmptyDot: true }),
        (err) => err?.status === 400 && err?.code === 'gbridge/validation_error',
      );
    }
  }

  // Empty path handling
  assert.equal(resolveContainedRpcPath(wsDir, '', { allowEmptyDot: true }), '.');
  assert.equal(resolveContainedRpcPath('', '   ', { allowEmptyDot: true }), '.');
  assert.throws(
    () => resolveContainedRpcPath(wsDir, '   ', { allowEmptyDot: false }),
    (err) => err?.status === 400 && err?.code === 'gbridge/validation_error',
  );
  assert.throws(
    () => resolveContainedRpcPath('', '', { allowEmptyDot: false }),
    (err) => err?.status === 400 && err?.code === 'gbridge/validation_error',
  );

  // Traversal segments, absolute paths, Windows drives, UNC, and ~ rejected when dirPath is empty
  const virtualForbidden = [
    '..',
    '../secret.txt',
    'docs/../../secret.txt',
    'docs\\..\\..\\secret.txt',
    '/etc/passwd',
    '//etc/passwd',
    'C:\\Windows\\win.ini',
    'C:/Windows/win.ini',
    'C:secret.txt',
    '\\\\server\\share\\secret.docx',
    '\\Windows\\win.ini',
    '~',
    '~/.ssh/id_rsa',
    '~\\secret.txt',
    '~root/.bashrc',
  ];
  for (const bad of virtualForbidden) {
    assert.throws(
      () => resolveContainedRpcPath('', bad, { allowEmptyDot: false }),
      (err) => err?.status === 403 && err?.code === 'gbridge/path_outside_workspace',
      `expected virtual workspace to reject ${JSON.stringify(bad)}`,
    );
  }

  // Valid relative paths normalized to POSIX when dirPath is empty
  assert.equal(resolveContainedRpcPath('', './docs//report.docx'), 'docs/report.docx');
  assert.equal(resolveContainedRpcPath('', 'docs\\nested\\a.txt'), 'docs/nested/a.txt');
  assert.equal(resolveContainedRpcPath('', '.'), '.');

  // Physical workspace rejects traversal, outside abs, escaping symlinks, ~, drive/UNC (POSIX)
  const physicalForbidden = [
    '../outside/secret.txt',
    'docs/../../outside/secret.txt',
    'docs\\..\\..\\outside\\secret.txt',
    outsideFile,
    '/etc/passwd',
    'escape-file.txt',
    'escape-dir',
    'escape-dir/secret.txt',
    'dangling-escape.txt',
    '~',
    '~/.ssh/id_rsa',
    '~root/.bashrc',
    ...(process.platform !== 'win32' ? ['C:\\Windows\\win.ini', 'C:secret.txt', '\\\\server\\share\\secret.txt', '\\etc\\passwd'] : []),
  ];
  for (const bad of physicalForbidden) {
    assert.throws(
      () => resolveContainedRpcPath(wsDir, bad, { allowEmptyDot: false }),
      (err) => err?.status === 403 && err?.code === 'gbridge/path_outside_workspace',
      `expected physical workspace to reject ${JSON.stringify(bad)}`,
    );
  }

  // Physical workspace normalizes valid relative, absolute, and internal symlink paths to POSIX relative
  assert.equal(resolveContainedRpcPath(wsDir, 'docs/report.docx'), 'docs/report.docx');
  assert.equal(resolveContainedRpcPath(wsDir, './docs//report.docx'), 'docs/report.docx');
  assert.equal(resolveContainedRpcPath(wsDir, docFile), 'docs/report.docx');
  assert.equal(resolveContainedRpcPath(wsDir, 'internal-doc-link.docx'), 'docs/report.docx');
  assert.equal(resolveContainedRpcPath(wsDir, wsDir, { allowEmptyDot: true }), '.');
});

test('GET /workspaces/:id/files/tree blocks RPC escapes on physical & virtual workspaces and normalizes valid paths', async (t) => {
  const { dshHome, wsDir, outsideDir } = setupWorkspaceFixture(t);
  const { core, calls } = makeTestCore({
    dshHome,
    workspaces: [
      { id: 'ws-a', path: wsDir, title: 'Workspace A', sessionIds: ['sess-a'] },
      { id: 'ws-virtual', path: '', title: 'Virtual WS', sessionIds: ['sess-v'] },
    ],
    endpoints: ['workspaceFiles/list'],
  });
  t.after(() => core.dispose?.());

  const forbiddenCases = [
    { ws: 'ws-a', path: '../outside', status: 403, code: 'gbridge/path_outside_workspace' },
    { ws: 'ws-a', path: 'src/../../outside', status: 403, code: 'gbridge/path_outside_workspace' },
    { ws: 'ws-a', path: outsideDir, status: 403, code: 'gbridge/path_outside_workspace' },
    { ws: 'ws-a', path: '/etc', status: 403, code: 'gbridge/path_outside_workspace' },
    { ws: 'ws-a', path: 'escape-dir', status: 403, code: 'gbridge/path_outside_workspace' },
    { ws: 'ws-a', path: 'dangling-escape.txt', status: 403, code: 'gbridge/path_outside_workspace' },
    { ws: 'ws-a', path: '~/.ssh', status: 403, code: 'gbridge/path_outside_workspace' },
    { ws: 'ws-a', path: 'src\0evil', status: 400, code: 'gbridge/validation_error' },
    { ws: 'ws-virtual', path: '../outside', status: 403, code: 'gbridge/path_outside_workspace' },
    { ws: 'ws-virtual', path: '/etc', status: 403, code: 'gbridge/path_outside_workspace' },
    { ws: 'ws-virtual', path: 'C:\\Windows', status: 403, code: 'gbridge/path_outside_workspace' },
    { ws: 'ws-virtual', path: '\\\\server\\share', status: 403, code: 'gbridge/path_outside_workspace' },
    { ws: 'ws-virtual', path: '~/.ssh', status: 403, code: 'gbridge/path_outside_workspace' },
    { ws: 'ws-virtual', path: 'docs\0evil', status: 400, code: 'gbridge/validation_error' },
    { ws: 'unregistered-sess-1', path: '/etc', status: 403, code: 'gbridge/path_outside_workspace' },
    { ws: 'unregistered-sess-1', path: '../secret', status: 403, code: 'gbridge/path_outside_workspace' },
  ];

  for (const tc of forbiddenCases) {
    const res = await invokeCoreHttp(core, 'GET', `/workspaces/${tc.ws}/files/tree?path=${encodeURIComponent(tc.path)}`);
    assert.equal(res.statusCode, tc.status, `files/tree ${tc.ws} path=${JSON.stringify(tc.path)}`);
    assert.equal(res.json().error.code, tc.code);
  }
  assert.equal(calls.length, 0, 'workspaceFiles/list RPC must never be invoked for blocked paths');

  // Valid requests normalize paths before forwarding to workspaceFiles/list
  const okRoot = await invokeCoreHttp(core, 'GET', '/workspaces/ws-a/files/tree');
  assert.equal(okRoot.statusCode, 200);
  assert.equal(calls.at(-1).ep, 'workspaceFiles/list');
  assert.equal(calls.at(-1).args.path, '.');

  const okAbs = await invokeCoreHttp(core, 'GET', `/workspaces/ws-a/files/tree?path=${encodeURIComponent(join(wsDir, 'src'))}`);
  assert.equal(okAbs.statusCode, 200);
  assert.equal(calls.at(-1).args.path, 'src');

  const okInternalLink = await invokeCoreHttp(core, 'GET', '/workspaces/ws-a/files/tree?path=internal-dir-link');
  assert.equal(okInternalLink.statusCode, 200);
  assert.equal(calls.at(-1).args.path, 'src');

  const okVirtual = await invokeCoreHttp(core, 'GET', '/workspaces/ws-virtual/files/tree?path=./docs/');
  assert.equal(okVirtual.statusCode, 200);
  assert.equal(calls.at(-1).args.path, 'docs');
});

test('GET /workspaces/:id/files/read blocks RPC escapes (text & binary) and normalizes valid paths', async (t) => {
  const { dshHome, wsDir, textFile, outsideFile } = setupWorkspaceFixture(t);
  const { core, calls } = makeTestCore({
    dshHome,
    workspaces: [
      { id: 'ws-a', path: wsDir, title: 'Workspace A', sessionIds: ['sess-a'] },
      { id: 'ws-virtual', path: '', title: 'Virtual WS', sessionIds: ['sess-v'] },
    ],
    endpoints: ['workspaceFiles/read', 'workspaceFiles/readBytes'],
  });
  t.after(() => core.dispose?.());

  const forbiddenCases = [
    { ws: 'ws-a', path: '../outside/secret.txt', binary: false, status: 403, code: 'gbridge/path_outside_workspace' },
    { ws: 'ws-a', path: 'src/../../outside/secret.txt', binary: true, status: 403, code: 'gbridge/path_outside_workspace' },
    { ws: 'ws-a', path: outsideFile, binary: false, status: 403, code: 'gbridge/path_outside_workspace' },
    { ws: 'ws-a', path: '/etc/passwd', binary: false, status: 403, code: 'gbridge/path_outside_workspace' },
    { ws: 'ws-a', path: 'escape-file.txt', binary: false, status: 403, code: 'gbridge/path_outside_workspace' },
    { ws: 'ws-a', path: 'escape-file.txt', binary: true, status: 403, code: 'gbridge/path_outside_workspace' },
    { ws: 'ws-a', path: 'escape-dir/secret.txt', binary: false, status: 403, code: 'gbridge/path_outside_workspace' },
    { ws: 'ws-a', path: 'dangling-escape.txt', binary: false, status: 403, code: 'gbridge/path_outside_workspace' },
    { ws: 'ws-a', path: '~/.ssh/id_rsa', binary: false, status: 403, code: 'gbridge/path_outside_workspace' },
    { ws: 'ws-a', path: 'src/hello.txt\0.png', binary: false, status: 400, code: 'gbridge/validation_error' },
    { ws: 'ws-virtual', path: '../outside/secret.txt', binary: false, status: 403, code: 'gbridge/path_outside_workspace' },
    { ws: 'ws-virtual', path: '/etc/passwd', binary: false, status: 403, code: 'gbridge/path_outside_workspace' },
    { ws: 'ws-virtual', path: 'C:\\Windows\\win.ini', binary: true, status: 403, code: 'gbridge/path_outside_workspace' },
    { ws: 'ws-virtual', path: '\\\\server\\share\\secret.txt', binary: false, status: 403, code: 'gbridge/path_outside_workspace' },
    { ws: 'ws-virtual', path: '~/.ssh/id_rsa', binary: false, status: 403, code: 'gbridge/path_outside_workspace' },
    { ws: 'ws-virtual', path: 'a\0b.txt', binary: false, status: 400, code: 'gbridge/validation_error' },
  ];

  for (const tc of forbiddenCases) {
    const qs = `path=${encodeURIComponent(tc.path)}${tc.binary ? '&binary=true' : ''}`;
    const res = await invokeCoreHttp(core, 'GET', `/workspaces/${tc.ws}/files/read?${qs}`);
    assert.equal(res.statusCode, tc.status, `files/read ${tc.ws} path=${JSON.stringify(tc.path)}`);
    assert.equal(res.json().error.code, tc.code);
  }
  assert.equal(calls.length, 0, 'workspaceFiles/read(Bytes) RPC must never be invoked for blocked paths');

  // Valid text & binary reads forward normalized POSIX relative path
  const okAbs = await invokeCoreHttp(core, 'GET', `/workspaces/ws-a/files/read?path=${encodeURIComponent(textFile)}`);
  assert.equal(okAbs.statusCode, 200);
  assert.equal(calls.at(-1).ep, 'workspaceFiles/read');
  assert.equal(calls.at(-1).args.path, 'src/hello.txt');

  const okBinLink = await invokeCoreHttp(core, 'GET', '/workspaces/ws-a/files/read?path=internal-txt-link.txt&binary=true');
  assert.equal(okBinLink.statusCode, 200);
  assert.equal(calls.at(-1).ep, 'workspaceFiles/readBytes');
  assert.equal(calls.at(-1).args.path, 'src/hello.txt');

  const okVirtual = await invokeCoreHttp(core, 'GET', '/workspaces/ws-virtual/files/read?path=./docs//a.txt');
  assert.equal(okVirtual.statusCode, 200);
  assert.equal(calls.at(-1).ep, 'workspaceFiles/read');
  assert.equal(calls.at(-1).args.path, 'docs/a.txt');
});

test('POST /workspaces/:id/files/office-preview blocks virtual/physical escapes and writes normalized paths to renderPayload', async (t) => {
  const { dshHome, wsDir, docFile, outsideDoc } = setupWorkspaceFixture(t);
  const { core, calls } = makeTestCore({
    dshHome,
    workspaces: [
      { id: 'ws-a', path: wsDir, title: 'Workspace A', sessionIds: ['sess-a'] },
      { id: 'ws-virtual', path: '', title: 'Virtual WS', sessionIds: ['sess-v'] },
    ],
    endpoints: ['officeKit/render'],
  });
  t.after(() => core.dispose?.());

  const forbiddenCases = [
    { ws: 'ws-a', body: { path: '../outside/secret.docx' }, status: 403, code: 'gbridge/path_outside_workspace' },
    { ws: 'ws-a', body: { filePath: outsideDoc }, status: 403, code: 'gbridge/path_outside_workspace' },
    { ws: 'ws-a', body: { path: 'escape-doc.docx' }, status: 403, code: 'gbridge/path_outside_workspace' },
    { ws: 'ws-a', body: { filePath: 'escape-dir/secret.docx' }, status: 403, code: 'gbridge/path_outside_workspace' },
    { ws: 'ws-a', body: { path: '~/.ssh/id_rsa' }, status: 403, code: 'gbridge/path_outside_workspace' },
    { ws: 'ws-a', body: { path: 'docs/report.docx\0.pdf' }, status: 400, code: 'gbridge/validation_error' },
    { ws: 'ws-virtual', body: { path: '/etc/passwd' }, status: 403, code: 'gbridge/path_outside_workspace' },
    { ws: 'ws-virtual', body: { filePath: 'C:\\Windows\\win.ini' }, status: 403, code: 'gbridge/path_outside_workspace' },
    { ws: 'ws-virtual', body: { path: '\\\\server\\share\\secret.docx' }, status: 403, code: 'gbridge/path_outside_workspace' },
    { ws: 'ws-virtual', body: { filePath: '~/.ssh/id_rsa' }, status: 403, code: 'gbridge/path_outside_workspace' },
    { ws: 'ws-virtual', body: { path: 'docs/a\0.docx' }, status: 400, code: 'gbridge/validation_error' },
  ];

  for (const tc of forbiddenCases) {
    const res = await invokeCoreHttp(core, 'POST', `/workspaces/${tc.ws}/files/office-preview`, { body: tc.body });
    assert.equal(res.statusCode, tc.status, `office-preview ${tc.ws} body=${JSON.stringify(tc.body)}`);
    assert.equal(res.json().error.code, tc.code);
  }
  assert.equal(calls.length, 0, 'officeKit/render RPC must never be invoked for blocked paths');

  // Absolute in-workspace path & internal symlink are normalized to POSIX relative in renderPayload
  const okRes = await invokeCoreHttp(core, 'POST', '/workspaces/ws-a/files/office-preview', {
    body: {
      path: docFile,
      filePath: 'internal-doc-link.docx',
      format: 'pdf',
    },
  });
  assert.equal(okRes.statusCode, 200);
  assert.equal(calls.length, 1);
  assert.equal(calls[0].ep, 'officeKit/render');
  assert.equal(calls[0].args.path, 'docs/report.docx');
  assert.equal(calls[0].args.filePath, 'docs/report.docx');

  // Virtual workspace valid relative path is normalized
  const okVirtual = await invokeCoreHttp(core, 'POST', '/workspaces/ws-virtual/files/office-preview', {
    body: {
      path: './docs\\report.docx',
    },
  });
  assert.equal(okVirtual.statusCode, 200);
  assert.equal(calls.at(-1).args.path, 'docs/report.docx');
});
