import { request as httpRequest } from 'node:http';
import { existsSync } from 'node:fs';
import {
  imageExtensionForMediaType,
  normalizeImageMediaType,
  sanitizeToolContentBlocks,
  toCanonicalImageAttachmentRef,
  validateToolContentBlock,
} from './content-contract.js';
import { ignoreCleanupError, logSuppressed } from './diagnostics.js';

const PHONE_TOOL_DEFS = [
  {
    name: 'phone_batch',
    description:
      'Execute a sequence of up to 12 deterministic Android UI actions in ONE turn (e.g. open -> tap -> type -> submit -> scroll), auto-settling between steps and returning the final compact screen tree (or screenshot) at the end. Preferred over single-step loops to minimize latency; every step is still guarded by native SafetyGate.',
    properties: {
      actions: {
        type: 'array',
        description:
          'Ordered list of actions (max 12). Each item has `type`: "open" | "tap" | "long_press" | "type" | "swipe" | "scroll" | "key" | "wait" plus its fields (e.g. {type:"tap", nodeId:"n4"}, {type:"type", nodeId:"n5", text:"hello", submit:true}, {type:"scroll", direction:"down", pages:1}, {type:"key", action:"back"}).',
        items: { type: 'object', additionalProperties: true },
      },
      observe: {
        type: 'string',
        enum: ['diff', 'full', 'both', 'screenshot', 'none'],
        description:
          'Observation appended after the batch settles: "diff" (default compact AX tree or diff), "full" (force full AX tree), "both" (AX tree + screenshot), "screenshot", or "none".',
      },
      display: {
        type: 'string',
        enum: ['auto', 'virtual', 'main'],
        description: 'Target display: "auto" (follows the selected mode), "virtual", or "main" only for an already authorized main-screen task.',
      },
      stopOnError: {
        type: 'boolean',
        description: 'Stop executing remaining steps if one fails or is blocked (default true).',
      },
    },
    required: ['actions'],
  },
  {
    name: 'phone_screen',
    description:
      'Read current Android screen accessibility tree through SafetyGate in compact Codex-style indented text with clickable nodeIds (n0, n1...). Defaults to incremental diff when unchanged app/display to minimize tokens; pass full=true for a complete tree or includeScreenshot=true to attach a visual frame in the same call.',
    properties: {
      maxNodes: { type: 'integer', description: 'Maximum UI nodes to return (default 120).' },
      full: { type: 'boolean', description: 'Return full tree instead of incremental diff (default false).' },
      disableDiff: { type: 'boolean', description: 'Alias for full=true.' },
      includeScreenshot: {
        type: 'boolean',
        description: 'Also capture and attach a compact JPEG screenshot in the same call (default false; auto-enabled on canvas/WebView blind spots).',
      },
      format: {
        type: 'string',
        enum: ['compact', 'json'],
        description: 'Output format: "compact" indented text (default, 75% fewer tokens) or legacy "json" elements array.',
      },
      display: {
        type: 'string',
        enum: ['auto', 'virtual', 'main'],
        description: 'Target display: "auto" (default), "virtual", or "main" only for an already authorized main-screen task.',
      },
    },
  },
  {
    name: 'phone_screenshot',
    description:
      'Capture a compact JPEG screenshot of the target Android screen (sub-15ms zero-throttle capture on virtual display; Android 11+ auto-hides HUD on main display). Set includeScreen=true to also receive the compact AX tree.',
    properties: {
      maxWidth: { type: 'integer', description: 'Max image width in pixels (default 720).' },
      quality: { type: 'integer', description: 'JPEG quality 35-90 (default 68).' },
      includeScreen: { type: 'boolean', description: 'Also return compact AX tree with nodeIds alongside the screenshot (default false).' },
      display: {
        type: 'string',
        enum: ['auto', 'virtual', 'main'],
        description: 'Target display: "auto" (default), "virtual", or "main" only for an already authorized main-screen task.',
      },
    },
  },
  {
    name: 'phone_apps',
    description: 'List installed launchable Android apps (display name + package name). Optional fuzzy query filter.',
    properties: {
      query: { type: 'string', description: 'Optional Chinese or English app name / package filter.' },
    },
  },
  {
    name: 'phone_tap',
    description:
      'Tap an element by nodeId from phone_screen (preferred) or screen coordinates (x, y) through native SafetyGate. Automatically waits for UI to settle and returns updated compact screen state unless observe=false.',
    properties: {
      nodeId: { type: 'string', description: 'Element nodeId from latest phone_screen (e.g. "n5").' },
      x: { type: 'number', description: 'Horizontal screen coordinate in pixels.' },
      y: { type: 'number', description: 'Vertical screen coordinate in pixels.' },
      observe: { type: 'boolean', description: 'Auto-settle and include updated compact screen state/diff (default true).' },
      includeScreenshot: { type: 'boolean', description: 'Include screenshot in the post-action observation (default false).' },
      display: { type: 'string', enum: ['auto', 'virtual', 'main'] },
    },
  },
  {
    name: 'phone_long_press',
    description:
      'Long-press an element by nodeId or screen coordinates (x, y) through native SafetyGate. Auto-settles and returns updated screen state unless observe=false.',
    properties: {
      nodeId: { type: 'string', description: 'Element nodeId from latest phone_screen.' },
      x: { type: 'number', description: 'Horizontal screen coordinate in pixels.' },
      y: { type: 'number', description: 'Vertical screen coordinate in pixels.' },
      durationMs: { type: 'integer', description: 'Hold duration in ms (default 650).' },
      observe: { type: 'boolean', description: 'Auto-settle and include updated compact screen state/diff (default true).' },
      display: { type: 'string', enum: ['auto', 'virtual', 'main'] },
    },
  },
  {
    name: 'phone_scroll',
    description:
      'Semantically scroll the current Android screen or a scrollable container (up/down/left/right) by page fraction. Auto-settles and returns updated compact screen state.',
    properties: {
      direction: {
        type: 'string',
        enum: ['up', 'down', 'left', 'right'],
        description: 'Content scroll direction ("down" reveals lower items, "up" reveals upper items).',
      },
      pages: { type: 'number', description: 'Scroll distance in screen pages (0.25-2.5, default 0.75).' },
      nodeId: { type: 'string', description: 'Optional scrollable container nodeId from phone_screen.' },
      observe: { type: 'boolean', description: 'Auto-settle and include updated compact screen state/diff (default true).' },
      display: { type: 'string', enum: ['auto', 'virtual', 'main'] },
    },
    required: ['direction'],
  },
  {
    name: 'phone_swipe',
    description:
      'Swipe from (x1, y1) to (x2, y2) on the Android display through SafetyGate. Auto-settles and returns updated compact screen state unless observe=false.',
    properties: {
      x1: { type: 'number', description: 'Start X coordinate in pixels.' },
      y1: { type: 'number', description: 'Start Y coordinate in pixels.' },
      x2: { type: 'number', description: 'End X coordinate in pixels.' },
      y2: { type: 'number', description: 'End Y coordinate in pixels.' },
      durationMs: { type: 'integer', description: 'Swipe duration in milliseconds (default 260).' },
      observe: { type: 'boolean', description: 'Auto-settle and include updated compact screen state/diff (default true).' },
      display: { type: 'string', enum: ['auto', 'virtual', 'main'] },
    },
    required: ['x1', 'y1', 'x2', 'y2'],
  },
  {
    name: 'phone_key',
    description:
      'Press an Android system navigation action (back, home, recents, notifications). On virtual display, back/home stay isolated to the virtual screen without disturbing the user.',
    properties: {
      action: { type: 'string', enum: ['back', 'home', 'recents', 'notifications'] },
      observe: { type: 'boolean', description: 'Auto-settle and include updated compact screen state/diff (default true).' },
      display: { type: 'string', enum: ['auto', 'virtual', 'main'] },
    },
    required: ['action'],
  },
  {
    name: 'phone_type',
    description:
      'Type text into a targeted input field (pass nodeId or x/y to tap+focus+type in ONE step, or omit to use currently focused field; password/OTP fields blocked by SafetyGate). Set submit=true to press IME Enter/Search immediately and auto-return updated screen state.',
    properties: {
      text: { type: 'string', description: 'Text to enter into the editable field.' },
      nodeId: { type: 'string', description: 'Optional input field nodeId from latest phone_screen to target directly without a separate phone_tap.' },
      x: { type: 'number', description: 'Optional horizontal coordinate to focus before typing.' },
      y: { type: 'number', description: 'Optional vertical coordinate to focus before typing.' },
      submit: { type: 'boolean', description: 'Optional: press IME Enter/Search action after typing (default false).' },
      observe: { type: 'boolean', description: 'Auto-settle and include updated compact screen state/diff (default true).' },
      display: { type: 'string', enum: ['auto', 'virtual', 'main'] },
    },
    required: ['text'],
  },
  {
    name: 'phone_open',
    description:
      'Open an Android app by display name (appName, e.g. "计算器"/"微信"), package name, or http(s) URL through SafetyGate. Automatically waits for the app window to appear and returns its initial compact screen tree (runs on isolated virtual display automatically when virtual screen mode is enabled).',
    properties: {
      appName: { type: 'string', description: 'Human-readable app name (fuzzy matched against installed apps).' },
      package: { type: 'string', description: 'Android application package name (e.g. com.android.chrome).' },
      url: { type: 'string', description: 'HTTP or HTTPS URL to open.' },
      observe: { type: 'boolean', description: 'Auto-wait for target window and return initial compact screen tree (default true).' },
      includeScreenshot: { type: 'boolean', description: 'Also include an initial screenshot (default false).' },
      display: { type: 'string', enum: ['auto', 'virtual', 'main'] },
    },
  },
  {
    name: 'phone_virtual_display',
    description:
      'Manage GrassBag isolated background virtual display and its floating Liquid Glass monitor window (run apps without occupying the user physical screen).',
    properties: {
      action: {
        type: 'string',
        enum: ['status', 'start', 'stop', 'show_monitor', 'hide_monitor'],
        description: 'Query status, start/stop the virtual display or toggle preview. Only the user can return to the main screen through the native control window.',
      },
    },
    required: ['action'],
  },
  {
    name: 'phone_intent',
    description: 'Invoke an Android system shortcut (alarm, timer, calendar, share, navigation) in main-screen mode only. In virtual mode do not use this tool or automatically switch to main.',
    properties: {
      kind: { type: 'string', enum: ['alarm', 'timer', 'calendar', 'share', 'navigation'] },
      hour: { type: 'integer' },
      minute: { type: 'integer' },
      seconds: { type: 'integer' },
      label: { type: 'string' },
      title: { type: 'string' },
      description: { type: 'string' },
      text: { type: 'string' },
      query: { type: 'string' },
    },
    required: ['kind'],
  },
  {
    name: 'phone_wait',
    description:
      'Wait briefly (100-10000ms) ONLY for long network loads or animations. Ordinary UI transitions already auto-settle inside phone_open/phone_tap/phone_batch — do not call phone_wait between normal actions.',
    properties: {
      ms: { type: 'integer', description: 'Wait duration in milliseconds (default 1000).' },
      observe: { type: 'boolean', description: 'Return updated compact screen state after waiting (default true).' },
      display: { type: 'string', enum: ['auto', 'virtual', 'main'] },
    },
  },
  {
    name: 'phone_handoff',
    description: 'Pause and display a native overlay card asking the human user to complete a sensitive/manual step (passwords, OTP, payment, system settings), then resume when they tap Continue.',
    properties: {
      message: { type: 'string', description: 'Clear Chinese instruction shown on the floating handoff card.' },
    },
  },
  {
    name: 'phone_return_app',
    description: 'Bring GrassBag app back to the foreground immediately (Note: GrassBag also returns automatically when the turn finishes; unnecessary when operating on the virtual display).',
    properties: {
      summary: { type: 'string', description: 'Optional brief Chinese completion summary shown on the floating island.' },
    },
  },
];

