#!/usr/bin/env node
/**
 * Prepare self-hosted CJK variable font (Noto Sans SC VF WOFF2) for Flutter Web
 * GitHub Pages deployment and verify local-CanvasKit / zero-gstatic invariants.
 *
 * - Never commits binary font files to git: operates strictly on build output
 *   (`app/build/web`) and an out-of-repo cache directory.
 * - Downloads pinned `notofonts/noto-cjk` (`Sans2.004`) with SHA-256 verification.
 * - Subsets to GB2312 + GrassBag UI source characters + Latin/Symbols and compresses
 *   to WOFF2 (~1.9 MB covering weights 100–900 in a single request).
 * - Registers the self-hosted font as CanvasKit's default `"Roboto"` family in
 *   `assets/FontManifest.json` so CanvasKit neither downloads Roboto nor CJK chunks
 *   from `fonts.gstatic.com`, eliminating Chinese `☒` tofu glyphs on first paint.
 *
 * Usage:
 *   node scripts/prepare_web_pages_fonts.mjs [--web-dir app/build/web] [--cache-dir <dir>]
 */

import crypto from 'node:crypto';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { spawnSync } from 'node:child_process';
import { fileURLToPath } from 'node:url';

const ROOT_DIR = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');

const NOTO_SC_VF_COMMIT = '523d033d6cb47f4a80c58a35753646f5c3608a78'; // notofonts/noto-cjk tag Sans2.004
const NOTO_SC_VF_SHA256 = 'd68bafcb48a2707749396aa12bbbd833cb70401f3a9a689fd2902c7e0d295964';
const NOTO_SC_VF_URLS = [
  `https://cdn.jsdelivr.net/gh/notofonts/noto-cjk@${NOTO_SC_VF_COMMIT}/Sans/Variable/TTF/Subset/NotoSansSC-VF.ttf`,
  `https://raw.githubusercontent.com/notofonts/noto-cjk/${NOTO_SC_VF_COMMIT}/Sans/Variable/TTF/Subset/NotoSansSC-VF.ttf`,
];

const OUTPUT_FONT_ASSET = 'fonts/NotoSansSC-VF.woff2';
const MIN_WOFF2_BYTES = 512 * 1024;
const MAX_WOFF2_BYTES = 6 * 1024 * 1024;

const UNICODE_RANGES = [
  [0x0020, 0x007e], // Basic Latin
  [0x00a0, 0x00ff], // Latin-1 Supplement
  [0x2000, 0x206f], // General Punctuation
  [0x2190, 0x21ff], // Arrows
  [0x2200, 0x22ff], // Mathematical Operators
  [0x2300, 0x23ff], // Miscellaneous Technical (⌘ ⌥ ⇧ ⌃ ⏎ ⌫ etc.)
  [0x2500, 0x25ff], // Box Drawing, Block Elements, Geometric Shapes
  [0x2600, 0x26ff], // Miscellaneous Symbols
  [0x2700, 0x27bf], // Dingbats (✓ ✕ etc.)
  [0x3000, 0x303f], // CJK Symbols and Punctuation
  [0xff00, 0xffef], // Halfwidth and Fullwidth Forms
];

function parseArgs(argv) {
  const args = {
    webDir: path.join(ROOT_DIR, 'app', 'build', 'web'),
    appLibDir: path.join(ROOT_DIR, 'app', 'lib'),
    appWebDir: path.join(ROOT_DIR, 'app', 'web'),
    cacheDir:
      process.env.GRASSBAG_WEB_FONT_CACHE_DIR ||
      path.join(os.tmpdir(), 'grassbag-web-fonts-cache'),
  };

  for (let i = 0; i < argv.length; i += 1) {
    const flag = argv[i];
    if (flag === '--web-dir' && argv[i + 1]) {
      args.webDir = path.resolve(argv[++i]);
    } else if (flag === '--cache-dir' && argv[i + 1]) {
      args.cacheDir = path.resolve(argv[++i]);
    } else if (flag === '--app-lib-dir' && argv[i + 1]) {
      args.appLibDir = path.resolve(argv[++i]);
    } else if (flag === '--app-web-dir' && argv[i + 1]) {
      args.appWebDir = path.resolve(argv[++i]);
    } else if (flag === '-h' || flag === '--help') {
      console.log(
        'Usage: node scripts/prepare_web_pages_fonts.mjs [--web-dir app/build/web] [--cache-dir <dir>]'
      );
      process.exit(0);
    } else {
      throw new Error(`Unknown argument: ${flag}`);
    }
  }
  return args;
}

