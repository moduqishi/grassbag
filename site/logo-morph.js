/**
 * GrassBag Logo Morph & Unified Canvas 2D Physics Engine
 * Renders the authentic GrassBag mascot vector geometry from `site/assets/brand-mark.svg`,
 * samples true-silhouette particles, and drives a continuous scroll-scrubbed transformation
 * across Acts 1-5: sculpted arrival -> 3D shatter -> DSH magnetic bridge & snap ->
 * gravitational mini-tool vortex -> focused workspace field -> grand convergence into smartphone.
 */
(function (global) {
  'use strict';

  // Exact vector paths extracted verbatim from site/assets/brand-mark.svg (viewBox 0 0 64 64)
  const GB_PATHS = {
    leftLeaf: 'M30.2 19.6 C24.6 15.8 20.4 10.6 23.6 7.4 C26.6 4.4 31.8 9.2 32.4 18.2 Z',
    rightLeaf: 'M33.4 19.2 C34.8 9.6 41.2 4.6 45.2 7.2 C49.0 9.6 45.2 16.0 37.2 19.8 Z',
    body: 'M24.2 19.8 C27.2 18.6 36.8 18.6 39.8 19.8 C40.8 20.2 41.6 21.0 42.2 21.8 C49.4 25.4 52.8 34.4 51.6 43.4 C50.3 52.6 42.8 57.2 32 57.2 C21.2 57.2 13.7 52.6 12.4 43.4 C11.2 34.4 14.6 25.4 21.8 21.8 C22.4 21.0 23.2 20.2 24.2 19.8 Z',
    highlight: 'M22.5 25.5 C17.6 29.2 15.8 35.8 16.8 42.5 C18.5 34.8 23.6 29.2 33.5 27.6 C28.5 25.2 25.0 24.6 22.5 25.5 Z',
    ribbon: 'M21 21.6 Q32 25.6 43 21.6',
  };

  const PART_DEFS = [
    { id: 'body', kind: 'body', z: -6, sx: 0.0, sy: 0.24, sz: -0.6, rx: -0.5, ry: 0.8, rz: -0.18 },
    { id: 'leftLeaf', kind: 'leftLeaf', z: 4, sx: -0.95, sy: -0.82, sz: 0.4, rx: 1.1, ry: -0.9, rz: -0.85 },
    { id: 'rightLeaf', kind: 'rightLeaf', z: 5, sx: 0.92, sy: -0.86, sz: 0.5, rx: -0.9, ry: 1.0, rz: 0.92 },
    { id: 'ribbon', kind: 'ribbon', z: 10, sx: -0.45, sy: -0.22, sz: 0.9, rx: 0.8, ry: 0.4, rz: 0.42 },
    { id: 'eyeL', kind: 'eyeL', z: 13, sx: -0.65, sy: 0.14, sz: 1.15, rx: 0.3, ry: -1.1, rz: -0.3 },
    { id: 'eyeR', kind: 'eyeR', z: 13, sx: 0.65, sy: 0.16, sz: 1.1, rx: -0.4, ry: 1.0, rz: 0.35 },
    { id: 'highlight', kind: 'highlight', z: 8, sx: -0.78, sy: 0.48, sz: 0.72, rx: 0.7, ry: 0.5, rz: -0.55 },
  ];

  function clamp(v, lo, hi) {
    return v < lo ? lo : v > hi ? hi : v;
  }

  function lerp(a, b, t) {
    return a + (b - a) * t;
  }

  function smoothstep(edge0, edge1, x) {
    const t = clamp((x - edge0) / (edge1 - edge0 || 1e-6), 0, 1);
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

  function easeOutBack(t) {
    const x = clamp(t, 0, 1);
    const c1 = 1.70158;
    const c3 = c1 + 1;
    return 1 + c3 * Math.pow(x - 1, 3) + c1 * Math.pow(x - 1, 2);
  }

  function hash(n) {
    const s = Math.sin(n * 127.1 + 311.7) * 43758.5453123;
    return s - Math.floor(s);
  }

  function createEngine(canvas) {
    const ctx = canvas.getContext('2d', { alpha: true });
    if (!ctx) return null;

    // Prebuild Path2D objects once for crisp 60fps drawing
    const paths = {
      leftLeaf: new Path2D(GB_PATHS.leftLeaf),
      rightLeaf: new Path2D(GB_PATHS.rightLeaf),
      body: new Path2D(GB_PATHS.body),
      highlight: new Path2D(GB_PATHS.highlight),
      ribbon: new Path2D(GB_PATHS.ribbon),
    };

    // Offscreen mask cache for true-silhouette logo particle sampling
    const SAMPLE_RES = 160;
    const offMask = document.createElement('canvas');
    offMask.width = SAMPLE_RES;
    offMask.height = SAMPLE_RES;
    const offCtx = offMask.getContext('2d');

    // Offscreen crisp cutout logo stamp (for super clean metallic composite)
    const STAMP_RES = 512;
    const stampCanvas = document.createElement('canvas');
    stampCanvas.width = STAMP_RES;
    stampCanvas.height = STAMP_RES;
    const stampCtx = stampCanvas.getContext('2d');

    function buildBrandStamp() {
      const s = STAMP_RES / 64;
      stampCtx.clearRect(0, 0, STAMP_RES, STAMP_RES);
      stampCtx.save();
      stampCtx.scale(s, s);

      // Rich brand gradient anchored to canonical #58A6D4 -> #296E96 -> #194866
      const grad = stampCtx.createLinearGradient(9, 4, 55, 60);
      grad.addColorStop(0, '#7AC2EC');
      grad.addColorStop(0.28, '#58A6D4');
      grad.addColorStop(0.68, '#296E96');
      grad.addColorStop(1, '#163F5A');
      stampCtx.fillStyle = grad;
      stampCtx.fill(paths.leftLeaf);
      stampCtx.fill(paths.rightLeaf);
      stampCtx.fill(paths.body);

      // Crisp inner crescent highlight
      const hiGrad = stampCtx.createLinearGradient(16, 24, 34, 44);
      hiGrad.addColorStop(0, 'rgba(255, 255, 255, 0.42)');
      hiGrad.addColorStop(1, 'rgba(255, 255, 255, 0.05)');
      stampCtx.fillStyle = hiGrad;
      stampCtx.fill(paths.highlight);

      // Soft bottom bounce reflection inside silhouette
      stampCtx.save();
      stampCtx.globalCompositeOperation = 'source-atop';
      const rim = stampCtx.createRadialGradient(24, 18, 4, 32, 36, 36);
      rim.addColorStop(0, 'rgba(255, 255, 255, 0.24)');
      rim.addColorStop(0.55, 'rgba(88, 166, 212, 0.06)');
      rim.addColorStop(1, 'rgba(13, 35, 52, 0.35)');
      stampCtx.fillStyle = rim;
      stampCtx.fillRect(0, 0, 64, 64);

      // Top razor specular edge
      stampCtx.strokeStyle = 'rgba(220, 243, 255, 0.55)';
      stampCtx.lineWidth = 0.7;
      stampCtx.stroke(paths.body);
      stampCtx.restore();

      // Punch authentic mask cutouts: curved drawstring ribbon + dual rounded eyes
      stampCtx.globalCompositeOperation = 'destination-out';
      stampCtx.strokeStyle = '#000';
      stampCtx.lineWidth = 2.7;
      stampCtx.lineCap = 'round';
      stampCtx.stroke(paths.ribbon);

      drawRoundRect(stampCtx, 25.6, 34.2, 4.4, 7.4, 2.2);
      stampCtx.fillStyle = '#000';
      stampCtx.fill();

      drawRoundRect(stampCtx, 36.4, 34.2, 4.4, 7.4, 2.2);
      stampCtx.fill();

      stampCtx.restore();
    }

    function drawRoundRect(c, x, y, w, h, r) {
      c.beginPath();
      c.moveTo(x + r, y);
      c.lineTo(x + w - r, y);
      c.quadraticCurveTo(x + w, y, x + w, y + r);
      c.lineTo(x + w, y + h - r);
      c.quadraticCurveTo(x + w, y + h, x + w - r, y + h);
      c.lineTo(x + r, y + h);
      c.quadraticCurveTo(x, y + h, x, y + h - r);
      c.lineTo(x, y + r);
      c.quadraticCurveTo(x, y, x + r, y);
      c.closePath();
    }

    // Sample exact GrassBag mascot pixel silhouette into luminous particle coordinates
    const logoParticles = [];
    const sparkParticles = [];
    const debrisShards = [];
    const vortexParticles = [];

    function sampleLogoParticles() {
      offCtx.clearRect(0, 0, SAMPLE_RES, SAMPLE_RES);
      const s = SAMPLE_RES / 64;
      offCtx.save();
      offCtx.scale(s, s);
      offCtx.fillStyle = '#FFFFFF';
      offCtx.fill(paths.leftLeaf);
      offCtx.fill(paths.rightLeaf);
      offCtx.fill(paths.body);
      offCtx.globalCompositeOperation = 'destination-out';
      offCtx.strokeStyle = '#000';
      offCtx.lineWidth = 2.7;
      offCtx.lineCap = 'round';
      offCtx.stroke(paths.ribbon);
      drawRoundRect(offCtx, 25.6, 34.2, 4.4, 7.4, 2.2);
      offCtx.fill();
      drawRoundRect(offCtx, 36.4, 34.2, 4.4, 7.4, 2.2);
      offCtx.fill();
      offCtx.restore();

      const img = offCtx.getImageData(0, 0, SAMPLE_RES, SAMPLE_RES).data;
      logoParticles.length = 0;
      const step = 3;
      let idx = 0;
      for (let y = 0; y < SAMPLE_RES; y += step) {
        for (let x = 0; x < SAMPLE_RES; x += step) {
          const alpha = img[(y * SAMPLE_RES + x) * 4 + 3];
          if (alpha > 120) {
            const jx = (hash(idx * 3.1) - 0.5) * 0.6;
            const jy = (hash(idx * 7.3) - 0.5) * 0.6;
            const nx = (x + jx) / SAMPLE_RES - 0.5; // -0.5..0.5
            const ny = (y + jy) / SAMPLE_RES - 0.5;
            const angle = Math.atan2(ny, nx) + (hash(idx * 11.7) - 0.5) * 0.85;
            const dist = Math.hypot(nx, ny);
            const isEdge =
              x < step || y < step ||
              x + step >= SAMPLE_RES || y + step >= SAMPLE_RES ||
              img[(y * SAMPLE_RES + (x - step)) * 4 + 3] < 80 ||
              img[(y * SAMPLE_RES + (x + step)) * 4 + 3] < 80 ||
              img[((y - step) * SAMPLE_RES + x) * 4 + 3] < 80 ||
              img[((y + step) * SAMPLE_RES + x) * 4 + 3] < 80;

            const tone = clamp(0.15 + (0.5 - ny) * 0.85 + (hash(idx * 19.1) - 0.5) * 0.18, 0, 1);
            logoParticles.push({
              nx,
              ny,
              nz: (hash(idx * 5.9) - 0.5) * 0.24,
              exAngle: angle,
              exRadius: 0.42 + hash(idx * 13.7) * 0.92 + dist * 0.55,
              exZ: (hash(idx * 17.3) - 0.5) * 1.1,
              exYBias: (hash(idx * 23.1) - 0.52) * 0.55,
              spiralDir: idx % 2 === 0 ? 1 : -1,
              size: isEdge ? 1.55 + hash(idx * 29.3) * 1.15 : 1.15 + hash(idx * 31.1) * 1.0,
              tone,
              isEdge,
              phase: hash(idx * 37.9) * Math.PI * 2,
              relaySide: nx < 0 ? -1 : 1,
              convergeAngle: hash(idx * 41.3) * Math.PI * 2,
              convergeDist: 0.55 + hash(idx * 43.7) * 0.95,
              convergeDelay: hash(idx * 47.1) * 0.36,
            });
            idx += 1;
          }
        }
      }

      // Build floating shard ribbons for Act 5 convergence (representing UI fragments)
      debrisShards.length = 0;
      for (let i = 0; i < 28; i += 1) {
        const a = (i / 28) * Math.PI * 2 + (hash(i * 5.1) - 0.5) * 0.28;
        debrisShards.push({
          angle: a,
          dist: 0.42 + hash(i * 9.7) * 0.46,
          w: 22 + hash(i * 11.3) * 44,
          h: 6 + hash(i * 13.1) * 14,
          rot: (hash(i * 17.9) - 0.5) * 2.4,
          spin: (hash(i * 19.3) - 0.5) * 3.2,
          delay: hash(i * 23.7) * 0.28,
          hueKind: i % 4,
        });
      }

      // Vortex dust streamlines for Act 3 gravitational pull
      vortexParticles.length = 0;
      for (let i = 0; i < 92; i += 1) {
        vortexParticles.push({
          baseAngle: hash(i * 3.7) * Math.PI * 2,
          baseR: 0.14 + hash(i * 7.1) * 0.56,
          speed: 0.65 + hash(i * 11.9) * 1.15,
          len: 0.04 + hash(i * 13.7) * 0.08,
          width: 0.8 + hash(i * 17.1) * 1.2,
          hueKind: i % 3,
        });
      }
    }

    function spawnSnapSparks(cx, cy, intensity = 1) {
      sparkParticles.length = 0;
      const count = 88;
      for (let i = 0; i < count; i += 1) {
        const isUp = i % 2 === 0;
        const spread = (hash(i * 2.9 + performance.now() * 0.001) - 0.5) * 1.35;
        const angle = (isUp ? -Math.PI / 2 : Math.PI / 2) + spread;
        const speed = (130 + hash(i * 6.3) * 460) * intensity;
        sparkParticles.push({
          x: cx + (hash(i * 8.1) - 0.5) * 18,
          y: cy + (hash(i * 9.3) - 0.5) * 14,
          vx: Math.cos(angle) * speed,
          vy: Math.sin(angle) * speed,
          life: 1,
          decay: 0.95 + hash(i * 11.7) * 1.1,
          size: 1.4 + hash(i * 13.3) * 2.4,
          warm: i % 5 === 0,
        });
      }
    }

    buildBrandStamp();
    sampleLogoParticles();

    let width = 1440;
    let height = 900;
    let dpr = 1;
    let theme = document.documentElement.dataset.theme === 'light' ? 'light' : 'dark';
    let manualSnapImpulse = 0;
    let manualSnapRing = 0;
    let shakeEnergy = 0;
    let lastSnapCrossed = false;
    let manualDisconnectOverride = null; // null = follow scroll, true/false = user clicked
    let lastTime = performance.now();

    function resize() {
      dpr = Math.min(window.devicePixelRatio || 1, 2);
      width = Math.max(1, window.innerWidth);
      height = Math.max(1, window.innerHeight);
      canvas.width = Math.round(width * dpr);
      canvas.height = Math.round(height * dpr);
      canvas.style.width = width + 'px';
      canvas.style.height = height + 'px';
      ctx.setTransform(dpr, 0, 0, dpr, 0, 0);
    }

    function setTheme(nextTheme) {
      theme = nextTheme === 'light' ? 'light' : 'dark';
    }

    function triggerSnapFeedback(disconnected) {
      manualDisconnectOverride = disconnected;
      if (disconnected) {
        manualSnapImpulse = 1.0;
        manualSnapRing = 0.001;
        shakeEnergy = 1.0;
        spawnSnapSparks(width * 0.5, height * 0.5, 1.05);
      } else {
        manualSnapRing = 0.001;
        shakeEnergy = 0.35;
      }
    }

    function drawLogoPart(part, scale, cx, cy, tx, ty, rot, alpha, isDark, glowBoost) {
      if (alpha <= 0.005) return;
      ctx.save();
      ctx.globalAlpha = clamp(alpha, 0, 1);
      ctx.translate(cx + tx, cy + ty);
      ctx.rotate(rot);
      const s = scale / 64;
      ctx.scale(s, s);
      ctx.translate(-32, -32);

      const fillGrad = ctx.createLinearGradient(10, 6, 54, 58);
      if (isDark) {
        fillGrad.addColorStop(0, '#85CAF2');
        fillGrad.addColorStop(0.35, '#58A6D4');
        fillGrad.addColorStop(0.75, '#296E96');
        fillGrad.addColorStop(1, '#194866');
      } else {
        fillGrad.addColorStop(0, '#62B1DE');
        fillGrad.addColorStop(0.45, '#296E96');
        fillGrad.addColorStop(1, '#143A52');
      }

      if (part.kind === 'body') {
        if (glowBoost > 0.02) {
          ctx.shadowColor = isDark ? 'rgba(88, 166, 212, 0.55)' : 'rgba(41, 110, 150, 0.28)';
          ctx.shadowBlur = 24 * glowBoost;
        }
        ctx.fillStyle = fillGrad;
        ctx.fill(paths.body);
        ctx.strokeStyle = isDark ? 'rgba(206, 238, 255, 0.58)' : 'rgba(255, 255, 255, 0.65)';
        ctx.lineWidth = 0.85;
        ctx.stroke(paths.body);
      } else if (part.kind === 'leftLeaf') {
        ctx.fillStyle = fillGrad;
        ctx.fill(paths.leftLeaf);
        ctx.strokeStyle = isDark ? 'rgba(210, 240, 255, 0.45)' : 'rgba(255,255,255,0.5)';
        ctx.lineWidth = 0.65;
        ctx.stroke(paths.leftLeaf);
      } else if (part.kind === 'rightLeaf') {
        ctx.fillStyle = fillGrad;
        ctx.fill(paths.rightLeaf);
        ctx.strokeStyle = isDark ? 'rgba(210, 240, 255, 0.45)' : 'rgba(255,255,255,0.5)';
        ctx.lineWidth = 0.65;
        ctx.stroke(paths.rightLeaf);
      } else if (part.kind === 'ribbon') {
        ctx.strokeStyle = isDark ? 'rgba(225, 245, 255, 0.92)' : 'rgba(255, 255, 255, 0.95)';
        ctx.lineWidth = 2.7;
        ctx.lineCap = 'round';
        ctx.shadowColor = 'rgba(126, 204, 245, 0.7)';
        ctx.shadowBlur = 10;
        ctx.stroke(paths.ribbon);
      } else if (part.kind === 'eyeL') {
        ctx.fillStyle = isDark ? '#EBF7FF' : '#FFFFFF';
        ctx.shadowColor = 'rgba(160, 224, 255, 0.8)';
        ctx.shadowBlur = 12;
        drawRoundRect(ctx, 25.6, 34.2, 4.4, 7.4, 2.2);
        ctx.fill();
      } else if (part.kind === 'eyeR') {
        ctx.fillStyle = isDark ? '#EBF7FF' : '#FFFFFF';
        ctx.shadowColor = 'rgba(160, 224, 255, 0.8)';
        ctx.shadowBlur = 12;
        drawRoundRect(ctx, 36.4, 34.2, 4.4, 7.4, 2.2);
        ctx.fill();
      } else if (part.kind === 'highlight') {
        ctx.fillStyle = isDark ? 'rgba(232, 248, 255, 0.46)' : 'rgba(255, 255, 255, 0.62)';
        ctx.fill(paths.highlight);
      }
      ctx.restore();
    }

    function drawSculptedLogo(cx, cy, size, alpha, tiltX, tiltY, sheenPos, isDark, glowStrength) {
      if (alpha <= 0.005 || size <= 2) return;
      ctx.save();
      ctx.globalAlpha = clamp(alpha, 0, 1);
      ctx.translate(cx, cy);

      // Subtle volumetric aura behind emblem
      const auraR = size * 0.96;
      const aura = ctx.createRadialGradient(0, size * 0.02, size * 0.12, 0, 0, auraR);
      if (isDark) {
        aura.addColorStop(0, `rgba(88, 166, 212, ${(0.32 * glowStrength).toFixed(3)})`);
        aura.addColorStop(0.45, `rgba(41, 110, 150, ${(0.12 * glowStrength).toFixed(3)})`);
        aura.addColorStop(1, 'rgba(5, 7, 11, 0)');
      } else {
        aura.addColorStop(0, `rgba(88, 166, 212, ${(0.20 * glowStrength).toFixed(3)})`);
        aura.addColorStop(0.5, `rgba(41, 110, 150, ${(0.07 * glowStrength).toFixed(3)})`);
        aura.addColorStop(1, 'rgba(244, 247, 250, 0)');
      }
      ctx.fillStyle = aura;
      ctx.beginPath();
      ctx.arc(0, 0, auraR, 0, Math.PI * 2);
      ctx.fill();

      // Subtle 3D perspective skew from pointer / scroll
      const scaleX = 1 - Math.abs(tiltX) * 0.06;
      const scaleY = 1 - Math.abs(tiltY) * 0.04;
      ctx.transform(scaleX, tiltY * 0.055, tiltX * 0.065, scaleY, 0, 0);

      // Layered bevel extrusion slices for true sculpted dimensionality
      const layers = 6;
      const depth = size * 0.045;
      for (let i = layers; i >= 1; i -= 1) {
        const frac = i / layers;
        ctx.save();
        ctx.globalAlpha = clamp(alpha * (isDark ? 0.28 : 0.18) * (1 - frac * 0.4), 0, 1);
        ctx.translate(-tiltX * frac * depth, -tiltY * frac * depth + frac * depth * 0.85);
        ctx.drawImage(stampCanvas, -size * 0.5, -size * 0.5, size, size);
        ctx.restore();
      }

      // Main razor-sharp authentic GrassBag mascot stamp
      ctx.drawImage(stampCanvas, -size * 0.5, -size * 0.5, size, size);

      // Subtle metallic sheen sweep clipped strictly to mascot alpha
      if (sheenPos >= -0.4 && sheenPos <= 1.4) {
        const sweepX = (sheenPos - 0.5) * size * 1.4;
        ctx.save();
        const sGrad = ctx.createLinearGradient(sweepX - size * 0.22, -size * 0.45, sweepX + size * 0.22, size * 0.45);
        sGrad.addColorStop(0, 'rgba(255,255,255,0)');
        sGrad.addColorStop(0.5, isDark ? 'rgba(232,248,255,0.28)' : 'rgba(255,255,255,0.34)');
        sGrad.addColorStop(1, 'rgba(255,255,255,0)');
        ctx.globalCompositeOperation = 'lighter';
        ctx.fillStyle = sGrad;
        ctx.beginPath();
        ctx.arc(0, 0, size * 0.42, 0, Math.PI * 2);
        ctx.fill();
        ctx.restore();
      }

      ctx.restore();
    }

    function drawCalibratedRings(cx, cy, baseR, alpha, timeSec, isDark, rotSpeed = 0.12) {
      if (alpha <= 0.005) return;
      ctx.save();
      ctx.translate(cx, cy);
      const strokeMain = isDark ? `rgba(182, 224, 248, ${(alpha * 0.34).toFixed(3)})` : `rgba(41, 110, 150, ${(alpha * 0.24).toFixed(3)})`;
      const strokeDim = isDark ? `rgba(182, 224, 248, ${(alpha * 0.14).toFixed(3)})` : `rgba(25, 72, 102, ${(alpha * 0.11).toFixed(3)})`;

      // Outer dashed caliper ring
      ctx.save();
      ctx.rotate(timeSec * rotSpeed);
      ctx.strokeStyle = strokeDim;
      ctx.lineWidth = 1;
      ctx.setLineDash([4, 14]);
      ctx.beginPath();
      ctx.arc(0, 0, baseR * 1.24, 0, Math.PI * 2);
      ctx.stroke();
      ctx.setLineDash([]);
      ctx.restore();

      // Inner crisp precision arcs
      ctx.save();
      ctx.rotate(-timeSec * rotSpeed * 1.35);
      ctx.strokeStyle = strokeMain;
      ctx.lineWidth = 1.25;
      for (let i = 0; i < 3; i += 1) {
        const a0 = (i * Math.PI * 2) / 3 + 0.16;
        ctx.beginPath();
        ctx.arc(0, 0, baseR * 0.96, a0, a0 + 0.95);
        ctx.stroke();
      }
      ctx.restore();

      ctx.restore();
    }

    function render(state) {
      const now = performance.now();
      const dt = Math.min(0.05, Math.max(0.001, (now - lastTime) / 1000));
      lastTime = now;

      const timeSec = now / 1000;
      const p = state.p; // 0..1 continuous timeline
      const pointerX = state.pointerX;
      const pointerY = state.pointerY;
      const isDark = theme !== 'light';
      const isMobile = width < 720;

      // Update spark physics
      if (manualSnapImpulse > 0) {
        manualSnapImpulse = Math.max(0, manualSnapImpulse - dt * 1.8);
      }
      if (manualSnapRing > 0) {
        manualSnapRing += dt * 1.65;
        if (manualSnapRing > 1.2) manualSnapRing = 0;
      }
      if (shakeEnergy > 0) {
        shakeEnergy = Math.max(0, shakeEnergy - dt * 4.2);
      }

      // Detect natural scroll crossing of Act 2 SNAP threshold (p = 0.305)
      const scrollDisconnected = p >= 0.305;
      const isDisconnected = manualDisconnectOverride !== null ? manualDisconnectOverride : scrollDisconnected;
      if (p > 0.21 && p < 0.42 && isDisconnected && !lastSnapCrossed) {
        manualSnapRing = 0.001;
        shakeEnergy = 0.92;
        spawnSnapSparks(width * 0.5, height * (isMobile ? 0.52 : 0.51), 0.95);
      }
      lastSnapCrossed = isDisconnected;

      // Apply subtle damped recoil camera shake
      const shakeAmp = shakeEnergy * shakeEnergy * 6.5;
      const shakeX = shakeAmp * Math.sin(timeSec * 62);
      const shakeY = shakeAmp * Math.cos(timeSec * 53);

      ctx.clearRect(0, 0, width, height);
      ctx.save();
      ctx.translate(shakeX, shakeY);

      const cx = width * 0.5;
      const cy = height * 0.5;
      const minDim = Math.min(width, height);

      // Subtle atmospheric studio backdrop key light (shifts color harmoniously per act)
      const bgGrad = ctx.createRadialGradient(
        cx + (pointerX - 0.5) * width * 0.16,
        cy * 0.85 + (pointerY - 0.5) * height * 0.12,
        minDim * 0.04,
        cx,
        cy,
        Math.max(width, height) * 0.72
      );
      const act3Warmth = smoothstep(0.42, 0.54, p) * (1 - smoothstep(0.60, 0.67, p));
      const act4Gold = smoothstep(0.71, 0.76, p) * (1 - smoothstep(0.80, 0.85, p));
      if (isDark) {
        if (act4Gold > 0.25) {
          bgGrad.addColorStop(0, `rgba(214, 169, 88, ${(0.095 * act4Gold).toFixed(3)})`);
        } else if (act3Warmth > 0.2) {
          bgGrad.addColorStop(0, `rgba(92, 182, 224, ${(0.125 + 0.04 * act3Warmth).toFixed(3)})`);
        } else {
          bgGrad.addColorStop(0, 'rgba(72, 152, 202, 0.145)');
        }
        bgGrad.addColorStop(0.42, 'rgba(20, 42, 64, 0.065)');
        bgGrad.addColorStop(1, 'rgba(5, 7, 11, 0)');
      } else {
        bgGrad.addColorStop(0, 'rgba(88, 166, 212, 0.12)');
        bgGrad.addColorStop(0.5, 'rgba(41, 110, 150, 0.04)');
        bgGrad.addColorStop(1, 'rgba(244, 247, 250, 0)');
      }
      ctx.fillStyle = bgGrad;
      ctx.fillRect(-20, -20, width + 40, height + 40);

      // Subtle architectural micro-grid lines for precision engineering feel
      const gridAlpha = isDark ? 0.032 : 0.045;
      const gridStep = isMobile ? 48 : 72;
      ctx.strokeStyle = isDark ? `rgba(182, 224, 248, ${gridAlpha})` : `rgba(25, 72, 102, ${gridAlpha})`;
      ctx.lineWidth = 1;
      const gOffY = ((p * 280) % gridStep);
      ctx.beginPath();
      for (let gx = (width % gridStep) * 0.5; gx < width; gx += gridStep) {
        ctx.moveTo(gx, 0);
        ctx.lineTo(gx, height);
      }
      for (let gy = -gridStep + gOffY; gy < height + gridStep; gy += gridStep) {
        ctx.moveTo(0, gy);
        ctx.lineTo(width, gy);
      }
      ctx.stroke();

      // ================================================================
      // ACT 1: Arrival (0.00-0.09) -> Explode & Relay to Act 2 (0.09-0.23)
      // ================================================================
      const act1Fade = 1 - smoothstep(0.185, 0.235, p);
      if (act1Fade > 0.005) {
        const logoSize = Math.min(isMobile ? 192 : 256, minDim * 0.31);
        const logoCy = cy - (isMobile ? height * 0.145 : height * 0.165) + Math.sin(timeSec * 1.45) * 5;
        const explodeT = smoothstep(0.06, 0.195, p);
        const solidAlpha = (1 - smoothstep(0.048, 0.095, p)) * act1Fade;
        const ringAlpha = (0.95 - smoothstep(0.085, 0.21, p) * 0.72) * act1Fade;

        // Precision orbital caliper rings around the arriving Logo
        drawCalibratedRings(cx, logoCy, logoSize * 0.62, ringAlpha, timeSec, isDark, 0.11);

        // Sculpted intact real GrassBag Logo at hero entry
        const sheenCycle = ((timeSec * 0.28) % 2.2) - 0.5;
        const tiltX = (pointerX - 0.5) * 1.35;
        const tiltY = (pointerY - 0.5) * 1.15;
        drawSculptedLogo(
          cx,
          logoCy,
          logoSize * (1 + explodeT * 0.08),
          solidAlpha,
          tiltX,
          tiltY,
          sheenCycle,
          isDark,
          1.15
        );

        // Exploded authentic geometric SVG slices flying along 3D arcs
        if (explodeT > 0.005) {
          const partFade = smoothstep(0.05, 0.09, p) * (1 - smoothstep(0.17, 0.23, p));
          const spread = easeOutCubic(explodeT) * Math.min(width * 0.36, 460);
          for (let i = 0; i < PART_DEFS.length; i += 1) {
            const pt = PART_DEFS[i];
            const tx = pt.sx * spread * (1 + explodeT * 0.22);
            const ty = pt.sy * spread * 0.68 + explodeT * explodeT * 36;
            const rot = pt.rz * explodeT * 1.15;
            const sc = logoSize * (1 + pt.sz * explodeT * 0.28);
            drawLogoPart(pt, sc, cx, logoCy, tx, ty, rot, partFade * 0.94, isDark, 1 - explodeT * 0.4);
          }
        }

        // True-silhouette luminous particles erupting from the GrassBag Logo & relaying left/right
        const pBurst = smoothstep(0.075, 0.205, p);
        if (pBurst > 0.005) {
          const relayT = smoothstep(0.145, 0.225, p);
          const pAlphaBase = smoothstep(0.07, 0.11, p) * (1 - smoothstep(0.195, 0.238, p));
          const burstR = easeOutCubic(pBurst) * Math.min(width * 0.46, 560);

          for (let i = 0; i < logoParticles.length; i += 1) {
            const pt = logoParticles[i];
            const startX = cx + pt.nx * logoSize;
            const startY = logoCy + pt.ny * logoSize;
            const swirl = pBurst * 0.65 * pt.spiralDir;
            const exX = cx + Math.cos(pt.exAngle + swirl) * pt.exRadius * burstR;
            const exY = logoCy + Math.sin(pt.exAngle + swirl) * pt.exRadius * burstR * 0.66 + pt.exYBias * burstR * 0.25;

            // Relay destinations: Left workstation node (0.25) & Right portable device node (0.75)
            const destX = isMobile ? cx + pt.relaySide * width * 0.24 : width * (pt.relaySide < 0 ? 0.25 : 0.75);
            const destY = isMobile ? height * (pt.relaySide < 0 ? 0.34 : 0.66) : cy + 12;

            const px = lerp(lerp(startX, exX, easeOutCubic(pBurst)), destX, easeInOutCubic(relayT));
            const py = lerp(lerp(startY, exY, easeOutCubic(pBurst)), destY, easeInOutCubic(relayT));
            const alpha = pAlphaBase * (0.45 + pt.tone * 0.52) * (pt.isEdge ? 1 : 0.85);
            const sz = pt.size * (1 + (1 - relayT) * 0.35);

            ctx.fillStyle = isDark
              ? `rgba(${Math.round(lerp(66, 178, pt.tone))}, ${Math.round(lerp(144, 232, pt.tone))}, ${Math.round(lerp(196, 255, pt.tone))}, ${alpha.toFixed(3)})`
              : `rgba(${Math.round(lerp(25, 88, pt.tone))}, ${Math.round(lerp(72, 166, pt.tone))}, ${Math.round(lerp(102, 212, pt.tone))}, ${alpha.toFixed(3)})`;
            ctx.beginPath();
            ctx.arc(px, py, sz, 0, Math.PI * 2);
            ctx.fill();
          }
        }
      }

      // ================================================================
      // ACT 2: DSH Magnetic Energy Bridge & Visceral SNAP! (0.20-0.43)
      // ================================================================
      const act2Alpha = smoothstep(0.195, 0.245, p) * (1 - smoothstep(0.395, 0.44, p));
      if (act2Alpha > 0.005) {
        const leftX = isMobile ? cx : width * 0.26;
        const leftY = isMobile ? height * 0.31 : cy + 14;
        const snapProgress = isDisconnected ? clamp(smoothstep(0.305, 0.35, p) + (manualDisconnectOverride === true ? 1 : 0), 0, 1) : 0;
        const focusMove = isDisconnected ? (manualDisconnectOverride === true ? 1 : smoothstep(0.31, 0.385, p)) : 0;
        const rightX = isMobile ? cx : lerp(width * 0.74, cx, focusMove);
        const rightY = isMobile ? lerp(height * 0.69, height * 0.53, focusMove) : cy + 14;
        const bridgeMidX = (leftX + rightX) * 0.5;
        const bridgeMidY = (leftY + rightY) * 0.5;

        // Bridge tether curve (contracts rapidly to each side when snapped!)
        const bridgeConnected = 1 - snapProgress;
        if (bridgeConnected > 0.01) {
          ctx.save();
          ctx.globalAlpha = act2Alpha * bridgeConnected;
          const beamGrad = ctx.createLinearGradient(leftX, leftY, rightX, rightY);
          beamGrad.addColorStop(0, isDark ? 'rgba(88, 166, 212, 0.25)' : 'rgba(41, 110, 150, 0.18)');
          beamGrad.addColorStop(0.5, isDark ? 'rgba(154, 224, 255, 0.96)' : 'rgba(41, 110, 150, 0.85)');
          beamGrad.addColorStop(1, isDark ? 'rgba(88, 166, 212, 0.25)' : 'rgba(41, 110, 150, 0.18)');

          // Outer glow beam
          ctx.strokeStyle = beamGrad;
          ctx.lineWidth = 10;
          ctx.shadowColor = isDark ? 'rgba(116, 204, 248, 0.92)' : 'rgba(41, 110, 150, 0.38)';
          ctx.shadowBlur = 28;
          ctx.beginPath();
          ctx.moveTo(leftX, leftY);
          ctx.lineTo(rightX, rightY);
          ctx.stroke();

          // Sharp core fiber line
          ctx.shadowBlur = 0;
          ctx.strokeStyle = isDark ? 'rgba(240, 250, 255, 0.96)' : 'rgba(255, 255, 255, 0.95)';
          ctx.lineWidth = 2.0;
          ctx.beginPath();
          ctx.moveTo(leftX, leftY);
          ctx.lineTo(rightX, rightY);
          ctx.stroke();

          // Travelling telemetry data pulses along the bridge
          for (let i = 0; i < 6; i += 1) {
            const tFlow = ((timeSec * 0.58 + i / 6) % 1);
            const dir = i % 2 === 0 ? tFlow : 1 - tFlow;
            const fx = lerp(leftX, rightX, dir);
            const fy = lerp(leftY, rightY, dir);
            ctx.fillStyle = isDark ? '#E6F7FF' : '#296E96';
            ctx.beginPath();
            ctx.arc(fx, fy, 3.2, 0, Math.PI * 2);
            ctx.fill();
          }
          ctx.restore();
        } else {
          // Local autonomous orbital halo spinning around the freed device!
          ctx.save();
          const haloAlpha = act2Alpha * smoothstep(0.31, 0.38, p || 1);
          const haloR = isMobile ? 168 : 225;
          drawCalibratedRings(rightX, rightY, haloR, Math.max(0.55, haloAlpha) * act2Alpha, timeSec, isDark, 0.32);

          // Soft radiant energy aura proving full-speed local compute
          const localGlow = ctx.createRadialGradient(rightX, rightY, 20, rightX, rightY, haloR * 1.45);
          localGlow.addColorStop(0, isDark ? 'rgba(92, 198, 178, 0.16)' : 'rgba(41, 148, 128, 0.10)');
          localGlow.addColorStop(0.5, isDark ? 'rgba(88, 166, 212, 0.08)' : 'rgba(41, 110, 150, 0.04)');
          localGlow.addColorStop(1, 'rgba(0,0,0,0)');
          ctx.fillStyle = localGlow;
          ctx.beginPath();
          ctx.arc(rightX, rightY, haloR * 1.45, 0, Math.PI * 2);
          ctx.fill();
          ctx.restore();
        }

        // Expanding dual shockwave rings at the exact moment of SNAP!
        if (manualSnapRing > 0 && manualSnapRing < 1.15) {
          const r1 = 22 + easeOutCubic(manualSnapRing) * (isMobile ? 210 : 340);
          const r2 = 8 + easeOutCubic(clamp(manualSnapRing * 0.85, 0, 1)) * (isMobile ? 160 : 250);
          const rAlpha = (1 - clamp(manualSnapRing / 1.15, 0, 1)) * act2Alpha;
          ctx.save();
          ctx.strokeStyle = isDark
            ? `rgba(176, 232, 255, ${(rAlpha * 0.85).toFixed(3)})`
            : `rgba(41, 110, 150, ${(rAlpha * 0.65).toFixed(3)})`;
          ctx.lineWidth = 2.4 * (1 - manualSnapRing * 0.65);
          ctx.beginPath();
          ctx.arc(bridgeMidX, bridgeMidY, r1, 0, Math.PI * 2);
          ctx.stroke();

          ctx.strokeStyle = isDark
            ? `rgba(255, 214, 138, ${(rAlpha * 0.55).toFixed(3)})`
            : `rgba(196, 138, 42, ${(rAlpha * 0.45).toFixed(3)})`;
          ctx.lineWidth = 1.5;
          ctx.beginPath();
          ctx.arc(bridgeMidX, bridgeMidY, r2, 0, Math.PI * 2);
          ctx.stroke();
          ctx.restore();
        }
      }

      // Update & draw flying SNAP sparks globally so they never clip abruptly
      for (let i = sparkParticles.length - 1; i >= 0; i -= 1) {
        const sp = sparkParticles[i];
        sp.x += sp.vx * dt;
        sp.y += sp.vy * dt;
        sp.vx *= Math.pow(0.28, dt);
        sp.vy *= Math.pow(0.28, dt);
        sp.vy += 120 * dt;
        sp.life -= sp.decay * dt;
        if (sp.life <= 0) {
          sparkParticles.splice(i, 1);
          continue;
        }
        ctx.save();
        ctx.globalAlpha = clamp(sp.life, 0, 1);
        ctx.fillStyle = sp.warm
          ? (isDark ? '#FFE2A8' : '#C98924')
          : (isDark ? '#AEE2FF' : '#296E96');
        ctx.beginPath();
        ctx.arc(sp.x, sp.y, sp.size * sp.life, 0, Math.PI * 2);
        ctx.fill();
        ctx.restore();
      }

      // ================================================================
      // ACT 3: Gravitational Vortex & Mini-App Core Bloom (0.41-0.63)
      // ================================================================
      const act3Alpha = smoothstep(0.40, 0.445, p) * (1 - smoothstep(0.595, 0.64, p));
      if (act3Alpha > 0.005) {
        const vortexPower = smoothstep(0.43, 0.505, p) * (1 - smoothstep(0.535, 0.585, p));
        const bloomPower = smoothstep(0.515, 0.56, p) * (1 - smoothstep(0.59, 0.63, p));

        // Swirling logarithmic spiral streamlines pulling legacy tools into the GrassBag core
        if (vortexPower > 0.01) {
          ctx.save();
          ctx.globalAlpha = act3Alpha * vortexPower;
          for (let i = 0; i < vortexParticles.length; i += 1) {
            const vp = vortexParticles[i];
            const prog = ((timeSec * vp.speed * 0.42 + p * 8.5 + i * 0.07) % 1);
            const r = (vp.baseR * (1 - prog * 0.86) + 0.04) * minDim * 0.85;
            const a0 = vp.baseAngle + prog * 4.4 + timeSec * 0.7;
            const a1 = a0 - vp.len * (1 + vortexPower * 1.4);
            ctx.strokeStyle = vp.hueKind === 0
              ? (isDark ? 'rgba(122, 198, 240, 0.68)' : 'rgba(41, 110, 150, 0.48)')
              : vp.hueKind === 1
                ? (isDark ? 'rgba(220, 242, 255, 0.48)' : 'rgba(25, 72, 102, 0.32)')
                : (isDark ? 'rgba(116, 212, 192, 0.52)' : 'rgba(32, 128, 112, 0.35)');
            ctx.lineWidth = vp.width * (0.5 + (1 - prog) * 0.85);
            ctx.lineCap = 'round';
            ctx.beginPath();
            ctx.arc(cx, cy, r, a1, a0);
            ctx.stroke();
          }

          // Pulsing singular GrassBag emblem core at the vortex eye
          const coreGlow = ctx.createRadialGradient(cx, cy, 8, cx, cy, 180 * vortexPower);
          coreGlow.addColorStop(0, isDark ? 'rgba(130, 212, 255, 0.48)' : 'rgba(41, 110, 150, 0.25)');
          coreGlow.addColorStop(0.5, isDark ? 'rgba(41, 110, 150, 0.16)' : 'rgba(88, 166, 212, 0.08)');
          coreGlow.addColorStop(1, 'rgba(0,0,0,0)');
          ctx.fillStyle = coreGlow;
          ctx.beginPath();
          ctx.arc(cx, cy, 180 * vortexPower, 0, Math.PI * 2);
          ctx.fill();

          drawSculptedLogo(cx, cy, 82 + vortexPower * 34, vortexPower * act3Alpha, 0, 0, -1, isDark, 1.35);
          ctx.restore();
        }

        // Clean purification ripple as the 4 boutique mini-apps blossom outward
        if (bloomPower > 0.01) {
          const rBloom = 70 + easeOutCubic(bloomPower) * Math.max(width, height) * 0.52;
          ctx.save();
          ctx.globalAlpha = act3Alpha * (1 - bloomPower * 0.72) * 0.42;
          ctx.strokeStyle = isDark ? 'rgba(130, 210, 248, 0.5)' : 'rgba(41, 110, 150, 0.35)';
          ctx.lineWidth = 1.5;
          ctx.beginPath();
          ctx.arc(cx, cy, rBloom, 0, Math.PI * 2);
          ctx.stroke();
          ctx.restore();
        }
      }

      // ================================================================
      // ACT 4: Subtle Workspace Atmosphere Field (0.62-0.80)
      // ================================================================
      const act4Alpha = smoothstep(0.615, 0.655, p) * (1 - smoothstep(0.78, 0.82, p));
      if (act4Alpha > 0.005) {
        const subIdx = p < 0.68 ? 0 : p < 0.74 ? 1 : 2;
        const glowColor = subIdx === 0
          ? (isDark ? 'rgba(88, 166, 212, 0.14)' : 'rgba(41, 110, 150, 0.08)')
          : subIdx === 1
            ? (isDark ? 'rgba(86, 198, 154, 0.11)' : 'rgba(34, 134, 100, 0.07)')
            : (isDark ? 'rgba(222, 174, 86, 0.14)' : 'rgba(196, 138, 42, 0.08)');
        const fg = ctx.createRadialGradient(cx, cy * 1.05, 40, cx, cy, minDim * 0.78);
        fg.addColorStop(0, glowColor);
        fg.addColorStop(1, 'rgba(0,0,0,0)');
        ctx.save();
        ctx.globalAlpha = act4Alpha;
        ctx.fillStyle = fg;
        ctx.fillRect(0, 0, width, height);
        ctx.restore();
      }

      // ================================================================
      // ACT 5: Grand Convergence -> Real Logo -> Clicks into Phone! (0.78-1.00)
      // ================================================================
      const act5Alpha = smoothstep(0.78, 0.815, p);
      if (act5Alpha > 0.005) {
        const convT = smoothstep(0.79, 0.885, p); // 0 = scattered, 1 = locked exact GrassBag Logo
        const lockPulse = smoothstep(0.87, 0.905, p) * (1 - smoothstep(0.905, 0.955, p));
        const diveT = smoothstep(0.905, 0.972, p); // 0 = hero logo center, 1 = landed inside phone screen

        const logoStartSize = Math.min(isMobile ? 195 : 265, minDim * 0.32);
        const logoStartY = cy - (isMobile ? height * 0.04 : height * 0.045);

        // Phone icon landing target matches CSS phone center screen position
        const targetIconSize = isMobile ? 64 : 76;
        const targetY = isMobile ? cy - 22 : cy - 18;

        // 3D parabolic dive arc into the phone screen (DOM overlay renders sharp hero icon above phone glass)
        const arcEase = easeInOutCubic(diveT);
        const arcScale = lerp(logoStartSize, targetIconSize, arcEase);
        const arcY = lerp(logoStartY, targetY, arcEase) - Math.sin(diveT * Math.PI) * (isMobile ? 54 : 88);
        const arcX = cx + Math.sin(diveT * Math.PI) * (isMobile ? 16 : 36);

        // Flying UI shard fragments spiraling inward
        if (convT < 0.985) {
          const shardAlpha = (1 - smoothstep(0.855, 0.895, p)) * act5Alpha;
          for (let i = 0; i < debrisShards.length; i += 1) {
            const sh = debrisShards[i];
            const localT = clamp((convT - sh.delay) / (1 - sh.delay), 0, 1);
            const e = easeInOutCubic(localT);
            const r = sh.dist * Math.max(width, height) * 0.62 * (1 - e);
            const ang = sh.angle + e * 2.2;
            const sx = cx + Math.cos(ang) * r;
            const sy = logoStartY + Math.sin(ang) * r * 0.64;

            ctx.save();
            ctx.globalAlpha = shardAlpha * (0.4 + 0.55 * (1 - e));
            ctx.translate(sx, sy);
            ctx.rotate(sh.rot + sh.spin * e);
            ctx.fillStyle = sh.hueKind === 0
              ? (isDark ? 'rgba(98, 178, 224, 0.52)' : 'rgba(41, 110, 150, 0.34)')
              : sh.hueKind === 1
                ? (isDark ? 'rgba(116, 212, 186, 0.44)' : 'rgba(34, 134, 108, 0.28)')
                : sh.hueKind === 2
                  ? (isDark ? 'rgba(228, 182, 102, 0.42)' : 'rgba(196, 138, 42, 0.28)')
                  : (isDark ? 'rgba(224, 240, 255, 0.38)' : 'rgba(24, 48, 72, 0.22)');
            drawRoundRect(ctx, -sh.w * 0.5 * (1 - e * 0.55), -sh.h * 0.5 * (1 - e * 0.55), sh.w * (1 - e * 0.55), sh.h * (1 - e * 0.55), 4);
            ctx.fill();
            ctx.restore();
          }
        }

        // True-silhouette particles spiraling from outer cosmos and locking into real GrassBag Logo
        const particleFade = (1 - smoothstep(0.885, 0.925, p)) * act5Alpha;
        if (particleFade > 0.005) {
          const scatterSpan = Math.max(width, height) * 0.62;
          for (let i = 0; i < logoParticles.length; i += 1) {
            const pt = logoParticles[i];
            const localT = clamp((convT - pt.convergeDelay) / (1 - pt.convergeDelay), 0, 1);
            const e = easeOutCubic(localT);
            const destX = cx + pt.nx * logoStartSize;
            const destY = logoStartY + pt.ny * logoStartSize;
            const spiralA = pt.convergeAngle + (1 - e) * 1.95 * pt.spiralDir;
            const rad = pt.convergeDist * scatterSpan * (1 - e);
            const px = destX + Math.cos(spiralA) * rad;
            const py = destY + Math.sin(spiralA) * rad * 0.68;

            const alpha = particleFade * (0.35 + pt.tone * 0.62);
            const sz = pt.size * (1 + (1 - e) * 0.55);
            ctx.fillStyle = isDark
              ? `rgba(${Math.round(lerp(72, 198, pt.tone))}, ${Math.round(lerp(156, 236, pt.tone))}, ${Math.round(lerp(206, 255, pt.tone))}, ${alpha.toFixed(3)})`
              : `rgba(${Math.round(lerp(25, 88, pt.tone))}, ${Math.round(lerp(72, 166, pt.tone))}, ${Math.round(lerp(102, 212, pt.tone))}, ${alpha.toFixed(3)})`;
            ctx.beginPath();
            ctx.arc(px, py, sz, 0, Math.PI * 2);
            ctx.fill();
          }
        }

        // Precision convergence ring pulse upon exact Logo lock-in
        if (lockPulse > 0.005) {
          const rLock = logoStartSize * 0.45 + easeOutCubic(smoothstep(0.87, 0.94, p)) * minDim * 0.48;
          ctx.save();
          ctx.globalAlpha = lockPulse * 0.85;
          ctx.strokeStyle = isDark ? '#AEE2FF' : '#296E96';
          ctx.lineWidth = 2.2 * lockPulse;
          ctx.beginPath();
          ctx.arc(cx, logoStartY, rLock, 0, Math.PI * 2);
          ctx.stroke();
          ctx.restore();
        }

        // Trailing dive glow ribbon behind the arcing Logo
        if (diveT > 0.04 && diveT < 0.96) {
          ctx.save();
          ctx.globalAlpha = Math.sin(diveT * Math.PI) * 0.48;
          const gradTrail = ctx.createLinearGradient(cx, logoStartY, arcX, arcY);
          gradTrail.addColorStop(0, 'rgba(88, 166, 212, 0)');
          gradTrail.addColorStop(1, isDark ? 'rgba(130, 214, 255, 0.8)' : 'rgba(41, 110, 150, 0.5)');
          ctx.strokeStyle = gradTrail;
          ctx.lineWidth = 3.5;
          ctx.lineCap = 'round';
          ctx.beginPath();
          ctx.moveTo(cx, logoStartY);
          ctx.quadraticCurveTo(cx + (isMobile ? 20 : 50), logoStartY - (isMobile ? 38 : 66), arcX, arcY);
          ctx.stroke();
          ctx.restore();
        }

        // Solid sculpted real GrassBag Logo crystallizing (hands off seamlessly to #act-5-flying-logo DOM layer during phone dive!)
        const solidLockAlpha = smoothstep(0.86, 0.895, p) * (1 - smoothstep(0.904, 0.916, p));
        if (solidLockAlpha > 0.005) {
          const popScale = diveT < 0.02 ? lerp(0.92, 1.0, easeOutBack(smoothstep(0.86, 0.90, p))) : 1;
          const sheen = smoothstep(0.87, 0.925, p) * 1.4 - 0.2;
          drawSculptedLogo(
            arcX,
            arcY,
            arcScale * popScale,
            solidLockAlpha,
            (pointerX - 0.5) * 0.8,
            (pointerY - 0.5) * 0.7,
            sheen,
            isDark,
            1.25
          );
        }

        // Final subtle click ring right inside the phone screen when Logo lands!
        const landPulse = smoothstep(0.955, 0.975, p) * (1 - smoothstep(0.975, 1.0, p));
        if (landPulse > 0.005) {
          const rLand = 28 + easeOutCubic(smoothstep(0.955, 1.0, p)) * 120;
          ctx.save();
          ctx.globalAlpha = landPulse * 0.75;
          ctx.strokeStyle = isDark ? 'rgba(160, 226, 255, 0.9)' : 'rgba(41, 110, 150, 0.7)';
          ctx.lineWidth = 2;
          ctx.beginPath();
          ctx.arc(cx, targetY, rLand, 0, Math.PI * 2);
          ctx.stroke();
          ctx.restore();
        }
      }

      ctx.restore();
    }

    resize();
    return {
      resize,
      render,
      setTheme,
      triggerSnapFeedback,
      resetSnapOverride: () => { manualDisconnectOverride = null; },
      isDisconnected: (p) => (manualDisconnectOverride !== null ? manualDisconnectOverride : p >= 0.305),
    };
  }

  global.GrassBagMorphEngine = { createEngine, GB_PATHS };
})(window);
