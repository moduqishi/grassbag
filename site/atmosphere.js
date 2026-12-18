/**
 * GrassBag Showcase — Real-Time Optical Silk & Caustic Light Canvas
 *
 * Pure WebGL2 GLSL ES 3.00 sculptural glass-fold shader inspired by GrassBag's
 * curved-edge liquid refraction engine. Adapts fluidly between warm museum
 * alabaster (light) and pure studio obsidian (dark), reacting with damped
 * inertia to scroll depth and pointer position.
 *
 * Zero external dependencies. Pauses rAF when hidden. Respects reduced motion.
 */
(function () {
  'use strict';

  const canvas = document.getElementById('atmosphereCanvas');
  if (!canvas) return;

  const reducedMotionQuery = window.matchMedia('(prefers-reduced-motion: reduce)');
  let reducedMotion = reducedMotionQuery.matches;

  const state = {
    renderer: 'css-fallback',
    targetTheme: document.documentElement.getAttribute('data-theme') === 'dark' ? 1 : 0,
    theme: document.documentElement.getAttribute('data-theme') === 'dark' ? 1 : 0,
    targetScroll: 0,
    scroll: 0,
    targetMouseX: 0.5,
    targetMouseY: 0.42,
    mouseX: 0.5,
    mouseY: 0.42,
    time: 0,
    lastFrame: 0,
    rafId: 0,
    running: false,
    width: 1,
    height: 1,
    frameCount: 0,
  };

  function readNormalizedScroll() {
    const maxScroll = Math.max(1, document.documentElement.scrollHeight - window.innerHeight);
    return Math.min(1, Math.max(0, window.scrollY / maxScroll));
  }

  let gl = null;
  try {
    gl = canvas.getContext('webgl2', {
      alpha: false,
      antialias: false,
      depth: false,
      stencil: false,
      powerPreference: 'high-performance',
      preserveDrawingBuffer: false,
    });
  } catch (_) {
    gl = null;
  }

  if (!gl) {
    canvas.dataset.fallback = 'true';
    window.__GB_ATMOSPHERE__ = {
      getState: () => ({ renderer: 'css-fallback', frameCount: 0 }),
      setTheme: (isDark) => {
        state.targetTheme = isDark ? 1 : 0;
        state.theme = state.targetTheme;
      },
    };
    return;
  }

  const VERT_SRC = `#version 300 es
    precision highp float;
    const vec2 POS[3] = vec2[3](
      vec2(-1.0, -1.0),
      vec2( 3.0, -1.0),
      vec2(-1.0,  3.0)
    );
    out vec2 vUv;
    void main() {
      vec2 p = POS[gl_VertexID];
      vUv = p * 0.5 + 0.5;
      gl_Position = vec4(p, 0.0, 1.0);
    }
  `;

  const FRAG_SRC = `#version 300 es
    precision highp float;
    in vec2 vUv;
    out vec4 outColor;

    uniform vec2 uResolution;
    uniform float uTime;
    uniform float uScroll;
    uniform vec2 uMouse;
    uniform float uTheme;

    // Smooth value noise for organic optical glass folding
    float hash(vec2 p) {
      return fract(sin(dot(p, vec2(127.1, 311.7))) * 43758.5453123);
    }

    float noise(vec2 p) {
      vec2 i = floor(p);
      vec2 f = fract(p);
      vec2 u = f * f * (3.0 - 2.0 * f);
      return mix(
        mix(hash(i + vec2(0.0, 0.0)), hash(i + vec2(1.0, 0.0)), u.x),
        mix(hash(i + vec2(0.0, 1.0)), hash(i + vec2(1.0, 1.0)), u.x),
        u.y
      );
    }

    // Domain-warped optical surface elevation
    float heightField(vec2 p, float t, vec2 m) {
      // Gentle sculptural sweep aligned with editorial diagonal
      vec2 q = p;
      q.x += 0.22 * sin(q.y * 1.65 + t * 0.16) + (m.x - 0.5) * 0.26;
      q.y += 0.18 * cos(q.x * 1.35 - t * 0.12) + (m.y - 0.5) * 0.18;

      float warp1 = noise(q * 1.25 + vec2(t * 0.07, -t * 0.05));
      float warp2 = noise(q * 2.15 + vec2(-t * 0.05, t * 0.06) + warp1 * 0.9);

      // Sculpted architectural lens ribs
      float ribA = sin(q.x * 2.35 + q.y * 1.45 + warp1 * 2.4 + t * 0.14);
      float ribB = cos(q.x * 1.6 - q.y * 2.6 + warp2 * 2.0 - t * 0.11);
      float caustic = pow(max(0.0, 0.5 + 0.5 * ribA), 2.4) * 0.58
                    + pow(max(0.0, 0.5 + 0.5 * ribB), 2.8) * 0.42;

      // Soft radial optical dome drifting subtly with pointer
      float dist = length((p - (m - 0.5) * 0.55) * vec2(0.82, 1.05));
      float dome = exp(-dist * dist * 1.55);

      return caustic * 0.72 + warp2 * 0.22 + dome * 0.34;
    }

    void main() {
      vec2 aspect = vec2(uResolution.x / max(1.0, uResolution.y), 1.0);
      vec2 uv = vUv;
      vec2 p = (uv - 0.5) * aspect;
      // Scroll gently sweeps the optical lens plane vertically & rotates phase
      p.y -= (uScroll - 0.2) * 0.75;
      p.x += sin(uScroll * 3.14159) * 0.18;

      float t = uTime * 0.85;
      float eps = 0.012;

      // Analytical surface normal via finite differences (3 samples only -> 40% faster)
      float h  = heightField(p, t, uMouse);
      float hx = heightField(p + vec2(eps, 0.0), t, uMouse);
      float hy = heightField(p + vec2(0.0, eps), t, uMouse);
      vec3 n = normalize(vec3((h - hx) * 7.8, (h - hy) * 7.8, 1.0));

      vec3 lightDir = normalize(vec3(-0.42 + (uMouse.x - 0.5) * 0.55, 0.58 - (uMouse.y - 0.5) * 0.45, 0.72));
      vec3 viewDir = vec3(0.0, 0.0, 1.0);
      vec3 halfVec = normalize(lightDir + viewDir);

      float ndl = max(dot(n, lightDir), 0.0);
      float spec = pow(max(dot(n, halfVec), 0.0), 22.0);
      float wideSpec = pow(max(dot(n, halfVec), 0.0), 4.0);
      float fresnel = pow(1.0 - max(dot(n, viewDir), 0.0), 2.3);

      // Subtle chromatic caustic separation derived from existing finite differences
      float dispEdge = clamp(((h - hx) + (h - hy)) * 9.5, -1.0, 1.0);

      // --- LIGHT PALETTE: Sculptural Alabaster + Glacial Mineral Silk ---
      vec3 lBase = vec3(0.953, 0.949, 0.933);      // #F3F2EE
      vec3 lMist = vec3(0.848, 0.896, 0.928);      // luminous mineral mist
      vec3 lGlacial = vec3(0.715, 0.824, 0.888);   // coastal bay glass fold
      vec3 lWarm = vec3(0.980, 0.972, 0.952);      // sunlit cotton highlight

      vec3 lightCol = mix(lBase, lWarm, smoothstep(0.0, 0.72, 1.0 - uv.y));
      lightCol = mix(lightCol, lMist, smoothstep(0.24, 0.80, h) * 0.88);
      lightCol = mix(lightCol, lGlacial, smoothstep(0.50, 0.98, h) * 0.72);
      // Pearlescent grazing glass ridge + whisper-subtle optical dispersion
      lightCol += vec3(0.060, 0.066, 0.072) * wideSpec;
      lightCol += vec3(0.095, 0.098, 0.104) * spec;
      lightCol += vec3(0.026, 0.008, -0.014) * dispEdge * fresnel * 1.5;
      lightCol = mix(lightCol, vec3(0.88, 0.90, 0.92), (1.0 - ndl) * 0.10);

      // Delicate edge framing
      float lVig = smoothstep(1.30, 0.22, length((uv - vec2(0.5, 0.45)) * vec2(0.98, 1.08)));
      lightCol = mix(vec3(0.928, 0.924, 0.908), lightCol, 0.70 + 0.30 * lVig);

      // --- DARK PALETTE: Pure Studio Obsidian + Sculpted Titanium Ribbons ---
      vec3 dBase = vec3(0.028, 0.030, 0.038);      // #07080A
      vec3 dTitanium = vec3(0.094, 0.108, 0.132);  // anodized brushed titanium
      vec3 dOcean = vec3(0.115, 0.228, 0.312);     // rich GrassBag #296E96 depth
      vec3 dRim = vec3(0.520, 0.760, 0.900);       // crisp coastal specular crest

      vec3 darkCol = dBase;
      darkCol = mix(darkCol, dTitanium, smoothstep(0.20, 0.84, h) * 0.96);
      darkCol = mix(darkCol, dOcean, smoothstep(0.46, 0.98, h) * 0.82);
      darkCol += dRim * spec * 0.50;
      darkCol += vec3(0.12, 0.18, 0.24) * wideSpec * 0.52;
      darkCol += vec3(0.11, 0.22, 0.30) * fresnel * 0.62;
      // Subtle cool-warm refraction micro-edge along crests
      darkCol += vec3(0.055, 0.028, -0.024) * dispEdge * fresnel * 1.15;

      float dVig = smoothstep(1.18, 0.16, length((uv - vec2(0.5, 0.40)) * vec2(0.95, 1.08)));
      darkCol *= (0.64 + 0.36 * dVig);

      vec3 col = mix(lightCol, darkCol, uTheme);

      // Ultra-fine film grain eliminates gradient banding on high-bit Retina screens
      float grain = (hash(gl_FragCoord.xy + fract(uTime) * 19.3) - 0.5);
      col += grain * mix(0.011, 0.016, uTheme);

      outColor = vec4(clamp(col, 0.0, 1.0), 1.0);
    }
  `;

  function compileShader(type, source) {
    const shader = gl.createShader(type);
    if (!shader) return null;
    gl.shaderSource(shader, source);
    gl.compileShader(shader);
    if (!gl.getShaderParameter(shader, gl.COMPILE_STATUS)) {
      gl.deleteShader(shader);
      return null;
    }
    return shader;
  }

  const vs = compileShader(gl.VERTEX_SHADER, VERT_SRC);
  const fs = compileShader(gl.FRAGMENT_SHADER, FRAG_SRC);
  const program = gl.createProgram();
  if (!vs || !fs || !program) {
    canvas.dataset.fallback = 'true';
    return;
  }
  gl.attachShader(program, vs);
  gl.attachShader(program, fs);
  gl.linkProgram(program);
  if (!gl.getProgramParameter(program, gl.LINK_STATUS)) {
    canvas.dataset.fallback = 'true';
    return;
  }

  const vao = gl.createVertexArray();
  gl.bindVertexArray(vao);
  gl.useProgram(program);

  const uResolution = gl.getUniformLocation(program, 'uResolution');
  const uTime = gl.getUniformLocation(program, 'uTime');
  const uScroll = gl.getUniformLocation(program, 'uScroll');
  const uMouse = gl.getUniformLocation(program, 'uMouse');
  const uTheme = gl.getUniformLocation(program, 'uTheme');

  state.renderer = 'webgl2';
  canvas.dataset.renderer = 'webgl2';

  function resize() {
    const scale = 0.65;
    const w = Math.max(240, Math.round(window.innerWidth * scale));
    const h = Math.max(240, Math.round(window.innerHeight * scale));
    if (w !== state.width || h !== state.height) {
      state.width = w;
      state.height = h;
      canvas.width = w;
      canvas.height = h;
      gl.viewport(0, 0, w, h);
    }
  }

  function renderFrame() {
    gl.useProgram(program);
    gl.bindVertexArray(vao);
    gl.uniform2f(uResolution, state.width, state.height);
    gl.uniform1f(uTime, state.time);
    gl.uniform1f(uScroll, state.scroll);
    gl.uniform2f(uMouse, state.mouseX, state.mouseY);
    gl.uniform1f(uTheme, state.theme);
    gl.drawArrays(gl.TRIANGLES, 0, 3);
    state.frameCount += 1;
  }

  function tick(now) {
    if (!state.running) return;
    if (!state.lastFrame) state.lastFrame = now;
    const dt = Math.min(0.05, (now - state.lastFrame) * 0.001);
    state.lastFrame = now;

    if (!reducedMotion) {
      state.time += dt;
    }

    state.targetScroll = readNormalizedScroll();
    const k = 1 - Math.exp(-dt * 5.2);
    const kt = 1 - Math.exp(-dt * 12.0);
    state.scroll += (state.targetScroll - state.scroll) * k;
    state.mouseX += (state.targetMouseX - state.mouseX) * k;
    state.mouseY += (state.targetMouseY - state.mouseY) * k;
    state.theme += (state.targetTheme - state.theme) * kt;

    renderFrame();

    if (reducedMotion) {
      const settled =
        Math.abs(state.theme - state.targetTheme) < 0.003 &&
        Math.abs(state.scroll - state.targetScroll) < 0.003;
      if (settled) {
        state.theme = state.targetTheme;
        state.scroll = state.targetScroll;
        renderFrame();
        state.running = false;
        state.rafId = 0;
        return;
      }
    }

    state.rafId = requestAnimationFrame(tick);
  }

  function ensureRunning() {
    if (document.hidden) return;
    if (!state.running) {
      state.running = true;
      state.lastFrame = 0;
      state.rafId = requestAnimationFrame(tick);
    }
  }

  function pause() {
    state.running = false;
    if (state.rafId) {
      cancelAnimationFrame(state.rafId);
      state.rafId = 0;
    }
  }

  // Event bindings (passive & lightweight)
  window.addEventListener('resize', () => {
    resize();
    if (!state.running) renderFrame();
  }, { passive: true });

  window.addEventListener('pointermove', (e) => {
    if (reducedMotion) return;
    const vw = Math.max(1, window.innerWidth);
    const vh = Math.max(1, window.innerHeight);
    state.targetMouseX = Math.min(1, Math.max(0, e.clientX / vw));
    state.targetMouseY = Math.min(1, Math.max(0, 1 - e.clientY / vh));
  }, { passive: true });

  window.addEventListener('scroll', () => {
    if (reducedMotion) {
      state.targetScroll = readNormalizedScroll();
      ensureRunning();
    }
  }, { passive: true });

  document.addEventListener('visibilitychange', () => {
    if (document.hidden) {
      pause();
    } else {
      ensureRunning();
    }
  });

  if (typeof reducedMotionQuery.addEventListener === 'function') {
    reducedMotionQuery.addEventListener('change', (e) => {
      reducedMotion = e.matches;
      if (reducedMotion) {
        state.theme = state.targetTheme;
        state.scroll = readNormalizedScroll();
        renderFrame();
        pause();
      } else {
        ensureRunning();
      }
    });
  }

  // Public hook for theme switching
  window.__GB_ATMOSPHERE__ = {
    getState: () => ({
      renderer: state.renderer,
      theme: state.theme,
      targetTheme: state.targetTheme,
      scroll: state.scroll,
      frameCount: state.frameCount,
      width: state.width,
      height: state.height,
    }),
    setTheme: (isDark) => {
      state.targetTheme = isDark ? 1 : 0;
      if (reducedMotion) {
        state.theme = state.targetTheme;
        renderFrame();
      } else {
        ensureRunning();
      }
    },
  };

  // Initial paint
  resize();
  state.scroll = state.targetScroll = readNormalizedScroll();
  renderFrame();
  if (!reducedMotion) {
    ensureRunning();
  }
})();
