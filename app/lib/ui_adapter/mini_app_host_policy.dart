import 'dart:typed_data';

/// Pure-Dart, Web-safe SSRF host and URL safety policy shared across Mini-App
/// WebView bridges, remote script package importers, and HTTP/WebSocket I/O.
///
/// This module MUST remain free of `dart:io` imports so it compiles cleanly on
/// both IO (Android/iOS/macOS/Windows/Linux) and Web targets.

final RegExp _kHexDigitsPattern = RegExp(r'^[0-9a-f]+$');
final RegExp _kOctalDigitsPattern = RegExp(r'^[0-7]+$');
final RegExp _kDecimalDigitsPattern = RegExp(r'^[0-9]+$');

/// Normalizes a raw hostname or bracketed IP literal for SSRF policy checks:
/// trims whitespace, lowercases, strips `[...]` brackets, removes IPv6 `%zone`
/// identifiers, and trims trailing DNS root dots (`.`).
String normalizeMiniAppHostLiteral(String rawHost) {
  var h = rawHost.trim().toLowerCase();
  if (h.startsWith('[') && h.endsWith(']') && h.length >= 2) {
    h = h.substring(1, h.length - 1);
  }
  final pct = h.indexOf('%');
  if (pct >= 0) {
    h = h.substring(0, pct);
  }
  while (h.endsWith('.')) {
    h = h.substring(0, h.length - 1);
  }
  return h;
}

/// Parses legacy 1~4 segment decimal, octal (`0...`), or hexadecimal (`0x...`)
/// IPv4 literals (e.g. `127.1`, `0177.0.0.1`, `0x7f000001`, `2130706433`, `0`,
/// `169.254.43518`) into their canonical 4-byte representation.
///
/// Uses Web-safe unsigned shifts (`>>>`) and explicit bounds so 32-bit JS
/// bitwise semantics never overflow.
Uint8List? tryParseMiniAppLegacyIpv4(String normalizedHost) {
  if (normalizedHost.isEmpty) return null;
  final parts = normalizedHost.split('.');
  if (parts.isEmpty || parts.length > 4) return null;
  final values = <int>[];
  for (final part in parts) {
    if (part.isEmpty) return null;
    int? parsed;
    if (part.startsWith('0x')) {
      if (part.length <= 2) return null;
      final hex = part.substring(2);
      if (!_kHexDigitsPattern.hasMatch(hex)) return null;
      parsed = int.tryParse(hex, radix: 16);
    } else if (part.length > 1 && part.startsWith('0')) {
      if (!_kOctalDigitsPattern.hasMatch(part)) return null;
      parsed = int.tryParse(part, radix: 8);
    } else {
      if (!_kDecimalDigitsPattern.hasMatch(part)) return null;
      parsed = int.tryParse(part, radix: 10);
    }
    if (parsed == null || parsed < 0) return null;
    values.add(parsed);
  }

  for (var i = 0; i < values.length - 1; i++) {
    if (values[i] > 255) return null;
  }

  switch (values.length) {
    case 1:
      final v = values[0];
      if (v > 0xFFFFFFFF) return null;
      return Uint8List.fromList(<int>[
        (v >>> 24) & 0xFF,
        (v >>> 16) & 0xFF,
        (v >>> 8) & 0xFF,
        v & 0xFF,
      ]);
    case 2:
      final last = values[1];
      if (last > 0xFFFFFF) return null;
      return Uint8List.fromList(<int>[
        values[0],
        (last >>> 16) & 0xFF,
        (last >>> 8) & 0xFF,
        last & 0xFF,
      ]);
    case 3:
      final last = values[2];
      if (last > 0xFFFF) return null;
      return Uint8List.fromList(<int>[
        values[0],
        values[1],
        (last >>> 8) & 0xFF,
        last & 0xFF,
      ]);
    case 4:
      final last = values[3];
      if (last > 0xFF) return null;
      return Uint8List.fromList(<int>[
        values[0],
        values[1],
        values[2],
        last,
      ]);
    default:
      return null;
  }
}

bool _isNat64LocalPrefix(List<int> raw) =>
    raw[0] == 0x00 &&
    raw[1] == 0x64 &&
    raw[2] == 0xFF &&
    raw[3] == 0x9B &&
    raw[4] == 0x00 &&
    raw[5] == 0x01;

