import 'dart:async';
import 'dart:convert';
import 'dart:io';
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

String _normalizeHostForIpParse(String host) {
  var h = host.trim();
  if (h.startsWith('[') && h.endsWith(']') && h.length > 2) {
    h = h.substring(1, h.length - 1);
  }
  return h;
}

bool _isDisallowedIpv4Bytes(int b0, int b1, int b2, int b3) {
  // 0.0.0.0/8 (unspecified / "this host on this network")
  if (b0 == 0) return true;
  // 127.0.0.0/8 (loopback)
  if (b0 == 127) return true;
  // 169.254.0.0/16 (link-local & AWS/GCP/Azure cloud metadata 169.254.169.254)
  if (b0 == 169 && b1 == 254) return true;
  // 100.100.100.200 (Alibaba Cloud metadata endpoint)
  if (b0 == 100 && b1 == 100 && b2 == 100 && b3 == 200) return true;
  // 224.0.0.0/4 (multicast) & 240.0.0.0/4 (reserved / broadcast)
  if (b0 >= 224) return true;
  return false;
}

/// Returns `true` when [address] belongs to a loopback, unspecified, link-local,
/// cloud metadata, multicast, or reserved range that must never be reached by
/// [fetchRemoteBytes].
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
    // IPv4-mapped IPv6 (::ffff:a.b.c.d)
    var first10Zero = true;
    for (var i = 0; i < 10; i++) {
      if (raw[i] != 0) {
        first10Zero = false;
        break;
      }
    }
    if (first10Zero && raw[10] == 0xff && raw[11] == 0xff) {
      return _isDisallowedIpv4Bytes(raw[12], raw[13], raw[14], raw[15]);
    }
    // IPv4-compatible IPv6 (::a.b.c.d)
    if (first10Zero && raw[10] == 0 && raw[11] == 0) {
      return _isDisallowedIpv4Bytes(raw[12], raw[13], raw[14], raw[15]);
    }
    // Link-local (fe80::/10)
    if (raw[0] == 0xfe && (raw[1] & 0xc0) == 0x80) return true;
    // Multicast (ff00::/8)
    if (raw[0] == 0xff) return true;
    // AWS IPv6 IMDS (fd00:ec2::254)
    if (raw[0] == 0xfd &&
        raw[1] == 0x00 &&
        raw[2] == 0x0e &&
        raw[3] == 0xc2 &&
        raw[4] == 0 &&
        raw[5] == 0 &&
        raw[6] == 0 &&
        raw[7] == 0 &&
        raw[8] == 0 &&
        raw[9] == 0 &&
        raw[10] == 0 &&
        raw[11] == 0 &&
        raw[12] == 0 &&
        raw[13] == 0 &&
        raw[14] == 0x02 &&
        raw[15] == 0x54) {
      return true;
    }
    return false;
  }
  return true;
}

bool _isDisallowedRemoteHostname(String host) {
  var h = _normalizeHostForIpParse(host).toLowerCase();
  while (h.endsWith('.')) {
    h = h.substring(0, h.length - 1);
  }
  if (h.isEmpty || h.contains('%')) return true;
  if (h == 'localhost' ||
      h.endsWith('.localhost') ||
      h == 'metadata.google.internal' ||
      h == 'metadata.goog') {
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
  final parsedIp = InternetAddress.tryParse(_normalizeHostForIpParse(uri.host));
  if (parsedIp != null && isDisallowedRemoteIp(parsedIp)) return false;
  return true;
}

bool _isRedirectStatus(int statusCode) =>
    statusCode == HttpStatus.movedPermanently ||
    statusCode == HttpStatus.found ||
    statusCode == HttpStatus.seeOther ||
    statusCode == HttpStatus.temporaryRedirect ||
    statusCode == HttpStatus.permanentRedirect;

Future<bool> _verifyRemoteFetchHop(
  Uri uri,
  Duration remainingBudget,
  Future<List<InternetAddress>> Function(String host) lookup,
) async {
  if (!_isAllowedRemoteFetchUriSyntax(uri)) return false;
  final host = _normalizeHostForIpParse(uri.host);
  final parsedIp = InternetAddress.tryParse(host);
  if (parsedIp != null) {
    return !isDisallowedRemoteIp(parsedIp);
  }
  final resolved = await lookup(host).timeout(remainingBudget);
  if (resolved.isEmpty) return false;
  for (final addr in resolved) {
    if (isDisallowedRemoteIp(addr)) return false;
  }
  return true;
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
/// a unified total [timeout] budget with manual redirect and SSRF validation.
Future<Uint8List?> fetchRemoteBytes(
  String url, {
  int maxBytes = 24 * 1024 * 1024,
  Duration timeout = const Duration(seconds: 15),
  @visibleForTesting Future<List<InternetAddress>> Function(String host)? dnsLookup,
  @visibleForTesting HttpClient Function()? httpClientFactory,
}) async {
  if (maxBytes <= 0 || timeout <= Duration.zero) return null;
  final initialUri = Uri.tryParse(url.trim());
  if (!_isAllowedRemoteFetchUriSyntax(initialUri)) return null;

  final lookup = dnsLookup ?? InternetAddress.lookup;
  final stopwatch = Stopwatch()..start();
  Duration? remainingBudget() {
    final remaining = timeout - stopwatch.elapsed;
    return remaining > Duration.zero ? remaining : null;
  }

  final client = (httpClientFactory ?? HttpClient.new)();
  try {
    var currentUri = initialUri!;
    for (var hop = 0; hop <= _kMaxRemoteFetchRedirects; hop++) {
      final dnsBudget = remainingBudget();
      if (dnsBudget == null) return null;
      final hopAllowed = await _verifyRemoteFetchHop(currentUri, dnsBudget, lookup);
      if (!hopAllowed) return null;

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
        final location = res.headers.value(HttpHeaders.locationHeader)?.trim();
        if (location == null || location.isEmpty) return null;
        final locationUri = Uri.tryParse(location);
        if (locationUri == null) return null;
        currentUri = currentUri.resolveUri(locationUri);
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
    if (!downloads.existsSync()) downloads.createSync(recursive: true);
    var target = File('${downloads.path}${Platform.pathSeparator}$base');
    if (target.existsSync()) {
      final dot = base.lastIndexOf('.');
      final stem = dot > 0 ? base.substring(0, dot) : base;
      final ext = dot > 0 ? base.substring(dot) : '';
      for (var i = 1; i < 100; i++) {
        final cand = File('${downloads.path}${Platform.pathSeparator}$stem ($i)$ext');
        if (!cand.existsSync()) {
          target = cand;
          break;
        }
      }
    }
    target.writeAsBytesSync(bytes, flush: true);
    return true;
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
