import 'dart:async';
import 'dart:convert';

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/state/app_state.dart';
import 'package:gbridge_client/gbridge_client.dart';
import 'package:grassbag/theme/grassbag_glass.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui/common/grassbag_sheets.dart';
import 'package:grassbag/ui/features/mini_apps_page.dart';
import 'package:grassbag/ui_adapter/mini_app_edit_scope.dart';
import 'package:grassbag/ui_adapter/ui_adapter.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _PausedHandoffController extends GrassBagController {
  final catalogStarted = Completer<void>();
  final catalogResult = Completer<bool>();

  @override
  Future<bool> syncMiniAppCatalogNow({AgentKernelClient? clientOverride}) {
    catalogStarted.complete();
    return catalogResult.future;
  }
}

void main() {
  setUp(() {
    GrassBagController.disableAutoAppUpdateCheck = true;
    SharedPreferences.setMockInitialValues({});
    GbMiniAppRegistry.instance.resetForTest();
    GbMiniAppSkillRegistry.instance.resetForTest();
  });

  group('GbMiniAppTestRunner (3-Stage Headless Verification)', () {
    test('passes full suite on starter template and built-in showcase with UI outline and skills', () async {
      final starter = createBlankScriptingTemplate();
      final report = await GbMiniAppTestRunner.runFullSuite(starter);

      expect(report.passed, isTrue, reason: report.toAiFeedbackMarkdown());
      expect(report.score, greaterThanOrEqualTo(90));
      expect(report.syntaxErrors, isEmpty);
      expect(report.runtimeErrors, isEmpty);
      expect(report.renderedNodeCount, greaterThan(5));
      expect(report.interactiveCount, greaterThan(0));
      expect(report.uiOutline, contains('NavigationStack'));
      expect(report.discoveredSkills.map((s) => s.id), containsAll(['add_counter', 'get_counter']));
    });

    test('catches broken relative imports, DOM APIs, missing skill exports, and custom runTests() failure', () async {
      final broken = GbMiniAppPackage(
        id: 'broken-test-app',
        name: 'Broken App',
        runtimeKind: GbMiniAppRuntimeKind.scripting,
        initialPage: 'home',
        pages: const {},
        entryFile: 'index.tsx',
        files: const {
          'index.tsx': '''
import { missingHelper } from "./utils/missing";
import { Text, Navigation } from "scripting";
function App() {
  const el = document.getElementById("root");
  return <Text>{String(el)}</Text>;
}
Navigation.present(<App />);
''',
        },
      );

      final report1 = await GbMiniAppTestRunner.runFullSuite(broken);
      expect(report1.passed, isFalse);
      expect(report1.syntaxErrors.join('\n'), contains('无法解析相对模块'));
      expect(report1.syntaxErrors.join('\n'), contains('document.getElementById'));
      expect(report1.toAiFeedbackMarkdown(), contains('未通过'));

      // Now test missing skill handler + custom runTests() failure
      final badSkillAndTest = GbMiniAppPackage(
        id: 'bad-skill-app',
        name: 'Bad Skill App',
        runtimeKind: GbMiniAppRuntimeKind.scripting,
        initialPage: 'home',
        pages: const {},
        entryFile: 'index.tsx',
        files: const {
          'script.json': '''
{
  "name": "Bad Skill App",
  "skills": [
    { "id": "ghost_skill", "name": "Ghost", "entry": "skills.ts", "handler": "nonExistentFn" }
  ]
}
''',
          'skills.ts': 'export const helper = 1;\n',
          'index.tsx': '''
import { VStack, Text, Button, Navigation } from "scripting";
export async function runTests() {
  return { ok: false, error: "assertion failed: expected 2 got 1" };
}
Navigation.present(<VStack><Text>Hello</Text><Button title="Go" action={() => {}} /></VStack>);
''',
        },
      );

      final report2 = await GbMiniAppTestRunner.runFullSuite(badSkillAndTest);
      expect(report2.passed, isFalse);
      expect(report2.runtimeErrors.join('\n'), contains('nonExistentFn'));
      expect(report2.runtimeErrors.join('\n'), contains('assertion failed'));
    });

    Future<GbMiniAppTestReport> checkSmoke(String suite) {
      final app = GbMiniAppPackage(
        id: 'smoke-contract',
        name: 'Smoke contract',
        runtimeKind: GbMiniAppRuntimeKind.scripting,
        initialPage: 'home',
        pages: const {},
        entryFile: 'index.tsx',
        files: {
          'index.tsx': 'import { Text } from "scripting"; export default function App() { return <Text>OK</Text> }',
          'tests/math.test.ts': '// export function runTests() is just a comment\n\n  $suite',
        },
      );
      return GbMiniAppTestRunner.runFullSuite(app);
    }

    test('explicit self-test results must reflect a boolean, not JS truthiness or error objects', () async {
      for (final value in [
        '"false"', '"true"', '0', '{ok: "false", error: "incorrect"}', '{error: "incorrect"}',
        '{ok: true, error: "incorrect"}', '{ok: null}', '[]'
      ]) {
        final r = await checkSmoke('export async function runTests() { return $value }');
        expect(r.passed, false, reason: value);
        final check = r.checks.singleWhere((c) => c.stage == 'custom_test');
        expect(check.isFail, true);
        expect(check.line, 3);
        expect(r.toAiFeedbackMarkdown(), contains('tests/math.test.ts:3:3'));
        expect(check.detail, contains('TEST_RESULT_FORMAT'));
        expect(check.detail, contains('true'));
        expect(check.detail, contains('false'));
      }
    });

    test('assertions, async rejection and thrown errors fail; void assertion suites remain compatible', () async {
      for (final body in [
        'return false;',
        'return Promise.resolve(false);',
        'return {ok: false, error:"wrong result"};',
        'throw new Error("wrong result");',
        'console.assert(false, "private log");',
        'console.error("private log"); console.clear(); return true;',
      ]) {
        final r = await checkSmoke('export async function __test__() { $body }');
        expect(r.passed, false, reason: body);
        final check = r.checks.singleWhere((c) => c.stage == 'custom_test');
        expect(check.isFail, true);
        expect(check.line, 3);
        if (body.contains('console.')) {
          expect(check.detail, contains('TEST_CONSOLE_ERROR'));
          expect(r.toAiFeedbackMarkdown(), isNot(contains('private log')));
        }
      }
      final legacy = await checkSmoke('export function runTests() { console.assert(1 + 1 === 2); }');
      expect(legacy.passed, true);
      expect(legacy.checks.singleWhere((c) => c.stage == 'custom_test').isWarn, true);
      expect(legacy.toAiFeedbackMarkdown(), contains('未返回'));
      for (final suite in [
        'export const runTests = () => true;',
        'export async function runTests() { return {ok:true, summary:"2/2"} }',
        'function verify(){ return true; } export {verify as __test__};',
      ]) {
        final r = await checkSmoke(suite);
        expect(r.passed, true, reason: r.toAiFeedbackMarkdown());
        final check = r.checks.singleWhere((c) => c.stage == 'custom_test');
        expect(check.isPass, true);
        expect(check.line, 3);
      }
    });

    test('executes passing custom runTests() suite cleanly', () async {
      final good = GbMiniAppPackage(
        id: 'custom-test-pass',
        name: 'Custom Test Pass',
        runtimeKind: GbMiniAppRuntimeKind.scripting,
        initialPage: 'home',
        pages: const {},
        entryFile: 'index.tsx',
        files: const {
          'index.tsx': '''
import { VStack, Text, Button, Navigation } from "scripting";
export async function runTests() {
  const sum = 20 + 22;
  if (sum !== 42) return { ok: false, error: "math broken" };
  return { ok: true, summary: "3 项业务逻辑断言全部通过" };
}
Navigation.present(<VStack><Text>Ready</Text><Button title="Tap" action={() => {}} /></VStack>);
''',
        },
      );
      final report = await GbMiniAppTestRunner.runFullSuite(good);
      expect(report.passed, isTrue, reason: report.toAiFeedbackMarkdown());
      expect(report.checks.any((c) => c.stage == 'custom_test' && c.isPass), isTrue);
    });
  });

  group('GbMiniAppSkillRegistry & Embedded GrassBag.ai / GrassBag.skills SDK', () {
    test('executes Scripting Mini-App Skill with persisted Storage, toggles enable/disable, and supports cross-app invoke', () async {
      final ledger = GbMiniAppPackage(
        id: 'expense-ledger',
        name: '智能记账本',
        runtimeKind: GbMiniAppRuntimeKind.scripting,
        initialPage: 'home',
        pages: const {},
        entryFile: 'index.tsx',
        files: {
          'script.json': jsonEncode({
            'name': '智能记账本',
            'skills': [
              {
                'id': 'add_expense',
                'name': '记一笔账',
                'description': '添加一条支出记录并保存',
                'entry': 'skills.ts',
                'handler': 'addExpense',
                'mode': 'headless',
                'parameters': {
                  'amount': {'type': 'number', 'required': true, 'description': '金额'},
                  'category': {'type': 'string', 'required': true, 'description': '分类'},
                },
              },
              {
                'id': 'get_total',
                'name': '查询总支出',
                'description': '统计当前记账本总支出',
                'entry': 'skills.ts',
                'handler': 'getTotal',
                'mode': 'headless',
              },
            ],
          }),
          'skills.ts': '''
import { Storage } from "scripting";
export async function addExpense(args: { amount: number; category: string }) {
  const prev = Storage.get("items");
  const list = Array.isArray(prev) ? prev : [];
  const next = [{ amount: Number(args.amount), category: String(args.category) }, ...list];
  Storage.set("items", next);
  return { ok: true, count: next.length, summary: `已记账 \${args.category} ¥\${args.amount}` };
}
export async function getTotal() {
  const prev = Storage.get("items");
  const list = Array.isArray(prev) ? prev : [];
  let sum = 0;
  for (const item of list) sum += Number(item.amount || 0);
  return { ok: true, total: sum, count: list.length, summary: `累计支出 ¥\${sum}（共 \${list.length} 笔）` };
}
''',
          'index.tsx': 'import { Text, Navigation } from "scripting"; Navigation.present(<Text>记账本</Text>);',
        },
      );

      await GbMiniAppRegistry.instance.upsertCustomApp(ledger);
      await GbMiniAppSkillRegistry.instance.ensureLoaded();

      final skills = GbMiniAppSkillRegistry.instance.skillsForApp('expense-ledger');
      expect(skills.length, 2);

      // 1. Call add_expense twice -> verify real persisted Storage carries across headless invocations!
      final r1 = await GbMiniAppSkillRegistry.instance.invokeSkill(
        appId: 'expense-ledger',
        skillId: 'add_expense',
        args: const {'amount': 38.5, 'category': '餐饮'},
      );
      expect(r1.ok, isTrue, reason: r1.error);
      expect(r1.summary, contains('餐饮'));

      final r2 = await GbMiniAppSkillRegistry.instance.invokeSkill(
        appId: 'expense-ledger',
        skillId: 'add_expense',
        args: const {'amount': 11.5, 'category': '交通'},
      );
      expect(r2.ok, isTrue);

      final rTotal = await GbMiniAppSkillRegistry.instance.invokeSkill(
        appId: 'expense-ledger',
        skillId: 'get_total',
      );
      expect(rTotal.ok, isTrue);
      expect((rTotal.data as Map)['total'], 50.0);
      expect((rTotal.data as Map)['count'], 2);
      expect(GbMiniAppSkillRegistry.instance.auditLog.length, 3);

      // 2. Disable skill -> invocation must be cleanly rejected
      await GbMiniAppSkillRegistry.instance.setSkillEnabled('expense-ledger', 'add_expense', false);
      final blocked = await GbMiniAppSkillRegistry.instance.invokeSkill(
        appId: 'expense-ledger',
        skillId: 'add_expense',
        args: const {'amount': 10, 'category': '测试'},
      );
      expect(blocked.ok, isFalse);
      expect(blocked.error, contains('停用'));

      // 3. Re-enable & verify cross-app GrassBag.skills.invoke from another Mini-App!
      await GbMiniAppSkillRegistry.instance.setSkillEnabled('expense-ledger', 'add_expense', true);
      final callerApp = GbMiniAppPackage(
        id: 'caller-app',
        name: 'Caller',
        runtimeKind: GbMiniAppRuntimeKind.scripting,
        initialPage: 'home',
        pages: const {},
        entryFile: 'index.tsx',
        files: const {
          'index.tsx': '''
import { GrassBag } from "scripting";
export async function checkLedger() {
  return await GrassBag.skills.invoke("expense-ledger", "get_total", {});
}
''',
        },
      );
      await GbMiniAppPermissionManager.instance.setGrant('caller-app', GbMiniAppPermission.ai, GbPermissionGrant.granted);
      final bridge = MiniAppHostBridge(package: callerApp, persistKv: false);
      final engine = ScriptingEngine(
        files: callerApp.files,
        entryFile: 'index.tsx',
        hostBindingsBuilder: bridge.buildBindings,
      );
      try {
        await bridge.hydrate();
        final cross = await engine.callExport('checkLedger') as Map;
        expect(cross['ok'], isTrue);
        expect((cross['data'] as Map)['total'], 50.0);
      } finally {
        engine.dispose();
        bridge.dispose();
      }
    });

    test('GrassBag.ai.ask, askJson, stream, summarize, and Assistant.requestStructuredData work seamlessly', () async {
      final aiApp = GbMiniAppPackage(
        id: 'embedded-ai-app',
        name: 'Embedded AI App',
        runtimeKind: GbMiniAppRuntimeKind.scripting,
        initialPage: 'home',
        pages: const {},
        entryFile: 'index.tsx',
        files: const {
          'index.tsx': '''
import { GrassBag, Assistant } from "scripting";
export async function runAiSuite() {
  const plain = await GrassBag.ai.ask("hello");
  const jsonObj = await GrassBag.ai.askJson("parse lunch 45");
  const chunks: string[] = [];
  const streamed = await GrassBag.ai.stream("write poem", (delta: string) => {
    chunks.push(delta);
  });
  const structured = await Assistant.requestStructuredData("extract");
  return { plain, jsonObj, chunks, streamed, structured };
}
''',
        },
      );
      await GbMiniAppPermissionManager.instance.setGrant(
        'embedded-ai-app',
        GbMiniAppPermission.ai,
        GbPermissionGrant.granted,
      );

      final bridge = MiniAppHostBridge(
        package: aiApp,
        persistKv: false,
        aiResponder: (
          prompt, {
          system,
          presetId,
          providerId,
          modelId,
          onChunk,
        }) async {
          if (prompt.contains('parse lunch')) {
            return '```json\n{"amount": 45, "category": "餐饮"}\n```';
          }
          if (prompt.contains('extract')) {
            return '{"ok": true, "tag": "assistant"}';
          }
          if (onChunk != null) {
            onChunk('春风', '春风');
            onChunk('十里', '春风十里');
            return '春风十里';
          }
          return 'AI回复:$prompt';
        },
      );
      final engine = ScriptingEngine(
        files: aiApp.files,
        entryFile: 'index.tsx',
        hostBindingsBuilder: bridge.buildBindings,
      );
      try {
        await bridge.hydrate();
        final res = await engine.callExport('runAiSuite') as Map;
        expect(res['plain'], 'AI回复:hello');
        expect((res['jsonObj'] as Map)['amount'], 45);
        expect((res['jsonObj'] as Map)['category'], '餐饮');
        expect(res['chunks'], ['春风', '十里']);
        expect(res['streamed'], '春风十里');
        expect((res['structured'] as Map)['tag'], 'assistant');
      } finally {
        engine.dispose();
        bridge.dispose();
      }
    });

    test('handleDshMiniAppRpc executes full DSH AI build -> test -> list -> inspect -> call_skill loop', () async {
      final buildRes = await GbMiniAppTestRunner.handleDshMiniAppRpc(
        op: 'build',
        approveBuild: (proposal) async => proposal.report.passed,
        payload: {
          'appId': 'dsh-built-countdown',
          'name': 'AI 倒数日',
          'description': '由主对话 AI 直接创建并自测的倒数日小程序',
          'files': {
            'script.json': jsonEncode({
              'name': 'AI 倒数日',
              'skills': [
                {
                  'id': 'add_event',
                  'name': '添加倒数日',
                  'entry': 'skills.ts',
                  'handler': 'addEvent',
                  'mode': 'headless',
                  'parameters': {
                    'title': {'type': 'string', 'required': true, 'description': '事件名'},
                  },
                },
              ],
            }),
            'skills.ts': '''
import { Storage } from "scripting";
export async function addEvent(args: { title?: string }) {
  const prev = Storage.get("events");
  const list = Array.isArray(prev) ? prev : [];
  const next = [{ title: String(args.title || "未命名") }, ...list];
  Storage.set("events", next);
  return { ok: true, count: next.length, summary: `已添加倒数日「\${args.title}」` };
}
''',
            'index.tsx': '''
import { Navigation, NavigationStack, VStack, Text, Button } from "scripting";
Navigation.present(
  <NavigationStack>
    <VStack navigationTitle="AI 倒数日">
      <Text>重要日程</Text>
      <Button title="新增" action={() => {}} />
    </VStack>
  </NavigationStack>
);
''',
          },
        },
      );
      expect(buildRes['ok'], isTrue, reason: buildRes.toString());
      expect(buildRes['saved'], isTrue);
      expect((buildRes['skills'] as List).length, 1);
      final blocked = await GbMiniAppTestRunner.handleDshMiniAppRpc(
          op: 'call_skill',
          payload: const {'appId': 'dsh-built-countdown', 'skillId': 'add_event'});
      expect(blocked['ok'], false, reason: 'AI 不得自行启用技能');
      await GbMiniAppSkillRegistry.instance
          .setSkillEnabled('dsh-built-countdown', 'add_event', true);

      final listRes = await GbMiniAppTestRunner.handleDshMiniAppRpc(op: 'list', payload: const {});
      expect(listRes['ok'], isTrue);
      expect(
        (listRes['skills'] as List).any((s) => (s as Map)['appId'] == 'dsh-built-countdown'),
        isTrue,
      );

      final callRes = await GbMiniAppTestRunner.handleDshMiniAppRpc(
        op: 'call_skill',
        payload: const {
          'appId': 'dsh-built-countdown',
          'skillId': 'add_event',
          'args': {'title': '发工资'},
        },
      );
      expect(callRes['ok'], isTrue);
      expect(callRes['summary'], contains('发工资'));

      final inspectRes = await GbMiniAppTestRunner.handleDshMiniAppRpc(
        op: 'inspect',
        payload: const {'appId': 'dsh-built-countdown'},
      );
      expect(inspectRes['ok'], isTrue);
      expect((inspectRes['files'] as Map).containsKey('skills.ts'), isTrue);
    });
  });

  group('Mobile Studio IDE & MiniApps Center Unified DSH AI Workflow UI', () {
    Future<void> openStudio(WidgetTester tester, GbMiniAppPackage pkg) async {
      tester.view.devicePixelRatio = 1.0;
      tester.view.physicalSize = const Size(390, 844);
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            appProvider.overrideWith((ref) {
              final c = GrassBagController();
              c.setGlassTier(GrassBagGlassTier.solid);
              return c;
            }),
          ],
          child: GrassBagUiAdapterScope(
            backend: FlutterImpellerUiBackend.instance,
            child: MaterialApp(
              theme: GrassBagTokens.resolve(GrassBagAccent.teal, Brightness.dark).toMaterialTheme(),
              builder: (_, child) => GrassBagGlobalToastHost(child: child ?? const SizedBox.shrink()),
              home: MiniAppEditorPage(initialPackage: pkg),
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));
      expect(tester.takeException(), isNull);
    }

    for (final failure in [false, true]) {
      testWidgets('Studio surfaces a smoke test ${failure ? "failure" : "warning"} and opens its real export', (tester) async {
        final base = createBlankScriptingTemplate();
        final source = '// runTests: example\n\n  export function runTests() { ${failure ? 'return "false";' : ''} }';
        await openStudio(tester, base.copyWith(files: {...base.files, 'tests/status.test.ts': source}));
        await tester.tap(find.text('自测').first);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 200));
        await tester.tap(find.text('立即运行全套自测'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        expect(find.textContaining('全部测试通过'), findsNothing);
        expect(find.textContaining(failure ? '发现 1 项错误' : '自测有 1 项警告'), findsWidgets);
        final detail = find.textContaining(failure ? 'TEST_RESULT_FORMAT' : '未返回结果').first;
        await tester.ensureVisible(detail);
        await tester.pumpAndSettle(const Duration(milliseconds: 120));
        await tester.tap(detail);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 500));
        final editor = tester.widgetList<EditableText>(find.byType(EditableText))
            .singleWhere((field) => field.controller.text == source);
        expect(editor.controller.selection.baseOffset, source.indexOf('export'));
        expect(tester.takeException(), isNull);
      });
    }

    testWidgets('Mobile Studio IDE (390x844) renders unified Liquid Glass Preview, Auto-Test dashboard, and Skill manager with zero separate AI chat', (tester) async {
      await openStudio(tester, createBlankScriptingTemplate());

      // Uses GrassBagSegmentedControl with 4 crisp tabs (no separate AI chat tab!)
      expect(find.byType(GrassBagSegmentedControl), findsOneWidget);
      expect(find.byType(PopupMenuButton<String>), findsNothing);

      // Switch to 预览 tab -> clean Main-Chat handoff strip is visible (no custom chat TextField!)
      await tester.tap(find.text('预览').first);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));
      expect(tester.takeException(), isNull);
      expect(find.text('主对话调优'), findsOneWidget);
      expect(find.text('技能(2)'), findsOneWidget);

      // Tap 技能(2) -> opens unified Liquid Glass Skills Manager Sheet using GrassBagGlassSwitch
      await tester.tap(find.text('技能(2)'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(tester.takeException(), isNull);
      expect(find.text('小程序 AI 技能 (Skills)'), findsOneWidget);
      expect(find.text('增减计数 (add_counter)'), findsOneWidget);
      expect(find.byType(CupertinoSwitch), findsNothing);
      expect(find.byType(GrassBagGlassSwitch), findsWidgets);

      // Dismiss sheet
      await tester.tapAt(const Offset(10, 40));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));

      // Switch to 自测 tab -> Auto-Test dashboard runs and passes
      await tester.tap(find.text('自测').first);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
      expect(find.text('立即运行全套自测'), findsOneWidget);
      await tester.tap(find.text('立即运行全套自测'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(tester.takeException(), isNull);
      expect(find.textContaining('全部测试通过'), findsOneWidget);
    });

    testWidgets('MiniAppsCenterPage displays AI 技能中心 and DSH Main Chat builder sheet cleanly on mobile', (tester) async {
      tester.view.devicePixelRatio = 1.0;
      tester.view.physicalSize = const Size(390, 844);
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            appProvider.overrideWith((ref) {
              final c = GrassBagController();
              c.setGlassTier(GrassBagGlassTier.solid);
              return c;
            }),
          ],
          child: GrassBagUiAdapterScope(
            backend: FlutterImpellerUiBackend.instance,
            child: MaterialApp(
              theme: GrassBagTokens.resolve(GrassBagAccent.teal, Brightness.dark).toMaterialTheme(),
              builder: (_, child) => GrassBagGlobalToastHost(child: child ?? const SizedBox.shrink()),
              home: const MiniAppsCenterPage(),
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(tester.takeException(), isNull);

      expect(find.text('AI 创建'), findsOneWidget);
      expect(find.text('导入'), findsOneWidget);
      expect(find.text('AI 技能中心'), findsNothing);
      await tester.tap(find.text('开发工具'));
      await tester.pumpAndSettle();
      expect(find.text('新建 Scripting TSX'), findsOneWidget);
      expect(find.text('新建声明式 JSON'), findsOneWidget);
      expect(find.text('内置 AI Skill'), findsOneWidget);
      expect(find.textContaining('AI 技能中心'), findsOneWidget);

      // Open AI 技能中心 sheet and verify GrassBagGlassSwitch (zero raw CupertinoSwitch!)
      await tester.tap(find.textContaining('AI 技能中心').first);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(tester.takeException(), isNull);
      expect(find.text('小程序 AI 技能'), findsOneWidget);
      expect(find.textContaining('获取周冲刺评分汇总'), findsOneWidget);
      expect(find.byType(CupertinoSwitch), findsNothing);
      expect(find.byType(GrassBagGlassSwitch), findsWidgets);
    });

    test('RC3 official Chat handoff rejects before changing the draft or registry', () async {
      final ctrl = GrassBagController();
      addTearDown(ctrl.dispose);
      const chat = PresetOption(
        id: 'chat', name: 'not used for matching', desc: '',
        bundleName: '@deepseek-ai/dsh-web-app',
      );
      ctrl.state = ctrl.state.copyWith(
        activeHostId: 'rc3-official-chat-fixture',
        activePresetId: 'chat', presets: [chat],
        activeSessionId: 'synthetic-chat',
        connectionPhase: ConnectionPhase.connected,
        liveCapabilities: Capabilities.fromJson({
          'bootId': 'synthetic-host', 'dshVersion': '0.3.0-rc.3',
        }),
      );
      final project = createBlankScriptingTemplate();
      final oldSignal = ctrl.state.draftHydratedSignal;
      final accepted = await ctrl.handOffMiniAppToMainChat(
        prompt: '修改自有小程序', package: project, autoSend: false,
      );
      expect(accepted, isFalse);
      expect(ctrl.state.activePresetId, 'chat');
      expect(ctrl.state.activeSessionId, 'synthetic-chat');
      expect(ctrl.state.draftHydratedSignal, oldSignal);
      expect(ctrl.getComposerDraftForActiveHost(), isEmpty);
      expect(GbMiniAppRegistry.instance.findById(project.id), isNull);
    });

    for (final boundary in ['role', 'session', 'boot']) {
      test('RC3 handoff rechecks $boundary after awaiting catalog', () async {
        final ctrl = _PausedHandoffController();
        addTearDown(ctrl.dispose);
        const standard = PresetOption(id: 'standard', name: 'Standard', desc: '');
        const chat = PresetOption(
          id: 'chat', name: 'not used for matching', desc: '',
          bundleName: '@deepseek-ai/dsh-web-app',
        );
        Capabilities caps(String boot) => Capabilities.fromJson({
          'bootId': boot, 'dshVersion': '0.3.0-rc.3',
        });
        ctrl.state = ctrl.state.copyWith(
          activeHostId: 'rc3-handoff-$boundary',
          activeSessionId: 'ordinary',
          activePresetId: 'standard',
          presets: [standard, chat],
          connectionPhase: ConnectionPhase.connected,
          liveCapabilities: caps('old-boot'),
        );
        final project = createBlankScriptingTemplate();
        await GbMiniAppRegistry.instance.upsertCustomApp(project);
        final result = ctrl.handOffMiniAppToMainChat(
          prompt: '修改自有小程序', package: project, autoSend: false,
        );
        await ctrl.catalogStarted.future.timeout(const Duration(seconds: 2));
        switch (boundary) {
          case 'role':
            ctrl.state = ctrl.state.copyWith(activePresetId: 'chat');
          case 'session':
            ctrl.state = ctrl.state.copyWith(activeSessionId: 'different');
          case 'boot':
            ctrl.state = ctrl.state.copyWith(liveCapabilities: caps('new-boot'));
        }
        final signal = ctrl.state.draftHydratedSignal;
        ctrl.catalogResult.complete(true);
        expect(await result, isFalse);
        expect(ctrl.state.draftHydratedSignal, signal);
        expect(ctrl.getComposerDraftForActiveHost(), isEmpty);
      });
    }

    test('RC3 custom role named Chat still permits manual Studio handoff', () async {
      final ctrl = GrassBagController();
      addTearDown(ctrl.dispose);
      ctrl.state = ctrl.state.copyWith(
        activeHostId: 'rc3-custom-chat-fixture',
        activePresetId: 'chat', presets: const [
          PresetOption(id:'chat', name:'Chat', desc:'', source:'local'),
        ],
        connectionPhase: ConnectionPhase.connected,
        liveCapabilities: Capabilities.fromJson({
          'bootId': 'synthetic-host', 'dshVersion': '0.3.0-rc.3',
        }),
      );
      final accepted = await ctrl.handOffMiniAppToMainChat(
        prompt: '修改自有小程序', autoSend: false,
      );
      expect(accepted, isTrue);
      expect(ctrl.getComposerDraftForActiveHost(), '修改自有小程序');
    });

    test('handOffMiniAppToMainChat persists package and prefills Main Chat composer with tool-first prompt', () async {
      final ctrl = GrassBagController();
      addTearDown(ctrl.dispose);

      final starter = createBlankScriptingTemplate();
      final prompt = GbMiniAppAiSkill.buildMainChatPrompt(
        userInstruction: '增加一个深浅色切换按钮',
        package: starter,
        activeFile: 'index.tsx',
      );
      expect(prompt, contains('miniapp_inspect'));
      expect(prompt, contains('miniapp_build'));
      expect(prompt, contains(starter.id));

      final prevSig = ctrl.state.draftHydratedSignal;
      await ctrl.handOffMiniAppToMainChat(
        prompt: prompt,
        package: starter,
        autoSend: false,
      );
      expect(GbMiniAppRegistry.instance.findById(starter.id), isNotNull);
      expect(ctrl.state.draftHydratedSignal, greaterThan(prevSig));
      expect(ctrl.getComposerDraftForActiveHost(), contains(starter.id));
    });

    test('GbMiniAppAiSkill v5.0 syncs core protocol directives and enhanced buildMainChatPrompt parameters', () {
      expect(GbMiniAppAiSkill.skillVersion, '5.0.0');
      const md = GbMiniAppAiSkill.skillMarkdown;
      for (final token in [
        'version: 5.0.0',
        'protocol: 3',
        'miniapp_scaffold',
        'miniapp_validate',
        'miniapp_preview_push',
        'miniapp_package',
        'liquidGlass',
        'ThemeProvider',
        'ErrorBoundary',
        'references/design-system.md',
        'references/components-api.md',
        'references/anti-patterns.md',
        'references/showcase-templates.md',
      ]) {
        expect(md, contains(token), reason: 'skillMarkdown missing $token');
      }

      // Legacy signature remains 100% compatible.
      final legacyPrompt = GbMiniAppAiSkill.buildMainChatPrompt(
        userInstruction: '做一个喝水打卡器',
        isNewApp: true,
        includeAiSkill: true,
      );
      expect(legacyPrompt, contains('miniapp_validate'));
      expect(legacyPrompt, contains('miniapp_preview_push'));
      expect(legacyPrompt, contains('skills.ts'));
      expect(legacyPrompt, isNot(contains('DSH')));

      // New optional style & capability parameters render cleanly without tripping checkOnly.
      final richPrompt = GbMiniAppAiSkill.buildMainChatPrompt(
        userInstruction: '做一个专注看板',
        isNewApp: true,
        themePreset: 'editorial',
        accentColor: '#B85D3B',
        appFormFactor: 'liquid-glass-dashboard',
        customStyleNote: '使用等宽数字展示专注分钟数',
        exposeAiSkill: true,
        enableInAppAi: true,
        kernelShortName: 'GrassBag-Core',
      );
      expect(richPrompt, contains('editorial'));
      expect(richPrompt, contains('#B85D3B'));
      expect(richPrompt, contains('liquid-glass-dashboard'));
      expect(richPrompt, contains('使用等宽数字展示专注分钟数'));
      expect(richPrompt, contains('GrassBag.ai'));
      expect(richPrompt, contains('ErrorBoundary'));
      expect(richPrompt, contains('skills.ts'));
      expect(richPrompt, contains('GrassBag-Core'));
      expect(richPrompt, isNot(contains('DSH')));
      expect(
        MiniAppEditScope(
          request: richPrompt,
          full: true,
          readOnly: false,
          current: () => true,
        ).checkOnly,
        isFalse,
      );
    });
  });
}
