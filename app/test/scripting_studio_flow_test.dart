import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/services/native_bridge.dart';
import 'package:grassbag/data/grassbag_storage.dart';
import 'package:grassbag/state/app_state.dart';
import 'package:grassbag/theme/grassbag_glass.dart' show GrassBagPrimaryGlassButton;
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui/features/mini_app_ide_core.dart';
import 'package:grassbag/ui/features/mini_app_studio_ide.dart';
import 'package:grassbag/ui/features/mini_apps_page.dart';
import 'package:grassbag/ui/shell/grassbag_shell.dart';
import 'package:grassbag/ui_adapter/scripting_modules.dart';
import 'package:grassbag/ui_adapter/ui_adapter.dart';
import 'package:shared_preferences/shared_preferences.dart';

Uint8List _bytes(String value) => Uint8List.fromList(utf8.encode(value));
Uint8List _zip(Map<String, Object> files) => ScriptingPackageImporter.buildStoredZip({
      for (final e in files.entries)
        e.key: e.value is Uint8List ? e.value as Uint8List : _bytes(e.value as String),
    });
ScriptingImportResult _read(Map<String, Object> files) =>
    ScriptingPackageImporter.importFromArchiveBytes(_zip(files), fileName: 'sample.scripting');
const _demo = 'import { Text } from "scripting"; export default function App(){return <Text>Hello</Text>}';
const _widget = 'import { Text,Widget } from "scripting";Widget.present(<Text>Demo</Text>);';
const _v2 = 'import { Text } from "scripting"; export default function App(){return <Text>Updated</Text>}';
Future<Map<String, dynamic>> _build(String source,
        {MiniAppBuildApproval? approve,
        int? base,
        Map<String, Object> extra = const {},
        GrassBagAppState? state}) =>
    GbMiniAppTestRunner.handleDshMiniAppRpc(
        op: 'build',
        payload: {
          'appId': 'daily',
          'name': '每日记录',
          'files': {'index.tsx': source},
          'runTests': false,
          if (base != null) 'baseRevision': base,
          ...extra,
        },
        approveBuild: approve,
        appState: state);
