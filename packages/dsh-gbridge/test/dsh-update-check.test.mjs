import assert from 'node:assert/strict';
import test from 'node:test';
import { checkDshRegistryUpdate, DSH_DIST_TAG_SOURCES } from '../lib/dsh-update-check.js';

const json = body => new Response(JSON.stringify(body), { headers: { 'content-type': 'application/json' } });
const latest = { latest: '0.3.0-rc.2', next: '0.3.0-rc.10' };

test('official compact tags compare RC numbers; stable installs do not follow next', async () => {
  const urls = [];
  const fetchImpl = async (url) => { urls.push(url); return json(latest); };
  const stable = await checkDshRegistryUpdate('0.2.2', { fetchImpl });
  assert.deepEqual(urls, [DSH_DIST_TAG_SOURCES[0].url]);
  assert.equal(stable.recommendedVersion, '0.3.0-rc.2');
  assert.equal((await checkDshRegistryUpdate('0.3.0-rc.9', { fetchImpl })).recommendedVersion, '0.3.0-rc.10');
  assert.equal((await checkDshRegistryUpdate('0.3.0', { fetchImpl })).hasUpdate, false);
});

test('official HTML, HTTP error, malformed metadata and timeout fall back to the fixed mirror', async () => {
  const failures = [
    async () => new Response('<html>proxy</html>', { headers: { 'content-type': 'text/html' } }),
    async () => new Response('', { status: 502 }),
    async () => json({ latest: 'bad;tool' }),
    async (_url, { signal }) => new Promise((_, reject) => signal.addEventListener('abort', () => reject(signal.reason))),
  ];
  for (const failed of failures) {
    const fetchImpl = async (url, args) => url === DSH_DIST_TAG_SOURCES[0].url
      ? await failed(url, args) : json({ 'dist-tags': latest });
    const result = await checkDshRegistryUpdate('0.2.2-rc.5', { fetchImpl, timeoutMs: 20 });
    assert.equal(result.source, 'mirror');
    assert.equal(result.recommendedVersion, '0.3.0-rc.10');
  }
});

test('bad or offline sources never claim current is newest or invent a candidate', async () => {
  const fetchImpl = async () => json({ latest: '0.3.0-rc.02' });
  const missing = await checkDshRegistryUpdate('0.2.2-rc.5', { fetchImpl });
  assert.equal(missing.latestVersion, undefined);
  assert.equal(missing.recommendedVersion, undefined);
  assert.match(missing.error, /官方 npm.*备用来源/);
  assert.match((await checkDshRegistryUpdate('检测中', { fetchImpl })).error, /尚未识别/);
  const offline = await checkDshRegistryUpdate('0.3.0-rc.2', { fetchImpl: async () => { throw TypeError('offline'); }});
  assert.equal(offline.hasUpdate, false);
  assert.match(offline.error, /连接或响应无效/);
});

test('build metadata does not rank above the same release and oversized responses are rejected', async () => {
  const metadata = await checkDshRegistryUpdate('v0.3.0-rc.2+fixture',
    { fetchImpl: async () => json({ latest: '0.3.0-rc.2', next: '0.3.0-rc.2' }) });
  assert.equal(metadata.hasUpdate, false);
  const huge = await checkDshRegistryUpdate('0.3.0-rc.2',
    { fetchImpl: async () => json({ latest: '0.4.0', junk: 'x'.repeat(65536) }) });
  assert.match(huge.error, /64 KB/);
});
