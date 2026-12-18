/**
 * GrassBag v12 — Photorealistic 3D Studio Stage (Three.js WebGL2)
 *
 * Includes:
 *   - Dynamic camera-frustum safe-area solver driven by real DOM bounding rects
 *     so Hero, Relay, and Finale fit cleanly with zero clipping & zero overlap
 *     across 1280×720, 1440×900, 1920×1080, 2560×1440, 1024×768, and 390×844.
 *   - Exact Vector3.project(camera) screen anchors for all 2D overlays
 *     (clasp snap label, finale flying icon + exact projected icon slot size).
 *   - Custom PMREM studio environment with deep charcoal negative-fill flags.
 *   - Subtle cover-glass specular sheen layer over both phone & laptop displays.
 *   - Two-layer grounded contact AO + ambient bounce shadows & rubber feet.
 *   - High-res laser-etched ANSI keycap legends aligned to exact row bounds.
 *   - Braided silver-grey fabric magnetic cables + strain-relief collars +
 *     chamfered dual-lobe clasp with gold-plated pogo pins.
 */

import {
  THREE,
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

function createSquircleShape(width, height, cornerRadius, samplesPerCorner = 24) {
  const shape = new THREE.Shape();
  const hw = width / 2;
  const hh = height / 2;
  const r = Math.min(cornerRadius, hw * 0.96, hh * 0.96);
  const exp = 2.65;
  const pts = [];

  const corners = [
    { cx: hw - r, cy: hh - r, a0: 0, a1: Math.PI / 2 },
    { cx: -hw + r, cy: hh - r, a0: Math.PI / 2, a1: Math.PI },
    { cx: -hw + r, cy: -hh + r, a0: Math.PI, a1: Math.PI * 1.5 },
    { cx: hw - r, cy: -hh + r, a0: Math.PI * 1.5, a1: Math.PI * 2 },
  ];

  corners.forEach((c) => {
    for (let i = 0; i <= samplesPerCorner; i += 1) {
      const t = i / samplesPerCorner;
      const a = lerp(c.a0, c.a1, t);
      const ca = Math.cos(a);
      const sa = Math.sin(a);
      const x = c.cx + Math.sign(ca) * Math.pow(Math.abs(ca), 2 / exp) * r;
      const y = c.cy + Math.sign(sa) * Math.pow(Math.abs(sa), 2 / exp) * r;
      pts.push(new THREE.Vector2(x, y));
    }
  });

  shape.moveTo(pts[0].x, pts[0].y);
  for (let i = 1; i < pts.length; i += 1) {
    shape.lineTo(pts[i].x, pts[i].y);
  }
  shape.closePath();
  return shape;
}

function traceSquirclePath(ctx, x, y, w, h, r) {
  const hw = w / 2;
  const hh = h / 2;
  const cx0 = x + hw;
  const cy0 = y + hh;
  const rad = Math.min(r, hw * 0.96, hh * 0.96);
  const exp = 2.65;
  const seg = 22;

  const corners = [
    { cx: cx0 + hw - rad, cy: cy0 - hh + rad, a0: -Math.PI / 2, a1: 0 },
    { cx: cx0 + hw - rad, cy: cy0 + hh - rad, a0: 0, a1: Math.PI / 2 },
    { cx: cx0 - hw + rad, cy: cy0 + hh - rad, a0: Math.PI / 2, a1: Math.PI },
    { cx: cx0 - hw + rad, cy: cy0 - hh + rad, a0: Math.PI, a1: Math.PI * 1.5 },
  ];

  ctx.beginPath();
  let first = true;
  corners.forEach((c) => {
    for (let i = 0; i <= seg; i += 1) {
      const a = lerp(c.a0, c.a1, i / seg);
      const ca = Math.cos(a);
      const sa = Math.sin(a);
      const px = c.cx + Math.sign(ca) * Math.pow(Math.abs(ca), 2 / exp) * rad;
      const py = c.cy + Math.sign(sa) * Math.pow(Math.abs(sa), 2 / exp) * rad;
      if (first) {
        ctx.moveTo(px, py);
        first = false;
      } else {
        ctx.lineTo(px, py);
      }
    }
  });
  ctx.closePath();
}

function createSquircleAlphaMap(width, height, cornerRadius) {
  const c = document.createElement('canvas');
  c.width = width;
  c.height = height;
  const ctx = c.getContext('2d');
  ctx.fillStyle = '#000000';
  ctx.fillRect(0, 0, width, height);
  ctx.fillStyle = '#FFFFFF';
  traceSquirclePath(ctx, 0, 0, width, height, cornerRadius);
  ctx.fill();
  const tex = new THREE.CanvasTexture(c);
  tex.minFilter = THREE.LinearFilter;
  tex.magFilter = THREE.LinearFilter;
  return tex;
}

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
  rCtx.fillStyle = '#383838';
  rCtx.fillRect(0, 0, size, size);

  let s = 2049 + seedOffset * 131;
  const rand = () => {
    s = (s * 16807) % 2147483647;
    return (s - 1) / 2147483646;
  };

  for (let y = 0; y < size; y += 1) {
    const band = (rand() - 0.5) * 32 * streakContrast;
    const bv = Math.round(clamp(128 + band, 76, 182));
    const rv = Math.round(clamp(56 + band * 0.72, 28, 96));
    bCtx.fillStyle = `rgb(${bv},${bv},${bv})`;
    bCtx.fillRect(0, y, size, 1);
    rCtx.fillStyle = `rgb(${rv},${rv},${rv})`;
    rCtx.fillRect(0, y, size, 1);
  }

  for (let i = 0; i < 960; i += 1) {
    const x = rand() * size;
    const y = rand() * size;
    const w = 30 + rand() * 220;
    const alpha = 0.036 + rand() * 0.055;
    const light = rand() > 0.45 ? 255 : 0;
    bCtx.fillStyle = `rgba(${light},${light},${light},${alpha})`;
    bCtx.fillRect(x, y, w, 1);
  }

  const bumpMap = new THREE.CanvasTexture(bumpCanvas);
  bumpMap.wrapS = THREE.RepeatWrapping;
  bumpMap.wrapT = THREE.RepeatWrapping;
  bumpMap.repeat.set(2, 3);

  const roughnessMap = new THREE.CanvasTexture(roughCanvas);
  roughnessMap.wrapS = THREE.RepeatWrapping;
  roughnessMap.wrapT = THREE.RepeatWrapping;
  roughnessMap.repeat.set(2, 3);

  return { bumpMap, roughnessMap };
}

function createBeadBlastedMaps() {
  const size = 256;
  const roughCanvas = document.createElement('canvas');
  roughCanvas.width = size;
  roughCanvas.height = size;
  const rCtx = roughCanvas.getContext('2d');
  const img = rCtx.createImageData(size, size);

  let s = 7919;
  const rand = () => {
    s = (s * 48271) % 2147483647;
    return (s - 1) / 2147483646;
  };

  for (let i = 0; i < size * size * 4; i += 4) {
    const v = Math.round(62 + (rand() - 0.5) * 28);
    img.data[i] = v;
    img.data[i + 1] = v;
    img.data[i + 2] = v;
    img.data[i + 3] = 255;
  }
  rCtx.putImageData(img, 0, 0);

  const roughnessMap = new THREE.CanvasTexture(roughCanvas);
  roughnessMap.wrapS = THREE.RepeatWrapping;
  roughnessMap.wrapT = THREE.RepeatWrapping;
  roughnessMap.repeat.set(6, 4);
  return { roughnessMap };
}

function createBraidedCableMaps() {
  const w = 128;
  const h = 128;
  const c = document.createElement('canvas');
  c.width = w;
  c.height = h;
  const ctx = c.getContext('2d');

  const bc = document.createElement('canvas');
  bc.width = w;
  bc.height = h;
  const bCtx = bc.getContext('2d');

  ctx.fillStyle = '#aeb5c0';
  ctx.fillRect(0, 0, w, h);
  bCtx.fillStyle = '#6a6a6a';
  bCtx.fillRect(0, 0, w, h);

  const step = 16;
  for (let y = -h; y < h * 2; y += step) {
    ctx.strokeStyle = 'rgba(242, 245, 250, 0.88)';
    ctx.lineWidth = 4.6;
    ctx.beginPath();
    ctx.moveTo(0, y);
    ctx.lineTo(w, y + w);
    ctx.stroke();

    bCtx.strokeStyle = '#e0e0e0';
    bCtx.lineWidth = 4.8;
    bCtx.beginPath();
    bCtx.moveTo(0, y);
    bCtx.lineTo(w, y + w);
    bCtx.stroke();

    ctx.strokeStyle = 'rgba(104, 112, 126, 0.78)';
    ctx.lineWidth = 4.2;
    ctx.beginPath();
    ctx.moveTo(0, y + w);
    ctx.lineTo(w, y);
    ctx.stroke();

    bCtx.strokeStyle = '#828282';
    bCtx.lineWidth = 4.2;
    bCtx.beginPath();
    bCtx.moveTo(0, y + w);
    bCtx.lineTo(w, y);
    bCtx.stroke();
  }

  ctx.strokeStyle = 'rgba(56, 62, 72, 0.28)';
  ctx.lineWidth = 1.4;
  for (let y = 0; y < h; y += step) {
    ctx.beginPath();
    ctx.moveTo(0, y);
    ctx.lineTo(w, y);
    ctx.stroke();
  }

  const map = new THREE.CanvasTexture(c);
  map.colorSpace = THREE.SRGBColorSpace;
  map.wrapS = THREE.RepeatWrapping;
  map.wrapT = THREE.RepeatWrapping;
  map.repeat.set(9, 2);

  const bumpMap = new THREE.CanvasTexture(bc);
  bumpMap.wrapS = THREE.RepeatWrapping;
  bumpMap.wrapT = THREE.RepeatWrapping;
  bumpMap.repeat.set(9, 2);

  return { map, bumpMap };
}

function createCoverGlassSheenTexture() {
  const w = 512;
  const h = 1024;
  const c = document.createElement('canvas');
  c.width = w;
  c.height = h;
  const ctx = c.getContext('2d');
  ctx.clearRect(0, 0, w, h);

  const g1 = ctx.createLinearGradient(0, 0, w, h * 0.82);
  g1.addColorStop(0.0, 'rgba(255, 255, 255, 0.0)');
  g1.addColorStop(0.18, 'rgba(255, 255, 255, 0.14)');
  g1.addColorStop(0.28, 'rgba(255, 255, 255, 0.24)');
  g1.addColorStop(0.39, 'rgba(255, 255, 255, 0.04)');
  g1.addColorStop(0.56, 'rgba(255, 255, 255, 0.0)');
  g1.addColorStop(0.68, 'rgba(235, 244, 255, 0.10)');
  g1.addColorStop(0.75, 'rgba(255, 255, 255, 0.0)');
  g1.addColorStop(1.0, 'rgba(255, 255, 255, 0.0)');
  ctx.fillStyle = g1;
  ctx.fillRect(0, 0, w, h);

  const edge = ctx.createLinearGradient(0, 0, w * 0.65, h * 0.45);
  edge.addColorStop(0, 'rgba(255, 255, 255, 0.20)');
  edge.addColorStop(0.5, 'rgba(255, 255, 255, 0.04)');
  edge.addColorStop(1, 'rgba(255, 255, 255, 0)');
  ctx.fillStyle = edge;
  ctx.fillRect(0, 0, w, h);

  const tex = new THREE.CanvasTexture(c);
  tex.colorSpace = THREE.SRGBColorSpace;
  tex.wrapS = THREE.ClampToEdgeWrapping;
  tex.wrapT = THREE.ClampToEdgeWrapping;
  return tex;
}

