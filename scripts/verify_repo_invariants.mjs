#!/usr/bin/env node
/**
 * 离线仓库不变量守卫（GrassBag Repo Invariants Guard）
 *
 * 零外部依赖、纯静态离线校验以下 5 类已发生过回归的高危仓库不变量：
 *   1. GitHub Actions 工作流完整性（SHA 锁定格式、禁用失效 SHA、YAML 基本结构合法）
 *   2. 运行时锁文件元数据完整性（runtime/runtime-lock.json & runtime/ios-runtime-lock.json）
 *   3. Android / iOS / macOS 运行时打包脚本与 packages/dsh-gbridge 核心资产同步及 *.test.mjs 排除守卫
 *   4. AndroidManifest.xml 安全基线守卫（定时闹钟与开机广播接收器隔离）
 *   5. 内核连接层架构边界守卫（覆盖全 app/lib，禁止绕过 AgentKernelPort 直接耦合 DSH/Cordis）
 *
 * 用法：
 *   node scripts/verify_repo_invariants.mjs [--root <repoRoot>]
 */

import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const ROOT_DIR = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');

export const KNOWN_BROKEN_ACTION_SHAS = new Map([
  [
    '11bd71901bbe5b1630ceea73d27597364c9afd00',
    '已知失效的 actions/checkout 提交 SHA（在 GitHub 上不可解析；请替换为有效 40 位提交 SHA，例如 d23441a48e516b6c34aea4fa41551a30e30af803）',
  ],
]);

export const CORE_GBRIDGE_ASSETS = [
  'package.json',
  'lib',
  'presets',
  'skills',
  'locale',
  'icon.svg',
  'cordis.patch.yml',
];

const NON_RUNTIME_GBRIDGE_DIRS = new Set([
  'test',
  'scripts',
  'node_modules',
  'docs',
]);

const SHA256_HEX_RE = /^[0-9a-f]{64}$/;
const SHA256_PLACEHOLDER_RE = /^(?:TBD|TODO|PENDING|PLACEHOLDER|<[^>]+>)$/i;
const SEMVER_CORE_RE = /^\d+\.\d+\.\d+$/;
const SEMVER_PRERELEASE_RE = /^\d+\.\d+\.\d+(?:-[A-Za-z0-9.-]+)?$/;
const FULL_LOWER_SHA1_RE = /^[0-9a-f]{40}$/;
const PURE_HEX_RE = /^[0-9a-fA-F]+$/;
const MAX_RUNTIME_ARTIFACT_BYTES = 512 * 1024 * 1024;

function toPosixPath(filePath) {
  return filePath.split(path.sep).join('/');
}

function relPath(rootDir, absPath) {
  return toPosixPath(path.relative(rootDir, absPath));
}

function lineNumberAtOffset(text, offset) {
  let line = 1;
  for (let i = 0; i < offset && i < text.length; i += 1) {
    if (text.charCodeAt(i) === 10) line += 1;
  }
  return line;
}

function escapeRegExp(str) {
  return str.replace(/[.*+?^${}()|[\]\\]/g, '\\$&');
}

