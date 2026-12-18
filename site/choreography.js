/**
 * GrassBag v12 — Scroll Choreography & Dynamic Safe-Area Frustum Bridge
 *
 * Syncs inertial smooth scroll (Lenis) with GSAP ScrollTrigger, feeds exact
 * DOM safe-area bounding boxes into the Three.js WebGL2 stage so every 3D
 * device adapts seamlessly across 1280×720, 1440×900, 1920×1080, 2560×1440,
 * 1024×768, and 390×844, drives the Act 3 clutter fold, Act 3B step-by-step
 * app assembly theater, and Act 5 exact-projected logo landing.
 */

import { gsap, ScrollTrigger, Lenis } from './assets/vendor/engine.bundle.js';
import { createGrassBag3DStage } from './scene3d.js';

gsap.registerPlugin(ScrollTrigger);

const prefersReduced = window.matchMedia('(prefers-reduced-motion: reduce)').matches;

function clamp(v, min = 0, max = 1) {
  return Math.min(max, Math.max(min, v));
}

function lerp(a, b, t) {
  return a + (b - a) * t;
}

function smoothstep(edge0, edge1, x) {
  const t = clamp((x - edge0) / (edge1 - edge0), 0, 1);
  return t * t * (3 - 2 * t);
}

function easeOutBack(t, overshoot = 1.4) {
  const c = clamp(t);
  const c1 = overshoot;
  const c3 = c1 + 1;
  return 1 + c3 * Math.pow(c - 1, 3) + c1 * Math.pow(c - 1, 2);
}

// Navigation frosted glass border on scroll
const siteNav = document.getElementById('siteNav');
function updateNavScrolled() {
  if (!siteNav) return;
  siteNav.classList.toggle('is-scrolled', window.scrollY > 18);
}
window.addEventListener('scroll', updateNavScrolled, { passive: true });
updateNavScrolled();

// Smooth anchor navigation (uses Lenis when active)
let lenis = null;
if (!prefersReduced) {
  lenis = new Lenis({
    duration: 1.08,
    easing: (t) => Math.min(1, 1.001 - Math.pow(2, -10 * t)),
    smoothWheel: true,
    touchMultiplier: 1.4,
  });
  lenis.on('scroll', ScrollTrigger.update);
  gsap.ticker.add((time) => {
    lenis.raf(time * 1000);
  });
  gsap.ticker.lagSmoothing(0);
}

document.querySelectorAll('a[href^="#"]').forEach((anchor) => {
  anchor.addEventListener('click', (e) => {
    const id = anchor.getAttribute('href');
    if (!id || id === '#') return;
    const target = document.querySelector(id);
    if (!target) return;
    e.preventDefault();
    if (lenis) {
      lenis.scrollTo(target, { offset: 0, duration: 1.0 });
    } else {
      target.scrollIntoView({ behavior: 'smooth' });
    }
  });
});

// Mount persistent Three.js PBR Stage
const webglStageEl = document.getElementById('webgl-stage');
let stage3d = null;
try {
  if (webglStageEl) {
    stage3d = createGrassBag3DStage(webglStageEl);
  }
} catch (err) {
  stage3d = { supported: false, reason: String(err) };
}

if (!stage3d || !stage3d.supported) {
  document.body.classList.add('no-webgl');
}

// DOM Refs
const heroCopyEl = document.querySelector('.hero-copy');
const heroSpacerEl = document.querySelector('.hero-visual-spacer');

const relayEl = document.getElementById('relay');
const relayHudEl = document.querySelector('.relay-hud');
const relayRailEl = document.querySelector('.relay-rail');
const relayBadge = document.getElementById('relayBadge');
const relayBadgeText = document.getElementById('relayBadgeText');
const relayTitleConnected = document.getElementById('relayTitleConnected');
const relayTitleDetached = document.getElementById('relayTitleDetached');
const relayRailFill = document.getElementById('relayRailFill');
const relaySnapBtn = document.getElementById('relaySnapBtn');
const relaySnapLabel = document.getElementById('relaySnapLabel');
const snapPop = document.getElementById('snapPop');

