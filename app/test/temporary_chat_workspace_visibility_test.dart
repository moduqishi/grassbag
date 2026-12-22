import 'dart:convert';
import 'dart:io';

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/data/grassbag_storage.dart';
import 'package:grassbag/state/app_state.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui/common/preview_highlight_utils.dart';
import 'package:grassbag/ui/common/temporary_attachment_preview.dart';
import 'package:grassbag/ui/detail/session_detail_page.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/loopback_http.dart';

class _TempWorkspaceHost {
  HttpServer? _server;
  final List<WebSocket> _sockets = [];
  int _seq = 1;

  int get port => _server!.port;
  String sessionId = 'ephem-vis-1';
  String scratchCwd = '/private/tmp/grassbag-ephemeral/ephem-vis-1';
  bool returnEmptyTurnsPage = false;

  final Map<String, String> scratchFiles = <String, String>{};
  final List<String> treeRequests = <String>[];
  final List<String> changesRequests = <String>[];
  final List<String> writePaths = <String>[];
  final List<String> mutatePaths = <String>[];
  final List<String> archiveListPaths = <String>[];
  final List<String> archiveEntryPaths = <String>[];
  final List<String> deletedEphemeralIds = <String>[];

  Future<void> start() async {
    _server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    _server!.listen(_handleRequest);
  }

  Future<void> close() async {
    for (final ws in List<WebSocket>.of(_sockets)) {
      try {
        await ws.close();
      } catch (_) {}
    }
    _sockets.clear();
    await _server?.close(force: true);
    _server = null;
  }

  void pushSessionFrame(String type, Map<String, dynamic> data) {
    final payload = jsonEncode({
      'op': 'event',
      'v': 1,
      'type': type,
      'channel': 'session:$sessionId',
      'seq': ++_seq,
      'data': data,
    });
    for (final ws in List<WebSocket>.of(_sockets)) {
      try {
        ws.add(payload);
      } catch (_) {}
    }
  }

  Future<void> _handleRequest(HttpRequest req) async {
    final path = req.uri.path;
    final method = req.method;

    if (path == '/gbridge/v1/stream' && WebSocketTransformer.isUpgradeRequest(req)) {
      final ws = await WebSocketTransformer.upgrade(req);
      _sockets.add(ws);
      ws.listen(
        (raw) {
          try {
            final msg = jsonDecode(raw.toString()) as Map<String, dynamic>;
            if (msg['op'] == 'hello') {
              ws.add(jsonEncode({
                'op': 'welcome',
                'v': 1,
                'bootId': 'boot-temp-vis-1',
                'serverSeq': 1,
                'replayed': 0,
                'gap': false,
              }));
            } else if (msg['op'] == 'ping') {
              ws.add(jsonEncode({'op': 'pong', 'id': msg['id']}));
            }
          } catch (_) {}
        },
        onDone: () => _sockets.remove(ws),
        onError: (_) => _sockets.remove(ws),
      );
      return;
    }

    Future<Map<String, dynamic>> readJson() async {
      final raw = await utf8.decoder.bind(req).join();
      if (raw.trim().isEmpty) return <String, dynamic>{};
      return Map<String, dynamic>.from(jsonDecode(raw) as Map);
    }

    Future<void> writeJson(Object body, {int status = 200}) async {
      req.response.statusCode = status;
      req.response.headers.contentType = ContentType.json;
      req.response.write(jsonEncode(body));
      await req.response.close();
    }

    if (path == '/gbridge/v1/capabilities') {
      await writeJson({
        'v': 1,
        'bridgeVersion': '0.2.1',
        'dshVersion': '0.2.2-rc.5',
        'bootId': 'boot-temp-vis-1',
        'host': {
          'name': 'TempVisHost',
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
            'features': ['steer', 'queue', 'fork', 'ephemeral', 'ephemeralAttachmentCleanup', 'ephemeralSessionModel'],
          },
          'files': {
            'ok': true,
            'features': ['workspaces', 'browse', 'upload', 'search'],
          },
        },
        'endpointsCount': 42,
      });
      return;
    }

