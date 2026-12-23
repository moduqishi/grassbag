/**
 * Pure-JS Built-in Unix & Developer Command Suite for iOS NodeMobile-only Mode
 * (`ios-builtin-commands.mjs`)
 *
 * Zero external dependencies (Node.js 24 built-ins only: fs, path, crypto, zlib, os, vm, fetch).
 * All filesystem operations are strictly confined to allowed sandbox / workspace roots.
 */
import crypto from 'node:crypto';
import dns from 'node:dns';
import fs from 'node:fs';
import http from 'node:http';
import https from 'node:https';
import os from 'node:os';
import path from 'node:path';
import vm from 'node:vm';
import zlib from 'node:zlib';
import { guestPathToHost } from './ios-path-map.mjs';
import {
  ShellSyntaxError,
  expandWord,
  extractShellCommand,
  parseShell,
} from './ios-shell-parser.mjs';
import { createNativeRgChildProcess } from './ios-shim.mjs';

export const IOS_BUILTIN_GROUPS = Object.freeze({
  shell: ['sh', 'bash', 'cd', 'pwd', 'export', 'unset', 'true', 'false', 'test', '['],
  discovery: ['ls', 'tree', 'find', 'stat', 'du', 'realpath', 'dirname', 'basename', 'readlink'],
  files: ['cat', 'head', 'tail', 'touch', 'mkdir', 'cp', 'mv', 'rm', 'tee', 'chmod'],
  text: ['rg', 'grep', 'egrep', 'fgrep', 'wc', 'sort', 'uniq', 'cut', 'tr', 'sed', 'awk', 'diff', 'xargs', 'jq'],
  system: ['echo', 'printf', 'env', 'which', 'command', 'uname', 'date', 'whoami', 'hostname', 'help', 'builtins'],
  encoding: ['base64', 'shasum', 'sha256sum', 'sha1sum', 'md5sum'],
  archive: ['gzip', 'gunzip', 'zcat', 'tar'],
  devnet: ['curl', 'node', 'python', 'python3', 'git'],
});

export const SHELL_INTRINSICS = new Set(['cd', 'pwd', 'export', 'unset', 'true', 'false', 'test', '[']);

export const ALL_BUILTIN_COMMANDS = Object.freeze(
  Array.from(new Set(Object.values(IOS_BUILTIN_GROUPS).flat())).sort(),
);

export function isBuiltinCommand(command) {
  if (!command || typeof command !== 'string') return false;
  const base = path.posix.basename(command.replace(/\\/g, '/'));
  return ALL_BUILTIN_COMMANDS.includes(base);
}

export function formatBuiltinHelpText() {
  return [
    'GrassBag iOS 极简环境（NodeMobile-only）已配齐内建指令集：',
    `  Shell 控制  : ${IOS_BUILTIN_GROUPS.shell.join(', ')}`,
    `  目录与检索  : ${IOS_BUILTIN_GROUPS.discovery.join(', ')}`,
    `  文件操作    : ${IOS_BUILTIN_GROUPS.files.join(', ')}`,
    `  文本与 JSON : ${IOS_BUILTIN_GROUPS.text.join(', ')}`,
    `  系统与环境  : ${IOS_BUILTIN_GROUPS.system.join(', ')}`,
    `  编码与校验  : ${IOS_BUILTIN_GROUPS.encoding.join(', ')}`,
    `  压缩与归档  : ${IOS_BUILTIN_GROUPS.archive.join(', ')}`,
    `  网络与开发  : ${IOS_BUILTIN_GROUPS.devnet.join(', ')}`,
    '  Shell 语法  : 单/双引号、反斜杠转义、$VAR/${VAR}、管道 |、重定向 > >> 2>&1 /dev/null、链式 && || ;',
  ].join('\n');
}

export function formatUnsupportedCommandMessage(cmdName, disabledNotice) {
  const notice =
    disabledNotice ||
    '当前版本为轻量化模式（已默认关闭 iSH），如需终端命令请连接远程主机';
  return [
    `${notice}`,
    `未内建命令: ${cmdName}（如 gcc/clang/docker/apk 等重型原生二进制请连接远程主机执行）`,
    `已支持内建常用命令（运行 help 查看分类）：${ALL_BUILTIN_COMMANDS.join(', ')}`,
  ].join('\n');
}

// ============================================================================
// Sandbox Path Confinement & Security Helpers
// ============================================================================

export class SandboxPathError extends Error {
  constructor(message) {
    super(message);
    this.name = 'SandboxPathError';
    this.code = 'EACCES';
  }
}

function safeRealpath(p) {
  try {
    return fs.realpathSync(p);
  } catch {
    return path.resolve(p);
  }
}

/**
 * Resolve the canonical path of `targetPath`, resolving symlinks on the deepest existing ancestor.
 */
function canonicalizePath(targetPath) {
  const abs = path.resolve(targetPath);
  const trailing = [];
  let cur = abs;
  while (true) {
    try {
      const real = fs.realpathSync(cur);
      return trailing.length > 0 ? path.join(real, ...trailing.reverse()) : real;
    } catch {
      const parent = path.dirname(cur);
      if (parent === cur) {
        return abs;
      }
      trailing.push(path.basename(cur));
      cur = parent;
    }
  }
}

function buildAllowedRoots(initialCwd, env = {}, explicitRoots = null) {
  const roots = new Set();
  const addRoot = (raw) => {
    if (!raw || typeof raw !== 'string') return;
    const real = canonicalizePath(raw);
    if (real && real !== '/') {
      roots.add(real);
    }
  };
  if (Array.isArray(explicitRoots) && explicitRoots.length > 0) {
    for (const r of explicitRoots) addRoot(r);
  } else {
    addRoot(initialCwd || process.cwd());
    addRoot(env.GRASSBAG_IOS_HOST_HOME || process.env.GRASSBAG_IOS_HOST_HOME);
    addRoot(env.DSH_IOS_DOCUMENTS || process.env.DSH_IOS_DOCUMENTS);
    addRoot(env.GRASSBAG_IOS_SHARED_TMP || process.env.GRASSBAG_IOS_SHARED_TMP);
  }
  return [...roots];
}

function isWithinAllowedRoots(canonicalTarget, allowedRoots) {
  for (const root of allowedRoots) {
    if (canonicalTarget === root || canonicalTarget.startsWith(`${root}${path.sep}`)) {
      return true;
    }
  }
  return false;
}

function isProtectedRoot(canonicalTarget, allowedRoots) {
  if (canonicalTarget === '/' || canonicalTarget === '') return true;
  for (const root of allowedRoots) {
    if (canonicalTarget === root) return true;
  }
  return false;
}

function mapGuestIfConfigured(rawPath, env) {
  if (!rawPath.startsWith('/')) return rawPath;
  const hasGuestMounts = Boolean(
    env.GRASSBAG_IOS_HOST_HOME ||
      process.env.GRASSBAG_IOS_HOST_HOME ||
      env.DSH_IOS_DOCUMENTS ||
      process.env.DSH_IOS_DOCUMENTS ||
      env.GRASSBAG_IOS_SHARED_TMP ||
      process.env.GRASSBAG_IOS_SHARED_TMP,
  );
  if (!hasGuestMounts) return rawPath;
  if (
    rawPath === '/root' ||
    rawPath.startsWith('/root/') ||
    rawPath === '/var/grassbag/documents' ||
    rawPath.startsWith('/var/grassbag/documents/') ||
    rawPath === '/tmp/grassbag-shared' ||
    rawPath.startsWith('/tmp/grassbag-shared/')
  ) {
    return guestPathToHost(rawPath);
  }
  return rawPath;
}

function resolveSafePath(rawPath, state, { allowDevNull = false } = {}) {
  const input = String(rawPath ?? '');
  if (allowDevNull && input === '/dev/null') {
    return '/dev/null';
  }
  let expanded = input;
  if (expanded === '~' || expanded.startsWith('~/')) {
    const home = state.allowedRoots[0] || state.cwd;
    expanded = expanded === '~' ? home : path.join(home, expanded.slice(2));
  }
  const mapped = mapGuestIfConfigured(expanded, state.env);
  const candidate = path.isAbsolute(mapped) ? mapped : path.resolve(state.cwd, mapped);
  const canonical = canonicalizePath(candidate);
  if (!isWithinAllowedRoots(canonical, state.allowedRoots)) {
    throw new SandboxPathError(`EACCES: permission denied (outside sandbox root): ${rawPath}`);
  }
  return canonical;
}

const MAX_SYMLINK_DEPTH = 40;

/**
 * Resolve a path without dereferencing its final segment: only the parent directory
 * is canonicalized via realpathSync and verified against `state.allowedRoots`.
 * Allows safely operating on symlinks themselves without following them outside the sandbox.
 */
function resolveSafeLinkPath(rawPath, state) {
  const input = String(rawPath ?? '');
  let expanded = input;
  if (expanded === '~' || expanded.startsWith('~/')) {
    const home = state.allowedRoots[0] || state.cwd;
    expanded = expanded === '~' ? home : path.join(home, expanded.slice(2));
  }
  const mapped = mapGuestIfConfigured(expanded, state.env);
  const candidate = path.isAbsolute(mapped) ? path.resolve(mapped) : path.resolve(state.cwd, mapped);
  const parent = path.dirname(candidate);
  const base = path.basename(candidate);
  let parentCanonical;
  try {
    parentCanonical = fs.realpathSync(parent);
  } catch {
    parentCanonical = canonicalizePath(parent);
  }
  const resolved = base ? path.join(parentCanonical, base) : parentCanonical;
  const parentAllowed = isWithinAllowedRoots(parentCanonical, state.allowedRoots);
  const isExactAllowedRoot = state.allowedRoots.includes(resolved);
  if ((!parentAllowed && !isExactAllowedRoot) || !isWithinAllowedRoots(resolved, state.allowedRoots)) {
    throw new SandboxPathError(`EACCES: permission denied (outside sandbox root): ${rawPath}`);
  }
  return resolved;
}

/**
 * Follow a symlink chain (including dangling or relative symlinks) and verify
 * every hop stays inside `state.allowedRoots`.
 */
function assertSymlinkChainWithinSandbox(linkPath, state, rawLabel) {
  let current = linkPath;
  for (let depth = 0; depth < MAX_SYMLINK_DEPTH; depth += 1) {
    let st;
    try {
      st = fs.lstatSync(current);
    } catch (err) {
      if (err && err.code === 'ENOENT') {
        const canonical = canonicalizePath(current);
        if (!isWithinAllowedRoots(canonical, state.allowedRoots)) {
          throw new SandboxPathError(`EACCES: permission denied (symlink target outside sandbox root): ${rawLabel}`);
        }
        return canonical;
      }
      throw err;
    }
    if (!st.isSymbolicLink()) {
      const canonical = canonicalizePath(current);
      if (!isWithinAllowedRoots(canonical, state.allowedRoots)) {
        throw new SandboxPathError(`EACCES: permission denied (symlink target outside sandbox root): ${rawLabel}`);
      }
      return canonical;
    }
    const rawTarget = fs.readlinkSync(current);
    const nextCandidate = path.isAbsolute(rawTarget)
      ? path.resolve(rawTarget)
      : path.resolve(path.dirname(current), rawTarget);
    const nextParentCanonical = canonicalizePath(path.dirname(nextCandidate));
    const nextBase = path.basename(nextCandidate);
    const nextResolved = nextBase ? path.join(nextParentCanonical, nextBase) : nextParentCanonical;
    const nextCanonical = canonicalizePath(nextCandidate);
    if (
      !isWithinAllowedRoots(nextCanonical, state.allowedRoots) ||
      (!isWithinAllowedRoots(nextParentCanonical, state.allowedRoots) && !state.allowedRoots.includes(nextResolved))
    ) {
      throw new SandboxPathError(`EACCES: permission denied (symlink target outside sandbox root): ${rawLabel}`);
    }
    current = nextResolved;
  }
  throw new SandboxPathError(`EACCES: permission denied (too many symbolic link levels): ${rawLabel}`);
}

function expandAndResolveCandidate(rawPath, state) {
  const input = String(rawPath ?? '');
  let expanded = input;
  if (expanded === '~' || expanded.startsWith('~/')) {
    const home = state.allowedRoots[0] || state.cwd;
    expanded = expanded === '~' ? home : path.join(home, expanded.slice(2));
  }
  const mapped = mapGuestIfConfigured(expanded, state.env);
  return path.isAbsolute(mapped) ? path.resolve(mapped) : path.resolve(state.cwd, mapped);
}

/**
 * Walk a directory path segment-by-segment from root to target, validating every
 * existing ancestor and the final target so that neither valid nor dangling
 * symlinks can escape `state.allowedRoots`.
 */
function validateSafeDirectoryPath(rawPath, state, rawLabel = rawPath) {
  const candidate = expandAndResolveCandidate(rawPath, state);
  const parsedRoot = path.parse(candidate).root || path.sep;
  const rel = path.relative(parsedRoot, candidate);
  const segments = rel ? rel.split(path.sep).filter(Boolean) : [];

  let current = parsedRoot;
  for (let i = 0; i < segments.length; i += 1) {
    const next = path.join(current, segments[i]);
    let st;
    try {
      st = fs.lstatSync(next);
    } catch (err) {
      if (err && (err.code === 'ENOENT' || err.code === 'ENOTDIR')) {
        current = path.join(current, ...segments.slice(i));
        break;
      }
      throw err;
    }

    if (st.isSymbolicLink()) {
      if (isWithinAllowedRoots(current, state.allowedRoots)) {
        current = assertSymlinkChainWithinSandbox(next, state, rawLabel);
      } else {
        try {
          current = fs.realpathSync(next);
        } catch {
          current = path.join(next, ...segments.slice(i + 1));
          break;
        }
      }
    } else {
      current = next;
    }
  }

  const canonical = canonicalizePath(current);
  if (!isWithinAllowedRoots(canonical, state.allowedRoots)) {
    throw new SandboxPathError(`EACCES: permission denied (outside sandbox root): ${rawLabel}`);
  }
  return canonical;
}

/**
 * Validate a write/overwrite destination path:
 * 1. Parent directory realpath (and all existing ancestors) must be within `state.allowedRoots`.
 * 2. Target must not be a protected root.
 * 3. If target already exists as a symlink, reject if `rejectAnySymlink` is set
 *    or if the symlink target (including dangling links) escapes the sandbox or hits a protected root.
 */
function validateSafeWriteTarget(targetPath, state, rawLabel, { rejectAnySymlink = false } = {}) {
  const candidate = expandAndResolveCandidate(targetPath, state);
  const parentDir = path.dirname(candidate);
  if (!state.allowedRoots.includes(canonicalizePath(candidate))) {
    validateSafeDirectoryPath(parentDir, state, rawLabel);
  }
  const safeTarget = resolveSafeLinkPath(targetPath, state);
  if (isProtectedRoot(safeTarget, state.allowedRoots)) {
    throw new SandboxPathError(`EACCES: refusing to overwrite protected root: ${rawLabel}`);
  }
  let st = null;
  try {
    st = fs.lstatSync(safeTarget);
  } catch (err) {
    if (!err || err.code !== 'ENOENT') throw err;
  }
  if (st && st.isSymbolicLink()) {
    if (rejectAnySymlink) {
      throw new SandboxPathError(`EACCES: refusing to overwrite symbolic link: ${rawLabel}`);
    }
    const finalTarget = assertSymlinkChainWithinSandbox(safeTarget, state, rawLabel);
    if (isProtectedRoot(finalTarget, state.allowedRoots)) {
      throw new SandboxPathError(`EACCES: refusing to overwrite protected root: ${rawLabel}`);
    }
  }
  return safeTarget;
}

function formatHumanSize(bytes) {
  if (bytes < 1024) return `${bytes}B`;
  const units = ['K', 'M', 'G', 'T'];
  let val = bytes / 1024;
  let u = 0;
  while (val >= 1024 && u < units.length - 1) {
    val /= 1024;
    u += 1;
  }
  return `${val >= 10 ? val.toFixed(0) : val.toFixed(1)}${units[u]}`;
}

function formatModeString(stat) {
  const typeChar = stat.isDirectory()
    ? 'd'
    : stat.isSymbolicLink()
      ? 'l'
      : stat.isFIFO()
        ? 'p'
        : stat.isSocket()
          ? 's'
          : '-';
  const m = stat.mode & 0o777;
  const bits = [
    m & 0o400 ? 'r' : '-',
    m & 0o200 ? 'w' : '-',
    m & 0o100 ? 'x' : '-',
    m & 0o040 ? 'r' : '-',
    m & 0o020 ? 'w' : '-',
    m & 0o010 ? 'x' : '-',
    m & 0o004 ? 'r' : '-',
    m & 0o002 ? 'w' : '-',
    m & 0o001 ? 'x' : '-',
  ];
  return `${typeChar}${bits.join('')}`;
}

function globToRegExp(pattern, caseInsensitive = false) {
  let re = '^';
  for (let i = 0; i < pattern.length; i += 1) {
    const ch = pattern[i];
    if (ch === '*') {
      re += '.*';
    } else if (ch === '?') {
      re += '.';
    } else if (ch === '[') {
      const end = pattern.indexOf(']', i + 1);
      if (end > i + 1) {
        let cls = pattern.slice(i + 1, end);
        if (cls.startsWith('!')) cls = `^${cls.slice(1)}`;
        re += `[${cls}]`;
        i = end;
      } else {
        re += '\\[';
      }
    } else if (/[.+^${}()|\\]/.test(ch)) {
      re += `\\${ch}`;
    } else {
      re += ch;
    }
  }
  re += '$';
  return new RegExp(re, caseInsensitive ? 'i' : '');
}

function expandUnquotedGlob(pattern, state) {
  const dirPart = path.dirname(pattern);
  const basePart = path.basename(pattern);
  if (dirPart.includes('*') || dirPart.includes('?')) {
    return [pattern];
  }
  try {
    const dirAbs = resolveSafePath(dirPart === '.' ? state.cwd : dirPart, state);
    const re = globToRegExp(basePart, false);
    const entries = fs.readdirSync(dirAbs).filter((name) => {
      if (name.startsWith('.') && !basePart.startsWith('.')) return false;
      return re.test(name);
    });
    if (entries.length === 0) return [pattern];
    entries.sort();
    return entries.map((name) => (dirPart === '.' ? name : path.posix.join(dirPart, name)));
  } catch {
    return [pattern];
  }
}

function makeResult(exitCode = 0, stdout = '', stderr = '') {
  return {
    exitCode,
    stdout: Buffer.isBuffer(stdout) ? stdout : Buffer.from(String(stdout), 'utf8'),
    stderr: Buffer.isBuffer(stderr) ? stderr : Buffer.from(String(stderr), 'utf8'),
  };
}

function splitLinesPreserve(text) {
  if (!text) return [];
  const lines = text.split('\n');
  if (lines.length > 0 && lines[lines.length - 1] === '') {
    lines.pop();
  }
  return lines;
}

const MAX_BUILTIN_READ_FILE_BYTES = 16 * 1024 * 1024; // 16 MiB per command input budget
const READ_FILE_CHUNK_BYTES = 64 * 1024;

function isPathWithinBase(canonicalTarget, canonicalBase) {
  return canonicalTarget === canonicalBase || canonicalTarget.startsWith(`${canonicalBase}${path.sep}`);
}

function createFileTooLargeError(label, actualOrLimitBytes, maxBytes, detail = '') {
  const suffix = detail ? ` (${detail})` : '';
  const err = new Error(
    `file too large${suffix}: ${label} exceeds maximum allowed read size (${maxBytes} bytes, got >= ${actualOrLimitBytes} bytes)`,
  );
  err.code = 'EFBIG';
  return err;
}

/**
 * Bounded synchronous file read primitive to prevent iOS Jetsam OOM on large or special files.
 */
function readFileBoundedBuffer(absPath, maxBytes = MAX_BUILTIN_READ_FILE_BYTES, { noFollow = false, label = absPath } = {}) {
  const limit = Math.max(0, Math.floor(maxBytes));
  const openFlags = fs.constants.O_RDONLY | (noFollow && fs.constants.O_NOFOLLOW ? fs.constants.O_NOFOLLOW : 0);
  let fd;
  try {
    fd = fs.openSync(absPath, openFlags);
  } catch (err) {
    if (noFollow && err && (err.code === 'ELOOP' || err.code === 'EMLINK')) {
      throw new SandboxPathError(`EACCES: refusing symbolic link: ${label}`);
    }
    throw err;
  }
  try {
    const st = fs.fstatSync(fd);
    if (st.isDirectory()) {
      const dirErr = new Error(`EISDIR: illegal operation on a directory, read: ${label}`);
      dirErr.code = 'EISDIR';
      throw dirErr;
    }
    if (st.isFile() && st.size > limit) {
      throw createFileTooLargeError(label, st.size, limit);
    }
    const chunks = [];
    let total = 0;
    const scratchSize = Math.min(READ_FILE_CHUNK_BYTES, Math.max(1024, limit + 1));
    const scratch = Buffer.allocUnsafe(scratchSize);
    while (true) {
      const remaining = limit - total;
      const toRead = Math.min(scratch.length, remaining + 1);
      const bytesRead = fs.readSync(fd, scratch, 0, toRead, null);
      if (bytesRead <= 0) break;
      if (total + bytesRead > limit) {
        throw createFileTooLargeError(label, total + bytesRead, limit);
      }
      chunks.push(Buffer.from(scratch.subarray(0, bytesRead)));
      total += bytesRead;
    }
    return total === 0 ? Buffer.alloc(0) : Buffer.concat(chunks, total);
  } finally {
    fs.closeSync(fd);
  }
}

function readFileBoundedUtf8(absPath, maxBytes = MAX_BUILTIN_READ_FILE_BYTES, opts = {}) {
  return readFileBoundedBuffer(absPath, maxBytes, opts).toString('utf8');
}

function readInputBuffers(files, stdinBuf, state, cmdName) {
  const maxBytes = state.maxFileReadBytes || MAX_BUILTIN_READ_FILE_BYTES;
  if (files.length === 0) {
    if (stdinBuf.length > maxBytes) {
      throw createFileTooLargeError(`${cmdName} <stdin>`, stdinBuf.length, maxBytes);
    }
    return [{ name: '-', buf: stdinBuf }];
  }
  const out = [];
  let cumulativeBytes = 0;
  for (const f of files) {
    if (f === '-') {
      if (cumulativeBytes + stdinBuf.length > maxBytes) {
        throw createFileTooLargeError(`${cmdName} <stdin>`, cumulativeBytes + stdinBuf.length, maxBytes);
      }
      cumulativeBytes += stdinBuf.length;
      out.push({ name: '-', buf: stdinBuf });
    } else {
      const abs = resolveSafePath(f, state, { allowDevNull: true });
      if (abs === '/dev/null') {
        out.push({ name: f, buf: Buffer.alloc(0) });
      } else {
        const remaining = maxBytes - cumulativeBytes;
        const buf = readFileBoundedBuffer(abs, remaining, { label: f });
        cumulativeBytes += buf.length;
        out.push({ name: f, buf });
      }
    }
  }
  return out;
}

// ============================================================================
// 1. Shell Builtins (cd, pwd, export, unset, true, false, test / [)
// ============================================================================

function cmdCd(args, state) {
  let target = args[0];
  if (!target || target === '~') {
    target = state.allowedRoots[0] || state.cwd;
  } else if (target === '-') {
    target = state.env.OLDPWD || state.cwd;
  }
  const abs = resolveSafePath(target, state);
  const st = fs.statSync(abs);
  if (!st.isDirectory()) {
    return makeResult(1, '', `cd: not a directory: ${target}\n`);
  }
  state.env.OLDPWD = state.cwd;
  state.cwd = abs;
  state.env.PWD = abs;
  return makeResult(0, args[0] === '-' ? `${abs}\n` : '');
}

function cmdPwd(_args, state) {
  return makeResult(0, `${state.cwd}\n`);
}

function cmdExport(args, state) {
  if (args.length === 0 || (args.length === 1 && args[0] === '-p')) {
    const lines = Object.keys(state.env)
      .sort()
      .map((k) => `export ${k}=${JSON.stringify(String(state.env[k]))}\n`);
    return makeResult(0, lines.join(''));
  }
  for (const arg of args) {
    if (arg === '-p') continue;
    const eq = arg.indexOf('=');
    if (eq > 0) {
      const k = arg.slice(0, eq);
      const v = arg.slice(eq + 1);
      state.env[k] = v;
    } else if (/^[A-Za-z_][A-Za-z0-9_]*$/.test(arg)) {
      if (!(arg in state.env)) state.env[arg] = '';
    }
  }
  return makeResult(0);
}

function cmdUnset(args, state) {
  for (const arg of args) {
    if (arg === '-v' || arg === '-f') continue;
    delete state.env[arg];
  }
  return makeResult(0);
}

function evalTestExpr(tokens, state) {
  if (tokens.length === 0) return false;
  let pos = 0;

  function parseOr() {
    let left = parseAnd();
    while (pos < tokens.length && tokens[pos] === '-o') {
      pos += 1;
      const right = parseAnd();
      left = left || right;
    }
    return left;
  }

  function parseAnd() {
    let left = parsePrimary();
    while (pos < tokens.length && tokens[pos] === '-a') {
      pos += 1;
      const right = parsePrimary();
      left = left && right;
    }
    return left;
  }

  function statSafe(p) {
    try {
      const abs = resolveSafePath(p, state);
      return fs.statSync(abs);
    } catch {
      return null;
    }
  }

  function parsePrimary() {
    if (pos >= tokens.length) return false;
    if (tokens[pos] === '!') {
      pos += 1;
      return !parsePrimary();
    }
    if (tokens[pos] === '(') {
      pos += 1;
      const val = parseOr();
      if (tokens[pos] === ')') pos += 1;
      return val;
    }
    const tok = tokens[pos];
    // Unary operators
    if (
      pos + 1 < tokens.length &&
      ['-e', '-f', '-d', '-s', '-r', '-w', '-x', '-L', '-h', '-z', '-n'].includes(tok)
    ) {
      const arg = tokens[pos + 1];
      pos += 2;
      if (tok === '-z') return arg.length === 0;
      if (tok === '-n') return arg.length > 0;
      if (tok === '-L' || tok === '-h') {
        try {
          const abs = resolveSafePath(arg, state);
          return fs.lstatSync(abs).isSymbolicLink();
        } catch {
          return false;
        }
      }
      const st = statSafe(arg);
      if (!st) return false;
      if (tok === '-e') return true;
      if (tok === '-f') return st.isFile();
      if (tok === '-d') return st.isDirectory();
      if (tok === '-s') return st.size > 0;
      if (tok === '-r') return (st.mode & 0o444) !== 0;
      if (tok === '-w') return (st.mode & 0o222) !== 0;
      if (tok === '-x') return (st.mode & 0o111) !== 0;
    }
    // Binary operators
    if (pos + 2 < tokens.length) {
      const op = tokens[pos + 1];
      const rhs = tokens[pos + 2];
      if (['=', '==', '!=', '-eq', '-ne', '-lt', '-le', '-gt', '-ge'].includes(op)) {
        pos += 3;
        if (op === '=' || op === '==') return tok === rhs;
        if (op === '!=') return tok !== rhs;
        const a = Number(tok);
        const b = Number(rhs);
        if (op === '-eq') return a === b;
        if (op === '-ne') return a !== b;
        if (op === '-lt') return a < b;
        if (op === '-le') return a <= b;
        if (op === '-gt') return a > b;
        if (op === '-ge') return a >= b;
      }
    }
    pos += 1;
    return tok.length > 0;
  }

  return parseOr();
}

