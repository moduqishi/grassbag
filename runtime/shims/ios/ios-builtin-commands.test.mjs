import test from 'node:test';
import assert from 'node:assert/strict';
import crypto from 'node:crypto';
import { EventEmitter } from 'node:events';
import fs from 'node:fs';
import http from 'node:http';
import os from 'node:os';
import path from 'node:path';
import zlib from 'node:zlib';
import {
  ALL_BUILTIN_COMMANDS,
  executeIosBuiltinArgv,
  executeIosShellScript,
  isBuiltinCommand,
} from './ios-builtin-commands.mjs';
import { extractShellCommand, parseShell, tokenizeShell } from './ios-shell-parser.mjs';

function makeTempWorkspace(prefix = 'gb-ios-builtins-') {
  return fs.realpathSync(fs.mkdtempSync(path.join(os.tmpdir(), prefix)));
}

test('ios-shell-parser handles quotes, escapes, env vars, pipelines, redirects, chains, and sh -c unwrapping', async () => {
  const unwrapped = extractShellCommand(['/bin/bash', '-lc', 'echo "a b" | wc -w']);
  assert.equal(unwrapped.isShell, true);
  assert.equal(unwrapped.script, 'echo "a b" | wc -w');
  assert.equal(extractShellCommand(['ls', '-la']).isShell, false);

  const tokens = tokenizeShell(`FOO="hello world" echo 'a $FOO' \\| bar > out.txt 2>&1 && true || false`);
  assert.ok(tokens.length > 5);
  const ast = parseShell('a | b > f 2>&1 && c || d; e');
  assert.equal(ast.type, 'list');
  assert.equal(ast.entries.length, 2);

  const tmp = makeTempWorkspace();
  try {
    // Quotes, env expansion, export, K=V prefix, &&, ||, ;, redirects
    const res = await executeIosShellScript(
      [
        `export GREET=hello`,
        `echo '$GREET' "$GREET \${GREET:-fallback} \${UNSET_VAR:-def}"`,
        `TEMP_K=42 env | grep '^TEMP_K='`,
        `false || echo "recovered:$?"`,
        `true && echo "ok"`,
        `echo line1 > out.txt`,
        `echo line2 >> out.txt`,
        `echo discarded > /dev/null`,
        `cat out.txt`,
      ].join('\n'),
      { cwd: tmp },
    );
    assert.equal(res.exitCode, 0);
    const lines = res.stdout.toString('utf8').trim().split('\n');
    assert.deepEqual(lines, [
      '$GREET hello hello def',
      'TEMP_K=42',
      'recovered:1',
      'ok',
      'line1',
      'line2',
    ]);

    // 2>&1 combined redirection into file and pipe
    const errRedir = await executeIosShellScript(`cat missing.txt > combined.log 2>&1; cat combined.log`, {
      cwd: tmp,
    });
    assert.match(errRedir.stdout.toString('utf8'), /ENOENT|no such file/i);

    // cd, pwd, test / [ ... ]
    fs.mkdirSync(path.join(tmp, 'sub'));
    fs.writeFileSync(path.join(tmp, 'sub', 'f.txt'), 'x', 'utf8');
    const builtinsRes = await executeIosShellScript(
      `cd sub && pwd && [ -f f.txt ] && [ -d . ] && test -e f.txt && [ -z "" ] && [ -n "abc" ] && [ "a" = "a" ] && [ "a" != "b" ] && echo PASS`,
      { cwd: tmp },
    );
    assert.equal(builtinsRes.exitCode, 0);
    assert.equal(builtinsRes.cwd, path.join(tmp, 'sub'));
    assert.equal(builtinsRes.stdout.toString('utf8').trim(), `${path.join(tmp, 'sub')}\nPASS`);
  } finally {
    fs.rmSync(tmp, { recursive: true, force: true });
  }
});

test('directory and file discovery commands (ls, tree, find, stat, du, realpath, dirname, basename, readlink)', async () => {
  const tmp = makeTempWorkspace();
  try {
    fs.mkdirSync(path.join(tmp, 'src', 'utils'), { recursive: true });
    fs.writeFileSync(path.join(tmp, '.hidden'), 'secret\n', 'utf8');
    fs.writeFileSync(path.join(tmp, 'src', 'index.js'), 'console.log(1);\n', 'utf8');
    fs.writeFileSync(path.join(tmp, 'src', 'utils', 'Helper.JS'), 'export const x = 1;\n', 'utf8');
    fs.symlinkSync(path.join(tmp, 'src', 'index.js'), path.join(tmp, 'link.js'));

    // ls flags
    const lsPlain = await executeIosShellScript('ls -1', { cwd: tmp });
    assert.equal(lsPlain.stdout.toString('utf8').trim(), 'link.js\nsrc');
    const lsAll = await executeIosShellScript('ls -la', { cwd: tmp });
    assert.match(lsAll.stdout.toString('utf8'), /\.hidden/);
    assert.match(lsAll.stdout.toString('utf8'), /link\.js -> /);
    const lsRec = await executeIosShellScript('ls -R src', { cwd: tmp });
    assert.match(lsRec.stdout.toString('utf8'), /Helper\.JS/);

    // tree -L -a
    const treeRes = await executeIosShellScript('tree -L 2 -a', { cwd: tmp });
    assert.equal(treeRes.exitCode, 0);
    assert.match(treeRes.stdout.toString('utf8'), /\.hidden/);
    assert.match(treeRes.stdout.toString('utf8'), /index\.js/);
    assert.doesNotMatch(treeRes.stdout.toString('utf8'), /Helper\.JS/);

    // find -name, -iname, -type, -maxdepth, -mindepth + pipeline `find . -name '*.js' | sort | wc -l`
    const findPipe = await executeIosShellScript(`find . -name '*.js' | sort | wc -l`, { cwd: tmp });
    assert.equal(findPipe.exitCode, 0);
    assert.equal(findPipe.stdout.toString('utf8').trim(), '2'); // ./link.js + ./src/index.js

    const findIname = await executeIosShellScript(`find . -type f -iname '*.js' -mindepth 2 -maxdepth 3 | sort`, {
      cwd: tmp,
    });
    assert.equal(findIname.stdout.toString('utf8').trim(), './src/index.js\n./src/utils/Helper.JS');

    // stat, du -sh, realpath, dirname, basename, readlink -f
    const statRes = await executeIosShellScript('stat src/index.js', { cwd: tmp });
    assert.match(statRes.stdout.toString('utf8'), /regular file/);

    const duRes = await executeIosShellScript('du -sh src', { cwd: tmp });
    assert.match(duRes.stdout.toString('utf8'), /^\d+(\.\d+)?[BKMGT]\tsrc\n$/);

    const pathRes = await executeIosShellScript(
      'realpath src/index.js && readlink -f link.js && dirname /a/b/c.txt && basename /a/b/c.txt .txt',
      { cwd: tmp },
    );
    assert.equal(
      pathRes.stdout.toString('utf8').trim(),
      [path.join(tmp, 'src', 'index.js'), path.join(tmp, 'src', 'index.js'), '/a/b', 'c'].join('\n'),
    );
  } finally {
    fs.rmSync(tmp, { recursive: true, force: true });
  }
});

test('file manipulation commands (cat, head, tail, touch, mkdir, cp, mv, rm, tee, chmod)', async () => {
  const tmp = makeTempWorkspace();
  try {
    const res = await executeIosShellScript(
      [
        'mkdir -p a/b',
        'touch a/b/empty.txt',
        'printf "l1\\nl2\\nl3\\nl4\\nl5\\n" | tee a/lines.txt > /dev/null',
        'printf "l6\\n" | tee -a a/lines.txt > /dev/null',
        'cat -n a/lines.txt | head -n 2',
        'tail -n 2 a/lines.txt',
        'head -c 5 a/lines.txt',
        'echo ""',
        'tail -c 3 a/lines.txt',
        'cp -r a a_copy',
        'mv a_copy/lines.txt a_copy/moved.txt',
        'chmod 755 a_copy/moved.txt',
        'rm -rf a',
        'ls a_copy',
      ].join('\n'),
      { cwd: tmp },
    );
    assert.equal(res.exitCode, 0);
    const out = res.stdout.toString('utf8');
    assert.match(out, /1\tl1/);
    assert.match(out, /2\tl2/);
    assert.match(out, /l5\nl6/);
    assert.match(out, /l1\nl2/);
    assert.match(out, /moved\.txt/);
    assert.equal(fs.existsSync(path.join(tmp, 'a')), false);
    assert.equal((fs.statSync(path.join(tmp, 'a_copy', 'moved.txt')).mode & 0o777) === 0o755, true);
  } finally {
    fs.rmSync(tmp, { recursive: true, force: true });
  }
});