const clutterStageEl = document.getElementById('clutterStage');
const clutterFieldEl = document.getElementById('clutterField');
const clutterTitleBefore = document.getElementById('clutterTitleBefore');
const clutterTitleAfter = document.getElementById('clutterTitleAfter');
const clutterAnchorIcon = document.getElementById('clutterAnchorIcon');
const clutterIcons = Array.from(document.querySelectorAll('.c-icon'));

// Act 3B · Single-Stage 3D Magnetic Snap-Assembly Theater Refs
const builderStageEl = document.getElementById('builder');
const magPromptPill = document.getElementById('magPromptPill');
const magTypedEl = document.getElementById('magTyped');
const magCaretEl = document.getElementById('magCaret');
const magSendBtn = document.getElementById('magSendBtn');
const magAppEl = document.getElementById('magApp');
const magSheenEl = document.getElementById('magSheen');
const magModHead = document.getElementById('magModHead');
const magModDial = document.getElementById('magModDial');
const magDialRing = document.getElementById('magDialRing');
const magModChips = document.getElementById('magModChips');
const magModFooter = document.getElementById('magModFooter');
const magReplayBtn = document.getElementById('magReplayBtn');

const MAG_PROMPTS = {
  focus: '做一款极简深青番茄钟，带呼吸环与松林雨声',
  page: '做一款暖纸排版的书摘卡片，支持随时翻阅',
  pulse: '做一款清爽克制的习惯打卡，一眼看到连胜',
};
let activeMagPreset = 'focus';
const MAG_DIAL_CIRC = 2 * Math.PI * 78; // r = 78 in 200x200 viewBox

// Act 5 Finale Refs
const finaleEl = document.getElementById('finale');
const finaleHudEl = document.querySelector('.finale-hud');
const finaleTitleBefore = document.getElementById('finaleTitleBefore');
const finaleTitleAfter = document.getElementById('finaleTitleAfter');
const finaleCards = Array.from(document.querySelectorAll('.fc-mini'));
const finaleLogoFlyer = document.getElementById('finaleLogoFlyer');

let lastDetachedState = null;
let manualSnapTween = null;
let builderReplayTween = null;
let builderManualP = null;

function getDocTop(el) {
  if (!el) return 0;
  return el.getBoundingClientRect().top + window.scrollY;
}

/**
 * Compute real viewport-space safe rectangles directly from live DOM layout
 * so Three.js always fits hardware cleanly between nav, HUD, and edges.
 */
function computeSafeRects() {
  const vw = window.innerWidth;
  const vh = window.innerHeight;
  const navH = siteNav ? siteNav.getBoundingClientRect().height : 64;
  const isStackedHero = vw <= 980;

  // 1. Hero safe rect
  let heroRect;
  if (isStackedHero) {
    const copyBottom = heroCopyEl ? heroCopyEl.getBoundingClientRect().bottom : vh * 0.42;
    const top = Math.min(vh * 0.56, Math.max(navH + 18, copyBottom + 14));
    const padX = Math.max(18, vw * 0.06);
    heroRect = {
      left: padX,
      top,
      width: Math.max(140, vw - padX * 2),
      height: Math.max(150, vh - top - 18),
    };
  } else if (heroSpacerEl) {
    const copyR = heroCopyEl ? heroCopyEl.getBoundingClientRect().right : vw * 0.46;
    const spR = heroSpacerEl.getBoundingClientRect();
    const left = Math.max(copyR + 28, spR.left);
    const right = Math.min(vw - 24, Math.max(left + 260, spR.right));
    const top = navH + 16;
    heroRect = {
      left,
      top,
      width: Math.max(220, right - left),
      height: Math.max(220, vh - top - 24),
    };
  } else {
    heroRect = { left: vw * 0.52, top: navH + 16, width: vw * 0.44, height: vh - navH - 40 };
  }

  // 2. Relay safe rect (strictly between .relay-hud bottom and .relay-rail top!)
  // Measure intrinsic heights even when section is offscreen
  const relayHudH = relayHudEl ? relayHudEl.offsetHeight : 200;
  const relayTopPad = navH + (vh < 760 ? 6 : 16);
  const relayHudBottom = relayTopPad + relayHudH;
  const railH = relayRailEl ? relayRailEl.offsetHeight : 3;
  const railBottomGap = vh < 760 ? 16 : 24;
  const relayBottom = vh - railBottomGap - railH - 14;
  const relayPadX = clamp(vw * 0.035, 12, 72);
  const relayRect = {
    left: relayPadX,
    top: Math.min(relayBottom - 160, relayHudBottom + 14),
    width: Math.max(200, vw - relayPadX * 2),
    height: Math.max(160, relayBottom - (relayHudBottom + 14)),
  };

  // 3. Finale safe rect (strictly below .finale-hud bottom!)
  const fHudH = finaleHudEl ? finaleHudEl.offsetHeight : 100;
  const fTopPad = navH + (vh < 760 ? 10 : 18);
  const fHudBottom = fTopPad + fHudH;
  const fPadX = clamp(vw * 0.04, 16, 80);
  const finaleRect = {
    left: fPadX,
    top: Math.min(vh - 200, fHudBottom + 18),
    width: Math.max(180, vw - fPadX * 2),
    height: Math.max(180, vh - (fHudBottom + 18) - 22),
  };

  return { hero: heroRect, relay: relayRect, finale: finaleRect };
}

