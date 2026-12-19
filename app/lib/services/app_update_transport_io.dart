import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'sha256_util.dart';

class AppUpdateHttpResponse {
  const AppUpdateHttpResponse({required this.statusCode, required this.body});
  final int statusCode;
  final String body;
}

const int kAppUpdateMaxRedirects = 8;

/// Returns true only when [uri]'s host is an official GitHub domain
/// (`github.com` or a subdomain such as `api.github.com`), preventing path-based
/// spoofing such as `https://evil.test/github.com/...`.
bool isAppUpdateGitHubHost(Uri uri) {
  final host = uri.host.toLowerCase();
  return host == 'github.com' || host.endsWith('.github.com');
}

String _normalizeHostForPolicy(String rawHost) {
  var host = rawHost.trim().toLowerCase();
  if (host.startsWith('[') && host.endsWith(']') && host.length >= 2) {
    host = host.substring(1, host.length - 1);
  }
  while (host.endsWith('.')) {
    host = host.substring(0, host.length - 1);
  }
  return host;
}

Uint8List? _tryParseLegacyIpv4(String host) {
  if (host.isEmpty) return null;
  final parts = host.split('.');
  if (parts.isEmpty || parts.length > 4) return null;
  final values = <int>[];
  for (final part in parts) {
    if (part.isEmpty) return null;
    int? parsed;
    if (part.startsWith('0x')) {
      if (part.length <= 2) return null;
      final hex = part.substring(2);
      if (!RegExp(r'^[0-9a-f]+$').hasMatch(hex)) return null;
      parsed = int.tryParse(hex, radix: 16);
    } else if (part.length > 1 && part.startsWith('0')) {
      if (!RegExp(r'^[0-7]+$').hasMatch(part)) return null;
      parsed = int.tryParse(part, radix: 8);
    } else {
      if (!RegExp(r'^[0-9]+$').hasMatch(part)) return null;
      parsed = int.tryParse(part, radix: 10);
    }
    if (parsed == null || parsed < 0) return null;
    values.add(parsed);
  }
  for (var i = 0; i < values.length - 1; i++) {
    if (values[i] > 255) return null;
  }
  final maxLast = 1 << (8 * (5 - values.length));
  if (values.last >= maxLast) return null;
  var ipv4 = values.last;
  for (var i = 0; i < values.length - 1; i++) {
    ipv4 += values[i] << (8 * (3 - i));
  }
  return Uint8List.fromList([
    (ipv4 >> 24) & 0xff,
    (ipv4 >> 16) & 0xff,
    (ipv4 >> 8) & 0xff,
    ipv4 & 0xff,
  ]);
}

Uint8List? _extractEmbeddedIpv4FromIpv6(Uint8List raw) {
  if (raw.length != 16) return null;
  var prefixZero = true;
  for (var i = 0; i < 10; i++) {
    if (raw[i] != 0) {
      prefixZero = false;
      break;
    }
  }
  if (!prefixZero) return null;
  // IPv4-mapped IPv6 (::ffff:a.b.c.d)
  if (raw[10] == 0xff && raw[11] == 0xff) {
    return Uint8List.sublistView(raw, 12, 16);
  }
  // IPv4-compatible IPv6 (::a.b.c.d), excluding :: and ::1
  if (raw[10] == 0 &&
      raw[11] == 0 &&
      (raw[12] != 0 || raw[13] != 0 || raw[14] != 0 || raw[15] > 1)) {
    return Uint8List.sublistView(raw, 12, 16);
  }
  return null;
}

