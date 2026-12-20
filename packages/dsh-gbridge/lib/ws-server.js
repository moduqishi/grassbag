import { createHash } from 'node:crypto';
import { EventEmitter } from 'node:events';

const WS_GUID = '258EAFA5-E914-47DA-95CA-C5AB0DC85B11';
const MAX_FRAME_BYTES = 8 * 1024 * 1024; // 8 MiB

const OP_CONT = 0x0;
const OP_TEXT = 0x1;
const OP_BINARY = 0x2;
const OP_CLOSE = 0x8;
const OP_PING = 0x9;
const OP_PONG = 0xa;

function isValidWireCloseCode(code) {
  if (!Number.isInteger(code)) return false;
  if (code >= 3000 && code <= 4999) return true;
  return (code >= 1000 && code <= 1014) && code !== 1004 && code !== 1005 && code !== 1006;
}

function buildTextFrame(text) {
  const len = Buffer.byteLength(text, 'utf8');
  const headerLen = len < 126 ? 2 : len < 65536 ? 4 : 10;
  const frame = Buffer.allocUnsafe(headerLen + len);
  frame[0] = 0x80 | OP_TEXT;
  if (len < 126) {
    frame[1] = len;
  } else if (len < 65536) {
    frame[1] = 126;
    frame.writeUInt16BE(len, 2);
  } else {
    frame[1] = 127;
    frame.writeBigUInt64BE(BigInt(len), 2);
  }
  frame.write(text, headerLen, len, 'utf8');
  return frame;
}

function buildFrame(opcode, payloadBuf) {
  const payload = Buffer.isBuffer(payloadBuf) ? payloadBuf : Buffer.from(payloadBuf);
  const len = payload.length;
  const headerLen = len < 126 ? 2 : len < 65536 ? 4 : 10;
  const frame = Buffer.allocUnsafe(headerLen + len);
  frame[0] = 0x80 | (opcode & 0x0f);
  if (len < 126) {
    frame[1] = len;
  } else if (len < 65536) {
    frame[1] = 126;
    frame.writeUInt16BE(len, 2);
  } else {
    frame[1] = 127;
    frame.writeBigUInt64BE(BigInt(len), 2);
  }
  payload.copy(frame, headerLen);
  return frame;
}

function unmaskPayload(maskedData, maskKey) {
  const len = maskedData.length;
  const payload = Buffer.allocUnsafe(len);
  const maskWord = maskKey.readInt32LE(0);
  let i = 0;
  const wordEnd = len - 3;
  while (i < wordEnd) {
    payload.writeInt32LE(maskedData.readInt32LE(i) ^ maskWord, i);
    i += 4;
  }
  while (i < len) {
    payload[i] = maskedData[i] ^ maskKey[i & 3];
    i += 1;
  }
  return payload;
}

/**
 * Zero-dependency RFC 6455 WebSocket connection over a raw Node net.Socket.
 */
export class GbridgeWsConnection extends EventEmitter {
  constructor(socket, head, meta = {}) {
    super();
    this.socket = socket;
    this.meta = meta;
    this.closed = false;
    this._closeFrameExchanged = false;
    this._backpressureActive = false;
    this._drainWaitStartedAt = 0;
    this._chunks = (head && head.length > 0) ? [Buffer.from(head)] : [];
    this._bufferedBytes = (head && head.length > 0) ? head.length : 0;
    this._fragOpcode = null;
    this._fragChunks = [];
    this._fragBytes = 0;

    socket.setTimeout?.(0);
    socket.setNoDelay?.(true);
    if (typeof socket.remoteAddress === 'string' && socket.remoteAddress.length > 0) {
      // Enable TCP keep-alive for LAN/WAN sockets so dead NAT/mobile flows surface promptly.
      try { socket.setKeepAlive?.(true, 30_000); } catch {
        // Ignore on Unix domain sockets / non-TCP streams that do not support SO_KEEPALIVE.
      }
    }
    socket.on('data', (chunk) => this._onData(chunk));
    socket.on('drain', () => {
      this._backpressureActive = false;
      this._drainWaitStartedAt = 0;
      if (!this.closed) this.emit('drain');
    });
    socket.on('error', (err) => {
      if (!this.closed) this.emit('error', err);
      this._markClosed(1006, 'socket error');
    });
    socket.on('close', () => this._markClosed(1006, 'socket closed'));
    socket.on('end', () => this._markClosed(this._closeFrameExchanged ? 1000 : 1006, 'eof'));

    if (this._bufferedBytes > 0) {
      queueMicrotask(() => this._drainFrames());
    }
  }

