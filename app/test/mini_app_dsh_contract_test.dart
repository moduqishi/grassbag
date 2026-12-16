import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:grassbag/main.dart' show GrassBagApp;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/data/grassbag_storage.dart';
import 'package:grassbag/state/app_state.dart';
import 'package:grassbag/ui_adapter/ui_adapter.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/loopback_http.dart';

/// Optional end-to-end contract test. Uses the installed pinned DSH in an
/// isolated directory, local loopback endpoints and a scripted model turn.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final dsh = Platform.environment['GRASSBAG_DSH_TEST_ROOT'];
  Future<
      ({
        ProviderContainer container,
        GrassBagController ctrl,
        WebSocket ws,
        List<String> prompts,
        List<String> replies,
        GbMiniAppRegistry apps,
        GbMiniAppSkillRegistry skills,
        String Function() lastProjection,
        int Function() actions,
        bool Function() finished,
        Future<Map<String, dynamic>> Function(Map<String, dynamic>) request,
      })> start() async {
    final previous = HttpOverrides.current;
    HttpOverrides.global = LoopbackHttpOverrides();
    GrassBagController.disableAutoAppUpdateCheck = true;
    GrassBagController.allowLoopbackRemoteForTest = true;
    addTearDown(() {
      HttpOverrides.global = previous;
      GrassBagController.allowLoopbackRemoteForTest = false;
    });
    SharedPreferences.setMockInitialValues({});
    GrassBagStorage.instance.resetCacheForTest();
    final apps = GbMiniAppRegistry.instance..resetForTest();
    final skills = GbMiniAppSkillRegistry.instance..resetForTest();
    final node =
        await Process.start('node', ['test/support/mini_app_pipeline.mjs']);
    final error = node.stderr.transform(utf8.decoder).join();
    addTearDown(() async {
      await node.stdin.close();
      final exit = await node.exitCode.timeout(const Duration(seconds: 5));
      expect(exit, 0, reason: await error);
    });
    void input(Map<String, dynamic> data) =>
        node.stdin.writeln(jsonEncode(data));
    final requests = <int, Completer<Map<String, dynamic>>>{};
    var next = 0;
    Future<Map<String, dynamic>> request(Map<String, dynamic> data) async {
      final id = ++next;
      final ticket = requests[id] = Completer<Map<String, dynamic>>();
      input({...data, 'id': id});
      final approval =
          data['args'] is Map && data['args']['proposalId'] != null;
      return ticket.future.timeout(Duration(seconds: approval ? 135 : 6));
    }

    WebSocket? ws;
    final connected = Completer<void>();
    var actions = 0;
    String lastProjection = '';
    node.stdout
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .listen((raw) {
      final msg = jsonDecode(raw) as Map<String, dynamic>;
      final frame = msg['frame'];
      if (frame is Map) {
        if (frame['op'] == 'welcome' && !connected.isCompleted) {
          connected.complete();
        }
        if (frame['type'] == 'miniapp.rpc') {
          actions++;
          // Simulate a duplicate delivery of the same ID to an older receiver.
          if (frame['data']['op'] == 'call_skill') ws!.add(jsonEncode(frame));
        }
        ws!.add(jsonEncode(frame));
      } else {
        lastProjection = msg['visible'] as String? ?? lastProjection;
        requests
            .remove(msg['id'])!
            .complete(msg['response'] as Map<String, dynamic>);
      }
    });
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() async {
      await ws?.close();
      await server.close(force: true);
    });
    final manifest = jsonDecode(
        await File('$dsh/node_modules/@deepseek-ai/dsh/package.json')
            .readAsString()) as Map;
    final caps = {
      'v': 1,
      'bridgeVersion': '0.2.5',
      'bootId': 'studio',
      'dshVersion': manifest['version'],
      'unknownOptionalCapability': {'enabled': true},
      'host': {
        'name': 'Studio',
        'platform': 'darwin',
        'arch': 'arm64',
        'isLocalAndroid': false
      },
      'transport': {
        'wsPath': '/gbridge/v1/stream',
        'coalesceMs': 16,
        'replayCapacity': 200
      },
      'domains': {
        'chat': {
          'ok': true,
          'features': ['steer', 'queue']
        }
      },
    };
    final channels = <String>{};
    final prompts = <String>[];
    final replies = <String>[];
    const models = {
      'routableProviders': ['deepseek'],
      'default': {'provider': 'deepseek', 'model': 'deepseek-chat'},
      'groups': [
        {
          'id': 'deepseek',
          'name': 'DeepSeek',
          'routable': true,
          'models': [
            {'id': 'deepseek-chat', 'name': 'DeepSeek', 'provider': 'deepseek'}
          ],
        }
      ],
    };
    server.listen((req) async {
      final path = req.uri.path;
      if (path.endsWith('/stream') &&
          WebSocketTransformer.isUpgradeRequest(req)) {
        final socket = ws = await WebSocketTransformer.upgrade(req);
        socket.listen((raw) {
          final frame = jsonDecode(raw as String);
          final names = frame['channels'];
          if (names is List) channels.addAll(names.cast<String>());
          if (frame['channel'] is String) {
            channels.add(frame['channel'] as String);
          }
          input({'frame': frame});
        });
        return;
      }
      final result = <String, dynamic>{'v': 1};
      if (path.endsWith('/capabilities')) result.addAll(caps);
      if (path.endsWith('/bootstrap')) {
        result.addAll({
          'capabilities': caps,
          'sessions': [],
          'workspaces': [
            {
              'id': 'demo',
              'workspaceId': 'demo',
              'name': 'Demo',
              'path': '/demo',
              'rootPath': '/demo',
              'explicit': true
            }
          ],
          'models': {'catalog': models},
          'modelsOk': true,
          'account': {
            'state': {'status': 'signed-in'}
          },
          'sessionsOk': true,
          'workspacesOk': true
        });
      }
      if (path.endsWith('/models')) result['catalog'] = models;
      if (path.endsWith('/sessions') && req.method == 'POST') {
        final body = jsonDecode(await utf8.decoder.bind(req).join());
        expect(body['ephemeral'], isNot(true));
        result['session'] = {'sessionId': 'studio-chat', 'cwd': '/demo'};
        req.response.statusCode = 201;
      }
      if (path.endsWith('/turns')) {
        result.addAll({
          'sessionId': 'studio-chat',
          'hasMore': false,
          'turns': [
            for (final (i, text) in prompts.indexed)
              {
                'turnId': 't-${i + 1}',
                'status': i < replies.length ? 'completed' : 'streaming',
                'userMessage': {'id': 'u-${i + 1}', 'text': text},
                if (i < replies.length) 'assistantText': replies[i],
                'steps': const []
              },
          ],
        });
      }
      if (path.endsWith('/messages') && req.method == 'POST') {
        expect(path, endsWith('/sessions/studio-chat/messages'));
        final payload = jsonDecode(await utf8.decoder.bind(req).join());
        prompts.add(payload['text'] as String);
        result['result'] = {'accepted': true};
      }
      if (path.endsWith('/miniapps/catalog')) {
        await req.drain<void>();
        result.addAll(await request({'catalog': true}));
      }
      if (path.endsWith('/miniapps/rpc-result')) {
        input({'result': jsonDecode(await utf8.decoder.bind(req).join())});
        result.addAll({'ok': true, 'resolved': true});
      }
      req.response.headers.contentType = ContentType.json;
      req.response.write(jsonEncode(result));
      await req.response.close();
    });

    final container = ProviderContainer();
    addTearDown(container.dispose);
    final ctrl = container.read(appProvider.notifier);
    await Future<void>.delayed(const Duration(milliseconds: 60));
    final host = ctrl.addRemoteHost(
        'http://127.0.0.1:${server.port}/?token=test-only',
        name: 'Studio',
        autoProbe: false,
        silent: true)!;
    await ctrl.switchHost(host.id, awaitConnect: true);
    await connected.future.timeout(const Duration(seconds: 4));
    expect(channels, contains('miniapp:v2'));
    final tools = await ctrl.checkMiniAppTools();
    expect(tools.canBuild && tools.canInvoke, isTrue, reason: tools.message);
    return (
      container: container,
      ctrl: ctrl,
      ws: ws!,
      prompts: prompts,
      replies: replies,
      apps: apps,
      skills: skills,
      lastProjection: () => lastProjection,
      actions: () => actions,
      finished: () => requests.isEmpty,
      request: request
    );
  }

  test(
      'DSH tools → real stream → Flutter receiver → TSX draft, review and skill response',
      () async {
    final f = await start();
    final ctrl = f.ctrl;
    final apps = f.apps;
    final skills = f.skills;
    final request = f.request;
    var reviews = 0;
    var calls = 0;
    ctrl.reviewMiniAppBuild = (review) async {
      reviews++;
      return review.report.passed;
    };
    ctrl.reviewMiniAppSkill = (skill, args) async {
      calls++;
      return true;
    };
    Future<Map<String, dynamic>> tool(String name, Map<String, dynamic> args) =>
        request({'name': 'miniapp_$name', 'args': args});
    final catalog = await tool('list', {});
    expect(catalog['capabilities']['ready'], true);
    const prompt = '记一次专注，显示总次数';
    final draft = GbMiniAppAiSkill.buildMainChatPrompt(
        userInstruction: prompt,
        isNewApp: true,
        acceptance: '记两次显示 2',
        includeAiSkill: true);
    expect(await ctrl.handOffMiniAppToMainChat(prompt: draft, autoSend: false),
        true);
    expect(ctrl.getComposerDraftForActiveHost(), contains(prompt));
    final invalid = await tool('build', {
      'files': {'index.tsx': 'export default function Broken( {'},
      'previewOnly': true
    });
    expect(invalid['retryable'], true);
    expect(f.lastProjection(), contains('index.tsx'));
    expect(reviews, 0);
    expect(apps.customApps, isEmpty);
    final md = GbMiniAppAiSkill.skillMarkdown;
    final example = md.split('~~~tsx\n')[1].split('~~~')[0];
    final preview = await tool('build', {
      'name': '专注记录',
      'previewOnly': true,
      'files': {
        'index.tsx': example,
        'skills.ts': '''import { Storage } from "scripting"
          export function add(args) {
            const count = (Storage.get("count") || 0) + args.n
            Storage.set("count", count)
            return { ok: true, summary: String(count), count: count }
          }''',
        'script.json': jsonEncode({
          'name': '专注记录',
          'skills': [
            {
              'id': 'add',
              'name': '记次数',
              'entry': 'skills.ts',
              'handler': 'add',
              'parameters': {
                'type': 'object',
                'properties': {
                  'n': {'type': 'integer'}
                },
                'required': ['n']
              }
            }
          ]
        }),
      }
    });
    expect(preview['ok'], true, reason: preview.toString());
    expect(preview['preview'], true);
    expect(preview['saved'], false);
    expect(f.lastProjection(), contains('proposalId'));
    expect(apps.customApps, isEmpty);
    expect(reviews, 0);
    final approval = {'proposalId': preview['proposalId']};
    final saved = await tool('build', approval);
    expect(saved['saved'], true, reason: saved.toString());
    expect((await tool('build', approval))['saved'], false);
    expect(reviews, 1);
    final appId = saved['appId'];
    final info = await tool('inspect', {'appId': appId});
    expect(info['app']['revision'], saved['revision']);
    expect((await tool('test', {'appId': appId}))['ok'], true);
    final action = {
      'appId': appId,
      'skillId': 'add',
      'args': {'n': 1}
    };
    expect((await tool('call_skill', action))['ok'], false);
    expect(calls, 0);
    await skills.setSkillEnabled(appId, 'add', true);
    final wrong = await tool('call_skill', {
      ...action,
      'args': {'n': '1'}
    });
    expect(wrong['error'], contains('args.n'));
    expect(calls, 0);
    for (final n in [1, 2]) {
      final res = await tool('call_skill', action);
      expect(res['ok'], true, reason: res.toString());
      expect(res['summary'], '$n');
      expect(calls, n);
    }
    final conflict = await tool('build', {
      'appId': appId,
      'baseRevision': 0,
      'files': {'index.tsx': example}
    });
    expect(conflict['retryable'], false);
    expect(reviews, 1);
    // An older installation may already contain a broken smoke test.
    // miniapp_test must re-run that test, not trust the original score.
    final installed = apps.findById(appId)!;
    await apps.upsertCustomApp(installed.copyWith(files: {
      ...installed.files,
      'tests/smoke.test.ts':
          '// runTests example only\nexport function runTests() { return "false" }',
    }));
    final retest = await tool('test', {'appId': appId});
    expect(retest['ok'], false);
    expect(retest['report']['passed'], false);
    expect(f.lastProjection(), contains('tests/smoke.test.ts:2:1'));
    expect(f.lastProjection(), contains('TEST_RESULT_FORMAT'));
    expect(reviews, 1);
    ctrl.startTemporaryChat(announce: false);
    expect((await ctrl.checkMiniAppTools()).canBuild, false);
    expect((await tool('call_skill', action))['ok'], false);
    expect(calls, 2);
    expect(f.actions(), greaterThanOrEqualTo(12));
    expect(f.finished(), isTrue);
    ctrl.exitTemporaryChat(silent: true);
  },
      skip: dsh == null
          ? 'Set GRASSBAG_DSH_TEST_ROOT for the real DSH pipeline'
          : false);

  test(
      'DSH miniapp_call_skill rejects nonlocal JSON steps, commits one checked batch',
      () async {
    final f = await start();
    final ctrl = f.ctrl;
    var calls = 0;
    ctrl.reviewMiniAppSkill = (skill, args) async {
      calls++;
      return true;
    };
    const add = {'type': 'increment', 'target': 'count', 'value': '{{args.n}}'};
    await f.apps.upsertCustomApp(const GbMiniAppPackage(
      id: 'record',
      name: '训练记录',
      initialPage: 'main',
      pages: {
        'main':
            GbMiniAppPageSpec(id: 'main', title: '训练', body: {'type': 'column'})
      },
      initialState: {'count': 0},
      scriptingMeta: {
        'skills': [
          {
            'id': 'valid',
            'action': {
              'type': 'batch',
              'steps': [add, add]
            }
          },
          {
            'id': 'mixed',
            'action': {
              'type': 'batch',
              'steps': [
                add,
                {'type': 'dsh_prompt', 'value': '合成文本'}
              ]
            }
          },
        ]
      },
    ));
    const key = 'record';
    final storage = GrassBagStorage.instance;
    await storage.saveMiniAppState(key, {'count': 7});
    Future<Map<String, dynamic>> call(String skill) => f.request({
          'name': 'miniapp_call_skill',
          'args': {
            'appId': key,
            'skillId': skill,
            'args': {'n': 2}
          }
        });
    final refusal = await call('mixed');
    expect(refusal['ok'], isFalse);
    expect(refusal['error'], contains('steps[1]'));
    expect(refusal['retryable'], isFalse);
    expect((await storage.loadMiniAppState(key))?['count'], 7);
    final applied = await call('valid');
    expect(applied['ok'], isTrue, reason: applied.toString());
    expect((await storage.loadMiniAppState(key))?['count'], 11);
    expect(calls, 2); // The transport fixture duplicates the call frame.
    expect(f.finished(), isTrue);
  },
      skip: dsh == null
          ? 'Set GRASSBAG_DSH_TEST_ROOT for the real DSH pipeline'
          : false);

  for (final full in [false, true]) {
    testWidgets(
      'GrassBagApp: real full-screen installed project → persistent edit (full=$full)',
      (tester) async {
        tester.binding
            .handleAppLifecycleStateChanged(AppLifecycleState.resumed);
        tester.view.devicePixelRatio = 1;
        tester.view.physicalSize = const Size(390, 844);
        tester.view.viewPadding = const FakeViewPadding(top: 48, bottom: 24);
        tester.view.padding = const FakeViewPadding(top: 48, bottom: 24);
        addTearDown(tester.view.reset);
        final f = (await tester.runAsync(start))!;
        final ctrl = f.ctrl;
        ctrl.startNewChat();
        await tester.pumpWidget(UncontrolledProviderScope(
            container: f.container,
            child: const GrassBagApp(skipLaunchGate: true)));
        Future<void> tick([int count = 4]) async {
          for (int i = 0; i < count; i++) {
            await tester.runAsync(
                () => Future<void>.delayed(const Duration(milliseconds: 14)));
            await tester.pump(const Duration(milliseconds: 90));
          }
        }

        Future<void> waitFor(bool Function() ready) async {
          for (var i = 0; i < 60 && !ready(); i++) {
            await tick(1);
          }
          expect(ready(), isTrue);
          await tick();
        }

        Future<void> tap(String label) async {
          final text = find.text(label).first;
          await tester.ensureVisible(text);
          await tester.pump();
          await tester.tap(text);
          await tick(6);
        }

        const sid = 'studio-chat';
        final field = find.byType(EditableText).first;
        var seq = 1;
        void frame(String type, Map<String, dynamic> data) {
          f.ws.add(jsonEncode({
            'op': type == 'turn.delta' ? 'delta' : 'event',
            'seq': ++seq,
            'channel': 'session:$sid',
            'type': type,
            'data': {'sessionId': sid, ...data},
          }));
        }

        Future<void> ask(String text) async {
          final next = f.prompts.length + 1;
          await tester.enterText(field, text);
          // Let the multi-line Studio request settle back to one line before
          // tapping its actual, moving on-screen hit target.
          await tick(5);
          final send = find.byKey(const ValueKey('composer-action-btn'));
          expect(send.hitTestable(), findsOneWidget);
          expect(tester.widget<EditableText>(field).controller.text, text);
          await tester.tap(send);
          await waitFor(() => f.prompts.length == next);
          expect(f.prompts.last, text);
          expect(ctrl.state.activeSessionId, sid);
          expect(ctrl.state.isTemporaryChat, false);
          frame('turn.start', {'turnId': 't-$next', 'eventSeq': seq + 1});
          frame('session.event', {
            'raw': {'type': 'user/message', 'seq': seq + 1},
            'eventSeq': seq + 1,
            'normalizedTurn': {
              'turnId': 't-$next',
              'status': 'streaming',
              'userMessage': {'id': 'u-$next', 'text': text},
            }
          });
          await tick();
        }

        Future<void> answer(String text) async {
          f.replies.add(text);
          final turn = 't-${f.prompts.length}';
          frame('turn.delta', {
            'turnId': turn,
            'chunk': {'type': 'text', 'delta': text}
          });
          await tick(5);
          frame('turn.completed', {'turnId': turn});
          await waitFor(() => !ctrl.state.isStreaming);
          // Composer uses the wall clock for its 320 ms accidental
          // Stop → Send guard; advancing fake widget time is insufficient.
          await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 360)));
        }

        Future<Map<String, dynamic>> tool(
                String name, Map<String, dynamic> args,
                {String? session = sid}) =>
            f.request({
              'name': 'miniapp_$name',
              'args': args,
              if (full) 'fixturePreset': 'danger-full-access',
              if (session != null) 'sessionId': session
            });
        Future<Map<String, dynamic>> invoke(
            String name, Map<String, dynamic> args,
            {String? session = sid}) async {
          final call = tool(name, args, session: session);
          Map<String, dynamic>? result;
          call.then((res) => result = res);
          await waitFor(() => result != null);
          return result!;
        }

        await waitFor(
            () => ctrl.state.isDshConnected && ctrl.state.hasAvailableModels);
        if (full) {
          ctrl.state =
              ctrl.state.copyWith(activePermissionId: 'danger-full-access');
          await tick();
        }
        const prompt = '帮我做个专注记录小程序，每天四轮，点一下记录一轮。';
        await ask(prompt);
        final catalog = await invoke('list', {});
        expect(catalog['capabilities']['ready'], true,
            reason: catalog.toString());
        expect(catalog['activeProject'], isNull);
        final invalid = await invoke('build', {
          'previewOnly': true,
          'files': {'index.tsx': 'export default function Broken( {'},
        });
        expect(invalid['retryable'], true);
        expect(f.lastProjection(), contains('index.tsx'));
        expect(invalid['proposalId'], isNull);
        expect(ctrl.chatProject, isNull);
        expect(find.text('审阅更改'), findsNothing);
        final startupFailure = await invoke('build', {
          'previewOnly': true,
          'name': '专注小记',
          'files': {
            'index.tsx': '''
import { Storage, Text, useEffect } from "scripting";
export default function App() {
  useEffect(() => { Storage.getString("count"); }, []);
  return <Text>专注小记</Text>;
}
''',
          },
        });
        expect(startupFailure['ok'], false);
        expect(startupFailure['saved'], false);
        expect(startupFailure['retryable'], true);
        expect(startupFailure['proposalId'], isNull);
        expect(startupFailure['testReport']['syntaxErrors'], isEmpty);
        expect(f.lastProjection(), contains('首屏初始化错误'));
        expect(f.lastProjection(), contains('useEffect'));
        expect(f.lastProjection(), contains('Storage.getString'));
        expect(f.lastProjection(), isNot(contains('TEST_CONSOLE_ERROR')));
        expect(ctrl.chatProject, isNull);
        expect(f.apps.customApps, isEmpty);
        expect(find.text('审阅更改'), findsNothing);
        // Force the meaningful edit below the former 4096-character cutoff.
        final code = ('// 本地专注记录 · 保留当前会话的每日练习，完成一轮后更新计数。\n' * 178) +
            r'''
import { VStack, Text, Button, useState, Section, Storage } from "scripting"
function add(n: number) { return n + 1 }
export default function App() {
  const [n, setN] = useState(Storage.get('count') || 0)
  return <VStack spacing={18}>
    <Section header="今日目标">
      <Text font="headline">今天的专注记录</Text>
      <Text font="largeTitle">{String(n) + " / 4 轮"}</Text>
      <Button title="完成一轮" action={() => { const next = add(n); Storage.set('count', next); setN(next) }} />
    </Section>
    <Section header="下一轮"><Text>整理本周笔记</Text><Text>专注 25 分钟，休息 5 分钟。</Text></Section>
  </VStack>
}
export function runTests() { return add(0) === 1 && add(3) === 4 }
''';
        final createArgs = {
          'previewOnly': true,
          'name': '专注小记',
          'files': {'index.tsx': code},
        };
        if (full) {
          final mistaken = await invoke('build', {...createArgs, 'appId': 'focus-log'});
          expect(mistaken['code'], 'new_app_identity', reason: 'policy: ${mistaken['savePolicy']}');
          expect(mistaken['retryable'], true);
          expect(mistaken.containsKey('proposalId'), false);
          expect(f.lastProjection(), contains('设备分配'));
          expect(f.lastProjection(), contains('baseRevision'));
          expect(ctrl.chatProject, isNull);
          expect(f.apps.customApps, isEmpty);
          expect(find.text('审阅更改'), findsNothing);
          expect(catalog['createHint'], contains('不传 appId'));
        } else {
          expect(catalog.containsKey('createHint'), false);
        }
        final draft = await invoke('build', createArgs);
        expect(draft['preview'], true, reason: draft.toString());
        expect(ctrl.chatProject, isNull);
        final approval = tool('build', {'proposalId': draft['proposalId']});
        expect(draft['savePolicy'], full ? 'direct' : 'review');
        if (!full) {
          await waitFor(() => find.text('审阅更改').evaluate().isNotEmpty);
          expect(find.text('确认保存'), findsNothing);
          expect(find.byType(GbMiniAppHostRunner), findsNothing);
          expect(f.apps.customApps, isEmpty);
          await tap('审阅更改');
          expect(find.text('试用草稿'), findsNothing);
          await tap('确认保存');
        }
        await waitFor(() => ctrl.chatProject != null);
        final saved = await approval;
        expect(saved['saved'], true);
        if (full) {
          final installed = f.apps.customApps.single;
          expect(installed.id, isNot('focus-log'));
          expect(saved['appId'], installed.id);
          expect(saved['revision'], installed.updatedAtMs);
          final persisted = (await GrassBagStorage.instance.loadCustomMiniApps()).single;
          expect(persisted['id'], saved['appId']);
          expect(persisted['updatedAtMs'], saved['revision']);
          expect(persisted['files']['index.tsx'], code);
          expect(find.text('审阅更改'), findsNothing);
          expect(find.text('确认保存'), findsNothing);
          final check = await invoke('test', {'appId': saved['appId']});
          expect(check['ok'], true);
          expect(check['report']['passed'], true);
          final launch = await invoke('open', {'appId': saved['appId'], 'mode': 'run'});
          expect(launch['requested'], true, reason: launch.toString());
          await tick(9);
          final runner = find.byType(GbMiniAppHostRunner);
          expect(runner, findsOneWidget);
          expect(tester.getSize(runner), const Size(390, 844));
          expect(find.byKey(const ValueKey('chat-miniapp-preview')), findsNothing);
          expect(find.text('0 / 4 轮'), findsOneWidget);
          await tap('完成一轮');
          expect(find.text('1 / 4 轮'), findsOneWidget);
          await tester.binding.handlePopRoute();
          await tick(7);
        }
        await answer('已保存「专注小记」。点「打开小程序」即可使用，想调整什么，直接在这里告诉我。');
        const next = '改成每天六轮，其他地方不动。';
        await tester.enterText(field, next);
        await tick();
        final card = find.byKey(const ValueKey('chat-project-open'));
        expect(card, findsOneWidget);
        expect(ctrl.state.turns.last.assistantText, contains("已保存"));
        final conversation =
            tester.element(find.byKey(const ValueKey('active-chat-stage')));
        await tester.tap(card);
        await tick(7);
        expect(find.text(full ? '1 / 4 轮' : '0 / 4 轮'), findsOneWidget);
        expect(find.byType(GbMiniAppHostRunner), findsOneWidget);
        expect(
            find.byKey(const ValueKey('chat-miniapp-preview')), findsNothing);
        expect(tester.getSize(find.byType(GbMiniAppHostRunner)),
            const Size(390, 844));
        if (!full) await tap('完成一轮');
        await tap('完成一轮');
        expect(find.text('2 / 4 轮'), findsOneWidget);
        await tester.binding.handlePopRoute();
        await tick(7);
        expect(tester.widget<EditableText>(field).controller.text, next);
        expect(tester.element(find.byKey(const ValueKey('active-chat-stage'))),
            same(conversation));
        await ask(next);
        expect(
            (await invoke('list', {}, session: null))
                .containsKey('activeProject'),
            false);
        expect((await invoke('list', {}, session: 'other-chat'))['ok'], false);
        final link = (await invoke('list', {}))['activeProject'];
        expect(link['appId'], saved['appId']);
        expect(link['revision'], saved['revision']);
        final current = await invoke('inspect', {'appId': link['appId']});
        expect(current['app']['revision'], link['revision']);
        // A valid UI and a truthy string are not proof of a passing test.
        // Neither permission level may receive an approval handle for it.
        final broken = await invoke('build', {
          'appId': link['appId'],
          'baseRevision': current['app']['revision'],
          'previewOnly': true,
          'files': {
            'index.tsx': code.replaceFirst(
                'return add(0) === 1 && add(3) === 4',
                'return {ok: "false", error: "wrong total"}')
          },
        });
        expect(broken['ok'], false);
        expect(broken['saved'], false);
        expect(broken['retryable'], true);
        expect(broken['proposalId'], isNull);
        expect(broken['testReport']['passed'], false);
        expect(f.lastProjection(), contains('TEST_RESULT_FORMAT'));
        expect(f.lastProjection(), contains('index.tsx:'));
        expect(find.text('审阅更改'), findsNothing);
        expect(f.apps.customApps.single.updatedAtMs, saved['revision']);
        expect(f.apps.customApps.single.files['index.tsx'], code);
        var editBase = current['app']['revision'] as int;
        const manualNote = 'export const note = "保留我的手工修改";';
        if (!full) {
          // Studio commits through this same registry lock. Force an edit
          // between the model's read and its next actual DSH tool call.
          final local = f.apps.customApps.single;
          expect(
            await tester.runAsync(() => f.apps.saveIfCurrent(
                  local.copyWith(files: {...local.files, 'note.ts': manualNote}),
                  revision: editBase,
                )),
            true,
          );
          expect(ctrl.chatProject, isNull);
          final stale = await invoke('build', {
            'appId': link['appId'],
            'baseRevision': editBase,
            'previewOnly': true,
            'files': {'index.tsx': code.replaceAll(' / 4 轮', ' / 6 轮')},
          });
          expect(stale['saved'], false);
          expect(stale['retryable'], false);
          expect(stale['code'], 'revision_conflict');
          expect(stale.containsKey('proposalId'), false);
          expect(stale.containsKey('testReport'), false);
          expect(stale['recovery'], {
            'tool': 'miniapp_inspect',
            'args': {'appId': link['appId']},
          });
          expect(f.lastProjection(), contains('"code":"revision_conflict"'));
          expect(f.lastProjection(), contains('miniapp_inspect'));
          expect(f.lastProjection(), contains('从头读取'));
          expect(find.text('审阅更改'), findsNothing);
          final readArgs = Map<String, dynamic>.from(stale['recovery']['args']);
          final latest = await invoke('inspect', readArgs);
          expect(latest['app']['id'], link['appId']);
          expect(latest['app']['revision'], greaterThan(editBase));
          expect(latest['files']['note.ts'], manualNote);
          expect(f.apps.customApps.single.files['index.tsx'], code);
          editBase = latest['app']['revision'] as int;
        }
        final edit = await invoke('build', {
          'appId': link['appId'],
          'baseRevision': editBase,
          'previewOnly': true,
          'files': {'index.tsx': code.replaceAll(' / 4 轮', ' / 6 轮')},
        });
        final saving = tool('build', {'proposalId': edit['proposalId']});
        expect(edit['savePolicy'], full ? 'direct' : 'review');
        if (!full) {
          await waitFor(() => find.text('审阅更改').evaluate().isNotEmpty);
          await tap('审阅更改');
          await waitFor(() => find.text('应用 AI 修改？').evaluate().isNotEmpty);
          expect(f.apps.customApps.single.files['index.tsx'], code);
          expect(code.indexOf(' / 4 轮'), greaterThan(4096));
          await tap('修改：index.tsx');
          // The sheet can remain onstage while the new route is animating.
          await waitFor(() => find.text('确认保存').evaluate().isEmpty);
          expect(find.text('逐行对比'), findsOneWidget);
          for (final target in [' / 4 轮', ' / 6 轮']) {
            expect(
                find.textContaining(target, findRichText: true), findsWidgets);
          }
          expect(find.text('确认保存'), findsNothing);
          expect(f.apps.customApps.single.files['index.tsx'], code);
          await tester.pageBack();
          await tick(6);
          expect(f.apps.customApps.single.updatedAtMs, editBase);
          expect(ctrl.state.activeSessionId, sid);
          expect(find.text('试用草稿'), findsNothing);
          await tap('确认保存');
        }
        await waitFor(() =>
            ctrl.chatProject != null &&
            ctrl.chatProject?.updatedAtMs != saved['revision']);
        final edited = await saving;
        expect(edited['saved'], true);
        expect(edited['appId'], saved['appId']);
        expect(edited['revision'], greaterThan(editBase));
        expect(f.apps.customApps, hasLength(1));
        if (!full) expect(f.apps.customApps.single.files['note.ts'], manualNote);
        expect(find.text('确认保存'), findsNothing);
        final opened =
            await invoke('open', {'appId': edited['appId'], 'mode': 'run'});
        expect(opened['requested'] == true, full, reason: opened.toString());
        if (!full) {
          expect(find.byType(GbMiniAppHostRunner), findsNothing);
          await tester.tap(card);
        }
        await tick(9);
        expect(find.byType(GbMiniAppHostRunner), findsOneWidget);
        expect(find.text('2 / 6 轮'), findsOneWidget);
        await tester.binding.handlePopRoute();
        await tick(7);
        await answer('已改为每天六轮。其他功能保持不变。');
        expect(f.prompts, [prompt, next]);
        final contexts = await GrassBagStorage.instance.loadHostContexts();
        final hostId = ctrl.state.activeHostId;
        expect(contexts[hostId]!['miniAppProjects'][sid], {
          'id': edited['appId'],
          'revision': edited['revision'],
        });
        // The Workshop uses the same bridge. An explicit Studio selection
        // may resolve an unlinked project, never a different chat's project.
        final package = ctrl.chatProject!;
        ctrl.unlinkChatProject();
        await tick(4);
        final studio = GbMiniAppAiSkill.buildMainChatPrompt(
          userInstruction: '改为八轮，保留记录。',
          package: package,
        );
        bool? handed;
        ctrl
            .handOffMiniAppToMainChat(
              prompt: studio,
              package: package,
              autoSend: false,
            )
            .then((value) => handed = value);
        await waitFor(() => handed != null);
        expect(handed, true);
        await ask(studio);
        final selected = (await invoke('list', {}))['activeProject'];
        expect(selected['appId'], package.id);
        final update = await invoke('build', {
          'appId': package.id,
          'baseRevision': package.updatedAtMs,
          'files': {'index.tsx': code.replaceFirst(' / 4 轮', ' / 8 轮')},
          'previewOnly': true,
        });
        expect(update['savePolicy'], full ? 'direct' : 'review');
        final oldId = update['proposalId'];
        if (!full) {
          final request = tool('build', {'proposalId': oldId});
          await waitFor(() => find.text('审阅更改').evaluate().isNotEmpty);
          await tester.tap(find.byTooltip('拒绝此次更改'));
          await waitFor(f.finished);
          expect((await request)['saved'], false);
        }
        await answer('本轮没有写入。');
        await ask('修改一下这个小程序，但只给方案，不要保存。');
        final check = await invoke('build', {
          'files': {'index.tsx': code}
        });
        expect(check['savePolicy'], 'check_only');
        expect(check['proposalId'], isNull);
        expect((await invoke('build', {'proposalId': oldId}))['saved'], false);
        expect(f.apps.customApps.single.updatedAtMs, package.updatedAtMs);
        expect(find.text('审阅更改'), findsNothing);
        await answer('已检查，未保存。');

        // Choosing an existing app from the ordinary composer is a target,
        // not Studio's one-shot handoff or an already reviewed chat link.
        // Exercise both an existing chat and a brand-new ordinary draft.
        if (full) {
          ctrl.startNewChat();
          await tick(6);
          expect(ctrl.state.activeSessionId, isNull);
          ctrl.state =
              ctrl.state.copyWith(activePermissionId: 'danger-full-access');
        }
        expect(ctrl.chatProject, isNull);
        const change = '把目标改成八轮，保留之前的计数。';
        await tester.enterText(field, change);
        await tick(5);
        for (final key in [
          'composer-plus-btn',
          'composer-plus-more',
          'composer-plus-miniapp',
          'chat-project-choice-${package.id}',
        ]) {
          final item = find.byKey(ValueKey(key));
          await tester.ensureVisible(item);
          await tester.tap(item.hitTestable());
          await tick(6);
        }
        expect(tester.widget<EditableText>(field).controller.text, change);
        expect(ctrl.chatProjectNeedsReview, true);
        expect(ctrl.chatProject, same(package));
        await ask(change);
        expect(ctrl.chatProjectNeedsReview, true);
        final bound = (await invoke('list', {}))['activeProject'];
        expect(bound['appId'], package.id);
        expect(bound['revision'], package.updatedAtMs);
        expect((await invoke('list', {}, session: 'other-chat'))['ok'], false);
        expect((await invoke('list', {}, session: null))['activeProject'], isNull);
        final read = await invoke('inspect', {'appId': package.id});
        final proposal = {
          'appId': package.id,
          'baseRevision': read['app']['revision'],
          'previewOnly': true,
          'files': {'index.tsx': code.replaceFirst(' / 4 轮', ' / 8 轮')},
        };
        final cancelled = await invoke('build', proposal);
        expect(cancelled['savePolicy'], 'review');
        final cancelTicket = {'proposalId': cancelled['proposalId']};
        final pending = tool('build', cancelTicket);
        await waitFor(() => find.text('审阅更改').evaluate().isNotEmpty);
        await tester.tap(find.byTooltip('拒绝此次更改'));
        await waitFor(f.finished);
        expect((await pending)['saved'], false);
        expect((await invoke('build', cancelTicket))['saved'], false);
        expect(f.apps.customApps.single, same(package));
        expect(ctrl.chatProjectNeedsReview, true);
        final requested = await invoke('build', proposal);
        expect(requested['savePolicy'], 'review');
        final approved = tool('build', {'proposalId': requested['proposalId']});
        await waitFor(() => find.text('审阅更改').evaluate().isNotEmpty);
        await tap('审阅更改');
        await tap('确认保存');
        await waitFor(f.finished);
        final written = await approved;
        expect(written['saved'], true, reason: written.toString());
        expect(written['appId'], package.id);
        expect(f.apps.customApps.single.updatedAtMs, greaterThan(package.updatedAtMs));
        expect(ctrl.chatProjectNeedsReview, false);
        expect(ctrl.chatProject, same(f.apps.customApps.single));
        await answer('已改为八轮。');
        await tester.tap(card);
        await tick(8);
        expect(tester.getSize(find.byType(GbMiniAppHostRunner)), const Size(390, 844));
        expect(find.text('2 / 8 轮'), findsOneWidget);
        await tester.binding.handlePopRoute();
        await tick(8);
        ctrl.startTemporaryChat(announce: false);
        await tick(5);
        expect(ctrl.chatProject, isNull);
        expect(card, findsNothing);
        expect((await invoke('list', {}))['ok'], false);
        ctrl.exitTemporaryChat(silent: true);
        await tick(5);
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(seconds: 12));
      },
      skip: dsh == null,
    );
  }
}
