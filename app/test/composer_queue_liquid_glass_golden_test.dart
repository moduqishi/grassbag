import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/cupertino.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gbridge_client/gbridge_client.dart';
import 'package:grassbag/data/grassbag_storage.dart';
import 'package:grassbag/state/app_state.dart';
import 'package:grassbag/theme/grassbag_glass.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui/chat/composer_queue.dart';
import 'package:liquid_glass_widgets/liquid_glass_widgets.dart';
import 'package:shared_preferences/shared_preferences.dart';

bool _realFontsLoaded = false;
const List<String> _kFallbackFamilies = ['HiraginoSansGB', 'ArialUnicode'];

Future<void> _loadRealMacOsFontsIfPresent() async {
  if (_realFontsLoaded) return;
  _realFontsLoaded = true;

  Future<void> loadSingle(String family, String path) async {
    final file = File(path);
    if (!file.existsSync()) return;
    try {
      final bytes = await file.readAsBytes();
      final loader = FontLoader(family)
        ..addFont(Future<ByteData>.value(ByteData.sublistView(bytes)));
      await loader.load();
    } catch (_) {
      // Gracefully fall back on non-macOS CI hosts.
    }
  }

  await loadSingle('Roboto', '/System/Library/Fonts/SFNS.ttf');
  await loadSingle('.AppleSystemUIFont', '/System/Library/Fonts/SFNS.ttf');
  await loadSingle('CupertinoSystemText', '/System/Library/Fonts/SFNS.ttf');
  await loadSingle('CupertinoSystemDisplay', '/System/Library/Fonts/SFNS.ttf');
  await loadSingle('monospace', '/System/Library/Fonts/SFNSMono.ttf');
  await loadSingle('HiraginoSansGB', '/System/Library/Fonts/Hiragino Sans GB.ttc');
  await loadSingle('ArialUnicode', '/System/Library/Fonts/Supplemental/Arial Unicode.ttf');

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
              final ttf = File('${pkgDir.path}/assets/CupertinoIcons.ttf');
              if (ttf.existsSync()) {
                await loadSingle('packages/cupertino_icons/CupertinoIcons', ttf.path);
                await loadSingle('CupertinoIcons', ttf.path);
              }
            }
            break;
          }
        }
      }
    } catch (_) {}
  }
}

class _OrchestrationTestController extends GrassBagController {
  _OrchestrationTestController({
    required List<QueuedMessageItem> queued,
    AgentKernelPort? kernel,
    bool withQueueNext = true,
    bool isStreaming = true,
  }) {
    state = state.copyWith(
      onboardingCompleted: true,
      activeSessionId: 'sess-queue-r4f1',
      connectionPhase: ConnectionPhase.connected,
      glassTier: GrassBagGlassTier.frosted,
      isStreaming: isStreaming,
      hosts: [state.localHost.copyWith(online: true, bridged: true)],
      liveCapabilities: Capabilities.fromJson({
        'v': 1,
        'bootId': 'boot-r4f1',
        'domains': {
          'chat': {
            'ok': true,
            'features': ['queue', 'steer', if (withQueueNext) 'queue-next-v1'],
          },
        },
      }),
      kernel: kernel,
      queuedMessages: queued,
    );
  }

  final List<String> calls = <String>[];
  Completer<bool>? pendingMoveCompleter;
  Completer<bool>? pendingPromoteCompleter;
  bool nextMoveResult = true;
  bool nextPromoteResult = true;

  @override
  bool get canMoveQueuedTurn =>
      state.liveCapabilities?.hasFeature('chat', 'queue-next-v1') == true &&
      state.queuedMessages.where((q) => q.mode == 'queue').length >= 2;

  @override
  Future<bool> moveQueuedTurnFirst(
    String id, {
    required List<String> expected,
  }) async {
    calls.add('pin:$id:${expected.join(',')}');
    final completer = pendingMoveCompleter;
    final accepted = completer != null ? await completer.future : nextMoveResult;
    if (!accepted) return false;
    final items = List<QueuedMessageItem>.of(state.queuedMessages);
    final firstQueue = items.indexWhere((q) => q.mode == 'queue');
    final idx = items.indexWhere((q) => q.id == id && q.mode == 'queue');
    if (firstQueue >= 0 && idx > firstQueue) {
      final chosen = items.removeAt(idx);
      items.insert(firstQueue, chosen);
      state = state.copyWith(queuedMessages: List.unmodifiable(items));
    }
    return true;
  }

  @override
  Future<bool> promoteQueuedMessage(String id) async {
    calls.add('promote:$id');
    final completer = pendingPromoteCompleter;
    final accepted = completer != null ? await completer.future : nextPromoteResult;
    if (!accepted) return false;
    final items = List<QueuedMessageItem>.of(state.queuedMessages);
    final idx = items.indexWhere((q) => q.id == id);
    if (idx >= 0) {
      final chosen = items.removeAt(idx).copyWith(mode: 'steer');
      final firstQueue = items.indexWhere((q) => q.mode != 'steer');
      items.insert(firstQueue < 0 ? items.length : firstQueue, chosen);
      state = state.copyWith(queuedMessages: List.unmodifiable(items));
    }
    return true;
  }