function createKeyboardLegendsTexture(rowsMeta, bounds) {
  const texW = 2048;
  const texH = 1024;
  const c = document.createElement('canvas');
  c.width = texW;
  c.height = texH;
  const ctx = c.getContext('2d');
  ctx.clearRect(0, 0, texW, texH);

  const mapX = (wx) => ((wx - bounds.minX) / (bounds.maxX - bounds.minX)) * texW;
  const mapY = (wz) => ((wz - bounds.minZ) / (bounds.maxZ - bounds.minZ)) * texH;

  ctx.textBaseline = 'middle';

  rowsMeta.forEach((kp) => {
    const cx = mapX(kp.x);
    const cy = mapY(kp.z);
    const kw = (kp.w / (bounds.maxX - bounds.minX)) * texW;
    const kh = (kp.d / (bounds.maxZ - bounds.minZ)) * texH;
    const label = kp.label;
    if (!label) return;

    if (kp.isF) {
      ctx.font = '600 22px system-ui, "SF Pro Text", "Helvetica Neue", sans-serif';
      ctx.textAlign = 'center';
      ctx.fillStyle = 'rgba(232, 237, 244, 0.90)';
      ctx.fillText(label, cx, cy + 1);
    } else if (kp.align === 'left') {
      ctx.font = '500 25px system-ui, "SF Pro Text", "Helvetica Neue", sans-serif';
      ctx.textAlign = 'left';
      ctx.fillStyle = 'rgba(234, 238, 245, 0.92)';
      ctx.fillText(label, cx - kw * 0.36, cy + kh * 0.14);
    } else if (kp.align === 'right') {
      ctx.font = '500 25px system-ui, "SF Pro Text", "Helvetica Neue", sans-serif';
      ctx.textAlign = 'right';
      ctx.fillStyle = 'rgba(234, 238, 245, 0.92)';
      ctx.fillText(label, cx + kw * 0.36, cy + kh * 0.14);
    } else if (kp.sub) {
      ctx.textAlign = 'center';
      ctx.fillStyle = 'rgba(222, 228, 238, 0.80)';
      ctx.font = '500 22px system-ui, "SF Pro Text", "Helvetica Neue", sans-serif';
      ctx.fillText(kp.sub, cx, cy - kh * 0.18);
      ctx.fillStyle = 'rgba(240, 244, 250, 0.96)';
      ctx.font = '500 28px system-ui, "SF Pro Text", "Helvetica Neue", sans-serif';
      ctx.fillText(label, cx, cy + kh * 0.16);
    } else if (kp.isSym) {
      ctx.textAlign = 'center';
      ctx.fillStyle = 'rgba(236, 240, 246, 0.94)';
      ctx.font = '500 28px system-ui, "SF Pro Text", "Helvetica Neue", sans-serif';
      ctx.fillText(label, cx, cy + 1);
    } else if (kp.isArrow) {
      ctx.textAlign = 'center';
      ctx.fillStyle = 'rgba(234, 238, 245, 0.92)';
      ctx.font = '600 24px system-ui, sans-serif';
      ctx.fillText(label, cx, cy + 2);
    } else {
      ctx.textAlign = 'center';
      ctx.fillStyle = 'rgba(240, 244, 250, 0.96)';
      ctx.font = '500 35px system-ui, "SF Pro Text", "Helvetica Neue", sans-serif';
      ctx.fillText(label, cx, cy + 1);
    }
  });

  const tex = new THREE.CanvasTexture(c);
  tex.colorSpace = THREE.SRGBColorSpace;
  tex.anisotropy = 16;
  return tex;
}

function createSpeakerGrilleTexture() {
  const w = 128;
  const h = 512;
  const c = document.createElement('canvas');
  c.width = w;
  c.height = h;
  const ctx = c.getContext('2d');
  ctx.clearRect(0, 0, w, h);
  ctx.fillStyle = 'rgba(32, 36, 44, 0.48)';
  for (let y = 12; y < h - 8; y += 9) {
    for (let x = 14; x < w - 10; x += 11) {
      ctx.beginPath();
      ctx.arc(x + ((y / 9) % 2 === 0 ? 0 : 4), y, 1.5, 0, Math.PI * 2);
      ctx.fill();
    }
  }
  const tex = new THREE.CanvasTexture(c);
  tex.colorSpace = THREE.SRGBColorSpace;
  return tex;
}

function createContactAOTexture() {
  const size = 256;
  const c = document.createElement('canvas');
  c.width = size;
  c.height = size;
  const ctx = c.getContext('2d');
  const grad = ctx.createRadialGradient(size / 2, size / 2, size * 0.02, size / 2, size / 2, size * 0.48);
  grad.addColorStop(0.0, 'rgba(10, 14, 22, 0.56)');
  grad.addColorStop(0.28, 'rgba(10, 14, 22, 0.36)');
  grad.addColorStop(0.62, 'rgba(12, 16, 26, 0.09)');
  grad.addColorStop(1.0, 'rgba(12, 16, 26, 0)');
  ctx.fillStyle = grad;
  ctx.fillRect(0, 0, size, size);
  const tex = new THREE.CanvasTexture(c);
  tex.colorSpace = THREE.SRGBColorSpace;
  return tex;
}

function createAmbientShadowTexture() {
  const size = 256;
  const c = document.createElement('canvas');
  c.width = size;
  c.height = size;
  const ctx = c.getContext('2d');
  const grad = ctx.createRadialGradient(size / 2, size / 2, size * 0.04, size / 2, size / 2, size * 0.50);
  grad.addColorStop(0.0, 'rgba(16, 22, 34, 0.24)');
  grad.addColorStop(0.35, 'rgba(18, 24, 36, 0.13)');
  grad.addColorStop(0.70, 'rgba(18, 24, 36, 0.035)');
  grad.addColorStop(1.0, 'rgba(18, 24, 36, 0)');
  ctx.fillStyle = grad;
  ctx.fillRect(0, 0, size, size);
  const tex = new THREE.CanvasTexture(c);
  tex.colorSpace = THREE.SRGBColorSpace;
  return tex;
}

function createStudioEnvironment(renderer) {
  const pmrem = new THREE.PMREMGenerator(renderer);
  pmrem.compileEquirectangularShader();

  const envScene = new THREE.Scene();
  envScene.background = new THREE.Color(0.58, 0.61, 0.66);

  const addPanel = (w, h, color, pos, lookAtZero = true, rot = null) => {
    const m = new THREE.Mesh(
      new THREE.PlaneGeometry(w, h),
      new THREE.MeshBasicMaterial({ color, side: THREE.DoubleSide })
    );
    m.position.set(pos[0], pos[1], pos[2]);
    if (rot) {
      m.rotation.set(rot[0], rot[1], rot[2]);
    } else if (lookAtZero) {
      m.lookAt(0, 0, 0);
    }
    envScene.add(m);
    return m;
  };

  addPanel(20, 3.0, new THREE.Color(3.65, 3.60, 3.52), [0, 7.2, 1.5], false, [Math.PI / 2, 0, 0]);
  addPanel(16, 8, new THREE.Color(1.52, 1.56, 1.64), [0, 7.6, -2.5], false, [Math.PI / 2, 0, 0]);
  addPanel(8.2, 11.2, new THREE.Color(4.0, 3.88, 3.72), [-7.5, 4.2, 7.0]);
  addPanel(5.8, 13.0, new THREE.Color(2.75, 3.08, 3.62), [8.8, 2.6, -1.8]);
  addPanel(1.35, 14, new THREE.Color(4.9, 5.0, 5.2), [4.9, 0.8, 6.8]);
  addPanel(1.25, 14, new THREE.Color(4.4, 4.48, 4.65), [-5.6, 1.2, 6.2]);

  // Strategic deep charcoal negative-fill black flags
  const flagDark = new THREE.Color(0.032, 0.038, 0.052);
  const flagMid = new THREE.Color(0.075, 0.088, 0.112);

  addPanel(5.4, 13.5, flagDark, [7.2, 0.2, 4.2]);
  addPanel(5.8, 10.0, flagDark, [-7.8, -1.2, 2.4]);
  addPanel(14.0, 4.8, flagMid, [0, 3.6, -8.2]);
  addPanel(12.0, 2.4, flagMid, [0, -2.8, 7.8]);
  addPanel(6.0, 12.0, flagDark, [3.2, 1.6, -8.5]);
  addPanel(28, 28, new THREE.Color(1.28, 1.32, 1.38), [0, -4.6, 0], false, [-Math.PI / 2, 0, 0]);

  const rt = pmrem.fromScene(envScene, 0.026);
  pmrem.dispose();
  return rt.texture;
}

