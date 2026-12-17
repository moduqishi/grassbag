/**
 * GrassBag iOS DSH Engine Worker (`ios-engine-worker.mjs`)
 * Runs inside a replaceable `node:worker_threads` Worker under `ios-node-supervisor.mjs`.
 *
 * Prepares the DSH profile & `ios.patch.yml` overlay, binds `dsh-gbridge` +
 * `ios-ish-subprocess-plugin.mjs` + `ios-sandbox-plugin.mjs`, picks a free
 * loopback port (13080..13095), and boots `@deepseek-ai/dsh` (`dsh web`).
 */
import fs from 'node:fs';
import net from 'node:net';
import path from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';
import { parentPort, workerData } from 'node:worker_threads';

const shimsDir = path.dirname(fileURLToPath(import.meta.url));
const cfg = workerData || {};
const engineDir = cfg.engineDir;
const dshHome = cfg.dshHome;
const homeDir = cfg.homeDir;
const workspaceDir = cfg.workspaceDir;
const documentsDir = cfg.documentsDir;
const gbridgeDir = cfg.gbridgeDir;
const preferredWebPort = Number(cfg.webPort) || 13080;
const preferredBridgePort = Number(cfg.bridgePort) || 13180;

fs.mkdirSync(dshHome, { recursive: true });
fs.mkdirSync(workspaceDir, { recursive: true });
if (documentsDir) fs.mkdirSync(documentsDir, { recursive: true });

try {
  process.chdir(workspaceDir);
} catch {}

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

function buildIosCordisPatchYaml({ subprocessPluginPath, sandboxPluginPath, bridgePluginPath }) {
  const esc = (s) => JSON.stringify(String(s));
  const lines = [
    '# Auto-generated GrassBag iOS Dual-Layer Container Cordis Overlay',
    '- id: subprocess',
    '  disabled: true',
    '- id: sandbox',
    '  disabled: true',
    '- id: office-kit',
    '  disabled: true',
    '- id: skill-office',
    '  disabled: true',
    '- id: harness-dev-context',
    '  disabled: true',
    '- id: session-log-deepseek',
    '  disabled: true',
    '- id: product-analytics',
    '  disabled: true',
    '- id: session-telemetry-otel',
    '  disabled: true',
    '- id: workspace-controller',
    '  config:',
    `    documentsDirectory: ${esc(documentsDir || workspaceDir)}`,
    '- id: attachment-local',
    '  config:',
    '    imageCompressionConcurrency: 1',
    '- insert:',
    '    - id: sandbox-ios',
    `      name: ${esc(sandboxPluginPath)}`,
    '    - id: subprocess-ios',
    `      name: ${esc(subprocessPluginPath)}`,
  ];
  if (bridgePluginPath && fs.existsSync(bridgePluginPath)) {
    lines.push('    - id: dsh-gbridge');
    lines.push(`      name: ${esc(bridgePluginPath)}`);
  }
  return `${lines.join('\n')}\n`;
}

parentPort?.on('message', (msg) => {
  if (msg && msg.type === 'shutdown') {
    process.exit(0);
  }
});

const webPort = await pickLoopbackPort(preferredWebPort);
const bridgePort = await pickLoopbackPort(preferredBridgePort, new Set([webPort]));
const patchPath = path.join(dshHome, '.grassbag-ios.patch.yml');
const subprocessPluginPath = path.join(shimsDir, 'ios-ish-subprocess-plugin.mjs');
const sandboxPluginPath = path.join(shimsDir, 'ios-sandbox-plugin.mjs');
const bridgeEntry = gbridgeDir && fs.existsSync(path.join(gbridgeDir, 'lib', 'index.js'))
  ? path.join(gbridgeDir, 'lib', 'index.js')
  : (fs.existsSync(path.join(engineDir, 'dsh-gbridge', 'lib', 'index.js'))
      ? path.join(engineDir, 'dsh-gbridge', 'lib', 'index.js')
      : '');

fs.writeFileSync(
  patchPath,
  buildIosCordisPatchYaml({
    subprocessPluginPath,
    sandboxPluginPath,
    bridgePluginPath: bridgeEntry,
  }),
  'utf8',
);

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

parentPort?.postMessage({
  type: 'booting',
  port: bridgePort,
  webPort,
  dshHome,
  engineDir,
  bridgeEntry,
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

const mod = await import(pathToFileURL(binJsPath).href);
if (typeof mod.runCli === 'function') {
  await mod.runCli();
}
