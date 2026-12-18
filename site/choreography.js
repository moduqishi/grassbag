/**
 * GrassBag v11 — Scroll Choreography (GSAP + ScrollTrigger + Lenis + 3D Stage)
 *
 * Syncs inertial smooth scroll (Lenis) directly with GSAP's ticker and
 * ScrollTrigger, steering the persistent Three.js WebGL2 PBR hardware stage
 * across Acts 1, 2, and 5, folding the 14 clutter icons behind the intact
 * GrassBag logo in Act 3, and gracefully pausing WebGL when hidden.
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

// DOM Refs for choreographed acts
const relayEl = document.getElementById('relay');
const relayBadge = document.getElementById('relayBadge');
const relayBadgeText = document.getElementById('relayBadgeText');
const relayTitleConnected = document.getElementById('relayTitleConnected');
const relayTitleDetached = document.getElementById('relayTitleDetached');
const relayRailFill = document.getElementById('relayRailFill');
const relaySnapBtn = document.getElementById('relaySnapBtn');
const relaySnapLabel = document.getElementById('relaySnapLabel');
const snapPop = document.getElementById('snapPop');

const clutterStageEl = document.getElementById('clutterStage');
const clutterTitleBefore = document.getElementById('clutterTitleBefore');
const clutterTitleAfter = document.getElementById('clutterTitleAfter');
const clutterAnchorIcon = document.getElementById('clutterAnchorIcon');
const clutterIcons = Array.from(document.querySelectorAll('.c-icon'));

const finaleEl = document.getElementById('finale');
const finaleTitleBefore = document.getElementById('finaleTitleBefore');
const finaleTitleAfter = document.getElementById('finaleTitleAfter');
const finaleCards = Array.from(document.querySelectorAll('.f-card'));
const finaleLogoFlyer = document.getElementById('finaleLogoFlyer');

let lastDetachedState = null;
let manualSnapTween = null;

// Document-relative Y helper (offsetTop breaks inside position:relative parents!)
function getDocTop(el) {
  if (!el) return 0;
  return el.getBoundingClientRect().top + window.scrollY;
}

function applyRelayUI(p) {
  const isDetached = p >= 0.30;
  if (relayRailFill) {
    relayRailFill.style.width = `${(clamp(p) * 100).toFixed(1)}%`;
  }

  if (snapPop) {
    const showPop = p >= 0.27 && p <= 0.43;
    snapPop.classList.toggle('is-visible', showPop);
    if (showPop && stage3d?.supported && stage3d.getClaspScreenPos) {
      const pt = stage3d.getClaspScreenPos();
      snapPop.style.left = `${pt.x.toFixed(1)}px`;
      snapPop.style.top = `${(pt.y - 54).toFixed(1)}px`;
    }
  }

  if (isDetached !== lastDetachedState) {
    lastDetachedState = isDetached;
    if (relayBadge) {
      relayBadge.setAttribute('data-state', isDetached ? 'detached' : 'connected');
    }
    if (relayBadgeText) {
      relayBadgeText.textContent = isDetached
        ? '已离机 · 本地引擎接管'
        : '已桥接 · 电脑算力协同中';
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

// Interactive replay button for the "咔吧" magnetic clasp disconnect
let manualSnapped = false;
if (relaySnapBtn) {
  relaySnapBtn.addEventListener('click', () => {
    manualSnapped = !manualSnapped;
    const targetP = manualSnapped ? 0.62 : 0.14;
    if (manualSnapTween) manualSnapTween.kill();

    const proxy = { p: manualSnapped ? 0.12 : 0.62 };
    if (stage3d?.supported) {
      stage3d.setMode('relay');
      stage3d.setOpacity(1);
    }
    manualSnapTween = gsap.to(proxy, {
      p: targetP,
      duration: prefersReduced ? 0.01 : 0.78,
      ease: 'power3.inOut',
      onUpdate: () => {
        if (stage3d?.supported) stage3d.setManualSnap(proxy.p);
        applyRelayUI(proxy.p);
      },
      onComplete: () => {
        manualSnapTween = null;
      },
    });
  });
}

// Apply Act 3 Clutter Icon fold (0 = scattered cloud, 1 = tucked behind intact GrassBag Logo)
function applyClutterProgress(p) {
  const isMobile = window.innerWidth < 720;
  const xMul = isMobile ? 0.42 : 1;
  const yMul = isMobile ? 0.52 : 1;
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
    // Slight stagger per icon for organic choreography
    const stagger = (idx % 5) * 0.045;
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
    const sc = lerp(0.92, 1.12, smoothstep(0.12, 0.85, p));
    clutterAnchorIcon.style.transform = `scale(${sc.toFixed(3)})`;
  }
}

// Apply Act 5 Finale micro-card convergence & intact Logo landing into 3D phone
function applyFinaleProgress(p) {
  const isMobile = window.innerWidth < 720;
  const xMul = isMobile ? 0.44 : 1;
  const yMul = isMobile ? 0.65 : 1;
  const cardT = smoothstep(0.06, 0.62, p);
  const logoT = smoothstep(0.32, 0.82, p);
  const showAfter = p >= 0.56;

  if (finaleTitleBefore && finaleTitleAfter) {
    finaleTitleBefore.classList.toggle('is-active', !showAfter);
    finaleTitleAfter.classList.toggle('is-active', showAfter);
  }

  finaleCards.forEach((el, idx) => {
    const fx = parseFloat(el.style.getPropertyValue('--fx')) || 0;
    const fy = parseFloat(el.style.getPropertyValue('--fy')) || 0;
    const stagger = (idx % 4) * 0.05;
    const lt = clamp((cardT - stagger) / (1 - stagger * 0.6), 0, 1);
    const tx = lerp(fx * xMul, 0, lt);
    const ty = lerp(fy * yMul, 18, lt);
    const sc = lerp(1, 0.42, lt);
    const op = lerp(1, 0, smoothstep(0.55, 0.96, lt));
    el.style.transform = `translate(${tx.toFixed(1)}px, ${ty.toFixed(1)}px) scale(${sc.toFixed(3)})`;
    el.style.opacity = op.toFixed(3);
  });

  if (finaleLogoFlyer) {
    // Graceful arc directly into the exact projected 3D phone pedestal!
    let targetX = window.innerWidth * 0.5;
    let targetY = window.innerHeight * 0.62;
    if (stage3d?.supported && stage3d.getPhoneHomeIconPos) {
      const iconPos = stage3d.getPhoneHomeIconPos();
      targetX = iconPos.x;
      targetY = iconPos.y;
    }
    const startX = window.innerWidth * 0.5;
    const startY = Math.max(255, targetY - (isMobile ? 160 : 190));
    const curX = lerp(startX, targetX, logoT);
    const curY = lerp(startY, targetY, logoT) - Math.sin(logoT * Math.PI) * 28;
    const sc = lerp(isMobile ? 0.96 : 1.04, isMobile ? 0.52 : 0.62, logoT);
    const op = smoothstep(0.0, 0.14, p) * (1 - smoothstep(0.70, 0.78, p));
    finaleLogoFlyer.style.left = `${curX.toFixed(1)}px`;
    finaleLogoFlyer.style.top = `${curY.toFixed(1)}px`;
    finaleLogoFlyer.style.transform = `translate(-50%, -50%) scale(${sc.toFixed(3)})`;
    finaleLogoFlyer.style.opacity = op.toFixed(3);
  }
}

// Compute active scroll stage and steer persistent WebGL2 3D camera seamlessly
function syncScrollStages() {
  const vh = window.innerHeight;
  const scrollY = window.scrollY;

  // Act 1 → Act 2 transition (use getDocTop, NEVER offsetTop!)
  const relayTop = getDocTop(relayEl);
  const relayHeight = relayEl ? relayEl.offsetHeight : vh * 2;
  const relayEnd = relayTop + relayHeight - vh;

  // Act 3 Clutter fold progress
  let clutterP = 0;
  if (clutterStageEl) {
    const cTop = getDocTop(clutterStageEl);
    const cSpan = Math.max(1, clutterStageEl.offsetHeight - vh);
    clutterP = clamp((scrollY - cTop) / cSpan, 0, 1);
    applyClutterProgress(clutterP);
  }

  // Act 5 Finale progress
  let finaleP = 0;
  const finaleTop = getDocTop(finaleEl);
  const finaleSpan = finaleEl ? Math.max(1, finaleEl.offsetHeight - vh) : 1;
  finaleP = clamp((scrollY - finaleTop) / finaleSpan, 0, 1);

  // Determine which 3D mode owns the persistent canvas BEFORE projecting DOM overlays!
  if (stage3d?.supported) {
    if (scrollY < relayTop - vh * 0.08) {
      stage3d.setMode('hero');
      const heroFade = 1 - smoothstep(relayTop - vh * 0.42, relayTop - vh * 0.08, scrollY);
      stage3d.setOpacity(Math.max(0.18, heroFade));
    } else if (scrollY <= relayEnd + vh * 0.25) {
      stage3d.setMode('relay');
      const relayPNow = clamp((scrollY - relayTop) / Math.max(1, relayEnd - relayTop), 0, 1);
      stage3d.setRelayProgress(relayPNow);
      const inFade = smoothstep(relayTop - vh * 0.08, relayTop + vh * 0.14, scrollY);
      const outFade = 1 - smoothstep(relayEnd - vh * 0.05, relayEnd + vh * 0.22, scrollY);
      stage3d.setOpacity(Math.min(inFade, outFade));
    } else if (scrollY >= finaleTop - vh * 0.45 && scrollY <= finaleTop + finaleSpan + vh * 0.45) {
      stage3d.setMode('finale');
      stage3d.setFinaleProgress(finaleP);
      const fIn = smoothstep(finaleTop - vh * 0.42, finaleTop - vh * 0.06, scrollY);
      const fOut = 1 - smoothstep(finaleTop + finaleSpan + vh * 0.02, finaleTop + finaleSpan + vh * 0.36, scrollY);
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
    applyRelayUI(relayP);
  }
  applyFinaleProgress(finaleP);
}

window.addEventListener('scroll', syncScrollStages, { passive: true });
window.addEventListener('resize', syncScrollStages, { passive: true });
syncScrollStages();

// Gentle entrance reveals for non-pinned editorial cards using GSAP ScrollTrigger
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

// Read-only / verification helper for automated visual audit
window.__GB_SITE_DEBUG__ = {
  getInfo() {
    return {
      scrollY: window.scrollY,
      hasLenis: Boolean(lenis),
      stage3d: stage3d?.supported ? stage3d.getDebugInfo() : { webgl2: false, reason: stage3d?.reason || 'disabled' },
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
    if (stage3d?.supported) {
      stage3d.setManualSnap(null);
    }
    syncScrollStages();
    return true;
  },
  forceRender() {
    syncScrollStages();
    if (stage3d?.supported) stage3d.renderNow();
  },
};