  get bufferedAmount() {
    if (this.closed || this.socket?.destroyed) return 0;
    const len = this.socket?.writableLength;
    return typeof len === 'number' && Number.isFinite(len) && len > 0 ? len : 0;
  }

  get backpressureDurationMs() {
    if (this.closed || !this._drainWaitStartedAt) return 0;
    return Math.max(0, Date.now() - this._drainWaitStartedAt);
  }

  _safeWrite(buf) {
    if (this.closed || this.socket.destroyed) return false;
    try {
      const ok = this.socket.write(buf);
      if (!ok) {
        if (!this._drainWaitStartedAt) this._drainWaitStartedAt = Date.now();
        this._backpressureActive = true;
      } else if (this.bufferedAmount === 0) {
        this._backpressureActive = false;
        this._drainWaitStartedAt = 0;
      }
      return ok;
    } catch {
      this._markClosed(1006, 'write error');
      return false;
    }
  }

  sendText(text) {
    if (this.closed || this.socket.destroyed) return false;
    return this._safeWrite(buildTextFrame(text));
  }

  sendJson(obj) {
    try {
      return this.sendText(JSON.stringify(obj));
    } catch {
      return false;
    }
  }

  sendBinary(buffer) {
    if (this.closed || this.socket.destroyed) return false;
    return this._safeWrite(buildFrame(OP_BINARY, buffer));
  }

  ping(payload = '') {
    if (this.closed || this.socket.destroyed) return false;
    const buf = Buffer.isBuffer(payload) ? payload : Buffer.from(String(payload), 'utf8');
    return this._safeWrite(buildFrame(OP_PING, buf.length > 125 ? buf.subarray(0, 125) : buf));
  }

  pong(payload = Buffer.alloc(0)) {
    if (this.closed || this.socket.destroyed) return false;
    const buf = Buffer.isBuffer(payload) ? payload : Buffer.from(payload);
    return this._safeWrite(buildFrame(OP_PONG, buf.length > 125 ? buf.subarray(0, 125) : buf));
  }

  close(code = 1000, reason = '') {
    if (this.closed) return;
    this._closeFrameExchanged = true;
    const validCode = isValidWireCloseCode(code) ? code : 1000;
    let reasonBuf = Buffer.from(String(reason), 'utf8');
    if (reasonBuf.length > 123) {
      let end = 123;
      // Walk back across any UTF-8 continuation bytes (10xxxxxx) so close reason stays valid UTF-8.
      while (end > 0 && (reasonBuf[end] & 0xc0) === 0x80) end -= 1;
      reasonBuf = reasonBuf.subarray(0, end);
    }
    const body = Buffer.allocUnsafe(2 + reasonBuf.length);
    body.writeUInt16BE(validCode, 0);
    reasonBuf.copy(body, 2);
    try {
      if (!this.socket.destroyed) {
        this.socket.end(buildFrame(OP_CLOSE, body));
        const sock = this.socket;
        const killer = setTimeout(() => {
          try {
            if (!sock.destroyed) sock.destroy();
          } catch (_alreadyDestroyed) {
            // Best-effort socket destroy after WS close frame timeout.
          }
        }, 1000);
        killer.unref?.();
        sock.once?.('close', () => clearTimeout(killer));
      }
    } catch (_closeWriteErr) {
      // Best-effort WS close frame write on closing socket.
    }
    this._markClosed(validCode, reason);
  }

  terminate() {
    this._markClosed(1006, 'terminated');
    try { this.socket.destroy(); } catch (_destroyErr) { /* best-effort terminate */ }
  }

  _markClosed(code, reason) {
    if (this.closed) return;
    this.closed = true;
    this._backpressureActive = false;
    this._drainWaitStartedAt = 0;
    this._chunks.length = 0;
    this._bufferedBytes = 0;
    this._fragChunks = [];
    this.emit('close', code, reason);
  }

  _peekHeader(maxLen) {
    if (this._chunks.length === 0) return Buffer.alloc(0);
    const first = this._chunks[0];
    if (first.length >= maxLen || this._chunks.length === 1) {
      return first;
    }
    const want = Math.min(maxLen, this._bufferedBytes);
    const out = Buffer.allocUnsafe(want);
    let copied = 0;
    for (let i = 0; i < this._chunks.length && copied < want; i++) {
      const c = this._chunks[i];
      const take = Math.min(c.length, want - copied);
      c.copy(out, copied, 0, take);
      copied += take;
    }
    return out;
  }

