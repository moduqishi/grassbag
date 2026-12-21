import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gbridge_client/gbridge_client.dart';
import 'package:grassbag/state/app_state.dart';
import 'package:grassbag/theme/grassbag_glass.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui/chat/thinking_process_timeline.dart';
import 'package:grassbag/ui/chat/turn_process_widget.dart';

bool _fontsLoaded = false;

Future<void> _loadRealMacOsFontsIfPresent() async {
  if (_fontsLoaded) return;
  _fontsLoaded = true;

  Future<void> loadSingle(String family, String path) async {
    final f = File(path);
    if (!f.existsSync()) return;
    try {
      final bytes = await f.readAsBytes();
      final loader = FontLoader(family)
        ..addFont(Future<ByteData>.value(ByteData.sublistView(bytes)));
      await loader.load();
    } catch (_) {}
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

  final candidateMaterialPaths = <String>[
    if (Platform.environment['FLUTTER_ROOT'] != null)
      '${Platform.environment['FLUTTER_ROOT']}/bin/cache/artifacts/material_fonts/MaterialIcons-Regular.otf',
    '/Users/cake/flutter/bin/cache/artifacts/material_fonts/MaterialIcons-Regular.otf',
  ];
  var dir = File(Platform.resolvedExecutable).parent;
  for (var i = 0; i < 8; i++) {
    candidateMaterialPaths.add(
      '${dir.path}/bin/cache/artifacts/material_fonts/MaterialIcons-Regular.otf',
    );
    candidateMaterialPaths.add(
      '${dir.path}/artifacts/material_fonts/MaterialIcons-Regular.otf',
    );
    if (dir.parent.path == dir.path) break;
    dir = dir.parent;
  }
  for (final p in candidateMaterialPaths) {
    if (File(p).existsSync()) {
      await loadSingle('MaterialIcons', p);
      break;
    }
  }
}

Future<void> _captureBoundaryPng(WidgetTester tester, GlobalKey key, String path) async {
  await tester.runAsync(() async {
    final boundary = key.currentContext!.findRenderObject()! as RenderRepaintBoundary;
    final img = await boundary.toImage(pixelRatio: 2.0);
    final data = await img.toByteData(format: ui.ImageByteFormat.png);
    img.dispose();
    final f = File(path);
    await f.parent.create(recursive: true);
    await f.writeAsBytes(data!.buffer.asUint8List());
  });
}

Map<String, dynamic> _mockToolDetailFor(String callId) {
  return switch (callId) {
    'tp-read-detail' => {
        'name': 'read_file',
        'status': 'ok',
        'args': {
          'file_path': 'app/lib/ui/chat/turn_process_widget.dart',
          'start_line': 4566,
          'end_line': 4620,
        },
        'argsText': 'file_path: app/lib/ui/chat/turn_process_widget.dart (L4566-L4620)',
        'outputText': 'class _TurnProcessBlock extends StatefulWidget {\n'
            '  // 思考过程时间轴与折叠摘要入口\n'
            '  final List<NormalizedStep> visibleSteps;\n'
            '}',
      },
    'tp-edit-1' => {
        'name': 'edit_file',
        'status': 'ok',
        'args': {
          'file_path': 'app/lib/ui/chat/turn_process_widget.dart',
          'old_string': 'decoration: ShapeDecoration(color: outerBg, shape: RoundedSuperellipseBorder(...))',
          'new_string': 'padding: const EdgeInsets.symmetric(vertical: 4.5, horizontal: 2)',
        },
        'outputText': '已更新 app/lib/ui/chat/turn_process_widget.dart（+18 -6）',
      },
    'tp-exec-1' => {
        'name': 'bash',
        'status': 'ok',
        'args': {
          'command': 'flutter test test/thinking_process_redesign_test.dart',
          'cwd': '/Users/cake/orca/workspaces/grassbag/app',
        },
        'stdout': '00:02 +12: All tests passed!',
        'outputText': '00:02 +12: All tests passed!',
        'exitCode': 0,
      },
    _ => const <String, dynamic>{},
  };
}

class _FakeThinkingController extends GrassBagController {
  @override
  Future<Map<String, dynamic>> loadToolDetail(String callId, {bool forceRefresh = false}) async {
    return _mockToolDetailFor(callId);
  }
}

Widget _sectionCaption(GrassBagTokens t, String label) {
  return Padding(
    padding: const EdgeInsets.only(bottom: 8, top: 2),
    child: Row(
      children: [
        Container(
          width: 3,
          height: 11,
          decoration: BoxDecoration(
            color: t.primary.withValues(alpha: 0.7),
            borderRadius: BorderRadius.circular(99),
          ),
        ),
        const SizedBox(width: 6),
        Text(
          label,
          style: TextStyle(
            fontSize: 11.2,
            fontWeight: FontWeight.w600,
            letterSpacing: 0.2,
            color: t.text3,
          ),
        ),
      ],
    ),
  );
}

Future<void> _pumpThinkingShowcase(
  WidgetTester tester, {
  required Brightness brightness,
  required GrassBagGlassTier tier,
  required String suffix,
  bool reduceMotion = true,
  bool highContrast = false,
  bool expandReadDetail = true,
  GlobalKey? captureKey,
}) async {
  tester.view.devicePixelRatio = 2.0;
  tester.view.physicalSize = const Size(860, 3600);
  addTearDown(() {
    tester.view.resetPhysicalSize();
    tester.view.resetDevicePixelRatio();
  });

  final container = ProviderContainer(
    overrides: [
      appProvider.overrideWith((_) => _FakeThinkingController()),
    ],
  );
  addTearDown(container.dispose);
  final ctrl = container.read(appProvider.notifier);
  ctrl.setGlassTier(tier);

  // State 1: Streaming / actively thinking
  final streamingTurn = NormalizedTurn(
    turnId: 'tp-live-$suffix',
    status: 'streaming',
    userMessage: NormalizedUserMessage(
      id: 'u-live',
      text: '帮我诊断一下思考过程卡片为什么看着又密又乱，并给出重构方案。',
      createdAt: DateTime.now().millisecondsSinceEpoch - 3200,
    ),
    steps: const [
      ToolStep(
        callId: 'tp-live-read',
        name: 'read_file',
        title: 'read_file · app/lib/ui/chat/turn_process_widget.dart',
        status: 'ok',
        summary: '320 lines',
        durationMs: 22,
      ),
      ReasoningStep(
        id: 'tp-live-reason',
        text: '先梳理当前 `_TurnProcessBlock` 展开后的视觉层级：\n'
            '1. 每个思考段落外面又包了一层带描边的大圆角卡片，卡片里还有顶栏胶囊、分割线与底栏胶囊。\n'
            '2. 每个普通只读工具步骤（读取文件、检索代码、编辑文件）又各自包了一层圆角方框与独立底色，连续出现时像一摞堆叠的格子。\n'
            '3. 应改为彻底去框化的光学发丝时间轴，让推理正文与工具步骤沿左侧细轨自然流淌。',
        collapsedPreview: '先梳理当前展开后的视觉层级',
      ),
    ],
  );

  // State 2: Expanded multi-step process (reasoning + read + grep + edit + expanded detail + PR #499 bash exec + error)
  final expandedTurn = NormalizedTurn(
    turnId: 'tp-exp-$suffix',
    status: 'completed',
    steps: const [
      ReasoningStep(
        id: 'tp-exp-reason',
        text: '重构目标聚焦在**去除方框套方框**，同时完整保留既有交互与 PR #499 命令卡片的精密质感：\n'
            '- 思考正文直接沿左侧极细时间轨排版，不再套外层大盒子与双分割线。\n'
            '- 只读与常规工具步改为单行轻量时间轴节点，点击后才平滑展开无硬框缩进详情。\n'
            '- `bash` 命令执行卡片保持单层微明度差质感，自然挂载于时间轨右侧，零双层外框。',
        collapsedPreview: '重构目标聚焦在去除方框套方框',
        durationMs: 3200,
      ),
      ToolStep(
        callId: 'tp-read-1',
        name: 'read_file',
        title: 'read_file · app/lib/theme/grassbag_theme.dart',
        status: 'ok',
        summary: '240 lines',
        durationMs: 18,
      ),
      ToolStep(
        callId: 'tp-grep-1',
        name: 'grep',
        title: 'grep · _StreamThreadRailPainter',
        status: 'ok',
        summary: '12 处引用',
        durationMs: 36,
      ),
      ToolStep(
        callId: 'tp-read-detail',
        name: 'read_file',
        title: 'read_file · app/lib/ui/chat/turn_process_widget.dart',
        status: 'ok',
        summary: 'L4566-4620',
        durationMs: 24,
      ),
      ToolStep(
        callId: 'tp-edit-1',
        name: 'edit_file',
        title: 'edit_file · app/lib/ui/chat/turn_process_widget.dart',
        status: 'ok',
        summary: '+18 -6',
        durationMs: 145,
      ),
      ToolStep(
        callId: 'tp-exec-1',
        name: 'bash',
        title: 'flutter test test/thinking_process_redesign_test.dart',
        status: 'ok',
        summary: 'exit 0',
        hasFullOutput: true,
        durationMs: 1420,
      ),
    ],
    assistantText: '已完成思考过程与内部步骤的去框化重塑，所有单测已通过。',
  );

  // State 3: Completed collapsed state + final answer
  final collapsedTurn = NormalizedTurn(
    turnId: 'tp-col-$suffix',
    status: 'completed',
    steps: const [
      ReasoningStep(
        id: 'tp-col-reason',
        text: '核对浅色、深色与三档材质下的对比度与可读性，确认完成态默认静默折叠。',
        collapsedPreview: '核对三档材质对比度',
        durationMs: 4800,
      ),
      ToolStep(
        callId: 'tp-col-1',
        name: 'read_file',
        title: 'read_file · app/lib/ui/chat/turn_process_widget.dart',
        status: 'ok',
        durationMs: 19,
      ),
      ToolStep(
        callId: 'tp-col-2',
        name: 'grep',
        title: 'grep · thinking-expanded-card',
        status: 'ok',
        durationMs: 28,
      ),
      ToolStep(
        callId: 'tp-col-3',
        name: 'edit_file',
        title: 'edit_file · app/lib/ui/chat/turn_process_widget.dart',
        status: 'ok',
        summary: '+96 -74',
        durationMs: 112,
      ),
      ToolStep(
        callId: 'tp-col-4',
        name: 'bash',
        title: 'flutter analyze',
        status: 'ok',
        summary: 'exit 0',
        durationMs: 1850,
      ),
      ToolStep(
        callId: 'tp-col-5',
        name: 'bash',
        title: 'flutter test',
        status: 'ok',
        summary: 'exit 0',
        durationMs: 2340,
      ),
    ],
    assistantText: '已将思考过程升级为无框光学发丝时间轴：完成后默认折叠为一行轻盈摘要，把视觉焦点完全交还给正式回答。',
  );

  // State 4: Multi-segment alternating thinking expanded (Think 1 -> Read -> Think 2 -> Edit -> Think 3 -> Bash)
  final multiSegExpandedTurn = NormalizedTurn(
    turnId: 'tp-multi-$suffix',
    status: 'completed',
    steps: const [
      ReasoningStep(
        id: 'tp-multi-r1',
        text: '先定位多段思考在流式与完成态下无法折叠的根因，重点核对 `_TurnProcessBlock` 与 `_ThinkingStepRow` 的状态流转。',
        collapsedPreview: '先定位多段思考无法折叠的根因',
        durationMs: 1400,
      ),
      ToolStep(
        callId: 'tp-multi-t1',
        name: 'read_file',
        title: 'read_file · app/lib/ui/chat/turn_process_widget.dart',
        status: 'ok',
        summary: '180 lines',
        durationMs: 21,
      ),
      ReasoningStep(
        id: 'tp-multi-r2',
        text: '确认两处回归：\n- 流式阶段历史思考段缺少独立收起态，直接铺开占满屏幕。\n- 流式内用户切换展开后再完成回答时，旧标记阻止了自动折叠。',
        collapsedPreview: '确认两处核心回归',
        durationMs: 1900,
      ),
      ToolStep(
        callId: 'tp-multi-t2',
        name: 'edit_file',
        title: 'edit_file · app/lib/ui/chat/turn_process_widget.dart',
        status: 'ok',
        summary: '+42 -18',
        durationMs: 96,
      ),
      ReasoningStep(
        id: 'tp-multi-r3',
        text: '最后运行相关单测并校验真机 2x 浅深双态截图中的热区与光学对齐。',
        collapsedPreview: '运行单测并校验双态截图',
        durationMs: 800,
      ),
      ToolStep(
        callId: 'tp-multi-t3',
        name: 'bash',
        title: 'flutter test test/thinking_process_redesign_test.dart',
        status: 'ok',
        summary: 'exit 0',
        durationMs: 1280,
      ),
    ],
    assistantText: '多段交替思考的折叠与展开状态机已彻底修复。',
  );

  // Expand State 2 process block + reasoning + (optionally) one lightweight tool detail
  ctrl.toggleTurnProcessFor(expandedTurn.stableKey, currentlyOpen: false);
  ctrl.toggleStepExpanded('tp-exp-reason');
  if (expandReadDetail) {
    ctrl.toggleStepExpanded('tp-read-detail');
  }
  if (captureKey != null) {
    ctrl.toggleTurnProcessFor(multiSegExpandedTurn.stableKey, currentlyOpen: false);
  }

  final tokens = GrassBagTokens.resolve(
    GrassBagAccent.teal,
    brightness,
    highContrast: highContrast,
  );
  final baseTheme = tokens.toMaterialTheme();
  final themed = baseTheme.copyWith(
    textTheme: baseTheme.textTheme.apply(
      fontFamilyFallback: const ['HiraginoSansGB', 'ArialUnicode'],
    ),
  );

  final content = Container(
    width: 430,
    color: tokens.bgSolid,
    padding: const EdgeInsets.fromLTRB(16, 16, 16, 18),
    child: Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _sectionCaption(tokens, '① 流式思考进行中'),
        TurnView(
          turn: streamingTurn,
          isLastTurn: false,
          onOpenTerminal: () {},
          onOpenHostSettings: () {},
        ),
        Divider(height: 16, thickness: 0.6, color: tokens.sep),
        _sectionCaption(tokens, '② 展开态：思考段落 + 读/搜/改/命令步骤'),
        TurnView(
          turn: expandedTurn,
          isLastTurn: false,
          onOpenTerminal: () {},
          onOpenHostSettings: () {},
        ),
        Divider(height: 16, thickness: 0.6, color: tokens.sep),
        _sectionCaption(tokens, '③ 已完成折叠态 + 正式回答'),
        TurnView(
          turn: collapsedTurn,
          isLastTurn: captureKey == null,
          onOpenTerminal: () {},
          onOpenHostSettings: () {},
        ),
        if (captureKey != null) ...[
          Divider(height: 16, thickness: 0.6, color: tokens.sep),
          _sectionCaption(tokens, '④ 多段思考展开态：思考 1/2/3 与工具交替时间轴'),
          TurnView(
            turn: multiSegExpandedTurn,
            isLastTurn: true,
            onOpenTerminal: () {},
            onOpenHostSettings: () {},
          ),
        ],
      ],
    ),
  );

  await tester.pumpWidget(
    UncontrolledProviderScope(
      container: container,
      child: MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: themed,
        home: MediaQuery(
          data: MediaQueryData(
            size: const Size(430, 1800),
            devicePixelRatio: 2.0,
            disableAnimations: reduceMotion,
            highContrast: highContrast,
          ),
          child: GrassBagGlassTierScope(
            tier: tier,
            child: Scaffold(
              backgroundColor: tokens.bgSolid,
              body: SingleChildScrollView(
                child: Align(
                  alignment: Alignment.topLeft,
                  child: captureKey != null
                      ? RepaintBoundary(key: captureKey, child: content)
                      : content,
                ),
              ),
            ),
          ),
        ),
      ),
    ),
  );

  await tester.pump();
  await tester.pump(const Duration(milliseconds: 60));
  await tester.pump(const Duration(milliseconds: 350));
}

