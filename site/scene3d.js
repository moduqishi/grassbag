/**
 * GrassBag v11 — Sculptural 3D PBR Studio Stage (Three.js WebGL2)
 *
 * Builds three real PBR hardware objects in a luminous porcelain studio:
 *   1. Flagship Brushed Titanium Smartphone (squircle extruded chassis,
 *      chamfered edges, side buttons, pill camera cutout, 2x CanvasTexture UI)
 *   2. CNC Silver Aluminum Laptop (unibody base, recessed keyboard well with
 *      instanced charcoal keycaps, glass trackpad, thumb scoop, animated lid)
 *   3. Precision Magnetic Bridge & Dual-Lobe Anodized Clasp (mating gold pins,
 *      subtle emerald micro-LED, elastic braided cables, "咔吧" recoil impulse)
 *
 * Pure local ESM import from ./assets/vendor/engine.bundle.js (zero CDN).
 */

import {
  THREE,
  RoomEnvironment,
  RoundedBoxGeometry,
} from './assets/vendor/engine.bundle.js';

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

function easeOutCubic(t) {
  return 1 - Math.pow(1 - clamp(t), 3);
}

function easeOutBack(t, overshoot = 1.35) {
  const c = clamp(t);
  const c1 = overshoot;
  const c3 = c1 + 1;
  return 1 + c3 * Math.pow(c - 1, 3) + c1 * Math.pow(c - 1, 2);
}

function createRoundedRectShape(width, height, radius) {
  const shape = new THREE.Shape();
  const hw = width / 2;
  const hh = height / 2;
  const r = Math.min(radius, hw * 0.98, hh * 0.98);
  // Subtle superellipse-feel cubic shoulder control points
  const k = r * 0.44;
  shape.moveTo(-hw + r, -hh);
  shape.lineTo(hw - r, -hh);
  shape.bezierCurveTo(hw - k, -hh, hw, -hh + k, hw, -hh + r);
  shape.lineTo(hw, hh - r);
  shape.bezierCurveTo(hw, hh - k, hw - k, hh, hw - r, hh);
  shape.lineTo(-hw + r, hh);
  shape.bezierCurveTo(-hw + k, hh, -hw, hh - k, -hw, hh - r);
  shape.lineTo(-hw, -hh + r);
  shape.bezierCurveTo(-hw, -hh + k, -hw + k, -hh, -hw + r, -hh);
  return shape;
}

function drawRoundedRect(ctx, x, y, w, h, r) {
  const rad = Math.min(r, w / 2, h / 2);
  ctx.beginPath();
  ctx.moveTo(x + rad, y);
  ctx.lineTo(x + w - rad, y);
  ctx.quadraticCurveTo(x + w, y, x + w, y + rad);
  ctx.lineTo(x + w, y + h - rad);
  ctx.quadraticCurveTo(x + w, y + h, x + w - rad, y + h);
  ctx.lineTo(x + rad, y + h);
  ctx.quadraticCurveTo(x, y + h, x, y + h - rad);
  ctx.lineTo(x, y + rad);
  ctx.quadraticCurveTo(x, y, x + rad, y);
  ctx.closePath();
}

/**
 * Procedural fine horizontal brushed anodized titanium/aluminum maps.
 */
function createBrushedMetalMaps(seedOffset = 0, streakContrast = 1) {
  const size = 512;
  const bumpCanvas = document.createElement('canvas');
  bumpCanvas.width = size;
  bumpCanvas.height = size;
  const bCtx = bumpCanvas.getContext('2d');

  const roughCanvas = document.createElement('canvas');
  roughCanvas.width = size;
  roughCanvas.height = size;
  const rCtx = roughCanvas.getContext('2d');

  bCtx.fillStyle = '#808080';
  bCtx.fillRect(0, 0, size, size);
  rCtx.fillStyle = '#404040';
  rCtx.fillRect(0, 0, size, size);

  let s = 1337 + seedOffset * 97;
  const rand = () => {
    s = (s * 16807) % 2147483647;
    return (s - 1) / 2147483646;
  };

  for (let y = 0; y < size; y += 1) {
    const band = (rand() - 0.5) * 34 * streakContrast;
    const bv = Math.round(clamp(128 + band, 70, 190));
    const rv = Math.round(clamp(58 + band * 0.65, 34, 96));
    bCtx.fillStyle = `rgb(${bv},${bv},${bv})`;
    bCtx.fillRect(0, y, size, 1);
    rCtx.fillStyle = `rgb(${rv},${rv},${rv})`;
    rCtx.fillRect(0, y, size, 1);
  }

  for (let i = 0; i < 650; i += 1) {
    const x = rand() * size;
    const y = rand() * size;
    const w = 40 + rand() * 190;
    const alpha = 0.04 + rand() * 0.06;
    const light = rand() > 0.45 ? 255 : 0;
    bCtx.fillStyle = `rgba(${light},${light},${light},${alpha})`;
    bCtx.fillRect(x, y, w, 1);
  }

  const bumpMap = new THREE.CanvasTexture(bumpCanvas);
  bumpMap.wrapS = THREE.RepeatWrapping;
  bumpMap.wrapT = THREE.RepeatWrapping;
  bumpMap.repeat.set(1.5, 2.5);

  const roughnessMap = new THREE.CanvasTexture(roughCanvas);
  roughnessMap.wrapS = THREE.RepeatWrapping;
  roughnessMap.wrapT = THREE.RepeatWrapping;
  roughnessMap.repeat.set(1.5, 2.5);

  return { bumpMap, roughnessMap };
}

/**
 * Multi-stop soft radial shadow texture matching studio photography.
 */
function createContactShadowTexture() {
  const size = 256;
  const c = document.createElement('canvas');
  c.width = size;
  c.height = size;
  const ctx = c.getContext('2d');
  const grad = ctx.createRadialGradient(
    size / 2,
    size / 2,
    size * 0.04,
    size / 2,
    size / 2,
    size * 0.49
  );
  grad.addColorStop(0, 'rgba(17, 22, 32, 0.34)');
  grad.addColorStop(0.28, 'rgba(17, 22, 32, 0.20)');
  grad.addColorStop(0.62, 'rgba(17, 22, 32, 0.065)');
  grad.addColorStop(1, 'rgba(17, 22, 32, 0)');
  ctx.fillStyle = grad;
  ctx.fillRect(0, 0, size, size);
  const tex = new THREE.CanvasTexture(c);
  tex.colorSpace = THREE.SRGBColorSpace;
  return tex;
}

/**
 * Bright luminous porcelain softbox studio PMREM environment.
 * Avoids dark muddy reflections on brushed titanium & aluminum.
 */
function createStudioEnvironment(renderer) {
  const pmrem = new THREE.PMREMGenerator(renderer);
  pmrem.compileEquirectangularShader();

  const envScene = new RoomEnvironment();
  // Lift ambient bounce dramatically so bright light studio metal gleams cleanly
  const ceilingPanel = new THREE.Mesh(
    new THREE.PlaneGeometry(18, 12),
    new THREE.MeshBasicMaterial({ color: new THREE.Color(2.4, 2.45, 2.55), side: THREE.DoubleSide })
  );
  ceilingPanel.position.set(0, 6.2, 2);
  ceilingPanel.rotation.x = Math.PI / 2;
  envScene.add(ceilingPanel);

  // Soft warm-white key softbox (left-front-high)
  const keyBox = new THREE.Mesh(
    new THREE.PlaneGeometry(9, 11),
    new THREE.MeshBasicMaterial({ color: new THREE.Color(3.2, 3.12, 3.0), side: THREE.DoubleSide })
  );
  keyBox.position.set(-7.5, 4.2, 7.5);
  keyBox.lookAt(0, 0, 0);
  envScene.add(keyBox);

  // Crisp cool-sky rim softbox (right-rear)
  const rimBox = new THREE.Mesh(
    new THREE.PlaneGeometry(7, 13),
    new THREE.MeshBasicMaterial({ color: new THREE.Color(2.15, 2.38, 2.75), side: THREE.DoubleSide })
  );
  rimBox.position.set(8.2, 3.2, -3.5);
  rimBox.lookAt(0, 0, 0);
  envScene.add(rimBox);

  // Subtle floor bounce reflector so lower bevels never turn black
  const floorBounce = new THREE.Mesh(
    new THREE.PlaneGeometry(24, 24),
    new THREE.MeshBasicMaterial({ color: new THREE.Color(1.42, 1.44, 1.5), side: THREE.DoubleSide })
  );
  floorBounce.position.set(0, -4.5, 0);
  floorBounce.rotation.x = -Math.PI / 2;
  envScene.add(floorBounce);

  // Front fill diffuser strip for crisp vertical edge gleam on titanium sides
  const sideStrip = new THREE.Mesh(
    new THREE.PlaneGeometry(1.6, 12),
    new THREE.MeshBasicMaterial({ color: new THREE.Color(3.4, 3.45, 3.6), side: THREE.DoubleSide })
  );
  sideStrip.position.set(5.6, 0.8, 6.2);
  sideStrip.lookAt(0, 0, 0);
  envScene.add(sideStrip);

  const rt = pmrem.fromScene(envScene, 0.032);
  pmrem.dispose();
  return rt.texture;
}

/**
 * Draw crisp rounded-corner masked CanvasTexture for the smartphone screen.
 * Supports 3 modes: 'connected', 'detached', and 'home'.
 */