test('text search and processing commands (rg, grep, wc, sort, uniq, cut, tr, sed, awk, diff, xargs, jq)', async () => {
  const tmp = makeTempWorkspace();
  try {
    fs.writeFileSync(path.join(tmp, 'sample.txt'), 'apple\nBanana\napricot\ncherry\nBanana\n', 'utf8');
    fs.writeFileSync(path.join(tmp, 'v1.txt'), 'a\nb\nc\n', 'utf8');
    fs.writeFileSync(path.join(tmp, 'v2.txt'), 'a\nB\nc\nd\n', 'utf8');
    fs.writeFileSync(
      path.join(tmp, 'data.json'),
      JSON.stringify({
        name: 'grassbag',
        version: 2,
        items: [
          { id: 1, tag: 'ios' },
          { id: 2, tag: 'cli' },
        ],
      }),
      'utf8',
    );

    // rg & grep (-i, -n, -v, -c, -A/-B/-C, stdin pipe)
    const rgRes = await executeIosShellScript('rg -i -n banana sample.txt', { cwd: tmp });
    assert.equal(rgRes.exitCode, 0);
    assert.equal(rgRes.stdout.toString('utf8').trim(), '2:Banana\n5:Banana');

    const grepCtx = await executeIosShellScript('cat sample.txt | grep -n -C 1 cherry', { cwd: tmp });
    assert.equal(grepCtx.exitCode, 0);
    assert.equal(grepCtx.stdout.toString('utf8').trim(), '3-apricot\n4:cherry\n5-Banana');

    const grepInvCount = await executeIosShellScript('grep -i -v -c banana sample.txt', { cwd: tmp });
    assert.equal(grepInvCount.stdout.toString('utf8').trim(), '3');

    // sort, uniq, wc
    const sortUniq = await executeIosShellScript('sort sample.txt | uniq -c | sort -rn | head -n 1', { cwd: tmp });
    assert.match(sortUniq.stdout.toString('utf8').trim(), /^2 Banana$/);

    const wcRes = await executeIosShellScript('wc -l -w -c v1.txt', { cwd: tmp });
    assert.match(wcRes.stdout.toString('utf8').trim(), /^3\s+3\s+6 v1\.txt$/);

    // cut & tr
    const cutTr = await executeIosShellScript(`echo "a:b:c" | cut -d : -f 1,3 | tr 'a-z' 'A-Z'`, { cwd: tmp });
    assert.equal(cutTr.stdout.toString('utf8').trim(), 'A:C');
    const trDel = await executeIosShellScript(`echo "a1b2c3" | tr -d '0-9'`, { cwd: tmp });
    assert.equal(trDel.stdout.toString('utf8').trim(), 'abc');

    // sed (-n range, s///g, -i)
    const sedRange = await executeIosShellScript(`sed -n '2,3p' sample.txt`, { cwd: tmp });
    assert.equal(sedRange.stdout.toString('utf8').trim(), 'Banana\napricot');
    await executeIosShellScript(`sed -i 's/Banana/Mango/g' sample.txt`, { cwd: tmp });
    assert.match(fs.readFileSync(path.join(tmp, 'sample.txt'), 'utf8'), /Mango/);

    // awk (-F, fields, NR, accumulator)
    const awkRes = await executeIosShellScript(
      `printf "alice,10,admin\\nbob,20,user\\n" | awk -F , 'NR==2 {print $1, $NF}'`,
      { cwd: tmp },
    );
    assert.equal(awkRes.stdout.toString('utf8').trim(), 'bob user');

    // diff -u
    const diffRes = await executeIosShellScript('diff -u v1.txt v2.txt', { cwd: tmp });
    assert.equal(diffRes.exitCode, 1);
    assert.match(diffRes.stdout.toString('utf8'), /^--- v1\.txt\n\+\+\+ v2\.txt/m);
    assert.match(diffRes.stdout.toString('utf8'), /^-b$/m);
    assert.match(diffRes.stdout.toString('utf8'), /^\+B$/m);

    // xargs (-n and -I {})
    const xargsN = await executeIosShellScript(`printf "one two three\\n" | xargs -n 2 echo item:`, { cwd: tmp });
    assert.equal(xargsN.stdout.toString('utf8').trim(), 'item: one two\nitem: three');
    const xargsI = await executeIosShellScript(`printf "alpha\\nbeta\\n" | xargs -I {} echo "[{}]"`, { cwd: tmp });
    assert.equal(xargsI.stdout.toString('utf8').trim(), '[alpha]\n[beta]');

    // jq (., .name, .[0], .[], keys, length, -r)
    const jqName = await executeIosShellScript(`cat data.json | jq -r '.name'`, { cwd: tmp });
    assert.equal(jqName.stdout.toString('utf8').trim(), 'grassbag');

    const jqComplex = await executeIosShellScript(
      `cat data.json | jq -c 'keys' && cat data.json | jq '.items | length' && cat data.json | jq -r '.items[].tag'`,
      { cwd: tmp },
    );
    assert.equal(jqComplex.stdout.toString('utf8').trim(), '["items","name","version"]\n2\nios\ncli');
  } finally {
    fs.rmSync(tmp, { recursive: true, force: true });
  }
});

