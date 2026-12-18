#!/usr/bin/env node
/**
 * Generate `latest-release.json` for the GrassBag GitHub Pages showcase site.
 *
 * - Queries the GitHub Releases API for the latest published release.
 * - Normalizes platform installers (Android APK, macOS ZIP, iOS/iPadOS IPA),
 *   companion tools (`dsh-gbridge.tgz`), checksums (`SHA256SUMS.txt`), and
 *   release highlights into a compact, deterministic JSON manifest.
 * - If offline, rate-limited, or missing a token, gracefully preserves the
 *   existing fallback manifest (or built-in baseline snapshot) and exits 0.
 *
 * Usage:
 *   node scripts/generate_pages_release_manifest.mjs \
 *     [--out site/data/latest-release.json] \
 *     [--fallback site/data/latest-release.json] \
 *     [--repo moduqishi/grassbag] \
 *     [--offline]
 */

import fs from 'node:fs';
import path from 'node:path';
import { execFileSync } from 'node:child_process';
import { fileURLToPath } from 'node:url';

const ROOT_DIR = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const DEFAULT_REPO = process.env.GITHUB_REPOSITORY || 'moduqishi/grassbag';
const DEFAULT_OUT = path.join(ROOT_DIR, 'site', 'data', 'latest-release.json');
const FETCH_TIMEOUT_MS = 12_000;

const BUILTIN_FALLBACK = {
  schemaVersion: 1,
  repo: 'moduqishi/grassbag',
  generatedAt: '2026-12-18T16:00:00.000Z',
  source: 'builtin-fallback',
  release: {
    tagName: 'v2.1.9',
    version: '2.1.9',
    name: 'GrassBag v2.1.9',
    publishedAt: '2026-12-18T15:57:14Z',
    htmlUrl: 'https://github.com/moduqishi/grassbag/releases/tag/v2.1.9',
    releasesUrl: 'https://github.com/moduqishi/grassbag/releases',
    highlights: [
      '去套壳清透液态玻璃运行外壳、用户外观主题菜单与独立 App 启动转场 (M2-C v2) (#145)',
    ],
  },
  platforms: {
    android: {
      id: 'android',
      label: 'Android',
      arch: 'ARM64 (arm64-v8a)',
      format: 'APK',
      requirement: 'Android 8.0+ · 内置本机 Ubuntu DSH 容器',
      fileName: 'grassbag-v2.1.9+210-arm64-v8a.apk',
      downloadUrl:
        'https://github.com/moduqishi/grassbag/releases/download/v2.1.9/grassbag-v2.1.9%2B210-arm64-v8a.apk',
      sizeBytes: 46720108,
      sizeLabel: '44.6 MB',
      sha256: '84a875ecde307c38c9cebb244f15d2013597efc7eabe49a53efefe10d60c7111',
    },
    macos: {
      id: 'macos',
      label: 'macOS',
      arch: 'Apple Silicon (arm64)',
      format: 'ZIP',
      requirement: 'macOS 12+ · 原生 Swift 液态玻璃桌面端',
      fileName: 'grassbag-v2.1.9+210-macos-arm64.zip',
      downloadUrl:
        'https://github.com/moduqishi/grassbag/releases/download/v2.1.9/grassbag-v2.1.9%2B210-macos-arm64.zip',
      sizeBytes: 16867214,
      sizeLabel: '16.1 MB',
      sha256: 'f292b751d15780cbeb1e047ab847b12b9732f27eac25d65fc9e126142f4227d9',
    },
    ios: {
      id: 'ios',
      label: 'iOS / iPadOS',
      arch: 'arm64 (未签名 IPA)',
      format: 'IPA',
      requirement: 'iOS / iPadOS 15+ 远程 · 17+ 本机容器（需自签）',
      fileName: 'grassbag-v2.1.9+210-ios-ipados-unsigned.ipa',
      downloadUrl:
        'https://github.com/moduqishi/grassbag/releases/download/v2.1.9/grassbag-v2.1.9%2B210-ios-ipados-unsigned.ipa',
      sizeBytes: 35667289,
      sizeLabel: '34.0 MB',
      sha256: 'c3383d235715608dbfd2f6bc497e00e608679f7e4a0415433e8ba2c9d0584a9a',
    },
  },
  extras: {
    gbridge: {
      label: 'DSH GBridge 电脑端连接插件',
      fileName: 'dsh-gbridge.tgz',
      downloadUrl:
        'https://github.com/moduqishi/grassbag/releases/download/v2.1.9/dsh-gbridge.tgz',
      sizeBytes: 513501,
      sizeLabel: '501 KB',
      sha256: '8126ed272b7350a77bbc866a771661c30176160e30acece8c5d626aa8d474a1b',
    },
    checksums: {
      label: 'SHA256SUMS.txt 校验文件',
      fileName: 'SHA256SUMS.txt',
      downloadUrl:
        'https://github.com/moduqishi/grassbag/releases/download/v2.1.9/SHA256SUMS.txt',
      sizeBytes: 394,
      sizeLabel: '394 B',
      sha256: '12c4997a08aff01029a0f3aa6d17393a3b463eaae66f9767319be418b2a861c9',
    },
  },
};

