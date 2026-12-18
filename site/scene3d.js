/**
 * GrassBag v11.1 — High-Precision 3D PBR Studio Stage (Three.js WebGL2)
 *
 * Precision hardware upgrades:
 *   1. Flagship Brushed Titanium Smartphone:
 *      - True mathematical continuous squircle contour (n=4.6, 128 smooth segments)
 *      - High-segment chamfered ExtrudeGeometry (curveSegments 64, bevelSegments 16)
 *      - Pure island-free, notch-free uniform concentric edge-to-edge full display
 *      - Flush antenna band inlays, sleek recessed side buttons, subtle etched top bezel
 *      - High-res 1170×2532 superellipse-clipped CanvasTexture w/ max anisotropy
 *   2. CNC Silver Aluminum Laptop:
 *      - High-segment unibody base + lid with bright polished aluminum edge lip
 *      - Detailed multi-width ANSI keyboard (F-row, Tab, Caps, Shift, Return, Spacebar,
 *        Arrow cluster) + flanking speaker grille strips
 *      - Micro-recessed glass trackpad w/ specular perimeter hairline
 *      - Seamless matte dark-anodized hinge barrel w/ end-cap collars
 *   3. Precision Magnetic Bridge & Dual-Lobe Anodized Clasp:
 *      - Machined bevel halves, gold pogo pins, subtle emerald micro-LED
 *      - Tangent-aligned CubicBezier braided cables + delicate dual hairline pulse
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

/**
 * True continuous-curvature rounded rectangle (squircle-corner hybrid)
 * with ultra-smooth sampling for zero polygonal faceting on titanium bevels.
 */
function createSquircleShape(width, height, cornerRadius, samplesPerCorner = 24) {
  const shape = new THREE.Shape();
  const hw = width / 2;
  const hh = height / 2;
  const r = Math.min(cornerRadius, hw * 0.96, hh * 0.96);
  const exp = 2.65; // smooth continuous curvature shoulder (between circle=2 and sharp box)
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

/**
 * Matching 2D canvas path for concentric screen corner masking.
 */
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

/**
 * Exact concentric squircle alphaMap generator so rectangular WebP screen
 * textures clip seamlessly inside the 3D ultra-narrow curved glass bezels.
 */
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

/**
 * Fine horizontal brushed anodized titanium/aluminum procedural maps.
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
  rCtx.fillStyle = '#3b3b3b';
  rCtx.fillRect(0, 0, size, size);

  let s = 2049 + seedOffset * 131;
  const rand = () => {
    s = (s * 16807) % 2147483647;
    return (s - 1) / 2147483646;
  };

  for (let y = 0; y < size; y += 1) {
    const band = (rand() - 0.5) * 28 * streakContrast;
    const bv = Math.round(clamp(128 + band, 82, 178));
    const rv = Math.round(clamp(54 + band * 0.6, 30, 88));
    bCtx.fillStyle = `rgb(${bv},${bv},${bv})`;
    bCtx.fillRect(0, y, size, 1);
    rCtx.fillStyle = `rgb(${rv},${rv},${rv})`;
    rCtx.fillRect(0, y, size, 1);
  }

  for (let i = 0; i < 820; i += 1) {
    const x = rand() * size;
    const y = rand() * size;
    const w = 36 + rand() * 210;
    const alpha = 0.032 + rand() * 0.05;
    const light = rand() > 0.46 ? 255 : 0;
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

/**
 * Subtle speaker-grille dot pattern canvas texture for laptop deck flanks.
 */
function createSpeakerGrilleTexture() {
  const w = 128;
  const h = 512;
  const c = document.createElement('canvas');
  c.width = w;
  c.height = h;
  const ctx = c.getContext('2d');
  ctx.clearRect(0, 0, w, h);
  ctx.fillStyle = 'rgba(42, 46, 54, 0.38)';
  for (let y = 12; y < h - 8; y += 9) {
    for (let x = 14; x < w - 10; x += 11) {
      ctx.beginPath();
      ctx.arc(x + ((y / 9) % 2 === 0 ? 0 : 4), y, 1.55, 0, Math.PI * 2);
      ctx.fill();
    }
  }
  const tex = new THREE.CanvasTexture(c);
  tex.colorSpace = THREE.SRGBColorSpace;
  return tex;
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
    size * 0.03,
    size / 2,
    size / 2,
    size * 0.49
  );
  grad.addColorStop(0, 'rgba(15, 20, 30, 0.32)');
  grad.addColorStop(0.24, 'rgba(15, 20, 30, 0.19)');
  grad.addColorStop(0.56, 'rgba(15, 20, 30, 0.06)');
  grad.addColorStop(1, 'rgba(15, 20, 30, 0)');
  ctx.fillStyle = grad;
  ctx.fillRect(0, 0, size, size);
  const tex = new THREE.CanvasTexture(c);
  tex.colorSpace = THREE.SRGBColorSpace;
  return tex;
}

