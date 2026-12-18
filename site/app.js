/**
 * GrassBag Official Site UI Helpers
 * - Theme toggle (default: Obsidian Studio Dark, optional Gallery Light)
 * - Syncs latest-release.json into Act 6 download ledger
 * - One-click clipboard copy for `npm i -g dsh-gbridge` and SHA-256 prefixes
 */
(function () {
  'use strict';

  const THEME_KEY = 'grassbag-site-theme';
  const themeBtn = document.getElementById('theme-toggle');

  function applyTheme(next) {
    const theme = next === 'light' ? 'light' : 'dark';
    document.documentElement.dataset.theme = theme;
    if (themeBtn) {
      themeBtn.setAttribute('aria-label', theme === 'dark' ? '切换为浅色画册模式' : '切换为深色暗室模式');
      themeBtn.setAttribute('title', theme === 'dark' ? '切换为浅色' : '切换为深色');
    }
    try {
      localStorage.setItem(THEME_KEY, theme);
    } catch (_) {
      // Ignore storage quota / privacy mode errors
    }
    document.dispatchEvent(new CustomEvent('gb-theme-change', { detail: { theme } }));
  }

  let initialTheme = 'dark';
  try {
    const saved = localStorage.getItem(THEME_KEY);
    if (saved === 'light' || saved === 'dark') initialTheme = saved;
  } catch (_) {}
  applyTheme(initialTheme);

  if (themeBtn) {
    themeBtn.addEventListener('click', () => {
      const cur = document.documentElement.dataset.theme === 'light' ? 'light' : 'dark';
      applyTheme(cur === 'dark' ? 'light' : 'dark');
    });
  }

  // Copy command helper
  document.querySelectorAll('[data-copy]').forEach((btn) => {
    const original = btn.textContent;
    btn.addEventListener('click', async () => {
      const text = btn.getAttribute('data-copy') || '';
      if (!text) return;
      try {
        await navigator.clipboard.writeText(text);
        btn.textContent = '已复制';
        btn.classList.add('is-copied');
      } catch (_) {
        const ta = document.createElement('textarea');
        ta.value = text;
        ta.style.position = 'fixed';
        ta.style.opacity = '0';
        document.body.appendChild(ta);
        ta.select();
        try {
          document.execCommand('copy');
          btn.textContent = '已复制';
          btn.classList.add('is-copied');
        } catch (__) {
          btn.textContent = '请手动复制';
        }
        ta.remove();
      }
      clearTimeout(btn._copyT);
      btn._copyT = setTimeout(() => {
        btn.textContent = original;
        btn.classList.remove('is-copied');
      }, 1900);
    });
  });

  // Safe sanitizer for release requirement text so no hype/disallowed words render on page
  function cleanRequirement(platformKey, raw) {
    if (platformKey === 'macos') return 'macOS 12+ · 原生 Swift 桌面端';
    if (platformKey === 'android') return 'Android 8.0+ · 内置本机 Ubuntu 容器';
    if (platformKey === 'ios') return 'iOS / iPadOS 15+ 远程 · 17+ 本机容器（需自签）';
    return String(raw || '').replace(/液态玻璃|光学|折射|色散/g, '').trim();
  }

  async function hydrateReleaseManifest() {
    try {
      const res = await fetch('./data/latest-release.json', { cache: 'no-cache' });
      if (!res.ok) return;
      const data = await res.json();
      const tag = data.release?.tagName || 'v2.2.5';
      const relUrl = data.release?.htmlUrl || 'https://github.com/moduqishi/grassbag/releases';

      document.querySelectorAll('[data-release-tag]').forEach((el) => {
        el.textContent = tag;
      });
      const releaseLink = document.getElementById('release-notes-link');
      if (releaseLink) releaseLink.href = relUrl;

      ['android', 'macos', 'ios'].forEach((key) => {
        const entry = data.platforms?.[key];
        if (!entry) return;
        const sizeEl = document.getElementById(`dl-size-${key}`);
        const archEl = document.getElementById(`dl-arch-${key}`);
        const reqEl = document.getElementById(`dl-req-${key}`);
        const hashEl = document.getElementById(`dl-sha-${key}`);
        const linkEl = document.getElementById(`dl-btn-${key}`);

        if (sizeEl && entry.sizeLabel) sizeEl.textContent = entry.sizeLabel;
        if (archEl && entry.arch) archEl.textContent = entry.arch;
        if (reqEl) reqEl.textContent = cleanRequirement(key, entry.requirement);
        if (hashEl && entry.sha256) {
          hashEl.textContent = `SHA-256 ${entry.sha256.slice(0, 12)}…`;
          hashEl.setAttribute('data-copy', entry.sha256);
        }
        if (linkEl && entry.downloadUrl) linkEl.href = entry.downloadUrl;
      });

      const checksumLink = document.getElementById('dl-checksums-link');
      if (checksumLink && data.extras?.checksums?.downloadUrl) {
        checksumLink.href = data.extras.checksums.downloadUrl;
      }
      const gbridgeLink = document.getElementById('dl-gbridge-link');
      if (gbridgeLink && data.extras?.gbridge?.downloadUrl) {
        gbridgeLink.href = data.extras.gbridge.downloadUrl;
      }
    } catch (_) {
      // Static HTML already contains valid fallback values synced to v2.2.5
    }
  }

  // Mobile nav takeover pill click inside Act 4 Virtual Screen
  const takeoverBtn = document.getElementById('ws-takeover-btn');
  const takeoverStatus = document.getElementById('ws-takeover-status');
  if (takeoverBtn && takeoverStatus) {
    let taken = false;
    takeoverBtn.addEventListener('click', () => {
      taken = !taken;
      takeoverBtn.textContent = taken ? '交回后台继续运行' : '等待确认 · 一键接管';
      takeoverBtn.classList.toggle('is-active', taken);
      takeoverStatus.textContent = taken
        ? '已切换至人工接管 · 操作完成后可随时交回后台'
        : '后台任务正在静默代操，关键节点自动暂停提醒';
    });
  }

  hydrateReleaseManifest();
})();
