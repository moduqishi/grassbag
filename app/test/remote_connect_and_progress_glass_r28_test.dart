import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/state/app_state.dart';
import 'package:grassbag/theme/grassbag_glass.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui/common/remote_host_connect_card.dart';
import 'package:grassbag/ui/settings/local_runtime_progress.dart';
import 'package:grassbag/ui_adapter/ui_adapter.dart';
import 'package:liquid_glass_widgets/liquid_glass_widgets.dart';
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

  const cjk = [
    '/System/Library/Fonts/Hiragino Sans GB.ttc',
    '/System/Library/Fonts/STHeiti Medium.ttc',
  ];
  await tryLoad('SFPro', ['/System/Library/Fonts/SFNS.ttf']);
  await tryLoad('HiraginoSansGB', cjk);
  await tryLoad('Hiragino Sans GB', cjk);
  await tryLoad('ArialUnicode', ['/System/Library/Fonts/Supplemental/Arial Unicode.ttf']);
  await tryLoad('FlutterTest', cjk);
  await tryLoad('Roboto', cjk);
  await tryLoad('SF Mono', ['/System/Library/Fonts/SFNSMono.ttf', ...cjk]);
  await tryLoad('monospace', ['/System/Library/Fonts/SFNSMono.ttf', ...cjk]);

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
              final ttf = '${pkgDir.path}/assets/CupertinoIcons.ttf';
              if (File(ttf).existsSync()) {
                await tryLoad('packages/cupertino_icons/CupertinoIcons', [ttf]);
                await tryLoad('CupertinoIcons', [ttf]);
              }
            }
            break;
          }
        }
      }
    } catch (_) {}
  }
}

class _FakePairingController extends GrassBagController {
  _FakePairingController({GrassBagGlassTier tier = GrassBagGlassTier.liquid}) : super() {
    state = state.copyWith(glassTier: tier);
  }

  final List<Completer<RemoteConnectOutcome>> pending = [];

  @override
  Future<RemoteConnectOutcome> connectRemoteInput(
    String rawInput, {
    String? name,
    String? token,
    String? pairCode,
    String? cookie,
    String kernelId = ManagedHost.defaultKernelId,
    String authMode = ManagedHost.defaultAuthMode,
    String? authUsername,
    String? activeProfile,
    String? refreshToken,
    String? loginId,
    String? authMeta,
    bool allowBadCertificates = false,
    bool allowInsecurePublicHttp = false,
    bool saveIfNeedsAuth = false,
    bool switchOnSuccess = true,
    void Function(PairingStage stage, {String? computerName})? onStageChanged,
    bool Function()? isCancelled,
  }) {
    onStageChanged?.call(PairingStage.authorizing, computerName: name ?? '工作室 MacBook Pro');
    final c = Completer<RemoteConnectOutcome>();
    pending.add(c);
    return c.future;
  }

  void completeLatestReady() {
    if (pending.isEmpty) return;
    final c = pending.removeLast();
    if (!c.isCompleted) {
      c.complete(
        const RemoteConnectOutcome(
          connected: true,
          sessionCount: 6,
          host: ManagedHost(
            id: 'host-studio-mac',
            isLocal: false,
            name: '工作室 MacBook Pro',
            address: 'http://192.168.10.24:3081',
            latency: '8ms',
            online: true,
            bridged: true,
          ),
          diagnosis: RemoteHostDiagnosis(
            kind: RemoteDiagnosisKind.readyGbridge,
            title: '已连接',
            message: '实时通道与 6 个会话已校验就绪，可以开始对话。',
          ),
        ),
      );
    }
  }
}

ShapeDecoration _shapeDecOf(WidgetTester tester, Finder finder) {
  final container = tester.widget<Container>(finder);
  expect(container.decoration, isA<ShapeDecoration>());
  return container.decoration! as ShapeDecoration;
}

BorderSide _sideOf(ShapeDecoration dec) {
  final shape = dec.shape;
  if (shape is StadiumBorder) return shape.side;
  if (shape is RoundedSuperellipseBorder) return shape.side;
  fail('Unexpected shape type: ${shape.runtimeType}');
}

BoxDecoration _animatedBoxDecOf(WidgetTester tester, Finder finder) {
  final anim = tester.widget<AnimatedContainer>(finder);
  expect(anim.decoration, isA<BoxDecoration>());
  return anim.decoration! as BoxDecoration;
}

