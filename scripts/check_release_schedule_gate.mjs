#!/usr/bin/env node
/**
 * 2 小时定时发版门禁判定脚本（GrassBag Release Schedule Gate）
 *
 * 判定规则：
 *   1. workflow_dispatch（重大更新手动发版）：始终放行（should_release=true），并打印可选更新说明。
 *   2. refs/tags/v*（显式版本标签推送）：始终放行（should_release=true）。
 *   3. schedule（每 2 小时定时检查）及其他默认分支触发：
 *      - 查找最新正式版语义标签 LATEST_TAG（严格匹配 vX.Y.Z，按主/次/补丁数值降序）；
 *      - 若仓库尚无任何 vX.Y.Z 标签，视为首次发版直接放行；
 *      - 检查 LATEST_TAG..HEAD 的一阶主线提交（--first-parent）：
 *        - 零新提交 -> 跳过（should_release=false）；
 *        - 跳过提交信息包含 [skip release] 的提交；
 *        - 复用客户端发版路径过滤规则（仅关注 app/、packages/、runtime/、scripts/ 与
 *          .github/workflows/android-release.yml，排除文档、纯测试目录、*.test.mjs 与 site/**）；
 *        - 只要至少存在一条未标记 [skip release] 且包含有效构建/代码/插件改动的提交即放行，
 *          否则优雅跳过。
 */

import fs from 'node:fs';
import path from 'node:path';
import { execFileSync } from 'node:child_process';
import { fileURLToPath } from 'node:url';

export const SEMVER_TAG_RE = /^v(\d+)\.(\d+)\.(\d+)$/;

const INCLUDED_PREFIXES = [
  'app/',
  'packages/',
  'runtime/',
  'scripts/',
];

const INCLUDED_EXACT_FILES = new Set([
  '.github/workflows/android-release.yml',
]);

const EXCLUDED_PATTERNS = [
  /^app\/test\//,
  /^app\/android\/app\/src\/test\//,
  /^app\/apple\/tests\//,
  /\.test\.mjs$/,
  /^packages\/[^/]+\/test\//,
  /^packages\/[^/]+\/docs\//,
  /^(?:app|runtime|scripts)\/docs\//,
  /^(?:app|runtime|scripts|packages\/[^/]+)\/(?:README|CHANGELOG)\.md$/i,
];

export function parseSemverTag(tag) {
  if (typeof tag !== 'string') return null;
  const trimmed = tag.trim();
  const match = trimmed.match(SEMVER_TAG_RE);
  if (!match) return null;
  return {
    tag: trimmed,
    major: Number(match[1]),
    minor: Number(match[2]),
    patch: Number(match[3]),
  };
}

export function compareSemverTagsDesc(a, b) {
  const parsedA = typeof a === 'string' ? parseSemverTag(a) : a;
  const parsedB = typeof b === 'string' ? parseSemverTag(b) : b;
  if (!parsedA && !parsedB) return 0;
  if (!parsedA) return 1;
  if (!parsedB) return -1;
  if (parsedA.major !== parsedB.major) return parsedB.major - parsedA.major;
  if (parsedA.minor !== parsedB.minor) return parsedB.minor - parsedA.minor;
  return parsedB.patch - parsedA.patch;
}

export function findLatestStableTag(tags) {
  if (!Array.isArray(tags) || tags.length === 0) return null;
  const parsed = tags
    .map((tag) => parseSemverTag(tag))
    .filter(Boolean)
    .sort(compareSemverTagsDesc);
  return parsed.length > 0 ? parsed[0].tag : null;
}