function parseArgs(argv) {
  const args = {
    out: DEFAULT_OUT,
    fallback: DEFAULT_OUT,
    repo: DEFAULT_REPO,
    offline: false,
  };
  for (let i = 0; i < argv.length; i += 1) {
    const flag = argv[i];
    if (flag === '--out' && argv[i + 1]) {
      args.out = path.resolve(argv[++i]);
    } else if (flag === '--fallback' && argv[i + 1]) {
      args.fallback = path.resolve(argv[++i]);
    } else if (flag === '--repo' && argv[i + 1]) {
      args.repo = argv[++i];
    } else if (flag === '--offline') {
      args.offline = true;
    } else if (flag === '-h' || flag === '--help') {
      console.log(
        'Usage: node scripts/generate_pages_release_manifest.mjs [--out path] [--fallback path] [--repo owner/repo] [--offline]'
      );
      process.exit(0);
    } else {
      throw new Error(`Unknown argument: ${flag}`);
    }
  }
  return args;
}

export function formatBytes(bytes) {
  const value = Number(bytes);
  if (!Number.isFinite(value) || value <= 0) return '—';
  if (value >= 1024 * 1024) {
    return `${(value / (1024 * 1024)).toFixed(1)} MB`;
  }
  if (value >= 1024) {
    return `${Math.round(value / 1024)} KB`;
  }
  return `${Math.round(value)} B`;
}

function normalizeSha256(digest) {
  if (typeof digest !== 'string') return '';
  const cleaned = digest.replace(/^sha256:/i, '').trim().toLowerCase();
  return /^[0-9a-f]{64}$/.test(cleaned) ? cleaned : '';
}

function extractBodySha256(body, labelPattern) {
  if (typeof body !== 'string') return '';
  const re = new RegExp(`${labelPattern}[^\\n]*?\`([0-9a-fA-F]{64})\``);
  const match = body.match(re);
  return match ? match[1].toLowerCase() : '';
}

function extractHighlights(body) {
  if (typeof body !== 'string' || !body.trim()) return [];
  const lines = body.split(/\r?\n/);
  const highlights = [];
  let inUpdates = false;
  for (const rawLine of lines) {
    const line = rawLine.trim();
    if (/^#{2,3}\s*(更新内容|更新亮点|What's Changed|Highlights)/i.test(line)) {
      inUpdates = true;
      continue;
    }
    if (inUpdates && /^#{1,3}\s+/.test(line)) {
      break;
    }
    if (inUpdates && /^[-*]\s+/.test(line)) {
      const cleaned = line
        .replace(/^[-*]\s+/, '')
        .replace(/^(?:feat|fix|chore|perf|refactor|style|docs)(?:\([^)]+\))?:\s*/i, '')
        .trim();
      if (cleaned) highlights.push(cleaned);
    }
  }
  return highlights.slice(0, 5);
}

function pickAsset(assets, predicate) {
  return assets.find((a) => a && typeof a.name === 'string' && predicate(a.name.toLowerCase()));
}

