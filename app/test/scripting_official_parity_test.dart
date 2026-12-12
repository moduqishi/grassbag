import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/state/app_state.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui_adapter/ui_adapter.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  setUp(() {
    GrassBagController.disableAutoAppUpdateCheck = true;
    SharedPreferences.setMockInitialValues({});
  });

  group('Official Scripting.app Parser Parity', () {
    test('parses shebang, decorators, for-var-in, and >>>= shift assignment', () {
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

    test('executes for-var-in, >>>=, Math ES2024, TypedArrays, Object.prototype, Array.filter(Boolean), and String.normalize', () async {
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
      final pkg = GbMiniAppPackage(
        id: 'test-runtime-parity',
        name: 'Runtime Parity',
        runtimeKind: GbMiniAppRuntimeKind.scripting,
        initialPage: 'index',
        pages: const {},
        entryFile: 'index.ts',
        files: const {'index.ts': code},
      );
      final bridge = MiniAppHostBridge(package: pkg, persistKv: false);
      final engine = ScriptingEngine(
        files: pkg.files,
        entryFile: pkg.entryFile,
        hostBindingsBuilder: bridge.buildBindings,
      );
      await bridge.hydrate();
      final res = await engine.callExport('testRuntime') as Map;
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
      engine.dispose();
      bridge.dispose();
    });
  });

  group('Official Scripting.app Package Importer Parity', () {
    test('detects HTML landing pages cleanly instead of throwing Line 1 Col 2 syntax errors', () {
      const html = '<!DOCTYPE html><html><body><h1>Not a script</h1></body></html>';
      final res = ScriptingPackageImporter.importFromText(
        html,
        suggestedName: 'page.tsx',
      );
      expect(res.ok, isFalse);
      expect(res.errors.join(' '), contains('HTML'));
    });

    test('strips UTF-8 BOM from imported TypeScript source files', () {
      const raw = '\uFEFFimport { Text, Navigation } from "scripting"\nNavigation.present(<Text>BOM OK</Text>)';
      final res = ScriptingPackageImporter.importFromText(
        raw,
        suggestedName: 'bom_demo.tsx',
      );
      expect(res.ok, isTrue);
      expect(res.package, isNotNull);
      expect(res.package!.files['index.tsx']!.startsWith('\uFEFF'), isFalse);
    });

    test('normalizes GitHub tree/repo URLs and scripting:// deep links cleanly', () {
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
  });

  group('Official Scripting.app WebViewController, Hooks, Device & Node Parity', () {
    test('WebViewController supports addScriptMessageHandler & message handler roundtrip (Toki parity)', () async {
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
      final pkg = GbMiniAppPackage(
        id: 'test-toki-webview',
        name: 'Toki WebView',
        runtimeKind: GbMiniAppRuntimeKind.scripting,
        initialPage: 'index',
        pages: const {},
        entryFile: 'index.tsx',
        files: const {'index.tsx': code},
      );
      final bridge = MiniAppHostBridge(package: pkg, persistKv: false);
      final engine = ScriptingEngine(
        files: pkg.files,
        entryFile: pkg.entryFile,
        hostBindingsBuilder: bridge.buildBindings,
      );
      await bridge.hydrate();
      final res = await engine.callExport('testWebViewBridge') as Map;
      expect(res['receivedCount'], 1);
      expect(res['ack'], isTrue);
      expect(res['echo'], 'ping');
      expect(res['cookieVal'], 'abc123');
      expect(res['hasHtml'], isTrue);
      final tree = engine.renderResolvedTree();
      expect(tree, isNotNull);
      expect(tree!.tag, 'WebView');
      engine.dispose();
      bridge.dispose();
    });

    test('useSelector works with createContext, Device.systemLocale, Widget.preview Promise, console.present, and node:* modules', () async {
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
      final pkg = GbMiniAppPackage(
        id: 'test-scripting-apis',
        name: 'Official APIs',
        runtimeKind: GbMiniAppRuntimeKind.scripting,
        initialPage: 'index',
        pages: const {},
        entryFile: 'index.tsx',
        files: const {'index.tsx': code},
      );
      final bridge = MiniAppHostBridge(package: pkg, persistKv: false);
      final engine = ScriptingEngine(
        files: pkg.files,
        entryFile: pkg.entryFile,
        hostBindingsBuilder: bridge.buildBindings,
      );
      await bridge.hydrate();
      final res = await engine.callExport('testApis') as Map;
      expect(res['locale'], isA<String>());
      expect((res['locale'] as String).isNotEmpty, isTrue);
      expect(res['hasLocales'], isTrue);
      expect(res['platform'], isA<String>());
      expect(res['foo'], 'bar');
      expect(res['mergedLen'], 5);
      final tree = engine.renderResolvedTree();
      expect(tree, isNotNull);
      expect(engine.lastError, isNull);
      engine.dispose();
      bridge.dispose();
    });
  });

  group('Official Scripting.app Widget Render & Overflow Safety', () {
    testWidgets('renders embedded widget-enabled app, circle glass button, and unbounded ZStack with zero Flutter errors', (tester) async {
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
        pages: const {},
        entryFile: 'index.tsx',
        widgetFile: 'widget.tsx',
        files: const {'index.tsx': indexCode, 'widget.tsx': widgetCode},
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
