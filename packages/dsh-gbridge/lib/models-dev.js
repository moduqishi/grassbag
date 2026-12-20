import { randomBytes } from 'node:crypto';
import { lookup as dnsLookupAsync } from 'node:dns/promises';
import {
  closeSync,
  constants as fsConstants,
  fstatSync,
  lstatSync,
  openSync,
  readFileSync,
} from 'node:fs';
import { lstat, mkdir, open, rename, unlink } from 'node:fs/promises';
import { request as httpsRequestDefault } from 'node:https';
import { isIP } from 'node:net';
import { homedir } from 'node:os';
import { dirname, join } from 'node:path';
import { GbridgeError } from './http-util.js';
import { ignoreCleanupError, logSuppressed } from './diagnostics.js';

export const MODELS_DEV_URL = 'https://models.dev/api.json';
export const MODELS_DEV_MEMORY_TTL_MS = 12 * 60 * 60 * 1000; // 12 hours
export const MODELS_DEV_DISK_MAX_AGE_MS = 14 * 24 * 60 * 60 * 1000; // 14 days offline fallback
export const MODELS_DEV_FAILURE_BACKOFF_MS = 2 * 60 * 1000; // 2 min offline negative-cache backoff
export const MODELS_DEV_CACHE_FILENAME = '.gbridge-models-dev-cache-v1.json';
export const MODELS_DEV_MAX_RESPONSE_BYTES = 16 * 1024 * 1024; // 16 MiB
export const MODELS_DEV_MAX_REDIRECTS = 3;
const MODELS_DEV_REDIRECT_STATUSES = new Set([301, 302, 303, 307, 308]);

/**
 * Every thinking level accepted by `@deepseek-ai/dsh-llm-pi-ai` (`THINKING_LEVELS`).
 */
export const PIAI_THINKING_LEVELS = Object.freeze([
  'off',
  'minimal',
  'low',
  'medium',
  'high',
  'xhigh',
  'max',
]);
const PIAI_THINKING_LEVEL_SET = new Set(PIAI_THINKING_LEVELS);

const PRIMARY_PROVIDERS = new Set([
  'deepseek',
  'openai',
  'anthropic',
  'google',
  'xai',
  'alibaba',
  'alibaba-cn',
  'qwen',
  'zhipuai',
  'zai',
  'moonshotai',
  'moonshotai-cn',
  'kimi-for-coding',
  'minimax',
  'minimax-cn',
  'mistral',
  'bytedance',
  'cohere',
  'meta',
]);

/**
 * Curated offline fallback specs for mainstream frontier models so parameter
 * auto-completion works out of the box even in offline / air-gapped environments
 * or when `models.dev` cannot be reached within a discovery timeout budget.
 */
export const BUILTIN_FALLBACK_SPECS = Object.freeze([
  // DeepSeek
  {
    id: 'deepseek-chat',
    providerId: 'deepseek',
    providerName: 'DeepSeek',
    name: 'DeepSeek V3',
    family: 'deepseek',
    contextWindow: 131072,
    maxTokens: 8192,
    reasoning: false,
    reasoningEffortsList: [],
    supportsImage: false,
    inputModalities: ['text'],
    toolCall: true,
  },
  {
    id: 'deepseek-reasoner',
    providerId: 'deepseek',
    providerName: 'DeepSeek',
    name: 'DeepSeek R1',
    family: 'deepseek-thinking',
    contextWindow: 131072,
    maxTokens: 65536,
    reasoning: true,
    reasoningEffortsList: ['low', 'medium', 'high'],
    supportsImage: false,
    inputModalities: ['text'],
    toolCall: true,
  },
  {
    id: 'deepseek-v3',
    providerId: 'deepseek',
    providerName: 'DeepSeek',
    name: 'DeepSeek V3',
    family: 'deepseek',
    contextWindow: 131072,
    maxTokens: 16384,
    reasoning: false,
    reasoningEffortsList: [],
    supportsImage: false,
    inputModalities: ['text'],
    toolCall: true,
  },
  {
    id: 'deepseek-v3.2',
    providerId: 'deepseek',
    providerName: 'DeepSeek',
    name: 'DeepSeek V3.2',
    family: 'deepseek',
    contextWindow: 131072,
    maxTokens: 65536,
    reasoning: true,
    reasoningEffortsList: ['low', 'medium', 'high'],
    supportsImage: false,
    inputModalities: ['text'],
    toolCall: true,
  },
  {
    id: 'deepseek-r1',
    providerId: 'deepseek',
    providerName: 'DeepSeek',
    name: 'DeepSeek R1',
    family: 'deepseek-thinking',
    contextWindow: 131072,
    maxTokens: 65536,
    reasoning: true,
    reasoningEffortsList: ['low', 'medium', 'high'],
    supportsImage: false,
    inputModalities: ['text'],
    toolCall: true,
  },
  // OpenAI
  {
    id: 'gpt-5',
    providerId: 'openai',
    providerName: 'OpenAI',
    name: 'GPT-5',
    family: 'gpt-5',
    contextWindow: 400000,
    maxTokens: 128000,
    reasoning: true,
    reasoningEffortsList: ['minimal', 'low', 'medium', 'high'],
    supportsImage: true,
    inputModalities: ['text', 'image'],
    toolCall: true,
  },
  {
    id: 'gpt-5-mini',
    providerId: 'openai',
    providerName: 'OpenAI',
    name: 'GPT-5 Mini',
    family: 'gpt-5',
    contextWindow: 400000,
    maxTokens: 128000,
    reasoning: true,
    reasoningEffortsList: ['minimal', 'low', 'medium', 'high'],
    supportsImage: true,
    inputModalities: ['text', 'image'],
    toolCall: true,
  },
  {
    id: 'gpt-5-nano',
    providerId: 'openai',
    providerName: 'OpenAI',
    name: 'GPT-5 Nano',
    family: 'gpt-5',
    contextWindow: 400000,
    maxTokens: 128000,
    reasoning: true,
    reasoningEffortsList: ['minimal', 'low', 'medium', 'high'],
    supportsImage: true,
    inputModalities: ['text', 'image'],
    toolCall: true,
  },
  {
    id: 'gpt-5-codex',
    providerId: 'openai',
    providerName: 'OpenAI',
    name: 'GPT-5 Codex',
    family: 'gpt-5',
    contextWindow: 400000,
    maxTokens: 128000,
    reasoning: true,
    reasoningEffortsList: ['low', 'medium', 'high'],
    supportsImage: true,
    inputModalities: ['text', 'image'],
    toolCall: true,
  },
  {
    id: 'gpt-4.1',
    providerId: 'openai',
    providerName: 'OpenAI',
    name: 'GPT-4.1',
    family: 'gpt-4.1',
    contextWindow: 1047576,
    maxTokens: 32768,
    reasoning: false,
    reasoningEffortsList: [],
    supportsImage: true,
    inputModalities: ['text', 'image'],
    toolCall: true,
  },
  {
    id: 'gpt-4.1-mini',
    providerId: 'openai',
    providerName: 'OpenAI',
    name: 'GPT-4.1 Mini',
    family: 'gpt-4.1',
    contextWindow: 1047576,
    maxTokens: 32768,
    reasoning: false,
    reasoningEffortsList: [],
    supportsImage: true,
    inputModalities: ['text', 'image'],
    toolCall: true,
  },
  {
    id: 'gpt-4.1-nano',
    providerId: 'openai',
    providerName: 'OpenAI',
    name: 'GPT-4.1 Nano',
    family: 'gpt-4.1',
    contextWindow: 1047576,
    maxTokens: 32768,
    reasoning: false,
    reasoningEffortsList: [],
    supportsImage: true,
    inputModalities: ['text', 'image'],
    toolCall: true,
  },
  {
    id: 'gpt-4o',
    providerId: 'openai',
    providerName: 'OpenAI',
    name: 'GPT-4o',
    family: 'gpt-4o',
    contextWindow: 128000,
    maxTokens: 16384,
    reasoning: false,
    reasoningEffortsList: [],
    supportsImage: true,
    inputModalities: ['text', 'image'],
    toolCall: true,
  },
  {
    id: 'gpt-4o-mini',
    providerId: 'openai',
    providerName: 'OpenAI',
    name: 'GPT-4o Mini',
    family: 'gpt-4o',
    contextWindow: 128000,
    maxTokens: 16384,
    reasoning: false,
    reasoningEffortsList: [],
    supportsImage: true,
    inputModalities: ['text', 'image'],
    toolCall: true,
  },
  {
    id: 'o3',
    providerId: 'openai',
    providerName: 'OpenAI',
    name: 'o3',
    family: 'o3',
    contextWindow: 200000,
    maxTokens: 100000,
    reasoning: true,
    reasoningEffortsList: ['low', 'medium', 'high'],
    supportsImage: true,
    inputModalities: ['text', 'image'],
    toolCall: true,
  },
  {
    id: 'o3-mini',
    providerId: 'openai',
    providerName: 'OpenAI',
    name: 'o3 Mini',
    family: 'o3',
    contextWindow: 200000,
    maxTokens: 100000,
    reasoning: true,
    reasoningEffortsList: ['low', 'medium', 'high'],
    supportsImage: false,
    inputModalities: ['text'],
    toolCall: true,
  },
  {
    id: 'o4-mini',
    providerId: 'openai',
    providerName: 'OpenAI',
    name: 'o4 Mini',
    family: 'o4',
    contextWindow: 200000,
    maxTokens: 100000,
    reasoning: true,
    reasoningEffortsList: ['low', 'medium', 'high'],
    supportsImage: true,
    inputModalities: ['text', 'image'],
    toolCall: true,
  },
  // Anthropic
  {
    id: 'claude-opus-4-6',
    providerId: 'anthropic',
    providerName: 'Anthropic',
    name: 'Claude Opus 4.6',
    family: 'claude-4',
    contextWindow: 200000,
    maxTokens: 128000,
    reasoning: true,
    reasoningEffortsList: ['low', 'medium', 'high', 'max'],
    supportsImage: true,
    inputModalities: ['text', 'image'],
    toolCall: true,
  },
  {
    id: 'claude-sonnet-4-6',
    providerId: 'anthropic',
    providerName: 'Anthropic',
    name: 'Claude Sonnet 4.6',
    family: 'claude-4',
    contextWindow: 200000,
    maxTokens: 64000,
    reasoning: true,
    reasoningEffortsList: ['low', 'medium', 'high', 'max'],
    supportsImage: true,
    inputModalities: ['text', 'image'],
    toolCall: true,
  },
  {
    id: 'claude-opus-4-5',
    providerId: 'anthropic',
    providerName: 'Anthropic',
    name: 'Claude Opus 4.5',
    family: 'claude-4',
    contextWindow: 200000,
    maxTokens: 64000,
    reasoning: true,
    reasoningEffortsList: ['low', 'medium', 'high'],
    supportsImage: true,
    inputModalities: ['text', 'image'],
    toolCall: true,
  },
  {
    id: 'claude-sonnet-4-5',
    providerId: 'anthropic',
    providerName: 'Anthropic',
    name: 'Claude Sonnet 4.5',
    family: 'claude-4',
    contextWindow: 200000,
    maxTokens: 64000,
    reasoning: true,
    reasoningEffortsList: ['low', 'medium', 'high'],
    supportsImage: true,
    inputModalities: ['text', 'image'],
    toolCall: true,
  },
  {
    id: 'claude-haiku-4-5',
    providerId: 'anthropic',
    providerName: 'Anthropic',
    name: 'Claude Haiku 4.5',
    family: 'claude-4',
    contextWindow: 200000,
    maxTokens: 64000,
    reasoning: true,
    reasoningEffortsList: ['low', 'medium', 'high'],
    supportsImage: true,
    inputModalities: ['text', 'image'],
    toolCall: true,
  },
  {
    id: 'claude-opus-4-1',
    providerId: 'anthropic',
    providerName: 'Anthropic',
    name: 'Claude Opus 4.1',
    family: 'claude-4',
    contextWindow: 200000,
    maxTokens: 32000,
    reasoning: true,
    reasoningEffortsList: ['low', 'medium', 'high'],
    supportsImage: true,
    inputModalities: ['text', 'image'],
    toolCall: true,
  },
  {
    id: 'claude-sonnet-4-0',
    providerId: 'anthropic',
    providerName: 'Anthropic',
    name: 'Claude Sonnet 4',
    family: 'claude-4',
    contextWindow: 200000,
    maxTokens: 64000,
    reasoning: true,
    reasoningEffortsList: ['low', 'medium', 'high'],
    supportsImage: true,
    inputModalities: ['text', 'image'],
    toolCall: true,
  },
  {
    id: 'claude-3-7-sonnet-latest',
    providerId: 'anthropic',
    providerName: 'Anthropic',
    name: 'Claude 3.7 Sonnet',
    family: 'claude-3.7',
    contextWindow: 200000,
    maxTokens: 64000,
    reasoning: true,
    reasoningEffortsList: ['low', 'medium', 'high'],
    supportsImage: true,
    inputModalities: ['text', 'image'],
    toolCall: true,
  },
  {
    id: 'claude-3-5-sonnet-latest',
    providerId: 'anthropic',
    providerName: 'Anthropic',
    name: 'Claude 3.5 Sonnet',
    family: 'claude-3.5',
    contextWindow: 200000,
    maxTokens: 8192,
    reasoning: false,
    reasoningEffortsList: [],
    supportsImage: true,
    inputModalities: ['text', 'image'],
    toolCall: true,
  },
  // Google Gemini
  {
    id: 'gemini-2.5-pro',
    providerId: 'google',
    providerName: 'Google',
    name: 'Gemini 2.5 Pro',
    family: 'gemini-2.5',
    contextWindow: 1048576,
    maxTokens: 65536,
    reasoning: true,
    reasoningEffortsList: ['low', 'medium', 'high'],
    supportsImage: true,
    inputModalities: ['text', 'image'],
    toolCall: true,
  },
  {
    id: 'gemini-2.5-flash',
    providerId: 'google',
    providerName: 'Google',
    name: 'Gemini 2.5 Flash',
    family: 'gemini-2.5',
    contextWindow: 1048576,
    maxTokens: 65536,
    reasoning: true,
    reasoningEffortsList: ['low', 'medium', 'high'],
    supportsImage: true,
    inputModalities: ['text', 'image'],
    toolCall: true,
  },
  {
    id: 'gemini-2.5-flash-lite',
    providerId: 'google',
    providerName: 'Google',
    name: 'Gemini 2.5 Flash Lite',
    family: 'gemini-2.5',
    contextWindow: 1048576,
    maxTokens: 65536,
    reasoning: true,
    reasoningEffortsList: ['low', 'medium', 'high'],
    supportsImage: true,
    inputModalities: ['text', 'image'],
    toolCall: true,
  },
  {
    id: 'gemini-2.0-flash',
    providerId: 'google',
    providerName: 'Google',
    name: 'Gemini 2.0 Flash',
    family: 'gemini-2.0',
    contextWindow: 1048576,
    maxTokens: 8192,
    reasoning: false,
    reasoningEffortsList: [],
    supportsImage: true,
    inputModalities: ['text', 'image'],
    toolCall: true,
  },
  // Qwen / Alibaba
  {
    id: 'qwen3-max',
    providerId: 'alibaba',
    providerName: 'Alibaba Qwen',
    name: 'Qwen3 Max',
    family: 'qwen3',
    contextWindow: 262144,
    maxTokens: 65536,
    reasoning: true,
    reasoningEffortsList: ['low', 'medium', 'high'],
    supportsImage: false,
    inputModalities: ['text'],
    toolCall: true,
  },
  {
    id: 'qwen3-coder-plus',
    providerId: 'alibaba',
    providerName: 'Alibaba Qwen',
    name: 'Qwen3 Coder Plus',
    family: 'qwen3-coder',
    contextWindow: 1048576,
    maxTokens: 65536,
    reasoning: false,
    reasoningEffortsList: [],
    supportsImage: false,
    inputModalities: ['text'],
    toolCall: true,
  },
  {
    id: 'qwen3-235b-a22b',
    providerId: 'alibaba',
    providerName: 'Alibaba Qwen',
    name: 'Qwen3 235B A22B',
    family: 'qwen3',
    contextWindow: 131072,
    maxTokens: 32768,
    reasoning: true,
    reasoningEffortsList: ['low', 'medium', 'high'],
    supportsImage: false,
    inputModalities: ['text'],
    toolCall: true,
  },
  {
    id: 'qwen-vl-max',
    providerId: 'alibaba',
    providerName: 'Alibaba Qwen',
    name: 'Qwen VL Max',
    family: 'qwen-vl',
    contextWindow: 131072,
    maxTokens: 8192,
    reasoning: false,
    reasoningEffortsList: [],
    supportsImage: true,
    inputModalities: ['text', 'image'],
    toolCall: true,
  },
  {
    id: 'qwq-32b',
    providerId: 'alibaba',
    providerName: 'Alibaba Qwen',
    name: 'QwQ 32B',
    family: 'qwq',
    contextWindow: 131072,
    maxTokens: 32768,
    reasoning: true,
    reasoningEffortsList: ['low', 'medium', 'high'],
    supportsImage: false,
    inputModalities: ['text'],
    toolCall: true,
  },
  // Zhipu GLM
  {
    id: 'glm-4.6',
    providerId: 'zai',
    providerName: 'Z.AI (GLM)',
    name: 'GLM-4.6',
    family: 'glm-4',
    contextWindow: 200000,
    maxTokens: 128000,
    reasoning: true,
    reasoningEffortsList: ['low', 'medium', 'high'],
    supportsImage: false,
    inputModalities: ['text'],
    toolCall: true,
  },
  {
    id: 'glm-4.5',
    providerId: 'zai',
    providerName: 'Z.AI (GLM)',
    name: 'GLM-4.5',
    family: 'glm-4',
    contextWindow: 131072,
    maxTokens: 98304,
    reasoning: true,
    reasoningEffortsList: ['low', 'medium', 'high'],
    supportsImage: false,
    inputModalities: ['text'],
    toolCall: true,
  },
  {
    id: 'glm-4.5v',
    providerId: 'zai',
    providerName: 'Z.AI (GLM)',
    name: 'GLM-4.5V',
    family: 'glm-4v',
    contextWindow: 65536,
    maxTokens: 16384,
    reasoning: true,
    reasoningEffortsList: ['low', 'medium', 'high'],
    supportsImage: true,
    inputModalities: ['text', 'image'],
    toolCall: true,
  },
  // Moonshot / Kimi
  {
    id: 'kimi-k2',
    providerId: 'moonshotai',
    providerName: 'Moonshot AI',
    name: 'Kimi K2',
    family: 'kimi-k2',
    contextWindow: 262144,
    maxTokens: 65536,
    reasoning: false,
    reasoningEffortsList: [],
    supportsImage: false,
    inputModalities: ['text'],
    toolCall: true,
  },
  {
    id: 'kimi-k2-thinking',
    providerId: 'moonshotai',
    providerName: 'Moonshot AI',
    name: 'Kimi K2 Thinking',
    family: 'kimi-k2',
    contextWindow: 262144,
    maxTokens: 65536,
    reasoning: true,
    reasoningEffortsList: ['low', 'medium', 'high'],
    supportsImage: false,
    inputModalities: ['text'],
    toolCall: true,
  },
  // xAI Grok
  {
    id: 'grok-4',
    providerId: 'xai',
    providerName: 'xAI',
    name: 'Grok 4',
    family: 'grok-4',
    contextWindow: 256000,
    maxTokens: 64000,
    reasoning: true,
    reasoningEffortsList: ['low', 'medium', 'high'],
    supportsImage: true,
    inputModalities: ['text', 'image'],
    toolCall: true,
  },
  {
    id: 'grok-3',
    providerId: 'xai',
    providerName: 'xAI',
    name: 'Grok 3',
    family: 'grok-3',
    contextWindow: 131072,
    maxTokens: 32768,
    reasoning: false,
    reasoningEffortsList: [],
    supportsImage: false,
    inputModalities: ['text'],
    toolCall: true,
  },
  // MiniMax & ByteDance Doubao
  {
    id: 'minimax-m2',
    providerId: 'minimax',
    providerName: 'MiniMax',
    name: 'MiniMax M2',
    family: 'minimax',
    contextWindow: 204800,
    maxTokens: 131072,
    reasoning: true,
    reasoningEffortsList: ['low', 'medium', 'high'],
    supportsImage: false,
    inputModalities: ['text'],
    toolCall: true,
  },
  {
    id: 'doubao-seed-1-6',
    providerId: 'bytedance',
    providerName: 'ByteDance',
    name: 'Doubao Seed 1.6',
    family: 'doubao',
    contextWindow: 262144,
    maxTokens: 32768,
    reasoning: true,
    reasoningEffortsList: ['low', 'medium', 'high'],
    supportsImage: true,
    inputModalities: ['text', 'image'],
    toolCall: true,
  },
]);

