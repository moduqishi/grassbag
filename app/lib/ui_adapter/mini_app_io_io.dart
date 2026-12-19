import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

class MiniAppHttpResponse {
  const MiniAppHttpResponse({
    required this.status,
    required this.statusText,
    required this.url,
    required this.headers,
    required this.bodyBytes,
  });

  final int status;
  final String statusText;
  final String url;
  final Map<String, String> headers;
  final Uint8List bodyBytes;

  bool get ok => status >= 200 && status < 300;
  String get bodyText => utf8.decode(bodyBytes, allowMalformed: true);
}

const int _kMiniAppHttpMaxBodyBytes = 16 * 1024 * 1024;
const int _kMiniAppHttpMaxRedirectsHardCap = 8;

String _normalizeSlashes(String p) => p.replaceAll('\\', '/');

String _stripTrailingSlash(String p) {
  var result = p;
  while (result.length > 1 && result.endsWith('/')) {
    if (result.length == 3 && result[1] == ':') break;
    result = result.substring(0, result.length - 1);
  }
  return result;
}

bool _isAbsoluteFsPath(String p) {
  if (p.startsWith('/') || p.startsWith(r'\\')) return true;
  return RegExp(r'^[A-Za-z]:[\\/]').hasMatch(p);
}

bool _isWithinCanonicalRoot(String candidate, String canonicalRoot) {
  final normRoot = _stripTrailingSlash(_normalizeSlashes(canonicalRoot));
  final normCandidate = _stripTrailingSlash(_normalizeSlashes(candidate));
  if (Platform.isWindows) {
    final lr = normRoot.toLowerCase();
    final lc = normCandidate.toLowerCase();
    return lc == lr || lc.startsWith('$lr/');
  }
  return normCandidate == normRoot || normCandidate.startsWith('$normRoot/');
}

String _lexicalNormalizePosix(String p) {
  final isAbs = p.startsWith('/');
  final parts = <String>[];
  for (final seg in p.split('/')) {
    if (seg.isEmpty || seg == '.') continue;
    if (seg == '..') {
      if (parts.isNotEmpty) {
        parts.removeLast();
      }
    } else {
      parts.add(seg);
    }
  }
  final joined = parts.join('/');
  return isAbs ? '/$joined' : joined;
}

/// Resolves [rawPath] strictly inside [sandboxRoot] (existing regular file only),
/// following symlinks for both the file and its parent directory to prevent escape.
/// Returns the canonical path if safe, or `null` otherwise.
String? _resolveExistingFileInsideSandboxSync(String rawPath, String sandboxRoot) {
  final cleanPath = rawPath.trim();
  final cleanRoot = sandboxRoot.trim();
  if (cleanPath.isEmpty ||
      cleanRoot.isEmpty ||
      cleanPath.contains('\u0000') ||
      cleanRoot.contains('\u0000')) {
    return null;
  }
  try {
    final rootDir = Directory(cleanRoot);
    if (!rootDir.existsSync()) return null;
    final canonicalRoot = _stripTrailingSlash(_normalizeSlashes(rootDir.resolveSymbolicLinksSync()));

    final candidatePath = _isAbsoluteFsPath(cleanPath)
        ? cleanPath
        : '$canonicalRoot/${_normalizeSlashes(cleanPath)}';

    final f = File(candidatePath);
    if (!f.existsSync()) return null;

    final canonicalTarget = _stripTrailingSlash(_normalizeSlashes(f.resolveSymbolicLinksSync()));
    final canonicalParent = _stripTrailingSlash(_normalizeSlashes(f.parent.resolveSymbolicLinksSync()));

    if (!_isWithinCanonicalRoot(canonicalTarget, canonicalRoot) ||
        !_isWithinCanonicalRoot(canonicalParent, canonicalRoot)) {
      return null;
    }
    if (FileSystemEntity.typeSync(canonicalTarget, followLinks: false) !=
        FileSystemEntityType.file) {
      return null;
    }
    return canonicalTarget;
  } catch (_) {
    return null;
  }
}

String _normalizeHostLiteral(String rawHost) {
  var h = rawHost.trim().toLowerCase();
  if (h.startsWith('[') && h.endsWith(']') && h.length >= 2) {
    h = h.substring(1, h.length - 1);
  }
  final pct = h.indexOf('%');
  if (pct >= 0) h = h.substring(0, pct);
  while (h.endsWith('.')) {
    h = h.substring(0, h.length - 1);
  }
  return h;
}

/// Returns `true` if [addr] is a link-local address (`169.254.0.0/16`, `fe80::/10`,
/// or IPv4-mapped IPv6 `::ffff:169.254.x.x`).
bool isMiniAppLinkLocalAddress(InternetAddress addr) {
  final raw = addr.rawAddress;
  if (addr.type == InternetAddressType.IPv4 && raw.length == 4) {
    return raw[0] == 169 && raw[1] == 254;
  }
  if (addr.type == InternetAddressType.IPv6 && raw.length == 16) {
    if (addr.isLinkLocal) return true;
    // IPv4-mapped IPv6: ::ffff:a.b.c.d
    final isV4Mapped = raw.sublist(0, 10).every((b) => b == 0) &&
        raw[10] == 0xff &&
        raw[11] == 0xff;
    if (isV4Mapped) {
      return raw[12] == 169 && raw[13] == 254;
    }
  }
  return false;
}

/// Returns `true` if [addr] is a loopback address (`127.0.0.0/8`, `::1`,
/// or IPv4-mapped IPv6 loopback `::ffff:127.0.0.0/104`).
bool isMiniAppLoopbackAddress(InternetAddress addr) {
  if (addr.isLoopback) return true;
  final raw = addr.rawAddress;
  if (addr.type == InternetAddressType.IPv4 && raw.length == 4) {
    return raw[0] == 127;
  }
  if (addr.type == InternetAddressType.IPv6 && raw.length == 16) {
    final isV4Mapped = raw.sublist(0, 10).every((b) => b == 0) &&
        raw[10] == 0xff &&
        raw[11] == 0xff;
    if (isV4Mapped) {
      return raw[12] == 127;
    }
  }
  return false;
}

/// Returns `true` if [addr] is loopback (`127.0.0.0/8`, `::1`, `0.0.0.0/8`, `::`)
/// or link-local (`169.254.0.0/16`, `fe80::/10`), including IPv4-mapped IPv6 forms.
bool isMiniAppLoopbackOrLinkLocalAddress(InternetAddress addr) {
  if (isMiniAppLinkLocalAddress(addr) || isMiniAppLoopbackAddress(addr)) {
    return true;
  }
  final raw = addr.rawAddress;
  if (addr.type == InternetAddressType.IPv4 && raw.length == 4) {
    return raw[0] == 0;
  }
  if (addr.type == InternetAddressType.IPv6 && raw.length == 16) {
    if (raw.every((b) => b == 0)) return true; // ::
    final isV4Mapped = raw.sublist(0, 10).every((b) => b == 0) &&
        raw[10] == 0xff &&
        raw[11] == 0xff;
    if (isV4Mapped) {
      return raw[12] == 0;
    }
  }
  return false;
}

/// Returns `true` if [rawHost] syntactically identifies a link-local address.
bool isMiniAppLinkLocalHost(String rawHost) {
  final h = _normalizeHostLiteral(rawHost);
  if (h.isEmpty) return false;
  final ip = InternetAddress.tryParse(h);
  if (ip != null) return isMiniAppLinkLocalAddress(ip);
  return false;
}

/// Returns `true` if [rawHost] syntactically identifies a loopback host
/// (`localhost`, `*.localhost`, `127.0.0.0/8`, `::1`, or IPv4-mapped IPv6
/// loopback such as `::ffff:127.0.0.1` / `::ffff:7f00:1`).
bool isMiniAppLoopbackHost(String rawHost) {
  final h = _normalizeHostLiteral(rawHost);
  if (h.isEmpty) return false;
  if (h == 'localhost' ||
      (h.endsWith('.localhost') && h.length > '.localhost'.length)) {
    return true;
  }
  final ip = InternetAddress.tryParse(h);
  if (ip != null) return isMiniAppLoopbackAddress(ip);
  return false;
}

