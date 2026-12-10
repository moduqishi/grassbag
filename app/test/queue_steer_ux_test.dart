import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gbridge_client/gbridge_client.dart';
import 'package:grassbag/state/app_state.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui/chat/composer_bar.dart';
import 'package:grassbag/ui/chat/turn_process_widget.dart';

class _TestController extends GrassBagController {
  _TestController() : super();

  void seed(GrassBagAppState Function(GrassBagAppState s) update) {
    state = update(state);
  }
}

void main() {
  test('QueuedMessageItem.canEditText guards attachment-bearing items', () {
    const plain = QueuedMessageItem(id: 'm1', text: '纯文字', mode: 'queue', serverAcked: true);
    const withAtt = QueuedMessageItem(
      id: 'm2',
      text: '图文混排',
      mode: 'queue',
      serverAcked: true,
      hasAttachments: true,
      attachmentCount: 1,
    );
    const attOnly = QueuedMessageItem(
      id: 'm3',
      text: '[附带 1 个附件]',
      mode: 'steer',
      serverAcked: true,
      hasAttachments: true,
      attachmentCount: 1,
      hasText: false,
    );
    expect(plain.canEditText, isTrue);
    expect(withAtt.canEditText, isFalse);
    expect(attOnly.canEditText, isFalse);
  });

  testWidgets('ChatComposerDock renders grouped steer/queue tray and streaming default-mode toggle', (tester) async {
    final appCtrl = _TestController();
    appCtrl.seed(
      (s) => s.copyWith(
        isStreaming: true,
        connectionPhase: ConnectionPhase.connected,
        activeSessionId: 's-live',
        queuedMessages: const [
          QueuedMessageItem(id: 'st-1', text: '立即插话这一句', mode: 'steer', serverAcked: true),
          QueuedMessageItem(id: 'q-1', text: '第一条排队消息', mode: 'queue', serverAcked: true),
          QueuedMessageItem(
            id: 'q-2',
            text: '附带截图的第二条',
            mode: 'queue',
            serverAcked: true,
            hasAttachments: true,
            attachmentCount: 2,
          ),
        ],
      ),
    );
    final controller = TextEditingController(text: '正在输入的补充');
    final focusNode = FocusNode();
    addTearDown(() {
      controller.dispose();
      focusNode.dispose();
    });

    await tester.pumpWidget(
      ProviderScope(
        overrides: [appProvider.overrideWith((_) => appCtrl)],
        child: MaterialApp(
          theme: GrassBagTokens.resolve(GrassBagAccent.teal, Brightness.light).toMaterialTheme(),
          home: Scaffold(
            body: Align(
              alignment: Alignment.bottomCenter,
              child: ChatComposerDock(
                controller: controller,
                focusNode: focusNode,
                onOpenTerminal: () {},
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 250));

    // Floating Liquid Glass Queue Deck header & items
    expect(find.byKey(const ValueKey('composer-queue-deck')), findsOneWidget);
    expect(find.text('插话 1 · 排队 2'), findsOneWidget);
    expect(find.text('全撤回'), findsOneWidget);
    expect(find.text('清空'), findsOneWidget);
    expect(find.text('立即插话这一句'), findsOneWidget);
    expect(find.text('第一条排队消息'), findsOneWidget);
    expect(find.text('#1'), findsOneWidget);
    expect(find.text('#2'), findsOneWidget);
    expect(find.byKey(const ValueKey('queue-mode-st-1')), findsOneWidget);
    expect(find.byKey(const ValueKey('queue-mode-q-1')), findsOneWidget);
    expect(find.byKey(const ValueKey('queue-mode-q-2')), findsOneWidget);
    expect(find.byIcon(CupertinoIcons.arrow_uturn_left), findsNWidgets(3));

    // No '排队' / '插话' text pill next to the Send orb — only clean long-press on Send!
    expect(find.text('排队'), findsNothing);
    await tester.longPress(find.byKey(const ValueKey('composer-action-btn')));
    await tester.pumpAndSettle();

    expect(find.text('插话引导'), findsOneWidget);
    expect(find.text('本轮后排队'), findsOneWidget);
    expect(find.text('打断并改问'), findsOneWidget);
    expect(find.text('默认点按改为插话'), findsOneWidget);

    // Switch default mode in long-press menu -> composer text stays intact!
    await tester.tap(find.text('默认点按改为插话'));
    await tester.pumpAndSettle();
    expect(controller.text, '正在输入的补充');
    final convNs = appCtrl.state.dshNamespaces.where((n) => n.ns == 'ui-conversation').firstOrNull;
    expect(convNs?.value['busyEnter'], 'steer');

    // Recall a queued item puts its text back into composer draft and removes it from queue
    await appCtrl.recallQueuedMessage('q-1');
    await tester.pump(const Duration(milliseconds: 100));
    expect(appCtrl.state.queuedMessages.any((q) => q.id == 'q-1'), isFalse);
    expect(
      appCtrl.getComposerDraftForScope(appCtrl.state.activeHostId, 's-live'),
      contains('第一条排队消息'),
    );

    // When reduced down to 1 single queued item, renders sleek single-line capsule without 2-story header!
    await appCtrl.recallQueuedMessage('st-1');
    await tester.pumpAndSettle();
    expect(appCtrl.state.queuedMessages, hasLength(1));
    expect(find.byKey(const ValueKey('queue-collapse-toggle')), findsNothing);
    expect(find.text('待发'), findsOneWidget);
    expect(find.text('附带截图的第二条'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 6));
  });

  testWidgets('TurnView displays 插话引导 badge exclusively on steered turns', (tester) async {
    const normalTurn = NormalizedTurn(
      turnId: 'turn-1',
      status: 'completed',
      userMessage: NormalizedUserMessage(id: 'm1', text: '普通提问'),
      assistantText: '普通回答',
    );
    const steerTurn = NormalizedTurn(
      turnId: 'steer-m2',
      status: 'completed',
      isSteer: true,
      userMessage: NormalizedUserMessage(id: 'm2', text: '中途插话纠偏'),
      assistantText: '已按插话调整',
    );
    final container = ProviderContainer();
    addTearDown(container.dispose);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          theme: GrassBagTokens.resolve(GrassBagAccent.teal, Brightness.light).toMaterialTheme(),
          home: Scaffold(
            body: ListView(
              children: [
                TurnView(turn: normalTurn, onOpenTerminal: () {}),
                TurnView(turn: steerTurn, onOpenTerminal: () {}),
              ],
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('插话引导'), findsOneWidget);
    expect(find.textContaining('普通提问', findRichText: true), findsOneWidget);
    expect(find.textContaining('中途插话纠偏', findRichText: true), findsOneWidget);
  });
}
