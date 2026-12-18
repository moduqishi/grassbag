import { createHash } from 'node:crypto';
import {
  existsSync,
  mkdirSync,
  readdirSync,
  readFileSync,
  renameSync,
  statSync,
  unlinkSync,
  writeFileSync,
} from 'node:fs';
import { homedir } from 'node:os';
import { join } from 'node:path';
import { GbridgeError } from './http-util.js';
import { ignoreCleanupError, logSuppressed } from './diagnostics.js';

const DEFAULT_GITHUB_REPO = 'moduqishi/grassbag';
const DEFAULT_STARTUP_DELAY_MS = 20_000;
const DEFAULT_CHECK_INTERVAL_MS = 6 * 60 * 60 * 1000; // 6 hours
const DEFAULT_IDLE_RETRY_MS = 30_000;
const DEFAULT_TEXT_TIMEOUT_MS = 12_000;
const DEFAULT_JSON_TIMEOUT_MS = 10_000;
const DEFAULT_DOWNLOAD_TIMEOUT_MS = 25_000;
const MAX_TEXT_BYTES = 2 * 1024 * 1024;
const MAX_TARBALL_BYTES = 32 * 1024 * 1024;
const SEMVER_RE = /^v?(\d+)\.(\d+)\.(\d+)(?:-([0-9A-Za-z.-]+))?(?:\+[0-9A-Za-z.-]+)?$/;
const HEX64_RE = /^[a-f0-9]{64}$/i;

export function parseSemver(raw) {
  const s = String(raw || '').trim();
  const m = SEMVER_RE.exec(s);
  if (!m) return null;
  return {
    major: Number(m[1]),
    minor: Number(m[2]),
    patch: Number(m[3]),
    prerelease: m[4] ? m[4].split('.') : [],
  };
}

export function compareSemver(aRaw, bRaw) {
  const a = parseSemver(aRaw);
  const b = parseSemver(bRaw);
  if (!a && !b) return 0;
  if (a && !b) return 1;
  if (!a && b) return -1;
  if (a.major !== b.major) return a.major > b.major ? 1 : -1;
  if (a.minor !== b.minor) return a.minor > b.minor ? 1 : -1;
  if (a.patch !== b.patch) return a.patch > b.patch ? 1 : -1;
  if (a.prerelease.length === 0 && b.prerelease.length === 0) return 0;
  if (a.prerelease.length === 0) return 1;
  if (b.prerelease.length === 0) return -1;
  const len = Math.max(a.prerelease.length, b.prerelease.length);
  for (let i = 0; i < len; i++) {
    const pa = a.prerelease[i];
    const pb = b.prerelease[i];
    if (pa === undefined) return -1;
    if (pb === undefined) return 1;
    if (pa === pb) continue;
    const na = /^\d+$/.test(pa) ? Number(pa) : NaN;
    const nb = /^\d+$/.test(pb) ? Number(pb) : NaN;
    if (!Number.isNaN(na) && !Number.isNaN(nb)) return na > nb ? 1 : -1;
    if (!Number.isNaN(na)) return -1;
    if (!Number.isNaN(nb)) return 1;
    return pa > pb ? 1 : -1;
  }
  return 0;
}

export function parseSha256SumsForAsset(sumsText, assetName = 'dsh-gbridge.tgz') {
  const lines = String(sumsText || '').split(/\r?\n/);
  for (const rawLine of lines) {
    const line = rawLine.trim();
    if (!line || line.startsWith('#')) continue;
    const m = /^([a-fA-F0-9]{64})\s+\*?(.+)$/.exec(line);
    if (!m) continue;
    const [, hash, fileField] = m;
    const cleanFile = fileField.trim().split(/[\\/]/).pop();
    if (cleanFile === assetName) {
      return hash.toLowerCase();
    }
  }
  return null;
}

export function parseReleaseBridgeMetadata(bodyText) {
  const body = String(bodyText || '');
  const pcMatch = /<!--\s*grassbag-pc-gbridge-v1\s+([^>]+?)-->/i.exec(body);
  if (pcMatch) {
    const attrs = pcMatch[1];
    const verMatch = /\bversion=([0-9A-Za-z._+-]+)/.exec(attrs);
    const shaMatch = /\bsha256=([a-fA-F0-9]{64})/.exec(attrs);
    return {
      version: verMatch?.[1] || null,
      sha256: shaMatch?.[1]?.toLowerCase() || null,
      source: 'pc-marker',
    };
  }
  const androidMatch = /<!--\s*grassbag-android-bridge-v1\s+([^>]+?)-->/i.exec(body);
  if (androidMatch) {
    const attrs = androidMatch[1];
    const verMatch = /\bversion=([0-9A-Za-z._+-]+)/.exec(attrs);
    return {
      version: verMatch?.[1] || null,
      sha256: null,
      source: 'android-marker',
    };
  }
  return { version: null, sha256: null, source: null };
}

function buildMirrorCandidates(rawUrl, { directFirst = false } = {}) {
  const u = String(rawUrl || '').trim();
  if (!u) return [];
  const isGitHub = /^https:\/\/(api\.)?github\.com\//i.test(u);
  if (!isGitHub) return [u];
  const mirrored = `https://gh-proxy.com/${u}`;
  return directFirst ? [u, mirrored] : [mirrored, u];
}

function pickNewestSafeRegistryVersion(versionsRaw, installedVersion = '') {
  const list = Array.isArray(versionsRaw)
    ? versionsRaw
    : (Array.isArray(versionsRaw?.versions) ? versionsRaw.versions : []);
  const installedIsPre = String(installedVersion || '').includes('-');
  let best = null;
  for (const item of list) {
    let ver = '';
    if (typeof item === 'string') {
      ver = item.trim();
      if (!ver || (!installedIsPre && ver.includes('-'))) continue;
    } else if (item && typeof item === 'object') {
      if (item.bundle === false || item.incompatible || item.deprecated) continue;
      ver = String(item.version || '').trim();
      if (!ver) continue;
      const isPre = item.prerelease === true || ver.includes('-');
      if (isPre && !installedIsPre) continue;
    }
    if (!ver) continue;
    if (!best || compareSemver(ver, best) > 0) {
      best = ver;
    }
  }
  return best;
}

