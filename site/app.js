(function () {
  'use strict';

  var STORAGE_THEME_KEY = 'grassbag-site-theme';
  var REDUCED_MOTION = window.matchMedia && window.matchMedia('(prefers-reduced-motion: reduce)').matches;

  /* ========================================================================
   * 1. Theme System (Warm Alabaster Light default / Pure Neutral Obsidian Dark)
   * ======================================================================== */

  var themeMeta = document.querySelector('meta[name="theme-color"]');
  var themeToggleBtn = document.getElementById('themeToggle');
  var themeAwareImages = Array.prototype.slice.call(
    document.querySelectorAll('img[data-light][data-dark]')
  );

  function getTheme() {
    return document.documentElement.getAttribute('data-theme') === 'dark' ? 'dark' : 'light';
  }

  function syncThemeMedia(theme) {
    for (var i = 0; i < themeAwareImages.length; i += 1) {
      var img = themeAwareImages[i];
      var nextSrc = theme === 'dark' ? img.getAttribute('data-dark') : img.getAttribute('data-light');
      if (nextSrc && img.getAttribute('src') !== nextSrc) {
        img.setAttribute('src', nextSrc);
      }
    }
    if (themeMeta) {
      themeMeta.setAttribute('content', theme === 'dark' ? '#0B0B0B' : '#F7F6F3');
    }
  }

  function applyTheme(theme, persist) {
    var normalized = theme === 'dark' ? 'dark' : 'light';
    document.documentElement.setAttribute('data-theme', normalized);
    syncThemeMedia(normalized);
    if (persist) {
      try {
        localStorage.setItem(STORAGE_THEME_KEY, normalized);
      } catch (_) {}
    }
  }

  applyTheme(getTheme(), false);

  if (themeToggleBtn) {
    themeToggleBtn.addEventListener('click', function () {
      var next = getTheme() === 'dark' ? 'light' : 'dark';
      applyTheme(next, true);
    });
  }

  /* ========================================================================
   * 2. Hero Real Pad v4 Switcher & Damped Scroll Depth Parallax
   * ======================================================================== */

  var HERO_CAPTIONS = {
    workspace: '全高贴边双栏工作台 · 平板与桌面端原生界面',
    settings: '外观与主题设置分栏 · 实时光学折射与色散调节',
  };

  var heroTabs = Array.prototype.slice.call(document.querySelectorAll('[data-hero-view]'));
  var heroImgWorkspace = document.getElementById('heroImgWorkspace');
  var heroImgSettings = document.getElementById('heroImgSettings');
  var heroStageCaption = document.getElementById('heroStageCaption');

  function setHeroView(view) {
    var isSettings = view === 'settings';
    for (var i = 0; i < heroTabs.length; i += 1) {
      var btn = heroTabs[i];
      var active = btn.getAttribute('data-hero-view') === view;
      btn.classList.toggle('is-active', active);
      btn.setAttribute('aria-selected', active ? 'true' : 'false');
    }
    if (heroImgWorkspace) heroImgWorkspace.classList.toggle('is-active', !isSettings);
    if (heroImgSettings) heroImgSettings.classList.toggle('is-active', isSettings);
    if (heroStageCaption) {
      heroStageCaption.textContent = HERO_CAPTIONS[isSettings ? 'settings' : 'workspace'];
    }
  }

  for (var h = 0; h < heroTabs.length; h += 1) {
    heroTabs[h].addEventListener('click', function () {
      setHeroView(this.getAttribute('data-hero-view'));
    });
  }

  // Smooth rAF-damped scroll depth parallax on Hero showcase stage
  var heroStage = document.getElementById('heroStage');
  var heroParallaxFrame = document.getElementById('heroParallaxFrame');

  if (!REDUCED_MOTION && heroStage && heroParallaxFrame) {
    var currentProgress = 0;
    var targetProgress = 0;
    var rafId = 0;

    function computeTarget() {
      var rect = heroStage.getBoundingClientRect();
      var vh = window.innerHeight || 900;
      var raw = (vh * 0.72 - rect.top) / (vh * 0.95);
      targetProgress = Math.max(0, Math.min(1, raw));
    }

    function tickParallax() {
      var delta = targetProgress - currentProgress;
      currentProgress += delta * 0.12;
      if (Math.abs(delta) < 0.001) {
        currentProgress = targetProgress;
        rafId = 0;
      } else {
        rafId = window.requestAnimationFrame(tickParallax);
      }
      var scale = 0.985 + currentProgress * 0.015;
      var ty = (1 - currentProgress) * 14;
      heroParallaxFrame.style.transform = 'translate3d(0,' + ty.toFixed(2) + 'px,0) scale(' + scale.toFixed(4) + ')';
    }

    function onScrollParallax() {
      computeTarget();
      if (!rafId) {
        rafId = window.requestAnimationFrame(tickParallax);
      }
    }

    computeTarget();
    currentProgress = targetProgress;
    tickParallax();
    window.addEventListener('scroll', onScrollParallax, { passive: true });
    window.addEventListener('resize', onScrollParallax, { passive: true });
  }

  /* ========================================================================
   * 3. Section 2: Miniapp Engine Interactive Gallery
   * ======================================================================== */

  var MINIAPP_CAPTIONS = {
    glass: '实拍自一加 Ace 3 Pro · Impeller Vulkan 硬件曲边折射渲染',
    presets: '实拍自一加 Ace 3 Pro · 液态玻璃 / 杂志暖纸 / 极简平面材质与折射特写',
    workflow: '实拍自一加 Ace 3 Pro · 同一份声明式小程序代码自动适配浅色与深色双态',
  };

  var miniappTabs = Array.prototype.slice.call(document.querySelectorAll('[data-miniapp-tab]'));
  var miniappPanels = Array.prototype.slice.call(document.querySelectorAll('[data-miniapp-panel]'));
  var miniappCaption = document.getElementById('miniappCaption');

  function setMiniappTab(key) {
    for (var i = 0; i < miniappTabs.length; i += 1) {
      var btn = miniappTabs[i];
      var active = btn.getAttribute('data-miniapp-tab') === key;
      btn.classList.toggle('is-active', active);
      btn.setAttribute('aria-selected', active ? 'true' : 'false');
    }
    for (var j = 0; j < miniappPanels.length; j += 1) {
      var panel = miniappPanels[j];
      panel.classList.toggle('is-active', panel.getAttribute('data-miniapp-panel') === key);
    }
    if (miniappCaption && MINIAPP_CAPTIONS[key]) {
      miniappCaption.textContent = MINIAPP_CAPTIONS[key];
    }
  }

  for (var m = 0; m < miniappTabs.length; m += 1) {
    miniappTabs[m].addEventListener('click', function () {
      setMiniappTab(this.getAttribute('data-miniapp-tab'));
    });
  }

  /* ========================================================================
   * 4. Section 3: Cross-App Control & Virtual Display Theater
   * ======================================================================== */

  var CONTROL_SCENES = [
    {
      key: 'pip',
      index: '01 / 04',
      title: '后台独立虚拟屏，不挡前台屏幕',
      desc1: 'AI 在系统级虚拟显示层中执行目标应用操作，并以同心圆角硬件模糊画中画悬浮在屏幕一角，全程不抢占前台应用焦点。',
      desc2: '你可以照常处理消息、浏览资料或切换设置，实时观察任务进度，需要时轻点即可展开查看或随时暂停。',
      spec1Key: '运行隔离',
      spec1Val: '独立虚拟显示层，前台交互零打断',
      spec2Key: '界面形态',
      spec2Val: '34dp 同心圆角画中画 · 实时硬件模糊',
    },
    {
      key: 'virtual-takeover',
      index: '02 / 04',
      title: '遇到验证码自动暂停，放大直触接管',
      desc1: '当虚拟屏内触发滑块拼图或安全验证时，系统自动挂起自动点击与截屏，并展开可直触的虚拟屏窗口等待你处理。',
      desc2: '在窗口内直接滑动完成验证后，轻点「我已完成，交还 AI 继续」，任务即从断点无缝续跑。',
      spec1Key: '安全护栏',
      spec1Val: '识别验证与支付风险后自动挂起触控',
      spec2Key: '接管交还',
      spec2Val: '可附言补充上下文，一键交还自动执行',
    },
    {
      key: 'takeover',
      index: '03 / 04',
      title: '每一步清晰可查，随时暂停或终止',
      desc1: '展开悬浮控制面板即可查看完整步骤时间线、单步耗时与当前状态。每一步执行透明可控，不黑盒运行。',
      desc2: '你可以随时选择收起继续自由操作手机、输入一句话纠偏下一步，或立即终止当前任务。',
      spec1Key: '可观测性',
      spec1Val: '实时步骤时间线与分步耗时记录',
      spec2Key: '控制权限',
      spec2Val: '单手随时暂停、插话修正或彻底停止',
    },
    {
      key: 'keyboard',
      index: '04 / 04',
      title: '贴键盘 50dp 玻璃条，零遮挡轻声插话',
      desc1: '想在执行中途更改筛选条件或补充要求时，无需中断任务或切回主应用。',
      desc2: '精巧的 50dp 硬件模糊输入条精准悬停在系统软键盘上方，发出一句话即可实时引导 AI 调整后续步骤。',
      spec1Key: '输入体验',
      spec1Val: '贴合软键盘上方，不叠加全屏暗幕',
      spec2Key: '实时纠偏',
      spec2Val: '补充意图即时注入执行上下文',
    },
  ];

  var controlTabs = Array.prototype.slice.call(document.querySelectorAll('[data-control-tab]'));
  var controlPanels = Array.prototype.slice.call(document.querySelectorAll('[data-control-panel]'));
  var controlPrevBtn = document.getElementById('controlPrev');
  var controlNextBtn = document.getElementById('controlNext');
  var controlIndexEl = document.getElementById('controlIndex');
  var controlTitleEl = document.getElementById('controlTitle');
  var controlDesc1El = document.getElementById('controlDesc1');
  var controlDesc2El = document.getElementById('controlDesc2');
  var controlSpec1KeyEl = document.getElementById('controlSpec1Key');
  var controlSpec1ValEl = document.getElementById('controlSpec1Val');
  var controlSpec2KeyEl = document.getElementById('controlSpec2Key');
  var controlSpec2ValEl = document.getElementById('controlSpec2Val');
  var currentControlIdx = 0;

  function setControlScene(idx) {
    var total = CONTROL_SCENES.length;
    currentControlIdx = ((idx % total) + total) % total;
    var scene = CONTROL_SCENES[currentControlIdx];

    for (var i = 0; i < controlTabs.length; i += 1) {
      var btn = controlTabs[i];
      var active = btn.getAttribute('data-control-tab') === scene.key;
      btn.classList.toggle('is-active', active);
      btn.setAttribute('aria-selected', active ? 'true' : 'false');
    }
    for (var j = 0; j < controlPanels.length; j += 1) {
      var panel = controlPanels[j];
      panel.classList.toggle('is-active', panel.getAttribute('data-control-panel') === scene.key);
    }

    if (controlIndexEl) controlIndexEl.textContent = scene.index;
    if (controlTitleEl) controlTitleEl.textContent = scene.title;
    if (controlDesc1El) controlDesc1El.textContent = scene.desc1;
    if (controlDesc2El) controlDesc2El.textContent = scene.desc2;
    if (controlSpec1KeyEl) controlSpec1KeyEl.textContent = scene.spec1Key;
    if (controlSpec1ValEl) controlSpec1ValEl.textContent = scene.spec1Val;
    if (controlSpec2KeyEl) controlSpec2KeyEl.textContent = scene.spec2Key;
    if (controlSpec2ValEl) controlSpec2ValEl.textContent = scene.spec2Val;
  }

  for (var c = 0; c < controlTabs.length; c += 1) {
    (function (index) {
      controlTabs[index].addEventListener('click', function () {
        setControlScene(index);
      });
    })(c);
  }

  if (controlPrevBtn) {
    controlPrevBtn.addEventListener('click', function () {
      setControlScene(currentControlIdx - 1);
    });
  }

  if (controlNextBtn) {
    controlNextBtn.addEventListener('click', function () {
      setControlScene(currentControlIdx + 1);
    });
  }

  /* ========================================================================
   * 5. Platform Detection & Live Release Manifest Binding
   * ======================================================================== */

  function detectPlatform() {
    var ua = (navigator.userAgent || '').toLowerCase();
    var platform = (navigator.platform || '').toLowerCase();
    if (/android/.test(ua)) return 'android';
    if (/iphone|ipad|ipod/.test(ua) || (platform === 'macintel' && navigator.maxTouchPoints > 1)) {
      return 'ios';
    }
    if (/mac/.test(ua) || /mac/.test(platform)) return 'macos';
    return 'macos';
  }

  var detectedPlatform = detectPlatform();
  var PLATFORM_LABELS = {
    macos: '下载 macOS 版',
    ios: '下载 iOS / iPadOS 版',
    android: '下载 Android 版',
  };

  function highlightCurrentPlatform(platformKey, manifest) {
    var heroBtn = document.getElementById('heroDownloadBtn');
    var heroLabel = document.getElementById('heroDownloadLabel');
    var entry = manifest && manifest.platforms && manifest.platforms[platformKey];

    if (heroLabel && PLATFORM_LABELS[platformKey]) {
      heroLabel.textContent = PLATFORM_LABELS[platformKey];
    }
    if (heroBtn && entry && entry.downloadUrl) {
      heroBtn.setAttribute('href', entry.downloadUrl);
    }

    var keys = ['macos', 'ios', 'android'];
    for (var i = 0; i < keys.length; i += 1) {
      var k = keys[i];
      var isCurrent = k === platformKey;
      var tag = document.querySelector('[data-current-tag="' + k + '"]');
      var link = document.querySelector('[data-platform-link="' + k + '"]');
      if (tag) tag.hidden = !isCurrent;
      if (link) {
        link.classList.toggle('btn-primary', isCurrent);
        link.classList.toggle('btn-secondary', !isCurrent);
      }
    }
  }

  function applyManifest(manifest) {
    if (!manifest || !manifest.release || !manifest.platforms) return;

    var tagName = manifest.release.tagName || 'v2.2.4';
    var heroVersion = document.getElementById('heroVersionText');
    var releaseVersion = document.getElementById('releaseVersionLabel');
    if (heroVersion) heroVersion.textContent = tagName;
    if (releaseVersion) releaseVersion.textContent = '当前版本 ' + tagName;

    var allReleasesLink = document.getElementById('allReleasesLink');
    var footerReleaseLink = document.getElementById('footerReleaseLink');
    if (manifest.release.releasesUrl) {
      if (allReleasesLink) allReleasesLink.setAttribute('href', manifest.release.releasesUrl);
      if (footerReleaseLink) footerReleaseLink.setAttribute('href', manifest.release.releasesUrl);
    }

    var checksumsLink = document.getElementById('checksumsLink');
    if (checksumsLink && manifest.extras && manifest.extras.checksums && manifest.extras.checksums.downloadUrl) {
      checksumsLink.setAttribute('href', manifest.extras.checksums.downloadUrl);
    }

    var gbridgePkgLink = document.getElementById('gbridgePkgLink');
    var gbridgeSize = document.getElementById('gbridgeSize');
    if (manifest.extras && manifest.extras.gbridge) {
      if (gbridgePkgLink && manifest.extras.gbridge.downloadUrl) {
        gbridgePkgLink.setAttribute('href', manifest.extras.gbridge.downloadUrl);
      }
      if (gbridgeSize && manifest.extras.gbridge.sizeLabel) {
        gbridgeSize.textContent = manifest.extras.gbridge.sizeLabel;
      }
    }

    var keys = ['macos', 'ios', 'android'];
    for (var i = 0; i < keys.length; i += 1) {
      var k = keys[i];
      var p = manifest.platforms[k];
      if (!p) continue;

      var fileEl = document.querySelector('[data-platform-file="' + k + '"]');
      var sizeEl = document.querySelector('[data-platform-size="' + k + '"]');
      var archEl = document.querySelector('[data-platform-arch="' + k + '"]');
      var linkEl = document.querySelector('[data-platform-link="' + k + '"]');

      if (fileEl && p.fileName) fileEl.textContent = p.fileName;
      if (sizeEl && p.sizeLabel) sizeEl.textContent = p.sizeLabel;
      if (archEl && p.arch) {
        archEl.textContent = k === 'macos' ? 'ARM64 (M 系列芯片)' : p.arch;
      }
      if (linkEl && p.downloadUrl) linkEl.setAttribute('href', p.downloadUrl);
    }

    highlightCurrentPlatform(detectedPlatform, manifest);
  }

  highlightCurrentPlatform(detectedPlatform, null);

  if (typeof window.fetch === 'function') {
    window
      .fetch('./data/latest-release.json', { cache: 'no-cache' })
      .then(function (res) {
        if (!res.ok) throw new Error('HTTP ' + res.status);
        return res.json();
      })
      .then(applyManifest)
      .catch(function () {});
  }

  /* ========================================================================
   * 6. Copy CLI Command
   * ======================================================================== */

  var copyCliBtn = document.getElementById('copyCliBtn');
  var gbridgeCmd = document.getElementById('gbridgeCmd');

  if (copyCliBtn && gbridgeCmd) {
    var resetTimer = 0;
    copyCliBtn.addEventListener('click', function () {
      var text = (gbridgeCmd.textContent || '').trim();
      if (!text) return;

      function markCopied() {
        copyCliBtn.textContent = '已复制';
        if (resetTimer) window.clearTimeout(resetTimer);
        resetTimer = window.setTimeout(function () {
          copyCliBtn.textContent = '复制命令';
        }, 1800);
      }

      if (navigator.clipboard && typeof navigator.clipboard.writeText === 'function') {
        navigator.clipboard.writeText(text).then(markCopied).catch(markCopied);
      } else {
        try {
          var ta = document.createElement('textarea');
          ta.value = text;
          ta.setAttribute('readonly', '');
          ta.style.position = 'fixed';
          ta.style.opacity = '0';
          document.body.appendChild(ta);
          ta.select();
          document.execCommand('copy');
          document.body.removeChild(ta);
        } catch (_) {}
        markCopied();
      }
    });
  }

  /* ========================================================================
   * 7. Subtle Scroll Reveal (IntersectionObserver)
   * ======================================================================== */

  var revealNodes = Array.prototype.slice.call(document.querySelectorAll('.reveal:not(.is-visible)'));
  if (revealNodes.length > 0) {
    if (REDUCED_MOTION || typeof window.IntersectionObserver !== 'function') {
      for (var r = 0; r < revealNodes.length; r += 1) {
        revealNodes[r].classList.add('is-visible');
      }
    } else {
      var observer = new window.IntersectionObserver(
        function (entries) {
          for (var i = 0; i < entries.length; i += 1) {
            if (entries[i].isIntersecting) {
              entries[i].target.classList.add('is-visible');
              observer.unobserve(entries[i].target);
            }
          }
        },
        { threshold: 0.1, rootMargin: '0px 0px -32px 0px' }
      );
      for (var j = 0; j < revealNodes.length; j += 1) {
        observer.observe(revealNodes[j]);
      }
    }
  }
})();
