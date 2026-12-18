/**
 * GrassBag v9 Master Scroll-Scrubbed Choreography Controller
 * Drives a single critically damped continuous timeline (0 -> 1) across Acts 1-5,
 * coordinating the Canvas 2D Logo Morph Engine and pure GPU transform/opacity DOM layers.
 */
(function () {
  'use strict';

  const theater = document.getElementById('film-theater');
  const stage = document.getElementById('film-stage');
  const morphCanvas = document.getElementById('morph-canvas');
  if (!theater || !stage || !morphCanvas || !window.GrassBagMorphEngine) return;

  const engine = window.GrassBagMorphEngine.createEngine(morphCanvas);
  if (!engine) return;

  const reduceMotion = window.matchMedia && window.matchMedia('(prefers-reduced-motion: reduce)').matches;

  // Act DOM layers
  const act1Layer = document.getElementById('act-1');
  const act1Copy = document.getElementById('act-1-copy');
  const act2Layer = document.getElementById('act-2');
  const act2Header = document.getElementById('act-2-header');
  const act2Desktop = document.getElementById('act-2-desktop');
  const act2Clasp = document.getElementById('act-2-clasp');
  const act2Portable = document.getElementById('act-2-portable');
  const act2Status = document.getElementById('act-2-status');
  const act2ActionBtn = document.getElementById('act-2-snap-btn');
  const act2Caption = document.getElementById('act-2-caption');

  const act3Layer = document.getElementById('act-3');
  const act3HeaderA = document.getElementById('act-3-header-a');
  const act3HeaderB = document.getElementById('act-3-header-b');
  const act3Clutter = document.getElementById('act-3-clutter');
  const clutterNodes = Array.from(document.querySelectorAll('.clutter-tile'));
  const act3Showcase = document.getElementById('act-3-showcase');
  const miniCards = Array.from(document.querySelectorAll('.boutique-app'));
  const act3Creator = document.getElementById('act-3-creator');
  const creatorInput = document.getElementById('creator-input');
  const creatorBuildBtn = document.getElementById('creator-build-btn');
  const creatorToast = document.getElementById('creator-toast');
  const promptChips = Array.from(document.querySelectorAll('.prompt-chip'));

  const act4Layer = document.getElementById('act-4');
  const act4Header = document.getElementById('act-4-header');
  const act4Panes = Array.from(document.querySelectorAll('.ws-pane'));
  const act4Tabs = Array.from(document.querySelectorAll('.ws-tab'));

  const act5Layer = document.getElementById('act-5');
  const act5Header = document.getElementById('act-5-header');
  const act5Phone = document.getElementById('act-5-phone');
  const act5FlyingLogo = document.getElementById('act-5-flying-logo');
  const act5ScreenGlow = document.getElementById('act-5-screen-glow');
  const act5AppIcon = document.getElementById('act-5-app-icon');
  const act5Outro = document.getElementById('act-5-outro');

  const chapterDots = Array.from(document.querySelectorAll('.chapter-dot'));
  const topProgressBar = document.getElementById('film-progress-bar');

  // Precompute deterministic clutter scatter vectors for the 14 legacy tools
  const clutterSpecs = clutterNodes.map((el, i) => {
    const angle = (i / Math.max(1, clutterNodes.length)) * Math.PI * 2 + (i % 2 ? 0.19 : -0.17);
    const tier = i % 3;
    const rx = (tier === 0 ? 0.38 : tier === 1 ? 0.27 : 0.44);
    const ry = (tier === 0 ? 0.26 : tier === 1 ? 0.18 : 0.31);
    return {
      el,
      baseX: Math.cos(angle) * rx,
      baseY: Math.sin(angle) * ry,
      rot: ((i * 19) % 24) - 12,
      delay: (i % 5) * 0.035,
      bobPhase: i * 1.13,
      spin: i % 2 === 0 ? 1 : -1,
    };
  });

  function clamp(v, lo, hi) {
    return v < lo ? lo : v > hi ? hi : v;
  }

  function lerp(a, b, t) {
    return a + (b - a) * t;
  }

  function smoothstep(e0, e1, x) {
    const t = clamp((x - e0) / (e1 - e0 || 1e-6), 0, 1);
    return t * t * (3 - 2 * t);
  }

  function easeOutCubic(t) {
    const u = 1 - clamp(t, 0, 1);
    return 1 - u * u * u;
  }

  function easeInOutCubic(t) {
    const x = clamp(t, 0, 1);
    return x < 0.5 ? 4 * x * x * x : 1 - Math.pow(-2 * x + 2, 3) / 2;
  }

  let targetP = 0;
  let smoothP = 0;
  let pointerX = 0.5;
  let pointerY = 0.4;
  let smoothPX = 0.5;
  let smoothPY = 0.4;
  let lastTs = performance.now();
  let lastDisconnectDom = null;
  let lastUserScrollTs = 0;
  let selectedMiniAppIdx = 0;
  let manualMiniAppHighlight = false;
  let manualAct4Tab = null;

  function computeScrollProgress() {
    const rect = theater.getBoundingClientRect();
    const scrollable = Math.max(1, theater.offsetHeight - window.innerHeight);
    return clamp(-rect.top / scrollable, 0, 1);
  }

  function setLayerVisible(el, alpha) {
    if (!el) return;
    const clamped = clamp(alpha, 0, 1);
    el.style.opacity = clamped.toFixed(3);
    el.style.visibility = clamped > 0.01 ? 'visible' : 'hidden';
    el.style.pointerEvents = clamped > 0.45 ? 'auto' : 'none';
  }

  function updateDisconnectUI(isDisc) {
    if (lastDisconnectDom === isDisc) return;
    lastDisconnectDom = isDisc;
    if (act2Clasp) act2Clasp.classList.toggle('is-snapped', isDisc);
    if (act2Desktop) act2Desktop.classList.toggle('is-receded', isDisc);
    if (act2Portable) act2Portable.classList.toggle('is-standalone', isDisc);
    if (act2Status) {
      act2Status.textContent = isDisc
        ? '咔吧 · 已离机，本机全速接管'
        : '已连接电脑 · 共享算力与工作区';
      act2Status.classList.toggle('is-snapped', isDisc);
    }
    if (act2ActionBtn) {
      act2ActionBtn.textContent = isDisc ? '重新吸附连接电脑' : '咔吧断开体验';
      act2ActionBtn.setAttribute('aria-pressed', isDisc ? 'true' : 'false');
    }
    if (act2Caption) {
      act2Caption.textContent = isDisc
        ? '拔掉连接的那一刻，对话、代码分析与任务队列在本机稳稳继续。'
        : '连上电脑，是随身控制台；咔吧拔掉，离机照样在本地独立运行。';
    }
  }

  function updateDOM(p, timeSec) {
    const w = window.innerWidth;
    const h = window.innerHeight;
    const isMobile = w < 720;

    // Global progress bar
    if (topProgressBar) {
      topProgressBar.style.transform = `scaleX(${p.toFixed(4)})`;
    }

    // Chapter dots
    let activeChapter = 0;
    if (p >= 0.995) {
      activeChapter = 5;
    } else if (p >= 0.80) {
      activeChapter = 4;
    } else if (p >= 0.62) {
      activeChapter = 3;
    } else if (p >= 0.41) {
      activeChapter = 2;
    } else if (p >= 0.21) {
      activeChapter = 1;
    }
    chapterDots.forEach((dot, i) => {
      dot.classList.toggle('is-active', i === activeChapter);
    });

    // Clear manual Act 2 disconnect override once user scrolls into another act
    if (p < 0.16 || p > 0.45) {
      engine.resetSnapOverride();
    }

    // ================================================================
    // ACT 1: Arrival Headline & CTA (0.00 -> 0.095)
    // ================================================================
    const a1Out = smoothstep(0.042, 0.098, p);
    const a1Alpha = 1 - a1Out;
    setLayerVisible(act1Layer, a1Alpha);
    if (act1Copy && a1Alpha > 0.01) {
      act1Copy.style.transform = `translate3d(0, ${(a1Out * -44).toFixed(1)}px, 0) scale(${(1 - a1Out * 0.05).toFixed(3)})`;
    }

    // ================================================================
    // ACT 2: DSH Workstation <-> Magnetic Bridge <-> Portable (0.20 -> 0.43)
    // ================================================================
    const a2In = smoothstep(0.195, 0.245, p);
    const a2Out = smoothstep(0.39, 0.435, p);
    const a2Alpha = a2In * (1 - a2Out);
    setLayerVisible(act2Layer, a2Alpha);

    const isDisc = engine.isDisconnected(p);
    updateDisconnectUI(isDisc);

    if (a2Alpha > 0.01) {
      const enterSlide = (1 - easeOutCubic(a2In));
      const exitScale = 1 - a2Out * 0.08;
      const standT = isDisc ? clamp(Math.max(smoothstep(0.305, 0.375, p), lastDisconnectDom ? 1 : 0), 0, 1) : 0;
      const snapFocus = isDisc ? (p > 0.305 ? smoothstep(0.305, 0.38, p) : 1) : 0;

      if (act2Header) {
        act2Header.style.transform = `translate3d(0, ${(enterSlide * 26 - a2Out * 24).toFixed(1)}px, 0)`;
      }
      if (act2Desktop) {
        const dx = isMobile
          ? 0
          : (-enterSlide * 110 - snapFocus * 72);
        const dy = isMobile
          ? (-enterSlide * 40 - snapFocus * 58)
          : (snapFocus * 18);
        const sc = isMobile
          ? (1 - snapFocus * 0.16) * exitScale
          : (1 - snapFocus * 0.16) * exitScale;
        act2Desktop.style.transform = `translate3d(${dx.toFixed(1)}px, ${dy.toFixed(1)}px, 0) scale(${sc.toFixed(3)})`;
        act2Desktop.style.opacity = clamp((1 - snapFocus * 0.62) * a2Alpha, 0, 1).toFixed(3);
      }
      if (act2Portable) {
        // Compute exact dead-center shift relative to the arena so the freed device locks cleanly inside the orbital halo
        const arena = act2Portable.parentElement;
        const centerShiftX = arena
          ? (arena.clientWidth * 0.5 - (act2Portable.offsetLeft + act2Portable.offsetWidth * 0.5))
          : -w * 0.25;
        const centerShiftY = arena
          ? (arena.clientHeight * 0.5 - (act2Portable.offsetTop + act2Portable.offsetHeight * 0.5))
          : -h * 0.14;
        const px = isMobile ? 0 : (enterSlide * 110 + snapFocus * centerShiftX);
        const py = isMobile ? (enterSlide * 40 + snapFocus * centerShiftY) : 0;
        const sc = (1 + snapFocus * (isMobile ? 0.05 : 0.12)) * exitScale;
        act2Portable.style.transform = `translate3d(${px.toFixed(1)}px, ${py.toFixed(1)}px, 0) scale(${sc.toFixed(3)})`;
        act2Portable.style.opacity = clamp(a2Alpha, 0, 1).toFixed(3);
      }
      if (act2Clasp) {
        const claspScale = isDisc ? lerp(1.18, 0.92, clamp(standT, 0, 1)) : 1;
        act2Clasp.style.transform = `translate3d(-50%, -50%, 0) scale(${claspScale.toFixed(3)})`;
        act2Clasp.style.opacity = (a2Alpha * (isDisc ? (isMobile ? 0.15 : 0.28) : 1)).toFixed(3);
      }
    }

    // ================================================================
    // ACT 3: Legacy Tool Clutter -> Vortex -> 4 Boutique Mini-Apps (0.41 -> 0.64)
    // ================================================================
    const a3In = smoothstep(0.41, 0.445, p);
    const a3Out = smoothstep(0.595, 0.635, p);
    const a3Alpha = a3In * (1 - a3Out);
    setLayerVisible(act3Layer, a3Alpha);

    if (a3Alpha > 0.01) {
      // Phase A: Clutter visible & spiraling into center vortex
      const pullT = smoothstep(0.455, 0.525, p);
      const clutterAlpha = a3In * (1 - smoothstep(0.505, 0.535, p));
      if (act3HeaderA) {
        const ha = a3In * (1 - smoothstep(0.495, 0.525, p));
        act3HeaderA.style.opacity = ha.toFixed(3);
        act3HeaderA.style.transform = `translate3d(0, ${((1 - a3In) * 24 - pullT * 28).toFixed(1)}px, 0)`;
      }
      if (act3Clutter) {
        act3Clutter.style.opacity = clutterAlpha.toFixed(3);
        if (clutterAlpha > 0.01) {
          for (let i = 0; i < clutterSpecs.length; i += 1) {
            const sp = clutterSpecs[i];
            const localPull = clamp((pullT - sp.delay) / (1 - sp.delay), 0, 1);
            const e = easeInOutCubic(localPull);
            const bob = Math.sin(timeSec * 1.4 + sp.bobPhase) * 6 * (1 - e);
            const angleOffset = e * 2.1 * sp.spin;
            const ox = sp.baseX * w * (1 - e);
            const oy = sp.baseY * h * (1 - e) + bob;
            const rx = ox * Math.cos(angleOffset) - oy * Math.sin(angleOffset);
            const ry = ox * Math.sin(angleOffset) + oy * Math.cos(angleOffset);
            const sc = 1 - e * 0.88;
            const rot = sp.rot + e * 210 * sp.spin;
            sp.el.style.transform = `translate3d(${rx.toFixed(1)}px, ${ry.toFixed(1)}px, 0) rotate(${rot.toFixed(1)}deg) scale(${sc.toFixed(3)})`;
          }
        }
      }

      // Phase B: 4 Independent-App-Grade Boutique Mini-Apps bloom out!
      const showT = smoothstep(0.515, 0.562, p);
      const showAlpha = showT * (1 - a3Out);
      if (act3HeaderB) {
        act3HeaderB.style.opacity = showAlpha.toFixed(3);
        act3HeaderB.style.transform = `translate3d(0, ${((1 - showT) * 28 - a3Out * 20).toFixed(1)}px, 0)`;
      }
      if (act3Showcase) {
        act3Showcase.style.opacity = showAlpha.toFixed(3);
        act3Showcase.style.pointerEvents = showAlpha > 0.45 ? 'auto' : 'none';
        miniCards.forEach((card, i) => {
          const delay = i * 0.08;
          const cardT = easeOutCubic(clamp((showT - delay) / (1 - delay), 0, 1));
          const spreadFactor = 1 - cardT;
          const dx = (i - 1.5) * -48 * spreadFactor;
          const dy = 48 * spreadFactor + a3Out * -26;
          const sc = lerp(0.76, 1, cardT) * (1 - a3Out * 0.06);
          const isSpot = manualMiniAppHighlight && i === selectedMiniAppIdx;
          card.style.transform = `translate3d(${dx.toFixed(1)}px, ${dy.toFixed(1)}px, 0) scale(${(isSpot ? sc * 1.04 : sc).toFixed(3)})`;
          card.classList.toggle('is-spotlight', isSpot);
        });
      }
      if (act3Creator) {
        act3Creator.style.opacity = showAlpha.toFixed(3);
        act3Creator.style.pointerEvents = showAlpha > 0.45 ? 'auto' : 'none';
        act3Creator.style.transform = `translate3d(0, ${((1 - showT) * 24).toFixed(1)}px, 0)`;
      }
    }

    // ================================================================
    // ACT 4: 3 Full-Screen Focused Workspace Panes (0.61 -> 0.80)
    // ================================================================
    const a4In = smoothstep(0.615, 0.648, p);
    const a4Out = smoothstep(0.778, 0.812, p);
    const a4Alpha = a4In * (1 - a4Out);
    setLayerVisible(act4Layer, a4Alpha);

    if (a4Alpha > 0.01) {
      let autoSub = 0;
      if (p >= 0.728) autoSub = 2;
      else if (p >= 0.674) autoSub = 1;
      const activeSub = manualAct4Tab !== null ? manualAct4Tab : autoSub;

      if (act4Header) {
        act4Header.style.transform = `translate3d(0, ${((1 - a4In) * 22 - a4Out * 22).toFixed(1)}px, 0)`;
      }

      act4Tabs.forEach((tab, i) => {
        tab.classList.toggle('is-active', i === activeSub);
        tab.setAttribute('aria-selected', i === activeSub ? 'true' : 'false');
      });

      act4Panes.forEach((pane, i) => {
        const isCurrent = i === activeSub;
        const offsetDir = i < activeSub ? -1 : i > activeSub ? 1 : 0;
        pane.classList.toggle('is-current', isCurrent);
        pane.style.opacity = isCurrent ? '1' : '0';
        pane.style.pointerEvents = isCurrent && a4Alpha > 0.45 ? 'auto' : 'none';
        const tx = isCurrent ? 0 : offsetDir * 56;
        const sc = isCurrent ? 1 - a4Out * 0.06 : 0.94;
        pane.style.transform = `translate3d(${tx}px, ${((1 - a4In) * 26).toFixed(1)}px, 0) scale(${sc.toFixed(3)})`;
      });
    } else if (manualAct4Tab !== null) {
      manualAct4Tab = null;
    }

    // ================================================================
    // ACT 5: Convergence -> Real Logo -> Clicks into Sculpted Phone (0.79 -> 1.00)
    // ================================================================
    const a5In = smoothstep(0.79, 0.83, p);
    setLayerVisible(act5Layer, a5In);

    if (a5In > 0.01) {
      // Phase headline fades out once phone rises (keep -50% horizontal centering!)
      if (act5Header) {
        const hAlpha = smoothstep(0.80, 0.84, p) * (1 - smoothstep(0.905, 0.935, p));
        act5Header.style.opacity = hAlpha.toFixed(3);
        act5Header.style.transform = `translate3d(-50%, ${((1 - smoothstep(0.80, 0.84, p)) * 22).toFixed(1)}px, 0)`;
      }

      // Dedicated sharp foreground flying Logo arcing IN FRONT of phone screen on 3D parabola
      if (act5FlyingLogo) {
        const diveT = smoothstep(0.904, 0.968, p);
        const flyVis = smoothstep(0.896, 0.912, p) * (1 - smoothstep(0.964, 0.978, p));
        const startSz = Math.min(isMobile ? 195 : 265, Math.min(w, h) * 0.32);
        const targetSz = isMobile ? 70 : 86;
        const startY = -h * 0.045;
        const endY = -18;
        const e = easeInOutCubic(diveT);
        const curSz = lerp(startSz, targetSz, e);
        const curX = Math.sin(diveT * Math.PI) * (isMobile ? 22 : 68);
        const curY = lerp(startY, endY, e) - Math.sin(diveT * Math.PI) * (isMobile ? 70 : 112);
        const tiltDeg = Math.sin(diveT * Math.PI) * 14;
        act5FlyingLogo.style.opacity = flyVis.toFixed(3);
        act5FlyingLogo.style.transform = `translate3d(calc(-50% + ${curX.toFixed(1)}px), calc(-50% + ${curY.toFixed(1)}px), 0) scale(${(curSz / 180).toFixed(3)}) rotate(${tiltDeg.toFixed(1)}deg)`;
      }

      // Minimal sculpted smartphone glides up from depth right beneath the converging Logo
      const phoneRise = easeOutCubic(smoothstep(0.885, 0.945, p));
      const landImpact = Math.sin(clamp((p - 0.962) / 0.032, 0, 1) * Math.PI);
      const phoneBounceY = landImpact * 11;
      const phoneAlpha = smoothstep(0.885, 0.925, p);

      if (act5Phone) {
        const py = (1 - phoneRise) * (isMobile ? 210 : 280) + phoneBounceY;
        const rotX = (1 - phoneRise) * 16;
        const sc = lerp(0.84, 1.0, phoneRise) - landImpact * 0.025;
        act5Phone.style.opacity = phoneAlpha.toFixed(3);
        act5Phone.style.transform = `translate3d(-50%, calc(-50% + ${py.toFixed(1)}px), 0) perspective(1100px) rotateX(${rotX.toFixed(2)}deg) scale(${sc.toFixed(3)})`;
      }

      // Screen wake glow illuminates gently the moment Logo clicks inside!
      const wakeT = smoothstep(0.955, 0.985, p);
      if (act5ScreenGlow) {
        act5ScreenGlow.style.opacity = wakeT.toFixed(3);
      }

      // Real GrassBag App Icon clicks into place as the sole home icon
      if (act5AppIcon) {
        const iconOn = smoothstep(0.958, 0.976, p);
        const iconPop = iconOn > 0 ? lerp(0.88, 1.0, easeOutCubic(iconOn)) + landImpact * 0.06 : 0.8;
        act5AppIcon.style.opacity = iconOn.toFixed(3);
        act5AppIcon.style.transform = `scale(${iconPop.toFixed(3)})`;
      }

      // Closing iconic headline: "一个 GrassBag，就够了。"
      if (act5Outro) {
        const outroT = easeOutCubic(smoothstep(0.955, 0.988, p));
        act5Outro.style.opacity = outroT.toFixed(3);
        act5Outro.style.transform = `translate3d(-50%, ${((1 - outroT) * 26).toFixed(1)}px, 0)`;
      }
    }
  }

  function frame(ts) {
    const dt = Math.min(0.05, Math.max(0.001, (ts - lastTs) / 1000));
    lastTs = ts;

    targetP = computeScrollProgress();
    if (reduceMotion) {
      smoothP = targetP;
      smoothPX = pointerX;
      smoothPY = pointerY;
    } else {
      // Smooth critically damped scroll scrubbing: buttery on wheel/trackpad, settles ~99% in <380ms
      const k = 12.2;
      const factor = 1 - Math.exp(-dt * k);
      smoothP += (targetP - smoothP) * factor;
      if (Math.abs(targetP - smoothP) < 0.00015) smoothP = targetP;

      const pk = 1 - Math.exp(-dt * 8.0);
      smoothPX += (pointerX - smoothPX) * pk;
      smoothPY += (pointerY - smoothPY) * pk;
    }

    const timeSec = ts / 1000;
    engine.render({
      p: smoothP,
      pointerX: smoothPX,
      pointerY: smoothPY,
    });
    updateDOM(smoothP, timeSec);

    requestAnimationFrame(frame);
  }

  // Interactive Act 2 SNAP / Reconnect button
  if (act2ActionBtn) {
    act2ActionBtn.addEventListener('click', () => {
      const nextDisc = !engine.isDisconnected(smoothP);
      engine.triggerSnapFeedback(nextDisc);
      updateDisconnectUI(nextDisc);
    });
  }

  // Interactive Act 3 One-Sentence Creator Bar & Mini-App Demos
  function activateMiniApp(idx, msg) {
    selectedMiniAppIdx = idx;
    manualMiniAppHighlight = true;
    miniCards.forEach((c, i) => {
      c.classList.toggle('is-spotlight', i === idx);
      if (i === idx) {
        c.classList.remove('is-building');
        void c.offsetWidth;
        c.classList.add('is-building');
      }
    });
    promptChips.forEach((chip, i) => chip.classList.toggle('is-active', i === idx));
    if (creatorToast && msg) {
      creatorToast.textContent = msg;
      creatorToast.classList.add('is-visible');
      clearTimeout(activateMiniApp._t);
      activateMiniApp._t = setTimeout(() => creatorToast.classList.remove('is-visible'), 2800);
    }
  }

  promptChips.forEach((chip, i) => {
    chip.addEventListener('click', () => {
      const prompt = chip.dataset.prompt || chip.textContent.trim();
      if (creatorInput) creatorInput.value = prompt;
      activateMiniApp(i, `已即时构建「${chip.dataset.app || '精品小程序'}」`);
    });
  });

  if (creatorBuildBtn && creatorInput) {
    const runCreate = () => {
      const txt = creatorInput.value.trim();
      if (!txt) {
        activateMiniApp((selectedMiniAppIdx + 1) % miniCards.length, '已切换预览下一款小程序');
        return;
      }
      let targetIdx = 0;
      if (/书|读|摘|笔记|金句/.test(txt)) targetIdx = 1;
      else if (/习惯|打卡|早睡|运动|连胜/.test(txt)) targetIdx = 2;
      else if (/账|花|钱|预算|消费/.test(txt)) targetIdx = 3;
      const names = ['澄息 · 番茄专注', '拾页 · 书摘卡片', '脉搏 · 习惯打卡', '微账 · 极简记账'];
      activateMiniApp(targetIdx, `已生成：${names[targetIdx]}`);
    };
    creatorBuildBtn.addEventListener('click', runCreate);
    creatorInput.addEventListener('keydown', (e) => {
      if (e.key === 'Enter') {
        e.preventDefault();
        runCreate();
      }
    });
  }

  // Mini-App #1 live focus timer toggle
  const focusBtn = document.getElementById('mini-focus-toggle');
  const focusTime = document.getElementById('mini-focus-clock');
  const focusRing = document.getElementById('mini-focus-ring');
  if (focusBtn && focusTime) {
    let timerRunning = false;
    let remaining = 25 * 60;
    let timerId = null;
    focusBtn.addEventListener('click', (e) => {
      e.stopPropagation();
      timerRunning = !timerRunning;
      focusBtn.textContent = timerRunning ? '暂停专注' : '继续专注';
      if (timerRunning) {
        timerId = setInterval(() => {
          remaining = Math.max(0, remaining - 1);
          const mm = String(Math.floor(remaining / 60)).padStart(2, '0');
          const ss = String(remaining % 60).padStart(2, '0');
          focusTime.textContent = `${mm}:${ss}`;
          if (focusRing) {
            const prog = remaining / (25 * 60);
            focusRing.style.strokeDashoffset = String((1 - prog) * 264);
          }
        }, 1000);
      } else {
        clearInterval(timerId);
      }
    });
  }

  // Mini-App #2 quote switcher
  const quotes = [
    { text: '秩序不是把东西藏起来，而是让每次伸手都恰到好处。', src: '《工具与手艺》· P.42' },
    { text: '好工具从不催促你，只在你需要的那一刻安静就位。', src: '《器物笔记》· P.118' },
    { text: '删去多余的壳，留下的才是值得反复打开的日常。', src: '《减法练习》· P.73' },
  ];
  let qIdx = 0;
  const quoteBtn = document.getElementById('mini-quote-next');
  const quoteText = document.getElementById('mini-quote-text');
  const quoteSrc = document.getElementById('mini-quote-src');
  if (quoteBtn && quoteText && quoteSrc) {
    quoteBtn.addEventListener('click', (e) => {
      e.stopPropagation();
      qIdx = (qIdx + 1) % quotes.length;
      quoteText.textContent = quotes[qIdx].text;
      quoteSrc.textContent = quotes[qIdx].src;
    });
  }

  // Mini-App #3 habit dot toggles
  const habitDots = Array.from(document.querySelectorAll('.habit-dot'));
  const habitStreak = document.getElementById('mini-habit-streak');
  habitDots.forEach((dot) => {
    dot.addEventListener('click', (e) => {
      e.stopPropagation();
      dot.classList.toggle('is-done');
      if (habitStreak) {
        const doneCount = habitDots.filter((d) => d.classList.contains('is-done')).length;
        habitStreak.textContent = `已完成 ${doneCount} 格`;
      }
    });
  });

  // Mini-App #4 quick expense add
  const expenseBtn = document.getElementById('mini-expense-add');
  const expenseTotal = document.getElementById('mini-expense-total');
  let balance = 4280;
  if (expenseBtn && expenseTotal) {
    expenseBtn.addEventListener('click', (e) => {
      e.stopPropagation();
      balance += 18;
      expenseTotal.textContent = `¥${balance.toLocaleString('en-US')}.00`;
    });
  }

  // Act 4 switcher tabs
  act4Tabs.forEach((tab, i) => {
    tab.addEventListener('click', () => {
      manualAct4Tab = i;
      updateDOM(smoothP, performance.now() / 1000);
    });
  });

  // Chapter rail jump navigation
  const chapterAnchors = [0.0, 0.285, 0.565, 0.695, 0.985, 1.0];
  chapterDots.forEach((dot, i) => {
    dot.addEventListener('click', () => {
      if (i === 5) {
        const dl = document.getElementById('downloads');
        if (dl) dl.scrollIntoView({ behavior: 'smooth' });
        return;
      }
      const scrollable = Math.max(1, theater.offsetHeight - window.innerHeight);
      const y = theater.offsetTop + scrollable * chapterAnchors[i];
      window.scrollTo({ top: y, behavior: 'smooth' });
    });
  });

  // Nav anchor smooth jumping directly into exact film keyframes
  document.querySelectorAll('[data-film-jump]').forEach((link) => {
    link.addEventListener('click', (e) => {
      const val = parseFloat(link.dataset.filmJump);
      if (!Number.isFinite(val)) return;
      e.preventDefault();
      const scrollable = Math.max(1, theater.offsetHeight - window.innerHeight);
      window.scrollTo({ top: theater.offsetTop + scrollable * val, behavior: 'smooth' });
    });
  });

  // Clear manual Act 4 tab when scrolling meaningfully
  window.addEventListener('scroll', () => {
    const now = performance.now();
    if (now - lastUserScrollTs > 120) {
      manualAct4Tab = null;
    }
    lastUserScrollTs = now;
  }, { passive: true });

  window.addEventListener('resize', () => {
    engine.resize();
  }, { passive: true });

  window.addEventListener('pointermove', (e) => {
    pointerX = e.clientX / Math.max(1, window.innerWidth);
    pointerY = e.clientY / Math.max(1, window.innerHeight);
  }, { passive: true });

  document.addEventListener('gb-theme-change', (e) => {
    engine.setTheme(e.detail && e.detail.theme === 'light' ? 'light' : 'dark');
  });

  // Safe read-only diagnostic helper for deterministic storyboard verification
  window.__gbScrollToProgress = function (prog) {
    const clamped = clamp(Number(prog) || 0, 0, 1);
    const scrollable = Math.max(1, theater.offsetHeight - window.innerHeight);
    window.scrollTo({ top: theater.offsetTop + scrollable * clamped, behavior: 'instant' });
    targetP = clamped;
    smoothP = clamped;
    engine.resetSnapOverride();
    engine.render({ p: smoothP, pointerX: 0.5, pointerY: 0.4 });
    updateDOM(smoothP, performance.now() / 1000);
  };

  requestAnimationFrame(frame);
})();