function buildAssetEntry(asset, defaults, fallbackEntry) {
  if (!asset) {
    return fallbackEntry ? { ...fallbackEntry } : null;
  }
  const downloadUrl = asset.browser_download_url || asset.url || '';
  const sizeBytes = Number(asset.size) || 0;
  const sha256 =
    normalizeSha256(asset.digest) ||
    defaults.bodySha256 ||
    (fallbackEntry && fallbackEntry.sha256) ||
    '';

  return {
    ...defaults.meta,
    fileName: asset.name,
    downloadUrl,
    sizeBytes,
    sizeLabel: formatBytes(sizeBytes),
    sha256,
  };
}

export function normalizeReleasePayload(payload, repo, fallbackManifest) {
  const baseFallback = fallbackManifest || BUILTIN_FALLBACK;
  const tagName = String(payload.tag_name || payload.tagName || '').trim();
  if (!tagName) {
    throw new Error('Release payload missing tag_name');
  }
  const assets = Array.isArray(payload.assets) ? payload.assets : [];
  const body = typeof payload.body === 'string' ? payload.body : '';

  const apkAsset = pickAsset(assets, (n) => n.endsWith('.apk'));
  const macAsset = pickAsset(
    assets,
    (n) => (n.includes('macos') || n.includes('darwin')) && (n.endsWith('.zip') || n.endsWith('.dmg'))
  );
  const ipaAsset = pickAsset(assets, (n) => n.endsWith('.ipa'));
  const gbridgeAsset = pickAsset(assets, (n) => n.includes('dsh-gbridge') && n.endsWith('.tgz'));
  const checksumAsset = pickAsset(assets, (n) => n.includes('sha256'));

  const highlights = extractHighlights(body);
  const repoUrl = `https://github.com/${repo}`;

  return {
    schemaVersion: 1,
    repo,
    generatedAt: new Date().toISOString(),
    source: 'github-api',
    release: {
      tagName,
      version: tagName.replace(/^v/i, ''),
      name: String(payload.name || `GrassBag ${tagName}`).trim(),
      publishedAt: String(payload.published_at || payload.publishedAt || new Date().toISOString()),
      htmlUrl: String(payload.html_url || payload.url || `${repoUrl}/releases/tag/${tagName}`),
      releasesUrl: `${repoUrl}/releases`,
      highlights:
        highlights.length > 0
          ? highlights
          : (baseFallback.release && baseFallback.release.highlights) || [],
    },
    platforms: {
      android: buildAssetEntry(
        apkAsset,
        {
          bodySha256: extractBodySha256(body, 'APK\\s*SHA-?256'),
          meta: {
            id: 'android',
            label: 'Android',
            arch: 'ARM64 (arm64-v8a)',
            format: 'APK',
            requirement: 'Android 8.0+ · 内置本机 Ubuntu DSH 容器',
          },
        },
        baseFallback.platforms && baseFallback.platforms.android
      ),
      macos: buildAssetEntry(
        macAsset,
        {
          bodySha256: extractBodySha256(body, 'macOS\\s*SHA-?256'),
          meta: {
            id: 'macos',
            label: 'macOS',
            arch: 'Apple Silicon (arm64)',
            format: 'ZIP',
            requirement: 'macOS 12+ · 原生 Swift 液态玻璃桌面端',
          },
        },
        baseFallback.platforms && baseFallback.platforms.macos
      ),
      ios: buildAssetEntry(
        ipaAsset,
        {
          bodySha256: extractBodySha256(body, 'iOS[^\\n]*SHA-?256'),
          meta: {
            id: 'ios',
            label: 'iOS / iPadOS',
            arch: 'arm64 (未签名 IPA)',
            format: 'IPA',
            requirement: 'iOS / iPadOS 15+ 远程 · 17+ 本机容器（需自签）',
          },
        },
        baseFallback.platforms && baseFallback.platforms.ios
      ),
    },
    extras: {
      gbridge: buildAssetEntry(
        gbridgeAsset,
        {
          bodySha256: extractBodySha256(body, '插件\\s*SHA-?256'),
          meta: {
            label: 'DSH GBridge 电脑端连接插件',
          },
        },
        baseFallback.extras && baseFallback.extras.gbridge
      ),
      checksums: buildAssetEntry(
        checksumAsset,
        {
          bodySha256: '',
          meta: {
            label: 'SHA256SUMS.txt 校验文件',
          },
        },
        baseFallback.extras && baseFallback.extras.checksums
      ),
    },
  };
}