function sha256File(filePath) {
  const hash = crypto.createHash('sha256');
  hash.update(fs.readFileSync(filePath));
  return hash.digest('hex');
}

async function ensureSourceFont(cacheDir) {
  fs.mkdirSync(cacheDir, { recursive: true });
  const targetPath = path.join(
    cacheDir,
    `NotoSansSC-VF-${NOTO_SC_VF_COMMIT.slice(0, 8)}.ttf`
  );

  if (fs.existsSync(targetPath)) {
    const actual = sha256File(targetPath);
    if (actual === NOTO_SC_VF_SHA256) {
      console.log(`[web-fonts] Reusing verified cached font: ${targetPath}`);
      return targetPath;
    }
    console.warn(
      `[web-fonts] Cached font SHA-256 mismatch (${actual}); re-downloading...`
    );
    fs.unlinkSync(targetPath);
  }

  const errors = [];
  for (const url of NOTO_SC_VF_URLS) {
    console.log(`[web-fonts] Downloading NotoSansSC-VF.ttf from ${url}`);
    try {
      const response = await fetch(url, { redirect: 'follow' });
      if (!response.ok) {
        throw new Error(`HTTP ${response.status} ${response.statusText}`);
      }
      const buffer = Buffer.from(await response.arrayBuffer());
      const actual = crypto.createHash('sha256').update(buffer).digest('hex');
      if (actual !== NOTO_SC_VF_SHA256) {
        throw new Error(
          `SHA-256 mismatch: expected ${NOTO_SC_VF_SHA256}, got ${actual}`
        );
      }
      const tmpPath = `${targetPath}.${process.pid}.tmp`;
      fs.writeFileSync(tmpPath, buffer);
      fs.renameSync(tmpPath, targetPath);
      console.log(
        `[web-fonts] Verified NotoSansSC-VF.ttf (${(buffer.length / (1024 * 1024)).toFixed(2)} MB, sha256=${actual.slice(0, 12)}...)`
      );
      return targetPath;
    } catch (err) {
      errors.push(`${url}: ${err.message}`);
      console.warn(`[web-fonts] Mirror failed (${url}): ${err.message}`);
    }
  }

  throw new Error(
    `Failed to download verified NotoSansSC-VF.ttf from all mirrors:\n  - ${errors.join('\n  - ')}`
  );
}

function collectFilesRecursive(dir, extFilter, out = []) {
  if (!fs.existsSync(dir)) return out;
  for (const entry of fs.readdirSync(dir, { withFileTypes: true })) {
    const fullPath = path.join(dir, entry.name);
    if (entry.isDirectory()) {
      collectFilesRecursive(fullPath, extFilter, out);
    } else if (entry.isFile() && extFilter(entry.name)) {
      out.push(fullPath);
    }
  }
  return out;
}

function buildSubsetCharacterString(appLibDir, appWebDir) {
  const chars = new Set();

  // 1. All GB2312 characters (6,763 Simplified Chinese Hanzi + punctuation + symbols)
  const gbDecoder = new TextDecoder('gb18030', { fatal: true });
  const pair = new Uint8Array(2);
  for (let lead = 0xa1; lead <= 0xf7; lead += 1) {
    pair[0] = lead;
    for (let trail = 0xa1; trail <= 0xfe; trail += 1) {
      pair[1] = trail;
      try {
        const decoded = gbDecoder.decode(pair);
        for (const ch of decoded) {
          chars.add(ch);
        }
      } catch {
        // Unassigned GB2312 code position
      }
    }
  }

  // 2. Core Latin, punctuation, arrows, math, technical, geometric & CJK punctuation ranges
  for (const [start, end] of UNICODE_RANGES) {
    for (let cp = start; cp <= end; cp += 1) {
      chars.add(String.fromCodePoint(cp));
    }
  }

  // 3. Every character appearing in app/lib/**/*.dart and app/web/*.{html,json,js}
  const sourceFiles = [
    ...collectFilesRecursive(appLibDir, (n) => n.endsWith('.dart')),
    ...collectFilesRecursive(
      appWebDir,
      (n) => n.endsWith('.html') || n.endsWith('.json') || n.endsWith('.js')
    ),
  ];
  for (const file of sourceFiles) {
    const content = fs.readFileSync(file, 'utf8');
    for (const ch of content) {
      const cp = ch.codePointAt(0);
      if (cp !== undefined && cp >= 0x20 && cp !== 0xfeff) {
        chars.add(ch);
      }
    }
  }

  return Array.from(chars)
    .sort((a, b) => a.codePointAt(0) - b.codePointAt(0))
    .join('');
}