/// Returns `true` if [rawHost] syntactically identifies localhost, loopback,
/// unspecified (`0.0.0.0`/`::`), or link-local (`169.254.0.0/16`/`fe80::/10`).
bool isMiniAppLoopbackOrLinkLocalHost(String rawHost) {
  if (isMiniAppLoopbackHost(rawHost)) return true;
  final h = _normalizeHostLiteral(rawHost);
  if (h.isEmpty) return false;
  if (h.endsWith('.localhost')) return true;
  final ip = InternetAddress.tryParse(h);
  if (ip != null) return isMiniAppLoopbackOrLinkLocalAddress(ip);
  return false;
}

/// Resolves the proxy policy for mini-app HTTP/WebSocket [uri]:
/// - Always returns `'DIRECT'` for loopback hosts (`127.0.0.0/8`, `localhost`,
///   `*.localhost`, `::1`, and IPv4-mapped IPv6 loopback forms such as
///   `::ffff:127.0.0.1` / `::ffff:7f00:1`) so system/VPN proxies cannot hijack
///   local loopback requests or receive local credentials.
/// - Falls back to [HttpClient.findProxyFromEnvironment] for non-loopback hosts.
String resolveMiniAppProxyForUri(
  Uri uri, {
  Map<String, String>? environment,
}) {
  if (isMiniAppLoopbackHost(uri.host)) {
    return 'DIRECT';
  }
  return HttpClient.findProxyFromEnvironment(uri, environment: environment);
}

/// Asynchronous DNS host resolver signature (defaults to [InternetAddress.lookup],
/// injectable in tests for deterministic offline SSRF / fail-closed verification).
typedef MiniAppHostResolver = Future<List<InternetAddress>> Function(String host);

/// Pure SSRF guard for initial HTTP/WebSocket targets:
/// - Always blocks link-local / cloud metadata addresses (`169.254.0.0/16`, `fe80::/10`,
///   `::ffff:169.254.x.x`) both syntactically and after DNS resolution.
/// - When [blockLoopback] is `true` (e.g. remote script imports), also blocks
///   `localhost`, loopback (`127.0.0.0/8`, `::1`), and unspecified (`0.0.0.0/8`, `::`).
void validateMiniAppInitialTarget({
  required Uri targetUri,
  bool blockLoopback = false,
  Iterable<InternetAddress>? resolvedTargetAddresses,
  String targetLabel = '网络请求',
}) {
  if (targetUri.host.trim().isEmpty) {
    throw StateError('安全策略拦截：$targetLabel目标缺少主机名');
  }
  if (isMiniAppLinkLocalHost(targetUri.host)) {
    throw StateError('安全策略拦截：禁止$targetLabel访问链路本地/元数据地址 (${targetUri.host})');
  }
  if (blockLoopback && isMiniAppLoopbackOrLinkLocalHost(targetUri.host)) {
    throw StateError('安全策略拦截：禁止$targetLabel访问本机回环或链路本地地址 (${targetUri.host})');
  }

  if (resolvedTargetAddresses != null) {
    if (resolvedTargetAddresses.isEmpty) {
      throw StateError(
        '安全策略拦截：$targetLabel目标域名 DNS 解析结果为空，已按 fail-closed 策略拒绝 (${targetUri.host})',
      );
    }
    for (final addr in resolvedTargetAddresses) {
      if (isMiniAppLinkLocalAddress(addr)) {
        throw StateError(
          '安全策略拦截：$targetLabel目标域名解析至链路本地/元数据地址 (${targetUri.host} -> ${addr.address})',
        );
      }
      if (blockLoopback && isMiniAppLoopbackOrLinkLocalAddress(addr)) {
        throw StateError(
          '安全策略拦截：$targetLabel目标域名解析至本机回环地址 (${targetUri.host} -> ${addr.address})',
        );
      }
    }
  }
}

/// Resolves non-literal domain names and validates the resulting IP addresses
/// fail-closed: any DNS lookup failure or empty result rejects the request.
Future<void> _validateMiniAppHostWithDnsFailClosed({
  required Uri targetUri,
  required void Function(List<InternetAddress> resolved) validateResolved,
  required Duration Function() remainingBudget,
  required String targetLabel,
  MiniAppHostResolver? hostResolver,
}) async {
  final normHost = _normalizeHostLiteral(targetUri.host);
  if (normHost.isEmpty) {
    throw StateError('安全策略拦截：$targetLabel目标缺少主机名');
  }
  // IP literals are already checked syntactically; no DNS lookup needed.
  if (InternetAddress.tryParse(normHost) != null) return;

  final resolver = hostResolver ?? InternetAddress.lookup;
  final List<InternetAddress> resolved;
  try {
    resolved = await resolver(normHost).timeout(remainingBudget());
  } on TimeoutException {
    rethrow;
  } catch (e) {
    throw StateError(
      '安全策略拦截：$targetLabel目标主机 DNS 解析失败，已按 fail-closed 策略拒绝 (${targetUri.host}: $e)',
    );
  }
  if (resolved.isEmpty) {
    throw StateError(
      '安全策略拦截：$targetLabel目标主机 DNS 解析结果为空，已按 fail-closed 策略拒绝 (${targetUri.host})',
    );
  }
  validateResolved(resolved);
}

/// Pure SSRF redirect guard: blocks external hosts from redirecting to loopback
/// or link-local targets (syntactically or via resolved DNS [resolvedTargetAddresses]),
/// and always blocks redirects to link-local/metadata addresses.
void validateMiniAppHttpRedirectTarget({
  required Uri initialUri,
  required Uri targetUri,
  Iterable<InternetAddress>? resolvedTargetAddresses,
  bool treatInitialHostAsExternalForTest = false,
}) {
  if (targetUri.scheme != 'http' && targetUri.scheme != 'https') {
    throw StateError('安全策略拦截：HTTP 重定向目标仅允许 http:// 或 https:// (${targetUri.scheme})');
  }
  if (targetUri.host.trim().isEmpty) {
    throw StateError('安全策略拦截：HTTP 重定向目标缺少主机名');
  }

  final initialIsLocal = !treatInitialHostAsExternalForTest &&
      isMiniAppLoopbackOrLinkLocalHost(initialUri.host);

  if (isMiniAppLinkLocalHost(targetUri.host)) {
    throw StateError('安全策略拦截：禁止重定向至链路本地/元数据地址 (${targetUri.host})');
  }
  if (!initialIsLocal && isMiniAppLoopbackOrLinkLocalHost(targetUri.host)) {
    throw StateError('安全策略拦截：禁止将外部 HTTP 请求重定向至本机回环或链路本地地址 (${targetUri.host})');
  }

  if (resolvedTargetAddresses != null) {
    if (resolvedTargetAddresses.isEmpty) {
      throw StateError(
        '安全策略拦截：重定向目标域名 DNS 解析结果为空，已按 fail-closed 策略拒绝 (${targetUri.host})',
      );
    }
    for (final addr in resolvedTargetAddresses) {
      if (isMiniAppLinkLocalAddress(addr)) {
        throw StateError(
          '安全策略拦截：重定向目标域名解析至链路本地/元数据地址 (${targetUri.host} -> ${addr.address})',
        );
      }
      if (!initialIsLocal && isMiniAppLoopbackOrLinkLocalAddress(addr)) {
        throw StateError(
          '安全策略拦截：外部请求重定向目标域名解析至本机回环地址 (${targetUri.host} -> ${addr.address})',
        );
      }
    }
  }
}

