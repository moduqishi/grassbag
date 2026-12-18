#!/usr/bin/env node
/**
 * Offline verifier for the GrassBag GitHub Pages showcase site (`site/`)
 * and optional assembled GitHub Pages output (`--dist <dir>`).
 *
 * Verifies:
 *   1. All required showcase site files exist (`index.html`, `styles.css`, `app.js`,
 *      `404.html`, official brand icons, `data/latest-release.json`).
 *   2. Zero external blocking CDN references (`gstatic.com`, `fonts.googleapis.com`,
 *      `unpkg.com`, `jsdelivr.net`, `cdnjs.cloudflare.com`, external `<script src>` /
 *      `<link rel="stylesheet">` / CSS `@import`).
 *   3. Official app icon parity (`site/assets/grassbag-app-icon.svg` matches
 *      `app/assets/brand/grassbag_app_icon.svg` byte-for-byte).
 *   4. All `./app/` online-experience entry points, internal `#anchor` links,
 *      and relative asset paths in `site/index.html` resolve cleanly.
 *   5. `latest-release.json` conforms to schema v1 with Android / macOS / iOS /
 *      DSH GBridge / SHA256SUMS direct download links and valid sizes.
 *   6. When `--dist <dir>` is passed, additionally verifies the dual-layer Pages
 *      bundle: root `index.html`, `.nojekyll`, `404.html`, `data/latest-release.json`,
 *      `app/index.html` (`<base href="/grassbag/app/">`), `app/404.html`, and
 *      `app/flutter_bootstrap.js`.
 *
 * Usage:
 *   node scripts/verify_web_pages_site.mjs [--site-dir site] [--dist <distDir>]
 */

import crypto from 'node:crypto';
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const ROOT_DIR = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');

const FORBIDDEN_CDN_PATTERNS = [
  /gstatic\.com/i,
  /fonts\.googleapis\.com/i,
  /unpkg\.com/i,
  /cdn\.jsdelivr\.net/i,
  /cdnjs\.cloudflare\.com/i,
  /ajax\.googleapis\.com/i,
  /esm\.sh/i,
  /skypack\.dev/i,
];

