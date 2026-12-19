import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/data/grassbag_storage.dart';
import 'package:grassbag/state/app_state.dart';
import 'package:grassbag/theme/grassbag_glass.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui/common/grassbag_sheets.dart';
import 'package:grassbag/ui/features/subagent_topology_tree.dart';
import 'package:grassbag/ui/features/subagents_page.dart';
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
          loader.addFont(Future<ByteData>.value(ByteData.sublistView(await f.readAsBytes())));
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

  await tryLoad('SFPro', ['/System/Library/Fonts/SFNS.ttf']);
  await tryLoad('HiraginoSansGB', [
    '/System/Library/Fonts/Hiragino Sans GB.ttc',
    '/System/Library/Fonts/STHeiti Medium.ttc',
    '/System/Library/Fonts/Supplemental/Arial Unicode.ttf',
  ]);
  await tryLoad('FlutterTest', [
    '/System/Library/Fonts/Hiragino Sans GB.ttc',
    '/System/Library/Fonts/STHeiti Medium.ttc',
  ]);
  await tryLoad('SF Mono', [
    '/System/Library/Fonts/SFNSMono.ttf',
    '/System/Library/Fonts/Hiragino Sans GB.ttc',
  ]);
  await tryLoad('SFMono', [
    '/System/Library/Fonts/SFNSMono.ttf',
    '/System/Library/Fonts/Hiragino Sans GB.ttc',
  ]);
  await tryLoad('monospace', [
    '/System/Library/Fonts/SFNSMono.ttf',
    '/System/Library/Fonts/Hiragino Sans GB.ttc',
  ]);
  final pubCache = Directory('${Platform.environment['HOME'] ?? ''}/.pub-cache/hosted/pub.dev');
  if (pubCache.existsSync()) {
    for (final entry in pubCache.listSync()) {
      if (entry is Directory && entry.path.contains('cupertino_icons-')) {
        final ttf = '${entry.path}/assets/CupertinoIcons.ttf';
        if (File(ttf).existsSync()) {
          await tryLoad('packages/cupertino_icons/CupertinoIcons', [ttf]);
          await tryLoad('CupertinoIcons', [ttf]);
          break;
        }
      }
    }
  }
}

class _TestCapabilityKernel implements AgentKernelPort {
  _TestCapabilityKernel(this._delegate, {required this.supportsStreams});

  final AgentKernelPort _delegate;
  final bool supportsStreams;

  @override
  KernelRuntimeDescriptor get descriptor => const KernelRuntimeDescriptor(
        kernelId: 'novacore',
        displayName: 'NovaCore Runtime',
        shortName: 'NovaCore',
        configPathHint: '~/.novacore/config.yaml',
        installGuide: 'novacore init',
      );

  @override
  KernelCapabilities get capabilities =>
      _delegate.capabilities.copyWith(subagentStreams: supportsStreams);

  @override
  KernelAuthPolicy get authPolicy => _delegate.authPolicy;

  @override
  KernelSettingsPort get settingsPort => _delegate.settingsPort;

  @override
  KernelBundlePolicy get bundlePolicy => _delegate.bundlePolicy;

  @override
  SchemaNormalizerPort get schemaNormalizer => _delegate.schemaNormalizer;

  @override
  ProviderCodecPort get providerCodec => _delegate.providerCodec;

  @override
  InteractionKind classifyInteractionKind(String wireKind) =>
      _delegate.classifyInteractionKind(wireKind);

  @override
  String wireKindForInteraction(InteractionKind kind) =>
      _delegate.wireKindForInteraction(kind);

  @override
  RuntimeModuleApproval? decodeRuntimeModuleApproval({
    required String interactionId,
    required String wireKind,
    required Map<String, dynamic> payload,
    String? sessionId,
    String? subagentLabel,
    String? defaultModuleName,
    String? defaultSummary,
  }) =>
      _delegate.decodeRuntimeModuleApproval(
        interactionId: interactionId,
        wireKind: wireKind,
        payload: payload,
        sessionId: sessionId,
        subagentLabel: subagentLabel,
        defaultModuleName: defaultModuleName,
        defaultSummary: defaultSummary,
      );

