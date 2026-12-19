import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gbridge_client/gbridge_client.dart';
import 'package:grassbag/state/app_state.dart';
import 'package:grassbag/theme/grassbag_glass.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui/common/grassbag_sheets.dart';
import 'package:grassbag/ui/common/pending_inbox_sheet.dart';
import 'package:grassbag/ui/features/mini_apps_page.dart';
import 'package:grassbag/ui_adapter/mini_app_theme.dart';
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
  await tryLoad('Songti SC', [
    '/System/Library/Fonts/Supplemental/Songti.ttc',
    ...cjk,
  ]);
  await tryLoad('Georgia', [
    '/System/Library/Fonts/Supplemental/Georgia.ttf',
    ...cjk,
  ]);
  await tryLoad('ArialUnicode', [
    '/System/Library/Fonts/Supplemental/Arial Unicode.ttf',
  ]);
  await tryLoad('FlutterTest', cjk);
  await tryLoad('Roboto', cjk);
  await tryLoad('SF Mono', ['/System/Library/Fonts/SFNSMono.ttf', ...cjk]);
  await tryLoad('monospace', ['/System/Library/Fonts/SFNSMono.ttf', ...cjk]);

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
    await tryLoad('packages/cupertino_icons/CupertinoIcons', [cupertinoTtf]);
    await tryLoad('CupertinoIcons', [cupertinoTtf]);
  }
}

Future<void> _savePng(
  WidgetTester tester,
  GlobalKey key,
  String path, {
  double pixelRatio = 2.0,
}) async {
  await tester.runAsync(() async {
    final boundary =
        key.currentContext?.findRenderObject() as RenderRepaintBoundary?;
    if (boundary == null) return;
    final img = await boundary.toImage(pixelRatio: pixelRatio);
    final bytes = await img.toByteData(format: ui.ImageByteFormat.png);
    img.dispose();
    if (bytes == null) return;
    final out = File(path);
    out.parent.createSync(recursive: true);
    await out.writeAsBytes(bytes.buffer.asUint8List());
  });
}

Widget _wrapHarness({
  required Brightness brightness,
  required GrassBagGlassTier tier,
  required Widget home,
  ProviderContainer? container,
  GlobalKey? boundaryKey,
  bool highContrast = false,
  bool reduceTransparency = false,
  bool useRealFonts = false,
}) {
  final tokens = GrassBagTokens.resolve(GrassBagAccent.teal, brightness);
  final baseTheme = tokens.toMaterialTheme();
  final theme = useRealFonts
      ? baseTheme.copyWith(
          textTheme: baseTheme.textTheme.apply(
            fontFamily: 'HiraginoSansGB',
            fontFamilyFallback: const ['SFPro', 'ArialUnicode'],
          ),
          primaryTextTheme: baseTheme.primaryTextTheme.apply(
            fontFamily: 'HiraginoSansGB',
            fontFamilyFallback: const ['SFPro', 'ArialUnicode'],
          ),
        )
      : baseTheme;

  Widget app = GrassBagUiAdapterScope(
    backend: FlutterImpellerUiBackend.instance,
    child: MaterialApp(
      key: ValueKey('r26-app-${brightness.name}-${tier.name}-$highContrast-$reduceTransparency'),
      debugShowCheckedModeBanner: false,
      theme: theme,
      builder: (context, child) {
        final mq = MediaQuery.of(context);
        Widget body = MediaQuery(
          data: mq.copyWith(
            highContrast: highContrast,
            padding: const EdgeInsets.only(top: 44, bottom: 28),
            viewPadding: const EdgeInsets.only(top: 44, bottom: 28),
          ),
          child: GrassBagGlassTierScope(
            tier: tier,
            child: GlassAccessibilityScope(
              reduceTransparency: reduceTransparency,
              child: child ?? const SizedBox.shrink(),
            ),
          ),
        );
        if (useRealFonts) {
          body = DefaultTextStyle.merge(
            style: const TextStyle(
              fontFamily: 'HiraginoSansGB',
              fontFamilyFallback: ['SFPro', 'ArialUnicode'],
            ),
            child: body,
          );
        }
        return body;
      },
      home: home,
    ),
  );

  if (container != null) {
    app = UncontrolledProviderScope(container: container, child: app);
  } else {
    app = ProviderScope(child: app);
  }

  if (boundaryKey != null) {
    return RepaintBoundary(key: boundaryKey, child: app);
  }
  return app;
}