const PHONE_CONTROL_SYSTEM_GUIDANCE = [
  '## Android Phone Control (Fast Codex-Style Loop)',
  '- Minimize round trips: use `phone_batch` to chain deterministic steps (e.g. open/tap/type/submit/scroll) in ONE call whenever the next steps are predictable.',
  '- Zero blind waits: `phone_open`, `phone_tap`, `phone_type`, `phone_scroll`, `phone_key`, and `phone_batch` already auto-settle via native UI events and return the fresh compact AX tree/diff. Do NOT insert `phone_wait` or a separate `phone_screen` call after them unless waiting for a slow network load.',
  '- Prefer element `nodeId` (`n0`, `n1`...) and `phone_type(nodeId, text, submit)` over coordinate tapping. Use `phone_screen(full: true)` only when you need a complete refresh after a diff, and request screenshots (`includeScreenshot: true` or `phone_screenshot`) only when visual layout, images, or canvas/WebView content is needed.',
  '- Virtual Display: when virtual mode is enabled, `display: "auto"` targets it. If Android refuses or the app window cannot be verified there, treat that as a failure; do not automatically retry on the main screen. Only the user can use “切回主屏” in the native virtual-screen window. If a handoff is needed, wait for the user; do not switch or retry on the main screen yourself. A temporary frame-not-ready result does not mean the virtual display was closed.',
  '- Android system shortcuts (`phone_intent`) cannot target a virtual display. If the tool says `system_intent_requires_main_display`, nothing was launched; stop and tell the user. Never switch to the main screen to retry by yourself.',
  '- Resilience: if a phone tool ever returns a transient reload error, retry the same call once before diagnosing.',
].join('\n');

