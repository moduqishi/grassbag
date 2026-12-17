/**
 * GrassBag iOS Sharp Stand-in (`ios-sharp-shim.mjs`)
 * Parses PNG / JPEG / GIF / WebP headers in pure JS for `.metadata()` and delegates
 * pixel resize / auto-orient / JPEG encoding to Apple's hardware-accelerated ImageIO /
 * CoreGraphics via GrassBag's local iOS Native RPC server (`/v1/image/transform`).
 */
import http from 'node:http';

function parseImageHeader(buf) {
  if (!Buffer.isBuffer(buf) || buf.length < 16) return null;
  // PNG: 89 50 4E 47 0D 0A 1A 0A
  if (
    buf[0] === 0x89 &&
    buf[1] === 0x50 &&
    buf[2] === 0x4e &&
    buf[3] === 0x47 &&
    buf.length >= 26
  ) {
    const width = buf.readUInt32BE(16);
    const height = buf.readUInt32BE(20);
    const colorType = buf[25];
    const hasAlpha = colorType === 4 || colorType === 6;
    return { format: 'png', width, height, space: 'srgb', channels: hasAlpha ? 4 : 3, hasAlpha };
  }
  // GIF: GIF87a / GIF89a
  if (buf[0] === 0x47 && buf[1] === 0x49 && buf[2] === 0x46 && buf.length >= 10) {
    const width = buf.readUInt16LE(6);
    const height = buf.readUInt16LE(8);
    return { format: 'gif', width, height, space: 'srgb', channels: 4, hasAlpha: true };
  }
  // WebP: RIFF....WEBP
  if (
    buf.toString('ascii', 0, 4) === 'RIFF' &&
    buf.toString('ascii', 8, 12) === 'WEBP' &&
    buf.length >= 30
  ) {
    const chunk = buf.toString('ascii', 12, 16);
    if (chunk === 'VP8X') {
      const width = 1 + buf.readUIntLE(24, 3);
      const height = 1 + buf.readUIntLE(27, 3);
      const hasAlpha = (buf[20] & 0x10) !== 0;
      return { format: 'webp', width, height, space: 'srgb', channels: hasAlpha ? 4 : 3, hasAlpha };
    }
    if (chunk === 'VP8 ' && buf.length >= 30) {
      const width = buf.readUInt16LE(26) & 0x3fff;
      const height = buf.readUInt16LE(28) & 0x3fff;
      return { format: 'webp', width, height, space: 'srgb', channels: 3, hasAlpha: false };
    }
    if (chunk === 'VP8L' && buf.length >= 25) {
      const b0 = buf[21];
      const b1 = buf[22];
      const b2 = buf[23];
      const b3 = buf[24];
      const width = 1 + (((b1 & 0x3f) << 8) | b0);
      const height = 1 + (((b3 & 0x0f) << 10) | (b2 << 2) | ((b1 & 0xc0) >> 6));
      return { format: 'webp', width, height, space: 'srgb', channels: 4, hasAlpha: true };
    }
  }
  // JPEG: FF D8
  if (buf[0] === 0xff && buf[1] === 0xd8) {
    let offset = 2;
    let orientation = 1;
    while (offset + 4 < buf.length) {
      if (buf[offset] !== 0xff) {
        offset += 1;
        continue;
      }
      const marker = buf[offset + 1];
      if (marker === 0xff) {
        offset += 1;
        continue;
      }
      if (marker === 0xd8 || marker === 0xd9) {
        offset += 2;
        continue;
      }
      if (offset + 4 >= buf.length) break;
      const segLen = buf.readUInt16BE(offset + 2);
      if (segLen < 2 || offset + 2 + segLen > buf.length) break;
      if (
        (marker >= 0xc0 && marker <= 0xc3) ||
        (marker >= 0xc5 && marker <= 0xc7) ||
        (marker >= 0xc9 && marker <= 0xcb) ||
        (marker >= 0xcd && marker <= 0xcf)
      ) {
        if (offset + 9 < buf.length) {
          const height = buf.readUInt16BE(offset + 5);
          const width = buf.readUInt16BE(offset + 7);
          const channels = buf[offset + 9] || 3;
          return {
            format: 'jpeg',
            width,
            height,
            space: 'srgb',
            channels,
            hasAlpha: false,
            orientation,
          };
        }
      }
      offset += 2 + segLen;
    }
  }
  return null;
}

