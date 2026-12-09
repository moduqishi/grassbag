import test from 'node:test';
import assert from 'node:assert/strict';

import { SessionNormalizer } from '../lib/normalizer.js';

test('SessionNormalizer separates adjacent text blocks with newline and hydrates wire references', () => {
  const normalizer = new SessionNormalizer();
  const turns = normalizer.normalizeEvents('s-ref-1', [
    { type: 'turn/start', seq: 1, data: { turnId: 'turn-ref-1' } },
    {
      type: 'user/message',
      seq: 2,
      createdAt: 1700000001000,
      data: {
        message: {
          role: 'user',
          source: { kind: 'user' },
          content: [
            {
              type: 'text',
              text: '[引用文件: app/lib/ui/chat/composer_bar.dart:L10-L25]\n[引用目录: app/lib/ui/chat/]\n[引用会话: 性能优化讨论 (sess-42)]',
            },
            {
              type: 'text',
              text: '请帮我检查这段引用逻辑',
            },
          ],
        },
      },
    },
    {
      type: 'assistant/message',
      seq: 3,
      createdAt: 1700000002000,
      data: {
        message: {
          role: 'assistant',
          content: [{ type: 'text', text: '好的，我来看一下。' }],
        },
      },
    },
  ]);

  assert.equal(turns.length, 1);
  const userMsg = turns[0].userMessage;
  assert.ok(userMsg, 'expected userMessage');
  assert.equal(userMsg.text, '请帮我检查这段引用逻辑');
  assert.equal(userMsg.references.length, 3);
  assert.deepEqual(userMsg.references[0], {
    kind: 'file',
    path: 'app/lib/ui/chat/composer_bar.dart:L10-L25',
    label: 'composer_bar.dart:L10-L25',
  });
  assert.deepEqual(userMsg.references[1], {
    kind: 'folder',
    path: 'app/lib/ui/chat/',
    label: 'chat/',
  });
  assert.deepEqual(userMsg.references[2], {
    kind: 'session',
    path: 'sess-42',
    label: '性能优化讨论',
  });
});

test('SessionNormalizer preserves multi-block user prose separated by newline without gluing', () => {
  const normalizer = new SessionNormalizer();
  const turns = normalizer.normalizeEvents('s-glue-1', [
    { type: 'turn/start', seq: 1, data: { turnId: 'turn-glue-1' } },
    {
      type: 'user/message',
      seq: 2,
      data: {
        message: {
          role: 'user',
          source: { kind: 'user' },
          content: [
            { type: 'text', text: '第一段说明' },
            { type: 'text', text: '第二段问题' },
          ],
        },
      },
    },
  ]);

  assert.equal(turns.length, 1);
  assert.equal(turns[0].userMessage.text, '第一段说明\n第二段问题');
  assert.deepEqual(turns[0].userMessage.references, []);
});
