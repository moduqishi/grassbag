/**
 * GrassBag iOS DSH Engine Worker (`ios-engine-worker.mjs`)
 * Runs inside a replaceable `node:worker_threads` Worker under `ios-node-supervisor.mjs`.
 *
 * Prepares the DSH profile & `ios.patch.yml` overlay (Slim Native mode by default,
 * matching Android `RuntimeController.kt` to disable 70+ browser/UI/HMR/telemetry plugins),
 * binds `dsh-gbridge` + `ios-ish-subprocess-plugin.mjs` + `ios-sandbox-plugin.mjs`,
 * picks a free loopback port (13080..13095), and boots `@deepseek-ai/dsh` (`dsh web`).
 */
import './ios-intl-segmenter-shim.mjs';
import fs from 'node:fs';
import net from 'node:net';
import path from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';
import { parentPort, workerData } from 'node:worker_threads';

const shimsDir = path.dirname(fileURLToPath(import.meta.url));

/**
 * Plugins always disabled on iOS regardless of Slim vs Full WebUI mode:
 * - `subprocess` / `sandbox` are replaced by iOS dual-layer `subprocess-ios` / `sandbox-ios`.
 * - Telemetry, HMR, desktop office/PowerShell/picker plugins burn CPU/RAM on `--jitless` iOS.
 */
export const ALWAYS_DISABLED_IOS_PLUGINS = Object.freeze([
  'subprocess',
  'sandbox',
  'otel',
  'session-telemetry-otel',
  'desktop-product-telemetry',
  'product-analytics',
  'session-log-deepseek',
  'office-kit',
  'skill-office',
  'client-hmr',
  'hmr',
  'pwsh-sandbox',
  'open-in-app',
  'ui-open-in-app',
  'harness-dev-context',
  'directory-picker',
]);

/**
 * Slim native iOS profile (mirrors Android `SLIM_NATIVE_DISABLED_BROWSER_PLUGINS` in
 * `RuntimeController.kt`): disables browser-only UI modules plus heavy desktop-only subtrees
 * (`modules` 9.29 MB browser bundle hash, `resources`, `cordis-client-runner`,
 * `cordis-inspect-providers`, `preset-cordis`, `preset-ptc`, and all `ui-*` plugins)
 * while preserving `ptc-runtime` and 100% of DSH core, DeepSeek account, Agent, MCP,
 * Skills, MiniApps, deliverables, schedules, and `dsh-gbridge` functionality.
 * Set `GB_IOS_FULL_WEBUI=1` to re-enable these plugins for local WebUI debugging.
 */
export const SLIM_DISABLED_IOS_PLUGINS = Object.freeze([
  'modules',
  'resources',
  'cordis-client-runner',
  'cordis-inspect-providers',
  'preset-cordis',
  'preset-ptc',
  'message-quotes',
  'entry-customization',
  'ui-agent-preset',
  'ui-agent-team',
  'ui-account-notifications',
  'ui-approval',
  'ui-attachment',
  'ui-brand-official',
  'ui-commands',
  'ui-context-menu',
  'ui-cordis',
  'ui-file-actions',
  'ui-file-drag',
  'ui-goal',
  'ui-input-trigger',
  'ui-jobs',
  'ui-layout',
  'ui-message-feedback',
  'ui-model-selection',
  'ui-permission',
  'ui-plan',
  'ui-reference',
  'ui-renderer',
  'ui-schedule',
  'ui-secret-mask',
  'ui-session',
  'ui-settings',
  'ui-settings-agent-loop',
  'ui-settings-models',
  'ui-settings-plugin-inventory',
  'ui-settings-plugins',
  'ui-settings-session-log',
  'ui-settings-shell',
  'ui-settings-subagent',
  'ui-settings-web-search',
  'ui-shortcuts',
  'ui-sidebar',
  'ui-sidebar-browser',
  'ui-sidebar-documentpreview',
  'ui-sidebar-files',
  'ui-sidebar-right',
  'ui-sidebar-terminal',
  'ui-skill',
  'ui-subagent',
  'ui-theme',
  'ui-tool',
  'ui-trajectory',
  'ui-user-questions',
  'ui-workflow-run',
  'ui-workspace',
]);

