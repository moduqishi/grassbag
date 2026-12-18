import test from 'node:test';
import assert from 'node:assert/strict';
import crypto from 'node:crypto';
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

    // curl (GET, HEAD, POST with headers & data, -o output)
    const curlPost = await executeIosShellScript(
      `curl -s -X POST -H "X-Test: neon" -d "payload" --max-time 5 http://127.0.0.1:${port}/echo | jq -r '.body'`,
      { cwd: tmp },
    );
    assert.equal(curlPost.exitCode, 0);
    assert.equal(curlPost.stdout.toString('utf8').trim(), 'payload');

    const curlHead = await executeIosShellScript(`curl -s -I http://127.0.0.1:${port}/ping`, { cwd: tmp });
    assert.match(curlHead.stdout.toString('utf8'), /HTTP\/1\.1 200/);

    const curlOut = await executeIosShellScript(
      `curl -s -o downloaded.txt http://127.0.0.1:${port}/ping && cat downloaded.txt`,
      { cwd: tmp },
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
