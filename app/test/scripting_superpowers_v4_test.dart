import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/services/native_bridge.dart';
import 'package:grassbag/state/app_state.dart';
import 'package:grassbag/ui_adapter/ui_adapter.dart';
import 'package:shared_preferences/shared_preferences.dart';

Future<({ScriptingEngine engine, MiniAppHostBridge bridge})> _createRuntime(
  String code, {
  String id = 'test-superpowers-v4',
  Future<String> Function(
    String prompt, {
    String? system,
    String? presetId,
    String? providerId,
    String? modelId,
    void Function(String delta, String fullText)? onChunk,
  })? aiResponder,
  List<GbMiniAppPermission> grantedPermissions = const <GbMiniAppPermission>[
    GbMiniAppPermission.storage,
    GbMiniAppPermission.device,
  ],
}) async {
  final pkg = GbMiniAppPackage(
    id: id,
    name: 'Superpowers v4 Test',
    runtimeKind: GbMiniAppRuntimeKind.scripting,
    initialPage: 'index',
    pages: const {},
    entryFile: 'index.ts',
    files: <String, String>{'index.ts': code},
  );
  await GbMiniAppPermissionManager.instance.ensureLoaded();
  for (final p in grantedPermissions) {
    await GbMiniAppPermissionManager.instance.setGrant(id, p, GbPermissionGrant.granted);
  }
  final bridge = MiniAppHostBridge(
    package: pkg,
    persistKv: false,
    aiResponder: aiResponder,
  );
  final engine = ScriptingEngine(
    files: pkg.files,
    entryFile: pkg.entryFile,
    hostBindingsBuilder: bridge.buildBindings,
  );
  await bridge.hydrate();
  return (engine: engine, bridge: bridge);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const nativeChannel = MethodChannel('dev.grassbag/native');

  setUp(() {
    GrassBagController.disableAutoAppUpdateCheck = true;
    SharedPreferences.setMockInitialValues({});
    GbMiniAppPermissionManager.instance.resetForTest();
    MiniAppHostBridge.clearSharedMeshKvForTest();
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(nativeChannel, null);
    debugDefaultTargetPlatformOverride = null;
    GbMiniAppPermissionManager.instance.resetForTest();
    MiniAppHostBridge.clearSharedMeshKvForTest();
    GrassBagNativeBridge.instance.resetEventStream();
  });

  group('1. Phase 3-A 14 Native System Channels Wiring & Permission Gating', () {
    test('wires all 14 native channels (LocalAuth/Calendar/Reminder/Contacts/Vision/Device)', () async {
      final invokedMethods = <String>[];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(nativeChannel, (MethodCall call) async {
        invokedMethods.add(call.method);
        final args = call.arguments is Map ? call.arguments as Map : const <Object?, Object?>{};
        switch (call.method) {
          case 'localAuth.canEvaluate':
            return <String, Object?>{
              'ok': true,
              'canEvaluate': true,
              'biometryType': 'faceID',
            };
          case 'localAuth.authenticate':
            expect(args['reason'], '解锁保险箱');
            return <String, Object?>{
              'ok': true,
              'biometryType': 'faceID',
            };
          case 'calendar.listCalendars':
            return <String, Object?>{
              'ok': true,
              'calendars': <Object?>[
                <String, Object?>{'id': 'cal-1', 'title': '工作日程', 'type': 'local'},
              ],
            };
          case 'calendar.listEvents':
            return <String, Object?>{
              'ok': true,
              'events': <Object?>[
                <String, Object?>{'id': 'ev-100', 'title': '架构评审'},
              ],
            };
          case 'calendar.createEvent':
            expect(args['title'], '产品发布');
            return <String, Object?>{
              'ok': true,
              'id': 'ev-200',
              'event': <String, Object?>{'id': 'ev-200', 'title': '产品发布'},
            };
          case 'calendar.deleteEvent':
            expect(args['id'], 'ev-200');
            return <String, Object?>{'ok': true, 'deleted': true, 'id': 'ev-200'};
          case 'reminder.list':
            return <String, Object?>{
              'ok': true,
              'reminders': <Object?>[
                <String, Object?>{'id': 'rem-1', 'title': '买咖啡', 'isCompleted': false},
              ],
            };
          case 'reminder.create':
            expect(args['title'], '发版检查');
            return <String, Object?>{
              'ok': true,
              'id': 'rem-2',
              'reminder': <String, Object?>{'id': 'rem-2', 'title': '发版检查', 'isCompleted': false},
            };
          case 'reminder.complete':
            expect(args['id'], 'rem-2');
            expect(args['completed'], true);
            return <String, Object?>{'ok': true, 'id': 'rem-2', 'isCompleted': true};
          case 'contacts.search':
            expect(args['query'], 'Alice');
            return <String, Object?>{
              'ok': true,
              'contacts': <Object?>[
                <String, Object?>{'id': 'c-1', 'name': 'Alice Chen', 'phone': '+86-1380000'},
              ],
              'total': 1,
            };
          case 'contacts.getAll':
            return <String, Object?>{
              'ok': true,
              'contacts': <Object?>[
                <String, Object?>{'id': 'c-1', 'name': 'Alice Chen'},
                <String, Object?>{'id': 'c-2', 'name': 'Bob Li'},
              ],
              'total': 2,
            };
          case 'vision.recognizeText':
            return <String, Object?>{
              'ok': true,
              'text': 'Hello GrassBag\nLine 2',
              'blocks': <Object?>[
                <String, Object?>{'text': 'Hello GrassBag', 'confidence': 0.99},
                <String, Object?>{'text': 'Line 2', 'confidence': 0.95},
              ],
            };
          case 'device.getStatus':
            return <String, Object?>{
              'ok': true,
              'batteryLevel': 0.72,
              'batteryState': 'charging',
              'isLowPowerMode': true,
              'brightness': 0.45,
              'orientation': 'landscapeRight',
              'platform': 'ios',
            };
          case 'device.setBrightness':
            return <String, Object?>{
              'ok': true,
              'brightness': args['brightness'],
            };
        }
        return null;
      });

      const code = '''
export async function runAll14() {
  const canEval = await LocalAuth.canEvaluate();
  const authOk = await LocalAuth.authenticate("解锁保险箱");

  const cals = await Calendar.listCalendars();
  const evList = await Calendar.listEvents({ limit: 10 });
  const createdEv = await Calendar.createEvent({ title: "产品发布" });
  const deletedEv = await Calendar.deleteEvent(createdEv.id);

  const remList = await Reminder.list({ completed: false });
  const createdRem = await Reminder.create({ title: "发版检查" });
  const completedRem = await Reminder.complete(createdRem.id, true);

  const foundContacts = await Contacts.search("Alice");
  const allContacts = await Contacts.getAll({ limit: 50 });

  const ocr = await Vision.recognizeText({
    base64: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=",
    accurate: true,
  });

  const status = await Device.getStatus();
  const setBr = await Device.setBrightness(0.65);

  return {
    canEval: canEval.canEvaluate,
    biometryType: LocalAuth.biometryType,
    authOk,
    calCount: cals.calendars.length,
    evTitle: evList.events[0].title,
    createdEvId: createdEv.id,
    deletedEv,
    remCount: remList.reminders.length,
    completedRemOk: completedRem.ok && completedRem.isCompleted,
    contactSearchName: foundContacts[0].name,
    contactTotal: allContacts.total,
    ocrText: ocr.text,
    ocrLinesCount: ocr.lines.length,
    batteryLevel: Device.batteryLevel,
    batteryState: Device.batteryState,
    lowPower: Device.isLowPowerModeEnabled,
    orientation: Device.orientation,
    brightnessAfterSet: Device.brightness,
    setBrOk: setBr.ok,
    statusOk: status.ok,
  };
}
''';

      final rt = await _createRuntime(
        code,
        id: 'test-14-channels',
        grantedPermissions: const [
          GbMiniAppPermission.device,
          GbMiniAppPermission.biometrics,
          GbMiniAppPermission.calendar,
          GbMiniAppPermission.contacts,
          GbMiniAppPermission.media,
        ],
      );
      await rt.engine.start();
      final res = await rt.engine.callExport('runAll14') as Map;
      rt.bridge.dispose();

      expect(res['canEval'], isTrue);
      expect(res['biometryType'], 'faceID');
      expect(res['authOk'], isTrue);
      expect(res['calCount'], 1);
      expect(res['evTitle'], '架构评审');
      expect(res['createdEvId'], 'ev-200');
      expect(res['deletedEv'], isTrue);
      expect(res['remCount'], 1);
      expect(res['completedRemOk'], isTrue);
      expect(res['contactSearchName'], 'Alice Chen');
      expect(res['contactTotal'], 2);
      expect(res['ocrText'], 'Hello GrassBag\nLine 2');
      expect(res['ocrLinesCount'], 2);
      expect(res['batteryLevel'], closeTo(0.72, 0.001));
      expect(res['batteryState'], 'charging');
      expect(res['lowPower'], isTrue);
      expect(res['orientation'], 'landscapeRight');
      expect(res['brightnessAfterSet'], closeTo(0.65, 0.001));
      expect(res['setBrOk'], isTrue);
      expect(res['statusOk'], isTrue);

      // Verify all 14 MethodChannel methods were called!
      expect(
        invokedMethods,
        containsAll(<String>[
          'localAuth.canEvaluate',
          'localAuth.authenticate',
          'calendar.listCalendars',
          'calendar.listEvents',
          'calendar.createEvent',
          'calendar.deleteEvent',
          'reminder.list',
          'reminder.create',
          'reminder.complete',
          'contacts.search',
          'contacts.getAll',
          'vision.recognizeText',
          'device.getStatus',
          'device.setBrightness',
        ]),
      );
    });

    test('fails closed on ungranted permissions and returns structured fallback when native bridge unavailable', () async {
      // No native MethodChannel handler -> triggers structured degradation on desktop/unsupported platforms
      debugDefaultTargetPlatformOverride = TargetPlatform.linux;

      const deniedCode = '''
export async function testDenied() {
  const results = {};
  for (const [key, fn] of [
    ["localAuth", () => LocalAuth.authenticate("test")],
    ["calendar", () => Calendar.listCalendars()],
    ["reminder", () => Reminder.list()],
    ["contacts", () => Contacts.getAll()],
    ["vision", () => Vision.recognizeText({ base64: "AAAA" })],
  ]) {
    try {
      await fn();
      results[key] = "allowed";
    } catch (e) {
      results[key] = String(e);
    }
  }
  return results;
}
''';
      final deniedRt = await _createRuntime(
        deniedCode,
        id: 'test-14-denied',
        grantedPermissions: const [], // nothing granted
      );
      await deniedRt.engine.start();
      final deniedRes = await deniedRt.engine.callExport('testDenied') as Map;
      deniedRt.bridge.dispose();

      for (final key in ['localAuth', 'calendar', 'reminder', 'contacts', 'vision']) {
        expect(deniedRes[key]?.toString(), contains('权限被拒绝'), reason: 'Expected $key to fail closed');
      }

      // Now grant permissions on unsupported platform (Linux has no native channel) -> structured fallback
      const fallbackCode = '''
export async function testFallback() {
  const evalRes = await LocalAuth.canEvaluate();
  const authRes = await LocalAuth.authenticateWithResult({ reason: "test" });
  const calRes = await Calendar.listCalendars();
  const remRes = await Reminder.list();
  const contactRes = await Contacts.getAll();
  const visionRes = await Vision.recognizeText({ base64: "AAAA" });
  const devRes = await Device.getStatus();
  return {
    evalUnsupported: evalRes.ok === false && evalRes.unsupported === true,
    authUnsupported: authRes.ok === false && authRes.unsupported === true,
    calUnsupported: calRes.ok === false && calRes.unsupported === true,
    remUnsupported: remRes.ok === false && remRes.unsupported === true,
    contactUnsupported: contactRes.ok === false && contactRes.unsupported === true,
    visionUnsupported: visionRes.ok === false && visionRes.unsupported === true,
    devUnsupported: devRes.ok === false && devRes.unsupported === true,
  };
}
''';
      final fallbackRt = await _createRuntime(
        fallbackCode,
        id: 'test-14-fallback',
        grantedPermissions: const [
          GbMiniAppPermission.device,
          GbMiniAppPermission.biometrics,
          GbMiniAppPermission.calendar,
          GbMiniAppPermission.contacts,
          GbMiniAppPermission.media,
        ],
      );
      await fallbackRt.engine.start();
      final fallbackRes = await fallbackRt.engine.callExport('testFallback') as Map;
      fallbackRt.bridge.dispose();

      expect(fallbackRes['evalUnsupported'], isTrue);
      expect(fallbackRes['authUnsupported'], isTrue);
      expect(fallbackRes['calUnsupported'], isTrue);
      expect(fallbackRes['remUnsupported'], isTrue);
      expect(fallbackRes['contactUnsupported'], isTrue);
      expect(fallbackRes['visionUnsupported'], isTrue);
      expect(fallbackRes['devUnsupported'], isTrue);
    });
  });

  group('2. Global EventSource (SSE) Availability & Permission Gating', () {
    test('new EventSource(url, opts) streams SSE messages and custom events globally', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));

      server.listen((HttpRequest req) async {
        req.response.statusCode = 200;
        req.response.headers.set('content-type', 'text/event-stream; charset=utf-8');
        req.response.headers.set('cache-control', 'no-cache');
        req.response.write('id: 1\ndata: hello-sse\n\n');
        req.response.write('event: custom\nid: 2\ndata: {"ok":true}\n\n');
        await req.response.flush();
        await req.response.close();
      });

      final url = 'http://127.0.0.1:${server.port}/events';
      final code = '''
const received = [];
let opened = false;
let lastId = "";

export function startStream() {
  const es = new EventSource("$url", { headers: { "X-Test": "1" } });
  es.onopen = () => { opened = true; };
  es.onmessage = (ev) => {
    received.push("msg:" + ev.data);
    lastId = es.lastEventId;
  };
  es.addEventListener("custom", (ev) => {
    received.push("custom:" + ev.data);
    lastId = ev.lastEventId;
    es.close();
  });
  return { hasGlobal: typeof EventSource !== "undefined", url: es.url };
}

export function getResult() {
  return { opened, received, lastId };
}
''';
      final rt = await _createRuntime(
        code,
        id: 'test-eventsource-ok',
        grantedPermissions: const [GbMiniAppPermission.network],
      );
      await rt.engine.start();
      final init = await rt.engine.callExport('startStream') as Map;
      expect(init['hasGlobal'], isTrue);
      expect(init['url'], url);

      Map<Object?, Object?> snapshot = const {};
      for (var i = 0; i < 40; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 50));
        snapshot = (await rt.engine.callExport('getResult')) as Map<Object?, Object?>;
        final list = snapshot['received'] as List?;
        if (list != null && list.length >= 2) break;
      }
      rt.bridge.dispose();

      expect(snapshot['opened'], isTrue);
      expect(snapshot['received'], containsAll(<String>['msg:hello-sse', 'custom:{"ok":true}']));
      expect(snapshot['lastId'], '2');
    });

    test('EventSource emits error and closes when network permission is denied', () async {
      const code = '''
let errorMsg = "";
let stateAfter = -1;

export function startDenied() {
  const es = new EventSource("http://127.0.0.1:9999/sse");
  es.onerror = (ev) => {
    errorMsg = ev.message || "error";
    stateAfter = es.readyState;
  };
}

export function getState() {
  return { errorMsg, stateAfter };
}
''';
      final rt = await _createRuntime(
        code,
        id: 'test-eventsource-denied',
        grantedPermissions: const [],
      );
      await rt.engine.start();
      await rt.engine.callExport('startDenied');
      await Future<void>.delayed(const Duration(milliseconds: 80));
      final st = await rt.engine.callExport('getState') as Map;
      rt.bridge.dispose();

      expect(st['errorMsg']?.toString(), contains('权限被拒绝'));
      expect(st['stateAfter'], 2); // CLOSED
    });
  });

  group('3. GrassBag Superpowers v4 SDK (agent / mcp / phoneControl / workspace / host.exec / mesh)', () {
    test('GrassBag.agent.run executes multi-turn tool callbacks, onStep, and onToken', () async {
      var callIdx = 0;
      Future<String> fakeAi(
        String prompt, {
        String? system,
        String? presetId,
        String? providerId,
        String? modelId,
        void Function(String delta, String fullText)? onChunk,
      }) async {
        callIdx++;
        if (callIdx == 1) {
          onChunk?.call('{"tool_call":', '{"tool_call":');
          return '{"tool_call":{"name":"calcSum","arguments":{"a":17,"b":25}}}';
        }
        expect(prompt, contains('42'));
        onChunk?.call('结果是 42', '结果是 42');
        return '{"final":"计算完成，结果是 42"}';
      }

      const code = '''
export async function runAgentDemo() {
  const steps = [];
  const tokens = [];
  const res = await GrassBag.agent.run({
    prompt: "帮我算 17 + 25",
    systemPrompt: "你是严谨的数学助手",
    maxTurns: 4,
    tools: [
      {
        name: "calcSum",
        description: "计算两数之和",
        execute: (args) => ({ sum: args.a + args.b }),
      },
    ],
    onStep: (step) => steps.push(step.type + ":" + (step.tool || "final")),
    onToken: (delta) => tokens.push(delta),
  });
  return {
    version: GrassBag.version,
    ok: res.ok,
    output: res.output,
    turns: res.turns,
    toolCalls: res.toolCalls,
    steps,
    tokenCount: tokens.length,
  };
}
''';
      final rt = await _createRuntime(
        code,
        id: 'test-agent-v4',
        aiResponder: fakeAi,
        grantedPermissions: const [GbMiniAppPermission.agent],
      );
      await rt.engine.start();
      final res = await rt.engine.callExport('runAgentDemo') as Map;
      rt.bridge.dispose();

      expect(res['version'], '4.0.0');
      expect(res['ok'], isTrue);
      expect(res['output'], '计算完成，结果是 42');
      expect(res['turns'], 2);
      expect(res['toolCalls'], 1);
      expect(res['steps'], <String>['tool_call:calcSum', 'final:final']);
      expect(res['tokenCount'], greaterThanOrEqualTo(2));
    });

    test('GrassBag.mcp gates on high-risk mcp permission and degrades cleanly when disconnected', () async {
      const code = '''
export async function checkMcp() {
  const list = await GrassBag.mcp.listTools();
  const callRes = await GrassBag.mcp.call("github", "list_issues", { repo: "grassbag" });
  return { list, callRes };
}
''';
      // 1. Denied without mcp permission
      final deniedRt = await _createRuntime(
        code,
        id: 'test-mcp-denied',
        grantedPermissions: const [],
      );
      await deniedRt.engine.start();
      await expectLater(
        () => deniedRt.engine.callExport('checkMcp'),
        throwsA(isA<Object>().having((e) => e.toString(), 'msg', contains('权限被拒绝'))),
      );
      deniedRt.bridge.dispose();

      // 2. Disconnected degradation when granted
      final degradedRt = await _createRuntime(
        code,
        id: 'test-mcp-degraded',
        grantedPermissions: const [GbMiniAppPermission.mcp],
      );
      await degradedRt.engine.start();
      final degradedRes = await degradedRt.engine.callExport('checkMcp') as Map;
      degradedRt.bridge.dispose();
      expect((degradedRes['list'] as Map)['available'], isFalse);
      expect((degradedRes['callRes'] as Map)['available'], isFalse);

      // 3. Connected override
      final okRt = await _createRuntime(
        code,
        id: 'test-mcp-ok',
        grantedPermissions: const [GbMiniAppPermission.mcp],
      );
      okRt.bridge.mcpListToolsOverrideForTest = () async => <String, Object?>{
            'ok': true,
            'available': true,
            'tools': <Object?>[
              <String, Object?>{'server': 'github', 'name': 'list_issues'},
            ],
          };
      okRt.bridge.mcpCallToolOverrideForTest = (server, tool, args) async => <String, Object?>{
            'ok': true,
            'server': server,
            'tool': tool,
            'issues': <Object?>['#430'],
          };
      await okRt.engine.start();
      final okRes = await okRt.engine.callExport('checkMcp') as Map;
      okRt.bridge.dispose();
      expect((okRes['list'] as Map)['ok'], isTrue);
      expect(((okRes['callRes'] as Map)['issues'] as List).first, '#430');
    });

    test('GrassBag.phoneControl enforces phoneControl permission and drives UI automation', () async {
      const code = '''
export async function drivePhone() {
  const tree = await GrassBag.phoneControl.snapshotUiTree();
  const tapRes = await GrassBag.phoneControl.tap({ x: 120, y: 340 });
  const typeRes = await GrassBag.phoneControl.typeText("hello");
  const swipeRes = await GrassBag.phoneControl.swipe({ x: 100, y: 600 }, { x: 100, y: 200 }, { durationMs: 250 });
  const shot = await GrassBag.phoneControl.screenshot();
  const waited = await GrassBag.phoneControl.waitFor("提交订单", 300);
  return { treeOk: tree.ok, tapOk: tapRes.ok, typeOk: typeRes.ok, swipeOk: swipeRes.ok, shotOk: shot.ok, matched: waited.matched };
}
''';
      final deniedRt = await _createRuntime(
        code,
        id: 'test-phone-denied',
        grantedPermissions: const [],
      );
      await deniedRt.engine.start();
      await expectLater(
        () => deniedRt.engine.callExport('drivePhone'),
        throwsA(isA<Object>().having((e) => e.toString(), 'msg', contains('权限被拒绝'))),
      );
      deniedRt.bridge.dispose();

      final actions = <String>[];
      final okRt = await _createRuntime(
        code,
        id: 'test-phone-ok',
        grantedPermissions: const [GbMiniAppPermission.phoneControl],
      );
      okRt.bridge.phoneControlOverrideForTest = (action, args) async {
        actions.add(action);
        if (action == 'snapshotUiTree') {
          return <String, Object?>{
            'ok': true,
            'available': true,
            'xml': '<node text="提交订单" bounds="[0,0][100,50]"/>',
          };
        }
        return <String, Object?>{'ok': true, 'action': action, ...args};
      };
      await okRt.engine.start();
      final res = await okRt.engine.callExport('drivePhone') as Map;
      okRt.bridge.dispose();

      expect(res['treeOk'], isTrue);
      expect(res['tapOk'], isTrue);
      expect(res['typeOk'], isTrue);
      expect(res['swipeOk'], isTrue);
      expect(res['shotOk'], isTrue);
      expect(res['matched'], isTrue);
      expect(actions, containsAll(<String>['snapshotUiTree', 'tap', 'typeText', 'swipe', 'screenshot']));
    });

    test('GrassBag.host.exec and GrassBag.workspace writeFile/applyPatch/git enforce permissions and sandbox guards', () async {
      final files = <String, String>{
        'lib/hello.txt': 'line1\nhello world\nline3',
      };
      const code = '''
export async function testWorkspaceAndExec() {
  const blockedTraverse = await GrassBag.workspace.writeFile("../outside.txt", "bad");
  const blockedCmd = await GrassBag.host.exec("rm -rf /");
  const writeOk = await GrassBag.workspace.writeFile("lib/new.txt", "created");
  const patchOk = await GrassBag.workspace.applyPatch("lib/hello.txt", {
    find: "hello world",
    replace: "hello grassbag v4",
  });
  const gitSt = await GrassBag.workspace.git.status();
  const gitDiff = await GrassBag.workspace.git.diff();
  const execOk = await GrassBag.host.exec("echo hi");
  return {
    blockedTraverse: blockedTraverse.blocked === true,
    blockedCmd: blockedCmd.blocked === true,
    writeOk: writeOk.ok === true,
    patchOk: patchOk.ok === true && patchOk.replacements === 1,
    gitBranch: gitSt.branch,
    diffCount: gitDiff.diffs.length,
    execStdout: execOk.stdout,
  };
}
''';
      final rt = await _createRuntime(
        code,
        id: 'test-ws-exec',
        grantedPermissions: const [
          GbMiniAppPermission.workspace,
          GbMiniAppPermission.workspaceWrite,
          GbMiniAppPermission.hostExec,
        ],
      );
      rt.bridge.workspaceReadOverrideForTest = (path) async {
        if (!files.containsKey(path)) return <String, Object?>{'error': true};
        return <String, Object?>{'text': files[path]};
      };
      rt.bridge.workspaceWriteOverrideForTest = (path, content, opts) async {
        files[path] = content;
        return <String, Object?>{'ok': true, 'path': path, 'mtimeMs': 12345};
      };
      rt.bridge.workspaceGitOverrideForTest = (op, args) async {
        if (op == 'status') return <String, Object?>{'ok': true, 'branch': 'main', 'clean': false};
        return <String, Object?>{
          'ok': true,
          'diffs': <Object?>[
            <String, Object?>{'path': 'lib/hello.txt', 'added': 1, 'removed': 1},
          ],
        };
      };
      rt.bridge.hostExecOverrideForTest = (cmd, opts) async => <String, Object?>{
            'ok': true,
            'stdout': 'hi\n',
            'exitCode': 0,
          };

      await rt.engine.start();
      final res = await rt.engine.callExport('testWorkspaceAndExec') as Map;
      rt.bridge.dispose();

      expect(res['blockedTraverse'], isTrue);
      expect(res['blockedCmd'], isTrue);
      expect(res['writeOk'], isTrue);
      expect(res['patchOk'], isTrue);
      expect(files['lib/new.txt'], 'created');
      expect(files['lib/hello.txt'], 'line1\nhello grassbag v4\nline3');
      expect(res['gitBranch'], 'main');
      expect(res['diffCount'], 1);
      expect(res['execStdout'], 'hi\n');
    });

    test('GrassBag.mesh supports kv CRUD, handoff envelope, transport sync, and permission gating', () async {
      const code = '''
export async function testMesh() {
  const setRes = await GrassBag.mesh.kv.set("theme.accent", "#34C759");
  const val = await GrassBag.mesh.kv.get("theme.accent");
  const list = await GrassBag.mesh.kv.list("theme.");
  const handoff = await GrassBag.mesh.handoff("focus-timer", { remainingSec: 420 }, { targetDevice: "macbook" });
  const restored = await GrassBag.mesh.getHandoff("focus-timer");
  const delRes = await GrassBag.mesh.kv.delete("theme.accent");
  const afterDel = await GrassBag.mesh.kv.get("theme.accent");
  return {
    synced: setRes.synced,
    val,
    listLen: list.length,
    handoffDispatched: handoff.dispatched,
    restoredSec: restored.state.remainingSec,
    deleted: delRes.deleted,
    afterDel,
  };
}
''';
      final transportOps = <String>[];
      final rt = await _createRuntime(
        code,
        id: 'test-mesh-v4',
        grantedPermissions: const [GbMiniAppPermission.mesh],
      );
      rt.bridge.meshTransportOverrideForTest = (op, payload) async {
        transportOps.add(op);
        return <String, Object?>{'ok': true};
      };
      await rt.engine.start();
      final res = await rt.engine.callExport('testMesh') as Map;
      rt.bridge.dispose();

      expect(res['synced'], isTrue);
      expect(res['val'], '#34C759');
      expect(res['listLen'], 1);
      expect(res['handoffDispatched'], isTrue);
      expect(res['restoredSec'], 420);
      expect(res['deleted'], isTrue);
      expect(res['afterDel'], isNull);
      expect(transportOps, containsAll(<String>['kv.set', 'handoff', 'kv.delete']));
    });

    test('Permission static detection & AI Skill handbook cover all Superpowers v4 capabilities', () {
      const src = '''
const es = new EventSource("https://example.com/sse");
await LocalAuth.authenticate("check");
await Calendar.listCalendars();
await Contacts.getAll();
await Vision.recognizeText({ base64: "AAAA" });
await GrassBag.agent.run({ prompt: "hi" });
await GrassBag.mcp.listTools();
await GrassBag.phoneControl.snapshotUiTree();
await GrassBag.workspace.writeFile("a.txt", "b");
await GrassBag.host.exec("ls");
await GrassBag.mesh.kv.get("k");
''';
      final pkg = GbMiniAppPackage(
        id: 'detect-v4',
        name: 'Detect v4',
        runtimeKind: GbMiniAppRuntimeKind.scripting,
        initialPage: 'index',
        pages: const {},
        entryFile: 'index.ts',
        files: const {'index.ts': src},
      );
      final detected = GbMiniAppPermissionManager.detectPermissions(pkg);
      expect(
        detected,
        containsAll(<GbMiniAppPermission>[
          GbMiniAppPermission.network,
          GbMiniAppPermission.biometrics,
          GbMiniAppPermission.calendar,
          GbMiniAppPermission.contacts,
          GbMiniAppPermission.media,
          GbMiniAppPermission.agent,
          GbMiniAppPermission.mcp,
          GbMiniAppPermission.phoneControl,
          GbMiniAppPermission.workspace,
          GbMiniAppPermission.workspaceWrite,
          GbMiniAppPermission.hostRpc,
          GbMiniAppPermission.hostExec,
          GbMiniAppPermission.mesh,
        ]),
      );

      for (final token in <String>[
        'GrassBag.agent.run',
        'GrassBag.mcp',
        'GrassBag.phoneControl',
        'GrassBag.workspace.writeFile',
        'GrassBag.host.exec',
        'GrassBag.mesh',
        'EventSource',
        'LocalAuth',
        'Vision',
      ]) {
        expect(GbMiniAppAiSkill.superpowersV4Guide, contains(token));
      }
    });
  });
}