function positiveInt(val) {
  if (typeof val === 'number' && Number.isFinite(val) && val > 0) {
    return Math.round(val);
  }
  if (typeof val === 'string' && val.trim()) {
    const n = Number(val.trim());
    if (Number.isFinite(n) && n > 0) return Math.round(n);
  }
  return null;
}

function finiteNonNeg(val) {
  if (typeof val === 'number' && Number.isFinite(val) && val >= 0) return val;
  if (typeof val === 'string' && val.trim()) {
    const n = Number(val.trim());
    if (Number.isFinite(n) && n >= 0) return n;
  }
  return null;
}

function primaryProviderBonus(providerId) {
  return PRIMARY_PROVIDERS.has(String(providerId || '').toLowerCase()) ? 8 : 0;
}

const PROVIDER_ID_ALIASES = Object.freeze({
  deepseek: ['deepseek'],
  'deepseek-official': ['deepseek'],
  'deepseek-account': ['deepseek'],
  openai: ['openai'],
  'openai-codex': ['openai'],
  'azure-openai-responses': ['openai', 'azure'],
  azure: ['azure', 'openai'],
  anthropic: ['anthropic'],
  google: ['google'],
  'google-vertex': ['google', 'google-vertex'],
  'google-gemini-cli': ['google'],
  'google-antigravity': ['google'],
  gemini: ['google'],
  'kimi-coding': ['kimi-for-coding', 'moonshotai', 'moonshotai-cn'],
  'kimi-for-coding': ['kimi-for-coding', 'moonshotai', 'moonshotai-cn'],
  moonshot: ['moonshotai', 'moonshotai-cn', 'kimi-for-coding'],
  moonshotai: ['moonshotai', 'moonshotai-cn', 'kimi-for-coding'],
  'moonshotai-cn': ['moonshotai-cn', 'moonshotai', 'kimi-for-coding'],
  'zai-coding-cn': ['zhipuai', 'zai', 'zhipuai-coding-plan'],
  zai: ['zai', 'zhipuai'],
  zhipu: ['zhipuai', 'zai'],
  zhipuai: ['zhipuai', 'zai'],
  bigmodel: ['zhipuai', 'zai'],
  'qwen-token-plan': ['alibaba-cn', 'alibaba', 'qwen'],
  'qwen-token-plan-cn': ['alibaba-cn', 'alibaba', 'qwen'],
  'qwen-token-plan-global': ['alibaba', 'alibaba-cn', 'qwen'],
  dashscope: ['alibaba-cn', 'alibaba', 'qwen'],
  alibaba: ['alibaba', 'alibaba-cn', 'qwen'],
  'alibaba-cn': ['alibaba-cn', 'alibaba', 'qwen'],
  qwen: ['alibaba', 'alibaba-cn', 'qwen'],
  minimax: ['minimax', 'minimax-cn'],
  'minimax-cn': ['minimax-cn', 'minimax'],
  xai: ['xai'],
  grok: ['xai'],
  bytedance: ['bytedance', 'volcengine'],
  volcengine: ['volcengine', 'bytedance'],
  ark: ['bytedance', 'volcengine'],
  openrouter: ['openrouter'],
  siliconflow: ['siliconflow-cn', 'siliconflow'],
});

const BASE_URL_HOST_HINTS = [
  [/openrouter\.ai$/i, ['openrouter']],
  [/deepseek\.com$/i, ['deepseek']],
  [/anthropic\.com$/i, ['anthropic']],
  [/(?:generativelanguage\.googleapis\.com|aiplatform\.googleapis\.com)$/i, ['google', 'google-vertex']],
  [/(?:dashscope(?:-intl)?\.aliyuncs\.com|maas\.aliyuncs\.com)$/i, ['alibaba-cn', 'alibaba']],
  [/(?:open\.bigmodel\.cn|api\.z\.ai)$/i, ['zhipuai', 'zai']],
  [/(?:moonshot\.(?:cn|ai)|kimi\.com)$/i, ['moonshotai-cn', 'moonshotai', 'kimi-for-coding']],
  [/api\.x\.ai$/i, ['xai']],
  [/siliconflow\.(?:cn|com)$/i, ['siliconflow-cn', 'siliconflow']],
  [/(?:volces\.com|volcengine\.com)$/i, ['bytedance', 'volcengine']],
  [/(?:minimaxi\.com|minimax\.(?:io|chat))$/i, ['minimax-cn', 'minimax']],
  [/(?:api\.openai\.com|chatgpt\.com|openai\.azure\.com)$/i, ['openai', 'azure']],
  [/mistral\.ai$/i, ['mistral']],
  [/groq\.com$/i, ['groq']],
  [/together\.xyz$/i, ['togetherai']],
  [/fireworks\.ai$/i, ['fireworks-ai']],
  [/cerebras\.ai$/i, ['cerebras']],
  [/api\.nvidia\.com$/i, ['nvidia']],
  [/huggingface\.co$/i, ['huggingface']],
];

/**
 * Resolve canonical `models.dev` provider ID hints from a DSH provider route ID, `baseURL`, and/or `vendor/model` ID.
 */
export function resolveProviderHints({ provider = '', baseURL = '', modelId = '' } = {}) {
  const hints = new Set();
  const addAliases = (raw) => {
    const clean = String(raw || '').trim().toLowerCase();
    if (!clean) return;
    const mapped = PROVIDER_ID_ALIASES[clean];
    if (mapped) {
      for (const item of mapped) hints.add(item);
    } else {
      hints.add(clean);
    }
  };

  addAliases(provider);

  if (typeof baseURL === 'string' && baseURL.trim()) {
    try {
      const host = new URL(baseURL.trim()).hostname.toLowerCase();
      for (const [re, list] of BASE_URL_HOST_HINTS) {
        if (re.test(host)) {
          for (const item of list) hints.add(item);
        }
      }
    } catch {
      // Ignore malformed draft URLs while typing
    }
  }

  if (typeof modelId === 'string' && modelId.includes('/')) {
    const firstSeg = modelId.split('/')[0].trim().toLowerCase();
    if (firstSeg && firstSeg !== 'accounts' && firstSeg !== 'models') {
      addAliases(firstSeg);
    }
  }

  return hints;
}

const SPECIALIZED_NON_CHAT_SUFFIX_RE = /-(?:transcribe|tts|Audio|realtime|embedding|embeddings|moderation|rerank|asr|ocr)(?:-|$)/i;

/**
 * Normalize a model token for deterministic identity matching across gateway conventions:
 * - Lowercases
 * - Strips `:free`, `:thinking`, `:exacto`, `:online`, `:beta`, `@...` tags
 * - Iteratively strips chained `-latest`, `-preview`, `-exp`, `-YYYYMMDD`, `-YYYY-MM-DD`, `-MM-DD`, `-MMDD` suffixes
 */
export function normalizeModelToken(raw, { collapseVersionDots = false } = {}) {
  let s = String(raw || '').trim().toLowerCase();
  if (!s) return '';
  const colonIdx = s.indexOf(':');
  if (colonIdx > 0) s = s.slice(0, colonIdx);
  const atIdx = s.indexOf('@');
  if (atIdx > 0) s = s.slice(0, atIdx);
  const slashIdx = s.lastIndexOf('/');
  if (slashIdx >= 0 && slashIdx < s.length - 1) {
    s = s.slice(slashIdx + 1);
  }
  // Never strip suffixes from specialized audio/embedding/moderation models so e.g.
  // `gpt-4o-realtime-preview` does NOT collapse into `gpt-4o`!
  if (!SPECIALIZED_NON_CHAT_SUFFIX_RE.test(s)) {
    let prev = '';
    while (s !== prev) {
      prev = s;
      s = s.replace(
        /-(?:\d{8}|\d{4}-\d{2}-\d{2}|(?:0[1-9]|1[0-2])-(?:0[1-9]|[12]\d|3[01])|latest|preview|exp|experimental|beta)$/g,
        '',
      );
      // Strip 4-digit `-MMDD` release date stamps after a version token (e.g. `deepseek-r1-0528`, `deepseek-v3-0324`)
      s = s.replace(/([a-z]\d+(?:\.\d+)?)-(?:0[1-9]|1[0-2])(?:0[1-9]|[12]\d|3[01])$/g, '$1');
    }
  }
  if (collapseVersionDots) {
    // Unify `claude-sonnet-4.5` <-> `claude-sonnet-4-5` and `glm_4_5` <-> `glm-4-5`
    s = s.replace(/[._]/g, '-').replace(/-+/g, '-');
  }
  return s;
}

