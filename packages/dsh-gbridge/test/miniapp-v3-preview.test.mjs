import assert from 'node:assert/strict';
import { createHash } from 'node:crypto';
import { EventEmitter } from 'node:events';
import { mkdtempSync, readFileSync, rmSync, symlinkSync, mkdirSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import test from 'node:test';

import {
  MINIAPP_PROTOCOL_V2,
  MINIAPP_PROTOCOL_V3,
  MINIAPP_SUPPORTED_PROTOCOLS,
  miniAppRoute,
  selectBestMiniAppProtocol,
  supportsMiniAppHotPreview,
  supportsMiniAppProtocol,
  validatePreviewPushPayload,
} from '../lib/miniapp-protocol.js';
import { mountMiniAppTools } from '../lib/miniapp-tools.js';
import { StreamHub } from '../lib/stream-hub.js';

function attachClient(hub, { id = 'grassbag-device', channels = ['host', MINIAPP_PROTOCOL_V3], hello = true } = {}) {
  const ws = new EventEmitter();
  ws.frames = [];
  ws.sendJson = (frame) => ws.frames.push(frame);
  ws.sendText = (text) => ws.sendJson(JSON.parse(text));
  ws.close = () => ws.emit('close');
  hub.attachClient(ws);
  if (hello) {
    ws.emit('message', JSON.stringify({ op: 'hello', v: 1, clientId: id, channels }));
  }
  return ws;
}

function createFixture(t, { workspaceRoot = null } = {}) {
  const hub = new StreamHub({ bootId: 'boot-v3-preview-test' });
  const tools = new Map();
  const registry = {
    register(def) {
      tools.set(def.name, def);
      return () => tools.delete(def.name);
    },
  };
  const bridge = mountMiniAppTools(
    { get: (key) => (key === 'tools' ? registry : null) },
    { hub, workspaceRoot },
  );
  t.after(() => {
    bridge.dispose();
    hub.dispose();
  });
  return { hub, bridge, tools };
}

test('offline v3 pipeline: miniapp_scaffold -> miniapp_validate -> miniapp_package works with zero devices', async (t) => {
  const workDir = mkdtempSync(join(tmpdir(), 'gb-miniapp-v3-pkg-'));
  t.after(() => rmSync(workDir, { recursive: true, force: true }));

  const { bridge, tools } = createFixture(t, { workspaceRoot: workDir });
  assert.equal(bridge.registered, 10);
  assert.equal(bridge.capabilities().ready, false);
  assert.equal(bridge.capabilities().reason, 'offline');
  assert.deepEqual(bridge.capabilities().supportedProtocols, [MINIAPP_PROTOCOL_V3, MINIAPP_PROTOCOL_V2]);

  // 1. Offline scaffold
  const scaffold = await tools.get('miniapp_scaffold').execute({
    template: 'liquid-glass-tool',
    name: 'Offline Focus',
    includeSkill: true,
  });
  assert.equal(scaffold.ok, true);
  assert.equal(scaffold.offline, true);
  assert.equal(scaffold.entryFile, 'index.tsx');
  assert.ok(scaffold.files['script.json']);
  assert.ok(scaffold.files['index.tsx']);
  assert.ok(scaffold.files['skills.ts']);
  assert.ok(Array.isArray(scaffold.recommendedPermissions));

  // 2. Offline validate (valid scaffold passes cleanly)
  const validReport = await tools.get('miniapp_validate').execute({
    files: scaffold.files,
    entryFile: scaffold.entryFile,
    strictDesignAudit: true,
  });
  assert.equal(validReport.ok, true);
  assert.equal(validReport.offline, true);
  assert.equal(validReport.errors.length, 0);
  assert.equal(validReport.designWarnings.length, 0);

  // 2b. Offline validate catches syntax/whitelist/prop/design issues with file:line:col + code + fixHint
  const brokenReport = await tools.get('miniapp_validate').execute({
    files: {
      'script.json': scaffold.files['script.json'],
      'index.tsx': [
        'import { Section, Card, Button } from "scripting";',
        'export default function App() {',
        '  return <Section><Card><Button title="Go" onClick={() => {}} /></Card></Section>;',
        '}',
      ].join('\n'),
    },
    strictDesignAudit: true,
  });
  assert.equal(brokenReport.ok, false);
  assert.ok(brokenReport.errors.some((e) => e.code === 'PROP_WRONG_EVENT_NAME' && e.file === 'index.tsx' && e.line === 3 && e.column > 0 && e.fixHint));
  assert.ok(brokenReport.designWarnings.some((d) => d.code === 'DESIGN_NESTED_CARD' && d.fixHint));

  // 3a. Offline package (in-memory base64)
  const packedMem = await tools.get('miniapp_package').execute({
    files: scaffold.files,
    entryFile: scaffold.entryFile,
  });
  assert.equal(packedMem.ok, true);
  assert.equal(packedMem.offline, true);
  assert.ok(packedMem.bytes > 0);
  assert.equal(packedMem.fileCount, Object.keys(scaffold.files).length);
  assert.match(packedMem.sha256, /^[0-9a-f]{64}$/);
  assert.equal(typeof packedMem.base64, 'string');
  const decodedZip = Buffer.from(packedMem.base64, 'base64');
  assert.equal(decodedZip.length, packedMem.bytes);
  assert.equal(decodedZip.subarray(0, 4).toString('binary'), 'PK\x03\x04');
  assert.equal(createHash('sha256').update(decodedZip).digest('hex'), packedMem.sha256);

  // 3b. Offline package (safe workspace-relative outputPath)
  const packedDisk = await tools.get('miniapp_package').execute({
    files: scaffold.files,
    outputPath: 'dist/offline-focus.scripting',
  });
  assert.equal(packedDisk.ok, true);
  assert.equal(packedDisk.outputPath, 'dist/offline-focus.scripting');
  assert.equal(packedDisk.base64, undefined);
  const onDisk = readFileSync(join(workDir, 'dist', 'offline-focus.scripting'));
  assert.equal(onDisk.length, packedDisk.bytes);
  assert.equal(createHash('sha256').update(onDisk).digest('hex'), packedDisk.sha256);

  // 4. Offline miniapp_preview_push returns clear offline guidance
  const offlinePreview = await tools.get('miniapp_preview_push').execute({
    previewSessionId: 'pv-offline-1',
    files: scaffold.files,
  });
  assert.equal(offlinePreview.ok, false);
  assert.equal(offlinePreview.code, 'offline');
  assert.ok(offlinePreview.fallbackTools.includes('miniapp_validate'));
});

test('miniapp_preview_push succeeds on online miniapp:v3 device and returns telemetry', async (t) => {
  const { hub, bridge, tools } = createFixture(t);
  const v3Client = attachClient(hub, {
    id: 'grassbag-ios-v3',
    channels: ['host', MINIAPP_PROTOCOL_V3, MINIAPP_PROTOCOL_V2],
  });

  const caps = bridge.capabilities();
  assert.equal(caps.ready, true);
  assert.equal(caps.protocol, 3);
  assert.equal(caps.channel, MINIAPP_PROTOCOL_V3);
  assert.equal(caps.hotPreviewSupported, true);

  const pending = tools.get('miniapp_preview_push').execute({
    previewSessionId: 'sess_hot-1',
    files: {
      'index.tsx': 'import { Text } from "scripting"; export default function App() { return <Text>Hi</Text>; }',
    },
    captureTelemetry: 1,
    resetStorage: 0,
  });

  const rpcFrame = v3Client.frames.at(-1);
  assert.equal(rpcFrame.type, 'miniapp.rpc');
  assert.equal(rpcFrame.data.op, 'preview_push');
  assert.equal(rpcFrame.data.protocol, 3);
  assert.equal(rpcFrame.data.requiredProtocol, MINIAPP_PROTOCOL_V3);
  assert.equal(rpcFrame.data.payload.previewSessionId, 'sess_hot-1');
  assert.equal(rpcFrame.data.payload.captureTelemetry, true);
  assert.equal(rpcFrame.data.payload.resetStorage, false);

  const telemetryReply = {
    ok: true,
    previewSessionId: 'sess_hot-1',
    renderMs: 11,
    consoleLogs: [{ level: 'warn', message: 'sample warn' }],
    layoutWarnings: [],
    uiOutline: '<Text "Hi">',
    errors: [],
    previewActive: true,
    transient: true,
  };
  assert.equal(bridge.resolveRpcResult(rpcFrame.data.callId, telemetryReply), true);
  const result = await pending;
  assert.deepEqual(result, telemetryReply);

  // Verify projection preserves preview consoleLogs for miniapp_preview_push
  const rendered = tools.get('miniapp_preview_push').output.render({}, result);
  assert.ok(rendered[0].text.includes('sample warn'));
  assert.ok(rendered[0].text.includes('"renderMs":11'));
});

test('miniapp:v2-only device gracefully downgrades miniapp_preview_push while preserving all 6 v2 tools', async (t) => {
  const { hub, bridge, tools } = createFixture(t);
  const v2Client = attachClient(hub, {
    id: 'grassbag-v2-legacy',
    channels: ['host', MINIAPP_PROTOCOL_V2],
  });

  const caps = bridge.capabilities();
  assert.equal(caps.ready, true);
  assert.equal(caps.protocol, 2);
  assert.equal(caps.channel, MINIAPP_PROTOCOL_V2);
  assert.equal(caps.hotPreviewSupported, false);

  // preview_push must return structured downgrade error and NOT send any frame to v2 client
  const framesBefore = v2Client.frames.length;
  const previewRes = await tools.get('miniapp_preview_push').execute({
    previewSessionId: 'pv-v2-check',
    files: { 'index.tsx': 'export default function App() { return null; }' },
  });
  assert.equal(previewRes.ok, false);
  assert.equal(previewRes.code, 'PREVIEW_PUSH_UNSUPPORTED_ON_V2');
  assert.equal(previewRes.currentProtocol, MINIAPP_PROTOCOL_V2);
  assert.equal(previewRes.requiredProtocol, MINIAPP_PROTOCOL_V3);
  assert.deepEqual(previewRes.fallbackTools, ['miniapp_validate', 'miniapp_build']);
  assert.equal(v2Client.frames.length, framesBefore);

  // All 6 original v2 tools still work 100% over protocol 2
  const v2Calls = [
    ['miniapp_list', {}, { ok: true, apps: [], skills: [] }],
    ['miniapp_inspect', { appId: 'demo' }, { ok: true, app: { id: 'demo', revision: 1 } }],
    ['miniapp_build', { files: { 'index.tsx': 'export default function App(){return null;}' }, previewOnly: true }, { ok: true, saved: false }],
    ['miniapp_test', { appId: 'demo' }, { ok: true, report: { passed: true } }],
    ['miniapp_open', { appId: 'demo', mode: 'ide' }, { ok: true, mode: 'ide' }],
    ['miniapp_call_skill', { appId: 'demo', skillId: 'run', args: {} }, { ok: true, summary: 'done' }],
  ];
  for (const [toolName, args, reply] of v2Calls) {
    const p = tools.get(toolName).execute(args);
    const frame = v2Client.frames.at(-1);
    assert.equal(frame.type, 'miniapp.rpc');
    assert.equal(frame.data.protocol, 2);
    assert.equal(bridge.resolveRpcResult(frame.data.callId, reply), true);
    const out = await p;
    assert.equal(out.ok, true, `${toolName} should succeed on v2`);
  }
});

test('StreamHub prioritizes miniapp:v3 over miniapp:v2 and falls back smoothly to v2 when v3 disconnects', async (t) => {
  const { hub, bridge, tools } = createFixture(t);
  const observer = attachClient(hub, { id: 'observer-web', channels: ['host'] });
  const v2Client = attachClient(hub, { id: 'grassbag-v2', channels: ['host', MINIAPP_PROTOCOL_V2] });
  const v3Client = attachClient(hub, { id: 'grassbag-v3', channels: ['host', MINIAPP_PROTOCOL_V3, MINIAPP_PROTOCOL_V2] });

  // Protocol helper checks
  const clients = [...hub.clients.values()];
  const cObs = clients.find((c) => c.clientId === 'observer-web');
  const cV2 = clients.find((c) => c.clientId === 'grassbag-v2');
  const cV3 = clients.find((c) => c.clientId === 'grassbag-v3');
  assert.deepEqual(MINIAPP_SUPPORTED_PROTOCOLS, [MINIAPP_PROTOCOL_V3, MINIAPP_PROTOCOL_V2]);
  assert.equal(selectBestMiniAppProtocol(cObs), null);
  assert.equal(selectBestMiniAppProtocol(cV2), MINIAPP_PROTOCOL_V2);
  assert.equal(selectBestMiniAppProtocol(cV3), MINIAPP_PROTOCOL_V3);
  assert.equal(supportsMiniAppProtocol(cV2, MINIAPP_PROTOCOL_V2), true);
  assert.equal(supportsMiniAppProtocol(cV2, MINIAPP_PROTOCOL_V3), false);
  assert.equal(supportsMiniAppHotPreview(cV2), false);
  assert.equal(supportsMiniAppProtocol(cV3, MINIAPP_PROTOCOL_V2), true);
  assert.equal(supportsMiniAppProtocol(cV3, MINIAPP_PROTOCOL_V3), true);
  assert.equal(supportsMiniAppHotPreview(cV3), true);

  // With both v2 and v3 online, route picks v3
  const v2Frames0 = v2Client.frames.length;
  const obsFrames0 = observer.frames.length;
  const pPreview = tools.get('miniapp_preview_push').execute({
    previewSessionId: 'priority-1',
    files: { 'index.tsx': 'export default function App() { return null; }' },
  });
  const frameToV3 = v3Client.frames.at(-1);
  assert.equal(frameToV3.type, 'miniapp.rpc');
  assert.equal(frameToV3.data.op, 'preview_push');
  assert.equal(v2Client.frames.length, v2Frames0);
  assert.equal(observer.frames.length, obsFrames0);
  bridge.resolveRpcResult(frameToV3.data.callId, { ok: true, previewActive: true });
  assert.equal((await pPreview).ok, true);

  // Two v3 devices online -> ambiguous (never picks randomly)
  const v3Second = attachClient(hub, { id: 'grassbag-v3-b', channels: ['host', MINIAPP_PROTOCOL_V3] });
  assert.equal(miniAppRoute(hub, { requiredProtocol: MINIAPP_PROTOCOL_V3 }).reason, 'ambiguous');
  assert.equal(miniAppRoute(hub).reason, 'ambiguous');
  v3Second.close();

  // When v3 disconnects, normal v2 RPC falls back smoothly to v2
  v3Client.close();
  assert.equal(bridge.capabilities().protocol, 2);
  const pInspect = tools.get('miniapp_inspect').execute({ appId: 'demo' });
  const frameToV2 = v2Client.frames.at(-1);
  assert.equal(frameToV2.type, 'miniapp.rpc');
  assert.equal(frameToV2.data.op, 'inspect');
  assert.equal(frameToV2.data.protocol, 2);
  bridge.resolveRpcResult(frameToV2.data.callId, { ok: true, app: { id: 'demo' } });
  assert.equal((await pInspect).ok, true);
});

test('security guards block invalid previewSessionId, oversized payloads, and package path traversal', async (t) => {
  const baseDir = mkdtempSync(join(tmpdir(), 'gb-miniapp-sec-'));
  const workDir = join(baseDir, 'workspace');
  const outsideDir = join(baseDir, 'outside');
  mkdirSync(workDir, { recursive: true });
  mkdirSync(outsideDir, { recursive: true });
  symlinkSync(outsideDir, join(workDir, 'escape-link'));
  t.after(() => rmSync(baseDir, { recursive: true, force: true }));

  const { tools } = createFixture(t, { workspaceRoot: workDir });

  // Invalid previewSessionId values
  for (const badId of ['../escape', 'has space', 'a/b', 'x'.repeat(65), '-leading-dash', 'bad\nchar']) {
    const res = await tools.get('miniapp_preview_push').execute({
      previewSessionId: badId,
      files: { 'index.tsx': 'export default function App(){return null;}' },
    });
    assert.equal(res.ok, false, `expected reject for previewSessionId=${JSON.stringify(badId)}`);
    assert.equal(res.code, 'INVALID_PREVIEW_SESSION_ID');
  }

  // Empty files, unsafe path, oversized single file (> 2 MiB), duplicate case path
  assert.equal(validatePreviewPushPayload({ files: {} }).code, 'EMPTY_FILES');
  assert.equal(validatePreviewPushPayload({ files: { '../evil.tsx': 'x' } }).code, 'UNSAFE_PATH');
  assert.equal(validatePreviewPushPayload({ files: { '/abs.tsx': 'x' } }).code, 'UNSAFE_PATH');
  assert.equal(
    validatePreviewPushPayload({ files: { 'Index.tsx': 'a', 'index.tsx': 'b' } }).code,
    'DUPLICATE_PATH',
  );
  assert.equal(
    validatePreviewPushPayload({ files: { 'big.tsx': 'a'.repeat(2 * 1024 * 1024 + 1) } }).code,
    'FILE_TOO_LARGE',
  );

  // Path traversal & symlink escape blocked in miniapp_package outputPath
  const validFiles = { 'index.tsx': 'export default function App(){return null;}' };
  for (const badOut of ['../escape.scripting', '/tmp/abs.scripting', 'a/../../outside.scripting', 'escape-link/pwn.scripting', 'dir\\bad.scripting']) {
    const res = await tools.get('miniapp_package').execute({
      files: validFiles,
      outputPath: badOut,
    });
    assert.equal(res.ok, false, `expected block for outputPath=${JSON.stringify(badOut)}`);
    assert.equal(res.code, 'UNSAFE_OUTPUT_PATH');
  }
});