bool _is6to4Prefix(List<int> raw) => raw[0] == 0x20 && raw[1] == 0x02;

bool _isTeredoPrefix(List<int> raw) =>
    raw[0] == 0x20 && raw[1] == 0x01 && raw[2] == 0x00 && raw[3] == 0x00;

bool _isAwsIpv6ImdsBytes(List<int> raw) {
  if (raw[0] != 0xFD ||
      raw[1] != 0x00 ||
      raw[2] != 0x0E ||
      raw[3] != 0xC2 ||
      raw[14] != 0x02 ||
      raw[15] != 0x54) {
    return false;
  }
  for (var i = 4; i < 14; i++) {
    if (raw[i] != 0) return false;
  }
  return true;
}

/// Extracts an embedded 4-byte IPv4 address from a 16-byte IPv6 address when it
/// uses one of the standard IPv4-embedding or transition prefixes:
/// - IPv4-mapped IPv6 (`::ffff:a.b.c.d`, RFC 4291)
/// - IPv4-compatible IPv6 (`::a.b.c.d`, excluding `::` and `::1`)
/// - IPv4-translated IPv6 (`::ffff:0:a.b.c.d`, RFC 2765)
/// - NAT64 well-known (`64:ff9b::/96`, RFC 6052) and local-use (`64:ff9b:1::/48`, RFC 8215)
/// - 6to4 (`2002::/16`, RFC 3056, bytes 2..5)
/// - Teredo (`2001:0000::/32`, RFC 4380, bytes 12..15 bitwise-inverted)
Uint8List? extractMiniAppEmbeddedIpv4FromIpv6(List<int> raw) {
  if (raw.length != 16) return null;

  var first8Zero = true;
  for (var i = 0; i < 8; i++) {
    if (raw[i] != 0) {
      first8Zero = false;
      break;
    }
  }
  if (first8Zero) {
    if (raw[8] == 0 && raw[9] == 0) {
      // IPv4-mapped IPv6: ::ffff:a.b.c.d
      if (raw[10] == 0xFF && raw[11] == 0xFF) {
        return Uint8List.fromList(raw.sublist(12, 16));
      }
      // IPv4-compatible IPv6: ::a.b.c.d (excluding :: and ::1)
      if (raw[10] == 0 &&
          raw[11] == 0 &&
          (raw[12] != 0 || raw[13] != 0 || raw[14] != 0 || raw[15] > 1)) {
        return Uint8List.fromList(raw.sublist(12, 16));
      }
    }
    // IPv4-translated IPv6 (SIIT): ::ffff:0:a.b.c.d (::ffff:0:0:0/96)
    if (raw[8] == 0xFF && raw[9] == 0xFF && raw[10] == 0 && raw[11] == 0) {
      return Uint8List.fromList(raw.sublist(12, 16));
    }
  }

  // NAT64 local-use prefix (RFC 8215: full 64:ff9b:1::/48).
  if (_isNat64LocalPrefix(raw)) {
    return Uint8List.fromList(raw.sublist(12, 16));
  }

  // NAT64 well-known prefix (RFC 6052: 64:ff9b::/96).
  if (raw[0] == 0x00 &&
      raw[1] == 0x64 &&
      raw[2] == 0xFF &&
      raw[3] == 0x9B &&
      raw[4] == 0x00 &&
      raw[5] == 0x00) {
    var midZero = true;
    for (var i = 6; i < 12; i++) {
      if (raw[i] != 0) {
        midZero = false;
        break;
      }
    }
    if (midZero) {
      return Uint8List.fromList(raw.sublist(12, 16));
    }
  }

  // 6to4 (RFC 3056: 2002::/16) embeds IPv4 in bytes 2..5.
  if (_is6to4Prefix(raw)) {
    return Uint8List.fromList(raw.sublist(2, 6));
  }

  // Teredo (RFC 4380: 2001:0000::/32) embeds obfuscated client IPv4 in bytes 12..15.
  if (_isTeredoPrefix(raw)) {
    return Uint8List.fromList(<int>[
      raw[12] ^ 0xFF,
      raw[13] ^ 0xFF,
      raw[14] ^ 0xFF,
      raw[15] ^ 0xFF,
    ]);
  }

  return null;
}

