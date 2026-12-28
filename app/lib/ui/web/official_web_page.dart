import 'dart:async';
import 'dart:convert';

import 'package:flutter/cupertino.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:webview_flutter/webview_flutter.dart';

import '../../services/native_bridge.dart';
import '../../state/app_state.dart';
import '../../theme/grassbag_glass.dart';
import '../../theme/grassbag_theme.dart';
import '../common/grassbag_sheets.dart';
import 'deepseek_signin_page.dart' show isAllowedAuthWebViewUrl;
import 'web_embed.dart';
import 'web_ssl_utils.dart' as web_ssl;

/// Official DSH WebUI page using GrassBag's unified 44px Liquid Glass header,
/// real one-time `/gbridge/v1/web-ticket` auto-login exchange, real HTML iframe
/// on Flutter Web + real WebViewWidget on Android/iOS/macOS, and a Pure Original
/// toggle («纯净原版»).
class OfficialWebPage extends ConsumerStatefulWidget {
  const OfficialWebPage({
    super.key,
    this.initialUrl,
    this.hostName,
    this.allowBadCertificates,
    this.customTitle,
    this.navKind,
    this.navTarget,
    this.sessionCookiePolicy = web_ssl.WebSessionCookiePolicy.standard,
  });

  final String? initialUrl;
  final String? hostName;
  final bool? allowBadCertificates;
  final String? customTitle;
  final String? navKind;
  final String? navTarget;
  final web_ssl.WebSessionCookiePolicy sessionCookiePolicy;

  /// Extracts host from a `webview_flutter` `PlatformSslAuthError` / `SslAuthError`
  /// (unwrapping `.platform` first since `url` / `host` live on the platform subclass).
  @visibleForTesting
  static String? extractSslErrorHost(Object request) =>
      web_ssl.extractSslErrorHost(request);

  @override
  ConsumerState<OfficialWebPage> createState() => _OfficialWebPageState();
}

class _OfficialWebPageState extends ConsumerState<OfficialWebPage> {
  static int _iframeSeq = 0;

  final GlobalKey _moreMenuKey = GlobalKey();
  WebViewController? _webController;
  late final String _iframeViewType;
  bool _loading = true;
  int _loadProgress = 0;
  bool _canGoBack = false;
  bool _canGoForward = false;
  bool _desktopMode = false;
  bool _pureOriginal = false;
  bool _forceCrossSiteIframe = false;
  int _loadSeq = 0;
  String _resolvedUrl = '';
  String? _loadError;
  String? _lastBackStallUrl;

  void _showToolbarOverflowMenu(GrassBagGlassTier tier) {
    Rect? targetRect;
    final renderBox = _moreMenuKey.currentContext?.findRenderObject() as RenderBox?;
    if (renderBox != null && renderBox.hasSize) {
      final origin = renderBox.localToGlobal(Offset.zero);
      targetRect = origin & renderBox.size;
    }
    unawaited(
      showGrassBagGlassContextMenu(
        context,
        tier: tier,
        targetRect: targetRect,
        headerTitle: '网页选项',
        items: [
          if (_resolvedUrl.isNotEmpty)
            GrassBagContextMenuItem(
              label: '复制当前网页地址',
              subtitle: _displayUrl(_resolvedUrl),
              icon: CupertinoIcons.doc_on_doc,
              onTap: () {
                Clipboard.setData(ClipboardData(text: _stripTokenParam(_resolvedUrl)));
                ref.read(appProvider.notifier).showToast('已复制网页地址', tone: ToastTone.ok);
              },
            ),
          if (_canGoForward && _webController != null)
            GrassBagContextMenuItem(
              label: '网页前进',
              icon: CupertinoIcons.chevron_forward,
              onTap: _goForward,
            ),
          GrassBagContextMenuItem(
            label: _pureOriginal ? '关闭纯净原版' : '纯净原版',
            subtitle: _pureOriginal ? '恢复移动端适配' : '关闭样式适配',
            icon: _pureOriginal ? CupertinoIcons.sparkles : CupertinoIcons.wand_stars,
            selected: _pureOriginal,
            dividerBefore: _resolvedUrl.isNotEmpty,
            onTap: _togglePureOriginal,
          ),
          GrassBagContextMenuItem(
            label: _desktopMode ? '移动视图' : '桌面视图',
            icon: _desktopMode ? CupertinoIcons.device_phone_portrait : CupertinoIcons.desktopcomputer,
            selected: _desktopMode,
            onTap: _toggleDesktopMode,
          ),
          if (widget.initialUrl == null || widget.initialUrl!.isEmpty)
            GrassBagContextMenuItem(
              label: '重新免登刷新',
              icon: CupertinoIcons.person_crop_circle_badge_checkmark,
              dividerBefore: true,
              onTap: () {
                ref.read(appProvider.notifier).showToast(
                      '正在重新免登…',
                      tone: ToastTone.info,
                    );
                unawaited(
                  _loadWithWebTicket(
                    forceReload: true,
                    clearPrevious: true,
                  ),
                );
              },
            ),
          GrassBagContextMenuItem(
            label: '在系统浏览器打开',
            icon: CupertinoIcons.arrow_up_right_square,
            dividerBefore: widget.initialUrl != null && widget.initialUrl!.isNotEmpty,
            onTap: _openInExternalNewTab,
          ),
        ],
      ),
    );
  }