const EXTERNAL_BLOCKING_TAG_PATTERNS = [
  /<script\b[^>]*\bsrc\s*=\s*["']https?:\/\//i,
  /<link\b[^>]*\brel\s*=\s*["'][^"']*stylesheet[^"']*["'][^>]*\bhref\s*=\s*["']https?:\/\//i,
  /<link\b[^>]*\bhref\s*=\s*["']https?:\/\/[^"']*["'][^>]*\brel\s*=\s*["'][^"']*stylesheet[^"']*["']/i,
  /@import\s+(?:url\()?["']https?:\/\//i,
];

const FORBIDDEN_BRAND_COPY_PATTERNS = [
  { label: 'Apple', regex: /\bapple\b/i },
  { label: 'Siri', regex: /\bsiri\b/i },
  { label: 'iOS 27', regex: /\biOS\s*27\b/i },
  { label: 'iPadOS 27', regex: /\biPadOS\s*27\b/i },
  { label: 'WWDC', regex: /\bwwdc\b/i },
  { label: 'Linear', regex: /\blinear\b/i },
  { label: 'Raycast', regex: /\braycast\b/i },
  { label: 'Stripe', regex: /\bstripe\b/i },
  { label: 'Lusion', regex: /\blusion\b/i },
  { label: '炫技', regex: /炫技/ },
  { label: '电影级', regex: /电影级/ },
  { label: '艺术品', regex: /艺术品/ },
  { label: '大师级', regex: /大师级/ },
  { label: '颠覆', regex: /颠覆/ },
  { label: '光学', regex: /光学/ },
  { label: '折射', regex: /折射/ },
  { label: '色散', regex: /色散/ },
  { label: '外观材质', regex: /外观材质/ },
  { label: '液态玻璃', regex: /液态玻璃/ },
  { label: '光学丝绸', regex: /光学丝绸/ },
  { label: '长出真实玻璃', regex: /长出真实玻璃/ },
  { label: '外观与主题', regex: /外观与主题/ },
];

function extractVisibleTextFromHtml(html) {
  return html
    .replace(/<!--[\s\S]*?-->/g, ' ')
    .replace(/<script\b[^>]*>[\s\S]*?<\/script>/gi, ' ')
    .replace(/<style\b[^>]*>[\s\S]*?<\/style>/gi, ' ')
    .replace(/<[^>]+>/g, ' ');
}

function extractStringLiteralsFromJs(js) {
  const withoutComments = js
    .replace(/\/\*[\s\S]*?\*\//g, ' ')
    .replace(/(^|[^:\\])\/\/[^\n]*/g, '$1 ');
  const literals = [];
  for (const m of withoutComments.matchAll(/(['"`])((?:\\.|(?!\1)[^\\])*)\1/g)) {
    literals.push(m[2]);
  }
  return literals.join('\n');
}

function parseArgs(argv) {
  const args = {
    siteDir: path.join(ROOT_DIR, 'site'),
    distDir: null,
  };
  for (let i = 0; i < argv.length; i += 1) {
    const flag = argv[i];
    if (flag === '--site-dir' && argv[i + 1]) {
      args.siteDir = path.resolve(argv[++i]);
    } else if (flag === '--dist' && argv[i + 1]) {
      args.distDir = path.resolve(argv[++i]);
    } else if (flag === '-h' || flag === '--help') {
      console.log('Usage: node scripts/verify_web_pages_site.mjs [--site-dir site] [--dist <dir>]');
      process.exit(0);
    } else {
      throw new Error(`Unknown argument: ${flag}`);
    }
  }
  return args;
}

function sha256(filePath) {
  return crypto.createHash('sha256').update(fs.readFileSync(filePath)).digest('hex');
}

function collectFiles(dir, out = []) {
  if (!fs.existsSync(dir)) return out;
  for (const entry of fs.readdirSync(dir, { withFileTypes: true })) {
    const full = path.join(dir, entry.name);
    if (entry.isDirectory()) {
      collectFiles(full, out);
    } else if (entry.isFile()) {
      out.push(full);
    }
  }
  return out;
}

function validateReleaseManifest(manifestPath, errors) {
  if (!fs.existsSync(manifestPath)) {
    errors.push(`Missing release manifest: ${manifestPath}`);
    return;
  }
  let data;
  try {
    data = JSON.parse(fs.readFileSync(manifestPath, 'utf8'));
  } catch (err) {
    errors.push(`Invalid JSON in ${manifestPath}: ${err.message}`);
    return;
  }

  if (data.schemaVersion !== 1) {
    errors.push(`Manifest schemaVersion must be 1, got ${JSON.stringify(data.schemaVersion)}`);
  }
  if (!data.release || typeof data.release.tagName !== 'string' || !/^v\d+\.\d+\.\d+/.test(data.release.tagName)) {
    errors.push(`Manifest release.tagName is invalid: ${JSON.stringify(data.release?.tagName)}`);
  }
  if (!data.release?.htmlUrl?.startsWith('https://github.com/')) {
    errors.push(`Manifest release.htmlUrl must be a GitHub HTTPS URL`);
  }
  if (!data.release?.releasesUrl?.startsWith('https://github.com/')) {
    errors.push(`Manifest release.releasesUrl must be a GitHub HTTPS URL`);
  }

  for (const platformKey of ['android', 'macos', 'ios']) {
    const entry = data.platforms?.[platformKey];
    if (!entry) {
      errors.push(`Manifest missing platforms.${platformKey}`);
      continue;
    }
    if (!entry.fileName || typeof entry.fileName !== 'string') {
      errors.push(`Manifest platforms.${platformKey}.fileName is missing`);
    }
    if (!entry.downloadUrl || !entry.downloadUrl.startsWith('https://github.com/')) {
      errors.push(`Manifest platforms.${platformKey}.downloadUrl must be a GitHub HTTPS URL`);
    }
    if (!Number.isFinite(entry.sizeBytes) || entry.sizeBytes <= 0) {
      errors.push(`Manifest platforms.${platformKey}.sizeBytes must be > 0`);
    }
    if (!entry.sizeLabel || typeof entry.sizeLabel !== 'string') {
      errors.push(`Manifest platforms.${platformKey}.sizeLabel is missing`);
    }
    if (entry.sha256 && !/^[0-9a-f]{64}$/.test(entry.sha256)) {
      errors.push(`Manifest platforms.${platformKey}.sha256 must be 64 lowercase hex chars`);
    }
  }

  for (const extraKey of ['gbridge', 'checksums']) {
    const entry = data.extras?.[extraKey];
    if (!entry) {
      errors.push(`Manifest missing extras.${extraKey}`);
      continue;
    }
    if (!entry.downloadUrl || !entry.downloadUrl.startsWith('https://github.com/')) {
      errors.push(`Manifest extras.${extraKey}.downloadUrl must be a GitHub HTTPS URL`);
    }
  }
}

function verifySiteDirectory(siteDir, errors) {
  const required = [
    'index.html',
    'styles.css',
    'app.js',
    'choreography.js',
    'scene3d.js',
    '404.html',
    'assets/grassbag-app-icon.svg',
    'assets/brand-mark.svg',
    'assets/app-icon-256.png',
    'assets/vendor/engine.bundle.js',
    'assets/renders/device-phone.webp',
    'assets/renders/device-laptop.webp',
    'assets/renders/studio-cyclorama.webp',
    'assets/renders/screen-phone-hero-home.webp',
    'assets/renders/screen-phone-connected.webp',
    'assets/renders/screen-phone-detached.webp',
    'assets/renders/screen-phone-home-empty.webp',
    'assets/renders/screen-phone-home.webp',
    'assets/renders/screen-laptop-workspace.webp',
    'assets/renders/screen-laptop-detached.webp',
    'data/latest-release.json',
  ];

  const forbiddenFiles = ['atmosphere.js', 'logo-morph.js'];
  for (const rel of forbiddenFiles) {
    if (fs.existsSync(path.join(siteDir, rel))) {
      errors.push(`Deprecated canvas effect script must be removed: site/${rel}`);
    }
  }

  for (const rel of required) {
    const abs = path.join(siteDir, rel);
    if (!fs.existsSync(abs)) {
      errors.push(`Missing required site file: ${rel}`);
    }
  }

  // Verify official icon fidelity against canonical app/assets/brand/
  const officialPairs = [
    ['app/assets/brand/grassbag_app_icon.svg', 'assets/grassbag-app-icon.svg'],
    ['app/assets/brand/grassbag_mark.svg', 'assets/brand-mark.svg'],
  ];
  for (const [canonicalRel, siteRel] of officialPairs) {
    const canonicalPath = path.join(ROOT_DIR, canonicalRel);
    const sitePath = path.join(siteDir, siteRel);
    if (fs.existsSync(canonicalPath) && fs.existsSync(sitePath)) {
      if (sha256(canonicalPath) !== sha256(sitePath)) {
        errors.push(`Icon drift detected: site/${siteRel} does not match canonical ${canonicalRel}`);
      }
    }
  }

  // Scan all text files for forbidden external blocking CDNs
  const textExts = new Set(['.html', '.css', '.js', '.svg']);
  for (const absFile of collectFiles(siteDir)) {
    const ext = path.extname(absFile).toLowerCase();
    if (!textExts.has(ext)) continue;
    const rel = path.relative(siteDir, absFile);
    const content = fs.readFileSync(absFile, 'utf8');

    for (const pattern of FORBIDDEN_CDN_PATTERNS) {
      if (pattern.test(content)) {
        errors.push(`Forbidden external CDN pattern (${pattern}) found in site/${rel}`);
      }
    }
    for (const pattern of EXTERNAL_BLOCKING_TAG_PATTERNS) {
      if (pattern.test(content)) {
        errors.push(`External blocking resource tag (${pattern}) found in site/${rel}`);
      }
    }
  }

  // Parse index.html links, anchors, and /app/ routes
  const indexPath = path.join(siteDir, 'index.html');
  if (fs.existsSync(indexPath)) {
    const html = fs.readFileSync(indexPath, 'utf8');

    const appLinks = html.match(/href\s*=\s*["']\.\/app\/["']/g) || [];
    if (appLinks.length < 3) {
      errors.push(
        `Expected at least 3 online-experience links to "./app/" (nav, hero, banner) in index.html, found ${appLinks.length}`
      );
    }

    // Collect all id="..." attributes
    const ids = new Set();
    for (const m of html.matchAll(/\bid\s*=\s*["']([^"']+)["']/g)) {
      ids.add(m[1]);
    }

    // Verify every internal #anchor and relative href/src/data-light/data-dark
    for (const m of html.matchAll(/\b(?:href|src|data-light|data-dark)\s*=\s*["']([^"']+)["']/g)) {
      const target = m[1].trim();
      if (!target || target.startsWith('https://') || target.startsWith('http://') || target.startsWith('mailto:')) {
        continue;
      }
      if (target.startsWith('#')) {
        const anchorId = target.slice(1);
        if (anchorId && !ids.has(anchorId)) {
          errors.push(`Broken internal anchor "#${anchorId}" in index.html`);
        }
        continue;
      }
      if (target === './app/' || target === './app') {
        continue;
      }
      if (target.startsWith('./')) {
        const resolved = path.join(siteDir, target.slice(2));
        if (!fs.existsSync(resolved)) {
          errors.push(`Broken relative asset reference "${target}" in index.html`);
        }
      }
    }
  }

  // Guard against third-party brand name-dropping or hype copy in user-visible text
  const htmlCopyTargets = ['index.html', '404.html'];
  for (const rel of htmlCopyTargets) {
    const abs = path.join(siteDir, rel);
    if (!fs.existsSync(abs)) continue;
    const rawHtml = fs.readFileSync(abs, 'utf8');
    const visibleText = extractVisibleTextFromHtml(rawHtml);
    const attrCopy = [...rawHtml.matchAll(/\b(?:alt|title|aria-label|content|placeholder)\s*=\s*["']([^"']+)["']/gi)]
      .filter((m) => !/apple-touch-icon|apple-mobile-web-app/i.test(m[0]))
      .map((m) => m[1])
      .join('\n');
    const combined = `${visibleText}\n${attrCopy}`;
    for (const { label, regex } of FORBIDDEN_BRAND_COPY_PATTERNS) {
      if (regex.test(combined)) {
        errors.push(`Forbidden brand/hype copy "${label}" found in visible text of site/${rel}`);
      }
    }
  }

  for (const jsRel of ['app.js', 'choreography.js', 'scene3d.js']) {
    const jsPath = path.join(siteDir, jsRel);
    if (fs.existsSync(jsPath)) {
      const jsLiterals = extractStringLiteralsFromJs(fs.readFileSync(jsPath, 'utf8'));
      for (const { label, regex } of FORBIDDEN_BRAND_COPY_PATTERNS) {
        if (regex.test(jsLiterals)) {
          errors.push(`Forbidden brand/hype copy "${label}" found in user-facing string of site/${jsRel}`);
        }
      }
    }
  }

  // Enforce pure light-mode-only showcase (no dark mode toggle or dark overrides)
  const stylesPath = path.join(siteDir, 'styles.css');
  if (fs.existsSync(stylesPath)) {
    const css = fs.readFileSync(stylesPath, 'utf8');
    if (/prefers-color-scheme\s*:\s*dark/i.test(css) || /data-theme\s*=\s*["']?dark/i.test(css)) {
      errors.push('Pure light mode violation: dark-mode CSS selector found in site/styles.css');
    }
  }
  if (fs.existsSync(indexPath)) {
    const rawHtml = fs.readFileSync(indexPath, 'utf8');
    if (/themeToggle|data-theme\s*=\s*["']dark["']/i.test(rawHtml)) {
      errors.push('Pure light mode violation: dark-mode toggle or attribute found in site/index.html');
    }
  }

  // Ensure deprecated site/assets/real/ directory contains 0 files
  const realAssetsDir = path.join(siteDir, 'assets', 'real');
  if (fs.existsSync(realAssetsDir)) {
    const realFiles = collectFiles(realAssetsDir);
    if (realFiles.length > 0) {
      errors.push(`Forbidden legacy screenshots found in site/assets/real/: ${realFiles.length} file(s)`);
    }
  }

  validateReleaseManifest(path.join(siteDir, 'data', 'latest-release.json'), errors);
}

function verifyDistDirectory(distDir, errors) {
  const requiredDist = [
    'index.html',
    'styles.css',
    'app.js',
    'choreography.js',
    'scene3d.js',
    'assets/vendor/engine.bundle.js',
    '404.html',
    '.nojekyll',
    'data/latest-release.json',
    'app/index.html',
    'app/404.html',
    'app/flutter_bootstrap.js',
  ];

  for (const rel of requiredDist) {
    const abs = path.join(distDir, rel);
    if (!fs.existsSync(abs)) {
      errors.push(`Assembled dist missing required file: ${rel}`);
    }
  }

  validateReleaseManifest(path.join(distDir, 'data', 'latest-release.json'), errors);

  const appIndexPath = path.join(distDir, 'app', 'index.html');
  if (fs.existsSync(appIndexPath)) {
    const appHtml = fs.readFileSync(appIndexPath, 'utf8');
    if (!/<base\s+href=["']\/grassbag\/app\/["']\s*\/?>/i.test(appHtml)) {
      errors.push(
        `dist/app/index.html must contain <base href="/grassbag/app/"> (build Flutter Web with --base-href /grassbag/app/)`
      );
    }
  }
}

function main() {
  const args = parseArgs(process.argv.slice(2));
  const errors = [];

  verifySiteDirectory(args.siteDir, errors);
  if (args.distDir) {
    verifyDistDirectory(args.distDir, errors);
  }

  if (errors.length > 0) {
    console.error('[verify-web-pages-site] FAILED:');
    for (const err of errors) {
      console.error(`  ✗ ${err}`);
    }
    process.exit(1);
  }

  console.log('[verify-web-pages-site] All showcase site checks passed:');
  console.log('  ✓ Zero gstatic.com / external blocking CDN references');
  console.log('  ✓ Official GrassBag app icon assets match app/assets/brand/* byte-for-byte');
  console.log('  ✓ All ./app/ online-experience links, internal anchors, and relative assets valid');
  console.log('  ✓ Zero forbidden brand name-dropping or hype copy in visible site text');
  console.log('  ✓ latest-release.json schema v1 & multi-platform download links valid');
  if (args.distDir) {
    console.log('  ✓ Dual-layer Pages bundle (root showcase + /app/ Flutter Web with base-href /grassbag/app/) valid');
  }
}

main();
