import 'package:flutter_test/flutter_test.dart';

import 'package:grassbag/state/domain_models.dart';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:grassbag/main.dart' show GrassBagApp;
import 'package:grassbag/state/app_state.dart' show GrassBagController, appProvider;
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  final record = <String, Object>{
    'id': 'goal-synthetic',
    'revision': 4,
    'phase': 'active',
    'objective': 'An offline fixture only',
    'maxGoalRounds': 3,
  };

  test('DSH cold projection does not imply live activation', () {
    final goal = SessionGoalRecord.fromJson({
      'goal': record,
      'roundsStarted': 2,
    });
    expect(goal.isArmed, isFalse);
    expect(goal.isDisarmed, isFalse);
    expect(goal.isActivationUnknown, isTrue);
    expect(goal.statusLabel, '目标状态待确认');
    expect(goal.revision, 4);
    expect(goal.roundsStarted, 2);
    expect(goal.maxGoalRounds, 3);
    expect(goal.progressPct, 0);
  });

  test('only an official creation receipt can gate a first send', () {
    expect(SessionGoalRecord.hasCreationReceipt({
      'v': 1,
      'result': {'ref': {'id': 'goal-x', 'revision': 1}},
    }), isTrue);
    for (final result in [true, null, {'ok': true},
        {'ref': {'id': '', 'revision': 1}},
        {'ref': {'id': 'goal-x', 'revision': 0}},
        {'ref': {'id': 'goal-x', 'revision': '1'}}]) {
      expect(SessionGoalRecord.hasCreationReceipt({'result': result}), isFalse);
    }
  });

  test('explicit live activation stays authoritative', () {
    final goal = SessionGoalRecord.fromJson({
      ...record,
      'roundsStarted': 2,
      'activation': 'armed',
    });
    expect(goal.isArmed, isTrue);
    expect(goal.statusLabel, '第 2 / 3 轮');
    expect(goal.progressPct, 0);
  });

  test('lightweight refresh can only retain the exact live goal revision', () {
    final live = SessionGoalRecord.fromJson({...record, 'activation': 'armed'});
    expect(SessionGoalRecord.fromJson({'goal': record})
        .withMatchingLiveActivation([live]).isArmed, isTrue);
    expect(SessionGoalRecord.fromJson({'goal': {...record, 'revision': 5}})
        .withMatchingLiveActivation([live]).isArmed, isFalse);
    expect(SessionGoalRecord.fromJson({...record, 'activation': 'disarmed'})
        .withMatchingLiveActivation([live]).isDisarmed, isTrue);
    expect(SessionGoalRecord.fromJson({'goal': {...record, 'id': 'unrelated'}})
        .withMatchingLiveActivation([live]).isArmed, isFalse);
  });

  test('legacy temporary Goal activation still uses its original fallback', () {
    final projected = SessionGoalRecord.fromJson(
      {'goal': record},
      legacyActivation: true,
    );
    final live = SessionGoalRecord.fromJson({...record, 'activation': 'armed'});
    expect(projected.isDisarmed, isTrue);
    expect(projected.statusLabel, '待恢复');
    expect(projected.withMatchingLiveActivation([live], legacyActivation: true).isArmed, isTrue);
  });

  testWidgets('Android Goal strip distinguishes draft and live controls', (t) async {
    GrassBagController.disableAutoAppUpdateCheck = true;
    SharedPreferences.setMockInitialValues({});
    t.view.devicePixelRatio = 1;
    t.view.physicalSize = const Size(412, 915);
    addTearDown(t.view.reset);
    final ctrl = GrassBagController();
    ctrl.state = ctrl.state.copyWith(
      activeSessionId: 'goal-ui-fixture',
      onboardingCompleted: true,
      glassTier: GrassBagGlassTier.solid,
      goals: [SessionGoalRecord.fromJson({'goal': record, 'roundsStarted': 2})],
    );
    await t.pumpWidget(ProviderScope(
      overrides: [appProvider.overrideWith((_) => ctrl)],
      child: const GrassBagApp(skipLaunchGate: true),
    ));
    await t.pumpAndSettle();
    expect(find.text('目标状态待确认'), findsOneWidget);
    expect(find.byTooltip('继续目标'), findsNothing);
    expect(find.byTooltip('暂停目标'), findsNothing);
    ctrl.state = ctrl.state.copyWith(goals: [
      SessionGoalRecord.fromJson({...record, 'activation': 'armed', 'roundsStarted': 2}),
    ]);
    await t.pumpAndSettle();
    expect(find.byTooltip('暂停目标'), findsOneWidget);
    expect(find.byTooltip('继续目标'), findsNothing);
    ctrl.state = ctrl.state.copyWith(goals: [
      const SessionGoalRecord(id: 'draft-only', title: 'Fixture draft', criteria: '', status: 'draft'),
    ]);
    await t.pumpAndSettle();
    expect(find.text('目标草稿'), findsOneWidget);
    expect(find.byTooltip('暂停目标'), findsNothing);
    expect(find.byTooltip('继续目标'), findsNothing);
  });

  test('unknown activation fails closed, completed phase remains complete', () {
    final unknown = SessionGoalRecord.fromJson({...record, 'activation': 'future-state'});
    final completed = SessionGoalRecord.fromJson({...record, 'phase': 'complete'});
    expect(unknown.isArmed, isFalse);
    expect(unknown.isDisarmed, isFalse);
    expect(unknown.isActivationUnknown, isTrue);
    expect(completed.isCompleted, isTrue);
    expect(completed.progressPct, 100);
  });
}
