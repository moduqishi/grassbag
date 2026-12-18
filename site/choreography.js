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
  focus: '一款深青番茄专注钟，带呼吸刻度与松林雨声',
  page: '一款暖纸质感的书摘卡片，支持收藏与翻阅',
  pulse: '一款清爽克制的习惯打卡，按周呈现连胜',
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
let lastRelayP = 0;
let manualSnapTween = null;
let manualSnapAnchorScrollY = null;
let builderReplayTween = null;
let builderManualP = null;

function easeInOutSine(t) {
  return -(Math.cos(Math.PI * clamp(t)) - 1) / 2;
}

function ramp(edge0, edge1, x) {
  return clamp((x - edge0) / (edge1 - edge0), 0, 1);
}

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
  lastRelayP = clamp(p);
  const isDetached = p >= 0.30;
  if (relayRailFill) {
    relayRailFill.style.width = `${(clamp(p) * 100).toFixed(1)}%`;
  }

  // Smooth continuous crossfade + micro-slide for Relay titles (forward, reverse, & button click!)
  const titleMix = smoothstep(0.14, 0.48, p);
  if (relayTitleConnected && relayTitleDetached) {
    relayTitleConnected.classList.toggle('is-active', titleMix < 0.5);
    relayTitleDetached.classList.toggle('is-active', titleMix >= 0.5);
    relayTitleConnected.style.opacity = (1 - titleMix).toFixed(3);
    relayTitleConnected.style.transform = `translateY(${(-14 * titleMix).toFixed(1)}px)`;
    relayTitleDetached.style.opacity = titleMix.toFixed(3);
    relayTitleDetached.style.transform = `translateY(${(14 * (1 - titleMix)).toFixed(1)}px)`;
  }

  // Smooth continuous envelope for 「咔吧」 pop pill (wide enough for zero 1%-step jump!)
  if (snapPop) {
    const popIn = ramp(0.10, 0.36, p);
    const popOut = 1 - ramp(0.36, 0.64, p);
    const popOp = Math.min(popIn, popOut) * 0.96;
    const popScale = lerp(0.84, 1.0, easeInOutSine(popIn)) * lerp(1.0, 0.92, 1 - popOut);
    snapPop.classList.toggle('is-visible', popOp > 0.02);
    snapPop.style.opacity = popOp.toFixed(3);
    snapPop.style.transform = `translate(-50%, -50%) scale(${popScale.toFixed(3)})`;
    if (popOp > 0.01 && stage3d?.supported && stage3d.getClaspScreenPos) {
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
    const isInitial = lastDetachedState === null;
    lastDetachedState = isDetached;
    if (relayBadge) {
      relayBadge.setAttribute('data-state', isDetached ? 'detached' : 'connected');
    }
    const nextBadgeText = isDetached ? '本机引擎独立运行' : '桌面算力协同';
    const nextBtnLabel = isDetached ? '重新连接' : '断开连接';
    if (relaySnapBtn) {
      relaySnapBtn.setAttribute('data-snapped', String(isDetached));
    }
    if (isInitial || prefersReduced) {
      if (relayBadgeText) {
        relayBadgeText.textContent = nextBadgeText;
        relayBadgeText.style.opacity = '1';
      }
      if (relaySnapLabel) {
        relaySnapLabel.textContent = nextBtnLabel;
        relaySnapLabel.style.opacity = '1';
      }
    } else {
      if (relayBadgeText) {
        relayBadgeText.style.transition = 'opacity 0.16s ease';
        relayBadgeText.style.opacity = '0';
        setTimeout(() => {
          if (lastDetachedState === isDetached && relayBadgeText) {
            relayBadgeText.textContent = nextBadgeText;
            relayBadgeText.style.opacity = '1';
          }
        }, 90);
      }
      if (relaySnapLabel) {
        relaySnapLabel.style.transition = 'opacity 0.16s ease';
        relaySnapLabel.style.opacity = '0';
        setTimeout(() => {
          if (lastDetachedState === isDetached && relaySnapLabel) {
            relaySnapLabel.textContent = nextBtnLabel;
            relaySnapLabel.style.opacity = '1';
          }
        }, 90);
      }
    }
  }
}