bool _isSameOrigin(Uri a, Uri b) {
  int effectivePort(Uri u) => u.hasPort ? u.port : (u.scheme == 'https' ? 443 : 80);
  return a.scheme.toLowerCase() == b.scheme.toLowerCase() &&
      a.host.toLowerCase() == b.host.toLowerCase() &&
      effectivePort(a) == effectivePort(b);
}

Future<MiniAppHttpResponse> miniAppHttpFetch(
  String url, {
  String method = 'GET',
  bool scriptImport = false,
  Map<String, String> headers = const {},
  Uint8List? bodyBytes,
  Duration timeout = const Duration(seconds: 20),
  int maxRedirects = 5,
  bool treatInitialHostAsExternalForTest = false,
  MiniAppHostResolver? hostResolver,
  HttpClient Function()? httpClientFactory,
}) async {
  final initialUri = Uri.tryParse(url.trim());
  if (initialUri == null ||
      (initialUri.scheme != 'http' && initialUri.scheme != 'https') ||
      initialUri.host.trim().isEmpty) {
    throw ArgumentError('仅支持 http:// 或 https:// 网络请求: $url');
  }
  final effectiveMaxRedirects = maxRedirects.clamp(0, _kMiniAppHttpMaxRedirectsHardCap);
  final stopwatch = Stopwatch()..start();

  Duration remainingBudget() {
    final left = timeout - stopwatch.elapsed;
    if (left <= Duration.zero) {
      throw TimeoutException('HTTP 请求超过总超时时间 (${timeout.inMilliseconds}ms)', timeout);
    }
    return left;
  }

  final initialLabel = scriptImport ? '远程脚本导入' : 'HTTP 请求';
  // Syntactic SSRF check on initial target (always blocks link-local/metadata;
  // also blocks loopback/localhost for remote script imports).
  validateMiniAppInitialTarget(
    targetUri: initialUri,
    blockLoopback: scriptImport,
    targetLabel: initialLabel,
  );
  // DNS-level SSRF check (fail-closed) on initial target before opening socket.
  await _validateMiniAppHostWithDnsFailClosed(
    targetUri: initialUri,
    remainingBudget: remainingBudget,
    targetLabel: initialLabel,
    hostResolver: hostResolver,
    validateResolved: (resolved) {
      validateMiniAppInitialTarget(
        targetUri: initialUri,
        blockLoopback: scriptImport,
        resolvedTargetAddresses: resolved,
        targetLabel: initialLabel,
      );
    },
  );

  final client = httpClientFactory != null
      ? httpClientFactory()
      : (HttpClient()..findProxy = resolveMiniAppProxyForUri);
  client.connectionTimeout = timeout;
  try {
    var currentUri = initialUri;
    var currentMethod = method.toUpperCase();
    var currentBody = bodyBytes;
    var currentHeaders = Map<String, String>.from(headers);
    var redirectCount = 0;

    while (true) {
      client.connectionTimeout = remainingBudget();
      final req = await client.openUrl(currentMethod, currentUri).timeout(remainingBudget());
      req.followRedirects = false;
      currentHeaders.forEach((k, v) {
        req.headers.set(k, v);
      });
      if (currentBody != null &&
          currentBody.isNotEmpty &&
          currentMethod != 'GET' &&
          currentMethod != 'HEAD') {
        req.contentLength = currentBody.length;
        req.add(currentBody);
      }
      final resp = await req.close().timeout(remainingBudget());

      final isRedirectStatus = resp.statusCode == 301 ||
          resp.statusCode == 302 ||
          resp.statusCode == 303 ||
          resp.statusCode == 307 ||
          resp.statusCode == 308;
      final location = resp.headers.value(HttpHeaders.locationHeader);

      if (!scriptImport && isRedirectStatus && location != null && location.trim().isNotEmpty) {
        try {
          await resp.drain<void>().timeout(remainingBudget());
        } catch (_) {}
        redirectCount++;
        if (redirectCount > effectiveMaxRedirects) {
          throw StateError('HTTP 重定向次数超过安全上限 ($effectiveMaxRedirects 次)');
        }
        final nextUri = currentUri.resolve(location.trim());

        // Syntactic SSRF check first (fast path, no DNS needed for IP literals / localhost)
        validateMiniAppHttpRedirectTarget(
          initialUri: initialUri,
          targetUri: nextUri,
          treatInitialHostAsExternalForTest: treatInitialHostAsExternalForTest,
        );

        // DNS-level SSRF check (fail-closed) for domain names to block DNS-rebinding/localtest redirects
        await _validateMiniAppHostWithDnsFailClosed(
          targetUri: nextUri,
          remainingBudget: remainingBudget,
          targetLabel: 'HTTP 重定向',
          hostResolver: hostResolver,
          validateResolved: (resolved) {
            validateMiniAppHttpRedirectTarget(
              initialUri: initialUri,
              targetUri: nextUri,
              resolvedTargetAddresses: resolved,
              treatInitialHostAsExternalForTest: treatInitialHostAsExternalForTest,
            );
          },
        );

        if (!_isSameOrigin(currentUri, nextUri)) {
          currentHeaders.removeWhere((k, _) {
            final lower = k.toLowerCase();
            return lower == 'authorization' ||
                lower == 'cookie' ||
                lower == 'proxy-authorization';
          });
        }

        if (resp.statusCode == 303 ||
            ((resp.statusCode == 301 || resp.statusCode == 302) && currentMethod == 'POST')) {
          currentMethod = 'GET';
          currentBody = null;
          currentHeaders.removeWhere((k, _) {
            final lower = k.toLowerCase();
            return lower == 'content-length' || lower == 'content-type';
          });
        }

        currentUri = nextUri;
        continue;
      }

      final bodyBuilder = BytesBuilder(copy: false);
      final iterator = StreamIterator<List<int>>(resp);
      try {
        while (await iterator.moveNext().timeout(remainingBudget())) {
          final part = iterator.current;
          if (bodyBuilder.length + part.length > _kMiniAppHttpMaxBodyBytes) {
            throw StateError('响应体积超过 16 MB 安全上限');
          }
          bodyBuilder.add(part);
        }
      } finally {
        unawaited(iterator.cancel().catchError((_) {}));
      }

      final respHeaders = <String, String>{};
      resp.headers.forEach((name, values) {
        respHeaders[name.toLowerCase()] = values.join(', ');
      });
      return MiniAppHttpResponse(
        status: resp.statusCode,
        statusText: resp.reasonPhrase,
        url: currentUri.toString(),
        headers: respHeaders,
        bodyBytes: bodyBuilder.takeBytes(),
      );
    }
  } finally {
    client.close(force: true);
  }
}

String _sandboxIdHash(String input) {
  final bytes = utf8.encode(input);
  var h1 = 0x811c9dc5;
  var h2 = 0x9e3779b9;
  for (var i = 0; i < bytes.length; i++) {
    final b = bytes[i];
    h1 ^= b;
    h1 = (h1 * 0x01000193) & 0xffffffff;
    h2 ^= b ^ ((i * 31) & 0xff);
    h2 = (h2 * 0x01000193) & 0xffffffff;
  }
  return '${h1.toRadixString(16).padLeft(8, '0')}${h2.toRadixString(16).padLeft(8, '0')}';
}

String _sanitizeSandboxAppId(String appId) {
  final trimmed = appId.trim();
  if (trimmed.isEmpty) {
    return 'app_${_sandboxIdHash(appId)}';
  }
  final cleaned = trimmed.replaceAll(RegExp(r'[^a-zA-Z0-9._-]'), '_');
  if (cleaned.isEmpty ||
      cleaned == '.' ||
      cleaned == '..' ||
      cleaned.contains('..') ||
      cleaned.startsWith('.') ||
      cleaned.endsWith('.') ||
      cleaned.length > 96) {
    return 'app_${_sandboxIdHash(appId)}';
  }
  return cleaned;
}

