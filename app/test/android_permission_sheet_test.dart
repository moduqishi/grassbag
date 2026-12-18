import 'dart:ui' show SemanticsAction;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:grassbag/data/grassbag_storage.dart';
import 'package:grassbag/main.dart';
import 'package:grassbag/state/app_state.dart';
import 'package:grassbag/theme/grassbag_glass.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui/common/grassbag_sheets.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _RecordingPermissions extends GrassBagController {
  final selected = <String>[];

  @override
  Future<void> setConversationPermission(String permId) async {
    // Capture the exact UI decision; the separate live-host tests still
    // exercise the real setter and its Temporary Chat boundaries.
    selected.add(permId);
  }
}

Finder _key(String label) => find.byKey(ValueKey(label));
Finder _tier(String id) => _key('android-permission-tier-$id');
Finder get _close => _key('android-readable-sheet-close');

Future<_RecordingPermissions> _openApp(WidgetTester t,
    {bool narrow = false}) async {
  t.view.devicePixelRatio = 1;
  t.view.physicalSize = narrow ? const Size(320, 680) : const Size(412, 915);
  if (narrow) t.platformDispatcher.textScaleFactorTestValue = 2;
  addTearDown(t.view.reset);
  addTearDown(t.platformDispatcher.clearTextScaleFactorTestValue);
  final ctrl = _RecordingPermissions();
  ctrl.state = ctrl.state.copyWith(
    onboardingCompleted: true,
    glassTier: GrassBagGlassTier.solid,
    activeSessionId: 'permission-test-session',
    activePermissionId: 'workspace-write',
  );
  await t.pumpWidget(ProviderScope(
    overrides: [appProvider.overrideWith((_) => ctrl)],
    child: const GrassBagApp(skipLaunchGate: true),
  ));
  await t.pumpAndSettle();
  return ctrl;
}

Future<void> _menu(WidgetTester t) async {
  await t.tap(_key('composer-plus-btn'));
  await t.pumpAndSettle();
  final permission = _key('composer-plus-permission');
  await t.ensureVisible(permission);
  await t.pumpAndSettle();
  expect(permission.hitTestable(), findsOneWidget);
  await t.tap(permission.hitTestable());
  await t.pumpAndSettle();
  expect(_close.hitTestable(), findsOneWidget);
}