  @override
  void dispose() {
    if (supportsWebIframeEmbed) {
      disposeWebIframe(_iframeViewType);
    }
    final ctrl = _webController;
    if (ctrl != null) {
      try {
        unawaited(ctrl.loadRequest(Uri.parse('about:blank')).catchError((_) {}));
      } catch (_) {}
    }
    super.dispose();
  }

  bool _isCrossSiteEmbed(String targetUrl) {
    if (!supportsWebIframeEmbed) return false;
    final browserOrigin = readBrowserOrigin();
    if (browserOrigin == null || browserOrigin.isEmpty) return false;
    final currentUri = Uri.tryParse(browserOrigin);
    final targetUri = Uri.tryParse(targetUrl);
    if (currentUri == null || targetUri == null) return false;
    if (currentUri.host.isEmpty || targetUri.host.isEmpty) return false;
    return currentUri.host.toLowerCase() != targetUri.host.toLowerCase();
  }

  bool get _supportsNativeWebView =>
      !kIsWeb &&
      WebViewPlatform.instance != null &&
      (defaultTargetPlatform == TargetPlatform.android ||
          defaultTargetPlatform == TargetPlatform.iOS ||
          defaultTargetPlatform == TargetPlatform.macOS);

  static void _safeSetWebViewBackground(WebViewController? ctrl, Color color) {
    if (ctrl == null) return;
    try {
      unawaited(ctrl.setBackgroundColor(color).catchError((_) {}));
    } catch (_) {}
  }

  String get _fallbackUrl {
    if (widget.initialUrl != null && widget.initialUrl!.isNotEmpty) {
      return widget.initialUrl!;
    }
    final state = ref.read(appProvider);
    final host = state.activeHost;
    if (host.isLocal && GrassBagNativeBridge.instance.supportsMobileContainer) {
      final localUrl = state.nativeRuntimeStatus.dshWebUrl.trim();
      if (localUrl.startsWith('http://') || localUrl.startsWith('https://')) {
        return localUrl;
      }
      return state.nativeRuntimeStatus.bridgeHttpUrl;
    }
    final addr = host.address.trim();
    if (addr.startsWith('http://') || addr.startsWith('https://')) {
      return addr;
    }
    return 'http://127.0.0.1:3080';
  }

  static String? _extractSslErrorHost(Object request) =>
      OfficialWebPage.extractSslErrorHost(request);

