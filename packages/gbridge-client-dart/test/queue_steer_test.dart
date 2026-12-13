import 'package:gbridge_client/gbridge_client.dart';
import 'package:test/test.dart';

void main() {
  test('vanilla follow retains a routing ID but no empty history row at a turn cut', () {
    final normalizer = VanillaDshNormalizer();
    final records = <Map<String, dynamic>>[
      {'type': 'event', 'event': {'type': 'turn/start', 'seq': 1, 'data': {'turn': 1}}},
    ];
    String? opening;
    expect(normalizer.normalizeEvents('one', records, onOpeningTurn: (id) => opening = id), isEmpty);
    expect(opening, 'turn-1');
    final user = {
      'type': 'user/message',
      'seq': 5,
      'data': {
        'id': 'm1',
        'source': {'kind': 'user', 'rpcId': 'client-turn-first'},
        'content': [{'type': 'text', 'text': '重复内容'}],
      },
    };
    final live = normalizer.normalizeEvents('one', [user], incremental: true, activeTurnId: opening);
    expect(live.single['turnId'], 'turn-1');
    records.addAll([user, {'type': 'turn/end', 'seq': 7, 'data': {'turn': 1}}]);
    final full = normalizer.normalizeEvents('one', records,
        onOpeningTurn: (_) => fail('A closed turn must not remain active'));
    expect(full.single['turnId'], 'turn-1');
    expect(full.single['userMessage']['id'], 'm1');
  });

  for (final legacy in [false, true]) {
    test('inbox and split follow are one prompt; never reserve a future numeric ID (legacy: $legacy)', () {
      const request = 'client-turn-first';
      final reducer = TurnStreamReducer(const [
        NormalizedTurn(turnId: request, status: 'streaming',
            userMessage: NormalizedUserMessage(id: 'u-$request', text: '重复内容'), steps: []),
      ]);
      void frame(String type, Map<String, dynamic> data) =>
          reducer.apply(StreamFrame(op: 'event', channel: 'session:one', type: type, data: data));
      bool observe(String messageId, String? requestId) =>
          reducer.observePromptInboxItem(messageId: messageId, requestId: requestId);
      expect(observe('m2', null), isFalse);
      expect(observe('m2', 'q-later'), isFalse);
      expect(observe('m2', 'client-turn-second'), isFalse);
      if (legacy) {
        expect(observe('m1', request), isTrue);
        expect(observe('m2', request), isFalse);
      }
      frame('turn.start', {'turnId': 'turn-1', 'eventSeq': 1});
      frame('turn.snapshot', {'turns': [], if (!legacy) 'openingTurnId': 'turn-1'});
      expect(reducer.turns.single.stableKey, request);
      void echo() => frame('session.event', {
        'eventSeq': 5, 'raw': {'type': 'user/message', 'seq': 5},
        'normalizedTurn': {
          'turnId': legacy ? 'turn-5' : 'turn-1', 'status': 'streaming',
          'userMessage': {'id': 'm1', 'text': '重复内容'},
        },
      });
      echo();
      echo();
      frame('text.delta', {'turnId': 'turn-1', 'delta': '回复'});
      frame('turn.completed', {'turnId': 'turn-1', 'eventSeq': 8});
      echo(); // A reconnect can replay the opening event after completion.
      expect(reducer.turns.single.isStreaming, isFalse);
      expect(reducer.turns.single.userMessage!.id, 'm1');
      expect(reducer.turns.single.assistantText, '回复');
      expect(reducer.turns.single.turnId, 'turn-1');
      expect(observe('m1', request), isTrue);
      frame('turn.start', {'turnId': 'turn-5', 'eventSeq': 39});
      frame('session.event', {
        'eventSeq': 42,
        'normalizedTurn': {
          'turnId': 'turn-5', 'status': 'streaming',
          'userMessage': {'id': 'm2', 'text': '重复内容'},
        },
      });
      expect(reducer.turns.map((t) => t.userMessage!.id), ['m1', 'm2']);
      reducer.replaceAll([]);
      expect(observe('m1', request), isFalse);
    });
  }

  test('a different server occurrence is not an echo even if the body and fallback sequence match', () {
    final reducer = TurnStreamReducer(const [
      NormalizedTurn(turnId: 'turn-1', stableKey: 'client-turn-original', status: 'streaming',
          userMessage: NormalizedUserMessage(id: 'u-client-turn-original', text: '继续'), steps: []),
    ]);
    expect(reducer.observePromptInboxItem(messageId: 'm1', requestId: 'client-turn-original'), isTrue);
    reducer.apply(const StreamFrame(op: 'event', channel: 'session:one', type: 'session.event', data: {
      'eventSeq': 5,
      'normalizedTurn': {
        'turnId': 'turn-5', 'status': 'streaming',
        'userMessage': {'id': 'm2', 'text': '继续'},
      },
    }));
    expect(reducer.turns.map((t) => t.userMessage?.id), ['u-client-turn-original', 'm2']);
  });

  test('a replay labelled steer by an older bridge keeps one user bubble and all reply text', () {
    final reducer = TurnStreamReducer();
    void user(String tid, String mid) => reducer.apply(StreamFrame(
      op: 'event', channel: 'session:one', type: 'session.event',
      data: {'normalizedTurn': {
        'turnId': tid, 'status': 'streaming', 'isSteer': tid.startsWith('steer-'),
        'userMessage': {'id': mid, 'text': '重复内容'},
      }},
    ));
    user('turn-1', 'm1');
    user('steer-m1', 'm1');
    expect(reducer.turns, hasLength(1));
    reducer.apply(const StreamFrame(op: 'event', channel: 'session:one', type: 'text.delta',
      data: {'turnId': 'steer-m1', 'delta': '回复'}));
    expect(reducer.turns.single.assistantText, '回复');
    user('steer-m2', 'm2');
    expect(reducer.turns.map((t) => t.userMessage?.id), ['m1', 'm2']);
    expect(reducer.turns.last.isSteer, true);
    reducer.replaceAll([]);
    user('steer-m1', 'm1');
    expect(reducer.turns.single.turnId, 'steer-m1');
  });

  test('vanilla replay keeps equal text from two distinct sends', () {
    final normalizer = VanillaDshNormalizer();
    Map<String, dynamic> user(String id, int seq) => {
      'seq': seq, 'type': 'user/message',
      'data': {
        'id': id,
        'source': {'kind': 'user'},
        'content': [{'type': 'text', 'text': '相同内容'}],
      },
    };
    final turns = normalizer.normalizeEvents('s1', [
      {'type': 'turn/start', 'seq': 1, 'data': {'turn': 1}},
      user('m1', 2), user('m1', 2), user('m2', 3),
    ]);
    expect(turns.map((t) => t['userMessage']['id']), ['m1', 'm2']);
  });

  group('TurnStreamReducer & VanillaDshNormalizer queue/steer parity', () {
    test('live mid-turn steer settles prior turn, renders steer bubble immediately, and closes cleanly', () {
      final reducer = TurnStreamReducer();

      // 1. Opening turn starts and runs a tool
      expect(
        reducer.apply(const StreamFrame(
          op: 'event',
          channel: 'session:s1',
          type: 'turn.start',
          data: {'turnId': 'turn-1', 'eventSeq': 1},
        )),
        isTrue,
      );
      expect(
        reducer.apply(const StreamFrame(
          op: 'event',
          channel: 'session:s1',
          type: 'session.event',
          data: {
            'eventSeq': 2,
            'normalizedTurn': {
              'turnId': 'turn-1',
              'status': 'streaming',
              'userMessage': {'id': 'm1', 'text': '重构全部模块'},
              'steps': [
                {'kind': 'tool', 'callId': 'c1', 'name': 'read_file', 'title': '读取文件', 'status': 'running'},
              ],
            },
          },
        )),
        isTrue,
      );

      // 2. Mid-turn steer arrives: MUST NOT be dropped or overwrite turn-1!
      expect(
        reducer.apply(const StreamFrame(
          op: 'event',
          channel: 'session:s1',
          type: 'session.event',
          data: {
            'eventSeq': 7,
            'normalizedTurn': {
              'turnId': 'steer-m2',
              'status': 'streaming',
              'isSteer': true,
              'userMessage': {'id': 'm2', 'text': '先别改测试'},
              'steps': [],
            },
          },
        )),
        isTrue,
      );

      expect(reducer.turns.length, 2);
      expect(reducer.turns[0].turnId, 'turn-1');
      expect(reducer.turns[0].status, 'completed');
      expect(reducer.turns[0].userMessage?.text, '重构全部模块');
      expect((reducer.turns[0].steps.first as ToolStep).status, 'ok');

      expect(reducer.turns[1].turnId, 'steer-m2');
      expect(reducer.turns[1].isSteer, isTrue);
      expect(reducer.turns[1].isStreaming, isTrue);
      expect(reducer.turns[1].userMessage?.text, '先别改测试');

      // 3. Step-2 parent turn/start delta (from legacy server) must keep steer-m2 alive
      expect(
        reducer.apply(const StreamFrame(
          op: 'event',
          channel: 'session:s1',
          type: 'turn.delta',
          data: {
            'turnId': 'turn-1',
            'chunk': {'type': 'turn/start', 'turn': 1, 'step': 2},
          },
        )),
        isTrue,
      );
      expect(reducer.turns.length, 2);
      expect(reducer.turns[1].turnId, 'steer-m2');
      expect(reducer.turns[1].isSteer, isTrue);

      // 4. Assistant streaming text attaches to steer-m2
      expect(
        reducer.apply(const StreamFrame(
          op: 'delta',
          channel: 'session:s1',
          type: 'turn.delta',
          data: {
            'turnId': 'steer-m2',
            'chunk': {'type': 'text-delta', 'delta': '好的，仅修改实现代码。'},
          },
        )),
        isTrue,
      );
      expect(reducer.turns[1].assistantText, '好的，仅修改实现代码。');

      // 5. Legacy parent turn.completed ('turn-1') closes active steer-m2 cleanly!
      expect(
        reducer.apply(const StreamFrame(
          op: 'event',
          channel: 'session:s1',
          type: 'turn.completed',
          data: {'turnId': 'turn-1', 'reason': 'completed', 'eventSeq': 9},
        )),
        isTrue,
      );
      expect(reducer.turns[1].status, 'completed');
      expect(reducer.turns[1].isSteer, isTrue);
    });

    test('VanillaDshNormalizer & VanillaInboxTracker parse kebab-case inbox and split mid-turn steers', () {
      final queue = VanillaInboxTracker.extractQueueFromInboxProjection({
        'next-step': [
          {'id': 'sys-1', 'source': {'kind': 'skill'}, 'content': [{'type': 'text', 'text': 'internal'}]},
          {'id': 'st-1', 'source': {'kind': 'user', 'rpcId': 'rpc-st'}, 'content': [{'type': 'text', 'text': '改方案'}]},
        ],
        'next-turn': [
          {
            'id': 'q-1',
            'source': {'kind': 'user', 'rpcId': 'rpc-q'},
            'content': [
              {'type': 'text', 'text': '下一轮任务'},
              {'type': 'image', 'attachment': {'attachmentId': 'a1'}},
            ],
          },
        ],
      });
      expect(queue, isNotNull);
      expect(queue!.length, 2);
      expect(queue[0]['id'], 'st-1');
      expect(queue[0]['mode'], 'steer');
      expect(queue[0]['rpcId'], 'rpc-st');
      expect(queue[1]['id'], 'q-1');
      expect(queue[1]['mode'], 'queue');
      expect(queue[1]['hasAttachments'], isTrue);
      expect(queue[1]['attachmentCount'], 1);

      final norm = VanillaDshNormalizer();
      final steerMsg = {
        'id': 'm-steer',
        'content': [{'type': 'text', 'text': '中途插话'}],
        'source': {'kind': 'user', 'rpcId': 'q-st'},
      };
      final turns = norm.normalizeEvents('s1', [
        {'seq': 1, 'type': 'turn/start', 'data': {'turn': 1}},
        {'seq': 2, 'type': 'user/message', 'surfaceOp': 'append', 'data': {'id': 'm1', 'content': [{'type': 'text', 'text': '开始'}], 'source': {'kind': 'user'}}},
        {'seq': 3, 'type': 'agent/inbox/spliced', 'data': {'target': 'next-step', 'start': 0, 'removedCount': 0, 'inserted': [steerMsg]}},
        {'seq': 4, 'type': 'agent/inbox/spliced', 'data': {'target': 'next-step', 'start': 0, 'removedCount': 1, 'inserted': [], 'outcome': 'claimed'}},
        {'seq': 5, 'type': 'user/message', 'surfaceOp': 'append', 'data': steerMsg},
        {'seq': 6, 'type': 'assistant/message', 'data': {'message': {'id': 'a1', 'content': [{'type': 'text', 'text': '收到插话'}]}}},
        {'seq': 7, 'type': 'turn/end', 'data': {'turn': 1, 'reason': {'kind': 'completed'}}},
      ]);
      expect(turns.length, 2);
      expect(turns[0]['turnId'], 'turn-1');
      expect(turns[0]['isSteer'], isNull);
      expect(turns[1]['turnId'], 'steer-m-steer');
      expect(turns[1]['isSteer'], isTrue);
      expect(turns[1]['status'], 'completed');
      expect(turns[1]['assistantText'], '收到插话');
    });
  });
}