export function isIosFullWebUiEnabled(env = process.env, cfgObj = null) {
  if (cfgObj && typeof cfgObj.fullWebUi === 'boolean') {
    return cfgObj.fullWebUi;
  }
  const src = env || {};
  return src.GB_IOS_FULL_WEBUI === '1' || src.GRASSBAG_IOS_FULL_WEBUI === '1';
}

export function getIosDisabledPlugins({ fullWebUi = isIosFullWebUiEnabled() } = {}) {
  const list = fullWebUi
    ? ALWAYS_DISABLED_IOS_PLUGINS
    : [...ALWAYS_DISABLED_IOS_PLUGINS, ...SLIM_DISABLED_IOS_PLUGINS];
  return [...new Set(list)];
}

export function buildIosCordisPatchYaml({
  subprocessPluginPath,
  sandboxPluginPath,
  bridgePluginPath,
  documentsDir,
  workspaceDir,
  fullWebUi = isIosFullWebUiEnabled(),
} = {}) {
  const esc = (s) => JSON.stringify(String(s));
  const disabledPlugins = getIosDisabledPlugins({ fullWebUi });
  const lines = [
    `# Auto-generated GrassBag iOS Dual-Layer Container Cordis Overlay (${fullWebUi ? 'full-webui' : 'slim'})`,
  ];
  for (const pluginId of disabledPlugins) {
    lines.push(`- id: ${pluginId}`);
    lines.push('  disabled: true');
  }
  lines.push(
    '- id: workspace-controller',
    '  config:',
    `    documentsDirectory: ${esc(documentsDir || workspaceDir || '')}`,
    '- id: attachment-local',
    '  config:',
    '    imageCompressionConcurrency: 1',
    '- insert:',
    '    - id: sandbox-ios',
    `      name: ${esc(sandboxPluginPath)}`,
    '    - id: subprocess-ios',
    `      name: ${esc(subprocessPluginPath)}`,
  );
  if (bridgePluginPath && fs.existsSync(bridgePluginPath)) {
    lines.push('    - id: dsh-gbridge');
    lines.push(`      name: ${esc(bridgePluginPath)}`);
  }
  return `${lines.join('\n')}\n`;
}

function isPortFree(port) {
  return new Promise((resolve) => {
    const srv = net.createServer();
    srv.once('error', () => resolve(false));
    srv.listen(port, '127.0.0.1', () => {
      srv.close(() => resolve(true));
    });
  });
}

async function pickLoopbackPort(startPort, exclude = new Set()) {
  for (let p = startPort; p < startPort + 24; p += 1) {
    if (!exclude.has(p) && (await isPortFree(p))) return p;
  }
  return 0;
}

function isExecutedDirectly() {
  if (!process.argv[1]) return false;
  const selfPath = fileURLToPath(import.meta.url);
  try {
    return fs.realpathSync(process.argv[1]) === fs.realpathSync(selfPath);
  } catch {
    return path.resolve(process.argv[1]) === path.resolve(selfPath);
  }
}

function shouldBootWorker() {
  if (!workerData || typeof workerData !== 'object' || !workerData.engineDir || !workerData.dshHome) {
    return false;
  }
  return parentPort !== null || isExecutedDirectly();
}