  @override
  void initState() {
    super.initState();
    _iframeViewType = 'grassbag-dsh-webui-${++_iframeSeq}';
    _resolvedUrl = _fallbackUrl;

    if (_supportsNativeWebView) {
      try {
        final isDarkNow = ref.read(appProvider).isDark;
        final ctrl = WebViewController()
          ..setJavaScriptMode(JavaScriptMode.unrestricted)
          ..setNavigationDelegate(
            NavigationDelegate(
              onNavigationRequest: (req) {
                if (!mounted) return NavigationDecision.prevent;
                return isAllowedAuthWebViewUrl(req.url)
                    ? NavigationDecision.navigate
                    : NavigationDecision.prevent;
              },
              onProgress: (progress) {
                if (mounted) {
                  setState(() => _loadProgress = progress.clamp(0, 100));
                }
              },
              onPageStarted: (startedUrl) {
                if (startedUrl == 'about:blank') return;
                if (mounted) {
                  setState(() {
                    _loading = true;
                    _loadProgress = 12;
                    _loadError = null;
                    if (startedUrl.startsWith('http://') || startedUrl.startsWith('https://')) {
                      _resolvedUrl = _stripTokenParam(startedUrl);
                    }
                  });
                }
                unawaited(_syncNavAvailability());
              },
              onPageFinished: (finishedUrl) {
                if (finishedUrl == 'about:blank') return;
                if (mounted) {
                  setState(() {
                    _loading = false;
                    _loadProgress = 100;
                    if (finishedUrl.startsWith('http://') || finishedUrl.startsWith('https://')) {
                      _resolvedUrl = _stripTokenParam(finishedUrl);
                    }
                  });
                }
                unawaited(_syncNavAvailability());
                unawaited(_syncRemoteHostCookiesFromWebView(finishedUrl));
                if (!_pureOriginal) {
                  unawaited(_injectSafeAreaViewportCss());
                }
                if (widget.navKind != null && widget.navKind!.isNotEmpty) {
                  unawaited(_dispatchPluginDeepNav());
                }
              },
              onWebResourceError: (err) {
                if (err.isForMainFrame == false) return;
                if (mounted) {
                  final kernelName = ref.read(appProvider).kernel.descriptor.effectiveShortName;
                  setState(() {
                    _loading = false;
                    _loadProgress = 0;
                    _loadError = _localizeWebError(
                      err.description,
                      err.errorCode,
                      kernelName: kernelName,
                    );
                  });
                }
              },
              onSslAuthError: (request) async {
                final allowBad = widget.allowBadCertificates ??
                    (mounted && ref.read(appProvider).activeHost.allowBadCertificates);
                final targetUrl = (widget.initialUrl != null && widget.initialUrl!.isNotEmpty)
                    ? widget.initialUrl!
                    : (mounted ? ref.read(appProvider).activeHost.address : _fallbackUrl);
                final targetHost = Uri.tryParse(targetUrl)?.host.toLowerCase() ?? '';
                final errHost = _extractSslErrorHost(request);
                final hostMatches =
                    targetHost.isNotEmpty && errHost != null && errHost == targetHost;
                if (allowBad && hostMatches) {
                  await request.proceed();
                } else {
                  await request.cancel();
                  if (mounted) {
                    setState(() {
                      _loading = false;
                      _loadError = allowBad && !hostMatches
                          ? '已拦截非目标主机 (${errHost ?? '未知域名'}) 的不受信任 HTTPS 证书。'
                          : '检测到自签名或不受信任的 HTTPS 证书，请先在「主机与环境」开启「信任自签名证书」后重试。';
                    });
                  }
                }
              },
            ),
          );
        _safeSetWebViewBackground(
          ctrl,
          isDarkNow ? const Color(0xFF141B26) : const Color(0xFFF6F9FC),
        );
        _webController = ctrl;
      } catch (_) {
        _webController = null;
      }
    }

    unawaited(_loadWithWebTicket());
  }

  Future<void> _loadWithWebTicket({bool forceReload = false, bool clearPrevious = false}) async {
    final seq = ++_loadSeq;
    final targetHostId = ref.read(appProvider).activeHostId;
    if (mounted) {
      setState(() {
        _loading = true;
        _loadError = null;
        if (clearPrevious) {
          _canGoBack = false;
          _canGoForward = false;
          _resolvedUrl = _fallbackUrl;
        }
      });
    }
    if (clearPrevious && _webController != null) {
      // Reset only this WebView page's volatile in-page state without wiping
      // the shared global WebView disk cache used by other pages and mini-apps.
      try {
        await _webController!
            .runJavaScript(
              'try { window.sessionStorage && window.sessionStorage.clear(); } catch (_) {}',
            )
            .catchError((_) {});
      } catch (_) {}
      await _webController!.loadRequest(Uri.parse('about:blank')).catchError((_) {});
      if (!mounted || seq != _loadSeq || ref.read(appProvider).activeHostId != targetHostId) {
        return;
      }
    }
    String? urlToOpen = (widget.initialUrl != null && widget.initialUrl!.isNotEmpty)
        ? widget.initialUrl
        : null;
    if (urlToOpen == null) {
      try {
        final ticketUrl = await ref.read(appProvider.notifier).createWebUiTicketUrl(
              navKind: widget.navKind,
              navTarget: widget.navTarget,
            );
        if (!mounted || seq != _loadSeq || ref.read(appProvider).activeHostId != targetHostId) {
          return;
        }
        if (ticketUrl != null && ticketUrl.isNotEmpty) {
          urlToOpen = ticketUrl;
        } else {
          final kernelDesc = ref.read(appProvider).kernel.descriptor;
          setState(() {
            _loading = false;
            _resolvedUrl = _fallbackUrl;
            _loadError =
                '免登票据签发失败，请确认当前主机已启用 ${kernelDesc.effectiveShortName} Web 服务（桌面端需运行 ${kernelDesc.cliWebCommand}；手机端会自动切换 WebUI 模式）后点击重试。';
          });
          return;
        }
      } catch (e) {
        if (!mounted || seq != _loadSeq || ref.read(appProvider).activeHostId != targetHostId) {
          return;
        }
        setState(() {
          _loading = false;
          _resolvedUrl = _fallbackUrl;
          _loadError = '获取一次性登录票据失败：$e';
        });
        return;
      }
    }
    if (!mounted || seq != _loadSeq || ref.read(appProvider).activeHostId != targetHostId) return;
    setState(() {
      _resolvedUrl = urlToOpen!;
      if (supportsWebIframeEmbed) {
        _loading = false;
      }
    });

    if (_webController != null) {
      final uri = Uri.tryParse(urlToOpen);
      if (uri != null && (uri.scheme == 'http' || uri.scheme == 'https')) {
        await _webController!.loadRequest(uri);
      } else if (mounted) {
        setState(() {
          _loading = false;
          _loadError = '目标网页地址格式无效，请检查当前主机配置。';
        });
      }
    } else if (supportsWebIframeEmbed) {
      updateWebIframeUrl(_iframeViewType, urlToOpen, forceReload: forceReload);
    } else {
      setState(() => _loading = false);
    }
  }

