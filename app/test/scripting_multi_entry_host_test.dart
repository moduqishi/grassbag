import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/ui_adapter/mini_app_capabilities.dart';
import 'package:grassbag/ui_adapter/mini_app_registry.dart';
import 'package:grassbag/ui_adapter/mini_app_skill_registry.dart';
import 'package:grassbag/ui_adapter/ui_protocol.dart';
import 'package:shared_preferences/shared_preferences.dart';

GbMiniAppPackage _makeScriptingPkg({
  String id = 'test-multi-entry',
  String name = '多入口测试包',
  String version = '1.0.0',
  String entryFile = 'index.tsx',
  String? widgetFile,
  required Map<String, String> files,
  Map<String, dynamic> scriptingMeta = const <String, dynamic>{},
}) {
  return GbMiniAppPackage(
    id: id,
    name: name,
    subtitle: 'Phase 3-C multi-entry test package',
    icon: 'sparkles',
    version: version,
    initialPage: 'home',
    pages: const <String, GbMiniAppPageSpec>{},
    runtimeKind: GbMiniAppRuntimeKind.scripting,
    entryFile: entryFile,
    widgetFile: widgetFile,
    files: files,
    scriptingMeta: scriptingMeta,
    permissions: const <String>['storage', 'device'],
  );
}

