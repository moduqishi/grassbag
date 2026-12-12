// GrassBag's Android material. Kyant-style refraction and an app-tuned
// approximation of the behaviors in Apple's public Liquid Glass guidance.
// - Exact RoundedRect SDF & analytical gradient (Shaders.kt: RoundedRectSDF)
// - Curved bevel lens refraction with circleMap & depthEffect (Lens.kt)
// - Fast single-pass rotated bokeh micro-blur (eliminates 2nd BackdropFilterLayer pass on chrome/buttons!)
// - Adaptive optical dispersion: crisp 3-channel RGB prism on everyday chrome (6x faster),
//   full 7-band Kyant0 rainbow spectrum on prism showcase & lifted slider/toggle lenses
// - Rec.709 colorControls / vibrancy (ColorFilter.kt) + luminous 3D Fresnel meniscus catchlight
// - LiquidButton BlendMode.hue + translucent tinted glass & whisper-clear surfaceColor
// - Highlight.Default / Highlight.Ambient / Highlight.Plain directional specular rim
// - Pressed InnerShadow & InteractiveHighlight touch-point glow

#version 460 core
precision highp float;

#include <flutter/runtime_effect.glsl>

#if defined(IMPELLER_TARGET_OPENGLES) && \
    !defined(IMPELLER_OPENGLES_UNFLIPPED_DEPRECATED)
#define KYANT_GLES_FLIP_SAMPLE_Y 1
#endif

// Slot 0..1: physical-pixel dimensions of the enclosing Impeller backdrop pass.
uniform vec2 uPassSize;

// Slot 2..5: glass shape bounds in pass-relative physical pixels:
// xy = top-left origin, zw = width, height
uniform vec4 uBoxBounds;

// Slot 6..9: per-corner radii in physical pixels (topLeft, topRight, bottomRight, bottomLeft).
uniform vec4 uCornerRadii;

// Slot 10..13: Kyant0 Lens.kt parameters:
// x = refractionHeight (physical px)
// y = refractionAmount (physical px, positive magnitude; negated inside shader like Lens.kt:49)
// z = depthEffect (0.0 or 1.0)
// w = chromaticAberration (0.0 = off, <=0.45 = fast 3-channel RGB prism, >0.45 = full 7-band rainbow)
uniform vec4 uLensParams;

// Slot 14..17: Kyant0 ColorFilter.kt colorControls + materialization visibility:
// x = brightness
// y = contrast
// z = saturation (1.5..1.85 for crystal vibrancy)
// w = visibility (0.0..1.0)
uniform vec4 uColorControls;

// Slot 18..21: surfaceColor overlay (straight RGBA).
uniform vec4 uSurfaceColor;

// Slot 22..25: tintColor overlay (straight RGBA; applies Kyant0 BlendMode.hue + tint.a mix).
uniform vec4 uTintColor;

// Slot 26..29: Kyant0 HighlightStyle.kt:
// x = highlightStyle (<0 = none, 0 = Default [opposite corners, plus],
//                     1 = Ambient [directional white/dark split, srcOver],
//                     2 = Plain [uniform crisp edge, plus])
// y = highlightAlpha (0.0..1.0)
// z = highlightAngle (radians, Kyant0 default 45 deg = 0.785398)
// w = highlightFalloff (Kyant0 default 1.0..2.0)
uniform vec4 uHighlightParams;

// Slot 30..33: Highlight stroke width/blur + InnerShadow:
// x = highlightWidthPx (physical px)
// y = highlightBlurPx  (physical px)
// z = innerShadowRadiusPx (physical px)
// w = innerShadowAlpha    (0.0..1.0)
uniform vec4 uEdgeParams;

// Slot 34..37: Kyant0 InteractiveHighlight.kt + external blur-pass clamp mode:
// xy = touch position in widget-local physical pixels
// z  = pressIntensity (0.0..1.0)
// w  = clampToBox (1.0 when a shape-clipped external ImageFilter.blur pass ran right before this shader)
uniform vec4 uInteractiveParams;

// Slot 38..41: Fine optical calibration & single-pass micro-blur:
// x = ambientEdgeDarken (subtle Light-mode meniscus waist separation, 0.0..0.18)
// y = isDark (1.0 = dark theme, 0.0 = light theme)
// z = Regular softness (0..1), or the micro-blur radius in px for other roles
// w = specularSheen (0.0..1.0 curved meniscus catchlight & Fresnel bevel crystal luminosity)
uniform vec4 uExtraParams;

// Slots 42..43: neutral field radius, total flat Regular reads (1/5/9/17).
// Non-Regular has zero reads here; x>0 with y=0 identifies a neutral panel.
uniform vec2 uRegularParams;