function transformViaIosNativeRpc(inputBuf, opts) {
  const port = Number(process.env.IOS_NATIVE_RPC_PORT || 0);
  const token = process.env.IOS_NATIVE_RPC_TOKEN || '';
  if (!port || !token) {
    return Promise.resolve(inputBuf);
  }
  const query = new URLSearchParams({
    format: opts.format || 'jpeg',
    quality: String(opts.quality ?? 84),
    ...(opts.width ? { width: String(opts.width) } : {}),
    ...(opts.height ? { height: String(opts.height) } : {}),
    withoutEnlargement: opts.withoutEnlargement !== false ? '1' : '0',
    autoOrient: opts.autoOrient ? '1' : '0',
  });

  return new Promise((resolve, reject) => {
    const req = http.request(
      {
        host: '127.0.0.1',
        port,
        path: `/v1/image/transform?${query.toString()}`,
        method: 'POST',
        timeout: 15_000,
        headers: {
          'content-type': 'application/octet-stream',
          'content-length': inputBuf.length,
          authorization: `Bearer ${token}`,
        },
      },
      (res) => {
        const chunks = [];
        res.on('data', (c) => chunks.push(c));
        res.on('end', () => {
          const out = Buffer.concat(chunks);
          if (res.statusCode >= 200 && res.statusCode < 300 && out.length > 0) {
            resolve(out);
          } else {
            reject(new Error(`iOS native image transform failed (${res.statusCode})`));
          }
        });
      },
    );
    req.on('timeout', () => req.destroy(new Error('iOS native image transform timed out')));
    req.on('error', reject);
    req.end(inputBuf);
  });
}

class IosSharpPipeline {
  constructor(input, state = null) {
    if (state) {
      Object.assign(this, state);
      return;
    }
    this.input = Buffer.isBuffer(input)
      ? input
      : input instanceof Uint8Array
        ? Buffer.from(input.buffer, input.byteOffset, input.byteLength)
        : Buffer.from(String(input || ''));
    this.autoOrient = false;
    this.resizeOpts = null;
    this.outputFormat = null;
    this.quality = 84;
  }

  clone() {
    return new IosSharpPipeline(null, {
      input: this.input,
      autoOrient: this.autoOrient,
      resizeOpts: this.resizeOpts ? { ...this.resizeOpts } : null,
      outputFormat: this.outputFormat,
      quality: this.quality,
    });
  }

  async metadata() {
    const info = parseImageHeader(this.input);
    if (!info) {
      throw new Error('Input buffer contains unsupported image format');
    }
    return { ...info, size: this.input.length, hasProfile: false };
  }

  rotate() {
    this.autoOrient = true;
    return this;
  }

  toColourspace() {
    return this;
  }

  flatten() {
    return this;
  }

  resize(widthOrOpts, height, extra) {
    if (typeof widthOrOpts === 'object' && widthOrOpts !== null) {
      this.resizeOpts = { ...widthOrOpts };
    } else {
      this.resizeOpts = {
        width: typeof widthOrOpts === 'number' ? widthOrOpts : undefined,
        height: typeof height === 'number' ? height : undefined,
        ...(extra || {}),
      };
    }
    return this;
  }

  jpeg(opts = {}) {
    this.outputFormat = 'jpeg';
    if (typeof opts.quality === 'number') this.quality = opts.quality;
    return this;
  }

  png() {
    this.outputFormat = 'png';
    return this;
  }

  webp(opts = {}) {
    // ImageIO encodes JPEG/PNG universally across iOS 15+; fall back cleanly to JPEG when WebP output is requested.
    this.outputFormat = 'jpeg';
    if (typeof opts.quality === 'number') this.quality = opts.quality;
    return this;
  }

  async toBuffer(opts) {
    const info = parseImageHeader(this.input);
    const format = this.outputFormat || info?.format || 'jpeg';
    const needsTransform =
      this.autoOrient ||
      Boolean(this.resizeOpts) ||
      (this.outputFormat && info && this.outputFormat !== info.format);
    const data = needsTransform
      ? await transformViaIosNativeRpc(this.input, {
          format,
          quality: this.quality,
          width: this.resizeOpts?.width,
          height: this.resizeOpts?.height,
          withoutEnlargement: this.resizeOpts?.withoutEnlargement !== false,
          autoOrient: this.autoOrient,
        })
      : this.input;

    if (opts && opts.resolveWithObject) {
      const outMeta = parseImageHeader(data) || info || { width: 0, height: 0, channels: 3, format };
      return {
        data,
        info: {
          format: outMeta.format,
          width: outMeta.width,
          height: outMeta.height,
          channels: outMeta.channels || 3,
          size: data.length,
        },
      };
    }
    return data;
  }
}

export default function sharp(input, options) {
  return new IosSharpPipeline(input, null, options);
}
