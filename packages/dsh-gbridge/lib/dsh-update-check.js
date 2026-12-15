/** Registry metadata only: no arbitrary URLs, package downloads, or installs. */
export const DSH_DIST_TAG_SOURCES = Object.freeze([
  Object.freeze({ label: 'npmjs', url: 'https://registry.npmjs.org/-/package/%40deepseek-ai%2Fdsh/dist-tags' }),
  Object.freeze({ label: 'mirror', url: 'https://registry.npmmirror.com/-/package/%40deepseek-ai%2Fdsh/dist-tags' }),
]);

export function parseDshReleaseVersion(value) {
  if (typeof value !== 'string' || value.length > 96) return null;
  const raw = value.trim().replace(/^v/, '');
  const m = /^(0|[1-9]\d{0,8})\.(0|[1-9]\d{0,8})\.(0|[1-9]\d{0,8})(?:-([0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*))?(?:\+[0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*)?$/.exec(raw);
  if (!m) return null;
  const pre = m[4]?.split('.') ?? [];
  if (pre.some(p => /^0\d+$/.test(p))) return null;
  return { version: raw, numbers: m.slice(1, 4).map(Number), pre };
}

function compare(a, b) {
  for (let i = 0; i < 3; ++i) if (a.numbers[i] !== b.numbers[i]) return a.numbers[i] - b.numbers[i];
  if (!a.pre.length || !b.pre.length) return Number(!a.pre.length) - Number(!b.pre.length);
  for (let i = 0; i < Math.min(a.pre.length, b.pre.length); ++i) {
    const x = a.pre[i], y = b.pre[i];
    if (x === y) continue;
    const xd = /^\d+$/.test(x), yd = /^\d+$/.test(y);
    if (xd && yd) return (x.length - y.length) || (x < y ? -1 : 1);
    if (xd !== yd) return xd ? -1 : 1;
    return x < y ? -1 : 1;
  }
  return a.pre.length - b.pre.length;
}

async function readTags(url, fetchImpl, timeoutMs) {
  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), timeoutMs);
  let reader;
  try {
    const res = await fetchImpl(url, {
      headers: { accept: 'application/json' },
      redirect: 'error',
      signal: controller.signal,
    });
    if (!res.ok) throw Error('HTTP ' + res.status);
    if (!/^application\/(?:json|[\w.+-]+\+json)(?:\s*;|$)/i.test(res.headers.get('content-type') ?? '')) {
      throw Error('不是 JSON');
    }
    reader = res.body?.getReader();
    if (!reader) throw Error('没有响应内容');
    const chunks = [];
    let bytes = 0;
    while (true) {
      const { value, done } = await reader.read();
      if (done) break;
      bytes += value.length;
      if (bytes > 65536) throw Error('响应超过 64 KB');
      chunks.push(Buffer.from(value));
    }
    const raw = JSON.parse(new TextDecoder('utf-8', { fatal: true }).decode(Buffer.concat(chunks)));
    const tags = raw?.['dist-tags'] ?? raw;
    const latest = parseDshReleaseVersion(tags?.latest);
    if (!latest) throw Error('缺少有效的 latest 标签');
    return { latest, next: parseDshReleaseVersion(tags?.next) };
  } catch (error) {
    if (controller.signal.aborted) throw Error('超时');
    if (error instanceof SyntaxError || error instanceof TypeError) {
      throw Error(error instanceof SyntaxError ? 'JSON 格式无效' : '连接或响应无效');
    }
    throw error;
  } finally {
    clearTimeout(timer);
    if (reader) await reader.cancel().catch(() => {});
  }
}

export async function checkDshRegistryUpdate(rawCurrent, { fetchImpl = fetch, timeoutMs = 3500 } = {}) {
  const current = parseDshReleaseVersion(rawCurrent);
  const base = { v: 1, currentVersion: current?.version ?? '', checkedAt: Date.now() };
  if (!current) return { ...base, hasUpdate: false, error: '尚未识别当前 DSH 核心版本' };
  const issues = [];
  for (const { label, url } of DSH_DIST_TAG_SOURCES) {
    try {
      const { latest, next } = await readTags(url, fetchImpl, timeoutMs);
      // Follow npm's default channel; only an already-prerelease installation
      // considers the optional next tag. Do not infer a version from arbitrary fields.
      let recommended = compare(latest, current) > 0 ? latest : current;
      if (current.pre.length && next && compare(next, recommended) > 0) recommended = next;
      return {
        ...base, latestVersion: latest.version, nextVersion: next?.version ?? null,
        recommendedVersion: recommended.version, distTags: { latest: latest.version, ...(next ? { next: next.version } : {}) },
        source: label, hasUpdate: compare(recommended, current) > 0,
      };
    } catch (error) {
      const safe = /^(超时|不是 JSON|没有响应内容|响应超过 64 KB|缺少有效的 latest 标签|JSON 格式无效|连接或响应无效|HTTP [1-5]\d\d)$/.test(error?.message)
        ? error.message : '连接失败';
      issues.push(`${label === 'npmjs' ? '官方 npm' : '备用来源'}：${safe}`);
    }
  }
  return { ...base, hasUpdate: false, error: `无法核对 DSH 更新（${issues.join('；')}）` };
}
