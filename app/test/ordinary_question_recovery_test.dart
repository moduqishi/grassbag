import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gbridge_client/gbridge_client.dart';
import 'package:grassbag/state/app_state.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui/chat/composer_bar.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/loopback_http.dart';

const _call = {
  'callId': 'call-A',
  'state': 'continued',
  'questions': [
    {
      'id': 'topic',
      'question': '选择主题？',
      'options': [
        {'label': '图书'},
        {'label': '音乐'},
      ],
    },
  ],
};
const _reply = {
  'answers': [
    {
      'id': 'topic',
      'selected': ['图书'],
    },
  ],
};
Map<String, dynamic> _page(String sid, int seq) => {
  'v': 1,
  'sessionId': sid,
  'turns': [],
  'hasMore': false,
  'projections': {
    'asOfSeq': seq,
    'values': {
      'userQuestions': {
        'active': [if (sid == 'one') _call],
        'settled': [],
      },
      'inbox': {'next-step': [], 'next-turn': []},
    },
  },
};

Future<void> _until(bool Function() ready) async {
  for (var i = 0; i < 200; i++) {
    if (ready()) return;
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
  expect(ready(), isTrue, reason: 'the expected session state was never reached');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    GrassBagController.disableAutoAppUpdateCheck = true;
  });
  tearDown(() => GrassBagController.disableAutoAppUpdateCheck = false);

  test(
    'ordinary re-entry offers the original question; stale callbacks and duplicate taps never send',
    () async {
      final prev = HttpOverrides.current;
      HttpOverrides.global = LoopbackHttpOverrides();
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      addTearDown(() {
        HttpOverrides.global = prev;
        debugDefaultTargetPlatformOverride = null;
      });
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final responses = <Map>[];
      final receipt = Completer<void>();
      var seq = 0;
      addTearDown(() async {
        if (!receipt.isCompleted) receipt.complete();
        await server.close(force: true);
      });
      server.listen((req) async {
        final path = req.uri.path;
        if (path.endsWith('/stream') && WebSocketTransformer.isUpgradeRequest(req)) {
          final ws = await WebSocketTransformer.upgrade(req);
          ws.listen((raw) {
            final msg = jsonDecode(raw as String);
            if (msg['op'] == 'hello') {
              ws.add(
                jsonEncode({
                  'op': 'welcome',
                  'v': 1,
                  'bootId': 'ordinary-test',
                  'currentSeq': 1,
                  'pendingInteractions': [],
                }),
              );
            } else if (msg['op'] == 'ping') {
              ws.add(jsonEncode({'op': 'pong', 'id': msg['id']}));
            }
          });
          return;
        }
        Map<String, dynamic> json = {'v': 1, 'ok': true};
        if (path.endsWith('/capabilities')) {
          json = {
            'v': 1,
            'bridgeVersion': '0.2.0',
            'bootId': 'ordinary-test',
            'host': {'name': 'Fixture', 'platform': 'darwin', 'arch': 'arm64'},
            'transport': {'wsPath': '/gbridge/v1/stream'},
            'domains': {
              'chat': {
                'ok': true,
                'features': ['streaming', 'turns'],
              },
            },
          };
        } else if (path.endsWith('/sessions')) {
          json = {
            'v': 1,
            'sessions': [
              for (final id in ['one', 'two'])
                {'sessionId': id, 'title': id, 'running': false, 'updatedAt': 10},
            ],
          };
        } else if (path.endsWith('/turns')) {
          json = _page(req.uri.pathSegments[3], ++seq);
        } else if (path.endsWith('/respond')) {
          responses.add(jsonDecode(await utf8.decoder.bind(req).join()) as Map);
          await receipt.future;
          json = {'id': req.uri.pathSegments[3], 'settled': true, 'continuedAnswer': true, 'result': true};
        }
        req.response.headers.contentType = ContentType.json;
        req.response.write(jsonEncode(json));
        await req.response.close();
      });
      final ctrl = GrassBagController();
      addTearDown(ctrl.dispose);
      await Future<void>.delayed(const Duration(milliseconds: 80));
      final host = ctrl.addRemoteHost(
        'http://127.0.0.1:${server.port}',
        name: 'Fixture',
        autoProbe: false,
        silent: true,
      )!;
      await ctrl.switchHost(host.id, awaitConnect: true);
      await _until(() => ctrl.state.isDshConnected && ctrl.state.sessions.any((s) => s.id == 'one'));
      ctrl.selectSession('one');
      await _until(() => ctrl.state.activeQuestion?.questionId == 'topic');
      final old = ctrl.state.pendingInteractions.single;
      expect(old, isA<DeferredQuestion>());
      expect(await ctrl.skipUserQuestion(expected: old), isFalse);
      await ctrl.retryLoadActiveSession();
      expect(identical(ctrl.state.pendingInteractions.single, old), isTrue);
      ctrl.selectSession('two');
      expect(ctrl.state.activeQuestion, isNull);
      await ctrl.retryLoadActiveSession();
      ctrl.selectSession('one');
      await _until(() => ctrl.state.activeQuestion?.questionId == 'topic');
      final item = ctrl.state.pendingInteractions.single;
      expect(item.id, old.id);
      expect(await ctrl.resolveUserQuestion(_reply, expected: old), isFalse);
      expect(responses, isEmpty);
      final sending = ctrl.resolveUserQuestion(_reply, expected: item);
      expect(await ctrl.resolveUserQuestion(_reply, expected: item), isFalse);
      await _until(() => responses.isNotEmpty);
      expect(responses.single, {'sessionId': 'one', 'callId': 'call-A', 'answers': _reply});
      receipt.complete();
      expect(await sending, isTrue);
      await ctrl.retryLoadActiveSession();
      expect(ctrl.state.activeQuestion, isNull);
      expect(responses, hasLength(1));
    },
  );

  testWidgets('a deferred question starts collapsed and can be put aside without a skip', (tester) async {
    final container = ProviderContainer();
    final text = TextEditingController(), focus = FocusNode();
    addTearDown(() {
      container.dispose();
      text.dispose();
      focus.dispose();
    });
    final ctrl = container.read(appProvider.notifier);
    final q = TurnsPage.fromJson(_page('one', 1)).deferredQuestions!.items.single;
    ctrl.state = ctrl.state.copyWith(
      activeSessionId: 'one',
      activeQuestion: GrassBagController.parseUserQuestionForTest(q),
      activePendingInteractionCount: 1,
      pendingInteractions: [q],
    );
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          theme: GrassBagTokens.resolve(GrassBagAccent.teal, Brightness.light).toMaterialTheme(),
          home: Scaffold(
            body: Align(
              alignment: Alignment.bottomCenter,
              child: ChatComposerDock(controller: text, focusNode: focus, onOpenTerminal: () {}),
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    final pill = find.text('还有问题可补答 · 点击展开');
    expect(pill, findsOneWidget);
    expect(focus.hasFocus, isFalse);
    await tester.tap(pill);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    expect(find.text('稍后回答'), findsOneWidget);
    expect(find.text('跳过'), findsNothing);
    await tester.tap(find.text('图书'));
    await tester.pump();
    expect(find.text('作为新消息提交'), findsOneWidget);
    await tester.tap(find.text('稍后回答'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    expect(pill, findsOneWidget);
    expect(ctrl.state.pendingInteractions.single, same(q));
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
