import 'dart:async';
import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/data/grassbag_storage.dart';
import 'package:grassbag/main.dart' show GrassBagApp;
import 'package:grassbag/services/native_bridge.dart';
import 'package:grassbag/state/app_state.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui/features/mini_app_changes_page.dart';
import 'package:grassbag/ui/features/mini_app_ide_core.dart';
import 'package:grassbag/ui/features/mini_apps_page.dart';
import 'package:grassbag/ui/shell/grassbag_shell.dart';
import 'package:grassbag/ui_adapter/ui_adapter.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _name = '每日专注';
const _copy = '每日专注（导入）';
const _one =
    'import { Text } from "scripting"; export default function App(){ return <Text>原版四轮</Text> }';
const _two =
    'import { Text } from "scripting"; export default function App(){ return <Text>新版六轮</Text> }';
final _original = createBlankScriptingTemplate().copyWith(
    id: 'focus',
    name: _name,
    version: '1.0',
    files: const {'index.tsx': _one},
    permissions: const [],
    scriptingMeta: const {});
final _incoming = _original
    .copyWith(version: '2.0', files: const {'index.tsx': _two}, permissions: const ['clipboard']);

Future<void> _frames(WidgetTester t) async {
  await t.pump();
  for (final ms in [17, 60, 230, 380, 450]) {
    await t.pump(Duration(milliseconds: ms));
  }
  expect(t.takeException(), isNull);
}

