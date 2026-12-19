import test from 'node:test';
import assert from 'node:assert/strict';
import {
  existsSync,
  lstatSync,
  mkdirSync,
  mkdtempSync,
  readFileSync,
  readlinkSync,
  realpathSync,
  rmSync,
  symlinkSync,
  writeFileSync,
} from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { Readable } from 'node:stream';
import { createGbridgeCore } from '../lib/index.js';
import { assertContainedWorkspaceLeafPath } from '../lib/domains/workspace.js';

function makeMockRes() {
  return {
    statusCode: 200,
    headers: {},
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
      this.bodyText += typeof chunk === 'string' ? chunk : Buffer.from(chunk).toString('utf8');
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

function makeWorkspaceTestHarness(t) {
  const root = mkdtempSync(join(tmpdir(), 'gb-mutate-sec-r30-'));
  const dshHome = mkdtempSync(join(tmpdir(), 'gb-mutate-home-r30-'));
  t.after(() => {
    rmSync(root, { recursive: true, force: true });
    rmSync(dshHome, { recursive: true, force: true });
  });
  const rawWsDir = join(root, 'ws');
  mkdirSync(rawWsDir, { recursive: true });
  const wsDir = realpathSync(rawWsDir);

  const ownerPeer = { principal: { kind: 'owner' } };
  const ctx = {
    get(key) {
      if (key === 'workspaceRegistry') {
        return {
          list: () => [{ id: 'ws-r30', path: wsDir, title: 'R30Ws', sessionIds: [] }],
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
  const core = createGbridgeCore(ctx, { dshHome, token: 'test-tok' });
  return { root: realpathSync(root), wsDir, core };
}

function lstatExists(p) {
  try {
    lstatSync(p);
    return true;
  } catch (err) {
    if (err?.code === 'ENOENT') return false;
    throw err;
  }
}

test('R30-A2: blocks case-variant and nested .git mutations across PUT content and POST mutate', async (t) => {
  const { wsDir, core } = makeWorkspaceTestHarness(t);
  mkdirSync(join(wsDir, '.git', 'hooks'), { recursive: true });
  writeFileSync(join(wsDir, '.git', 'config'), '[core]\n\trepositoryformatversion = 0\n');
  mkdirSync(join(wsDir, 'sub', '.git'), { recursive: true });
  writeFileSync(join(wsDir, 'sub', '.git', 'config'), '[core]\n\tbare = false\n');
  writeFileSync(join(wsDir, 'normal.txt'), 'hello\n');

  const forbiddenPaths = [
    '.GIT/config',
    '.Git/hooks/pre-commit',
    '.gIt',
    'sub/.git/config',
    'sub/.GIT/hooks/pre-commit',
  ];

  for (const target of forbiddenPaths) {
    const putRes = await invokeCoreHttp(core, 'PUT', '/workspaces/ws-r30/files/content', {
      body: { path: target, content: 'pwned' },
    });
    assert.equal(putRes.statusCode, 403, `PUT ${target} should be 403, got ${putRes.statusCode}: ${putRes.bodyText}`);
    assert.equal(putRes.json().error?.code, 'gbridge/protected_path');

    const createRes = await invokeCoreHttp(core, 'POST', '/workspaces/ws-r30/files/mutate', {
      body: { action: 'create', path: target, content: 'pwned', overwrite: true },
    });
    assert.equal(createRes.statusCode, 403, `create ${target} should be 403`);
    assert.equal(createRes.json().error?.code, 'gbridge/protected_path');

    const delRes = await invokeCoreHttp(core, 'POST', '/workspaces/ws-r30/files/mutate', {
      body: { action: 'delete', path: target },
    });
    assert.equal(delRes.statusCode, 403, `delete ${target} should be 403`);
    assert.equal(delRes.json().error?.code, 'gbridge/protected_path');

    const renDestRes = await invokeCoreHttp(core, 'POST', '/workspaces/ws-r30/files/mutate', {
      body: { action: 'rename', path: 'normal.txt', newPath: target, overwrite: true },
    });
    assert.equal(renDestRes.statusCode, 403, `rename->${target} should be 403`);
    assert.equal(renDestRes.json().error?.code, 'gbridge/protected_path');
  }

  // Ensure original .git files were not modified or deleted.
  assert.match(readFileSync(join(wsDir, '.git', 'config'), 'utf8'), /repositoryformatversion/);
  assert.match(readFileSync(join(wsDir, 'sub', '.git', 'config'), 'utf8'), /bare = false/);

  // Non-.git dotfiles such as .gitignore remain permitted.
  const gitignoreRes = await invokeCoreHttp(core, 'PUT', '/workspaces/ws-r30/files/content', {
    body: { path: '.gitignore', content: 'node_modules/\n' },
  });
  assert.equal(gitignoreRes.statusCode, 200);
  assert.equal(readFileSync(join(wsDir, '.gitignore'), 'utf8'), 'node_modules/\n');
});

test('R30-A2: delete and rename on symlinks operate on the symlink entry itself without harming real targets', async (t) => {
  const { root, wsDir, core } = makeWorkspaceTestHarness(t);

  // Real directory and file inside workspace
  const realDir = join(wsDir, 'important-dir');
  mkdirSync(realDir, { recursive: true });
  writeFileSync(join(realDir, 'keep.txt'), 'precious-dir-data');
  const realFile = join(wsDir, 'important.txt');
  writeFileSync(realFile, 'precious-file-data');

  // Symlinks to directory and file
  const dirLinkToDelete = join(wsDir, 'dir-link-del');
  const dirLinkToRename = join(wsDir, 'dir-link-ren');
  const fileLinkToDelete = join(wsDir, 'file-link-del');
  const fileLinkToRename = join(wsDir, 'file-link-ren');
  symlinkSync('important-dir', dirLinkToDelete);
  symlinkSync('important-dir', dirLinkToRename);
  symlinkSync('important.txt', fileLinkToDelete);
  symlinkSync('important.txt', fileLinkToRename);

  // 1. Delete symlink to directory -> only symlink removed, realDir & keep.txt intact
  const delDirLinkRes = await invokeCoreHttp(core, 'POST', '/workspaces/ws-r30/files/mutate', {
    body: { action: 'delete', path: 'dir-link-del', recursive: true },
  });
  assert.equal(delDirLinkRes.statusCode, 200);
  assert.equal(delDirLinkRes.json().deleted, true);
  assert.equal(lstatExists(dirLinkToDelete), false);
  assert.equal(existsSync(realDir), true);
  assert.equal(readFileSync(join(realDir, 'keep.txt'), 'utf8'), 'precious-dir-data');

  // 2. Delete symlink to file -> only symlink removed, realFile intact
  const delFileLinkRes = await invokeCoreHttp(core, 'POST', '/workspaces/ws-r30/files/mutate', {
    body: { action: 'delete', path: 'file-link-del' },
  });
  assert.equal(delFileLinkRes.statusCode, 200);
  assert.equal(delFileLinkRes.json().deleted, true);
  assert.equal(lstatExists(fileLinkToDelete), false);
  assert.equal(readFileSync(realFile, 'utf8'), 'precious-file-data');

  // 3. Rename symlink to directory -> only symlink renamed, realDir stays in place
  const renDirLinkRes = await invokeCoreHttp(core, 'POST', '/workspaces/ws-r30/files/mutate', {
    body: { action: 'rename', path: 'dir-link-ren', newPath: 'moved/dir-link-after' },
  });
  assert.equal(renDirLinkRes.statusCode, 200);
  assert.equal(renDirLinkRes.json().renamed, true);
  assert.equal(lstatExists(dirLinkToRename), false);
  const movedDirLink = join(wsDir, 'moved', 'dir-link-after');
  assert.equal(lstatSync(movedDirLink).isSymbolicLink(), true);
  assert.equal(readlinkSync(movedDirLink), 'important-dir');
  assert.equal(existsSync(realDir), true);
  assert.equal(readFileSync(join(realDir, 'keep.txt'), 'utf8'), 'precious-dir-data');

  // 4. Rename symlink to file -> only symlink renamed, realFile stays in place
  const renFileLinkRes = await invokeCoreHttp(core, 'POST', '/workspaces/ws-r30/files/mutate', {
    body: { action: 'rename', path: 'file-link-ren', newPath: 'file-link-after' },
  });
  assert.equal(renFileLinkRes.statusCode, 200);
  assert.equal(renFileLinkRes.json().renamed, true);
  assert.equal(lstatExists(fileLinkToRename), false);
  const movedFileLink = join(wsDir, 'file-link-after');
  assert.equal(lstatSync(movedFileLink).isSymbolicLink(), true);
  assert.equal(readlinkSync(movedFileLink), 'important.txt');
  assert.equal(readFileSync(realFile, 'utf8'), 'precious-file-data');

  // 5. Escaping parent symlink must still be blocked for delete/rename
  const outsideDir = join(root, 'outside');
  mkdirSync(outsideDir, { recursive: true });
  const outsideVictim = join(outsideDir, 'victim.txt');
  writeFileSync(outsideVictim, 'do-not-touch');
  symlinkSync(outsideDir, join(wsDir, 'escape-parent'));

  const escapeDelRes = await invokeCoreHttp(core, 'POST', '/workspaces/ws-r30/files/mutate', {
    body: { action: 'delete', path: 'escape-parent/victim.txt' },
  });
  assert.equal(escapeDelRes.statusCode, 403);
  assert.equal(escapeDelRes.json().error?.code, 'gbridge/path_outside_workspace');
  assert.equal(readFileSync(outsideVictim, 'utf8'), 'do-not-touch');

  assert.throws(
    () => assertContainedWorkspaceLeafPath(wsDir, 'escape-parent/victim.txt'),
    (err) => err?.code === 'gbridge/path_outside_workspace',
  );
});

test('R30-A2: supports deleting and renaming dangling symlinks via lstat', async (t) => {
  const { wsDir, core } = makeWorkspaceTestHarness(t);

  const danglingDel = join(wsDir, 'dangling-del');
  const danglingRen = join(wsDir, 'dangling-ren');
  const danglingDestExisting = join(wsDir, 'dangling-existing');
  symlinkSync('./does-not-exist-1', danglingDel);
  symlinkSync('./does-not-exist-2', danglingRen);
  symlinkSync('./does-not-exist-3', danglingDestExisting);

  // Confirm existsSync is false while lstat succeeds
  assert.equal(existsSync(danglingDel), false);
  assert.equal(lstatSync(danglingDel).isSymbolicLink(), true);

  // Delete dangling symlink succeeds
  const delRes = await invokeCoreHttp(core, 'POST', '/workspaces/ws-r30/files/mutate', {
    body: { action: 'delete', path: 'dangling-del' },
  });
  assert.equal(delRes.statusCode, 200);
  assert.equal(delRes.json().deleted, true);
  assert.equal(lstatExists(danglingDel), false);

  // Rename onto existing dangling symlink without overwrite returns 409
  const conflictRes = await invokeCoreHttp(core, 'POST', '/workspaces/ws-r30/files/mutate', {
    body: { action: 'rename', path: 'dangling-ren', newPath: 'dangling-existing' },
  });
  assert.equal(conflictRes.statusCode, 409);
  assert.equal(conflictRes.json().error?.code, 'gbridge/file_exists');

  // Rename dangling symlink succeeds
  const renRes = await invokeCoreHttp(core, 'POST', '/workspaces/ws-r30/files/mutate', {
    body: { action: 'rename', path: 'dangling-ren', newPath: 'dangling-renamed' },
  });
  assert.equal(renRes.statusCode, 200);
  assert.equal(renRes.json().renamed, true);
  assert.equal(lstatExists(danglingRen), false);
  const renamedPath = join(wsDir, 'dangling-renamed');
  assert.equal(lstatSync(renamedPath).isSymbolicLink(), true);
  assert.equal(readlinkSync(renamedPath), './does-not-exist-2');
});

test('R30-A2: rename rejects identical source/dest and renaming a directory into its own subpath with 400 without leftover dirs', async (t) => {
  const { wsDir, core } = makeWorkspaceTestHarness(t);

  const srcDir = join(wsDir, 'folder');
  mkdirSync(srcDir, { recursive: true });
  writeFileSync(join(srcDir, 'a.txt'), 'content');

  // 1. Identical source and destination
  const sameRes = await invokeCoreHttp(core, 'POST', '/workspaces/ws-r30/files/mutate', {
    body: { action: 'rename', path: 'folder/a.txt', newPath: 'folder/a.txt' },
  });
  assert.equal(sameRes.statusCode, 400);
  assert.equal(sameRes.json().error?.code, 'gbridge/validation_error');

  // 2. Normalized identical source and destination
  const normSameRes = await invokeCoreHttp(core, 'POST', '/workspaces/ws-r30/files/mutate', {
    body: { action: 'rename', path: 'folder/a.txt', newPath: 'folder/./a.txt' },
  });
  assert.equal(normSameRes.statusCode, 400);
  assert.equal(normSameRes.json().error?.code, 'gbridge/validation_error');

  // 3. Directory renamed into a nested subpath of itself -> 400 and no empty intermediate dir created
  const intoSelfNestedRes = await invokeCoreHttp(core, 'POST', '/workspaces/ws-r30/files/mutate', {
    body: { action: 'rename', path: 'folder', newPath: 'folder/nested/moved' },
  });
  assert.equal(intoSelfNestedRes.statusCode, 400);
  assert.equal(intoSelfNestedRes.json().error?.code, 'gbridge/validation_error');
  assert.equal(existsSync(join(srcDir, 'nested')), false, 'must not leave behind empty intermediate directory');

  // 4. Directory renamed directly into a child of itself -> 400
  const intoSelfDirectRes = await invokeCoreHttp(core, 'POST', '/workspaces/ws-r30/files/mutate', {
    body: { action: 'rename', path: 'folder', newPath: 'folder/child' },
  });
  assert.equal(intoSelfDirectRes.statusCode, 400);
  assert.equal(intoSelfDirectRes.json().error?.code, 'gbridge/validation_error');

  // 5. Sibling prefix sharing name characters (folder -> folder2/moved) still succeeds
  const siblingPrefixRes = await invokeCoreHttp(core, 'POST', '/workspaces/ws-r30/files/mutate', {
    body: { action: 'rename', path: 'folder', newPath: 'folder2/moved' },
  });
  assert.equal(siblingPrefixRes.statusCode, 200);
  assert.equal(siblingPrefixRes.json().renamed, true);
  assert.equal(readFileSync(join(wsDir, 'folder2', 'moved', 'a.txt'), 'utf8'), 'content');
});