  @override
  List<RuntimeDynamicModuleEntry> decodeDynamicModules(Map<String, dynamic> rawResponse) =>
      _delegate.decodeDynamicModules(rawResponse);

  @override
  String formatSavingLabel({
    required bool saving,
    required bool dirty,
    required String submitLabel,
  }) =>
      _delegate.formatSavingLabel(saving: saving, dirty: dirty, submitLabel: submitLabel);

  @override
  String formatSaveErrorTitle() => _delegate.formatSaveErrorTitle();

  @override
  String formatDeleteEntryMessage() => _delegate.formatDeleteEntryMessage();
}

class _SilentSubagentsController extends GrassBagController {
  @override
  Future<void> refreshSubagentsOnly({bool silent = false}) async {}
}

List<SubagentItem> _sampleItems() => const [
      SubagentItem(
        id: 'sub-arch',
        name: '架构与协议分析员',
        role: 'Architecture Researcher',
        status: 'running',
        taskSummary: '核查子代理能力位门控链路与降级边界',
        model: 'DeepSeek R1',
        durationLabel: '14.2s',
        worktreeBranch: 'wt/kernel-gate',
        outputPreview: '''[scan] 检索 app/lib/kernel/agent_kernel_port.dart ...
[check] KernelCapabilities.subagentStreams 已就绪
[think] 生成父子拓扑树三档材质精修方案…''',
      ),
      SubagentItem(
        id: 'sub-ui',
        name: '液态玻璃组件工匠',
        role: 'UI Engineer',
        status: 'running',
        taskSummary: '精修三档材质切换与零框套框双描边',
        model: 'Claude Sonnet 4',
        durationLabel: '9.6s',
        worktreeBranch: 'wt/topology-ui',
        outputPreview: '''[edit] subagent_topology_tree.dart: 去硬边框双描边
[verify] 核验 Liquid / Frosted / Solid 深浅色视觉''',
      ),
      SubagentItem(
        id: 'sub-verify',
        name: '回归与降级验证员',
        role: 'Verification Runner',
        status: 'waiting',
        taskSummary: '等待组件合流后执行全套断言与预览渲染',
        model: 'DeepSeek V4',
        durationLabel: '2.4s',
        worktreeBranch: 'wt/topology-test',
        outputPreview: '等待 sub-ui 完成编译后启动 flutter test…',
      ),
    ];

Map<String, SessionBranchNode> _sampleBranches() => const {
      'sub-arch': SessionBranchNode(
        sessionId: 'sub-arch',
        rootSessionId: 'sess-main',
        parentSessionId: 'sess-main',
      ),
      'sub-ui': SessionBranchNode(
        sessionId: 'sub-ui',
        rootSessionId: 'sess-main',
        parentSessionId: 'sub-arch',
      ),
      'sub-verify': SessionBranchNode(
        sessionId: 'sub-verify',
        rootSessionId: 'sess-main',
        parentSessionId: 'sub-ui',
      ),
    };

void _configureViewport(WidgetTester tester, {Size size = const Size(390, 844)}) {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1.0;
  tester.view.viewPadding = const FakeViewPadding(top: 44, bottom: 34);
  tester.view.padding = const FakeViewPadding(top: 44, bottom: 34);
  addTearDown(tester.view.reset);
}

_SilentSubagentsController _makeController({
  required GrassBagGlassTier tier,
  required bool supportsStreams,
}) {
  final ctrl = _SilentSubagentsController();
  final activeHost = ctrl.state.activeHost.copyWith(
    online: true,
    bridged: true,
    directMode: true,
  );
  // ignore: invalid_use_of_protected_member, invalid_use_of_visible_for_testing_member
  ctrl.state = ctrl.state.copyWith(
    glassTier: tier,
    connectionPhase: ConnectionPhase.connected,
    hosts: [for (final h in ctrl.state.hosts) h.id == activeHost.id ? activeHost : h],
    activeSessionId: 'sess-main',
    parentSessionTitle: 'R24-B1 协作拓扑精修',
    modelName: 'DeepSeek R1',
    subagents: _sampleItems(),
    sessionBranches: _sampleBranches(),
    kernel: _TestCapabilityKernel(ctrl.state.kernel, supportsStreams: supportsStreams),
  );
  return ctrl;
}

