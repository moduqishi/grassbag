import test from 'node:test';
import assert from 'node:assert/strict';
import { mkdirSync, mkdtempSync, rmSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { tmpdir } from 'node:os';

import {
  assertSafeSearchRegex,
  compileGlobMatcher,
  searchWorkspaceContent,
} from '../lib/workspace-search.js';

function createTempWorkspace(t) {
  const wsDir = mkdtempSync(join(tmpdir(), 'gbridge-ws-redos-r35-'));
  t.after(() => rmSync(wsDir, { recursive: true, force: true }));
  mkdirSync(join(wsDir, 'src', 'a'), { recursive: true });
  mkdirSync(join(wsDir, 'src', 'nested', 'deep'), { recursive: true });
  writeFileSync(
    join(wsDir, 'src', 'a', 'b.js'),
    'export const needle = "TARGET_SLASH_TEST";\n',
    'utf8',
  );
  writeFileSync(
    join(wsDir, 'src', 'aab.js'),
    'export const needle = "TARGET_SLASH_TEST";\n',
    'utf8',
  );
  writeFileSync(
    join(wsDir, 'src', 'ayb.js'),
    'export const needle = "TARGET_SLASH_TEST";\n',
    'utf8',
  );
  writeFileSync(
    join(wsDir, 'src', 'nested', 'deep', 'sample.ts'),
    [
      'export async function runSearch() {',
      '  const x = "RegexTarget_42 and AlphaToken";',
      '  const ip = "192.168.1.100";',
      '  const evil = "' + 'a'.repeat(4000) + '!";',
      '  const literal = "[(a+)+] \\\\1 (?=bar)";',
      '  return x + ip + evil + literal;',
      '}',
    ].join('\n'),
    'utf8',
  );
  return wsDir;
}

test('assertSafeSearchRegex: rejects malicious ReDoS patterns quickly with 400 gbridge/invalid_regex', async (t) => {
  const wsDir = createTempWorkspace(t);

  const dangerousPatterns = [
    // Nested repeating quantifiers
    '(a+)+',
    '(a*)*',
    '(a+)*',
    '(a*)+',
    '(a+){2,}',
    '(a+){1,5}',
    '(a+){2}',
    '([a-z]+)+',
    '((a+))+',
    '(a{1,})+',
    '(a{1,3})+',
    '(?:a+b*)+',
    '\\\\(a+)+',
    // Overlapping alternation repetition
    '(a|a)+',
    '(a|aa)+',
    '(ab|a)+',
    '(foo|foobar)*',
    '(\\w|\\d)+',
    '([a-z]|[a-f])+',
    '(.|a)+',
    '(a|)+',
    '(a|b?)+',
    '(a|A)+',
    // Backreferences
    '(a)\\1',
    '(foo)(bar)\\2',
    '(?<word>\\w+)\\s+\\k<word>',
    // Lookaround assertions
    'foo(?=bar)',
    'foo(?!bar)',
    '(?<=foo)bar',
    '(?<!foo)bar',
  ];

  const start = performance.now();
  for (const pattern of dangerousPatterns) {
    assert.throws(
      () => assertSafeSearchRegex(pattern, { caseSensitive: false }),
      (err) => err?.status === 400 && err?.code === 'gbridge/invalid_regex',
      `expected 400 gbridge/invalid_regex for pattern: ${pattern}`,
    );

    await assert.rejects(
      () => searchWorkspaceContent(wsDir, { q: pattern, regex: '1', engine: 'node' }),
      (err) => err?.status === 400 && err?.code === 'gbridge/invalid_regex',
      `expected searchWorkspaceContent to reject pattern: ${pattern}`,
    );
  }
  const elapsedMs = performance.now() - start;
  assert.ok(elapsedMs < 200, `rejecting all dangerous patterns took too long: ${elapsedMs.toFixed(2)}ms`);
});

test('assertSafeSearchRegex: skips character classes and escapes; preserves legitimate regexes', async (t) => {
  const wsDir = createTempWorkspace(t);

  const safePatterns = [
    '[(a+)+]',
    '[\\1\\k<x>(?=y)]',
    '\\(a+\\)+',
    'foo\\(\\?=bar\\)',
    'RegexTarget_\\d+',
    '^export\\s+(?:async\\s+)?function\\s+\\w+',
    '(foo|bar|baz)+',
    '(\\d{1,3}\\.){3}\\d{1,3}',
    '(?:alpha|beta)_\\d+',
    '(?<tag>Alpha)Token',
    '(.|\\n)+',
  ];

  for (const pattern of safePatterns) {
    assert.doesNotThrow(
      () => assertSafeSearchRegex(pattern, { caseSensitive: false }),
      `legitimate pattern must not be rejected: ${pattern}`,
    );
  }

  // Case-sensitive disjoint alternation (a|A)+ is safe when caseSensitive is true
  assert.doesNotThrow(() => assertSafeSearchRegex('(a|A)+', { caseSensitive: true }));

  // End-to-end legitimate regex searches
  const fnRes = await searchWorkspaceContent(wsDir, {
    q: '^export\\s+(?:async\\s+)?function\\s+\\w+',
    regex: '1',
    engine: 'node',
  });
  assert.equal(fnRes.matches.length, 1);
  assert.equal(fnRes.matches[0].path, 'src/nested/deep/sample.ts');

  const ipRes = await searchWorkspaceContent(wsDir, {
    q: '(\\d{1,3}\\.){3}\\d{1,3}',
    regex: '1',
    engine: 'node',
  });
  assert.equal(ipRes.matches.length, 1);
  assert.equal(ipRes.matches[0].submatches[0].match, '192.168.1.100');

  const namedGroupRes = await searchWorkspaceContent(wsDir, {
    q: '(?<tag>Alpha)Token',
    regex: '1',
    caseSensitive: '1',
    engine: 'node',
  });
  assert.equal(namedGroupRes.matches.length, 1);
  assert.equal(namedGroupRes.matches[0].submatches[0].match, 'AlphaToken');
});

test('compileGlobMatcher: adversarial multi-wildcard globs scale linearly without ReDoS backtracking', () => {
  const adversarialCases = [
    {
      glob: '*a*a*a*a*a*a*a*a*a*a*a*a*a*a*a*a*a*a*a*b',
      buildInput: (scale) => {
        const s = `${'a'.repeat(2000 * scale)}c`;
        return { path: s, base: s };
      },
    },
    {
      glob: '**/**/**/**/**/**/**/**/**/**/**/**/nonexistent.js',
      buildInput: (scale) => ({
        path: `${'dir/'.repeat(400 * scale)}file.ts`,
        base: 'file.ts',
      }),
    },
    {
      glob: 'src/*a*a*a*a*a*a*a*a*a*a*a*a*a*a*a*b.js',
      buildInput: (scale) => {
        const tail = `${'a'.repeat(3000 * scale)}c.js`;
        return { path: `src/${tail}`, base: tail };
      },
    },
    {
      glob: '{a,aa}{a,aa}{a,aa}{a,aa}{a,aa}{a,aa}{a,aa}{a,aa}{a,aa}{a,aa}b',
      buildInput: (scale) => {
        const s = `${'a'.repeat(1500 * scale)}c`;
        return { path: s, base: s };
      },
    },
  ];

  const MAX_LINEAR_WALL_MS = 500;
  for (const tc of adversarialCases) {
    const matcher = compileGlobMatcher([tc.glob]);
    for (const scale of [1, 2]) {
      const { path, base } = tc.buildInput(scale);
      const start = performance.now();
      const matched = matcher(path, base, path);
      const elapsedMs = performance.now() - start;
      assert.equal(matched, false);
      assert.ok(
        elapsedMs < MAX_LINEAR_WALL_MS,
        `glob "${tc.glob}" (scale=${scale}x) took ${elapsedMs.toFixed(2)}ms (must be < ${MAX_LINEAR_WALL_MS}ms)`,
      );
    }
  }
});

test('compileGlobMatcher: [...] character classes strictly forbid matching /', async (t) => {
  // Direct matcher assertions
  const slashInClass = compileGlobMatcher(['src/a[a/b]b.js']);
  assert.equal(slashInClass('src/aab.js', 'aab.js'), true);
  assert.equal(slashInClass('src/abb.js', 'abb.js'), true);
  assert.equal(slashInClass('src/a/b.js', 'b.js'), false);

  const negatedBang = compileGlobMatcher(['src/a[!x]b.js']);
  assert.equal(negatedBang('src/ayb.js', 'ayb.js'), true);
  assert.equal(negatedBang('src/axb.js', 'axb.js'), false);
  assert.equal(negatedBang('src/a/b.js', 'b.js'), false);

  const negatedCaret = compileGlobMatcher(['src/a[^x]b.js']);
  assert.equal(negatedCaret('src/ayb.js', 'ayb.js'), true);
  assert.equal(negatedCaret('src/a/b.js', 'b.js'), false);

  // ASCII range '.' (46) to '0' (48) spans '/' (47)
  const rangeSpanningSlash = compileGlobMatcher(['src/a[.-0]b.js']);
  assert.equal(rangeSpanningSlash('src/a.b.js', 'a.b.js'), true);
  assert.equal(rangeSpanningSlash('src/a0b.js', 'a0b.js'), true);
  assert.equal(rangeSpanningSlash('src/a/b.js', 'b.js'), false);

  // End-to-end workspace search verification
  const wsDir = createTempWorkspace(t);

  const resClassSlash = await searchWorkspaceContent(wsDir, {
    q: 'TARGET_SLASH_TEST',
    glob: 'src/a[a/b]b.js',
    engine: 'node',
  });
  assert.deepEqual(resClassSlash.matches.map((m) => m.path), ['src/aab.js']);

  const resNegated = await searchWorkspaceContent(wsDir, {
    q: 'TARGET_SLASH_TEST',
    glob: 'src/a[!a]b.js',
    engine: 'node',
  });
  assert.deepEqual(resNegated.matches.map((m) => m.path), ['src/ayb.js']);
});

test('compileGlobMatcher: full glob feature parity (*, **, **/, ?, {a,b}, [abc], [!abc], negation)', () => {
  // Single * does not cross /
  const singleStar = compileGlobMatcher(['src/*.js']);
  assert.equal(singleStar('src/app.js', 'app.js'), true);
  assert.equal(singleStar('src/sub/app.js', 'app.js'), false);

  // **/ matches zero or more directories
  const doubleStarSlash = compileGlobMatcher(['src/**/*.ts']);
  assert.equal(doubleStarSlash('src/index.ts', 'index.ts'), true);
  assert.equal(doubleStarSlash('src/nested/deep/sample.ts', 'sample.ts'), true);
  assert.equal(doubleStarSlash('srcx/index.ts', 'index.ts'), false);

  // Trailing ** matches any depth
  const trailingDoubleStar = compileGlobMatcher(['src/**']);
  assert.equal(trailingDoubleStar('src/app.js', 'app.js'), true);
  assert.equal(trailingDoubleStar('src/nested/deep/sample.ts', 'sample.ts'), true);
  assert.equal(trailingDoubleStar('lib/app.js', 'app.js'), false);

  // ? matches single non-slash character
  const qmark = compileGlobMatcher(['src/a?b.js']);
  assert.equal(qmark('src/aab.js', 'aab.js'), true);
  assert.equal(qmark('src/a/b.js', 'b.js'), false);
  assert.equal(qmark('src/ab.js', 'ab.js'), false);

  // Brace alternatives {a,b} and nested braces
  const braces = compileGlobMatcher(['src/**/*.{js,ts}', '!*.test.js']);
  assert.equal(braces('src/app.js', 'app.js'), true);
  assert.equal(braces('src/nested/deep/sample.ts', 'sample.ts'), true);
  assert.equal(braces('src/app.test.js', 'app.test.js'), false);
  assert.equal(braces('src/app.dart', 'app.dart'), false);

  const nestedBraces = compileGlobMatcher(['src/{a,{nested,other}}/*.{js,ts}']);
  assert.equal(nestedBraces('src/a/b.js', 'b.js'), true);
  assert.equal(nestedBraces('src/nested/x.ts', 'x.ts'), true);
  assert.equal(nestedBraces('src/other/y.js', 'y.js'), true);
  assert.equal(nestedBraces('src/foo/z.js', 'z.js'), false);

  // Character ranges & negation
  const charRange = compileGlobMatcher(['file[0-9].txt']);
  assert.equal(charRange('dir/file5.txt', 'file5.txt'), true);
  assert.equal(charRange('dir/filea.txt', 'filea.txt'), false);

  // Invalid character range throws 400 gbridge/invalid_glob
  assert.throws(
    () => compileGlobMatcher(['file[z-a].txt']),
    (err) => err?.status === 400 && err?.code === 'gbridge/invalid_glob',
  );
});
