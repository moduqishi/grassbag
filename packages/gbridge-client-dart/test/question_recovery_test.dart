import 'package:gbridge_client/gbridge_client.dart';
import 'package:test/test.dart';

const q = {
  'id': 'topic',
  'question': 'Topic?',
  'options': [
    {'label': 'Books'}
  ]
};
Map<String, dynamic> call(String id, {String state = 'continued', List<Object?> questions = const [q]}) =>
    {'callId': id, 'state': state, 'questions': questions};
TurnsPage page(
  List<Object> active, {
  String sid = 'ordinary',
  List<Object> settled = const [],
  List<Object> nextStep = const [],
  List<Object> nextTurn = const [],
  Map<String, dynamic> override = const {},
}) =>
    TurnsPage.fromJson({
      'sessionId': sid,
      'projections': {
        'asOfSeq': 22,
        'values': {
          'userQuestions': {'active': active, 'settled': settled},
          'inbox': {'next-step': nextStep, 'next-turn': nextTurn},
        },
        ...override,
      },
    });

void main() {
  test('continued questions retain call and question identity across re-entry, not across sessions', () {
    final one = page([call('c1')]).deferredQuestions!;
    final again = page([call('c1')]).deferredQuestions!;
    final other = page([call('c1')], sid: 'other').deferredQuestions!;
    expect(one.sequence, 22);
    final item = one.items.single;
    expect(item.id, again.items.single.id);
    expect(item.id, isNot(other.items.single.id));
    expect(item.payload['callId'], 'c1');
    expect(item.payload['questions'], [q]);
    expect(
        item.matchesRequest(
            const PendingInteraction(id: 'event', kind: 'user_questions', sessionId: 'ordinary', payload: {
          'wait': {'callId': 'c1', 'timed': true}
        })),
        isTrue);
    expect(item.matchesRequest(other.items.single), isFalse);
    expect(
        item.matchesRequest(const PendingInteraction(
            id: 'event', kind: 'approval', sessionId: 'ordinary', payload: {'callId': 'c1'})),
        isFalse);
  });
  test('continued only; no live, queued or already answered questions', () {
    Object reply(String callId) => {
          'source': {'kind': 'user-question-reply', 'callId': callId}
        };
    final snapshot = page([
      call('open', state: 'open'),
      call('ready'),
      call('done'),
      call('waiting'),
      call('queued')
    ], settled: [
      {'callId': 'done', 'answers': []}
    ], nextTurn: [
      reply('queued'),
      {
        'source': {'kind': 'ordinary'}
      }
    ], nextStep: [
      reply('waiting')
    ]).deferredQuestions!;
    expect(snapshot.items.map((e) => e.payload['callId']), ['ready']);
    expect(page([]).deferredQuestions!.items, isEmpty);
  });
  test('an incomplete, cached or ambiguous projection cannot restore a reply', () {
    for (final p in [
      page([call('a')], override: {'kind': 'cached'}),
      page([call('a')], override: {'sessionId': 'other'}),
      page([call('a')], override: {'asOfSeq': null}),
      page([
        call('a')
      ], override: {
        'values': {
          'userQuestions': {
            'active': [call('a')],
            'settled': []
          }
        }
      }),
      page([call('a')], nextTurn: [{}]),
      page([call('a'), call('a', state: 'open')]),
      page([call('')]),
    ]) {
      expect(p.deferredQuestions, isNull);
    }
  });
  test('no approval, plan, duplicate or malformed question can use the late reply path', () {
    for (final questions in <List<Object?>>[
      [
        {
          ...q,
          'intent': {'kind': 'approval'}
        }
      ],
      [
        {
          ...q,
          'intent': {'kind': 'plan-review'}
        }
      ],
      [q, q],
      [q, null],
      [],
      [
        {...q, 'id': ''}
      ],
      [
        {
          ...q,
          'options': ['Books']
        }
      ],
      [
        {
          ...q,
          'options': [
            {'label': 'Books'},
            {'label': 'Books'}
          ]
        }
      ],
    ]) {
      final items = page([call('bad', questions: questions), call('ok')]).deferredQuestions!.items;
      expect(items.single.payload['callId'], 'ok');
    }
    expect(
        page([
          {
            ...call('bad'),
            'intent': {'kind': 'approval'}
          }
        ]).deferredQuestions!.items,
        isEmpty);
  });
  test('snapshot does not keep mutable option or prompt references', () {
    final option = {'label': 'Books'};
    final original = <String, dynamic>{
      ...q,
      'options': [option]
    };
    final item = page([
      call('ok', questions: [original])
    ]).deferredQuestions!.items.single;
    option['label'] = 'Changed';
    original['question'] = 'Changed';
    expect(item.payload['questions'], [q]);
    expect(() => item.payload['callId'] = 'other', throwsUnsupportedError);
  });
}
