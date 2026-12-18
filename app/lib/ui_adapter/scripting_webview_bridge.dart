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
  })  : configuration = Map<String, Object?>.unmodifiable(options ?? const <String, Object?>{}),
        _readSandboxFile = readSandboxFile;

  final ScriptingEngine engine;
  final Map<String, Object?> configuration;
  final Future<String?> Function(String path)? _readSandboxFile;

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

  /// Returns whether [rawUrl] uses an allowed WebView `loadURL` scheme
  /// (`http://`, `https://`, `about:blank`, or harmless non-HTML `data:` media),
  /// rejecting active document data URLs (`data:text/html`, `data:application/xhtml+xml`,
  /// `data:image/svg+xml`, XML) and unsafe schemes (`javascript:`, `file:`, `content:`, `intent:`, `tel:`, `itms-apps:`).
  static bool isAllowedNavigationUrl(String rawUrl) {
    final clean = rawUrl.trim();
    if (clean.isEmpty) return false;
    final uri = Uri.tryParse(clean);
    if (uri == null) return false;
    final scheme = uri.scheme.toLowerCase();
    if (scheme == 'http' || scheme == 'https') {
      return uri.host.isNotEmpty;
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
  /// permits ONLY `http://`, `https://`, and `about:blank`, blocking
  /// `javascript:`, `intent:`, `tel:`, `itms-apps:`, `file:`, `content:`, `data:`, etc.
  static bool isAllowedWebViewNavigationRequest(String rawUrl) {
    final clean = rawUrl.trim();
    if (clean.isEmpty) return false;
    final uri = Uri.tryParse(clean);
    if (uri == null) return false;
    final scheme = uri.scheme.toLowerCase();
    if (scheme == 'http' || scheme == 'https') {
      return uri.host.isNotEmpty;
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
    if ((scheme == 'http' || scheme == 'https') && uri.host.isNotEmpty) {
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
    _platformController = null;
    isAttached = false;
    super.dispose();
  }

  void attachPlatformController(wv.WebViewController? ctrl) {
    if (isDisposed) return;
    _platformController = ctrl;
    isAttached = ctrl != null;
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

  String _buildBridgeBootstrapJs() {
    final handlerNamesJson = jsonEncode(scriptMessageHandlers.keys.toList(growable: false));
    final userScriptBodies = userScripts.values
        .map((s) => s['source']?.toString() ?? '')
        .where((s) => s.trim().isNotEmpty)
        .join('\n;\n');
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
      window.webkit.messageHandlers[hName] = {
        postMessage: function(payload) {
          return new Promise(function(resolve, reject) {
            var callId = 'gb_' + Date.now() + '_' + Math.random().toString(36).slice(2);
            window.__gbWvPending[callId] = { resolve: resolve, reject: reject };
            try {
              if (window.__gbScriptingBridge && window.__gbScriptingBridge.postMessage) {
                window.__gbScriptingBridge.postMessage(JSON.stringify({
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
      };
    })(names[i]);
  }
  $userScriptBodies
})();
''';
  }

  Future<void> _syncPlatformContentAndBridges() async {
    final ctrl = _platformController;
    if (ctrl == null || isDisposed) return;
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
    url = nextUrl;
    isLoading = true;
    estimatedProgress = 0.15;
    hasOnlySecureContent = nextUrl.startsWith('https://') || nextUrl == 'about:blank';
    _emitEvent('loadStart', {'url': nextUrl});
    final ctrl = _platformController;
    if (ctrl != null && !isDisposed) {
      try {
        await ctrl.runJavaScript(_buildBridgeBootstrapJs());
      } catch (_) {}
    }
    if (isDisposed) return;
    notifyListeners();
  }

  Future<void> onPlatformPageFinished(String nextUrl) async {
    if (isDisposed) return;
    url = nextUrl;
    isLoading = false;
    estimatedProgress = 1.0;
    final ctrl = _platformController;
    if (ctrl != null && !isDisposed) {
      try {
        await ctrl.runJavaScript(_buildBridgeBootstrapJs());
        if (isDisposed) return;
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

  Future<void> handleIncomingBridgeJson(String raw) async {
    if (isDisposed) return;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return;
      final name = decoded['name']?.toString() ?? '';
      final callId = decoded['callId']?.toString() ?? '';
      final payload = decoded['payload'];
      final handler = scriptMessageHandlers[name];
      if (handler == null) {
        await _replyToWeb(callId, ok: true, value: null);
        return;
      }
      final info = <String, Object?>{
        'name': name,
        'url': url ?? '',
        'isMainFrame': true,
      };
      final res = await engine.invokeCallback(handler, [payload, info]);
      if (isDisposed) return;
      await _replyToWeb(callId, ok: true, value: res);
    } catch (e) {
      if (isDisposed) return;
      try {
        final decoded = jsonDecode(raw);
        if (decoded is Map && decoded['callId'] != null) {
          await _replyToWeb(decoded['callId'].toString(), ok: false, value: e.toString());
        }
      } catch (_) {}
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

  static Object? _toJsonSafe(Object? v) {
    if (v == null || v is bool || v is num || v is String) return v;
    if (v is List) return [for (final x in v) _toJsonSafe(x)];
    if (v is Map) {
      return <String, Object?>{
        for (final e in v.entries)
          if (!e.key.toString().startsWith('__gb_')) e.key.toString(): _toJsonSafe(e.value),
      };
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
          scriptMessageHandlers[name] = handler;
          final ctrl = _platformController;
          if (ctrl != null) {
            try {
              await ctrl.runJavaScript(_buildBridgeBootstrapJs());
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
        if (ctrl != null && src.isNotEmpty) {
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
  });

  final GbScriptingWebViewSession session;
  final double height;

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
    widget.session.removeListener(_onSessionChanged);
    widget.session.detachPlatformController(_platformCtrl);
    super.dispose();
  }

  void _onSessionChanged() {
    if (mounted) setState(() {});
  }

  void _initPlatformController() {
    if (!_platformReady) return;
    try {
      final ctrl = wv.WebViewController()
        ..setJavaScriptMode(wv.JavaScriptMode.unrestricted)
        ..addJavaScriptChannel(
          '__gbScriptingBridge',
          onMessageReceived: (msg) {
            unawaited(widget.session.handleIncomingBridgeJson(msg.message));
          },
        )
        ..setNavigationDelegate(
          wv.NavigationDelegate(
            onPageStarted: (u) => unawaited(widget.session.onPlatformPageStarted(u)),
            onPageFinished: (u) => unawaited(widget.session.onPlatformPageFinished(u)),
            onProgress: (p) => widget.session.onPlatformProgress(p),
            onWebResourceError: (err) => widget.session.onPlatformError(err.description),
            onNavigationRequest: (req) async {
              if (widget.session.isDisposed) {
                return wv.NavigationDecision.prevent;
              }
              if (!GbScriptingWebViewSession.isAllowedWebViewNavigationRequest(req.url)) {
                return wv.NavigationDecision.prevent;
              }
              final cb = widget.session.onNavigationAction ?? widget.session.shouldAllowRequest;
              if (cb != null) {
                try {
                  final res = await widget.session.engine.invokeCallback(cb, [
                    <String, Object?>{
                      'url': req.url,
                      'method': 'GET',
                      'headers': const <String, String>{},
                      'isMainFrame': req.isMainFrame,
                      'navigationType': 'linkActivated',
                    },
                  ]);
                  if (widget.session.isDisposed || res == false || res == 'cancel') {
                    return wv.NavigationDecision.prevent;
                  }
                } catch (_) {}
              }
              return wv.NavigationDecision.navigate;
            },
          ),
        );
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

    if (ctrl != null) {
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