export function handleWorkerControlMessage(
  msg,
  {
    postMessage = (payload) => parentPort?.postMessage(payload),
    gcFn = () => globalThis.gc,
    setIshMaxConcurrencyFn = null,
    onNetworkChangedFn = null,
    exitFn = (code) => process.exit(code),
    memoryUsageFn = () => process.memoryUsage(),
    env = process.env,
  } = {},
) {
  if (!msg || typeof msg !== 'object') return false;
  if (msg.type === 'shutdown') {
    exitFn(0);
    return true;
  }
  if (msg.type === 'gc') {
    const gc = typeof gcFn === 'function' ? gcFn() : gcFn;
    let invoked = false;
    let error = null;
    if (typeof gc === 'function') {
      try {
        gc();
        invoked = true;
      } catch (err) {
        error = err?.message || String(err);
      }
    }
    try {
      postMessage({
        type: 'gc_result',
        requestId: msg.requestId ?? null,
        reason: typeof msg.reason === 'string' && msg.reason ? msg.reason : 'memory_pressure',
        invoked,
        ...(error ? { error } : {}),
        memoryUsage: memoryUsageFn(),
      });
    } catch {}
    return true;
  }
  if (msg.type === 'thermal') {
    const rawLevel = Number(msg.level);
    const level = Number.isFinite(rawLevel) ? Math.max(0, Math.min(3, Math.floor(rawLevel))) : 0;
    if (env) {
      env.GB_IOS_THERMAL_THROTTLE = level >= 2 ? '1' : '0';
    }
    let maxConcurrent = null;
    if (typeof setIshMaxConcurrencyFn === 'function') {
      maxConcurrent = setIshMaxConcurrencyFn(level >= 2 ? 1 : null);
    }
    try {
      postMessage({
        type: 'thermal_result',
        level,
        maxConcurrent,
      });
    } catch {}
    return true;
  }
  if (msg.type === 'network_changed') {
    const reason = typeof msg.reason === 'string' && msg.reason ? msg.reason : 'network_changed';
    let recycled = false;
    if (typeof onNetworkChangedFn === 'function') {
      try {
        recycled = Boolean(onNetworkChangedFn(msg));
      } catch {}
    }
    try {
      postMessage({
        type: 'network_changed_result',
        reason,
        recycled,
      });
    } catch {}
    return true;
  }
  return false;
}

