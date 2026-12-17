import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/state/app_state.dart';
import 'package:grassbag/ui/common/grassbag_sheets.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/loopback_http.dart';

class _Host {
  _Host(this.server, this.bootId);

  final HttpServer server;
  final String bootId;
  final release = Completer<void>();
  final didSendReceipt = Completer<bool>();
  final requests = <({String session, String preset})>[];
  final prompts = <String>[];
  final otherWrites = <String>[];

  static Future<_Host> open(String bootId) async {
    final host = _Host(await HttpServer.bind(InternetAddress.loopbackIPv4, 0), bootId);
    host.server.listen(host.route);
    return host;
  }

  Future<void> close() async {
    if (!release.isCompleted) release.complete();
    await server.close(force: true);
  }

  Future<void> route(HttpRequest req) async {
    final path = req.uri.path;
    if (path.endsWith('/stream') && WebSocketTransformer.isUpgradeRequest(req)) {
      final socket = await WebSocketTransformer.upgrade(req);
      socket.listen((raw) {
        final msg = jsonDecode(raw as String);
        if (msg['op'] == 'hello') {
          socket.add(jsonEncode({
            'op': 'welcome',
            'v': 1,
            'bootId': bootId,
            'currentSeq': 1,
            'pendingInteractions': [],
          }));
        } else if (msg['op'] == 'ping') {
          socket.add(jsonEncode({'op': 'pong', 'id': msg['id']}));
        }
      });
      return;
    }
    Map<String, Object?> reply = {'v': 1, 'ok': true};
    if (path.endsWith('/capabilities')) {
      reply = {
        'v': 1,
        'bridgeVersion': '0.2.0',
        'bootId': bootId,
        'host': {'name': bootId, 'platform': 'linux', 'arch': 'x64'},
        'transport': {'wsPath': '/gbridge/v1/stream'},
        'domains': {
          'chat': {
            'ok': true,
            'features': ['streaming', 'turns']
          },
        },
      };
    } else if (path.endsWith('/sessions')) {
      reply = {
        'v': 1,
        'sessions': [
          for (final sid in ['one', 'two'])
            {'sessionId': sid, 'title': sid, 'running': false, 'updatedAt': 10},
        ],
      };
    } else if (path.endsWith('/turns')) {
      reply = {'v': 1, 'sessionId': req.uri.pathSegments[3], 'turns': [], 'hasMore': false};
    } else if (path.endsWith('/input-state')) {
      reply = {'sessionId': req.uri.pathSegments[3], 'running': false, 'queued': 0, 'pendingInput': 0};
    } else if (path.endsWith('/permission') && req.method == 'PUT') {
      final body = jsonDecode(await utf8.decoder.bind(req).join()) as Map;
      final request = (session: req.uri.pathSegments[3], preset: body['preset'] as String);
      requests.add(request);
      await release.future;
      // This is a successful receipt for the old scope, not a malformed negative response.
      var sent = false;
      try {
        req.response.headers.contentType = ContentType.json;
        req.response.write(jsonEncode({'ok': true, 'sessionId': request.session, 'preset': request.preset}));
        await req.response.close();
        sent = true;
      } on HttpException {
        // Replacing the connection may already close the old transport.
      } on SocketException {
        // Replacing the connection may already close the old transport.
      } finally {
        if (!didSendReceipt.isCompleted) didSendReceipt.complete(sent);
      }
      return;
    } else if (req.method == 'POST' && path.endsWith('/messages')) {
      prompts.add(path);
    } else if (req.method == 'PUT' || req.method == 'PATCH') {
      otherWrites.add(path);
    }
    req.response.headers.contentType = ContentType.json;
    req.response.write(jsonEncode(reply));
    await req.response.close();
  }
}

