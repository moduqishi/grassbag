import 'dart:async';
import 'dart:convert';
import 'dart:io' show HttpServer, InternetAddress, WebSocketTransformer, ZLibCodec;
import 'dart:typed_data';

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:grassbag/data/grassbag_storage.dart';
import 'package:grassbag/services/native_bridge.dart';
import 'package:grassbag/state/app_state.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui/common/archive_preview_utils.dart';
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
      await GbMiniAppPermissionManager.instance.setGrant(
        pkg.id,
        GbMiniAppPermission.files,
        GbPermissionGrant.granted,
      );
      await GbMiniAppPermissionManager.instance.setGrant(
        pkg.id,
        GbMiniAppPermission.ai,
        GbPermissionGrant.granted,
      );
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

      // Switch TabView to "图表与时间线" and verify Chart, RuleMark, Gauge, Sparkline, Timeline render cleanly!
      final chartTab = find.text('图表与时间线');
      await tester.ensureVisible(chartTab);
      await tester.tap(chartTab);
      await tester.pumpAndSettle();
      expect(find.text('本周专注效率趋势（目标线 80）'), findsOneWidget);
      expect(find.text('目标 80'), findsOneWidget);
      expect(find.text('实时能量'), findsOneWidget);
      expect(find.text('里程碑时间线（点击展开）'), findsOneWidget);

      // Switch TabView to "画布与高级视图" and verify LiveActivityUI, Canvas, Table, GlassEffectContainer, RatingStars!
      final canvasTab = find.text('画布与高级视图');
      await tester.ensureVisible(canvasTab);
      await tester.tap(canvasTab);
      await tester.pumpAndSettle();
      expect(find.text('GrassBag 灵动岛实时活动'), findsOneWidget);
      expect(find.text('2D 矢量画布（Canvas）'), findsOneWidget);
      expect(find.text('可排序数据表（Table，点击表头排序）'), findsOneWidget);
      expect(find.text('LinearGradient + GlassEffectContainer 液态玻璃'), findsOneWidget);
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

      // Multi-file explorer & tabs visible on wide Studio IDE
      expect(find.text('index.tsx'), findsAtLeastNWidgets(1));
      expect(find.text('utils.ts'), findsAtLeastNWidgets(1));
      expect(find.text('script.json'), findsAtLeastNWidgets(1));
      expect(find.text('0 错误'), findsOneWidget);
      expect(find.text('你好，Scripting TSX'), findsOneWidget);

      // Switch to utils.ts cleanly via file explorer / tab
      await tester.tap(find.text('utils.ts').first);
      await tester.pumpAndSettle();
      expect(find.textContaining('formatScore'), findsOneWidget);

      // Save into GbMiniAppRegistry
      await tester.tap(find.text('保存'));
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

  group('ES2022 Parity, New Scripting APIs & Polished Components Regression', () {
    test('supports ES6 class/extends/super/static/get/set, instanceof, delete, bitwise ops, and string compare', () async {
      const src = '''
class Animal {
  static kind = "creature";
  private _legs: number = 4;
  constructor(public name: string) {
    this.name = name;
  }
  get legs(): number { return this._legs; }
  set legs(v: number) { this._legs = v; }
  speak(): string { return this.name + ":sound"; }
}

class Dog extends Animal {
  constructor(name: string, breed: string) {
    super(name);
    this.breed = breed;
  }
  speak(): string {
    return super.speak() + ":woof:" + this.breed;
  }
}

const d = new Dog("Milo", "Corgi");
d.legs = 4;
const extra: Record<string, number> = { a: 1, b: 2 };
delete extra.b;

const summary = [
  Animal.kind,
  d.speak(),
  String(d.legs),
  String(d instanceof Dog),
  String(d instanceof Animal),
  String("b" in extra),
  String("apple" < "banana"),
  String((5 & 3) | (1 << 3)),
].join("|");

export default function App() {
  return <Text>{summary}</Text>;
}
''';
      final engine = ScriptingEngine(
        files: const {'index.tsx': src},
        entryFile: 'index.tsx',
        hostBindingsBuilder: (_) => const {},
      );
      await engine.start();
      expect(engine.lastError, isNull);
      final texts = _collectVNodeTexts(engine.renderResolvedTree()!);
      expect(texts.first, equals('creature|Milo:sound:woof:Corgi|4|true|true|false|true|9'));
      engine.dispose();
    });

    test('supports URL, URLSearchParams, Map, Set, Uint8Array, TextEncoder, Intl, RegExp /g, and Promise ctor', () async {
      const src = '''
const u = new URL("https://api.grassbag.app/v1/items?tag=ts&tag=swift");
u.searchParams.set("page", "2");
const m = new Map<string, number>([["x", 10]]);
m.set("y", 25);
const s = new Set<number>([1, 2, 2, 3]);
const enc = new TextEncoder().encode("Hi");
const dec = new TextDecoder().decode(enc);
const fmt = new Intl.NumberFormat("en-US", { style: "currency", currency: "USD" }).format(1234.5);
const replaced = "a1b2c3".replace(/\\d/g, (m) => "[" + m + "]");
const flat = [1, 2, 3].flatMap((n) => [n, n * 10]).toReversed();
const sorted = [3, 1, 2].toSorted((a, b) => a - b);

let asyncVal = "";
async function boot() {
  const v = await new Promise((resolve) => resolve("ok-promise"));
  const settled = await Promise.allSettled([Promise.resolve(1), Promise.reject("boom")]);
  asyncVal = v + ":" + settled[0].status + ":" + settled[1].status;
}
await boot();

const out = [
  u.hostname,
  u.searchParams.getAll("tag").join(","),
  u.searchParams.get("page"),
  String(m.size) + ":" + String(m.get("y")),
  String(s.size) + ":" + [...s].join(","),
  dec + ":" + String(enc.length),
  fmt,
  replaced,
  String(flat[0]),
  sorted.join(","),
  asyncVal,
].join("|");

export default function App() {
  return <Text>{out}</Text>;
}
''';
      final engine = ScriptingEngine(
        files: const {'index.tsx': src},
        entryFile: 'index.tsx',
        hostBindingsBuilder: (_) => const {},
      );
      await engine.start();
      expect(engine.lastError, isNull);
      final texts = _collectVNodeTexts(engine.renderResolvedTree()!);
      expect(
        texts.first,
        equals(r'api.grassbag.app|ts,swift|2|2:25|3:1,2,3|Hi:2|$1,234.50|a[1]b[2]c[3]|30|1,2,3|ok-promise:fulfilled:rejected'),
      );
      engine.dispose();
    });

    test('Zip, Database, LiveActivity, Calendar, Reminder, and Script.supports work end-to-end', () async {
      final pkg = createBlankScriptingTemplate().copyWith(id: 'parity-api-test');
      final bridge = MiniAppHostBridge(package: pkg, persistKv: false);
      await bridge.hydrate();

      const script = '''
import { Zip, Database, LiveActivity, Calendar, Reminder, Script } from "scripting";

const archive = Zip.archive({ "hello.txt": "GrassBag!", "meta.json": '{"v":2}' });
const listed = Zip.list(archive);
const extracted = Zip.extract(archive);

const notes = Database.open("notes");
const row = notes.insert({ title: "Alpha", score: 10 });
notes.insert({ title: "Beta", score: 20 });
notes.update(row.id, { score: 15 });
const high = notes.find((r) => r.score >= 15);
const totalCount = notes.count();
notes.remove(row.id);

const act = LiveActivity.start({ title: "Build", progress: 0.5 });
LiveActivity.update(act.id, { progress: 0.9 });
const liveProgress = LiveActivity.get(act.id).progress;
LiveActivity.end(act.id);

const ev = await Calendar.createEvent({ title: "Release Sync" });
const evList = await Calendar.fetchEvents();
const rem = await Reminder.createReminder({ title: "Ship v2" });
await Reminder.toggleReminder(rem.id);
const remList = await Reminder.fetchReminders();

const result = [
  String(listed.length),
  extracted["hello.txt"],
  String(high.length),
  String(totalCount),
  String(notes.count()),
  String(liveProgress),
  String(LiveActivity.list().length),
  String(evList.length) + ":" + ev.title,
  String(remList[0].completed),
  String(Script.supports("zip") && Script.supports("database") && Script.supports("canvas")),
].join("|");

export default function App() {
  return <Text>{result}</Text>;
}
''';

      final engine = ScriptingEngine(
        files: const {'index.tsx': script},
        entryFile: 'index.tsx',
        hostBindingsBuilder: bridge.buildBindings,
      );
      await engine.start();
      expect(engine.lastError, isNull);
      final texts = _collectVNodeTexts(engine.renderResolvedTree()!);
      expect(texts.first, equals('2|GrassBag!|2|2|1|0.9|0|1:Release Sync|true|true'));
      engine.dispose();
      bridge.dispose();
    });

    testWidgets('renders Canvas, sortable Table, PointChart+RuleMark interactive tap, GeometryReader, and new modifiers', (tester) async {
      await tester.binding.setSurfaceSize(const Size(430, 932));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      const tsx = '''
import {
  Navigation,
  VStack,
  Text,
  Canvas,
  Table,
  PointChart,
  PointMark,
  RuleMark,
  GeometryReader,
  GlassEffectContainer,
  LinearGradient,
  LabeledContent,
  LiveActivityUI,
  WidgetPreview,
  RatingStars,
  Badge,
  useState,
} from "scripting";

function ParityApp() {
  const [stars, setStars] = useState<number>(3);
  return (
    <VStack spacing={10}>
      <GeometryReader>
        {(geo) => <Text>{`geo:\${Math.round(geo.size.width)}`}</Text>}
      </GeometryReader>
      <Canvas
        height={80}
        draw={(ctx, size) => {
          ctx.setFill("#14B8A6");
          ctx.fillRect(4, 4, size.width - 8, 24);
          ctx.drawText("CanvasOK", 10, 42, 12);
        }}
      />
      <Table
        columns={[
          { key: "name", title: "名称" },
          { key: "val", title: "数值", align: "right" },
        ]}
        rows={[
          { name: "Beta", val: 20 },
          { name: "Alpha", val: 10 },
        ]}
      />
      <PointChart title="散点趋势图">
        <PointMark x="D1" y={30} />
        <PointMark x="D2" y={75} />
        <RuleMark y={50} label="基准 50" />
      </PointChart>
      <GlassEffectContainer>
        <LinearGradient colors={["#007AFF", "#14B8A6"]} height={36}>
          <Text foregroundStyle="white">渐变卡片</Text>
        </LinearGradient>
        <LabeledContent title="评分" value={`\${stars}星`} />
        <RatingStars value={stars} onChanged={(n: number) => setStars(n)} />
      </GlassEffectContainer>
      <LiveActivityUI title="下载中" trailing="75%" progress={0.75} compact={true} />
      <WidgetPreview family="small" title="小组件预览">
        <Text
          badge="NEW"
          overlay={{ alignment: "topTrailing", content: <Badge label="置顶" /> }}
          glassEffect={true}
          padding={8}
          scaleEffect={0.98}
        >
          卡片正文
        </Text>
      </WidgetPreview>
    </VStack>
  );
}

Navigation.present(<ParityApp />);
''';

      final pkg = GbMiniAppPackage(
        id: 'parity-ui-test',
        name: 'Parity UI Test',
        subtitle: 'test',
        icon: 'sparkles',
        accent: 'indigo',
        initialPage: 'home',
        pages: const {},
        runtimeKind: GbMiniAppRuntimeKind.scripting,
        entryFile: 'index.tsx',
        files: const {'index.tsx': tsx},
      );

      await tester.pumpWidget(_wrapApp(GbMiniAppHostRunner(package: pkg)));
      await tester.pumpAndSettle();

      expect(find.textContaining('geo:'), findsOneWidget);
      expect(find.text('名称'), findsOneWidget);
      expect(find.text('散点趋势图'), findsOneWidget);
      expect(find.text('渐变卡片'), findsOneWidget);
      expect(find.text('3星'), findsOneWidget);
      expect(find.text('75%'), findsOneWidget);
      expect(find.text('小组件预览'), findsOneWidget);
      expect(find.text('NEW'), findsOneWidget);
      expect(find.text('置顶'), findsOneWidget);

      // Tap Table header "名称" to trigger sorting and verify zero exceptions
      await tester.ensureVisible(find.text('名称'));
      await tester.tap(find.text('名称'));
      await tester.pumpAndSettle();

      // Tap 5th star on RatingStars and verify reactive update from "3星" -> "5星"
      final starsIcons = find.byIcon(CupertinoIcons.star);
      expect(starsIcons, findsWidgets);
      await tester.ensureVisible(starsIcons.last);
      await tester.tap(starsIcons.last);
      await tester.pumpAndSettle();
      expect(find.text('5星'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  });

  group('Real Exported .scripting Package Full Compatibility', () {
    // Valid 1x1 transparent PNG (67 bytes)
    final samplePngBytes = base64Decode(
      'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==',
    );

    test('imports multi-script DEFLATE .scripting archive with binary assets, barrel re-exports, TS syntax & round-trips export', () async {
      final weatherScriptJson = jsonEncode({
        'name': 'WeatherPro',
        'localizedNames': {'zh': '天气专业版', 'en': 'WeatherPro'},
        'description': 'Official Scripting multi-file weather package',
        'localizedDescriptions': {'zh': '多文件天气包'},
        'version': '2.1.0',
        'icon': 'cloud.sun.fill',
        'color': '#0EA5E9',
        'author': {'name': 'ScriptingCommunity'},
      });
      const typesDts = '''
declare global {
  interface Window { __customFlag?: boolean; }
}
export type WeatherKind = "sunny" | "rain";
''';
      const mathTs = '''
export const enum UnitMode { Metric = 1, Imperial = 2 }
export function doubleVal(n: number): number { return n * 2; }
export const BASE_TEMP = 21;
''';
      const barrelTs = '''
export * from "./math";
export { doubleVal as dbl } from "./math";
export * as MathNS from "./math";
''';
      const weatherIndexTsx = '''
import { VStack, Text, FileManager, Path, Script, UIImage, Data } from "scripting";
import { UnitMode, dbl, BASE_TEMP, MathNS } from "./utils";
import logoAsset from "./assets/logo.png";

declare const __AMBIENT_ONLY__: string;
namespace LocalTypes { export interface Hidden { a: number; } }

@sealed
class Helper {
  tag(): string { return "ok"; }
}

const identity = <T,>(x: T): T => x;

const logoPath = Path.join(Script.directory, "assets/logo.png");
const exists = FileManager.existsSync(logoPath);
const rawBytes = FileManager.readAsBytesSync(logoPath);
const hexHead = Data.fromFileSync(logoPath).toHexString().slice(0, 8);
const uiImg = UIImage.fromFile(logoPath);
const metaOk = import.meta.url.endsWith("index.tsx");

const summary = [
  String(UnitMode.Metric),
  String(dbl(BASE_TEMP)),
  String(MathNS.doubleVal(5)),
  identity("gen"),
  new Helper().tag(),
  String(exists),
  String(rawBytes.length),
  hexHead,
  String(uiImg !== null && uiImg.toBase64String().length > 20),
  String(logoAsset.startsWith("data:image/png;base64,")),
  String(metaOk),
].join("|");

export default function App() {
  return <VStack><Text>{summary}</Text></VStack>;
}
''';
      const weatherWidgetTsx = '''
import { VStack, Text, Widget } from "scripting";
Widget.present(<VStack><Text>天气桌面小组件 21°C</Text></VStack>);
''';
      final calcScriptJson = jsonEncode({
        'name': 'QuickCalc',
        'version': '1.0.0',
        'icon': 'plus.forwardslash.minus',
      });
      const calcIndexTsx = '''
import { Text } from "scripting";
export default function Calc() { return <Text>CalcReady</Text>; }
''';

      // Build a real DEFLATE-compressed multi-script .scripting archive!
      final archiveBytes = _buildDeflateZip({
        'WeatherPro/script.json': Uint8List.fromList(utf8.encode(weatherScriptJson)),
        'WeatherPro/types.d.ts': Uint8List.fromList(utf8.encode(typesDts)),
        'WeatherPro/utils/math.ts': Uint8List.fromList(utf8.encode(mathTs)),
        'WeatherPro/utils/index.ts': Uint8List.fromList(utf8.encode(barrelTs)),
        'WeatherPro/assets/logo.png': samplePngBytes,
        'WeatherPro/widget.tsx': Uint8List.fromList(utf8.encode(weatherWidgetTsx)),
        'WeatherPro/index.tsx': Uint8List.fromList(utf8.encode(weatherIndexTsx)),
        'QuickCalc/script.json': Uint8List.fromList(utf8.encode(calcScriptJson)),
        'QuickCalc/index.tsx': Uint8List.fromList(utf8.encode(calcIndexTsx)),
      });

      final imported = ScriptingPackageImporter.importFromArchiveBytes(
        archiveBytes,
        fileName: 'community-bundle.scripting',
      );
      expect(imported.ok, isTrue, reason: 'Import errors: ${imported.errors}');
      expect(imported.allPackages.length, equals(2));

      final weatherPkg = imported.allPackages.firstWhere((p) => p.name == '天气专业版');
      expect(weatherPkg.subtitle, equals('多文件天气包'));
      expect(weatherPkg.widgetFile, equals('widget.tsx'));
      expect(weatherPkg.files['assets/logo.png'], startsWith('data:image/png;base64,'));

      // Boot & run imported package with full sandbox sync!
      final bridge = MiniAppHostBridge(package: weatherPkg, persistKv: false);
      await bridge.hydrate();
      final engine = ScriptingEngine(
        files: weatherPkg.files,
        entryFile: weatherPkg.entryFile,
        hostBindingsBuilder: bridge.buildBindings,
      );
      await engine.start();
      expect(engine.lastError, isNull);
      final texts = _collectVNodeTexts(engine.renderResolvedTree()!);
      expect(
        texts.first,
        equals('1|42|10|gen|ok|true|${samplePngBytes.length}|89504e47|true|true|true'),
      );
      engine.dispose();
      bridge.dispose();

      // Re-export back as .scripting ZIP and confirm raw PNG bytes round-trip identically!
      final reExported = ScriptingPackageImporter.exportAsScriptingZipBytes(weatherPkg);
      final extractedPng = extractArchiveEntryBytes(
        reExported,
        '${weatherPkg.id}/assets/logo.png',
        filename: 'out.scripting',
      );
      expect(extractedPng, isNotNull);
      expect(extractedPng, equals(samplePngBytes));
    });

    test('extracts multi-URL scripting:// links and normalizes GitHub blob URLs', () {
      const multiScheme =
          'scripting://import_scripts?urls=["https://github.com/acme/scripts/blob/main/foo.scripting","https://example.com/bar.tsx"]';
      final urls = ScriptingPackageImporter.extractDownloadUrlsFromScriptingLink(multiScheme);
      expect(urls.length, equals(2));
      expect(
        ScriptingPackageImporter.normalizeRemoteDownloadUrl(urls[0]),
        equals('https://raw.githubusercontent.com/acme/scripts/main/foo.scripting'),
      );
      expect(urls[1], equals('https://example.com/bar.tsx'));

      const webShare =
          'https://scripting.fun/import_scripts?urls=%5B%22https%3A%2F%2Fcdn.example.com%2Fa.scripting%22%5D';
      expect(
        ScriptingPackageImporter.extractDownloadUrlsFromScriptingLink(webShare),
        equals(['https://cdn.example.com/a.scripting']),
      );
    });

    test('Web classes (Headers/FormData/Request/Response/Observable/WebSocket) and extended Scripting APIs work end-to-end', () async {
      final pkg = createBlankScriptingTemplate().copyWith(id: 'ext-apis-test');
      await GbMiniAppPermissionManager.instance.setGrant(
        pkg.id,
        GbMiniAppPermission.location,
        GbPermissionGrant.granted,
      );
      await GbMiniAppPermissionManager.instance.setGrant(
        pkg.id,
        GbMiniAppPermission.network,
        GbPermissionGrant.granted,
      );
      final bridge = MiniAppHostBridge(package: pkg, persistKv: false);
      await bridge.hydrate();

      // Closing immediately still starts the handshake. Keep it on loopback
      // so this type check never depends on DNS or contacts an external site.
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.listen((request) async {
        final socket = await WebSocketTransformer.upgrade(request);
        await socket.close();
      });

      final script = '''
import {
  FileManager,
  Path,
  Script,
  Data,
  UIImage,
  LiveActivity,
  BackgroundKeeper,
  AppIntentManager,
  WebViewController,
  Contacts,
  Location,
  Health,
  ControlWidget,
  CustomKeyboard,
  Observable,
} from "scripting";

const h = new Headers({ "Content-Type": "application/json", "X-Token": "abc" });
h.append("X-Token", "def");
const hOk = h instanceof Headers &&
  h.get("content-type") === "application/json" &&
  h["Content-Type"] === "application/json" &&
  h.get("x-token") === "abc, def";

const fd = new FormData();
fd.append("user", "alice");
fd.append("tag", "one");
fd.append("tag", "two");
const fdOk = fd instanceof FormData && fd.get("user") === "alice" && fd.getAll("tag").length === 2;

const req = new Request("https://api.example.com/items", { method: "post", headers: h });
const resp = Response.json({ ok: true, count: 7 }, { status: 201 });
const respJson = await resp.json();
const rrOk = req instanceof Request && req.method === "POST" && resp instanceof Response && resp.status === 201 && respJson.count === 7;

const obs = new Observable(10);
let obsNotified = 0;
obs.subscribe((v) => { obsNotified = v; });
obs.setValue(42);
const obsOk = obs instanceof Observable && obs.value === 42 && obsNotified === 42;

const ws = new WebSocket("ws://127.0.0.1:${server.port}");
ws.close(1000, "done");
const wsOk = ws instanceof WebSocket && ws.readyState === 3;

const fPath = Path.join(FileManager.documentsDirectory, "sync_note.txt");
FileManager.writeAsStringSync(fPath, "HelloSync");
FileManager.appendTextSync(fPath, "!");
const readSync = FileManager.readAsStringSync(fPath);
const readData = FileManager.readAsDataSync(fPath).toUTF8String();
const dirItems = FileManager.readDirectorySync(FileManager.documentsDirectory);
const fmOk = readSync === "HelloSync!" && readData === "HelloSync!" && dirItems.includes("sync_note.txt");

const hexBytes = Data.fromHexString("4742").toUTF8String();
const sysImg = UIImage.fromSystemName("star.fill");

BackgroundKeeper.keepAlive();
const bgActive = BackgroundKeeper.isKeepingAlive();
BackgroundKeeper.stopKeepAlive();

const intent = AppIntentManager.register("ping", async (p) => "pong:" + p);
const intentRes = await intent.run("v2");

const liveReg = LiveActivity.register("Timer", (st) => <Text>{st.label}</Text>);
const liveInst = await liveReg.start({ label: "Running" });
await liveInst.update({ label: "Done" });
const liveState = liveReg.getState().label;
await liveInst.end();

const wv = new WebViewController();
await wv.loadHTML("<h1>Hi</h1>");
wv.dispose();

const c = await Contacts.create({ name: "Ada Lovelace", email: "ada@gb.dev" });
const foundContacts = await Contacts.search("ada");
const loc = await Location.getCurrentPosition();
const healthSamples = await Health.querySamples();
const reloadOk = ControlWidget.reloadAll() && CustomKeyboard.dismiss();

const summary = [
  String(hOk),
  String(fdOk),
  String(rrOk),
  String(obsOk),
  String(wsOk),
  String(fmOk),
  hexBytes,
  sysImg.systemName,
  String(bgActive && !BackgroundKeeper.isKeepingAlive()),
  intentRes,
  liveState,
  String(foundContacts.length === 1 && foundContacts[0].name === c.name),
  String(loc.available === false && healthSamples.length === 0 && reloadOk),
  String(Script.supports("uiimage") && Script.supports("headers") && Script.supports("webviewcontroller")),
].join("|");

export default function App() {
  return <Text>{summary}</Text>;
}
''';

      final engine = ScriptingEngine(
        files: {'index.tsx': script},
        entryFile: 'index.tsx',
        hostBindingsBuilder: bridge.buildBindings,
      );
      await engine.start();
      expect(engine.lastError, isNull);
      final texts = _collectVNodeTexts(engine.renderResolvedTree()!);
      expect(
        texts.first,
        equals('true|true|true|true|true|true|GB|star.fill|true|pong:v2|Done|true|true|true'),
      );
      engine.dispose();
      bridge.dispose();
    });

    testWidgets('GbMiniAppHostRunner renders Dynamic Island LiveActivityUI, local PNG Image, and live App/Widget switcher', (tester) async {
      await tester.binding.setSurfaceSize(const Size(430, 932));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final pngDataUrl = 'data:image/png;base64,${base64Encode(samplePngBytes)}';
      const indexTsx = '''
import {
  Navigation,
  VStack,
  Text,
  Image,
  LiveActivityUI,
  UIImage,
  Path,
  Script,
} from "scripting";

export default function MainApp() {
  const logoPath = Path.join(Script.directory, "assets/logo.png");
  const uiImg = UIImage.fromFile(logoPath);
  return (
    <Navigation navigationTitle="真实脚本包">
      <VStack spacing={10}>
        <Text>主应用界面内容</Text>
        <Image filePath={logoPath} width={32} height={32} />
        <Image image={uiImg} width={32} height={32} />
        <LiveActivityUI
          compactLeading={<Text>左侧岛</Text>}
          expandedCenter={<Text>灵动岛中心</Text>}
          expandedTrailing={<Text>99%</Text>}
          content={<Text>锁屏实时卡片正文</Text>}
        />
      </VStack>
    </Navigation>
  );
}
''';
      const widgetTsx = '''
import { VStack, Text, Widget } from "scripting";
Widget.present(
  <VStack spacing={6}>
    <Text font="headline">小组件实时内容</Text>
    <Text>来自 widget.tsx</Text>
  </VStack>
);
''';

      final pkg = GbMiniAppPackage(
        id: 'widget-switch-test',
        name: '真实脚本包',
        subtitle: 'App + Widget 双入口',
        icon: 'sparkles',
        accent: 'teal',
        initialPage: 'home',
        pages: const {},
        runtimeKind: GbMiniAppRuntimeKind.scripting,
        entryFile: 'index.tsx',
        widgetFile: 'widget.tsx',
        files: <String, String>{
          'index.tsx': indexTsx,
          'widget.tsx': widgetTsx,
          'assets/logo.png': pngDataUrl,
        },
      );

      await tester.pumpWidget(_wrapApp(GbMiniAppHostRunner(package: pkg)));
      await tester.pumpAndSettle();

      // Full-screen runner is 100% unobstructed (no top segmented bar clutter) — widget switch lives in the floating capsule menu!
      expect(find.text('主应用界面内容'), findsOneWidget);
      expect(find.text('灵动岛中心'), findsOneWidget);
      expect(find.text('锁屏实时卡片正文'), findsOneWidget);
      expect(find.byType(Image), findsNWidgets(2));

      // Open the auto-dodging floating capsule menu and switch live to Widget mode!
      await tester.tap(find.bySemanticsLabel('小程序菜单'));
      await tester.pumpAndSettle();
      expect(find.text('切换为桌面小组件 (widget)'), findsOneWidget);
      await tester.tap(find.text('切换为桌面小组件 (widget)'));
      await tester.pumpAndSettle();

      expect(find.text('Widget 桌面小组件预览'), findsOneWidget);
      expect(find.text('小组件实时内容'), findsOneWidget);
      expect(find.text('来自 widget.tsx'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    test('Full TS/TSX & ES2023 real-world community Scripting syntax torture test', () async {
      const typesTs = '''
export interface Item {
  id: string
  title: string
}
export const type = "value-named-type"
''';

      const helperTs = '''
export type * from "./types"
export type { Item } from "./types"
declare const AMBIENT_FLAG: boolean
declare function ambientHelper(a: string, b?: number): Promise<void>

export function formatVal(v: number): string;
export function formatVal(v: string): string;
export function formatVal(v: number | string): string {
  return typeof v === "number" ? "#" + v : v.toUpperCase()
}

export function legacyCast(x: unknown): number {
  const n = <number>x
  return n + 1
}
''';

      const mainTsx = r'''#!/usr/bin/env tsx
import {
  type Item,
  type as kindWord,
} from "./types"
import { formatVal, legacyCast } from "./helper"
import {
  Navigation,
  VStack,
  Text,
  Picker,
  Button,
  useState,
  useCallback,
  useMemo,
  useId,
  memo,
} from "scripting"

type Mode =
  | "light"
  | "dark"

type KeyName = `k_${number}`
type Unwrap<T> = T extends Promise<infer U> ? U : T
type Opt<T> = { readonly [K in keyof T]?: T[K] }
type EventHandler = (x: number, y?: string) => Promise<void>

interface RichProps<T extends { id: string }> {
  item: T
  onSelect: (id: string) => void
}

function summarize(
  { id, title: heading = "Untitled" }: { id: string; title?: string } = { id: "0" },
  cb: (n: number) => number = (n) => n * 2,
): string {
  return `${id}:${heading}:${cb(5)}`
}

const genericId = <T,>(x: T): T => x
const asyncGeneric = async <T = string>(v: T): Promise<T> => v
const isStr = (v: unknown): v is string => typeof v === "string"
const paramNamedAsync = async => async + 10

function dec(_target: any) {}

@dec
class CounterBox {
  [key: string]: any
  static {
    const _init = 1
  }
  readonly = true
  #secret: number = 7
  constructor(public readonly label: string, private base: number = 10) {}
  get total(): number {
    return this.base + this.#secret
  }
  bump(delta: number): number {
    this.#secret += delta
    return this.total
  }
}

const DynClass = class extends CounterBox {
  doubleTotal(): number {
    return this.total * 2
  }
}

const accObj = {
  _v: 12,
  get doubled() {
    return this._v * 2
  },
  set doubled(n: number) {
    this._v = n / 2
  },
}

const results: string[] = []

async function runChecks() {
  // 1. Destructured param with type + default + function-type param
  results.push("sum=" + summarize({ id: "A" }, (n: number) => n + 1))

  // 2. Generic arrows, type predicates, async param name, overloads, legacy cast
  results.push("gen=" + genericId<string>("ok"))
  results.push("agen=" + (await asyncGeneric("async-ok")))
  results.push("pred=" + isStr("hi"))
  results.push("pasync=" + paramNamedAsync(5))
  results.push("ovl=" + formatVal(9) + "/" + formatVal("ab"))
  results.push("cast=" + legacyCast(41))
  results.push("kw=" + kindWord)

  // 3. Chained non-null assertions + newline ASI `!` NOT eaten as non-null!
  const user: any = { profile: { name: "cake" }, items: [{ id: "i1" }] }
  results.push("nn=" + user!.profile!.name.toUpperCase() + ":" + user.items[0]!.id)
  let asiHit = false
  const ok = false
  !ok && (asiHit = true)
  results.push("asi=" + asiHit)

  // 4. `as` / `satisfies` inside expressions & ternary `<` `>` before `(`
  const rawNum: unknown = 5
  const rawBool: unknown = true
  const rawNull: unknown = null
  const expr1 = (rawNum as number > 0 && rawBool as boolean) ? "yes" : "no"
  const expr2 = (rawNull as string) ?? "nil"
  const expr3 = (rawNull as string) || "fb"
  const cfg = { theme: "dark" } as const satisfies Record<string, unknown>
  const cmp = 1 < 2 ? 4 > (3) : false
  results.push(`as=${expr1}/${expr2}/${expr3}/${cfg.theme}/${cmp}`)

  // 5. Class parameter properties, private #field, getter, subclass, object getter/setter
  const box = new DynClass("B", 20)
  box.bump(3)
  accObj.doubled = 40
  const { doubled } = accObj
  results.push(`cls=${box.label}:${box.readonly}:${box.doubleTotal()}:${doubled}`)

  // 6. Destructuring assignment, labeled break, sequence for, for-await, catch destructuring
  let a = 1, b = 2
  ;[a, b] = [b, a]
  let rx = 0, ry = 0
  ;({ x: rx = 9, y: ry } = { y: 8 })
  let pairs = 0
  for (let i = 0, j = 4; i < j; i++, j--) {
    pairs++
  }
  let labelSum = 0
  outer: for (let i = 0; i < 4; i++) {
    for (let j = 0; j < 4; j++) {
      if (j === 2) break outer
      labelSum++
    }
  }
  const collected: number[] = []
  for await (const v of [10, 20]) {
    collected.push(v)
  }
  let caughtMsg = ""
  try {
    throw { code: 404, msg: "not-found" }
  } catch ({ code, msg }: any) {
    caughtMsg = `${code}:${msg}`
  }
  results.push(`ctrl=${a},${b}|${rx},${ry}|${pairs}|${labelSum}|${collected.join("+")}|${caughtMsg}`)

  // 7. Compound bitwise/power assigns, 0b/0o/BigInt, parseInt/parseFloat, String.raw, optional chain short-circuit
  let n = 3
  n **= 2
  let bits = 1
  bits |= 4
  bits <<= 1
  const numSum = 0b1010 + 0o10 + 2n
  const pInt = parseInt("42px")
  const pFloat = parseFloat("3.5rem")
  const rawStr = String.raw`A-${1}-B`
  const maybeNull: any = null
  const optShort = maybeNull?.profile.name.toUpperCase()
  const boundFn = ((x: number, y: number) => x + y).bind(null, 10)
  results.push(`ops=${n}/${bits}/${numSum}/${pInt}/${pFloat}/${rawStr}/${optShort === undefined || optShort === null}/${boundFn(5)}/${typeof globalThis}`)
}

const InnerView = memo(function InnerView() {
  const id = useId()
  const [selected, setSelected] = useState<
    string | null
  >("alpha")
  const onPick = useCallback<(val: string) => void>((val) => {
    setSelected(val)
  }, [])
  const summary = useMemo(() => results.join(" ; "), [])

  return (
    <VStack
      {/* JSX comment inside opening tag */}
      spacing={8}
    >
      <Text>设置 > 通用 &amp; &quot;OK&quot;</Text>
      <Text>{summary}</Text>
      <Text>{`sel=${selected ?? "none"}:${id.length > 0}`}</Text>
      <Picker<string> title="模式" value={selected ?? "alpha"} onChanged={onPick} options={["alpha", "beta"]} />
      <Button title="Done" action={() => onPick("beta")} />
    </VStack>
  )
})

async function main() {
  await runChecks()
  Navigation.present(<InnerView />)
}
await main()
''';

      final pkg = GbMiniAppPackage(
        id: 'ts-torture',
        name: 'TS Torture',
        subtitle: 'Syntax compatibility',
        initialPage: 'home',
        pages: const {},
        runtimeKind: GbMiniAppRuntimeKind.scripting,
        entryFile: 'index.tsx',
        files: {
          'types.ts': typesTs,
          'helper.ts': helperTs,
          'index.tsx': mainTsx,
        },
      );
      final bridge = MiniAppHostBridge(package: pkg, persistKv: false);
      final engine = ScriptingEngine(
        files: pkg.files,
        entryFile: 'index.tsx',
        hostBindingsBuilder: bridge.buildBindings,
      );
      addTearDown(() {
        engine.dispose();
        bridge.dispose();
      });

      await engine.start();
      expect(engine.lastError, isNull);
      final tree = engine.renderResolvedTree();
      expect(tree, isNotNull);
      final texts = _collectVNodeTexts(tree!);

      expect(texts.any((t) => t.contains('设置 > 通用 & "OK"')), isTrue);
      final summaryLine = texts.firstWhere((t) => t.contains('sum='));
      expect(summaryLine, contains('sum=A:Untitled:6'));
      expect(summaryLine, contains('gen=ok'));
      expect(summaryLine, contains('agen=async-ok'));
      expect(summaryLine, contains('pred=true'));
      expect(summaryLine, contains('pasync=15'));
      expect(summaryLine, contains('ovl=#9/AB'));
      expect(summaryLine, contains('cast=42'));
      expect(summaryLine, contains('kw=value-named-type'));
      expect(summaryLine, contains('nn=CAKE:i1'));
      expect(summaryLine, contains('asi=true'));
      expect(summaryLine, contains('as=yes/nil/fb/dark/true'));
      expect(summaryLine, contains('cls=B:true:60:40'));
      expect(summaryLine, contains('ctrl=2,1|9,8|2|2|10+20|404:not-found'));
      expect(summaryLine, contains('ops=9/10/20/42/3.5/A-1-B/true/15/object'));
      expect(texts.any((t) => t == 'sel=alpha:true'), isTrue);
    });

    test('Arrow function syntax errors report exact inner line instead of fake missing ")"', () {
      const brokenSrc = '''
const handler = (a: number, b: string) => {
  const ok = a + 1
  const bad = [1, 2
  return bad
}
''';
      expect(
        () => ScriptingParser.parse(brokenSrc),
        throwsA(
          isA<ScriptingSyntaxError>()
              .having((e) => e.line, 'line', greaterThanOrEqualTo(3))
              .having((e) => e.message, 'message', isNot(contains('")"'))),
        ),
      );
    });

    test('Real loopback WebSocket connects, sends, echoes, and closes cleanly', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.listen((req) async {
        if (WebSocketTransformer.isUpgradeRequest(req)) {
          final socket = await WebSocketTransformer.upgrade(req);
          socket.listen((data) {
            socket.add('echo:$data');
          });
        } else {
          req.response.statusCode = 404;
          await req.response.close();
        }
      });

      final pkg = GbMiniAppPackage(
        id: 'ws-loopback',
        name: 'WS Loopback',
        subtitle: 'WebSocket test',
        initialPage: 'home',
        pages: const {},
        runtimeKind: GbMiniAppRuntimeKind.scripting,
        entryFile: 'index.tsx',
        files: {
          'index.tsx': '''
import { Navigation, Text, useState, useEffect } from "scripting"

function WsApp() {
  const [reply, setReply] = useState("waiting")
  const [closedState, setClosedState] = useState(-1)
  useEffect(() => {
    const ws = new WebSocket("ws://127.0.0.1:${server.port}")
    ws.onopen = () => {
      ws.send("ping-grassbag")
    }
    ws.onmessage = (ev: any) => {
      setReply(ev.data)
      ws.close(1000, "done")
    }
    ws.onclose = () => {
      setClosedState(ws.readyState)
    }
  }, [])
  return <Text>{reply + "|" + closedState}</Text>
}

Navigation.present(<WsApp />)
''',
        },
      );
      await GbMiniAppPermissionManager.instance.setGrant(
        pkg.id,
        GbMiniAppPermission.network,
        GbPermissionGrant.granted,
      );
      final bridge = MiniAppHostBridge(package: pkg, persistKv: false);
      final engine = ScriptingEngine(
        files: pkg.files,
        entryFile: 'index.tsx',
        hostBindingsBuilder: bridge.buildBindings,
      );
      addTearDown(() {
        engine.dispose();
        bridge.dispose();
      });

      await engine.start();
      expect(engine.lastError, isNull);
      engine.renderResolvedTree();

      final deadline = DateTime.now().add(const Duration(seconds: 4));
      String latest = '';
      while (DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 40));
        final tree = engine.renderResolvedTree();
        if (tree != null) {
          latest = _collectVNodeTexts(tree).join();
          if (latest == 'echo:ping-grassbag|3') break;
        }
      }
      expect(latest, 'echo:ping-grassbag|3');
    });

    test('Cross-platform Calendar ICS, Contacts vCard, Device metadata, and location permission detection', () async {
      const src = '''
import { Navigation, Text, Calendar, Contacts, Device, Location, AudioPlayer } from "scripting"

let output = ""
async function main() {
  const ev = await Calendar.createEvent({
    title: "Release Sync",
    location: "Room 42",
    notes: "Review multi-platform build",
    startDate: "2026-12-12T10:00:00Z",
    endDate: "2026-12-12T11:00:00Z",
  })
  const ics = await Calendar.exportICS(ev.id)
  const contact = await Contacts.add({
    firstName: "Ada",
    lastName: "Lovelace",
    phone: "+1-555-0100",
    email: "ada@example.com",
  })
  const vcf = await Contacts.exportVCard(contact.id)
  output = [
    ics.includes("BEGIN:VCALENDAR") && ics.includes("SUMMARY:Release Sync"),
    vcf.includes("BEGIN:VCARD") && vcf.includes("EMAIL:ada@example.com"),
    typeof Device.isDesktop === "boolean" && typeof Device.isMobile === "boolean",
    typeof Device.orientation === "string" && Device.locale.length > 0,
    typeof Location.requestCurrent === "function",
    typeof AudioPlayer.play === "function" && typeof AudioPlayer.setVolume === "function",
  ].join(",")
  Navigation.present(<Text>{output}</Text>)
}
await main()
''';

      final pkg = GbMiniAppPackage(
        id: 'xplat-apis',
        name: 'Cross-Platform APIs',
        subtitle: 'ICS / vCard / Device / Location',
        initialPage: 'home',
        pages: const {},
        runtimeKind: GbMiniAppRuntimeKind.scripting,
        entryFile: 'index.tsx',
        files: {'index.tsx': src},
      );
      final detected = GbMiniAppPermissionManager.detectPermissions(pkg);
      expect(detected, contains(GbMiniAppPermission.location));
      await GbMiniAppPermissionManager.instance.setGrant(
        pkg.id,
        GbMiniAppPermission.location,
        GbPermissionGrant.granted,
      );

      final bridge = MiniAppHostBridge(package: pkg, persistKv: false);
      final engine = ScriptingEngine(
        files: pkg.files,
        entryFile: 'index.tsx',
        hostBindingsBuilder: bridge.buildBindings,
      );
      addTearDown(() {
        engine.dispose();
        bridge.dispose();
      });

      await engine.start();
      expect(engine.lastError, isNull);
      final tree = engine.renderResolvedTree();
      expect(tree, isNotNull);
      expect(_collectVNodeTexts(tree!), contains('true,true,true,true,true,true'));
    });

    test('App controller queues incoming .scripting archive without installing or launching',
        () async {
      final zipBytes = _buildDeflateZip({
        'WeatherNote/script.json': Uint8List.fromList(
          utf8.encode(jsonEncode({'name': 'WeatherNote', 'description': 'Incoming package test'})),
        ),
        'WeatherNote/index.tsx': Uint8List.fromList(
          utf8.encode('import { Navigation, Text } from "scripting"\nNavigation.present(<Text>Hello Incoming</Text>)'),
        ),
      });

      final ctrl = GrassBagController();
      addTearDown(ctrl.dispose);

      await ctrl.handleIncomingScriptingImport(
        IncomingScriptingPayload(
          kind: 'file',
          name: 'WeatherNote.scripting',
          bytes: zipBytes,
        ),
      );
      expect(ctrl.state.pendingMiniAppImports.single.name, 'WeatherNote.scripting');
      expect(ctrl.takeIncomingMiniApp()?.bytes, zipBytes);
      expect(ctrl.state.pendingMiniAppImports, isEmpty);
      expect(ctrl.state.pendingLaunchMiniApp, isNull);
    });

    testWidgets('<WebView url="..." /> renders cleanly without exceptions', (tester) async {
      final pkg = GbMiniAppPackage(
        id: 'webview-url-test',
        name: 'WebView URL Test',
        subtitle: 'Direct URL mode',
        initialPage: 'home',
        pages: const {},
        runtimeKind: GbMiniAppRuntimeKind.scripting,
        entryFile: 'index.tsx',
        files: {
          'index.tsx': '''
import { Navigation, VStack, Text, WebView } from "scripting"

Navigation.present(
  <VStack spacing={8}>
    <Text>WebView Header</Text>
    <WebView url="https://example.com/docs" height={240} />
  </VStack>
)
''',
        },
      );

      await tester.pumpWidget(_wrapApp(GbMiniAppHostRunner(package: pkg)));
      await tester.pumpAndSettle();

      expect(find.text('WebView Header'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  });
}

/// Builds a real PKZIP archive using DEFLATE (method 8) compression — identical to macOS Finder / iOS Scripting zips.
Uint8List _buildDeflateZip(Map<String, Uint8List> files) {
  final out = BytesBuilder();
  final central = BytesBuilder();
  final rawDeflate = ZLibCodec(raw: true);
  var count = 0;

  int crc32(Uint8List data) {
    var crc = 0xFFFFFFFF;
    for (final b in data) {
      crc ^= b;
      for (var i = 0; i < 8; i++) {
        crc = (crc & 1) != 0 ? (crc >>> 1) ^ 0xEDB88320 : (crc >>> 1);
      }
    }
    return (~crc) & 0xFFFFFFFF;
  }

  void addU16(BytesBuilder b, int v) => b.add([v & 0xFF, (v >> 8) & 0xFF]);
  void addU32(BytesBuilder b, int v) =>
      b.add([v & 0xFF, (v >> 8) & 0xFF, (v >> 16) & 0xFF, (v >> 24) & 0xFF]);

  for (final e in files.entries) {
    final nameBytes = utf8.encode(e.key);
    final raw = e.value;
    final comp = Uint8List.fromList(rawDeflate.encode(raw));
    final crc = crc32(raw);
    final offset = out.length;

    // Local file header (method 8 = DEFLATE, UTF-8 flag 0x0800)
    addU32(out, 0x04034B50);
    addU16(out, 20);
    addU16(out, 0x0800);
    addU16(out, 8);
    addU16(out, 0);
    addU16(out, 0);
    addU32(out, crc);
    addU32(out, comp.length);
    addU32(out, raw.length);
    addU16(out, nameBytes.length);
    addU16(out, 0);
    out.add(nameBytes);
    out.add(comp);

    // Central directory entry
    addU32(central, 0x02014B50);
    addU16(central, 20);
    addU16(central, 20);
    addU16(central, 0x0800);
    addU16(central, 8);
    addU16(central, 0);
    addU16(central, 0);
    addU32(central, crc);
    addU32(central, comp.length);
    addU32(central, raw.length);
    addU16(central, nameBytes.length);
    addU16(central, 0);
    addU16(central, 0);
    addU16(central, 0);
    addU16(central, 0);
    addU32(central, 0);
    addU32(central, offset);
    central.add(nameBytes);
    count++;
  }

  final cdOffset = out.length;
  final cdBytes = central.toBytes();
  out.add(cdBytes);

  // End of Central Directory
  addU32(out, 0x06054B50);
  addU16(out, 0);
  addU16(out, 0);
  addU16(out, count);
  addU16(out, count);
  addU32(out, cdBytes.length);
  addU32(out, cdOffset);
  addU16(out, 0);

  return out.toBytes();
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