// Interactive replay button for the magnetic clasp disconnect (starts from ACTUAL current p!)
if (relaySnapBtn) {
  relaySnapBtn.addEventListener('click', () => {
    const startP = clamp(lastRelayP);
    const goingDetached = startP < 0.30;
    const targetP = goingDetached ? 0.62 : 0.14;
    if (manualSnapTween) manualSnapTween.kill();

    const proxy = { p: startP };
    const rects = computeSafeRects();
    manualSnapAnchorScrollY = window.scrollY;
    if (stage3d?.supported) {
      stage3d.setSafeRects(rects);
      stage3d.setMode('relay');
      stage3d.setRelayExit(0, 0);
      stage3d.setOpacity(1);
    }
    manualSnapTween = gsap.to(proxy, {
      p: targetP,
      duration: prefersReduced ? 0.01 : 0.85,
      ease: 'power2.inOut',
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
function applyClutterProgress(p, exitT = 0) {
  const fRect = clutterFieldEl
    ? clutterFieldEl.getBoundingClientRect()
    : { width: Math.min(960, window.innerWidth - 32), height: Math.min(380, window.innerHeight * 0.45) };
  const iconSize = window.innerWidth < 720 ? 54 : 74;
  // Guarantee every single icon stays comfortably inside .clutter-field bounds!
  const xMul = clamp((fRect.width - iconSize - 24) / 830, 0.30, 1.0);
  const yMul = clamp((fRect.height - iconSize - 24) / 340, 0.34, 1.0);
  const foldT = ramp(0.06, 0.90, p);
  const titleMix = ramp(0.22, 0.74, p);
  const exitFade = 1 - ramp(0.04, 0.96, clamp(exitT));

  if (clutterTitleBefore && clutterTitleAfter) {
    clutterTitleBefore.classList.toggle('is-active', titleMix < 0.5);
    clutterTitleAfter.classList.toggle('is-active', titleMix >= 0.5);
    clutterTitleBefore.style.opacity = ((1 - titleMix) * exitFade).toFixed(3);
    clutterTitleBefore.style.transform = `translateY(${(-14 * titleMix).toFixed(1)}px)`;
    clutterTitleAfter.style.opacity = (titleMix * exitFade).toFixed(3);
    clutterTitleAfter.style.transform = `translateY(${(14 * (1 - titleMix)).toFixed(1)}px)`;
  }

  clutterIcons.forEach((el, idx) => {
    const ix = parseFloat(el.style.getPropertyValue('--ix')) || 0;
    const iy = parseFloat(el.style.getPropertyValue('--iy')) || 0;
    const ir = parseFloat(el.style.getPropertyValue('--ir')) || 0;
    const stagger = (idx % 5) * 0.036;
    const localT = clamp((foldT - stagger) / (1 - stagger * 0.8), 0, 1);
    const moveT = easeInOutSine(localT);
    const tx = lerp(ix * xMul, 0, moveT);
    const ty = lerp(iy * yMul, 0, moveT);
    const rot = lerp(ir, 0, moveT);
    const sc = lerp(1, 0.34, moveT);
    // Wide linear-eased fade ensures zero single-step pop on 1% scroll!
    const op = (1 - easeInOutSine(ramp(0.14, 0.98, localT))) * exitFade;
    el.style.transform = `translate(${tx.toFixed(1)}px, ${ty.toFixed(1)}px) rotate(${rot.toFixed(1)}deg) scale(${sc.toFixed(3)})`;
    el.style.opacity = op.toFixed(3);
  });

  if (clutterAnchorIcon) {
    const sc = lerp(0.92, 1.10, smoothstep(0.10, 0.88, p)) * lerp(1.0, 0.88, clamp(exitT));
    clutterAnchorIcon.style.transform = `scale(${sc.toFixed(3)})`;
    clutterAnchorIcon.style.opacity = exitFade.toFixed(3);
  }
}

// Act 3B · Snappy 3-Beat 3D Magnetic Snap-Assembly Choreography (0.0 .. 1.0)
function applyBuilderProgress(pRaw) {
  const p = clamp(pRaw, 0, 1);
  const promptText = MAG_PROMPTS[activeMagPreset] || MAG_PROMPTS.focus;

  // Beat 1 (0.00 - 0.24): Centered floating prompt pill types & pops send, glides up into header bar
  const typeT = clamp((p - 0.01) / 0.16, 0, 1);
  if (magTypedEl) magTypedEl.textContent = promptText.slice(0, Math.round(promptText.length * typeT));
  if (magCaretEl) magCaretEl.style.opacity = (1 - ramp(0.06, 0.42, p)).toFixed(3);

  const glideT = smoothstep(0.15, 0.36, p);
  const isCompact = window.innerHeight < 760 || window.innerWidth < 720;
  const topOffsetY = isCompact ? -182 : -214;
  if (magPromptPill) {
    const curY = lerp(0, topOffsetY, glideT);
    const sc = lerp(1.0, 0.90, glideT);
    magPromptPill.style.transform = `translate(-50%, calc(-50% + ${curY.toFixed(1)}px)) scale(${sc.toFixed(3)})`;
    magPromptPill.style.opacity = '1';
  }
  if (magSendBtn) {
    const pop = p >= 0.14 && p <= 0.24 ? Math.sin(((p - 0.14) / 0.10) * Math.PI) : 0;
    magSendBtn.style.transform = `scale(${(1 + pop * 0.20).toFixed(3)})`;
    magSendBtn.classList.toggle('is-fired', p >= 0.18);
  }

  // Beat 2 (0.14 - 0.80): Elastic 3D app container + 4 modules magnetically snap with wide overlapping fades
  const shellT = clamp((p - 0.12) / 0.36, 0, 1);
  const shellEase = easeOutBack(shellT, 1.25);
  if (magAppEl) {
    magAppEl.style.opacity = ramp(0.08, 0.42, p).toFixed(3);
    const rx = lerp(10, 0, shellT);
    magAppEl.style.transform = `translate3d(0, ${lerp(28, 0, shellEase).toFixed(1)}px, ${lerp(-60, 0, shellEase).toFixed(1)}px) rotateX(${rx.toFixed(2)}deg) scale(${lerp(0.84, 1, shellEase).toFixed(3)})`;
  }

  // Module 1: Header (drops from above-front)
  const m1 = clamp((p - 0.16) / 0.36, 0, 1);
  const m1e = easeOutBack(m1, 1.35);
  if (magModHead) {
    magModHead.style.opacity = ramp(0, 0.92, m1).toFixed(3);
    magModHead.style.transform = `translate3d(0, ${lerp(-34, 0, m1e).toFixed(1)}px, ${lerp(60, 0, m1e).toFixed(1)}px) rotateX(${lerp(-14, 0, m1).toFixed(2)}deg)`;
  }

  // Module 2: Dial (snaps in from left-3D + crisp stroke-dashoffset sweep)
  const m2 = clamp((p - 0.24) / 0.38, 0, 1);
  const m2e = easeOutBack(m2, 1.25);
  if (magModDial) {
    magModDial.style.opacity = ramp(0, 0.92, m2).toFixed(3);
    magModDial.style.transform = `translate3d(${lerp(-62, 0, m2e).toFixed(1)}px, ${lerp(12, 0, m2e).toFixed(1)}px, ${lerp(90, 0, m2e).toFixed(1)}px) rotateY(${lerp(18, 0, m2).toFixed(2)}deg) scale(${lerp(0.80, 1, m2e).toFixed(3)})`;
  }
  if (magDialRing) {
    const drawT = smoothstep(0.32, 0.72, p);
    magDialRing.style.strokeDasharray = String(MAG_DIAL_CIRC);
    magDialRing.style.strokeDashoffset = (MAG_DIAL_CIRC * (1 - drawT)).toFixed(2);
  }

  // Module 3: Sound chips (snaps in from right-3D)
  const m3 = clamp((p - 0.32) / 0.38, 0, 1);
  const m3e = easeOutBack(m3, 1.35);
  if (magModChips) {
    magModChips.style.opacity = ramp(0, 0.92, m3).toFixed(3);
    magModChips.style.transform = `translate3d(${lerp(68, 0, m3e).toFixed(1)}px, 0, ${lerp(75, 0, m3e).toFixed(1)}px) rotateY(${lerp(-16, 0, m3).toFixed(2)}deg)`;
  }

  // Module 4: Primary CTA + Stats (locks up from bottom-depth)
  const m4 = clamp((p - 0.40) / 0.38, 0, 1);
  const m4e = easeOutBack(m4, 1.30);
  if (magModFooter) {
    magModFooter.style.opacity = ramp(0, 0.92, m4).toFixed(3);
    magModFooter.style.transform = `translate3d(0, ${lerp(54, 0, m4e).toFixed(1)}px, ${lerp(70, 0, m4e).toFixed(1)}px) rotateX(${lerp(12, 0, m4).toFixed(2)}deg)`;
  }

  // Soft wide diagonal light sweep right as all 4 modules lock flush (0.50 - 0.98)
  if (magSheenEl) {
    const sT = clamp((p - 0.50) / 0.48, 0, 1);
    magSheenEl.style.opacity = (sT > 0 && sT < 1 ? Math.sin(sT * Math.PI) * 0.44 : 0).toFixed(3);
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
function applyFinaleProgress(p, finaleSafeRect, enterT = 1) {
  const vw = window.innerWidth;
  const fRect = finaleSafeRect || { left: 24, top: 180, width: vw - 48, height: window.innerHeight - 210 };
  const xMul = clamp((fRect.width - 120) / 860, 0.28, 1.0);
  const yMul = clamp((fRect.height - 60) / 460, 0.34, 1.0);
  // Act 5 · 3-Stage 3D Miniature Card Fan Convergence → Intact Icon Landing
  const cardT = ramp(0.04, 0.78, p);
  const logoT = smoothstep(0.22, 0.70, p);
  const titleMix = smoothstep(0.32, 0.74, p);
  const cardsEnterOp = ramp(0.18, 0.90, clamp(enterT));

  if (finaleTitleBefore && finaleTitleAfter) {
    finaleTitleBefore.classList.toggle('is-active', titleMix < 0.5);
    finaleTitleAfter.classList.toggle('is-active', titleMix >= 0.5);
    finaleTitleBefore.style.opacity = (1 - titleMix).toFixed(3);
    finaleTitleBefore.style.transform = `translateY(${(-14 * titleMix).toFixed(1)}px)`;
    finaleTitleAfter.style.opacity = titleMix.toFixed(3);
    finaleTitleAfter.style.transform = `translateY(${(14 * (1 - titleMix)).toFixed(1)}px)`;
  }

  const safeCenterY = fRect.top + fRect.height * 0.44;
  finaleCards.forEach((el, idx) => {
    const fx = parseFloat(el.style.getPropertyValue('--fx')) || 0;
    const fy = parseFloat(el.style.getPropertyValue('--fy')) || 0;
    const fr = parseFloat(el.style.getPropertyValue('--fr')) || 0;
    const stagger = (idx % 3) * 0.036;
    const lt = clamp((cardT - stagger) / (1 - stagger * 0.6), 0, 1);
    const moveT = easeInOutSine(lt);
    const tx = lerp(fx * xMul, 0, moveT);
    const ty = lerp(fy * yMul, 0, moveT);
    const tz = lerp(0, -140, moveT);
    const rotY = lerp(fr, 0, moveT);
    const rotZ = lerp(fr * 0.28, 0, moveT);
    const sc = lerp(1, 0.32, moveT);
    const op = (1 - easeInOutSine(ramp(0.18, 0.98, lt))) * cardsEnterOp;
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
    // Scale & melt smoothly into the exact projected phone screen slot (synced to GPU texture crossfade!)
    const startX = vw * 0.5;
    const startY = targetY + Math.min(34, fRect.height * 0.06);
    const curX = lerp(startX, targetX, logoT);
    const curY = lerp(startY, targetY, logoT);
    const startSize = clamp(slotPx * 1.48, 56, 98);
    const curSize = lerp(startSize, slotPx, easeOutBack(logoT, 1.15));
    const logoIn = ramp(0.16, 0.48, p);
    const logoOut = 1 - ramp(0.60, 0.92, p);
    const op = Math.min(logoIn, logoOut);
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
  const heroMorphStart = Math.max(0, relayTop - vh * 0.92);
  const relayExitEnd = relayEnd + vh * 0.92;

  // Act 3 Clutter fold progress (with gentle exit fade into 4-card gallery)
  if (clutterStageEl) {
    const cTop = getDocTop(clutterStageEl);
    const cSpan = Math.max(1, clutterStageEl.offsetHeight - vh);
    const cP = clamp((scrollY - cTop) / cSpan, 0, 1);
    const cExitT = clamp((scrollY - (cTop + cSpan)) / (vh * 0.94), 0, 1);
    applyClutterProgress(cP, cExitT);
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
  const finaleEnd = finaleTop + finaleSpan;
  const finaleEnterStart = finaleTop - vh * 0.96;
  const finaleExitEnd = finaleEnd + vh * 0.96;
  const finaleEnterT = clamp((scrollY - finaleEnterStart) / Math.max(1, finaleTop - finaleEnterStart), 0, 1);
  const finaleP = clamp((scrollY - finaleTop) / finaleSpan, 0, 1);

  // Seamless continuous 3D choreography across ALL 5 handoffs (zero pop, zero teleport!)
  if (stage3d?.supported) {
    stage3d.setSafeRects(safeRects);
    if (scrollY <= heroMorphStart) {
      stage3d.setMode('hero');
      stage3d.setHeroRelayMorph(0, 0);
      stage3d.setRelayExit(0, 0);
      stage3d.setOpacity(1);
    } else if (scrollY < relayTop) {
      // Continuous Hero -> Relay phone morph + laptop slide/fade in!
      const enterPx = Math.max(0, relayTop - scrollY);
      const morphT = clamp((scrollY - heroMorphStart) / Math.max(1, relayTop - heroMorphStart), 0, 1);
      stage3d.setMode('hero-relay');
      stage3d.setHeroRelayMorph(morphT, enterPx);
      stage3d.setRelayExit(0, 0);
      stage3d.setOpacity(1);
    } else if (scrollY <= relayEnd) {
      stage3d.setMode('relay');
      const relayPNow = clamp((scrollY - relayTop) / Math.max(1, relayEnd - relayTop), 0, 1);
      stage3d.setHeroRelayMorph(1, 0);
      stage3d.setRelayProgress(relayPNow);
      stage3d.setRelayExit(0, 0);
      stage3d.setOpacity(1);
    } else if (scrollY < relayExitEnd) {
      // Solo closeup rides UP smoothly with unpinning .relay-pin & softly fades out!
      const exitPx = Math.max(0, scrollY - relayEnd);
      const exitT = clamp(exitPx / Math.max(1, relayExitEnd - relayEnd), 0, 1);
      stage3d.setMode('relay');
      stage3d.setHeroRelayMorph(1, 0);
      stage3d.setRelayProgress(1);
      stage3d.setRelayExit(exitT, exitPx);
      stage3d.setOpacity(1 - smoothstep(0.08, 0.92, exitT));
    } else if (scrollY >= finaleEnterStart && scrollY < finaleExitEnd) {
      // Act 4 -> Act 5 locked below rising .finale-hud -> convergence -> Act 5 -> Act 6 ride-up & fade!
      const enterPx = Math.max(0, finaleTop - scrollY);
      const exitPx = Math.max(0, scrollY - finaleEnd);
      const exitT = clamp(exitPx / Math.max(1, finaleExitEnd - finaleEnd), 0, 1);
      stage3d.setMode('finale');
      stage3d.setFinaleEnter(finaleEnterT, enterPx);
      stage3d.setFinaleProgress(finaleP);
      stage3d.setFinaleExit(exitT, exitPx);
      const fInOp = ramp(0.0, 0.85, finaleEnterT);
      const fOutOp = 1 - ramp(0.10, 0.92, exitT);
      stage3d.setOpacity(Math.min(fInOp, fOutOp));
    } else {
      stage3d.setMode('hidden');
      stage3d.setOpacity(0);
    }
    stage3d.renderNow();
  }

  // Update relay & finale DOM overlays using fresh 3D world projections
  const relayP = clamp((scrollY - relayTop) / Math.max(1, relayEnd - relayTop), 0, 1);
  if (!manualSnapTween) {
    if (manualSnapAnchorScrollY !== null && Math.abs(scrollY - manualSnapAnchorScrollY) > 12) {
      manualSnapAnchorScrollY = null;
      if (stage3d?.supported) stage3d.setManualSnap(null);
    }
    if (manualSnapAnchorScrollY === null && scrollY >= heroMorphStart && scrollY <= relayExitEnd) {
      applyRelayUI(relayP, safeRects.relay);
    }
  }
  applyFinaleProgress(finaleP, safeRects.finale, finaleEnterT);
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
