/// Shared SSL error host extraction, same-origin host/port checks,
/// same-origin WebView cookie capture guard, and injectable session cookie
/// policy for embedded WebView pages.
library;

import '../../kernel/agent_kernel_port.dart';
import '../../state/app_state.dart' show kDefaultAgentKernel;

/// Extracts the normalized lowercase host from a `webview_flutter`
/// `PlatformSslAuthError` / `SslAuthError` object.
///
/// Unwraps `.platform` first since `url` / `host` typically live on the
/// platform-specific subclass (Android `AndroidSslAuthError`, iOS/macOS
/// `WebKitSslAuthError`).
String? extractSslErrorHost(Object request) {
  final candidates = <dynamic>[];
  final dynamic dyn = request;
  try {
    final platform = dyn.platform;
    if (platform != null) candidates.add(platform);
  } catch (_) {}
  candidates.add(dyn);

  for (final candidate in candidates) {
    try {
      final rawUrl = candidate.url;
      if (rawUrl is String) {
        final host = _extractHostFromUrlString(rawUrl);
        if (host != null) return host;
      }
    } catch (_) {}
    try {
      final rawHost = candidate.host;
      if (rawHost is String) {
        final host = _normalizeRawHost(rawHost);
        if (host != null) return host;
      }
    } catch (_) {}
  }
  return null;
}

String? _extractHostFromUrlString(String rawUrl) {
  final trimmed = rawUrl.trim();
  if (trimmed.isEmpty) return null;
  final uri = Uri.tryParse(trimmed);
  if (uri == null || uri.host.isEmpty) return null;
  return uri.host.toLowerCase();
}

String? _normalizeRawHost(String rawHost) {
  final trimmed = rawHost.trim();
  if (trimmed.isEmpty) return null;
  if (trimmed.contains('://')) {
    return _extractHostFromUrlString(trimmed);
  }
  if (trimmed.startsWith('[')) {
    final parsed = Uri.tryParse('https://$trimmed');
    if (parsed != null && parsed.host.isNotEmpty) {
      return parsed.host.toLowerCase();
    }
    return null;
  }
  final firstColon = trimmed.indexOf(':');
  if (firstColon > 0 && firstColon == trimmed.lastIndexOf(':')) {
    final parsed = Uri.tryParse('https://$trimmed');
    if (parsed != null && parsed.host.isNotEmpty) {
      return parsed.host.toLowerCase();
    }
  }
  if (trimmed.contains('/') || trimmed.contains(' ') || trimmed.contains('@')) {
    return null;
  }
  return trimmed.toLowerCase();
}

/// Returns `true` iff [urlA] and [urlB] are valid `http`/`https` URLs pointing
/// to the exact same host (case-insensitive) and effective port (defaulting to
/// 443 for `https` and 80 for `http`).
bool isSameHostPort(String? urlA, String? urlB) {
  if (urlA == null || urlB == null) return false;
  final trimmedA = urlA.trim();
  final trimmedB = urlB.trim();
  if (trimmedA.isEmpty || trimmedB.isEmpty) return false;

  final a = Uri.tryParse(trimmedA);
  final b = Uri.tryParse(trimmedB);
  if (a == null || b == null || a.host.isEmpty || b.host.isEmpty) return false;
  if ((a.scheme != 'http' && a.scheme != 'https') ||
      (b.scheme != 'http' && b.scheme != 'https')) {
    return false;
  }
  final portA = a.hasPort ? a.port : (a.scheme == 'https' ? 443 : 80);
  final portB = b.hasPort ? b.port : (b.scheme == 'https' ? 443 : 80);
  return a.host.toLowerCase() == b.host.toLowerCase() && portA == portB;
}

/// Pure guard deciding whether WebView cookies (native cookie store or
/// `document.cookie`) may be captured for [targetBaseAddress] while the
/// WebView is currently displaying [currentUrl].
///
/// Strictly rejects empty URLs, non-HTTP(S) URLs, cross-host URLs, cross-port
/// URLs, and third-party SSO/IdP URLs.
bool canCaptureWebViewCookies({
  required String? currentUrl,
  required String targetBaseAddress,
}) =>
    isSameHostPort(currentUrl, targetBaseAddress);

/// Merges two HTTP `Cookie` header strings, deduplicating by cookie name
/// (later entries win).
String mergeCookieHeaders(String? a, String? b) {
  final map = <String, String>{};
  for (final raw in [a, b]) {
    if (raw == null || raw.trim().isEmpty) continue;
    for (final part in raw.split(';')) {
      final idx = part.indexOf('=');
      if (idx > 0) {
        final name = part.substring(0, idx).trim();
        if (name.isEmpty) continue;
        map[name] = part.substring(idx + 1).trim();
      }
    }
  }
  return map.entries.map((e) => '${e.key}=${e.value}').join('; ');
}

/// Normalizes a raw result from `runJavaScriptReturningResult('document.cookie')`.
String sanitizeJsDocumentCookie(Object? rawJsResult) {
  if (rawJsResult == null) return '';
  var docCookie = rawJsResult.toString().trim();
  if (docCookie.length >= 2 &&
      docCookie.startsWith('"') &&
      docCookie.endsWith('"')) {
    docCookie = docCookie.substring(1, docCookie.length - 1).trim();
  }
  if (docCookie.isEmpty || docCookie == 'null' || !docCookie.contains('=')) {
    return '';
  }
  return docCookie;
}