  @override
  Future<bool> recallQueuedMessage(String id) async {
    calls.add('recall:$id');
    state = state.copyWith(
      queuedMessages: state.queuedMessages
          .where((q) => q.id != id)
          .toList(growable: false),
    );
    return true;
  }
}

class _DegradedKernelPort implements AgentKernelPort {
  _DegradedKernelPort(this._delegate);

  final AgentKernelPort _delegate;

  @override
  KernelRuntimeDescriptor get descriptor => const KernelRuntimeDescriptor(
        kernelId: 'minimal-agent',
        displayName: 'Generic Agent Kernel',
        shortName: 'Agent',
        configPathHint: '~/.agent/config.json',
        installGuide: 'agent serve',
      );

  @override
  KernelCapabilities get capabilities => const KernelCapabilities.minimal();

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
  List<RuntimeDynamicModuleEntry> decodeDynamicModules(
    Map<String, dynamic> rawResponse,
  ) =>
      _delegate.decodeDynamicModules(rawResponse);

  @override
  String formatSavingLabel({
    required bool saving,
    required bool dirty,
    required String submitLabel,
  }) =>
      _delegate.formatSavingLabel(
        saving: saving,
        dirty: dirty,
        submitLabel: submitLabel,
      );

  @override
  String formatSaveErrorTitle() => _delegate.formatSaveErrorTitle();

  @override
  String formatDeleteEntryMessage() => _delegate.formatDeleteEntryMessage();
}

const _kSingleQueueLight = <QueuedMessageItem>[
  QueuedMessageItem(
    id: 'q-single-1',
    text: '顺便把 390pt 窄屏下的暗色对比度也校对一遍',
    mode: 'queue',
    serverAcked: true,
    rpcId: 'rpc-single-1',
  ),
];

const _kSingleSteerDark = <QueuedMessageItem>[
  QueuedMessageItem(
    id: 'q-steer-single',
    text: '立即插话：把暗色模式 0.5px 菲涅尔高光压柔和一点',
    mode: 'steer',
    serverAcked: true,
    rpcId: 'rpc-steer-single',
  ),
];

const _kMultiQueueItems = <QueuedMessageItem>[
  QueuedMessageItem(
    id: 'q-m-1',
    text: '先暂停重构，优先保留原有 ValueKey 与撤回草稿契约',
    mode: 'steer',
    serverAcked: true,
    rpcId: 'rpc-m-1',
  ),
  QueuedMessageItem(
    id: 'q-m-2',
    text: '补齐非支持 turnQueueSteer 内核的只读降级回归测试',
    mode: 'queue',
    serverAcked: true,
    rpcId: 'rpc-m-2',
  ),
  QueuedMessageItem(
    id: 'q-m-3',
    text: '最后跑一遍全量 flutter analyze 与 repo invariants 校验',
    mode: 'queue',
    serverAcked: true,
    rpcId: 'rpc-m-3',
  ),
];

Future<void> _captureBoundaryPng(
  WidgetTester tester,
  GlobalKey boundaryKey,
  String outputPath,
) async {
  await tester.runAsync(() async {
    final boundary =
        boundaryKey.currentContext!.findRenderObject()! as RenderRepaintBoundary;
    final image = await boundary.toImage(pixelRatio: 2.0);
    final byteData = await image.toByteData(format: ui.ImageByteFormat.png);
    image.dispose();
    final bytes = byteData!.buffer.asUint8List();
    final outFile = File(outputPath);
    outFile.parent.createSync(recursive: true);
    await outFile.writeAsBytes(bytes, flush: true);
  });
}

Widget _mockComposerPill(GrassBagTokens t, {required bool isCompact}) {
  final surfaceTint = t.isDark
      ? Color.lerp(t.cardSolid, Colors.white, 0.045)!.withValues(alpha: 0.72)
      : Colors.white.withValues(alpha: 0.86);
  return GrassBagFresnelGlassSurface(
    borderRadius: 24,
    tintColor: surfaceTint,
    paintTopSheen: false,
    padding: EdgeInsets.fromLTRB(isCompact ? 14 : 16, 10, isCompact ? 10 : 12, 9),
    child: Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          '输入下一条补充指令，生成中可随时插话或排队…',
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(fontSize: 13, color: t.text3, height: 1.3),
        ),
        const SizedBox(height: 8),
        Row(
          children: [
            GrassBagFresnelGlassSurface(
              isCircle: true,
              innerWell: true,
              width: 30,
              height: 30,
              alignment: Alignment.center,
              child: Icon(CupertinoIcons.add, size: 15, color: t.text2),
            ),
            const SizedBox(width: 8),
            GrassBagFresnelGlassSurface(
              isPill: true,
              innerWell: true,
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(CupertinoIcons.sparkles, size: 11.5, color: t.primary),
                  const SizedBox(width: 5),
                  Text(
                    'Claude Sonnet 4',
                    style: TextStyle(
                      fontSize: 11.5,
                      fontWeight: FontWeight.w500,
                      color: t.text,
                    ),
                  ),
                ],
              ),
            ),
            const Spacer(),
            Container(
              width: 30,
              height: 30,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: t.primary,
              ),
              alignment: Alignment.center,
              child: Icon(CupertinoIcons.stop_fill, size: 11.5, color: t.onPrimary),
            ),
          ],
        ),
      ],
    ),
  );
}

