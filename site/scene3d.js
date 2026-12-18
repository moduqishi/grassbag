/* ==========================================================================
   GrassBag Native WebGL2 3D Sculptural Engine (site/scene3d.js)
   100% Self-Contained · Zero External Libraries · Zero CDN · 60fps GPU
   1) Hero: Raymarched PBR Anisotropic Brushed Titanium Gyroscope +
            Sapphire Optical Glass Core + Chromatic Dispersion + 3D Bokeh
   2) Topology: 3D Spatial Dual-Node Crystal/Titanium Bridge + Flowing Beams
   ========================================================================== */

(function () {
  'use strict';

  const VERT_SRC = `#version 300 es
  in vec2 aPos;
  out vec2 vUv;
  void main() {
    vUv = aPos * 0.5 + 0.5;
    gl_Position = vec4(aPos, 0.0, 1.0);
  }`;

  /* ------------------------------------------------------------------------
     SHADER 1: Hero 3D Spatial Sculpture
     Precision-machined titanium gyroscopic rings + refractive crystal core +
     3 orbiting luminous nodes + subtle volumetric light + bokeh field.
     Supports Cinema Dark (uLight=0.0) and Pure Gallery White (uLight=1.0).
     ------------------------------------------------------------------------ */
  const HERO_FRAG_SRC = `#version 300 es
  precision highp float;

  in vec2 vUv;
  out vec4 fragColor;

  uniform vec2 uRes;
  uniform float uTime;
  uniform vec2 uMouse;
  uniform float uScroll;
  uniform float uLight;

  const float PI = 3.14159265359;

  mat2 rot(float a) {
    float c = cos(a), s = sin(a);
    return mat2(c, -s, s, c);
  }

  float sdTorus(vec3 p, vec2 t) {
    vec2 q = vec2(length(p.xz) - t.x, p.y);
    return length(q) - t.y;
  }

  float sdRoundBox(vec3 p, vec3 b, float r) {
    vec3 q = abs(p) - b;
    return length(max(q, 0.0)) + min(max(q.x, max(q.y, q.z)), 0.0) - r;
  }

  float sdOctahedron(vec3 p, float s) {
    p = abs(p);
    float m = p.x + p.y + p.z - s;
    vec3 q;
    if (3.0 * p.x < m) q = p.xyz;
    else if (3.0 * p.y < m) q = p.yzx;
    else if (3.0 * p.z < m) q = p.zxy;
    else return m * 0.57735027;
    float k = clamp(0.5 * (q.z - q.y + s), 0.0, s);
    return length(vec3(q.x, q.y - s + k, q.z - k));
  }

  float smin(float a, float b, float k) {
    float h = clamp(0.5 + 0.5 * (b - a) / k, 0.0, 1.0);
    return mix(b, a, h) - k * h * (1.0 - h);
  }

  // Returns vec2(signedDistance, materialId)
  // mat 1.0 = brushed titanium outer gyro
  // mat 2.0 = dark obsidian/platinum inner precision ring
  // mat 3.0 = refractive sapphire optical crystal core
  // mat 4.0 = luminous orbital nodes
  vec2 mapScene(vec3 p) {
    float t = uTime * 0.52;
    float sc = uScroll;

    // Gentle levitation
    p.y -= sin(uTime * 0.9) * 0.055;

    // 1. Outer Precision Titanium Gyro Ring
    vec3 p1 = p;
    p1.yz *= rot(0.58 + sc * 0.55 + uMouse.y * 0.22);
    p1.xz *= rot(t * 0.45 + uMouse.x * 0.35);
    float ring1 = sdTorus(p1, vec2(1.48, 0.072));
    // Precision chamfered micro-groove along ring
    float groove = abs(p1.y) - 0.016;
    ring1 = max(ring1, -max(groove, -(length(p1.xz) - 1.495)));
    vec2 res = vec2(ring1, 1.0);

    // 2. Mid Counter-Rotating Platinum Ring
    vec3 p2 = p;
    p2.xy *= rot(-0.72 - sc * 0.42 + uMouse.x * 0.2);
    p2.yz *= rot(-t * 0.62 + 0.4);
    float ring2 = sdTorus(p2, vec2(1.16, 0.048));
    if (ring2 < res.x) res = vec2(ring2, 2.0);

    // 3. Inner Slim Accent Halo Ring
    vec3 p3 = p;
    p3.xz *= rot(-t * 0.8 + 1.1);
    p3.xy *= rot(1.08 + sc * 0.35);
    float ring3 = sdTorus(p3, vec2(0.86, 0.022));
    if (ring3 < res.x) res = vec2(ring3, 2.0);

    // 4. Central Sapphire Optical Glass Core (rounded crystal prism + sphere blend)
    vec3 pc = p;
    pc.xz *= rot(t * 0.55 - uMouse.x * 0.45);
    pc.yz *= rot(t * 0.36 + uMouse.y * 0.35);
    float oct = sdOctahedron(pc, 0.68) - 0.075;
    float box = sdRoundBox(pc, vec3(0.36), 0.14);
    float core = smin(oct, box, 0.18);
    if (core < res.x) res = vec2(core, 3.0);

    // 5. Three Orbiting Luminous Nodes (AI / IDE / Mini-Apps)
    for (int i = 0; i < 3; i++) {
      float fi = float(i);
      float ang = t * (0.9 + fi * 0.18) + fi * (2.0 * PI / 3.0);
      vec3 np = vec3(cos(ang) * 1.48, sin(ang * 0.7) * 0.18, sin(ang) * 1.48);
      np.yz *= rot(0.58 + sc * 0.55 + uMouse.y * 0.22);
      np.xz *= rot(t * 0.45 + uMouse.x * 0.35);
      float node = length(p - np) - 0.095;
      if (node < res.x) res = vec2(node, 4.0);
    }

    return res;
  }

  vec3 calcNormal(vec3 p) {
    const vec2 e = vec2(0.0012, -0.0012);
    return normalize(
      e.xyy * mapScene(p + e.xyy).x +
      e.yyx * mapScene(p + e.yyx).x +
      e.yxy * mapScene(p + e.yxy).x +
      e.xxx * mapScene(p + e.xxx).x
    );
  }

  // Procedural studio softbox environment lighting (crisp Apple-keynote reflections)
  vec3 studioEnv(vec3 rd) {
    float y = clamp(rd.y * 0.5 + 0.5, 0.0, 1.0);
    vec3 darkEnv = mix(vec3(0.02, 0.028, 0.045), vec3(0.08, 0.12, 0.20), smoothstep(0.2, 0.9, y));
    // Crisp softbox highlights
    float keyBox = smoothstep(0.62, 0.94, dot(rd, normalize(vec3(0.55, 0.72, 0.42))));
    float rimBox = smoothstep(0.70, 0.96, dot(rd, normalize(vec3(-0.78, 0.25, -0.56))));
    float fillBox = smoothstep(0.65, 0.95, dot(rd, normalize(vec3(-0.35, -0.65, 0.65))));
    darkEnv += vec3(0.85, 0.93, 1.0) * keyBox * 1.65;
    darkEnv += vec3(0.24, 0.62, 1.0) * rimBox * 1.35;
    darkEnv += vec3(0.55, 0.42, 0.98) * fillBox * 0.65;

    // Pure Gallery White studio environment for Light Mode (ZERO muddy fog!)
    vec3 lightEnv = mix(vec3(0.88, 0.90, 0.94), vec3(0.99, 0.995, 1.0), smoothstep(0.15, 0.85, y));
    lightEnv += vec3(1.0, 1.0, 1.0) * keyBox * 0.85;
    lightEnv += vec3(0.32, 0.64, 1.0) * rimBox * 0.55;
    lightEnv += vec3(0.65, 0.54, 0.96) * fillBox * 0.28;

    return mix(darkEnv, lightEnv, uLight);
  }

  // Soft 2D bokeh particles in camera plane for cinematic depth
  float bokehLayer(vec2 uv, float scale, float seed) {
    vec2 g = uv * scale;
    vec2 id = floor(g);
    vec2 f = fract(g) - 0.5;
    float h = fract(sin(dot(id + seed, vec2(127.1, 311.7))) * 43758.5453);
    if (h < 0.78) return 0.0;
    vec2 off = vec2(
      sin(uTime * (0.25 + h * 0.4) + h * 19.0) * 0.28,
      cos(uTime * (0.20 + h * 0.35) + h * 31.0) * 0.28
    );
    float d = length(f - off);
    float r = mix(0.03, 0.09, fract(h * 13.7));
    return smoothstep(r, r * 0.2, d) * (0.35 + 0.65 * sin(uTime * 1.3 + h * 24.0));
  }

  void main() {
    vec2 uv = (gl_FragCoord.xy - 0.5 * uRes) / min(uRes.x, uRes.y);

    // Pure backdrop (Dark obsidian vs Pure porcelain gallery white)
    vec3 bgDark = vec3(0.0196, 0.0274, 0.0431);
    vec3 bgLight = vec3(0.9804, 0.9804, 0.9882);
    float rad = length(uv);
    vec3 bg = mix(
      bgDark + vec3(0.04, 0.09, 0.18) * exp(-rad * 2.15),
      bgLight - vec3(0.018, 0.014, 0.008) * smoothstep(0.25, 1.25, rad),
      uLight
    );

    // 3D Camera with scroll dolly & gentle mouse orbit (generous margin so gyro never clips!)
    float camDist = mix(4.95, 4.05, uScroll);
    vec3 ro = vec3(
      uMouse.x * 0.62,
      0.18 - uScroll * 0.32 + uMouse.y * 0.40,
      camDist
    );
    vec3 ta = vec3(0.0, -0.02, 0.0);
    vec3 cw = normalize(ta - ro);
    vec3 cu = normalize(cross(cw, vec3(0.0, 1.0, 0.0)));
    vec3 cv = cross(cu, cw);
    vec3 rd = normalize(uv.x * cu + uv.y * cv + 1.55 * cw);

    // Raymarch
    float t = 0.0;
    float matId = 0.0;
    float glowAccum = 0.0;
    bool hit = false;
    for (int i = 0; i < 84; i++) {
      vec3 p = ro + rd * t;
      vec2 d = mapScene(p);
      // Accumulate soft optical aura near core & luminous nodes
      glowAccum += exp(-abs(d.x) * 9.5) * (d.y > 2.5 ? 0.016 : 0.0045);
      if (d.x < 0.0014) {
        hit = true;
        matId = d.y;
        break;
      }
      t += d.x * 0.88;
      if (t > 12.0) break;
    }

    vec3 col = bg;

    // Subtle floating bokeh depth particles behind sculpture
    float bokeh = bokehLayer(uv + uMouse * 0.05, 5.2, 1.0) + bokehLayer(uv - uMouse * 0.03, 8.5, 4.7) * 0.6;
    col += mix(vec3(0.28, 0.62, 1.0) * 0.24, vec3(0.0, 0.44, 0.89) * 0.08, uLight) * bokeh;

    if (hit) {
      vec3 p = ro + rd * t;
      vec3 n = calcNormal(p);
      vec3 v = -rd;
      float ndv = clamp(dot(n, v), 0.0, 1.0);
      float fresnel = pow(1.0 - ndv, 4.2);

      vec3 l1 = normalize(vec3(0.65 + uMouse.x * 0.4, 0.82, 0.55));
      vec3 l2 = normalize(vec3(-0.75, -0.25, -0.52));
      float diff1 = max(dot(n, l1), 0.0);
      float diff2 = max(dot(n, l2), 0.0);
      vec3 h1 = normalize(l1 + v);
      vec3 h2 = normalize(l2 + v);
      vec3 refl = reflect(rd, n);
      vec3 env = studioEnv(refl);

      if (matId < 1.5) {
        // Material 1: Anisotropic Brushed Titanium
        vec3 base = mix(vec3(0.18, 0.20, 0.24), vec3(0.76, 0.78, 0.82), uLight);
        float spec1 = pow(max(dot(n, h1), 0.0), 96.0);
        float spec2 = pow(max(dot(n, h2), 0.0), 42.0);
        col = base * (0.28 + diff1 * 0.52)
            + env * mix(0.65, 0.52, uLight) * (0.35 + 0.65 * fresnel)
            + vec3(0.95, 0.98, 1.0) * spec1 * 1.1
            + vec3(0.32, 0.66, 1.0) * spec2 * 0.45
            + vec3(0.45, 0.78, 1.0) * fresnel * mix(0.42, 0.22, uLight);
      } else if (matId < 2.5) {
        // Material 2: Satin Space-Black / Silver Platinum Ring
        vec3 base = mix(vec3(0.08, 0.10, 0.14), vec3(0.56, 0.60, 0.68), uLight);
        float spec1 = pow(max(dot(n, h1), 0.0), 120.0);
        col = base * (0.32 + diff1 * 0.45)
            + env * 0.58 * (0.3 + 0.7 * fresnel)
            + vec3(0.82, 0.92, 1.0) * spec1 * 0.95
            + vec3(0.38, 0.72, 1.0) * fresnel * 0.35;
      } else if (matId < 3.5) {
        // Material 3: Refractive Sapphire Optical Glass Core with RGB Chromatic Dispersion
        vec3 rR = refract(rd, n, 1.0 / 1.46);
        vec3 rG = refract(rd, n, 1.0 / 1.50);
        vec3 rB = refract(rd, n, 1.0 / 1.55);
        vec3 refrCol = vec3(
          studioEnv(rR).r,
          studioEnv(rG).g,
          studioEnv(rB).b
        );
        // Deep sapphire internal caustic tint (rich museum crystal contrast in both Dark & Light!)
        vec3 tint = mix(vec3(0.18, 0.56, 1.0), vec3(0.06, 0.34, 0.88), uLight);
        float internalCaustic = pow(max(0.0, dot(reflect(l1, n), v)), 10.0);
        float spec = pow(max(dot(n, h1), 0.0), 180.0);
        vec3 bodyTint = mix(vec3(0.55, 0.78, 1.0), vec3(0.54, 0.74, 0.96), uLight);
        vec3 glass = mix(refrCol * bodyTint, env, 0.22 + 0.72 * fresnel);
        glass = mix(glass, glass * vec3(0.68, 0.80, 0.98), uLight * (0.45 - 0.3 * fresnel));
        glass += tint * (0.16 + 0.58 * fresnel + internalCaustic * 0.42);
        glass += vec3(1.0) * spec * 1.45;
        // Grazing rainbow dispersion sheen
        vec3 disp = vec3(
          pow(1.0 - ndv, 3.0) * 0.32,
          pow(1.0 - ndv, 4.2) * 0.52,
          pow(1.0 - ndv, 2.5) * 0.78
        );
        col = glass + disp * mix(0.65, 0.42, uLight);
      } else {
        // Material 4: Luminous Orbital Nodes
        float spec = pow(max(dot(n, h1), 0.0), 80.0);
        vec3 nodeBase = mix(vec3(0.20, 0.65, 1.0), vec3(0.04, 0.48, 0.96), uLight);
        col = mix(nodeBase, vec3(0.86, 0.95, 1.0), 0.35 + 0.55 * diff1)
            + vec3(1.0) * spec * 1.2
            + vec3(0.38, 0.78, 1.0) * fresnel * 0.85;
      }

      // Soft aerial perspective blend into studio backdrop
      float fog = smoothstep(5.5, 11.5, t);
      col = mix(col, bg, fog);
    }

    // Subtle optical aura halo around crystal & nodes
    vec3 auraCol = mix(vec3(0.20, 0.58, 1.0), vec3(0.12, 0.50, 0.96), uLight);
    col += auraCol * glowAccum * mix(0.72, 0.24, uLight);

    // Subtle filmic tone curve + radial edge feather into page background
    col = col / (1.0 + col * mix(0.28, 0.08, uLight));
    float edgeMask = smoothstep(1.05, 0.55, length((vUv - 0.5) * vec2(1.45, 1.15)));
    col = mix(bg, col, edgeMask);

    fragColor = vec4(clamp(col, 0.0, 1.0), 1.0);
  }`;

  /* ------------------------------------------------------------------------
     SHADER 2: 3D Spatial Dual-Node Bridge Topology (Container <-> Remote Host)
     Renders two rotating 3D geometric nodes linked by live 3D Bézier light streams
     ------------------------------------------------------------------------ */
  const TOPO_FRAG_SRC = `#version 300 es
  precision highp float;

  in vec2 vUv;
  out vec4 fragColor;

  uniform vec2 uRes;
  uniform float uTime;
  uniform vec2 uMouse;
  uniform float uMode;   // 0.0 = Local On-Device Container, 1.0 = Remote Mac/Linux Bridge
  uniform float uLight;

  mat2 rot(float a) {
    float c = cos(a), s = sin(a);
    return mat2(c, -s, s, c);
  }

  float sdBox(vec3 p, vec3 b, float r) {
    vec3 q = abs(p) - b;
    return length(max(q, 0.0)) + min(max(q.x, max(q.y, q.z)), 0.0) - r;
  }

  float sdTorus(vec3 p, vec2 t) {
    vec2 q = vec2(length(p.xz) - t.x, p.y);
    return length(q) - t.y;
  }

  vec2 mapTopo(vec3 p) {
    float t = uTime * 0.7;
    float spread = mix(1.08, 1.62, uMode);

    // Left 3D Node: Rotating Translucent Crystal Sandbox Cube
    vec3 pl = p - vec3(-spread, 0.0, 0.0);
    pl.xz *= rot(t * 0.75 + uMouse.x * 0.4);
    pl.xy *= rot(t * 0.48 + 0.4);
    float dCube = sdBox(pl, vec3(0.36), 0.085);
    float dRingL = sdTorus(pl, vec2(0.62, 0.025));
    vec2 res = vec2(min(dCube, dRingL), dCube < dRingL ? 1.0 : 2.0);

    // Right 3D Node: Rotating Precision Host Gyro Cluster
    vec3 pr = p - vec3(spread, 0.0, 0.0);
    pr.yz *= rot(-t * 0.65 + 0.5 + uMouse.y * 0.35);
    pr.xz *= rot(-t * 0.85);
    float dCoreR = length(pr) - 0.32;
    float dRingR1 = sdTorus(pr, vec2(0.58, 0.04));
    vec3 pr2 = pr;
    pr2.xy *= rot(1.25);
    float dRingR2 = sdTorus(pr2, vec2(0.46, 0.026));
    float dRight = min(dCoreR, min(dRingR1, dRingR2));
    if (dRight < res.x) res = vec2(dRight, 3.0);

    return res;
  }

  vec3 calcTopoNormal(vec3 p) {
    const vec2 e = vec2(0.0018, -0.0018);
    return normalize(
      e.xyy * mapTopo(p + e.xyy).x +
      e.yyx * mapTopo(p + e.yyx).x +
      e.yxy * mapTopo(p + e.yxy).x +
      e.xxx * mapTopo(p + e.xxx).x
    );
  }

  // Smooth continuous optical energy ribbon between the two 3D nodes
  float energyArcGlow(vec2 uv, float spread, float arch, float speed, float phase) {
    float best = 1e9;
    float pulseSum = 0.0;
    for (int i = 0; i <= 56; i++) {
      float s = float(i) / 56.0;
      float x = mix(-spread * 0.42, spread * 0.42, s);
      float y = sin(s * 3.14159265) * arch;
      float d = length(uv - vec2(x, y));
      best = min(best, d);
      float wave = pow(max(0.0, cos((s - fract(uTime * speed + phase)) * 6.283185)), 24.0);
      pulseSum += exp(-d * 46.0) * wave;
    }
    return exp(-best * 72.0) * 0.42 + pulseSum * 0.65;
  }

  void main() {
    vec2 uv = (gl_FragCoord.xy - 0.5 * uRes) / min(uRes.x, uRes.y);
    vec3 bgDark = vec3(0.035, 0.043, 0.062);
    vec3 bgLight = vec3(0.962, 0.966, 0.976);
    vec3 bg = mix(bgDark, bgLight, uLight);

    // Subtle architectural dot grid on floor plane
    vec2 gridUv = uv * 11.0;
    float gridDot = smoothstep(0.11, 0.04, length(fract(gridUv) - 0.5));
    bg += mix(vec3(0.16, 0.24, 0.38) * 0.14, vec3(-0.04, -0.04, -0.05) * 0.5, uLight) * gridDot;

    vec3 ro = vec3(uMouse.x * 0.45, 0.32 + uMouse.y * 0.28, mix(3.85, 4.45, uMode));
    vec3 ta = vec3(0.0, 0.0, 0.0);
    vec3 cw = normalize(ta - ro);
    vec3 cu = normalize(cross(cw, vec3(0.0, 1.0, 0.0)));
    vec3 cv = cross(cu, cw);
    vec3 rd = normalize(uv.x * cu + uv.y * cv + 1.45 * cw);

    float t = 0.0;
    float matId = 0.0;
    bool hit = false;
    float aura = 0.0;
    for (int i = 0; i < 64; i++) {
      vec3 p = ro + rd * t;
      vec2 d = mapTopo(p);
      aura += exp(-abs(d.x) * 8.5) * 0.012;
      if (d.x < 0.002) {
        hit = true;
        matId = d.y;
        break;
      }
      t += d.x * 0.9;
      if (t > 10.0) break;
    }

    vec3 col = bg;
    float spread = mix(1.08, 1.62, uMode);
    vec3 beamColor = mix(vec3(0.16, 0.82, 0.56), vec3(0.20, 0.62, 1.0), uMode);

    // Flowing 3D energy arcs between nodes
    float g1 = energyArcGlow(uv, spread, 0.16, 0.42, 0.0);
    float g2 = energyArcGlow(uv, spread, -0.14, -0.34, 0.5);
    float g3 = energyArcGlow(uv, spread, 0.03, 0.58, 0.25);
    col += beamColor * (g1 + g2 * 0.8 + g3 * 0.7) * mix(0.95, 0.65, uLight);

    if (hit) {
      vec3 p = ro + rd * t;
      vec3 n = calcTopoNormal(p);
      vec3 v = -rd;
      float ndv = clamp(dot(n, v), 0.0, 1.0);
      float fres = pow(1.0 - ndv, 3.6);
      vec3 l1 = normalize(vec3(0.6, 0.8, 0.5));
      float diff = max(dot(n, l1), 0.0);
      float spec = pow(max(dot(n, normalize(l1 + v)), 0.0), 96.0);

      if (matId < 1.5) {
        // Left emerald/cyan sandbox crystal
        vec3 base = mix(vec3(0.08, 0.24, 0.28), vec3(0.22, 0.72, 0.62), uLight);
        col = base * (0.4 + 0.6 * diff) + vec3(0.25, 0.92, 0.68) * fres * 0.9 + vec3(1.0) * spec * 1.1;
      } else if (matId < 2.5) {
        vec3 base = mix(vec3(0.28, 0.34, 0.44), vec3(0.70, 0.74, 0.80), uLight);
        col = base * (0.4 + 0.6 * diff) + vec3(0.85, 0.94, 1.0) * spec;
      } else {
        // Right sapphire titanium remote host cluster
        vec3 base = mix(vec3(0.14, 0.20, 0.34), vec3(0.28, 0.56, 0.95), uLight);
        col = base * (0.4 + 0.6 * diff) + vec3(0.32, 0.72, 1.0) * fres * 0.95 + vec3(1.0) * spec * 1.2;
      }
    }

    col += beamColor * aura * mix(0.55, 0.22, uLight);
    fragColor = vec4(clamp(col, 0.0, 1.0), 1.0);
  }`;

  function compileShader(gl, type, source) {
    const sh = gl.createShader(type);
    gl.shaderSource(sh, source);
    gl.compileShader(sh);
    if (!gl.getShaderParameter(sh, gl.COMPILE_STATUS)) {
      const log = gl.getShaderInfoLog(sh);
      gl.deleteShader(sh);
      throw new Error(`WebGL2 shader compile failed: ${log}`);
    }
    return sh;
  }

  function createProgram(gl, vsSrc, fsSrc) {
    const vs = compileShader(gl, gl.VERTEX_SHADER, vsSrc);
    const fs = compileShader(gl, gl.FRAGMENT_SHADER, fsSrc);
    const prog = gl.createProgram();
    gl.attachShader(prog, vs);
    gl.attachShader(prog, fs);
    gl.linkProgram(prog);
    if (!gl.getProgramParameter(prog, gl.LINK_STATUS)) {
      const log = gl.getProgramInfoLog(prog);
      gl.deleteProgram(prog);
      throw new Error(`WebGL2 program link failed: ${log}`);
    }
    gl.deleteShader(vs);
    gl.deleteShader(fs);
    return prog;
  }

  function initQuad(gl, program) {
    const buf = gl.createBuffer();
    gl.bindBuffer(gl.ARRAY_BUFFER, buf);
    gl.bufferData(gl.ARRAY_BUFFER, new Float32Array([-1, -1, 1, -1, -1, 1, 1, 1]), gl.STATIC_DRAW);
    const loc = gl.getAttribLocation(program, 'aPos');
    gl.enableVertexAttribArray(loc);
    gl.vertexAttribPointer(loc, 2, gl.FLOAT, false, 0, 0);
  }

  function mountShaderCanvas(canvasId, fragSrc, getUniforms) {
    const canvas = document.getElementById(canvasId);
    if (!canvas) return null;
    const gl = canvas.getContext('webgl2', {
      alpha: false,
      antialias: true,
      depth: false,
      stencil: false,
      powerPreference: 'high-performance',
      preserveDrawingBuffer: true,
    });
    if (!gl) {
      canvas.setAttribute('data-webgl', 'fallback');
      return null;
    }

    let program;
    try {
      program = createProgram(gl, VERT_SRC, fragSrc);
    } catch (err) {
      console.warn(err.message);
      canvas.setAttribute('data-webgl', 'fallback');
      return null;
    }

    gl.useProgram(program);
    initQuad(gl, program);
    canvas.setAttribute('data-webgl', 'ready');

    const locs = {
      uRes: gl.getUniformLocation(program, 'uRes'),
      uTime: gl.getUniformLocation(program, 'uTime'),
      uMouse: gl.getUniformLocation(program, 'uMouse'),
      uScroll: gl.getUniformLocation(program, 'uScroll'),
      uLight: gl.getUniformLocation(program, 'uLight'),
      uMode: gl.getUniformLocation(program, 'uMode'),
    };

    let width = 0;
    let height = 0;
    function resize() {
      const rect = canvas.getBoundingClientRect();
      const dpr = Math.min(window.devicePixelRatio || 1, 2);
      const w = Math.max(2, Math.round(rect.width * dpr));
      const h = Math.max(2, Math.round(rect.height * dpr));
      if (w !== width || h !== height) {
        width = w;
        height = h;
        canvas.width = w;
        canvas.height = h;
        gl.viewport(0, 0, w, h);
      }
    }

    resize();
    window.addEventListener('resize', resize, { passive: true });

    let visible = true;
    if ('IntersectionObserver' in window) {
      const io = new IntersectionObserver(
        (entries) => {
          visible = entries[0]?.isIntersecting !== false;
        },
        { rootMargin: '220px' }
      );
      io.observe(canvas);
    }

    return {
      render(nowSec) {
        if (!visible) return;
        resize();
        const u = getUniforms(nowSec);
        gl.useProgram(program);
        if (locs.uRes) gl.uniform2f(locs.uRes, width, height);
        if (locs.uTime) gl.uniform1f(locs.uTime, u.time);
        if (locs.uMouse) gl.uniform2f(locs.uMouse, u.mx, u.my);
        if (locs.uScroll) gl.uniform1f(locs.uScroll, u.scroll);
        if (locs.uLight) gl.uniform1f(locs.uLight, u.light);
        if (locs.uMode) gl.uniform1f(locs.uMode, u.mode);
        gl.drawArrays(gl.TRIANGLE_STRIP, 0, 4);
      },
    };
  }

  window.GrassBagScene3D = {
    boot() {
      const reduced = window.matchMedia && window.matchMedia('(prefers-reduced-motion: reduce)').matches;
      const state = {
        targetMx: 0,
        targetMy: 0,
        mx: 0,
        my: 0,
        scroll: 0,
        targetScroll: 0,
        light: document.documentElement.getAttribute('data-theme') === 'light' ? 1 : 0,
        targetLight: document.documentElement.getAttribute('data-theme') === 'light' ? 1 : 0,
        mode: 0,
        targetMode: 0,
      };

      window.addEventListener(
        'pointermove',
        (ev) => {
          state.targetMx = (ev.clientX / Math.max(1, window.innerWidth) - 0.5) * 2.0;
          state.targetMy = -(ev.clientY / Math.max(1, window.innerHeight) - 0.5) * 2.0;
        },
        { passive: true }
      );

      const syncScroll = () => {
        const maxHero = Math.max(520, window.innerHeight * 0.95);
        state.targetScroll = Math.max(0, Math.min(1, window.scrollY / maxHero));
      };
      window.addEventListener('scroll', syncScroll, { passive: true });
      syncScroll();

      const heroRenderer = mountShaderCanvas('hero-3d-canvas', HERO_FRAG_SRC, (t) => ({
        time: reduced ? 1.8 : t,
        mx: state.mx,
        my: state.my,
        scroll: state.scroll,
        light: state.light,
        mode: 0,
      }));

      const topoRenderer = mountShaderCanvas('topo-3d-canvas', TOPO_FRAG_SRC, (t) => ({
        time: reduced ? 2.4 : t,
        mx: state.mx,
        my: state.my,
        scroll: 0,
        light: state.light,
        mode: state.mode,
      }));

      const startMs = performance.now();
      function frame(nowMs) {
        const t = (nowMs - startMs) * 0.001 + 1.4;
        state.mx += (state.targetMx - state.mx) * 0.075;
        state.my += (state.targetMy - state.my) * 0.075;
        state.scroll += (state.targetScroll - state.scroll) * 0.09;
        state.light += (state.targetLight - state.light) * 0.14;
        state.mode += (state.targetMode - state.mode) * 0.09;

        heroRenderer?.render(t);
        topoRenderer?.render(t);

        if (!reduced) {
          window.requestAnimationFrame(frame);
        }
      }

      // Render immediately for crisp first paint (and single frame when reduced-motion)
      frame(startMs);

      return {
        setTheme(isLight) {
          state.targetLight = isLight ? 1 : 0;
          if (reduced) {
            state.light = state.targetLight;
            frame(performance.now());
          }
        },
        setTopoMode(isRemote) {
          state.targetMode = isRemote ? 1 : 0;
          if (reduced) {
            state.mode = state.targetMode;
            frame(performance.now());
          }
        },
      };
    },
  };
})();
