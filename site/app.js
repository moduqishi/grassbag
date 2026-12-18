/* ==========================================================================
   GrassBag v3 — WebGL2 Optical Shader · Detail Loupe · 3D Scroll Choreography
   Zero external CDN · 60fps GPU-accelerated · Dual-resilient release sync
   ========================================================================== */

(function () {
  'use strict';

  const REPO_SLUG = 'moduqishi/grassbag';
  const MANIFEST_URL = './data/latest-release.json';
  const GITHUB_API_LATEST = `https://api.github.com/repos/${REPO_SLUG}/releases/latest`;
  const THEME_KEY = 'grassbag-site-theme';
  const prefersReducedMotion =
    window.matchMedia && window.matchMedia('(prefers-reduced-motion: reduce)').matches;

  const clamp = (v, min, max) => Math.min(max, Math.max(min, v));
  const lerp = (a, b, t) => a + (b - a) * t;
  const easeOutCubic = (t) => 1 - Math.pow(1 - clamp(t, 0, 1), 3);

  const state = {
    theme: document.documentElement.getAttribute('data-theme') || 'dark',
    manifest: null,
    detectedPlatform: detectVisitorPlatform(),
    smoothY: window.scrollY || 0,
    targetY: window.scrollY || 0,
    mouseX: 0.5,
    mouseY: 0.35,
    smoothMouseX: 0.5,
    smoothMouseY: 0.35,
    loupeControllers: [],
  };

  /* -------------------- 1. Theme & Real-UI Dark/Light Asset Sync -------------------- */
  function syncThemeScreenshots() {
    const isLight = state.theme === 'light';
    document.querySelectorAll('img[data-dark-src][data-light-src]').forEach((img) => {
      const nextSrc = isLight ? img.getAttribute('data-light-src') : img.getAttribute('data-dark-src');
      if (nextSrc && img.getAttribute('src') !== nextSrc) {
        img.setAttribute('src', nextSrc);
      }
    });
    state.loupeControllers.forEach((ctrl) => ctrl.refreshSource());
  }

  function applyTheme(nextTheme, persist) {
    const theme = nextTheme === 'light' ? 'light' : 'dark';
    state.theme = theme;
    document.documentElement.setAttribute('data-theme', theme);
    const meta = document.getElementById('meta-theme-color');
    if (meta) meta.setAttribute('content', theme === 'light' ? '#F6F8FC' : '#030508');
    syncThemeScreenshots();
    if (persist) {
      try {
        window.localStorage.setItem(THEME_KEY, theme);
      } catch (_) {}
    }
  }

  function initTheme() {
    syncThemeScreenshots();
    const btn = document.getElementById('theme-toggle');
    if (btn) {
      btn.addEventListener('click', () => {
        const next = state.theme === 'dark' ? 'light' : 'dark';
        applyTheme(next, true);
        showToast(next === 'dark' ? '已切换至黑曜石暗色光学外观' : '已切换至晨雾画廊浅色外观');
      });
    }
    if (window.matchMedia) {
      const mq = window.matchMedia('(prefers-color-scheme: light)');
      if (typeof mq.addEventListener === 'function') {
        mq.addEventListener('change', (e) => {
          try {
            if (!window.localStorage.getItem(THEME_KEY)) {
              applyTheme(e.matches ? 'light' : 'dark', false);
            }
          } catch (_) {}
        });
      }
    }
  }

  /* -------------------- 2. Toast -------------------- */
  let toastTimer = null;
  function showToast(msg) {
    const el = document.getElementById('site-toast');
    if (!el) return;
    el.textContent = msg;
    el.setAttribute('aria-hidden', 'false');
    el.classList.add('is-visible');
    window.clearTimeout(toastTimer);
    toastTimer = window.setTimeout(() => {
      el.classList.remove('is-visible');
      el.setAttribute('aria-hidden', 'true');
    }, 2200);
  }

  /* -------------------- 3. Real-Time WebGL2 GLSL Optical Liquid Caustics -------------------- */
  function initWebGLLiquidStage() {
    const canvas = document.getElementById('webgl-liquid-stage');
    window.__gbWebGLActive = false;
    if (!canvas) return;

    const gl = canvas.getContext('webgl2', {
      alpha: false,
      antialias: false,
      powerPreference: 'high-performance',
    });

    if (!gl) {
      return;
    }

    const vsSource = `#version 300 es
      in vec2 a_pos;
      out vec2 v_uv;
      void main() {
        v_uv = a_pos * 0.5 + 0.5;
        gl_Position = vec4(a_pos, 0.0, 1.0);
      }
    `;

    const fsSource = `#version 300 es
      precision highp float;
      in vec2 v_uv;
      out vec4 outColor;

      uniform vec2 u_res;
      uniform float u_time;
      uniform vec2 u_mouse;
      uniform float u_scroll;
      uniform float u_theme;

      float hash(vec2 p) {
        p = fract(p * vec2(123.34, 456.21));
        p += dot(p, p + 45.32);
        return fract(p.x * p.y);
      }

      float noise(vec2 p) {
        vec2 i = floor(p);
        vec2 f = fract(p);
        vec2 u = f * f * (3.0 - 2.0 * f);
        return mix(
          mix(hash(i), hash(i + vec2(1.0, 0.0)), u.x),
          mix(hash(i + vec2(0.0, 1.0)), hash(i + vec2(1.0, 1.0)), u.x),
          u.y
        );
      }

      float fbm(vec2 p) {
        float v = 0.0;
        float a = 0.5;
        mat2 m = mat2(0.8, 0.6, -0.6, 0.8);
        for (int i = 0; i < 4; i++) {
          v += a * noise(p);
          p = m * p * 2.02 + vec2(0.31, -0.19);
          a *= 0.5;
        }
        return v;
      }

      void main() {
        vec2 aspect = vec2(u_res.x / max(u_res.y, 1.0), 1.0);
        vec2 p = (v_uv - 0.5) * aspect;
        vec2 mouseP = (u_mouse - 0.5) * aspect;

        float t = u_time * 0.16;
        float scrollShift = u_scroll * 0.32;

        // Subtle curved optical refraction pull near cursor
        vec2 toMouse = p - mouseP;
        float mDist = length(toMouse);
        vec2 ripple = toMouse * exp(-mDist * 3.2) * 0.18;

        vec2 q = p * 1.45 + vec2(0.0, scrollShift) - ripple;
        float n1 = fbm(q + vec2(t * 0.7, -t * 0.4));
        float n2 = fbm(q + 1.6 * vec2(n1, -n1 * 0.8) + vec2(-t * 0.5, t * 0.6));

        // Razor-refined liquid optical caustic filaments
        float caustic = pow(clamp(1.0 - abs(n2 * 2.0 - 1.0), 0.0, 1.0), 5.0);
        float ribbon = smoothstep(0.32, 0.78, n2) * smoothstep(0.95, 0.35, length(p * vec2(0.75, 1.05)));
        float cursorHalo = exp(-mDist * 2.4) * 0.24;

        // Dark Obsidian Optical Palette
        vec3 darkBase = vec3(0.012, 0.020, 0.032);
        vec3 darkDeep = vec3(0.035, 0.068, 0.118);
        vec3 darkIce  = vec3(0.30, 0.62, 0.94);
        vec3 darkSpec = vec3(0.74, 0.88, 1.0);

        vec3 colDark = mix(darkBase, darkDeep, ribbon * 0.92);
        colDark += darkIce * (caustic * 0.24 + cursorHalo * 0.55);
        colDark += darkSpec * pow(caustic, 2.2) * 0.18;

        // Light Crystal Porcelain Palette
        vec3 lightBase = vec3(0.965, 0.974, 0.990);
        vec3 lightTint = vec3(0.86, 0.92, 0.985);
        vec3 lightIce  = vec3(0.45, 0.72, 0.96);

        vec3 colLight = mix(lightBase, lightTint, ribbon * 0.62);
        colLight = mix(colLight, lightIce, clamp(caustic * 0.12 + cursorHalo * 0.14, 0.0, 0.24));

        vec3 finalCol = mix(colDark, colLight, u_theme);
        outColor = vec4(finalCol, 1.0);
      }
    `;

    function compile(type, src) {
      const sh = gl.createShader(type);
      gl.shaderSource(sh, src);
      gl.compileShader(sh);
      if (!gl.getShaderParameter(sh, gl.COMPILE_STATUS)) {
        gl.deleteShader(sh);
        return null;
      }
      return sh;
    }

    const vs = compile(gl.VERTEX_SHADER, vsSource);
    const fs = compile(gl.FRAGMENT_SHADER, fsSource);
    if (!vs || !fs) return;

    const prog = gl.createProgram();
    gl.attachShader(prog, vs);
    gl.attachShader(prog, fs);
    gl.linkProgram(prog);
    if (!gl.getProgramParameter(prog, gl.LINK_STATUS)) return;

    const vao = gl.createVertexArray();
    gl.bindVertexArray(vao);
    const buf = gl.createBuffer();
    gl.bindBuffer(gl.ARRAY_BUFFER, buf);
    gl.bufferData(gl.ARRAY_BUFFER, new Float32Array([-1, -1, 1, -1, -1, 1, 1, 1]), gl.STATIC_DRAW);
    const locPos = gl.getAttribLocation(prog, 'a_pos');
    gl.enableVertexAttribArray(locPos);
    gl.vertexAttribPointer(locPos, 2, gl.FLOAT, false, 0, 0);

    const uRes = gl.getUniformLocation(prog, 'u_res');
    const uTime = gl.getUniformLocation(prog, 'u_time');
    const uMouse = gl.getUniformLocation(prog, 'u_mouse');
    const uScroll = gl.getUniformLocation(prog, 'u_scroll');
    const uTheme = gl.getUniformLocation(prog, 'u_theme');

    let themeBlend = state.theme === 'light' ? 1 : 0;

    function resize() {
      const scale = Math.min(window.devicePixelRatio || 1, 1.25) * 0.65;
      const w = Math.max(320, Math.floor(window.innerWidth * scale));
      const h = Math.max(320, Math.floor(window.innerHeight * scale));
      if (canvas.width !== w || canvas.height !== h) {
        canvas.width = w;
        canvas.height = h;
        gl.viewport(0, 0, w, h);
      }
    }

    resize();
    window.addEventListener('resize', resize, { passive: true });
    window.__gbWebGLActive = true;

    function render(now) {
      if (!document.hidden) {
        const targetTheme = state.theme === 'light' ? 1 : 0;
        themeBlend += (targetTheme - themeBlend) * 0.14;
        state.smoothMouseX += (state.mouseX - state.smoothMouseX) * 0.08;
        state.smoothMouseY += (state.mouseY - state.smoothMouseY) * 0.08;

        const maxScroll = Math.max(1, document.documentElement.scrollHeight - window.innerHeight);
        const scrollNorm = state.smoothY / maxScroll;

        gl.useProgram(prog);
        gl.bindVertexArray(vao);
        gl.uniform2f(uRes, canvas.width, canvas.height);
        gl.uniform1f(uTime, prefersReducedMotion ? 1.8 : now * 0.001 + 1.8);
        gl.uniform2f(uMouse, state.smoothMouseX, 1.0 - state.smoothMouseY);
        gl.uniform1f(uScroll, scrollNorm);
        gl.uniform1f(uTheme, themeBlend);
        gl.drawArrays(gl.TRIANGLE_STRIP, 0, 4);
      }
      window.requestAnimationFrame(render);
    }

    window.requestAnimationFrame(render);
  }

  /* -------------------- 4. Interactive 2.25x Real-Pixel Optical Detail Loupe -------------------- */
  function attachDetailLoupe(surfaceId, loupeId, initX, initY) {
    const surface = document.getElementById(surfaceId);
    const loupe = document.getElementById(loupeId);
    if (!surface || !loupe) return null;

    const img = surface.querySelector('img');
    const zoomBg = loupe.querySelector('.loupe-zoom-img');
    const zoom = Number(surface.getAttribute('data-loupe-zoom')) || 2.2;
    if (!img || !zoomBg) return null;

    let pctX = initX;
    let pctY = initY;

    function updatePosition(nx, ny) {
      pctX = clamp(nx, 8, 92);
      pctY = clamp(ny, 8, 92);
      const rect = surface.getBoundingClientRect();
      const lw = loupe.offsetWidth || 164;
      const lh = loupe.offsetHeight || 164;
      const px = (pctX / 100) * rect.width;
      const py = (pctY / 100) * rect.height;

      loupe.style.setProperty('--lx', `${pctX.toFixed(2)}%`);
      loupe.style.setProperty('--ly', `${pctY.toFixed(2)}%`);
      zoomBg.style.backgroundSize = `${(rect.width * zoom).toFixed(1)}px ${(rect.height * zoom).toFixed(1)}px`;
      zoomBg.style.backgroundPosition = `${(lw / 2 - px * zoom).toFixed(1)}px ${(lh / 2 - py * zoom).toFixed(1)}px`;
    }

    function refreshSource() {
      const src = img.getAttribute('src') || '';
      zoomBg.style.backgroundImage = `url("${src}")`;
      updatePosition(pctX, pctY);
    }

    function onPointer(e) {
      const rect = surface.getBoundingClientRect();
      if (rect.width <= 0 || rect.height <= 0) return;
      const nx = ((e.clientX - rect.left) / rect.width) * 100;
      const ny = ((e.clientY - rect.top) / rect.height) * 100;
      updatePosition(nx, ny);
    }

    surface.addEventListener('pointermove', onPointer);
    surface.addEventListener('pointerdown', onPointer);
    window.addEventListener('resize', () => updatePosition(pctX, pctY), { passive: true });
    img.addEventListener('load', refreshSource);
    refreshSource();

    const ctrl = { refreshSource, updatePosition };
    state.loupeControllers.push(ctrl);
    return ctrl;
  }

  function initLoupes() {
    const opticsCtrl = attachDetailLoupe('optics-loupe-surface', 'optics-loupe', 32, 86);
    attachDetailLoupe('diff-loupe-surface', 'diff-loupe', 42, 62);

    const tabs = Array.from(document.querySelectorAll('.loupe-tab'));
    const opticsImg = document.getElementById('optics-loupe-img');
    if (opticsImg && opticsCtrl) {
      tabs.forEach((btn) => {
        btn.addEventListener('click', () => {
          tabs.forEach((t) => t.classList.toggle('is-active', t === btn));
          const darkSrc = btn.getAttribute('data-loupe-src-dark');
          const lightSrc = btn.getAttribute('data-loupe-src-light');
          const lx = Number(btn.getAttribute('data-loupe-x')) || 50;
          const ly = Number(btn.getAttribute('data-loupe-y')) || 50;
          if (darkSrc) opticsImg.setAttribute('data-dark-src', darkSrc);
          if (lightSrc) opticsImg.setAttribute('data-light-src', lightSrc);
          opticsImg.setAttribute('src', state.theme === 'light' ? lightSrc : darkSrc);
          opticsCtrl.refreshSource();
          opticsCtrl.updatePosition(lx, ly);
        });
      });
    }
  }

  /* -------------------- 5. Scroll-Driven 3D Camera & Z-Exploded Optics -------------------- */
  function initScrollChoreography() {
    const heroTrack = document.getElementById('hero');
    const heroEditorial = document.getElementById('hero-editorial');
    const heroTrio = document.getElementById('hero-trio');
    const trioGlint = document.getElementById('trio-glint');
    const trioLeft = document.getElementById('trio-left');
    const trioRight = document.getElementById('trio-right');
    const explodedStack = document.getElementById('exploded-stack');

    function applyFrame(y) {
      const vh = window.innerHeight || 900;
      const isMobile = window.innerWidth <= 720;

      // Act 1: 3D Hardware Trio Camera Push-In + Foreground Phone Fan-Out
      if (heroTrack && !isMobile) {
        const span = Math.max(1, heroTrack.offsetHeight - vh);
        const p = clamp((y - heroTrack.offsetTop) / span, 0, 1);

        if (heroEditorial) {
          const cp = clamp(p / 0.45, 0, 1);
          heroEditorial.style.transform = `translate3d(0, ${(-cp * 92).toFixed(1)}px, 0) scale(${(1 - cp * 0.08).toFixed(4)})`;
          heroEditorial.style.opacity = clamp(1 - cp * 1.25, 0, 1).toFixed(3);
        }

        if (heroTrio) {
          const rp = easeOutCubic(clamp(p / 0.88, 0, 1));
          const rx = lerp(22, 0, rp);
          const sc = lerp(0.84, 1.03, rp);
          const ty = lerp(4, -22, rp);
          heroTrio.style.transform = `translate3d(0, ${ty.toFixed(2)}vh, 0) rotateX(${rx.toFixed(2)}deg) scale(${sc.toFixed(4)})`;
        }

        if (trioLeft && trioRight) {
          const spread = easeOutCubic(p) * 34;
          trioLeft.style.setProperty('--fan-l', `${(-spread).toFixed(1)}px`);
          trioRight.style.setProperty('--fan-r', `${spread.toFixed(1)}px`);
        }

        if (trioGlint) {
          trioGlint.style.setProperty('--glint-x', `${lerp(-260, 260, p).toFixed(1)}%`);
        }
      }

      // Act 2: 3D Exploded Optical Layers Scrub
      if (explodedStack && !isMobile) {
        const rect = explodedStack.getBoundingClientRect();
        const progress = clamp((vh - rect.top) / (vh + rect.height * 0.6), 0, 1);
        const explodeAmt = 0.4 + Math.sin(progress * Math.PI) * 0.9;
        explodedStack.style.setProperty('--explode', explodeAmt.toFixed(3));
      }
    }

    function loop() {
      state.targetY = window.scrollY || 0;
      if (prefersReducedMotion) {
        state.smoothY = state.targetY;
      } else {
        const diff = state.targetY - state.smoothY;
        state.smoothY = Math.abs(diff) < 0.25 ? state.targetY : state.smoothY + diff * 0.16;
      }
      applyFrame(state.smoothY);
      window.requestAnimationFrame(loop);
    }

    window.__gbSnapScroll = function (y) {
      if (typeof y === 'number') {
        window.scrollTo({ top: y, left: 0, behavior: 'instant' });
      }
      state.targetY = window.scrollY || 0;
      state.smoothY = state.targetY;
      applyFrame(state.smoothY);
    };

    applyFrame(state.smoothY);
    window.requestAnimationFrame(loop);
  }

  /* -------------------- 6. Pointer Tracking, Magnetic CTAs & Reactive Borders -------------------- */
  function initMicroInteractions() {
    window.addEventListener(
      'pointermove',
      (e) => {
        if (window.innerWidth > 0 && window.innerHeight > 0) {
          state.mouseX = clamp(e.clientX / window.innerWidth, 0, 1);
          state.mouseY = clamp(e.clientY / window.innerHeight, 0, 1);
        }
      },
      { passive: true }
    );

    if (prefersReducedMotion) return;

    // Reactive 1px specular border glow
    document.querySelectorAll('[data-reactive-card]').forEach((card) => {
      card.addEventListener('pointermove', (e) => {
        if (e.pointerType !== 'mouse') return;
        const rect = card.getBoundingClientRect();
        card.style.setProperty('--rx-glow', `${(e.clientX - rect.left).toFixed(1)}px`);
        card.style.setProperty('--ry-glow', `${(e.clientY - rect.top).toFixed(1)}px`);
      });
    });

    // Subtle magnetic primary CTAs
    document.querySelectorAll('.magnetic').forEach((btn) => {
      btn.addEventListener('pointermove', (e) => {
        if (e.pointerType !== 'mouse') return;
        const rect = btn.getBoundingClientRect();
        const dx = ((e.clientX - rect.left) / rect.width - 0.5) * 10;
        const dy = ((e.clientY - rect.top) / rect.height - 0.5) * 6;
        btn.style.transform = `translate3d(${dx.toFixed(1)}px, ${dy.toFixed(1)}px, 0)`;
      });
      btn.addEventListener('pointerleave', () => {
        btn.style.transform = '';
      });
    });
  }

  /* -------------------- 7. OS Auto-Detection & Dual-Resilient Release Sync -------------------- */
  function detectVisitorPlatform() {
    const ua = navigator.userAgent || '';
    const platform = (navigator.userAgentData && navigator.userAgentData.platform) || navigator.platform || '';
    if (/android/i.test(ua)) return 'android';
    if (/iphone|ipad|ipod/i.test(ua)) return 'ios';
    if (/mac/i.test(platform) && navigator.maxTouchPoints && navigator.maxTouchPoints > 1) return 'ios';
    if (/mac/i.test(platform) || /mac os x/i.test(ua)) return 'macos';
    return null;
  }

  function formatDateYmd(iso) {
    if (!iso) return '';
    const d = new Date(iso);
    if (Number.isNaN(d.getTime())) return String(iso).slice(0, 10);
    return `${d.getFullYear()}-${String(d.getMonth() + 1).padStart(2, '0')}-${String(d.getDate()).padStart(2, '0')}`;
  }

  function formatBytesClient(bytes) {
    const n = Number(bytes);
    if (!Number.isFinite(n) || n <= 0) return '—';
    if (n >= 1024 * 1024) return `${(n / (1024 * 1024)).toFixed(1)} MB`;
    if (n >= 1024) return `${Math.round(n / 1024)} KB`;
    return `${Math.round(n)} B`;
  }

  function normalizeGitHubApiRelease(payload, fallback) {
    if (!payload || !payload.tag_name) return null;
    const assets = Array.isArray(payload.assets) ? payload.assets : [];
    const pick = (fn) => assets.find((a) => a && typeof a.name === 'string' && fn(a.name.toLowerCase()));
    const apk = pick((n) => n.endsWith('.apk'));
    const mac = pick((n) => (n.includes('macos') || n.includes('darwin')) && (n.endsWith('.zip') || n.endsWith('.dmg')));
    const ipa = pick((n) => n.endsWith('.ipa'));
    const gbridge = pick((n) => n.includes('dsh-gbridge') && n.endsWith('.tgz'));
    const checksums = pick((n) => n.includes('sha256'));

    const cleanSha = (digest, prev) => {
      if (typeof digest === 'string') {
        const c = digest.replace(/^sha256:/i, '').trim().toLowerCase();
        if (/^[0-9a-f]{64}$/.test(c)) return c;
      }
      return (prev && prev.sha256) || '';
    };

    const mergeEntry = (asset, prev) => {
      if (!asset) return prev || null;
      return {
        ...(prev || {}),
        fileName: asset.name,
        downloadUrl: asset.browser_download_url || (prev && prev.downloadUrl) || '',
        sizeBytes: Number(asset.size) || (prev && prev.sizeBytes) || 0,
        sizeLabel: formatBytesClient(asset.size) || (prev && prev.sizeLabel) || '—',
        sha256: cleanSha(asset.digest, prev),
      };
    };

    return {
      schemaVersion: 1,
      repo: REPO_SLUG,
      source: 'github-api-live',
      release: {
        tagName: payload.tag_name,
        version: String(payload.tag_name).replace(/^v/i, ''),
        name: payload.name || `GrassBag ${payload.tag_name}`,
        publishedAt: payload.published_at || '',
        htmlUrl: payload.html_url || `https://github.com/${REPO_SLUG}/releases/tag/${payload.tag_name}`,
        releasesUrl: `https://github.com/${REPO_SLUG}/releases`,
      },
      platforms: {
        android: mergeEntry(apk, fallback && fallback.platforms && fallback.platforms.android),
        macos: mergeEntry(mac, fallback && fallback.platforms && fallback.platforms.macos),
        ios: mergeEntry(ipa, fallback && fallback.platforms && fallback.platforms.ios),
      },
      extras: {
        gbridge: mergeEntry(gbridge, fallback && fallback.extras && fallback.extras.gbridge),
        checksums: mergeEntry(checksums, fallback && fallback.extras && fallback.extras.checksums),
      },
    };
  }

  function renderManifest(manifest) {
    if (!manifest || !manifest.release) return;
    state.manifest = manifest;
    const { release, platforms = {}, extras = {} } = manifest;

    document.querySelectorAll('[data-release-tag]').forEach((el) => {
      el.textContent = release.tagName;
    });

    const nameEl = document.getElementById('release-name');
    if (nameEl) nameEl.textContent = release.name || `GrassBag ${release.tagName}`;

    const dateEl = document.getElementById('release-date');
    if (dateEl && release.publishedAt) dateEl.textContent = formatDateYmd(release.publishedAt);

    const setField = (key, val, isHref) => {
      document.querySelectorAll(`[data-field="${key}"]`).forEach((el) => {
        if (!val) return;
        if (isHref) el.setAttribute('href', val);
        else el.textContent = val;
      });
    };

    ['android', 'macos', 'ios'].forEach((id) => {
      const e = platforms[id];
      if (!e) return;
      setField(`${id}-size`, e.sizeLabel, false);
      setField(`${id}-url`, e.downloadUrl, true);
    });

    if (extras.gbridge) {
      setField('gbridge-size', extras.gbridge.sizeLabel, false);
      setField('gbridge-url', extras.gbridge.downloadUrl, true);
    }
    if (extras.checksums) setField('checksums-url', extras.checksums.downloadUrl, true);
    if (release.releasesUrl) setField('releases-url', release.releasesUrl, true);

    applyRecommendedPlatform();
  }

  function applyRecommendedPlatform() {
    const detected = state.detectedPlatform;
    document.querySelectorAll('.platform-card[data-platform]').forEach((card) => {
      const match = detected && card.getAttribute('data-platform') === detected;
      card.classList.toggle('is-recommended', Boolean(match));
      const badge = card.querySelector('.plat-rec');
      if (badge) badge.hidden = !match;
    });

    const heroLabel = document.getElementById('hero-download-label');
    const ctaMap = {
      android: '下载 Android 版',
      macos: '下载 macOS 版',
      ios: '下载 iOS / iPadOS 版',
    };
    if (heroLabel && detected && ctaMap[detected]) {
      heroLabel.textContent = ctaMap[detected];
    }
  }

  async function initReleaseSync() {
    let localManifest = null;
    try {
      const resp = await fetch(MANIFEST_URL, { cache: 'no-cache' });
      if (resp.ok) {
        localManifest = await resp.json();
        renderManifest(localManifest);
      }
    } catch (_) {}

    try {
      const ctrl = typeof AbortController !== 'undefined' ? new AbortController() : null;
      const timer = ctrl ? window.setTimeout(() => ctrl.abort(), 7000) : null;
      const apiResp = await fetch(GITHUB_API_LATEST, {
        headers: { Accept: 'application/vnd.github+json' },
        signal: ctrl ? ctrl.signal : undefined,
      });
      if (timer) window.clearTimeout(timer);
      if (apiResp.ok) {
        const payload = await apiResp.json();
        const live = normalizeGitHubApiRelease(payload, localManifest);
        if (live && live.release && live.release.tagName) {
          renderManifest(live);
        }
      }
    } catch (_) {}
  }

  /* -------------------- 8. Copy Controls -------------------- */
  async function copyText(text, successMsg) {
    try {
      if (navigator.clipboard && navigator.clipboard.writeText) {
        await navigator.clipboard.writeText(text);
        showToast(successMsg);
        return;
      }
    } catch (_) {}
    try {
      const ta = document.createElement('textarea');
      ta.value = text;
      ta.setAttribute('readonly', '');
      ta.style.position = 'fixed';
      ta.style.opacity = '0';
      document.body.appendChild(ta);
      ta.select();
      document.execCommand('copy');
      document.body.removeChild(ta);
      showToast(successMsg);
    } catch (_) {
      showToast('请手动复制校验信息');
    }
  }

  function initCopyControls() {
    document.querySelectorAll('[data-copy-sha]').forEach((btn) => {
      btn.addEventListener('click', () => {
        const key = btn.getAttribute('data-copy-sha');
        const entry = state.manifest && state.manifest.platforms && key ? state.manifest.platforms[key] : null;
        if (entry && entry.sha256) {
          copyText(entry.sha256, `已复制 ${entry.label} SHA-256 校验码`);
        } else {
          showToast('请点击下方 SHA-256 校验码查看完整清单');
        }
      });
    });

    const gbridgeBtn = document.getElementById('copy-gbridge-cmd');
    if (gbridgeBtn) {
      gbridgeBtn.addEventListener('click', () => {
        copyText(
          `dsh plugin add https://github.com/${REPO_SLUG}/releases/latest/download/dsh-gbridge.tgz`,
          '已复制 DSH GBridge 安装命令'
        );
      });
    }
  }

  /* -------------------- Boot -------------------- */
  function boot() {
    initTheme();
    initWebGLLiquidStage();
    initLoupes();
    initScrollChoreography();
    initMicroInteractions();
    initCopyControls();
    applyRecommendedPlatform();
    initReleaseSync();
  }

  if (document.readyState === 'loading') {
    document.addEventListener('DOMContentLoaded', boot);
  } else {
    boot();
  }
})();
