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
  final clipboardWrites = <String>[];
  Completer<void>? clipboardReply;
  late _ScopeController controller;
  late ProviderContainer container;
  bool acceptFile = true;
  Completer<bool>? delayedFileReply;

  setUp(() {
    calls.clear();
    clipboardWrites.clear();
    clipboardReply = null;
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
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') {
        clipboardWrites.add((call.arguments as Map)['text'] as String);
        await clipboardReply?.future;
      }
      return null;
    });
    controller = _ScopeController();
    container = ProviderContainer(
        overrides: [appProvider.overrideWith((_) => controller)]);
    addTearDown(container.dispose);
    container.read(appProvider);
  });

  tearDown(() {
    messenger.setMockMethodCallHandler(SystemChannels.platform, null);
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

  final copy = find.text('复制代码');
  final copied = find.text('已复制');

  VoidCallback currentCopyAction(WidgetTester tester) => tester
      .widget<GrassBagPrimaryGlassButton>(find.ancestor(
        of: copy,
        matching: find.byType(GrassBagPrimaryGlassButton),
      ))
      .onTap!;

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

    testWidgets(
        '$platform copy guard: old same-ID generation does not dispatch',
        (tester) async {
      await mountViewer(tester, true);
      final stale = currentCopyAction(tester);
      controller.showScope('fixture', temporary: true);
      stale();
      await tester.pump(const Duration(seconds: 5));
      expect(clipboardWrites, isEmpty);
      expect(container.read(appProvider).toast?.text, isNot('已复制代码'));
    }, variant: variant);

    testWidgets(
        '$platform copy guard: popped view cannot dispatch before disposal',
        (tester) async {
      await mountViewer(tester, true);
      final stale = currentCopyAction(tester);
      grassBagNavigatorKey.currentState!.pop();
      expect(copy, findsOneWidget);
      stale();
      await tester.pumpAndSettle();
      await tester.pump(const Duration(seconds: 5));
      expect(clipboardWrites, isEmpty);
    }, variant: variant);

    testWidgets(
        '$platform copy guard: no early success or late feedback after exit',
        (tester) async {
      final pending = Completer<void>();
      clipboardReply = pending;
      await mountViewer(tester, true);
      await tester.tap(copy);
      await tester.pumpAndSettle();
      final early = container.read(appProvider).toast?.text;
      controller.showScope('after-copy', temporary: false);
      pending.complete();
      await tester.pumpAndSettle();
      final late = container.read(appProvider).toast?.text;
      await tester.pump(const Duration(seconds: 5));
      expect(clipboardWrites, hasLength(1));
      expect(early, isNot('已复制代码'));
      expect(late, isNot('已复制代码'));
      expect(copied, findsNothing);
    }, variant: variant);

    for (final temporary in [false, true]) {
      testWidgets(
          '$platform copy guard: active temporary=$temporary can copy',
          (tester) async {
        await mountViewer(tester, temporary);
        await tester.tap(copy);
        await tester.pumpAndSettle();
        expect(clipboardWrites.single, contains('print(17)'));
        expect(container.read(appProvider).toast?.text, '已复制代码');
        expect(copied, findsOneWidget);
        await tester.pump(const Duration(seconds: 5));
      }, variant: variant);
    }

    testWidgets('$platform copy: live refusal is not success', (tester) async {
      final pending = Completer<void>();
      clipboardReply = pending;
      await mountViewer(tester, true);
      await tester.tap(copy);
      await tester.pumpAndSettle();
      pending.completeError(PlatformException(code: 'synthetic-copy-refused'));
      await tester.pumpAndSettle();
      expect(clipboardWrites, hasLength(1));
      expect(container.read(appProvider).toast?.text, '复制失败');
      expect(copied, findsNothing);
      await tester.pump(const Duration(seconds: 5));
    }, variant: variant);

    for (final latestSucceeded in [false, true]) {
      testWidgets(
          '$platform copy: latest receipt wins (success=$latestSucceeded)',
          (tester) async {
        final older = Completer<void>();
        final newer = Completer<void>();
        await mountViewer(tester, true);
        clipboardReply = older;
        await tester.tap(copy);
        await tester.pump();
        clipboardReply = newer;
        await tester.tap(copy);
        await tester.pump();
        expect(clipboardWrites, hasLength(2));
        expect(copied, findsNothing);

        void finish(Completer<void> receipt, {required bool succeeded}) {
          if (succeeded) {
            receipt.complete();
          } else {
            receipt.completeError(PlatformException(code: 'synthetic-copy-refused'));
          }
        }

        final expected = latestSucceeded ? '已复制代码' : '复制失败';
        finish(newer, succeeded: latestSucceeded);
        await tester.pumpAndSettle();
        expect(container.read(appProvider).toast?.text, expected);
        expect(copied, latestSucceeded ? findsOneWidget : findsNothing);
        finish(older, succeeded: !latestSucceeded);
        await tester.pumpAndSettle();
        expect(container.read(appProvider).toast?.text, expected);
        expect(copied, latestSucceeded ? findsOneWidget : findsNothing);
        expect(clipboardWrites, hasLength(2)); // No undo or clipboard clearing.
        await tester.pump(const Duration(seconds: 5));
      }, variant: variant);
    }
  }
}
