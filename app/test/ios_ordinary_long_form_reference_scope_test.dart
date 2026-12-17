import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/data/grassbag_storage.dart';
import 'package:grassbag/main.dart';
import 'package:grassbag/state/app_state.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _aText = '合成甲主机第一行\n甲主机第二行\n甲主机第三行';
const _bText = '合成乙主机：另存草稿';
const _aReference = '仅属于甲主机的合成引用';
const _bHost = ManagedHost(
  id: 'fixture-b',
  isLocal: false,
  name: '合成乙主机',
  address: 'fixture://offline',
  latency: '–',
  online: false,
  bridged: false,
);
final _oldRow = find.text(_aReference).hitTestable();

Future<GrassBagController> _openAReferences(WidgetTester tester) async {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = const Size(390, 844);
  addTearDown(tester.view.reset);

  final ctrl = GrassBagController();
  ctrl.state = ctrl.state.copyWith(
    onboardingCompleted: true,
    glassTier: GrassBagGlassTier.solid,
    hosts: [ctrl.state.localHost, _bHost],
  );
  await tester.pumpWidget(ProviderScope(
    overrides: [appProvider.overrideWith((_) => ctrl)],
    child: const GrassBagApp(skipLaunchGate: true),
  ));
  await tester.pumpAndSettle();
  expect(ctrl.state.activeHostId, 'local');
  expect(ctrl.state.isTemporaryChat, isFalse);
  ctrl.state = ctrl.state.copyWith(
    sessions: [
      const ChatSessionItem(id: 'only-a', title: _aReference, group: 'local')
    ],
  );
  ctrl.setComposerDraftForScope(_bHost.id, null, _bText);
  await tester.pumpAndSettle();
  await tester.enterText(find.byType(EditableText).first, _aText);
  await tester.pump(const Duration(milliseconds: 450));
  await tester.pumpAndSettle();
  expect(ctrl.getComposerDraftForActiveHost(), _aText);
  await tester.tap(
      find.byKey(const ValueKey('composer-expand-editor-btn')).hitTestable());
  await tester.pumpAndSettle();
  expect(find.text('长文编辑'), findsOneWidget);
  await tester
      .tap(find.byKey(const ValueKey('expanded-editor-ref-btn')).hitTestable());
  await tester.pumpAndSettle();
  expect(_oldRow, findsOneWidget);
  return ctrl;
}

Future<void> _dispose(WidgetTester tester) async {
  await tester.pumpWidget(const SizedBox.shrink());
  await tester.pump(const Duration(seconds: 12));
}

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    GrassBagStorage.instance.resetCacheForTest();
    GrassBagController.disableAutoAppUpdateCheck = true;
  });
  tearDown(() => GrassBagController.disableAutoAppUpdateCheck = false);
  final ios = TargetPlatformVariant.only(TargetPlatform.iOS);

  testWidgets(
      'ordinary iPhone late reference tap cannot enter the replacement host draft',
      (tester) async {
    try {
      final ctrl = await _openAReferences(tester);
      // Release the real pointer after switchHost rebinds the draft, before
      // the next frame can remove the original host's reference row.
      final touch = await tester.startGesture(tester.getCenter(_oldRow));
      await ctrl.switchHost(_bHost.id, announce: false);
      expect(ctrl.state.activeHostId, _bHost.id);
      expect(ctrl.state.isTemporaryChat, isFalse);
      expect(ctrl.state.sessions, isEmpty);
      expect(ctrl.getComposerDraftForActiveHost(), _bText);
      await touch.up();
      await tester.pumpAndSettle();

      expect(ctrl.getComposerDraftForScope('local', null), _aText);
      expect(ctrl.getComposerDraftForScope(_bHost.id, null), _bText,
          reason:
              'another host must never receive the previous host\'s reference');
      expect(find.text('完成 (1)'), findsNothing);
      expect(tester.takeException(), isNull);
    } finally {
      await _dispose(tester);
    }
  }, variant: ios);

  testWidgets(
      'ordinary iPhone late release after exiting reference picker does not change the draft',
      (tester) async {
    try {
      final ctrl = await _openAReferences(tester);
      final rowContext = tester.element(_oldRow);
      final closingRoute = ModalRoute.of(rowContext)!;
      final touch = await tester.startGesture(tester.getCenter(_oldRow));
      // Pop the reference picker while the pointer still belongs to its row.
      // The closing transition has not removed this row from the render tree.
      closingRoute.navigator!.pop<void>();
      expect(closingRoute.isCurrent, isFalse);
      await touch.up();
      await tester.pumpAndSettle();
      expect(find.text('长文编辑'), findsOneWidget);
      expect(ctrl.getComposerDraftForActiveHost(), _aText);
      expect(ctrl.getComposerDraftForScope(_bHost.id, null), _bText);
      expect(tester.takeException(), isNull);
    } finally {
      await _dispose(tester);
    }
  }, variant: ios);

  testWidgets(
      'ordinary iPhone current reference route inserts only in its own draft',
      (tester) async {
    try {
      final ctrl = await _openAReferences(tester);
      await tester.tap(_oldRow);
      await tester.pumpAndSettle();
      expect(ctrl.getComposerDraftForActiveHost(), '$_aText@session:only-a');
      final done = find.text('完成 (1)').hitTestable();
      expect(done, findsOneWidget);
      await tester.tap(done);
      await tester.pumpAndSettle();
      await tester.tap(find.text('收起').hitTestable());
      await tester.pumpAndSettle();
      expect(ctrl.getComposerDraftForActiveHost(), '$_aText@session:only-a');
      expect(ctrl.getComposerDraftForScope(_bHost.id, null), _bText);
      expect(tester.takeException(), isNull);
    } finally {
      await _dispose(tester);
    }
  }, variant: ios);
}
