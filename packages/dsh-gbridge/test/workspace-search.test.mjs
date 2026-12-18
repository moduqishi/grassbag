import test from 'node:test';
import assert from 'node:assert/strict';
import { createServer, request as httpRequest } from 'node:http';
import { chmodSync, mkdirSync, mkdtempSync, rmSync, symlinkSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { tmpdir } from 'node:os';

import {
  HARD_MAX_RESULTS,
  searchWorkspaceContent,
} from '../lib/workspace-search.js';
import { createGbridgeCore, PREFIX } from '../lib/index.js';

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

function createFixtureWorkspace(t) {
  const outerDir = mkdtempSync(join(tmpdir(), 'gbridge-ws-search-'));
  t.after(() => rmSync(outerDir, { recursive: true, force: true }));

  const wsDir = join(outerDir, 'workspace');
  const outsideDir = join(outerDir, 'outside-secret');
  mkdirSync(wsDir, { recursive: true });
  mkdirSync(outsideDir, { recursive: true });

  writeFileSync(join(outsideDir, 'secret.txt'), 'TOP_SECRET_NEEDLE_OUTSIDE\nAlphaToken outside\n', 'utf8');

  // Regular source files
  mkdirSync(join(wsDir, 'src', 'nested'), { recursive: true });
  mkdirSync(join(wsDir, 'lib'), { recursive: true });
  writeFileSync(
    join(wsDir, 'src', 'app.js'),
    [
      'export function greet() {',
      '  const msg = "AlphaToken and alphatoken";',
      '  const cjk = "你好 GrassBag 搜索 AlphaToken 命中";',
      '  return msg + cjk;',
      '}',
    ].join('\n'),
    'utf8',
  );
  writeFileSync(
    join(wsDir, 'src', 'app.test.js'),
    'test("AlphaToken in test", () => { /* RegexTarget_42 */ });\n',
    'utf8',
  );
  writeFileSync(
    join(wsDir, 'src', 'nested', 'deep.ts'),
    'export const code = "RegexTarget_99";\nexport const label = "AlphaToken";\n',
    'utf8',
  );
  writeFileSync(
    join(wsDir, 'lib', 'client.dart'),
    'class SearchClient {\n  final String token = "AlphaToken";\n}\n',
    'utf8',
  );

  // Ignored directories: .git, node_modules, build, .dart_tool, .gradle
  for (const ignored of ['.git', 'node_modules', 'build', '.dart_tool', '.gradle']) {
    mkdirSync(join(wsDir, ignored, 'sub'), { recursive: true });
    writeFileSync(
      join(wsDir, ignored, 'sub', 'ignored.js'),
      `const hidden = "AlphaToken IN_${ignored.toUpperCase()}";\n`,
      'utf8',
    );
  }

  // Binary files: known extension & NUL byte inside text-like extension
  writeFileSync(join(wsDir, 'logo.png'), Buffer.from([0x89, 0x50, 0x4e, 0x47, ...Buffer.from('AlphaToken')]));
  writeFileSync(
    join(wsDir, 'src', 'binary-payload.txt'),
    Buffer.concat([Buffer.from('header\0AlphaToken\0footer', 'utf8')]),
  );

  // Symlinks pointing outside workspace
  symlinkSync(outsideDir, join(wsDir, 'escape-dir-link'));
  symlinkSync(join(outsideDir, 'secret.txt'), join(wsDir, 'src', 'escape-file-link.txt'));
  symlinkSync(join(outsideDir, 'does-not-exist.txt'), join(wsDir, 'dangling-escape-link'));

  return { outerDir, wsDir, outsideDir };
}

test('node engine: literal search, case sensitivity, regex, invalid regex 400, zero-length regex safety', async (t) => {
  const { wsDir } = createFixtureWorkspace(t);

  // Case-insensitive literal search (default)
  const ciRes = await searchWorkspaceContent(wsDir, {
    q: 'AlphaToken',
    engine: 'node',
  });
  assert.equal(ciRes.ok, true);
  assert.equal(ciRes.engine, 'node');
  assert.equal(ciRes.query, 'AlphaToken');
  assert.equal(ciRes.truncated, false);
  assert.equal(ciRes.totalMatches, ciRes.matches.length);
  // Matches: src/app.js (lines 2, 3), src/app.test.js (line 1), src/nested/deep.ts (line 2), lib/client.dart (line 2)
  assert.equal(ciRes.matches.length, 5);

  const appLine2 = ciRes.matches.find((m) => m.path === 'src/app.js' && m.line === 2);
  assert.ok(appLine2);
  assert.equal(appLine2.submatches.length, 2);
  assert.equal(appLine2.submatches[0].match, 'AlphaToken');
  assert.equal(appLine2.submatches[1].match, 'alphatoken');
  assert.equal(appLine2.column, appLine2.submatches[0].start + 1);
  assert.equal(
    appLine2.text.slice(appLine2.submatches[0].start, appLine2.submatches[0].end),
    'AlphaToken',
  );

  // Case-sensitive literal search
  const csRes = await searchWorkspaceContent(wsDir, {
    q: 'alphatoken',
    caseSensitive: '1',
    engine: 'node',
  });
  assert.equal(csRes.matches.length, 1);
  assert.equal(csRes.matches[0].path, 'src/app.js');
  assert.equal(csRes.matches[0].line, 2);
  assert.equal(csRes.matches[0].submatches.length, 1);
  assert.equal(csRes.matches[0].submatches[0].match, 'alphatoken');

  // Regex search
  const reRes = await searchWorkspaceContent(wsDir, {
    q: 'RegexTarget_\\d+',
    regex: '1',
    caseSensitive: '1',
    engine: 'node',
  });
  assert.equal(reRes.matches.length, 2);
  assert.deepEqual(
    reRes.matches.map((m) => m.path).sort(),
    ['src/app.test.js', 'src/nested/deep.ts'],
  );

  // Invalid regex -> 400 gbridge/invalid_regex
  await assert.rejects(
    () => searchWorkspaceContent(wsDir, { q: '([unclosed', regex: '1', engine: 'node' }),
    (err) => err?.status === 400 && err?.code === 'gbridge/invalid_regex',
  );

  // Zero-length regex must not hang and must respect maxResults
  const zeroLenRes = await searchWorkspaceContent(wsDir, {
    q: '^',
    regex: '1',
    maxResults: 3,
    engine: 'node',
  });
  assert.equal(zeroLenRes.matches.length, 3);
  assert.equal(zeroLenRes.truncated, true);
});

test('node engine: ignores .git/node_modules/build/.dart_tool/.gradle, skips binary files, blocks symlink escapes', async (t) => {
  const { wsDir } = createFixtureWorkspace(t);

  // Ignored dirs & binaries never appear
  const res = await searchWorkspaceContent(wsDir, {
    q: 'AlphaToken',
    engine: 'node',
  });
  const paths = res.matches.map((m) => m.path);
  for (const forbidden of ['.git', 'node_modules', 'build', '.dart_tool', '.gradle', 'logo.png', 'binary-payload.txt', 'escape-file-link', 'escape-dir-link']) {
    assert.ok(!paths.some((p) => p.includes(forbidden)), `unexpected match from ${forbidden}: ${paths.join(', ')}`);
  }

  // Symlink inside workspace pointing outside is never searched
  const secretRes = await searchWorkspaceContent(wsDir, {
    q: 'TOP_SECRET_NEEDLE_OUTSIDE',
    engine: 'node',
  });
  assert.equal(secretRes.matches.length, 0);

  // Explicit traversal path rejected with 403
  await assert.rejects(
    () => searchWorkspaceContent(wsDir, { q: 'secret', path: '../outside-secret', engine: 'node' }),
    (err) => err?.status === 403 && err?.code === 'gbridge/path_outside_workspace',
  );

  // Explicit symlink directory escaping workspace rejected with 403
  await assert.rejects(
    () => searchWorkspaceContent(wsDir, { q: 'secret', path: 'escape-dir-link', engine: 'node' }),
    (err) => err?.status === 403 && err?.code === 'gbridge/path_outside_workspace',
  );

  // Explicit dangling symlink escaping workspace rejected with 403
  await assert.rejects(
    () => searchWorkspaceContent(wsDir, { q: 'secret', path: 'dangling-escape-link', engine: 'node' }),
    (err) => err?.status === 403 && err?.code === 'gbridge/path_outside_workspace',
  );

  // Non-existent inside path -> 404
  await assert.rejects(
    () => searchWorkspaceContent(wsDir, { q: 'AlphaToken', path: 'src/missing-dir', engine: 'node' }),
    (err) => err?.status === 404 && err?.code === 'gbridge/file_not_found',
  );
});

test('node engine: glob filtering, subdirectory scope, long-line windowing, truncation & file-size caps', async (t) => {
  const { wsDir } = createFixtureWorkspace(t);

  // Positive extension glob
  const dartOnly = await searchWorkspaceContent(wsDir, {
    q: 'AlphaToken',
    glob: '*.dart',
    engine: 'node',
  });
  assert.deepEqual(dartOnly.matches.map((m) => m.path), ['lib/client.dart']);

  // Brace glob + negation glob
  const srcNoTest = await searchWorkspaceContent(wsDir, {
    q: 'AlphaToken',
    glob: ['*.{js,ts}', '!*.test.js'],
    engine: 'node',
  });
  assert.deepEqual(
    [...new Set(srcNoTest.matches.map((m) => m.path))].sort(),
    ['src/app.js', 'src/nested/deep.ts'],
  );

  // Path glob with **
  const nestedGlob = await searchWorkspaceContent(wsDir, {
    q: 'AlphaToken',
    glob: 'src/**/*.ts',
    engine: 'node',
  });
  assert.deepEqual(nestedGlob.matches.map((m) => m.path), ['src/nested/deep.ts']);

  // Invalid traversal / absolute globs rejected with 400
  for (const badGlob of ['../secret/*.txt', '/etc/passwd', '~/secret', 'src/../../bad']) {
    await assert.rejects(
      () => searchWorkspaceContent(wsDir, { q: 'AlphaToken', glob: badGlob, engine: 'node' }),
      (err) => err?.status === 400 && err?.code === 'gbridge/invalid_glob',
      `expected 400 for bad glob: ${badGlob}`,
    );
  }

  // Subdirectory scope
  const subScope = await searchWorkspaceContent(wsDir, {
    q: 'AlphaToken',
    path: 'src/nested',
    engine: 'node',
  });
  assert.deepEqual(subScope.matches.map((m) => m.path), ['src/nested/deep.ts']);

  // Single-file scope
  const fileScope = await searchWorkspaceContent(wsDir, {
    q: 'AlphaToken',
    path: 'lib/client.dart',
    engine: 'node',
  });
  assert.deepEqual(fileScope.matches.map((m) => m.path), ['lib/client.dart']);

  // Long line windowing keeps text compact & column accurate
  const longLine = `${'x'.repeat(500)}LONG_LINE_TARGET${'y'.repeat(500)}`;
  writeFileSync(join(wsDir, 'src', 'minified.js'), `${longLine}\n`, 'utf8');
  const longRes = await searchWorkspaceContent(wsDir, {
    q: 'LONG_LINE_TARGET',
    maxLineLength: 120,
    engine: 'node',
  });
  assert.equal(longRes.matches.length, 1);
  assert.equal(longRes.matches[0].column, 501);
  assert.ok(longRes.matches[0].text.length <= 122);
  assert.ok(longRes.matches[0].text.includes('LONG_LINE_TARGET'));
  const sm = longRes.matches[0].submatches[0];
  assert.equal(longRes.matches[0].text.slice(sm.start, sm.end), 'LONG_LINE_TARGET');

  // Truncation when matching lines exceed maxResults & hard max clamp
  const manyLines = Array.from({ length: 350 }, (_, i) => `const item_${i} = "MANY_HIT";`).join('\n');
  writeFileSync(join(wsDir, 'src', 'many.js'), manyLines, 'utf8');

  const cappedSmall = await searchWorkspaceContent(wsDir, {
    q: 'MANY_HIT',
    maxResults: 5,
    engine: 'node',
  });
  assert.equal(cappedSmall.matches.length, 5);
  assert.equal(cappedSmall.totalMatches, 5);
  assert.equal(cappedSmall.truncated, true);

  const cappedHard = await searchWorkspaceContent(wsDir, {
    q: 'MANY_HIT',
    maxResults: 9999,
    engine: 'node',
  });
  assert.equal(cappedHard.matches.length, HARD_MAX_RESULTS);
  assert.equal(cappedHard.truncated, true);

  // Oversized file skipped when larger than maxFileBytes
  writeFileSync(join(wsDir, 'src', 'oversized.txt'), `${'z'.repeat(8000)}OVERSIZED_NEEDLE`, 'utf8');
  const oversizedRes = await searchWorkspaceContent(wsDir, {
    q: 'OVERSIZED_NEEDLE',
    maxFileBytes: 2048,
    engine: 'node',
  });
  assert.equal(oversizedRes.matches.length, 0);
});

test('rg engine: safe argv passing (-- termination), UTF-8 CJK offsets, early truncation, timeout, and ENOENT fallback', async (t) => {
  const { outerDir, wsDir } = createFixtureWorkspace(t);

  // 1. Mock `rg` script capturing argv & emitting genuine ripgrep --json NDJSON (including CJK byte offsets)
  const argvLogPath = join(outerDir, 'rg-argv.json');
  const mockRgPath = join(outerDir, 'mock-rg.mjs');
  writeFileSync(
    mockRgPath,
    `#!${process.execPath}
import { writeFileSync } from 'node:fs';
const args = process.argv.slice(2);
writeFileSync(${JSON.stringify(argvLogPath)}, JSON.stringify(args), 'utf8');

const line1 = '前缀中文 --evil-flag 后缀\\n';
const startBytes = Buffer.byteLength('前缀中文 ', 'utf8');
const endBytes = startBytes + Buffer.byteLength('--evil-flag', 'utf8');
const emit = (obj) => process.stdout.write(JSON.stringify(obj) + '\\n');
emit({
  type: 'match',
  data: {
    path: { text: './src/app.js' },
    lines: { text: line1 },
    line_number: 7,
    submatches: [{ match: { text: '--evil-flag' }, start: startBytes, end: endBytes }],
  },
});
for (let i = 0; i < 10; i++) {
  emit({
    type: 'match',
    data: {
      path: { text: 'src/extra.js' },
      lines: { text: 'const x = "--evil-flag";\\n' },
      line_number: i + 1,
      submatches: [{ match: { text: '--evil-flag' }, start: 11, end: 22 }],
    },
  });
}
`,
    'utf8',
  );
  chmodSync(mockRgPath, 0o755);

  const rgRes = await searchWorkspaceContent(wsDir, {
    q: '--evil-flag',
    glob: '*.js',
    maxResults: 3,
    rgPath: mockRgPath,
  });
  assert.equal(rgRes.ok, true);
  assert.equal(rgRes.engine, 'rg');
  assert.equal(rgRes.truncated, true);
  assert.equal(rgRes.matches.length, 3);
  assert.equal(rgRes.matches[0].path, 'src/app.js');
  assert.equal(rgRes.matches[0].line, 7);
  // '前缀中文 ' is 5 UTF-16 chars (13 UTF-8 bytes) -> column must be 6!
  assert.equal(rgRes.matches[0].column, 6);
  const cjkSub = rgRes.matches[0].submatches[0];
  assert.equal(rgRes.matches[0].text.slice(cjkSub.start, cjkSub.end), '--evil-flag');

  const capturedArgs = JSON.parse((await import('node:fs')).readFileSync(argvLogPath, 'utf8'));
  assert.ok(capturedArgs.includes('--json'));
  assert.ok(capturedArgs.includes('--no-config'));
  assert.ok(capturedArgs.includes('--no-follow'));
  assert.ok(capturedArgs.includes('--fixed-strings'));
  assert.ok(capturedArgs.includes('--glob=!node_modules/**'));
  assert.ok(capturedArgs.includes('--glob=*.js'));
  const sepIdx = capturedArgs.indexOf('--');
  assert.ok(sepIdx > 0, 'must terminate option parsing with --');
  assert.equal(capturedArgs[sepIdx + 1], '--evil-flag');
  assert.equal(capturedArgs[sepIdx + 2], '.');

  // 2. Slow mock `rg` triggers timeout and returns truncated: true cleanly
  const slowRgPath = join(outerDir, 'slow-rg.mjs');
  writeFileSync(
    slowRgPath,
    `#!${process.execPath}
setTimeout(() => process.exit(0), 10000);
`,
    'utf8',
  );
  chmodSync(slowRgPath, 0o755);

  const timedRes = await searchWorkspaceContent(wsDir, {
    q: 'AlphaToken',
    rgPath: slowRgPath,
    timeoutMs: 120,
  });
  assert.equal(timedRes.engine, 'rg');
  assert.equal(timedRes.truncated, true);

  // 3. Non-existent `rg` binary gracefully falls back to pure Node engine
  const fallbackRes = await searchWorkspaceContent(wsDir, {
    q: 'AlphaToken',
    rgPath: join(outerDir, 'definitely-missing-rg-bin'),
  });
  assert.equal(fallbackRes.ok, true);
  assert.equal(fallbackRes.engine, 'node');
  assert.equal(fallbackRes.matches.length, 5);
});

test('HTTP route GET /gbridge/v1/workspaces/:id/files/search end-to-end & capabilities advertisement', async (t) => {
  const { wsDir } = createFixtureWorkspace(t);

  const gw = {
    listEndpoints: () => ['workspaceFiles/list'],
    has: (ep) => ep === 'workspaceFiles/list',
    call: async () => ({ ok: false, error: { code: 'unsupported', message: 'mock' } }),
  };

  const ctx = {
    get: (k) => ({
      typertGateway: gw,
      typert: { local: { list: () => [] } },
      connection: { admit: () => ({ peer: { id: 'op' } }) },
      webServer: { host: '127.0.0.1', port: 3080 },
      workspaceRegistry: {
        list: () => [{ id: 'ws-search-1', path: wsDir, title: 'Search WS', sessionIds: ['s1'] }],
      },
    })[k],
    logger: { warn: () => {} },
  };

  const core = createGbridgeCore(ctx, { bootId: 'boot-search-test' });
  const server = createServer((req, res) => core.handleHttp(req, res, { mode: 'webServer' }));
  await new Promise((r) => server.listen(0, '127.0.0.1', r));
  const { port } = server.address();
  t.after(() => { core.dispose(); server.closeAllConnections?.(); server.close(); });

  // Capabilities advertises files.features includes 'search'
  const capRes = await rawReq(port, '/capabilities');
  assert.equal(capRes.status, 200);
  assert.ok(capRes.json.domains.files.features.includes('search'));

  // Successful search
  const okRes = await rawReq(
    port,
    '/workspaces/ws-search-1/files/search?q=AlphaToken&glob=*.dart&caseSensitive=1',
  );
  assert.equal(okRes.status, 200);
  assert.equal(okRes.json.v, 1);
  assert.equal(okRes.json.ok, true);
  assert.equal(okRes.json.query, 'AlphaToken');
  assert.ok(['rg', 'node'].includes(okRes.json.engine));
  assert.equal(okRes.json.truncated, false);
  assert.equal(typeof okRes.json.durationMs, 'number');
  assert.equal(okRes.json.totalMatches, 1);
  assert.equal(okRes.json.matches[0].path, 'lib/client.dart');
  assert.equal(okRes.json.matches[0].line, 2);

  // Regex search via HTTP
  const reRes = await rawReq(
    port,
    `/workspaces/ws-search-1/files/search?q=${encodeURIComponent('RegexTarget_\\d+')}&regex=1&path=src/nested`,
  );
  assert.equal(reRes.status, 200);
  assert.equal(reRes.json.totalMatches, 1);
  assert.equal(reRes.json.matches[0].path, 'src/nested/deep.ts');

  // Missing q -> 400
  const missingQ = await rawReq(port, '/workspaces/ws-search-1/files/search');
  assert.equal(missingQ.status, 400);
  assert.equal(missingQ.json.error.code, 'gbridge/validation_error');

  // Invalid regex -> 400
  const badRegex = await rawReq(
    port,
    `/workspaces/ws-search-1/files/search?q=${encodeURIComponent('[unclosed')}&regex=1`,
  );
  assert.equal(badRegex.status, 400);
  assert.equal(badRegex.json.error.code, 'gbridge/invalid_regex');

  // Invalid glob -> 400
  const badGlob = await rawReq(
    port,
    `/workspaces/ws-search-1/files/search?q=AlphaToken&glob=${encodeURIComponent('../outside/*')}`,
  );
  assert.equal(badGlob.status, 400);
  assert.equal(badGlob.json.error.code, 'gbridge/invalid_glob');

  // Path traversal -> 403
  const traversal = await rawReq(
    port,
    `/workspaces/ws-search-1/files/search?q=secret&path=${encodeURIComponent('../outside-secret')}`,
  );
  assert.equal(traversal.status, 403);
  assert.equal(traversal.json.error.code, 'gbridge/path_outside_workspace');

  // Symlink escape -> 403
  const symlinkEscape = await rawReq(
    port,
    '/workspaces/ws-search-1/files/search?q=secret&path=escape-dir-link',
  );
  assert.equal(symlinkEscape.status, 403);
  assert.equal(symlinkEscape.json.error.code, 'gbridge/path_outside_workspace');

  // Unallowed workspace -> 403
  const forbiddenWs = await rawReq(
    port,
    `/workspaces/${encodeURIComponent('/etc')}/files/search?q=root`,
  );
  assert.equal(forbiddenWs.status, 403);
  assert.equal(forbiddenWs.json.error.code, 'gbridge/workspace_not_allowed');
});