  Future<void> _syncRemoteHostCookiesFromWebView(String finishedUrl) async {
    if (!mounted || !_supportsNativeWebView) return;
    final state = ref.read(appProvider);
    final activeHost = state.activeHost;
    // Strictly scope cookie capture to the currently active remote host so redirects never
    // bleed cookies across hosts.
    if (activeHost.isLocal) return;
    if (!web_ssl.isSameHostPort(finishedUrl, activeHost.address)) {
      return;
    }
    final cookies = await GrassBagNativeBridge.instance.getWebViewCookies(activeHost.address);
    if (!mounted ||
        ref.read(appProvider).activeHostId != activeHost.id ||
        cookies == null ||
        cookies.isEmpty ||
        cookies == activeHost.sessionCookie) {
      return;
    }
    if (widget.sessionCookiePolicy.shouldPersistCookies(
      cookieHeader: cookies,
      hasSavedCookie: activeHost.hasSavedCookie,
      authPolicy: ref.read(appProvider).kernel.authPolicy,
    )) {
      await ref
          .read(appProvider.notifier)
          .updateHostCookie(activeHost.id, cookies, switchAndConnect: false);
    }
  }

  Future<void> _openInExternalNewTab() async {
    String urlToOpen = _resolvedUrl;
    if (widget.initialUrl == null || widget.initialUrl!.isEmpty) {
      final fresh = await ref.read(appProvider.notifier).createWebUiTicketUrl(
            navKind: widget.navKind,
            navTarget: widget.navTarget,
          );
      if (fresh != null && fresh.isNotEmpty) {
        urlToOpen = fresh;
      }
    }
    if (!mounted) return;
    var opened = openUrlInNewTab(urlToOpen);
    if (!opened && GrassBagNativeBridge.instance.hasNativeChannel) {
      opened = await GrassBagNativeBridge.instance.openExternalUrl(urlToOpen);
    }
    if (!mounted) return;
    final kernelName = ref.read(appProvider).kernel.descriptor.effectiveShortName;
    ref.read(appProvider.notifier).showToast(
          opened ? '已在系统浏览器打开 $kernelName 官方网页版' : '无法调起外部浏览器，请长按地址复制打开',
          tone: opened ? ToastTone.ok : ToastTone.warn,
        );
  }

  Future<void> _dispatchPluginDeepNav() async {
    final kind = widget.navKind?.trim() ?? '';
    if (kind.isEmpty || _webController == null) return;
    final target = widget.navTarget?.trim() ?? '';
    final jsKind = jsonEncode(kind);
    final jsTarget = jsonEncode(target);
    try {
      await _webController?.runJavaScript(
        '''
        (function() {
          var k = $jsKind;
          var t = $jsTarget;
          if (typeof window.__GB_NAVIGATE__ === 'function') {
            window.__GB_NAVIGATE__(k, t);
            return;
          }
          var nextHash = '#gb-nav=' + encodeURIComponent(k) + (t ? ':' + encodeURIComponent(t) : '');
          if (window.location.hash !== nextHash) {
            window.location.hash = nextHash;
          }
        })();
        ''',
      );
    } catch (_) {}
  }

