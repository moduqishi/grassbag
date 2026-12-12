import { randomUUID } from 'node:crypto';
import { mkdir, writeFile } from 'node:fs/promises';
import { homedir } from 'node:os';
import { join } from 'node:path';
import { ignoreCleanupError, logSuppressed } from './diagnostics.js';
import { isPlainObject } from './http-util.js';

const MINIAPP_TOOLS_OWNERS_SYM = Symbol.for('grassbag.gbridge.miniappToolsOwners');
const activeOwners = (globalThis[MINIAPP_TOOLS_OWNERS_SYM] ??= new WeakMap());

function registryIdentityOf(tools) {
  // Cordis hands get() and inject() distinct proxies over one registry.
  // Resolve ownership by the shared layer, not by a proxy or module counter.
  return tools?.layers && typeof tools.layers === 'object' ? tools.layers : tools;
}

const MINIAPP_TOOL_DEFS = [
  {
    name: 'miniapp_list',
    description:
      'List all GrassBag Mini-Apps installed on the user\'s connected device (phone/desktop) and every enabled Mini-App AI Skill that you can invoke via miniapp_call_skill.',
    properties: {},
  },
  {
    name: 'miniapp_call_skill',
    description:
      'Invoke an AI Skill registered by a GrassBag Mini-App on the user\'s device (for example recording an expense, checking a habit, querying local app storage, or running a custom user tool). Runs headlessly against the Mini-App\'s real persisted Storage/State or opens its UI when mode is "foreground".',
    properties: {
      appId: {
        type: 'string',
        description: 'Target Mini-App ID from miniapp_list or the GrassBag Mini-App Skills section.',
      },
      skillId: {
        type: 'string',
        description: 'Target Skill ID registered by that Mini-App.',
      },
      args: {
        type: 'object',
        additionalProperties: true,
        description: 'JSON argument object matching the Skill\'s parameter schema.',
      },
    },
    required: ['appId', 'skillId'],
  },
  {
    name: 'miniapp_build',
    description:
      'Create a new GrassBag Scripting TSX Mini-App or update an existing one directly on the user\'s connected device, automatically run the 3-stage syntax + headless runtime + Skill verification test suite, and return the full test report. A successful device review is required before saving. Read testReport. Retry only repairable errors (retryable=true), at most twice; stop on cancellation, conflict or timeout. Only saved=true is a successful write.',
    properties: {
      appId: {
        type: 'string',
        description: 'Optional kebab-case app ID (omit to create a fresh ID, or pass existing appId to update in place).',
      },
      name: {
        type: 'string',
        description: 'Display name of the Mini-App.',
      },
      description: {
        type: 'string',
        description: 'Concise description of what the Mini-App does.',
      },
      icon: {
        type: 'string',
        description: 'SF Symbol / GrassBag icon name (e.g. "sparkles", "creditcard", "calendar", "chart", "bolt").',
      },
      accent: {
        type: 'string',
        description: 'Theme accent color (e.g. "teal", "indigo", "blue", "orange", "emerald", "rose").',
      },
      entryFile: {
        type: 'string',
        description: 'Entry file path (default "index.tsx").',
      },
      files: {
        type: 'object',
        additionalProperties: { type: 'string' },
        description:
          'Map of relative file paths to full UTF-8 source contents (e.g. "script.json", "index.tsx", "skills.ts", "components/Card.tsx"). Never truncate or omit lines.',
      },
      deleteFiles: {
        type: 'array',
        items: { type: 'string' },
        description: 'Optional list of file paths to delete from the project.',
      },
      skills: {
        type: 'array',
        items: { type: 'object', additionalProperties: true },
        description: 'Optional array of AI Skill declarations to register on this Mini-App.',
      },
      baseRevision: {
        type: 'integer',
        description: 'For edits, copy app.revision from miniapp_inspect to prevent stale updates.',
      },
      runTests: {
        type: 'boolean',
        description: 'Legacy hint only; all builds are checked before a save.',
      },
      openAfter: {
        type: 'boolean',
        description: 'Open Studio after approval. It will not launch unreviewed code.',
      },
    },
    required: ['files'],
  },
  {
    name: 'miniapp_test',
    description:
      'Run GrassBag\'s automated 3-stage test suite (AST/import validation, isolated headless runtime boot + render tree inspection + custom runTests(), and Skill export verification) on an installed Mini-App.',
    properties: {
      appId: {
        type: 'string',
        description: 'Mini-App ID to test.',
      },
    },
    required: ['appId'],
  },
  {
    name: 'miniapp_inspect',
    description:
      'Inspect an installed GrassBag Mini-App\'s source files, script.json manifest, and registered AI Skills so you can debug, refine, or extend it.',
    properties: {
      appId: {
        type: 'string',
        description: 'Mini-App ID to inspect.',
      },
      includeFiles: {
        type: 'boolean',
        description: 'Whether to include full source file contents (default true).',
      },
    },
    required: ['appId'],
  },
  {
    name: 'miniapp_open',
    description:
      'Open an installed GrassBag Mini-App on the user\'s device — either directly running it ("run") or opening it inside the Mobile/Desktop Studio IDE ("ide") for live editing & tuning.',
    properties: {
      appId: {
        type: 'string',
        description: 'Mini-App ID to open.',
      },
      mode: {
        type: 'string',
        enum: ['run', 'ide'],
        description: '"run" (default) launches the Mini-App directly; "ide" opens it in GrassBag Studio IDE.',
      },
    },
    required: ['appId'],
  },
];