function cmdTest(args, state, isBracket) {
  let expr = [...args];
  if (isBracket) {
    if (expr[expr.length - 1] !== ']') {
      return makeResult(2, '', "[: missing ']'\n");
    }
    expr = expr.slice(0, -1);
  }
  const ok = evalTestExpr(expr, state);
  return makeResult(ok ? 0 : 1);
}

// ============================================================================
// 2. Directory & File Discovery (ls, tree, find, stat, du, realpath, dirname, basename, readlink)
// ============================================================================

function cmdLs(args, state) {
  const opts = {
    all: false,
    almostAll: false,
    long: false,
    human: false,
    onePerLine: false,
    recursive: false,
    reverse: false,
    sortTime: false,
    sortSize: false,
    dirItself: false,
  };
  const targets = [];
  let endFlags = false;
  for (const arg of args) {
    if (!endFlags && arg === '--') {
      endFlags = true;
      continue;
    }
    if (!endFlags && arg.startsWith('-') && arg.length > 1) {
      for (const ch of arg.slice(1)) {
        if (ch === 'a') opts.all = true;
        else if (ch === 'A') opts.almostAll = true;
        else if (ch === 'l') opts.long = true;
        else if (ch === 'h') opts.human = true;
        else if (ch === '1') opts.onePerLine = true;
        else if (ch === 'R') opts.recursive = true;
        else if (ch === 'r') opts.reverse = true;
        else if (ch === 't') opts.sortTime = true;
        else if (ch === 'S') opts.sortSize = true;
        else if (ch === 'd') opts.dirItself = true;
      }
    } else {
      targets.push(arg);
    }
  }
  if (targets.length === 0) targets.push('.');

  const out = [];
  const errs = [];
  let exitCode = 0;

  const formatEntry = (name, absPath) => {
    if (!opts.long) return name;
    const st = fs.lstatSync(absPath);
    const mode = formatModeString(st);
    const links = String(st.nlink ?? 1).padStart(2, ' ');
    const size = (opts.human ? formatHumanSize(st.size) : String(st.size)).padStart(7, ' ');
    const d = st.mtime;
    const mtime = `${d.getUTCFullYear()}-${String(d.getUTCMonth() + 1).padStart(2, '0')}-${String(
      d.getUTCDate(),
    ).padStart(2, '0')} ${String(d.getUTCHours()).padStart(2, '0')}:${String(d.getUTCMinutes()).padStart(
      2,
      '0',
    )}`;
    let suffix = '';
    if (st.isSymbolicLink()) {
      try {
        suffix = ` -> ${fs.readlinkSync(absPath)}`;
      } catch {}
    }
    return `${mode} ${links} mobile staff ${size} ${mtime} ${name}${suffix}`;
  };

  const listDir = (displayPath, absDir, showHeader) => {
    if (showHeader) {
      out.push(`${displayPath}:`);
    }
    let names = fs.readdirSync(absDir);
    if (!opts.all && !opts.almostAll) {
      names = names.filter((n) => !n.startsWith('.'));
    }
    const items = names.map((name) => {
      const full = path.join(absDir, name);
      let st = null;
      try {
        st = fs.lstatSync(full);
      } catch {}
      return { name, full, st };
    });
    if (opts.all) {
      items.unshift(
        { name: '.', full: absDir, st: fs.lstatSync(absDir) },
        { name: '..', full: path.dirname(absDir), st: fs.lstatSync(absDir) },
      );
    }
    items.sort((a, b) => {
      if (opts.sortTime) return (b.st?.mtimeMs ?? 0) - (a.st?.mtimeMs ?? 0);
      if (opts.sortSize) return (b.st?.size ?? 0) - (a.st?.size ?? 0);
      return a.name.localeCompare(b.name);
    });
    if (opts.reverse) items.reverse();

    for (const item of items) {
      out.push(formatEntry(item.name, item.full));
    }

    if (opts.recursive) {
      for (const item of items) {
        if (item.name === '.' || item.name === '..') continue;
        if (item.st && item.st.isDirectory() && !item.st.isSymbolicLink()) {
          out.push('');
          const subDisplay = displayPath === '.' ? `./${item.name}` : path.posix.join(displayPath, item.name);
          listDir(subDisplay, item.full, true);
        }
      }
    }
  };

  for (let idx = 0; idx < targets.length; idx += 1) {
    const raw = targets[idx];
    try {
      const abs = resolveSafePath(raw, state);
      const st = fs.lstatSync(abs);
      if (st.isDirectory() && !opts.dirItself) {
        if (idx > 0) out.push('');
        listDir(raw, abs, targets.length > 1 || opts.recursive);
      } else {
        out.push(formatEntry(raw, abs));
      }
    } catch (e) {
      if (e instanceof SandboxPathError) throw e;
      errs.push(`ls: ${raw}: ${e.code === 'ENOENT' ? 'No such file or directory' : e.message}`);
      exitCode = 1;
    }
  }

  return makeResult(
    exitCode,
    out.length > 0 ? `${out.join('\n')}\n` : '',
    errs.length > 0 ? `${errs.join('\n')}\n` : '',
  );
}

function cmdTree(args, state) {
  let maxDepth = Infinity;
  let showAll = false;
  let dirsOnly = false;
  const targets = [];

  for (let i = 0; i < args.length; i += 1) {
    const a = args[i];
    if (a === '-a') showAll = true;
    else if (a === '-d') dirsOnly = true;
    else if (a === '-L' && i + 1 < args.length) {
      maxDepth = Number.parseInt(args[++i], 10);
    } else if (a.startsWith('-L') && a.length > 2) {
      maxDepth = Number.parseInt(a.slice(2), 10);
    } else {
      targets.push(a);
    }
  }
  if (targets.length === 0) targets.push('.');

  const lines = [];
  let dirCount = 0;
  let fileCount = 0;

  const walk = (absDir, prefix, depth) => {
    if (depth >= maxDepth) return;
    let names = fs.readdirSync(absDir).sort();
    if (!showAll) names = names.filter((n) => !n.startsWith('.'));
    const entries = [];
    for (const name of names) {
      const full = path.join(absDir, name);
      let st;
      try {
        st = fs.lstatSync(full);
      } catch {
        continue;
      }
      if (dirsOnly && !st.isDirectory()) continue;
      entries.push({ name, full, st });
    }
    entries.forEach((entry, idx) => {
      const isLast = idx === entries.length - 1;
      const connector = isLast ? '└── ' : '├── ';
      lines.push(`${prefix}${connector}${entry.name}`);
      if (entry.st.isDirectory() && !entry.st.isSymbolicLink()) {
        dirCount += 1;
        walk(entry.full, `${prefix}${isLast ? '    ' : '│   '}`, depth + 1);
      } else {
        fileCount += 1;
      }
    });
  };

  for (const t of targets) {
    const abs = resolveSafePath(t, state);
    lines.push(t);
    if (fs.statSync(abs).isDirectory()) {
      walk(abs, '', 0);
    }
  }
  lines.push('');
  lines.push(`${dirCount} directories, ${fileCount} files`);
  return makeResult(0, `${lines.join('\n')}\n`);
}

function cmdFind(args, state) {
  const roots = [];
  let i = 0;
  while (i < args.length && !args[i].startsWith('-') && args[i] !== '!' && args[i] !== '(') {
    roots.push(args[i]);
    i += 1;
  }
  if (roots.length === 0) roots.push('.');

  let maxDepth = Infinity;
  let minDepth = 0;
  let printNull = false;
  const predicates = [];
  let negateNext = false;

  while (i < args.length) {
    const tok = args[i];
    if (tok === '-maxdepth' && i + 1 < args.length) {
      maxDepth = Number.parseInt(args[++i], 10);
    } else if (tok === '-mindepth' && i + 1 < args.length) {
      minDepth = Number.parseInt(args[++i], 10);
    } else if (tok === '!' || tok === '-not') {
      negateNext = !negateNext;
    } else if (tok === '-name' && i + 1 < args.length) {
      const re = globToRegExp(args[++i], false);
      const neg = negateNext;
      negateNext = false;
      predicates.push((info) => (neg ? !re.test(info.name) : re.test(info.name)));
    } else if (tok === '-iname' && i + 1 < args.length) {
      const re = globToRegExp(args[++i], true);
      const neg = negateNext;
      negateNext = false;
      predicates.push((info) => (neg ? !re.test(info.name) : re.test(info.name)));
    } else if (tok === '-path' && i + 1 < args.length) {
      const re = globToRegExp(args[++i], false);
      const neg = negateNext;
      negateNext = false;
      predicates.push((info) => (neg ? !re.test(info.display) : re.test(info.display)));
    } else if (tok === '-type' && i + 1 < args.length) {
      const t = args[++i];
      const neg = negateNext;
      negateNext = false;
      predicates.push((info) => {
        const match =
          (t === 'f' && info.st.isFile()) ||
          (t === 'd' && info.st.isDirectory()) ||
          (t === 'l' && info.st.isSymbolicLink());
        return neg ? !match : match;
      });
    } else if (tok === '-print0') {
      printNull = true;
    } else if (tok === '-print' || tok === '-a' || tok === '-and') {
      // default
    }
    i += 1;
  }

  const out = [];
  const walk = (abs, display, depth) => {
    const st = fs.lstatSync(abs);
    const name = path.basename(abs);
    if (depth >= minDepth && depth <= maxDepth) {
      const info = { abs, display, name, st, depth };
      if (predicates.every((fn) => fn(info))) {
        out.push(display);
      }
    }
    if (st.isDirectory() && !st.isSymbolicLink() && depth < maxDepth) {
      const children = fs.readdirSync(abs).sort();
      for (const child of children) {
        const childAbs = path.join(abs, child);
        const childDisplay =
          display === '.'
            ? `./${child}`
            : display.endsWith('/')
              ? `${display}${child}`
              : `${display}/${child}`;
        walk(childAbs, childDisplay, depth + 1);
      }
    }
  };

  for (const r of roots) {
    const abs = resolveSafePath(r, state);
    walk(abs, r, 0);
  }
  if (out.length === 0) return makeResult(0, '');
  return makeResult(0, printNull ? `${out.join('\0')}\0` : `${out.join('\n')}\n`);
}

function cmdStat(args, state) {
  const files = args.filter((a) => !a.startsWith('-'));
  if (files.length === 0) return makeResult(1, '', 'stat: missing operand\n');
  const lines = [];
  for (const f of files) {
    const abs = resolveSafePath(f, state);
    const st = fs.lstatSync(abs);
    const kind = st.isDirectory()
      ? 'directory'
      : st.isSymbolicLink()
        ? 'symbolic link'
        : 'regular file';
    lines.push(
      `  File: ${f}`,
      `  Size: ${st.size}\tType: ${kind}`,
      `Access: (${(st.mode & 0o777).toString(8).padStart(4, '0')}/${formatModeString(st)})`,
      `Modify: ${st.mtime.toISOString()}`,
    );
  }
  return makeResult(0, `${lines.join('\n')}\n`);
}

function cmdDu(args, state) {
  let summary = false;
  let human = false;
  let showAll = false;
  let maxDepth = Infinity;
  const targets = [];

  for (let i = 0; i < args.length; i += 1) {
    const a = args[i];
    if (a === '-d' && i + 1 < args.length) {
      maxDepth = Number.parseInt(args[++i], 10);
    } else if (a.startsWith('--max-depth=')) {
      maxDepth = Number.parseInt(a.slice('--max-depth='.length), 10);
    } else if (a.startsWith('-') && a.length > 1) {
      for (const ch of a.slice(1)) {
        if (ch === 's') summary = true;
        else if (ch === 'h') human = true;
        else if (ch === 'a') showAll = true;
      }
    } else {
      targets.push(a);
    }
  }
  if (summary) maxDepth = 0;
  if (targets.length === 0) targets.push('.');

  const out = [];
  const fmt = (bytes) => (human ? formatHumanSize(bytes) : String(Math.ceil(bytes / 1024)));

  const calc = (abs, display, depth) => {
    const st = fs.lstatSync(abs);
    if (!st.isDirectory() || st.isSymbolicLink()) {
      if (depth === 0 || (showAll && depth <= maxDepth)) {
        out.push(`${fmt(st.size)}\t${display}`);
      }
      return st.size;
    }
    let total = st.size || 0;
    for (const child of fs.readdirSync(abs).sort()) {
      const childAbs = path.join(abs, child);
      const childDisplay = display === '.' ? `./${child}` : `${display}/${child}`;
      total += calc(childAbs, childDisplay, depth + 1);
    }
    if (depth <= maxDepth) {
      out.push(`${fmt(total)}\t${display}`);
    }
    return total;
  };

  for (const t of targets) {
    const abs = resolveSafePath(t, state);
    calc(abs, t, 0);
  }
  return makeResult(0, `${out.join('\n')}\n`);
}

function cmdRealpath(args, state) {
  const files = args.filter((a) => !a.startsWith('-'));
  if (files.length === 0) return makeResult(1, '', 'realpath: missing operand\n');
  const out = files.map((f) => resolveSafePath(f, state));
  return makeResult(0, `${out.join('\n')}\n`);
}

function cmdDirname(args) {
  if (args.length === 0) return makeResult(1, '', 'dirname: missing operand\n');
  return makeResult(0, `${args.map((a) => path.posix.dirname(a)).join('\n')}\n`);
}

function cmdBasename(args) {
  if (args.length === 0) return makeResult(1, '', 'basename: missing operand\n');
  const base = path.posix.basename(args[0]);
  const suffix = args[1];
  const res = suffix && base.endsWith(suffix) && base.length > suffix.length ? base.slice(0, -suffix.length) : base;
  return makeResult(0, `${res}\n`);
}

function cmdReadlink(args, state) {
  let canonical = false;
  const files = [];
  for (const a of args) {
    if (a === '-f' || a === '-e' || a === '-m') canonical = true;
    else files.push(a);
  }
  if (files.length === 0) return makeResult(1, '', 'readlink: missing operand\n');
  const out = [];
  for (const f of files) {
    const abs = resolveSafePath(f, state);
    if (canonical) {
      out.push(abs);
    } else {
      out.push(fs.readlinkSync(abs));
    }
  }
  return makeResult(0, `${out.join('\n')}\n`);
}

// ============================================================================
// 3. File Read/Write & Manipulation (cat, head, tail, touch, mkdir, cp, mv, rm, tee, chmod)
// ============================================================================

function cmdCat(args, state, stdinBuf) {
  let numberAll = false;
  let numberNonBlank = false;
  let squeezeBlank = false;
  const files = [];
  let endFlags = false;
  for (const a of args) {
    if (!endFlags && a === '--') {
      endFlags = true;
      continue;
    }
    if (!endFlags && a.startsWith('-') && a.length > 1) {
      for (const ch of a.slice(1)) {
        if (ch === 'n') numberAll = true;
        else if (ch === 'b') numberNonBlank = true;
        else if (ch === 's') squeezeBlank = true;
      }
    } else {
      files.push(a);
    }
  }

  const inputs = readInputBuffers(files, stdinBuf, state, 'cat');
  if (!numberAll && !numberNonBlank && !squeezeBlank) {
    return makeResult(0, Buffer.concat(inputs.map((i) => i.buf)));
  }

  const combined = Buffer.concat(inputs.map((i) => i.buf)).toString('utf8');
  const rawLines = combined.split('\n');
  const hadTrailingNewline = combined.endsWith('\n');
  if (hadTrailingNewline) rawLines.pop();

  const outLines = [];
  let lineNo = 1;
  let prevBlank = false;
  for (const line of rawLines) {
    const isBlank = line.length === 0;
    if (squeezeBlank && isBlank && prevBlank) continue;
    prevBlank = isBlank;
    if (numberNonBlank) {
      outLines.push(isBlank ? '' : `${String(lineNo++).padStart(6, ' ')}\t${line}`);
    } else if (numberAll) {
      outLines.push(`${String(lineNo++).padStart(6, ' ')}\t${line}`);
    } else {
      outLines.push(line);
    }
  }
  return makeResult(0, outLines.join('\n') + (hadTrailingNewline && outLines.length > 0 ? '\n' : ''));
}

function cmdHead(args, state, stdinBuf) {
  let numLines = 10;
  let numBytes = null;
  const files = [];
  for (let i = 0; i < args.length; i += 1) {
    const a = args[i];
    if (a === '-n' && i + 1 < args.length) {
      numLines = Number.parseInt(args[++i], 10);
      numBytes = null;
    } else if (a.startsWith('-n') && a.length > 2) {
      numLines = Number.parseInt(a.slice(2), 10);
      numBytes = null;
    } else if (a === '-c' && i + 1 < args.length) {
      numBytes = Number.parseInt(args[++i], 10);
    } else if (a.startsWith('-c') && a.length > 2) {
      numBytes = Number.parseInt(a.slice(2), 10);
    } else if (/^-\d+$/.test(a)) {
      numLines = Number.parseInt(a.slice(1), 10);
      numBytes = null;
    } else {
      files.push(a);
    }
  }
  const inputs = readInputBuffers(files, stdinBuf, state, 'head');
  const chunks = [];
  inputs.forEach((inp, idx) => {
    if (inputs.length > 1) {
      chunks.push(Buffer.from(`${idx > 0 ? '\n' : ''}==> ${inp.name} <==\n`, 'utf8'));
    }
    if (numBytes !== null) {
      chunks.push(inp.buf.subarray(0, Math.max(0, numBytes)));
    } else {
      const text = inp.buf.toString('utf8');
      const lines = text.split('\n');
      const hasTrail = text.endsWith('\n');
      if (hasTrail) lines.pop();
      const sliced = lines.slice(0, Math.max(0, numLines));
      if (sliced.length > 0) {
        chunks.push(Buffer.from(`${sliced.join('\n')}${hasTrail || lines.length > numLines ? '\n' : ''}`, 'utf8'));
      }
    }
  });
  return makeResult(0, Buffer.concat(chunks));
}

function cmdTail(args, state, stdinBuf) {
  let numLines = 10;
  let fromLine = null;
  let numBytes = null;
  const files = [];
  for (let i = 0; i < args.length; i += 1) {
    const a = args[i];
    if (a === '-n' && i + 1 < args.length) {
      const val = args[++i];
      if (val.startsWith('+')) {
        fromLine = Math.max(1, Number.parseInt(val.slice(1), 10));
      } else {
        numLines = Math.abs(Number.parseInt(val, 10));
        fromLine = null;
      }
      numBytes = null;
    } else if (a.startsWith('-n') && a.length > 2) {
      const val = a.slice(2);
      if (val.startsWith('+')) {
        fromLine = Math.max(1, Number.parseInt(val.slice(1), 10));
      } else {
        numLines = Math.abs(Number.parseInt(val, 10));
        fromLine = null;
      }
      numBytes = null;
    } else if (a === '-c' && i + 1 < args.length) {
      numBytes = Math.abs(Number.parseInt(args[++i], 10));
    } else if (a.startsWith('-c') && a.length > 2) {
      numBytes = Math.abs(Number.parseInt(a.slice(2), 10));
    } else if (/^-\d+$/.test(a)) {
      numLines = Number.parseInt(a.slice(1), 10);
      fromLine = null;
      numBytes = null;
    } else {
      files.push(a);
    }
  }
  const inputs = readInputBuffers(files, stdinBuf, state, 'tail');
  const chunks = [];
  inputs.forEach((inp, idx) => {
    if (inputs.length > 1) {
      chunks.push(Buffer.from(`${idx > 0 ? '\n' : ''}==> ${inp.name} <==\n`, 'utf8'));
    }
    if (numBytes !== null) {
      chunks.push(inp.buf.subarray(Math.max(0, inp.buf.length - numBytes)));
    } else {
      const text = inp.buf.toString('utf8');
      const lines = text.split('\n');
      const hasTrail = text.endsWith('\n');
      if (hasTrail) lines.pop();
      const sliced =
        fromLine !== null ? lines.slice(fromLine - 1) : numLines === 0 ? [] : lines.slice(-numLines);
      if (sliced.length > 0) {
        chunks.push(Buffer.from(`${sliced.join('\n')}${hasTrail ? '\n' : ''}`, 'utf8'));
      }
    }
  });
  return makeResult(0, Buffer.concat(chunks));
}

function cmdTouch(args, state) {
  let noCreate = false;
  const files = [];
  for (const a of args) {
    if (a === '-c') noCreate = true;
    else if (!a.startsWith('-')) files.push(a);
  }
  if (files.length === 0) return makeResult(1, '', 'touch: missing file operand\n');
  const now = new Date();
  for (const f of files) {
    const abs = validateSafeWriteTarget(f, state, f);
    if (fs.existsSync(abs)) {
      fs.utimesSync(abs, now, now);
    } else if (!noCreate) {
      fs.writeFileSync(abs, '');
    }
  }
  return makeResult(0);
}

function cmdMkdir(args, state) {
  let recursive = false;
  const dirs = [];
  for (const a of args) {
    if (a === '-p' || a === '--parents') recursive = true;
    else if (!a.startsWith('-')) dirs.push(a);
  }
  if (dirs.length === 0) return makeResult(1, '', 'mkdir: missing operand\n');
  for (const d of dirs) {
    const abs = validateSafeDirectoryPath(d, state, d);
    fs.mkdirSync(abs, { recursive });
  }
  return makeResult(0);
}

function cmdCp(args, state) {
  let recursive = false;
  let force = false;
  const paths = [];
  for (const a of args) {
    if (a.startsWith('-') && a.length > 1) {
      for (const ch of a.slice(1)) {
        if (ch === 'r' || ch === 'R') recursive = true;
        else if (ch === 'f') force = true;
      }
    } else {
      paths.push(a);
    }
  }
  if (paths.length < 2) return makeResult(1, '', 'cp: missing destination file operand\n');
  const destRaw = paths.pop();
  const destAbs = resolveSafePath(destRaw, state);
  const destIsDir = fs.existsSync(destAbs) && fs.statSync(destAbs).isDirectory();
  if (paths.length > 1 && !destIsDir) {
    return makeResult(1, '', `cp: target '${destRaw}' is not a directory\n`);
  }
  for (const srcRaw of paths) {
    const srcAbs = resolveSafePath(srcRaw, state);
    const st = fs.statSync(srcAbs);
    const target = destIsDir ? path.join(destAbs, path.basename(srcAbs)) : destAbs;
    const safeTarget = validateSafeWriteTarget(target, state, destIsDir ? target : destRaw);
    if (st.isDirectory()) {
      if (!recursive) {
        return makeResult(1, '', `cp: -r not specified; omitting directory '${srcRaw}'\n`);
      }
      fs.cpSync(srcAbs, safeTarget, {
        recursive: true,
        force,
        filter: (srcEntry, destEntry) => {
          const entrySt = fs.lstatSync(srcEntry);
          if (entrySt.isSymbolicLink()) {
            assertSymlinkChainWithinSandbox(srcEntry, state, srcEntry);
          } else {
            const canonicalSrc = canonicalizePath(srcEntry);
            if (!isWithinAllowedRoots(canonicalSrc, state.allowedRoots)) {
              throw new SandboxPathError(`EACCES: permission denied (outside sandbox root): ${srcEntry}`);
            }
          }
          if (destEntry) {
            validateSafeWriteTarget(destEntry, state, destEntry);
          }
          return true;
        },
      });
    } else {
      fs.copyFileSync(srcAbs, safeTarget);
    }
  }
  return makeResult(0);
}

function cmdMv(args, state) {
  const paths = args.filter((a) => !a.startsWith('-'));
  if (paths.length < 2) return makeResult(1, '', 'mv: missing destination file operand\n');
  const destRaw = paths.pop();
  const destAbs = resolveSafePath(destRaw, state);
  const destIsDir = fs.existsSync(destAbs) && fs.statSync(destAbs).isDirectory();
  if (paths.length > 1 && !destIsDir) {
    return makeResult(1, '', `mv: target '${destRaw}' is not a directory\n`);
  }
  for (const srcRaw of paths) {
    const srcAbs = resolveSafeLinkPath(srcRaw, state);
    if (isProtectedRoot(srcAbs, state.allowedRoots)) {
      return makeResult(1, '', `mv: refusing to move protected root: ${srcRaw}\n`);
    }
    const target = destIsDir ? path.join(destAbs, path.basename(srcAbs)) : destAbs;
    const safeTarget = validateSafeWriteTarget(target, state, destIsDir ? target : destRaw);
    fs.renameSync(srcAbs, safeTarget);
  }
  return makeResult(0);
}

function cmdRm(args, state) {
  let recursive = false;
  let force = false;
  let removeEmptyDir = false;
  const targets = [];
  let endFlags = false;
  for (const a of args) {
    if (!endFlags && a === '--') {
      endFlags = true;
      continue;
    }
    if (!endFlags && a.startsWith('-') && a.length > 1) {
      for (const ch of a.slice(1)) {
        if (ch === 'r' || ch === 'R') recursive = true;
        else if (ch === 'f') force = true;
        else if (ch === 'd') removeEmptyDir = true;
      }
    } else {
      targets.push(a);
    }
  }
  if (targets.length === 0) {
    return force ? makeResult(0) : makeResult(1, '', 'rm: missing operand\n');
  }
  for (const t of targets) {
    if (t === '/' || t === '.' || t === '..') {
      return makeResult(1, '', `rm: refusing to remove '${t}'\n`);
    }
    const abs = resolveSafeLinkPath(t, state);
    if (isProtectedRoot(abs, state.allowedRoots)) {
      return makeResult(1, '', `rm: refusing to remove protected root directory: ${t}\n`);
    }
    let st;
    try {
      st = fs.lstatSync(abs);
    } catch (err) {
      if (err && err.code === 'ENOENT') {
        if (force) continue;
        return makeResult(1, '', `rm: cannot remove '${t}': No such file or directory\n`);
      }
      throw err;
    }
    if (st.isSymbolicLink()) {
      fs.unlinkSync(abs);
    } else if (st.isDirectory()) {
      if (recursive) {
        fs.rmSync(abs, { recursive: true, force });
      } else if (removeEmptyDir) {
        fs.rmdirSync(abs);
      } else {
        return makeResult(1, '', `rm: cannot remove '${t}': Is a directory\n`);
      }
    } else {
      fs.unlinkSync(abs);
    }
  }
  return makeResult(0);
}