/**
 * Luminous porcelain softbox studio PMREM environment.
 */
function createStudioEnvironment(renderer) {
  const pmrem = new THREE.PMREMGenerator(renderer);
  pmrem.compileEquirectangularShader();

  const envScene = new RoomEnvironment();
  const ceilingPanel = new THREE.Mesh(
    new THREE.PlaneGeometry(18, 12),
    new THREE.MeshBasicMaterial({ color: new THREE.Color(2.45, 2.5, 2.6), side: THREE.DoubleSide })
  );
  ceilingPanel.position.set(0, 6.2, 2);
  ceilingPanel.rotation.x = Math.PI / 2;
  envScene.add(ceilingPanel);

  // Soft warm-white key softbox
  const keyBox = new THREE.Mesh(
    new THREE.PlaneGeometry(9, 11),
    new THREE.MeshBasicMaterial({ color: new THREE.Color(3.35, 3.26, 3.15), side: THREE.DoubleSide })
  );
  keyBox.position.set(-7.2, 4.4, 7.6);
  keyBox.lookAt(0, 0, 0);
  envScene.add(keyBox);

  // Crisp cool-sky rim softbox
  const rimBox = new THREE.Mesh(
    new THREE.PlaneGeometry(7.5, 13.5),
    new THREE.MeshBasicMaterial({ color: new THREE.Color(2.2, 2.45, 2.85), side: THREE.DoubleSide })
  );
  rimBox.position.set(8.2, 3.2, -3.2);
  rimBox.lookAt(0, 0, 0);
  envScene.add(rimBox);

  // Side vertical sheen strip so brushed titanium edges sparkle cleanly
  const sideStrip = new THREE.Mesh(
    new THREE.PlaneGeometry(1.4, 13),
    new THREE.MeshBasicMaterial({ color: new THREE.Color(3.6, 3.65, 3.8), side: THREE.DoubleSide })
  );
  sideStrip.position.set(5.4, 0.8, 6.2);
  sideStrip.lookAt(0, 0, 0);
  envScene.add(sideStrip);

  const leftStrip = new THREE.Mesh(
    new THREE.PlaneGeometry(1.3, 12),
    new THREE.MeshBasicMaterial({ color: new THREE.Color(2.9, 2.95, 3.1), side: THREE.DoubleSide })
  );
  leftStrip.position.set(-5.8, 1.2, 5.8);
  leftStrip.lookAt(0, 0, 0);
  envScene.add(leftStrip);

  const floorBounce = new THREE.Mesh(
    new THREE.PlaneGeometry(24, 24),
    new THREE.MeshBasicMaterial({ color: new THREE.Color(1.48, 1.5, 1.55), side: THREE.DoubleSide })
  );
  floorBounce.position.set(0, -4.5, 0);
  floorBounce.rotation.x = -Math.PI / 2;
  envScene.add(floorBounce);

  const rt = pmrem.fromScene(envScene, 0.028);
  pmrem.dispose();
  return rt.texture;
}