function canonicalSecondaryStem(collapsedToken) {
  if (!collapsedToken || SPECIALIZED_NON_CHAT_SUFFIX_RE.test(collapsedToken)) return '';
  let s = collapsedToken.replace(/^meta-llama-/, 'llama-');
  s = s.replace(/-(?:instruct|it)$/g, '');
  return s !== collapsedToken ? s : '';
}

function normalizeEffortSpellings(rawEfforts, reasoning) {
  const list = [];
  const add = (val) => {
    const k = String(val || '').trim().toLowerCase();
    if (!k || k === 'none' || k === 'disabled') return;
    if (PIAI_THINKING_LEVEL_SET.has(k) && !list.includes(k)) {
      list.push(k);
    }
  };
  if (Array.isArray(rawEfforts)) {
    for (const item of rawEfforts) add(item);
  } else if (rawEfforts && typeof rawEfforts === 'object') {
    for (const key of Object.keys(rawEfforts)) add(key);
  }
  if (reasoning && list.length === 0) {
    return ['low', 'medium', 'high'];
  }
  return list.filter((k) => k !== 'off');
}

/**
 * Parse a single `models.dev` model entry into a normalized `ModelSpec`.
 */
export function parseModelsDevEntry(modelKey, raw, providerId, providerName) {
  if (!raw || typeof raw !== 'object' || Array.isArray(raw)) return null;
  const id = String(raw.id || modelKey || '').trim();
  if (!id) return null;
  const name = String(raw.name || id).trim() || id;
  const family = typeof raw.family === 'string' && raw.family.trim() ? raw.family.trim() : null;
  const limit = raw.limit && typeof raw.limit === 'object' ? raw.limit : null;
  const contextWindow = positiveInt(
    limit?.context ?? raw.contextWindow ?? raw.context_window ?? raw.context_length,
  );
  const maxTokens = positiveInt(
    limit?.output ?? raw.maxTokens ?? raw.max_output_tokens ?? raw.max_tokens,
  );
  const reasoning = Boolean(raw.reasoning);
  const reasoningOpts = raw.reasoning_options && typeof raw.reasoning_options === 'object'
    ? raw.reasoning_options
    : null;
  const reasoningEffortsList = normalizeEffortSpellings(
    reasoningOpts?.effort ?? raw.reasoningEffortsList ?? raw.reasoningEfforts,
    reasoning,
  );

  const modalities = raw.modalities && typeof raw.modalities === 'object' ? raw.modalities : null;
  const rawInputList = Array.isArray(modalities?.input)
    ? modalities.input
    : (Array.isArray(raw.inputModalities) ? raw.inputModalities : []);
  const inputLower = rawInputList.map((e) => String(e || '').toLowerCase());
  const supportsImage = Boolean(raw.supportsImage) || inputLower.includes('image');
  const inputModalities = supportsImage ? ['text', 'image'] : ['text'];
  const toolCall = raw.tool_call !== undefined
    ? Boolean(raw.tool_call)
    : (raw.toolCall !== undefined ? Boolean(raw.toolCall) : true);

  const costRaw = raw.cost && typeof raw.cost === 'object' ? raw.cost : null;
  let cost = null;
  if (costRaw) {
    const input = finiteNonNeg(costRaw.input);
    const output = finiteNonNeg(costRaw.output);
    const cacheRead = finiteNonNeg(costRaw.cache_read ?? costRaw.cacheRead);
    const cacheWrite = finiteNonNeg(costRaw.cache_write ?? costRaw.cacheWrite);
    if (input !== null || output !== null) {
      cost = {
        ...(input !== null ? { input } : {}),
        ...(output !== null ? { output } : {}),
        ...(cacheRead !== null ? { cacheRead } : {}),
        ...(cacheWrite !== null ? { cacheWrite } : {}),
      };
    }
  }

  return {
    id,
    providerId: String(providerId || 'unknown').trim(),
    providerName: String(providerName || providerId || 'Unknown').trim(),
    name,
    ...(family ? { family } : {}),
    ...(contextWindow ? { contextWindow } : {}),
    ...(maxTokens ? { maxTokens } : {}),
    reasoning,
    reasoningEffortsList,
    supportsImage,
    inputModalities,
    toolCall,
    ...(cost ? { cost } : {}),
  };
}

/**
 * Parse the full `https://models.dev/api.json` payload (or cached `{ specs: [...] }` envelope)
 * into a flat array of normalized `ModelSpec` entries.
 */
export function parseModelsDevCatalog(decoded) {
  if (!decoded || typeof decoded !== 'object') return [];
  if (Array.isArray(decoded)) {
    return decoded
      .map((item) => parseModelsDevEntry(item?.id, item, item?.providerId, item?.providerName))
      .filter(Boolean);
  }
  if (Array.isArray(decoded.specs)) {
    return decoded.specs
      .map((item) => parseModelsDevEntry(item?.id, item, item?.providerId, item?.providerName))
      .filter(Boolean);
  }
  const specs = [];
  for (const [provKey, provVal] of Object.entries(decoded)) {
    if (!provVal || typeof provVal !== 'object' || Array.isArray(provVal)) continue;
    const providerId = String(provVal.id || provKey).trim();
    const providerName = String(provVal.name || providerId).trim();
    const modelsMap = provVal.models;
    if (!modelsMap || typeof modelsMap !== 'object' || Array.isArray(modelsMap)) continue;
    for (const [modelKey, modelVal] of Object.entries(modelsMap)) {
      const spec = parseModelsDevEntry(modelKey, modelVal, providerId, providerName);
      if (spec) specs.push(spec);
    }
  }
  return specs;
}

/**
 * Build an indexed catalog with O(1) exact lookups (`id`, `provider/id`, and normalized bare token)
 * plus precomputed fuzzy tokens so interactive suggestions over 2,000+ models take <1ms.
 */
export function buildIndexedCatalog(specs, { source = 'models.dev', updatedAt = Date.now() } = {}) {
  const exactMap = new Map();
  const collapsedMap = new Map();
  const secondaryStemMap = new Map();
  const entries = [];

  const putBest = (map, key, spec) => {
    if (!key) return;
    const prev = map.get(key);
    if (!prev || primaryProviderBonus(spec.providerId) > primaryProviderBonus(prev.providerId)) {
      map.set(key, spec);
    }
  };

  // Merge builtin fallback specs underneath whenever `specs` doesn't already cover them.
  const combined = [...specs];
  const seenProviderModel = new Set(specs.map((s) => `${s.providerId.toLowerCase()}/${s.id.toLowerCase()}`));
  for (const fb of BUILTIN_FALLBACK_SPECS) {
    const key = `${fb.providerId.toLowerCase()}/${fb.id.toLowerCase()}`;
    if (!seenProviderModel.has(key)) {
      combined.push(fb);
    }
  }

  for (const spec of combined) {
    const provLower = spec.providerId.toLowerCase();
    const lowerId = spec.id.toLowerCase();
    const fullKey = `${provLower}/${lowerId}`;
    const bareNorm = normalizeModelToken(lowerId, { collapseVersionDots: false });
    const collapsedNorm = normalizeModelToken(lowerId, { collapseVersionDots: true });
    const secondaryStem = canonicalSecondaryStem(collapsedNorm);
    const lowerName = spec.name.toLowerCase();

    putBest(exactMap, fullKey, spec);
    putBest(exactMap, lowerId, spec);
    if (bareNorm && bareNorm !== lowerId) {
      putBest(exactMap, `${provLower}/${bareNorm}`, spec);
      putBest(exactMap, bareNorm, spec);
    }
    if (collapsedNorm) {
      putBest(collapsedMap, `${provLower}/${collapsedNorm}`, spec);
      putBest(collapsedMap, collapsedNorm, spec);
    }
    if (secondaryStem) {
      putBest(secondaryStemMap, secondaryStem, spec);
    }

    entries.push({
      spec,
      lowerId,
      fullKey,
      bareNorm,
      collapsedNorm,
      lowerName,
      vendorBonus: primaryProviderBonus(spec.providerId),
    });
  }

  return {
    source,
    updatedAt,
    size: combined.length,
    specs: combined,
    exactMap,
    collapsedMap,
    secondaryStemMap,
    entries,
  };
}

const FALLBACK_INDEXED_CATALOG = buildIndexedCatalog([], { source: 'builtin-fallback', updatedAt: 0 });

function scoreIndexedEntry(item, qLower, qNorm, qCollapsed, hintSet) {
  const { spec, lowerId, fullKey, bareNorm, collapsedNorm, lowerName, vendorBonus } = item;
  let base = 0;
  if (lowerId === qLower || fullKey === qLower) {
    base = 120;
  } else if (bareNorm && bareNorm === qNorm) {
    base = 112;
  } else if (collapsedNorm && qCollapsed && collapsedNorm === qCollapsed) {
    base = 108;
  } else if (lowerId.endsWith(`/${qLower}`) || (qNorm && lowerId.endsWith(`/${qNorm}`))) {
    base = 102;
  } else if (lowerName === qLower) {
    base = 96;
  } else if (qNorm.length >= 2 && (lowerId.startsWith(qLower) || (bareNorm && bareNorm.startsWith(qNorm)))) {
    base = 84;
  } else if (qCollapsed.length >= 2 && collapsedNorm.startsWith(qCollapsed)) {
    base = 80;
  } else if (qNorm.length >= 3 && (bareNorm.endsWith(qNorm) || lowerId.endsWith(qNorm))) {
    base = 76;
  } else if (qLower.length >= 2 && lowerId.includes(qLower)) {
    base = 70;
  } else if (qCollapsed.length >= 3 && collapsedNorm.includes(qCollapsed)) {
    base = 66;
  } else if (qLower.length >= 2 && lowerName.includes(qLower)) {
    base = 62;
  }
  if (base === 0) return 0;
  const provLower = spec.providerId.toLowerCase();
  const hintBonus = hintSet && hintSet.size > 0 && hintSet.has(provLower) ? 12 : 0;
  return base + vendorBonus + hintBonus;
}

/**
 * Deterministically look up the exact/canonical `models.dev` spec for a concrete model ID.
 * Never matches arbitrary prefixes (`"gp"`, `"glm-4"`) or substrings (`"gpt-4o-transcribe"`),
 * preventing false-positive parameter corruption on blur, discovery, or settings enrichment.
 */
export function lookupModelSpecFromCatalog(
  catalog,
  rawQuery,
  { providerHint = '', baseURL = '' } = {},
) {
  const idx = catalog || FALLBACK_INDEXED_CATALOG;
  const trimmed = String(rawQuery || '').trim();
  if (!trimmed) return null;

  const qLower = trimmed.toLowerCase();
  const hintSet = resolveProviderHints({ provider: providerHint, baseURL, modelId: qLower });
  const preferPrimaryOverOpenRouter = !hintSet.has('openrouter');

  // 0. Provider-qualified exact match (`anthropic/claude-sonnet-4-5`)
  for (const hint of hintSet) {
    if (hint === 'openrouter' && preferPrimaryOverOpenRouter) continue;
    const hinted = idx.exactMap.get(`${hint}/${qLower}`);
    if (hinted) return hinted;
  }

  // 1. Direct O(1) exact match (skip aggregator override if a primary vendor exists for bare token)
  const direct = idx.exactMap.get(qLower);
  if (direct && (!preferPrimaryOverOpenRouter || PRIMARY_PROVIDERS.has(direct.providerId.toLowerCase()) || !qLower.includes('/'))) {
    return direct;
  }

  // 2. Stripped bare token O(1) match (handles `vendor/model:tag`, `-YYYYMMDD`, `-latest`, `-0528`)
  const qNorm = normalizeModelToken(qLower, { collapseVersionDots: false });
  if (qNorm) {
    for (const hint of hintSet) {
      const hintedNorm = idx.exactMap.get(`${hint}/${qNorm}`);
      if (hintedNorm) return hintedNorm;
    }
    const bareHit = idx.exactMap.get(qNorm);
    if (bareHit) return bareHit;
  }
  if (direct) return direct;

  // 3. Version-dot-collapsed O(1) match (`claude-sonnet-4.5` <-> `claude-sonnet-4-5`)
  const qCollapsed = normalizeModelToken(qLower, { collapseVersionDots: true });
  if (qCollapsed) {
    for (const hint of hintSet) {
      if (hint === 'openrouter' && preferPrimaryOverOpenRouter) continue;
      const hintedCollapsed = idx.collapsedMap.get(`${hint}/${qCollapsed}`);
      if (hintedCollapsed) return hintedCollapsed;
    }
    const collapsedHit = idx.collapsedMap.get(qCollapsed);
    if (collapsedHit) return collapsedHit;

    // 4. Secondary `-instruct` / `meta-llama-` canonical stem match
    const secStem = canonicalSecondaryStem(qCollapsed);
    if (secStem) {
      const secHit = idx.collapsedMap.get(secStem) || idx.secondaryStemMap?.get(secStem);
      if (secHit) return secHit;
    }
    const secDirect = idx.secondaryStemMap?.get(qCollapsed);
    if (secDirect) return secDirect;
  }

  // 5. Slash-suffix match for deep gateway paths (`accounts/fireworks/models/deepseek-r1`)
  let bestSlash = null;
  let bestSlashBonus = -1;
  for (const item of idx.entries) {
    if (item.lowerId.endsWith(`/${qLower}`) || (qNorm && item.lowerId.endsWith(`/${qNorm}`))) {
      const bonus = item.vendorBonus + (hintSet.has(item.spec.providerId.toLowerCase()) ? 12 : 0);
      if (bonus > bestSlashBonus) {
        bestSlashBonus = bonus;
        bestSlash = item.spec;
      }
    }
  }
  return bestSlash;
}

/**
 * Search ranked autocomplete suggestions for a partial model ID or display name.
 * Deduplicates identical normalized model IDs across third-party aggregators while
 * keeping the canonical vendor entry (or `openrouter` vendor/model entry when `baseURL` is OpenRouter) on top.
 */