function applyRelayUI(p, relaySafeRect) {
  const isDetached = p >= 0.30;
  if (relayRailFill) {
    relayRailFill.style.width = `${(clamp(p) * 100).toFixed(1)}%`;
  }

  if (snapPop) {
    const showPop = p >= 0.27 && p <= 0.43;
    snapPop.classList.toggle('is-visible', showPop);
    if (showPop && stage3d?.supported && stage3d.getClaspScreenPos) {
      const pt = stage3d.getClaspScreenPos();
      const minY = relaySafeRect ? relaySafeRect.top + 22 : 120;
      const maxY = window.innerHeight - 52;
      const targetY = clamp(pt.y - 44, minY, maxY);
      const targetX = clamp(pt.x, 56, window.innerWidth - 56);
      snapPop.style.left = `${targetX.toFixed(1)}px`;
      snapPop.style.top = `${targetY.toFixed(1)}px`;
    }
  }

  if (isDetached !== lastDetachedState) {
    lastDetachedState = isDetached;
    if (relayBadge) {
      relayBadge.setAttribute('data-state', isDetached ? 'detached' : 'connected');
    }
    if (relayBadgeText) {
      relayBadgeText.textContent = isDetached
        ? '已断开 · 独立使用'
        : '已连接电脑';
    }
    if (relayTitleConnected && relayTitleDetached) {
      relayTitleConnected.classList.toggle('is-active', !isDetached);
      relayTitleDetached.classList.toggle('is-active', isDetached);
    }
    if (relaySnapBtn && relaySnapLabel) {
      relaySnapBtn.setAttribute('data-snapped', String(isDetached));
      relaySnapLabel.textContent = isDetached ? '重新接回电脑' : '试着断开';
    }
  }
}

// Interactive replay button for the magnetic clasp disconnect
let manualSnapped = false;
if (relaySnapBtn) {
  relaySnapBtn.addEventListener('click', () => {
    manualSnapped = !manualSnapped;
    const targetP = manualSnapped ? 0.62 : 0.14;
    if (manualSnapTween) manualSnapTween.kill();

    const proxy = { p: manualSnapped ? 0.12 : 0.62 };
    const rects = computeSafeRects();
    if (stage3d?.supported) {
      stage3d.setSafeRects(rects);
      stage3d.setMode('relay');
      stage3d.setOpacity(1);
    }
    manualSnapTween = gsap.to(proxy, {
      p: targetP,
      duration: prefersReduced ? 0.01 : 0.78,
      ease: 'power3.inOut',
      onUpdate: () => {
        if (stage3d?.supported) stage3d.setManualSnap(proxy.p);
        applyRelayUI(proxy.p, rects.relay);
      },
      onComplete: () => {
        manualSnapTween = null;
      },
    });
  });
}

