import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/theme/android_glass_tuning.dart';
import 'package:grassbag/theme/grassbag_glass.dart';
import 'package:grassbag/theme/grassbag_theme.dart';

const _width = 176;
const _height = 64;
const _bounds = ui.Rect.fromLTWH(0, 0, 176, 64);

Future<ui.Image> _draw(void Function(ui.Canvas canvas) paint) async {
  final recorder = ui.PictureRecorder();
  paint(ui.Canvas(recorder));
  final picture = recorder.endRecording();
  try {
    return await picture.toImage(_width, _height);
  } finally {
    picture.dispose();
  }
}

/// Exercise the compiled fragment program as a paint shader over a known,
/// opaque test texture. This covers shader math even when the test engine
/// doesn't support ImageFilter.shader. It does not emulate Impeller compositing.
Future<int Function(int, int)> _render(
  ui.FragmentProgram program,
  ui.Image background,
  KyantLiquidGlassStyle style, {
  bool dark = true,
  double press = 0,
  double visibility = 1,
  bool rgba = false,
}) async {
  final shader = program.fragmentShader();
  // 1:1 logical/pixel mapping, 160x48 capsule with 8px of untouched margin.
  final uniforms = <double>[
    176,
    64,
    8,
    8,
    160,
    48,
    24,
    24,
    24,
    24,
    style.refractionHeight * visibility,
    style.refractionAmount * visibility,
    style.depthEffect ? 1 : 0,
    style.chromaticAberration * visibility,
    style.brightness,
    style.contrast,
    style.saturation,
    visibility,
    style.surfaceColor.r,
    style.surfaceColor.g,
    style.surfaceColor.b,
    style.surfaceColor.a,
    style.tintColor.r,
    style.tintColor.g,
    style.tintColor.b,
    style.tintColor.a,
    style.highlightKind.shaderValue,
    style.highlightAlpha,
    style.highlightAngleDeg * math.pi / 180,
    style.highlightFalloff,
    style.highlightWidth,
    style.highlightBlur,
    style.innerShadowRadius,
    style.innerShadowAlpha,
    26,
    24,
    press,
    0,
    style.ambientEdgeDarken,
    dark ? 1 : 0,
    style.regularSamples > 0 ? (style.diffusion ?? 0.5) : style.blurRadius,
    style.specularSheen,
    style.regularFieldRadius(24),
    style.regularBodyReads.toDouble(),
    176,
    64,
    0,
    0,
  ];
  try {
    for (int i = 0; i < uniforms.length; i++) {
      shader.setFloat(i, uniforms[i]);
    }
    shader.setImageSampler(0, background);
    final image = await _draw((canvas) {
      canvas.drawRect(_bounds, ui.Paint()..shader = shader);
    });
    try {
      final data = (await image.toByteData())!;
      if (rgba) return (x, y) => data.getUint32((y * _width + x) * 4);
      return (x, y) => data.getUint8((y * _width + x) * 4 + 1);
    } finally {
      image.dispose();
    }
  } finally {
    shader.dispose();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const tier = GrassBagGlassTier.liquid;
  final dark = GrassBagTokens.resolve(GrassBagAccent.teal, ui.Brightness.dark);
  final light = GrassBagTokens.resolve(GrassBagAccent.teal, ui.Brightness.light);
  late ui.FragmentProgram program;

  setUpAll(() async {
    program = await ui.FragmentProgram.fromAsset(KyantLiquidGlassEngine.shaderAssetPath);
  });

  test('Regular protects foreground contrast; touch light stays local', () async {
    final bg = await _draw((c) => c.drawColor(const ui.Color(0xFFFFFFFF), ui.BlendMode.src));
    addTearDown(bg.dispose);
    final style = KyantLiquidGlassStyle.chrome(dark, tier);
    final rest = await _render(program, bg, style);
    final pressed = await _render(program, bg, style, press: 1);
    final hidden = await _render(program, bg, style, visibility: 0);
    expect(rest(88, 32), inInclusiveRange(68, 102));
    expect(rest(8, 8), 255);
    expect(hidden(88, 32), 255);
    expect(pressed(34, 32), greaterThan(rest(34, 32)));
    expect(pressed(34, 32), lessThan(110));
    expect(pressed(138, 32), closeTo(rest(138, 32), 1));
  });

  test('profiles use different tint controls; text panels adapt but media stays clear', () async {
    final bg = await _draw((c) => c.drawColor(const ui.Color(0xFFFFFFFF), ui.BlendMode.src));
    addTearDown(bg.dispose);
    const tuning = AndroidGlassTuning.defaults;
    final base = KyantLiquidGlassStyle.chrome(dark, tier);
    final classic = tuning.copyWith(profile: AndroidGlassProfile.ios26);
    final clear = await _render(program, bg, base.tuned(classic));
    final tinted = await _render(program, bg, base.tuned(classic.copyWith(classicTinted: true)));
    final middle = await _render(program, bg, base);
    expect(clear(88, 32), greaterThan(middle(88, 32)));
    expect(tinted(88, 32), lessThan(middle(88, 32)));
    final sheet =
        await _render(program, bg, KyantLiquidGlassStyle.sheet(dark, tier).tuned(classic));
    final media = await _render(
        program, bg, KyantLiquidGlassStyle.chrome(dark, tier, clear: true).tuned(classic));
    expect(sheet(88, 32), lessThan(110));
    expect(media(88, 32), greaterThan(175));
  });

  test('the entire outside of a capsule stays byte-identical, even at maximum scatter', () async {
    final bg = await _draw((c) {
      final p = ui.Paint()..isAntiAlias = false;
      for (int y = 0; y < _height; y++) {
        for (int x = 0; x < _width; x++) {
          p.color = ui.Color.fromARGB(255, (x * 31) % 256, (y * 47) % 256, ((x + y) * 61) % 256);
          c.drawRect(ui.Rect.fromLTWH(x.toDouble(), y.toDouble(), 1, 1), p);
        }
      }
    });
    addTearDown(bg.dispose);
    final raw = (await bg.toByteData())!;
    final regular = KyantLiquidGlassStyle.chrome(dark, tier);
    for (final style in [
      regular,
      regular.tuned(AndroidGlassTuning.defaults.copyWith(diffusion: 1)),
      KyantLiquidGlassStyle.chrome(light, tier, clear: true),
    ]) {
      final image = await _render(program, bg, style, press: 1, rgba: true);
      int outside = 0;
      int changed = 0;
      for (int y = 0; y < _height; y++) {
        for (int x = 0; x < _width; x++) {
          // Distance to the 112px capsule axis, excluding its 0.5px AA band.
          final dx = (x + 0.5) - (x + 0.5).clamp(32, 144);
          final dy = y + 0.5 - 32;
          if (dx * dx + dy * dy < 24.5 * 24.5) continue;
          outside++;
          if (image(x, y) != raw.getUint32((y * _width + x) * 4)) changed++;
        }
      }
      expect(outside, 4012);
      expect(changed, 0, reason: 'outside capsule, RGBA pixels checked: $outside');
    }
  });

  test('a sharp glyph edge is not duplicated or spread across surrounding blank pixels', () async {
    for (final darkMode in [false, true]) {
      // Pixel-aligned E, no font dependency. The 2px stem crosses y=28,
      // with blank paper to the left/right for checking displaced copies.
      final bg = await _draw((c) {
        const white = ui.Color(0xFFFFFFFF);
        const black = ui.Color(0xFF000000);
        c.drawColor(darkMode ? white : black, ui.BlendMode.src);
        final ink = ui.Paint()..color = darkMode ? black : white;
        c.drawRect(const ui.Rect.fromLTWH(80, 20, 2, 24), ink);
        for (final y in [20.0, 31.0, 42.0]) {
          c.drawRect(ui.Rect.fromLTWH(82, y, 10, 2), ink);
        }
      });
      addTearDown(bg.dispose);
      final tokens = darkMode ? dark : light;
      final base = KyantLiquidGlassStyle.chrome(tokens, tier);
      const tuning = AndroidGlassTuning.defaults;
      for (final style in [
        base,
        base.tuned(tuning.copyWith(profile: AndroidGlassProfile.ios26)),
        base.tuned(tuning.copyWith(diffusion: 0)),
        KyantLiquidGlassStyle.chrome(tokens, tier, reduceDispersion: true),
        KyantLiquidGlassStyle.chrome(tokens, tier, clear: true),
      ]) {
        final image = await _render(program, bg, style, dark: darkMode);
        final paper = image(56, 28);
        final ink = image(80, 28);
        final edge = (paper - ink).abs();
        expect(edge, greaterThanOrEqualTo(style.regularSamples == 0 ? 180 : 42));
        // No texture-dependent echo more than one pixel from the stem.
        for (final x in [
          ...List.generate(12, (i) => 67 + i),
          ...List.generate(12, (i) => 83 + i)
        ]) {
          expect(image(x, 28), closeTo(paper, 1));
        }
        final halo = (paper - image(79, 28)).abs();
        expect(halo, lessThanOrEqualTo(style.regularBodyReads > 1 ? 5 : 1));
      }
    }
  });

  test('standard diffusion is identical in normal and power saving mode', () async {
    final bg = await _draw((c) {
      c.drawRect(
          _bounds,
          ui.Paint()
            ..shader = ui.Gradient.linear(
              ui.Offset.zero,
              _bounds.bottomRight,
              const [ui.Color(0xFF2087D1), ui.Color(0xFF20EDB2), ui.Color(0xFFF45A88)],
              const [0, 0.45, 1],
            ));
      c.drawCircle(const ui.Offset(52, 27), 21, ui.Paint()..color = const ui.Color(0xE8FFFFFF));
    });
    addTearDown(bg.dispose);
    for (final tokens in [dark, light]) {
      final full = KyantLiquidGlassStyle.chrome(tokens, tier);
      final economy = KyantLiquidGlassStyle.chrome(tokens, tier, reduceDispersion: true);
      for (final p in [0.0, 0.5, 1.0]) {
        final a = await _render(program, bg, full, dark: tokens.isDark, press: p, rgba: true);
        final b = await _render(program, bg, economy, dark: tokens.isDark, press: p, rgba: true);
        int different = 0;
        for (int y = 0; y < _height; y++) {
          for (int x = 0; x < _width; x++) {
            if (a(x, y) != b(x, y)) different++;
          }
        }
        expect(different, 0);
      }
    }
  });

  test('fine lines moving by one pixel retain detail in the body without flashing at the steep rim',
      () async {
    final style = KyantLiquidGlassStyle.chrome(dark, tier);
    Future<int Function(int, int)> phase(int offset) async {
      final bg = await _draw((c) {
        c.drawColor(const ui.Color(0xFF000000), ui.BlendMode.src);
        final paint = ui.Paint()..color = const ui.Color(0xFFFFFFFF);
        for (int y = offset; y < _height; y += 2) {
          c.drawRect(ui.Rect.fromLTWH(0, y.toDouble(), 176, 1), paint);
        }
      });
      addTearDown(bg.dispose);
      return _render(program, bg, style);
    }

    final a = await phase(0);
    final b = await phase(1);
    final body = (a(88, 32) - b(88, 32)).abs();
    final rim = (a(88, 8) - b(88, 8)).abs();
    expect(body, greaterThan(30));
    expect(rim, lessThan(body * 0.5));
  });

  test('Regular still lets broad color through and attenuates fine detail', () async {
    final bg = await _draw((c) {
      c.drawColor(const ui.Color(0xFF000000), ui.BlendMode.src);
      final paint = ui.Paint()..color = const ui.Color(0xFFFFFFFF);
      for (var x = 60; x < 116; x += 2) {
        c.drawRect(ui.Rect.fromLTWH(x.toDouble(), 0, 1, 64), paint);
      }
      c.drawRect(const ui.Rect.fromLTWH(116, 0, 60, 64), paint);
    });
    addTearDown(bg.dispose);
    for (final reduce in [false, true]) {
      final base = KyantLiquidGlassStyle.chrome(light, tier, reduceDispersion: reduce);
      final regular = await _render(program, bg, base, dark: false);
      expect(regular(35, 32), greaterThan(155));
      expect(regular(141, 32) - regular(35, 32), greaterThan(45));
      expect((regular(88, 32) - regular(89, 32)).abs(), inInclusiveRange(30, 45));
      final soft = await _render(
        program,
        bg,
        base.tuned(AndroidGlassTuning.defaults.copyWith(diffusion: 1)),
        dark: false,
      );
      final crisp = await _render(
        program,
        bg,
        base.tuned(AndroidGlassTuning.defaults.copyWith(diffusion: 0)),
        dark: false,
      );
      expect(soft(88, 32), isNot(crisp(88, 32)));
    }
  });
}