export function searchModelSuggestionsFromCatalog(
  catalog,
  rawQuery,
  { limit = 12, providerHint = '', baseURL = '' } = {},
) {
  const idx = catalog || FALLBACK_INDEXED_CATALOG;
  const safeLimit = Math.max(1, Math.min(50, Number(limit) || 12));
  const trimmed = String(rawQuery || '').trim();
  const hintSet = resolveProviderHints({ provider: providerHint, baseURL, modelId: trimmed });

  if (!trimmed) {
    // Return popular frontier models (preferring `hintSet` providers first if supplied)
    const curated = [...BUILTIN_FALLBACK_SPECS];
    if (hintSet.size > 0) {
      curated.sort((a, b) => {
        const aMatch = hintSet.has(a.providerId.toLowerCase()) ? 1 : 0;
        const bMatch = hintSet.has(b.providerId.toLowerCase()) ? 1 : 0;
        return bMatch - aMatch;
      });
    }
    return curated.slice(0, safeLimit).map((spec) => formatPublicSpec(spec));
  }

  const qLower = trimmed.toLowerCase();
  const qNorm = normalizeModelToken(qLower, { collapseVersionDots: false });
  const qCollapsed = normalizeModelToken(qLower, { collapseVersionDots: true });
  const isOpenRouterTarget = hintSet.has('openrouter');

  const bestByCanonical = new Map();
  for (const item of idx.entries) {
    const score = scoreIndexedEntry(item, qLower, qNorm, qCollapsed, hintSet);
    if (score <= 0) continue;
    // When searching inside an OpenRouter provider, keep `openrouter` (`vendor/model`) distinct or boosted
    const dedupKey = isOpenRouterTarget && item.spec.providerId.toLowerCase() === 'openrouter'
      ? `or:${item.lowerId}`
      : (item.collapsedNorm || item.lowerId);
    const prev = bestByCanonical.get(dedupKey);
    if (
      !prev ||
      score > prev.score ||
      (score === prev.score && item.spec.id.length < prev.spec.id.length)
    ) {
      bestByCanonical.set(dedupKey, { spec: item.spec, score });
    }
  }

  const ranked = [...bestByCanonical.values()].sort((a, b) => {
    if (b.score !== a.score) return b.score - a.score;
    return a.spec.id.length - b.spec.id.length;
  });

  return ranked.slice(0, safeLimit).map(({ spec, score }) => formatPublicSpec(spec, score));
}

/**
 * Build valid `PiAiReasoningEfforts` dict (`{ off: null, low: 'low', ... }`) for a reasoning model,
 * or `undefined` when the model does not expose selectable reasoning efforts.
 */
export function buildPiAiReasoningEfforts(spec) {
  if (!spec || !spec.reasoning) return undefined;
  const levels = Array.isArray(spec.reasoningEffortsList) && spec.reasoningEffortsList.length > 0
    ? spec.reasoningEffortsList
    : ['low', 'medium', 'high'];
  const dict = { off: null };
  let count = 0;
  for (const lvl of levels) {
    const clean = String(lvl || '').trim().toLowerCase();
    if (clean && clean !== 'off' && PIAI_THINKING_LEVEL_SET.has(clean)) {
      dict[clean] = clean;
      count += 1;
    }
  }
  return count > 0 ? dict : { off: null, low: 'low', medium: 'medium', high: 'high' };
}

export function formatPublicSpec(spec, score = undefined) {
  if (!spec) return null;
  const reasoningEfforts = buildPiAiReasoningEfforts(spec);
  return {
    id: spec.id,
    name: spec.name,
    providerId: spec.providerId,
    providerName: spec.providerName,
    ...(spec.family ? { family: spec.family } : {}),
    ...(spec.contextWindow ? { contextWindow: spec.contextWindow } : {}),
    ...(spec.maxTokens ? { maxTokens: spec.maxTokens } : {}),
    reasoning: Boolean(spec.reasoning),
    ...(reasoningEfforts ? { reasoningEfforts } : {}),
    supportsImage: Boolean(spec.supportsImage),
    inputModalities: Array.isArray(spec.inputModalities) ? [...spec.inputModalities] : ['text'],
    toolCall: spec.toolCall !== false,
    ...(spec.cost ? { cost: spec.cost } : {}),
    ...(score !== undefined ? { score } : {}),
  };
}

function pruneEmptyPlainObjects(obj) {
  if (!obj || typeof obj !== 'object' || Array.isArray(obj)) return obj;
  const out = {};
  for (const [k, v] of Object.entries(obj)) {
    if (v && typeof v === 'object' && !Array.isArray(v)) {
      const cleaned = pruneEmptyPlainObjects(v);
      if (Object.keys(cleaned).length > 0) out[k] = cleaned;
    } else if (v !== undefined) {
      out[k] = v;
    }
  }
  return out;
}

/**
 * Enrich a single model entry strictly adhering to the target DSH settings namespace schema:
 * - `llm-pi-ai` (`PiAiModelProfile` / `PiAiModelOverride`): `{ id?, name?, contextWindow?, maxTokens?, input?, reasoningEfforts?, compat? }`
 * - `llm-deepseek` (`DeepSeekCatalogModel`): `{ id, name?, contextWindow?, maxTokens?, inputModalities?, ... }`
 * - `discovery` (`LlmDiscoveredModel`): `{ id, name?, contextWindow?, maxTokens?, inputModalities? }`
 */
export function enrichModelEntryWithCatalog(
  rawEntry,
  {
    catalog,
    settingsNs = 'llm-pi-ai',
    mode = 'settings', // 'settings' | 'override' | 'discovery'
    providerHint = '',
    baseURL = '',
    explicitId = '',
    overwrite = false,
  } = {},
) {
  if (!rawEntry || typeof rawEntry !== 'object') {
    return { entry: rawEntry, changed: false, filledFields: [], matchedSpec: null };
  }
  const id = String(explicitId || rawEntry.id || '').trim();
  if (!id) {
    return { entry: { ...rawEntry }, changed: false, filledFields: [], matchedSpec: null };
  }

  const spec = lookupModelSpecFromCatalog(catalog, id, { providerHint, baseURL });
  if (!spec) {
    const copy = { ...rawEntry };
    if (mode === 'override') delete copy.id;
    return { entry: copy, changed: false, filledFields: [], matchedSpec: null };
  }

  const next = { ...rawEntry };
  if (mode === 'override') {
    delete next.id;
  } else {
    next.id = id;
  }

  // Recursively strip Schemastery-materialized empty `compat: { chatTemplateKwargs: {} }` on `llm-pi-ai`
  if (
    settingsNs === 'llm-pi-ai' &&
    mode !== 'discovery' &&
    next.compat &&
    typeof next.compat === 'object' &&
    !Array.isArray(next.compat)
  ) {
    const prunedCompat = pruneEmptyPlainObjects(next.compat);
    if (Object.keys(prunedCompat).length === 0) {
      delete next.compat;
    } else {
      next.compat = prunedCompat;
    }
  }

  const filledFields = [];
  const isDeepSeekNs = settingsNs === 'llm-deepseek' || settingsNs === 'llm-deepseek-account';
  const modalityKey = (mode === 'discovery' || isDeepSeekNs) ? 'inputModalities' : 'input';

  // 1. Display name (`name`)
  const curName = typeof next.name === 'string' ? next.name.trim() : '';
  if (spec.name && ((!curName || curName === id) || overwrite)) {
    if (curName !== spec.name) {
      next.name = spec.name;
      filledFields.push('name');
    }
  }

  // 2. Context window (`contextWindow`)
  const curCtx = positiveInt(next.contextWindow);
  if (spec.contextWindow && (!curCtx || overwrite)) {
    if (curCtx !== spec.contextWindow) {
      next.contextWindow = spec.contextWindow;
      filledFields.push('contextWindow');
    }
  }

  // 3. Max output tokens (`maxTokens`)
  const curMax = positiveInt(next.maxTokens);
  if (spec.maxTokens && (!curMax || overwrite)) {
    if (curMax !== spec.maxTokens) {
      next.maxTokens = spec.maxTokens;
      filledFields.push('maxTokens');
    }
  }

  // 4. Input modalities (`input` for `llm-pi-ai`, `inputModalities` for `llm-deepseek` / `discovery`)
  const rawModalities = Array.isArray(next[modalityKey]) ? next[modalityKey].filter(Boolean) : [];
  const desiredModalities = spec.supportsImage ? ['text', 'image'] : ['text'];
  const missingModalities = rawModalities.length === 0;
  // Also upgrade bare `['text']` -> `['text', 'image']` on discovery or when `overwrite` is true
  const upgradeDiscoveryVision =
    mode === 'discovery' &&
    spec.supportsImage &&
    rawModalities.length === 1 &&
    rawModalities[0] === 'text';
  if (missingModalities || upgradeDiscoveryVision || overwrite) {
    const same =
      rawModalities.length === desiredModalities.length &&
      rawModalities.every((m, idx) => m === desiredModalities[idx]);
    if (!same) {
      next[modalityKey] = [...desiredModalities];
      filledFields.push(modalityKey);
    }
  }

  // CRITICAL: `dsh-llm-deepseek` throws fatally if a text-only catalog model retains `imagePixelBudget` or `imageMaxBytes`!
  if (isDeepSeekNs && Array.isArray(next.inputModalities) && !next.inputModalities.includes('image')) {
    if ('imagePixelBudget' in next) {
      delete next.imagePixelBudget;
      if (!filledFields.includes('imagePixelBudget')) filledFields.push('imagePixelBudget');
    }
    if ('imageMaxBytes' in next) {
      delete next.imageMaxBytes;
      if (!filledFields.includes('imageMaxBytes')) filledFields.push('imageMaxBytes');
    }
  }

  // 5. Selectable reasoning efforts (`reasoningEfforts`) — ONLY valid on `llm-pi-ai` settings/override entries!
  if ((mode === 'settings' || mode === 'override') && settingsNs === 'llm-pi-ai') {
    if ('reasoning' in next) {
      delete next.reasoning;
      if (!filledFields.includes('reasoning')) filledFields.push('reasoning');
    }
    const desiredEfforts = buildPiAiReasoningEfforts(spec);
    const curEfforts = next.reasoningEfforts;
    const hasExplicitEfforts =
      curEfforts === false ||
      (curEfforts && typeof curEfforts === 'object' && !Array.isArray(curEfforts) && Object.keys(curEfforts).length > 0);
    // Clean up empty `{}` materialized by Schemastery if nobody configured reasoningEfforts
    if (curEfforts && typeof curEfforts === 'object' && !Array.isArray(curEfforts) && Object.keys(curEfforts).length === 0) {
      delete next.reasoningEfforts;
    }
    if (desiredEfforts && (!hasExplicitEfforts || overwrite)) {
      if (JSON.stringify(next.reasoningEfforts) !== JSON.stringify(desiredEfforts)) {
        next.reasoningEfforts = desiredEfforts;
        filledFields.push('reasoningEfforts');
      }
    } else if (!desiredEfforts && overwrite && next.reasoningEfforts && typeof next.reasoningEfforts === 'object') {
      delete next.reasoningEfforts;
      filledFields.push('reasoningEfforts');
    }
  }

  return {
    entry: next,
    changed: filledFields.length > 0,
    filledFields,
    matchedSpec: formatPublicSpec(spec),
  };
}

// ---------------- Process-wide Lazy Catalog Manager ----------------

let cacheTmpCounter = 0;
const catalogState = {
  indexed: null,
  loadedAt: 0,
  lastFailureAt: 0,
  inflight: null,
  inflightController: null,
  customFetcher: null,
  requestSeq: 0,
};

function getResponseHeader(res, name) {
  const headers = res?.headers;
  if (!headers) return null;
  if (typeof headers.get === 'function') {
    return headers.get(name);
  }
  if (typeof headers === 'object') {
    const target = name.toLowerCase();
    for (const [k, v] of Object.entries(headers)) {
      if (k.toLowerCase() === target) {
        return Array.isArray(v) ? v.join(', ') : (v == null ? null : String(v));
      }
    }
  }
  return null;
}

export function isBlockedIpv4Octets(a, b, c, d) {
  if (
    !Number.isInteger(a) || !Number.isInteger(b) || !Number.isInteger(c) || !Number.isInteger(d) ||
    a < 0 || a > 255 || b < 0 || b > 255 || c < 0 || c > 255 || d < 0 || d > 255
  ) {
    return false;
  }
  if (a === 0) return true; // 0.0.0.0/8 (unspecified)
  if (a === 10) return true; // 10.0.0.0/8 (private)
  if (a === 100 && b >= 64 && b <= 127) return true; // 100.64.0.0/10 (CGNAT)
  if (a === 127) return true; // 127.0.0.0/8 (loopback)
  if (a === 169 && b === 254) return true; // 169.254.0.0/16 (link-local / cloud metadata)
  if (a === 172 && b >= 16 && b <= 31) return true; // 172.16.0.0/12 (private)
  if (a === 192 && b === 0 && c === 0) return true; // 192.0.0.0/24 (IETF protocol assignments)
  if (a === 192 && b === 0 && c === 2) return true; // 192.0.2.0/24 (TEST-NET-1)
  if (a === 192 && b === 168) return true; // 192.168.0.0/16 (private)
  if (a === 198 && (b === 18 || b === 19)) return true; // 198.18.0.0/15 (benchmarking)
  if (a === 198 && b === 51 && c === 100) return true; // 198.51.100.0/24 (TEST-NET-2)
  if (a === 203 && b === 0 && c === 113) return true; // 203.0.113.0/24 (TEST-NET-3)
  if (a >= 224) return true; // multicast / reserved / broadcast
  return false;
}

function parseIpv6Hextets(rawAddr) {
  let addr = rawAddr.toLowerCase();
  if (addr.includes('.')) {
    const lastColon = addr.lastIndexOf(':');
    if (lastColon === -1) return null;
    const v4Part = addr.slice(lastColon + 1);
    const m = /^(\d{1,3})\.(\d{1,3})\.(\d{1,3})\.(\d{1,3})$/.exec(v4Part);
    if (!m) return null;
    const octets = m.slice(1).map(Number);
    if (octets.some((n) => n < 0 || n > 255)) return null;
    const hi = ((octets[0] << 8) | octets[1]).toString(16);
    const lo = ((octets[2] << 8) | octets[3]).toString(16);
    addr = `${addr.slice(0, lastColon + 1)}${hi}:${lo}`;
  }
  const doubleColonParts = addr.split('::');
  if (doubleColonParts.length > 2) return null;
  let groups;
  if (doubleColonParts.length === 2) {
    const left = doubleColonParts[0] ? doubleColonParts[0].split(':') : [];
    const right = doubleColonParts[1] ? doubleColonParts[1].split(':') : [];
    const missing = 8 - (left.length + right.length);
    if (missing < 1) return null;
    groups = [...left, ...Array(missing).fill('0'), ...right];
  } else {
    groups = addr.split(':');
    if (groups.length !== 8) return null;
  }
  const hextets = [];
  for (const g of groups) {
    if (!/^[0-9a-f]{1,4}$/.test(g)) return null;
    hextets.push(parseInt(g, 16));
  }
  return hextets;
}