function readFallback(fallbackPath) {
  if (fallbackPath && fs.existsSync(fallbackPath)) {
    try {
      const parsed = JSON.parse(fs.readFileSync(fallbackPath, 'utf8'));
      if (parsed && parsed.release && parsed.platforms) {
        return parsed;
      }
    } catch (err) {
      console.warn(`[pages-manifest] Fallback file unreadable (${fallbackPath}): ${err.message}`);
    }
  }
  return BUILTIN_FALLBACK;
}

async function fetchLatestRelease(repo) {
  const url = `https://api.github.com/repos/${repo}/releases/latest`;
  const headers = {
    Accept: 'application/vnd.github+json',
    'X-GitHub-Api-Version': '2022-11-28',
    'User-Agent': 'grassbag-pages-manifest-generator',
  };
  const token = process.env.GITHUB_TOKEN || process.env.GH_TOKEN || '';
  if (token) {
    headers.Authorization = `Bearer ${token}`;
  }

  try {
    const response = await fetch(url, {
      headers,
      redirect: 'follow',
      signal: AbortSignal.timeout(FETCH_TIMEOUT_MS),
    });
    if (!response.ok) {
      throw new Error(`GitHub API HTTP ${response.status} ${response.statusText}`);
    }
    return response.json();
  } catch (fetchErr) {
    // Fallback to curl when Node's native fetch does not inherit local HTTP(S) proxy settings
    try {
      const curlArgs = [
        '-fsSL',
        '--max-time',
        String(Math.ceil(FETCH_TIMEOUT_MS / 1000)),
        '-H',
        'Accept: application/vnd.github+json',
        '-H',
        'X-GitHub-Api-Version: 2022-11-28',
        '-H',
        'User-Agent: grassbag-pages-manifest-generator',
      ];
      if (token) {
        curlArgs.push('-H', `Authorization: Bearer ${token}`);
      }
      curlArgs.push(url);
      const stdout = execFileSync('curl', curlArgs, { encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe'] });
      return JSON.parse(stdout);
    } catch (_) {
      throw fetchErr;
    }
  }
}

function writeJsonAtomic(outPath, data) {
  fs.mkdirSync(path.dirname(outPath), { recursive: true });
  const tmpPath = `${outPath}.${process.pid}.tmp`;
  fs.writeFileSync(tmpPath, `${JSON.stringify(data, null, 2)}\n`, 'utf8');
  fs.renameSync(tmpPath, outPath);
}

async function main() {
  const args = parseArgs(process.argv.slice(2));
  const fallback = readFallback(args.fallback);

  if (args.offline) {
    const offlineCopy = {
      ...fallback,
      repo: args.repo,
      source: fallback.source || 'fallback-offline',
    };
    writeJsonAtomic(args.out, offlineCopy);
    console.log(
      `[pages-manifest] Offline mode: wrote ${offlineCopy.release.tagName} snapshot to ${args.out}`
    );
    return;
  }

  try {
    const payload = await fetchLatestRelease(args.repo);
    const manifest = normalizeReleasePayload(payload, args.repo, fallback);
    writeJsonAtomic(args.out, manifest);
    console.log(
      `[pages-manifest] Synced ${manifest.release.tagName} (${manifest.platforms.android?.sizeLabel ?? '-'} APK, ${manifest.platforms.macos?.sizeLabel ?? '-'} macOS, ${manifest.platforms.ios?.sizeLabel ?? '-'} IPA) -> ${args.out}`
    );
  } catch (err) {
    console.warn(
      `[pages-manifest] Live fetch unavailable (${err.message}); preserving fallback ${fallback.release.tagName}.`
    );
    const preserved = {
      ...fallback,
      source: 'fallback',
    };
    writeJsonAtomic(args.out, preserved);
    console.log(`[pages-manifest] Wrote fallback manifest -> ${args.out}`);
  }
}

const isCli =
  process.argv[1] &&
  path.resolve(process.argv[1]) === path.resolve(fileURLToPath(import.meta.url));

if (isCli) {
  main().catch((err) => {
    console.error(`[pages-manifest] Unexpected error: ${err.message}`);
    process.exit(1);
  });
}