Widget _sectionLabel(GrassBagTokens t, String label, {Color? dotColor}) {
  return Padding(
    padding: const EdgeInsets.only(left: 6, bottom: 8),
    child: Row(
      children: [
        Container(
          width: 6,
          height: 6,
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            color: dotColor ?? t.primary,
          ),
        ),
        const SizedBox(width: 7),
        Expanded(
          child: Text(
            label,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: 12,
              fontWeight: FontWeight.w600,
              color: t.text2,
              letterSpacing: 0.1,
            ),
          ),
        ),
      ],
    ),
  );
}

Widget _mockChatContext(GrassBagTokens t, {required bool wide}) {
  final assistantBg = t.isDark
      ? Color.lerp(t.cardSolid, Colors.white, 0.04)!.withValues(alpha: 0.68)
      : Colors.white.withValues(alpha: 0.78);
  return Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      Row(
        children: [
          GrassBagFresnelGlassSurface(
            isPill: true,
            padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 5),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Container(
                  width: 6.5,
                  height: 6.5,
                  decoration: BoxDecoration(shape: BoxShape.circle, color: t.ok),
                ),
                const SizedBox(width: 6),
                Text(
                  wide ? 'Mac Studio · 主工作区' : 'Mac Studio',
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                    color: t.text,
                  ),
                ),
              ],
            ),
          ),
          const Spacer(),
          GrassBagFresnelGlassSurface(
            isPill: true,
            innerWell: true,
            padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 4),
            child: Text(
              '正在回复…',
              style: TextStyle(
                fontSize: 11,
                fontWeight: FontWeight.w500,
                color: t.primary,
              ),
            ),
          ),
        ],
      ),
      const SizedBox(height: 10),
      GrassBagFresnelGlassSurface(
        borderRadius: 15,
        tintColor: assistantBg,
        padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 9),
        child: Text(
          '正在执行多轮对话分析与液态玻璃校准，已完成组件接口与能力矩阵检查…',
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(fontSize: 12.5, color: t.text2, height: 1.38),
        ),
      ),
    ],
  );
}

class _ShowcaseStage {
  const _ShowcaseStage({
    required this.label,
    required this.items,
    required this.dotColor,
    this.initialExpanded = false,
    this.degradedKernel = false,
    this.previewIndices = const [0],
  });

  final String label;
  final List<QueuedMessageItem> items;
  final Color dotColor;
  final bool initialExpanded;
  final bool degradedKernel;
  final List<int> previewIndices;
}