/// Real sandboxed filesystem rooted under `<systemTemp>/grassbag_miniapps/<safeAppId>/`
/// with strict path-traversal containment so Mini-Apps can read/write files safely.
class MiniAppFileSandbox {
  MiniAppFileSandbox(String appId) : _safeId = _sanitizeSandboxAppId(appId) {
    final normBase = _lexicalNormalizePosix(_stripTrailingSlash(_normalizeSlashes(_baseDir.path)));
    final normRoot = _lexicalNormalizePosix(_stripTrailingSlash(_normalizeSlashes(_rootDir.path)));
    if (normRoot == normBase || !_isWithinCanonicalRoot(normRoot, normBase)) {
      throw StateError('沙盒根目录越界，拒绝初始化: $_safeId');
    }
  }

  final String _safeId;

  static String get _basePath =>
      '${_stripTrailingSlash(_normalizeSlashes(Directory.systemTemp.path))}/grassbag_miniapps';

  static Directory get _baseDir => Directory(_basePath);

  Directory get _rootDir => Directory('$_basePath/$_safeId');

  String get rootPath => _rootDir.path;
  String get documentsPath => '${_rootDir.path}/Documents';
  String get tempPath => '${_rootDir.path}/tmp';

  String _resolveInsideSandbox(String rawPath) {
    if (rawPath.contains('\u0000')) {
      throw FileSystemException('路径包含非法空字节', rawPath);
    }
    final root = _stripTrailingSlash(_normalizeSlashes(_rootDir.path));
    final rootExists = _rootDir.existsSync();
    final canonicalRoot = rootExists
        ? _stripTrailingSlash(_normalizeSlashes(_rootDir.resolveSymbolicLinksSync()))
        : root;

    var p = _normalizeSlashes(rawPath).trim();
    if (p == root || p == '$root/' || p == canonicalRoot || p == '$canonicalRoot/') {
      return root;
    }
    if (p.startsWith('$root/')) {
      p = p.substring(root.length + 1);
    } else if (canonicalRoot != root && p.startsWith('$canonicalRoot/')) {
      p = p.substring(canonicalRoot.length + 1);
    } else if (p.startsWith('/')) {
      p = p.replaceFirst(RegExp(r'^/+'), '');
    }
    final safeParts = <String>[];
    for (final seg in p.split('/')) {
      if (seg.isEmpty || seg == '.') continue;
      if (seg == '..') {
        if (safeParts.isNotEmpty) safeParts.removeLast();
      } else {
        safeParts.add(seg);
      }
    }
    if (safeParts.isEmpty) return root;
    final resolved = '$root/${safeParts.join('/')}';

    // Symlink escape verification: inspect every existing path prefix (and leaf)
    // so neither an existing symlink nor a dangling symlink can escape `canonicalRoot`.
    if (rootExists) {
      var cursor = root;
      for (final seg in safeParts) {
        cursor = '$cursor/$seg';
        final entityType = FileSystemEntity.typeSync(cursor, followLinks: false);
        if (entityType == FileSystemEntityType.notFound) {
          break;
        }
        if (entityType == FileSystemEntityType.link) {
          final targetExists =
              FileSystemEntity.typeSync(cursor, followLinks: true) != FileSystemEntityType.notFound;
          if (targetExists) {
            final realTarget =
                _stripTrailingSlash(_normalizeSlashes(File(cursor).resolveSymbolicLinksSync()));
            if (!_isWithinCanonicalRoot(realTarget, canonicalRoot)) {
              throw FileSystemException('路径符号链接越界，拒绝访问沙盒外路径', rawPath);
            }
          } else {
            // Dangling symlink: resolve link target relative to canonical parent and reject escapes
            final linkTarget = _normalizeSlashes(Link(cursor).targetSync());
            final parentReal = _stripTrailingSlash(
              _normalizeSlashes(Directory(cursor).parent.resolveSymbolicLinksSync()),
            );
            final candidateTarget = _isAbsoluteFsPath(linkTarget)
                ? _lexicalNormalizePosix(linkTarget)
                : _lexicalNormalizePosix('$parentReal/$linkTarget');
            if (!_isWithinCanonicalRoot(candidateTarget, canonicalRoot)) {
              throw FileSystemException('悬空符号链接指向沙盒外路径，已拦截', rawPath);
            }
          }
        } else {
          final realCur =
              _stripTrailingSlash(_normalizeSlashes(File(cursor).resolveSymbolicLinksSync()));
          if (!_isWithinCanonicalRoot(realCur, canonicalRoot)) {
            throw FileSystemException('路径解析越界，拒绝访问沙盒外路径', rawPath);
          }
        }
      }
    }

    return resolved;
  }

  Future<void> _ensureBase() async {
    await Directory(documentsPath).create(recursive: true);
    await Directory(tempPath).create(recursive: true);
  }

  Future<bool> exists(String path) async {
    final resolved = _resolveInsideSandbox(path);
    return await File(resolved).exists() || await Directory(resolved).exists();
  }

  Future<bool> isDirectory(String path) async {
    return Directory(_resolveInsideSandbox(path)).exists();
  }

  Future<String> readAsString(String path) async {
    final file = File(_resolveInsideSandbox(path));
    if (!await file.exists()) {
      throw FileSystemException('文件不存在', path);
    }
    return file.readAsString();
  }

  Future<Uint8List> readAsBytes(String path) async {
    final file = File(_resolveInsideSandbox(path));
    if (!await file.exists()) {
      throw FileSystemException('文件不存在', path);
    }
    return file.readAsBytes();
  }

  Future<void> writeAsString(String path, String content) async {
    await _ensureBase();
    final file = File(_resolveInsideSandbox(path));
    await file.parent.create(recursive: true);
    await file.writeAsString(content);
  }

  Future<void> appendText(String path, String content) async {
    await _ensureBase();
    final file = File(_resolveInsideSandbox(path));
    await file.parent.create(recursive: true);
    await file.writeAsString(content, mode: FileMode.append);
  }

  Future<void> writeAsBytes(String path, Uint8List bytes) async {
    await _ensureBase();
    final file = File(_resolveInsideSandbox(path));
    await file.parent.create(recursive: true);
    await file.writeAsBytes(bytes);
  }

  Future<void> createDirectory(String path) async {
    await _ensureBase();
    await Directory(_resolveInsideSandbox(path)).create(recursive: true);
  }

  Future<List<String>> listContents(String path) async {
    await _ensureBase();
    final dir = Directory(_resolveInsideSandbox(path));
    if (!await dir.exists()) return const [];
    final names = <String>[];
    await for (final entity in dir.list(followLinks: false)) {
      final seg = entity.path.replaceAll('\\', '/').split('/').last;
      if (seg.isNotEmpty) names.add(seg);
    }
    names.sort();
    return names;
  }

  String _canonicalizeSandboxPathSync(String resolvedPath) {
    final normalized = _stripTrailingSlash(_normalizeSlashes(resolvedPath));
    try {
      final type = FileSystemEntity.typeSync(normalized, followLinks: true);
      if (type != FileSystemEntityType.notFound) {
        return _stripTrailingSlash(
          _normalizeSlashes(File(normalized).resolveSymbolicLinksSync()),
        );
      }
      final parts = normalized.split('/');
      final tail = <String>[];
      while (parts.length > 1) {
        tail.insert(0, parts.removeLast());
        var prefix = parts.join('/');
        if (prefix.isEmpty) prefix = '/';
        if (FileSystemEntity.typeSync(prefix, followLinks: true) !=
            FileSystemEntityType.notFound) {
          final realPrefix = _stripTrailingSlash(
            _normalizeSlashes(Directory(prefix).resolveSymbolicLinksSync()),
          );
          return '$realPrefix/${tail.join('/')}';
        }
      }
    } catch (_) {}
    return normalized;
  }

