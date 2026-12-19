/**
 * Bidirectional host <-> Alpine (iSH-ARM64 fakefs bind-mount) path translation.
 *
 * Host directories bind-mounted into iSH-ARM64 Alpine:
 *   - process.env.GRASSBAG_IOS_HOST_HOME      <-> /root
 *   - process.env.DSH_IOS_DOCUMENTS           <-> /var/grassbag/documents
 *   - process.env.GRASSBAG_IOS_SHARED_TMP     <-> /tmp/grassbag-shared
 */
import fs from 'node:fs';
import path from 'node:path';

function safeRealpath(p) {
  if (!p) return '';
  try {
    return fs.realpathSync(p);
  } catch {
    return path.resolve(p);
  }
}

function buildMountPairs() {
  const pairs = [];
  const addPair = (hostRaw, guestPath) => {
    if (!hostRaw) return;
    const resolved = path.resolve(hostRaw);
    const real = safeRealpath(hostRaw);
    pairs.push({ host: real, guest: guestPath });
    if (resolved !== real) {
      pairs.push({ host: resolved, guest: guestPath });
    }
    // iOS Simulator & device often alias /var <-> /private/var
    if (real.startsWith('/private/var/')) {
      pairs.push({ host: real.slice('/private'.length), guest: guestPath });
    } else if (real.startsWith('/var/')) {
      pairs.push({ host: `/private${real}`, guest: guestPath });
    }
  };

  addPair(process.env.GRASSBAG_IOS_HOST_HOME || process.env.HOME, '/root');
  addPair(process.env.DSH_IOS_DOCUMENTS, '/var/grassbag/documents');
  addPair(process.env.GRASSBAG_IOS_SHARED_TMP || process.env.TMPDIR, '/tmp/grassbag-shared');

  // Sort longest host path first so nested subdirectories match the most specific mount.
  pairs.sort((a, b) => b.host.length - a.host.length);
  return pairs;
}

function isWithinPosixRoot(normalizedPath, root) {
  return normalizedPath === root || normalizedPath.startsWith(`${root}/`);
}

function mapGuestToHostRoot(normalizedGuest, guestRoot, hostRoot) {
  if (!hostRoot || !isWithinPosixRoot(normalizedGuest, guestRoot)) {
    return null;
  }
  const resolvedHostRoot = path.resolve(hostRoot);
  const mapped = path.resolve(`${resolvedHostRoot}${normalizedGuest.slice(guestRoot.length)}`);
  const hostPrefix = resolvedHostRoot.endsWith(path.sep)
    ? resolvedHostRoot
    : `${resolvedHostRoot}${path.sep}`;
  if (mapped === resolvedHostRoot || mapped.startsWith(hostPrefix)) {
    return mapped;
  }
  return null;
}

function escapeRegExp(str) {
  return str.replace(/[.*+?^${}()|[\]\\]/g, '\\$&');
}

export function hostPathToGuest(inputPath) {
  if (!inputPath || typeof inputPath !== 'string') return '/root/workspace';
  const normalized = path.resolve(inputPath);
  for (const { host, guest } of buildMountPairs()) {
    if (normalized === host) return guest;
    if (normalized.startsWith(`${host}/`)) {
      return `${guest}${normalized.slice(host.length)}`;
    }
  }
  const normalizedGuest = path.posix.normalize(inputPath);
  if (
    isWithinPosixRoot(normalizedGuest, '/root') ||
    isWithinPosixRoot(normalizedGuest, '/tmp') ||
    isWithinPosixRoot(normalizedGuest, '/var/grassbag')
  ) {
    return normalizedGuest;
  }
  return '/root/workspace';
}

export function guestPathToHost(guestPath) {
  if (!guestPath || typeof guestPath !== 'string') {
    return process.env.GRASSBAG_IOS_HOST_HOME || process.env.HOME || '/';
  }
  const normalizedGuest = path.posix.normalize(guestPath);
  const home = process.env.GRASSBAG_IOS_HOST_HOME || process.env.HOME || '';
  const docs = process.env.DSH_IOS_DOCUMENTS || '';
  const sharedTmp = process.env.GRASSBAG_IOS_SHARED_TMP || process.env.TMPDIR || '';

  const mappedHome = mapGuestToHostRoot(normalizedGuest, '/root', home);
  if (mappedHome !== null) return mappedHome;

  const mappedDocs = mapGuestToHostRoot(normalizedGuest, '/var/grassbag/documents', docs);
  if (mappedDocs !== null) return mappedDocs;

  const mappedSharedTmp = mapGuestToHostRoot(normalizedGuest, '/tmp/grassbag-shared', sharedTmp);
  if (mappedSharedTmp !== null) return mappedSharedTmp;

  return normalizedGuest;
}

export function translateArgForGuest(arg) {
  if (typeof arg !== 'string' || arg.length === 0) return arg;
  const hostToGuest = new Map();
  const hosts = [];
  for (const { host, guest } of buildMountPairs()) {
    if (!host || host === '/' || hostToGuest.has(host)) continue;
    hostToGuest.set(host, guest);
    hosts.push(escapeRegExp(host));
  }
  if (hosts.length === 0) return arg;

  const pattern = new RegExp(
    `(^|[\\s=:,;"'\`(\\[{<>|&])(${hosts.join('|')})(?=$|[/\\s:,;"'\`)\\]}<>|&])`,
    'g',
  );
  return arg.replace(pattern, (_, prefix, matchedHost) => `${prefix}${hostToGuest.get(matchedHost)}`);
}

export const STRIPPED_GUEST_ENV_KEYS = new Set([
  'NODE_OPTIONS',
  'DYLD_INSERT_LIBRARIES',
  'GRASSBAG_IOS_SUPERVISOR_PORT',
  'GRASSBAG_IOS_SUPERVISOR_TOKEN',
  'GBRIDGE_TOKEN',
  'GBRIDGE_LAN_TOKEN',
]);

export function buildGuestEnvironment(rawEnv = {}) {
  const out = {};
  for (const [k, v] of Object.entries(rawEnv)) {
    if (v === undefined || v === null) continue;
    if (STRIPPED_GUEST_ENV_KEYS.has(k)) {
      continue;
    }
    out[k] = translateArgForGuest(String(v));
  }
  out.HOME = '/root';
  out.DSH_HOME = '/root/.dsh';
  out.TERM = out.TERM || 'xterm-256color';
  out.LANG = out.LANG || 'C.UTF-8';
  out.PATH =
    '/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:/root/.local/bin';
  if (process.env.IOS_NATIVE_RPC_PORT) {
    out.IOS_NATIVE_RPC_PORT = process.env.IOS_NATIVE_RPC_PORT;
  }
  if (process.env.IOS_NATIVE_RPC_TOKEN) {
    out.IOS_NATIVE_RPC_TOKEN = process.env.IOS_NATIVE_RPC_TOKEN;
  }
  return out;
}
