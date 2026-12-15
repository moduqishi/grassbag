import 'dart:ui' show SemanticsAction;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:gbridge_client/gbridge_client.dart';
import 'package:grassbag/state/app_state.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui/chat/composer_bar.dart';

const _scope = '本次仅查看示例文档，不修改文件。';
const _once = '允许本次';
const _no = '这次不允许';
const _save = '总是允许';
const _never = '总是拒绝';

Map<String, dynamic> _request({
  Object? detail = _scope,
  bool legacy = false,
}) =>
    {
      'id': 'access',
      'header': '查看示例',
      'question': '可否查看示例？',
      if (detail != null) 'detail': detail,
      'options': [
        for (final label in [_no, _save, if (!legacy) _never, _once]) {'label': label},
      ],
      'intent': {
        'kind': 'approval',
        'approve': _once,
        'reject': _no,
        if (legacy) 'always': _save else 'remember': {'approve': _save, 'reject': _never},
        'subject': {'name': '样本 A', 'icon': 'https://invalid.test/icon.png'},
        'display': {
          'detail': {'en': 'Not the wire scope'}
        },
      },
    };

ActiveUserQuestion _parse(
  List<Map<String, dynamic>> questions, {
  Map<String, dynamic> extra = const {},
}) =>
    GrassBagController.parseUserQuestionForTest(PendingInteraction.fromJson({
      'id': 'event',
      'kind': 'user_questions',
      'event': 'user-questions/request',
      'sessionId': 'session-a',
      'payload': {'questions': questions, ...extra},
    }));

Map<String, dynamic> _answer(String label) => {
      'answers': [
        {
          'id': 'access',
          'selected': [label]
        },
      ],
    };

Widget _page(ActiveUserQuestion question, {Brightness mode = Brightness.light}) => MaterialApp(
      theme: ThemeData(
        brightness: mode,
        extensions: [GrassBagTokens.resolve(GrassBagAccent.teal, mode)],
      ),
      home: Scaffold(
        body: Center(child: buildUserQuestionTakeoverForTest(question)),
      ),
    );

