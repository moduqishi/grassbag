import 'dart:async';
import 'dart:convert';
import 'dart:ui' as ui;

import 'package:flutter/cupertino.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:webview_flutter/webview_flutter.dart';

import '../../services/native_bridge.dart';
import '../../state/app_state.dart';
import '../../theme/grassbag_glass.dart';
import '../../theme/grassbag_ios27_primitives.dart';
import '../../theme/grassbag_theme.dart';
import '../web/web_embed.dart';
import 'grassbag_sheets.dart';
import 'live_port_proxy_stub.dart' if (dart.library.io) 'live_port_proxy_io.dart';
import 'preview_webview_pane.dart' show stopWebViewSafely;

/// JS channel name used by the Live Port Preview inspector bridge.
const String livePortInspectorChannelName = 'GrassBagInspector';

/// Safely unregisters the inspector JS channel and stops the background WebView.
///
/// Swallows synchronous and asynchronous platform disposal errors so closing
/// the preview sheet or switching hosts never leaks channels or throws.
@visibleForTesting
void releaseLivePortWebViewSafely(WebViewController? ctrl) {
  if (ctrl == null) return;
  try {
    unawaited(
      ctrl
          .removeJavaScriptChannel(livePortInspectorChannelName)
          .catchError((Object _) {}),
    );
  } catch (_) {}
  stopWebViewSafely(ctrl);
}

Color _livePortPreviewCanvasColor(GrassBagTokens t) => t.bgSolid;

final RegExp _livePortNavControlChars = RegExp(r'[\x00-\x1F\x7F]');

/// Allowlist guard for WebView navigations inside the Live Port Preview sheet.
///
/// Only permits `about:blank` and `http://127.0.0.1:<proxyPort>` /
/// `http://localhost:<proxyPort>` so the unrestricted JS + `GrassBagInspector`
/// bridge cannot escape to external origins, other local ports, or dangerous
/// schemes (`javascript:`, `file:`, `data:`, `intent:`, `blob:`, etc.).
bool isAllowedLivePortNavigation(String url, {required int proxyPort}) {
  if (url.isEmpty || _livePortNavControlChars.hasMatch(url)) {
    return false;
  }
  final trimmed = url.trim();
  if (trimmed.isEmpty) {
    return false;
  }
  if (trimmed.toLowerCase() == 'about:blank') {
    return true;
  }
  if (proxyPort <= 0 || proxyPort > 65535) {
    return false;
  }
  final uri = Uri.tryParse(trimmed);
  if (uri == null ||
      !uri.hasScheme ||
      uri.scheme.toLowerCase() != 'http' ||
      !uri.hasAuthority ||
      uri.userInfo.isNotEmpty) {
    return false;
  }
  final host = uri.host.toLowerCase();
  if (host != '127.0.0.1' && host != 'localhost') {
    return false;
  }
  return uri.port == proxyPort;
}

String _decodePercentAsciiPath(String input) {
  return input.replaceAllMapped(RegExp(r'%([0-9A-Fa-f]{2})'), (m) {
    final code = int.tryParse(m.group(1)!, radix: 16);
    if (code == null) return m.group(0)!;
    return String.fromCharCode(code);
  });
}

bool _hasDotDotSegment(String pathOnly) {
  for (final seg in pathOnly.split('/')) {
    if (seg == '..') return true;
  }
  return false;
}

