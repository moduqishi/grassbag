import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/data/grassbag_storage.dart';
import 'package:grassbag/main.dart';
import 'package:grassbag/state/app_state.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui_adapter/mini_app_edit_scope.dart';
import 'package:grassbag/ui_adapter/ui_adapter.dart';
import 'package:shared_preferences/shared_preferences.dart';

const source =
    'import { Text } from "scripting"; export default function App(){return <Text>原版</Text>}';
const app = GbMiniAppPackage(
  id: 'original',
  name: '专注时钟',
  runtimeKind: GbMiniAppRuntimeKind.scripting,
  initialPage: 'main',
  pages: {},
  files: {'index.tsx': source},
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final registry = GbMiniAppRegistry.instance;

  setUp(() async {
    GrassBagController.disableAutoAppUpdateCheck = true;
    SharedPreferences.setMockInitialValues({});
    GrassBagStorage.instance.resetCacheForTest();
    registry.resetForTest();
    GbMiniAppSkillRegistry.instance.resetForTest();
    GbMiniAppPermissionManager.instance.resetForTest();
    await registry.upsertCustomApp(app);
    await registry.upsertCustomApp(app.copyWith(id: 'gb-import-example'));
    await registry.upsertCustomApp(app.copyWith(id: 'another'));
  });

  testWidgets(
      '+ → More selects one exact project in both ordinary and temporary chat without persisting temporary link',
      (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(390, 844);
    addTearDown(tester.view.reset);
    final ctrl = GrassBagController();
    ctrl.state = ctrl.state.copyWith(
        onboardingCompleted: true, glassTier: GrassBagGlassTier.solid);
    await tester.pumpWidget(ProviderScope(
      overrides: [appProvider.overrideWith((_) => ctrl)],
      child: const GrassBagApp(skipLaunchGate: true),
    ));
    await tester.pumpAndSettle();
    Finder key(String value) => find.byKey(ValueKey(value));
    Future<void> tap(String value) async {
      await tester.ensureVisible(key(value));
      await tester.tap(key(value));
      await tester.pumpAndSettle();
    }

    Future<void> more() async {
      await tap('composer-plus-btn');
      await tap('composer-plus-more');
    }

    final field = find.byType(EditableText).first;
    const draft = '把目标改成六轮';
    try {
      await tester.enterText(field, draft);
      await tester.pumpAndSettle();
      await more();
      await tap('composer-plus-miniapp');
      expect(key('chat-project-choice-original'), findsOneWidget);
      expect(key('chat-project-choice-another'), findsOneWidget);
      expect(key('chat-project-choice-gb-import-example'), findsNothing);
      expect(find.textContaining('首次修改需审阅'), findsOneWidget);
      expect(ctrl.chatProject, isNull);
      await tap('chat-project-choice-original');
      expect(ctrl.chatProject, same(registry.findById(app.id)));
      expect(ctrl.chatProjectNeedsReview, isTrue);
      expect(key('chat-project-open'), findsOneWidget);
      expect(tester.widget<EditableText>(field).controller.text, draft);
      expect(ctrl.state.pendingOutbox, isEmpty);
      final contexts = await GrassBagStorage.instance.loadHostContexts();
      expect(contexts[ctrl.state.activeHostId]?['miniAppProjects'], isNull);
      await registry.upsertCustomApp(app.copyWith(name: '已更新'));
      await tester.pumpAndSettle();
      expect(ctrl.chatProject, isNull);
      await tap('chat-project-clear-stale');
      expect(ctrl.chatProjectNeedsReview, isFalse);
      ctrl.startTemporaryChat(announce: false);
      await tester.pumpAndSettle();
      await more();
      expect(key('composer-plus-miniapp'), findsOneWidget);
      await tap('composer-plus-miniapp');
      await tap('chat-project-choice-another');
      expect(ctrl.chatProject, same(registry.findById('another')));
      final tempContexts = await GrassBagStorage.instance.loadHostContexts();
      expect(tempContexts[ctrl.state.activeHostId]?['miniAppProjects'], isNull);
      ctrl.exitTemporaryChat(silent: true);
      await tester.pumpAndSettle();
      expect(ctrl.chatProject, isNull);
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 12));
    }
  }, variant: TargetPlatformVariant.only(TargetPlatform.android));

  test(
      'reject pending, streaming, wrong owner, imports and stale picker taps; wipe temporary link on exit',
      () async {
    final ctrl = GrassBagController();
    addTearDown(ctrl.dispose);
    final target = registry.findById(app.id)!;
    ctrl.state = ctrl.state.copyWith(activeSessionId: 'ordinary');
    final owner = ctrl.state.chatScope;
    expect(
        ctrl.selectChatProject(owner, registry.findById('gb-import-example')!),
        isFalse);
    expect(ctrl.selectChatProject(owner, registry.builtInApps.first), isFalse);
    ctrl.state = ctrl.state.copyWith(activeSessionId: 'other');
    expect(ctrl.selectChatProject(owner, target), isFalse);
    ctrl.state = ctrl.state.copyWith(activeSessionId: 'pending-session-123');
    expect(ctrl.selectChatProject(ctrl.state.chatScope, target), isFalse);
    ctrl.state =
        ctrl.state.copyWith(activeSessionId: 'ordinary', isStreaming: true);
    expect(ctrl.selectChatProject(owner, target), isFalse);
    ctrl.state = ctrl.state.copyWith(isStreaming: false);
    await registry.upsertCustomApp(app.copyWith(name: '已更新'));
    expect(ctrl.selectChatProject(owner, target), isFalse);
    final current = registry.findById(app.id)!;
    expect(ctrl.selectChatProject(owner, current), isTrue);
    expect(
        ctrl.selectChatProject(owner, registry.findById('another')!), isFalse);
    expect(ctrl.chatProject, same(current));
    ctrl.unlinkChatProject();
    expect(ctrl.chatProject, isNull);
    expect(ctrl.selectChatProject(owner, current), isTrue);
    ctrl.state = ctrl.state.copyWith(sessionRenderGen: owner.generation + 1);
    expect(ctrl.chatProject, isNull);
    ctrl.startTemporaryChat(announce: false);
    expect(ctrl.selectChatProject(ctrl.state.chatScope, current), isTrue);
    expect(ctrl.chatProject, same(current));
    ctrl.exitTemporaryChat(silent: true);
    expect(ctrl.chatProject, isNull);
  });

  test(
      'a manual selection is not full-access authority; cancel, replay, substitutions and stale tickets never write',
      () async {
    final current = registry.findById(app.id)!;
    final alternate = registry.findById('another')!;
    final reviews = MiniAppReviewQueue();
    addTearDown(reviews.clear);
    var confirmations = 0;
    var approved = false;
    var valid = true;
    final selection = MiniAppEditScope(
        request: '修改这个小程序并打开',
        full: true,
        readOnly: false,
        current: () => valid,
        firstReview: true,
        project: current,
        editOnly: true);
    expect(selection.canRun(current), false);
    final newer = source.replaceFirst('原版', '改版');
    Future<Map<String, dynamic>> check({GbMiniAppPackage? pkg, String? id}) =>
        GbMiniAppTestRunner.handleDshMiniAppRpc(
          op: 'build',
          editScope: selection,
          reviews: reviews,
          stillCurrent: () => valid,
          payload: id != null
              ? {'proposalId': id}
              : {
                  if (pkg != null) ...{
                    'appId': pkg.id,
                    'baseRevision': pkg.updatedAtMs
                  },
                  'files': {'index.tsx': newer},
                  'previewOnly': true,
                  'direct': true,
                  'firstReview': false,
                },
          approveBuild: (proposal) async {
            confirmations++;
            expect(proposal.previous, same(current));
            return approved;
          },
        );
    for (final target in [null, alternate]) {
      final wrong = await check(pkg: target);
      expect(wrong['saved'], false);
      expect(wrong['proposalId'], isNull);
    }
    final draft = await check(pkg: current);
    expect(draft['savePolicy'], 'review', reason: draft.toString());
    expect((await check(id: draft['proposalId']))['saved'], false);
    approved = true;
    expect((await check(id: draft['proposalId']))['saved'], false);
    final expiring = await check(pkg: current);
    valid = false;
    expect((await check(id: expiring['proposalId']))['saved'], false);
    expect(confirmations, 1);
    expect(registry.findById(app.id), same(current));
    valid = true;
    final accepted = await check(pkg: current);
    final result = await check(id: accepted['proposalId']);
    expect(confirmations, 2);
    expect(result['saved'], true);
    expect(result['appId'], current.id);
    expect(registry.findById(app.id)!.files['index.tsx'], newer);
    expect(registry.findById(alternate.id), same(alternate));
    expect(registry.customApps, hasLength(3));
  });
}