  bool _isSameFilePathSync(String resolvedA, String resolvedB) {
    final canonA = _canonicalizeSandboxPathSync(resolvedA);
    final canonB = _canonicalizeSandboxPathSync(resolvedB);
    if (canonA == canonB) return true;
    if (canonA.toLowerCase() == canonB.toLowerCase()) {
      if (Platform.isWindows) return true;
      if (FileSystemEntity.typeSync(canonA, followLinks: true) !=
              FileSystemEntityType.notFound &&
          FileSystemEntity.typeSync(canonB, followLinks: true) !=
              FileSystemEntityType.notFound) {
        final parentA = File(canonA).parent;
        final parentB = File(canonB).parent;
        final normParentA = _stripTrailingSlash(_normalizeSlashes(parentA.path));
        final normParentB = _stripTrailingSlash(_normalizeSlashes(parentB.path));
        if (normParentA.toLowerCase() == normParentB.toLowerCase()) {
          final baseLower = canonA.split('/').last.toLowerCase();
          try {
            final matches = parentA
                .listSync(followLinks: false)
                .where(
                  (e) =>
                      _normalizeSlashes(e.path).split('/').last.toLowerCase() ==
                      baseLower,
                )
                .length;
            if (matches == 1) return true;
          } catch (_) {
            if (Platform.isMacOS) return true;
          }
        }
      }
    }
    return false;
  }

  bool _isProtectedSandboxRootSync(String resolved) {
    final normResolved = _stripTrailingSlash(_normalizeSlashes(resolved));
    final protectedPaths = <String>[
      _stripTrailingSlash(_normalizeSlashes(_rootDir.path)),
      _stripTrailingSlash(_normalizeSlashes(documentsPath)),
      _stripTrailingSlash(_normalizeSlashes(tempPath)),
    ];
    for (final protectedPath in protectedPaths) {
      if (normResolved == protectedPath) return true;
      if (Platform.isWindows &&
          normResolved.toLowerCase() == protectedPath.toLowerCase()) {
        return true;
      }
      if (_isSameFilePathSync(normResolved, protectedPath)) {
        return true;
      }
    }
    return false;
  }

  Future<void> remove(String path) async {
    final resolved = _resolveInsideSandbox(path);
    if (_isProtectedSandboxRootSync(resolved)) return;
    final f = File(resolved);
    if (await f.exists()) {
      await f.delete();
      return;
    }
    final d = Directory(resolved);
    if (await d.exists()) {
      await d.delete(recursive: true);
    }
  }

  /// Asynchronously deletes the entire `<appId>` sandbox root directory after strict
  /// lexical and canonical containment verification. Safe no-op when the directory does
  /// not exist (never recreates `Documents/` or `tmp/`).
  Future<void> purgeSandbox() async {
    final rootDir = _rootDir;
    final baseDir = _baseDir;
    final normBaseLex =
        _lexicalNormalizePosix(_stripTrailingSlash(_normalizeSlashes(baseDir.path)));
    final normRootLex =
        _lexicalNormalizePosix(_stripTrailingSlash(_normalizeSlashes(rootDir.path)));
    if (normRootLex == normBaseLex || !_isWithinCanonicalRoot(normRootLex, normBaseLex)) {
      throw FileSystemException('沙盒根目录越界，拒绝执行卸载清理', rootDir.path);
    }

    // Fast-path existence check via lstat (followLinks: false) before dispatching
    // async dart:io work. When no sandbox exists on disk (the common case for
    // mini-apps that never touched FileManager, as well as widget tests running
    // inside FakeAsync), returning immediately avoids awaiting real OS I/O inside
    // GbMiniAppRegistry's serialized _write queue.
    final entityType = FileSystemEntity.typeSync(rootDir.path, followLinks: false);
    if (entityType == FileSystemEntityType.notFound) return;

    if (!await baseDir.exists()) return;
    final canonicalBase =
        _stripTrailingSlash(_normalizeSlashes(await baseDir.resolveSymbolicLinks()));

    if (entityType == FileSystemEntityType.link) {
      final canonicalParent =
          _stripTrailingSlash(_normalizeSlashes(await rootDir.parent.resolveSymbolicLinks()));
      if (canonicalParent != canonicalBase) {
        throw FileSystemException('沙盒符号链接父目录越界，拒绝执行卸载清理', rootDir.path);
      }
      try {
        await Link(rootDir.path).delete();
      } on FileSystemException {
        if (await FileSystemEntity.type(rootDir.path, followLinks: false) !=
            FileSystemEntityType.notFound) {
          rethrow;
        }
      }
      return;
    }

    final canonicalRoot =
        _stripTrailingSlash(_normalizeSlashes(await rootDir.resolveSymbolicLinks()));
    if (canonicalRoot == canonicalBase || !_isWithinCanonicalRoot(canonicalRoot, canonicalBase)) {
      throw FileSystemException('沙盒真实路径越界，拒绝执行卸载清理', rootDir.path);
    }

    try {
      if (entityType == FileSystemEntityType.directory) {
        await rootDir.delete(recursive: true);
      } else if (entityType == FileSystemEntityType.file) {
        await File(rootDir.path).delete();
      }
    } on FileSystemException {
      if (await FileSystemEntity.type(rootDir.path, followLinks: false) !=
          FileSystemEntityType.notFound) {
        rethrow;
      }
    }
  }

  Future<void> copyFile(String src, String dst) async {
    final bytes = await readAsBytes(src);
    await writeAsBytes(dst, bytes);
  }

  Future<void> moveFile(String src, String dst) async {
    final resolvedSrc = _resolveInsideSandbox(src);
    final resolvedDst = _resolveInsideSandbox(dst);
    if (_isSameFilePathSync(resolvedSrc, resolvedDst)) {
      if (!await File(resolvedSrc).exists()) {
        throw FileSystemException('文件不存在', src);
      }
      return;
    }
    await copyFile(src, dst);
    await remove(src);
  }

  void _ensureBaseSync() {
    Directory(documentsPath).createSync(recursive: true);
    Directory(tempPath).createSync(recursive: true);
  }

  bool existsSync(String path) {
    final resolved = _resolveInsideSandbox(path);
    return File(resolved).existsSync() || Directory(resolved).existsSync();
  }

  bool isDirectorySync(String path) => Directory(_resolveInsideSandbox(path)).existsSync();

  String readAsStringSync(String path) {
    final file = File(_resolveInsideSandbox(path));
    if (!file.existsSync()) {
      throw FileSystemException('文件不存在', path);
    }
    return file.readAsStringSync();
  }

  Uint8List readAsBytesSync(String path) {
    final file = File(_resolveInsideSandbox(path));
    if (!file.existsSync()) {
      throw FileSystemException('文件不存在', path);
    }
    return file.readAsBytesSync();
  }

  void writeAsStringSync(String path, String content) {
    _ensureBaseSync();
    final file = File(_resolveInsideSandbox(path));
    file.parent.createSync(recursive: true);
    file.writeAsStringSync(content);
  }

  void appendTextSync(String path, String content) {
    _ensureBaseSync();
    final file = File(_resolveInsideSandbox(path));
    file.parent.createSync(recursive: true);
    file.writeAsStringSync(content, mode: FileMode.append);
  }

  void writeAsBytesSync(String path, Uint8List bytes) {
    _ensureBaseSync();
    final file = File(_resolveInsideSandbox(path));
    file.parent.createSync(recursive: true);
    file.writeAsBytesSync(bytes);
  }

  void createDirectorySync(String path) {
    _ensureBaseSync();
    Directory(_resolveInsideSandbox(path)).createSync(recursive: true);
  }

  List<String> listContentsSync(String path) {
    _ensureBaseSync();
    final dir = Directory(_resolveInsideSandbox(path));
    if (!dir.existsSync()) return const [];
    final names = <String>[];
    for (final entity in dir.listSync(followLinks: false)) {
      final seg = entity.path.replaceAll('\\', '/').split('/').last;
      if (seg.isNotEmpty) names.add(seg);
    }
    names.sort();
    return names;
  }

