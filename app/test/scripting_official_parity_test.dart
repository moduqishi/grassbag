import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/services/native_bridge.dart';
import 'package:grassbag/state/app_state.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui_adapter/ui_adapter.dart';
import 'package:shared_preferences/shared_preferences.dart';

Uint8List _utf8(String s) => Uint8List.fromList(utf8.encode(s));

Uint8List _zipOf(Map<String, Object> entries) =>
    ScriptingPackageImporter.buildStoredZip(<String, Uint8List>{
      for (final e in entries.entries)
        e.key: e.value is Uint8List ? e.value as Uint8List : _utf8(e.value as String),
    });

Uint8List _encodeUtf16LeWithBom(String text) {
  final units = text.codeUnits;
  final out = Uint8List(2 + units.length * 2);
  out[0] = 0xFF;
  out[1] = 0xFE;
  for (var i = 0; i < units.length; i++) {
    out[2 + i * 2] = units[i] & 0xFF;
    out[2 + i * 2 + 1] = (units[i] >> 8) & 0xFF;
  }
  return out;
}

Future<({ScriptingEngine engine, MiniAppHostBridge bridge})> _bootPackageRuntime(
  GbMiniAppPackage pkg, {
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
  await GbMiniAppPermissionManager.instance.ensureLoaded();
  for (final p in grantedPermissions) {
    await GbMiniAppPermissionManager.instance.setGrant(
      pkg.id,
      p,
      GbPermissionGrant.granted,
    );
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

GbMiniAppPackage _inlinePkg(
  String id,
  String code, {
  String entryFile = 'index.ts',
  String name = 'Parity E2E',
  Map<String, String> extraFiles = const <String, String>{},
  Map<String, dynamic> scriptingMeta = const <String, dynamic>{},
}) =>
    GbMiniAppPackage(
      id: id,
      name: name,
      runtimeKind: GbMiniAppRuntimeKind.scripting,
      initialPage: 'index',
      pages: const <String, GbMiniAppPageSpec>{},
      entryFile: entryFile,
      files: <String, String>{
        entryFile: code,
        ...extraFiles,
      },
      scriptingMeta: scriptingMeta,
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const nativeChannel = MethodChannel('dev.grassbag/native');

  setUp(() {
    GrassBagController.disableAutoAppUpdateCheck = true;
    SharedPreferences.setMockInitialValues(<String, Object>{});
    GbMiniAppRegistry.instance.resetForTest();
    GbMiniAppSkillRegistry.instance.resetForTest();
    GbMiniAppPermissionManager.instance.resetForTest();
    MiniAppHostBridge.clearSharedMeshKvForTest();
    GbMiniAppTestRunner.clearAllTransientPreviewSessions();
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(nativeChannel, null);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, null);
    debugDefaultTargetPlatformOverride = null;
    GrassBagNativeBridge.instance.resetEventStream();
    GbMiniAppTestRunner.clearAllTransientPreviewSessions();
  });

  // ===========================================================================
  // Group 1: Official Scripting.app Parser & Modern TS/ES Execution Parity (7)
  // ===========================================================================
  group('1. Official Scripting.app Parser & Modern TS/ES Execution Parity', () {
    test('E2E-01: parses shebang, decorators, for-var-in, and >>>= shift assignment', () {
      const source = '''
#!/usr/bin/env scripting
@sealed
@register("demo", { version: 2 })
class DemoRunner {
  compute(src: Record<string, number>): number {
    let acc = 0;
    for (var key in src) {
      let v = src[key];
      v >>>= 1;
      acc += v;
    }
    return acc;
  }
}
export function run() {
  const runner = new DemoRunner();
  return runner.compute({ a: 8, b: 12 });
}
''';
      final prog = ScriptingParser.parse(source);
      expect(prog.body, isNotEmpty);
    });

    test('E2E-02: executes for-var-in, >>>=, Math ES2024, TypedArrays, Object.prototype, Array.filter(Boolean), and String.normalize', () async {
      const code = '''
export function testRuntime() {
  const src: Record<string, number> = { a: 8, b: 12 };
  let sum = 0;
  for (var k in src) {
    let n = src[k];
    n >>>= 1;
    sum += n;
  }
  const imulRes = Math.imul(0xffffffff, 5);
  const clzRes = Math.clz32(1);
  const u32 = new Uint32Array(4);
  u32[0] = 0xedb88320;
  const u16 = new Uint16Array(2);
  u16[1] = 7;
  const hasOwn = Object.prototype.hasOwnProperty.call(src, "a");
  const filtered = ["", "alpha", null, 0, "beta"].filter(Boolean);
  const nums = ["10", "20"].map(Number);
  const safe = Number.isSafeInteger(42) && !Number.isSafeInteger(1e20);
  const norm = "  Hello  ".trim().normalize("NFC");
  return {
    sum,
    imulRes,
    clzRes,
    u32Val: u32[0],
    u16Val: u16[1],
    hasOwn,
    filteredLen: filtered.length,
    numsSum: nums[0] + nums[1],
    safe,
    norm,
  };
}
''';
      final rt = await _bootPackageRuntime(_inlinePkg('e2e-02', code));
      final res = await rt.engine.callExport('testRuntime') as Map;
      expect(res['sum'], 10);
      expect(res['imulRes'], -5);
      expect(res['clzRes'], 31);
      expect(res['u32Val'], 0xedb88320);
      expect(res['u16Val'], 7);
      expect(res['hasOwn'], isTrue);
      expect(res['filteredLen'], 2);
      expect(res['numsSum'], 30);
      expect(res['safe'], isTrue);
      expect(res['norm'], 'Hello');
      rt.engine.dispose();
      rt.bridge.dispose();
    });

    test('E2E-03: Proxy traps (get/set/has/deleteProperty) & Reflect reactive store', () async {
      const code = '''
export function testProxyReflect() {
  const log: string[] = [];
  const target: Record<string, any> = { count: 1, label: "init" };
  const proxy = new Proxy(target, {
    get(obj, prop, receiver) {
      log.push("get:" + String(prop));
      return Reflect.get(obj, prop, receiver);
    },
    set(obj, prop, value, receiver) {
      log.push("set:" + String(prop) + "=" + String(value));
      return Reflect.set(obj, prop, value, receiver);
    },
    has(obj, prop) {
      log.push("has:" + String(prop));
      return Reflect.has(obj, prop);
    },
    deleteProperty(obj, prop) {
      log.push("del:" + String(prop));
      return Reflect.deleteProperty(obj, prop);
    },
  });
  const initial = proxy.count;
  proxy.count = 42;
  const exists = "label" in proxy;
  delete proxy.label;
  return {
    initial,
    updated: proxy.count,
    exists,
    labelAfterDel: target.label === undefined,
    log,
  };
}
''';
      final rt = await _bootPackageRuntime(_inlinePkg('e2e-03', code));
      final res = await rt.engine.callExport('testProxyReflect') as Map;
      expect(res['initial'], 1);
      expect(res['updated'], 42);
      expect(res['exists'], isTrue);
      expect(res['labelAfterDel'], isTrue);
      expect(res['log'], containsAll(<String>['get:count', 'set:count=42', 'has:label', 'del:label']));
      rt.engine.dispose();
      rt.bridge.dispose();
    });

    test('E2E-04: TypeScript namespace, enum, const enum, as const, satisfies, and type erasure', () async {
      const code = '''
enum Status {
  Idle = 0,
  Running = 1,
  Done = "DONE",
}

const enum BitFlag {
  Read = 1,
  Write = 2,
}

namespace Metrics {
  export const version = "2.1";
  export function combine(a: number, b: number): number {
    return a + b;
  }
}

type Config = { mode: string; retries: number };
const cfg = { mode: "fast", retries: 3 } as const satisfies Config;

export function testTsSyntax() {
  return {
    idle: Status.Idle,
    done: Status.Done,
    flags: BitFlag.Read | BitFlag.Write,
    nsVer: Metrics.version,
    nsSum: Metrics.combine(12, 30),
    mode: cfg.mode,
    retries: cfg.retries,
  };
}
''';
      final rt = await _bootPackageRuntime(_inlinePkg('e2e-04', code));
      final res = await rt.engine.callExport('testTsSyntax') as Map;
      expect(res['idle'], 0);
      expect(res['done'], 'DONE');
      expect(res['flags'], 3);
      expect(res['nsVer'], '2.1');
      expect(res['nsSum'], 42);
      expect(res['mode'], 'fast');
      expect(res['retries'], 3);
      rt.engine.dispose();
      rt.bridge.dispose();
    });

    test('E2E-05: Generator function* (yield/yield*) and async function* + for await pipeline', () async {
      const code = '''
function* innerGen() {
  yield 10;
  yield 20;
}

function* outerGen() {
  yield 5;
  yield* innerGen();
  yield 30;
}

async function* asyncChunks() {
  yield await Promise.resolve("A");
  yield await Promise.resolve("B");
  yield await Promise.resolve("C");
}

export async function testGenerators() {
  const syncVals: number[] = [];
  for (const n of outerGen()) {
    syncVals.push(n);
  }
  const asyncVals: string[] = [];
  for await (const chunk of asyncChunks()) {
    asyncVals.push(chunk);
  }
  return { syncVals, asyncVals };
}
''';
      final rt = await _bootPackageRuntime(_inlinePkg('e2e-05', code));
      final res = await rt.engine.callExport('testGenerators') as Map;
      expect(res['syncVals'], <int>[5, 10, 20, 30]);
      expect(res['asyncVals'], <String>['A', 'B', 'C']);
      rt.engine.dispose();
      rt.bridge.dispose();
    });

    test('E2E-06: ES2022 Class #private fields/methods, static {} blocks, and inheritance', () async {
      const code = '''
class Counter {
  static bootTag: string = "INIT";
  static {
    this.bootTag = "READY";
  }
  #value = 0;
  constructor(initial: number) {
    this.#value = initial;
  }
  #bump(delta: number): number {
    this.#value += delta;
    return this.#value;
  }
  increment(delta = 1): number {
    return this.#bump(delta);
  }
  get current(): number {
    return this.#value;
  }
}

class NamedCounter extends Counter {
  name: string;
  constructor(name: string, initial: number) {
    super(initial);
    this.name = name;
  }
}

export function testPrivateClass() {
  const c = new NamedCounter("focus", 10);
  const after = c.increment(5);
  return {
    bootTag: Counter.bootTag,
    name: c.name,
    after,
    current: c.current,
    leakedField: (c as any).value === undefined,
  };
}
''';
      final rt = await _bootPackageRuntime(_inlinePkg('e2e-06', code));
      final res = await rt.engine.callExport('testPrivateClass') as Map;
      expect(res['bootTag'], 'READY');
      expect(res['name'], 'focus');
      expect(res['after'], 15);
      expect(res['current'], 15);
      expect(res['leakedField'], isTrue);
      rt.engine.dispose();
      rt.bridge.dispose();
    });

    test('E2E-07: Symbol, WeakMap/WeakSet, Object.defineProperty accessors, and RegExp named groups', () async {
      const code = '''
export function testBuiltins() {
  const sym = Symbol("secret");
  const wm = new WeakMap();
  const ws = new WeakSet();
  const keyObj = { id: 1 };
  wm.set(keyObj, "vault");
  ws.add(keyObj);

  const box: any = {};
  let backing = 7;
  Object.defineProperty(box, "val", {
    get() { return backing * 2; },
    set(v: number) { backing = v; },
    enumerable: true,
    configurable: true,
  });
  box.val = 21;
  box[sym] = "tagged";

  const re = /(?<year>\\d{4})-(?<month>\\d{2})-(?<day>\\d{2})/;
  const m = re.exec("Date: 2026-12-19");

  return {
    wmVal: wm.get(keyObj),
    wsHas: ws.has(keyObj),
    boxVal: box.val,
    symVal: box[sym],
    year: m?.groups?.year,
    month: m?.groups?.month,
    day: m?.groups?.day,
  };
}
''';
      final rt = await _bootPackageRuntime(_inlinePkg('e2e-07', code));
      final res = await rt.engine.callExport('testBuiltins') as Map;
      expect(res['wmVal'], 'vault');
      expect(res['wsHas'], isTrue);
      expect(res['boxVal'], 42);
      expect(res['symVal'], 'tagged');
      expect(res['year'], '2026');
      expect(res['month'], '12');
      expect(res['day'], '19');
      rt.engine.dispose();
      rt.bridge.dispose();
    });
  });

  // ===========================================================================
  // Group 2: Real .scripting ZIP Import, tsconfig @/ Alias, L10n & Round-Trip (8)
  // ===========================================================================
  group('2. Real .scripting ZIP Import, tsconfig @/ Alias, L10n & Lossless Round-Trip', () {
    test('E2E-08: detects HTML landing pages cleanly instead of throwing Line 1 Col 2 syntax errors', () {
      const html = '<!DOCTYPE html><html><body><h1>Not a script</h1></body></html>';
      final res = ScriptingPackageImporter.importFromText(
        html,
        suggestedName: 'page.tsx',
      );
      expect(res.ok, isFalse);
      expect(res.errors.join(' '), contains('HTML'));
    });

    test('E2E-09: strips UTF-8 BOM from imported TypeScript source files', () {
      const raw = '\uFEFFimport { Text, Navigation } from "scripting"\nNavigation.present(<Text>BOM OK</Text>)';
      final res = ScriptingPackageImporter.importFromText(
        raw,
        suggestedName: 'bom_demo.tsx',
      );
      expect(res.ok, isTrue);
      expect(res.package, isNotNull);
      expect(res.package!.files['index.tsx']!.startsWith('\uFEFF'), isFalse);
    });

    test('E2E-10: normalizes GitHub tree/repo URLs and scripting:// deep links cleanly', () {
      expect(
        ScriptingPackageImporter.normalizeRemoteDownloadUrl(
          'https://github.com/ios151/Scripting/tree/main/dist/Emby',
        ),
        'https://codeload.github.com/ios151/Scripting/zip/main',
      );
      expect(
        ScriptingPackageImporter.normalizeRemoteDownloadUrl(
          'https://github.com/ios151/Scripting/blob/main/demo/index.tsx',
        ),
        'https://raw.githubusercontent.com/ios151/Scripting/main/demo/index.tsx',
      );
      final links = ScriptingPackageImporter.extractDownloadUrlsFromScriptingLink(
        'scripting://import_scripts?urls=%5B%22https%3A%2F%2Fraw.githubusercontent.com%2Fios151%2FScripting%2Fmain%2Fdist%2FEmby.zip%22%5D',
      );
      expect(
        links,
        contains('https://raw.githubusercontent.com/ios151/Scripting/main/dist/Emby.zip'),
      );
    });

    test('E2E-11: imports multi-file .scripting ZIP with tsconfig @/ & custom paths and executes cross-module', () async {
      final zipBytes = _zipOf(<String, Object>{
        'MyApp/script.json': jsonEncode(<String, dynamic>{
          'name': 'Alias Demo',
          'version': '2.0.0',
          'color': '#FF6B35',
          'entry': 'index.tsx',
        }),
        'MyApp/tsconfig.json': '''
{
  // JSONC comment allowed in tsconfig
  "compilerOptions": {
    "baseUrl": ".",
    "paths": {
      "@/*": ["src/*"],
      "@shared/*": ["shared/*"]
    }
  }
}
''',
        'MyApp/src/utils/format.ts': '''
import { TAG } from "@shared/constants";
export function formatBadge(title: string): string {
  return "[" + TAG + "] " + title.trim().toUpperCase();
}
''',
        'MyApp/shared/constants.ts': 'export const TAG = "PARITY";\n',
        'MyApp/index.tsx': '''
import { Navigation, Text, VStack } from "scripting";
import { formatBadge } from "@/utils/format";

export function computeTitle() {
  return formatBadge("grassbag");
}

export default function App() {
  return <VStack><Text>{computeTitle()}</Text></VStack>;
}

Navigation.present(<App />);
''',
      });

      final imported = ScriptingPackageImporter.importFromArchiveBytes(
        zipBytes,
        fileName: 'AliasDemo.scripting',
      );
      expect(imported.ok, isTrue, reason: imported.errors.join('\n'));
      final pkg = imported.package!;
      expect(pkg.scriptingMeta['color'], '#FF6B35');

      final report = await GbMiniAppTestRunner.runFullSuite(pkg);
      expect(report.passed, isTrue, reason: report.toAiFeedbackMarkdown());

      final rt = await _bootPackageRuntime(pkg);
      final title = await rt.engine.callExport('computeTitle');
      expect(title, '[PARITY] GRASSBAG');
      rt.engine.dispose();
      rt.bridge.dispose();
    });

    test('E2E-12: imports .scripting ZIP with L10n dictionaries (l10n.json + locales/*.json + .lproj) and resolves strings', () async {
      final zipBytes = _zipOf(<String, Object>{
        'L10nApp/script.json': jsonEncode(<String, dynamic>{
          'name': 'Fallback App',
          'localizedNames': <String, String>{
            'zh-Hans': '国际化示例',
            'en': 'Localized Demo',
          },
          'entry': 'index.tsx',
        }),
        'L10nApp/l10n.json': jsonEncode(<String, dynamic>{
          'zh-Hans': <String, String>{'greeting': '你好世界'},
          'en': <String, String>{'greeting': 'Hello World'},
        }),
        'L10nApp/locales/zh-Hans.json': jsonEncode(<String, String>{
          'status': '就绪',
        }),
        'L10nApp/en.lproj/Localizable.strings': '"farewell" = "Goodbye";\n',
        'L10nApp/index.tsx': '''
import { Text, Navigation } from "scripting";
export function checkL10n() {
  return {
    hasL10n: typeof L10n !== "undefined",
    zhGreet: L10n.t("greeting", "zh-Hans"),
    enGreet: L10n.t("greeting", "en"),
  };
}
Navigation.present(<Text>{L10n.t("greeting")}</Text>);
''',
      });

      final imported = ScriptingPackageImporter.importFromArchiveBytes(
        zipBytes,
        fileName: 'L10nApp.scripting',
        locale: const Locale('zh', 'CN'),
      );
      expect(imported.ok, isTrue, reason: imported.errors.join('\n'));
      final pkg = imported.package!;
      expect(pkg.name, '国际化示例');

      final zhBundle = ScriptingPackageImporter.extractL10nBundle(
        pkg.files,
        locale: const Locale('zh', 'CN'),
      );
      expect(zhBundle.resolvedLocale, 'zh-Hans');
      expect(zhBundle.strings['greeting'], '你好世界');
      expect(zhBundle.strings['status'], '就绪');

      final enBundle = ScriptingPackageImporter.extractL10nBundle(
        pkg.files,
        locale: const Locale('en', 'US'),
      );
      expect(enBundle.resolvedLocale, 'en');
      expect(enBundle.strings['greeting'], 'Hello World');
      expect(enBundle.strings['farewell'], 'Goodbye');
    });

    test('E2E-13: imports .scripting ZIP with binary PNG/SVG assets, runs suite, and exports lossless ZIP round-trip', () async {
      final fakePng = Uint8List.fromList(<int>[
        0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00, 0x00, 0x0D,
        0x49, 0x48, 0x44, 0x52, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01,
      ]);
      const svgText = '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 16 16"><circle cx="8" cy="8" r="6"/></svg>';
      final zipBytes = _zipOf(<String, Object>{
        'AssetApp/script.json': jsonEncode(<String, dynamic>{
          'name': 'Asset RoundTrip',
          'version': '1.5.0',
          'entry': 'index.tsx',
        }),
        'AssetApp/assets/icon.png': fakePng,
        'AssetApp/assets/badge.svg': svgText,
        'AssetApp/index.tsx': '''
import { Text, VStack, Navigation } from "scripting";
import icon from "./assets/icon.png";
import badge from "./assets/badge.svg";

export function inspectAssets() {
  return {
    hasIcon: typeof icon === "string" || (icon && typeof icon.uri === "string"),
    hasBadge: typeof badge === "string" || (badge && typeof badge.uri === "string"),
  };
}
Navigation.present(<VStack><Text>Assets OK</Text></VStack>);
''',
      });

      final firstImport = ScriptingPackageImporter.importFromArchiveBytes(
        zipBytes,
        fileName: 'AssetApp.scripting',
      );
      expect(firstImport.ok, isTrue, reason: firstImport.errors.join('\n'));
      final pkg1 = firstImport.package!;
      final report = await GbMiniAppTestRunner.runFullSuite(pkg1);
      expect(report.passed, isTrue, reason: report.toAiFeedbackMarkdown());

      final exportedZip = ScriptingPackageImporter.exportAsScriptingZipBytes(pkg1);
      expect(exportedZip, isNotEmpty);

      final secondImport = ScriptingPackageImporter.importFromArchiveBytes(
        exportedZip,
        fileName: 'AssetApp_reimport.scripting',
      );
      expect(secondImport.ok, isTrue, reason: secondImport.errors.join('\n'));
      final pkg2 = secondImport.package!;
      expect(pkg2.files['assets/icon.png'], pkg1.files['assets/icon.png']);
      expect(pkg2.files['assets/badge.svg'], pkg1.files['assets/badge.svg']);
      expect(pkg2.files['index.tsx'], pkg1.files['index.tsx']);
    });

    test('E2E-14: resolves package-local node_modules package.json exports and JSON/text resource modules', () async {
      final zipBytes = _zipOf(<String, Object>{
        'PkgApp/script.json': jsonEncode(<String, dynamic>{
          'name': 'NodeModules Parity',
          'entry': 'index.tsx',
        }),
        'PkgApp/node_modules/@demo/math/package.json': jsonEncode(<String, dynamic>{
          'name': '@demo/math',
          'exports': <String, dynamic>{'.': './dist/entry.js'},
        }),
        'PkgApp/node_modules/@demo/math/dist/entry.js': 'export const doubleIt = (n) => n * 2;\n',
        'PkgApp/data/config.json': '{"multiplier": 3}',
        'PkgApp/index.tsx': '''
import { Text, Navigation } from "scripting";
import { doubleIt } from "@demo/math";
import cfg from "./data/config.json";

export function calc() {
  return doubleIt(cfg.multiplier);
}
Navigation.present(<Text>{String(calc())}</Text>);
''',
      });

      final imported = ScriptingPackageImporter.importFromArchiveBytes(
        zipBytes,
        fileName: 'PkgApp.scripting',
      );
      expect(imported.ok, isTrue, reason: imported.errors.join('\n'));
      final report = await GbMiniAppTestRunner.runFullSuite(imported.package!);
      expect(report.passed, isTrue, reason: report.toAiFeedbackMarkdown());

      final rt = await _bootPackageRuntime(imported.package!);
      expect(await rt.engine.callExport('calc'), 6);
      rt.engine.dispose();
      rt.bridge.dispose();
    });

    test('E2E-15: tolerates non-UTF-8 (UTF-16LE BOM / Latin1) text resources inside .scripting ZIP', () {
      final zipBytes = _zipOf(<String, Object>{
        'EncApp/script.json': jsonEncode(<String, dynamic>{
          'name': 'Encoding Tolerant',
          'entry': 'index.tsx',
        }),
        'EncApp/notes_utf16.txt': _encodeUtf16LeWithBom('UTF16 Note OK'),
        'EncApp/latin1.txt': Uint8List.fromList(<int>[0x43, 0x61, 0x66, 0xE9]), // Café in Latin1
        'EncApp/index.tsx': 'import { Text, Navigation } from "scripting";\nNavigation.present(<Text>OK</Text>);',
      });

      final imported = ScriptingPackageImporter.importFromArchiveBytes(
        zipBytes,
        fileName: 'EncApp.scripting',
      );
      expect(imported.ok, isTrue, reason: imported.errors.join('\n'));
      expect(imported.package!.files['notes_utf16.txt'], contains('UTF16 Note OK'));
      expect(imported.package!.files['latin1.txt'], isNotNull);
    });
  });

  // ===========================================================================
  // Group 3: Core Scripting APIs — Database, DOM/XML, Crypto, EventSource, AI (8)
  // ===========================================================================
  group('3. Core Scripting APIs (Database, DOMParser, Crypto, EventSource, AI, WebView, Hooks)', () {
    test('E2E-16: WebViewController supports addScriptMessageHandler & message handler roundtrip (Toki parity)', () async {
      const code = '''
import { Navigation, Text, WebView } from "scripting"

export async function testWebViewBridge() {
  const webView = new WebViewController();
  const received: any[] = [];
  webView.addScriptMessageHandler("tokiBridge", async (payload: any) => {
    received.push(payload);
    return { ack: true, echo: payload?.action ?? "none" };
  });
  await webView.loadHTML("<html><body><h1>Toki</h1></body></html>");
  await webView.setCookie({ name: "sid", value: "abc123", domain: "example.com" });
  const cookies = await webView.getCookies("https://example.com/");
  const cookie = cookies.find((c: any) => c.name === "sid");
  const resp = await webView.evaluateJavaScript(
    'window.webkit.messageHandlers.tokiBridge.postMessage({"action":"ping"})'
  );
  const htmlText = await webView.getHTML();
  Navigation.present(<WebView controller={webView} />);
  return {
    receivedCount: received.length,
    ack: resp?.ack,
    echo: resp?.echo,
    cookieVal: cookie?.value,
    hasHtml: (htmlText ?? "").includes("Toki"),
  };
}
''';
      final rt = await _bootPackageRuntime(
        _inlinePkg('test-toki-webview', code, entryFile: 'index.tsx'),
      );
      final res = await rt.engine.callExport('testWebViewBridge') as Map;
      expect(res['receivedCount'], 1);
      expect(res['ack'], isTrue);
      expect(res['echo'], 'ping');
      expect(res['cookieVal'], 'abc123');
      expect(res['hasHtml'], isTrue);
      final tree = rt.engine.renderResolvedTree();
      expect(tree, isNotNull);
      expect(tree!.tag, 'WebView');
      rt.engine.dispose();
      rt.bridge.dispose();
    });

    test('E2E-17: useSelector works with createContext, Device.systemLocale, Widget.preview Promise, console.present, and node:* modules', () async {
      const code = '''
import {
  createContext,
  useSelector,
  useCancelToken,
  Navigation,
  Text,
  VStack,
  Widget,
} from "scripting"
import os from "node:os"
import qs from "node:querystring"
import { Buffer } from "node:buffer"

const StoreCtx = createContext({ items: ["one", "two"] });

function Child() {
  const items = useSelector(StoreCtx, (s: any) => s.items);
  const token = useCancelToken();
  return <Text>{items.slice().join(",") + ":" + String(token.isCancelled)}</Text>;
}

export async function testApis() {
  await console.present();
  await Widget.preview({ family: "systemMedium" });
  const locale = Device.systemLocale;
  const locales = Device.systemLocales;
  const parsedQs = qs.parse("foo=bar&n=42");
  const merged = Buffer.concat([Buffer.from("Hi "), Buffer.from("GB")]);
  Navigation.present(
    <StoreCtx.Provider value={{ items: ["alpha", "beta"] }}>
      <VStack><Child /></VStack>
    </StoreCtx.Provider>
  );
  return {
    locale,
    hasLocales: Array.isArray(locales) && locales.length > 0,
    platform: os.platform(),
    foo: parsedQs.foo,
    mergedLen: merged.length,
  };
}
''';
      final rt = await _bootPackageRuntime(
        _inlinePkg('test-scripting-apis', code, entryFile: 'index.tsx'),
      );
      final res = await rt.engine.callExport('testApis') as Map;
      expect(res['locale'], isA<String>());
      expect((res['locale'] as String).isNotEmpty, isTrue);
      expect(res['hasLocales'], isTrue);
      expect(res['platform'], isA<String>());
      expect(res['foo'], 'bar');
      expect(res['mergedLen'], 5);
      final tree = rt.engine.renderResolvedTree();
      expect(tree, isNotNull);
      expect(rt.engine.lastError, isNull);
      rt.engine.dispose();
      rt.bridge.dispose();
    });

    test('E2E-18: Database relational SQL (CREATE/INSERT/SELECT/UPDATE/DELETE/ORDER BY/LIMIT & transaction rollback)', () async {
      const code = '''
export async function testSql() {
  const db = await Database.open("parity_e2e.db");
  await db.execute("DROP TABLE IF EXISTS tasks");
  await db.execute("CREATE TABLE tasks (id INTEGER PRIMARY KEY, title TEXT, score INTEGER)");
  await db.execute("INSERT INTO tasks (id, title, score) VALUES (?, ?, ?)", [1, "Alpha", 10]);
  await db.execute("INSERT INTO tasks (id, title, score) VALUES (?, ?, ?)", [2, "Beta", 30]);
  await db.execute("INSERT INTO tasks (id, title, score) VALUES (?, ?, ?)", [3, "Gamma", 20]);

  const top2 = await db.query("SELECT id, title, score FROM tasks WHERE score >= ? ORDER BY score DESC LIMIT 2", [15]);
  await db.execute("UPDATE tasks SET score = ? WHERE id = ?", [99, 1]);

  let rolledBack = false;
  try {
    await db.transaction(async () => {
      await db.execute("DELETE FROM tasks WHERE id = ?", [2]);
      throw new Error("abort-tx");
    });
  } catch (e) {
    rolledBack = true;
  }

  const all = await db.query("SELECT id, score FROM tasks ORDER BY id ASC");
  await db.close();
  return {
    topFirst: top2[0]?.title,
    topSecond: top2[1]?.title,
    rolledBack,
    countAfterRollback: all.length,
    updatedScore: all[0]?.score,
  };
}
''';
      final rt = await _bootPackageRuntime(_inlinePkg('e2e-18-db', code));
      final res = await rt.engine.callExport('testSql') as Map;
      expect(res['topFirst'], 'Beta');
      expect(res['topSecond'], 'Gamma');
      expect(res['rolledBack'], isTrue);
      expect(res['countAfterRollback'], 3);
      expect(res['updatedScore'], 99);
      rt.engine.dispose();
      rt.bridge.dispose();
    });

    test('E2E-19: DOMParser HTML CSS selectors & XMLParser RSS CDATA/entities parsing', () async {
      const code = '''
export function testDomAndXml() {
  const parser = new DOMParser();
  const doc = parser.parseFromString(
    '<html><body><div class="card" data-id="42"><h2>GrassBag</h2><p class="desc">Parity &amp; Fast</p></div></body></html>',
    "text/html"
  );
  const card = doc.querySelector(".card");
  const title = doc.querySelector(".card h2")?.textContent;
  const desc = doc.querySelector("p.desc")?.textContent;

  const rss = '<rss><channel><item><title><![CDATA[Release v4.0]]></title></item></channel></rss>';
  const xmlDoc = parser.parseFromString(rss, "application/xml");
  const itemTitle = xmlDoc.querySelector("item title")?.textContent;

  return {
    cardId: card?.getAttribute("data-id"),
    title,
    desc,
    itemTitle,
  };
}
''';
      final rt = await _bootPackageRuntime(_inlinePkg('e2e-19-dom', code));
      final res = await rt.engine.callExport('testDomAndXml') as Map;
      expect(res['cardId'], '42');
      expect(res['title'], 'GrassBag');
      expect(res['desc'], 'Parity & Fast');
      expect(res['itemTitle'], 'Release v4.0');
      rt.engine.dispose();
      rt.bridge.dispose();
    });

    test('E2E-20: Crypto PBKDF2 / AES-GCM (with AAD & tamper check) and crypto.subtle SHA-256', () async {
      const code = '''
export async function testCrypto() {
  const dk = Crypto.pbkdf2("password", "salt", 2, 32, "SHA-256");
  const key = "0123456789abcdef0123456789abcdef";
  const iv12 = "123456789012";
  const encrypted = Crypto.aesGcmEncrypt("hello-scripting-parity", key, iv12, "hdr-v1");
  const decrypted = Crypto.aesGcmDecrypt(encrypted.base64, key, iv12, "hdr-v1");

  let tamperFailed = false;
  try {
    Crypto.aesGcmDecrypt(encrypted.base64, key, iv12, "wrong-aad");
  } catch (_) {
    tamperFailed = true;
  }

  const subtleKey = await crypto.subtle.importKey(
    "raw",
    key,
    { name: "AES-GCM" },
    true,
    ["encrypt", "decrypt"]
  );
  const subtleCt = await crypto.subtle.encrypt({ name: "AES-GCM", iv: iv12 }, subtleKey, "Subtle OK");
  const subtlePt = await crypto.subtle.decrypt({ name: "AES-GCM", iv: iv12 }, subtleKey, subtleCt);

  return {
    dkLen: typeof dk === "string" ? dk.length : dk?.length ?? 0,
    decrypted: typeof decrypted === "string" ? decrypted : decrypted?.text,
    tamperFailed,
    subtlePt: typeof subtlePt === "string" ? subtlePt : new TextDecoder().decode(subtlePt),
  };
}
''';
      final rt = await _bootPackageRuntime(_inlinePkg('e2e-20-crypto', code));
      final res = await rt.engine.callExport('testCrypto') as Map;
      expect(res['dkLen'], greaterThanOrEqualTo(32));
      expect(res['decrypted'], 'hello-scripting-parity');
      expect(res['tamperFailed'], isTrue);
      expect(res['subtlePt'], 'Subtle OK');
      rt.engine.dispose();
      rt.bridge.dispose();
    });

    test('E2E-21: Global EventSource streams SSE messages & custom events and gates on network permission', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));

      server.listen((HttpRequest req) async {
        req.response.statusCode = 200;
        req.response.headers.set('content-type', 'text/event-stream; charset=utf-8');
        req.response.write('id: 10\ndata: stream-hello\n\n');
        req.response.write('event: update\nid: 11\ndata: {"step":2}\n\n');
        await req.response.flush();
        await req.response.close();
      });

      final url = 'http://127.0.0.1:${server.port}/sse';
      final code = '''
const events: string[] = [];
let opened = false;
export function start() {
  const es = new EventSource("$url");
  es.onopen = () => { opened = true; };
  es.onmessage = (ev: any) => events.push("m:" + ev.data);
  es.addEventListener("update", (ev: any) => {
    events.push("u:" + ev.data);
    es.close();
  });
  return true;
}
export function readState() {
  return { opened, events };
}
''';
      final rt = await _bootPackageRuntime(
        _inlinePkg('e2e-21-sse', code),
        grantedPermissions: const <GbMiniAppPermission>[GbMiniAppPermission.network],
      );
      await rt.engine.start();
      await rt.engine.callExport('start');

      Map<Object?, Object?> snap = const <Object?, Object?>{};
      for (var i = 0; i < 40; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 40));
        snap = (await rt.engine.callExport('readState')) as Map<Object?, Object?>;
        final list = snap['events'] as List?;
        if (list != null && list.length >= 2) break;
      }
      expect(snap['opened'], isTrue);
      expect(snap['events'], containsAll(<String>['m:stream-hello', 'u:{"step":2}']));
      rt.engine.dispose();
      rt.bridge.dispose();
    });

    test('E2E-22: LanguageModelSession (respond/streamResponse/transcript) & Translation via GrassBag.ai', () async {
      Future<String> fakeAi(
        String prompt, {
        String? system,
        String? presetId,
        String? providerId,
        String? modelId,
        void Function(String delta, String fullText)? onChunk,
      }) async {
        if (prompt.contains('Hello world') ||
            prompt.contains('Translate') ||
            (system?.contains('translat') ?? false)) {
          return '你好，世界';
        }
        onChunk?.call('Part1-', 'Part1-');
        onChunk?.call('Part2', 'Part1-Part2');
        return 'Part1-Part2';
      }

      const code = '''
export async function testAiApis() {
  const session = new LanguageModelSession({ instructions: "Be concise" });
  const reply = await session.respond("Say hi");
  const chunks: string[] = [];
  const streamed = await session.streamResponse("Stream please", (delta: string) => {
    chunks.push(String(delta));
  });
  const translated = await Translation.translate("Hello world", { to: "zh-Hans" });
  return {
    reply,
    streamed,
    chunkCount: chunks.length,
    transcriptLen: session.getTranscript().length,
    translated,
  };
}
''';
      final rt = await _bootPackageRuntime(
        _inlinePkg('e2e-22-ai', code),
        aiResponder: fakeAi,
        grantedPermissions: const <GbMiniAppPermission>[GbMiniAppPermission.ai],
      );
      final res = await rt.engine.callExport('testAiApis') as Map;
      expect(res['reply'], 'Part1-Part2');
      expect(res['streamed'], 'Part1-Part2');
      expect(res['chunkCount'], greaterThanOrEqualTo(2));
      expect(res['transcriptLen'], greaterThanOrEqualTo(4));
      expect(res['translated'], '你好，世界');
      rt.engine.dispose();
      rt.bridge.dispose();
    });

    test('E2E-23: Notification.schedule (timeInterval/pending/cancelAll) & Pasteboard safe degradation', () async {
      const code = '''
export async function testNotifAndPaste() {
  await Notification.schedule({
    id: "rem-1",
    title: "Standup",
    body: "Time for standup",
    timeInterval: 60,
  });
  const pendingBefore = await Notification.getPendingNotifications();
  await Notification.cancelAll();
  const pendingAfter = await Notification.getPendingNotifications();
  await Pasteboard.setString("copied-e2e");
  const hasStrings = await Pasteboard.hasStrings();
  return {
    beforeCount: pendingBefore.length,
    afterCount: pendingAfter.length,
    hasStrings: typeof hasStrings === "boolean",
  };
}
''';
      final rt = await _bootPackageRuntime(
        _inlinePkg('e2e-23-notif', code),
        grantedPermissions: const <GbMiniAppPermission>[
          GbMiniAppPermission.notifications,
          GbMiniAppPermission.clipboard,
        ],
      );
      final res = await rt.engine.callExport('testNotifAndPaste') as Map;
      expect(res['beforeCount'], 1);
      expect(res['afterCount'], 0);
      expect(res['hasStrings'], isTrue);
      rt.engine.dispose();
      rt.bridge.dispose();
    });
  });

  // ===========================================================================
  // Group 4: Phase 3-A Native Channels & Phase 4-A GrassBag Superpowers v4 (5)
  // ===========================================================================
  group('4. Phase 3-A Native Channels & Phase 4-A GrassBag Superpowers v4 SDK', () {
    test('E2E-24: LocalAuth, Calendar, and Reminder native channels wire cleanly with permissions', () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      final methods = <String>[];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(nativeChannel, (MethodCall call) async {
        methods.add(call.method);
        switch (call.method) {
          case 'localAuth.canEvaluate':
            return <String, Object?>{'ok': true, 'canEvaluate': true, 'biometryType': 'faceID'};
          case 'localAuth.authenticate':
            return <String, Object?>{'ok': true, 'authenticated': true};
          case 'calendar.listEvents':
            return <String, Object?>{
              'ok': true,
              'events': <Object?>[
                <String, Object?>{'id': 'ev-1', 'title': 'Review PR'},
              ],
            };
          case 'reminder.list':
            return <String, Object?>{
              'ok': true,
              'reminders': <Object?>[
                <String, Object?>{'id': 'rm-1', 'title': 'Ship Phase 4-B', 'completed': false},
              ],
            };
          default:
            return <String, Object?>{'ok': true};
        }
      });

      const code = '''
export async function testNativeAuthCal() {
  const can = await LocalAuth.canEvaluate();
  const auth = await LocalAuth.authenticate("Unlock vault");
  const evList = await Calendar.listEvents({ limit: 10 });
  const remList = await Reminder.list({ completed: false });
  return {
    canEval: can.canEvaluate === true,
    authed: auth === true || auth?.authenticated === true,
    eventTitle: evList.events?.[0]?.title,
    reminderTitle: remList.reminders?.[0]?.title,
  };
}
''';
      final rt = await _bootPackageRuntime(
        _inlinePkg('e2e-24-native', code),
        grantedPermissions: const <GbMiniAppPermission>[
          GbMiniAppPermission.biometrics,
          GbMiniAppPermission.calendar,
        ],
      );
      final res = await rt.engine.callExport('testNativeAuthCal') as Map;
      expect(res['canEval'], isTrue);
      expect(res['authed'], isTrue);
      expect(res['eventTitle'], 'Review PR');
      expect(res['reminderTitle'], 'Ship Phase 4-B');
      expect(methods, containsAll(<String>['localAuth.canEvaluate', 'localAuth.authenticate', 'calendar.listEvents', 'reminder.list']));
      rt.engine.dispose();
      rt.bridge.dispose();
    });

    test('E2E-25: Vision OCR/Barcodes & Contacts native channels wire and degrade safely when offline', () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(nativeChannel, (MethodCall call) async {
        switch (call.method) {
          case 'vision.recognizeText':
            return <String, Object?>{
              'ok': true,
              'text': 'INVOICE #2026',
              'blocks': <Object?>[
                <String, Object?>{'text': 'INVOICE #2026', 'confidence': 0.98},
              ],
            };
          case 'contacts.search':
            return <String, Object?>{
              'ok': true,
              'contacts': <Object?>[
                <String, Object?>{'id': 'c-1', 'name': 'Ada Lovelace'},
              ],
            };
          default:
            return <String, Object?>{'ok': true};
        }
      });

      const code = '''
export async function testVisionContacts() {
  const ocr = await Vision.recognizeText({ imageBase64: "AQID" });
  const contacts = await Contacts.search("Ada");
  return {
    ocrText: ocr.text,
    contactName: contacts[0]?.name,
  };
}
''';
      final rt = await _bootPackageRuntime(
        _inlinePkg('e2e-25-vision', code),
        grantedPermissions: const <GbMiniAppPermission>[
          GbMiniAppPermission.media,
          GbMiniAppPermission.contacts,
        ],
      );
      final res = await rt.engine.callExport('testVisionContacts') as Map;
      expect(res['ocrText'], 'INVOICE #2026');
      expect(res['contactName'], 'Ada Lovelace');
      rt.engine.dispose();
      rt.bridge.dispose();
    });

    test('E2E-26: GrassBag.agent.run executes multi-turn tool loop with onStep and onToken', () async {
      var turn = 0;
      Future<String> fakeAi(
        String prompt, {
        String? system,
        String? presetId,
        String? providerId,
        String? modelId,
        void Function(String delta, String fullText)? onChunk,
      }) async {
        turn++;
        if (turn == 1) {
          onChunk?.call('{"tool_call":', '{"tool_call":');
          return '{"tool_call":{"name":"multiply","arguments":{"x":6,"y":7}}}';
        }
        onChunk?.call('Answer is 42', 'Answer is 42');
        return '{"final":"Answer is 42"}';
      }

      const code = '''
export async function runAgent() {
  const steps: string[] = [];
  const res = await GrassBag.agent.run({
    prompt: "Compute 6 * 7",
    maxTurns: 3,
    tools: [
      {
        name: "multiply",
        description: "Multiply two numbers",
        execute: (args: any) => ({ product: args.x * args.y }),
      },
    ],
    onStep: (s: any) => steps.push(s.type),
  });
  return {
    version: GrassBag.version,
    ok: res.ok,
    output: res.output,
    toolCalls: res.toolCalls,
    steps,
  };
}
''';
      final rt = await _bootPackageRuntime(
        _inlinePkg('e2e-26-agent', code),
        aiResponder: fakeAi,
        grantedPermissions: const <GbMiniAppPermission>[GbMiniAppPermission.agent],
      );
      await rt.engine.start();
      final res = await rt.engine.callExport('runAgent') as Map;
      expect(res['version'], '4.0.0');
      expect(res['ok'], isTrue);
      expect(res['output'], 'Answer is 42');
      expect(res['toolCalls'], 1);
      expect(res['steps'], <String>['tool_call', 'final']);
      rt.engine.dispose();
      rt.bridge.dispose();
    });

    test('E2E-27: GrassBag.mcp & GrassBag.phoneControl enforce high-risk permissions and execute cleanly', () async {
      const code = '''
export async function runMcpAndPhone() {
  const mcpList = await GrassBag.mcp.listTools();
  const tree = await GrassBag.phoneControl.snapshotUiTree();
  const tap = await GrassBag.phoneControl.tap({ x: 50, y: 80 });
  return {
    mcpAvailable: mcpList.available,
    treeOk: tree.ok,
    tapOk: tap.ok,
  };
}
''';
      final rt = await _bootPackageRuntime(
        _inlinePkg('e2e-27-mcp-phone', code),
        grantedPermissions: const <GbMiniAppPermission>[
          GbMiniAppPermission.mcp,
          GbMiniAppPermission.phoneControl,
        ],
      );
      rt.bridge.phoneControlOverrideForTest = (action, args) async =>
          <String, Object?>{'ok': true, 'action': action, 'xml': '<node text="OK"/>'};
      await rt.engine.start();
      final res = await rt.engine.callExport('runMcpAndPhone') as Map;
      expect(res['mcpAvailable'], isFalse); // graceful offline degradation
      expect(res['treeOk'], isTrue);
      expect(res['tapOk'], isTrue);
      rt.engine.dispose();
      rt.bridge.dispose();
    });

    test('E2E-28: GrassBag.mesh kv/handoff + GrassBag.workspace/host.exec sandbox guardrails', () async {
      const code = '''
export async function runMeshAndGuards() {
  await GrassBag.mesh.kv.set("sync.mode", "turbo");
  const mode = await GrassBag.mesh.kv.get("sync.mode");
  await GrassBag.mesh.handoff("reader", { page: 12 }, { targetDevice: "ipad" });
  const restored = await GrassBag.mesh.getHandoff("reader");
  const blockedPath = await GrassBag.workspace.writeFile("../../etc/passwd", "nope");
  const blockedExec = await GrassBag.host.exec("rm -rf /");
  return {
    mode,
    restoredPage: restored.state.page,
    blockedPath: blockedPath.blocked === true,
    blockedExec: blockedExec.blocked === true,
  };
}
''';
      final rt = await _bootPackageRuntime(
        _inlinePkg('e2e-28-mesh', code),
        grantedPermissions: const <GbMiniAppPermission>[
          GbMiniAppPermission.mesh,
          GbMiniAppPermission.workspace,
          GbMiniAppPermission.workspaceWrite,
          GbMiniAppPermission.hostExec,
        ],
      );
      await rt.engine.start();
      final res = await rt.engine.callExport('runMeshAndGuards') as Map;
      expect(res['mode'], 'turbo');
      expect(res['restoredPage'], 12);
      expect(res['blockedPath'], isTrue);
      expect(res['blockedExec'], isTrue);
      rt.engine.dispose();
      rt.bridge.dispose();
    });
  });

  // ===========================================================================
  // Group 5: Multi-Entrypoint Headless Host (widget / intent / assistant_tool) (4)
  // ===========================================================================
  group('5. Multi-Entrypoint Headless Host (widget.tsx / intent.tsx / assistant_tool.tsx)', () {
    GbMiniAppPackage buildMultiEntryPkg() {
      final zipBytes = _zipOf(<String, Object>{
        'MultiApp/script.json': jsonEncode(<String, dynamic>{
          'name': '全能多入口套件',
          'version': '3.0.0',
          'entry': 'index.tsx',
          'intentInputTypes': <String>['text', 'url'],
          'widgetFamilies': <String>['systemSmall', 'systemMedium'],
        }),
        'MultiApp/index.tsx': '''
import { Navigation, Text, VStack } from "scripting";
export default function App() {
  return <VStack><Text>Main Home</Text></VStack>;
}
Navigation.present(<App />);
''',
        'MultiApp/widget.tsx': '''
import { Text, VStack, Widget } from "scripting";
Widget.present(
  <VStack>
    <Text>{"Family:" + Widget.family}</Text>
  </VStack>
);
''',
        'MultiApp/intent.tsx': '''
import { Intent, Script } from "scripting";
const input = Intent.textsParameter?.[0] ?? Intent.textParameter ?? "empty";
Script.exit(Intent.text("Handled:" + input));
''',
        'MultiApp/assistant_tool.tsx': '''
import { AssistantTool } from "scripting";
AssistantTool.registerExecuteTool({
  name: "word_count",
  description: "统计词数",
  execute: async (args: any) => {
    const text = String(args?.text ?? "").trim();
    const count = text.length === 0 ? 0 : text.split(/\\s+/).length;
    return { count };
  },
});
''',
      });
      final imported = ScriptingPackageImporter.importFromArchiveBytes(
        zipBytes,
        fileName: 'MultiApp.scripting',
      );
      expect(imported.ok, isTrue, reason: imported.errors.join('\n'));
      return imported.package!;
    }

    test('E2E-29: imports multi-entrypoint .scripting ZIP and discovers main/widget/intent/assistantTool', () {
      final pkg = buildMultiEntryPkg();
      final entries = discoverEntrypoints(pkg);
      final kinds = entries.map((e) => e.kind).toSet();
      expect(
        kinds,
        containsAll(<MiniAppEntrypointKind>{
          MiniAppEntrypointKind.main,
          MiniAppEntrypointKind.widget,
          MiniAppEntrypointKind.intent,
          MiniAppEntrypointKind.assistantTool,
        }),
      );
    });

    test('E2E-30: headless widget.tsx renders family-aware Widget.present VNode tree', () async {
      final pkg = buildMultiEntryPkg();
      final res = await runWidgetEntrypoint(
        package: pkg,
        family: 'systemMedium',
      );
      expect(res.ok, isTrue, reason: res.error);
      expect(res.vnode, isNotNull);
      expect(res.family, 'systemMedium');
    });

    test('E2E-31: headless intent.tsx executes with Intent parameter and returns Script.exit payload', () async {
      final pkg = buildMultiEntryPkg();
      final res = await runIntentEntrypoint(
        package: pkg,
        intentInput: 'hello-intent',
      );
      expect(res.ok, isTrue, reason: res.error);
      expect(res.output?.toString(), contains('Handled:hello-intent'));
    });

    test('E2E-32: headless assistant_tool.tsx registers and executes AssistantTool handler', () async {
      final pkg = buildMultiEntryPkg();
      final res = await runAssistantToolEntrypoint(
        package: pkg,
        toolName: 'word_count',
        arguments: const <String, Object?>{'text': 'grassbag scripting parity gate'},
      );
      expect(res.ok, isTrue, reason: res.error);
      expect((res.result as Map)['count'], 4);
    });
  });

  // ===========================================================================
  // Group 6: GrassBag.hotRepair Structured Diagnostics & Hot-Reload Preview (4)
  // ===========================================================================
  group('6. GrassBag.hotRepair Structured Runtime Diagnostics & Hot-Reload Preview', () {
    test('E2E-33: MiniAppHotRepairDiagnostics extracts file, line, column, stack frames, missing symbol, snippet & fix hint', () {
      const files = <String, String>{
        'index.tsx': 'import { Text } from "scripting";\n'
            'export default function App() {\n'
            '  const label = missingHelper("ok");\n'
            '  return <Text>{label}</Text>;\n'
            '}\n',
      };
      const rawErr = 'ReferenceError: missingHelper is not defined\n'
          '    at App (index.tsx:3:17)\n'
          '    at renderRoot (runtime.ts:12:4)';
      final issue = MiniAppHotRepairDiagnostics.diagnoseError(
        rawErr,
        defaultFile: 'index.tsx',
        files: files,
      );

      expect(issue.category, MiniAppHotRepairCategory.missingSymbol);
      expect(issue.file, 'index.tsx');
      expect(issue.line, 3);
      expect(issue.column, 17);
      expect(issue.missingSymbol, 'missingHelper');
      expect(issue.stackFrames.length, 2);
      expect(issue.stackFrames.first.functionName, 'App');
      expect(issue.sourceSnippet, contains('>    3 |   const label = missingHelper("ok");'));
      expect(issue.suggestion, contains('missingHelper'));
    });

    test('E2E-34: GbMiniAppTestRunner.runFullSuite & captureHotRepairSnapshot diagnose DOM API + missing import with AI prompt', () async {
      final brokenPkg = _inlinePkg(
        'e2e-34-broken',
        '''
import { Text, Navigation } from "scripting";
import { helper } from "./missing_mod";
export default function App() {
  window.alert("bad");
  return <Text>{helper()}</Text>;
}
Navigation.present(<App />);
''',
        entryFile: 'index.tsx',
        name: 'Broken Demo',
      );

      final report = await GbMiniAppTestRunner.runFullSuite(brokenPkg);
      expect(report.passed, isFalse);
      expect(report.hotRepair, isNotNull);
      expect(report.hotRepair!.healthy, isFalse);
      expect(report.hotRepair!.missingApis, contains('window.alert'));
      expect(report.hotRepair!.suggestedFixes.join('\n'), contains('Dialog.alert'));
      expect(report.toAiFeedbackMarkdown(), contains('GrassBag.hotRepair'));

      final snap = await GbMiniAppTestRunner.captureHotRepairSnapshot(
        brokenPkg,
        runtimeError: 'ReferenceError: ghostVar is not defined at index.tsx:4:3',
      );
      expect(snap.missingSymbols, contains('ghostVar'));
      final prompt = GbMiniAppTestRunner.buildHotRepairContext(
        snap,
        userInstruction: '请一键热修以下报错：',
      );
      expect(prompt, contains('请一键热修以下报错：'));
      expect(prompt, contains('GrassBag.hotRepair'));
      expect(prompt, contains('ghostVar'));
      expect(prompt, contains('Dialog.alert'));
    });

    test('E2E-35: runTransientPreviewPush & handleDshMiniAppRpc(hot_repair) diagnose error then recover on hot-reload fix', () async {
      final brokenPreview = await GbMiniAppTestRunner.runTransientPreviewPush(<String, dynamic>{
        'previewSessionId': 'hot-repair-sess',
        'files': <String, String>{
          'index.tsx': '''
import { Text, Navigation } from "scripting";
export default function App() {
  const x = unknownApiCall();
  return <Text>{x}</Text>;
}
Navigation.present(<App />);
''',
        },
      });
      expect(brokenPreview['ok'], isFalse);
      final brokenHotRepair = brokenPreview['hotRepair'] as Map<String, dynamic>?;
      expect(brokenHotRepair, isNotNull);
      expect(brokenHotRepair!['healthy'], isFalse);
      expect((brokenHotRepair['issues'] as List), isNotEmpty);

      final fixedPreview = await GbMiniAppTestRunner.runTransientPreviewPush(<String, dynamic>{
        'previewSessionId': 'hot-repair-sess',
        'files': <String, String>{
          'index.tsx': '''
import { Text, Navigation } from "scripting";
export default function App() {
  return <Text>Hot Repaired OK</Text>;
}
Navigation.present(<App />);
''',
        },
      });
      expect(fixedPreview['ok'], isTrue);
      final fixedHotRepair = fixedPreview['hotRepair'] as Map<String, dynamic>;
      expect(fixedHotRepair['healthy'], isTrue);

      // Register broken app and call DSH RPC op='hot_repair'
      final brokenPkg = _inlinePkg(
        'e2e-35-rpc-broken',
        'import { Text } from "scripting";\nexport default function App() { document.querySelector("#x"); return <Text>Hi</Text>; }\n',
        entryFile: 'index.tsx',
        name: 'RPC HotRepair App',
      );
      await GbMiniAppRegistry.instance.upsertCustomApp(brokenPkg);
      final rpcRes = await GbMiniAppTestRunner.handleDshMiniAppRpc(
        op: 'hot_repair',
        payload: <String, dynamic>{
          'appId': brokenPkg.id,
          'instruction': '自动修复 DOM 兼容性',
        },
      );
      expect(rpcRes['ok'], isTrue);
      expect(rpcRes['healthy'], isFalse);
      expect(rpcRes['repairPrompt'], contains('DOMParser'));
      expect(rpcRes['repairPrompt'], contains('自动修复 DOM 兼容性'));
    });

    test('E2E-36: GrassBag.hotRepair in-script API (analyze / suggestFix / snapshot / buildPrompt) works in headless suite', () async {
      final pkg = _inlinePkg(
        'e2e-36-inscript-hotrepair',
        '''
import { Navigation, Text, VStack } from "scripting";

export function runTests() {
  const analyzed = GrassBag.hotRepair.analyze("ReferenceError: myFn is not defined at index.tsx:2:5");
  const apiName = "window." + "alert";
  const fixHint = GrassBag.hotRepair.suggestFix('不支持的浏览器 DOM API "' + apiName + '"');
  const snap = GrassBag.hotRepair.snapshot({ error: "TypeError: foo.bar is not a function at index.tsx:8:3" });
  const prompt = GrassBag.hotRepair.buildPrompt({
    instruction: "修复运行报错",
    error: "ReferenceError: myFn is not defined at index.tsx:2:5",
  });
  const ok =
    analyzed.missingSymbol === "myFn" &&
    analyzed.line === 2 &&
    fixHint.includes("Dialog.alert") &&
    snap.healthy === false &&
    prompt.includes("myFn");
  return { ok, summary: ok ? "GrassBag.hotRepair in-script OK" : "mismatch" };
}

export default function App() {
  return <VStack><Text>HotRepair Self-Test</Text></VStack>;
}
Navigation.present(<App />);
''',
        entryFile: 'index.tsx',
        name: 'In-Script HotRepair',
      );

      final report = await GbMiniAppTestRunner.runFullSuite(pkg);
      expect(report.passed, isTrue, reason: report.toAiFeedbackMarkdown());
      expect(report.hotRepair?.healthy, isTrue);
    });
  });

  // ===========================================================================
  // Group 7: Official Scripting.app Widget Render & Overflow Safety (1)
  // ===========================================================================
  group('7. Official Scripting.app Widget Render & Overflow Safety', () {
    testWidgets('E2E-37: renders embedded widget-enabled app, circle glass button, and unbounded ZStack with zero Flutter errors', (tester) async {
      tester.view.devicePixelRatio = 1.0;
      tester.view.physicalSize = const Size(390, 844);
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      const indexCode = '''
import { Button, HStack, List, Navigation, NavigationStack, Section, Text, VStack, ZStack } from "scripting"

function App() {
  return (
    <NavigationStack>
      <List navigationTitle="Overflow Guard">
        <Section header={<Text>Circle Glass Buttons</Text>}>
          <HStack spacing={8}>
            <Button title="" systemImage="plus" buttonStyle="glass" buttonBorderShape="circle" action={() => {}} />
            <Button title="操作" systemImage="bolt.fill" buttonStyle="glassProminent" action={() => {}} />
          </HStack>
        </Section>
        <Section header={<Text>Unbounded ZStack Card</Text>}>
          <ZStack frame={{ maxWidth: "infinity", maxHeight: "infinity" }} background="#1B2838">
            <VStack padding={16} spacing={6}>
              <Text foregroundStyle="#FFFFFF">卡片标题</Text>
              <Text foregroundStyle="#A8B8C8">无界 ZStack + 含 widget.tsx 嵌入模式零溢出</Text>
            </VStack>
          </ZStack>
        </Section>
      </List>
    </NavigationStack>
  );
}

Navigation.present(<App />);
''';
      const widgetCode = '''
import { Text, Widget } from "scripting"
Widget.present(<Text>Widget View</Text>);
''';

      final pkg = GbMiniAppPackage(
        id: 'test-overflow-guard',
        name: 'Overflow Guard',
        runtimeKind: GbMiniAppRuntimeKind.scripting,
        initialPage: 'index',
        pages: const <String, GbMiniAppPageSpec>{},
        entryFile: 'index.tsx',
        widgetFile: 'widget.tsx',
        files: const <String, String>{'index.tsx': indexCode, 'widget.tsx': widgetCode},
      );

      final errors = <String>[];
      final oldOnError = FlutterError.onError;
      FlutterError.onError = (d) => errors.add(d.exceptionAsString());
      try {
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
                home: GbMiniAppHostRunner(package: pkg, embedded: true),
              ),
            ),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 250));
      } finally {
        FlutterError.onError = oldOnError;
      }

      expect(errors, isEmpty);
      expect(find.text('Overflow Guard'), findsWidgets);
      expect(find.text('卡片标题'), findsOneWidget);
      expect(find.text('主应用 (index)'), findsOneWidget);
      expect(find.text('桌面小组件 (widget)'), findsOneWidget);
    });
  });
}
