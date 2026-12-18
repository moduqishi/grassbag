/* ==========================================================================
   GrassBag Official Showcase Site (v4) Interactive Controller
   Zero external dependencies · 60fps GPU rAF · Dual-source Release Sync
   ========================================================================== */

(function () {
  'use strict';

  const THEME_STORAGE_KEY = 'grassbag-site-theme';
  const REPO_API_LATEST = 'https://api.github.com/repos/moduqishi/grassbag/releases/latest';
  const REDUCED_MOTION = window.matchMedia && window.matchMedia('(prefers-reduced-motion: reduce)').matches;

  /* ------------------------------------------------------------------------
     1. Theme Engine (Synced with all real PR #167 Dark/Light UI screenshots)
     ------------------------------------------------------------------------ */
  let miniappThemeOverride = null; // null = follow page theme, 'dark' | 'light' = manual preview flip

  function getTheme() {
    return document.documentElement.getAttribute('data-theme') === 'light' ? 'light' : 'dark';
  }

  function syncThemeScreens(theme) {
    document.querySelectorAll('img.theme-screen').forEach((img) => {
      const targetSrc = theme === 'light' ? img.dataset.light : img.dataset.dark;
      if (targetSrc && img.getAttribute('src') !== targetSrc) {
        img.setAttribute('src', targetSrc);
      }
    });
    syncMiniappScreens();
  }

  function syncMiniappScreens() {
    const activeTheme = miniappThemeOverride || getTheme();
    document.querySelectorAll('img.miniapp-screen').forEach((img) => {
      const targetSrc = activeTheme === 'light' ? img.dataset.light : img.dataset.dark;
      if (targetSrc && img.getAttribute('src') !== targetSrc) {
        img.setAttribute('src', targetSrc);
      }
    });
    const safeTop = document.getElementById('miniapp-safe-top');
    if (safeTop) {
      if (miniappThemeOverride) {
        safeTop.setAttribute('data-force-theme', miniappThemeOverride);
      } else {
        safeTop.removeAttribute('data-force-theme');
      }
    }
    const flipLabel = document.getElementById('miniapp-flip-label');
    if (flipLabel) {
      flipLabel.textContent = activeTheme === 'light' ? '切到深色真机' : '切到浅色真机';
    }
  }

  function applyTheme(theme, persist) {
    const normalized = theme === 'light' ? 'light' : 'dark';
    document.documentElement.setAttribute('data-theme', normalized);
    const meta = document.getElementById('theme-color-meta');
    if (meta) {
      meta.setAttribute('content', normalized === 'light' ? '#ffffff' : '#050507');
    }
    if (persist) {
      try {
        localStorage.setItem(THEME_STORAGE_KEY, normalized);
      } catch (_) {}
    }
    miniappThemeOverride = null;
    syncThemeScreens(normalized);
  }

  function initThemeToggle() {
    syncThemeScreens(getTheme());
    const toggleBtn = document.getElementById('theme-toggle');
    if (toggleBtn) {
      toggleBtn.addEventListener('click', () => {
        applyTheme(getTheme() === 'light' ? 'dark' : 'light', true);
      });
    }
    if (window.matchMedia) {
      const mq = window.matchMedia('(prefers-color-scheme: light)');
      mq.addEventListener?.('change', (ev) => {
        try {
          if (!localStorage.getItem(THEME_STORAGE_KEY)) {
            applyTheme(ev.matches ? 'light' : 'dark', false);
          }
        } catch (_) {}
      });
    }
  }

  /* ------------------------------------------------------------------------
     2. Hero 3D Formation: Pointer Parallax + Scroll Choreography + Focus Tabs
     ------------------------------------------------------------------------ */
  function initHeroFormation() {
    const formation = document.getElementById('hero-formation');
    const stageWrap = document.getElementById('hero-stage-wrap');
    if (!formation || !stageWrap) return;

    // Interactive focus pills (All / MacBook Pro / iPad Pro / iPhone 17 Pro)
    document.querySelectorAll('[data-focus-target]').forEach((btn) => {
      btn.addEventListener('click', () => {
        const target = btn.getAttribute('data-focus-target') || 'all';
        formation.setAttribute('data-focus', target);
        document.querySelectorAll('[data-focus-target]').forEach((b) => {
          const active = b === btn;
          b.classList.toggle('is-active', active);
          b.setAttribute('aria-selected', String(active));
        });
      });
    });

    // Clicking a device directly focuses it (or resets to all if already focused)
    formation.querySelectorAll('[data-hero-device]').forEach((dev) => {
      dev.addEventListener('click', () => {
        const key = dev.getAttribute('data-hero-device');
        const next = formation.getAttribute('data-focus') === key ? 'all' : key;
        const matchBtn = document.querySelector(`[data-focus-target="${next}"]`);
        if (matchBtn) matchBtn.click();
      });
    });

    if (REDUCED_MOTION) return;

    let targetRx = 0;
    let targetRy = 0;
    let curRx = 0;
    let curRy = 0;
    let targetSheen = -26;
    let curSheen = -26;
    let scrollProgress = 0;

    stageWrap.addEventListener('pointermove', (ev) => {
      if (window.innerWidth <= 860) return;
      const rect = stageWrap.getBoundingClientRect();
      const nx = (ev.clientX - rect.left) / rect.width - 0.5;
      const ny = (ev.clientY - rect.top) / rect.height - 0.5;
      targetRy = nx * 9;
      targetRx = -ny * 6;
      targetSheen = nx * 42;
    });

    stageWrap.addEventListener('pointerleave', () => {
      targetRx = 0;
      targetRy = 0;
      targetSheen = -26;
    });

    function updateScroll() {
      const maxScroll = Math.max(420, window.innerHeight * 0.72);
      scrollProgress = Math.max(0, Math.min(1, window.scrollY / maxScroll));
    }
    window.addEventListener('scroll', updateScroll, { passive: true });
    updateScroll();

    function tick() {
      curRx += (targetRx - curRx) * 0.12;
      curRy += (targetRy - curRy) * 0.12;
      curSheen += (targetSheen - curSheen) * 0.1;

      formation.style.setProperty('--rx', `${curRx.toFixed(2)}deg`);
      formation.style.setProperty('--ry', `${curRy.toFixed(2)}deg`);
      formation.style.setProperty('--scroll-p', scrollProgress.toFixed(3));
      formation.style.setProperty('--sheen-x', `${curSheen.toFixed(1)}%`);

      window.requestAnimationFrame(tick);
    }
    window.requestAnimationFrame(tick);
  }

  /* ------------------------------------------------------------------------
     3. Subtle 3D Tilt & Specular Sheen on Feature Showcase Hardware
     ------------------------------------------------------------------------ */
  function initHardwareTilt() {
    if (REDUCED_MOTION) return;
    document.querySelectorAll('.interactive-tilt').forEach((el) => {
      el.addEventListener('pointermove', (ev) => {
        if (window.innerWidth <= 860) return;
        const rect = el.getBoundingClientRect();
        const nx = (ev.clientX - rect.left) / rect.width - 0.5;
        const ny = (ev.clientY - rect.top) / rect.height - 0.5;
        el.style.transform = `perspective(1200px) rotateX(${(-ny * 5.5).toFixed(2)}deg) rotateY(${(nx * 6.5).toFixed(2)}deg)`;
        el.style.setProperty('--sheen-x', `${(nx * 46).toFixed(1)}%`);
      });
      el.addEventListener('pointerleave', () => {
        el.style.transform = '';
        el.style.setProperty('--sheen-x', '-26%');
      });
    });

    // Subtle magnetic CTA buttons
    document.querySelectorAll('.magnetic-btn').forEach((btn) => {
      btn.addEventListener('pointermove', (ev) => {
        if (window.innerWidth <= 860) return;
        const rect = btn.getBoundingClientRect();
        const dx = ((ev.clientX - rect.left) / rect.width - 0.5) * 8;
        const dy = ((ev.clientY - rect.top) / rect.height - 0.5) * 6;
        btn.style.transform = `translate3d(${dx.toFixed(1)}px, ${dy.toFixed(1)}px, 0)`;
      });
      btn.addEventListener('pointerleave', () => {
        btn.style.transform = '';
      });
    });
  }

  /* ------------------------------------------------------------------------
     4. Module 1: Dialogue Steer + Queue 1/3↔3/3 + Subagent Live Topology
     ------------------------------------------------------------------------ */
  function initOrchestrationModule() {
    const controls = document.getElementById('orch-controls');
    if (!controls) return;

    const huds = {
      steer: document.getElementById('hud-orch-steer'),
      queue: document.getElementById('hud-orch-queue'),
      subagent: document.getElementById('hud-orch-subagent'),
    };

    const queueItems = [
      '跑完 focus_weekly_test.dart 并确认 16/16 全绿',
      '给周报表格补齐导出 CSV 按钮与剪贴板复制提示',
      '把这套周报直接封装成独立可交互小程序并热启动预览',
    ];
    let queueIdx = 0;

    function renderQueue() {
      const counter = document.getElementById('queue-counter');
      const text = document.getElementById('queue-text');
      const fill = document.getElementById('queue-fill');
      if (counter) counter.textContent = `队列 ${queueIdx + 1} / ${queueItems.length}`;
      if (text) text.textContent = queueItems[queueIdx];
      if (fill) fill.style.width = `${(((queueIdx + 1) / queueItems.length) * 100).toFixed(1)}%`;
    }

    function setOrchMode(mode) {
      controls.querySelectorAll('[data-orch-mode]').forEach((btn) => {
        const active = btn.getAttribute('data-orch-mode') === mode;
        btn.classList.toggle('is-active', active);
        btn.setAttribute('aria-selected', String(active));
      });
      Object.entries(huds).forEach(([key, el]) => {
        if (el) el.classList.toggle('is-visible', key === mode);
      });
    }

    controls.querySelectorAll('[data-orch-mode]').forEach((btn) => {
      btn.addEventListener('click', () => {
        const mode = btn.getAttribute('data-orch-mode');
        if (mode === 'queue' && huds.queue?.classList.contains('is-visible')) {
          queueIdx = (queueIdx + 1) % queueItems.length;
          renderQueue();
        } else {
          setOrchMode(mode);
        }
      });
    });

    document.getElementById('queue-prev')?.addEventListener('click', (ev) => {
      ev.stopPropagation();
      queueIdx = (queueIdx - 1 + queueItems.length) % queueItems.length;
      renderQueue();
    });
    document.getElementById('queue-next')?.addEventListener('click', (ev) => {
      ev.stopPropagation();
      queueIdx = (queueIdx + 1) % queueItems.length;
      renderQueue();
    });

    renderQueue();
  }

  /* ------------------------------------------------------------------------
     5. Module 2: Pocket IDE on 3D iPad Pro (Diff / Regex Search / Terminal)
     ------------------------------------------------------------------------ */
  function initPocketIdeModule() {
    const tabs = document.getElementById('ide-tabs');
    if (!tabs) return;

    const screenDiff = document.getElementById('ide-screen-diff');
    const screenFiles = document.getElementById('ide-screen-files');

    const overlays = {
      diff: document.getElementById('ide-overlay-diff'),
      search: document.getElementById('ide-overlay-search'),
      terminal: document.getElementById('ide-overlay-terminal'),
    };
    const panels = {
      diff: document.getElementById('ide-panel-diff'),
      search: document.getElementById('ide-panel-search'),
      terminal: document.getElementById('ide-panel-terminal'),
    };

    function setIdeMode(mode) {
      tabs.querySelectorAll('[data-ide-mode]').forEach((btn) => {
        const active = btn.getAttribute('data-ide-mode') === mode;
        btn.classList.toggle('is-active', active);
        btn.setAttribute('aria-selected', String(active));
      });
      if (screenDiff && screenFiles) {
        const showDiff = mode === 'diff';
        screenDiff.classList.toggle('is-active', showDiff);
        screenFiles.classList.toggle('is-active', !showDiff);
      }
      Object.entries(overlays).forEach(([k, el]) => el && el.classList.toggle('is-visible', k === mode));
      Object.entries(panels).forEach(([k, el]) => el && el.classList.toggle('is-visible', k === mode));
    }

    tabs.querySelectorAll('[data-ide-mode]').forEach((btn) => {
      btn.addEventListener('click', () => setIdeMode(btn.getAttribute('data-ide-mode')));
    });

    // Interactive Diff file selector
    const diffFiles = [
      { path: 'app/lib/focus/weekly_report.dart', add: '+18', del: '-4' },
      { path: 'app/lib/ui/detail/workspace_search_pane.dart', add: '+42', del: '-0' },
    ];
    document.querySelectorAll('[data-diff-file]').forEach((btn) => {
      btn.addEventListener('click', () => {
        const item = diffFiles[Number(btn.getAttribute('data-diff-file'))] || diffFiles[0];
        document.querySelectorAll('[data-diff-file]').forEach((b) => b.classList.toggle('is-active', b === btn));
        const fEl = document.getElementById('ide-diff-active-file');
        const aEl = document.getElementById('ide-diff-add');
        const dEl = document.getElementById('ide-diff-del');
        if (fEl) fEl.textContent = item.path;
        if (aEl) aEl.textContent = item.add;
        if (dEl) dEl.textContent = item.del;
      });
    });

    // Interactive Regex Search presets
    const searchPresets = [
      {
        query: 'WeeklyFocusReport',
        meta: '18ms · 5 处命中',
        hits: [
          ['app/lib/focus/weekly_report.dart:39', 'final class <b>WeeklyFocusReport</b> {'],
          ['app/lib/focus/weekly_report.dart:45', 'int get totalMinutes =&gt; dailyMinutes.fold(0, (a, b) =&gt; a + b);'],
          ['app/test/focus_weekly_test.dart:14', 'const report = <b>WeeklyFocusReport</b>([90, 110, 85, 100, 95]);'],
        ],
      },
      {
        query: 'shouldEmit\\(',
        meta: '14ms · 3 处命中',
        hits: [
          ['app/lib/ui/detail/workspace_search_pane.dart:134', 'bool <b>shouldEmit(</b>int elapsedMs) =&gt; elapsedMs &gt;= windowMs;'],
          ['app/lib/ui/detail/workspace_search_pane.dart:218', 'if (!throttle.<b>shouldEmit(</b>dt)) return;'],
          ['app/test/workspace_search_test.dart:42', 'expect(throttle.<b>shouldEmit(</b>120), isTrue);'],
        ],
      },
      {
        query: 'completionRate',
        meta: '11ms · 4 处命中',
        hits: [
          ['app/lib/focus/weekly_report.dart:46', 'double get <b>completionRate</b> =&gt; (totalMinutes / goal).clamp(0.0, 1.0);'],
          ['app/lib/focus/weekly_report_card.dart:88', 'final pct = (report.<b>completionRate</b> * 100).round();'],
          ['app/test/focus_weekly_test.dart:29', 'expect(report.<b>completionRate</b>, closeTo(0.90, 0.001));'],
        ],
      },
    ];
    document.querySelectorAll('[data-search-preset]').forEach((btn) => {
      btn.addEventListener('click', () => {
        const preset = searchPresets[Number(btn.getAttribute('data-search-preset'))] || searchPresets[0];
        document.querySelectorAll('[data-search-preset]').forEach((b) => b.classList.toggle('is-active', b === btn));
        const qEl = document.getElementById('ide-search-query');
        const mEl = document.getElementById('ide-search-meta');
        const rEl = document.getElementById('ide-search-results');
        if (qEl) qEl.textContent = preset.query;
        if (mEl) mEl.textContent = preset.meta;
        if (rEl) {
          rEl.innerHTML = preset.hits
            .map(([p, code]) => `<div class="ide-hit"><span class="ide-hit-path">${p}</span><code>${code}</code></div>`)
            .join('');
        }
      });
    });

    // Interactive Terminal quick command runner
    const termCmds = [
      {
        status: '✓ 退出码 0',
        out: '$ flutter test test/focus_weekly_test.dart\n00:02 +16: All tests passed!\n✓ 16/16 用例全部通过 · 耗时 2.1s',
      },
      {
        status: '✓ 2 files changed',
        out: '$ git diff --stat HEAD\n app/lib/focus/weekly_report.dart             | 22 ++++++++++++------\n app/lib/ui/detail/workspace_search_pane.dart | 42 ++++++++++++++++++++\n 2 files changed, 60 insertions(+), 4 deletions(-)',
      },
      {
        status: '✓ 在线 · 12ms',
        out: '$ dsh status --json\n{"host":"Mac Studio","bridge":"0.2.11","stream":"connected","workspaces":2,"activeSessions":3}',
      },
    ];
    document.querySelectorAll('[data-term-cmd]').forEach((btn) => {
      btn.addEventListener('click', () => {
        const item = termCmds[Number(btn.getAttribute('data-term-cmd'))] || termCmds[0];
        document.querySelectorAll('[data-term-cmd]').forEach((b) => b.classList.toggle('is-active', b === btn));
        const st = document.getElementById('ide-term-status');
        const out = document.getElementById('ide-term-output');
        if (st) st.textContent = item.status;
        if (out) out.textContent = item.out;
      });
    });
  }

  /* ------------------------------------------------------------------------
     6. Module 3: AI 3-Step Mini-App Studio (Steps + Accent Swatches + Flip)
     ------------------------------------------------------------------------ */
  function initMiniappsModule() {
    const stepsWrap = document.getElementById('miniapp-steps');
    const pedestal = document.getElementById('miniapp-pedestal');
    if (!stepsWrap || !pedestal) return;

    const screens = {
      studio: document.getElementById('miniapp-img-studio'),
      builder: document.getElementById('miniapp-img-builder'),
      runtime: document.getElementById('miniapp-img-runtime'),
    };
    const safeTop = document.getElementById('miniapp-safe-top');

    stepsWrap.querySelectorAll('[data-miniapp-step]').forEach((btn) => {
      btn.addEventListener('click', () => {
        const step = btn.getAttribute('data-miniapp-step');
        stepsWrap.querySelectorAll('[data-miniapp-step]').forEach((b) => {
          const active = b === btn;
          b.classList.toggle('is-active', active);
          b.setAttribute('aria-selected', String(active));
        });
        Object.entries(screens).forEach(([k, img]) => {
          if (img) img.classList.toggle('is-active', k === step);
        });
        if (safeTop) {
          safeTop.setAttribute('data-screen-tone', step === 'runtime' ? 'runtime' : 'studio');
        }
      });
    });

    // 5 Accent color swatches
    const swatches = document.getElementById('miniapp-swatches');
    swatches?.querySelectorAll('[data-accent]').forEach((sw) => {
      sw.addEventListener('click', () => {
        const color = sw.getAttribute('data-accent') || '#3B82F6';
        swatches.querySelectorAll('[data-accent]').forEach((s) => s.classList.toggle('is-active', s === sw));
        pedestal.style.setProperty('--mini-accent', color);
        pedestal.classList.add('has-accent-pulse');
        window.clearTimeout(pedestal._pulseTimer);
        pedestal._pulseTimer = window.setTimeout(() => pedestal.classList.remove('has-accent-pulse'), 900);
      });
    });

    // Standalone Light/Dark Phone Preview Flip
    document.getElementById('miniapp-flip-theme')?.addEventListener('click', () => {
      const current = miniappThemeOverride || getTheme();
      miniappThemeOverride = current === 'light' ? 'dark' : 'light';
      syncMiniappScreens();
    });
  }

  /* ------------------------------------------------------------------------
     7. Module 4: Android Cross-App AI Phone Control
     ------------------------------------------------------------------------ */
  function initAndroidControlModule() {
    const controls = document.getElementById('android-controls');
    if (!controls) return;

    const imgGlow = document.getElementById('android-img-glow');
    const imgKbd = document.getElementById('android-img-keyboard');
    const siriGlow = document.getElementById('siri-edge-glow');
    const stepsSheet = document.getElementById('android-steps-sheet');
    const kbdHint = document.getElementById('android-kbd-hint');

    function setAndroidMode(mode) {
      controls.querySelectorAll('[data-android-mode]').forEach((btn) => {
        const active = btn.getAttribute('data-android-mode') === mode;
        btn.classList.toggle('is-active', active);
        btn.setAttribute('aria-selected', String(active));
      });
      const isKbd = mode === 'keyboard';
      imgGlow?.classList.toggle('is-active', !isKbd);
      imgKbd?.classList.toggle('is-active', isKbd);
      siriGlow?.classList.toggle('is-active', mode === 'glow' || mode === 'steps');
      stepsSheet?.classList.toggle('is-visible', mode === 'steps');
      kbdHint?.classList.toggle('is-visible', isKbd);
    }

    controls.querySelectorAll('[data-android-mode]').forEach((btn) => {
      btn.addEventListener('click', () => setAndroidMode(btn.getAttribute('data-android-mode')));
    });
  }

  /* ------------------------------------------------------------------------
     8. Module 5: Local Container <-> Remote Host Topology Switcher
     ------------------------------------------------------------------------ */
  function initRuntimeTopology() {
    const tabs = document.getElementById('runtime-tabs');
    const stage = document.getElementById('topology-stage');
    if (!tabs || !stage) return;

    const views = {
      local: document.getElementById('topo-local'),
      remote: document.getElementById('topo-remote'),
    };

    tabs.querySelectorAll('[data-runtime-mode]').forEach((btn) => {
      btn.addEventListener('click', () => {
        const mode = btn.getAttribute('data-runtime-mode') || 'local';
        stage.setAttribute('data-runtime', mode);
        tabs.querySelectorAll('[data-runtime-mode]').forEach((b) => {
          const active = b === btn;
          b.classList.toggle('is-active', active);
          b.setAttribute('aria-selected', String(active));
        });
        Object.entries(views).forEach(([k, el]) => el && el.classList.toggle('is-active', k === mode));
      });
    });
  }

  /* ------------------------------------------------------------------------
     9. Dual-Source GitHub Release Sync + OS Auto-Detection + Copy Command
     ------------------------------------------------------------------------ */
  function detectVisitorPlatform() {
    const ua = navigator.userAgent || '';
    if (/Android/i.test(ua)) return 'android';
    if (/iPhone|iPad|iPod/i.test(ua) || (navigator.platform === 'MacIntel' && navigator.maxTouchPoints > 1)) return 'ios';
    if (/Mac/i.test(ua)) return 'macos';
    return 'android';
  }

  function formatBytes(bytes) {
    if (!Number.isFinite(bytes) || bytes <= 0) return '—';
    const mb = bytes / (1024 * 1024);
    if (mb >= 1) return `${mb.toFixed(1)} MB`;
    return `${Math.max(1, Math.round(bytes / 1024))} KB`;
  }

  function applyManifest(manifest) {
    if (!manifest || !manifest.release) return;
    const tag = manifest.release.tagName || 'v2.2.2';
    const heroVer = document.getElementById('hero-version-text');
    const footerVer = document.getElementById('footer-version');
    const summary = document.getElementById('release-summary');
    if (heroVer) heroVer.textContent = `GrassBag ${tag}`;
    if (footerVer) footerVer.textContent = tag;
    if (summary) summary.textContent = `GrassBag ${tag} · 全平台原生开源 · 自动同步最新 GitHub Release`;

    const visitorOS = detectVisitorPlatform();
    const heroBtn = document.getElementById('hero-download-btn');
    const heroLbl = document.getElementById('hero-download-label');
    const osLabels = {
      android: `下载 Android 版 · ${tag}`,
      macos: `下载 macOS 版 · ${tag}`,
      ios: `下载 iOS / iPadOS 版 · ${tag}`,
    };
    if (heroLbl) heroLbl.textContent = osLabels[visitorOS] || `下载最新版 · ${tag}`;

    for (const key of ['android', 'macos', 'ios']) {
      const info = manifest.platforms?.[key];
      const card = document.querySelector(`.dl-card[data-platform="${key}"]`);
      const recTag = card?.querySelector('.dl-rec-tag');
      const isRec = key === visitorOS;
      card?.classList.toggle('is-recommended', isRec);
      if (recTag) recTag.hidden = !isRec;

      if (info) {
        const fileEl = document.getElementById(`dl-file-${key}`);
        const sizeEl = document.getElementById(`dl-size-${key}`);
        const linkEl = document.getElementById(`dl-link-${key}`);
        if (fileEl && info.fileName) fileEl.textContent = info.fileName;
        if (sizeEl && info.sizeLabel) sizeEl.textContent = info.sizeLabel;
        if (linkEl && info.downloadUrl) linkEl.setAttribute('href', info.downloadUrl);
        if (isRec && heroBtn && info.downloadUrl) {
          heroBtn.setAttribute('href', '#download');
        }
      }
    }

    const gbridgeLink = document.getElementById('dl-link-gbridge');
    const checksumsLink = document.getElementById('dl-link-checksums');
    const releasesLink = document.getElementById('dl-link-releases');
    if (gbridgeLink && manifest.extras?.gbridge?.downloadUrl) {
      gbridgeLink.setAttribute('href', manifest.extras.gbridge.downloadUrl);
    }
    if (checksumsLink && manifest.extras?.checksums?.downloadUrl) {
      checksumsLink.setAttribute('href', manifest.extras.checksums.downloadUrl);
    }
    if (releasesLink && manifest.release.releasesUrl) {
      releasesLink.setAttribute('href', manifest.release.releasesUrl);
    }
  }

  function convertGitHubReleaseToManifest(raw) {
    if (!raw || typeof raw.tag_name !== 'string' || !Array.isArray(raw.assets)) return null;
    const findAsset = (re) => raw.assets.find((a) => typeof a?.name === 'string' && re.test(a.name));
    const apk = findAsset(/\.apk$/i);
    const mac = findAsset(/macos.*\.zip$/i);
    const ipa = findAsset(/\.ipa$/i);
    const gbridge = findAsset(/dsh-gbridge\.tgz$/i);
    const sums = findAsset(/SHA256SUMS/i);
    if (!apk && !mac && !ipa) return null;

    const toPlatform = (asset) =>
      asset
        ? {
            fileName: asset.name,
            downloadUrl: asset.browser_download_url,
            sizeBytes: asset.size,
            sizeLabel: formatBytes(asset.size),
          }
        : null;

    return {
      schemaVersion: 1,
      release: {
        tagName: raw.tag_name,
        htmlUrl: raw.html_url,
        releasesUrl: 'https://github.com/moduqishi/grassbag/releases',
      },
      platforms: {
        android: toPlatform(apk),
        macos: toPlatform(mac),
        ios: toPlatform(ipa),
      },
      extras: {
        gbridge: toPlatform(gbridge),
        checksums: toPlatform(sums),
      },
    };
  }

  async function initReleaseSync() {
    let baseManifest = null;
    try {
      const resp = await fetch('./data/latest-release.json', { cache: 'no-cache' });
      if (resp.ok) {
        baseManifest = await resp.json();
        applyManifest(baseManifest);
      }
    } catch (_) {}

    // Silent background live refresh from GitHub Releases API (never errors or blanks UI on rate limit)
    try {
      const controller = new AbortController();
      const timer = window.setTimeout(() => controller.abort(), 4500);
      const liveResp = await fetch(REPO_API_LATEST, {
        headers: { Accept: 'application/vnd.github+json' },
        signal: controller.signal,
      });
      window.clearTimeout(timer);
      if (liveResp.ok) {
        const raw = await liveResp.json();
        const liveManifest = convertGitHubReleaseToManifest(raw);
        if (liveManifest && liveManifest.release.tagName !== baseManifest?.release?.tagName) {
          applyManifest(liveManifest);
        }
      }
    } catch (_) {}

    // Copy dsh-gbridge command button
    const copyBtn = document.getElementById('copy-gbridge-cmd');
    copyBtn?.addEventListener('click', async () => {
      try {
        await navigator.clipboard.writeText('npm i -g dsh-gbridge');
        copyBtn.textContent = '已复制 ✓';
        window.setTimeout(() => {
          copyBtn.textContent = '复制命令';
        }, 1800);
      } catch (_) {
        copyBtn.textContent = 'npm i -g dsh-gbridge';
      }
    });
  }

  /* ------------------------------------------------------------------------
     Boot
     ------------------------------------------------------------------------ */
  document.addEventListener('DOMContentLoaded', () => {
    initThemeToggle();
    initHeroFormation();
    initHardwareTilt();
    initOrchestrationModule();
    initPocketIdeModule();
    initMiniappsModule();
    initAndroidControlModule();
    initRuntimeTopology();
    initReleaseSync();
  });
})();
