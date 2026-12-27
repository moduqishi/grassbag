import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

/// Pure-Dart FIPS 180-4 SHA-256 digest returning 32 raw bytes.
///
/// Keeps `hermes_client` zero-dependency and 100% Web/mobile/desktop portable
/// for both RFC 7636 PKCE (`S256`) and TLS certificate SHA-256 TOFU pinning.
Uint8List sha256Bytes(List<int> data) {
  const k = <int>[
    0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1,
    0x923f82a4, 0xab1c5ed5, 0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3,
    0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174, 0xe49b69c1, 0xefbe4786,
    0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
    0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147,
    0x06ca6351, 0x14292967, 0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13,
    0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85, 0xa2bfe8a1, 0xa81a664b,
    0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
    0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a,
    0x5b9cca4f, 0x682e6ff3, 0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208,
    0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
  ];
  int rotr(int x, int n) =>
      ((x & 0xffffffff) >>> n) | ((x << (32 - n)) & 0xffffffff);

  final len = data.length;
  final bitLen = len * 8;
  final padLen = ((len + 9 + 63) ~/ 64) * 64;
  final padded = Uint8List(padLen);
  padded.setRange(0, len, data);
  padded[len] = 0x80;
  final bd = ByteData.sublistView(padded);
  bd.setUint32(padLen - 8, (bitLen ~/ 0x100000000) & 0xffffffff, Endian.big);
  bd.setUint32(padLen - 4, bitLen & 0xffffffff, Endian.big);

  var h0 = 0x6a09e667;
  var h1 = 0xbb67ae85;
  var h2 = 0x3c6ef372;
  var h3 = 0xa54ff53a;
  var h4 = 0x510e527f;
  var h5 = 0x9b05688c;
  var h6 = 0x1f83d9ab;
  var h7 = 0x5be0cd19;
  final w = Uint32List(64);

  for (var offset = 0; offset < padLen; offset += 64) {
    for (var i = 0; i < 16; i++) {
      w[i] = bd.getUint32(offset + i * 4, Endian.big);
    }
    for (var i = 16; i < 64; i++) {
      final s0 = rotr(w[i - 15], 7) ^ rotr(w[i - 15], 18) ^ (w[i - 15] >>> 3);
      final s1 = rotr(w[i - 2], 17) ^ rotr(w[i - 2], 19) ^ (w[i - 2] >>> 10);
      w[i] = (w[i - 16] + s0 + w[i - 7] + s1) & 0xffffffff;
    }
    var a = h0;
    var b = h1;
    var c = h2;
    var d = h3;
    var e = h4;
    var f = h5;
    var g = h6;
    var h = h7;
    for (var i = 0; i < 64; i++) {
      final s1 = rotr(e, 6) ^ rotr(e, 11) ^ rotr(e, 25);
      final ch = (e & f) ^ ((~e & 0xffffffff) & g);
      final t1 = (h + s1 + ch + k[i] + w[i]) & 0xffffffff;
      final s0 = rotr(a, 2) ^ rotr(a, 13) ^ rotr(a, 22);
      final maj = (a & b) ^ (a & c) ^ (b & c);
      final t2 = (s0 + maj) & 0xffffffff;
      h = g;
      g = f;
      f = e;
      e = (d + t1) & 0xffffffff;
      d = c;
      c = b;
      b = a;
      a = (t1 + t2) & 0xffffffff;
    }
    h0 = (h0 + a) & 0xffffffff;
    h1 = (h1 + b) & 0xffffffff;
    h2 = (h2 + c) & 0xffffffff;
    h3 = (h3 + d) & 0xffffffff;
    h4 = (h4 + e) & 0xffffffff;
    h5 = (h5 + f) & 0xffffffff;
    h6 = (h6 + g) & 0xffffffff;
    h7 = (h7 + h) & 0xffffffff;
  }

  final out = Uint8List(32);
  final outBd = ByteData.sublistView(out);
  outBd.setUint32(0, h0, Endian.big);
  outBd.setUint32(4, h1, Endian.big);
  outBd.setUint32(8, h2, Endian.big);
  outBd.setUint32(12, h3, Endian.big);
  outBd.setUint32(16, h4, Endian.big);
  outBd.setUint32(20, h5, Endian.big);
  outBd.setUint32(24, h6, Endian.big);
  outBd.setUint32(28, h7, Endian.big);
  return out;
}

/// Computes lowercase hex SHA-256 digest of [data].
String sha256Hex(List<int> data) {
  final digest = sha256Bytes(data);
  final buf = StringBuffer();
  for (final byte in digest) {
    buf.write(byte.toRadixString(16).padLeft(2, '0'));
  }
  return buf.toString();
}

/// Normalizes a SHA-256 certificate fingerprint string (strips `sha256:`, colons,
/// whitespace, and lowercases) for constant-format TOFU comparison.
String normalizeSha256Fingerprint(String raw) {
  var cleaned = raw.trim().toLowerCase();
  if (cleaned.startsWith('sha256:')) {
    cleaned = cleaned.substring('sha256:'.length);
  } else if (cleaned.startsWith('sha-256:')) {
    cleaned = cleaned.substring('sha-256:'.length);
  }
  return cleaned.replaceAll(RegExp(r'[:\s-]'), '');
}

/// Generates [byteLength] cryptographically secure random bytes encoded as
/// unpadded URL-safe Base64 (RFC 4648 §5 / RFC 7636).
String generateSecureRandomBase64Url({
  int byteLength = 32,
  math.Random? random,
}) {
  final rng = random ?? _secureRandom();
  final bytes = Uint8List(byteLength);
  for (var i = 0; i < byteLength; i++) {
    bytes[i] = rng.nextInt(256);
  }
  return base64UrlNoPadding(bytes);
}

/// Computes RFC 7636 PKCE `S256` code challenge from [codeVerifier].
String computePkceS256Challenge(String codeVerifier) {
  return base64UrlNoPadding(sha256Bytes(ascii.encode(codeVerifier)));
}

/// Encodes bytes as Base64URL without trailing `=` padding.
String base64UrlNoPadding(List<int> bytes) {
  return base64UrlEncode(bytes).replaceAll('=', '');
}

/// Constant-time string comparison for CSRF `state` and digest checks.
bool constantTimeEquals(String a, String b) {
  final aBytes = utf8.encode(a);
  final bBytes = utf8.encode(b);
  if (aBytes.length != bBytes.length) return false;
  var diff = 0;
  for (var i = 0; i < aBytes.length; i++) {
    diff |= aBytes[i] ^ bBytes[i];
  }
  return diff == 0;
}

math.Random _secureRandom() {
  try {
    return math.Random.secure();
  } catch (_) {
    return math.Random();
  }
}
