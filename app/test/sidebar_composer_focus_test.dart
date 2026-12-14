import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/data/grassbag_storage.dart';
import 'package:grassbag/main.dart' show GrassBagApp;
import 'package:grassbag/state/app_state.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui/chat/composer_bar.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _SidebarHost extends GrassBagController {
  _SidebarHost() {
    state = state.copyWith(
      onboardingCompleted: true,
      glassTier: GrassBagGlassTier.solid,
      nativeStatusHydrated: true,
      initialDomainsHydrated: true,
      connectionPhase: ConnectionPhase.connected,
      hosts: [state.localHost.copyWith(online: true, bridged: true)],
      modelName: 'Synthetic drawer fixture',
      sessions: const [
        ChatSessionItem(id: 'sidebar-saved', title: '离线已保存对话', group: '今天'),
      ],
    );
  }

  @override
  Future<void> probeAndRefreshHost(String id) async {}
}

const _drawerButton = ValueKey('top-left-false');
const _newChatButton = ValueKey('drawer-new-chat-btn');
const _temporaryButton = ValueKey('drawer-temp-chat-btn');
const _savedRow = ValueKey('row-sidebar-saved');
const _draft = '本机未发送草稿';
const _temporaryDraft = '仅存于合成临时会话的草稿';

class _SidebarApp {
  _SidebarApp(this.tester, this.ctrl);

  final WidgetTester tester;
  final _SidebarHost ctrl;

  Finder get input => find.descendant(
        of: find.byType(ChatComposerDock),
        matching: find.byType(EditableText),
      );
  EditableText get composer => tester.widget<EditableText>(input);
  Finder visible(Key key) => find.byKey(key).hitTestable();
  Future<void> tap(Key key) => tester.tap(visible(key));

  Future<void> frames([int count = 28]) async {
    for (var i = 0; i < count; i++) {
      await tester.pump(const Duration(milliseconds: 16));
    }
  }

  Future<void> openDrawer() async {
    await tap(_drawerButton);
    await frames();
    expect(visible(_newChatButton), findsOneWidget);
    expect(composer.focusNode.hasFocus, isFalse);
  }

  Future<void> existingDraft() async {
    await tester.enterText(input, _draft);
    await frames();
    expect(composer.focusNode.hasFocus, isTrue);
  }
}

Future<void> _inApp(
  WidgetTester tester, {
  bool reduce = false,
  required Future<void> Function(_SidebarApp) body,
}) async {
  tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = const Size(412, 915);
  tester.view.viewPadding = const FakeViewPadding(top: 26, bottom: 24);
  tester.platformDispatcher.accessibilityFeaturesTestValue =
      FakeAccessibilityFeatures(disableAnimations: reduce);
  addTearDown(tester.view.reset);
  addTearDown(tester.platformDispatcher.clearAccessibilityFeaturesTestValue);

  final ctrl = _SidebarHost();
  final app = _SidebarApp(tester, ctrl);
  await tester.pumpWidget(ProviderScope(
    overrides: [appProvider.overrideWith((_) => ctrl)],
    child: const GrassBagApp(skipLaunchGate: true),
  ));
  try {
    await app.frames();
    await body(app);
    expect(ctrl.state.pendingOutbox, isEmpty);
    expect(tester.takeException(), isNull);
  } finally {
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 20));
  }
}

