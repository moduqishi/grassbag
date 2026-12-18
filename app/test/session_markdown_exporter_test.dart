import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gbridge_client/gbridge_client.dart';
import 'package:grassbag/services/session_markdown_exporter.dart';
import 'package:grassbag/state/app_state.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui/detail/session_detail_page.dart';
import 'package:shared_preferences/shared_preferences.dart';

bool _screenshotFontsLoaded = false;

Future<void> _loadScreenshotFontsIfNeeded() async {
  final dir = Platform.environment['GB_SCREENSHOT_DIR'];
  if (dir == null || dir.trim().isEmpty || _screenshotFontsLoaded) return;
  _screenshotFontsLoaded = true;

  Future<void> tryLoad(String family, List<String> paths) async {
    final loader = FontLoader(family);
    var added = false;
    for (final p in paths) {
      final f = File(p);
      if (f.existsSync()) {
        final bytes = await f.readAsBytes();
        loader.addFont(Future.value(ByteData.sublistView(bytes)));
        added = true;
        break;
      }
    }
    if (added) await loader.load();
  }

  const cjkCandidates = [
    '/Applications/SenPlayer.app/Contents/Resources/PingFangSC-Regular.otf',
    '/System/Library/Fonts/Supplemental/Arial Unicode.ttf',
  ];
  for (final family in [
    'Roboto',
    '.SF UI Text',
    '.SF UI Display',
    'CupertinoSystemText',
    'CupertinoSystemDisplay',
    'PingFang SC',
    'SF Mono',
    'monospace',
  ]) {
    await tryLoad(family, cjkCandidates);
  }
  await tryLoad('packages/cupertino_icons/CupertinoIcons', [
    '/Users/cake/.pub-cache/hosted/pub.dev/cupertino_icons-1.0.9/assets/CupertinoIcons.ttf',
  ]);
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
    await File('${outDir.path}/$filename').writeAsBytes(data.buffer.asUint8List());
  });
}

