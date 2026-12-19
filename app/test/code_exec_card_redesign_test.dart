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

Map<String, dynamic> _mockDetailFor(String callId) {
  return switch (callId) {
    'ce-exp-ok' => {
        'name': 'bash',
        'status': 'ok',
        'args': {
          'command': 'git log -n 4 --oneline --decorate',
          'cwd': '/Users/cake/orca/workspaces/grassbag/app',
        },
        'stdout': '53b9543 (HEAD -> main) style(ui): 精修功能中心空态与骨架屏\n'
            '0269701 style(ui): 精修会话详情页与终端页液态玻璃\n'
            'fe1743c style(chat): 精修对话消息流思考卡片与脚注\n'
            '18688f6 style(ui): 精修设置页账号 Hero 与主题色板',
        'outputText': '53b9543 (HEAD -> main) style(ui): 精修功能中心空态与骨架屏\n'
            '0269701 style(ui): 精修会话详情页与终端页液态玻璃\n'
            'fe1743c style(chat): 精修对话消息流思考卡片与脚注\n'
            '18688f6 style(ui): 精修设置页账号 Hero 与主题色板',
        'exitCode': 0,
      },
    'ce-exp-err' => {
        'name': 'run_command',
        'status': 'error',
        'args': {
          'command': 'flutter analyze lib/ui/chat/turn_process_widget.dart',
          'cwd': '/Users/cake/orca/workspaces/grassbag/app',
        },
        'stdout': 'Analyzing turn_process_widget.dart...',
        'stderr': "error • Undefined name 'borderToken' at line 7420:18 (undefined_identifier)\n"
            "warning • Unused import 'dart:math' at line 14:8 (unused_import)",
        'outputText': "Analyzing turn_process_widget.dart...\n"
            "error • Undefined name 'borderToken' at line 7420:18 (undefined_identifier)\n"
            "warning • Unused import 'dart:math' at line 14:8 (unused_import)",
        'exitCode': 1,
      },
    'ce-exp-empty' => {
        'name': 'bash',
        'status': 'ok',
        'args': {
          'command': 'mkdir -p dist && touch dist/.keep',
          'cwd': '/Users/cake/orca/workspaces/grassbag/app',
        },
        'stdout': '',
        'outputText': '',
        'exitCode': 0,
      },
    'ce-exp-py' => {
        'name': 'python',
        'status': 'ok',
        'args': {
          'code': 'def summarize(items):\n'
              '    ok = [x for x in items if x["exit"] == 0]\n'
              '    return {"total": len(items), "passed": len(ok)}\n\n'
              'print(summarize([{"exit": 0}, {"exit": 0}, {"exit": 1}]))',
        },
        'stdout': "{'total': 3, 'passed': 2}",
        'outputText': "{'total': 3, 'passed': 2}",
        'exitCode': 0,
      },
    'ce-exp-long' => {
        'name': 'bash',
        'status': 'ok',
        'args': {'command': 'flutter test --reporter expanded'},
        'stdout': [
          for (var i = 1; i <= 26; i++)
            '00:${i.toString().padLeft(2, '0')} +$i: test/suite_$i.dart: passes cleanly',
        ].join('\n'),
        'outputText': [
          for (var i = 1; i <= 26; i++)
            '00:${i.toString().padLeft(2, '0')} +$i: test/suite_$i.dart: passes cleanly',
        ].join('\n'),
        'exitCode': 0,
      },
    _ => const <String, dynamic>{},
  };
}

class _FakeToolDetailController extends GrassBagController {
  @override
  Future<Map<String, dynamic>> loadToolDetail(String callId, {bool forceRefresh = false}) async {
    return _mockDetailFor(callId);
  }
}