function detectSubsetter() {
  const candidates = [
    {
      label: 'pyftsubset',
      cmd: 'pyftsubset',
      baseArgs: [],
      probeArgs: ['--version'],
    },
    {
      label: 'python3 -m fontTools.subset',
      cmd: 'python3',
      baseArgs: ['-m', 'fontTools.subset'],
      probeArgs: ['-c', 'import fontTools.subset, brotli'],
    },
    {
      label: 'uv run --with fonttools --with brotli pyftsubset',
      cmd: 'uv',
      baseArgs: ['run', '--with', 'fonttools', '--with', 'brotli', 'pyftsubset'],
      probeArgs: ['--version'],
    },
  ];

  for (const candidate of candidates) {
    const probe = spawnSync(candidate.cmd, candidate.probeArgs, {
      stdio: 'ignore',
    });
    if (probe.status === 0) {
      return candidate;
    }
  }

  throw new Error(
    'No fontTools + brotli subsetter found. Install via `pip install fonttools brotli` or ensure `uv` is on PATH.'
  );
}

function subsetToWoff2(sourceFontPath, outputFontPath, charString) {
  const subsetter = detectSubsetter();
  const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), 'grassbag-font-subset-'));
  const charsFile = path.join(tmpDir, 'chars.txt');
  try {
    fs.writeFileSync(charsFile, charString, 'utf8');
    fs.mkdirSync(path.dirname(outputFontPath), { recursive: true });

    const args = [
      ...subsetter.baseArgs,
      sourceFontPath,
      `--output-file=${outputFontPath}`,
      '--flavor=woff2',
      `--text-file=${charsFile}`,
      '--layout-features=*',
    ];

    console.log(
      `[web-fonts] Subsetting ${charString.length} unique characters via "${subsetter.label}"...`
    );
    const result = spawnSync(subsetter.cmd, args, {
      stdio: 'inherit',
    });
    if (result.status !== 0) {
      throw new Error(
        `Font subsetting failed (exit code ${result.status ?? 'null'})`
      );
    }
  } finally {
    fs.rmSync(tmpDir, { recursive: true, force: true });
  }

  const stat = fs.statSync(outputFontPath);
  const header = fs.readFileSync(outputFontPath).subarray(0, 4).toString('ascii');
  if (header !== 'wOF2') {
    throw new Error(
      `Expected WOFF2 header ("wOF2") in ${outputFontPath}, got ${JSON.stringify(header)}`
    );
  }
  if (stat.size < MIN_WOFF2_BYTES || stat.size > MAX_WOFF2_BYTES) {
    throw new Error(
      `Unexpected subset WOFF2 size ${stat.size} bytes (expected ${MIN_WOFF2_BYTES}..${MAX_WOFF2_BYTES})`
    );
  }
  console.log(
    `[web-fonts] Wrote ${outputFontPath} (${(stat.size / (1024 * 1024)).toFixed(2)} MB, sha256=${sha256File(outputFontPath).slice(0, 12)}...)`
  );
}

function updateFontManifest(webDir) {
  const manifestPath = path.join(webDir, 'assets', 'FontManifest.json');
  if (!fs.existsSync(manifestPath)) {
    throw new Error(`Missing FontManifest.json at ${manifestPath}`);
  }
  const parsed = JSON.parse(fs.readFileSync(manifestPath, 'utf8'));
  if (!Array.isArray(parsed)) {
    throw new Error(`Unexpected FontManifest.json format (expected JSON array)`);
  }

  const next = parsed.filter((entry) => entry && entry.family !== 'Roboto');
  next.push({
    family: 'Roboto',
    fonts: [{ asset: OUTPUT_FONT_ASSET }],
  });

  fs.writeFileSync(manifestPath, `${JSON.stringify(next)}\n`, 'utf8');
  console.log(`[web-fonts] Updated ${manifestPath} with self-hosted "Roboto" -> ${OUTPUT_FONT_ASSET}`);
}

