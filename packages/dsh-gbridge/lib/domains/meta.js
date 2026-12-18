import { homedir, hostname, arch, platform, networkInterfaces } from 'node:os';
import { randomBytes } from 'node:crypto';
import { readFileSync, realpathSync } from 'node:fs';
import { dirname, resolve } from 'node:path';
import { GbridgeError, readJsonBody, sendJson } from '../http-util.js';
import { logSuppressed } from '../diagnostics.js';
import { buildSessionsListData, supportsTemporaryModel } from './chat.js';
import { supportsQueueNext } from '../inbox-queue.js';
import { buildWorkspacesListData, readWorkspaceRegistrySnapshot } from './workspace.js';
import { fetchAccountPayload, fetchModelsPayload, readCachedModelsPayload } from './system.js';
import { modelCatalogEndpoint } from '../model-catalog.js';
import { isOwnerPeer } from '../gateway.js';

const TICKET_TTL_MS = 60_000;
let cachedDiscoveredDshVersion = null;
let dshVersionLookupDone = false;

export function detectDshVersion(ctx) {
  const KNOWN_DSH_PKGS = new Set([
    '@deepseek-ai/dsh',
    'dsh',
    '@deepseek-ai/dsh-desktop',
    '@deepseek-ai/dsh-desktop-host',
    'deepseek-harness',
    '@deepseek-ai/dsh-web',
    '@deepseek-ai/dsh-api-remotes',
  ]);
  const isRealVersion = (v) =>
    typeof v === 'string' &&
    v.trim().length > 0 &&
    /\d/.test(v.trim()) &&
    !['unknown', 'desktop', 'web', 'gbridge', 'lan-bridge'].includes(v.trim().toLowerCase());
  try {
    const envVer = process.env.DSH_VERSION?.trim();
    if (isRealVersion(envVer)) return envVer;
    const ctxReleaseVer =
      ctx?.get?.('clientModules')?.release?.version ??
      ctx?.get?.('release')?.version ??
      ctx?.release?.version;
    if (isRealVersion(ctxReleaseVer)) {
      cachedDiscoveredDshVersion = ctxReleaseVer.trim();
      return cachedDiscoveredDshVersion;
    }
    if (cachedDiscoveredDshVersion) return cachedDiscoveredDshVersion;
    if (!dshVersionLookupDone) {
      dshVersionLookupDone = true;
      if (process.argv[1]) {
        let baseDir = dirname(process.argv[1]);
        try {
          baseDir = dirname(realpathSync(process.argv[1]));
        } catch {
          // Electron app.asar virtual paths may throw on realpathSync; keep lexical dirname.
        }
        for (const rel of ['../package.json', '../../package.json', '../../../package.json', '../../../../package.json']) {
          try {
            const pkg = JSON.parse(readFileSync(resolve(baseDir, rel), 'utf8'));
            if (KNOWN_DSH_PKGS.has(pkg?.name) && isRealVersion(pkg?.version)) {
              cachedDiscoveredDshVersion = pkg.version.trim();
              return cachedDiscoveredDshVersion;
            }
            const depVer = pkg?.dependencies?.['@deepseek-ai/dsh'];
            if (typeof depVer === 'string' && /^\d+\.\d+\.\d+/.test(depVer.trim())) {
              cachedDiscoveredDshVersion = depVer.trim();
              return cachedDiscoveredDshVersion;
            }
          } catch (_missingPkg) {
            // Candidate relative package.json path not present in this layout.
          }
        }
      }
      if (process.platform === 'darwin' && process.execPath?.includes('.app/Contents/')) {
        try {
          const plistPath = process.execPath.replace(/\/Contents\/.*$/, '/Contents/Info.plist');
          const plistXml = readFileSync(plistPath, 'utf8');
          const m = /<key>CFBundleShortVersionString<\/key>\s*<string>([^<]+)<\/string>/.exec(plistXml);
          if (m && isRealVersion(m[1])) {
            cachedDiscoveredDshVersion = m[1].trim();
            return cachedDiscoveredDshVersion;
          }
        } catch (_plistErr) {
          // Non-bundle binary or unreadable Info.plist.
        }
      }
    }
    const loader = ctx?.get?.('loader');
    for (const entry of loader?.entries?.() ?? []) {
      const pkg = entry?.options?.name;
      if (KNOWN_DSH_PKGS.has(pkg) && isRealVersion(String(entry?.version ?? ''))) {
        const ver = String(entry.version).trim();
        cachedDiscoveredDshVersion = ver;
        return ver;
      }
    }
  } catch (err) {
    logSuppressed(ctx?.logger, 'meta', err, { level: 'debug', detail: 'detectDshVersion failed' });
  }
  return 'unknown';
}