function cmdTee(args, state, stdinBuf) {
  let append = false;
  const files = [];
  for (const a of args) {
    if (a === '-a' || a === '--append') append = true;
    else if (!a.startsWith('-')) files.push(a);
  }
  for (const f of files) {
    if (f === '/dev/null') continue;
    const abs = validateSafeWriteTarget(f, state, f);
    if (append) fs.appendFileSync(abs, stdinBuf);
    else fs.writeFileSync(abs, stdinBuf);
  }
  return makeResult(0, stdinBuf);
}

function cmdChmod(args, state) {
  const clean = args.filter((a) => !a.startsWith('-') || /^-[rwxXstugo]+$/.test(a));
  if (clean.length < 2) return makeResult(1, '', 'chmod: missing operand\n');
  const modeSpec = clean[0];
  const files = clean.slice(1);
  for (const f of files) {
    const linkPath = resolveSafeLinkPath(f, state);
    const abs = assertSymlinkChainWithinSandbox(linkPath, state, f);
    if (/^[0-7]{3,4}$/.test(modeSpec)) {
      fs.chmodSync(abs, Number.parseInt(modeSpec, 8));
    } else {
      let current = fs.statSync(abs).mode & 0o777;
      for (const clause of modeSpec.split(',')) {
        const m = /^([ugoa]*)([+-=])([rwx]+)$/.exec(clause);
        if (!m) return makeResult(1, '', `chmod: invalid mode: '${modeSpec}'\n`);
        const who = m[1] || 'a';
        const op = m[2];
        const perms = m[3];
        let mask = 0;
        const pBits =
          (perms.includes('r') ? 4 : 0) |
          (perms.includes('w') ? 2 : 0) |
          (perms.includes('x') ? 1 : 0);
        if (who.includes('a') || who.includes('u')) mask |= pBits << 6;
        if (who.includes('a') || who.includes('g')) mask |= pBits << 3;
        if (who.includes('a') || who.includes('o')) mask |= pBits;
        if (op === '+') current |= mask;
        else if (op === '-') current &= ~mask;
        else if (op === '=') {
          let clear = 0;
          if (who.includes('a') || who.includes('u')) clear |= 0o700;
          if (who.includes('a') || who.includes('g')) clear |= 0o070;
          if (who.includes('a') || who.includes('o')) clear |= 0o007;
          current = (current & ~clear) | mask;
        }
      }
      fs.chmodSync(abs, current);
    }
  }
  return makeResult(0);
}

// ============================================================================
// 4. Text Search & Processing (rg, grep, wc, sort, uniq, cut, tr, sed, awk, diff, xargs, jq)
// ============================================================================

async function runNativeRgFastPath(args, state, stdinBuf) {
  return await new Promise((resolve) => {
    const child = createNativeRgChildProcess(args.map(String), {
      cwd: state.cwd,
      env: state.env,
      signal: state.signal,
    });
    const outChunks = [];
    const errChunks = [];
    child.stdout.on('data', (c) => outChunks.push(Buffer.isBuffer(c) ? c : Buffer.from(c)));
    child.stderr.on('data', (c) => errChunks.push(Buffer.isBuffer(c) ? c : Buffer.from(c)));
    child.stdin.end(stdinBuf && stdinBuf.length > 0 ? stdinBuf : Buffer.alloc(0));
    child.once('close', (code) => {
      resolve({
        exitCode: code ?? 1,
        stdout: Buffer.concat(outChunks),
        stderr: Buffer.concat(errChunks),
      });
    });
    child.once('error', (err) => {
      resolve(makeResult(2, '', `rg: ${err.message}\n`));
    });
  });
}

async function cmdGrepOrRg(cmdName, args, state, stdinBuf) {
  const isRg = cmdName === 'rg';
  const opts = {
    ignoreCase: false,
    lineNumber: isRg,
    recursive: isRg,
    invertMatch: false,
    countOnly: false,
    filesWithMatches: false,
    fixedStrings: cmdName === 'fgrep',
    wordRegexp: false,
    quiet: false,
    onlyMatching: false,
    before: 0,
    after: 0,
    maxCount: 0,
    withFilename: null,
    patterns: [],
  };

  const positionals = [];
  let endFlags = false;
  let hasContextOrUnsupportedByNativeRg = false;

  for (let i = 0; i < args.length; i += 1) {
    const a = args[i];
    if (!endFlags && a === '--') {
      endFlags = true;
      continue;
    }
    if (!endFlags && a === '-e' && i + 1 < args.length) {
      opts.patterns.push(args[++i]);
      continue;
    }
    if (!endFlags && (a === '-A' || a === '--after-context') && i + 1 < args.length) {
      opts.after = Number.parseInt(args[++i], 10) || 0;
      hasContextOrUnsupportedByNativeRg = true;
      continue;
    }
    if (!endFlags && (a === '-B' || a === '--before-context') && i + 1 < args.length) {
      opts.before = Number.parseInt(args[++i], 10) || 0;
      hasContextOrUnsupportedByNativeRg = true;
      continue;
    }
    if (!endFlags && (a === '-C' || a === '--context') && i + 1 < args.length) {
      const c = Number.parseInt(args[++i], 10) || 0;
      opts.before = c;
      opts.after = c;
      hasContextOrUnsupportedByNativeRg = true;
      continue;
    }
    if (!endFlags && (a === '-m' || a === '--max-count') && i + 1 < args.length) {
      opts.maxCount = Number.parseInt(args[++i], 10) || 0;
      continue;
    }
    if (!endFlags && a.startsWith('-') && a.length > 1 && !a.startsWith('--')) {
      for (let j = 1; j < a.length; j += 1) {
        const ch = a[j];
        if (ch === 'i') opts.ignoreCase = true;
        else if (ch === 'n') opts.lineNumber = true;
        else if (ch === 'N') opts.lineNumber = false;
        else if (ch === 'r' || ch === 'R') opts.recursive = true;
        else if (ch === 'v') opts.invertMatch = true;
        else if (ch === 'c') opts.countOnly = true;
        else if (ch === 'l') opts.filesWithMatches = true;
        else if (ch === 'E') { /* JS RegExp is already extended */ }
        else if (ch === 'F') opts.fixedStrings = true;
        else if (ch === 'w') opts.wordRegexp = true;
        else if (ch === 'q') opts.quiet = true;
        else if (ch === 'o') opts.onlyMatching = true;
        else if (ch === 'h') opts.withFilename = false;
        else if (ch === 'H') opts.withFilename = true;
        else if (ch === 'A' || ch === 'B' || ch === 'C') {
          const rest = a.slice(j + 1);
          const n = rest ? Number.parseInt(rest, 10) : Number.parseInt(args[++i], 10);
          if (ch === 'A') opts.after = n || 0;
          else if (ch === 'B') opts.before = n || 0;
          else {
            opts.before = n || 0;
            opts.after = n || 0;
          }
          hasContextOrUnsupportedByNativeRg = true;
          break;
        }
      }
      continue;
    }
    if (!endFlags && a.startsWith('--')) {
      if (a === '--ignore-case') opts.ignoreCase = true;
      else if (a === '--line-number') opts.lineNumber = true;
      else if (a === '--no-line-number') opts.lineNumber = false;
      else if (a === '--invert-match') opts.invertMatch = true;
      else if (a === '--count') opts.countOnly = true;
      else if (a === '--files-with-matches') opts.filesWithMatches = true;
      else if (a === '--fixed-strings') opts.fixedStrings = true;
      else if (a === '--word-regexp') opts.wordRegexp = true;
      else if (a === '--quiet') opts.quiet = true;
      else if (a === '--only-matching') opts.onlyMatching = true;
      else if (a === '--files') {
        return await runNativeRgFastPath(args, state, stdinBuf);
      }
      continue;
    }
    positionals.push(a);
  }

  if (opts.patterns.length === 0 && positionals.length > 0) {
    opts.patterns.push(positionals.shift());
  }
  const targets = positionals;

  // Validate any explicit file targets against sandbox before invoking native rg or JS grep
  for (const t of targets) {
    if (t !== '-') resolveSafePath(t, state);
  }

  // Seamlessly delegate file/dir `rg` searches without context flags or stdin to native JS ripgrep
  const usingStdin = targets.length === 0 && stdinBuf && stdinBuf.length > 0;
  if (isRg && !usingStdin && !hasContextOrUnsupportedByNativeRg && !opts.onlyMatching) {
    return await runNativeRgFastPath(args, state, stdinBuf);
  }

  if (opts.patterns.length === 0) {
    return makeResult(2, '', `${cmdName}: missing search pattern\n`);
  }

  const combinedSource = opts.patterns
    .map((p) => {
      const esc = opts.fixedStrings ? p.replace(/[.*+?^${}()|[\]\\]/g, '\\$&') : p;
      return opts.wordRegexp ? `\\b(?:${esc})\\b` : `(?:${esc})`;
    })
    .join('|');
  const regex = new RegExp(combinedSource, opts.ignoreCase ? 'i' : '');
  const globalRegex = new RegExp(combinedSource, opts.ignoreCase ? 'gi' : 'g');

  const filesToSearch = [];
  if (targets.length === 0) {
    if (isRg && (!stdinBuf || stdinBuf.length === 0)) {
      // recursive search in cwd
      const walk = (dir, relBase) => {
        for (const name of fs.readdirSync(dir).sort()) {
          if (name === '.git' || name === 'node_modules') continue;
          const full = path.join(dir, name);
          const rel = relBase ? `${relBase}/${name}` : name;
          const st = fs.lstatSync(full);
          if (st.isDirectory() && !st.isSymbolicLink()) walk(full, rel);
          else if (st.isFile()) filesToSearch.push({ display: rel, abs: full });
        }
      };
      walk(state.cwd, '');
    } else {
      filesToSearch.push({ display: '', buf: stdinBuf });
    }
  } else {
    for (const t of targets) {
      if (t === '-') {
        filesToSearch.push({ display: '(standard input)', buf: stdinBuf });
        continue;
      }
      const abs = resolveSafePath(t, state);
      const st = fs.lstatSync(abs);
      if (st.isDirectory()) {
        if (!opts.recursive) {
          return makeResult(2, '', `${cmdName}: ${t}: Is a directory\n`);
        }
        const walk = (dir, relBase) => {
          for (const name of fs.readdirSync(dir).sort()) {
            if (name === '.git' || name === 'node_modules') continue;
            const full = path.join(dir, name);
            const rel = relBase === '.' ? `./${name}` : `${relBase}/${name}`;
            const cst = fs.lstatSync(full);
            if (cst.isDirectory() && !cst.isSymbolicLink()) walk(full, rel);
            else if (cst.isFile()) filesToSearch.push({ display: rel, abs: full });
          }
        };
        walk(abs, t);
      } else {
        filesToSearch.push({ display: t, abs });
      }
    }
  }

  const showFilename =
    opts.withFilename !== null ? opts.withFilename : filesToSearch.length > 1 || opts.recursive;

  const out = [];
  let totalMatches = 0;
  const maxFileBytes = state.maxFileReadBytes || MAX_BUILTIN_READ_FILE_BYTES;

  for (const item of filesToSearch) {
    const buf =
      item.buf !== undefined
        ? item.buf.length > maxFileBytes
          ? (() => {
              throw createFileTooLargeError(`${cmdName} <stdin>`, item.buf.length, maxFileBytes);
            })()
          : item.buf
        : readFileBoundedBuffer(item.abs, maxFileBytes, { label: item.display || item.abs });
    const lines = splitLinesPreserve(buf.toString('utf8'));
    const matchedIndices = [];
    for (let idx = 0; idx < lines.length; idx += 1) {
      const m = regex.test(lines[idx]);
      if (opts.invertMatch ? !m : m) {
        matchedIndices.push(idx);
        if (opts.maxCount > 0 && matchedIndices.length >= opts.maxCount) break;
      }
    }
    if (matchedIndices.length === 0) continue;
    totalMatches += matchedIndices.length;

    if (opts.quiet) return makeResult(0);
    if (opts.filesWithMatches) {
      out.push(item.display || '(standard input)');
      continue;
    }
    if (opts.countOnly) {
      out.push(showFilename && item.display ? `${item.display}:${matchedIndices.length}` : String(matchedIndices.length));
      continue;
    }

    const matchSet = new Set(matchedIndices);
    const printSet = new Set();
    for (const idx of matchedIndices) {
      const start = Math.max(0, idx - opts.before);
      const end = Math.min(lines.length - 1, idx + opts.after);
      for (let k = start; k <= end; k += 1) printSet.add(k);
    }
    const sortedPrint = [...printSet].sort((a, b) => a - b);
    let prevIdx = -2;
    for (const idx of sortedPrint) {
      if ((opts.before > 0 || opts.after > 0) && prevIdx >= 0 && idx > prevIdx + 1) {
        out.push('--');
      }
      prevIdx = idx;
      const isMatch = matchSet.has(idx);
      const sep = isMatch ? ':' : '-';
      let prefix = '';
      if (showFilename && item.display) prefix += `${item.display}${sep}`;
      if (opts.lineNumber) prefix += `${idx + 1}${sep}`;
      if (opts.onlyMatching && isMatch) {
        globalRegex.lastIndex = 0;
        let mm;
        while ((mm = globalRegex.exec(lines[idx])) !== null) {
          out.push(`${prefix}${mm[0]}`);
          if (mm[0].length === 0) globalRegex.lastIndex += 1;
        }
      } else {
        out.push(`${prefix}${lines[idx]}`);
      }
    }
  }

  return makeResult(totalMatches > 0 ? 0 : 1, out.length > 0 ? `${out.join('\n')}\n` : '');
}

function cmdWc(args, state, stdinBuf) {
  let showL = false;
  let showW = false;
  let showC = false;
  let showM = false;
  const files = [];
  for (const a of args) {
    if (a.startsWith('-') && a.length > 1) {
      for (const ch of a.slice(1)) {
        if (ch === 'l') showL = true;
        else if (ch === 'w') showW = true;
        else if (ch === 'c') showC = true;
        else if (ch === 'm') showM = true;
      }
    } else {
      files.push(a);
    }
  }
  if (!showL && !showW && !showC && !showM) {
    showL = true;
    showW = true;
    showC = true;
  }
  const inputs = readInputBuffers(files, stdinBuf, state, 'wc');
  const countFlags = [showL, showW, showC, showM].filter(Boolean).length;
  const rows = [];
  let totL = 0;
  let totW = 0;
  let totC = 0;
  let totM = 0;

  const formatRow = (l, w, c, m, name) => {
    const parts = [];
    if (showL) parts.push(countFlags === 1 && files.length === 0 ? String(l) : String(l).padStart(7, ' '));
    if (showW) parts.push(countFlags === 1 && files.length === 0 ? String(w) : String(w).padStart(7, ' '));
    if (showC) parts.push(countFlags === 1 && files.length === 0 ? String(c) : String(c).padStart(7, ' '));
    if (showM) parts.push(countFlags === 1 && files.length === 0 ? String(m) : String(m).padStart(7, ' '));
    return name ? `${parts.join(' ')} ${name}` : parts.join(' ');
  };

  for (const inp of inputs) {
    const text = inp.buf.toString('utf8');
    let lines = 0;
    for (let i = 0; i < inp.buf.length; i += 1) {
      if (inp.buf[i] === 0x0a) lines += 1;
    }
    const trimmed = text.trim();
    const words = trimmed ? trimmed.split(/\s+/).length : 0;
    const bytes = inp.buf.length;
    const chars = [...text].length;
    totL += lines;
    totW += words;
    totC += bytes;
    totM += chars;
    rows.push(formatRow(lines, words, bytes, chars, files.length > 0 ? inp.name : ''));
  }
  if (inputs.length > 1) {
    rows.push(formatRow(totL, totW, totC, totM, 'total'));
  }
  return makeResult(0, `${rows.join('\n')}\n`);
}

function cmdSort(args, state, stdinBuf) {
  let reverse = false;
  let numeric = false;
  let unique = false;
  let ignoreCase = false;
  let keySpec = null;
  let fieldSep = null;
  const files = [];

  for (let i = 0; i < args.length; i += 1) {
    const a = args[i];
    if (a === '-k' && i + 1 < args.length) {
      keySpec = args[++i];
    } else if (a.startsWith('-k') && a.length > 2) {
      keySpec = a.slice(2);
    } else if (a === '-t' && i + 1 < args.length) {
      fieldSep = args[++i];
    } else if (a.startsWith('-t') && a.length > 2) {
      fieldSep = a.slice(2);
    } else if (a.startsWith('-') && a.length > 1) {
      for (const ch of a.slice(1)) {
        if (ch === 'r') reverse = true;
        else if (ch === 'n') numeric = true;
        else if (ch === 'u') unique = true;
        else if (ch === 'f' || ch === 'i') ignoreCase = true;
      }
    } else {
      files.push(a);
    }
  }

  const inputs = readInputBuffers(files, stdinBuf, state, 'sort');
  const lines = splitLinesPreserve(Buffer.concat(inputs.map((x) => x.buf)).toString('utf8'));

  const extractKey = (line) => {
    if (!keySpec) return line;
    const [startRaw, endRaw] = keySpec.split(',');
    const startIdx = Math.max(1, Number.parseInt(startRaw, 10) || 1) - 1;
    const endIdx = endRaw ? Math.max(startIdx + 1, Number.parseInt(endRaw, 10) || startIdx + 1) : startIdx + 1;
    const parts = fieldSep ? line.split(fieldSep) : line.trim().split(/\s+/);
    return parts.slice(startIdx, endIdx).join(fieldSep ?? ' ');
  };

  const keyIsNumeric = numeric || Boolean(keySpec && /n/.test(keySpec));
  const keyIsReverse = reverse || Boolean(keySpec && /r/.test(keySpec));

  const cmp = (a, b) => {
    let ka = extractKey(a);
    let kb = extractKey(b);
    let res;
    if (keyIsNumeric) {
      const na = Number.parseFloat(ka) || 0;
      const nb = Number.parseFloat(kb) || 0;
      res = na - nb;
    } else {
      if (ignoreCase) {
        ka = ka.toLowerCase();
        kb = kb.toLowerCase();
      }
      res = ka < kb ? -1 : ka > kb ? 1 : 0;
    }
    return keyIsReverse ? -res : res;
  };

  lines.sort(cmp);
  const result = unique
    ? lines.filter((line, idx) => idx === 0 || cmp(lines[idx - 1], line) !== 0)
    : lines;
  return makeResult(0, result.length > 0 ? `${result.join('\n')}\n` : '');
}

function cmdUniq(args, state, stdinBuf) {
  let count = false;
  let repeated = false;
  let uniqueOnly = false;
  let ignoreCase = false;
  const files = [];
  for (const a of args) {
    if (a.startsWith('-') && a.length > 1) {
      for (const ch of a.slice(1)) {
        if (ch === 'c') count = true;
        else if (ch === 'd') repeated = true;
        else if (ch === 'u') uniqueOnly = true;
        else if (ch === 'i') ignoreCase = true;
      }
    } else {
      files.push(a);
    }
  }
  const inputs = readInputBuffers(files.slice(0, 1), stdinBuf, state, 'uniq');
  const lines = splitLinesPreserve(inputs[0].buf.toString('utf8'));
  const groups = [];
  for (const line of lines) {
    const key = ignoreCase ? line.toLowerCase() : line;
    if (groups.length > 0 && groups[groups.length - 1].key === key) {
      groups[groups.length - 1].count += 1;
    } else {
      groups.push({ key, line, count: 1 });
    }
  }
  const out = [];
  for (const g of groups) {
    if (repeated && g.count < 2) continue;
    if (uniqueOnly && g.count !== 1) continue;
    out.push(count ? `${String(g.count).padStart(7, ' ')} ${g.line}` : g.line);
  }
  return makeResult(0, out.length > 0 ? `${out.join('\n')}\n` : '');
}

function parseRangeSpec(spec) {
  const ranges = [];
  for (const part of spec.split(',')) {
    if (part.includes('-')) {
      const [s, e] = part.split('-');
      ranges.push([s ? Number.parseInt(s, 10) : 1, e ? Number.parseInt(e, 10) : Infinity]);
    } else {
      const n = Number.parseInt(part, 10);
      ranges.push([n, n]);
    }
  }
  return ranges;
}

function selectByRanges(items, ranges) {
  const out = [];
  for (let i = 0; i < items.length; i += 1) {
    const pos = i + 1;
    if (ranges.some(([s, e]) => pos >= s && pos <= e)) {
      out.push(items[i]);
    }
  }
  return out;
}

function cmdCut(args, state, stdinBuf) {
  let delim = '\t';
  let fields = null;
  let chars = null;
  let onlyDelimited = false;
  const files = [];

  for (let i = 0; i < args.length; i += 1) {
    const a = args[i];
    if (a === '-d' && i + 1 < args.length) delim = args[++i];
    else if (a.startsWith('-d') && a.length > 2) delim = a.slice(2);
    else if (a === '-f' && i + 1 < args.length) fields = parseRangeSpec(args[++i]);
    else if (a.startsWith('-f') && a.length > 2) fields = parseRangeSpec(a.slice(2));
    else if (a === '-c' && i + 1 < args.length) chars = parseRangeSpec(args[++i]);
    else if (a.startsWith('-c') && a.length > 2) chars = parseRangeSpec(a.slice(2));
    else if (a === '-s') onlyDelimited = true;
    else files.push(a);
  }
  const inputs = readInputBuffers(files, stdinBuf, state, 'cut');
  const lines = splitLinesPreserve(Buffer.concat(inputs.map((x) => x.buf)).toString('utf8'));
  const out = [];
  for (const line of lines) {
    if (chars) {
      out.push(selectByRanges([...line], chars).join(''));
    } else if (fields) {
      if (!line.includes(delim)) {
        if (!onlyDelimited) out.push(line);
        continue;
      }
      out.push(selectByRanges(line.split(delim), fields).join(delim));
    } else {
      out.push(line);
    }
  }
  return makeResult(0, out.length > 0 ? `${out.join('\n')}\n` : '');
}

function expandTrSet(spec) {
  const unescaped = spec
    .replace(/\[:lower:\]/g, 'a-z')
    .replace(/\[:upper:\]/g, 'A-Z')
    .replace(/\[:digit:\]/g, '0-9')
    .replace(/\[:space:\]/g, ' \t\n\r\f\v');
  const chars = [];
  for (let i = 0; i < unescaped.length; i += 1) {
    let ch = unescaped[i];
    if (ch === '\\' && i + 1 < unescaped.length) {
      const next = unescaped[++i];
      ch = next === 'n' ? '\n' : next === 't' ? '\t' : next === 'r' ? '\r' : next;
    }
    if (i + 2 < unescaped.length && unescaped[i + 1] === '-') {
      const endCh = unescaped[i + 2];
      const startCode = ch.charCodeAt(0);
      const endCode = endCh.charCodeAt(0);
      for (let c = startCode; c <= endCode; c += 1) {
        chars.push(String.fromCharCode(c));
      }
      i += 2;
    } else {
      chars.push(ch);
    }
  }
  return chars;
}

function cmdTr(args, state, stdinBuf) {
  let del = false;
  let squeeze = false;
  let complement = false;
  const sets = [];
  for (const a of args) {
    if (a.startsWith('-') && a.length > 1) {
      for (const ch of a.slice(1)) {
        if (ch === 'd') del = true;
        else if (ch === 's') squeeze = true;
        else if (ch === 'c' || ch === 'C') complement = true;
      }
    } else {
      sets.push(a);
    }
  }
  if (sets.length === 0) return makeResult(1, '', 'tr: missing operand\n');
  const maxFileBytes = state?.maxFileReadBytes || MAX_BUILTIN_READ_FILE_BYTES;
  if (stdinBuf.length > maxFileBytes) {
    throw createFileTooLargeError('tr <stdin>', stdinBuf.length, maxFileBytes);
  }
  const set1 = expandTrSet(sets[0]);
  const set1Lookup = new Set(set1);
  const set2 = sets[1] ? expandTrSet(sets[1]) : [];
  const text = stdinBuf.toString('utf8');
  let out = '';

  if (del) {
    for (const ch of text) {
      const inSet = set1Lookup.has(ch);
      if (complement ? inSet : !inSet) {
        out += ch;
      }
    }
  } else {
    const map = new Map();
    for (let i = 0; i < set1.length; i += 1) {
      const target = set2[Math.min(i, Math.max(0, set2.length - 1))] ?? set1[i];
      map.set(set1[i], target);
    }
    const squeezeSet = squeeze ? new Set(set2.length > 0 ? set2 : set1) : null;
    let prev = null;
    for (const ch of text) {
      const mapped = map.has(ch) ? map.get(ch) : ch;
      if (squeezeSet && squeezeSet.has(mapped) && mapped === prev) continue;
      out += mapped;
      prev = mapped;
    }
  }
  return makeResult(0, out);
}

function parseSedCommands(script) {
  const cmds = [];
  let i = 0;
  const len = script.length;

  const parseAddr = () => {
    while (i < len && (script[i] === ' ' || script[i] === '\t')) i += 1;
    if (i >= len) return null;
    if (script[i] === '$') {
      i += 1;
      return { type: 'last' };
    }
    if (script[i] >= '0' && script[i] <= '9') {
      const start = i;
      while (i < len && script[i] >= '0' && script[i] <= '9') i += 1;
      return { type: 'line', num: Number.parseInt(script.slice(start, i), 10) };
    }
    if (script[i] === '/') {
      i += 1;
      let pat = '';
      while (i < len && script[i] !== '/') {
        if (script[i] === '\\' && i + 1 < len) {
          pat += script[i] + script[i + 1];
          i += 2;
        } else {
          pat += script[i++];
        }
      }
      if (script[i] === '/') i += 1;
      return { type: 'regex', re: new RegExp(pat) };
    }
    return null;
  };

  while (i < len) {
    while (i < len && (script[i] === ' ' || script[i] === '\t' || script[i] === ';' || script[i] === '\n')) {
      i += 1;
    }
    if (i >= len) break;
    const addr1 = parseAddr();
    let addr2 = null;
    if (addr1 && script[i] === ',') {
      i += 1;
      addr2 = parseAddr();
    }
    while (i < len && (script[i] === ' ' || script[i] === '\t')) i += 1;
    const op = script[i++];
    if (op === 'p' || op === 'd') {
      cmds.push({ op, addr1, addr2 });
    } else if (op === 's') {
      const delim = script[i++];
      const readDelimited = () => {
        let s = '';
        while (i < len && script[i] !== delim) {
          if (script[i] === '\\' && i + 1 < len) {
            if (script[i + 1] === delim) {
              s += delim;
            } else {
              s += script[i] + script[i + 1];
            }
            i += 2;
          } else {
            s += script[i++];
          }
        }
        if (script[i] === delim) i += 1;
        return s;
      };
      const pattern = readDelimited();
      const replacement = readDelimited();
      let flags = '';
      while (i < len && /[gipI0-9]/.test(script[i])) {
        flags += script[i++];
      }
      cmds.push({ op: 's', addr1, addr2, pattern, replacement, flags });
    }
  }
  return cmds;
}

