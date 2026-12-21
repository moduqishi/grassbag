import { lookup as dnsLookup } from 'node:dns/promises';
import { request as httpsRequestDefault } from 'node:https';
import { isIP } from 'node:net';

/** Registry metadata only: no arbitrary URLs, package downloads, or installs. */
export const DSH_DIST_TAG_SOURCES = Object.freeze([
  Object.freeze({ label: 'npmjs', url: 'https://registry.npmjs.org/-/package/%40deepseek-ai%2Fdsh/dist-tags' }),
  Object.freeze({ label: 'mirror', url: 'https://registry.npmmirror.com/-/package/%40deepseek-ai%2Fdsh/dist-tags' }),
]);

const MAX_RESPONSE_BYTES = 65536;

function isBlockedIpv4Octets(a, b, c, d) {
  if ([a, b, c, d].some((n) => !Number.isInteger(n) || n < 0 || n > 255)) return false;
  return (
    a === 0 || a === 10 || a === 127 || a >= 224 ||
    (a === 100 && b >= 64 && b <= 127) ||
    (a === 169 && b === 254) ||
    (a === 172 && b >= 16 && b <= 31) ||
    (a === 192 && ((b === 0 && (c === 0 || c === 2)) || (b === 88 && c === 99) || b === 168)) ||
    (a === 198 && (b === 18 || b === 19 || (b === 51 && c === 100))) ||
    (a === 203 && b === 0 && c === 113)
  );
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

export function isBlockedIpOrLocalHost(hostname) {
  const normalized = String(hostname || '').trim().toLowerCase().replace(/\.+$/, '');
  if (!normalized) return true;
  if (normalized === 'localhost' || normalized.endsWith('.localhost')) return true;

  const v4Match = /^(\d{1,3})\.(\d{1,3})\.(\d{1,3})\.(\d{1,3})$/.exec(normalized);
  if (v4Match) {
    const o = v4Match.slice(1).map(Number);
    return o.some((n) => n > 255) || isBlockedIpv4Octets(o[0], o[1], o[2], o[3]);
  }

  const unbracketed = normalized.startsWith('[') && normalized.endsWith(']')
    ? normalized.slice(1, -1)
    : normalized;
  if (unbracketed.includes(':')) {
    const hextets = parseIpv6Hextets(unbracketed.split('%')[0]);
    if (!hextets) return true;
    const [g0, g1, g2, g3, g4, g5, g6, g7] = hextets;
    const allZeroPrefix6 = !g0 && !g1 && !g2 && !g3 && !g4 && !g5;
    if (allZeroPrefix6 && !g6 && (g7 === 0 || g7 === 1)) return true;
    if ((g0 & 0xffc0) === 0xfe80 || (g0 & 0xffc0) === 0xfec0 || (g0 & 0xfe00) === 0xfc00 || (g0 & 0xff00) === 0xff00) return true;
    if (g0 === 0x0100 && !g1 && !g2 && !g3) return true;
    if (g0 === 0x0064 && g1 === 0xff9b && ((!g2 && !g3 && !g4 && !g5) || g2 === 0x0001)) return true;
    if (g0 === 0x2002) return true;
    if (g0 === 0x2001 && (!g1 || (g1 === 2 && !g2) || (g1 & 0xfff0) === 0x0010 || (g1 & 0xfff0) === 0x0020 || g1 === 0x0db8)) return true;
    const isIpv4Mapped = !g0 && !g1 && !g2 && !g3 && !g4 && g5 === 0xffff;
    const isIpv4Translated = !g0 && !g1 && !g2 && !g3 && g4 === 0xffff && !g5;
    if (isIpv4Mapped || isIpv4Translated || allZeroPrefix6) {
      if (isBlockedIpv4Octets((g6 >> 8) & 0xff, g6 & 0xff, (g7 >> 8) & 0xff, g7 & 0xff)) return true;
    }
  }
  return false;
}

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

function getHeaderValue(respHeaders, name) {
  if (!respHeaders) return null;
  if (typeof respHeaders.get === 'function') return respHeaders.get(name);
  const lower = name.toLowerCase();
  for (const [k, v] of Object.entries(respHeaders)) {
    if (k.toLowerCase() === lower) {
      return Array.isArray(v) ? v.join(', ') : (v == null ? null : String(v));
    }
  }
  return null;
}

async function assertDnsSafe(targetUrl, dnsLookupFn, raceAbort, signal) {
  let parsed;
  try {
    parsed = new URL(targetUrl);
  } catch {
    throw Error('目标地址被安全策略拦截');
  }
  if (parsed.protocol !== 'https:') {
    throw Error('目标地址被安全策略拦截');
  }
  const hostname = parsed.hostname.toLowerCase().replace(/\.+$|^\[|\]$/g, '');
  if (!hostname || isBlockedIpOrLocalHost(hostname)) {
    throw Error('目标地址被安全策略拦截');
  }
  const literalFamily = isIP(hostname);
  if (literalFamily) {
    return { hostname, addresses: [{ address: hostname, family: literalFamily }] };
  }
  let records;
  try {
    records = await raceAbort(dnsLookupFn(hostname, { all: true, verbatim: true }));
  } catch (err) {
    if (signal?.aborted) throw err;
    throw Error(`DNS 解析失败: ${err?.message || err}`);
  }
  const list = Array.isArray(records) ? records : (records ? [records] : []);
  if (!list.length) {
    throw Error('DNS 解析未返回地址');
  }
  const addresses = [];
  const seen = new Set();
  for (const rec of list) {
    const addr = String((typeof rec === 'string' ? rec : rec?.address) || '').trim();
    const v = isIP(addr);
    if (!addr || !v || isBlockedIpOrLocalHost(addr)) {
      throw Error('目标地址被安全策略拦截');
    }
    const family = rec?.family === 6 || v === 6 ? 6 : 4;
    if (!seen.has(addr)) {
      seen.add(addr);
      addresses.push({ address: addr, family });
    }
  }
  return { hostname, addresses };
}

async function pinnedHttpsFetch(targetUrl, { headers: reqHeaders, signal, dnsInfo, httpsRequestImpl }) {
  const u = new URL(targetUrl);
  const host = dnsInfo?.hostname || u.hostname.toLowerCase().replace(/\.+$|^\[|\]$/g, '');
  const addrs = dnsInfo?.addresses || [];
  if (!addrs.length) throw Error('DNS 解析未返回地址');
  const abortErr = () => (signal?.reason instanceof Error ? signal.reason : Object.assign(new Error('超时'), { name: 'AbortError' }));
  const hdrs = {
    ...Object.fromEntries(Object.entries(reqHeaders || {}).filter(([k]) => k.toLowerCase() !== 'host')),
    host: u.host,
  };
  let lastErr = null;
  for (const { address, family } of addrs) {
    if (signal?.aborted) throw abortErr();
    try {
      return await new Promise((resolve, reject) => {
        let done = false;
        let req;
        let res;
        const off = () => signal?.removeEventListener?.('abort', onAbort);
        const onAbort = () => {
          const e = abortErr();
          try { res?.destroy?.(e); req?.destroy?.(e); } catch {}
          if (!done) { done = true; reject(e); }
        };
        if (signal?.aborted) return onAbort();
        signal?.addEventListener?.('abort', onAbort, { once: true });
        try {
          req = httpsRequestImpl({
            protocol: 'https:',
            hostname: address,
            port: u.port ? Number(u.port) : 443,
            family,
            path: `${u.pathname}${u.search}`,
            method: 'GET',
            headers: hdrs,
            ...(isIP(host) ? {} : { servername: host }),
            lookup: (_h, o, cb) => (typeof o === 'function' ? o : cb)(null, o?.all ? [{ address, family }] : address, o?.all ? undefined : family),
          });
        } catch (e) { off(); done = true; reject(e); return; }
        req.on('response', (r) => {
          if (done || signal?.aborted) { off(); try { r.destroy?.(); req.destroy?.(); } catch {} return; }
          done = true;
          res = r;
          r.once('close', off);
          r.once('end', off);
          r.once('error', off);
          const status = Number(r.statusCode || 0);
          const rawHeaders = r.headers || {};
          const body = new ReadableStream({
            start(c) {
              let cDone = false;
              const fin = (e) => { if (!cDone) { cDone = true; e ? c.error(e) : c.close(); } };
              r.on('data', (d) => {
                if (!cDone) {
                  c.enqueue(d instanceof Uint8Array ? d : Buffer.from(d));
                  if (c.desiredSize <= 0) r.pause?.();
                }
              });
              r.on('end', () => fin());
              r.on('error', fin);
              r.on('aborted', () => fin(new Error('aborted')));
              r.on('close', () => fin(r.complete === false ? new Error('aborted') : null));
            },
            pull() { r.resume?.(); },
            cancel() { try { r.destroy?.(); req.destroy?.(); } catch {} },
          });
          resolve({
            ok: status >= 200 && status < 300,
            status,
            headers: { get: (name) => getHeaderValue(rawHeaders, name) },
            body,
          });
        });
        req.on('error', (e) => { off(); if (!done) { done = true; reject(e); } });
        req.end();
      });
    } catch (e) {
      lastErr = e;
      if (signal?.aborted) throw e;
    }
  }
  throw lastErr || Error('连接失败');
}

async function readTags(url, { fetchImpl, dnsLookupImpl, httpsRequestImpl, timeoutMs }) {
  const isDefaultFetch = fetchImpl === undefined || fetchImpl === globalThis.fetch;
  const effectiveDnsLookup = typeof dnsLookupImpl === 'function'
    ? dnsLookupImpl
    : (isDefaultFetch ? dnsLookup : null);
  const controller = new AbortController();
  let rejectAbort;
  const abortPromise = new Promise((_, reject) => { rejectAbort = reject; });
  abortPromise.catch(() => {});
  const raceAbort = (p) => {
    const q = Promise.resolve(p);
    q.catch(() => {});
    return Promise.race([q, abortPromise]);
  };
  const timer = setTimeout(() => {
    const err = Object.assign(new Error('超时'), { name: 'AbortError' });
    if (!controller.signal.aborted) controller.abort(err);
    rejectAbort(err);
  }, timeoutMs);
  timer.unref?.();
  let reader;
  let res;
  try {
    const dnsInfo = effectiveDnsLookup
      ? await assertDnsSafe(url, effectiveDnsLookup, raceAbort, controller.signal)
      : null;
    if (isDefaultFetch) {
      if (typeof httpsRequestImpl !== 'function') throw Error('连接或响应无效');
      const fp = pinnedHttpsFetch(url, {
        headers: { accept: 'application/json' },
        signal: controller.signal,
        dnsInfo,
        httpsRequestImpl,
      });
      fp.then((r) => { if (controller.signal.aborted) r?.body?.cancel?.().catch(() => {}); }, () => {});
      res = await raceAbort(fp);
    } else {
      if (typeof fetchImpl !== 'function') throw Error('连接或响应无效');
      const fp = Promise.resolve().then(() => fetchImpl(url, {
        headers: { accept: 'application/json' },
        redirect: 'error',
        signal: controller.signal,
      }));
      fp.then((r) => { if (controller.signal.aborted) r?.body?.cancel?.().catch(() => {}); }, () => {});
      res = await raceAbort(fp);
    }
    if (res.status >= 300 && res.status < 400) throw Error('HTTP ' + res.status);
    if (!res.ok) throw Error('HTTP ' + res.status);
    if (!/^application\/(?:json|[\w.+-]+\+json)(?:\s*;|$)/i.test(getHeaderValue(res.headers, 'content-type') ?? '')) {
      throw Error('不是 JSON');
    }
    const rawCl = getHeaderValue(res.headers, 'content-length');
    const cl = rawCl != null && String(rawCl).trim() !== '' ? Number(rawCl) : NaN;
    if (Number.isFinite(cl) && cl > MAX_RESPONSE_BYTES) {
      throw Error('响应超过 64 KB');
    }
    reader = res.body?.getReader();
    if (!reader) throw Error('没有响应内容');
    const chunks = [];
    let bytes = 0;
    while (true) {
      const { value, done } = await raceAbort(reader.read());
      if (done) break;
      const chunk = value instanceof Uint8Array ? value : Buffer.from(value);
      bytes += chunk.byteLength;
      if (bytes > MAX_RESPONSE_BYTES) throw Error('响应超过 64 KB');
      chunks.push(Buffer.from(chunk));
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
    if (reader) {
      await reader.cancel().catch(() => {});
    } else if (res?.body && !res.body.locked) {
      await res.body.cancel?.().catch(() => {});
    }
  }
}

export async function checkDshRegistryUpdate(
  rawCurrent,
  {
    fetchImpl = undefined,
    dnsLookupImpl = undefined,
    httpsRequestImpl = httpsRequestDefault,
    timeoutMs = 3500,
  } = {},
) {
  const current = parseDshReleaseVersion(rawCurrent);
  const base = { v: 1, currentVersion: current?.version ?? '', checkedAt: Date.now() };
  if (!current) return { ...base, hasUpdate: false, error: '尚未识别当前 DSH 核心版本' };
  const issues = [];
  for (const { label, url } of DSH_DIST_TAG_SOURCES) {
    try {
      const { latest, next } = await readTags(url, { fetchImpl, dnsLookupImpl, httpsRequestImpl, timeoutMs });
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
      const safe = /^(超时|不是 JSON|没有响应内容|响应超过 64 KB|缺少有效的 latest 标签|JSON 格式无效|连接或响应无效|目标地址被安全策略拦截|HTTP [1-5]\d\d)$/.test(error?.message)
        ? error.message : '连接失败';
      issues.push(`${label === 'npmjs' ? '官方 npm' : '备用来源'}：${safe}`);
    }
  }
  return { ...base, hasUpdate: false, error: `无法核对 DSH 更新（${issues.join('；')}）` };
}