function renderPhoneScreen(canvas, mode, brandImg) {
  const w = canvas.width; // 1024
  const h = canvas.height; // 2216
  const ctx = canvas.getContext('2d');
  const font = 'system-ui, BlinkMacSystemFont, "SF Pro Display", "PingFang SC", "Hiragino Sans GB", "Noto Sans CJK SC", sans-serif';
  const mono = '"SF Mono", ui-monospace, "JetBrains Mono", Menlo, monospace';

  ctx.clearRect(0, 0, w, h);

  // Clip rounded screen corner so texture aligns seamlessly inside glass bezel
  ctx.save();
  drawRoundedRect(ctx, 0, 0, w, h, 126);
  ctx.clip();

  // Luminous light studio screen backdrop
  const bg = ctx.createLinearGradient(0, 0, 0, h);
  if (mode === 'home' || mode === 'home-empty') {
    bg.addColorStop(0, '#EEF5FB');
    bg.addColorStop(0.55, '#F7F9FC');
    bg.addColorStop(1, '#E9F0F6');
  } else {
    bg.addColorStop(0, '#F7F8FB');
    bg.addColorStop(0.45, '#FCFCFE');
    bg.addColorStop(1, '#F2F4F8');
  }
  ctx.fillStyle = bg;
  ctx.fillRect(0, 0, w, h);

  // Status bar
  ctx.fillStyle = '#111216';
  ctx.font = `650 38px ${font}`;
  ctx.textBaseline = 'middle';
  ctx.textAlign = 'left';
  ctx.fillText('9:41', 84, 96);

  // Signal / Wifi / Battery (minimal geometric vector icons)
  ctx.fillStyle = '#111216';
  for (let i = 0; i < 4; i += 1) {
    const bh = 12 + i * 7;
    drawRoundedRect(ctx, 822 + i * 13, 108 - bh, 8, bh, 3);
    ctx.fill();
  }
  // Battery shell
  ctx.strokeStyle = 'rgba(17,18,22,0.55)';
  ctx.lineWidth = 4;
  drawRoundedRect(ctx, 892, 81, 56, 30, 8);
  ctx.stroke();
  drawRoundedRect(ctx, 898, 87, 38, 18, 4);
  ctx.fill();
  ctx.fillRect(952, 90, 5, 12);

  if (mode === 'home' || mode === 'home-empty') {
    // Serene calm home screen with soft ambient pearl radial wash
    const aura = ctx.createRadialGradient(w / 2, h * 0.44, 40, w / 2, h * 0.44, 460);
    aura.addColorStop(0, 'rgba(88, 166, 212, 0.24)');
    aura.addColorStop(0.6, 'rgba(88, 166, 212, 0.06)');
    aura.addColorStop(1, 'rgba(255, 255, 255, 0)');
    ctx.fillStyle = aura;
    ctx.fillRect(0, 0, w, h);

    // Subtle date + greeting
    ctx.textAlign = 'center';
    ctx.fillStyle = '#6E7580';
    ctx.font = `500 34px ${font}`;
    ctx.fillText('12 月 19 日 · 星期六', w / 2, 340);
    ctx.fillStyle = '#111216';
    ctx.font = `700 128px ${font}`;
    ctx.fillText('09:41', w / 2, 470);

    // Soft glass pedestal ring for GrassBag icon landing zone
    ctx.save();
    ctx.shadowColor = 'rgba(24, 52, 74, 0.14)';
    ctx.shadowBlur = 46;
    ctx.shadowOffsetY = 20;
    ctx.fillStyle = '#FFFFFF';
    drawRoundedRect(ctx, 352, 820, 320, 320, 74);
    ctx.fill();
    ctx.restore();
    ctx.strokeStyle = 'rgba(17,18,22,0.06)';
    ctx.lineWidth = 3;
    drawRoundedRect(ctx, 352, 820, 320, 320, 74);
    ctx.stroke();

    if (mode === 'home' && brandImg && brandImg.complete && brandImg.naturalWidth > 0) {
      ctx.drawImage(brandImg, 404, 872, 216, 216);
    }

    ctx.textAlign = 'center';
    ctx.fillStyle = '#111216';
    ctx.font = `700 60px ${font}`;
    ctx.fillText('GrassBag', w / 2, 1228);
    ctx.fillStyle = '#5B626E';
    ctx.font = `450 32px ${font}`;
    ctx.fillText('装这一个，就够了。', w / 2, 1296);

    // Minimal frosted bottom Dock
    ctx.save();
    ctx.shadowColor = 'rgba(15, 17, 21, 0.08)';
    ctx.shadowBlur = 32;
    ctx.shadowOffsetY = 12;
    ctx.fillStyle = 'rgba(255,255,255,0.88)';
    drawRoundedRect(ctx, 84, 1890, 856, 178, 56);
    ctx.fill();
    ctx.restore();
    ctx.strokeStyle = 'rgba(17,18,22,0.07)';
    ctx.lineWidth = 2.5;
    drawRoundedRect(ctx, 84, 1890, 856, 178, 56);
    ctx.stroke();

    const dockItems = [
      { label: '对话', color: '#296E96', bg: '#EBF4FA' },
      { label: '小程序', color: '#0D6E6E', bg: '#EAF5F4' },
      { label: '代码台', color: '#B85D3B', bg: '#FBF2EE' },
      { label: '工作台', color: '#1D4ED8', bg: '#EDF2FD' },
    ];
    dockItems.forEach((item, idx) => {
      const cx = 192 + idx * 213;
      const cy = 1966;
      ctx.fillStyle = item.bg;
      drawRoundedRect(ctx, cx - 50, cy - 46, 100, 92, 26);
      ctx.fill();
      // Minimal crisp dot/ring glyph
      ctx.strokeStyle = item.color;
      ctx.lineWidth = 6;
      ctx.beginPath();
      if (idx === 0) {
        drawRoundedRect(ctx, cx - 22, cy - 18, 44, 34, 11);
        ctx.stroke();
      } else if (idx === 1) {
        drawRoundedRect(ctx, cx - 20, cy - 20, 17, 17, 5);
        ctx.stroke();
        drawRoundedRect(ctx, cx + 3, cy - 20, 17, 17, 5);
        ctx.stroke();
        drawRoundedRect(ctx, cx - 20, cy + 3, 17, 17, 5);
        ctx.stroke();
        drawRoundedRect(ctx, cx + 3, cy + 3, 17, 17, 5);
        ctx.stroke();
      } else if (idx === 2) {
        ctx.moveTo(cx - 12, cy - 14);
        ctx.lineTo(cx - 24, cy);
        ctx.lineTo(cx - 12, cy + 14);
        ctx.moveTo(cx + 12, cy - 14);
        ctx.lineTo(cx + 24, cy);
        ctx.lineTo(cx + 12, cy + 14);
        ctx.stroke();
      } else {
        ctx.arc(cx, cy, 19, 0, Math.PI * 2);
        ctx.stroke();
        ctx.fillStyle = item.color;
        ctx.beginPath();
        ctx.arc(cx, cy, 6, 0, Math.PI * 2);
        ctx.fill();
      }
      ctx.fillStyle = '#3B4049';
      ctx.font = `560 24px ${font}`;
      ctx.textAlign = 'center';
      ctx.fillText(item.label, cx, cy + 74);
    });

    // Home indicator
    ctx.fillStyle = 'rgba(17,18,22,0.82)';
    drawRoundedRect(ctx, 356, 2158, 312, 12, 6);
    ctx.fill();
    ctx.restore();
    return;
  }

  // ---- Active cockpit UI ('connected' | 'detached') ----
  const isDetached = mode === 'detached';

  // Top Header Bar
  ctx.fillStyle = 'rgba(255,255,255,0.88)';
  ctx.fillRect(0, 160, w, 170);
  ctx.fillStyle = 'rgba(17,18,22,0.06)';
  ctx.fillRect(0, 328, w, 2);

  if (brandImg && brandImg.complete && brandImg.naturalWidth > 0) {
    ctx.drawImage(brandImg, 64, 196, 68, 68);
  } else {
    ctx.fillStyle = '#296E96';
    drawRoundedRect(ctx, 64, 196, 68, 68, 18);
    ctx.fill();
  }
  ctx.textAlign = 'left';
  ctx.fillStyle = '#111216';
  ctx.font = `700 42px ${font}`;
  ctx.fillText('GrassBag', 152, 224);

  // Live connection status pill
  const pillColor = isDetached ? '#0F7A52' : '#296E96';
  const pillBg = isDetached ? 'rgba(16, 185, 129, 0.13)' : 'rgba(41, 110, 150, 0.10)';
  const pillText = isDetached ? '已离机 · 本地引擎接管' : '已连接 · MacBook Pro';
  ctx.fillStyle = pillBg;
  drawRoundedRect(ctx, 150, 256, 360, 48, 24);
  ctx.fill();
  ctx.fillStyle = isDetached ? '#10B981' : '#296E96';
  ctx.beginPath();
  ctx.arc(178, 280, 9, 0, Math.PI * 2);
  ctx.fill();
  ctx.fillStyle = pillColor;
  ctx.font = `600 24px ${font}`;
  ctx.fillText(pillText, 200, 281);

  // User prompt bubble
  ctx.save();
  ctx.fillStyle = '#111216';
  drawRoundedRect(ctx, 210, 396, 750, 152, 36);
  ctx.fill();
  ctx.restore();
  ctx.fillStyle = '#FFFFFF';
  ctx.font = `500 35px ${font}`;
  ctx.fillText('把 iOS 打包切回精简模式，顺便', 258, 452);
  ctx.fillText('验证启动与打包体积变化。', 258, 502);

  // Assistant elevated card
  ctx.save();
  ctx.shadowColor = 'rgba(17,18,22,0.06)';
  ctx.shadowBlur = 32;
  ctx.shadowOffsetY = 12;
  ctx.fillStyle = '#FFFFFF';
  drawRoundedRect(ctx, 64, 600, 896, 560, 40);
  ctx.fill();
  ctx.restore();
  ctx.strokeStyle = 'rgba(17,18,22,0.08)';
  ctx.lineWidth = 2.5;
  drawRoundedRect(ctx, 64, 600, 896, 560, 40);
  ctx.stroke();

  // Assistant label row
  ctx.fillStyle = isDetached ? '#0F7A52' : '#296E96';
  ctx.beginPath();
  ctx.arc(118, 666, 12, 0, Math.PI * 2);
  ctx.fill();
  ctx.fillStyle = '#111216';
  ctx.font = `650 32px ${font}`;
  ctx.fillText(isDetached ? '本机任务继续执行 · 未中断' : '主任务协同 · 3 个代理并行', 148, 667);
  ctx.fillStyle = '#8A909B';
  ctx.textAlign = 'right';
  ctx.font = `500 28px ${mono}`;
  ctx.fillText(isDetached ? '3 / 4' : '2 / 4', 906, 667);
  ctx.textAlign = 'left';

  // Progress bar
  ctx.fillStyle = '#EEF0F4';
  drawRoundedRect(ctx, 110, 718, 804, 16, 8);
  ctx.fill();
  const progGrad = ctx.createLinearGradient(110, 0, 914, 0);
  progGrad.addColorStop(0, isDetached ? '#10B981' : '#296E96');
  progGrad.addColorStop(1, isDetached ? '#059669' : '#58A6D4');
  ctx.fillStyle = progGrad;
  drawRoundedRect(ctx, 110, 718, isDetached ? 620 : 440, 16, 8);
  ctx.fill();

  // Step rows
  const steps = [
    { name: '同步 runtime-r2 校验锁', time: '0.8s', done: true },
    { name: '切换 NodeMobile 默认轻量化', time: '2.1s', done: true },
    { name: '构建未签名 IPA (arm64)', time: isDetached ? '运行中…' : '等待中', done: false, active: isDetached },
    { name: '输出 SHA-256 与体积报告', time: '下一步', done: false, active: false },
  ];
  steps.forEach((st, i) => {
    const sy = 790 + i * 86;
    if (st.done) {
      ctx.fillStyle = 'rgba(16, 185, 129, 0.14)';
      ctx.beginPath();
      ctx.arc(130, sy, 22, 0, Math.PI * 2);
      ctx.fill();
      ctx.strokeStyle = '#0F7A52';
      ctx.lineWidth = 4.5;
      ctx.beginPath();
      ctx.moveTo(120, sy);
      ctx.lineTo(127, sy + 8);
      ctx.lineTo(141, sy - 8);
      ctx.stroke();
    } else if (st.active) {
      ctx.fillStyle = 'rgba(16, 185, 129, 0.16)';
      ctx.beginPath();
      ctx.arc(130, sy, 22, 0, Math.PI * 2);
      ctx.fill();
      ctx.fillStyle = '#10B981';
      ctx.beginPath();
      ctx.arc(130, sy, 9, 0, Math.PI * 2);
      ctx.fill();
    } else {
      ctx.strokeStyle = '#D2D6DE';
      ctx.lineWidth = 4;
      ctx.beginPath();
      ctx.arc(130, sy, 18, 0, Math.PI * 2);
      ctx.stroke();
    }

    ctx.fillStyle = st.done || st.active ? '#111216' : '#8A909B';
    ctx.font = `560 31px ${font}`;
    ctx.fillText(st.name, 174, sy + 1);
    ctx.textAlign = 'right';
    ctx.fillStyle = st.active ? '#0F7A52' : '#8A909B';
    ctx.font = `500 26px ${mono}`;
    ctx.fillText(st.time, 906, sy + 1);
    ctx.textAlign = 'left';
  });

  // Compact Package Diff Card
  ctx.save();
  ctx.fillStyle = '#FFFFFF';
  drawRoundedRect(ctx, 64, 1212, 896, 266, 40);
  ctx.fill();
  ctx.restore();
  ctx.strokeStyle = 'rgba(17,18,22,0.08)';
  ctx.lineWidth = 2.5;
  drawRoundedRect(ctx, 64, 1212, 896, 266, 40);
  ctx.stroke();

  ctx.fillStyle = '#6E7580';
  ctx.font = `600 28px ${font}`;
  ctx.fillText('iOS / iPadOS 包体积对比 · v2.2.6', 112, 1272);
  ctx.fillStyle = '#111216';
  ctx.font = `700 66px ${font}`;
  ctx.fillText('34.2 MB', 112, 1364);
  ctx.fillStyle = '#9BA1AB';
  ctx.font = `500 38px ${font}`;
  ctx.fillText('← 171.3 MB', 396, 1366);
  // Pill -80%
  ctx.fillStyle = 'rgba(16, 185, 129, 0.13)';
  drawRoundedRect(ctx, 738, 1330, 174, 58, 29);
  ctx.fill();
  ctx.fillStyle = '#0F7A52';
  ctx.textAlign = 'center';
  ctx.font = `700 32px ${mono}`;
  ctx.fillText('-80.0%', 825, 1360);
  ctx.textAlign = 'left';
  ctx.fillStyle = '#6E7580';
  ctx.font = `450 26px ${font}`;
  ctx.fillText('本地缓存已完整保留 · 随时可继续对话', 112, 1432);

  // Subtle mini-app shortcut strip
  const chips = [
    { name: '澄息', sub: '25:00', color: '#0D6E6E', bg: '#EAF5F4' },
    { name: '拾页', sub: '12 摘', color: '#B85D3B', bg: '#FBF2EE' },
    { name: '脉搏', sub: '连胜 18', color: '#1D4ED8', bg: '#EDF2FD' },
  ];
  chips.forEach((ch, idx) => {
    const cx = 64 + idx * 308;
    ctx.fillStyle = ch.bg;
    drawRoundedRect(ctx, cx, 1528, 280, 140, 32);
    ctx.fill();
    ctx.fillStyle = ch.color;
    ctx.font = `700 34px ${font}`;
    ctx.fillText(ch.name, cx + 34, 1582);
    ctx.fillStyle = '#4E5561';
    ctx.font = `500 26px ${mono}`;
    ctx.fillText(ch.sub, cx + 34, 1630);
  });

  // Bottom frosted composer pill
  ctx.save();
  ctx.shadowColor = 'rgba(17,18,22,0.08)';
  ctx.shadowBlur = 32;
  ctx.shadowOffsetY = 10;
  ctx.fillStyle = 'rgba(255,255,255,0.95)';
  drawRoundedRect(ctx, 64, 1938, 896, 132, 66);
  ctx.fill();
  ctx.restore();
  ctx.strokeStyle = 'rgba(17,18,22,0.09)';
  ctx.lineWidth = 2.5;
  drawRoundedRect(ctx, 64, 1938, 896, 132, 66);
  ctx.stroke();

  ctx.fillStyle = '#8A909B';
  ctx.font = `450 32px ${font}`;
  ctx.fillText('继续交代下一步任务…', 118, 2006);

  ctx.fillStyle = '#111216';
  ctx.beginPath();
  ctx.arc(892, 2004, 44, 0, Math.PI * 2);
  ctx.fill();
  ctx.strokeStyle = '#FFFFFF';
  ctx.lineWidth = 6;
  ctx.lineCap = 'round';
  ctx.lineJoin = 'round';
  ctx.beginPath();
  ctx.moveTo(892, 2022);
  ctx.lineTo(892, 1986);
  ctx.moveTo(876, 2001);
  ctx.lineTo(892, 1985);
  ctx.lineTo(908, 2001);
  ctx.stroke();

  // Home indicator
  ctx.fillStyle = 'rgba(17,18,22,0.82)';
  drawRoundedRect(ctx, 356, 2158, 312, 12, 6);
  ctx.fill();

  ctx.restore();
}

