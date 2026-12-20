import 'dart:async';
import 'dart:convert';

import 'package:flutter/cupertino.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:webview_flutter/webview_flutter.dart';

import '../../state/app_state.dart';
import '../../theme/grassbag_glass.dart';
import '../../theme/grassbag_ios27_primitives.dart';
import '../../theme/grassbag_theme.dart';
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
}) {
  showGrassBagSheet<void>(
    context,
    title: 'Web 端口预览',
    subtitle: '自动发现端口 · 点选元素排查',
    icon: CupertinoIcons.globe,
    expandable: true,
    initialExpanded: true,
    wideLayout: true,
    scrollableBody: false,
    bodyBuilder: (_) => LivePortPreviewBody(initialPort: initialPort),
  );
}

/// Body widget of [showLivePortPreviewSheet], exposed for widget tests.
@visibleForTesting
class LivePortPreviewBody extends ConsumerStatefulWidget {
  const LivePortPreviewBody({
    super.key,
    this.initialPort,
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
  });

  final int? initialPort;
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
      await _openPort(chosen);
    }
  }

  Future<void> _openPort(int port) async {
    if (port < 1024 || port > 65535) {
      ref.read(appProvider.notifier).showToast('请输入 1024–65535 之间的开发端口号', tone: ToastTone.warn);
      return;
    }
    final seq = ++_openSeq;
    final hostIdAtStart = ref.read(appProvider).activeHostId;
    final client = ref.read(appProvider.notifier).liveClient;
    if (client == null) {
      _disposeProxy();
      if (!mounted || _disposed) return;
      setState(() {
        _loadingPage = false;
        _activePort = null;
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
    await wCtrl.loadRequest(Uri.parse(nextProxy.rootUrl));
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
    final effectiveTier = isOpaqueTier ? GrassBagGlassTier.solid : tier;
    final showRefresh = _webCtrl != null && _activePort != null;
    final toolbarTint = isOpaqueTier ? t.cardSolid : t.fill1;

    return LayoutBuilder(
      builder: (ctx, constraints) {
        final compact = constraints.maxWidth < 380;
        final controlHeight = compact ? 32.0 : 34.0;
        final gap = compact ? 5.0 : 6.0;
        final useCompactScanIcon = compact && showRefresh;

        final portField = GrassBagTextField(
          controller: _portCtrl,
          placeholder: compact ? '端口 5173' : '输入端口如 5173',
          insideGlass: true,
          borderRadius: 999,
          fontSize: compact ? 12.2 : 12.5,
          keyboardType: TextInputType.number,
          padding: EdgeInsets.fromLTRB(
            0,
            compact ? 6.5 : 7.5,
            10,
            compact ? 6.5 : 7.5,
          ),
          prefix: Padding(
            padding: const EdgeInsets.only(left: 11, right: 3),
            child: Text(
              ':',
              style: TextStyle(
                fontFamily: 'monospace',
                fontSize: compact ? 12.5 : 13,
                fontWeight: FontWeight.w700,
                color: t.isDark ? t.primaryHi : t.primary,
              ),
            ),
          ),
          onSubmitted: (v) {
            final p = int.tryParse(v.trim());
            if (p != null) unawaited(_openPort(p));
          },
        );

        final connectBtn = GrassBagSecondaryGlassButton(
          label: '连接',
          icon: CupertinoIcons.arrow_right_circle,
          height: controlHeight,
          padding: EdgeInsets.symmetric(horizontal: compact ? 9 : 12),
          tier: effectiveTier,
          insideGlass: true,
          accentForeground: true,
          onTap: () {
            final p = int.tryParse(_portCtrl.text.trim());
            if (p != null) unawaited(_openPort(p));
          },
        );

        final scanBtn = useCompactScanIcon
            ? _ToolbarGlassIconButton(
                tooltip: _scanningPorts ? '正在扫描活跃端口' : '嗅探活跃端口',
                size: controlHeight,
                onTap: _scanningPorts ? null : () => unawaited(_scanAndConnect()),
                child: _scanningPorts
                    ? GrassBagActivityIndicator(
                        radius: 6.5,
                        color: t.isDark ? t.primaryHi : t.primary,
                      )
                    : Icon(
                        CupertinoIcons.antenna_radiowaves_left_right,
                        size: 15,
                        color: t.text,
                      ),
              )
            : GrassBagSecondaryGlassButton(
                label: _scanningPorts ? '扫描…' : '嗅探',
                icon: CupertinoIcons.antenna_radiowaves_left_right,
                height: controlHeight,
                padding: EdgeInsets.symmetric(horizontal: compact ? 9 : 12),
                tier: effectiveTier,
                insideGlass: true,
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
                      size: 15,
                      color: t.text,
                    ),
                  )
                : GrassBagSecondaryGlassButton(
                    label: '刷新',
                    icon: CupertinoIcons.refresh,
                    height: controlHeight,
                    padding: const EdgeInsets.symmetric(horizontal: 12),
                    tier: effectiveTier,
                    insideGlass: true,
                    onTap: () {
                      setState(() => _loadingPage = true);
                      _webCtrl?.reload();
                    },
                  ))
            : null;

        return GrassBagFresnelGlassSurface(
          key: const ValueKey('live-port-toolbar'),
          isPill: true,
          innerWell: true,
          paintTopSheen: false,
          tintColor: toolbarTint,
          padding: EdgeInsets.symmetric(
            horizontal: compact ? 5 : 6,
            vertical: compact ? 4 : 5,
          ),
          child: Row(
            children: [
              if (compact)
                Expanded(child: portField)
              else
                Flexible(
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 184),
                    child: portField,
                  ),
                ),
              SizedBox(width: gap),
              connectBtn,
              SizedBox(width: gap),
              scanBtn,
              if (refreshBtn != null) ...[
                if (!compact) const Spacer() else SizedBox(width: gap),
                refreshBtn,
              ],
            ],
          ),
        );
      },
    );
  }

  Widget _buildStatusCard(
    BuildContext context, {
    required GrassBagTokens t,
    required Widget badge,
    required String title,
    String? subtitle,
    Color? titleColor,
  }) {
    final ambientTier = resolveAmbientGlassTier(context);
    final isSolid = ambientTier == GrassBagGlassTier.solid;
    final highContrast = MediaQuery.highContrastOf(context);
    final isOpaqueTier = isSolid || highContrast;
    final cardTint = isOpaqueTier
        ? t.cardSolid
        : t.cardSolid.withValues(alpha: t.isDark ? 0.78 : 0.82);

    return Center(
      child: Padding(
        padding: const EdgeInsets.all(20),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 276),
          child: GrassBagFresnelGlassSurface(
            borderRadius: 20,
            innerWell: true,
            paintTopSheen: false,
            tintColor: cardTint,
            padding: const EdgeInsets.symmetric(horizontal: 22, vertical: 22),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                badge,
                const SizedBox(height: 14),
                Text(
                  title,
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    fontSize: 14.2,
                    fontWeight: FontWeight.w600,
                    letterSpacing: -0.2,
                    color: titleColor ?? t.text,
                  ),
                ),
                if (subtitle != null && subtitle.isNotEmpty) ...[
                  const SizedBox(height: 6),
                  Text(
                    subtitle,
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      fontSize: 12,
                      height: 1.42,
                      color: t.text3,
                    ),
                  ),
                ],
              ],
            ),
          ),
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
        : t.bgSolid.withValues(alpha: t.isDark ? 0.74 : 0.68);
    final inspectActive = _inspectMode && _activePort != null;
    // Single-layer boundary expression: never stack an outer border or colored
    // spread shadow on top of GrassBagFresnelRimPainter. Paint the active/tier
    // hairline in foregroundPainter so an opaque WebView never occludes it.
    final useFresnelRim = !inspectActive && !isOpaqueTier;
    final BorderSide frameSide;
    if (highContrast) {
      frameSide = BorderSide(
        color: inspectActive ? t.ok : t.sepStrong,
        width: 1.1,
      );
    } else if (inspectActive) {
      frameSide = BorderSide(
        color: t.ok.withValues(
          alpha: isOpaqueTier
              ? (t.isDark ? 0.72 : 0.64)
              : (t.isDark ? 0.56 : 0.46),
        ),
        width: isOpaqueTier ? 1.0 : 0.9,
      );
    } else if (isOpaqueTier) {
      frameSide = BorderSide(
        color: t.sep.withValues(alpha: t.isDark ? 0.18 : 0.15),
        width: 0.55,
      );
    } else {
      frameSide = BorderSide.none;
    }

    final Widget content;
    if (_proxyError != null) {
      content = _buildStatusCard(
        context,
        t: t,
        badge: GrassBagFrostedIconBadge(
          icon: CupertinoIcons.exclamationmark_triangle,
          accent: t.warn,
          size: 50,
          borderRadius: 15,
          iconSize: 22,
        ),
        title: _proxyError!,
        titleColor: t.warn,
      );
    } else if (_activePort == null) {
      content = _scanningPorts
          ? _buildStatusCard(
              context,
              t: t,
              badge: GrassBagFrostedIconBadge(
                accent: accent,
                size: 52,
                borderRadius: 16,
                child: GrassBagActivityIndicator(radius: 10, color: accent),
              ),
              title: '正在嗅探活跃开发端口…',
              subtitle: '正在自动扫描 localhost 服务\n发现可用端口后将即刻连接',
            )
          : _buildStatusCard(
              context,
              t: t,
              badge: GrassBagFrostedIconBadge(
                icon: CupertinoIcons.globe,
                accent: accent,
                size: 52,
                borderRadius: 16,
                iconSize: 24,
              ),
              title: '暂未检测到运行中的 Web 服务',
              subtitle: '启动服务后点击「嗅探」\n或在上方输入端口号连接',
            );
    } else {
      content = Stack(
        fit: StackFit.expand,
        children: [
          if (_webCtrl != null && !widget.debugShowWebViewPlaceholder)
            WebViewWidget(controller: _webCtrl!)
          else if (_webCtrl != null && widget.debugShowWebViewPlaceholder)
            ColoredBox(
              color: _livePortPreviewCanvasColor(t),
              child: _buildStatusCard(
                context,
                t: t,
                badge: GrassBagFrostedIconBadge(
                  icon: CupertinoIcons.globe,
                  accent: inspectActive ? t.ok : accent,
                  size: 48,
                  borderRadius: 15,
                  iconSize: 22,
                ),
                title: '已连接预览 :$_activePort',
                subtitle: 'http://127.0.0.1:$_activePort',
              ),
            ),
          if (_loadingPage)
            Center(
              child: GrassBagFresnelGlassSurface(
                key: const ValueKey('live-port-loading-pill'),
                borderRadius: 16,
                innerWell: true,
                paintTopSheen: false,
                tintColor: isOpaqueTier
                    ? t.cardSolid
                    : t.cardSolid.withValues(alpha: t.isDark ? 0.84 : 0.88),
                padding: const EdgeInsets.all(14),
                child: GrassBagActivityIndicator(radius: 10, color: accent),
              ),
            ),
          if (inspectActive)
            Positioned(
              top: 10,
              left: 12,
              right: 12,
              child: Center(
                child: GrassBagFresnelGlassSurface(
                  key: const ValueKey('live-port-inspect-pill'),
                  isPill: true,
                  innerWell: true,
                  paintTopSheen: false,
                  tintColor: isOpaqueTier
                      ? t.cardSolid
                      : t.cardSolid.withValues(alpha: t.isDark ? 0.88 : 0.92),
                  padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 5),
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
                      const SizedBox(width: 6),
                      Flexible(
                        child: Text(
                          '点选模式已开启 · 点击元素排查',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 11.2,
                            fontWeight: FontWeight.w600,
                            color: t.text,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
        ],
      );
    }

    // Keep DecoratedBox/CustomPaint tree depth constant across inspect and tier
    // switches so the underlying WebViewWidget never unmounts/remounts.
    return DecoratedBox(
      key: const ValueKey('live-port-preview-frame'),
      decoration: ShapeDecoration(
        color: neutralSurfaceTint,
        shape: RoundedSuperellipseBorder(
          borderRadius: BorderRadius.circular(18),
        ),
      ),
      child: CustomPaint(
        foregroundPainter: useFresnelRim
            ? GrassBagFresnelRimPainter(
                isDark: t.isDark,
                borderRadius: 18,
                accent: t.primaryHi,
                innerWell: true,
                frosted: ambientTier == GrassBagGlassTier.frosted,
                paintTopSheen: false,
              )
            : PreviewFrameBorderPainter(
                borderRadius: 18,
                side: frameSide,
              ),
        child: ClipRSuperellipse(
          borderRadius: BorderRadius.circular(18),
          clipBehavior: Clip.antiAlias,
          child: content,
        ),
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
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _buildToolbar(context, t: t, tier: tier),
        GrassBagSmoothDisclosure(
          expanded: _discoveredPorts.isNotEmpty,
          fade: false,
          child: Padding(
            padding: const EdgeInsets.only(top: 8),
            child: SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              physics: const BouncingScrollPhysics(),
              child: Row(
                children: [
                  for (final item in _discoveredPorts) ...[
                    () {
                      final p = (item['port'] as num?)?.toInt() ?? 0;
                      final hint = item['frameworkHint']?.toString() ?? 'Dev';
                      return Padding(
                        padding: const EdgeInsets.only(right: 6),
                        child: GrassBagFilterChip(
                          label: ':$p · $hint',
                          selected: _activePort == p,
                          fontSize: 11.2,
                          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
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
        const SizedBox(height: 10),
        Expanded(
          child: _buildPreviewContainer(context, t: t),
        ),
        if (_activePort != null && _webCtrl != null) ...[
          const SizedBox(height: 10),
          Row(
            children: [
              Expanded(
                child: GrassBagPrimaryGlassButton(
                  label: _inspectMode ? '请点选网页元素…' : '点选元素修 Bug',
                  icon: CupertinoIcons.scope,
                  height: 38,
                  tier: tier,
                  insideGlass: true,
                  onTap: _toggleInspectMode,
                ),
              ),
              if (_capturedErrors.isNotEmpty) ...[
                const SizedBox(width: 8),
                Expanded(
                  child: GrassBagSecondaryGlassButton(
                    label: '发送报错 (${_capturedErrors.length})',
                    icon: CupertinoIcons.exclamationmark_octagon_fill,
                    height: 38,
                    tier: tier,
                    insideGlass: true,
                    destructive: true,
                    onTap: _sendConsoleErrorsToChat,
                  ),
                ),
              ],
            ],
          ),
        ],
      ],
    );
  }
}

/// Paints a single crisp superellipse border over the preview content without
/// stacking with [GrassBagFresnelRimPainter] or adding outer shadows.
@visibleForTesting
class PreviewFrameBorderPainter extends CustomPainter {
  const PreviewFrameBorderPainter({
    required this.borderRadius,
    required this.side,
  });

  final double borderRadius;
  final BorderSide side;

  @override
  void paint(Canvas canvas, Size size) {
    if (side == BorderSide.none || side.width <= 0 || side.color.a <= 0) {
      return;
    }
    final shape = RoundedSuperellipseBorder(
      borderRadius: BorderRadius.circular(borderRadius),
      side: side,
    );
    shape.paint(canvas, Offset.zero & size);
  }

  @override
  bool shouldRepaint(covariant PreviewFrameBorderPainter oldDelegate) =>
      oldDelegate.borderRadius != borderRadius || oldDelegate.side != side;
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
        : (active ? t.fill2 : t.fill1);
    final badge = GrassBagFresnelGlassSurface(
      isCircle: true,
      innerWell: true,
      interactive: active,
      paintTopSheen: false,
      width: size,
      height: size,
      alignment: Alignment.center,
      tintColor: tint,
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