export function isBlockedModelsDevHost(hostname) {
  const normalized = String(hostname || '').trim().toLowerCase().replace(/\.+$/, '');
  if (!normalized) return true;
  if (
    normalized === 'localhost' ||
    normalized.endsWith('.localhost') ||
    normalized === 'local' ||
    normalized.endsWith('.local') ||
    normalized === 'internal' ||
    normalized.endsWith('.internal') ||
    normalized === 'metadata.google.internal' ||
    normalized === 'home.arpa' ||
    normalized.endsWith('.home.arpa')
  ) {
    return true;
  }

  const v4Match = /^(\d{1,3})\.(\d{1,3})\.(\d{1,3})\.(\d{1,3})$/.exec(normalized);
  if (v4Match) {
    const octets = [
      Number(v4Match[1]),
      Number(v4Match[2]),
      Number(v4Match[3]),
      Number(v4Match[4]),
    ];
    if (octets.some((n) => n < 0 || n > 255)) return true; // Malformed IPv4 literal -> fail closed
    return isBlockedIpv4Octets(octets[0], octets[1], octets[2], octets[3]);
  }

  const unbracketed = normalized.startsWith('[') && normalized.endsWith(']')
    ? normalized.slice(1, -1)
    : normalized;
  if (unbracketed.includes(':')) {
    const zoneStripped = unbracketed.split('%')[0];
    const hextets = parseIpv6Hextets(zoneStripped);
    if (!hextets) return true; // Malformed IPv6 literal -> fail closed
    const [g0, g1, g2, g3, g4, g5, g6, g7] = hextets;
    const allZeroPrefix6 = g0 === 0 && g1 === 0 && g2 === 0 && g3 === 0 && g4 === 0 && g5 === 0;
    if (allZeroPrefix6 && g6 === 0 && (g7 === 0 || g7 === 1)) return true; // :: or ::1
    if ((g0 & 0xffc0) === 0xfe80) return true; // fe80::/10 (link-local)
    if ((g0 & 0xfe00) === 0xfc00) return true; // fc00::/7 (ULA / private)
    if ((g0 & 0xff00) === 0xff00) return true; // ff00::/8 (multicast)
    if (g0 === 0x0064 && g1 === 0xff9b && g2 === 0 && g3 === 0 && g4 === 0 && g5 === 0) return true; // 64:ff9b::/96 (NAT64 well-known)
    if (g0 === 0x0064 && g1 === 0xff9b && g2 === 0x0001) return true; // 64:ff9b:1::/48 (NAT64 local-use)
    if (g0 === 0x2002) return true; // 2002::/16 (6to4)
    if (g0 === 0x2001 && g1 === 0x0000) return true; // 2001:0::/32 (Teredo)
    if (g0 === 0x2001 && g1 === 0x0db8) return true; // 2001:db8::/32 (documentation)
    if (g0 === 0x0100 && g1 === 0 && g2 === 0 && g3 === 0) return true; // 100::/64 (discard-only)
    // IPv4-mapped IPv6 (::ffff:0:0/96) or IPv4-compatible IPv6 (::/96)
    const isIpv4Mapped = g0 === 0 && g1 === 0 && g2 === 0 && g3 === 0 && g4 === 0 && g5 === 0xffff;
    if (isIpv4Mapped || allZeroPrefix6) {
      const a = (g6 >> 8) & 0xff;
      const b = g6 & 0xff;
      const c = (g7 >> 8) & 0xff;
      const d = g7 & 0xff;
      if (isBlockedIpv4Octets(a, b, c, d)) return true;
    }
  }
  return false;
}

/**
 * Validate a 3xx `Location` header for outbound `models.dev` catalog fetches:
 * requires `https:`, no userinfo, default port (empty or 443), and blocks
 * loopback / private / link-local / cloud metadata IPs and `.localhost`/`.local` hosts.
 */
export function validateModelsDevRedirectUrl(rawLocation, baseUrl = MODELS_DEV_URL) {
  const raw = String(rawLocation ?? '').trim();
  if (!raw) {
    return { ok: false, reason: 'missing redirect Location header' };
  }
  let parsed;
  try {
    parsed = new URL(raw, baseUrl);
  } catch {
    return { ok: false, reason: 'malformed redirect URL' };
  }
  if (parsed.protocol !== 'https:') {
    return { ok: false, reason: `non-HTTPS redirect protocol (${parsed.protocol})` };
  }
  if (parsed.username !== '' || parsed.password !== '') {
    return { ok: false, reason: 'redirect URL must not contain credentials' };
  }
  if (parsed.port !== '' && parsed.port !== '443') {
    return { ok: false, reason: `non-default port in redirect URL (${parsed.port})` };
  }
  const host = parsed.hostname.toLowerCase();
  if (isBlockedModelsDevHost(host)) {
    return { ok: false, reason: `blocked loopback/private/link-local redirect host (${host})` };
  }
  return { ok: true, url: parsed.href };
}

function makeAbortError(signal) {
  if (signal?.reason instanceof Error) return signal.reason;
  const err = new Error('The operation was aborted');
  err.name = 'AbortError';
  return err;
}

/**
 * Resolve all DNS records for `hostname` via `dns.lookup(host, { all: true })` and
 * validate every returned IP against `isBlockedModelsDevHost()`.
 * Prevents domain-based SSRF and DNS rebinding when paired with pinned `https.request`.
 */
export async function resolveAndValidateModelsDevHost(
  hostname,
  { dnsLookup = dnsLookupAsync } = {},
) {
  const raw = String(hostname || '').trim().toLowerCase().replace(/\.+$/, '');
  const unbracketed = raw.startsWith('[') && raw.endsWith(']') ? raw.slice(1, -1) : raw;
  if (!unbracketed || isBlockedModelsDevHost(unbracketed)) {
    throw new Error(`models.dev blocked host (${unbracketed || 'empty'})`);
  }
  const records = await dnsLookup(unbracketed, { all: true });
  if (!Array.isArray(records) || records.length === 0) {
    throw new Error(`models.dev DNS lookup returned no addresses for ${unbracketed}`);
  }
  const validated = [];
  for (const record of records) {
    const addr = String(record?.address || '').trim();
    const ipVersion = isIP(addr);
    if (!addr || ipVersion === 0 || isBlockedModelsDevHost(addr)) {
      throw new Error(`models.dev blocked resolved IP address (${addr || 'empty'}) for ${unbracketed}`);
    }
    const family = record?.family === 6 || ipVersion === 6 ? 6 : 4;
    validated.push({ address: addr, family });
  }
  return {
    hostname: unbracketed,
    pinned: validated[0],
    addresses: validated,
  };
}

function incomingMessageToWebStream(res, req) {
  let closed = false;
  return new ReadableStream({
    start(controller) {
      res.on('data', (chunk) => {
        if (closed) return;
        const buf = chunk instanceof Uint8Array ? chunk : Buffer.from(chunk);
        controller.enqueue(buf);
        if (controller.desiredSize !== null && controller.desiredSize <= 0) {
          res.pause?.();
        }
      });
      res.on('end', () => {
        if (closed) return;
        closed = true;
        controller.close();
      });
      res.on('error', (err) => {
        if (closed) return;
        closed = true;
        controller.error(err);
      });
      res.on('aborted', () => {
        if (closed) return;
        closed = true;
        controller.error(new Error('models.dev response aborted'));
      });
    },
    pull() {
      if (!closed) {
        res.resume?.();
      }
    },
    cancel() {
      closed = true;
      try { res.destroy?.(); } catch (err) { ignoreCleanupError(err); }
      try { req?.destroy?.(); } catch (err) { ignoreCleanupError(err); }
    },
  });
}

/**
 * Create a Fetch-compatible outbound HTTPS fetcher that resolves DNS via
 * `dns.lookup(host, { all: true })`, validates every returned IP, and pins
 * `https.request` to the validated IP while preserving TLS `servername` SNI
 * and the HTTP `Host` header.
 */
export function createPinnedModelsDevFetcher({
  dnsLookup = dnsLookupAsync,
  httpsRequest = httpsRequestDefault,
} = {}) {
  return async function pinnedModelsDevFetcher(rawUrl, opts = {}) {
    const check = validateModelsDevRedirectUrl(rawUrl, MODELS_DEV_URL);
    if (!check.ok) {
      throw new Error(`models.dev blocked request URL: ${check.reason}`);
    }
    const signal = opts?.signal;
    if (signal?.aborted) {
      throw makeAbortError(signal);
    }

    const parsed = new URL(check.url);
    const resolved = await resolveAndValidateModelsDevHost(parsed.hostname, { dnsLookup });
    if (signal?.aborted) {
      throw makeAbortError(signal);
    }

    const isIpHost = isIP(resolved.hostname) !== 0;
    const reqHeaders = { ...(opts?.headers || {}), host: parsed.host };
    const reqOptions = {
      protocol: 'https:',
      hostname: resolved.pinned.address,
      port: parsed.port ? Number(parsed.port) : 443,
      family: resolved.pinned.family,
      path: `${parsed.pathname}${parsed.search}`,
      method: opts?.method || 'GET',
      headers: reqHeaders,
      ...(isIpHost ? {} : { servername: resolved.hostname }),
      lookup: (_lookupHost, lookupOpts, cb) => {
        const callback = typeof lookupOpts === 'function' ? lookupOpts : cb;
        if (typeof lookupOpts === 'object' && lookupOpts?.all) {
          callback(null, [{ address: resolved.pinned.address, family: resolved.pinned.family }]);
        } else {
          callback(null, resolved.pinned.address, resolved.pinned.family);
        }
      },
    };

    return await new Promise((resolve, reject) => {
      let settled = false;
      let req = null;

      const onAbort = () => {
        const abortErr = makeAbortError(signal);
        try { req?.destroy?.(abortErr); } catch (err) { ignoreCleanupError(err); }
        if (!settled) {
          settled = true;
          reject(abortErr);
        }
      };

      const cleanupAbort = () => {
        if (signal && typeof signal.removeEventListener === 'function') {
          signal.removeEventListener('abort', onAbort);
        }
      };

      if (signal && typeof signal.addEventListener === 'function') {
        if (signal.aborted) {
          onAbort();
          return;
        }
        signal.addEventListener('abort', onAbort, { once: true });
      }

      try {
        req = httpsRequest(reqOptions);
      } catch (err) {
        cleanupAbort();
        settled = true;
        reject(err);
        return;
      }

      req.on('response', (res) => {
        if (settled) {
          try { res.destroy?.(); } catch (err) { ignoreCleanupError(err); }
          return;
        }
        settled = true;
        res.once('close', cleanupAbort);
        res.once('end', cleanupAbort);
        res.once('error', cleanupAbort);
        const status = Number(res.statusCode || 0);
        const responseHeaders = new Headers();
        if (res.headers && typeof res.headers === 'object') {
          for (const [k, v] of Object.entries(res.headers)) {
            if (v === undefined) continue;
            if (Array.isArray(v)) {
              for (const item of v) responseHeaders.append(k, String(item));
            } else {
              responseHeaders.set(k, String(v));
            }
          }
        }
        resolve({
          ok: status >= 200 && status < 300,
          status,
          headers: responseHeaders,
          body: incomingMessageToWebStream(res, req),
        });
      });

      req.on('error', (err) => {
        cleanupAbort();
        if (!settled) {
          settled = true;
          reject(err);
        }
      });

      req.end();
    });
  };
}

/**
 * Read a JSON fetch response with Content-Type validation and a streaming byte-size ceiling.
 * Preserves backward compatibility for mock fetchers that omit `headers` or only provide `res.json()`.
 */
export async function readBoundedJsonResponse(res, { maxBytes = MODELS_DEV_MAX_RESPONSE_BYTES } = {}) {
  const rawContentType = getResponseHeader(res, 'content-type');
  if (typeof rawContentType === 'string' && rawContentType.trim()) {
    const mediaType = rawContentType.split(';', 1)[0].trim().toLowerCase();
    const isJson = mediaType === 'application/json' || (mediaType.includes('/') && mediaType.endsWith('+json'));
    if (!isJson) {
      try { await res.body?.cancel?.(); } catch (err) { ignoreCleanupError(err); }
      throw new Error(`models.dev unexpected Content-Type: ${mediaType || rawContentType.trim()}`);
    }
  }

  const rawContentLength = getResponseHeader(res, 'content-length');
  if (typeof rawContentLength === 'string' && rawContentLength.trim()) {
    const declaredBytes = Number(rawContentLength.trim());
    if (Number.isFinite(declaredBytes) && declaredBytes > maxBytes) {
      try { await res.body?.cancel?.(); } catch (err) { ignoreCleanupError(err); }
      throw new Error(`models.dev response exceeds maximum size of ${maxBytes} bytes`);
    }
  }

  if (res.body && typeof res.body.getReader === 'function') {
    const reader = res.body.getReader();
    const chunks = [];
    let totalBytes = 0;
    try {
      while (true) {
        const { done, value } = await reader.read();
        if (done) break;
        if (value == null) continue;
        const chunk = value instanceof Uint8Array
          ? value
          : (typeof value === 'string' ? Buffer.from(value, 'utf8') : new Uint8Array(value));
        totalBytes += chunk.byteLength;
        if (totalBytes > maxBytes) {
          try { await reader.cancel(); } catch (err) { ignoreCleanupError(err); }
          throw new Error(`models.dev response exceeds maximum size of ${maxBytes} bytes`);
        }
        chunks.push(chunk);
      }
    } finally {
      try { reader.releaseLock?.(); } catch (err) { ignoreCleanupError(err); }
    }
    const text = Buffer.concat(chunks, totalBytes).toString('utf8');
    return JSON.parse(text);
  }

  if (typeof res.json === 'function') {
    return await res.json();
  }
  throw new Error('models.dev response has no readable body or json() method');
}