test('system, encoding, checksums, gzip/tar, curl, node, git, and help commands', async () => {
  const tmp = makeTempWorkspace();
  const server = http.createServer((req, res) => {
    if (req.url === '/echo' && req.method === 'POST') {
      let body = '';
      req.on('data', (c) => (body += c));
      req.on('end', () => {
        res.writeHead(200, { 'Content-Type': 'application/json', 'X-Echo-Header': req.headers['x-test'] || '' });
        res.end(JSON.stringify({ ok: true, body }));
      });
      return;
    }
    res.writeHead(200, { 'Content-Type': 'text/plain' }).end('pong');
  });
  await new Promise((resolve) => server.listen(0, '127.0.0.1', resolve));
  const { port } = server.address();

  try {
    // System commands
    const sysRes = await executeIosShellScript(
      [
        'echo -n "hi" && echo -e "\\tthere"',
        'which jq && command -v cd',
        'uname -s && uname -m',
        'date -u -r 1700000000 +%Y-%m-%d:%H:%M:%S:%s',
        'whoami && hostname',
        'help | head -n 1',
      ].join('\n'),
      { cwd: tmp },
    );
    assert.equal(sysRes.exitCode, 0);
    const sysOut = sysRes.stdout.toString('utf8');
    assert.match(sysOut, /hi\tthere/);
    assert.match(sysOut, /\/usr\/local\/bin\/jq/);
    assert.match(sysOut, /2023-11-14:22:13:20:1700000000/);
    assert.match(sysOut, /GrassBag iOS/);

    // base64 roundtrip
    const b64 = await executeIosShellScript('echo hello | base64 | base64 -d', { cwd: tmp });
    assert.equal(b64.stdout.toString('utf8'), 'hello\n');

    // shasum / sha256sum / md5sum
    const expectedSha256 = crypto.createHash('sha256').update('hello\n').digest('hex');
    const expectedMd5 = crypto.createHash('md5').update('hello\n').digest('hex');
    const hashRes = await executeIosShellScript(
      'echo hello | shasum -a 256 && echo hello | sha256sum && echo hello | md5sum',
      { cwd: tmp },
    );
    const hashLines = hashRes.stdout.toString('utf8').trim().split('\n');
    assert.ok(hashLines[0].startsWith(expectedSha256));
    assert.ok(hashLines[1].startsWith(expectedSha256));
    assert.ok(hashLines[2].startsWith(expectedMd5));

    // gzip / gunzip & tar -czf / -tzf / -xzf
    fs.mkdirSync(path.join(tmp, 'pkg'));
    fs.writeFileSync(path.join(tmp, 'pkg', 'a.txt'), 'archive-content\n', 'utf8');
    const tarRes = await executeIosShellScript(
      'tar -czf pkg.tar.gz pkg && tar -tzf pkg.tar.gz && mkdir extracted && tar -xzf pkg.tar.gz -C extracted && cat extracted/pkg/a.txt',
      { cwd: tmp },
    );
    assert.equal(tarRes.exitCode, 0);
    assert.match(tarRes.stdout.toString('utf8'), /pkg\/a\.txt/);
    assert.match(tarRes.stdout.toString('utf8'), /archive-content/);

    const gzRes = await executeIosShellScript('echo compressed | gzip | gunzip', { cwd: tmp });
    assert.equal(gzRes.stdout.toString('utf8'), 'compressed\n');

    // curl (GET, HEAD, POST with headers & data, -o output) — explicit loopback opt-in for local test server
    const curlPost = await executeIosShellScript(
      `curl -s -X POST -H "X-Test: neon" -d "payload" --max-time 5 http://127.0.0.1:${port}/echo | jq -r '.body'`,
      { cwd: tmp, allowLoopbackCurl: true },
    );
    assert.equal(curlPost.exitCode, 0);
    assert.equal(curlPost.stdout.toString('utf8').trim(), 'payload');

    const curlHead = await executeIosShellScript(`curl -s -I http://127.0.0.1:${port}/ping`, {
      cwd: tmp,
      allowLoopbackCurl: true,
    });
    assert.match(curlHead.stdout.toString('utf8'), /HTTP\/1\.1 200/);

    const curlOut = await executeIosShellScript(
      `curl -s -o downloaded.txt http://127.0.0.1:${port}/ping && cat downloaded.txt`,
      { cwd: tmp, allowLoopbackCurl: true },
    );
    assert.equal(curlOut.stdout.toString('utf8'), 'pong');

    // node (-v, -e, -p)
    const nodeRes = await executeIosShellScript(`node -v && node -e "console.log(2 + 40)" && node -p "3 * 7"`, {
      cwd: tmp,
    });
    assert.equal(nodeRes.exitCode, 0);
    assert.equal(nodeRes.stdout.toString('utf8').trim(), `${process.version}\n42\n21`);

    // git read-only commands + write command guidance
    const gitDir = path.join(tmp, '.git');
    fs.mkdirSync(path.join(gitDir, 'refs', 'heads'), { recursive: true });
    fs.writeFileSync(path.join(gitDir, 'HEAD'), 'ref: refs/heads/main\n', 'utf8');
    fs.writeFileSync(path.join(gitDir, 'refs', 'heads', 'main'), '0123456789abcdef0123456789abcdef01234567\n', 'utf8');
    fs.writeFileSync(path.join(gitDir, 'config'), '[user]\n\tname = GrassBag\n', 'utf8');

    const gitRes = await executeIosShellScript(
      'git status --short -b && git branch && git rev-parse --short HEAD && git config --get user.name',
      { cwd: tmp },
    );
    assert.equal(gitRes.exitCode, 0);
    assert.equal(gitRes.stdout.toString('utf8').trim(), '## main\n* main\n0123456\nGrassBag');

    const gitPush = await executeIosShellScript('git push origin main', { cwd: tmp });
    assert.equal(gitPush.exitCode, 127);
    assert.match(gitPush.stderr.toString('utf8'), /远程主机/);
  } finally {
    fs.rmSync(tmp, { recursive: true, force: true });
    await new Promise((resolve) => server.close(resolve));
  }
});

test('sandbox security blocks path escape, root deletion, tar traversal, and reports unknown binaries cleanly', async () => {
  const tmp = makeTempWorkspace();
  try {
    // Out-of-sandbox read/write/cd blocked
    const escapeCat = await executeIosShellScript('cat /etc/passwd', { cwd: tmp });
    assert.equal(escapeCat.exitCode, 1);
    assert.match(escapeCat.stderr.toString('utf8'), /EACCES|outside sandbox root/);

    const escapeCd = await executeIosShellScript('cd ../..', { cwd: tmp });
    assert.equal(escapeCd.exitCode, 1);
    assert.match(escapeCd.stderr.toString('utf8'), /EACCES|outside sandbox root/);

    const escapeRedir = await executeIosShellScript('echo pwn > ../escape.txt', { cwd: tmp });
    assert.equal(escapeRedir.exitCode, 1);
    assert.match(escapeRedir.stderr.toString('utf8'), /EACCES|outside sandbox root/);

    // rm -rf / and rm -rf <workspaceRoot> blocked
    const rmRoot = await executeIosShellScript('rm -rf /', { cwd: tmp });
    assert.equal(rmRoot.exitCode, 1);
    assert.match(rmRoot.stderr.toString('utf8'), /refusing to remove/);

    const rmWorkspace = await executeIosShellScript(`rm -rf "${tmp}"`, { cwd: tmp });
    assert.equal(rmWorkspace.exitCode, 1);
    assert.match(rmWorkspace.stderr.toString('utf8'), /refusing to remove protected root/);
    assert.equal(fs.existsSync(tmp), true);

    // Malicious tar archive with `../evil.txt` rejected
    const evilHeader = Buffer.alloc(512, 0);
    evilHeader.write('../evil.txt', 0, 'utf8');
    evilHeader.write('0000644\0', 100, 'ascii');
    evilHeader.write('00000000004\0', 124, 'ascii');
    evilHeader[156] = 0x30;
    evilHeader.write('ustar\0', 257, 'ascii');
    const evilData = Buffer.alloc(512, 0);
    evilData.write('boom', 0, 'utf8');
    const evilTarGz = zlib.gzipSync(Buffer.concat([evilHeader, evilData, Buffer.alloc(1024, 0)]));
    fs.writeFileSync(path.join(tmp, 'evil.tar.gz'), evilTarGz);

    const tarEscape = await executeIosShellScript('tar -xzf evil.tar.gz', { cwd: tmp });
    assert.equal(tarEscape.exitCode, 1);
    assert.match(tarEscape.stderr.toString('utf8'), /refusing unsafe archive entry path/);

    // Unsupported native binary reports friendly Chinese message & builtin list
    const gccRes = await executeIosBuiltinArgv(['gcc', 'main.c'], { cwd: tmp });
    assert.equal(gccRes.handled, false);
    assert.equal(gccRes.exitCode, 127);
    assert.match(gccRes.stderr.toString('utf8'), /未内建命令: gcc/);
    assert.match(gccRes.stderr.toString('utf8'), /已支持内建常用命令/);

    assert.equal(isBuiltinCommand('jq'), true);
    assert.equal(isBuiltinCommand('python'), true);
    assert.equal(isBuiltinCommand('python3'), true);
    assert.equal(isBuiltinCommand('docker'), false);
    assert.ok(ALL_BUILTIN_COMMANDS.length >= 47);
  } finally {
    fs.rmSync(tmp, { recursive: true, force: true });
  }
});