// ToolExecutionPipeline owns the complete, lossless JSON value returned by
// execute(). Only this *projection* goes to the model and DSH post-execute
// policies. They require ContentBlock[], even for a failed device operation.
// Never reinterpret arbitrary Skill return data as provider content blocks.
function formatMiniAppToolOutput(toolName, value) {
  const block = text => [{ type: 'text', text }];
  if (!isPlainObject(value)) return block(String(value ?? 'No result'));
  const { consoleLogs, testMarkdown, markdown, testReport, report, ...details } = value;
  const readable = [testMarkdown, markdown].find(s => typeof s === 'string' && s.trim());
  // Avoid echoing device logs and duplicate reports. Keep action status,
  // revision, retryability, Skill output and source visible alongside summaries.
  if (!readable && testReport != null) details.testReport = testReport;
  if (!readable && report != null) details.report = report;
  const result = JSON.stringify(details);
  const text = (value.ok === false ? toolName + ' failed: ' : '') +
    result + (readable ? '\n\n' + readable : '');
  // Keep this a bounded projection. Canonical value still contains the full
  // object; never imply that a partial file is complete or suitable for edits.
  const limit = 32_768;
  if (text.length <= limit) return block(text);
  const end = /[\uD800-\uDBFF]/.test(text[limit - 1]) ? limit - 1 : limit;
  return block(text.slice(0, end) + '\n[Truncated preview; do not overwrite a file from incomplete source.]');
}

function buildDynamicSystemPromptSection(catalog) {
  const apps = Array.isArray(catalog?.apps) ? catalog.apps : [];
  const skills = Array.isArray(catalog?.skills) ? catalog.skills : [];
  if (apps.length === 0 && skills.length === 0) return '';

  const lines = [
    '## GrassBag Mini-Apps & Registered AI Skills (Live Connected Device)',
    'The user\'s connected GrassBag device supports native Scripting TSX Mini-Apps and AI-callable Mini-App Skills.',
    '- To create or edit a Mini-App end-to-end: call `miniapp_build` (auto-tests syntax + headless runtime + Skills), repair only if retryable=true (at most two rounds). Wait for device approval. Never retry a rejection or automatically launch generated code.',
    '- To extend your own capabilities using user Mini-Apps: invoke any enabled Skill below via `miniapp_call_skill({ appId, skillId, args })`.',
  ];

  if (skills.length > 0) {
    lines.push('\n### Enabled Mini-App Skills');
    for (const s of skills.slice(0, 24)) {
      const params = Array.isArray(s.paramList) && s.paramList.length > 0
        ? ` | params: ${s.paramList.map((p) => `${p.name}:${p.type}${p.required ? '*' : ''}`).join(', ')}`
        : '';
      lines.push(
        `- \`${s.appId}\` / \`${s.id}\` (${s.appName} · ${s.name}, mode=${s.mode || 'headless'}): ${s.description || ''}${params}`,
      );
    }
  } else if (apps.length > 0) {
    lines.push(`\nInstalled Mini-Apps (${apps.length}): ${apps.slice(0, 12).map((a) => `${a.name} (${a.id})`).join(', ')}.`);
  }

  return lines.join('\n');
}

