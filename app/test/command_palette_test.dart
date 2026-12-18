import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/kernel/kernel_models.dart';
import 'package:grassbag/state/app_state.dart';
import 'package:grassbag/theme/grassbag_glass.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui/command/command_palette_registry.dart';
import 'package:grassbag/ui/command/command_palette_sheet.dart';
import 'package:grassbag/ui/command/command_palette_shortcut.dart';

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

List<CommandPaletteSessionEntry> _sampleSessions() {
  return const [
    CommandPaletteSessionEntry(
      id: 'sess-1',
      title: 'Liquid Glass 命令面板视觉打磨',
      workspaceName: 'grassbag / main',
      updatedAtMs: 1766060400000,
      isActive: true,
    ),
    CommandPaletteSessionEntry(
      id: 'sess-2',
      title: '排查远程主机 WebSocket 重连延迟',
      workspaceName: 'grassbag / net',
      updatedAtMs: 1766059800000,
      isRunning: true,
    ),
    CommandPaletteSessionEntry(
      id: 'sess-3',
      title: '工作区全文检索与高亮定位方案',
      workspaceName: 'grassbag / search',
      updatedAtMs: 1766054000000,
      hasPendingApproval: true,
    ),
    CommandPaletteSessionEntry(
      id: 'sess-4',
      title: '移动端 390pt 窄屏排版回归校验',
      workspaceName: 'grassbag / ui',
      updatedAtMs: 1766040000000,
      isPinned: true,
    ),
    CommandPaletteSessionEntry(
      id: 'sess-temp',
      title: '不该出现在持久化列表的临时会话',
      workspaceName: 'ephemeral',
      updatedAtMs: 1766070000000,
      isTemporary: true,
    ),
  ];
}

List<CommandPaletteFileEntry> _sampleFiles() {
  return const [
    CommandPaletteFileEntry(
      path: 'app/lib/ui/command/command_palette_sheet.dart',
      name: 'command_palette_sheet.dart',
    ),
    CommandPaletteFileEntry(
      path: 'app/lib/ui/command/command_palette_registry.dart',
      name: 'command_palette_registry.dart',
    ),
    CommandPaletteFileEntry(
      path: 'app/lib/ui/command/command_palette_shortcut.dart',
      name: 'command_palette_shortcut.dart',
    ),
    CommandPaletteFileEntry(
      path: 'app/lib/theme/grassbag_glass.dart',
      name: 'grassbag_glass.dart',
    ),
    CommandPaletteFileEntry(
      path: 'docs/architecture/command-palette.md',
      name: 'command-palette.md',
    ),
  ];
}

CommandPaletteRegistry _buildSampleRegistry({
  CommandPaletteCapabilities capabilities = const CommandPaletteCapabilities(),
  CommandPaletteCallbacks callbacks = const CommandPaletteCallbacks(),
  bool isApplePlatform = true,
}) {
  return CommandPaletteRegistry(
    items: CommandPaletteRegistry.buildDefaultItems(
      capabilities: capabilities,
      callbacks: callbacks,
      sessions: _sampleSessions(),
      files: _sampleFiles(),
      isApplePlatform: isApplePlatform,
    ),
  );
}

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