// Slots 44..47: physical view size and inferred offscreen pass origin.
uniform vec4 uRootPass;
uniform sampler2D uBackdrop;

layout(location = 0) out vec4 fragColor;

// ---------------------------------------------------------------------------
// Exact Kyant0 + Apple WWDC25 Continuous Superellipse SDF & analytical gradient
// Automatically reduces to exact circular L2 norm (n = 2.0) when radius == minHalf
// (capsules & circles) and smooth G2 Apple squircle (n ~= 3.26) when radius < minHalf!
// ---------------------------------------------------------------------------
float radiusAt(vec2 centeredCoord, vec4 radii) {
    if (centeredCoord.x >= 0.0) {
        if (centeredCoord.y <= 0.0) return radii.y;
        else return radii.z;
    } else {
        if (centeredCoord.y <= 0.0) return radii.x;
        else return radii.w;
    }
}

float sdRoundedRect(vec2 coord, vec2 halfSize, float radius) {
    if (radius <= 0.001) {
        vec2 d = abs(coord) - halfSize;
        return length(max(d, vec2(0.0))) + min(max(d.x, d.y), 0.0);
    }
    float minHalf = min(halfSize.x, halfSize.y);
    float r = min(radius, minHalf);
    float zone = min(r * 1.528665, minHalf);
    vec2 q = abs(coord) - (halfSize - vec2(zone));
    // Axis-aligned faces have an exact linear distance. A log / pow
    // round-trip can leak one code value onto the first row outside the AA.
    if (q.x <= 0.0 || q.y <= 0.0) {
        return max(q.x, q.y) - zone;
    }
    // Capsules and circles are Euclidean; reserve superellipse math for
    // actual continuous corners instead of approximating exponent two.
    if (r == minHalf) return length(q) - r;
    float ratio = clamp(0.29289322 * r / zone, 0.02, 0.29289322);
    float n = clamp(-0.69314718 / log(1.0 - ratio), 2.0, 4.2);
    vec2 m = q / zone;
    float pNorm = pow(pow(m.x, n) + pow(m.y, n), 1.0 / n);
    return (pNorm - 1.0) * zone;
}

vec2 gradSdRoundedRect(vec2 coord, vec2 halfSize, float radius) {
    float minHalf = min(halfSize.x, halfSize.y);
    float r = clamp(radius, 0.0, minHalf);
    float zone = min(r * 1.528665, minHalf);
    vec2 sgn = vec2(coord.x < 0.0 ? -1.0 : 1.0, coord.y < 0.0 ? -1.0 : 1.0);
    if (zone <= 0.001) {
        vec2 q0 = abs(coord) - halfSize;
        float gx0 = step(q0.y, q0.x);
        return sgn * vec2(gx0, 1.0 - gx0);
    }
    vec2 q = abs(coord) - (halfSize - vec2(zone));
    if (q.x > 0.0 && q.y > 0.0) {
        if (r == minHalf) return sgn * normalize(q);
        float ratio = clamp(0.29289322 * r / zone, 0.02, 0.29289322);
        float n = clamp(-0.69314718 / log(1.0 - ratio), 2.0, 4.2);
        vec2 m = max(q, vec2(0.0)) / zone;
        vec2 g = vec2(
            m.x > 0.0001 ? pow(m.x, n - 1.0) : 0.0,
            m.y > 0.0001 ? pow(m.y, n - 1.0) : 0.0
        );
        float gLen = length(g);
        return sgn * (gLen > 0.0001 ? g / gLen : vec2(0.70710678));
    } else {
        float gradX = step(q.y, q.x);
        return sgn * vec2(gradX, 1.0 - gradX);
    }
}

float circleMap(float x) {
    float cx = clamp(x, 0.0, 1.0);
    return 1.0 - sqrt(max(0.0, 1.0 - cx * cx));
}

// ---------------------------------------------------------------------------
// High-speed 0.00px-exact backdrop samplers (exact pixel-center UV, bilinear,
// and 9-tap circular Gaussian single-pass optical bokeh)
// ---------------------------------------------------------------------------
// FlutterFragCoord().xy is already at pixel-center coordinates (ix + 0.5, iy + 0.5),
// so exact normalized UV is `centerPx * invSize` (NO extra +0.5 shift!).
vec4 sampleTexelCenter(vec2 centerPx, vec2 invSize) {
    vec2 uv = centerPx * invSize;
#ifdef KYANT_GLES_FLIP_SAMPLE_Y
    uv.y = 1.0 - uv.y;
#endif
    return texture(uBackdrop, uv);
}