// Act 3 Clutter Icon fold (dynamically scaled to .clutter-field rect!)
function applyClutterProgress(p) {
  const fRect = clutterFieldEl
    ? clutterFieldEl.getBoundingClientRect()
    : { width: Math.min(960, window.innerWidth - 32), height: Math.min(380, window.innerHeight * 0.45) };
  const iconSize = window.innerWidth < 720 ? 54 : 74;
  // Guarantee every single icon stays comfortably inside .clutter-field bounds!
  const xMul = clamp((fRect.width - iconSize - 24) / 830, 0.30, 1.0);
  const yMul = clamp((fRect.height - iconSize - 24) / 340, 0.34, 1.0);
  const foldT = smoothstep(0.18, 0.78, p);
  const showAfter = p >= 0.58;

  if (clutterTitleBefore && clutterTitleAfter) {
    clutterTitleBefore.classList.toggle('is-active', !showAfter);
    clutterTitleAfter.classList.toggle('is-active', showAfter);
  }

  clutterIcons.forEach((el, idx) => {
    const ix = parseFloat(el.style.getPropertyValue('--ix')) || 0;
    const iy = parseFloat(el.style.getPropertyValue('--iy')) || 0;
    const ir = parseFloat(el.style.getPropertyValue('--ir')) || 0;
    const stagger = (idx % 5) * 0.042;
    const localT = clamp((foldT - stagger) / (1 - stagger * 0.8), 0, 1);
    const tx = lerp(ix * xMul, 0, localT);
    const ty = lerp(iy * yMul, 0, localT);
    const rot = lerp(ir, 0, localT);
    const sc = lerp(1, 0.34, localT);
    const op = lerp(1, 0, smoothstep(0.55, 0.96, localT));
    el.style.transform = `translate(${tx.toFixed(1)}px, ${ty.toFixed(1)}px) rotate(${rot.toFixed(1)}deg) scale(${sc.toFixed(3)})`;
    el.style.opacity = op.toFixed(3);
  });

  if (clutterAnchorIcon) {
    const sc = lerp(0.92, 1.10, smoothstep(0.12, 0.85, p));
    clutterAnchorIcon.style.transform = `scale(${sc.toFixed(3)})`;
  }
}

