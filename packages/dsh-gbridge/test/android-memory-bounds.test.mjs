import test from 'node:test';
import assert from 'node:assert/strict';

import { createGbridgeCore } from '../lib/index.js';
import { SessionNormalizer } from '../lib/normalizer.js';
import { StreamHub } from '../lib/stream-hub.js';

function createStubCtx() {
  return {
    logger: {
      info() {},
      warn() {},
      error() {},
      debug() {},
    },
    get() {
      return null;
    },
  };
}

test('createGbridgeCore tightens normalizer & StreamHub memory budgets on local Android', () => {
  const androidCore = createGbridgeCore(createStubCtx(), { isLocalAndroid: true });
  try {
    assert.equal(androidCore.normalizer.maxCachedToolOutputs, 250);
    assert.equal(androidCore.normalizer.maxCacheBytes, 8 * 1024 * 1024);
    assert.equal(androidCore.hub.replayCapacity, 800);
    assert.equal(androidCore.hub.replayMaxBytes, 2 * 1024 * 1024);
    assert.equal(androidCore.hub.durableReplayMaxBytes, 1024 * 1024);
  } finally {
    androidCore.dispose();
  }

  const desktopCore = createGbridgeCore(createStubCtx(), { isLocalAndroid: false });
  try {
    assert.equal(desktopCore.normalizer.maxCachedToolOutputs, 1000);
    assert.equal(desktopCore.normalizer.maxCacheBytes, 32 * 1024 * 1024);
    assert.equal(desktopCore.hub.replayCapacity, 2000);
    assert.equal(desktopCore.hub.replayMaxBytes, 4 * 1024 * 1024);
    assert.equal(desktopCore.hub.durableReplayMaxBytes, 2 * 1024 * 1024);
  } finally {
    desktopCore.dispose();
  }
});

test('SessionNormalizer bounds turnStats and sessionFailureContexts across long uptime', () => {
  const normalizer = new SessionNormalizer({ maxCachedToolOutputs: 16, maxCacheBytes: 64 * 1024 });
  for (let i = 0; i < 120; i++) {
    const sid = `sess-${i}`;
    normalizer.observeStreamChunk(sid, { type: 'turn/start' });
    normalizer.recordContractViolation(sid, { toolName: 'bash', reason: 'test_shape' });
  }
  assert.ok(normalizer.turnStats.size <= 64, `turnStats leaked: ${normalizer.turnStats.size}`);
  assert.ok(
    normalizer.sessionFailureContexts.size <= 64,
    `sessionFailureContexts leaked: ${normalizer.sessionFailureContexts.size}`,
  );
  assert.ok(normalizer.turnStats.has('sess-119'));
  assert.ok(normalizer.sessionFailureContexts.has('sess-119'));
});

test('StreamHub respects custom replayMaxBytes eviction budget', () => {
  const hub = new StreamHub({
    bootId: 'test-boot',
    gateway: { ready: false, resolvePeer: () => null },
    normalizer: new SessionNormalizer(),
    replayCapacity: 500,
    replayMaxBytes: 4096,
    durableReplayMaxBytes: 2048,
  });
  try {
    const payload = 'x'.repeat(600);
    for (let i = 0; i < 40; i++) {
      hub.publish('session:s1', 'text.delta', { chunk: payload }, { isDelta: true });
    }
    assert.ok(
      hub.ringBytes <= 4096,
      `ringBytes (${hub.ringBytes}) exceeded custom replayMaxBytes (4096)`,
    );
  } finally {
    hub.dispose();
  }
});