export function resolveLocalWebServerInfo(ctx) {
  const ws = (typeof ctx?.get === 'function' ? ctx.get('webServer') : ctx?.webServer) ?? null;
  if (!ws) {
    return { available: false, host: '127.0.0.1', port: null, origin: null, canProxyOnLan: false };
  }
  let host = typeof ws.host === 'string' && ws.host.trim() ? ws.host.trim() : null;
  let port = Number(ws.port || 0) || null;
  if (typeof ws.getOrigin === 'function') {
    try {
      const orig = String(ws.getOrigin() || '').trim();
      if (orig) {
        const u = new URL(orig);
        if (!host && u.hostname) host = u.hostname;
        if (!port && u.port) port = Number(u.port);
      }
    } catch {
      // Fall through to address probes.
    }
  }
  if ((!host || !port) && typeof ws.url === 'string' && ws.url.trim()) {
    try {
      const u = new URL(ws.url.trim());
      if (!host && u.hostname) host = u.hostname;
      if (!port && u.port) port = Number(u.port);
    } catch {
      // Fall through to address probes.
    }
  }
  for (const addrFn of [
    typeof ws.address === 'function' ? () => ws.address() : null,
    typeof ws.server?.address === 'function' ? () => ws.server.address() : null,
    typeof ws.httpServer?.address === 'function' ? () => ws.httpServer.address() : null,
  ]) {
    if ((host && port) || !addrFn) continue;
    try {
      const addr = addrFn();
      if (addr && typeof addr === 'object') {
        if (!host && addr.address) host = String(addr.address);
        if (!port && addr.port) port = Number(addr.port) || null;
      }
    } catch {
      // Ignore probe error.
    }
  }
  const cleanHost = !host || host === '0.0.0.0' || host === '::' || host === '::ffff:0.0.0.0'
    ? '127.0.0.1'
    : (host.includes(':') && !host.startsWith('[') ? `[${host}]` : host);
  const origin = port ? `http://${cleanHost}:${port}` : null;
  const conn = typeof ctx?.get === 'function' ? ctx.get('connection') : ctx?.connection;
  const hasFrontend = ctx?.get?.('clientModules') !== undefined || typeof conn?.authenticatedUrl === 'function';
  return {
    available: true,
    host: cleanHost,
    rawHost: host || '127.0.0.1',
    port,
    origin,
    canProxyOnLan: Boolean(port && hasFrontend),
  };
}

function detectHostTimeZone() {
  try {
    return Intl.DateTimeFormat().resolvedOptions().timeZone || null;
  } catch {
    return null;
  }
}

