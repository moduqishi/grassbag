// Preloaded only by the opt-in DSH matrix. The acquisition phase may dial
// the public npm registry. The execution phase uses loopback/private sockets.
// The GitHub job also isolates the execution phase in a network namespace.
const { existsSync, realpathSync } = require('node:fs');
const net = require('node:net');
const path = require('node:path');

const acquiring = process.env.GRASSBAG_DSH_REGISTRY_PREPARE === '1';
const root = acquiring ? null : realpathSync(process.env.GRASSBAG_DSH_SOCKET_ROOT);
const loopback = new Set(['127.0.0.1', '::1', '::ffff:127.0.0.1']);
const scoped = value => value.startsWith(root + path.sep);

function assertEndpoint(args, listening) {
  const [first, second] = Array.isArray(args[0]) ? args[0] : args;
  let socket, host, port;
  if (typeof first === 'string' && !/^\d+$/.test(first)) {
    socket = first;
  } else if (first && typeof first === 'object') {
    socket = first.path;
    host = first.host;
    port = first.port;
  } else {
    host = second;
    port = first;
  }

  if (acquiring) {
    if (!listening && socket == null && host === 'registry.npmjs.org' && Number(port) === 443) return;
    throw new Error('DSH fixture acquisition permits HTTPS to the public npm registry only');
  }

  if (typeof socket === 'string' && path.isAbsolute(socket) && !socket.includes('\0')) {
    try {
      const parent = realpathSync(path.dirname(socket));
      const resolved = path.join(parent, path.basename(socket));
      if ((parent === root || scoped(parent)) &&
          (!existsSync(resolved) || scoped(realpathSync(resolved)))) return;
    } catch {
      // An unresolved socket parent is not an approved endpoint.
    }
  } else if (socket == null && loopback.has(host)) {
    return;
  }
  // Don't include the endpoint, URL, or any fixture token in logs.
  throw new Error('DSH compatibility tests require loopback or a private fixture socket');
}

const connect = net.Socket.prototype.connect;
net.Socket.prototype.connect = function (...args) {
  assertEndpoint(args, false);
  return connect.apply(this, args);
};
const listen = net.Server.prototype.listen;
net.Server.prototype.listen = function (...args) {
  assertEndpoint(args, true);
  return listen.apply(this, args);
};
