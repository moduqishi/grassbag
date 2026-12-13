import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gbridge_client/gbridge_client.dart';
import 'package:grassbag/data/grassbag_storage.dart';
import 'package:grassbag/state/app_state.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui/chat/composer_bar.dart';
import 'package:grassbag/ui/chat/turn_process_widget.dart';
import 'package:liquid_glass_widgets/liquid_glass_widgets.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/loopback_http.dart';

// Valid 1x1 transparent PNG for thumbnail & lossless attachment recall verification.
final Uint8List _kTinyPng = base64Decode(
  'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNkYAAAAAYAAjCB0C8AAAAASUVORK5CYII=',
);

Widget _wrapTestApp(
  Widget child, {
  required ProviderContainer container,
  Brightness brightness = Brightness.light,
}) {
  return UncontrolledProviderScope(
    container: container,
    child: MaterialApp(
      theme: GrassBagTokens.resolve(GrassBagAccent.teal, brightness).toMaterialTheme(),
      builder: (context, inner) => GlassAccessibilityScope(
        child: inner ?? const SizedBox.shrink(),
      ),
      home: Scaffold(body: child),
    ),
  );
}

void main() {
  setUpAll(() {
    TestWidgetsFlutterBinding.ensureInitialized();
    GrassBagController.disableAutoAppUpdateCheck = true;
  });

  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    GrassBagStorage.instance.resetCacheForTest();
  });

  group('Conversation Recall (撤回消息) & Floating Liquid Glass Queue UX', () {
    testWidgets(
      'Floating Liquid Glass Queue Deck renders outside composer pill, keeps 1-tap lossless Recall on 390dp iPhones, preserves attachments/@refs/quotes, and supports live details and restore to draft',
      (tester) async {
        // Test on a standard 390dp iPhone (< 395dp, where 1-tap Recall was previously hidden!).
        await tester.binding.setSurfaceSize(const Size(390, 844));
        addTearDown(() => tester.binding.setSurfaceSize(null));

        final container = ProviderContainer();
        addTearDown(container.dispose);
        final ctrl = container.read(appProvider.notifier);

        final fakeImage = ComposerAttachment(
          id: 'att-shot-1',
          name: 'bug_screen.png',
          mimeType: 'image/png',
          sizeBytes: _kTinyPng.length,
          bytes: _kTinyPng,
        );

        ctrl.state = ctrl.state.copyWith(
          glassTier: GrassBagGlassTier.frosted,
          connectionPhase: ConnectionPhase.connected,
          activeSessionId: 'sess-queue-ux',
          hosts: [ctrl.state.localHost.copyWith(online: true, bridged: true)],
          isStreaming: true,
          sessions: const [
            ChatSessionItem(
              id: 'sess-queue-ux',
              title: '排队体验测试',
              group: '今天',
              running: true,
            ),
          ],
          queuedMessages: [
            QueuedMessageItem(
              id: 'q-item-1',
              text: '[引用会话: 旧会话 (sess-old)]\n> 上一段报错输出\n\n请结合 @app/lib/main.dart 修复这个截图问题',
              rawSerializedText: '@session:sess-old 请结合 @app/lib/main.dart 修复这个截图问题',
              mode: 'queue',
              hasAttachments: true,
              attachmentCount: 1,
              hasText: true,
              attachments: [fakeImage],
              references: const [
                {'kind': 'session', 'path': 'sess-old', 'label': '旧会话'},
                {'kind': 'file', 'path': 'app/lib/main.dart'},
              ],
              quoteText: '上一段报错输出',
              quoteSourceLabel: 'AI 回复',
              quoteTurnId: 'turn-0',
            ),
            const QueuedMessageItem(
              id: 'q-item-2',
              text: '顺便补充一下单元测试',
              mode: 'steer',
              hasText: true,
            ),
          ],
        );

        final textCtrl = GrassBagComposerTextController();
        final focusNode = FocusNode();
        addTearDown(() {
          textCtrl.dispose();
          focusNode.dispose();
        });

        await tester.pumpWidget(
          _wrapTestApp(
            Align(
              alignment: Alignment.bottomCenter,
              child: Padding(
                padding: const EdgeInsets.all(12),
                child: ChatComposerDock(
                  controller: textCtrl,
                  focusNode: focusNode,
                  onOpenTerminal: () {},
                ),
              ),
            ),
            container: container,
          ),
        );
        await tester.pumpAndSettle();

        // 1. Queue Deck floats ABOVE `composer-pill` (strictly disjoint vertical rects!).
        final queueDeckRect = tester.getRect(find.byKey(const ValueKey('composer-queue-deck')));
        final composerPillRect = tester.getRect(find.byKey(const ValueKey('composer-pill')));
        expect(queueDeckRect.bottom, lessThanOrEqualTo(composerPillRect.top + 1.0));

        // Keep the next message in view; metadata is shown in the queue sheet.
        expect(find.textContaining('[引用会话:'), findsNothing);
        expect(find.text('bug_screen.png'), findsNothing);
        await tester.tap(find.byKey(const ValueKey('queue-collapse-toggle')));
        await tester.pumpAndSettle();
        expect(find.textContaining('[引用会话:'), findsNothing);
        expect(find.text('bug_screen.png'), findsOneWidget);
        expect(find.text('AI 回复'), findsOneWidget);
        expect(find.byKey(const ValueKey('queue-next-q-item-1')), findsNothing);
        expect(find.byKey(const ValueKey('queue-promote-q-item-1')), findsOneWidget);
        await tester.tap(find.byKey(const ValueKey('queue-more-q-item-1')));
        await tester.pumpAndSettle();
        for (final id in ['q-item-1', 'q-item-2']) {
          final recall = find.byKey(ValueKey('queue-recall-$id'));
          expect(tester.getSize(recall).shortestSide, greaterThanOrEqualTo(48));
        }
        await tester.tap(find.byKey(const ValueKey('queue-more-q-item-2')));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const ValueKey('queue-remove-q-item-2')));
        await tester.pumpAndSettle();
        expect(container.read(appProvider).queuedMessages.map((q) => q.id), ['q-item-1']);
        expect(find.byKey(const ValueKey('queue-restore-removed')), findsOneWidget);

        // 6. Tapping `撤回` on `q-item-1` losslessly restores text, atomic `@` tokens,
        //    quote reply card (`composer-quote-card`), AND binary image attachment!
        await tester.tap(find.byKey(const ValueKey('queue-more-q-item-1')));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const ValueKey('queue-recall-q-item-1')));
        await tester.pumpAndSettle();

        expect(container.read(appProvider).queuedMessages, isEmpty);
        expect(container.read(appProvider).pendingAttachments, hasLength(1));
        expect(container.read(appProvider).pendingAttachments.first.name, 'bug_screen.png');
        expect(find.byKey(const ValueKey('composer-quote-card')), findsOneWidget);
        expect(textCtrl.serializedText, contains('@session:sess-old'));
        expect(textCtrl.serializedText, contains('@app/lib/main.dart'));
        expect(textCtrl.serializedText, contains('修复这个截图问题'));
        expect(textCtrl.activeInlineTokens.length, greaterThanOrEqualTo(2));

        // Clean up 6s undo timer & 2.4s toast / 1.2s draft persistence timers cleanly before teardown.
        ctrl.dismissLastRemovedQueuedMessage();
        await tester.pump(const Duration(seconds: 3));
      },
    );

    testWidgets(
      'Tapping "停止并撤回" on an actively streaming turn aborts generation, rewinds the turn, and restores prompt + attachments + @refs + quote to composer',
      (tester) async {
        await tester.binding.setSurfaceSize(const Size(412, 892));
        addTearDown(() => tester.binding.setSurfaceSize(null));

        final container = ProviderContainer();
        addTearDown(container.dispose);
        final ctrl = container.read(appProvider.notifier);

        const streamingTurn = NormalizedTurn(
          turnId: 'client-turn-live-1',
          status: 'streaming',
          userMessage: NormalizedUserMessage(
            id: 'u-live-1',
            text: '> 引用的旧代码段\n\n帮我检查 @app/lib/state/app_state.dart 里的撤回逻辑',
            attachments: [
              {
                'name': 'shot.png',
                'mimeType': 'image/png',
                'size': 68,
                'bytes': [137, 80, 78, 71],
              },
            ],
            references: [
              {'kind': 'file', 'path': 'app/lib/state/app_state.dart'},
            ],
            createdAt: 1730000000000,
          ),
          steps: [],
        );

        ctrl.state = ctrl.state.copyWith(
          glassTier: GrassBagGlassTier.frosted,
          connectionPhase: ConnectionPhase.connected,
          activeSessionId: 'pending-session-live-1',
          isStreaming: true,
          turns: const [streamingTurn],
        );

        final textCtrl = GrassBagComposerTextController();
        final focusNode = FocusNode();
        addTearDown(() {
          textCtrl.dispose();
          focusNode.dispose();
        });

        await tester.pumpWidget(
          _wrapTestApp(
            Column(
              children: [
                Expanded(
                  child: SingleChildScrollView(
                    child: TurnView(
                      turn: container.read(appProvider).turns.first,
                      onOpenTerminal: () {},
                    ),
                  ),
                ),
                ChatComposerDock(
                  controller: textCtrl,
                  focusNode: focusNode,
                  onOpenTerminal: () {},
                ),
              ],
            ),
            container: container,
          ),
        );
        await tester.pump(const Duration(milliseconds: 100));

        // Prominent 1-tap `停止并撤回` button is rendered right under the streaming user bubble!
        expect(find.byKey(const ValueKey('user-msg-live-recall-btn')), findsOneWidget);
        await tester.tap(find.byKey(const ValueKey('user-msg-live-recall-btn')));
        await tester.pumpAndSettle();

        final nextState = container.read(appProvider);
        expect(nextState.isStreaming, isFalse);
        expect(nextState.turns, isEmpty);
        expect(nextState.pendingAttachments, hasLength(1));
        expect(nextState.pendingAttachments.first.name, 'shot.png');
        // Leading `> ...` quote restored cleanly as `composer-quote-card`, NOT dumped as raw `> `!
        expect(find.byKey(const ValueKey('composer-quote-card')), findsOneWidget);
        expect(textCtrl.serializedText.startsWith('>'), isFalse);
        expect(textCtrl.serializedText, contains('@app/lib/state/app_state.dart'));
        expect(textCtrl.serializedText, contains('里的撤回逻辑'));
        await tester.pump(const Duration(seconds: 3));
      },
    );

    testWidgets(
      'Recalling Turn K > 0 forks at Turn K-1 seqEnd, deletes superseded old session on server, keeps Turn 0..K-1, and restores Turn K to composer',
      (tester) async {
        await tester.binding.setSurfaceSize(const Size(412, 892));
        addTearDown(() => tester.binding.setSurfaceSize(null));

        await HttpOverrides.runWithHttpOverrides(() async {
          late final HttpServer server;
          final forkBodies = <Map<String, dynamic>>[];
          final deletedSessionIds = <String>[];
          var confirmedEmptyInbox = false;

          await tester.runAsync(() async {
            server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
            server.listen((req) async {
              if (req.uri.path == '/gbridge/v1/stream') {
                final ws = await WebSocketTransformer.upgrade(req);
                ws.add(jsonEncode({
                  'type': 'welcome',
                  'serverVersion': '0.2.0',
                  'dshVersion': '0.2.2-rc.5',
                  'seq': 1,
                }));
                ws.listen((_) {}, onError: (_) {});
                return;
              }
              req.response.statusCode = 200;
              req.response.headers.contentType = ContentType.json;
              if (req.uri.path == '/gbridge/v1/connect') {
                req.response.write(jsonEncode({'ok': true, 'token': 't'}));
              } else if (req.uri.path == '/gbridge/v1/capabilities') {
                req.response.write(jsonEncode({
                  'v': 1,
                  'dshVersion': '0.2.2-rc.5',
                  'bridgeVersion': '0.2.0',
                  'endpoints': ['session/fork', 'session/delete'],
                }));
              } else if (req.uri.path == '/gbridge/v1/sessions' && req.method == 'GET') {
                req.response.write(jsonEncode({
                  'v': 1,
                  'sessions': deletedSessionIds.contains('sess-orig')
                      ? [
                          {'id': 'sess-rewound', 'title': '原始会话标题'},
                        ]
                      : [
                          {'id': 'sess-orig', 'title': '原始会话标题'},
                        ],
                }));
              } else if (req.uri.path == '/gbridge/v1/sessions/sess-orig/turns' &&
                  req.method == 'GET') {
                confirmedEmptyInbox = true;
                req.response.write(jsonEncode({
                  'v': 1,
                  'sessionId': 'sess-orig',
                  'queue': const [],
                  'turns': [
                    {'turnId': 'turn-0', 'status': 'completed', 'seqEnd': 5,
                      'userMessage': {'id': 'u-0', 'text': '第一轮问题'}},
                    {'turnId': 'turn-1', 'status': 'completed', 'seqStart': 6, 'seqEnd': 11,
                      'userMessage': {'id': 'u-1', 'text': '第二轮发错了，想撤回重改 @lib/foo.dart',
                        'references': [{'kind': 'file', 'path': 'lib/foo.dart'}]}},
                  ],
                }));
              } else if (req.uri.path == '/gbridge/v1/sessions/sess-orig/fork' &&
                  req.method == 'POST') {
                final raw = await utf8.decoder.bind(req).join();
                forkBodies.add(jsonDecode(raw) as Map<String, dynamic>);
                req.response.write(jsonEncode({
                  'v': 1,
                  'result': {'sessionId': 'sess-rewound'},
                }));
              } else if (req.uri.path.startsWith('/gbridge/v1/sessions/') &&
                  req.method == 'DELETE') {
                final sid = req.uri.pathSegments.last;
                deletedSessionIds.add(sid);
                req.response.write(jsonEncode({
                  'v': 1,
                  'deleted': true,
                  'purged': {'sessionIds': [sid]},
                }));
              } else {
                req.response.write(jsonEncode({'ok': true, 'v': 1}));
              }
              await req.response.close();
            });
          });
          addTearDown(() => tester.runAsync(() => server.close(force: true)));

          final container = ProviderContainer();
          var containerDisposed = false;
          addTearDown(() {
            if (!containerDisposed) {
              containerDisposed = true;
              container.dispose();
            }
          });
          final ctrl = container.read(appProvider.notifier);
          final localHost = ctrl.state.localHost.copyWith(
            address: 'http://127.0.0.1:${server.port}',
            token: 't',
            online: true,
            bridged: true,
          );
          ctrl.state = ctrl.state.copyWith(
            glassTier: GrassBagGlassTier.frosted,
            hosts: [localHost],
            activeHostId: localHost.id,
          );
          await tester.runAsync(() async {
            await ctrl.switchHost(localHost.id, savePreviousContext: false, awaitConnect: true);
            for (var i = 0; i < 30 && ctrl.liveClient == null; i++) {
              await Future<void>.delayed(const Duration(milliseconds: 25));
            }
          });

          const turn0 = NormalizedTurn(
            turnId: 'turn-0',
            seqStart: 0,
            seqEnd: 5,
            status: 'completed',
            userMessage: NormalizedUserMessage(id: 'u-0', text: '第一轮问题'),
            assistantText: '第一轮回答',
          );
          const turn1 = NormalizedTurn(
            turnId: 'turn-1',
            seqStart: 6,
            seqEnd: 11,
            status: 'completed',
            userMessage: NormalizedUserMessage(
              id: 'u-1',
              text: '第二轮发错了，想撤回重改 @lib/foo.dart',
              references: [
                {'kind': 'file', 'path': 'lib/foo.dart'},
              ],
            ),
            assistantText: '第二轮回答',
          );

          ctrl.state = ctrl.state.copyWith(
            connectionPhase: ConnectionPhase.connected,
            activeSessionId: 'sess-orig',
            sessions: const [
              ChatSessionItem(id: 'sess-orig', title: '原始会话标题', group: '今天'),
            ],
            turns: const [turn0, turn1],
          );

          final textCtrl = GrassBagComposerTextController();
          final focusNode = FocusNode();
          addTearDown(() {
            textCtrl.dispose();
            focusNode.dispose();
          });

          await tester.pumpWidget(
            _wrapTestApp(
              Consumer(
                builder: (_, ref, __) {
                  final turns = ref.watch(appProvider.select((s) => s.turns));
                  return Column(
                    children: [
                      Expanded(
                        child: ListView(
                          children: [
                            for (var i = 0; i < turns.length; i++)
                              TurnView(
                                turn: turns[i],
                                turnIndex: i,
                                isLastTurn: i == turns.length - 1,
                                onOpenTerminal: () {},
                              ),
                          ],
                        ),
                      ),
                      ChatComposerDock(
                        controller: textCtrl,
                        focusNode: focusNode,
                        onOpenTerminal: () {},
                      ),
                    ],
                  );
                },
              ),
              container: container,
            ),
          );
          await tester.pumpAndSettle();

          // Tap 1-tap `撤回` on Turn 1 (the latest turn -> no confirm modal required!).
          final recallBtns = find.byKey(const ValueKey('user-msg-recall-btn'));
          expect(recallBtns, findsNWidgets(2));
          await tester.tap(recallBtns.last);
          for (var i = 0;
              i < 30 &&
                  (container.read(appProvider).activeSessionId != 'sess-rewound' ||
                      deletedSessionIds.isEmpty);
              i++) {
            await tester.pump(const Duration(milliseconds: 20));
            await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
          }
          await tester.pumpAndSettle();

          // Verified: forked at Turn 0's `seqEnd: 5` preserving original title (no `(分支)` spam!),
          // superseded `sess-orig` deleted on server, Turn 0 kept, Turn 1 restored into composer!
          expect(confirmedEmptyInbox, isTrue);
          expect(forkBodies, hasLength(1), reason: ctrl.state.toast?.text);
          expect(forkBodies.first['atSeq'], 5);
          expect(forkBodies.first['title'], '原始会话标题');
          expect(deletedSessionIds, contains('sess-orig'));

          final postRecall = container.read(appProvider);
          expect(postRecall.activeSessionId, 'sess-rewound');
          expect(postRecall.turns.map((t) => t.turnId), ['turn-0']);
          expect(postRecall.sessions.map((s) => s.id), ['sess-rewound']);
          expect(textCtrl.serializedText, contains('第二轮发错了，想撤回重改'));
          expect(textCtrl.serializedText, contains('@lib/foo.dart'));

          await tester.pumpWidget(const SizedBox.shrink());
          await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
          containerDisposed = true;
          container.dispose();
          await tester.runAsync(() async {
            await server.close(force: true);
            await Future<void>.delayed(const Duration(milliseconds: 30));
          });
          await tester.pump(const Duration(seconds: 32));
        }, LoopbackHttpOverrides());
      },
    );

    testWidgets(
      'Pending tool approval updates TurnView to amber "等待你授权执行操作…" and exposes "撤回本轮" + "停止" escape hatches above takeover card',
      (tester) async {
        await tester.binding.setSurfaceSize(const Size(412, 892));
        addTearDown(() => tester.binding.setSurfaceSize(null));

        final container = ProviderContainer();
        addTearDown(container.dispose);
        final ctrl = container.read(appProvider.notifier);

        ctrl.state = ctrl.state.copyWith(
          glassTier: GrassBagGlassTier.frosted,
          connectionPhase: ConnectionPhase.connected,
          activeSessionId: 'sess-approval',
          isStreaming: true,
          pendingApprovalInteractionId: 'ia-approve-1',
          pendingApprovalCommand: 'rm -rf ./tmp_build',
          pendingApprovalToolName: 'bash',
          turns: const [
            NormalizedTurn(
              turnId: 'turn-approve-1',
              status: 'streaming',
              userMessage: NormalizedUserMessage(id: 'u-a1', text: '清理构建目录'),
              steps: [
                ToolStep(
                  callId: 'c-1',
                  name: 'bash',
                  title: 'bash · rm -rf ./tmp_build',
                  status: 'running',
                ),
              ],
            ),
          ],
        );

        final textCtrl = GrassBagComposerTextController();
        final focusNode = FocusNode();
        addTearDown(() {
          textCtrl.dispose();
          focusNode.dispose();
        });

        await tester.pumpWidget(
          _wrapTestApp(
            Column(
              children: [
                Expanded(
                  child: SingleChildScrollView(
                    child: TurnView(
                      turn: container.read(appProvider).turns.first,
                      onOpenTerminal: () {},
                    ),
                  ),
                ),
                ChatComposerDock(
                  controller: textCtrl,
                  focusNode: focusNode,
                  showScrollToBottom: true,
                  onScrollToBottom: () {},
                  onOpenTerminal: () {},
                ),
              ],
            ),
            container: container,
          ),
        );
        await tester.pump(const Duration(milliseconds: 120));

        // 1. Timeline TurnProcessBlock switches to amber waiting label instead of "正在执行…"!
        expect(find.text('等待你授权执行操作…'), findsOneWidget);
        // 2. Scroll-to-bottom droplet stays accessible even while approval takeover is expanded!
        expect(find.byKey(const ValueKey('scroll-down-droplet')), findsOneWidget);
        expect(find.text('等待确认'), findsOneWidget);
        // 3. Both `撤回本轮` and `停止` escape hatches are exposed right above the takeover card!
        expect(find.byKey(const ValueKey('takeover-stop-recall-btn')), findsOneWidget);
        expect(find.byKey(const ValueKey('takeover-stop-btn')), findsOneWidget);
      },
    );
  });
}