export function buildCapabilities({ ctx, gateway, ephemeralSessions, bridgeVersion, bootId, phoneState, isLocalAndroid, mode, peer, pluginAutoUpdater = null } = {}) {
  const has = (ep) => gateway.has(ep);
  const featuresOf = (pairs) => pairs.filter(([, ok]) => ok).map(([name]) => name);

  const chatFeatures = featuresOf([
    ['steer', has('session/prompt')],
    ['queue', has('session/updateQueue')],
    ['queue-next-v1', Boolean(bootId) && supportsQueueNext(ctx, gateway) &&
      isOwnerPeer(peer ?? (mode === 'uds' || mode === 'lan' ? gateway.resolvePeer?.() : null))],
    ['fork', has('session/fork')],
    ['export', has('session.export')],
    ['search', has('session/search')],
    ['feedback', has('messageFeedback/put')],
    ['commands', has('commands/execute')],
    ['skills', has('skills/list')],
    ['ephemeral', Boolean(ephemeralSessions) && has('session/create') && has('session/prompt')],
    ['ephemeralSessionModel', Boolean(bootId && ephemeralSessions) && supportsTemporaryModel(ctx, gateway) &&
      isOwnerPeer(peer ?? (mode === 'uds' || mode === 'lan' ? gateway.resolvePeer?.() : null))],
    ['ephemeralAttachmentCleanup', Boolean(ephemeralSessions) &&
      has('session/create') && has('session/prompt') &&
      (has('session/delete') || has('workspace/archiveSession')) &&
      (has('fileUploads/upload') || has('session/uploadFileBinary'))],
  ]);

  const filesFeatures = featuresOf([
    ['workspaces', has('workspace/create')],
    ['browse', true],
    ['search', true],
    ['write', true],
    ['changes', true],
    ['gitOps', true],
    ['checkpoints', true],
    ['checkpointDiff', true],
    ['checkpointPartialRestore', true],
    ['portPreview', true],
    ['upload', has('fileUploads/upload') || has('session/uploadFileBinary')],
    ['officeToPdf', has('officeKit/render') || has('officeToPdf/render')],
  ]);

  const subagentFeatures = featuresOf([
    ['prompt', has('subagents/prompt')],
    ['interrupt', has('subagents/interruptByUser') || has('subagents/interruptByParent')],
    ['projections', has('session/projections')],
  ]);

  const pluginFeatures = featuresOf([
    ['bundles', has('pluginManager/listBundles')],
    ['install', has('pluginManager/installBundle')],
    ['registries', has('pluginManager/registries')],
    ['market', has('pluginMarket/listIndexes')],
    ['mcp', has('mcpManager/watch') || has('mcpManager/probe')],
    ['inventory', has('pluginInventory/list')],
    ['cordisDynamic', has('dynamicCordisRunner/inventory')],
    ['autoUpdate', Boolean(pluginAutoUpdater)],
  ]);

  const settingsFeatures = featuresOf([
    ['schemastery', has('settings/describe')],
    ['freshDefaultModelSettings', has('settings/describe') && has('settings/mutate')],
    ['presets', has('agentPresets/list')],
    ['models', Boolean(modelCatalogEndpoint(gateway))],
    ['providers', has('llm/listProviders') || has('llm/listConfigurableProviders')],
    ['credentials', has('credentials/describe')],
    ['account', has('account/getState')],
    ['webProviders', has('web/listProviders')],
    ['appAuth', has('appAuth/list')],
  ]);

  const experimentalFeatures = featuresOf([
    ['cotTranslation', has('cotTranslation/translate')],
    ['speech', has('speech/catalog') || has('speech/transcribe')],
  ]);

  const wsInfo = resolveLocalWebServerInfo(ctx);
  const hostTz = detectHostTimeZone();
  return {
    v: 1,
    bridgeVersion,
    pluginSha256: pluginAutoUpdater?.getConfig?.()?.installedSha256 ?? null,
    autoUpdate: pluginAutoUpdater?.getSummarySnapshot?.() ?? null,
    bridgeMode: mode || 'webServer',
    dshVersion: detectDshVersion(ctx),
    bootId,
    host: {
      name: hostname(),
      platform: platform(),
      arch: arch(),
      isLocalAndroid: Boolean(isLocalAndroid),
      homeDir: homedir(),
      ...(hostTz ? { timeZone: hostTz } : {}),
    },
    transport: {
      wsPath: '/gbridge/v1/stream',
      coalesceMs: 16,
      toolOutputCoalesceMs: 100,
      replayCapacity: 2000,
    },
    capabilities: {
      toolOutputCoalesceMs: 100,
      checkpointDiff: true,
      checkpointPartialRestore: true,
    },
    domains: {
      chat: { ok: has('session/list') && has('session/prompt'), features: chatFeatures },
      files: { ok: has('workspaceFiles/list') || has('directoryPicker/list'), features: filesFeatures },
      terminal: { ok: has('terminal/list') || has('terminal/create'), features: (has('terminal/attach') || has('terminal/resize')) ? ['multiTab', 'resize'] : ['multiTab'] },
      subagents: { ok: has('subagents/prompt') || has('session/projections'), features: subagentFeatures },
      jobs: { ok: has('job/kill') || has('job/follow') },
      goals: { ok: has('goals/get'), features: has('goals/get') ? ['get'] : [] },
      schedule: { ok: has('schedule/catalog') },
      plugins: { ok: has('pluginManager/listBundles') || has('pluginManager/listPlugins'), features: pluginFeatures },
      settings: { ok: has('settings/describe'), features: settingsFeatures },
      experimental: { ok: experimentalFeatures.length > 0, features: experimentalFeatures },
      sdui: { ok: true, version: 1 },
      webTicket: {
        ok: mode === 'lan' ? wsInfo.canProxyOnLan : wsInfo.available,
        clientModulesMounted: ctx?.get?.('clientModules') !== undefined,
      },
      phoneTools: { ok: Boolean(phoneState?.active), reason: phoneState?.reason ?? 'disabled' },
    },
    endpointsCount: typeof gateway.countEndpoints === 'function'
      ? gateway.countEndpoints()
      : gateway.listEndpoints().length,
    peerReady: typeof gateway.peerReady === 'boolean'
      ? gateway.peerReady
      : (typeof ctx?.inject !== 'function' || Boolean(gateway.resolvePeer?.())),
  };
}