/**
 * Render and strictly contract-validate a phone tool's structured execution result into
 * canonical DSH content blocks (`text` / durable `image` attachment ref).
 * Exported so unit & round-trip tests can verify fail-closed payload validation directly.
 */
export function renderPhoneToolOutput(toolName, value, { logger, onViolation } = {}) {
  const formatTextSummary = (meta) => {
    if (!meta || typeof meta !== 'object') return JSON.stringify(meta ?? {});
    const rawTree = typeof meta.tree === 'string' && meta.tree.trim().length > 0
      ? meta.tree
      : (typeof meta.screenTree === 'string' && meta.screenTree.trim().length > 0 ? meta.screenTree : null);
    if (!rawTree) return JSON.stringify(meta);
    const { tree: _t, screenTree: _st, ...rest } = meta;
    const header = JSON.stringify(rest);
    return `${header}\n${rawTree}`;
  };

  let candidateBlocks;
  if (value && typeof value === 'object') {
    const rawAttachment = value.image ?? value.attachment;
    const attachment = toCanonicalImageAttachmentRef(rawAttachment);
    if (attachment) {
      const { image: _img, attachment: _att, base64: _b64, ...meta } = value;
      const summary = {
        ...meta,
        width: meta.width ?? attachment.width,
        height: meta.height ?? attachment.height,
        mediaType: attachment.mediaType,
        bytes: attachment.bytes,
      };
      candidateBlocks = [
        { type: 'text', text: formatTextSummary(summary) },
        { type: 'image', attachment },
      ];
    } else if (rawAttachment && typeof rawAttachment === 'object') {
      // Malformed attachment object without valid attachmentId — let contract guard log & block cleanly.
      const { image: _img, attachment: _att, base64: _b64, ...meta } = value;
      candidateBlocks = [
        { type: 'text', text: formatTextSummary(meta) },
        { type: 'image', attachment: rawAttachment },
      ];
    } else if (typeof value.base64 === 'string') {
      // Never emit an inline `{ type: 'image', data, mimeType }` block without a durable
      // `attachment` ref — `dsh-llm-pi-ai` and `dsh-llm-deepseek` crash when replaying it!
      const { base64: _b64, ...meta } = value;
      logger?.warn?.(
        `[gbridge:phone-tools] ${toolName} stripped unpersisted inline base64 payload before DSH render`,
      );
      candidateBlocks = [
        { type: 'text', text: formatTextSummary(meta) },
      ];
    } else {
      candidateBlocks = [
        { type: 'text', text: formatTextSummary(value) },
      ];
    }
  } else {
    candidateBlocks = [
      { type: 'text', text: typeof value === 'string' ? value : JSON.stringify(value ?? {}) },
    ];
  }
  return sanitizeToolContentBlocks(toolName, candidateBlocks, { logger, onViolation });
}

/**
 * Zero-patch native Phone Control tool bridge for Android local hosts.
 * Activates ONLY when GBRIDGE_PHONE_SOCKET and GBRIDGE_PHONE_TOKEN are provided.
 *
 * Confirmation & handoff are handled NATIVELY on Android via `TYPE_ACCESSIBILITY_OVERLAY`
 * (`PhoneOverlayController`), so phone control works reliably outside GrassBag in BOTH
 * `workspace-write` and `danger-full-access` modes with zero DSH approval deadlock!
 */
const DEFAULT_MAX_DAEMON_RESPONSE_BYTES = 16 * 1024 * 1024;
const DEFAULT_KEEPALIVE_RETRY_BASE_MS = 2_000;
const DEFAULT_KEEPALIVE_RETRY_MAX_MS = 30_000;

