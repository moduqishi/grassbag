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

// IPR Common.glsl: degree-9 minimax Gaussian shadow falloff (0.5 * (1 - erf(z) / erf(2)))
float gaussianShadowFalloff(float z) {
    float clamped = clamp(z, -2.0, 2.0);
    float z2 = clamped * clamped;
    float poly = (((-0.0005269 * z2 + 0.0076296) * z2 - 0.0482727) * z2 + 0.1836938) * z2 - 0.565899;
    return clamp(0.5 + clamped * poly, 0.0, 1.0);
}

// IPR Glass.glsl: Rec.709 luminance compression with chroma preservation (+30% saturation boost
// as luminance compresses) so luminous highlights never wash out into flat chalky white.
vec3 applyLuminanceCompression(vec3 c, float complement) {
    float luma = dot(c, vec3(0.2126, 0.7152, 0.0722));
    float scale = clamp(1.0 - luma * complement, 0.0, 1.0);
    return mix(vec3(scale * luma), vec3(scale) * c, 1.0 + 0.30 * (1.0 - scale));
}

// IPR SDFEffect.glsl: rational highlight bias response (lobe / ((1 - lobe) * bias + 1))
float applyHighlightBias(float lobe, float bias) {
    return lobe / max((1.0 - lobe) * bias + 1.0, 0.0001);
}