Future<void> _tap(WidgetTester t, String label) async {
  final button = find.text(label).first;
  expect(button, findsOneWidget);
  await Scrollable.ensureVisible(t.element(button), alignment: .5);
  await _frames(t);
  await t.tap(button);
  await _frames(t);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final reg = GbMiniAppRegistry.instance;
  final store = GrassBagStorage.instance;
  setUp(() async {
    GrassBagController.disableAutoAppUpdateCheck = true;
    SharedPreferences.setMockInitialValues({});
    store.resetCacheForTest();
    reg.resetForTest();
    GbMiniAppSkillRegistry.instance.resetForTest();
    GbMiniAppPermissionManager.instance.resetForTest();
    await reg.upsertCustomApp(_original);
  });

  Future<GrassBagController> openReview(WidgetTester t, {bool narrow = false, String? raw}) async {
    t.view.devicePixelRatio = 1;
    t.view.physicalSize = narrow ? const Size(320, 695) : const Size(412, 915);
    t.platformDispatcher.textScaleFactorTestValue = narrow ? 1.7 : 1;
    addTearDown(t.view.reset);
    addTearDown(t.platformDispatcher.clearTextScaleFactorTestValue);
    final ctrl = GrassBagController();
    final scope = ProviderContainer(overrides: [appProvider.overrideWith((_) => ctrl)]);
    addTearDown(scope.dispose);
    ctrl.setGlassTier(GrassBagGlassTier.solid);
    ctrl.setDark(narrow);
    ctrl.state = ctrl.state.copyWith(onboardingCompleted: true);
    final messenger = t.binding.defaultBinaryMessenger;
    final payload = raw ?? _incoming.toPrettyJson();
    var reads = 0;
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method != 'Clipboard.getData') return null;
      reads++;
      return {'text': payload};
    });
    addTearDown(() => messenger.setMockMethodCallHandler(SystemChannels.platform, null));
    await t.pumpWidget(UncontrolledProviderScope(
        container: scope, child: const GrassBagApp(skipLaunchGate: true)));
    await _frames(t);
    final nav = Navigator.of(t.element(find.byType(GrassBagShell)));
    unawaited(nav.push(MaterialPageRoute<void>(builder: (_) => const MiniAppsCenterPage())));
    await _frames(t);
    await _tap(t, '导入');
    expect(reads, 0);
    await _tap(t, '从剪贴板导入');
    await _frames(t);
    expect(reads, 1);
    expect(find.text('检查小程序'), findsOneWidget);
    expect(reg.customApps, hasLength(1));
    expect(find.byType(GbMiniAppHostRunner), findsNothing);
    return ctrl;
  }

  Future<void> end(WidgetTester t) async {
    await t.pumpWidget(const SizedBox.shrink());
    await t.pump(const Duration(seconds: 12));
  }

  testWidgets('real app: a second import must not break the original name-only run link',
      (t) async {
    final original = reg.customApps.single;
    final ctrl = await openReview(t);
    await _tap(t, '保存副本，不运行');
    expect(reg.customApps, hasLength(2));
    expect(find.byType(GbMiniAppHostRunner), findsNothing);
    expect(reg.findById('focus'), same(original));
    await t.binding.handlePopRoute();
    await _frames(t);
    Future<void> preview(String name, String expected) async {
      await ctrl.handleIncomingScriptingImport(
          IncomingScriptingPayload(kind: 'url', uri: ScriptingRunLink.forName(name)));
      await _frames(t);
      await _frames(t);
      expect(find.text('试用已安装的小程序？'), findsOneWidget);
      await _tap(t, '隔离试用');
      expect(find.text(expected), findsOneWidget);
      await _tap(t, '结束试用');
    }

    await preview(_name, '原版四轮');
    await preview(_copy, '新版六轮');
    final copy = reg.customApps.first;
    expect(copy.name, _copy);
    expect(copy.importedCopy, isTrue);
    expect(copy.files, _incoming.files);
    expect(MiniAppHome.eligible(copy), isFalse);
    expect(reg.previousVersion(original.id), isNull);
    await end(t);
    reg.resetForTest();
    await reg.ensureLoaded();
    expect(reg.customApps.map((p) => p.name), [_copy, _name]);
  });

  testWidgets(
      'real app: same name shows a side-by-side version, capability and file check before save',
      (t) async {
    await openReview(t);
    expect(find.textContaining(_copy), findsOneWidget);
    expect(find.textContaining('本机 1.0'), findsOneWidget);
    expect(find.textContaining('新增权限：系统剪贴板'), findsOneWidget);
    expect(find.textContaining('系统剪贴板'), findsOneWidget);
    expect(find.text('未识别到特殊权限'), findsNothing);
    await _tap(t, '查看 1 个文件差异');
    expect(find.byType(MiniAppChangesPage), findsOneWidget);
    expect(find.textContaining('原版四轮', findRichText: true), findsWidgets);
    expect(find.textContaining('新版六轮', findRichText: true), findsWidgets);
    await t.binding.handlePopRoute();
    await _frames(t);
    await _tap(t, '取消导入');
    expect(reg.customApps.single.id, 'focus');
    expect(reg.previousVersion('focus'), isNull);
    await end(t);
  });

  testWidgets('keep existing requested permissions visible alongside new ones, once each',
      (t) async {
    await reg.upsertCustomApp(_original.copyWith(permissions: const ['storage']));
    final next = _incoming.copyWith(permissions: const ['storage', 'clipboard']);
    await openReview(t, raw: next.toPrettyJson());
    expect(find.textContaining('新增权限：系统剪贴板'), findsOneWidget);
    expect(find.textContaining('系统剪贴板'), findsOneWidget);
    expect(find.textContaining('本地键值存储'), findsOneWidget);
    expect(find.text('其他可能用到的权限'), findsOneWidget);
    await _tap(t, '取消导入');
    await end(t);
  });

  testWidgets('real app: a concurrent edit invalidates a pending import', (t) async {
    await openReview(t);
    await reg.upsertCustomApp(_original.copyWith(version: '3.0'));
    await _frames(t);
    if (find.text('保存副本，不运行').evaluate().isNotEmpty) await _tap(t, '保存副本，不运行');
    expect(reg.customApps.single.version, '3.0');
    await end(t);
  });

  testWidgets('real app: switching to Temporary invalidates any open import', (t) async {
    final c = await openReview(t);
    c.startTemporaryChat(announce: false);
    await _frames(t);
    if (find.text('保存副本，不运行').evaluate().isNotEmpty) await _tap(t, '保存副本，不运行');
    expect(reg.customApps, hasLength(1));
    expect(c.state.pendingMiniAppImports, isEmpty);
    c.exitTemporaryChat(silent: true);
    await end(t);
  });

  test('same-name archive batches keep each name unique, preserving every existing ID', () async {
    final zip = ScriptingPackageImporter.buildStoredZip({
      for (final folder in ['first', 'second']) ...{
        '$folder/script.json': Uint8List.fromList(
            utf8.encode(jsonEncode({'name': _name, 'id': 'focus', 'version': '2.0'}))),
        '$folder/index.tsx': Uint8List.fromList(utf8.encode(_two)),
      }
    });
    final parsed = await reg.reviewBytes(zip, fileName: '专注合集.scripting');
    expect(parsed.ok, isTrue);
    expect(parsed.allPackages, hasLength(2));
    final existing = reg.customApps.single;
    final copies = await reg.installReviewed(parsed.allPackages);
    expect(copies.map((p) => p.name), [_copy, '每日专注（导入 2）']);
    expect(copies.map((p) => p.id).toSet(), hasLength(2));
    expect(copies.every((p) => p.importedCopy), isTrue);
    expect(reg.findById('focus'), same(existing));
  });
  test('only checked rows install under the exact displayed names; no old storage or grants',
      () async {
    final permissions = GbMiniAppPermissionManager.instance;
    await store.saveMiniAppKv('focus', {'count': 3});
    await permissions.setGrant('focus', GbMiniAppPermission.clipboard, GbPermissionGrant.denied);
    final plan =
        MiniAppImportPlan(reg.allApps, [_incoming, _incoming, _incoming.copyWith(name: _copy)]);
    expect(plan.items.map((item) => item.localName), ['每日专注（导入 2）', '每日专注（导入 3）', _copy]);
    expect(plan.items.first.differences, ['index.tsx']);
    expect(reg.customApps, hasLength(1));
    final copies = await reg.installSelection(plan, {1}, stillCurrent: () => true);
    final copy = copies!.single;
    expect(copy.name, plan.items[1].localName);
    expect((await store.loadMiniAppKv('focus'))['count'], 3);
    expect(await store.loadMiniAppKv(copy.id), isEmpty);
    expect(await store.loadMiniAppPermissions(copy.id), isEmpty);
    expect(
        permissions.grantState('focus', GbMiniAppPermission.clipboard), GbPermissionGrant.denied);
    expect(permissions.grantState(copy.id, GbMiniAppPermission.clipboard), GbPermissionGrant.ask);
    expect(await reg.installSelection(plan, {0}, stillCurrent: () => true), isNull);
    expect(reg.customApps, hasLength(2));
  });

  test('same name is not provenance: ambiguous predecessors, Unicode and expired review', () async {
    await reg.upsertCustomApp(_original.copyWith(id: 'other'));
    final p = MiniAppImportPlan(reg.allApps, [_incoming]);
    expect(p.items.single.sameNameCount, 2);
    expect(p.items.single.previous, isNull);
    expect(p.items.single.differences, isEmpty);
    expect(await reg.installSelection(p, {0}, stillCurrent: () => false), isNull);
    final long = '🌿' * 64;
    final a = _incoming.copyWith(name: long);
    final batch = MiniAppImportPlan(reg.allApps, [a, a, a, _incoming.copyWith(name: 'bad/name')]);
    final names = batch.items.map((item) => item.localName);
    expect(names.toSet(), hasLength(4));
    for (final name in names) {
      expect(ScriptingRunLink.parse(ScriptingRunLink.forName(name))?.name, name);
      expect(name.length, lessThanOrEqualTo(128));
      expect(name, isNot(contains('�')));
    }
    expect(reg.customApps, hasLength(2));
  });

  test('a pending concurrent change invalidates comparison inside the registry write lock',
      () async {
    final p = MiniAppImportPlan(reg.allApps, [_incoming]);
    final saving = reg.upsertCustomApp(_original.copyWith(version: '3.0'));
    final import = reg.installSelection(p, {0}, stillCurrent: () => true);
    await saving;
    expect(await import, isNull);
    expect(reg.customApps.single.version, '3.0');
  });

  test('Temporary contains neither queued imports nor incoming file data', () async {
    final ctrl = GrassBagController();
    addTearDown(ctrl.dispose);
    final file = IncomingScriptingPayload(
        kind: 'file', name: '示例.tsx', bytes: Uint8List.fromList(utf8.encode(_one)));
    const link =
        IncomingScriptingPayload(kind: 'url', uri: 'https://example.invalid/sample.scripting');
    await ctrl.handleIncomingScriptingImport(file);
    await ctrl.handleIncomingScriptingImport(link);
    expect(ctrl.state.pendingMiniAppImports, hasLength(2));
    ctrl.startTemporaryChat(announce: false);
    expect(ctrl.state.pendingMiniAppImports, isEmpty);
    await ctrl.handleIncomingScriptingImport(file);
    await ctrl.handleIncomingScriptingImport(link);
    ctrl.exitTemporaryChat(silent: true);
    expect(ctrl.takeIncomingMiniApp(), isNull);
    expect(reg.customApps, hasLength(1));
  });

  testWidgets('real app: file list and review close on Temporary, preserving the studio',
      (t) async {
    final next = _incoming.copyWith(files: const {
      'index.tsx': _two,
      'counter.ts': 'export const target=6',
      'icon.png': 'data:image/png;base64,YQ==',
    });
    final ctrl = await openReview(t, raw: next.toPrettyJson());
    await _tap(t, '查看 3 个文件差异');
    expect(find.text('仅导入包 · 二进制文件'), findsOneWidget);
    expect(find.textContaining('base64'), findsNothing);
    await _tap(t, 'counter.ts');
    expect(find.byType(MiniAppChangesPage), findsOneWidget);
    ctrl.startTemporaryChat(announce: false);
    await _frames(t);
    await _frames(t);
    expect(find.byType(MiniAppChangesPage, skipOffstage: false), findsNothing);
    expect(find.text('文件差异', skipOffstage: false), findsNothing);
    expect(find.text('检查小程序', skipOffstage: false), findsNothing);
    expect(find.byType(MiniAppsCenterPage), findsOneWidget);
    expect(reg.customApps.single.id, 'focus');
    ctrl.exitTemporaryChat(silent: true);
    await end(t);
  });

  testWidgets('real app: 320 wide / large text keeps read-only comparison and cancel reachable',
      (t) async {
    await openReview(t, narrow: true);
    await _tap(t, '查看 1 个文件差异');
    expect(find.byType(MiniAppChangesPage), findsOneWidget);
    await t.binding.handlePopRoute();
    await _frames(t);
    await _tap(t, '取消导入');
    expect(reg.customApps, hasLength(1));
    await end(t);
  });

  testWidgets('all import warnings are reachable, including items beyond 16', (t) async {
    final lines = [for (var i = 1; i <= 22; i++) 'export * from "./extra$i";', _two];
    final next = _incoming.copyWith(files: {'index.tsx': lines.join('\n')});
    final raw = next.toPrettyJson();
    final check = await reg.reviewText(raw);
    expect(check.warnings, hasLength(22));
    await openReview(t, raw: raw);
    await _tap(t, '查看全部 22 条检查结果');
    final last = find.textContaining('22. index.tsx:22:', findRichText: true);
    final list =
        find.descendant(of: find.byType(ListView), matching: find.byType(Scrollable)).first;
    await t.scrollUntilVisible(last, 240, scrollable: list);
    await _frames(t);
    expect(last, findsWidgets);
    await t.binding.handlePopRoute();
    await _frames(t);
    await _tap(t, '取消导入');
    expect(reg.customApps, hasLength(1));
    await end(t);
  });
  test('Studio respects a local alias until the manifest name itself is edited', () async {
    const meta = {'name': _name, 'version': '2.0'};
    final data = ScriptingPackageImporter.buildStoredZip({
      'script.json': Uint8List.fromList(utf8.encode(jsonEncode(meta))),
      'index.tsx': Uint8List.fromList(utf8.encode(_two)),
    });
    final incoming = await reg.reviewBytes(data, fileName: '新版.scripting');
    final imported = (await reg.installReviewed(incoming.allPackages)).single;
    expect(imported.files['script.json'], jsonEncode(meta));
    final project = MiniAppIdeProjectController(initialPackage: imported);
    addTearDown(project.dispose);
    expect(project.package.name, _copy);
    project.updateActiveFileContent(_one);
    project.revalidate();
    expect(project.package.name, _copy);
    project.selectFile('script.json');
    project.updateActiveFileContent(jsonEncode({...meta, 'description': '仅修改介绍'}));
    project.revalidate();
    expect(project.package.name, _copy);
    expect(await reg.saveIfCurrent(project.package, revision: imported.updatedAtMs), isTrue);
    project.markSaved();
    expect(reg.allApps.where((p) => p.name == _name), hasLength(1));
    project.updateActiveFileContent(jsonEncode({...meta, 'name': '我的新版'}));
    project.revalidate();
    expect(project.package.name, '我的新版');
    expect(project.package.importedCopy, isTrue);
  });
}
