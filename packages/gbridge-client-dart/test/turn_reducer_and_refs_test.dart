import 'package:gbridge_client/gbridge_client.dart';
import 'package:test/test.dart';

void main() {
  group('Codex-grade reference round-trip & step metadata preservation', () {
    test('VanillaDshNormalizer separates text blocks with newline and hydrates references', () {
      final normalizer = VanillaDshNormalizer();
      final rawTurns = normalizer.normalizeEvents('s-vanilla-ref', [
        {
          'type': 'turn/start',
          'seq': 1,
          'data': {'turnId': 'turn-1'},
        },
        {
          'type': 'user/message',
          'seq': 2,
          'data': {
            'message': {
              'role': 'user',
              'source': {'kind': 'user'},
              'content': [
                {
                  'type': 'text',
                  'text':
                      '[引用文件: lib/main.dart:L5-L12]\n[引用目录: lib/ui/chat/]\n[引用会话: 架构设计 (sess-99)]',
                },
                {
                  'type': 'text',
                  'text': '请优化这里的初始化逻辑',
                },
              ],
            },
          },
        },
      ]);

      expect(rawTurns, hasLength(1));
      final turn = NormalizedTurn.fromJson(rawTurns.first);
      final u = turn.userMessage!;
      expect(u.text, '请优化这里的初始化逻辑');
      expect(u.references, hasLength(3));
      expect(u.references[0]['kind'], 'file');
      expect(u.references[0]['path'], 'lib/main.dart:L5-L12');
      expect(u.references[1]['kind'], 'folder');
      expect(u.references[1]['path'], 'lib/ui/chat/');
      expect(u.references[1]['label'], 'chat/');
      expect(u.references[2]['kind'], 'session');
      expect(u.references[2]['path'], 'sess-99');
      expect(u.references[2]['label'], '架构设计');
    });

    test('TurnStreamReducer preserves step durations/translations and user previewBytes across sync', () {
      const existingSteps = <NormalizedStep>[
        ReasoningStep(
          id: 'r-1',
          text: 'Thinking deeply about streaming smoothness.',
          collapsedPreview: 'Thinking deeply...',
          durationMs: 2400,
          translatedText: '正在深入思考流式流畅度。',
        ),
        ToolStep(
          callId: 'call-1',
          name: 'read_file',
          title: 'read_file · composer_bar.dart',
          summary: '读取文件',
          status: 'ok',
          durationMs: 180,
          hasFullOutput: true,
        ),
      ];
      const incomingSteps = <NormalizedStep>[
        ReasoningStep(
          id: 'r-1-new',
          text: 'Thinking deeply about streaming smoothness.',
          collapsedPreview: 'Thinking deeply...',
        ),
        ToolStep(
          callId: 'call-1',
          name: 'read_file',
          title: 'read_file · composer_bar.dart',
          summary: '读取文件',
          status: 'ok',
        ),
      ];

      final mergedSteps = TurnStreamReducer.preserveStepMetadata(existingSteps, incomingSteps);
      expect(mergedSteps, hasLength(2));
      final r = mergedSteps[0] as ReasoningStep;
      expect(r.id, 'r-1');
      expect(r.durationMs, 2400);
      expect(r.translatedText, '正在深入思考流式流畅度。');
      final tool = mergedSteps[1] as ToolStep;
      expect(tool.durationMs, 180);
      expect(tool.hasFullOutput, isTrue);

      const existingUser = NormalizedUserMessage(
        id: 'u-opt',
        text: '看截图',
        attachments: [
          {'name': 'shot.png', 'mimeType': 'image/png', 'previewBytes': [1, 2, 3, 4]},
        ],
        references: [
          {'kind': 'file', 'path': 'lib/app.dart'},
        ],
      );
      const incomingUser = NormalizedUserMessage(
        id: 'u-srv',
        text: '看截图',
        attachments: [
          {'name': 'shot.png', 'mimeType': 'image/png', 'id': 'att-1'},
        ],
      );
      final mergedUser = TurnStreamReducer.mergeUserMessages(existingUser, incomingUser)!;
      expect(mergedUser.attachments.first['previewBytes'], [1, 2, 3, 4]);
      expect(mergedUser.references, hasLength(1));
      expect(mergedUser.references.first['path'], 'lib/app.dart');
    });
  });
}