void _seedInboxController(
  ProviderContainer container, {
  required GrassBagGlassTier tier,
}) {
  final ctrl = container.read(appProvider.notifier);
  final runtimeModuleWireKind = ctrl.state.kernel
      .wireKindForInteraction(InteractionKind.runtimeModuleApproval);
  ctrl.state = ctrl.state.copyWith(
    onboardingCompleted: true,
    glassTier: tier,
    connectionPhase: ConnectionPhase.connected,
    hosts: [
      ctrl.state.localHost.copyWith(online: true, bridged: true),
    ],
    sessions: const [
      ChatSessionItem(id: 'sess-alpha', title: '发布流水线校验', group: '今天'),
      ChatSessionItem(id: 'sess-beta', title: '日程同步插件', group: '今天'),
      ChatSessionItem(id: 'sess-ux', title: '视觉规范确认', group: '今天'),
    ],
    pendingInteractions: [
      const PendingInteraction(
        id: 'appr-cmd',
        kind: 'approval',
        sessionId: 'sess-alpha',
        payload: {
          'toolName': 'bash',
          'command': 'flutter test test/pending_inbox_and_mini_apps_glass_r26_test.dart',
          'file_path': 'app/lib/ui/common/pending_inbox_sheet.dart',
        },
      ),
      PendingInteraction(
        id: 'appr-mod',
        kind: runtimeModuleWireKind,
        sessionId: 'sess-beta',
        payload: const {
          'pluginName': 'calendar-sync',
          'summary': '请求读取本地日历摘要以生成本周专注报告',
        },
      ),
      const PendingInteraction(
        id: 'q-1',
        kind: 'user_questions',
        sessionId: 'sess-ux',
        payload: {
          'questions': [
            {'id': 'q1', 'question': '是否将默认收件箱切换为清透中性液态玻璃？'},
          ],
        },
      ),
    ],
    jobs: const [
      BackgroundJobRecord(
        id: 'job-err-1',
        command: 'flutter analyze --no-pub',
        cwd: '/workspace/grassbag',
        status: 'failed',
        startedAtLabel: '2 分钟前',
        outputLines: ['1 warning found'],
      ),
    ],
  );
}

class _InboxSheetLauncher extends ConsumerStatefulWidget {
  const _InboxSheetLauncher({this.withAmbientBackdrop = true});

  final bool withAmbientBackdrop;

  @override
  ConsumerState<_InboxSheetLauncher> createState() =>
      _InboxSheetLauncherState();
}

class _InboxSheetLauncherState extends ConsumerState<_InboxSheetLauncher> {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      showPendingInboxSheet(context, ref);
    });
  }

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final isDark = t.isDark;
    if (!widget.withAmbientBackdrop) {
      return Scaffold(
        backgroundColor:
            isDark ? const Color(0xFF0A0C10) : const Color(0xFFEEF3FA),
        body: const SizedBox.expand(),
      );
    }
    return Scaffold(
      backgroundColor:
          isDark ? const Color(0xFF0A0C10) : const Color(0xFFEEF3FA),
      body: Stack(
        fit: StackFit.expand,
        children: [
          DecoratedBox(
            decoration: BoxDecoration(
              gradient: LinearGradient(
                begin: Alignment.topCenter,
                end: Alignment.bottomCenter,
                colors: isDark
                    ? const [Color(0xFF101319), Color(0xFF141820), Color(0xFF0D1016)]
                    : const [Color(0xFFEEF3FA), Color(0xFFF6F8FC), Color(0xFFE4ECF6)],
              ),
            ),
          ),
          Positioned(
            top: 40,
            right: -30,
            child: Container(
              width: 240,
              height: 240,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                gradient: RadialGradient(
                  colors: [
                    const Color(0xFF0EA5E9).withValues(alpha: isDark ? 0.24 : 0.24),
                    Colors.transparent,
                  ],
                ),
              ),
            ),
          ),
          Positioned(
            top: 260,
            left: -40,
            child: Container(
              width: 260,
              height: 260,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                gradient: RadialGradient(
                  colors: [
                    const Color(0xFF10B981).withValues(alpha: isDark ? 0.20 : 0.20),
                    Colors.transparent,
                  ],
                ),
              ),
            ),
          ),
          Positioned(
            bottom: 120,
            right: -20,
            child: Container(
              width: 220,
              height: 220,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                gradient: RadialGradient(
                  colors: [
                    const Color(0xFFF59E0B).withValues(alpha: isDark ? 0.16 : 0.18),
                    Colors.transparent,
                  ],
                ),
              ),
            ),
          ),
          SafeArea(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(20, 18, 20, 0),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    'GrassBag · 发布流水线校验',
                    style: TextStyle(
                      fontSize: 16.5,
                      fontWeight: FontWeight.w700,
                      color: t.text.withValues(alpha: 0.8),
                    ),
                  ),
                  const SizedBox(height: 12),
                  Text(
                    '已完成待处理收件箱与小程序中心 iOS 27 液态玻璃去双描边精修。',
                    style: TextStyle(
                      fontSize: 13.5,
                      height: 1.48,
                      color: t.text2.withValues(alpha: 0.72),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _BuilderSheetLauncher extends StatefulWidget {
  const _BuilderSheetLauncher({required this.tier});

  final GrassBagGlassTier tier;

  @override
  State<_BuilderSheetLauncher> createState() => _BuilderSheetLauncherState();
}

class _BuilderSheetLauncherState extends State<_BuilderSheetLauncher> {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      showGrassBagSheet<void>(
        context,
        title: '用 AI 创建小程序',
        subtitle: '一句话描述想法，AI 自动设计、校验并热预览',
        icon: CupertinoIcons.sparkles,
        bodyBuilder: (_) => MiniAppAiBuilderSheetContent(
          glassTier: widget.tier,
          initialBrief: const MiniAppCreationBrief(
            goal: '做一个极简每日习惯打卡小程序，记录连续天数与本周趋势。',
            formFactor: 'multiTabApp',
            themePreset: MiniAppThemePreset.liquidGlass,
          ),
          initialShowSwatches: true,
          hasExistingDraft: () => false,
          onSubmitBrief: (_, __, ___) async => true,
          onOpenManualEditor: (_) {},
        ),
      );
    });
  }

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    return Scaffold(
      backgroundColor:
          t.isDark ? const Color(0xFF0A0C10) : const Color(0xFFEEF3FA),
      body: const SizedBox.expand(),
    );
  }
}

