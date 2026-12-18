/**
 * GrassBag Studio Ambient Atmosphere Layer
 * Subtle drafting coordinates & drifting dust motes on a 2D canvas.
 * Pauses automatically when offscreen or when prefers-reduced-motion is active.
 */
(function () {
  'use strict';

  const canvas = document.getElementById('studio-atmosphere');
  if (!canvas) return;

  const ctx = canvas.getContext('2d');
  if (!ctx) return;

  const reduceMotion = window.matchMedia && window.matchMedia('(prefers-reduced-motion: reduce)').matches;
  let width = 0;
  let height = 0;
  let dpr = 1;
  let rafId = null;
  let isVisible = true;
  let pointerX = 0.5;
  let pointerY = 0.35;
  let scrollRatio = 0;
  let theme = document.documentElement.dataset.theme === 'light' ? 'light' : 'dark';

  const motes = [];
  const MOTE_COUNT = 34;

  function seedMotes() {
    motes.length = 0;
    for (let i = 0; i < MOTE_COUNT; i += 1) {
      const seed = (i + 1) * 9301 + 49297;
      const rx = ((seed * 17) % 1000) / 1000;
      const ry = ((seed * 31) % 1000) / 1000;
      motes.push({
        x: rx,
        y: ry,
        size: 0.9 + ((i * 7) % 10) * 0.14,
        speed: 0.004 + ((i * 13) % 9) * 0.0014,
        drift: ((i % 2 === 0) ? 1 : -1) * (0.002 + (i % 5) * 0.0007),
        phase: i * 0.72,
        depth: 0.35 + (i % 4) * 0.22,
      });
    }
  }

  function resize() {
    const rect = canvas.parentElement
      ? canvas.parentElement.getBoundingClientRect()
      : { width: window.innerWidth, height: window.innerHeight };
    dpr = Math.min(window.devicePixelRatio || 1, 2);
    width = Math.max(1, Math.round(rect.width));
    height = Math.max(1, Math.round(rect.height));
    canvas.width = Math.round(width * dpr);
    canvas.height = Math.round(height * dpr);
    ctx.setTransform(dpr, 0, 0, dpr, 0, 0);
    if (reduceMotion) renderFrame(0);
  }

  function renderFrame(timeSec) {
    ctx.clearRect(0, 0, width, height);

    const isDark = theme !== 'light';
    const px = pointerX * width;
    const py = pointerY * height;

    // Subtle pointer-following overhead key light pool
    const spotRadius = Math.max(width, height) * 0.56;
    const grad = ctx.createRadialGradient(px, py * 0.72, 12, px, py * 0.72, spotRadius);
    if (isDark) {
      grad.addColorStop(0, 'rgba(88, 166, 212, 0.085)');
      grad.addColorStop(0.45, 'rgba(225, 232, 240, 0.032)');
      grad.addColorStop(1, 'rgba(0, 0, 0, 0)');
    } else {
      grad.addColorStop(0, 'rgba(255, 255, 255, 0.55)');
      grad.addColorStop(0.48, 'rgba(41, 110, 150, 0.035)');
      grad.addColorStop(1, 'rgba(255, 255, 255, 0)');
    }
    ctx.fillStyle = grad;
    ctx.fillRect(0, 0, width, height);

    // Subtle calibrated crosshair ring centered on rig as it assembles
    const ringAlpha = (isDark ? 0.09 : 0.08) * (1 - Math.min(1, Math.max(0, (scrollRatio - 0.78) / 0.16)));
    if (ringAlpha > 0.004) {
      const cx = width * 0.5;
      const cy = height * 0.54;
      const baseR = Math.min(width, height) * (0.38 - scrollRatio * 0.06);
      ctx.save();
      ctx.strokeStyle = isDark
        ? `rgba(244, 243, 238, ${ringAlpha.toFixed(3)})`
        : `rgba(20, 20, 19, ${ringAlpha.toFixed(3)})`;
      ctx.lineWidth = 1;
      ctx.setLineDash([4, 10]);
      ctx.beginPath();
      ctx.arc(cx, cy, baseR, 0, Math.PI * 2);
      ctx.stroke();
      ctx.setLineDash([]);
      ctx.restore();
    }

    // Subtle ambient depth motes
    for (let i = 0; i < motes.length; i += 1) {
      const m = motes[i];
      const yPos = ((m.y - timeSec * m.speed) % 1 + 1) % 1;
      const xWave = Math.sin(timeSec * 0.4 + m.phase) * 0.012 + m.drift * timeSec * 0.35;
      const xPos = ((m.x + xWave) % 1 + 1) % 1;
      const sx = xPos * width + (pointerX - 0.5) * -22 * m.depth;
      const sy = yPos * height + (pointerY - 0.5) * -14 * m.depth;
      const distFade = 0.25 + 0.75 * Math.sin(yPos * Math.PI);
      const alpha = (isDark ? 0.22 : 0.16) * m.depth * distFade;
      ctx.fillStyle = isDark
        ? (i % 5 === 0 ? `rgba(127, 192, 232, ${alpha.toFixed(3)})` : `rgba(244, 243, 238, ${alpha.toFixed(3)})`)
        : (i % 5 === 0 ? `rgba(41, 110, 150, ${alpha.toFixed(3)})` : `rgba(20, 20, 19, ${alpha.toFixed(3)})`);
      ctx.beginPath();
      ctx.arc(sx, sy, m.size, 0, Math.PI * 2);
      ctx.fill();
    }
  }

  function loop(ts) {
    if (!isVisible || reduceMotion) {
      rafId = null;
      return;
    }
    renderFrame(ts * 0.001);
    rafId = window.requestAnimationFrame(loop);
  }

  function start() {
    if (reduceMotion) {
      renderFrame(0);
      return;
    }
    if (rafId == null && isVisible) {
      rafId = window.requestAnimationFrame(loop);
    }
  }

  function stop() {
    if (rafId != null) {
      window.cancelAnimationFrame(rafId);
      rafId = null;
    }
  }

  seedMotes();
  resize();

  window.addEventListener('resize', resize, { passive: true });
  window.addEventListener('pointermove', (e) => {
    if (window.innerWidth < 768) return;
    pointerX = e.clientX / Math.max(1, window.innerWidth);
    pointerY = e.clientY / Math.max(1, window.innerHeight);
  }, { passive: true });

  const theater = document.getElementById('assembly');
  if (theater && 'IntersectionObserver' in window) {
    const io = new IntersectionObserver((entries) => {
      isVisible = Boolean(entries[0] && entries[0].isIntersecting);
      if (isVisible) start();
      else stop();
    }, { threshold: 0.01 });
    io.observe(theater);
  }

  // Listen to state updates from app.js
  window.__grassbagAtmosphere = {
    setTheme(nextTheme) {
      theme = nextTheme === 'light' ? 'light' : 'dark';
      if (reduceMotion) renderFrame(0);
    },
    setProgress(p) {
      scrollRatio = Math.max(0, Math.min(1, Number(p) || 0));
      if (reduceMotion) renderFrame(0);
    },
  };

  start();
})();
