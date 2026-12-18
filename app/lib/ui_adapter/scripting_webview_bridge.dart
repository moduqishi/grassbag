import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:webview_flutter/webview_flutter.dart' as wv;

import '../theme/grassbag_theme.dart';
import '../ui/common/preview_webview_pane.dart';
import 'scripting_runtime.dart';

/// Live stateful session backing an official iOS Scripting `new WebViewController(options?)`
/// instance — bridging BOTH mounted interactive `webview_flutter` WebViews (iOS/macOS/Android)
/// AND deterministic headless execution in tests!
class GbScriptingWebViewSession extends ChangeNotifier {
  GbScriptingWebViewSession({
    required this.engine,
    Map<String, Object?>? options,
    Future<String?> Function(String path)? readSandboxFile,
    Iterable<String>? allowedBridgeOrigins,
  })  : configuration = Map<String, Object?>.unmodifiable(options ?? const <String, Object?>{}),
        _readSandboxFile = readSandboxFile,
        _allowedBridgeOrigins = _buildAllowedOriginSet(options, allowedBridgeOrigins);

  final ScriptingEngine engine;
  final Map<String, Object?> configuration;
  final Future<String?> Function(String path)? _readSandboxFile;
  final Set<String> _allowedBridgeOrigins;

  String? url;
  String? html;
  String? baseUrl;
  String? title;
  bool isLoading = false;
  double estimatedProgress = 0.0;
  bool canNavigateBack = false;
  bool canNavigateForward = false;
  bool hasOnlySecureContent = true;
  bool isDisposed = false;
  bool isAttached = false;
  String? customUserAgent;

  final Map<String, Object?> settings = <String, Object?>{
    'javaScriptEnabled': true,
    'allowsInlineMediaPlayback': true,
    'allowsBackForwardNavigationGestures': true,
  };

  final Map<String, ScriptingCallable> scriptMessageHandlers = <String, ScriptingCallable>{};
  final Map<String, Map<String, Object?>> userScripts = <String, Map<String, Object?>>{};
  final Map<String, Object?> contentRuleLists = <String, Object?>{};
  final Map<String, List<ScriptingCallable>> eventListeners = <String, List<ScriptingCallable>>{};
  final List<Map<String, Object?>> cookies = <Map<String, Object?>>[];
  final List<Map<String, Object?>> history = <Map<String, Object?>>[];
  int historyIndex = -1;

  ScriptingCallable? onNavigationAction;
  ScriptingCallable? onNavigationResponse;
  ScriptingCallable? shouldAllowRequest;

  static const String bridgeChannelName = '__gbScriptingBridge';
  static const int maxIncomingBridgeMessageBytes = 1024 * 1024;
  static const int maxJsonSafeDepth = 32;

  static final RegExp _jsIdentifierPattern = RegExp(r'^[A-Za-z_$][A-Za-z0-9_$]*$');
  static const Set<String> _disallowedJsIdentifiers = <String>{
    '__proto__',
    'arguments',
    'await',
    'break',
    'case',
    'catch',
    'class',
    'const',
    'constructor',
    'continue',
    'debugger',
    'default',
    'delete',
    'do',
    'else',
    'enum',
    'eval',
    'export',
    'extends',
    'false',
    'finally',
    'for',
    'function',
    'if',
    'implements',
    'import',
    'in',
    'instanceof',
    'interface',
    'let',
    'new',
    'null',
    'package',
    'private',
    'protected',
    'prototype',
    'public',
    'return',
    'static',
    'super',
    'switch',
    'this',
    'throw',
    'true',
    'try',
    'typeof',
    'var',
    'void',
    'while',
    'with',
    'yield',
  };

  /// Returns whether [name] is a safe, valid JavaScript parameter identifier.
  static bool isValidJsIdentifier(String name) {
    return _jsIdentifierPattern.hasMatch(name) && !_disallowedJsIdentifiers.contains(name);
  }