Future<void> _waitFor(bool Function() ready) async {
  final deadline = Stopwatch()..start();
  while (!ready() && deadline.elapsed < const Duration(seconds: 4)) {
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
  expect(ready(), isTrue, reason: 'the loopback fixture did not reach the expected handshake');
}

Future<void> _select(GrassBagController ctrl, String sid) async {
  ctrl.selectSession(sid, includeWorkbench: false);
  await _waitFor(() => ctrl.state.activeSessionId == sid && !ctrl.state.loadingSession);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    GrassBagController.disableAutoAppUpdateCheck = true;
    GrassBagController.allowLoopbackRemoteForTest = true;
    final before = HttpOverrides.current;
    HttpOverrides.global = LoopbackHttpOverrides();
    addTearDown(() {
      GrassBagController.disableAutoAppUpdateCheck = false;
      GrassBagController.allowLoopbackRemoteForTest = false;
      HttpOverrides.global = before;
    });
  });

  for (final replaceConnection in [false, true]) {
    test(
      'ordinary permission drops successful obsolete receipt after ${replaceConnection ? 'host replacement' : 'session switch'}',
      () async {
        final old = await _Host.open('perm-old');
        addTearDown(old.close);
        final replacement = replaceConnection ? await _Host.open('perm-new') : null;
        if (replacement != null) addTearDown(replacement.close);
        final ctrl = GrassBagController();
        addTearDown(ctrl.dispose);
        await Future<void>.delayed(const Duration(milliseconds: 80));

        Future<void> connect(_Host fixture) async {
          final host = ctrl.addRemoteHost(
            'http://127.0.0.1:${fixture.server.port}',
            name: fixture.bootId,
            autoProbe: false,
            silent: true,
          )!;
          await ctrl.switchHost(host.id, awaitConnect: true);
          await _waitFor(() => ctrl.state.isDshConnected && ctrl.state.sessions.any((s) => s.id == 'one'));
        }

        await connect(old);
        await _select(ctrl, 'one');
        final oldScope = ctrl.state.chatScope;
        ctrl.state = ctrl.state.copyWith(activePermissionId: 'read-only', isStreaming: true);
        await ctrl.setConversationPermission('workspace-write');
        expect(old.requests, isEmpty);
        ctrl.state = ctrl.state.copyWith(isStreaming: false);
        final originatingSend = ctrl.sendPrompt('old ordinary draft');
        await _waitFor(() => old.requests.isNotEmpty);
        expect(old.requests.single, (session: 'one', preset: 'workspace-write'));

        if (replacement != null) await connect(replacement);
        // Reuse the wire session ID on the other host. Comparing only the ID
        // would accept the old host's reply into the new connection.
        await _select(ctrl, replaceConnection ? 'one' : 'two');
        final currentScope = ctrl.state.chatScope;
        expect(currentScope, isNot(oldScope));
        ctrl.state = ctrl.state.copyWith(activePermissionId: 'read-only', isStreaming: true);
        await ctrl.setConversationPermission('workspace-write');
        const pending = (current: '当前：只读模式', next: '下一条：工作区内修改');
        expect(ordinaryStagedPermissionCopy(ctrl.state), pending);

        old.release.complete();
        final flushed = await old.didSendReceipt.future.timeout(const Duration(seconds: 4));
        if (!replaceConnection) expect(flushed, isTrue);
        expect(await originatingSend.timeout(const Duration(seconds: 4)), isFalse);
        expect(ctrl.state.chatScope, currentScope);
        expect(ctrl.state.activePermissionId, 'read-only',
            reason: 'old receipt cannot become current authority');
        expect(ctrl.state.nextChatControls?.scope, currentScope);
        expect(ordinaryStagedPermissionCopy(ctrl.state), pending);
        expect(old.requests, [(session: 'one', preset: 'workspace-write')]);
        expect(old.prompts, isEmpty);
        expect(old.otherWrites, isEmpty);
        if (replacement != null) {
          expect(replacement.requests, isEmpty);
          expect(replacement.prompts, isEmpty);
          expect(replacement.otherWrites, isEmpty);
        }
      },
    );
  }
}
