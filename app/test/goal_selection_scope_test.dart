import 'package:flutter/cupertino.dart' show CupertinoIcons;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/state/app_state.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui/detail/session_detail_page.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _original = SessionGoalRecord(
  id: 'goal-A',
  title: '原始目标',
  criteria: '原始标准',
  status: 'active',
  activation: 'armed',
  revision: 3,
);

Future<GrassBagController> _open(WidgetTester tester, List<SessionGoalRecord> goals) async {
  tester.view.physicalSize = const Size(720, 1240);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);
  final container = ProviderContainer();
  addTearDown(container.dispose);
  final ctrl = container.read(appProvider.notifier);
  await tester.pumpWidget(
    UncontrolledProviderScope(
      container: container,
      child: MaterialApp(
        theme: GrassBagTokens.resolve(GrassBagAccent.teal, Brightness.light).toMaterialTheme(),
        home: Scaffold(
          body: SessionDetailContent(
            isTabletPane: true,
            initialTab: 3,
            onOpenTerminal: () {},
            onOpenWebUi: () {},
            onOpenHostDetail: (_) {},
          ),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
  ctrl.state = ctrl.state.copyWith(activeSessionId: 'ordinary-1', goals: goals);
  await tester.pumpAndSettle();
  return ctrl;
}

Future<void> _tap(WidgetTester tester, Finder finder) async {
  await tester.ensureVisible(finder);
  await tester.tap(finder);
  await tester.pumpAndSettle();
}

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    GrassBagController.disableAutoAppUpdateCheck = true;
  });
  tearDown(() => GrassBagController.disableAutoAppUpdateCheck = false);

  for (final clear in [false, true]) {
    for (final changed in ['revision', 'session', 're-entry']) {
      testWidgets('ordinary Goal: ${clear ? 'clear' : 'edit'} cannot follow a changed $changed', (
        tester,
      ) async {
        final ctrl = await _open(tester, [_original]);
        await _tap(tester, clear ? find.byIcon(CupertinoIcons.trash).last : find.text('编辑'));
        if (!clear) {
          await tester.enterText(
            find.byWidgetPredicate((w) => w is EditableText && w.controller.text == _original.title),
            '过期草稿',
          );
          await tester.pumpAndSettle();
        }
        final newer = changed == 'revision' ? _original.copyWith(revision: 4, title: '其他设备刚刚修改') : _original;
        ctrl.state = ctrl.state.copyWith(
          activeSessionId: changed == 'session' ? 'ordinary-2' : 'ordinary-1',
          sessionRenderGen: ctrl.state.sessionRenderGen + (changed == 're-entry' ? 1 : 0),
          goals: [newer],
        );
        await tester.pumpAndSettle();
        await _tap(tester, find.text(clear ? '清除' : '保存目标'));
        expect(ctrl.state.goals.map((g) => g.toJson()), [newer.toJson()]);
        if (clear) {
          expect(ctrl.state.toast?.text, contains('请重新打开'));
          ctrl.dismissToast();
        } else {
          expect(find.text('过期草稿'), findsOneWidget);
          expect(find.textContaining('请重新打开'), findsOneWidget);
        }
      });
    }
  }

  for (final switched in [true, false]) {
    testWidgets('ordinary Goal: a stale create stays in the form (switched: $switched)', (tester) async {
      final ctrl = await _open(tester, []);
      await _tap(tester, find.text('新建目标'));
      final title = find.byWidgetPredicate((w) => w is EditableText && w.focusNode.hasPrimaryFocus);
      await tester.enterText(title, '新提议');
      final current = switched ? <SessionGoalRecord>[] : [_original];
      ctrl.state = ctrl.state.copyWith(
        activeSessionId: switched ? 'ordinary-2' : 'ordinary-1',
        goals: current,
      );
      await tester.pumpAndSettle();
      await _tap(tester, find.text('创建目标'));
      expect(ctrl.state.goals, current);
      expect(find.text('新提议'), findsOneWidget);
      expect(find.textContaining('请重新打开'), findsOneWidget);
    });
  }

  testWidgets('ordinary Goal: an unchanged draft remains editable and clearable', (tester) async {
    final draft = _original.copyWith(revision: 0, status: 'draft');
    final ctrl = await _open(tester, [draft]);
    await _tap(tester, find.text('编辑'));
    await tester.enterText(
      find.byWidgetPredicate((w) => w is EditableText && w.controller.text == _original.title),
      '确认后的目标',
    );
    await _tap(tester, find.text('保存目标'));
    expect(ctrl.state.goals.single.title, '确认后的目标');
    await _tap(tester, find.byIcon(CupertinoIcons.trash).last);
    await _tap(tester, find.text('清除'));
    expect(ctrl.state.goals, isEmpty);
  });
}
