import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/data/grassbag_storage.dart';
import 'package:grassbag/state/app_state.dart';
import 'package:grassbag/theme/grassbag_glass.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui/common/feature_state_widgets.dart';
import 'package:grassbag/ui/common/grassbag_sheets.dart';
import 'package:grassbag/ui/features/subagent_topology_tree.dart';
import 'package:grassbag/ui/features/subagents_page.dart';
import 'package:liquid_glass_widgets/liquid_glass_widgets.dart';
import 'package:shared_preferences/shared_preferences.dart';

bool _fontsLoaded = false;

String? _findCupertinoIconsFontPath() {
  final home = Platform.environment['HOME'] ?? '';
  final direct =
      '$home/.pub-cache/hosted/pub.dev/cupertino_icons-1.0.9/assets/CupertinoIcons.ttf';
  if (File(direct).existsSync()) return direct;
  final pubCacheDir = Directory('$home/.pub-cache/hosted/pub.dev');
  if (pubCacheDir.existsSync()) {
    for (final entry in pubCacheDir.listSync()) {
      if (entry is Directory && entry.path.contains('cupertino_icons-')) {
        final candidate = '${entry.path}/assets/CupertinoIcons.ttf';
        if (File(candidate).existsSync()) return candidate;
      }
    }
  }
  return null;
}