  static String _normalizeHostLiteral(String rawHost) {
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

  /// Returns `true` if [rawHost] identifies localhost, loopback (`127.0.0.0/8`,
  /// `::1`), unspecified (`0.0.0.0/8`, `::`), or link-local/metadata addresses
  /// (`169.254.0.0/16`, `fe80::/10`), including IPv4-mapped IPv6 forms.
  ///
  /// Uses pure-Dart `Uri` IP parsers so this file stays Web-safe without `dart:io`.
  static bool isLoopbackOrLinkLocalHost(String rawHost) {
    final h = _normalizeHostLiteral(rawHost);
    if (h.isEmpty) return true;
    if (h == 'localhost' || h.endsWith('.localhost')) return true;

    try {
      final v4 = Uri.parseIPv4Address(h);
      if (v4.length == 4) {
        return v4[0] == 127 || v4[0] == 0 || (v4[0] == 169 && v4[1] == 254);
      }
    } on FormatException {
      // Not a dotted-quad IPv4 literal.
    }

    try {
      final v6 = Uri.parseIPv6Address(h);
      if (v6.length == 16) {
        final isUnspecified = v6.every((b) => b == 0);
        if (isUnspecified) return true;
        final isLoopback = v6[15] == 1 && v6.sublist(0, 15).every((b) => b == 0);
        if (isLoopback) return true;
        final isLinkLocal = v6[0] == 0xfe && (v6[1] & 0xc0) == 0x80;
        if (isLinkLocal) return true;
        final isV4Mapped =
            v6.sublist(0, 10).every((b) => b == 0) && v6[10] == 0xff && v6[11] == 0xff;
        if (isV4Mapped) {
          return v6[12] == 127 || v6[12] == 0 || (v6[12] == 169 && v6[13] == 254);
        }
      }
    } on FormatException {
      // Not an IPv6 literal.
    }

    return false;
  }

  /// Normalizes [rawUrl] to a canonical origin (`scheme://host:port` or
  /// `about:blank`), returning `null` for unsupported schemes or invalid URLs.
  static String? normalizeOrigin(String? rawUrl) {
    if (rawUrl == null) return null;
    final clean = rawUrl.trim();
    if (clean.isEmpty) return null;
    if (clean.toLowerCase() == 'about:blank') return 'about:blank';
    final uri = Uri.tryParse(clean);
    if (uri == null) return null;
    final scheme = uri.scheme.toLowerCase();
    if ((scheme == 'http' || scheme == 'https') && uri.host.isNotEmpty) {
      final host = _normalizeHostLiteral(uri.host);
      if (host.isEmpty) return null;
      final port = uri.hasPort ? uri.port : (scheme == 'https' ? 443 : 80);
      final formattedHost = host.contains(':') ? '[$host]' : host;
      return '$scheme://$formattedHost:$port';
    }
    return null;
  }

  static Set<String> _buildAllowedOriginSet(
    Map<String, Object?>? options,
    Iterable<String>? explicitOrigins,
  ) {
    final result = <String>{};
    void addCandidate(String? raw) {
      if (raw == null) return;
      final clean = raw.trim();
      if (clean.isEmpty) return;
      if (clean.toLowerCase() == 'about:blank') {
        result.add('about:blank');
        return;
      }
      if (!isAllowedWebViewNavigationRequest(clean)) return;
      final origin = normalizeOrigin(clean);
      if (origin != null) result.add(origin);
    }

    if (explicitOrigins != null) {
      for (final item in explicitOrigins) {
        addCandidate(item);
      }
    }
    final optOrigins = options?['allowedOrigins'];
    if (optOrigins is Iterable) {
      for (final item in optOrigins) {
        addCandidate(item?.toString());
      }
    }
    return Set<String>.unmodifiable(result);
  }

  /// Returns whether [rawUrl] uses an allowed WebView `loadURL` scheme
  /// (`http://`, `https://`, `about:blank`, or harmless non-HTML `data:` media),
  /// rejecting loopback/link-local SSRF hosts, active document data URLs
  /// (`data:text/html`, `data:application/xhtml+xml`, `data:image/svg+xml`, XML),
  /// and unsafe schemes (`javascript:`, `file:`, `content:`, `intent:`, `tel:`, `itms-apps:`).
  static bool isAllowedNavigationUrl(String rawUrl) {
    final clean = rawUrl.trim();
    if (clean.isEmpty) return false;
    final uri = Uri.tryParse(clean);
    if (uri == null) return false;
    final scheme = uri.scheme.toLowerCase();
    if (scheme == 'http' || scheme == 'https') {
      return uri.host.isNotEmpty && !isLoopbackOrLinkLocalHost(uri.host);
    }
    if (scheme == 'about') {
      return clean.toLowerCase() == 'about:blank';
    }
    if (scheme == 'data') {
      final afterScheme = clean.substring(5).trimLeft();
      final commaIdx = afterScheme.indexOf(',');
      if (commaIdx < 0) return false;
      final meta = afterScheme.substring(0, commaIdx).toLowerCase();
      final mediaType = meta.split(';').first.replaceAll(RegExp(r'\s+'), '');
      if (mediaType == 'text/html' ||
          mediaType == 'application/xhtml+xml' ||
          mediaType == 'image/svg+xml' ||
          mediaType == 'text/xml' ||
          mediaType == 'application/xml') {
        return false;
      }
      return mediaType.isEmpty ||
          mediaType == 'text/plain' ||
          mediaType == 'image/png' ||
          mediaType == 'image/jpeg' ||
          mediaType == 'image/gif' ||
          mediaType == 'image/webp' ||
          mediaType == 'audio/mpeg' ||
          mediaType == 'audio/wav' ||
          mediaType == 'video/mp4';
    }
    return false;
  }

  /// Strict allowlist for platform WebView `onNavigationRequest`:
  /// permits ONLY non-loopback/non-link-local `http://`, `https://`, and `about:blank`,
  /// blocking `javascript:`, `intent:`, `tel:`, `itms-apps:`, `file:`, `content:`, `data:`, etc.
  static bool isAllowedWebViewNavigationRequest(String rawUrl) {
    final clean = rawUrl.trim();
    if (clean.isEmpty) return false;
    final uri = Uri.tryParse(clean);
    if (uri == null) return false;
    final scheme = uri.scheme.toLowerCase();
    if (scheme == 'http' || scheme == 'https') {
      return uri.host.isNotEmpty && !isLoopbackOrLinkLocalHost(uri.host);
    }
    if (scheme == 'about') {
      return clean.toLowerCase() == 'about:blank';
    }
    return false;
  }

  static String? _sanitizeBaseUrl(String? base) {
    if (base == null) return null;
    final clean = base.trim();
    if (clean.isEmpty) return null;
    final uri = Uri.tryParse(clean);
    if (uri == null) return null;
    final scheme = uri.scheme.toLowerCase();
    if ((scheme == 'http' || scheme == 'https') &&
        uri.host.isNotEmpty &&
        !isLoopbackOrLinkLocalHost(uri.host)) {
      return clean;
    }
    if (scheme == 'about' && clean.toLowerCase() == 'about:blank') {
      return 'about:blank';
    }
    return null;
  }

  wv.WebViewController? _platformController;
  Completer<bool>? _loadCompleter;
  int _userScriptSeq = 0;
  String? _trustedDocumentOrigin;
  int _navigationSeq = 0;
  int? _lastInjectedNavigationSeq;

  /// Effective [wv.JavaScriptMode] derived from `settings['javaScriptEnabled']`.
  wv.JavaScriptMode get resolvedJavaScriptMode =>
      settings['javaScriptEnabled'] == false
          ? wv.JavaScriptMode.disabled
          : wv.JavaScriptMode.unrestricted;

  /// Returns `true` if [rawUrl] is allowed to receive bridge bootstrap injection
  /// and invoke registered script message handlers (`about:blank`, the current
  /// host-initiated document/baseUrl origin, or an explicitly allowed origin).
  bool isTrustedBridgeOrigin(String? rawUrl) {
    final origin = normalizeOrigin(rawUrl);
    if (origin == null) return false;
    if (origin == 'about:blank') return true;
    if (_trustedDocumentOrigin != null && origin == _trustedDocumentOrigin) {
      return true;
    }
    return _allowedBridgeOrigins.contains(origin);
  }

  Future<Object?> _invokeCallableStrict(ScriptingCallable fn, List<Object?> args) async {
    final res = await fn.callAsync(args);
    return res is ScriptingPromise ? await res.future : res;
  }

  /// Evaluates a platform WebView navigation request, failing closed on any
  /// callback exception or disposed session.
  Future<wv.NavigationDecision> evaluateNavigationRequest({
    required String url,
    bool isMainFrame = true,
  }) async {
    if (isDisposed) {
      return wv.NavigationDecision.prevent;
    }
    if (!isAllowedWebViewNavigationRequest(url)) {
      return wv.NavigationDecision.prevent;
    }
    final cb = onNavigationAction ?? shouldAllowRequest;
    if (cb != null) {
      try {
        final res = await _invokeCallableStrict(cb, [
          <String, Object?>{
            'url': url,
            'method': 'GET',
            'headers': const <String, String>{},
            'isMainFrame': isMainFrame,
            'navigationType': 'linkActivated',
          },
        ]);
        if (isDisposed || res == false || res == 'cancel') {
          return wv.NavigationDecision.prevent;
        }
      } catch (_) {
        return wv.NavigationDecision.prevent;
      }
    }
    return wv.NavigationDecision.navigate;
  }

  @override
  void addListener(VoidCallback listener) {
    if (isDisposed) return;
    super.addListener(listener);
  }

  @override
  void removeListener(VoidCallback listener) {
    if (isDisposed) return;
    super.removeListener(listener);
  }

  @override
  void notifyListeners() {
    if (isDisposed) return;
    super.notifyListeners();
  }

  @override
  void dispose() {
    if (isDisposed) return;
    isDisposed = true;
    isLoading = false;
    _completeLoad(false);
    scriptMessageHandlers.clear();
    eventListeners.clear();
    userScripts.clear();
    contentRuleLists.clear();
    cookies.clear();
    history.clear();
    historyIndex = -1;
    canNavigateBack = false;
    canNavigateForward = false;
    onNavigationAction = null;
    onNavigationResponse = null;
    shouldAllowRequest = null;
    html = null;
    url = null;
    baseUrl = null;
    title = null;
    _trustedDocumentOrigin = null;
    _lastInjectedNavigationSeq = null;
    _navigationSeq++;
    _platformController = null;
    isAttached = false;
    super.dispose();
  }

  void attachPlatformController(wv.WebViewController? ctrl) {
    if (isDisposed) return;
    _platformController = ctrl;
    isAttached = ctrl != null;
    _lastInjectedNavigationSeq = null;
    _navigationSeq++;
    if (ctrl != null) {
      unawaited(_syncPlatformContentAndBridges());
    }
    notifyListeners();
  }

  void detachPlatformController(wv.WebViewController? ctrl) {
    if (identical(_platformController, ctrl)) {
      _platformController = null;
      isAttached = false;
    }
  }

  String _buildBridgeBootstrapJs({bool includeUserScripts = true}) {
    final safeHandlerNames = scriptMessageHandlers.keys
        .where(isValidJsIdentifier)
        .toList(growable: false);
    final handlerNamesJson = jsonEncode(safeHandlerNames);
    final userScriptBodies = includeUserScripts
        ? userScripts.values
            .map((s) => s['source']?.toString() ?? '')
            .where((s) => s.trim().isNotEmpty)
            .join('\n;\n')
        : '';
    final userScriptBlock = userScriptBodies.isEmpty
        ? ''
        : '''
  if (!window.__gbWvUserScriptsInjected) {
    window.__gbWvUserScriptsInjected = true;
    $userScriptBodies
  }''';
    return '''
(function() {
  window.__gbWvPending = window.__gbWvPending || {};
  window.__gbWvResolve = function(callId, ok, val) {
    var p = window.__gbWvPending[callId];
    if (!p) return;
    delete window.__gbWvPending[callId];
    if (ok) p.resolve(val); else p.reject(new Error(String(val)));
  };
  window.webkit = window.webkit || {};
  window.webkit.messageHandlers = window.webkit.messageHandlers || {};
  var names = $handlerNamesJson;
  for (var i = 0; i < names.length; i++) {
    (function(hName) {
      if (!hName || hName === '__proto__' || hName === 'constructor' || hName === 'prototype') return;
      Object.defineProperty(window.webkit.messageHandlers, hName, {
        configurable: true,
        enumerable: true,
        writable: true,
        value: {
          postMessage: function(payload) {
            return new Promise(function(resolve, reject) {
              var callId = 'gb_' + Date.now() + '_' + Math.random().toString(36).slice(2);
              window.__gbWvPending[callId] = { resolve: resolve, reject: reject };
              try {
                if (window.$bridgeChannelName && window.$bridgeChannelName.postMessage) {
                  window.$bridgeChannelName.postMessage(JSON.stringify({
                    name: hName,
                    callId: callId,
                    payload: payload === undefined ? null : payload
                  }));
                } else {
                  delete window.__gbWvPending[callId];
                  resolve(null);
                }
              } catch (err) {
                delete window.__gbWvPending[callId];
                reject(err);
              }
            });
          }
        }
      });
    })(names[i]);
  }
$userScriptBlock
})();
''';
  }

  Future<void> _injectBridgeForNavigation(String targetUrl, int navSeq) async {
    if (isDisposed || !isTrustedBridgeOrigin(targetUrl)) return;
    if (_lastInjectedNavigationSeq == navSeq) return;
    final ctrl = _platformController;
    if (ctrl == null) return;
    try {
      await ctrl.runJavaScript(_buildBridgeBootstrapJs(includeUserScripts: true));
      if (!isDisposed && _navigationSeq == navSeq) {
        _lastInjectedNavigationSeq = navSeq;
      }
    } catch (_) {}
  }

  Future<void> _syncPlatformContentAndBridges() async {
    final ctrl = _platformController;
    if (ctrl == null || isDisposed) return;
    try {
      await ctrl.setJavaScriptMode(resolvedJavaScriptMode);
    } catch (_) {}
    if (isDisposed) return;
    try {
      if (customUserAgent != null && customUserAgent!.isNotEmpty) {
        await ctrl.setUserAgent(customUserAgent);
      }
      if (url != null &&
          isAllowedNavigationUrl(url!) &&
          (url!.startsWith('http://') || url!.startsWith('https://'))) {
        await ctrl.loadRequest(Uri.parse(url!));
      } else if (html != null) {
        await ctrl.loadHtmlString(html!, baseUrl: _sanitizeBaseUrl(baseUrl));
      }
    } catch (_) {}
  }

  Future<void> onPlatformPageStarted(String nextUrl) async {
    if (isDisposed) return;
    final navSeq = ++_navigationSeq;
    url = nextUrl;
    isLoading = true;
    estimatedProgress = 0.15;
    hasOnlySecureContent = nextUrl.startsWith('https://') || nextUrl == 'about:blank';
    _emitEvent('loadStart', {'url': nextUrl});
    await _injectBridgeForNavigation(nextUrl, navSeq);
    if (isDisposed) return;
    notifyListeners();
  }

  Future<void> onPlatformPageFinished(String nextUrl) async {
    if (isDisposed) return;
    final navSeq = _navigationSeq;
    url = nextUrl;
    isLoading = false;
    estimatedProgress = 1.0;
    await _injectBridgeForNavigation(nextUrl, navSeq);
    final ctrl = _platformController;
    if (ctrl != null && !isDisposed) {
      try {
        title = await ctrl.getTitle();
        if (isDisposed) return;
        canNavigateBack = await ctrl.canGoBack();
        if (isDisposed) return;
        canNavigateForward = await ctrl.canGoForward();
      } catch (_) {}
    }
    if (isDisposed) return;
    _completeLoad(true);
    _emitEvent('loadFinish', {'url': nextUrl, 'title': title});
    notifyListeners();
  }

  void onPlatformProgress(int progress) {
    if (isDisposed) return;
    estimatedProgress = (progress / 100.0).clamp(0.0, 1.0);
    _emitEvent('progress', {'estimatedProgress': estimatedProgress});
    notifyListeners();
  }

  void onPlatformError(String desc) {
    if (isDisposed) return;
    isLoading = false;
    _completeLoad(false);
    _emitEvent('error', {'message': desc, 'url': url});
    notifyListeners();
  }

  Future<void> handleIncomingBridgeJson(String raw, {String? sourceUrl}) async {
    if (isDisposed) return;
    if (raw.length > maxIncomingBridgeMessageBytes ||
        utf8.encode(raw).length > maxIncomingBridgeMessageBytes) {
      return;
    }
    final effectiveUrl = sourceUrl ?? url;
    if (!isTrustedBridgeOrigin(effectiveUrl)) return;

    var callId = '';
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return;
      callId = decoded['callId']?.toString() ?? '';
      final name = decoded['name']?.toString() ?? '';
      if (!isValidJsIdentifier(name)) {
        await _replyToWeb(callId, ok: false, value: 'Invalid script message handler name');
        return;
      }
      final payload = decoded['payload'];
      final handler = scriptMessageHandlers[name];
      if (handler == null) {
        await _replyToWeb(callId, ok: true, value: null);
        return;
      }
      final info = <String, Object?>{
        'name': name,
        'url': effectiveUrl ?? '',
        'isMainFrame': true,
      };
      final res = await _invokeCallableStrict(handler, [payload, info]);
      if (isDisposed || !isTrustedBridgeOrigin(sourceUrl ?? url)) return;
      await _replyToWeb(callId, ok: true, value: res);
    } catch (e) {
      if (isDisposed || callId.isEmpty || !isTrustedBridgeOrigin(sourceUrl ?? url)) return;
      await _replyToWeb(callId, ok: false, value: e.toString());
    }
  }

