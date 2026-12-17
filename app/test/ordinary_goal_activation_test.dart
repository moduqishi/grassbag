import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/state/app_state.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui/detail/session_detail_page.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/loopback_http.dart';

const _durable = {'id': 'goal-A', 'revision': 4, 'phase': 'active', 'objective': '测试目标'};

class _Host {
  _Host(this.server);
  final HttpServer server;
  final mutations = <Map>[];
  final mutationSessions = <String>[];
  final readSessions = <String>[];
  int get reads => readSessions.length;
  bool canRead = true;
  bool failReads = false;
  bool projectOnly = true;
  Map<String, Object?> live = {..._durable, 'activation': 'armed'};
  Completer<void>? readGate;

  static Future<_Host> open({bool canRead = true}) async {
    final host = _Host(await HttpServer.bind(InternetAddress.loopbackIPv4, 0));
    host.canRead = canRead;
    host.server.listen(host.route);
    return host;
  }

  Future<void> route(HttpRequest req) async {
    final path = req.uri.path;
    if (path.endsWith('/stream') && WebSocketTransformer.isUpgradeRequest(req)) {
      final ws = await WebSocketTransformer.upgrade(req);
      ws.listen((raw) {
        final msg = jsonDecode(raw as String);
        if (msg['op'] == 'hello') {
          ws.add(jsonEncode({'op': 'welcome', 'v': 1, 'bootId': 'goal-test', 'currentSeq': 1}));
        } else if (msg['op'] == 'ping') {
          ws.add(jsonEncode({'op': 'pong', 'id': msg['id']}));
        }
      });
      return;
    }
    Map<String, Object?> json = {'v': 1, 'ok': true};
    if (path.endsWith('/capabilities')) {
      json = {
        'v': 1,
        'bridgeVersion': '0.2.0',
        'bootId': 'goal-test',
        'host': {'name': 'Goal Fixture', 'platform': 'darwin', 'arch': 'arm64'},
        'transport': {'wsPath': '/gbridge/v1/stream'},
        'domains': {
          'chat': {
            'ok': true,
            'features': ['streaming', 'turns'],
          },
          if (canRead)
            'goals': {
              'ok': true,
              'features': ['get', 'mutate'],
            },
        },
      };
    } else if (path.endsWith('/sessions')) {
      json = {
        'v': 1,
        'sessions': [
          for (final id in ['one', 'two']) {'sessionId': id, 'title': id, 'running': false, 'updatedAt': 10},
        ],
      };
    } else if (path.endsWith('/turns')) {
      final sid = req.uri.pathSegments[3];
      json = {
        'v': 1,
        'sessionId': sid,
        'turns': [],
        'hasMore': false,
        'projections': {
          'asOfSeq': 2,
          'values': {
            'goal': sid == 'one' ? {'goal': _durable} : null,
          },
        },
      };
    } else if (path.endsWith('/goals')) {
      if (req.method == 'GET') {
        final sid = req.uri.pathSegments[3];
        readSessions.add(sid);
        final response = sid != 'one' ? null : (projectOnly ? {'goal': _durable} : live);
        await readGate?.future;
        if (failReads) {
          req.response.statusCode = 503;
          json = {
            'error': {'code': 'unavailable', 'message': 'fixture outage'},
          };
        } else {
          json = {'v': 1, 'goal': response};
        }
      } else {
        final payload = jsonDecode(await utf8.decoder.bind(req).join()) as Map;
        mutations.add(payload);
        mutationSessions.add(req.uri.pathSegments[3]);
        if (payload['action'] == 'resume' && live['activation'] == 'armed') {
          req.response.statusCode = 409;
          json = {
            'error': {'code': 'GOAL_INVALID_TRANSITION', 'message': 'goal is already active and armed'},
          };
        } else {
          if (payload['action'] == 'pause') {
            live = {...live, 'phase': 'paused', 'activation': 'disarmed', 'revision': 5};
          }
          if (payload['action'] == 'resume') {
            live = {...live, 'phase': 'active', 'activation': 'armed', 'revision': 5};
          }
          json = {'v': 1, 'result': live};
        }
      }
    }
    req.response.headers.contentType = ContentType.json;
    req.response.write(jsonEncode(json));
    await req.response.close();
  }
}

