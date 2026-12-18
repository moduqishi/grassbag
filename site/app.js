/**
 * GrassBag v8 — Scroll-Driven 3D App Assembly & Interactive Workbench Controller
 * Zero external dependencies. Pauses rAF automatically when offscreen.
 */
(function () {
  'use strict';

  const reduceMotion = window.matchMedia && window.matchMedia('(prefers-reduced-motion: reduce)').matches;

  const clamp01 = (v) => Math.max(0, Math.min(1, v));
  const lerp = (a, b, t) => a + (b - a) * t;
  const smoothstep = (e0, e1, x) => {
    const t = clamp01((x - e0) / (e1 - e0));
    return t * t * (3 - 2 * t);
  };
  const easeOutCubic = (t) => 1 - Math.pow(1 - clamp01(t), 3);
  const easeInOutCubic = (t) => {
    const c = clamp01(t);
    return c < 0.5 ? 4 * c * c * c : 1 - Math.pow(-2 * c + 2, 3) / 2;
  };
  const easeBackOut = (t) => {
    const c = clamp01(t);
    const s = 1.15;
    return 1 + (s + 1) * Math.pow(c - 1, 3) + s * Math.pow(c - 1, 2);
  };

  /* ------------------------------------------------------------------
     Theme Management (Dark Studio Default / Warm Light Studio)
     ------------------------------------------------------------------ */
  const htmlEl = document.documentElement;
  const themeToggle = document.getElementById('theme-toggle');
  const footerThemeBtn = document.getElementById('footer-theme-btn');
  const themeLabel = document.getElementById('theme-label');

  function applyTheme(nextTheme, persist) {
    const mode = nextTheme === 'light' ? 'light' : 'dark';
    htmlEl.setAttribute('data-theme', mode);
    if (themeLabel) themeLabel.textContent = mode === 'dark' ? '浅色' : '深色';

    document.querySelectorAll('img[data-dark][data-light]').forEach((img) => {
      const target = mode === 'light' ? img.getAttribute('data-light') : img.getAttribute('data-dark');
      if (target && img.getAttribute('src') !== target) {
        img.setAttribute('src', target);
      }
    });

    if (window.__grassbagAtmosphere && typeof window.__grassbagAtmosphere.setTheme === 'function') {
      window.__grassbagAtmosphere.setTheme(mode);
    }
    if (persist) {
      try {
        localStorage.setItem('grassbag-theme', mode);
      } catch (_) {}
    }
  }

  let initialTheme = 'dark';
  try {
    const saved = localStorage.getItem('grassbag-theme');
    if (saved === 'light' || saved === 'dark') initialTheme = saved;
  } catch (_) {}
  applyTheme(initialTheme, false);

  function toggleTheme() {
    const current = htmlEl.getAttribute('data-theme') === 'light' ? 'light' : 'dark';
    applyTheme(current === 'dark' ? 'light' : 'dark', true);
  }
  if (themeToggle) themeToggle.addEventListener('click', toggleTheme);
  if (footerThemeBtn) footerThemeBtn.addEventListener('click', toggleTheme);

  /* ------------------------------------------------------------------
     Toast Notification Helper
     ------------------------------------------------------------------ */
  const toastEl = document.getElementById('toast');
  let toastTimer = null;
  function showToast(msg) {
    if (!toastEl) return;
    toastEl.textContent = msg;
    toastEl.hidden = false;
    window.clearTimeout(toastTimer);
    toastTimer = window.setTimeout(() => {
      toastEl.hidden = true;
    }, 2200);
  }

  async function copyText(text, label) {
    try {
      if (navigator.clipboard && navigator.clipboard.writeText) {
        await navigator.clipboard.writeText(text);
      } else {
        const ta = document.createElement('textarea');
        ta.value = text;
        ta.style.position = 'fixed';
        ta.style.opacity = '0';
        document.body.appendChild(ta);
        ta.select();
        document.execCommand('copy');
        document.body.removeChild(ta);
      }
      showToast(label || '已复制到剪贴板');
    } catch (_) {
      showToast('复制失败，请手动选中复制');
    }
  }

  /* ------------------------------------------------------------------
     Scroll-Driven 3D App Assembly Theater
     ------------------------------------------------------------------ */
  const theater = document.getElementById('assembly');
  const rigViewport = document.getElementById('rig-viewport');
  const rigScaler = document.getElementById('rig-scaler');
  const appRig = document.getElementById('app-rig');
  const rigChassis = document.getElementById('rig-chassis');
  const seamSweep = document.getElementById('rig-seam-sweep');
  const guidesSvg = document.getElementById('assembly-guides');
  const heroEl = document.getElementById('assembly-hero');
  const chapterHud = document.getElementById('chapter-hud');
  const chapterCode = document.getElementById('chapter-code');
  const chapterTag = document.getElementById('chapter-tag');
  const chapterTitle = document.getElementById('chapter-title');
  const chapterBody = document.getElementById('chapter-body');
  const lockBanner = document.getElementById('lock-banner');
  const progressFill = document.getElementById('assembly-progress-fill');
  const dockPills = Array.from(document.querySelectorAll('.dock-pill'));
  const diffRows = Array.from(document.querySelectorAll('#wb-diff-lines .diff-line'));

  const MODULE_SPECS = [
    {
      id: 'mod-m01',
      label: 'M01',
      start: [0, -108, 128, -10, 0, 0.94],
      arcPeak: [0, -56, 78],
      window: [0.10, 0.30],
      focus: [0.06, 0.20],
      slotCenter: [520, 25],
    },
    {
      id: 'mod-m02',
      label: 'M02',
      start: [-168, 12, 92, 5, 16, 0.93],
      arcPeak: [-86, -18, 68],
      window: [0.14, 0.34],
      focus: [0.14, 0.28],
      slotCenter: [112, 335],
    },
    {
      id: 'mod-m03',
      label: 'M03',
      start: [-26, -14, 152, -4, -3, 0.97],
      arcPeak: [-16, -28, 185],
      window: [0.22, 0.44],
      focus: [0.16, 0.34],
      slotCenter: [470, 297],
    },
    {
      id: 'mod-m04',
      label: 'M04',
      start: [158, -76, 132, 6, -18, 0.95],
      arcPeak: [82, -24, 185],
      window: [0.34, 0.56],
      focus: [0.32, 0.50],
      slotCenter: [878, 200],
    },
    {
      id: 'mod-m05',
      label: 'M05',
      start: [168, 72, 108, -8, -16, 0.94],
      arcPeak: [84, 24, 168],
      window: [0.48, 0.68],
      focus: [0.48, 0.64],
      slotCenter: [878, 447],
    },
    {
      id: 'mod-m06',
      label: 'M06',
      start: [52, 62, 198, -10, 12, 1.03],
      arcPeak: [-14, -12, 218],
      window: [0.60, 0.80],
      focus: [0.62, 0.78],
      slotCenter: [598, 456],
    },
    {
      id: 'mod-m07',
      label: 'M07',
      start: [14, 72, 92, 10, 0, 0.94],
      arcPeak: [0, 38, 60],
      window: [0.64, 0.83],
      focus: [0.66, 0.80],
      slotCenter: [632, 582],
    },
  ];

  const modEls = MODULE_SPECS.map((spec) => document.getElementById(spec.id));

  const CHAPTERS = [
    {
      range: [0.14, 0.31],
      code: '01 / 05',
      tag: '多代理协同',
      title: '并行派发，过程实时可见',
      body: '在同一会话里同时调度排查、修改与验证代理，流式输出结果，随时插话排队。',
    },
    {
      range: [0.31, 0.48],
      code: '02 / 05',
      tag: '随身代码台',
      title: '双行号 Diff 与实时终端',
      body: '完整文件树、增删对比逐行审阅、正则全局检索与内置交互终端随身携带。',
    },
    {
      range: [0.48, 0.64],
      code: '03 / 05',
      tag: '对话造小程序',
      title: '一句话生成离线原生工具',
      body: '番茄专注、书摘、习惯打卡、记账本——即时生成并在本地持久保存数据。',
    },
    {
      range: [0.64, 0.82],
      code: '04 / 05',
      tag: '后台虚拟屏',
      title: '静默代操，遇验证一键接管',
      body: '任务在独立显示层运行，不挡前台屏幕；处理完确认节点即可一键交还。',
    },
  ];

  // Build SVG connecting guide paths once
  const SVG_NS = 'http://www.w3.org/2000/svg';
  const guideItems = MODULE_SPECS.map((spec) => {
    const path = document.createElementNS(SVG_NS, 'path');
    path.setAttribute('stroke', 'var(--guide-stroke)');
    path.setAttribute('stroke-width', '1.2');
    path.setAttribute('stroke-dasharray', '4 6');
    path.setAttribute('fill', 'none');

    const dot = document.createElementNS(SVG_NS, 'circle');
    dot.setAttribute('r', '3.2');
    dot.setAttribute('fill', 'var(--guide-accent)');

    const anchor = document.createElementNS(SVG_NS, 'circle');
    anchor.setAttribute('r', '2.4');
    anchor.setAttribute('fill', 'var(--guide-stroke)');
    anchor.setAttribute('cx', String(spec.slotCenter[0]));
    anchor.setAttribute('cy', String(spec.slotCenter[1]));

    if (guidesSvg) {
      guidesSvg.appendChild(path);
      guidesSvg.appendChild(anchor);
      guidesSvg.appendChild(dot);
    }
    return { path, dot, anchor };
  });

  // Viewport auto-scaling so 1040x620 rig fits cleanly everywhere (desktop & 390px mobile)
  let baseScale = 1;
  function updateRigScale() {
    if (!rigViewport || !rigScaler) return;
    const vw = window.innerWidth;
    const vh = window.innerHeight;
    const availW = Math.max(280, vw - (vw < 640 ? 24 : 96));
    const availH = Math.max(240, vh - (vw < 640 ? 260 : 252));
    baseScale = Math.min(1.0, availW / 1040, availH / 620);
    if (vw < 520) {
      baseScale = Math.max(0.32, Math.min(0.38, availW / 1040));
    }
    rigScaler.style.transform = `scale(${baseScale.toFixed(4)})`;
  }
  updateRigScale();
  window.addEventListener('resize', updateRigScale, { passive: true });

  // Scroll & damped pointer state
  let targetProgress = 0;
  let currentProgress = 0;
  let pointerX = 0;
  let pointerY = 0;
  let curPointerX = 0;
  let curPointerY = 0;
  let hasSwept = false;
  let theaterVisible = true;
  let rafId = null;

  function computeScrollProgress() {
    if (!theater) return 0;
    const rect = theater.getBoundingClientRect();
    const scrollable = Math.max(1, theater.offsetHeight - window.innerHeight);
    return clamp01(-rect.top / scrollable);
  }

  function updateFrame(p) {
    // 1. Update Atmosphere canvas
    if (window.__grassbagAtmosphere && typeof window.__grassbagAtmosphere.setProgress === 'function') {
      window.__grassbagAtmosphere.setProgress(p);
    }

    // 2. Progress bar & active dock pill
    if (progressFill) progressFill.style.width = `${(p * 100).toFixed(2)}%`;
    const activeDockIdx =
      p < 0.13 ? 0 :
      p < 0.31 ? 1 :
      p < 0.48 ? 2 :
      p < 0.64 ? 3 :
      p < 0.82 ? 4 : 5;
    dockPills.forEach((pill, i) => {
      pill.classList.toggle('is-active', i === activeDockIdx);
    });

    // 3. Opening Hero fades gracefully upward by 16%
    if (heroEl) {
      const heroFade = 1 - smoothstep(0.02, 0.15, p);
      heroEl.style.opacity = heroFade.toFixed(3);
      heroEl.style.transform = `translate3d(-50%, ${(-26 * (1 - heroFade)).toFixed(1)}px, 0)`;
      heroEl.style.pointerEvents = heroFade > 0.25 ? 'auto' : 'none';
    }

    // 4. Chapter HUD readout during middle choreography
    let activeChapter = null;
    for (let i = 0; i < CHAPTERS.length; i += 1) {
      if (p >= CHAPTERS[i].range[0] && p < CHAPTERS[i].range[1]) {
        activeChapter = CHAPTERS[i];
        break;
      }
    }
    if (chapterHud) {
      const hudVis = smoothstep(0.12, 0.18, p) * (1 - smoothstep(0.79, 0.84, p));
      chapterHud.style.opacity = hudVis.toFixed(3);
      chapterHud.style.transform = `translate3d(-50%, ${(-6 * (1 - hudVis)).toFixed(1)}px, 0)`;
      if (activeChapter && chapterCode && chapterCode.textContent !== activeChapter.code) {
        chapterCode.textContent = activeChapter.code;
        if (chapterTag) chapterTag.textContent = activeChapter.tag;
        if (chapterTitle) chapterTitle.textContent = activeChapter.title;
        if (chapterBody) chapterBody.textContent = activeChapter.body;
      }
    }

    // 5. Post-lock banner
    const locked = p >= 0.855;
    if (lockBanner) {
      const lockVis = smoothstep(0.84, 0.91, p);
      lockBanner.style.opacity = lockVis.toFixed(3);
      lockBanner.style.transform = `translate3d(-50%, ${(1 - lockVis) * -8}px, 0)`;
    }

    // 6. Trigger crisp seam light sweep once when crossing THE LOCK threshold
    if (p >= 0.84 && !hasSwept && seamSweep) {
      hasSwept = true;
      seamSweep.classList.remove('is-sweeping');
      void seamSweep.offsetWidth;
      seamSweep.classList.add('is-sweeping');
    } else if (p < 0.72 && hasSwept) {
      hasSwept = false;
      if (seamSweep) seamSweep.classList.remove('is-sweeping');
    }

    // 7. Camera rotation, push-in & subtle mouse parallax
    const camFlat = easeInOutCubic(smoothstep(0.08, 0.84, p));
    const camPivotY = Math.sin(p * Math.PI * 2.1) * 4.5 * (1 - smoothstep(0.68, 0.84, p));
    const parallaxFactor = (1 - smoothstep(0.82, 0.92, p)) * (window.innerWidth >= 768 ? 1 : 0);
    const rx = lerp(16, 0, camFlat) + curPointerY * -4.5 * parallaxFactor;
    const ry = lerp(-15, 0, camFlat) + camPivotY + curPointerX * 5.8 * parallaxFactor;

    // Slight physical recoil at lock (0.83 -> 0.89)
    const lockPop = p >= 0.82 && p <= 0.92
      ? Math.sin(clamp01((p - 0.82) / 0.1) * Math.PI) * 0.016
      : 0;
    const isNarrow = window.innerWidth < 640;
    const heroDrop = isNarrow ? 185 : 154;
    const heroZoom = isNarrow ? 0.68 : 0.64;
    const rigZoom = lerp(heroZoom, 0.98, camFlat) + lockPop;
    const rigOffsetY = lerp(heroDrop, 0, smoothstep(0.0, 0.22, p)) + lerp(0, 6, smoothstep(0.84, 0.95, p));

    if (appRig) {
      appRig.style.transform = `translate3d(0, ${rigOffsetY.toFixed(1)}px, 0) rotateX(${rx.toFixed(2)}deg) rotateY(${ry.toFixed(2)}deg) scale(${rigZoom.toFixed(4)})`;
    }

    // 8. Chassis solidifies smoothly right before modules lock
    if (rigChassis) {
      const chOp = lerp(0.28, 1, smoothstep(0.25, 0.82, p));
      rigChassis.style.opacity = chOp.toFixed(3);
      rigChassis.style.transform = `translate3d(0, 0, ${lerp(-42, -2, smoothstep(0.45, 0.85, p)).toFixed(1)}px)`;
    }

    // 9. Guide filaments fade out as modules lock
    const guideOp = 1 - smoothstep(0.68, 0.83, p);
    if (guidesSvg) {
      guidesSvg.style.opacity = guideOp.toFixed(3);
    }

    // 10. Individual 7-module curved 3D assembly trajectories
    const chipOpacity = 1 - smoothstep(0.66, 0.80, p);
    for (let i = 0; i < MODULE_SPECS.length; i += 1) {
      const spec = MODULE_SPECS[i];
      const el = modEls[i];
      if (!el) continue;

      const tRaw = clamp01((p - spec.window[0]) / (spec.window[1] - spec.window[0]));
      const tMove = easeBackOut(tRaw);
      const tRemain = 1 - tRaw;
      const arcBump = Math.sin(tRaw * Math.PI);

      // Gentle ambient float when exploded (0% - 14%)
      const floatAmp = (1 - smoothstep(0.08, 0.26, p)) * 1;
      const tx = lerp(spec.start[0], 0, easeOutCubic(tRaw)) + spec.arcPeak[0] * arcBump * 0.42;
      const ty = lerp(spec.start[1], 0, easeOutCubic(tRaw)) + spec.arcPeak[1] * arcBump * 0.36;
      const tz = lerp(spec.start[2], 0, easeInOutCubic(tRaw)) + spec.arcPeak[2] * arcBump * 0.45;
      const mrx = spec.start[3] * tRemain;
      const mry = spec.start[4] * tRemain;
      const ms = lerp(spec.start[5], 1, tMove);

      el.style.transform = `translate3d(${tx.toFixed(1)}px, ${(ty + floatAmp * (i % 2 === 0 ? -3 : 3)).toFixed(1)}px, ${tz.toFixed(1)}px) rotateX(${mrx.toFixed(2)}deg) rotateY(${mry.toFixed(2)}deg) scale(${ms.toFixed(4)})`;
      el.style.setProperty('--chip-opacity', chipOpacity.toFixed(3));

      const isFocused = p >= spec.focus[0] && p < spec.focus[1];
      el.classList.toggle('is-focused', isFocused);
      el.classList.toggle('is-locked', locked);

      // Dynamic SVG coordinate connector line
      const g = guideItems[i];
      if (g && guideOp > 0.02) {
        const sx = spec.slotCenter[0] + tx;
        const sy = spec.slotCenter[1] + ty;
        const mx = (sx + spec.slotCenter[0]) * 0.5 + (i % 2 === 0 ? -24 : 24) * tRemain;
        const my = (sy + spec.slotCenter[1]) * 0.5 - 18 * tRemain;
        g.path.setAttribute('d', `M ${sx.toFixed(1)} ${sy.toFixed(1)} Q ${mx.toFixed(1)} ${my.toFixed(1)} ${spec.slotCenter[0]} ${spec.slotCenter[1]}`);
        g.dot.setAttribute('cx', sx.toFixed(1));
        g.dot.setAttribute('cy', sy.toFixed(1));
      }
    }

    // 11. Sequential Diff Row Illumination during Chapter 02
    const diffReveal = smoothstep(0.26, 0.50, p);
    diffRows.forEach((row, idx) => {
      const thresh = idx / Math.max(1, diffRows.length);
      const lit = p < 0.22 ? 0.72 : (diffReveal >= thresh ? 1 : 0.28);
      row.style.opacity = lit.toFixed(2);
    });
  }

  function tick() {
    if (!theaterVisible) {
      rafId = null;
      return;
    }
    const diffP = targetProgress - currentProgress;
    const diffX = pointerX - curPointerX;
    const diffY = pointerY - curPointerY;

    if (reduceMotion) {
      currentProgress = targetProgress;
      curPointerX = 0;
      curPointerY = 0;
      updateFrame(currentProgress);
      rafId = null;
      return;
    }

    currentProgress += diffP * 0.14;
    curPointerX += diffX * 0.09;
    curPointerY += diffY * 0.09;
    updateFrame(currentProgress);

    if (Math.abs(diffP) > 0.0004 || Math.abs(diffX) > 0.001 || Math.abs(diffY) > 0.001) {
      rafId = window.requestAnimationFrame(tick);
    } else {
      currentProgress = targetProgress;
      updateFrame(currentProgress);
      rafId = null;
    }
  }

  function scheduleTick() {
    if (rafId == null && theaterVisible) {
      rafId = window.requestAnimationFrame(tick);
    }
  }

  targetProgress = computeScrollProgress();
  currentProgress = targetProgress;
  updateFrame(currentProgress);

  window.addEventListener('scroll', () => {
    targetProgress = computeScrollProgress();
    scheduleTick();
  }, { passive: true });

  window.addEventListener('pointermove', (e) => {
    if (window.innerWidth < 768 || reduceMotion) return;
    pointerX = (e.clientX / Math.max(1, window.innerWidth)) * 2 - 1;
    pointerY = (e.clientY / Math.max(1, window.innerHeight)) * 2 - 1;
    scheduleTick();
  }, { passive: true });

  if (theater && 'IntersectionObserver' in window) {
    const io = new IntersectionObserver((entries) => {
      theaterVisible = Boolean(entries[0] && entries[0].isIntersecting);
      if (theaterVisible) {
        targetProgress = computeScrollProgress();
        scheduleTick();
      } else if (rafId != null) {
        window.cancelAnimationFrame(rafId);
        rafId = null;
      }
    }, { threshold: 0.01 });
    io.observe(theater);
  }

  // Jump helper for dock pills & hero button
  function jumpToProgress(ratio) {
    if (!theater) return;
    const scrollable = Math.max(0, theater.offsetHeight - window.innerHeight);
    const top = theater.offsetTop + scrollable * clamp01(ratio);
    window.scrollTo({ top, behavior: reduceMotion ? 'auto' : 'smooth' });
  }

  const startBtn = document.getElementById('btn-start-assembly');
  if (startBtn) {
    startBtn.addEventListener('click', () => jumpToProgress(0.24));
  }
  dockPills.forEach((pill) => {
    pill.addEventListener('click', () => {
      const target = Number(pill.getAttribute('data-jump'));
      if (Number.isFinite(target)) jumpToProgress(target);
    });
  });

  // Expose deterministic jump hook for automated storyboard verification
  window.__setAssemblyProgress = function (ratio) {
    const r = clamp01(Number(ratio) || 0);
    targetProgress = r;
    currentProgress = r;
    updateFrame(r);
  };

  /* ------------------------------------------------------------------
     Interactive Assembled App Mode Switcher (Chat / Code / MiniApp / Virtual)
     ------------------------------------------------------------------ */
  const modeTabs = Array.from(document.querySelectorAll('.wb-tab[data-mode]'));
  const overlays = {
    code: document.getElementById('overlay-code'),
    miniapp: document.getElementById('overlay-miniapp'),
    virtual: document.getElementById('overlay-virtual'),
  };

  function setWorkbenchMode(mode) {
    modeTabs.forEach((btn) => {
      const active = btn.getAttribute('data-mode') === mode;
      btn.classList.toggle('is-active', active);
      btn.setAttribute('aria-selected', active ? 'true' : 'false');
    });
    Object.keys(overlays).forEach((k) => {
      if (overlays[k]) overlays[k].hidden = k !== mode;
    });
  }
  window.__setWorkbenchMode = setWorkbenchMode;

  modeTabs.forEach((btn) => {
    btn.addEventListener('click', () => {
      const mode = btn.getAttribute('data-mode') || 'chat';
      setWorkbenchMode(mode);
    });
  });

  // Clicking chips on M05 opens Mini-App studio directly
  document.querySelectorAll('.mini-chip[data-open-mini]').forEach((chip) => {
    chip.addEventListener('click', () => {
      const panel = chip.getAttribute('data-open-mini');
      setWorkbenchMode('miniapp');
      switchMiniPanel(panel);
    });
  });

  // Queue follow-up message in Chat mode
  const queueInput = document.getElementById('wb-queue-input');
  const queueSend = document.getElementById('wb-queue-send');
  const queueText = document.getElementById('wb-queue-text');
  function submitQueue() {
    if (!queueInput || !queueText) return;
    const v = queueInput.value.trim();
    if (!v) {
      showToast('请输入一条插话内容');
      return;
    }
    queueText.textContent = v;
    queueInput.value = '';
    setWorkbenchMode('chat');
    showToast('已加入当前多代理队列');
  }
  if (queueSend) queueSend.addEventListener('click', submitQueue);
  if (queueInput) {
    queueInput.addEventListener('keydown', (e) => {
      if (e.key === 'Enter') submitQueue();
    });
  }

  // Pocket IDE File Switcher & Mini Terminal
  const IDE_FILES = {
    auth: {
      name: 'lib/auth_guard.dart',
      add: '+18',
      del: '-6',
      lines: [
        ['40', '40', '  Future<String>? _refreshInFlight;', ''],
        ['41', '41', '  Future<String> ensureToken() async {', ''],
        ['42', '', '-   return _fetchFreshToken();', 'is-del'],
        ['', '42', '+   if (_refreshInFlight != null) {', 'is-add'],
        ['', '43', '+     return _refreshInFlight!;', 'is-add'],
        ['', '44', '+   }', 'is-add'],
        ['', '45', '+   _refreshInFlight = _fetchFreshToken();', 'is-add'],
        ['', '46', '+   try { return await _refreshInFlight!; }', 'is-add'],
        ['', '47', '+   finally { _refreshInFlight = null; }', 'is-add'],
        ['48', '48', '  }', ''],
      ],
    },
    pool: {
      name: 'lib/session_pool.dart',
      add: '+12',
      del: '-3',
      lines: [
        ['18', '18', '  void dispatchParallel(List<Task> tasks) {', ''],
        ['19', '', '-   for (final t in tasks) { runSerial(t); }', 'is-del'],
        ['', '19', '+   final group = tasks.map((t) => spawnAgent(t));', 'is-add'],
        ['', '20', '+   _activeStreams.addAll(group);', 'is-add'],
        ['', '21', '+   notifyListeners();', 'is-add'],
        ['22', '22', '  }', ''],
      ],
    },
    bridge: {
      name: 'packages/gbridge/server.mjs',
      add: '+9',
      del: '-2',
      lines: [
        ['84', '84', 'export function verifyWorkspacePath(root, target) {', ''],
        ['85', '', '- return target.startsWith(root);', 'is-del'],
        ['', '85', '+ const resolved = path.resolve(root, target);', 'is-add'],
        ['', '86', '+ const rel = path.relative(root, resolved);', 'is-add'],
        ['', '87', '+ return !rel.startsWith("..") && !path.isAbsolute(rel);', 'is-add'],
        ['88', '88', '}', ''],
      ],
    },
  };

  const ideDiffEl = document.getElementById('ov-ide-diff');
  const ideFileName = document.getElementById('ov-ide-filename');
  const ideStat = document.getElementById('ov-ide-stat');

  function highlightCode(raw) {
    const esc = raw.replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;');
    return esc
      .replace(/\b(Future|String|List|Task|void|export|function|const|return|if|try|finally|await|async|null|final|for|in)\b/g, (m) => {
        if (m === 'Future' || m === 'String' || m === 'List' || m === 'Task') return `<span class="tk-ty">${m}</span>`;
        return `<span class="tk-kw">${m}</span>`;
      });
  }

  function renderIdeFile(key) {
    const f = IDE_FILES[key] || IDE_FILES.auth;
    if (ideFileName) ideFileName.textContent = f.name;
    if (ideStat) ideStat.innerHTML = `<em class="stat-add">${f.add}</em> <em class="stat-del">${f.del}</em>`;
    if (ideDiffEl) {
      ideDiffEl.innerHTML = f.lines
        .map(([l1, l2, code, cls]) => `<div class="diff-line ${cls}"><span class="ln">${l1}</span><span class="ln">${l2}</span><span class="code">${highlightCode(code)}</span></div>`)
        .join('');
    }
  }
  renderIdeFile('auth');

  document.querySelectorAll('.ov-file[data-file]').forEach((btn) => {
    btn.addEventListener('click', () => {
      document.querySelectorAll('.ov-file').forEach((b) => b.classList.remove('is-active'));
      btn.classList.add('is-active');
      renderIdeFile(btn.getAttribute('data-file'));
    });
  });

  const termOut = document.getElementById('ov-term-out');
  const TERM_CMDS = {
    test: '$ flutter test --plain-name auth_guard\n✓ 00:01 +14: All tests passed!',
    status: '$ git status -s\nM lib/auth_guard.dart\nM lib/session_pool.dart',
    diff: '$ git diff --stat\n 3 files changed, 39 insertions(+), 11 deletions(-)',
  };
  document.querySelectorAll('[data-cmd]').forEach((btn) => {
    btn.addEventListener('click', () => {
      if (!termOut) return;
      const cmd = btn.getAttribute('data-cmd');
      if (cmd === 'clear') {
        termOut.textContent = '$ ';
        return;
      }
      termOut.textContent = `${TERM_CMDS[cmd] || '$ ok'}\n$ `;
    });
  });

  // Mini-App Studio Panels
  const miniTabs = Array.from(document.querySelectorAll('.ov-mini-tab[data-mini-panel]'));
  const miniPanels = Array.from(document.querySelectorAll('.mini-panel[data-panel]'));
  function switchMiniPanel(key) {
    miniTabs.forEach((t) => t.classList.toggle('is-active', t.getAttribute('data-mini-panel') === key));
    miniPanels.forEach((p) => { p.hidden = p.getAttribute('data-panel') !== key; });
  }
  miniTabs.forEach((t) => t.addEventListener('click', () => switchMiniPanel(t.getAttribute('data-mini-panel'))));

  // Working Pomodoro Timer synced between M05 card & Mini-App Studio
  let pomoSeconds = 24 * 60 + 30;
  let pomoRunning = false;
  let pomoInterval = null;
  const ovPomoTime = document.getElementById('ov-pomo-time');
  const miniPomoTime = document.getElementById('mini-pomo-time');
  const miniPomoArc = document.getElementById('mini-pomo-arc');
  const ovPomoArc = document.getElementById('ov-pomo-arc');
  const ovPomoToggle = document.getElementById('ov-pomo-toggle');
  const ovPomoReset = document.getElementById('ov-pomo-reset');

  function formatPomo(sec) {
    const m = Math.floor(sec / 60);
    const s = sec % 60;
    return `${String(m).padStart(2, '0')}:${String(s).padStart(2, '0')}`;
  }
  function paintPomo() {
    const txt = formatPomo(pomoSeconds);
    if (ovPomoTime) ovPomoTime.textContent = txt;
    if (miniPomoTime) miniPomoTime.textContent = txt;
    const ratio = pomoSeconds / (25 * 60);
    if (miniPomoArc) {
      miniPomoArc.style.strokeDashoffset = (219.9 * (1 - ratio)).toFixed(1);
    }
    if (ovPomoArc) {
      ovPomoArc.style.strokeDashoffset = (552.9 * (1 - ratio)).toFixed(1);
    }
  }
  paintPomo();
  if (ovPomoToggle) {
    ovPomoToggle.addEventListener('click', () => {
      pomoRunning = !pomoRunning;
      ovPomoToggle.textContent = pomoRunning ? '暂停计时' : '继续计时';
      if (pomoRunning) {
        pomoInterval = window.setInterval(() => {
          pomoSeconds = pomoSeconds > 0 ? pomoSeconds - 1 : 25 * 60;
          paintPomo();
        }, 1000);
      } else {
        window.clearInterval(pomoInterval);
      }
    });
  }
  if (ovPomoReset) {
    ovPomoReset.addEventListener('click', () => {
      pomoRunning = false;
      window.clearInterval(pomoInterval);
      pomoSeconds = 25 * 60;
      if (ovPomoToggle) ovPomoToggle.textContent = '开始计时';
      paintPomo();
    });
  }

  // Book Excerpt Cycler
  const EXCERPTS = [
    ['「把复杂的工程能力，安静地藏进直觉的界面背后。」', '—— 产品手记 · 工作台篇'],
    ['「好工具不打断你的思路，只在需要时出现。」', '—— 工程笔记 · 后台协同篇'],
    ['「离线可用、随时打开，才是真正属于你的随身软件。」', '—— 设计笔记 · 小程序篇'],
  ];
  let exIdx = 0;
  const exNext = document.getElementById('excerpt-next');
  const exQuote = document.getElementById('excerpt-quote');
  const exSrc = document.getElementById('excerpt-src');
  const exIdxEl = document.getElementById('excerpt-idx');
  if (exNext) {
    exNext.addEventListener('click', () => {
      exIdx = (exIdx + 1) % EXCERPTS.length;
      if (exQuote) exQuote.textContent = EXCERPTS[exIdx][0];
      if (exSrc) exSrc.textContent = EXCERPTS[exIdx][1];
      if (exIdxEl) exIdxEl.textContent = String(exIdx + 1);
    });
  }

  // Habit Streak Matrix
  const habitGrid = document.getElementById('habit-grid');
  const habitStreakEl = document.getElementById('habit-streak');
  if (habitGrid) {
    const initialDots = [
      1,1,1,0,1,1,1,
      1,1,1,1,1,0,1,
      1,0,1,1,1,1,1,
      1,1,1,1,1,1,1,
    ];
    initialDots.forEach((on) => {
      const d = document.createElement('button');
      d.type = 'button';
      d.className = `habit-dot${on ? ' is-on' : ''}`;
      d.setAttribute('aria-label', '切换打卡状态');
      d.addEventListener('click', () => {
        d.classList.toggle('is-on');
        const count = habitGrid.querySelectorAll('.habit-dot.is-on').length;
        if (habitStreakEl) habitStreakEl.textContent = `已完成 ${count} 天`;
      });
      habitGrid.appendChild(d);
    });
  }

  // Expense Ledger
  let ledgerTotal = 186;
  const ledgerAddBtn = document.getElementById('ledger-add');
  const ledgerList = document.getElementById('ledger-list');
  const ledgerTotalEl = document.getElementById('ledger-total');
  if (ledgerAddBtn && ledgerList) {
    ledgerAddBtn.addEventListener('click', () => {
      ledgerTotal += 28;
      if (ledgerTotalEl) ledgerTotalEl.textContent = `¥ ${ledgerTotal.toFixed(2)}`;
      const li = document.createElement('li');
      li.innerHTML = '<span>手冲咖啡（新增）</span><strong>¥ 28.00</strong>';
      ledgerList.prepend(li);
    });
  }

  // Virtual Screen Takeover Toggle (synced between M06 PiP & Virtual Overlay!)
  let virtualTaken = false;
  const pipWrap = document.getElementById('wb-pip');
  const pipBtn = document.getElementById('pip-toggle-btn');
  const pipState = document.getElementById('pip-state-label');
  const ovVirtualBtn = document.getElementById('ov-virtual-toggle');
  const ovVirtualText = document.getElementById('ov-virtual-status-text');
  const ovStep3 = document.getElementById('ov-step-3');
  const ovStep4 = document.getElementById('ov-step-4');

  function toggleVirtualTakeover() {
    virtualTaken = !virtualTaken;
    if (pipWrap) pipWrap.classList.toggle('is-taken', virtualTaken);
    if (pipBtn) pipBtn.textContent = virtualTaken ? '交还 AI' : '一键接管';
    if (pipState) {
      pipState.innerHTML = virtualTaken
        ? '<i class="dot-sage"></i>人工接管中'
        : '<i class="dot-amber"></i>等待接管验证';
    }
    if (ovVirtualBtn) ovVirtualBtn.textContent = virtualTaken ? '完成并交还 AI 续跑' : '一键接管虚拟屏';
    if (ovVirtualText) {
      ovVirtualText.textContent = virtualTaken
        ? '你已接管虚拟屏 · 完成后点击交还 AI'
        : '已暂停自动操作 · 等待用户接管';
    }
    if (ovStep3) {
      ovStep3.classList.toggle('is-active', !virtualTaken);
      ovStep3.classList.toggle('is-done', virtualTaken);
    }
    if (ovStep4) {
      ovStep4.classList.toggle('is-active', virtualTaken);
    }
  }
  if (pipBtn) pipBtn.addEventListener('click', toggleVirtualTakeover);
  if (ovVirtualBtn) ovVirtualBtn.addEventListener('click', toggleVirtualTakeover);

  /* ------------------------------------------------------------------
     Release Manifest Hydration (data/latest-release.json)
     ------------------------------------------------------------------ */
  function bindCopyButtons() {
    const cliBtn = document.getElementById('copy-cli-btn');
    const cliCmd = document.getElementById('cli-cmd-text');
    if (cliBtn && cliCmd) {
      cliBtn.addEventListener('click', () => {
        copyText(cliCmd.textContent.trim(), '安装命令已复制');
      });
    }
    document.querySelectorAll('.sha-btn').forEach((btn) => {
      btn.addEventListener('click', () => {
        const sha = btn.getAttribute('data-sha') || '';
        if (sha) copyText(sha, '完整 SHA-256 已复制');
      });
    });
  }
  bindCopyButtons();

  fetch('./data/latest-release.json')
    .then((res) => (res.ok ? res.json() : null))
    .then((data) => {
      if (!data || !data.release || !data.platforms) return;
      const tag = data.release.tagName || 'v2.2.5';
      const setText = (id, val) => {
        const el = document.getElementById(id);
        if (el && val) el.textContent = val;
      };
      const setHref = (id, url) => {
        const el = document.getElementById(id);
        if (el && url) el.setAttribute('href', url);
      };

      setText('nav-version', tag);
      setText('hero-version-tag', `GrassBag ${tag} · 跨端开源 AI 工作台`);
      setText('dl-version-tag', tag);
      setText('footer-version', tag);
      setHref('footer-releases-link', data.release.releasesUrl);

      ['android', 'macos', 'ios'].forEach((platform) => {
        const entry = data.platforms[platform];
        if (!entry) return;
        setText(`dl-${platform}-file`, entry.fileName);
        setText(`dl-${platform}-size`, entry.sizeLabel);
        setHref(`dl-${platform}-link`, entry.downloadUrl);
        if (entry.sha256) {
          const shaBtn = document.getElementById(`dl-${platform}-sha`);
          if (shaBtn) {
            shaBtn.setAttribute('data-sha', entry.sha256);
            shaBtn.textContent = `SHA: ${entry.sha256.slice(0, 8)}…`;
          }
        }
      });

      if (data.extras?.gbridge?.downloadUrl) {
        setHref('dl-gbridge-link', data.extras.gbridge.downloadUrl);
      }
      if (data.extras?.checksums?.downloadUrl) {
        setHref('dl-checksums-link', data.extras.checksums.downloadUrl);
      }
    })
    .catch(() => {
      // Keep built-in static v2.2.5 defaults silently if fetched offline
    });
})();