// Act 3B · Snappy 3-Beat 3D Magnetic Snap-Assembly Choreography (0.0 .. 1.0)
function applyBuilderProgress(pRaw) {
  const p = clamp(pRaw, 0, 1);
  const promptText = MAG_PROMPTS[activeMagPreset] || MAG_PROMPTS.focus;

  // Beat 1 (0.00 - 0.22): Centered floating prompt pill types & pops send, glides up into header bar
  const typeT = clamp((p - 0.01) / 0.16, 0, 1);
  if (magTypedEl) magTypedEl.textContent = promptText.slice(0, Math.round(promptText.length * typeT));
  if (magCaretEl) magCaretEl.style.opacity = p < 0.22 ? '1' : '0';

  const glideT = smoothstep(0.19, 0.34, p);
  const isCompact = window.innerHeight < 760 || window.innerWidth < 720;
  const topOffsetY = isCompact ? -182 : -214;
  if (magPromptPill) {
    const curY = lerp(0, topOffsetY, glideT);
    const sc = lerp(1.0, 0.90, glideT);
    magPromptPill.style.transform = `translate(-50%, calc(-50% + ${curY.toFixed(1)}px)) scale(${sc.toFixed(3)})`;
    magPromptPill.style.opacity = '1';
  }
  if (magSendBtn) {
    const pop = p >= 0.16 && p <= 0.24 ? Math.sin(((p - 0.16) / 0.08) * Math.PI) : 0;
    magSendBtn.style.transform = `scale(${(1 + pop * 0.20).toFixed(3)})`;
    magSendBtn.classList.toggle('is-fired', p >= 0.18);
  }

  // Beat 2 (0.22 - 0.62): Elastic 3D app container + 4 modules magnetically snap from surrounding offsets
  const shellT = clamp((p - 0.22) / 0.20, 0, 1);
  const shellEase = easeOutBack(shellT, 1.35);
  if (magAppEl) {
    magAppEl.style.opacity = smoothstep(0.20, 0.30, p).toFixed(3);
    const rx = lerp(10, 0, shellT);
    magAppEl.style.transform = `translate3d(0, ${lerp(28, 0, shellEase).toFixed(1)}px, ${lerp(-60, 0, shellEase).toFixed(1)}px) rotateX(${rx.toFixed(2)}deg) scale(${lerp(0.84, 1, shellEase).toFixed(3)})`;
  }

  // Module 1: Header (drops from above-front)
  const m1 = clamp((p - 0.26) / 0.18, 0, 1);
  const m1e = easeOutBack(m1, 1.45);
  if (magModHead) {
    magModHead.style.opacity = smoothstep(0, 0.45, m1).toFixed(3);
    magModHead.style.transform = `translate3d(0, ${lerp(-34, 0, m1e).toFixed(1)}px, ${lerp(60, 0, m1e).toFixed(1)}px) rotateX(${lerp(-14, 0, m1).toFixed(2)}deg)`;
  }

  // Module 2: Dial (snaps in from left-3D + crisp stroke-dashoffset sweep)
  const m2 = clamp((p - 0.32) / 0.22, 0, 1);
  const m2e = easeOutBack(m2, 1.35);
  if (magModDial) {
    magModDial.style.opacity = smoothstep(0, 0.45, m2).toFixed(3);
    magModDial.style.transform = `translate3d(${lerp(-62, 0, m2e).toFixed(1)}px, ${lerp(12, 0, m2e).toFixed(1)}px, ${lerp(90, 0, m2e).toFixed(1)}px) rotateY(${lerp(18, 0, m2).toFixed(2)}deg) scale(${lerp(0.80, 1, m2e).toFixed(3)})`;
  }
  if (magDialRing) {
    const drawT = smoothstep(0.36, 0.60, p);
    magDialRing.style.strokeDasharray = String(MAG_DIAL_CIRC);
    magDialRing.style.strokeDashoffset = (MAG_DIAL_CIRC * (1 - drawT)).toFixed(2);
  }

  // Module 3: Sound chips (snaps in from right-3D)
  const m3 = clamp((p - 0.37) / 0.20, 0, 1);
  const m3e = easeOutBack(m3, 1.45);
  if (magModChips) {
    magModChips.style.opacity = smoothstep(0, 0.45, m3).toFixed(3);
    magModChips.style.transform = `translate3d(${lerp(68, 0, m3e).toFixed(1)}px, 0, ${lerp(75, 0, m3e).toFixed(1)}px) rotateY(${lerp(-16, 0, m3).toFixed(2)}deg)`;
  }

  // Module 4: Primary CTA + Stats (locks up from bottom-depth)
  const m4 = clamp((p - 0.42) / 0.20, 0, 1);
  const m4e = easeOutBack(m4, 1.4);
  if (magModFooter) {
    magModFooter.style.opacity = smoothstep(0, 0.45, m4).toFixed(3);
    magModFooter.style.transform = `translate3d(0, ${lerp(54, 0, m4e).toFixed(1)}px, ${lerp(70, 0, m4e).toFixed(1)}px) rotateX(${lerp(12, 0, m4).toFixed(2)}deg)`;
  }

  // Subtle diagonal light sweep right as all 4 modules lock flush (0.58 - 0.72)
  if (magSheenEl) {
    const sT = clamp((p - 0.56) / 0.16, 0, 1);
    magSheenEl.style.opacity = (sT > 0 && sT < 1 ? Math.sin(sT * Math.PI) * 0.85 : 0).toFixed(3);
    magSheenEl.style.transform = `translateX(${lerp(-115, 115, sT).toFixed(1)}%)`;
  }
}

// Instant 0.8s GSAP 3D magnetic re-assembly helper for replay & preset switch
function triggerMagAssembly(presetKey) {
  if (presetKey) activeMagPreset = presetKey;
  if (builderReplayTween) builderReplayTween.kill();
  const proxy = { p: 0.18 };
  builderManualP = 0.18;
  applyBuilderProgress(0.18);
  builderReplayTween = gsap.to(proxy, {
    p: 1,
    duration: prefersReduced ? 0.01 : 0.82,
    ease: 'power2.out',
    onUpdate: () => {
      builderManualP = proxy.p;
      applyBuilderProgress(proxy.p);
    },
    onComplete: () => {
      builderReplayTween = null;
      builderManualP = 1;
    },
  });
}