void main() {
  for (final legacy in [true, false]) {
    final version = legacy ? '0.2 always' : '0.3 remember';
    test('DSH $version: labels are not inferred by order or wording', () {
      final item = _parse([_request(legacy: legacy)]).allQuestions.single;
      expect(item.callId, isNull);
      expect(item.hasReviewableScope, isTrue);
      expect(item.acceptsFreeText, isFalse);
      for (final label in [_once, _no, _save, if (!legacy) _never]) {
        expect(item.acceptsApprovalAnswer(_answer(label)), isTrue);
      }
      expect(item.acceptsApprovalAnswer(_answer('Allow')), isFalse);
      final choice = {
        'id': 'access',
        'selected': [_once]
      };
      for (final entries in [
        [
          {...choice, 'custom': 'approval'}
        ],
        [
          {...choice, 'id': 'other'}
        ],
        [
          {
            ...choice,
            'selected': [_once, _no]
          }
        ],
        [choice, choice],
      ]) {
        expect(item.acceptsApprovalAnswer({'answers': entries}), isFalse);
      }
    });

    test('DSH $version: no scope permits only the explicit one-time refusal', () {
      for (final missing in [
        null,
        '',
        '\n\t',
        '\u200b\u200d',
        false,
        {'en': 'only metadata'}
      ]) {
        final item = _parse([_request(legacy: legacy, detail: missing)]).allQuestions.single;
        expect(item.hasReviewableScope, isFalse);
        expect(item.options.where(item.permitsSelection), [_no]);
        expect(item.acceptsApprovalAnswer(_answer(_no)), isTrue);
        expect(item.acceptsApprovalAnswer(_answer(_once)), isFalse);
        expect(item.acceptsApprovalAnswer(_answer(_save)), isFalse);
        expect(item.acceptsApprovalAnswer(_answer(_never)), isFalse);
      }
    });
  }

  test('a conflicting identity or malformed fixed decision never grants access', () {
    final bound = _request()..['callId'] = 'current';
    final ambiguous = _request();
    (ambiguous['intent'] as Map)['reject'] = _once;
    final malformed = _request()..['options'] = [];
    final joined = _request()..['id'] = 'other';
    final matching = _parse([bound], extra: {'callId': 'current'}).allQuestions.single;
    expect(matching.callId, 'current');
    expect(matching.hasReviewableScope, isTrue);
    for (final bad in [
      _parse([bound], extra: {'callId': 'old'}),
      _parse([bound], extra: {'sessionId': 'another'}),
      _parse([bound], extra: {'agentId': 'another'}),
      _parse([bound], extra: {'timeout': 3}),
      _parse([bound], extra: {'state': 'continued'}),
      _parse([
        bound
      ], extra: {
        'wait': {'callId': 'current'}
      }),
      _parse([_request()..['multiSelect'] = true]),
      _parse([ambiguous]),
      _parse([malformed]),
      _parse([bound, joined]),
    ]) {
      for (final item in bad.allQuestions) {
        expect(item.hasReviewableScope, isFalse);
        expect(item.acceptsFreeText, isFalse);
        expect(item.options.where(item.permitsSelection), isEmpty);
      }
    }
  });

  testWidgets('a scoped request reads as plain text before the exact actions', (t) async {
    await t.pumpWidget(_page(_parse([_request()])));
    expect(find.text('申请对象：样本 A'), findsOneWidget);
    expect(find.text('Not the wire scope'), findsNothing);
    expect(find.byType(EditableText), findsNothing);
    expect(t.getSemantics(find.text(_scope)).getSemanticsData().label, contains(_scope));
    expect(t.getBottomLeft(find.text(_scope)).dy, lessThan(t.getTopLeft(find.text(_no)).dy));
    expect(t.getSemantics(find.text(_no)).getSemanticsData().hasAction(SemanticsAction.tap), isTrue);
    expect(find.text('提交选择'), findsNothing);
    await t.tap(find.text(_no));
    await t.pumpAndSettle();
    expect(find.text('提交选择'), findsOneWidget);
    expect(t.getSemantics(find.text(_no)), isSemantics(isButton: true, isSelected: true));
  });

  testWidgets('a missing scope never offers free-form or permanent decisions', (t) async {
    await t.pumpWidget(_page(_parse([_request(detail: null)])));
    expect(find.textContaining('无法批准'), findsOneWidget);
    expect(find.text(_no), findsOneWidget);
    expect(find.text('跳过'), findsOneWidget);
    expect(find.text(_once), findsNothing);
    expect(find.text(_save), findsNothing);
    expect(find.text(_never), findsNothing);
    expect(find.byType(EditableText), findsNothing);
    await t.pumpWidget(_page(_parse([_request()..['options'] = []])));
    expect(find.textContaining('请到主机核对'), findsOneWidget);
    await t.pumpWidget(_page(_parse([_request(), _request()])));
    expect(find.text(_once), findsNothing);
    expect(t.takeException(), isNull);
    expect(find.byType(EditableText), findsNothing);
    expect(find.text('跳过'), findsOneWidget);
  });

  testWidgets('expanded scope stays above the keyboard and navigation returns when there is room', (t) async {
    GrassBagController.disableAutoAppUpdateCheck = true;
    SharedPreferences.setMockInitialValues({});
    final container = ProviderContainer();
    final editor = TextEditingController();
    final focus = FocusNode();
    final room = ValueNotifier<double>(322);
    addTearDown(() {
      container.dispose();
      editor.dispose();
      focus.dispose();
      room.dispose();
    });
    t.view.devicePixelRatio = 1;
    t.view.physicalSize = const Size(360, 800);
    t.view.viewInsets = const FakeViewPadding(bottom: 286);
    t.platformDispatcher.textScaleFactorTestValue = 2;
    addTearDown(t.view.reset);
    addTearDown(t.platformDispatcher.clearTextScaleFactorTestValue);
    final ctrl = container.read(appProvider.notifier);
    final text = List.filled(90, 'Only read the example.').join('\n');
    ctrl.state = ctrl.state.copyWith(
      activeSessionId: 'session-a',
      activeQuestion: _parse([_request(detail: text)]),
      glassTier: GrassBagGlassTier.solid,
      activePendingInteractionCount: 1,
    );
    await t.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: MaterialApp(
          home: Scaffold(
              body: Align(
        alignment: Alignment.bottomCenter,
        child: ValueListenableBuilder<double>(
          valueListenable: room,
          builder: (_, h, child) => ConstrainedBox(
            constraints: BoxConstraints(maxWidth: 336, maxHeight: h),
            child: child,
          ),
          child: ChatComposerDock(
            controller: editor,
            focusNode: focus,
            onOpenTerminal: () {},
            onScrollToBottom: () {},
            showScrollToBottom: true,
          ),
        ),
      ))),
    ));
    await t.pumpAndSettle();
    final nav = find.byKey(const ValueKey('scroll-down-droplet'));
    expect(t.takeException(), isNull);
    expect(nav, findsNothing);
    expect(find.text(text), findsOneWidget);
    await t.ensureVisible(find.text(_no));
    await t.pumpAndSettle();
    expect(find.text(_no).hitTestable(), findsOneWidget);
    expect(t.getBottomLeft(find.text('跳过')).dy, lessThanOrEqualTo(800 - 286));
    t.view.viewInsets = FakeViewPadding.zero;
    room.value = 740;
    await t.pumpAndSettle();
    expect(nav, findsOneWidget);
    expect(t.takeException(), isNull);
    await t.pumpWidget(const SizedBox.shrink());
    await t.pump(const Duration(seconds: 10));
  }, variant: TargetPlatformVariant.only(TargetPlatform.android));

  for (final mode in Brightness.values) {
    for (final scale in [1.0, 2.0]) {
      testWidgets('multi-question detail scrolls above IME: $mode $scale', (t) async {
        t.view.devicePixelRatio = 1;
        t.view.physicalSize = const Size(360, 740);
        t.platformDispatcher.textScaleFactorTestValue = scale;
        addTearDown(t.view.reset);
        addTearDown(t.platformDispatcher.clearTextScaleFactorTestValue);
        const first = '![not a remote image](https://invalid.test/image)';
        final body = List.filled(65, '正文保持完整').join('\n');
        final question = _parse([
          {
            'id': 'first',
            'question': '图例',
            'detail': first,
            'options': ['A']
          },
          {
            'id': 'normal',
            'question': '是否允许？',
            'options': ['Allow', 'Deny']
          },
          {
            'id': 'long',
            'question': '更多',
            'detail': body,
            'options': ['Done']
          },
        ]);
        await t.pumpWidget(_page(question, mode: mode));
        expect(find.text(first), findsOneWidget);
        expect(find.byType(Image), findsNothing);
        expect(question.allQuestions[1].acceptsFreeText, isTrue);
        expect(find.text('Allow'), findsOneWidget);
        expect(find.textContaining('无法批准'), findsNothing);
        expect(t.widget<Text>(find.text(body)).maxLines, isNull);
        final edit = find.byType(EditableText).first;
        await t.ensureVisible(edit);
        await t.enterText(edit, 'synthetic');
        t.view.viewInsets = const FakeViewPadding(bottom: 286);
        await t.pumpAndSettle();
        final last = find.text('Done');
        await t.ensureVisible(last);
        await t.pumpAndSettle();
        expect(last.hitTestable(), findsOneWidget);
        expect(t.getBottomLeft(last).dy, lessThanOrEqualTo(740 - 286));
        expect(t.takeException(), isNull);
      }, variant: TargetPlatformVariant.only(TargetPlatform.android));
    }
  }
}