// UiUi GlassLayers.cpp highlightVibrancy matrix (luminanceGain=0.912, chromaGain=1.1765, bias=0.147):
// lifts specular & diffuse rim catchlights vibrantly with underlying backdrop color instead of
// painting a flat white sticker outline.
vec3 applyHighlightVibrancy(vec3 rgb, float strength, float isDark) {
    float s = clamp(strength, 0.0, 1.0);
    if (s <= 0.0005) return rgb;
    float luma = dot(rgb, vec3(0.2126, 0.7152, 0.0722));
    vec3 vibrant = vec3(0.912 * luma + (isDark > 0.5 ? 0.165 : 0.195)) + (rgb - luma) * 1.1765;
    vec3 crystal = mix(clamp(vibrant, 0.0, 1.0), vec3(1.0), isDark > 0.5 ? 0.38 : 0.54);
    return mix(rgb, crystal, s);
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

        // IPR SDFElement.glsl: blend elliptical radial normal (gradientOvalization) so optical
        // refraction and Key+Fill specular highlights sweep continuously around corners with
        // zero flat-to-corner facet creases!
        vec2 ellipse = vec2(centered.x, halfSize.x * centered.y / max(halfSize.y, 1.0));
        float ellipseLen = length(ellipse);
        vec2 radialDir = ellipseLen > 0.0001 ? ellipse / ellipseLen : baseGrad;
        float ovalWeight = regular ? 0.28 : (depthEffect > 0.5 ? 0.26 : 0.18);
        vec2 opticalGrad = normalize(mix(baseGrad, radialDir, ovalWeight));

        if (regular) {
            refractionHeight = min(refractionHeight, minHalf * 0.38);
            refractionAmount = min(refractionAmount, minHalf * 0.74);
            inShaderBlurPx = 0.0;
        }
        vec4 sampledBg;
        float fold = 0.0;
        if (refractionHeight > 0.01 && refractionAmount > 0.01 && -sd < refractionHeight) {
            float clampedSd = min(sd, 0.0);
            float bevelDepth = -clampedSd;
            float bevelFrac = clamp(1.0 - (bevelDepth / refractionHeight), 0.0, 1.0);
            fold = smoothstep(0.0, 0.24, bevelFrac);
            // Smooth out the vertical tangent singularity at bevelFrac -> 1.0 (0.965 cap)
            // so curved bevel refraction flows smoothly like blown glass without pinching.
            float bend = circleMap(bevelFrac * (regular ? 1.0 : 0.965));
            float rawD = bend * refractionAmount;
            // Negate refractionAmount identically to IPR innerRefractionAmount < 0 (inward pull).
            float maxInward = minHalf * 1.18;
            float d = -min(rawD, maxInward);

            float cLen = length(centered);
            vec2 centerDir = cLen > 0.0001 ? centered / cLen : vec2(0.0);
            vec2 combinedGrad = opticalGrad + depthEffect * 0.65 * centerDir;
            float gLen = length(combinedGrad);
            vec2 grad = gLen > 0.0001 ? combinedGrad / gLen : opticalGrad;

            vec2 refractedPx = fragPx + d * grad;

            if (chromaticAberration > 0.45) {
                // IPR Glass.glsl: symmetric 7-tap triangular spectral dispersion (R=max(0,s),
                // G=1-|s|, B=max(0,-s)) concentrated smoothly in the curved lens bevel!
                float denom = max(halfSize.x * halfSize.y, 1.0);
                float cornerMask = mix(0.45, 1.0, abs((centered.x * centered.y) / denom));
                float dispScale = clamp(chromaticAberration * cornerMask * 0.62, 0.0, 0.72);
                vec2 dispersedPx = d * grad * dispScale;

                vec3 accumRGB = vec3(0.0);
                float accumAlpha = 0.0;
                for (int tap = -3; tap <= 3; ++tap) {
                    float sTap = float(tap) * (1.0 / 3.0);
                    vec4 tapSample = sampleBackdropBilinear(
                        refractedPx + sTap * dispersedPx,
                        minSamplePx,
                        maxSamplePx,
                        invPassSize
                    );
                    vec3 straight = tapSample.a > 0.001 ? tapSample.rgb / tapSample.a : tapSample.rgb;
                    float wR = max(0.0, sTap);
                    float wG = 1.0 - abs(sTap);
                    float wB = max(0.0, -sTap);
                    accumRGB += vec3(wR * straight.r, wG * straight.g, wB * straight.b);
                    accumAlpha += tapSample.a;
                }
                float meanA = accumAlpha * (1.0 / 7.0);
                vec3 specRGB = accumRGB * vec3(0.5, 1.0 / 3.0, 0.5);
                sampledBg = vec4(specRGB * meanA, meanA);
            } else if (chromaticAberration > 0.001) {
                // Restrained, bevel-tapered 3-channel optical prism (zero harsh magenta/green stripes
                // on straight edges; clean jewel-like prismatic edge sparkle on curved corners!)
                float denom = max(halfSize.x * halfSize.y, 1.0);
                float cornerFactor = (centered.x * centered.y) / denom;
                float side = smoothstep(-0.22, 0.22, cornerFactor) * 2.0 - 1.0;
                float edgeBoost = mix(0.24, 1.0, smoothstep(0.0, 0.55, abs(cornerFactor))) * side;
                float bevelTaper = bevelFrac * bevelFrac;
                float dispersionIntensity = clamp(chromaticAberration * edgeBoost * bevelTaper * 0.85, -0.34, 0.34);
                vec2 dispPx = d * grad * dispersionIntensity;

                // Keep curved bevel noticeably crisper than flat center (IPR evaluateLayeredBlurRadius)
                float bevelBlurPx = inShaderBlurPx * (1.0 - 0.72 * bevelFrac);
                vec4 gSample = bevelBlurPx > 0.45
                    ? sampleOpticBlur(refractedPx, bevelBlurPx, minSamplePx, maxSamplePx, invPassSize)
                    : sampleBackdropBilinear(refractedPx, minSamplePx, maxSamplePx, invPassSize);
                vec4 rSample = sampleBackdropBilinear(refractedPx + dispPx, minSamplePx, maxSamplePx, invPassSize);
                vec4 bSample = sampleBackdropBilinear(refractedPx - dispPx, minSamplePx, maxSamplePx, invPassSize);
                sampledBg = vec4(
                    mix(gSample.r, rSample.r, 0.74),
                    gSample.g,
                    mix(gSample.b, bSample.b, 0.74),
                    (rSample.a + gSample.a + bSample.a) / 3.0
                );
            } else if (inShaderBlurPx > 0.45) {
                float bevelBlurPx = inShaderBlurPx * (1.0 - 0.68 * bevelFrac);
                sampledBg = bevelBlurPx > 0.45
                    ? sampleOpticBlur(refractedPx, bevelBlurPx, minSamplePx, maxSamplePx, invPassSize)
                    : sampleBackdropBilinear(refractedPx, minSamplePx, maxSamplePx, invPassSize);
            } else {
                sampledBg = sampleBackdropBilinear(refractedPx, minSamplePx, maxSamplePx, invPassSize);
                // Smooth steep bevel compression on neutral Regular chrome without touching flat body.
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

            // IPR Glass.glsl outerRefraction: secondary outward refracted ray right along the
            // outer contour rim (1.8..5.2px), recreating Apple's crisp crystalline glass edge wrap!
            float outerBand = clamp(refractionHeight * 0.28, 1.8, 5.2);
            if (!hasExternalBlur && bevelDepth < outerBand) {
                float outerMix = clamp(1.0 - bevelDepth / outerBand, 0.0, 1.0);
                float outerBend = circleMap(outerMix * 0.94);
                float outerAmount = min(refractionAmount * (regular ? 0.36 : 0.54), minHalf * 0.58);
                vec2 outerPx = fragPx + (outerBend * outerAmount) * opticalGrad;
                vec4 outerSample = sampleBackdropBilinear(outerPx, minSamplePx, maxSamplePx, invPassSize);
                float outerOpacity = regular ? 0.34 : 0.48;
                sampledBg = mix(sampledBg, outerSample, outerMix * outerMix * outerOpacity);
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
        // Optical vibrancy & clarity (IPR Rec.709 luminance compression + colorControls)
        // -------------------------------------------------------------------
        float brightness = uColorControls.x;
        float contrast = uColorControls.y;
        float saturation = uColorControls.z;
        float luma = dot(rgb, vec3(0.2126, 0.7152, 0.0722));
        float busy = 0.0;
        if (regular) {
            rgb = regularColor(fragPx, minSamplePx, maxSamplePx, invPassSize,
                               minHalf, fold, rgb, luma, busy);
        } else {
            // UiUi GlassMaterialProvider faceMaxLuminance compression (light=0.94 -> comp 0.06,
            // dark=0.60 -> comp 0.16 on untinted crystal panels) keeps bright highlights vibrant.
            if (uTintColor.a < 0.01) {
                float lumaComp = uExtraParams.y > 0.5 ? 0.14 : 0.06;
                rgb = applyLuminanceCompression(rgb, lumaComp);
                luma = dot(rgb, vec3(0.2126, 0.7152, 0.0722));
            }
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
        // IPR Dual-Light Diffuse Key+Fill Inner Bevel Wrap & Curved Meniscus
        // -------------------------------------------------------------------
        // A single light direction for the meniscus and rim. The bounded
        // offset cannot cancel the unit key light, even in a far corner.
        float pressIntensity = clamp(uInteractiveParams.z, 0.0, 1.0);
        vec2 touch = clamp(uInteractiveParams.xy, vec2(0.0), boxSize);
        vec2 touchTilt = (touch - halfSize) / max(halfSize, vec2(1.0));
        float angle = uHighlightParams.z;
        // Key light points toward top-left (-cos, -sin in screen coords) so top-left bevel
        // catches the primary Key lobe and bottom-right catches the secondary Fill lobe!
        vec2 hlDir = normalize(vec2(-cos(angle), -sin(angle)) + 0.42 * touchTilt * pressIntensity);
        float isDark = uExtraParams.y;
        float sheen = clamp(uExtraParams.w, 0.0, 1.0);
        float insetPx = max(0.0, -sd);
        if (sheen > 0.001) {
            // UiUi GlassLayers.cpp diffuse Key+Fill wrap (diffuseHeightScale=8, diffuseAmountScale=0.15):
            // wide silky directional crystal glow along the inner bevel.
            float rimUnit = max(uEdgeParams.x, 1.0);
            float diffuseHeight = clamp(rimUnit * 8.5, 5.0, minHalf * 0.48);
            if (insetPx < diffuseHeight) {
                float radialT = 1.0 - clamp(insetPx / diffuseHeight, 0.0, 1.0);
                float radialSoft = radialT * radialT;
                float align = dot(opticalGrad, hlDir);
                // Wider diffuse angular spread (~110 deg -> cos ~ -0.34)
                float keyDiff = clamp((align + 0.30) / 1.30, 0.0, 1.0);
                float fillDiff = clamp((-align + 0.24) / 1.24, 0.0, 1.0) * 0.72;
                float diffLobe = (applyHighlightBias(keyDiff * radialSoft, 0.78)
                                + applyHighlightBias(fillDiff * radialSoft, 1.08));
                float tintBoost = uTintColor.a > 0.05 ? 1.35 : 1.0;
                float diffGain = (regular ? (isDark > 0.5 ? 0.36 : 0.30) : (isDark > 0.5 ? 0.34 : 0.34)) * sheen * tintBoost;
                rgb = applyHighlightVibrancy(rgb, diffLobe * diffGain, isDark);
            }

            // Delicate top curved liquid meniscus sheen fading smoothly downward (non-regular)
            if (!regular) {
                float yNorm = clamp(localPx.y / max(boxSize.y, 1.0), 0.0, 1.0);
                float xEdgeFade = 1.0 - smoothstep(0.72, 1.0, abs(centered.x) / max(halfSize.x, 1.0)) * 0.32;
                float topArc = (1.0 - smoothstep(0.0, 0.26, yNorm)) * xEdgeFade;
                float topGain = (isDark > 0.5 ? 0.085 : 0.11) * sheen * (uTintColor.a > 0.05 ? 1.45 : 1.0);
                rgb = applyHighlightVibrancy(rgb, topArc * topGain, isDark);

                // Subtle lower-bevel cool optical depth in Light Mode so crystal highlights POP
                if (isDark < 0.5 && uTintColor.a < 0.01) {
                    float bevelSpan = max(refractionHeight, minHalf * 0.36);
                    float bevelT = clamp(1.0 - (insetPx / max(bevelSpan, 1.0)), 0.0, 1.0);
                    float botDepth = smoothstep(0.56, 1.0, yNorm) * pow(bevelT, 1.75);
                    rgb = mix(rgb, rgb * vec3(0.935, 0.958, 0.992), botDepth * 0.34 * sheen);
                }
            }
        }

        // -------------------------------------------------------------------
        // IPR Analytic Inner Ring Shadow (Glass.glsl evaluateRingShadow)
        // -------------------------------------------------------------------
        float innerShadowRadius = uEdgeParams.z;
        float innerShadowAlpha = uEdgeParams.w;
        if (innerShadowAlpha > 0.001 && innerShadowRadius > 0.5) {
            float sdShifted = sdRoundedRect(centered - vec2(0.0, innerShadowRadius * 0.85), halfSize, radius);
            float invR = 1.0 / max(innerShadowRadius, 1.0);
            float r0 = sdShifted * invR;
            float r1 = r0 + 1.15;
            float band = clamp(
                gaussianShadowFalloff(r0 * 0.70710678) - gaussianShadowFalloff(r1 * 0.70710678),
                0.0,
                1.0
            );
            float ringStrength = clamp(innerShadowAlpha * (isDark > 0.5 ? 0.24 : 0.16), 0.0, 0.38);
            rgb = mix(rgb, vec3(0.0), band * ringStrength);
        } else if (sheen > 0.10 && minHalf >= 12.0) {
            // UiUi Regular/Clear subtle analytic ring shadow (ringShadowOpacity ~ 0.045..0.06)
            float ringR = max(uEdgeParams.x * 3.8, 3.0);
            float sdRing = sdRoundedRect(centered - vec2(0.0, ringR * 0.75), halfSize, radius);
            float r0 = sdRing / ringR;
            float r1 = r0 + 0.85;
            float band = clamp(
                gaussianShadowFalloff(r0 * 0.70710678) - gaussianShadowFalloff(r1 * 0.70710678),
                0.0,
                1.0
            );
            float subtleRing = band * (isDark > 0.5 ? 0.055 : 0.048) * sheen * (1.0 - smoothstep(0.0, minHalf * 0.65, insetPx));
            rgb *= (1.0 - subtleRing);
        }

        // -------------------------------------------------------------------
        // UiUi FlexInteraction Vibrant Touch-Following Spotlight (littleGlow + bigGlow)
        // -------------------------------------------------------------------
        float spot = 0.0;
        if (pressIntensity > 0.001) {
            float dTouch = distance(localPx, touch);
            float glowRadius = min(minHalf * 1.75, max(minHalf * 1.35, 52.0));
            // Smooth Gaussian falloff matching UiUi GlowCoverage
            float normD = dTouch / max(glowRadius, 1.0);
            spot = exp(-normD * normD * 1.85) * (1.0 - smoothstep(0.88, 1.28, normD)) * pressIntensity;
            if (regular) {
                // Keep Regular touch spotlight strictly local to protect full-width text contrast.
                float gain = mix(0.14, 0.075, isDark);
                vec3 litRgb = applyHighlightVibrancy(rgb, gain * spot * 1.55, isDark);
                rgb = mix(rgb, litRgb, clamp(spot, 0.0, 1.0));
            } else {
                // Non-regular buttons & lenses get UiUi's dual bigGlow + vibrant littleGlow!
                float tintAtten = 1.0 - 0.25 * uTintColor.a;
                // 1) bigGlow: subtle vibrant whole-surface lift (saturation 1.22 + luminous lift)
                float bgLuma = dot(rgb, vec3(0.2126, 0.7152, 0.0722));
                vec3 bigLit = clamp(vec3(bgLuma + (isDark > 0.5 ? 0.075 : 0.085)) + (rgb - bgLuma) * 1.22, 0.0, 1.0);
                rgb = mix(rgb, bigLit, 0.55 * pressIntensity * tintAtten);
                // 2) littleGlow: concentrated vibrant crystal pearlescent bloom centered on finger
                vec3 spotLit = applyHighlightVibrancy(rgb, (isDark > 0.5 ? 0.72 : 0.78) * tintAtten, isDark);
                spotLit = mix(spotLit, vec3(1.0), (isDark > 0.5 ? 0.16 : 0.24) * spot * tintAtten);
                rgb = mix(rgb, spotLit, clamp(spot * 0.88, 0.0, 0.92));
            }
        }

        // -------------------------------------------------------------------
        // IPR Dual-Lobe Key + Fill Specular Rim Highlight (SDFEffect.glsl + GlassLayers.cpp)
        // -------------------------------------------------------------------
        float hlStyle = uHighlightParams.x;
        float hlAlpha = clamp(uHighlightParams.y, 0.0, 1.0);
        if (regular) {
            // Whisper-fine outer optical contour separation (never a harsh dark wireframe)
            float outline = 1.0 - smoothstep(0.0, max(uEdgeParams.x * 0.95, 1.0), insetPx);
            float edge = uExtraParams.x * (0.64 + 0.42 * max(baseGrad.y, 0.0) + 0.34 * busy);
            rgb *= 1.0 - outline * edge;
        }
        if (hlStyle >= -0.5 && hlAlpha > 0.001) {
            float rimWidth = max(uEdgeParams.x, 1.0);
            float rimBlur = max(uEdgeParams.y, 0.45);
            // Smooth radial bevel envelope (curvature = 0.75 from UiUi makeHighlight())
            float rimHeight = rimWidth * (regular ? 1.75 : 1.90) + rimBlur;
            float rimT = clamp(insetPx / max(rimHeight, 1.0), 0.0, 1.0);
            float rimRadial = mix(1.0, 1.0 - rimT, 0.75);
            float rimMask = regular
                ? (1.0 - smoothstep(0.0, rimWidth * 1.25 + rimBlur, abs(insetPx - rimWidth * 0.78))) * rimRadial
                : (1.0 - smoothstep(rimWidth * 0.25, rimHeight + rimBlur * 0.85, insetPx)) * rimRadial;

            // UiUi highlightSpread: 80 deg (cos=0.174) for compact pills, 90 deg (cos=0.0) for large sheets
            float spreadT = clamp((minHalf * 2.0 - 96.0) / 96.0, 0.0, 1.0);
            float cosSpread = mix(0.15, 0.0, spreadT);
            float invSpread = 1.0 / max(1.0 - cosSpread, 0.001);
            float falloff = max(uHighlightParams.w, 0.1);
            float align = dot(opticalGrad, hlDir);

            // Key light (primary top-left, crisp & bright) + Fill light (opposite bottom-right, softer)
            float rawKey = clamp((align - cosSpread) * invSpread, 0.0, 1.0);
            float rawFill = clamp((-align - cosSpread * 0.85) * invSpread, 0.0, 1.0);
            float keyLobe = applyHighlightBias(pow(max(rawKey, 0.0001), max(falloff * 0.72, 0.52)), 0.58);
            float fillLobe = applyHighlightBias(pow(max(rawFill, 0.0001), max(falloff * 0.82, 0.58)), 0.85) * 0.76;
            float dualLobe = clamp(keyLobe + fillLobe, 0.0, 1.0);

            if (hlStyle < 0.5) {
                // IPR Key+Fill Vibrant Specular Rim: continuous crystalline hairline + dual directional catchlights!
                float baseHairline = isDark > 0.5 ? 0.18 : 0.24;
                float regularBoost = regular ? (isDark > 0.5 ? 5.2 : 4.2) : 1.08;
                float specStrength = (baseHairline + (1.0 - baseHairline) * dualLobe) * hlAlpha * regularBoost * rimMask;
                float pressRimBoost = spot * rimMask * (regular ? 0.42 : 0.55);
                float totalGlint = clamp(specStrength + pressRimBoost, 0.0, 0.98);
                rgb = applyHighlightVibrancy(rgb, totalGlint, isDark);
                // Crisp platinum/crystal peak core glint right on the Key light crest & Fill echo
                float keyCrest = clamp((keyLobe * keyLobe + fillLobe * fillLobe * 0.45) * hlAlpha * (regular ? 3.2 : 0.82) * rimMask, 0.0, isDark > 0.5 ? 0.82 : 0.88);
                rgb = mix(rgb, vec3(1.0), keyCrest);
            } else if (hlStyle < 1.5) {
                // HighlightStyle.Ambient: directional bright Key / cool-shaded Fill split (lifted lenses)
                float keyAmt = keyLobe * hlAlpha * rimMask;
                float fillAmt = fillLobe * hlAlpha * rimMask * 0.42;
                rgb = applyHighlightVibrancy(rgb, keyAmt * 1.25, isDark);
                rgb = mix(rgb, vec3(1.0), clamp(keyAmt * 0.65, 0.0, 0.80));
                rgb = mix(rgb, rgb * vec3(0.74, 0.78, 0.84), clamp(fillAmt, 0.0, 0.42));
            } else {
                // HighlightStyle.Plain: uniform crisp vibrant crystal edge
                rgb = applyHighlightVibrancy(rgb, hlAlpha * rimMask, isDark);
            }

            // Whisper-crisp Light-mode outer meniscus contour at perpendicular waist (never muddy)
            float waistStrength = uExtraParams.x;
            if (waistStrength > 0.001 && !regular) {
                float waist = clamp(1.0 - dualLobe, 0.0, 1.0);
                rgb = mix(rgb, rgb * vec3(0.86, 0.89, 0.94), waist * waistStrength * 0.80 * rimMask);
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
