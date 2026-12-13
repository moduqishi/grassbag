// Scripted model for the throwaway dsh web profile. No credentials, HTTP calls
// or generated code. Report only tool presence and typed outcome flags.
import { appendFileSync } from 'node:fs';
import { LlmAdapter } from '@deepseek-ai/dsh-llm';

export const name = 'grassbag-offline-agent';
export const inject = ['llm'];

export function apply(ctx) {
  let sequence = 0;
  class Offline extends LlmAdapter {
    async listModels(provider) {
      return [{ provider, id: 'synthetic', name: 'synthetic', contextWindow: 100000 }];
    }
    async *stream({ messages, tools }) {
      const last = messages.at(-1);
      const call = last.role === 'user';
      const text = JSON.stringify(last.content);
      const advertised = tools.some(t => t.name === 'miniapp_list');
      if (!call) {
        appendFileSync(process.env.GRASSBAG_TRACE, JSON.stringify({
          advertised, unknown: text.includes('unknown tool'), live: text.includes('fixture-result'),
        }) + '\n');
      }
      const index = 0;
      const block = call
        ? { type: 'tool-call', id: 'probe-' + (++sequence), name: 'miniapp_list', arguments: '{}' }
        : { type: 'text', text: 'done' };
      yield { type: 'block-start', index, blockType: block.type };
      yield call
        ? { type: 'tool-call-delta', index, id: block.id, name: block.name, argumentsDelta: '{}' }
        : { type: 'text-delta', index, text: block.text };
      yield { type: 'block-end', index, block };
      yield { type: 'usage', usage: { inputTokens: 30, outputTokens: 8 } };
      yield { type: 'finish', reason: { kind: call ? 'tool-calls' : 'stop' } };
    }
  }
  ctx.llm.registerAdapter(['offline-only'], new Offline());
}