Widget _buildPreviewBackdrop(GrassBagTokens t, {required bool isCompact}) {
  final bubbleColor = t.isDark
      ? t.cardSolid.withValues(alpha: 0.78)
      : Colors.white.withValues(alpha: 0.78);
  return Stack(
    fit: StackFit.expand,
    children: [
      const GrassBagCanvasBackground(),
      Positioned.fill(
        child: Padding(
          padding: EdgeInsets.all(isCompact ? 14 : 28),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  GrassBagFresnelGlassSurface(
                    isPill: true,
                    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(CupertinoIcons.sparkles, size: 13, color: t.primary),
                        const SizedBox(width: 6),
                        Text(
                          'GrassBag 工作台',
                          style: TextStyle(
                            fontSize: 12.5,
                            fontWeight: FontWeight.w600,
                            color: t.text,
                          ),
                        ),
                      ],
                    ),
                  ),
                  const Spacer(),
                  if (!isCompact)
                    GrassBagFresnelGlassSurface(
                      isPill: true,
                      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                      child: Text(
                        '⌘K 快捷命令',
                        style: TextStyle(fontSize: 11.5, color: t.text2),
                      ),
                    ),
                ],
              ),
              const SizedBox(height: 20),
              Align(
                alignment: Alignment.centerRight,
                child: Container(
                  width: isCompact ? 240 : 380,
                  padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                  decoration: BoxDecoration(
                    color: t.userBubble,
                    borderRadius: BorderRadius.circular(16),
                  ),
                  child: Text(
                    '帮我对比一下全局命令面板的浅色与深色液态玻璃层次，以及 390pt 手机端适配。',
                    style: TextStyle(fontSize: 13, color: t.text, height: 1.4),
                  ),
                ),
              ),
              const SizedBox(height: 14),
              Container(
                padding: const EdgeInsets.all(14),
                decoration: BoxDecoration(
                  color: bubbleColor,
                  borderRadius: BorderRadius.circular(16),
                  border: Border.all(color: t.sep, width: 0.5),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '命令面板架构总览',
                      style: TextStyle(
                        fontSize: 13.5,
                        fontWeight: FontWeight.w600,
                        color: t.text,
                      ),
                    ),
                    const SizedBox(height: 6),
                    Text(
                      '采用纯 Dart 内核无关注册表 + 能力矩阵动态裁剪，支持中英文、拼音首字母与文件路径模糊跳转。',
                      style: TextStyle(fontSize: 12.5, color: t.text2, height: 1.45),
                    ),
                  ],
                ),
              ),
              const Spacer(),
              Container(
                height: 44,
                decoration: BoxDecoration(
                  color: bubbleColor,
                  borderRadius: BorderRadius.circular(22),
                  border: Border.all(color: t.sep, width: 0.5),
                ),
                padding: const EdgeInsets.symmetric(horizontal: 16),
                alignment: Alignment.centerLeft,
                child: Text(
                  '输入消息，或按 ⌘K 唤起快捷命令…',
                  style: TextStyle(fontSize: 13, color: t.text3),
                ),
              ),
            ],
          ),
        ),
      ),
      Positioned.fill(
        child: ColoredBox(
          color: t.isDark
              ? const Color(0x46070B14)
              : const Color(0x1C0E1E32),
        ),
      ),
    ],
  );
}