function buildDynamicSkillFileMarkdown(catalog) {
  const skills = Array.isArray(catalog?.skills) ? catalog.skills : [];
  const apps = Array.isArray(catalog?.apps) ? catalog.apps : [];
  const lines = [
    '---',
    'name: grassbag-miniapp-skills',
    'description: 调用用户在 GrassBag 中注册的小程序扩展技能（Mini-App Skills），以及创建、自动测试并运行 GrassBag 小程序。',
    'whenToUse: 当用户希望调用已安装小程序提供的能力，或要求直接编写、测试、调试并打开 GrassBag 小程序时激活。',
    '---',
    '',
    '# GrassBag 小程序扩展技能 (`grassbag-miniapp-skills`)',
    '',
    '可用工具：`miniapp_list`、`miniapp_call_skill`、`miniapp_build`、`miniapp_test`、`miniapp_inspect`、`miniapp_open`。',
    '',
  ];
  if (skills.length === 0) {
    lines.push(`当前已连接设备共有 ${apps.length} 个小程序，暂无启用中的扩展技能。可通过 \`miniapp_build\` 为小程序添加 \`skills\` 清单与 \`skills.ts\` 处理函数。`);
  } else {
    lines.push(`## 已启用技能（${skills.length} 项）`);
    for (const s of skills.slice(0, 40)) {
      lines.push('');
      lines.push(`### \`${s.appId}\` · \`${s.id}\` — ${s.appName} / ${s.name}`);
      lines.push(`- 说明：${s.description || ''}`);
      lines.push(`- 模式：\`${s.mode || 'headless'}\``);
      if (Array.isArray(s.paramList) && s.paramList.length > 0) {
        const desc = s.paramList
          .map((p) => `\`${p.name}\` (${p.type}${p.required ? ', 必填' : ''}): ${p.description || ''}`)
          .join('；');
        lines.push(`- 参数：${desc}`);
      }
      if (Array.isArray(s.examples) && s.examples.length > 0) {
        lines.push(`- 示例：${s.examples.join(' / ')}`);
      }
    }
  }
  return `${lines.join('\n')}\n`;
}

/**
 * Mounts bidirectional GrassBag Mini-App & Skill tools (`miniapp_*`) into DSH's ToolRuntime
 * and dynamic SystemPrompt, routing tool calls over `StreamHub` (`host` channel `miniapp.rpc`)
 * to the connected GrassBag Flutter device!
 */
