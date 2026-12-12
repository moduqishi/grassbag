// Real bridge and WS + 0600 UDS, with no model, Android device or credentials.
// Cordis reload is reproduced via the plugin's actual disposal/adoption path.
import { createServer } from 'node:http';
import { chmodSync, existsSync, mkdirSync } from 'node:fs';
import { join } from 'node:path';
import { createInterface } from 'node:readline';
import { createGbridgeCore } from '../../../packages/dsh-gbridge/lib/index.js';

const [root, scenario, transport] = process.argv.slice(2);
const uds = transport === 'uds';
const socket = join(root, 'gb.sock');
const home = join(root, 'dsh');
mkdirSync(home, { recursive: true });
const emit = (kind, info = {}) => process.stdout.write(JSON.stringify({ kind, ...info }) + '\n');
const sessionId = 'fixture-local';
let cwd, posts = 0, creations = 0, deletions = 0, welcome = 0;
let core;
const calls = new Map([
  ['session/list', () => []],
  ['session/create', (args) => {
    creations++;
    cwd = args.cwd;
    if (!cwd || args.workspaceId) throw Error('Expected scratch-only creation');
    return { sessionId, cwd };
  }],
  ['session/page', () => ({ records: [], hasMore: false })],
  ['session/prompt', (args) => {
    if (args.sessionId !== sessionId || !existsSync(cwd)) throw Error('No temporary owner');
    posts++;
    return { accepted: true };
  }],
  ['session/delete', () => { deletions++; return { ok: true }; }],
]);
const gateway = {
  ready: true, peerReady: true,
  has: ep => calls.has(ep), listEndpoints: () => [...calls.keys()],
  openRemoteEvents: () => null,
  openStream: async function* () {},
  resolvePeer: () => ({ id: 'local' }),
  call: async (ep, args) => {
    if (!calls.has(ep)) throw new Error('Unavailable offline test endpoint');
    return calls.get(ep)(args || {});
  },
};
function mount() {
  return createGbridgeCore({
    get: name => name === 'connection' ? { operator: { id: 'local' }, admit: () => ({ peer: { id: 'local' } }) } : undefined,
  }, { gateway, dshHome: home, ephemeralRootDir: join(root, 'grassbag-ephemeral'), isLocalAndroid: true });
}
core = mount();
function reload() {
  const previous = core.bootId;
  core.dispose({ preserveActiveEphemeral: !['cold', 'rotated'].includes(scenario) });
  core = mount();
  if (scenario === 'rotated') {
    // A different owner has reused the same textual session ID. Delayed
    // cleanup must not delete somebody else's isolated workspace.
    const other = core.ephemeralSessions.allocateScratchDir();
    core.ephemeralSessions.registerSession(sessionId, other);
    cwd = other.workDir;
  }
  emit('boot', { changed: previous !== core.bootId, adopted: core.ephemeralSessions.records.has(sessionId) });
}
const options = uds ? { mode: 'uds', bearerToken: 'local-fixture-token' } : { mode: 'webServer' };
const server = createServer(async (req, res) => {
  if (scenario === 'lostAck' && req.url.includes('/messages')) {
    res.end = () => { res.destroy(); return res; };
    res.writeHead = () => res;
    res.write = () => true;
  }
  await core.handleHttp(req, res, options);
});
server.on('upgrade', (req, client, head) => {
  core.handleUpgrade(req, client, head, options);
  emit('upgrade', { count: ++welcome });
});
await new Promise(resolve => uds ? server.listen(socket, resolve) : server.listen(0, '127.0.0.1', resolve));
if (uds) chmodSync(socket, 0o600);
emit('ready', {port: uds ? 0 : server.address().port});
const commands = createInterface({input:process.stdin});
commands.on('line', line => {
  if (line === 'reload') reload();
  if (line === 'startWithSnapshot') {
    core.hub.publish('session:' + sessionId, 'turn.start', {
      sessionId, turnId: 'fixture-turn', userMessage: { id: 'question', text: '离线测试' },
    });
    core.hub.publish('session:' + sessionId, 'turn.snapshot', {
      sessionId, turns: [], projections: {}, queue: [],
    });
    emit('started');
  }
  if (line === 'reply') {
    core.hub.publish('session:' + sessionId, 'turn.delta', {
      sessionId, turnId: 'fixture-turn', chunk: {type:'text', delta:'收到'},
    });
    core.hub.publish('session:' + sessionId, 'turn.completed', { sessionId, turnId: 'fixture-turn' });
    core.hub.publish('session:' + sessionId, 'turn.snapshot', {
      sessionId, turns: [], projections: {}, queue: [],
    });
    emit('replied');
  }
  if (line === 'status') emit('status', {
    posts, creations, deletions, exists: Boolean(cwd && existsSync(cwd)),
    subscribed: Boolean(core.ephemeralSessions.records.get(sessionId)?.hasSubscribers),
  });
});
function close() {
  core.dispose();
  server.closeAllConnections();
  server.close();
  process.exit(0);
}
commands.once('close',close);
process.once('SIGTERM', close);
