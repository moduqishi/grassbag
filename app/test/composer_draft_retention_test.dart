import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/data/grassbag_storage.dart';
import 'package:grassbag/main.dart' show GrassBagApp;
import 'package:grassbag/state/app_state.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final storage = GrassBagStorage.instance;
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    storage.resetCacheForTest();
    GrassBagController.disableAutoAppUpdateCheck = true;
    GrassBagController.preloadedInitialHostContexts = null;
  });
  tearDown(() {
    GrassBagController.preloadedInitialHostContexts = null;
    storage.resetCacheForTest();
  });

  testWidgets(
      'actual shell: editing the first of 30 drafts protects it on the 31st conversation',
      (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(390, 844);
    addTearDown(tester.view.reset);
    final container = ProviderContainer();
    addTearDown(container.dispose);
    final ctrl = container.read(appProvider.notifier);
    ctrl.setGlassTier(GrassBagGlassTier.solid);
    await tester.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: const GrassBagApp(skipLaunchGate: true),
    ));
    await tester.pump();
    await tester.pump(const Duration(seconds: 2));
    ctrl.state = ctrl.state.copyWith(sessions: const [
      ChatSessionItem(id: 'a', title: '项目草稿', group: '今天'),
      ChatSessionItem(id: 'b', title: '周报草稿', group: '今天'),
    ]);
    final host = ctrl.state.activeHostId;
    ctrl.selectSession('a');
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 600));
    final field = find.byType(EditableText).first;
    await tester.enterText(field, '先看首页');
    await tester.pump(const Duration(milliseconds: 500));
    for (var i = 1; i < 30; i++) {
      ctrl.setComposerDraftForScope(host, 'saved-$i', '草稿 $i');
    }
    const latest = '先看首页，再调整字号。';
    await tester.enterText(field, latest);
    // Switch before the 400 ms debounce: the outgoing editor must flush to A.
    ctrl.selectSession('b');
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 600));
    expect(ctrl.getComposerDraftForScope(host, 'a'), latest);
    await tester.enterText(field, '本周进展');
    await tester.pump(const Duration(milliseconds: 450));
    ctrl.selectSession('a');
    await tester.pump();
    await tester.pump(const Duration(seconds: 2));
    expect(tester.widget<EditableText>(field).controller.text, latest);
    expect(ctrl.getComposerDraftForScope(host, 'b'), '本周进展');
    expect(ctrl.getComposerDraftForScope(host, 'saved-1'), isEmpty);
    final written =
        (await storage.loadHostContexts())[host]!['sessionDrafts'] as Map;
    expect(written.length, 30);
    expect(written['a'], latest);
    expect(written['b'], '本周进展');
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 3));
  });

  testWidgets(
      'cold edits outrank disk siblings; early clears stay cleared across hydration',
      (tester) async {
    await storage.saveHostContexts({
      'local': {
        'sessionDrafts': {for (var i = 0; i < 30; i++) 's$i': 'saved $i'},
        'lastWorkspace': 'old-project',
      },
    });
    expect((await storage.loadHostContexts())['local']?['lastWorkspace'],
        'old-project');
    final container = ProviderContainer();
    addTearDown(container.dispose);
    final ctrl = container.read(appProvider.notifier);
    ctrl.setComposerDraftForScope('local', 's0', 'edited first');
    ctrl.setComposerDraftForScope('local', 's14', '');
    ctrl.setComposerDraftForScope('local', 'new-draft', 'latest');
    await tester.pump();
    await tester.pump(const Duration(seconds: 2));
    expect(ctrl.getComposerDraftForScope('local', 's14'), isEmpty);
    expect(ctrl.getComposerDraftForScope('local', 's29'), 'saved 29');
    // No-op writes must not make an old draft look recently edited.
    ctrl.setComposerDraftForScope('local', 's1', 'saved 1');
    ctrl.setComposerDraftForScope('local', 'final', 'finished');
    await tester.pump(const Duration(seconds: 2));
    final written = (await storage.loadHostContexts())['local']!;
    final drafts = written['sessionDrafts'] as Map;
    expect(written['lastWorkspace'], 'old-project');
    expect(drafts.length, 30);
    expect(drafts.containsKey('s1'), false);
    expect(drafts['s0'], 'edited first');
    expect(drafts['new-draft'], 'latest');
    expect(drafts['final'], 'finished');
  });

  testWidgets(
      'legacy new-chat draft counts once, expires cleanly and is scoped to its host',
      (tester) async {
    GrassBagController.preloadedInitialHostContexts = {
      'local': {
        'composerDraft': 'older new-chat text',
        'sessionDrafts': {for (var i = 1; i < 30; i++) 's$i': 'saved $i'},
      },
      'another': {'composerDraft': 'unrelated'},
    };
    final container = ProviderContainer();
    addTearDown(container.dispose);
    final ctrl = container.read(appProvider.notifier);
    expect(ctrl.getComposerDraftForScope('local', null), 'older new-chat text');
    ctrl.setComposerDraftForScope('local', 's30', 'newer');
    await tester.pump();
    await tester.pump(const Duration(seconds: 2));
    expect(ctrl.getComposerDraftForScope('local', null), isEmpty);
    expect(ctrl.getComposerDraftForScope('another', null), 'unrelated');
    final written = (await storage.loadHostContexts())['local']!;
    expect(written.containsKey('composerDraft'), isFalse);
    expect((written['sessionDrafts'] as Map).length, 30);
    expect((written['sessionDrafts'] as Map).containsKey('__new__'), false);
  });
  testWidgets(
      'pause, cold restart and temporary edits preserve only the ordinary draft order',
      (tester) async {
    final first = ProviderContainer();
    final initial = first.read(appProvider.notifier);
    await tester.pump();
    initial.setComposerDraftForActiveHost('older new chat');
    for (var i = 1; i < 30; i++) {
      initial.setComposerDraftForScope('local', 'slot-$i', 'saved $i');
    }
    initial.setComposerDraftForActiveHost('edited before pause');
    initial.handleAppInactivating();
    await tester.pump();
    final reloaded = await storage.loadHostContexts();
    expect(reloaded['local']?['composerDraft'], 'edited before pause');
    first.dispose();

    GrassBagController.preloadedInitialHostContexts = reloaded;
    final second = ProviderContainer();
    addTearDown(second.dispose);
    final ctrl = second.read(appProvider.notifier);
    ctrl.setComposerDraftForScope('local', 'slot-30', 'more');
    ctrl.startTemporaryChat(announce: false);
    expect(ctrl.state.isTemporaryChat, isTrue);
    ctrl.setComposerDraftForActiveHost('only-in-temporary');
    ctrl.handleAppPaused();
    await tester.pump();
    await tester.pump(const Duration(seconds: 2));
    expect(ctrl.getComposerDraftForActiveHost(), 'only-in-temporary');
    expect((await storage.loadHostContexts()).toString(),
        isNot(contains('only-in-temporary')));
    expect(await storage.loadPendingOutbox(), isEmpty);
    ctrl.handleAppDetached();
    await tester.pump();
    expect(ctrl.state.isTemporaryChat, isFalse);
    expect(ctrl.getComposerDraftForScope('local', null), 'edited before pause');
    expect(ctrl.getComposerDraftForScope('local', 'slot-1'), isEmpty);
    expect(ctrl.getComposerDraftForScope('local', 'slot-30'), 'more');
    expect((reloaded['local']?['sessionDrafts'] as Map).containsKey('slot-30'),
        isFalse,
        reason: 'a new controller must not mutate the frame-zero snapshot');
    await tester.pump(const Duration(seconds: 3));
  });
}
