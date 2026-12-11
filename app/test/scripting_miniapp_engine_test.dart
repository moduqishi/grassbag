import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:grassbag/data/grassbag_storage.dart';
import 'package:grassbag/state/app_state.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui/common/grassbag_sheets.dart';
import 'package:grassbag/ui/features/mini_apps_page.dart';
import 'package:grassbag/ui_adapter/ui_adapter.dart';

Widget _wrapApp(Widget child) {
  return ProviderScope(
    overrides: [
      appProvider.overrideWith((ref) {
        final ctrl = GrassBagController();
        ctrl.setGlassTier(GrassBagGlassTier.frosted);
        return ctrl;
      }),
    ],
    child: GrassBagUiAdapterScope(
      backend: FlutterImpellerUiBackend.instance,
      child: MaterialApp(
        theme: GrassBagTokens.resolve(GrassBagAccent.teal, Brightness.dark).toMaterialTheme(),
        builder: (_, c) => GrassBagGlobalToastHost(child: c ?? const SizedBox.shrink()),
        home: child,
      ),
    ),
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    GrassBagController.disableAutoAppUpdateCheck = true;
    SharedPreferences.setMockInitialValues({});
    GrassBagStorage.instance.resetCacheForTest();
    GbMiniAppRegistry.instance.resetForTest();
    GbMiniAppPermissionManager.instance.resetForTest();
  });

  group('Scripting TSX/TS/JS Parser & Reactive Hooks Engine', () {
    test('parses TypeScript generics, interfaces, enums, destructuring, optional chaining, and JSX', () {
      const source = '''
import { Navigation, VStack, Text, Button, useState, useMemo } from "scripting";

interface TodoItem {
  id: number;
  title: string;
  done?: boolean;
}

type Status = "open" | "done";

enum Priority { Low = 1, High = 2 }

function TodoApp({ prefix = "任务" }: { prefix?: string }) {
  const [items, setItems] = useState<TodoItem[]>([{ id: 1, title: "写测试", done: false }]);
  const firstTitle = items[0]?.title ?? "空";
  const count = useMemo<number>(() => items.length, [items]);
  const clone = { ...items[0], done: true };
  return (
    <>
      <VStack spacing={8}>
        <Text bold>{`\${prefix}: \${firstTitle} (\${count}) - \${clone.done ? Priority.High : Priority.Low}`}</Text>
        <Button title="新增" disabled={false} action={() => setItems((prev: TodoItem[]) => [...prev, { id: 2, title: "上线" }])} />
      </VStack>
    </>
  );
}

Navigation.present(<TodoApp />);
''';
      final prog = ScriptingParser.parse(source);
      expect(prog.body, isNotEmpty);
    });

    test('all built-in Scripting TSX showcase apps and starter template parse with zero syntax errors', () {
      final scriptingBuiltIns = kBuiltInMiniApps.where((a) => a.isScripting).toList();
      expect(scriptingBuiltIns.length, greaterThanOrEqualTo(3));

      for (final pkg in [...scriptingBuiltIns, createBlankScriptingTemplate()]) {
        expect(pkg.files, isNotEmpty, reason: '${pkg.id} should contain source files');
        for (final entry in pkg.files.entries) {
          final lower = entry.key.toLowerCase();
          if (lower.endsWith('.tsx') ||
              lower.endsWith('.ts') ||
              lower.endsWith('.jsx') ||
              lower.endsWith('.js')) {
            expect(
              () => ScriptingParser.parse(entry.value),
              returnsNormally,
              reason: 'Built-in ${pkg.id}/${entry.key} failed to parse',
            );
          }
        }
      }
    });

    test('executes useState, useMemo, useRef, useEffect cleanup, useObservable, Context, and multi-file imports', () async {
      final logs = <String>[];
      const files = <String, String>{
        'config.json': '{"multiplier": 3}',
        'utils.ts': '''
import cfg from "./config.json";
export function scale(n: number): number {
  return n * cfg.multiplier;
}
''',
        'index.tsx': '''
import {
  Navigation,
  VStack,
  Text,
  Button,
  useState,
  useMemo,
  useRef,
  useEffect,
  useObservable,
  createContext,
  useContext,
} from "scripting";
import { scale } from "./utils";

const ThemeCtx = createContext("dark-glass");

function BadgeLabel() {
  const theme = useContext(ThemeCtx);
  return <Text>{theme}</Text>;
}

function CounterApp() {
  const [count, setCount] = useState<number>(() => 2);
  const obs = useObservable(10);
  const renders = useRef(0);
  renders.current = renders.current + 1;

  const scaled = useMemo(() => scale(count), [count]);

  useEffect(() => {
    console.log("mount:" + count);
    return () => {
      console.log("cleanup:" + count);
    };
  }, [count]);

  return (
    <ThemeCtx.Provider value="liquid-pro">
      <VStack>
        <BadgeLabel />
        <Text>{`count=\${count};scaled=\${scaled};obs=\${obs.value};renders=\${renders.current}`}</Text>
        <Button
          title="inc"
          action={() => {
            setCount((prev: number) => prev + 1);
            obs.setValue(obs.value + 5);
          }}
        />
      </VStack>
    </ThemeCtx.Provider>
  );
}

Navigation.present(<CounterApp />);
''',
      };

      final engine = ScriptingEngine(
        files: files,
        entryFile: 'index.tsx',
        hostBindingsBuilder: (eng) => {
          'Navigation': {
            'present': ScriptingHostFunction.async((args) async {
              if (args.isNotEmpty && args[0] is ScriptingVNode) {
                return eng.presentElement(args[0] as ScriptingVNode);
              }
              return null;
            }),
          },
        },
      );

      await engine.start();
      expect(engine.lastError, isNull);
      final tree1 = engine.renderResolvedTree();
      expect(tree1, isNotNull);
      // Allow scheduled microtask effects to flush
      await Future<void>.delayed(Duration.zero);

      final textNodes1 = _collectVNodeTexts(tree1!);
      expect(textNodes1, contains('liquid-pro'));
      expect(textNodes1, contains('count=2;scaled=6;obs=10;renders=1'));
      expect(engine.consoleEntries.map((e) => e.message), contains('mount:2'));

      // Find Button action and trigger click
      final btn = _findVNodeByTag(tree1, 'Button');
      expect(btn, isNotNull);
      await engine.invokeCallback(btn!.props['action']);
      final tree2 = engine.renderResolvedTree();
      await Future<void>.delayed(Duration.zero);

      final textNodes2 = _collectVNodeTexts(tree2!);
      expect(textNodes2, contains('count=3;scaled=9;obs=15;renders=2'));
      expect(engine.consoleEntries.map((e) => e.message), contains('cleanup:2'));
      expect(engine.consoleEntries.map((e) => e.message), contains('mount:3'));

      engine.dispose();
      logs.addAll(engine.consoleEntries.map((e) => e.message));
      expect(logs, contains('cleanup:3'));
    });

    test('supports Widget.present mode and guards against infinite loops', () async {
      final widgetEngine = ScriptingEngine(
        files: const {
          'widget.tsx': '''
import { Widget, VStack, Text } from "scripting";
Widget.present(<VStack><Text>Hello Widget</Text></VStack>);
''',
        },
        entryFile: 'widget.tsx',
        hostBindingsBuilder: (eng) => {
          'Widget': {
            'present': ScriptingHostFunction.sync((args) {
              if (args.isNotEmpty && args[0] is ScriptingVNode) {
                eng.presentWidget(args[0] as ScriptingVNode);
              }
              return null;
            }),
          },
        },
      );
      await widgetEngine.start();
      expect(widgetEngine.isWidgetMode, isTrue);
      expect(_collectVNodeTexts(widgetEngine.renderResolvedTree()!), contains('Hello Widget'));
      widgetEngine.dispose();

      final loopEngine = ScriptingEngine(
        files: const {
          'index.tsx': 'let x = 0; while (true) { x = x + 1; }',
        },
        entryFile: 'index.tsx',
        hostBindingsBuilder: (_) => const {},
      );
      await loopEngine.start();
      expect(loopEngine.lastError, isNotNull);
      expect(loopEngine.lastError, contains('步数超过安全上限'));
      loopEngine.dispose();
    });
  });

  group('.scripting ZIP Importer / Exporter & Link Extraction', () {
    test('round-trips a multi-file Scripting Mini-App through a real .scripting ZIP archive', () {
      final original = createBlankScriptingTemplate().copyWith(
        id: 'weather-widget',
        name: '极简天气卡片',
        subtitle: '展示真实 .scripting 压缩包导入导出能力',
        icon: 'cloud.sun.fill',
        version: '1.4.2',
        author: 'Scripting Community',
      );

      final zipBytes = ScriptingPackageImporter.exportAsScriptingZipBytes(original);
      // Verify PKZIP magic signature
      expect(zipBytes.length, greaterThan(100));
      expect(zipBytes.sublist(0, 4), equals([0x50, 0x4B, 0x03, 0x04]));

      final imported = ScriptingPackageImporter.importFromArchiveBytes(
        zipBytes,
        fileName: 'weather-widget.scripting',
      );
      expect(imported.ok, isTrue, reason: imported.errors.join('; '));
      expect(imported.sourceFormat, equals('scripting_archive'));
      final pkg = imported.package!;
      expect(pkg.isScripting, isTrue);
      expect(pkg.name, equals('极简天气卡片'));
      expect(pkg.subtitle, equals('展示真实 .scripting 压缩包导入导出能力'));
      expect(pkg.version, equals('1.4.2'));
      expect(pkg.author, equals('Scripting Community'));
      expect(pkg.files.keys, containsAll(['index.tsx', 'utils.ts', 'script.json']));
      expect(pkg.permissions, containsAll(['storage', 'haptics', 'device', 'ai', 'host_rpc']));
    });

    test('imports fenced TSX code with @name/@description comments and parses scripting:// links', () {
      const markdownReply = '''
这是为你生成的脚本：
```tsx
// @name 每日饮水打卡
// @description 快速记录每天喝水杯数
// @icon drop.fill
// @color teal
import { Navigation, Text, Storage } from "scripting";
Navigation.present(<Text>喝水啦</Text>);
```
''';
      final res = ScriptingPackageImporter.importFromText(markdownReply);
      expect(res.ok, isTrue, reason: res.errors.join('; '));
      expect(res.sourceFormat, equals('scripting_tsx'));
      expect(res.package!.name, equals('每日饮水打卡'));
      expect(res.package!.subtitle, equals('快速记录每天喝水杯数'));
      expect(res.package!.icon, equals('drop.fill'));
      expect(res.package!.permissions, contains('storage'));

      final encoded = Uri.encodeComponent('["https://example.com/demo.scripting"]');
      final urls1 = ScriptingPackageImporter.extractDownloadUrlsFromScriptingLink(
        'scripting://import_scripts?urls=$encoded',
      );
      expect(urls1, equals(['https://example.com/demo.scripting']));

      final urls2 = ScriptingPackageImporter.extractDownloadUrlsFromScriptingLink(
        'https://scripting.fun/import_scripts?url=https%3A%2F%2Fcdn.example.com%2Fa.scripting',
      );
      expect(urls2, equals(['https://cdn.example.com/a.scripting']));
    });
  });

  group('Crypto Vectors, Permissions Manager & Host Capabilities SDK', () {
    test('pure-Dart SHA-256, MD5, HMAC-SHA256, and UUIDv4 match standard RFC/NIST vectors', () {
      String hex(Uint8List bytes) =>
          bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();

      expect(
        hex(MiniAppCrypto.sha256(Uint8List.fromList(utf8.encode('hello')))),
        equals('2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824'),
      );
      expect(
        hex(MiniAppCrypto.md5(Uint8List.fromList(utf8.encode('hello')))),
        equals('5d41402abc4b2a76b9719d911017c592'),
      );
      expect(
        hex(MiniAppCrypto.hmacSha256(
          Uint8List.fromList(utf8.encode('key')),
          Uint8List.fromList(utf8.encode('The quick brown fox jumps over the lazy dog')),
        )),
        equals('f7bc83f430538424b13298e6aa6fb143ef4d59a14946175997479dbc2d1a3cd8'),
      );

      final uuid = MiniAppCrypto.randomUuidV4();
      expect(
        RegExp(r'^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$')
            .hasMatch(uuid),
        isTrue,
      );
    });

    test('permission manager persists grants and protects high-risk phoneControl permission', () async {
      final mgr = GbMiniAppPermissionManager.instance;
      await mgr.ensureLoaded();

      // Low-risk auto-granted
      expect(mgr.isEffectiveGranted('app-1', GbMiniAppPermission.storage), isTrue);
      // High-risk denied by default in headless context
      expect(
        await mgr.ensurePermission('app-1', 'TestApp', GbMiniAppPermission.phoneControl),
        isFalse,
      );

      // Explicitly grant & verify persistence across cache reset
      await mgr.setGrant('app-1', GbMiniAppPermission.phoneControl, GbPermissionGrant.granted);
      await mgr.setGrant('app-1', GbMiniAppPermission.network, GbPermissionGrant.denied);
      expect(mgr.isEffectiveGranted('app-1', GbMiniAppPermission.phoneControl), isTrue);
      expect(
        await mgr.ensurePermission('app-1', 'TestApp', GbMiniAppPermission.network),
        isFalse,
      );

      mgr.resetForTest();
      await mgr.ensureLoaded();
      expect(mgr.isEffectiveGranted('app-1', GbMiniAppPermission.phoneControl), isTrue);
      expect(mgr.grantState('app-1', GbMiniAppPermission.network), equals(GbPermissionGrant.denied));
    });

    test('MiniAppHostBridge Storage, FileManager sandbox, Path, Data, and GrassBag.ai work end-to-end', () async {
      final sentPrompts = <String>[];
      final promptReceived = Completer<String>();
      final pkg = createBlankScriptingTemplate().copyWith(id: 'cap-test-app');
      final bridge = MiniAppHostBridge(
        package: pkg,
        onSendPrompt: (p) {
          sentPrompts.add(p);
          if (!promptReceived.isCompleted) promptReceived.complete(p);
        },
      );
      await bridge.hydrate();

      const script = '''
import { Storage, FileManager, Path, Data, Crypto, GrassBag } from "scripting";

async function run() {
  Storage.set("user", { name: "Ada", score: 99 });
  const loaded = Storage.get("user");
  const joined = Path.join(FileManager.documentsDirectory, "sub", "memo.txt");
  await FileManager.writeAsString(joined, "hello:" + loaded.name);
  const readBack = await FileManager.readAsString(joined);
  const exists = await FileManager.exists(joined);
  const encoded = Data.fromString(readBack).toBase64String();
  const decoded = Data.fromBase64String(encoded).toRawString();
  await GrassBag.ai.sendToChat("verify:" + decoded + ":" + exists + ":" + Crypto.sha256("ok").slice(0, 8));
  await FileManager.remove(joined);
}

run();
''';

      final engine = ScriptingEngine(
        files: const {'index.tsx': script},
        entryFile: 'index.tsx',
        hostBindingsBuilder: bridge.buildBindings,
      );
      await engine.start();
      final received = await promptReceived.future.timeout(const Duration(seconds: 5));

      expect(engine.lastError, isNull);
      expect(sentPrompts.length, equals(1));
      expect(received, startsWith('verify:hello:Ada:true:'));

      engine.dispose();
      bridge.dispose();
    });
  });

  group('Scripting TSX Built-In Showcase Apps & Studio IDE Widget Regression', () {
    testWidgets('Scripting Showcase TSX app renders all widgets, updates state, switches tabs, and navigates cleanly', (tester) async {
      await tester.binding.setSurfaceSize(const Size(390, 844));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final showcasePkg = kBuiltInMiniApps.firstWhere((a) => a.id == 'scripting-showcase-studio');
      await tester.pumpWidget(_wrapApp(GbMiniAppHostRunner(package: showcasePkg)));
      await tester.pumpAndSettle();

      expect(find.text('Scripting TSX 原生引擎'), findsOneWidget);
      expect(find.text('Turbo 极速引擎'), findsOneWidget);
      expect(find.text('每日冲刺步进器'), findsOneWidget);
      expect(find.text('6 组'), findsWidgets);

      // Tap Stepper "+" icon and verify reactive useState update!
      final plusBtn = find.byIcon(CupertinoIcons.plus).first;
      await tester.ensureVisible(plusBtn);
      await tester.tap(plusBtn);
      await tester.pumpAndSettle();
      expect(find.text('7 组'), findsWidgets);

      // Switch TabView to "图表与时间线" and verify Chart, Gauge, Sparkline, Timeline render cleanly!
      final chartTab = find.text('图表与时间线');
      await tester.ensureVisible(chartTab);
      await tester.tap(chartTab);
      await tester.pumpAndSettle();
      expect(find.text('本周专注效率趋势'), findsOneWidget);
      expect(find.text('实时能量'), findsOneWidget);
      expect(find.text('里程碑时间线（点击展开）'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('Scripting Toolkit Pro & GrassBag Super Agent Hub render cleanly with zero overflow', (tester) async {
      await tester.binding.setSurfaceSize(const Size(430, 932));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final toolkitPkg = kBuiltInMiniApps.firstWhere((a) => a.id == 'scripting-toolkit-pro');
      await tester.pumpWidget(_wrapApp(GbMiniAppHostRunner(package: toolkitPkg)));
      await tester.pumpAndSettle();

      expect(find.text('原生安全与工具百宝箱'), findsOneWidget);
      expect(find.text('实时 ISO 二维码（纯 Impeller 矢量渲染）'), findsOneWidget);
      expect(tester.takeException(), isNull);

      final sent = <String>[];
      final superPkg = kBuiltInMiniApps.firstWhere((a) => a.id == 'grassbag-super-agent-hub');
      await tester.pumpWidget(
        _wrapApp(
          GbMiniAppHostRunner(
            package: superPkg,
            onSendPrompt: (p) => sent.add(p),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('GrassBag 超级能力控制台'), findsOneWidget);
      final sendBtn = find.text('发送至 AI 对话');
      await tester.ensureVisible(sendBtn);
      await tester.tap(sendBtn);
      await tester.pumpAndSettle();

      // Verify the live Liquid Glass permission consent sheet intercepted GrassBag.ai!
      expect(find.text('始终允许'), findsOneWidget);
      await tester.tap(find.text('始终允许'));
      await tester.pumpAndSettle();

      expect(sent, isNotEmpty);
      expect(
        GbMiniAppPermissionManager.instance.isEffectiveGranted(
          superPkg.id,
          GbMiniAppPermission.ai,
        ),
        isTrue,
      );
      expect(tester.takeException(), isNull);
    });

    testWidgets('Multi-File Scripting Studio IDE edits, validates syntax, saves, and reloads custom TSX app', (tester) async {
      tester.view.devicePixelRatio = 1.0;
      tester.view.physicalSize = const Size(1280, 800);
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      final starter = createBlankScriptingTemplate();
      await tester.pumpWidget(_wrapApp(MiniAppEditorPage(initialPackage: starter)));
      await tester.pumpAndSettle();

      // Multi-file tabs visible on wide split IDE
      expect(find.text('index.tsx'), findsOneWidget);
      expect(find.text('utils.ts'), findsOneWidget);
      expect(find.text('script.json'), findsOneWidget);
      expect(find.text('TSX AST 校验通过 · 热更新运行中'), findsOneWidget);
      expect(find.text('你好，Scripting TSX'), findsOneWidget);

      // Switch to utils.ts tab cleanly
      await tester.tap(find.text('utils.ts'));
      await tester.pumpAndSettle();
      expect(find.textContaining('formatScore'), findsOneWidget);

      // Save & install into GbMiniAppRegistry
      await tester.tap(find.text('保存安装'));
      await tester.pumpAndSettle();

      // Reload registry from SharedPreferences to verify Scripting custom apps persist!
      GbMiniAppRegistry.instance.resetForTest();
      await GbMiniAppRegistry.instance.ensureLoaded();
      expect(
        GbMiniAppRegistry.instance.customApps.any((a) => a.id == starter.id && a.isScripting),
        isTrue,
      );
      expect(tester.takeException(), isNull);
    });
  });
}

List<String> _collectVNodeTexts(ScriptingVNode node) {
  final out = <String>[];
  if (node.tag == 'Text') {
    out.add(node.children.where((c) => c != null && c is! ScriptingVNode).join());
  }
  for (final c in node.children) {
    if (c is ScriptingVNode) {
      out.addAll(_collectVNodeTexts(c));
    }
  }
  return out;
}

ScriptingVNode? _findVNodeByTag(ScriptingVNode node, String tag) {
  if (node.tag == tag) return node;
  for (final c in node.children) {
    if (c is ScriptingVNode) {
      final hit = _findVNodeByTag(c, tag);
      if (hit != null) return hit;
    }
  }
  return null;
}