  _consumeBytes(count) {
    this._bufferedBytes -= count;
    const first = this._chunks[0];
    if (first.length === count) {
      this._chunks.shift();
      return first;
    }
    if (first.length > count) {
      const slice = first.subarray(0, count);
      const rem = first.subarray(count);
      this._chunks[0] = (first.buffer.byteLength > 65536 && rem.length * 4 < first.buffer.byteLength)
        ? Buffer.from(rem)
        : rem;
      return slice;
    }
    const out = Buffer.allocUnsafe(count);
    let offset = 0;
    while (offset < count && this._chunks.length > 0) {
      const c = this._chunks[0];
      const need = count - offset;
      if (c.length <= need) {
        c.copy(out, offset);
        offset += c.length;
        this._chunks.shift();
      } else {
        c.copy(out, offset, 0, need);
        const rem = c.subarray(need);
        this._chunks[0] = (c.buffer.byteLength > 65536 && rem.length * 4 < c.buffer.byteLength)
          ? Buffer.from(rem)
          : rem;
        offset += need;
      }
    }
    return out;
  }

  _onData(chunk) {
    if (this.closed || !chunk || chunk.length === 0) return;
    this._chunks.push(chunk);
    this._bufferedBytes += chunk.length;
    this._drainFrames();
  }

  _drainFrames() {
    while (this._bufferedBytes >= 2 && !this.closed) {
      const hdr = this._peekHeader(14);
      const b0 = hdr[0];
      const b1 = hdr[1];
      const fin = (b0 & 0x80) !== 0;
      const rsv = b0 & 0x70;
      const opcode = b0 & 0x0f;
      const masked = (b1 & 0x80) !== 0;
      let payloadLen = b1 & 0x7f;
      let offset = 2;

      if (rsv !== 0) {
        this.close(1002, 'unsupported rsv bits');
        return;
      }
      if (!masked) {
        this.close(1002, 'client frames must be masked');
        return;
      }
      if (payloadLen === 126) {
        if (hdr.length < 4) return;
        payloadLen = hdr.readUInt16BE(2);
        offset = 4;
      } else if (payloadLen === 127) {
        if (hdr.length < 10) return;
        const big = hdr.readBigUInt64BE(2);
        if (big > BigInt(MAX_FRAME_BYTES)) {
          this.close(1009, 'frame too large');
          return;
        }
        payloadLen = Number(big);
        offset = 10;
      }
      if (payloadLen > MAX_FRAME_BYTES) {
        this.close(1009, 'frame too large');
        return;
      }
      const frameTotal = offset + 4 + payloadLen;
      if (this._bufferedBytes < frameTotal) return;

      const frameBuf = this._consumeBytes(frameTotal);
      const maskKey = frameBuf.subarray(offset, offset + 4);
      const maskedData = frameBuf.subarray(offset + 4, frameTotal);
      const payload = unmaskPayload(maskedData, maskKey);

      this._handleFrame(fin, opcode, payload);
    }
  }