/// Returns `true` if [rawHost] syntactically looks like an IPv6 literal
/// (contains `:` or uses `[` / `]` brackets) yet fails strict RFC IPv6 parsing.
///
/// Callers MUST treat malformed IPv6 literals fail-closed (blocked).
bool isMiniAppMalformedIpv6Host(String rawHost) {
  final trimmed = rawHost.trim();
  if (trimmed.isEmpty) return false;
  final hasBrackets = trimmed.startsWith('[') || trimmed.endsWith(']');
  final normalized = normalizeMiniAppHostLiteral(rawHost);
  if (!hasBrackets && !normalized.contains(':')) {
    return false;
  }
  if (normalized.isEmpty) return true;
  if (hasBrackets && !(trimmed.startsWith('[') && trimmed.endsWith(']'))) {
    return true;
  }
  try {
    final v6 = Uri.parseIPv6Address(normalized);
    return v6.length != 16;
  } on FormatException {
    return true;
  }
}

/// Parses [rawHost] as either a legacy/standard IPv4 literal or a standard IPv6
/// literal using pure-Dart parsers. Returns `null` for domain names or malformed
/// literals.
({bool isIpv6, Uint8List bytes})? tryParseMiniAppIpLiteral(String rawHost) {
  final trimmed = rawHost.trim();
  if (trimmed.isEmpty) return null;
  final hasBrackets = trimmed.startsWith('[') || trimmed.endsWith(']');
  final normalized = normalizeMiniAppHostLiteral(rawHost);
  if (normalized.isEmpty) return null;

  if (!hasBrackets) {
    final legacyV4 = tryParseMiniAppLegacyIpv4(normalized);
    if (legacyV4 != null) {
      return (isIpv6: false, bytes: legacyV4);
    }
  }

  if (hasBrackets || normalized.contains(':')) {
    if (hasBrackets && !(trimmed.startsWith('[') && trimmed.endsWith(']'))) {
      return null;
    }
    try {
      final v6 = Uri.parseIPv6Address(normalized);
      if (v6.length == 16) {
        return (isIpv6: true, bytes: Uint8List.fromList(v6));
      }
    } on FormatException {
      return null;
    }
  }

  return null;
}

/// Returns `true` if [bytes] is an IPv4 link-local / cloud metadata address
/// (`169.254.0.0/16` or Alibaba Cloud IMDS `100.100.100.200`).
bool isMiniAppLinkLocalIpv4Bytes(List<int> bytes) {
  if (bytes.length != 4) return false;
  if (bytes[0] == 169 && bytes[1] == 254) return true;
  if (bytes[0] == 100 &&
      bytes[1] == 100 &&
      bytes[2] == 100 &&
      bytes[3] == 200) {
    return true;
  }
  return false;
}

/// Returns `true` if [bytes] is an IPv4 loopback address (`127.0.0.0/8`).
bool isMiniAppLoopbackIpv4Bytes(List<int> bytes) =>
    bytes.length == 4 && bytes[0] == 127;

/// Returns `true` if [bytes] is an IPv4 unspecified address (`0.0.0.0/8`).
bool isMiniAppUnspecifiedIpv4Bytes(List<int> bytes) =>
    bytes.length == 4 && bytes[0] == 0;

/// Returns `true` if [bytes] is an IPv6 link-local (`fe80::/10`), deprecated
/// site-local (`fec0::/10`), AWS IPv6 IMDS (`fd00:ec2::254`), fail-closed
/// IPv4-transition/local-NAT64 prefix (`64:ff9b:1::/48`, `2002::/16`,
/// `2001:0000::/32`), or embeds an IPv4 link-local/metadata address
/// (IPv4-mapped, IPv4-compatible, IPv4-translated, or NAT64).
bool isMiniAppLinkLocalIpv6Bytes(List<int> bytes) {
  if (bytes.length != 16) return true; // Fail closed on malformed length.
  // Link-local (fe80::/10) and deprecated site-local (fec0::/10, RFC 3879).
  if (bytes[0] == 0xFE &&
      ((bytes[1] & 0xC0) == 0x80 || (bytes[1] & 0xC0) == 0xC0)) {
    return true;
  }
  // AWS IPv6 IMDS (fd00:ec2::254).
  if (_isAwsIpv6ImdsBytes(bytes)) {
    return true;
  }
  // Fail closed on local-use NAT64 (/48), 6to4 (/16), and Teredo (/32).
  if (_isNat64LocalPrefix(bytes) ||
      _is6to4Prefix(bytes) ||
      _isTeredoPrefix(bytes)) {
    return true;
  }
  final embeddedV4 = extractMiniAppEmbeddedIpv4FromIpv6(bytes);
  if (embeddedV4 != null) {
    return isMiniAppLinkLocalIpv4Bytes(embeddedV4);
  }
  return false;
}

