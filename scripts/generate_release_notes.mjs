import fs from 'node:fs';
import path from 'node:path';
import { execFileSync } from 'node:child_process';
import { fileURLToPath } from 'node:url';

const SCRIPT_DIR = path.dirname(fileURLToPath(import.meta.url));
const DEFAULT_RUNTIME_LOCK_PATH = path.resolve(SCRIPT_DIR, '..', 'runtime', 'runtime-lock.json');

function parseArgs(argv) {
  const options = {};
  for (let index = 0; index < argv.length; index += 1) {
    const token = argv[index];
    if (!token.startsWith('--')) continue;
    const key = token.slice(2);
    const next = argv[index + 1];
    if (!next || next.startsWith('--')) {
      options[key] = 'true';
      continue;
    }
    options[key] = next;
    index += 1;
  }
  return options;
}

function runGit(args) {
  try {
    return execFileSync('git', args, { encoding: 'utf8' }).trim();
  } catch {
    return '';
  }
}

function listTagsByRecency(channel) {
  const pattern = channel === 'stable' ? 'v*' : 'beta-v*';
  const output = runGit([
    'for-each-ref',
    '--sort=-creatordate',
    '--format=%(refname:short)',
    `refs/tags/${pattern}`,
  ]);
  return output ? output.split('\n').filter(Boolean) : [];
}

function getPreviousTag(channel, currentTag) {
  return listTagsByRecency(channel).find((tag) => tag !== currentTag) ?? '';
}

function getCommitLines(previousTag) {
  const range = previousTag ? `${previousTag}..HEAD` : 'HEAD';
  const output = runGit(['log', range, '--pretty=format:%h%x09%s']);
  return output ? output.split('\n').filter(Boolean) : [];
}

function readRuntimeInfo(manifestPath) {
  if (!manifestPath || !fs.existsSync(manifestPath)) return null;
  try {
    const runtime = JSON.parse(fs.readFileSync(manifestPath, 'utf8'));
    if (runtime?.schemaVersion !== 4 || runtime.arch !== 'arm64'
        || (runtime.platform !== undefined && runtime.platform !== 'android')
        || !['bundled', 'remote'].includes(runtime.delivery)
        || ![runtime.artifacts?.baseRootfs, runtime.artifacts?.engineInit].every(
          (artifact) => Number.isSafeInteger(artifact?.bytes) && artifact.bytes > 0,
        )) return null;
    return runtime;
  } catch {
    return null;
  }
}

function readFallbackDshVersion(lockPath = DEFAULT_RUNTIME_LOCK_PATH) {
  if (!lockPath || !fs.existsSync(lockPath)) return 'unknown';
  try {
    const parsed = JSON.parse(fs.readFileSync(lockPath, 'utf8'));
    const version = typeof parsed?.dshVersion === 'string' ? parsed.dshVersion.trim() : '';
    return version || 'unknown';
  } catch {
    return 'unknown';
  }
}