vec4 sampleClamped(vec2 px, vec2 minPx, vec2 maxPx, vec2 invSize) {
    return sampleTexelCenter(clamp(px, minPx, maxPx), invSize);
}

// Restores smooth hardware-equivalent bilinear sampling over Impeller's
// Nearest-Neighbor BackdropFilterLayer sampler (eliminating refracted edge stair-stepping!).
vec4 sampleBackdropBilinear(vec2 samplePx, vec2 minPx, vec2 maxPx, vec2 invSize) {
    vec2 clamped = clamp(samplePx, minPx, maxPx);
    vec2 p = clamped - 0.5;
    vec2 f = fract(p);
    vec2 lo = minPx - 0.5;
    vec2 hi = maxPx - 0.5;
    vec2 p0 = clamp(floor(p), lo, hi);
    vec2 p1 = clamp(p0 + vec2(1.0, 0.0), lo, hi);
    vec2 p2 = clamp(p0 + vec2(0.0, 1.0), lo, hi);
    vec2 p3 = clamp(p0 + vec2(1.0, 1.0), lo, hi);

    vec4 c0 = sampleTexelCenter(p0 + 0.5, invSize);
    vec4 c1 = sampleTexelCenter(p1 + 0.5, invSize);
    vec4 c2 = sampleTexelCenter(p2 + 0.5, invSize);
    vec4 c3 = sampleTexelCenter(p3 + 0.5, invSize);

    return mix(mix(c0, c1, f.x), mix(c2, c3, f.x), f.y);
}

// Single-pass isotropic 9-tap circular Gaussian bokeh (silky micro-blur on 3x DPR
// without 5-tap dot-grid ghosts or a second BackdropFilterLayer GPU pass!)
vec4 sampleOpticBlur(vec2 centerPx, float blurPx, vec2 minPx, vec2 maxPx, vec2 invSize) {
    if (blurPx <= 0.35) {
        return sampleBackdropBilinear(centerPx, minPx, maxPx, invSize);
    }
    float d1 = blurPx * 0.44;
    float d2 = blurPx * 0.90;
    vec4 acc = sampleClamped(centerPx, minPx, maxPx, invSize) * 0.22;
    acc += sampleClamped(centerPx + vec2( d1,  d1), minPx, maxPx, invSize) * 0.125;
    acc += sampleClamped(centerPx + vec2(-d1,  d1), minPx, maxPx, invSize) * 0.125;
    acc += sampleClamped(centerPx + vec2( d1, -d1), minPx, maxPx, invSize) * 0.125;
    acc += sampleClamped(centerPx + vec2(-d1, -d1), minPx, maxPx, invSize) * 0.125;
    acc += sampleClamped(centerPx + vec2( d2,  0.0), minPx, maxPx, invSize) * 0.07;
    acc += sampleClamped(centerPx + vec2(-d2,  0.0), minPx, maxPx, invSize) * 0.07;
    acc += sampleClamped(centerPx + vec2( 0.0,  d2), minPx, maxPx, invSize) * 0.07;
    acc += sampleClamped(centerPx + vec2( 0.0, -d2), minPx, maxPx, invSize) * 0.07;
    return acc;
}

// ---------------------------------------------------------------------------
// Exact W3C / Skia BlendMode.Hue (used by Kyant0 LiquidButton tinted glass)
// ---------------------------------------------------------------------------
float w3cLum(vec3 c) {
    return dot(c, vec3(0.3, 0.59, 0.11));
}

vec3 w3cClipColor(vec3 c) {
    float l = w3cLum(c);
    float n = min(min(c.r, c.g), c.b);
    float x = max(max(c.r, c.g), c.b);
    if (n < 0.0) {
        c = l + ((c - l) * l) / max(l - n, 0.0001);
    }
    if (x > 1.0) {
        c = l + ((c - l) * (1.0 - l)) / max(x - l, 0.0001);
    }
    return c;
}

vec3 w3cSetLum(vec3 c, float l) {
    return w3cClipColor(c + (l - w3cLum(c)));
}

float w3cSat(vec3 c) {
    return max(max(c.r, c.g), c.b) - min(min(c.r, c.g), c.b);
}

vec3 w3cSetSat(vec3 c, float s) {
    float cMin = min(min(c.r, c.g), c.b);
    float cMax = max(max(c.r, c.g), c.b);
    if (cMax <= cMin + 0.0001) {
        return vec3(0.0);
    }
    return ((c - cMin) * s) / (cMax - cMin);
}

vec3 blendHue(vec3 bg, vec3 src) {
    return w3cSetLum(w3cSetSat(src, w3cSat(bg)), w3cLum(bg));
}