Future<bool> _yes(MiniAppBuildReview proposal) async => true;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final registry = GbMiniAppRegistry.instance;
  final skills = GbMiniAppSkillRegistry.instance;
  setUp(() {
    GrassBagController.disableAutoAppUpdateCheck = true;
    SharedPreferences.setMockInitialValues({});
    GrassBagStorage.instance.resetCacheForTest();
    registry.resetForTest();
    skills.resetForTest();
    GbMiniAppPermissionManager.instance.resetForTest();
  });

  group('Offline compatibility corpus (original synthetic source only)', () {
    test('deep assignments run in budget and still preserve generic typed arrows and parameter defaults',
        () async {
      final nested = "${'(x=' * 28}7${')' * 28}";
      final code = 'let x=1; const twice=<T,>(n:T=3)=>n+n; export const result=$nested+twice();';
      final engine =
          ScriptingEngine(files: {'index.ts': code}, entryFile: 'index.ts', hostBindingsBuilder: (_) => {});
      addTearDown(engine.dispose);
      final module = await engine.loadModuleExports('index.ts');
      expect(module['result'], 13);
    });
    test('typed modules resolve emitted .js paths, directory indexes and re-exports identically', () async {
      final files = {
        'index.tsx': '''import type { Ignored } from "./not-runtime";
import { paint } from "./src/colors.js";
import { Headers, gradient, Text } from "scripting";
const h=new Headers({"X-Demo":"yes"});
export const color=gradient("linear",{colors:[paint,"#ffffff"],startPoint:"top",endPoint:"bottom"});
export const flag=h.get("x-demo");
export default function App(){return <Text background={color}>{flag}</Text>}''',
        'src/colors.ts': 'export {blue as paint} from "./lib"',
        'src/lib/index.mjs': 'export const blue="#007AFF"',
        'ambient.d.ts': 'declare global { interface Box<T> { x:T } }',
      };
      final pkg = _read(files).package!;
      expect((await GbMiniAppTestRunner.runFullSuite(pkg)).passed, true);
      final engine =
          ScriptingEngine(files: pkg.files, entryFile: pkg.entryFile, hostBindingsBuilder: (_) => {});
      addTearDown(engine.dispose);
      final actual = await engine.loadModuleExports(pkg.entryFile);
      expect(actual['flag'], 'yes');
      expect((actual['color'] as Map)['colors'], ['#007AFF', '#ffffff']);
      expect(resolveScriptingModule('../../src/colors', 'src/lib.ts', files), isNull);
    });
    test('barrel errors identify the real line, not comments or erased type-only imports', () async {
      const index =
          '// import "ignored";\nimport type { Foo } from "./type";\nexport * from "./missing";\n$_demo';
      final result = _read({'index.tsx': index});
      expect(result.ok, true);
      expect(result.warnings.single, contains('index.tsx:3:1'));
      final controller = MiniAppIdeProjectController(initialPackage: result.package!);
      addTearDown(controller.dispose);
      expect(controller.diagnostics.single.line, 3);
      final report = await GbMiniAppTestRunner.runFullSuite(result.package!);
      expect(report.passed, false);
      expect(report.checks.where((c) => c.isFail).first.line, 3);
      expect(report.renderedNodeCount, 0);
    });
    test('static module policy reports an unsupported import without network access', () {
      final check = _read({
        'index.tsx': 'import remote from "https://example.invalid/app?credential=private";\\n$_demo'
            .replaceAll(r'\n', '\n')
      });
      expect(check.warnings.single, contains('远程模块'));
      expect(check.warnings.single, isNot(contains('credential')));
      expect(ScriptingPackageImporter.acceptsDownload('http://example.invalid/abc'), false);
      expect(ScriptingPackageImporter.acceptsDownload('https://user@example.invalid/abc'), false);
    });
    test('widget-only packages preserve the empty entry and all resources across re-export', () async {
      final raw = Uint8List.fromList([0, 1, 2, 255]);
      final result = _read({
        'wrapper/index.tsx': '',
        'wrapper/widget.tsx': _widget,
        'wrapper/script.json': '{"name":"钟"}',
        'wrapper/assets/data.bin': raw
      });
      expect(result.ok, true);
      final pkg = result.package!;
      expect(pkg.entryFile, 'widget.tsx');
      expect(pkg.files['index.tsx'], '');
      expect(result.warnings.single, contains('组件入口'));
      final archive = ScriptingPackageImporter.exportAsScriptingZipBytes(pkg);
      final roundTrip =
          ScriptingPackageImporter.importFromArchiveBytes(archive, fileName: 'clock.scripting').package!;
      expect(roundTrip.entryFile, pkg.entryFile);
      expect(roundTrip.files['assets/data.bin'], pkg.files['assets/data.bin']);
      expect((await GbMiniAppTestRunner.runFullSuite(roundTrip)).passed, true);
    });
    test('extension-only is marked source only; empty index cannot turn random helper into app', () {
      for (final file in [
        'intent.tsx',
        'notification.tsx',
        'assistant_tool.tsx',
        'spotlight.tsx',
        'keyboard.tsx',
        'live_activity.tsx',
        'control_widget_button.tsx',
        'userscript.user.js'
      ]) {
        final result = _read({'index.tsx': '', file: 'export const offline=true;'});
        expect(result.ok, true, reason: file);
        expect(ScriptingPackageImporter.isExtensionOnly(result.package!.entryFile), true);
        expect(result.warnings.single, contains('仅导入源码'));
      }
      expect(_read({'index.tsx': '', 'script.json': '{}'}).ok, false);
      expect(_read({'index.tsx': '', 'helper.ts': 'let x=1;'}).ok, false);
      expect(_read({'types.d.ts': 'export type A=1'}).ok, false);
    });
    test('explicit entry is authoritative, including missing, unsafe and non-UTF8 variants', () {
      final good =
          _read({'index.tsx': _demo, 'view/index.tsx': _v2, 'script.json': '{"entry":"./view/index.tsx"}'});
      expect(good.package?.entryFile, 'view/index.tsx');
      for (final bad in ['{}!', '[]', '{"entry":"missing.tsx"}', '{"entry":"../index.tsx"}']) {
        expect(_read({'index.tsx': _demo, 'script.json': bad}).ok, false, reason: bad);
      }
      expect(
          _read({
            'index.tsx': Uint8List.fromList([255])
          }).ok,
          false);
      expect(
          ScriptingPackageImporter.importFromArchiveBytes(_zip({'index.tsx': _demo}), subdirFilter: 'gone')
              .ok,
          false);
    });
    test('collection of exported packages is bounded and partial failures stay visible', () {
      final a = _zip({'index.tsx': _demo});
      final b = _zip({'index.tsx': '', 'widget.tsx': _widget});
      final result = _read({
        'bundle/a.scripting': a,
        'bundle/b.scripting': b,
        'bundle/c.scripting': _zip({'index.tsx': ''})
      });
      expect(result.allPackages.length, 2);
      expect(result.warnings.any((w) => w.contains('c.scripting')), true);
      expect(
          _read({
            'a.scripting': _zip({'b.scripting': a})
          }).ok,
          false);
      expect(_read({for (var i = 0; i < 65; i++) '$i.scripting': a}).ok, false);
    });
    test('unsafe paths, aliases, oversized source, corruption and malformed archives fail closed', () {
      for (final key in ['../file.ts', '/absolute.ts', 'a/../file.ts', 'C:/file.ts', 'Index.tsx']) {
        expect(_read({'index.tsx': _demo, key: _demo}).ok, false, reason: key);
      }
      final damaged = _zip({'index.tsx': _demo});
      damaged[30 + 'index.tsx'.length] ^= 1;
      expect(ScriptingPackageImporter.importFromArchiveBytes(damaged).ok, false);
      expect(_read({'index.tsx': 'x' * (2 * 1024 * 1024 + 1)}).ok, false);
      expect(_read({'index.tsx': _demo, for (var i = 0; i < 1024; i++) 'a$i.txt': 'a'}).ok, false);
    });
  });

  group('Review, isolation and recoverable AI workflow', () {
    test('imported copies do not inherit storage IDs, built-in privileges or AI skills', () async {
      final pkg = createBlankScriptingTemplate().copyWith(id: registry.builtInApps.first.id, builtIn: true);
      final result = await registry.reviewText(pkg.toPrettyJson());
      expect(result.ok, true);
      expect(registry.customApps, isEmpty);
      final installed = await registry.installReviewed([result.package!, result.package!]);
      await skills.ensureLoaded();
      expect(installed.map((p) => p.id).toSet().length, 2);
      expect(registry.findById(pkg.id)?.builtIn, true);
      for (final copy in installed) {
        expect(copy.builtIn, false);
        expect(copy.id, isNot(pkg.id));
        expect(skills.skillsForApp(copy.id).every((s) => !s.enabled), true);
        for (final op in ['test', 'inspect', 'open']) {
          final blocked = await GbMiniAppTestRunner.handleDshMiniAppRpc(op: op, payload: {'appId': copy.id});
          expect(blocked['ok'], false);
        }
      }
      final skill = skills.skillsForApp(installed.first.id).first;
      await skills.setSkillEnabled(skill.appId, skill.id, true);
      expect(skills.findSkill(skill.appId, skill.id)!.enabled, true);
      await registry.upsertCustomApp(installed.first.copyWith(name: '替换后的版本'));
      expect(skills.findSkill(skill.appId, skill.id)!.enabled, false);
    });
    test('unreviewed, invalid and explicitly rejected AI edits cannot replace saved files', () async {
      final first = await _build(_demo, approve: _yes);
      expect(first['saved'], true, reason: first.toString());
      final stable = registry.findById('daily')!;
      var reviewed = 0;
      final failed = await _build('$_demo\nexport function runTests(){return false;}', approve: (p) async {
        reviewed++;
        return true;
      });
      expect(failed['retryable'], true);
      expect(failed['saved'], false);
      expect(reviewed, 0);
      expect((await _build(_v2))['saved'], false);
      expect((await _build(_v2, approve: (p) async => false))['saved'], false);
      expect(registry.findById('daily')!.updatedAtMs, stable.updatedAtMs);
      expect(registry.previousVersion('daily'), isNull);
      await registry.ensureLoaded(force: true);
      expect(registry.findById('daily')!.entrySource, _demo);
    });
    test('AI manifest errors are actionable and choosing the entry survives a round trip', () async {
      for (final manifest in ['[]', '{"entry":false}', '{']) {
        final invalid = await _build(_demo, approve: _yes, extra: {
          'files': {'index.tsx': _demo, 'script.json': manifest},
        });
        expect(invalid['saved'], isFalse);
        expect(invalid['error'], contains('script.json:'));
        expect(registry.findById('daily'), isNull);
      }
      final ok = await _build(_demo, approve: _yes, extra: {
        'files': {'other.tsx': _demo, 'script.json': '{"entry":"index.tsx"}'},
        'entryFile': './other.tsx',
      });
      expect(ok['saved'], isTrue, reason: ok.toString());
      final pkg = registry.findById('daily')!;
      final manifest = jsonDecode(pkg.files['script.json']!) as Map;
      expect(manifest['entry'], 'other.tsx');
      expect(manifest.containsKey('_gbAiReview'), isFalse);
      final restored = ScriptingPackageImporter.importFromArchiveBytes(
          ScriptingPackageImporter.exportAsScriptingZipBytes(pkg));
      expect(restored.package?.entryFile, 'other.tsx');
    });
    test('approved changes have a revision, reversible snapshot and stale-write guard', () async {
      await _build(_demo, approve: _yes);
      final old = registry.findById('daily')!;
      final saved = await _build(_v2, base: old.updatedAtMs, approve: (r) async {
        expect(r.changed, ['index.tsx']);
        expect(r.deleted, isEmpty);
        return true;
      });
      expect(saved['saved'], true);
      final revision = saved['revision'] as int;
      expect((await _build(_demo, approve: _yes, base: old.updatedAtMs))['saved'], false);
      expect(await registry.restorePrevious('daily', revision: revision), true);
      expect(registry.findById('daily')!.entrySource, _demo);
      expect(await registry.restorePrevious('daily', revision: revision), false);
      await registry.deleteCustomApp('daily');
      expect(registry.previousVersion('daily'), isNull);
    });
    test('an intervening IDE save wins over a pending AI review', () async {
      await _build(_demo, approve: _yes);
      final result = await _build(_v2, approve: (r) async {
        await registry.upsertCustomApp(r.previous!.copyWith(name: '本地修改'));
        return true;
      });
      expect(result['saved'], false);
      expect(registry.findById('daily')!.name, '本地修改');
      expect(registry.findById('daily')!.entrySource, _demo);
    });
    test('temporary chats and normal drafts remain private and intact', () async {
      final ctrl = GrassBagController();
      addTearDown(ctrl.dispose);
      ctrl.prefillComposerPrompt('保留我的草稿');
      final prompt =
          GbMiniAppAiSkill.buildMainChatPrompt(userInstruction: '打卡', acceptance: '同日去重', isNewApp: true);
      expect(prompt, contains('同日去重'));
      expect(prompt, contains('不要创建或注册 AI 技能'));
      await ctrl.handOffMiniAppToMainChat(prompt: prompt, autoSend: false);
      expect(ctrl.getComposerDraftForActiveHost(), '保留我的草稿');
      final rejected = await _build(_demo,
          state: ctrl.state.copyWith(isTemporaryChat: true),
          approve: (_) async => false);
      expect(rejected['saved'], false);
      expect(registry.findById('daily'), isNull);
      final approved = await _build(_demo,
          state: ctrl.state.copyWith(isTemporaryChat: true), approve: _yes);
      expect(approved['saved'], true);
      expect(registry.findById('daily'), isNotNull);
    });
    test('offline checks never see live host, network, filesystem, user data or cross-app skills', () async {
      final pkg = createBlankScriptingTemplate();
      final bridge = MiniAppHostBridge(package: pkg, persistKv: false, validationOnly: true);
      final engine =
          ScriptingEngine(files: const {}, entryFile: 'index.tsx', hostBindingsBuilder: bridge.buildBindings);
      addTearDown(engine.dispose);
      addTearDown(bridge.dispose);
      final api = bridge.buildBindings(engine);
      for (final key in [
        'fetch',
        'FileManager',
        'WebSocket',
        'Keychain',
        'Notification',
        'CloudSharedData'
      ]) {
        expect(api.containsKey(key), false);
      }
      expect(((api['GrassBag'] as Map)['skills'] as Map).containsKey('invoke'), false);
    });
  });

  Future<void> mount(WidgetTester tester, ProviderContainer container, Widget child) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(UncontrolledProviderScope(
        container: container,
        child: GrassBagUiAdapterScope(
            backend: FlutterImpellerUiBackend.instance,
            child: MaterialApp(
                theme: GrassBagTokens.resolve(GrassBagAccent.teal, Brightness.light).toMaterialTheme(),
                home: child))));
    await tester.pump(const Duration(milliseconds: 600));
  }

  Future<void> settle(WidgetTester tester) async {
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 480));
    await tester.pump(const Duration(milliseconds: 300));
    expect(tester.takeException(), isNull);
  }

  Future<void> tap(WidgetTester tester, String label) async {
    final finder = find.text(label).first;
    await tester.ensureVisible(finder);
    await settle(tester);
    await tester.tap(finder);
    await settle(tester);
    await settle(tester);
  }

  Future<void> teardown(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 6));
  }

  testWidgets(
      'desktop Studio: external source requires an explicit preview and system-only entries stay inert',
      (tester) async {
    final c = ProviderContainer();
    addTearDown(c.dispose);
    final pkg = createBlankScriptingTemplate().copyWith(id: 'gb-import-local');
    await mount(tester, c, MiniAppStudioIdePage(initialPackage: pkg));
    tester.view.physicalSize = const Size(1440, 900);
    await settle(tester);
    expect(find.byType(GbMiniAppHostRunner), findsNothing);
    await tap(tester, '运行预览');
    expect(find.byType(GbMiniAppHostRunner), findsOneWidget);
    await teardown(tester);
    final extension = _read({'intent.tsx': 'export const offline=true;'}).package!;
    final report = await GbMiniAppTestRunner.runFullSuite(extension);
    expect(report.passed, isFalse);
    expect(report.checks.map((item) => item.id), contains('source_only'));
    expect(report.renderedNodeCount, 0);
  });
  test('parallel copies hold distinct snapshots across catalog reloads', () async {
    final saved = await _build(_demo, approve: _yes);
    expect(saved['saved'], isTrue);
    final original = registry.customApps.single;
    final versions = [original, original.copyWith(files: {'index.tsx': _v2})];
    final copies = await Future.wait(versions.map(registry.duplicateApp));
    expect(copies.map((p) => p.id).toSet(), hasLength(2));
    expect(copies.map((p) => p.name).toSet(), hasLength(2));
    expect(registry.customApps, hasLength(3));
    await registry.ensureLoaded(force: true);
    expect(registry.customApps, hasLength(3));
    expect(registry.findById(original.id)!.files['index.tsx'], _demo);
    for (var i = 0; i < copies.length; i++) {
      final loaded = registry.findById(copies[i].id)!;
      expect(loaded.files['index.tsx'], versions[i].files['index.tsx']);
      expect(loaded.updatedAtMs, copies[i].updatedAtMs);
      expect(loaded.requiresSkillConsent, isTrue);
      expect(registry.previousVersion(loaded.id), isNull);
    }
  });

  test('copy identity fits the AI contract and cannot be reused after deletion', () async {
    await _build(_demo, approve: _yes);
    final original = registry.customApps.single.copyWith(id: 'a' * 128);
    final copy = await registry.duplicateApp(original);
    expect(copy.id, matches(RegExp(r'^[a-zA-Z0-9][a-zA-Z0-9_-]{0,127}$')));
    await registry.deleteCustomApp(copy.id);
    final again = await registry.duplicateApp(original);
    expect(again.id, isNot(copy.id));
    expect(again.requiresSkillConsent, isTrue);
    final imported = (await registry.installReviewed([original])).single;
    final externalCopy = await registry.duplicateApp(imported);
    expect(externalCopy.importedCopy, isTrue);
    expect(externalCopy.id, isNot(imported.id));
    expect(externalCopy.requiresSkillConsent, isTrue);
  });

  testWidgets('project menu creates a copy without launching the original or granting actions',
      (tester) async {
    final saved = await tester.runAsync(() => _build(_demo, approve: _yes));
    expect(saved?['saved'], isTrue);
    final source = registry.customApps.single;
    final c = ProviderContainer();
    addTearDown(c.dispose);
    await mount(tester, c, const MiniAppsCenterPage());
    final menu = find.byTooltip('每日记录的更多操作');
    await Scrollable.ensureVisible(tester.element(menu), alignment: .5);
    await settle(tester);
    expect(tester.getSize(menu).shortestSide, greaterThanOrEqualTo(44));
    await tester.tap(menu);
    await settle(tester);
    await tap(tester, '创建副本并定制');
    expect(registry.customApps, hasLength(2));
    final copy = registry.customApps.firstWhere((app) => app.id != source.id);
    expect(copy.name, '每日记录（副本）');
    expect(copy.files, source.files);
    expect(copy.requiresSkillConsent, isTrue);
    expect(find.byType(MiniAppsCenterPage), findsOneWidget);
    expect(find.byType(GbMiniAppHostRunner), findsNothing);
    expect(c.read(appProvider).pendingLaunchMiniApp, isNull);
    await teardown(tester);
  });

  for (final scripting in [true, false]) {
    testWidgets('studio at 320: two primary actions, developer tools open editor, scripting: $scripting',
        (tester) async {
      final c = ProviderContainer();
      addTearDown(c.dispose);
      await mount(tester, c, const MiniAppsCenterPage());
      tester.view.physicalSize = const Size(320, 695);
      await settle(tester);
      final edit = scripting ? '新建 Scripting TSX' : '新建声明式 JSON';
      expect(find.text(edit), findsNothing);
      expect(find.text('从剪贴板导入'), findsNothing);
      expect(find.text('AI 技能中心'), findsNothing);
      expect(tester.getTopLeft(find.text('全部应用')).dy, lessThan(320));
      final developer = find.byKey(const ValueKey('studio-developer-tools'));
      expect(tester.getSize(developer).height, greaterThanOrEqualTo(48));
      expect(tester.getCenter(find.text('AI 创建')).dy,
          closeTo(tester.getCenter(find.text('导入')).dy, 1));
      await tap(tester, '开发工具');
      await tap(tester, edit);
      expect(find.byType(MiniAppStudioIdePage), findsOneWidget);
      expect(tester.widget<MiniAppStudioIdePage>(find.byType(MiniAppStudioIdePage)).initialPackage.isScripting,
          scripting);
      expect(find.text(scripting ? 'TSX' : 'JSON'), findsWidgets);
      if (scripting) expect(find.bySemanticsLabel(RegExp('TypeScript JSX')), findsWidgets);
      tester.view.viewInsets = const FakeViewPadding(bottom: 248);
      await settle(tester);
      expect(find.text('行 1, 列 1'), findsOneWidget);
      expect(registry.customApps, isEmpty);
      await teardown(tester);
    });
  }

  testWidgets('real hub: clipboard import is inert until confirmed and never launches itself',
      (tester) async {
    final c = ProviderContainer();
    addTearDown(c.dispose);
    final messenger = tester.binding.defaultBinaryMessenger;
    int reads = 0;
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method != 'Clipboard.getData') return null;
      reads++;
      return {'text': '// @name 小样例\n$_demo'};
    });
    addTearDown(() => messenger.setMockMethodCallHandler(SystemChannels.platform, null));
    await mount(tester, c, const MiniAppsCenterPage());
    await tap(tester, '导入');
    expect(reads, 0, reason: 'Opening Import must not inspect the clipboard');
    await tap(tester, '从剪贴板导入');
    expect(reads, 1);
    expect(find.text('检查小程序'), findsOneWidget);
    expect(registry.customApps, isEmpty);
    await tap(tester, '取消导入');
    expect(registry.customApps, isEmpty);
    await tap(tester, '导入');
    await tap(tester, '从剪贴板导入');
    await tap(tester, '保存副本，不运行');
    expect(registry.customApps.single.name, '小样例');
    expect(find.byType(MiniAppsCenterPage), findsOneWidget);
    expect(find.byType(GbMiniAppHostRunner), findsNothing);
    expect(c.read(appProvider).pendingLaunchMiniApp, isNull);
    await teardown(tester);
  });
  test('a run link with a URL argument is not a script download', () {
    const run = 'scripting://run/Focus?url=https%3A%2F%2Fexample.invalid%2Fdemo.scripting';
    expect(ScriptingPackageImporter.extractDownloadUrlsFromScriptingLink(run), isEmpty);
    expect(ScriptingPackageImporter.extractDownloadUrlsFromScriptingLink(
        'scripting://import_scripts?url=https%3A%2F%2Fexample.invalid%2Fdemo.scripting'),
        ['https://example.invalid/demo.scripting']);
  });

  testWidgets('real shell: Android run links review exact arguments before a disposable trial',
      (tester) async {
    final c = ProviderContainer();
    addTearDown(c.dispose);
    final ctrl = c.read(appProvider.notifier);
    tester.view.devicePixelRatio = 1;
    const script = '''
import { Script, Text, Button, VStack, useState } from "scripting"
export default function Demo() {
  const [n, setN] = useState(0)
  const q = Script.queryParameters
  return <VStack>
    <Text>{Script.createRunURLScheme("check", { days: q.days })}</Text>
    <Text>{q.label + "/" + typeof q.days + ":" + q.days}</Text>
    <Text>{Script.invocation.source + ":" + (Script.invocation.caller == null ? "none" : "unknown")}</Text>
    <Text>{"轮次" + n}</Text>
    <Button title="记一轮" action={() => setN(n + 1)} />
  </VStack>
}''';
    final pkg = createBlankScriptingTemplate().copyWith(id:'focus',name:'专注计时器',
        files: const {'index.tsx': script});
    await registry.upsertCustomApp(pkg);
    final installed = registry.customApps.single;
    await mount(tester, c, const GrassBagShell());
    tester.view.physicalSize = const Size(320, 695);
    await settle(tester);
    Future<void> incoming() async {
      final item = await GrassBagNativeBridge.instance.decodeIncomingScriptingPayload({
        'kind': 'url',
        'uri': 'scripting://run/专注计时器?label=本周%20记录&days=07&caller=external'
      });
      expect(ScriptingRunLink.parse(item!.uri)?.parameters['label'],'本周 记录');
      expect(ScriptingRunLink.canPreview(installed),true);
      await ctrl.handleIncomingScriptingImport(item);
      await settle(tester);
      await settle(tester);
    }
    await incoming();
    expect(find.text('试用已安装的小程序？'), findsOneWidget);
    expect(find.textContaining('本周 记录'), findsWidgets);
    expect(find.text('记一轮'), findsNothing);
    expect(find.byType(GbMiniAppHostRunner), findsNothing);
    await tap(tester,'取消');
    expect(find.byKey(const ValueKey('chat-miniapp-preview')), findsNothing);
    await incoming();
    await tap(tester,'隔离试用');
    expect(find.byKey(const ValueKey('chat-miniapp-preview')), findsOneWidget);
    expect(find.text('本周 记录/string:07'), findsOneWidget);
    expect(find.text('other:none'), findsOneWidget);
    expect(find.text('scripting://run/check?days=07'), findsOneWidget);
    await tap(tester,'记一轮');
    expect(find.text('轮次1'), findsOneWidget);
    await tap(tester,'结束试用');
    await incoming();
    await tap(tester,'隔离试用');
    expect(find.text('轮次0'), findsOneWidget);
    expect(find.text('轮次1'), findsNothing);
    await tap(tester,'结束试用');
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getKeys().map(prefs.get).join(), isNot(contains('本周 记录')));
    expect(registry.customApps.single, same(installed));
    expect(ctrl.state.pendingMiniAppImports, isEmpty);
    await incoming();
    await registry.upsertCustomApp(pkg.copyWith(name:'已更改'));
    await tap(tester,'隔离试用');
    expect(find.byKey(const ValueKey('chat-miniapp-preview')), findsNothing);
    await registry.upsertCustomApp(pkg);
    await registry.upsertCustomApp(pkg.copyWith(id:'other'));
    await incoming();
    expect(find.text('隔离试用'), findsNothing);
    expect(find.byKey(const ValueKey('chat-miniapp-preview')), findsNothing);
    await teardown(tester);
  });

  test('script link format: exact names, literal strings, no ambiguous arguments or extension entry', () {
    final encoded = ScriptingRunLink.forName('写作 + 音乐');
    final link = ScriptingRunLink.parse('$encoded?name=A%2BB+%26+C&flag=false&n=01&empty=');
    expect(link?.name, '写作 + 音乐');
    expect(link?.parameters, {'name':'A+B & C','flag':'false','n':'01','empty':''});
    for (final raw in [
      'scripting://run_single/Test',
      'scripting://open/Test',
      'scripting://run/',
      'scripting://run/a/b',
      'scripting://run/a%2Fb',
      'scripting://run/Test?a=one&%61=two',
      'scripting://run/Test?x=%00',
      'scripting://run/Test?x=%FF',
      'scripting://run/Test?x=%',
      'scripting://run/Test?x=${'a'*513}',
      'scripting://run/Test?${List.generate(17,(i)=>"k$i=v").join("&")}',
    ]) {
      expect(ScriptingRunLink.parse(raw), isNull);
      expect(ScriptingPackageImporter.extractDownloadUrlsFromScriptingLink(raw), isEmpty);
    }
    expect(ScriptingRunLink.canPreview(_read({'widget.tsx':_widget}).package!),false);
    expect(ScriptingRunLink.canPreview(_read({'intent.tsx':'export const value=true;'}).package!),false);
  });

  test('temporary: neither queued nor incoming run links survive a mode switch', () async {
    final ctrl = GrassBagController();
    addTearDown(ctrl.dispose);
    const url = IncomingScriptingPayload(kind:'url',uri:'scripting://run/Focus?minutes=25');
    await ctrl.handleIncomingScriptingImport(url);
    expect(ctrl.state.pendingMiniAppImports, hasLength(1));
    ctrl.startTemporaryChat(announce:false);
    expect(ctrl.state.pendingMiniAppImports, isEmpty);
    await ctrl.handleIncomingScriptingImport(url);
    expect(ctrl.state.pendingMiniAppImports, isEmpty);
    ctrl.exitTemporaryChat(silent:true);
    expect(ctrl.takeIncomingMiniApp(), isNull);
  });

  testWidgets('Android project menu copies a name-only run link without code or data', (tester) async {
    final c = ProviderContainer();
    addTearDown(c.dispose);
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final writes = <String>[];
    messenger.setMockMethodCallHandler(SystemChannels.platform,(call)async{
      if(call.method == 'Clipboard.setData') writes.add((call.arguments as Map)['text'] as String);
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(SystemChannels.platform,null));
    await registry.upsertCustomApp(createBlankScriptingTemplate().copyWith(id:'daily',name:'每日记录'));
    await mount(tester,c,const MiniAppsCenterPage());
    final menu = find.byTooltip('每日记录的更多操作');
    await Scrollable.ensureVisible(tester.element(menu),alignment:.5);
    await settle(tester);
    await tester.tap(menu);
    await settle(tester);
    expect(writes, isEmpty);
    await tap(tester,'复制试用链接');
    expect(writes, ['scripting://run/${Uri.encodeComponent("每日记录")}']);
    expect(find.byType(GbMiniAppHostRunner), findsNothing);
    await teardown(tester);
  });

  testWidgets('real shell: external URL prompts before download and AI review precedes a write',
      (tester) async {
    final c = ProviderContainer();
    addTearDown(c.dispose);
    final ctrl = c.read(appProvider.notifier);
    await mount(tester, c, const GrassBagShell());
    await ctrl.handleIncomingScriptingImport(
        const IncomingScriptingPayload(kind: 'url', uri: 'https://example.invalid/demo.scripting'));
    await settle(tester);
    await settle(tester);
    expect(find.text('下载后先检查'), findsOneWidget);
    await tap(tester, '取消');
    expect(registry.customApps, isEmpty);
    Map<String, dynamic>? reply;
    _build(_demo, approve: ctrl.reviewMiniAppBuild).then((value) {
      reply = value;
    });
    await settle(tester);
    await settle(tester);
    expect(find.text('保存 AI 新项目？'), findsOneWidget);
    expect(registry.customApps, isEmpty);
    await tap(tester, '确认保存');
    expect(reply?['saved'], true, reason: reply?.toString());
    expect(find.byType(GbMiniAppHostRunner), findsNothing);
    await teardown(tester);
  });
  test('tool checks do not confuse HTTP success, partial registration or old hosts with a ready workflow',
      () {
    expect(MiniAppToolAccess.fromResponse({'ok': true, 'registeredTools': 6}).canBuild, false);
    for (final reason in ['offline', 'legacy', 'ambiguous', 'unregistered']) {
      final status = MiniAppToolAccess.fromResponse({
        'ok': true,
        'capabilities': {'ready': false, 'reason': reason, 'protocol': 2}
      });
      expect(status.canBuild || status.canInvoke, false);
      expect(status.message, isNotEmpty);
    }
    final status = MiniAppToolAccess.fromResponse({
      'ok': true,
      'capabilities': {
        'ready': true,
        'protocol': 2,
        'tools': ['miniapp_list', 'miniapp_call_skill']
      }
    });
    expect(status.canBuild, false);
    expect(status.canInvoke, true);
    final authorOnly = MiniAppToolAccess.fromResponse({
      'ok': true,
      'capabilities': {
        'ready': true,
        'protocol': 2,
        'tools': ['miniapp_list', 'miniapp_inspect', 'miniapp_build']
      }
    });
    expect(authorOnly.canBuild, true);
    expect(authorOnly.canInvoke, false);
    expect(authorOnly.invocationMessage, contains('未提供技能调用工具'));
  });

  test('one-shot proposals reject stale sessions, changed code, conflicts and expiry without writes',
      () async {
    final drafts = MiniAppReviewQueue();
    addTearDown(drafts.clear);
    var current = true;
    var reviews = 0;
    Future<Map<String, dynamic>> call(Map<String, dynamic> payload, {MiniAppReviewQueue? queue}) =>
        GbMiniAppTestRunner.handleDshMiniAppRpc(
            op: 'build',
            payload: payload,
            reviews: queue ?? drafts,
            stillCurrent: () => current,
            approveBuild: (_) async {
              reviews++;
              return true;
            });
    final source = {
      'appId': 'count',
      'files': {'index.tsx': _demo}
    };
    final first = await call(source);
    expect(first['saved'], false);
    final ticket = {'proposalId': first['proposalId']};
    expect((await call({...ticket, ...source}))['ok'], false);
    current = false;
    expect((await call(ticket))['ok'], false);
    current = true;
    drafts.clear();
    expect((await call(ticket))['ok'], false);
    final expired = MiniAppReviewQueue(ttl: const Duration(milliseconds: 1));
    addTearDown(expired.clear);
    final late = await call(source, queue: expired);
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect((await call({'proposalId': late['proposalId']}, queue: expired))['ok'], false);
    expect(registry.customApps, isEmpty);
    expect(reviews, 0);
    final second = await call(source);
    final saved = await call({'proposalId': second['proposalId']});
    expect(saved['saved'], true);
    expect((await call(source))['ok'], false, reason: 'edits require baseRevision');
    final edit = await call({
      ...source,
      'baseRevision': saved['revision'],
      'files': {'index.tsx': _v2}
    });
    final pkg = registry.findById('count')!;
    await registry.upsertCustomApp(pkg.copyWith(name: '用户刚编辑过'));
    expect((await call({'proposalId': edit['proposalId']}))['saved'], false);
    expect(registry.findById('count')!.name, '用户刚编辑过');
    expect(reviews, 1);
  });

  test('inspect reads long source with Unicode without clipping a surrogate or mixing revisions', () async {
    final large = '// ${'a' * 4604}🌱${'b' * 18200}\n$_demo';
    expect((await _build(large, approve: _yes))['saved'], true);
    Future<Map<String, dynamic>> read([Map<String, dynamic> args = const {}]) =>
        GbMiniAppTestRunner.handleDshMiniAppRpc(op: 'inspect', payload: {'appId': 'daily', ...args});
    final manifest = await read();
    expect(manifest['fileNames'], contains('index.tsx'));
    expect(manifest['files'], isNull);
    final page = await read({'file': 'index.tsx'});
    expect(page['nextOffset'], 4607);
    expect((await read({'file': 'index.tsx', 'offset': 4607, 'revision': 0}))['ok'], false);
    var full = page['source'] as String;
    var next = page['nextOffset'];
    while (next != null) {
      final piece = await read({'file': 'index.tsx', 'offset': next, 'revision': page['revision']});
      expect(piece['ok'], true);
      full += piece['source'] as String;
      next = piece['nextOffset'];
    }
    expect(full, large);
  });

  testWidgets('author starts from a single goal, shows optional settings and protects an existing draft',
      (tester) async {
    final c = ProviderContainer();
    addTearDown(c.dispose);
    final ctrl = c.read(appProvider.notifier);
    ctrl.prefillComposerPrompt('别覆盖原草稿');
    await mount(tester, c, const MiniAppsCenterPage());
    await tap(tester, 'AI 创建');
    expect(find.text('Scripting TSX（推荐）'), findsNothing);
    expect(find.text('一句话描述想法，AI 自动设计、校验并热预览'), findsOneWidget);
    await tap(tester, '习惯打卡');
    await tap(tester, '交给 AI 开始制作');
    expect(find.textContaining('主对话有未发送的草稿'), findsOneWidget);
    expect(ctrl.getComposerDraftForActiveHost(), '别覆盖原草稿');
    final advanced = find.textContaining('高级设置').first;
    await tester.ensureVisible(advanced);
    await tester.tap(advanced);
    await settle(tester);
    expect(find.text('Scripting TSX（推荐）'), findsOneWidget);
    expect(find.textContaining('同一天重复打卡'), findsOneWidget);
    await teardown(tester);
  });

  testWidgets('every shipped Skill TSX block works in the installed Android runner, including re-open',
      (tester) async {
    final c = ProviderContainer();
    addTearDown(c.dispose);
    final examples = RegExp(r'(~~~|```)tsx\n([\s\S]*?)\n\1').allMatches(GbMiniAppAiSkill.skillMarkdown);
    expect(examples.length, 2, reason: 'Each new example needs a real interaction below.');
    var i = 0;
    for (final example in examples) {
      final counter = i++ == 0;
      final request = _build(example.group(2)!, approve: _yes,
          extra: {'appId': 'skill_example_$i', 'name': '示例$i', 'runTests': true});
      await settle(tester);
      final result = await request;
      expect(result['saved'], true, reason: result['testMarkdown'] ?? result.toString());
      expect((result['testReport']['checks'] as List).any(
          (check) => check['stage'] == 'custom_test' && check['status'] == 'pass'), true);
      final pkg = registry.findById(result['appId'])!;
      Future<void> openInstalled() async {
        await mount(tester, c, GbMiniAppHostRunner(package: pkg));
        await settle(tester);
      }
      await openInstalled();
      if (counter) {
        expect(find.text('0'), findsOneWidget);
        await tap(tester, '记一次');
        await tap(tester, '记一次');
      } else {
        expect(find.text('还没有待办'), findsOneWidget);
        final field = find.byType(EditableText);
        expect(field, findsOneWidget);
        await tester.enterText(field, ' 读书 ');
        await settle(tester);
        await tap(tester, '添加');
        expect(tester.widget<EditableText>(field).controller.text, isEmpty);
        expect(find.text('还没有待办'), findsNothing);
        await tester.enterText(field, '散步');
        await settle(tester);
        await tap(tester, '添加');
        await tap(tester, '添加');
      }
      void expectValue() {
        expect(find.text(counter ? '2' : '读书'), findsOneWidget);
        if (!counter) expect(find.text('散步'), findsOneWidget);
      }
      expectValue();
      await teardown(tester);
      await openInstalled();
      expectValue();
      await teardown(tester);
    }
  });

  testWidgets('review trial uses the actual TSX renderer without installing code or leaving trial state',
      (tester) async {
    final c = ProviderContainer();
    addTearDown(c.dispose);
    final ctrl = c.read(appProvider.notifier);
    await mount(tester, c, const GrassBagShell());
    final queue = MiniAppReviewQueue();
    addTearDown(queue.clear);
    final code = GbMiniAppAiSkill.skillMarkdown
        .split('~~~tsx\n')[1]
        .split('~~~')[0]
        .replaceFirst('<VStack>', '<VStack><Image url="https://example.invalid/never-fetch" />');
    Future<Map<String, dynamic>> request(Map<String, dynamic> payload) =>
        GbMiniAppTestRunner.handleDshMiniAppRpc(
            op: 'build', payload: payload, reviews: queue, approveBuild: ctrl.reviewMiniAppBuild);
    Map<String, dynamic>? result;
    request({
      'appId': 'trial',
      'files': {'index.tsx': code}
    }).then((r) => result = r);
    await settle(tester);
    expect(result?['saved'], false, reason: result.toString());
    expect(find.text('确认保存'), findsNothing);
    final id = result!['proposalId'];
    request({'proposalId': id}).then((r) => result = r);
    await settle(tester);
    await settle(tester);
    expect(find.byType(ScriptingVNodeRenderer), findsNothing);
    await tap(tester, '试用草稿');
    expect(find.byType(ScriptingVNodeRenderer), findsOneWidget);
    expect(find.text('试用中已隔离：Image'), findsOneWidget);
    expect(find.text('草稿预览 · 未保存'), findsOneWidget);
    final page = tester.getSize(find.byKey(const ValueKey('chat-miniapp-preview')));
    final canvas = tester.getSize(find.byKey(const ValueKey('miniapp-trial-viewport')));
    expect(canvas.width, page.width);
    expect(canvas.height, greaterThan(page.height * .8));
    expect(find.text('确认保存'), findsNothing);
    expect(find.text('0'), findsOneWidget);
    await tap(tester, '记一次');
    expect(find.text('1'), findsOneWidget);
    expect(registry.customApps, isEmpty);
    await tap(tester, '结束试用');
    await tap(tester, '试用草稿');
    expect(find.text('0'), findsOneWidget);
    await tester.binding.handlePopRoute();
    await settle(tester);
    expect(find.text('试用草稿'), findsOneWidget);
    await tap(tester, '暂不保存');
    expect(result?['saved'], false);
    expect(result?['retryable'], false);
    expect(registry.customApps, isEmpty);
    await teardown(tester);
  });

  testWidgets('trial expiration removes just its two routes; a later dialog remains on top',
      (tester) async {
    final c = ProviderContainer();
    addTearDown(c.dispose);
    final ctrl = c.read(appProvider.notifier);
    await mount(tester, c, const GrassBagShell());
    Map<String, dynamic>? result;
    _build(_demo, approve: ctrl.reviewMiniAppBuild).then((r) => result = r);
    await settle(tester);
    await tap(tester, '试用草稿');
    final navigator = Navigator.of(tester.element(find.text('结束试用')));
    navigator.push(MaterialPageRoute<void>(builder: (_) => const Scaffold(body: Text('保留此页面'))));
    await settle(tester);
    await tester.pump(const Duration(seconds: 117));
    await settle(tester);
    expect(result?['saved'], false);
    expect(find.text('保留此页面'), findsOneWidget);
    navigator.pop();
    await settle(tester);
    expect(find.text('试用草稿'), findsNothing);
    expect(find.text('结束试用'), findsNothing);
    expect(registry.customApps, isEmpty);
    await teardown(tester);
  });

  testWidgets('switching away rejects the open draft and destroys its preview', (tester) async {
    final c = ProviderContainer();
    addTearDown(c.dispose);
    final ctrl = c.read(appProvider.notifier);
    await mount(tester, c, const GrassBagShell());
    Map<String, dynamic>? result;
    _build(_demo, approve: ctrl.reviewMiniAppBuild).then((r) => result = r);
    await settle(tester);
    await tap(tester, '试用草稿');
    ctrl.startTemporaryChat(announce: false);
    await settle(tester);
    expect(result?['saved'], false);
    expect(find.text('试用草稿'), findsNothing);
    expect(find.text('结束试用'), findsNothing);
    expect(registry.customApps, isEmpty);
    ctrl.exitTemporaryChat(silent: true);
    await teardown(tester);
  });

  testWidgets('deleted source is inspectable; backing out does not apply the proposal', (tester) async {
    const deleted = 'retiring this note';
    final first = (await tester.runAsync(() => _build(_demo, approve: _yes, extra: {
      'files': {'index.tsx': _demo, 'notes.txt': deleted},
    })))!;
    expect(first['saved'], isTrue);
    final c = ProviderContainer();
    addTearDown(c.dispose);
    final ctrl = c.read(appProvider.notifier);
    await mount(tester, c, const GrassBagShell());
    Map<String, dynamic>? result;
    _build(_v2, base: first['revision'] as int, approve: ctrl.reviewMiniAppBuild,
        extra: {'deleteFiles': ['notes.txt']}).then((r) => result = r);
    await settle(tester);
    final delayedTap = tester.widget<GrassBagPrimaryGlassButton>(
        find.widgetWithText(GrassBagPrimaryGlassButton, '确认保存')).onTap!;
    await tap(tester, '删除：notes.txt');
    // A pointer-up queued by the underlying sheet must not approve the
    // proposal or dismiss the detail route during its transition.
    delayedTap();
    await settle(tester);
    expect(result, isNull);
    expect(find.text('删除文件  ·  只读，尚未保存'), findsOneWidget);
    expect(find.text(deleted, findRichText: true), findsWidgets);
    expect(find.text('确认保存'), findsNothing);
    await tester.tap(find.byTooltip('返回'));
    await settle(tester);
    expect(find.text('删除文件  ·  只读，尚未保存'), findsNothing);
    await tap(tester, '暂不保存');
    expect(result?['saved'], isFalse);
    expect(registry.customApps.single.files['notes.txt'], deleted);
    expect(registry.customApps.single.files['index.tsx'], _demo);
    await teardown(tester);
  });

  for (final timeout in [false, true]) {
    testWidgets('source review expires without authorizing a save: ${timeout ? 'deadline' : 'new chat scope'}',
        (tester) async {
      final c = ProviderContainer();
      addTearDown(c.dispose);
      final ctrl = c.read(appProvider.notifier);
      await mount(tester, c, const GrassBagShell());
      Map<String, dynamic>? result;
      _build(_demo, approve: ctrl.reviewMiniAppBuild).then((r) => result = r);
      await settle(tester);
      await tap(tester, '新增：index.tsx');
      expect(find.text('逐行对比'), findsOneWidget);
      expect(find.text(_demo, findRichText: true), findsWidgets);
      if (timeout) {
        final nav = Navigator.of(tester.element(find.text('逐行对比')));
        nav.push(MaterialPageRoute<void>(builder: (_) => const Scaffold(body: Text('另一个页面'))));
        await settle(tester);
        await tester.pump(const Duration(seconds: 117));
        await settle(tester);
        expect(find.text('另一个页面'), findsOneWidget);
        nav.pop();
      } else {
        ctrl.startTemporaryChat(announce: false);
      }
      await settle(tester);
      expect(result?['saved'], isFalse);
      expect(find.text(_demo, findRichText: true), findsNothing);
      expect(find.text('试用草稿'), findsNothing);
      expect(registry.customApps, isEmpty);
      if (!timeout) ctrl.exitTemporaryChat(silent: true);
      await teardown(tester);
    });
  }

  testWidgets('cold chat link matches host, session and revision, and unlink does not delete the app',
      (tester) async {
    final first = (await tester.runAsync(() => _build(_demo, approve: _yes)))!;
    final revision = first['revision'] as int;
    final c = ProviderContainer();
    addTearDown(c.dispose);
    final ctrl = c.read(appProvider.notifier);
    final id = ctrl.state.activeHostId;
    const sid = 'ordinary-saved';
    await GrassBagStorage.instance.saveHostContexts({
      id: {'miniAppProjects': {sid: {'id': 'daily', 'revision': revision}}}
    });
    GrassBagController.preloadedInitialHostContexts = await GrassBagStorage.instance.loadHostContexts();
    addTearDown(() => GrassBagController.preloadedInitialHostContexts = null);
    final second = ProviderContainer();
    addTearDown(second.dispose);
    final restored = second.read(appProvider.notifier);
    await mount(tester, second, const GrassBagShell());
    restored.state = restored.state.copyWith(activeSessionId: sid);
    await settle(tester);
    expect(restored.chatProject?.updatedAtMs, revision);
    expect(find.text('打开小程序'), findsOneWidget);
    restored.state = restored.state.copyWith(activeSessionId: 'not-linked');
    await settle(tester);
    expect(restored.chatProject, isNull);
    expect(find.text('打开小程序'), findsNothing);
    restored.state = restored.state.copyWith(activeSessionId: sid);
    await settle(tester);
    await tester.tap(find.byTooltip('解除小程序关联'));
    await settle(tester);
    expect(restored.chatProject, isNull);
    expect(registry.customApps.single.id, 'daily');
    final saved = await GrassBagStorage.instance.loadHostContexts();
    expect(saved[id]?['miniAppProjects'], isNull);
    await teardown(tester);
  });

  testWidgets('enabled AI skill still needs explicit one-time review; handler errors stay failures',
      (tester) async {
    final c = ProviderContainer();
    addTearDown(c.dispose);
    final ctrl = c.read(appProvider.notifier);
    await mount(tester, c, const GrassBagShell());
    final queue = MiniAppReviewQueue();
    addTearDown(queue.clear);
    final payload = {
      'appId': 'demo-skill',
      'files': {
        'index.tsx': _demo,
        'skills.ts': '''export function check(args) {
          return {ok:false,error:"没有这条记录"}
        }''',
        'script.json': jsonEncode({
          'name': '试用账本',
          'skills': [
            {
              'id': 'check',
              'name': '检查记录',
              'entry': 'skills.ts',
              'handler': 'check',
              'parameters': {
                'tag': {
                  'type': 'string',
                  'required': true,
                  'enum': ['午餐', '晚餐']
                }
              }
            }
          ]
        })
      },
    };
    Map<String, dynamic>? result;
    GbMiniAppTestRunner.handleDshMiniAppRpc(op: 'build', payload: payload, approveBuild: _yes)
        .then((r) => result = r);
    await settle(tester);
    expect(result?['saved'], true, reason: result.toString());
    await skills.setSkillEnabled('demo-skill', 'check', true);
    Future<Map<String, dynamic>> run(Object args) => GbMiniAppTestRunner.handleDshMiniAppRpc(
        op: 'call_skill',
        payload: {'appId': 'demo-skill', 'skillId': 'check', 'args': args},
        reviews: queue,
        approveSkill: ctrl.reviewMiniAppSkill);
    for (final args in [
      '午餐',
      <String, dynamic>{},
      {'tag': '早餐'}
    ]) {
      expect((await run(args))['ok'], false);
      expect(find.text('允许本次调用？'), findsNothing);
    }
    run({'tag': '午餐'}).then((r) => result = r);
    await settle(tester);
    expect(find.textContaining('午餐'), findsOneWidget);
    await tap(tester, '取消调用');
    expect(result?['ok'], false);
    expect(result?['retryable'], false);
    run({'tag': '晚餐'}).then((r) => result = r);
    await settle(tester);
    await tap(tester, '允许一次');
    expect(result?['ok'], false);
    expect(result?['error'], contains('没有这条记录'));
    await teardown(tester);
  });
}