export function registerMetaDomain(router, { ctx, gateway, hub, ephemeralSessions = null, sdui, bridgeVersion, bootId, phoneState, isLocalAndroid, pluginAutoUpdater = null }) {
  // Register built-in Host Inspector SDUI surface as live proof of SDUI v1.
  sdui.register({
    id: 'host-diagnostics',
    title: '主机运行状态',
    subtitle: 'DSH 能力与 gbridge 通道诊断',
    icon: 'pulse',
    placement: 'settings',
    order: 10,
    render: () => {
      const caps = buildCapabilities({ ctx, gateway, ephemeralSessions, bridgeVersion, bootId, phoneState, isLocalAndroid, pluginAutoUpdater });
      const enabledDomains = Object.entries(caps.domains).filter(([, d]) => d.ok).length;
      return {
        type: 'column',
        gap: 12,
        children: [
          {
            type: 'row',
            gap: 12,
            children: [
              { type: 'metric', label: 'DSH 版本', value: caps.dshVersion },
              { type: 'metric', label: '可用域', value: `${enabledDomains}/12`, tone: 'good' },
              { type: 'metric', label: '已发现 RPC', value: String(caps.endpointsCount) },
            ],
          },
          {
            type: 'card',
            title: '宿主机信息',
            children: [
              {
                type: 'kv_list',
                items: [
                  { key: '主机名', value: caps.host.name, copyable: true },
                  { key: '平台', value: `${caps.host.platform}/${caps.host.arch}` },
                  { key: 'gbridge 版本', value: caps.bridgeVersion },
                  { key: 'Boot ID', value: caps.bootId, copyable: true },
                  { key: 'WS 活跃客户端', value: String(hub.clients.size) },
                  { key: '待处理交互', value: String(hub.pendingInteractions.size) },
                ],
              },
            ],
          },
        ],
      };
    },
  });

  router.get('/ping', async (_req, res, { mode } = {}) => {
    const detected = detectDshVersion(ctx);
    sendJson(res, 200, {
      v: 1,
      ok: true,
      bootId,
      bridgeVersion,
      bridgeMode: mode || 'webServer',
      dshVersion: detected !== 'unknown' ? detected : '',
      host: {
        name: hostname(),
        platform: platform(),
        arch: arch(),
      },
    });
  });

  router.get('/healthz', async (_req, res) => {
    const peerReady = typeof gateway.peerReady === 'boolean'
      ? gateway.peerReady
      : (typeof ctx?.inject !== 'function' || Boolean(gateway.resolvePeer?.()));
    const ready = Boolean(gateway.ready && peerReady && !hub?._disposed);
    sendJson(res, ready ? 200 : 503, {
      v: 1,
      ok: true,
      ready,
      bootId,
      pid: process.pid,
      uptimeSec: Math.floor(process.uptime()),
      gatewayReady: Boolean(gateway.ready),
      peerReady,
      eventsConnected: Boolean(hub?._eventsClientId),
      wsClients: hub?.clients?.size ?? 0,
      activeStreams: hub?.upstreamStreams?.size ?? 0,
    });
  });

  router.get('/capabilities', async (_req, res, { mode, peer } = {}) => {
    sendJson(res, 200, buildCapabilities({ ctx, gateway, ephemeralSessions, bridgeVersion, bootId, phoneState, isLocalAndroid, mode, peer, pluginAutoUpdater }));
  });

  // Single-round-trip cold-start bootstrap: delivers capabilities, sessions, workspaces,
  // model catalog, and fast local account state in ONE local UDS/HTTP call (sharing a single
  // `session/list` + `workspaceRegistry` read and ZERO public-internet HTTPS stalls!).
  router.get('/bootstrap', async (_req, res, { searchParams, peer, mode } = {}) => {
    const includeArchived = searchParams?.get('includeArchived') !== 'false';
    const capabilities = buildCapabilities({ ctx, gateway, ephemeralSessions, bridgeVersion, bootId, phoneState, isLocalAndroid, mode, peer, pluginAutoUpdater });

    // `session/modelCatalog` on cold boot may trigger an outbound public-internet HTTPS `GET /models`
    // (up to 5,000ms timeout in `dsh-llm-deepseek`).
    // SWR strategy:
    // - When a populated cached models payload exists on memory/disk, race live fetch for only 20ms,
    //   return cached models immediately WITHOUT `modelsDeferred: true`, and ONLY publish `models.changed`
    //   if the background refresh actually changes the model catalog!
    // - When no cached models exist yet, wait up to `modelsBudgetMs` (default 180ms) before returning
    //   `modelsDeferred: true` and publishing `models.changed` on completion.
    const rawBudget = Number(process.env.GBRIDGE_BOOTSTRAP_MODELS_BUDGET_MS);
    const hasExplicitBudget = Number.isFinite(rawBudget) && rawBudget >= 20;
    const defaultBudgetMs = hasExplicitBudget
      ? Math.min(rawBudget, 5000)
      : (isLocalAndroid ? 180 : 650);
    const MODELS_TIMEOUT = Symbol('models_timeout');
    const cachedModels = readCachedModelsPayload({ gateway, ctx, isLocalAndroid });
    // CRITICAL: Only treat a cached payload as populated when `catalog.groups` (or `catalog.models`)
    // actually contains at least 1 real model! `cachedModels.providers` can be non-empty (`deepseek-official`,
    // `deepseek-account`) even when `catalog.groups` is empty `[]`; treating that as populated collapsed
    // `modelsBudgetMs` to 20ms and returned `modelsOk: true` with 0 models!
    const hasPopulatedCache = Boolean(
      cachedModels?.catalog &&
      typeof cachedModels.catalog === 'object' &&
      (
        (Array.isArray(cachedModels.catalog.groups) &&
          cachedModels.catalog.groups.some((g) => Array.isArray(g?.models) && g.models.length > 0)) ||
        (Array.isArray(cachedModels.catalog.models) && cachedModels.catalog.models.length > 0)
      ),
    );
    const modelsBudgetMs = hasPopulatedCache
      ? (hasExplicitBudget ? Math.min(defaultBudgetMs, 80) : 40)
      : defaultBudgetMs;
    const modelsPayloadFingerprint = (payload) => {
      if (!payload || typeof payload !== 'object') return '';
      try {
        return JSON.stringify({
          catalog: payload.catalog ?? null,
          providers: payload.providers ?? [],
          configurable: payload.configurable ?? [],
        });
      } catch {
        return '';
      }
    };
    let modelsDeferred = false;
    const resolveBootstrapModels = async () => {
      if (!modelCatalogEndpoint(gateway)) return null;
      const livePromise = fetchModelsPayload({ gateway, peer, ctx, isLocalAndroid });
      // Guard against unhandled rejection if the timeout wins right as `livePromise` rejects.
      livePromise.catch(() => {});
      let timerId = null;
      const winner = await Promise.race([
        livePromise,
        new Promise((resolveTimeout) => {
          timerId = setTimeout(() => resolveTimeout(MODELS_TIMEOUT), modelsBudgetMs);
          timerId.unref?.();
        }),
      ]).catch((err) => {
        if (timerId) clearTimeout(timerId);
        throw err;
      });
      if (timerId) clearTimeout(timerId);
      if (winner !== MODELS_TIMEOUT) return winner;
      if (!hasPopulatedCache) {
        modelsDeferred = true;
      }
      const cachedFp = hasPopulatedCache ? modelsPayloadFingerprint(cachedModels) : '';
      livePromise
        .then((livePayload) => {
          if (hub && typeof hub.publish === 'function') {
            if (!hasPopulatedCache || modelsPayloadFingerprint(livePayload) !== cachedFp) {
              hub.publish('host', 'models.changed', { reason: 'bootstrap_warmup' });
            }
          }
        })
        .catch((err) => {
          logSuppressed(ctx?.logger, 'meta', err, { level: 'debug', detail: 'background bootstrap models warmup failed' });
        });
      return hasPopulatedCache ? cachedModels : null;
    };

    const [sessionsRes, wsSnapRes, modelsRes, accountRes] = await Promise.allSettled([
      gateway.has('session/list')
        ? gateway.call('session/list', {}, { peer })
        : [],
      readWorkspaceRegistrySnapshot(ctx, gateway, peer),
      resolveBootstrapModels(),
      fetchAccountPayload({ gateway, peer, fast: true }),
    ]);

    const sessionsOk = sessionsRes.status === 'fulfilled';
    const rawList = sessionsOk ? sessionsRes.value : [];
    const rawSessionsUnfiltered = Array.isArray(rawList)
      ? rawList
      : (Array.isArray(rawList?.items)
          ? rawList.items
          : (Array.isArray(rawList?.sessions) ? rawList.sessions : []));
    const rawSessions = ephemeralSessions
      ? ephemeralSessions.filterRawSessions(rawSessionsUnfiltered)
      : rawSessionsUnfiltered;
    const wsSnapOk = wsSnapRes.status === 'fulfilled';
    const rawWsSnap = wsSnapOk
      ? wsSnapRes.value
      : { workspaces: [], archivedSessionIds: [], pinnedSessionIds: [] };
    const wsSnap = ephemeralSessions
      ? {
          ...rawWsSnap,
          archivedSessionIds: ephemeralSessions.filterSessionIdList(rawWsSnap.archivedSessionIds),
          pinnedSessionIds: ephemeralSessions.filterSessionIdList(rawWsSnap.pinnedSessionIds),
        }
      : rawWsSnap;

    const sessions = buildSessionsListData({ rawSessions, wsSnap, includeArchived, ephemeralSessions: null });
    const workspacesData = buildWorkspacesListData({ wsSnap, rawSessions, ephemeralSessions });
    const modelsOk = modelsRes.status === 'fulfilled' && modelsRes.value !== null;
    const account = accountRes.status === 'fulfilled' ? accountRes.value : null;

    sendJson(res, 200, {
      v: 1,
      capabilities,
      sessions,
      sessionsOk,
      workspaces: workspacesData.workspaces,
      workspacesOk: wsSnapOk || sessionsOk,
      archivedSessionIds: workspacesData.archivedSessionIds,
      pinnedSessionIds: workspacesData.pinnedSessionIds,
      models: modelsOk ? modelsRes.value : null,
      modelsOk,
      ...(modelsDeferred ? { modelsDeferred: true } : {}),
      account,
    });
  });

  // Single-request aggregate for Settings OverviewCard & Drawer IdentityBar.
  router.get('/overview', async (_req, res, { peer }) => {
    const overview = {
      v: 1,
      bootId,
      bridgeVersion,
      dshVersion: detectDshVersion(ctx),
      host: {
        name: hostname(),
        platform: platform(),
        arch: arch(),
        isLocalAndroid: Boolean(isLocalAndroid),
        homeDir: homedir(),
      },
      pendingInteractionsCount: hub.pendingInteractions.size,
      activeStreamsCount: hub.upstreamStreams.size,
      account: null,
      sessionsCount: null,
    };

    const tasks = [];
    if (gateway.has('appAuth/usage')) {
      tasks.push(gateway.call('appAuth/usage', {}, { peer }).then((u) => { overview.account = u; }).catch(() => {}));
    } else if (gateway.has('account/getState')) {
      tasks.push(gateway.call('account/getState', {}, { peer }).then((s) => { overview.account = s; }).catch(() => {}));
    }
    if (gateway.has('session/list')) {
      tasks.push(gateway.call('session/list', {}, { peer }).then((list) => {
        const items = Array.isArray(list)
          ? list
          : (Array.isArray(list?.items) ? list.items : (Array.isArray(list?.sessions) ? list.sessions : null));
        if (items) {
          const visible = ephemeralSessions ? ephemeralSessions.filterRawSessions(items) : items;
          overview.sessionsCount = visible.length;
        }
      }).catch(() => {}));
    }
    await Promise.allSettled(tasks);
    sendJson(res, 200, overview);
  });

  // SDUI v1 endpoints
  router.get('/sdui/surfaces', async (_req, res) => {
    sendJson(res, 200, { v: 1, surfaces: sdui.listSurfaces() });
  });

  router.get('/sdui/views/:viewId', async (_req, res, { params, searchParams, peer }) => {
    const view = await sdui.renderView(params.viewId, {
      sessionId: searchParams.get('sessionId') || undefined,
      peer,
    });
    sendJson(res, 200, view);
  });

  router.post('/sdui/action', async (req, res, { peer }) => {
    const body = await readJsonBody(req);
    if (typeof body.viewId !== 'string' || typeof body.actionId !== 'string') {
      throw new GbridgeError(400, 'gbridge/validation_error', 'viewId and actionId are required');
    }
    const result = await sdui.invokeAction(body.viewId, body.actionId, body.payload, { peer });
    sendJson(res, 200, { v: 1, ...result });
  });

  // Official WebUI Escape Hatch ticket
  router.post('/web-ticket', async (req, res, { mode, lanPort, bearerToken } = {}) => {
    const wsInfo = resolveLocalWebServerInfo(ctx);
    if (mode === 'lan') {
      if (!wsInfo.canProxyOnLan || !bearerToken) {
        throw new GbridgeError(501, 'gbridge/web_unavailable_on_lan_bridge', 'Desktop LAN Bridge (:3081) is an API-only bridge; launch `dsh web` for Official WebUI');
      }
    }
    const body = await readJsonBody(req);
    const webServer = ctx?.get?.('webServer');
    if (!webServer) {
      throw new GbridgeError(503, 'gbridge/web_unavailable', 'DSH webServer is not mounted on this host');
    }
    const connection = ctx?.get?.('connection');
    // On Android UDS (`mode === 'uds'`), Host header is synthetic `localhost` (port 80) — always use webServer origin!
    // Only trust X-Forwarded-* headers when DSH explicitly allows remote reverse-proxy authorities,
    // and when remote authorities are disabled, only accept Host headers matching loopback, this machine's
    // own network interface IPs, or this machine's local hostname (preventing Host-header token exfiltration).
    const strictHostRe = /^(\[[0-9a-fA-F:]+\]|[A-Za-z0-9.-]+)(:\d{1,5})?$/;
    const trustForwarded = Boolean(connection?.allowsRemoteAuthorities);
    const isTrustedLocalHostName = (rawHostname) => {
      const h = String(rawHostname || '').trim().toLowerCase().replace(/^\[|\]$/g, '');
      if (!h) return false;
      if (
        h === 'localhost' ||
        h === '::1' ||
        h === '0:0:0:0:0:0:0:1' ||
        h.startsWith('127.') ||
        h.startsWith('::ffff:127.')
      ) {
        return true;
      }
      const selfHost = String(hostname() || '').trim().toLowerCase().replace(/\.local\.?$/, '');
      if (selfHost && (h === selfHost || h === `${selfHost}.local`)) {
        return true;
      }
      try {
        const ifaces = networkInterfaces();
        for (const list of Object.values(ifaces)) {
          for (const item of list || []) {
            if (item?.address && String(item.address).toLowerCase() === h) {
              return true;
            }
          }
        }
      } catch {
        // Ignore interface enumeration errors.
      }
      return false;
    };
    const rawXfProto = trustForwarded ? String(req.headers['x-forwarded-proto'] || '').split(',')[0].trim().toLowerCase() : '';
    const xfProto = rawXfProto === 'http' || rawXfProto === 'https' ? rawXfProto : '';
    const rawXfHost = trustForwarded ? String(req.headers['x-forwarded-host'] || '').split(',')[0].trim() : '';
    const rawHostHeader = String(req.headers.host || '').trim();
    const candidateHost = (rawXfHost && strictHostRe.test(rawXfHost))
      ? rawXfHost
      : (rawHostHeader && strictHostRe.test(rawHostHeader) ? rawHostHeader : '');
    let baseUrl;
    if (mode !== 'uds' && candidateHost && !candidateHost.includes('gbridge.local')) {
      const proto = xfProto || (req.socket?.encrypted ? 'https' : 'http');
      const constructed = `${proto}://${candidateHost}`;
      try {
        const parsed = new URL(constructed);
        const defaultPort = parsed.protocol === 'https:' ? '443' : '80';
        const effectiveParsedHost = `${parsed.hostname}:${parsed.port || defaultPort}`.toLowerCase();
        const candLower = candidateHost.toLowerCase();
        const candWithDefault = /:\d+$/.test(candLower) && !candLower.endsWith(']')
          ? candLower
          : `${candLower}:${defaultPort}`;
        if (
          !parsed.username &&
          !parsed.password &&
          parsed.pathname === '/' &&
          effectiveParsedHost === candWithDefault &&
          (trustForwarded || isTrustedLocalHostName(parsed.hostname))
        ) {
          baseUrl = `${parsed.protocol}//${parsed.host}`;
        }
      } catch (err) {
        logSuppressed(ctx?.logger, 'meta', err, { level: 'debug', detail: 'rejected invalid candidateHost for web-ticket' });
      }
    }
    if (!baseUrl) {
      if (mode === 'lan') {
        baseUrl = `http://127.0.0.1:${lanPort || 3081}`;
      } else if (typeof webServer.getOrigin === 'function') {
        baseUrl = webServer.getOrigin();
      } else if (wsInfo.origin) {
        baseUrl = wsInfo.origin;
      } else {
        const rawHost = webServer.host || '127.0.0.1';
        const normalizedHost = rawHost === '0.0.0.0' || rawHost === '::'
          ? '127.0.0.1'
          : (rawHost.includes(':') && !rawHost.startsWith('[') ? `[${rawHost}]` : rawHost);
        baseUrl = `http://${normalizedHost}:${webServer.port}`;
      }
    }
    let authenticatedUrl = mode === 'lan'
      ? `${baseUrl}/?token=${encodeURIComponent(bearerToken)}`
      : (typeof connection?.authenticatedUrl === 'function'
          ? connection.authenticatedUrl(baseUrl)
          : baseUrl);
    const sessionId = typeof body.sessionId === 'string' && body.sessionId.trim() ? body.sessionId.trim() : null;
    const rawNavKind = typeof body.navKind === 'string'
      ? body.navKind.trim()
      : (typeof body.nav?.kind === 'string' ? body.nav.kind.trim() : '');
    const rawNavTarget = typeof body.navTarget === 'string'
      ? body.navTarget.trim()
      : (typeof body.nav?.target === 'string' ? body.nav.target.trim() : '');
    const ALLOWED_NAV_KINDS = new Set(['plugin', 'panel', 'plugins', 'settings']);
    const navKind = ALLOWED_NAV_KINDS.has(rawNavKind) ? rawNavKind : null;
    const navTarget = navKind ? rawNavTarget : '';
    if (navKind) {
      try {
        const u = new URL(authenticatedUrl);
        u.hash = navTarget
          ? `gb-nav=${encodeURIComponent(navKind)}:${encodeURIComponent(navTarget)}`
          : `gb-nav=${encodeURIComponent(navKind)}`;
        authenticatedUrl = u.toString();
      } catch (err) {
        logSuppressed(ctx?.logger, 'meta', err, { level: 'warn', detail: 'failed to append gb-nav hash to web-ticket URL' });
      }
    } else if (sessionId) {
      try {
        const u = new URL(authenticatedUrl);
        u.hash = `/sessions/${encodeURIComponent(sessionId)}`;
        authenticatedUrl = u.toString();
      } catch (err) {
        logSuppressed(ctx?.logger, 'meta', err, { level: 'warn', detail: 'failed to append session hash to web-ticket URL' });
      }
    }

    const ticket = randomBytes(24).toString('base64url');
    const expiresAt = Date.now() + TICKET_TTL_MS;

    sendJson(res, 200, {
      v: 1,
      ticket,
      expiresAt,
      authenticatedUrl,
      sessionId,
      ...(navKind ? { nav: { kind: navKind, target: navTarget } } : {}),
    });
  });
}