if (magReplayBtn) {
  magReplayBtn.addEventListener('click', () => triggerMagAssembly(activeMagPreset));
}
window.__GB_TRIGGER_MAG__ = triggerMagAssembly;

// Act 5 Finale micro-card convergence & exact 3D-projected icon landing
function applyFinaleProgress(p, finaleSafeRect) {
  const vw = window.innerWidth;
  const fRect = finaleSafeRect || { left: 24, top: 180, width: vw - 48, height: window.innerHeight - 210 };
  const xMul = clamp((fRect.width - 120) / 860, 0.28, 1.0);
  const yMul = clamp((fRect.height - 60) / 460, 0.34, 1.0);
  // Act 5 · 3-Stage 3D Miniature Card Fan Convergence → Intact Icon Landing
  const cardT = smoothstep(0.14, 0.62, p);
  const logoT = smoothstep(0.32, 0.72, p);
  const showAfter = p >= 0.56;

  if (finaleTitleBefore && finaleTitleAfter) {
    finaleTitleBefore.classList.toggle('is-active', !showAfter);
    finaleTitleAfter.classList.toggle('is-active', showAfter);
  }

  const safeCenterY = fRect.top + fRect.height * 0.44;
  finaleCards.forEach((el, idx) => {
    const fx = parseFloat(el.style.getPropertyValue('--fx')) || 0;
    const fy = parseFloat(el.style.getPropertyValue('--fy')) || 0;
    const fr = parseFloat(el.style.getPropertyValue('--fr')) || 0;
    const stagger = (idx % 3) * 0.04;
    const lt = clamp((cardT - stagger) / (1 - stagger * 0.6), 0, 1);
    const tx = lerp(fx * xMul, 0, lt);
    const ty = lerp(fy * yMul, 0, lt);
    const tz = lerp(0, -140, lt);
    const rotY = lerp(fr, 0, lt);
    const rotZ = lerp(fr * 0.28, 0, lt);
    const sc = lerp(1, 0.32, lt);
    const op = lerp(1, 0, smoothstep(0.58, 0.96, lt));
    el.style.top = `${safeCenterY.toFixed(1)}px`;
    el.style.left = `${(vw * 0.5).toFixed(1)}px`;
    el.style.transform = `perspective(1000px) translate3d(calc(-50% + ${tx.toFixed(1)}px), calc(-50% + ${ty.toFixed(1)}px), ${tz.toFixed(1)}px) rotateY(${rotY.toFixed(1)}deg) rotateZ(${rotZ.toFixed(1)}deg) scale(${sc.toFixed(3)})`;
    el.style.opacity = op.toFixed(3);
  });

  if (finaleLogoFlyer) {
    let targetX = vw * 0.5;
    let targetY = safeCenterY;
    let slotPx = 72;
    if (stage3d?.supported && stage3d.getPhoneHomeIconPos) {
      const iconPos = stage3d.getPhoneHomeIconPos();
      targetX = iconPos.x;
      targetY = iconPos.y;
      if (Number.isFinite(iconPos.slotPx) && iconPos.slotPx > 12) {
        slotPx = iconPos.slotPx;
      }
    }
    // Scale & lock smoothly from slightly in front of slot (NEVER overlaps 09:41!)
    const startX = vw * 0.5;
    const startY = targetY + Math.min(34, fRect.height * 0.06);
    const curX = lerp(startX, targetX, logoT);
    const curY = lerp(startY, targetY, logoT);
    const startSize = clamp(slotPx * 1.48, 56, 98);
    const curSize = lerp(startSize, slotPx, easeOutBack(logoT, 1.15));
    const op = smoothstep(0.28, 0.40, p) * (1 - smoothstep(0.69, 0.72, p));
    finaleLogoFlyer.style.width = `${curSize.toFixed(1)}px`;
    finaleLogoFlyer.style.height = `${curSize.toFixed(1)}px`;
    finaleLogoFlyer.style.borderRadius = `${(curSize * 0.25).toFixed(1)}px`;
    finaleLogoFlyer.style.left = `${curX.toFixed(1)}px`;
    finaleLogoFlyer.style.top = `${curY.toFixed(1)}px`;
    finaleLogoFlyer.style.transform = 'translate(-50%, -50%)';
    finaleLogoFlyer.style.opacity = op.toFixed(3);
  }
}

