import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter/widgets.dart';

import '../../services/native_bridge.dart';

/// Platform IO implementation (Android / iOS / macOS / Linux / Windows / VM).
bool get supportsWebIframeEmbed => false;

Widget buildWebIframeView({
  required String viewType,
  required String url,
}) {
  return const SizedBox.shrink();
}

void updateWebIframeUrl(String viewType, String url, {bool forceReload = false}) {}

void disposeWebIframe(String viewType) {}

/// Launches `http://` or `https://` URLs in the system browser on desktop platforms.
/// Returns `false` on mobile (Android/iOS handled via [GrassBagNativeBridge.openExternalUrl])
/// or when the URL scheme is unsupported.
bool openUrlInNewTab(String url) {
  final uri = Uri.tryParse(url.trim());
  if (uri == null ||
      (uri.scheme != 'http' && uri.scheme != 'https') ||
      uri.host.isEmpty) {
    return false;
  }
  try {
    if (Platform.isIOS || Platform.isMacOS) {
      unawaited(GrassBagNativeBridge.instance.openExternalUrl(uri.toString()));
      return true;
    }
    if (Platform.isLinux) {
      unawaited(
        Process.start('xdg-open', [uri.toString()], mode: ProcessStartMode.detached)
            .then<void>((_) {}, onError: (_) {}),
      );
      return true;
    }
    if (Platform.isWindows) {
      unawaited(
        Process.start(
          'rundll32',
          ['url.dll,FileProtocolHandler', uri.toString()],
          mode: ProcessStartMode.detached,
        ).then<void>((_) {}, onError: (_) {}),
      );
      return true;
    }
  } catch (_) {}
  return false;
}

String? readBrowserQueryParam(String key) => null;

String? readBrowserOrigin() => null;

Future<({String name, String mimeType, Uint8List bytes})?> pickWebFile({
  String accept = '*/*',
}) async =>
    null;

bool downloadWebTextFile(String filename, String content) {
  return downloadWebBytes(
    filename,
    Uint8List.fromList(utf8.encode(content)),
    mimeType: 'text/plain',
  );
}

const int _kMaxRemoteFetchRedirects = 5;
const int _kMaxDownloadDuplicateIndex = 99;
const int _kMaxDownloadFallbackAttempts = 8;

final RegExp _kHexDigitsPattern = RegExp(r'^[0-9a-f]+$');
final RegExp _kOctalDigitsPattern = RegExp(r'^[0-7]+$');
final RegExp _kDecimalDigitsPattern = RegExp(r'^[0-9]+$');

String _normalizeHostForIpParse(String host) {
  var h = host.trim();
  if (h.startsWith('[') && h.endsWith(']') && h.length > 2) {
    h = h.substring(1, h.length - 1);
  }
  return h;
}

String _normalizeHostKey(String host) {
  var h = _normalizeHostForIpParse(host).toLowerCase();
  while (h.endsWith('.')) {
    h = h.substring(0, h.length - 1);
  }
  return h;
}