Future<void> _loadRealFontsForScreenshots() async {
  if (_fontsLoaded) return;
  _fontsLoaded = true;
  Future<void> tryLoad(String family, List<String> paths) async {
    final loader = FontLoader(family);
    var added = false;
    for (final p in paths) {
      final f = File(p);
      if (f.existsSync()) {
        final bytes = await f.readAsBytes();
        loader.addFont(Future.value(ByteData.sublistView(bytes)));
        added = true;
      }
    }
    if (added) await loader.load();
  }

  await tryLoad('SFPro', ['/System/Library/Fonts/SFNS.ttf']);
  await tryLoad('HiraginoSansGB', [
    '/System/Library/Fonts/Hiragino Sans GB.ttc',
    '/System/Library/Fonts/STHeiti Medium.ttc',
  ]);
  await tryLoad('ArialUnicode', [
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
  await tryLoad('Roboto', [
    '/System/Library/Fonts/Hiragino Sans GB.ttc',
    '/System/Library/Fonts/STHeiti Medium.ttc',
  ]);
  final cupertinoPath = _findCupertinoIconsFontPath();
  if (cupertinoPath != null) {
    await tryLoad('packages/cupertino_icons/CupertinoIcons', [cupertinoPath]);
  }
}

Future<void> _maybeSaveScreenshot(
  WidgetTester tester,
  GlobalKey boundaryKey,
  String filename,
) async {
  final dir = Platform.environment['GB_SCREENSHOT_DIR'];
  if (dir == null || dir.trim().isEmpty) return;
  await tester.runAsync(() async {
    final boundary =
        boundaryKey.currentContext?.findRenderObject() as RenderRepaintBoundary?;
    if (boundary == null) return;
    final img = await boundary.toImage(pixelRatio: 2.0);
    final data = await img.toByteData(format: ui.ImageByteFormat.png);
    img.dispose();
    if (data == null) return;
    final outDir = Directory(dir);
    if (!outDir.existsSync()) outDir.createSync(recursive: true);
    final file = File('${outDir.path}/$filename');
    await file.writeAsBytes(data.buffer.asUint8List());
  });
}

/// Delegating [AgentKernelPort] allowing tests to override [capabilities] and
/// [descriptor] without touching any production files.
class _TestCapabilityKernel implements AgentKernelPort {
  _TestCapabilityKernel(
    this._delegate, {
    KernelCapabilities? capabilities,
    KernelRuntimeDescriptor? descriptor,
  })  : _capabilities = capabilities ?? _delegate.capabilities,
        _descriptor = descriptor ?? _delegate.descriptor;

  final AgentKernelPort _delegate;
  final KernelCapabilities _capabilities;
  final KernelRuntimeDescriptor _descriptor;

  @override
  KernelRuntimeDescriptor get descriptor => _descriptor;

  @override
  KernelCapabilities get capabilities => _capabilities;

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

class _SilentSubagentsController extends GrassBagController {
  _SilentSubagentsController({this.refreshGate});

  final Completer<void>? refreshGate;

  @override
  Future<void> refreshSubagentsOnly({bool silent = false}) async {
    final gate = refreshGate;
    if (gate != null && !gate.isCompleted) {
      await gate.future;
    }
  }
}

void _configureViewport(
  WidgetTester tester,
  Size size, {
  FakeViewPadding padding = const FakeViewPadding(top: 44, bottom: 34),
}) {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1.0;
  tester.view.viewPadding = padding;
  tester.view.padding = padding;
  addTearDown(tester.view.reset);
}

List<SubagentItem> _sampleTopologyItems() => const [
      SubagentItem(
        id: 'sub-arch',
        name: '架构与协议分析员',
        role: 'Architecture Researcher',
        status: 'running',
        taskSummary: '核查 AgentKernelPort.capabilities.subagentStreams 门控链路与降级边界',
        model: 'DeepSeek R1',
        durationLabel: '14.2s',
        worktreeBranch: 'wt/kernel-gate',
        outputPreview: '''[scan] 检索 app/lib/kernel/agent_kernel_port.dart ...
[check] KernelCapabilities.subagentStreams 已就绪，无私有协议泄漏
[think] 正在生成父子关系树环路保护与 390pt 缩进上限方案…''',
      ),
      SubagentItem(
        id: 'sub-ui',
        name: '液态玻璃组件工匠',
        role: 'UI Engineer',
        status: 'running',
        taskSummary: '实现 1px 圆角分支连线、单卡片 3 行等宽实时尾窗与紧凑操作行',
        model: 'Claude Sonnet 4',
        durationLabel: '9.6s',
        worktreeBranch: 'wt/topology-ui',
        outputPreview: '''[edit] subagent_topology_tree.dart: 新增 _TopologyBranchPainter 圆角拐角
[perf] SubagentLiveTailWell 启用 120ms 节流合并与尾部 4KB 截断
[verify] 核验浅深色单层透明磨砂，零玻璃叠玻璃与零顶反光弧''',
      ),
      SubagentItem(
        id: 'sub-verify',
        name: '回归与降级验证员',
        role: 'Verification Runner',
        status: 'waiting',
        taskSummary: '等待组件合流后执行环路保护、深层封顶与只读降级全套单测',
        model: 'DeepSeek V4',
        durationLabel: '2.4s',
        worktreeBranch: 'wt/topology-test',
        outputPreview: '等待 sub-ui 完成最后一次编译后启动 flutter test 与 invariants 校验…',
      ),
      SubagentItem(
        id: 'sub-docs',
        name: '历史基线审计员',
        role: 'Baseline Auditor',
        status: 'completed',
        taskSummary: '比对 PR #42 U4 v4 居中原生加载态与 70dp 无框空态保持完全兼容',
        model: 'DeepSeek Chat',
        durationLabel: '4.1s',
        outputPreview: '''[diff] 对比 ui_polish_features_golden_test.dart 全部断言
[ok] CupertinoActivityIndicator 居中加载态与 70dp 无框空态 100% 保留''',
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
      'sub-docs': SessionBranchNode(
        sessionId: 'sub-docs',
        rootSessionId: 'sess-main',
        parentSessionId: 'sess-main',
      ),
    };

_SilentSubagentsController _makeController({
  required List<SubagentItem> subagents,
  Map<String, SessionBranchNode> branches = const {},
  bool supportsStreams = true,
  String? customKernelName,
  Completer<void>? refreshGate,
}) {
  final ctrl = _SilentSubagentsController(refreshGate: refreshGate);
  final baseKernel = ctrl.state.kernel;
  final nextKernel = _TestCapabilityKernel(
    baseKernel,
    capabilities: baseKernel.capabilities.copyWith(subagentStreams: supportsStreams),
    descriptor: customKernelName == null
        ? baseKernel.descriptor
        : KernelRuntimeDescriptor(
            kernelId: 'custom-runtime',
            displayName: '$customKernelName Runtime',
            shortName: customKernelName,
            configPathHint: '~/.novacore/config.yaml',
            installGuide: 'novacore init',
          ),
  );
  final activeHost = ctrl.state.activeHost.copyWith(
    online: true,
    bridged: true,
    directMode: true,
  );
  final updatedHosts = [
    for (final h in ctrl.state.hosts) h.id == activeHost.id ? activeHost : h,
  ];
  // ignore: invalid_use_of_protected_member, invalid_use_of_visible_for_testing_member
  ctrl.state = ctrl.state.copyWith(
    glassTier: GrassBagGlassTier.frosted,
    connectionPhase: ConnectionPhase.connected,
    hosts: updatedHosts,
    activeSessionId: 'sess-main',
    parentSessionTitle: 'R4-F3 协作拓扑重构',
    modelName: 'DeepSeek R1',
    subagents: subagents,
    sessionBranches: branches,
    kernel: nextKernel,
  );
  return ctrl;
}

ThemeData _buildTestTheme(Brightness brightness, {required bool captureRealFonts}) {
  final baseTheme =
      GrassBagTokens.resolve(GrassBagAccent.teal, brightness).toMaterialTheme();
  if (!captureRealFonts) return baseTheme;
  return baseTheme.copyWith(
    textTheme: baseTheme.textTheme.apply(
      fontFamily: 'SFPro',
      fontFamilyFallback: const ['HiraginoSansGB', 'ArialUnicode'],
    ),
    primaryTextTheme: baseTheme.primaryTextTheme.apply(
      fontFamily: 'SFPro',
      fontFamilyFallback: const ['HiraginoSansGB', 'ArialUnicode'],
    ),
  );
}

Widget _wrapSinglePage(
  Widget home, {
  required ProviderContainer container,
  required Brightness brightness,
  bool disableAnimations = false,
  GlobalKey? boundaryKey,
}) {
  final captureRealFonts =
      (Platform.environment['GB_SCREENSHOT_DIR'] ?? '').isNotEmpty;
  final app = MaterialApp(
    debugShowCheckedModeBanner: false,
    theme: _buildTestTheme(brightness, captureRealFonts: captureRealFonts),
    builder: (context, child) {
      Widget body = GlassAccessibilityScope(
        child: GrassBagGlobalToastHost(child: child ?? const SizedBox.shrink()),
      );
      if (captureRealFonts) {
        body = DefaultTextStyle.merge(
          style: const TextStyle(
            fontFamily: 'SFPro',
            fontFamilyFallback: ['HiraginoSansGB', 'ArialUnicode'],
          ),
          child: body,
        );
      }
      if (disableAnimations) {
        body = MediaQuery(
          data: MediaQuery.of(context).copyWith(disableAnimations: true),
          child: body,
        );
      }
      return body;
    },
    home: home,
  );
  return UncontrolledProviderScope(
    container: container,
    child: boundaryKey != null
        ? RepaintBoundary(key: boundaryKey, child: app)
        : app,
  );
}

/// Faithful pre-R4-F3 flat list snapshot rendered in the LEFT panel of
/// `BEFORE | AFTER` comparison screenshots.
class _LegacyFlatSubagentsBeforePage extends StatelessWidget {
  const _LegacyFlatSubagentsBeforePage({required this.items});

  final List<SubagentItem> items;

  @override
  Widget build(BuildContext context) {
    final runningCount =
        items.where((s) => s.status.toLowerCase() == 'running').length;
    return GrassBagGlassPage(
      child: Scaffold(
        backgroundColor: Colors.transparent,
        body: Stack(
          children: [
            Positioned.fill(
              child: CustomScrollView(
                slivers: [
                  SliverPadding(
                    padding: const EdgeInsets.fromLTRB(16, 108, 16, 28),
                    sliver: SliverList.builder(
                      itemCount: items.length,
                      itemBuilder: (_, idx) {
                        final sub = items[idx];
                        final st = sub.status.toLowerCase();
                        return Padding(
                          padding: const EdgeInsets.only(bottom: 12),
                          child: SubagentLineageCard(
                            item: sub,
                            onPrompt: (st == 'running' || st == 'waiting') ? () {} : null,
                            onInterrupt: st == 'running' ? () {} : null,
                            onInspect: () {},
                          ),
                        );
                      },
                    ),
                  ),
                ],
              ),
            ),
            Positioned(
              top: 0,
              left: 0,
              right: 0,
              child: GrassBagUnifiedHeader(
                title: '协作子代理',
                subtitle: runningCount > 0
                    ? '$runningCount 个运行中'
                    : '${items.length} 条协作任务',
                tier: GrassBagGlassTier.frosted,
                onBack: () {},
                trailing: GrassBagGlassCircleButton(
                  icon: CupertinoIcons.refresh,
                  tooltip: '刷新子代理状态',
                  tier: GrassBagGlassTier.frosted,
                  useOwnLayer: false,
                  onTap: () {},
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Executive side-by-side comparison board matching approved GrassBag R4/R5 visual reviews.
class _ComparisonBoard extends StatelessWidget {
  const _ComparisonBoard({
    required this.boundaryKey,
    required this.brightness,
    required this.title,
    required this.subtitle,
    required this.leftLabel,
    required this.rightLabel,
    required this.paneSize,
    required this.leftPane,
    required this.rightPane,
    this.leftIsPositive = false,
    this.rightIsPositive = true,
  });

  final GlobalKey boundaryKey;
  final Brightness brightness;
  final String title;
  final String subtitle;
  final String leftLabel;
  final String rightLabel;
  final Size paneSize;
  final Widget leftPane;
  final Widget rightPane;
  final bool leftIsPositive;
  final bool rightIsPositive;

  @override
  Widget build(BuildContext context) {
    final isDark = brightness == Brightness.dark;
    final canvasBg = isDark ? const Color(0xFF0E131C) : const Color(0xFFF3F6FA);
    final titleColor = isDark ? const Color(0xFFF3F6FC) : const Color(0xFF142030);
    final subtitleColor = isDark ? const Color(0xFF9AA8BC) : const Color(0xFF56667A);
    final frameBorder = isDark
        ? Colors.white.withValues(alpha: 0.14)
        : const Color(0x26122436);

    Widget buildHeaderPill(String text, {required bool positive}) {
      final accent = positive
          ? (isDark ? const Color(0xFF56B0EE) : const Color(0xFF1F5F87))
          : (isDark ? const Color(0xFFE07A7A) : const Color(0xFFB44242));
      return Container(
        width: paneSize.width,
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6.5),
        decoration: BoxDecoration(
          color: accent.withValues(alpha: isDark ? 0.16 : 0.10),
          borderRadius: BorderRadius.circular(10),
          border: Border.all(
            color: accent.withValues(alpha: isDark ? 0.42 : 0.30),
            width: 0.75,
          ),
        ),
        alignment: Alignment.center,
        child: Text(
          text,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(
            fontSize: 11.5,
            fontWeight: FontWeight.w600,
            letterSpacing: 0.1,
            color: accent,
          ),
        ),
      );
    }

    Widget wrapPane(Widget pane) {
      return Container(
        width: paneSize.width,
        height: paneSize.height,
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(24),
          border: Border.all(color: frameBorder, width: 1.0),
        ),
        child: ClipRRect(
          borderRadius: BorderRadius.circular(23),
          child: MediaQuery(
            data: MediaQueryData(
              size: paneSize,
              devicePixelRatio: 2.0,
              padding: const EdgeInsets.only(top: 32, bottom: 20),
              viewPadding: const EdgeInsets.only(top: 32, bottom: 20),
              disableAnimations: true,
            ),
            child: pane,
          ),
        ),
      );
    }

    return RepaintBoundary(
      key: boundaryKey,
      child: MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: _buildTestTheme(brightness, captureRealFonts: true),
        builder: (ctx, child) => DefaultTextStyle.merge(
          style: const TextStyle(
            fontFamily: 'SFPro',
            fontFamilyFallback: ['HiraginoSansGB', 'ArialUnicode'],
          ),
          child: child ?? const SizedBox.shrink(),
        ),
        home: Scaffold(
          backgroundColor: canvasBg,
          body: Padding(
            padding: const EdgeInsets.fromLTRB(22, 20, 22, 20),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  title,
                  style: TextStyle(
                    fontSize: 19,
                    fontWeight: FontWeight.w700,
                    letterSpacing: -0.35,
                    color: titleColor,
                  ),
                ),
                const SizedBox(height: 4),
                Text(
                  subtitle,
                  style: TextStyle(
                    fontSize: 12,
                    color: subtitleColor,
                  ),
                ),
                const SizedBox(height: 14),
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Column(
                      children: [
                        buildHeaderPill(leftLabel, positive: leftIsPositive),
                        const SizedBox(height: 10),
                        wrapPane(leftPane),
                      ],
                    ),
                    const SizedBox(width: 20),
                    Column(
                      children: [
                        buildHeaderPill(rightLabel, positive: rightIsPositive),
                        const SizedBox(height: 10),
                        wrapPane(rightPane),
                      ],
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

Future<void> _drainAndDispose(
  WidgetTester tester,
  List<ProviderContainer> containers,
) async {
  await tester.pumpWidget(const SizedBox.shrink());
  for (final c in containers) {
    c.dispose();
  }
  await tester.pump(const Duration(seconds: 1));
}

void main() {
  setUpAll(() {
    TestWidgetsFlutterBinding.ensureInitialized();
    GrassBagController.disableAutoAppUpdateCheck = true;
  });

  setUp(() async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    GrassBagStorage.instance.resetCacheForTest();
    if ((Platform.environment['GB_SCREENSHOT_DIR'] ?? '').isNotEmpty) {
      await _loadRealFontsForScreenshots();
    }
  });

  group('Subagent topology forest builder & tail extraction', () {
    test('builds parent->child hierarchy from explicit map, sessionBranches, and prefix ids', () {
      const items = [
        SubagentItem(
          id: 'root-a',
          name: '主控规划',
          role: 'Planner',
          status: 'running',
          taskSummary: '规划阶段',
          model: 'DeepSeek R1',
          durationLabel: '3s',
        ),
        SubagentItem(
          id: 'child-branch',
          name: '分支实现',
          role: 'Builder',
          status: 'running',
          taskSummary: '通过 sessionBranches 关联',
          model: 'DeepSeek V4',
          durationLabel: '2s',
        ),
        SubagentItem(
          id: 'child-branch/leaf-1',
          name: '前缀叶子',
          role: 'Verifier',
          status: 'completed',
          taskSummary: '通过路径前缀自动归属',
          model: 'DeepSeek Chat',
          durationLabel: '1s',
        ),
        SubagentItem(
          id: 'child-explicit',
          name: '显式子代理',
          role: 'Reviewer',
          status: 'waiting',
          taskSummary: '通过显式 parentId 覆盖',
          model: 'DeepSeek Chat',
          durationLabel: '0.5s',
        ),
      ];

      final forest = buildSubagentTopologyForest(
        items,
        parentIdBySubagentId: const {'child-explicit': 'root-a'},
        sessionBranches: const {
          'child-branch': SessionBranchNode(
            sessionId: 'child-branch',
            rootSessionId: 'main-sess',
            parentSessionId: 'root-a',
          ),
        },
        rootSessionId: 'main-sess',
      );

      expect(forest.rootCount, 1);
      expect(forest.cyclesBroken, 0);
      expect(forest.orphansPromoted, 0);
      expect(
        forest.nodes.map((n) => (n.item.id, n.depth, n.parentId)).toList(),
        const [
          ('root-a', 0, null),
          ('child-branch', 1, 'root-a'),
          ('child-branch/leaf-1', 2, 'child-branch'),
          ('child-explicit', 1, 'root-a'),
        ],
      );
      expect(forest.nodes[0].childCount, 2);
      expect(forest.nodes[1].isLastSibling, isFalse);
      expect(forest.nodes[2].ancestorHasNextSibling, const [false, true]);
      expect(forest.nodes[3].isLastSibling, isTrue);
    });

    test('breaks self-loops and multi-node cycles deterministically without dropping nodes', () {
      const items = [
        SubagentItem(
          id: 'self-loop',
          name: '自循环节点',
          role: 'Agent',
          status: 'running',
          taskSummary: '',
          model: 'M',
          durationLabel: '',
        ),
        SubagentItem(
          id: 'cyc-a',
          name: '环 A',
          role: 'Agent',
          status: 'running',
          taskSummary: '',
          model: 'M',
          durationLabel: '',
        ),
        SubagentItem(
          id: 'cyc-b',
          name: '环 B',
          role: 'Agent',
          status: 'waiting',
          taskSummary: '',
          model: 'M',
          durationLabel: '',
        ),
        SubagentItem(
          id: 'cyc-c',
          name: '环 C',
          role: 'Agent',
          status: 'completed',
          taskSummary: '',
          model: 'M',
          durationLabel: '',
        ),
      ];

      final forest = buildSubagentTopologyForest(
        items,
        parentIdBySubagentId: const {
          'self-loop': 'self-loop',
          'cyc-a': 'cyc-c',
          'cyc-b': 'cyc-a',
          'cyc-c': 'cyc-b',
        },
      );

      expect(forest.nodes.length, 4);
      expect(forest.cyclesBroken, 2);
      expect(
        forest.nodes.map((n) => n.item.id).toList(),
        const ['self-loop', 'cyc-a', 'cyc-b', 'cyc-c'],
      );
      expect(forest.nodes[0].brokeCycle, isTrue);
      expect(forest.nodes[1].brokeCycle, isTrue);
      expect(forest.nodes[1].depth, 0);
      expect(forest.nodes[2].depth, 1);
      expect(forest.nodes[3].depth, 2);
    });

    test('caps deep nesting at maxDepth and promotes orphans cleanly to root level', () {
      final items = [
        for (var i = 0; i < 7; i++)
          SubagentItem(
            id: 'node-$i',
            name: '层级 $i',
            role: 'Worker',
            status: 'running',
            taskSummary: '',
            model: 'M',
            durationLabel: '',
          ),
        const SubagentItem(
          id: 'orphan-1',
          name: '孤立子代理',
          role: 'Worker',
          status: 'completed',
          taskSummary: '',
          model: 'M',
          durationLabel: '',
        ),
      ];
      final parents = <String, String?>{
        for (var i = 1; i < 7; i++) 'node-$i': 'node-${i - 1}',
        'orphan-1': 'non-existent-parent',
      };

      final forest = buildSubagentTopologyForest(
        items,
        parentIdBySubagentId: parents,
        maxDepth: 3,
      );

      expect(forest.nodes.length, 8);
      expect(forest.maxLogicalDepth, 6);
      expect(forest.orphansPromoted, 1);
      for (final node in forest.nodes) {
        expect(node.depth, lessThanOrEqualTo(3));
      }
      expect(forest.nodes[5].logicalDepth, 5);
      expect(forest.nodes[5].depth, 3);
      expect(forest.nodes[5].wasDepthClamped, isTrue);
      final orphan = forest.nodes.last;
      expect(orphan.item.id, 'orphan-1');
      expect(orphan.depth, 0);
      expect(orphan.isOrphan, isTrue);
    });

    test('extractSubagentTailLines strips ANSI, skips blanks, keeps last 3 bounded lines', () {
      final hugePrefix = List.filled(6000, 'x').join();
      final raw = '$hugePrefix\n'
          'line-old-1\n\n'
          '\x1B[32m[tool]\x1B[0m read_file subagents_page.dart\r\n'
          '   \n'
          '[think] verifying cycle protection and depth bounds\n'
          '[run] ${'a' * 160}\n\n';

      final tail = extractSubagentTailLines(raw, maxLines: 3, maxCharsPerLine: 40);
      expect(tail.length, 3);
      expect(tail[0], '[tool] read_file subagents_page.dart');
      expect(tail[1], '[think] verifying cycle protection and …');
      expect(tail[2].length, 40);
      expect(tail[2].endsWith('…'), isTrue);
    });
  });

  group('SubagentsPage topology, capability gating & regression guards', () {
    testWidgets(
      'renders telemetry bar, topology tree, expandable 3-line live tail, and mode switch with zero nested glass',
      (tester) async {
        _configureViewport(tester, const Size(390, 844));
        final ctrl = _makeController(
          subagents: _sampleTopologyItems(),
          branches: _sampleBranches(),
          supportsStreams: true,
        );
        final container = ProviderContainer(
          overrides: [appProvider.overrideWith((_) => ctrl)],
        );

        await tester.pumpWidget(
          _wrapSinglePage(
            const SubagentsPage(),
            container: container,
            brightness: Brightness.dark,
            disableAnimations: true,
          ),
        );
        await tester.pumpAndSettle();

        expect(find.byKey(const ValueKey('subagent-telemetry-bar')), findsOneWidget);
        expect(find.byKey(const ValueKey('subagent-topology-tree')), findsOneWidget);
        expect(find.byKey(const ValueKey('subagent-root-anchor')), findsOneWidget);
        expect(find.byKey(const ValueKey('subagent-degraded-notice')), findsNothing);

        // Verify counts: 2 running, 1 waiting, 1 completed.
        expect(find.text('运行中'), findsWidgets);
        expect(find.text('等待'), findsOneWidget);
        expect(find.text('已完成'), findsWidgets);

        // Running subagent tail expands by default and displays monospaced tail lines.
        expect(find.byKey(const ValueKey('subagent-tail-well-sub-arch')), findsOneWidget);
        expect(
          find.textContaining('KernelCapabilities.subagentStreams'),
          findsOneWidget,
        );

        // Toggle tail collapse & re-expand cleanly in place.
        await tester.tap(find.byKey(const ValueKey('subagent-tail-toggle-sub-arch')));
        await tester.pumpAndSettle();
        expect(find.text('实时尾窗'), findsWidgets);

        // Compact actions exist for running subagent.
        expect(find.byKey(const ValueKey('subagent-prompt-action-sub-arch')), findsOneWidget);
        expect(find.byKey(const ValueKey('subagent-interrupt-action-sub-arch')), findsOneWidget);
        expect(find.byKey(const ValueKey('subagent-inspect-action-sub-arch')), findsOneWidget);

        // Enforce single-layer iOS 27 translucent glass inside topology tree:
        // ZERO nested GrassBagFresnelGlassSurface, ZERO elevated/top-sheen glare.
        final treeFinder = find.byKey(const ValueKey('subagent-topology-tree'));
        final glassSurfaces = tester
            .widgetList<GrassBagFresnelGlassSurface>(
              find.descendant(
                of: treeFinder,
                matching: find.byType(GrassBagFresnelGlassSurface),
              ),
            )
            .toList();
        expect(glassSurfaces.length, 5); // 1 root anchor + 4 subagent cards
        for (final surface in glassSurfaces) {
          expect(surface.elevated, isFalse);
          expect(surface.paintTopSheen, isFalse);
        }

        // Switch to flat list mode and back to topology mode.
        await tester.tap(find.byKey(const ValueKey('subagents-view-mode-list')));
        await tester.pumpAndSettle();
        expect(find.byKey(const ValueKey('subagent-topology-tree')), findsNothing);
        expect(find.byType(SubagentLineageCard), findsAtLeastNWidgets(2));

        await tester.tap(find.byKey(const ValueKey('subagents-view-mode-topology')));
        await tester.pumpAndSettle();
        expect(find.byKey(const ValueKey('subagent-topology-tree')), findsOneWidget);

        await _drainAndDispose(tester, [container]);
      },
    );

    testWidgets(
      'degrades cleanly to static read-only hierarchy when subagentStreams == false with zero hardcoded DSH copy',
      (tester) async {
        _configureViewport(tester, const Size(390, 844));
        final ctrl = _makeController(
          subagents: _sampleTopologyItems(),
          branches: _sampleBranches(),
          supportsStreams: false,
          customKernelName: 'NovaCore',
        );
        final container = ProviderContainer(
          overrides: [appProvider.overrideWith((_) => ctrl)],
        );

        await tester.pumpWidget(
          _wrapSinglePage(
            const SubagentsPage(),
            container: container,
            brightness: Brightness.dark,
            disableAnimations: true,
          ),
        );
        await tester.pumpAndSettle();

        expect(find.byKey(const ValueKey('subagent-topology-tree')), findsOneWidget);
        expect(find.byKey(const ValueKey('subagent-degraded-notice')), findsOneWidget);
        expect(find.textContaining('NovaCore'), findsOneWidget);
        expect(find.textContaining('DSH'), findsNothing);

        // Live tail wells, tail toggles, prompt and interrupt controls must be hidden.
        expect(find.byType(SubagentLiveTailWell), findsNothing);
        expect(find.byKey(const ValueKey('subagent-tail-toggle-sub-arch')), findsNothing);
        expect(find.byKey(const ValueKey('subagent-prompt-action-sub-arch')), findsNothing);
        expect(find.byKey(const ValueKey('subagent-interrupt-action-sub-arch')), findsNothing);

        // Read-only inspect action remains available.
        expect(find.byKey(const ValueKey('subagent-inspect-action-sub-arch')), findsOneWidget);

        await _drainAndDispose(tester, [container]);
      },
    );

    testWidgets(
      'preserves PR #42 U4 v4 native CupertinoActivityIndicator loading state and 70dp frameless empty state',
      (tester) async {
        _configureViewport(tester, const Size(390, 844));
        final gate = Completer<void>();
        final ctrl = _makeController(
          subagents: const [],
          supportsStreams: true,
          refreshGate: gate,
        );
        final container = ProviderContainer(
          overrides: [appProvider.overrideWith((_) => ctrl)],
        );

        await tester.pumpWidget(
          _wrapSinglePage(
            const SubagentsPage(),
            container: container,
            brightness: Brightness.light,
          ),
        );
        await tester.pump(const Duration(milliseconds: 300));
        expect(find.byType(GrassBagFeatureSkeletonList), findsOneWidget);
        expect(find.byType(CupertinoActivityIndicator), findsOneWidget);
        expect(find.byKey(const ValueKey('subagent-telemetry-bar')), findsNothing);

        gate.complete();
        await tester.pumpAndSettle();
        expect(find.byType(GrassBagFeatureEmptyCard), findsOneWidget);
        expect(find.text('暂无协作子代理'), findsOneWidget);
        expect(find.byKey(const ValueKey('subagent-telemetry-bar')), findsNothing);
        expect(find.byKey(const ValueKey('subagent-topology-tree')), findsNothing);

        await _drainAndDispose(tester, [container]);
      },
    );

    testWidgets(
      'SubagentLiveTailWell throttles rapid stream updates cleanly without leaking timers',
      (tester) async {
        String output = '[step 1] boot\n[step 2] init\n[step 3] scanning';
        late StateSetter setHostState;

        await tester.pumpWidget(
          MaterialApp(
            theme: GrassBagTokens.resolve(GrassBagAccent.teal, Brightness.dark)
                .toMaterialTheme(),
            home: Scaffold(
              body: StatefulBuilder(
                builder: (context, setState) {
                  setHostState = setState;
                  return SubagentLiveTailWell(
                    rawOutput: output,
                    isLive: true,
                    throttleInterval: const Duration(milliseconds: 120),
                  );
                },
              ),
            ),
          ),
        );
        expect(find.text('[step 3] scanning'), findsOneWidget);

        // Rapid burst within throttle window.
        setHostState(() => output = '$output\n[step 4] intermediate');
        await tester.pump(const Duration(milliseconds: 20));
        setHostState(() => output = '$output\n[step 5] final-tail');
        await tester.pump(const Duration(milliseconds: 20));

        // After throttle interval elapses, latest line renders.
        await tester.pump(const Duration(milliseconds: 140));
        expect(find.text('[step 5] final-tail'), findsOneWidget);
        expect(find.text('[step 1] boot'), findsNothing);

        // Dispose while idle: zero pending timer assertions.
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
      },
    );
  });

  group('R4-F3 2x True-Font BEFORE | AFTER Comparison Screenshots', () {
    testWidgets('captures r4-f3-topology-light.png (390x844 @2x Light)', (tester) async {
      final captureDir = Platform.environment['GB_SCREENSHOT_DIR'] ?? '';
      if (captureDir.trim().isEmpty) return;

      _configureViewport(
        tester,
        const Size(844, 998),
        padding: FakeViewPadding.zero,
      );
      final items = _sampleTopologyItems();
      final branches = _sampleBranches();
      final afterCtrl = _makeController(
        subagents: items,
        branches: branches,
        supportsStreams: true,
      );
      final afterContainer = ProviderContainer(
        overrides: [appProvider.overrideWith((_) => afterCtrl)],
      );

      final boundaryKey = GlobalKey();
      await tester.pumpWidget(
        _ComparisonBoard(
          boundaryKey: boundaryKey,
          brightness: Brightness.light,
          title: 'GrassBag R4-F3 · Subagent 实时拓扑树与单卡尾窗（浅色）',
          subtitle: '390×844 @2x 浅色 · 顶部遥测圆点胶囊 + 主代理→子代理 1px 树状连线 + 3 行等宽实时尾窗',
          leftLabel: 'BEFORE · 旧版平铺卡片列表（无层级关系与尾窗）',
          rightLabel: 'AFTER · R4-F3 清透液态玻璃拓扑树（390×844 @2x）',
          paneSize: const Size(390, 844),
          leftPane: GlassAccessibilityScope(
            child: _LegacyFlatSubagentsBeforePage(items: items),
          ),
          rightPane: UncontrolledProviderScope(
            container: afterContainer,
            child: const GlassAccessibilityScope(
              child: GrassBagGlobalToastHost(child: SubagentsPage()),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await _maybeSaveScreenshot(tester, boundaryKey, 'r4-f3-topology-light.png');
      await _drainAndDispose(tester, [afterContainer]);
    });

    testWidgets('captures r4-f3-topology-dark.png (390x844 @2x Dark)', (tester) async {
      final captureDir = Platform.environment['GB_SCREENSHOT_DIR'] ?? '';
      if (captureDir.trim().isEmpty) return;

      _configureViewport(
        tester,
        const Size(844, 998),
        padding: FakeViewPadding.zero,
      );
      final items = _sampleTopologyItems();
      final branches = _sampleBranches();
      final afterCtrl = _makeController(
        subagents: items,
        branches: branches,
        supportsStreams: true,
      );
      final afterContainer = ProviderContainer(
        overrides: [appProvider.overrideWith((_) => afterCtrl)],
      );

      final boundaryKey = GlobalKey();
      await tester.pumpWidget(
        _ComparisonBoard(
          boundaryKey: boundaryKey,
          brightness: Brightness.dark,
          title: 'GrassBag R4-F3 · Subagent 实时拓扑树与单卡尾窗（深色）',
          subtitle: '390×844 @2x 深色 · 单层清透暗色磨砂玻璃 + 3 行等宽微槽 + 零框套框紧凑操作行',
          leftLabel: 'BEFORE · 旧版平铺卡片列表（厚重胶囊与双层套框）',
          rightLabel: 'AFTER · R4-F3 iOS 27 实时拓扑与尾窗（390×844 @2x）',
          paneSize: const Size(390, 844),
          leftPane: GlassAccessibilityScope(
            child: _LegacyFlatSubagentsBeforePage(items: items),
          ),
          rightPane: UncontrolledProviderScope(
            container: afterContainer,
            child: const GlassAccessibilityScope(
              child: GrassBagGlobalToastHost(child: SubagentsPage()),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await _maybeSaveScreenshot(tester, boundaryKey, 'r4-f3-topology-dark.png');
      await _drainAndDispose(tester, [afterContainer]);
    });

    testWidgets(
      'captures r4-f3-degraded-and-wide-dark.png (680x760 @2x Dark wide live vs degraded)',
      (tester) async {
        final captureDir = Platform.environment['GB_SCREENSHOT_DIR'] ?? '';
        if (captureDir.trim().isEmpty) return;

        _configureViewport(
          tester,
          const Size(1424, 914),
          padding: FakeViewPadding.zero,
        );
        final items = _sampleTopologyItems();
        final branches = _sampleBranches();

        final wideLiveCtrl = _makeController(
          subagents: items,
          branches: branches,
          supportsStreams: true,
        );
        final wideLiveContainer = ProviderContainer(
          overrides: [appProvider.overrideWith((_) => wideLiveCtrl)],
        );

        final degradedCtrl = _makeController(
          subagents: items,
          branches: branches,
          supportsStreams: false,
          customKernelName: 'NovaCore',
        );
        final degradedContainer = ProviderContainer(
          overrides: [appProvider.overrideWith((_) => degradedCtrl)],
        );

        final boundaryKey = GlobalKey();
        await tester.pumpWidget(
          _ComparisonBoard(
            boundaryKey: boundaryKey,
            brightness: Brightness.dark,
            title: 'GrassBag R4-F3 · 宽屏多分支拓扑 vs 能力位降级只读态（深色）',
            subtitle: '680×760 @2x 深色 · 左：subagentStreams = true 全功能实时尾窗与交互 ｜ 右：subagentStreams = false 克制静态层级',
            leftLabel: 'FULL · subagentStreams = true 宽屏实时拓扑（680×760 @2x）',
            rightLabel: 'DEGRADED · subagentStreams = false 静态只读层级（NovaCore）',
            leftIsPositive: true,
            rightIsPositive: false,
            paneSize: const Size(680, 760),
            leftPane: UncontrolledProviderScope(
              container: wideLiveContainer,
              child: const GlassAccessibilityScope(
                child: GrassBagGlobalToastHost(child: SubagentsPage()),
              ),
            ),
            rightPane: UncontrolledProviderScope(
              container: degradedContainer,
              child: const GlassAccessibilityScope(
                child: GrassBagGlobalToastHost(child: SubagentsPage()),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        await _maybeSaveScreenshot(
          tester,
          boundaryKey,
          'r4-f3-degraded-and-wide-dark.png',
        );
        await _drainAndDispose(tester, [wideLiveContainer, degradedContainer]);
      },
    );
  });
}