/// Sanitizes an optional initial route/query/fragment passed into
/// [showLivePortPreviewSheet] so navigation stays strictly same-origin on the
/// loopback reverse proxy.
///
/// Guarantees:
/// - Always starts with a single `/` (defaults to `'/'` for null, empty, or unsafe values).
/// - Rejects raw or percent-encoded ASCII control characters (CR/LF/NUL/etc.).
/// - Rejects protocol-relative (`//`, `/\`), backslash smuggling, scheme/authority injection,
///   and `..` path traversal segments (raw or percent-encoded).
String sanitizeLivePortInitialPath(String? rawPath) {
  if (rawPath == null || rawPath.isEmpty) return '/';
  if (_livePortNavControlChars.hasMatch(rawPath)) return '/';
  final trimmed = rawPath.trim();
  if (trimmed.isEmpty || !trimmed.startsWith('/')) return '/';
  final decoded = _decodePercentAsciiPath(trimmed);
  if (_livePortNavControlChars.hasMatch(decoded)) return '/';
  if (trimmed.startsWith('//') ||
      decoded.startsWith('//') ||
      trimmed.contains(r'\') ||
      decoded.contains(r'\')) {
    return '/';
  }
  final parsed = Uri.tryParse(trimmed);
  if (parsed == null || parsed.hasScheme || parsed.hasAuthority) {
    return '/';
  }
  final queryIdx = trimmed.indexOf('?');
  final fragIdx = trimmed.indexOf('#');
  final cutIdx = [
    if (queryIdx >= 0) queryIdx,
    if (fragIdx >= 0) fragIdx,
  ].fold<int>(trimmed.length, (a, b) => a < b ? a : b);
  final rawPathOnly = trimmed.substring(0, cutIdx);
  final decodedPathOnly = _decodePercentAsciiPath(rawPathOnly);
  if (_hasDotDotSegment(rawPathOnly) || _hasDotDotSegment(decodedPathOnly)) {
    return '/';
  }
  return trimmed;
}

/// Builds the loopback proxy bootstrap URI preserving a sanitized [initialPath]
/// (sub-route, query parameters, and optional hash fragment).
Uri buildLivePortBootstrapUri(String rootUrl, {String? initialPath}) {
  final baseUri = Uri.parse(rootUrl);
  final safePath = sanitizeLivePortInitialPath(initialPath);
  if (safePath == '/') {
    return baseUri;
  }
  final trimmedRoot =
      rootUrl.endsWith('/') ? rootUrl.substring(0, rootUrl.length - 1) : rootUrl;
  final candidate = Uri.tryParse('$trimmedRoot$safePath');
  if (candidate != null &&
      baseUri.hasPort &&
      isAllowedLivePortNavigation(candidate.toString(), proxyPort: baseUri.port)) {
    return candidate;
  }
  return baseUri;
}

const String _kGrassBagInspectorJs = r'''
(function() {
  if (window.__gbInspectorInstalled) return;
  window.__gbInspectorInstalled = true;
  var inspectActive = false;
  var recentErrors = [];
  var hoverBox = null;

  function post(payload) {
    try {
      if (window.GrassBagInspector && typeof window.GrassBagInspector.postMessage === 'function') {
        window.GrassBagInspector.postMessage(JSON.stringify(payload));
      }
    } catch (_) {}
  }

  function pushErr(msg) {
    var s = String(msg || '').trim();
    if (!s) return;
    if (recentErrors.length >= 12) recentErrors.shift();
    recentErrors.push(s);
    post({ type: 'console_error', message: s, total: recentErrors.length });
  }

  var origErr = console.error;
  console.error = function() {
    try {
      var parts = [];
      for (var i = 0; i < arguments.length; i++) {
        var a = arguments[i];
        parts.push(a && a.stack ? a.stack : (typeof a === 'object' ? JSON.stringify(a) : String(a)));
      }
      pushErr(parts.join(' '));
    } catch (_) {}
    if (origErr) return origErr.apply(console, arguments);
  };

  window.addEventListener('error', function(e) {
    pushErr((e && e.message ? e.message : 'Uncaught Error') + (e && e.filename ? ' @ ' + e.filename + ':' + e.lineno : ''));
  });
  window.addEventListener('unhandledrejection', function(e) {
    pushErr('UnhandledRejection: ' + (e && e.reason ? (e.reason.stack || e.reason) : 'unknown'));
  });

  function cssPath(el) {
    if (!el || el.nodeType !== 1) return '';
    if (el.id) return '#' + el.id;
    var parts = [];
    var cur = el;
    var depth = 0;
    while (cur && cur.nodeType === 1 && depth++ < 5) {
      var seg = cur.nodeName.toLowerCase();
      if (cur.id) {
        parts.unshift(seg + '#' + cur.id);
        break;
      }
      var cls = (typeof cur.className === 'string' ? cur.className.trim().split(/\s+/).slice(0, 2).join('.') : '');
      if (cls) seg += '.' + cls;
      parts.unshift(seg);
      cur = cur.parentElement;
    }
    return parts.join(' > ');
  }

  function ensureBox() {
    if (hoverBox) return hoverBox;
    hoverBox = document.createElement('div');
    hoverBox.style.cssText = 'position:fixed;pointer-events:none;z-index:2147483647;border:2px solid #10b981;background:rgba(16,185,129,0.14);border-radius:6px;display:none;transition:all 80ms ease;';
    document.documentElement.appendChild(hoverBox);
    return hoverBox;
  }

  window.__gbSetInspectMode = function(on) {
    inspectActive = !!on;
    if (!inspectActive && hoverBox) hoverBox.style.display = 'none';
    post({ type: 'inspect_state', active: inspectActive });
  };

  document.addEventListener('click', function(e) {
    if (!inspectActive) return;
    e.preventDefault();
    e.stopPropagation();
    var el = e.target;
    if (!el || el === hoverBox) return;
    var r = el.getBoundingClientRect();
    var box = ensureBox();
    box.style.left = r.left + 'px';
    box.style.top = r.top + 'px';
    box.style.width = r.width + 'px';
    box.style.height = r.height + 'px';
    box.style.display = 'block';
    var cs = window.getComputedStyle(el);
    post({
      type: 'element_picked',
      selector: cssPath(el),
      tagName: el.tagName.toLowerCase(),
      text: (el.innerText || el.textContent || '').trim().slice(0, 140),
      outerHtml: (el.outerHTML || '').slice(0, 320),
      rect: Math.round(r.width) + 'x' + Math.round(r.height) + ' @ (' + Math.round(r.left) + ',' + Math.round(r.top) + ')',
      styles: 'display:' + cs.display + '; color:' + cs.color + '; bg:' + cs.backgroundColor + '; font:' + cs.fontSize,
      errors: recentErrors.slice(-4)
    });
    window.__gbSetInspectMode(false);
  }, true);
})();
''';

/// Opens the Live `:PORT` Reverse-Proxy WebView Previewer with automatic port discovery,
/// `console.error` capture badge, and 1-tap Inspect-to-Prompt ("点选元素修 Bug")!
void showLivePortPreviewSheet(
  BuildContext context, {
  int? initialPort,
  String? initialPath,
  String? externalUrl,
}) {
  final safePath = initialPath != null ? sanitizeLivePortInitialPath(initialPath) : null;
  showGrassBagSheet<void>(
    context,
    title: 'Web 端口预览',
    subtitle: '自动发现端口 · 点选元素排查',
    icon: CupertinoIcons.globe,
    expandable: true,
    initialExpanded: true,
    wideLayout: true,
    scrollableBody: false,
    bodyBuilder: (_) => LivePortPreviewBody(
      initialPort: initialPort,
      initialPath: safePath,
      externalUrl: externalUrl,
    ),
  );
}

/// Body widget of [showLivePortPreviewSheet], exposed for widget tests.
@visibleForTesting
class LivePortPreviewBody extends ConsumerStatefulWidget {
  const LivePortPreviewBody({
    super.key,
    this.initialPort,
    this.initialPath,
    this.externalUrl,
    this.debugSkipInitialScan = false,
    this.debugInitialScanning,
    this.debugInitialActivePort,
    this.debugInitialPorts,
    this.debugInitialInspectMode = false,
    this.debugInitialLoading = false,
    this.debugInitialCapturedErrors,
    this.debugInitialProxyError,
    this.debugWebViewController,
    this.debugShowWebViewPlaceholder = false,
    this.debugPreviewContent,
  });

  final int? initialPort;
  final String? initialPath;
  final String? externalUrl;
  final bool debugSkipInitialScan;
  final bool? debugInitialScanning;
  final int? debugInitialActivePort;
  final List<Map<String, dynamic>>? debugInitialPorts;
  final bool debugInitialInspectMode;
  final bool debugInitialLoading;
  final List<String>? debugInitialCapturedErrors;
  final String? debugInitialProxyError;
  final WebViewController? debugWebViewController;
  final bool debugShowWebViewPlaceholder;
  final Widget? debugPreviewContent;

  @override
  ConsumerState<LivePortPreviewBody> createState() => _LivePortPreviewBodyState();
}

class _LivePortPreviewBodyState extends ConsumerState<LivePortPreviewBody> {
  final TextEditingController _portCtrl = TextEditingController();
  List<Map<String, dynamic>> _discoveredPorts = const [];
  LivePortLoopbackProxy? _proxy;
  int? _proxyPort;
  WebViewController? _webCtrl;
  int? _activePort;
  String _activePath = '/';
  int _openSeq = 0;
  int _scanSeq = 0;
  bool _disposed = false;
  bool _scanningPorts = true;
  bool _loadingPage = false;
  bool _inspectMode = false;
  final List<String> _capturedErrors = <String>[];
  String? _proxyError;

  @override
  void initState() {
    super.initState();
    _activePath = sanitizeLivePortInitialPath(widget.initialPath);
    if (widget.debugInitialPorts != null) {
      _discoveredPorts = widget.debugInitialPorts!;
    }
    if (widget.debugInitialScanning != null) {
      _scanningPorts = widget.debugInitialScanning!;
    }
    if (widget.debugInitialActivePort != null) {
      _activePort = widget.debugInitialActivePort;
      _portCtrl.text = '${widget.debugInitialActivePort}';
    } else if (widget.initialPort != null) {
      _portCtrl.text = '${widget.initialPort}';
    }
    _inspectMode = widget.debugInitialInspectMode;
    _loadingPage = widget.debugInitialLoading;
    if (widget.debugInitialCapturedErrors != null) {
      _capturedErrors.addAll(widget.debugInitialCapturedErrors!);
    }
    _proxyError = widget.debugInitialProxyError;
    _webCtrl = widget.debugWebViewController;
    if (!widget.debugSkipInitialScan) {
      unawaited(_scanAndConnect(preferredPort: widget.initialPort));
    }
  }

  void _disposeProxy() {
    final oldProxy = _proxy;
    _proxy = null;
    _proxyPort = null;
    if (oldProxy != null) {
      unawaited(oldProxy.dispose());
    }
  }

  void _handleHostChanged() {
    _openSeq++;
    _scanSeq++;
    _disposeProxy();
    final oldWebCtrl = _webCtrl;
    _webCtrl = null;
    releaseLivePortWebViewSafely(oldWebCtrl);
    if (!mounted || _disposed) return;
    setState(() {
      _discoveredPorts = const [];
      _activePort = null;
      _activePath = '/';
      _portCtrl.clear();
      _scanningPorts = true;
      _loadingPage = false;
      _inspectMode = false;
      _capturedErrors.clear();
      _proxyError = null;
    });
    unawaited(_scanAndConnect());
  }

  NavigationDecision _handleNavigationRequest(NavigationRequest request) {
    final url = request.url;
    if (url.trim().toLowerCase() == 'about:blank') {
      return NavigationDecision.navigate;
    }
    final proxyPort = _proxyPort;
    if (proxyPort != null && isAllowedLivePortNavigation(url, proxyPort: proxyPort)) {
      return NavigationDecision.navigate;
    }
    if (mounted && !_disposed && request.isMainFrame) {
      setState(() => _loadingPage = false);
      ref.read(appProvider.notifier).showToast(
            '已拦截非本地预览地址跳转，保护调试桥接安全',
            tone: ToastTone.warn,
          );
    }
    return NavigationDecision.prevent;
  }

  @override
  void dispose() {
    _disposed = true;
    _openSeq++;
    _scanSeq++;
    _portCtrl.dispose();
    _disposeProxy();
    final webCtrl = _webCtrl;
    _webCtrl = null;
    releaseLivePortWebViewSafely(webCtrl);
    super.dispose();
  }

  Future<void> _scanAndConnect({int? preferredPort}) async {
    final scanSeq = ++_scanSeq;
    final hostIdAtStart = ref.read(appProvider).activeHostId;
    if (mounted && !_disposed) {
      setState(() => _scanningPorts = true);
    }
    final ctrl = ref.read(appProvider.notifier);
    final ports = await ctrl.listListeningPorts();
    if (!mounted || _disposed || scanSeq != _scanSeq || ref.read(appProvider).activeHostId != hostIdAtStart) {
      return;
    }
    int? chosen = preferredPort ?? _activePort;
    if (chosen == null && ports.isNotEmpty) {
      chosen = (ports.first['port'] as num?)?.toInt();
    }
    setState(() {
      _discoveredPorts = ports;
      _scanningPorts = false;
      if (chosen != null) {
        _portCtrl.text = '$chosen';
      }
    });
    if (chosen != null) {
      final pathForChosen = chosen == widget.initialPort ? _activePath : '/';
      await _openPort(chosen, initialPath: pathForChosen);
    }
  }

  Future<void> _openPort(int port, {String? initialPath}) async {
    if (port < 1024 || port > 65535) {
      ref.read(appProvider.notifier).showToast('请输入 1024–65535 之间的开发端口号', tone: ToastTone.warn);
      return;
    }
    final targetPath = initialPath != null
        ? sanitizeLivePortInitialPath(initialPath)
        : (port == _activePort ? _activePath : '/');
    final seq = ++_openSeq;
    final hostIdAtStart = ref.read(appProvider).activeHostId;
    final client = ref.read(appProvider.notifier).liveClient;
    if (client == null) {
      _disposeProxy();
      if (!mounted || _disposed) return;
      setState(() {
        _loadingPage = false;
        _activePort = null;
        _activePath = targetPath;
        _proxyError = '当前未连接到主机';
      });
      return;
    }
    setState(() {
      _loadingPage = true;
      _proxyError = null;
      _inspectMode = false;
      _capturedErrors.clear();
      _activePort = port;
      _activePath = targetPath;
      _portCtrl.text = '$port';
    });
    _disposeProxy();
    final nextProxy = await startLivePortLoopbackProxy(
      client: client,
      targetPort: port,
      inspectorScript: _kGrassBagInspectorJs,
    );
    if (seq != _openSeq || !mounted || _disposed || ref.read(appProvider).activeHostId != hostIdAtStart) {
      if (nextProxy != null) {
        unawaited(nextProxy.dispose());
      }
      return;
    }
    if (nextProxy == null) {
      setState(() {
        _loadingPage = false;
        _proxyError = '当前平台暂不支持本地回环 WebView 预览代理';
      });
      return;
    }
    _disposeProxy();
    _proxy = nextProxy;
    final parsedRoot = Uri.tryParse(nextProxy.rootUrl);
    _proxyPort = (parsedRoot != null && parsedRoot.hasPort) ? parsedRoot.port : null;
    if (WebViewPlatform.instance == null) {
      _disposeProxy();
      setState(() {
        _loadingPage = false;
        _proxyError = '当前运行环境未挂载原生 WebView 组件';
      });
      return;
    }
    final tokens = GrassBagTokens.of(context);
    final wCtrl = _webCtrl ??
        (WebViewController()
          ..setBackgroundColor(_livePortPreviewCanvasColor(tokens))
          ..setJavaScriptMode(JavaScriptMode.unrestricted)
          ..addJavaScriptChannel(
            livePortInspectorChannelName,
            onMessageReceived: (JavaScriptMessage msg) => _handleInspectorMessage(msg.message),
          )
          ..setNavigationDelegate(
            NavigationDelegate(
              onNavigationRequest: _handleNavigationRequest,
              onPageFinished: (_) {
                if (mounted && !_disposed) setState(() => _loadingPage = false);
              },
              onWebResourceError: (_) {
                if (mounted && !_disposed) setState(() => _loadingPage = false);
              },
            ),
          ));
    _webCtrl = wCtrl;
    await wCtrl.loadRequest(
      buildLivePortBootstrapUri(nextProxy.rootUrl, initialPath: targetPath),
    );
  }

  String? _resolveExternalBrowserUrl() {
    final port = _activePort ?? int.tryParse(_portCtrl.text.trim()) ?? widget.initialPort;
    if (port == null || port < 1 || port > 65535) return null;
    final rawExt = widget.externalUrl?.trim();
    if (rawExt != null && rawExt.isNotEmpty && port == widget.initialPort) {
      final parsed = Uri.tryParse(rawExt);
      if (parsed != null &&
          (parsed.scheme == 'http' || parsed.scheme == 'https') &&
          parsed.hasAuthority &&
          parsed.userInfo.isEmpty &&
          parsed.hasPort &&
          parsed.port == port) {
        return rawExt;
      }
    }
    final path = sanitizeLivePortInitialPath(_activePath);
    return 'http://localhost:$port$path';
  }

  void _openInExternalBrowser() {
    final url = _resolveExternalBrowserUrl();
    if (url == null) return;
    if (!openUrlInNewTab(url)) {
      if (GrassBagNativeBridge.instance.hasNativeChannel) {
        GrassBagNativeBridge.instance.openExternalUrl(url);
      } else {
        Clipboard.setData(ClipboardData(text: url));
        ref.read(appProvider.notifier).showToast('已复制链接');
      }
    }
  }

  void _handleInspectorMessage(String raw) {
    if (!mounted) return;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return;
      final type = decoded['type']?.toString() ?? '';
      if (type == 'console_error') {
        final msg = decoded['message']?.toString().trim() ?? '';
        if (msg.isNotEmpty) {
          setState(() {
            if (_capturedErrors.length >= 20) _capturedErrors.removeAt(0);
            _capturedErrors.add(msg);
          });
        }
      } else if (type == 'inspect_state') {
        setState(() => _inspectMode = decoded['active'] == true);
      } else if (type == 'element_picked') {
        setState(() => _inspectMode = false);
        final selector = decoded['selector']?.toString() ?? '';
        final rect = decoded['rect']?.toString() ?? '';
        final styles = decoded['styles']?.toString() ?? '';
        final outer = decoded['outerHtml']?.toString() ?? '';
        final errs = (decoded['errors'] is List)
            ? (decoded['errors'] as List).map((e) => e.toString()).toList()
            : _capturedErrors;
        final buf = StringBuffer()
          ..writeln('[Web 预览元素诊断 · :${_activePort ?? ''}]')
          ..writeln('选择器: `$selector` ($rect)')
          ..writeln('计算样式: `$styles`');
        if (outer.isNotEmpty) {
          buf.writeln('DOM 片段:\n```html\n$outer\n```');
        }
        if (errs.isNotEmpty) {
          buf.writeln('近期 Console 报错:\n```text\n${errs.join('\n')}\n```');
        }
        ref.read(appProvider.notifier).insertComposerQuote(
              buf.toString().trim(),
              sourceLabel: 'Web 预览 :${_activePort ?? ''} · $selector',
            );
        HapticFeedback.mediumImpact();
        if (MediaQuery.sizeOf(context).width < 680 && Navigator.of(context).canPop()) {
          Navigator.of(context).pop();
        }
      }
    } catch (_) {}
  }

  void _toggleInspectMode() {
    final next = !_inspectMode;
    setState(() => _inspectMode = next);
    _webCtrl?.runJavaScript('window.__gbSetInspectMode && window.__gbSetInspectMode($next);');
    if (next) {
      ref.read(appProvider.notifier).showToast('在下方网页点选要调整的元素', tone: ToastTone.info);
    }
  }

  void _sendConsoleErrorsToChat() {
    if (_capturedErrors.isEmpty) return;
    final snippet = '```text\n${_capturedErrors.join('\n')}\n```';
    ref.read(appProvider.notifier).insertComposerQuote(
          snippet,
          sourceLabel: 'Web 预览 Console 报错 (:${_activePort ?? ''})',
        );
    if (MediaQuery.sizeOf(context).width < 680 && Navigator.of(context).canPop()) {
      Navigator.of(context).pop();
    }
  }

  Widget _buildToolbar(
    BuildContext context, {
    required GrassBagTokens t,
    required GrassBagGlassTier tier,
  }) {
    final ambientTier = resolveAmbientGlassTier(context);
    final isSolid = ambientTier == GrassBagGlassTier.solid;
    final highContrast = MediaQuery.highContrastOf(context);
    final isOpaqueTier = isSolid || highContrast;
    final showRefresh = _webCtrl != null && _activePort != null;
    final accent = t.isDark ? t.primaryHi : t.primary;
    final barTint = isOpaqueTier ? t.cardSolid : t.fill1;

    return LayoutBuilder(
      builder: (ctx, constraints) {
        final compact = constraints.maxWidth < 420;
        final controlHeight = compact ? 38.0 : 40.0;
        final useCompactScanIcon = compact && showRefresh;

        void submitPort() {
          final p = int.tryParse(_portCtrl.text.trim());
          if (p != null) unawaited(_openPort(p));
        }

        // Single-layer Safari-style unified address capsule (zero nested field border!).
        final addressCapsule = _LivePortControlSurface(
          key: const ValueKey('live-port-toolbar'),
          isCircle: false,
          innerWell: true,
          highContrast: highContrast,
          tintColor: barTint,
          height: controlHeight,
          padding: const EdgeInsets.fromLTRB(12, 0, 5, 0),
          tokens: t,
          child: Row(
            children: [
              Icon(
                CupertinoIcons.globe,
                size: 14,
                color: t.text3,
              ),
              const SizedBox(width: 6),
              if (!compact)
                Text(
                  'localhost:',
                  style: TextStyle(
                    fontFamily: 'monospace',
                    fontSize: 12.6,
                    fontWeight: FontWeight.w500,
                    letterSpacing: -0.2,
                    color: t.text3,
                  ),
                )
              else
                Text(
                  ':',
                  style: TextStyle(
                    fontFamily: 'monospace',
                    fontSize: 13.5,
                    fontWeight: FontWeight.w600,
                    color: accent,
                  ),
                ),
              const SizedBox(width: 2),
              Expanded(
                child: CupertinoTextField(
                  controller: _portCtrl,
                  placeholder: '5173',
                  keyboardType: TextInputType.number,
                  textInputAction: TextInputAction.go,
                  maxLines: 1,
                  padding: const EdgeInsets.symmetric(vertical: 8),
                  decoration: null,
                  style: TextStyle(
                    fontFamily: 'monospace',
                    fontSize: compact ? 13.5 : 13.2,
                    fontWeight: FontWeight.w600,
                    letterSpacing: 0.1,
                    color: t.text,
                    fontFeatures: const [ui.FontFeature.tabularFigures()],
                  ),
                  placeholderStyle: TextStyle(
                    fontFamily: 'monospace',
                    fontSize: compact ? 13.2 : 13.0,
                    fontWeight: FontWeight.w500,
                    color: t.text3.withValues(alpha: 0.72),
                  ),
                  cursorColor: accent,
                  onSubmitted: (v) {
                    final p = int.tryParse(v.trim());
                    if (p != null) unawaited(_openPort(p));
                  },
                ),
              ),
              const SizedBox(width: 6),
              _AddressConnectButton(
                compact: compact,
                accent: accent,
                isOpaqueTier: isOpaqueTier,
                highContrast: highContrast,
                tokens: t,
                onTap: submitPort,
              ),
            ],
          ),
        );

        final scanBtn = useCompactScanIcon
            ? _ToolbarGlassIconButton(
                tooltip: _scanningPorts ? '正在扫描活跃端口' : '嗅探活跃端口',
                size: controlHeight,
                onTap: _scanningPorts ? null : () => unawaited(_scanAndConnect()),
                child: _scanningPorts
                    ? GrassBagActivityIndicator(radius: 6.5, color: accent)
                    : Icon(
                        CupertinoIcons.antenna_radiowaves_left_right,
                        size: 16,
                        color: t.text,
                      ),
              )
            : _ToolbarGlassCapsuleButton(
                label: _scanningPorts ? '扫描…' : '嗅探',
                icon: CupertinoIcons.antenna_radiowaves_left_right,
                height: controlHeight,
                onTap: _scanningPorts ? null : () => unawaited(_scanAndConnect()),
              );

        final refreshBtn = showRefresh
            ? (compact
                ? _ToolbarGlassIconButton(
                    tooltip: '刷新预览',
                    size: controlHeight,
                    onTap: () {
                      setState(() => _loadingPage = true);
                      _webCtrl?.reload();
                    },
                    child: Icon(
                      CupertinoIcons.refresh,
                      size: 16,
                      color: t.text,
                    ),
                  )
                : _ToolbarGlassCapsuleButton(
                    label: '刷新',
                    icon: CupertinoIcons.refresh,
                    height: controlHeight,
                    onTap: () {
                      setState(() => _loadingPage = true);
                      _webCtrl?.reload();
                    },
                  ))
            : null;

        return Row(
          children: [
            Expanded(child: addressCapsule),
            const SizedBox(width: 8),
            scanBtn,
            if (refreshBtn != null) ...[
              const SizedBox(width: 8),
              refreshBtn,
            ],
          ],
        );
      },
    );
  }

  Widget _buildPortRail(
    BuildContext context, {
    required GrassBagTokens t,
    required bool isOpaqueTier,
    required bool highContrast,
  }) {
    final accent = t.isDark ? t.primaryHi : t.primary;
    return GrassBagSmoothDisclosure(
      expanded: _discoveredPorts.isNotEmpty,
      fade: false,
      child: Padding(
        padding: const EdgeInsets.only(top: 10),
        child: GrassBagEdgeFadeMask(
          fadeStart: false,
          fadeEnd: _discoveredPorts.length > 2,
          fadeWidth: 18,
          child: SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            physics: const BouncingScrollPhysics(),
            child: Row(
              children: [
                for (final item in _discoveredPorts) ...[
                  () {
                    final p = (item['port'] as num?)?.toInt() ?? 0;
                    final hint = item['frameworkHint']?.toString() ?? 'Dev';
                    final selected = _activePort == p;
                    return Padding(
                      padding: const EdgeInsets.only(right: 7),
                      child: _PortRailPill(
                        label: ':$p · $hint',
                        selected: selected,
                        accent: accent,
                        isOpaqueTier: isOpaqueTier,
                        highContrast: highContrast,
                        tokens: t,
                        onTap: () => unawaited(_openPort(p)),
                      ),
                    );
                  }(),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildFramelessState(
    BuildContext context, {
    required GrassBagTokens t,
    required Widget badge,
    required String title,
    String? subtitle,
    Color? titleColor,
  }) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 28, vertical: 32),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            badge,
            const SizedBox(height: 16),
            Text(
              title,
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: 16,
                fontWeight: FontWeight.w600,
                letterSpacing: -0.25,
                color: titleColor ?? t.text,
              ),
            ),
            if (subtitle != null && subtitle.isNotEmpty) ...[
              const SizedBox(height: 6),
              ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 256),
                child: Text(
                  subtitle,
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    fontSize: 12.6,
                    height: 1.44,
                    color: t.text3,
                  ),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildPreviewContainer(
    BuildContext context, {
    required GrassBagTokens t,
  }) {
    final ambientTier = resolveAmbientGlassTier(context);
    final isSolid = ambientTier == GrassBagGlassTier.solid;
    final highContrast = MediaQuery.highContrastOf(context);
    final isOpaqueTier = isSolid || highContrast;
    final accent = t.isDark ? t.primaryHi : t.primary;
    final neutralSurfaceTint = isOpaqueTier
        ? t.bgSolid
        : t.bgSolid.withValues(alpha: t.isDark ? 0.78 : 0.72);
    final inspectActive = _inspectMode && _activePort != null;
    // Full-bleed Safari-style hairline divider separating header chrome from
    // the edge-to-edge web canvas — zero left/right/bottom perimeter border!
    final dividerColor = highContrast
        ? t.sepStrong.withValues(alpha: t.isDark ? 0.65 : 0.55)
        : t.sep;

    final Widget content;
    if (_proxyError != null) {
      final externalUrl = _resolveExternalBrowserUrl();
      content = Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            GrassBagFramelessEmptyState(
              icon: CupertinoIcons.exclamationmark_triangle,
              title: _proxyError!,
              accentColor: t.warn,
            ),
            if (externalUrl != null) ...[
              const SizedBox(height: 12),
              _ToolbarGlassCapsuleButton(
                label: '用外部浏览器打开',
                icon: CupertinoIcons.arrow_up_right_square,
                height: 36,
                onTap: _openInExternalBrowser,
              ),
            ],
          ],
        ),
      );
    } else if (_activePort == null) {
      content = _scanningPorts
          ? _buildFramelessState(
              context,
              t: t,
              badge: GrassBagFrostedIconBadge(
                accent: accent,
                size: 64,
                borderRadius: 20,
                child: GrassBagActivityIndicator(radius: 11, color: accent),
              ),
              title: '正在嗅探活跃开发端口…',
              subtitle: '正在自动扫描 localhost 服务\n发现可用端口后将即刻连接',
            )
          : GrassBagFramelessEmptyState(
              icon: CupertinoIcons.globe,
              title: '暂未检测到运行中的 Web 服务',
              subtitle: '启动服务后轻点上方嗅探\n或在地址栏输入端口连接',
              accentColor: accent,
            );
    } else {
      final hasBottomBar = _activePort != null && _webCtrl != null;
      content = Stack(
        fit: StackFit.expand,
        children: [
          if (_webCtrl != null && !widget.debugShowWebViewPlaceholder)
            WebViewWidget(controller: _webCtrl!)
          else if (_webCtrl != null && widget.debugShowWebViewPlaceholder)
            ColoredBox(
              color: _livePortPreviewCanvasColor(t),
              child: widget.debugPreviewContent ??
                  _buildFramelessState(
                    context,
                    t: t,
                    badge: GrassBagFrostedIconBadge(
                      icon: CupertinoIcons.globe,
                      accent: accent,
                      size: 60,
                      borderRadius: 19,
                      iconSize: 26,
                    ),
                    title: '已连接预览 :$_activePort',
                    subtitle: 'http://127.0.0.1:$_activePort${_activePath == '/' ? '' : _activePath}',
                  ),
            ),
          if (_loadingPage)
            Positioned(
              top: 0,
              left: 0,
              right: 0,
              child: _SafariLoadingBar(
                key: const ValueKey('live-port-loading-bar'),
                color: accent,
                trackColor: t.fill1,
              ),
            ),
          if (inspectActive)
            Positioned(
              top: 10,
              left: 14,
              right: 14,
              child: Center(
                child: _FloatingGlassSurface(
                  key: const ValueKey('live-port-inspect-pill'),
                  isOpaqueTier: isOpaqueTier,
                  highContrast: highContrast,
                  frosted: ambientTier == GrassBagGlassTier.frosted,
                  tokens: t,
                  blurSigma: 16,
                  padding: const EdgeInsets.fromLTRB(11, 5.5, 6, 5.5),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Container(
                        key: const ValueKey('live-port-inspect-dot'),
                        width: 6.5,
                        height: 6.5,
                        decoration: BoxDecoration(
                          color: t.ok,
                          shape: BoxShape.circle,
                        ),
                      ),
                      const SizedBox(width: 7),
                      Flexible(
                        child: Text(
                          '点选模式已开启 · 点击元素排查',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 11.4,
                            fontWeight: FontWeight.w600,
                            letterSpacing: -0.1,
                            color: t.text,
                          ),
                        ),
                      ),
                      const SizedBox(width: 6),
                      Semantics(
                        button: true,
                        label: '退出点选',
                        child: GestureDetector(
                          behavior: HitTestBehavior.opaque,
                          onTap: _toggleInspectMode,
                          child: Container(
                            width: 18,
                            height: 18,
                            alignment: Alignment.center,
                            decoration: BoxDecoration(
                              color: isOpaqueTier
                                  ? Color.alphaBlend(t.fill1, t.cardSolid)
                                  : t.fill1,
                              shape: BoxShape.circle,
                            ),
                            child: Icon(
                              CupertinoIcons.xmark,
                              size: 9.5,
                              color: t.text2,
                            ),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          if (hasBottomBar)
            Positioned(
              left: 16,
              right: 16,
              bottom: 18,
              child: Center(
                child: _FloatingGlassSurface(
                  key: const ValueKey('live-port-bottom-bar'),
                  isOpaqueTier: isOpaqueTier,
                  highContrast: highContrast,
                  frosted: ambientTier == GrassBagGlassTier.frosted,
                  tokens: t,
                  blurSigma: 20,
                  padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 4),
                  child: SingleChildScrollView(
                    scrollDirection: Axis.horizontal,
                    physics: const ClampingScrollPhysics(),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        _BottomBarAction(
                          key: const ValueKey('live-port-inspect-action'),
                          icon: CupertinoIcons.scope,
                          label: inspectActive ? '退出点选' : '点选元素',
                          iconColor: inspectActive ? t.ok : accent,
                          active: inspectActive,
                          activeTint: isOpaqueTier
                              ? Color.alphaBlend(t.fill1, t.cardSolid)
                              : t.ok.withValues(alpha: t.isDark ? 0.20 : 0.14),
                          tokens: t,
                          onTap: _toggleInspectMode,
                        ),
                        if (_capturedErrors.isNotEmpty) ...[
                          Container(
                            width: 0.7,
                            height: 18,
                            margin: const EdgeInsets.symmetric(horizontal: 4),
                            color: highContrast ? t.sepStrong : t.sep,
                          ),
                          _BottomBarAction(
                            key: const ValueKey('live-port-errors-action'),
                            icon: CupertinoIcons.exclamationmark_circle_fill,
                            label: '报错',
                            iconColor: t.err,
                            badgeText: '${_capturedErrors.length}',
                            badgeBg: t.errSoft,
                            badgeFg: t.err,
                            tokens: t,
                            onTap: _sendConsoleErrorsToChat,
                          ),
                        ],
                        Container(
                          width: 0.7,
                          height: 18,
                          margin: const EdgeInsets.symmetric(horizontal: 4),
                          color: highContrast ? t.sepStrong : t.sep,
                        ),
                        _BottomBarAction(
                          key: const ValueKey('live-port-external-open-action'),
                          icon: CupertinoIcons.arrow_up_right_square,
                          label: '外部打开',
                          semanticsLabel: '用外部浏览器打开',
                          iconColor: t.text2,
                          tokens: t,
                          onTap: _openInExternalBrowser,
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
        ],
      );
    }

    // Full-bleed edge-to-edge canvas with a single 0.5px top hairline divider.
    // Constant DecoratedBox/ClipRect tree depth ensures WebViewWidget never remounts.
    return DecoratedBox(
      key: const ValueKey('live-port-preview-frame'),
      decoration: BoxDecoration(color: neutralSurfaceTint),
      child: Stack(
        fit: StackFit.expand,
        children: [
          ClipRect(child: content),
          Positioned(
            top: 0,
            left: 0,
            right: 0,
            child: IgnorePointer(
              child: Container(
                key: const ValueKey('live-port-top-divider'),
                height: 0.5,
                color: dividerColor,
              ),
            ),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    ref.listen<String>(appProvider.select((s) => s.activeHostId), (prev, next) {
      if (prev != null && prev != next) {
        _handleHostChanged();
      }
    });
    final t = GrassBagTokens.of(context);
    final tier = ref.watch(appProvider.select((s) => s.glassTier));
    final ambientTier = resolveAmbientGlassTier(context);
    final isSolid = ambientTier == GrassBagGlassTier.solid;
    final highContrast = MediaQuery.highContrastOf(context);
    final isOpaqueTier = isSolid || highContrast;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 0, 12, 10),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              _buildToolbar(context, t: t, tier: tier),
              _buildPortRail(
                context,
                t: t,
                isOpaqueTier: isOpaqueTier,
                highContrast: highContrast,
              ),
            ],
          ),
        ),
        Expanded(
          child: _buildPreviewContainer(context, t: t),
        ),
      ],
    );
  }
}

class _AddressConnectButton extends StatelessWidget {
  const _AddressConnectButton({
    required this.compact,
    required this.accent,
    required this.isOpaqueTier,
    required this.highContrast,
    required this.tokens,
    required this.onTap,
  });

  final bool compact;
  final Color accent;
  final bool isOpaqueTier;
  final bool highContrast;
  final GrassBagTokens tokens;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final bg = isOpaqueTier
        ? Color.alphaBlend(tokens.fill1, tokens.cardSolid)
        : accent.withValues(alpha: tokens.isDark ? 0.16 : 0.11);
    final border = highContrast
        ? BorderSide(color: tokens.sepStrong, width: 0.85)
        : BorderSide.none;
    return Semantics(
      button: true,
      label: '连接',
      child: GrassBagSpringTap(
        onTap: onTap,
        pressedScale: 0.92,
        borderRadius: 999,
        enablePointerGlow: false,
        haptic: true,
        minHitHeight: 28,
        child: Container(
          height: 28,
          padding: EdgeInsets.symmetric(horizontal: compact ? 9 : 11),
          decoration: ShapeDecoration(
            color: bg,
            shape: StadiumBorder(side: border),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                '连接',
                style: TextStyle(
                  fontSize: 11.4,
                  fontWeight: FontWeight.w600,
                  letterSpacing: -0.1,
                  color: accent,
                ),
              ),
              const SizedBox(width: 3),
              Icon(
                CupertinoIcons.arrow_right,
                size: 11,
                color: accent,
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _ToolbarGlassCapsuleButton extends StatelessWidget {
  const _ToolbarGlassCapsuleButton({
    required this.label,
    required this.icon,
    required this.height,
    required this.onTap,
  });

  final String label;
  final IconData icon;
  final double height;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final ambientTier = resolveAmbientGlassTier(context);
    final isSolid = ambientTier == GrassBagGlassTier.solid;
    final highContrast = MediaQuery.highContrastOf(context);
    final isOpaqueTier = isSolid || highContrast;
    final active = onTap != null;
    final tint = isOpaqueTier
        ? (active ? Color.alphaBlend(t.fill1, t.cardSolid) : t.cardSolid)
        : t.fill1;
    final surface = _LivePortControlSurface(
      isCircle: false,
      innerWell: true,
      interactive: active,
      highContrast: highContrast,
      height: height,
      padding: const EdgeInsets.symmetric(horizontal: 13),
      alignment: Alignment.center,
      tintColor: tint,
      tokens: t,
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 14, color: active ? t.text2 : t.text3),
          const SizedBox(width: 5),
          Text(
            label,
            style: TextStyle(
              fontSize: 12.2,
              fontWeight: FontWeight.w600,
              letterSpacing: -0.1,
              color: active ? t.text : t.text3,
            ),
          ),
        ],
      ),
    );
    return Semantics(
      button: true,
      enabled: active,
      label: label,
      child: active
          ? GrassBagSpringTap(
              onTap: onTap!,
              pressedScale: 0.94,
              borderRadius: 999,
              enablePointerGlow: false,
              haptic: true,
              minHitHeight: height,
              child: surface,
            )
          : surface,
    );
  }
}

class _PortRailPill extends StatelessWidget {
  const _PortRailPill({
    required this.label,
    required this.selected,
    required this.accent,
    required this.isOpaqueTier,
    required this.highContrast,
    required this.tokens,
    required this.onTap,
  });

  final String label;
  final bool selected;
  final Color accent;
  final bool isOpaqueTier;
  final bool highContrast;
  final GrassBagTokens tokens;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final tint = selected
        ? (isOpaqueTier
            ? tokens.cardSolid
            : tokens.cardSolid.withValues(alpha: tokens.isDark ? 0.92 : 0.96))
        : (isOpaqueTier ? tokens.cardSolid : tokens.fill1);
    return Semantics(
      button: true,
      selected: selected,
      label: label,
      child: GrassBagSpringTap(
        onTap: onTap,
        pressedScale: 0.94,
        borderRadius: 999,
        enablePointerGlow: false,
        haptic: true,
        minHitHeight: 28,
        child: _LivePortControlSurface(
          isCircle: false,
          innerWell: !selected,
          highContrast: highContrast,
          tintColor: tint,
          tokens: tokens,
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (selected) ...[
                Container(
                  width: 5.5,
                  height: 5.5,
                  decoration: BoxDecoration(
                    color: highContrast ? accent : tokens.ok,
                    shape: BoxShape.circle,
                  ),
                ),
                const SizedBox(width: 5.5),
              ],
              Text(
                label,
                style: TextStyle(
                  fontSize: 11.2,
                  fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
                  letterSpacing: -0.05,
                  color: selected ? tokens.text : tokens.text2,
                  fontFeatures: const [ui.FontFeature.tabularFigures()],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Ultra-fine Safari-style top-edge progress hairline that never overlaps page content.
class _SafariLoadingBar extends StatefulWidget {
  const _SafariLoadingBar({
    super.key,
    required this.color,
    required this.trackColor,
  });

  final Color color;
  final Color trackColor;

  @override
  State<_SafariLoadingBar> createState() => _SafariLoadingBarState();
}

class _SafariLoadingBarState extends State<_SafariLoadingBar>
    with SingleTickerProviderStateMixin {
  late final AnimationController _ctrl;

  @override
  void initState() {
    super.initState();
    _ctrl = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 1400),
    );
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (GrassBagMotion.reduceMotion(context)) {
      _ctrl.stop();
      _ctrl.value = 0.68;
    } else if (!_ctrl.isAnimating) {
      _ctrl.repeat();
    }
  }

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final reduceMotion = GrassBagMotion.reduceMotion(context);
    return SizedBox(
      height: 2.5,
      child: ColoredBox(
        color: widget.trackColor,
        child: reduceMotion
            ? FractionallySizedBox(
                alignment: Alignment.centerLeft,
                widthFactor: 0.68,
                child: ColoredBox(color: widget.color),
              )
            : AnimatedBuilder(
                animation: _ctrl,
                builder: (_, __) {
                  final v = _ctrl.value;
                  final start = (v - 0.36).clamp(0.0, 1.0);
                  final end = v.clamp(0.0, 1.0);
                  return LayoutBuilder(
                    builder: (_, c) => Stack(
                      children: [
                        Positioned(
                          left: c.maxWidth * start,
                          width: (c.maxWidth * (end - start)).clamp(24.0, c.maxWidth),
                          top: 0,
                          bottom: 0,
                          child: DecoratedBox(
                            decoration: BoxDecoration(
                              borderRadius: BorderRadius.circular(999),
                              gradient: LinearGradient(
                                colors: [
                                  widget.color.withValues(alpha: 0.15),
                                  widget.color,
                                  widget.color.withValues(alpha: 0.85),
                                ],
                              ),
                            ),
                          ),
                        ),
                      ],
                    ),
                  );
                },
              ),
      ),
    );
  }
}

/// Real frosted floating Liquid Glass capsule hovering over the live preview webpage.
/// Drops BackdropFilter completely on opaque/high-contrast tiers.
class _FloatingGlassSurface extends StatelessWidget {
  const _FloatingGlassSurface({
    super.key,
    required this.isOpaqueTier,
    required this.highContrast,
    required this.frosted,
    required this.tokens,
    required this.padding,
    required this.child,
    this.blurSigma = 18.0,
  });

  final bool isOpaqueTier;
  final bool highContrast;
  final bool frosted;
  final GrassBagTokens tokens;
  final EdgeInsetsGeometry padding;
  final Widget child;
  final double blurSigma;

  @override
  Widget build(BuildContext context) {
    final tint = isOpaqueTier
        ? tokens.cardSolid
        : tokens.cardSolid.withValues(
            alpha: tokens.isDark
                ? (frosted ? 0.78 : 0.62)
                : (frosted ? 0.84 : 0.72),
          );
    final surface = _LivePortControlSurface(
      isCircle: false,
      innerWell: true,
      highContrast: highContrast,
      tintColor: tint,
      tokens: tokens,
      padding: padding,
      child: child,
    );
    if (isOpaqueTier) {
      return surface;
    }
    return ClipRRect(
      borderRadius: BorderRadius.circular(999),
      child: BackdropFilter(
        filter: ui.ImageFilter.blur(sigmaX: blurSigma, sigmaY: blurSigma),
        child: surface,
      ),
    );
  }
}

class _BottomBarAction extends StatelessWidget {
  const _BottomBarAction({
    super.key,
    required this.icon,
    required this.label,
    required this.iconColor,
    required this.tokens,
    required this.onTap,
    this.semanticsLabel,
    this.active = false,
    this.activeTint,
    this.badgeText,
    this.badgeBg,
    this.badgeFg,
  });

  final IconData icon;
  final String label;
  final String? semanticsLabel;
  final Color iconColor;
  final GrassBagTokens tokens;
  final VoidCallback onTap;
  final bool active;
  final Color? activeTint;
  final String? badgeText;
  final Color? badgeBg;
  final Color? badgeFg;

  @override
  Widget build(BuildContext context) {
    final resolvedSemantics = semanticsLabel ?? (badgeText != null ? '$label $badgeText' : label);
    return Semantics(
      button: true,
      excludeSemantics: semanticsLabel != null,
      label: resolvedSemantics,
      child: GrassBagSpringTap(
        onTap: onTap,
        pressedScale: 0.94,
        borderRadius: 999,
        enablePointerGlow: false,
        haptic: true,
        minHitHeight: 36,
        child: Container(
          height: 36,
          padding: const EdgeInsets.symmetric(horizontal: 12),
          decoration: ShapeDecoration(
            color: active ? activeTint : null,
            shape: const StadiumBorder(),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(icon, size: 15, color: iconColor),
              const SizedBox(width: 6),
              Text(
                label,
                style: TextStyle(
                  fontSize: 12.6,
                  fontWeight: FontWeight.w600,
                  letterSpacing: -0.15,
                  color: tokens.text,
                ),
              ),
              if (badgeText != null) ...[
                const SizedBox(width: 6),
                Container(
                  constraints: const BoxConstraints(minWidth: 18, minHeight: 18),
                  padding: const EdgeInsets.symmetric(horizontal: 5),
                  alignment: Alignment.center,
                  decoration: ShapeDecoration(
                    color: badgeBg,
                    shape: const StadiumBorder(),
                  ),
                  child: Text(
                    badgeText!,
                    style: TextStyle(
                      fontSize: 10.6,
                      fontWeight: FontWeight.w700,
                      color: badgeFg,
                      fontFeatures: const [ui.FontFeature.tabularFigures()],
                    ),
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

class _ToolbarGlassIconButton extends StatelessWidget {
  const _ToolbarGlassIconButton({
    required this.tooltip,
    required this.size,
    required this.onTap,
    required this.child,
  });

  final String tooltip;
  final double size;
  final VoidCallback? onTap;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final ambientTier = resolveAmbientGlassTier(context);
    final isSolid = ambientTier == GrassBagGlassTier.solid;
    final highContrast = MediaQuery.highContrastOf(context);
    final isOpaqueTier = isSolid || highContrast;
    final active = onTap != null;
    final tint = isOpaqueTier
        ? (active ? Color.alphaBlend(t.fill1, t.cardSolid) : t.cardSolid)
        : (active ? t.fill1 : t.fill1.withValues(alpha: t.fill1.a * 0.6));
    final badge = _LivePortControlSurface(
      isCircle: true,
      innerWell: true,
      interactive: active,
      highContrast: highContrast,
      width: size,
      height: size,
      alignment: Alignment.center,
      tintColor: tint,
      tokens: t,
      child: child,
    );
    return Semantics(
      button: true,
      enabled: active,
      label: tooltip,
      child: active
          ? GrassBagSpringTap(
              onTap: onTap!,
              pressedScale: 0.90,
              isCircle: true,
              enablePointerGlow: false,
              haptic: true,
              minHitWidth: size,
              minHitHeight: size,
              child: badge,
            )
          : badge,
    );
  }
}

/// Restrained capsule/circle surface: uses [GrassBagFresnelGlassSurface] on
/// Liquid/Frosted/Solid tiers and a crisp 0.85px `sepStrong` hairline on
/// High Contrast so interactive controls stay legible without heavy borders.
class _LivePortControlSurface extends StatelessWidget {
  const _LivePortControlSurface({
    super.key,
    required this.isCircle,
    required this.innerWell,
    required this.highContrast,
    required this.tintColor,
    required this.tokens,
    required this.child,
    this.interactive = false,
    this.padding,
    this.width,
    this.height,
    this.alignment,
  });

  final bool isCircle;
  final bool innerWell;
  final bool highContrast;
  final Color tintColor;
  final GrassBagTokens tokens;
  final Widget child;
  final bool interactive;
  final EdgeInsetsGeometry? padding;
  final double? width;
  final double? height;
  final AlignmentGeometry? alignment;

  @override
  Widget build(BuildContext context) {
    if (!highContrast) {
      return GrassBagFresnelGlassSurface(
        isPill: !isCircle,
        isCircle: isCircle,
        innerWell: innerWell,
        interactive: interactive,
        paintTopSheen: false,
        width: width,
        height: height,
        alignment: alignment,
        padding: padding,
        tintColor: tintColor,
        child: child,
      );
    }
    final side = BorderSide(color: tokens.sepStrong, width: 0.85);
    return DecoratedBox(
      decoration: ShapeDecoration(
        color: tintColor,
        shape: isCircle ? CircleBorder(side: side) : StadiumBorder(side: side),
      ),
      child: CustomPaint(
        child: Container(
          width: width,
          height: height,
          padding: padding,
          alignment: alignment,
          child: child,
        ),
      ),
    );
  }
}