  void removeSync(String path) {
    final resolved = _resolveInsideSandbox(path);
    if (_isProtectedSandboxRootSync(resolved)) return;
    final f = File(resolved);
    if (f.existsSync()) {
      f.deleteSync();
      return;
    }
    final d = Directory(resolved);
    if (d.existsSync()) {
      d.deleteSync(recursive: true);
    }
  }

  void copyFileSync(String src, String dst) {
    writeAsBytesSync(dst, readAsBytesSync(src));
  }

  void moveFileSync(String src, String dst) {
    final resolvedSrc = _resolveInsideSandbox(src);
    final resolvedDst = _resolveInsideSandbox(dst);
    if (_isSameFilePathSync(resolvedSrc, resolvedDst)) {
      if (!File(resolvedSrc).existsSync()) {
        throw FileSystemException('文件不存在', src);
      }
      return;
    }
    copyFileSync(src, dst);
    removeSync(src);
  }

  Map<String, Object?> statSync(String path) {
    final resolved = _resolveInsideSandbox(path);
    final st = FileStat.statSync(resolved);
    if (st.type == FileSystemEntityType.notFound) {
      return <String, Object?>{
        'exists': false,
        'isDirectory': false,
        'isFile': false,
        'size': 0,
      };
    }
    return <String, Object?>{
      'exists': true,
      'isDirectory': st.type == FileSystemEntityType.directory,
      'isFile': st.type == FileSystemEntityType.file,
      'size': st.size,
      'modifiedAt': st.modified.millisecondsSinceEpoch,
      'path': resolved,
    };
  }

  /// Extracts bundled package files (source + binary data-URL assets) into `Script.directory`
  /// so real exported `.scripting` scripts accessing `Path.join(Script.directory, ...)` work seamlessly!
  Future<void> syncPackageFiles(Map<String, String> packageFiles) async {
    if (packageFiles.isEmpty) return;
    _ensureBaseSync();
    for (final entry in packageFiles.entries) {
      final rel = entry.key.trim();
      if (rel.isEmpty) continue;
      final val = entry.value;
      final target = '$rootPath/$rel';
      if (val.startsWith('data:') && val.contains(';base64,')) {
        try {
          final b64 = val.substring(val.indexOf(';base64,') + 8);
          writeAsBytesSync(target, base64Decode(b64));
          continue;
        } catch (_) {
          // Fall through to text write
        }
      }
      writeAsStringSync(target, val);
    }
  }

  Future<Map<String, Object?>> stat(String path) async {
    final resolved = _resolveInsideSandbox(path);
    final st = await FileStat.stat(resolved);
    if (st.type == FileSystemEntityType.notFound) {
      return <String, Object?>{
        'exists': false,
        'isDirectory': false,
        'isFile': false,
        'size': 0,
      };
    }
    return <String, Object?>{
      'exists': true,
      'isDirectory': st.type == FileSystemEntityType.directory,
      'isFile': st.type == FileSystemEntityType.file,
      'size': st.size,
      'modifiedAt': st.modified.millisecondsSinceEpoch,
      'path': resolved,
    };
  }
}

/// Safely reads bytes from a local file strictly inside [sandboxRoot] (up to 10MB).
/// Resolves symbolic links for both target and parent directory to prevent sandbox escape.
Uint8List? miniAppReadLocalFileBytesSync(
  String path, {
  required String sandboxRoot,
}) {
  final canonicalPath = _resolveExistingFileInsideSandboxSync(path, sandboxRoot);
  if (canonicalPath == null) return null;
  try {
    final f = File(canonicalPath);
    final len = f.lengthSync();
    if (len <= 0 || len > 10 * 1024 * 1024) return null;
    return f.readAsBytesSync();
  } catch (_) {
    return null;
  }
}

/// Asynchronous WebSocket connector signature (defaults to [WebSocket.connect],
/// injectable in tests for deterministic slow-handshake / late-completion testing).
typedef MiniAppWebSocketConnector = Future<WebSocket> Function(
  String url, {
  Iterable<String>? protocols,
  HttpClient? customClient,
});

/// Real cross-platform `dart:io` WebSocket handle for Android, iOS, macOS, Windows, and Linux.
class MiniAppWebSocketHandle {
  MiniAppWebSocketHandle.connect(
    String url, {
    List<String>? protocols,
    this.onOpen,
    this.onMessage,
    this.onError,
    this.onClose,
    MiniAppHostResolver? hostResolver,
    Duration connectTimeout = const Duration(seconds: 15),
    HttpClient Function()? httpClientFactory,
    MiniAppWebSocketConnector? webSocketConnector,
  }) {
    unawaited(
      _open(
        url,
        protocols,
        hostResolver: hostResolver,
        connectTimeout: connectTimeout,
        httpClientFactory: httpClientFactory,
        webSocketConnector: webSocketConnector,
      ),
    );
  }

  final void Function()? onOpen;
  final void Function(Object data)? onMessage;
  final void Function(String error)? onError;
  final void Function(int code, String reason)? onClose;

  HttpClient? _connectingClient;
  WebSocket? _socket;
  StreamSubscription<dynamic>? _sub;
  final List<Object> _pendingSends = <Object>[];
  int _readyState = 0; // 0=CONNECTING, 1=OPEN, 2=CLOSING, 3=CLOSED
  bool _closeRequested = false;
  bool _closeNotified = false;
  int _pendingCloseCode = 1000;
  String _pendingCloseReason = '';

  int get readyState => _readyState;

  void _abortConnectingClient() {
    final client = _connectingClient;
    _connectingClient = null;
    if (client != null) {
      try {
        client.close(force: true);
      } catch (_) {}
    }
  }

  void _notifyClosed(int code, String reason) {
    if (_closeNotified) return;
    _closeNotified = true;
    _readyState = 3;
    onClose?.call(code, reason);
  }