void main() {
  const captureDir = String.fromEnvironment('R26_CAPTURE_DIR');
  const captureStage = String.fromEnvironment('R26_CAPTURE_STAGE');
  final isCaptureOnly = captureDir.isNotEmpty;
  final isBeforeCapture = captureStage == 'before';

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await GbMiniAppRegistry.instance.ensureLoaded();
    await GbMiniAppSkillRegistry.instance.ensureLoaded();
    await GbMiniAppPermissionManager.instance.ensureLoaded();
  });

  testWidgets('PendingInboxSheet 2x capture', (tester) async {
    if (!isCaptureOnly) return;
    await tester.runAsync(_loadRealFontsIfAvailable);
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    for (final brightness in Brightness.values) {
      final container = ProviderContainer();
      addTearDown(container.dispose);
      _seedInboxController(container, tier: GrassBagGlassTier.liquid);
      final key = GlobalKey();
      await tester.pumpWidget(
        _wrapHarness(
          brightness: brightness,
          tier: GrassBagGlassTier.liquid,
          container: container,
          boundaryKey: key,
          useRealFonts: true,
          home: const _InboxSheetLauncher(),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 360));
      expect(tester.takeException(), isNull);
      final stage = captureStage.isEmpty ? 'after' : captureStage;
      await _savePng(
        tester,
        key,
        '$captureDir/inbox_${stage}_${brightness.name}.png',
      );
      Navigator.of(tester.element(find.byType(_InboxSheetLauncher))).pop();
      await tester.pumpAndSettle();
    }
  });

  testWidgets('MiniAppsCenterPage 2x capture', (tester) async {
    if (!isCaptureOnly) return;
    await tester.runAsync(_loadRealFontsIfAvailable);
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    for (final brightness in Brightness.values) {
      final container = ProviderContainer();
      addTearDown(container.dispose);
      final ctrl = container.read(appProvider.notifier);
      ctrl.state = ctrl.state.copyWith(glassTier: GrassBagGlassTier.liquid);
      final key = GlobalKey();
      await tester.pumpWidget(
        _wrapHarness(
          brightness: brightness,
          tier: GrassBagGlassTier.liquid,
          container: container,
          boundaryKey: key,
          useRealFonts: true,
          home: const MiniAppsCenterPage(),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 280));
      expect(tester.takeException(), isNull);
      final stage = captureStage.isEmpty ? 'after' : captureStage;
      await _savePng(
        tester,
        key,
        '$captureDir/miniapps_${stage}_${brightness.name}.png',
      );
    }
  });

  testWidgets('MiniAppAiBuilderSheetContent 2x capture', (tester) async {
    if (!isCaptureOnly) return;
    await tester.runAsync(_loadRealFontsIfAvailable);
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    for (final brightness in Brightness.values) {
      final key = GlobalKey();
      await tester.pumpWidget(
        _wrapHarness(
          brightness: brightness,
          tier: GrassBagGlassTier.liquid,
          boundaryKey: key,
          useRealFonts: true,
          home: const _BuilderSheetLauncher(tier: GrassBagGlassTier.liquid),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 360));
      expect(tester.takeException(), isNull);
      final stage = captureStage.isEmpty ? 'after' : captureStage;
      await _savePng(
        tester,
        key,
        '$captureDir/builder_${stage}_${brightness.name}.png',
      );
      Navigator.of(tester.element(find.byType(_BuilderSheetLauncher))).pop();
      await tester.pumpAndSettle();
    }
  });

  testWidgets('PendingInboxSheet 三档材质与高对比度去双描边回归', (tester) async {
    if (isBeforeCapture) return;
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    for (final tier in GrassBagGlassTier.values) {
      for (final brightness in Brightness.values) {
        final container = ProviderContainer();
        addTearDown(container.dispose);
        _seedInboxController(container, tier: tier);

        await tester.pumpWidget(
          _wrapHarness(
            brightness: brightness,
            tier: tier,
            container: container,
            home: const _InboxSheetLauncher(withAmbientBackdrop: false),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 360));
        expect(tester.takeException(), isNull);

        expect(
          find.byKey(const ValueKey('inbox-close-button')),
          findsOneWidget,
        );
        expect(
          find.byType(GrassBagGlassCircleButton),
          findsOneWidget,
        );

        final tokens = GrassBagTokens.resolve(GrassBagAccent.teal, brightness);
        if (tier == GrassBagGlassTier.solid) {
          expect(find.byType(BackdropFilter), findsNothing);
          final solidBox = tester.widget<DecoratedBox>(
            find.byKey(const ValueKey('inbox-sheet-solid-surface')),
          );
          final dec = solidBox.decoration as ShapeDecoration;
          expect(dec.color, equals(tokens.cardSolid));
          expect(dec.shadows, isNull);
          expect((dec.shape as RoundedSuperellipseBorder).side, BorderSide.none);
        } else {
          expect(
            find.byKey(const ValueKey('inbox-live-backdrop-filter')),
            findsOneWidget,
          );
          expect(
            find.byKey(const ValueKey('inbox-sheet-glass-surface')),
            findsOneWidget,
          );
        }

        // Verify unified group platter has no 0.5px hard border in non-high-contrast.
        final groupBox = tester.widget<DecoratedBox>(
          find.descendant(
            of: find.byKey(const ValueKey('inbox-approvals-group')),
            matching: find.byType(DecoratedBox),
          ).first,
        );
        final groupShape =
            (groupBox.decoration as ShapeDecoration).shape as RoundedSuperellipseBorder;
        expect(groupShape.side, equals(BorderSide.none));

        Navigator.of(tester.element(find.byType(_InboxSheetLauncher))).pop();
        await tester.pumpAndSettle();
      }
    }

    // High-contrast mode restores crisp accessible boundaries.
    final hcContainer = ProviderContainer();
    addTearDown(hcContainer.dispose);
    _seedInboxController(hcContainer, tier: GrassBagGlassTier.liquid);
    await tester.pumpWidget(
      _wrapHarness(
        brightness: Brightness.dark,
        tier: GrassBagGlassTier.liquid,
        highContrast: true,
        container: hcContainer,
        home: const _InboxSheetLauncher(withAmbientBackdrop: false),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 360));
    expect(tester.takeException(), isNull);
    final hcTokens = GrassBagTokens.resolve(GrassBagAccent.teal, Brightness.dark);
    expect(find.byType(BackdropFilter), findsNothing);
    final hcSolid = tester.widget<DecoratedBox>(
      find.byKey(const ValueKey('inbox-sheet-solid-surface')),
    );
    final hcDec = hcSolid.decoration as ShapeDecoration;
    expect(hcDec.shadows, isNull);
    final hcSide = (hcDec.shape as RoundedSuperellipseBorder).side;
    expect(hcSide.color, equals(hcTokens.sepStrong));
    expect(hcSide.width, equals(1.0));
  });

  testWidgets('PendingInboxSheet 仅 GrassBagGlassTierScope 降级 solid 也同步生效', (tester) async {
    if (isBeforeCapture) return;
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final container = ProviderContainer();
    addTearDown(container.dispose);
    // Provider requests liquid while ambient scope forces solid.
    _seedInboxController(container, tier: GrassBagGlassTier.liquid);
    await tester.pumpWidget(
      _wrapHarness(
        brightness: Brightness.light,
        tier: GrassBagGlassTier.solid,
        container: container,
        home: const _InboxSheetLauncher(withAmbientBackdrop: false),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 360));
    expect(tester.takeException(), isNull);
    expect(
      find.byKey(const ValueKey('inbox-sheet-solid-surface')),
      findsOneWidget,
    );
    expect(find.byType(BackdropFilter), findsNothing);
  });

  testWidgets('MiniAppsCenterPage 与 AI 创建弹窗三档材质及高对比度回归', (tester) async {
    if (isBeforeCapture) return;
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    for (final tier in GrassBagGlassTier.values) {
      for (final brightness in Brightness.values) {
        final container = ProviderContainer();
        addTearDown(container.dispose);
        final ctrl = container.read(appProvider.notifier);
        ctrl.state = ctrl.state.copyWith(glassTier: tier);
        await tester.pumpWidget(
          _wrapHarness(
            brightness: brightness,
            tier: tier,
            container: container,
            home: const MiniAppsCenterPage(),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 220));
        expect(tester.takeException(), isNull);
        expect(find.byType(GrassBagUnifiedHeader), findsOneWidget);
        expect(
          find.byKey(const ValueKey('miniapp-card-calm-breath')),
          findsOneWidget,
        );
        // No 0.5px StadiumBorder outline on flagship/card pills outside high contrast.
        for (final el in find.byType(Container).evaluate()) {
          final dec = (el.widget as Container).decoration;
          if (dec is ShapeDecoration && dec.shape is StadiumBorder) {
            final side = (dec.shape as StadiumBorder).side;
            expect(side, equals(BorderSide.none));
          }
        }
      }
    }

    // AI Builder sheet: borderless chips/toggle/copy in normal mode, crisp selection ring.
    for (final highContrast in const [false, true]) {
      await tester.pumpWidget(
        _wrapHarness(
          brightness: Brightness.dark,
          tier: GrassBagGlassTier.liquid,
          highContrast: highContrast,
          home: const _BuilderSheetLauncher(tier: GrassBagGlassTier.liquid),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 360));
      expect(tester.takeException(), isNull);

      final copyContainer = tester.widget<Container>(
        find.descendant(
          of: find.byKey(const ValueKey('ai-builder-copy')),
          matching: find.byType(Container),
        ).first,
      );
      final copySide = ((copyContainer.decoration as ShapeDecoration).shape as CircleBorder).side;
      if (highContrast) {
        expect(copySide.width, equals(1.0));
      } else {
        expect(copySide, equals(BorderSide.none));
      }

      final unselectedPreset = tester.widget<Container>(
        find.descendant(
          of: find.byKey(const ValueKey('ai-builder-preset-minimalFlat')),
          matching: find.byType(Container),
        ).first,
      );
      final unselectedSide =
          ((unselectedPreset.decoration as ShapeDecoration).shape as RoundedSuperellipseBorder)
              .side;
      if (highContrast) {
        expect(unselectedSide.width, equals(0.9));
      } else {
        expect(unselectedSide, equals(BorderSide.none));
      }

      final selectedPreset = tester.widget<Container>(
        find.descendant(
          of: find.byKey(const ValueKey('ai-builder-preset-liquidGlass')),
          matching: find.byType(Container),
        ).first,
      );
      final selectedSide =
          ((selectedPreset.decoration as ShapeDecoration).shape as RoundedSuperellipseBorder)
              .side;
      expect(selectedSide.width, greaterThanOrEqualTo(1.5));

      Navigator.of(tester.element(find.byType(_BuilderSheetLauncher))).pop();
      await tester.pumpAndSettle();
    }
  });

  test('源码守卫：双文件均接入 resolveAmbientGlassTier 且无手写 BoxShadow 与 0.5px 硬描边', () {
    if (isBeforeCapture) return;
    final inboxSrc = File('lib/ui/common/pending_inbox_sheet.dart').readAsStringSync();
    final miniAppsSrc = File('lib/ui/features/mini_apps_page.dart').readAsStringSync();

    expect(inboxSrc, contains('resolveAmbientGlassTier'));
    expect(inboxSrc, contains('GrassBagGlassCircleButton'));
    expect(inboxSrc, isNot(contains('BoxShadow(')));
    expect(inboxSrc, isNot(contains('width: 0.5')));

    expect(miniAppsSrc, contains('resolveAmbientGlassTier'));
    expect(miniAppsSrc, isNot(contains('BoxShadow(')));
    expect(miniAppsSrc, isNot(contains('width: 0.5')));
    expect(RegExp(r'\bOpacity\s*\(').hasMatch(miniAppsSrc), isFalse);
  });
}
