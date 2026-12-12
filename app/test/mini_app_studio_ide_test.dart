import 'dart:typed_data';

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/state/app_state.dart';
import 'package:grassbag/theme/grassbag_glass.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui/common/grassbag_sheets.dart';
import 'package:grassbag/ui/features/mini_app_ide_core.dart';
import 'package:grassbag/ui/features/mini_apps_page.dart';
import 'package:grassbag/ui_adapter/ui_adapter.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  group('Official scriptingapp.github.io/zh/ Parity & Emby.zip Regressions', () {
    test('parses private get<T>() generic method & scripting.fun import_scripts URL', () {
      const src = '''
class EmbyClient {
  private async get<T>(path: string, params?: Record<string, string>): Promise<T> {
    return {} as T;
  }
}
''';
      final prog = ScriptingParser.parse(src);
      expect(prog.body, isNotEmpty);

      final urls = ScriptingPackageImporter.extractDownloadUrlsFromScriptingLink(
        'https://www.scripting.fun/import_scripts/?urls=%5B%22https%3A%2F%2Fraw.githubusercontent.com%2Fios151%2FScripting%2Fmain%2Fdist%2FEmby.zip%22%5D',
      );
      expect(urls, ['https://raw.githubusercontent.com/ios151/Scripting/main/dist/Emby.zip']);
    });

    test('executes official Scripting APIs: Storage shared/Data, Script.env, JWT, L10n, DateFormatter, Path2D, UUID, ScriptSession, node:events & useEffect before useObservable', () async {
      const code = '''
import {
  VStack, Text, Button, ForEach, NavigationSplitView, EnvironmentValuesReader,
  ScrollViewReader, DateLabel, TimerIntervalLabel, QRImage, Map, Marker, FlowLayout,
  LabeledContent, NavigationLink, TabView, Tab,
  useEffect, useObservable, useState, modifiers, withAnimation, Animation,
  Script, Storage, Data, UUID, JWT, L10n, DateFormatter, Path2D, PathShape,
  Intent, SharedAudioSession, DragGesture, VideoPlaybackController, ScriptSession, Navigation,
} from "scripting"
import { EventEmitter } from "node:events"

function DemoApp() {
  const [log, setLog] = useState("init");
  useEffect(() => {
    const id = UUID.string();
    Storage.set("shared_k", "shared_v", { shared: true });
    const sharedVal = Storage.get("shared_k", { shared: true });
    Storage.setData("bin_k", Data.fromRawString("hello-gb"));
    const restoredBin = Storage.getData("bin_k")?.toRawString();
    const jwt = new JWT({ algorithm: "HS256", secret: "top-secret" });
    const token = jwt.sign({ sub: "u42" });
    const verified = jwt.verify(token);
    L10n.register({ zh: { hi: "你好 {name}" }, en: { hi: "Hi {name}" } });
    const localized = L10n.localize({ zh: "中文", en: "English" });
    const df = new DateFormatter();
    df.dateFormat = "yyyy-MM-dd";
    const formattedDate = df.string(new Date(2026, 5, 15));
    const ev = new EventEmitter();
    let pinged = false;
    ev.on("ping", () => { pinged = true; });
    ev.emit("ping");
    const vc = new VideoPlaybackController();
    vc.dispose().catch(() => {});
    const intentVal = Intent.json({ ok: true });
    const envType = typeof Script.env === "string" ? Script.env : "bad";
    setLog([id.length > 10, sharedVal, restoredBin, verified.sub, localized.length > 0, formattedDate, pinged, intentVal.type, envType].join("|"));
  }, []);

  const tab = useObservable(0);
  const items = useObservable([{ id: "1", title: "Alpha" }, { id: "2", title: "Beta" }]);
  const showToast = useObservable(true);
  const cardMods = modifiers().padding(10).background("secondarySystemBackground").cornerRadius(12);
  const p = new Path2D();
  p.moveTo(0, 0).lineTo(40, 40).closeSubpath();
  const drag = DragGesture().onChanged(() => {}).onEnded(() => {});

  return (
    <VStack
      modifiers={cardMods}
      toast={{ isPresented: showToast, message: "官方 Toast 正常" }}
    >
      <Text>{log}</Text>
      <ForEach
        data={items}
        builder={(item, idx) => <Text key={item.id}>{idx}:{item.title}</Text>}
      />
      <EnvironmentValuesReader>
        {(env) => <Text>scheme:{env.colorScheme}</Text>}
      </EnvironmentValuesReader>
      <ScrollViewReader>
        {(proxy) => <Button title="Top" action={() => proxy.scrollTo("top")} />}
      </ScrollViewReader>
      <FlowLayout>
        <DateLabel date={Date.now()} style="date" />
        <TimerIntervalLabel from={Date.now()} to={Date.now() + 60000} />
      </FlowLayout>
      <LabeledContent label={<Text>标签VNode</Text>}>
        <Text>值内容</Text>
      </LabeledContent>
      <NavigationLink destination={<Text>目标页</Text>}>
        <Text>自定义导航项</Text>
      </NavigationLink>
      <PathShape path={p} width={60} height={60} />
      <QRImage data="https://scriptingapp.github.io/zh/" size={96} />
      <Map height={120}>
        <Marker title="北京" />
      </Map>
      <TabView selection={tab}>
        <Tab title="主页" value={0}><Text>Tab0内容</Text></Tab>
        <Tab title="更多" value={1}><Text>Tab1内容</Text></Tab>
      </TabView>
      <Button
        title="Anim"
        action={() => withAnimation(Animation.spring(), () => tab.setValue(1))}
      />
    </VStack>
  );
}

Navigation.present(<DemoApp />);
''';
      final pkg = GbMiniAppPackage(
        id: 'official-docs-parity',
        name: 'Official Docs Parity',
        runtimeKind: GbMiniAppRuntimeKind.scripting,
        initialPage: 'index',
        pages: const {},
        entryFile: 'index.tsx',
        files: {'index.tsx': code},
      );
      final bridge = MiniAppHostBridge(package: pkg, persistKv: false);
      late ScriptingEngine engine;
      engine = ScriptingEngine(
        files: pkg.files,
        entryFile: pkg.entryFile,
        hostBindingsBuilder: bridge.buildBindings,
      );
      await bridge.hydrate();
      await engine.start();
      // First render schedules useEffect; flush microtasks and re-render.
      final firstTree = engine.renderResolvedTree();
      expect(firstTree, isNotNull);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      final tree = engine.renderResolvedTree();
      expect(engine.lastError, isNull);
      expect(tree, isNotNull);
      // Verify the effect ran and produced all expected official API outputs.
      final textNodes = <String>[];
      void collect(Object? n) {
        if (n is ScriptingVNode) {
          for (final c in n.children) {
            collect(c);
          }
        } else if (n != null && n is! bool) {
          textNodes.add(n.toString());
        }
      }

      collect(tree);
      final joined = textNodes.join('\n');
      expect(joined, contains('true|shared_v|hello-gb|u42|true|2026-06-15|true|json|index'));
      engine.dispose();
      bridge.dispose();
    });
  });

  group('Built-in Mini-App AI Skill & Multi-File Patch Parser', () {
    test('skillMarkdown has valid DSH YAML frontmatter and buildIdePrompt supports arbitrary presets', () {
      expect(GbMiniAppAiSkill.skillMarkdown, startsWith('---'));
      expect(GbMiniAppAiSkill.skillMarkdown, contains('name: grassbag-miniapp-builder'));
      expect(GbMiniAppAiSkill.skillMarkdown, contains('modifiers()'));

      final starter = createBlankScriptingTemplate();
      final prompt = GbMiniAppAiSkill.buildIdePrompt(
        userInstruction: '新增一个计数器卡片组件',
        package: starter,
        projectFiles: starter.files,
        activeFile: starter.entryFile,
        presetName: '小码酱自定义预设',
      );
      expect(prompt, contains('小码酱自定义预设'));
      expect(prompt, contains('gb-miniapp-patch'));
      expect(prompt, contains('index.tsx'));
    });

    test('parses gb-miniapp-patch JSON, validates AST, and applies/deletes/renames atomically', () {
      const reply = '''
我为你拆分了 CounterCard 组件并更新入口文件：

```gb-miniapp-patch
{
  "summary": "拆分 CounterCard 组件并更新 index.tsx",
  "entryFile": "index.tsx",
  "files": {
    "components/CounterCard.tsx": "import { VStack, Text, Button } from \\"scripting\\"\\nexport function CounterCard({ count, onInc }: { count: number; onInc: () => void }) {\\n  return <VStack><Text>计数：{count}</Text><Button title=\\"+1\\" action={onInc} /></VStack>\\n}",
    "index.tsx": "import { useState, Navigation } from \\"scripting\\"\\nimport { CounterCard } from \\"./components/CounterCard\\"\\nfunction App() {\\n  const [c, setC] = useState(0);\\n  return <CounterCard count={c} onInc={() => setC(c + 1)} />;\\n}\\nNavigation.present(<App />);"
  },
  "deleteFiles": ["unused.ts"]
}
```
''';
      final current = <String, String>{
        'index.tsx': 'import { Text, Navigation } from "scripting"; Navigation.present(<Text>Old</Text>);',
        'unused.ts': 'export const old = 1;',
      };
      final patch = GbMiniAppAiPatch.parseFromResponse(
        reply,
        currentFiles: current,
        activeFile: 'index.tsx',
      );
      expect(patch, isNotNull);
      expect(patch!.rawSourceFormat, 'gb-miniapp-patch');
      expect(patch.hasErrors, isFalse);
      expect(patch.changes.length, 3);

      final applied = patch.applyToFiles(current);
      expect(applied.containsKey('components/CounterCard.tsx'), isTrue);
      expect(applied.containsKey('unused.ts'), isFalse);
      expect(applied['index.tsx'], contains('CounterCard'));
    });

    test('parses multi-file fenced blocks fallback for non-JSON responses', () {
      const reply = '''
### utils/math.ts
```ts
export function double(n: number) { return n * 2; }
```

```tsx file="index.tsx"
import { Text, Navigation } from "scripting";
import { double } from "./utils/math";
Navigation.present(<Text>{double(21)}</Text>);
```
''';
      final patch = GbMiniAppAiPatch.parseFromResponse(
        reply,
        currentFiles: const {'index.tsx': ''},
        activeFile: 'index.tsx',
      );
      expect(patch, isNotNull);
      expect(patch!.hasErrors, isFalse);
      expect(patch.changes.map((c) => c.path), containsAll(['utils/math.ts', 'index.tsx']));
    });
  });

  group('Studio IDE Core (VFS, Syntax Highlighter, Search, Format, Undo/Redo)', () {
    test('manages folders, CRUD, recursive rename, tabs, undo/redo, search, replace, format, and AI revert', () {
      final pkg = createBlankScriptingTemplate();
      final ctrl = MiniAppIdeProjectController(initialPackage: pkg);
      addTearDown(ctrl.dispose);

      expect(ctrl.createFolder('components/cards'), isNull);
      expect(ctrl.createFile('components/cards/Badge.tsx', content: 'export const x = 1;\n'), isNull);
      expect(ctrl.files.containsKey('components/cards/Badge.tsx'), isTrue);
      expect(ctrl.openTabs, contains('components/cards/Badge.tsx'));

      // Rename folder recursively
      expect(ctrl.renamePath('components/cards', 'components/ui'), isNull);
      expect(ctrl.files.containsKey('components/ui/Badge.tsx'), isTrue);
      expect(ctrl.files.containsKey('components/cards/Badge.tsx'), isFalse);

      // Duplicate & Delete
      expect(ctrl.duplicateFile('components/ui/Badge.tsx'), isNull);
      expect(ctrl.files.containsKey('components/ui/Badge_copy.tsx'), isTrue);
      expect(ctrl.deletePath('components/ui/Badge_copy.tsx'), isNull);
      expect(ctrl.files.containsKey('components/ui/Badge_copy.tsx'), isFalse);

      // Import binary asset
      expect(
        ctrl.importAssetBytes(
          rawPath: 'assets/logo.png',
          bytes: Uint8List.fromList([137, 80, 78, 71]),
          mimeType: 'image/png',
        ),
        isNull,
      );
      expect(ctrl.isBinaryAsset('assets/logo.png'), isTrue);

      // Search & Replace
      ctrl.selectFile('components/ui/Badge.tsx');
      final hits = ctrl.searchAcrossProject('export const x');
      expect(hits, isNotEmpty);
      expect(ctrl.replaceAllInActive(query: 'const x', replacement: 'const answer'), 1);
      expect(ctrl.activeContent, contains('const answer'));

      // Undo & Redo
      expect(ctrl.canUndo, isTrue);
      expect(ctrl.undo(), isTrue);
      expect(ctrl.activeContent, contains('const x'));
      expect(ctrl.canRedo, isTrue);
      expect(ctrl.redo(), isTrue);
      expect(ctrl.activeContent, contains('const answer'));

      // Apply & Revert AI Patch
      final patch = GbMiniAppAiPatch.parseFromResponse(
        '```tsx file="components/ui/Badge.tsx"\nexport const answer = 42;\n```',
        currentFiles: ctrl.files,
        activeFile: ctrl.activeFile,
      )!;
      ctrl.applyAiPatch(patch);
      expect(ctrl.activeContent, contains('42'));
      expect(ctrl.canRevertLastAiPatch, isTrue);
      expect(ctrl.revertLastAiPatch(), isTrue);
      expect(ctrl.activeContent, contains('const answer = 1'));
    });

    test('MiniAppCodeHighlightController preserves exact text length & finds matches', () {
      const code = 'import { VStack, Text } from "scripting";\n// comment\nconst n = 42;\n';
      final hl = MiniAppCodeHighlightController(text: code, fileName: 'index.tsx');
      addTearDown(hl.dispose);
      hl.setSearchHighlight(query: 'Text', caseSensitive: true, activeMatchIndex: 0);
      final matches = hl.findSearchMatches();
      expect(matches.length, 1);
      expect(code.substring(matches.first.start, matches.first.end), 'Text');
    });
  });

  group('Studio IDE Widget Tests (Desktop 1440x900 & Mobile 390x844 — Unified Liquid Glass & DSH Handoff)', () {
    Widget wrapIde({
      required Size size,
      required GbMiniAppPackage pkg,
      Brightness brightness = Brightness.dark,
      GrassBagController? controllerOverride,
    }) {
      return ProviderScope(
        overrides: [
          appProvider.overrideWith((ref) {
            final c = controllerOverride ?? GrassBagController();
            c.setGlassTier(GrassBagGlassTier.frosted);
            return c;
          }),
        ],
        child: GrassBagUiAdapterScope(
          backend: FlutterImpellerUiBackend.instance,
          child: MaterialApp(
            theme: GrassBagTokens.resolve(GrassBagAccent.teal, brightness).toMaterialTheme(),
            builder: (_, child) => GrassBagGlobalToastHost(child: child ?? const SizedBox.shrink()),
            home: MiniAppEditorPage(initialPackage: pkg),
          ),
        ),
      );
    }

    testWidgets('renders Desktop 3-pane Liquid Glass Studio IDE cleanly with DSH Main Chat handoff and zero separate AI chat', (tester) async {
      GrassBagController.disableAutoAppUpdateCheck = true;
      SharedPreferences.setMockInitialValues({});
      tester.view.devicePixelRatio = 1.0;
      tester.view.physicalSize = const Size(1440, 900);
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      await tester.pumpWidget(
        wrapIde(size: const Size(1440, 900), pkg: createBlankScriptingTemplate()),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));

      expect(tester.takeException(), isNull);
      expect(find.byType(GrassBagGlassPage), findsOneWidget);
      expect(find.byType(PopupMenuButton<String>), findsNothing);
      expect(find.byType(CupertinoSwitch), findsNothing);
      expect(find.textContaining('文件管理'), findsOneWidget);
      expect(find.text('主对话 AI'), findsOneWidget);
      expect(find.text('实时预览'), findsWidgets);
      expect(find.text('保存'), findsOneWidget);

      // Tap "主对话 AI" opens unified Liquid Glass context menu (not a separate IDE AI chat!)
      await tester.tap(find.text('主对话 AI'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 260));
      expect(tester.takeException(), isNull);
      expect(find.text('DSH 主对话 AI 协作'), findsOneWidget);
      expect(find.text('回到主对话自由协作'), findsOneWidget);
      expect(find.text('让主对话修复全部报错'), findsOneWidget);
    });

    testWidgets('renders Mobile 4-tab Liquid Glass Studio IDE cleanly with GrassBagSegmentedControl and zero overflow', (tester) async {
      GrassBagController.disableAutoAppUpdateCheck = true;
      SharedPreferences.setMockInitialValues({});
      tester.view.devicePixelRatio = 1.0;
      tester.view.physicalSize = const Size(390, 844);
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      await tester.pumpWidget(
        wrapIde(size: const Size(390, 844), pkg: createBlankScriptingTemplate()),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(tester.takeException(), isNull);
      expect(find.byType(GrassBagSegmentedControl), findsOneWidget);
      expect(find.byType(PopupMenuButton<String>), findsNothing);

      for (final tab in const ['文件', '预览', '自测', '代码']) {
        await tester.tap(find.text(tab).first, warnIfMissed: false);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 200));
        expect(tester.takeException(), isNull, reason: 'Unexpected exception on mobile tab "$tab"');
      }
    });

    test('MiniAppIdeProjectController syncs external DSH miniapp_build updates cleanly', () {
      final starter = createBlankScriptingTemplate();
      final project = MiniAppIdeProjectController(initialPackage: starter);
      addTearDown(project.dispose);

      final updatedPkg = starter.copyWith(
        files: {
          ...starter.files,
          'index.tsx': 'import { Text, Navigation } from "scripting";\nNavigation.present(<Text>Updated By DSH</Text>);\n',
        },
      );
      expect(project.syncExternalPackageUpdate(updatedPkg), isTrue);
      expect(project.files['index.tsx'], contains('Updated By DSH'));
      expect(project.hasUnsavedChanges, isFalse);
      expect(project.canUndo, isTrue);
    });
  });
}