test('python and python3 builtins bridge to /v1/python/exec with pipelines, scripts, timeout, sandbox guard, and degradation', async () => {
  const tmp = makeTempWorkspace('gb-ios-python-');
  const scriptPath = path.join(tmp, 'hello.py');
  fs.writeFileSync(scriptPath, 'import sys\nprint("hi", sys.argv[1])\n', 'utf8');

  const token = 'test-python-rpc-token';
  const received = [];
  let mode = 'normal';

  const server = http.createServer((req, res) => {
    if (req.headers.authorization !== `Bearer ${token}`) {
      res.writeHead(401, { 'content-type': 'application/json' });
      res.end(JSON.stringify({ ok: false, error: 'unauthorized' }));
      return;
    }
    const chunks = [];
    req.on('data', (c) => chunks.push(c));
    req.on('end', () => {
      const body = JSON.parse(Buffer.concat(chunks).toString('utf8') || '{}');
      received.push({ url: req.url, body });

      if (mode === 'unavailable') {
        res.writeHead(200, { 'content-type': 'application/json' });
        res.end(
          JSON.stringify({
            ok: false,
            available: false,
            exitCode: 127,
            stdout: '',
            stderr: '当前安装包未内嵌原生 Python 3 运行时（Python.xcframework）\n',
          }),
        );
        return;
      }

      if (mode === 'timeout') {
        // Delay past client timeout so timeout handling is exercised
        setTimeout(() => {
          if (!res.writableEnded) {
            res.writeHead(200, { 'content-type': 'application/json' });
            res.end(JSON.stringify({ ok: true, available: true, exitCode: 0, stdout: '', stderr: '' }));
          }
        }, 2500).unref();
        return;
      }

      const args = body.args || [];
      const stdinText = body.stdinBase64 ? Buffer.from(body.stdinBase64, 'base64').toString('utf8') : '';
      res.writeHead(200, { 'content-type': 'application/json' });
      if (args[0] === '--version') {
        res.end(JSON.stringify({ ok: true, available: true, exitCode: 0, stdout: 'Python 3.13.17\n', stderr: '' }));
      } else if (args[0] === '-m' && args[1] === 'json.tool') {
        const pretty = `${JSON.stringify(JSON.parse(stdinText), null, 4)}\n`;
        res.end(JSON.stringify({ ok: true, available: true, exitCode: 0, stdout: pretty, stderr: '' }));
      } else if (args[0] === '-c') {
        res.end(JSON.stringify({ ok: true, available: true, exitCode: 0, stdout: `eval:${args[1]}\n`, stderr: '' }));
      } else {
        res.end(
          JSON.stringify({
            ok: true,
            available: true,
            exitCode: 0,
            stdout: `script:${path.basename(args[0])}:${args[1] || ''}\n`,
            stderr: '',
          }),
        );
      }
    });
  });

  await new Promise((resolve) => server.listen(0, '127.0.0.1', resolve));
  const { port } = server.address();

  try {
    const rpcEnv = {
      IOS_NATIVE_RPC_PORT: String(port),
      IOS_NATIVE_RPC_TOKEN: token,
    };

    // 1. Version & inline -c via python3 and python alias
    const verRes = await executeIosShellScript('python3 --version && python -c "print(42)"', {
      cwd: tmp,
      env: rpcEnv,
    });
    assert.equal(verRes.exitCode, 0);
    assert.equal(verRes.stdout.toString('utf8'), 'Python 3.13.17\neval:print(42)\n');

    // 2. Pipeline: echo '{"a":1}' | python3 -m json.tool
    const pipeRes = await executeIosShellScript(`echo '{"a":1}' | python3 -m json.tool`, {
      cwd: tmp,
      env: rpcEnv,
    });
    assert.equal(pipeRes.exitCode, 0);
    assert.deepEqual(JSON.parse(pipeRes.stdout.toString('utf8')), { a: 1 });
    assert.match(pipeRes.stdout.toString('utf8'), /"a": 1/);

    // 3. Script execution with resolved sandbox path
    const scriptRes = await executeIosShellScript('python3 hello.py world', {
      cwd: tmp,
      env: rpcEnv,
    });
    assert.equal(scriptRes.exitCode, 0);
    assert.equal(scriptRes.stdout.toString('utf8'), 'script:hello.py:world\n');
    const lastCall = received.at(-1);
    assert.equal(lastCall.url, '/v1/python/exec');
    assert.equal(lastCall.body.cwd, tmp);
    assert.equal(lastCall.body.args[0], scriptPath);

    // 4. Sandbox guard blocks escaping script path before RPC
    const countBeforeEscape = received.length;
    const escapeRes = await executeIosShellScript('python3 /etc/passwd', {
      cwd: tmp,
      env: rpcEnv,
    });
    assert.equal(escapeRes.exitCode, 1);
    assert.match(escapeRes.stderr.toString('utf8'), /EACCES|outside sandbox root/);
    assert.equal(received.length, countBeforeEscape);

    // 5. Graceful degradation when Python.xcframework is not embedded
    mode = 'unavailable';
    const unavailRes = await executeIosShellScript('python3 -c "print(1)"', {
      cwd: tmp,
      env: rpcEnv,
    });
    assert.equal(unavailRes.exitCode, 127);
    assert.match(unavailRes.stderr.toString('utf8'), /Python\.xcframework/);

    // 6. Timeout protection
    mode = 'timeout';
    const timeoutRes = await executeIosShellScript('python3 -c "while True: pass"', {
      cwd: tmp,
      env: { ...rpcEnv, GRASSBAG_IOS_PYTHON_TIMEOUT_MS: '150' },
    });
    assert.equal(timeoutRes.exitCode, 124);
    assert.match(timeoutRes.stderr.toString('utf8'), /执行超时/);

    // 7. Graceful degradation when RPC is not configured
    const prevPort = process.env.IOS_NATIVE_RPC_PORT;
    const prevTok = process.env.IOS_NATIVE_RPC_TOKEN;
    delete process.env.IOS_NATIVE_RPC_PORT;
    delete process.env.IOS_NATIVE_RPC_TOKEN;
    try {
      const noRpcRes = await executeIosShellScript('python3 --version', { cwd: tmp });
      assert.equal(noRpcRes.exitCode, 127);
      assert.match(noRpcRes.stderr.toString('utf8'), /未连接原生 Python 3 桥接服务/);
    } finally {
      if (prevPort !== undefined) process.env.IOS_NATIVE_RPC_PORT = prevPort;
      if (prevTok !== undefined) process.env.IOS_NATIVE_RPC_TOKEN = prevTok;
    }
  } finally {
    fs.rmSync(tmp, { recursive: true, force: true });
    await new Promise((resolve) => server.close(resolve));
  }
});

test('node builtin blocks VM prototype-chain escapes, dynamic codegen, host objects, and sensitive env tokens', async () => {
  const tmp = makeTempWorkspace('gb-ios-node-sec-');
  try {
    const sensitiveEnv = {
      IOS_NATIVE_RPC_TOKEN: 'rpc-secret-123',
      IOS_NATIVE_RPC_PORT: '9999',
      IOS_SUPERVISOR_TOKEN: 'sup-secret-456',
      GBRIDGE_AUTH_TOKEN: 'gb-secret-789',
      MY_API_KEY: 'api-secret-000',
      SAFE_USER_FLAG: 'visible-ok',
    };

    const escapePayloads = [
      `this.constructor.constructor("return process")()`,
      `({}).constructor.constructor("return process")()`,
      `console.log.constructor.constructor("return process")()`,
      `process.cwd.constructor.constructor("return process")()`,
      `process.argv.constructor.constructor("return process")()`,
      `eval("1 + 1")`,
      `new Function("return 1")()`,
    ];

    for (const payload of escapePayloads) {
      const res = await executeIosBuiltinArgv(['node', '-e', payload], { cwd: tmp, env: sensitiveEnv });
      assert.equal(res.handled, true);
      assert.equal(res.exitCode, 1, `expected escape payload to fail: ${payload}`);
      assert.equal(res.stdout.toString('utf8'), '');
      assert.match(res.stderr.toString('utf8'), /Code generation from strings disallowed|TypeError|EvalError/i);
    }

    // Host Buffer / URL / TextEncoder must not be exposed; sensitive env vars must be stripped
    const inspectCode = [
      'console.log(JSON.stringify({',
      '  hasBuffer: typeof Buffer !== "undefined",',
      '  hasURL: typeof URL !== "undefined",',
      '  hasTextEncoder: typeof TextEncoder !== "undefined",',
      '  globalProtoIsNull: Object.getPrototypeOf(globalThis) === null,',
      '  processProtoIsNull: Object.getPrototypeOf(process) === null,',
      '  envProtoIsNull: Object.getPrototypeOf(process.env) === null,',
      '  rpcToken: process.env.IOS_NATIVE_RPC_TOKEN ?? null,',
      '  rpcPort: process.env.IOS_NATIVE_RPC_PORT ?? null,',
      '  supToken: process.env.IOS_SUPERVISOR_TOKEN ?? null,',
      '  gbToken: process.env.GBRIDGE_AUTH_TOKEN ?? null,',
      '  apiKey: process.env.MY_API_KEY ?? null,',
      '  safeFlag: process.env.SAFE_USER_FLAG ?? null,',
      '  hasExit: typeof process.exit !== "undefined",',
      '}));',
    ].join('\n');

    const inspectRes = await executeIosBuiltinArgv(['node', '-e', inspectCode], { cwd: tmp, env: sensitiveEnv });
    assert.equal(inspectRes.exitCode, 0, inspectRes.stderr.toString('utf8'));
    const info = JSON.parse(inspectRes.stdout.toString('utf8').trim());
    assert.deepEqual(info, {
      hasBuffer: false,
      hasURL: false,
      hasTextEncoder: false,
      globalProtoIsNull: true,
      processProtoIsNull: true,
      envProtoIsNull: true,
      rpcToken: null,
      rpcPort: null,
      supToken: null,
      gbToken: null,
      apiKey: null,
      safeFlag: 'visible-ok',
      hasExit: false,
    });
  } finally {
    fs.rmSync(tmp, { recursive: true, force: true });
  }
});