function verifyWebBundle(webDir) {
  const requiredFiles = [
    'index.html',
    'flutter_bootstrap.js',
    'main.dart.js',
    'canvaskit/canvaskit.js',
    'canvaskit/canvaskit.wasm',
    'canvaskit/chromium/canvaskit.js',
    'canvaskit/chromium/canvaskit.wasm',
    'assets/FontManifest.json',
    `assets/${OUTPUT_FONT_ASSET}`,
  ];

  for (const rel of requiredFiles) {
    const full = path.join(webDir, rel);
    if (!fs.existsSync(full)) {
      throw new Error(`Web bundle verification failed: missing ${rel}`);
    }
  }

  // If built with --wasm, also verify self-hosted SkWasm GPU runtime assets exist.
  if (fs.existsSync(path.join(webDir, 'main.dart.wasm'))) {
    for (const rel of ['main.dart.mjs', 'canvaskit/skwasm.js', 'canvaskit/skwasm.wasm']) {
      if (!fs.existsSync(path.join(webDir, rel))) {
        throw new Error(`Web bundle verification failed: --wasm build missing ${rel}`);
      }
    }
  }

  const bootstrap = fs.readFileSync(
    path.join(webDir, 'flutter_bootstrap.js'),
    'utf8'
  );
  if (!bootstrap.includes('"useLocalCanvasKit":true')) {
    throw new Error(
      'Web bundle verification failed: flutter_bootstrap.js missing "useLocalCanvasKit":true (build with --no-web-resources-cdn)'
    );
  }
  if (!bootstrap.includes('canvasKitBaseUrl')) {
    throw new Error(
      'Web bundle verification failed: flutter_bootstrap.js missing canvasKitBaseUrl'
    );
  }
  if (!bootstrap.includes('canvasKitForceCpuOnly: false')) {
    throw new Error(
      'Web bundle verification failed: flutter_bootstrap.js missing canvasKitForceCpuOnly: false'
    );
  }
  if (!bootstrap.includes('fontFallbackBaseUrl')) {
    throw new Error(
      'Web bundle verification failed: flutter_bootstrap.js missing fontFallbackBaseUrl'
    );
  }

  const manifest = JSON.parse(
    fs.readFileSync(path.join(webDir, 'assets', 'FontManifest.json'), 'utf8')
  );
  const roboto = manifest.find((f) => f && f.family === 'Roboto');
  if (!roboto || !Array.isArray(roboto.fonts) || roboto.fonts.length === 0) {
    throw new Error(
      'Web bundle verification failed: FontManifest.json missing "Roboto" family'
    );
  }
  for (const family of manifest) {
    for (const font of family.fonts || []) {
      const assetPath = path.join(webDir, 'assets', font.asset);
      if (!fs.existsSync(assetPath)) {
        throw new Error(
          `Web bundle verification failed: FontManifest asset missing on disk: ${font.asset}`
        );
      }
    }
  }

  console.log('[web-fonts] All local CanvasKit & self-hosted CJK font invariants verified.');
}

async function main() {
  const args = parseArgs(process.argv.slice(2));
  if (!fs.existsSync(args.webDir)) {
    throw new Error(`Web build directory does not exist: ${args.webDir}`);
  }

  const sourceFontPath = await ensureSourceFont(args.cacheDir);
  const charString = buildSubsetCharacterString(args.appLibDir, args.appWebDir);
  const outputFontPath = path.join(args.webDir, 'assets', OUTPUT_FONT_ASSET);
  subsetToWoff2(sourceFontPath, outputFontPath, charString);
  updateFontManifest(args.webDir);
  verifyWebBundle(args.webDir);
}

main().catch((err) => {
  console.error(`[web-fonts] ERROR: ${err.message}`);
  process.exit(1);
});
