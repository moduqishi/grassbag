import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/data/grassbag_storage.dart';
import 'package:grassbag/state/app_state.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui/chat/chat_empty_state.dart';
import 'package:grassbag/ui/drawer/sessions_drawer.dart';
import 'package:grassbag/ui/shell/grassbag_shell.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _MockEphemeralHost {
  late HttpServer server;
  int get port => server.port;

  final List<Map<String, dynamic>> createPayloads = [];
  final List<String> deletedEphemeralIds = [];
  final List<String> deletedNormalIds = [];
  final List<Map<String, dynamic>> uploadedFiles = [];
  final List<String> readFileScopes = [];
  final List<Map<String, dynamic>> settingsWrites = [];
  final List<String> sentMessageSessionIds = [];
  final Set<String> expiredSessionIds = {};
  String currentBootId = 'boot-ephem-test';
  WebSocket? activeWs;
  int _ephemCounter = 0;

  Future<void> start() async {
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((req) async {
      final path = req.uri.path;
      Future<void> resJson(Map<String, dynamic> data, {int status = 200}) async {
        req.response.statusCode = status;
        req.response.headers.contentType = ContentType.json;
        req.response.write(jsonEncode(data));
        await req.response.close();
      }

      if (path == '/gbridge/v1/stream' && WebSocketTransformer.isUpgradeRequest(req)) {
        final ws = await WebSocketTransformer.upgrade(req);
        activeWs = ws;
        ws.listen((raw) {
          final msg = jsonDecode(raw as String) as Map<String, dynamic>;
          if (msg['op'] == 'hello') {
            ws.add(
              jsonEncode({
                'op': 'welcome',
                'v': 1,
                'bootId': currentBootId,
                'serverSeq': 1,
                'replayed': 0,
                'gap': false,
              }),
            );
          } else if (msg['op'] == 'ping') {
            ws.add(jsonEncode({'op': 'pong', 'id': msg['id']}));
          }
        });
        return;
      }

      if (path == '/gbridge/v1/capabilities') {
        await resJson({
          'v': 1,
          'bridgeVersion': '0.2.1',
          'dshVersion': '0.2.2-rc.5',
          'bootId': 'boot-ephem-test',
          'host': {
            'name': 'MacStudio',
            'platform': 'darwin',
            'arch': 'arm64',
            'isLocalAndroid': false,
          },
          'transport': {
            'wsPath': '/gbridge/v1/stream',
            'coalesceMs': 16,
            'replayCapacity': 200,
          },
          'domains': {
            'chat': {
              'ok': true,
              'features': ['steer', 'queue', 'fork', 'export', 'ephemeral'],
            },
            'files': {
              'ok': true,
              'features': ['workspaces', 'browse', 'upload'],
            },
          },
          'endpointsCount': 42,
        });
        return;
      }

      if (path == '/gbridge/v1/bootstrap') {
        await resJson({
          'v': 1,
          'capabilities': {
            'v': 1,
            'bridgeVersion': '0.2.1',
            'dshVersion': '0.2.2-rc.5',
            'bootId': 'boot-ephem-test',
            'host': {
              'name': 'MacStudio',
              'platform': 'darwin',
              'arch': 'arm64',
              'isLocalAndroid': false,
            },
            'transport': {
              'wsPath': '/gbridge/v1/stream',
              'coalesceMs': 16,
              'replayCapacity': 200,
            },
            'domains': {
              'chat': {'ok': true, 'features': ['ephemeral']},
              'files': {'ok': true, 'features': ['workspaces', 'upload']},
            },
            'endpointsCount': 42,
          },
          'sessions': [
            {
              'sessionId': 'sess-saved-1',
              'title': '常规历史项目对话',
              'workspaceId': 'ws-1',
              'workspaceName': 'grassbag',
              'cwd': '/Users/test/grassbag',
              'updatedAt': 1700000000000,
              'running': false,
            },
          ],
          'sessionsOk': true,
          'workspaces': [
            {
              'id': 'ws-1',
              'workspaceId': 'ws-1',
              'name': 'grassbag',
              'title': 'grassbag',
              'path': '/Users/test/grassbag',
              'rootPath': '/Users/test/grassbag',
              'explicit': true,
              'sessionIds': ['sess-saved-1'],
              'sessionCount': 1,
            },
          ],
          'workspacesOk': true,
          'models': {
            'default': {'provider': 'deepseek', 'model': 'deepseek-chat'},
            'routableProviders': ['deepseek'],
            'groups': [
              {
                'id': 'deepseek',
                'name': 'DeepSeek',
                'models': [
                  {'id': 'deepseek-chat', 'name': 'DeepSeek V3'},
                ],
              },
            ],
          },
          'modelsOk': true,
          'account': {'state': {'status': 'signed-in'}},
        });
        return;
      }

      if (req.method == 'GET' && path == '/gbridge/v1/sessions') {
        await resJson({
          'v': 1,
          'sessions': [
            {
              'sessionId': 'sess-saved-1',
              'title': '常规历史项目对话',
              'workspaceId': 'ws-1',
              'workspaceName': 'grassbag',
              'cwd': '/Users/test/grassbag',
              'updatedAt': 1700000000000,
              'running': false,
            },
          ],
        });
        return;
      }

      if (req.method == 'GET' && path == '/gbridge/v1/workspaces') {
        await resJson({
          'v': 1,
          'workspaces': [
            {
              'id': 'ws-1',
              'workspaceId': 'ws-1',
              'name': 'grassbag',
              'title': 'grassbag',
              'path': '/Users/test/grassbag',
              'rootPath': '/Users/test/grassbag',
              'explicit': true,
              'sessionIds': ['sess-saved-1'],
              'sessionCount': 1,
            },
          ],
        });
        return;
      }

      if (req.method == 'POST' && path == '/gbridge/v1/sessions') {
        final raw = await utf8.decoder.bind(req).join();
        final body = jsonDecode(raw) as Map<String, dynamic>;
        createPayloads.add(body);
        final isEphem = body['ephemeral'] == true;
        final sid = isEphem ? 'ephem-live-${++_ephemCounter}' : 'normal-live-${++_ephemCounter}';
        await resJson(
          {
            'v': 1,
            'session': {
              'sessionId': sid,
              'ephemeral': isEphem,
              'cwd': isEphem
                  ? '/tmp/grassbag-ephemeral/ephem-box-$_ephemCounter'
                  : '/Users/test/grassbag',
            },
          },
          status: 201,
        );
        return;
      }

      if (req.method == 'POST' && path == '/gbridge/v1/uploads') {
        final bytes = await req.fold<List<int>>(<int>[], (a, b) => a..addAll(b));
        uploadedFiles.add({
          'sessionId': req.uri.queryParameters['sessionId'],
          'filename': req.uri.queryParameters['filename'],
          'size': bytes.length,
        });
        await resJson({'v': 1, 'receiptId': 'rcpt-temp-file-1'});
        return;
      }

      if (req.method == 'POST' && path.endsWith('/messages')) {
        final segs = req.uri.pathSegments;
        final sessIdx = segs.indexOf('sessions');
        final sid = sessIdx >= 0 && sessIdx + 1 < segs.length ? segs[sessIdx + 1] : '';
        sentMessageSessionIds.add(sid);
        if (expiredSessionIds.contains(sid)) {
          await resJson(
            {
              'v': 1,
              'error': {
                'code': 'gbridge/ephemeral_expired',
                'message': '临时聊天会话已过期并自动清理',
              },
            },
            status: 410,
          );
          return;
        }
        await resJson({
          'v': 1,
          'result': {'accepted': true},
        });
        return;
      }

      if (req.method == 'PATCH' && path.startsWith('/gbridge/v1/settings')) {
        final raw = await utf8.decoder.bind(req).join();
        settingsWrites.add(jsonDecode(raw) as Map<String, dynamic>);
        await resJson({'v': 1, 'ok': true});
        return;
      }

      if (req.method == 'PUT' && path.endsWith('/permission')) {
        await resJson({'v': 1, 'ok': true});
        return;
      }

      if (req.method == 'GET' && path.contains('/workspaces/') && path.endsWith('/files/read')) {
        final segs = req.uri.pathSegments;
        final wsIdx = segs.indexOf('workspaces');
        final scopeId = wsIdx >= 0 && wsIdx + 1 < segs.length ? segs[wsIdx + 1] : '';
        readFileScopes.add(scopeId);
        await resJson({
          'v': 1,
          'file': {
            'path': req.uri.queryParameters['path'] ?? 'scratch.md',
            'text': 'from-scope:$scopeId',
            'lines': 1,
            'eof': true,
          },
        });
        return;
      }

      if (req.method == 'DELETE' && path.startsWith('/gbridge/v1/sessions/')) {
        final sid = Uri.decodeComponent(path.substring('/gbridge/v1/sessions/'.length));
        if (req.uri.queryParameters['ephemeral'] == 'true') {
          deletedEphemeralIds.add(sid);
        } else {
          deletedNormalIds.add(sid);
        }
        await resJson({'v': 1, 'deleted': true, 'ephemeral': req.uri.queryParameters['ephemeral'] == 'true'});
        return;
      }

      if (path.endsWith('/turns')) {
        final sid = path.split('/')[4];
        await resJson({
          'v': 1,
          'sessionId': sid,
          'hasMore': false,
          'turns': [
            {
              'turnId': 't-1',
              'status': 'completed',
              'userMessage': {'id': 'u-1', 'text': '历史提问'},
              'assistantText': '历史回答',
              'steps': const [],
            },
          ],
        });
        return;
      }

      await resJson({'v': 1});
    });
  }

  Future<void> stop() => server.close(force: true);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late HttpOverrides? prevHttpOverrides;

  setUp(() {
    prevHttpOverrides = HttpOverrides.current;
    HttpOverrides.global = null;
    SharedPreferences.setMockInitialValues({});
    GrassBagController.disableAutoAppUpdateCheck = true;
    GrassBagController.allowLoopbackRemoteForTest = true;
  });

  tearDown(() {
    HttpOverrides.global = prevHttpOverrides;
    GrassBagController.allowLoopbackRemoteForTest = false;
  });

  Future<void> waitUntil(
    bool Function() predicate, {
    Duration timeout = const Duration(seconds: 4),
  }) async {
    final deadline = DateTime.now().add(timeout);
    while (DateTime.now().isBefore(deadline)) {
      if (predicate()) return;
      await Future<void>.delayed(const Duration(milliseconds: 25));
    }
  }

  test('Temporary chat enforces zero local persistence and auto-cleans server session & files on every close trigger', () async {
    final mockHost = _MockEphemeralHost();
    await mockHost.start();
    addTearDown(mockHost.stop);

    final container = ProviderContainer();
    addTearDown(container.dispose);
    final ctrl = container.read(appProvider.notifier);
    await Future<void>.delayed(const Duration(milliseconds: 60));

    final addedHost = ctrl.addRemoteHost(
      'http://127.0.0.1:${mockHost.port}/?token=test-tok',
      name: 'MacStudio',
      autoProbe: false,
      silent: true,
    )!;
    await ctrl.switchHost(addedHost.id, awaitConnect: true);
    await waitUntil(() => container.read(appProvider).sessions.any((s) => s.id == 'sess-saved-1'));

    // Type a normal draft in standard New Chat before entering Temporary Chat.
    ctrl.startNewChat();
    ctrl.setComposerDraftForActiveHost('常规项目持久化草稿');
    expect(ctrl.getComposerDraftForActiveHost(), '常规项目持久化草稿');

    // 1. Enter Temporary Chat via `/temp` slash command!
    final slashOk = await ctrl.sendPrompt('/temp');
    expect(slashOk, isTrue);
    expect(container.read(appProvider).isTemporaryChat, isTrue);
    expect(ctrl.getComposerDraftForActiveHost(), isEmpty);

    // Type a secret temporary draft -> must stay purely in memory and NEVER touch SharedPreferences!
    ctrl.setComposerDraftForActiveHost('绝密临时草稿-不应落盘');
    expect(ctrl.getComposerDraftForActiveHost(), '绝密临时草稿-不应落盘');

    // Attach a temporary document + send message in Temporary Chat!
    ctrl.addPendingAttachment(
      ComposerAttachment(
        id: 'att-secret-1',
        name: 'secret-notes.txt',
        mimeType: 'text/plain',
        sizeBytes: 18,
        bytes: Uint8List.fromList(utf8.encode('top-secret-payload')),
      ),
    );
    final sentOk = await ctrl.sendPrompt('请分析这份绝密临时材料');
    expect(sentOk, isTrue);

    final activeTempState = container.read(appProvider);
    expect(activeTempState.isTemporaryChat, isTrue);
    expect(activeTempState.activeSessionId, 'ephem-live-1');
    expect(activeTempState.temporaryChatCwd, '/tmp/grassbag-ephemeral/ephem-box-1');
    // Server received `ephemeral: true` and NO persistent workspaceId/cwd!
    expect(mockHost.createPayloads.single['ephemeral'], isTrue);
    expect(mockHost.createPayloads.single.containsKey('workspaceId'), isFalse);
    expect(mockHost.createPayloads.single.containsKey('cwd'), isFalse);
    expect(mockHost.uploadedFiles.single['sessionId'], 'ephem-live-1');

    // Temporary session MUST NEVER appear in sidebar `state.sessions`!
    expect(activeTempState.sessions.any((s) => s.id == 'ephem-live-1'), isFalse);
    expect(activeTempState.sessions.map((s) => s.id), ['sess-saved-1']);

    // History-persisting actions (fork / rename / pin) must be blocked in Temporary Chat.
    expect(await ctrl.forkActiveSession(), isFalse);

    // Flush storage timers and verify ZERO trace of `ephem-live-1`, secret prompt, or secret draft on disk!
    await Future<void>.delayed(const Duration(milliseconds: 600));
    final prefs = await SharedPreferences.getInstance();
    for (final key in prefs.getKeys()) {
      final rawVal = prefs.get(key)?.toString() ?? '';
      expect(rawVal.contains('ephem-live-1'), isFalse, reason: 'SharedPreferences key $key leaked ephemeral sessionId');
      expect(rawVal.contains('绝密临时'), isFalse, reason: 'SharedPreferences key $key leaked ephemeral text');
    }
    final offlineHist = await GrassBagStorage.instance.loadOfflineHistory();
    expect(jsonEncode(offlineHist).contains('ephem-live-1'), isFalse);
    final outbox = await GrassBagStorage.instance.loadPendingOutbox();
    expect(jsonEncode(outbox).contains('绝密临时'), isFalse);

    // 2. Closing Temporary Chat via `exitTemporaryChat()` immediately fires DELETE ?ephemeral=true,
    //    clears turns & temporary draft, and restores the user's normal `__new__` draft!
    ctrl.exitTemporaryChat();
    await Future<void>.delayed(const Duration(milliseconds: 50));

    final afterExit = container.read(appProvider);
    expect(afterExit.isTemporaryChat, isFalse);
    expect(afterExit.activeSessionId, isNull);
    expect(afterExit.temporaryChatCwd, isNull);
    expect(afterExit.turns, isEmpty);
    expect(mockHost.deletedEphemeralIds, ['ephem-live-1']);
    expect(ctrl.getComposerDraftForActiveHost(), '常规项目持久化草稿');

    // 3. Start a second Temporary Chat and switch directly to a historical session (`selectSession`)
    //    -> must ALSO automatically shred `ephem-live-2` on the server!
    ctrl.startTemporaryChat();
    expect(await ctrl.sendPrompt('第二轮临时秘密提问'), isTrue);
    expect(container.read(appProvider).activeSessionId, 'ephem-live-2');

    ctrl.selectSession('sess-saved-1');
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(container.read(appProvider).isTemporaryChat, isFalse);
    expect(container.read(appProvider).activeSessionId, 'sess-saved-1');
    expect(mockHost.deletedEphemeralIds, ['ephem-live-1', 'ephem-live-2']);
  });

  testWidgets('Empty state toggle, sidebar incognito button, and active shell banner clean up Temporary Chat in 1 tap', (tester) async {
    await tester.binding.setSurfaceSize(const Size(430, 932));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    final mockHost = _MockEphemeralHost();
    late ProviderContainer container;
    late GrassBagController ctrl;
    await tester.runAsync(() async {
      await mockHost.start();
      container = ProviderContainer();
      ctrl = container.read(appProvider.notifier);
      await Future<void>.delayed(const Duration(milliseconds: 60));
      final addedHost = ctrl.addRemoteHost(
        'http://127.0.0.1:${mockHost.port}/?token=test-tok',
        name: 'MacStudio',
        autoProbe: false,
        silent: true,
      )!;
      await ctrl.switchHost(addedHost.id, awaitConnect: true);
      await waitUntil(() => container.read(appProvider).sessions.any((s) => s.id == 'sess-saved-1'));
    });
    addTearDown(() async {
      container.dispose();
      await mockHost.stop();
    });
    ctrl.startNewChat();
    final darkTheme = GrassBagTokens.resolve(GrassBagAccent.teal, Brightness.dark).toMaterialTheme();

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          theme: darkTheme,
          home: Scaffold(
            body: ChatEmptyState(onSuggestionTap: (_) {}),
          ),
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 100));

    // 1. Tap Empty State "临时聊天" setup chip -> morphs Empty State into Temporary Chat mode!
    expect(find.byKey(const ValueKey('empty-temp-chat-toggle')), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('empty-temp-chat-toggle')));
    await tester.pump(const Duration(milliseconds: 120));

    expect(container.read(appProvider).isTemporaryChat, isTrue);
    expect(find.text('临时聊天已开启'), findsOneWidget);
    expect(find.textContaining('独立临时沙箱目录'), findsOneWidget);

    // 2. Verify Drawer incognito quick button toggles cleanly too!
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          theme: darkTheme,
          home: Scaffold(
            body: SizedBox(
              width: 320,
              height: 800,
              child: SessionsSidebar(
                isTabletDocked: true,
                onOpenFeatures: () {},
                onOpenHostsSettings: () {},
                onOpenSettings: () {},
                onOpenTerminal: () {},
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.byKey(const ValueKey('drawer-temp-chat-btn')), findsOneWidget);
    // Tap to exit -> tap again to re-enter
    await tester.tap(find.byKey(const ValueKey('drawer-temp-chat-btn')));
    await tester.pump(const Duration(milliseconds: 80));
    expect(container.read(appProvider).isTemporaryChat, isFalse);

    await tester.tap(find.byKey(const ValueKey('drawer-temp-chat-btn')));
    await tester.pump(const Duration(milliseconds: 80));
    expect(container.read(appProvider).isTemporaryChat, isTrue);

    // 3. Mount full GrassBagShell, send a temporary prompt, verify active incognito banner & 1-tap "结束并清理"!
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          theme: darkTheme,
          home: const GrassBagShell(),
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 200));

    await tester.runAsync(() async {
      await ctrl.sendPrompt('测试顶部一键结束并清理按钮');
    });
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));

    expect(container.read(appProvider).activeSessionId, 'ephem-live-1');
    expect(find.text('结束并清理'), findsOneWidget);
    expect(find.byKey(const ValueKey('exit-temp-chat-btn')), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('exit-temp-chat-btn')));
    await tester.pump();
    await tester.runAsync(() async {
      await Future<void>.delayed(const Duration(milliseconds: 60));
    });
    await tester.pump(const Duration(milliseconds: 350));

    expect(container.read(appProvider).isTemporaryChat, isFalse);
    expect(container.read(appProvider).activeSessionId, isNull);
    expect(container.read(appProvider).turns, isEmpty);
    expect(mockHost.deletedEphemeralIds, ['ephem-live-1']);

    // Let the auto-dismissing toast timer complete before testWidgets checks pending timers.
    await tester.pump(const Duration(seconds: 4));
  });

  test('Temporary Chat isolates file preview scope, @ references, and zero-persistence permission/model toggles', () async {
    final mockHost = _MockEphemeralHost();
    await mockHost.start();
    addTearDown(mockHost.stop);

    final container = ProviderContainer();
    addTearDown(container.dispose);
    final ctrl = container.read(appProvider.notifier);
    await Future<void>.delayed(const Duration(milliseconds: 60));

    final addedHost = ctrl.addRemoteHost(
      'http://127.0.0.1:${mockHost.port}/?token=test-tok',
      name: 'MacStudio',
      autoProbe: false,
      silent: true,
    )!;
    await ctrl.switchHost(addedHost.id, awaitConnect: true);
    await waitUntil(() => container.read(appProvider).sessions.any((s) => s.id == 'sess-saved-1'));

    // Enter Temporary Chat BEFORE Turn 1:
    // - File reads must NOT leak files from the regular persistent workspace (`/Users/test/grassbag`)
    // - `@` references must NOT leak regular workspace files or persistent session history
    // - Permission & model switches must NOT write to persistent `settings.yml`
    ctrl.startTemporaryChat(announce: false);
    expect(container.read(appProvider).isTemporaryChat, isTrue);

    final preTurnFile = await ctrl.readWorkspaceFileContent('secret.txt');
    expect(preTurnFile, '未选择工作区');
    expect(mockHost.readFileScopes, isEmpty);

    final preTurnRefs = await ctrl.fetchSessionReferences('');
    expect(preTurnRefs, isEmpty);

    await ctrl.setPermission('auto');
    expect(container.read(appProvider).activePermissionId, 'auto');
    await ctrl.setModel('DeepSeek V3', 'V3', provider: 'deepseek', modelId: 'deepseek-chat', silent: true);
    expect(mockHost.settingsWrites, isEmpty);

    // Send Turn 1 in Temporary Chat -> file preview resolves strictly against `ephem-live-1`!
    final sent = await ctrl.sendPrompt('在沙箱生成一个文件');
    expect(sent, isTrue);
    expect(container.read(appProvider).activeSessionId, 'ephem-live-1');

    final ephemFile = await ctrl.readWorkspaceFileContent('scratch.md');
    expect(ephemFile, 'from-scope:ephem-live-1');
    expect(mockHost.readFileScopes, ['ephem-live-1']);
  });

  test('Temporary Chat transparently recovers on 410 ephemeral_expired, bootId restart, and async working-directory error', () async {
    final mockHost = _MockEphemeralHost();
    await mockHost.start();
    addTearDown(mockHost.stop);

    final container = ProviderContainer();
    addTearDown(container.dispose);
    final ctrl = container.read(appProvider.notifier);
    await Future<void>.delayed(const Duration(milliseconds: 60));

    final addedHost = ctrl.addRemoteHost(
      'http://127.0.0.1:${mockHost.port}/?token=test-tok',
      name: 'MacStudio',
      autoProbe: false,
      silent: true,
    )!;
    await ctrl.switchHost(addedHost.id, awaitConnect: true);
    await waitUntil(() => container.read(appProvider).sessions.any((s) => s.id == 'sess-saved-1'));

    // 1. Start Temporary Chat & send Turn 1 (`ephem-live-1`)
    ctrl.startTemporaryChat(announce: false);
    final firstSent = await ctrl.sendPrompt('第一句临时消息');
    expect(firstSent, isTrue);
    expect(container.read(appProvider).activeSessionId, 'ephem-live-1');
    expect(container.read(appProvider).pendingOutbox, isEmpty);

    // Finish turn 1 cleanly so sendPrompt is not in streaming queue mode
    mockHost.activeWs!.add(
      jsonEncode({
        'op': 'event',
        'seq': 2,
        'channel': 'session:ephem-live-1',
        'type': 'turn.completed',
        'data': {
          'sessionId': 'ephem-live-1',
          'turnId': 't-1',
        },
      }),
    );
    await waitUntil(() => !container.read(appProvider).isStreaming);

    // 2. Expire `ephem-live-1` on the server (HTTP 410) -> sending Turn 2 transparently creates
    //    `ephem-live-2` and delivers the prompt on the very first attempt!
    mockHost.expiredSessionIds.add('ephem-live-1');
    final recovered = await ctrl.sendPrompt('锁屏回来后的第二句');
    expect(recovered, isTrue);
    expect(container.read(appProvider).isTemporaryChat, isTrue);
    expect(container.read(appProvider).activeSessionId, 'ephem-live-2');
    expect(mockHost.sentMessageSessionIds, ['ephem-live-1', 'ephem-live-1', 'ephem-live-2']);
    expect(container.read(appProvider).pendingOutbox, isEmpty);

    // 3. Simulate async `working-directory: directory does not exist` error from an older remote server
    //    -> immediately detaches poisoned `ephem-live-2` while preserving Temporary Chat mode!
    mockHost.activeWs!.add(
      jsonEncode({
        'op': 'event',
        'seq': 3,
        'channel': 'session:ephem-live-2',
        'type': 'turn.completed',
        'data': {
          'sessionId': 'ephem-live-2',
          'turnId': 't-2',
          'errorMessage':
              '[UNKNOWN] working-directory: directory does not exist: "/tmp/grassbag-ephemeral/ephem-box-2"; the current working directory "/tmp/grassbag-ephemeral/ephem-box-2" is also unavailable',
        },
      }),
    );
    await waitUntil(() => container.read(appProvider).activeSessionId == null);
    expect(container.read(appProvider).isTemporaryChat, isTrue);

    // Sending again immediately spawns clean `ephem-live-3`
    final thirdSent = await ctrl.sendPrompt('自动重置后再发一句');
    expect(thirdSent, isTrue);
    expect(container.read(appProvider).activeSessionId, 'ephem-live-3');

    // 4. Simulate host restart (`bootId` change on WS welcome) -> detaches dead `ephem-live-3`
    mockHost.currentBootId = 'boot-ephem-restarted-2';
    mockHost.activeWs!.add(
      jsonEncode({
        'op': 'welcome',
        'v': 1,
        'bootId': mockHost.currentBootId,
        'serverSeq': 1,
        'replayed': 0,
        'gap': false,
      }),
    );
    await waitUntil(() => container.read(appProvider).activeSessionId == null);
    expect(container.read(appProvider).isTemporaryChat, isTrue);
  });
}