/**
 * Draw crisp 1600×1000 laptop desktop workspace CanvasTexture.
 */
function renderLaptopScreen(canvas, detached, brandImg) {
  const w = canvas.width; // 1600
  const h = canvas.height; // 1000
  const ctx = canvas.getContext('2d');
  const font = 'system-ui, BlinkMacSystemFont, "SF Pro Display", "PingFang SC", "Hiragino Sans GB", "Noto Sans CJK SC", sans-serif';
  const mono = '"SF Mono", ui-monospace, "JetBrains Mono", Menlo, monospace';

  ctx.clearRect(0, 0, w, h);
  ctx.save();
  drawRoundedRect(ctx, 0, 0, w, h, 18);
  ctx.clip();

  // Clean light native desktop app surface
  ctx.fillStyle = '#F6F7FA';
  ctx.fillRect(0, 0, w, h);

  // Top titlebar
  ctx.fillStyle = '#FFFFFF';
  ctx.fillRect(0, 0, w, 68);
  ctx.fillStyle = 'rgba(17,18,22,0.07)';
  ctx.fillRect(0, 68, w, 2);

  // Subtle window dots
  ['#FF5F57', '#FEBC2E', '#28C840'].forEach((c, i) => {
    ctx.fillStyle = c;
    ctx.beginPath();
    ctx.arc(38 + i * 26, 34, 8, 0, Math.PI * 2);
    ctx.fill();
  });

  if (brandImg && brandImg.complete && brandImg.naturalWidth > 0) {
    ctx.drawImage(brandImg, 144, 18, 32, 32);
  }
  ctx.fillStyle = '#111216';
  ctx.font = `650 24px ${font}`;
  ctx.textBaseline = 'middle';
  ctx.fillText('GrassBag 桌面工作台', 188, 35);

  // Right status pill
  ctx.fillStyle = detached ? 'rgba(138, 144, 155, 0.14)' : 'rgba(16, 185, 129, 0.13)';
  drawRoundedRect(ctx, 1246, 16, 318, 36, 18);
  ctx.fill();
  ctx.fillStyle = detached ? '#8A909B' : '#10B981';
  ctx.beginPath();
  ctx.arc(1272, 34, 6, 0, Math.PI * 2);
  ctx.fill();
  ctx.fillStyle = detached ? '#59606B' : '#0F7A52';
  ctx.font = `600 18px ${font}`;
  ctx.fillText(detached ? '手机已离机 · 本地续跑' : '已桥接 · 口袋手机在线', 1290, 35);

  // Left sidebar
  ctx.fillStyle = '#FFFFFF';
  ctx.fillRect(0, 70, 320, h - 70);
  ctx.fillStyle = 'rgba(17,18,22,0.06)';
  ctx.fillRect(320, 70, 2, h - 70);

  ctx.fillStyle = '#8A909B';
  ctx.font = `600 18px ${font}`;
  ctx.fillText('进行中的会话', 34, 124);

  const sessions = [
    { name: 'v2.2.6 轻量化打包', active: true },
    { name: '官网 3D 舞台打磨', active: false },
    { name: '小程序澄息倒计时', active: false },
    { name: '夜间自动化测试', active: false },
  ];
  sessions.forEach((ss, idx) => {
    const sy = 158 + idx * 72;
    if (ss.active) {
      ctx.fillStyle = '#EEF4F9';
      drawRoundedRect(ctx, 20, sy, 280, 56, 14);
      ctx.fill();
    }
    ctx.fillStyle = ss.active ? '#111216' : '#59606B';
    ctx.font = `${ss.active ? '650' : '500'} 22px ${font}`;
    ctx.fillText(ss.name, 42, sy + 29);
  });

  // Main workspace cards
  ctx.fillStyle = '#111216';
  ctx.font = `700 34px ${font}`;
  ctx.fillText('v2.2.6 发布与精简验证', 376, 134);
  ctx.fillStyle = '#6E7580';
  ctx.font = `450 22px ${font}`;
  ctx.fillText('多代理并行推进 · 实时同步改动与终端输出', 376, 178);

  // 3 parallel lane mini cards
  const lanes = [
    { title: '界面重构', pct: 0.92, col: '#296E96', note: '排版校验通过' },
    { title: '契约单测', pct: 1.0, col: '#10B981', note: '18 / 18 全绿' },
    { title: '包体瘦身', pct: detached ? 0.88 : 0.72, col: '#B85D3B', note: '34.2 MB 就绪' },
  ];
  lanes.forEach((ln, idx) => {
    const lx = 376 + idx * 392;
    ctx.fillStyle = '#FFFFFF';
    drawRoundedRect(ctx, lx, 224, 368, 174, 24);
    ctx.fill();
    ctx.strokeStyle = 'rgba(17,18,22,0.07)';
    ctx.lineWidth = 2;
    drawRoundedRect(ctx, lx, 224, 368, 174, 24);
    ctx.stroke();

    ctx.fillStyle = '#111216';
    ctx.font = `650 24px ${font}`;
    ctx.fillText(ln.title, lx + 28, 270);
    ctx.fillStyle = '#6E7580';
    ctx.font = `500 20px ${font}`;
    ctx.fillText(ln.note, lx + 28, 314);
    ctx.fillStyle = '#EEF0F4';
    drawRoundedRect(ctx, lx + 28, 350, 312, 12, 6);
    ctx.fill();
    ctx.fillStyle = ln.col;
    drawRoundedRect(ctx, lx + 28, 350, 312 * ln.pct, 12, 6);
    ctx.fill();
  });

  // Code diff panel
  ctx.fillStyle = '#FFFFFF';
  drawRoundedRect(ctx, 376, 434, 1152, 480, 26);
  ctx.fill();
  ctx.strokeStyle = 'rgba(17,18,22,0.07)';
  ctx.lineWidth = 2;
  drawRoundedRect(ctx, 376, 434, 1152, 480, 26);
  ctx.stroke();

  ctx.fillStyle = '#FAFAFC';
  ctx.fillRect(378, 436, 1148, 58);
  ctx.fillStyle = 'rgba(17,18,22,0.06)';
  ctx.fillRect(376, 494, 1152, 2);
  ctx.fillStyle = '#3B4049';
  ctx.font = `600 20px ${mono}`;
  ctx.fillText('scripts/build_ios_ipa.sh   v2.2.5 → v2.2.6', 410, 466);

  const lines = [
    { n: '42', t: '  MODE="node-mobile"', c: '#4E5561', bg: null },
    { n: '43', t: '- BUNDLE_FLAGS="--with-ish --full"', c: '#B42318', bg: 'rgba(239, 68, 68, 0.08)' },
    { n: '44', t: '+ BUNDLE_FLAGS="--thin --runtime-r2"', c: '#0F7A52', bg: 'rgba(16, 185, 129, 0.10)' },
    { n: '45', t: '+ SIZE_BEFORE="171.3 MB"', c: '#0F7A52', bg: 'rgba(16, 185, 129, 0.10)' },
    { n: '46', t: '+ SIZE_AFTER="34.2 MB"   # -80.0%', c: '#0F7A52', bg: 'rgba(16, 185, 129, 0.10)' },
    { n: '47', t: '  verify_entitlements "$OUT_IPA"', c: '#4E5561', bg: null },
  ];
  lines.forEach((ln, idx) => {
    const ly = 538 + idx * 58;
    if (ln.bg) {
      ctx.fillStyle = ln.bg;
      ctx.fillRect(378, ly - 24, 1148, 48);
    }
    ctx.fillStyle = '#9BA1AB';
    ctx.font = `500 20px ${mono}`;
    ctx.fillText(ln.n, 412, ly);
    ctx.fillStyle = ln.c;
    ctx.font = `500 22px ${mono}`;
    ctx.fillText(ln.t, 474, ly);
  });

  // Dim overlay subtly when detached so visual focus shifts naturally to phone
  if (detached) {
    ctx.fillStyle = 'rgba(246, 247, 250, 0.32)';
    ctx.fillRect(0, 0, w, h);
  }

  ctx.restore();
}