  Future<void> _injectSafeAreaViewportCss() async {
    try {
      await _webController?.runJavaScript(
        '''
        (function() {
          if (document.getElementById('gb-safe-style')) return;
          var s = document.createElement('style');
          s.id = 'gb-safe-style';
          s.textContent = 'html, body { overscroll-behavior: contain; -webkit-tap-highlight-color: transparent; }';
          document.head.appendChild(s);
        })();
        ''',
      );
    } catch (_) {}
  }

  void _reload() {
    if (_webController != null && _loadError == null && !_resolvedUrl.contains('token=')) {
      _webController!.reload();
    } else {
      unawaited(_loadWithWebTicket(forceReload: true));
    }
    ref.read(appProvider.notifier).showToast('正在刷新官方网页版…', tone: ToastTone.info);
  }

  Future<void> _syncNavAvailability() async {
    final ctrl = _webController;
    if (ctrl == null) return;
    try {
      final back = await ctrl.canGoBack();
      final fwd = await ctrl.canGoForward();
      if (mounted && (back != _canGoBack || fwd != _canGoForward)) {
        setState(() {
          _canGoBack = back;
          _canGoForward = fwd;
        });
      }
    } catch (_) {}
  }

  Future<void> _goBack() async {
    if (await _webController?.canGoBack() == true) {
      await _webController?.goBack();
      unawaited(_syncNavAvailability());
    }
  }

  Future<void> _goForward() async {
    if (await _webController?.canGoForward() == true) {
      await _webController?.goForward();
      unawaited(_syncNavAvailability());
    }
  }

  Future<void> _toggleDesktopMode() async {
    final next = !_desktopMode;
    setState(() => _desktopMode = next);
    if (next) {
      await _webController?.setUserAgent(
        'Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36',
      );
    } else {
      await _webController?.setUserAgent(null);
    }
    if (!mounted) return;
    // Always re-issue a fresh one-time ticket instead of replaying a spent `?token=` URL!
    if (_resolvedUrl.contains('token=') || _loadError != null) {
      unawaited(_loadWithWebTicket(forceReload: true));
    } else {
      await _webController?.reload();
    }
    if (!mounted) return;
    ref.read(appProvider.notifier).showToast(
          next ? '已切换桌面版视图' : '已切换移动版视图',
          tone: ToastTone.info,
        );
  }

  void _togglePureOriginal() {
    setState(() => _pureOriginal = !_pureOriginal);
    if (_resolvedUrl.contains('token=') || _loadError != null) {
      unawaited(_loadWithWebTicket(forceReload: true));
    } else {
      _webController?.reload();
    }
    ref.read(appProvider.notifier).showToast(
          _pureOriginal ? '已开启纯净原版（零注入）' : '已恢复移动端安全区适配',
          tone: ToastTone.info,
        );
  }

  static String _localizeWebError(
    String description,
    int errorCode, {
    String kernelName = '服务核心',
  }) {
    final upper = description.toUpperCase();
    if (upper.contains('ERR_CONNECTION_REFUSED')) {
      return '目标主机拒绝连接，请确认 $kernelName 网页服务正在运行。';
    }
    if (upper.contains('ERR_NAME_NOT_RESOLVED')) {
      return '无法解析主机域名，请检查网络连接或主机地址。';
    }
    if (upper.contains('ERR_TIMED_OUT') || upper.contains('ERR_CONNECTION_TIMED_OUT')) {
      return '连接超时，请确认设备与目标主机处于可达网络中。';
    }
    if (upper.contains('ERR_INTERNET_DISCONNECTED') || upper.contains('ERR_NETWORK_CHANGED')) {
      return '当前网络已断开，请检查 Wi-Fi 或移动数据后重试。';
    }
    if (upper.contains('ERR_CLEARTEXT_NOT_PERMITTED')) {
      return '系统拦截了明文 HTTP 请求，请检查主机地址或切换 HTTPS。';
    }
    if (upper.contains('SSL') || upper.contains('CERT')) {
      return 'HTTPS 安全证书校验失败，若为自签名证书请在主机设置中开启信任。';
    }
    return description.isNotEmpty ? '页面加载失败：$description' : '页面加载失败（错误码 $errorCode）';
  }