  Future<void> _replyToWeb(String callId, {required bool ok, Object? value}) async {
    final ctrl = _platformController;
    if (ctrl == null || callId.isEmpty || isDisposed) return;
    final encoded = jsonEncode(_toJsonSafe(value));
    try {
      await ctrl.runJavaScript(
        'window.__gbWvResolve && window.__gbWvResolve(${jsonEncode(callId)}, ${ok ? 'true' : 'false'}, $encoded);',
      );
    } catch (_) {}
  }

  @visibleForTesting
  static Object? sanitizeJsonValue(Object? v) => _toJsonSafe(v);

  static Object? _toJsonSafe(Object? v, [Set<Object>? seen, int depth = 0]) {
    if (v == null || v is bool || v is String) return v;
    if (v is num) return v.isFinite ? v : v.toString();
    if (depth >= maxJsonSafeDepth) return '[MaxDepth]';
    if (v is List) {
      final visited = seen ?? Set<Object>.identity();
      if (!visited.add(v)) return '[Circular]';
      try {
        return [for (final x in v) _toJsonSafe(x, visited, depth + 1)];
      } finally {
        visited.remove(v);
      }
    }
    if (v is Map) {
      final visited = seen ?? Set<Object>.identity();
      if (!visited.add(v)) return '[Circular]';
      try {
        return <String, Object?>{
          for (final e in v.entries)
            if (!e.key.toString().startsWith('__gb_'))
              e.key.toString(): _toJsonSafe(e.value, visited, depth + 1),
        };
      } finally {
        visited.remove(v);
      }
    }
    return v.toString();
  }

