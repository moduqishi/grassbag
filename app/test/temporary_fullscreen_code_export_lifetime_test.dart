import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gbridge_client/gbridge_client.dart';
import 'package:grassbag/data/grassbag_storage.dart';
import 'package:grassbag/state/app_state.dart';
import 'package:grassbag/theme/grassbag_glass.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui/chat/turn_process_widget.dart';
import 'package:grassbag/ui/common/grassbag_sheets.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _native = MethodChannel('dev.grassbag/native');
const _events = MethodChannel('dev.grassbag/native_events');

class _ScopeController extends GrassBagController {
  void setHost(String host) => state = state.copyWith(activeHostId: host);
  String get host => state.activeHostId;
  int get generation => state.sessionRenderGen;

  void showScope(String id, {required bool temporary}) {
    state = state.copyWith(
      activeSessionId: id,
      isTemporaryChat: temporary,
      sessionRenderGen: state.sessionRenderGen + 1,
    );
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final calls = <MethodCall>[];
  late _ScopeController controller;
  late ProviderContainer container;
  bool acceptFile = true;
  Completer<bool>? delayedFileReply;

  setUp(() {
    calls.clear();
    acceptFile = true;
    delayedFileReply = null;
    SharedPreferences.setMockInitialValues({});
    GrassBagStorage.instance.resetCacheForTest();
    GrassBagController.disableAutoAppUpdateCheck = true;
    messenger.setMockMethodCallHandler(_events, (_) async => null);
    messenger.setMockMethodCallHandler(_native, (call) async {
      if (!call.method.startsWith('device.share')) return null;
      calls.add(call);
      if (call.method != 'device.shareFile') return true;
      final delayed = delayedFileReply;
      return delayed != null ? await delayed.future : acceptFile;
    });
    controller = _ScopeController();
    container = ProviderContainer(
        overrides: [appProvider.overrideWith((_) => controller)]);
    addTearDown(container.dispose);
    container.read(appProvider);
  });

  tearDown(() {
    messenger.setMockMethodCallHandler(_native, null);
    messenger.setMockMethodCallHandler(_events, null);
    GrassBagController.disableAutoAppUpdateCheck = false;
  });

  Future<void> mountViewer(WidgetTester tester, bool temporary) async {
    controller.showScope('fixture', temporary: temporary);
    final code = List.generate(18, (i) => 'print($i)').join('\n');
    final turn = NormalizedTurn(
      turnId: 'fixture-turn',
      status: 'completed',
      userMessage: const NormalizedUserMessage(
          id: 'fixture-question', text: 'synthetic'),
      assistantText: '```python\n$code\n```\n',
    );
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          navigatorKey: grassBagNavigatorKey,
          theme: GrassBagTokens.resolve(GrassBagAccent.teal, Brightness.light)
              .toMaterialTheme(),
          home: Scaffold(
            body: SingleChildScrollView(
              child: TurnView(
                // Match the production host/render-generation/turn key.
                key: ValueKey(
                    '${controller.host}:${controller.generation}:${turn.stableKey}'),
                turn: turn, isLastTurn: true, onOpenTerminal: () {},
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final full = find.byTooltip('全屏查看代码').first;
    await tester.ensureVisible(full);
    await tester.tap(full);
    await tester.pumpAndSettle();
    expect(find.text('分享 / 导出'), findsOneWidget);
  }

  for (final platform in [TargetPlatform.android, TargetPlatform.iOS]) {
    final variant = TargetPlatformVariant.only(platform);
    testWidgets(
        '$platform live private fullscreen keeps the named share action',
        (tester) async {
      await mountViewer(tester, true);
      await tester.tap(find.text('分享 / 导出'));
      await tester.pumpAndSettle();
      expect(calls.single.method, 'device.shareFile');
      expect(calls.single.arguments['filename'], 'grassbag-snippet.py');
    }, variant: variant);

    testWidgets(
        '$platform late failed receipt after leaving private chat must not export again',
        (tester) async {
      final lateResult = Completer<bool>();
      delayedFileReply = lateResult;
      await mountViewer(tester, true);
      await tester.tap(find.text('分享 / 导出'));
      await tester.pumpAndSettle();
      expect(calls.map((c) => c.method), ['device.shareFile']);

      controller.showScope('ordinary-after-exit', temporary: false);
      await tester.pumpAndSettle();
      lateResult.complete(false);
      await tester.pumpAndSettle();
      expect(calls.map((c) => c.method), ['device.shareFile']);
    }, variant: variant);

    testWidgets(
        '$platform already-retired fullscreen button cannot export into successor scope',
        (tester) async {
      await mountViewer(tester, true);
      final button = find.ancestor(
        of: find.text('分享 / 导出'),
        matching: find.byType(GrassBagSecondaryGlassButton),
      );
      final oldTap = tester.widget<GrassBagSecondaryGlassButton>(button).onTap;
      controller.showScope('fixture', temporary: true);
      oldTap!();
      await tester.pumpAndSettle();
      expect(calls.map((c) => c.method), isEmpty);
    }, variant: variant);

    testWidgets(
        '$platform the successor can share after revoking an old same-ID viewer',
        (tester) async {
      await mountViewer(tester, true);
      final oldTap = tester
          .widget<GrassBagSecondaryGlassButton>(find.ancestor(
            of: find.text('分享 / 导出'),
            matching: find.byType(GrassBagSecondaryGlassButton),
          ))
          .onTap!;
      grassBagNavigatorKey.currentState!.pop();
      await tester.pumpAndSettle();
      controller.showScope('fixture', temporary: true);
      final oldFence = find.byTooltip('全屏查看代码').first;
      await tester.ensureVisible(oldFence);
      await tester.tap(oldFence);
      await tester.pumpAndSettle();
      expect(find.text('分享 / 导出'), findsNothing);
      await mountViewer(tester, true);
      oldTap();
      await tester.tap(find.text('分享 / 导出'));
      await tester.pumpAndSettle();
      expect(calls.map((c) => c.method), ['device.shareFile']);
      expect(calls.single.arguments['filename'], 'grassbag-snippet.py');
    }, variant: variant);

    testWidgets(
        '$platform host leaves and returns before a frame: old viewer stays revoked',
        (tester) async {
      final delayed = Completer<bool>();
      delayedFileReply = delayed;
      await mountViewer(tester, true);
      await tester.tap(find.text('分享 / 导出'));
      await tester.pumpAndSettle();
      final oldHost = controller.host;
      controller.setHost('second-fixture-host');
      controller.setHost(oldHost);
      delayed.complete(false);
      await tester.pumpAndSettle();
      await tester.tap(find.text('分享 / 导出'));
      await tester.pumpAndSettle();
      expect(calls.map((c) => c.method), ['device.shareFile']);
    }, variant: variant);

    testWidgets(
        '$platform dismissing the viewer cancels stale callbacks before disposal',
        (tester) async {
      final delayed = Completer<bool>();
      delayedFileReply = delayed;
      await mountViewer(tester, true);
      final oldTap = tester
          .widget<GrassBagSecondaryGlassButton>(find.ancestor(
            of: find.text('分享 / 导出'),
            matching: find.byType(GrassBagSecondaryGlassButton),
          ))
          .onTap!;
      await tester.tap(find.text('分享 / 导出'));
      await tester.pumpAndSettle();
      grassBagNavigatorKey.currentState!.pop();
      expect(find.text('分享 / 导出'), findsOneWidget);
      oldTap();
      delayed.complete(false);
      await tester.pumpAndSettle();
      expect(calls.map((c) => c.method), ['device.shareFile']);
    }, variant: variant);

    testWidgets(
        '$platform a live refusal still uses the existing in-scope text fallback',
        (tester) async {
      acceptFile = false;
      await mountViewer(tester, true);
      await tester.tap(find.text('分享 / 导出'));
      await tester.pumpAndSettle();
      expect(
          calls.map((c) => c.method), ['device.shareFile', 'device.shareText']);
    }, variant: variant);

    testWidgets(
        '$platform actual ordinary fullscreen export retains the named file and fallback',
        (tester) async {
      acceptFile = false;
      await mountViewer(tester, false);
      await tester.tap(find.text('分享 / 导出'));
      await tester.pumpAndSettle();
      expect(
          calls.map((c) => c.method), ['device.shareFile', 'device.shareText']);
      expect(calls.first.arguments['filename'], 'grassbag-snippet.py');
      expect(calls.every((c) => c.arguments['temporary'] == null), isTrue);
    }, variant: variant);
  }
}