({bool isIpv6, Uint8List bytes})? _parseIpLiteral(String normalizedHost) {
  if (normalizedHost.isEmpty) return null;
  final zoneIdx = normalizedHost.indexOf('%');
  final stripped = zoneIdx >= 0 ? normalizedHost.substring(0, zoneIdx) : normalizedHost;
  // Parse legacy/octal/hex/short IPv4 forms before InternetAddress.tryParse,
  // because Dart's InternetAddress.tryParse interprets leading-zero octets
  // (e.g. 0177.0.0.1) as decimal rather than octal.
  final legacyV4 = _tryParseLegacyIpv4(stripped);
  if (legacyV4 != null) {
    return (isIpv6: false, bytes: legacyV4);
  }
  final parsed = InternetAddress.tryParse(stripped);
  if (parsed != null) {
    return (isIpv6: parsed.type == InternetAddressType.IPv6, bytes: parsed.rawAddress);
  }
  return null;
}

bool _isLinkLocalOrMetadataHost(String rawHost) {
  final host = _normalizeHostForPolicy(rawHost);
  if (host == 'metadata.google.internal' || host == 'metadata.goog') {
    return true;
  }
  final ip = _parseIpLiteral(host);
  if (ip == null) return false;
  if (!ip.isIpv6) {
    return ip.bytes[0] == 169 && ip.bytes[1] == 254;
  }
  // fe80::/10
  if (ip.bytes[0] == 0xfe && (ip.bytes[1] & 0xc0) == 0x80) {
    return true;
  }
  final embeddedV4 = _extractEmbeddedIpv4FromIpv6(ip.bytes);
  if (embeddedV4 != null) {
    return embeddedV4[0] == 169 && embeddedV4[1] == 254;
  }
  return false;
}

bool _isLoopbackHost(String rawHost) {
  final host = _normalizeHostForPolicy(rawHost);
  if (host == 'localhost' || host.endsWith('.localhost')) {
    return true;
  }
  final ip = _parseIpLiteral(host);
  if (ip == null) return false;
  if (!ip.isIpv6) {
    return ip.bytes[0] == 127;
  }
  // ::1
  var first15Zero = true;
  for (var i = 0; i < 15; i++) {
    if (ip.bytes[i] != 0) {
      first15Zero = false;
      break;
    }
  }
  if (first15Zero && ip.bytes[15] == 1) {
    return true;
  }
  final embeddedV4 = _extractEmbeddedIpv4FromIpv6(ip.bytes);
  if (embeddedV4 != null) {
    return embeddedV4[0] == 127;
  }
  return false;
}

bool _isUnspecifiedHost(String rawHost) {
  final host = _normalizeHostForPolicy(rawHost);
  final ip = _parseIpLiteral(host);
  if (ip == null) return false;
  if (!ip.isIpv6) {
    return ip.bytes[0] == 0;
  }
  var allZero = true;
  for (var i = 0; i < 16; i++) {
    if (ip.bytes[i] != 0) {
      allZero = false;
      break;
    }
  }
  if (allZero) return true;
  final embeddedV4 = _extractEmbeddedIpv4FromIpv6(ip.bytes);
  if (embeddedV4 != null) {
    return embeddedV4[0] == 0;
  }
  return false;
}

String _formatAppUpdateByteLimit(int maxBytes) {
  const oneMiB = 1024 * 1024;
  const oneKiB = 1024;
  if (maxBytes >= oneMiB) {
    if (maxBytes % oneMiB == 0) {
      return '${maxBytes ~/ oneMiB} MB';
    }
    return '${(maxBytes / oneMiB).toStringAsFixed(1)} MB';
  }
  if (maxBytes >= oneKiB) {
    if (maxBytes % oneKiB == 0) {
      return '${maxBytes ~/ oneKiB} KB';
    }
    return '${(maxBytes / oneKiB).toStringAsFixed(1)} KB';
  }
  return '$maxBytes B';
}