  void _emitEvent(String type, Map<String, Object?> detail) {
    final listeners = eventListeners[type];
    if (listeners == null || listeners.isEmpty) return;
    final ev = <String, Object?>{'type': type, ...detail};
    for (final fn in List<ScriptingCallable>.of(listeners)) {
      unawaited(engine.invokeCallback(fn, [ev]));
    }
  }

  void _completeLoad(bool ok) {
    final c = _loadCompleter;
    if (c != null && !c.isCompleted) {
      c.complete(ok);
    }
    _loadCompleter = null;
  }

  void _recordHistory(String nextUrl, {String? nextTitle}) {
    if (historyIndex >= 0 && historyIndex < history.length - 1) {
      history.removeRange(historyIndex + 1, history.length);
    }
    history.add(<String, Object?>{
      'id': 'h_${history.length + 1}',
      'url': nextUrl,
      'title': nextTitle ?? title ?? nextUrl,
    });
    historyIndex = history.length - 1;
    canNavigateBack = historyIndex > 0;
    canNavigateForward = false;
  }

  Future<bool> loadURL(String rawUrl) async {
    if (isDisposed) return false;
    final clean = rawUrl.trim();
    if (!isAllowedNavigationUrl(clean)) return false;
    url = clean;
    html = null;
    baseUrl = null;
    _trustedDocumentOrigin = normalizeOrigin(clean);
    _navigationSeq++;
    isLoading = true;
    estimatedProgress = 0.1;
    _recordHistory(clean);
    _completeLoad(false);
    final currentLoad = Completer<bool>();
    _loadCompleter = currentLoad;
    final ctrl = _platformController;
    if (ctrl != null) {
      try {
        await ctrl.loadRequest(Uri.parse(clean));
      } catch (_) {
        if (identical(_loadCompleter, currentLoad)) {
          isLoading = false;
          _completeLoad(false);
          notifyListeners();
        } else if (!currentLoad.isCompleted) {
          currentLoad.complete(false);
        }
        return false;
      }
    } else if (identical(_loadCompleter, currentLoad)) {
      isLoading = false;
      estimatedProgress = 1.0;
      _completeLoad(true);
    }
    notifyListeners();
    return true;
  }