    if (path == '/gbridge/v1/bootstrap') {
      await writeJson({
        'v': 1,
        'sessions': [
          {
            'id': 'normal-1',
            'title': '普通历史会话',
            'workspaceId': 'ws-normal',
            'cwd': '/Users/test/normal-project',
            'updatedAt': DateTime.now().millisecondsSinceEpoch,
          },
        ],
        'workspaces': [
          {
            'id': 'ws-normal',
            'name': 'normal-project',
            'path': '/Users/test/normal-project',
            'sessionIds': ['normal-1'],
          },
        ],
        'models': {
          'groups': [
            {
              'id': 'deepseek',
              'name': 'DeepSeek',
              'models': [
                {'id': 'deepseek-chat', 'name': 'DeepSeek V3'},
              ],
            },
          ],
          'routableProviders': ['deepseek'],
          'default': {'provider': 'deepseek', 'model': 'deepseek-chat'},
        },
        'permissions': {
          'catalog': {
            'defaultPreset': 'workspace-write',
            'options': [
              {'value': 'read-only', 'name': '只读'},
              {'value': 'workspace-write', 'name': '工作区可写'},
            ],
          },
        },
        'presets': {
          'items': [
            {'id': 'standard', 'name': 'Standard', 'enabled': true, 'isDefault': true},
          ],
        },
      });
      return;
    }

    if (method == 'GET' && path == '/gbridge/v1/sessions') {
      await writeJson({
        'v': 1,
        'sessions': [
          {
            'id': 'normal-1',
            'title': '普通历史会话',
            'workspaceId': 'ws-normal',
            'cwd': '/Users/test/normal-project',
            'updatedAt': DateTime.now().millisecondsSinceEpoch,
          },
        ],
      });
      return;
    }

    if (method == 'GET' && path == '/gbridge/v1/workspaces') {
      await writeJson({
        'v': 1,
        'workspaces': [
          {
            'id': 'ws-normal',
            'name': 'normal-project',
            'path': '/Users/test/normal-project',
            'sessionIds': ['normal-1'],
          },
        ],
      });
      return;
    }

    if (path == '/gbridge/v1/settings/manifest') {
      await writeJson({
        'v': 1,
        'sections': [
          {'id': 'general', 'title': '通用', 'order': 1},
        ],
      });
      return;
    }

    if (path == '/gbridge/v1/speech/config') {
      await writeJson({'v': 1, 'configured': true});
      return;
    }

    if (method == 'POST' && path == '/gbridge/v1/sessions') {
      final body = await readJson();
      final isEphem = body['ephemeral'] == true;
      await writeJson(
        {
          'v': 1,
          'session': {
            'sessionId': isEphem ? sessionId : 'normal-new',
            'cwd': isEphem ? scratchCwd : '/Users/test/normal-project',
            'ephemeral': isEphem,
            if (isEphem) 'ephemeralLease': 'lease-vis-1',
          },
        },
        status: 201,
      );
      return;
    }

    if (method == 'POST' && path == '/gbridge/v1/sessions/$sessionId/messages') {
      await readJson();
      await writeJson({'v': 1, 'accepted': true, 'turnId': 'turn-1'});
      return;
    }

    if (method == 'GET' && path == '/gbridge/v1/sessions/$sessionId/turns') {
      await writeJson({
        'v': 1,
        'sessionId': sessionId,
        'turns': returnEmptyTurnsPage
            ? <dynamic>[]
            : [
                {
                  'turnId': 'turn-1',
                  'status': 'completed',
                  'userMessage': {'id': 'u1', 'text': '写一个临时文件'},
                  'assistantText': '已经帮你写入临时工作区了。',
                  'steps': [
                    {
                      'kind': 'tool',
                      'id': 'tool-1',
                      'name': 'write_file',
                      'status': 'completed',
                      'summary': 'index.html',
                    },
                  ],
                },
              ],
        'hasMore': false,
      });
      return;
    }

    if (method == 'GET' && path == '/gbridge/v1/sessions/$sessionId/references') {
      // Simulate host returning empty references so App falls back to active temp workspace tree
      await writeJson({'v': 1, 'files': <dynamic>[], 'sessions': <dynamic>[]});
      return;
    }

    if (method == 'DELETE' && path == '/gbridge/v1/sessions/$sessionId') {
      deletedEphemeralIds.add(sessionId);
      scratchFiles.clear();
      await writeJson({'v': 1, 'deleted': true, 'ephemeral': true});
      return;
    }