/**
 * Create the complete high-precision Three.js studio stage.
 */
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
  const hemi = new THREE.HemisphereLight(0xfefefe, 0xdce2ec, 0.96);
  scene.add(hemi);

  const keyLight = new THREE.DirectionalLight(0xfffaf2, 1.62);
  keyLight.position.set(-5.6, 7.6, 8.8);
  scene.add(keyLight);

  const rimLight = new THREE.DirectionalLight(0xd9e8ff, 1.32);
  rimLight.position.set(7.8, 4.2, -3.2);
  scene.add(rimLight);

  const fillLight = new THREE.DirectionalLight(0xffffff, 0.7);
  fillLight.position.set(3.4, -1.6, 7.6);
  scene.add(fillLight);

  // Materials
  const titaniumMaps = createBrushedMetalMaps(1, 1.0);
  const aluminumMaps = createBrushedMetalMaps(2, 0.72);
  const contactShadowTex = createContactShadowTexture();
  const speakerGrilleTex = createSpeakerGrilleTexture();

  const titaniumMat = new THREE.MeshPhysicalMaterial({
    color: 0xd9dde4,
    metalness: 0.91,
    roughness: 0.22,
    bumpMap: titaniumMaps.bumpMap,
    bumpScale: 0.0024,
    roughnessMap: titaniumMaps.roughnessMap,
    clearcoat: 0.34,
    clearcoatRoughness: 0.14,
    envMapIntensity: 1.24,
  });

  const titaniumRimMat = new THREE.MeshPhysicalMaterial({
    color: 0xe9edf3,
    metalness: 0.96,
    roughness: 0.12,
    clearcoat: 0.45,
    clearcoatRoughness: 0.08,
    envMapIntensity: 1.42,
  });

  const antennaMat = new THREE.MeshStandardMaterial({
    color: 0xb6bcc6,
    metalness: 0.25,
    roughness: 0.55,
  });

  const phoneBackMat = new THREE.MeshPhysicalMaterial({
    color: 0xecedf2,
    metalness: 0.16,
    roughness: 0.32,
    clearcoat: 0.65,
    clearcoatRoughness: 0.14,
  });

  const aluminumMat = new THREE.MeshPhysicalMaterial({
    color: 0xdfe2e8,
    metalness: 0.84,
    roughness: 0.26,
    bumpMap: aluminumMaps.bumpMap,
    bumpScale: 0.0018,
    roughnessMap: aluminumMaps.roughnessMap,
    clearcoat: 0.18,
    clearcoatRoughness: 0.2,
    envMapIntensity: 1.16,
  });

  const darkGlassMat = new THREE.MeshPhysicalMaterial({
    color: 0x0b0d11,
    metalness: 0.08,
    roughness: 0.07,
    clearcoat: 1.0,
    clearcoatRoughness: 0.04,
    envMapIntensity: 1.08,
  });

  const keycapMat = new THREE.MeshStandardMaterial({
    color: 0x22252b,
    metalness: 0.14,
    roughness: 0.58,
  });

  const hingeMat = new THREE.MeshStandardMaterial({
    color: 0x23262d,
    metalness: 0.58,
    roughness: 0.36,
  });

  const goldPinMat = new THREE.MeshStandardMaterial({
    color: 0xe2be74,
    metalness: 0.96,
    roughness: 0.2,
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

  // High-resolution browser-rendered WebP screen textures (3× DPR phone, 2× DPR laptop)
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

  const phoneTextures = {
    connected: loadScreenTex('./assets/renders/screen-phone-connected.webp'),
    detached: loadScreenTex('./assets/renders/screen-phone-detached.webp'),
    'home-empty': loadScreenTex('./assets/renders/screen-phone-home-empty.webp'),
    home: loadScreenTex('./assets/renders/screen-phone-home.webp'),
  };

  const laptopTextures = {
    connected: loadScreenTex('./assets/renders/screen-laptop-workspace.webp'),
    detached: loadScreenTex('./assets/renders/screen-laptop-detached.webp'),
  };

  // Concentric squircle alphaMasks so WebP textures hug bezels cleanly
  const phoneAlphaMask = createSquircleAlphaMap(540, 1170, 82);
  const laptopAlphaMask = createSquircleAlphaMap(512, 320, 10);

  let currentPhoneMode = 'connected';
  let currentLaptopDetached = false;

  function refreshPhoneTexture(mode) {
    const target = phoneTextures[mode] ? mode : 'connected';
    if (target === currentPhoneMode) return;
    currentPhoneMode = target;
    phoneScreenMat.map = phoneTextures[target];
    phoneScreenMat.needsUpdate = true;
  }

  function refreshLaptopTexture(detached) {
    const d = Boolean(detached);
    if (d === currentLaptopDetached) return;
    currentLaptopDetached = d;
    laptopScreenMat.map = d ? laptopTextures.detached : laptopTextures.connected;
    laptopScreenMat.needsUpdate = true;
  }

  // =========================================================================
  // 1. High-Precision Brushed Titanium Smartphone (ZERO Island / Edge-to-Edge)
  // =========================================================================
  const phoneGroup = new THREE.Group();
  scene.add(phoneGroup);

  const pW = 1.62;
  const pH = 3.36;
  const pD = 0.128;

  // High-segment continuous squircle extruded body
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
  const phoneBody = new THREE.Mesh(phoneBodyGeo, titaniumMat);
  phoneGroup.add(phoneBody);

  // Ultra-narrow polished chamfer bezel lip
  const rimOuter = createSquircleShape(pW + 0.008, pH + 0.008, 0.289, 20);
  const rimHole = createSquircleShape(pW - 0.044, pH - 0.044, 0.264, 20);
  rimOuter.holes.push(rimHole);
  const rimLipGeo = new THREE.ExtrudeGeometry(rimOuter, {
    depth: 0.012,
    bevelEnabled: true,
    bevelThickness: 0.005,
    bevelSize: 0.004,
    bevelSegments: 4,
    curveSegments: 48,
  });
  rimLipGeo.center();
  const rimLip = new THREE.Mesh(rimLipGeo, titaniumRimMat);
  rimLip.position.z = pD / 2 + 0.036;
  phoneGroup.add(rimLip);

  // Concentric ultra-narrow dark glass bezel backing
  const bezelGeo = new THREE.ExtrudeGeometry(createSquircleShape(pW - 0.016, pH - 0.016, 0.276, 22), {
    depth: 0.010,
    bevelEnabled: true,
    bevelThickness: 0.008,
    bevelSize: 0.008,
    bevelSegments: 6,
    curveSegments: 56,
  });
  bezelGeo.center();
  const frontGlass = new THREE.Mesh(bezelGeo, darkGlassMat);
  frontGlass.position.z = pD / 2 + 0.034;
  phoneGroup.add(frontGlass);

  // Frosted pearl glass rear backplate
  const backGeo = new THREE.ExtrudeGeometry(createSquircleShape(pW - 0.04, pH - 0.04, 0.262, 18), {
    depth: 0.008,
    bevelEnabled: false,
    curveSegments: 48,
  });
  backGeo.center();
  const backGlass = new THREE.Mesh(backGeo, phoneBackMat);
  backGlass.position.z = -(pD / 2 + 0.036);
  phoneGroup.add(backGlass);

  // Pure edge-to-edge full-screen CanvasTexture (concentric corners, NO island / NO cutout!)
  const screenW = pW - 0.072;
  const screenH = pH - 0.072;
  const screenGeo = new THREE.PlaneGeometry(screenW, screenH);
  const phoneScreenMat = new THREE.MeshBasicMaterial({
    map: phoneTextures.connected,
    alphaMap: phoneAlphaMask,
    transparent: true,
    toneMapped: false,
  });
  const phoneScreen = new THREE.Mesh(screenGeo, phoneScreenMat);
  phoneScreen.position.z = pD / 2 + 0.049;
  phoneGroup.add(phoneScreen);

  // Whisper-thin recessed top earpiece hairline inside outer bezel edge (barely visible micro detail)
  const speakerSlit = new THREE.Mesh(
    new RoundedBoxGeometry(0.24, 0.009, 0.004, 2, 0.004),
    new THREE.MeshBasicMaterial({ color: 0x1a1e26 })
  );
  speakerSlit.position.set(0, pH / 2 - 0.02, pD / 2 + 0.049);
  phoneGroup.add(speakerSlit);

  // Precision antenna band inlays on titanium side rails
  [-1, 1].forEach((side) => {
    [1.24, -1.24].forEach((ay) => {
      const band = new THREE.Mesh(
        new THREE.BoxGeometry(0.012, 0.022, pD + 0.068),
        antennaMat
      );
      band.position.set(side * (pW / 2 + 0.027), ay, 0);
      phoneGroup.add(band);
    });
  });

  // Slim softly-chamfered side physical buttons
  const makeSideBtn = (h) => new RoundedBoxGeometry(0.026, h, 0.046, 5, 0.012);
  const actionBtn = new THREE.Mesh(makeSideBtn(0.155), titaniumRimMat);
  actionBtn.position.set(-pW / 2 - 0.032, 0.92, 0);
  phoneGroup.add(actionBtn);

  const volUp = new THREE.Mesh(makeSideBtn(0.31), titaniumRimMat);
  volUp.position.set(-pW / 2 - 0.032, 0.50, 0);
  phoneGroup.add(volUp);

  const volDown = new THREE.Mesh(makeSideBtn(0.31), titaniumRimMat);
  volDown.position.set(-pW / 2 - 0.032, 0.08, 0);
  phoneGroup.add(volDown);

  const powerBtn = new THREE.Mesh(makeSideBtn(0.45), titaniumRimMat);
  powerBtn.position.set(pW / 2 + 0.032, 0.48, 0);
  phoneGroup.add(powerBtn);

  // Subtle side magnetic receptor port on lower-left rail
  const phonePortMesh = new THREE.Mesh(
    new RoundedBoxGeometry(0.022, 0.21, 0.062, 3, 0.01),
    new THREE.MeshStandardMaterial({ color: 0x454b55, metalness: 0.85, roughness: 0.28 })
  );
  phonePortMesh.position.set(-pW / 2 - 0.03, -0.56, 0);
  phoneGroup.add(phonePortMesh);
  const phonePortLocal = new THREE.Vector3(-pW / 2 - 0.034, -0.56, 0);

  // Two-layer soft studio contact shadow beneath phone
  const phoneShadow = new THREE.Mesh(
    new THREE.PlaneGeometry(3.2, 1.85),
    new THREE.MeshBasicMaterial({
      map: contactShadowTex,
      transparent: true,
      opacity: 0.46,
      depthWrite: false,
    })
  );
  phoneShadow.rotation.x = -Math.PI / 2;
  scene.add(phoneShadow);

  // =========================================================================
  // 2. High-Precision CNC Silver Aluminum Laptop
  // =========================================================================
  const laptopGroup = new THREE.Group();
  scene.add(laptopGroup);

  const lW = 4.68;
  const lD = 3.08;
  const baseH = 0.118;

  // High-segment CNC unibody lower chassis
  const laptopBase = new THREE.Mesh(
    new RoundedBoxGeometry(lW, baseH, lD, 12, 0.044),
    aluminumMat
  );
  laptopGroup.add(laptopBase);

  // Crisp subtle polished top edge bevel accent around deck perimeter
  const deckWellFrame = new THREE.Mesh(
    new RoundedBoxGeometry(lW - 0.62, 0.014, 1.56, 4, 0.024),
    new THREE.MeshStandardMaterial({ color: 0xc2c7d0, metalness: 0.42, roughness: 0.56 })
  );
  deckWellFrame.position.set(0, baseH / 2 - 0.002, -0.34);
  laptopGroup.add(deckWellFrame);

  // Flanking precision micro-perforated speaker grilles
  [-1, 1].forEach((side) => {
    const grille = new THREE.Mesh(
      new THREE.PlaneGeometry(0.18, 1.48),
      new THREE.MeshBasicMaterial({ map: speakerGrilleTex, transparent: true })
    );
    grille.rotation.x = -Math.PI / 2;
    grille.position.set(side * (lW / 2 - 0.19), baseH / 2 + 0.001, -0.34);
    laptopGroup.add(grille);
  });

  // Detailed multi-width ANSI keycap layout (6 rows: F-row + 4 alpha rows + spacebar/arrow row)
  const keyPositions = [];
  const wellInnerW = 3.84;
  const gap = 0.036;

  function addKeyRow(z, d, widths) {
    const sumUnits = widths.reduce((acc, v) => acc + v, 0);
    const availW = wellInnerW - gap * (widths.length - 1);
    const unit = availW / sumUnits;
    let curX = -wellInnerW / 2;
    widths.forEach((uw) => {
      const kw = uw * unit;
      keyPositions.push({ x: curX + kw / 2, z, w: kw, d });
      curX += kw + gap;
    });
  }

  // Function row (14 crisp slim keys)
  addKeyRow(-0.985, 0.125, [1.45, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1]);
  // Number row (13 keys + wider Delete)
  addKeyRow(-0.775, 0.215, [1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1.55]);
  // QWERTY row (wider Tab)
  addKeyRow(-0.515, 0.215, [1.55, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1]);
  // Home row (Caps + Return)
  addKeyRow(-0.255, 0.215, [1.85, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1.85]);
  // Bottom alpha row (Left & Right Shift)
  addKeyRow(0.005, 0.215, [2.35, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 2.35]);
  // Modifier + Spacebar + inverted-T arrow block
  addKeyRow(0.265, 0.215, [1, 1, 1, 1.25, 5.15, 1.25, 1, 0.95, 0.95, 0.95]);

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

  // Micro-recessed glass trackpad w/ crisp hairline bevel perimeter
  const padBevel = new THREE.Mesh(
    new RoundedBoxGeometry(1.62, 0.008, 0.98, 4, 0.026),
    new THREE.MeshStandardMaterial({ color: 0xbcc1cb, metalness: 0.65, roughness: 0.3 })
  );
  padBevel.position.set(0, baseH / 2 + 0.001, 0.92);
  laptopGroup.add(padBevel);

  const padMesh = new THREE.Mesh(
    new RoundedBoxGeometry(1.58, 0.009, 0.94, 4, 0.022),
    new THREE.MeshPhysicalMaterial({
      color: 0xd3d7df,
      metalness: 0.42,
      roughness: 0.2,
      clearcoat: 0.72,
      clearcoatRoughness: 0.12,
    })
  );
  padMesh.position.set(0, baseH / 2 + 0.0025, 0.92);
  laptopGroup.add(padMesh);

  // Sculpted front thumb scoop cutout
  const scoopMesh = new THREE.Mesh(
    new RoundedBoxGeometry(0.84, 0.036, 0.065, 4, 0.018),
    new THREE.MeshStandardMaterial({ color: 0xaab0bb, metalness: 0.74, roughness: 0.34 })
  );
  scoopMesh.position.set(0, baseH / 2 - 0.016, lD / 2 - 0.008);
  laptopGroup.add(scoopMesh);

  // Right-side machined port cutout
  const laptopPortMesh = new THREE.Mesh(
    new RoundedBoxGeometry(0.022, 0.052, 0.22, 3, 0.01),
    new THREE.MeshStandardMaterial({ color: 0x454b55, metalness: 0.85, roughness: 0.28 })
  );
  laptopPortMesh.position.set(lW / 2 + 0.002, 0, 0.28);
  laptopGroup.add(laptopPortMesh);
  const laptopPortLocal = new THREE.Vector3(lW / 2 + 0.01, 0, 0.28);

  // Seamless matte dark-anodized cylindrical hinge barrel w/ metallic end-cap collars
  const hingeY = baseH / 2 + 0.012;
  const hingeZ = -lD / 2 + 0.048;
  const hingeBarrel = new THREE.Mesh(
    new THREE.CylinderGeometry(0.066, 0.066, lW * 0.76, 40),
    hingeMat
  );
  hingeBarrel.rotation.z = Math.PI / 2;
  hingeBarrel.position.set(0, hingeY, hingeZ);
  laptopGroup.add(hingeBarrel);

  [-1, 1].forEach((side) => {
    const cap = new THREE.Mesh(
      new THREE.CylinderGeometry(0.068, 0.068, 0.04, 32),
      aluminumMat
    );
    cap.rotation.z = Math.PI / 2;
    cap.position.set(side * (lW * 0.385), hingeY, hingeZ);
    laptopGroup.add(cap);
  });

  // Animated Lid Pivot seated flush on the hinge barrel (zero floating gap!)
  const lidPivot = new THREE.Group();
  lidPivot.position.set(0, hingeY, hingeZ);
  laptopGroup.add(lidPivot);

  const lidH = 2.98;
  const lidD = 0.058;

  // High-segment CNC aluminum rear lid shell
  const lidBody = new THREE.Mesh(
    new RoundedBoxGeometry(lW - 0.02, lidH, lidD, 10, 0.036),
    aluminumMat
  );
  lidBody.position.set(0, lidH / 2 - 0.015, 0);
  lidPivot.add(lidBody);

  // Crisp bright polished aluminum lip framing the dark display bezel
  const lidLipOuter = createSquircleShape(lW - 0.04, lidH - 0.02, 0.14, 16);
  const lidLipHole = createSquircleShape(lW - 0.10, lidH - 0.08, 0.115, 16);
  lidLipOuter.holes.push(lidLipHole);
  const lidLipGeo = new THREE.ExtrudeGeometry(lidLipOuter, {
    depth: 0.008,
    bevelEnabled: true,
    bevelThickness: 0.003,
    bevelSize: 0.003,
    bevelSegments: 3,
    curveSegments: 36,
  });
  lidLipGeo.center();
  const lidLip = new THREE.Mesh(lidLipGeo, titaniumRimMat);
  lidLip.position.set(0, lidH / 2 - 0.015, lidD / 2 + 0.002);
  lidPivot.add(lidLip);

  const lidGlass = new THREE.Mesh(
    new RoundedBoxGeometry(lW - 0.10, lidH - 0.08, 0.012, 4, 0.024),
    darkGlassMat
  );
  lidGlass.position.set(0, lidH / 2 - 0.015, lidD / 2 + 0.002);
  lidPivot.add(lidGlass);

  const laptopScreenMat = new THREE.MeshBasicMaterial({
    map: laptopTextures.connected,
    alphaMap: laptopAlphaMask,
    transparent: true,
    toneMapped: false,
  });
  const laptopScreen = new THREE.Mesh(new THREE.PlaneGeometry(lW - 0.24, lidH - 0.24), laptopScreenMat);
  laptopScreen.position.set(0, lidH / 2 - 0.025, lidD / 2 + 0.011);
  lidPivot.add(laptopScreen);

  // Tiny centered webcam pinhole dot
  const camDot = new THREE.Mesh(
    new THREE.CircleGeometry(0.018, 20),
    new THREE.MeshBasicMaterial({ color: 0x18202c })
  );
  camDot.position.set(0, lidH - 0.085, lidD / 2 + 0.012);
  lidPivot.add(camDot);

  // Multi-layer soft studio contact shadow beneath laptop
  const laptopShadow = new THREE.Mesh(
    new THREE.PlaneGeometry(7.1, 4.6),
    new THREE.MeshBasicMaterial({
      map: contactShadowTex,
      transparent: true,
      opacity: 0.44,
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
      new RoundedBoxGeometry(0.28, 0.135, 0.235, 6, 0.036),
      titaniumRimMat
    );
    g.add(housing);

    const collar = new THREE.Mesh(
      new RoundedBoxGeometry(0.056, 0.144, 0.244, 4, 0.02),
      new THREE.MeshStandardMaterial({ color: 0xc2c9d4, metalness: 0.92, roughness: 0.2 })
    );
    collar.position.x = side * -0.052;
    g.add(collar);

    const facePlate = new THREE.Mesh(
      new RoundedBoxGeometry(0.016, 0.098, 0.178, 3, 0.01),
      new THREE.MeshStandardMaterial({ color: 0x262a32, metalness: 0.35, roughness: 0.45 })
    );
    facePlate.position.x = side * 0.142;
    g.add(facePlate);

    [-0.048, 0, 0.048].forEach((pz) => {
      const pin = new THREE.Mesh(new THREE.CylinderGeometry(0.011, 0.011, 0.042, 16), goldPinMat);
      pin.rotation.z = Math.PI / 2;
      pin.position.set(side * 0.16, 0, pz);
      g.add(pin);
    });

    if (side === 1) {
      const led = new THREE.Mesh(new RoundedBoxGeometry(0.072, 0.014, 0.024, 3, 0.007), ledMat);
      led.position.set(0.03, 0.07, 0);
      g.add(led);
    }

    return g;
  }

  const leftHalf = buildClaspHalf(1);
  const rightHalf = buildClaspHalf(-1);
  bridgeGroup.add(leftHalf, rightHalf);

  const pulseRingMat = new THREE.MeshBasicMaterial({
    color: 0x10b981,
    transparent: true,
    opacity: 0,
    side: THREE.DoubleSide,
    depthWrite: false,
  });
  const pulseRing = new THREE.Mesh(new THREE.RingGeometry(0.18, 0.193, 72), pulseRingMat);
  bridgeGroup.add(pulseRing);

  const pulseRingOuterMat = new THREE.MeshBasicMaterial({
    color: 0x10b981,
    transparent: true,
    opacity: 0,
    side: THREE.DoubleSide,
    depthWrite: false,
  });
  const pulseRingOuter = new THREE.Mesh(new THREE.RingGeometry(0.24, 0.249, 72), pulseRingOuterMat);
  bridgeGroup.add(pulseRingOuter);

  let leftCableMesh = null;
  let rightCableMesh = null;
  const cableRadius = 0.021;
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
    const geo = new THREE.TubeGeometry(curve, 28, cableRadius, 14, false);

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
    mode: 'hero',
    relayProgress: 0,
    finaleProgress: 0,
    manualSnap: null,
    pointerX: 0,
    pointerY: 0,
    curPX: 0,
    curPY: 0,
    opacity: 1,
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
    const breath = reducedMotion ? 0 : Math.sin(state.time * 1.15) * 0.04;
    const breathRot = reducedMotion ? 0 : Math.sin(state.time * 0.72) * 0.014;

    state.curPX = lerp(state.curPX, state.pointerX, Math.min(1, dt * 4.5));
    state.curPY = lerp(state.curPY, state.pointerY, Math.min(1, dt * 4.5));

    const px = state.curPX;
    const py = state.curPY;

    if (state.mode === 'hero') {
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
        phoneShadow.material.opacity = 0.4;
      } else {
        camera.position.set(0.18, 0.28, 8.2);
        camera.lookAt(0.0, 0.0, 0);
        phoneGroup.position.set(1.72, -0.08 + breath, 0.42);
        phoneGroup.rotation.set(-0.09 + py * 0.032, -0.34 + px * 0.06 + breathRot, 0.042);
        phoneGroup.scale.setScalar(1.16);
        phoneShadow.position.set(1.76, -2.26, 0.1);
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

      const scaleBase = isMobile ? 0.52 : 0.88;

      const lapX = isMobile
        ? lerp(-1.12, -2.55, handoffT) - recoilWave * 0.16
        : lerp(-1.82, -3.95, handoffT) - lerp(0, 1.85, closeupT) - recoilWave * 0.22;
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

      laptopShadow.position.set(lapX, lapY - 0.14, lapZ + 0.12);
      laptopShadow.scale.set(
        scaleBase * lerp(1.0, 0.84, handoffT),
        scaleBase * lerp(1.0, 0.84, handoffT),
        1
      );
      laptopShadow.material.opacity = lerp(0.42, 0.10, closeupT);

      // Frame 6 full-phone framing: lift slightly and scale to ~0.94 so bottom never clips!
      const phStartX = isMobile ? 1.52 : 2.95;
      const phStartY = isMobile ? -1.48 : -0.92;
      const phStartZ = isMobile ? 0.12 : 0.24;
      const phMidX = isMobile ? 0.0 : 1.15;
      const phMidY = isMobile ? -1.45 : -0.92;
      const phMidZ = isMobile ? 0.82 : 1.12;

      let phX = lerp(phStartX, phMidX, handoffT);
      phX = lerp(phX, 0.0, closeupT) + recoilWave * 0.20;
      let phY = lerp(phStartY, phMidY, handoffT);
      phY = lerp(phY, isMobile ? -1.06 : -0.78, closeupT) + breath * 0.55 * (1 - closeupT * 0.7);
      let phZ = lerp(phStartZ, phMidZ, handoffT);
      phZ = lerp(phZ, isMobile ? 1.18 : 1.92, closeupT);

      phoneGroup.position.set(phX, phY, phZ);
      phoneGroup.rotation.set(
        lerp(-0.07, 0.0, closeupT) + py * 0.022 * (1 - closeupT * 0.6),
        lerp(-0.22, 0.0, closeupT) + px * 0.036 * (1 - closeupT * 0.6) + recoilWave * 0.08,
        lerp(0.025, 0.0, closeupT) - recoilWave * 0.04
      );
      phoneGroup.scale.setScalar(
        (isMobile ? 0.62 : 0.88) * lerp(1.0, isMobile ? 1.24 : 0.94, closeupT)
      );

      phoneShadow.position.set(phX, phY - 1.96 * phoneGroup.scale.y, phZ - 0.1);
      phoneShadow.scale.set(phoneGroup.scale.x * 1.08, 0.76, 1);
      phoneShadow.material.opacity = lerp(0.42, 0.28, closeupT);

      if (isMobile) {
        camera.position.set(0, lerp(0.85, 0.22, closeupT), lerp(10.8, 10.2, closeupT));
        camera.lookAt(0, lerp(-0.18, 0.0, closeupT), 0);
      } else {
        camera.position.set(
          lerp(0.18, 0.0, closeupT),
          lerp(0.92, 0.22, closeupT),
          lerp(11.6, 10.6, closeupT)
        );
        camera.lookAt(lerp(0.12, 0.0, closeupT), lerp(0.22, 0.30, closeupT), 0);
      }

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

      refreshPhoneTexture(f >= 0.72 ? 'home' : 'home-empty');

      // Start lower during card gathering so phone top never clips floating pills
      phoneGroup.position.set(
        0,
        lerp(isMobile ? -2.95 : -2.85, isMobile ? -1.08 : -0.92, riseT) + breath * 0.3,
        lerp(-0.85, isMobile ? 0.2 : 0.42, riseT)
      );
      phoneGroup.rotation.set(
        lerp(0.20, 0.0, riseT) + py * 0.02,
        lerp(-0.14, 0.0, riseT) + px * 0.032,
        0
      );
      phoneGroup.scale.setScalar(isMobile ? lerp(0.74, 0.88, riseT) : lerp(0.80, 0.94, riseT));

      phoneShadow.position.set(0, phoneGroup.position.y - 1.98 * phoneGroup.scale.y, 0);
      phoneShadow.scale.set(phoneGroup.scale.x * 1.12, 0.85, 1);
      phoneShadow.material.opacity = lerp(0.16, 0.42, riseT);

      camera.position.set(0, 0.26, isMobile ? 10.6 : 9.8);
      camera.lookAt(0, 0.34, 0);
      return;
    }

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
      phoneGroup.updateMatrixWorld(true);
      const hw = screenW / 2;
      const hh = screenH / 2;
      const z = pD / 2 + 0.05;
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
      // Matches rendered screen-phone-home.webp pedestal slot center (~43.8% from top)
      const localY = (0.5 - 0.438) * screenH;
      const pt = new THREE.Vector3(0, localY, pD / 2 + 0.05).applyMatrix4(phoneGroup.matrixWorld).project(camera);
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