export function mountMiniAppTools(ctx, { hub, logger = null, dshHome = null } = {}) {
  const mountOwnerId = Symbol('gbridge.miniapp.mountOwner');
  const disposers = [];
  const ownedToolSets = new Map();
  const pendingCalls = new Map(); // callId -> { resolve, timer }
  let disposed = false;
  let registered = 0;
  let catalog = { v: 1, updatedAtMs: 0, apps: [], skills: [] };

  const recomputeRegistered = () => {
    let total = 0;
    for (const entry of ownedToolSets.values()) total += entry.count;
    registered = total;
  };

  const releaseRegistryIfOwned = (regKey, expectedOwnerId = mountOwnerId) => {
    if (!regKey) return;
    const current = activeOwners.get(regKey);
    if (current && current.ownerId === expectedOwnerId) {
      activeOwners.delete(regKey);
      for (const fn of current.disposers) {
        try { fn(); } catch (err) { ignoreCleanupError(err); }
      }
      if (typeof current.onEvicted === 'function') {
        try { current.onEvicted(); } catch (err) { ignoreCleanupError(err); }
      }
    }
  };

  const resolveDshSkillsDir = () => {
    const base = dshHome || ctx?.config?.dshHome || ctx?.dshHome || process.env.DSH_HOME || join(homedir(), '.dsh');
    return join(base, 'skills');
  };

  async function syncDynamicSkillFile(nextCatalog) {
    try {
      const dir = join(resolveDshSkillsDir(), 'grassbag-miniapp-skills');
      await mkdir(dir, { recursive: true });
      await writeFile(join(dir, 'SKILL.md'), buildDynamicSkillFileMarkdown(nextCatalog), 'utf8');
    } catch (err) {
      logSuppressed(logger, 'miniapp-tools', err, { level: 'debug', detail: 'sync dynamic miniapp SKILL.md skipped' });
    }
  }

  function hasConnectedHostClient() {
    if (!hub || !(hub.clients instanceof Map)) return false;
    for (const client of hub.clients.values()) {
      if (client?.channels instanceof Set && client.channels.has('host')) return true;
    }
    return hub.clients.size > 0;
  }

  function dispatchRpc(op, payload, { signal = null, timeoutMs = 45_000 } = {}) {
    if (disposed) {
      return Promise.resolve({ ok: false, error: 'gbridge miniapp bridge disposed' });
    }
    if (!hub || typeof hub.publish !== 'function' || !hasConnectedHostClient()) {
      // For `miniapp_list`, we can still return the last synced catalog snapshot cleanly!
      if (op === 'list') {
        return Promise.resolve({
          ok: true,
          cached: true,
          ...catalog,
        });
      }
      return Promise.resolve({
        ok: false,
        error: '当前没有在线连接的 GrassBag App 客户端，请在手机或桌面端打开 GrassBag 后重试。',
      });
    }

    const callId = `ma_${randomUUID()}`;
    return new Promise((resolve) => {
      const cleanup = () => {
        const entry = pendingCalls.get(callId);
        if (entry) {
          clearTimeout(entry.timer);
          pendingCalls.delete(callId);
        }
        signal?.removeEventListener?.('abort', onAbort);
      };
      const finish = (value) => {
        cleanup();
        resolve(value);
      };
      const onAbort = () => {
        finish({ ok: false, error: 'miniapp RPC cancelled by caller' });
      };
      const timer = setTimeout(() => {
        finish({
          ok: false,
          error: `等待 GrassBag 客户端执行 ${op} 超时（${Math.round(timeoutMs / 1000)}s），请确认 GrassBag 处于前台运行。`,
        });
      }, timeoutMs);
      timer.unref?.();

      pendingCalls.set(callId, { resolve: finish, timer });
      signal?.addEventListener?.('abort', onAbort, { once: true });

      try {
        hub.publish('host', 'miniapp.rpc', {
          callId,
          op,
          payload: isPlainObject(payload) ? payload : {},
          createdAtMs: Date.now(),
        });
      } catch (err) {
        finish({ ok: false, error: `推送 miniapp.rpc 失败: ${err?.message || err}` });
      }
    });
  }

  function resolveRpcResult(callId, response) {
    const id = String(callId || '').trim();
    if (!id) return false;
    const entry = pendingCalls.get(id);
    if (!entry) return false;
    entry.resolve(isPlainObject(response) ? response : { ok: true, result: response });
    return true;
  }

  function updateCatalog(raw) {
    if (!isPlainObject(raw)) return catalog;
    const apps = Array.isArray(raw.apps) ? raw.apps.filter(isPlainObject).slice(0, 200) : [];
    const skills = Array.isArray(raw.skills) ? raw.skills.filter(isPlainObject).slice(0, 300) : [];
    catalog = {
      v: 1,
      updatedAtMs: Date.now(),
      apps,
      skills,
    };
    void syncDynamicSkillFile(catalog);
    return catalog;
  }

  const attachToolsTo = (tools) => {
    if (disposed || !tools || typeof tools.register !== 'function') return () => {};
    const regKey = registryIdentityOf(tools);
    if (!regKey) return () => {};

    const prior = activeOwners.get(regKey);
    if (prior) {
      activeOwners.delete(regKey);
      for (const fn of prior.disposers) {
        try { fn(); } catch (err) { ignoreCleanupError(err); }
      }
      if (typeof prior.onEvicted === 'function') {
        try { prior.onEvicted(); } catch (err) { ignoreCleanupError(err); }
      }
    }

    const localDisposers = [];
    let localCount = 0;
    for (const def of MINIAPP_TOOL_DEFS) {
      const opName = def.name.replace(/^miniapp_/, '');
      try {
        const off = tools.register({
          name: def.name,
          description: def.description,
          parameters: {
            type: 'object',
            additionalProperties: true,
            properties: def.properties,
            ...(def.required ? { required: def.required } : {}),
          },
          output: {
            schema: { type: 'object', additionalProperties: true },
            render: (_args, value) => formatMiniAppToolOutput(def.name, value),
          },
          async execute(args, execCtx) {
            return dispatchRpc(opName, args ?? {}, {
              signal: execCtx?.signal ?? null,
              timeoutMs: opName === 'build' ? 60_000 : 45_000,
            });
          },
        });
        if (typeof off === 'function') localDisposers.push(off);
        localCount++;
      } catch (err) {
        logger?.warn?.(`[gbridge] miniapp tool ${def.name} skipped:`, err?.message || err);
      }
    }

    const myEntry = {
      ownerId: mountOwnerId,
      disposers: localDisposers,
      count: localCount,
      onEvicted: () => {
        if (ownedToolSets.get(regKey) === myEntry) {
          ownedToolSets.delete(regKey);
          recomputeRegistered();
        }
      },
    };
    activeOwners.set(regKey, myEntry);
    ownedToolSets.set(regKey, myEntry);
    recomputeRegistered();

    return () => {
      if (ownedToolSets.get(regKey) === myEntry) {
        releaseRegistryIfOwned(regKey, mountOwnerId);
      }
    };
  };

  if (ctx && typeof ctx.inject === 'function') {
    const offTools = ctx.inject(['tools'], (toolCtx) => {
      if (disposed) return;
      const targetTools = toolCtx?.tools ?? toolCtx?.get?.('tools');
      if (!targetTools || typeof targetTools.register !== 'function') return;
      if (typeof toolCtx.effect === 'function') {
        toolCtx.effect(() => (disposed ? () => {} : attachToolsTo(targetTools)), 'gbridge: miniapp tools');
      } else {
        disposers.push(attachToolsTo(targetTools));
      }
    });
    if (typeof offTools === 'function') disposers.push(offTools);

    try {
      const offPrompt = ctx.inject(['systemPrompt'], (spCtx) => {
        if (disposed) return;
        const sp = spCtx?.systemPrompt ?? spCtx?.get?.('systemPrompt');
        if (!sp || typeof sp.section !== 'function') return;
        const registerSection = () => {
          try {
            const order = typeof sp.getSectionOrder === 'function'
              ? (sp.getSectionOrder('TOOLS') ?? 65) + 2
              : 67;
            const offSec = sp.section({
              name: 'grassbag:miniapp-skills',
              order,
              text: () => (registered > 0 ? buildDynamicSystemPromptSection(catalog) : ''),
            });
            return typeof offSec === 'function' ? offSec : () => {};
          } catch (err) {
            logSuppressed(logger, 'miniapp-tools', err, { level: 'debug', detail: 'systemPrompt section skipped' });
            return () => {};
          }
        };
        if (typeof spCtx.effect === 'function') {
          spCtx.effect(registerSection, 'gbridge: miniapp skills guidance');
        } else {
          const offSec = registerSection();
          if (typeof offSec === 'function') disposers.push(offSec);
        }
      });
      if (typeof offPrompt === 'function') disposers.push(offPrompt);
    } catch (err) {
      logSuppressed(logger, 'miniapp-tools', err, { level: 'debug', detail: 'ctx.inject(systemPrompt) skipped' });
    }
  }

  if (registered === 0 && ctx) {
    const immediateTools = ctx.get?.('tools');
    if (immediateTools && typeof immediateTools.register === 'function') {
      disposers.push(attachToolsTo(immediateTools));
    }
  }

  return {
    get active() { return registered > 0; },
    get registered() { return registered; },
    getCatalog: () => catalog,
    updateCatalog,
    dispatchRpc,
    resolveRpcResult,
    dispose() {
      if (disposed) return;
      disposed = true;
      for (const [id, entry] of pendingCalls.entries()) {
        clearTimeout(entry.timer);
        entry.resolve({ ok: false, error: 'gbridge miniapp bridge disposed' });
        pendingCalls.delete(id);
      }
      for (const regKey of [...ownedToolSets.keys()]) {
        releaseRegistryIfOwned(regKey, mountOwnerId);
      }
      ownedToolSets.clear();
      recomputeRegistered();
      for (const fn of disposers.splice(0)) {
        try { fn(); } catch (err) { ignoreCleanupError(err); }
      }
    },
  };
}