// Compute active scroll stage and steer persistent WebGL2 3D camera seamlessly
function syncScrollStages() {
  const vh = window.innerHeight;
  const scrollY = window.scrollY;
  const safeRects = computeSafeRects();

  const relayTop = getDocTop(relayEl);
  const relayHeight = relayEl ? relayEl.offsetHeight : vh * 2;
  const relayEnd = relayTop + relayHeight - vh;

  // Act 3 Clutter fold progress
  if (clutterStageEl) {
    const cTop = getDocTop(clutterStageEl);
    const cSpan = Math.max(1, clutterStageEl.offsetHeight - vh);
    applyClutterProgress(clamp((scrollY - cTop) / cSpan, 0, 1));
  }

  // Act 3B Step-by-step App Assembly progress
  if (builderStageEl && builderManualP === null) {
    const bTop = getDocTop(builderStageEl);
    const bSpan = Math.max(1, builderStageEl.offsetHeight - vh);
    applyBuilderProgress(clamp((scrollY - bTop) / bSpan, 0, 1));
  }

  // Act 5 Finale progress
  const finaleTop = getDocTop(finaleEl);
  const finaleSpan = finaleEl ? Math.max(1, finaleEl.offsetHeight - vh) : 1;
  const finaleP = clamp((scrollY - finaleTop) / finaleSpan, 0, 1);

  // Clean zero-opacity crossover between 3D modes (zero pop or ghost jump!)
  if (stage3d?.supported) {
    stage3d.setSafeRects(safeRects);
    if (scrollY < relayTop - vh * 0.14) {
      stage3d.setMode('hero');
      const heroFade = 1 - smoothstep(relayTop - vh * 0.48, relayTop - vh * 0.16, scrollY);
      stage3d.setOpacity(heroFade);
    } else if (scrollY <= relayEnd + vh * 0.24) {
      stage3d.setMode('relay');
      const relayPNow = clamp((scrollY - relayTop) / Math.max(1, relayEnd - relayTop), 0, 1);
      stage3d.setRelayProgress(relayPNow);
      const inFade = smoothstep(relayTop - vh * 0.12, relayTop + vh * 0.08, scrollY);
      const outFade = 1 - smoothstep(relayEnd - vh * 0.02, relayEnd + vh * 0.22, scrollY);
      stage3d.setOpacity(Math.min(inFade, outFade));
    } else if (scrollY >= finaleTop - vh * 0.42 && scrollY <= finaleTop + finaleSpan + vh * 0.42) {
      stage3d.setMode('finale');
      stage3d.setFinaleProgress(finaleP);
      const fIn = smoothstep(finaleTop - vh * 0.40, finaleTop - vh * 0.06, scrollY);
      const fOut = 1 - smoothstep(finaleTop + finaleSpan + vh * 0.02, finaleTop + finaleSpan + vh * 0.34, scrollY);
      stage3d.setOpacity(Math.min(fIn, fOut));
    } else {
      stage3d.setMode('hidden');
      stage3d.setOpacity(0);
    }
    stage3d.renderNow();
  }

  // Update relay & finale DOM overlays using fresh 3D world projections
  const relayP = clamp((scrollY - relayTop) / Math.max(1, relayEnd - relayTop), 0, 1);
  if (!manualSnapTween && scrollY >= relayTop - vh * 0.4 && scrollY <= relayEnd + vh * 0.4) {
    if (stage3d?.supported && scrollY >= relayTop && scrollY <= relayEnd) {
      stage3d.setManualSnap(null);
    }
    applyRelayUI(relayP, safeRects.relay);
  }
  applyFinaleProgress(finaleP, safeRects.finale);
}

let resizeTimer = null;
function handleViewportResize() {
  if (stage3d?.supported && stage3d.resize) stage3d.resize();
  syncScrollStages();
  clearTimeout(resizeTimer);
  resizeTimer = setTimeout(() => {
    ScrollTrigger.refresh();
    syncScrollStages();
  }, 80);
}