Future<void> _pumpVisualScene(
  WidgetTester tester, {
  required Brightness brightness,
  required Size logicalSize,
  required GlobalKey boundaryKey,
  required CommandPaletteCapabilities capabilities,
  String initialQuery = '',
  CommandPaletteFilterTab initialFilterTab = CommandPaletteFilterTab.all,
  int initialSelectedIndex = 0,
}) async {
  tester.view.devicePixelRatio = 2.0;
  tester.view.physicalSize = Size(
    logicalSize.width * 2.0,
    logicalSize.height * 2.0,
  );
  addTearDown(() {
    tester.view.resetPhysicalSize();
    tester.view.resetDevicePixelRatio();
  });

  final tokens = GrassBagTokens.resolve(GrassBagAccent.teal, brightness);
  final baseTheme = tokens.toMaterialTheme();
  final theme = baseTheme.copyWith(
    textTheme: baseTheme.textTheme.apply(
      fontFamily: 'Roboto',
      fontFamilyFallback: _kFallbackFamilies,
    ),
  );
  final isCompact = logicalSize.width < 600;
  final registry = _buildSampleRegistry(
    capabilities: capabilities,
    isApplePlatform: true,
  );

  await tester.pumpWidget(
    GrassBagGlassTierScope(
      tier: GrassBagGlassTier.liquid,
      child: MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: theme,
        darkTheme: theme,
        themeMode: brightness == Brightness.dark ? ThemeMode.dark : ThemeMode.light,
        home: RepaintBoundary(
          key: boundaryKey,
          child: Scaffold(
            backgroundColor: Colors.transparent,
            body: Stack(
              fit: StackFit.expand,
              children: [
                _buildPreviewBackdrop(tokens, isCompact: isCompact),
                Align(
                  alignment: Alignment.topCenter,
                  child: Padding(
                    padding: EdgeInsets.fromLTRB(
                      isCompact ? 12 : 24,
                      isCompact ? 26 : 54,
                      isCompact ? 12 : 24,
                      isCompact ? 18 : 28,
                    ),
                    child: ConstrainedBox(
                      constraints: BoxConstraints(
                        maxWidth: isCompact ? logicalSize.width - 24 : 620,
                        maxHeight: isCompact ? logicalSize.height - 56 : 536,
                      ),
                      child: CommandPalettePanel(
                        registry: registry,
                        capabilities: capabilities,
                        isApplePlatform: true,
                        initialQuery: initialQuery,
                        initialFilterTab: initialFilterTab,
                        initialSelectedIndex: initialSelectedIndex,
                        autofocus: false,
                      ),
                    ),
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

void main() {
  group('Kernel decoupling invariant', () {
    test('lib/ui/command/** contains zero kernel-specific literals', () {
      final dir = Directory('lib/ui/command');
      expect(dir.existsSync(), isTrue);
      final forbidden = RegExp(r'dsh|cordis|schemastery', caseSensitive: false);
      final files = dir
          .listSync(recursive: true)
          .whereType<File>()
          .where((f) => f.path.endsWith('.dart'));
      expect(files, isNotEmpty);
      for (final file in files) {
        final content = file.readAsStringSync();
        expect(
          forbidden.hasMatch(content),
          isFalse,
          reason: '${file.path} must remain 100% kernel-agnostic',
        );
      }
    });
  });

  group('CommandPaletteFuzzyMatcher & CommandPaletteRegistry', () {
    test('matches Chinese, English, path subsequences, and pinyin initials with highlight spans', () {
      // Exact Chinese & Pinyin initials
      final pinyinNewChat = CommandPaletteFuzzyMatcher.matchText('新建对话', 'xjdh');
      expect(pinyinNewChat, isNotNull);
      expect(pinyinNewChat!.highlights, [(start: 0, end: 4)]);

      final pinyinTerminal = CommandPaletteFuzzyMatcher.matchText('打开终端', 'zd');
      expect(pinyinTerminal, isNotNull);
      expect(pinyinTerminal!.highlights, [(start: 2, end: 4)]);

      final pinyinWorkspace = CommandPaletteFuzzyMatcher.matchText('工作区搜索', 'gzq');
      expect(pinyinWorkspace, isNotNull);
      expect(pinyinWorkspace!.highlights, [(start: 0, end: 3)]);

      // Subsequence fuzzy path match with boundary preference
      final pathMatch = CommandPaletteFuzzyMatcher.matchText(
        'command_palette_registry.dart',
        'cpr',
      );
      expect(pathMatch, isNotNull);
      expect(pathMatch!.highlights, isNotEmpty);
      expect(pathMatch.highlights.first.start, 0);
      for (final span in pathMatch.highlights) {
        expect(span.start, greaterThanOrEqualTo(0));
        expect(span.end, lessThanOrEqualTo('command_palette_registry.dart'.length));
        expect(span.start, lessThan(span.end));
      }

      // Non-matching query returns null
      expect(CommandPaletteFuzzyMatcher.matchText('打开终端', 'zzzz'), isNull);
    });

    test('organizes all 4 sections and sorts recent sessions by activity', () {
      final registry = _buildSampleRegistry();
      final groups = registry.query(
        capabilities: const CommandPaletteCapabilities(),
      );
      expect(
        groups.map((g) => g.section).toList(),
        [
          CommandPaletteSection.quickActions,
          CommandPaletteSection.recentSessions,
          CommandPaletteSection.workspaceFiles,
          CommandPaletteSection.featureCenters,
        ],
      );

      final sessionGroup = groups.firstWhere(
        (g) => g.section == CommandPaletteSection.recentSessions,
      );
      // Temporary session must never appear in persistent recent sessions.
      expect(
        sessionGroup.matches.any((m) => m.item.id == 'session:sess-temp'),
        isFalse,
      );
      // Active session comes first, followed by pending approval, then most recent timestamp.
      expect(sessionGroup.matches.first.item.id, 'session:sess-1');
      expect(sessionGroup.matches[1].item.id, 'session:sess-3');
      expect(sessionGroup.matches[2].item.id, 'session:sess-2');
    });

    test('filters commands dynamically from KernelCapabilities', () {
      final minimalCaps = CommandPaletteCapabilities.fromKernel(
        const KernelCapabilities.minimal(),
        supportsTerminal: false,
      );
      final registry = _buildSampleRegistry(capabilities: minimalCaps);
      final allIds = registry
          .query(capabilities: minimalCaps, emptyAllSectionLimit: 20)
          .expand((g) => g.matches)
          .map((m) => m.item.id)
          .toSet();

      expect(allIds.contains('action:new-chat'), isTrue);
      expect(allIds.contains('action:open-settings'), isTrue);
      expect(allIds.contains('action:open-terminal'), isFalse);
      expect(allIds.contains('action:workspace-search'), isFalse);
      expect(allIds.contains('feature:schedules'), isFalse);
      expect(allIds.contains('feature:subagents'), isFalse);
      expect(allIds.contains('feature:plugins'), isFalse);

      final fullCaps = CommandPaletteCapabilities.fromKernel(
        const KernelCapabilities.full(),
      );
      final fullRegistry = _buildSampleRegistry(capabilities: fullCaps);
      final fullIds = fullRegistry
          .query(capabilities: fullCaps, emptyAllSectionLimit: 20)
          .expand((g) => g.matches)
          .map((m) => m.item.id)
          .toSet();
      expect(fullIds.contains('action:open-terminal'), isTrue);
      expect(fullIds.contains('action:workspace-search'), isTrue);
      expect(fullIds.contains('feature:schedules'), isTrue);
      expect(fullIds.contains('feature:subagents'), isTrue);
      expect(fullIds.contains('feature:plugins'), isTrue);
    });

    test('enforces temporary-chat zero-leak guard for export commands and usage history', () {
      const tempCaps = CommandPaletteCapabilities(isTemporaryChat: true);
      final registry = _buildSampleRegistry(capabilities: tempCaps);
      final ids = registry
          .query(capabilities: tempCaps, emptyAllSectionLimit: 20)
          .expand((g) => g.matches)
          .map((m) => m.item.id)
          .toSet();

      // Disk-writing export command must be hidden in temporary chat.
      expect(ids.contains('action:export-markdown'), isFalse);
      // Exiting temporary chat remains available.
      expect(ids.contains('action:toggle-temporary-chat'), isTrue);

      // Usage history must NOT be recorded while in temporary chat.
      final newChatItem = registry.items.firstWhere((i) => i.id == 'action:new-chat');
      registry.recordUsage(newChatItem, capabilities: tempCaps);
      expect(registry.recentCommandIds, isEmpty);

      // Normal mode records non-ephemeral commands, but never ephemeral commands.
      const normalCaps = CommandPaletteCapabilities(isTemporaryChat: false);
      final tempToggleItem =
          registry.items.firstWhere((i) => i.id == 'action:toggle-temporary-chat');
      registry.recordUsage(tempToggleItem, capabilities: normalCaps);
      expect(registry.recentCommandIds, isEmpty);

      registry.recordUsage(newChatItem, capabilities: normalCaps);
      expect(registry.recentCommandIds, ['action:new-chat']);
    });

    test('flattenWorkspaceFileNodes flattens nested dirs and deduplicates paths', () {
      const tree = [
        WorkspaceFileNode(
          name: 'lib',
          path: 'app/lib',
          isDir: true,
          children: [
            WorkspaceFileNode(
              name: 'main.dart',
              path: 'app/lib/main.dart',
              isDir: false,
            ),
            WorkspaceFileNode(
              name: 'command',
              path: 'app/lib/ui/command',
              isDir: true,
              children: [
                WorkspaceFileNode(
                  name: 'command_palette_sheet.dart',
                  path: 'app/lib/ui/command/command_palette_sheet.dart',
                  isDir: false,
                ),
                WorkspaceFileNode(
                  name: 'command_palette_sheet.dart',
                  path: 'app/lib/ui/command/command_palette_sheet.dart',
                  isDir: false,
                ),
              ],
            ),
          ],
        ),
      ];
      final flat = flattenWorkspaceFileNodes(tree);
      expect(flat.map((f) => f.path).toList(), [
        'app/lib/main.dart',
        'app/lib/ui/command/command_palette_sheet.dart',
      ]);
    });
  });

  group('CommandPalettePanel & CommandPaletteShortcutHost widget interactions', () {
    testWidgets('supports arrow navigation, Tab filter switching, Enter execution, and ESC close', (
      tester,
    ) async {
      final executed = <String>[];
      var closed = false;
      final registry = _buildSampleRegistry(
        callbacks: CommandPaletteCallbacks(
          onNewChat: () => executed.add('new-chat'),
          onToggleTemporaryChat: () => executed.add('temp-chat'),
          onOpenTerminal: () => executed.add('terminal'),
        ),
      );

      final tokens = GrassBagTokens.resolve(GrassBagAccent.teal, Brightness.light);
      await tester.pumpWidget(
        MaterialApp(
          theme: tokens.toMaterialTheme(),
          home: Scaffold(
            body: Center(
              child: SizedBox(
                width: 600,
                height: 500,
                child: CommandPalettePanel(
                  registry: registry,
                  capabilities: const CommandPaletteCapabilities(),
                  onClose: () => closed = true,
                  onSelectItem: (item) => item.onExecute?.call(),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Move down twice: index 0 (new-chat) -> 1 (temp-chat) -> 2 (terminal)
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pump();
      expect(executed, ['terminal']);

      // Move back up once -> index 1 (temp-chat)
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pump();
      expect(executed, ['terminal', 'temp-chat']);

      // Press Tab to switch from 全部 -> 操作 -> 会话
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pumpAndSettle();
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pumpAndSettle();
      expect(find.text('近期会话'), findsOneWidget);
      expect(find.text('快捷操作'), findsNothing);

      // Press Escape to close
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump();
      expect(closed, isTrue);
    });

    testWidgets('⌘K on macOS and Ctrl+K on non-Apple toggle palette idempotently without stacking', (
      tester,
    ) async {
      Future<void> verifyShortcut({
        required bool isApple,
        required LogicalKeyboardKey modifierKey,
      }) async {
        final navKey = GlobalKey<NavigatorState>();
        final controller = CommandPaletteController();
        final registry = _buildSampleRegistry();
        final tokens = GrassBagTokens.resolve(GrassBagAccent.teal, Brightness.light);

        await tester.pumpWidget(
          ProviderScope(
            child: MaterialApp(
              navigatorKey: navKey,
              theme: tokens.toMaterialTheme(),
              builder: (context, child) {
                return CommandPaletteShortcutHost(
                  navigatorKey: navKey,
                  controller: controller,
                  isApplePlatformOverride: isApple,
                  snapshotBuilder: (_, __) => (
                    registry: registry,
                    capabilities: const CommandPaletteCapabilities(),
                  ),
                  child: child ?? const SizedBox.shrink(),
                );
              },
              home: const Scaffold(
                body: Center(
                  child: TextField(
                    autofocus: true,
                    decoration: InputDecoration(hintText: 'Main Composer'),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(controller.isOpen, isFalse);
        expect(find.byType(CommandPalettePanel), findsNothing);

        // Press shortcut to open
        await tester.sendKeyDownEvent(modifierKey);
        await tester.sendKeyDownEvent(LogicalKeyboardKey.keyK);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.keyK);
        await tester.sendKeyUpEvent(modifierKey);
        await tester.pumpAndSettle();

        expect(controller.isOpen, isTrue);
        expect(find.byType(CommandPalettePanel), findsOneWidget);

        // Calling open() while already open must be idempotent (never stack dialogs)
        controller.open();
        await tester.pumpAndSettle();
        expect(find.byType(CommandPalettePanel), findsOneWidget);

        // Press shortcut again to close idempotently
        await tester.sendKeyDownEvent(modifierKey);
        await tester.sendKeyDownEvent(LogicalKeyboardKey.keyK);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.keyK);
        await tester.sendKeyUpEvent(modifierKey);
        await tester.pumpAndSettle();

        expect(controller.isOpen, isFalse);
        expect(find.byType(CommandPalettePanel), findsNothing);
      }

      await verifyShortcut(
        isApple: true,
        modifierKey: LogicalKeyboardKey.metaLeft,
      );
      await verifyShortcut(
        isApple: false,
        modifierKey: LogicalKeyboardKey.controlLeft,
      );
    });

    testWidgets('temporary chat displays isolation badge and hides disk export command', (
      tester,
    ) async {
      const caps = CommandPaletteCapabilities(isTemporaryChat: true);
      final registry = _buildSampleRegistry(capabilities: caps);
      final tokens = GrassBagTokens.resolve(GrassBagAccent.teal, Brightness.dark);

      await tester.pumpWidget(
        MaterialApp(
          theme: tokens.toMaterialTheme(),
          home: Scaffold(
            body: Center(
              child: SizedBox(
                width: 600,
                height: 500,
                child: CommandPalettePanel(
                  registry: registry,
                  capabilities: caps,
                  autofocus: false,
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('临时会话'), findsOneWidget);
      expect(find.text('临时会话 · 不写入历史'), findsOneWidget);
      expect(find.text('导出 Markdown'), findsNothing);
    });
  });

  group('Real-font 2x Liquid Glass visual render verification', () {
    setUpAll(() async {
      TestWidgetsFlutterBinding.ensureInitialized();
      await _loadRealMacOsFontsIfPresent();
    });

    testWidgets('renders desktop light/dark and 390pt mobile states cleanly with zero overflow', (
      tester,
    ) async {
      final captureDir = Platform.environment['COMMAND_PALETTE_CAPTURE_DIR'] ?? '';

      // 1. Desktop Light — default overview
      final desktopLightDefaultKey = GlobalKey();
      await _pumpVisualScene(
        tester,
        brightness: Brightness.light,
        logicalSize: const Size(740, 650),
        boundaryKey: desktopLightDefaultKey,
        capabilities: const CommandPaletteCapabilities(isDarkTheme: false),
      );
      expect(tester.takeException(), isNull);
      expect(find.text('快捷操作'), findsOneWidget);
      expect(find.text('新建对话'), findsOneWidget);
      if (captureDir.isNotEmpty) {
        await _captureBoundaryPng(
          tester,
          desktopLightDefaultKey,
          '$captureDir/desktop_light_default.png',
        );
      }

      // 2. Desktop Light — fuzzy search + highlight state
      final desktopLightSearchKey = GlobalKey();
      await _pumpVisualScene(
        tester,
        brightness: Brightness.light,
        logicalSize: const Size(740, 650),
        boundaryKey: desktopLightSearchKey,
        capabilities: const CommandPaletteCapabilities(isDarkTheme: false),
        initialQuery: 'cmd',
        initialSelectedIndex: 0,
      );
      expect(tester.takeException(), isNull);
      expect(find.text('工作区文件'), findsOneWidget);
      if (captureDir.isNotEmpty) {
        await _captureBoundaryPng(
          tester,
          desktopLightSearchKey,
          '$captureDir/desktop_light_search.png',
        );
      }

      // 3. Desktop Dark — keyboard selection state
      final desktopDarkSelectedKey = GlobalKey();
      await _pumpVisualScene(
        tester,
        brightness: Brightness.dark,
        logicalSize: const Size(740, 650),
        boundaryKey: desktopDarkSelectedKey,
        capabilities: const CommandPaletteCapabilities(isDarkTheme: true),
        initialSelectedIndex: 2,
      );
      expect(tester.takeException(), isNull);
      expect(find.text('打开终端'), findsOneWidget);
      if (captureDir.isNotEmpty) {
        await _captureBoundaryPng(
          tester,
          desktopDarkSelectedKey,
          '$captureDir/desktop_dark_selected.png',
        );
      }

      // 4. Desktop Dark — temporary chat zero-leak isolation state
      final desktopDarkTempKey = GlobalKey();
      await _pumpVisualScene(
        tester,
        brightness: Brightness.dark,
        logicalSize: const Size(740, 650),
        boundaryKey: desktopDarkTempKey,
        capabilities: const CommandPaletteCapabilities(
          isDarkTheme: true,
          isTemporaryChat: true,
        ),
        initialSelectedIndex: 1,
      );
      expect(tester.takeException(), isNull);
      expect(find.text('临时会话'), findsOneWidget);
      expect(find.text('导出 Markdown'), findsNothing);
      if (captureDir.isNotEmpty) {
        await _captureBoundaryPng(
          tester,
          desktopDarkTempKey,
          '$captureDir/desktop_dark_temp.png',
        );
      }

      // 5. Mobile 390pt Light — compact populated layout
      final mobileLightKey = GlobalKey();
      await _pumpVisualScene(
        tester,
        brightness: Brightness.light,
        logicalSize: const Size(390, 660),
        boundaryKey: mobileLightKey,
        capabilities: const CommandPaletteCapabilities(isDarkTheme: false),
      );
      expect(tester.takeException(), isNull);
      if (captureDir.isNotEmpty) {
        await _captureBoundaryPng(
          tester,
          mobileLightKey,
          '$captureDir/mobile_light.png',
        );
      }

      // 6. Mobile 390pt Dark — files filter + path highlight
      final mobileDarkFilesKey = GlobalKey();
      await _pumpVisualScene(
        tester,
        brightness: Brightness.dark,
        logicalSize: const Size(390, 660),
        boundaryKey: mobileDarkFilesKey,
        capabilities: const CommandPaletteCapabilities(isDarkTheme: true),
        initialFilterTab: CommandPaletteFilterTab.files,
        initialQuery: 'palette',
      );
      expect(tester.takeException(), isNull);
      if (captureDir.isNotEmpty) {
        await _captureBoundaryPng(
          tester,
          mobileDarkFilesKey,
          '$captureDir/mobile_dark_files.png',
        );
      }

      // 7. Mobile 390pt Light — Liquid Glass empty state
      final mobileEmptyKey = GlobalKey();
      await _pumpVisualScene(
        tester,
        brightness: Brightness.light,
        logicalSize: const Size(390, 660),
        boundaryKey: mobileEmptyKey,
        capabilities: const CommandPaletteCapabilities(isDarkTheme: false),
        initialQuery: '不存在的命令xyz',
      );
      expect(tester.takeException(), isNull);
      expect(find.text('未找到匹配项'), findsOneWidget);
      expect(find.text('清空筛选'), findsOneWidget);
      if (captureDir.isNotEmpty) {
        await _captureBoundaryPng(
          tester,
          mobileEmptyKey,
          '$captureDir/mobile_empty.png',
        );
      }
    });
  });
}