    if (method == 'GET' && path == '/gbridge/v1/workspaces/$sessionId/files/tree') {
      treeRequests.add('${req.uri.queryParameters['path'] ?? '.'}|sid=${req.uri.queryParameters['sessionId'] ?? ''}');
      final entries = scratchFiles.keys.toList()..sort();
      await writeJson({
        'v': 1,
        'entries': [
          for (final name in entries)
            {
              'name': name,
              'path': name,
              'type': 'file',
              'size': utf8.encode(scratchFiles[name] ?? '').length,
            },
        ],
      });
      return;
    }

    if (method == 'GET' && path == '/gbridge/v1/workspaces/$sessionId/files/changes') {
      changesRequests.add(req.uri.queryParameters['scope'] ?? 'uncommitted');
      final entries = scratchFiles.keys.toList()..sort();
      await writeJson({
        'v': 1,
        'changes': {
          'base': null,
          'source': 'ephemeral-scratch',
          'files': [
            for (final name in entries)
              {
                'path': name,
                'status': 'added',
                'untracked': true,
                'additions': (scratchFiles[name] ?? '').isEmpty
                    ? 0
                    : (scratchFiles[name] ?? '').split('\n').length,
                'deletions': 0,
                'patch': '@@ -0,0 +1,1 @@\n+${scratchFiles[name] ?? ''}',
              },
          ],
        },
      });
      return;
    }

    if (method == 'PUT' && path == '/gbridge/v1/workspaces/$sessionId/files/content') {
      final body = await readJson();
      final p = body['path']?.toString() ?? '';
      writePaths.add(p);
      scratchFiles[p] = body['content']?.toString() ?? '';
      await writeJson({'v': 1, 'saved': true, 'path': p, 'bytes': scratchFiles[p]!.length, 'mtimeMs': 12345});
      return;
    }

    if (method == 'POST' && path == '/gbridge/v1/workspaces/$sessionId/files/mutate') {
      final body = await readJson();
      final p = body['path']?.toString() ?? '';
      mutatePaths.add('${body['action']}:$p:${body['newPath'] ?? ''}');
      if (body['action'] == 'create') {
        scratchFiles[p] = body['content']?.toString() ?? '';
      }
      await writeJson({'v': 1, 'action': body['action'], 'path': p});
      return;
    }

    if (method == 'GET' && path == '/gbridge/v1/workspaces/$sessionId/files/archive/list') {
      final p = req.uri.queryParameters['path'] ?? '';
      archiveListPaths.add(p);
      await writeJson({
        'v': 1,
        'path': p,
        'archive': {'entries': <dynamic>[]},
      });
      return;
    }

    if (method == 'GET' && path == '/gbridge/v1/workspaces/$sessionId/files/archive/entry') {
      final p = req.uri.queryParameters['path'] ?? '';
      archiveEntryPaths.add(p);
      req.response.statusCode = 200;
      req.response.add(utf8.encode('zip-entry-bytes'));
      await req.response.close();
      return;
    }

    if (path.endsWith('/git/status')) {
      await writeJson({'v': 1, 'isRepo': false});
      return;
    }

    await writeJson({'v': 1});
  }
}

