import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/state/app_state.dart';
import 'package:grassbag/ui/common/grassbag_sheets.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/loopback_http.dart';

Future<void> _until(bool Function() ready) async {
  for (var i = 0; i < 150; i++) {
    if (ready()) return;
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
  expect(ready(), isTrue);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test(
      'ordinary deferred permission distinguishes reject, late valid receipt, and newer selection',
      () async {
    SharedPreferences.setMockInitialValues({});
    GrassBagController.disableAutoAppUpdateCheck = true;
    GrassBagController.allowLoopbackRemoteForTest = true;
    final prev = HttpOverrides.current;
    HttpOverrides.global = LoopbackHttpOverrides();
    addTearDown(() {
      GrassBagController.disableAutoAppUpdateCheck = false;
      GrassBagController.allowLoopbackRemoteForTest = false;
      HttpOverrides.global = prev;
    });
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final pending = Completer<void>();
    final attempted = <String>[];
    final promptPosts = <String>[];
    var effective = 'read-only';
    addTearDown(() async {
      if (!pending.isCompleted) pending.complete();
      await server.close(force: true);
    });
    server.listen((req) async {
      final path = req.uri.path;
      if (path.endsWith('/stream') &&
          WebSocketTransformer.isUpgradeRequest(req)) {
        final ws = await WebSocketTransformer.upgrade(req);
        ws.listen((raw) {
          final msg = jsonDecode(raw as String);
          if (msg['op'] == 'hello') {
            ws.add(jsonEncode({
              'op': 'welcome',
              'v': 1,
              'bootId': 'perm-ack',
              'currentSeq': 1,
              'pendingInteractions': []
            }));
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
          'bootId': 'perm-ack',
          'host': {
            'name': 'Permission fixture',
            'platform': 'linux',
            'arch': 'x64'
          },
          'transport': {'wsPath': '/gbridge/v1/stream'},
          'domains': {
            'chat': {
              'ok': true,
              'features': ['streaming', 'turns']
            }
          },
        };
      } else if (path.endsWith('/sessions')) {
        json = {
          'v': 1,
          'sessions': [
            {
              'sessionId': 'one',
              'title': 'one',
              'running': false,
              'updatedAt': 10
            }
          ]
        };
      } else if (path.endsWith('/turns')) {
        json = {'v': 1, 'sessionId': 'one', 'turns': [], 'hasMore': false};
      } else if (path.endsWith('/input-state')) {
        json = {
          'sessionId': 'one',
          'running': false,
          'queued': 0,
          'pendingInput': 0
        };
      } else if (path.endsWith('/permission') && req.method == 'PUT') {
        final spec = jsonDecode(await utf8.decoder.bind(req).join()) as Map;
        final choice = spec['preset'] as String;
        attempted.add(choice);
        if (attempted.length == 1) {
          // HTTP success for the wrong session is not an acknowledgement.
          json = {'ok': true, 'sessionId': 'old-session', 'preset': choice};
        } else {
          await pending.future;
          effective = choice;
          json = {'ok': true, 'sessionId': 'one', 'preset': choice};
        }
      } else if (req.method == 'POST' && path.contains('/sessions/one/')) {
        promptPosts.add(path);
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
      name: 'Permission fixture',
      autoProbe: false,
      silent: true,
    )!;
    await ctrl.switchHost(host.id, awaitConnect: true);
    await _until(() =>
        ctrl.state.isDshConnected &&
        ctrl.state.sessions.any((s) => s.id == 'one'));
    ctrl.selectSession('one', includeWorkbench: false);
    await _until(() =>
        ctrl.state.activeSessionId == 'one' && !ctrl.state.loadingSession);
    ctrl.state =
        ctrl.state.copyWith(activePermissionId: effective, isStreaming: true);
    await ctrl.setConversationPermission('workspace-write');
    expect(attempted, isEmpty);
    expect(ordinaryStagedPermissionCopy(ctrl.state),
        (current: '当前：只读模式', next: '下一条：工作区内修改'));
    ctrl.state = ctrl.state.copyWith(isStreaming: false);
    expect(await ctrl.sendPrompt('draft'), isFalse);
    expect(ctrl.state.activePermissionId, effective);
    expect(ordinaryStagedPermissionCopy(ctrl.state),
        (current: '当前：只读模式', next: '下一条：工作区内修改'));

    final sending = ctrl.sendPrompt('draft');
    await _until(() => attempted.length == 2);
    await ctrl.setConversationPermission('read-only');
    expect(ctrl.state.activePermissionId, effective);
    expect(ctrl.state.nextChatControls?.permission, 'read-only');
    pending.complete();
    expect(await sending, isFalse);
    expect(promptPosts, isEmpty,
        reason: 'superseded attempt must never send the draft');
    expect(attempted, ['workspace-write', 'workspace-write']);
    expect(effective, 'workspace-write');
    expect(ctrl.state.nextChatControls?.permission, 'read-only');
    expect(ctrl.state.activePermissionId, effective,
        reason:
            'a valid current-session receipt is host truth even when the next choice changed');
    expect(ordinaryStagedPermissionCopy(ctrl.state),
        (current: '当前：工作区内修改', next: '下一条：只读模式'));
  });
}