async function bootIosEngineWorker() {
  const bootStartMs = Date.now();
  const cfg = workerData || {};
  const engineDir = cfg.engineDir;
  const dshHome = cfg.dshHome;
  const homeDir = cfg.homeDir;
  const workspaceDir = cfg.workspaceDir;
  const documentsDir = cfg.documentsDir;
  const gbridgeDir = cfg.gbridgeDir;
  const preferredWebPort = Number(cfg.webPort) || 13080;
  const preferredBridgePort = Number(cfg.bridgePort) || 13180;
  const fullWebUi = isIosFullWebUiEnabled(process.env, cfg);

  const dirsToCreate = [dshHome, workspaceDir, ...(documentsDir ? [documentsDir] : [])];
  const probeBridgeInParallel = preferredBridgePort !== preferredWebPort;
  const [, shimMod, webPort, initialBridgePort] = await Promise.all([
    Promise.all(dirsToCreate.map((dir) => fs.promises.mkdir(dir, { recursive: true }))),
    import('./ios-shim.mjs').catch(() => null),
    pickLoopbackPort(preferredWebPort),
    probeBridgeInParallel ? pickLoopbackPort(preferredBridgePort) : Promise.resolve(0),
  ]);

  try {
    process.chdir(workspaceDir);
  } catch {}

  const setIshMaxConcurrencyFn =
    typeof shimMod?.setIshMaxConcurrency === 'function' ? shimMod.setIshMaxConcurrency : null;
  const onNetworkChangedFn =
    typeof shimMod?.handleNetworkChanged === 'function' ? shimMod.handleNetworkChanged : null;

  process.on('unhandledRejection', (reason) => {
    console.error(`[grassbag-ios-worker] Unhandled rejection: ${reason?.stack || reason?.message || reason}`);
  });

  parentPort?.on('message', (msg) => {
    handleWorkerControlMessage(msg, { setIshMaxConcurrencyFn, onNetworkChangedFn });
  });

  const bridgePort =
    initialBridgePort > 0 && initialBridgePort !== webPort
      ? initialBridgePort
      : await pickLoopbackPort(preferredBridgePort, new Set([webPort]));
  const patchPath = path.join(dshHome, '.grassbag-ios.patch.yml');
  const subprocessPluginPath = path.join(shimsDir, 'ios-ish-subprocess-plugin.mjs');
  const sandboxPluginPath = path.join(shimsDir, 'ios-sandbox-plugin.mjs');
  const bridgeEntry = gbridgeDir && fs.existsSync(path.join(gbridgeDir, 'lib', 'index.js'))
    ? path.join(gbridgeDir, 'lib', 'index.js')
    : (fs.existsSync(path.join(engineDir, 'dsh-gbridge', 'lib', 'index.js'))
        ? path.join(engineDir, 'dsh-gbridge', 'lib', 'index.js')
        : '');

  const nextPatchYaml = buildIosCordisPatchYaml({
    subprocessPluginPath,
    sandboxPluginPath,
    bridgePluginPath: bridgeEntry,
    documentsDir,
    workspaceDir,
    fullWebUi,
  });
  let existingPatchYaml = null;
  try {
    existingPatchYaml = await fs.promises.readFile(patchPath, 'utf8');
  } catch {}
  if (existingPatchYaml !== nextPatchYaml) {
    await fs.promises.writeFile(patchPath, nextPatchYaml, 'utf8');
  }

  const binJsPath = path.join(engineDir, 'node_modules', '@deepseek-ai', 'dsh', 'lib', 'bin.js');
  if (!fs.existsSync(binJsPath)) {
    throw new Error(`Missing @deepseek-ai/dsh entry point at ${binJsPath}`);
  }

  const resolvedBridgeToken = cfg.bridgeToken || process.env.GBRIDGE_TOKEN || '';
  process.env.HOME = homeDir;
  process.env.DSH_HOME = dshHome;
  process.env.DSH_IOS_DOCUMENTS = documentsDir || workspaceDir;
  process.env.GRASSBAG_IOS_HOST_HOME = homeDir;
  process.env.GRASSBAG_IOS_ENGINE_DIR = engineDir;
  process.env.GBRIDGE_LOCAL_IOS = '1';
  process.env.GBRIDGE_LOCAL_ANDROID = '1';
  process.env.GBRIDGE_TOKEN = resolvedBridgeToken;
  process.env.GBRIDGE_LAN_ENABLED = '1';
  process.env.GBRIDGE_LAN_HOST = '127.0.0.1';
  process.env.GBRIDGE_LAN_PORT = String(bridgePort);
  process.env.GBRIDGE_LAN_TOKEN = resolvedBridgeToken;
  process.env.GBRIDGE_MDNS = '0';

  const prepMs = Math.max(0, Date.now() - bootStartMs);
  console.log(`[boot-timing] stage=ios_worker_prep ms=${prepMs} webPort=${webPort} bridgePort=${bridgePort}`);

  parentPort?.postMessage({
    type: 'booting',
    port: bridgePort,
    webPort,
    dshHome,
    engineDir,
    bridgeEntry,
    slimMode: !fullWebUi,
    prepMs,
  });

  process.argv = [
    process.execPath,
    binJsPath,
    'web',
    '--patch',
    patchPath,
    '--no-open',
    '--host',
    '127.0.0.1',
    '--port',
    String(webPort),
  ];

  const importStartMs = Date.now();
  const mod = await import(pathToFileURL(binJsPath).href);
  console.log(`[boot-timing] stage=ios_dsh_import ms=${Math.max(0, Date.now() - importStartMs)} total_ms=${Math.max(0, Date.now() - bootStartMs)}`);
  if (typeof mod.runCli === 'function') {
    await mod.runCli();
  }
}

if (shouldBootWorker()) {
  await bootIosEngineWorker();
}