/// Returns `true` if [bytes] is IPv6 loopback (`::1`) or embeds an IPv4 loopback
/// address (IPv4-mapped, IPv4-compatible, or NAT64).
bool isMiniAppLoopbackIpv6Bytes(List<int> bytes) {
  if (bytes.length != 16) return false;
  var first15Zero = true;
  for (var i = 0; i < 15; i++) {
    if (bytes[i] != 0) {
      first15Zero = false;
      break;
    }
  }
  if (first15Zero && bytes[15] == 1) {
    return true;
  }
  final embeddedV4 = extractMiniAppEmbeddedIpv4FromIpv6(bytes);
  if (embeddedV4 != null) {
    return isMiniAppLoopbackIpv4Bytes(embeddedV4);
  }
  return false;
}

/// Returns `true` if [bytes] is IPv6 unspecified (`::`) or embeds an IPv4
/// unspecified address (`0.0.0.0/8`).
bool isMiniAppUnspecifiedIpv6Bytes(List<int> bytes) {
  if (bytes.length != 16) return false;
  var allZero = true;
  for (var i = 0; i < 16; i++) {
    if (bytes[i] != 0) {
      allZero = false;
      break;
    }
  }
  if (allZero) return true;
  final embeddedV4 = extractMiniAppEmbeddedIpv4FromIpv6(bytes);
  if (embeddedV4 != null) {
    return isMiniAppUnspecifiedIpv4Bytes(embeddedV4);
  }
  return false;
}

/// Returns `true` if raw IPv4 (4-byte) or IPv6 (16-byte) [bytes] represents a
/// loopback, unspecified, or link-local/cloud-metadata address (including
/// IPv4-mapped, IPv4-compatible, and NAT64 embeddings). Fails closed on invalid length.
bool isMiniAppLoopbackOrLinkLocalIpBytes(List<int> bytes) {
  if (bytes.length == 4) {
    return isMiniAppLinkLocalIpv4Bytes(bytes) ||
        isMiniAppLoopbackIpv4Bytes(bytes) ||
        isMiniAppUnspecifiedIpv4Bytes(bytes);
  }
  if (bytes.length == 16) {
    return isMiniAppLinkLocalIpv6Bytes(bytes) ||
        isMiniAppLoopbackIpv6Bytes(bytes) ||
        isMiniAppUnspecifiedIpv6Bytes(bytes);
  }
  return true;
}

/// Returns `true` if [rawHost] identifies a cloud metadata endpoint
/// (`metadata.google.internal`, `metadata.goog`, `metadata.azure.internal`,
/// `instance-data`, `instance-data.ec2.internal`, `metadata.tencentyun.com`),
/// mDNS link-local host (`*.local`), link-local / metadata / deprecated
/// site-local / fail-closed transition IP literal (`169.254.0.0/16`,
/// `100.100.100.200`, `fe80::/10`, `fec0::/10`, `fd00:ec2::254`,
/// `64:ff9b:1::/48`, `2002::/16`, `2001:0000::/32`, including legacy IPv4
/// and IPv4-mapped/IPv4-compatible/IPv4-translated/NAT64 IPv6), or a malformed
/// IPv6 literal (fail-closed).
bool isMiniAppCloudMetadataOrLinkLocalHost(String rawHost) {
  if (isMiniAppMalformedIpv6Host(rawHost)) return true;
  final h = normalizeMiniAppHostLiteral(rawHost);
  if (h.isEmpty) return false;
  if (h == 'metadata.google.internal' ||
      h.endsWith('.metadata.google.internal') ||
      h == 'metadata.goog' ||
      h.endsWith('.metadata.goog') ||
      h == 'metadata.azure.internal' ||
      h.endsWith('.metadata.azure.internal') ||
      h == 'instance-data' ||
      h.endsWith('.instance-data') ||
      h == 'instance-data.ec2.internal' ||
      h.endsWith('.instance-data.ec2.internal') ||
      h == 'metadata.tencentyun.com' ||
      h.endsWith('.metadata.tencentyun.com') ||
      (h.endsWith('.local') && h.length > '.local'.length)) {
    return true;
  }
  final ip = tryParseMiniAppIpLiteral(rawHost);
  if (ip == null) return false;
  return ip.isIpv6
      ? isMiniAppLinkLocalIpv6Bytes(ip.bytes)
      : isMiniAppLinkLocalIpv4Bytes(ip.bytes);
}

