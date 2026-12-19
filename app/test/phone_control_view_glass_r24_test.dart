import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/services/native_bridge.dart';
import 'package:grassbag/state/app_state.dart';
import 'package:grassbag/theme/grassbag_glass.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui/settings/phone_control_view.dart';
import 'package:shared_preferences/shared_preferences.dart';

bool _fontsLoaded = false;

Future<void> _loadRealFontsIfAvailable() async {
  if (_fontsLoaded) return;
  _fontsLoaded = true;

  Future<void> tryLoad(String family, List<String> paths) async {
    final loader = FontLoader(family);
    var added = false;
    for (final p in paths) {
      final f = File(p);
      if (f.existsSync()) {
        try {
          final bytes = await f.readAsBytes();
          loader.addFont(Future<ByteData>.value(ByteData.sublistView(bytes)));
          added = true;
        } catch (_) {}
      }
    }
    if (added) {
      try {
        await loader.load();
      } catch (_) {}
    }
  }

  const cjkTtf = '/System/Library/Fonts/Supplemental/Arial Unicode.ttf';
  for (final fam in const [
    'SFPro',
    'HiraginoSansGB',
    'FlutterTest',
    'Roboto',
    '.AppleSystemUIFont',
    'CupertinoSystemText',
    'CupertinoSystemDisplay',
  ]) {
    await tryLoad(fam, [cjkTtf]);
  }
  await tryLoad('SF Mono', ['/System/Library/Fonts/SFNSMono.ttf', cjkTtf]);
  await tryLoad('monospace', ['/System/Library/Fonts/SFNSMono.ttf', cjkTtf]);

  String? cupertinoTtf;
  final pkgConfig = File('.dart_tool/package_config.json');
  if (pkgConfig.existsSync()) {
    try {
      final raw = jsonDecode(await pkgConfig.readAsString());
      if (raw is Map && raw['packages'] is List) {
        for (final entry in raw['packages'] as List) {
          if (entry is Map && entry['name'] == 'cupertino_icons') {
            final rootUri = entry['rootUri']?.toString();
            if (rootUri != null && rootUri.isNotEmpty) {
              final uri = Uri.parse(rootUri);
              final pkgDir = uri.scheme == 'file'
                  ? Directory.fromUri(uri)
                  : Directory(pkgConfig.parent.uri.resolve(rootUri).toFilePath());
              final candidate = '${pkgDir.path}/assets/CupertinoIcons.ttf';
              if (File(candidate).existsSync()) cupertinoTtf = candidate;
            }
            break;
          }
        }
      }
    } catch (_) {}
  }
  if (cupertinoTtf != null) {
    await tryLoad('CupertinoIcons', [cupertinoTtf]);
    await tryLoad('packages/cupertino_icons/CupertinoIcons', [cupertinoTtf]);
  }
}

class _TestPhoneGlassController extends GrassBagController {
  _TestPhoneGlassController(
    GrassBagAppState Function(GrassBagAppState base) configure,
  ) : super() {
    state = configure(state);
  }

  @override
  Future<bool> refreshPermissionsOnly({bool forceProbeAdb = false}) async => true;
}

Future<void> _maybeCaptureBoundary(
  WidgetTester tester,
  GlobalKey boundaryKey,
  String filename,
) async {
  final dir = Platform.environment['GB_R24_B2_SCREENSHOT_DIR'];
  if (dir == null || dir.trim().isEmpty) return;
  await tester.runAsync(() async {
    final boundary =
        boundaryKey.currentContext?.findRenderObject() as RenderRepaintBoundary?;
    if (boundary == null) return;
    final img = await boundary.toImage(pixelRatio: 2.0);
    final data = await img.toByteData(format: ui.ImageByteFormat.png);
    img.dispose();
    if (data == null) return;
    final file = File('$dir/$filename');
    if (!file.parent.existsSync()) file.parent.createSync(recursive: true);
    await file.writeAsBytes(data.buffer.asUint8List(), flush: true);
  });
}

double _contrastRatio(Color a, Color b) {
  final la = a.computeLuminance();
  final lb = b.computeLuminance();
  final lighter = math.max(la, lb);
  final darker = math.min(la, lb);
  return (lighter + 0.05) / (darker + 0.05);
}

ShapeDecoration _shapeDecorationOf(WidgetTester tester, Key key) {
  final container = tester.widget<Container>(find.byKey(key));
  expect(container.decoration, isA<ShapeDecoration>());
  return container.decoration! as ShapeDecoration;
}