test('curl builtin blocks non-http protocols, loopback/link-local SSRF, malicious redirects, and >16 MiB OOM bodies', async () => {
  const tmp = makeTempWorkspace('gb-ios-curl-sec-');
  let localHits = 0;
  const server = http.createServer((req, res) => {
    localHits += 1;
    if (req.url === '/large-chunked') {
      res.writeHead(200, { 'Content-Type': 'application/octet-stream' });
      const chunk = Buffer.alloc(1024 * 1024, 0x41); // 1 MiB
      for (let i = 0; i < 17; i += 1) {
        if (!res.writable) break;
        res.write(chunk);
      }
      res.end();
      return;
    }
    res.writeHead(200, { 'Content-Type': 'text/plain' }).end('secret-local');
  });
  await new Promise((resolve) => server.listen(0, '127.0.0.1', resolve));
  const { port } = server.address();

  try {
    // 1. Disallowed protocols rejected
    for (const badProto of ['file:///etc/passwd', 'ftp://example.com/file', 'data:text/plain,hello', 'gopher://127.0.0.1:6379/']) {
      const res = await executeIosBuiltinArgv(['curl', '-s', badProto], { cwd: tmp });
      assert.notEqual(res.exitCode, 0, `expected protocol block for ${badProto}`);
      assert.match(res.stderr.toString('utf8'), /unsupported protocol/i);
    }

    // 2. Default fail-closed SSRF blocking for loopback, unspecified, link-local, and IPv4-mapped IPv6
    const ssrfTargets = [
      `http://127.0.0.1:${port}/`,
      `http://127.2.3.4/`,
      `http://localhost:${port}/`,
      `http://api.localhost:${port}/`,
      `http://0.0.0.0:${port}/`,
      `http://169.254.169.254/latest/meta-data/`,
      `http://[::1]:${port}/`,
      `http://[::]:${port}/`,
      `http://[fe80::1]/`,
      `http://[::ffff:127.0.0.1]:${port}/`,
      `http://[::ffff:169.254.169.254]/`,
    ];
    for (const target of ssrfTargets) {
      const res = await executeIosBuiltinArgv(['curl', '-s', target], { cwd: tmp });
      assert.notEqual(res.exitCode, 0, `expected SSRF block for ${target}`);
      assert.match(res.stderr.toString('utf8'), /blocked SSRF target/i);
    }
    assert.equal(localHits, 0, 'SSRF guard must block before issuing network requests');

    // 3. -L redirect SSRF protection (blocks redirect to loopback or non-http protocol)
    const redirectCalls = [];
    const mockFetchSsrf = async (url) => {
      redirectCalls.push(url);
      if (url === 'https://public.example/to-loopback') {
        return new Response('', { status: 302, headers: { location: `http://127.0.0.1:${port}/secret` } });
      }
      if (url === 'https://public.example/to-file') {
        return new Response('', { status: 302, headers: { location: 'file:///etc/passwd' } });
      }
      return new Response('unexpected', { status: 200 });
    };

    const redirLoopback = await executeIosBuiltinArgv(['curl', '-s', '-L', 'https://public.example/to-loopback'], {
      cwd: tmp,
      curlFetch: mockFetchSsrf,
    });
    assert.notEqual(redirLoopback.exitCode, 0);
    assert.match(redirLoopback.stderr.toString('utf8'), /blocked SSRF target/i);
    assert.deepEqual(redirectCalls, ['https://public.example/to-loopback']);

    const redirFile = await executeIosBuiltinArgv(['curl', '-s', '-L', 'https://public.example/to-file'], {
      cwd: tmp,
      curlFetch: mockFetchSsrf,
    });
    assert.notEqual(redirFile.exitCode, 0);
    assert.match(redirFile.stderr.toString('utf8'), /unsupported protocol/i);

    // 4. -L redirect hop cap (max 5 hops) and cross-origin Authorization stripping
    const seenHeaders = [];
    const mockFetchChain = async (url, init) => {
      seenHeaders.push({ url, auth: init?.headers?.authorization ?? init?.headers?.Authorization ?? null });
      const m = /\/hop\/(\d+)$/.exec(url);
      if (m) {
        const n = Number(m[1]);
        return new Response('', { status: 302, headers: { location: `https://public.example/hop/${n + 1}` } });
      }
      if (url === 'https://public.example/cross-origin') {
        return new Response('', { status: 302, headers: { location: 'https://other.example/final' } });
      }
      return new Response('ok-final', { status: 200 });
    };

    const tooManyHops = await executeIosBuiltinArgv(['curl', '-s', '-L', 'https://public.example/hop/0'], {
      cwd: tmp,
      curlFetch: mockFetchChain,
    });
    assert.equal(tooManyHops.exitCode, 47);
    assert.match(tooManyHops.stderr.toString('utf8'), /Maximum \(5\) redirects followed/);

    seenHeaders.length = 0;
    const crossOriginRes = await executeIosBuiltinArgv(
      ['curl', '-s', '-L', '-H', 'Authorization: Bearer secret', 'https://public.example/cross-origin'],
      { cwd: tmp, curlFetch: mockFetchChain },
    );
    assert.equal(crossOriginRes.exitCode, 0);
    assert.equal(crossOriginRes.stdout.toString('utf8'), 'ok-final');
    assert.equal(seenHeaders[0].auth, 'Bearer secret');
    assert.equal(seenHeaders[1].auth, null);

    // 5. Streaming response body cap (> 16 MiB rejected with exitCode 63)
    const largeRes = await executeIosBuiltinArgv(
      ['curl', '-s', `http://127.0.0.1:${port}/large-chunked`],
      { cwd: tmp, allowLoopbackCurl: true },
    );
    assert.equal(largeRes.exitCode, 63);
    assert.match(largeRes.stderr.toString('utf8'), /exceeded maximum allowed size/i);
  } finally {
    fs.rmSync(tmp, { recursive: true, force: true });
    await new Promise((resolve) => server.close(resolve));
  }
});

test('gzip and tar builtins reject decompression bombs and malformed/out-of-bounds tar headers', async () => {
  const tmp = makeTempWorkspace('gb-ios-archive-sec-');
  try {
    // 1. Gzip decompression bomb (> 32 MiB uncompressed zeros, ~35 KiB compressed)
    const bombPlain = Buffer.alloc(33 * 1024 * 1024, 0);
    const bombGz = zlib.gzipSync(bombPlain);
    fs.writeFileSync(path.join(tmp, 'bomb.gz'), bombGz);

    const gunzipBomb = await executeIosShellScript('gunzip -c bomb.gz', { cwd: tmp });
    assert.equal(gunzipBomb.exitCode, 1);
    assert.match(gunzipBomb.stderr.toString('utf8'), /larger than|maxOutputLength|too large|buffer/i);

    const tarGzBomb = await executeIosShellScript('tar -tzf bomb.gz', { cwd: tmp });
    assert.equal(tarGzBomb.exitCode, 1);
    assert.match(tarGzBomb.stderr.toString('utf8'), /larger than|maxOutputLength|too large|buffer/i);

    // 2. Malformed tar header with negative octal size (-1000 = -512) must not infinite-loop
    const negHeader = Buffer.alloc(512, 0);
    negHeader.write('loop.txt', 0, 'utf8');
    negHeader.write('0000644\0', 100, 'ascii');
    negHeader.write('-0000001000\0', 124, 'ascii');
    negHeader[156] = 0x30;
    negHeader.write('ustar\0', 257, 'ascii');
    fs.writeFileSync(path.join(tmp, 'neg.tar'), Buffer.concat([negHeader, Buffer.alloc(1024, 0)]));

    const negTarRes = await executeIosShellScript('tar -tf neg.tar', { cwd: tmp });
    assert.equal(negTarRes.exitCode, 1);
    assert.match(negTarRes.stderr.toString('utf8'), /invalid octal size/i);

    // 3. Malformed tar header with non-octal size
    const badOctalHeader = Buffer.alloc(512, 0);
    badOctalHeader.write('bad.txt', 0, 'utf8');
    badOctalHeader.write('0000644\0', 100, 'ascii');
    badOctalHeader.write('00000000099\0', 124, 'ascii');
    badOctalHeader[156] = 0x30;
    badOctalHeader.write('ustar\0', 257, 'ascii');
    fs.writeFileSync(path.join(tmp, 'bad-octal.tar'), Buffer.concat([badOctalHeader, Buffer.alloc(1024, 0)]));

    const badOctalRes = await executeIosShellScript('tar -tf bad-octal.tar', { cwd: tmp });
    assert.equal(badOctalRes.exitCode, 1);
    assert.match(badOctalRes.stderr.toString('utf8'), /invalid octal size/i);

    // 4. Truncated / out-of-bounds tar entry size (offset + size > buf.length)
    const oobHeader = Buffer.alloc(512, 0);
    oobHeader.write('oob.txt', 0, 'utf8');
    oobHeader.write('0000644\0', 100, 'ascii');
    oobHeader.write('00000100000\0', 124, 'ascii'); // 32768 bytes, but buffer only has 512 bytes remaining
    oobHeader[156] = 0x30;
    oobHeader.write('ustar\0', 257, 'ascii');
    fs.writeFileSync(path.join(tmp, 'oob.tar'), Buffer.concat([oobHeader, Buffer.alloc(512, 0)]));

    const oobRes = await executeIosShellScript('tar -xf oob.tar', { cwd: tmp });
    assert.equal(oobRes.exitCode, 1);
    assert.match(oobRes.stderr.toString('utf8'), /out of bounds/i);
  } finally {
    fs.rmSync(tmp, { recursive: true, force: true });
  }
});