void main() {
  setUp(() {
    GrassBagController.disableAutoAppUpdateCheck = true;
    SharedPreferences.setMockInitialValues({});
    GrassBagStorage.instance.resetCacheForTest();
  });

  final android = TargetPlatformVariant.only(TargetPlatform.android);
  for (final reduce in [false, true]) {
    testWidgets(
      'sidebar New Chat resumes the existing draft after dismissal (reduced: $reduce)',
      (tester) => _inApp(tester, reduce: reduce, body: (app) async {
        await app.existingDraft();
        await app.openDrawer();
        await app.tap(_newChatButton);
        if (!reduce) {
          await app.frames(2);
          expect(app.visible(_newChatButton), findsOneWidget);
          expect(app.composer.focusNode.hasFocus, isFalse);
        }

        await app.frames();
        expect(app.visible(_newChatButton), findsNothing);
        expect(app.ctrl.state.activeSessionId, isNull);
        expect(app.composer.controller.text, _draft);
        expect(app.composer.focusNode.hasFocus, isTrue);
        expect(tester.testTextInput.isVisible, isTrue);
      }),
      variant: android,
    );

    testWidgets(
      'sidebar Temporary Chat focuses only its in-memory draft (reduced: $reduce)',
      (tester) => _inApp(tester, reduce: reduce, body: (app) async {
        await app.existingDraft();
        await app.openDrawer();
        await app.tap(_temporaryButton);
        await app.frames();
        expect(app.ctrl.state.isTemporaryChat, isTrue);
        expect(app.composer.focusNode.hasFocus, isTrue);
        expect(app.composer.controller.text, isEmpty);

        await tester.enterText(app.input, _temporaryDraft);
        await app.frames(36);

        await app.openDrawer();
        await app.tap(_temporaryButton);
        await app.frames();
        expect(app.ctrl.state.isTemporaryChat, isFalse);
        expect(app.composer.controller.text, _draft);
        expect(app.composer.focusNode.hasFocus, isFalse);

        final prefs = await SharedPreferences.getInstance();
        expect(
          prefs
              .getKeys()
              .any((k) => '${prefs.get(k)}'.contains(_temporaryDraft)),
          isFalse,
        );
      }),
      variant: android,
    );
  }

  testWidgets(
    'reopening a closing sidebar cancels the superseded IME request',
    (tester) => _inApp(tester, body: (app) async {
      await app.existingDraft();
      await app.openDrawer();
      await app.tap(_newChatButton);
      await app.frames(3);
      expect(app.visible(_newChatButton), findsOneWidget);

      // Take over the reverse spring with an actual drawer drag. A later
      // passive Back must not complete the first, no-longer-current request.
      final gesture = await tester.startGesture(const Offset(306, 350));
      await gesture.moveBy(const Offset(34, 0),
          timeStamp: const Duration(milliseconds: 16));
      await app.frames(1);
      await gesture.moveBy(const Offset(50, 0),
          timeStamp: const Duration(milliseconds: 32));
      await gesture.up(timeStamp: const Duration(milliseconds: 48));
      await app.frames();
      expect(app.visible(_newChatButton), findsOneWidget);
      expect(app.composer.focusNode.hasFocus, isFalse);

      await tester.binding.handlePopRoute();
      await app.frames();
      expect(app.visible(_newChatButton), findsNothing);
      expect(app.composer.controller.text, _draft);
      expect(app.composer.focusNode.hasFocus, isFalse);
      expect(app.ctrl.state.toast?.text, isNot('再按一次返回退出 GrassBag'));
    }),
    variant: android,
  );

  testWidgets(
    'a conversation selected before the drawer settles never opens the old draft or IME',
    (tester) => _inApp(tester, body: (app) async {
      await app.existingDraft();
      await app.openDrawer();
      await app.tap(_newChatButton);
      await app.frames(2);
      expect(app.visible(_savedRow), findsOneWidget);
      await app.tap(_savedRow);
      await app.frames();
      expect(app.visible(_newChatButton), findsNothing);
      expect(app.ctrl.state.activeSessionId, 'sidebar-saved');
      expect(app.composer.controller.text, isEmpty);
      expect(app.composer.focusNode.hasFocus, isFalse);

      // The original draft is still available on an intentional return.
      await app.openDrawer();
      await app.tap(_newChatButton);
      await app.frames();
      expect(app.composer.controller.text, _draft);
      expect(app.composer.focusNode.hasFocus, isFalse);
    }),
    variant: android,
  );
}