/// Resolves an HTTP redirect `Location` relative to [currentUri] and blocks
/// control-character injection, backslash authority confusion, credentialed
/// targets, non-HTTP(S) schemes, insecure protocol downgrades (`https` ->
/// non-`https`), missing hostnames, link-local/cloud metadata endpoints, and
/// public-to-loopback/unspecified SSRF redirects.
Uri resolveSafeAppUpdateRedirectUri(Uri currentUri, String rawLocation) {
  for (var i = 0; i < rawLocation.length; i++) {
    final code = rawLocation.codeUnitAt(i);
    if (code <= 0x1F || code == 0x7F) {
      throw HttpException('更新请求重定向目标包含非法控制字符', uri: currentUri);
    }
  }
  final loc = rawLocation.trim();
  if (loc.isEmpty) {
    throw HttpException('更新请求重定向缺少 Location 响应头', uri: currentUri);
  }
  final beforeQueryOrFragment = loc.split(RegExp(r'[?#]')).first;
  if (beforeQueryOrFragment.contains(r'\')) {
    throw HttpException('更新请求重定向目标包含非法反斜杠', uri: currentUri);
  }
  final Uri nextUri;
  try {
    nextUri = currentUri.resolve(loc);
  } on FormatException {
    throw HttpException('更新请求重定向目标地址格式非法', uri: currentUri);
  }
  final currentScheme = currentUri.scheme.toLowerCase();
  final nextScheme = nextUri.scheme.toLowerCase();
  if (nextScheme != 'http' && nextScheme != 'https') {
    throw HttpException('拒绝不支持的重定向协议（$nextScheme）', uri: nextUri);
  }
  if (currentScheme == 'https' && nextScheme != 'https') {
    throw HttpException('拒绝不安全的 HTTPS 降级重定向', uri: nextUri);
  }
  if (nextUri.userInfo.isNotEmpty) {
    throw HttpException('拒绝含用户凭据的重定向目标', uri: currentUri);
  }
  if (nextUri.host.isEmpty) {
    throw HttpException('更新请求重定向目标缺少主机名', uri: nextUri);
  }
  if (_isLinkLocalOrMetadataHost(nextUri.host)) {
    throw HttpException('拒绝重定向到链路本地或云元数据地址', uri: nextUri);
  }
  if (!_isLoopbackHost(currentUri.host) &&
      (_isLoopbackHost(nextUri.host) || _isUnspecifiedHost(nextUri.host))) {
    throw HttpException('拒绝从公网地址重定向到本机回环或未指定地址', uri: nextUri);
  }
  return nextUri;
}

Future<AppUpdateHttpResponse> fetchAppUpdateJson(
  Uri uri, {
  Duration timeout = const Duration(seconds: 12),
  int maxBytes = 2 * 1024 * 1024,
}) async {
  final client = HttpClient()..connectionTimeout = timeout;
  final deadline = DateTime.now().add(timeout);
  Duration remainingBudget() {
    final rem = deadline.difference(DateTime.now());
    if (rem <= Duration.zero) {
      throw TimeoutException('HTTP request timed out', timeout);
    }
    return rem;
  }

  try {
    var currentUri = uri;
    HttpClientResponse? resp;
    for (var hop = 0; hop <= kAppUpdateMaxRedirects; hop++) {
      final req = await client.getUrl(currentUri).timeout(remainingBudget());
      req.followRedirects = false;
      final isGitHubTarget = isAppUpdateGitHubHost(currentUri);
      if (isGitHubTarget) {
        req.headers.set(HttpHeaders.acceptHeader, 'application/vnd.github+json');
        req.headers.set('X-GitHub-Api-Version', '2022-11-28');
      } else {
        req.headers.set(HttpHeaders.acceptHeader, 'application/json');
      }
      req.headers.set(HttpHeaders.userAgentHeader, 'GrassBag-App');
      req.headers.set(HttpHeaders.cacheControlHeader, 'no-cache');
      req.headers.set('Pragma', 'no-cache');
      final candidateResp = await req.close().timeout(remainingBudget());
      final sc = candidateResp.statusCode;
      if (sc == 301 || sc == 302 || sc == 303 || sc == 307 || sc == 308) {
        final loc = candidateResp.headers.value(HttpHeaders.locationHeader) ?? '';
        unawaited(candidateResp.drain<void>().catchError((_) {}));
        if (hop == kAppUpdateMaxRedirects) {
          throw HttpException(
            '更新元数据重定向次数超过 $kAppUpdateMaxRedirects 跳安全上限（HTTP $sc）',
            uri: currentUri,
          );
        }
        currentUri = resolveSafeAppUpdateRedirectUri(currentUri, loc);
        continue;
      }
      resp = candidateResp;
      break;
    }
    if (resp == null) {
      throw HttpException('更新元数据重定向次数过多', uri: uri);
    }
    final bodyBudget = remainingBudget();
    final builder = BytesBuilder(copy: false);
    final done = Completer<Uint8List>();
    late StreamSubscription<List<int>> sub;
    sub = resp.listen(
      (chunk) {
        if (builder.length + chunk.length > maxBytes) {
          unawaited(sub.cancel());
          if (!done.isCompleted) {
            done.completeError(
              HttpException(
                '更新元数据响应体超过 ${_formatAppUpdateByteLimit(maxBytes)} 安全上限',
                uri: currentUri,
              ),
            );
          }
          return;
        }
        builder.add(chunk);
      },
      onError: (Object err, StackTrace st) {
        if (!done.isCompleted) done.completeError(err, st);
      },
      onDone: () {
        if (!done.isCompleted) done.complete(builder.takeBytes());
      },
      cancelOnError: true,
    );
    final rawBytes = await done.future.timeout(
      bodyBudget,
      onTimeout: () {
        unawaited(sub.cancel());
        throw TimeoutException('HTTP response timed out', timeout);
      },
    );
    final body = utf8.decode(rawBytes, allowMalformed: true);
    return AppUpdateHttpResponse(statusCode: resp.statusCode, body: body);
  } finally {
    client.close(force: true);
  }
}

Future<AppUpdateMirrorProbeResult> probeAppUpdateMirror(
  Uri uri, {
  required String label,
  Duration timeout = const Duration(milliseconds: 4500),
  int maxSampleBytes = 256 * 1024,
  Duration maxStreamDuration = const Duration(milliseconds: 1800),
  bool Function()? isCancelled,
  void Function(void Function() abort)? onAbortReady,
}) async {
  final sw = Stopwatch()..start();
  final client = HttpClient()..connectionTimeout = timeout;
  var aborted = false;
  void abortNow() {
    aborted = true;
    try {
      client.close(force: true);
    } catch (_) {}
  }

  onAbortReady?.call(abortNow);
  try {
    if (aborted || isCancelled?.call() == true) {
      return AppUpdateMirrorProbeResult(uri: uri, label: label, ok: false, error: '已取消');
    }
    final deadline = DateTime.now().add(timeout);
    Duration remainingBudget() {
      final rem = deadline.difference(DateTime.now());
      if (rem <= Duration.zero) {
        throw TimeoutException('Mirror probe timed out', timeout);
      }
      return rem;
    }

    var currentUri = uri;
    HttpClientResponse? resp;
    for (var hop = 0; hop <= kAppUpdateMaxRedirects; hop++) {
      if (aborted || isCancelled?.call() == true) {
        return AppUpdateMirrorProbeResult(uri: uri, label: label, ok: false, error: '已取消');
      }
      final req = await client.getUrl(currentUri).timeout(remainingBudget());
      req.followRedirects = false;
      req.headers.set(HttpHeaders.userAgentHeader, 'GrassBag-App');
      req.headers.set(HttpHeaders.acceptEncodingHeader, 'identity');
      req.headers.set(HttpHeaders.cacheControlHeader, 'no-cache');
      req.headers.set('Pragma', 'no-cache');
      if (maxSampleBytes > 0) {
        req.headers.set(HttpHeaders.rangeHeader, 'bytes=0-${maxSampleBytes - 1}');
      }
      final candidateResp = await req.close().timeout(remainingBudget());
      final sc = candidateResp.statusCode;
      if (sc == 301 || sc == 302 || sc == 303 || sc == 307 || sc == 308) {
        final loc = candidateResp.headers.value(HttpHeaders.locationHeader) ?? '';
        unawaited(candidateResp.drain<void>().catchError((_) {}));
        if (hop == kAppUpdateMaxRedirects) {
          return AppUpdateMirrorProbeResult(
            uri: uri,
            label: label,
            ok: false,
            latencyMs: sw.elapsedMilliseconds,
            error: 'HTTP $sc 重定向异常',
          );
        }
        try {
          currentUri = resolveSafeAppUpdateRedirectUri(currentUri, loc);
        } on HttpException catch (e) {
          return AppUpdateMirrorProbeResult(
            uri: uri,
            label: label,
            ok: false,
            latencyMs: sw.elapsedMilliseconds,
            error: e.message,
          );
        }
        continue;
      }
      resp = candidateResp;
      break;
    }

    if (resp == null || (resp.statusCode != 200 && resp.statusCode != 206)) {
      final sc = resp?.statusCode ?? 0;
      if (resp != null) {
        unawaited(resp.drain<void>().catchError((_) {}));
      }
      return AppUpdateMirrorProbeResult(
        uri: uri,
        label: label,
        ok: false,
        latencyMs: sw.elapsedMilliseconds,
        error: sc > 0 ? 'HTTP $sc' : '连接失败',
      );
    }

    final mime = resp.headers.contentType?.mimeType.toLowerCase() ?? '';
    if (mime == 'text/html' || mime == 'application/xhtml+xml') {
      unawaited(resp.drain<void>().catchError((_) {}));
      return AppUpdateMirrorProbeResult(
        uri: uri,
        label: label,
        ok: false,
        latencyMs: sw.elapsedMilliseconds,
        error: '返回异常网页',
      );
    }

    final remaining = remainingBudget();
    final maxStreamWait = maxStreamDuration + const Duration(milliseconds: 400);
    final streamWaitBudget = remaining < maxStreamWait ? remaining : maxStreamWait;

    final latencyMs = sw.elapsedMilliseconds;
    final transferSw = Stopwatch();
    final magic = <int>[];
    var sampledBytes = 0;
    final done = Completer<void>();
    late StreamSubscription<List<int>> sub;

    void finishProbe() {
      if (!done.isCompleted) {
        done.complete();
      }
      unawaited(sub.cancel().catchError((_) {}));
    }

    Timer? streamCapTimer;
    sub = resp.listen(
      (chunk) {
        if (aborted || isCancelled?.call() == true) {
          finishProbe();
          return;
        }
        if (!transferSw.isRunning) {
          transferSw.start();
          streamCapTimer = Timer(maxStreamDuration, finishProbe);
        }
        if (magic.length < 4) {
          final need = 4 - magic.length;
          magic.addAll(chunk.length <= need ? chunk : chunk.sublist(0, need));
          if (magic.length == 4 &&
              (magic[0] != 0x50 || magic[1] != 0x4B || magic[2] != 0x03 || magic[3] != 0x04)) {
            finishProbe();
            return;
          }
        }
        sampledBytes += chunk.length;
        if (sampledBytes >= maxSampleBytes) {
          finishProbe();
        }
      },
      onError: (_) => finishProbe(),
      onDone: finishProbe,
      cancelOnError: true,
    );

    await done.future.timeout(
      streamWaitBudget,
      onTimeout: () {
        finishProbe();
      },
    );
    streamCapTimer?.cancel();
    transferSw.stop();

    if (aborted || isCancelled?.call() == true) {
      return AppUpdateMirrorProbeResult(uri: uri, label: label, ok: false, error: '已取消');
    }
    final validApkMagic = magic.length == 4 &&
        magic[0] == 0x50 &&
        magic[1] == 0x4B &&
        magic[2] == 0x03 &&
        magic[3] == 0x04;
    if (!validApkMagic || sampledBytes < 1024) {
      return AppUpdateMirrorProbeResult(
        uri: uri,
        label: label,
        ok: false,
        latencyMs: latencyMs,
        bytesSampled: sampledBytes,
        error: validApkMagic ? '样本不足' : '非有效 APK 载荷',
      );
    }

    // Use real payload transfer duration (floored at 15ms to avoid zero-division noise on cached LAN)
    // blended lightly with a small response setup fraction when transfer is ultra-short.
    final transferSec = transferSw.elapsedMicroseconds / 1000000.0;
    final effectiveSec = transferSec < 0.015 ? 0.015 : transferSec;
    final bps = sampledBytes / effectiveSec;
    return AppUpdateMirrorProbeResult(
      uri: uri,
      label: label,
      ok: true,
      latencyMs: latencyMs,
      bytesPerSecond: bps,
      bytesSampled: sampledBytes,
    );
  } catch (e) {
    return AppUpdateMirrorProbeResult(
      uri: uri,
      label: label,
      ok: false,
      latencyMs: sw.elapsedMilliseconds,
      error: e is TimeoutException ? '超时' : '不可达',
    );
  } finally {
    client.close(force: true);
  }
}

Future<String> downloadAppUpdateApk(
  Uri uri,
  String destinationPath, {
  void Function(int receivedBytes, int totalBytes)? onProgress,
  bool Function()? isCancelled,
  int? expectedSizeBytes,
  String? expectedSha256,
  void Function(void Function() abort)? onAbortReady,
  bool allowSlowFailover = false,
  double minSustainedBytesPerSecond = 48 * 1024,
  Duration slowStallWindow = const Duration(seconds: 10),
}) async {
  final destFile = File(destinationPath);
  await destFile.parent.create(recursive: true);
  final partFile = File('$destinationPath.part');
  if (await partFile.exists()) {
    await partFile.delete();
  }

  // Only append cache-busting query param on direct GitHub URLs; keep mirror paths untouched
  // so reverse-proxy mirrors (e.g. ghfast.top) never treat `_t` as part of the upstream path.
  final hostLower = uri.host.toLowerCase();
  final isDirectGitHub = hostLower == 'github.com' ||
      hostLower.endsWith('.github.com') ||
      hostLower.endsWith('.githubusercontent.com');
  final downloadUri = isDirectGitHub
      ? uri.replace(
          queryParameters: {
            ...uri.queryParameters,
            '_t': '${DateTime.now().millisecondsSinceEpoch}',
          },
        )
      : uri;

  final client = HttpClient()..connectionTimeout = const Duration(seconds: 20);
  var aborted = false;
  onAbortReady?.call(() {
    aborted = true;
    try {
      client.close(force: true);
    } catch (_) {}
  });
  IOSink? sink;
  try {
    if (aborted || isCancelled?.call() == true) {
      throw const AppUpdateDownloadCancelledException();
    }
    const maxApkBytes = 512 * 1024 * 1024; // 512 MiB hard safety cap
    var currentUri = downloadUri;
    HttpClientResponse? resp;
    for (var hop = 0; hop <= kAppUpdateMaxRedirects; hop++) {
      if (aborted || isCancelled?.call() == true) {
        throw const AppUpdateDownloadCancelledException();
      }
      final req = await client.getUrl(currentUri).timeout(const Duration(seconds: 25));
      req.followRedirects = false;
      req.headers.set(HttpHeaders.userAgentHeader, 'GrassBag-App');
      req.headers.set(HttpHeaders.acceptEncodingHeader, 'identity');
      req.headers.set(HttpHeaders.cacheControlHeader, 'no-cache');
      req.headers.set('Pragma', 'no-cache');
      final candidateResp = await req.close().timeout(const Duration(seconds: 25));
      if (aborted || isCancelled?.call() == true) {
        unawaited(candidateResp.drain<void>().catchError((_) {}));
        throw const AppUpdateDownloadCancelledException();
      }
      final sc = candidateResp.statusCode;
      if (sc == 301 || sc == 302 || sc == 303 || sc == 307 || sc == 308) {
        final loc = candidateResp.headers.value(HttpHeaders.locationHeader) ?? '';
        unawaited(candidateResp.drain<void>().catchError((_) {}));
        if (hop == kAppUpdateMaxRedirects) {
          throw HttpException(
            'APK 下载重定向次数超过 $kAppUpdateMaxRedirects 跳安全上限（HTTP $sc）',
            uri: currentUri,
          );
        }
        currentUri = resolveSafeAppUpdateRedirectUri(currentUri, loc);
        continue;
      }
      resp = candidateResp;
      break;
    }
    if (resp == null) {
      throw HttpException('APK 下载重定向次数过多', uri: downloadUri);
    }
    if (resp.statusCode < 200 || resp.statusCode >= 300) {
      throw HttpException('APK 下载失败（HTTP ${resp.statusCode}）', uri: currentUri);
    }
    final mime = resp.headers.contentType?.mimeType.toLowerCase() ?? '';
    if (mime == 'text/html' || mime == 'application/xhtml+xml') {
      throw HttpException('镜像返回了异常网页，正在切换备用源', uri: currentUri);
    }

    final totalBytes = resp.contentLength; // -1 if unknown
    if (totalBytes > maxApkBytes) {
      throw HttpException('APK 文件超过 512 MB 安全上限', uri: currentUri);
    }
    var receivedBytes = 0;
    var bytesSinceFlush = 0;
    final cleanExpectedSha = expectedSha256?.trim().toLowerCase() ?? '';
    final sha256 = cleanExpectedSha.isNotEmpty ? StreamingSha256() : null;
    sink = partFile.openWrite();
    onProgress?.call(0, totalBytes);

    final downloadSw = Stopwatch()..start();
    var slowWindowStartMs = 0;
    var slowWindowStartBytes = 0;
    const warmUpMs = 6000;

    await for (final chunk in resp.timeout(const Duration(seconds: 30))) {
      if (aborted || isCancelled?.call() == true) {
        throw const AppUpdateDownloadCancelledException();
      }
      receivedBytes += chunk.length;
      if (receivedBytes > maxApkBytes) {
        throw HttpException('APK 下载体积超过 512 MB 安全上限', uri: currentUri);
      }
      sha256?.add(chunk);
      sink.add(chunk);
      bytesSinceFlush += chunk.length;
      if (bytesSinceFlush >= 1024 * 1024) {
        bytesSinceFlush = 0;
        await sink.flush();
      }
      onProgress?.call(receivedBytes, totalBytes);

      if (allowSlowFailover &&
          minSustainedBytesPerSecond > 0 &&
          (totalBytes <= 0 || receivedBytes < totalBytes)) {
        final elapsedMs = downloadSw.elapsedMilliseconds;
        if (elapsedMs >= warmUpMs) {
          if (slowWindowStartMs == 0) {
            slowWindowStartMs = elapsedMs;
            slowWindowStartBytes = receivedBytes;
          } else if (elapsedMs - slowWindowStartMs >= slowStallWindow.inMilliseconds) {
            final windowSec = (elapsedMs - slowWindowStartMs) / 1000.0;
            final windowBps = (receivedBytes - slowWindowStartBytes) / windowSec;
            if (windowBps < minSustainedBytesPerSecond) {
              throw AppUpdateSlowRouteException(windowBps);
            }
            slowWindowStartMs = elapsedMs;
            slowWindowStartBytes = receivedBytes;
          }
        }
      }
    }
    await sink.flush();
    await sink.close();
    sink = null;

    if (aborted || isCancelled?.call() == true) {
      throw const AppUpdateDownloadCancelledException();
    }
    if (receivedBytes <= 0) {
      throw const HttpException('下载的 APK 文件为空，请重试');
    }
    if (totalBytes > 0 && receivedBytes != totalBytes) {
      throw HttpException('APK 下载不完整（已接收 $receivedBytes / $totalBytes 字节）', uri: downloadUri);
    }
    if (expectedSizeBytes != null && expectedSizeBytes > 0 && receivedBytes != expectedSizeBytes) {
      throw HttpException(
        'APK 文件大小校验失败（实际 $receivedBytes 字节，预期 $expectedSizeBytes 字节）',
        uri: downloadUri,
      );
    }
    if (sha256 != null && cleanExpectedSha.isNotEmpty) {
      final actualSha = sha256.digestHex();
      if (actualSha != cleanExpectedSha) {
        throw HttpException(
          'APK SHA-256 完整性校验失败，已拦截潜在篡改文件，正在切换备用源',
          uri: downloadUri,
        );
      }
    }
    // Verify APK ZIP local file header magic (`PK\x03\x04`) before replacing installed cache!
    final raf = await partFile.open(mode: FileMode.read);
    try {
      final magic = await raf.read(4);
      if (magic.length < 4 ||
          magic[0] != 0x50 ||
          magic[1] != 0x4B ||
          magic[2] != 0x03 ||
          magic[3] != 0x04) {
        throw HttpException('下载的文件不是有效的 APK 安装包，正在切换备用源', uri: downloadUri);
      }
    } finally {
      await raf.close();
    }

    // Prune older cached `grassbag-*.apk` installers to avoid >100MB cache bloat.
    try {
      await for (final entity in destFile.parent.list()) {
        if (entity is File && entity.path != partFile.path) {
          final lower = entity.path.toLowerCase();
          if (lower.endsWith('.apk') || lower.endsWith('.apk.part')) {
            await entity.delete().catchError((_) => entity);
          }
        }
      }
    } catch (_) {}

    if (await destFile.exists()) {
      await destFile.delete();
    }
    await partFile.rename(destinationPath);
    return destinationPath;
  } catch (err) {
    try {
      await sink?.close();
    } catch (_) {}
    try {
      if (await partFile.exists()) {
        await partFile.delete();
      }
    } catch (_) {}
    if (aborted || isCancelled?.call() == true) {
      throw const AppUpdateDownloadCancelledException();
    }
    rethrow;
  } finally {
    client.close(force: true);
  }
}

class AppUpdateDownloadCancelledException implements Exception {
  const AppUpdateDownloadCancelledException();

  @override
  String toString() => '已取消下载';
}

class AppUpdateSlowRouteException implements Exception {
  const AppUpdateSlowRouteException(this.bytesPerSecond);
  final double bytesPerSecond;

  @override
  String toString() => '当前线路下载速度过慢，正在切换更快镜像';
}

class AppUpdateMirrorProbeResult {
  const AppUpdateMirrorProbeResult({
    required this.uri,
    required this.label,
    required this.ok,
    this.latencyMs = 0,
    this.bytesPerSecond = 0.0,
    this.bytesSampled = 0,
    this.error,
  });

  final Uri uri;
  final String label;
  final bool ok;
  final int latencyMs;
  final double bytesPerSecond;
  final int bytesSampled;
  final String? error;

  double estimatedSecondsForBytes(int referenceBytes) {
    if (!ok || bytesPerSecond <= 1.0) return double.infinity;
    final ref = referenceBytes > 0 ? referenceBytes : 35 * 1024 * 1024;
    return (latencyMs / 1000.0) + (ref / bytesPerSecond);
  }

  String get formattedSpeed {
    if (!ok || bytesPerSecond <= 0) return '不可用';
    if (bytesPerSecond >= 1024 * 1024) {
      return '${(bytesPerSecond / (1024 * 1024)).toStringAsFixed(1)} MB/s';
    }
    if (bytesPerSecond >= 1024) {
      return '${(bytesPerSecond / 1024).toStringAsFixed(0)} KB/s';
    }
    return '${bytesPerSecond.round()} B/s';
  }
}
