// DSH owns todo_write, approvals and durable session events. Frozen calls must not
// be parsed twice, replayed, or replaced with an empty list. Only offer an example
// when the live scoped tool actually advertises this shape.
import { ignoreCleanupError, logSuppressed } from './diagnostics.js';

const example = '{"todos":[{"content":"核对结果","status":"in_progress"}]}';
const instruction = '仅在需要 todo_write 时，把完整清单作为原生 JSON 数组，不加引号或嵌套对象，例如 ' + example + '。';

function compatible(tools, scope) {
  try {
    const root = tools?.get?.('todo_write', scope)?.parameters;
    const list = root?.properties?.todos;
    const item = list?.items;
    const status = item?.properties?.status;
    return root?.type === 'object' && Array.isArray(root.required) &&
      root.required.length === 1 && root.required[0] === 'todos' &&
      list?.type === 'array' && item?.type === 'object' &&
      Array.isArray(item.required) && item.required.length === 2 &&
      item.required.includes('status') && item.required.includes('content') &&
      item.properties.content?.type === 'string' && status?.type === 'string' &&
      Array.isArray(status.enum) && status.enum.includes('in_progress');
  } catch { return false; } // Optional guidance cannot prevent prompt assembly.
}

export function mountTodoGuidance(ctx, logger) {
  if (typeof ctx?.inject !== 'function') return () => {};
  let active = true;
  const cleanup = [];
  try {
    const off = ctx.inject(['tools', 'systemPrompt'], (context) => {
      if (!active) return;
      const tools = context?.tools;
      if (typeof tools?.get !== 'function') return;
      try {
        const sp = context.systemPrompt;
        if (typeof sp?.section === 'function') {
          const remove = sp.section({
            name: 'grassbag:todo-array',
            order: (sp.getSectionOrder?.('TOOLS') ?? 65) + 1,
            interpolate: false,
            text: ({ scope } = {}) => active && compatible(tools, scope) ? instruction : '',
          });
          if (typeof remove === 'function') cleanup.push(remove);
        }
        const remove = context.on?.('tools/post-execute', async (exec, result, next) => {
          const decision = await next();
          if (!active || exec?.name !== 'todo_write' || exec.signal?.aborted ||
              result?.isError !== true || result.error?.info?.code !== 'INVALID_ARGS' ||
              decision?.kind !== 'accept' || Object.hasOwn(decision, 'content') ||
              Object.hasOwn(decision, 'value') || !compatible(tools, exec.agent)) return decision;
          const content = result.content;
          if (!Array.isArray(content) || content.length !== 1 || content[0]?.type !== 'text' ||
              !/^Error: invalid arguments: (?:"todos" must be an array|missing required property "todos")$/.test(content[0].text)) {
            return decision;
          }
          const help = '未更新。' + instruction + '只在能保留全部原任务时更正一次；不确定时停下。不要用空数组代替失败的参数。';
          return { ...decision, content: [{ ...content[0], text: content[0].text + '\n' + help }] };
        });
        if (typeof remove === 'function') cleanup.push(remove);
      } catch (error) {
        logSuppressed(logger, 'todo-guidance', error, { level: 'debug', detail: 'optional hook unavailable' });
      }
    });
    if (typeof off === 'function') cleanup.push(off);
  } catch (error) {
    logSuppressed(logger, 'todo-guidance', error, { level: 'debug', detail: 'optional services unavailable' });
  }
  return () => {
    active = false;
    for (const dispose of cleanup.splice(0)) {
      try { dispose(); } catch (error) { ignoreCleanupError(error); }
    }
  };
}
