// GrassBag Web & Non-Impeller Full Android-Parity Liquid Glass Optical Shader.
//
// 1:1 optical port of GrassBag's Android Impeller Kyant0 engine (`kyant_liquid_glass.frag`)
// designed to execute natively on WebGL2 (SkWasm / CanvasKit) and Skia (`flutter test`)
// via `ui.FragmentProgram` + live backdrop texture sampling (`setImageSampler`):
// - Exact Apple WWDC25 Continuous Superellipse SDF & analytical gradient
// - Curved bevel lens refraction with `circleMap` & `depthEffect` (inward optical bend)
// - Adaptive chromatic dispersion: fast 3-channel RGB prism on chrome, full 7-band
//   Kyant0 rainbow dispersion on lifted droplet lenses & prism showcase
// - Single-pass isotropic circular Gaussian bokeh (9-tap micro-blur / 13-tap sheet bokeh)
// - Android Regular tone-mapping (`regularColor`) + Clear/Tinted Rec.709 vibrancy
// - Exact W3C `BlendMode.hue` + translucent tint & whisper-clear surface veil
// - 3D Crystal Meniscus Catchlight & Fresnel Curved-Bevel Luminosity
// - Kyant0 `InnerShadow`, `InteractiveHighlight` touch spotlight & directional specular rim
// - Seamless PATH B fallback (over live `BackdropFilter`) on Frame 0 or isolated widgets

#version 460 core
precision highp float;

#include <flutter/runtime_effect.glsl>

// Slot 0..3: Canvas CTM origin & scale for FlutterFragCoord() -> widget-local logical px.
uniform vec4 uBoxOriginScale;

// Slot 4..5: Widget size in logical pixels.
uniform vec2 uBoxSize;

// Slot 6..9: Per-corner radii in logical pixels (topLeft, topRight, bottomRight, bottomLeft).
uniform vec4 uCornerRadii;

// Slot 10..13: Backdrop texture mapping in logical pixels:
// xy = widget top-left offset relative to backdrop host origin (logical px)
// zw = backdrop host logical size (<= 1.0 disables PATH A texture sampling -> PATH B)
uniform vec4 uBackdropMap;

// Slot 14..15: 1.0 / captured backdrop texture physical pixel dimensions (UV texel step).
uniform vec2 uTexelStep;

// Slot 16..19: Kyant0 Lens parameters (logical px):
// x = refractionHeight
// y = refractionAmount (positive magnitude; negated inward like Lens.kt)
// z = depthEffect (0.0 or 1.0)
// w = chromaticAberration (0.0 = off, <=0.45 = 3-channel RGB prism, >0.45 = 7-band rainbow)
uniform vec4 uLensParams;

// Slot 20..23: Rec.709 colorControls + materialization visibility:
// x = brightness, y = contrast, z = saturation, w = visibility
uniform vec4 uColorControls;

// Slot 24..27: surfaceColor overlay (straight RGBA).
uniform vec4 uSurfaceColor;

// Slot 28..31: tintColor overlay (straight RGBA; applies BlendMode.hue + tint.a mix).
uniform vec4 uTintColor;

// Slot 32..35: Kyant0 HighlightStyle:
// x = style (<0 none, 0 Default opposite corners, 1 Ambient white/dark split, 2 Plain)
// y = highlightAlpha, z = highlightAngleRad, w = highlightFalloff
uniform vec4 uHighlightParams;

// Slot 36..39: Edge & InnerShadow (logical px):
// x = highlightWidth, y = highlightBlur, z = innerShadowRadius, w = innerShadowAlpha
uniform vec4 uEdgeParams;

// Slot 40..43: InteractiveHighlight + in-shader bokeh radius (logical px):
// xy = touchPos (widget-local logical px), z = pressIntensity (0..1), w = blurRadiusLogical
uniform vec4 uInteractiveParams;

// Slot 44..47: Fine optical calibration:
// x = ambientEdgeDarken, y = isDark (0 or 1), z = regularDiffusion (0..1), w = specularSheen (0..1)
uniform vec4 uExtraParams;

// Slot 48..49: Regular material parameters:
// x = regularFieldRadiusLogical, y = regularBodyReads (0 = non-Regular, 1/5/9/17 = Regular)
uniform vec2 uRegularParams;

uniform sampler2D uBackdrop;

layout(location = 0) out vec4 fragColor;

// ---------------------------------------------------------------------------
// Exact Apple WWDC25 Continuous Superellipse SDF & analytical gradient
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
    if (q.x <= 0.0 || q.y <= 0.0) {
        return max(q.x, q.y) - zone;
    }
    if (r >= minHalf - 0.001) return length(q) - r;
    float ratio = clamp(0.29289322 * r / max(zone, 0.001), 0.02, 0.29289322);
    float n = clamp(-0.69314718 / log(1.0 - ratio), 2.0, 4.2);
    vec2 m = max(q / max(zone, 0.001), vec2(0.0001));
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
        if (r >= minHalf - 0.001) return sgn * normalize(q);
        float ratio = clamp(0.29289322 * r / max(zone, 0.001), 0.02, 0.29289322);
        float n = clamp(-0.69314718 / log(1.0 - ratio), 2.0, 4.2);
        vec2 m = max(q, vec2(0.0)) / max(zone, 0.001);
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