  Future<void> _open(
    String url,
    List<String>? protocols, {
    MiniAppHostResolver? hostResolver,
    required Duration connectTimeout,
    HttpClient Function()? httpClientFactory,
    MiniAppWebSocketConnector? webSocketConnector,
  }) async {
    final uri = Uri.tryParse(url.trim());
    if (uri == null ||
        (uri.scheme != 'ws' && uri.scheme != 'wss') ||
        uri.host.trim().isEmpty) {
      onError?.call('仅支持 ws:// 或 wss:// WebSocket 地址: $url');
      _notifyClosed(1006, 'invalid_url');
      return;
    }
    final effectiveTimeout =
        connectTimeout.isNegative ? Duration.zero : connectTimeout;
    final stopwatch = Stopwatch()..start();
    Duration remainingBudget() {
      final left = effectiveTimeout - stopwatch.elapsed;
      if (left <= Duration.zero) {
        throw TimeoutException(
          'WebSocket 连接超时 (${effectiveTimeout.inMilliseconds}ms)',
          effectiveTimeout,
        );
      }
      return left;
    }

    try {
      // Syntactic SSRF check (blocks link-local / cloud metadata addresses)
      validateMiniAppInitialTarget(
        targetUri: uri,
        blockLoopback: false,
        targetLabel: 'WebSocket 连接',
      );
      // DNS-level SSRF check (fail-closed)
      await _validateMiniAppHostWithDnsFailClosed(
        targetUri: uri,
        remainingBudget: remainingBudget,
        targetLabel: 'WebSocket 连接',
        hostResolver: hostResolver,
        validateResolved: (resolved) {
          validateMiniAppInitialTarget(
            targetUri: uri,
            blockLoopback: false,
            resolvedTargetAddresses: resolved,
            targetLabel: 'WebSocket 连接',
          );
        },
      );
      if (_closeRequested) {
        _notifyClosed(_pendingCloseCode, _pendingCloseReason);
        return;
      }

      final budget = remainingBudget();
      final client = httpClientFactory != null
          ? httpClientFactory()
          : (HttpClient()..findProxy = resolveMiniAppProxyForUri);
      client.connectionTimeout = budget;
      _connectingClient = client;

      var handshakeAbandoned = false;
      var closedEarlyWs = false;
      void closeEarlyWsSafely(WebSocket socket) {
        if (closedEarlyWs) return;
        closedEarlyWs = true;
        unawaited(
          socket
              .close(_pendingCloseCode, _pendingCloseReason)
              .timeout(const Duration(seconds: 2))
              .catchError((_) {}),
        );
      }

      final connector = webSocketConnector ?? WebSocket.connect;
      final connectFuture = connector(
        uri.toString(),
        protocols: protocols,
        customClient: client,
      );

      // Late-completion guard: if connectFuture completes after a timeout or
      // early close(), immediately close the returned WebSocket and release
      // the HttpClient so sockets and memory never leak.
      unawaited(
        connectFuture.then<void>(
          (WebSocket lateWs) {
            if (handshakeAbandoned || _closeRequested) {
              _abortConnectingClient();
              try {
                client.close(force: true);
              } catch (_) {}
              closeEarlyWsSafely(lateWs);
            }
          },
          onError: (Object _, StackTrace __) {
            // Active errors are handled by the awaiting try/catch below;
            // late errors after timeout/close() are intentionally absorbed.
          },
        ),
      );

      final WebSocket ws;
      try {
        ws = await connectFuture.timeout(budget);
      } catch (_) {
        handshakeAbandoned = true;
        _abortConnectingClient();
        rethrow;
      }

      if (_closeRequested) {
        handshakeAbandoned = true;
        _abortConnectingClient();
        closeEarlyWsSafely(ws);
        _notifyClosed(_pendingCloseCode, _pendingCloseReason);
        return;
      }

      _connectingClient = null;
      try {
        client.close();
      } catch (_) {}

      _socket = ws;
      _readyState = 1;
      onOpen?.call();
      if (_pendingSends.isNotEmpty) {
        for (final item in List<Object>.of(_pendingSends)) {
          _sendDirect(ws, item);
        }
        _pendingSends.clear();
      }
      _sub = ws.listen(
        (dynamic data) {
          if (data is List<int>) {
            onMessage?.call(Uint8List.fromList(data));
          } else {
            onMessage?.call(data?.toString() ?? '');
          }
        },
        onError: (Object err) {
          onError?.call(err.toString());
        },
        onDone: () {
          _notifyClosed(ws.closeCode ?? 1000, ws.closeReason ?? '');
        },
      );
    } catch (e) {
      _abortConnectingClient();
      if (!_closeRequested) {
        onError?.call(e.toString());
        _notifyClosed(1006, e.toString());
      } else {
        _notifyClosed(_pendingCloseCode, _pendingCloseReason);
      }
    }
  }

  void _sendDirect(WebSocket ws, Object data) {
    try {
      if (data is Uint8List) {
        ws.add(data);
      } else {
        ws.add(data.toString());
      }
    } catch (e) {
      onError?.call(e.toString());
    }
  }

  void send(Object data) {
    if (_readyState >= 2) return;
    final ws = _socket;
    if (ws == null) {
      if (_pendingSends.length < 64) _pendingSends.add(data);
      return;
    }
    _sendDirect(ws, data);
  }

  void close([int code = 1000, String reason = '']) {
    if (_readyState >= 2) return;
    _closeRequested = true;
    _pendingCloseCode = code;
    _pendingCloseReason = reason;
    _readyState = 2;
    _abortConnectingClient();
    final ws = _socket;
    if (ws != null) {
      unawaited(
        ws
            .close(code, reason)
            .timeout(const Duration(seconds: 2))
            .catchError((_) {})
            .whenComplete(() {
          unawaited(_sub?.cancel());
          _notifyClosed(code, reason);
        }),
      );
    } else {
      unawaited(_sub?.cancel());
      _notifyClosed(code, reason);
    }
  }
}

final RegExp _kMiniAppSshHostAllowlist = RegExp(r'^[A-Za-z0-9._:\[\]-]+$');
final RegExp _kMiniAppSshUserAllowlist = RegExp(r'^[A-Za-z0-9._-]+$');

/// Pure, testable validation & argument builder for `ssh` subprocess execution.
/// Rejects option/argument injection (leading `-`, whitespace, control chars,
/// invalid port, or `identityFile` outside [sandboxRoot]), pins
/// `PermitLocalCommand=no` and `ProxyCommand=none`, and terminates options with `--`.
List<String> buildValidatedMiniAppSshArgs({
  required String host,
  int port = 22,
  required String username,
  required String command,
  String? identityFile,
  String? sandboxRoot,
}) {
  final cleanHost = host.trim();
  if (cleanHost.isEmpty ||
      cleanHost.startsWith('-') ||
      !_kMiniAppSshHostAllowlist.hasMatch(cleanHost)) {
    throw ArgumentError.value(host, 'host', 'SSH host 包含非法字符或前导连字符，已拦截');
  }
  final cleanUser = username.trim();
  if (cleanUser.isEmpty ||
      cleanUser.startsWith('-') ||
      !_kMiniAppSshUserAllowlist.hasMatch(cleanUser)) {
    throw ArgumentError.value(username, 'username', 'SSH username 包含非法字符或前导连字符，已拦截');
  }
  if (port < 1 || port > 65535) {
    throw ArgumentError.value(port, 'port', 'SSH port 必须在 1..65535 范围内');
  }
  if (command.contains('\u0000')) {
    throw ArgumentError.value(command, 'command', 'SSH command 包含非法空字节');
  }

  String? safeIdentity;
  if (identityFile != null && identityFile.trim().isNotEmpty) {
    final cleanId = identityFile.trim();
    if (cleanId.startsWith('-') ||
        cleanId.contains('\u0000') ||
        RegExp(r'[\r\n]').hasMatch(cleanId)) {
      throw ArgumentError.value(identityFile, 'identityFile', 'SSH identityFile 路径非法');
    }
    final cleanRoot = sandboxRoot?.trim() ?? '';
    if (cleanRoot.isEmpty) {
      throw ArgumentError.value(
        sandboxRoot,
        'sandboxRoot',
        '使用 SSH identityFile 时必须提供有效的 sandboxRoot 沙盒目录',
      );
    }
    final resolvedId = _resolveExistingFileInsideSandboxSync(cleanId, cleanRoot);
    if (resolvedId == null || resolvedId.startsWith('-')) {
      throw ArgumentError.value(
        identityFile,
        'identityFile',
        'SSH identityFile 必须严格位于小程序沙盒目录内且不可通过符号链接越界',
      );
    }
    safeIdentity = resolvedId;
  }

  return <String>[
    '-o',
    'BatchMode=yes',
    '-o',
    'ConnectTimeout=8',
    '-o',
    'StrictHostKeyChecking=accept-new',
    '-o',
    'PermitLocalCommand=no',
    '-o',
    'ProxyCommand=none',
    '-p',
    port.toString(),
    if (safeIdentity != null) ...['-i', safeIdentity],
    '--',
    '$cleanUser@$cleanHost',
    command,
  ];
}

/// Hard byte cap per stream (stdout / stderr) for SSH and bounded subprocess execution
/// to prevent remote output floods from causing client OOM.
const int kMiniAppSshMaxOutputBytes = 1024 * 1024; // 1 MiB per stream