function main() {
  const options = parseArgs(process.argv.slice(2));
  const channel = options.channel ?? 'stable';
  const currentTag = options.tag ?? '';
  const versionLabel = options.version ?? '';
  const apkName = options['apk-name'] ?? '';
  const apkSha = options['apk-sha256'] ?? '';
  const macosName = options['macos-name'] ?? '';
  const macosSha = options['macos-sha256'] ?? '';
  const iosName = options['ios-name'] ?? '';
  const iosSha = options['ios-sha256'] ?? '';
  const pluginName = options['plugin-name'] ?? '';
  const pluginSha = options['plugin-sha256'] ?? '';
  const pluginVersion = options['plugin-version'] ?? '';
  const manifestPath = options['runtime-manifest'] ?? '';
  const outputPath = path.resolve(options.output ?? 'release_notes.md');

  const previousTag = getPreviousTag(channel, currentTag);
  const commits = getCommitLines(previousTag);
  const runtime = readRuntimeInfo(manifestPath);

  const targetArchList = [];
  if (apkName || runtime) targetArchList.push('Android arm64-v8a');
  if (macosName) targetArchList.push('macOS Universal');
  if (iosName) targetArchList.push('iOS / iPadOS arm64');

  const heading = channel === 'stable' ? '正式版发布' : '测试版发布';
  const lines = [
    `## ${heading}`,
    '',
    `- 版本：\`${versionLabel}\``,
    `- 发布标签：\`${currentTag}\``,
  ];
  if (targetArchList.length) {
    lines.push(`- 目标架构：\`${targetArchList.join(' · ')}\``);
  }

  if (previousTag) {
    lines.push(`- 对比基线：\`${previousTag}\``);
  }
  if (runtime) {
    const baseBytes = Number(runtime.artifacts?.baseRootfs?.bytes || 0);
    const engineBytes = Number(runtime.artifacts?.engineInit?.bytes || 0);
    const totalMb = Math.round((baseBytes + engineBytes) / (1024 * 1024));
    const dshVersion = runtime.dshVersion || readFallbackDshVersion();
    const runtimeLabel = `\`${runtime.containerVersion || 'Ubuntu 24.04.5'}\` · \`Node ${runtime.nodeVersion || '24.22.3'}\` · \`DSH ${dshVersion}\``;
    if (runtime.delivery === 'remote') {
      const tagSuffix = runtime.runtimeTag ? `（资产标签 \`${runtime.runtimeTag}\`，约 ${totalMb || 188} MB，支持镜像加速与断点续传）` : '';
      lines.push(`- Android 本机运行时（按需在线下载）：${runtimeLabel}${tagSuffix}`);
    } else {
      lines.push(`- Android 内置运行时：${runtimeLabel}`);
    }
  }
  if (apkName) {
    lines.push(`- Android 安装包：\`${apkName}\``);
  }
  if (apkSha) {
    lines.push(`- APK SHA-256：\`${apkSha}\``);
  }
  if (macosName) {
    lines.push(`- macOS 桌面包：\`${macosName}\``);
  }
  if (macosSha) {
    lines.push(`- macOS SHA-256：\`${macosSha}\``);
  }
  if (iosName) {
    lines.push(`- iOS / iPadOS 安装包：\`${iosName}\``);
    lines.push('- iPhone / iPad：IPA 需自行签名。本机首次运行可能需要下载引擎，也可连接远程主机。');
  }
  if (iosSha) {
    lines.push(`- iOS / iPadOS SHA-256：\`${iosSha}\``);
  }
  if (pluginName) {
    lines.push(`- 官方电脑端连接插件：\`${pluginName}\`（零端口冲突 · 内置二维码配对面板）`);
  }
  if (pluginSha) {
    lines.push(`- 插件 SHA-256：\`${pluginSha}\``);
  }
  if (pluginName) {
    lines.push(
      '',
      '### 电脑端一键安装官方连接插件（国内镜像加速）',
      '',
      '```bash',
      'dsh plugin add https://gh-proxy.com/https://github.com/moduqishi/grassbag/releases/latest/download/dsh-gbridge.tgz',
      '```',
    );
  }

  // Mirror the runtime manifest already verified against the signed APK.
  // This public metadata is used only for update comparison, never as a
  // standalone plug-in installation signature or authorization.
  const bridgeSha = runtime?.artifacts?.gbridge?.sha256 ?? '';
  const bridgeVersion = runtime?.bridgeVersion ?? '';
  if (/^[a-f0-9]{64}$/.test(apkSha) && /^[a-f0-9]{64}$/.test(bridgeSha)
      && /^[0-9]{1,9}\.[0-9]{1,9}\.[0-9]{1,9}(?:[+-][0-9A-Za-z.+-]{1,64})?$/.test(bridgeVersion)) {
    lines.push('', `<!-- grassbag-android-bridge-v1 apk=${apkSha} bridge=${bridgeSha} version=${bridgeVersion} -->`);
  }
  if (/^[a-f0-9]{64}$/.test(pluginSha)
      && /^[0-9]{1,9}\.[0-9]{1,9}\.[0-9]{1,9}(?:[+-][0-9A-Za-z.+-]{1,64})?$/.test(pluginVersion)) {
    lines.push('', `<!-- grassbag-pc-gbridge-v1 version=${pluginVersion} sha256=${pluginSha} -->`);
  }

  lines.push('', '## 更新内容', '');
  if (commits.length === 0) {
    lines.push('- 初始版本发布与构建验证。');
  } else {
    for (const commit of commits.slice(0, 25)) {
      const [, subject = commit] = commit.split('\t');
      lines.push(`- ${subject}`);
    }
  }

  fs.writeFileSync(outputPath, `${lines.join('\n')}\n`, 'utf8');
  process.stdout.write(`${outputPath}\n`);
}

try {
  main();
} catch (error) {
  process.stderr.write(`${error instanceof Error ? error.message : `${error}`}\n`);
  process.exitCode = 1;
}
