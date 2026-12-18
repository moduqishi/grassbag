import 'dart:ui' show SemanticsAction;
import 'package:flutter/cupertino.dart' show CupertinoButton;
import 'package:flutter/foundation.dart';
import 'package:flutter/rendering.dart' show RenderParagraph;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/data/grassbag_storage.dart';
import 'package:grassbag/state/app_state.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui/onboarding/onboarding_page.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _native = MethodChannel('dev.grassbag/native');

Future<void> _settle(WidgetTester tester) async {
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 460));
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    SharedPreferences.setMockInitialValues({});
    GrassBagStorage.instance.resetCacheForTest();
    GrassBagController.disableAutoAppUpdateCheck = true;
  });

  tearDown(() {
    debugDefaultTargetPlatformOverride = null;
    GrassBagStorage.instance.resetCacheForTest();
  });

  Future<GrassBagController> launch(
    WidgetTester tester,
    Map<String, Object> Function() status,
    List<String> actions, {
    Size size = const Size(390, 844),
  }) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = size;
    addTearDown(tester.view.reset);
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(_native, (call) async {
      if (call.method == 'runtime.status') return status();
      if ({
        'runtime.bootstrap',
        'runtime.startEngine',
        'runtime.restartEngine',
      }.contains(call.method)) {
        actions.add(call.method);
        return {'ok': false, 'error': 'fixture: not a real download'};
      }
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(_native, null));
    final scope = ProviderContainer();
    addTearDown(scope.dispose);
    final ctrl = scope.read(appProvider.notifier);
    ctrl.setGlassTier(GrassBagGlassTier.solid);
    await tester.pumpWidget(UncontrolledProviderScope(
      container: scope,
      child: MaterialApp(
        theme: GrassBagTokens.resolve(GrassBagAccent.teal, Brightness.light)
            .toMaterialTheme(),
        home: const OnboardingPage(isFirstLaunch: true),
      ),
    ));
    await _settle(tester);
    await ctrl.refreshNativeStatus(skipAutoConnect: true, forceFresh: true);
    await _settle(tester);
    await tester.tap(find.text('开始配置'));
    await _settle(tester);
    return ctrl;
  }

  Future<void> finish(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 5));
    debugDefaultTargetPlatformOverride = null;
  }

  const ctaLabel = '改用远程连接';
  for (final layout in [
    (
      name: 'compact split large text',
      size: Size(320, 600),
      scale: 2.0,
      stacked: true
    ),
    (name: 'regular width', size: Size(820, 1180), scale: 1.0, stacked: false),
  ]) {
    testWidgets(
        'iPad ${layout.name}: local blocker and keyboard / semantic fallback',
        (tester) async {
      tester.platformDispatcher.textScaleFactorTestValue = layout.scale;
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      final sem = tester.ensureSemantics();
      try {
        final actions = <String>[];
        var status = <String, Object>{
          'localSetupState': 'os_unsupported',
          'minimumLocalOsMajor': 17,
          'sdkInt': 16,
        };
        final ctrl =
            await launch(tester, () => status, actions, size: layout.size);
        final localTitle = find.text('本机独立运行');
        final remoteTitle = find.text('连接远程电脑');
        if (layout.stacked) {
          expect(tester.getTopLeft(remoteTitle).dy,
              greaterThan(tester.getBottomLeft(localTitle).dy));
        } else {
          expect(tester.getTopLeft(remoteTitle).dy,
              closeTo(tester.getTopLeft(localTitle).dy, 1));
        }
        expect(find.textContaining('下载并部署'), findsNothing);
        final blockedTitle = find.text('系统版本不支持本机运行');
        final blockedReason = find.textContaining('17 或更高版本');
        final cta = find.widgetWithText(CupertinoButton, ctaLabel);
        for (final element in [
          blockedTitle,
          blockedReason,
          find.text(ctaLabel)
        ]) {
          final paragraph = tester.renderObject<RenderParagraph>(element);
          expect(paragraph.didExceedMaxLines, isFalse);
          final boxes = paragraph.getBoxesForSelection(TextSelection(
              baseOffset: 0,
              extentOffset: paragraph.text.toPlainText().length));
          expect(boxes, isNotEmpty);
          expect(
              boxes.every((box) =>
                  box.right <= paragraph.size.width + 1 &&
                  box.bottom <= paragraph.size.height + 1),
              isTrue);
        }
        await tester.ensureVisible(blockedReason);
        await _settle(tester);
        expect(tester.getSemantics(blockedReason).getSemanticsData().label,
            contains('17 或更高版本'));
        expect(tester.getSize(cta).height, greaterThanOrEqualTo(44));

        bool focusedInsideCta() {
          final item = cta.evaluate().single;
          final context = FocusManager.instance.primaryFocus?.context;
          if (context is! Element) return false;
          if (identical(context, item)) return true;
          var matched = false;
          context.visitAncestorElements((ancestor) {
            matched = identical(ancestor, item);
            return !matched;
          });
          return matched;
        }

        await tester.ensureVisible(find.text('选择运行方式'));
        await _settle(tester);
        var tabs = 0;
        for (; tabs < 20 && !focusedInsideCta(); tabs++) {
          await tester.sendKeyEvent(LogicalKeyboardKey.tab, platform: 'ios');
          await _settle(tester);
        }
        expect(focusedInsideCta(), isTrue,
            reason: 'Tab must reach the CTA without a pointer or requestFocus');
        expect(cta.hitTestable(), findsOneWidget);
        await tester.sendKeyEvent(LogicalKeyboardKey.enter, platform: 'ios');
        await _settle(tester);
        expect(find.byType(EditableText), findsWidgets);

        await tester.ensureVisible(localTitle);
        await tester.tap(localTitle);
        await _settle(tester);
        await tester.ensureVisible(cta);
        await _settle(tester);
        final semantic = find.semantics.byLabel(RegExp(ctaLabel));
        expect(semantic.evaluate(), hasLength(1));
        expect(
            semantic
                .evaluate()
                .single
                .getSemanticsData()
                .hasAction(SemanticsAction.tap),
            isTrue);
        tester.semantics.tap(semantic);
        await _settle(tester);
        expect(find.byType(EditableText), findsWidgets);

        await tester.ensureVisible(localTitle);
        await tester.tap(localTitle);
        await _settle(tester);
        status = {
          'localSetupState': 'available',
          'runtimeTotalBytes': 128 * 1024 * 1024,
          'runtimeDownloadBytes': 128 * 1024 * 1024,
        };
        await ctrl.refreshNativeStatus(skipAutoConnect: true, forceFresh: true);
        await _settle(tester);
        expect(find.textContaining('下载并部署'), findsOneWidget);
        final mirror = find.textContaining('切换镜像');
        await tester.ensureVisible(mirror);
        await _settle(tester);
        expect(mirror.hitTestable(), findsOneWidget);
        expect(ctrl.state.activeHostId, 'local');
        expect(actions, isEmpty);
        expect(tester.takeException(), isNull);
        expect(tabs, inInclusiveRange(1, 4),
            reason: 'the remote action should be early in keyboard order');
      } finally {
        sem.dispose();
        await finish(tester);
      }
    });
  }
}
