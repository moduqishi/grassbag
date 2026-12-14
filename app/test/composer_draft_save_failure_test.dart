import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/data/grassbag_storage.dart';
import 'package:grassbag/main.dart' show GrassBagApp;
import 'package:grassbag/state/app_state.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';

const _key = 'flutter.grassbag_host_contexts_v1';
const _warning = ValueKey('ordinary-draft-save-warning');
const _retry = ValueKey('ordinary-draft-save-retry');

enum _Result { ok, refused, exception }

// Leave the plugin's real legacy cache and controller intact. Only replace
// platform persistence, so an optimistic getString isn't proof of a save.
class _Backend extends InMemorySharedPreferencesStore {
  _Backend() : super.empty();

  var writes = 0;
  var result = _Result.ok;
  Completer<void>? holdNext;
  Completer<void>? writeStarted;
  int active = 0;
  int peakActive = 0;
  bool failRead = false;
  bool containedTemporary = false;

  @override
  Future<Map<String, Object>> getAll() {
    if (failRead) throw StateError('storage unavailable');
    return super.getAll();
  }

  @override
  Future<bool> setValue(String type, String key, Object value) async {
    if (value.toString().contains('temporary-only-marker')) {
      containedTemporary = true;
    }
    if (key != _key) return super.setValue(type, key, value);
    writes++;
    final gate = holdNext;
    holdNext = null;
    final outcome = result;
    writeStarted?.complete();
    writeStarted = null;
    active++;
    if (active > peakActive) peakActive = active;
    try {
      if (gate != null) await gate.future;
      if (outcome == _Result.exception) throw StateError('storage unavailable');
      if (outcome == _Result.refused) return false;
      return await super.setValue(type, key, value);
    } finally {
      active--;
    }
  }

  Future<Map<String, dynamic>> confirmed() async {
    final raw = (await super.getAll())[_key] as String?;
    return raw == null ? {} : jsonDecode(raw) as Map<String, dynamic>;
  }

  Future<String?> draft(String host, String sid) async =>
      (await confirmed())[host]?['sessionDrafts']?[sid] as String?;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final storage = GrassBagStorage.instance;
  late SharedPreferencesStorePlatform previous;
  late _Backend backend;
  setUp(() {
    previous = SharedPreferencesStorePlatform.instance;
    backend = _Backend();
    SharedPreferencesStorePlatform.instance = backend;
    SharedPreferences.resetStatic();
    storage.resetCacheForTest();
    GrassBagController.disableAutoAppUpdateCheck = true;
    GrassBagController.preloadedInitialHostContexts = null;
  });
  tearDown(() {
    GrassBagController.preloadedInitialHostContexts = null;
    GrassBagController.disableAutoAppUpdateCheck = false;
    storage.resetCacheForTest();
    SharedPreferences.resetStatic();
    SharedPreferencesStorePlatform.instance = previous;
  });

  Future<GrassBagController> shell(WidgetTester tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(412, 915);
    addTearDown(tester.view.reset);
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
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
    ctrl.selectSession('a');
    await tester.pump();
    await tester.pump(const Duration(seconds: 2));
    return ctrl;
  }

  Future<void> settle(WidgetTester tester) async {
    await tester.pump(const Duration(milliseconds: 450));
    await tester.pump(const Duration(milliseconds: 1250));
    await tester.pump(const Duration(milliseconds: 360));
    expect(tester.takeException(), isNull);
  }