  Future<bool> loadHTML(String rawHtml, {String? base}) async {
    if (isDisposed) return false;
    final safeBase = _sanitizeBaseUrl(base);
    html = rawHtml;
    baseUrl = safeBase;
    url = safeBase ?? 'about:blank';
    _trustedDocumentOrigin = normalizeOrigin(url);
    _navigationSeq++;
    final titleMatch = RegExp(r'<title[^>]*>([\s\S]*?)</title>', caseSensitive: false).firstMatch(rawHtml);
    if (titleMatch != null) {
      title = titleMatch.group(1)?.trim();
    }
    isLoading = true;
    estimatedProgress = 0.2;
    _recordHistory(url!, nextTitle: title);
    _completeLoad(false);
    final currentLoad = Completer<bool>();
    _loadCompleter = currentLoad;
    final ctrl = _platformController;
    if (ctrl != null) {
      try {
        await ctrl.loadHtmlString(rawHtml, baseUrl: safeBase);
      } catch (_) {
        if (identical(_loadCompleter, currentLoad)) {
          isLoading = false;
          _completeLoad(false);
          notifyListeners();
        } else if (!currentLoad.isCompleted) {
          currentLoad.complete(false);
        }
        return false;
      }
    } else if (identical(_loadCompleter, currentLoad)) {
      isLoading = false;
      estimatedProgress = 1.0;
      _completeLoad(true);
    }
    notifyListeners();
    return true;
  }

  Future<bool> loadFile(String path) async {
    if (isDisposed) return false;
    final clean = path.trim();
    if (clean.isEmpty) return false;
    final reader = _readSandboxFile;
    if (reader == null) return false;
    String? content;
    try {
      content = await reader(clean);
    } catch (_) {
      return false;
    }
    if (content == null) return false;
    return loadHTML(content);
  }

  Future<bool> waitForLoad({Duration timeout = const Duration(seconds: 15)}) async {
    if (!isLoading) return true;
    final c = _loadCompleter;
    if (c == null) return true;
    try {
      return await c.future.timeout(timeout, onTimeout: () => true);
    } catch (_) {
      return false;
    }
  }

  Future<Object?> evaluateJavaScript(String js) async {
    if (isDisposed) return null;
    final ctrl = _platformController;
    if (ctrl != null) {
      try {
        final raw = await ctrl.runJavaScriptReturningResult(js);
        if (raw is String) {
          final trimmed = raw.trim();
          if ((trimmed.startsWith('{') && trimmed.endsWith('}')) ||
              (trimmed.startsWith('[') && trimmed.endsWith(']')) ||
              (trimmed.startsWith('"') && trimmed.endsWith('"'))) {
            try {
              return jsonDecode(trimmed);
            } catch (_) {}
          }
        }
        return raw;
      } catch (_) {
        return null;
      }
    }
    // Headless fallback: support direct `window.webkit.messageHandlers.<name>.postMessage(<arg>)`
    final m = RegExp(
      r'''webkit\.messageHandlers(?:\.([A-Za-z0-9_$]+)|\[['"]([^'"]+)['"]\])\.postMessage\(([\s\S]*)\)''',
    ).firstMatch(js);
    if (m != null) {
      final hName = m.group(1) ?? m.group(2) ?? '';
      final rawArg = (m.group(3) ?? '').trim();
      final handler = scriptMessageHandlers[hName];
      if (handler != null) {
        Object? parsedArg = rawArg;
        if (rawArg.isEmpty || rawArg == 'null' || rawArg == 'undefined') {
          parsedArg = null;
        } else {
          try {
            parsedArg = jsonDecode(
              rawArg.startsWith("'") && rawArg.endsWith("'")
                  ? '"${rawArg.substring(1, rawArg.length - 1).replaceAll('"', r'\"')}"'
                  : rawArg,
            );
          } catch (_) {
            parsedArg = rawArg;
          }
        }
        return engine.invokeCallback(handler, [
          parsedArg,
          <String, Object?>{'name': hName, 'url': url ?? '', 'isMainFrame': true},
        ]);
      }
    }
    return null;
  }

  Future<Object?> callAsyncJavaScript(String body, Map<String, Object?>? args) async {
    if (isDisposed) return null;
    final argMap = args ?? const <String, Object?>{};
    final keys = argMap.keys.toList(growable: false);
    for (final key in keys) {
      if (!isValidJsIdentifier(key)) {
        throw ArgumentError.value(
          key,
          'args',
          'Invalid JavaScript argument identifier',
        );
      }
    }
    final vals = [
      for (final k in keys)
        jsonEncode(_toJsonSafe(argMap[k]))
            .replaceAll('\u2028', r'\u2028')
            .replaceAll('\u2029', r'\u2029'),
    ];
    final wrapped = '(async function(${keys.join(', ')}) { $body })(${vals.join(', ')})';
    return evaluateJavaScript(wrapped);
  }