Future<void> _waitUntil(bool Function() ready) async {
  for (var i = 0; i < 100; i++) {
    if (ready()) return;
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
  expect(ready(), isTrue);
}

Future<({GrassBagController ctrl, _Host host})> _open(
  WidgetTester t, {
  bool canRead = true,
  bool openWithLiveRead = false,
}) async {
  final prior = HttpOverrides.current;
  HttpOverrides.global = LoopbackHttpOverrides();
  addTearDown(() {
    HttpOverrides.global = prior;
  });
  t.view.physicalSize = const Size(720, 1240);
  t.view.devicePixelRatio = 1;
  addTearDown(t.view.reset);

  late ProviderContainer container;
  late GrassBagController ctrl;
  late _Host host;
  await t.runAsync(() async {
    host = await _Host.open(canRead: canRead);
    container = ProviderContainer();
    ctrl = container.read(appProvider.notifier);
    host.projectOnly = !openWithLiveRead;
    addTearDown(() async {
      container.dispose();
      await host.server.close(force: true);
    });
    await Future<void>.delayed(const Duration(milliseconds: 80));
    final remote = ctrl.addRemoteHost(
      'http://127.0.0.1:${host.server.port}',
      name: 'Fixture',
      autoProbe: false,
      silent: true,
    )!;
    await ctrl.switchHost(remote.id, awaitConnect: true);
    await _waitUntil(() => ctrl.state.isDshConnected && ctrl.state.sessions.any((s) => s.id == 'one'));
    ctrl.selectSession('one', includeWorkbench: openWithLiveRead);
    await _waitUntil(
      () => ctrl.state.activeSessionId == 'one' && ctrl.state.goals.singleOrNull?.revision == 4,
    );
  });

  await t.pumpWidget(
    UncontrolledProviderScope(
      container: container,
      child: MaterialApp(
        theme: GrassBagTokens.resolve(GrassBagAccent.teal, Brightness.light).toMaterialTheme(),
        home: Scaffold(
          body: SessionDetailContent(
            isTabletPane: true,
            initialTab: 3,
            onOpenTerminal: () {},
            onOpenWebUi: () {},
            onOpenHostDetail: (_) {},
          ),
        ),
      ),
    ),
  );
  await t.pumpAndSettle();

  return (ctrl: ctrl, host: host);
}

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    GrassBagController.disableAutoAppUpdateCheck = true;
    GrassBagController.allowLoopbackRemoteForTest = true;
  });
  tearDown(() {
    GrassBagController.disableAutoAppUpdateCheck = false;
    GrassBagController.allowLoopbackRemoteForTest = false;
  });

  for (final activation in ['armed', 'disarmed']) {
    testWidgets('ordinary cold Goal keeps the original ref and requires a separate tap: $activation', (
      t,
    ) async {
      final (:ctrl, :host) = await _open(t);
      expect(find.text('目标状态待确认'), findsOneWidget);
      expect(find.text('恢复执行'), findsNothing);
      expect(find.text('暂停'), findsNothing);
      expect(host.mutations, isEmpty);
      expect(ctrl.state.goals.single.isActivationUnknown, isTrue);
      host.live = {..._durable, 'activation': activation};
      host.projectOnly = false;
      final refresh = find.text('刷新目标状态');
      final readsBeforeTap = host.reads;
      await t.runAsync(() async {
        await t.tap(refresh);
        await _waitUntil(() => ctrl.state.goals.single.activation == activation);
      });
      await t.pumpAndSettle();
      expect(host.readSessions.skip(readsBeforeTap), ['one']);
      expect(host.mutations, isEmpty, reason: 'refresh must never execute the decision');
      final armed = activation == 'armed';
      final action = find.text(armed ? '暂停' : '恢复执行');
      expect(action, findsOneWidget);
      await t.runAsync(() async {
        await t.tap(action);
        await _waitUntil(() => host.mutations.isNotEmpty);
        await _waitUntil(() => ctrl.state.goals.single.revision == 5);
      });
      expect(host.mutationSessions, ['one']);
      expect(host.mutations, [
        {
          'action': armed ? 'pause' : 'resume',
          'goalId': 'goal-A',
          'ref': {'id': 'goal-A', 'revision': 4},
        },
      ]);
    });
  }

  testWidgets('a failed or different-revision refresh keeps the cold Goal unresolved', (t) async {
    final (:ctrl, :host) = await _open(t);
    host.projectOnly = false;
    host.failReads = true;
    final refresh = find.text('刷新目标状态');
    await t.runAsync(() async {
      ctrl.dismissToast();
      await t.tap(refresh);
      await _waitUntil(() => ctrl.state.toast?.text.contains('未能读取') == true);
      ctrl.dismissToast();
      host.failReads = false;
      host.live = {...host.live, 'revision': 99};
      await t.tap(refresh);
      await _waitUntil(() => ctrl.state.toast?.text.contains('未能确认') == true);
      ctrl.dismissToast();
    });
    expect(ctrl.state.goals.single.revision, 4);
    expect(ctrl.state.goals.single.isActivationUnknown, isTrue);
    expect(host.mutations, isEmpty);
  });

  testWidgets('a late refresh cannot arm a re-entered ordinary session with the same ID and ref', (t) async {
    final (:ctrl, :host) = await _open(t);
    final gate = Completer<void>();
    addTearDown(() {
      if (!gate.isCompleted) gate.complete();
    });
    host.readGate = gate;
    host.projectOnly = false;
    final start = ctrl.state.chatScope;
    await t.runAsync(() async {
      final beforeReads = host.reads;
      await t.tap(find.text('刷新目标状态'));
      await _waitUntil(() => host.reads == beforeReads + 1);
      ctrl.selectSession('two', includeWorkbench: false);
      await _waitUntil(() => ctrl.state.activeSessionId == 'two' && !ctrl.state.loadingSession);
      ctrl.selectSession('one', includeWorkbench: false);
      await _waitUntil(() => ctrl.state.goals.singleOrNull?.revision == 4);
      expect(ctrl.state.chatScope, isNot(start));
      gate.complete();
      // The synthetic server only releases the late read after re-entry.
      await Future<void>.delayed(const Duration(milliseconds: 50));
    });
    expect(ctrl.state.goals.single.isActivationUnknown, isTrue);
    expect(host.mutations, isEmpty);
  });

  testWidgets('an authoritative armed Goal offers pause without an extra confirmation read', (t) async {
    final (:ctrl, :host) = await _open(t, openWithLiveRead: true);
    expect(ctrl.state.goals.single.isArmed, isTrue);
    expect(find.text('暂停'), findsOneWidget);
    expect(find.text('刷新目标状态'), findsNothing);
    final beforeReads = host.reads;
    await t.runAsync(() async {
      await t.tap(find.text('暂停'));
      await _waitUntil(() => ctrl.state.goals.single.isPaused && ctrl.state.goals.single.revision == 5);
    });
    expect(host.reads, beforeReads + 1, reason: 'only the post-action reconciliation read');
    expect(host.mutations.single, {
      'action': 'pause',
      'goalId': 'goal-A',
      'ref': {'id': 'goal-A', 'revision': 4}
    });
  });

  testWidgets('unadvertised read support does not add a probe or execution action', (t) async {
    final (:ctrl, :host) = await _open(t, canRead: false);
    final goal = ctrl.state.goals.single;
    expect(goal.isActivationUnknown, isTrue);
    expect(find.text('刷新目标状态'), findsNothing);
    expect(find.text('恢复执行'), findsNothing);
    final beforeReads = host.reads;
    await ctrl.refreshGoalActivation(ctrl.state.chatScope, goal);
    await ctrl.updateOrdinaryGoalStatus(goal, 'active', owner: ctrl.state.chatScope);
    expect(host.reads, beforeReads);
    expect(host.mutations, isEmpty);
  });
}