Future<void> _pumpCodeExecShowcase(
  WidgetTester tester, {
  required Brightness brightness,
  required GrassBagGlassTier tier,
  required String suffix,
  bool expandLong = false,
  bool expandEmpty = true,
  bool expandPy = false,
  bool includeRunning = true,
  bool reduceMotion = false,
  GlobalKey? captureKey,
}) async {
  tester.view.devicePixelRatio = 2.0;
  tester.view.physicalSize = const Size(840, 2600);
  addTearDown(() {
    tester.view.resetPhysicalSize();
    tester.view.resetDevicePixelRatio();
  });

  final container = ProviderContainer(
    overrides: [
      appProvider.overrideWith((_) => _FakeToolDetailController()),
    ],
  );
  addTearDown(container.dispose);
  final ctrl = container.read(appProvider.notifier);
  ctrl.setGlassTier(tier);

  final steps = <NormalizedStep>[
    const ToolStep(
      callId: 'ce-col-ok',
      name: 'bash',
      title: 'git status -sb',
      status: 'ok',
      summary: 'exit 0',
      durationMs: 180,
    ),
    if (includeRunning)
      const ToolStep(
        callId: 'ce-col-run',
        name: 'bash',
        title: 'flutter test test/ui/chat/',
        status: 'running',
      ),
    const ToolStep(
      callId: 'ce-col-err',
      name: 'bash',
      title: 'dart analyze --fatal-infos',
      status: 'error',
      summary: 'exit 1',
      durationMs: 1420,
    ),
    const ToolStep(
      callId: 'ce-col-cancel',
      name: 'python',
      title: 'python3 scripts/bench_render.py --runs 50',
      status: 'cancelled',
      durationMs: 640,
    ),
    const ToolStep(
      callId: 'ce-exp-ok',
      name: 'bash',
      title: 'git log -n 4 --oneline --decorate',
      status: 'ok',
      summary: 'exit 0',
      hasFullOutput: true,
      durationMs: 320,
    ),
    const ToolStep(
      callId: 'ce-exp-err',
      name: 'run_command',
      title: 'flutter analyze lib/ui/chat/turn_process_widget.dart',
      status: 'error',
      summary: 'exit 1',
      hasFullOutput: true,
      durationMs: 2840,
    ),
    if (expandEmpty)
      const ToolStep(
        callId: 'ce-exp-empty',
        name: 'bash',
        title: 'mkdir -p dist && touch dist/.keep',
        status: 'ok',
        hasFullOutput: false,
        durationMs: 45,
      ),
    if (expandPy)
      const ToolStep(
        callId: 'ce-exp-py',
        name: 'python',
        title: 'summarize.py',
        status: 'ok',
        hasFullOutput: true,
        durationMs: 120,
      ),
    if (expandLong)
      const ToolStep(
        callId: 'ce-exp-long',
        name: 'bash',
        title: 'flutter test --reporter expanded',
        status: 'ok',
        hasFullOutput: true,
        durationMs: 4120,
      ),
  ];

  final turn = NormalizedTurn(
    turnId: 'ce-turn-$suffix',
    status: includeRunning ? 'streaming' : 'completed',
    userMessage: const NormalizedUserMessage(
      id: 'ce-msg',
      text: '帮我跑一下状态检查、提交记录和静态分析。',
    ),
    steps: steps,
    assistantText: includeRunning ? '' : '已完成命令检查，静态分析发现 1 处未定义标识符。',
  );

  ctrl.toggleTurnProcessFor(turn.stableKey, currentlyOpen: false);
  ctrl.toggleStepExpanded('ce-exp-ok');
  ctrl.toggleStepExpanded('ce-exp-err');
  if (expandEmpty) ctrl.toggleStepExpanded('ce-exp-empty');
  if (expandPy) ctrl.toggleStepExpanded('ce-exp-py');
  if (expandLong) ctrl.toggleStepExpanded('ce-exp-long');

  final tokens = GrassBagTokens.resolve(GrassBagAccent.teal, brightness);
  final baseTheme = tokens.toMaterialTheme();
  final themed = baseTheme.copyWith(
    textTheme: baseTheme.textTheme.apply(
      fontFamilyFallback: const ['HiraginoSansGB', 'ArialUnicode'],
    ),
  );

  final content = Container(
    width: 420,
    color: tokens.bgSolid,
    padding: const EdgeInsets.fromLTRB(14, 16, 14, 18),
    child: Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        TurnView(
          turn: turn,
          isLastTurn: true,
          onOpenTerminal: () {},
          onOpenHostSettings: () {},
        ),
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
            size: const Size(420, 1300),
            devicePixelRatio: 2.0,
            disableAnimations: reduceMotion,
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
  const captureDir = String.fromEnvironment('CODE_EXEC_CAPTURE_DIR');
  const capturePrefix = String.fromEnvironment('CODE_EXEC_CAPTURE_PREFIX', defaultValue: 'after');
  const verifyRedesign = bool.fromEnvironment('CODE_EXEC_VERIFY', defaultValue: true);

  setUpAll(() async {
    await _loadRealMacOsFontsIfPresent();
  });

  if (captureDir.isNotEmpty) {
    testWidgets('capture 2x light and dark code execution showcase', (tester) async {
      for (final brightness in [Brightness.light, Brightness.dark]) {
        final mode = brightness == Brightness.dark ? 'dark' : 'light';
        final key = GlobalKey();
        await _pumpCodeExecShowcase(
          tester,
          brightness: brightness,
          tier: GrassBagGlassTier.liquid,
          suffix: 'cap-$mode',
          reduceMotion: true,
          captureKey: key,
        );
        await _captureBoundaryPng(tester, key, '$captureDir/${capturePrefix}_$mode.png');
        expect(tester.takeException(), isNull);
      }
    });
  }

  if (verifyRedesign) {
    for (final tier in GrassBagGlassTier.values) {
      for (final brightness in Brightness.values) {
        final mode = brightness == Brightness.dark ? 'dark' : 'light';
        testWidgets(
          'code exec card (${tier.name} / $mode) renders collapsed, running, ok, stderr+exit1, empty, python, long truncation',
          (tester) async {
            await _pumpCodeExecShowcase(
              tester,
              brightness: brightness,
              tier: tier,
              suffix: '${tier.name}-$mode',
              expandLong: true,
              expandPy: true,
              reduceMotion: true,
            );
            expect(tester.takeException(), isNull);

            // Collapsed rows
            expect(find.text('git status -sb'), findsOneWidget);
            expect(find.text('flutter test test/ui/chat/'), findsOneWidget);
            expect(find.text('dart analyze --fatal-infos'), findsOneWidget);
            expect(find.text('exit 1'), findsAtLeastNWidgets(1));

            // Expanded success row: cwd, stdout, actions
            expect(find.text('执行结果'), findsWidgets);
            expect(find.text('复制输出'), findsWidgets);
            expect(find.text('打开终端'), findsWidgets);

            // Expanded failure row: stderr + exit 1
            expect(find.text('错误输出'), findsOneWidget);
            expect(find.textContaining('borderToken'), findsOneWidget);

            // Empty output row: no ugly empty placeholder block
            expect(find.text('（该操作无额外输出）'), findsNothing);

            // Long output truncation pill
            final expandPillFinder = find.textContaining('展开全部');
            expect(expandPillFinder, findsOneWidget);
            await tester.ensureVisible(expandPillFinder);
            await tester.pump();
            await tester.tap(expandPillFinder);
            await tester.pump();
            await tester.pump(const Duration(milliseconds: 220));
            expect(find.textContaining('suite_26.dart'), findsOneWidget);

            // Zero neon boxShadow on tool rails
            for (final id in [
              'ce-col-ok',
              'ce-col-run',
              'ce-col-err',
              'ce-col-cancel',
              'ce-exp-ok',
              'ce-exp-err',
              'ce-exp-empty',
              'ce-exp-py',
              'ce-exp-long',
            ]) {
              final railFinder = find.byKey(ValueKey('tool-rail-$id'));
              expect(railFinder, findsOneWidget);
              final rail = tester.widget<DecoratedBox>(railFinder);
              expect((rail.decoration as BoxDecoration).boxShadow, isNull);
            }
          },
        );
      }
    }
  }
}
