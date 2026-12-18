import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui_adapter/mini_app_theme.dart';
import 'package:grassbag/ui_adapter/scripting_package_importer.dart';
import 'package:grassbag/ui_adapter/ui_protocol.dart';

const String _sampleTsx = '''
import { NavigationStack, VStack, Text, Button } from "scripting";

export default function App() {
  return (
    <NavigationStack navigationTitle="Theme Demo">
      <VStack>
        <Text>Hello Theme</Text>
        <Button title="Tap" action={() => {}} />
      </VStack>
    </NavigationStack>
  );
}
''';

void main() {
  group('MiniAppThemeResolver — 5 presets × light/dark', () {
    test('resolves all 5 presets in both light and dark modes with valid contrast', () {
      for (final preset in MiniAppThemePreset.values) {
        for (final brightness in Brightness.values) {
          final resolved = MiniAppThemeResolver.resolve(
            config: MiniAppThemeConfig(preset: preset),
            hostBrightness: brightness,
          );

          expect(resolved.preset, preset);
          expect(resolved.brightness, brightness);
          expect(resolved.isDark, brightness == Brightness.dark);
          expect(resolved.surface.paintTopSheen, isFalse);
          expect(resolved.surface.useHeavyShadow, isFalse);
          expect(resolved.surface.borderWidth, 0.5);

          // Body text must always meet WCAG AA >= 4.5:1 on solid card surface.
          final textContrast = MiniAppThemeColorUtils.contrastRatio(
            resolved.colors.text,
            resolved.colors.surfaceSolid,
          );
          expect(
            textContrast,
            greaterThanOrEqualTo(MiniAppThemeColorUtils.kWcagAaContrast),
            reason: 'text contrast failed for $preset ($brightness)',
          );

          // Primary button label must always meet WCAG AA >= 4.5:1 on primary fill.
          final buttonContrast = MiniAppThemeColorUtils.contrastRatio(
            resolved.colors.onPrimary,
            resolved.colors.primary,
          );
          expect(
            buttonContrast,
            greaterThanOrEqualTo(MiniAppThemeColorUtils.kWcagAaContrast),
            reason: 'onPrimary contrast failed for $preset ($brightness)',
          );
        }
      }
    });

    test('liquidGlass default strictly aligns with approved U2/R4-U6/R5-U7 standard', () {
      final light = MiniAppThemeResolver.resolve(
        hostBrightness: Brightness.light,
      );
      expect(light.preset, MiniAppThemePreset.liquidGlass);
      expect(light.surfaceStyle, MiniAppSurfaceStyle.liquidGlass);
      expect(light.glassBlur, 20.0);
      expect(light.glassOpacity, closeTo(0.78, 0.001));
      expect(light.surface.paintTopSheen, isFalse);
      expect(light.surface.useHeavyShadow, isFalse);
      expect(light.surface.borderWidth, 0.5);
      expect(light.surface.useBackdropBlur, isTrue);
      expect(light.glassTier, GrassBagGlassTier.liquid);
      expect(light.colors.surface.a, closeTo(0.78, 0.01));
      expect(light.radii.lg, 20.0);
      expect(light.radii.xl, 24.0);

      final dark = MiniAppThemeResolver.resolve(
        hostBrightness: Brightness.dark,
      );
      expect(dark.preset, MiniAppThemePreset.liquidGlass);
      expect(dark.surfaceStyle, MiniAppSurfaceStyle.liquidGlass);
      expect(dark.glassOpacity, closeTo(0.70, 0.001));
      expect(dark.colors.surface.a, closeTo(0.70, 0.01));
      // Luminous midnight-slate dark canvas: strictly above pitch black (> 0.012).
      expect(dark.colors.backgroundTop.computeLuminance(), greaterThan(0.012));
      expect(dark.colors.surfaceSolid, isNot(equals(const Color(0xFF000000))));
      expect(dark.surface.paintTopSheen, isFalse);
    });

    test('distinct preset characteristics for minimalFlat, editorial, solidNative, custom', () {
      final flat = MiniAppThemeResolver.resolve(
        config: const MiniAppThemeConfig(preset: MiniAppThemePreset.minimalFlat),
        hostBrightness: Brightness.light,
      );
      expect(flat.surfaceStyle, MiniAppSurfaceStyle.outlined);
      expect(flat.glassBlur, 0.0);
      expect(flat.glassOpacity, 1.0);
      expect(flat.surface.useBackdropBlur, isFalse);
      expect(flat.colors.background, const Color(0xFFFAFAFA));

      final editorial = MiniAppThemeResolver.resolve(
        config: const MiniAppThemeConfig(preset: MiniAppThemePreset.editorial),
        hostBrightness: Brightness.light,
      );
      expect(editorial.surfaceStyle, MiniAppSurfaceStyle.solid);
      expect(editorial.fontFamily, MiniAppFontFamily.editorial);
      expect(editorial.typography.bodyLineHeight, closeTo(1.55, 0.001));
      expect(editorial.radiusScale, closeTo(0.65, 0.001));
      expect(editorial.colors.backgroundTop, const Color(0xFFFBF8F3));

      final solidNativeDark = MiniAppThemeResolver.resolve(
        config: const MiniAppThemeConfig(preset: MiniAppThemePreset.solidNative),
        hostBrightness: Brightness.dark,
      );
      expect(solidNativeDark.surfaceStyle, MiniAppSurfaceStyle.solid);
      expect(solidNativeDark.colors.background, const Color(0xFF000000));
      expect(solidNativeDark.colors.surface, const Color(0xFF1C1C1E));

      final custom = MiniAppThemeResolver.resolve(
        config: const MiniAppThemeConfig(
          preset: MiniAppThemePreset.custom,
          surfaceStyle: MiniAppSurfaceStyle.frosted,
          accentColor: '#23635C',
          density: MiniAppDensity.compact,
        ),
        hostBrightness: Brightness.light,
      );
      expect(custom.preset, MiniAppThemePreset.custom);
      expect(custom.surfaceStyle, MiniAppSurfaceStyle.frosted);
      expect(custom.colors.primary, const Color(0xFF23635C));
      expect(custom.spacing.listRowVertical, 7.0);
      expect(custom.spacing.sectionGap, 8.0);
    });

    test('parses blueprint aliases cleanly (ios27-liquid-glass, comfortable density, nested palette)', () {
      final cfg = MiniAppThemeConfig.fromJson(const <String, dynamic>{
        'preset': 'ios27-liquid-glass',
        'density': 'comfortable',
        'colorScheme': 'auto',
        'fontFamily': 'serif',
        'palette': {
          'light': {
            'surface': '#FFFFFF',
            'text': '#1F1A17',
            'border': 'rgba(31, 26, 23, 0.10)',
          },
          'dark': {
            'surface': '#24201C',
            'text': '#F5EFE6',
          },
        },
      });
      expect(cfg.preset, MiniAppThemePreset.liquidGlass);
      expect(cfg.density, MiniAppDensity.regular);
      expect(cfg.colorScheme, MiniAppColorSchemePreference.system);
      expect(cfg.fontFamily, MiniAppFontFamily.editorial);
      expect(cfg.lightPalette?.text, const Color(0xFF1F1A17));
      expect(cfg.darkPalette?.surface, const Color(0xFF24201C));
    });
  });

  group('Parameter clamping & malformed input tolerance', () {
    test('clamps out-of-bounds parameters via both fromJson and direct resolution', () {
      final lowCfg = MiniAppThemeConfig.fromJson(const <String, dynamic>{
        'glassBlur': -50,
        'glassOpacity': 0.01,
        'radiusScale': 0.05,
        'typographyScale': 0.2,
      });
      expect(lowCfg.glassBlur, MiniAppThemeConfig.kMinGlassBlur);
      expect(lowCfg.glassOpacity, MiniAppThemeConfig.kMinGlassOpacity);
      expect(lowCfg.radiusScale, MiniAppThemeConfig.kMinRadiusScale);
      expect(lowCfg.typographyScale, MiniAppThemeConfig.kMinTypographyScale);

      final highCfg = MiniAppThemeConfig.fromJson(const <String, dynamic>{
        'glassBlur': 999,
        'glassOpacity': 3.5,
        'radiusScale': 9.0,
        'typographyScale': 5.0,
      });
      expect(highCfg.glassBlur, MiniAppThemeConfig.kMaxGlassBlur);
      expect(highCfg.glassOpacity, MiniAppThemeConfig.kMaxGlassOpacity);
      expect(highCfg.radiusScale, MiniAppThemeConfig.kMaxRadiusScale);
      expect(highCfg.typographyScale, MiniAppThemeConfig.kMaxTypographyScale);

      // Direct Dart construction with NaN/Infinity/out-of-range values.
      final resolvedBad = MiniAppThemeResolver.resolve(
        config: const MiniAppThemeConfig(
          glassBlur: double.infinity,
          glassOpacity: double.nan,
          radiusScale: -2.0,
          typographyScale: 99.0,
        ),
      );
      expect(resolvedBad.glassBlur, inInclusiveRange(0.0, 32.0));
      expect(resolvedBad.glassOpacity, inInclusiveRange(0.35, 1.0));
      expect(resolvedBad.radiusScale, MiniAppThemeConfig.kMinRadiusScale);
      expect(
        resolvedBad.typographyScale,
        MiniAppThemeConfig.kMaxTypographyScale,
      );
    });

    test('tolerates invalid colors and rejects unsafe remote/traversal background image paths', () {
      expect(MiniAppThemeColorUtils.parseColor('not-a-color'), isNull);
      expect(MiniAppThemeColorUtils.parseColor('#12'), isNull);
      expect(MiniAppThemeColorUtils.parseColor('#GGGGGG'), isNull);
      expect(MiniAppThemeColorUtils.parseColor('rgba(300, 0, 0, 0.5)'), isNull);
      expect(MiniAppThemeColorUtils.parseColor('rgba(10, 20, 30, 1.5)'), isNull);
      expect(MiniAppThemeColorUtils.parseColor('rgb(10, 20, 30, 0.5)'), isNull);
      expect(MiniAppThemeColorUtils.parseColor(12345), isNull);

      // Valid formats parse cleanly.
      expect(MiniAppThemeColorUtils.parseColor('#F0A'), const Color(0xFFFF00AA));
      expect(
        MiniAppThemeColorUtils.parseColor('#B85D3B'),
        const Color(0xFFB85D3B),
      );
      expect(
        MiniAppThemeColorUtils.parseColor('#11223380'),
        const Color(0x80112233),
      );
      expect(
        MiniAppThemeColorUtils.parseColor('0xCC112233'),
        const Color(0xCC112233),
      );
      expect(
        MiniAppThemeColorUtils.parseColor('rgba(31, 26, 23, 0.5)'),
        const Color.fromARGB(128, 31, 26, 23),
      );

      final cfg = MiniAppThemeConfig.fromJson(const <String, dynamic>{
        'preset': 'unknown-preset',
        'accentColor': '#ZZZZZZ',
        'glassBlur': 'not-a-number',
        'background': {
          'type': 'image',
          'imageAsset': 'https://evil.example/bg.png',
        },
        'lightPalette': {
          'surface': 'invalid-color',
          'text': '###',
        },
      });
      expect(cfg.preset, MiniAppThemePreset.liquidGlass);
      expect(cfg.background?.type, MiniAppBackgroundType.ambientGradient);
      expect(cfg.background?.imageAsset, isNull);
      expect(cfg.lightPalette, isNull);

      // Traversal path also rejected.
      expect(
        MiniAppBackgroundConfig.sanitizeImageAsset('../secrets/bg.png'),
        isNull,
      );
      expect(
        MiniAppBackgroundConfig.sanitizeImageAsset('assets/paper.png'),
        'assets/paper.png',
      );

      // Resolving with invalid accentColor falls back gracefully without throwing.
      final resolved = MiniAppThemeResolver.resolve(config: cfg);
      expect(resolved.colors.primary, isNotNull);
    });
  });

  group('WCAG contrast safety', () {
    test('auto-selects accessible onPrimary (>= 4.5:1) for arbitrary custom accents', () {
      const testAccents = <String>[
        '#FFFFFF',
        '#FFFF00',
        '#FACC15',
        '#84CC16',
        '#38BDF8',
        '#00A896',
        '#808080',
        '#E67E22',
        '#FF6B6B',
        '#1F5F87',
        '#1E3A8A',
        '#000000',
      ];

      for (final hex in testAccents) {
        final resolved = MiniAppThemeResolver.resolve(
          config: MiniAppThemeConfig(accentColor: hex),
          hostBrightness: Brightness.light,
        );
        final ratio = MiniAppThemeColorUtils.contrastRatio(
          resolved.colors.onPrimary,
          resolved.colors.primary,
        );
        expect(
          ratio,
          greaterThanOrEqualTo(MiniAppThemeColorUtils.kWcagAaContrast),
          reason: 'onPrimary contrast for $hex was only $ratio',
        );
      }

      // Bright yellow gets dark text; deep navy gets light text.
      final yellow = MiniAppThemeResolver.resolve(
        config: const MiniAppThemeConfig(accentColor: '#FDE047'),
      );
      expect(yellow.colors.onPrimary.computeLuminance(), lessThan(0.1));

      final navy = MiniAppThemeResolver.resolve(
        config: const MiniAppThemeConfig(accentColor: '#1E3A8A'),
      );
      expect(navy.colors.onPrimary.computeLuminance(), greaterThan(0.9));
    });

    test('repairs low-contrast custom palette text to maintain readability', () {
      final resolved = MiniAppThemeResolver.resolve(
        config: const MiniAppThemeConfig(
          preset: MiniAppThemePreset.custom,
          lightPalette: MiniAppPaletteOverride(
            surface: Color(0xFFFFFFFF),
            text: Color(0xFFE5E7EB), // intentionally unreadable light gray on white
          ),
        ),
        hostBrightness: Brightness.light,
      );
      final ratio = MiniAppThemeColorUtils.contrastRatio(
        resolved.colors.text,
        resolved.colors.surfaceSolid,
      );
      expect(ratio, greaterThanOrEqualTo(MiniAppThemeColorUtils.kWcagAaContrast));
    });
  });

  group('User override & accessibility guardrails', () {
    test('respects allowUserOverride == true vs false', () {
      const override = MiniAppUserThemeOverride(
        colorScheme: MiniAppColorSchemePreference.dark,
        preset: MiniAppThemePreset.editorial,
        accentColor: '#10B981',
        density: MiniAppDensity.spacious,
      );

      final allowed = MiniAppThemeResolver.resolve(
        config: const MiniAppThemeConfig(
          preset: MiniAppThemePreset.liquidGlass,
          colorScheme: MiniAppColorSchemePreference.light,
          accentColor: '#1F5F87',
          allowUserOverride: true,
        ),
        userOverride: override,
        hostBrightness: Brightness.light,
      );
      expect(allowed.brightness, Brightness.dark);
      expect(allowed.preset, MiniAppThemePreset.editorial);
      expect(allowed.colors.primary, const Color(0xFF10B981));
      expect(allowed.density, MiniAppDensity.spacious);

      final locked = MiniAppThemeResolver.resolve(
        config: const MiniAppThemeConfig(
          preset: MiniAppThemePreset.liquidGlass,
          colorScheme: MiniAppColorSchemePreference.light,
          accentColor: '#1F5F87',
          allowUserOverride: false,
        ),
        userOverride: override,
        hostBrightness: Brightness.dark,
      );
      expect(locked.brightness, Brightness.light);
      expect(locked.preset, MiniAppThemePreset.liquidGlass);
      expect(locked.colors.primary, const Color(0xFF1F5F87));
      expect(locked.density, MiniAppDensity.regular);
    });

    test('highContrast, reduceTransparency, solidTier forcibly degrade to opaque solid high-contrast surfaces even when allowUserOverride is false', () {
      const lockedGlass = MiniAppThemeConfig(
        preset: MiniAppThemePreset.liquidGlass,
        surfaceStyle: MiniAppSurfaceStyle.liquidGlass,
        glassBlur: 28.0,
        glassOpacity: 0.55,
        allowUserOverride: false,
      );

      // 1. highContrast == true
      final hc = MiniAppThemeResolver.resolve(
        config: lockedGlass,
        hostBrightness: Brightness.light,
        highContrast: true,
      );
      expect(hc.highContrast, isTrue);
      expect(hc.surfaceStyle, MiniAppSurfaceStyle.solid);
      expect(hc.requestedSurfaceStyle, MiniAppSurfaceStyle.liquidGlass);
      expect(hc.glassBlur, 0.0);
      expect(hc.glassOpacity, 1.0);
      expect(hc.surface.useBackdropBlur, isFalse);
      expect(hc.surface.borderWidth, 1.0);
      expect(hc.glassTier, GrassBagGlassTier.solid);
      expect(hc.colors.surface.a, closeTo(1.0, 0.001));
      expect(hc.colors.floatingSurface.a, closeTo(1.0, 0.001));
      expect(
        MiniAppThemeColorUtils.contrastRatio(
          hc.colors.text,
          hc.colors.surfaceSolid,
        ),
        greaterThanOrEqualTo(MiniAppThemeColorUtils.kWcagAaaContrast),
      );
      expect(
        MiniAppThemeColorUtils.contrastRatio(
          hc.colors.textSecondary,
          hc.colors.surfaceSolid,
        ),
        greaterThanOrEqualTo(MiniAppThemeColorUtils.kWcagAaContrast),
      );

      // 2. reduceTransparency == true
      final rt = MiniAppThemeResolver.resolve(
        config: lockedGlass,
        hostBrightness: Brightness.dark,
        reduceTransparency: true,
      );
      expect(rt.reduceTransparency, isTrue);
      expect(rt.surfaceStyle, MiniAppSurfaceStyle.solid);
      expect(rt.glassBlur, 0.0);
      expect(rt.glassOpacity, 1.0);
      expect(rt.colors.surface.a, closeTo(1.0, 0.001));

      // 3. solidTier == true & hostGlassTier == GrassBagGlassTier.solid
      final solid = MiniAppThemeResolver.resolve(
        config: lockedGlass,
        solidTier: true,
        reduceMotion: true,
      );
      expect(solid.surfaceStyle, MiniAppSurfaceStyle.solid);
      expect(solid.glassBlur, 0.0);
      expect(solid.reduceMotion, isTrue);
      expect(solid.reduceTransparency, isTrue);

      final hostSolid = MiniAppThemeResolver.resolve(
        config: lockedGlass,
        hostGlassTier: GrassBagGlassTier.solid,
      );
      expect(hostSolid.surfaceStyle, MiniAppSurfaceStyle.solid);
      expect(hostSolid.glassBlur, 0.0);

      // 4. User forceReduceTransparency always respected even if allowUserOverride == false.
      final userForceSolid = MiniAppThemeResolver.resolve(
        config: lockedGlass,
        userOverride: const MiniAppUserThemeOverride(
          preset: MiniAppThemePreset.editorial, // ignored because locked
          forceReduceTransparency: true, // always honored!
        ),
      );
      expect(userForceSolid.preset, MiniAppThemePreset.liquidGlass);
      expect(userForceSolid.surfaceStyle, MiniAppSurfaceStyle.solid);
      expect(userForceSolid.glassBlur, 0.0);
    });
  });

  group('toScriptMap() & MiniAppThemeScope', () {
    test('toScriptMap() produces complete, JSON-serializable TSX hook structure', () {
      final resolved = MiniAppThemeResolver.resolve(
        config: const MiniAppThemeConfig(
          preset: MiniAppThemePreset.editorial,
          accentColor: '#B85D3B',
          density: MiniAppDensity.spacious,
        ),
        hostBrightness: Brightness.dark,
        reduceMotion: true,
      );
      final map = resolved.toScriptMap();
      final encoded = jsonEncode(map);
      final decoded = jsonDecode(encoded) as Map<String, dynamic>;

      expect(decoded['preset'], 'editorial');
      expect(decoded['colorScheme'], 'dark');
      expect(decoded['isDark'], isTrue);
      expect(decoded['surfaceStyle'], 'solid');
      expect(decoded['density'], 'spacious');
      expect(decoded['fontFamily'], 'editorial');
      expect(decoded['reduceMotion'], isTrue);
      expect(decoded['highContrast'], isFalse);
      expect(decoded['glassTier'], 'solid');

      final colors = decoded['colors'] as Map<String, dynamic>;
      expect(colors['primary'], '#B85D3B');
      expect(colors['onPrimary'], isA<String>());
      expect(colors['surface'], isA<String>());
      expect(colors['background'], isA<String>());
      expect(colors['text'], isA<String>());
      expect(colors['textSecondary'], isA<String>());
      expect(colors['textMuted'], isA<String>());
      expect(colors['border'], isA<String>());
      expect(colors['ok'], isA<String>());
      expect(colors['warn'], isA<String>());
      expect(colors['error'], isA<String>());

      final radii = decoded['radii'] as Map<String, dynamic>;
      expect(radii.keys, containsAll(['sm', 'md', 'lg', 'xl', 'pill']));

      final spacing = decoded['spacing'] as Map<String, dynamic>;
      expect(
        spacing.keys,
        containsAll(['xs', 'sm', 'md', 'lg', 'listRowVertical', 'sectionGap']),
      );

      final typography = decoded['typography'] as Map<String, dynamic>;
      expect(typography['fontFamily'], 'editorial');
      expect(typography['bodyLineHeight'], closeTo(1.55, 0.001));
    });

    testWidgets('MiniAppThemeScope supplies theme to descendants and falls back cleanly', (tester) async {
      MiniAppThemeData? outsideMaybe;
      MiniAppThemeData? outsideOf;
      MiniAppThemeData? insideOf;

      final customTheme = MiniAppThemeResolver.resolve(
        config: const MiniAppThemeConfig(
          preset: MiniAppThemePreset.editorial,
          accentColor: '#B85D3B',
        ),
        hostBrightness: Brightness.light,
      );

      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (context) {
              outsideMaybe = MiniAppThemeScope.maybeOf(context);
              outsideOf = MiniAppThemeScope.of(context);
              return MiniAppThemeScope(
                theme: customTheme,
                child: Builder(
                  builder: (innerContext) {
                    insideOf = MiniAppThemeScope.of(innerContext);
                    return const SizedBox.shrink();
                  },
                ),
              );
            },
          ),
        ),
      );

      expect(outsideMaybe, isNull);
      expect(outsideOf?.preset, MiniAppThemePreset.liquidGlass);
      expect(insideOf, equals(customTheme));
      expect(insideOf?.preset, MiniAppThemePreset.editorial);
    });
  });

  group('GbMiniAppPackage & ScriptingPackageImporter theme round-trip', () {
    test('GbMiniAppPackage preserves legacy accent without theme and round-trips v3 theme cleanly', () {
      // 1. Legacy v2 JSON without `theme` field.
      final legacyJson = <String, dynamic>{
        'schemaVersion': 2,
        'id': 'legacy-counter',
        'name': 'Legacy Counter',
        'accent': 'emerald',
        'body': const <String, dynamic>{'type': 'column', 'children': []},
      };
      final legacyPkg = GbMiniAppPackage.fromJson(legacyJson);
      expect(legacyPkg.schemaVersion, 2);
      expect(legacyPkg.theme, isNull);
      expect(legacyPkg.accent, 'emerald');
      expect(legacyPkg.effectiveTheme.preset, MiniAppThemePreset.liquidGlass);
      expect(legacyPkg.effectiveTheme.accentColor, 'emerald');
      expect(legacyPkg.toJson().containsKey('theme'), isFalse);

      // Resolving legacy package uses emerald accent instead of discarding it!
      final legacyResolved = MiniAppThemeResolver.resolve(
        config: legacyPkg.theme,
        legacyAccent: legacyPkg.accent,
        hostBrightness: Brightness.light,
      );
      expect(legacyResolved.colors.primary, GrassBagAccent.moss.swatch);

      // 2. Modern v3 JSON with full `theme` config.
      final themedPkg = GbMiniAppPackage(
        id: 'ink-memo',
        name: '拾页笔记',
        accent: 'amber',
        theme: const MiniAppThemeConfig(
          preset: MiniAppThemePreset.editorial,
          surfaceStyle: MiniAppSurfaceStyle.solid,
          colorScheme: MiniAppColorSchemePreference.system,
          accentColor: '#B85D3B',
          glassBlur: 12,
          glassOpacity: 0.85,
          radiusScale: 0.75,
          typographyScale: 1.05,
          density: MiniAppDensity.spacious,
          fontFamily: MiniAppFontFamily.editorial,
          allowUserOverride: false,
          lightPalette: MiniAppPaletteOverride(
            surface: Color(0xFFFFFFFF),
            text: Color(0xFF1F1A17),
          ),
          darkPalette: MiniAppPaletteOverride(
            surface: Color(0xFF24201C),
            text: Color(0xFFF5EFE6),
          ),
          background: MiniAppBackgroundConfig(
            type: MiniAppBackgroundType.ambientGradient,
            light: MiniAppBackgroundTone(
              top: Color(0xFFFBF8F3),
              bottom: Color(0xFFF4EFE6),
            ),
          ),
        ),
        initialPage: 'home',
        pages: const <String, GbMiniAppPageSpec>{
          'home': GbMiniAppPageSpec(
            id: 'home',
            title: '首页',
            body: <String, dynamic>{'type': 'column', 'children': []},
          ),
        },
      );

      final roundTripJson =
          jsonDecode(themedPkg.toPrettyJson()) as Map<String, dynamic>;
      final restored = GbMiniAppPackage.fromJson(roundTripJson);
      expect(restored.schemaVersion, kGbUiProtocolVersion);
      expect(restored.theme, equals(themedPkg.theme));
      expect(restored.effectiveTheme.accentColor, '#B85D3B');
      expect(restored.effectiveTheme.allowUserOverride, isFalse);
    });

    test('ScriptingPackageImporter round-trips .scripting ZIP archives with and without theme', () {
      // 1. Archive WITH theme in script.json.
      final themedPkg = GbMiniAppPackage(
        id: 'focus-flow',
        name: '澄息',
        subtitle: '专注计时',
        accent: 'teal',
        theme: const MiniAppThemeConfig(
          preset: MiniAppThemePreset.editorial,
          accentColor: '#B85D3B',
          radiusScale: 0.75,
          density: MiniAppDensity.compact,
          fontFamily: MiniAppFontFamily.editorial,
          allowUserOverride: true,
        ),
        runtimeKind: GbMiniAppRuntimeKind.scripting,
        initialPage: 'home',
        pages: const <String, GbMiniAppPageSpec>{},
        entryFile: 'index.tsx',
        files: const <String, String>{'index.tsx': _sampleTsx},
      );

      final exportedBytes =
          ScriptingPackageImporter.exportAsScriptingZipBytes(themedPkg);
      final reimported = ScriptingPackageImporter.importFromArchiveBytes(
        exportedBytes,
        fileName: 'focus-flow.scripting',
      );
      expect(reimported.ok, isTrue, reason: '${reimported.errors}');
      final restoredPkg = reimported.package!;
      expect(restoredPkg.theme, isNotNull);
      expect(restoredPkg.theme!.preset, MiniAppThemePreset.editorial);
      expect(restoredPkg.theme!.accentColor, '#B85D3B');
      expect(restoredPkg.theme!.radiusScale, closeTo(0.75, 0.001));
      expect(restoredPkg.theme!.density, MiniAppDensity.compact);
      expect(restoredPkg.theme!.fontFamily, MiniAppFontFamily.editorial);

      // 2. Legacy .scripting archive WITHOUT `theme` in script.json.
      final legacyScriptJson = jsonEncode(const <String, dynamic>{
        'name': 'Old Script',
        'description': 'Legacy iOS script',
        'icon': 'bolt.fill',
        'color': 'green',
        'version': '1.0.0',
      });
      final legacyZip = ScriptingPackageImporter.buildStoredZip(<String, Uint8List>{
        'OldScript/script.json': Uint8List.fromList(utf8.encode(legacyScriptJson)),
        'OldScript/index.tsx': Uint8List.fromList(utf8.encode(_sampleTsx)),
      });
      final legacyImported = ScriptingPackageImporter.importFromArchiveBytes(
        legacyZip,
        fileName: 'OldScript.scripting',
      );
      expect(legacyImported.ok, isTrue, reason: '${legacyImported.errors}');
      final legacyPkg = legacyImported.package!;
      expect(legacyPkg.theme, isNull);
      expect(legacyPkg.accent, 'emerald');
      expect(legacyPkg.effectiveTheme.preset, MiniAppThemePreset.liquidGlass);
      expect(legacyPkg.effectiveTheme.accentColor, 'emerald');
      expect(
        ScriptingPackageImporter.buildScriptJson(legacyPkg).containsKey('theme'),
        isFalse,
      );

      // 3. Archive with malformed `theme` field does not break import.
      final brokenThemeScriptJson = jsonEncode(const <String, dynamic>{
        'name': 'Broken Theme Script',
        'color': 'orange',
        'theme': 'not-an-object',
      });
      final brokenZip = ScriptingPackageImporter.buildStoredZip(<String, Uint8List>{
        'Broken/script.json':
            Uint8List.fromList(utf8.encode(brokenThemeScriptJson)),
        'Broken/index.tsx': Uint8List.fromList(utf8.encode(_sampleTsx)),
      });
      final brokenImported = ScriptingPackageImporter.importFromArchiveBytes(
        brokenZip,
        fileName: 'Broken.scripting',
      );
      expect(brokenImported.ok, isTrue);
      expect(brokenImported.package!.theme, isNull);
      expect(brokenImported.package!.accent, 'amber');
      expect(brokenImported.package!.effectiveTheme.accentColor, 'amber');
    });
  });
}