Future<_FakePairingController> _pumpConnectCard(
  WidgetTester tester, {
  required Brightness brightness,
  required GrassBagGlassTier tier,
  bool highContrast = false,
  bool readyState = false,
}) async {
  final ctrl = _FakePairingController(tier: tier);
  final container = ProviderContainer(
    overrides: [appProvider.overrideWith((_) => ctrl)],
  );
  addTearDown(container.dispose);

  final theme = GrassBagTokens.resolve(GrassBagAccent.teal, brightness).toMaterialTheme();
  tester.view.physicalSize = const Size(412, 860);
  tester.view.devicePixelRatio = 1.0;
  tester.view.viewPadding = const FakeViewPadding(top: 40, bottom: 20);
  tester.view.padding = const FakeViewPadding(top: 40, bottom: 20);
  addTearDown(tester.view.reset);

  await tester.pumpWidget(
    UncontrolledProviderScope(
      container: container,
      child: GrassBagUiAdapterScope(
        backend: FlutterImpellerUiBackend.instance,
        child: MaterialApp(
          debugShowCheckedModeBanner: false,
          theme: theme,
          builder: (context, child) {
            final mq = MediaQuery.of(context);
            return MediaQuery(
              data: mq.copyWith(highContrast: highContrast, disableAnimations: true),
              child: GrassBagGlassTierScope(
                tier: tier,
                child: GlassAccessibilityScope(
                  child: child ?? const SizedBox.shrink(),
                ),
              ),
            );
          },
          home: Scaffold(
            body: SingleChildScrollView(
              padding: const EdgeInsets.all(16),
              child: RemoteHostConnectCard(
                key: ValueKey('connect-$brightness-$tier-$highContrast-$readyState'),
                autoScanLan: false,
                initialInput: 'http://192.168.10.24:3081/?token=demo-token-1234',
                initialName: '工作室 MacBook Pro',
              ),
            ),
          ),
        ),
      ),
    ),
  );

  await tester.pump();
  await tester.tap(find.byKey(const ValueKey('pair-connect-submit-btn')));
  await tester.pump();

  if (readyState) {
    ctrl.completeLatestReady();
    await tester.pump();
  }
  return ctrl;
}

Future<void> _pumpStepper(
  WidgetTester tester, {
  required Brightness brightness,
  required GrassBagGlassTier tier,
  bool highContrast = false,
  int activeIndex = 1,
  bool completedAll = false,
}) async {
  final theme = GrassBagTokens.resolve(GrassBagAccent.teal, brightness).toMaterialTheme();
  await tester.pumpWidget(
    MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: theme,
      builder: (context, child) {
        final mq = MediaQuery.of(context);
        return MediaQuery(
          data: mq.copyWith(highContrast: highContrast, disableAnimations: true),
          child: GrassBagGlassTierScope(
            tier: tier,
            child: GlassAccessibilityScope(
              child: child ?? const SizedBox.shrink(),
            ),
          ),
        );
      },
      home: Scaffold(
        body: Center(
          child: Padding(
            padding: const EdgeInsets.all(20),
            child: GrassBagThreeStageStepper(
              steps: kLocalContainerInitSteps,
              activeIndex: activeIndex,
              completedAll: completedAll,
            ),
          ),
        ),
      ),
    ),
  );
  await tester.pump();
}

/// Rich colorful active backdrop so translucent glass refraction reads clearly.
class _ActiveColorfulBackdrop extends StatelessWidget {
  const _ActiveColorfulBackdrop({required this.isDark, required this.child});