  static String _stripTokenParam(String raw) {
    final uri = Uri.tryParse(raw);
    if (uri == null || !uri.queryParameters.containsKey('token')) return raw;
    final nextParams = Map<String, String>.from(uri.queryParameters)..remove('token');
    if (nextParams.isEmpty) {
      return Uri(
        scheme: uri.scheme,
        userInfo: uri.userInfo.isEmpty ? null : uri.userInfo,
        host: uri.host,
        port: uri.hasPort ? uri.port : null,
        path: uri.path,
        fragment: uri.fragment.isEmpty ? null : uri.fragment,
      ).toString();
    }
    return uri.replace(queryParameters: nextParams).toString();
  }

  String _displayUrl(String raw) {
    final uri = Uri.tryParse(raw);
    if (uri == null) return raw;
    if (uri.queryParameters.containsKey('token')) {
      return '${uri.scheme}://${uri.host}${uri.hasPort ? ':${uri.port}' : ''}${uri.path.isEmpty ? '/' : uri.path} · 已自动免登';
    }
    return raw;
  }

  @override
  Widget build(BuildContext context) {
    ref.listen<String>(appProvider.select((s) => s.activeHostId), (prev, next) {
      if (prev != null &&
          prev != next &&
          (widget.initialUrl == null || widget.initialUrl!.isEmpty)) {
        setState(() => _forceCrossSiteIframe = false);
        unawaited(_loadWithWebTicket(forceReload: true, clearPrevious: true));
      }
    });
    ref.listen<bool>(appProvider.select((s) => s.isDark), (prev, next) {
      if (prev != null && prev != next) {
        _safeSetWebViewBackground(
          _webController,
          next ? const Color(0xFF141B26) : const Color(0xFFF6F9FC),
        );
      }
    });
    ref.listen<ConnectionPhase>(appProvider.select((s) => s.connectionPhase), (prev, next) {
      if (next == ConnectionPhase.connected &&
          _loadError != null &&
          (widget.initialUrl == null || widget.initialUrl!.isEmpty)) {
        unawaited(_loadWithWebTicket(forceReload: true));
      }
    });
    ref.watch(
      appProvider.select(
        (s) => (
          glassTier: s.glassTier,
          activeHostId: s.activeHostId,
          connectionPhase: s.connectionPhase,
          hosts: s.hosts,
          kernel: s.kernel,
        ),
      ),
    );
    final state = ref.read(appProvider);
    final t = GrassBagTokens.of(context);
    final botPad = MediaQuery.viewPaddingOf(context).bottom;

    return PopScope(
      canPop: !_canGoBack,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) {
          final nav = Navigator.of(context);
          unawaited(() async {
            if (await _webController?.canGoBack() == true) {
              final beforeUrl = await _webController?.currentUrl();
              await _webController?.goBack();
              await _syncNavAvailability();
              final afterUrl = await _webController?.currentUrl();
              if (beforeUrl != null && afterUrl == beforeUrl) {
                if (_lastBackStallUrl == beforeUrl && mounted) {
                  setState(() => _canGoBack = false);
                  nav.pop();
                  return;
                }
                _lastBackStallUrl = beforeUrl;
              } else {
                _lastBackStallUrl = null;
              }
            } else if (mounted) {
              setState(() => _canGoBack = false);
              nav.pop();
            }
          }());
        }
      },
      child: GrassBagGlassPage(
        child: Scaffold(
        backgroundColor: Colors.transparent,
        body: Stack(
          children: [
            Column(
              children: [
                GrassBagUnifiedHeader(
                  title: widget.customTitle ?? '官方网页版',
                  subtitle: _displayUrl(_resolvedUrl).isNotEmpty
                      ? '${widget.hostName ?? state.activeHost.name} · ${_displayUrl(_resolvedUrl)}'
                      : (widget.hostName ?? state.activeHost.name),
                  tier: state.glassTier,
                  floating: false,
                  minTrailingSlots: 3,
                  onBack: () => Navigator.of(context).pop(),
                  trailing: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      if (_webController != null && _canGoBack) ...[
                        GrassBagGlassCircleButton(
                          icon: CupertinoIcons.arrow_uturn_left,
                          tooltip: '网页后退',
                          tier: state.glassTier,
                          useOwnLayer: false,
                          onTap: _goBack,
                        ),
                        const SizedBox(width: 8),
                      ],
                      GrassBagGlassCircleButton(
                        icon: CupertinoIcons.refresh,
                        tooltip: '刷新页面',
                        tier: state.glassTier,
                        useOwnLayer: false,
                        onTap: _reload,
                      ),
                      if (supportsWebIframeEmbed) ...[
                        const SizedBox(width: 8),
                        GrassBagGlassCircleButton(
                          icon: CupertinoIcons.arrow_up_right_square,
                          tooltip: '在浏览器新标签页打开',
                          tier: state.glassTier,
                          useOwnLayer: false,
                          onTap: _openInExternalNewTab,
                        ),
                      ] else if (_webController != null) ...[
                        const SizedBox(width: 8),
                        GrassBagGlassCircleButton(
                          key: _moreMenuKey,
                          icon: CupertinoIcons.ellipsis,
                          iconColor: (_pureOriginal || _desktopMode) ? t.primary : null,
                          tooltip: '更多网页选项',
                          tier: state.glassTier,
                          useOwnLayer: false,
                          onTap: () => _showToolbarOverflowMenu(state.glassTier),
                        ),
                      ],
                    ],
                  ),
                ),
                Expanded(
                  child: Padding(
                    padding: EdgeInsets.fromLTRB(12, 0, 12, botPad > 0 ? botPad + 8 : 14),
                    child: CustomPaint(
                      foregroundPainter: state.glassTier == GrassBagGlassTier.solid
                          ? null
                          : GrassBagFresnelRimPainter(
                              isDark: t.isDark,
                              borderRadius: 24,
                              accent: t.primaryHi,
                              frosted: state.glassTier == GrassBagGlassTier.frosted,
                              paintTopSheen: false,
                              strokeWidth: 0.88,
                            ),
                      child: ClipRSuperellipse(
                        borderRadius: BorderRadius.circular(24),
                        child: Container(
                          decoration: ShapeDecoration(
                            color: t.cardSolid,
                            shape: RoundedSuperellipseBorder(
                              borderRadius: BorderRadius.circular(24),
                              side: state.glassTier == GrassBagGlassTier.solid
                                  ? BorderSide(color: t.sepStrong, width: 0.65)
                                  : BorderSide.none,
                            ),
                          ),
                        child: Column(
                          children: [
                            Expanded(
                              child: Stack(
                                children: [
                                  Positioned.fill(
                                    child: _loadError != null
                                        ? Center(
                                            child: Padding(
                                              padding: const EdgeInsets.all(24),
                                              child: ConstrainedBox(
                                                constraints: const BoxConstraints(maxWidth: 360),
                                                child: GrassBagCard(
                                                  borderRadius: 24,
                                                  padding: const EdgeInsets.all(20),
                                                  child: Column(
                                                    mainAxisSize: MainAxisSize.min,
                                                    children: [
                                                      GrassBagSquircleIcon(
                                                        icon: CupertinoIcons.wifi_exclamationmark,
                                                        color: t.warn,
                                                        size: 42,
                                                        iconSize: 20,
                                                      ),
                                                      const SizedBox(height: 12),
                                                      Text(
                                                        '网页版加载失败',
                                                        style: TextStyle(
                                                          fontSize: 15.5,
                                                          fontWeight: FontWeight.w600,
                                                          color: t.text,
                                                        ),
                                                      ),
                                                      const SizedBox(height: 6),
                                                      Text(
                                                        _loadError!,
                                                        textAlign: TextAlign.center,
                                                        style: TextStyle(
                                                          fontSize: 12.5,
                                                          height: 1.45,
                                                          color: t.text3,
                                                        ),
                                                      ),
                                                      const SizedBox(height: 16),
                                                      GrassBagPrimaryGlassButton(
                                                        label: '重新加载',
                                                        icon: CupertinoIcons.refresh,
                                                        tier: state.glassTier,
                                                        insideGlass: true,
                                                        onTap: () => unawaited(
                                                          _loadWithWebTicket(forceReload: true),
                                                        ),
                                                      ),
                                                    ],
                                                  ),
                                                ),
                                              ),
                                            ),
                                          )
                                        : _buildWebSurface(t),
                                  ),
                                  // Single smooth GrassBagProgressBar (determinate when progress > 0,
                                  // indeterminate sweep otherwise) inside AnimatedOpacity + TickerMode.
                                  Positioned(
                                    top: 0,
                                    left: 0,
                                    right: 0,
                                    child: IgnorePointer(
                                      child: AnimatedOpacity(
                                        opacity: _loading ? 1.0 : 0.0,
                                        duration: GrassBagMotion.duration(
                                          context,
                                          const Duration(milliseconds: 160),
                                        ),
                                        child: TickerMode(
                                          enabled: _loading,
                                          child: GrassBagProgressBar(
                                            value: (_loadProgress > 0 && _loadProgress < 100)
                                                ? _loadProgress / 100.0
                                                : null,
                                            height: 2.5,
                                            color: t.primary,
                                            trackColor: Colors.transparent,
                                          ),
                                        ),
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                    ),
                  ),
                ),
              ],
            ),
            const GrassBagToastOverlay(bottomOffset: 28),
          ],
        ),
      ),
      ),
    );
  }

  Widget _buildWebSurface(GrassBagTokens t) {
    final kernelName = ref.read(appProvider).kernel.descriptor.effectiveShortName;
    if (_webController != null) {
      return WebViewWidget(controller: _webController!);
    }
    if (supportsWebIframeEmbed) {
      if (_loading && !_resolvedUrl.contains('token=')) {
        return Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              GrassBagActivityIndicator(radius: 12, color: t.primary),
              const SizedBox(height: 12),
              Text('正在加载 $kernelName 网页版…', style: TextStyle(fontSize: 13, color: t.text2)),
            ],
          ),
        );
      }
      if (!_forceCrossSiteIframe && _isCrossSiteEmbed(_resolvedUrl)) {
        final tier = ref.read(appProvider).glassTier;
        return Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 420),
            child: Padding(
              padding: const EdgeInsets.all(24),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  GrassBagSquircleIcon(
                    icon: CupertinoIcons.compass_fill,
                    color: t.primary,
                    size: 52,
                    iconSize: 24,
                    filled: true,
                  ),
                  const SizedBox(height: 14),
                  Text(
                    '跨站点主机建议在新标签页打开',
                    textAlign: TextAlign.center,
                    style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600, color: t.text),
                  ),
                  const SizedBox(height: 8),
                  Text(
                    '浏览器会拦截跨站 iframe 免登 Cookie，请在新标签页打开。',
                    textAlign: TextAlign.center,
                    style: TextStyle(fontSize: 13, height: 1.45, color: t.text2),
                  ),
                  const SizedBox(height: 18),
                  GrassBagPrimaryGlassButton(
                    label: '在新标签页打开官方网页版',
                    icon: CupertinoIcons.arrow_up_right_square,
                    tier: tier,
                    insideGlass: true,
                    onTap: _openInExternalNewTab,
                  ),
                  const SizedBox(height: 10),
                  GrassBagSecondaryGlassButton(
                    label: '仍尝试在此内嵌加载',
                    tier: tier,
                    insideGlass: true,
                    onTap: () => setState(() => _forceCrossSiteIframe = true),
                  ),
                ],
              ),
            ),
          ),
        );
      }
      return buildWebIframeView(
        viewType: _iframeViewType,
        url: _resolvedUrl,
      );
    }
    final tier = ref.read(appProvider).glassTier;
    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 380),
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              GrassBagSquircleIcon(
                icon: CupertinoIcons.globe,
                color: t.primary,
                size: 48,
                iconSize: 22,
              ),
              const SizedBox(height: 12),
              Text(
                '官方 $kernelName 网页界面',
                style: TextStyle(
                  fontSize: 16,
                  fontWeight: FontWeight.w600,
                  color: t.text,
                ),
              ),
              const SizedBox(height: 6),
              Text(
                _displayUrl(_resolvedUrl),
                textAlign: TextAlign.center,
                style: TextStyle(fontFamily: 'monospace', fontSize: 12, color: t.text3),
              ),
              const SizedBox(height: 16),
              Row(
                children: [
                  Expanded(
                    child: GrassBagSecondaryGlassButton(
                      label: '复制链接',
                      icon: CupertinoIcons.doc_on_doc,
                      tier: tier,
                      insideGlass: true,
                      onTap: () async {
                        await Clipboard.setData(
                          ClipboardData(text: _stripTokenParam(_resolvedUrl)),
                        );
                        if (!mounted) return;
                        ref.read(appProvider.notifier).showToast('已复制网页地址', tone: ToastTone.ok);
                      },
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: GrassBagPrimaryGlassButton(
                      label: '浏览器打开',
                      icon: CupertinoIcons.compass,
                      tier: tier,
                      insideGlass: true,
                      onTap: () async {
                        var ok = await GrassBagNativeBridge.instance.openExternalUrl(_resolvedUrl);
                        if (!ok) {
                          ok = openUrlInNewTab(_resolvedUrl);
                        }
                        if (!ok && mounted) {
                          await Clipboard.setData(
                            ClipboardData(text: _stripTokenParam(_resolvedUrl)),
                          );
                          if (!mounted) return;
                          ref.read(appProvider.notifier).showToast('已复制链接，请在浏览器粘贴打开', tone: ToastTone.info);
                        }
                      },
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}
