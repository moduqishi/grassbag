import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/data/grassbag_storage.dart';
import 'package:grassbag/state/app_state.dart';
import 'package:grassbag/ui_adapter/ui_adapter.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Optional end-to-end contract test. Uses the installed pinned DSH in an
/// isolated directory, local loopback endpoints and a scripted model turn.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final dsh = Platform.environment['GRASSBAG_DSH_TEST_ROOT'];
  test('DSH tools → real stream → Flutter receiver → TSX draft, review and skill response', () async {
    final previous = HttpOverrides.current;
    HttpOverrides.global = null;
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
    final node = await Process.start('node', ['test/support/mini_app_pipeline.mjs']);
    final error = node.stderr.transform(utf8.decoder).join();
    addTearDown(() async {
      await node.stdin.close();
      final exit = await node.exitCode.timeout(const Duration(seconds: 5));
      expect(exit, 0, reason: await error);
    });
    void input(Map<String, dynamic> data) => node.stdin.writeln(jsonEncode(data));
    final requests = <int, Completer<Map<String, dynamic>>>{};
    var next = 0;
    Future<Map<String, dynamic>> request(Map<String, dynamic> data) async {
      final id = ++next;
      final ticket = requests[id] = Completer<Map<String, dynamic>>();
      input({...data, 'id': id});
      return ticket.future.timeout(const Duration(seconds: 6));
    }

    WebSocket? ws;
    final connected = Completer<void>();
    var actions = 0;
    String lastProjection = '';
    node.stdout.transform(utf8.decoder).transform(const LineSplitter()).listen((raw) {
      final msg = jsonDecode(raw) as Map<String, dynamic>;
      final frame = msg['frame'];
      if (frame is Map) {
        if (frame['op'] == 'welcome' && !connected.isCompleted) connected.complete();
        if (frame['type'] == 'miniapp.rpc') {
          actions++;
          // Simulate a duplicate delivery of the same ID to an older receiver.
          if (frame['data']['op'] == 'call_skill') ws!.add(jsonEncode(frame));
        }
        ws!.add(jsonEncode(frame));
      } else {
        lastProjection = msg['visible'] as String? ?? lastProjection;
        requests.remove(msg['id'])!.complete(msg['response'] as Map<String, dynamic>);
      }
    });
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() async {
      await ws?.close();
      await server.close(force: true);
    });
    const caps = {
      'v': 1,
      'bridgeVersion': '0.2.5',
      'bootId': 'studio',
      'dshVersion': '0.2.2-rc.5',
      'host': {'name': 'Studio', 'platform': 'darwin', 'arch': 'arm64', 'isLocalAndroid': false},
      'transport': {'wsPath': '/gbridge/v1/stream', 'coalesceMs': 16, 'replayCapacity': 200},
      'domains': {
        'chat': {
          'ok': true,
          'features': ['steer', 'queue']
        }
      },
    };
    final channels = <String>{};
    server.listen((req) async {
      final path = req.uri.path;
      if (path.endsWith('/stream') && WebSocketTransformer.isUpgradeRequest(req)) {
        final socket = ws = await WebSocketTransformer.upgrade(req);
        socket.listen((raw) {
          final frame = jsonDecode(raw as String);
          final names = frame['channels'];
          if (names is List) channels.addAll(names.cast<String>());
          if (frame['channel'] is String) channels.add(frame['channel'] as String);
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
          'workspaces': [],
          'sessionsOk': true,
          'workspacesOk': true
        });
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
    final host = ctrl.addRemoteHost('http://127.0.0.1:${server.port}/?token=test-only',
        name: 'Studio', autoProbe: false, silent: true)!;
    await ctrl.switchHost(host.id, awaitConnect: true);
    await connected.future.timeout(const Duration(seconds: 4));
    expect(channels, contains('miniapp:v2'));
    final tools = await ctrl.checkMiniAppTools();
    expect(tools.canBuild && tools.canInvoke, isTrue, reason: tools.message);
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
        userInstruction: prompt, isNewApp: true, acceptance: '记两次显示 2', includeAiSkill: true);
    expect(await ctrl.handOffMiniAppToMainChat(prompt: draft, autoSend: false), true);
    expect(ctrl.getComposerDraftForActiveHost(), contains(prompt));
    final invalid = await tool('build', {
      'files': {'index.tsx': 'export default function Broken( {'},
      'previewOnly': true
    });
    expect(invalid['retryable'], true);
    expect(lastProjection, contains('index.tsx'));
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
    expect(lastProjection, contains('proposalId'));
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
    ctrl.startTemporaryChat(announce: false);
    expect((await ctrl.checkMiniAppTools()).canBuild, false);
    expect((await tool('call_skill', action))['ok'], false);
    expect(calls, 2);
    expect(actions, greaterThanOrEqualTo(12));
    expect(requests, isEmpty);
    ctrl.exitTemporaryChat(silent: true);
  }, skip: dsh == null ? 'Set GRASSBAG_DSH_TEST_ROOT for the real DSH pipeline' : false);
}