  Map<String, Object?> toJsObject() {
    late final Map<String, Object?> obj;
    obj = <String, Object?>{
      '__gb_webview_session__': this,
      'configuration': configuration,
      '__gb_getters__': <String, ScriptingCallable>{
        'url': ScriptingHostFunction.sync((_) => url),
        'title': ScriptingHostFunction.sync((_) => title),
        'isLoading': ScriptingHostFunction.sync((_) => isLoading),
        'estimatedProgress': ScriptingHostFunction.sync((_) => estimatedProgress),
        'canNavigateBack': ScriptingHostFunction.sync((_) => canNavigateBack),
        'canNavigateForward': ScriptingHostFunction.sync((_) => canNavigateForward),
        'hasOnlySecureContent': ScriptingHostFunction.sync((_) => hasOnlySecureContent),
        'isDisposed': ScriptingHostFunction.sync((_) => isDisposed),
        'isAttached': ScriptingHostFunction.sync((_) => isAttached),
        'onNavigationAction': ScriptingHostFunction.sync((_) => onNavigationAction),
        'onNavigationResponse': ScriptingHostFunction.sync((_) => onNavigationResponse),
        'shouldAllowRequest': ScriptingHostFunction.sync((_) => shouldAllowRequest),
      },
      '__gb_setters__': <String, ScriptingCallable>{
        'onNavigationAction': ScriptingHostFunction.sync((a) {
          onNavigationAction = a.firstOrNull is ScriptingCallable ? a.first as ScriptingCallable : null;
          return null;
        }),
        'onNavigationResponse': ScriptingHostFunction.sync((a) {
          onNavigationResponse = a.firstOrNull is ScriptingCallable ? a.first as ScriptingCallable : null;
          return null;
        }),
        'shouldAllowRequest': ScriptingHostFunction.sync((a) {
          shouldAllowRequest = a.firstOrNull is ScriptingCallable ? a.first as ScriptingCallable : null;
          return null;
        }),
      },
      'addScriptMessageHandler': ScriptingHostFunction.async((args) async {
        final name = args.isNotEmpty ? args[0]?.toString().trim() ?? '' : '';
        final handler = args.length > 1 && args[1] is ScriptingCallable
            ? args[1] as ScriptingCallable
            : null;
        if (name.isNotEmpty && handler != null) {
          if (!isValidJsIdentifier(name)) {
            throw ArgumentError.value(
              name,
              'name',
              'Invalid script message handler identifier',
            );
          }
          scriptMessageHandlers[name] = handler;
          final ctrl = _platformController;
          if (ctrl != null && !isDisposed && isTrustedBridgeOrigin(url)) {
            try {
              await ctrl.runJavaScript(_buildBridgeBootstrapJs(includeUserScripts: false));
            } catch (_) {}
          }
        }
        return null;
      }),
      'removeScriptMessageHandler': ScriptingHostFunction.async((args) async {
        final name = args.isNotEmpty ? args[0]?.toString().trim() ?? '' : '';
        if (name.isNotEmpty) {
          scriptMessageHandlers.remove(name);
        }
        return null;
      }),
      'addUserScript': ScriptingHostFunction.async((args) async {
        final id = 'us_${++_userScriptSeq}';
        final spec = args.isNotEmpty && args[0] is Map
            ? Map<String, Object?>.from(args[0] as Map)
            : <String, Object?>{'source': args.firstOrNull?.toString() ?? ''};
        userScripts[id] = spec;
        final ctrl = _platformController;
        final src = spec['source']?.toString() ?? '';
        if (ctrl != null && !isDisposed && src.isNotEmpty && isTrustedBridgeOrigin(url)) {
          try {
            await ctrl.runJavaScript(src);
          } catch (_) {}
        }
        return id;
      }),
      'removeUserScript': ScriptingHostFunction.async((args) async {
        final id = args.firstOrNull?.toString() ?? '';
        userScripts.remove(id);
        return null;
      }),
      'removeAllUserScripts': ScriptingHostFunction.async((_) async {
        userScripts.clear();
        return null;
      }),
      'addEventListener': ScriptingHostFunction.async((args) async {
        final type = args.isNotEmpty ? args[0]?.toString() ?? '' : '';
        final cb = args.length > 1 && args[1] is ScriptingCallable
            ? args[1] as ScriptingCallable
            : null;
        if (type.isNotEmpty && cb != null) {
          eventListeners.putIfAbsent(type, () => <ScriptingCallable>[]).add(cb);
        }
        return null;
      }),
      'removeEventListener': ScriptingHostFunction.async((args) async {
        final type = args.isNotEmpty ? args[0]?.toString() ?? '' : '';
        if (args.length > 1) {
          eventListeners[type]?.remove(args[1]);
        }
        return null;
      }),
      'addContentRuleList': ScriptingHostFunction.async((args) async {
        if (args.isNotEmpty && args[0] is Map) {
          final m = args[0] as Map;
          final id = m['id']?.toString() ?? 'rule_${contentRuleLists.length + 1}';
          contentRuleLists[id] = m['rules'];
        }
        return null;
      }),
      'removeContentRuleList': ScriptingHostFunction.async((args) async {
        contentRuleLists.remove(args.firstOrNull?.toString() ?? '');
        return null;
      }),
      'removeAllContentRuleLists': ScriptingHostFunction.async((_) async {
        contentRuleLists.clear();
        return null;
      }),
      'loadURL': ScriptingHostFunction.async((args) async {
        return loadURL(args.firstOrNull?.toString() ?? '');
      }),
      'loadHTML': ScriptingHostFunction.async((args) async {
        final rawHtml = args.isNotEmpty ? args[0]?.toString() ?? '' : '';
        final base = args.length > 1 ? args[1]?.toString() : null;
        return loadHTML(rawHtml, base: base);
      }),
      'loadFile': ScriptingHostFunction.async((args) async {
        return loadFile(args.firstOrNull?.toString() ?? '');
      }),
      'loadRequest': ScriptingHostFunction.async((args) async {
        if (args.isNotEmpty && args[0] is Map) {
          final req = args[0] as Map;
          return loadURL(req['url']?.toString() ?? '');
        }
        return loadURL(args.firstOrNull?.toString() ?? '');
      }),
      'loadData': ScriptingHostFunction.async((args) async {
        final raw = args.isNotEmpty ? args[0] : null;
        final base = args.length > 3 ? args[3]?.toString() : null;
        String text = '';
        if (raw is Uint8List) {
          text = utf8.decode(raw, allowMalformed: true);
        } else if (raw is Map && raw['__gb_data__'] is Uint8List) {
          text = utf8.decode(raw['__gb_data__'] as Uint8List, allowMalformed: true);
        } else if (raw != null) {
          text = raw.toString();
        }
        return loadHTML(text, base: base);
      }),
      'waitForLoad': ScriptingHostFunction.async((args) async {
        final timeoutMs = (args.isNotEmpty && args[0] is Map && (args[0] as Map)['timeout'] is num)
            ? (((args[0] as Map)['timeout'] as num).toDouble() * 1000).round().clamp(100, 60000)
            : 15000;
        return waitForLoad(timeout: Duration(milliseconds: timeoutMs));
      }),
      'getHTML': ScriptingHostFunction.async((_) async {
        if (_platformController != null) {
          final res = await evaluateJavaScript('document.documentElement.outerHTML');
          if (res != null) return res.toString();
        }
        return html;
      }),
      'evaluateJavaScript': ScriptingHostFunction.async((args) async {
        final js = args.firstOrNull?.toString() ?? '';
        if (js.isEmpty) return null;
        return evaluateJavaScript(js);
      }),
      'callAsyncJavaScript': ScriptingHostFunction.async((args) async {
        final body = args.isNotEmpty ? args[0]?.toString() ?? '' : '';
        final map = args.length > 1 && args[1] is Map
            ? <String, Object?>{
                for (final entry in (args[1] as Map).entries)
                  entry.key.toString(): entry.value,
              }
            : null;
        return callAsyncJavaScript(body, map);
      }),
      'getSettings': ScriptingHostFunction.async((_) async => Map<String, Object?>.from(settings)),
      'setSettings': ScriptingHostFunction.async((args) async {
        if (args.isNotEmpty && args[0] is Map) {
          settings.addAll(Map<String, Object?>.from(args[0] as Map));
          final ctrl = _platformController;
          if (ctrl != null && !isDisposed) {
            try {
              await ctrl.setJavaScriptMode(resolvedJavaScriptMode);
            } catch (_) {}
          }
        }
        return null;
      }),
      'getState': ScriptingHostFunction.async((_) async => <String, Object?>{
            'url': url,
            'title': title,
            'isLoading': isLoading,
            'estimatedProgress': estimatedProgress,
            'canNavigateBack': canNavigateBack,
            'canNavigateForward': canNavigateForward,
            'hasOnlySecureContent': hasOnlySecureContent,
            'isDisposed': isDisposed,
            'isAttached': isAttached,
          }),
      'getCapabilities': ScriptingHostFunction.async((_) async => const <String, Object?>{
            'scriptMessageHandlers': true,
            'userScripts': true,
            'evaluateJavaScript': true,
            'callAsyncJavaScript': true,
            'cookies': true,
          }),
      'getCustomUserAgent': ScriptingHostFunction.sync((_) => customUserAgent),
      'setCustomUserAgent': ScriptingHostFunction.sync((args) {
        customUserAgent = args.firstOrNull?.toString();
        if (_platformController != null) {
          unawaited(_platformController!.setUserAgent(customUserAgent));
        }
        return true;
      }),
      'canGoBack': ScriptingHostFunction.sync((_) => canNavigateBack),
      'canGoForward': ScriptingHostFunction.sync((_) => canNavigateForward),
      'goBack': ScriptingHostFunction.sync((_) {
        if (_platformController != null && canNavigateBack) {
          unawaited(_platformController!.goBack());
          return true;
        }
        if (historyIndex > 0) {
          historyIndex--;
          url = history[historyIndex]['url']?.toString();
          canNavigateBack = historyIndex > 0;
          canNavigateForward = historyIndex < history.length - 1;
          notifyListeners();
          return true;
        }
        return false;
      }),
      'goForward': ScriptingHostFunction.sync((_) {
        if (_platformController != null && canNavigateForward) {
          unawaited(_platformController!.goForward());
          return true;
        }
        if (historyIndex >= 0 && historyIndex < history.length - 1) {
          historyIndex++;
          url = history[historyIndex]['url']?.toString();
          canNavigateBack = historyIndex > 0;
          canNavigateForward = historyIndex < history.length - 1;
          notifyListeners();
          return true;
        }
        return false;
      }),
      'getBackForwardList': ScriptingHostFunction.async((_) async => <String, Object?>{
            'currentItem': historyIndex >= 0 && historyIndex < history.length ? history[historyIndex] : null,
            'backList': historyIndex > 0 ? history.sublist(0, historyIndex) : const <Object?>[],
            'forwardList': historyIndex >= 0 && historyIndex < history.length - 1
                ? history.sublist(historyIndex + 1)
                : const <Object?>[],
          }),
      'goToHistoryItem': ScriptingHostFunction.async((args) async {
        final id = args.firstOrNull?.toString() ?? '';
        final idx = history.indexWhere((h) => h['id'] == id);
        if (idx < 0) return false;
        historyIndex = idx;
        final target = history[idx]['url']?.toString() ?? '';
        if (target.isNotEmpty) return loadURL(target);
        return true;
      }),
      'reload': ScriptingHostFunction.sync((_) {
        if (_platformController != null) {
          unawaited(_platformController!.reload());
        }
        return null;
      }),
      'reloadFromOrigin': ScriptingHostFunction.async((_) async {
        if (_platformController != null) {
          await _platformController!.reload();
        }
        return true;
      }),
      'stopLoading': ScriptingHostFunction.async((_) async {
        isLoading = false;
        _completeLoad(false);
        notifyListeners();
        return null;
      }),
      'getAllCookies': ScriptingHostFunction.async((_) async => List<Map<String, Object?>>.from(cookies)),
      'getCookies': ScriptingHostFunction.async((args) async {
        final target = args.firstOrNull?.toString().toLowerCase() ?? '';
        if (target.isEmpty) return List<Map<String, Object?>>.from(cookies);
        return cookies.where((c) {
          final dom = (c['domain']?.toString() ?? '').toLowerCase();
          return dom.isEmpty || target.contains(dom);
        }).toList(growable: false);
      }),
      'setCookie': ScriptingHostFunction.async((args) async {
        if (args.isNotEmpty && args[0] is Map) {
          final next = Map<String, Object?>.from(args[0] as Map);
          final name = next['name']?.toString() ?? '';
          cookies.removeWhere((c) => c['name'] == name && c['domain'] == next['domain']);
          cookies.add(next);
          return true;
        }
        return false;
      }),
      'deleteCookie': ScriptingHostFunction.async((args) async {
        if (args.isNotEmpty && args[0] is Map) {
          final m = args[0] as Map;
          cookies.removeWhere((c) => c['name'] == m['name']);
          return true;
        }
        return false;
      }),
      'clearAllCookies': ScriptingHostFunction.async((_) async {
        cookies.clear();
        return null;
      }),
      'takeSnapshot': ScriptingHostFunction.async((_) async => null),
      'present': ScriptingHostFunction.async((args) async {
        var navTitle = title ?? '网页视图';
        var fullScreen = false;
        if (args.isNotEmpty && args[0] is Map) {
          final opts = args[0] as Map;
          if (opts['navigationTitle'] != null) navTitle = opts['navigationTitle'].toString();
          if (opts['title'] != null) navTitle = opts['title'].toString();
          if (opts['fullscreen'] == true) fullScreen = true;
        }
        final vnode = ScriptingVNode(
          tag: 'WebView',
          props: <String, Object?>{
            'controller': obj,
            if (url != null && url!.isNotEmpty) 'url': url,
            if (html != null && html!.isNotEmpty) 'html': html,
            'height': fullScreen ? 680.0 : 540.0,
          },
        );
        return engine.presentElement(vnode, title: navTitle, asSheet: !fullScreen);
      }),
      'dismiss': ScriptingHostFunction.sync((_) {
        engine.dismissPresented();
        return true;
      }),
      'dispose': ScriptingHostFunction.sync((_) {
        dispose();
        return null;
      }),
    };
    return obj;
  }
}