export function createPluginAutoUpdater({
  ctx,
  gateway,
  hub,
  ephemeralSessions,
  bridgeVersion,
  isLocalAndroid = false,
  udsPath = undefined,
  dshHome: explicitDshHome = undefined,
  githubRepo = undefined,
  releaseApiUrls = undefined,
  fetchImpl = globalThis.fetch,
  enableTimers = undefined,
  startupDelayMs = DEFAULT_STARTUP_DELAY_MS,
  checkIntervalMs = DEFAULT_CHECK_INTERVAL_MS,
  idleRetryMs = DEFAULT_IDLE_RETRY_MS,
  fetchTimeoutMs = undefined,
  downloadTimeoutMs = undefined,
  maxTextBytes = MAX_TEXT_BYTES,
  maxTarballBytes = MAX_TARBALL_BYTES,
  onPluginMutated = undefined,
  logger = console,
} = {}) {
  const resolvePositiveInt = (val, fallback) => {
    const n = Number(val);
    return Number.isFinite(n) && n > 0 ? Math.floor(n) : fallback;
  };
  const effectiveTextTimeoutMs = resolvePositiveInt(fetchTimeoutMs, DEFAULT_TEXT_TIMEOUT_MS);
  const effectiveJsonTimeoutMs = resolvePositiveInt(fetchTimeoutMs, DEFAULT_JSON_TIMEOUT_MS);
  const effectiveDownloadTimeoutMs = resolvePositiveInt(downloadTimeoutMs ?? fetchTimeoutMs, DEFAULT_DOWNLOAD_TIMEOUT_MS);
  const effectiveMaxTextBytes = resolvePositiveInt(maxTextBytes, MAX_TEXT_BYTES);
  const effectiveMaxTarballBytes = resolvePositiveInt(maxTarballBytes, MAX_TARBALL_BYTES);
  const dshHome = explicitDshHome || process.env.DSH_HOME || join(homedir(), '.dsh');
  const stateFilePath = join(dshHome, 'gbridge-auto-update.json');
  const cacheDirPath = join(dshHome, 'cache', 'gbridge-updates');
  const repo = (githubRepo || process.env.GRASSBAG_GITHUB_REPO || DEFAULT_GITHUB_REPO).trim();

  const loadPersistedState = () => {
    const defaults = {
      v: 1,
      autoUpdateBridge: true,
      autoUpdatePlugins: true,
      installedVersion: bridgeVersion,
      installedSha256: null,
      installedReleaseTag: null,
      lastCheckedAt: null,
      lastUpdatedAt: null,
      lastError: null,
    };
    try {
      if (!existsSync(stateFilePath)) return defaults;
      const parsed = JSON.parse(readFileSync(stateFilePath, 'utf8'));
      if (!parsed || typeof parsed !== 'object') return defaults;
      const persistedVer = typeof parsed.installedVersion === 'string' ? parsed.installedVersion.trim() : '';
      const sameInstalledVer = persistedVer === bridgeVersion;
      return {
        v: 1,
        autoUpdateBridge: typeof parsed.autoUpdateBridge === 'boolean' ? parsed.autoUpdateBridge : true,
        autoUpdatePlugins: typeof parsed.autoUpdatePlugins === 'boolean' ? parsed.autoUpdatePlugins : true,
        installedVersion: bridgeVersion,
        installedSha256: sameInstalledVer && typeof parsed.installedSha256 === 'string' && HEX64_RE.test(parsed.installedSha256)
          ? parsed.installedSha256.toLowerCase()
          : null,
        installedReleaseTag: sameInstalledVer && typeof parsed.installedReleaseTag === 'string'
          ? parsed.installedReleaseTag
          : null,
        lastCheckedAt: typeof parsed.lastCheckedAt === 'number' ? parsed.lastCheckedAt : null,
        lastUpdatedAt: typeof parsed.lastUpdatedAt === 'number' ? parsed.lastUpdatedAt : null,
        lastError: typeof parsed.lastError === 'string' ? parsed.lastError : null,
      };
    } catch {
      return defaults;
    }
  };

  let persisted = loadPersistedState();
  let disposed = false;
  let startupTimer = null;
  let periodicTimer = null;
  let idleRetryTimer = null;
  let inFlightCheck = null;
  let inFlightApply = null;

  let runtimeStatus = {
    phase: 'idle', // 'idle' | 'checking' | 'staged-waiting-idle' | 'updating' | 'reloading' | 'restart-required' | 'error'
    bridgeUpdate: null, // { currentVersion, latestVersion, releaseTag, sha256, downloadUrl, updateAvailable }
    stagedBridgeTgzPath: null,
    pluginUpdates: [], // [{ name, title, currentVersion, latestVersion, updateAvailable, enabled }]
  };

  const savePersistedState = (patch = {}) => {
    persisted = { ...persisted, ...patch, v: 1 };
    let tmp = '';
    try {
      mkdirSync(dshHome, { recursive: true, mode: 0o700 });
      tmp = `${stateFilePath}.tmp.${process.pid}.${Math.random().toString(16).slice(2)}`;
      writeFileSync(tmp, `${JSON.stringify(persisted, null, 2)}\n`, { mode: 0o600 });
      renameSync(tmp, stateFilePath);
    } catch (err) {
      if (tmp) {
        try { unlinkSync(tmp); } catch (cleanupErr) { ignoreCleanupError(cleanupErr); }
      }
      logSuppressed(logger, 'auto-update', err, { level: 'debug', detail: 'failed to persist gbridge-auto-update.json' });
    }
    return persisted;
  };

  const getPluginManager = () => ctx?.get?.('pluginManager') ?? null;

  const listAllBundles = async (peer = null) => {
    const pm = getPluginManager();
    if (pm && typeof pm.listBundles === 'function') {
      const raw = await pm.listBundles();
      return Array.isArray(raw) ? raw : (Array.isArray(raw?.bundles) ? raw.bundles : []);
    }
    if (gateway?.has?.('pluginManager/listBundles')) {
      const raw = await gateway.call('pluginManager/listBundles', {}, { peer });
      return Array.isArray(raw) ? raw : (Array.isArray(raw?.bundles) ? raw.bundles : []);
    }
    return [];
  };

  const inspectSelfEligibility = async (bundlesOpt = null) => {
    if (isLocalAndroid || Boolean(udsPath)) {
      return { supported: false, reason: 'managed-mobile-container', selfBundle: null };
    }
    if (!ctx?.get?.('profileContext')) {
      return { supported: false, reason: 'no-profile-context', selfBundle: null };
    }
    const pm = getPluginManager();
    if (!pm || typeof pm.installBundle !== 'function') {
      return { supported: false, reason: 'plugin-manager-unavailable', selfBundle: null };
    }
    const bundles = bundlesOpt ?? await listAllBundles().catch(() => []);
    const selfBundle = bundles.find((b) => String(b?.name || '') === 'dsh-gbridge') ?? null;
    if (!selfBundle) {
      return { supported: false, reason: 'not-installed-in-profile', selfBundle: null };
    }
    if (selfBundle.installed === false) {
      return { supported: false, reason: 'bundle-not-installed', selfBundle };
    }
    if (selfBundle.availability && selfBundle.availability !== 'profile') {
      return { supported: false, reason: `availability-${selfBundle.availability}`, selfBundle };
    }
    if (selfBundle.removable === false) {
      return { supported: false, reason: 'bundle-not-removable', selfBundle };
    }
    return { supported: true, reason: null, selfBundle };
  };

  const isRegistryUpdateSupported = () => {
    if (isLocalAndroid || Boolean(udsPath)) return false;
    const pm = getPluginManager();
    if (pm && typeof pm.updateBundle === 'function' && typeof pm.listVersions === 'function') return true;
    return Boolean(gateway?.has?.('pluginManager/updateBundle') && gateway?.has?.('pluginManager/listVersions'));
  };

  const isHostIdle = () => {
    const activeTurns = hub?.activeTurns?.size ?? 0;
    const pendingTimers = hub?.pendingTurnEndTimers?.size ?? 0;
    const pendingInteractions = hub?.pendingInteractions?.size ?? 0;
    const activeEphemeral = ephemeralSessions?.records?.size ?? 0;
    return activeTurns === 0 && pendingTimers === 0 && pendingInteractions === 0 && activeEphemeral === 0;
  };

  const parseContentLength = (resp) => {
    const raw = typeof resp?.headers?.get === 'function'
      ? resp.headers.get('content-length')
      : (resp?.headers?.['content-length'] ?? resp?.headers?.['Content-Length'] ?? null);
    if (raw == null || String(raw).trim() === '') return null;
    const n = Number(String(raw).trim());
    return Number.isFinite(n) && n >= 0 ? n : null;
  };

  const cancelBodyQuietly = (resp, reason) => {
    try {
      const p = resp?.body?.cancel?.(reason);
      if (p && typeof p.catch === 'function') p.catch(() => {});
    } catch {
      // Ignore cleanup errors on already-locked/closed streams.
    }
  };

  const fetchWithTimeout = async (
    url,
    { timeoutMs = effectiveTextTimeoutMs, headers = {}, maxBytes = effectiveMaxTextBytes, requireNonEmpty = false } = {},
  ) => {
    if (typeof fetchImpl !== 'function') {
      throw new Error('fetch implementation unavailable');
    }
    const controller = new AbortController();
    const timeoutErr = new Error(`request timed out after ${timeoutMs}ms: ${url}`);
    timeoutErr.name = 'AbortError';
    let activeReader = null;
    let timedOut = false;
    let rejectOnAbort = null;
    const abortPromise = new Promise((_, reject) => {
      rejectOnAbort = reject;
    });
    // Prevent unhandled rejection if abort fires outside an active Promise.race.
    abortPromise.catch(() => {});

    const raceWithAbort = (promise) => {
      const p = Promise.resolve(promise);
      p.catch(() => {});
      return Promise.race([p, abortPromise]);
    };

    const abortNow = (reason) => {
      if (!controller.signal.aborted) {
        controller.abort(reason);
      }
      // Reject abortPromise BEFORE canceling the reader so reader.cancel() resolving
      // pending reader.read() with { done: true } can never win the race as a fake EOF.
      rejectOnAbort?.(reason);
      if (activeReader) {
        const reader = activeReader;
        activeReader = null;
        try {
          const p = reader.cancel?.(reason);
          if (p && typeof p.catch === 'function') p.catch(() => {});
        } catch {
          // Ignore cancel error during timeout/abort.
        }
      }
    };

    const timer = setTimeout(() => {
      timedOut = true;
      abortNow(timeoutErr);
    }, timeoutMs);
    timer.unref?.();

    try {
      const fetchPromise = Promise.resolve().then(() => fetchImpl(url, {
        method: 'GET',
        headers: {
          'user-agent': `GrassBag-Gbridge/${bridgeVersion}`,
          ...headers,
        },
        signal: controller.signal,
      }));
      fetchPromise.then((lateResp) => {
        if (controller.signal.aborted) cancelBodyQuietly(lateResp, controller.signal.reason);
      }, () => {});
      const resp = await raceWithAbort(fetchPromise);

      if (!resp || !resp.ok) {
        cancelBodyQuietly(resp);
        throw new Error(`HTTP ${resp?.status ?? 'unknown'} from ${url}`);
      }

      const contentLength = parseContentLength(resp);
      if (contentLength !== null && contentLength > maxBytes) {
        const limitErr = new Error(`response Content-Length (${contentLength} bytes) exceeds limit (${maxBytes} bytes)`);
        abortNow(limitErr);
        cancelBodyQuietly(resp, limitErr);
        throw limitErr;
      }

      let buf;
      if (resp.body && typeof resp.body.getReader === 'function') {
        const reader = resp.body.getReader();
        activeReader = reader;
        const chunks = [];
        let totalBytes = 0;
        try {
          while (true) {
            if (controller.signal.aborted) {
              throw timedOut ? timeoutErr : (controller.signal.reason || new Error('request aborted'));
            }
            const { done, value } = await raceWithAbort(reader.read());
            if (timedOut || controller.signal.aborted) {
              throw timedOut ? timeoutErr : (controller.signal.reason || new Error('request aborted'));
            }
            if (done) break;
            if (value == null) continue;
            const chunk = value instanceof Uint8Array
              ? value
              : (typeof value === 'string' ? Buffer.from(value, 'utf8') : Buffer.from(value));
            totalBytes += chunk.byteLength;
            if (totalBytes > maxBytes) {
              const limitErr = new Error(`response body exceeded limit (${maxBytes} bytes)`);
              activeReader = null;
              if (!controller.signal.aborted) controller.abort(limitErr);
              try {
                await Promise.race([
                  Promise.resolve(reader.cancel?.(limitErr)),
                  new Promise((r) => {
                    const t = setTimeout(r, 50);
                    t.unref?.();
                  }),
                ]);
              } catch {
                // Ignore stream cancel error.
              }
              throw limitErr;
            }
            chunks.push(chunk);
          }
        } finally {
          if (activeReader === reader) activeReader = null;
          try { reader.releaseLock?.(); } catch { /* ignore */ }
        }
        buf = Buffer.concat(chunks, totalBytes);
      } else if (typeof resp.arrayBuffer === 'function') {
        const ab = await raceWithAbort(resp.arrayBuffer());
        buf = Buffer.from(ab);
        if (buf.length > maxBytes) {
          const limitErr = new Error(`response body exceeded limit (${maxBytes} bytes)`);
          abortNow(limitErr);
          throw limitErr;
        }
      } else if (typeof resp.text === 'function') {
        const text = await raceWithAbort(resp.text());
        buf = Buffer.from(String(text ?? ''), 'utf8');
        if (buf.length > maxBytes) {
          const limitErr = new Error(`response body exceeded limit (${maxBytes} bytes)`);
          abortNow(limitErr);
          throw limitErr;
        }
      } else if (typeof resp.json === 'function') {
        const parsed = await raceWithAbort(resp.json());
        buf = Buffer.from(JSON.stringify(parsed), 'utf8');
        if (buf.length > maxBytes) {
          const limitErr = new Error(`response body exceeded limit (${maxBytes} bytes)`);
          abortNow(limitErr);
          throw limitErr;
        }
      } else {
        buf = Buffer.alloc(0);
      }

      if (timedOut || controller.signal.aborted) {
        throw timedOut ? timeoutErr : (controller.signal.reason || new Error('request aborted'));
      }
      if (requireNonEmpty && buf.length === 0) {
        throw new Error('invalid tarball size (0 bytes)');
      }
      return buf;
    } finally {
      clearTimeout(timer);
      if (activeReader) {
        const reader = activeReader;
        activeReader = null;
        try {
          const p = reader.cancel?.();
          if (p && typeof p.catch === 'function') p.catch(() => {});
        } catch {
          // Ignore cleanup error.
        }
      }
    }
  };

  const fetchFirstOkText = async (
    urls,
    { timeoutMs = effectiveTextTimeoutMs, accept = 'text/plain, */*', maxBytes = effectiveMaxTextBytes } = {},
  ) => {
    let lastErr = null;
    for (const u of urls) {
      try {
        const buf = await fetchWithTimeout(u, { timeoutMs, headers: { accept }, maxBytes });
        return buf.toString('utf8');
      } catch (err) {
        lastErr = err;
      }
    }
    throw lastErr || new Error('all download endpoints failed');
  };

  const fetchFirstOkJson = async (
    urls,
    { timeoutMs = effectiveJsonTimeoutMs, maxBytes = effectiveMaxTextBytes } = {},
  ) => {
    let lastErr = null;
    for (const u of urls) {
      try {
        const buf = await fetchWithTimeout(u, {
          timeoutMs,
          headers: { accept: 'application/vnd.github+json, application/json' },
          maxBytes,
        });
        return JSON.parse(buf.toString('utf8'));
      } catch (err) {
        lastErr = err;
      }
    }
    throw lastErr || new Error('failed to fetch release metadata');
  };

  const fetchFirstOkBytes = async (
    urls,
    { timeoutMs = effectiveDownloadTimeoutMs, maxBytes = effectiveMaxTarballBytes } = {},
  ) => {
    let lastErr = null;
    for (const u of urls) {
      try {
        return await fetchWithTimeout(u, {
          timeoutMs,
          headers: { accept: 'application/octet-stream, */*' },
          maxBytes,
          requireNonEmpty: true,
        });
      } catch (err) {
        lastErr = err;
      }
    }
    throw lastErr || new Error('failed to download plugin tarball');
  };

  const checkBridgeRelease = async () => {
    const apiUrls = Array.isArray(releaseApiUrls) && releaseApiUrls.length > 0
      ? releaseApiUrls
      : buildMirrorCandidates(`https://api.github.com/repos/${repo}/releases/latest`, { directFirst: false });
    const release = await fetchFirstOkJson(apiUrls);
    const releaseTag = String(release?.tag_name || '').trim();
    const assets = Array.isArray(release?.assets) ? release.assets : [];
    const tgzAsset = assets.find((a) => String(a?.name || '').trim() === 'dsh-gbridge.tgz');
    const sumsAsset = assets.find((a) => String(a?.name || '').trim() === 'SHA256SUMS.txt');
    if (!tgzAsset?.browser_download_url) {
      return {
        currentVersion: bridgeVersion,
        latestVersion: bridgeVersion,
        releaseTag: releaseTag || null,
        sha256: null,
        downloadUrl: null,
        updateAvailable: false,
      };
    }
    if (!sumsAsset?.browser_download_url) {
      throw new GbridgeError(
        502,
        'gbridge/missing_sha256sums',
        `GitHub Release ${releaseTag || 'latest'} missing mandatory SHA256SUMS.txt`,
      );
    }
    // Always query direct GitHub FIRST for SHA256SUMS.txt so mirrors cannot spoof expected digests.
    const sumsText = await fetchFirstOkText(
      buildMirrorCandidates(sumsAsset.browser_download_url, { directFirst: true }),
      { timeoutMs: effectiveJsonTimeoutMs },
    );
    const expectedSha256 = parseSha256SumsForAsset(sumsText, 'dsh-gbridge.tgz');
    if (!expectedSha256 || !HEX64_RE.test(expectedSha256)) {
      throw new GbridgeError(
        502,
        'gbridge/missing_asset_digest',
        `SHA256SUMS.txt in ${releaseTag || 'latest'} does not contain a valid SHA-256 for dsh-gbridge.tgz`,
      );
    }
    const meta = parseReleaseBridgeMetadata(release?.body || '');
    if (meta.sha256 && meta.sha256 !== expectedSha256) {
      throw new GbridgeError(
        502,
        'gbridge/release_digest_mismatch',
        `Release metadata sha256 (${meta.sha256}) disagrees with SHA256SUMS.txt (${expectedSha256})`,
      );
    }

    const remoteVersion = meta.version || null;
    let updateAvailable = false;
    if (remoteVersion && parseSemver(remoteVersion)) {
      const cmp = compareSemver(remoteVersion, bridgeVersion);
      if (cmp > 0) {
        updateAvailable = true;
      } else if (cmp === 0 && persisted.installedSha256 && persisted.installedSha256 !== expectedSha256) {
        updateAvailable = true;
      }
    } else if (persisted.installedSha256 && persisted.installedSha256 !== expectedSha256) {
      updateAvailable = true;
    }

    return {
      currentVersion: bridgeVersion,
      latestVersion: remoteVersion || bridgeVersion,
      releaseTag: releaseTag || null,
      sha256: expectedSha256,
      downloadUrl: String(tgzAsset.browser_download_url),
      updateAvailable,
    };
  };

  const downloadAndVerifyBridgeTarball = async (bridgeUpdate) => {
    if (!bridgeUpdate?.downloadUrl || !bridgeUpdate?.sha256 || !HEX64_RE.test(bridgeUpdate.sha256)) {
      throw new GbridgeError(400, 'gbridge/invalid_update_target', 'missing verified tarball URL or SHA-256 digest');
    }
    const expectedSha = bridgeUpdate.sha256.toLowerCase();
    mkdirSync(cacheDirPath, { recursive: true, mode: 0o700 });
    const finalPath = join(cacheDirPath, `dsh-gbridge-${expectedSha.slice(0, 12)}.tgz`);
    if (existsSync(finalPath)) {
      try {
        const existingBytes = readFileSync(finalPath);
        const existingSha = createHash('sha256').update(existingBytes).digest('hex').toLowerCase();
        if (existingBytes.length > 2 && existingBytes[0] === 0x1f && existingBytes[1] === 0x8b && existingSha === expectedSha) {
          return finalPath;
        }
      } catch {
        // Re-download below.
      }
    }

    const buf = await fetchFirstOkBytes(
      buildMirrorCandidates(bridgeUpdate.downloadUrl, { directFirst: false }),
    );
    if (buf.length < 3 || buf[0] !== 0x1f || buf[1] !== 0x8b) {
      throw new GbridgeError(502, 'gbridge/invalid_tarball', 'downloaded dsh-gbridge.tgz is not a valid gzip archive');
    }
    const actualSha = createHash('sha256').update(buf).digest('hex').toLowerCase();
    if (actualSha !== expectedSha) {
      throw new GbridgeError(
        502,
        'gbridge/sha256_mismatch',
        `dsh-gbridge.tgz SHA-256 verification failed (expected ${expectedSha}, got ${actualSha})`,
      );
    }

    const tmpPath = `${finalPath}.tmp.${process.pid}.${Math.random().toString(16).slice(2)}`;
    writeFileSync(tmpPath, buf, { mode: 0o600 });
    renameSync(tmpPath, finalPath);

    // Prune older staged tarballs by mtimeMs descending (keep finalPath + newest prior file for rollback safety).
    try {
      const priorEntries = readdirSync(cacheDirPath)
        .filter((f) => f.startsWith('dsh-gbridge-') && f.endsWith('.tgz') && join(cacheDirPath, f) !== finalPath)
        .map((f) => {
          const fullPath = join(cacheDirPath, f);
          let mtimeMs = 0;
          try {
            mtimeMs = statSync(fullPath).mtimeMs;
          } catch (e) {
            ignoreCleanupError(e);
          }
          return { name: f, fullPath, mtimeMs };
        })
        .sort((a, b) => (b.mtimeMs - a.mtimeMs) || b.name.localeCompare(a.name));
      if (priorEntries.length > 1) {
        for (const oldEntry of priorEntries.slice(1)) {
          try { unlinkSync(oldEntry.fullPath); } catch (e) { ignoreCleanupError(e); }
        }
      }
    } catch (e) {
      ignoreCleanupError(e);
    }

    return finalPath;
  };

  const listBundleVersionsSafe = async (name, peer = null) => {
    const pm = getPluginManager();
    if (pm && typeof pm.listVersions === 'function') {
      return pm.listVersions(name);
    }
    if (gateway?.has?.('pluginManager/listVersions')) {
      return gateway.call('pluginManager/listVersions', { name }, { peer });
    }
    return null;
  };

  const updateRegistryBundleSafe = async (name, version, peer = null) => {
    const pm = getPluginManager();
    if (pm && typeof pm.updateBundle === 'function') {
      return pm.updateBundle(name, version);
    }
    if (gateway?.has?.('pluginManager/updateBundle')) {
      return gateway.call('pluginManager/updateBundle', { name, version }, { peer });
    }
    throw new GbridgeError(501, 'gbridge/unsupported', 'pluginManager/updateBundle unavailable');
  };

  const checkRegistryPluginUpdates = async (bundlesOpt = null, peer = null) => {
    if (!isRegistryUpdateSupported()) return [];
    const bundles = bundlesOpt ?? await listAllBundles(peer).catch(() => []);
    const candidates = bundles.filter((b) => {
      const name = String(b?.name || '').trim();
      if (!name || name === 'dsh-gbridge') return false;
      if (b.installed === false) return false;
      if (b.availability && b.availability !== 'profile') return false;
      if (b.updateRefusal) return false;
      if (b.update && b.update !== 'registry') return false;
      return true;
    });

    const results = [];
    const concurrency = 3;
    for (let i = 0; i < candidates.length; i += concurrency) {
      const slice = candidates.slice(i, i + concurrency);
      const chunk = await Promise.all(slice.map(async (b) => {
        const name = String(b.name);
        const currentVersion = String(b.version || '').trim();
        try {
          const vers = await listBundleVersionsSafe(name, peer);
          const installedVer = String(vers?.installed || currentVersion || '').trim();
          const latestVersion = pickNewestSafeRegistryVersion(vers, installedVer) || installedVer;
          const updateAvailable = Boolean(
            latestVersion &&
            installedVer &&
            compareSemver(latestVersion, installedVer) > 0,
          );
          const rawTitle = b.meta?.title;
          const title = typeof rawTitle === 'string'
            ? rawTitle
            : String(rawTitle?.zh ?? rawTitle?.['zh-CN'] ?? rawTitle?.en ?? name);
          return {
            name,
            title,
            currentVersion: installedVer,
            latestVersion,
            updateAvailable,
            enabled: b.enabled !== false,
          };
        } catch (err) {
          logSuppressed(logger, 'auto-update', err, { level: 'debug', detail: `listVersions(${name}) failed` });
          return {
            name,
            title: String(b.meta?.title?.zh ?? b.meta?.title ?? name),
            currentVersion,
            latestVersion: currentVersion,
            updateAvailable: false,
            enabled: b.enabled !== false,
          };
        }
      }));
      results.push(...chunk);
    }
    return results;
  };

  const getStatus = async ({ check = false, peer = null } = {}) => {
    if (check) {
      await checkForUpdates({ peer });
    }
    const bundles = await listAllBundles(peer).catch(() => []);
    const selfElig = await inspectSelfEligibility(bundles);
    const updatablePluginCount = runtimeStatus.pluginUpdates.filter((p) => p.updateAvailable).length;
    const bridgeHasUpdate = Boolean(selfElig.supported && runtimeStatus.bridgeUpdate?.updateAvailable);
    return {
      v: 1,
      phase: runtimeStatus.phase,
      autoUpdateBridge: persisted.autoUpdateBridge,
      autoUpdatePlugins: persisted.autoUpdatePlugins,
      selfUpdateSupported: selfElig.supported,
      selfUpdateUnsupportedReason: selfElig.reason,
      registryUpdateSupported: isRegistryUpdateSupported(),
      hostIdle: isHostIdle(),
      currentBridgeVersion: bridgeVersion,
      installedSha256: persisted.installedSha256,
      installedReleaseTag: persisted.installedReleaseTag,
      lastCheckedAt: persisted.lastCheckedAt,
      lastUpdatedAt: persisted.lastUpdatedAt,
      lastError: persisted.lastError,
      bridgeUpdate: selfElig.supported
        ? (runtimeStatus.bridgeUpdate ?? {
            currentVersion: bridgeVersion,
            latestVersion: bridgeVersion,
            releaseTag: persisted.installedReleaseTag,
            sha256: persisted.installedSha256,
            downloadUrl: null,
            updateAvailable: false,
          })
        : null,
      pluginUpdates: runtimeStatus.pluginUpdates,
      totalUpdatesAvailable: (bridgeHasUpdate ? 1 : 0) + updatablePluginCount,
    };
  };

  const checkForUpdates = async ({ peer = null } = {}) => {
    if (inFlightCheck) return inFlightCheck;
    inFlightCheck = (async () => {
      const prevPhase = runtimeStatus.phase;
      if (prevPhase !== 'updating' && prevPhase !== 'reloading') {
        runtimeStatus.phase = 'checking';
      }
      let checkErr = null;
      try {
        const bundles = await listAllBundles(peer).catch(() => []);
        const selfElig = await inspectSelfEligibility(bundles);
        const [bridgeRes, pluginsRes] = await Promise.all([
          selfElig.supported
            ? checkBridgeRelease().catch((err) => {
                checkErr = err;
                return runtimeStatus.bridgeUpdate;
              })
            : Promise.resolve(null),
          checkRegistryPluginUpdates(bundles, peer).catch((err) => {
            if (!checkErr) checkErr = err;
            return runtimeStatus.pluginUpdates;
          }),
        ]);
        if (bridgeRes) runtimeStatus.bridgeUpdate = bridgeRes;
        if (Array.isArray(pluginsRes)) runtimeStatus.pluginUpdates = pluginsRes;
        savePersistedState({
          lastCheckedAt: Date.now(),
          lastError: checkErr ? String(checkErr?.message || checkErr) : null,
        });
        if (runtimeStatus.phase === 'checking') {
          runtimeStatus.phase = checkErr ? 'error' : 'idle';
        }
      } finally {
        inFlightCheck = null;
      }
      return getStatus({ check: false, peer });
    })();
    return inFlightCheck;
  };

  const clearIdleRetryTimer = () => {
    if (idleRetryTimer) {
      clearTimeout(idleRetryTimer);
      idleRetryTimer = null;
    }
  };

  const scheduleIdleRetry = () => {
    if (disposed || idleRetryTimer) return;
    idleRetryTimer = setTimeout(() => {
      idleRetryTimer = null;
      if (disposed) return;
      if (runtimeStatus.phase === 'staged-waiting-idle' && persisted.autoUpdateBridge) {
        void applyUpdates({ target: 'bridge', background: true }).catch((err) => {
          logSuppressed(logger, 'auto-update', err, { detail: 'idle-retry bridge update failed' });
        });
      }
    }, idleRetryMs);
    idleRetryTimer.unref?.();
  };

  const resolveRollbackSpec = (selfBundle, currentStagedPath) => {
    const rawSource = typeof selfBundle?.source === 'string' ? selfBundle.source.trim() : '';
    if (rawSource && !rawSource.startsWith('http://') && !rawSource.startsWith('https://')) {
      const cleaned = rawSource.startsWith('file:') ? rawSource.slice('file:'.length) : rawSource;
      if (existsSync(cleaned)) return cleaned;
    }
    try {
      if (existsSync(cacheDirPath)) {
        const backups = readdirSync(cacheDirPath)
          .map((f) => join(cacheDirPath, f))
          .filter((full) => full.endsWith('.tgz') && full !== currentStagedPath && existsSync(full))
          .map((full) => {
            let mtimeMs = 0;
            try { mtimeMs = statSync(full).mtimeMs; } catch (e) { ignoreCleanupError(e); }
            return { full, mtimeMs };
          })
          .sort((a, b) => (b.mtimeMs - a.mtimeMs) || b.full.localeCompare(a.full));
        if (backups.length > 0) return backups[0].full;
      }
    } catch {
      // No cached fallback tarball available.
    }
    return rawSource || null;
  };

  const performBridgeSwap = async ({ stagedTgzPath, bridgeUpdate, selfBundle, detachDelayMs = 0 }) => {
    const pm = getPluginManager();
    if (!pm || typeof pm.installBundle !== 'function') {
      throw new GbridgeError(501, 'gbridge/unsupported', 'pluginManager/installBundle unavailable');
    }
    const hasHmr = ctx?.get?.('hmr') !== undefined && typeof pm.removeBundle === 'function';
    const rollbackSpec = resolveRollbackSpec(selfBundle, stagedTgzPath);
    const prevPersisted = { ...persisted };

    const executeSwap = async () => {
      savePersistedState({
        installedVersion: bridgeUpdate.latestVersion || bridgeVersion,
        installedSha256: bridgeUpdate.sha256,
        installedReleaseTag: bridgeUpdate.releaseTag,
        lastUpdatedAt: Date.now(),
        lastError: null,
      });
      try {
        if (hasHmr) {
          const rmRes = await pm.removeBundle('dsh-gbridge');
          if (rmRes?.application === 'failed' || rmRes?.application === 'cancelled') {
            throw new Error(String(rmRes?.error || rmRes?.reason || `removeBundle returned ${rmRes.application}`));
          }
          const insRes = await pm.installBundle(stagedTgzPath, { enabled: true });
          if (insRes?.application === 'failed' || insRes?.application === 'cancelled') {
            throw new Error(String(insRes?.error || insRes?.reason || `installBundle returned ${insRes.application}`));
          }
          runtimeStatus.phase = insRes?.application === 'restart-required' ? 'restart-required' : 'idle';
          runtimeStatus.bridgeUpdate = {
            ...bridgeUpdate,
            currentVersion: bridgeUpdate.latestVersion || bridgeVersion,
            updateAvailable: false,
          };
          onPluginMutated?.();
          return { ok: true, application: insRes?.application || 'applied', reloading: true };
        }
        const insRes = await pm.installBundle(stagedTgzPath, { enabled: true });
        if (insRes?.application === 'failed' || insRes?.application === 'cancelled') {
          throw new Error(String(insRes?.error || insRes?.reason || `installBundle returned ${insRes.application}`));
        }
        runtimeStatus.phase = 'restart-required';
        runtimeStatus.bridgeUpdate = {
          ...bridgeUpdate,
          updateAvailable: false,
        };
        onPluginMutated?.();
        return { ok: true, application: insRes?.application || 'restart-required', restartRequired: true };
      } catch (err) {
        const errMsg = String(err?.message || err);
        if (hasHmr && rollbackSpec) {
          try {
            await pm.installBundle(rollbackSpec, { enabled: true });
          } catch (rbErr) {
            logger?.error?.('[gbridge] auto-update rollback failed:', rbErr?.message || rbErr);
          }
        }
        savePersistedState({
          installedVersion: prevPersisted.installedVersion,
          installedSha256: prevPersisted.installedSha256,
          installedReleaseTag: prevPersisted.installedReleaseTag,
          lastUpdatedAt: prevPersisted.lastUpdatedAt,
          lastError: errMsg,
        });
        runtimeStatus.phase = 'error';
        throw err;
      }
    };

    hub?.publish?.('host', 'plugins.updating', {
      target: 'dsh-gbridge',
      fromVersion: bridgeVersion,
      toVersion: bridgeUpdate.latestVersion,
      releaseTag: bridgeUpdate.releaseTag,
      reloading: hasHmr,
    });

    if (hasHmr && detachDelayMs > 0) {
      runtimeStatus.phase = 'reloading';
      const t = setTimeout(() => {
        void executeSwap().catch((err) => {
          logger?.warn?.('[gbridge] detached HMR self-update failed:', err?.message || err);
        });
      }, detachDelayMs);
      t.unref?.();
      return {
        ok: true,
        scheduled: true,
        reloading: true,
        application: 'reloading',
        fromVersion: bridgeVersion,
        toVersion: bridgeUpdate.latestVersion,
      };
    }

    runtimeStatus.phase = 'updating';
    return executeSwap();
  };

  const applyUpdates = async ({
    target = 'all', // 'all' | 'bridge' | 'plugins'
    names = null,
    force = false,
    detachBridgeSwap = false,
    background = false,
    peer = null,
  } = {}) => {
    if (inFlightApply) return inFlightApply;
    inFlightApply = (async () => {
      try {
        if (!runtimeStatus.bridgeUpdate && runtimeStatus.pluginUpdates.length === 0) {
          await checkForUpdates({ peer });
        }

        const updatedPlugins = [];
        let bridgeOutcome = null;

        // 1) Update general registry plugins FIRST (before any self-reload of `dsh-gbridge`).
        if (target === 'all' || target === 'plugins') {
          const nameFilter = Array.isArray(names) && names.length > 0
            ? new Set(names.map((n) => String(n || '').trim()).filter(Boolean))
            : null;
          const toUpdate = runtimeStatus.pluginUpdates.filter(
            (p) => p.updateAvailable && (!nameFilter || nameFilter.has(p.name)),
          );
          for (const item of toUpdate) {
            try {
              const res = await updateRegistryBundleSafe(item.name, item.latestVersion, peer);
              const app = String(res?.application || 'applied');
              if (app === 'failed' || app === 'cancelled') {
                updatedPlugins.push({
                  name: item.name,
                  fromVersion: item.currentVersion,
                  toVersion: item.latestVersion,
                  ok: false,
                  application: app,
                  error: String(res?.error || res?.reason || app),
                });
              } else {
                const prevVer = item.currentVersion;
                item.currentVersion = item.latestVersion;
                item.updateAvailable = false;
                updatedPlugins.push({
                  name: item.name,
                  fromVersion: prevVer,
                  toVersion: item.latestVersion,
                  ok: true,
                  application: app,
                });
              }
            } catch (err) {
              updatedPlugins.push({
                name: item.name,
                fromVersion: item.currentVersion,
                toVersion: item.latestVersion,
                ok: false,
                error: String(err?.message || err),
              });
            }
          }
          if (updatedPlugins.some((u) => u.ok)) {
            savePersistedState({ lastUpdatedAt: Date.now(), lastError: null });
            onPluginMutated?.();
            hub?.publish?.('host', 'plugins.updated', { updated: updatedPlugins });
          }
        }

        // 2) Self-update `dsh-gbridge` from verified GitHub Release tarball + SHA256SUMS.txt.
        if (target === 'all' || target === 'bridge') {
          const selfElig = await inspectSelfEligibility();
          if (selfElig.supported) {
            if (!runtimeStatus.bridgeUpdate || (!runtimeStatus.bridgeUpdate.updateAvailable && !background)) {
              const freshBridge = await checkBridgeRelease();
              runtimeStatus.bridgeUpdate = freshBridge;
            }
            const bUp = runtimeStatus.bridgeUpdate;
            if (bUp?.updateAvailable) {
              const stagedTgzPath = await downloadAndVerifyBridgeTarball(bUp);
              runtimeStatus.stagedBridgeTgzPath = stagedTgzPath;
              if (!force && !isHostIdle()) {
                runtimeStatus.phase = 'staged-waiting-idle';
                scheduleIdleRetry();
                bridgeOutcome = {
                  ok: true,
                  staged: true,
                  waitingForIdle: true,
                  application: 'staged-waiting-idle',
                  toVersion: bUp.latestVersion,
                };
              } else {
                clearIdleRetryTimer();
                bridgeOutcome = await performBridgeSwap({
                  stagedTgzPath,
                  bridgeUpdate: bUp,
                  selfBundle: selfElig.selfBundle,
                  detachDelayMs: detachBridgeSwap ? 60 : 0,
                });
              }
            } else {
              bridgeOutcome = {
                ok: true,
                upToDate: true,
                currentVersion: bridgeVersion,
              };
            }
          } else if (target === 'bridge') {
            bridgeOutcome = {
              ok: false,
              unsupported: true,
              reason: selfElig.reason,
            };
          }
        }

        return {
          v: 1,
          ok: true,
          bridge: bridgeOutcome,
          plugins: updatedPlugins,
          status: await getStatus({ check: false, peer }),
        };
      } catch (err) {
        savePersistedState({ lastError: String(err?.message || err) });
        runtimeStatus.phase = 'error';
        throw err;
      } finally {
        inFlightApply = null;
      }
    })();
    return inFlightApply;
  };

  const setConfig = ({ autoUpdateBridge, autoUpdatePlugins } = {}) => {
    const patch = {};
    if (typeof autoUpdateBridge === 'boolean') patch.autoUpdateBridge = autoUpdateBridge;
    if (typeof autoUpdatePlugins === 'boolean') patch.autoUpdatePlugins = autoUpdatePlugins;
    if (Object.keys(patch).length > 0) {
      savePersistedState(patch);
    }
    if (!persisted.autoUpdateBridge) {
      clearIdleRetryTimer();
      if (runtimeStatus.phase === 'staged-waiting-idle') runtimeStatus.phase = 'idle';
    }
    return persisted;
  };

  const runAutoTick = async () => {
    if (disposed) return null;
    if (!persisted.autoUpdateBridge && !persisted.autoUpdatePlugins) return null;
    await checkForUpdates();
    if (disposed) return null;
    const wantPlugins = persisted.autoUpdatePlugins &&
      runtimeStatus.pluginUpdates.some((p) => p.updateAvailable);
    const wantBridge = persisted.autoUpdateBridge &&
      Boolean(runtimeStatus.bridgeUpdate?.updateAvailable);
    if (!wantPlugins && !wantBridge) return getStatus({ check: false });
    const target = wantPlugins && wantBridge ? 'all' : (wantBridge ? 'bridge' : 'plugins');
    return applyUpdates({
      target,
      background: true,
      detachBridgeSwap: true,
    });
  };

  const shouldEnableTimers = typeof enableTimers === 'boolean'
    ? enableTimers
    : (!isLocalAndroid && !udsPath && !process.env.NODE_TEST_CONTEXT && process.env.GBRIDGE_AUTO_UPDATE !== '0');

  if (shouldEnableTimers) {
    startupTimer = setTimeout(() => {
      startupTimer = null;
      void runAutoTick().catch((err) => {
        logSuppressed(logger, 'auto-update', err, { detail: 'startup auto-update tick failed' });
      });
    }, startupDelayMs);
    startupTimer.unref?.();

    periodicTimer = setInterval(() => {
      void runAutoTick().catch((err) => {
        logSuppressed(logger, 'auto-update', err, { detail: 'periodic auto-update tick failed' });
      });
    }, checkIntervalMs);
    periodicTimer.unref?.();
  }

  const dispose = () => {
    disposed = true;
    if (startupTimer) {
      clearTimeout(startupTimer);
      startupTimer = null;
    }
    if (periodicTimer) {
      clearInterval(periodicTimer);
      periodicTimer = null;
    }
    clearIdleRetryTimer();
  };

  return {
    getConfig: () => ({
      autoUpdateBridge: persisted.autoUpdateBridge,
      autoUpdatePlugins: persisted.autoUpdatePlugins,
      installedVersion: persisted.installedVersion,
      installedSha256: persisted.installedSha256,
      installedReleaseTag: persisted.installedReleaseTag,
      lastCheckedAt: persisted.lastCheckedAt,
      lastUpdatedAt: persisted.lastUpdatedAt,
      lastError: persisted.lastError,
    }),
    getSummarySnapshot: () => ({
      autoUpdateBridge: persisted.autoUpdateBridge,
      autoUpdatePlugins: persisted.autoUpdatePlugins,
      phase: runtimeStatus.phase,
      installedSha256: persisted.installedSha256,
      lastCheckedAt: persisted.lastCheckedAt,
      lastUpdatedAt: persisted.lastUpdatedAt,
      lastError: persisted.lastError,
      bridgeUpdateAvailable: Boolean(runtimeStatus.bridgeUpdate?.updateAvailable),
      bridgeLatestVersion: runtimeStatus.bridgeUpdate?.latestVersion ?? bridgeVersion,
      pluginUpdatesAvailable: runtimeStatus.pluginUpdates.filter((p) => p.updateAvailable).length,
    }),
    setConfig,
    getStatus,
    checkForUpdates,
    applyUpdates,
    runAutoTick,
    dispose,
  };
}