function resolveCacheFilePath(dshHome) {
  const home = dshHome || process.env.DSH_HOME || join(homedir(), '.dsh');
  return join(home, MODELS_DEV_CACHE_FILENAME);
}

export function tryLoadDiskCache(cacheFile, { allowStale = false } = {}) {
  let fd = null;
  try {
    const st = lstatSync(cacheFile);
    if (st.isSymbolicLink() || !st.isFile()) return null;
    if (!Number.isFinite(st.size) || st.size <= 0 || st.size > MODELS_DEV_MAX_RESPONSE_BYTES) {
      return null;
    }
    const openFlags = fsConstants.O_RDONLY | (fsConstants.O_NOFOLLOW || 0);
    fd = openSync(cacheFile, openFlags);
    const fst = fstatSync(fd);
    if (!fst.isFile() || !Number.isFinite(fst.size) || fst.size <= 0 || fst.size > MODELS_DEV_MAX_RESPONSE_BYTES) {
      return null;
    }
    const raw = readFileSync(fd, 'utf8');
    if (Buffer.byteLength(raw, 'utf8') > MODELS_DEV_MAX_RESPONSE_BYTES) {
      return null;
    }
    const parsed = JSON.parse(raw);
    const savedAt = Number(parsed?.savedAt || 0);
    if (!allowStale && (!savedAt || Date.now() - savedAt > MODELS_DEV_DISK_MAX_AGE_MS)) {
      return null;
    }
    const specs = parseModelsDevCatalog(parsed?.specs ?? parsed?.data ?? parsed);
    if (specs.length === 0) return null;
    return buildIndexedCatalog(specs, { source: 'disk-cache', updatedAt: savedAt || Date.now() });
  } catch {
    return null;
  } finally {
    if (fd !== null) {
      try { closeSync(fd); } catch (err) { ignoreCleanupError(err); }
    }
  }
}

export async function persistDiskCacheAsync(cacheFile, specs) {
  const tmpFile = `${cacheFile}.tmp.${process.pid}.${Date.now()}.${++cacheTmpCounter}.${randomBytes(6).toString('hex')}`;
  let fh = null;
  try {
    await mkdir(dirname(cacheFile), { recursive: true, mode: 0o700 });
    const openFlags =
      fsConstants.O_WRONLY |
      fsConstants.O_CREAT |
      fsConstants.O_EXCL |
      (fsConstants.O_NOFOLLOW || 0);
    fh = await open(tmpFile, openFlags, 0o600);
    await fh.writeFile(JSON.stringify({ v: 1, savedAt: Date.now(), specs }), 'utf8');
    await fh.close();
    fh = null;

    let targetStat = null;
    try {
      targetStat = await lstat(cacheFile);
    } catch (err) {
      if (err?.code !== 'ENOENT') throw err;
    }
    if (targetStat && (targetStat.isSymbolicLink() || !targetStat.isFile())) {
      throw new Error('refusing to overwrite symlink or non-regular cache file');
    }
    await rename(tmpFile, cacheFile);
  } catch {
    if (fh) {
      try { await fh.close(); } catch (err) { ignoreCleanupError(err); }
    }
    try { await unlink(tmpFile); } catch (err) { ignoreCleanupError(err); }
  }
}

/**
 * Seed or reset the in-memory `models.dev` catalog for deterministic tests.
 */
export function seedModelsDevCatalogForTest(rawPayloadOrSpecs, { fetcher = undefined } = {}) {
  if (fetcher !== undefined) {
    catalogState.customFetcher = fetcher;
  }
  if (rawPayloadOrSpecs === null) {
    catalogState.requestSeq += 1;
    catalogState.indexed = null;
    catalogState.loadedAt = 0;
    catalogState.lastFailureAt = 0;
    try { catalogState.inflightController?.abort?.(); } catch (err) { ignoreCleanupError(err); }
    catalogState.inflightController = null;
    catalogState.inflight = null;
    return null;
  }
  const specs = parseModelsDevCatalog(rawPayloadOrSpecs);
  const indexed = buildIndexedCatalog(specs, { source: 'test-seed', updatedAt: Date.now() });
  catalogState.requestSeq += 1;
  try { catalogState.inflightController?.abort?.(); } catch (err) { ignoreCleanupError(err); }
  catalogState.inflightController = null;
  catalogState.indexed = indexed;
  catalogState.loadedAt = Date.now();
  catalogState.lastFailureAt = 0;
  catalogState.inflight = null;
  return indexed;
}

export function resetModelsDevCatalogForTest() {
  catalogState.requestSeq += 1;
  catalogState.indexed = null;
  catalogState.loadedAt = 0;
  catalogState.lastFailureAt = 0;
  try { catalogState.inflightController?.abort?.(); } catch (err) { ignoreCleanupError(err); }
  catalogState.inflightController = null;
  catalogState.inflight = null;
  catalogState.customFetcher = null;
}

/**
 * Ensure the `models.dev` catalog is loaded, using:
 * 1) Fresh 12-hour in-memory index (`<0.1ms`)
 * 2) Fresh disk cache `<DSH_HOME>/.gbridge-models-dev-cache-v1.json` (while refreshing in background if >12h)
 * 3) Live `https://models.dev/api.json` fetch bounded by `maxWaitMs` (with 2-min offline failure backoff!)
 * 4) Stale disk cache or built-in curated fallback catalog (never throws, never blocks DSH!)
 */
export async function ensureModelsDevCatalog({
  forceRefresh = false,
  maxWaitMs = 4500,
  dshHome = undefined,
  fetcher = undefined,
  logger = undefined,
  dnsLookup = undefined,
  httpsRequest = undefined,
} = {}) {
  const now = Date.now();
  if (
    !forceRefresh &&
    catalogState.indexed &&
    now - catalogState.loadedAt < MODELS_DEV_MEMORY_TTL_MS
  ) {
    return catalogState.indexed;
  }

  const cacheFile = resolveCacheFilePath(dshHome);
  if (!forceRefresh && !catalogState.indexed) {
    const diskHit = tryLoadDiskCache(cacheFile, { allowStale: false }) || tryLoadDiskCache(cacheFile, { allowStale: true });
    if (diskHit) {
      catalogState.indexed = diskHit;
      if (now - diskHit.updatedAt < MODELS_DEV_MEMORY_TTL_MS) {
        catalogState.loadedAt = diskHit.updatedAt;
        return diskHit;
      }
      catalogState.loadedAt = now - MODELS_DEV_MEMORY_TTL_MS + 30_000;
    }
  }

  // Negative-cache backoff: when offline / firewalled without a custom per-call fetcher,
  // return immediately for 2 minutes instead of stalling 4s on every keystroke!
  if (
    !forceRefresh &&
    !fetcher &&
    catalogState.lastFailureAt > 0 &&
    now - catalogState.lastFailureAt < MODELS_DEV_FAILURE_BACKOFF_MS
  ) {
    return catalogState.indexed || FALLBACK_INDEXED_CATALOG;
  }

  const effectiveFetcher =
    fetcher ||
    catalogState.customFetcher ||
    createPinnedModelsDevFetcher({ dnsLookup, httpsRequest });
  if (typeof effectiveFetcher !== 'function') {
    return catalogState.indexed || FALLBACK_INDEXED_CATALOG;
  }

  if (!catalogState.inflight || forceRefresh) {
    const reqToken = ++catalogState.requestSeq;
    if (forceRefresh && catalogState.inflightController) {
      try { catalogState.inflightController.abort(); } catch (err) { ignoreCleanupError(err); }
    }
    const controller = new AbortController();
    catalogState.inflightController = controller;
    const run = (async () => {
      const abortTimer = setTimeout(() => controller.abort(), Math.max(1500, maxWaitMs + 2500));
      abortTimer.unref?.();
      try {
        let currentUrl = MODELS_DEV_URL;
        let res = null;
        for (let redirectCount = 0; ; redirectCount += 1) {
          res = await effectiveFetcher(currentUrl, {
            method: 'GET',
            headers: { accept: 'application/json' },
            redirect: 'manual',
            signal: controller.signal,
          });
          const status = Number(res?.status);
          if (MODELS_DEV_REDIRECT_STATUSES.has(status)) {
            try { await res?.body?.cancel?.(); } catch (err) { ignoreCleanupError(err); }
            if (redirectCount >= MODELS_DEV_MAX_REDIRECTS) {
              throw new Error(`models.dev exceeded max redirects (${MODELS_DEV_MAX_REDIRECTS})`);
            }
            const location = getResponseHeader(res, 'location');
            const check = validateModelsDevRedirectUrl(location, currentUrl);
            if (!check.ok) {
              throw new Error(`models.dev blocked redirect from ${currentUrl}: ${check.reason}`);
            }
            currentUrl = check.url;
            continue;
          }
          break;
        }
        if (!res || !res.ok) {
          try { await res?.body?.cancel?.(); } catch (err) { ignoreCleanupError(err); }
          throw new Error(`models.dev HTTP ${res ? res.status : 'ERR'}`);
        }
        const decoded = await readBoundedJsonResponse(res);
        const specs = parseModelsDevCatalog(decoded);
        if (specs.length === 0) {
          throw new Error('models.dev returned 0 valid specs');
        }
        const fresh = buildIndexedCatalog(specs, { source: 'models.dev', updatedAt: Date.now() });
        if (reqToken !== catalogState.requestSeq) {
          return catalogState.indexed || fresh;
        }
        catalogState.indexed = fresh;
        catalogState.loadedAt = Date.now();
        catalogState.lastFailureAt = 0;
        await persistDiskCacheAsync(cacheFile, specs);
        return fresh;
      } catch (err) {
        if (reqToken === catalogState.requestSeq) {
          catalogState.lastFailureAt = Date.now();
        }
        logSuppressed(logger, 'models-dev', err, { level: 'debug', detail: 'models.dev fetch fallback' });
        const fallback =
          catalogState.indexed ||
          tryLoadDiskCache(cacheFile, { allowStale: true }) ||
          FALLBACK_INDEXED_CATALOG;
        if (reqToken === catalogState.requestSeq && !catalogState.indexed && fallback !== FALLBACK_INDEXED_CATALOG) {
          catalogState.indexed = fallback;
          catalogState.loadedAt = Date.now();
        }
        return fallback;
      } finally {
        clearTimeout(abortTimer);
      }
    })();

    catalogState.inflight = run;
    const clearInflight = () => {
      if (catalogState.inflight === run) {
        catalogState.inflight = null;
        if (catalogState.inflightController === controller) {
          catalogState.inflightController = null;
        }
      }
    };
    run.then(clearInflight, clearInflight);
  }

  // If we already have a warm disk/memory index and `forceRefresh` wasn't requested, don't block the caller!
  if (!forceRefresh && catalogState.indexed) {
    return catalogState.indexed;
  }

  let waitTimer = null;
  try {
    const raced = await Promise.race([
      catalogState.inflight,
      new Promise((resolve) => {
        waitTimer = setTimeout(() => resolve(null), Math.max(150, maxWaitMs));
        waitTimer.unref?.();
      }),
    ]);
    if (raced) return raced;
  } finally {
    if (waitTimer) clearTimeout(waitTimer);
  }

  return (
    catalogState.indexed ||
    tryLoadDiskCache(cacheFile, { allowStale: true }) ||
    FALLBACK_INDEXED_CATALOG
  );
}

/**
 * Enrich an array of `LlmDiscoveredModel` items returned by `llm/discoverModels`.
 * Safe for hot discovery paths: caps network wait to `maxWaitMs` (default 1500ms) and
 * strictly outputs valid `LlmDiscoveredModel` keys (`id`, `name`, `contextWindow`, `maxTokens`, `inputModalities`).
 */
export async function enrichDiscoveredModels(
  discoveredList,
  {
    providerHint = '',
    baseURL = '',
    maxWaitMs = 1500,
    dshHome = undefined,
    fetcher = undefined,
    logger = undefined,
  } = {},
) {
  if (!Array.isArray(discoveredList) || discoveredList.length === 0) {
    return Array.isArray(discoveredList) ? discoveredList : [];
  }
  const catalog = await ensureModelsDevCatalog({ maxWaitMs, dshHome, fetcher, logger });
  return discoveredList.map((rawItem) => {
    if (!rawItem || typeof rawItem !== 'object' || typeof rawItem.id !== 'string') {
      return rawItem;
    }
    const { entry } = enrichModelEntryWithCatalog(rawItem, {
      catalog,
      settingsNs: 'llm-pi-ai',
      mode: 'discovery',
      providerHint,
      baseURL,
      overwrite: false,
    });
    // Guarantee strict `LlmDiscoveredModel` shape so `@deepseek-ai/dsh-llm` never drops or rejects fields
    const clean = { id: entry.id };
    if (typeof entry.name === 'string' && entry.name) clean.name = entry.name;
    if (typeof entry.contextWindow === 'number' && entry.contextWindow > 0) {
      clean.contextWindow = entry.contextWindow;
    }
    if (typeof entry.maxTokens === 'number' && entry.maxTokens > 0) {
      clean.maxTokens = entry.maxTokens;
    }
    if (Array.isArray(entry.inputModalities) && entry.inputModalities.length > 0) {
      clean.inputModalities = [...entry.inputModalities];
    }
    return clean;
  });
}

// ---------------- DSH Settings Inspection & One-Click Provider Auto-Completion ----------------

function getPathValue(obj, pathArr) {
  let cur = obj;
  for (const seg of pathArr || []) {
    if (!cur || typeof cur !== 'object') return undefined;
    cur = cur[seg];
  }
  return cur;
}

async function readSettingsNamespace({ gateway, peer, ns }) {
  if (gateway?.has?.('settings/describe')) {
    const desc = await gateway.call('settings/describe', {}, { peer });
    const list = Array.isArray(desc?.namespaces) ? desc.namespaces : [];
    const found = list.find((item) => item?.ns === ns);
    if (found) return { namespace: found, allNamespaces: list };
  }
  if (gateway?.has?.('settings/read')) {
    const raw = await gateway.call('settings/read', { ns }, { peer });
    const val = raw?.value ?? raw;
    return {
      namespace: {
        ns,
        value: val,
        user: raw?.user ?? val,
        revision: raw?.revision,
      },
      allNamespaces: [],
    };
  }
  throw new GbridgeError(501, 'gbridge/settings_unavailable', 'DSH settings service is not available');
}

