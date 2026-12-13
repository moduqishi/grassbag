import { createRequire } from 'node:module';
import { resolve } from 'node:path';
import { pathToFileURL } from 'node:url';

// Only used by opt-in contract tests. No model or storage driver is installed.
// Ask the public services what they require instead of matching version strings
// or manually constructing DSH's private ToolExecutionPipeline.
export async function offlineDsh(project, { agent = false, spill = false } = {}) {
  const fromRoot = createRequire(resolve(project, 'package.json'));
  const load = name => import(pathToFileURL(fromRoot.resolve('@deepseek-ai/' + name)).href);
  const [{ Context }, { SystemPrompt }, { ToolsService }, { SessionProjectionRegistry }] =
    await Promise.all(['cordis', 'dsh-system-prompt', 'dsh-tools', 'dsh-session-projection'].map(load));
  const ctx = new Context();
  try {
    if (SessionProjectionRegistry.inject?.includes('sessionData')) {
      if (agent) {
        // Without sessionPersistence this service keeps its log in memory.
        await ctx.plugin((await load('dsh-session-data-persisted')).default);
      } else {
        const { SessionDataService } = await load('dsh-session-data');
        await ctx.plugin(class Volatile extends SessionDataService {
          open() { throw Error('No storage'); }
          create() { throw Error('No storage'); }
        });
      }
    }
    if (agent) {
      const store = (await load('dsh-session')).SessionStore ?? (await load('dsh-session-store')).SessionStore;
      await ctx.plugin(store);
    }
    await ctx.plugin(SessionProjectionRegistry);
    await ctx.plugin(SystemPrompt);
    await ctx.plugin(ToolsService);
    const native = typeof ctx.tools.setRoot === 'function' ? 'dsh-tool-registry-native' : 'dsh-tool-executor-native';
    await ctx.plugin(await load(native));
    if (spill) await ctx.plugin(await load('dsh-spill-policy'), { maxInlineTokens: 16_384 });
    if (agent) {
      await ctx.plugin((await load('dsh-llm')).LlmRuntime);
      await ctx.plugin((await load('dsh-agent')).AgentRegistry);
      await ctx.plugin((await load('dsh-agent-loop')).AgentLoop);
    }
    await new Promise(resolve => setImmediate(resolve));
    return { ctx, load };
  } catch (err) {
    await ctx.fiber.dispose();
    throw err;
  }
}