  Future<void> close(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 3));
  }

  for (final failure in [_Result.refused, _Result.exception]) {
    testWidgets(
        'ordinary draft: $failure keeps the editor, retry saves the latest revision only',
        (tester) async {
      final ctrl = await shell(tester);
      final host = ctrl.state.activeHostId;
      final field = find.byType(EditableText).first;
      await tester.enterText(field, '上一个版本');
      await settle(tester);
      expect(await backend.draft(host, 'a'), '上一个版本');
      backend.result = failure;
      await tester.enterText(field, '调整统计图的留白');
      await settle(tester);
      expect(ctrl.getComposerDraftForActiveHost(), '调整统计图的留白');
      expect(tester.widget<EditableText>(field).controller.text, '调整统计图的留白');
      expect(await backend.draft(host, 'a'), '上一个版本');
      expect(find.byKey(_warning), findsOneWidget);
      final prefs = await SharedPreferences.getInstance();
      // Legacy SharedPreferences has already optimistically mutated its cache.
      expect(
          prefs.getString('grassbag_host_contexts_v1'), contains('调整统计图的留白'));
      final original = await storage.loadHostContexts();
      expect(original[host]?['sessionDrafts']['a'], '上一个版本');
      final before = backend.writes;
      final turns = ctrl.state.turns.length;
      final editor = tester.widget<EditableText>(field);
      expect(editor.focusNode.hasFocus, isTrue);

      // The last edit is still inside the composer's 400 ms input debounce.
      backend.result = _Result.ok;
      final gate = backend.holdNext = Completer<void>();
      await tester.enterText(field, '按下重试前又补了一句');
      await tester.pump(const Duration(milliseconds: 30));
      final selection = editor.controller.selection;
      await tester.tap(find.byKey(_retry));
      await tester.pump();
      expect(backend.writes, before + 1);
      expect(find.text('保存中'), findsOneWidget);
      expect(tester.widget<TextButton>(find.byKey(_retry)).onPressed, isNull);
      expect(editor.focusNode.hasFocus, isTrue);
      expect(editor.controller.selection, selection);
      expect(await backend.draft(host, 'a'), '上一个版本');

      // Even if an older success arrives before the normal 400 ms sync,
      // it must not dismiss the warning for a newer edit.
      await tester.enterText(field, '最终的文字');
      await tester.pump(const Duration(milliseconds: 30));
      gate.complete();
      await tester.pump();
      expect(find.byKey(_warning), findsOneWidget);
      expect(await backend.draft(host, 'a'), '按下重试前又补了一句');
      await settle(tester);
      expect(await backend.draft(host, 'a'), '最终的文字');
      expect(backend.writes, before + 2);
      expect(find.byKey(_warning), findsNothing);
      expect(editor.focusNode.hasFocus, isTrue);
      expect(editor.controller.text, '最终的文字');
      expect(ctrl.state.turns, hasLength(turns));
      expect(ctrl.state.pendingOutbox, isEmpty);
      await close(tester);

      // Discard both caches: restoration now has to use the platform value.
      SharedPreferences.resetStatic();
      storage.resetCacheForTest();
      final reloaded = await storage.loadHostContexts();
      expect(reloaded[host]?['sessionDrafts']['a'], '最终的文字');
    });
  }

  testWidgets(
      'ordinary draft: readable warning, failed clear and retry never restore an older string',
      (tester) async {
    final ctrl = await shell(tester);
    final host = ctrl.state.activeHostId;
    final field = find.byType(EditableText).first;
    await tester.enterText(field, '清除之前');
    await settle(tester);
    backend.result = _Result.refused;
    await tester.enterText(field, '');
    await settle(tester);
    expect(find.textContaining('未能清除旧草稿'), findsOneWidget);
    expect(find.bySemanticsLabel(RegExp('重试保存草稿，不发送消息')), findsOneWidget);
    expect(await backend.draft(host, 'a'), '清除之前');
    tester.view.physicalSize = const Size(320, 695);
    tester.view.viewInsets = const FakeViewPadding(bottom: 305);
    tester.platformDispatcher.textScaleFactorTestValue = 2;
    await settle(tester);
    expect(tester.getSize(find.byKey(_retry)).height, greaterThanOrEqualTo(48));
    expect(tester.getSize(find.byKey(_retry)).width, greaterThanOrEqualTo(48));
    expect(tester.getBottomRight(find.byKey(_retry)).dy, lessThan(390));
    expect(tester.getBottomRight(field).dy, lessThan(390));
    await tester.tap(find.byKey(_retry));
    await settle(tester);
    expect(find.byKey(_warning), findsOneWidget);
    expect(tester.widget<EditableText>(field).controller.text, isEmpty);
    backend.result = _Result.ok;
    await tester.tap(find.byKey(_retry));
    await settle(tester);
    expect(await backend.draft(host, 'a'), isNull);
    expect(find.byKey(_warning), findsNothing);
    expect(tester.widget<EditableText>(field).controller.text, isEmpty);
    await close(tester);
  });

  testWidgets(
      'ordinary draft: a different session, host or temporary editor cannot retry a stale action',
      (tester) async {
    final ctrl = await shell(tester);
    final host = ctrl.state.activeHostId;
    final field = find.byType(EditableText).first;
    backend.result = _Result.refused;
    await tester.enterText(field, '留在这个对话');
    await settle(tester);
    final scope = ctrl.activeDraftScope!;
    expect(find.byKey(_warning), findsOneWidget);
    ctrl.selectSession('b');
    await settle(tester);
    expect(find.byKey(_warning), findsNothing);
    expect(ctrl.getComposerDraftForScope(host, 'a'), '留在这个对话');
    final remote = ctrl.addRemoteHost('https://example.invalid',
        name: 'other', silent: true, autoProbe: false)!;
    ctrl.state =
        ctrl.state.copyWith(activeHostId: remote.id, activeSessionId: 'a');
    await settle(tester);
    expect(find.byKey(_warning), findsNothing);
    final previous = backend.writes;
    ctrl.retryComposerDraft(scope);
    await settle(tester);
    expect(backend.writes, previous);
    expect(ctrl.getComposerDraftForActiveHost(), isEmpty);
    ctrl.state = ctrl.state.copyWith(activeHostId: host);
    await settle(tester);
    expect(find.byKey(_warning), findsOneWidget);

    ctrl.startTemporaryChat(announce: false);
    await settle(tester);
    expect(ctrl.state.isTemporaryChat, isTrue);
    final before = backend.writes;
    await tester.enterText(field, 'temporary-only-marker');
    await settle(tester);
    ctrl.retryComposerDraft(scope);
    ctrl.handleAppInactivating();
    ctrl.handleAppPaused();
    await settle(tester);
    expect(ctrl.getComposerDraftForActiveHost(), 'temporary-only-marker');
    expect(ctrl.activeDraftScope, isNull);
    expect(find.byKey(_warning), findsNothing);
    expect(backend.writes, before);
    ctrl.exitTemporaryChat(silent: true);
    await settle(tester);
    expect(backend.containedTemporary, isFalse);
    expect(ctrl.getComposerDraftForScope(host, 'a'), '留在这个对话');
    await close(tester);
  });

  testWidgets(
      'draft owner: a fresh ordinary draft and a private one never share the null session key',
      (tester) async {
    final ctrl = await shell(tester);
    ctrl.startNewChat();
    await settle(tester);
    final host = ctrl.state.activeHostId;
    final field = find.byType(EditableText).first;
    await tester.enterText(field, '普通新建草稿');
    await tester.pump(const Duration(milliseconds: 10));
    expect(ctrl.getComposerDraftForActiveHost(), isEmpty);
    ctrl.startTemporaryChat(announce: false);
    await settle(tester);
    expect(ctrl.activeDraftScope, isNull);
    expect(tester.widget<EditableText>(field).controller.text, isEmpty);
    expect(await backend.draft(host, '__new__'), '普通新建草稿');
    // Even a completely empty private visit saves the ordinary host's
    // context on exit. Measure that control, not a guessed write count.
    final emptyStart = backend.writes;
    ctrl.exitTemporaryChat(silent: true);
    await settle(tester);
    final emptyExitWrites = backend.writes - emptyStart;
    expect(emptyExitWrites, 1);
    ctrl.startTemporaryChat(announce: false);
    await settle(tester);
    final before = backend.writes;
    await tester.enterText(field, 'temporary-only-marker');
    await tester.pump(const Duration(milliseconds: 10));
    expect(backend.writes, before);
    ctrl.exitTemporaryChat(silent: true);
    await settle(tester);
    expect(tester.widget<EditableText>(field).controller.text, '普通新建草稿');
    expect(ctrl.getComposerDraftForActiveHost(), '普通新建草稿');
    expect(await backend.draft(host, '__new__'), '普通新建草稿');
    expect(backend.containedTemporary, isFalse);
    expect(backend.writes, before + emptyExitWrites);
    await close(tester);
  });

  testWidgets(
      'ordinary draft: failed startup read cannot wipe other hosts or resurrect a cleared draft',
      (tester) async {
    await backend.setValue(
        'String',
        _key,
        jsonEncode({
          'local': {
            'sessionDrafts': {'a': '上次编辑', 'b': '另一份'}
          },
          'other': {
            'sessionDrafts': {'a': '其他主机'}
          },
        }));
    backend.failRead = true;
    await shell(tester);
    final field = find.byType(EditableText).first;
    await tester.enterText(field, '先保留');
    await settle(tester);
    expect(find.byKey(_warning), findsOneWidget);
    expect(backend.writes, 1);
    backend.failRead = false;
    await tester.enterText(field, '');
    await tester.pump();
    await tester.tap(find.byKey(_retry));
    await settle(tester);
    expect(await backend.draft('other', 'a'), '其他主机');
    expect(await backend.draft('local', 'b'), '另一份');
    expect(await backend.draft('local', 'a'), isNull);
    expect(find.byKey(_warning), findsNothing);
    await close(tester);
  });

  test(
      'ordinary draft: queue freezes each snapshot and never trusts a failed optimistic cache',
      () async {
    final drafts = <String, dynamic>{'a': '第一个快照'};
    final contexts = {
      'local': <String, dynamic>{'sessionDrafts': drafts},
    };
    final gate = backend.holdNext = Completer<void>();
    final started = backend.writeStarted = Completer<void>();
    final first = storage.saveHostContexts(contexts);
    await started.future.timeout(const Duration(seconds: 5));
    var readFinished = false;
    final hydration = storage.tryLoadHostContexts().whenComplete(() {
      readFinished = true;
    });
    await Future<void>.delayed(Duration.zero);
    drafts['a'] = '等待写入的第二份快照';
    final secondStarted = backend.writeStarted = Completer<void>();
    final secondGate = backend.holdNext = Completer<void>();
    final second = storage.saveHostContexts(contexts);
    drafts['a'] = '未请求写入的值';
    backend.result = _Result.refused;
    gate.complete();
    expect(await first, isTrue);
    await secondStarted.future.timeout(const Duration(seconds: 5));
    await Future<void>.delayed(Duration.zero);
    expect(readFinished, isFalse);
    secondGate.complete();
    expect(await second, isFalse);
    expect((await hydration)?['local']?['sessionDrafts']['a'], '第一个快照');
    expect(backend.peakActive, 1);
    expect(await backend.draft('local', 'a'), '第一个快照');
    final prefs = await SharedPreferences.getInstance();
    expect(
        prefs.getString('grassbag_host_contexts_v1'), contains('等待写入的第二份快照'));
    expect((await storage.loadHostContexts())['local']?['sessionDrafts']['a'],
        '第一个快照');
  });

  testWidgets('ordinary draft: delayed old write cannot overwrite a newer edit',
      (tester) async {
    final ctrl = await shell(tester);
    final host = ctrl.state.activeHostId;
    final gate = backend.holdNext = Completer<void>();
    ctrl.setComposerDraftForActiveHost('先写');
    ctrl.handleAppInactivating();
    await tester.pump();
    expect(backend.active, 1);
    ctrl.setComposerDraftForActiveHost('后写');
    ctrl.handleAppInactivating();
    await tester.pump();
    gate.complete();
    await settle(tester);
    expect(await backend.draft(host, 'a'), '后写');
    expect(backend.peakActive, 1);
    await close(tester);
  });
}