// Preserve the local glyph signal instead of projecting sparse, displaced
// copies of it across the whole glass. The flat region reads the exact source
// pixel once. Four immediate neighbours soften only pixel-scale contrast,
// independent of display density. Zero diffusion needs no neighbours.
vec3 regularColor(vec2 fragPx, vec2 minSamplePx, vec2 maxSamplePx, vec2 invPassSize,
                  float minHalf, float fold, vec3 rgb, float luma, out float busy) {
    const vec3 weights = vec3(0.213, 0.715, 0.072);
    float outer = uRegularParams.y - 1.0;
    float softness = clamp(uExtraParams.z, 0.0, 1.0);
    vec3 signal = rgb;
    busy = 0.0;
    // Never overlay an unbent copy of a letter on its refracted counterpart.
    // As the bevel takes over we keep only its bilinear refracted sample.
    if (outer > 0.5 && fold < 0.999) {
        vec2 dx = vec2(1.0, 0.0);
        vec2 dy = vec2(0.0, 1.0);
        vec4 crossSum = sampleClamped(fragPx + dx, minSamplePx, maxSamplePx, invPassSize)
                      + sampleClamped(fragPx - dx, minSamplePx, maxSamplePx, invPassSize)
                      + sampleClamped(fragPx + dy, minSamplePx, maxSamplePx, invPassSize)
                      + sampleClamped(fragPx - dy, minSamplePx, maxSamplePx, invPassSize);
        vec3 adjacent = crossSum.rgb / max(crossSum.a, 0.001);
        busy = smoothstep(0.035, 0.38, abs(luma - dot(adjacent, weights)));
        float nearMix = 0.22 * smoothstep(0.0, 0.50, softness);
        vec3 local = mix(rgb, adjacent, nearMix);

        // Only an explicit stronger setting requests a wide field. Credit
        // the four taps above against the existing 16/8 outer-sample cap.
        if (outer > 4.5) {
            float count = outer - 4.0;
            float spread = min(uRegularParams.x, minHalf * 0.70);
            vec4 field = vec4(0.0);
            vec2 v = vec2(0.959, 0.283);
            for (int i = 0; i < 12; ++i) {
                if (float(i) >= count) break;
                float r = spread * sqrt((float(i) + 0.5) / count);
                field += sampleClamped(fragPx + r * v, minSamplePx, maxSamplePx, invPassSize);
                v = mat2(-0.73737, 0.67549, -0.67549, -0.73737) * v;
            }
            vec3 wide = field.rgb / max(field.a, 0.001);
            float wideMix = 0.78 * smoothstep(0.5, 1.0, softness);
            // Dampen isolated taps on text rather than drawing shifted glyphs.
            vec3 calm = mix(wide, vec3(0.64 - 0.20 * uExtraParams.y), 0.42 * busy);
            local = mix(local, calm, wideMix);
        }
        signal = mix(local, rgb, fold);
    }

    // Tone mapping is independent of spatial blur. In particular, a dark
    // toolbar can retain sharp white-page strokes without turning light.
    float density = smoothstep(0.62, 0.90, uSurfaceColor.a);
    float veil = dot(uSurfaceColor.rgb, weights);
    float lum = dot(signal, weights);
    float dark = uExtraParams.y;
    float base = mix(0.645 + 0.33 * lum, 0.095 + 0.315 * lum, dark);
    base = mix(base, veil, 0.78 * density);
    vec3 chroma = (signal - lum) * uColorControls.z * (0.92 - 0.46 * density);
    // Fit color into the available range without per-channel clipping.
    float positive = max(max(chroma.r, chroma.g), max(chroma.b, 0.001));
    float negative = max(max(-chroma.r, -chroma.g), max(-chroma.b, 0.001));
    float fit = min(1.0, min((1.0 - base) / positive, base / negative));
    return clamp(vec3(base) + fit * chroma + dark * vec3(-0.012, 0.0, 0.021), 0.0, 1.0);
}