function cmdSed(args, state, stdinBuf) {
  let quiet = false;
  let inPlace = false;
  const scripts = [];
  const files = [];

  for (let i = 0; i < args.length; i += 1) {
    const a = args[i];
    if (a === '-n' || a === '--quiet') quiet = true;
    else if (a === '-E' || a === '-r') { /* JS RegExp already supports extended */ }
    else if (a === '-i' || a.startsWith('-i')) inPlace = true;
    else if (a === '-e' && i + 1 < args.length) scripts.push(args[++i]);
    else if (scripts.length === 0 && !a.startsWith('-')) scripts.push(a);
    else files.push(a);
  }
  if (scripts.length === 0) return makeResult(1, '', 'sed: missing script\n');
  const cmds = scripts.flatMap((s) => parseSedCommands(s));

  const runOnText = (text) => {
    const lines = splitLinesPreserve(text);
    const out = [];
    const total = lines.length;
    const addrMatch = (addr, lineNum, line) => {
      if (!addr) return true;
      if (addr.type === 'line') return lineNum === addr.num;
      if (addr.type === 'last') return lineNum === total;
      if (addr.type === 'regex') return addr.re.test(line);
      return false;
    };

    const inRange = cmds.map(() => false);
    for (let idx = 0; idx < lines.length; idx += 1) {
      let line = lines[idx];
      const lineNum = idx + 1;
      let deleted = false;

      for (let cIdx = 0; cIdx < cmds.length; cIdx += 1) {
        const c = cmds[cIdx];
        let active = false;
        if (!c.addr1) {
          active = true;
        } else if (!c.addr2) {
          active = addrMatch(c.addr1, lineNum, line);
        } else {
          if (!inRange[cIdx] && addrMatch(c.addr1, lineNum, line)) {
            inRange[cIdx] = true;
          }
          if (inRange[cIdx]) {
            active = true;
            if (addrMatch(c.addr2, lineNum, line)) {
              inRange[cIdx] = false;
            }
          }
        }
        if (!active) continue;

        if (c.op === 'd') {
          deleted = true;
          break;
        }
        if (c.op === 'p') {
          out.push(line);
        } else if (c.op === 's') {
          const reFlags = `${c.flags.includes('g') ? 'g' : ''}${c.flags.includes('i') || c.flags.includes('I') ? 'i' : ''}`;
          const re = new RegExp(c.pattern, reFlags);
          let matched = false;
          line = line.replace(re, (...mArgs) => {
            matched = true;
            const fullMatch = mArgs[0];
            return c.replacement.replace(/\\([1-9n&\\])|&/g, (tok, g1) => {
              if (tok === '&') return fullMatch;
              if (g1 === 'n') return '\n';
              if (g1 === '&') return '&';
              if (g1 === '\\') return '\\';
              const gIdx = Number.parseInt(g1, 10);
              return mArgs[gIdx] ?? '';
            });
          });
          if (matched && c.flags.includes('p')) {
            out.push(line);
          }
        }
      }
      if (!deleted && !quiet) {
        out.push(line);
      }
    }
    return out.length > 0 ? `${out.join('\n')}\n` : '';
  };

  if (inPlace && files.length > 0) {
    const maxFileBytes = state.maxFileReadBytes || MAX_BUILTIN_READ_FILE_BYTES;
    for (const f of files) {
      const abs = validateSafeWriteTarget(f, state, f);
      const updated = runOnText(readFileBoundedUtf8(abs, maxFileBytes, { label: f }));
      fs.writeFileSync(abs, updated, 'utf8');
    }
    return makeResult(0);
  }
  const inputs = readInputBuffers(files, stdinBuf, state, 'sed');
  const combined = Buffer.concat(inputs.map((x) => x.buf)).toString('utf8');
  return makeResult(0, runOnText(combined));
}

function cmdAwk(args, state, stdinBuf) {
  let fsSep = null;
  const vars = {};
  let program = null;
  const files = [];

  for (let i = 0; i < args.length; i += 1) {
    const a = args[i];
    if (a === '-F' && i + 1 < args.length) fsSep = args[++i];
    else if (a.startsWith('-F') && a.length > 2) fsSep = a.slice(2);
    else if (a === '-v' && i + 1 < args.length) {
      const kv = args[++i];
      const eq = kv.indexOf('=');
      if (eq > 0) vars[kv.slice(0, eq)] = kv.slice(eq + 1);
    } else if (program === null && !a.startsWith('-')) {
      program = a;
    } else {
      files.push(a);
    }
  }
  if (!program) return makeResult(1, '', 'awk: missing program\n');

  // Parse rules: `BEGIN { ... }`, `END { ... }`, `pattern { action }`, `{ action }`, `pattern`
  const rules = [];
  let p = 0;
  while (p < program.length) {
    while (p < program.length && /\s|;/.test(program[p])) p += 1;
    if (p >= program.length) break;
    let pattern = '';
    while (p < program.length && program[p] !== '{') {
      if (program[p] === '"' || program[p] === "'") {
        const q = program[p++];
        pattern += q;
        while (p < program.length && program[p] !== q) {
          if (program[p] === '\\' && p + 1 < program.length) pattern += program[p++];
          pattern += program[p++];
        }
        if (p < program.length) pattern += program[p++];
      } else {
        pattern += program[p++];
      }
    }
    pattern = pattern.trim();
    let action = null;
    if (program[p] === '{') {
      p += 1;
      let depth = 1;
      const start = p;
      while (p < program.length && depth > 0) {
        if (program[p] === '"') {
          p += 1;
          while (p < program.length && program[p] !== '"') {
            if (program[p] === '\\') p += 1;
            p += 1;
          }
        } else if (program[p] === '{') depth += 1;
        else if (program[p] === '}') depth -= 1;
        if (depth > 0) p += 1;
      }
      action = program.slice(start, p).trim();
      if (program[p] === '}') p += 1;
    }
    rules.push({ pattern, action: action === null ? 'print $0' : action });
  }

  const out = [];
  const ofs = ' ';

  const evalExpr = (rawExpr, ctx) => {
    const expr = rawExpr.trim();
    if (!expr) return '';
    if ((expr.startsWith('"') && expr.endsWith('"')) || (expr.startsWith("'") && expr.endsWith("'"))) {
      return expr.slice(1, -1).replace(/\\t/g, '\t').replace(/\\n/g, '\n');
    }
    if (/^-?\d+(\.\d+)?$/.test(expr)) return Number(expr);
    if (expr === '$0') return ctx.line;
    if (expr === '$NF') return ctx.fields[ctx.fields.length - 1] ?? '';
    if (expr === 'NR') return ctx.NR;
    if (expr === 'NF') return ctx.fields.length;
    if (expr === 'FS') return fsSep ?? ' ';
    if (expr === 'OFS') return ofs;
    const dollarNum = /^\$(\d+)$/.exec(expr);
    if (dollarNum) {
      const idx = Number.parseInt(dollarNum[1], 10);
      return idx === 0 ? ctx.line : ctx.fields[idx - 1] ?? '';
    }
    const dollarNFMinus = /^\$\(NF-(\d+)\)$/.exec(expr);
    if (dollarNFMinus) {
      const idx = ctx.fields.length - 1 - Number.parseInt(dollarNFMinus[1], 10);
      return idx >= 0 ? ctx.fields[idx] ?? '' : '';
    }
    const lenCall = /^length\(([^)]*)\)$/.exec(expr);
    if (lenCall) {
      const target = lenCall[1].trim() ? String(evalExpr(lenCall[1], ctx)) : ctx.line;
      return target.length;
    }
    const lowerCall = /^tolower\(([^)]*)\)$/.exec(expr);
    if (lowerCall) return String(evalExpr(lowerCall[1], ctx)).toLowerCase();
    const upperCall = /^toupper\(([^)]*)\)$/.exec(expr);
    if (upperCall) return String(evalExpr(upperCall[1], ctx)).toUpperCase();
    if (Object.prototype.hasOwnProperty.call(vars, expr)) return vars[expr];
    // Simple arithmetic a + b, a - b, a * b, a / b
    const arith = /^(.+?)\s*([+\-*/])\s*(.+)$/.exec(expr);
    if (arith) {
      const l = Number(evalExpr(arith[1], ctx)) || 0;
      const r = Number(evalExpr(arith[3], ctx)) || 0;
      if (arith[2] === '+') return l + r;
      if (arith[2] === '-') return l - r;
      if (arith[2] === '*') return l * r;
      if (arith[2] === '/') return r === 0 ? 0 : l / r;
    }
    return '';
  };

  const evalCond = (cond, ctx) => {
    const c = cond.trim();
    if (!c) return true;
    if (c.startsWith('/') && c.endsWith('/') && c.length > 2) {
      return new RegExp(c.slice(1, -1)).test(ctx.line);
    }
    const regexMatch = /^(.+?)\s*(!?~)\s*\/(.+)\/$/.exec(c);
    if (regexMatch) {
      const val = String(evalExpr(regexMatch[1], ctx));
      const matched = new RegExp(regexMatch[3]).test(val);
      return regexMatch[2] === '!~' ? !matched : matched;
    }
    const cmp = /^(.+?)\s*(==|!=|>=|<=|>|<)\s*(.+)$/.exec(c);
    if (cmp) {
      const lv = evalExpr(cmp[1], ctx);
      const rv = evalExpr(cmp[3], ctx);
      const bothNum =
        (typeof lv === 'number' || /^-?\d+(\.\d+)?$/.test(String(lv))) &&
        (typeof rv === 'number' || /^-?\d+(\.\d+)?$/.test(String(rv)));
      const a = bothNum ? Number(lv) : String(lv);
      const b = bothNum ? Number(rv) : String(rv);
      if (cmp[2] === '==') return a === b;
      if (cmp[2] === '!=') return a !== b;
      if (cmp[2] === '>=') return a >= b;
      if (cmp[2] === '<=') return a <= b;
      if (cmp[2] === '>') return a > b;
      if (cmp[2] === '<') return a < b;
    }
    const v = evalExpr(c, ctx);
    return Boolean(v) && v !== '0';
  };

  const splitTopLevelArgs = (str) => {
    const res = [];
    let cur = '';
    let inQuote = false;
    let depth = 0;
    for (let k = 0; k < str.length; k += 1) {
      const ch = str[k];
      if (ch === '"' && str[k - 1] !== '\\') inQuote = !inQuote;
      else if (!inQuote && ch === '(') depth += 1;
      else if (!inQuote && ch === ')') depth -= 1;
      else if (!inQuote && depth === 0 && ch === ',') {
        res.push(cur.trim());
        cur = '';
        continue;
      }
      cur += ch;
    }
    if (cur.trim()) res.push(cur.trim());
    return res;
  };

  const execAction = (action, ctx) => {
    const stmts = action.split(';').map((s) => s.trim()).filter(Boolean);
    for (const stmt of stmts) {
      if (stmt === 'print') {
        out.push(ctx.line);
      } else if (stmt.startsWith('print ')) {
        const argList = splitTopLevelArgs(stmt.slice(6));
        out.push(argList.map((a) => String(evalExpr(a, ctx))).join(ofs));
      } else if (/^([A-Za-z_]\w*)\s*\+\+$/.test(stmt)) {
        const name = stmt.replace(/\s*\+\+$/, '');
        vars[name] = (Number(vars[name]) || 0) + 1;
      } else if (/^([A-Za-z_]\w*)\s*(\+=|-=|=)\s*(.+)$/.test(stmt)) {
        const m = /^([A-Za-z_]\w*)\s*(\+=|-=|=)\s*(.+)$/.exec(stmt);
        const val = evalExpr(m[3], ctx);
        if (m[2] === '+=') vars[m[1]] = (Number(vars[m[1]]) || 0) + (Number(val) || 0);
        else if (m[2] === '-=') vars[m[1]] = (Number(vars[m[1]]) || 0) - (Number(val) || 0);
        else vars[m[1]] = val;
      }
    }
  };

  for (const r of rules) {
    if (r.pattern === 'BEGIN') execAction(r.action, { line: '', fields: [], NR: 0 });
  }

  const inputs = readInputBuffers(files, stdinBuf, state, 'awk');
  const lines = splitLinesPreserve(Buffer.concat(inputs.map((x) => x.buf)).toString('utf8'));
  const sepRe = fsSep ? new RegExp(fsSep) : null;

  for (let i = 0; i < lines.length; i += 1) {
    const line = lines[i];
    const fields = sepRe ? line.split(sepRe) : line.trim() ? line.trim().split(/\s+/) : [];
    const ctx = { line, fields, NR: i + 1 };
    for (const r of rules) {
      if (r.pattern === 'BEGIN' || r.pattern === 'END') continue;
      if (evalCond(r.pattern, ctx)) {
        execAction(r.action, ctx);
      }
    }
  }

  for (const r of rules) {
    if (r.pattern === 'END') execAction(r.action, { line: '', fields: [], NR: lines.length });
  }

  return makeResult(0, out.length > 0 ? `${out.join('\n')}\n` : '');
}

function computeLineDiffOps(aLines, bLines, normalize) {
  const m = aLines.length;
  const n = bLines.length;
  const aNorm = aLines.map(normalize);
  const bNorm = bLines.map(normalize);

  // LCS DP table
  const dp = Array.from({ length: m + 1 }, () => new Int32Array(n + 1));
  for (let i = m - 1; i >= 0; i -= 1) {
    for (let j = n - 1; j >= 0; j -= 1) {
      if (aNorm[i] === bNorm[j]) dp[i][j] = dp[i + 1][j + 1] + 1;
      else dp[i][j] = Math.max(dp[i + 1][j], dp[i][j + 1]);
    }
  }

  const ops = [];
  let i = 0;
  let j = 0;
  while (i < m && j < n) {
    if (aNorm[i] === bNorm[j]) {
      ops.push({ type: ' ', aIdx: i, bIdx: j, text: aLines[i] });
      i += 1;
      j += 1;
    } else if (dp[i + 1][j] >= dp[i][j + 1]) {
      ops.push({ type: '-', aIdx: i, bIdx: j, text: aLines[i] });
      i += 1;
    } else {
      ops.push({ type: '+', aIdx: i, bIdx: j, text: bLines[j] });
      j += 1;
    }
  }
  while (i < m) ops.push({ type: '-', aIdx: i, bIdx: j, text: aLines[i++] });
  while (j < n) ops.push({ type: '+', aIdx: i, bIdx: j, text: bLines[j++] });
  return ops;
}

function cmdDiff(args, state, stdinBuf) {
  let unified = false;
  let contextLines = 3;
  let brief = false;
  let ignoreCase = false;
  let ignoreSpace = false;
  const files = [];

  for (let i = 0; i < args.length; i += 1) {
    const a = args[i];
    if (a === '-u') unified = true;
    else if (a === '-U' && i + 1 < args.length) {
      unified = true;
      contextLines = Number.parseInt(args[++i], 10) || 3;
    } else if (a === '-q' || a === '--brief') brief = true;
    else if (a === '-i') ignoreCase = true;
    else if (a === '-w' || a === '-b') ignoreSpace = true;
    else if (!a.startsWith('-') || a === '-') files.push(a);
  }
  if (files.length < 2) return makeResult(2, '', 'diff: missing file operand\n');

  const maxFileBytes = state.maxFileReadBytes || MAX_BUILTIN_READ_FILE_BYTES;
  const readFile = (f) => {
    if (f === '-') {
      if (stdinBuf.length > maxFileBytes) {
        throw createFileTooLargeError('diff <stdin>', stdinBuf.length, maxFileBytes);
      }
      return stdinBuf.toString('utf8');
    }
    return readFileBoundedUtf8(resolveSafePath(f, state), maxFileBytes, { label: f });
  };

  const aLines = splitLinesPreserve(readFile(files[0]));
  const bLines = splitLinesPreserve(readFile(files[1]));
  const normalize = (s) => {
    let r = s;
    if (ignoreSpace) r = r.replace(/\s+/g, ' ').trim();
    if (ignoreCase) r = r.toLowerCase();
    return r;
  };

  const ops = computeLineDiffOps(aLines, bLines, normalize);
  const hasChanges = ops.some((o) => o.type !== ' ');
  if (!hasChanges) return makeResult(0, '');
  if (brief) return makeResult(1, `Files ${files[0]} and ${files[1]} differ\n`);

  const out = [];
  if (unified) {
    out.push(`--- ${files[0]}`);
    out.push(`+++ ${files[1]}`);
    // Group changes into hunks
    const changeIndices = [];
    ops.forEach((o, idx) => {
      if (o.type !== ' ') changeIndices.push(idx);
    });
    let hStart = Math.max(0, changeIndices[0] - contextLines);
    let hEnd = Math.min(ops.length - 1, changeIndices[0] + contextLines);
    const hunks = [];
    for (let k = 1; k < changeIndices.length; k += 1) {
      const nextStart = Math.max(0, changeIndices[k] - contextLines);
      if (nextStart <= hEnd + 1) {
        hEnd = Math.min(ops.length - 1, changeIndices[k] + contextLines);
      } else {
        hunks.push([hStart, hEnd]);
        hStart = nextStart;
        hEnd = Math.min(ops.length - 1, changeIndices[k] + contextLines);
      }
    }
    hunks.push([hStart, hEnd]);

    for (const [s, e] of hunks) {
      const slice = ops.slice(s, e + 1);
      const aStart = slice[0].aIdx + 1;
      const bStart = slice[0].bIdx + 1;
      const aCount = slice.filter((o) => o.type !== '+').length;
      const bCount = slice.filter((o) => o.type !== '-').length;
      out.push(`@@ -${aStart},${aCount} +${bStart},${bCount} @@`);
      for (const o of slice) out.push(`${o.type}${o.text}`);
    }
  } else {
    for (const o of ops) {
      if (o.type === '-') out.push(`< ${o.text}`);
      else if (o.type === '+') out.push(`> ${o.text}`);
    }
  }
  return makeResult(1, `${out.join('\n')}\n`);
}

async function cmdXargs(args, state, stdinBuf) {
  let maxArgs = null;
  let replaceStr = null;
  let nullDelim = false;
  let customDelim = null;
  let noRunIfEmpty = false;
  let cmdIdx = 0;

  while (cmdIdx < args.length) {
    const a = args[cmdIdx];
    if (a === '-n' && cmdIdx + 1 < args.length) {
      maxArgs = Math.max(1, Number.parseInt(args[++cmdIdx], 10) || 1);
    } else if (a.startsWith('-n') && a.length > 2) {
      maxArgs = Math.max(1, Number.parseInt(a.slice(2), 10) || 1);
    } else if (a === '-I' && cmdIdx + 1 < args.length) {
      replaceStr = args[++cmdIdx];
    } else if (a.startsWith('-I') && a.length > 2) {
      replaceStr = a.slice(2);
    } else if (a === '-0') {
      nullDelim = true;
    } else if (a === '-d' && cmdIdx + 1 < args.length) {
      customDelim = args[++cmdIdx];
    } else if (a === '-r' || a === '--no-run-if-empty') {
      noRunIfEmpty = true;
    } else {
      break;
    }
    cmdIdx += 1;
  }

  const baseCmd = args.slice(cmdIdx);
  if (baseCmd.length === 0) baseCmd.push('echo');

  const rawText = stdinBuf.toString('utf8');
  let items;
  if (nullDelim) {
    items = rawText.split('\0').filter((s) => s.length > 0);
  } else if (customDelim !== null) {
    items = rawText.split(customDelim).filter((s) => s.length > 0);
  } else if (replaceStr !== null) {
    items = splitLinesPreserve(rawText).filter((s) => s.length > 0);
  } else {
    items = rawText.trim() ? rawText.trim().split(/\s+/) : [];
  }

  if (items.length === 0) {
    if (noRunIfEmpty || replaceStr !== null) return makeResult(0);
    return await executeSingleBuiltin(baseCmd, state, Buffer.alloc(0));
  }

  const outChunks = [];
  const errChunks = [];
  let lastCode = 0;

  if (replaceStr !== null) {
    for (const item of items) {
      const argv = baseCmd.map((tok) => tok.split(replaceStr).join(item));
      const res = await executeSingleBuiltin(argv, state, Buffer.alloc(0));
      if (res.stdout.length) outChunks.push(res.stdout);
      if (res.stderr.length) errChunks.push(res.stderr);
      if (res.exitCode !== 0) lastCode = res.exitCode;
    }
  } else {
    const chunkSize = maxArgs ?? items.length;
    for (let i = 0; i < items.length; i += chunkSize) {
      const batch = items.slice(i, i + chunkSize);
      const res = await executeSingleBuiltin([...baseCmd, ...batch], state, Buffer.alloc(0));
      if (res.stdout.length) outChunks.push(res.stdout);
      if (res.stderr.length) errChunks.push(res.stderr);
      if (res.exitCode !== 0) lastCode = res.exitCode;
    }
  }

  return makeResult(lastCode, Buffer.concat(outChunks), Buffer.concat(errChunks));
}

// ============================================================================
// Lightweight `jq` Engine (., .a.b, .[0], .[], keys, length, map, select, -r, -c, -s, -S, -e)
// ============================================================================

function splitJqTopLevel(expr, delimiter) {
  const parts = [];
  let cur = '';
  let depthParen = 0;
  let depthBrack = 0;
  let depthBrace = 0;
  let inStr = false;
  for (let i = 0; i < expr.length; i += 1) {
    const ch = expr[i];
    if (ch === '"' && expr[i - 1] !== '\\') {
      inStr = !inStr;
      cur += ch;
      continue;
    }
    if (!inStr) {
      if (ch === '(') depthParen += 1;
      else if (ch === ')') depthParen -= 1;
      else if (ch === '[') depthBrack += 1;
      else if (ch === ']') depthBrack -= 1;
      else if (ch === '{') depthBrace += 1;
      else if (ch === '}') depthBrace -= 1;
      else if (
        depthParen === 0 &&
        depthBrack === 0 &&
        depthBrace === 0 &&
        expr.slice(i, i + delimiter.length) === delimiter &&
        !(delimiter === '|' && (expr[i + 1] === '|' || expr[i - 1] === '|'))
      ) {
        parts.push(cur.trim());
        cur = '';
        i += delimiter.length - 1;
        continue;
      }
    }
    cur += ch;
  }
  if (cur.trim()) parts.push(cur.trim());
  return parts;
}

function evalJqFilter(exprRaw, value) {
  const expr = exprRaw.trim();
  if (!expr || expr === '.') return [value];

  // Pipe `a | b`
  const pipeParts = splitJqTopLevel(expr, '|');
  if (pipeParts.length > 1) {
    let cur = [value];
    for (const stage of pipeParts) {
      const next = [];
      for (const v of cur) next.push(...evalJqFilter(stage, v));
      cur = next;
    }
    return cur;
  }

  // Comma `a, b`
  const commaParts = splitJqTopLevel(expr, ',');
  if (commaParts.length > 1) {
    const out = [];
    for (const p of commaParts) out.push(...evalJqFilter(p, value));
    return out;
  }

  // Alternative `a // b`
  const altParts = splitJqTopLevel(expr, '//');
  if (altParts.length > 1) {
    for (const p of altParts) {
      const vals = evalJqFilter(p, value).filter((v) => v !== null && v !== false && v !== undefined);
      if (vals.length > 0) return vals;
    }
    return [null];
  }

  // Parenthesized expression
  if (expr.startsWith('(') && expr.endsWith(')')) {
    return evalJqFilter(expr.slice(1, -1), value);
  }

  // Array construction `[ ... ]`
  if (expr.startsWith('[') && expr.endsWith(']')) {
    const inner = expr.slice(1, -1).trim();
    if (!inner) return [[]];
    return [evalJqFilter(inner, value)];
  }

  // Object construction `{ k: expr, ... }`
  if (expr.startsWith('{') && expr.endsWith('}')) {
    const inner = expr.slice(1, -1).trim();
    if (!inner) return [{}];
    const obj = {};
    for (const entry of splitJqTopLevel(inner, ',')) {
      const colonIdx = entry.indexOf(':');
      if (colonIdx === -1) {
        const k = entry.replace(/^"|"$/g, '');
        obj[k] = value && typeof value === 'object' ? value[k] ?? null : null;
      } else {
        const k = entry.slice(0, colonIdx).trim().replace(/^"|"$/g, '');
        const vExpr = entry.slice(colonIdx + 1).trim();
        const vals = evalJqFilter(vExpr, value);
        obj[k] = vals.length > 0 ? vals[0] : null;
      }
    }
    return [obj];
  }

  // Boolean / comparison operators
  for (const op of ['==', '!=', '>=', '<=', '>', '<']) {
    const parts = splitJqTopLevel(expr, op);
    if (parts.length === 2) {
      const l = evalJqFilter(parts[0], value)[0];
      const r = evalJqFilter(parts[1], value)[0];
      if (op === '==') return [JSON.stringify(l) === JSON.stringify(r)];
      if (op === '!=') return [JSON.stringify(l) !== JSON.stringify(r)];
      if (op === '>=') return [l >= r];
      if (op === '<=') return [l <= r];
      if (op === '>') return [l > r];
      if (op === '<') return [l < r];
    }
  }

  // Literals
  if (expr === 'null') return [null];
  if (expr === 'true') return [true];
  if (expr === 'false') return [false];
  if (/^-?\d+(\.\d+)?$/.test(expr)) return [Number(expr)];
  if (expr.startsWith('"') && expr.endsWith('"')) return [JSON.parse(expr)];

  // Builtin functions
  if (expr === 'keys') {
    if (Array.isArray(value)) return [value.map((_, i) => i)];
    if (value && typeof value === 'object') return [Object.keys(value).sort()];
    throw new Error('jq: keys requires array or object');
  }
  if (expr === 'keys_unsorted') {
    if (Array.isArray(value)) return [value.map((_, i) => i)];
    if (value && typeof value === 'object') return [Object.keys(value)];
    throw new Error('jq: keys_unsorted requires array or object');
  }
  if (expr === 'values') {
    return value !== null && value !== undefined ? [value] : [];
  }
  if (expr === 'length') {
    if (value === null || value === undefined) return [0];
    if (typeof value === 'string' || Array.isArray(value)) return [value.length];
    if (typeof value === 'object') return [Object.keys(value).length];
    return [Math.abs(Number(value))];
  }
  if (expr === 'type') {
    if (value === null) return ['null'];
    if (Array.isArray(value)) return ['array'];
    return [typeof value];
  }
  if (expr === 'empty') return [];
  if (expr === 'not') return [!value];
  if (expr === 'reverse') return [Array.isArray(value) ? [...value].reverse() : value];
  if (expr === 'sort') {
    return [Array.isArray(value) ? [...value].sort((a, b) => (a < b ? -1 : a > b ? 1 : 0)) : value];
  }
  if (expr === 'unique') {
    if (!Array.isArray(value)) return [value];
    const seen = new Set();
    const out = [];
    for (const item of value) {
      const k = JSON.stringify(item);
      if (!seen.has(k)) {
        seen.add(k);
        out.push(item);
      }
    }
    return [out];
  }
  if (expr === 'first') return [Array.isArray(value) ? value[0] ?? null : value];
  if (expr === 'last') return [Array.isArray(value) ? value[value.length - 1] ?? null : value];
  if (expr === 'add') {
    if (!Array.isArray(value) || value.length === 0) return [null];
    if (typeof value[0] === 'number') return [value.reduce((a, b) => a + b, 0)];
    if (typeof value[0] === 'string') return [value.join('')];
    if (Array.isArray(value[0])) return [value.flat()];
    return [Object.assign({}, ...value)];
  }
  if (expr === 'flatten') return [Array.isArray(value) ? value.flat(Infinity) : value];
  if (expr === 'tostring') return [typeof value === 'string' ? value : JSON.stringify(value)];
  if (expr === 'tonumber') return [Number(value)];
  if (expr === 'to_entries') {
    if (value && typeof value === 'object' && !Array.isArray(value)) {
      return [Object.entries(value).map(([k, v]) => ({ key: k, value: v }))];
    }
    return [[]];
  }
  if (expr === 'from_entries') {
    const obj = {};
    if (Array.isArray(value)) {
      for (const item of value) obj[item.key ?? item.name] = item.value;
    }
    return [obj];
  }

  const funcMatch = /^(map|select|has)\(([\s\S]+)\)$/.exec(expr);
  if (funcMatch) {
    const [, fn, inner] = funcMatch;
    if (fn === 'select') {
      const res = evalJqFilter(inner, value);
      return res.some((v) => v !== false && v !== null && v !== undefined) ? [value] : [];
    }
    if (fn === 'map') {
      if (!Array.isArray(value)) throw new Error('jq: map requires array');
      const mapped = [];
      for (const item of value) mapped.push(...evalJqFilter(inner, item));
      return [mapped];
    }
    if (fn === 'has') {
      const key = evalJqFilter(inner, value)[0];
      return [Boolean(value && typeof value === 'object' && Object.prototype.hasOwnProperty.call(value, key))];
    }
  }

  // Path access: `.a.b[0].c[]`
  if (expr.startsWith('.')) {
    let cur = [value];
    let i = 0;
    while (i < expr.length) {
      if (expr[i] === '.') {
        i += 1;
        if (i >= expr.length || expr[i] === '[') continue;
        let key = '';
        if (expr[i] === '"') {
          const endQ = expr.indexOf('"', i + 1);
          key = JSON.parse(expr.slice(i, endQ + 1));
          i = endQ + 1;
        } else {
          const start = i;
          while (i < expr.length && /[A-Za-z0-9_-]/.test(expr[i])) i += 1;
          key = expr.slice(start, i);
        }
        if (expr[i] === '?') i += 1;
        cur = cur.map((v) => (v && typeof v === 'object' ? v[key] ?? null : null));
      } else if (expr[i] === '[') {
        const endB = expr.indexOf(']', i + 1);
        const idxExpr = expr.slice(i + 1, endB).trim();
        i = endB + 1;
        if (expr[i] === '?') i += 1;
        if (idxExpr === '') {
          // .[] iterate array or object values
          const expanded = [];
          for (const v of cur) {
            if (Array.isArray(v)) expanded.push(...v);
            else if (v && typeof v === 'object') expanded.push(...Object.values(v));
          }
          cur = expanded;
        } else if (idxExpr.includes(':')) {
          const [sRaw, eRaw] = idxExpr.split(':');
          const s = sRaw ? Number.parseInt(sRaw, 10) : 0;
          const e = eRaw ? Number.parseInt(eRaw, 10) : undefined;
          cur = cur.map((v) => (Array.isArray(v) || typeof v === 'string' ? v.slice(s, e) : null));
        } else if (idxExpr.startsWith('"') && idxExpr.endsWith('"')) {
          const k = JSON.parse(idxExpr);
          cur = cur.map((v) => (v && typeof v === 'object' ? v[k] ?? null : null));
        } else {
          const idx = Number.parseInt(idxExpr, 10);
          cur = cur.map((v) => {
            if (!Array.isArray(v)) return null;
            const actual = idx < 0 ? v.length + idx : idx;
            return actual >= 0 && actual < v.length ? v[actual] : null;
          });
        }
      } else {
        break;
      }
    }
    return cur;
  }

  throw new Error(`jq: unsupported filter expression: ${expr}`);
}