Widget _wrapPage(
  Widget home, {
  required ProviderContainer container,
  required Brightness brightness,
  required GrassBagGlassTier tier,
  GlobalKey? boundaryKey,
}) {
  final captureRealFonts = (Platform.environment['GB_R24_PREVIEW_DIR'] ?? '').trim().isNotEmpty;
  final base = GrassBagTokens.resolve(GrassBagAccent.teal, brightness).toMaterialTheme();
  final theme = captureRealFonts
      ? base.copyWith(
          textTheme: base.textTheme.apply(
            fontFamily: 'SFPro',
            fontFamilyFallback: const ['HiraginoSansGB'],
          ),
          primaryTextTheme: base.primaryTextTheme.apply(
            fontFamily: 'SFPro',
            fontFamilyFallback: const ['HiraginoSansGB'],
          ),
        )
      : base;
  final app = MaterialApp(
    debugShowCheckedModeBanner: false,
    theme: theme,
    builder: (context, child) => MediaQuery(
      data: MediaQuery.of(context).copyWith(disableAnimations: true),
      child: GrassBagGlassTierScope(
        tier: tier,
        child: GlassAccessibilityScope(
          child: GrassBagGlobalToastHost(child: child ?? const SizedBox.shrink()),
        ),
      ),
    ),
    home: home,
  );
  return UncontrolledProviderScope(
    container: container,
    child: boundaryKey != null ? RepaintBoundary(key: boundaryKey, child: app) : app,
  );
}

Future<void> _maybeCapture(WidgetTester tester, GlobalKey key, String filename) async {
  final dir = Platform.environment['GB_R24_PREVIEW_DIR'];
  if (dir == null || dir.trim().isEmpty) return;
  await tester.runAsync(() async {
    final boundary = key.currentContext?.findRenderObject() as RenderRepaintBoundary?;
    if (boundary == null) return;
    final img = await boundary.toImage(pixelRatio: 2.0);
    final data = await img.toByteData(format: ui.ImageByteFormat.png);
    img.dispose();
    if (data == null) return;
    final outDir = Directory(dir);
    if (!outDir.existsSync()) outDir.createSync(recursive: true);
    await File('${outDir.path}/$filename').writeAsBytes(data.buffer.asUint8List(), flush: true);
  });
}

bool _shapeHasVisibleBorder(ShapeBorder? shape) {
  if (shape is RoundedSuperellipseBorder) return shape.side != BorderSide.none && shape.side.width > 0;
  if (shape is StadiumBorder) return shape.side != BorderSide.none && shape.side.width > 0;
  if (shape is RoundedRectangleBorder) return shape.side != BorderSide.none && shape.side.width > 0;
  if (shape is CircleBorder) return shape.side != BorderSide.none && shape.side.width > 0;
  return false;
}

void _expectNoBoxDecorationBorders(WidgetTester tester, Finder root) {
  final containers = tester.widgetList<Container>(
    find.descendant(of: root, matching: find.byType(Container)),
  );
  for (final c in containers) {
    final dec = c.decoration;
    if (dec is BoxDecoration) {
      expect(dec.border, isNull, reason: 'BoxDecoration border leaks double outline inside $root');
    }
  }
  final animated = tester.widgetList<AnimatedContainer>(
    find.descendant(of: root, matching: find.byType(AnimatedContainer)),
  );
  for (final c in animated) {
    final dec = c.decoration;
    if (dec is BoxDecoration) {
      expect(dec.border, isNull, reason: 'AnimatedContainer BoxDecoration border leaks inside $root');
    }
    if (dec is ShapeDecoration) {
      expect(_shapeHasVisibleBorder(dec.shape), isFalse,
          reason: 'AnimatedContainer ShapeDecoration border leaks inside $root');
    }
  }
}

