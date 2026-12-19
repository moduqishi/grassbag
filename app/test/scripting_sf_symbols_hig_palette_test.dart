import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/cupertino.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/theme/apple_native_widgets.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui_adapter/flutter_impeller_backend.dart';

/// Minimal valid 1x1 transparent PNG bytes for testing native SF Symbol image decoding.
final Uint8List _kTinyTransparentPng = Uint8List.fromList(<int>[
  0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A,
  0x00, 0x00, 0x00, 0x0D, 0x49, 0x48, 0x44, 0x52,
  0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01,
  0x08, 0x06, 0x00, 0x00, 0x00, 0x1F, 0x15, 0xC4,
  0x89, 0x00, 0x00, 0x00, 0x0A, 0x49, 0x44, 0x41,
  0x54, 0x78, 0x9C, 0x63, 0x00, 0x01, 0x00, 0x00,
  0x05, 0x00, 0x01, 0x0D, 0x0A, 0x2D, 0xB4, 0x00,
  0x00, 0x00, 0x00, 0x49, 0x45, 0x4E, 0x44, 0xAE,
  0x42, 0x60, 0x82,
]);

void main() {
  group('ScriptingHigPalette (Strict Apple iOS HIG Light & Dark)', () {
    test('matches exact official iOS HIG chromatic system colors in light & dark mode', () {
      const expectedLight = <String, Color>{
        'blue': Color(0xFF007AFF),
        'brown': Color(0xFFA2845E),
        'cyan': Color(0xFF32ADE6),
        'green': Color(0xFF34C759),
        'indigo': Color(0xFF5856D6),
        'mint': Color(0xFF00C7BE),
        'orange': Color(0xFFFF9500),
        'pink': Color(0xFFFF2D55),
        'purple': Color(0xFFAF52DE),
        'red': Color(0xFFFF3B30),
        'teal': Color(0xFF30B0C7),
        'yellow': Color(0xFFFFCC00),
      };
      const expectedDark = <String, Color>{
        'blue': Color(0xFF0A84FF),
        'brown': Color(0xFFAC8E68),
        'cyan': Color(0xFF64D2FF),
        'green': Color(0xFF30D158),
        'indigo': Color(0xFF5E5CE6),
        'mint': Color(0xFF63E6E2),
        'orange': Color(0xFFFF9F0A),
        'pink': Color(0xFFFF375F),
        'purple': Color(0xFFBF5AF2),
        'red': Color(0xFFFF453A),
        'teal': Color(0xFF40C8E0),
        'yellow': Color(0xFFFFD60A),
      };

      for (final entry in expectedLight.entries) {
        expect(
          ScriptingHigPalette.resolve(entry.key, isDark: false),
          entry.value,
          reason: 'Light HIG mismatch for ${entry.key}',
        );
        expect(
          ScriptingHigPalette.resolve('system${entry.key}', isDark: false),
          entry.value,
          reason: 'Light HIG mismatch for system${entry.key}',
        );
      }
      for (final entry in expectedDark.entries) {
        expect(
          ScriptingHigPalette.resolve(entry.key, isDark: true),
          entry.value,
          reason: 'Dark HIG mismatch for ${entry.key}',
        );
        expect(
          ScriptingHigPalette.resolve('system${entry.key}', isDark: true),
          entry.value,
          reason: 'Dark HIG mismatch for system${entry.key}',
        );
      }
    });

    test('matches exact iOS HIG grays, labels, backgrounds, and separators', () {
      const expectedLight = <String, Color>{
        'gray': Color(0xFF8E8E93),
        'gray2': Color(0xFFAEAEB2),
        'gray3': Color(0xFFC7C7CC),
        'gray4': Color(0xFFD1D1D6),
        'gray5': Color(0xFFE5E5EA),
        'gray6': Color(0xFFF2F2F7),
        'label': Color(0xFF000000),
        'secondaryLabel': Color(0x993C3C43),
        'tertiaryLabel': Color(0x4D3C3C43),
        'quaternaryLabel': Color(0x2E3C3C43),
        'systemBackground': Color(0xFFFFFFFF),
        'secondarySystemBackground': Color(0xFFF2F2F7),
        'tertiarySystemBackground': Color(0xFFFFFFFF),
        'systemGroupedBackground': Color(0xFFF2F2F7),
        'secondarySystemGroupedBackground': Color(0xFFFFFFFF),
        'tertiarySystemGroupedBackground': Color(0xFFF2F2F7),
        'separator': Color(0x4A3C3C43),
        'opaqueSeparator': Color(0xFFC6C6C8),
      };
      const expectedDark = <String, Color>{
        'gray': Color(0xFF8E8E93),
        'gray2': Color(0xFF636366),
        'gray3': Color(0xFF48484A),
        'gray4': Color(0xFF3A3A3C),
        'gray5': Color(0xFF2C2C2E),
        'gray6': Color(0xFF1C1C1E),
        'label': Color(0xFFFFFFFF),
        'secondaryLabel': Color(0x99EBEBF5),
        'tertiaryLabel': Color(0x4DEBEBF5),
        'quaternaryLabel': Color(0x2EEBEBF5),
        'systemBackground': Color(0xFF000000),
        'secondarySystemBackground': Color(0xFF1C1C1E),
        'tertiarySystemBackground': Color(0xFF2C2C2E),
        'systemGroupedBackground': Color(0xFF000000),
        'secondarySystemGroupedBackground': Color(0xFF1C1C1E),
        'tertiarySystemGroupedBackground': Color(0xFF2C2C2E),
        'separator': Color(0x99545458),
        'opaqueSeparator': Color(0xFF38383A),
      };

      for (final entry in expectedLight.entries) {
        expect(
          ScriptingHigPalette.resolve(entry.key, isDark: false),
          entry.value,
          reason: 'Light HIG mismatch for ${entry.key}',
        );
      }
      for (final entry in expectedDark.entries) {
        expect(
          ScriptingHigPalette.resolve(entry.key, isDark: true),
          entry.value,
          reason: 'Dark HIG mismatch for ${entry.key}',
        );
      }
    });

    test('GrassBagUiAdapter.resolveColor uses fixed HIG teal and supports strictHig mode', () {
      final light = GrassBagTokens.resolve(GrassBagAccent.teal, Brightness.light);
      final dark = GrassBagTokens.resolve(GrassBagAccent.teal, Brightness.dark);

      expect(GrassBagUiAdapter.resolveColor('teal', light), const Color(0xFF30B0C7));
      expect(GrassBagUiAdapter.resolveColor('teal', dark), const Color(0xFF40C8E0));
      expect(GrassBagUiAdapter.resolveColor('systemTeal', light), const Color(0xFF30B0C7));
      expect(GrassBagUiAdapter.resolveColor('systemTeal', dark), const Color(0xFF40C8E0));
      expect(GrassBagUiAdapter.resolveColor('gray2', dark), const Color(0xFF636366));
      expect(GrassBagUiAdapter.resolveColor('gray6', light), const Color(0xFFF2F2F7));

      // strictHig returns exact Apple HIG surfaces & labels
      expect(
        GrassBagUiAdapter.resolveColor('systemBackground', light, strictHig: true),
        const Color(0xFFFFFFFF),
      );
      expect(
        GrassBagUiAdapter.resolveColor('secondarySystemBackground', light, strictHig: true),
        const Color(0xFFF2F2F7),
      );
      expect(
        GrassBagUiAdapter.resolveColor('opaqueSeparator', dark, strictHig: true),
        const Color(0xFF38383A),
      );
    });
  });

  group('SF Symbols Expanded Mapping & Smart Variant Fallback', () {
    test('contains at least 500 exact SF Symbol mappings and resolves audited symbols accurately', () {
      expect(GrassBagUiAdapter.sfSymbolMapCount, greaterThanOrEqualTo(500));

      expect(GrassBagUiAdapter.resolveIcon('folder.badge.plus'), CupertinoIcons.folder_badge_plus);
      expect(GrassBagUiAdapter.resolveIcon('sparkles.rectangle.stack'), CupertinoIcons.rectangle_stack_fill);
      expect(GrassBagUiAdapter.resolveIcon('waveform.path.ecg'), CupertinoIcons.waveform_path_ecg);
      expect(GrassBagUiAdapter.resolveIcon('arrow.triangle.2.circlepath'), CupertinoIcons.arrow_2_circlepath);
      expect(GrassBagUiAdapter.resolveIcon('dollarsign.circle.fill'), CupertinoIcons.money_dollar_circle_fill);
      expect(GrassBagUiAdapter.resolveIcon('doc.text.magnifyingglass'), CupertinoIcons.doc_text_search);
      expect(
        GrassBagUiAdapter.resolveIcon('chevron.left.forwardslash.chevron.right'),
        CupertinoIcons.chevron_left_slash_chevron_right,
      );
      expect(GrassBagUiAdapter.resolveIcon('thermometer.sun'), CupertinoIcons.thermometer_sun);
      expect(GrassBagUiAdapter.resolveIcon('envelope.badge.fill'), CupertinoIcons.envelope_badge_fill);
      expect(GrassBagUiAdapter.resolveIcon('lock.shield.fill'), CupertinoIcons.lock_shield_fill);
    });

    test('intelligently resolves unseen .fill / .circle / .square / .badge variants without falling back to sparkles', () {
      const unseenVariants = <String>[
        'folder.badge.gearshape.fill',
        'bell.badge.waveform.fill',
        'alarm.waves.left.and.right.fill',
        'heart.rectangle.fill',
        'bookmark.square.fill',
        'paperplane.circle.fill',
        'cloud.drizzle.circle.fill',
        'calendar.badge.checkmark',
        'gearshape.circle.fill',
        'tray.and.arrow.down.fill',
      ];
      for (final symbol in unseenVariants) {
        final resolved = GrassBagUiAdapter.resolveIcon(symbol);
        expect(
          resolved,
          isNot(CupertinoIcons.sparkles),
          reason: 'Expected smart variant match for $symbol instead of sparkles fallback',
        );
      }

      // Completely unknown non-matching symbol still respects custom fallback
      expect(
        GrassBagUiAdapter.resolveIcon('nonexistent.zyxwv.glyph', fallback: CupertinoIcons.question_circle),
        CupertinoIcons.question_circle,
      );
    });

    test('supports imageScale sizing and symbolRenderingMode color strategies', () {
      expect(GrassBagUiAdapter.resolveImageScale('small', baseSize: 20), closeTo(15.6, 0.01));
      expect(GrassBagUiAdapter.resolveImageScale('medium', baseSize: 20), 20.0);
      expect(GrassBagUiAdapter.resolveImageScale('large', baseSize: 20), closeTo(25.2, 0.01));

      expect(SfSymbolScale.parse('small'), SfSymbolScale.small);
      expect(SfSymbolScale.parse('large'), SfSymbolScale.large);
      expect(SfSymbolScale.parse('unknown'), SfSymbolScale.medium);

      expect(SfSymbolRenderingMode.parse('hierarchical'), SfSymbolRenderingMode.hierarchical);
      expect(SfSymbolRenderingMode.parse('palette'), SfSymbolRenderingMode.palette);
      expect(SfSymbolRenderingMode.parse('multicolor'), SfSymbolRenderingMode.multicolor);
      expect(SfSymbolRenderingMode.parse(null), SfSymbolRenderingMode.monochrome);

      const primary = Color(0xFF007AFF);
      const secondary = Color(0xFFFF9500);
      expect(
        GrassBagUiAdapter.resolveSymbolFallbackColor(
          name: 'heart.fill',
          renderingMode: 'monochrome',
          primaryColor: primary,
        ),
        primary,
      );
      expect(
        GrassBagUiAdapter.resolveSymbolFallbackColor(
          name: 'heart.fill',
          renderingMode: 'palette',
          primaryColor: primary,
          paletteColors: const <Color>[secondary, primary],
        ),
        secondary,
      );
      expect(
        GrassBagUiAdapter.resolveSymbolFallbackColor(
          name: 'heart.fill',
          renderingMode: 'multicolor',
          primaryColor: primary,
          isDark: false,
        ),
        ScriptingHigPalette.red(isDark: false),
      );
      final hierarchical = GrassBagUiAdapter.resolveSymbolFallbackColor(
        name: 'star.fill',
        renderingMode: 'hierarchical',
        primaryColor: primary,
      );
      expect(hierarchical, isNotNull);
      expect(hierarchical!.a, lessThan(1.0));
    });
  });

  group('NativeSfSymbolImageProvider Cache, Deduplication & Degradation', () {
    setUp(() {
      NativeSfSymbolImageProvider.clearCache();
      NativeSfSymbolImageProvider.maxCacheEntries = 384;
      NativeSfSymbolImageProvider.maxCacheBytes = 12 * 1024 * 1024;
      NativeSfSymbolImageProvider.debugForceNativeSupported = true;
      NativeSfSymbolImageProvider.debugNativeRendererOverride = null;
    });

    tearDown(() {
      NativeSfSymbolImageProvider.clearCache();
      NativeSfSymbolImageProvider.debugForceNativeSupported = null;
      NativeSfSymbolImageProvider.debugNativeRendererOverride = null;
    });

    test('serializes channel args, caches hits & misses, and deduplicates concurrent calls', () async {
      var callCount = 0;
      Map<String, Object?>? capturedArgs;
      final completer = Completer<Uint8List?>();

      NativeSfSymbolImageProvider.debugNativeRendererOverride = (args) {
        callCount += 1;
        capturedArgs = args;
        return completer.future;
      };

      final provider = NativeSfSymbolImageProvider(
        name: 'waveform.path.ecg',
        pointSize: 24,
        weight: FontWeight.w600,
        scale: SfSymbolScale.large,
        renderingMode: SfSymbolRenderingMode.palette,
        colors: const <Color>[Color(0xFF30B0C7), Color(0xFFFF3B30)],
        variableValue: 0.75,
        devicePixelRatio: 3.0,
      );

      // Fire 3 concurrent fetches for the same symbol: should invoke native only once
      final f1 = provider.fetchPngBytes();
      final f2 = provider.fetchPngBytes();
      final f3 = provider.fetchPngBytes();
      completer.complete(_kTinyTransparentPng);

      final results = await Future.wait(<Future<Uint8List?>>[f1, f2, f3]);
      expect(callCount, 1);
      expect(results[0], _kTinyTransparentPng);
      expect(results[1], _kTinyTransparentPng);
      expect(results[2], _kTinyTransparentPng);

      expect(capturedArgs, isNotNull);
      expect(capturedArgs!['name'], 'waveform.path.ecg');
      expect(capturedArgs!['pointSize'], 24.0);
      expect(capturedArgs!['weight'], 'semibold');
      expect(capturedArgs!['scale'], 'large');
      expect(capturedArgs!['renderingMode'], 'palette');
      expect(capturedArgs!['colors'], <String>['#FF30B0C7', '#FFFF3B30']);
      expect(capturedArgs!['variableValue'], 0.75);
      expect(capturedArgs!['devicePixelRatio'], 3.0);

      // Subsequent fetch hits LRU cache with 0 additional native calls
      final cached = await provider.fetchPngBytes();
      expect(cached, _kTinyTransparentPng);
      expect(callCount, 1);
      expect(NativeSfSymbolImageProvider.isCached(provider.cacheKey), isTrue);

      // Negative lookup (missing symbol) is cached so native isn't spammed
      var missCalls = 0;
      NativeSfSymbolImageProvider.debugNativeRendererOverride = (_) async {
        missCalls += 1;
        return null;
      };
      final missing = NativeSfSymbolImageProvider(name: 'does.not.exist.symbol');
      expect(await missing.fetchPngBytes(), isNull);
      expect(await missing.fetchPngBytes(), isNull);
      expect(missCalls, 1);
    });

    test('evicts oldest entries when exceeding LRU capacity', () async {
      NativeSfSymbolImageProvider.maxCacheEntries = 2;
      NativeSfSymbolImageProvider.debugNativeRendererOverride = (_) async => _kTinyTransparentPng;

      final p1 = NativeSfSymbolImageProvider(name: 'folder.badge.plus');
      final p2 = NativeSfSymbolImageProvider(name: 'waveform.path.ecg');
      final p3 = NativeSfSymbolImageProvider(name: 'sparkles.rectangle.stack');

      await p1.fetchPngBytes();
      await p2.fetchPngBytes();
      // Touch p1 so p2 becomes least-recently-used
      await p1.fetchPngBytes();
      await p3.fetchPngBytes();

      expect(NativeSfSymbolImageProvider.cacheLength, 2);
      expect(NativeSfSymbolImageProvider.isCached(p1.cacheKey), isTrue);
      expect(NativeSfSymbolImageProvider.isCached(p3.cacheKey), isTrue);
      expect(NativeSfSymbolImageProvider.isCached(p2.cacheKey), isFalse);
    });

    test('returns null cleanly when native rendering is unsupported (Android / Web)', () async {
      NativeSfSymbolImageProvider.debugForceNativeSupported = false;
      var called = false;
      NativeSfSymbolImageProvider.debugNativeRendererOverride = (_) async {
        called = true;
        return _kTinyTransparentPng;
      };

      final provider = NativeSfSymbolImageProvider(name: 'folder.badge.plus');
      expect(await provider.fetchPngBytes(), isNull);
      expect(called, isFalse);
    });

    testWidgets('SfSymbolWidget degrades to mapped Cupertino Icon when native is disabled or returns null', (tester) async {
      NativeSfSymbolImageProvider.debugForceNativeSupported = false;

      await tester.pumpWidget(
        const CupertinoApp(
          home: Center(
            child: SfSymbolWidget(
              'folder.badge.plus',
              size: 22,
              scale: SfSymbolScale.large,
              color: Color(0xFF30B0C7),
            ),
          ),
        ),
      );

      final iconFinder = find.byIcon(CupertinoIcons.folder_badge_plus);
      expect(iconFinder, findsOneWidget);
      final iconWidget = tester.widget<Icon>(iconFinder);
      expect(iconWidget.size, closeTo(22 * 1.26, 0.01));
      expect(iconWidget.color, const Color(0xFF30B0C7));

      // Now enable native mode, but simulate an unknown symbol returning null -> errorBuilder degrades to Icon
      NativeSfSymbolImageProvider.debugForceNativeSupported = true;
      NativeSfSymbolImageProvider.debugNativeRendererOverride = (_) async => null;

      await tester.pumpWidget(
        const CupertinoApp(
          home: Center(
            child: SfSymbolWidget(
              'waveform.path.ecg',
              size: 20,
              color: Color(0xFF40C8E0),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.byIcon(CupertinoIcons.waveform_path_ecg), findsOneWidget);
    });
  });
}