Future<void> _waitUntil(bool Function() cond, {Duration timeout = const Duration(seconds: 5)}) async {
  final deadline = DateTime.now().add(timeout);
  while (DateTime.now().isBefore(deadline)) {
    if (cond()) return;
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
}

Future<GrassBagController> _connectTempHost(
  _TempWorkspaceHost host,
  ProviderContainer container,
) async {
  final ctrl = container.read(appProvider.notifier);
  await Future<void>.delayed(Duration.zero);
  final added = ctrl.addRemoteHost(
    'http://127.0.0.1:${host.port}/?token=tok-vis',
    name: 'TempVisHost',
    autoProbe: false,
    silent: true,
  )!;
  await ctrl.switchHost(added.id, awaitConnect: true);
  await _waitUntil(
    () =>
        container.read(appProvider).connectionPhase == ConnectionPhase.connected &&
        container.read(appProvider).sessions.any((s) => s.id == 'normal-1'),
  );
  return ctrl;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late HttpOverrides? prevHttpOverrides;
  const nativeEvents = MethodChannel('dev.grassbag/native_events');
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  setUp(() {
    messenger.setMockMethodCallHandler(nativeEvents, (_) async => null);
    prevHttpOverrides = HttpOverrides.current;
    HttpOverrides.global = LoopbackHttpOverrides();
    SharedPreferences.setMockInitialValues(<String, Object>{});
    GrassBagStorage.instance.resetCacheForTest();
    GrassBagController.disableAutoAppUpdateCheck = true;
    GrassBagController.allowLoopbackRemoteForTest = true;
  });

  tearDown(() {
    messenger.setMockMethodCallHandler(nativeEvents, null);
    HttpOverrides.global = prevHttpOverrides;
    GrassBagController.disableAutoAppUpdateCheck = false;
    GrassBagController.allowLoopbackRemoteForTest = false;
  });

  test('temporary chat refreshes workspace files/diffs on mobile post-turn, survives empty turns page & refreshSessionsList, normalizes paths, and purges only on exit', () async {
    final host = _TempWorkspaceHost();
    await host.start();
    addTearDown(host.close);

    final container = ProviderContainer();
    addTearDown(container.dispose);
    final ctrl = await _connectTempHost(host, container);

    // Enter Temporary Chat (mobile layout: tabletWorkbenchOpen = false)
    ctrl.startTemporaryChat(announce: false);
    expect(container.read(appProvider).isTemporaryChat, isTrue);
    expect(container.read(appProvider).tabletWorkbenchOpen, isFalse);

    // Turn 1: write file to temp workspace & simulate non-persisting host returning empty turns page
    host.returnEmptyTurnsPage = true;
    host.scratchFiles['index.html'] = '<h1>Temp Workspace Turn 1</h1>';
    final sent = await ctrl.sendPrompt('写一个 index.html');
    expect(sent, isTrue);
    expect(container.read(appProvider).activeSessionId, host.sessionId);
    expect(container.read(appProvider).temporaryChatCwd, host.scratchCwd);

    // Stream tool execution + turn completion
    host.pushSessionFrame('turn.start', {'turnId': 'turn-1'});
    host.pushSessionFrame('tool.start', {'turnId': 'turn-1', 'callId': 'c1', 'name': 'write_file'});
    host.pushSessionFrame('tool.end', {'turnId': 'turn-1', 'callId': 'c1', 'name': 'write_file', 'ok': true});
    host.pushSessionFrame('turn.delta', {'turnId': 'turn-1', 'delta': '已写入 index.html'});
    host.pushSessionFrame('turn.completed', {'turnId': 'turn-1'});

    await _waitUntil(
      () => !container.read(appProvider).isStreaming && container.read(appProvider).workspaceFiles.isNotEmpty,
    );

    final afterTurn1 = container.read(appProvider);
    expect(afterTurn1.isStreaming, isFalse);
    expect(afterTurn1.turns, isNotEmpty, reason: 'streamed turn must survive empty turns page');
    expect(
      afterTurn1.workspaceFiles.map((f) => f.name).toList(),
      ['index.html'],
      reason: 'mobile post-turn sync must populate temporary workspace files even when turns page is empty',
    );
    expect(
      afterTurn1.workspaceDiffs.map((d) => d.path).toList(),
      ['index.html'],
      reason: 'post-turn sync must also commit temporary workspace diffs',
    );
    expect(
      host.treeRequests.any((r) => r.contains('sid=${host.sessionId}')),
      isTrue,
      reason: 'getWorkspaceFileTree must pass active temporary sessionId',
    );

    // Refresh persistent sessions list -> must NOT clear active temp session or files!
    await ctrl.refreshSessionsList(silent: true);
    final afterRefresh = container.read(appProvider);
    expect(afterRefresh.isTemporaryChat, isTrue);
    expect(afterRefresh.activeSessionId, host.sessionId);
    expect(afterRefresh.temporaryChatCwd, host.scratchCwd);
    expect(afterRefresh.workspaceFiles.map((f) => f.name).toList(), ['index.html']);

    // @ references in Temporary Chat fall back to active temp workspace files (never ordinary workspace/sessions)
    final refs = await ctrl.fetchSessionReferences('');
    expect(refs, [
      {'path': 'index.html', 'kind': 'file'},
    ]);

    // Absolute /tmp and /private/tmp paths are normalized cleanly for write, mutate, and archive helpers
    final writeRes = await ctrl.writeWorkspaceFileContent('/tmp/grassbag-ephemeral/ephem-vis-1/turn2.md', '# Turn 2');
    expect(writeRes.ok, isTrue);
    expect(host.writePaths, ['turn2.md']);

    final mutateOk = await ctrl.mutateWorkspaceFile(
      action: 'create',
      path: '${host.scratchCwd}/created.txt',
      content: 'ok',
    );
    expect(mutateOk, isTrue);
    expect(host.mutatePaths, ['create:created.txt:']);

    await ctrl.listWorkspaceArchive('/tmp/grassbag-ephemeral/ephem-vis-1/bundle.zip');
    expect(host.archiveListPaths, ['bundle.zip']);
    await ctrl.readWorkspaceArchiveEntry('${host.scratchCwd}/bundle.zip', 'a.txt');
    expect(host.archiveEntryPaths, ['bundle.zip']);

    // Exiting Temporary Chat triggers server deletion and clears local temporary workspace state
    ctrl.exitTemporaryChat();
    await _waitUntil(() => host.deletedEphemeralIds.contains(host.sessionId));
    final afterExit = container.read(appProvider);
    expect(afterExit.isTemporaryChat, isFalse);
    expect(afterExit.temporaryChatCwd, isNull);
    expect(afterExit.workspaceFiles, isEmpty);
    expect(afterExit.workspaceDiffs, isEmpty);
  });

  testWidgets('SessionDetailContent refreshes temporary workspace files across Turn 1 -> Turn 2 even when workspaceFiles is already non-empty', (tester) async {
    final host = _TempWorkspaceHost();
    await tester.runAsync(() => host.start());
    addTearDown(() async {
      await tester.runAsync(() => host.close());
    });

    final container = ProviderContainer();
    addTearDown(container.dispose);

    await tester.runAsync(() async {
      final ctrl = await _connectTempHost(host, container);
      ctrl.startTemporaryChat(announce: false);
      host.scratchFiles['turn1.html'] = '<h1>Round 1</h1>';
      await ctrl.sendPrompt('第一轮');
      host.pushSessionFrame('turn.start', {'turnId': 't1'});
      host.pushSessionFrame('turn.completed', {'turnId': 't1'});
      await _waitUntil(
        () => !container.read(appProvider).isStreaming && container.read(appProvider).workspaceFiles.isNotEmpty,
      );
    });

    expect(container.read(appProvider).workspaceFiles.map((e) => e.name).toList(), ['turn1.html']);

    // Turn 2 creates a second file on disk BEFORE the user opens Session Detail
    host.scratchFiles['turn2.js'] = 'console.log(2);';

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          theme: GrassBagTokens.resolve(GrassBagAccent.values.first, Brightness.light).toMaterialTheme(),
          home: Scaffold(
            body: SessionDetailContent(
              initialTab: 0,
              isTabletPane: false,
              onOpenTerminal: () {},
              onOpenWebUi: () {},
              onOpenHostDetail: (_) {},
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.runAsync(() async {
      await _waitUntil(() => container.read(appProvider).workspaceFiles.length == 2);
    });
    await tester.pump(const Duration(milliseconds: 50));

    expect(
      container.read(appProvider).workspaceFiles.map((e) => e.name).toList(),
      ['turn1.html', 'turn2.js'],
      reason: 'opening SessionDetailContent in Temporary Chat must refresh even when workspaceFiles is non-empty',
    );
    expect(find.text('turn1.html'), findsOneWidget);
    expect(find.text('turn2.js'), findsOneWidget);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
  });

  testWidgets('Android temporary attachment preview renders empty 0-byte text files cleanly', (tester) async {
    final container = ProviderContainer();
    addTearDown(container.dispose);
    final ctrl = container.read(appProvider.notifier);
    ctrl.startTemporaryChat(announce: false);
    final owner = container.read(appProvider).chatScope;

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          theme: GrassBagTokens.resolve(GrassBagAccent.values.first, Brightness.light).toMaterialTheme(),
          home: Builder(
            builder: (context) => Scaffold(
              body: Center(
                child: CupertinoButton(
                  onPressed: () => showAndroidTemporaryAttachmentPreview(
                    context,
                    owner: owner,
                    name: 'empty.txt',
                    kind: PreviewFileKind.text,
                    readBytes: () async => Uint8List(0),
                  ),
                  child: const Text('Open Empty'),
                ),
              ),
            ),
          ),
        ),
      ),
    );

    await tester.tap(find.text('Open Empty'));
    await tester.pumpAndSettle();

    expect(find.text('暂无法读取该临时附件'), findsNothing);
    expect(find.text('empty.txt'), findsOneWidget);
  });
}