void main() {
  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    GrassBagController.disableAutoAppUpdateCheck = true;
    if ((Platform.environment['GB_R24_PREVIEW_DIR'] ?? '').trim().isNotEmpty) {
      await _loadRealFontsIfAvailable();
    }
  });

  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    GrassBagStorage.instance.resetCacheForTest();
  });

  group('R24-B1 Subagents & Topology Tree 3-tier liquid glass audit', () {
    for (final tier in GrassBagGlassTier.values) {
      for (final brightness in [Brightness.light, Brightness.dark]) {
        final label = '${brightness.name}/${tier.name}';

        testWidgets('topology view ($label): header preserved, zero double borders', (tester) async {
          _configureViewport(tester);
          final ctrl = _makeController(tier: tier, supportsStreams: true);
          final container = ProviderContainer(overrides: [appProvider.overrideWith((_) => ctrl)]);
          final key = GlobalKey();

          await tester.pumpWidget(
            _wrapPage(
              const SubagentsPage(),
              container: container,
              brightness: brightness,
              tier: tier,
              boundaryKey: key,
            ),
          );
          await tester.pumpAndSettle();

          // Floating liquid glass header must be preserved untouched (back + refresh buttons).
          final header = tester.widget<GrassBagUnifiedHeader>(find.byType(GrassBagUnifiedHeader));
          expect(header.tier, tier);
          expect(find.byType(GrassBagGlassCircleButton), findsNWidgets(2));

          final telemetryBar = find.byKey(const ValueKey('subagent-telemetry-bar'));
          final tree = find.byKey(const ValueKey('subagent-topology-tree'));
          expect(telemetryBar, findsOneWidget);
          expect(tree, findsOneWidget);

          // Zero BoxDecoration borders in telemetry bar and entire topology tree.
          _expectNoBoxDecorationBorders(tester, telemetryBar);
          _expectNoBoxDecorationBorders(tester, tree);

          // Single-layer glass inside topology tree: 1 root anchor + 3 subagent cards.
          final treeSurfaces = tester
              .widgetList<GrassBagFresnelGlassSurface>(
                find.descendant(of: tree, matching: find.byType(GrassBagFresnelGlassSurface)),
              )
              .toList();
          expect(treeSurfaces.length, 4);
          for (final s in treeSurfaces) {
            expect(s.elevated, isFalse);
            expect(s.paintTopSheen, isFalse);
          }

          // Live tail well uses borderless recessed ShapeDecoration, zero BoxDecoration border.
          final tailWell = find.byKey(const ValueKey('subagent-tail-well-sub-arch'));
          expect(tailWell, findsOneWidget);
          final tailBoxes = tester.widgetList<DecoratedBox>(
            find.descendant(of: tailWell, matching: find.byType(DecoratedBox)),
          );
          for (final box in tailBoxes) {
            final dec = box.decoration;
            if (dec is ShapeDecoration) {
              expect(_shapeHasVisibleBorder(dec.shape), isFalse,
                  reason: 'Tail well must not draw an inner border stroke ($label)');
            }
          }

          // Capture live liquid after previews.
          if (tier == GrassBagGlassTier.liquid) {
            await _maybeCapture(tester, key, 'after-${brightness.name}-liquid.png');
          } else if (tier == GrassBagGlassTier.frosted) {
            await _maybeCapture(tester, key, 'after-${brightness.name}-frosted.png');
          }

          await tester.pumpWidget(const SizedBox.shrink());
          container.dispose();
          await tester.pump(const Duration(seconds: 1));
        });

        testWidgets('degraded notice ($label): innerWell in glass tiers, borderless in solid',
            (tester) async {
          _configureViewport(tester);
          final ctrl = _makeController(tier: tier, supportsStreams: false);
          final container = ProviderContainer(overrides: [appProvider.overrideWith((_) => ctrl)]);
          final key = GlobalKey();

          await tester.pumpWidget(
            _wrapPage(
              const SubagentsPage(),
              container: container,
              brightness: brightness,
              tier: tier,
              boundaryKey: key,
            ),
          );
          await tester.pumpAndSettle();

          final notice = find.byKey(const ValueKey('subagent-degraded-notice'));
          expect(notice, findsOneWidget);
          expect(find.textContaining('NovaCore'), findsOneWidget);
          expect(find.textContaining('DSH'), findsNothing);
          _expectNoBoxDecorationBorders(tester, notice);

          if (tier == GrassBagGlassTier.solid) {
            // Solid degrades cleanly to borderless tonal DecoratedBox without nested Fresnel surface.
            expect(
              find.descendant(
                of: notice,
                matching: find.byType(GrassBagFresnelGlassSurface),
              ),
              findsNothing,
            );
            final innerBoxes = tester.widgetList<DecoratedBox>(
              find.descendant(of: notice, matching: find.byType(DecoratedBox)),
            );
            expect(innerBoxes, isNotEmpty);
            for (final box in innerBoxes) {
              final dec = box.decoration;
              if (dec is ShapeDecoration) {
                expect(_shapeHasVisibleBorder(dec.shape), isFalse);
              }
            }
            await _maybeCapture(tester, key, 'after-${brightness.name}-solid-degraded.png');
          } else {
            final surface = tester.widget<GrassBagFresnelGlassSurface>(
              find.descendant(
                of: notice,
                matching: find.byType(GrassBagFresnelGlassSurface),
              ),
            );
            expect(surface.innerWell, isTrue);
            expect(surface.elevated, isFalse);
            expect(surface.paintTopSheen, isFalse);
          }

          await tester.pumpWidget(const SizedBox.shrink());
          container.dispose();
          await tester.pump(const Duration(seconds: 1));
        });

        testWidgets('list mode ($label): SubagentLineageCard inner wells avoid double border leak',
            (tester) async {
          _configureViewport(tester);
          final ctrl = _makeController(tier: tier, supportsStreams: true);
          final container = ProviderContainer(overrides: [appProvider.overrideWith((_) => ctrl)]);
          final key = GlobalKey();

          await tester.pumpWidget(
            _wrapPage(
              const SubagentsPage(initialViewMode: SubagentViewMode.list),
              container: container,
              brightness: brightness,
              tier: tier,
              boundaryKey: key,
            ),
          );
          await tester.pumpAndSettle();

          final firstCard = find.byType(SubagentLineageCard).first;
          expect(firstCard, findsOneWidget);
          _expectNoBoxDecorationBorders(tester, firstCard);

          if (tier == GrassBagGlassTier.solid) {
            // In Solid mode, every SubagentLineageCard inner well (worktree pill, output preview,
            // and action pills) renders a borderless tonal ShapeDecoration so only the outer
            // GrassBagCard carries a hairline edge (zero double-border leak from card wells).
            for (final textFinder in [
              find.descendant(of: firstCard, matching: find.textContaining('独立分支：')),
              find.descendant(of: firstCard, matching: find.textContaining('补充指令')),
              find.descendant(of: firstCard, matching: find.textContaining('查看会话')),
              find.descendant(of: firstCard, matching: find.textContaining('中断')),
            ]) {
              expect(textFinder, findsOneWidget);
              final enclosing = tester.widgetList<GrassBagFresnelGlassSurface>(
                find.ancestor(of: textFinder, matching: find.byType(GrassBagFresnelGlassSurface)),
              );
              expect(enclosing.length, 1);
              expect(enclosing.single.innerWell, isFalse);
            }
          } else {
            // In Liquid/Frosted modes, inner wells use GrassBagFresnelGlassSurface(innerWell: true).
            final innerWells = tester
                .widgetList<GrassBagFresnelGlassSurface>(
                  find.descendant(of: firstCard, matching: find.byType(GrassBagFresnelGlassSurface)),
                )
                .where((w) => w.innerWell)
                .toList();
            expect(innerWells.length, greaterThanOrEqualTo(5));
            for (final w in innerWells) {
              expect(w.elevated, isFalse);
              expect(w.paintTopSheen, isFalse);
            }
          }

          if (tier == GrassBagGlassTier.solid && brightness == Brightness.dark) {
            await _maybeCapture(tester, key, 'after-dark-solid-list.png');
          }

          await tester.pumpWidget(const SizedBox.shrink());
          container.dispose();
          await tester.pump(const Duration(seconds: 1));
        });
      }
    }
  });
}
