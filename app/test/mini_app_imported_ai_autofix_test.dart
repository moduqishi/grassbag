import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/data/grassbag_storage.dart';
import 'package:grassbag/state/app_state.dart';
import 'package:grassbag/ui_adapter/mini_app_edit_scope.dart';
import 'package:grassbag/ui_adapter/ui_adapter.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final registry = GbMiniAppRegistry.instance;

  const initialIndexSource = '''
import { Text, VStack } from "scripting";
import { formatNote } from "./utils.ts";

export default function App() {
  return <VStack><Text>{formatNote("hello")}</Text></VStack>;
}
''';

  const fixedIndexSource = '''
import { Text, VStack } from "scripting";
import { formatNote } from "./utils.ts";

export default function App() {
  return <VStack><Text>{formatNote("fixed")}</Text></VStack>;
}
''';

  const utilsSource = '''
export function formatNote(value: string): string {
  return value.trim();
}
''';

  const manifestJson = '''
{
  "name": "外部导入笔记",
  "entry": "index.tsx",
  "permissions": ["storage"],
  "dependencies": {
    "dayjs": "^1.11.0"
  }
}
''';

  GbMiniAppPackage makeImportedPackage() => const GbMiniAppPackage(
        id: 'gb-import-notes-demo',
        name: '外部导入笔记',
        subtitle: '从 .scripting 导入',
        runtimeKind: GbMiniAppRuntimeKind.scripting,
        initialPage: 'home',
        pages: {},
        entryFile: 'index.tsx',
        files: {
          'script.json': manifestJson,
          'index.tsx': initialIndexSource,
          'utils.ts': utilsSource,
        },
        permissions: ['storage'],
        scriptingMeta: {
          'name': '外部导入笔记',
          'entry': 'index.tsx',
          'permissions': ['storage'],
          'dependencies': {'dayjs': '^1.11.0'},
        },
      );

  setUp(() {
    GrassBagController.disableAutoAppUpdateCheck = true;
    SharedPreferences.setMockInitialValues({});
    GrassBagStorage.instance.resetCacheForTest();
    registry.resetForTest();
    GbMiniAppSkillRegistry.instance.resetForTest();
    GbMiniAppPermissionManager.instance.resetForTest();
  });

  test('buildMainChatPrompt includes manifest files, external deps and errors for imported miniapps',
      () {
    final pkg = makeImportedPackage();
    final prompt = GbMiniAppAiSkill.buildMainChatPrompt(
      userInstruction: '运行「外部导入笔记」时出现以下问题，请定位并修复后通过自测：\nReferenceError: foo is not defined',
      package: pkg,
      activeFile: 'index.tsx',
      diagnostics: const ['index.tsx:4 — Cannot find name foo'],
      consoleErrors: const ['ReferenceError: foo is not defined'],
      preferScripting: true,
    );

    expect(prompt, contains('appId: gb-import-notes-demo'));
    expect(prompt, contains('外部导入小程序'));
    expect(prompt, contains('`script.json`'));
    expect(prompt, contains('`index.tsx`'));
    expect(prompt, contains('`utils.ts`'));
    expect(prompt, contains('`scripting`'));
    expect(prompt, contains('`dayjs`'));
    expect(prompt, contains('`storage`'));
    expect(prompt, contains('Cannot find name foo'));
    expect(prompt, contains('ReferenceError: foo is not defined'));
    expect(prompt, contains('miniapp_inspect({ appId: "gb-import-notes-demo" })'));
  });

  test('handOffMiniAppToMainChat accepts imported miniapps and prefills composer draft', () async {
    await registry.upsertCustomApp(makeImportedPackage());
    final installed = registry.findById('gb-import-notes-demo')!;
    expect(installed.importedCopy, isTrue);

    final ctrl = GrassBagController();
    addTearDown(ctrl.dispose);

    final prompt = GbMiniAppAiSkill.buildMainChatPrompt(
      userInstruction: '请排查并修复当前预览与自测中的所有错误。',
      package: installed,
      preferScripting: true,
    );

    final accepted = await ctrl.handOffMiniAppToMainChat(
      prompt: prompt,
      package: installed,
      autoSend: false,
    );

    expect(accepted, isTrue);
    expect(ctrl.getComposerDraftForActiveHost(), prompt);
  });

  test('MiniAppStudioTarget.matchesImportedSession allows edited prompts only for imported handoff',
      () async {
    await registry.upsertCustomApp(makeImportedPackage());
    final imported = registry.findById('gb-import-notes-demo')!;
    final local = imported.copyWith(id: 'local-app');

    final importedTarget = MiniAppStudioTarget(
      host: 'host-1',
      session: 'sess-1',
      lifetime: 2,
      prompt: '原修复提示',
      package: imported,
    );
    expect(importedTarget.matchesImportedSession('host-1', 'sess-1', 2), isTrue);
    expect(importedTarget.matchesImportedSession('host-2', 'sess-1', 2), isFalse);
    expect(importedTarget.matchesImportedSession('host-1', 'sess-2', 2), isFalse);
    expect(importedTarget.matchesImportedSession('host-1', 'sess-1', 3), isFalse);

    final localTarget = MiniAppStudioTarget(
      host: 'host-1',
      session: 'sess-1',
      lifetime: 2,
      prompt: '原修复提示',
      package: local,
    );
    expect(localTarget.matchesImportedSession('host-1', 'sess-1', 2), isFalse);
  });

  test(
      'handleDshMiniAppRpc blocks unauthorized imported access but allows authorized AI autofix inspect/test/build writeback',
      () async {
    await registry.upsertCustomApp(makeImportedPackage());
    final installed = registry.findById('gb-import-notes-demo')!;
    final reviews = MiniAppReviewQueue();
    addTearDown(reviews.clear);

    // 1. Unauthorized turn (no target project in editScope) remains blocked.
    final unauthorizedScope = MiniAppEditScope(
      request: '读取一下外部导入的小程序',
      full: true,
      readOnly: false,
      current: () => true,
    );
    for (final op in ['inspect', 'test', 'build']) {
      final blocked = await GbMiniAppTestRunner.handleDshMiniAppRpc(
        op: op,
        editScope: unauthorizedScope,
        reviews: reviews,
        stillCurrent: () => true,
        payload: {
          'appId': installed.id,
          if (op == 'build') ...{
            'baseRevision': installed.updatedAtMs,
            'previewOnly': true,
            'files': {'index.tsx': fixedIndexSource},
          },
        },
      );
      expect(blocked['ok'], isFalse, reason: 'op=$op should stay blocked without handoff');
      expect(blocked['retryable'], isFalse);
    }

    // 2. Authorized turn (user explicitly clicked AI 修报错 on this imported package).
    final authorizedScope = MiniAppEditScope(
      request: '运行「外部导入笔记」时出现以下问题，请定位并修复后通过自测',
      full: true,
      readOnly: false,
      project: installed,
      editOnly: true,
      current: () => true,
    );
    expect(authorizedScope.allowsImportedTarget(installed.id), isTrue);
    expect(authorizedScope.allowsImportedTarget('gb-import-other'), isFalse);

    // 2a. miniapp_inspect returns manifest, file list and source files.
    final inspected = await GbMiniAppTestRunner.handleDshMiniAppRpc(
      op: 'inspect',
      editScope: authorizedScope,
      reviews: reviews,
      stillCurrent: () => true,
      payload: {'appId': installed.id},
    );
    expect(inspected['ok'], isTrue);
    expect((inspected['app'] as Map)['importedCopy'], isTrue);
    expect(inspected['fileNames'], containsAll(['script.json', 'index.tsx', 'utils.ts']));
    expect((inspected['files'] as Map)['index.tsx'], initialIndexSource);

    // 2b. miniapp_test runs full suite cleanly.
    final tested = await GbMiniAppTestRunner.handleDshMiniAppRpc(
      op: 'test',
      editScope: authorizedScope,
      reviews: reviews,
      stillCurrent: () => true,
      payload: {'appId': installed.id},
    );
    expect(tested['ok'], isTrue);
    expect(tested['report'], isA<Map>());

    // 2c. Stale revision conflict offers miniapp_inspect recovery for authorized imported app.
    final stale = await GbMiniAppTestRunner.handleDshMiniAppRpc(
      op: 'build',
      editScope: authorizedScope,
      reviews: reviews,
      stillCurrent: () => true,
      payload: {
        'appId': installed.id,
        'baseRevision': installed.updatedAtMs - 1,
        'previewOnly': true,
        'files': {'index.tsx': fixedIndexSource},
      },
    );
    expect(stale['ok'], isFalse);
    expect(stale['code'], 'revision_conflict');
    expect((stale['recovery'] as Map)['tool'], 'miniapp_inspect');

    // 2d. miniapp_build preflight succeeds with savePolicy=review (never silent direct overwrite).
    final preview = await GbMiniAppTestRunner.handleDshMiniAppRpc(
      op: 'build',
      editScope: authorizedScope,
      reviews: reviews,
      stillCurrent: () => true,
      payload: {
        'appId': installed.id,
        'baseRevision': installed.updatedAtMs,
        'previewOnly': true,
        'files': {'index.tsx': fixedIndexSource},
      },
    );
    expect(preview['ok'], isTrue);
    expect(preview['saved'], isFalse);
    expect(preview['savePolicy'], 'review');
    final proposalId = preview['proposalId'] as String?;
    expect(proposalId, isNotNull);

    // 2e. Committing proposalId triggers user approval and writes back while preserving importedCopy provenance.
    var approvalCount = 0;
    final committed = await GbMiniAppTestRunner.handleDshMiniAppRpc(
      op: 'build',
      editScope: authorizedScope,
      reviews: reviews,
      stillCurrent: () => true,
      approveBuild: (proposal) async {
        approvalCount++;
        expect(proposal.previous?.id, installed.id);
        expect(proposal.candidate.id, installed.id);
        expect(proposal.changed, contains('index.tsx'));
        return true;
      },
      payload: {'proposalId': proposalId},
    );
    expect(approvalCount, 1);
    expect(committed['ok'], isTrue);
    expect(committed['saved'], isTrue);
    expect(committed['appId'], installed.id);

    final updated = registry.findById(installed.id)!;
    expect(updated.importedCopy, isTrue);
    expect(updated.files['index.tsx'], fixedIndexSource);
    expect(updated.files['utils.ts'], utilsSource);
    expect(updated.updatedAtMs, greaterThan(installed.updatedAtMs));
  });
}