/// Runs a subprocess with strict timeout termination (`SIGKILL`) and bounded
/// stdout/stderr collection to prevent orphan processes and unbounded memory growth.
Future<({bool ok, int exitCode, String stdout, String stderr, bool timedOut, bool truncated})>
miniAppRunBoundedProcess(
  String executable,
  List<String> arguments, {
  Duration timeout = const Duration(seconds: 20),
  int maxOutputBytes = kMiniAppSshMaxOutputBytes,
}) async {
  final effectiveMaxBytes = maxOutputBytes < 1 ? 1 : maxOutputBytes;
  final effectiveTimeout = timeout.isNegative ? Duration.zero : timeout;

  Process? process;
  StreamSubscription<List<int>>? stdoutSub;
  StreamSubscription<List<int>>? stderrSub;
  Timer? timer;

  try {
    process = await Process.start(executable, arguments);
    // Non-interactive execution: close stdin immediately so child never blocks on input.
    unawaited(process.stdin.close().catchError((_) {}));

    final stdoutBuilder = BytesBuilder(copy: false);
    final stderrBuilder = BytesBuilder(copy: false);
    final stdoutDone = Completer<void>();
    final stderrDone = Completer<void>();
    var timedOut = false;
    var stdoutTruncated = false;
    var stderrTruncated = false;
    var killed = false;

    void killProcess() {
      if (killed) return;
      killed = true;
      try {
        process?.kill(ProcessSignal.sigkill);
      } catch (_) {}
    }

    void completeSafely(Completer<void> c) {
      if (!c.isCompleted) c.complete();
    }

    stdoutSub = process.stdout.listen(
      (chunk) {
        if (stdoutTruncated) return;
        final remaining = effectiveMaxBytes - stdoutBuilder.length;
        if (remaining <= 0) {
          stdoutTruncated = true;
          killProcess();
          completeSafely(stdoutDone);
          unawaited(stdoutSub?.cancel());
          return;
        }
        if (chunk.length > remaining) {
          stdoutBuilder.add(chunk.sublist(0, remaining));
          stdoutTruncated = true;
          killProcess();
          completeSafely(stdoutDone);
          unawaited(stdoutSub?.cancel());
        } else {
          stdoutBuilder.add(chunk);
        }
      },
      onError: (_) => completeSafely(stdoutDone),
      onDone: () => completeSafely(stdoutDone),
      cancelOnError: true,
    );

    stderrSub = process.stderr.listen(
      (chunk) {
        if (stderrTruncated) return;
        final remaining = effectiveMaxBytes - stderrBuilder.length;
        if (remaining <= 0) {
          stderrTruncated = true;
          killProcess();
          completeSafely(stderrDone);
          unawaited(stderrSub?.cancel());
          return;
        }
        if (chunk.length > remaining) {
          stderrBuilder.add(chunk.sublist(0, remaining));
          stderrTruncated = true;
          killProcess();
          completeSafely(stderrDone);
          unawaited(stderrSub?.cancel());
        } else {
          stderrBuilder.add(chunk);
        }
      },
      onError: (_) => completeSafely(stderrDone),
      onDone: () => completeSafely(stderrDone),
      cancelOnError: true,
    );

    timer = Timer(effectiveTimeout, () {
      timedOut = true;
      killProcess();
      completeSafely(stdoutDone);
      completeSafely(stderrDone);
    });

    final exitCode = await process.exitCode.timeout(
      effectiveTimeout + const Duration(seconds: 2),
      onTimeout: () {
        timedOut = true;
        killProcess();
        return -1;
      },
    );

    if (!timedOut && !stdoutTruncated && !stderrTruncated) {
      await Future.wait<void>([stdoutDone.future, stderrDone.future]).timeout(
        const Duration(seconds: 2),
        onTimeout: () => const <void>[],
      );
    }

    final truncated = stdoutTruncated || stderrTruncated;
    final outText = utf8.decode(stdoutBuilder.takeBytes(), allowMalformed: true);
    var errText = utf8.decode(stderrBuilder.takeBytes(), allowMalformed: true);

    if (timedOut) {
      const notice = '命令执行超时（已强杀子进程）';
      errText = errText.isEmpty ? notice : '$errText\n$notice';
      return (
        ok: false,
        exitCode: -1,
        stdout: outText,
        stderr: errText,
        timedOut: true,
        truncated: truncated,
      );
    }
    if (truncated) {
      final notice = '命令输出超过安全上限（$effectiveMaxBytes bytes），已截断并终止子进程';
      errText = errText.isEmpty ? notice : '$errText\n$notice';
      return (
        ok: false,
        exitCode: exitCode == 0 ? -1 : exitCode,
        stdout: outText,
        stderr: errText,
        timedOut: false,
        truncated: true,
      );
    }
    return (
      ok: exitCode == 0,
      exitCode: exitCode,
      stdout: outText,
      stderr: errText,
      timedOut: false,
      truncated: false,
    );
  } catch (e) {
    try {
      process?.kill(ProcessSignal.sigkill);
    } catch (_) {}
    return (
      ok: false,
      exitCode: -1,
      stdout: '',
      stderr: e.toString(),
      timedOut: false,
      truncated: false,
    );
  } finally {
    timer?.cancel();
    unawaited(stdoutSub?.cancel());
    unawaited(stderrSub?.cancel());
  }
}

/// Runs a non-interactive key-authenticated SSH command on desktop platforms (macOS/Linux/Windows).
Future<({bool ok, int exitCode, String stdout, String stderr})> miniAppRunSshCommand({
  required String host,
  int port = 22,
  required String username,
  required String command,
  String? identityFile,
  String? sandboxRoot,
  Duration timeout = const Duration(seconds: 20),
}) async {
  final List<String> args;
  try {
    args = buildValidatedMiniAppSshArgs(
      host: host,
      port: port,
      username: username,
      command: command,
      identityFile: identityFile,
      sandboxRoot: sandboxRoot,
    );
  } on ArgumentError catch (e) {
    return (ok: false, exitCode: -1, stdout: '', stderr: e.toString());
  }
  if (!(Platform.isMacOS || Platform.isLinux || Platform.isWindows)) {
    return (
      ok: false,
      exitCode: -1,
      stdout: '',
      stderr: '移动端沙盒不支持本地 ssh 子进程，请改用 GrassBag.host 宿主机或主控端通道执行远程命令',
    );
  }
  final res = await miniAppRunBoundedProcess(
    'ssh',
    args,
    timeout: timeout,
    maxOutputBytes: kMiniAppSshMaxOutputBytes,
  );
  return (
    ok: res.ok,
    exitCode: res.exitCode,
    stdout: res.stdout,
    stderr: res.stderr,
  );
}

/// Installs or updates a GrassBag built-in Skill (`SKILL.md`) into local `$DSH_HOME/skills/<skillName>/SKILL.md`
/// (or `$HOME/.dsh/skills/<skillName>/SKILL.md`) on desktop platforms so every DSH preset discovers it automatically.
Future<({bool ok, String path, String? error})> miniAppInstallLocalDshSkill({
  required String skillName,
  required String markdown,
}) async {
  if (!(Platform.isMacOS || Platform.isLinux || Platform.isWindows)) {
    return (
      ok: false,
      path: '',
      error: '移动端由内置 Skill 引擎直接注入，无需写入桌面服务核心本地技能目录',
    );
  }
  try {
    final env = Platform.environment;
    final dshHome = (env['DSH_HOME'] ?? '').trim();
    final home = (env['HOME'] ?? env['USERPROFILE'] ?? '').trim();
    final baseDir = dshHome.isNotEmpty ? dshHome : (home.isNotEmpty ? '$home/.dsh' : '');
    if (baseDir.isEmpty) {
      return (ok: false, path: '', error: '无法定位本机服务核心目录（HOME / 服务核心数据目录环境变量未设置）');
    }
    final cleanName = skillName.replaceAll(RegExp(r'[^a-zA-Z0-9_-]'), '');
    if (cleanName.isEmpty) {
      return (ok: false, path: '', error: 'Skill 名称无效');
    }
    final targetDir = Directory('$baseDir/skills/$cleanName');
    await targetDir.create(recursive: true);
    final targetFile = File('${targetDir.path}/SKILL.md');
    await targetFile.writeAsString(markdown);
    return (ok: true, path: targetFile.path, error: null);
  } catch (e) {
    return (ok: false, path: '', error: e.toString());
  }
}