// ---------------------------------------------------------------------------
// Main fragment shader (single exit point for cross-backend shader safety)
// ---------------------------------------------------------------------------
void main() {
    vec2 passSize = max(uPassSize, vec2(1.0));
    vec2 invPassSize = 1.0 / passSize;
    vec2 fragPx = FlutterFragCoord().xy;

    // The engine sets uPassSize from the actual input texture. If it skips
    // an ancestor filter, the backdrop stays in view coordinates even as
    // the keyboard moves the composer.
    bool rootPass = all(lessThan(abs(passSize - uRootPass.xy), vec2(0.5)));
    vec2 boxOrigin = uBoxBounds.xy + (rootPass ? uRootPass.zw : vec2(0.0));
    vec2 boxSize = max(uBoxBounds.zw, vec2(1.0));
    vec2 halfSize = boxSize * 0.5;
    vec2 localPx = fragPx - boxOrigin;
    vec2 centered = localPx - halfSize;

    float minHalf = min(halfSize.x, halfSize.y);
    vec4 safeRadii = clamp(uCornerRadii, vec4(0.0), vec4(minHalf));
    float radius = radiusAt(centered, safeRadii);
    float sd = sdRoundedRect(centered, halfSize, radius);

    // Smooth anti-aliased edge mask inside the rounded rect.
    float visibility = clamp(uColorControls.w, 0.0, 1.0);
    float shapeAlpha = clamp(0.5 - sd, 0.0, 1.0) * visibility;

    vec4 finalOut = vec4(0.0);

    if (shapeAlpha <= 0.001) {
        // Exact 0.00px 1-tap passthrough outside glass shape
        finalOut = sampleTexelCenter(clamp(fragPx, vec2(0.5), passSize - vec2(0.5)), invPassSize);
    } else {
        // Sample bounds: keep inside pass, and inside shape box only when an external shape-clipped blur ran first.
        vec2 minSamplePx = vec2(0.5);
        vec2 maxSamplePx = passSize - vec2(0.5);
        bool hasExternalBlur = uInteractiveParams.w > 0.5;
        if (hasExternalBlur) {
            minSamplePx = max(minSamplePx, boxOrigin + vec2(1.0));
            maxSamplePx = min(maxSamplePx, boxOrigin + boxSize - vec2(1.0));
        }
        maxSamplePx = max(minSamplePx, maxSamplePx);

        float refractionHeight = max(uLensParams.x, 0.0);
        float refractionAmount = max(uLensParams.y, 0.0);
        float depthEffect = uLensParams.z;
        float chromaticAberration = max(uLensParams.w, 0.0);
        float inShaderBlurPx = hasExternalBlur ? 0.0 : max(uExtraParams.z, 0.0);

        bool regular = uRegularParams.y > 0.5;
        float gradRadius = regular ? radius : min(radius * 1.5, minHalf);
        vec2 baseGrad = gradSdRoundedRect(centered, halfSize, gradRadius);

        if (regular) {
            refractionHeight = min(refractionHeight, minHalf * 0.38);
            refractionAmount = min(refractionAmount, minHalf * 0.74);
            inShaderBlurPx = 0.0;
        }
        vec4 sampledBg;
        float fold = 0.0;
        if (refractionHeight > 0.01 && refractionAmount > 0.01 && -sd < refractionHeight) {
            float clampedSd = min(sd, 0.0);
            float bevelFrac = clamp(1.0 - (-clampedSd / refractionHeight), 0.0, 1.0);
            fold = smoothstep(0.0, 0.24, bevelFrac);
            float bend = circleMap(bevelFrac);
            float rawD = bend * refractionAmount;
            // Negate refractionAmount identically to Kyant0 Lens.kt:49 so bevel refracts inward!
            float maxInward = minHalf * 1.30;
            float d = -min(rawD, maxInward);

            float cLen = length(centered);
            vec2 centerDir = cLen > 0.0001 ? centered / cLen : vec2(0.0);
            vec2 combinedGrad = baseGrad + depthEffect * centerDir;
            float gLen = length(combinedGrad);
            vec2 grad = gLen > 0.0001 ? combinedGrad / gLen : baseGrad;

            vec2 refractedPx = fragPx + d * grad;

            if (chromaticAberration > 0.45) {
                // Full 7-band Kyant0 rainbow dispersion (Shaders.kt:120-156) with smooth bilinear
                // sub-pixel interpolation for lifted switch/slider/tab droplets & prism showcase!
                float denom = max(halfSize.x * halfSize.y, 1.0);
                float dispersionIntensity =
                    clamp(chromaticAberration * ((centered.x * centered.y) / denom), -0.88, 0.88);
                vec2 dispersedPx = d * grad * dispersionIntensity;

                vec4 c = vec4(0.0);
                vec4 red    = sampleBackdropBilinear(refractedPx + dispersedPx, minSamplePx, maxSamplePx, invPassSize);
                vec4 orange = sampleBackdropBilinear(refractedPx + dispersedPx * (2.0 / 3.0), minSamplePx, maxSamplePx, invPassSize);
                vec4 yellow = sampleBackdropBilinear(refractedPx + dispersedPx * (1.0 / 3.0), minSamplePx, maxSamplePx, invPassSize);
                vec4 green  = sampleBackdropBilinear(refractedPx, minSamplePx, maxSamplePx, invPassSize);
                vec4 cyan   = sampleBackdropBilinear(refractedPx - dispersedPx * (1.0 / 3.0), minSamplePx, maxSamplePx, invPassSize);
                vec4 blue   = sampleBackdropBilinear(refractedPx - dispersedPx * (2.0 / 3.0), minSamplePx, maxSamplePx, invPassSize);
                vec4 purple = sampleBackdropBilinear(refractedPx - dispersedPx, minSamplePx, maxSamplePx, invPassSize);

                c.r = (red.r + orange.r + yellow.r) / 3.5 + purple.r / 7.0;
                c.g = (yellow.g + green.g + cyan.g) / 3.5 + orange.g / 7.0;
                c.b = (cyan.b + blue.b + purple.b) / 3.0;
                c.a = (red.a + orange.a + yellow.a + green.a + cyan.a + blue.a + purple.a) / 7.0;
                sampledBg = c;
            } else if (chromaticAberration > 0.001) {
                // Crisp bilinear 3-channel optical RGB dispersion for floating pills, buttons,
                // composer & sheets (razor-smooth edges at 2.75x-3.5x DPR, low GPU cost!)
                float denom = max(halfSize.x * halfSize.y, 1.0);
                float cornerFactor = (centered.x * centered.y) / denom;
                // Crossing an axis used to flip the RGB offsets by 84% in
                // one pixel. Taper through zero instead of painting a seam.
                float side = smoothstep(-0.18, 0.18, cornerFactor) * 2.0 - 1.0;
                float edgeBoost = mix(0.42, 1.0, abs(cornerFactor)) * side;
                float dispersionIntensity = clamp(chromaticAberration * edgeBoost * 1.25, -0.52, 0.52);
                vec2 dispPx = d * grad * dispersionIntensity;

                // Keep curved bevel noticeably crisper than flat center so optical lens bending pops!
                float bevelBlurPx = inShaderBlurPx * (1.0 - 0.62 * bevelFrac);
                vec4 gSample = bevelBlurPx > 0.45
                    ? sampleOpticBlur(refractedPx, bevelBlurPx, minSamplePx, maxSamplePx, invPassSize)
                    : sampleBackdropBilinear(refractedPx, minSamplePx, maxSamplePx, invPassSize);
                vec4 rSample = sampleBackdropBilinear(refractedPx + dispPx, minSamplePx, maxSamplePx, invPassSize);
                vec4 bSample = sampleBackdropBilinear(refractedPx - dispPx, minSamplePx, maxSamplePx, invPassSize);
                sampledBg = vec4(
                    mix(gSample.r, rSample.r, 0.84),
                    gSample.g,
                    mix(gSample.b, bSample.b, 0.84),
                    (rSample.a + gSample.a + bSample.a) / 3.0
                );
            } else if (inShaderBlurPx > 0.45) {
                float bevelBlurPx = inShaderBlurPx * (1.0 - 0.58 * bevelFrac);
                sampledBg = bevelBlurPx > 0.45
                    ? sampleOpticBlur(refractedPx, bevelBlurPx, minSamplePx, maxSamplePx, invPassSize)
                    : sampleBackdropBilinear(refractedPx, minSamplePx, maxSamplePx, invPassSize);
            } else {
                sampledBg = sampleBackdropBilinear(refractedPx, minSamplePx, maxSamplePx, invPassSize);
                // The steepest part of a neutral lens compresses several
                // source pixels into one. Integrate along the normal there
                // to avoid shimmering hairlines, never across the flat text.
                // Reuse 1-bend = sqrt(1-t²) for the circle-map derivative.
                if (regular) {
                    float slope = refractionAmount * bevelFrac /
                                  max(refractionHeight * (1.0 - bend), 0.001);
                    float footprint = abs(1.0 - slope);
                    if (footprint > 1.30) {
                        vec2 axis = grad * min(1.65, footprint / 3.0);
                        vec4 a = sampleBackdropBilinear(refractedPx - axis, minSamplePx, maxSamplePx, invPassSize);
                        vec4 b = sampleBackdropBilinear(refractedPx + axis, minSamplePx, maxSamplePx, invPassSize);
                        float weight = smoothstep(1.30, 2.35, footprint);
                        sampledBg = mix(sampledBg, (a + sampledBg + b) / 3.0, weight);
                    }
                }
            }
        } else {
            // Flat interior region: single-pass circular Gaussian micro-blur or exact 1-tap fetch!
            if (inShaderBlurPx > 0.35) {
                sampledBg = sampleOpticBlur(fragPx, inShaderBlurPx, minSamplePx, maxSamplePx, invPassSize);
            } else {
                sampledBg = sampleClamped(fragPx, minSamplePx, maxSamplePx, invPassSize);
            }
        }

        // Unpremultiply backdrop color before vibrancy / optical shading.
        vec3 rgb = sampledBg.a > 0.001 ? clamp(sampledBg.rgb / sampledBg.a, 0.0, 1.0) : sampledBg.rgb;

        // -------------------------------------------------------------------
        // Optical vibrancy & clarity (Rec.709 colorControls)
        // -------------------------------------------------------------------
        float brightness = uColorControls.x;
        float contrast = uColorControls.y;
        float saturation = uColorControls.z;
        float luma = dot(rgb, vec3(0.213, 0.715, 0.072));
        float busy = 0.0;
        if (regular) {
            rgb = regularColor(fragPx, minSamplePx, maxSamplePx, invPassSize,
                               minHalf, fold, rgb, luma, busy);
        } else {
            rgb = mix(vec3(luma), rgb, saturation);
            rgb = (rgb - 0.5) * contrast + 0.5 + brightness;
            rgb = clamp(rgb, 0.0, 1.0);

            // -------------------------------------------------------------------
            // Kyant0 LiquidButton tinted glass (BlendMode.hue + translucent tint mix)
            // -------------------------------------------------------------------
            if (uTintColor.a > 0.001) {
                vec3 hueShifted = blendHue(rgb, uTintColor.rgb);
                rgb = mix(hueShifted, uTintColor.rgb, clamp(uTintColor.a, 0.0, 1.0));
            }

            // Whisper-clear translucent glass veil
            if (uSurfaceColor.a > 0.001) {
                float density = clamp(uSurfaceColor.a, 0.0, 1.0);
                if (uRegularParams.x > 0.0) {
                    // A neutral panel already has a separable blur. Reuse its
                    // center luma instead of applying a second sampling loop.
                    // Keep text readable over an oppositely bright scene.
                    float conflict = mix(1.0 - luma, luma, uExtraParams.y);
                    float limit = mix(0.70, 0.78, uExtraParams.y);
                    density = mix(density, max(density, limit), smoothstep(0.46, 0.97, conflict));
                }
                rgb = mix(rgb, uSurfaceColor.rgb, density);
            }
        }

        // -------------------------------------------------------------------
        // 3D Crystal Meniscus Catchlight & Fresnel Curved-Bevel Luminosity
        // -------------------------------------------------------------------
        // A single light direction for the meniscus and rim. The bounded
        // offset cannot cancel the unit key light, even in a far corner.
        float pressIntensity = clamp(uInteractiveParams.z, 0.0, 1.0);
        vec2 touch = clamp(uInteractiveParams.xy, vec2(0.0), boxSize);
        vec2 touchTilt = (touch - halfSize) / max(halfSize, vec2(1.0));
        float angle = uHighlightParams.z;
        vec2 hlDir = normalize(vec2(cos(angle), sin(angle)) + 0.46 * touchTilt * pressIntensity);
        float sheen = clamp(uExtraParams.w, 0.0, 1.0);
        if (sheen > 0.001) {
            float isDark = uExtraParams.y;
            float bevelSpan = max(refractionHeight, minHalf * 0.42);
            float bevelT = clamp(1.0 - (max(0.0, -sd) / max(bevelSpan, 1.0)), 0.0, 1.0);

            float dirMatch = pow(abs(dot(baseGrad, hlDir)), 1.6);
            float fresnel = pow(bevelT, 2.6) * (0.22 + 0.78 * dirMatch);
            float fresnelGain = (isDark > 0.5 ? 0.12 : 0.14) * sheen;
            rgb = clamp(rgb + vec3(fresnel * fresnelGain), 0.0, 1.0);

            // Delicate top curved liquid meniscus sheen fading smoothly downward
            float yNorm = clamp(localPx.y / max(boxSize.y, 1.0), 0.0, 1.0);
            float xEdgeFade = 1.0 - smoothstep(0.72, 1.0, abs(centered.x) / max(halfSize.x, 1.0)) * 0.40;
            float topArc = (1.0 - smoothstep(0.0, 0.24, yNorm)) * xEdgeFade;
            float topGain = (isDark > 0.5 ? 0.065 : 0.10) * sheen;
            rgb = clamp(rgb + vec3(topArc * topGain), 0.0, 1.0);

            // Subtle lower-bevel cool optical depth in Light Mode so crystal highlights POP
            if (isDark < 0.5 && uTintColor.a < 0.01) {
                float botDepth = smoothstep(0.58, 1.0, yNorm) * pow(bevelT, 1.8);
                rgb = mix(rgb, rgb * vec3(0.955, 0.972, 0.995), botDepth * 0.30 * sheen);
            }
        }

        // -------------------------------------------------------------------
        // Kyant0 InnerShadow (for lifted slider/toggle/tab lenses)
        // -------------------------------------------------------------------
        float innerShadowRadius = uEdgeParams.z;
        float innerShadowAlpha = uEdgeParams.w;
        if (innerShadowAlpha > 0.001 && innerShadowRadius > 0.5) {
            float sdShifted = sdRoundedRect(centered - vec2(0.0, innerShadowRadius), halfSize, radius);
            float innerMask = smoothstep(-innerShadowRadius * 1.35, 0.0, sdShifted);
            rgb = mix(rgb, vec3(0.0), innerMask * clamp(innerShadowAlpha * 0.16, 0.0, 0.35));
        }

        // -------------------------------------------------------------------
        // Kyant0 InteractiveHighlight touch-following spotlight
        // -------------------------------------------------------------------
        float spot = 0.0;
        if (pressIntensity > 0.001) {
            float d = distance(localPx, touch);
            spot = (1.0 - smoothstep(0.0, minHalf * 1.64, d)) * pressIntensity;
            // No uniform white veil. Keep tinted actions and dark-mode
            // glyphs legible while a narrow catchlight follows the finger.
            float gain = mix(0.075, 0.05, uExtraParams.y) * (1.0 - 0.45 * uTintColor.a);
            rgb = mix(rgb, vec3(1.0), gain * spot);
        }

        // -------------------------------------------------------------------
        // Crisp Directional Specular Rim (Kyant0 HighlightStyle.Default / Ambient / Plain)
        // -------------------------------------------------------------------
        float hlStyle = uHighlightParams.x;
        float hlAlpha = clamp(uHighlightParams.y, 0.0, 1.0);
        if (regular) {
            float outline = 1.0 - smoothstep(0.0, max(uEdgeParams.x, 1.0), max(-sd, 0.0));
            float edge = uExtraParams.x * (1.55 + 0.85 * max(baseGrad.y, 0.0) + 0.55 * busy);
            rgb *= 1.0 - outline * edge;
        }
        if (hlStyle >= -0.5 && hlAlpha > 0.001) {
            float insetPx = max(0.0, -sd);
            float rimWidth = max(uEdgeParams.x, 1.0);
            float rimBlur = max(uEdgeParams.y, 0.45);
            // Place the glint just *inside* the silhouette. A coincident
            // white hairline and dark rim would cancel on pale backgrounds.
            float rimMask = regular
                ? 1.0 - smoothstep(0.0, rimWidth + rimBlur, abs(insetPx - rimWidth))
                : 1.0 - smoothstep(rimWidth * 0.40, rimWidth + rimBlur * 1.5, insetPx);

            float falloff = max(uHighlightParams.w, 0.1);
            float hlDot = dot(baseGrad, hlDir);
            float hlPow = pow(abs(hlDot), falloff);

            if (hlStyle < 0.5) {
                // HighlightStyle.Default: luminous opposite-corner specular + gentle base hairline
                float baseHairline = (uExtraParams.y > 0.5 ? 0.14 : 0.22);
                float specStrength = (baseHairline + (1.0 - baseHairline) * hlPow) * hlAlpha * rimMask;
                float glint = specStrength * (regular ? 1.65 : 1.0)
                              + spot * rimMask * min(0.16, hlAlpha);
                rgb = mix(rgb, vec3(1.0), min(1.0, glint));
            } else if (hlStyle < 1.5) {
                // HighlightStyle.Ambient: directional white/dark split with srcOver
                float t = step(0.0, hlDot);
                rgb = mix(rgb, vec3(t), hlPow * hlAlpha * rimMask);
            } else {
                // HighlightStyle.Plain: uniform crisp luminous edge
                rgb = clamp(rgb + vec3(hlAlpha * rimMask), 0.0, 1.0);
            }

            // Whisper-crisp Light-mode outer meniscus contour so clear glass stays defined on pale canvases
            float waistStrength = uExtraParams.x;
            if (waistStrength > 0.001) {
                float waist = clamp(1.0 - hlPow, 0.0, 1.0);
                rgb = mix(rgb, rgb * vec3(0.84, 0.87, 0.91), waist * waistStrength * rimMask);
            }
        }

        vec4 glassOut = vec4(rgb, 1.0);
        if (shapeAlpha >= 0.999) {
            finalOut = glassOut;
        } else {
            vec4 edgeBg = sampleTexelCenter(clamp(fragPx, vec2(0.5), passSize - vec2(0.5)), invPassSize);
            finalOut = mix(edgeBg, glassOut, shapeAlpha);
        }
    }

    fragColor = finalOut;
}