async function commitSettingsModelsAtPath({ gateway, peer, ns, modelsPath, models, expectedRevision }) {
  const ops = [{ op: 'set', path: modelsPath, value: models }];
  if (gateway?.has?.('settings/mutate')) {
    const args = {
      ns,
      ops,
      ...(expectedRevision !== undefined ? { expectedRevision } : {}),
    };
    try {
      return await gateway.call('settings/mutate', args, { peer });
    } catch (err) {
      const code = String(err?.details?.upstreamCode || err?.code || '').toLowerCase();
      const msg = String(err?.message || '').toLowerCase();
      const isConflict =
        expectedRevision !== undefined &&
        (err?.status === 409 || code.includes('conflict') || msg.includes('changed since it was read'));
      if (!isConflict) throw err;
      const retryArgs = { ns, ops };
      return await gateway.call('settings/mutate', retryArgs, { peer });
    }
  }
  if (gateway?.has?.('settings/update')) {
    // Build nested patch from `modelsPath`
    let patch = models;
    for (let i = modelsPath.length - 1; i >= 0; i--) {
      patch = { [modelsPath[i]]: patch };
    }
    return await gateway.call('settings/update', { ns, patch }, { peer });
  }
  throw new GbridgeError(501, 'gbridge/settings_mutate_unavailable', 'DSH settings/mutate is not available');
}

/**
 * Inspect one or all configured model providers in DSH settings (`llm-pi-ai` & `llm-deepseek`)
 * and compute how many models and fields can be auto-completed from `models.dev`.
 */
export async function inspectProvidersAutoCompleteStatus({
  gateway,
  peer = null,
  settingsNs = '',
  provider = '',
  overwrite = false,
  dshHome = undefined,
  fetcher = undefined,
  logger = undefined,
} = {}) {
  const catalog = await ensureModelsDevCatalog({ maxWaitMs: 3500, dshHome, fetcher, logger });
  const targetNamespaces = settingsNs
    ? [settingsNs]
    : ['llm-pi-ai', 'llm-deepseek'];

  let allNamespaces = [];
  if (gateway?.has?.('settings/describe')) {
    const desc = await gateway.call('settings/describe', {}, { peer });
    allNamespaces = Array.isArray(desc?.namespaces) ? desc.namespaces : [];
  }

  const providersReport = [];

  for (const nsName of targetNamespaces) {
    let nsView = allNamespaces.find((n) => n?.ns === nsName) ?? null;
    if (!nsView && gateway?.has?.('settings/read')) {
      try {
        const raw = await gateway.call('settings/read', { ns: nsName }, { peer });
        nsView = { ns: nsName, value: raw?.value ?? raw, user: raw?.user ?? (raw?.value ?? raw) };
      } catch {
        nsView = null;
      }
    }
    if (!nsView) continue;

    if (nsName === 'llm-pi-ai') {
      const inspectPiAiRoute = (routeId, userRoute, valRoute, settingsPath) => {
        if (provider && routeId !== provider) return;
        const routeBaseUrl = String(userRoute?.baseURL || valRoute?.baseURL || '');
        const userOverrides =
          userRoute?.modelOverrides &&
          typeof userRoute.modelOverrides === 'object' &&
          !Array.isArray(userRoute.modelOverrides) &&
          Object.keys(userRoute.modelOverrides).length > 0
            ? userRoute.modelOverrides
            : null;
        const sourceModels = Array.isArray(userRoute?.models) && userRoute.models.length > 0
          ? userRoute.models
          : (Array.isArray(valRoute?.models) && valRoute.models.length > 0 ? valRoute.models : null);

        if (!sourceModels && userOverrides) {
          let enrichableCount = 0;
          let matchedCount = 0;
          const overrideKeys = Object.keys(userOverrides);
          const previews = overrideKeys.map((mId) => {
            const res = enrichModelEntryWithCatalog(userOverrides[mId] || {}, {
              catalog,
              settingsNs: 'llm-pi-ai',
              mode: 'override',
              explicitId: mId,
              providerHint: routeId,
              baseURL: routeBaseUrl,
              overwrite,
            });
            if (res.matchedSpec) matchedCount += 1;
            if (res.changed) enrichableCount += 1;
            return {
              id: mId,
              changed: res.changed,
              filledFields: res.filledFields,
              matchedId: res.matchedSpec?.id ?? null,
              after: res.entry,
            };
          });
          providersReport.push({
            settingsNs: 'llm-pi-ai',
            provider: routeId,
            displayName: userRoute?.displayName || valRoute?.displayName || userRoute?.name || valRoute?.name || routeId,
            settingsPath,
            usesModelOverrides: true,
            inheritsBuiltinCatalog: false,
            totalModels: overrideKeys.length,
            matchedCount,
            enrichableCount,
            models: previews,
          });
          return;
        }

        const inheritsBuiltinCatalog =
          settingsPath[0] === 'providers' && (!Array.isArray(sourceModels) || sourceModels.length === 0);
        const models = Array.isArray(sourceModels) ? sourceModels : [];
        let enrichableCount = 0;
        let matchedCount = 0;
        const previews = models.map((m) => {
          const res = enrichModelEntryWithCatalog(m, {
            catalog,
            settingsNs: 'llm-pi-ai',
            mode: 'settings',
            providerHint: routeId,
            baseURL: routeBaseUrl,
            overwrite,
          });
          if (res.matchedSpec) matchedCount += 1;
          if (res.changed) enrichableCount += 1;
          return {
            id: m?.id || '',
            changed: res.changed,
            filledFields: res.filledFields,
            matchedId: res.matchedSpec?.id ?? null,
            after: res.entry,
          };
        });
        providersReport.push({
          settingsNs: 'llm-pi-ai',
          provider: routeId,
          displayName: userRoute?.displayName || valRoute?.displayName || userRoute?.name || valRoute?.name || routeId,
          settingsPath,
          usesModelOverrides: false,
          inheritsBuiltinCatalog,
          totalModels: models.length,
          matchedCount,
          enrichableCount,
          models: previews,
        });
      };

      const userProviders = nsView.user?.providers && typeof nsView.user.providers === 'object' && !Array.isArray(nsView.user.providers)
        ? nsView.user.providers
        : {};
      const valProviders = nsView.value?.providers && typeof nsView.value.providers === 'object' && !Array.isArray(nsView.value.providers)
        ? nsView.value.providers
        : {};
      const seenRoutes = new Set();
      const routeIds = [...new Set([...Object.keys(userProviders), ...Object.keys(valProviders)])];
      for (const routeId of routeIds) {
        seenRoutes.add(routeId);
        inspectPiAiRoute(routeId, userProviders[routeId], valProviders[routeId], ['providers', routeId]);
      }

      const rawUserCustom = nsView.user?.customProviders;
      const rawValCustom = nsView.value?.customProviders;
      if (Array.isArray(rawUserCustom) || Array.isArray(rawValCustom)) {
        const userArr = Array.isArray(rawUserCustom) ? rawUserCustom : [];
        const valArr = Array.isArray(rawValCustom) ? rawValCustom : [];
        const primaryArr = userArr.length > 0 ? userArr : valArr;
        for (let idx = 0; idx < primaryArr.length; idx++) {
          const item = primaryArr[idx];
          const routeId = String(item?.id || item?.provider || item?.name || '').trim();
          if (!routeId || seenRoutes.has(routeId)) continue;
          seenRoutes.add(routeId);
          const uItem = userArr.find((x) => String(x?.id || x?.provider || x?.name || '').trim() === routeId) ?? null;
          const vItem = valArr.find((x) => String(x?.id || x?.provider || x?.name || '').trim() === routeId) ?? null;
          inspectPiAiRoute(routeId, uItem, vItem, ['customProviders', String(idx)]);
        }
      } else {
        const userCustom = rawUserCustom && typeof rawUserCustom === 'object' ? rawUserCustom : {};
        const valCustom = rawValCustom && typeof rawValCustom === 'object' ? rawValCustom : {};
        const customIds = [...new Set([...Object.keys(userCustom), ...Object.keys(valCustom)])];
        for (const routeId of customIds) {
          if (seenRoutes.has(routeId)) continue;
          seenRoutes.add(routeId);
          inspectPiAiRoute(routeId, userCustom[routeId], valCustom[routeId], ['customProviders', routeId]);
        }
      }
    } else if (nsName === 'llm-deepseek') {
      if (provider && provider !== 'deepseek' && provider !== 'deepseek-official' && provider !== 'deepseek-account') {
        continue;
      }
      const dsBaseUrl = String(nsView.user?.baseURL || nsView.value?.baseURL || '');
      const userModels = Array.isArray(nsView.user?.models) ? nsView.user.models : null;
      const valModels = Array.isArray(nsView.value?.models) ? nsView.value.models : [];
      const sourceModels = userModels ?? valModels;
      let enrichableCount = 0;
      let matchedCount = 0;
      const previews = sourceModels.map((m) => {
        const res = enrichModelEntryWithCatalog(m, {
          catalog,
          settingsNs: 'llm-deepseek',
          mode: 'settings',
          providerHint: 'deepseek',
          baseURL: dsBaseUrl,
          overwrite,
        });
        if (res.matchedSpec) matchedCount += 1;
        if (res.changed) enrichableCount += 1;
        return {
          id: m?.id || '',
          changed: res.changed,
          filledFields: res.filledFields,
          matchedId: res.matchedSpec?.id ?? null,
          after: res.entry,
        };
      });
      providersReport.push({
        settingsNs: 'llm-deepseek',
        provider: provider || 'deepseek',
        displayName: 'DeepSeek',
        settingsPath: [],
        inheritsBuiltinCatalog: !userModels,
        totalModels: sourceModels.length,
        matchedCount,
        enrichableCount,
        models: previews,
      });
    }
  }

  return {
    v: 1,
    catalogSource: catalog.source,
    catalogSize: catalog.size,
    providers: providersReport,
  };
}

/**
 * Auto-complete stored model parameters (and optionally add/update one or more model IDs)
 * on a configured DSH provider (`llm-pi-ai` or `llm-deepseek`) via `settings/mutate`.
 */
