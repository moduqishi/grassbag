import 'dart:io';

import 'package:flutter/cupertino.dart';
import 'package:flutter/foundation.dart' show debugDefaultTargetPlatformOverride;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/state/app_state.dart';
import 'package:grassbag/theme/grassbag_glass.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui/common/qr_pair_scanner_page.dart';
import 'package:grassbag/ui/features/mini_apps_page.dart';
import 'package:grassbag/ui_adapter/ui_adapter.dart';
import 'package:liquid_glass_widgets/liquid_glass_widgets.dart';
import 'package:mobile_scanner/mobile_scanner.dart';
import 'package:shared_preferences/shared_preferences.dart';

Widget _wrapMiniAppBuilder({
  required ProviderContainer container,
  required Brightness brightness,
  required bool isTemporaryChat,
}) {
  final tokens = GrassBagTokens.resolve(GrassBagAccent.teal, brightness);
  return UncontrolledProviderScope(
    container: container,
    child: GrassBagUiAdapterScope(
      backend: FlutterImpellerUiBackend.instance,
      child: MaterialApp(
        theme: tokens.toMaterialTheme(),
        builder: (_, child) => GlassAccessibilityScope(
          child: child ?? const SizedBox.shrink(),
        ),
        home: Scaffold(
          body: SingleChildScrollView(
            padding: const EdgeInsets.all(16),
            child: MiniAppAiBuilderSheetContent(
              isTemporaryChat: isTemporaryChat,
              initialShowSwatches: true,
              supportsRpcTools: true,
              kernelName: 'AuroraCore',
              glassTier: GrassBagGlassTier.frosted,
              hasExistingDraft: () => false,
              onSubmitBrief: (_, __, ___) async => true,
              onOpenManualEditor: (_) {},
            ),
          ),
        ),
      ),
    ),
  );
}

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    GrassBagController.disableAutoAppUpdateCheck = true;
  });

  group('R20-B2 source-level Liquid Glass invariants', () {
    test('qr_pair_scanner_page removes diffuse beam shadow, 45° rim shader, and hardcoded torch amber', () {
      final src = File('lib/ui/common/qr_pair_scanner_page.dart').readAsStringSync();

      // No hardcoded active torch hex colors
      expect(src, isNot(contains('0x52D97706')));
      expect(src, isNot(contains('0xFFFDE68A')));
      expect(src, contains('darkTokens.warn.withValues(alpha: 0.22)'));

      // Cutout painter uses uniform translucent neutral hairline rim instead of 45° gradient
      final painterStart = src.indexOf('class _ScannerCutoutPainter');
      expect(painterStart, greaterThan(0));
      final painterSrc = src.substring(painterStart);
      expect(painterSrc, isNot(contains('LinearGradient')));
      expect(painterSrc, isNot(contains('.createShader(rect)')));
      expect(painterSrc, contains('strokeWidth = 0.8'));
      expect(painterSrc, contains('Colors.white.withValues(alpha: 0.24)'));

      // Scan beam has no colored diffuse BoxShadow
      final beamStart = src.indexOf('Animated luminous scan beam');
      final beamEnd = src.indexOf('GbMacTitlebarStrip');
      expect(beamStart, greaterThan(0));
      expect(beamEnd, greaterThan(beamStart));
      final beamSrc = src.substring(beamStart, beamEnd);
      expect(beamSrc, isNot(contains('boxShadow')));
      expect(beamSrc, isNot(contains('BoxShadow(')));
    });

    test('mini_apps_page uses vertical ambient gradient, zero raw Opacity, and single swatch ring', () {
      final src = File('lib/ui/features/mini_apps_page.dart').readAsStringSync();

      // Zero raw Opacity(...) widget wrappers anywhere in mini_apps_page.dart
      expect(RegExp(r'\bOpacity\s*\(').hasMatch(src), isFalse);

      // Liquid glass preset thumbnail uses vertical ambient transition
      final previewStart = src.indexOf('Widget _buildLiquidGlassPreview()');
      final previewEnd = src.indexOf('Widget _buildMinimalFlatPreview()');
      expect(previewStart, greaterThan(0));
      expect(previewEnd, greaterThan(previewStart));
      final previewSrc = src.substring(previewStart, previewEnd);
      expect(previewSrc, contains('Alignment.topCenter'));
      expect(previewSrc, contains('Alignment.bottomCenter'));
      expect(previewSrc, isNot(contains('Alignment.topLeft')));
      expect(previewSrc, isNot(contains('Alignment.bottomRight')));

      // Swatch dot hides inner border when selected so no double border appears
      final swatchStart = src.indexOf('class _AccentSwatchDot');
      final swatchEnd = src.indexOf('class _CapabilityToggleRow');
      expect(swatchStart, greaterThan(0));
      expect(swatchEnd, greaterThan(swatchStart));
      final swatchSrc = src.substring(swatchStart, swatchEnd);
      expect(swatchSrc, contains('color == null && !selected'));

      // CapabilityToggleRow never wraps GrassBagGlassSwitch in Opacity or GrassBagControlledOpacity
      final toggleSrc = src.substring(swatchEnd, src.indexOf('class MiniAppEditorPage'));
      expect(toggleSrc, isNot(contains('Opacity(')));
      expect(toggleSrc, isNot(contains('GrassBagControlledOpacity')));
    });
  });

  group('R20-B2 widget regression checks', () {
    testWidgets('QrPairScannerPage active torch uses darkTokens.warn tint and clean beam without BoxShadow', (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      const methodChannel = MethodChannel(
        'dev.steenbakker.mobile_scanner/scanner/method',
      );
      const eventChannel = MethodChannel(
        'dev.steenbakker.mobile_scanner/scanner/event',
      );
      const orientChannel = MethodChannel(
        'dev.steenbakker.mobile_scanner/scanner/deviceOrientation',
      );
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(methodChannel, (call) async {
        switch (call.method) {
          case 'state':
            return 1;
          case 'request':
            return true;
          case 'start':
            return <String, Object?>{
              'textureId': 1,
              'size': <String, Object?>{'width': 1080.0, 'height': 1920.0},
              'cameraDirection': CameraFacing.back.rawValue,
              'currentTorchState': TorchState.on.rawValue,
              'numberOfCameras': 1,
              'initialDeviceOrientation': 'PORTRAIT_UP',
            };
          default:
            return null;
        }
      });
      messenger.setMockMethodCallHandler(eventChannel, (call) async => null);
      messenger.setMockMethodCallHandler(orientChannel, (call) async => null);
      addTearDown(() {
        messenger.setMockMethodCallHandler(methodChannel, null);
        messenger.setMockMethodCallHandler(eventChannel, null);
        messenger.setMockMethodCallHandler(orientChannel, null);
      });

      final container = ProviderContainer();
      addTearDown(container.dispose);
      container.read(appProvider.notifier).setGlassTier(GrassBagGlassTier.frosted);
      final darkTokens = GrassBagTokens.resolve(
        container.read(appProvider).accent,
        Brightness.dark,
      );

      try {
        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: container,
            child: GrassBagUiAdapterScope(
              backend: FlutterImpellerUiBackend.instance,
              child: MaterialApp(
                theme: darkTokens.toMaterialTheme(),
                builder: (_, child) => GlassAccessibilityScope(
                  child: child ?? const SizedBox.shrink(),
                ),
                home: const QrPairScannerPage(),
              ),
            ),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 250));

        // Active torch glass circle button uses semantic darkTokens.warn tint
        final torchFinder = find.byWidgetPredicate(
          (w) =>
              w is GrassBagGlassCircleButton &&
              w.icon == CupertinoIcons.bolt_fill,
        );
        expect(torchFinder, findsOneWidget);
        final torchButton = tester.widget<GrassBagGlassCircleButton>(torchFinder);
        expect(torchButton.iconColor, equals(darkTokens.warn));
        expect(
          torchButton.tintColor,
          equals(darkTokens.warn.withValues(alpha: 0.22)),
        );

        // Scan beam container renders a clean gradient with zero BoxShadow
        final beamFinder = find.byWidgetPredicate((w) {
          if (w is! Container) return false;
          final d = w.decoration;
          if (d is! BoxDecoration) return false;
          final g = d.gradient;
          return d.borderRadius == BorderRadius.circular(999) &&
              g is LinearGradient &&
              g.colors.length == 5;
        });
        expect(beamFinder, findsOneWidget);
        final beamContainer = tester.widget<Container>(beamFinder);
        final beamDeco = beamContainer.decoration! as BoxDecoration;
        expect(beamDeco.boxShadow, isNull);

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(milliseconds: 250));
      } finally {
        debugDefaultTargetPlatformOverride = null;
      }
    });

    for (final brightness in [Brightness.light, Brightness.dark]) {
      final mode = brightness == Brightness.dark ? 'dark' : 'light';
      testWidgets('MiniAppAiBuilderSheetContent ($mode disabled) avoids raw Opacity and keeps single swatch ring', (tester) async {
        final container = ProviderContainer();
        addTearDown(container.dispose);

        await tester.pumpWidget(
          _wrapMiniAppBuilder(
            container: container,
            brightness: brightness,
            isTemporaryChat: true,
          ),
        );
        await tester.pump(const Duration(milliseconds: 250));

        // Zero raw Opacity ancestors wrapping the builder sheet controls fixed in R20-B2
        for (final key in const [
          ValueKey('ai-builder-copy'),
          ValueKey('ai-builder-swatch-auto'),
          ValueKey('ai-builder-preset-liquidGlass'),
          ValueKey('ai-builder-skill-switch'),
          ValueKey('ai-builder-inapp-ai-switch'),
        ]) {
          final target = find.byKey(key);
          expect(target, findsOneWidget);
          expect(
            find.ancestor(of: target, matching: find.byType(Opacity)),
            findsNothing,
          );
        }

        // Glass switches must never be wrapped by Opacity or GrassBagControlledOpacity
        for (final key in const [
          ValueKey('ai-builder-skill-switch'),
          ValueKey('ai-builder-inapp-ai-switch'),
        ]) {
          final sw = find.byKey(key);
          expect(
            find.ancestor(
              of: sw,
              matching: find.byType(GrassBagControlledOpacity),
            ),
            findsNothing,
          );
        }

        // Auto swatch when selected has only the outer ring border (no inner Border.all)
        final autoSwatch = find.byKey(const ValueKey('ai-builder-swatch-auto'));
        expect(autoSwatch, findsOneWidget);
        final borderedCircles = find.descendant(
          of: autoSwatch,
          matching: find.byWidgetPredicate((w) {
            if (w is! Container) return false;
            final d = w.decoration;
            return d is BoxDecoration &&
                d.shape == BoxShape.circle &&
                d.border != null;
          }),
        );
        expect(borderedCircles, findsOneWidget);

        // Disabled preset cards use GrassBagControlledOpacity instead of raw Opacity
        final presetCard = find.byKey(
          const ValueKey('ai-builder-preset-liquidGlass'),
        );
        expect(
          find.descendant(
            of: presetCard,
            matching: find.byType(GrassBagControlledOpacity),
          ),
          findsOneWidget,
        );

        // Copy button stays directly attenuated with zero Opacity wrapper
        final copyBtn = find.byKey(const ValueKey('ai-builder-copy'));
        expect(copyBtn, findsOneWidget);
        expect(
          find.ancestor(of: copyBtn, matching: find.byType(Opacity)),
          findsNothing,
        );
        expect(
          find.ancestor(
            of: copyBtn,
            matching: find.byType(GrassBagControlledOpacity),
          ),
          findsNothing,
        );

        // Verify liquidGlass preview uses vertical ambient gradient (topCenter -> bottomCenter)
        final verticalPreviewBg = find.descendant(
          of: presetCard,
          matching: find.byWidgetPredicate((w) {
            if (w is! DecoratedBox) return false;
            final d = w.decoration;
            if (d is! BoxDecoration) return false;
            final g = d.gradient;
            return g is LinearGradient &&
                g.begin == Alignment.topCenter &&
                g.end == Alignment.bottomCenter;
          }),
        );
        expect(verticalPreviewBg, findsOneWidget);
      });
    }
  });
}