BoxDecoration _boxDecorationOf(WidgetTester tester, Key key) {
  final container = tester.widget<Container>(find.byKey(key));
  expect(container.decoration, isA<BoxDecoration>());
  return container.decoration! as BoxDecoration;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(_loadRealFontsIfAvailable);
  setUp(() => SharedPreferences.setMockInitialValues({}));

  Future<void> pumpPhoneControl(
    WidgetTester tester, {
    required Brightness brightness,
    required GrassBagGlassTier tier,
    GlobalKey? boundaryKey,
    String? headerLabel,
    bool phoneLiveActive = true,
    bool phoneLivePaused = true,
    bool phoneSupplementInputActive = false,
    bool emergencyStopped = false,
    bool glowEnabled = true,
    String handoffReason = '遇到图形/滑块验证码，请手动完成后交还 AI',
  }) async {
    tester.view.physicalSize = const Size(430 * 2, 760 * 2);
    tester.view.devicePixelRatio = 2.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final ctrl = _TestPhoneGlassController(
      (base) => base.copyWith(
        glassTier: tier,
        connectionPhase: ConnectionPhase.connected,
        activeSessionId: 'sess-r24-b2',
        phoneLiveActive: phoneLiveActive,
        phoneLivePaused: phoneLivePaused,
        phoneSupplementInputActive: phoneSupplementInputActive,
        phoneHandoffReason: handoffReason,
        phoneLiveApp: '美团外卖',
        phoneLiveAction: '正在筛选「评分 4.8+」店铺',
        phoneLiveSteps: 4,
        phoneShowEdgeAurora: glowEnabled,
        phoneShowGestureFx: true,
        emergencyStopped: emergencyStopped,
        nativePermissions: const NativePermissionsStatus(
          accessibilityEnabled: true,
          overlayGranted: true,
          batteryOptIgnored: true,
        ),
      ),
    );
    final tokens = GrassBagTokens.resolve(GrassBagAccent.teal, brightness);
    final baseTheme = tokens.toMaterialTheme();
    final content = Scaffold(
      body: GrassBagGlassPage(
        child: SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(16, 20, 16, 20),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (headerLabel != null)
                Padding(
                  padding: const EdgeInsets.only(bottom: 10, left: 4),
                  child: Text(
                    headerLabel,
                    style: TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w600,
                      color: tokens.text2,
                    ),
                  ),
                ),
              const PhoneControlView(isAndroidOverride: true),
            ],
          ),
        ),
      ),
    );

    await tester.pumpWidget(
      ProviderScope(
        key: UniqueKey(),
        overrides: [appProvider.overrideWith((_) => ctrl)],
        child: MaterialApp(
          debugShowCheckedModeBanner: false,
          theme: baseTheme.copyWith(
            textTheme: baseTheme.textTheme.apply(fontFamily: 'SFPro'),
            primaryTextTheme: baseTheme.primaryTextTheme.apply(fontFamily: 'SFPro'),
            cupertinoOverrideTheme: const CupertinoThemeData(
              textTheme: CupertinoTextThemeData(
                textStyle: TextStyle(fontFamily: 'SFPro'),
              ),
            ),
          ),
          home: GrassBagGlassTierScope(
            tier: tier,
            child: boundaryKey == null
                ? content
                : RepaintBoundary(key: boundaryKey, child: content),
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
  }

  void expectNoBorderAllInSubtree(WidgetTester tester) {
    final containers = tester.widgetList<Container>(
      find.descendant(
        of: find.byType(PhoneControlView),
        matching: find.byType(Container),
      ),
    );
    for (final c in containers) {
      final dec = c.decoration;
      if (dec is BoxDecoration) {
        expect(
          dec.border,
          isNull,
          reason: 'PhoneControlView must not use hard BoxDecoration.border (Border.all).',
        );
      }
    }
  }

  group('PhoneControlView R24-B2 Liquid Glass consistency', () {
    for (final brightness in Brightness.values) {
      for (final tier in GrassBagGlassTier.values) {
        final modeLabel = brightness == Brightness.dark ? '深色' : '浅色';
        testWidgets(
          'no Border.all leaks, uses ClipRSuperellipse, crisp contrast ($modeLabel · ${tier.name})',
          (tester) async {
            final key = GlobalKey();
            await pumpPhoneControl(
              tester,
              brightness: brightness,
              tier: tier,
              boundaryKey: key,
              headerLabel: '改后 · $modeLabel · ${tier.name.toUpperCase()}',
            );

            // 1. Zero hard Border.all anywhere inside PhoneControlView.
            expectNoBorderAllInSubtree(tester);

            // 2. Preview strip upgraded to ClipRSuperellipse (zero legacy ClipRRect on outer shell).
            final previewFinder = find.byKey(const ValueKey('phone-control-overlay-preview'));
            expect(previewFinder, findsOneWidget);
            expect(tester.widget(previewFinder), isA<ClipRSuperellipse>());

            // 3. Takeover banner uses borderless RoundedSuperellipseBorder tonal well.
            final takeoverDec = _shapeDecorationOf(
              tester,
              const ValueKey('phone-control-takeover-banner'),
            );
            expect(takeoverDec.shape, isA<RoundedSuperellipseBorder>());
            expect(
              (takeoverDec.shape as RoundedSuperellipseBorder).side,
              equals(BorderSide.none),
            );
            expect(find.text('AI 请求你接管操作'), findsOneWidget);

            // 4. Inner capsule responds cleanly to glassTier.
            final capsuleDec = _shapeDecorationOf(
              tester,
              const ValueKey('phone-control-overlay-capsule'),
            );
            expect(capsuleDec.shape, isA<StadiumBorder>());
            if (tier == GrassBagGlassTier.solid) {
              expect(capsuleDec.gradient, isNull);
              expect(capsuleDec.color, isNotNull);
              expect(capsuleDec.color!.a, closeTo(1.0, 0.001));
              expect(capsuleDec.shadows, isNull);
            } else {
              expect(capsuleDec.gradient, isA<LinearGradient>());
              expect(capsuleDec.shadows, isNotEmpty);
            }

            // 5. Inner keyboard & stop circular buttons are borderless tonal wells.
            final kbDec = _boxDecorationOf(
              tester,
              const ValueKey('phone-control-overlay-keyboard-btn'),
            );
            final stopDec = _boxDecorationOf(
              tester,
              const ValueKey('phone-control-overlay-stop-btn'),
            );
            expect(kbDec.shape, BoxShape.circle);
            expect(kbDec.border, isNull);
            expect(stopDec.shape, BoxShape.circle);
            expect(stopDec.border, isNull);

            // 6. Verify readable contrast on takeover banner title text.
            final tokens = GrassBagTokens.resolve(GrassBagAccent.teal, brightness);
            final effectiveBg = Color.alphaBlend(takeoverDec.color!, tokens.cardSolid);
            final titleWidget = tester.widget<Text>(find.text('AI 请求你接管操作'));
            expect(
              _contrastRatio(titleWidget.style!.color!, effectiveBg),
              greaterThanOrEqualTo(3.2),
            );

            await _maybeCaptureBoundary(
              tester,
              key,
              'after_${brightness.name}_${tier.name}.png',
            );
          },
        );
      }
    }

    testWidgets('overlay capsule & takeover banner visibly differentiate liquid / frosted / solid',
        (tester) async {
      final takeoverColors = <GrassBagGlassTier, Color>{};
      final capsuleAlphas = <GrassBagGlassTier, double>{};

      for (final tier in GrassBagGlassTier.values) {
        await pumpPhoneControl(
          tester,
          brightness: Brightness.light,
          tier: tier,
        );
        final takeoverDec = _shapeDecorationOf(
          tester,
          const ValueKey('phone-control-takeover-banner'),
        );
        takeoverColors[tier] = takeoverDec.color!;

        final capsuleDec = _shapeDecorationOf(
          tester,
          const ValueKey('phone-control-overlay-capsule'),
        );
        capsuleAlphas[tier] = capsuleDec.gradient != null
            ? (capsuleDec.gradient! as LinearGradient).colors.first.a
            : capsuleDec.color!.a;
      }

      expect(takeoverColors[GrassBagGlassTier.liquid], isNot(takeoverColors[GrassBagGlassTier.frosted]));
      expect(takeoverColors[GrassBagGlassTier.frosted], isNot(takeoverColors[GrassBagGlassTier.solid]));
      expect(capsuleAlphas[GrassBagGlassTier.solid], closeTo(1.0, 0.001));
      expect(
        capsuleAlphas[GrassBagGlassTier.liquid]!,
        lessThan(capsuleAlphas[GrassBagGlassTier.frosted]!),
      );
      expect(
        capsuleAlphas[GrassBagGlassTier.frosted]!,
        lessThan(capsuleAlphas[GrassBagGlassTier.solid]!),
      );
    });

    testWidgets('paused-only, glow-off, listening, and stopped states render without Border.all',
        (tester) async {
      final cases = <({String label, bool active, bool paused, bool listening, bool stopped, bool glow, String reason})>[
        (
          label: 'paused-only',
          active: true,
          paused: true,
          listening: false,
          stopped: false,
          glow: true,
          reason: '',
        ),
        (
          label: 'glow-off',
          active: true,
          paused: false,
          listening: false,
          stopped: false,
          glow: false,
          reason: '',
        ),
        (
          label: 'listening',
          active: true,
          paused: false,
          listening: true,
          stopped: false,
          glow: true,
          reason: '',
        ),
        (
          label: 'stopped',
          active: false,
          paused: false,
          listening: false,
          stopped: true,
          glow: true,
          reason: '',
        ),
      ];

      for (final c in cases) {
        await pumpPhoneControl(
          tester,
          brightness: Brightness.dark,
          tier: GrassBagGlassTier.liquid,
          phoneLiveActive: c.active,
          phoneLivePaused: c.paused,
          phoneSupplementInputActive: c.listening,
          emergencyStopped: c.stopped,
          glowEnabled: c.glow,
          handoffReason: c.reason,
        );
        expectNoBorderAllInSubtree(tester);
        expect(find.byKey(const ValueKey('phone-control-overlay-preview')), findsOneWidget);
        if (c.label == 'paused-only') {
          expect(find.text('已暂停 · 由你接管'), findsNWidgets(2));
        }
        if (c.label == 'glow-off') {
          expect(find.text('已关闭边缘流光 · 顶部硬件模糊液态玻璃胶囊已就绪'), findsOneWidget);
        }
      }
    });
  });
}
