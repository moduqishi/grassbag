import 'package:flutter/material.dart';
import 'package:grassbag/ui/chat/composer_bar.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gbridge_client/gbridge_client.dart';
import 'package:grassbag/state/app_state.dart';

void main() {
  final markdown = '# Exact current plan\n${List.filled(120, 'A detailed step.').join('\n')}';
  UserQuestionItem parse({String? detail, String? callId, String? wireCallId, bool review = true}) =>
      GrassBagController.parseUserQuestionForTest(PendingInteraction.fromJson({
        'id': 'interaction-1', 'kind': 'user_questions', 'sessionId': 'synthetic',
        'payload': {if (wireCallId != null) 'wait': {'callId': wireCallId}, 'questions': [{
          'id': review ? 'plan-review' : 'ordinary',
          'question': 'Approve this plan?',
          'options': ['Approve', 'Keep planning'],
          if (detail != null) 'detail': detail,
          if (callId != null) 'intent': {'kind': 'plan-review', 'callId': callId, 'approve': 'Approve'},
        }]},
      })).allQuestions.single;

  test('preserves the exact full plan and its official review identity', () {
    final q = parse(detail: markdown, callId: 'current-call');
    expect(q.detail, markdown);
    expect(q.callId, 'current-call');
    expect(q.permitsSelection('Approve'), isTrue);
    expect(q, isNot(parse(detail: '# Different plan', callId: 'current-call')));
  });
  testWidgets('approval card shows the full plan before choices, and blocks blind approval', (tester) async {
    Widget page(UserQuestionItem item) => MaterialApp(home: Scaffold(body: Center(
      child: buildUserQuestionTakeoverForTest(ActiveUserQuestion(
        interactionId: 'synthetic', title: 'Plan review', prompt: 'Approve this plan?',
        options: item.options, questions: [item],
      )),
    )));
    await tester.pumpWidget(page(parse(detail: markdown, callId: 'call-1')));
    expect(find.byWidgetPredicate((w) => w is SelectableText && w.data == markdown), findsOneWidget);
    expect(find.byType(Scrollable), findsWidgets);
    await tester.pumpWidget(page(parse(callId: 'call-2')));
    expect(find.text('没有收到本次计划的正文，无法批准。请让助手重新提交计划。'), findsOneWidget);
    expect(find.text('Approve'), findsNothing);
    expect(find.text('Keep planning'), findsOneWidget);
  });

  test('missing detail or missing call identity cannot be approved', () {
    for (final q in [parse(callId: 'current-call'), parse(detail: markdown),
        parse(detail: markdown, callId: 'old', wireCallId: 'new')]) {
      expect(q.permitsSelection('Approve'), isFalse);
      expect(q.permitsSelection('Keep planning'), isTrue);
    }
    expect(parse(review: false).permitsSelection('Approve'), isTrue);
  });
}