  _handleFrame(fin, opcode, payload) {
    if (opcode >= 0x8) {
      if (!fin || payload.length > 125) {
        this.close(1002, 'invalid control frame');
        return;
      }
      if (opcode === OP_CLOSE) {
        this._closeFrameExchanged = true;
        if (payload.length === 1) {
          this.close(1002, 'invalid close payload');
          return;
        }
        const rawCode = payload.length >= 2 ? payload.readUInt16BE(0) : 1000;
        const code = isValidWireCloseCode(rawCode) ? rawCode : 1002;
        const reason = payload.length > 2 ? payload.subarray(2).toString('utf8') : '';
        this.close(code, reason);
      } else if (opcode === OP_PING) {
        this.pong(payload);
        this.emit('ping', payload);
      } else if (opcode === OP_PONG) {
        this.emit('pong', payload);
      } else {
        this.close(1002, 'unknown control opcode');
      }
      return;
    }

    if (opcode === OP_CONT) {
      if (this._fragOpcode === null) {
        this.close(1002, 'unexpected continuation');
        return;
      }
      this._fragBytes += payload.length;
      if (this._fragBytes > MAX_FRAME_BYTES) {
        this.close(1009, 'message too large');
        return;
      }
      if (payload.length > 0) {
        if (this._fragChunks.length >= 4096) {
          this.close(1009, 'too many fragments');
          return;
        }
        this._fragChunks.push(payload);
      } else if (!fin) {
        this._fragZeroCount = (this._fragZeroCount || 0) + 1;
        if (this._fragZeroCount > 1024) {
          this.close(1009, 'too many empty fragments');
          return;
        }
      }
      if (fin) {
        const full = Buffer.concat(this._fragChunks);
        const op = this._fragOpcode;
        this._fragOpcode = null;
        this._fragChunks = [];
        this._fragBytes = 0;
        this._fragZeroCount = 0;
        this._deliverData(op, full);
      }
      return;
    }

    if (opcode !== OP_TEXT && opcode !== OP_BINARY) {
      this.close(1002, 'unknown data opcode');
      return;
    }
    if (this._fragOpcode !== null) {
      this.close(1002, 'interleaved data frame');
      return;
    }
    if (!fin) {
      this._fragOpcode = opcode;
      this._fragChunks = [payload];
      this._fragBytes = payload.length;
      return;
    }
    this._deliverData(opcode, payload);
  }

  _deliverData(opcode, buffer) {
    if (opcode === OP_TEXT) {
      this.emit('message', buffer.toString('utf8'), false);
    } else {
      this.emit('message', buffer, true);
    }
  }
}

export function rejectUpgrade(socket, status, reason = 'Forbidden') {
  try {
    if (socket && typeof socket.listenerCount === 'function' && socket.listenerCount('error') === 0) {
      socket.on('error', () => {});
    }
    socket.end(
      `HTTP/1.1 ${status} ${reason}\r\n` +
      'Connection: close\r\n' +
      'Content-Length: 0\r\n' +
      'Cache-Control: no-store\r\n\r\n'
    );
  } catch (_endErr) {
    try { socket.destroy(); } catch (_destroyErr) { /* best-effort rejectUpgrade teardown */ }
  }
}

const RFC6455_WS_KEY_RE = /^[A-Za-z0-9+/]{22}==$/;
const WS_HEADER_CTRL_RE = /[\x00-\x1f\x7f]/;

/**
 * Perform RFC 6455 HTTP/1.1 Upgrade handshake and return a GbridgeWsConnection.
 */
export function upgradeWebSocket(req, socket, head, meta = {}) {
  if (socket && typeof socket.listenerCount === 'function' && socket.listenerCount('error') === 0) {
    socket.on('error', () => {});
  }
  const method = req?.method;
  const rawUpgrade = req?.headers?.upgrade;
  const upgrade = typeof rawUpgrade === 'string' ? rawUpgrade.trim().toLowerCase() : '';
  const rawConnection = req?.headers?.connection;
  const connectionTokens = (Array.isArray(rawConnection) ? rawConnection : (typeof rawConnection === 'string' ? [rawConnection] : []))
    .flatMap((v) => String(v).split(','))
    .map((t) => t.trim().toLowerCase())
    .filter(Boolean);
  const hasUpgradeConnection = connectionTokens.includes('upgrade');
  const rawKey = req?.headers?.['sec-websocket-key'];
  const key = typeof rawKey === 'string' && !WS_HEADER_CTRL_RE.test(rawKey) ? rawKey.trim() : '';
  const rawVersion = req?.headers?.['sec-websocket-version'];
  const version = typeof rawVersion === 'string' ? rawVersion.trim() : '';
  if (
    method !== 'GET' ||
    upgrade !== 'websocket' ||
    !hasUpgradeConnection ||
    !RFC6455_WS_KEY_RE.test(key) ||
    version !== '13'
  ) {
    rejectUpgrade(socket, 400, 'Bad WebSocket Upgrade');
    return null;
  }
  const accept = createHash('sha1').update(`${key}${WS_GUID}`).digest('base64');
  try {
    socket.write(
      'HTTP/1.1 101 Switching Protocols\r\n' +
      'Upgrade: websocket\r\n' +
      'Connection: Upgrade\r\n' +
      `Sec-WebSocket-Accept: ${accept}\r\n\r\n`
    );
  } catch (_writeErr) {
    try { socket.destroy(); } catch (_destroyErr) { /* best-effort handshake teardown */ }
    return null;
  }
  return new GbridgeWsConnection(socket, head, meta);
}