void main() {
  const captureDir = String.fromEnvironment('THINKING_CAPTURE_DIR');
  const capturePrefix = String.fromEnvironment('THINKING_CAPTURE_PREFIX', defaultValue: 'after');
  const verifyRedesign = bool.fromEnvironment('THINKING_VERIFY', defaultValue: true);

  setUpAll(() async {
    await _loadRealMacOsFontsIfPresent();
  });

  if (captureDir.isNotEmpty) {
    testWidgets('capture 2x light and dark thinking process showcase', (tester) async {
      for (final brightness in [Brightness.light, Brightness.dark]) {
        final mode = brightness == Brightness.dark ? 'dark' : 'light';
        final key = GlobalKey();
        await _pumpThinkingShowcase(
          tester,
          brightness: brightness,
          tier: GrassBagGlassTier.liquid,
          suffix: 'cap-$mode',
          reduceMotion: false,
          captureKey: key,
        );
        await _captureBoundaryPng(tester, key, '$captureDir/${capturePrefix}_$mode.png');
        expect(tester.takeException(), isNull);
      }
    });
  }

  if (verifyRedesign) {
    test('ThinkingDiffDeltaText, formatCompactStepMeta, compactTimelineFileTarget & collapsed preview helpers', () {
      expect(ThinkingDiffDeltaText.matches('+18 -6'), isTrue);
      expect(ThinkingDiffDeltaText.matches('+12'), isTrue);
      expect(ThinkingDiffDeltaText.matches('-4'), isTrue);
      expect(ThinkingDiffDeltaText.matches('240 lines'), isFalse);
      expect(ThinkingDiffDeltaText.matches(''), isFalse);

      expect(formatCompactStepMeta('240 lines'), '240L');
      expect(formatCompactStepMeta('12 处引用'), '12 处');
      expect(formatCompactStepMeta('L4566-4620'), 'L4566');
      expect(
        compactTimelineFileTarget('app/lib/ui/chat/turn_process_widget.dart'),
        'turn_process_widget.dart',
      );
    });

    for (final tier in GrassBagGlassTier.values) {
      for (final brightness in Brightness.values) {
        final mode = brightness == Brightness.dark ? 'dark' : 'light';
        testWidgets(
          'V2 frameless thinking timeline (${tier.name} / $mode): single header, zero nesting, 13px icons, detail sheen, PR #499 harmony & PC collapsed preview',
          (tester) async {
            await _pumpThinkingShowcase(
              tester,
              brightness: brightness,
              tier: tier,
              suffix: '${tier.name}-$mode',
              reduceMotion: true,
              expandReadDetail: true,
            );
            expect(tester.takeException(), isNull);

            // 1. Live streaming state: breathing header + pure Alpha ShaderMask fade + NO nested "思考中"
            expect(find.text('正在深度思考…'), findsOneWidget);
            expect(find.text('思考中'), findsNothing);
            final liveTicker = find.byKey(const ValueKey('thinking-live-ticker'));
            expect(liveTicker, findsOneWidget);
            final shaderMasks = find.descendant(
              of: liveTicker,
              matching: find.byType(ShaderMask),
            );
            expect(shaderMasks, findsOneWidget);
            final mask = tester.widget<ShaderMask>(shaderMasks);
            expect(mask.blendMode, BlendMode.dstIn);

            // 2. Optical hairline timeline rail is mounted via ThinkingTimelineRailPainter
            final railPaints = tester
                .widgetList<CustomPaint>(find.byType(CustomPaint))
                .where((cp) => cp.painter is ThinkingTimelineRailPainter)
                .toList();
            expect(railPaints, isNotEmpty);

            // 3. Expanded review: single top header, ZERO nested "深度思考" / "思考详情" / "收起思考" / "已连续探索" / "收起思考与过程"
            expect(find.text('已思考 3.2s · 5 步'), findsOneWidget);
            expect(find.textContaining('深度思考 ·'), findsNothing);
            expect(find.text('深度思考'), findsNothing);
            expect(find.text('思考详情'), findsNothing);
            expect(find.text('收起思考'), findsNothing);
            expect(find.text('收起思考与过程'), findsNothing);
            expect(find.textContaining('已连续探索'), findsNothing);

            final expandedThink = find.byKey(const ValueKey('thinking-expanded-card'));
            expect(expandedThink, findsOneWidget);
            expect(
              find.descendant(of: expandedThink, matching: find.byType(Divider)),
              findsNothing,
            );

            // 4. Lightweight tools: flat 26px micro-index rows with bespoke 13px icons + zero-shadow rail keys
            for (final id in ['tp-live-read', 'tp-read-1', 'tp-grep-1', 'tp-read-detail', 'tp-edit-1']) {
              expect(find.byKey(ValueKey('tool-frameless-$id')), findsOneWidget);
              final railNode = find.byKey(ValueKey('tool-rail-$id'));
              expect(railNode, findsOneWidget);
              final deco = tester.widget<DecoratedBox>(railNode).decoration as BoxDecoration;
              expect(deco.boxShadow, isNull);
            }
            expect(find.byType(ThinkingStepIconNode), findsAtLeastNWidgets(5));

            // Clean basenames & compact metadata + emerald/coral diff delta
            expect(find.text('grassbag_theme.dart'), findsOneWidget);
            expect(find.text('240L · 18ms'), findsOneWidget);
            expect(find.text('12 处 · 36ms'), findsOneWidget);
            expect(find.text('+18'), findsOneWidget);
            expect(find.text('-6'), findsOneWidget);

            // Expanded lightweight detail well: ThinkingDetailWellSurface with concentric rounded superellipse
            final detailWell = find.byKey(const ValueKey('tool-detail-well-tp-read-detail'));
            expect(detailWell, findsOneWidget);
            expect(
              find.descendant(of: detailWell, matching: find.byType(ThinkingDetailWellSurface)),
              findsOneWidget,
            );
            expect(
              find.text('app/lib/ui/chat/turn_process_widget.dart · L4566-4620'),
              findsOneWidget,
            );

            // 5. PR #499 code execution card harmonizes on timeline without double-box nesting
            expect(find.byKey(const ValueKey('tool-frameless-tp-exec-1')), findsNothing);
            expect(find.byKey(const ValueKey('tool-rail-tp-exec-1')), findsOneWidget);
            expect(find.textContaining('flutter test'), findsOneWidget);

            // 6. Completed collapsed state: FULL COLLAPSE to clean single line (zero preview lines underneath!)
            expect(find.text('已思考 4.8s · 5 步'), findsOneWidget);
            expect(
              find.byKey(ValueKey('process-live-preview-tp-col-${tier.name}-$mode')),
              findsNothing,
            );
            expect(
              find.textContaining('核对浅色、深色与三档材质下的对比度与可读性'),
              findsNothing,
            );
            expect(
              find.textContaining('已将思考过程升级为无框光学发丝时间轴', findRichText: true),
              findsOneWidget,
            );
          },
        );
      }
    }

    testWidgets(
      'V3 lifecycle: collapsing mid-stream shows 1-2 line live micro-preview, completed turn stays fully collapsed to 1 line and expands on tap, highContrast & tool taps work cleanly',
      (tester) async {
        await _pumpThinkingShowcase(
          tester,
          brightness: Brightness.light,
          tier: GrassBagGlassTier.liquid,
          suffix: 'hc-tap',
          reduceMotion: true,
          highContrast: true,
          expandReadDetail: false,
        );
        expect(tester.takeException(), isNull);

        // High-contrast timeline rail disables fadeEnds for maximum legibility
        final railPainters = tester
            .widgetList<CustomPaint>(find.byType(CustomPaint))
            .map((cp) => cp.painter)
            .whereType<ThinkingTimelineRailPainter>()
            .toList();
        expect(railPainters, isNotEmpty);
        expect(railPainters.every((p) => !p.fadeEnds), isTrue);

        // 1. Collapse State 1 mid-stream -> reveals compact 1-2 line live micro-preview!
        final liveHeader = find.text('正在深度思考…');
        expect(liveHeader, findsOneWidget);
        await tester.tap(liveHeader);
        await tester.pump();
        final livePreview = find.byKey(const ValueKey('process-live-preview-tp-live-hc-tap'));
        expect(livePreview, findsOneWidget);
        expect(
          find.descendant(
            of: livePreview,
            matching: find.textContaining('光学发丝时间轴'),
          ),
          findsOneWidget,
        );

        // 2. State 3 completed turn is completely collapsed to 1 clean line -> 1 tap expands full timeline!
        final completedHeader = find.text('已思考 4.8s · 5 步');
        expect(completedHeader, findsOneWidget);
        expect(find.byKey(const ValueKey('tool-frameless-tp-col-1')), findsNothing);
        await tester.ensureVisible(completedHeader);
        await tester.pump();
        await tester.tap(completedHeader);
        await tester.pump();
        expect(find.byKey(const ValueKey('tool-frameless-tp-col-1')), findsOneWidget);

        // 3. Tap edit step in State 2 to expand detail well and verify crisp highContrast outline + diff preview
        final editRow = find.byKey(const ValueKey('tool-frameless-tp-edit-1'));
        expect(editRow, findsOneWidget);
        await tester.ensureVisible(editRow);
        await tester.pump();
        await tester.tap(editRow);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 220));

        final editWell = find.byKey(const ValueKey('tool-detail-well-tp-edit-1'));
        expect(editWell, findsOneWidget);
        final wellContainer = tester.widget<Container>(
          find.descendant(of: editWell, matching: find.byType(Container)).first,
        );
        final wellShape = (wellContainer.decoration! as ShapeDecoration).shape
            as RoundedSuperellipseBorder;
        expect(wellShape.side, isNot(BorderSide.none));
        expect(wellShape.side.width, closeTo(0.85, 0.01));
        expect(find.text('改动预览'), findsOneWidget);

        // 4. Tap PR #499 bash card to verify interactive expansion still works cleanly
        final execRow = find.textContaining('flutter test').first;
        await tester.ensureVisible(execRow);
        await tester.pump();
        await tester.tap(execRow);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 220));
        expect(find.textContaining('All tests passed!'), findsOneWidget);
        expect(find.text('打开终端'), findsOneWidget);
      },
    );

    testWidgets(
      'Scenario A: 3 alternating thinking segments + 3 tools start fully collapsed, expand in chronological order, allow per-segment & global collapse',
      (tester) async {
        await tester.binding.setSurfaceSize(const Size(430, 1200));
        addTearDown(() => tester.binding.setSurfaceSize(null));

        const turn = NormalizedTurn(
          turnId: 'multi-a-1',
          stableKey: 'multi-a-1',
          status: 'completed',
          userMessage: NormalizedUserMessage(id: 'u-a1', text: '排查多段思考回归'),
          steps: [
            ReasoningStep(
              id: 'r-a1',
              text: '第一段思考正文：先读取 turn_process_widget.dart 检查状态机。',
              collapsedPreview: '第一段思考正文',
              durationMs: 1200,
            ),
            ToolStep(
              callId: 't-a1',
              name: 'read_file',
              title: 'read_file · app/lib/ui/chat/turn_process_widget.dart',
              status: 'ok',
              summary: '200 lines',
              durationMs: 18,
            ),
            ReasoningStep(
              id: 'r-a2',
              text: '第二段思考正文：发现多段思考缺少独立折叠开关，需要补齐。',
              collapsedPreview: '第二段思考正文',
              durationMs: 1800,
            ),
            ToolStep(
              callId: 't-a2',
              name: 'edit_file',
              title: 'edit_file · app/lib/ui/chat/turn_process_widget.dart',
              status: 'ok',
              summary: '+36 -12',
              durationMs: 92,
            ),
            ReasoningStep(
              id: 'r-a3',
              text: '第三段思考正文：运行单测验证所有交互闭环。',
              collapsedPreview: '第三段思考正文',
              durationMs: 1000,
            ),
            ToolStep(
              callId: 't-a3',
              name: 'bash',
              title: 'flutter test test/thinking_process_redesign_test.dart',
              status: 'ok',
              summary: 'exit 0',
              durationMs: 1450,
            ),
          ],
          assistantText: '三段思考与三步工具均已验证完成。',
        );

        final container = ProviderContainer();
        addTearDown(container.dispose);

        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: container,
            child: MaterialApp(
              theme: GrassBagTokens.resolve(GrassBagAccent.teal, Brightness.light).toMaterialTheme(),
              home: Scaffold(
                body: SingleChildScrollView(
                  padding: const EdgeInsets.all(16),
                  child: TurnView(turn: turn, onOpenTerminal: () {}),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        // 1. Initial completed state: ALL 3 thinking bodies & ALL 3 tools are completely hidden!
        final headerFinder = find.text('已思考 4.0s · 3 步');
        expect(headerFinder, findsOneWidget);
        expect(tester.getSize(find.ancestor(of: headerFinder, matching: find.byType(GrassBagSpringTap)).first).height,
            greaterThanOrEqualTo(40.0));
        expect(find.textContaining('第一段思考正文', findRichText: true), findsNothing);
        expect(find.textContaining('第二段思考正文', findRichText: true), findsNothing);
        expect(find.textContaining('第三段思考正文', findRichText: true), findsNothing);
        expect(find.byKey(const ValueKey('tool-frameless-t-a1')), findsNothing);
        expect(find.byKey(const ValueKey('tool-frameless-t-a2')), findsNothing);
        expect(find.textContaining('三段思考与三步工具均已验证完成', findRichText: true), findsOneWidget);

        // 2. Tap top header -> ALL 3 thinking bodies & ALL 3 tools appear in chronological order!
        await tester.tap(headerFinder);
        await tester.pumpAndSettle();

        final r1Finder = find.textContaining('第一段思考正文', findRichText: true);
        final t1Finder = find.byKey(const ValueKey('tool-frameless-t-a1'));
        final r2Finder = find.textContaining('第二段思考正文', findRichText: true);
        final t2Finder = find.byKey(const ValueKey('tool-frameless-t-a2'));
        final r3Finder = find.textContaining('第三段思考正文', findRichText: true);
        final t3Finder = find.textContaining('flutter test test/thinking_process_redesign_test.dart');
        final ansFinder = find.textContaining('三段思考与三步工具均已验证完成', findRichText: true);

        expect(r1Finder, findsOneWidget);
        expect(t1Finder, findsOneWidget);
        expect(r2Finder, findsOneWidget);
        expect(t2Finder, findsOneWidget);
        expect(r3Finder, findsOneWidget);
        expect(t3Finder, findsOneWidget);

        final yR1 = tester.getTopLeft(r1Finder).dy;
        final yT1 = tester.getTopLeft(t1Finder).dy;
        final yR2 = tester.getTopLeft(r2Finder).dy;
        final yT2 = tester.getTopLeft(t2Finder).dy;
        final yR3 = tester.getTopLeft(r3Finder).dy;
        final yT3 = tester.getTopLeft(t3Finder).dy;
        final yAns = tester.getTopLeft(ansFinder).dy;
        expect(yR1, lessThan(yT1));
        expect(yT1, lessThan(yR2));
        expect(yR2, lessThan(yT2));
        expect(yT2, lessThan(yR3));
        expect(yR3, lessThan(yT3));
        expect(yT3, lessThan(yAns));

        // 3. Tapping Copy icon in header does NOT accidentally collapse the timeline!
        final copyBtn = find.byKey(const ValueKey('process-copy-multi-a-1'));
        expect(copyBtn, findsOneWidget);
        await tester.tap(copyBtn);
        await tester.pump();
        expect(r1Finder, findsOneWidget);
        expect(r2Finder, findsOneWidget);
        expect(r3Finder, findsOneWidget);

        // 4. Individual segment toggle folds ONLY 思考 2 while keeping 思考 1 & 思考 3 open!
        final seg2Toggle = find.byKey(const ValueKey('thinking-seg-toggle-r-a2'));
        expect(seg2Toggle, findsOneWidget);
        await tester.tap(seg2Toggle);
        await tester.pumpAndSettle();
        expect(find.textContaining('第一段思考正文', findRichText: true), findsOneWidget);
        expect(find.textContaining('发现多段思考缺少独立折叠开关', findRichText: true), findsNothing);
        expect(find.textContaining('第三段思考正文', findRichText: true), findsOneWidget);

        // Tap 思考 2 again -> re-expands cleanly!
        await tester.tap(seg2Toggle);
        await tester.pumpAndSettle();
        expect(find.textContaining('发现多段思考缺少独立折叠开关', findRichText: true), findsOneWidget);

        // 5. Tap top header -> ALL 3 thinking bodies & ALL 3 tools re-collapse completely!
        await tester.tap(headerFinder);
        await tester.pumpAndSettle();
        expect(find.textContaining('第一段思考正文', findRichText: true), findsNothing);
        expect(find.textContaining('发现多段思考缺少独立折叠开关', findRichText: true), findsNothing);
        expect(find.textContaining('第三段思考正文', findRichText: true), findsNothing);
        expect(find.byKey(const ValueKey('tool-frameless-t-a1')), findsNothing);

        // 6. Re-open and verify thumb-friendly bottom bar (>= 40px hit height) & bottom "收起" folds cleanly!
        await tester.tap(headerFinder);
        await tester.pumpAndSettle();
        expect(find.byKey(const ValueKey('process-bottom-bar-multi-a-1')), findsOneWidget);
        expect(find.byKey(const ValueKey('process-bottom-copy-multi-a-1')), findsOneWidget);
        final bottomCollapse = find.byKey(const ValueKey('process-bottom-collapse-multi-a-1'));
        expect(bottomCollapse, findsOneWidget);
        expect(tester.getSize(bottomCollapse).height, greaterThanOrEqualTo(40.0));
        await tester.ensureVisible(bottomCollapse);
        await tester.pumpAndSettle();
        await tester.tap(bottomCollapse);
        await tester.pumpAndSettle();
        expect(find.textContaining('第一段思考正文', findRichText: true), findsNothing);
      },
    );

    testWidgets(
      'Scenario B: multi-process segments split by intermediate prose collapse & expand independently without crosstalk',
      (tester) async {
        const turn = NormalizedTurn(
          turnId: 'multi-b-1',
          stableKey: 'multi-b-1',
          status: 'completed',
          userMessage: NormalizedUserMessage(id: 'u-b1', text: '分阶段检查并修改'),
          steps: [
            ReasoningStep(
              id: 'r-b1',
              text: '阶段一思考内容：分析入口配置。',
              collapsedPreview: '阶段一思考内容',
              durationMs: 1100,
            ),
            ToolStep(
              callId: 't-b1',
              name: 'read_file',
              title: 'read_file · config.yaml',
              status: 'ok',
              summary: '40 lines',
            ),
            ReasoningStep(
              id: 'narration-b-mid',
              role: 'prose',
              text: '我已经读取了配置，接下来准备执行第二阶段修改。',
              collapsedPreview: '我已经读取了配置',
            ),
            ReasoningStep(
              id: 'r-b2',
              text: '阶段二思考内容：应用补丁并校验。',
              collapsedPreview: '阶段二思考内容',
              durationMs: 2300,
            ),
            ToolStep(
              callId: 't-b2',
              name: 'edit_file',
              title: 'edit_file · config.yaml',
              status: 'ok',
              summary: '+8 -2',
            ),
          ],
          assistantText: '两阶段任务全部完成。',
        );

        final container = ProviderContainer();
        addTearDown(container.dispose);

        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: container,
            child: MaterialApp(
              theme: GrassBagTokens.resolve(GrassBagAccent.teal, Brightness.dark).toMaterialTheme(),
              home: Scaffold(
                body: SingleChildScrollView(
                  padding: const EdgeInsets.all(16),
                  child: TurnView(turn: turn, onOpenTerminal: () {}),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        final seg1Header = find.text('已思考 1.1s · 1 步');
        final seg2Header = find.text('已思考 2.3s · 1 步');
        expect(seg1Header, findsOneWidget);
        expect(seg2Header, findsOneWidget);

        // Both segments start completely collapsed while intermediate & final prose remain visible.
        expect(find.textContaining('阶段一思考内容', findRichText: true), findsNothing);
        expect(find.textContaining('阶段二思考内容', findRichText: true), findsNothing);
        expect(find.textContaining('接下来准备执行第二阶段修改', findRichText: true), findsOneWidget);
        expect(find.textContaining('两阶段任务全部完成', findRichText: true), findsOneWidget);

        // Expand Segment 1 ONLY -> Segment 2 stays collapsed!
        await tester.tap(seg1Header);
        await tester.pumpAndSettle();
        expect(find.textContaining('阶段一思考内容', findRichText: true), findsOneWidget);
        expect(find.textContaining('阶段二思考内容', findRichText: true), findsNothing);

        // Expand Segment 2 -> BOTH open independently!
        await tester.tap(seg2Header);
        await tester.pumpAndSettle();
        expect(find.textContaining('阶段一思考内容', findRichText: true), findsOneWidget);
        expect(find.textContaining('阶段二思考内容', findRichText: true), findsOneWidget);

        // Collapse Segment 1 -> Segment 2 stays open!
        await tester.tap(seg1Header);
        await tester.pumpAndSettle();
        expect(find.textContaining('阶段一思考内容', findRichText: true), findsNothing);
        expect(find.textContaining('阶段二思考内容', findRichText: true), findsOneWidget);

        // Collapse Segment 2 -> BOTH collapsed!
        await tester.tap(seg2Header);
        await tester.pumpAndSettle();
        expect(find.textContaining('阶段一思考内容', findRichText: true), findsNothing);
        expect(find.textContaining('阶段二思考内容', findRichText: true), findsNothing);
      },
    );

    testWidgets(
      'Scenario C: live streaming preserves manual collapse/expand across chunk rebuilds, keeps prior reasoning compact, auto-folds on completion, and toggles freely afterwards',
      (tester) async {
        final container = ProviderContainer();
        addTearDown(container.dispose);

        final turnNotifier = ValueNotifier<NormalizedTurn>(
          const NormalizedTurn(
            turnId: 'stream-c-1',
            stableKey: 'stream-c-1',
            status: 'streaming',
            userMessage: NormalizedUserMessage(id: 'u-c1', text: '流式多段思考测试'),
            steps: [
              ReasoningStep(
                id: 'r-c1',
                text: '第一段实时推理正在进行中，先定位关键状态变量。',
                collapsedPreview: '第一段实时推理',
              ),
            ],
          ),
        );
        addTearDown(turnNotifier.dispose);

        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: container,
            child: MaterialApp(
              theme: GrassBagTokens.resolve(GrassBagAccent.teal, Brightness.light).toMaterialTheme(),
              home: Scaffold(
                body: SingleChildScrollView(
                  padding: const EdgeInsets.all(16),
                  child: ValueListenableBuilder<NormalizedTurn>(
                    valueListenable: turnNotifier,
                    builder: (_, turn, __) => TurnView(turn: turn, onOpenTerminal: () {}),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 260));

        // 1. Live streaming initially open with live ticker.
        expect(find.byKey(const ValueKey('thinking-live-ticker')), findsOneWidget);

        // 2. Manually collapse mid-stream -> shows live preview.
        await tester.tap(find.text('正在深度思考…'));
        await tester.pumpAndSettle();
        expect(find.byKey(const ValueKey('process-live-preview-stream-c-1')), findsOneWidget);
        expect(find.byKey(const ValueKey('thinking-live-ticker')), findsNothing);

        // 3. Receive new streaming chunks (didUpdateWidget!) -> MUST STAY COLLAPSED (no bounce-back!).
        turnNotifier.value = const NormalizedTurn(
          turnId: 'stream-c-1',
          stableKey: 'stream-c-1',
          status: 'streaming',
          userMessage: NormalizedUserMessage(id: 'u-c1', text: '流式多段思考测试'),
          steps: [
            ReasoningStep(
              id: 'r-c1',
              text: '第一段实时推理已完成，准备读取文件核对实现细节。',
              collapsedPreview: '第一段实时推理已完成',
              durationMs: 1300,
            ),
            ToolStep(
              callId: 't-c1',
              name: 'read_file',
              title: 'read_file · turn_process_widget.dart',
              status: 'ok',
              summary: '90 lines',
            ),
            ReasoningStep(
              id: 'r-c2',
              text: '第二段实时推理开始，正在验证状态流转不会弹回。',
              collapsedPreview: '第二段实时推理开始',
            ),
          ],
        );
        await tester.pumpAndSettle();
        expect(find.byKey(const ValueKey('process-live-preview-stream-c-1')), findsOneWidget);
        expect(find.byKey(const ValueKey('thinking-live-ticker')), findsNothing);

        // 4. Manually re-expand mid-stream -> past reasoning r-c1 stays compact 1-line (no wall-of-text!), r-c2 shows live ticker!
        await tester.tap(find.text('正在深度思考…'));
        await tester.pumpAndSettle();
        expect(find.byKey(const ValueKey('thinking-seg-toggle-r-c1')), findsOneWidget);
        expect(find.textContaining('准备读取文件核对实现细节', findRichText: true), findsNothing);
        expect(find.byKey(const ValueKey('thinking-live-ticker')), findsOneWidget);

        // 5. Tap live ticker to inspect full live reasoning -> stays expanded on next chunk, then collapses back to ticker!
        await tester.tap(find.byKey(const ValueKey('thinking-live-ticker')));
        await tester.pumpAndSettle();
        expect(find.byKey(const ValueKey('thinking-collapse-live-r-c2')), findsOneWidget);

        turnNotifier.value = const NormalizedTurn(
          turnId: 'stream-c-1',
          stableKey: 'stream-c-1',
          status: 'streaming',
          userMessage: NormalizedUserMessage(id: 'u-c1', text: '流式多段思考测试'),
          steps: [
            ReasoningStep(
              id: 'r-c1',
              text: '第一段实时推理已完成，准备读取文件核对实现细节。',
              collapsedPreview: '第一段实时推理已完成',
              durationMs: 1300,
            ),
            ToolStep(
              callId: 't-c1',
              name: 'read_file',
              title: 'read_file · turn_process_widget.dart',
              status: 'ok',
              summary: '90 lines',
            ),
            ReasoningStep(
              id: 'r-c2',
              text: '第二段实时推理开始，正在验证状态流转不会弹回，新增增量内容已到达。',
              collapsedPreview: '第二段实时推理开始',
            ),
          ],
        );
        await tester.pumpAndSettle();
        expect(find.textContaining('新增增量内容已到达', findRichText: true), findsOneWidget);
        expect(find.byKey(const ValueKey('thinking-collapse-live-r-c2')), findsOneWidget);

        await tester.tap(find.byKey(const ValueKey('thinking-collapse-live-r-c2')));
        await tester.pumpAndSettle();
        expect(find.byKey(const ValueKey('thinking-live-ticker')), findsOneWidget);

        // 6. Stream finishes -> MUST AUTO-COLLAPSE COMPLETELY to 1 clean line!
        turnNotifier.value = const NormalizedTurn(
          turnId: 'stream-c-1',
          stableKey: 'stream-c-1',
          status: 'completed',
          userMessage: NormalizedUserMessage(id: 'u-c1', text: '流式多段思考测试'),
          steps: [
            ReasoningStep(
              id: 'r-c1',
              text: '第一段实时推理已完成，准备读取文件核对实现细节。',
              collapsedPreview: '第一段实时推理已完成',
              durationMs: 1300,
            ),
            ToolStep(
              callId: 't-c1',
              name: 'read_file',
              title: 'read_file · turn_process_widget.dart',
              status: 'ok',
              summary: '90 lines',
            ),
            ReasoningStep(
              id: 'r-c2',
              text: '第二段实时推理开始，正在验证状态流转不会弹回，新增增量内容已到达。',
              collapsedPreview: '第二段实时推理开始',
              durationMs: 1700,
            ),
          ],
          assistantText: '流式测试已完成并自动折叠。',
        );
        await tester.pumpAndSettle();

        final settledHeader = find.text('已思考 3.0s · 1 步');
        expect(settledHeader, findsOneWidget);
        expect(find.textContaining('准备读取文件核对实现细节', findRichText: true), findsNothing);
        expect(find.textContaining('新增增量内容已到达', findRichText: true), findsNothing);
        expect(find.byKey(const ValueKey('process-live-preview-stream-c-1')), findsNothing);

        // 7. After completion, user can freely expand & collapse repeatedly!
        await tester.tap(settledHeader);
        await tester.pumpAndSettle();
        expect(find.textContaining('准备读取文件核对实现细节', findRichText: true), findsOneWidget);
        expect(find.textContaining('新增增量内容已到达', findRichText: true), findsOneWidget);

        await tester.tap(settledHeader);
        await tester.pumpAndSettle();
        expect(find.textContaining('准备读取文件核对实现细节', findRichText: true), findsNothing);
        expect(find.textContaining('新增增量内容已到达', findRichText: true), findsNothing);
      },
    );

    testWidgets(
      'Scenario D: tapping a tool step inside expanded multi-segment thinking opens/closes tool detail without collapsing outer block, and recovered tool error folds cleanly',
      (tester) async {
        final container = ProviderContainer(
          overrides: [
            appProvider.overrideWith((_) => _FakeThinkingController()),
          ],
        );
        addTearDown(container.dispose);

        const turn = NormalizedTurn(
          turnId: 'multi-d-1',
          stableKey: 'multi-d-1',
          status: 'completed',
          userMessage: NormalizedUserMessage(id: 'u-d1', text: '点击工具步骤不误收起外层思考'),
          steps: [
            ReasoningStep(
              id: 'r-d1',
              text: '先查看目标文件详情。',
              collapsedPreview: '先查看目标文件详情',
              durationMs: 900,
            ),
            ToolStep(
              callId: 'tp-read-detail',
              name: 'read_file',
              title: 'read_file · app/lib/ui/chat/turn_process_widget.dart',
              status: 'ok',
              summary: 'L4566-4620',
            ),
            ToolStep(
              callId: 't-d-err',
              name: 'bash',
              title: 'flutter test',
              status: 'error',
              summary: 'exit 1',
            ),
            ReasoningStep(
              id: 'r-d2',
              text: '定位失败原因并修复。',
              collapsedPreview: '定位失败原因并修复',
              durationMs: 1100,
            ),
          ],
          assistantText: '问题已修复并验证通过。',
        );

        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: container,
            child: MaterialApp(
              theme: GrassBagTokens.resolve(GrassBagAccent.teal, Brightness.light).toMaterialTheme(),
              home: Scaffold(
                body: SingleChildScrollView(
                  padding: const EdgeInsets.all(16),
                  child: TurnView(turn: turn, onOpenTerminal: () {}),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        // Completed turn with recovered earlier tool error + final answer folds cleanly!
        final header = find.text('已思考 2.0s · 2 步');
        expect(header, findsOneWidget);
        expect(find.text('1 项异常'), findsOneWidget);
        expect(find.textContaining('先查看目标文件详情', findRichText: true), findsNothing);
        expect(find.textContaining('定位失败原因并修复', findRichText: true), findsNothing);

        // Expand outer block -> both reasoning segments & tools show.
        await tester.tap(header);
        await tester.pumpAndSettle();
        expect(find.textContaining('先查看目标文件详情', findRichText: true), findsOneWidget);
        expect(find.textContaining('定位失败原因并修复', findRichText: true), findsOneWidget);

        // Tap tool row to open detail well -> outer block & both thinking segments remain open!
        final readRow = find.byKey(const ValueKey('tool-frameless-tp-read-detail'));
        expect(readRow, findsOneWidget);
        await tester.tap(readRow);
        await tester.pumpAndSettle();
        expect(find.byKey(const ValueKey('tool-detail-well-tp-read-detail')), findsOneWidget);
        expect(find.textContaining('先查看目标文件详情', findRichText: true), findsOneWidget);
        expect(find.textContaining('定位失败原因并修复', findRichText: true), findsOneWidget);

        // Tap nearby bottom "收起" inside tool detail well -> closes ONLY that tool detail while keeping outer thinking open!
        final toolBottomCollapse = find.byKey(const ValueKey('tool-bottom-collapse-tp-read-detail'));
        expect(toolBottomCollapse, findsOneWidget);
        await tester.tap(toolBottomCollapse);
        await tester.pumpAndSettle();
        expect(find.byKey(const ValueKey('tool-detail-well-tp-read-detail')), findsNothing);
        expect(find.textContaining('先查看目标文件详情', findRichText: true), findsOneWidget);
        expect(find.textContaining('定位失败原因并修复', findRichText: true), findsOneWidget);
      },
    );
  }
}
