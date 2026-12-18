/* ==========================================================================
   GrassBag Showcase v10 — Single Damped-Scroll Choreography Timeline
   Pure GPU transform / opacity · Zero Canvas 2D · Zero particles
   ========================================================================== */

(() => {
  'use strict';

  const clamp = (v, min = 0, max = 1) => (v < min ? min : v > max ? max : v);
  const lerp = (a, b, t) => a + (b - a) * t;
  const smoothstep = (edge0, edge1, x) => {
    const t = clamp((x - edge0) / (edge1 - edge0));
    return t * t * (3 - 2 * t);
  };
  const easeOutCubic = (t) => 1 - Math.pow(1 - clamp(t), 3);
  const easeInOutCubic = (t) => {
    const x = clamp(t);
    return x < 0.5 ? 4 * x * x * x : 1 - Math.pow(-2 * x + 2, 3) / 2;
  };
  const easeOutBackSubtle = (t) => {
    const x = clamp(t);
    const c1 = 0.85;
    const c3 = c1 + 1;
    return 1 + c3 * Math.pow(x - 1, 3) + c1 * Math.pow(x - 1, 2);
  };

  // Cluttered utility scatter coordinates (relative to center of .miniapps-stage)
  // Carefully balanced to leave generous air around headline & center Logo
  const CLUTTER_LAYOUT = [
    { x: -460, y: -135, r: -7 },
    { x: -310, y: -165, r: 4 },
    { x: -155, y: -150, r: -3 },
    { x: 155,  y: -155, r: 5 },
    { x: 320,  y: -160, r: -5 },
    { x: 465,  y: -120, r: 8 },
    { x: -485, y: 10,   r: 6 },
    { x: -340, y: -10,  r: -4 },
    { x: 345,  y: -15,  r: 5 },
    { x: 485,  y: 25,   r: -6 },
    { x: -430, y: 150,  r: -5 },
    { x: -245, y: 145,  r: 6 },
    { x: 245,  y: 148,  r: -4 },
    { x: 430,  y: 142,  r: 5 },
  ];

  // Mobile scatter layout (390px compact framing, zero horizontal overflow)
  const CLUTTER_LAYOUT_MOBILE = [
    { x: -118, y: -132, r: -6 },
    { x: 0,    y: -154, r: 3 },
    { x: 118,  y: -128, r: 6 },
    { x: -126, y: -42,  r: 5 },
    { x: 124,  y: -44,  r: -5 },
    { x: -120, y: 46,   r: -4 },
    { x: 122,  y: 44,   r: 5 },
    { x: -110, y: 132,  r: 6 },
    { x: 0,    y: 146,  r: -3 },
    { x: 112,  y: 130,  r: -5 },
    { x: -58,  y: -90,  r: -4 },
    { x: 60,   y: -92,  r: 4 },
    { x: -58,  y: 94,   r: 3 },
    { x: 60,   y: 96,   r: -4 },
  ];

  // Act 5 miniature card orbit positions
  const GATHER_LAYOUT = [
    { x: -340, y: -125, r: -6 },
    { x: -185, y: -185, r: 4 },
    { x: 185,  y: -182, r: -5 },
    { x: 345,  y: -110, r: 7 },
    { x: -325, y: 88,   r: 5 },
    { x: 0,    y: 175,  r: -2 },
    { x: 330,  y: 92,   r: -6 },
  ];

  const GATHER_LAYOUT_MOBILE = [
    { x: -112, y: -132, r: -6 },
    { x: 0,    y: -168, r: 3 },
    { x: 114,  y: -128, r: 5 },
    { x: -120, y: -18,  r: -4 },
    { x: 120,  y: -16,  r: 4 },
    { x: -94,  y: 108,  r: 5 },
    { x: 96,   y: 110,  r: -5 },
  ];

  const prefersReducedMotion =
    window.matchMedia && window.matchMedia('(prefers-reduced-motion: reduce)').matches;

  const nav = document.getElementById('siteNav');
  const navLinks = Array.from(document.querySelectorAll('.nav-links a'));

  // Sections
  const secHero = document.getElementById('hero');
  const secHandoff = document.getElementById('act-handoff');
  const secMini = document.getElementById('act-miniapps');
  const secWb = document.getElementById('act-workbench');
  const secFinale = document.getElementById('act-finale');

  // Act 1 refs
  const heroCyclo = secHero?.querySelector('.hero-cyclorama');
  const heroLogo = document.getElementById('heroLogo');
  const heroCopy = document.getElementById('heroCopy');
  const scrollCue = document.getElementById('scrollCue');

  // Act 2 refs
  const handoffTitleConn = document.getElementById('handoffTitleConn');
  const handoffTitleSolo = document.getElementById('handoffTitleSolo');
  const handoffLaptop = document.getElementById('handoffLaptop');
  const handoffPhone = document.getElementById('handoffPhone');
  const claspBridge = document.getElementById('claspBridge');
  const claspHalfLeft = document.getElementById('claspHalfLeft');
  const claspHalfRight = document.getElementById('claspHalfRight');
  const claspLineLeft = document.getElementById('claspLineLeft');
  const claspLineRight = document.getElementById('claspLineRight');
  const claspSeam = document.getElementById('claspSeam');
  const claspCaption = document.getElementById('claspCaption');
  const laptopSyncBadge = document.getElementById('laptopSyncBadge');
  const phoneModePill = document.getElementById('phoneModePill');
  const phoneModeText = document.getElementById('phoneModeText');
  const phoneRunMeta = document.getElementById('phoneRunMeta');
  const phoneTaskBar = document.getElementById('phoneTaskBar');
  const phoneTaskPct = document.getElementById('phoneTaskPct');
  const phoneSoloMsg = document.getElementById('phoneSoloMsg');
  const claspToggle = document.getElementById('claspToggle');
  const claspToggleLabel = document.getElementById('claspToggleLabel');

  // Act 3 refs
  const miniTitleClutter = document.getElementById('miniTitleClutter');
  const miniTitleClean = document.getElementById('miniTitleClean');
  const miniLead = document.getElementById('miniLead');
  const clutterChips = Array.from(document.querySelectorAll('.clutter-chip'));
  const miniCenterLogo = document.getElementById('miniCenterLogo');
  const miniGallery = document.getElementById('miniappsGallery');
  const maCards = Array.from(document.querySelectorAll('.ma-card'));
  const creatorDock = document.getElementById('creatorDock');

  // Act 5 refs
  const finaleHeader = document.getElementById('finaleHeader');
  const gatherCards = Array.from(document.querySelectorAll('.g-card'));
  const finalePhone = document.getElementById('finalePhone');
  const finaleLogoFlight = document.getElementById('finaleLogoFlight');
  const finaleOutro = document.getElementById('finaleOutro');
  const wpAppLabel = document.getElementById('wpAppLabel');

  // State
  let targetY = window.scrollY;
  let currentY = window.scrollY;
  let rafId = null;

  // Interactive clasp override (smooth damped value 0 = connected, 1 = disconnected)
  let claspOverrideActive = false;
  let claspOverrideTarget = 0;
  let claspOverrideVal = 0;
  let lastHandoffSolo = null;

  // Workbench scroll sync state
  let wbManualLockUntil = 0;
  let onWbAutoTab = null;

  function sectionProgress(el, y) {
    if (!el) return 0;
    const rect = el.getBoundingClientRect();
    const docTop = rect.top + window.scrollY;
    const travel = Math.max(1, el.offsetHeight - window.innerHeight);
    return clamp((y - docTop) / travel);
  }

  function applyHero(p) {
    if (!secHero) return;
    const fade = smoothstep(0.0, 0.88, p);
    if (heroCyclo) {
      heroCyclo.style.transform = `translate3d(0, ${(p * 34).toFixed(2)}px, 0) scale(${(1 + p * 0.035).toFixed(4)})`;
    }
    if (heroLogo) {
      heroLogo.style.transform = `translate3d(0, ${(-fade * 28).toFixed(2)}px, 0) scale(${(1 - fade * 0.09).toFixed(4)})`;
      heroLogo.style.opacity = (1 - smoothstep(0.18, 0.92, p)).toFixed(3);
    }
    if (heroCopy) {
      heroCopy.style.transform = `translate3d(0, ${(-fade * 38).toFixed(2)}px, 0)`;
      heroCopy.style.opacity = (1 - smoothstep(0.08, 0.84, p)).toFixed(3);
    }
    if (scrollCue) {
      scrollCue.style.opacity = (1 - smoothstep(0.0, 0.35, p)).toFixed(3);
      scrollCue.style.transform = `translate3d(-50%, ${(p * 14).toFixed(2)}px, 0)`;
    }
  }

  function applyHandoff(scrollP, dt) {
    if (!secHandoff) return;

    // Smooth interactive override if user clicked the clasp toggle button
    let effectiveP = scrollP;
    if (claspOverrideActive) {
      const k = prefersReducedMotion ? 1 : clamp(dt * 8.5, 0.08, 1);
      claspOverrideVal = lerp(claspOverrideVal, claspOverrideTarget, k);
      effectiveP = claspOverrideTarget === 1
        ? lerp(0.24, 0.86, claspOverrideVal)
        : lerp(0.86, 0.22, 1 - claspOverrideVal);
    }

    const isMobile = window.innerWidth <= 720;

    // Phase breakdown:
    // 0.00 - 0.42 connected
    // 0.42 - 0.56 crisp tactile "咔吧" disconnect
    // 0.56 - 1.00 solo off-host centered
    const snapT = smoothstep(0.42, 0.55, effectiveP);
    const snapSpring = easeOutBackSubtle(smoothstep(0.43, 0.58, effectiveP));
    const soloT = easeInOutCubic(smoothstep(0.54, 0.92, effectiveP));

    // Headline sequential dip (ZERO text overlap at snap moment!)
    const titleOut = smoothstep(0.39, 0.455, effectiveP);
    const titleIn = smoothstep(0.505, 0.575, effectiveP);
    if (handoffTitleConn) {
      handoffTitleConn.style.opacity = (1 - titleOut).toFixed(3);
      handoffTitleConn.style.transform = `translate3d(0, ${(-titleOut * 12).toFixed(2)}px, 0)`;
    }
    if (handoffTitleSolo) {
      handoffTitleSolo.style.opacity = titleIn.toFixed(3);
      handoffTitleSolo.style.transform = `translate3d(0, ${((1 - titleIn) * 12).toFixed(2)}px, 0)`;
    }

    // Physical recoil during the snap moment (0..1..0 peak at 0.49)
    const recoilPulse = Math.sin(clamp((effectiveP - 0.43) / 0.14) * Math.PI);

    // Measure exact distance to shift phone from its flex slot to dead optical center
    const pairEl = document.getElementById('hardwarePair');
    if (handoffLaptop && handoffPhone && pairEl) {
      if (isMobile) {
        const lapShiftY = -soloT * 96 - recoilPulse * 6;
        const phoneShiftY = -soloT * 130 + recoilPulse * 6;
        // Phone image optical body center x is 44.38% vs flex 50% (+5.62% right correction)
        const phoneWidth = handoffPhone.offsetWidth || 190;
        const opticalFixX = soloT * phoneWidth * 0.056;

        handoffLaptop.style.transform = `translate3d(0, ${lapShiftY.toFixed(2)}px, 0) scale(${(1 - soloT * 0.16).toFixed(4)})`;
        handoffLaptop.style.opacity = (1 - smoothstep(0.54, 0.82, effectiveP)).toFixed(3);

        handoffPhone.style.transform = `translate3d(${opticalFixX.toFixed(2)}px, ${phoneShiftY.toFixed(2)}px, 0) scale(${(1 + soloT * 0.22).toFixed(4)})`;
      } else {
        const pairWidth = pairEl.offsetWidth || 980;
        const phoneWidth = handoffPhone.offsetWidth || 260;
        const lapWidth = handoffLaptop.offsetWidth || 560;
        const bridgeWidth = claspBridge?.offsetWidth || 110;
        const totalW = lapWidth + bridgeWidth + phoneWidth;
        // Phone center x in un-transformed flex row relative to pair center:
        const phoneSlotLeft = (pairWidth - totalW) * 0.5 + lapWidth + bridgeWidth;
        // Exact visual phone screen/body center inside 516px image is 44.38%
        const phoneVisualCenter = phoneSlotLeft + phoneWidth * 0.4438;
        const deltaToCenterX = pairWidth * 0.5 - phoneVisualCenter;

        const lapX = -recoilPulse * 14 - soloT * 140;
        const lapScale = 1 - soloT * 0.14;
        const lapOpacity = 1 - smoothstep(0.55, 0.86, effectiveP);

        const phoneX = recoilPulse * 12 + soloT * deltaToCenterX;
        const phoneScale = 1 + soloT * 0.18;

        handoffLaptop.style.transform = `translate3d(${lapX.toFixed(2)}px, 0, 0) scale(${lapScale.toFixed(4)})`;
        handoffLaptop.style.opacity = lapOpacity.toFixed(3);

        handoffPhone.style.transform = `translate3d(${phoneX.toFixed(2)}px, 0, 0) scale(${phoneScale.toFixed(4)})`;
      }
    }

    // Precision silver magnetic clasp separation
    const sepDist = snapSpring * 22;
    if (claspHalfLeft) {
      claspHalfLeft.style.transform = `translate3d(${(-sepDist).toFixed(2)}px, 0, 0)`;
    }
    if (claspHalfRight) {
      claspHalfRight.style.transform = `translate3d(${sepDist.toFixed(2)}px, 0, 0)`;
    }
    if (claspLineLeft) {
      claspLineLeft.style.transform = `scaleX(${(1 - snapT * 0.9).toFixed(3)})`;
      claspLineLeft.style.opacity = (1 - snapT).toFixed(3);
    }
    if (claspLineRight) {
      claspLineRight.style.transform = `scaleX(${(1 - snapT * 0.9).toFixed(3)})`;
      claspLineRight.style.opacity = (1 - snapT).toFixed(3);
    }
    if (claspSeam) {
      const seamVis = Math.sin(clamp((effectiveP - 0.43) / 0.14) * Math.PI);
      claspSeam.style.opacity = (seamVis * 0.9).toFixed(3);
      claspSeam.style.transform = `scaleY(${(0.4 + seamVis * 0.85).toFixed(3)})`;
    }
    if (claspBridge) {
      claspBridge.style.opacity = (1 - smoothstep(0.55, 0.72, effectiveP)).toFixed(3);
    }

    // Live UI task progress continues smoothly past disconnect!
    const pct = Math.round(lerp(56, 94, clamp(effectiveP)));
    if (phoneTaskBar) phoneTaskBar.style.width = `${pct}%`;
    if (phoneTaskPct) phoneTaskPct.textContent = `${pct}%`;

    const isSolo = effectiveP >= 0.48;
    if (isSolo !== lastHandoffSolo) {
      lastHandoffSolo = isSolo;
      if (phoneModePill) {
        phoneModePill.classList.toggle('is-connected', !isSolo);
        phoneModePill.classList.toggle('is-solo', isSolo);
      }
      if (phoneModeText) {
        phoneModeText.textContent = isSolo ? '已离机 · 本机独立运行' : '已连接电脑 · 共享工作区';
      }
      if (phoneRunMeta) {
        phoneRunMeta.textContent = isSolo ? '本机容器接管 · 零中断' : '同步执行 · 主工作区';
      }
      if (phoneSoloMsg) {
        phoneSoloMsg.classList.toggle('is-visible', isSolo);
      }
      if (laptopSyncBadge) {
        laptopSyncBadge.textContent = isSolo ? '已安全离机' : '已镜像至手机';
        laptopSyncBadge.classList.toggle('ui-chip--detached', isSolo);
      }
      if (claspCaption) {
        claspCaption.textContent = isSolo ? '咔吧 · 已离机' : '已连接 · 实时镜像';
        claspCaption.classList.toggle('is-solo', isSolo);
      }
      if (claspToggle) {
        claspToggle.setAttribute('aria-pressed', String(isSolo));
        claspToggle.classList.toggle('is-solo', isSolo);
      }
      if (claspToggleLabel) {
        claspToggleLabel.textContent = isSolo ? '重新连接' : '体验断开';
      }
    }
  }

  function applyMiniapps(p) {
    if (!secMini) return;
    const isMobile = window.innerWidth <= 720;
    const layout = isMobile ? CLUTTER_LAYOUT_MOBILE : CLUTTER_LAYOUT;

    // 0.00 - 0.28 clutter field poised
    // 0.28 - 0.54 gather cleanly behind intact centered logo
    // 0.52 - 0.78 4 app-grade mini-app cards bloom open
    const gatherT = easeInOutCubic(smoothstep(0.24, 0.52, p));
    const galleryT = easeOutCubic(smoothstep(0.50, 0.74, p));

    // Title sequential dip (ZERO text overlap during transition)
    const titleOut = smoothstep(0.38, 0.445, p);
    const titleIn = smoothstep(0.49, 0.565, p);
    if (miniTitleClutter) {
      miniTitleClutter.style.opacity = (1 - titleOut).toFixed(3);
      miniTitleClutter.style.transform = `translate3d(0, ${(-titleOut * 12).toFixed(2)}px, 0)`;
    }
    if (miniTitleClean) {
      miniTitleClean.style.opacity = titleIn.toFixed(3);
      miniTitleClean.style.transform = `translate3d(0, ${((1 - titleIn) * 12).toFixed(2)}px, 0)`;
    }
    if (miniLead) {
      miniLead.style.opacity = smoothstep(0.48, 0.66, p).toFixed(3);
    }

    // Clutter chips glide along subtle curved arcs behind center intact Logo
    clutterChips.forEach((chip, i) => {
      const pos = layout[i % layout.length];
      const stagger = (i % 5) * 0.025;
      const localT = easeInOutCubic(clamp((gatherT - stagger) / (1 - stagger)));
      const arc = Math.sin(localT * Math.PI) * (i % 2 === 0 ? -24 : 24);
      const x = pos.x * (1 - localT);
      const y = pos.y * (1 - localT) + arc;
      const rot = pos.r * (1 - localT);
      const sc = lerp(1, 0.42, localT);
      const op = 1 - smoothstep(0.68, 0.98, localT);
      chip.style.transform = `translate(-50%, -50%) translate3d(${x.toFixed(2)}px, ${y.toFixed(2)}px, 0) rotate(${rot.toFixed(2)}deg) scale(${sc.toFixed(4)})`;
      chip.style.opacity = op.toFixed(3);
    });

    // Intact center Logo appears to receive the chips, then quietly yields to gallery
    if (miniCenterLogo) {
      const enter = easeOutCubic(smoothstep(0.20, 0.36, p));
      const exit = smoothstep(0.50, 0.64, p);
      const pulse = Math.sin(clamp((p - 0.44) / 0.14) * Math.PI) * 0.08;
      const sc = lerp(0.76, 1.0, enter) + pulse - exit * 0.16;
      miniCenterLogo.style.opacity = (enter * (1 - exit)).toFixed(3);
      miniCenterLogo.style.transform = `translate(-50%, -50%) scale(${sc.toFixed(4)})`;
    }

    // Gallery blooms outward from calm scale
    if (miniGallery) {
      miniGallery.style.opacity = galleryT.toFixed(3);
      miniGallery.style.pointerEvents = galleryT > 0.35 ? 'auto' : 'none';
      miniGallery.style.transform = `translate3d(0, ${((1 - galleryT) * 28).toFixed(2)}px, 0)`;
    }
    maCards.forEach((card, idx) => {
      const cT = easeOutCubic(smoothstep(0.50 + idx * 0.035, 0.72 + idx * 0.035, p));
      if (!card.classList.contains('is-spotlight')) {
        card.style.transform = `translate3d(0, ${((1 - cT) * 24).toFixed(2)}px, 0) scale(${lerp(0.92, 1, cT).toFixed(4)})`;
      } else {
        card.style.transform = '';
      }
      card.style.opacity = cT.toFixed(3);
    });

    if (creatorDock) {
      const dockT = smoothstep(0.62, 0.80, p);
      creatorDock.style.opacity = dockT.toFixed(3);
      creatorDock.style.transform = `translate3d(0, ${((1 - dockT) * 18).toFixed(2)}px, 0)`;
      creatorDock.style.pointerEvents = dockT > 0.4 ? 'auto' : 'none';
    }
  }

  function applyWorkbench(p) {
    if (!secWb || !onWbAutoTab) return;
    if (Date.now() < wbManualLockUntil) return;
    if (p < 0.34) onWbAutoTab(0);
    else if (p < 0.68) onWbAutoTab(1);
    else onWbAutoTab(2);
  }

  function applyFinale(p) {
    if (!secFinale) return;
    const isMobile = window.innerWidth <= 720;
    const layout = isMobile ? GATHER_LAYOUT_MOBILE : GATHER_LAYOUT;

    // 0.00 - 0.44: 7 miniature UI cards smoothly gather behind intact centered Logo
    // 0.42 - 0.74: titanium phone rises gracefully into optical center
    // 0.48 - 0.82: intact Logo arcs smoothly down, scaling to authentic home-screen icon size
    // 0.82 - 1.00: calm outro caption settles underneath
    const gatherT = easeInOutCubic(smoothstep(0.06, 0.44, p));
    const phoneRiseT = easeOutCubic(smoothstep(0.40, 0.72, p));
    const logoLandT = easeInOutCubic(smoothstep(0.48, 0.80, p));
    const logoSettleBounce = Math.sin(clamp((p - 0.76) / 0.1) * Math.PI) * 0.035;
    const outroT = easeOutCubic(smoothstep(0.78, 0.94, p));

    if (finaleHeader) {
      const hFade = 1 - smoothstep(0.38, 0.56, p);
      finaleHeader.style.opacity = hFade.toFixed(3);
      finaleHeader.style.transform = `translate3d(-50%, ${(-smoothstep(0.38, 0.56, p) * 20).toFixed(2)}px, 0)`;
    }

    gatherCards.forEach((card, i) => {
      const pos = layout[i % layout.length];
      const arc = Math.sin(gatherT * Math.PI) * (i % 2 === 0 ? -22 : 22);
      const x = pos.x * (1 - gatherT);
      const y = pos.y * (1 - gatherT) + arc;
      const rot = pos.r * (1 - gatherT);
      const sc = lerp(1, 0.45, gatherT);
      const op = 1 - smoothstep(0.68, 0.98, gatherT);
      card.style.transform = `translate(-50%, -50%) translate3d(${x.toFixed(2)}px, ${y.toFixed(2)}px, 0) rotate(${rot.toFixed(2)}deg) scale(${sc.toFixed(4)})`;
      card.style.opacity = op.toFixed(3);
    });

    // Optical center for device-phone.webp (516x900 crop: body center x=42.64%, y=45.33% for screen!)
    let phoneOffsetY = 0;
    let phoneScale = 1;
    let phoneWidth = 300;
    if (finalePhone) {
      phoneWidth = finalePhone.offsetWidth || 300;
      phoneOffsetY = lerp(isMobile ? 160 : 210, isMobile ? -12 : -18, phoneRiseT);
      phoneScale = lerp(0.88, 1.0, phoneRiseT);
      finalePhone.style.opacity = phoneRiseT.toFixed(3);
      // Use -42.64% horizontally to align exact phone SCREEN dead-center!
      finalePhone.style.transform = `translate(-42.64%, -45.33%) translate3d(0, ${phoneOffsetY.toFixed(2)}px, 0) scale(${phoneScale.toFixed(4)})`;
    }

    if (finaleLogoFlight) {
      // Exact screen height is phoneWidth * (900/516) * 0.769; target icon sits cleanly above GrassBag label
      const targetScale = Math.max(0.56, Math.min(0.72, (phoneWidth * 0.235) / 96));
      const sc = lerp(1.04, targetScale, logoLandT) + logoSettleBounce;
      const arcY = -Math.sin(logoLandT * Math.PI) * 52;
      const endY = (isMobile ? -12 : -18) - 8;
      const y = lerp(-8, endY, logoLandT) + arcY;
      finaleLogoFlight.style.opacity = '1';
      finaleLogoFlight.style.transform = `translate(-50%, -50%) translate3d(0, ${y.toFixed(2)}px, 0) scale(${sc.toFixed(4)})`;
    }

    if (wpAppLabel) {
      wpAppLabel.classList.toggle('is-visible', p >= 0.78);
    }

    if (finaleOutro) {
      finaleOutro.style.opacity = outroT.toFixed(3);
      finaleOutro.style.transform = `translate3d(-50%, ${((1 - outroT) * 18).toFixed(2)}px, 0)`;
    }
  }

  function updateNav() {
    if (nav) {
      nav.classList.toggle('is-scrolled', currentY > 24);
    }
    const probe = currentY + window.innerHeight * 0.42;
    let activeId = '';
    for (const el of [secHandoff, secMini, secWb, document.getElementById('act-download')]) {
      if (!el) continue;
      const top = el.getBoundingClientRect().top + window.scrollY;
      if (probe >= top) activeId = el.id;
    }
    navLinks.forEach((a) => {
      a.classList.toggle('is-active', a.getAttribute('href') === `#${activeId}`);
    });
  }

  let lastTs = performance.now();

  function renderFrame(ts) {
    const dt = Math.min(0.05, Math.max(0.001, (ts - lastTs) / 1000));
    lastTs = ts;

    targetY = window.scrollY;
    const damp = prefersReducedMotion ? 1 : 1 - Math.exp(-dt * 11);
    currentY = lerp(currentY, targetY, damp);
    if (Math.abs(targetY - currentY) < 0.25) currentY = targetY;

    applyHero(sectionProgress(secHero, currentY));
    applyHandoff(sectionProgress(secHandoff, currentY), dt);
    applyMiniapps(sectionProgress(secMini, currentY));
    applyWorkbench(sectionProgress(secWb, currentY));
    applyFinale(sectionProgress(secFinale, currentY));
    updateNav();

    const stillMoving =
      Math.abs(targetY - currentY) >= 0.25 ||
      (claspOverrideActive && Math.abs(claspOverrideTarget - claspOverrideVal) > 0.002);

    if (stillMoving) {
      rafId = requestAnimationFrame(renderFrame);
    } else {
      rafId = null;
    }
  }

  function requestRender() {
    if (rafId == null) {
      lastTs = performance.now();
      rafId = requestAnimationFrame(renderFrame);
    }
  }

  // Interactive clasp button
  if (claspToggle) {
    claspToggle.addEventListener('click', () => {
      const nextSolo = lastHandoffSolo === null ? true : !lastHandoffSolo;
      claspOverrideActive = true;
      claspOverrideVal = lastHandoffSolo ? 1 : 0;
      claspOverrideTarget = nextSolo ? 1 : 0;
      requestRender();
    });
  }

  // Scrolling releases any manual clasp toggle so timeline stays natural
  window.addEventListener('scroll', () => {
    targetY = window.scrollY;
    if (claspOverrideActive && Math.abs(targetY - currentY) > 18) {
      claspOverrideActive = false;
    }
    requestRender();
  }, { passive: true });

  window.addEventListener('resize', () => {
    currentY = window.scrollY;
    targetY = window.scrollY;
    requestRender();
  }, { passive: true });

  // Expose tiny bridge for app.js & deterministic verification snap
  window.__gbChoreography = {
    registerWorkbenchAutoTab(fn) {
      onWbAutoTab = fn;
    },
    lockWorkbenchAutoTab(ms = 6000) {
      wbManualLockUntil = Date.now() + ms;
    },
    snap() {
      currentY = window.scrollY;
      targetY = window.scrollY;
      if (claspOverrideActive) claspOverrideVal = claspOverrideTarget;
      applyHero(sectionProgress(secHero, currentY));
      applyHandoff(sectionProgress(secHandoff, currentY), 0.016);
      applyMiniapps(sectionProgress(secMini, currentY));
      applyWorkbench(sectionProgress(secWb, currentY));
      applyFinale(sectionProgress(secFinale, currentY));
      updateNav();
    },
    setClaspDisconnected(flag) {
      claspOverrideActive = true;
      claspOverrideTarget = flag ? 1 : 0;
      claspOverrideVal = flag ? 1 : 0;
      this.snap();
    },
  };

  // Initial paint
  requestRender();
})();