window.addEventListener('scroll', syncScrollStages, { passive: true });
window.addEventListener('resize', handleViewportResize, { passive: true });
if (window.visualViewport) {
  window.visualViewport.addEventListener('resize', handleViewportResize, { passive: true });
}
if (document.fonts && document.fonts.ready) {
  document.fonts.ready.then(() => {
    ScrollTrigger.refresh();
    syncScrollStages();
  });
}
syncScrollStages();

// Gentle entrance reveals for non-pinned cards
if (!prefersReduced) {
  gsap.from('.hero-copy > *', {
    y: 22,
    opacity: 0,
    duration: 0.78,
    stagger: 0.08,
    ease: 'power3.out',
    clearProps: 'transform,opacity',
  });

  gsap.from('.ma-card', {
    y: 28,
    opacity: 0,
    duration: 0.72,
    stagger: 0.09,
    ease: 'power3.out',
    clearProps: 'transform,opacity',
    scrollTrigger: {
      trigger: '.gallery-grid',
      start: 'top 82%',
      once: true,
    },
  });

  gsap.from('.dl-card', {
    y: 24,
    opacity: 0,
    duration: 0.68,
    stagger: 0.08,
    ease: 'power3.out',
    clearProps: 'transform,opacity',
    scrollTrigger: {
      trigger: '.dl-grid',
      start: 'top 84%',
      once: true,
    },
  });
}

// Read-only / verification helper for multi-monitor matrix & automated audit
window.__GB_SITE_DEBUG__ = {
  getInfo() {
    return {
      scrollY: window.scrollY,
      hasLenis: Boolean(lenis),
      stage3d: stage3d?.supported ? stage3d.getDebugInfo() : { webgl2: false, reason: stage3d?.reason || 'disabled' },
    };
  },
  getBoundsReport() {
    const rects = computeSafeRects();
    const s3 = stage3d?.supported && stage3d.getBoundsReport ? stage3d.getBoundsReport() : null;
    const navRect = siteNav ? siteNav.getBoundingClientRect() : null;
    const heroCopyRect = heroCopyEl ? heroCopyEl.getBoundingClientRect() : null;
    const relayHudRect = relayHudEl ? relayHudEl.getBoundingClientRect() : null;
    const finaleHudRect = finaleHudEl ? finaleHudEl.getBoundingClientRect() : null;
    const flyerRect = finaleLogoFlyer ? finaleLogoFlyer.getBoundingClientRect() : null;
    return {
      viewport: { width: window.innerWidth, height: window.innerHeight },
      overflowX: document.documentElement.scrollWidth - window.innerWidth,
      navBottom: navRect ? navRect.bottom : 64,
      heroCopyRect: heroCopyRect ? { left: heroCopyRect.left, top: heroCopyRect.top, right: heroCopyRect.right, bottom: heroCopyRect.bottom } : null,
      relayHudBottom: relayHudRect ? relayHudRect.bottom : null,
      finaleHudBottom: finaleHudRect ? finaleHudRect.bottom : null,
      safeRects: rects,
      stage3d: s3,
      flyerCenter: flyerRect && flyerRect.width > 0 ? { x: flyerRect.left + flyerRect.width / 2, y: flyerRect.top + flyerRect.height / 2, size: flyerRect.width } : null,
    };
  },
  jumpToSection(selector, progress = 0) {
    const el = document.querySelector(selector);
    if (!el) return false;
    const vh = window.innerHeight;
    const span = Math.max(0, el.offsetHeight - vh);
    const y = Math.round(getDocTop(el) + span * clamp(progress, 0, 1));
    window.scrollTo({ top: y, behavior: 'instant' });
    if (lenis) {
      lenis.scrollTo(y, { immediate: true });
    }
    builderManualP = null;
    if (stage3d?.supported) {
      stage3d.setManualSnap(null);
    }
    syncScrollStages();
    return true;
  },
  setBuilderProgress(p) {
    builderManualP = clamp(p, 0, 1);
    applyBuilderProgress(builderManualP);
  },
  forceRender() {
    syncScrollStages();
    if (stage3d?.supported) stage3d.renderNow();
  },
};
