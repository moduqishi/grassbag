import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/data/grassbag_storage.dart';
import 'package:grassbag/ui_adapter/mini_app_edit_scope.dart';
import 'package:grassbag/ui_adapter/ui_adapter.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final registry = GbMiniAppRegistry.instance;
  const source =
      'import { Text } from "scripting"; export default function App(){return <Text>本机</Text>}';
  const create = '给我做个本机小程序';
  late MiniAppReviewQueue reviews;
  var approvals = 0;
  var valid = true;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    GrassBagStorage.instance.resetCacheForTest();
    registry.resetForTest();
    GbMiniAppSkillRegistry.instance.resetForTest();
    GbMiniAppPermissionManager.instance.resetForTest();
    reviews = MiniAppReviewQueue();
    addTearDown(reviews.clear);
    valid = true;
    approvals = 0;
  });
  MiniAppEditScope scope(
          {String text = create,
          bool full = true,
          bool readOnly = false,
          GbMiniAppPackage? app,
          bool newOnly = false,
          bool editOnly = false}) =>
      MiniAppEditScope(
          request: text,
          full: full,
          readOnly: readOnly,
          project: app,
          current: () => valid,
          newOnly: newOnly,
          editOnly: editOnly);
  Future<Map<String, dynamic>> build(MiniAppEditScope? auth,
          {String? ticket, String? manifest, Map<String, dynamic> extra = const {}}) =>
      GbMiniAppTestRunner.handleDshMiniAppRpc(
        op: 'build',
        reviews: reviews,
        editScope: auth,
        stillCurrent: () => true,
        approveBuild: (_) async {
          approvals++;
          return false;
        },
        payload: ticket != null
            ? {'proposalId': ticket, ...extra}
            : {
                'name': '本机示例',
                'files': {'index.tsx': source, if (manifest != null) 'script.json': manifest},
                'previewOnly': true,
                ...extra,
              },
      );

  test('exported Skill instructions have the same six tools and do not imply automatic consent', () {
    final markdown = GbMiniAppSkillRegistry.instance.buildDynamicSkillsMarkdown();
    expect(RegExp(r'miniapp_[a-z_]+').allMatches(markdown).map((m) => m[0]).toSet(), {
      'miniapp_list',
      'miniapp_call_skill',
      'miniapp_inspect',
      'miniapp_build',
      'miniapp_test',
      'miniapp_open',
    });
    expect(markdown, contains('check_only'));
    expect(markdown, contains('本次同意'));
    expect(markdown, contains('mode:"run"'));
    expect(markdown, isNot(contains('直接调用下方任意')));
  });

  test('Studio prompts do not veto themselves; only the actual goal can ask for no disk write', () async {
    for (final example in ['计数器', '清单，只给方案', '计数器，不要保存']) {
      final prompt = GbMiniAppAiSkill.buildMainChatPrompt(userInstruction: example, isNewApp: true);
      final result = await build(scope(text: prompt));
      expect(result['savePolicy'], example == '计数器' ? 'direct' : 'check_only', reason: prompt);
    }
    for (final text in [
      '先别改源文件',
      '不要写文件',
      '不保存',
      '只给我代码',
      '请勿提交',
      'preview only',
      'Do not save',
      "don't apply",
      'do not actually write files'
    ]) {
      expect(scope(text: '$create，$text').checkOnly, true, reason: text);
    }
    final result = await build(scope(readOnly: true));
    expect(result['savePolicy'], 'check_only');
    expect(result['proposalId'], isNull);
    expect(approvals, 0);
    expect(registry.customApps, isEmpty);
  });

  test('review cannot be upgraded by the model, a later full preset, or unknown policy', () async {
    for (final auth in [null, scope(full: false), scope(text: '今天天气'), scope(editOnly: true)]) {
      final proposal = await build(auth, extra: {'sessionPolicy': 'full', 'direct': true});
      expect(proposal['savePolicy'], 'review');
      final declined = await build(scope(), ticket: proposal['proposalId']);
      expect(declined['saved'], false);
    }
    expect(approvals, 4);
    for (final meta in [
      '{"permissions":["network"]}',
      '{"capabilities":{"unknown":true}}',
      '{"skills":[{"id":"unverified"}]}',
      '{"entitlements":["future"]}'
    ]) {
      final proposal = await build(scope(), manifest: meta);
      expect(proposal['savePolicy'], isNot('direct'), reason: meta);
      expect(proposal['saved'], false);
    }
    expect((await build(scope(text: '检查已有小程序'), extra: {'appId': 'unrelated'}))['savePolicy'], 'review');
    expect(registry.customApps, isEmpty);
  });

  test('an invented identity on an explicit new app is a repair, never a review or a write', () async {
    final studio = GbMiniAppAiSkill.buildMainChatPrompt(userInstruction: '本机记录', isNewApp: true);
    for (final auth in [scope(), scope(text: studio, newOnly: true), scope(text: 'Build a new mini-app')]) {
      for (final extra in [
        {'appId': 'focus-log'},
        {'id': 'focus-log'},
        {'baseRevision': 0},
        {'appId': 'focus-log', 'baseRevision': 0},
      ]) {
        final result = await build(auth, extra: extra);
        expect(result['code'], 'new_app_identity', reason: '$extra: $result');
        expect(result['retryable'], true);
        expect(result['saved'], false);
        expect(result['error'], contains('设备分配'));
        for (final key in ['proposalId', 'savePolicy', 'appId', 'testReport']) {
          expect(result.containsKey(key), false);
        }
      }
    }
    expect(approvals, 0);
    expect(registry.customApps, isEmpty);
    final checked = await build(scope());
    expect(checked['savePolicy'], 'direct');
    final saved = await build(scope(), ticket: checked['proposalId']);
    expect(saved['saved'], true);
    final app = registry.customApps.single;
    expect(saved['appId'], app.id);
    expect(saved['revision'], app.updatedAtMs);
    expect(app.id, isNot('focus-log'));
    expect(approvals, 0);
  });

  test('new-app recovery cannot repurpose a stale edit, an existing target or an external copy', () async {
    final checked = await build(scope());
    await build(scope(), ticket: checked['proposalId']);
    final app = registry.customApps.single;
    for (final extra in [
      {'appId': 'removed-app', 'baseRevision': app.updatedAtMs},
      {'appId': app.id, 'baseRevision': 0},
      {'appId': 'gb-import-example'},
      {'appId': 'invented', 'id': app.id},
      {'appId': '', 'id': 'gb-import-example'},
    ]) {
      final result = await build(scope(), extra: extra);
      expect(result['saved'], false, reason: '$extra');
      expect(result['retryable'], false, reason: '$extra');
      expect(result.containsKey('proposalId'), false, reason: '$extra');
    }
    for (final auth in [
      scope(full: false),
      scope(editOnly: true),
      scope(text: '修改之前做的小程序'),
      scope(text: '把导入的小程序做一个修复'),
      scope(text: '继续修改刚才的小程序', app: app),
      scope(text: '给这个小程序新增一个按钮', app: app),
    ]) {
      final result = await build(auth, extra: {'appId': 'unrelated'});
      expect(result['savePolicy'], 'review');
    }
    expect((await build(scope(readOnly: true), extra: {'appId': 'unrelated'}))['savePolicy'], 'check_only');
    expect((await build(scope(text: '$create，不要保存'), extra: {'id': 'x'}))['savePolicy'], 'check_only');
    expect((await build(scope(), extra: {'appId': 'x', 'deleteFiles': ['old.ts']}))['savePolicy'], 'review');
    valid = false;
    expect((await build(scope(), extra: {'appId': 'x'}))['savePolicy'], 'review');
    expect(registry.customApps.single, same(app));
    expect(approvals, 0);
  });

  test('revoked host, changed turn, read-only, duplicate ticket and stale revision cannot silently save',
      () async {
    final auth = scope();
    var result = await build(auth);
    expect(result['savePolicy'], 'direct');
    valid = false;
    expect((await build(auth, ticket: result['proposalId']))['saved'], false);
    valid = true;
    for (final changed in [scope(full: false), scope(readOnly: true), scope(text: '给建议，不要保存')]) {
      result = await build(auth);
      expect((await build(changed, ticket: result['proposalId']))['saved'], false);
    }
    expect(registry.customApps, isEmpty);
    result = await build(auth);
    final id = result['proposalId'] as String;
    expect((await build(auth, ticket: id))['saved'], true);
    expect((await build(auth, ticket: id))['saved'], false);
    final app = registry.customApps.single;
    final change = scope(text: '修改刚才的', app: app);
    expect(change.accepts(app, original: app, newId: false), true);
    expect(scope(text: '改动另一个小程序', app: app).accepts(app, original: app, newId: false), false);
    expect(scope(text: '修改', app: app, newOnly: true).accepts(app, original: app, newId: false), false);
    expect(change.accepts(app, original: app.copyWith(id: 'another'), newId: false), false);
    expect(change.accepts(app, original: app.copyWith(updatedAtMs: app.updatedAtMs + 1), newId: false),
        false);
    expect(change.canRun(app.copyWith(id: 'gb-import-test')), false);
    expect(scope(text: '改动，但不要自动打开', app: app).canRun(app), false);
    expect(scope(text: '运行', app: app).canRun(app), true);
    expect(scope(text: '运行', app: app, full: false).canRun(app), false);
    expect(scope(text: '运行', app: app, readOnly: true).canRun(app), false);

    final edit = await build(change, extra: {
      'appId': app.id,
      'baseRevision': app.updatedAtMs,
      'files': {'index.tsx': source.replaceFirst('本机', '新文字')}
    });
    expect(edit['savePolicy'], 'direct');
    expect(await registry.saveIfCurrent(app.copyWith(name: '手动修改'), revision: app.updatedAtMs), true);
    expect((await build(change, ticket: edit['proposalId']))['saved'], false);
    expect(registry.customApps.single.name, '手动修改');
    expect(approvals, 0);

    final target =
        MiniAppStudioTarget(host: 'one', session: 'first', lifetime: 1, prompt: '修改', package: app);
    expect(target.matches('one', 'first', 1, ' 修改 '), true);
    expect(target.matches('two', 'first', 1, '修改'), false);
    expect(target.matches('one', 'next', 1, '修改'), false);
    expect(target.matches('one', 'first', 2, '修改'), false);
    expect(target.matches('one', 'first', 1, '另改'), false);
    expect(target.resolve(app), same(app));
    expect(target.resolve(registry.customApps.single), isNull);
  });
}