test('git builtin blocks path traversal, symlink escapes, cyclic symlink branches, and oversized metadata (R54-A1)', async () => {
  const tmp = makeTempWorkspace('gb-ios-git-sec-');
  const outside = makeTempWorkspace('gb-ios-git-outside-');
  try {
    const secretFile = path.join(outside, 'secret.txt');
    fs.writeFileSync(secretFile, 'TOP_SECRET_OUTSIDE_CONTENT\n', 'utf8');
    fs.writeFileSync(path.join(outside, 'leaked-branch'), 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\n', 'utf8');

    const gitDir = path.join(tmp, '.git');
    fs.mkdirSync(path.join(gitDir, 'refs', 'heads'), { recursive: true });
    fs.writeFileSync(path.join(gitDir, 'refs', 'heads', 'main'), '1111111111111111111111111111111111111111\n', 'utf8');
    fs.writeFileSync(path.join(gitDir, 'config'), '[user]\n\tname = SafeUser\n', 'utf8');

    // 1. HEAD ref traversal via `..` outside .git / sandbox
    const relEscape = path.relative(gitDir, secretFile).replace(/\\/g, '/');
    fs.writeFileSync(path.join(gitDir, 'HEAD'), `ref: ${relEscape}\n`, 'utf8');
    for (const cmd of ['git rev-parse HEAD', 'git status', 'git branch']) {
      const res = await executeIosShellScript(cmd, { cwd: tmp });
      assert.equal(res.exitCode, 1, `expected traversal rejection for ${cmd}`);
      assert.match(res.stderr.toString('utf8'), /EACCES|path traversal|unsafe git metadata/i);
      assert.doesNotMatch(res.stdout.toString('utf8'), /TOP_SECRET/);
    }

    // 2. HEAD ref absolute path
    fs.writeFileSync(path.join(gitDir, 'HEAD'), `ref: ${secretFile}\n`, 'utf8');
    const absRefRes = await executeIosShellScript('git rev-parse HEAD', { cwd: tmp });
    assert.equal(absRefRes.exitCode, 1);
    assert.match(absRefRes.stderr.toString('utf8'), /EACCES|unsafe git metadata/i);

    // 3. Symlinked .git/HEAD -> outside secret
    fs.unlinkSync(path.join(gitDir, 'HEAD'));
    fs.symlinkSync(secretFile, path.join(gitDir, 'HEAD'));
    const symHeadRes = await executeIosShellScript('git rev-parse HEAD', { cwd: tmp });
    assert.equal(symHeadRes.exitCode, 1);
    assert.match(symHeadRes.stderr.toString('utf8'), /symbolic link/i);
    assert.doesNotMatch(symHeadRes.stdout.toString('utf8'), /TOP_SECRET/);

    // Restore valid HEAD
    fs.unlinkSync(path.join(gitDir, 'HEAD'));
    fs.writeFileSync(path.join(gitDir, 'HEAD'), 'ref: refs/heads/main\n', 'utf8');

    // 4. Symlinked loose ref .git/refs/heads/main -> outside secret
    fs.unlinkSync(path.join(gitDir, 'refs', 'heads', 'main'));
    fs.symlinkSync(secretFile, path.join(gitDir, 'refs', 'heads', 'main'));
    const symRefRes = await executeIosShellScript('git rev-parse HEAD', { cwd: tmp });
    assert.equal(symRefRes.exitCode, 1);
    assert.match(symRefRes.stderr.toString('utf8'), /symbolic link/i);
    assert.doesNotMatch(symRefRes.stdout.toString('utf8'), /TOP_SECRET/);

    // Restore valid main ref
    fs.unlinkSync(path.join(gitDir, 'refs', 'heads', 'main'));
    fs.writeFileSync(path.join(gitDir, 'refs', 'heads', 'main'), '1111111111111111111111111111111111111111\n', 'utf8');

    // 5. Symlinked .git/config and .git/packed-refs
    fs.unlinkSync(path.join(gitDir, 'config'));
    fs.symlinkSync(secretFile, path.join(gitDir, 'config'));
    const symCfgRes = await executeIosShellScript('git config --list', { cwd: tmp });
    assert.equal(symCfgRes.exitCode, 1);
    assert.match(symCfgRes.stderr.toString('utf8'), /symbolic link/i);

    // Oversized .git/config (> 1 MiB) rejected
    fs.unlinkSync(path.join(gitDir, 'config'));
    fs.writeFileSync(path.join(gitDir, 'config'), `[user]\n\tname = ${'A'.repeat(1024 * 1024 + 128)}\n`, 'utf8');
    const bigCfgRes = await executeIosShellScript('git config --get user.name', { cwd: tmp });
    assert.equal(bigCfgRes.exitCode, 1);
    assert.match(bigCfgRes.stderr.toString('utf8'), /file too large/i);

    fs.symlinkSync(secretFile, path.join(gitDir, 'packed-refs'));
    const symPackedRes = await executeIosShellScript('git branch', { cwd: tmp });
    assert.equal(symPackedRes.exitCode, 1);
    assert.match(symPackedRes.stderr.toString('utf8'), /symbolic link/i);
    fs.unlinkSync(path.join(gitDir, 'packed-refs'));

    // 6. listGitBranches uses lstatSync: ignores cyclic symlink dir & outside symlink dir without crashing/leaking
    fs.symlinkSync(path.join(gitDir, 'refs', 'heads'), path.join(gitDir, 'refs', 'heads', 'loop'));
    fs.symlinkSync(outside, path.join(gitDir, 'refs', 'heads', 'escape-dir'));
    const branchLoopRes = await executeIosShellScript('git branch', { cwd: tmp });
    assert.equal(branchLoopRes.exitCode, 0, branchLoopRes.stderr.toString('utf8'));
    assert.equal(branchLoopRes.stdout.toString('utf8').trim(), '* main');
    assert.doesNotMatch(branchLoopRes.stdout.toString('utf8'), /leaked-branch|loop|escape-dir/);
    fs.unlinkSync(path.join(gitDir, 'refs', 'heads', 'loop'));
    fs.unlinkSync(path.join(gitDir, 'refs', 'heads', 'escape-dir'));

    // 7. listGitBranches depth cap (> 32) and entry count cap (2000)
    let deepDir = path.join(gitDir, 'refs', 'heads');
    for (let i = 0; i < 36; i += 1) {
      deepDir = path.join(deepDir, `d${i}`);
      fs.mkdirSync(deepDir);
    }
    fs.writeFileSync(path.join(deepDir, 'too-deep'), '2222222222222222222222222222222222222222\n', 'utf8');
    const deepRes = await executeIosShellScript('git branch', { cwd: tmp });
    assert.equal(deepRes.exitCode, 0);
    assert.doesNotMatch(deepRes.stdout.toString('utf8'), /too-deep/);

    const packedLines = [];
    for (let i = 0; i < 2100; i += 1) {
      packedLines.push(`3333333333333333333333333333333333333333 refs/heads/b-${String(i).padStart(4, '0')}`);
    }
    fs.writeFileSync(path.join(gitDir, 'packed-refs'), `${packedLines.join('\n')}\n`, 'utf8');
    const capBranchRes = await executeIosShellScript('git branch', { cwd: tmp });
    assert.equal(capBranchRes.exitCode, 0);
    const listedBranches = capBranchRes.stdout.toString('utf8').trim().split('\n');
    assert.equal(listedBranches.length, 2000);
  } finally {
    fs.rmSync(tmp, { recursive: true, force: true });
    fs.rmSync(outside, { recursive: true, force: true });
  }
});

test('curl builtin blocks RFC1918, CGNAT/IMDS, IPv6 ULA/SIIT/6to4/Teredo/NAT64, DNS SSRF, and DNS rebinding (R54-A1)', async () => {
  const tmp = makeTempWorkspace('gb-ios-curl-r54-');
  try {
    // 1. Direct literal & metadata hostname blocks
    const blockedUrls = [
      'http://10.0.0.1/',
      'http://10.255.255.254/',
      'http://172.16.0.1/',
      'http://172.31.255.254/',
      'http://192.168.0.1/',
      'http://192.168.1.100/',
      'http://100.64.0.1/',
      'http://100.100.100.200/latest/meta-data/',
      'http://100.127.255.254/',
      'http://[fc00::1]/',
      'http://[fd00:ec2::254]/latest/meta-data/',
      'http://[::ffff:10.0.0.1]/',
      'http://[::ffff:100.100.100.200]/',
      'http://[::ffff:192.168.1.1]/',
      'http://[::ffff:0:10.0.0.1]/',
      'http://[::ffff:0:169.254.169.254]/',
      'http://[2002:0a00:0001::1]/',
      'http://[2002:7f00:0001::1]/',
      'http://[2001:0000:4136:e378:8000:63bf:3fff:fdd2]/',
      'http://[64:ff9b::169.254.169.254]/',
      'http://[64:ff9b:1::10.0.0.1]/',
      'http://metadata.goog/computeMetadata/v1/',
      'http://metadata.google.internal/',
      'http://metadata.azure.internal/',
    ];

    let transportInvocations = 0;
    const failTransport = () => {
      transportInvocations += 1;
      throw new Error('transport must not be called for blocked targets');
    };

    for (const target of blockedUrls) {
      const res = await executeIosBuiltinArgv(['curl', '-s', target], {
        cwd: tmp,
        curlHttpRequest: failTransport,
        curlHttpsRequest: failTransport,
      });
      assert.notEqual(res.exitCode, 0, `expected SSRF block for ${target}`);
      assert.match(res.stderr.toString('utf8'), /blocked SSRF target/i);
    }
    assert.equal(transportInvocations, 0);

    // 2. DNS resolution checking: reject if ANY returned address is private/IMDS/CGNAT/ULA/NAT64
    const dnsScenarios = [
      [{ address: '10.0.0.8', family: 4 }],
      [{ address: '100.100.100.200', family: 4 }],
      [{ address: 'fd00:ec2::254', family: 6 }],
      [{ address: '::ffff:192.168.1.5', family: 6 }],
      [{ address: '64:ff9b::169.254.169.254', family: 6 }],
      [
        { address: '93.184.216.34', family: 4 },
        { address: '172.16.0.5', family: 4 },
      ],
    ];
    for (const records of dnsScenarios) {
      const res = await executeIosBuiltinArgv(['curl', '-s', 'https://attacker.example/secret'], {
        cwd: tmp,
        curlDnsLookup: async () => records,
        curlHttpRequest: failTransport,
        curlHttpsRequest: failTransport,
      });
      assert.notEqual(res.exitCode, 0);
      assert.match(res.stderr.toString('utf8'), /blocked SSRF target/i);
    }
    assert.equal(transportInvocations, 0);

    // 3. DNS Rebinding defense: custom socket lookup stays pinned to validated IP without re-resolving
    let dnsCalls = 0;
    const rebindingDns = async () => {
      dnsCalls += 1;
      if (dnsCalls === 1) {
        return [{ address: '93.184.216.34', family: 4 }];
      }
      return [{ address: '127.0.0.1', family: 4 }];
    };

    const capturedReqOpts = [];
    const mockHttpsRequest = (reqOptions, cb) => {
      capturedReqOpts.push(reqOptions);
      const req = new EventEmitter();
      req.destroyed = false;
      req.write = () => {};
      req.destroy = () => {
        req.destroyed = true;
      };
      req.end = () => {
        const incoming = new EventEmitter();
        incoming.statusCode = 200;
        incoming.statusMessage = 'OK';
        incoming.headers = { 'content-type': 'text/plain' };
        incoming.rawHeaders = ['Content-Type', 'text/plain'];
        incoming.complete = false;
        incoming.readableEnded = false;
        incoming.pause = () => {};
        incoming.destroy = () => {};
        incoming.resume = () => {
          queueMicrotask(() => {
            incoming.emit('data', Buffer.from('pinned-ok', 'utf8'));
            incoming.complete = true;
            incoming.readableEnded = true;
            incoming.emit('end');
          });
        };
        cb(incoming);
      };
      return req;
    };

    const pinnedRes = await executeIosBuiltinArgv(['curl', '-s', 'https://rebind.example/data'], {
      cwd: tmp,
      curlDnsLookup: rebindingDns,
      curlHttpsRequest: mockHttpsRequest,
    });
    assert.equal(pinnedRes.exitCode, 0, pinnedRes.stderr.toString('utf8'));
    assert.equal(pinnedRes.stdout.toString('utf8'), 'pinned-ok');
    assert.equal(dnsCalls, 1, 'DNS lookup must happen only once per hop');
    assert.equal(capturedReqOpts.length, 1);
    assert.equal(capturedReqOpts[0].hostname, '93.184.216.34');
    assert.equal(capturedReqOpts[0].headers.Host, 'rebind.example');
    assert.equal(capturedReqOpts[0].servername, 'rebind.example');

    // Verify custom lookup never re-invokes DNS and stays pinned to 93.184.216.34
    await new Promise((resolve, reject) => {
      capturedReqOpts[0].lookup('rebind.example', {}, (err, addr, fam) => {
        if (err) reject(err);
        else {
          assert.equal(addr, '93.184.216.34');
          assert.equal(fam, 4);
          resolve();
        }
      });
    });
    await new Promise((resolve, reject) => {
      capturedReqOpts[0].lookup('rebind.example', { all: true }, (err, list) => {
        if (err) reject(err);
        else {
          assert.deepEqual(list, [{ address: '93.184.216.34', family: 4 }]);
          resolve();
        }
      });
    });
    assert.equal(dnsCalls, 1, 'custom socket lookup must never invoke DNS again');

    // 4. Redirect hop DNS validation: hop 1 public -> hop 2 resolves to Alibaba IMDS 100.100.100.200
    const hopTargets = [];
    const mockRedirectTransport = (reqOptions, cb) => {
      hopTargets.push(reqOptions.headers.Host);
      const req = new EventEmitter();
      req.destroyed = false;
      req.write = () => {};
      req.destroy = () => {
        req.destroyed = true;
      };
      req.end = () => {
        const incoming = new EventEmitter();
        incoming.statusCode = 302;
        incoming.statusMessage = 'Found';
        incoming.rawHeaders = ['Location', 'https://hop2-imds.example/meta'];
        incoming.headers = { location: 'https://hop2-imds.example/meta' };
        incoming.pause = () => {};
        incoming.destroy = () => {};
        cb(incoming);
      };
      return req;
    };

    const hopDnsRes = await executeIosBuiltinArgv(['curl', '-s', '-L', 'https://hop1-public.example/start'], {
      cwd: tmp,
      curlDnsLookup: async (host) => {
        if (host === 'hop1-public.example') return [{ address: '93.184.216.34', family: 4 }];
        if (host === 'hop2-imds.example') return [{ address: '100.100.100.200', family: 4 }];
        throw new Error(`unexpected lookup: ${host}`);
      },
      curlHttpsRequest: mockRedirectTransport,
    });
    assert.notEqual(hopDnsRes.exitCode, 0);
    assert.match(hopDnsRes.stderr.toString('utf8'), /blocked SSRF target/i);
    assert.deepEqual(hopTargets, ['hop1-public.example']);
  } finally {
    fs.rmSync(tmp, { recursive: true, force: true });
  }
});

test('python builtin scrubs all sensitive host env keys aligned with node sandbox policy (R54-A1)', async () => {
  const tmp = makeTempWorkspace('gb-ios-py-env-');
  const token = 'rpc-secret-r54';
  let capturedEnv = null;
  const server = http.createServer((req, res) => {
    const chunks = [];
    req.on('data', (c) => chunks.push(c));
    req.on('end', () => {
      const payload = JSON.parse(Buffer.concat(chunks).toString('utf8') || '{}');
      capturedEnv = payload.env;
      res.writeHead(200, { 'content-type': 'application/json' });
      res.end(JSON.stringify({ ok: true, available: true, exitCode: 0, stdout: 'ok\n', stderr: '' }));
    });
  });
  await new Promise((resolve) => server.listen(0, '127.0.0.1', resolve));
  const { port } = server.address();

  try {
    const res = await executeIosBuiltinArgv(['python3', '-c', 'print(1)'], {
      cwd: tmp,
      env: {
        IOS_NATIVE_RPC_PORT: String(port),
        IOS_NATIVE_RPC_TOKEN: token,
        IOS_SUPERVISOR_TOKEN: 'sup-tok',
        GRASSBAG_IOS_SUPERVISOR_TOKEN: 'gb-sup-tok',
        GRASSBAG_SYNC_TOKEN: 'sync-tok',
        GBRIDGE_AUTH_TOKEN: 'gb-auth',
        GBRIDGE_PORT: '7777',
        OPENAI_API_KEY: 'sk-123',
        SIGNING_KEY: 'sig-123',
        APP_SECRET: 'sec-123',
        DB_PASSWORD: 'pwd-123',
        SESSION_COOKIE: 'cookie-123',
        AWS_CREDENTIAL: 'cred-123',
        PYTHONHOME: '/bad/home',
        PYTHONPATH: '/bad/path',
        DYLD_INSERT_LIBRARIES: '/bad/lib.dylib',
        DYLD_FRAMEWORK_PATH: '/bad/fw',
        LD_PRELOAD: '/bad/preload.so',
        SAFE_APP_MODE: 'production',
        CUSTOM_USER_VAR: 'allowed-value',
      },
    });
    assert.equal(res.exitCode, 0);
    assert.equal(capturedEnv.SAFE_APP_MODE, 'production');
    assert.equal(capturedEnv.CUSTOM_USER_VAR, 'allowed-value');
    for (const blockedKey of [
      'IOS_NATIVE_RPC_PORT',
      'IOS_NATIVE_RPC_TOKEN',
      'IOS_SUPERVISOR_TOKEN',
      'GRASSBAG_IOS_SUPERVISOR_TOKEN',
      'GRASSBAG_SYNC_TOKEN',
      'GBRIDGE_AUTH_TOKEN',
      'GBRIDGE_PORT',
      'OPENAI_API_KEY',
      'SIGNING_KEY',
      'APP_SECRET',
      'DB_PASSWORD',
      'SESSION_COOKIE',
      'AWS_CREDENTIAL',
      'PYTHONHOME',
      'PYTHONPATH',
      'DYLD_INSERT_LIBRARIES',
      'DYLD_FRAMEWORK_PATH',
      'LD_PRELOAD',
    ]) {
      assert.equal(capturedEnv[blockedKey], undefined, `expected sensitive key to be scrubbed: ${blockedKey}`);
    }
  } finally {
    fs.rmSync(tmp, { recursive: true, force: true });
    await new Promise((resolve) => server.close(resolve));
  }
});

test('node output cap, tar -c archive limits, and bounded file reads prevent OOM (R54-A1)', async () => {
  const tmp = makeTempWorkspace('gb-ios-oom-r54-');
  try {
    // 1. node stdout & stderr output caps (including -p and multi-byte UTF-8)
    const nodeOutCap = await executeIosBuiltinArgv(
      ['node', '-e', `for (let i = 0; i < 400; i++) console.log('A'.repeat(10000));`],
      { cwd: tmp },
    );
    assert.equal(nodeOutCap.exitCode, 0);
    assert.match(nodeOutCap.stdout.toString('utf8'), /输出已截断|output truncated/);
    assert.ok(nodeOutCap.stdout.length <= 2 * 1024 * 1024 + 256);

    const nodeErrCap = await executeIosBuiltinArgv(
      ['node', '-e', `for (let i = 0; i < 20; i++) console.error('E'.repeat(1024));`],
      { cwd: tmp, nodeMaxOutputBytes: 4096 },
    );
    assert.equal(nodeErrCap.exitCode, 0);
    assert.match(nodeErrCap.stderr.toString('utf8'), /输出已截断|output truncated/);
    assert.ok(nodeErrCap.stderr.length <= 4096 + 256);

    const nodeUtf8Cap = await executeIosBuiltinArgv(
      ['node', '-p', `'汉'.repeat(2000)`],
      { cwd: tmp, nodeMaxOutputBytes: 100 },
    );
    assert.equal(nodeUtf8Cap.exitCode, 0);
    assert.match(nodeUtf8Cap.stdout.toString('utf8'), /输出已截断|output truncated/);
    assert.equal(nodeUtf8Cap.stdout.toString('utf8').includes('\uFFFD'), false);

    // 2. tar -c total archive bytes cap & entry count cap
    fs.mkdirSync(path.join(tmp, 'bigdir'));
    fs.writeFileSync(path.join(tmp, 'bigdir', 'f1.bin'), Buffer.alloc(6000, 0x41));
    fs.writeFileSync(path.join(tmp, 'bigdir', 'f2.bin'), Buffer.alloc(6000, 0x42));
    const tarSizeCap = await executeIosShellScript('tar -cf out.tar bigdir', {
      cwd: tmp,
      tarMaxTotalBytes: 8192,
    });
    assert.equal(tarSizeCap.exitCode, 1);
    assert.match(tarSizeCap.stderr.toString('utf8'), /exceeds maximum allowed size/i);

    fs.mkdirSync(path.join(tmp, 'manydir'));
    for (let i = 0; i < 12; i += 1) {
      fs.writeFileSync(path.join(tmp, 'manydir', `f${i}.txt`), 'x', 'utf8');
    }
    const tarEntryCap = await executeIosShellScript('tar -cf many.tar manydir', {
      cwd: tmp,
      tarMaxEntries: 5,
    });
    assert.equal(tarEntryCap.exitCode, 1);
    assert.match(tarEntryCap.stderr.toString('utf8'), /exceeds maximum entry count/i);

    // 3. Unified bounded file read across cat/head/tail/grep/sed/sort/wc/uniq/cut/tr/diff/node
    fs.writeFileSync(path.join(tmp, 'oversized.txt'), `${'line-content-1234567890\n'.repeat(400)}`, 'utf8');
    fs.writeFileSync(path.join(tmp, 'small.txt'), 'hello world\n', 'utf8');
    fs.writeFileSync(path.join(tmp, 'half1.txt'), 'a'.repeat(3000), 'utf8');
    fs.writeFileSync(path.join(tmp, 'half2.txt'), 'b'.repeat(3000), 'utf8');

    const boundedCommands = [
      'cat oversized.txt',
      'cat half1.txt half2.txt',
      'head -n 5 oversized.txt',
      'tail -n 5 oversized.txt',
      'grep line oversized.txt',
      'sed "s/line/LINE/" oversized.txt',
      'sed -i "s/line/LINE/" oversized.txt',
      'sort oversized.txt',
      'wc -l oversized.txt',
      'uniq oversized.txt',
      'cut -d - -f 1 oversized.txt',
      'tr a-z A-Z < oversized.txt',
      'diff small.txt oversized.txt',
      'node oversized.txt',
    ];
    for (const cmd of boundedCommands) {
      const res = await executeIosShellScript(cmd, { cwd: tmp, maxFileReadBytes: 4096 });
      assert.equal(res.exitCode, 1, `expected bounded file read rejection for: ${cmd}`);
      assert.match(res.stderr.toString('utf8'), /file too large/i, `missing size error for: ${cmd}`);
    }

    // Small files still succeed under the same limit
    const smallOk = await executeIosShellScript('cat small.txt | tr a-z A-Z', {
      cwd: tmp,
      maxFileReadBytes: 4096,
    });
    assert.equal(smallOk.exitCode, 0);
    assert.equal(smallOk.stdout.toString('utf8'), 'HELLO WORLD\n');
  } finally {
    fs.rmSync(tmp, { recursive: true, force: true });
  }
});