// IPR Glass.glsl: Rec.709 luminance compression with chroma preservation
vec3 applyLuminanceCompression(vec3 c, float complement) {
    float luma = dot(c, vec3(0.2126, 0.7152, 0.0722));
    float scale = clamp(1.0 - luma * complement, 0.0, 1.0);
    return mix(vec3(scale * luma), vec3(scale) * c, 1.0 + 0.30 * (1.0 - scale));
}

// IPR SDFEffect.glsl: rational highlight bias response (lobe / ((1 - lobe) * bias + 1))
float applyHighlightBias(float lobe, float bias) {
    return lobe / max((1.0 - lobe) * bias + 1.0, 0.0001);
}

// UiUi GlassLayers.cpp highlightVibrancy matrix (luminanceGain=0.912, chromaGain=1.1765, bias=0.147)
vec3 applyHighlightVibrancy(vec3 rgb, float strength, float isDark) {
    float s = clamp(strength, 0.0, 1.0);
    if (s <= 0.0005) return rgb;
    float luma = dot(rgb, vec3(0.2126, 0.7152, 0.0722));
    vec3 vibrant = vec3(0.912 * luma + (isDark > 0.5 ? 0.165 : 0.195)) + (rgb - luma) * 1.1765;
    vec3 crystal = mix(clamp(vibrant, 0.0, 1.0), vec3(1.0), isDark > 0.5 ? 0.38 : 0.54);
    return mix(rgb, crystal, s);
}

// ---------------------------------------------------------------------------
// Hardware-bilinear backdrop samplers in logical coordinates
// ---------------------------------------------------------------------------
vec4 sampleLogical(vec2 localLogical, vec2 bgOrigin, vec2 invBgSize, vec2 uvMin, vec2 uvMax) {
    vec2 uv = clamp((bgOrigin + localLogical) * invBgSize, uvMin, uvMax);
    return texture(uBackdrop, uv);
}