void main() {
  group('SessionMarkdownExporter pure Dart unit tests', () {
    test('renders standard multi-turn conversation with metadata, prose, deliverables, and usage', () {
      final turns = <NormalizedTurn>[
        const NormalizedTurn(
          turnId: 'turn-1',
          userMessage: NormalizedUserMessage(
            id: 'u-1',
            text: '帮我重构导出服务并补齐单测。',
            createdAt: 1734521400000,
            attachments: [
              {'name': 'spec.md'},
            ],
            references: [
              {'path': 'app/lib/ui/detail/session_detail_page.dart'},
            ],
          ),
          steps: [
            ReasoningStep(
              id: 'narration-1',
              role: 'prose',
              text: '先检查现有会话模型。',
              collapsedPreview: '先检查现有会话模型。',
            ),
            NoticeStep(level: 'info', text: '已加载 2 个工作区文件'),
          ],
          assistantText: '已完成 `SessionMarkdownExporter` 初版设计。',
          deliverables: [
            {
              'path': 'app/lib/services/session_markdown_exporter.dart',
              'summary': '纯 Dart 导出服务',
            },
          ],
          usage: TurnUsage(
            inputTokens: 1200,
            outputTokens: 340,
            cacheReadTokens: 800,
            durationMs: 1450,
          ),
        ),
        const NormalizedTurn(
          turnId: 'turn-2',
          isSteer: true,
          status: 'cancelled',
          userMessage: NormalizedUserMessage(
            id: 'u-2',
            text: '顺便补充临时聊天零落盘守卫。',
          ),
          assistantText: '已为临时聊天强制开启剪贴板只读模式。',
          errorCode: 'E_CANCEL',
          errorMessage: '用户主动中止',
        ),
      ];

      final result = SessionMarkdownExporter.export(
        title: 'Markdown 导出功能开发',
        turns: turns,
        exportedAt: DateTime.utc(2026, 12, 18, 11, 30, 0),
        sessionId: 'sess-1001',
        workspaceName: 'grassbag',
        modelName: 'deepseek-reasoner',
      );

      expect(result.isTemporaryChat, isFalse);
      expect(result.allowDiskWrite, isTrue);
      expect(result.allowHistoryCache, isTrue);
      expect(result.deliveryMode, SessionExportDeliveryMode.fileOrClipboard);
      expect(result.suggestedFilename, 'Markdown_导出功能开发.md');
      expect(result.turnCount, 2);
      expect(result.isEmpty, isFalse);
      expect(result.privacyNotice, isNull);
      expect(() => result.assertDiskWriteAllowed(), returnsNormally);

      final md = result.markdown;
      expect(md, contains('# Markdown 导出功能开发'));
      expect(md, contains('- **导出时间**：2026-12-18 11:30:00 UTC'));
      expect(md, contains('- **会话模式**：普通会话'));
      expect(md, contains('- **工作区**：grassbag'));
      expect(md, contains('- **模型**：`deepseek-reasoner`'));
      expect(md, contains('- **会话 ID**：`sess-1001`'));
      expect(md, contains('- **对话轮次**：2 轮'));
      expect(md, contains('## 第 1 轮'));
      expect(md, contains('### 用户'));
      expect(md, contains('帮我重构导出服务并补齐单测。'));
      expect(md, contains('> 附件：`spec.md`'));
      expect(md, contains('> 引用：`app/lib/ui/detail/session_detail_page.dart`'));
      expect(md, contains('### 助手'));
      expect(md, contains('先检查现有会话模型。'));
      expect(md, contains('已完成 `SessionMarkdownExporter` 初版设计。'));
      expect(md, contains('> **提示**：已加载 2 个工作区文件'));
      expect(md, contains('#### 产出文件'));
      expect(md, contains('`app/lib/services/session_markdown_exporter.dart`：纯 Dart 导出服务'));
      expect(md, contains('_用量：输入 1200 tokens · 输出 340 tokens · 缓存命中 800 tokens · 耗时 1.45s_'));
      expect(md, contains('## 第 2 轮（插话 · 已取消）'));
      expect(md, contains('> **错误**：`E_CANCEL` 用户主动中止'));
    });

    test('adapts code fences dynamically when content contains triple or quadruple backticks', () {
      expect(SessionMarkdownExporter.safeCodeFence('plain text'), '```');
      expect(SessionMarkdownExporter.safeCodeFence('inline `code`'), '```');
      expect(SessionMarkdownExporter.safeCodeFence('```dart\nprint(1);\n```'), '````');
      expect(SessionMarkdownExporter.safeCodeFence('````md\n```js\n```\n````'), '`````');

      const nestedSample = '外层文本\n```dart\nvoid main() => print("hi");\n```\n结束';
      final wrapped = SessionMarkdownExporter.wrapCodeBlock(nestedSample, language: 'markdown');
      expect(wrapped.startsWith('````markdown\n'), isTrue);
      expect(wrapped.endsWith('\n````'), isTrue);
      expect(wrapped, contains(nestedSample));

      // Safe inline code escaping
      expect(SessionMarkdownExporter.safeInlineCode('a`b'), '``a`b``');
      expect(SessionMarkdownExporter.safeInlineCode('`lead`'), '`` `lead` ``');

      // Tool summary containing triple backticks uses quadruple fence in exported markdown
      final toolResult = SessionMarkdownExporter.export(
        title: '嵌套围栏测试',
        exportedAt: DateTime.utc(2026, 12, 18, 12, 0, 0),
        turns: const [
          NormalizedTurn(
            turnId: 't-fence',
            userMessage: NormalizedUserMessage(
              id: 'u-fence',
              text: '这里有一段未闭合代码块：\n```python\nprint("hello")',
            ),
            steps: [
              ToolStep(
                callId: 'call-1',
                name: 'read_file',
                title: '读取 README.md',
                status: 'ok',
                summary: '示例：\n```bash\nflutter test\n```',
              ),
            ],
            assistantText: '已修复嵌套代码块转义。',
          ),
        ],
      );

      final md = toolResult.markdown;
      // Unclosed user fence is auto-closed before assistant section
      expect(md, contains('```python\nprint("hello")\n```'));
      // Tool summary containing ``` is wrapped in ````text ... ````
      expect(md, contains('````text\n示例：\n```bash\nflutter test\n```\n````'));
    });

    test('handles empty session cleanly for both normal and temporary chats', () {
      final normalEmpty = SessionMarkdownExporter.export(
        title: '   ',
        turns: const [],
        exportedAt: DateTime.utc(2026, 12, 18, 12, 0, 0),
      );
      expect(normalEmpty.isEmpty, isTrue);
      expect(normalEmpty.turnCount, 0);
      expect(normalEmpty.markdown, contains('# 未命名对话'));
      expect(normalEmpty.markdown, contains('- **对话轮次**：0 轮'));
      expect(normalEmpty.markdown, contains('_当前会话暂无对话内容。_'));
      expect(normalEmpty.suggestedFilename, '未命名对话.md');

      final tempEmpty = SessionMarkdownExporter.export(
        title: '',
        turns: const [],
        exportedAt: DateTime.utc(2026, 12, 18, 12, 0, 0),
        options: const SessionMarkdownExportOptions(isTemporaryChat: true),
      );
      expect(tempEmpty.isEmpty, isTrue);
      expect(tempEmpty.isTemporaryChat, isTrue);
      expect(tempEmpty.allowDiskWrite, isFalse);
      expect(tempEmpty.suggestedFilename, isNull);
      expect(tempEmpty.markdown, contains('# 临时聊天'));
      expect(tempEmpty.markdown, contains(SessionMarkdownExporter.temporaryChatPrivacyNotice));
      expect(tempEmpty.markdown, contains('_当前会话暂无对话内容。_'));
    });

    test('toggles includeThinking and safely folds reasoning inside <details>', () {
      const turns = [
        NormalizedTurn(
          turnId: 't-think',
          userMessage: NormalizedUserMessage(id: 'u-1', text: '解释围栏算法'),
          steps: [
            ReasoningStep(
              id: 'r-1',
              text: '先统计连续反引号数量。\n注意防御 </details> 注入与未闭合围栏：\n```dart\nvar x = 1;',
              collapsedPreview: '先统计连续反引号数量',
            ),
            ReasoningStep(
              id: 'narration-2',
              role: 'prose',
              text: '中间过渡说明文字。',
              collapsedPreview: '中间过渡说明文字',
            ),
          ],
          assistantText: '最终回答内容。',
        ),
      ];

      final withoutThinking = SessionMarkdownExporter.export(
        title: '思考链开关测试',
        turns: turns,
        exportedAt: DateTime.utc(2026, 12, 18, 12, 0, 0),
        options: const SessionMarkdownExportOptions(includeThinking: false),
      );
      expect(withoutThinking.markdown, isNot(contains('<details>')));
      expect(withoutThinking.markdown, isNot(contains('先统计连续反引号数量')));
      // Intermediate prose remains visible even when thinking is disabled
      expect(withoutThinking.markdown, contains('中间过渡说明文字。'));
      expect(withoutThinking.markdown, contains('最终回答内容。'));

      final withThinking = SessionMarkdownExporter.export(
        title: '思考链开关测试',
        turns: turns,
        exportedAt: DateTime.utc(2026, 12, 18, 12, 0, 0),
        options: const SessionMarkdownExportOptions(includeThinking: true),
      );
      expect(withThinking.markdown, contains('<details>\n<summary>思考过程</summary>'));
      expect(withThinking.markdown, contains('先统计连续反引号数量。'));
      // Embedded </details> escaped so outer <details> remains intact
      expect(withThinking.markdown, contains('&lt;/details&gt;'));
      // Unclosed code fence inside thinking is closed before </details>
      expect(withThinking.markdown, contains('```dart\nvar x = 1;\n```\n\n</details>'));
    });

    test('renders tool call summaries with truncation and GFM file changes table', () {
      final verboseOutput = List.filled(80, 'log-line-12345').join('\n');
      final result = SessionMarkdownExporter.export(
        title: '工具与变更摘要',
        exportedAt: DateTime.utc(2026, 12, 18, 12, 0, 0),
        options: const SessionMarkdownExportOptions(maxToolSummaryChars: 80),
        turns: [
          NormalizedTurn(
            turnId: 't-tools',
            userMessage: const NormalizedUserMessage(id: 'u-1', text: '运行测试'),
            steps: [
              ToolStep(
                callId: 'c-1',
                name: 'run_command',
                title: '执行单元测试',
                status: 'ok',
                durationMs: 420,
                summary: verboseOutput,
              ),
              const ToolStep(
                callId: 'c-2',
                name: 'apply_patch',
                title: '写入补丁',
                status: 'error',
                durationMs: 1250,
                summary: 'patch failed at line 42',
              ),
              const ToolStep(
                callId: 'c-3',
                name: 'search_files',
                title: '检索文件',
                status: 'running',
              ),
            ],
            assistantText: '已完成检查。',
          ),
        ],
        fileChanges: const [
          SessionExportFileChange(
            path: 'app/lib/services/session_markdown_exporter.dart',
            added: 260,
            removed: 0,
            untracked: true,
            summary: '新增导出器 | 支持安全围栏',
          ),
          SessionExportFileChange(
            path: 'app/lib/ui/detail/session_detail_page.dart',
            previousPath: 'app/lib/ui/detail/old_detail.dart',
            added: 48,
            removed: 12,
            summary: '接入导出入口',
          ),
          SessionExportFileChange(
            path: 'assets/logo.png',
            binary: true,
          ),
        ],
      );

      final md = result.markdown;
      expect(md, contains('#### 工具调用'));
      expect(md, contains('- **执行单元测试** (`run_command`) · 状态：成功 · 420ms'));
      expect(md, contains('…（已截断，原文共 ${verboseOutput.length} 字符）'));
      expect(md, contains('- **写入补丁** (`apply_patch`) · 状态：失败 · 1.25s'));
      expect(md, contains('patch failed at line 42'));
      expect(md, contains('- **检索文件** (`search_files`) · 状态：进行中'));

      expect(md, contains('## 文件变更摘要'));
      expect(md, contains('| 文件 | 变更 | 说明 |'));
      expect(
        md,
        contains(r'| `app/lib/services/session_markdown_exporter.dart` | +260 / -0 | 新增导出器 \| 支持安全围栏 |'),
      );
      expect(
        md,
        contains('| `app/lib/ui/detail/old_detail.dart` -> `app/lib/ui/detail/session_detail_page.dart` | +48 / -12 | 接入导出入口 |'),
      );
      expect(md, contains('| `assets/logo.png` | 二进制文件 | 已修改 |'));
    });

    test('enforces temporary chat zero-disk-persistence guard strictly', () {
      final result = SessionMarkdownExporter.export(
        title: '机密临时讨论',
        exportedAt: DateTime.utc(2026, 12, 18, 12, 0, 0),
        sessionId: 'ephemeral-secret-id',
        workspaceName: 'private-company-repo',
        modelName: 'deepseek-chat',
        options: const SessionMarkdownExportOptions(isTemporaryChat: true),
        turns: const [
          NormalizedTurn(
            turnId: 'temp-1',
            userMessage: NormalizedUserMessage(id: 'tu-1', text: '仅内存处理的敏感内容'),
            assistantText: '不会写入本地文件或缓存。',
          ),
        ],
      );

      expect(result.isTemporaryChat, isTrue);
      expect(result.allowDiskWrite, isFalse);
      expect(result.allowHistoryCache, isFalse);
      expect(result.deliveryMode, SessionExportDeliveryMode.clipboardOnly);
      expect(result.suggestedFilename, isNull);
      expect(result.privacyNotice, SessionMarkdownExporter.temporaryChatPrivacyNotice);

      expect(
        () => result.assertDiskWriteAllowed(),
        throwsA(isA<TemporaryChatExportGuardException>()),
      );
      expect(
        () => SessionMarkdownExporter.assertDiskWriteAllowed(isTemporaryChat: true),
        throwsA(isA<TemporaryChatExportGuardException>()),
      );
      expect(
        () => SessionMarkdownExporter.assertDiskWriteAllowed(isTemporaryChat: false),
        returnsNormally,
      );

      final md = result.markdown;
      expect(md, contains('> **隐私守卫**：${SessionMarkdownExporter.temporaryChatPrivacyNotice}'));
      expect(md, contains('- **会话模式**：临时聊天（仅内存复制，不保存文件）'));
      // Must NOT leak normal workspace name or internal session ID
      expect(md, isNot(contains('private-company-repo')));
      expect(md, isNot(contains('ephemeral-secret-id')));
      expect(md, contains('仅内存处理的敏感内容'));
    });
  });

  group('SessionDetailContent export entry widget tests', () {
    late String? copiedClipboardText;

    setUp(() {
      SharedPreferences.setMockInitialValues({});
      GrassBagController.disableAutoAppUpdateCheck = true;
      copiedClipboardText = null;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'Clipboard.setData') {
          final args = call.arguments as Map<dynamic, dynamic>?;
          copiedClipboardText = args?['text']?.toString();
          return null;
        }
        if (call.method == 'Clipboard.getData') {
          return <String, dynamic>{'text': copiedClipboardText};
        }
        return null;
      });
    });

    tearDown(() {
      GrassBagController.disableAutoAppUpdateCheck = false;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(SystemChannels.platform, null);
    });

    Future<({ProviderContainer container, GrassBagController ctrl, GlobalKey key})> mountDetail(
      WidgetTester tester, {
      required bool isTemporaryChat,
      bool isTabletPane = false,
      int initialTab = 0,
    }) async {
      await tester.runAsync(_loadScreenshotFontsIfNeeded);
      tester.view.physicalSize = isTabletPane ? const Size(420 * 2, 844 * 2) : const Size(390 * 2, 844 * 2);
      tester.view.devicePixelRatio = 2.0;
      addTearDown(tester.view.reset);

      final container = ProviderContainer();
      addTearDown(container.dispose);
      final ctrl = container.read(appProvider.notifier);

      const session = ChatSessionItem(
        id: 'sess-ui-1',
        title: '实现 Markdown 会话导出',
        group: '今天',
        cwd: '/Users/demo/grassbag',
        lastModelId: 'deepseek-reasoner',
      );
      const turns = [
        NormalizedTurn(
          turnId: 'turn-ui-1',
          userMessage: NormalizedUserMessage(
            id: 'u-ui-1',
            text: '帮我把对话导出为标准 GFM Markdown。',
          ),
          steps: [
            ReasoningStep(
              id: 'r-ui-1',
              text: '需要检测嵌套三反引号并自动升级围栏。',
              collapsedPreview: '需要检测嵌套三反引号',
            ),
            ToolStep(
              callId: 't-ui-1',
              name: 'read_file',
              title: '读取 session_detail_page.dart',
              status: 'ok',
              summary: '代码片段：\n```dart\nfinal fence = "````";\n```',
              durationMs: 38,
            ),
          ],
          assistantText: '已完成纯 Dart 导出器与临时聊天零落盘守卫。',
          usage: TurnUsage(inputTokens: 640, outputTokens: 180),
        ),
      ];

      final key = GlobalKey();
      final baseTheme =
          GrassBagTokens.resolve(GrassBagAccent.teal, Brightness.light).toMaterialTheme();
      final useScreenshotFont =
          (Platform.environment['GB_SCREENSHOT_DIR'] ?? '').trim().isNotEmpty;

      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: RepaintBoundary(
            key: key,
            child: MaterialApp(
              debugShowCheckedModeBanner: false,
              theme: useScreenshotFont
                  ? baseTheme.copyWith(
                      textTheme: baseTheme.textTheme.apply(fontFamily: 'PingFang SC'),
                    )
                  : baseTheme,
              home: isTabletPane
                  ? Scaffold(
                      body: SessionDetailContent(
                        isTabletPane: true,
                        initialTab: initialTab,
                        onOpenTerminal: () {},
                        onOpenWebUi: () {},
                        onOpenHostDetail: (_) {},
                      ),
                    )
                  : SessionDetailContent(
                      isTabletPane: false,
                      initialTab: initialTab,
                      onOpenTerminal: () {},
                      onOpenWebUi: () {},
                      onOpenHostDetail: (_) {},
                    ),
            ),
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 300));

      ctrl.state = ctrl.state.copyWith(
        sessions: const [session],
        activeSessionId: session.id,
        activeWorkspace: 'grassbag',
        turns: turns,
        workspaceDiffs: const [
          WorkspaceDiffRecord(
            path: 'app/lib/services/session_markdown_exporter.dart',
            summary: '新增纯 Dart Markdown 导出器',
            added: 320,
            removed: 0,
            unifiedDiff: '',
            untracked: true,
          ),
        ],
        isTemporaryChat: isTemporaryChat,
        temporaryChatCwd: isTemporaryChat ? '/tmp/ephemeral-sandbox' : null,
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));
      await tester.pump(const Duration(milliseconds: 250));
      return (container: container, ctrl: ctrl, key: key);
    }

    testWidgets('normal session opens Markdown export sheet, toggles thinking, and copies GFM', (
      tester,
    ) async {
      final env = await mountDetail(tester, isTemporaryChat: false);

      expect(find.byTooltip('导出 Markdown'), findsOneWidget);
      expect(find.text('导出 MD'), findsOneWidget);

      await _maybeSaveScreenshot(tester, env.key, 'markdown-export-normal-detail.png');

      await tester.tap(find.text('导出 MD'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));

      expect(find.text('导出 Markdown'), findsOneWidget);
      expect(find.text('包含思考过程'), findsOneWidget);
      expect(find.text('复制 Markdown'), findsOneWidget);
      expect(find.text('导出 .md 文件'), findsOneWidget);
      expect(find.text('导出会话归档 (ZIP)'), findsOneWidget);
      expect(find.textContaining('临时聊天守卫'), findsNothing);

      // Toggle includeThinking ON before capturing sheet screenshot and copying
      await tester.tap(find.text('包含思考过程'));
      await tester.pump();
      for (var i = 0; i < 12; i++) {
        await tester.pump(const Duration(milliseconds: 40));
      }

      await _maybeSaveScreenshot(tester, env.key, 'markdown-export-normal-sheet.png');

      await tester.tap(find.text('复制 Markdown'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));

      expect(copiedClipboardText, isNotNull);
      expect(copiedClipboardText, contains('# 实现 Markdown 会话导出'));
      expect(copiedClipboardText, contains('<details>\n<summary>思考过程</summary>'));
      expect(copiedClipboardText, contains('需要检测嵌套三反引号并自动升级围栏。'));
      expect(copiedClipboardText, contains('````text'));
      expect(copiedClipboardText, contains('## 文件变更摘要'));
      expect(env.ctrl.state.toast?.text, '已复制 Markdown');

      await tester.pump(const Duration(seconds: 4));
    });

    testWidgets('temporary chat enforces memory-only copy and hides all disk-export actions', (
      tester,
    ) async {
      final env = await mountDetail(tester, isTemporaryChat: true);

      // Temporary chat action row includes prominent Export Markdown alongside End Temp Chat
      expect(find.text('导出 Markdown'), findsOneWidget);
      expect(find.text('结束临时聊天'), findsOneWidget);

      await _maybeSaveScreenshot(tester, env.key, 'markdown-export-temp-detail.png');

      await tester.tap(find.text('导出 Markdown'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));

      // Privacy guard banner shown; ALL disk/file/ZIP export items strictly hidden!
      expect(find.textContaining('临时聊天守卫'), findsOneWidget);
      expect(find.text('复制 Markdown'), findsOneWidget);
      expect(find.text('导出 .md 文件'), findsNothing);
      expect(find.text('导出会话归档 (ZIP)'), findsNothing);

      await _maybeSaveScreenshot(tester, env.key, 'markdown-export-temp-sheet.png');

      await tester.tap(find.text('复制 Markdown'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));

      expect(copiedClipboardText, isNotNull);
      expect(copiedClipboardText, contains(SessionMarkdownExporter.temporaryChatPrivacyNotice));
      expect(copiedClipboardText, contains('临时聊天（仅内存复制，不保存文件）'));
      expect(copiedClipboardText, isNot(contains('sess-ui-1')));
      expect(copiedClipboardText, isNot(contains('- **工作区**')));
      expect(env.ctrl.state.toast?.text, '已复制 Markdown（临时聊天不保存文件）');

      await tester.pump(const Duration(seconds: 4));
    });

    testWidgets('tablet pane header exposes Markdown export entry', (tester) async {
      await mountDetail(tester, isTemporaryChat: false, isTabletPane: true);

      expect(find.byTooltip('导出 Markdown'), findsOneWidget);
      await tester.tap(find.byTooltip('导出 Markdown'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));

      expect(find.text('导出 Markdown'), findsOneWidget);
      expect(find.text('复制 Markdown'), findsOneWidget);

      await tester.pump(const Duration(seconds: 4));
    });
  });
}