void main() {
  setUp(() {
    GrassBagController.disableAutoAppUpdateCheck = true;
    SharedPreferences.setMockInitialValues({});
    GrassBagStorage.instance.resetCacheForTest();
  });

  testWidgets(
    'Android permission sheet separates close and marked radio rows and requires explicit high privilege',
    (t) async {
      final ctrl = await _openApp(t);
      final semantics = t.ensureSemantics();
      try {
        await _menu(t);
        final heading = t
            .getSemantics(_key('android-readable-sheet-title'))
            .getSemanticsData();
        expect(heading.label, '操作权限');
        expect(heading.hasAction(SemanticsAction.tap), isFalse);
        final close = t.getSemantics(_close).getSemanticsData();
        expect(close.hasAction(SemanticsAction.tap), isTrue);
        expect(close.label, '关闭');
        expect(t.getSize(_close).shortestSide, greaterThanOrEqualTo(48));
        for (final tier in kPermissionTiers) {
          final finder = _tier(tier.id);
          final data = t.getSemantics(finder).getSemanticsData();
          final properties = t.widget<Semantics>(finder).properties;
          expect(data.label, contains(tier.name));
          expect(data.label, contains(tier.desc));
          expect(properties.inMutuallyExclusiveGroup, isTrue);
          expect(properties.checked, tier.id == 'workspace-write');
          expect(t.getSize(finder).shortestSide, greaterThanOrEqualTo(48));
          if (tier.risky) expect(data.label, contains('高权限'));
        }
        await t.tap(_close);
        await t.pumpAndSettle();
        expect(_close, findsNothing);
        expect(ctrl.selected, isEmpty);

        await _menu(t);
        await t.tap(_tier('danger-full-access'));
        await t.pumpAndSettle();
        expect(find.text('开启高权限模式「完全权限」？'), findsOneWidget);
        expect(find.textContaining('直接改文件和执行命令'), findsOneWidget);
        expect(ctrl.selected, isEmpty);
        await t.tap(find.text('取消'));
        await t.pumpAndSettle();
        expect(_close, findsOneWidget);
        expect(ctrl.selected, isEmpty);

        await t.tap(_tier('danger-full-access'));
        await t.pumpAndSettle();
        await t.tap(find.text('确认开启'));
        await t.pumpAndSettle();
        expect(ctrl.selected, ['danger-full-access']);
        expect(_close, findsNothing);
      } finally {
        semantics.dispose();
        await t.pumpWidget(const SizedBox.shrink());
        await t.pump(const Duration(seconds: 12));
      }
    },
    variant: TargetPlatformVariant.only(TargetPlatform.android),
  );

  testWidgets(
    'Android narrow permission sheet and per-session rules are reachable at 2x text with keyboard',
    (t) async {
      final ctrl = await _openApp(t, narrow: true);
      ctrl.state = ctrl.state.copyWith(
        sessionAllowedCommandPrefixes: const {
          'git status',
          'list local notes',
          'show saved recipes',
        },
      );
      final edit = find.byType(EditableText).first;
      const draft = 'Existing synthetic local draft';
      try {
        await t.enterText(edit, draft);
        await _menu(t);
        // The real '+' hands off focus and dismisses Gboard. Exercise
        // the sheet during insets delivery, before that keyboard settles.
        t.view.viewInsets = const FakeViewPadding(bottom: 262);
        await t.pumpAndSettle();
        expect(t.takeException(), isNull);
        expect(t.getRect(_close).bottom, lessThanOrEqualTo(680 - 262));

        // The existing list scrolls below the title instead of cutting
        // off the risk description at large type or above the IME.
        final risky = _tier('danger-full-access');
        await t.ensureVisible(risky);
        await t.pumpAndSettle();
        expect(risky.hitTestable(), findsOneWidget);

        final prefix = find.text('git status');
        await t.ensureVisible(prefix);
        await t.pumpAndSettle();
        await t.tap(prefix.hitTestable());
        await t.pumpAndSettle();
        expect(ctrl.state.sessionAllowedCommandPrefixes,
            {'list local notes', 'show saved recipes'});
        expect(ctrl.selected, isEmpty);

        final revokeAll = find.widgetWithText(TextButton, '全部撤销');
        await t.ensureVisible(revokeAll);
        await t.pumpAndSettle();
        await t.tap(revokeAll.hitTestable());
        await t.pumpAndSettle();
        expect(find.text('撤销全部自动放行规则？'), findsOneWidget);
        await t.tap(find.text('取消').hitTestable());
        await t.pumpAndSettle();
        expect(ctrl.state.sessionAllowedCommandPrefixes, hasLength(2));

        await t.tap(revokeAll.hitTestable());
        await t.pumpAndSettle();
        await t.tap(find.text('全部撤销').hitTestable().last);
        await t.pumpAndSettle();
        expect(ctrl.state.sessionAllowedCommandPrefixes, isEmpty);
        expect(ctrl.selected, isEmpty);

        await t.tap(_close);
        await t.pumpAndSettle();
        expect(t.widget<EditableText>(edit).controller.text, draft);
        expect(t.takeException(), isNull);
      } finally {
        await t.pumpWidget(const SizedBox.shrink());
        await t.pump(const Duration(seconds: 12));
      }
    },
    variant: TargetPlatformVariant.only(TargetPlatform.android),
  );
  testWidgets(
    'Ordinary pending permission identifies current and next without changing authorization',
    (t) async {
      final ctrl = await _openApp(t, narrow: true);
      ctrl.state = ctrl.state.copyWith(activePermissionId: 'read-only');
      final pending = (scope: ctrl.state.chatScope, permission: 'workspace-write', model: null, plan: null);
      ctrl.state = ctrl.state.copyWith(deferredChatControls: pending, isStreaming: true);
      await t.pumpAndSettle();
      final semantics = t.ensureSemantics();
      const summary = '当前：只读模式\n下一条：工作区内修改';
      final summaryKey = _key('ordinary-staged-permission-summary');
      try {
        await t.tap(_key('composer-plus-btn'));
        await t.pumpAndSettle();
        final permission = _key('composer-plus-permission');
        await t.ensureVisible(permission);
        await t.pumpAndSettle();
        expect(find.descendant(of: permission, matching: find.text(summary)), findsOneWidget);
        final permissionSemantics = t.getSemantics(permission).getSemanticsData();
        expect(permissionSemantics.value, summary);
        await t.tap(permission.hitTestable());
        await t.pumpAndSettle();

        expect(summaryKey.hitTestable(), findsOneWidget);
        expect(find.text(summary), findsOneWidget);
        expect(t.getSemantics(summaryKey).getSemanticsData().label, summary);
        expect(t.widget<Semantics>(_tier('workspace-write')).properties.checked, isTrue);
        expect(ctrl.state.activePermissionId, 'read-only');
        expect(ctrl.selected, isEmpty);

        // A canceled or discarded request can never present itself as active.
        ctrl.state = ctrl.state.copyWith(clearDeferredChatControls: true);
        await t.pumpAndSettle();
        expect(summaryKey, findsNothing);
        expect(t.widget<Semantics>(_tier('read-only')).properties.checked, isTrue);
        expect(ctrl.state.activePermissionId, 'read-only');

        // Only an actual applied receipt transitions the currently active tier.
        ctrl.state = ctrl.state.copyWith(activePermissionId: 'workspace-write');
        await t.pumpAndSettle();
        expect(summaryKey, findsNothing);
        expect(t.widget<Semantics>(_tier('workspace-write')).properties.checked, isTrue);
        expect(ctrl.selected, isEmpty);
        expect(t.takeException(), isNull);
      } finally {
        semantics.dispose();
        await t.pumpWidget(const SizedBox.shrink());
        await t.pump(const Duration(seconds: 12));
      }
    },
    variant: TargetPlatformVariant.only(TargetPlatform.android),
  );

  testWidgets(
    'Android permission sheet uses compact header geometry and concentric card without dead top band',
    (t) async {
      await _openApp(t);
      try {
        await _menu(t);
        final closeRect = t.getRect(_close);
        final firstTierRect = t.getRect(_tier(kPermissionTiers.first.id));
        // Header-to-first-row vertical gap must stay compact (no dead empty top band).
        expect(firstTierRect.top - closeRect.bottom, lessThanOrEqualTo(24));
        // Must wrap tiers inside GrassBagSheetSection concentric well.
        expect(
          find.ancestor(
            of: _tier(kPermissionTiers.first.id),
            matching: find.byType(GrassBagSheetSection),
          ),
          findsOneWidget,
        );
        // Must show crisp pill badge text for default and risky tiers.
        expect(find.text('默认'), findsOneWidget);
        expect(find.text('高权限'), findsOneWidget);
        expect(t.takeException(), isNull);
      } finally {
        await t.pumpWidget(const SizedBox.shrink());
        await t.pump(const Duration(seconds: 12));
      }
    },
    variant: TargetPlatformVariant.only(TargetPlatform.android),
  );

  testWidgets(
    'showGrassBagSheet honors preferredHeight for non-scrollable sheets instead of inflating to 660dp',
    (t) async {
      t.view.devicePixelRatio = 1;
      t.view.physicalSize = const Size(412, 915);
      addTearDown(t.view.reset);
      final ctrl = _RecordingPermissions();
      ctrl.state = ctrl.state.copyWith(
        onboardingCompleted: true,
        glassTier: GrassBagGlassTier.solid,
      );
      await t.pumpWidget(ProviderScope(
        overrides: [appProvider.overrideWith((_) => ctrl)],
        child: MaterialApp(
          theme: ThemeData.dark(),
          home: Builder(
            builder: (ctx) => Scaffold(
              body: Center(
                child: ElevatedButton(
                  key: const ValueKey('open-nonscroll-sheet'),
                  onPressed: () => showGrassBagSheet<void>(
                    ctx,
                    title: '紧凑大纲',
                    preferredHeight: 280,
                    scrollableBody: false,
                    bodyBuilder: (_) => const SizedBox.expand(
                      key: ValueKey('nonscroll-sheet-body'),
                    ),
                  ),
                  child: const Text('open'),
                ),
              ),
            ),
          ),
        ),
      ));
      await t.pumpAndSettle();
      try {
        await t.tap(_key('open-nonscroll-sheet'));
        await t.pumpAndSettle();
        final bodyRect = t.getRect(_key('nonscroll-sheet-body'));
        // Previously max(660, 280) stretched body to ~580dp; now it stays bounded by 280dp.
        expect(bodyRect.height, lessThanOrEqualTo(280));
        expect(t.takeException(), isNull);
      } finally {
        await t.pumpWidget(const SizedBox.shrink());
        await t.pump(const Duration(seconds: 2));
      }
    },
  );
}
