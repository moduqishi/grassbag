import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gbridge_client/gbridge_client.dart';
import 'package:grassbag/state/app_state.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui/chat/composer_bar.dart';
import 'package:grassbag/ui/chat/turn_process_widget.dart';

void main() {
  group('Codex-grade typewriter, Markdown stabilizer & composer UX', () {
    test('snapStreamingRevealBoundaryForTest never splits ZWJ emoji, flags, or skin-tone clusters', () {
      const family = 'A👨‍👩‍👧‍👦B';
      // Index 1 is right after 'A'; index 2 is mid-surrogate of '👨' -> must advance past entire ZWJ cluster!
      final snappedFamily = snapStreamingRevealBoundaryForTest(family, 2);
      expect(family.substring(0, snappedFamily), 'A👨‍👩‍👧‍👦');

      const flag = 'Go🇨🇳!';
      final snappedFlag = snapStreamingRevealBoundaryForTest(flag, 3);
      expect(flag.substring(0, snappedFlag), 'Go🇨🇳');

      const wave = 'Hi👋🏽ok';
      final snappedWave = snapStreamingRevealBoundaryForTest(wave, 3);
      expect(wave.substring(0, snappedWave), 'Hi👋🏽');
    });

    test('LIFO stabilizeStreamingMarkdownForTest avoids raw flashes on spaces, nested syntax, math & tables', () {
      // 1. Trailing spaces inside inline formatting NEVER flash raw delimiters!
      expect(stabilizeStreamingMarkdownForTest('*italic '), '*italic* ');
      expect(stabilizeStreamingMarkdownForTest('**bold '), '**bold** ');
      expect(stabilizeStreamingMarkdownForTest('__under '), '__under__ ');
      expect(stabilizeStreamingMarkdownForTest('_em '), '_em_ ');
      expect(stabilizeStreamingMarkdownForTest(r'$x + '), r'$x +$ ');

      // 2. Nested inline markers close in strict LIFO order!
      expect(stabilizeStreamingMarkdownForTest('***bold italic'), '***bold italic***');
      expect(stabilizeStreamingMarkdownForTest('**bold *italic '), '**bold *italic*** ');
      expect(stabilizeStreamingMarkdownForTest('**bold `code'), '**bold `code`**');

      // 3. Bare block/display-math/table starters are held cleanly without card/divider flash!
      expect(stabilizeStreamingMarkdownForTest(r'$$'), '');
      expect(stabilizeStreamingMarkdownForTest(r'\['), '');
      expect(stabilizeStreamingMarkdownForTest('Col A | Col B\n---'), 'Col A | Col B');
      expect(stabilizeStreamingMarkdownForTest('Hello\n- '), 'Hello');
      expect(stabilizeStreamingMarkdownForTest('Hello\n> [!NOTE]'), 'Hello');

      // 4. Currency & snake_case stay untouched!
      expect(stabilizeStreamingMarkdownForTest(r'Price is $100'), r'Price is $100');
      expect(stabilizeStreamingMarkdownForTest('foo_bar_baz'), 'foo_bar_baz');
    });

    test('rankSlashCommands strictly prefers prefix matches (/p -> /plan, /n -> /new)', () {
      const commands = [
        SlashCommandItem(command: '/compact', title: '压缩上下文', desc: 'compact context', category: 'session'),
        SlashCommandItem(command: '/plan', title: '计划模式', desc: 'plan mode', category: 'mode'),
        SlashCommandItem(command: '/new', title: '新对话', desc: 'new chat', category: 'session'),
        SlashCommandItem(command: '/status', title: '状态', desc: 'status', category: 'system'),
      ];

      final forP = ChatComposerDock.rankSlashCommands(commands, 'p');
      expect(forP.first.command, '/plan');

      final forN = ChatComposerDock.rankSlashCommands(commands, 'n');
      expect(forN.first.command, '/new');
    });

    test('mention trigger & token boundaries respect CJK punctuation, full-width ＠/／, and emails', () {
      const cjkSentence = '帮我看下@comp，谢谢';
      final cursorAfterComp = cjkSentence.indexOf('，');
      final det = ChatComposerDock.detectActiveMentionTrigger(cjkSentence, cursorAfterComp);
      expect(det, isNotNull);
      expect(det!.trigger, '@');
      expect(det.query, 'comp');
      // Token end MUST stop right before `，` so trailing Chinese prose is NEVER deleted!
      expect(ChatComposerDock.findMentionTokenEnd(cjkSentence, det.start + 1), cursorAfterComp);

      // Email addresses must NEVER trigger `@`
      expect(ChatComposerDock.detectActiveMentionTrigger('contact foo@bar', 15), isNull);

      // Full-width `＠` and `／` triggers work seamlessly!
      final fullAt = ChatComposerDock.detectActiveMentionTrigger('看看＠main', 7);
      expect(fullAt?.trigger, '@');
      expect(fullAt?.query, 'main');

      final fullSlash = ChatComposerDock.detectActiveMentionTrigger('／pl', 3);
      expect(fullSlash?.trigger, '/');
      expect(fullSlash?.query, 'pl');
    });

    test('GrassBagComposerTextController highlights /cmd, @file:L10-L20, @session, and inline code', () {
      final spans = GrassBagComposerTextController.buildStyledSpans(
        '/plan 检查 @lib/app.dart:L10-L20 和 `foo()`',
        baseStyle: const TextStyle(fontSize: 15, color: Colors.black),
        primaryColor: Colors.blue,
        primarySoftBg: Colors.blue.withValues(alpha: 0.1),
        sessionColor: Colors.purple,
        sessionSoftBg: Colors.purple.withValues(alpha: 0.1),
        codeColor: Colors.teal,
        codeSoftBg: Colors.grey.withValues(alpha: 0.1),
      );
      final texts = spans.map((s) => s.text ?? '').toList();
      expect(texts.join(), '/plan 检查 @lib/app.dart:L10-L20 和 `foo()`');
      final slashSpan = spans.firstWhere((s) => s.text == '/plan');
      expect(slashSpan.style?.color, Colors.blue);
      final fileSpan = spans.firstWhere((s) => s.text == '@lib/app.dart:L10-L20');
      expect(fileSpan.style?.color, Colors.blue);
      final codeSpan = spans.firstWhere((s) => s.text == '`foo()`');
      expect(codeSpan.style?.color, Colors.teal);
    });

    testWidgets('ChatComposerDock consumes external file-range refs (even in Edit mode) & removable Quote Reply Card', (tester) async {
      final container = ProviderContainer();
      addTearDown(container.dispose);
      final ctrl = container.read(appProvider.notifier);
      final textCtrl = GrassBagComposerTextController(text: '原始编辑文本');
      final focusNode = FocusNode();
      final editNotifier = ValueNotifier<EditingMessageContext?>(
        const EditingMessageContext(
          turnId: 'turn-1',
          originalText: '原始编辑文本',
          stashedDraft: '',
        ),
      );
      addTearDown(() {
        textCtrl.dispose();
        focusNode.dispose();
        editNotifier.dispose();
      });

      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: MaterialApp(
            theme: GrassBagTokens.resolve(GrassBagAccent.teal, Brightness.light).toMaterialTheme(),
            home: Scaffold(
              body: Align(
                alignment: Alignment.bottomCenter,
                child: ChatComposerDock(
                  controller: textCtrl,
                  focusNode: focusNode,
                  editingContextNotifier: editNotifier,
                  onOpenTerminal: () {},
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // 1. Insert external file line-range reference while in Edit mode -> mounts atomic 1-char inline pill!
      final beforeLen = textCtrl.text.length;
      ctrl.insertComposerReference('app/lib/demo.dart:L10-L25', showFeedbackToast: false);
      await tester.pumpAndSettle();
      expect(textCtrl.text.length, beforeLen + 1);
      expect(textCtrl.serializedText, contains('@app/lib/demo.dart:L10-L25'));
      expect(find.text('demo.dart'), findsOneWidget);
      expect(find.text('L10-25'), findsOneWidget);

      // 2. Insert external quote -> mounts removable Quote Reply Card without polluting TextField with `> `!
      ctrl.insertComposerQuote('请解释这个状态机的设计原因', showFeedbackToast: false);
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('composer-quote-card')), findsOneWidget);
      expect(find.text('请解释这个状态机的设计原因'), findsOneWidget);
      expect(textCtrl.text.contains('> '), isFalse);

      // 3. Dismiss quote card cleanly
      await tester.tap(find.bySemanticsLabel('取消引用'));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('composer-quote-card')), findsNothing);
    });

    testWidgets('TurnView renders styled user quote card, 1-tap quote action, and completed thinking duration', (tester) async {
      final container = ProviderContainer();
      addTearDown(container.dispose);
      String? quotedPayload;

      const turn = NormalizedTurn(
        turnId: 'turn-ux-1',
        stableKey: 'turn-ux-1',
        status: 'completed',
        userMessage: NormalizedUserMessage(
          id: 'u-1',
          text: '> 这是被引用的原话\n\n请进一步展开说明',
        ),
        steps: [
          ReasoningStep(
            id: 'r-1',
            text: 'Analyzing user follow-up carefully.',
            collapsedPreview: 'Analyzing...',
            durationMs: 2400,
          ),
          ToolStep(
            callId: 'c-1',
            name: 'read_file',
            title: 'read_file · app.dart',
            summary: '读取文件',
            status: 'ok',
            durationMs: 120,
          ),
        ],
        assistantText: '这是完整的助手回答内容。',
      );

      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: MaterialApp(
            theme: GrassBagTokens.resolve(GrassBagAccent.teal, Brightness.light).toMaterialTheme(),
            home: Scaffold(
              body: SingleChildScrollView(
                child: TurnView(
                  turn: turn,
                  onOpenTerminal: () {},
                  onQuoteExcerpt: (q) => quotedPayload = q,
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // 1. User message renders styled quote text (stripped of raw `> `) + clean body text!
      expect(find.text('这是被引用的原话'), findsOneWidget);
      expect(find.text('请进一步展开说明'), findsOneWidget);
      expect(find.textContaining('> 这是被引用的原话'), findsNothing);

      // 2. Completed process block displays real thinking duration (`已思考 2.4s · 1 项操作`)!
      expect(find.text('已思考 2.4s · 1 项操作'), findsOneWidget);

      // 3. Tapping the 1-tap Quote button on assistant reply invokes onQuoteExcerpt!
      final quoteIcons = find.byIcon(CupertinoIcons.quote_bubble);
      expect(quoteIcons, findsWidgets);
      await tester.tap(quoteIcons.last);
      await tester.pumpAndSettle();
      expect(quotedPayload, '这是完整的助手回答内容。');
      // Drain the 2.4s toast timer cleanly before test teardown.
      await tester.pump(const Duration(seconds: 3));
    });
  });
}