/// Collects cookies for [targetBaseAddress] ONLY when the WebView is currently
/// on the exact same host and port as [targetBaseAddress].
///
/// Enforces [canCaptureWebViewCookies] at the very entry point and again around
/// the `document.cookie` JS fallback so cookies from third-party SSO/IdP
/// domains are never collected or forwarded.
Future<String> collectSameOriginWebViewCookies({
  required String currentUrl,
  required String targetBaseAddress,
  required Future<String?> Function(String url) readNativeCookies,
  Future<Object?> Function()? readDocumentCookie,
  String Function()? getCurrentUrl,
  bool Function()? shouldAbort,
}) async {
  // Unified entry hard guard: never read native cookies or `document.cookie`
  // when the WebView is not on the target host & port.
  if (!canCaptureWebViewCookies(
    currentUrl: currentUrl,
    targetBaseAddress: targetBaseAddress,
  )) {
    return '';
  }
  if (shouldAbort != null && shouldAbort()) return '';

  final baseCookie = await readNativeCookies(targetBaseAddress);
  if (shouldAbort != null && shouldAbort()) return '';

  final latestUrlAfterBase = getCurrentUrl?.call() ?? currentUrl;
  if (!canCaptureWebViewCookies(
    currentUrl: latestUrlAfterBase,
    targetBaseAddress: targetBaseAddress,
  )) {
    return '';
  }

  final curCookie = latestUrlAfterBase != targetBaseAddress
      ? await readNativeCookies(latestUrlAfterBase)
      : null;
  if (shouldAbort != null && shouldAbort()) return '';

  var merged = mergeCookieHeaders(baseCookie, curCookie);
  if (merged.isEmpty && readDocumentCookie != null) {
    final urlBeforeJs = getCurrentUrl?.call() ?? latestUrlAfterBase;
    if (!canCaptureWebViewCookies(
      currentUrl: urlBeforeJs,
      targetBaseAddress: targetBaseAddress,
    )) {
      return '';
    }
    try {
      final jsRaw = await readDocumentCookie();
      if (shouldAbort != null && shouldAbort()) return '';
      final urlAfterJs = getCurrentUrl?.call() ?? urlBeforeJs;
      if (!canCaptureWebViewCookies(
        currentUrl: urlAfterJs,
        targetBaseAddress: targetBaseAddress,
      )) {
        return '';
      }
      final docCookie = sanitizeJsDocumentCookie(jsRaw);
      if (docCookie.isNotEmpty) {
        merged = mergeCookieHeaders(merged, docCookie);
      }
    } catch (_) {}
  }
  return merged;
}

/// Predicate deciding whether a `Cookie` header contains a valid session/auth
/// cookie for the active backend.
typedef WebSessionCookieMatcher = bool Function(String cookieHeader);

/// Injectable policy determining whether captured WebView cookies represent a
/// session credential worth persisting for the active remote host.
///
/// Decouples UI WebView pages from kernel-specific cookie naming conventions by
/// delegating default session-cookie detection to [KernelAuthPolicy] via
/// [kDefaultAgentKernel], while preserving custom matcher overrides.
class WebSessionCookiePolicy {
  const WebSessionCookiePolicy({
    WebSessionCookieMatcher? isSessionCookie,
    KernelAuthPolicy? authPolicy,
  })  : _isSessionCookie = isSessionCookie,
        _authPolicy = authPolicy;

  /// Creates a policy backed directly by a specific [KernelAuthPolicy].
  const WebSessionCookiePolicy.fromAuthPolicy(KernelAuthPolicy authPolicy)
      : _isSessionCookie = null,
        _authPolicy = authPolicy;

  /// Default policy delegating to the active kernel's [KernelAuthPolicy].
  static const WebSessionCookiePolicy standard = WebSessionCookiePolicy();

  final WebSessionCookieMatcher? _isSessionCookie;
  final KernelAuthPolicy? _authPolicy;

  /// Returns `true` when [cookieHeader] matches a recognized session cookie.
  bool hasAuthCookie(String cookieHeader, {KernelAuthPolicy? authPolicy}) {
    final trimmed = cookieHeader.trim();
    if (trimmed.isEmpty) return false;
    final matcher = _isSessionCookie;
    if (matcher != null) return matcher(trimmed);
    final policy = _authPolicy ?? authPolicy ?? kDefaultAgentKernel.authPolicy;
    return policy.hasSessionCookie(trimmed);
  }

  /// Returns `true` when [cookieHeader] should be persisted for a host given
  /// whether the host already has a saved cookie.
  bool shouldPersistCookies({
    required String cookieHeader,
    required bool hasSavedCookie,
    KernelAuthPolicy? authPolicy,
  }) {
    final trimmed = cookieHeader.trim();
    if (trimmed.isEmpty) return false;
    return hasAuthCookie(trimmed, authPolicy: authPolicy) || !hasSavedCookie;
  }
}