String _sha256Hex(String text) {
  final digest = MiniAppCrypto.sha256(Uint8List.fromList(utf8.encode(text)));
  return digest.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    GbMiniAppRegistry.instance.resetForTest();
  });

  group('Phase 3-C: Multi-Entrypoint Discovery (MiniAppEntrypointRegistry)', () {
    test('discovers all standard .scripting entrypoints and metadata', () async {
      final pkg = _makeScriptingPkg(
        files: <String, String>{
          'script.json': jsonEncode(<String, dynamic>{
            'name': '全能效率助手',
            'version': '1.2.3',
            'runInBackground': true,
            'intentInputTypes': <String>['text', 'url'],
            'widgetFamilies': <String>[
              'systemSmall',
              'systemMedium',
              'accessoryRectangular',
            ],
            'remoteResource': <String, dynamic>{
              'url': 'https://cdn.example.com/scripts/all-in-one.json',
              'autoUpdateInterval': 3600,
              'version': '1.2.3',
            },
          }),
          'index.tsx': 'export default function App() { return <Text>Main</Text>; }',
          'widget.tsx': 'Widget.present(<Text>{Widget.family}</Text>);',
          'intent.tsx': 'Script.exit(Intent.text("ok"));',
          'app_intents.tsx':
              'AppIntentManager.register({ name: "ping", perform: () => "pong" });',
          'assistant_tool.tsx': '''
import { AssistantTool } from "scripting";
AssistantTool.registerExecuteTool({
  name: "lookup_weather",
  description: "查询城市天气",
  execute: async (args) => ({ city: args.city, temp: 24 }),
});
AssistantTool.registerExecuteToolWithApproval("delete_note", async (args) => ({ deleted: args.id }));
export async function summarizeText(args: { text: string }) {
  return { length: args.text.length };
}
''',
          'live_activity.tsx': 'export default function Live() { return <Text>Live</Text>; }',
          'control_widget.tsx': 'ControlWidget.present(<Text>Toggle</Text>);',
        },
      );

      final entries = discoverEntrypoints(pkg);
      final kinds = entries.map((e) => e.kind).toSet();
      expect(
        kinds,
        containsAll(<MiniAppEntrypointKind>{
          MiniAppEntrypointKind.main,
          MiniAppEntrypointKind.widget,
          MiniAppEntrypointKind.intent,
          MiniAppEntrypointKind.assistantTool,
          MiniAppEntrypointKind.liveActivity,
          MiniAppEntrypointKind.controlWidget,
        }),
      );

      final widgetEntry =
          entries.firstWhere((e) => e.kind == MiniAppEntrypointKind.widget);
      expect(widgetEntry.filePath, 'widget.tsx');
      expect(
        widgetEntry.supportedWidgetFamilies,
        <String>['systemSmall', 'systemMedium', 'accessoryRectangular'],
      );

      final intentEntries =
          entries.where((e) => e.kind == MiniAppEntrypointKind.intent).toList();
      expect(intentEntries.map((e) => e.filePath), containsAll(<String>['intent.tsx', 'app_intents.tsx']));
      expect(intentEntries.first.intentInputTypes, <String>['text', 'url']);

      final toolEntry =
          entries.firstWhere((e) => e.kind == MiniAppEntrypointKind.assistantTool);
      expect(
        toolEntry.assistantTools.map((t) => t.name),
        containsAll(<String>['lookup_weather', 'delete_note', 'summarizeText']),
      );
      expect(
        toolEntry.assistantTools.firstWhere((t) => t.name == 'delete_note').requiresApproval,
        isTrue,
      );

      // Verify GbMiniAppRegistry incremental indexing & remoteResource helpers
      await GbMiniAppRegistry.instance.upsertCustomApp(pkg);
      expect(
        GbMiniAppRegistry.instance.discoverEntrypointsForApp(pkg.id).length,
        entries.length,
      );
      expect(
        GbMiniAppRegistry.instance.findAppsWithEntrypoint(MiniAppEntrypointKind.assistantTool),
        isNotEmpty,
      );
      expect(
        GbMiniAppRegistry.instance.listAllAssistantTools().map((t) => t.name),
        contains('lookup_weather'),
      );
      final remoteSpec = GbMiniAppRegistry.instance.remoteResourceForApp(pkg.id);
      expect(remoteSpec, isNotNull);
      expect(remoteSpec!.url, 'https://cdn.example.com/scripts/all-in-one.json');
      expect(remoteSpec.autoUpdateInterval, 3600);
      expect(remoteSpec.version, '1.2.3');
    });

    test('widget entrypoint defaults to all 6 standard WidgetKit families when undeclared', () {
      final pkg = _makeScriptingPkg(
        files: const <String, String>{
          'widget.tsx': 'Widget.present(<Text>Hello</Text>);',
        },
      );
      final entries = discoverEntrypoints(pkg);
      expect(entries, hasLength(1));
      expect(entries.single.kind, MiniAppEntrypointKind.widget);
      expect(entries.single.supportedWidgetFamilies, kScriptingWidgetFamilies);
    });
  });

  group('Phase 3-C: Headless widget.tsx Host (runWidgetEntrypoint)', () {
    test('captures resolved Widget.present VNode tree, family, parameter, and reloadPolicy', () async {
      final nextMs = DateTime.utc(2027, 1, 1, 12, 0).millisecondsSinceEpoch;
      final pkg = _makeScriptingPkg(
        files: <String, String>{
          'widget.tsx': '''
import { Widget, VStack, Text } from "scripting";

function StatusWidget() {
  return (
    <VStack spacing={6}>
      <Text>Family:{Widget.family}</Text>
      <Text>Param:{Widget.parameter}</Text>
      <Text>Size:{Widget.displaySize.width}x{Widget.displaySize.height}</Text>
    </VStack>
  );
}

Widget.present(<StatusWidget />, {
  policy: "after",
  date: $nextMs,
});
''',
        },
      );

      final res = await runWidgetEntrypoint(
        package: pkg,
        family: 'accessoryRectangular',
        parameter: 'Beijing',
      );
      expect(res.ok, isTrue, reason: res.error);
      expect(res.family, 'accessoryRectangular');
      expect(res.parameter, 'Beijing');
      expect(res.vnode, isNotNull);
      expect(res.vnode!.tag, 'VStack');
      expect(res.reloadPolicy.policy, 'after');
      expect(res.reloadPolicy.nextReloadAtMs, nextMs);

      final children = (res.vnodeJson!['children'] as List).cast<Map<String, dynamic>>();
      final renderedTexts = <String>[
        for (final child in children)
          ((child['children'] as List?) ?? const <Object?>[]).map((e) => e.toString()).join(),
      ];
      expect(renderedTexts, contains('Family:accessoryRectangular'));
      expect(renderedTexts, contains('Param:Beijing'));
      expect(renderedTexts.any((t) => t.startsWith('Size:172')), isTrue);
    });

    test('supports all 6 standard WidgetKit families and rejects unsupported family', () async {
      final pkg = _makeScriptingPkg(
        files: const <String, String>{
          'widget.tsx': '''
import { Widget, Text } from "scripting";
Widget.present(<Text>{Widget.family}</Text>, { policy: "never" });
''',
        },
      );

      for (final fam in kScriptingWidgetFamilies) {
        final res = await runWidgetEntrypoint(package: pkg, family: fam);
        expect(res.ok, isTrue, reason: 'family=$fam error=${res.error}');
        expect(res.reloadPolicy.policy, 'never');
        expect(jsonEncode(res.vnodeJson), contains(fam));
      }

      final invalid = await runWidgetEntrypoint(package: pkg, family: 'invalidFamily');
      expect(invalid.ok, isFalse);
      expect(invalid.error, contains('不支持的小组件尺寸家族'));
    });
  });

  group('Phase 3-C: Headless intent.tsx / app_intents.tsx Host (runIntentEntrypoint)', () {
    test('injects Intent.textsParameter, shortcutParameter, Script.queryParameters and captures Script.exit', () async {
      final pkg = _makeScriptingPkg(
        files: const <String, String>{
          'intent.tsx': '''
import { Intent, Script } from "scripting";

const firstText = Intent.textsParameter[0] ?? "";
const mode = Script.queryParameters.mode ?? "normal";
const shortcutVal = Intent.shortcutParameter;

Script.exit(Intent.json({
  echo: firstText,
  mode,
  shortcutVal,
  fromShortcuts: Intent.isCalledFromShortcuts,
}));
''',
        },
      );

      final res = await runIntentEntrypoint(
        package: pkg,
        intentInput: '整理今日待办',
        queryParameters: const <String, Object?>{'mode': 'brief'},
      );
      expect(res.ok, isTrue, reason: res.error);
      expect(res.entryFile, 'intent.tsx');
      expect(res.outputType, 'json');
      expect(res.output, isA<Map>());
      final map = res.output as Map;
      expect(map['echo'], '整理今日待办');
      expect(map['mode'], 'brief');
      expect(map['shortcutVal'], '整理今日待办');
      expect(map['fromShortcuts'], isTrue);
    });

    test('dispatches named AppIntentManager handler in app_intents.tsx', () async {
      final pkg = _makeScriptingPkg(
        files: const <String, String>{
          'app_intents.tsx': '''
import { AppIntentManager, Intent } from "scripting";

AppIntentManager.register({
  name: "wordCount",
  perform: async (input) => {
    const text = String(input ?? "");
    return Intent.text("len=" + text.length);
  },
});
''',
        },
      );

      final res = await runIntentEntrypoint(
        package: pkg,
        intentName: 'wordCount',
        intentInput: 'GrassBag',
      );
      expect(res.ok, isTrue, reason: res.error);
      expect(res.entryFile, 'app_intents.tsx');
      expect(res.outputType, 'text');
      expect(res.outputText, 'len=8');
    });

    test('captures runtime error and stack trace cleanly', () async {
      final pkg = _makeScriptingPkg(
        files: const <String, String>{
          'intent.tsx': 'throw new Error("intent_boom");',
        },
      );

      final res = await runIntentEntrypoint(package: pkg);
      expect(res.ok, isFalse);
      expect(res.error, contains('intent_boom'));
      expect(res.errorStack, isNotNull);
    });
  });

  group('Phase 3-C: Headless assistant_tool.tsx Host (runAssistantToolEntrypoint)', () {
    final assistantPkg = _makeScriptingPkg(
      id: 'assistant-tools-demo',
      name: 'AI 工具箱',
      files: const <String, String>{
        'assistant_tool.tsx': '''
import { AssistantTool } from "scripting";

AssistantTool.registerExecuteTool({
  name: "calc_bmi",
  description: "计算身体质量指数 BMI",
  parameters: {
    type: "object",
    properties: {
      weightKg: { type: "number" },
      heightM: { type: "number" },
    },
    required: ["weightKg", "heightM"],
  },
  execute: async (args) => {
    const bmi = Math.round((args.weightKg / (args.heightM * args.heightM)) * 10) / 10;
    return {
      ok: true,
      bmi,
      summary: "BMI 为 " + bmi,
    };
  },
});

AssistantTool.registerApprovalRequest("purge_cache", (args) => {
  return "确认清空命名空间 " + (args.scope ?? "default") + " 的缓存吗？";
});

AssistantTool.registerExecuteToolWithApproval({
  name: "purge_cache",
  description: "清空缓存（需确认）",
  execute: async (args) => {
    return { ok: true, purged: args.scope ?? "default", summary: "已清空缓存" };
  },
});

export async function pingTool(args: { message?: string }) {
  return { pong: args.message ?? "ok", summary: "pong:" + (args.message ?? "ok") };
}
''',
      },
    );

    test('discovers runtime tools with parameter schemas and executes tool in sandbox', () async {
      final tools = await MiniAppMultiEntryHost.discoverRuntimeAssistantTools(
        package: assistantPkg,
      );
      expect(
        tools.map((t) => t.name),
        containsAll(<String>['calc_bmi', 'purge_cache', 'pingTool']),
      );
      final bmiTool = tools.firstWhere((t) => t.name == 'calc_bmi');
      expect(bmiTool.description, '计算身体质量指数 BMI');
      expect(bmiTool.parametersSchema['type'], 'object');

      final res = await runAssistantToolEntrypoint(
        package: assistantPkg,
        toolName: 'calc_bmi',
        arguments: const <String, Object?>{'weightKg': 70, 'heightM': 1.75},
      );
      expect(res.ok, isTrue, reason: res.error);
      expect(res.summary, 'BMI 为 22.9');
      expect((res.result as Map)['bmi'], 22.9);

      final pingRes = await runAssistantToolEntrypoint(
        package: assistantPkg,
        toolName: 'pingTool',
        arguments: const <String, Object?>{'message': 'hello'},
      );
      expect(pingRes.ok, isTrue, reason: pingRes.error);
      expect((pingRes.result as Map)['pong'], 'hello');
    });

    test('enforces approval gate on registerExecuteToolWithApproval tools', () async {
      final blocked = await runAssistantToolEntrypoint(
        package: assistantPkg,
        toolName: 'purge_cache',
        arguments: const <String, Object?>{'scope': 'images'},
        approved: false,
      );
      expect(blocked.ok, isFalse);
      expect(blocked.requiresApproval, isTrue);
      expect(blocked.approvalPrompt, contains('images'));

      final allowed = await runAssistantToolEntrypoint(
        package: assistantPkg,
        toolName: 'purge_cache',
        arguments: const <String, Object?>{'scope': 'images'},
        approved: true,
      );
      expect(allowed.ok, isTrue, reason: allowed.error);
      expect((allowed.result as Map)['purged'], 'images');
    });
  });

  group('Phase 3-C: remoteResource Update Checker & SSRF Guard', () {
    test('detects version upgrade, hash change, ETag change, and 304 up-to-date', () async {
      const v1Body = '{"version":"1.0.0","description":"init"}';
      const v2Body = '{"version":"1.2.0","changelog":"支持桌面小组件实时刷新"}';
      final v1Hash = _sha256Hex(v1Body);

      final pkg = _makeScriptingPkg(
        version: '1.0.0',
        files: <String, String>{
          'script.json': jsonEncode(<String, dynamic>{
            'name': '远程更新测试',
            'version': '1.0.0',
            'remoteResource': <String, dynamic>{
              'url': 'https://updates.example.com/apps/demo/script.json',
              'autoUpdateInterval': 1800,
              'version': '1.0.0',
              'hash': v1Hash,
              'etag': '"v1-etag"',
            },
          }),
          'index.tsx': 'export default function App() { return <Text>v1</Text>; }',
        },
      );

      // 1. Remote returns newer version + new hash + new ETag
      final upgradeRes = await checkRemoteResourceUpdate(
        package: pkg,
        fetcher: (uri, headers, timeout) async {
          expect(headers['If-None-Match'], 'v1-etag');
          return MiniAppRemoteResourceResponse(
            status: 200,
            url: uri.toString(),
            headers: const <String, String>{'ETag': '"v2-etag"'},
            bodyBytes: Uint8List.fromList(utf8.encode(v2Body)),
          );
        },
      );
      expect(upgradeRes.ok, isTrue, reason: upgradeRes.error);
      expect(upgradeRes.hasUpdate, isTrue);
      expect(upgradeRes.localVersion, '1.0.0');
      expect(upgradeRes.remoteVersion, '1.2.0');
      expect(upgradeRes.autoUpdateInterval, 1800);
      expect(upgradeRes.changeSummary, contains('1.0.0 → 1.2.0'));
      expect(upgradeRes.changeSummary, contains('支持桌面小组件实时刷新'));

      // 2. Remote returns 304 Not Modified
      final notModified = await checkRemoteResourceUpdate(
        package: pkg,
        fetcher: (uri, headers, timeout) async => MiniAppRemoteResourceResponse(
          status: 304,
          url: uri.toString(),
          headers: const <String, String>{'ETag': '"v1-etag"'},
          bodyBytes: Uint8List(0),
        ),
      );
      expect(notModified.ok, isTrue);
      expect(notModified.hasUpdate, isFalse);
      expect(notModified.statusCode, 304);

      // 3. Remote returns identical content/version/ETag -> no update
      final sameRes = await checkRemoteResourceUpdate(
        package: pkg,
        fetcher: (uri, headers, timeout) async => MiniAppRemoteResourceResponse(
          status: 200,
          url: uri.toString(),
          headers: const <String, String>{'ETag': 'W/"v1-etag"'},
          bodyBytes: Uint8List.fromList(utf8.encode(v1Body)),
        ),
      );
      expect(sameRes.ok, isTrue);
      expect(sameRes.hasUpdate, isFalse);
      expect(sameRes.remoteHash, v1Hash);
    });

    test('strictly blocks non-HTTPS and loopback/private/link-local SSRF URLs before fetching', () async {
      final blockedUrls = <String>[
        'http://updates.example.com/script.json',
        'file:///etc/passwd',
        'https://localhost/script.json',
        'https://api.localhost/script.json',
        'https://127.0.0.1/script.json',
        'https://127.1.2.3:8443/script.json',
        'https://2130706433/script.json',
        'https://0x7f000001/script.json',
        'https://[::1]/script.json',
        'https://[::ffff:127.0.0.1]/script.json',
        'https://[::ffff:10.0.0.1]/script.json',
        'https://10.0.0.5/script.json',
        'https://172.16.12.3/script.json',
        'https://192.168.1.10/script.json',
        'https://100.64.0.1/script.json',
        'https://169.254.169.254/latest/meta-data/',
        'https://[fe80::1]/script.json',
        'https://[fc00::1]/script.json',
        'https://metadata.google.internal/computeMetadata/v1/',
        'https://nas.local/script.json',
        'https://service.internal/script.json',
        'https://user:pass@updates.example.com/script.json',
      ];

      for (final badUrl in blockedUrls) {
        var fetcherCalled = false;
        final pkg = _makeScriptingPkg(
          files: <String, String>{
            'script.json': jsonEncode(<String, dynamic>{
              'name': 'SSRF Test',
              'version': '1.0.0',
              'remoteResource': <String, dynamic>{'url': badUrl},
            }),
            'index.tsx': 'export default function App() { return <Text>x</Text>; }',
          },
        );
        final res = await checkRemoteResourceUpdate(
          package: pkg,
          fetcher: (uri, headers, timeout) async {
            fetcherCalled = true;
            return MiniAppRemoteResourceResponse(
              status: 200,
              url: uri.toString(),
              bodyBytes: Uint8List(0),
            );
          },
        );
        expect(fetcherCalled, isFalse, reason: 'Fetcher must never run for blocked URL: $badUrl');
        expect(res.ok, isFalse, reason: 'Expected rejection for: $badUrl');
        expect(res.ssrfBlocked, isTrue, reason: 'Expected ssrfBlocked=true for: $badUrl');
      }
    });

    test('blocks post-redirect SSRF target even when initial URL is public HTTPS', () async {
      final pkg = _makeScriptingPkg(
        files: <String, String>{
          'script.json': jsonEncode(<String, dynamic>{
            'name': 'Redirect SSRF Test',
            'version': '1.0.0',
            'remoteResource': <String, dynamic>{
              'url': 'https://updates.example.com/latest.json',
            },
          }),
          'index.tsx': 'export default function App() { return <Text>x</Text>; }',
        },
      );

      final res = await checkRemoteResourceUpdate(
        package: pkg,
        fetcher: (uri, headers, timeout) async => MiniAppRemoteResourceResponse(
          status: 200,
          url: 'https://192.168.1.1/internal.json',
          bodyBytes: Uint8List.fromList(utf8.encode('{"version":"9.9.9"}')),
        ),
      );
      expect(res.ok, isFalse);
      expect(res.ssrfBlocked, isTrue);
    });
  });
}