  final bool isDark;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final bg = isDark ? const Color(0xFF07111C) : const Color(0xFFEAF3FF);
    return ColoredBox(
      color: bg,
      child: Stack(
        fit: StackFit.expand,
        children: [
          Positioned.fill(
            child: DecoratedBox(
              decoration: BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.topLeft,
                  end: Alignment.bottomRight,
                  colors: isDark
                      ? const [Color(0xFF0A1B30), Color(0xFF102A3A), Color(0xFF1C1638)]
                      : const [Color(0xFFD9EEFF), Color(0xFFE9FBF6), Color(0xFFF3E8FF)],
                ),
              ),
            ),
          ),
          Positioned(
            top: -55,
            right: -45,
            child: Container(
              width: 240,
              height: 240,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                gradient: RadialGradient(
                  colors: isDark
                      ? [const Color(0xFF1EA896).withValues(alpha: 0.45), Colors.transparent]
                      : [const Color(0xFF2DD4BF).withValues(alpha: 0.55), Colors.transparent],
                ),
              ),
            ),
          ),
          Positioned(
            top: 230,
            left: -70,
            child: Container(
              width: 270,
              height: 270,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                gradient: RadialGradient(
                  colors: isDark
                      ? [const Color(0xFF3B82F6).withValues(alpha: 0.42), Colors.transparent]
                      : [const Color(0xFF60A5FA).withValues(alpha: 0.50), Colors.transparent],
                ),
              ),
            ),
          ),
          Positioned(
            bottom: 40,
            right: -60,
            child: Container(
              width: 260,
              height: 260,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                gradient: RadialGradient(
                  colors: isDark
                      ? [const Color(0xFFA855F7).withValues(alpha: 0.35), Colors.transparent]
                      : [const Color(0xFFF472B6).withValues(alpha: 0.36), Colors.transparent],
                ),
              ),
            ),
          ),
          Positioned(
            bottom: -40,
            left: 50,
            child: Container(
              width: 210,
              height: 210,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                gradient: RadialGradient(
                  colors: isDark
                      ? [const Color(0xFFF59E0B).withValues(alpha: 0.22), Colors.transparent]
                      : [const Color(0xFF34D399).withValues(alpha: 0.38), Colors.transparent],
                ),
              ),
            ),
          ),
          Positioned(
            top: 120,
            left: 16,
            right: 16,
            child: Row(
              children: [
                Expanded(
                  child: Container(
                    height: 82,
                    decoration: BoxDecoration(
                      borderRadius: BorderRadius.circular(20),
                      gradient: LinearGradient(
                        colors: isDark
                            ? [const Color(0xFF0EA5E9).withValues(alpha: 0.28), const Color(0xFF14B8A6).withValues(alpha: 0.20)]
                            : [const Color(0xFF38BDF8).withValues(alpha: 0.34), const Color(0xFF2DD4BF).withValues(alpha: 0.28)],
                      ),
                    ),
                  ),
                ),
                const SizedBox(width: 12),
                Container(
                  width: 96,
                  height: 82,
                  decoration: BoxDecoration(
                    borderRadius: BorderRadius.circular(20),
                    gradient: LinearGradient(
                      colors: isDark
                          ? [const Color(0xFF8B5CF6).withValues(alpha: 0.32), const Color(0xFFEC4899).withValues(alpha: 0.22)]
                          : [const Color(0xFFA78BFA).withValues(alpha: 0.32), const Color(0xFFF472B6).withValues(alpha: 0.26)],
                    ),
                  ),
                ),
              ],
            ),
          ),
          Positioned(
            top: 410,
            left: 24,
            right: 24,
            child: Container(
              height: 110,
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(26),
                gradient: LinearGradient(
                  colors: isDark
                      ? [const Color(0xFF10B981).withValues(alpha: 0.26), const Color(0xFF3B82F6).withValues(alpha: 0.22)]
                      : [const Color(0xFF34D399).withValues(alpha: 0.32), const Color(0xFF60A5FA).withValues(alpha: 0.26)],
                ),
              ),
            ),
          ),
          child,
        ],
      ),
    );
  }
}

Future<void> _savePng(WidgetTester tester, GlobalKey key, String path) async {
  await tester.runAsync(() async {
    final boundary = key.currentContext!.findRenderObject()! as RenderRepaintBoundary;
    final img = await boundary.toImage(pixelRatio: 2.0);
    final bytes = await img.toByteData(format: ui.ImageByteFormat.png);
    img.dispose();
    final f = File(path);
    f.parent.createSync(recursive: true);
    await f.writeAsBytes(bytes!.buffer.asUint8List());
  });
}