export function createGrassBag3DStage(container) {
  const probeCanvas = document.createElement('canvas');
  const gl = probeCanvas.getContext('webgl2', { antialias: true, alpha: true });
  if (!gl) {
    return { supported: false, reason: 'no-webgl2' };
  }

  const renderer = new THREE.WebGLRenderer({
    antialias: true,
    alpha: true,
    powerPreference: 'high-performance',
    preserveDrawingBuffer: true,
  });
  renderer.setPixelRatio(Math.min(window.devicePixelRatio || 1, 2));
  renderer.outputColorSpace = THREE.SRGBColorSpace;
  renderer.toneMapping = THREE.ACESFilmicToneMapping;
  renderer.toneMappingExposure = 1.04;
  renderer.domElement.className = 'gb-webgl-canvas';
  renderer.domElement.setAttribute('aria-hidden', 'true');
  container.appendChild(renderer.domElement);

  const scene = new THREE.Scene();
  const FOV_DEG = 32;
  const CAM_Z = 10.8;
  // Tight near/far planes (1.0..40.0) boost depth-buffer precision 10x to kill Z-fighting!
  const camera = new THREE.PerspectiveCamera(FOV_DEG, 16 / 9, 1.0, 40.0);
  // Camera always looks squarely down -Z so screenRect ↔ worldRect is exact & distortion-free
  camera.position.set(0, 0, CAM_Z);
  camera.lookAt(0, 0, 0);

  const envTex = createStudioEnvironment(renderer);
  scene.environment = envTex;

  const hemi = new THREE.HemisphereLight(0xfefefe, 0xcbd2de, 0.72);
  scene.add(hemi);

  const keyLight = new THREE.DirectionalLight(0xfff8ee, 1.72);
  keyLight.position.set(-5.8, 7.8, 8.6);
  scene.add(keyLight);

  const rimLight = new THREE.DirectionalLight(0xd4e6ff, 1.48);
  rimLight.position.set(8.2, 4.4, -3.4);
  scene.add(rimLight);

  const fillLight = new THREE.DirectionalLight(0xffffff, 0.42);
  fillLight.position.set(3.2, -1.8, 7.8);
  scene.add(fillLight);

  const titaniumMaps = createBrushedMetalMaps(1, 1.15);
  const aluminumMaps = createBeadBlastedMaps();
  const braidedMaps = createBraidedCableMaps();
  const contactAOTex = createContactAOTexture();
  const ambientShadowTex = createAmbientShadowTexture();
  const speakerGrilleTex = createSpeakerGrilleTexture();
  const phoneSheenTex = createCoverGlassSheenTexture();
  const laptopSheenTex = createCoverGlassSheenTexture();

  const titaniumMat = new THREE.MeshPhysicalMaterial({
    color: 0xcbd1da,
    metalness: 0.94,
    roughness: 0.22,
    bumpMap: titaniumMaps.bumpMap,
    bumpScale: 0.0028,
    roughnessMap: titaniumMaps.roughnessMap,
    clearcoat: 0.36,
    clearcoatRoughness: 0.14,
    envMapIntensity: 1.48,
  });

  const titaniumRimMat = new THREE.MeshPhysicalMaterial({
    color: 0xecf1f7,
    metalness: 0.96,
    // Roughness >= 0.16 prevents subpixel specular shimmer on thin chamfer bevels while scrolling
    roughness: 0.18,
    clearcoat: 0.48,
    clearcoatRoughness: 0.14,
    envMapIntensity: 1.52,
  });

  const grooveDarkMat = new THREE.MeshStandardMaterial({
    color: 0x3b414c,
    metalness: 0.65,
    roughness: 0.48,
  });

  const antennaMat = new THREE.MeshStandardMaterial({
    color: 0x9aa2b0,
    metalness: 0.18,
    roughness: 0.58,
  });

  const phoneBackMat = new THREE.MeshPhysicalMaterial({
    color: 0xe6e9f0,
    metalness: 0.14,
    roughness: 0.34,
    clearcoat: 0.65,
    clearcoatRoughness: 0.16,
  });

  const aluminumMat = new THREE.MeshPhysicalMaterial({
    color: 0xcfd5de,
    metalness: 0.92,
    roughness: 0.24,
    roughnessMap: aluminumMaps.roughnessMap,
    clearcoat: 0.20,
    clearcoatRoughness: 0.20,
    envMapIntensity: 1.44,
  });

  const darkGlassMat = new THREE.MeshPhysicalMaterial({
    color: 0x0a0c10,
    metalness: 0.08,
    roughness: 0.06,
    clearcoat: 1.0,
    clearcoatRoughness: 0.035,
    envMapIntensity: 1.28,
  });

  const keycapMat = new THREE.MeshStandardMaterial({
    color: 0x1c1f26,
    metalness: 0.12,
    roughness: 0.56,
  });

  const hingeMat = new THREE.MeshStandardMaterial({
    color: 0x1d2027,
    metalness: 0.62,
    roughness: 0.34,
  });

  const goldPinMat = new THREE.MeshStandardMaterial({
    color: 0xe5be6e,
    metalness: 0.98,
    roughness: 0.16,
    envMapIntensity: 1.5,
  });

  const braidedCableMat = new THREE.MeshStandardMaterial({
    map: braidedMaps.map,
    bumpMap: braidedMaps.bumpMap,
    bumpScale: 0.012,
    color: 0xd7dce4,
    metalness: 0.22,
    roughness: 0.72,
    envMapIntensity: 0.95,
  });

  const strainReliefMat = new THREE.MeshPhysicalMaterial({
    color: 0xc2c8d2,
    metalness: 0.92,
    roughness: 0.18,
    envMapIntensity: 1.45,
  });

  const rubberFootMat = new THREE.MeshStandardMaterial({
    color: 0x1e2128,
    metalness: 0.05,
    roughness: 0.88,
  });

  const ledMat = new THREE.MeshStandardMaterial({
    color: 0x10b981,
    emissive: 0x10b981,
    emissiveIntensity: 1.9,
    roughness: 0.18,
    metalness: 0.1,
  });

  const deckWellFrameMat = new THREE.MeshStandardMaterial({ color: 0xb2b8c3, metalness: 0.55, roughness: 0.46 });
  const laptopGrooveMat = grooveDarkMat.clone();
  const laptopRimMat = titaniumRimMat.clone();
  const laptopGlassMat = darkGlassMat.clone();
  const speakerGrilleMat = new THREE.MeshBasicMaterial({ map: speakerGrilleTex, transparent: true });
  const padBevelMat = new THREE.MeshStandardMaterial({ color: 0xaab0bc, metalness: 0.72, roughness: 0.28 });
  const padMat = new THREE.MeshPhysicalMaterial({
    color: 0xd0d5de, metalness: 0.44, roughness: 0.19,
    clearcoat: 0.76, clearcoatRoughness: 0.11, envMapIntensity: 1.32,
  });
  const scoopOuterMat = new THREE.MeshStandardMaterial({ color: 0x8e95a3, metalness: 0.78, roughness: 0.36 });
  const hingeSeamMat = new THREE.MeshBasicMaterial({ color: 0x0f1217, transparent: true, opacity: 0.72 });
  const camOuterMat = new THREE.MeshBasicMaterial({ color: 0x0b0e14 });
  const camLensMat = new THREE.MeshBasicMaterial({ color: 0x22385c });

  const claspTitaniumMat = titaniumMat.clone();
  const claspRimMat = titaniumRimMat.clone();
  const claspGrooveMat = grooveDarkMat.clone();
  const claspFaceMat = new THREE.MeshStandardMaterial({ color: 0x1e222a, metalness: 0.42, roughness: 0.44 });

  const maxAniso = Math.min(16, renderer.capabilities.getMaxAnisotropy());
  const texLoader = new THREE.TextureLoader();

  function loadScreenTex(url) {
    const tex = texLoader.load(url, () => {
      state.dirty = true;
      renderer.render(scene, camera);
    });
    tex.colorSpace = THREE.SRGBColorSpace;
    tex.anisotropy = maxAniso;
    tex.generateMipmaps = true;
    tex.minFilter = THREE.LinearMipmapLinearFilter;
    tex.magFilter = THREE.LinearFilter;
    return tex;
  }

  function createCrossfadeScreenMaterial(initialTex, alphaMap, opacity = 1) {
    return new THREE.ShaderMaterial({
      uniforms: {
        uTexA: { value: initialTex },
        uTexB: { value: initialTex },
        uAlphaMap: { value: alphaMap },
        uMix: { value: 0.0 },
        uOpacity: { value: opacity },
      },
      vertexShader: `
        varying vec2 vUv;
        void main() {
          vUv = uv;
          gl_Position = projectionMatrix * modelViewMatrix * vec4(position, 1.0);
        }
      `,
      fragmentShader: `
        uniform sampler2D uTexA;
        uniform sampler2D uTexB;
        uniform sampler2D uAlphaMap;
        uniform float uMix;
        uniform float uOpacity;
        varying vec2 vUv;
        void main() {
          vec4 colA = texture2D(uTexA, vUv);
          vec4 colB = texture2D(uTexB, vUv);
          vec4 col = mix(colA, colB, clamp(uMix, 0.0, 1.0));
          float mask = texture2D(uAlphaMap, vUv).r;
          float a = mask * clamp(uOpacity, 0.0, 1.0);
          if (a < 0.002) discard;
          gl_FragColor = vec4(col.rgb, a);
          #include <colorspace_fragment>
        }
      `,
      transparent: true,
      toneMapped: false,
      polygonOffset: true,
      polygonOffsetFactor: -1,
      polygonOffsetUnits: -1,
    });
  }

  function applyMaterialListOpacity(items, alpha) {
    const a = clamp(alpha, 0, 1);
    const isSolid = a >= 0.995;
    for (let i = 0; i < items.length; i += 1) {
      const { mat, baseOpacity, alwaysTransparent } = items[i];
      const target = baseOpacity * a;
      if (alwaysTransparent) {
        if (!mat.transparent) {
          mat.transparent = true;
          mat.needsUpdate = true;
        }
        mat.opacity = target;
      } else {
        const wantTrans = !isSolid;
        if (mat.transparent !== wantTrans) {
          mat.transparent = wantTrans;
          mat.depthWrite = true;
          mat.needsUpdate = true;
        }
        mat.opacity = isSolid ? baseOpacity : target;
      }
    }
  }

  const phoneTextures = {
    'hero-home': loadScreenTex('./assets/renders/screen-phone-hero-home.webp'),
    connected: loadScreenTex('./assets/renders/screen-phone-connected.webp'),
    detached: loadScreenTex('./assets/renders/screen-phone-detached.webp'),
    'home-empty': loadScreenTex('./assets/renders/screen-phone-home-empty.webp'),
    home: loadScreenTex('./assets/renders/screen-phone-home.webp'),
  };

  const laptopTextures = {
    connected: loadScreenTex('./assets/renders/screen-laptop-workspace.webp'),
    detached: loadScreenTex('./assets/renders/screen-laptop-detached.webp'),
  };

  const phoneAlphaMask = createSquircleAlphaMap(540, 1170, 82);
  const laptopAlphaMask = createSquircleAlphaMap(512, 320, 10);

  let currentPhoneTexLabel = 'hero-home';
  let currentPhoneTexMix = 0;
  let currentLaptopTexLabel = 'connected';
  let currentLaptopTexMix = 0;

  function setPhoneScreenBlend(keyA, keyB, mixT, opacity = 1) {
    const tA = phoneTextures[keyA] ? keyA : 'connected';
    const tB = phoneTextures[keyB] ? keyB : tA;
    const m = clamp(mixT, 0, 1);
    phoneScreenMat.uniforms.uTexA.value = phoneTextures[tA];
    phoneScreenMat.uniforms.uTexB.value = phoneTextures[tB];
    phoneScreenMat.uniforms.uMix.value = m;
    phoneScreenMat.uniforms.uOpacity.value = clamp(opacity, 0, 1);
    currentPhoneTexLabel = m >= 0.5 ? tB : tA;
    currentPhoneTexMix = m;
  }

  function setLaptopScreenBlend(keyA, keyB, mixT, opacity = 1) {
    const tA = laptopTextures[keyA] ? keyA : 'connected';
    const tB = laptopTextures[keyB] ? keyB : tA;
    const m = clamp(mixT, 0, 1);
    laptopScreenMat.uniforms.uTexA.value = laptopTextures[tA];
    laptopScreenMat.uniforms.uTexB.value = laptopTextures[tB];
    laptopScreenMat.uniforms.uMix.value = m;
    laptopScreenMat.uniforms.uOpacity.value = clamp(opacity, 0, 1);
    currentLaptopTexLabel = m >= 0.5 ? tB : tA;
    currentLaptopTexMix = m;
  }

  // =========================================================================
  // 1. Flagship Brushed Titanium Smartphone (ZERO Island / Edge-to-Edge)
  // =========================================================================
  const phoneGroup = new THREE.Group();
  scene.add(phoneGroup);

  const pW = 1.62;
  const pH = 3.36;
  const pD = 0.128;

  const pShape = createSquircleShape(pW, pH, 0.285, 24);
  const phoneBodyGeo = new THREE.ExtrudeGeometry(pShape, {
    depth: pD,
    bevelEnabled: true,
    bevelThickness: 0.038,
    bevelSize: 0.032,
    bevelSegments: 16,
    curveSegments: 64,
  });
  phoneBodyGeo.center();
  phoneGroup.add(new THREE.Mesh(phoneBodyGeo, titaniumMat));

  // Strict non-coplanar Z staircase (all layers >= 0.010 apart, zero Z-fighting!)
  // phoneBody front surface sits at pD/2 + 0.038 = 0.102
  const rimOuter = createSquircleShape(pW + 0.010, pH + 0.010, 0.290, 20);
  const rimHole = createSquircleShape(pW - 0.044, pH - 0.044, 0.264, 20);
  rimOuter.holes.push(rimHole);
  const rimLipGeo = new THREE.ExtrudeGeometry(rimOuter, {
    depth: 0.010,
    bevelEnabled: true,
    bevelThickness: 0.004,
    bevelSize: 0.004,
    bevelSegments: 5,
    curveSegments: 48,
  });
  rimLipGeo.center();
  const rimLip = new THREE.Mesh(rimLipGeo, titaniumRimMat);
  rimLip.position.z = 0.118; // front face ~0.127
  rimLip.renderOrder = 2;
  phoneGroup.add(rimLip);

  const bezelGeo = new THREE.ExtrudeGeometry(createSquircleShape(pW - 0.016, pH - 0.016, 0.276, 22), {
    depth: 0.010,
    bevelEnabled: true,
    bevelThickness: 0.004,
    bevelSize: 0.006,
    bevelSegments: 6,
    curveSegments: 56,
  });
  bezelGeo.center();
  const frontGlass = new THREE.Mesh(bezelGeo, darkGlassMat);
  frontGlass.position.z = 0.105; // front face ~0.114 (0.013 below rimLip!)
  frontGlass.renderOrder = 1;
  phoneGroup.add(frontGlass);

  const backGeo = new THREE.ExtrudeGeometry(createSquircleShape(pW - 0.04, pH - 0.04, 0.262, 18), {
    depth: 0.008,
    bevelEnabled: false,
    curveSegments: 48,
  });
  backGeo.center();
  const backGlass = new THREE.Mesh(backGeo, phoneBackMat);
  backGlass.position.z = -(pD / 2 + 0.048);
  phoneGroup.add(backGlass);

  const screenW = pW - 0.072;
  const screenH = pH - 0.072;
  const phoneScreenMat = createCrossfadeScreenMaterial(phoneTextures['hero-home'], phoneAlphaMask, 1.0);
  const phoneScreen = new THREE.Mesh(new THREE.PlaneGeometry(screenW, screenH), phoneScreenMat);
  phoneScreen.position.z = 0.126; // 0.012 clear above frontGlass!
  phoneScreen.renderOrder = 10;
  phoneGroup.add(phoneScreen);

  const phoneSheenMat = new THREE.MeshPhysicalMaterial({
    map: phoneSheenTex,
    alphaMap: phoneAlphaMask,
    transparent: true,
    opacity: 0.34,
    metalness: 0.0,
    roughness: 0.16,
    clearcoat: 1.0,
    clearcoatRoughness: 0.12,
    envMapIntensity: 1.15,
    depthWrite: false,
  });
  const phoneSheen = new THREE.Mesh(new THREE.PlaneGeometry(screenW, screenH), phoneSheenMat);
  phoneSheen.position.z = 0.138; // 0.012 clear above phoneScreen!
  phoneSheen.renderOrder = 12;
  phoneGroup.add(phoneSheen);

  const speakerSlit = new THREE.Mesh(
    new RoundedBoxGeometry(0.24, 0.009, 0.005, 2, 0.004),
    new THREE.MeshBasicMaterial({ color: 0x161920 })
  );
  speakerSlit.position.set(0, pH / 2 - 0.022, 0.132);
  speakerSlit.renderOrder = 11;
  phoneGroup.add(speakerSlit);

  [-1, 1].forEach((side) => {
    [1.24, -1.24].forEach((ay) => {
      const band = new THREE.Mesh(new THREE.BoxGeometry(0.013, 0.02, pD + 0.068), antennaMat);
      band.position.set(side * (pW / 2 + 0.027), ay, 0);
      phoneGroup.add(band);
    });
  });

  const addSideBtn = (side, y, h) => {
    const groove = new THREE.Mesh(new RoundedBoxGeometry(0.012, h + 0.026, 0.060, 3, 0.006), grooveDarkMat);
    groove.position.set(side * (pW / 2 + 0.028), y, 0);
    phoneGroup.add(groove);
    const btn = new THREE.Mesh(new RoundedBoxGeometry(0.026, h, 0.044, 5, 0.011), titaniumRimMat);
    btn.position.set(side * (pW / 2 + 0.033), y, 0);
    phoneGroup.add(btn);
  };
  addSideBtn(-1, 0.92, 0.15);
  addSideBtn(-1, 0.50, 0.30);
  addSideBtn(-1, 0.08, 0.30);
  addSideBtn(1, 0.48, 0.44);

  const botY = -pH / 2 - 0.031;
  const usbcOuter = new THREE.Mesh(new RoundedBoxGeometry(0.24, 0.018, 0.072, 4, 0.008), grooveDarkMat);
  usbcOuter.position.set(0, botY, 0);
  phoneGroup.add(usbcOuter);

  const usbcCavity = new THREE.Mesh(new RoundedBoxGeometry(0.20, 0.022, 0.048, 3, 0.007), new THREE.MeshBasicMaterial({ color: 0x111419 }));
  usbcCavity.position.set(0, botY - 0.001, 0);
  phoneGroup.add(usbcCavity);

  const usbcTongue = new THREE.Mesh(new RoundedBoxGeometry(0.14, 0.012, 0.014, 2, 0.004), titaniumRimMat);
  usbcTongue.position.set(0, botY - 0.001, 0);
  phoneGroup.add(usbcTongue);

  [-0.175, 0.175].forEach((sx) => {
    const screw = new THREE.Mesh(new THREE.CylinderGeometry(0.010, 0.010, 0.014, 12), grooveDarkMat);
    screw.position.set(sx, botY, 0);
    phoneGroup.add(screw);
  });

  const holeGeo = new THREE.CylinderGeometry(0.012, 0.012, 0.018, 12);
  const holeMat = new THREE.MeshBasicMaterial({ color: 0x181c23 });
  [-0.50, -0.44, -0.38, -0.32, 0.30, 0.36, 0.42, 0.48, 0.54].forEach((hx) => {
    const hole = new THREE.Mesh(holeGeo, holeMat);
    hole.position.set(hx, botY - 0.001, 0);
    phoneGroup.add(hole);
  });

  const phonePortMesh = new THREE.Mesh(new RoundedBoxGeometry(0.022, 0.21, 0.064, 3, 0.01), grooveDarkMat);
  phonePortMesh.position.set(-pW / 2 - 0.030, -0.56, 0);
  phoneGroup.add(phonePortMesh);
  const phonePortLocal = new THREE.Vector3(-pW / 2 - 0.038, -0.56, 0);

  const phoneShadowAmbient = new THREE.Mesh(
    new THREE.PlaneGeometry(3.8, 2.3),
    new THREE.MeshBasicMaterial({ map: ambientShadowTex, transparent: true, opacity: 0.62, depthWrite: false })
  );
  phoneShadowAmbient.rotation.x = -Math.PI / 2;
  scene.add(phoneShadowAmbient);

  const phoneShadowAO = new THREE.Mesh(
    new THREE.PlaneGeometry(2.15, 0.92),
    new THREE.MeshBasicMaterial({ map: contactAOTex, transparent: true, opacity: 0.54, depthWrite: false })
  );
  phoneShadowAO.rotation.x = -Math.PI / 2;
  scene.add(phoneShadowAO);

  // =========================================================================
  // 2. High-Precision CNC Silver Aluminum Laptop
  // =========================================================================
  const laptopGroup = new THREE.Group();
  scene.add(laptopGroup);

  const lW = 4.68;
  const lD = 3.08;
  const baseH = 0.118;

  laptopGroup.add(new THREE.Mesh(new RoundedBoxGeometry(lW, baseH, lD, 12, 0.044), aluminumMat));

  const footGeo = new THREE.CylinderGeometry(0.14, 0.15, 0.022, 24);
  [[-lW * 0.41, -lD * 0.39], [lW * 0.41, -lD * 0.39], [-lW * 0.41, lD * 0.39], [lW * 0.41, lD * 0.39]].forEach(([fx, fz]) => {
    const foot = new THREE.Mesh(footGeo, rubberFootMat);
    foot.position.set(fx, -baseH / 2 - 0.006, fz);
    laptopGroup.add(foot);
  });

  const deckWellFrame = new THREE.Mesh(
    new RoundedBoxGeometry(lW - 0.62, 0.015, 1.56, 4, 0.024),
    deckWellFrameMat
  );
  deckWellFrame.position.set(0, baseH / 2 - 0.0015, -0.34);
  laptopGroup.add(deckWellFrame);

  [-1, 1].forEach((side) => {
    const grille = new THREE.Mesh(
      new THREE.PlaneGeometry(0.18, 1.48),
      speakerGrilleMat
    );
    grille.rotation.x = -Math.PI / 2;
    grille.position.set(side * (lW / 2 - 0.19), baseH / 2 + 0.0015, -0.34);
    laptopGroup.add(grille);
  });

  const keyPositions = [];
  const wellInnerW = 3.84;
  const gap = 0.036;

  function addKeyRow(z, d, specs) {
    const sumUnits = specs.reduce((acc, s) => acc + s.u, 0);
    const availW = wellInnerW - gap * (specs.length - 1);
    const unit = availW / sumUnits;
    let curX = -wellInnerW / 2;
    specs.forEach((sp) => {
      const kw = sp.u * unit;
      keyPositions.push({
        x: curX + kw / 2,
        z,
        w: kw,
        d,
        label: sp.l || '',
        sub: sp.sub || '',
        isF: Boolean(sp.isF),
        isSym: Boolean(sp.isSym),
        isArrow: Boolean(sp.isArrow),
        align: sp.align || 'center',
      });
      curX += kw + gap;
    });
  }

  addKeyRow(-0.985, 0.125, [
    { u: 1.45, l: 'esc', align: 'left', isF: true },
    { u: 1, l: 'F1', isF: true }, { u: 1, l: 'F2', isF: true }, { u: 1, l: 'F3', isF: true },
    { u: 1, l: 'F4', isF: true }, { u: 1, l: 'F5', isF: true }, { u: 1, l: 'F6', isF: true },
    { u: 1, l: 'F7', isF: true }, { u: 1, l: 'F8', isF: true }, { u: 1, l: 'F9', isF: true },
    { u: 1, l: 'F10', isF: true }, { u: 1, l: 'F11', isF: true }, { u: 1, l: 'F12', isF: true },
    { u: 1, l: '○', isF: true },
  ]);
  addKeyRow(-0.775, 0.215, [
    { u: 1, l: '`', sub: '~' }, { u: 1, l: '1', sub: '!' }, { u: 1, l: '2', sub: '@' },
    { u: 1, l: '3', sub: '#' }, { u: 1, l: '4', sub: '$' }, { u: 1, l: '5', sub: '%' },
    { u: 1, l: '6', sub: '^' }, { u: 1, l: '7', sub: '&' }, { u: 1, l: '8', sub: '*' },
    { u: 1, l: '9', sub: '(' }, { u: 1, l: '0', sub: ')' }, { u: 1, l: '-', sub: '_' },
    { u: 1, l: '=', sub: '+' }, { u: 1.55, l: 'delete', align: 'right' },
  ]);
  addKeyRow(-0.515, 0.215, [
    { u: 1.55, l: 'tab', align: 'left' },
    { u: 1, l: 'Q' }, { u: 1, l: 'W' }, { u: 1, l: 'E' }, { u: 1, l: 'R' },
    { u: 1, l: 'T' }, { u: 1, l: 'Y' }, { u: 1, l: 'U' }, { u: 1, l: 'I' },
    { u: 1, l: 'O' }, { u: 1, l: 'P' }, { u: 1, l: '[', sub: '{' },
    { u: 1, l: ']', sub: '}' }, { u: 1, l: '\\', sub: '|' },
  ]);
  addKeyRow(-0.255, 0.215, [
    { u: 1.85, l: 'caps', align: 'left' },
    { u: 1, l: 'A' }, { u: 1, l: 'S' }, { u: 1, l: 'D' }, { u: 1, l: 'F' },
    { u: 1, l: 'G' }, { u: 1, l: 'H' }, { u: 1, l: 'J' }, { u: 1, l: 'K' },
    { u: 1, l: 'L' }, { u: 1, l: ';', sub: ':' }, { u: 1, l: "'", sub: '"' },
    { u: 1.85, l: 'return', align: 'right' },
  ]);
  addKeyRow(0.005, 0.215, [
    { u: 2.35, l: '⇧ shift', align: 'left' },
    { u: 1, l: 'Z' }, { u: 1, l: 'X' }, { u: 1, l: 'C' }, { u: 1, l: 'V' },
    { u: 1, l: 'B' }, { u: 1, l: 'N' }, { u: 1, l: 'M' }, { u: 1, l: ',', sub: '<' },
    { u: 1, l: '.', sub: '>' }, { u: 1, l: '/', sub: '?' },
    { u: 2.35, l: 'shift ⇧', align: 'right' },
  ]);
  addKeyRow(0.265, 0.215, [
    { u: 1, l: 'fn', isF: true }, { u: 1, l: '⌃', isSym: true },
    { u: 1, l: '⌥', isSym: true }, { u: 1.25, l: '⌘', isSym: true },
    { u: 5.15, l: '' }, { u: 1.25, l: '⌘', isSym: true },
    { u: 1, l: '⌥', isSym: true }, { u: 0.95, l: '◀', isArrow: true },
    { u: 0.95, l: '▲▼', isArrow: true, isF: true }, { u: 0.95, l: '▶', isArrow: true },
  ]);

  const keyUnitGeo = new RoundedBoxGeometry(1, 0.022, 1, 4, 0.065);
  const keyInst = new THREE.InstancedMesh(keyUnitGeo, keycapMat, keyPositions.length);
  const dummy = new THREE.Object3D();
  keyPositions.forEach((kp, idx) => {
    dummy.position.set(kp.x, baseH / 2 + 0.009, kp.z);
    dummy.scale.set(kp.w, 1, kp.d);
    dummy.updateMatrix();
    keyInst.setMatrixAt(idx, dummy.matrix);
  });
  keyInst.instanceMatrix.needsUpdate = true;
  laptopGroup.add(keyInst);

  const keyBounds = { minX: -wellInnerW / 2, maxX: wellInnerW / 2, minZ: -1.0475, maxZ: 0.3725 };
  const keyLegendsTex = createKeyboardLegendsTexture(keyPositions, keyBounds);
  const keyLegendsMat = new THREE.MeshBasicMaterial({ map: keyLegendsTex, transparent: true, depthWrite: false });
  const keyLegendsPlane = new THREE.Mesh(
    new THREE.PlaneGeometry(keyBounds.maxX - keyBounds.minX, keyBounds.maxZ - keyBounds.minZ),
    keyLegendsMat
  );
  keyLegendsPlane.rotation.x = -Math.PI / 2;
  keyLegendsPlane.position.set(0, baseH / 2 + 0.0225, (keyBounds.minZ + keyBounds.maxZ) / 2);
  laptopGroup.add(keyLegendsPlane);

  const padBevel = new THREE.Mesh(
    new RoundedBoxGeometry(1.62, 0.008, 0.98, 4, 0.026),
    padBevelMat
  );
  padBevel.position.set(0, baseH / 2 + 0.001, 0.92);
  laptopGroup.add(padBevel);

  const padMesh = new THREE.Mesh(
    new RoundedBoxGeometry(1.58, 0.009, 0.94, 4, 0.022),
    padMat
  );
  padMesh.position.set(0, baseH / 2 + 0.0025, 0.92);
  laptopGroup.add(padMesh);

  const scoopOuter = new THREE.Mesh(
    new RoundedBoxGeometry(0.86, 0.038, 0.070, 4, 0.018),
    scoopOuterMat
  );
  scoopOuter.position.set(0, baseH / 2 - 0.016, lD / 2 - 0.006);
  laptopGroup.add(scoopOuter);

  const scoopInner = new THREE.Mesh(new RoundedBoxGeometry(0.76, 0.020, 0.040, 3, 0.010), laptopGrooveMat);
  scoopInner.position.set(0, baseH / 2 - 0.010, lD / 2 + 0.012);
  laptopGroup.add(scoopInner);

  const laptopPortMesh = new THREE.Mesh(new RoundedBoxGeometry(0.024, 0.056, 0.22, 3, 0.01), laptopGrooveMat);
  laptopPortMesh.position.set(lW / 2 + 0.001, 0, 0.28);
  laptopGroup.add(laptopPortMesh);
  const laptopPortLocal = new THREE.Vector3(lW / 2 + 0.012, 0, 0.28);

  const hingeY = baseH / 2 + 0.012;
  const hingeZ = -lD / 2 + 0.048;
  const hingeBarrel = new THREE.Mesh(new THREE.CylinderGeometry(0.066, 0.066, lW * 0.76, 40), hingeMat);
  hingeBarrel.rotation.z = Math.PI / 2;
  hingeBarrel.position.set(0, hingeY, hingeZ);
  laptopGroup.add(hingeBarrel);

  const hingeSeam = new THREE.Mesh(
    new THREE.BoxGeometry(lW * 0.80, 0.010, 0.068),
    hingeSeamMat
  );
  hingeSeam.position.set(0, baseH / 2 + 0.004, hingeZ + 0.058);
  laptopGroup.add(hingeSeam);

  [-1, 1].forEach((side) => {
    const cap = new THREE.Mesh(new THREE.CylinderGeometry(0.069, 0.069, 0.042, 32), aluminumMat);
    cap.rotation.z = Math.PI / 2;
    cap.position.set(side * (lW * 0.385), hingeY, hingeZ);
    laptopGroup.add(cap);
  });

  const lidPivot = new THREE.Group();
  lidPivot.position.set(0, hingeY, hingeZ);
  laptopGroup.add(lidPivot);

  const lidH = 2.98;
  const lidD = 0.058;

  const lidBody = new THREE.Mesh(new RoundedBoxGeometry(lW - 0.02, lidH, lidD, 10, 0.036), aluminumMat);
  lidBody.position.set(0, lidH / 2 - 0.015, 0);
  lidPivot.add(lidBody);

  const lidLipOuter = createSquircleShape(lW - 0.04, lidH - 0.02, 0.14, 16);
  const lidLipHole = createSquircleShape(lW - 0.10, lidH - 0.08, 0.115, 16);
  lidLipOuter.holes.push(lidLipHole);
  const lidLipGeo = new THREE.ExtrudeGeometry(lidLipOuter, {
    depth: 0.008, bevelEnabled: true, bevelThickness: 0.003, bevelSize: 0.003, bevelSegments: 3, curveSegments: 36,
  });
  lidLipGeo.center();
  const lidLip = new THREE.Mesh(lidLipGeo, laptopRimMat);
  lidLip.position.set(0, lidH / 2 - 0.015, lidD / 2 + 0.018);
  lidLip.renderOrder = 2;
  lidPivot.add(lidLip);

  const lidGlass = new THREE.Mesh(new RoundedBoxGeometry(lW - 0.10, lidH - 0.08, 0.012, 4, 0.024), laptopGlassMat);
  lidGlass.position.set(0, lidH / 2 - 0.015, lidD / 2 + 0.008);
  lidGlass.renderOrder = 1;
  lidPivot.add(lidGlass);

  const laptopScreenW = lW - 0.24;
  const laptopScreenH = lidH - 0.24;
  const laptopScreenMat = createCrossfadeScreenMaterial(laptopTextures.connected, laptopAlphaMask, 1.0);
  const laptopScreen = new THREE.Mesh(new THREE.PlaneGeometry(laptopScreenW, laptopScreenH), laptopScreenMat);
  laptopScreen.position.set(0, lidH / 2 - 0.025, lidD / 2 + 0.028);
  laptopScreen.renderOrder = 10;
  lidPivot.add(laptopScreen);

  const laptopSheenMat = new THREE.MeshPhysicalMaterial({
    map: laptopSheenTex, alphaMap: laptopAlphaMask, transparent: true, opacity: 0.24,
    metalness: 0.0, roughness: 0.16, clearcoat: 1.0, clearcoatRoughness: 0.12,
    envMapIntensity: 1.12, depthWrite: false,
  });
  const laptopSheen = new THREE.Mesh(new THREE.PlaneGeometry(laptopScreenW, laptopScreenH), laptopSheenMat);
  laptopSheen.position.set(0, lidH / 2 - 0.025, lidD / 2 + 0.039);
  laptopSheen.renderOrder = 12;
  lidPivot.add(laptopSheen);

  const camOuter = new THREE.Mesh(new THREE.CircleGeometry(0.022, 24), camOuterMat);
  camOuter.position.set(0, lidH - 0.088, lidD / 2 + 0.032);
  camOuter.renderOrder = 13;
  lidPivot.add(camOuter);

  const camLens = new THREE.Mesh(new THREE.CircleGeometry(0.011, 20), camLensMat);
  camLens.position.set(0, lidH - 0.088, lidD / 2 + 0.035);
  camLens.renderOrder = 14;
  lidPivot.add(camLens);

  const laptopFadeMats = [
    { mat: aluminumMat, baseOpacity: 1, alwaysTransparent: false },
    { mat: rubberFootMat, baseOpacity: 1, alwaysTransparent: false },
    { mat: deckWellFrameMat, baseOpacity: 1, alwaysTransparent: false },
    { mat: speakerGrilleMat, baseOpacity: 1, alwaysTransparent: true },
    { mat: keycapMat, baseOpacity: 1, alwaysTransparent: false },
    { mat: keyLegendsMat, baseOpacity: 1, alwaysTransparent: true },
    { mat: padBevelMat, baseOpacity: 1, alwaysTransparent: false },
    { mat: padMat, baseOpacity: 1, alwaysTransparent: false },
    { mat: scoopOuterMat, baseOpacity: 1, alwaysTransparent: false },
    { mat: laptopGrooveMat, baseOpacity: 1, alwaysTransparent: false },
    { mat: hingeMat, baseOpacity: 1, alwaysTransparent: false },
    { mat: hingeSeamMat, baseOpacity: 0.72, alwaysTransparent: true },
    { mat: laptopRimMat, baseOpacity: 1, alwaysTransparent: false },
    { mat: laptopGlassMat, baseOpacity: 1, alwaysTransparent: false },
    { mat: laptopSheenMat, baseOpacity: 0.24, alwaysTransparent: true },
    { mat: camOuterMat, baseOpacity: 1, alwaysTransparent: false },
    { mat: camLensMat, baseOpacity: 1, alwaysTransparent: false },
  ];

  const laptopShadowAmbient = new THREE.Mesh(
    new THREE.PlaneGeometry(7.8, 5.2),
    new THREE.MeshBasicMaterial({ map: ambientShadowTex, transparent: true, opacity: 0.56, depthWrite: false })
  );
  laptopShadowAmbient.rotation.x = -Math.PI / 2;
  scene.add(laptopShadowAmbient);

  const laptopShadowAO = new THREE.Mesh(
    new THREE.PlaneGeometry(5.5, 3.6),
    new THREE.MeshBasicMaterial({ map: contactAOTex, transparent: true, opacity: 0.58, depthWrite: false })
  );
  laptopShadowAO.rotation.x = -Math.PI / 2;
  scene.add(laptopShadowAO);

  // =========================================================================
  // 3. Braided Magnetic Cable, Strain-Relief Collars & Dual-Lobe Clasp
  // =========================================================================
  const bridgeGroup = new THREE.Group();
  scene.add(bridgeGroup);

  function buildStrainReliefCollar(length = 0.095, rFront = 0.036, rBack = 0.027) {
    const g = new THREE.Group();
    const body = new THREE.Mesh(new THREE.CylinderGeometry(rBack, rFront, length, 24), strainReliefMat);
    body.rotation.z = Math.PI / 2;
    g.add(body);
    [-0.018, 0.014].forEach((ox) => {
      const ring = new THREE.Mesh(
        new THREE.TorusGeometry(lerp(rFront, rBack, 0.5) + 0.002, 0.004, 10, 24),
        claspGrooveMat
      );
      ring.rotation.y = Math.PI / 2;
      ring.position.x = ox;
      g.add(ring);
    });
    return g;
  }

  function buildClaspHalf(side) {
    const g = new THREE.Group();
    g.add(new THREE.Mesh(new RoundedBoxGeometry(0.28, 0.132, 0.232, 6, 0.036), claspRimMat));

    const collar = new THREE.Mesh(new RoundedBoxGeometry(0.062, 0.140, 0.240, 4, 0.018), claspTitaniumMat);
    collar.position.x = side * -0.048;
    g.add(collar);

    const boot = buildStrainReliefCollar(0.09, 0.038, 0.026);
    boot.position.x = side * -0.175;
    if (side === -1) boot.rotation.y = Math.PI;
    g.add(boot);

    const facePlate = new THREE.Mesh(
      new RoundedBoxGeometry(0.018, 0.096, 0.178, 3, 0.010),
      claspFaceMat
    );
    facePlate.position.x = side * 0.140;
    g.add(facePlate);

    [-0.052, 0, 0.052].forEach((pz) => {
      if (side === 1) {
        const pin = new THREE.Mesh(new THREE.CylinderGeometry(0.0115, 0.0115, 0.044, 18), goldPinMat);
        pin.rotation.z = Math.PI / 2;
        pin.position.set(0.158, 0, pz);
        g.add(pin);
      } else {
        const socket = new THREE.Mesh(new THREE.TorusGeometry(0.013, 0.004, 10, 18), goldPinMat);
        socket.rotation.y = Math.PI / 2;
        socket.position.set(-0.149, 0, pz);
        g.add(socket);
      }
    });

    if (side === 1) {
      const ledBezel = new THREE.Mesh(new RoundedBoxGeometry(0.080, 0.012, 0.030, 2, 0.006), claspGrooveMat);
      ledBezel.position.set(0.02, 0.066, 0);
      g.add(ledBezel);
      const led = new THREE.Mesh(new RoundedBoxGeometry(0.066, 0.014, 0.018, 3, 0.006), ledMat);
      led.position.set(0.02, 0.069, 0);
      g.add(led);
    }
    return g;
  }

  const leftHalf = buildClaspHalf(1);
  const rightHalf = buildClaspHalf(-1);
  bridgeGroup.add(leftHalf, rightHalf);

  const laptopBoot = buildStrainReliefCollar(0.088, 0.036, 0.025);
  const phoneBoot = buildStrainReliefCollar(0.088, 0.036, 0.025);
  phoneBoot.rotation.y = Math.PI;
  bridgeGroup.add(laptopBoot, phoneBoot);

  const pulseRingMat = new THREE.MeshBasicMaterial({
    color: 0x10b981, transparent: true, opacity: 0, side: THREE.DoubleSide, depthWrite: false,
  });
  const pulseRing = new THREE.Mesh(new THREE.RingGeometry(0.16, 0.168, 72), pulseRingMat);
  bridgeGroup.add(pulseRing);

  const pulseRingOuterMat = new THREE.MeshBasicMaterial({
    color: 0x10b981, transparent: true, opacity: 0, side: THREE.DoubleSide, depthWrite: false,
  });
  const pulseRingOuter = new THREE.Mesh(new THREE.RingGeometry(0.215, 0.221, 72), pulseRingOuterMat);
  bridgeGroup.add(pulseRingOuter);

  const claspFadeMats = [
    { mat: claspTitaniumMat, baseOpacity: 1, alwaysTransparent: false },
    { mat: claspRimMat, baseOpacity: 1, alwaysTransparent: false },
    { mat: claspGrooveMat, baseOpacity: 1, alwaysTransparent: false },
    { mat: claspFaceMat, baseOpacity: 1, alwaysTransparent: false },
    { mat: strainReliefMat, baseOpacity: 1, alwaysTransparent: false },
    { mat: goldPinMat, baseOpacity: 1, alwaysTransparent: false },
    { mat: ledMat, baseOpacity: 1, alwaysTransparent: false },
  ];
  const cableFadeMats = [
    { mat: braidedCableMat, baseOpacity: 1, alwaysTransparent: false },
  ];

  let leftCableMesh = null;
  let rightCableMesh = null;
  const cableRadius = 0.022;
  let lastCableKey = '';

  function updateCable(side, pStart, pEnd, retractT) {
    const t = clamp(1 - retractT, 0, 1);
    const activeEnd = new THREE.Vector3().lerpVectors(pStart, pEnd, t);
    const dist = pStart.distanceTo(activeEnd);
    const existing = side === 'left' ? leftCableMesh : rightCableMesh;

    if (dist < 0.015) {
      if (existing) existing.visible = false;
      return;
    }

    const dir = side === 'left' ? 1 : -1;
    const handle = Math.min(0.48, dist * 0.46);
    const sag = Math.min(0.04, dist * 0.03) * t;
    const c1 = new THREE.Vector3(pStart.x + dir * handle, pStart.y - sag * 0.25, pStart.z);
    const c2 = new THREE.Vector3(activeEnd.x - dir * handle, activeEnd.y - sag * 0.35, activeEnd.z);

    const curve = new THREE.CubicBezierCurve3(pStart, c1, c2, activeEnd);
    const geo = new THREE.TubeGeometry(curve, 32, cableRadius, 14, false);

    if (existing) {
      existing.geometry.dispose();
      existing.geometry = geo;
      existing.visible = true;
    } else {
      const m = new THREE.Mesh(geo, braidedCableMat);
      bridgeGroup.add(m);
      if (side === 'left') leftCableMesh = m;
      else rightCableMesh = m;
    }
  }

  // =========================================================================
  // Exact Dynamic Frustum Safe-Area Helpers (Zero hardcoded screen guesses!)
  // =========================================================================
  const halfFovTan = Math.tan(THREE.MathUtils.degToRad(FOV_DEG * 0.5));

  function getVisSizeAtZ(z = 0) {
    const dist = Math.max(0.5, camera.position.z - z);
    const visH = 2 * halfFovTan * dist;
    const visW = visH * (state.width / Math.max(1, state.height));
    return { visW, visH, dist };
  }

  function screenRectToWorld(rect, z = 0) {
    const { visW, visH } = getVisSizeAtZ(z);
    const vw = Math.max(1, state.width);
    const vh = Math.max(1, state.height);
    const cx = rect.left + rect.width * 0.5;
    const cy = rect.top + rect.height * 0.5;
    const x = ((cx / vw) * 2 - 1) * (visW * 0.5);
    const y = (-(cy / vh) * 2 + 1) * (visH * 0.5);
    const w = (rect.width / vw) * visW;
    const h = (rect.height / vh) * visH;
    return { x, y, w, h, visW, visH };
  }

  function defaultSafeRect(topPx, bottomPadPx, sidePadPx) {
    const vw = state.width;
    const vh = state.height;
    return {
      left: sidePadPx,
      top: topPx,
      width: Math.max(120, vw - sidePadPx * 2),
      height: Math.max(120, vh - topPx - bottomPadPx),
    };
  }

  // =========================================================================
  // Scene State & Resize-Safe Camera Choreography
  // =========================================================================
  const state = {
    mode: 'hero',
    heroRelayMorph: 0,
    relayEnterScrollPx: 0,
    relayProgress: 0,
    relayExitScrollPx: 0,
    relayExitProgress: 0,
    finaleEnterProgress: 1,
    finaleEnterScrollPx: 0,
    finaleProgress: 0,
    finaleExitScrollPx: 0,
    finaleExitProgress: 0,
    manualSnap: null,
    pointerX: 0,
    pointerY: 0,
    curPX: 0,
    curPY: 0,
    opacity: 1,
    phoneOpacity: 1,
    laptopOpacity: 0,
    bridgeOpacity: 0,
    cableOpacity: 0,
    time: 0,
    width: window.innerWidth,
    height: window.innerHeight,
    dirty: true,
    safeRects: {
      hero: null,
      relay: null,
      finale: null,
    },
    lastSolvedSafe: null,
  };

  let rafId = null;
  let lastTs = performance.now();

  function resize() {
    const w = container.clientWidth || window.innerWidth;
    const h = container.clientHeight || window.innerHeight;
    state.width = w;
    state.height = h;
    renderer.setPixelRatio(Math.min(window.devicePixelRatio || 1, 2));
    renderer.setSize(w, h, false);
    camera.aspect = w / Math.max(1, h);
    camera.updateProjectionMatrix();
    state.dirty = true;
  }

  resize();
  window.addEventListener('resize', resize, { passive: true });
  if (window.visualViewport) {
    window.visualViewport.addEventListener('resize', resize, { passive: true });
  }

  const reducedMotion = window.matchMedia('(prefers-reduced-motion: reduce)').matches;
  if (!reducedMotion) {
    window.addEventListener(
      'pointermove',
      (e) => {
        state.pointerX = (e.clientX / Math.max(1, window.innerWidth) - 0.5) * 2;
        state.pointerY = (e.clientY / Math.max(1, window.innerHeight) - 0.5) * 2;
      },
      { passive: true }
    );
  }

  const tmpVecA = new THREE.Vector3();
  const tmpVecB = new THREE.Vector3();
  const tmpClasp = new THREE.Vector3();

  function setPhoneShadows(x, y, z, scaleX, scaleY, opacityMul = 1) {
    phoneShadowAmbient.position.set(x, y, z);
    phoneShadowAmbient.scale.set(scaleX, scaleY, 1);
    phoneShadowAmbient.material.opacity = 0.58 * opacityMul;

    phoneShadowAO.position.set(x, y + 0.008, z);
    phoneShadowAO.scale.set(scaleX * 0.92, scaleY * 0.85, 1);
    phoneShadowAO.material.opacity = 0.52 * opacityMul;
  }

  function setLaptopShadows(x, y, z, scaleX, scaleY, opacityMul = 1) {
    laptopShadowAmbient.position.set(x, y, z);
    laptopShadowAmbient.scale.set(scaleX, scaleY, 1);
    laptopShadowAmbient.material.opacity = 0.54 * opacityMul;

    laptopShadowAO.position.set(x, y + 0.01, z - 0.04);
    laptopShadowAO.scale.set(scaleX, scaleY, 1);
    laptopShadowAO.material.opacity = 0.58 * opacityMul;
  }

  function applyStagePose(dt) {
    state.time += dt;
    const vw = state.width;
    const vh = state.height;
    const isNarrow = vw < 760;

    // Tiny subtle breath proportional to device scale so it never clips safe bands
    const breathRaw = reducedMotion ? 0 : Math.sin(state.time * 1.15);
    const breathRot = reducedMotion ? 0 : Math.sin(state.time * 0.72) * 0.011;

    state.curPX = lerp(state.curPX, state.pointerX, Math.min(1, dt * 4.5));
    state.curPY = lerp(state.curPY, state.pointerY, Math.min(1, dt * 4.5));
    const px = state.curPX;
    const py = state.curPY;

    phoneSheenTex.offset.set(px * 0.075, py * 0.045 + Math.sin(state.time * 0.45) * 0.015);
    laptopSheenTex.offset.set(px * 0.06, state.relayProgress * 0.14 - 0.05);

    // Keep camera straight on Z-axis at all times for exact screen↔world math
    camera.position.set(0, 0, CAM_Z);
    camera.lookAt(0, 0, 0);

    // Bounding sizes in local unscaled world units
    const PHONE_BOUND_W = 1.84; // includes bevel + side buttons
    const PHONE_BOUND_H = 3.56; // includes bevel + subtle pitch allowance
    const LAP_BOUND_W = 4.92;   // includes open lid bevel
    const LAP_BOUND_H = 3.45;   // base + angled open lid projected height

    if (state.mode === 'hero' || state.mode === 'hero-relay' || state.mode === 'relay') {
      const heroSr = state.safeRects.hero || defaultSafeRect(84, 34, isNarrow ? 20 : vw * 0.48);
      const relaySr = state.safeRects.relay || defaultSafeRect(Math.min(vh * 0.36, 290), 42, Math.max(14, vw * 0.03));
      const heroWorld = screenRectToWorld(heroSr, 0);
      const relayWorld = screenRectToWorld(relaySr, 0);

      // Pure Hero pose values
      const heroMaxScale = isNarrow ? 1.05 : (vw >= 2100 ? 1.78 : vw >= 1800 ? 1.62 : 1.50);
      const heroPScale = clamp(
        Math.min((heroWorld.w * 0.86) / PHONE_BOUND_W, (heroWorld.h * 0.86) / PHONE_BOUND_H),
        0.42,
        heroMaxScale
      );
      const heroBreath = breathRaw * 0.022 * heroPScale;
      const hPhX = heroWorld.x;
      const hPhY = heroWorld.y + heroBreath + 0.06 * heroPScale;
      const hPhZ = 0;
      const hRotX = -0.11 + py * 0.036;
      const hRotY = (isNarrow ? -0.22 : -0.34) + px * 0.065 + breathRot;
      const hRotZ = isNarrow ? 0.025 : 0.038;

      // Blend factor: 0 = pure Hero, 1 = pure Relay
      const morphT = state.mode === 'hero' ? 0 : (state.mode === 'relay' ? 1 : clamp(state.heroRelayMorph));
      const morphEase = smoothstep(0, 1, morphT);

      // Relay progress (always 0 while morphing in from Hero)
      const p = state.mode === 'relay'
        ? clamp(state.manualSnap !== null ? state.manualSnap : state.relayProgress)
        : 0;
      const lidOpenT = smoothstep(0.0, 0.24, p);
      const snapT = smoothstep(0.28, 0.42, p);
      const recoilWave =
        p > 0.28 && p < 0.56 ? Math.sin(((p - 0.28) / 0.28) * Math.PI) * Math.exp(-(p - 0.28) * 6.5) : 0;
      const handoffT = smoothstep(0.42, 0.72, p);
      const closeupT = smoothstep(0.68, 0.98, p);

      // Smooth upward world-unit shift when leaving Act 2 (rides with unpinning .relay-pin!)
      const exitShiftY = state.mode === 'relay' && state.relayExitScrollPx > 0
        ? state.relayExitScrollPx * (relayWorld.visH / Math.max(1, vh))
        : 0;
      // Keep entering laptop aligned below rising .relay-hud until Act 2 pins
      const lapEnterShiftY = state.mode === 'hero-relay' && state.relayEnterScrollPx > 0
        ? -state.relayEnterScrollPx * (relayWorld.visH / Math.max(1, vh))
        : 0;

      // Smooth GPU shader crossfade between screens (zero hard texture swaps!)
      const texHeroToConnMix = smoothstep(0.20, 0.78, morphT);
      const texConnToDetMix = smoothstep(0.20, 0.42, p);
      if (morphT < 0.999) {
        setPhoneScreenBlend('hero-home', 'connected', texHeroToConnMix, 1.0);
      } else {
        setPhoneScreenBlend('connected', 'detached', texConnToDetMix, 1.0);
      }
      setLaptopScreenBlend('connected', 'detached', texConnToDetMix, 1.0);

      // Exact pair scale so ENTIRE laptop + gap + phone fit safely at EVERY aspect ratio
      const pairGapLocal = isNarrow ? 1.05 : 1.72;
      const pairTotalW = LAP_BOUND_W + pairGapLocal + PHONE_BOUND_W;
      const pairMaxScale = vw >= 2100 ? 1.48 : vw >= 1800 ? 1.30 : 1.18;
      const pairScale = clamp(
        Math.min((relayWorld.w * 0.93) / pairTotalW, (relayWorld.h * 0.88) / Math.max(LAP_BOUND_H, PHONE_BOUND_H)),
        0.26,
        pairMaxScale
      );

      const pairCenterX = relayWorld.x;
      const pairLeftEdge = pairCenterX - (pairTotalW * pairScale) * 0.5;
      const lapConnX = pairLeftEdge + (LAP_BOUND_W * 0.5) * pairScale;
      const phConnX = pairLeftEdge + (LAP_BOUND_W + pairGapLocal + PHONE_BOUND_W * 0.5) * pairScale;

      const baselineWorldY = relayWorld.y - relayWorld.h * 0.38;
      const lapCenterYOffset = relayWorld.y - (LAP_BOUND_H * 0.5 - 0.18) * pairScale + 0.08 * pairScale;
      const lapBaseY = Math.max(baselineWorldY + 0.06 * pairScale, lapCenterYOffset);

      const soloMaxScale = vw >= 2100 ? 1.72 : vw >= 1800 ? 1.58 : 1.48;
      const soloWorldH = state.width >= 980 ? relayWorld.h * 0.95 : relayWorld.h * 0.90;
      const soloPhoneScale = clamp(
        Math.min((relayWorld.w * 0.78) / PHONE_BOUND_W, soloWorldH / PHONE_BOUND_H),
        0.42,
        soloMaxScale
      );

      // Laptop glides smoothly from offscreen left during Hero->Relay AND back off left on closeup
      const lapOffscreenX = -(relayWorld.visW * 0.5) - (LAP_BOUND_W * 0.75) * pairScale;
      const lapEnterPosT = smoothstep(0.08, 0.98, morphT);
      const lapEnterOp = clamp((morphT - 0.16) / 0.80, 0, 1);
      const lapCloseupFade = 1 - clamp((p - 0.62) / 0.36, 0, 1);
      const lapOpacity = lapEnterOp * lapCloseupFade;

      const lapTargetX = lerp(lapConnX, lapConnX - 0.55 * pairScale, handoffT)
        + lerp(0, lapOffscreenX - (lapConnX - 0.55 * pairScale), closeupT)
        - recoilWave * 0.14 * pairScale;
      const lapX = lerp(lapOffscreenX, lapTargetX, lapEnterPosT);
      const lapY = lapBaseY - lerp(0, 0.05 * pairScale, handoffT) + exitShiftY + lapEnterShiftY;
      const lapZ = lerp(0, -0.6, closeupT);
      const lapScale = pairScale * lerp(1.0, 0.90, handoffT);

      state.laptopOpacity = lapOpacity;
      const showLaptop = lapOpacity > 0.004;
      laptopGroup.visible = showLaptop;
      laptopShadowAmbient.visible = showLaptop;
      laptopShadowAO.visible = showLaptop;
      if (showLaptop) {
        laptopGroup.position.set(lapX, lapY, lapZ);
        laptopGroup.rotation.set(
          lerp(0.18, 0.12, handoffT),
          lerp(isNarrow ? 0.12 : 0.22, isNarrow ? 0.18 : 0.28, handoffT) - recoilWave * 0.045,
          lerp(0, -0.015, recoilWave)
        );
        laptopGroup.scale.setScalar(lapScale);
        lidPivot.rotation.x = lerp(0.18, -0.18, easeOutCubic(lidOpenT));
        applyMaterialListOpacity(laptopFadeMats, lapOpacity);
        laptopScreenMat.uniforms.uOpacity.value = lapOpacity;
        setLaptopShadows(
          lapX,
          lapY - (baseH * 0.5 + 0.025) * lapScale,
          lapZ + 0.05,
          lapScale * 0.96,
          lapScale * 0.92,
          lerp(1.0, 0.0, closeupT) * lapOpacity
        );
      }

      // Phone stays 100% continuous from Hero right-side -> Relay right-side -> Solo closeup -> Upward exit!
      const phPairY = lapBaseY + (PHONE_BOUND_H * 0.42) * pairScale;
      const phClampedY = Math.min(relayWorld.y + (relayWorld.h * 0.5) - (PHONE_BOUND_H * 0.52) * pairScale, phPairY);
      const phSoloY = relayWorld.y + 0.02 * soloPhoneScale;
      const rPhX = lerp(phConnX, relayWorld.x, Math.max(handoffT * 0.55, closeupT)) + recoilWave * 0.14 * pairScale;
      const rPhY = lerp(phClampedY, phSoloY, closeupT) + breathRaw * 0.012 * soloPhoneScale * (1 - closeupT * 0.7);
      const rPhZ = lerp(0.12, 0.34, closeupT);
      const rPhScale = lerp(pairScale * 1.06, soloPhoneScale, closeupT);
      const rRotX = lerp(-0.06, 0.0, closeupT) + py * 0.018 * (1 - closeupT * 0.6);
      const rRotY = lerp(isNarrow ? -0.12 : -0.20, 0.0, closeupT) + px * 0.03 * (1 - closeupT * 0.6) + recoilWave * 0.06;
      const rRotZ = lerp(0.018, 0.0, closeupT) - recoilWave * 0.03;

      const phX = lerp(hPhX, rPhX, morphEase);
      const phY = lerp(hPhY, rPhY, morphEase) + exitShiftY;
      const phZ = lerp(hPhZ, rPhZ, morphEase);
      const phScale = lerp(heroPScale, rPhScale, morphEase);

      state.phoneOpacity = 1;
      state.lastSolvedSafe = morphEase < 0.5 ? heroSr : relaySr;
      phoneGroup.visible = true;
      phoneShadowAmbient.visible = true;
      phoneShadowAO.visible = true;
      phoneGroup.position.set(phX, phY, phZ);
      phoneGroup.rotation.set(
        lerp(hRotX, rRotX, morphEase),
        lerp(hRotY, rRotY, morphEase),
        lerp(hRotZ, rRotZ, morphEase)
      );
      phoneGroup.scale.setScalar(phScale);

      setPhoneShadows(
        phX,
        phY - (PHONE_BOUND_H * 0.505) * phScale + lerp(0.04 * heroPScale, 0, morphEase),
        phZ - lerp(0.06, 0.04, morphEase),
        phScale * lerp(1.02, 0.96, morphEase),
        phScale * lerp(0.82, 0.72, morphEase),
        lerp(1.0 - breathRaw * 0.05, lerp(0.95, 0.92, closeupT), morphEase)
      );

      // Update braided cables & dual-lobe clasp smoothly between real projected 3D ports
      laptopGroup.updateMatrixWorld(true);
      phoneGroup.updateMatrixWorld(true);
      tmpVecA.copy(laptopPortLocal).applyMatrix4(laptopGroup.matrixWorld);
      tmpVecB.copy(phonePortLocal).applyMatrix4(phoneGroup.matrixWorld);

      tmpClasp.lerpVectors(tmpVecA, tmpVecB, 0.50);
      tmpClasp.z += 0.12;

      const splitEase = easeOutBack(snapT, 1.35);
      const bridgeEnterOp = clamp((morphT - 0.24) / 0.74, 0, 1);
      const bridgeExitOp = 1 - clamp((p - 0.36) / 0.46, 0, 1);
      const fadeClasp = bridgeEnterOp * bridgeExitOp;
      state.bridgeOpacity = fadeClasp;
      bridgeGroup.visible = fadeClasp > 0.003;

      const claspScale = clamp(pairScale * 1.12, 0.42, 1.18) * lerp(0.72, 1.0, fadeClasp);
      const splitGap = lerp(0.148 * claspScale, 0.46 * claspScale, splitEase);
      leftHalf.position.set(tmpClasp.x - splitGap, tmpClasp.y, tmpClasp.z);
      rightHalf.position.set(tmpClasp.x + splitGap, tmpClasp.y, tmpClasp.z);

      leftHalf.rotation.set(0, -0.06 * splitEase, 0.14 * splitEase);
      rightHalf.rotation.set(0, 0.06 * splitEase, -0.14 * splitEase);
      leftHalf.scale.setScalar(claspScale);
      rightHalf.scale.setScalar(claspScale);

      laptopBoot.position.copy(tmpVecA);
      laptopBoot.scale.setScalar(claspScale * 0.90);
      phoneBoot.position.copy(tmpVecB);
      phoneBoot.scale.setScalar(claspScale * 0.90);

      applyMaterialListOpacity(claspFadeMats, fadeClasp);

      const ledDetachMix = smoothstep(0.24, 0.38, p);
      const baseLedGlow = reducedMotion ? 1.8 : 1.45 + Math.sin(state.time * 3.4) * 0.45;
      ledMat.emissiveIntensity = baseLedGlow * (1 - ledDetachMix);
      ledMat.color.setHex(0x2a3531).lerp(new THREE.Color(0x10b981), 1 - ledDetachMix);

      const ringT = clamp((p - 0.26) / 0.20, 0, 1);
      pulseRing.position.copy(tmpClasp);
      pulseRingOuter.position.copy(tmpClasp);
      const ringAlpha = Math.sin(ringT * Math.PI) * fadeClasp;
      if (ringT > 0 && ringT < 1 && ringAlpha > 0.003) {
        pulseRing.visible = true;
        pulseRingOuter.visible = true;
        const rScale = lerp(0.65, 2.05, easeOutCubic(ringT)) * claspScale;
        pulseRing.scale.setScalar(rScale);
        pulseRingOuter.scale.setScalar(rScale * 1.14);
        pulseRingMat.opacity = ringAlpha * 0.36;
        pulseRingOuterMat.opacity = ringAlpha * 0.18;
      } else {
        pulseRing.visible = false;
        pulseRingOuter.visible = false;
        pulseRingMat.opacity = 0;
        pulseRingOuterMat.opacity = 0;
      }

      const cableRetract = smoothstep(0.30, 0.66, p);
      const cableAlpha = fadeClasp * (1 - clamp((cableRetract - 0.14) / 0.80, 0, 1));
      state.cableOpacity = cableAlpha;
      applyMaterialListOpacity(cableFadeMats, cableAlpha);

      const cableKey = `${tmpVecA.x.toFixed(2)},${tmpVecB.x.toFixed(2)},${cableRetract.toFixed(3)},${splitGap.toFixed(3)},${claspScale.toFixed(2)}`;
      if (cableKey !== lastCableKey && cableAlpha > 0.004) {
        lastCableKey = cableKey;
        const leftTarget = leftHalf.position.clone().add(new THREE.Vector3(-0.18 * claspScale, 0, 0));
        const rightTarget = rightHalf.position.clone().add(new THREE.Vector3(0.18 * claspScale, 0, 0));
        updateCable('left', tmpVecA, leftTarget, cableRetract);
        updateCable('right', tmpVecB, rightTarget, cableRetract);
      }
      if (leftCableMesh) leftCableMesh.visible = cableAlpha > 0.004 && cableRetract < 0.99;
      if (rightCableMesh) rightCableMesh.visible = cableAlpha > 0.004 && cableRetract < 0.99;
      return;
    }

    if (state.mode === 'finale') {
      const f = clamp(state.finaleProgress);
      const enterT = easeOutCubic(clamp(state.finaleEnterProgress));
      const riseT = easeOutCubic(smoothstep(0.0, 0.56, f));

      state.laptopOpacity = 0;
      state.bridgeOpacity = 0;
      state.cableOpacity = 0;
      state.phoneOpacity = 1;
      laptopGroup.visible = false;
      laptopShadowAmbient.visible = false;
      laptopShadowAO.visible = false;
      bridgeGroup.visible = false;
      phoneGroup.visible = true;
      phoneShadowAmbient.visible = true;
      phoneShadowAO.visible = true;

      // Smooth GPU shader crossfade synced to the landing GrassBag logo!
      const homeMix = smoothstep(0.56, 0.86, f);
      setPhoneScreenBlend('home-empty', 'home', homeMix, 1.0);

      const sr = state.safeRects.finale || defaultSafeRect(Math.min(vh * 0.25, 200), 28, Math.max(16, vw * 0.04));
      state.lastSolvedSafe = sr;
      const world = screenRectToWorld(sr, 0);

      const fTargetScale = clamp(
        Math.min((world.w * 0.72) / PHONE_BOUND_W, (world.h * 0.88) / PHONE_BOUND_H),
        0.42,
        1.28
      );
      const enterScaleMul = lerp(0.84, 0.86, enterT);
      const curScale = lerp(fTargetScale * enterScaleMul, fTargetScale, riseT);
      const startY = world.y - world.h * 0.14;
      const endY = world.y + 0.02 * fTargetScale;
      const basePosY = lerp(startY, endY, riseT);

      // Lock phone to .finale-pin document flow BOTH entering (from below) and exiting (upward)!
      // This guarantees 09:41 NEVER overlaps the rising .finale-hud heading!
      const enterShiftY = state.finaleEnterScrollPx > 0
        ? -state.finaleEnterScrollPx * (world.visH / Math.max(1, vh))
        : 0;
      const exitShiftY = state.finaleExitScrollPx > 0
        ? state.finaleExitScrollPx * (world.visH / Math.max(1, vh))
        : 0;

      phoneGroup.position.set(
        world.x,
        basePosY + breathRaw * 0.012 * curScale + enterShiftY + exitShiftY,
        lerp(-0.48, -0.35, enterT) + lerp(0.0, 0.35, riseT)
      );
      phoneGroup.rotation.set(
        lerp(0.20, 0.14, enterT) - lerp(0.0, 0.14, riseT) + py * 0.018,
        lerp(-0.14, -0.10, enterT) + lerp(0.0, 0.10, riseT) + px * 0.028,
        0
      );
      phoneGroup.scale.setScalar(curScale);

      setPhoneShadows(
        world.x,
        phoneGroup.position.y - (PHONE_BOUND_H * 0.505) * curScale,
        -0.04,
        curScale * 1.04,
        curScale * 0.78,
        lerp(0.22, 0.45, enterT) + lerp(0.0, 0.51, riseT)
      );
      return;
    }

    state.laptopOpacity = 0;
    state.bridgeOpacity = 0;
    state.cableOpacity = 0;
    state.phoneOpacity = 0;
    laptopGroup.visible = false;
    laptopShadowAmbient.visible = false;
    laptopShadowAO.visible = false;
    phoneGroup.visible = false;
    phoneShadowAmbient.visible = false;
    phoneShadowAO.visible = false;
    bridgeGroup.visible = false;
  }

  function renderFrame(now) {
    rafId = requestAnimationFrame(renderFrame);
    const dt = Math.min(0.05, (now - lastTs) / 1000);
    lastTs = now;
    if (state.opacity <= 0.002 || state.mode === 'hidden') return;
    applyStagePose(dt);
    renderer.render(scene, camera);
    state.dirty = false;
  }

  function projectBox(group, halfW, halfH, halfD = 0) {
    group.updateMatrixWorld(true);
    let minX = Infinity;
    let maxX = -Infinity;
    let minY = Infinity;
    let maxY = -Infinity;
    const v = new THREE.Vector3();
    for (const sx of [-1, 1]) {
      for (const sy of [-1, 1]) {
        for (const sz of [-1, 1]) {
          v.set(sx * halfW, sy * halfH, sz * halfD).applyMatrix4(group.matrixWorld).project(camera);
          const px = (v.x * 0.5 + 0.5) * state.width;
          const py = (-v.y * 0.5 + 0.5) * state.height;
          if (px < minX) minX = px;
          if (px > maxX) maxX = px;
          if (py < minY) minY = py;
          if (py > maxY) maxY = py;
        }
      }
    }
    return { left: minX, top: minY, right: maxX, bottom: maxY, width: maxX - minX, height: maxY - minY };
  }

  applyStagePose(0.016);
  renderer.render(scene, camera);
  rafId = requestAnimationFrame(renderFrame);

  return {
    supported: true,
    renderer,
    scene,
    camera,
    resize,
    setSafeRects(rects) {
      if (rects.hero) state.safeRects.hero = rects.hero;
      if (rects.relay) state.safeRects.relay = rects.relay;
      if (rects.finale) state.safeRects.finale = rects.finale;
      state.dirty = true;
    },
    setMode(mode) {
      if (state.mode !== mode) {
        state.mode = mode;
        state.dirty = true;
      }
    },
    setHeroRelayMorph(t, enterScrollPx = 0) {
      state.heroRelayMorph = clamp(t);
      state.relayEnterScrollPx = Math.max(0, enterScrollPx);
      state.dirty = true;
    },
    setRelayProgress(p) {
      state.relayProgress = clamp(p);
      state.dirty = true;
    },
    setRelayExit(progress, scrollPx = 0) {
      state.relayExitProgress = clamp(progress);
      state.relayExitScrollPx = Math.max(0, scrollPx);
      state.dirty = true;
    },
    setFinaleEnter(progress, enterScrollPx = 0) {
      state.finaleEnterProgress = clamp(progress);
      state.finaleEnterScrollPx = Math.max(0, enterScrollPx);
      state.dirty = true;
    },
    setFinaleProgress(p) {
      state.finaleProgress = clamp(p);
      state.dirty = true;
    },
    setFinaleExit(progress, scrollPx = 0) {
      state.finaleExitProgress = clamp(progress);
      state.finaleExitScrollPx = Math.max(0, scrollPx);
      state.dirty = true;
    },
    setManualSnap(val) {
      state.manualSnap = val === null ? null : clamp(val);
      state.dirty = true;
    },
    setOpacity(o) {
      state.opacity = clamp(o);
      renderer.domElement.style.opacity = String(state.opacity);
      renderer.domElement.style.visibility = state.opacity <= 0.002 ? 'hidden' : 'visible';
    },
    renderNow() {
      applyStagePose(0.016);
      renderer.render(scene, camera);
    },
    getPhoneScreenRect() {
      phoneGroup.updateMatrixWorld(true);
      const hw = screenW / 2;
      const hh = screenH / 2;
      const z = 0.126;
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
      // Matches exact CSS top: 43.8% inside screen-phone-home.webp (360×780)
      const localY = (0.5 - 0.438) * screenH;
      const pt = new THREE.Vector3(0, localY, 0.126).applyMatrix4(phoneGroup.matrixWorld).project(camera);
      const sr = this.getPhoneScreenRect();
      return {
        x: (pt.x * 0.5 + 0.5) * state.width,
        y: (-pt.y * 0.5 + 0.5) * state.height,
        // Exact slot icon width matching 104px inside 360px phone viewport
        slotPx: sr.width * (104 / 360),
      };
    },
    getBoundsReport() {
      const cableVis = Boolean((leftCableMesh && leftCableMesh.visible) || (rightCableMesh && rightCableMesh.visible));
      return {
        mode: state.mode,
        viewport: { width: state.width, height: state.height },
        safeRect: state.lastSolvedSafe,
        phoneVisible: phoneGroup.visible,
        phoneOpacity: Number(state.phoneOpacity.toFixed(3)),
        phoneTex: currentPhoneTexLabel,
        phoneTexMix: Number(currentPhoneTexMix.toFixed(3)),
        phoneRect: phoneGroup.visible ? projectBox(phoneGroup, pW * 0.5 + 0.04, pH * 0.5 + 0.04, pD * 0.5 + 0.05) : null,
        laptopVisible: laptopGroup.visible,
        laptopOpacity: Number(state.laptopOpacity.toFixed(3)),
        laptopTex: currentLaptopTexLabel,
        laptopRect: laptopGroup.visible ? projectBox(laptopGroup, lW * 0.5, lD * 0.55, 0.2) : null,
        bridgeVisible: bridgeGroup.visible,
        bridgeOpacity: Number(state.bridgeOpacity.toFixed(3)),
        cableVisible: cableVis,
        cableOpacity: Number(state.cableOpacity.toFixed(3)),
        claspPos: bridgeGroup.visible ? this.getClaspScreenPos() : null,
        homeIconPos: state.mode === 'finale' ? this.getPhoneHomeIconPos() : null,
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
      if (window.visualViewport) window.visualViewport.removeEventListener('resize', resize);
      renderer.dispose();
    },
  };
}