// Single-pass isotropic circular Gaussian bokeh (9-tap for micro-blur, 13-tap 2-ring for sheets)
vec4 sampleOpticBlur(
    vec2 centerLogical,
    float blurLogical,
    vec2 bgOrigin,
    vec2 invBgSize,
    vec2 uvMin,
    vec2 uvMax
) {
    if (blurLogical <= 0.35) {
        return sampleLogical(centerLogical, bgOrigin, invBgSize, uvMin, uvMax);
    }
    if (blurLogical <= 3.6) {
        float d1 = blurLogical * 0.48;
        float d2 = blurLogical * 0.96;
        vec4 acc = sampleLogical(centerLogical, bgOrigin, invBgSize, uvMin, uvMax) * 0.22;
        acc += sampleLogical(centerLogical + vec2( d1,  d1), bgOrigin, invBgSize, uvMin, uvMax) * 0.125;
        acc += sampleLogical(centerLogical + vec2(-d1,  d1), bgOrigin, invBgSize, uvMin, uvMax) * 0.125;
        acc += sampleLogical(centerLogical + vec2( d1, -d1), bgOrigin, invBgSize, uvMin, uvMax) * 0.125;
        acc += sampleLogical(centerLogical + vec2(-d1, -d1), bgOrigin, invBgSize, uvMin, uvMax) * 0.125;
        acc += sampleLogical(centerLogical + vec2( d2,  0.0), bgOrigin, invBgSize, uvMin, uvMax) * 0.07;
        acc += sampleLogical(centerLogical + vec2(-d2,  0.0), bgOrigin, invBgSize, uvMin, uvMax) * 0.07;
        acc += sampleLogical(centerLogical + vec2( 0.0,  d2), bgOrigin, invBgSize, uvMin, uvMax) * 0.07;
        acc += sampleLogical(centerLogical + vec2( 0.0, -d2), bgOrigin, invBgSize, uvMin, uvMax) * 0.07;
        return acc;
    }
    // Larger sheet / dialog bokeh: smooth 13-tap dual-ring isotropic Gaussian
    float r1 = blurLogical * 0.55;
    float r2 = blurLogical * 1.18;
    float r2d = r2 * 0.70710678;
    vec4 acc = sampleLogical(centerLogical, bgOrigin, invBgSize, uvMin, uvMax) * 0.16;
    acc += sampleLogical(centerLogical + vec2( r1,  0.0), bgOrigin, invBgSize, uvMin, uvMax) * 0.09;
    acc += sampleLogical(centerLogical + vec2(-r1,  0.0), bgOrigin, invBgSize, uvMin, uvMax) * 0.09;
    acc += sampleLogical(centerLogical + vec2( 0.0,  r1), bgOrigin, invBgSize, uvMin, uvMax) * 0.09;
    acc += sampleLogical(centerLogical + vec2( 0.0, -r1), bgOrigin, invBgSize, uvMin, uvMax) * 0.09;
    acc += sampleLogical(centerLogical + vec2( r2,  0.0), bgOrigin, invBgSize, uvMin, uvMax) * 0.06;
    acc += sampleLogical(centerLogical + vec2(-r2,  0.0), bgOrigin, invBgSize, uvMin, uvMax) * 0.06;
    acc += sampleLogical(centerLogical + vec2( 0.0,  r2), bgOrigin, invBgSize, uvMin, uvMax) * 0.06;
    acc += sampleLogical(centerLogical + vec2( 0.0, -r2), bgOrigin, invBgSize, uvMin, uvMax) * 0.06;
    acc += sampleLogical(centerLogical + vec2( r2d,  r2d), bgOrigin, invBgSize, uvMin, uvMax) * 0.06;
    acc += sampleLogical(centerLogical + vec2(-r2d,  r2d), bgOrigin, invBgSize, uvMin, uvMax) * 0.06;
    acc += sampleLogical(centerLogical + vec2( r2d, -r2d), bgOrigin, invBgSize, uvMin, uvMax) * 0.06;
    acc += sampleLogical(centerLogical + vec2(-r2d, -r2d), bgOrigin, invBgSize, uvMin, uvMax) * 0.06;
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

// ---------------------------------------------------------------------------
// Exact Android Regular Glass Tone-Mapping (`kyant_liquid_glass.frag`)
// ---------------------------------------------------------------------------
vec3 regularColor(
    vec2 localLogical,
    vec2 bgOrigin,
    vec2 invBgSize,
    vec2 uvMin,
    vec2 uvMax,
    float minHalf,
    float fold,
    vec3 rgb,
    float luma,
    out float busy
) {
    const vec3 weights = vec3(0.213, 0.715, 0.072);
    float outer = uRegularParams.y - 1.0;
    float softness = clamp(uExtraParams.z, 0.0, 1.0);
    vec3 signal = rgb;
    busy = 0.0;

    if (outer > 0.5 && fold < 0.999) {
        float stepPx = 1.0;
        vec4 crossSum = sampleLogical(localLogical + vec2(stepPx, 0.0), bgOrigin, invBgSize, uvMin, uvMax)
                      + sampleLogical(localLogical - vec2(stepPx, 0.0), bgOrigin, invBgSize, uvMin, uvMax)
                      + sampleLogical(localLogical + vec2(0.0, stepPx), bgOrigin, invBgSize, uvMin, uvMax)
                      + sampleLogical(localLogical - vec2(0.0, stepPx), bgOrigin, invBgSize, uvMin, uvMax);
        vec3 adjacent = crossSum.rgb / max(crossSum.a, 0.001);
        busy = smoothstep(0.035, 0.38, abs(luma - dot(adjacent, weights)));
        float nearMix = 0.22 * smoothstep(0.0, 0.50, softness);
        vec3 local = mix(rgb, adjacent, nearMix);

        if (outer > 4.5) {
            float count = outer - 4.0;
            float spread = min(uRegularParams.x, minHalf * 0.70);
            vec4 field = vec4(0.0);
            vec2 v = vec2(0.959, 0.283);
            for (int i = 0; i < 12; ++i) {
                if (float(i) >= count) break;
                float r = spread * sqrt((float(i) + 0.5) / count);
                field += sampleLogical(localLogical + r * v, bgOrigin, invBgSize, uvMin, uvMax);
                v = mat2(-0.73737, 0.67549, -0.67549, -0.73737) * v;
            }
            vec3 wide = field.rgb / max(field.a, 0.001);
            float wideMix = 0.78 * smoothstep(0.5, 1.0, softness);
            vec3 calm = mix(wide, vec3(0.64 - 0.20 * uExtraParams.y), 0.42 * busy);
            local = mix(local, calm, wideMix);
        }
        signal = mix(local, rgb, fold);
    }

    float density = smoothstep(0.62, 0.90, uSurfaceColor.a);
    float veil = dot(uSurfaceColor.rgb, weights);
    float lum = dot(signal, weights);
    float dark = uExtraParams.y;
    float base = mix(0.645 + 0.33 * lum, 0.095 + 0.315 * lum, dark);
    base = mix(base, veil, 0.78 * density);
    vec3 chroma = (signal - lum) * uColorControls.z * (0.92 - 0.46 * density);
    float positive = max(max(chroma.r, chroma.g), max(chroma.b, 0.001));
    float negative = max(max(-chroma.r, -chroma.g), max(-chroma.b, 0.001));
    float fit = min(1.0, min((1.0 - base) / positive, base / negative));
    return clamp(vec3(base) + fit * chroma + dark * vec3(-0.012, 0.0, 0.021), 0.0, 1.0);
}

// ---------------------------------------------------------------------------
// Main fragment shader (single exit point for WebGL2 / SkSL / ANGLE safety)
// ---------------------------------------------------------------------------
void main() {
    vec2 boxSize = max(uBoxSize, vec2(1.0));
    vec2 halfSize = boxSize * 0.5;
    vec2 scale = max(abs(uBoxOriginScale.zw), vec2(0.001));
    vec2 localLogical = (FlutterFragCoord().xy - uBoxOriginScale.xy) / scale;
    vec2 centered = localLogical - halfSize;

    float minHalf = min(halfSize.x, halfSize.y);
    vec4 safeRadii = clamp(uCornerRadii, vec4(0.0), vec4(minHalf));
    float radius = radiusAt(centered, safeRadii);
    float sd = sdRoundedRect(centered, halfSize, radius);

    float aaWidth = 1.0 / max(min(scale.x, scale.y), 1.0);
    float visibility = clamp(uColorControls.w, 0.0, 1.0);
    float shapeAlpha = clamp(0.5 - sd / aaWidth, 0.0, 1.0) * visibility;

    vec4 finalOut = vec4(0.0);

    if (shapeAlpha > 0.001) {
        bool hasBackdrop = (uBackdropMap.z > 1.0) && (uBackdropMap.w > 1.0);
        bool regular = uRegularParams.y > 0.5;
        float gradRadius = regular ? radius : min(radius * 1.5, minHalf);
        vec2 baseGrad = gradSdRoundedRect(centered, halfSize, gradRadius);

        // IPR SDFElement.glsl: elliptical gradient ovalization for continuous corner reflections
        vec2 ellipse = vec2(centered.x, halfSize.x * centered.y / max(halfSize.y, 1.0));
        float ellipseLen = length(ellipse);
        vec2 radialDir = ellipseLen > 0.0001 ? ellipse / ellipseLen : baseGrad;
        float ovalWeight = regular ? 0.28 : (uLensParams.z > 0.5 ? 0.26 : 0.18);
        vec2 opticalGrad = normalize(mix(baseGrad, radialDir, ovalWeight));

        float refractionHeight = max(uLensParams.x, 0.0);
        float refractionAmount = max(uLensParams.y, 0.0);
        float depthEffect = uLensParams.z;
        float chromaticAberration = max(uLensParams.w, 0.0);
        float inShaderBlur = max(uInteractiveParams.w, 0.0);

        if (regular) {
            refractionHeight = min(refractionHeight, minHalf * 0.38);
            refractionAmount = min(refractionAmount, minHalf * 0.74);
            inShaderBlur = 0.0;
        }

        float pressIntensity = clamp(uInteractiveParams.z, 0.0, 1.0);
        vec2 touch = clamp(uInteractiveParams.xy, vec2(0.0), boxSize);
        vec2 touchTilt = (touch - halfSize) / max(halfSize, vec2(1.0));
        float angle = uHighlightParams.z;
        vec2 hlDir = normalize(vec2(-cos(angle), -sin(angle)) + 0.42 * touchTilt * pressIntensity);
        float isDark = uExtraParams.y;
        float sheen = clamp(uExtraParams.w, 0.0, 1.0);
        float insetLogical = max(0.0, -sd);

        if (hasBackdrop) {
            // =================================================================
            // PATH A: FULL REAL BACKDROP REFRACTION + DISPERSION + IPR/UiUi OPTICS
            // =================================================================
            vec2 bgOrigin = uBackdropMap.xy;
            vec2 invBgSize = 1.0 / max(uBackdropMap.zw, vec2(1.0));
            vec2 uvPad = max(uTexelStep * 0.5, vec2(0.0001));
            vec2 uvMin = uvPad;
            vec2 uvMax = vec2(1.0) - uvPad;

            vec4 sampledBg;
            float fold = 0.0;
            if (refractionHeight > 0.01 && refractionAmount > 0.01 && -sd < refractionHeight) {
                float clampedSd = min(sd, 0.0);
                float bevelDepth = -clampedSd;
                float bevelFrac = clamp(1.0 - (bevelDepth / refractionHeight), 0.0, 1.0);
                fold = smoothstep(0.0, 0.24, bevelFrac);
                float bend = circleMap(bevelFrac * (regular ? 1.0 : 0.965));
                float rawD = bend * refractionAmount;
                float maxInward = minHalf * 1.18;
                float d = -min(rawD, maxInward);

                float cLen = length(centered);
                vec2 centerDir = cLen > 0.0001 ? centered / cLen : vec2(0.0);
                vec2 combinedGrad = opticalGrad + depthEffect * 0.65 * centerDir;
                float gLen = length(combinedGrad);
                vec2 grad = gLen > 0.0001 ? combinedGrad / gLen : opticalGrad;

                vec2 refractedLogical = localLogical + d * grad;

                if (chromaticAberration > 0.45) {
                    // IPR Glass.glsl: symmetric 7-tap triangular spectral dispersion
                    float denom = max(halfSize.x * halfSize.y, 1.0);
                    float cornerMask = mix(0.45, 1.0, abs((centered.x * centered.y) / denom));
                    float dispScale = clamp(chromaticAberration * cornerMask * 0.62, 0.0, 0.72);
                    vec2 dispersed = d * grad * dispScale;

                    vec3 accumRGB = vec3(0.0);
                    float accumAlpha = 0.0;
                    for (int tap = -3; tap <= 3; ++tap) {
                        float sTap = float(tap) * (1.0 / 3.0);
                        vec4 tapSample = sampleLogical(
                            refractedLogical + sTap * dispersed, bgOrigin, invBgSize, uvMin, uvMax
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
                    float denom = max(halfSize.x * halfSize.y, 1.0);
                    float cornerFactor = (centered.x * centered.y) / denom;
                    float side = smoothstep(-0.22, 0.22, cornerFactor) * 2.0 - 1.0;
                    float edgeBoost = mix(0.24, 1.0, smoothstep(0.0, 0.55, abs(cornerFactor))) * side;
                    float bevelTaper = bevelFrac * bevelFrac;
                    float dispersionIntensity = clamp(chromaticAberration * edgeBoost * bevelTaper * 0.85, -0.34, 0.34);
                    vec2 disp = d * grad * dispersionIntensity;

                    float bevelBlur = inShaderBlur * (1.0 - 0.72 * bevelFrac);
                    vec4 gSample = bevelBlur > 0.45
                        ? sampleOpticBlur(refractedLogical, bevelBlur, bgOrigin, invBgSize, uvMin, uvMax)
                        : sampleLogical(refractedLogical, bgOrigin, invBgSize, uvMin, uvMax);
                    vec4 rSample = sampleLogical(refractedLogical + disp, bgOrigin, invBgSize, uvMin, uvMax);
                    vec4 bSample = sampleLogical(refractedLogical - disp, bgOrigin, invBgSize, uvMin, uvMax);
                    sampledBg = vec4(
                        mix(gSample.r, rSample.r, 0.74),
                        gSample.g,
                        mix(gSample.b, bSample.b, 0.74),
                        (rSample.a + gSample.a + bSample.a) / 3.0
                    );
                } else if (inShaderBlur > 0.45) {
                    float bevelBlur = inShaderBlur * (1.0 - 0.68 * bevelFrac);
                    sampledBg = bevelBlur > 0.45
                        ? sampleOpticBlur(refractedLogical, bevelBlur, bgOrigin, invBgSize, uvMin, uvMax)
                        : sampleLogical(refractedLogical, bgOrigin, invBgSize, uvMin, uvMax);
                } else {
                    sampledBg = sampleLogical(refractedLogical, bgOrigin, invBgSize, uvMin, uvMax);
                    if (regular) {
                        float slope = refractionAmount * bevelFrac /
                                      max(refractionHeight * (1.0 - bend), 0.001);
                        float footprint = abs(1.0 - slope);
                        if (footprint > 1.30) {
                            vec2 axis = grad * min(1.65, footprint / 3.0);
                            vec4 a = sampleLogical(refractedLogical - axis, bgOrigin, invBgSize, uvMin, uvMax);
                            vec4 b = sampleLogical(refractedLogical + axis, bgOrigin, invBgSize, uvMin, uvMax);
                            float weight = smoothstep(1.30, 2.35, footprint);
                            sampledBg = mix(sampledBg, (a + sampledBg + b) / 3.0, weight);
                        }
                    }
                }

                // IPR Glass.glsl outerRefraction: secondary outward caustic rim ray
                float outerBand = clamp(refractionHeight * 0.28, 1.2, 3.4);
                if (inShaderBlur <= 3.2 && bevelDepth < outerBand) {
                    float outerMix = clamp(1.0 - bevelDepth / outerBand, 0.0, 1.0);
                    float outerBend = circleMap(outerMix * 0.94);
                    float outerAmount = min(refractionAmount * (regular ? 0.36 : 0.54), minHalf * 0.58);
                    vec2 outerLogical = localLogical + (outerBend * outerAmount) * opticalGrad;
                    vec4 outerSample = sampleLogical(outerLogical, bgOrigin, invBgSize, uvMin, uvMax);
                    float outerOpacity = regular ? 0.34 : 0.48;
                    sampledBg = mix(sampledBg, outerSample, outerMix * outerMix * outerOpacity);
                }
            } else {
                if (inShaderBlur > 0.35) {
                    sampledBg = sampleOpticBlur(localLogical, inShaderBlur, bgOrigin, invBgSize, uvMin, uvMax);
                } else {
                    sampledBg = sampleLogical(localLogical, bgOrigin, invBgSize, uvMin, uvMax);
                }
            }

            // Unpremultiply backdrop color before vibrancy / optical shading.
            vec3 rgb = sampledBg.a > 0.001
                ? clamp(sampledBg.rgb / sampledBg.a, 0.0, 1.0)
                : sampledBg.rgb;

            float brightness = uColorControls.x;
            float contrast = uColorControls.y;
            float saturation = uColorControls.z;
            float luma = dot(rgb, vec3(0.2126, 0.7152, 0.0722));
            float busy = 0.0;
            if (regular) {
                rgb = regularColor(
                    localLogical, bgOrigin, invBgSize, uvMin, uvMax,
                    minHalf, fold, rgb, luma, busy
                );
            } else {
                if (uTintColor.a < 0.01) {
                    float lumaComp = isDark > 0.5 ? 0.14 : 0.06;
                    rgb = applyLuminanceCompression(rgb, lumaComp);
                    luma = dot(rgb, vec3(0.2126, 0.7152, 0.0722));
                }
                rgb = mix(vec3(luma), rgb, saturation);
                rgb = (rgb - 0.5) * contrast + 0.5 + brightness;
                rgb = clamp(rgb, 0.0, 1.0);

                if (uTintColor.a > 0.001) {
                    vec3 hueShifted = blendHue(rgb, uTintColor.rgb);
                    rgb = mix(hueShifted, uTintColor.rgb, clamp(uTintColor.a, 0.0, 1.0));
                }

                if (uSurfaceColor.a > 0.001) {
                    float density = clamp(uSurfaceColor.a, 0.0, 1.0);
                    if (uRegularParams.x > 0.0) {
                        float conflict = mix(1.0 - luma, luma, isDark);
                        float limit = mix(0.70, 0.78, isDark);
                        density = mix(density, max(density, limit), smoothstep(0.46, 0.97, conflict));
                    }
                    rgb = mix(rgb, uSurfaceColor.rgb, density);
                }
            }

            // IPR Dual-Light Diffuse Key+Fill Inner Bevel Wrap & Curved Meniscus
            if (sheen > 0.001) {
                float rimUnit = max(uEdgeParams.x, 1.0);
                float diffuseHeight = clamp(rimUnit * 8.5, 4.0, minHalf * 0.48);
                if (insetLogical < diffuseHeight) {
                    float radialT = 1.0 - clamp(insetLogical / diffuseHeight, 0.0, 1.0);
                    float radialSoft = radialT * radialT;
                    float align = dot(opticalGrad, hlDir);
                    float keyDiff = clamp((align + 0.30) / 1.30, 0.0, 1.0);
                    float fillDiff = clamp((-align + 0.24) / 1.24, 0.0, 1.0) * 0.72;
                    float diffLobe = (applyHighlightBias(keyDiff * radialSoft, 0.78)
                                    + applyHighlightBias(fillDiff * radialSoft, 1.08));
                    float tintBoost = uTintColor.a > 0.05 ? 1.35 : 1.0;
                    float diffGain = (regular ? (isDark > 0.5 ? 0.36 : 0.30) : (isDark > 0.5 ? 0.34 : 0.34)) * sheen * tintBoost;
                    rgb = applyHighlightVibrancy(rgb, diffLobe * diffGain, isDark);
                }

                if (!regular) {
                    float yNorm = clamp(localLogical.y / max(boxSize.y, 1.0), 0.0, 1.0);
                    float xEdgeFade = 1.0 - smoothstep(0.72, 1.0, abs(centered.x) / max(halfSize.x, 1.0)) * 0.32;
                    float topArc = (1.0 - smoothstep(0.0, 0.26, yNorm)) * xEdgeFade;
                    float topGain = (isDark > 0.5 ? 0.085 : 0.11) * sheen * (uTintColor.a > 0.05 ? 1.45 : 1.0);
                    rgb = applyHighlightVibrancy(rgb, topArc * topGain, isDark);

                    if (isDark < 0.5 && uTintColor.a < 0.01) {
                        float bevelSpan = max(refractionHeight, minHalf * 0.36);
                        float bevelT = clamp(1.0 - (insetLogical / max(bevelSpan, 1.0)), 0.0, 1.0);
                        float botDepth = smoothstep(0.56, 1.0, yNorm) * pow(max(bevelT, 0.0001), 1.75);
                        rgb = mix(rgb, rgb * vec3(0.935, 0.958, 0.992), botDepth * 0.34 * sheen);
                    }
                }
            }

            // IPR Analytic Inner Ring Shadow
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
            } else if (sheen > 0.10 && minHalf >= 10.0) {
                float ringR = max(uEdgeParams.x * 3.8, 2.5);
                float sdRing = sdRoundedRect(centered - vec2(0.0, ringR * 0.75), halfSize, radius);
                float r0 = sdRing / ringR;
                float r1 = r0 + 0.85;
                float band = clamp(
                    gaussianShadowFalloff(r0 * 0.70710678) - gaussianShadowFalloff(r1 * 0.70710678),
                    0.0,
                    1.0
                );
                float subtleRing = band * (isDark > 0.5 ? 0.055 : 0.048) * sheen * (1.0 - smoothstep(0.0, minHalf * 0.65, insetLogical));
                rgb *= (1.0 - subtleRing);
            }

            // UiUi FlexInteraction Vibrant Touch-Following Spotlight
            float spot = 0.0;
            if (pressIntensity > 0.001) {
                float dTouch = distance(localLogical, touch);
                float glowRadius = min(minHalf * 1.75, max(minHalf * 1.35, 42.0));
                float normD = dTouch / max(glowRadius, 1.0);
                spot = exp(-normD * normD * 1.85) * (1.0 - smoothstep(0.88, 1.28, normD)) * pressIntensity;
                if (regular) {
                    float gain = mix(0.14, 0.075, isDark);
                    vec3 litRgb = applyHighlightVibrancy(rgb, gain * spot * 1.55, isDark);
                    rgb = mix(rgb, litRgb, clamp(spot, 0.0, 1.0));
                } else {
                    float tintAtten = 1.0 - 0.25 * uTintColor.a;
                    float bgLuma = dot(rgb, vec3(0.2126, 0.7152, 0.0722));
                    vec3 bigLit = clamp(vec3(bgLuma + (isDark > 0.5 ? 0.075 : 0.085)) + (rgb - bgLuma) * 1.22, 0.0, 1.0);
                    rgb = mix(rgb, bigLit, 0.55 * pressIntensity * tintAtten);
                    vec3 spotLit = applyHighlightVibrancy(rgb, (isDark > 0.5 ? 0.72 : 0.78) * tintAtten, isDark);
                    spotLit = mix(spotLit, vec3(1.0), (isDark > 0.5 ? 0.16 : 0.24) * spot * tintAtten);
                    rgb = mix(rgb, spotLit, clamp(spot * 0.88, 0.0, 0.92));
                }
            }

            // IPR Dual-Lobe Key + Fill Specular Rim Highlight
            float hlStyle = uHighlightParams.x;
            float hlAlpha = clamp(uHighlightParams.y, 0.0, 1.0);
            if (regular) {
                float outline = 1.0 - smoothstep(0.0, max(uEdgeParams.x * 0.95, 1.0), insetLogical);
                float edge = uExtraParams.x * (0.64 + 0.42 * max(baseGrad.y, 0.0) + 0.34 * busy);
                rgb *= 1.0 - outline * edge;
            }
            if (hlStyle >= -0.5 && hlAlpha > 0.001) {
                float rimWidth = max(uEdgeParams.x, 1.0);
                float rimBlur = max(uEdgeParams.y, 0.45);
                float rimHeight = rimWidth * (regular ? 1.75 : 1.90) + rimBlur;
                float rimT = clamp(insetLogical / max(rimHeight, 1.0), 0.0, 1.0);
                float rimRadial = mix(1.0, 1.0 - rimT, 0.75);
                float rimMask = regular
                    ? (1.0 - smoothstep(0.0, rimWidth * 1.25 + rimBlur, abs(insetLogical - rimWidth * 0.78))) * rimRadial
                    : (1.0 - smoothstep(rimWidth * 0.25, rimHeight + rimBlur * 0.85, insetLogical)) * rimRadial;

                float spreadT = clamp((minHalf * 2.0 - 96.0) / 96.0, 0.0, 1.0);
                float cosSpread = mix(0.15, 0.0, spreadT);
                float invSpread = 1.0 / max(1.0 - cosSpread, 0.001);
                float falloff = max(uHighlightParams.w, 0.1);
                float align = dot(opticalGrad, hlDir);

                float rawKey = clamp((align - cosSpread) * invSpread, 0.0, 1.0);
                float rawFill = clamp((-align - cosSpread * 0.85) * invSpread, 0.0, 1.0);
                float keyLobe = applyHighlightBias(pow(max(rawKey, 0.0001), max(falloff * 0.72, 0.52)), 0.58);
                float fillLobe = applyHighlightBias(pow(max(rawFill, 0.0001), max(falloff * 0.82, 0.58)), 0.85) * 0.76;
                float dualLobe = clamp(keyLobe + fillLobe, 0.0, 1.0);

                if (hlStyle < 0.5) {
                    float baseHairline = isDark > 0.5 ? 0.18 : 0.24;
                    float regularBoost = regular ? (isDark > 0.5 ? 5.2 : 4.2) : 1.08;
                    float specStrength = (baseHairline + (1.0 - baseHairline) * dualLobe) * hlAlpha * regularBoost * rimMask;
                    float pressRimBoost = spot * rimMask * (regular ? 0.42 : 0.55);
                    float totalGlint = clamp(specStrength + pressRimBoost, 0.0, 0.98);
                    rgb = applyHighlightVibrancy(rgb, totalGlint, isDark);
                    float keyCrest = clamp((keyLobe * keyLobe + fillLobe * fillLobe * 0.45) * hlAlpha * (regular ? 3.2 : 0.82) * rimMask, 0.0, isDark > 0.5 ? 0.82 : 0.88);
                    rgb = mix(rgb, vec3(1.0), keyCrest);
                } else if (hlStyle < 1.5) {
                    float keyAmt = keyLobe * hlAlpha * rimMask;
                    float fillAmt = fillLobe * hlAlpha * rimMask * 0.42;
                    rgb = applyHighlightVibrancy(rgb, keyAmt * 1.25, isDark);
                    rgb = mix(rgb, vec3(1.0), clamp(keyAmt * 0.65, 0.0, 0.80));
                    rgb = mix(rgb, rgb * vec3(0.74, 0.78, 0.84), clamp(fillAmt, 0.0, 0.42));
                } else {
                    rgb = applyHighlightVibrancy(rgb, hlAlpha * rimMask, isDark);
                }

                float waistStrength = uExtraParams.x;
                if (waistStrength > 0.001 && !regular) {
                    float waist = clamp(1.0 - dualLobe, 0.0, 1.0);
                    rgb = mix(rgb, rgb * vec3(0.86, 0.89, 0.94), waist * waistStrength * 0.80 * rimMask);
                }
            }

            // Premultiplied RGBA output for Canvas.drawRect
            finalOut = vec4(clamp(rgb, 0.0, 1.0) * shapeAlpha, shapeAlpha);
        } else {
            // =================================================================
            // PATH B: SEAMLESS FRAME-0 / ISOLATED COMPOSITE OVER BACKDROPFILTER
            // =================================================================
            vec3 bodyRgb = vec3(0.0);
            float bodyAlpha = 0.0;

            if (uTintColor.a > 0.001) {
                bodyRgb = uTintColor.rgb;
                bodyAlpha = clamp(uTintColor.a, 0.0, 1.0);
            } else if (regular) {
                bodyRgb = uSurfaceColor.rgb;
                bodyAlpha = clamp(uSurfaceColor.a * (isDark > 0.5 ? 0.78 : 0.84), 0.0, 0.95);
            } else if (uSurfaceColor.a > 0.001) {
                bodyRgb = uSurfaceColor.rgb;
                bodyAlpha = clamp(uSurfaceColor.a, 0.0, 1.0);
            } else {
                bodyRgb = isDark > 0.5 ? vec3(0.14, 0.18, 0.25) : vec3(0.98, 0.99, 1.0);
                bodyAlpha = isDark > 0.5 ? 0.22 : 0.34;
            }

            vec3 pmRgb = bodyRgb * bodyAlpha;
            float pmA = bodyAlpha;

            // 3D Fresnel & top meniscus sheen (premultiplied SrcOver)
            if (sheen > 0.001) {
                float bevelSpan = max(refractionHeight, minHalf * 0.42);
                float bevelT = clamp(1.0 - (max(0.0, -sd) / max(bevelSpan, 1.0)), 0.0, 1.0);
                float dirMatch = pow(max(abs(dot(baseGrad, hlDir)), 0.0001), 1.6);
                float fresnel = pow(max(bevelT, 0.0001), 2.6) * (0.22 + 0.78 * dirMatch);
                float fAlpha = clamp(fresnel * (isDark > 0.5 ? 0.14 : 0.16) * sheen, 0.0, 0.45);
                pmRgb = pmRgb * (1.0 - fAlpha) + vec3(fAlpha);
                pmA = pmA + fAlpha * (1.0 - pmA);

                float yNorm = clamp(localLogical.y / max(boxSize.y, 1.0), 0.0, 1.0);
                float xEdgeFade = 1.0 - smoothstep(0.72, 1.0, abs(centered.x) / max(halfSize.x, 1.0)) * 0.40;
                float topArc = (1.0 - smoothstep(0.0, 0.24, yNorm)) * xEdgeFade;
                float tAlpha = clamp(topArc * (isDark > 0.5 ? 0.07 : 0.11) * sheen, 0.0, 0.35);
                pmRgb = pmRgb * (1.0 - tAlpha) + vec3(tAlpha);
                pmA = pmA + tAlpha * (1.0 - pmA);
            }

            // Touch spotlight
            float spot = 0.0;
            if (pressIntensity > 0.001) {
                float dTouch = distance(localLogical, touch);
                spot = (1.0 - smoothstep(0.0, minHalf * 1.64, dTouch)) * pressIntensity;
                float sAlpha = clamp(mix(0.09, 0.06, isDark) * spot, 0.0, 0.35);
                pmRgb = pmRgb * (1.0 - sAlpha) + vec3(sAlpha);
                pmA = pmA + sAlpha * (1.0 - pmA);
            }

            // Directional specular rim
            float hlStyle = uHighlightParams.x;
            float hlAlpha = clamp(uHighlightParams.y, 0.0, 1.0);
            if (hlStyle >= -0.5 && hlAlpha > 0.001) {
                float insetPx = max(0.0, -sd);
                float rimWidth = max(uEdgeParams.x, 1.0);
                float rimBlur = max(uEdgeParams.y, 0.45);
                float rimMask = regular
                    ? 1.0 - smoothstep(0.0, rimWidth + rimBlur, abs(insetPx - rimWidth))
                    : 1.0 - smoothstep(rimWidth * 0.40, rimWidth + rimBlur * 1.5, insetPx);
                float falloff = max(uHighlightParams.w, 0.1);
                float hlDot = dot(baseGrad, hlDir);
                float hlPow = pow(max(abs(hlDot), 0.0001), falloff);
                float baseHairline = (isDark > 0.5 ? 0.14 : 0.22);
                float rAlpha = clamp(
                    (baseHairline + (1.0 - baseHairline) * hlPow) * hlAlpha * rimMask * (regular ? 1.45 : 0.95),
                    0.0,
                    0.92
                );
                vec3 rimCol = (hlStyle >= 0.5 && hlStyle < 1.5) ? vec3(step(0.0, hlDot)) : vec3(1.0);
                pmRgb = pmRgb * (1.0 - rAlpha) + rimCol * rAlpha;
                pmA = pmA + rAlpha * (1.0 - pmA);
            }

            finalOut = vec4(clamp(pmRgb, 0.0, 1.0) * shapeAlpha, clamp(pmA, 0.0, 1.0) * shapeAlpha);
        }
    }

    fragColor = finalOut;
}