Future<void> _pumpComparisonShowcase(
  WidgetTester tester, {
  required Brightness brightness,
  required Size logicalSize,
  required GlobalKey boundaryKey,
  required List<_ShowcaseStage> Function(GrassBagTokens t) buildStages,
  TargetPlatform platform = TargetPlatform.iOS,
}) async {
  debugDefaultTargetPlatformOverride = platform;
  tester.view.devicePixelRatio = 2.0;
  tester.view.physicalSize =
      Size(logicalSize.width * 2.0, logicalSize.height * 2.0);

  final tokens = GrassBagTokens.resolve(GrassBagAccent.teal, brightness);
  final baseTheme = tokens.toMaterialTheme();
  final theme = baseTheme.copyWith(
    textTheme: baseTheme.textTheme.apply(
      fontFamily: 'Roboto',
      fontFamilyFallback: _kFallbackFamilies,
    ),
  );
  final wide = logicalSize.width >= 600;
  final stages = buildStages(tokens);
  final ctrls = [
    for (final stage in stages)
      _OrchestrationTestController(
        queued: stage.items,
        kernel: stage.degradedKernel
            ? _DegradedKernelPort(kDefaultAgentKernel)
            : null,
        withQueueNext: !stage.degradedKernel,
      ),
  ];

  await tester.pumpWidget(
    GrassBagGlassTierScope(
      tier: GrassBagGlassTier.frosted,
      child: MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: theme,
        darkTheme: theme,
        themeMode:
            brightness == Brightness.dark ? ThemeMode.dark : ThemeMode.light,
        builder: (context, child) => GlassAccessibilityScope(
          child: child ?? const SizedBox.shrink(),
        ),
        home: RepaintBoundary(
          key: boundaryKey,
          child: Scaffold(
            backgroundColor: Colors.transparent,
            body: Stack(
              fit: StackFit.expand,
              children: [
                const GrassBagCanvasBackground(),
                Padding(
                  padding: EdgeInsets.fromLTRB(
                    wide ? 28 : 14,
                    wide ? 18 : 16,
                    wide ? 28 : 14,
                    16,
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      _mockChatContext(tokens, wide: wide),
                      const Spacer(),
                      for (var i = 0; i < stages.length; i++) ...[
                        if (i > 0) SizedBox(height: wide ? 18 : 14),
                        _sectionLabel(
                          tokens,
                          stages[i].label,
                          dotColor: stages[i].dotColor,
                        ),
                        ProviderScope(
                          overrides: [
                            appProvider.overrideWith((_) => ctrls[i]),
                          ],
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              for (final previewIdx in stages[i].previewIndices)
                                ComposerQueueDeck(
                                  queuedMessages: stages[i].items,
                                  lastRemovedItem: null,
                                  isStreaming: true,
                                  tier: GrassBagGlassTier.frosted,
                                  onBeforeRecall: () {},
                                  initialExpanded: stages[i].initialExpanded,
                                  initialPreviewIndex: previewIdx,
                                ),
                              _mockComposerPill(tokens, isCompact: !wide),
                            ],
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

Widget _wrapInteractiveDeck(
  _OrchestrationTestController ctrl, {
  Brightness brightness = Brightness.dark,
  bool initialExpanded = false,
  KernelCapabilities? kernelCapabilities,
  VoidCallback? onBeforeRecall,
  bool disableAnimations = false,
}) {
  final tokens = GrassBagTokens.resolve(GrassBagAccent.teal, brightness);
  return ProviderScope(
    overrides: [appProvider.overrideWith((_) => ctrl)],
    child: GrassBagGlassTierScope(
      tier: GrassBagGlassTier.frosted,
      child: MaterialApp(
        theme: tokens.toMaterialTheme(),
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context).copyWith(
            disableAnimations: disableAnimations,
          ),
          child: GlassAccessibilityScope(
            child: child ?? const SizedBox.shrink(),
          ),
        ),
        home: Scaffold(
          body: Align(
            alignment: Alignment.bottomCenter,
            child: Padding(
              padding: const EdgeInsets.all(12),
              child: Consumer(
                builder: (context, ref, _) {
                  final live = ref.watch(appProvider);
                  return ComposerQueueDeck(
                    queuedMessages: live.queuedMessages,
                    lastRemovedItem: live.lastRemovedQueuedMessage,
                    isStreaming: live.isStreaming,
                    tier: live.glassTier,
                    onBeforeRecall: onBeforeRecall ?? () {},
                    kernelCapabilities: kernelCapabilities,
                    initialExpanded: initialExpanded,
                  );
                },
              ),
            ),
          ),
        ),
      ),
    ),
  );
}

void main() {
  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    GrassBagController.disableAutoAppUpdateCheck = true;
    await _loadRealMacOsFontsIfPresent();
  });

  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    GrassBagStorage.instance.resetCacheForTest();
  });

  group('R4-F1 Kernel Decoupling & Capability Gate', () {
    test('composer_queue.dart contains zero hardcoded kernel-specific literals or imports', () {
      final file = File('lib/ui/chat/composer_queue.dart');
      expect(file.existsSync(), isTrue);
      final source = file.readAsStringSync();
      expect(RegExp(r'dsh', caseSensitive: false).hasMatch(source), isFalse);
      expect(RegExp(r'cordis', caseSensitive: false).hasMatch(source), isFalse);
      expect(source.contains('kernel/dsh'), isFalse);
    });

    testWidgets(
      'turnQueueSteer == false gracefully degrades to read-only capsule with safe vertical browsing and zero mutation controls',
      (tester) async {
        debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
        try {
          final ctrl = _OrchestrationTestController(
            queued: _kMultiQueueItems,
            kernel: _DegradedKernelPort(kDefaultAgentKernel),
            withQueueNext: false,
          );
          await tester.pumpWidget(
            _wrapInteractiveDeck(ctrl, initialExpanded: true),
          );
          await tester.pumpAndSettle();

          expect(find.byKey(const ValueKey('composer-queue-deck')), findsOneWidget);
          expect(find.byKey(const ValueKey('queue-readonly-degraded')), findsOneWidget);
          expect(find.text('排队待发'), findsOneWidget);
          expect(find.text('1/3'), findsOneWidget);
          expect(find.byKey(const ValueKey('queue-inline-list')), findsNothing);
          expect(find.byKey(const ValueKey('queue-inline-expand-toggle')), findsNothing);
          expect(find.byKey(const ValueKey('queue-inline-pin-q-m-3')), findsNothing);
          expect(find.byKey(const ValueKey('queue-inline-recall-q-m-1')), findsNothing);
          expect(find.byKey(const ValueKey('queue-mode-pill-q-m-1')), findsNothing);

          // Read-only vertical browse still works safely without mutating state.
          await tester.tap(find.byKey(const ValueKey('queue-preview-cycle')));
          await tester.pumpAndSettle();
          expect(find.text('2/3'), findsOneWidget);
          expect(
            tester.widget<Text>(find.byKey(const ValueKey('queue-preview-selected'))).data,
            _kMultiQueueItems[1].cleanDisplayText,
          );
          expect(ctrl.calls, isEmpty);
          expect(tester.takeException(), isNull);
        } finally {
          debugDefaultTargetPlatformOverride = null;
        }
      },
    );
  });

  group('R4-F1 Inline Liquid Glass Orchestration & Optimistic Rollback', () {
    testWidgets(
      'expands/collapses unified inline list across platforms and respects reduceMotion',
      (tester) async {
        for (final reduceMotion in [false, true]) {
          final ctrl = _OrchestrationTestController(queued: _kMultiQueueItems);
          await tester.binding.setSurfaceSize(const Size(390, 844));
          addTearDown(() => tester.binding.setSurfaceSize(null));

          await tester.pumpWidget(
            _wrapInteractiveDeck(
              ctrl,
              brightness: Brightness.dark,
              disableAnimations: reduceMotion,
            ),
          );
          await tester.pumpAndSettle();

          expect(find.byKey(const ValueKey('queue-inline-list')), findsNothing);
          await tester.tap(find.byKey(const ValueKey('queue-inline-expand-toggle')));
          await tester.pumpAndSettle();

          expect(find.byKey(const ValueKey('queue-inline-list')), findsOneWidget);
          expect(find.byKey(const ValueKey('queue-inline-row-q-m-1')), findsOneWidget);
          expect(find.byKey(const ValueKey('queue-inline-row-q-m-2')), findsOneWidget);
          expect(find.byKey(const ValueKey('queue-inline-row-q-m-3')), findsOneWidget);
          // Only non-first queue item exposes pin-to-next.
          expect(find.byKey(const ValueKey('queue-inline-pin-q-m-1')), findsNothing);
          expect(find.byKey(const ValueKey('queue-inline-pin-q-m-2')), findsNothing);
          expect(find.byKey(const ValueKey('queue-inline-pin-q-m-3')), findsOneWidget);
          expect(tester.takeException(), isNull);

          // Collapse back
          await tester.tap(find.byKey(const ValueKey('queue-inline-expand-toggle')));
          await tester.pumpAndSettle();
          expect(find.byKey(const ValueKey('queue-inline-list')), findsNothing);
          expect(tester.takeException(), isNull);
        }
      },
    );

    testWidgets(
      'optimistically pins non-first queued turn and rolls back cleanly when host rejects',
      (tester) async {
        final ctrl = _OrchestrationTestController(queued: _kMultiQueueItems);
        final moveCompleter = Completer<bool>();
        ctrl.pendingMoveCompleter = moveCompleter;

        await tester.binding.setSurfaceSize(const Size(390, 844));
        addTearDown(() => tester.binding.setSurfaceSize(null));

        await tester.pumpWidget(
          _wrapInteractiveDeck(ctrl, initialExpanded: true),
        );
        await tester.pumpAndSettle();

        final beforeTop2 =
            tester.getTopLeft(find.byKey(const ValueKey('queue-inline-row-q-m-2'))).dy;
        final beforeTop3 =
            tester.getTopLeft(find.byKey(const ValueKey('queue-inline-row-q-m-3'))).dy;
        expect(beforeTop3, greaterThan(beforeTop2));

        // Tap pin-to-next on q-m-3 -> immediately promoted above q-m-2 optimistically!
        await tester.tap(find.byKey(const ValueKey('queue-inline-pin-q-m-3')));
        await tester.pump();
        final optimisticTop2 =
            tester.getTopLeft(find.byKey(const ValueKey('queue-inline-row-q-m-2'))).dy;
        final optimisticTop3 =
            tester.getTopLeft(find.byKey(const ValueKey('queue-inline-row-q-m-3'))).dy;
        expect(optimisticTop3, lessThan(optimisticTop2));
        expect(ctrl.calls, ['pin:q-m-3:q-m-2,q-m-3']);

        // Reject on host -> automatically rolls back order and surfaces notice!
        moveCompleter.complete(false);
        await tester.pumpAndSettle();
        final rolledBackTop2 =
            tester.getTopLeft(find.byKey(const ValueKey('queue-inline-row-q-m-2'))).dy;
        final rolledBackTop3 =
            tester.getTopLeft(find.byKey(const ValueKey('queue-inline-row-q-m-3'))).dy;
        expect(rolledBackTop3, greaterThan(rolledBackTop2));
        expect(find.text('置顶未获主机确认，已自动回滚原顺序'), findsOneWidget);

        // Retry with host approval -> order commits cleanly and notice clears!
        ctrl.pendingMoveCompleter = null;
        ctrl.nextMoveResult = true;
        await tester.tap(find.byKey(const ValueKey('queue-inline-pin-q-m-3')));
        await tester.pumpAndSettle();
        expect(ctrl.state.queuedMessages.map((q) => q.id), ['q-m-1', 'q-m-3', 'q-m-2']);
        expect(find.text('置顶未获主机确认，已自动回滚原顺序'), findsNothing);
      },
    );

    testWidgets(
      '1-tap mode pill promotes queue item to steer with optimistic rollback and recalls cleanly',
      (tester) async {
        final ctrl = _OrchestrationTestController(queued: _kMultiQueueItems);
        var beforeRecallCalls = 0;

        await tester.binding.setSurfaceSize(const Size(390, 844));
        addTearDown(() => tester.binding.setSurfaceSize(null));

        await tester.pumpWidget(
          _wrapInteractiveDeck(
            ctrl,
            initialExpanded: true,
            onBeforeRecall: () => beforeRecallCalls++,
          ),
        );
        await tester.pumpAndSettle();

        // First reject promote -> rolls back cleanly
        ctrl.nextPromoteResult = false;
        await tester.tap(find.byKey(const ValueKey('queue-inline-mode-q-m-2')));
        await tester.pumpAndSettle();
        expect(ctrl.calls.last, 'promote:q-m-2');
        expect(find.text('未能切换为插话，已保持原排队顺序'), findsOneWidget);

        // Now accept promote -> switches to steer
        ctrl.nextPromoteResult = true;
        await tester.tap(find.byKey(const ValueKey('queue-inline-mode-q-m-2')));
        await tester.pumpAndSettle();
        expect(
          ctrl.state.queuedMessages.where((q) => q.id == 'q-m-2').single.mode,
          'steer',
        );

        // Recall q-m-3 to draft
        await tester.tap(find.byKey(const ValueKey('queue-inline-recall-q-m-3')));
        await tester.pumpAndSettle();
        expect(beforeRecallCalls, 1);
        expect(ctrl.calls.last, 'recall:q-m-3');
        expect(ctrl.state.queuedMessages.any((q) => q.id == 'q-m-3'), isFalse);
      },
    );

    testWidgets(
      'busy queue triggers render GrassBagActivityIndicator instead of CircularProgressIndicator and respect reduceMotion',
      (tester) async {
        debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
        try {
          for (final reduceMotion in [false, true]) {
            // 1. Collapsed slim micro-strip (_InlineModeTrigger) busy state
            final collapsedCtrl = _OrchestrationTestController(
              queued: _kSingleQueueLight,
            );
            final collapsedCompleter = Completer<bool>();
            collapsedCtrl.pendingPromoteCompleter = collapsedCompleter;

            await tester.binding.setSurfaceSize(const Size(390, 844));
            await tester.pumpWidget(
              KeyedSubtree(
                key: ValueKey('busy-collapsed-$reduceMotion'),
                child: _wrapInteractiveDeck(
                  collapsedCtrl,
                  disableAnimations: reduceMotion,
                ),
              ),
            );
            await tester.pumpAndSettle();

            await tester.tap(
              find.byKey(const ValueKey('queue-mode-pill-q-single-1')),
            );
            await tester.pump();

            final collapsedFinder = find.descendant(
              of: find.byKey(const ValueKey('queue-mode-pill-q-single-1')),
              matching: find.byType(GrassBagActivityIndicator),
            );
            expect(collapsedFinder, findsOneWidget);
            expect(find.byType(CircularProgressIndicator), findsNothing);
            expect(
              tester.widget<GrassBagActivityIndicator>(collapsedFinder).radius,
              5.5,
            );
            expect(
              tester
                  .widget<CupertinoActivityIndicator>(
                    find.descendant(
                      of: collapsedFinder,
                      matching: find.byType(CupertinoActivityIndicator),
                    ),
                  )
                  .animating,
              !reduceMotion,
            );

            collapsedCompleter.complete(false);
            await tester.pumpAndSettle();
            expect(collapsedFinder, findsNothing);

            // 2. Expanded inline list (_QueueModePill) busy state
            final expandedCtrl = _OrchestrationTestController(
              queued: _kMultiQueueItems,
            );
            final expandedCompleter = Completer<bool>();
            expandedCtrl.pendingPromoteCompleter = expandedCompleter;

            await tester.pumpWidget(
              KeyedSubtree(
                key: ValueKey('busy-expanded-$reduceMotion'),
                child: _wrapInteractiveDeck(
                  expandedCtrl,
                  initialExpanded: true,
                  disableAnimations: reduceMotion,
                ),
              ),
            );
            await tester.pumpAndSettle();

            await tester.tap(
              find.byKey(const ValueKey('queue-inline-mode-q-m-2')),
            );
            await tester.pump();

            final expandedFinder = find.descendant(
              of: find.byKey(const ValueKey('queue-inline-mode-q-m-2')),
              matching: find.byType(GrassBagActivityIndicator),
            );
            expect(expandedFinder, findsOneWidget);
            expect(find.byType(CircularProgressIndicator), findsNothing);
            expect(
              tester.widget<GrassBagActivityIndicator>(expandedFinder).radius,
              5.5,
            );
            expect(
              tester
                  .widget<CupertinoActivityIndicator>(
                    find.descendant(
                      of: expandedFinder,
                      matching: find.byType(CupertinoActivityIndicator),
                    ),
                  )
                  .animating,
              !reduceMotion,
            );

            expandedCompleter.complete(false);
            await tester.pumpAndSettle();
            expect(expandedFinder, findsNothing);
            expect(tester.takeException(), isNull);
          }
        } finally {
          debugDefaultTargetPlatformOverride = null;
          await tester.binding.setSurfaceSize(null);
        }
      },
    );

    testWidgets(
      '320pt narrow screen with 1.5x textScale renders expanded orchestration with zero overflow',
      (tester) async {
        final ctrl = _OrchestrationTestController(queued: _kMultiQueueItems);
        await tester.binding.setSurfaceSize(const Size(320, 760));
        tester.platformDispatcher.textScaleFactorTestValue = 1.5;
        addTearDown(() {
          tester.binding.setSurfaceSize(null);
          tester.platformDispatcher.clearTextScaleFactorTestValue();
        });

        await tester.pumpWidget(
          _wrapInteractiveDeck(ctrl, initialExpanded: true),
        );
        await tester.pumpAndSettle();
        expect(find.byKey(const ValueKey('queue-inline-list')), findsOneWidget);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'iOS/macOS slim collapsed micro-strip supports vertical swipe & tap browsing (1/3 -> 2/3 -> 3/3), safe delete clamp, single-item purity, and upward pin icon',
      (tester) async {
        debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
        try {
          final ctrl = _OrchestrationTestController(queued: _kMultiQueueItems);
          await tester.binding.setSurfaceSize(const Size(390, 844));
          addTearDown(() => tester.binding.setSurfaceSize(null));

          await tester.pumpWidget(_wrapInteractiveDeck(ctrl));
          await tester.pumpAndSettle();

          final deckRect =
              tester.getRect(find.byKey(const ValueKey('composer-queue-deck')));
          expect(deckRect.height, lessThanOrEqualTo(44.0));
          expect(find.text('插话'), findsOneWidget);
          expect(find.text('1/3'), findsOneWidget);
          expect(
            tester.widget<Text>(find.byKey(const ValueKey('queue-preview-selected'))).data,
            _kMultiQueueItems[0].cleanDisplayText,
          );

          // 1. Tap tick rail -> steps cleanly to 2/3 (queue item, mode switches to 本轮后)
          await tester.tap(find.byKey(const ValueKey('queue-preview-cycle')));
          await tester.pumpAndSettle();
          expect(find.text('2/3'), findsOneWidget);
          expect(find.text('本轮后'), findsOneWidget);
          expect(
            tester.widget<Text>(find.byKey(const ValueKey('queue-preview-selected'))).data,
            _kMultiQueueItems[1].cleanDisplayText,
          );

          // 2. Vertical drag up -> steps to 3/3
          await tester.drag(
            find.byKey(const ValueKey('queue-preview-vertical')),
            const Offset(0, -30),
          );
          await tester.pumpAndSettle();
          expect(find.text('3/3'), findsOneWidget);
          expect(
            tester.widget<Text>(find.byKey(const ValueKey('queue-preview-selected'))).data,
            _kMultiQueueItems[2].cleanDisplayText,
          );

          // 3. Vertical drag up again -> wraps cleanly to 1/3
          await tester.drag(
            find.byKey(const ValueKey('queue-preview-vertical')),
            const Offset(0, -30),
          );
          await tester.pumpAndSettle();
          expect(find.text('1/3'), findsOneWidget);

          // 4. Vertical drag down -> wraps cleanly to 3/3, then recall 3/3 -> safely clamps to 2/2!
          await tester.drag(
            find.byKey(const ValueKey('queue-preview-vertical')),
            const Offset(0, 30),
          );
          await tester.pumpAndSettle();
          expect(find.text('3/3'), findsOneWidget);
          await tester.tap(find.byKey(const ValueKey('queue-recall-selected')));
          await tester.pumpAndSettle();
          expect(ctrl.calls.last, 'recall:q-m-3');
          expect(find.text('2/2'), findsOneWidget);
          expect(
            tester.widget<Text>(find.byKey(const ValueKey('queue-preview-selected'))).data,
            _kMultiQueueItems[1].cleanDisplayText,
          );

          // 5. Recall remaining 2nd item -> down to single item (no 1/1 or vertical cycle)
          await tester.tap(find.byKey(const ValueKey('queue-recall-selected')));
          await tester.pumpAndSettle();
          expect(find.text('1/1'), findsNothing);
          expect(find.byKey(const ValueKey('queue-preview-cycle')), findsNothing);
          expect(find.byKey(const ValueKey('queue-preview-vertical')), findsNothing);
          expect(find.byKey(const ValueKey('queue-recall-next')), findsOneWidget);

          // 6. Restore 3 items and expand -> unambiguous upward arrow pin icon
          ctrl.state = ctrl.state.copyWith(queuedMessages: _kMultiQueueItems);
          await tester.pumpAndSettle();
          await tester.tap(
            find.byKey(const ValueKey('queue-inline-expand-toggle')),
          );
          await tester.pumpAndSettle();
          final pinBtn = find.byKey(const ValueKey('queue-inline-pin-q-m-3'));
          expect(pinBtn, findsOneWidget);
          expect(
            find.descendant(
              of: pinBtn,
              matching: find.byIcon(CupertinoIcons.arrow_up),
            ),
            findsOneWidget,
          );
          expect(tester.takeException(), isNull);
        } finally {
          debugDefaultTargetPlatformOverride = null;
        }
      },
    );
  });

  group('R4-F1 2x True-Font Liquid Glass Visual Golden Scenes', () {
    testWidgets('renders Light 390pt, Dark 390pt, and Desktop Dark scenes cleanly', (tester) async {
      final captureDir =
          Platform.environment['GRASSBAG_CAPTURE_QUEUE_PREVIEW_DIR'] ?? '';

      try {
        // 1. 390pt Light: single collapsed queue + multi collapsed + multi expanded
        final lightKey = GlobalKey();
        await _pumpComparisonShowcase(
          tester,
          brightness: Brightness.light,
          logicalSize: const Size(390, 844),
          boundaryKey: lightKey,
          platform: TargetPlatform.iOS,
          buildStages: (t) => [
            _ShowcaseStage(
              label: '单条收起态 · 极简排队微条',
              items: _kSingleQueueLight,
              dotColor: t.primary,
            ),
            _ShowcaseStage(
              label: '多条收起态 · 上下切换查看（1/3 插话 → 2/3 本轮后）',
              items: _kMultiQueueItems,
              dotColor: t.warn,
              previewIndices: const [0, 1],
            ),
            _ShowcaseStage(
              label: '多条展开编排态 · 插话优先与队列重排',
              items: _kMultiQueueItems,
              dotColor: t.warn,
              initialExpanded: true,
            ),
          ],
        );
        expect(tester.takeException(), isNull);
        expect(find.byKey(const ValueKey('queue-inline-list')), findsOneWidget);
        if (captureDir.isNotEmpty) {
          await _captureBoundaryPng(tester, lightKey, '$captureDir/light_390.png');
        }

        // 2. 390pt Dark: single collapsed steer + multi collapsed (1/3 & 2/3) + multi expanded
        final darkKey = GlobalKey();
        await _pumpComparisonShowcase(
          tester,
          brightness: Brightness.dark,
          logicalSize: const Size(390, 844),
          boundaryKey: darkKey,
          platform: TargetPlatform.iOS,
          buildStages: (t) => [
            _ShowcaseStage(
              label: '单条收起态 · 插话高亮',
              items: _kSingleSteerDark,
              dotColor: t.warn,
            ),
            _ShowcaseStage(
              label: '多条收起态 · 上下切换查看（1/3 插话 → 2/3 本轮后）',
              items: _kMultiQueueItems,
              dotColor: t.primary,
              previewIndices: const [0, 1],
            ),
            _ShowcaseStage(
              label: '多条展开编排态 · 插话优先与队列重排',
              items: _kMultiQueueItems,
              dotColor: t.warn,
              initialExpanded: true,
            ),
          ],
        );
        expect(tester.takeException(), isNull);
        expect(find.byKey(const ValueKey('queue-inline-list')), findsOneWidget);
        if (captureDir.isNotEmpty) {
          await _captureBoundaryPng(tester, darkKey, '$captureDir/dark_390.png');
        }

        // 3. Desktop Dark: multi collapsed (1/3 & 2/3) + full expanded + degraded read-only
        final desktopKey = GlobalKey();
        await _pumpComparisonShowcase(
          tester,
          brightness: Brightness.dark,
          logicalSize: const Size(680, 800),
          boundaryKey: desktopKey,
          platform: TargetPlatform.macOS,
          buildStages: (t) => [
            _ShowcaseStage(
              label: '完整能力内核（turnQueueSteer = true）· 多条收起上下切换（1/3 → 2/3）',
              items: _kMultiQueueItems,
              dotColor: t.primary,
              previewIndices: const [0, 1],
            ),
            _ShowcaseStage(
              label: '完整能力内核（turnQueueSteer = true）· 展开编排态',
              items: _kMultiQueueItems,
              dotColor: t.warn,
              initialExpanded: true,
            ),
            _ShowcaseStage(
              label: '非支持内核（turnQueueSteer = false）· 只读可切换降级微条',
              items: _kMultiQueueItems,
              dotColor: t.text3,
              initialExpanded: true,
              degradedKernel: true,
            ),
          ],
        );
        expect(tester.takeException(), isNull);
        expect(find.byKey(const ValueKey('queue-readonly-degraded')), findsOneWidget);
        if (captureDir.isNotEmpty) {
          await _captureBoundaryPng(
            tester,
            desktopKey,
            '$captureDir/desktop_dark.png',
          );
        }

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(seconds: 2));
      } finally {
        debugDefaultTargetPlatformOverride = null;
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      }
    });
  });
}