/// Returns `true` if [rawHost] identifies a loopback hostname (`localhost`,
/// `*.localhost`, `ip6-localhost`, `ip6-loopback`) or loopback IP literal
/// (`127.0.0.0/8`, `::1`, legacy IPv4 forms, and IPv4-mapped/IPv4-compatible/NAT64 IPv6).
bool isMiniAppLoopbackHostPolicy(String rawHost) {
  final h = normalizeMiniAppHostLiteral(rawHost);
  if (h.isEmpty) return false;
  if (h == 'localhost' ||
      (h.endsWith('.localhost') && h.length > '.localhost'.length) ||
      h == 'ip6-localhost' ||
      h == 'ip6-loopback') {
    return true;
  }
  final ip = tryParseMiniAppIpLiteral(rawHost);
  if (ip == null) return false;
  return ip.isIpv6
      ? isMiniAppLoopbackIpv6Bytes(ip.bytes)
      : isMiniAppLoopbackIpv4Bytes(ip.bytes);
}

/// Unified SSRF host policy check returning `true` when [rawHost] is restricted:
/// - Loopback aliases (`localhost`, `*.localhost`, `ip6-localhost`, `ip6-loopback`)
/// - Cloud metadata & link-local aliases (`metadata.google.internal`, `metadata.goog`, `*.local`)
/// - Legacy 1~4 segment decimal/octal/hex IPv4 loopback/unspecified/link-local literals
/// - IPv6 loopback (`::1`), unspecified (`::`), link-local (`fe80::/10`), and
///   IPv4-mapped / IPv4-compatible / NAT64 embedded IPv4 restricted addresses
/// - Malformed IPv6 literals (strict fail-closed)
bool isMiniAppRestrictedHost(
  String rawHost, {
  bool treatEmptyAsRestricted = true,
}) {
  final h = normalizeMiniAppHostLiteral(rawHost);
  if (h.isEmpty) return treatEmptyAsRestricted;
  if (isMiniAppMalformedIpv6Host(rawHost)) return true;
  if (isMiniAppCloudMetadataOrLinkLocalHost(rawHost)) return true;
  if (isMiniAppLoopbackHostPolicy(rawHost)) return true;
  if (h.endsWith('.localhost')) return true;
  final ip = tryParseMiniAppIpLiteral(rawHost);
  if (ip == null) return false;
  return isMiniAppLoopbackOrLinkLocalIpBytes(ip.bytes);
}

/// Returns `true` if [rawUrl] contains backslashes (`\`) or ASCII control
/// characters (`0x00..0x1F` or `0x7F`), which can cause URL parser confusion
/// across WebView / HTTP client implementations.
bool hasMiniAppUnsafeUrlCharacters(String rawUrl) {
  for (var i = 0; i < rawUrl.length; i++) {
    final code = rawUrl.codeUnitAt(i);
    if (code <= 0x1F || code == 0x7F || code == 0x5C /* '\' */) {
      return true;
    }
  }
  return false;
}

/// Returns `true` if the authority section of [rawUrl] (between `://` and the
/// first `/`, `?`, or `#`) contains a `@` userInfo delimiter (catching both
/// `user:pass@host` and empty-userinfo `@host` forms).
bool hasMiniAppAuthorityUserInfo(String rawUrl) {
  final clean = rawUrl.trim();
  final schemeEnd = clean.indexOf('://');
  if (schemeEnd < 0) return false;
  final authStart = schemeEnd + 3;
  var authEnd = clean.length;
  for (var i = authStart; i < clean.length; i++) {
    final c = clean.codeUnitAt(i);
    if (c == 0x2F || c == 0x3F || c == 0x23) {
      authEnd = i;
      break;
    }
  }
  return clean.substring(authStart, authEnd).contains('@');
}