export async function autoCompleteProviderModelsInSettings({
  gateway,
  peer = null,
  settingsNs = 'llm-pi-ai',
  provider = '',
  settingsPath = undefined,
  addModelIds = [],
  allowReplaceBuiltinCatalog = false,
  overwrite = false,
  invalidateCache = undefined,
  dshHome = undefined,
  fetcher = undefined,
  logger = undefined,
} = {}) {
  const cleanNs = String(settingsNs || 'llm-pi-ai').trim();
  if (cleanNs !== 'llm-pi-ai' && cleanNs !== 'llm-deepseek') {
    throw new GbridgeError(
      400,
      'gbridge/unsupported_settings_ns',
      `auto-complete supports "llm-pi-ai" and "llm-deepseek" (got "${cleanNs}")`,
    );
  }
  const cleanProvider = String(provider || '').trim();
  if (cleanNs === 'llm-pi-ai' && !cleanProvider && (!Array.isArray(settingsPath) || settingsPath.length < 2)) {
    throw new GbridgeError(400, 'gbridge/provider_required', 'provider route id is required for llm-pi-ai');
  }

  const catalog = await ensureModelsDevCatalog({ maxWaitMs: 4500, dshHome, fetcher, logger });
  const { namespace } = await readSettingsNamespace({ gateway, peer, ns: cleanNs });

  let basePath;
  let customProvidersArraySource = null;
  let customProvidersArrayIndex = -1;
  if (Array.isArray(settingsPath)) {
    basePath = settingsPath.map((s) => String(s));
  } else if (cleanNs === 'llm-pi-ai') {
    const inProviders =
      getPathValue(namespace.user, ['providers', cleanProvider]) !== undefined ||
      getPathValue(namespace.value, ['providers', cleanProvider]) !== undefined;
    if (inProviders) {
      basePath = ['providers', cleanProvider];
    } else {
      const rawUserCustom = namespace.user?.customProviders;
      const rawValCustom = namespace.value?.customProviders;
      if (Array.isArray(rawUserCustom) || Array.isArray(rawValCustom)) {
        const arr = Array.isArray(rawUserCustom) && rawUserCustom.length > 0 ? rawUserCustom : (Array.isArray(rawValCustom) ? rawValCustom : []);
        const idx = arr.findIndex((x) => String(x?.id || x?.provider || x?.name || '').trim() === cleanProvider);
        if (idx >= 0) {
          basePath = ['customProviders', String(idx)];
          customProvidersArraySource = arr;
          customProvidersArrayIndex = idx;
        } else {
          basePath = ['providers', cleanProvider];
        }
      } else if (
        (rawUserCustom && typeof rawUserCustom === 'object' && Object.hasOwn(rawUserCustom, cleanProvider)) ||
        (rawValCustom && typeof rawValCustom === 'object' && Object.hasOwn(rawValCustom, cleanProvider))
      ) {
        basePath = ['customProviders', cleanProvider];
      } else {
        basePath = ['providers', cleanProvider];
      }
    }
  } else {
    basePath = [];
  }
  if (
    !customProvidersArraySource &&
    cleanNs === 'llm-pi-ai' &&
    basePath[0] === 'customProviders' &&
    /^\d+$/.test(String(basePath[1] ?? ''))
  ) {
    const rawUserCustom = namespace.user?.customProviders;
    const rawValCustom = namespace.value?.customProviders;
    if (Array.isArray(rawUserCustom) || Array.isArray(rawValCustom)) {
      const arr = Array.isArray(rawUserCustom) && rawUserCustom.length > 0 ? rawUserCustom : (Array.isArray(rawValCustom) ? rawValCustom : []);
      const idx = Number(basePath[1]);
      if (idx >= 0 && idx < arr.length) {
        customProvidersArraySource = arr;
        customProvidersArrayIndex = idx;
      }
    }
  }
  const commitFieldForRoute = async (fieldKey, fieldValue) => {
    if (customProvidersArraySource && customProvidersArrayIndex >= 0) {
      const nextArr = customProvidersArraySource.map((item, idx) =>
        idx === customProvidersArrayIndex ? { ...(item && typeof item === 'object' ? item : {}), [fieldKey]: fieldValue } : item,
      );
      return commitSettingsModelsAtPath({
        gateway,
        peer,
        ns: cleanNs,
        modelsPath: ['customProviders'],
        models: nextArr,
        expectedRevision: namespace.revision,
      });
    }
    return commitSettingsModelsAtPath({
      gateway,
      peer,
      ns: cleanNs,
      modelsPath: [...basePath, fieldKey],
      models: fieldValue,
      expectedRevision: namespace.revision,
    });
  };
  const routeHint =
    cleanProvider ||
    (cleanNs === 'llm-deepseek'
      ? 'deepseek'
      : (customProvidersArraySource && customProvidersArrayIndex >= 0
          ? String(customProvidersArraySource[customProvidersArrayIndex]?.id || customProvidersArraySource[customProvidersArrayIndex]?.provider || customProvidersArraySource[customProvidersArrayIndex]?.name || '')
          : basePath[1] || ''));

  // Prefer user-owned array so we never accidentally strip fields or clobber inherited pi-ai catalog routes
  const userBase = basePath.length === 0 ? namespace.user : getPathValue(namespace.user, basePath);
  const valBase = basePath.length === 0 ? namespace.value : getPathValue(namespace.value, basePath);
  const routeBaseUrl = String(userBase?.baseURL || valBase?.baseURL || '');

  if (cleanNs === 'llm-pi-ai' && !userBase && !valBase) {
    throw new GbridgeError(
      404,
      'gbridge/provider_not_configured',
      `provider "${routeHint}" is not saved yet; fill parameters directly in the open form first`,
    );
  }

  const userModels = Array.isArray(userBase?.models) && userBase.models.length > 0 ? userBase.models : null;
  const valModels = Array.isArray(valBase?.models) && valBase.models.length > 0 ? valBase.models : null;
  const userOverrides =
    cleanNs === 'llm-pi-ai' &&
    userBase?.modelOverrides &&
    typeof userBase.modelOverrides === 'object' &&
    !Array.isArray(userBase.modelOverrides) &&
    Object.keys(userBase.modelOverrides).length > 0
      ? userBase.modelOverrides
      : null;

  const requestedAdds = (Array.isArray(addModelIds) ? addModelIds : [])
    .map((id) => String(id || '').trim())
    .filter(Boolean);

  // Case A: `llm-pi-ai` route uses `modelOverrides` (cannot coexist with `models` per PiAiCatalogError!)
  if (cleanNs === 'llm-pi-ai' && !userModels && userOverrides) {
    const nextOverrides = { ...userOverrides };
    let addedCount = 0;
    for (const addId of requestedAdds) {
      if (!Object.hasOwn(nextOverrides, addId)) {
        nextOverrides[addId] = {};
        addedCount += 1;
      }
    }
    const requestedAddLowerSet = new Set(requestedAdds.map((id) => id.toLowerCase()));
    let updatedCount = 0;
    let anyChanged = addedCount > 0;
    const details = [];
    for (const [mId, curOv] of Object.entries(nextOverrides)) {
      const isAddedTarget = requestedAddLowerSet.has(mId.trim().toLowerCase());
      const res = enrichModelEntryWithCatalog(curOv || {}, {
        catalog,
        settingsNs: 'llm-pi-ai',
        mode: 'override',
        explicitId: mId,
        providerHint: routeHint,
        baseURL: routeBaseUrl,
        overwrite: Boolean(overwrite || isAddedTarget),
      });
      nextOverrides[mId] = res.entry;
      if (res.changed) {
        updatedCount += 1;
        anyChanged = true;
      }
      details.push({
        id: mId,
        changed: res.changed,
        filledFields: res.filledFields,
        matchedSpec: res.matchedSpec,
      });
    }
    if (anyChanged) {
      await commitFieldForRoute('modelOverrides', nextOverrides);
      if (typeof invalidateCache === 'function') {
        invalidateCache('settings/describe', 'session/modelCatalog');
      } else if (typeof gateway?.invalidateCache === 'function') {
        gateway.invalidateCache('settings/describe', 'session/modelCatalog');
      }
    }
    return {
      v: 1,
      settingsNs: cleanNs,
      provider: routeHint,
      usesModelOverrides: true,
      inheritsBuiltinCatalog: false,
      mutated: anyChanged,
      updatedCount,
      addedCount,
      totalModels: Object.keys(nextOverrides).length,
      catalogSource: catalog.source,
      modelOverrides: nextOverrides,
      models: [],
      details,
    };
  }

  const isHandDeclaredRoute = Boolean(
    cleanNs === 'llm-pi-ai' &&
    (basePath[0] === 'customProviders' || ((userBase?.api || valBase?.api) && (userBase?.baseURL || valBase?.baseURL))),
  );

  // Case B: Built-in catalog route with NO explicit `models` array — never silently wipe 30+ built-in models
  // with a 1-item `models` array unless `allowReplaceBuiltinCatalog: true` or hand-declared route!
  if (
    cleanNs === 'llm-pi-ai' &&
    !userModels &&
    !valModels &&
    (!isHandDeclaredRoute && !allowReplaceBuiltinCatalog)
  ) {
    return {
      v: 1,
      settingsNs: cleanNs,
      provider: routeHint,
      inheritsBuiltinCatalog: true,
      mutated: false,
      updatedCount: 0,
      addedCount: 0,
      totalModels: 0,
      models: [],
      details: [],
    };
  }

  const currentList = Array.isArray(userModels)
    ? userModels.map((m) => ({ ...m }))
    : (Array.isArray(valModels) ? valModels.map((m) => ({ ...m })) : []);

  let addedCount = 0;
  for (const addId of requestedAdds) {
    const existsIdx = currentList.findIndex(
      (m) => typeof m?.id === 'string' && m.id.trim().toLowerCase() === addId.toLowerCase(),
    );
    if (existsIdx === -1) {
      currentList.push({ id: addId });
      addedCount += 1;
    }
  }

  const requestedAddLowerSet = new Set(requestedAdds.map((id) => id.toLowerCase()));
  let updatedCount = 0;
  let anyChanged = addedCount > 0;
  const details = [];
  const nextModels = currentList.map((entry) => {
    const isAddedTarget =
      typeof entry?.id === 'string' && requestedAddLowerSet.has(entry.id.trim().toLowerCase());
    const res = enrichModelEntryWithCatalog(entry, {
      catalog,
      settingsNs: cleanNs,
      mode: 'settings',
      providerHint: routeHint,
      baseURL: routeBaseUrl,
      overwrite: Boolean(overwrite || isAddedTarget),
    });
    if (res.changed) {
      updatedCount += 1;
      anyChanged = true;
    }
    details.push({
      id: res.entry?.id || '',
      changed: res.changed,
      filledFields: res.filledFields,
      matchedSpec: res.matchedSpec,
    });
    return res.entry;
  });

  if (anyChanged) {
    await commitFieldForRoute('models', nextModels);
    if (typeof invalidateCache === 'function') {
      invalidateCache('settings/describe', 'session/modelCatalog');
    } else if (typeof gateway?.invalidateCache === 'function') {
      gateway.invalidateCache('settings/describe', 'session/modelCatalog');
    }
  }

  return {
    v: 1,
    settingsNs: cleanNs,
    provider: routeHint,
    inheritsBuiltinCatalog: false,
    mutated: anyChanged,
    updatedCount,
    addedCount,
    totalModels: nextModels.length,
    catalogSource: catalog.source,
    models: nextModels,
    details,
  };
}

/**
 * Shared `GET` query handler for `/api/gbridge/models-dev` and `/gbridge/v1/models/autocomplete`.
 */
export async function handleModelsDevQuery(
  searchParams,
  { gateway = null, peer = null, dshHome = undefined, fetcher = undefined, logger = undefined } = {},
) {
  const inspectFlag =
    searchParams?.get('inspect') === '1' ||
    searchParams?.get('inspect') === 'true' ||
    searchParams?.get('inspectProviders') === '1' ||
    searchParams?.get('inspectProviders') === 'true';
  if (inspectFlag) {
    if (!gateway) {
      throw new GbridgeError(501, 'gbridge/gateway_unavailable', 'gateway is required for provider inspection');
    }
    return inspectProvidersAutoCompleteStatus({
      gateway,
      peer,
      settingsNs: (searchParams.get('settingsNs') || searchParams.get('ns') || '').trim(),
      provider: (searchParams.get('provider') || '').trim(),
      overwrite: searchParams.get('overwrite') === '1' || searchParams.get('overwrite') === 'true',
      dshHome,
      fetcher,
      logger,
    });
  }

  const q = String(searchParams?.get('q') ?? searchParams?.get('query') ?? searchParams?.get('id') ?? '');
  const providerHint = String(searchParams?.get('provider') ?? '').trim();
  const baseURL = String(searchParams?.get('baseURL') ?? searchParams?.get('baseUrl') ?? '').trim();
  const limit = Number(searchParams?.get('limit') || 12);
  const forceRefresh = searchParams?.get('refresh') === '1' || searchParams?.get('refresh') === 'true';

  const catalog = await ensureModelsDevCatalog({
    forceRefresh,
    maxWaitMs: q.trim() && !forceRefresh ? 800 : 3500,
    dshHome,
    fetcher,
    logger,
  });

  const matched = q.trim() ? lookupModelSpecFromCatalog(catalog, q, { providerHint, baseURL }) : null;
  const suggestions = searchModelSuggestionsFromCatalog(catalog, q, { limit, providerHint, baseURL });
  const isExactIdLookup = Boolean(searchParams?.has('id') && !searchParams?.has('q') && !searchParams?.has('query'));
  const resolvedMatch = matched
    ? formatPublicSpec(matched)
    : (!isExactIdLookup && q.trim().length >= 4 && suggestions.length === 1 ? suggestions[0] : null);

  return {
    v: 1,
    query: q,
    catalogSource: catalog.source,
    catalogSize: catalog.size,
    exactMatch: Boolean(matched),
    match: resolvedMatch,
    suggestions,
  };
}

/**
 * Shared `POST` action handler for `/api/gbridge/models-dev` and `/gbridge/v1/models/autocomplete`.
 */
export async function handleModelsDevMutation(
  body = {},
  {
    gateway = null,
    peer = null,
    invalidateCache = undefined,
    dshHome = undefined,
    fetcher = undefined,
    logger = undefined,
  } = {},
) {
  const rawAction = String(body?.action || (Array.isArray(body?.models) ? 'enrich' : 'lookup')).trim();
  const overwrite = Boolean(body?.overwrite);
  const providerHint = String(body?.provider || body?.providerHint || '').trim();
  const baseURL = String(body?.baseURL || body?.baseUrl || '').trim();
  const settingsNs = String(body?.settingsNs || body?.ns || 'llm-pi-ai').trim();

  if (rawAction === 'lookup') {
    const catalog = await ensureModelsDevCatalog({
      forceRefresh: Boolean(body?.refresh),
      maxWaitMs: 1200,
      dshHome,
      fetcher,
      logger,
    });
    const ids = Array.isArray(body?.ids)
      ? body.ids.map((x) => String(x || '').trim()).filter(Boolean)
      : (typeof body?.id === 'string' && body.id.trim() ? [body.id.trim()] : []);
    const matches = {};
    for (const id of ids) {
      const hit = lookupModelSpecFromCatalog(catalog, id, { providerHint, baseURL });
      matches[id] = formatPublicSpec(hit);
    }
    const query = typeof body?.q === 'string' ? body.q : (ids[0] || '');
    return {
      v: 1,
      catalogSource: catalog.source,
      catalogSize: catalog.size,
      matches,
      suggestions: query
        ? searchModelSuggestionsFromCatalog(catalog, query, { limit: Number(body?.limit || 12), providerHint, baseURL })
        : [],
    };
  }

  if (rawAction === 'enrich') {
    const rawModels = Array.isArray(body?.models) ? body.models : [];
    const mode = body?.mode === 'discovery' ? 'discovery' : 'settings';
    const catalog = await ensureModelsDevCatalog({
      forceRefresh: Boolean(body?.refresh),
      maxWaitMs: 2500,
      dshHome,
      fetcher,
      logger,
    });
    let updatedCount = 0;
    const details = [];
    const models = rawModels.map((item) => {
      const res = enrichModelEntryWithCatalog(item, {
        catalog,
        settingsNs,
        mode,
        providerHint,
        baseURL,
        overwrite,
      });
      if (res.changed) updatedCount += 1;
      details.push({
        id: res.entry?.id || '',
        changed: res.changed,
        filledFields: res.filledFields,
        matchedSpec: res.matchedSpec,
      });
      return res.entry;
    });
    return {
      v: 1,
      catalogSource: catalog.source,
      catalogSize: catalog.size,
      settingsNs,
      updatedCount,
      totalModels: models.length,
      models,
      details,
    };
  }

  if (rawAction === 'applyProvider') {
    if (!gateway) {
      throw new GbridgeError(501, 'gbridge/gateway_unavailable', 'gateway is required for applyProvider');
    }
    return autoCompleteProviderModelsInSettings({
      gateway,
      peer,
      settingsNs,
      provider: providerHint,
      settingsPath: Array.isArray(body?.settingsPath) ? body.settingsPath : undefined,
      addModelIds: Array.isArray(body?.addModelIds)
        ? body.addModelIds
        : (typeof body?.addModelId === 'string' && body.addModelId.trim() ? [body.addModelId.trim()] : []),
      allowReplaceBuiltinCatalog: Boolean(body?.allowReplaceBuiltinCatalog),
      overwrite,
      invalidateCache,
      dshHome,
      fetcher,
      logger,
    });
  }

  if (rawAction === 'applyAll') {
    if (!gateway) {
      throw new GbridgeError(501, 'gbridge/gateway_unavailable', 'gateway is required for applyAll');
    }
    const status = await inspectProvidersAutoCompleteStatus({
      gateway,
      peer,
      settingsNs: body?.settingsNs ? settingsNs : '',
      overwrite,
      dshHome,
      fetcher,
      logger,
    });
    const results = [];
    let providersUpdated = 0;
    let modelsUpdated = 0;
    for (const prov of status.providers) {
      if (prov.inheritsBuiltinCatalog || prov.totalModels === 0 || prov.enrichableCount === 0) {
        continue;
      }
      const applied = await autoCompleteProviderModelsInSettings({
        gateway,
        peer,
        settingsNs: prov.settingsNs,
        provider: prov.provider,
        settingsPath: prov.settingsPath,
        overwrite,
        invalidateCache,
        dshHome,
        fetcher,
        logger,
      });
      if (applied.mutated) {
        providersUpdated += 1;
        modelsUpdated += applied.updatedCount;
      }
      results.push(applied);
    }
    return {
      v: 1,
      catalogSource: status.catalogSource,
      providersInspected: status.providers.length,
      providersUpdated,
      modelsUpdated,
      results,
    };
  }

  throw new GbridgeError(400, 'gbridge/unknown_action', `unsupported models-dev action "${rawAction}"`);
}