/// Interactive Flutter widget mounting a live [GbScriptingWebViewSession] with real
/// bidirectional `window.webkit.messageHandlers.<name>.postMessage()` support on
/// iOS / macOS / Android, plus graceful readable fallback in headless tests.
class GbScriptingWebViewPane extends StatefulWidget {
  const GbScriptingWebViewPane({
    super.key,
    required this.session,
    this.height = 360.0,
    @visibleForTesting this.debugPlatformController,
    @visibleForTesting this.debugEmptyNavigationDelegateBuilder,
  });

  final GbScriptingWebViewSession session;
  final double height;
  @visibleForTesting
  final wv.WebViewController? debugPlatformController;
  @visibleForTesting
  final wv.NavigationDelegate Function()? debugEmptyNavigationDelegateBuilder;

  @override
  State<GbScriptingWebViewPane> createState() => _GbScriptingWebViewPaneState();
}

class _GbScriptingWebViewPaneState extends State<GbScriptingWebViewPane> {
  wv.WebViewController? _platformCtrl;

  bool get _platformReady => wv.WebViewPlatform.instance != null;

  @override
  void initState() {
    super.initState();
    widget.session.addListener(_onSessionChanged);
    _initPlatformController();
  }

  @override
  void didUpdateWidget(covariant GbScriptingWebViewPane oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.session, widget.session)) {
      oldWidget.session.removeListener(_onSessionChanged);
      oldWidget.session.detachPlatformController(_platformCtrl);
      widget.session.addListener(_onSessionChanged);
      if (_platformCtrl != null) {
        widget.session.attachPlatformController(_platformCtrl);
      } else {
        _initPlatformController();
      }
    }
  }

  @override
  void dispose() {
    final ctrl = _platformCtrl;
    _platformCtrl = null;
    widget.session.removeListener(_onSessionChanged);
    widget.session.detachPlatformController(ctrl);
    if (ctrl != null) {
      try {
        unawaited(
          ctrl
              .removeJavaScriptChannel(GbScriptingWebViewSession.bridgeChannelName)
              .catchError((_) {}),
        );
      } catch (_) {}
      try {
        final emptyDelegate = widget.debugEmptyNavigationDelegateBuilder != null
            ? widget.debugEmptyNavigationDelegateBuilder!()
            : wv.NavigationDelegate();
        unawaited(ctrl.setNavigationDelegate(emptyDelegate).catchError((_) {}));
      } catch (_) {}
      stopWebViewSafely(ctrl);
    }
    super.dispose();
  }

  void _onSessionChanged() {
    if (mounted) setState(() {});
  }

  void _initPlatformController() {
    final debugCtrl = widget.debugPlatformController;
    if (debugCtrl == null && !_platformReady) return;
    try {
      final ctrl = debugCtrl ?? wv.WebViewController();
      ctrl
        ..setJavaScriptMode(widget.session.resolvedJavaScriptMode)
        ..addJavaScriptChannel(
          GbScriptingWebViewSession.bridgeChannelName,
          onMessageReceived: (msg) {
            unawaited(widget.session.handleIncomingBridgeJson(msg.message));
          },
        );
      if (_platformReady) {
        ctrl.setNavigationDelegate(
          wv.NavigationDelegate(
            onPageStarted: (u) => unawaited(widget.session.onPlatformPageStarted(u)),
            onPageFinished: (u) => unawaited(widget.session.onPlatformPageFinished(u)),
            onProgress: (p) => widget.session.onPlatformProgress(p),
            onWebResourceError: (err) => widget.session.onPlatformError(err.description),
            onNavigationRequest: (req) => widget.session.evaluateNavigationRequest(
              url: req.url,
              isMainFrame: req.isMainFrame,
            ),
          ),
        );
      } else if (widget.debugEmptyNavigationDelegateBuilder != null) {
        ctrl.setNavigationDelegate(widget.debugEmptyNavigationDelegateBuilder!());
      }
      _platformCtrl = ctrl;
      widget.session.attachPlatformController(ctrl);
    } catch (_) {
      _platformCtrl = null;
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final ctrl = _platformCtrl;

    if (ctrl != null && _platformReady) {
      return ClipRRect(
        borderRadius: BorderRadius.circular(14),
        child: SizedBox(
          height: widget.height.clamp(140.0, 760.0),
          child: Stack(
            children: [
              wv.WebViewWidget(controller: ctrl),
              if (widget.session.isLoading && widget.session.estimatedProgress < 0.98)
                Positioned(
                  top: 0,
                  left: 0,
                  right: 0,
                  child: LinearProgressIndicator(
                    value: widget.session.estimatedProgress > 0.05
                        ? widget.session.estimatedProgress
                        : null,
                    minHeight: 2,
                    backgroundColor: Colors.transparent,
                    valueColor: AlwaysStoppedAnimation<Color>(t.primary),
                  ),
                ),
            ],
          ),
        ),
      );
    }

    // Fallback (Web or headless Flutter tests): delegate to HtmlWebPreviewPane
    final u = widget.session.url?.trim() ?? '';
    final isUrl = u.startsWith('http://') || u.startsWith('https://');
    return ClipRRect(
      borderRadius: BorderRadius.circular(14),
      child: SizedBox(
        height: widget.height.clamp(140.0, 760.0),
        child: HtmlWebPreviewPane(
          html: isUrl ? '' : (widget.session.html ?? ''),
          url: isUrl ? u : null,
          isDark: t.isDark,
        ),
      ),
    );
  }
}