/**
 * Create the complete Three.js studio stage.
 */
export function createGrassBag3DStage(container) {
  // Check WebGL2 capability gracefully
  const probeCanvas = document.createElement('canvas');
  const gl = probeCanvas.getContext('webgl2', { antialias: true, alpha: true });
  if (!gl) {
    return { supported: false, reason: 'no-webgl2' };
  }

  const renderer = new THREE.WebGLRenderer({
    antialias: true,
    alpha: true,
    powerPreference: 'high-performance',
    preserveDrawingBuffer: true, // ensures reliable canvas capture
  });
  renderer.setPixelRatio(Math.min(window.devicePixelRatio || 1, 2));
  renderer.outputColorSpace = THREE.SRGBColorSpace;
  renderer.toneMapping = THREE.ACESFilmicToneMapping;
  renderer.toneMappingExposure = 1.08;
  renderer.domElement.className = 'gb-webgl-canvas';
  renderer.domElement.setAttribute('aria-hidden', 'true');
  container.appendChild(renderer.domElement);

  const scene = new THREE.Scene();
  const camera = new THREE.PerspectiveCamera(32, 16 / 9, 0.1, 100);
  camera.position.set(0, 0.5, 11);

  const envTex = createStudioEnvironment(renderer);
  scene.environment = envTex;

  // Soft studio lighting rig
  const hemi = new THREE.HemisphereLight(0xfefefe, 0xdde3ed, 0.95);
  scene.add(hemi);

  const keyLight = new THREE.DirectionalLight(0xfffaf2, 1.55);
  keyLight.position.set(-5.5, 7.5, 8.5);
  scene.add(keyLight);

  const rimLight = new THREE.DirectionalLight(0xd9e8ff, 1.25);
  rimLight.position.set(7.5, 4.0, -3.5);
  scene.add(rimLight);

  const fillLight = new THREE.DirectionalLight(0xffffff, 0.65);
  fillLight.position.set(3.2, -1.8, 7.5);
  scene.add(fillLight);

  // Materials
  const titaniumMaps = createBrushedMetalMaps(1, 1.0);
  const aluminumMaps = createBrushedMetalMaps(2, 0.72);
  const contactShadowTex = createContactShadowTexture();

  const titaniumMat = new THREE.MeshPhysicalMaterial({
    color: 0xd8dce3,
    metalness: 0.9,
    roughness: 0.24,
    bumpMap: titaniumMaps.bumpMap,
    bumpScale: 0.0028,
    roughnessMap: titaniumMaps.roughnessMap,
    clearcoat: 0.22,
    clearcoatRoughness: 0.18,
    envMapIntensity: 1.18,
  });

  const titaniumEdgeMat = new THREE.MeshPhysicalMaterial({
    color: 0xe6e9ef,
    metalness: 0.94,
    roughness: 0.15,
    envMapIntensity: 1.35,
  });

  const phoneBackMat = new THREE.MeshPhysicalMaterial({
    color: 0xebedf2,
    metalness: 0.18,
    roughness: 0.34,
    clearcoat: 0.6,
    clearcoatRoughness: 0.16,
  });

  const aluminumMat = new THREE.MeshPhysicalMaterial({
    color: 0xdde0e6,
    metalness: 0.82,
    roughness: 0.28,
    bumpMap: aluminumMaps.bumpMap,
    bumpScale: 0.002,
    roughnessMap: aluminumMaps.roughnessMap,
    clearcoat: 0.14,
    clearcoatRoughness: 0.24,
    envMapIntensity: 1.12,
  });

  const darkGlassMat = new THREE.MeshPhysicalMaterial({
    color: 0x0d0f13,
    metalness: 0.08,
    roughness: 0.08,
    clearcoat: 1.0,
    clearcoatRoughness: 0.05,
    envMapIntensity: 1.05,
  });

  const keycapMat = new THREE.MeshStandardMaterial({
    color: 0x262930,
    metalness: 0.15,
    roughness: 0.62,
  });

  const goldPinMat = new THREE.MeshStandardMaterial({
    color: 0xe2be74,
    metalness: 0.95,
    roughness: 0.22,
  });

  const cableMat = new THREE.MeshPhysicalMaterial({
    color: 0xcbd1dc,
    metalness: 0.68,
    roughness: 0.32,
    envMapIntensity: 1.15,
  });

  const ledMat = new THREE.MeshStandardMaterial({
    color: 0x10b981,
    emissive: 0x10b981,
    emissiveIntensity: 1.8,
    roughness: 0.2,
    metalness: 0.1,
  });

  // Brand logo image for CanvasTexture UIs
  const brandImg = new Image();
  brandImg.src = './assets/brand-mark.svg';

  // Screen Canvases & Textures
  const phoneCanvas = document.createElement('canvas');
  phoneCanvas.width = 1024;
  phoneCanvas.height = 2216;
  const phoneTex = new THREE.CanvasTexture(phoneCanvas);
  phoneTex.colorSpace = THREE.SRGBColorSpace;
  phoneTex.anisotropy = Math.min(8, renderer.capabilities.getMaxAnisotropy());
  phoneTex.minFilter = THREE.LinearMipmapLinearFilter;

  const laptopCanvas = document.createElement('canvas');
  laptopCanvas.width = 1600;
  laptopCanvas.height = 1000;
  const laptopTex = new THREE.CanvasTexture(laptopCanvas);
  laptopTex.colorSpace = THREE.SRGBColorSpace;
  laptopTex.anisotropy = Math.min(8, renderer.capabilities.getMaxAnisotropy());
  laptopTex.minFilter = THREE.LinearMipmapLinearFilter;

  let currentPhoneMode = '';
  let currentLaptopDetached = null;

  function refreshPhoneTexture(mode) {
    if (mode === currentPhoneMode) return;
    currentPhoneMode = mode;
    renderPhoneScreen(phoneCanvas, mode, brandImg);
    phoneTex.needsUpdate = true;
  }

  function refreshLaptopTexture(detached) {
    if (detached === currentLaptopDetached) return;
    currentLaptopDetached = detached;
    renderLaptopScreen(laptopCanvas, detached, brandImg);
    laptopTex.needsUpdate = true;
  }

  brandImg.onload = () => {
    const pm = currentPhoneMode || 'connected';
    const ld = currentLaptopDetached ?? false;
    currentPhoneMode = '';
    currentLaptopDetached = null;
    refreshPhoneTexture(pm);
    refreshLaptopTexture(ld);
    requestRender();
  };

  refreshPhoneTexture('connected');
  refreshLaptopTexture(false);

  // =========================================================================
  // 1. Flagship Brushed Titanium Smartphone
  // =========================================================================
  const phoneGroup = new THREE.Group();
  scene.add(phoneGroup);

  const pW = 1.62;
  const pH = 3.36;
  const pD = 0.14;
  const pShape = createRoundedRectShape(pW, pH, 0.27);
  const phoneBodyGeo = new THREE.ExtrudeGeometry(pShape, {
    depth: pD,
    bevelEnabled: true,
    bevelThickness: 0.036,
    bevelSize: 0.032,
    bevelSegments: 7,
    curveSegments: 24,
  });
  phoneBodyGeo.center();
  const phoneBody = new THREE.Mesh(phoneBodyGeo, titaniumMat);
  phoneGroup.add(phoneBody);

  // Outer chamfer highlight rim frame
  const bezelShape = createRoundedRectShape(pW - 0.02, pH - 0.02, 0.255);
  const bezelGeo = new THREE.ExtrudeGeometry(bezelShape, {
    depth: 0.012,
    bevelEnabled: true,
    bevelThickness: 0.012,
    bevelSize: 0.012,
    bevelSegments: 3,
    curveSegments: 24,
  });
  bezelGeo.center();
  const frontGlass = new THREE.Mesh(bezelGeo, darkGlassMat);
  frontGlass.position.z = pD / 2 + 0.032;
  phoneGroup.add(frontGlass);

  // Back frosted pearl glass inset
  const backGeo = new THREE.ExtrudeGeometry(createRoundedRectShape(pW - 0.04, pH - 0.04, 0.24), {
    depth: 0.008,
    bevelEnabled: false,
    curveSegments: 20,
  });
  backGeo.center();
  const backGlass = new THREE.Mesh(backGeo, phoneBackMat);
  backGlass.position.z = -(pD / 2 + 0.034);
  phoneGroup.add(backGlass);

  // Crisp 2x CanvasTexture Screen Plane
  const screenW = pW - 0.092;
  const screenH = pH - 0.092;
  const screenGeo = new THREE.PlaneGeometry(screenW, screenH);
  const phoneScreenMat = new THREE.MeshBasicMaterial({
    map: phoneTex,
    transparent: true,
    toneMapped: false,
  });
  const phoneScreen = new THREE.Mesh(screenGeo, phoneScreenMat);
  phoneScreen.position.z = pD / 2 + 0.052;
  phoneGroup.add(phoneScreen);

  // Dynamic subtle pill camera cutout + speaker slit
  const pillGeo = new RoundedBoxGeometry(0.36, 0.092, 0.012, 4, 0.044);
  const pillMesh = new THREE.Mesh(pillGeo, new THREE.MeshBasicMaterial({ color: 0x050608 }));
  pillMesh.position.set(0, pH / 2 - 0.20, pD / 2 + 0.056);
  phoneGroup.add(pillMesh);

  const speakerMesh = new THREE.Mesh(
    new RoundedBoxGeometry(0.28, 0.018, 0.006, 2, 0.008),
    new THREE.MeshBasicMaterial({ color: 0x16191f })
  );
  speakerMesh.position.set(0, pH / 2 - 0.092, pD / 2 + 0.055);
  phoneGroup.add(speakerMesh);

  // Physical machined side buttons
  const btnGeo = (h) => new RoundedBoxGeometry(0.036, h, 0.058, 3, 0.014);
  const actionBtn = new THREE.Mesh(btnGeo(0.16), titaniumEdgeMat);
  actionBtn.position.set(-pW / 2 - 0.032, 0.92, 0);
  phoneGroup.add(actionBtn);
  const volUp = new THREE.Mesh(btnGeo(0.32), titaniumEdgeMat);
  volUp.position.set(-pW / 2 - 0.032, 0.50, 0);
  phoneGroup.add(volUp);
  const volDown = new THREE.Mesh(btnGeo(0.32), titaniumEdgeMat);
  volDown.position.set(-pW / 2 - 0.032, 0.08, 0);
  phoneGroup.add(volDown);
  const powerBtn = new THREE.Mesh(btnGeo(0.46), titaniumEdgeMat);
  powerBtn.position.set(pW / 2 + 0.032, 0.48, 0);
  phoneGroup.add(powerBtn);

  // Side magnetic receptor port on lower-left edge
  const phonePortMesh = new THREE.Mesh(
    new RoundedBoxGeometry(0.025, 0.22, 0.072, 2, 0.012),
    new THREE.MeshStandardMaterial({ color: 0x4b515b, metalness: 0.85, roughness: 0.28 })
  );
  phonePortMesh.position.set(-pW / 2 - 0.03, -0.56, 0);
  phoneGroup.add(phonePortMesh);

  const phonePortLocal = new THREE.Vector3(-pW / 2 - 0.034, -0.56, 0);

  // Phone contact shadow
  const phoneShadow = new THREE.Mesh(
    new THREE.PlaneGeometry(3.2, 1.8),
    new THREE.MeshBasicMaterial({
      map: contactShadowTex,
      transparent: true,
      opacity: 0.52,
      depthWrite: false,
    })
  );
  phoneShadow.rotation.x = -Math.PI / 2;
  scene.add(phoneShadow);

  // =========================================================================
  // 2. CNC Silver Aluminum Laptop
  // =========================================================================
  const laptopGroup = new THREE.Group();
  scene.add(laptopGroup);

  const lW = 4.68;
  const lD = 3.08;
  const baseH = 0.12;
  const baseGeo = new RoundedBoxGeometry(lW, baseH, lD, 5, 0.048);
  const laptopBase = new THREE.Mesh(baseGeo, aluminumMat);
  laptopGroup.add(laptopBase);

  // Subtle recessed keyboard well
  const wellGeo = new RoundedBoxGeometry(lW - 0.44, 0.022, 1.54, 2, 0.025);
  const wellMesh = new THREE.Mesh(
    wellGeo,
    new THREE.MeshStandardMaterial({ color: 0xc9cdd5, metalness: 0.45, roughness: 0.5 })
  );
  wellMesh.position.set(0, baseH / 2 - 0.005, -0.34);
  laptopGroup.add(wellMesh);

  // Instanced sculpted charcoal keycaps (5 crisp rows)
  const keyPositions = [];
  const rowSpecs = [
    { z: -0.94, count: 14, w: 0.245, d: 0.17 },
    { z: -0.69, count: 14, w: 0.245, d: 0.21 },
    { z: -0.43, count: 13, w: 0.265, d: 0.21 },
    { z: -0.17, count: 12, w: 0.285, d: 0.21 },
  ];
  rowSpecs.forEach((row) => {
    const gap = 0.042;
    const totalW = row.count * row.w + (row.count - 1) * gap;
    const startX = -totalW / 2 + row.w / 2;
    for (let i = 0; i < row.count; i += 1) {
      keyPositions.push({
        x: startX + i * (row.w + gap),
        z: row.z,
        w: row.w,
        d: row.d,
      });
    }
  });
  // Bottom row with long Spacebar
  [-1.76, -1.42, -1.08, -0.74, 0.74, 1.08, 1.42, 1.76].forEach((kx) => {
    keyPositions.push({ x: kx, z: 0.10, w: 0.26, d: 0.21 });
  });
  keyPositions.push({ x: 0, z: 0.10, w: 1.08, d: 0.21 });

  const keyUnitGeo = new RoundedBoxGeometry(1, 0.028, 1, 2, 0.05);
  const keyInst = new THREE.InstancedMesh(keyUnitGeo, keycapMat, keyPositions.length);
  const dummy = new THREE.Object3D();
  keyPositions.forEach((kp, idx) => {
    dummy.position.set(kp.x, baseH / 2 + 0.011, kp.z);
    dummy.scale.set(kp.w, 1, kp.d);
    dummy.updateMatrix();
    keyInst.setMatrixAt(idx, dummy.matrix);
  });
  keyInst.instanceMatrix.needsUpdate = true;
  laptopGroup.add(keyInst);

  // Glass trackpad
  const padMesh = new THREE.Mesh(
    new RoundedBoxGeometry(1.56, 0.01, 0.94, 2, 0.02),
    new THREE.MeshPhysicalMaterial({
      color: 0xd0d4dc,
      metalness: 0.45,
      roughness: 0.22,
      clearcoat: 0.65,
      clearcoatRoughness: 0.14,
    })
  );
  padMesh.position.set(0, baseH / 2 + 0.002, 0.88);
  laptopGroup.add(padMesh);

  // Front thumb scoop notch
  const scoopMesh = new THREE.Mesh(
    new RoundedBoxGeometry(0.86, 0.036, 0.06, 2, 0.015),
    new THREE.MeshStandardMaterial({ color: 0xadb2bc, metalness: 0.72, roughness: 0.35 })
  );
  scoopMesh.position.set(0, baseH / 2 - 0.014, lD / 2 - 0.01);
  laptopGroup.add(scoopMesh);

  // Right-side port receptor
  const laptopPortMesh = new THREE.Mesh(
    new RoundedBoxGeometry(0.024, 0.058, 0.24, 2, 0.012),
    new THREE.MeshStandardMaterial({ color: 0x4b515b, metalness: 0.85, roughness: 0.28 })
  );
  laptopPortMesh.position.set(lW / 2 + 0.002, 0, 0.28);
  laptopGroup.add(laptopPortMesh);
  const laptopPortLocal = new THREE.Vector3(lW / 2 + 0.01, 0, 0.28);

  // Hinge barrel
  const hingeMesh = new THREE.Mesh(
    new THREE.CylinderGeometry(0.055, 0.055, lW * 0.78, 20),
    new THREE.MeshStandardMaterial({ color: 0x262930, metalness: 0.5, roughness: 0.4 })
  );
  hingeMesh.rotation.z = Math.PI / 2;
  hingeMesh.position.set(0, baseH / 2 + 0.025, -lD / 2 + 0.04);
  laptopGroup.add(hingeMesh);

  // Lid pivot group
  const lidPivot = new THREE.Group();
  lidPivot.position.set(0, baseH / 2 + 0.025, -lD / 2 + 0.04);
  laptopGroup.add(lidPivot);

  const lidH = 2.96;
  const lidD = 0.062;
  const lidBody = new THREE.Mesh(
    new RoundedBoxGeometry(lW - 0.04, lidH, lidD, 4, 0.042),
    aluminumMat
  );
  lidBody.position.set(0, lidH / 2, 0);
  lidPivot.add(lidBody);

  const lidGlass = new THREE.Mesh(
    new RoundedBoxGeometry(lW - 0.14, lidH - 0.10, 0.014, 3, 0.026),
    darkGlassMat
  );
  lidGlass.position.set(0, lidH / 2, lidD / 2 + 0.002);
  lidPivot.add(lidGlass);

  const laptopScreenMat = new THREE.MeshBasicMaterial({
    map: laptopTex,
    transparent: true,
    toneMapped: false,
  });
  const laptopScreen = new THREE.Mesh(new THREE.PlaneGeometry(lW - 0.26, lidH - 0.26), laptopScreenMat);
  laptopScreen.position.set(0, lidH / 2 - 0.02, lidD / 2 + 0.012);
  lidPivot.add(laptopScreen);

  // Webcam pinhole dot
  const camDot = new THREE.Mesh(
    new THREE.CircleGeometry(0.022, 16),
    new THREE.MeshBasicMaterial({ color: 0x161c24 })
  );
  camDot.position.set(0, lidH - 0.095, lidD / 2 + 0.013);
  lidPivot.add(camDot);

  // Laptop contact shadow
  const laptopShadow = new THREE.Mesh(
    new THREE.PlaneGeometry(6.8, 4.4),
    new THREE.MeshBasicMaterial({
      map: contactShadowTex,
      transparent: true,
      opacity: 0.48,
      depthWrite: false,
    })
  );
  laptopShadow.rotation.x = -Math.PI / 2;
  scene.add(laptopShadow);

  // =========================================================================
  // 3. Precision Magnetic Bridge & Dual-Lobe Anodized Clasp
  // =========================================================================
  const bridgeGroup = new THREE.Group();
  scene.add(bridgeGroup);

  function buildClaspHalf(side) {
    const g = new THREE.Group();
    const housing = new THREE.Mesh(
      new RoundedBoxGeometry(0.28, 0.14, 0.24, 4, 0.036),
      titaniumEdgeMat
    );
    g.add(housing);

    // Anodized collar ring
    const collar = new THREE.Mesh(
      new RoundedBoxGeometry(0.06, 0.148, 0.248, 3, 0.02),
      new THREE.MeshStandardMaterial({ color: 0xbec5d1, metalness: 0.9, roughness: 0.22 })
    );
    collar.position.x = side * -0.05;
    g.add(collar);

    // Mating face recess
    const facePlate = new THREE.Mesh(
      new RoundedBoxGeometry(0.018, 0.10, 0.18, 2, 0.01),
      new THREE.MeshStandardMaterial({ color: 0x2a2e36, metalness: 0.35, roughness: 0.45 })
    );
    facePlate.position.x = side * 0.142;
    g.add(facePlate);

    // 3 tiny gold pogo pins on mating face
    [-0.05, 0, 0.05].forEach((pz) => {
      const pin = new THREE.Mesh(new THREE.CylinderGeometry(0.011, 0.011, 0.04, 12), goldPinMat);
      pin.rotation.z = Math.PI / 2;
      pin.position.set(side * 0.16, 0, pz);
      g.add(pin);
    });

    // Subtle micro-LED on left half top surface
    if (side === 1) {
      const led = new THREE.Mesh(new RoundedBoxGeometry(0.075, 0.016, 0.026, 2, 0.008), ledMat);
      led.position.set(0.03, 0.072, 0);
      g.add(led);
    }

    return g;
  }

  const leftHalf = buildClaspHalf(1); // facing +X
  const rightHalf = buildClaspHalf(-1); // facing -X
  bridgeGroup.add(leftHalf, rightHalf);

  // Subtle radial hairline pulse ring at the "咔吧" split origin
  const pulseRingMat = new THREE.MeshBasicMaterial({
    color: 0x10b981,
    transparent: true,
    opacity: 0,
    side: THREE.DoubleSide,
    depthWrite: false,
  });
  const pulseRing = new THREE.Mesh(new THREE.RingGeometry(0.18, 0.194, 64), pulseRingMat);
  bridgeGroup.add(pulseRing);

  const pulseRingOuterMat = new THREE.MeshBasicMaterial({
    color: 0x10b981,
    transparent: true,
    opacity: 0,
    side: THREE.DoubleSide,
    depthWrite: false,
  });
  const pulseRingOuter = new THREE.Mesh(new THREE.RingGeometry(0.24, 0.249, 64), pulseRingOuterMat);
  bridgeGroup.add(pulseRingOuter);

  // Dynamic braided cables (smooth CubicBezierCurve3 exiting ports horizontally)
  let leftCableMesh = null;
  let rightCableMesh = null;
  const cableRadius = 0.022;
  let lastCableKey = '';

  function updateCable(side, pStart, pEnd, retractT) {
    const t = clamp(1 - retractT, 0, 1);
    const activeEnd = new THREE.Vector3().lerpVectors(pStart, pEnd, t);
    const dist = pStart.distanceTo(activeEnd);
    const existing = side === 'left' ? leftCableMesh : rightCableMesh;

    if (dist < 0.04) {
      if (existing) existing.visible = false;
      return;
    }

    const dir = side === 'left' ? 1 : -1;
    const handle = Math.min(0.45, dist * 0.42);
    const c1 = new THREE.Vector3(pStart.x + dir * handle, pStart.y, pStart.z);
    const c2 = new THREE.Vector3(activeEnd.x - dir * handle, activeEnd.y - 0.02 * t, activeEnd.z);

    const curve = new THREE.CubicBezierCurve3(pStart, c1, c2, activeEnd);
    const geo = new THREE.TubeGeometry(curve, 24, cableRadius, 12, false);

    if (existing) {
      existing.geometry.dispose();
      existing.geometry = geo;
      existing.visible = true;
    } else {
      const m = new THREE.Mesh(geo, cableMat);
      bridgeGroup.add(m);
      if (side === 'left') leftCableMesh = m;
      else rightCableMesh = m;
    }
  }

  // =========================================================================
  // Scene State & Smooth Camera Choreography API
  // =========================================================================
  const state = {
    // Active mode: 'hero' | 'relay' | 'hidden' | 'finale'
    mode: 'hero',
    // 0..1 progress inside Act 2 (relay)
    relayProgress: 0,
    // 0..1 progress inside Act 5 (finale)
    finaleProgress: 0,
    // Optional manual override for "试着断开 / 重新接回电脑"
    manualSnap: null,
    // Subtle cursor parallax target (-1..1)
    pointerX: 0,
    pointerY: 0,
    curPX: 0,
    curPY: 0,
    // Canvas opacity controlled by choreography
    opacity: 1,
    // Ambient time for subtle floating breath
    time: 0,
    width: window.innerWidth,
    height: window.innerHeight,
    dirty: true,
  };

  let rafId = null;
  let lastTs = performance.now();
  let isMobile = window.innerWidth < 860;

  function resize() {
    const w = container.clientWidth || window.innerWidth;
    const h = container.clientHeight || window.innerHeight;
    state.width = w;
    state.height = h;
    isMobile = w < 860;
    renderer.setSize(w, h, false);
    camera.aspect = w / h;
    camera.updateProjectionMatrix();
    state.dirty = true;
  }

  resize();
  window.addEventListener('resize', resize, { passive: true });

  const reducedMotion = window.matchMedia('(prefers-reduced-motion: reduce)').matches;
  if (!reducedMotion) {
    window.addEventListener(
      'pointermove',
      (e) => {
        state.pointerX = (e.clientX / window.innerWidth - 0.5) * 2;
        state.pointerY = (e.clientY / window.innerHeight - 0.5) * 2;
      },
      { passive: true }
    );
  }

  const tmpVecA = new THREE.Vector3();
  const tmpVecB = new THREE.Vector3();
  const tmpClasp = new THREE.Vector3();

  function applyStagePose(dt) {
    state.time += dt;
    const breath = reducedMotion ? 0 : Math.sin(state.time * 1.15) * 0.045;
    const breathRot = reducedMotion ? 0 : Math.sin(state.time * 0.72) * 0.016;

    // Smooth pointer parallax
    state.curPX = lerp(state.curPX, state.pointerX, Math.min(1, dt * 4.5));
    state.curPY = lerp(state.curPY, state.pointerY, Math.min(1, dt * 4.5));

    const px = state.curPX;
    const py = state.curPY;

    if (state.mode === 'hero') {
      // Monumental sculptural 3/4 titanium phone on the right side of the studio
      laptopGroup.visible = false;
      laptopShadow.visible = false;
      bridgeGroup.visible = false;
      phoneGroup.visible = true;
      phoneShadow.visible = true;

      refreshPhoneTexture('connected');

      if (isMobile) {
        camera.position.set(0, 0.12, 11.4);
        camera.lookAt(0, -0.05, 0);
        phoneGroup.position.set(0, -1.78 + breath * 0.5, 0.1);
        phoneGroup.rotation.set(-0.08 + py * 0.04, -0.24 + px * 0.07, 0.04);
        phoneGroup.scale.setScalar(0.92);
        phoneShadow.position.set(0, -3.45, -0.2);
        phoneShadow.scale.set(0.96, 0.78, 1);
        phoneShadow.material.opacity = 0.40;
      } else {
        camera.position.set(0.18, 0.30, 8.1);
        camera.lookAt(0.0, 0.0, 0);
        phoneGroup.position.set(1.72, -0.08 + breath, 0.42);
        phoneGroup.rotation.set(-0.09 + py * 0.032, -0.34 + px * 0.06 + breathRot, 0.042);
        phoneGroup.scale.setScalar(1.18);
        phoneShadow.position.set(1.76, -2.30, 0.1);
        phoneShadow.scale.set(1.18, 0.9, 1);
        phoneShadow.material.opacity = 0.44 - breath * 0.8;
      }
      return;
    }

    if (state.mode === 'relay') {
      const p = clamp(state.manualSnap !== null ? state.manualSnap : state.relayProgress);
      const lidOpenT = smoothstep(0.0, 0.24, p);
      const snapT = smoothstep(0.28, 0.42, p);
      const recoilWave =
        p > 0.28 && p < 0.56 ? Math.sin(((p - 0.28) / 0.28) * Math.PI) * Math.exp(-(p - 0.28) * 6.5) : 0;
      const handoffT = smoothstep(0.42, 0.72, p);
      const closeupT = smoothstep(0.68, 0.98, p);
      const isDetached = p >= 0.30;

      refreshPhoneTexture(isDetached ? 'detached' : 'connected');
      refreshLaptopTexture(isDetached);

      laptopGroup.visible = true;
      laptopShadow.visible = true;
      phoneGroup.visible = true;
      phoneShadow.visible = true;
      bridgeGroup.visible = true;

      // Two-zone clean framing: hardware ALWAYS lives cleanly BELOW the top HUD copy!
      const scaleBase = isMobile ? 0.52 : 0.88;

      const lapX = isMobile
        ? lerp(-1.12, -2.55, handoffT) - recoilWave * 0.16
        : lerp(-1.82, -3.95, handoffT) - lerp(0, 1.8, closeupT) - recoilWave * 0.22;
      const lapY = isMobile ? lerp(-1.62, -1.78, handoffT) : lerp(-1.82, -1.92, handoffT);
      const lapZ = lerp(-0.22, -1.85, handoffT) - lerp(0, 2.0, closeupT);
      laptopGroup.position.set(lapX, lapY, lapZ);
      laptopGroup.rotation.set(
        lerp(0.14, 0.08, handoffT),
        lerp(0.22, 0.34, handoffT) - recoilWave * 0.055,
        lerp(0, -0.018, recoilWave)
      );
      laptopGroup.scale.setScalar(scaleBase * lerp(1.0, 0.86, handoffT));
      lidPivot.rotation.x = lerp(0.22, -0.20, easeOutCubic(lidOpenT));

      laptopShadow.position.set(lapX, lapY - 0.16, lapZ + 0.12);
      laptopShadow.scale.set(
        scaleBase * lerp(1.0, 0.84, handoffT),
        scaleBase * lerp(1.0, 0.84, handoffT),
        1
      );
      laptopShadow.material.opacity = lerp(0.42, 0.10, closeupT);

      // Phone choreography: sits clearly beneath top HUD even at full close-up!
      const phStartX = isMobile ? 1.52 : 2.95;
      const phStartY = isMobile ? -1.48 : -0.92;
      const phStartZ = isMobile ? 0.12 : 0.24;
      const phMidX = isMobile ? 0.0 : 1.15;
      const phMidY = isMobile ? -1.45 : -0.96;
      const phMidZ = isMobile ? 0.82 : 1.12;

      let phX = lerp(phStartX, phMidX, handoffT);
      phX = lerp(phX, 0.0, closeupT) + recoilWave * 0.20;
      const phoneYClose = isMobile ? -1.18 : -1.04;
      let phY = lerp(phStartY, phMidY, handoffT);
      phY = lerp(phY, phoneYClose, closeupT) + breath * 0.65 * (1 - closeupT * 0.7);
      let phZ = lerp(phStartZ, phMidZ, handoffT);
      phZ = lerp(phZ, isMobile ? 1.45 : 2.38, closeupT);

      phoneGroup.position.set(phX, phY, phZ);
      phoneGroup.rotation.set(
        lerp(-0.07, 0.0, closeupT) + py * 0.022 * (1 - closeupT * 0.6),
        lerp(-0.22, 0.0, closeupT) + px * 0.036 * (1 - closeupT * 0.6) + recoilWave * 0.08,
        lerp(0.025, 0.0, closeupT) - recoilWave * 0.04
      );
      phoneGroup.scale.setScalar(
        (isMobile ? 0.62 : 0.88) * lerp(1.0, isMobile ? 1.32 : 1.12, closeupT)
      );

      phoneShadow.position.set(phX, phY - 1.98 * phoneGroup.scale.y, phZ - 0.1);
      phoneShadow.scale.set(phoneGroup.scale.x * 1.08, 0.76, 1);
      phoneShadow.material.opacity = lerp(0.42, 0.26, closeupT);

      // Pull camera slightly higher looking UP so the entire 3D stage drops gracefully below HUD!
      if (isMobile) {
        camera.position.set(0, lerp(0.85, 0.25, closeupT), lerp(10.8, 9.6, closeupT));
        camera.lookAt(0, lerp(-0.18, -0.02, closeupT), 0);
      } else {
        camera.position.set(
          lerp(0.18, 0.0, closeupT),
          lerp(0.92, 0.18, closeupT),
          lerp(11.6, 10.2, closeupT)
        );
        camera.lookAt(lerp(0.12, 0.0, closeupT), lerp(0.22, 0.35, closeupT), 0);
      }

      // Compute world anchor ports for magnetic bridge
      laptopGroup.updateMatrixWorld(true);
      phoneGroup.updateMatrixWorld(true);
      tmpVecA.copy(laptopPortLocal).applyMatrix4(laptopGroup.matrixWorld);
      tmpVecB.copy(phonePortLocal).applyMatrix4(phoneGroup.matrixWorld);

      tmpClasp.lerpVectors(tmpVecA, tmpVecB, 0.50);
      tmpClasp.y += isMobile ? 0.04 : 0.08;
      tmpClasp.z += 0.20;

      const splitEase = easeOutBack(snapT, 1.4);
      const fadeClasp = 1 - smoothstep(0.48, 0.72, p);
      bridgeGroup.visible = fadeClasp > 0.01;

      const splitGap = lerp(0.146, 0.56, splitEase);
      leftHalf.position.set(tmpClasp.x - splitGap, tmpClasp.y, tmpClasp.z);
      rightHalf.position.set(tmpClasp.x + splitGap, tmpClasp.y, tmpClasp.z);

      leftHalf.rotation.set(0, -0.08 * splitEase, 0.18 * splitEase);
      rightHalf.rotation.set(0, 0.08 * splitEase, -0.18 * splitEase);

      leftHalf.scale.setScalar((isMobile ? 0.66 : 0.96) * fadeClasp);
      rightHalf.scale.setScalar((isMobile ? 0.66 : 0.96) * fadeClasp);

      if (isDetached) {
        ledMat.emissiveIntensity = 0;
        ledMat.color.setHex(0x2d3a36);
      } else {
        const ledPulse = reducedMotion ? 1.7 : 1.35 + Math.sin(state.time * 3.4) * 0.45;
        ledMat.emissiveIntensity = ledPulse;
        ledMat.color.setHex(0x10b981);
      }

      // Ultra-delicate dual hairline acoustic pulse rings at snap moment
      const ringT = clamp((p - 0.28) / 0.18, 0, 1);
      pulseRing.position.copy(tmpClasp);
      pulseRingOuter.position.copy(tmpClasp);
      if (ringT > 0 && ringT < 1) {
        pulseRing.visible = true;
        pulseRingOuter.visible = true;
        const rScale = lerp(0.6, 2.7, easeOutCubic(ringT));
        pulseRing.scale.setScalar(rScale);
        pulseRingOuter.scale.setScalar(rScale * 1.15);
        pulseRingMat.opacity = Math.sin(ringT * Math.PI) * 0.42;
        pulseRingOuterMat.opacity = Math.sin(ringT * Math.PI) * 0.22;
      } else {
        pulseRing.visible = false;
        pulseRingOuter.visible = false;
        pulseRingMat.opacity = 0;
        pulseRingOuterMat.opacity = 0;
      }

      const cableRetract = smoothstep(0.32, 0.52, p);
      const cableKey = `${tmpVecA.x.toFixed(2)},${tmpVecB.x.toFixed(2)},${cableRetract.toFixed(3)},${splitGap.toFixed(3)}`;
      if (cableKey !== lastCableKey && fadeClasp > 0.02) {
        lastCableKey = cableKey;
        const leftTarget = leftHalf.position.clone().add(new THREE.Vector3(-0.14 * leftHalf.scale.x, 0, 0));
        const rightTarget = rightHalf.position.clone().add(new THREE.Vector3(0.14 * rightHalf.scale.x, 0, 0));
        updateCable('left', tmpVecA, leftTarget, cableRetract);
        updateCable('right', tmpVecB, rightTarget, cableRetract);
      }
      if (leftCableMesh) leftCableMesh.visible = fadeClasp > 0.02 && cableRetract < 0.96;
      if (rightCableMesh) rightCableMesh.visible = fadeClasp > 0.02 && cableRetract < 0.96;
      return;
    }

    if (state.mode === 'finale') {
      const f = clamp(state.finaleProgress);
      const riseT = easeOutCubic(smoothstep(0.0, 0.62, f));

      laptopGroup.visible = false;
      laptopShadow.visible = false;
      bridgeGroup.visible = false;
      phoneGroup.visible = true;
      phoneShadow.visible = true;

      // Keep the screen's center icon pedestal clean until flying Logo lands at f >= 0.78
      refreshPhoneTexture(f >= 0.76 ? 'home' : 'home-empty');

      phoneGroup.position.set(
        0,
        lerp(isMobile ? -2.6 : -2.55, isMobile ? -1.15 : -1.04, riseT) + breath * 0.35,
        lerp(-0.8, isMobile ? 0.25 : 0.45, riseT)
      );
      phoneGroup.rotation.set(
        lerp(0.22, 0.0, riseT) + py * 0.02,
        lerp(-0.16, 0.0, riseT) + px * 0.032,
        0
      );
      phoneGroup.scale.setScalar(isMobile ? lerp(0.76, 0.90, riseT) : lerp(0.84, 0.96, riseT));

      phoneShadow.position.set(0, phoneGroup.position.y - 2.02 * phoneGroup.scale.y, 0);
      phoneShadow.scale.set(phoneGroup.scale.x * 1.12, 0.85, 1);
      phoneShadow.material.opacity = lerp(0.18, 0.42, riseT);

      camera.position.set(0, 0.28, isMobile ? 10.6 : 9.6);
      camera.lookAt(0, 0.36, 0);
      return;
    }

    // Hidden mode
    laptopGroup.visible = false;
    laptopShadow.visible = false;
    phoneGroup.visible = false;
    phoneShadow.visible = false;
    bridgeGroup.visible = false;
  }

  function requestRender() {
    state.dirty = true;
  }

  function renderFrame(now) {
    rafId = requestAnimationFrame(renderFrame);
    const dt = Math.min(0.05, (now - lastTs) / 1000);
    lastTs = now;

    if (state.opacity <= 0.005 || state.mode === 'hidden') {
      return;
    }

    applyStagePose(dt);
    renderer.render(scene, camera);
    state.dirty = false;
  }

  // Render first frame synchronously so initial paint & snapshots are instant!
  applyStagePose(0.016);
  renderer.render(scene, camera);
  rafId = requestAnimationFrame(renderFrame);

  return {
    supported: true,
    renderer,
    scene,
    camera,
    setMode(mode) {
      if (state.mode !== mode) {
        state.mode = mode;
        state.dirty = true;
      }
    },
    setRelayProgress(p) {
      state.relayProgress = clamp(p);
      state.dirty = true;
    },
    setFinaleProgress(p) {
      state.finaleProgress = clamp(p);
      state.dirty = true;
    },
    setManualSnap(val) {
      state.manualSnap = val === null ? null : clamp(val);
      state.dirty = true;
    },
    setOpacity(o) {
      state.opacity = clamp(o);
      renderer.domElement.style.opacity = String(state.opacity);
      renderer.domElement.style.visibility = state.opacity <= 0.005 ? 'hidden' : 'visible';
    },
    renderNow() {
      applyStagePose(0.016);
      renderer.render(scene, camera);
    },
    getPhoneScreenRect() {
      // Projects the phone screen corners into viewport CSS pixels for crisp overlay sync
      phoneGroup.updateMatrixWorld(true);
      const hw = screenW / 2;
      const hh = screenH / 2;
      const z = pD / 2 + 0.054;
      const corners = [
        new THREE.Vector3(-hw, hh, z),
        new THREE.Vector3(hw, hh, z),
        new THREE.Vector3(-hw, -hh, z),
      ].map((c) => {
        c.applyMatrix4(phoneGroup.matrixWorld).project(camera);
        return {
          x: (c.x * 0.5 + 0.5) * state.width,
          y: (-c.y * 0.5 + 0.5) * state.height,
        };
      });
      return {
        left: corners[0].x,
        top: corners[0].y,
        width: corners[1].x - corners[0].x,
        height: corners[2].y - corners[0].y,
      };
    },
    getClaspScreenPos() {
      bridgeGroup.updateMatrixWorld(true);
      const p = tmpClasp.clone().project(camera);
      return {
        x: (p.x * 0.5 + 0.5) * state.width,
        y: (-p.y * 0.5 + 0.5) * state.height,
      };
    },
    getPhoneHomeIconPos() {
      phoneGroup.updateMatrixWorld(true);
      // Matches the pedestal centered at y=980 in 1024x2216 canvas
      const localY = (0.5 - 980 / 2216) * screenH;
      const pt = new THREE.Vector3(0, localY, pD / 2 + 0.054).applyMatrix4(phoneGroup.matrixWorld).project(camera);
      return {
        x: (pt.x * 0.5 + 0.5) * state.width,
        y: (-pt.y * 0.5 + 0.5) * state.height,
      };
    },
    getDebugInfo() {
      const ctx = renderer.getContext();
      return {
        webgl2: ctx instanceof WebGL2RenderingContext,
        mode: state.mode,
        relayProgress: Number(state.relayProgress.toFixed(3)),
        finaleProgress: Number(state.finaleProgress.toFixed(3)),
        opacity: Number(state.opacity.toFixed(3)),
        phonePos: phoneGroup.position.toArray().map((n) => Number(n.toFixed(3))),
        laptopPos: laptopGroup.position.toArray().map((n) => Number(n.toFixed(3))),
        drawCalls: renderer.info.render.calls,
        triangles: renderer.info.render.triangles,
      };
    },
    destroy() {
      cancelAnimationFrame(rafId);
      window.removeEventListener('resize', resize);
      renderer.dispose();
    },
  };
}