function sortJsonKeysDeep(val) {
  if (Array.isArray(val)) return val.map(sortJsonKeysDeep);
  if (val && typeof val === 'object') {
    const out = {};
    for (const k of Object.keys(val).sort()) {
      out[k] = sortJsonKeysDeep(val[k]);
    }
    return out;
  }
  return val;
}

function cmdJq(args, state, stdinBuf) {
  let rawOutput = false;
  let compact = false;
  let exitStatus = false;
  let slurp = false;
  let sortKeys = false;
  let nullInput = false;
  let filter = null;
  const files = [];

  for (const a of args) {
    if (a === '-r' || a === '--raw-output') rawOutput = true;
    else if (a === '-c' || a === '--compact-output') compact = true;
    else if (a === '-e' || a === '--exit-status') exitStatus = true;
    else if (a === '-s' || a === '--slurp') slurp = true;
    else if (a === '-S' || a === '--sort-keys') sortKeys = true;
    else if (a === '-n' || a === '--null-input') nullInput = true;
    else if (a.startsWith('-') && a.length > 1 && !a.startsWith('--')) {
      for (const ch of a.slice(1)) {
        if (ch === 'r') rawOutput = true;
        else if (ch === 'c') compact = true;
        else if (ch === 'e') exitStatus = true;
        else if (ch === 's') slurp = true;
        else if (ch === 'S') sortKeys = true;
        else if (ch === 'n') nullInput = true;
      }
    } else if (filter === null) {
      filter = a;
    } else {
      files.push(a);
    }
  }
  if (!filter) filter = '.';

  let parsedInputs = [];
  if (nullInput) {
    parsedInputs = [null];
  } else {
    const inputs = readInputBuffers(files, stdinBuf, state, 'jq');
    const text = Buffer.concat(inputs.map((x) => x.buf)).toString('utf8').trim();
    if (!text) return makeResult(0, '');
    try {
      parsedInputs = [JSON.parse(text)];
    } catch {
      // Try NDJSON (one JSON value per line)
      parsedInputs = splitLinesPreserve(text)
        .filter((l) => l.trim())
        .map((l) => JSON.parse(l));
    }
    if (slurp) parsedInputs = [parsedInputs];
  }

  const results = [];
  for (const doc of parsedInputs) {
    results.push(...evalJqFilter(filter, doc));
  }

  const lines = results.map((v) => {
    const normalized = sortKeys ? sortJsonKeysDeep(v) : v;
    if (rawOutput && typeof normalized === 'string') return normalized;
    return compact ? JSON.stringify(normalized) : JSON.stringify(normalized, null, 2);
  });

  let code = 0;
  if (exitStatus) {
    const last = results[results.length - 1];
    if (results.length === 0 || last === false || last === null || last === undefined) {
      code = 1;
    }
  }
  return makeResult(code, lines.length > 0 ? `${lines.join('\n')}\n` : '');
}

// ============================================================================
// 5. System, Checksums, Compression, Network & Dev Tools
// ============================================================================

function unescapeEcho(str) {
  return str.replace(/\\([abefnrtv\\0])/g, (_, ch) => {
    switch (ch) {
      case 'n': return '\n';
      case 't': return '\t';
      case 'r': return '\r';
      case 'a': return '\x07';
      case 'b': return '\b';
      case 'e': return '\x1b';
      case 'f': return '\f';
      case 'v': return '\v';
      case '0': return '\0';
      case '\\': return '\\';
      default: return `\\${ch}`;
    }
  });
}

function cmdEcho(args) {
  let noNewline = false;
  let interpretEscapes = false;
  let i = 0;
  while (i < args.length && /^-[neE]+$/.test(args[i])) {
    for (const ch of args[i].slice(1)) {
      if (ch === 'n') noNewline = true;
      else if (ch === 'e') interpretEscapes = true;
      else if (ch === 'E') interpretEscapes = false;
    }
    i += 1;
  }
  let text = args.slice(i).join(' ');
  if (interpretEscapes) text = unescapeEcho(text);
  return makeResult(0, noNewline ? text : `${text}\n`);
}

function cmdPrintf(args) {
  if (args.length === 0) return makeResult(0, '');
  const fmt = unescapeEcho(args[0]);
  const vals = args.slice(1);
  let idx = 0;
  const out = fmt.replace(/%(-?\d*(?:\.\d+)?)?([sdfixXo%])/g, (_, widthSpec = '', spec) => {
    if (spec === '%') return '%';
    const raw = vals[idx++] ?? '';
    let formatted;
    if (spec === 's') formatted = String(raw);
    else if (spec === 'd' || spec === 'i') formatted = String(Number.parseInt(raw || '0', 10) || 0);
    else if (spec === 'f') {
      const precMatch = /\.(\d+)$/.exec(widthSpec);
      const prec = precMatch ? Number.parseInt(precMatch[1], 10) : 6;
      formatted = (Number.parseFloat(raw || '0') || 0).toFixed(prec);
    } else if (spec === 'x') formatted = (Number.parseInt(raw || '0', 10) >>> 0).toString(16);
    else if (spec === 'X') formatted = (Number.parseInt(raw || '0', 10) >>> 0).toString(16).toUpperCase();
    else if (spec === 'o') formatted = (Number.parseInt(raw || '0', 10) >>> 0).toString(8);
    else formatted = String(raw);
    const wMatch = /^(-?)(\d+)/.exec(widthSpec);
    if (wMatch) {
      const left = wMatch[1] === '-';
      const width = Number.parseInt(wMatch[2], 10);
      if (formatted.length < width) {
        formatted = left ? formatted.padEnd(width, ' ') : formatted.padStart(width, ' ');
      }
    }
    return formatted;
  });
  return makeResult(0, out);
}

async function cmdEnv(args, state, stdinBuf) {
  let i = 0;
  const overrides = {};
  while (i < args.length) {
    const a = args[i];
    if (a === '-u' && i + 1 < args.length) {
      overrides[args[++i]] = undefined;
      i += 1;
      continue;
    }
    const eq = a.indexOf('=');
    if (eq > 0 && /^[A-Za-z_][A-Za-z0-9_]*$/.test(a.slice(0, eq))) {
      overrides[a.slice(0, eq)] = a.slice(eq + 1);
      i += 1;
      continue;
    }
    break;
  }
  if (i < args.length) {
    const subEnv = { ...state.env };
    for (const [k, v] of Object.entries(overrides)) {
      if (v === undefined) delete subEnv[k];
      else subEnv[k] = v;
    }
    return await executeSingleBuiltin(args.slice(i), { ...state, env: subEnv }, stdinBuf);
  }
  const lines = Object.entries(state.env)
    .filter(([, v]) => v !== undefined)
    .sort(([a], [b]) => a.localeCompare(b))
    .map(([k, v]) => `${k}=${v}`);
  return makeResult(0, lines.length > 0 ? `${lines.join('\n')}\n` : '');
}

function cmdWhich(args) {
  const names = args.filter((a) => !a.startsWith('-'));
  if (names.length === 0) return makeResult(1, '');
  const out = [];
  let missing = 0;
  for (const name of names) {
    const base = path.posix.basename(name);
    if (isBuiltinCommand(base)) {
      out.push(SHELL_INTRINSICS.has(base) ? `${base}: shell built-in command` : `/usr/local/bin/${base}`);
    } else {
      missing += 1;
    }
  }
  return makeResult(missing > 0 ? 1 : 0, out.length > 0 ? `${out.join('\n')}\n` : '');
}

async function cmdCommand(args, state, stdinBuf) {
  if (args[0] === '-v' || args[0] === '-V') {
    const targets = args.slice(1);
    const out = [];
    let missing = 0;
    for (const t of targets) {
      const base = path.posix.basename(t);
      if (isBuiltinCommand(base)) {
        out.push(SHELL_INTRINSICS.has(base) ? base : `/usr/local/bin/${base}`);
      } else {
        missing += 1;
      }
    }
    return makeResult(missing > 0 ? 1 : 0, out.length > 0 ? `${out.join('\n')}\n` : '');
  }
  if (args.length === 0) return makeResult(0);
  return await executeSingleBuiltin(args, state, stdinBuf);
}

function cmdUname(args) {
  const flags = new Set();
  for (const a of args) {
    if (a.startsWith('-')) {
      for (const ch of a.slice(1)) flags.add(ch);
    }
  }
  if (flags.size === 0) flags.add('s');
  const sys = os.platform() === 'darwin' ? 'Darwin' : os.type();
  const nodeName = os.hostname();
  const rel = os.release();
  const mach = os.arch() === 'arm64' ? 'arm64' : os.arch();
  if (flags.has('a')) {
    return makeResult(0, `${sys} ${nodeName} ${rel} GrassBag-iOS-NodeMobile ${mach}\n`);
  }
  const parts = [];
  if (flags.has('s')) parts.push(sys);
  if (flags.has('n')) parts.push(nodeName);
  if (flags.has('r')) parts.push(rel);
  if (flags.has('m') || flags.has('p')) parts.push(mach);
  if (flags.has('o')) parts.push('GrassBag-iOS');
  return makeResult(0, `${parts.join(' ')}\n`);
}

function cmdDate(args) {
  let utc = false;
  let fmt = null;
  let date = new Date();
  for (let i = 0; i < args.length; i += 1) {
    const a = args[i];
    if (a === '-u' || a === '--utc') utc = true;
    else if (a === '-d' && i + 1 < args.length) date = new Date(args[++i]);
    else if (a === '-r' && i + 1 < args.length) date = new Date(Number(args[++i]) * 1000);
    else if (a.startsWith('+')) fmt = a.slice(1);
  }
  if (!fmt) {
    return makeResult(0, `${utc ? date.toUTCString() : date.toString()}\n`);
  }
  const pad = (n) => String(n).padStart(2, '0');
  const Y = utc ? date.getUTCFullYear() : date.getFullYear();
  const M = (utc ? date.getUTCMonth() : date.getMonth()) + 1;
  const D = utc ? date.getUTCDate() : date.getDate();
  const H = utc ? date.getUTCHours() : date.getHours();
  const m = utc ? date.getUTCMinutes() : date.getMinutes();
  const s = utc ? date.getUTCSeconds() : date.getSeconds();
  const formatted = fmt.replace(/%([YmdHMSsFTZ%])/g, (_, tok) => {
    switch (tok) {
      case 'Y': return String(Y);
      case 'm': return pad(M);
      case 'd': return pad(D);
      case 'H': return pad(H);
      case 'M': return pad(m);
      case 'S': return pad(s);
      case 's': return String(Math.floor(date.getTime() / 1000));
      case 'F': return `${Y}-${pad(M)}-${pad(D)}`;
      case 'T': return `${pad(H)}:${pad(m)}:${pad(s)}`;
      case 'Z': return utc ? 'UTC' : 'LOCAL';
      case '%': return '%';
      default: return `%${tok}`;
    }
  });
  return makeResult(0, `${formatted}\n`);
}

function cmdBase64(args, state, stdinBuf) {
  let decode = false;
  const files = [];
  for (let i = 0; i < args.length; i += 1) {
    const a = args[i];
    if (a === '-d' || a === '-D' || a === '--decode') decode = true;
    else if ((a === '-w' || a === '--wrap') && i + 1 < args.length) i += 1;
    else if (!a.startsWith('-') || a === '-') files.push(a);
  }
  const inputs = readInputBuffers(files, stdinBuf, state, 'base64');
  const combined = Buffer.concat(inputs.map((x) => x.buf));
  if (decode) {
    const clean = combined.toString('utf8').replace(/\s+/g, '');
    return makeResult(0, Buffer.from(clean, 'base64'));
  }
  return makeResult(0, `${combined.toString('base64')}\n`);
}

function cmdHash(cmdName, args, state, stdinBuf) {
  let algo = cmdName === 'md5sum' ? 'md5' : cmdName === 'sha256sum' ? 'sha256' : 'sha1';
  const files = [];
  for (let i = 0; i < args.length; i += 1) {
    const a = args[i];
    if (cmdName === 'shasum' && a === '-a' && i + 1 < args.length) {
      const bits = args[++i];
      if (bits === '1') algo = 'sha1';
      else if (bits === '256') algo = 'sha256';
      else if (bits === '384') algo = 'sha384';
      else if (bits === '512') algo = 'sha512';
      else return makeResult(1, '', `shasum: unsupported algorithm: ${bits}\n`);
    } else if (!a.startsWith('-') || a === '-') {
      files.push(a);
    }
  }
  const inputs = readInputBuffers(files, stdinBuf, state, cmdName);
  const lines = inputs.map((inp) => {
    const hex = crypto.createHash(algo).update(inp.buf).digest('hex');
    return `${hex}  ${inp.name}`;
  });
  return makeResult(0, `${lines.join('\n')}\n`);
}

const MAX_GUNZIP_OUTPUT_BYTES = 32 * 1024 * 1024; // 32 MiB
const MAX_TAR_ENTRIES = 10000;
const MAX_TAR_TOTAL_BYTES = 32 * 1024 * 1024; // 32 MiB
const MAX_TAR_DEPTH = 64;
const MAX_CURL_BODY_BYTES = 16 * 1024 * 1024; // 16 MiB
const MAX_CURL_REDIRECTS = 5;
const MAX_NODE_OUTPUT_BYTES = 2 * 1024 * 1024; // 2 MiB
const MAX_GIT_META_FILE_BYTES = 1 * 1024 * 1024; // 1 MiB
const MAX_GIT_BRANCH_DEPTH = 32;
const MAX_GIT_BRANCHES = 2000;

const SENSITIVE_NODE_ENV_PREFIXES = ['IOS_NATIVE_RPC_', 'IOS_SUPERVISOR_', 'GRASSBAG_IOS_SUPERVISOR_', 'GBRIDGE_'];
const SENSITIVE_NODE_ENV_PATTERN =
  /(?:^|_)(?:TOKEN|SECRET|PASSWORD|PASSWD|KEY|COOKIE|CREDENTIAL)(?:$|_)/i;
const PYTHON_BLOCKED_RUNTIME_ENV_KEYS = new Set([
  'PYTHONHOME',
  'PYTHONPATH',
  'DYLD_LIBRARY_PATH',
  'DYLD_INSERT_LIBRARIES',
  'LD_PRELOAD',
  'LD_LIBRARY_PATH',
]);

function isSensitiveSandboxEnvKey(key) {
  const k = String(key || '');
  const upper = k.toUpperCase();
  if (SENSITIVE_NODE_ENV_PREFIXES.some((prefix) => upper.startsWith(prefix))) return true;
  if (SENSITIVE_NODE_ENV_PATTERN.test(k)) return true;
  return false;
}

function safeGunzipSync(buf, maxOutputLength = MAX_GUNZIP_OUTPUT_BYTES) {
  return zlib.gunzipSync(buf, { maxOutputLength });
}

function cmdGzip(cmdName, args, state, stdinBuf) {
  let decompress = cmdName === 'gunzip' || cmdName === 'zcat';
  let toStdout = cmdName === 'zcat';
  let keep = false;
  const files = [];
  for (const a of args) {
    if (a.startsWith('-') && a.length > 1) {
      for (const ch of a.slice(1)) {
        if (ch === 'd') decompress = true;
        else if (ch === 'c') toStdout = true;
        else if (ch === 'k') keep = true;
      }
    } else {
      files.push(a);
    }
  }
  const maxInputBytes = Math.max(state.maxFileReadBytes || MAX_BUILTIN_READ_FILE_BYTES, MAX_GUNZIP_OUTPUT_BYTES);
  if (files.length === 0) {
    if (stdinBuf.length > maxInputBytes) {
      throw createFileTooLargeError(`${cmdName} <stdin>`, stdinBuf.length, maxInputBytes);
    }
    const out = decompress ? safeGunzipSync(stdinBuf) : zlib.gzipSync(stdinBuf);
    return makeResult(0, out);
  }
  const outChunks = [];
  for (const f of files) {
    const abs = resolveSafePath(f, state);
    const data = readFileBoundedBuffer(abs, maxInputBytes, { label: f });
    const res = decompress ? safeGunzipSync(data) : zlib.gzipSync(data);
    if (toStdout) {
      outChunks.push(res);
    } else if (decompress) {
      const outPath = abs.endsWith('.gz') ? abs.slice(0, -3) : `${abs}.out`;
      const safeOutPath = validateSafeWriteTarget(outPath, state, outPath, { rejectAnySymlink: true });
      fs.writeFileSync(safeOutPath, res);
      if (!keep) fs.unlinkSync(abs);
    } else {
      const outPath = `${abs}.gz`;
      const safeOutPath = validateSafeWriteTarget(outPath, state, outPath, { rejectAnySymlink: true });
      fs.writeFileSync(safeOutPath, res);
      if (!keep) fs.unlinkSync(abs);
    }
  }
  return makeResult(0, Buffer.concat(outChunks));
}

// ============================================================================
// Pure-JS USTAR `tar` (with strict path traversal & symlink escape protection)
// ============================================================================

function writeOctal(buf, offset, length, value) {
  const str = Math.max(0, value).toString(8).padStart(length - 1, '0');
  buf.write(str.slice(-(length - 1)), offset, length - 1, 'ascii');
  buf[offset + length - 1] = 0;
}

function buildTarHeader(relName, size, mode, mtimeSec, isDir) {
  const header = Buffer.alloc(512, 0);
  const nameBytes = Buffer.from(relName, 'utf8');
  if (nameBytes.length > 100) {
    // USTAR prefix split
    const slash = relName.lastIndexOf('/', 154);
    if (slash > 0 && relName.length - slash - 1 <= 100) {
      header.write(relName.slice(slash + 1), 0, 100, 'utf8');
      header.write(relName.slice(0, slash), 345, 155, 'utf8');
    } else {
      header.write(relName.slice(0, 100), 0, 100, 'utf8');
    }
  } else {
    nameBytes.copy(header, 0);
  }
  writeOctal(header, 100, 8, mode & 0o777);
  writeOctal(header, 108, 8, 0);
  writeOctal(header, 116, 8, 0);
  writeOctal(header, 124, 12, isDir ? 0 : size);
  writeOctal(header, 136, 12, mtimeSec);
  header.fill(0x20, 148, 156); // checksum placeholder
  header[156] = isDir ? 0x35 : 0x30; // '5' dir, '0' file
  header.write('ustar\0', 257, 6, 'ascii');
  header.write('00', 263, 2, 'ascii');
  let sum = 0;
  for (let i = 0; i < 512; i += 1) sum += header[i];
  writeOctal(header, 148, 7, sum);
  header[155] = 0x20;
  return header;
}

function sanitizeTarEntryName(rawName) {
  const normalized = path.posix.normalize(rawName.replace(/\\/g, '/'));
  if (
    !normalized ||
    normalized.startsWith('/') ||
    normalized === '..' ||
    normalized.startsWith('../') ||
    normalized.includes('/../')
  ) {
    throw new SandboxPathError(`tar: refusing unsafe archive entry path: ${rawName}`);
  }
  return normalized;
}

function parseTarBuffer(buf) {
  if (buf.length > MAX_TAR_TOTAL_BYTES) {
    throw new Error(`tar: archive exceeds maximum allowed size (${MAX_TAR_TOTAL_BYTES} bytes)`);
  }
  const entries = [];
  let offset = 0;
  let totalDataBytes = 0;
  while (offset + 512 <= buf.length) {
    const header = buf.subarray(offset, offset + 512);
    if (header.every((b) => b === 0)) break;
    if (entries.length >= MAX_TAR_ENTRIES) {
      throw new Error(`tar: archive exceeds maximum entry count (${MAX_TAR_ENTRIES})`);
    }
    const rawName = header.subarray(0, 100).toString('utf8').replace(/\0.*$/, '');
    const prefix = header.subarray(345, 500).toString('utf8').replace(/\0.*$/, '');
    const fullName = prefix ? `${prefix}/${rawName}` : rawName;
    const modeStr = header.subarray(100, 108).toString('ascii').replace(/\0.*$/, '').trim();
    const sizeStr = header.subarray(124, 136).toString('ascii').replace(/\0.*$/, '').trim();
    const typeFlag = String.fromCharCode(header[156] || 0x30);

    if (sizeStr !== '' && !/^[0-7]+$/.test(sizeStr)) {
      throw new Error(`tar: invalid octal size in header: ${JSON.stringify(sizeStr)}`);
    }
    const size = sizeStr === '' ? 0 : Number.parseInt(sizeStr, 8);
    if (!Number.isSafeInteger(size) || size < 0) {
      throw new Error(`tar: invalid entry size: ${JSON.stringify(sizeStr)}`);
    }
    const mode = modeStr && /^[0-7]+$/.test(modeStr) ? Number.parseInt(modeStr, 8) : 0o644;

    offset += 512;
    if (size > buf.length - offset) {
      throw new Error(`tar: entry size out of bounds (${size} bytes, remaining ${buf.length - offset} bytes)`);
    }
    totalDataBytes += size;
    if (totalDataBytes > MAX_TAR_TOTAL_BYTES) {
      throw new Error(`tar: total archive payload exceeds limit (${MAX_TAR_TOTAL_BYTES} bytes)`);
    }
    const data = buf.subarray(offset, offset + size);
    const paddedSize = Math.ceil(size / 512) * 512;
    offset += paddedSize;
    if (fullName) {
      entries.push({ name: fullName, typeFlag, size, mode, data });
    }
  }
  return entries;
}

