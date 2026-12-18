import 'dart:async';
import 'dart:convert';

import 'package:flutter/cupertino.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:webview_flutter/webview_flutter.dart';

import '../../state/app_state.dart';
import '../../theme/grassbag_glass.dart';
import '../../theme/grassbag_theme.dart';
import 'grassbag_sheets.dart';
import 'live_port_proxy_stub.dart' if (dart.library.io) 'live_port_proxy_io.dart';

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
    subtitle: '自动发现开发端口 · 支持点选元素排查',
    icon: CupertinoIcons.globe,
    expandable: true,
    initialExpanded: true,
    wideLayout: true,
    scrollableBody: false,
    bodyBuilder: (_) => _LivePortPreviewBody(initialPort: initialPort),
  );
}

class _LivePortPreviewBody extends ConsumerStatefulWidget {
  const _LivePortPreviewBody({this.initialPort});

  final int? initialPort;

  @override
  ConsumerState<_LivePortPreviewBody> createState() => _LivePortPreviewBodyState();
}

class _LivePortPreviewBodyState extends ConsumerState<_LivePortPreviewBody> {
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
    if (widget.initialPort != null) {
      _portCtrl.text = '${widget.initialPort}';
    }
    unawaited(_scanAndConnect(preferredPort: widget.initialPort));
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
    if (oldWebCtrl != null) {
      unawaited(oldWebCtrl.loadRequest(Uri.parse('about:blank')).catchError((Object _) {}));
    }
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
    final isDark = ref.read(appProvider).isDark;
    final wCtrl = _webCtrl ??
        (WebViewController()
          ..setBackgroundColor(isDark ? const Color(0xFF141B26) : const Color(0xFFF6F9FC))
          ..setJavaScriptMode(JavaScriptMode.unrestricted)
          ..addJavaScriptChannel(
            'GrassBagInspector',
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
        // Port selector & manual port input bar
        Row(
          children: [
            SizedBox(
              width: 112,
              child: GrassBagTextField(
                controller: _portCtrl,
                placeholder: '端口如 5173',
                insideGlass: true,
                fontSize: 12.5,
                keyboardType: TextInputType.number,
                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7.5),
                prefix: Text(':', style: TextStyle(fontFamily: 'monospace', fontWeight: FontWeight.w700, color: t.primary)),
                onSubmitted: (v) {
                  final p = int.tryParse(v.trim());
                  if (p != null) unawaited(_openPort(p));
                },
              ),
            ),
            const SizedBox(width: 6),
            GrassBagSecondaryGlassButton(
              label: '连接',
              icon: CupertinoIcons.arrow_right_circle,
              height: 35,
              padding: const EdgeInsets.symmetric(horizontal: 10),
              tier: tier,
              insideGlass: true,
              accentForeground: true,
              onTap: () {
                final p = int.tryParse(_portCtrl.text.trim());
                if (p != null) unawaited(_openPort(p));
              },
            ),
            const SizedBox(width: 6),
            GrassBagSecondaryGlassButton(
              label: _scanningPorts ? '扫描…' : '嗅探',
              icon: CupertinoIcons.antenna_radiowaves_left_right,
              height: 35,
              padding: const EdgeInsets.symmetric(horizontal: 10),
              tier: tier,
              insideGlass: true,
              onTap: _scanningPorts ? null : () => unawaited(_scanAndConnect()),
            ),
            const Spacer(),
            if (_webCtrl != null && _activePort != null)
              GrassBagSecondaryGlassButton(
                label: '刷新',
                icon: CupertinoIcons.refresh,
                height: 35,
                padding: const EdgeInsets.symmetric(horizontal: 10),
                tier: tier,
                insideGlass: true,
                onTap: () {
                  setState(() => _loadingPage = true);
                  _webCtrl?.reload();
                },
              ),
          ],
        ),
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
        const SizedBox(height: 8),
        Expanded(
          child: ClipRSuperellipse(
            borderRadius: BorderRadius.circular(16),
            child: Container(
              decoration: BoxDecoration(
                color: t.fill1,
                border: Border.all(
                  color: _inspectMode ? t.ok : t.sep,
                  width: _inspectMode ? 1.5 : 0.7,
                ),
              ),
              child: _proxyError != null
                  ? Center(
                      child: Padding(
                        padding: const EdgeInsets.all(20),
                        child: Text(
                          _proxyError!,
                          textAlign: TextAlign.center,
                          style: TextStyle(fontSize: 13, color: t.warn),
                        ),
                      ),
                    )
                  : (_activePort == null
                      ? Center(
                          child: Padding(
                            padding: const EdgeInsets.all(24),
                            child: Column(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Icon(CupertinoIcons.globe, size: 32, color: t.text3),
                                const SizedBox(height: 10),
                                Text(
                                  _scanningPorts ? '正在嗅探活跃开发端口…' : '暂未检测到运行中的 Web 服务端口',
                                  style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600, color: t.text2),
                                ),
                                const SizedBox(height: 4),
                                Text(
                                  '启动本地 Web 服务后点击「嗅探」，或手动输入端口号。',
                                  textAlign: TextAlign.center,
                                  style: TextStyle(fontSize: 12, color: t.text3),
                                ),
                              ],
                            ),
                          ),
                        )
                      : Stack(
                          fit: StackFit.expand,
                          children: [
                            if (_webCtrl != null) WebViewWidget(controller: _webCtrl!),
                            if (_loadingPage)
                              Center(child: GrassBagActivityIndicator(radius: 10, color: t.primary)),
                          ],
                        )),
            ),
          ),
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