bool _hasUnsafeUrlChars(String rawUrl) {
  for (var i = 0; i < rawUrl.length; i++) {
    final code = rawUrl.codeUnitAt(i);
    if (code <= 0x1F || code == 0x7F) {
      return true;
    }
  }
  final beforeQueryOrFragment = rawUrl.trim().split(RegExp(r'[?#]')).first;
  return beforeQueryOrFragment.contains(r'\');
}

Uint8List? _tryParseLegacyIpv4(String normalizedHost) {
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

InternetAddress? _tryParseRemoteIpLiteral(String rawHost) {
  final trimmed = rawHost.trim();
  if (trimmed.isEmpty) return null;
  final hasBrackets = trimmed.startsWith('[') || trimmed.endsWith(']');
  final normalized = _normalizeHostKey(trimmed);
  if (normalized.isEmpty || normalized.contains('%')) return null;

  if (!hasBrackets) {
    final legacyV4 = _tryParseLegacyIpv4(normalized);
    if (legacyV4 != null) {
      return InternetAddress.fromRawAddress(
        legacyV4,
        type: InternetAddressType.IPv4,
      );
    }
  }
  if (hasBrackets && !(trimmed.startsWith('[') && trimmed.endsWith(']'))) {
    return null;
  }
  return InternetAddress.tryParse(normalized);
}

bool _isDisallowedIpv4Bytes(int b0, int b1, int b2, int b3) {
  // 0.0.0.0/8 (unspecified / "this host on this network")
  if (b0 == 0) return true;
  // 10.0.0.0/8 (RFC 1918 private network)
  if (b0 == 10) return true;
  // 100.64.0.0/10 (CGNAT / Shared Address Space, RFC 6598; includes Alibaba Cloud IMDS 100.100.100.200)
  if (b0 == 100 && b1 >= 64 && b1 <= 127) return true;
  // 127.0.0.0/8 (loopback)
  if (b0 == 127) return true;
  // 169.254.0.0/16 (link-local & AWS/GCP/Azure cloud metadata 169.254.169.254)
  if (b0 == 169 && b1 == 254) return true;
  // 172.16.0.0/12 (RFC 1918 private network)
  if (b0 == 172 && b1 >= 16 && b1 <= 31) return true;
  // 192.0.0.0/24 (IETF Protocol Assignments) & 192.0.2.0/24 (TEST-NET-1)
  if (b0 == 192 && b1 == 0 && (b2 == 0 || b2 == 2)) return true;
  // 192.168.0.0/16 (RFC 1918 private network)
  if (b0 == 192 && b1 == 168) return true;
  // 198.18.0.0/15 (Benchmarking, RFC 2544)
  if (b0 == 198 && (b1 == 18 || b1 == 19)) return true;
  // 198.51.100.0/24 (TEST-NET-2)
  if (b0 == 198 && b1 == 51 && b2 == 100) return true;
  // 203.0.113.0/24 (TEST-NET-3)
  if (b0 == 203 && b1 == 0 && b2 == 113) return true;
  // 224.0.0.0/4 (multicast) & 240.0.0.0/4 (reserved / broadcast)
  if (b0 >= 224) return true;
  return false;
}

bool _isDisallowedIpv6Bytes(Uint8List raw) {
  if (raw.length != 16) return true;

  // Unspecified (::)
  if (raw.every((b) => b == 0)) return true;

  // Loopback (::1)
  var first15Zero = true;
  for (var i = 0; i < 15; i++) {
    if (raw[i] != 0) {
      first15Zero = false;
      break;
    }
  }
  if (first15Zero && raw[15] == 1) return true;

  var first8Zero = true;
  for (var i = 0; i < 8; i++) {
    if (raw[i] != 0) {
      first8Zero = false;
      break;
    }
  }
  if (first8Zero) {
    // IPv4-translated IPv6 (::ffff:0:a.b.c.d, RFC 2765)
    if (raw[8] == 0xff && raw[9] == 0xff && raw[10] == 0x00 && raw[11] == 0x00) {
      return _isDisallowedIpv4Bytes(raw[12], raw[13], raw[14], raw[15]);
    }
    if (raw[8] == 0 && raw[9] == 0) {
      // IPv4-mapped IPv6 (::ffff:a.b.c.d)
      if (raw[10] == 0xff && raw[11] == 0xff) {
        return _isDisallowedIpv4Bytes(raw[12], raw[13], raw[14], raw[15]);
      }
      // IPv4-compatible IPv6 (::a.b.c.d)
      if (raw[10] == 0 && raw[11] == 0) {
        return _isDisallowedIpv4Bytes(raw[12], raw[13], raw[14], raw[15]);
      }
    }
  }

  // NAT64 well-known prefix (64:ff9b::/96, RFC 6052) and local-use prefix (64:ff9b:1::/48, RFC 8215)
  if (raw[0] == 0x00 && raw[1] == 0x64 && raw[2] == 0xff && raw[3] == 0x9b) {
    if (raw[4] == 0x00 && raw[5] == 0x01) {
      return true;
    }
    var midZero = true;
    for (var i = 4; i < 12; i++) {
      if (raw[i] != 0) {
        midZero = false;
        break;
      }
    }
    if (midZero) return true;
  }

  // Reserved 0000::/8 (excluding ::1 and IPv4-mapped/compatible/translated handled above)
  if (raw[0] == 0x00) return true;

  // Discard-Only 100::/64 (RFC 6666)
  if (raw[0] == 0x01 &&
      raw[1] == 0x00 &&
      raw[2] == 0x00 &&
      raw[3] == 0x00 &&
      raw[4] == 0x00 &&
      raw[5] == 0x00 &&
      raw[6] == 0x00 &&
      raw[7] == 0x00) {
    return true;
  }

  // Teredo tunneling (2001:0000::/32, RFC 4380)
  if (raw[0] == 0x20 && raw[1] == 0x01 && raw[2] == 0x00 && raw[3] == 0x00) {
    return true;
  }

  // Documentation (2001:db8::/32, RFC 3849)
  if (raw[0] == 0x20 && raw[1] == 0x01 && raw[2] == 0x0d && raw[3] == 0xb8) {
    return true;
  }

  // 6to4 tunneling (2002::/16, RFC 3056)
  if (raw[0] == 0x20 && raw[1] == 0x02) {
    return true;
  }

  // Unique Local Addresses fc00::/7 (RFC 4193; includes AWS IPv6 IMDS fd00:ec2::254)
  if ((raw[0] & 0xfe) == 0xfc) return true;

  // Link-Local (fe80::/10), Site-Local (fec0::/10), and reserved fe00::/9
  if (raw[0] == 0xfe) return true;

  // Multicast (ff00::/8)
  if (raw[0] == 0xff) return true;

  return false;
}

/// Returns `true` when [address] belongs to a loopback, unspecified, RFC1918
/// private, CGNAT, link-local, cloud metadata, benchmarking, documentation,
/// ULA, NAT64, 6to4, Teredo, multicast, or reserved range that must never be
/// reached by [fetchRemoteBytes].
@visibleForTesting
bool isDisallowedRemoteIp(InternetAddress address) {
  if (address.isLoopback || address.isLinkLocal || address.isMulticast) {
    return true;
  }
  final raw = address.rawAddress;
  if (address.type == InternetAddressType.IPv4 && raw.length == 4) {
    return _isDisallowedIpv4Bytes(raw[0], raw[1], raw[2], raw[3]);
  }
  if (address.type == InternetAddressType.IPv6 && raw.length == 16) {
    return _isDisallowedIpv6Bytes(raw);
  }
  return true;
}

bool _isDisallowedRemoteHostname(String host) {
  final h = _normalizeHostKey(host);
  if (h.isEmpty || h.contains('%')) return true;
  if (h == 'localhost' ||
      h.endsWith('.localhost') ||
      h == 'ip6-localhost' ||
      h == 'ip6-loopback' ||
      h == 'metadata.google.internal' ||
      h.endsWith('.metadata.google.internal') ||
      h == 'metadata.goog' ||
      h.endsWith('.metadata.goog') ||
      (h.endsWith('.local') && h.length > '.local'.length)) {
    return true;
  }
  return false;
}

bool _isAllowedRemoteFetchUriSyntax(Uri? uri) {
  if (uri == null) return false;
  final scheme = uri.scheme.toLowerCase();
  if (scheme != 'http' && scheme != 'https') return false;
  if (uri.host.isEmpty || uri.userInfo.isNotEmpty) return false;
  if (_isDisallowedRemoteHostname(uri.host)) return false;
  final parsedIp = _tryParseRemoteIpLiteral(uri.host);
  if (parsedIp != null) {
    return !isDisallowedRemoteIp(parsedIp);
  }
  // Fail closed on malformed IPv6 literals.
  if (uri.host.contains(':') || uri.host.contains('[') || uri.host.contains(']')) {
    return false;
  }
  return true;
}

bool _isRedirectStatus(int statusCode) =>
    statusCode == HttpStatus.movedPermanently ||
    statusCode == HttpStatus.found ||
    statusCode == HttpStatus.seeOther ||
    statusCode == HttpStatus.temporaryRedirect ||
    statusCode == HttpStatus.permanentRedirect;

Future<List<InternetAddress>?> _verifyRemoteFetchHop(
  Uri uri,
  Duration remainingBudget,
  Future<List<InternetAddress>> Function(String host) lookup,
) async {
  if (!_isAllowedRemoteFetchUriSyntax(uri)) return null;
  final parsedIp = _tryParseRemoteIpLiteral(uri.host);
  if (parsedIp != null) {
    return isDisallowedRemoteIp(parsedIp)
        ? null
        : List<InternetAddress>.unmodifiable(<InternetAddress>[parsedIp]);
  }
  final host = _normalizeHostKey(uri.host);
  final resolved = await lookup(host).timeout(remainingBudget);
  if (resolved.isEmpty) return null;
  for (final addr in resolved) {
    if (isDisallowedRemoteIp(addr)) return null;
  }
  return List<InternetAddress>.unmodifiable(resolved);
}

Future<ConnectionTask<Socket>> Function(Uri uri, String? proxyHost, int? proxyPort)
    _createPinnedRemoteFetchConnectionFactory({
  required Map<String, List<InternetAddress>> pinnedHosts,
  Future<ConnectionTask<Socket>> Function(InternetAddress address, int port)?
      socketConnector,
  Future<Socket> Function(Socket socket, {required String host})? tlsUpgrader,
}) {
  final connectPinned = socketConnector ??
      (InternetAddress address, int port) => Socket.startConnect(address, port);
  final upgradeTls = tlsUpgrader ??
      (Socket socket, {required String host}) =>
          SecureSocket.secure(socket, host: host);

  return (Uri uri, String? proxyHost, int? proxyPort) async {
    if (proxyHost != null && proxyHost.isNotEmpty && proxyPort != null) {
      return Socket.startConnect(proxyHost, proxyPort);
    }

    final hostKey = _normalizeHostKey(uri.host);
    final addresses = pinnedHosts[hostKey];
    if (addresses == null || addresses.isEmpty) {
      throw SocketException(
        'Blocked connection to unpinned host: ${uri.host}',
      );
    }

    final scheme = uri.scheme.toLowerCase();
    final isSecure = scheme == 'https';
    final port = (uri.hasPort && uri.port > 0) ? uri.port : (isSecure ? 443 : 80);

    // Fast path: single pinned IP for plain HTTP.
    if (!isSecure && addresses.length == 1) {
      return connectPinned(addresses.first, port);
    }

    final completer = Completer<Socket>();
    var cancelled = false;
    ConnectionTask<Socket>? activeTask;
    Socket? activeRawSocket;

    void cancel() {
      if (cancelled) return;
      cancelled = true;
      try {
        activeTask?.cancel();
      } catch (_) {}
      activeTask = null;
      final sock = activeRawSocket;
      activeRawSocket = null;
      if (sock != null) {
        try {
          sock.destroy();
        } catch (_) {}
      }
      if (!completer.isCompleted) {
        completer.completeError(
          SocketException(
            'Connection attempt cancelled, host: ${uri.host}, port: $port',
          ),
        );
      }
    }

    Future<void> connectSequential() async {
      Object? lastError;
      StackTrace? lastStackTrace;
      final tlsHost = _normalizeHostForIpParse(uri.host);
      for (final addr in addresses) {
        if (cancelled) return;
        Socket? rawSocket;
        try {
          final task = await connectPinned(addr, port);
          if (cancelled) {
            try {
              task.cancel();
            } catch (_) {}
            return;
          }
          activeTask = task;
          rawSocket = await task.socket;
          activeTask = null;
          if (cancelled) {
            try {
              rawSocket.destroy();
            } catch (_) {}
            return;
          }
          if (!isSecure) {
            if (!completer.isCompleted) {
              completer.complete(rawSocket);
            } else {
              try {
                rawSocket.destroy();
              } catch (_) {}
            }
            return;
          }
          activeRawSocket = rawSocket;
          final secureSocket = await upgradeTls(rawSocket, host: tlsHost);
          activeRawSocket = null;
          if (cancelled) {
            try {
              secureSocket.destroy();
            } catch (_) {}
            return;
          }
          if (!completer.isCompleted) {
            completer.complete(secureSocket);
          } else {
            try {
              secureSocket.destroy();
            } catch (_) {}
          }
          return;
        } catch (err, st) {
          activeTask = null;
          if (activeRawSocket != null) {
            try {
              activeRawSocket!.destroy();
            } catch (_) {}
            activeRawSocket = null;
          } else if (rawSocket != null) {
            try {
              rawSocket.destroy();
            } catch (_) {}
          }
          if (cancelled) return;
          if (err is HandshakeException || err is TlsException) {
            if (!completer.isCompleted) {
              completer.completeError(err, st);
            }
            return;
          }
          lastError = err;
          lastStackTrace = st;
        }
      }
      if (!completer.isCompleted) {
        completer.completeError(
          lastError ??
              SocketException(
                'Failed to connect to pinned host: ${uri.host}',
                address: addresses.first,
                port: port,
              ),
          lastStackTrace,
        );
      }
    }

    unawaited(connectSequential());
    return ConnectionTask.fromSocket<Socket>(completer.future, cancel);
  };
}

/// Sanitizes an untrusted filename for local download/share operations.
///
/// Strips ASCII control characters and NUL (`[\x00-\x1F\x7F]`), neutralizes
/// path separators and unsafe filename characters, and rejects `.`, `..`,
/// dot/separator-only names, or empty names by falling back to `grassbag-file`.
String sanitizeDownloadFilename(String filename) {
  final withoutControl = filename.replaceAll(RegExp(r'[\x00-\x1F\x7F]+'), '');
  final cleaned = withoutControl
      .replaceAll(RegExp(r'[/\\:*?"<>|]+'), '_')
      .trim();
  if (cleaned.isEmpty ||
      cleaned == '.' ||
      cleaned == '..' ||
      RegExp(r'^[._]+$').hasMatch(cleaned)) {
    return 'grassbag-file';
  }
  return cleaned;
}

/// Downloads raw bytes from an `http://` or `https://` URL (e.g. for saving/sharing
/// remote Markdown images in the lightbox), capped at [maxBytes] and bounded by
/// a unified total [timeout] budget with manual redirect, DNS pinning, and SSRF validation.
Future<Uint8List?> fetchRemoteBytes(
  String url, {
  int maxBytes = 24 * 1024 * 1024,
  Duration timeout = const Duration(seconds: 15),
  @visibleForTesting Future<List<InternetAddress>> Function(String host)? dnsLookup,
  @visibleForTesting HttpClient Function()? httpClientFactory,
  @visibleForTesting
  Future<ConnectionTask<Socket>> Function(InternetAddress address, int port)?
      socketConnector,
  @visibleForTesting
  Future<Socket> Function(Socket socket, {required String host})? tlsUpgrader,
}) async {
  if (maxBytes <= 0 || timeout <= Duration.zero) return null;
  if (_hasUnsafeUrlChars(url)) return null;
  final initialUri = Uri.tryParse(url.trim());
  if (!_isAllowedRemoteFetchUriSyntax(initialUri)) return null;

  final lookup = dnsLookup ?? InternetAddress.lookup;
  final stopwatch = Stopwatch()..start();
  Duration? remainingBudget() {
    final remaining = timeout - stopwatch.elapsed;
    return remaining > Duration.zero ? remaining : null;
  }

  final pinnedHosts = <String, List<InternetAddress>>{};
  final HttpClient client;
  if (httpClientFactory != null) {
    client = httpClientFactory();
  } else {
    client = HttpClient();
    client.connectionFactory = _createPinnedRemoteFetchConnectionFactory(
      pinnedHosts: pinnedHosts,
      socketConnector: socketConnector,
      tlsUpgrader: tlsUpgrader,
    );
  }

  try {
    var currentUri = initialUri!;
    for (var hop = 0; hop <= _kMaxRemoteFetchRedirects; hop++) {
      final dnsBudget = remainingBudget();
      if (dnsBudget == null) return null;
      final validatedAddresses = await _verifyRemoteFetchHop(
        currentUri,
        dnsBudget,
        lookup,
      );
      if (validatedAddresses == null || validatedAddresses.isEmpty) return null;
      pinnedHosts
        ..clear()
        ..[_normalizeHostKey(currentUri.host)] = validatedAddresses;

      final connectBudget = remainingBudget();
      if (connectBudget == null) return null;
      client.connectionTimeout = connectBudget;

      final req = await client.getUrl(currentUri).timeout(connectBudget);
      req.followRedirects = false;
      req.maxRedirects = 0;

      final responseBudget = remainingBudget();
      if (responseBudget == null) {
        req.abort();
        return null;
      }
      final res = await req.close().timeout(responseBudget);

      if (_isRedirectStatus(res.statusCode)) {
        await res.listen((_) {}).cancel();
        if (hop >= _kMaxRemoteFetchRedirects) return null;
        final rawLocation = res.headers.value(HttpHeaders.locationHeader);
        if (rawLocation == null || _hasUnsafeUrlChars(rawLocation)) return null;
        final location = rawLocation.trim();
        if (location.isEmpty) return null;
        final locationUri = Uri.tryParse(location);
        if (locationUri == null) return null;
        final nextUri = currentUri.resolveUri(locationUri);
        if (currentUri.scheme.toLowerCase() == 'https' &&
            nextUri.scheme.toLowerCase() != 'https') {
          return null;
        }
        currentUri = nextUri;
        continue;
      }

      if (res.statusCode < 200 || res.statusCode >= 300) {
        await res.listen((_) {}).cancel();
        return null;
      }
      if (res.contentLength > maxBytes) {
        await res.listen((_) {}).cancel();
        return null;
      }

      final builder = BytesBuilder(copy: false);
      var total = 0;
      final iterator = StreamIterator<List<int>>(res);
      try {
        while (true) {
          final chunkBudget = remainingBudget();
          if (chunkBudget == null) return null;
          final hasNext = await iterator.moveNext().timeout(chunkBudget);
          if (!hasNext) break;
          final chunk = iterator.current;
          total += chunk.length;
          if (total > maxBytes) return null;
          builder.add(chunk);
        }
      } finally {
        await iterator.cancel();
      }
      return builder.takeBytes();
    }
    return null;
  } catch (_) {
    return null;
  } finally {
    stopwatch.stop();
    client.close(force: true);
  }
}

String _randomDownloadSuffixHex() {
  final rng = Random.secure();
  final buf = StringBuffer();
  for (var i = 0; i < 4; i++) {
    buf.write(rng.nextInt(256).toRadixString(16).padLeft(2, '0'));
  }
  return buf.toString();
}

/// Persists [bytes] into [downloadsDir] under a sanitized [filename] without
/// following symlinks or silently overwriting existing files.
///
/// - Rejects symlinked [downloadsDir] or symlinked initial target paths (fail-closed).
/// - Uses exclusive file creation (`createSync(exclusive: true)`) to avoid TOCTOU
///   symlink/overwrite races.
/// - When `stem (1)ext` .. `stem (99)ext` are exhausted, appends a timestamp +
///   random hex suffix; if still occupied, fails closed (`false`).
@visibleForTesting
bool saveDownloadBytesToDirectory({
  required Directory downloadsDir,
  required String filename,
  required Uint8List bytes,
}) {
  if (bytes.isEmpty) return false;
  final base = sanitizeDownloadFilename(filename);
  try {
    final dirType = FileSystemEntity.typeSync(
      downloadsDir.path,
      followLinks: false,
    );
    if (dirType == FileSystemEntityType.link) {
      return false;
    }
    if (dirType == FileSystemEntityType.notFound) {
      downloadsDir.createSync(recursive: true);
      if (FileSystemEntity.typeSync(downloadsDir.path, followLinks: false) !=
          FileSystemEntityType.directory) {
        return false;
      }
    } else if (dirType != FileSystemEntityType.directory) {
      return false;
    }

    final canonicalDir = downloadsDir.resolveSymbolicLinksSync();
    final sep = Platform.pathSeparator;

    bool tryWriteExclusive(String candidateName) {
      final path = '${downloadsDir.path}$sep$candidateName';
      if (FileSystemEntity.typeSync(path, followLinks: false) !=
          FileSystemEntityType.notFound) {
        return false;
      }
      final file = File(path);
      if (file.parent.resolveSymbolicLinksSync() != canonicalDir) {
        return false;
      }
      try {
        file.createSync(exclusive: true);
      } on FileSystemException {
        return false;
      }
      if (FileSystemEntity.typeSync(file.path, followLinks: false) !=
          FileSystemEntityType.file) {
        return false;
      }
      file.writeAsBytesSync(bytes, flush: true);
      return true;
    }

    final initialPath = '${downloadsDir.path}$sep$base';
    final initialType = FileSystemEntity.typeSync(
      initialPath,
      followLinks: false,
    );
    if (initialType == FileSystemEntityType.link) {
      return false;
    }
    if (initialType == FileSystemEntityType.notFound && tryWriteExclusive(base)) {
      return true;
    }

    final dot = base.lastIndexOf('.');
    final stem = dot > 0 ? base.substring(0, dot) : base;
    final ext = dot > 0 ? base.substring(dot) : '';

    for (var i = 1; i <= _kMaxDownloadDuplicateIndex; i++) {
      final candName = '$stem ($i)$ext';
      final candPath = '${downloadsDir.path}$sep$candName';
      if (FileSystemEntity.typeSync(candPath, followLinks: false) ==
          FileSystemEntityType.notFound) {
        if (tryWriteExclusive(candName)) {
          return true;
        }
      }
    }

    for (var attempt = 0; attempt < _kMaxDownloadFallbackAttempts; attempt++) {
      final ts = DateTime.now().microsecondsSinceEpoch;
      final rand = _randomDownloadSuffixHex();
      final fallbackName = '$stem-$ts-$rand$ext';
      if (tryWriteExclusive(fallbackName)) {
        return true;
      }
    }
    return false;
  } catch (_) {
    return false;
  }
}

/// Saves bytes to `~/Downloads` on desktop platforms (macOS / Linux / Windows).
/// Returns `false` on mobile (Android/iOS handled via [GrassBagNativeBridge]).
bool downloadWebBytes(
  String filename,
  Uint8List bytes, {
  String mimeType = 'application/octet-stream',
}) {
  if (bytes.isEmpty || Platform.isAndroid) return false;
  final base = sanitizeDownloadFilename(filename);
  if (Platform.isIOS || Platform.isMacOS) {
    unawaited(
      GrassBagNativeBridge.instance.shareFileBytes(
        bytes: bytes,
        filename: base,
        mimeType: mimeType,
      ),
    );
    return true;
  }
  try {
    final home = Platform.environment['HOME'] ?? Platform.environment['USERPROFILE'];
    if (home == null || home.isEmpty) return false;
    final downloads = Directory('$home${Platform.pathSeparator}Downloads');
    return saveDownloadBytesToDirectory(
      downloadsDir: downloads,
      filename: base,
      bytes: bytes,
    );
  } catch (_) {
    return false;
  }
}

bool webAudioPlay(String source, {double volume = 1.0}) => false;
bool webAudioPause() => false;
bool webAudioResume() => false;
void webAudioStop() {}
void webAudioSetVolume(double volume) {}
bool webSpeakTts(String text) => false;
void webStopTts() {}
Future<Map<String, Object?>> webGetCurrentLocation() async => const <String, Object?>{
      'available': false,
      'latitude': 0.0,
      'longitude': 0.0,
      'accuracy': 0.0,
    };
String? readBrowserScriptingImportUrl() => null;
Widget buildWebHtmlIframeView({required String viewType, required String html}) =>
    const SizedBox.shrink();
