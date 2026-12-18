/**
 * GrassBag Studio Ambient Atmosphere Layer
 * Subtle drifting studio depth motes on an ultra-light 2D canvas.
 * Pauses cleanly when hidden or when prefers-reduced-motion is active.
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
  let pointerX = 0.5;
  let pointerY = 0.35;
  let theme = document.documentElement.dataset.theme === 'light' ? 'light' : 'dark';

  const motes = [];
  const MOTE_COUNT = 28;
  for (let i = 0; i < MOTE_COUNT; i += 1) {
    const seed = (i + 1) * 9301 + 49297;
    motes.push({
      x: ((seed * 17) % 1000) / 1000,
      y: ((seed * 31) % 1000) / 1000,
      size: 0.75 + ((i * 7) % 9) * 0.14,
      speed: 0.003 + ((i * 13) % 7) * 0.0012,
      drift: (i % 2 === 0 ? 1 : -1) * (0.0015 + (i % 5) * 0.0005),
      phase: i * 0.85,
      depth: 0.35 + (i % 4) * 0.2,
    });
  }

  function resize() {
    dpr = Math.min(window.devicePixelRatio || 1, 2);
    width = Math.max(1, window.innerWidth);
    height = Math.max(1, window.innerHeight);
    canvas.width = Math.round(width * dpr);
    canvas.height = Math.round(height * dpr);
    ctx.setTransform(dpr, 0, 0, dpr, 0, 0);
    if (reduceMotion) draw(0);
  }

  function draw(timeSec) {
    ctx.clearRect(0, 0, width, height);
    const isDark = theme !== 'light';
    for (let i = 0; i < motes.length; i += 1) {
      const m = motes[i];
      const yPos = (((m.y - timeSec * m.speed) % 1) + 1) % 1;
      const xPos = (((m.x + Math.sin(timeSec * 0.35 + m.phase) * 0.014 + m.drift * timeSec * 0.28) % 1) + 1) % 1;
      const sx = xPos * width + (pointerX - 0.5) * -18 * m.depth;
      const sy = yPos * height + (pointerY - 0.5) * -12 * m.depth;
      const fade = 0.22 + 0.78 * Math.sin(yPos * Math.PI);
      const alpha = (isDark ? 0.24 : 0.14) * m.depth * fade;
      ctx.fillStyle = isDark
        ? (i % 4 === 0 ? `rgba(122, 198, 240, ${alpha.toFixed(3)})` : `rgba(226, 238, 248, ${alpha.toFixed(3)})`)
        : (i % 4 === 0 ? `rgba(41, 110, 150, ${alpha.toFixed(3)})` : `rgba(18, 36, 52, ${alpha.toFixed(3)})`);
      ctx.beginPath();
      ctx.arc(sx, sy, m.size, 0, Math.PI * 2);
      ctx.fill();
    }
  }

  function tick(ts) {
    if (document.hidden) {
      rafId = null;
      return;
    }
    draw(ts / 1000);
    rafId = requestAnimationFrame(tick);
  }

  window.addEventListener('resize', resize, { passive: true });
  window.addEventListener('pointermove', (e) => {
    pointerX = e.clientX / Math.max(1, window.innerWidth);
    pointerY = e.clientY / Math.max(1, window.innerHeight);
  }, { passive: true });
  document.addEventListener('visibilitychange', () => {
    if (!document.hidden && !reduceMotion && !rafId) {
      rafId = requestAnimationFrame(tick);
    }
  });
  document.addEventListener('gb-theme-change', (e) => {
    theme = e.detail && e.detail.theme === 'light' ? 'light' : 'dark';
    if (reduceMotion) draw(0);
  });

  resize();
  if (!reduceMotion) {
    rafId = requestAnimationFrame(tick);
  }
})();