export function mountPhoneTools(
  ctx,
  {
    socketPath,
    token,
    logger,
    onContractViolation,
    request = httpRequest,
    maxResponseBytes = DEFAULT_MAX_DAEMON_RESPONSE_BYTES,
    keepaliveRetryBaseMs = DEFAULT_KEEPALIVE_RETRY_BASE_MS,
    keepaliveRetryMaxMs = DEFAULT_KEEPALIVE_RETRY_MAX_MS,
  } = {},
) {
  if (!socketPath || !token) {
    return { active: false, registered: 0, reason: 'not-android-host', dispose: () => {} };
  }
  const resolvedMaxResponseBytes = Number.isInteger(maxResponseBytes) && maxResponseBytes > 0
    ? maxResponseBytes
    : DEFAULT_MAX_DAEMON_RESPONSE_BYTES;
  const resolvedKeepaliveRetryBaseMs = Number.isFinite(keepaliveRetryBaseMs) && keepaliveRetryBaseMs > 0
    ? keepaliveRetryBaseMs
    : DEFAULT_KEEPALIVE_RETRY_BASE_MS;
  const resolvedKeepaliveRetryMaxMs = Number.isFinite(keepaliveRetryMaxMs) && keepaliveRetryMaxMs >= resolvedKeepaliveRetryBaseMs
    ? keepaliveRetryMaxMs
    : Math.max(resolvedKeepaliveRetryBaseMs, DEFAULT_KEEPALIVE_RETRY_MAX_MS);
  if (!existsSync(socketPath)) {
    logger?.info?.(`[gbridge] phone socket not yet created at ${socketPath}; tools registered lazily`);
  }

  const disposers = [];
  const activeTurnBySession = new Map();
  const trackedActiveJobs = new Set();
  const phoneActiveSessions = new Set();
  let hasUsedPhoneToolInWave = false;
  let keepaliveTimer = null;
  let lastReportedActive = false;
  let lastReportedTurns = 0;
  let lastReportedJobs = 0;

  // Cancel any deferred `active: false` keepalive release scheduled by a previous instance during Cordis reload!
  const pendingDisposeMap = globalThis[Symbol.for('grassbag.phone.disposeRelease')];
  if (pendingDisposeMap?.has?.(socketPath)) {
    clearTimeout(pendingDisposeMap.get(socketPath));
    pendingDisposeMap.delete(socketPath);
  }

  const isTerminalJobStatus = (rawStatus) => {
    const s = String(rawStatus || '').trim().toLowerCase();
    return s === 'completed' ||
      s === 'done' ||
      s === 'finished' ||
      s === 'success' ||
      s === 'succeeded' ||
      s === 'failed' ||
      s === 'error' ||
      s === 'killed' ||
      s === 'exited' ||
      s === 'stopped' ||
      s === 'cancelled' ||
      s === 'canceled' ||
      s === 'aborted';
  };

  const isRunningJobStatus = (rawStatus) => {
    const s = String(rawStatus || '').trim().toLowerCase();
    return s === 'running' || s === 'starting' || s === 'queued' || s === 'pending' || s === 'active';
  };

  const countActiveJobs = () => {
    const activeIds = new Set(trackedActiveJobs);
    try {
      const jobsSvc = ctx.get?.('jobs');
      const list = typeof jobsSvc?.list === 'function' ? jobsSvc.list() : [];
      if (Array.isArray(list)) {
        const seenFromService = new Set();
        for (const j of list) {
          if (!j || typeof j !== 'object') continue;
          const jid = String(j.id ?? j.jobId ?? '');
          const status = j.status ?? j.state ?? (j.running === true ? 'running' : '');
          if (jid) seenFromService.add(jid);
          if (j.running === true || isRunningJobStatus(status)) {
            if (jid) {
              activeIds.add(jid);
              trackedActiveJobs.add(jid);
            } else {
              activeIds.add(`__anon_${activeIds.size}`);
            }
          } else if (jid && isTerminalJobStatus(status)) {
            activeIds.delete(jid);
            trackedActiveJobs.delete(jid);
          }
        }
        // Reconcile any tracked job IDs removed from the live service registry as finished
        // (including when `jobsSvc.list()` returns `[]` after the final running job completes!).
        if (typeof jobsSvc?.list === 'function') {
          for (const tracked of [...trackedActiveJobs]) {
            if (!seenFromService.has(tracked)) {
              trackedActiveJobs.delete(tracked);
              activeIds.delete(tracked);
            }
          }
        }
      }
    } catch (err) {
      logSuppressed(logger, 'phone-tools', err, { level: 'debug', detail: 'jobs.list() probe failed during keepalive' });
    }
    return activeIds.size;
  };

  const ensureKeepaliveHeartbeat = (activeCount) => {
    if (activeCount > 0) {
      if (!keepaliveTimer) {
        keepaliveTimer = setInterval(() => {
          syncKeepaliveState('heartbeat', { force: true });
        }, 90_000);
        keepaliveTimer.unref?.();
      }
    } else if (keepaliveTimer) {
      clearInterval(keepaliveTimer);
      keepaliveTimer = null;
    }
  };

  let keepaliveRetryTimer = null;
  let keepaliveRetryAttempt = 0;
  let phoneStateDisposed = false;
  let keepaliveInFlight = false;
  let keepaliveDirty = false;
  let pendingKeepaliveMeta = { reason: '', force: false, sessionId: null, turnId: null };
  const MAX_STALE_TURN_MS = 15 * 60 * 1000;

  const pruneStaleActiveTurns = () => {
    if (activeTurnBySession.size === 0) return;
    const cutoff = Date.now() - MAX_STALE_TURN_MS;
    for (const [sid, entry] of activeTurnBySession.entries()) {
      const touchedAt = typeof entry === 'object' && entry ? entry.touchedAt : 0;
      if (touchedAt > 0 && touchedAt < cutoff) {
        activeTurnBySession.delete(sid);
        phoneActiveSessions.delete(sid);
      }
    }
  };

  const flushKeepaliveLoop = () => {
    if (phoneStateDisposed || keepaliveInFlight || !keepaliveDirty) return;
    pruneStaleActiveTurns();
    const meta = pendingKeepaliveMeta;
    keepaliveDirty = false;
    pendingKeepaliveMeta = { reason: '', force: false, sessionId: null, turnId: null };

    const activeTurns = activeTurnBySession.size;
    const activeJobs = countActiveJobs();
    const active = activeTurns > 0 || activeJobs > 0;
    const changed = active !== lastReportedActive ||
      activeTurns !== lastReportedTurns ||
      activeJobs !== lastReportedJobs;
    ensureKeepaliveHeartbeat(activeTurns + activeJobs);
    if (!meta.force && !changed) return;
    if (!active && !lastReportedActive && !changed) return;
    if (keepaliveRetryTimer) {
      clearTimeout(keepaliveRetryTimer);
      keepaliveRetryTimer = null;
    }

    keepaliveInFlight = true;
    callDaemon('/v1/keepalive', {
      active,
      activeTurns,
      activeJobs,
      ...(meta.reason ? { reason: meta.reason } : {}),
      ...(meta.sessionId ? { sessionId: meta.sessionId } : {}),
      ...(meta.turnId ? { turnId: meta.turnId } : {}),
    }, undefined, 8_000)
      .then(() => {
        // Commit reported state strictly AFTER Android PhoneControlDaemon acknowledges it!
        keepaliveRetryAttempt = 0;
        lastReportedActive = active;
        lastReportedTurns = activeTurns;
        lastReportedJobs = activeJobs;
      })
      .catch((err) => {
        logSuppressed(logger, 'phone-tools', err, { level: 'debug', detail: `keepalive sync (${meta.reason || 'state'}) failed, retrying` });
        if (!phoneStateDisposed && !keepaliveRetryTimer) {
          const delayMs = Math.min(
            resolvedKeepaliveRetryMaxMs,
            resolvedKeepaliveRetryBaseMs * (2 ** Math.min(keepaliveRetryAttempt, 10)),
          );
          keepaliveRetryAttempt += 1;
          keepaliveRetryTimer = setTimeout(() => {
            keepaliveRetryTimer = null;
            syncKeepaliveState('retry', { force: true });
          }, delayMs);
          keepaliveRetryTimer.unref?.();
        }
      })
      .finally(() => {
        keepaliveInFlight = false;
        if (keepaliveDirty && !phoneStateDisposed) {
          flushKeepaliveLoop();
        }
      });
  };

  const syncKeepaliveState = (reason = '', { force = false, sessionId = null, turnId = null } = {}) => {
    if (phoneStateDisposed) return false;
    pruneStaleActiveTurns();
    const activeTurns = activeTurnBySession.size;
    const activeJobs = countActiveJobs();
    const active = activeTurns > 0 || activeJobs > 0;
    const changed = active !== lastReportedActive ||
      activeTurns !== lastReportedTurns ||
      activeJobs !== lastReportedJobs;
    ensureKeepaliveHeartbeat(activeTurns + activeJobs);
    if (!force && !changed && !keepaliveInFlight) return false;
    if (!active && !lastReportedActive && !changed && !keepaliveInFlight) return false;

    keepaliveDirty = true;
    pendingKeepaliveMeta = {
      reason: reason || pendingKeepaliveMeta.reason,
      force: Boolean(force || pendingKeepaliveMeta.force),
      sessionId: sessionId ?? pendingKeepaliveMeta.sessionId,
      turnId: turnId ?? pendingKeepaliveMeta.turnId,
    };
    flushKeepaliveLoop();
    return true;
  };

  const IDEMPOTENT_DAEMON_PATHS = new Set([
    '/v1/keepalive',
    '/v1/turn-start',
    '/v1/turn-end',
    '/v1/status',
    '/v1/screenshot',
    '/v1/ui-tree',
    '/v1/apps',
  ]);

  const callDaemonOnce = (path, payload, signal, timeoutMs = 195_000) => new Promise((resolve, reject) => {
    const body = JSON.stringify(payload);
    let settled = false;
    const finishOk = (val) => {
      if (settled) return;
      settled = true;
      resolve(val);
    };
    const finishErr = (err) => {
      if (settled) return;
      settled = true;
      reject(err);
    };
    const req = request({
      socketPath,
      path,
      method: 'POST',
      agent: false, // PhoneControlDaemon is strictly one-shot `Connection: close`; never reuse globalAgent sockets!
      timeout: timeoutMs,
      headers: {
        'content-type': 'application/json',
        'content-length': Buffer.byteLength(body),
        connection: 'close',
        authorization: `Bearer ${token}`,
      },
      signal,
    }, (res) => {
      const chunks = [];
      let totalBytes = 0;
      res.on('error', finishErr);
      res.on('data', (c) => {
        if (settled) return;
        const buf = Buffer.isBuffer(c) ? c : Buffer.from(c);
        totalBytes += buf.length;
        if (totalBytes > resolvedMaxResponseBytes) {
          const err = new Error(`phone_daemon_response_too_large (${totalBytes} > ${resolvedMaxResponseBytes})`);
          err.code = 'ERESPONSE_TOO_LARGE';
          finishErr(err);
          req.destroy(err);
          return;
        }
        chunks.push(buf);
      });
      res.on('close', () => {
        if (!settled && !res.complete) {
          const err = new Error('phone_daemon_aborted');
          err.code = 'ECONNRESET';
          finishErr(err);
        }
      });
      res.on('end', () => {
        if (settled) return;
        const text = Buffer.concat(chunks, totalBytes).toString('utf8');
        try {
          const json = text ? JSON.parse(text) : {};
          if (res.statusCode >= 200 && res.statusCode < 300) finishOk(json);
          else if (res.statusCode === 403 && json && typeof json === 'object') {
            // Return structured SafetyGate block/cancel response cleanly to the model
            // instead of throwing an unhandled error or deadlocking DSH approval!
            finishOk(json);
          } else {
            finishErr(new Error(json?.reason || json?.error?.message || `phone daemon HTTP ${res.statusCode}`));
          }
        } catch {
          finishErr(new Error(`phone daemon returned non-JSON HTTP ${res.statusCode}`));
        }
      });
    });
    req.on('timeout', () => {
      req.destroy(new Error('phone_daemon_timeout'));
    });
    req.on('error', finishErr);
    req.end(body);
  });

  const callDaemon = async (path, payload, signal, timeoutMs = 195_000) => {
    const retryDelays = [80, 200, 500];
    const isIdempotent = IDEMPOTENT_DAEMON_PATHS.has(path);
    let lastErr;
    for (let attempt = 0; attempt <= retryDelays.length; attempt++) {
      try {
        return await callDaemonOnce(path, payload, signal, timeoutMs);
      } catch (err) {
        lastErr = err;
        if (signal?.aborted || attempt >= retryDelays.length) throw err;
        const code = String(err?.code || '').toUpperCase();
        // ENOENT / ECONNREFUSED always happen before the daemon receives the request (safe for any path).
        const preDeliveryRetry = code === 'ENOENT' || code === 'ECONNREFUSED';
        const idempotentReset = isIdempotent && (code === 'ECONNRESET' || code === 'EPIPE');
        if (!preDeliveryRetry && !idempotentReset) throw err;
        await new Promise((resolveDelay, rejectDelay) => {
          if (signal?.aborted) {
            rejectDelay(signal.reason ?? Object.assign(new Error('phone_daemon_aborted'), { code: 'ABORT_ERR', name: 'AbortError' }));
            return;
          }
          const onAbort = () => {
            clearTimeout(t);
            rejectDelay(signal.reason ?? Object.assign(new Error('phone_daemon_aborted'), { code: 'ABORT_ERR', name: 'AbortError' }));
          };
          const t = setTimeout(() => {
            signal?.removeEventListener?.('abort', onAbort);
            resolveDelay();
          }, retryDelays[attempt]);
          t.unref?.();
          signal?.addEventListener?.('abort', onAbort, { once: true });
        });
      }
    }
    throw lastErr;
  };

  const resolveSessionPermissionPreset = (execCtx) => {
    try {
      const session = execCtx?.agent?.session ?? execCtx?.session;
      const explicitPreset = session?.permissionPreset ?? session?.meta?.permissionPreset;
      if (typeof explicitPreset === 'string' && explicitPreset.trim()) {
        return explicitPreset.trim();
      }
      const approval = ctx.get?.('approval');
      if (approval && typeof approval.effectivePolicy === 'function' && session) {
        const pol = approval.effectivePolicy(session);
        if (pol === 'never') return 'danger-full-access';
        if (pol === 'ask' || pol === 'on-request') return 'workspace-write';
      }
      const permPresets = ctx.get?.('permissionPresets') ?? ctx.get?.('permission');
      if (permPresets && typeof permPresets.getDefaultPreset === 'function') {
        const def = permPresets.getDefaultPreset();
        if (typeof def === 'string' && def.trim()) return def.trim();
      }
    } catch (err) {
      logSuppressed(logger, 'phone-tools', err, { level: 'debug', detail: 'permission preset resolution failed' });
    }
    return null;
  };

  const normalizeTurnEndReason = (rawReason) => {
    let tag = '';
    if (typeof rawReason === 'string') {
      tag = rawReason.trim().toLowerCase();
    } else if (rawReason && typeof rawReason === 'object') {
      tag = String(rawReason.kind ?? rawReason.status ?? rawReason.type ?? rawReason.reason ?? '').trim().toLowerCase();
    }
    if (!tag || tag === 'completed' || tag === 'ok' || tag === 'done' || tag === 'success' || tag === 'end_turn' || tag === 'stop') {
      return 'completed';
    }
    if (tag.includes('emergency')) return 'emergency_stop';
    if (tag.includes('abort') || tag.includes('cancel') || tag === 'stopped' || tag === 'interrupted') {
      return 'stopped';
    }
    if (tag.includes('err') || tag.includes('fail') || tag.includes('timeout')) {
      return 'error';
    }
    return tag;
  };

  const notifyTurnStart = (sessionId, turnId = null) => {
    const sid = sessionId ? String(sessionId) : null;
    if (!sid) return false;
    const existing = activeTurnBySession.get(sid);
    const existingTid = typeof existing === 'object' && existing ? existing.turnId : existing;
    const tid = String(turnId || existingTid || `turn-${Date.now()}`);
    const alreadyTracked = Boolean(existingTid);
    activeTurnBySession.set(sid, { turnId: tid, touchedAt: Date.now() });
    syncKeepaliveState('turn_start', {
      force: !alreadyTracked || !lastReportedActive,
      sessionId: sid,
      turnId: tid,
    });
    return true;
  };

  const notifyTurnEnd = (sessionId, reason = 'completed', summary = '') => {
    const sid = sessionId ? String(sessionId) : null;
    if (sid) {
      activeTurnBySession.delete(sid);
    } else {
      activeTurnBySession.clear();
    }
    const deletedDirect = sid ? phoneActiveSessions.delete(sid) : phoneActiveSessions.size > 0;
    const waveDrained = activeTurnBySession.size === 0 && (phoneActiveSessions.size > 0 || hasUsedPhoneToolInWave);
    const shouldNotifyPhone = deletedDirect || waveDrained;
    if (!sid || activeTurnBySession.size === 0) {
      phoneActiveSessions.clear();
      hasUsedPhoneToolInWave = false;
    }
    if (shouldNotifyPhone) {
      callDaemon('/v1/turn-end', {
        sessionId: sid,
        reason: normalizeTurnEndReason(reason),
        ...(summary ? { summary: String(summary).slice(0, 120) } : {}),
      }, undefined, 10_000).catch(() => {});
    }
    syncKeepaliveState('turn_end');
    return shouldNotifyPhone;
  };

  const notifyJobState = (jobId, status, reason = '') => {
    const jid = jobId ? String(jobId).trim() : '';
    const rawStatus = typeof status === 'string' ? status.trim().toLowerCase() : '';
    if (jid) {
      if (isTerminalJobStatus(rawStatus)) {
        trackedActiveJobs.delete(jid);
      } else if (isRunningJobStatus(rawStatus) || rawStatus === '') {
        trackedActiveJobs.add(jid);
      }
    }
    const tag = reason || (isTerminalJobStatus(rawStatus) ? 'job_end' : 'job_start');
    return syncKeepaliveState(tag);
  };

  // Track active turns & standalone background jobs process-wide through ONE unified keepalive
  // state updater so Android native GrassBagEngineService ALWAYS holds CPU/Wi-Fi locks while ANY
  // DSH turn or background job runs, and ALWAYS releases locks cleanly the moment work finishes!
  if (typeof ctx.on === 'function') {
    const offSession = ctx.on('session/event', (session, event) => {
      const sid = session?.id ?? null;
      if (event?.type === 'turn/start' && sid) {
        const tid = event?.data?.turnId ?? (event?.data?.turn !== undefined ? `turn-${event.data.turn}` : `seq-${event?.seq ?? Date.now()}`);
        notifyTurnStart(sid, tid);
      } else if (event?.type === 'turn/end') {
        notifyTurnEnd(sid, event?.data?.reason ?? 'completed');
      }
    });
    if (typeof offSession === 'function') disposers.push(offSession);

    const handleJobEvent = (defaultStatus) => (payloadOrId, maybeJob) => {
      const obj = (maybeJob && typeof maybeJob === 'object')
        ? maybeJob
        : ((payloadOrId && typeof payloadOrId === 'object') ? payloadOrId : null);
      const jobObj = obj?.job && typeof obj.job === 'object' ? obj.job : obj;
      const jid = jobObj?.id ?? jobObj?.jobId ?? (typeof payloadOrId === 'string' ? payloadOrId : null);
      const status = jobObj?.status ?? jobObj?.state ?? obj?.status ?? obj?.state ?? defaultStatus;
      notifyJobState(jid, status);
    };

    const jobEvents = [
      ['job/start', 'running'],
      ['job/started', 'running'],
      ['job/created', 'running'],
      ['job/updated', ''],
      ['job/state', ''],
      ['job/event', ''],
      ['job/complete', 'completed'],
      ['job/completed', 'completed'],
      ['job/end', 'completed'],
      ['job/exit', 'exited'],
      ['job/exited', 'exited'],
      ['job/fail', 'failed'],
      ['job/failed', 'failed'],
      ['job/kill', 'killed'],
      ['job/killed', 'killed'],
      ['jobs/changed', ''],
    ];
    for (const [evName, defStatus] of jobEvents) {
      try {
        const offJob = ctx.on(evName, handleJobEvent(defStatus));
        if (typeof offJob === 'function') disposers.push(offJob);
      } catch (err) {
        logSuppressed(logger, 'phone-tools', err, { level: 'debug', detail: `ctx.on(${evName}) skipped` });
      }
    }
  }

  // Process-wide active ownership map keyed by underlying tools registry identity (`tools.layers ?? tools`).
  // Prevents Cordis hot-reload duplicate-name collisions ("already registered") and ensures a delayed
  // `dispose()` from an older gbridge instance can NEVER unregister a newer instance's live `phone_*` tools!
  const ACTIVE_OWNERS_SYM = Symbol.for('grassbag.phone.activeToolsOwners');
  const activeOwners = (globalThis[ACTIVE_OWNERS_SYM] ??= new WeakMap());
  const mountOwnerId = Symbol('gbridge.phone.mountOwner');
  const ownedToolSets = new Map(); // registryKey -> { disposers: Function[], count: number }

  const registryIdentityOf = (tools) => {
    if (!tools || typeof tools !== 'object') return null;
    return (tools.layers && typeof tools.layers === 'object') ? tools.layers : tools;
  };

  let registered = 0;
  const recomputeRegisteredCount = () => {
    let total = 0;
    for (const entry of ownedToolSets.values()) {
      total += entry.count;
    }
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

  const attachToolsTo = (tools) => {
    if (phoneStateDisposed || !tools || typeof tools.register !== 'function') return () => {};
    const regKey = registryIdentityOf(tools);
    if (!regKey) return () => {};

    // Atomically evict any prior GrassBag phone-tool registration on this exact registry
    // (including our own earlier fallback registration or an overlapping Cordis hot-reload)
    // BEFORE registering fresh handlers so `layer.tools.insert` never throws "already registered"
    // and an old instance's late `dispose()` can never leave `tools` empty (`UNKNOWN_TOOL`)!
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
    for (const def of PHONE_TOOL_DEFS) {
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
            render: (_args, value) => renderPhoneToolOutput(def.name, value, {
              logger,
              onViolation: onContractViolation,
            }),
          },
          async execute(args, execCtx) {
            const fallbackSid = activeTurnBySession.size === 1 ? [...activeTurnBySession.keys()][0] : null;
            const sessionId = execCtx?.agent?.session?.id ?? execCtx?.session?.id ?? fallbackSid;
            // Listing package metadata doesn't own the phone-control HUD or a
            // phone turn. Its late response, failure or cancellation can't close
            // a separate phone-control session through /v1/turn-end.
            if (def.name !== 'phone_apps') {
              if (sessionId) {
                phoneActiveSessions.add(sessionId);
                const existing = activeTurnBySession.get(sessionId);
                if (existing && typeof existing === 'object') {
                  existing.touchedAt = Date.now();
                }
              } else {
                hasUsedPhoneToolInWave = true;
              }
            }
            const trackedEntry = sessionId ? activeTurnBySession.get(sessionId) : null;
            const trackedTurnId = typeof trackedEntry === 'object' && trackedEntry ? trackedEntry.turnId : trackedEntry;
            const turnId = execCtx?.turnId
              ?? trackedTurnId
              ?? execCtx?.rootCallId
              ?? execCtx?.callId
              ?? null;
            const permissionPreset = resolveSessionPermissionPreset(execCtx);
            const payload = {
              tool: def.name,
              args: args ?? {},
              caller: { sessionId, turnId },
              ...(permissionPreset ? { permissionPreset } : {}),
            };
            const result = await callDaemon('/v1/tool', payload, execCtx?.signal);
            if (result && typeof result === 'object' && typeof result.base64 === 'string' && result.base64.length > 0) {
              const { base64, ...meta } = result;
              const mediaType = normalizeImageMediaType(result.mimeType ?? result.mediaType);
              const attachments = ctx.get?.('attachments');
              if (attachments && typeof attachments.saveImage === 'function') {
                try {
                  const bytes = Buffer.from(base64, 'base64');
                  if (bytes.length > 0) {
                    const ext = imageExtensionForMediaType(mediaType);
                    const ref = await attachments.saveImage({
                      data: bytes,
                      mediaType,
                      name: `phone-screenshot-${Date.now()}.${ext}`,
                    });
                    const canonical = toCanonicalImageAttachmentRef(ref);
                    const check = canonical ? validateToolContentBlock({ type: 'image', attachment: canonical }) : null;
                    if (canonical && check?.ok) {
                      return {
                        ...meta,
                        mediaType: check.normalized.attachment.mediaType,
                        width: check.normalized.attachment.width,
                        height: check.normalized.attachment.height,
                        bytes: check.normalized.attachment.bytes,
                        image: check.normalized.attachment,
                      };
                    }
                    logger?.warn?.(
                      `[gbridge:phone-tools] ${def.name} saveImage returned invalid attachment ref: ${check?.detail || 'missing attachmentId'}`,
                    );
                    return {
                      ...meta,
                      imageError: check?.reason || 'invalid_attachment_ref',
                    };
                  }
                } catch (err) {
                  logger?.warn?.(`[gbridge] failed to persist ${def.name} screenshot via ctx.attachments.saveImage:`, err?.message || err);
                  return {
                    ...meta,
                    imageError: err?.message || 'save_image_failed',
                  };
                }
              }
              logger?.warn?.(`[gbridge] ${def.name} omitted image block because ctx.attachments is unavailable`);
              return {
                ...meta,
                imageError: 'attachments_service_unavailable',
              };
            }
            return result;
          },
        });
        if (typeof off === 'function') localDisposers.push(off);
        localCount++;
      } catch (err) {
        logger?.warn?.(`[gbridge] phone tool ${def.name} skipped:`, err?.message || err);
      }
    }

    const myEntry = {
      ownerId: mountOwnerId,
      disposers: localDisposers,
      count: localCount,
      onEvicted: () => {
        if (ownedToolSets.get(regKey) === myEntry) {
          ownedToolSets.delete(regKey);
          recomputeRegisteredCount();
        }
      },
    };
    activeOwners.set(regKey, myEntry);
    ownedToolSets.set(regKey, myEntry);
    recomputeRegisteredCount();

    return () => {
      if (ownedToolSets.get(regKey) === myEntry) {
        releaseRegistryIfOwned(regKey, mountOwnerId);
      }
    };
  };

  // ALWAYS subscribe reactively via `ctx.inject(['tools'], ...)` whenever available so Cordis
  // service reloads (e.g. `cordis.patch.yml` profile recomposition or preset sync) automatically
  // re-mount all `phone_*` tools onto the new `ToolRuntime` instance with zero `UNKNOWN_TOOL` window!
  if (typeof ctx.inject === 'function') {
    const offInject = ctx.inject(['tools'], (toolCtx) => {
      if (phoneStateDisposed) return;
      const targetTools = toolCtx?.tools ?? toolCtx?.get?.('tools');
      if (!targetTools || typeof targetTools.register !== 'function') return;
      if (typeof toolCtx.effect === 'function') {
        toolCtx.effect(() => {
          if (phoneStateDisposed) return () => {};
          return attachToolsTo(targetTools);
        }, 'gbridge: phone tools');
      } else {
        const detach = attachToolsTo(targetTools);
        disposers.push(detach);
      }
    });
    if (typeof offInject === 'function') disposers.push(offInject);

    // Also inject concise Codex-style phone-control workflow guidance into `systemPrompt` when available.
    try {
      const offPrompt = ctx.inject(['systemPrompt'], (spCtx) => {
        if (phoneStateDisposed) return;
        const sp = spCtx?.systemPrompt ?? spCtx?.get?.('systemPrompt');
        if (!sp || typeof sp.section !== 'function') return;
        const registerSection = () => {
          try {
            const order = typeof sp.getSectionOrder === 'function'
              ? (sp.getSectionOrder('TOOLS') ?? 65) + 1
              : 66;
            const offSec = sp.section({
              name: 'grassbag:phone-control',
              order,
              text: () => (registered > 0 ? PHONE_CONTROL_SYSTEM_GUIDANCE : ''),
            });
            return typeof offSec === 'function' ? offSec : () => {};
          } catch (err) {
            logSuppressed(logger, 'phone-tools', err, { level: 'debug', detail: 'systemPrompt.section registration skipped' });
            return () => {};
          }
        };
        if (typeof spCtx.effect === 'function') {
          spCtx.effect(registerSection, 'gbridge: phone control system guidance');
        } else {
          const offSec = registerSection();
          if (typeof offSec === 'function') disposers.push(offSec);
        }
      });
      if (typeof offPrompt === 'function') disposers.push(offPrompt);
    } catch (err) {
      logSuppressed(logger, 'phone-tools', err, { level: 'debug', detail: 'ctx.inject(systemPrompt) skipped' });
    }
  }

  // Synchronous safety net: if `ctx.inject` is absent or deferred/no-op (e.g. unit-test mocks or
  // async inject scheduling while `tools` is already live), attach immediately to `ctx.get('tools')`
  // so there is ZERO gap between mount and first tool dispatch. If `ctx.inject(['tools'])` later
  // fires for the same underlying registry, `attachToolsTo` atomically hands off ownership.
  if (registered === 0) {
    const immediateTools = ctx.get?.('tools');
    if (immediateTools && typeof immediateTools.register === 'function') {
      const detach = attachToolsTo(immediateTools);
      disposers.push(detach);
    }
  }

  return {
    get active() { return registered > 0; },
    get registered() { return registered; },
    get reason() { return registered > 0 ? 'ready' : 'tools-service-unavailable'; },
    notifyTurnStart,
    notifyTurnEnd,
    notifyJobState,
    syncKeepalive: syncKeepaliveState,
    dispose() {
      phoneStateDisposed = true;
      if (keepaliveTimer) {
        clearInterval(keepaliveTimer);
        keepaliveTimer = null;
      }
      if (keepaliveRetryTimer) {
        clearTimeout(keepaliveRetryTimer);
        keepaliveRetryTimer = null;
      }
      keepaliveRetryAttempt = 0;
      const hadActive = lastReportedActive;
      activeTurnBySession.clear();
      trackedActiveJobs.clear();
      lastReportedActive = false;
      lastReportedTurns = 0;
      lastReportedJobs = 0;
      if (hadActive) {
        // Delay sending `active: false` briefly so a Cordis hot-reload doesn't kill Android
        // WakeLock/WifiLock mid-turn; if a fresh `mountPhoneTools` mounts within 3s, it cancels this!
        const pendingMap = (globalThis[Symbol.for('grassbag.phone.disposeRelease')] ??= new Map());
        const prevTimer = pendingMap.get(socketPath);
        if (prevTimer) clearTimeout(prevTimer);
        const timer = setTimeout(() => {
          pendingMap.delete(socketPath);
          callDaemon('/v1/keepalive', {
            active: false,
            activeTurns: 0,
            activeJobs: 0,
            reason: 'dispose',
          }, undefined, 8_000).catch((err) => {
            logSuppressed(logger, 'phone-tools', err, { level: 'debug', detail: 'deferred dispose keepalive release failed' });
          });
        }, 3_000);
        timer.unref?.();
        pendingMap.set(socketPath, timer);
      }
      phoneActiveSessions.clear();
      for (const regKey of [...ownedToolSets.keys()]) {
        releaseRegistryIfOwned(regKey, mountOwnerId);
      }
      for (const fn of disposers) {
        try { fn(); } catch (err) { ignoreCleanupError(err); }
      }
      disposers.length = 0;
    },
  };
}