function stripYamlInlineComment(line) {
  let inSingle = false;
  let inDouble = false;
  for (let i = 0; i < line.length; i += 1) {
    const ch = line[i];
    if (inSingle) {
      if (ch === "'") {
        if (line[i + 1] === "'") {
          i += 1;
        } else {
          inSingle = false;
        }
      }
      continue;
    }
    if (inDouble) {
      if (ch === '\\') {
        i += 1;
      } else if (ch === '"') {
        inDouble = false;
      }
      continue;
    }
    if (ch === "'" && (i === 0 || /[\s:\-[,{]/.test(line[i - 1]))) {
      inSingle = true;
    } else if (ch === '"' && (i === 0 || /[\s:\-[,{]/.test(line[i - 1]))) {
      inDouble = true;
    } else if (ch === '#' && (i === 0 || /\s/.test(line[i - 1]))) {
      return line.slice(0, i);
    }
  }
  return line;
}

function scanQuotedScalarBalance(text, startQuote = null) {
  let quote = startQuote;
  for (let i = 0; i < text.length; i += 1) {
    const ch = text[i];
    if (quote === "'") {
      if (ch === "'") {
        if (text[i + 1] === "'") {
          i += 1;
        } else {
          quote = null;
        }
      }
      continue;
    }
    if (quote === '"') {
      if (ch === '\\') {
        i += 1;
      } else if (ch === '"') {
        quote = null;
      }
      continue;
    }
    if (ch === '#' && (i === 0 || /\s/.test(text[i - 1]))) {
      break;
    }
  }
  return quote;
}

function detectScalarValueQuoteStart(codeLine) {
  // 匹配 mapping 值或 sequence 项以引号开头的标量：key: "..." / - '...'
  const match = codeLine.match(/^\s*(?:-\s+|['"]?[A-Za-z0-9_.-]+['"]?\s*:\s+)(['"])(.*)$/);
  if (!match) return null;
  const quoteChar = match[1];
  const rest = match[2];
  return scanQuotedScalarBalance(rest, quoteChar);
}

/**
 * 1. GitHub Actions 工作流完整性校验
 */
export function checkWorkflows(rootDir = ROOT_DIR) {
  const violations = [];
  const workflowsDir = path.join(rootDir, '.github', 'workflows');
  const relDir = '.github/workflows';

  if (!fs.existsSync(workflowsDir) || !fs.statSync(workflowsDir).isDirectory()) {
    violations.push({
      rule: 'workflows',
      file: relDir,
      line: 1,
      message: '缺少 .github/workflows 目录',
      fix: '确认仓库包含 .github/workflows 目录及有效的 GitHub Actions 工作流文件。',
    });
    return violations;
  }

  const workflowFiles = fs
    .readdirSync(workflowsDir)
    .filter((name) => name.endsWith('.yml') || name.endsWith('.yaml'))
    .sort();

  if (workflowFiles.length === 0) {
    violations.push({
      rule: 'workflows',
      file: relDir,
      line: 1,
      message: '.github/workflows 目录下未找到任何 .yml/.yaml 工作流文件',
      fix: '至少保留有效的工作流配置（如 quality-gate.yml、ci.yml）。',
    });
    return violations;
  }

  for (const filename of workflowFiles) {
    const absFile = path.join(workflowsDir, filename);
    const file = relPath(rootDir, absFile);
    const raw = fs.readFileSync(absFile, 'utf8');

    if (raw.trim().length === 0) {
      violations.push({
        rule: 'workflows',
        file,
        line: 1,
        message: '工作流 YAML 文件为空',
        fix: '补全有效的 GitHub Actions 工作流定义（至少包含 on 与 jobs）或删除空文件。',
      });
      continue;
    }

    if (raw.includes('\0')) {
      violations.push({
        rule: 'workflows',
        file,
        line: 1,
        message: '工作流 YAML 文件包含非法 NUL 字节',
        fix: '以纯 UTF-8 文本重新保存工作流文件。',
      });
      continue;
    }

    const lines = raw.split(/\r?\n/);
    const seenTopKeys = new Map();
    let inBlockScalar = false;
    let blockScalarIndent = -1;
    let openQuote = null;
    let openQuoteLine = 1;
    let inJobsSection = false;
    let jobsHasEntry = false;

    for (let idx = 0; idx < lines.length; idx += 1) {
      const lineNum = idx + 1;
      const line = lines[idx];
      const trimmed = line.trim();

      if (inBlockScalar) {
        if (trimmed.length === 0) {
          continue;
        }
        const leadingSpaces = line.match(/^ */)[0].length;
        if (leadingSpaces > blockScalarIndent) {
          // 块标量内部也检查是否误引用已知失效提交 SHA（跳过注释行）
          if (!trimmed.startsWith('#')) {
            checkBrokenShaInText(line, file, lineNum, violations);
          }
          continue;
        }
        inBlockScalar = false;
        blockScalarIndent = -1;
      }

      if (/^ *\t/.test(line)) {
        violations.push({
          rule: 'workflows',
          file,
          line: lineNum,
          message: 'YAML 缩进包含 Tab 字符（YAML 规范禁止使用 Tab 缩进）',
          fix: '将该行前导 Tab 替换为空格缩进（通常为 2 个空格）。',
        });
      }

      if (openQuote !== null) {
        openQuote = scanQuotedScalarBalance(line, openQuote);
        continue;
      }

      if (trimmed.length === 0 || trimmed.startsWith('#')) {
        continue;
      }

      const codeLine = stripYamlInlineComment(line);
      const codeTrimmed = codeLine.trim();
      if (codeTrimmed.length === 0) {
        continue;
      }

      if (codeTrimmed === '---' || codeTrimmed === '...') {
        continue;
      }

      const leadingSpaces = line.match(/^ */)[0].length;

      // 顶层键合法性与重复键检查
      if (leadingSpaces === 0) {
        inJobsSection = false;
        const topMatch = codeLine.match(/^(['"]?)([A-Za-z0-9_.-]+)\1\s*:(?:\s|$)/);
        if (!topMatch) {
          violations.push({
            rule: 'workflows',
            file,
            line: lineNum,
            message: `顶层 YAML 语法无效：${codeTrimmed}`,
            fix: '顶层语句必须是合法的 `key:` 映射项（如 name / on / permissions / concurrency / env / jobs）。',
          });
        } else {
          const keyName = topMatch[2];
          if (seenTopKeys.has(keyName)) {
            violations.push({
              rule: 'workflows',
              file,
              line: lineNum,
              message: `顶层 YAML 存在重复键 "${keyName}"（首次定义于第 ${seenTopKeys.get(keyName)} 行）`,
              fix: `合并或删除重复的顶层 "${keyName}" 定义，避免后者静默覆盖前者。`,
            });
          } else {
            seenTopKeys.set(keyName, lineNum);
          }
          if (keyName === 'jobs') {
            inJobsSection = true;
          }
        }
      } else if (inJobsSection) {
        if (/^\s+[A-Za-z0-9_-]+\s*:/.test(codeLine)) {
          jobsHasEntry = true;
        }
      }

      // 检测是否进入块标量（| / > / |- / >- 等）
      if (/(?::|^-)\s+[|>](?:[+-][1-9]?|[1-9][+-]?)?$/.test(codeTrimmed)) {
        inBlockScalar = true;
        blockScalarIndent = leadingSpaces;
        continue;
      }

      // 检查以引号开头的标量是否闭合（跨行引号会追踪到文件尾）
      const unclosed = detectScalarValueQuoteStart(codeLine);
      if (unclosed !== null) {
        openQuote = unclosed;
        openQuoteLine = lineNum;
      }

      // 检查 uses: 动作引用规范
      const usesMatch = codeLine.match(/^\s*(?:-\s+)?uses\s*:\s*(.*)$/);
      if (usesMatch) {
        const reportedBroken = validateUsesDirective(usesMatch[1].trim(), file, lineNum, violations);
        if (!reportedBroken) {
          checkBrokenShaInText(codeLine, file, lineNum, violations);
        }
      } else {
        checkBrokenShaInText(codeLine, file, lineNum, violations);
      }
    }

    if (openQuote !== null) {
      violations.push({
        rule: 'workflows',
        file,
        line: openQuoteLine,
        message: `YAML 字符串引号（${openQuote}）未闭合`,
        fix: `检查第 ${openQuoteLine} 行起始的引号标量并补全匹配的闭合引号。`,
      });
    }

    if (!seenTopKeys.has('on')) {
      violations.push({
        rule: 'workflows',
        file,
        line: 1,
        message: '工作流缺少顶层触发器定义 "on:"',
        fix: '在工作流顶层声明有效的 `on:`（或 `"on":`）触发器配置。',
      });
    }

    if (!seenTopKeys.has('jobs')) {
      violations.push({
        rule: 'workflows',
        file,
        line: 1,
        message: '工作流缺少顶层任务定义 "jobs:"',
        fix: '在工作流顶层声明 `jobs:` 并定义至少一个 job。',
      });
    } else if (!jobsHasEntry) {
      violations.push({
        rule: 'workflows',
        file,
        line: seenTopKeys.get('jobs'),
        message: '工作流 "jobs:" 下未定义任何有效 job',
        fix: '在 `jobs:` 下添加至少一个缩进的 job 定义。',
      });
    }
  }

  return violations;
}

function checkBrokenShaInText(text, file, lineNum, violations) {
  const lower = text.toLowerCase();
  for (const [brokenSha, reason] of KNOWN_BROKEN_ACTION_SHAS.entries()) {
    if (lower.includes(brokenSha)) {
      violations.push({
        rule: 'workflows',
        file,
        line: lineNum,
        message: `包含已知失效提交 SHA ${brokenSha}：${reason}`,
        fix: `移除失效提交 SHA ${brokenSha}，替换为经过验证的有效 40 位提交 SHA 或主版本标签。`,
      });
      return true;
    }
  }
  return false;
}

function validateUsesDirective(rawValue, file, lineNum, violations) {
  if (!rawValue) {
    violations.push({
      rule: 'workflows',
      file,
      line: lineNum,
      message: '`uses:` 值为空',
      fix: '提供完整的 Action 引用（例如 `actions/checkout@v4` 或 `owner/repo@<40-hex-sha>`）。',
    });
    return false;
  }

  let value = rawValue;
  if (
    (value.startsWith('"') && value.endsWith('"') && value.length >= 2) ||
    (value.startsWith("'") && value.endsWith("'") && value.length >= 2)
  ) {
    value = value.slice(1, -1).trim();
  }

  if (value.startsWith('./') || value.startsWith('docker://')) {
    return false;
  }

  const atIndex = value.indexOf('@');
  if (atIndex <= 0 || atIndex === value.length - 1) {
    violations.push({
      rule: 'workflows',
      file,
      line: lineNum,
      message: `Action 引用 "${value}" 缺少 @<ref> 版本或提交 SHA 锁定`,
      fix: '使用 `owner/repo@<tag>` 或 `owner/repo@<40-hex-sha>` 显式锁定 Action 版本。',
    });
    return false;
  }

  const actionPath = value.slice(0, atIndex);
  const ref = value.slice(atIndex + 1);

  if (!/^[A-Za-z0-9_.-]+\/[A-Za-z0-9_.-]+(?:\/[A-Za-z0-9_.-]+)*$/.test(actionPath)) {
    violations.push({
      rule: 'workflows',
      file,
      line: lineNum,
      message: `Action 路径 "${actionPath}" 格式不合法`,
      fix: '请使用标准的 `owner/repo` 或 `owner/repo/subpath` 格式。',
    });
  }

  const refLower = ref.toLowerCase();
  if (KNOWN_BROKEN_ACTION_SHAS.has(refLower)) {
    violations.push({
      rule: 'workflows',
      file,
      line: lineNum,
      message: `Action "${actionPath}" 引用了已知失效提交 SHA ${ref}：${KNOWN_BROKEN_ACTION_SHAS.get(refLower)}`,
      fix: '将失效 SHA 替换为该 Action 仓库中真实存在的 40 位小写十六进制提交 SHA。',
    });
    return true;
  }

  if (!/^[A-Za-z0-9._/-]+$/.test(ref)) {
    violations.push({
      rule: 'workflows',
      file,
      line: lineNum,
      message: `Action "${actionPath}" 的引用 "${ref}" 包含非法字符`,
      fix: '确保 `@` 后为合法的标签名、分支名或 40 位小写十六进制 SHA。',
    });
    return false;
  }

  if (PURE_HEX_RE.test(ref) && ref.length >= 7) {
    if (!FULL_LOWER_SHA1_RE.test(ref)) {
      const detail =
        ref.length === 40
          ? '包含大写十六进制字符，必须统一为 40 位小写 hex'
          : `长度为 ${ref.length} 位（必须为完整 40 位小写十六进制 SHA）`;
      violations.push({
        rule: 'workflows',
        file,
        line: lineNum,
        message: `SHA 锁定的 Action "${value}" 格式不规范：${detail}`,
        fix: `将 "${ref}" 修正为完整的 40 位小写十六进制 Git commit SHA（^[0-9a-f]{40}$）。`,
      });
    }
    return false;
  }

  // 捕获疑似拼错的 40 位 SHA（例如将 0 误写为 g/z 等非十六进制字符）
  if (ref.length >= 35 && /^[0-9a-fA-F]{6,}[0-9A-Za-z]+$/.test(ref)) {
    violations.push({
      rule: 'workflows',
      file,
      line: lineNum,
      message: `Action "${value}" 的 SHA 引用 "${ref}" 包含非十六进制字符或长度异常`,
      fix: '核对完整 40 位小写十六进制提交 SHA（仅允许 0-9 与 a-f）。',
    });
  }

  return false;
}

/**
 * 2. 运行时锁文件元数据完整性校验
 */
const RUNTIME_LOCK_SPECS = [
  {
    relFile: 'runtime/runtime-lock.json',
    platform: null,
    tagRegex: /^runtime-[a-z0-9][a-z0-9._-]*$/,
    extraRequiredStrings: [],
    artifacts: {
      baseRootfs: 'base-arm64.gbag',
      engineInit: 'engine-init.gbag',
    },
  },
  {
    relFile: 'runtime/ios-runtime-lock.json',
    platform: 'ios',
    tagRegex: /^ios-runtime-[a-z0-9][a-z0-9._-]*$/,
    extraRequiredStrings: ['alpineVersion'],
    artifacts: {
      baseRootfs: 'ios-alpine-arm64.gbag',
      engineInit: 'ios-engine-init.gbag',
    },
  },
];

function findJsonKeyLine(raw, key, afterLine = 1) {
  const lines = raw.split(/\r?\n/);
  const re = new RegExp(`"${escapeRegExp(key)}"\\s*:`);
  for (let i = Math.max(0, afterLine - 1); i < lines.length; i += 1) {
    if (re.test(lines[i])) {
      return i + 1;
    }
  }
  return 1;
}

export function checkRuntimeLocks(rootDir = ROOT_DIR) {
  const violations = [];

  for (const spec of RUNTIME_LOCK_SPECS) {
    const absFile = path.join(rootDir, spec.relFile);
    const file = spec.relFile;

    if (!fs.existsSync(absFile)) {
      violations.push({
        rule: 'runtime-locks',
        file,
        line: 1,
        message: `缺少运行时锁文件 ${file}`,
        fix: `恢复或重新生成 ${file} 并提交合法的运行时元数据。`,
      });
      continue;
    }

    const raw = fs.readFileSync(absFile, 'utf8');
    let lock;
    try {
      lock = JSON.parse(raw);
    } catch (err) {
      const msg = err instanceof Error ? err.message : String(err);
      violations.push({
        rule: 'runtime-locks',
        file,
        line: 1,
        message: `JSON 解析失败：${msg}`,
        fix: `修复 ${file} 中的 JSON 语法错误并重新校验。`,
      });
      continue;
    }

    if (!lock || typeof lock !== 'object' || Array.isArray(lock)) {
      violations.push({
        rule: 'runtime-locks',
        file,
        line: 1,
        message: '运行时锁文件根节点必须是 JSON 对象',
        fix: `确保 ${file} 顶层为包含 schemaVersion、artifacts 等字段的 JSON 对象。`,
      });
      continue;
    }

    // schemaVersion
    if (!Number.isInteger(lock.schemaVersion) || lock.schemaVersion < 1) {
      violations.push({
        rule: 'runtime-locks',
        file,
        line: findJsonKeyLine(raw, 'schemaVersion'),
        message: `必填字段 "schemaVersion" 缺失或非法（当前值：${JSON.stringify(lock.schemaVersion)}）`,
        fix: '将 "schemaVersion" 设置为正整数（当前契约为 4）。',
      });
    }

    // platform (iOS 专属)
    if (spec.platform !== null && lock.platform !== spec.platform) {
      violations.push({
        rule: 'runtime-locks',
        file,
        line: findJsonKeyLine(raw, 'platform'),
        message: `必填字段 "platform" 必须为 "${spec.platform}"（当前值：${JSON.stringify(lock.platform)}）`,
        fix: `在 ${file} 中设置 "platform": "${spec.platform}"。`,
      });
    }

    // 基础必填字符串字段
    const requiredStrings = [
      'arch',
      'runtimeTag',
      'githubRepo',
      'containerVersion',
      'nodeVersion',
      'dshVersion',
      'dshSpec',
      'engineInstallPolicy',
      ...spec.extraRequiredStrings,
    ];

    for (const key of requiredStrings) {
      if (typeof lock[key] !== 'string' || lock[key].trim().length === 0) {
        violations.push({
          rule: 'runtime-locks',
          file,
          line: findJsonKeyLine(raw, key),
          message: `必填字段 "${key}" 缺失或不是非空字符串`,
          fix: `在 ${file} 中补全非空字符串字段 "${key}"。`,
        });
      }
    }

    if (typeof lock.runtimeTag === 'string' && lock.runtimeTag.trim() && !spec.tagRegex.test(lock.runtimeTag)) {
      violations.push({
        rule: 'runtime-locks',
        file,
        line: findJsonKeyLine(raw, 'runtimeTag'),
        message: `字段 "runtimeTag" 格式不规范："${lock.runtimeTag}"`,
        fix: `使用符合 ${spec.tagRegex} 规范的不可变运行时标签。`,
      });
    }

    if (typeof lock.githubRepo === 'string' && lock.githubRepo.trim() && !/^[^/\s]+\/[^/\s]+$/.test(lock.githubRepo)) {
      violations.push({
        rule: 'runtime-locks',
        file,
        line: findJsonKeyLine(raw, 'githubRepo'),
        message: `字段 "githubRepo" 格式不合法："${lock.githubRepo}"`,
        fix: '使用 "owner/repo" 格式（例如 "moduqishi/grassbag"）。',
      });
    }

    if (typeof lock.nodeVersion === 'string' && lock.nodeVersion.trim() && !SEMVER_CORE_RE.test(lock.nodeVersion)) {
      violations.push({
        rule: 'runtime-locks',
        file,
        line: findJsonKeyLine(raw, 'nodeVersion'),
        message: `字段 "nodeVersion" 必须为精确语义版本号（X.Y.Z），当前值："${lock.nodeVersion}"`,
        fix: '填入精确的 Node.js 版本号（例如 "24.22.3"）。',
      });
    }

    if (
      spec.extraRequiredStrings.includes('alpineVersion') &&
      typeof lock.alpineVersion === 'string' &&
      lock.alpineVersion.trim() &&
      !SEMVER_CORE_RE.test(lock.alpineVersion)
    ) {
      violations.push({
        rule: 'runtime-locks',
        file,
        line: findJsonKeyLine(raw, 'alpineVersion'),
        message: `字段 "alpineVersion" 必须为精确语义版本号（X.Y.Z），当前值："${lock.alpineVersion}"`,
        fix: '填入精确的 Alpine 版本号（例如 "3.21.3"）。',
      });
    }

    if (typeof lock.dshVersion === 'string' && lock.dshVersion.trim()) {
      if (!SEMVER_PRERELEASE_RE.test(lock.dshVersion)) {
        violations.push({
          rule: 'runtime-locks',
          file,
          line: findJsonKeyLine(raw, 'dshVersion'),
          message: `字段 "dshVersion" 格式不合法："${lock.dshVersion}"`,
          fix: '填入精确的 DSH 版本号（例如 "0.3.0-rc.2"）。',
        });
      } else if (typeof lock.dshSpec === 'string' && lock.dshSpec.trim()) {
        const expectedSpec = `@deepseek-ai/dsh@${lock.dshVersion}`;
        if (lock.dshSpec !== expectedSpec) {
          violations.push({
            rule: 'runtime-locks',
            file,
            line: findJsonKeyLine(raw, 'dshSpec'),
            message: `字段 "dshSpec"（"${lock.dshSpec}"）与 "dshVersion" 推导值（"${expectedSpec}"）不一致`,
            fix: `同步更新 "dshSpec" 为 "${expectedSpec}"。`,
          });
        }
      }
    }

    if (
      typeof lock.engineInstallPolicy === 'string' &&
      lock.engineInstallPolicy.trim() &&
      lock.engineInstallPolicy !== 'fresh-only'
    ) {
      violations.push({
        rule: 'runtime-locks',
        file,
        line: findJsonKeyLine(raw, 'engineInstallPolicy'),
        message: `字段 "engineInstallPolicy" 值不受支持："${lock.engineInstallPolicy}"`,
        fix: '当前仅允许 "fresh-only"，请勿随意更改引擎安装策略。',
      });
    }

    if (
      !Array.isArray(lock.mirrorPrefixes) ||
      lock.mirrorPrefixes.length === 0 ||
      !lock.mirrorPrefixes.every((item) => typeof item === 'string' && item.startsWith('https://'))
    ) {
      violations.push({
        rule: 'runtime-locks',
        file,
        line: findJsonKeyLine(raw, 'mirrorPrefixes'),
        message: '必填字段 "mirrorPrefixes" 必须是非空的 https:// 镜像前缀字符串数组',
        fix: '提供至少一个有效的 https:// 镜像前缀数组。',
      });
    }

    // artifacts 校验
    if (!lock.artifacts || typeof lock.artifacts !== 'object' || Array.isArray(lock.artifacts)) {
      violations.push({
        rule: 'runtime-locks',
        file,
        line: findJsonKeyLine(raw, 'artifacts'),
        message: '必填字段 "artifacts" 缺失或不是对象',
        fix: '在锁文件中声明包含 baseRootfs 与 engineInit 的 "artifacts" 对象。',
      });
      continue;
    }

    const artifactsLine = findJsonKeyLine(raw, 'artifacts');
    for (const [artifactKey, expectedFilename] of Object.entries(spec.artifacts)) {
      const record = lock.artifacts[artifactKey];
      const sectionLine = findJsonKeyLine(raw, artifactKey, artifactsLine);

      if (!record || typeof record !== 'object' || Array.isArray(record)) {
        violations.push({
          rule: 'runtime-locks',
          file,
          line: sectionLine,
          message: `artifacts.${artifactKey} 缺失或不是对象`,
          fix: `在 artifacts 中补充 "${artifactKey}"（含 filename、sha256、bytes）。`,
        });
        continue;
      }

      if (record.filename !== expectedFilename) {
        violations.push({
          rule: 'runtime-locks',
          file,
          line: findJsonKeyLine(raw, 'filename', sectionLine),
          message: `artifacts.${artifactKey}.filename 必须为 "${expectedFilename}"（当前值：${JSON.stringify(record.filename)}）`,
          fix: `将 artifacts.${artifactKey}.filename 设为 "${expectedFilename}"。`,
        });
      }

      const shaLine = findJsonKeyLine(raw, 'sha256', sectionLine);
      const isPlaceholder = typeof record.sha256 === 'string' && SHA256_PLACEHOLDER_RE.test(record.sha256.trim());
      if (typeof record.sha256 !== 'string' || record.sha256.trim().length === 0) {
        violations.push({
          rule: 'runtime-locks',
          file,
          line: shaLine,
          message: `artifacts.${artifactKey}.sha256 缺失或为空`,
          fix: '填入 64 位小写十六进制 SHA-256 校验值（或明确占位符）。',
        });
      } else if (!isPlaceholder && !SHA256_HEX_RE.test(record.sha256)) {
        violations.push({
          rule: 'runtime-locks',
          file,
          line: shaLine,
          message: `artifacts.${artifactKey}.sha256 格式不合法："${record.sha256}"（必须为 64 位小写十六进制）`,
          fix: '使用 sha256sum/shasum -a 256 生成 64 位小写 hex 并写入锁文件。',
        });
      }

      const bytesLine = findJsonKeyLine(raw, 'bytes', sectionLine);
      const minBytes = isPlaceholder ? 0 : 1;
      if (
        !Number.isInteger(record.bytes) ||
        record.bytes < minBytes ||
        record.bytes > MAX_RUNTIME_ARTIFACT_BYTES
      ) {
        violations.push({
          rule: 'runtime-locks',
          file,
          line: bytesLine,
          message: `artifacts.${artifactKey}.bytes 缺失或超出合法范围（当前值：${JSON.stringify(record.bytes)}）`,
          fix: `填入准确的文件字节数整数（${minBytes}..${MAX_RUNTIME_ARTIFACT_BYTES}）。`,
        });
      }
    }
  }

  return violations;
}

/**
 * 3. Android / iOS / macOS 运行时打包脚本与 packages/dsh-gbridge 核心资产同步守卫
 */
function stripShellComments(source) {
  return source
    .split(/\r?\n/)
    .map((line) => (line.trim().startsWith('#') ? '' : line))
    .join('\n');
}

function collectShellStagedGbridgeAssets(scriptSource) {
  const code = stripShellComments(scriptSource);
  const assets = new Set();

  // 直接路径引用：packages/dsh-gbridge/<asset>
  const directRe = /packages\/dsh-gbridge\/([A-Za-z0-9._-]+)/g;
  let match;
  while ((match = directRe.exec(code)) !== null) {
    if (!match[1].startsWith('$')) {
      assets.add(match[1]);
    }
  }

  // 循环遍历引用：for <var> in a b c; do ... packages/dsh-gbridge/$<var> ... done
  const forLoopRe = /\bfor\s+([A-Za-z_][A-Za-z0-9_]*)\s+in\s+([^;\n]+);\s*do([\s\S]*?)\bdone\b/g;
  while ((match = forLoopRe.exec(code)) !== null) {
    const varName = match[1];
    const itemsRaw = match[2];
    const body = match[3];
    const refRe = new RegExp(`packages/dsh-gbridge/(?:\\$${varName}|\\$\\{${varName}\\})`);
    if (refRe.test(body)) {
      for (const token of itemsRaw.trim().split(/\s+/)) {
        const cleaned = token.replace(/^['"]|['"]$/g, '');
        if (cleaned) assets.add(cleaned);
      }
    }
  }

  // 脚本直接生成的 cordis.patch.yml（如 Android 打包脚本写入 $BRIDGE_STAGE/cordis.patch.yml）
  if (/>\s*["']?\$BRIDGE_STAGE\/cordis\.patch\.yml["']?/.test(code)) {
    assets.add('cordis.patch.yml');
  }

  return assets;
}

function collectMacOsStagedGbridgeAssets(scriptSource) {
  const code = stripShellComments(scriptSource);
  const assets = new Set();

  // 收集指向 packages/dsh-gbridge 的源目录变量（如 SRC_DIR="${SRCROOT}/../../packages/dsh-gbridge"）
  const srcDirVars = new Set();
  const assignRe = /\b([A-Za-z_][A-Za-z0-9_]*)=["']?[^;\n]*packages\/dsh-gbridge["']?/g;
  let match;
  while ((match = assignRe.exec(code)) !== null) {
    srcDirVars.add(match[1]);
  }

  const prefixAlternatives = ['packages/dsh-gbridge'];
  for (const varName of srcDirVars) {
    prefixAlternatives.push(`\\$\\{${varName}\\}`, `\\$${varName}`);
  }
  const srcPrefixPattern = `(?:${prefixAlternatives.join('|')})`;

  // 仅识别真实复制语句（cp / rsync / tar）中的直接资产路径，避免将 [ ! -f "${SRC_DIR}/lib/index.js" ] 误判为已拷贝 lib
  const copyDirectRe = new RegExp(
    `\\b(?:cp|rsync|tar)\\b[^\\n]*${srcPrefixPattern}\\/([A-Za-z0-9._-]+)`,
    'g',
  );
  while ((match = copyDirectRe.exec(code)) !== null) {
    if (!match[1].startsWith('$')) {
      assets.add(match[1]);
    }
  }

  // 循环遍历复制：for <var> in a b c; do ... cp ... ${SRC_DIR}/${<var>} ... done
  const forLoopRe = /\bfor\s+([A-Za-z_][A-Za-z0-9_]*)\s+in\s+([^;\n]+);\s*do([\s\S]*?)\bdone\b/g;
  while ((match = forLoopRe.exec(code)) !== null) {
    const varName = match[1];
    const itemsRaw = match[2];
    const body = match[3];
    const refRe = new RegExp(
      `\\b(?:cp|rsync|tar)\\b[^\\n]*${srcPrefixPattern}\\/(?:\\$${varName}|\\$\\{${varName}\\})`,
    );
    if (refRe.test(body)) {
      for (const token of itemsRaw.trim().split(/\s+/)) {
        const cleaned = token.replace(/^['"]|['"]$/g, '');
        if (cleaned) assets.add(cleaned);
      }
    }
  }

  return assets;
}

function parseRequiredTarballEntries(packSource) {
  const declMatch = packSource.match(/REQUIRED_TARBALL_ENTRIES\s*=\s*\[([\s\S]*?)\]/);
  if (!declMatch) return null;

  const entries = [];
  const startOffset = declMatch.index;
  const body = declMatch[1];
  const entryRe = /(['"])([^'"]+)\1/g;
  let match;
  while ((match = entryRe.exec(body)) !== null) {
    entries.push({
      value: match[2],
      line: lineNumberAtOffset(packSource, startOffset + match.index),
    });
  }
  return {
    line: lineNumberAtOffset(packSource, startOffset),
    entries,
  };
}

export function checkGbridgeAssetSync(rootDir = ROOT_DIR) {
  const violations = [];
  const gbridgeDir = path.join(rootDir, 'packages', 'dsh-gbridge');
  const androidScriptPath = path.join(rootDir, 'runtime', 'scripts', 'build-runtime-bundle.sh');
  const iosScriptPath = path.join(rootDir, 'runtime', 'scripts', 'build-ios-runtime-bundle.sh');
  const macosScriptPath = path.join(rootDir, 'app', 'macos', 'Scripts', 'embed_dsh_gbridge.sh');
  const packScriptPath = path.join(rootDir, 'scripts', 'pack_gbridge_plugin.mjs');

  if (!fs.existsSync(gbridgeDir) || !fs.statSync(gbridgeDir).isDirectory()) {
    violations.push({
      rule: 'gbridge-assets',
      file: 'packages/dsh-gbridge',
      line: 1,
      message: '缺少 packages/dsh-gbridge 目录',
      fix: '确认 packages/dsh-gbridge 包目录存在且完整。',
    });
    return violations;
  }

  // 确认核心资产存在于 packages/dsh-gbridge，并自动纳入新出现的非测试顶层目录
  const existingCoreAssets = [];
  const seenAssets = new Set();

  for (const asset of CORE_GBRIDGE_ASSETS) {
    const absAsset = path.join(gbridgeDir, asset);
    if (!fs.existsSync(absAsset)) {
      violations.push({
        rule: 'gbridge-assets',
        file: `packages/dsh-gbridge/${asset}`,
        line: 1,
        message: `packages/dsh-gbridge 缺少核心运行时资产 "${asset}"`,
        fix: `确认核心资产 packages/dsh-gbridge/${asset} 未被误删。`,
      });
    } else {
      existingCoreAssets.push({
        name: asset,
        isDir: fs.statSync(absAsset).isDirectory(),
      });
      seenAssets.add(asset);
    }
  }

  for (const entry of fs.readdirSync(gbridgeDir, { withFileTypes: true })) {
    if (entry.name.startsWith('.') || seenAssets.has(entry.name)) continue;
    if (entry.isDirectory() && !NON_RUNTIME_GBRIDGE_DIRS.has(entry.name)) {
      existingCoreAssets.push({ name: entry.name, isDir: true });
      seenAssets.add(entry.name);
    }
  }

  // 3a. 校验 Android 运行时打包脚本
  if (!fs.existsSync(androidScriptPath)) {
    violations.push({
      rule: 'gbridge-assets',
      file: 'runtime/scripts/build-runtime-bundle.sh',
      line: 1,
      message: '缺少 Android 运行时打包脚本 runtime/scripts/build-runtime-bundle.sh',
      fix: '恢复 runtime/scripts/build-runtime-bundle.sh。',
    });
  } else {
    const androidSrc = fs.readFileSync(androidScriptPath, 'utf8');
    const staged = collectShellStagedGbridgeAssets(androidSrc);
    const bridgeLine = Math.max(
      1,
      lineNumberAtOffset(androidSrc, Math.max(0, androidSrc.indexOf('BRIDGE_STAGE'))),
    );
    for (const asset of existingCoreAssets) {
      if (!staged.has(asset.name)) {
        violations.push({
          rule: 'gbridge-assets',
          file: 'runtime/scripts/build-runtime-bundle.sh',
          line: bridgeLine,
          message: `Android 打包脚本未显式纳入 packages/dsh-gbridge 核心资产 "${asset.name}"`,
          fix: `在 runtime/scripts/build-runtime-bundle.sh 的 BRIDGE_STAGE 复制逻辑中显式加入 "$ROOT_DIR/packages/dsh-gbridge/${asset.name}"。`,
        });
      }
    }
  }

  // 3b. 校验 iOS 运行时打包脚本（资产同步 + *.test.mjs 显式排除）
  if (!fs.existsSync(iosScriptPath)) {
    violations.push({
      rule: 'gbridge-assets',
      file: 'runtime/scripts/build-ios-runtime-bundle.sh',
      line: 1,
      message: '缺少 iOS 运行时打包脚本 runtime/scripts/build-ios-runtime-bundle.sh',
      fix: '恢复 runtime/scripts/build-ios-runtime-bundle.sh。',
    });
  } else {
    const iosSrc = fs.readFileSync(iosScriptPath, 'utf8');
    const iosCode = stripShellComments(iosSrc);
    const staged = collectShellStagedGbridgeAssets(iosSrc);
    const bridgeLine = Math.max(
      1,
      lineNumberAtOffset(iosSrc, Math.max(0, iosSrc.indexOf('BRIDGE_STAGE'))),
    );
    for (const asset of existingCoreAssets) {
      if (!staged.has(asset.name)) {
        violations.push({
          rule: 'gbridge-assets',
          file: 'runtime/scripts/build-ios-runtime-bundle.sh',
          line: bridgeLine,
          message: `iOS 打包脚本未显式纳入 packages/dsh-gbridge 核心资产 "${asset.name}"`,
          fix: `在 runtime/scripts/build-ios-runtime-bundle.sh 的 BRIDGE_STAGE 复制与校验逻辑中显式加入 "${asset.name}"。`,
        });
      }
    }

    const shimsLine = Math.max(
      1,
      lineNumberAtOffset(iosSrc, Math.max(0, iosSrc.indexOf('ios-shims.gbag'))),
    );
    const hasTarExcludeTests = /\btar\b[^\n]*--exclude(?:=|\s+)['"]?\*\.test\.mjs['"]?/.test(iosCode);
    if (!hasTarExcludeTests) {
      violations.push({
        rule: 'gbridge-assets',
        file: 'runtime/scripts/build-ios-runtime-bundle.sh',
        line: shimsLine,
        message: 'iOS 运行时打包脚本打包 ios-shims.gbag 时未显式通过 tar --exclude 排除 *.test.mjs',
        fix: "在打包 ios-shims.gbag 的 tar 命令中添加 `--exclude='*.test.mjs'`，并在复制阶段跳过 `*.test.mjs`。",
      });
    }

    const blindCopyMatch = iosCode.match(/\bcp\b[^\n]*runtime\/shims\/ios\/\*\.mjs/);
    if (blindCopyMatch) {
      violations.push({
        rule: 'gbridge-assets',
        file: 'runtime/scripts/build-ios-runtime-bundle.sh',
        line: lineNumberAtOffset(iosCode, blindCopyMatch.index),
        message: 'iOS 运行时打包脚本直接通配符复制 runtime/shims/ios/*.mjs，可能将 *.test.mjs 混入产物',
        fix: '改用循环遍历并显式跳过 `*.test.mjs`（例如 `[[ "$(basename "$shim_file")" == *.test.mjs ]] && continue`）。',
      });
    }
  }

  // 3c. 校验 macOS 打包脚本（资产同步 + *.test.mjs 排除 + SKILL.md 校验 + Release/CI 非零退出）
  if (!fs.existsSync(macosScriptPath)) {
    violations.push({
      rule: 'gbridge-assets',
      file: 'app/macos/Scripts/embed_dsh_gbridge.sh',
      line: 1,
      message: '缺少 macOS 运行时嵌入脚本 app/macos/Scripts/embed_dsh_gbridge.sh',
      fix: '恢复 app/macos/Scripts/embed_dsh_gbridge.sh。',
    });
  } else {
    const macosSrc = fs.readFileSync(macosScriptPath, 'utf8');
    const macosCode = stripShellComments(macosSrc);
    const staged = collectMacOsStagedGbridgeAssets(macosSrc);
    const dstLine = Math.max(
      1,
      lineNumberAtOffset(macosSrc, Math.max(0, macosSrc.indexOf('DST_DIR'))),
    );
    for (const asset of existingCoreAssets) {
      if (!staged.has(asset.name)) {
        violations.push({
          rule: 'gbridge-assets',
          file: 'app/macos/Scripts/embed_dsh_gbridge.sh',
          line: dstLine,
          message: `macOS 打包脚本未显式纳入 packages/dsh-gbridge 核心资产 "${asset.name}"`,
          fix: `在 app/macos/Scripts/embed_dsh_gbridge.sh 的清理与复制逻辑中显式加入 "${asset.name}"。`,
        });
      }
    }

    const hasExcludeTests =
      /\bfind\b[^\n]*-name\s+['"]?\*\.test\.mjs['"]?[^\n]*-delete/.test(macosCode) ||
      /\b(?:tar|rsync)\b[^\n]*--exclude(?:=|\s+)['"]?\*\.test\.mjs['"]?/.test(macosCode);
    if (!hasExcludeTests) {
      violations.push({
        rule: 'gbridge-assets',
        file: 'app/macos/Scripts/embed_dsh_gbridge.sh',
        line: dstLine,
        message: 'macOS 打包脚本未显式排除 *.test.mjs 测试文件',
        fix: '在 app/macos/Scripts/embed_dsh_gbridge.sh 中添加 `find "${DST_DIR}" -type f -name "*.test.mjs" -delete`（或等效排除规则）。',
      });
    }

    if (!/skills\/grassbag-miniapp-builder\/SKILL\.md/.test(macosCode)) {
      violations.push({
        rule: 'gbridge-assets',
        file: 'app/macos/Scripts/embed_dsh_gbridge.sh',
        line: dstLine,
        message: 'macOS 打包脚本未校验 skills/grassbag-miniapp-builder/SKILL.md 存在性',
        fix: '在 app/macos/Scripts/embed_dsh_gbridge.sh 拷贝完成后校验 `${DST_DIR}/skills/grassbag-miniapp-builder/SKILL.md` 存在并在缺失时 `exit 1`。',
      });
    }

    const hasReleaseCiFailFast =
      /\bCONFIGURATION\b/.test(macosCode) &&
      /\bCI\b/.test(macosCode) &&
      /\bexit\s+1\b/.test(macosCode);
    if (!hasReleaseCiFailFast) {
      const libCheckLine = Math.max(
        1,
        lineNumberAtOffset(macosSrc, Math.max(0, macosSrc.indexOf('lib/index.js'))),
      );
      violations.push({
        rule: 'gbridge-assets',
        file: 'app/macos/Scripts/embed_dsh_gbridge.sh',
        line: libCheckLine,
        message: 'macOS 打包脚本在 Release/CI 场景缺少 lib/index.js 时未显式非零退出',
        fix: '在缺少 `${SRC_DIR}/lib/index.js` 时判断 `CONFIGURATION == "Release"` 或 `CI == "true"` 并以 `exit 1` 失败退出。',
      });
    }
  }

  // 3d. 校验 scripts/pack_gbridge_plugin.mjs
  if (!fs.existsSync(packScriptPath)) {
    violations.push({
      rule: 'gbridge-assets',
      file: 'scripts/pack_gbridge_plugin.mjs',
      line: 1,
      message: '缺少插件打包脚本 scripts/pack_gbridge_plugin.mjs',
      fix: '恢复 scripts/pack_gbridge_plugin.mjs。',
    });
  } else {
    const packSrc = fs.readFileSync(packScriptPath, 'utf8');
    const parsed = parseRequiredTarballEntries(packSrc);
    if (!parsed || parsed.entries.length === 0) {
      violations.push({
        rule: 'gbridge-assets',
        file: 'scripts/pack_gbridge_plugin.mjs',
        line: 1,
        message: 'scripts/pack_gbridge_plugin.mjs 缺少非空的 REQUIRED_TARBALL_ENTRIES 资产校验清单',
        fix: '定义并导出 REQUIRED_TARBALL_ENTRIES，列出必须包含的核心包文件。',
      });
    } else {
      const entryValues = parsed.entries.map((item) => item.value);
      for (const asset of existingCoreAssets) {
        const covered = asset.isDir
          ? entryValues.some((e) => e.startsWith(`package/${asset.name}/`))
          : entryValues.includes(`package/${asset.name}`);
        if (!covered) {
          violations.push({
            rule: 'gbridge-assets',
            file: 'scripts/pack_gbridge_plugin.mjs',
            line: parsed.line,
            message: `REQUIRED_TARBALL_ENTRIES 未校验 packages/dsh-gbridge 核心资产 "${asset.name}"`,
            fix: `在 scripts/pack_gbridge_plugin.mjs 的 REQUIRED_TARBALL_ENTRIES 中添加 "package/${asset.name}${asset.isDir ? '/...' : ''}" 条目。`,
          });
        }
      }

      for (const item of parsed.entries) {
        if (!item.value.startsWith('package/')) continue;
        const relAsset = item.value.slice('package/'.length);
        const absAsset = path.join(gbridgeDir, relAsset);
        if (!fs.existsSync(absAsset)) {
          violations.push({
            rule: 'gbridge-assets',
            file: 'scripts/pack_gbridge_plugin.mjs',
            line: item.line,
            message: `REQUIRED_TARBALL_ENTRIES 引用了不存在的文件："${item.value}"`,
            fix: `同步修正 REQUIRED_TARBALL_ENTRIES 或恢复 packages/dsh-gbridge/${relAsset}。`,
          });
        }
      }
    }
  }

  return violations;
}

/**
 * 4. AndroidManifest.xml 安全基线守卫
 */
function maskXmlCommentsPreservingLines(xml) {
  return xml.replace(/<!--[\s\S]*?-->/g, (comment) => comment.replace(/[^\n]/g, ' '));
}

function getXmlAttr(attrsText, attrName) {
  const re = new RegExp(`\\b${escapeRegExp(attrName)}\\s*=\\s*(["'])([^"']*)\\1`);
  const match = attrsText.match(re);
  if (!match) return null;
  return {
    value: match[2],
    offset: match.index,
  };
}

function matchesAndroidComponent(componentName, shortClassName) {
  if (!componentName) return false;
  return (
    componentName === shortClassName ||
    componentName === `.${shortClassName}` ||
    componentName.endsWith(`.${shortClassName}`)
  );
}

export function checkAndroidManifestSecurity(rootDir = ROOT_DIR) {
  const violations = [];
  const file = 'app/android/app/src/main/AndroidManifest.xml';
  const manifestPath = path.join(rootDir, file);

  if (!fs.existsSync(manifestPath)) {
    violations.push({
      rule: 'android-manifest',
      file,
      line: 1,
      message: `缺少 Android Manifest 文件 ${file}`,
      fix: '确认 Android 工程清单文件位于 app/android/app/src/main/AndroidManifest.xml。',
    });
    return violations;
  }

  const raw = fs.readFileSync(manifestPath, 'utf8');
  const masked = maskXmlCommentsPreservingLines(raw);

  const receiverRe = /<receiver\b([^>]*?)(\/>|>([\s\S]*?)<\/receiver>)/g;
  const receivers = [];
  let match;
  while ((match = receiverRe.exec(masked)) !== null) {
    const attrsText = match[1];
    const nameAttr = getXmlAttr(attrsText, 'android:name');
    receivers.push({
      name: nameAttr ? nameAttr.value : null,
      attrsText,
      attrsOffset: match.index + '<receiver'.length,
      blockText: match[0],
      blockOffset: match.index,
      line: lineNumberAtOffset(masked, match.index),
    });
  }

  // 4a. GrassBagScheduleAlarmReceiver 必须声明且 android:exported="false"
  const alarmReceivers = receivers.filter((r) =>
    matchesAndroidComponent(r.name, 'GrassBagScheduleAlarmReceiver'),
  );
  if (alarmReceivers.length === 0) {
    violations.push({
      rule: 'android-manifest',
      file,
      line: 1,
      message: 'AndroidManifest.xml 缺少 GrassBagScheduleAlarmReceiver 声明',
      fix: '声明 `<receiver android:name=".GrassBagScheduleAlarmReceiver" android:enabled="true" android:exported="false" />`，确保定时闹钟广播接收器不对外暴露。',
    });
  } else {
    for (const receiver of alarmReceivers) {
      const exportedAttr = getXmlAttr(receiver.attrsText, 'android:exported');
      if (!exportedAttr || exportedAttr.value !== 'false') {
        const line = exportedAttr
          ? lineNumberAtOffset(masked, receiver.attrsOffset + exportedAttr.offset)
          : receiver.line;
        violations.push({
          rule: 'android-manifest',
          file,
          line,
          message: `GrassBagScheduleAlarmReceiver 必须显式配置 android:exported="false"（当前值：${exportedAttr ? `"${exportedAttr.value}"` : '未声明'}）`,
          fix: '在 GrassBagScheduleAlarmReceiver 上设置 `android:exported="false"`，防止外部应用伪造定时闹钟广播触发任务执行。',
        });
      }
    }
  }

  // 4b. GrassBagBootReceiver 不得包含 ACTION_NATIVE_SCHEDULE_ALARM 或 LOCKED_BOOT_COMPLETED
  const bootReceivers = receivers.filter((r) =>
    matchesAndroidComponent(r.name, 'GrassBagBootReceiver'),
  );
  if (bootReceivers.length === 0) {
    violations.push({
      rule: 'android-manifest',
      file,
      line: 1,
      message: 'AndroidManifest.xml 缺少 GrassBagBootReceiver 声明',
      fix: '确认 GrassBagBootReceiver 在 AndroidManifest.xml 中正确声明。',
    });
  } else {
    const forbiddenActions = [
      {
        token: 'ACTION_NATIVE_SCHEDULE_ALARM',
        reason: '定时闹钟动作必须隔离在非导出的 GrassBagScheduleAlarmReceiver 中，禁止挂在导出的 GrassBagBootReceiver 上',
      },
      {
        token: 'LOCKED_BOOT_COMPLETED',
        reason: '开机未解锁阶段不应唤醒常规存储依赖的 GrassBagBootReceiver，避免 Direct Boot 安全与崩溃回归',
      },
    ];

    for (const receiver of bootReceivers) {
      for (const forbidden of forbiddenActions) {
        const tokenRe = new RegExp(escapeRegExp(forbidden.token), 'g');
        let hit;
        while ((hit = tokenRe.exec(receiver.blockText)) !== null) {
          const line = lineNumberAtOffset(masked, receiver.blockOffset + hit.index);
          violations.push({
            rule: 'android-manifest',
            file,
            line,
            message: `GrassBagBootReceiver 包含禁止的广播动作 ${forbidden.token}：${forbidden.reason}`,
            fix: `从 GrassBagBootReceiver 的 intent-filter 中移除 ${forbidden.token}。`,
          });
        }
      }
    }
  }

  return violations;
}

/**
 * 5. 内核连接层架构边界守卫（Kernel Boundary Invariant Guard）
 *
 * 红线：围绕 DSH 深度优化但严禁在连接层之外硬耦合。
 * - 覆盖全 `app/lib/**`（包括 `ui`、`state`、`services`、`ui_adapter`、`data`、`theme`、`main.dart`
 *   及未来新增目录/文件，自动跳过 `app/lib/kernel/**`）
 *   及内核抽象契约文件（`agent_kernel_port.dart` / `kernel_models.dart`）：
 *   5a. 禁止直接 `import`/`export` 具体 DSH 适配器（`.../kernel/dsh/...`），仅极少数过渡入口与组合根允许显式登记；
 *   5b. 禁止在已解耦模块与任何新创建文件中引入 DSH/Cordis/Schemastery 私有协议字面量。
 */
export const KERNEL_BOUNDARY_SCAN_DIRS = [
  'app/lib/ui',
  'app/lib/state',
  'app/lib/services',
  'app/lib/ui_adapter',
  'app/lib/data',
  'app/lib/theme',
];

export const KERNEL_BOUNDARY_SCAN_FILES = [
  'app/lib/main.dart',
];

export const KERNEL_CONTRACT_FILES = [
  'app/lib/kernel/agent_kernel_port.dart',
  'app/lib/kernel/kernel_models.dart',
];

export const FORBIDDEN_KERNEL_PROTOCOL_LITERALS = [
  '@deepseek-ai/dsh',
  '%40deepseek-ai%2Fdsh',
  'llm-pi-ai',
  'llm-deepseek',
  'llm-deepseek-account',
  'llm-commandcode',
  'dsh-auth-',
  'gbridge-lan-auth-',
  'cordis_run',
  'mcp-manager',
  'modelOverrides',
  'agent-preset-registry',
  'agent-default-model',
  'bash-sandbox',
  'ui-settings-account',
  'ui-chat',
  'ui-conversation',
  'ui-theme',
  'session-log-deepseek',
  'subagent-model-selection-settings',
  'agent-loop',
  'customProviders',
  'THINKING_LEVELS',
  '~/.dsh/',
  // Hermes Gateway private protocol literals (must stay isolated inside app/lib/kernel/hermes/**)
  '/auth/native/authorize',
  '/auth/password-login',
  'hermes_session_pkce',
  'hermes-gateway-v1',
  'X-Hermes-Login-Id',
  'X-Hermes-Background',
  '~/.hermes/',
  'HERMES_DASHBOARD_SESSION_TOKEN',
];

/**
 * 极少数允许直接引用 `kernel/dsh/` 的过渡入口白名单（持续收紧，严禁扩增；
 * 仅限 DSH 历史兼容导出壳，任何文件均禁止直接导入 `kernel/hermes/*` 或其他具体内核实现）。
 */
export const LEGACY_KERNEL_DSH_IMPORT_ALLOWLIST = new Map([
  [
    'app/lib/state/dsh_catalog.dart',
    '兼容 re-export 壳（保持旧 `import dsh_catalog.dart` 零破坏，待三期退场）',
  ],
]);

/**
 * 尚未迁移的既有文件按字面量精确登记白名单（按文件+字面量收紧）。
 *
 * 历史里程碑（A7 清零）：经过 Phase 1–5 与 A7 终局收官，全仓 `app/lib/ui/**`、
 * `app/lib/state/**`、`app/lib/services/**` 与内核抽象契约文件已达成 100% 零
 * DSH/Cordis 私有协议字面量硬编码（`LEGACY_KERNEL_LITERAL_ALLOWLIST.size === 0`）；
 * 严禁向此表回填任何新条目。
 */
export const LEGACY_KERNEL_LITERAL_ALLOWLIST = new Map();

function walkDartFiles(absDir, out = []) {
  if (!fs.existsSync(absDir) || !fs.statSync(absDir).isDirectory()) {
    return out;
  }
  const entries = fs.readdirSync(absDir, { withFileTypes: true }).sort((a, b) =>
    a.name.localeCompare(b.name),
  );
  for (const entry of entries) {
    if (entry.name.startsWith('.')) continue;
    const absPath = path.join(absDir, entry.name);
    if (entry.isDirectory()) {
      walkDartFiles(absPath, out);
    } else if (entry.isFile() && entry.name.endsWith('.dart')) {
      out.push(absPath);
    }
  }
  return out;
}

function maskDartCommentsPreservingLines(source) {
  let out = '';
  let i = 0;
  let inSingle = false;
  let inDouble = false;
  let inTripleSingle = false;
  let inTripleDouble = false;

  while (i < source.length) {
    const ch = source[i];
    const next = source[i + 1];
    const tri = source.slice(i, i + 3);

    if (inTripleSingle) {
      if (tri === "'''") {
        out += tri;
        i += 3;
        inTripleSingle = false;
      } else if (ch === '\\' && i + 1 < source.length) {
        out += source.slice(i, i + 2);
        i += 2;
      } else {
        out += ch;
        i += 1;
      }
      continue;
    }
    if (inTripleDouble) {
      if (tri === '"""') {
        out += tri;
        i += 3;
        inTripleDouble = false;
      } else if (ch === '\\' && i + 1 < source.length) {
        out += source.slice(i, i + 2);
        i += 2;
      } else {
        out += ch;
        i += 1;
      }
      continue;
    }
    if (inSingle) {
      if (ch === '\\' && i + 1 < source.length) {
        out += source.slice(i, i + 2);
        i += 2;
      } else {
        out += ch;
        i += 1;
        if (ch === "'" || ch === '\n') inSingle = false;
      }
      continue;
    }
    if (inDouble) {
      if (ch === '\\' && i + 1 < source.length) {
        out += source.slice(i, i + 2);
        i += 2;
      } else {
        out += ch;
        i += 1;
        if (ch === '"' || ch === '\n') inDouble = false;
      }
      continue;
    }

    if (ch === '/' && next === '/') {
      while (i < source.length && source[i] !== '\n') {
        out += ' ';
        i += 1;
      }
      continue;
    }
    if (ch === '/' && next === '*') {
      out += '  ';
      i += 2;
      while (i < source.length && !(source[i] === '*' && source[i + 1] === '/')) {
        out += source[i] === '\n' ? '\n' : ' ';
        i += 1;
      }
      if (i < source.length) {
        out += '  ';
        i += 2;
      }
      continue;
    }

    if (tri === "'''") {
      inTripleSingle = true;
      out += tri;
      i += 3;
    } else if (tri === '"""') {
      inTripleDouble = true;
      out += tri;
      i += 3;
    } else if (ch === "'") {
      inSingle = true;
      out += ch;
      i += 1;
    } else if (ch === '"') {
      inDouble = true;
      out += ch;
      i += 1;
    } else {
      out += ch;
      i += 1;
    }
  }
  return out;
}

export function checkKernelBoundary(rootDir = ROOT_DIR) {
  const violations = [];
  const appLibDir = path.join(rootDir, 'app', 'lib');

  if (!fs.existsSync(appLibDir) || !fs.statSync(appLibDir).isDirectory()) {
    violations.push({
      rule: 'kernel-boundary',
      file: 'app/lib',
      line: 1,
      message: '缺少 app/lib 目录，无法执行内核连接层边界静态校验',
      fix: '确认仓库包含 app/lib 目录及 Dart 源码文件。',
    });
    return violations;
  }

  const targetFiles = [];
  const seenRel = new Set();

  const addBoundaryFile = (absFile) => {
    const file = relPath(rootDir, absFile);
    // 自动跳过 app/lib/kernel/**（由具体内核适配层承接私有协议细节）
    if (file.startsWith('app/lib/kernel/')) return;
    if (!seenRel.has(file)) {
      seenRel.add(file);
      targetFiles.push({ absFile, file, isContract: false });
    }
  };

  for (const relDir of KERNEL_BOUNDARY_SCAN_DIRS) {
    const absDir = path.join(rootDir, relDir);
    for (const absFile of walkDartFiles(absDir)) {
      addBoundaryFile(absFile);
    }
  }

  for (const relFile of KERNEL_BOUNDARY_SCAN_FILES) {
    const absFile = path.join(rootDir, relFile);
    if (fs.existsSync(absFile) && fs.statSync(absFile).isFile()) {
      addBoundaryFile(absFile);
    }
  }

  // 全量兜底扫描 app/lib/**，确保未来新增顶层目录或源码文件同样受内核边界守卫约束（自动跳过 app/lib/kernel/**）
  for (const absFile of walkDartFiles(appLibDir)) {
    addBoundaryFile(absFile);
  }

  for (const contractRel of KERNEL_CONTRACT_FILES) {
    const absFile = path.join(rootDir, contractRel);
    if (fs.existsSync(absFile) && fs.statSync(absFile).isFile() && !seenRel.has(contractRel)) {
      seenRel.add(contractRel);
      targetFiles.push({ absFile, file: contractRel, isContract: true });
    }
  }

  targetFiles.sort((a, b) => a.file.localeCompare(b.file));

  const dartDirectiveRe = /\b(?:import|export)\s+(['"])([^'"]+)\1/g;

  const detectForbiddenConcreteKernelDir = (importPath, { isContract }) => {
    const clean = importPath.replace(/^\.\//, '');
    const nestedKernelMatch = clean.match(/(?:^|\/)kernel\/([a-z0-9_-]+)\//i);
    if (nestedKernelMatch) {
      return nestedKernelMatch[1].toLowerCase();
    }
    if (
      isContract &&
      !importPath.startsWith('package:') &&
      !importPath.startsWith('dart:') &&
      !importPath.startsWith('../')
    ) {
      const localSubdirMatch = clean.match(/^([a-z0-9_-]+)\//i);
      if (localSubdirMatch) {
        return localSubdirMatch[1].toLowerCase();
      }
    }
    return null;
  };

  for (const { absFile, file, isContract } of targetFiles) {
    const raw = fs.readFileSync(absFile, 'utf8');
    const codeOnly = maskDartCommentsPreservingLines(raw);

    // 5a. 双向内核边界守卫：禁止绕过连接层直接导入/导出任何具体内核实现目录（如 kernel/dsh/*、kernel/hermes/*）
    dartDirectiveRe.lastIndex = 0;
    let match;
    while ((match = dartDirectiveRe.exec(codeOnly)) !== null) {
      const importPath = match[2];
      const concreteKernelDir = detectForbiddenConcreteKernelDir(importPath, { isContract });
      if (!concreteKernelDir) continue;
      if (concreteKernelDir === 'dsh' && LEGACY_KERNEL_DSH_IMPORT_ALLOWLIST.has(file)) {
        continue;
      }
      const line = lineNumberAtOffset(codeOnly, match.index);
      violations.push({
        rule: 'kernel-boundary',
        file,
        line,
        message: `禁止绕过内核连接层直接导入/导出具体内核适配器 (${concreteKernelDir}) "${importPath}"`,
        fix: '请改为依赖 `app/lib/kernel/agent_kernel_port.dart`、`app/lib/kernel/kernel_models.dart` 或 `app/lib/kernel/kernel_registry.dart`，通过 `state.kernel` / `KernelRegistry` 注入内核能力。',
      });
    }

    // 5b. 双向私有协议字面量守卫：禁止在连接层之外硬编码 DSH/Cordis 或 Hermes 私有协议字面量
    const legacyLiteralEntry = LEGACY_KERNEL_LITERAL_ALLOWLIST.get(file);
    for (const literal of FORBIDDEN_KERNEL_PROTOCOL_LITERALS) {
      if (legacyLiteralEntry && legacyLiteralEntry.literals.has(literal)) {
        continue;
      }
      const idx = raw.indexOf(literal);
      if (idx !== -1) {
        const line = lineNumberAtOffset(raw, idx);
        violations.push({
          rule: 'kernel-boundary',
          file,
          line,
          message: `禁止在连接层之外硬编码内核私有协议字面量 "${literal}"`,
          fix: '将内核私有包名、路由、命名空间、Header、Cookie 前缀或路径规则收口到 `app/lib/kernel/<impl>/*.dart`，并通过 `AgentKernelPort` / `KernelRuntimeDescriptor` 访问。',
        });
      }
    }
  }

  return violations;
}

export function verifyRepoInvariants(rootDir = ROOT_DIR) {
  const checks = {
    workflows: checkWorkflows(rootDir),
    runtimeLocks: checkRuntimeLocks(rootDir),
    gbridgeAssets: checkGbridgeAssetSync(rootDir),
    androidManifest: checkAndroidManifestSecurity(rootDir),
    kernelBoundary: checkKernelBoundary(rootDir),
  };

  const violations = [
    ...checks.workflows,
    ...checks.runtimeLocks,
    ...checks.gbridgeAssets,
    ...checks.androidManifest,
    ...checks.kernelBoundary,
  ];

  return {
    ok: violations.length === 0,
    violations,
    checks,
  };
}

export function formatViolations(violations) {
  return violations
    .map((v, idx) => {
      const loc = v.line ? `${v.file}:${v.line}` : v.file;
      return `[${idx + 1}] (${v.rule}) ${loc}\n    问题: ${v.message}\n    修复: ${v.fix}`;
    })
    .join('\n\n');
}

function parseCliArgs(argv) {
  let rootDir = ROOT_DIR;
  for (let i = 0; i < argv.length; i += 1) {
    if (argv[i] === '--root' && argv[i + 1]) {
      rootDir = path.resolve(argv[i + 1]);
      i += 1;
    }
  }
  return { rootDir };
}

function main() {
  const { rootDir } = parseCliArgs(process.argv.slice(2));
  const result = verifyRepoInvariants(rootDir);

  if (result.ok) {
    process.stdout.write(
      [
        '[verify_repo_invariants] 所有仓库不变量校验通过：',
        '  ✓ GitHub Actions 工作流完整性（SHA 锁定格式、禁用失效 SHA、YAML 基本结构）',
        '  ✓ 运行时锁文件元数据完整性（runtime-lock.json / ios-runtime-lock.json）',
        '  ✓ Android/iOS/macOS 打包脚本与 packages/dsh-gbridge 核心资产同步及 *.test.mjs 排除',
        '  ✓ AndroidManifest.xml 安全基线（GrassBagScheduleAlarmReceiver / GrassBagBootReceiver）',
        '  ✓ 内核连接层架构边界守卫（覆盖全 app/lib，禁止绕过 AgentKernelPort 硬耦合 DSH/Cordis）',
      ].join('\n') + '\n',
    );
    return;
  }

  process.stderr.write(
    `[verify_repo_invariants] 检测到 ${result.violations.length} 处仓库不变量违规：\n\n${formatViolations(result.violations)}\n`,
  );
  process.exitCode = 1;
}

if (process.argv[1] && path.resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  try {
    main();
  } catch (err) {
    process.stderr.write(
      `[verify_repo_invariants] 执行异常：${err instanceof Error ? err.message : String(err)}\n`,
    );
    process.exitCode = 1;
  }
}