export function isReleaseRelevantFile(filePath) {
  if (typeof filePath !== 'string') return false;
  const normalized = filePath.trim().replace(/\\/g, '/').replace(/^\.\//, '');
  if (!normalized) return false;

  const isIncluded =
    INCLUDED_EXACT_FILES.has(normalized) ||
    INCLUDED_PREFIXES.some((prefix) => normalized.startsWith(prefix));
  if (!isIncluded) return false;

  return !EXCLUDED_PATTERNS.some((pattern) => pattern.test(normalized));
}

export function hasSkipReleaseDirective(commitMessage) {
  if (typeof commitMessage !== 'string') return false;
  return /\[skip release\]/i.test(commitMessage);
}

function runGit(cwd, args) {
  return execFileSync('git', args, {
    cwd,
    encoding: 'utf8',
    maxBuffer: 32 * 1024 * 1024,
  });
}

function listChangedFilesForCommit(cwd, sha) {
  const raw = runGit(cwd, [
    '-c',
    'core.quotepath=false',
    'diff-tree',
    '--no-commit-id',
    '--name-only',
    '-r',
    '--root',
    '-m',
    '--first-parent',
    '-z',
    sha,
  ]);
  return raw.split('\0').filter(Boolean);
}

export function evaluateReleaseGate(options = {}) {
  const cwd = path.resolve(options.cwd ?? process.cwd());
  const eventName = `${options.eventName ?? ''}`.trim();
  const ref = `${options.ref ?? ''}`.trim();
  const headRef = `${options.headRef ?? 'HEAD'}`.trim() || 'HEAD';
  const reason = `${options.reason ?? ''}`.trim();

  if (eventName === 'workflow_dispatch') {
    const summary = reason
      ? `手动触发重大更新发版（workflow_dispatch），强制放行。更新说明：${reason}`
      : '手动触发发版（workflow_dispatch），强制放行。';
    return {
      shouldRelease: true,
      trigger: 'workflow_dispatch',
      latestTag: null,
      commitCount: 0,
      skippedByDirectiveCount: 0,
      relevantCommits: [],
      relevantFiles: [],
      reason,
      summary,
    };
  }

  if (ref.startsWith('refs/tags/v')) {
    const tagName = ref.slice('refs/tags/'.length);
    return {
      shouldRelease: true,
      trigger: 'tag',
      latestTag: tagName,
      commitCount: 0,
      skippedByDirectiveCount: 0,
      relevantCommits: [],
      relevantFiles: [],
      reason,
      summary: `检测到显式版本标签推送（${tagName}），强制放行发版。`,
    };
  }

  const trigger = eventName === 'schedule' ? 'schedule' : (eventName || 'schedule');
  const rawTags = runGit(cwd, ['tag', '--list', 'v*.*.*']).trim();
  const tags = rawTags ? rawTags.split(/\r?\n/).filter(Boolean) : [];
  const latestTag = findLatestStableTag(tags);

  if (!latestTag) {
    return {
      shouldRelease: true,
      trigger,
      latestTag: null,
      commitCount: 0,
      skippedByDirectiveCount: 0,
      relevantCommits: [],
      relevantFiles: [],
      reason,
      summary: '未发现历史 v*.*.* 正式版标签，视为首次发版并放行。',
    };
  }

  const rawCommits = runGit(cwd, [
    'rev-list',
    '--first-parent',
    `${latestTag}..${headRef}`,
  ]).trim();
  const commits = rawCommits ? rawCommits.split(/\r?\n/).filter(Boolean) : [];

  if (commits.length === 0) {
    return {
      shouldRelease: false,
      trigger,
      latestTag,
      commitCount: 0,
      skippedByDirectiveCount: 0,
      relevantCommits: [],
      relevantFiles: [],
      reason,
      summary: `自 ${latestTag} 以来无新提交，跳过本次 2 小时定时发版。`,
    };
  }

  let skippedByDirectiveCount = 0;
  const relevantCommits = [];
  const relevantFileSet = new Set();

  for (const sha of commits) {
    const message = runGit(cwd, ['log', '-1', '--format=%B', sha]);
    if (hasSkipReleaseDirective(message)) {
      skippedByDirectiveCount += 1;
      continue;
    }

    const changedFiles = listChangedFilesForCommit(cwd, sha);
    const matchedFiles = changedFiles.filter(isReleaseRelevantFile);
    if (matchedFiles.length > 0) {
      const subject = runGit(cwd, ['log', '-1', '--format=%s', sha]).trim();
      relevantCommits.push({
        sha: sha.slice(0, 7),
        subject,
        files: matchedFiles,
      });
      for (const file of matchedFiles) {
        relevantFileSet.add(file);
      }
    }
  }

  const relevantFiles = Array.from(relevantFileSet).sort();

  if (relevantCommits.length === 0) {
    const summary =
      skippedByDirectiveCount === commits.length
        ? `自 ${latestTag} 以来共 ${commits.length} 条新提交，但均包含 [skip release] 标记，跳过本次 2 小时定时发版。`
        : `自 ${latestTag} 以来共 ${commits.length} 条新提交（含 ${skippedByDirectiveCount} 条 [skip release]），均仅涉及文档、纯测试、站点或非客户端构建文件，跳过本次 2 小时定时发版。`;
    return {
      shouldRelease: false,
      trigger,
      latestTag,
      commitCount: commits.length,
      skippedByDirectiveCount,
      relevantCommits: [],
      relevantFiles: [],
      reason,
      summary,
    };
  }

  return {
    shouldRelease: true,
    trigger,
    latestTag,
    commitCount: commits.length,
    skippedByDirectiveCount,
    relevantCommits,
    relevantFiles,
    reason,
    summary: `自 ${latestTag} 以来检测到 ${commits.length} 条新提交，其中 ${relevantCommits.length} 条包含有效发版改动（涉及 ${relevantFiles.length} 个文件），放行本次 2 小时定时发版。`,
  };
}

export function parseArgs(argv) {
  const options = {};
  for (let i = 0; i < argv.length; i += 1) {
    const token = argv[i];
    if (!token.startsWith('--')) continue;
    const eqIndex = token.indexOf('=');
    if (eqIndex !== -1) {
      options[token.slice(2, eqIndex)] = token.slice(eqIndex + 1);
      continue;
    }
    const key = token.slice(2);
    const next = argv[i + 1];
    if (next === undefined || next.startsWith('--')) {
      options[key] = 'true';
      continue;
    }
    options[key] = next;
    i += 1;
  }
  return options;
}

export function writeGithubOutput(outputPath, values) {
  if (!outputPath) return;
  const lines = Object.entries(values).map(([key, value]) => {
    const safe = `${value ?? ''}`.replace(/[\r\n]+/g, ' ').trim();
    return `${key}=${safe}`;
  });
  fs.appendFileSync(outputPath, `${lines.join('\n')}\n`, 'utf8');
}

function main() {
  const options = parseArgs(process.argv.slice(2));
  const result = evaluateReleaseGate({
    cwd: options.cwd ?? process.cwd(),
    eventName: options.event ?? process.env.RELEASE_EVENT_NAME ?? process.env.GITHUB_EVENT_NAME ?? '',
    ref: options.ref ?? process.env.RELEASE_REF ?? process.env.GITHUB_REF ?? '',
    headRef: options.head ?? process.env.RELEASE_HEAD_SHA ?? process.env.GITHUB_SHA ?? 'HEAD',
    reason: options.reason ?? process.env.RELEASE_REASON ?? '',
  });

  writeGithubOutput(options['github-output'] ?? process.env.GITHUB_OUTPUT, {
    should_release: result.shouldRelease ? 'true' : 'false',
    latest_tag: result.latestTag ?? '',
    commit_count: `${result.commitCount}`,
    relevant_commit_count: `${result.relevantCommits.length}`,
  });

  if (options.json === 'true') {
    process.stdout.write(`${JSON.stringify(result, null, 2)}\n`);
    return;
  }

  process.stdout.write(`${result.summary}\n`);
  if (result.relevantCommits.length > 0) {
    process.stdout.write('触发发版的有效提交：\n');
    for (const item of result.relevantCommits) {
      process.stdout.write(`  - ${item.sha} ${item.subject}\n`);
    }
    process.stdout.write('涉及的有效发版文件：\n');
    for (const file of result.relevantFiles) {
      process.stdout.write(`  - ${file}\n`);
    }
  }
}

if (process.argv[1] && path.resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  try {
    main();
  } catch (error) {
    process.stderr.write(`${error instanceof Error ? error.message : `${error}`}\n`);
    process.exitCode = 1;
  }
}