function cmdTar(args, state, stdinBuf) {
  let mode = null; // 'c' | 'x' | 't'
  let useGzip = false;
  let archiveFile = null;
  let verbose = false;
  let chdir = null;
  const items = [];

  for (let i = 0; i < args.length; i += 1) {
    const a = args[i];
    if (a === '-f' && i + 1 < args.length) {
      archiveFile = args[++i];
    } else if (a === '-C' && i + 1 < args.length) {
      chdir = args[++i];
    } else if ((i === 0 && !a.startsWith('-')) || (a.startsWith('-') && !a.startsWith('--'))) {
      const flags = a.startsWith('-') ? a.slice(1) : a;
      for (let j = 0; j < flags.length; j += 1) {
        const ch = flags[j];
        if (ch === 'c' || ch === 'x' || ch === 't') mode = ch;
        else if (ch === 'z') useGzip = true;
        else if (ch === 'v') verbose = true;
        else if (ch === 'f') {
          const rest = flags.slice(j + 1);
          archiveFile = rest || args[++i];
          break;
        }
      }
    } else {
      items.push(a);
    }
  }

  if (!mode) return makeResult(1, '', 'tar: must specify one of -c, -x, or -t\n');
  const baseDir = chdir ? validateSafeDirectoryPath(chdir, state, chdir) : state.cwd;

  if (mode === 'c') {
    if (items.length === 0) return makeResult(1, '', 'tar: Cowardly refusing to create an empty archive\n');
    const maxEntries = state.tarMaxEntries || MAX_TAR_ENTRIES;
    const maxTotalBytes = state.tarMaxTotalBytes || MAX_TAR_TOTAL_BYTES;
    const chunks = [];
    const out = [];
    let entryCount = 0;
    let totalArchiveBytes = 1024; // Reserve 1024-byte EOF trailer

    const addEntry = (absPath, relName, depth = 0) => {
      if (depth > MAX_TAR_DEPTH) {
        throw new Error(`tar: directory nesting exceeds maximum depth (${MAX_TAR_DEPTH})`);
      }
      const st = fs.lstatSync(absPath);
      const cleanRel = relName.replace(/^\.\//, '');
      if (st.isDirectory()) {
        entryCount += 1;
        if (entryCount > maxEntries) {
          throw new Error(`tar: archive exceeds maximum entry count (${maxEntries})`);
        }
        if (totalArchiveBytes + 512 > maxTotalBytes) {
          throw new Error(`tar: archive exceeds maximum allowed size (${maxTotalBytes} bytes)`);
        }
        const dirName = cleanRel.endsWith('/') ? cleanRel : `${cleanRel}/`;
        chunks.push(buildTarHeader(dirName, 0, st.mode, Math.floor(st.mtimeMs / 1000), true));
        totalArchiveBytes += 512;
        if (verbose) out.push(dirName);
        for (const child of fs.readdirSync(absPath).sort()) {
          addEntry(path.join(absPath, child), `${cleanRel}/${child}`, depth + 1);
        }
      } else if (st.isFile()) {
        entryCount += 1;
        if (entryCount > maxEntries) {
          throw new Error(`tar: archive exceeds maximum entry count (${maxEntries})`);
        }
        const projectedPadded = Math.ceil(st.size / 512) * 512;
        if (totalArchiveBytes + 512 + projectedPadded > maxTotalBytes) {
          throw new Error(`tar: archive exceeds maximum allowed size (${maxTotalBytes} bytes)`);
        }
        const remainingDataBudget = Math.max(0, maxTotalBytes - totalArchiveBytes - 512);
        const data = readFileBoundedBuffer(absPath, remainingDataBudget, { noFollow: true, label: cleanRel });
        const pad = (512 - (data.length % 512)) % 512;
        const actualEntryBytes = 512 + data.length + pad;
        if (totalArchiveBytes + actualEntryBytes > maxTotalBytes) {
          throw new Error(`tar: archive exceeds maximum allowed size (${maxTotalBytes} bytes)`);
        }
        chunks.push(buildTarHeader(cleanRel, data.length, st.mode, Math.floor(st.mtimeMs / 1000), false));
        chunks.push(data);
        if (pad > 0) chunks.push(Buffer.alloc(pad, 0));
        totalArchiveBytes += actualEntryBytes;
        if (verbose) out.push(cleanRel);
      }
    };
    for (const item of items) {
      const abs = resolveSafePath(path.isAbsolute(item) ? item : path.join(baseDir, item), state);
      const rel = path.relative(baseDir, abs).replace(/\\/g, '/');
      if (rel.startsWith('..')) {
        throw new SandboxPathError(`tar: path escapes base directory: ${item}`);
      }
      addEntry(abs, rel || path.basename(abs), 0);
    }
    chunks.push(Buffer.alloc(1024, 0)); // EOF trailer
    const rawTar = Buffer.concat(chunks);
    const payload = useGzip ? zlib.gzipSync(rawTar) : rawTar;
    if (archiveFile && archiveFile !== '-') {
      const archiveTarget = validateSafeWriteTarget(archiveFile, state, archiveFile);
      fs.writeFileSync(archiveTarget, payload);
      return makeResult(0, out.length > 0 ? `${out.join('\n')}\n` : '');
    }
    return makeResult(0, payload);
  }

  // Read archive for -t or -x
  const maxArchiveReadBytes = state.tarMaxTotalBytes || MAX_TAR_TOTAL_BYTES;
  const rawArchive =
    archiveFile && archiveFile !== '-'
      ? readFileBoundedBuffer(resolveSafePath(archiveFile, state), maxArchiveReadBytes, { label: archiveFile })
      : stdinBuf.length > maxArchiveReadBytes
        ? (() => {
            throw new Error(`tar: archive exceeds maximum allowed size (${maxArchiveReadBytes} bytes)`);
          })()
        : stdinBuf;
  const tarBuf = useGzip ? safeGunzipSync(rawArchive) : rawArchive;
  const entries = parseTarBuffer(tarBuf);

  if (mode === 't') {
    return makeResult(0, entries.map((e) => e.name).join('\n') + (entries.length ? '\n' : ''));
  }

  // Extract (-x) with strict traversal rejection
  const out = [];
  for (const entry of entries) {
    if (entry.typeFlag === '2' || entry.typeFlag === '1') {
      throw new SandboxPathError(`tar: refusing symlink/hardlink entry in archive: ${entry.name}`);
    }
    const safeRel = sanitizeTarEntryName(entry.name);
    const rawDest = path.join(baseDir, safeRel);
    if (entry.typeFlag === '5' || entry.name.endsWith('/')) {
      const safeDir = validateSafeDirectoryPath(rawDest, state, entry.name);
      if (!safeDir.startsWith(`${baseDir}${path.sep}`) && safeDir !== baseDir) {
        throw new SandboxPathError(`tar: extracted path escapes target directory: ${entry.name}`);
      }
      fs.mkdirSync(safeDir, { recursive: true });
    } else {
      const safeParent = validateSafeDirectoryPath(path.dirname(rawDest), state, entry.name);
      if (!safeParent.startsWith(`${baseDir}${path.sep}`) && safeParent !== baseDir) {
        throw new SandboxPathError(`tar: extracted path escapes target directory: ${entry.name}`);
      }
      const safeFile = validateSafeWriteTarget(path.join(safeParent, path.basename(rawDest)), state, entry.name);
      if (!safeFile.startsWith(`${baseDir}${path.sep}`) && safeFile !== baseDir) {
        throw new SandboxPathError(`tar: extracted path escapes target directory: ${entry.name}`);
      }
      fs.mkdirSync(safeParent, { recursive: true });
      fs.writeFileSync(safeFile, entry.data);
    }
    if (verbose) out.push(entry.name);
  }
  return makeResult(0, out.length > 0 ? `${out.join('\n')}\n` : '');
}

function isBlockedIpv4Octets(a, b, c = 0) {
  // 0.0.0.0/8 (unspecified), 10.0.0.0/8 (RFC 1918), 127.0.0.0/8 (loopback)
  if (a === 0 || a === 10 || a === 127) return true;
  // 100.64.0.0/10 (RFC 6598 CGNAT & Alibaba Cloud IMDS 100.100.100.200)
  if (a === 100 && b >= 64 && b <= 127) return true;
  // 169.254.0.0/16 (link-local & AWS/GCP/Azure IMDS 169.254.169.254)
  if (a === 169 && b === 254) return true;
  // 172.16.0.0/12 (RFC 1918)
  if (a === 172 && b >= 16 && b <= 31) return true;
  // 192.0.0.0/24 (IETF Protocol Assignments), 192.0.2.0/24 (TEST-NET-1), 192.88.99.0/24 (6to4 Relay Anycast)
  if (a === 192 && b === 0 && (c === 0 || c === 2)) return true;
  if (a === 192 && b === 88 && c === 99) return true;
  // 192.168.0.0/16 (RFC 1918)
  if (a === 192 && b === 168) return true;
  // 198.18.0.0/15 (Benchmarking), 198.51.100.0/24 (TEST-NET-2), 203.0.113.0/24 (TEST-NET-3)
  if (a === 198 && (b === 18 || b === 19)) return true;
  if (a === 198 && b === 51 && c === 100) return true;
  if (a === 203 && b === 0 && c === 113) return true;
  // 224.0.0.0/4 (Multicast) & 240.0.0.0/4 (Reserved / Broadcast)
  if (a >= 224) return true;
  return false;
}

function parseIpv4Octets(host) {
  const m = /^(\d{1,3})\.(\d{1,3})\.(\d{1,3})\.(\d{1,3})$/.exec(host);
  if (!m) return null;
  const octets = [Number(m[1]), Number(m[2]), Number(m[3]), Number(m[4])];
  if (octets.some((n) => n < 0 || n > 255)) return null;
  return octets;
}

function parseIpv6Groups(rawHost) {
  let host = String(rawHost || '').trim().toLowerCase();
  if (host.startsWith('[') && host.endsWith(']')) {
    host = host.slice(1, -1);
  }
  const zoneIdx = host.indexOf('%');
  if (zoneIdx >= 0) host = host.slice(0, zoneIdx);
  if (!host || !host.includes(':')) return null;

  // Convert trailing embedded IPv4 (e.g. ::ffff:127.0.0.1, ::ffff:0:10.0.0.1, 64:ff9b::169.254.169.254)
  const lastColon = host.lastIndexOf(':');
  if (lastColon >= 0 && host.slice(lastColon + 1).includes('.')) {
    const v4 = parseIpv4Octets(host.slice(lastColon + 1));
    if (!v4) return null;
    const hi = ((v4[0] << 8) | v4[1]).toString(16);
    const lo = ((v4[2] << 8) | v4[3]).toString(16);
    host = `${host.slice(0, lastColon + 1)}${hi}:${lo}`;
  }

  const parts = host.split('::');
  if (parts.length > 2) return null;
  const head = parts[0] ? parts[0].split(':') : [];
  const tail = parts.length === 2 && parts[1] ? parts[1].split(':') : [];
  const missing = 8 - (head.length + tail.length);
  if (parts.length === 1 && missing !== 0) return null;
  if (parts.length === 2 && missing < 1) return null;

  const full = [...head, ...Array(Math.max(0, missing)).fill('0'), ...tail];
  if (full.length !== 8) return null;
  const groups = [];
  for (const g of full) {
    if (!/^[0-9a-f]{1,4}$/i.test(g)) return null;
    groups.push(Number.parseInt(g, 16));
  }
  return groups;
}

function isBlockedIpv6Groups(g) {
  const [h0, h1, h2, h3, h4, h5, h6, h7] = g;
  // Unspecified (::/128), Loopback (::1/128), and deprecated IPv4-compatible (::/96)
  if (h0 === 0 && h1 === 0 && h2 === 0 && h3 === 0 && h4 === 0 && h5 === 0) return true;
  // IPv4-mapped IPv6 (::ffff:0:0/96)
  if (h0 === 0 && h1 === 0 && h2 === 0 && h3 === 0 && h4 === 0 && h5 === 0xffff) {
    return isBlockedIpv4Octets((h6 >> 8) & 0xff, h6 & 0xff, (h7 >> 8) & 0xff);
  }
  // IPv4-translated / SIIT (::ffff:0:0:0/96, RFC 2765)
  if (h0 === 0 && h1 === 0 && h2 === 0 && h3 === 0 && h4 === 0xffff && h5 === 0) return true;
  // Discard-Only (100::/64, RFC 6666)
  if (h0 === 0x0100 && h1 === 0 && h2 === 0 && h3 === 0) return true;
  // NAT64 Well-Known Prefix (64:ff9b::/96, RFC 6052)
  if (h0 === 0x0064 && h1 === 0xff9b && h2 === 0 && h3 === 0 && h4 === 0 && h5 === 0) return true;
  // NAT64 Local-Use Prefix (64:ff9b:1::/48, RFC 8215)
  if (h0 === 0x0064 && h1 === 0xff9b && h2 === 0x0001) return true;
  // Teredo (2001:0000::/32, RFC 4380)
  if (h0 === 0x2001 && h1 === 0x0000) return true;
  // Benchmarking (2001:2::/48), ORCHID (2001:10::/28, 2001:20::/28), Documentation (2001:db8::/32)
  if (h0 === 0x2001 && h1 === 0x0002 && h2 === 0x0000) return true;
  if (h0 === 0x2001 && ((h1 & 0xfff0) === 0x0010 || (h1 & 0xfff0) === 0x0020)) return true;
  if (h0 === 0x2001 && h1 === 0x0db8) return true;
  // 6to4 (2002::/16, RFC 3056)
  if (h0 === 0x2002) return true;
  // ULA including AWS IPv6 IMDS fd00:ec2::254 (fc00::/7), Link-Local (fe80::/10), Site-Local (fec0::/10), Multicast (ff00::/8)
  if (
    (h0 & 0xfe00) === 0xfc00 ||
    (h0 & 0xffc0) === 0xfe80 ||
    (h0 & 0xffc0) === 0xfec0 ||
    (h0 & 0xff00) === 0xff00
  ) {
    return true;
  }
  return false;
}

function normalizeCurlHost(rawHostname) {
  let host = String(rawHostname || '').trim().toLowerCase();
  if (host.startsWith('[') && host.endsWith(']')) {
    host = host.slice(1, -1);
  }
  while (host.endsWith('.')) {
    host = host.slice(0, -1);
  }
  return host;
}

function isLoopbackCurlTarget(rawHostname) {
  const host = normalizeCurlHost(rawHostname);
  if (!host) return false;
  if (
    host === 'localhost' ||
    host.endsWith('.localhost') ||
    host === 'ip6-localhost' ||
    host === 'ip6-loopback'
  ) {
    return true;
  }
  const v4 = parseIpv4Octets(host);
  if (v4) return v4[0] === 127;
  if (host.includes(':')) {
    const g = parseIpv6Groups(host);
    if (!g) return false;
    return g.slice(0, 7).every((v) => v === 0) && g[7] === 1;
  }
  return false;
}

function isBlockedCurlHostname(rawHostname, { allowLoopback = false } = {}) {
  const host = normalizeCurlHost(rawHostname);
  if (!host) return true;
  if (allowLoopback && isLoopbackCurlTarget(host)) {
    return false;
  }

  if (
    host === 'localhost' ||
    host.endsWith('.localhost') ||
    host === 'ip6-localhost' ||
    host === 'ip6-loopback' ||
    host === 'local' ||
    host.endsWith('.local') ||
    host === 'internal' ||
    host.endsWith('.internal') ||
    host === 'metadata.goog' ||
    host.endsWith('.metadata.goog') ||
    host === 'metadata.google.internal' ||
    host === 'metadata.azure.internal' ||
    host === 'metadata' ||
    host === 'instance-data' ||
    host === 'home.arpa' ||
    host.endsWith('.home.arpa')
  ) {
    return true;
  }

  const v4 = parseIpv4Octets(host);
  if (v4) {
    return isBlockedIpv4Octets(v4[0], v4[1], v4[2]);
  }

  if (host.includes(':')) {
    const g = parseIpv6Groups(host);
    if (!g) return true; // Fail-closed on malformed IPv6 literal
    return isBlockedIpv6Groups(g);
  }

  return false;
}

function normalizeAndValidateCurlUrl(rawUrl, allowLoopback = false) {
  const input = String(rawUrl || '').trim();
  const hasExplicitScheme = /^[a-zA-Z][a-zA-Z0-9+.-]*:(?:\/\/|[^0-9])/.test(input);
  const candidate = hasExplicitScheme ? input : `http://${input}`;
  let parsed;
  try {
    parsed = new URL(candidate);
  } catch {
    return { ok: false, error: `curl: (3) malformed URL: ${rawUrl}` };
  }
  if (parsed.protocol !== 'http:' && parsed.protocol !== 'https:') {
    return { ok: false, error: `curl: (1) unsupported protocol "${parsed.protocol}" (only http/https allowed)` };
  }
  if (isBlockedCurlHostname(parsed.hostname, { allowLoopback })) {
    return {
      ok: false,
      error: `curl: (7) blocked SSRF target (private/loopback/metadata address denied): ${parsed.hostname}`,
    };
  }
  return { ok: true, url: parsed };
}

function racePromiseWithAbort(promise, signal) {
  if (!signal) return promise;
  if (signal.aborted) {
    return Promise.reject(signal.reason || new Error('curl: aborted'));
  }
  return new Promise((resolve, reject) => {
    const onAbort = () => reject(signal.reason || new Error('curl: aborted'));
    signal.addEventListener('abort', onAbort, { once: true });
    promise.then(
      (val) => {
        signal.removeEventListener('abort', onAbort);
        resolve(val);
      },
      (err) => {
        signal.removeEventListener('abort', onAbort);
        reject(err);
      },
    );
  });
}

async function resolveAndValidateCurlHost(
  parsedUrl,
  { allowLoopback = false, dnsLookup = dns.promises.lookup, signal } = {},
) {
  const host = normalizeCurlHost(parsedUrl.hostname);
  if (isBlockedCurlHostname(host, { allowLoopback })) {
    return {
      ok: false,
      error: `curl: (7) blocked SSRF target (private/loopback/metadata address denied): ${parsedUrl.hostname}`,
    };
  }

  const ipv4 = parseIpv4Octets(host);
  const ipv6 = !ipv4 && host.includes(':') ? parseIpv6Groups(host) : null;
  if (ipv4 || ipv6) {
    return {
      ok: true,
      resolved: {
        address: host,
        family: ipv4 ? 4 : 6,
        servername: undefined,
        isIpLiteral: true,
      },
    };
  }

  let records;
  try {
    records = await racePromiseWithAbort(dnsLookup(host, { all: true, verbatim: true }), signal);
  } catch (err) {
    return {
      ok: false,
      error: `curl: (6) Could not resolve host: ${host} (${err instanceof Error ? err.message : String(err)})`,
    };
  }

  if (!Array.isArray(records) || records.length === 0) {
    return { ok: false, error: `curl: (6) Could not resolve host: ${host}` };
  }

  const expectLoopbackOnly = allowLoopback && isLoopbackCurlTarget(host);
  let firstValid = null;

  for (const rec of records) {
    const rawAddr = typeof rec === 'string' ? rec : rec?.address;
    const addr = normalizeCurlHost(rawAddr);
    const addrV4 = parseIpv4Octets(addr);
    const addrV6 = !addrV4 && addr.includes(':') ? parseIpv6Groups(addr) : null;
    if (!addr || (!addrV4 && !addrV6)) {
      return {
        ok: false,
        error: `curl: (7) blocked SSRF target (DNS returned invalid address for ${host}): ${rawAddr}`,
      };
    }
    if (expectLoopbackOnly) {
      if (!isLoopbackCurlTarget(addr)) {
        return {
          ok: false,
          error: `curl: (7) blocked SSRF target (loopback host resolved to non-loopback address ${addr}): ${host}`,
        };
      }
    } else if (isBlockedCurlHostname(addr, { allowLoopback: false })) {
      return {
        ok: false,
        error: `curl: (7) blocked SSRF target (DNS resolved to disallowed address ${addr}): ${host}`,
      };
    }
    if (!firstValid) {
      const fam =
        typeof rec === 'object' && (rec.family === 4 || rec.family === 6)
          ? rec.family
          : addrV6
            ? 6
            : 4;
      firstValid = { address: addr, family: fam };
    }
  }

  return {
    ok: true,
    resolved: {
      address: firstValid.address,
      family: firstValid.family,
      servername: host,
      isIpLiteral: false,
    },
  };
}

function performPinnedCurlRequest(
  parsedUrl,
  {
    method = 'GET',
    headers = {},
    body,
    signal,
    resolved,
    httpRequest = http.request,
    httpsRequest = https.request,
  },
) {
  const isHttps = parsedUrl.protocol === 'https:';
  const transport = isHttps ? httpsRequest : httpRequest;

  const reqHeaders = {};
  let hasHostHeader = false;
  let hasContentLength = false;
  for (const [k, v] of Object.entries(headers || {})) {
    if (v === undefined) continue;
    const lower = k.toLowerCase();
    if (lower === 'host') hasHostHeader = true;
    if (lower === 'content-length') hasContentLength = true;
    reqHeaders[k] = v;
  }
  if (!hasHostHeader) {
    reqHeaders.Host = parsedUrl.host;
  }

  const bodyBuf =
    body === undefined ? null : Buffer.isBuffer(body) ? body : Buffer.from(String(body), 'utf8');
  if (bodyBuf !== null && !hasContentLength) {
    reqHeaders['Content-Length'] = String(bodyBuf.length);
  }

  const reqOptions = {
    protocol: parsedUrl.protocol,
    hostname: resolved.address,
    host: resolved.address,
    port: parsedUrl.port ? Number(parsedUrl.port) : isHttps ? 443 : 80,
    family: resolved.family,
    path: `${parsedUrl.pathname}${parsedUrl.search}`,
    method,
    headers: reqHeaders,
    lookup: (_hostname, opts, cb) => {
      if (typeof opts === 'function') {
        opts(null, resolved.address, resolved.family);
        return;
      }
      if (opts && opts.all) {
        cb(null, [{ address: resolved.address, family: resolved.family }]);
        return;
      }
      cb(null, resolved.address, resolved.family);
    },
  };
  if (isHttps && resolved.servername) {
    reqOptions.servername = resolved.servername;
  }

  return new Promise((resolve, reject) => {
    if (signal?.aborted) {
      reject(signal.reason || new Error('curl: aborted'));
      return;
    }

    let settled = false;
    let req = null;

    const cleanup = () => {
      if (signal) signal.removeEventListener('abort', onAbort);
    };

    const onAbort = () => {
      const err = signal.reason || new Error('curl: aborted');
      if (req && !req.destroyed) req.destroy(err);
      cleanup();
      if (!settled) {
        settled = true;
        reject(err);
      }
    };

    if (signal) {
      signal.addEventListener('abort', onAbort, { once: true });
    }

    try {
      req = transport(reqOptions, (incoming) => {
        cleanup();
        if (settled) {
          try {
            incoming.destroy();
          } catch {}
          return;
        }
        settled = true;
        if (typeof incoming.pause === 'function') {
          incoming.pause();
        }

        const resHeaders = new Headers();
        if (Array.isArray(incoming.rawHeaders)) {
          for (let i = 0; i + 1 < incoming.rawHeaders.length; i += 2) {
            try {
              resHeaders.append(incoming.rawHeaders[i], incoming.rawHeaders[i + 1]);
            } catch {}
          }
        } else if (incoming.headers && typeof incoming.headers === 'object') {
          for (const [k, v] of Object.entries(incoming.headers)) {
            if (v === undefined) continue;
            try {
              if (Array.isArray(v)) {
                for (const item of v) resHeaders.append(k, String(item));
              } else {
                resHeaders.append(k, String(v));
              }
            } catch {}
          }
        }

        let bodyConsumed = false;
        let bodyCancelled = false;
        const cancelBody = () => {
          if (bodyCancelled) return;
          bodyCancelled = true;
          try {
            incoming.destroy();
          } catch {}
          try {
            if (req && !req.destroyed) req.destroy();
          } catch {}
        };

        const readBodyWithLimit = (limitBytes) => {
          if (bodyConsumed) {
            return Promise.resolve({ exceeded: false, buffer: Buffer.alloc(0) });
          }
          bodyConsumed = true;
          const contentLengthRaw = resHeaders.get('content-length');
          if (contentLengthRaw) {
            const declared = Number.parseInt(contentLengthRaw, 10);
            if (Number.isFinite(declared) && declared > limitBytes) {
              cancelBody();
              return Promise.resolve({ exceeded: true, buffer: Buffer.alloc(0) });
            }
          }
          if (incoming.readableEnded) {
            return Promise.resolve({ exceeded: false, buffer: Buffer.alloc(0) });
          }
          return new Promise((resolveBody, rejectBody) => {
            const chunks = [];
            let total = 0;
            let done = false;
            const finishBody = (err, val) => {
              if (done) return;
              done = true;
              if (signal) signal.removeEventListener('abort', onBodyAbort);
              if (err) rejectBody(err);
              else resolveBody(val);
            };
            const onBodyAbort = () => {
              cancelBody();
              finishBody(signal.reason || new Error('curl: aborted'));
            };
            if (signal?.aborted) {
              onBodyAbort();
              return;
            }
            if (signal) {
              signal.addEventListener('abort', onBodyAbort, { once: true });
            }
            incoming.on('data', (chunk) => {
              if (done) return;
              const buf = Buffer.isBuffer(chunk) ? chunk : Buffer.from(chunk);
              if (total + buf.length > limitBytes) {
                const remaining = limitBytes - total;
                if (remaining > 0) {
                  chunks.push(buf.subarray(0, remaining));
                  total += remaining;
                }
                cancelBody();
                finishBody(null, { exceeded: true, buffer: Buffer.concat(chunks, total) });
                return;
              }
              chunks.push(buf);
              total += buf.length;
            });
            incoming.on('end', () => {
              finishBody(null, { exceeded: false, buffer: Buffer.concat(chunks, total) });
            });
            incoming.on('error', (err) => {
              if (bodyCancelled) {
                finishBody(null, { exceeded: true, buffer: Buffer.concat(chunks, total) });
              } else {
                finishBody(err);
              }
            });
            incoming.on('close', () => {
              if (!done) {
                if (incoming.complete) {
                  finishBody(null, { exceeded: false, buffer: Buffer.concat(chunks, total) });
                } else if (bodyCancelled) {
                  finishBody(null, { exceeded: true, buffer: Buffer.concat(chunks, total) });
                } else {
                  finishBody(new Error('curl: connection closed prematurely'));
                }
              }
            });
            if (typeof incoming.resume === 'function') {
              incoming.resume();
            }
          });
        };

        resolve({
          status: incoming.statusCode || 0,
          statusText: incoming.statusMessage || '',
          headers: resHeaders,
          body: { cancel: cancelBody },
          _readBodyWithLimit: readBodyWithLimit,
        });
      });

      req.on('error', (err) => {
        cleanup();
        if (!settled) {
          settled = true;
          reject(err);
        }
      });

      if (bodyBuf !== null) {
        req.write(bodyBuf);
      }
      req.end();
    } catch (err) {
      cleanup();
      if (!settled) {
        settled = true;
        reject(err);
      }
    }
  });
}

async function readResponseBodyWithLimit(resp, maxBytes) {
  if (typeof resp._readBodyWithLimit === 'function') {
    return await resp._readBodyWithLimit(maxBytes);
  }
  const contentLengthRaw = resp.headers?.get?.('content-length');
  if (contentLengthRaw) {
    const declared = Number.parseInt(contentLengthRaw, 10);
    if (Number.isFinite(declared) && declared > maxBytes) {
      try {
        await resp.body?.cancel();
      } catch {}
      return { exceeded: true, buffer: Buffer.alloc(0) };
    }
  }
  if (!resp.body || typeof resp.body.getReader !== 'function') {
    const buf = Buffer.from(await resp.arrayBuffer());
    if (buf.length > maxBytes) {
      return { exceeded: true, buffer: buf.subarray(0, maxBytes) };
    }
    return { exceeded: false, buffer: buf };
  }
  const reader = resp.body.getReader();
  const chunks = [];
  let total = 0;
  try {
    while (true) {
      const { done, value } = await reader.read();
      if (done) break;
      const chunk = Buffer.from(value.buffer, value.byteOffset, value.byteLength);
      if (total + chunk.length > maxBytes) {
        const remaining = maxBytes - total;
        if (remaining > 0) {
          chunks.push(chunk.subarray(0, remaining));
          total += remaining;
        }
        try {
          await reader.cancel();
        } catch {}
        return { exceeded: true, buffer: Buffer.concat(chunks, total) };
      }
      chunks.push(chunk);
      total += chunk.length;
    }
  } finally {
    reader.releaseLock();
  }
  return { exceeded: false, buffer: Buffer.concat(chunks, total) };
}

async function cmdCurl(args, state) {
  let method = null;
  const headers = {};
  let body = undefined;
  let outputPath = null;
  let headOnly = false;
  let includeHeaders = false;
  let followRedirects = false;
  let failOnError = false;
  let maxTimeSec = 30;
  let writeOut = null;
  let url = null;

  for (let i = 0; i < args.length; i += 1) {
    const a = args[i];
    if (a === '-s' || a === '-S' || a === '-sS' || a === '-Ss' || a === '--silent' || a === '--show-error') {
      // handled silently by default
    } else if (a === '-L' || a === '--location') followRedirects = true;
    else if (a === '-I' || a === '--head') {
      headOnly = true;
      method = method || 'HEAD';
    } else if (a === '-i' || a === '--include') includeHeaders = true;
    else if (a === '-f' || a === '--fail') failOnError = true;
    else if ((a === '-X' || a === '--request') && i + 1 < args.length) method = args[++i];
    else if ((a === '-H' || a === '--header') && i + 1 < args.length) {
      const h = args[++i];
      const colon = h.indexOf(':');
      if (colon > 0) headers[h.slice(0, colon).trim()] = h.slice(colon + 1).trim();
    } else if ((a === '-d' || a === '--data' || a === '--data-raw' || a === '--data-binary') && i + 1 < args.length) {
      body = args[++i];
      if (!method) method = 'POST';
    } else if ((a === '-o' || a === '--output') && i + 1 < args.length) {
      outputPath = args[++i];
    } else if ((a === '-m' || a === '--max-time') && i + 1 < args.length) {
      maxTimeSec = Math.max(0.1, Number.parseFloat(args[++i]) || 30);
    } else if ((a === '-A' || a === '--user-agent') && i + 1 < args.length) {
      headers['user-agent'] = args[++i];
    } else if ((a === '-u' || a === '--user') && i + 1 < args.length) {
      headers.authorization = `Basic ${Buffer.from(args[++i], 'utf8').toString('base64')}`;
    } else if ((a === '-w' || a === '--write-out') && i + 1 < args.length) {
      writeOut = args[++i];
    } else if (!a.startsWith('-')) {
      url = a;
    }
  }

  if (!url) return makeResult(2, '', 'curl: no URL specified\n');

  const allowLoopback = Boolean(state.allowLoopbackCurl);
  const customFetch = state.curlFetch || null;
  const customDnsLookup = state.curlDnsLookup || null;
  const maxBytes = state.curlMaxBytes || MAX_CURL_BODY_BYTES;

  const initialCheck = normalizeAndValidateCurlUrl(url, allowLoopback);
  if (!initialCheck.ok) {
    return makeResult(1, '', `${initialCheck.error}\n`);
  }

  if (outputPath && outputPath !== '/dev/null') {
    validateSafeWriteTarget(outputPath, state, outputPath);
  }

  const signals = [AbortSignal.timeout(Math.round(maxTimeSec * 1000))];
  if (state.signal) signals.push(state.signal);
  const signal = signals.length > 1 ? AbortSignal.any(signals) : signals[0];

  let currentUrl = initialCheck.url;
  let currentMethod = method || 'GET';
  let currentHeaders = { ...headers };
  let currentBody = body;
  let resp = null;

  for (let hop = 0; ; hop += 1) {
    if (customFetch) {
      if (customDnsLookup) {
        const dnsCheck = await resolveAndValidateCurlHost(currentUrl, {
          allowLoopback,
          dnsLookup: customDnsLookup,
          signal,
        });
        if (!dnsCheck.ok) {
          return makeResult(1, '', `${dnsCheck.error}\n`);
        }
      }
      resp = await customFetch(currentUrl.href, {
        method: currentMethod,
        headers: currentHeaders,
        body: currentBody,
        redirect: 'manual',
        signal,
      });
    } else {
      const dnsCheck = await resolveAndValidateCurlHost(currentUrl, {
        allowLoopback,
        dnsLookup: customDnsLookup || dns.promises.lookup,
        signal,
      });
      if (!dnsCheck.ok) {
        return makeResult(1, '', `${dnsCheck.error}\n`);
      }
      resp = await performPinnedCurlRequest(currentUrl, {
        method: currentMethod,
        headers: currentHeaders,
        body: currentBody,
        signal,
        resolved: dnsCheck.resolved,
        httpRequest: state.curlHttpRequest || http.request,
        httpsRequest: state.curlHttpsRequest || https.request,
      });
    }

    const isRedirect =
      resp.status === 301 ||
      resp.status === 302 ||
      resp.status === 303 ||
      resp.status === 307 ||
      resp.status === 308;

    if (!followRedirects || !isRedirect) {
      break;
    }

    const location = resp.headers?.get?.('location');
    if (!location) {
      break;
    }

    try {
      await resp.body?.cancel();
    } catch {}

    if (hop >= MAX_CURL_REDIRECTS) {
      return makeResult(47, '', `curl: (47) Maximum (${MAX_CURL_REDIRECTS}) redirects followed\n`);
    }

    let resolvedNext;
    try {
      resolvedNext = new URL(location, currentUrl).href;
    } catch {
      return makeResult(3, '', `curl: (3) invalid redirect Location: ${location}\n`);
    }

    const nextCheck = normalizeAndValidateCurlUrl(resolvedNext, allowLoopback);
    if (!nextCheck.ok) {
      return makeResult(1, '', `${nextCheck.error}\n`);
    }

    if (nextCheck.url.origin !== currentUrl.origin) {
      const stripped = {};
      for (const [k, v] of Object.entries(currentHeaders)) {
        const lower = k.toLowerCase();
        if (lower === 'authorization' || lower === 'cookie') continue;
        stripped[k] = v;
      }
      currentHeaders = stripped;
    }

    if (resp.status === 303 || ((resp.status === 301 || resp.status === 302) && currentMethod === 'POST')) {
      currentMethod = 'GET';
      currentBody = undefined;
    }

    currentUrl = nextCheck.url;
  }

  if (failOnError && resp.status >= 400) {
    try {
      await resp.body?.cancel();
    } catch {}
    return makeResult(22, '', `curl: (22) The requested URL returned error: ${resp.status}\n`);
  }

  const headerLines = [`HTTP/1.1 ${resp.status} ${resp.statusText || ''}`.trim()];
  resp.headers.forEach((v, k) => headerLines.push(`${k}: ${v}`));
  const headerBlock = `${headerLines.join('\r\n')}\r\n\r\n`;

  let bodyBuf;
  if (headOnly) {
    try {
      await resp.body?.cancel();
    } catch {}
    bodyBuf = Buffer.alloc(0);
  } else {
    const readRes = await readResponseBodyWithLimit(resp, maxBytes);
    if (readRes.exceeded) {
      return makeResult(
        63,
        '',
        `curl: (63) response body exceeded maximum allowed size (${maxBytes} bytes)\n`,
      );
    }
    bodyBuf = readRes.buffer;
  }

  let outBuf = headOnly
    ? Buffer.from(headerBlock, 'utf8')
    : includeHeaders
      ? Buffer.concat([Buffer.from(headerBlock, 'utf8'), bodyBuf])
      : bodyBuf;

  if (outputPath) {
    if (outputPath !== '/dev/null') {
      const abs = validateSafeWriteTarget(outputPath, state, outputPath);
      fs.writeFileSync(abs, outBuf);
    }
    outBuf = Buffer.alloc(0);
  }
  if (writeOut) {
    const rendered = writeOut
      .replace(/%\{http_code\}/g, String(resp.status))
      .replace(/%\{size_download\}/g, String(bodyBuf.length))
      .replace(/\\n/g, '\n');
    outBuf = Buffer.concat([outBuf, Buffer.from(rendered, 'utf8')]);
  }
  return makeResult(0, outBuf);
}

function sanitizeNodeSandboxEnv(rawEnv = {}) {
  const safeEnv = Object.create(null);
  for (const [k, v] of Object.entries(rawEnv)) {
    if (isSensitiveSandboxEnvKey(k)) continue;
    safeEnv[k] = String(v ?? '');
  }
  return Object.freeze(safeEnv);
}

function truncateUtf8BufferSafe(buf, maxBytes) {
  if (buf.length <= maxBytes) return buf;
  let end = maxBytes;
  // Walk back past any incomplete multi-byte UTF-8 sequence at the cut boundary
  while (end > 0 && (buf[end] & 0xc0) === 0x80) {
    end -= 1;
  }
  if (end > 0) {
    const lead = buf[end - 1];
    let seqLen = 1;
    if ((lead & 0xe0) === 0xc0) seqLen = 2;
    else if ((lead & 0xf0) === 0xe0) seqLen = 3;
    else if ((lead & 0xf8) === 0xf0) seqLen = 4;
    if (end - 1 + seqLen > maxBytes) {
      end -= 1;
    }
  }
  return buf.subarray(0, Math.max(0, end));
}

function createBoundedNodeOutputCollector(maxBytes) {
  const chunks = [];
  let usedBytes = 0;
  let truncated = false;

  const pushLine = (raw) => {
    if (truncated) return;
    const str = String(raw);
    const sepBytes = chunks.length > 0 ? 1 : 0;
    const avail = maxBytes - usedBytes - sepBytes;
    if (avail <= 0) {
      truncated = true;
      return;
    }
    const candidate = str.length <= avail ? str : str.slice(0, avail);
    const encoded = Buffer.from(candidate, 'utf8');
    if (str.length > avail || encoded.length > avail) {
      const safeSlice = truncateUtf8BufferSafe(encoded, avail).toString('utf8');
      if (safeSlice.length > 0 || chunks.length === 0) {
        chunks.push(safeSlice);
      }
      usedBytes = maxBytes;
      truncated = true;
    } else {
      chunks.push(candidate);
      usedBytes += sepBytes + encoded.length;
    }
  };

  const render = () => {
    if (chunks.length === 0 && !truncated) return '';
    let text = chunks.length > 0 ? `${chunks.join('\n')}\n` : '';
    if (truncated) {
      text += `[输出已截断：超过 ${maxBytes} 字节上限 (output truncated)]\n`;
    }
    return text;
  };

  return { pushLine, render };
}

function cmdNode(args, state) {
  if (args.length === 0 || args.includes('-v') || args.includes('--version')) {
    return makeResult(0, `${process.version}\n`);
  }
  let code = null;
  let printResult = false;
  const maxFileBytes = state.maxFileReadBytes || MAX_BUILTIN_READ_FILE_BYTES;
  for (let i = 0; i < args.length; i += 1) {
    const a = args[i];
    if ((a === '-e' || a === '--eval') && i + 1 < args.length) {
      code = args[++i];
      break;
    }
    if ((a === '-p' || a === '--print') && i + 1 < args.length) {
      code = args[++i];
      printResult = true;
      break;
    }
    if (!a.startsWith('-')) {
      const abs = resolveSafePath(a, state);
      code = readFileBoundedUtf8(abs, maxFileBytes, { label: a });
      break;
    }
  }
  if (code === null) {
    return makeResult(1, '', 'node: interactive REPL is unavailable in non-TTY mode; use `node -e "<code>"`\n');
  }

  const maxOutBytes = state.nodeMaxOutputBytes || MAX_NODE_OUTPUT_BYTES;
  const outCollector = createBoundedNodeOutputCollector(maxOutBytes);
  const errCollector = createBoundedNodeOutputCollector(maxOutBytes);

  const sandbox = Object.create(null);
  const ctx = vm.createContext(sandbox, {
    codeGeneration: { strings: false, wasm: false },
  });

  const emitOut = Object.freeze(
    Object.setPrototypeOf((line) => {
      try {
        outCollector.pushLine(line);
      } catch {}
    }, null),
  );
  const emitErr = Object.freeze(
    Object.setPrototypeOf((line) => {
      try {
        errCollector.pushLine(line);
      } catch {}
    }, null),
  );

  const safeEnv = sanitizeNodeSandboxEnv(state.env);
  const bootstrapData = Object.freeze(
    Object.assign(Object.create(null), {
      emitOut,
      emitErr,
      version: String(process.version),
      platform: String(process.platform),
      arch: String(process.arch),
      cwd: String(state.cwd),
      argvJson: JSON.stringify(['node', ...args.map(String)]),
      env: safeEnv,
    }),
  );

  const installGlobals = vm.runInContext(
    `(function(d) {
      'use strict';
      const fmt = (vals) => {
        const parts = [];
        for (let i = 0; i < vals.length; i += 1) {
          const v = vals[i];
          if (typeof v === 'string') {
            parts.push(v);
          } else {
            try {
              const s = JSON.stringify(v);
              parts.push(s === undefined ? String(v) : s);
            } catch {
              parts.push(String(v));
            }
          }
        }
        return parts.join(' ');
      };
      const emitOut = d.emitOut;
      const emitErr = d.emitErr;
      const cwdStr = d.cwd;

      const consoleObj = Object.create(null);
      consoleObj.log = (...v) => emitOut(fmt(v));
      consoleObj.info = (...v) => emitOut(fmt(v));
      consoleObj.warn = (...v) => emitErr(fmt(v));
      consoleObj.error = (...v) => emitErr(fmt(v));
      Object.freeze(consoleObj);

      const envObj = Object.create(null);
      const envKeys = Object.keys(d.env);
      for (let i = 0; i < envKeys.length; i += 1) {
        envObj[envKeys[i]] = d.env[envKeys[i]];
      }
      Object.freeze(envObj);

      const argvArr = Object.freeze(JSON.parse(d.argvJson));

      const processObj = Object.create(null);
      processObj.version = d.version;
      processObj.platform = d.platform;
      processObj.arch = d.arch;
      processObj.cwd = () => cwdStr;
      processObj.env = envObj;
      processObj.argv = argvArr;
      Object.freeze(processObj);

      Object.defineProperty(globalThis, 'console', {
        value: consoleObj,
        writable: false,
        enumerable: true,
        configurable: false,
      });
      Object.defineProperty(globalThis, 'process', {
        value: processObj,
        writable: false,
        enumerable: true,
        configurable: false,
      });
      Object.setPrototypeOf(globalThis, null);
    })`,
    ctx,
    { timeout: 1000 },
  );
  installGlobals(bootstrapData);

  const val = vm.runInContext(code, ctx, { timeout: 5000 });
  if (printResult) {
    if (typeof val === 'string') {
      outCollector.pushLine(val);
    } else {
      try {
        const serialized = JSON.stringify(val);
        outCollector.pushLine(serialized === undefined ? String(val) : serialized);
      } catch {
        outCollector.pushLine(String(val));
      }
    }
  }
  return makeResult(0, outCollector.render(), errCollector.render());
}

// ============================================================================
// Read-only Local `git` Support (reads `.git/HEAD`, refs, config directly)
// ============================================================================

function resolveCanonicalGitDir(gitDir, allowedRoots) {
  let realGitDir;
  try {
    realGitDir = fs.realpathSync(gitDir);
  } catch {
    throw new SandboxPathError(`git: invalid git directory: ${gitDir}`);
  }
  if (!isWithinAllowedRoots(realGitDir, allowedRoots)) {
    throw new SandboxPathError(`git: EACCES: git directory outside sandbox root: ${gitDir}`);
  }
  return realGitDir;
}

function validateSafeGitRelPath(relPath) {
  const raw = String(relPath ?? '');
  if (!raw || raw.includes('\0') || raw.includes('\\') || path.isAbsolute(raw)) {
    throw new SandboxPathError(`git: EACCES: unsafe git metadata path: ${relPath}`);
  }
  const segments = raw.split('/');
  if (segments.length === 0 || segments.some((s) => s === '' || s === '.' || s === '..')) {
    throw new SandboxPathError(`git: EACCES: path traversal outside git directory: ${relPath}`);
  }
  return segments;
}

function readSafeGitMetaFile(gitDir, relPath, allowedRoots, maxBytes = MAX_GIT_META_FILE_BYTES) {
  const baseDir = resolveCanonicalGitDir(gitDir, allowedRoots);
  const segments = validateSafeGitRelPath(relPath);

  let current = baseDir;
  for (let i = 0; i < segments.length; i += 1) {
    current = path.join(current, segments[i]);
    let st;
    try {
      st = fs.lstatSync(current);
    } catch (err) {
      if (err && (err.code === 'ENOENT' || err.code === 'ENOTDIR')) {
        return null;
      }
      throw err;
    }
    if (st.isSymbolicLink()) {
      throw new SandboxPathError(`git: EACCES: refusing symbolic link in git metadata: ${relPath}`);
    }
    const isLast = i === segments.length - 1;
    if (!isLast && !st.isDirectory()) {
      return null;
    }
    if (isLast && !st.isFile()) {
      return null;
    }
  }

  let realFile;
  try {
    realFile = fs.realpathSync(current);
  } catch (err) {
    if (err && err.code === 'ENOENT') return null;
    throw err;
  }
  if (!isPathWithinBase(realFile, baseDir) || !isWithinAllowedRoots(realFile, allowedRoots)) {
    throw new SandboxPathError(`git: EACCES: metadata path escapes git directory: ${relPath}`);
  }
  return readFileBoundedUtf8(realFile, maxBytes, { noFollow: true, label: `.git/${relPath}` });
}

function findGitDir(startDir, allowedRoots) {
  let cur = startDir;
  while (isWithinAllowedRoots(cur, allowedRoots)) {
    const candidate = path.join(cur, '.git');
    let st = null;
    try {
      st = fs.lstatSync(candidate);
    } catch {
      st = null;
    }
    if (st) {
      if (st.isDirectory()) {
        const realGit = safeRealpath(candidate);
        if (isWithinAllowedRoots(realGit, allowedRoots)) {
          return { gitDir: realGit, workTree: cur };
        }
      } else if (st.isFile()) {
        const content = readFileBoundedUtf8(candidate, MAX_GIT_META_FILE_BYTES, {
          noFollow: true,
          label: '.git',
        }).trim();
        const m = /^gitdir:\s*(.+)$/.exec(content);
        if (m) {
          const resolved = canonicalizePath(path.resolve(cur, m[1].trim()));
          if (isWithinAllowedRoots(resolved, allowedRoots)) {
            try {
              const gst = fs.statSync(resolved);
              if (gst.isDirectory()) {
                return { gitDir: fs.realpathSync(resolved), workTree: cur };
              }
            } catch {}
          }
        }
      }
    }
    const parent = path.dirname(cur);
    if (parent === cur) break;
    cur = parent;
  }
  return null;
}

function readGitRef(gitDir, refName, allowedRoots) {
  validateSafeGitRelPath(refName);
  const looseContent = readSafeGitMetaFile(gitDir, refName, allowedRoots);
  if (looseContent !== null) {
    return looseContent.trim();
  }
  const packedContent = readSafeGitMetaFile(gitDir, 'packed-refs', allowedRoots);
  if (packedContent !== null) {
    for (const line of splitLinesPreserve(packedContent)) {
      if (line.startsWith('#') || line.startsWith('^')) continue;
      const parts = line.trim().split(/\s+/);
      if (parts.length >= 2 && parts[1] === refName) return parts[0];
    }
  }
  return null;
}

function readGitHead(gitDir, allowedRoots) {
  const headContent = readSafeGitMetaFile(gitDir, 'HEAD', allowedRoots);
  if (headContent === null) return { branch: null, sha: null };
  const raw = headContent.trim();
  const sym = /^ref:\s*(.+)$/.exec(raw);
  if (sym) {
    const ref = sym[1].trim();
    const sha = readGitRef(gitDir, ref, allowedRoots);
    const branch = ref.startsWith('refs/heads/') ? ref.slice('refs/heads/'.length) : ref;
    return { branch, ref, sha };
  }
  return { branch: null, ref: null, sha: raw };
}

function parseGitConfig(gitDir, allowedRoots) {
  const map = new Map();
  const cfgContent = readSafeGitMetaFile(gitDir, 'config', allowedRoots);
  if (cfgContent === null) return map;
  let section = '';
  for (const rawLine of splitLinesPreserve(cfgContent)) {
    const line = rawLine.trim();
    if (!line || line.startsWith('#') || line.startsWith(';')) continue;
    const sec = /^\[([A-Za-z0-9-]+)(?:\s+"([^"]+)")?\]$/.exec(line);
    if (sec) {
      section = sec[2] ? `${sec[1].toLowerCase()}.${sec[2]}` : sec[1].toLowerCase();
      continue;
    }
    const eq = line.indexOf('=');
    if (eq > 0 && section) {
      const k = `${section}.${line.slice(0, eq).trim().toLowerCase()}`;
      map.set(k, line.slice(eq + 1).trim());
    }
  }
  return map;
}

function listGitBranches(gitDir, allowedRoots) {
  const baseDir = resolveCanonicalGitDir(gitDir, allowedRoots);
  const branches = new Set();

  const refsDir = path.join(baseDir, 'refs');
  const headsDir = path.join(refsDir, 'heads');
  let canWalkHeads = false;
  try {
    const refsSt = fs.lstatSync(refsDir);
    if (refsSt.isSymbolicLink()) {
      throw new SandboxPathError('git: EACCES: refusing symbolic link in git metadata: refs');
    }
    if (refsSt.isDirectory()) {
      const headsSt = fs.lstatSync(headsDir);
      if (headsSt.isSymbolicLink()) {
        throw new SandboxPathError('git: EACCES: refusing symbolic link in git metadata: refs/heads');
      }
      if (headsSt.isDirectory()) {
        const realHeads = fs.realpathSync(headsDir);
        if (!isPathWithinBase(realHeads, baseDir) || !isWithinAllowedRoots(realHeads, allowedRoots)) {
          throw new SandboxPathError('git: EACCES: refs/heads escapes git directory');
        }
        canWalkHeads = true;
      }
    }
  } catch (err) {
    if (err instanceof SandboxPathError) throw err;
    canWalkHeads = false;
  }

  const walk = (dir, prefix, depth) => {
    if (depth > MAX_GIT_BRANCH_DEPTH || branches.size >= MAX_GIT_BRANCHES) return;
    let names;
    try {
      names = fs.readdirSync(dir).sort();
    } catch {
      return;
    }
    for (const name of names) {
      if (branches.size >= MAX_GIT_BRANCHES) return;
      const full = path.join(dir, name);
      let st;
      try {
        st = fs.lstatSync(full);
      } catch {
        continue;
      }
      if (st.isSymbolicLink()) continue; // Never follow symlinks inside refs/heads
      const rel = prefix ? `${prefix}/${name}` : name;
      if (st.isDirectory()) {
        walk(full, rel, depth + 1);
      } else if (st.isFile()) {
        branches.add(rel);
      }
    }
  };

  if (canWalkHeads) {
    walk(headsDir, '', 0);
  }

  const packedContent = readSafeGitMetaFile(baseDir, 'packed-refs', allowedRoots);
  if (packedContent !== null) {
    for (const line of splitLinesPreserve(packedContent)) {
      if (branches.size >= MAX_GIT_BRANCHES) break;
      if (line.startsWith('#') || line.startsWith('^')) continue;
      const parts = line.trim().split(/\s+/);
      if (parts.length >= 2 && parts[1].startsWith('refs/heads/')) {
        branches.add(parts[1].slice('refs/heads/'.length));
      }
    }
  }
  return [...branches].sort();
}

function cmdGit(args, state) {
  if (args.length === 0 || args[0] === '--version' || args[0] === '-v') {
    return makeResult(0, 'git version 2.45.0 (GrassBag iOS read-only builtin)\n');
  }
  const sub = args[0];
  const rest = args.slice(1);
  const repo = findGitDir(state.cwd, state.allowedRoots);

  if (sub === 'rev-parse') {
    if (!repo) return makeResult(128, '', 'fatal: not a git repository\n');
    const head = readGitHead(repo.gitDir, state.allowedRoots);
    if (rest.includes('--is-inside-work-tree')) return makeResult(0, 'true\n');
    if (rest.includes('--show-toplevel')) return makeResult(0, `${repo.workTree}\n`);
    if (rest.includes('--git-dir')) return makeResult(0, `${repo.gitDir}\n`);
    if (rest.includes('--abbrev-ref')) return makeResult(0, `${head.branch || 'HEAD'}\n`);
    const short = rest.includes('--short');
    if (!head.sha) return makeResult(128, '', 'fatal: ambiguous argument \'HEAD\'\n');
    return makeResult(0, `${short ? head.sha.slice(0, 7) : head.sha}\n`);
  }

  if (sub === 'branch') {
    if (!repo) return makeResult(128, '', 'fatal: not a git repository\n');
    const head = readGitHead(repo.gitDir, state.allowedRoots);
    if (rest.includes('--show-current')) {
      return makeResult(0, head.branch ? `${head.branch}\n` : '');
    }
    const branches = listGitBranches(repo.gitDir, state.allowedRoots);
    if (branches.length === 0 && head.branch) branches.push(head.branch);
    const lines = branches.map((b) => `${b === head.branch ? '* ' : '  '}${b}`);
    return makeResult(0, lines.length > 0 ? `${lines.join('\n')}\n` : '');
  }

  if (sub === 'status') {
    if (!repo) return makeResult(128, '', 'fatal: not a git repository\n');
    const head = readGitHead(repo.gitDir, state.allowedRoots);
    const isShort = rest.includes('--short') || rest.includes('-s');
    const showBranch = rest.includes('-b') || rest.includes('--branch');
    if (isShort) {
      return makeResult(0, showBranch ? `## ${head.branch || 'HEAD'}\n` : '');
    }
    return makeResult(
      0,
      `On branch ${head.branch || '(detached HEAD)'}\n(iOS 轻量化只读模式：仅读取本地 .git 元数据，完整暂存/提交请连接远程主机)\n`,
    );
  }

  if (sub === 'config') {
    if (!repo) return makeResult(128, '', 'fatal: not a git repository\n');
    const cfg = parseGitConfig(repo.gitDir, state.allowedRoots);
    if (rest.includes('--list') || rest.includes('-l')) {
      const lines = [...cfg.entries()].map(([k, v]) => `${k}=${v}`);
      return makeResult(0, lines.length > 0 ? `${lines.join('\n')}\n` : '');
    }
    const getIdx = rest.indexOf('--get');
    const key = getIdx >= 0 ? rest[getIdx + 1] : rest.find((a) => !a.startsWith('-'));
    if (!key) return makeResult(1, '');
    const val = cfg.get(key.toLowerCase());
    if (val === undefined) return makeResult(1, '');
    return makeResult(0, `${val}\n`);
  }

  return makeResult(
    127,
    '',
    `git ${sub}: 当前 iOS 轻量化模式仅内置只读命令（status / branch / rev-parse / config --get），写操作或远程同步请连接远程主机。\n`,
  );
}

// ============================================================================
// Native ARM64 Python 3 Bridge RPC (`python` / `python3` via /v1/python/exec)
// ============================================================================

const PYTHON_DEFAULT_TIMEOUT_MS = 30_000;
const PYTHON_MAX_TIMEOUT_MS = 120_000;
const PYTHON_MAX_RPC_RESPONSE_BYTES = 16 * 1024 * 1024;
const PYTHON_RPC_UNCONFIGURED_MSG =
  '当前环境未连接原生 Python 3 桥接服务（IOS_NATIVE_RPC_PORT / IOS_NATIVE_RPC_TOKEN 未配置），如需运行 python3 请在 iOS 应用内启用原生运行时或连接远程主机。';
const PYTHON_BRIDGE_UNAVAILABLE_MSG =
  '当前安装包未内嵌原生 Python 3 运行时（Python.xcframework），如需使用 python3 请开启构建内嵌或连接远程主机。';

const PYTHON_BOOLEAN_FLAGS = new Set(['-u', '-B', '-E', '-s', '-S', '-I', '-O', '-OO', '-q', '-P']);

function resolvePythonBridgeArgs(args, state) {
  const normalized = [...args];
  let idx = 0;
  while (idx < normalized.length && PYTHON_BOOLEAN_FLAGS.has(normalized[idx])) {
    idx += 1;
  }
  if (idx >= normalized.length) {
    return normalized;
  }
  const head = normalized[idx];
  if (head === '-V' || head === '--version' || head === '-h' || head === '--help' || head === '-c' || head === '-m' || head === '-') {
    return normalized;
  }
  if (!head.startsWith('-')) {
    // Enforce sandbox confinement on script file paths before invoking native CPython.
    normalized[idx] = resolveSafePath(head, state);
  }
  return normalized;
}

function buildPythonForwardEnv(env = {}) {
  const sanitized = sanitizeNodeSandboxEnv(env);
  const out = {};
  for (const [k, v] of Object.entries(sanitized)) {
    if (typeof env[k] !== 'string') continue;
    if (PYTHON_BLOCKED_RUNTIME_ENV_KEYS.has(k) || k.toUpperCase().startsWith('DYLD_')) {
      continue;
    }
    out[k] = v;
  }
  return out;
}

function postLoopbackPythonRpc({ port, token, pathname, payload, timeoutMs, signal }) {
  const body = Buffer.from(JSON.stringify(payload), 'utf8');
  return new Promise((resolve, reject) => {
    let settled = false;
    let req = null;
    let timer = null;

    const finish = (err, value) => {
      if (settled) return;
      settled = true;
      if (timer) {
        clearTimeout(timer);
        timer = null;
      }
      if (signal) signal.removeEventListener('abort', onAbort);
      if (err) reject(err);
      else resolve(value);
    };

    const onAbort = () => {
      if (req && !req.destroyed) req.destroy();
      const abortErr = new Error('aborted');
      abortErr.code = 'ABORT_ERR';
      finish(abortErr);
    };

    if (signal?.aborted) {
      onAbort();
      return;
    }
    signal?.addEventListener('abort', onAbort, { once: true });

    timer = setTimeout(() => {
      if (req && !req.destroyed) req.destroy();
      const timeoutErr = new Error(`python3: 执行超时（超过 ${timeoutMs} ms 已中止）`);
      timeoutErr.code = 'ETIMEDOUT';
      finish(timeoutErr);
    }, timeoutMs + 1500);
    timer.unref?.();

    req = http.request(
      {
        host: '127.0.0.1',
        port,
        path: pathname,
        method: 'POST',
        headers: {
          'content-type': 'application/json',
          'content-length': body.length,
          authorization: `Bearer ${token}`,
        },
      },
      (res) => {
        const chunks = [];
        let totalBytes = 0;
        res.on('data', (chunk) => {
          const buf = Buffer.isBuffer(chunk) ? chunk : Buffer.from(chunk);
          if (totalBytes < PYTHON_MAX_RPC_RESPONSE_BYTES) {
            const take = buf.subarray(0, PYTHON_MAX_RPC_RESPONSE_BYTES - totalBytes);
            chunks.push(take);
            totalBytes += take.length;
          }
        });
        res.on('end', () => {
          const text = Buffer.concat(chunks).toString('utf8');
          let parsed = null;
          try {
            parsed = text ? JSON.parse(text) : {};
          } catch {
            parsed = { ok: false, error: text };
          }
          finish(null, { statusCode: res.statusCode || 500, body: parsed });
        });
        res.on('error', (err) => finish(err));
      },
    );

    req.on('error', (err) => finish(err));
    req.end(body);
  });
}

async function cmdPython(cmd, args, state, stdinBuf = Buffer.alloc(0)) {
  const safeCwd = resolveSafePath(state.cwd, state);
  const resolvedArgs = resolvePythonBridgeArgs(args, state);

  const port = Number(state.env.IOS_NATIVE_RPC_PORT || process.env.IOS_NATIVE_RPC_PORT || 0);
  const token = String(state.env.IOS_NATIVE_RPC_TOKEN || process.env.IOS_NATIVE_RPC_TOKEN || '');
  if (!Number.isInteger(port) || port <= 0 || !token) {
    return makeResult(127, '', `${cmd}: ${PYTHON_RPC_UNCONFIGURED_MSG}\n`);
  }

  const rawTimeout = Number(state.env.GRASSBAG_IOS_PYTHON_TIMEOUT_MS || process.env.GRASSBAG_IOS_PYTHON_TIMEOUT_MS || PYTHON_DEFAULT_TIMEOUT_MS);
  const timeoutMs = Number.isFinite(rawTimeout)
    ? Math.max(100, Math.min(PYTHON_MAX_TIMEOUT_MS, Math.floor(rawTimeout)))
    : PYTHON_DEFAULT_TIMEOUT_MS;

  try {
    const { statusCode, body } = await postLoopbackPythonRpc({
      port,
      token,
      pathname: '/v1/python/exec',
      payload: {
        argv0: cmd,
        args: resolvedArgs,
        cwd: safeCwd,
        stdinBase64: stdinBuf && stdinBuf.length > 0 ? stdinBuf.toString('base64') : '',
        env: buildPythonForwardEnv(state.env),
        timeoutMs,
      },
      timeoutMs,
      signal: state.signal,
    });

    if (statusCode === 404 || statusCode === 503) {
      return makeResult(127, '', `${cmd}: ${PYTHON_BRIDGE_UNAVAILABLE_MSG}\n`);
    }
    if (statusCode >= 400) {
      const errMsg = typeof body?.stderr === 'string' && body.stderr.trim()
        ? body.stderr
        : `${cmd}: 原生 Python 桥接返回 HTTP ${statusCode}${body?.error ? ` (${body.error})` : ''}\n`;
      return makeResult(126, '', errMsg.endsWith('\n') ? errMsg : `${errMsg}\n`);
    }

    if (body && body.available === false) {
      const msg = typeof body.stderr === 'string' && body.stderr.trim()
        ? body.stderr
        : `${cmd}: ${PYTHON_BRIDGE_UNAVAILABLE_MSG}\n`;
      return makeResult(
        typeof body.exitCode === 'number' ? body.exitCode : 127,
        '',
        msg.endsWith('\n') ? msg : `${msg}\n`,
      );
    }

    const stdout =
      typeof body?.stdoutBase64 === 'string'
        ? Buffer.from(body.stdoutBase64, 'base64')
        : Buffer.from(typeof body?.stdout === 'string' ? body.stdout : '', 'utf8');
    const stderr =
      typeof body?.stderrBase64 === 'string'
        ? Buffer.from(body.stderrBase64, 'base64')
        : Buffer.from(typeof body?.stderr === 'string' ? body.stderr : '', 'utf8');
    const exitCode = typeof body?.exitCode === 'number' ? body.exitCode : body?.ok === false ? 1 : 0;
    return { exitCode, stdout, stderr };
  } catch (err) {
    if (err && err.code === 'ABORT_ERR') {
      return makeResult(130, '', `${cmd}: 执行已取消\n`);
    }
    if (err && err.code === 'ETIMEDOUT') {
      return makeResult(124, '', `${err.message}\n`);
    }
    return makeResult(
      127,
      '',
      `${cmd}: 无法连接原生 Python 3 桥接服务（${err instanceof Error ? err.message : String(err)}），${PYTHON_BRIDGE_UNAVAILABLE_MSG}\n`,
    );
  }
}

// ============================================================================
// Command Dispatcher & Shell AST Executor
// ============================================================================

async function executeSingleBuiltin(argv, state, stdinBuf = Buffer.alloc(0)) {
  if (!argv || argv.length === 0) return makeResult(0);
  const rawCmd = String(argv[0]);
  const cmd = path.posix.basename(rawCmd.replace(/\\/g, '/'));
  const args = argv.slice(1).map(String);

  try {
    switch (cmd) {
      case 'cd': return cmdCd(args, state);
      case 'pwd': return cmdPwd(args, state);
      case 'export': return cmdExport(args, state);
      case 'unset': return cmdUnset(args, state);
      case 'true': return makeResult(0);
      case 'false': return makeResult(1);
      case 'test': return cmdTest(args, state, false);
      case '[': return cmdTest(args, state, true);
      case 'ls': return cmdLs(args, state);
      case 'tree': return cmdTree(args, state);
      case 'find': return cmdFind(args, state);
      case 'stat': return cmdStat(args, state);
      case 'du': return cmdDu(args, state);
      case 'realpath': return cmdRealpath(args, state);
      case 'dirname': return cmdDirname(args);
      case 'basename': return cmdBasename(args);
      case 'readlink': return cmdReadlink(args, state);
      case 'cat': return cmdCat(args, state, stdinBuf);
      case 'head': return cmdHead(args, state, stdinBuf);
      case 'tail': return cmdTail(args, state, stdinBuf);
      case 'touch': return cmdTouch(args, state);
      case 'mkdir': return cmdMkdir(args, state);
      case 'cp': return cmdCp(args, state);
      case 'mv': return cmdMv(args, state);
      case 'rm': return cmdRm(args, state);
      case 'tee': return cmdTee(args, state, stdinBuf);
      case 'chmod': return cmdChmod(args, state);
      case 'rg':
      case 'grep':
      case 'egrep':
      case 'fgrep':
        return await cmdGrepOrRg(cmd, args, state, stdinBuf);
      case 'wc': return cmdWc(args, state, stdinBuf);
      case 'sort': return cmdSort(args, state, stdinBuf);
      case 'uniq': return cmdUniq(args, state, stdinBuf);
      case 'cut': return cmdCut(args, state, stdinBuf);
      case 'tr': return cmdTr(args, state, stdinBuf);
      case 'sed': return cmdSed(args, state, stdinBuf);
      case 'awk': return cmdAwk(args, state, stdinBuf);
      case 'diff': return cmdDiff(args, state, stdinBuf);
      case 'xargs': return await cmdXargs(args, state, stdinBuf);
      case 'jq': return cmdJq(args, state, stdinBuf);
      case 'echo': return cmdEcho(args);
      case 'printf': return cmdPrintf(args);
      case 'env': return await cmdEnv(args, state, stdinBuf);
      case 'which': return cmdWhich(args);
      case 'command': return await cmdCommand(args, state, stdinBuf);
      case 'uname': return cmdUname(args);
      case 'date': return cmdDate(args);
      case 'whoami': return makeResult(0, `${state.env.USER || 'mobile'}\n`);
      case 'hostname': return makeResult(0, `${os.hostname()}\n`);
      case 'base64': return cmdBase64(args, state, stdinBuf);
      case 'shasum':
      case 'sha256sum':
      case 'sha1sum':
      case 'md5sum':
        return cmdHash(cmd, args, state, stdinBuf);
      case 'gzip':
      case 'gunzip':
      case 'zcat':
        return cmdGzip(cmd, args, state, stdinBuf);
      case 'tar': return cmdTar(args, state, stdinBuf);
      case 'curl': return await cmdCurl(args, state);
      case 'node': return cmdNode(args, state);
      case 'python':
      case 'python3':
        return await cmdPython(cmd, args, state, stdinBuf);
      case 'git': return cmdGit(args, state);
      case 'help':
      case 'builtins':
        return makeResult(0, `${formatBuiltinHelpText()}\n`);
      case 'sh':
      case 'bash': {
        const unwrapped = extractShellCommand(argv);
        if (unwrapped.isShell) {
          return await executeShellAst(unwrapped.script, state, stdinBuf, unwrapped.positionalArgs);
        }
        return makeResult(1, '', `${cmd}: interactive shell requires -c '<script>'\n`);
      }
      default:
        return makeResult(127, '', `${formatUnsupportedCommandMessage(rawCmd, state.disabledNotice)}\n`);
    }
  } catch (err) {
    if (err instanceof SandboxPathError) {
      return makeResult(1, '', `${cmd}: ${err.message}\n`);
    }
    return makeResult(1, '', `${cmd}: ${err instanceof Error ? err.message : String(err)}\n`);
  }
}

async function executeSimpleCommandNode(node, state, stdinBuf) {
  // Expand leading assignments
  const expandedAssigns = {};
  for (const a of node.assignments) {
    expandedAssigns[a.name] = expandWord(a.valueWord, state.env, state.lastExitCode, state.positionalArgs).text;
  }

  // Standalone assignments `K=V` persist in shell session env
  if (node.words.length === 0) {
    Object.assign(state.env, expandedAssigns);
    return makeResult(0);
  }

  const cmdEnv = { ...state.env, ...expandedAssigns };
  const argv = [];
  for (let i = 0; i < node.words.length; i += 1) {
    const exp = expandWord(node.words[i], cmdEnv, state.lastExitCode, state.positionalArgs);
    if (i > 0 && exp.hasUnquotedGlob && !exp.quoted) {
      argv.push(...expandUnquotedGlob(exp.text, state));
    } else {
      argv.push(exp.text);
    }
  }

  // Handle input redirection `< file`
  let effectiveStdin = stdinBuf;
  try {
    const maxFileBytes = state.maxFileReadBytes || MAX_BUILTIN_READ_FILE_BYTES;
    for (const redir of node.redirects) {
      if (redir.op === '<') {
        const target = expandWord(redir.targetWord, cmdEnv, state.lastExitCode, state.positionalArgs).text;
        const abs = resolveSafePath(target, state, { allowDevNull: true });
        effectiveStdin = abs === '/dev/null' ? Buffer.alloc(0) : readFileBoundedBuffer(abs, maxFileBytes, { label: target });
      }
    }
  } catch (err) {
    return makeResult(1, '', `sh: ${err instanceof Error ? err.message : String(err)}\n`);
  }

  const execState = Object.keys(expandedAssigns).length > 0 ? { ...state, env: cmdEnv } : state;
  const res = await executeSingleBuiltin(argv, execState, effectiveStdin);

  // Sync cwd & env mutations back for stateful shell builtins when no temporary prefix assignment shadowed env
  if (Object.keys(expandedAssigns).length === 0) {
    state.cwd = execState.cwd;
  }

  // Apply output redirections faithfully (supports `cmd > file 2>&1`, `cmd 2>&1 | ...`, `>/dev/null`, etc.)
  let stdout = res.stdout;
  let stderr = res.stderr;
  let stdoutDest = null; // { abs, append }
  let stderrDest = null; // { abs, append }
  let mergeErrToOut = false;
  let mergeOutToErr = false;

  const resolveRedirTarget = (targetWord) => {
    const target = expandWord(targetWord, cmdEnv, state.lastExitCode, state.positionalArgs).text;
    if (target === '/dev/null') return '/dev/null';
    return validateSafeWriteTarget(target, state, target);
  };

  try {
    for (const redir of node.redirects) {
      switch (redir.op) {
        case '>':
        case '1>':
          stdoutDest = { abs: resolveRedirTarget(redir.targetWord), append: false };
          mergeOutToErr = false;
          break;
        case '>>':
        case '1>>':
          stdoutDest = { abs: resolveRedirTarget(redir.targetWord), append: true };
          mergeOutToErr = false;
          break;
        case '2>':
          stderrDest = { abs: resolveRedirTarget(redir.targetWord), append: false };
          mergeErrToOut = false;
          break;
        case '2>>':
          stderrDest = { abs: resolveRedirTarget(redir.targetWord), append: true };
          mergeErrToOut = false;
          break;
        case '&>': {
          const abs = resolveRedirTarget(redir.targetWord);
          stdoutDest = { abs, append: false };
          stderrDest = { abs, append: false };
          mergeErrToOut = true;
          break;
        }
        case '&>>': {
          const abs = resolveRedirTarget(redir.targetWord);
          stdoutDest = { abs, append: true };
          stderrDest = { abs, append: true };
          mergeErrToOut = true;
          break;
        }
        case '2>&1':
          if (stdoutDest) {
            stderrDest = stdoutDest;
            mergeErrToOut = true;
          } else {
            mergeErrToOut = true;
          }
          break;
        case '1>&2':
          if (stderrDest) {
            stdoutDest = stderrDest;
            mergeOutToErr = true;
          } else {
            mergeOutToErr = true;
          }
          break;
        default:
          break;
      }
    }

    const writeBuf = (dest, data) => {
      if (!dest || dest.abs === '/dev/null') return;
      const safeDest = validateSafeWriteTarget(dest.abs, state, dest.abs);
      if (dest.append) fs.appendFileSync(safeDest, data);
      else fs.writeFileSync(safeDest, data);
    };

    if (mergeErrToOut && stdoutDest && stderrDest && stdoutDest.abs === stderrDest.abs) {
      writeBuf(stdoutDest, Buffer.concat([stdout, stderr]));
      stdout = Buffer.alloc(0);
      stderr = Buffer.alloc(0);
    } else if (mergeOutToErr && stdoutDest && stderrDest && stdoutDest.abs === stderrDest.abs) {
      writeBuf(stderrDest, Buffer.concat([stderr, stdout]));
      stdout = Buffer.alloc(0);
      stderr = Buffer.alloc(0);
    } else {
      if (mergeErrToOut) {
        stdout = Buffer.concat([stdout, stderr]);
        stderr = Buffer.alloc(0);
      } else if (mergeOutToErr) {
        stderr = Buffer.concat([stderr, stdout]);
        stdout = Buffer.alloc(0);
      }
      if (stdoutDest) {
        writeBuf(stdoutDest, stdout);
        stdout = Buffer.alloc(0);
      }
      if (stderrDest) {
        writeBuf(stderrDest, stderr);
        stderr = Buffer.alloc(0);
      }
    }
  } catch (err) {
    return makeResult(1, '', `sh: ${err instanceof Error ? err.message : String(err)}\n`);
  }

  return { exitCode: res.exitCode, stdout, stderr };
}

async function executePipelineNode(pipeline, state, stdinBuf) {
  let pipeInput = stdinBuf;
  const errChunks = [];
  let lastRes = makeResult(0);

  for (let i = 0; i < pipeline.commands.length; i += 1) {
    if (state.signal?.aborted) {
      return { exitCode: 130, stdout: Buffer.alloc(0), stderr: Buffer.concat(errChunks) };
    }
    const cmdNode = pipeline.commands[i];
    lastRes = await executeSimpleCommandNode(cmdNode, state, pipeInput);
    if (lastRes.stderr.length > 0) errChunks.push(lastRes.stderr);
    pipeInput = lastRes.stdout;
  }

  return {
    exitCode: lastRes.exitCode,
    stdout: lastRes.stdout,
    stderr: Buffer.concat(errChunks),
  };
}

async function executeShellAst(script, state, stdinBuf = Buffer.alloc(0), positionalArgs = []) {
  let ast;
  try {
    ast = parseShell(script);
  } catch (err) {
    if (err instanceof ShellSyntaxError) {
      return makeResult(2, '', `sh: ${err.message}\n`);
    }
    throw err;
  }

  const prevPositional = state.positionalArgs;
  state.positionalArgs = positionalArgs;
  const outChunks = [];
  const errChunks = [];

  try {
    for (const andOr of ast.entries) {
      if (state.signal?.aborted) {
        state.lastExitCode = 130;
        break;
      }
      let res = await executePipelineNode(andOr.first, state, stdinBuf);
      state.lastExitCode = res.exitCode;
      if (res.stdout.length) outChunks.push(res.stdout);
      if (res.stderr.length) errChunks.push(res.stderr);

      for (const link of andOr.rest) {
        if (state.signal?.aborted) break;
        const shouldRun =
          (link.op === '&&' && state.lastExitCode === 0) ||
          (link.op === '||' && state.lastExitCode !== 0);
        if (!shouldRun) continue;
        res = await executePipelineNode(link.pipeline, state, Buffer.alloc(0));
        state.lastExitCode = res.exitCode;
        if (res.stdout.length) outChunks.push(res.stdout);
        if (res.stderr.length) errChunks.push(res.stderr);
      }
    }
  } finally {
    state.positionalArgs = prevPositional;
  }

  return {
    exitCode: state.lastExitCode,
    stdout: Buffer.concat(outChunks),
    stderr: Buffer.concat(errChunks),
  };
}

/**
 * Execute a shell script string inside a sandboxed iOS builtin session.
 */
export async function executeIosShellScript(script, options = {}) {
  const initialCwd = canonicalizePath(options.cwd || process.cwd());
  const env = { ...(options.env || {}), PWD: initialCwd };
  const state = {
    cwd: initialCwd,
    env,
    allowedRoots: buildAllowedRoots(initialCwd, env, options.allowedRoots),
    lastExitCode: 0,
    positionalArgs: options.positionalArgs || [],
    signal: options.signal,
    disabledNotice: options.disabledNotice,
    allowLoopbackCurl: Boolean(options.allowLoopbackCurl),
    curlFetch: typeof options.curlFetch === 'function' ? options.curlFetch : null,
    curlDnsLookup: typeof options.curlDnsLookup === 'function' ? options.curlDnsLookup : null,
    curlHttpRequest: typeof options.curlHttpRequest === 'function' ? options.curlHttpRequest : null,
    curlHttpsRequest: typeof options.curlHttpsRequest === 'function' ? options.curlHttpsRequest : null,
    curlMaxBytes:
      typeof options.curlMaxBytes === 'number' && options.curlMaxBytes > 0
        ? options.curlMaxBytes
        : MAX_CURL_BODY_BYTES,
    nodeMaxOutputBytes:
      typeof options.nodeMaxOutputBytes === 'number' && options.nodeMaxOutputBytes > 0
        ? Math.floor(options.nodeMaxOutputBytes)
        : MAX_NODE_OUTPUT_BYTES,
    tarMaxTotalBytes:
      typeof options.tarMaxTotalBytes === 'number' && options.tarMaxTotalBytes > 0
        ? Math.floor(options.tarMaxTotalBytes)
        : MAX_TAR_TOTAL_BYTES,
    tarMaxEntries:
      typeof options.tarMaxEntries === 'number' && options.tarMaxEntries > 0
        ? Math.floor(options.tarMaxEntries)
        : MAX_TAR_ENTRIES,
    maxFileReadBytes:
      typeof options.maxFileReadBytes === 'number' && options.maxFileReadBytes > 0
        ? Math.floor(options.maxFileReadBytes)
        : MAX_BUILTIN_READ_FILE_BYTES,
  };
  const stdinBuf = Buffer.isBuffer(options.stdin)
    ? options.stdin
    : options.stdin
      ? Buffer.from(String(options.stdin), 'utf8')
      : Buffer.alloc(0);

  const res = await executeShellAst(script, state, stdinBuf, state.positionalArgs);
  return {
    exitCode: res.exitCode,
    stdout: res.stdout,
    stderr: res.stderr,
    cwd: state.cwd,
    env: state.env,
  };
}

/**
 * Execute an `argv` array (either a direct builtin command or `sh -c '...'` / `bash -c '...'`).
 * Returns `{ handled: boolean, exitCode, stdout, stderr }`.
 */
export async function executeIosBuiltinArgv(argv, options = {}) {
  if (!Array.isArray(argv) || argv.length === 0) {
    return { handled: false, exitCode: 127, stdout: Buffer.alloc(0), stderr: Buffer.alloc(0) };
  }

  const initialCwd = canonicalizePath(options.cwd || process.cwd());
  const env = { ...(options.env || {}), PWD: initialCwd };
  const state = {
    cwd: initialCwd,
    env,
    allowedRoots: buildAllowedRoots(initialCwd, env, options.allowedRoots),
    lastExitCode: 0,
    positionalArgs: [],
    signal: options.signal,
    disabledNotice: options.disabledNotice,
    allowLoopbackCurl: Boolean(options.allowLoopbackCurl),
    curlFetch: typeof options.curlFetch === 'function' ? options.curlFetch : null,
    curlDnsLookup: typeof options.curlDnsLookup === 'function' ? options.curlDnsLookup : null,
    curlHttpRequest: typeof options.curlHttpRequest === 'function' ? options.curlHttpRequest : null,
    curlHttpsRequest: typeof options.curlHttpsRequest === 'function' ? options.curlHttpsRequest : null,
    curlMaxBytes:
      typeof options.curlMaxBytes === 'number' && options.curlMaxBytes > 0
        ? options.curlMaxBytes
        : MAX_CURL_BODY_BYTES,
    nodeMaxOutputBytes:
      typeof options.nodeMaxOutputBytes === 'number' && options.nodeMaxOutputBytes > 0
        ? Math.floor(options.nodeMaxOutputBytes)
        : MAX_NODE_OUTPUT_BYTES,
    tarMaxTotalBytes:
      typeof options.tarMaxTotalBytes === 'number' && options.tarMaxTotalBytes > 0
        ? Math.floor(options.tarMaxTotalBytes)
        : MAX_TAR_TOTAL_BYTES,
    tarMaxEntries:
      typeof options.tarMaxEntries === 'number' && options.tarMaxEntries > 0
        ? Math.floor(options.tarMaxEntries)
        : MAX_TAR_ENTRIES,
    maxFileReadBytes:
      typeof options.maxFileReadBytes === 'number' && options.maxFileReadBytes > 0
        ? Math.floor(options.maxFileReadBytes)
        : MAX_BUILTIN_READ_FILE_BYTES,
  };
  const stdinBuf = Buffer.isBuffer(options.stdin)
    ? options.stdin
    : options.stdin
      ? Buffer.from(String(options.stdin), 'utf8')
      : Buffer.alloc(0);

  let unwrapped;
  try {
    unwrapped = extractShellCommand(argv);
  } catch (err) {
    return {
      handled: true,
      exitCode: 2,
      stdout: Buffer.alloc(0),
      stderr: Buffer.from(`sh: ${err.message}\n`, 'utf8'),
    };
  }

  if (unwrapped.isShell) {
    const res = await executeShellAst(unwrapped.script, state, stdinBuf, unwrapped.positionalArgs);
    return { handled: true, ...res };
  }

  const cmdBase = path.posix.basename(String(argv[0]).replace(/\\/g, '/'));
  if (!isBuiltinCommand(cmdBase)) {
    return {
      handled: false,
      exitCode: 127,
      stdout: Buffer.alloc(0),
      stderr: Buffer.from(`${formatUnsupportedCommandMessage(argv[0], options.disabledNotice)}\n`, 'utf8'),
    };
  }

  const res = await executeSingleBuiltin(argv, state, stdinBuf);
  return { handled: true, ...res };
}