Future<void> _pumpShowcase(
  WidgetTester tester, {
  required Brightness brightness,
  required GrassBagGlassTier tier,
  required GlobalKey boundaryKey,
  required bool readyState,
}) async {
  final isDark = brightness == Brightness.dark;
  final ctrl = _FakePairingController(tier: tier);
  final container = ProviderContainer(
    overrides: [appProvider.overrideWith((_) => ctrl)],
  );
  addTearDown(container.dispose);

  final baseTheme = GrassBagTokens.resolve(GrassBagAccent.teal, brightness).toMaterialTheme();
  final theme = baseTheme.copyWith(
    textTheme: baseTheme.textTheme.apply(
      fontFamily: 'HiraginoSansGB',
      fontFamilyFallback: const ['SFPro', 'ArialUnicode'],
    ),
    primaryTextTheme: baseTheme.primaryTextTheme.apply(
      fontFamily: 'HiraginoSansGB',
      fontFamilyFallback: const ['SFPro', 'ArialUnicode'],
    ),
  );

  tester.view.physicalSize = const Size(412, 860);
  tester.view.devicePixelRatio = 1.0;
  tester.view.viewPadding = const FakeViewPadding(top: 40, bottom: 20);
  tester.view.padding = const FakeViewPadding(top: 40, bottom: 20);
  addTearDown(tester.view.reset);

  await tester.pumpWidget(
    UncontrolledProviderScope(
      container: container,
      child: GrassBagUiAdapterScope(
        backend: FlutterImpellerUiBackend.instance,
        child: RepaintBoundary(
          key: boundaryKey,
          child: MaterialApp(
            debugShowCheckedModeBanner: false,
            theme: theme,
            builder: (context, child) {
              final mq = MediaQuery.of(context);
              return MediaQuery(
                data: mq.copyWith(disableAnimations: true),
                child: GrassBagGlassTierScope(
                  tier: tier,
                  child: GlassAccessibilityScope(
                    child: DefaultTextStyle.merge(
                      style: const TextStyle(
                        fontFamily: 'HiraginoSansGB',
                        fontFamilyFallback: ['SFPro', 'ArialUnicode'],
                      ),
                      child: child ?? const SizedBox.shrink(),
                    ),
                  ),
                ),
              );
            },
            home: Scaffold(
              backgroundColor: Colors.transparent,
              body: _ActiveColorfulBackdrop(
                isDark: isDark,
                child: SafeArea(
                  child: SingleChildScrollView(
                    padding: const EdgeInsets.fromLTRB(16, 12, 16, 20),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        GrassBagCard(
                          borderRadius: 20,
                          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                          child: Row(
                            children: [
                              const Icon(Icons.devices_rounded, size: 18),
                              const SizedBox(width: 8),
                              Expanded(
                                child: Text(
                                  readyState
                                      ? '连接完成 · ${tier.name}'
                                      : '远程配对进度 · ${tier.name}',
                                  style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w700),
                                ),
                              ),
                              Text(
                                isDark ? '暗色' : '亮色',
                                style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600),
                              ),
                            ],
                          ),
                        ),
                        const SizedBox(height: 14),
                        const RemoteHostConnectCard(
                          autoScanLan: false,
                          initialInput: 'http://192.168.10.24:3081/?token=demo-token-1234',
                          initialName: '工作室 MacBook Pro',
                        ),
                        const SizedBox(height: 16),
                        GrassBagCard(
                          borderRadius: 22,
                          padding: const EdgeInsets.all(14),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              const Text(
                                '三段式进度步进条（本地引擎初始化 / 材质对比）',
                                style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w700),
                              ),
                              const SizedBox(height: 12),
                              const Text('liquid · 进行中', style: TextStyle(fontSize: 11)),
                              const SizedBox(height: 6),
                              const GrassBagGlassTierScope(
                                tier: GrassBagGlassTier.liquid,
                                child: GrassBagThreeStageStepper(
                                  steps: kLocalContainerInitSteps,
                                  activeIndex: 1,
                                ),
                              ),
                              const SizedBox(height: 12),
                              const Text('frosted · 进行中', style: TextStyle(fontSize: 11)),
                              const SizedBox(height: 6),
                              const GrassBagGlassTierScope(
                                tier: GrassBagGlassTier.frosted,
                                child: GrassBagThreeStageStepper(
                                  steps: kLocalContainerInitSteps,
                                  activeIndex: 1,
                                ),
                              ),
                              const SizedBox(height: 12),
                              const Text('solid · 进行中', style: TextStyle(fontSize: 11)),
                              const SizedBox(height: 6),
                              const GrassBagGlassTierScope(
                                tier: GrassBagGlassTier.solid,
                                child: GrassBagThreeStageStepper(
                                  steps: kLocalContainerInitSteps,
                                  activeIndex: 1,
                                ),
                              ),
                              const SizedBox(height: 12),
                              const Text('highContrast · 进行中', style: TextStyle(fontSize: 11)),
                              const SizedBox(height: 6),
                              Builder(
                                builder: (ctx) => MediaQuery(
                                  data: MediaQuery.of(ctx).copyWith(highContrast: true),
                                  child: const GrassBagGlassTierScope(
                                    tier: GrassBagGlassTier.solid,
                                    child: GrassBagThreeStageStepper(
                                      steps: kLocalContainerInitSteps,
                                      activeIndex: 1,
                                    ),
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    ),
  );

  await tester.pump();
  await tester.pump(const Duration(milliseconds: 80));
  await tester.tap(find.byKey(const ValueKey('pair-connect-submit-btn')));
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 120));

  if (readyState) {
    ctrl.completeLatestReady();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 120));
  }
}

void main() {
  final shotDir = Platform.environment['GB_R28_SHOT_DIR'] ?? '';

  setUp(() {
    GrassBagController.disableAutoAppUpdateCheck = true;
    SharedPreferences.setMockInitialValues({});
  });

  tearDown(() {
    GrassBagController.disableAutoAppUpdateCheck = false;
  });

  for (final brightness in [Brightness.light, Brightness.dark]) {
    final mode = brightness == Brightness.light ? 'light' : 'dark';

    testWidgets(
      '_PairingProgressCard and step pill adapt cleanly across tiers & highContrast ($mode)',
      (tester) async {
        final fills = <GrassBagGlassTier, double>{};
        final pillFills = <GrassBagGlassTier, double>{};

        for (final tier in GrassBagGlassTier.values) {
          await _pumpConnectCard(tester, brightness: brightness, tier: tier);
          expect(tester.takeException(), isNull);

          final cardDec = _shapeDecOf(tester, find.byKey(const ValueKey('pair-progress-card')));
          final pillDec = _shapeDecOf(tester, find.byKey(const ValueKey('pair-progress-step-pill')));
          final cardSide = _sideOf(cardDec);
          final pillSide = _sideOf(pillDec);

          fills[tier] = cardDec.color!.a;
          pillFills[tier] = pillDec.color!.a;

          if (tier == GrassBagGlassTier.solid) {
            expect(cardSide.style, BorderStyle.solid);
            expect(cardSide.width, closeTo(0.65, 0.01));
            expect(pillSide.style, BorderStyle.solid);
            expect(pillSide.width, closeTo(0.65, 0.01));
          } else {
            expect(cardSide, BorderSide.none);
            expect(pillSide, BorderSide.none);
          }
        }

        expect(fills[GrassBagGlassTier.liquid]!, lessThan(fills[GrassBagGlassTier.frosted]!));
        expect(fills[GrassBagGlassTier.frosted]!, lessThan(fills[GrassBagGlassTier.solid]!));
        expect(pillFills[GrassBagGlassTier.liquid]!, lessThan(pillFills[GrassBagGlassTier.frosted]!));
        expect(pillFills[GrassBagGlassTier.frosted]!, lessThan(pillFills[GrassBagGlassTier.solid]!));

        // High Contrast enforces clear semantic borders
        await _pumpConnectCard(
          tester,
          brightness: brightness,
          tier: GrassBagGlassTier.liquid,
          highContrast: true,
        );
        expect(tester.takeException(), isNull);
        final hcCardSide = _sideOf(_shapeDecOf(tester, find.byKey(const ValueKey('pair-progress-card'))));
        final hcPillSide = _sideOf(_shapeDecOf(tester, find.byKey(const ValueKey('pair-progress-step-pill'))));
        expect(hcCardSide.style, BorderStyle.solid);
        expect(hcCardSide.width, greaterThanOrEqualTo(1.0));
        expect(hcPillSide.style, BorderStyle.solid);
        expect(hcPillSide.width, greaterThanOrEqualTo(1.0));
      },
    );

    testWidgets(
      '_PairingReadyCard adapts cleanly across tiers & highContrast ($mode)',
      (tester) async {
        final fills = <GrassBagGlassTier, double>{};

        for (final tier in GrassBagGlassTier.values) {
          await _pumpConnectCard(
            tester,
            brightness: brightness,
            tier: tier,
            readyState: true,
          );
          expect(tester.takeException(), isNull);

          final cardDec = _shapeDecOf(tester, find.byKey(const ValueKey('pair-ready-card')));
          final cardSide = _sideOf(cardDec);
          fills[tier] = cardDec.color!.a;

          expect(find.byKey(const ValueKey('pair-ready-stepper-track')), findsOneWidget);
          if (tier == GrassBagGlassTier.solid) {
            expect(cardSide.style, BorderStyle.solid);
            expect(cardSide.width, closeTo(0.65, 0.01));
          } else {
            expect(cardSide, BorderSide.none);
          }
        }

        expect(fills[GrassBagGlassTier.liquid]!, lessThan(fills[GrassBagGlassTier.frosted]!));
        expect(fills[GrassBagGlassTier.frosted]!, lessThan(fills[GrassBagGlassTier.solid]!));

        await _pumpConnectCard(
          tester,
          brightness: brightness,
          tier: GrassBagGlassTier.frosted,
          highContrast: true,
          readyState: true,
        );
        expect(tester.takeException(), isNull);
        final hcSide = _sideOf(_shapeDecOf(tester, find.byKey(const ValueKey('pair-ready-card'))));
        expect(hcSide.style, BorderStyle.solid);
        expect(hcSide.width, greaterThanOrEqualTo(1.0));
      },
    );

    testWidgets(
      'GrassBagThreeStageStepper adapts nodes and connector tracks across tiers & highContrast ($mode)',
      (tester) async {
        final trackHeights = <String, double>{};
        final trackAlphas = <String, double>{};
        final activeBorderWidths = <String, double>{};
        final doneAlphas = <String, double>{};

        for (final tier in GrassBagGlassTier.values) {
          await _pumpStepper(tester, brightness: brightness, tier: tier);
          expect(tester.takeException(), isNull);

          final doneDec = _animatedBoxDecOf(tester, find.byKey(const ValueKey('stepper-node-0')));
          final activeDec = _animatedBoxDecOf(tester, find.byKey(const ValueKey('stepper-node-1')));
          final pendingDec = _animatedBoxDecOf(tester, find.byKey(const ValueKey('stepper-node-2')));
          final connBox = tester.widget<Container>(find.byKey(const ValueKey('stepper-connector-0')));
          final connSize = tester.getSize(find.byKey(const ValueKey('stepper-connector-0')));

          final doneRim = tester.widget<CustomPaint>(
            find.byKey(const ValueKey('stepper-node-rim-0')),
          );
          final activeRim = tester.widget<CustomPaint>(
            find.byKey(const ValueKey('stepper-node-rim-1')),
          );
          final pendingRim = tester.widget<CustomPaint>(
            find.byKey(const ValueKey('stepper-node-rim-2')),
          );
          final connRim = tester.widget<CustomPaint>(
            find.byKey(const ValueKey('stepper-connector-rim-0')),
          );

          doneAlphas[tier.name] = doneDec.color!.a;
          trackHeights[tier.name] = connSize.height;
          trackAlphas[tier.name] = (connBox.color ?? Colors.transparent).a;

          if (tier == GrassBagGlassTier.solid) {
            expect(doneRim.foregroundPainter, isNull);
            expect(activeRim.foregroundPainter, isNull);
            expect(pendingRim.foregroundPainter, isNull);
            expect(connRim.foregroundPainter, isNull);

            final doneBorder = doneDec.border! as Border;
            final activeBorder = activeDec.border! as Border;
            final pendingBorder = pendingDec.border! as Border;
            activeBorderWidths[tier.name] = activeBorder.top.width;

            expect(doneBorder.top.width, greaterThanOrEqualTo(0.8));
            expect(activeBorder.top.width, greaterThanOrEqualTo(1.0));
            expect(pendingBorder.top.width, greaterThanOrEqualTo(0.75));
          } else {
            expect(doneDec.border, isNull);
            expect(activeDec.border, isNull);
            expect(pendingDec.border, isNull);
            expect(doneRim.foregroundPainter, isA<GrassBagFresnelRimPainter>());
            expect(activeRim.foregroundPainter, isA<GrassBagFresnelRimPainter>());
            expect(pendingRim.foregroundPainter, isA<GrassBagFresnelRimPainter>());
            expect(connRim.foregroundPainter, isA<GrassBagFresnelRimPainter>());

            final doneFp = doneRim.foregroundPainter! as GrassBagFresnelRimPainter;
            final activeFp = activeRim.foregroundPainter! as GrassBagFresnelRimPainter;
            final pendingFp = pendingRim.foregroundPainter! as GrassBagFresnelRimPainter;
            final connFp = connRim.foregroundPainter! as GrassBagFresnelRimPainter;

            expect(doneFp.isCircle, isTrue);
            expect(activeFp.isCircle, isTrue);
            expect(pendingFp.isCircle, isTrue);
            expect(connFp.isPill, isTrue);
            expect(doneFp.frosted, equals(tier == GrassBagGlassTier.frosted));
            expect(activeFp.frosted, equals(tier == GrassBagGlassTier.frosted));
            expect(pendingFp.frosted, equals(tier == GrassBagGlassTier.frosted));

            activeBorderWidths[tier.name] = activeFp.strokeWidth ?? 0.65;
          }
        }

        // High contrast increases border widths & connector track visibility
        await _pumpStepper(
          tester,
          brightness: brightness,
          tier: GrassBagGlassTier.liquid,
          highContrast: true,
        );
        expect(tester.takeException(), isNull);
        final hcDone = _animatedBoxDecOf(tester, find.byKey(const ValueKey('stepper-node-0')));
        final hcActive = _animatedBoxDecOf(tester, find.byKey(const ValueKey('stepper-node-1')));
        final hcPending = _animatedBoxDecOf(tester, find.byKey(const ValueKey('stepper-node-2')));
        final hcConnSize = tester.getSize(find.byKey(const ValueKey('stepper-connector-0')));

        expect(
          tester.widget<CustomPaint>(find.byKey(const ValueKey('stepper-node-rim-0'))).foregroundPainter,
          isNull,
        );
        expect(
          tester.widget<CustomPaint>(find.byKey(const ValueKey('stepper-node-rim-1'))).foregroundPainter,
          isNull,
        );
        expect(
          tester.widget<CustomPaint>(find.byKey(const ValueKey('stepper-node-rim-2'))).foregroundPainter,
          isNull,
        );
        expect(
          tester.widget<CustomPaint>(find.byKey(const ValueKey('stepper-connector-rim-0'))).foregroundPainter,
          isNull,
        );
        expect((hcDone.border! as Border).top.width, greaterThanOrEqualTo(1.1));
        expect((hcActive.border! as Border).top.width, greaterThanOrEqualTo(1.3));
        expect((hcPending.border! as Border).top.width, greaterThanOrEqualTo(1.0));
        expect(hcConnSize.height, greaterThan(trackHeights['solid']!));

        expect(doneAlphas['liquid']!, lessThan(doneAlphas['frosted']!));
        expect(doneAlphas['frosted']!, lessThanOrEqualTo(doneAlphas['solid']!));
        expect(trackHeights['liquid']!, equals(trackHeights['frosted']!));
        expect(trackHeights['frosted']!, lessThan(trackHeights['solid']!));
        expect(trackAlphas['liquid']!, lessThan(trackAlphas['frosted']!));
        expect(trackAlphas['frosted']!, lessThan(trackAlphas['solid']!));
        expect(activeBorderWidths['liquid']!, lessThan(activeBorderWidths['solid']!));
      },
    );
  }

  testWidgets('capture after comparison screenshots when GB_R28_SHOT_DIR is set', (tester) async {
    if (shotDir.isEmpty) return;
    await tester.runAsync(_loadRealFontsIfAvailable);

    final k1 = GlobalKey();
    await _pumpShowcase(
      tester,
      brightness: Brightness.light,
      tier: GrassBagGlassTier.liquid,
      boundaryKey: k1,
      readyState: false,
    );
    await _savePng(tester, k1, '$shotDir/after_progress_light.png');

    final k2 = GlobalKey();
    await _pumpShowcase(
      tester,
      brightness: Brightness.dark,
      tier: GrassBagGlassTier.liquid,
      boundaryKey: k2,
      readyState: false,
    );
    await _savePng(tester, k2, '$shotDir/after_progress_dark.png');

    final k3 = GlobalKey();
    await _pumpShowcase(
      tester,
      brightness: Brightness.light,
      tier: GrassBagGlassTier.liquid,
      boundaryKey: k3,
      readyState: true,
    );
    await _savePng(tester, k3, '$shotDir/after_ready_light.png');

    final k4 = GlobalKey();
    await _pumpShowcase(
      tester,
      brightness: Brightness.dark,
      tier: GrassBagGlassTier.liquid,
      boundaryKey: k4,
      readyState: true,
    );
    await _savePng(tester, k4, '$shotDir/after_ready_dark.png');
  });
}
