import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:webview_flutter/webview_flutter.dart';

import '../../services/native_bridge.dart';
import '../../theme/grassbag_glass.dart';
import '../../theme/grassbag_theme.dart';
import '../web/web_embed.dart';
import 'preview_highlight_utils.dart';
import 'qr_temp_file_stub.dart' if (dart.library.io) 'qr_temp_file_io.dart';

bool get _isWebViewPlatformReady => WebViewPlatform.instance != null;

void _safeSetWebViewBg(WebViewController? ctrl, Color color) {
  if (ctrl == null) return;
  try {
    unawaited(ctrl.setBackgroundColor(color).catchError((_) {}));
  } catch (_) {}
}

void stopWebViewSafely(WebViewController? ctrl) {
  if (ctrl == null) return;
  try {
    unawaited(ctrl.loadRequest(Uri.parse('about:blank')).catchError((_) {}));
  } catch (_) {}
}

/// Pure navigation policy outcome for [HtmlWebPreviewPane].
enum HtmlPreviewNavigationAction {
  /// Safe inline navigation or same-origin navigation in remote URL mode.
  allowInWebView,

  /// External `http`/`https` navigation that requires explicit user confirmation.
  promptExternalOpen,

  /// Disallowed scheme or unsafe navigation target; block silently.
  block,
}

final RegExp _controlCharsPattern = RegExp(r'[\x00-\x1F\x7F]');

/// Decides how [HtmlWebPreviewPane] should handle a WebView navigation request.
///
/// Untrusted local HTML must never silently open external URLs without an
/// explicit user confirmation tap. Dangerous schemes (`javascript:`, `file:`,
/// custom app schemes, etc.) are always blocked.
HtmlPreviewNavigationAction decideHtmlPreviewNavigation({
  required String rawUrl,
  required bool hasRemoteUrl,
  String? baseRemoteUrl,
  bool isMainFrame = true,
}) {
  final trimmed = rawUrl.trim();
  if (trimmed.isEmpty || _controlCharsPattern.hasMatch(trimmed)) {
    return HtmlPreviewNavigationAction.block;
  }

  final lower = trimmed.toLowerCase();
  if (lower == 'about:blank' ||
      lower.startsWith('data:') ||
      lower.startsWith('blob:') ||
      trimmed.startsWith('#')) {
    return HtmlPreviewNavigationAction.allowInWebView;
  }

  final uri = Uri.tryParse(trimmed);
  if (uri == null || !uri.hasScheme) {
    return HtmlPreviewNavigationAction.block;
  }

  final scheme = uri.scheme.toLowerCase();
  if (scheme != 'http' && scheme != 'https') {
    return HtmlPreviewNavigationAction.block;
  }
  if (uri.host.trim().isEmpty) {
    return HtmlPreviewNavigationAction.block;
  }

  if (hasRemoteUrl) {
    final base = baseRemoteUrl == null ? null : Uri.tryParse(baseRemoteUrl.trim());
    if (base != null &&
        (base.scheme.toLowerCase() == 'http' || base.scheme.toLowerCase() == 'https') &&
        base.host.trim().isNotEmpty &&
        base.scheme.toLowerCase() == scheme &&
        base.host.toLowerCase() == uri.host.toLowerCase() &&
        base.port == uri.port) {
      return HtmlPreviewNavigationAction.allowInWebView;
    }
    return isMainFrame
        ? HtmlPreviewNavigationAction.promptExternalOpen
        : HtmlPreviewNavigationAction.block;
  }

  return isMainFrame
      ? HtmlPreviewNavigationAction.promptExternalOpen
      : HtmlPreviewNavigationAction.block;
}

/// Formats a safe, spoofing-resistant domain summary (host and non-default port
/// only, stripping credentials, query strings, and fragments) for display in
/// the external-link confirmation banner.
String formatExternalUrlSummary(String rawUrl) {
  final uri = Uri.tryParse(rawUrl.trim());
  if (uri == null || uri.host.trim().isEmpty) {
    return '外部链接';
  }
  final scheme = uri.scheme.toLowerCase();
  final host = uri.host.trim().toLowerCase();
  final hasCustomPort = uri.hasPort &&
      !((scheme == 'http' && uri.port == 80) || (scheme == 'https' && uri.port == 443));
  final summary = hasCustomPort ? '$host:${uri.port}' : host;
  if (summary.length > 64) {
    return '${summary.substring(0, 61)}…';
  }
  return summary;
}

/// Safe inline HTML / URL previewer powered by `webview_flutter` on Android/iOS/macOS,
/// real browser `<iframe>` on Flutter Web, and graceful readable fallback in headless tests.
class HtmlWebPreviewPane extends StatefulWidget {
  const HtmlWebPreviewPane({
    super.key,
    required this.html,
    required this.isDark,
    this.url,
    this.onOpenExternalUrl,
  });

  final String html;
  final bool isDark;
  final String? url;
  final FutureOr<void> Function(String url)? onOpenExternalUrl;

  @override
  State<HtmlWebPreviewPane> createState() => HtmlWebPreviewPaneState();
}

class HtmlWebPreviewPaneState extends State<HtmlWebPreviewPane> {
  static int _webIframeSeq = 0;
  WebViewController? _controller;
  bool _loading = true;
  String? _pendingExternalUrl;
  late final String _webViewType = 'gb-miniapp-web-${++_webIframeSeq}';

  bool get _hasRemoteUrl {
    final u = widget.url?.trim() ?? '';
    return u.startsWith('http://') || u.startsWith('https://');
  }

  @override
  void initState() {
    super.initState();
    _initController();
  }

  @override
  void dispose() {
    final ctrl = _controller;
    _controller = null;
    stopWebViewSafely(ctrl);
    if (supportsWebIframeEmbed) {
      disposeWebIframe(_webViewType);
    }
    super.dispose();
  }

  @override
  void didUpdateWidget(covariant HtmlWebPreviewPane oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.html != widget.html || oldWidget.url != widget.url) {
      _pendingExternalUrl = null;
    }
    if ((oldWidget.html != widget.html ||
            oldWidget.url != widget.url ||
            oldWidget.isDark != widget.isDark) &&
        _controller != null) {
      setState(() => _loading = true);
      if (oldWidget.isDark != widget.isDark) {
        _safeSetWebViewBg(
          _controller,
          widget.isDark ? const Color(0xFF141820) : Colors.white,
        );
      }
      if (_hasRemoteUrl) {
        _controller!.loadRequest(Uri.parse(widget.url!.trim()));
      } else {
        _controller!.loadHtmlString(_prepareHtml(widget.html, isDark: widget.isDark));
      }
    }
  }

  static String _prepareHtml(String raw, {required bool isDark}) {
    final trimmed = raw.trim();
    final fg = isDark ? '#E2E8F0' : '#0F172A';
    final linkFg = isDark ? '#60A5FA' : '#2563EB';
    final codeBg = isDark ? 'rgba(255,255,255,0.08)' : 'rgba(15,23,42,0.06)';
    final scheme = isDark ? 'dark' : 'light';
    if (trimmed.isEmpty) {
      return '<!doctype html><html><body style="color-scheme:$scheme;font-family:-apple-system,sans-serif;padding:24px;color:#888">Empty HTML document</body></html>';
    }
    final lower = trimmed.toLowerCase();
    final hasHtmlTag = lower.contains('<html') || lower.contains('<!doctype');
    final hasViewport = lower.contains('name="viewport"') || lower.contains("name='viewport'");
    const viewportMeta =
        '<meta name="viewport" content="width=device-width, initial-scale=1.0, maximum-scale=3.0">';
    if (!hasHtmlTag) {
      return '<!doctype html><html><head><meta charset="utf-8">$viewportMeta'
          '<style>:root{color-scheme:$scheme;}body{font-family:-apple-system,BlinkMacSystemFont,"Segoe UI",Roboto,sans-serif;margin:16px;line-height:1.6;word-break:break-word;color:$fg;background:transparent;}a{color:$linkFg;}code,pre{background:$codeBg;border-radius:6px;}img,svg,table,pre{max-width:100%;height:auto;}</style>'
          '</head><body>$trimmed</body></html>';
    }
    if (!hasViewport) {
      final headMatch = RegExp(r'<head\b[^>]*>', caseSensitive: false).firstMatch(trimmed);
      if (headMatch != null) {
        return '${trimmed.substring(0, headMatch.end)}$viewportMeta${trimmed.substring(headMatch.end)}';
      }
      final htmlMatch = RegExp(r'<html\b[^>]*>', caseSensitive: false).firstMatch(trimmed);
      if (htmlMatch != null) {
        return '${trimmed.substring(0, htmlMatch.end)}<head><meta charset="utf-8">$viewportMeta</head>${trimmed.substring(htmlMatch.end)}';
      }
    }
    return trimmed;
  }

  @visibleForTesting
  NavigationDecision debugHandleNavigationRequest(NavigationRequest request) {
    return _handleNavigationRequest(request);
  }

  NavigationDecision _handleNavigationRequest(NavigationRequest request) {
    final action = decideHtmlPreviewNavigation(
      rawUrl: request.url,
      hasRemoteUrl: _hasRemoteUrl,
      baseRemoteUrl: widget.url,
      isMainFrame: request.isMainFrame,
    );
    switch (action) {
      case HtmlPreviewNavigationAction.allowInWebView:
        return NavigationDecision.navigate;
      case HtmlPreviewNavigationAction.promptExternalOpen:
        final targetUrl = request.url.trim();
        if (mounted && _pendingExternalUrl != targetUrl) {
          setState(() => _pendingExternalUrl = targetUrl);
        }
        return NavigationDecision.prevent;
      case HtmlPreviewNavigationAction.block:
        return NavigationDecision.prevent;
    }
  }

  void _dismissPendingExternalUrl() {
    if (_pendingExternalUrl == null) return;
    setState(() => _pendingExternalUrl = null);
  }

  void _confirmOpenExternalUrl() {
    final url = _pendingExternalUrl;
    if (url == null) return;
    setState(() => _pendingExternalUrl = null);
    final uri = Uri.tryParse(url.trim());
    if (uri == null ||
        (uri.scheme.toLowerCase() != 'http' && uri.scheme.toLowerCase() != 'https') ||
        uri.host.trim().isEmpty) {
      return;
    }
    final customHandler = widget.onOpenExternalUrl;
    if (customHandler != null) {
      final result = customHandler(url);
      if (result is Future<void>) {
        unawaited(result.catchError((_) {}));
      }
      return;
    }
    if (!openUrlInNewTab(url) && GrassBagNativeBridge.instance.hasNativeChannel) {
      unawaited(GrassBagNativeBridge.instance.openExternalUrl(url));
    }
  }

  Widget _buildExternalUrlConfirmBar(
    BuildContext context,
    GrassBagTokens t,
    String pendingUrl,
  ) {
    final hostSummary = formatExternalUrlSummary(pendingUrl);
    final ambientTier = resolveAmbientGlassTier(context);
    final isSolid = ambientTier == GrassBagGlassTier.solid;
    final highContrast = MediaQuery.highContrastOf(context);
    final openBtnFill = isSolid
        ? (t.isDark ? t.fill2 : t.cardSolid)
        : (t.isDark
            ? Colors.white.withValues(
                alpha: ambientTier == GrassBagGlassTier.liquid ? 0.11 : 0.095,
              )
            : Colors.white.withValues(
                alpha: ambientTier == GrassBagGlassTier.liquid ? 0.80 : 0.88,
              ));
    final openBtnBorderColor = highContrast
        ? t.sepStrong
        : isSolid
            ? t.sep.withValues(alpha: t.isDark ? 0.36 : 0.42)
            : (t.isDark
                ? Colors.white.withValues(
                    alpha: ambientTier == GrassBagGlassTier.liquid ? 0.22 : 0.16,
                  )
                : Colors.white.withValues(
                    alpha: ambientTier == GrassBagGlassTier.liquid ? 0.94 : 0.84,
                  ));
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
      decoration: BoxDecoration(
        color: t.isDark ? t.cardSolid : t.fill2,
        border: Border(
          bottom: BorderSide(color: t.sep, width: 0.7),
        ),
      ),
      child: Row(
        children: [
          Icon(CupertinoIcons.link, size: 13.5, color: t.primary),
          const SizedBox(width: 6),
          Expanded(
            child: Text(
              '外链确认：$hostSummary',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 11.8,
                fontWeight: FontWeight.w500,
                color: t.text,
              ),
            ),
          ),
          const SizedBox(width: 8),
          GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: _dismissPendingExternalUrl,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
              child: Text(
                '忽略',
                style: TextStyle(
                  fontSize: 11.8,
                  fontWeight: FontWeight.w500,
                  color: t.text2,
                ),
              ),
            ),
          ),
          const SizedBox(width: 4),
          GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: _confirmOpenExternalUrl,
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4.5),
              decoration: ShapeDecoration(
                color: openBtnFill,
                shape: RoundedSuperellipseBorder(
                  borderRadius: BorderRadius.circular(9),
                  side: BorderSide(
                    color: openBtnBorderColor,
                    width: highContrast ? 1.0 : 0.5,
                  ),
                ),
              ),
              child: Text(
                '外部打开',
                style: TextStyle(
                  fontSize: 11.8,
                  fontWeight: FontWeight.w600,
                  color: t.isDark ? t.primaryHi : t.primary,
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  void _initController() {
    if (!_isWebViewPlatformReady) {
      _loading = false;
      return;
    }
    try {
      final ctrl = WebViewController()
        ..setJavaScriptMode(JavaScriptMode.unrestricted)
        ..setNavigationDelegate(
          NavigationDelegate(
            onPageFinished: (_) {
              if (mounted) setState(() => _loading = false);
            },
            onWebResourceError: (_) {
              if (mounted) setState(() => _loading = false);
            },
            onNavigationRequest: _handleNavigationRequest,
          ),
        );
      if (_hasRemoteUrl) {
        ctrl.loadRequest(Uri.parse(widget.url!.trim()));
      } else {
        ctrl.loadHtmlString(_prepareHtml(widget.html, isDark: widget.isDark));
      }
      _safeSetWebViewBg(ctrl, widget.isDark ? const Color(0xFF141820) : Colors.white);
      _controller = ctrl;
    } catch (_) {
      _controller = null;
      _loading = false;
    }
  }

  static String _extractReadableFallbackText(String html) {
    final title = RegExp(r'<title\b[^>]*>([\s\S]*?)</title>', caseSensitive: false)
        .firstMatch(html)
        ?.group(1)
        ?.trim();
    var body = html
        .replaceAll(RegExp(r'<script\b[^>]*>[\s\S]*?</script>', caseSensitive: false), '')
        .replaceAll(RegExp(r'<style\b[^>]*>[\s\S]*?</style>', caseSensitive: false), '')
        .replaceAll(RegExp(r'<(?:br|hr|/p|/div|/h[1-6]|/li|/tr)\b[^>]*>', caseSensitive: false), '\n')
        .replaceAll(RegExp(r'<[^>]+>'), ' ')
        .replaceAll('&nbsp;', ' ')
        .replaceAll('&amp;', '&')
        .replaceAll('&lt;', '<')
        .replaceAll('&gt;', '>')
        .replaceAll('&quot;', '"')
        .replaceAll(RegExp(r'[ \t]+'), ' ')
        .replaceAll(RegExp(r'\n{3,}'), '\n\n')
        .trim();
    if (title != null && title.isNotEmpty && !body.startsWith(title)) {
      body = '$title\n\n$body';
    }
    return body.isEmpty ? '（空 HTML 页面）' : body;
  }

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final ambientTier = resolveAmbientGlassTier(context);
    final isSolid = ambientTier == GrassBagGlassTier.solid;
    final highContrast = MediaQuery.highContrastOf(context);
    final pendingUrl = _pendingExternalUrl;
    Widget content;
    if (_controller == null) {
      if (supportsWebIframeEmbed) {
        if (_hasRemoteUrl) {
          content = buildWebIframeView(viewType: _webViewType, url: widget.url!.trim());
        } else {
          content = buildWebHtmlIframeView(
            viewType: _webViewType,
            html: _prepareHtml(widget.html, isDark: widget.isDark),
          );
        }
      } else {
        final fallbackText = _hasRemoteUrl
            ? widget.url!.trim()
            : _extractReadableFallbackText(widget.html);
        final fallbackBannerFill = isSolid
            ? (t.isDark ? t.fill2 : t.fill1)
            : (t.isDark
                ? Colors.white.withValues(
                    alpha: ambientTier == GrassBagGlassTier.liquid ? 0.068 : 0.085,
                  )
                : const Color(0x0D122436));
        content = ListView(
          padding: const EdgeInsets.all(14),
          physics: const BouncingScrollPhysics(),
          children: [
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 8),
              margin: const EdgeInsets.only(bottom: 10),
              decoration: ShapeDecoration(
                color: fallbackBannerFill,
                shape: RoundedSuperellipseBorder(
                  borderRadius: BorderRadius.circular(12),
                  side: highContrast
                      ? BorderSide(color: t.sepStrong, width: 1.0)
                      : BorderSide.none,
                ),
              ),
              child: Row(
                children: [
                  Icon(
                    CupertinoIcons.globe,
                    size: 14,
                    color: highContrast ? t.text : (t.isDark ? t.primaryHi : t.primary),
                  ),
                  const SizedBox(width: 7),
                  Expanded(
                    child: Text(
                      _hasRemoteUrl
                          ? '当前环境未挂载原生 WebView，点击下方链接可在浏览器中打开'
                          : '当前环境未挂载原生 WebView，已展示 HTML 文本结构预览（可切换源码查看完整 HTML）',
                      style: TextStyle(fontSize: 11.5, color: t.text2),
                    ),
                  ),
                ],
              ),
            ),
            SelectableText(
              fallbackText,
              style: TextStyle(fontSize: 13.5, height: 1.56, color: t.text),
              contextMenuBuilder: buildGrassBagEditableContextMenu,
            ),
          ],
        );
      }
    } else {
      content = Stack(
        fit: StackFit.expand,
        children: [
          WebViewWidget(controller: _controller!),
          if (_loading)
            Center(
              child: GrassBagActivityIndicator(
                radius: 10,
                color: t.primary,
              ),
            ),
        ],
      );
    }

    if (pendingUrl == null) {
      return content;
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _buildExternalUrlConfirmBar(context, t, pendingUrl),
        Expanded(child: content),
      ],
    );
  }
}

/// Safe inline SVG vector previewer rendered through `webview_flutter` with
/// checkerboard/light/dark backdrop switcher and fallback summary.
class SvgVectorPreviewPane extends StatefulWidget {
  const SvgVectorPreviewPane({
    super.key,
    required this.svgMarkup,
    required this.isDark,
  });

  final String svgMarkup;
  final bool isDark;

  @override
  State<SvgVectorPreviewPane> createState() => _SvgVectorPreviewPaneState();
}

class _SvgVectorPreviewPaneState extends State<SvgVectorPreviewPane> {
  WebViewController? _controller;
  bool _loading = true;
  int _backdropMode = 0; // 0 = checkerboard, 1 = light, 2 = dark

  @override
  void initState() {
    super.initState();
    _initController();
  }

  @override
  void dispose() {
    final ctrl = _controller;
    _controller = null;
    stopWebViewSafely(ctrl);
    super.dispose();
  }

  @override
  void didUpdateWidget(covariant SvgVectorPreviewPane oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.svgMarkup != widget.svgMarkup && _controller != null) {
      setState(() => _loading = true);
      _controller!.loadHtmlString(_wrapSvg(widget.svgMarkup, _backdropMode, widget.isDark));
    }
  }

  static String _wrapSvg(String svg, int backdropMode, bool isDark) {
    final bgCss = switch (backdropMode) {
      1 => 'background:#ffffff;',
      2 => 'background:#11151d;',
      _ => isDark
          ? 'background-color:#1a1f29;background-image:linear-gradient(45deg,#232a37 25%,transparent 25%),linear-gradient(-45deg,#232a37 25%,transparent 25%),linear-gradient(45deg,transparent 75%,#232a37 75%),linear-gradient(-45deg,transparent 75%,#232a37 75%);background-size:24px 24px;background-position:0 0,0 12px,12px -12px,-12px 0;'
          : 'background-color:#e7ebf2;background-image:linear-gradient(45deg,#d5dce7 25%,transparent 25%),linear-gradient(-45deg,#d5dce7 25%,transparent 25%),linear-gradient(45deg,transparent 75%,#d5dce7 75%),linear-gradient(-45deg,transparent 75%,#d5dce7 75%);background-size:24px 24px;background-position:0 0,0 12px,12px -12px,-12px 0;',
    };
    return '''<!doctype html>
<html>
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1.0, maximum-scale=5.0">
<style>
  html, body { margin:0; padding:0; width:100%; height:100%; $bgCss }
  body { display:flex; align-items:center; justify-content:center; padding:18px; box-sizing:border-box; }
  svg { max-width:100%; max-height:100%; width:auto; height:auto; display:block; }
</style>
</head>
<body>$svg</body>
</html>''';
  }

  void _initController() {
    if (!_isWebViewPlatformReady) {
      _loading = false;
      return;
    }
    try {
      final ctrl = WebViewController()
        ..setJavaScriptMode(JavaScriptMode.disabled)
        ..setNavigationDelegate(
          NavigationDelegate(
            onPageFinished: (_) {
              if (mounted) setState(() => _loading = false);
            },
            onNavigationRequest: (req) =>
                req.url == 'about:blank' ? NavigationDecision.navigate : NavigationDecision.prevent,
          ),
        )
        ..loadHtmlString(_wrapSvg(widget.svgMarkup, _backdropMode, widget.isDark));
      _safeSetWebViewBg(ctrl, Colors.transparent);
      _controller = ctrl;
    } catch (_) {
      _controller = null;
      _loading = false;
    }
  }

  void _cycleBackdrop() {
    setState(() => _backdropMode = (_backdropMode + 1) % 3);
    _controller?.loadHtmlString(_wrapSvg(widget.svgMarkup, _backdropMode, widget.isDark));
  }

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    if (_controller == null) {
      final vb = RegExp(r'viewBox="([^"]+)"').firstMatch(widget.svgMarkup)?.group(1);
      final w = RegExp(r'\bwidth="([^"]+)"').firstMatch(widget.svgMarkup)?.group(1);
      final h = RegExp(r'\bheight="([^"]+)"').firstMatch(widget.svgMarkup)?.group(1);
      final dims = [
        if (w != null && h != null) '$w × $h',
        if (vb != null) 'viewBox($vb)',
      ].join(' · ');
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(20),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(CupertinoIcons.sparkles, size: 36, color: t.ok),
              const SizedBox(height: 10),
              Text(
                'SVG 矢量图形',
                style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600, color: t.text),
              ),
              if (dims.isNotEmpty) ...[
                const SizedBox(height: 4),
                Text(dims, style: TextStyle(fontSize: 12, color: t.text2)),
              ],
              const SizedBox(height: 6),
              Text(
                '当前测试/桌面环境未挂载原生 WebView，可点击顶部「源码」查看完整 SVG 代码',
                textAlign: TextAlign.center,
                style: TextStyle(fontSize: 12, color: t.text3),
              ),
            ],
          ),
        ),
      );
    }

    final modeLabel = switch (_backdropMode) {
      1 => '浅色底',
      2 => '深色底',
      _ => '透明格',
    };
    return Stack(
      fit: StackFit.expand,
      children: [
        WebViewWidget(controller: _controller!),
        if (_loading)
          Center(child: GrassBagActivityIndicator(radius: 10, color: t.primary)),
        Positioned(
          right: 10,
          bottom: 10,
          child: GrassBagGlassPillButton(
            tier: resolveAmbientGlassTier(context),
            height: 30,
            padding: const EdgeInsets.symmetric(horizontal: 10),
            tintColor: Colors.black.withValues(alpha: 0.56),
            onTap: _cycleBackdrop,
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                const Icon(CupertinoIcons.circle_lefthalf_fill, size: 12, color: Colors.white),
                const SizedBox(width: 5),
                Text(
                  modeLabel,
                  style: const TextStyle(
                    fontSize: 11.5,
                    fontWeight: FontWeight.w600,
                    color: Colors.white,
                  ),
                ),
              ],
            ),
          ),
        ),
      ],
    );
  }
}

/// Lightweight inline HTML5 `<audio>` / `<video>` player using `webview_flutter`
/// for common web-compatible media files (<= 12 MB), with graceful fallback card.
class MediaWebPreviewPane extends StatefulWidget {
  const MediaWebPreviewPane({
    super.key,
    required this.bytes,
    required this.filename,
    required this.mimeType,
    required this.isVideo,
    required this.isDark,
    required this.onShare,
  });

  final Uint8List bytes;
  final String filename;
  final String mimeType;
  final bool isVideo;
  final bool isDark;
  final VoidCallback onShare;

  @override
  State<MediaWebPreviewPane> createState() => _MediaWebPreviewPaneState();
}

class _MediaWebPreviewPaneState extends State<MediaWebPreviewPane> {
  static const int _maxInlineMediaBytes = 12 * 1024 * 1024;
  static const int _maxDataUriFallbackBytes = 3 * 1024 * 1024;
  static final RegExp _safeMediaMimePattern = RegExp(
    r'^[a-z0-9][a-z0-9.+-]*/[a-z0-9][a-z0-9.+-]*$',
    caseSensitive: false,
  );
  WebViewController? _controller;
  String? _tempMediaDirPath;
  int _loadSeq = 0;
  bool _loading = true;
  bool _inlineSupported = false;

  static String inferMediaMime(String filename, String? hint, bool isVideo) {
    final lower = filename.toLowerCase();
    if (lower.endsWith('.mp3')) return 'audio/mpeg';
    if (lower.endsWith('.wav')) return 'audio/wav';
    if (lower.endsWith('.m4a')) return 'audio/mp4';
    if (lower.endsWith('.aac')) return 'audio/aac';
    if (lower.endsWith('.ogg')) return 'audio/ogg';
    if (lower.endsWith('.opus')) return 'audio/opus';
    if (lower.endsWith('.flac')) return 'audio/flac';
    if (lower.endsWith('.mp4') || lower.endsWith('.m4v')) return 'video/mp4';
    if (lower.endsWith('.webm')) return 'video/webm';
    if (lower.endsWith('.mov')) return 'video/quicktime';
    final trimmedHint = hint?.trim() ?? '';
    if (trimmedHint.isNotEmpty &&
        trimmedHint.length <= 128 &&
        _safeMediaMimePattern.hasMatch(trimmedHint)) {
      return trimmedHint.toLowerCase();
    }
    return isVideo ? 'video/mp4' : 'audio/mpeg';
  }

  static bool _isWebCompatibleExt(String filename) {
    final lower = filename.toLowerCase();
    return lower.endsWith('.mp3') ||
        lower.endsWith('.wav') ||
        lower.endsWith('.m4a') ||
        lower.endsWith('.aac') ||
        lower.endsWith('.ogg') ||
        lower.endsWith('.opus') ||
        lower.endsWith('.flac') ||
        lower.endsWith('.mp4') ||
        lower.endsWith('.m4v') ||
        lower.endsWith('.webm') ||
        lower.endsWith('.mov');
  }

  @override
  void initState() {
    super.initState();
    _inlineSupported = _isWebViewPlatformReady &&
        widget.bytes.isNotEmpty &&
        widget.bytes.length <= _maxInlineMediaBytes &&
        _isWebCompatibleExt(widget.filename);
    if (_inlineSupported) {
      unawaited(_initController());
    } else {
      _loading = false;
    }
  }

  @override
  void dispose() {
    _loadSeq++;
    final ctrl = _controller;
    _controller = null;
    stopWebViewSafely(ctrl);
    final dirToClean = _tempMediaDirPath;
    _tempMediaDirPath = null;
    unawaited(deleteTempPreviewMediaDir(dirToClean));
    super.dispose();
  }

  Future<void> _initController() async {
    final seq = ++_loadSeq;
    try {
      final mime = inferMediaMime(widget.filename, widget.mimeType, widget.isVideo);
      final safeName = const HtmlEscape().convert(widget.filename);
      final bundle = await writeTempPreviewMediaBundle(
        bytes: widget.bytes,
        fileName: widget.filename,
        mimeType: mime,
        isVideo: widget.isVideo,
        isDark: widget.isDark,
        escapedTitle: safeName,
      );
      if (!mounted || seq != _loadSeq) {
        if (bundle != null) {
          unawaited(deleteTempPreviewMediaDir(bundle.dirPath));
        }
        return;
      }

      if (bundle == null && widget.bytes.length > _maxDataUriFallbackBytes) {
        setState(() {
          _controller = null;
          _loading = false;
        });
        return;
      }
      _tempMediaDirPath = bundle?.dirPath;

      final ctrl = WebViewController()
        ..setJavaScriptMode(JavaScriptMode.unrestricted)
        ..setNavigationDelegate(
          NavigationDelegate(
            onPageFinished: (_) {
              if (mounted) setState(() => _loading = false);
            },
            onNavigationRequest: (req) =>
                (req.url == 'about:blank' || req.url.startsWith('file://'))
                    ? NavigationDecision.navigate
                    : NavigationDecision.prevent,
          ),
        );
      _safeSetWebViewBg(
        ctrl,
        widget.isDark ? const Color(0xFF11151D) : const Color(0xFFF4F6FA),
      );
      if (bundle != null) {
        await ctrl.loadFile(bundle.htmlPath);
      } else {
        final b64 = base64Encode(widget.bytes);
        final bg = widget.isDark ? '#11151d' : '#f4f6fa';
        final fg = widget.isDark ? '#e6edf3' : '#1f2937';
        final tag = widget.isVideo
            ? '<video controls playsinline preload="metadata" style="width:100%;max-height:78vh;border-radius:12px;background:#000"><source src="data:$mime;base64,$b64" type="$mime"></video>'
            : '<div style="width:100%;max-width:420px;text-align:center"><div style="font-size:14px;font-weight:600;margin-bottom:16px;word-break:break-all">$safeName</div><audio controls preload="metadata" style="width:100%"><source src="data:$mime;base64,$b64" type="$mime"></audio></div>';
        final html = '''<!doctype html>
<html>
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1.0">
<style>
  html,body{margin:0;padding:0;width:100%;height:100%;background:$bg;color:$fg;font-family:-apple-system,sans-serif;}
  body{display:flex;align-items:center;justify-content:center;padding:18px;box-sizing:border-box;}
</style>
</head>
<body>$tag</body>
</html>''';
        await ctrl.loadHtmlString(html);
      }
      if (!mounted || seq != _loadSeq) {
        stopWebViewSafely(ctrl);
        if (bundle != null) {
          unawaited(deleteTempPreviewMediaDir(bundle.dirPath));
        }
        return;
      }
      setState(() => _controller = ctrl);
    } catch (_) {
      if (!mounted || seq != _loadSeq) return;
      setState(() {
        _controller = null;
        _loading = false;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final tier = resolveAmbientGlassTier(context);
    if (_controller == null) {
      final sizeLabel = formatPreviewBytes(widget.bytes.length);
      final reason = widget.bytes.length > _maxInlineMediaBytes
          ? '媒体文件超过 12 MB 内联播放上限，请用系统播放器打开'
          : (!_isWebCompatibleExt(widget.filename)
              ? '当前封装格式暂不支持内置播放器，请用系统播放器打开'
              : '可点击下方按钮使用系统播放器打开');
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(20),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                widget.isVideo ? CupertinoIcons.play_rectangle_fill : CupertinoIcons.music_note_2,
                size: 40,
                color: t.primary,
              ),
              const SizedBox(height: 10),
              Text(
                widget.isVideo ? '视频文件' : '音频文件',
                style: TextStyle(fontSize: 14.5, fontWeight: FontWeight.w600, color: t.text),
              ),
              if (sizeLabel.isNotEmpty) ...[
                const SizedBox(height: 4),
                Text(
                  '${widget.filename} · $sizeLabel',
                  textAlign: TextAlign.center,
                  style: TextStyle(fontSize: 12, color: t.text2),
                ),
              ],
              const SizedBox(height: 6),
              Text(
                reason,
                textAlign: TextAlign.center,
                style: TextStyle(fontSize: 12, color: t.text3),
              ),
              const SizedBox(height: 14),
              GrassBagPrimaryGlassButton(
                label: '用系统播放器打开 / 分享',
                icon: CupertinoIcons.play_fill,
                height: 38,
                tier: tier,
                onTap: widget.onShare,
              ),
            ],
          ),
        ),
      );
    }

    return Stack(
      fit: StackFit.expand,
      children: [
        WebViewWidget(controller: _controller!),
        if (_loading) Center(child: GrassBagActivityIndicator(radius: 10, color: t.primary)),
      ],
    );
  }
}

/// Pure-Flutter, 100% offline, 120Hz interactive Mermaid diagram renderer (`flowchart` / `graph`,
/// `sequenceDiagram`, `stateDiagram`, `classDiagram`, `erDiagram`, and `pie`).
/// Requires zero external CDN or WebView initialization, supports pinch-zoom & pan, and adapts
/// live to GrassBag Light & Dark tokens.
class MermaidDiagramPreviewPane extends StatelessWidget {
  const MermaidDiagramPreviewPane({
    super.key,
    required this.source,
    this.interactive = true,
    this.onTapFullscreen,
  });

  final String source;
  final bool interactive;
  final VoidCallback? onTapFullscreen;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final parsed = _MermaidParser.parse(source);

    Widget content;
    switch (parsed.kind) {
      case _MermaidKind.sequence:
        final canvasSize = _SequenceDiagramPainter.computeSize(parsed);
        content = Center(
          child: CustomPaint(
            size: canvasSize,
            painter: _SequenceDiagramPainter(diagram: parsed, tokens: t),
          ),
        );
      case _MermaidKind.pie:
        content = _MermaidPieChart(diagram: parsed, tokens: t);
      case _MermaidKind.flowchart:
        if (parsed.nodes.isEmpty) {
          content = _buildFallbackOutline(parsed, t);
        } else {
          final layout = _FlowchartLayout.compute(parsed);
          content = Center(
            child: CustomPaint(
              size: layout.size,
              painter: _FlowchartDiagramPainter(layout: layout, tokens: t),
            ),
          );
        }
      case _MermaidKind.unknown:
        content = _buildFallbackOutline(parsed, t);
    }

    if (!interactive) {
      Widget passive = Center(
        child: Padding(
          padding: const EdgeInsets.all(10),
          child: FittedBox(
            fit: BoxFit.scaleDown,
            child: content,
          ),
        ),
      );
      if (onTapFullscreen != null) {
        final ambientTier = resolveAmbientGlassTier(context);
        final isSolid = ambientTier == GrassBagGlassTier.solid;
        final highContrast = MediaQuery.highContrastOf(context);
        final hintFg = highContrast ? t.text : t.text2;
        final hintRow = Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              CupertinoIcons.arrow_up_left_arrow_down_right,
              size: 10,
              color: hintFg,
            ),
            const SizedBox(width: 3.5),
            Text(
              '点击缩放浏览',
              style: TextStyle(
                fontSize: 10.2,
                fontWeight: FontWeight.w600,
                color: hintFg,
              ),
            ),
          ],
        );
        final hintPill = (isSolid || highContrast)
            ? DecoratedBox(
                decoration: ShapeDecoration(
                  color: t.isDark ? t.fill2 : t.cardSolid,
                  shape: StadiumBorder(
                    side: highContrast
                        ? BorderSide(color: t.sepStrong, width: 1.0)
                        : BorderSide(
                            color: t.sep.withValues(alpha: t.isDark ? 0.35 : 0.42),
                            width: 0.5,
                          ),
                  ),
                ),
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 8.5, vertical: 3.5),
                  child: hintRow,
                ),
              )
            : GrassBagFresnelGlassSurface(
                isPill: true,
                elevated: false,
                paintTopSheen: ambientTier == GrassBagGlassTier.liquid,
                tintColor: t.isDark
                    ? Color.lerp(t.cardSolid, Colors.white, 0.06)!.withValues(
                        alpha: ambientTier == GrassBagGlassTier.liquid ? 0.72 : 0.84,
                      )
                    : Colors.white.withValues(
                        alpha: ambientTier == GrassBagGlassTier.liquid ? 0.78 : 0.88,
                      ),
                padding: const EdgeInsets.symmetric(horizontal: 8.5, vertical: 3.5),
                child: hintRow,
              );
        passive = GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: onTapFullscreen,
          child: Stack(
            fit: StackFit.expand,
            children: [
              passive,
              Positioned(
                right: 8,
                bottom: 8,
                child: IgnorePointer(child: hintPill),
              ),
            ],
          ),
        );
      }
      return passive;
    }

    return InteractiveViewer(
      constrained: false,
      minScale: 0.35,
      maxScale: 4.0,
      boundaryMargin: const EdgeInsets.all(96),
      child: Padding(
        padding: const EdgeInsets.all(20),
        child: content,
      ),
    );
  }

  Widget _buildFallbackOutline(_ParsedMermaid parsed, GrassBagTokens t) {
    final lines = source
        .split('\n')
        .map((l) => l.trim())
        .where((l) => l.isNotEmpty && !l.startsWith('%%'))
        .toList(growable: false);
    return Padding(
      padding: const EdgeInsets.all(14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(CupertinoIcons.flowchart, size: 15, color: t.primary),
              const SizedBox(width: 6),
              Text(
                parsed.title.isNotEmpty ? parsed.title : 'Mermaid 结构视图',
                style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: t.text),
              ),
            ],
          ),
          const SizedBox(height: 8),
          for (final l in lines.take(18))
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 2),
              child: Text(
                l,
                style: TextStyle(fontSize: 12.2, fontFamily: 'monospace', color: t.text2),
              ),
            ),
        ],
      ),
    );
  }
}

enum _MermaidKind { flowchart, sequence, pie, unknown }

enum _MermaidNodeShape { rect, round, stadium, diamond, circle }

class _MermaidNode {
  _MermaidNode({
    required this.id,
    required this.label,
    this.shape = _MermaidNodeShape.round,
  });

  final String id;
  String label;
  _MermaidNodeShape shape;
}

class _MermaidEdge {
  const _MermaidEdge({
    required this.from,
    required this.to,
    this.label = '',
    this.dashed = false,
    this.thick = false,
    this.directed = true,
  });

  final String from;
  final String to;
  final String label;
  final bool dashed;
  final bool thick;
  final bool directed;
}

class _MermaidSeqMessage {
  const _MermaidSeqMessage({
    required this.from,
    required this.to,
    required this.text,
    this.dashed = false,
    this.isNote = false,
  });

  final String from;
  final String to;
  final String text;
  final bool dashed;
  final bool isNote;
}

class _MermaidSubgraph {
  _MermaidSubgraph({required this.id, required this.title});
  final String id;
  final String title;
  final Set<String> nodeIds = <String>{};
}

class _ParsedMermaid {
  const _ParsedMermaid({
    required this.kind,
    this.direction = 'TD',
    this.title = '',
    this.nodes = const {},
    this.edges = const [],
    this.subgraphs = const [],
    this.participants = const [],
    this.participantLabels = const {},
    this.messages = const [],
    this.pieSlices = const [],
  });

  final _MermaidKind kind;
  final String direction;
  final String title;
  final Map<String, _MermaidNode> nodes;
  final List<_MermaidEdge> edges;
  final List<_MermaidSubgraph> subgraphs;
  final List<String> participants;
  final Map<String, String> participantLabels;
  final List<_MermaidSeqMessage> messages;
  final List<({String label, double value})> pieSlices;
}

class _MermaidParser {
  static _ParsedMermaid parse(String raw) {
    final rawLines = raw
        .replaceAll('\r\n', '\n')
        .split('\n')
        .map((l) => l.trim())
        .where((l) => l.isNotEmpty && !l.startsWith('%%'))
        .toList();
    if (rawLines.isEmpty) {
      return const _ParsedMermaid(kind: _MermaidKind.unknown);
    }

    var firstIdx = 0;
    // Skip optional YAML frontmatter --- ... ---
    if (rawLines.first == '---') {
      final closeIdx = rawLines.indexOf('---', 1);
      if (closeIdx > 0 && closeIdx + 1 < rawLines.length) {
        firstIdx = closeIdx + 1;
      }
    }
    final header = rawLines[firstIdx];
    final lowerHeader = header.toLowerCase();
    final body = rawLines.sublist(firstIdx + 1);

    if (lowerHeader.startsWith('sequencediagram')) {
      return _parseSequence(body);
    }
    if (lowerHeader.startsWith('pie')) {
      final inlineTitle = header.length > 3 ? header.substring(3).replaceFirst(RegExp(r'^showdata\s*', caseSensitive: false), '').replaceFirst(RegExp(r'^title\s+', caseSensitive: false), '').trim() : '';
      return _parsePie(body, initialTitle: inlineTitle);
    }
    if (lowerHeader.startsWith('flowchart') ||
        lowerHeader.startsWith('graph') ||
        lowerHeader.startsWith('statediagram') ||
        lowerHeader.startsWith('classdiagram') ||
        lowerHeader.startsWith('erdiagram')) {
      final dirMatch = RegExp(r'\b(TD|TB|BT|LR|RL)\b', caseSensitive: false).firstMatch(header);
      final dir = dirMatch?.group(1)?.toUpperCase() ?? 'TD';
      return _parseFlowchart(body, direction: dir);
    }
    return _ParsedMermaid(kind: _MermaidKind.unknown, title: header);
  }

  static _ParsedMermaid _parseSequence(List<String> lines) {
    final participants = <String>[];
    final labels = <String, String>{};
    final messages = <_MermaidSeqMessage>[];

    void ensureParticipant(String id, [String? label]) {
      final cleanId = id.trim();
      if (cleanId.isEmpty) return;
      if (!participants.contains(cleanId)) {
        participants.add(cleanId);
      }
      if (label != null && label.trim().isNotEmpty) {
        labels[cleanId] = _stripQuotes(label.trim());
      } else {
        labels.putIfAbsent(cleanId, () => _stripQuotes(cleanId));
      }
    }

    final partRe = RegExp(
      r'''^(?:participant|actor)\s+("[^"]+"|'[^']+'|[^\s]+)(?:\s+as\s+(.+))?$''',
      caseSensitive: false,
    );
    final msgRe = RegExp(
      r'''^("[^"]+"|'[^']+'|[^-:\s]+)\s*(--?>>?|--?[x)]|--?>)\s*([+-]?(?:"[^"]+"|'[^']+'|[^-:\s]+))\s*:\s*(.*)$''',
    );
    final noteRe = RegExp(r'^note\s+(?:over|left of|right of)\s+([^:]+):\s*(.*)$', caseSensitive: false);

    for (final line in lines) {
      final pm = partRe.firstMatch(line);
      if (pm != null) {
        ensureParticipant(pm.group(1)!, pm.group(2));
        continue;
      }
      final nm = noteRe.firstMatch(line);
      if (nm != null) {
        final targets = nm.group(1)!.split(',').map((s) => s.trim()).where((s) => s.isNotEmpty).toList();
        if (targets.isNotEmpty) {
          for (final t in targets) {
            ensureParticipant(t);
          }
          messages.add(
            _MermaidSeqMessage(
              from: targets.first,
              to: targets.last,
              text: _cleanLabel(nm.group(2) ?? ''),
              isNote: true,
            ),
          );
        }
        continue;
      }
      final mm = msgRe.firstMatch(line);
      if (mm != null) {
        final from = mm.group(1)!.trim();
        final arrow = mm.group(2)!;
        var to = mm.group(3)!.trim();
        if (to.startsWith('+') || to.startsWith('-')) {
          to = to.substring(1);
        }
        ensureParticipant(from);
        ensureParticipant(to);
        messages.add(
          _MermaidSeqMessage(
            from: from,
            to: to,
            text: _cleanLabel(mm.group(4) ?? ''),
            dashed: arrow.startsWith('--'),
          ),
        );
      }
    }

    return _ParsedMermaid(
      kind: participants.isEmpty ? _MermaidKind.unknown : _MermaidKind.sequence,
      participants: participants,
      participantLabels: labels,
      messages: messages,
    );
  }

  static _ParsedMermaid _parsePie(List<String> lines, {String initialTitle = ''}) {
    var title = initialTitle;
    final slices = <({String label, double value})>[];
    final sliceRe = RegExp(r'^"([^"]+)"\s*:\s*([0-9]+(?:\.[0-9]+)?)');
    for (final line in lines) {
      if (line.toLowerCase().startsWith('title ')) {
        title = line.substring(6).trim();
        continue;
      }
      final sm = sliceRe.firstMatch(line);
      if (sm != null) {
        final val = double.tryParse(sm.group(2)!) ?? 0;
        if (val > 0) {
          slices.add((label: sm.group(1)!.trim(), value: val));
        }
      }
    }
    return _ParsedMermaid(
      kind: slices.isEmpty ? _MermaidKind.unknown : _MermaidKind.pie,
      title: title,
      pieSlices: slices,
    );
  }

  static _ParsedMermaid _parseFlowchart(List<String> lines, {required String direction}) {
    final nodes = <String, _MermaidNode>{};
    final edges = <_MermaidEdge>[];
    final subgraphs = <_MermaidSubgraph>[];
    final subgraphStack = <_MermaidSubgraph>[];
    String? activeEntityBlockId;
    final activeEntityMembers = <String>[];

    void registerInActiveSubgraphs(String nodeId) {
      for (final sg in subgraphStack) {
        sg.nodeIds.add(nodeId);
      }
    }

    _MermaidNode upsertToken(String rawToken, {bool isTarget = false}) {
      final t = rawToken.trim();
      if (t == '[*]') {
        final stateId = isTarget ? '__end__' : '__start__';
        final stateGlyph = isTarget ? '◉' : '●';
        final n = nodes.putIfAbsent(
          stateId,
          () => _MermaidNode(id: stateId, label: stateGlyph, shape: _MermaidNodeShape.circle),
        );
        registerInActiveSubgraphs(n.id);
        return n;
      }
      // Patterns: id((lbl)), id([lbl]), id[[lbl]], id[(lbl)], id{lbl}, id(lbl), id[lbl]
      final m = RegExp(
        r'^([A-Za-z0-9_.\u4e00-\u9fa5-]+)\s*(\(\(|\(\[|\[\[|\[\(|\{|\(|\[)',
      ).firstMatch(t);
      if (m != null && m.group(2) != null) {
        final id = m.group(1)!.trim();
        final open = m.group(2)!;
        var inner = t.substring(t.indexOf(open) + open.length);
        for (final close in const ['))', '])', ']]', ')]', '}', ')', ']']) {
          if (inner.endsWith(close)) {
            inner = inner.substring(0, inner.length - close.length);
            break;
          }
        }
        final shape = switch (open) {
          '((' => _MermaidNodeShape.circle,
          '([' => _MermaidNodeShape.stadium,
          '{' => _MermaidNodeShape.diamond,
          '(' => _MermaidNodeShape.round,
          _ => _MermaidNodeShape.rect,
        };
        final clean = _cleanLabel(inner);
        final existing = nodes[id];
        if (existing != null) {
          if (clean.isNotEmpty) existing.label = clean;
          existing.shape = shape;
          registerInActiveSubgraphs(existing.id);
          return existing;
        }
        final created = _MermaidNode(
          id: id,
          label: clean.isEmpty ? id : clean,
          shape: shape,
        );
        nodes[id] = created;
        registerInActiveSubgraphs(created.id);
        return created;
      }
      final cleanId = _stripQuotes(t);
      final node = nodes.putIfAbsent(
        cleanId,
        () => _MermaidNode(id: cleanId, label: cleanId),
      );
      registerInActiveSubgraphs(node.id);
      return node;
    }

    final arrowPattern = RegExp(
      r'\s*(-->|==>|-\.->|\.\.>|<\.\.|\.\.\|>|<\|\.\.|---|\|--|<\|--|\*--|o--|--\*|--o|\|\|--\|\||\|\|--o\{|\|\|--\|\{|\}o--\|\||\}\|--\|\||\}o--o\{|--\s+[^-=>]+\s+-->|-\.\s+[^-=>]+\s+\.->)\s*(?:\|([^|]*)\|)?\s*',
    );

    for (final rawLine in lines) {
      var line = rawLine;
      if (line.endsWith(';')) line = line.substring(0, line.length - 1).trim();
      if (activeEntityBlockId != null) {
        if (line == '}' || line.endsWith('}')) {
          if (activeEntityMembers.isNotEmpty) {
            final target = nodes[activeEntityBlockId];
            if (target != null && !target.label.contains('\n')) {
              target.label = '${target.label}\n${activeEntityMembers.take(3).join('\n')}';
            }
          }
          activeEntityBlockId = null;
          activeEntityMembers.clear();
        } else if (line.isNotEmpty) {
          activeEntityMembers.add(line);
        }
        continue;
      }

      final lower = line.toLowerCase();
      if (lower.startsWith('subgraph ')) {
        final rawSub = line.substring(9).trim();
        final bracketM = RegExp(r'^([A-Za-z0-9_.-]+)\s*\[(.+)\]$').firstMatch(rawSub);
        final sgId = bracketM != null ? bracketM.group(1)! : 'sg_${subgraphs.length}';
        final sgTitle = _cleanLabel(bracketM != null ? bracketM.group(2)! : rawSub);
        final sg = _MermaidSubgraph(id: sgId, title: sgTitle);
        subgraphs.add(sg);
        subgraphStack.add(sg);
        continue;
      }
      if (lower == 'end') {
        if (subgraphStack.isNotEmpty) subgraphStack.removeLast();
        continue;
      }
      if (lower.startsWith('style ') ||
          lower.startsWith('classdef ') ||
          lower.startsWith('click ') ||
          lower.startsWith('linkstyle ') ||
          lower.startsWith('direction ')) {
        continue;
      }
      // `class Foo {` or `ORDER {` entity/class attribute block opener
      final entityOpen = RegExp(r'^(?:class\s+)?([A-Za-z0-9_.\u4e00-\u9fa5-]+)\s*\{\s*$').firstMatch(line);
      if (entityOpen != null) {
        final entId = entityOpen.group(1)!;
        final ent = nodes.putIfAbsent(
          entId,
          () => _MermaidNode(id: entId, label: entId, shape: _MermaidNodeShape.rect),
        );
        registerInActiveSubgraphs(ent.id);
        activeEntityBlockId = entId;
        activeEntityMembers.clear();
        continue;
      }
      if (lower.startsWith('class ') && !arrowPattern.hasMatch(line)) {
        continue;
      }

      // State / Class / ER diagram `NodeA <arrow> NodeB : label`
      String trailingColonLabel = '';
      if (arrowPattern.hasMatch(line)) {
        final colonIdx = line.lastIndexOf(':');
        if (colonIdx > 0) {
          final beforeColon = line.substring(0, colonIdx).trim();
          if (arrowPattern.hasMatch(beforeColon) && !beforeColon.endsWith('|')) {
            trailingColonLabel = _cleanLabel(line.substring(colonIdx + 1));
            line = beforeColon;
          }
        }
      }

      final matches = arrowPattern.allMatches(line).toList();
      if (matches.isEmpty) {
        if (!line.contains(' ') || line.contains('[') || line.contains('(') || line.contains('{')) {
          upsertToken(line);
        }
        continue;
      }

      var cursor = 0;
      _MermaidNode? prevNode;
      for (var i = 0; i < matches.length; i++) {
        final match = matches[i];
        final leftPart = line.substring(cursor, match.start).trim();
        if (prevNode == null && leftPart.isNotEmpty) {
          prevNode = upsertToken(leftPart, isTarget: false);
        }
        final nextEnd = (i + 1 < matches.length) ? matches[i + 1].start : line.length;
        final rightPart = line.substring(match.end, nextEnd).trim();
        cursor = nextEnd;
        if (prevNode == null || rightPart.isEmpty) continue;
        final rightNode = upsertToken(rightPart, isTarget: true);
        final rawOp = match.group(1)!.trim();
        var edgeLabel = match.group(2)?.trim() ?? '';
        if (edgeLabel.isEmpty && rawOp.startsWith('-- ')) {
          edgeLabel = rawOp
              .replaceFirst(RegExp(r'^--\s+'), '')
              .replaceFirst(RegExp(r'\s+-->$'), '')
              .trim();
        } else if (edgeLabel.isEmpty && rawOp.startsWith('-. ')) {
          edgeLabel = rawOp
              .replaceFirst(RegExp(r'^-\.\s+'), '')
              .replaceFirst(RegExp(r'\s+\.->$'), '')
              .trim();
        }
        if (edgeLabel.isEmpty && i == matches.length - 1 && trailingColonLabel.isNotEmpty) {
          edgeLabel = trailingColonLabel;
        }
        edges.add(
          _MermaidEdge(
            from: prevNode.id,
            to: rightNode.id,
            label: _cleanLabel(edgeLabel),
            dashed: rawOp.contains('.'),
            thick: rawOp.contains('=='),
            directed: rawOp.contains('>') || rawOp.contains('<'),
          ),
        );
        prevNode = rightNode;
      }
    }

    return _ParsedMermaid(
      kind: _MermaidKind.flowchart,
      direction: direction,
      nodes: nodes,
      edges: edges,
      subgraphs: subgraphs,
    );
  }

  static String _stripQuotes(String s) {
    if (s.length >= 2 &&
        ((s.startsWith('"') && s.endsWith('"')) || (s.startsWith("'") && s.endsWith("'")))) {
      return s.substring(1, s.length - 1);
    }
    return s;
  }

  static String _cleanLabel(String raw) {
    var s = _stripQuotes(raw.trim());
    s = s.replaceAll(RegExp(r'<br\s*/?>', caseSensitive: false), '\n');
    s = s.replaceAll('&quot;', '"').replaceAll('&amp;', '&').replaceAll('&lt;', '<').replaceAll('&gt;', '>');
    return s.trim();
  }
}

class _FlowchartLayout {
  const _FlowchartLayout({
    required this.size,
    required this.horizontal,
    required this.nodeRects,
    required this.nodes,
    required this.edges,
    this.subgraphs = const [],
  });

  final Size size;
  final bool horizontal;
  final Map<String, Rect> nodeRects;
  final Map<String, _MermaidNode> nodes;
  final List<_MermaidEdge> edges;
  final List<_MermaidSubgraph> subgraphs;

  static _FlowchartLayout compute(_ParsedMermaid diagram) {
    final horizontal = diagram.direction == 'LR' || diagram.direction == 'RL';
    final reverse = diagram.direction == 'RL' || diagram.direction == 'BT';
    final nodeIds = diagram.nodes.keys.toList();

    // Assign topological ranks (longest bounded acyclic path)
    final rank = <String, int>{for (final id in nodeIds) id: 0};
    final maxRank = math.min(nodeIds.length, 24);
    for (var pass = 0; pass < maxRank; pass++) {
      var changed = false;
      for (final e in diagram.edges) {
        if (e.from == e.to) continue;
        final rFrom = rank[e.from] ?? 0;
        final rTo = rank[e.to] ?? 0;
        if (rTo < rFrom + 1 && rFrom + 1 < maxRank) {
          rank[e.to] = rFrom + 1;
          changed = true;
        }
      }
      if (!changed) break;
    }

    final layers = <int, List<String>>{};
    var highestRank = 0;
    for (final id in nodeIds) {
      final r = rank[id] ?? 0;
      if (r > highestRank) highestRank = r;
      layers.putIfAbsent(r, () => <String>[]).add(id);
    }

    // Measure box sizes per node
    final boxSizes = <String, Size>{};
    for (final entry in diagram.nodes.entries) {
      final lines = entry.value.label.split('\n');
      var maxChars = 4;
      for (final l in lines) {
        var visualLen = 0;
        for (final rune in l.runes) {
          visualLen += rune > 0x2E80 ? 2 : 1;
        }
        if (visualLen > maxChars) maxChars = visualLen;
      }
      final isCircle = entry.value.shape == _MermaidNodeShape.circle;
      final isDiamond = entry.value.shape == _MermaidNodeShape.diamond;
      var w = (maxChars * 7.8 + 26.0).clamp(isCircle ? 38.0 : 82.0, 220.0);
      var h = (lines.length * 18.0 + 18.0).clamp(38.0, 110.0);
      if (isDiamond) {
        w += 22;
        h += 12;
      } else if (isCircle) {
        final d = math.max(w, h).clamp(36.0, 88.0);
        w = d;
        h = d;
      }
      boxSizes[entry.key] = Size(w, h);
    }

    const rankGap = 58.0;
    const siblingGap = 22.0;
    const pad = 16.0;

    final orderedRanks = List<int>.generate(highestRank + 1, (i) => reverse ? (highestRank - i) : i);
    var maxCrossSpan = 0.0;
    final rankCrossSpan = <int, double>{};
    final rankMainThickness = <int, double>{};

    for (final r in orderedRanks) {
      final ids = layers[r] ?? const <String>[];
      var cross = 0.0;
      var mainThick = 0.0;
      for (var i = 0; i < ids.length; i++) {
        final sz = boxSizes[ids[i]]!;
        cross += horizontal ? sz.height : sz.width;
        if (i > 0) cross += siblingGap;
        mainThick = math.max(mainThick, horizontal ? sz.width : sz.height);
      }
      rankCrossSpan[r] = cross;
      rankMainThickness[r] = mainThick;
      if (cross > maxCrossSpan) maxCrossSpan = cross;
    }

    final rects = <String, Rect>{};
    var mainCursor = pad;
    for (var idx = 0; idx < orderedRanks.length; idx++) {
      final r = orderedRanks[idx];
      final ids = layers[r] ?? const <String>[];
      if (ids.isEmpty) continue;
      final span = rankCrossSpan[r] ?? 0.0;
      final thick = rankMainThickness[r] ?? 40.0;
      var crossCursor = pad + (maxCrossSpan - span) * 0.5;
      for (final id in ids) {
        final sz = boxSizes[id]!;
        if (horizontal) {
          final x = mainCursor + (thick - sz.width) * 0.5;
          rects[id] = Rect.fromLTWH(x, crossCursor, sz.width, sz.height);
          crossCursor += sz.height + siblingGap;
        } else {
          final y = mainCursor + (thick - sz.height) * 0.5;
          rects[id] = Rect.fromLTWH(crossCursor, y, sz.width, sz.height);
          crossCursor += sz.width + siblingGap;
        }
      }
      mainCursor += thick + (idx + 1 < orderedRanks.length ? rankGap : 0);
    }

    final totalW = horizontal ? (mainCursor + pad) : (maxCrossSpan + pad * 2);
    final totalH = horizontal ? (maxCrossSpan + pad * 2) : (mainCursor + pad);

    return _FlowchartLayout(
      size: Size(math.max(160, totalW), math.max(90, totalH)),
      horizontal: horizontal,
      nodeRects: rects,
      nodes: diagram.nodes,
      edges: diagram.edges,
      subgraphs: diagram.subgraphs,
    );
  }
}

class _FlowchartDiagramPainter extends CustomPainter {
  const _FlowchartDiagramPainter({
    required this.layout,
    required this.tokens,
  });

  final _FlowchartLayout layout;
  final GrassBagTokens tokens;

  @override
  void paint(Canvas canvas, Size size) {
    final edgeColor = tokens.isDark ? tokens.text2 : tokens.text2.withValues(alpha: 0.85);
    final nodeFill = Paint()
      ..color = tokens.isDark
          ? Color.lerp(tokens.cardSolid, tokens.primary, 0.14)!
          : Color.lerp(Colors.white, tokens.primarySoft, 0.35)!;
    final nodeBorder = Paint()
      ..color = tokens.primary.withValues(alpha: tokens.isDark ? 0.62 : 0.48)
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.25;

    // 0. Draw subgraph cluster frames behind edges & nodes
    for (final sg in layout.subgraphs) {
      Rect? bounds;
      for (final nid in sg.nodeIds) {
        final r = layout.nodeRects[nid];
        if (r == null) continue;
        bounds = bounds == null ? r : bounds.expandToInclude(r);
      }
      if (bounds == null) continue;
      final clusterRect = Rect.fromLTRB(
        math.max(2.0, bounds.left - 10.0),
        math.max(2.0, bounds.top - (sg.title.isNotEmpty ? 22.0 : 10.0)),
        bounds.right + 10.0,
        bounds.bottom + 10.0,
      );
      final clusterRr = RRect.fromRectAndRadius(clusterRect, const Radius.circular(12));
      canvas.drawRRect(
        clusterRr,
        Paint()..color = tokens.primary.withValues(alpha: tokens.isDark ? 0.08 : 0.05),
      );
      canvas.drawRRect(
        clusterRr,
        Paint()
          ..color = tokens.primary.withValues(alpha: tokens.isDark ? 0.28 : 0.22)
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1.0,
      );
      if (sg.title.isNotEmpty) {
        final sgTp = TextPainter(
          text: TextSpan(
            text: sg.title,
            style: TextStyle(
              fontSize: 10.5,
              fontWeight: FontWeight.w700,
              color: tokens.text3,
            ),
          ),
          maxLines: 1,
          ellipsis: '…',
          textDirection: TextDirection.ltr,
        )..layout(maxWidth: math.max(40.0, clusterRect.width - 16.0));
        sgTp.paint(canvas, Offset(clusterRect.left + 8.0, clusterRect.top + 4.0));
      }
    }

    // 1. Draw edges first
    for (final e in layout.edges) {
      final fromRect = layout.nodeRects[e.from];
      final toRect = layout.nodeRects[e.to];
      if (fromRect == null || toRect == null) continue;

      final paint = Paint()
        ..color = edgeColor
        ..style = PaintingStyle.stroke
        ..strokeWidth = e.thick ? 2.2 : 1.4
        ..strokeCap = StrokeCap.round;

      Offset start;
      Offset end;
      Offset c1;
      Offset c2;

      if (e.from == e.to) {
        start = Offset(fromRect.right, fromRect.center.dy - 6);
        end = Offset(fromRect.right, fromRect.center.dy + 6);
        c1 = Offset(fromRect.right + 34, fromRect.top - 14);
        c2 = Offset(fromRect.right + 34, fromRect.bottom + 14);
      } else if (layout.horizontal) {
        final forward = toRect.center.dx >= fromRect.center.dx;
        start = Offset(forward ? fromRect.right : fromRect.left, fromRect.center.dy);
        end = Offset(forward ? toRect.left : toRect.right, toRect.center.dy);
        final midX = (start.dx + end.dx) * 0.5;
        c1 = Offset(midX, start.dy);
        c2 = Offset(midX, end.dy);
      } else {
        final downward = toRect.center.dy >= fromRect.center.dy;
        start = Offset(fromRect.center.dx, downward ? fromRect.bottom : fromRect.top);
        end = Offset(toRect.center.dx, downward ? toRect.top : toRect.bottom);
        final midY = (start.dy + end.dy) * 0.5;
        c1 = Offset(start.dx, midY);
        c2 = Offset(end.dx, midY);
      }

      final path = Path()
        ..moveTo(start.dx, start.dy)
        ..cubicTo(c1.dx, c1.dy, c2.dx, c2.dy, end.dx, end.dy);

      if (e.dashed) {
        _drawDashedPath(canvas, path, paint);
      } else {
        canvas.drawPath(path, paint);
      }

      if (e.directed) {
        final dir = (end - c2).distance > 0.5 ? (end - c2) : (end - start);
        _drawArrowhead(canvas, end, dir, edgeColor);
      }

      if (e.label.isNotEmpty) {
        final mid = Offset(
          0.125 * start.dx + 0.375 * c1.dx + 0.375 * c2.dx + 0.125 * end.dx,
          0.125 * start.dy + 0.375 * c1.dy + 0.375 * c2.dy + 0.125 * end.dy,
        );
        final tp = TextPainter(
          text: TextSpan(
            text: e.label,
            style: TextStyle(
              fontSize: 10.5,
              fontWeight: FontWeight.w600,
              color: tokens.text2,
            ),
          ),
          textDirection: TextDirection.ltr,
          maxLines: 2,
        )..layout(maxWidth: 130);
        final pillRect = RRect.fromRectAndRadius(
          Rect.fromCenter(center: mid, width: tp.width + 10, height: tp.height + 5),
          const Radius.circular(6),
        );
        canvas.drawRRect(pillRect, Paint()..color = tokens.cardSolid);
        canvas.drawRRect(
          pillRect,
          Paint()
            ..color = tokens.sepStrong
            ..style = PaintingStyle.stroke
            ..strokeWidth = 0.7,
        );
        tp.paint(canvas, Offset(mid.dx - tp.width * 0.5, mid.dy - tp.height * 0.5));
      }
    }

    // 2. Draw nodes on top
    for (final entry in layout.nodeRects.entries) {
      final node = layout.nodes[entry.key]!;
      final rect = entry.value;
      switch (node.shape) {
        case _MermaidNodeShape.diamond:
          final p = Path()
            ..moveTo(rect.center.dx, rect.top)
            ..lineTo(rect.right, rect.center.dy)
            ..lineTo(rect.center.dx, rect.bottom)
            ..lineTo(rect.left, rect.center.dy)
            ..close();
          canvas.drawPath(p, nodeFill);
          canvas.drawPath(p, nodeBorder);
        case _MermaidNodeShape.circle:
          canvas.drawOval(rect, nodeFill);
          canvas.drawOval(rect, nodeBorder);
        case _MermaidNodeShape.stadium:
          final rr = RRect.fromRectAndRadius(rect, Radius.circular(rect.height * 0.5));
          canvas.drawRRect(rr, nodeFill);
          canvas.drawRRect(rr, nodeBorder);
        case _MermaidNodeShape.rect:
          final rr = RRect.fromRectAndRadius(rect, const Radius.circular(6));
          canvas.drawRRect(rr, nodeFill);
          canvas.drawRRect(rr, nodeBorder);
        case _MermaidNodeShape.round:
          final rr = RRect.fromRectAndRadius(rect, const Radius.circular(11));
          canvas.drawRRect(rr, nodeFill);
          canvas.drawRRect(rr, nodeBorder);
      }

      final tp = TextPainter(
        text: TextSpan(
          text: node.label,
          style: TextStyle(
            fontSize: 12.2,
            fontWeight: FontWeight.w600,
            height: 1.32,
            color: tokens.text,
          ),
        ),
        textAlign: TextAlign.center,
        textDirection: TextDirection.ltr,
      )..layout(maxWidth: math.max(24, rect.width - 14));
      tp.paint(
        canvas,
        Offset(rect.center.dx - tp.width * 0.5, rect.center.dy - tp.height * 0.5),
      );
    }
  }

  @override
  bool shouldRepaint(covariant _FlowchartDiagramPainter oldDelegate) =>
      oldDelegate.layout != layout || oldDelegate.tokens.isDark != tokens.isDark;
}

class _SequenceDiagramPainter extends CustomPainter {
  const _SequenceDiagramPainter({
    required this.diagram,
    required this.tokens,
  });

  final _ParsedMermaid diagram;
  final GrassBagTokens tokens;

  static const double _colWidth = 136.0;
  static const double _headerHeight = 36.0;
  static const double _rowHeight = 44.0;
  static const double _pad = 18.0;

  static Size computeSize(_ParsedMermaid d) {
    final cols = math.max(1, d.participants.length);
    final rows = math.max(1, d.messages.length);
    return Size(
      cols * _colWidth + _pad * 2,
      _headerHeight * 2 + rows * _rowHeight + _pad * 2 + 16,
    );
  }

  @override
  void paint(Canvas canvas, Size size) {
    final participants = diagram.participants;
    if (participants.isEmpty) return;

    final colCenterX = <String, double>{};
    for (var i = 0; i < participants.length; i++) {
      colCenterX[participants[i]] = _pad + i * _colWidth + _colWidth * 0.5;
    }

    final boxFill = Paint()
      ..color = tokens.isDark
          ? Color.lerp(tokens.cardSolid, tokens.primary, 0.16)!
          : Color.lerp(Colors.white, tokens.primarySoft, 0.38)!;
    final boxBorder = Paint()
      ..color = tokens.primary.withValues(alpha: 0.55)
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.2;
    final lifelinePaint = Paint()
      ..color = tokens.sepStrong
      ..strokeWidth = 1.1;

    final topBoxBottom = _pad + _headerHeight;
    final botBoxTop = size.height - _pad - _headerHeight;

    void drawActorHeader(String id, double topY) {
      final cx = colCenterX[id]!;
      final label = diagram.participantLabels[id] ?? id;
      final rect = RRect.fromRectAndRadius(
        Rect.fromCenter(
          center: Offset(cx, topY + _headerHeight * 0.5),
          width: _colWidth - 18,
          height: _headerHeight,
        ),
        const Radius.circular(9),
      );
      canvas.drawRRect(rect, boxFill);
      canvas.drawRRect(rect, boxBorder);
      final tp = TextPainter(
        text: TextSpan(
          text: label,
          style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: tokens.text),
        ),
        maxLines: 1,
        ellipsis: '…',
        textAlign: TextAlign.center,
        textDirection: TextDirection.ltr,
      )..layout(maxWidth: _colWidth - 28);
      tp.paint(canvas, Offset(cx - tp.width * 0.5, topY + (_headerHeight - tp.height) * 0.5));
    }

    // Lifelines + top/bottom participant boxes
    for (final p in participants) {
      final cx = colCenterX[p]!;
      final linePath = Path()
        ..moveTo(cx, topBoxBottom)
        ..lineTo(cx, botBoxTop);
      _drawDashedPath(canvas, linePath, lifelinePaint);
      drawActorHeader(p, _pad);
      drawActorHeader(p, botBoxTop);
    }

    // Messages
    final arrowColor = tokens.text;
    for (var i = 0; i < diagram.messages.length; i++) {
      final msg = diagram.messages[i];
      final y = topBoxBottom + 24 + i * _rowHeight;
      final x1 = colCenterX[msg.from] ?? _pad;
      final x2 = colCenterX[msg.to] ?? x1;

      if (msg.isNote) {
        final cx = (x1 + x2) * 0.5;
        final w = (x2 - x1).abs() + 104;
        final rrect = RRect.fromRectAndRadius(
          Rect.fromCenter(center: Offset(cx, y), width: w, height: 28),
          const Radius.circular(7),
        );
        canvas.drawRRect(rrect, Paint()..color = tokens.warnSoft);
        canvas.drawRRect(
          rrect,
          Paint()
            ..color = tokens.warn.withValues(alpha: 0.45)
            ..style = PaintingStyle.stroke
            ..strokeWidth = 0.9,
        );
        final tp = TextPainter(
          text: TextSpan(
            text: msg.text,
            style: TextStyle(fontSize: 11, fontWeight: FontWeight.w500, color: tokens.text),
          ),
          maxLines: 1,
          ellipsis: '…',
          textDirection: TextDirection.ltr,
        )..layout(maxWidth: w - 14);
        tp.paint(canvas, Offset(cx - tp.width * 0.5, y - tp.height * 0.5));
        continue;
      }

      final linePaint = Paint()
        ..color = arrowColor.withValues(alpha: 0.85)
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.35;

      if ((x2 - x1).abs() < 1.0) {
        final loop = Path()
          ..moveTo(x1, y - 6)
          ..lineTo(x1 + 32, y - 6)
          ..lineTo(x1 + 32, y + 10)
          ..lineTo(x1, y + 10);
        if (msg.dashed) {
          _drawDashedPath(canvas, loop, linePaint);
        } else {
          canvas.drawPath(loop, linePaint);
        }
        _drawArrowhead(canvas, Offset(x1, y + 10), const Offset(-1, 0), arrowColor);
      } else {
        final p = Path()
          ..moveTo(x1, y)
          ..lineTo(x2, y);
        if (msg.dashed) {
          _drawDashedPath(canvas, p, linePaint);
        } else {
          canvas.drawPath(p, linePaint);
        }
        _drawArrowhead(canvas, Offset(x2, y), Offset(x2 - x1, 0), arrowColor);
      }

      if (msg.text.isNotEmpty) {
        final midX = (x2 - x1).abs() < 1.0 ? x1 + 38 : (x1 + x2) * 0.5;
        final tp = TextPainter(
          text: TextSpan(
            text: msg.text,
            style: TextStyle(fontSize: 11, fontWeight: FontWeight.w500, color: tokens.text2),
          ),
          maxLines: 1,
          ellipsis: '…',
          textDirection: TextDirection.ltr,
        )..layout(maxWidth: math.max(110, (x2 - x1).abs() - 12));
        final dx = (x2 - x1).abs() < 1.0 ? midX : midX - tp.width * 0.5;
        final bgRect = Rect.fromLTWH(dx - 3, y - tp.height - 5, tp.width + 6, tp.height + 2);
        canvas.drawRect(bgRect, Paint()..color = tokens.cardSolid.withValues(alpha: 0.86));
        tp.paint(canvas, Offset(dx, y - tp.height - 4));
      }
    }
  }

  @override
  bool shouldRepaint(covariant _SequenceDiagramPainter oldDelegate) =>
      oldDelegate.diagram != diagram || oldDelegate.tokens.isDark != tokens.isDark;
}

class _MermaidPieChart extends StatelessWidget {
  const _MermaidPieChart({
    required this.diagram,
    required this.tokens,
  });

  final _ParsedMermaid diagram;
  final GrassBagTokens tokens;

  static const List<Color> _palette = <Color>[
    Color(0xFF3B82F6),
    Color(0xFF10B981),
    Color(0xFFF59E0B),
    Color(0xFF8B5CF6),
    Color(0xFFEC4899),
    Color(0xFF06B6D4),
  ];

  @override
  Widget build(BuildContext context) {
    final total = diagram.pieSlices.fold<double>(0, (s, item) => s + item.value);
    return Padding(
      padding: const EdgeInsets.all(14),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (diagram.title.isNotEmpty) ...[
            Text(
              diagram.title,
              style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600, color: tokens.text),
            ),
            const SizedBox(height: 12),
          ],
          Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              CustomPaint(
                size: const Size(124, 124),
                painter: _PieDonutPainter(
                  slices: diagram.pieSlices,
                  total: total,
                  palette: _palette,
                ),
              ),
              const SizedBox(width: 18),
              Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  for (var i = 0; i < diagram.pieSlices.length; i++)
                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: 3),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Container(
                            width: 10,
                            height: 10,
                            decoration: BoxDecoration(
                              color: _palette[i % _palette.length],
                              borderRadius: BorderRadius.circular(3),
                            ),
                          ),
                          const SizedBox(width: 7),
                          Text(
                            '${diagram.pieSlices[i].label} (${total > 0 ? ((diagram.pieSlices[i].value / total) * 100).toStringAsFixed(1) : '0'}%)',
                            style: TextStyle(fontSize: 12, color: tokens.text2),
                          ),
                        ],
                      ),
                    ),
                ],
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _PieDonutPainter extends CustomPainter {
  const _PieDonutPainter({
    required this.slices,
    required this.total,
    required this.palette,
  });

  final List<({String label, double value})> slices;
  final double total;
  final List<Color> palette;

  @override
  void paint(Canvas canvas, Size size) {
    if (total <= 0) return;
    final rect = Offset.zero & size;
    var startAngle = -math.pi / 2;
    for (var i = 0; i < slices.length; i++) {
      final sweep = (slices[i].value / total) * math.pi * 2;
      final paint = Paint()
        ..color = palette[i % palette.length]
        ..style = PaintingStyle.stroke
        ..strokeWidth = 24;
      canvas.drawArc(rect.deflate(14), startAngle, math.max(0.02, sweep - 0.03), false, paint);
      startAngle += sweep;
    }
  }

  @override
  bool shouldRepaint(covariant _PieDonutPainter oldDelegate) =>
      oldDelegate.slices != slices || oldDelegate.total != total;
}

void _drawDashedPath(Canvas canvas, Path path, Paint paint) {
  for (final metric in path.computeMetrics()) {
    var dist = 0.0;
    while (dist < metric.length) {
      final next = math.min(dist + 5.0, metric.length);
      canvas.drawPath(metric.extractPath(dist, next), paint);
      dist = next + 4.0;
    }
  }
}

void _drawArrowhead(Canvas canvas, Offset tip, Offset direction, Color color) {
  final len = direction.distance;
  if (len <= 0.001) return;
  final ux = direction.dx / len;
  final uy = direction.dy / len;
  const size = 7.0;
  const halfW = 3.8;
  final bx = tip.dx - ux * size;
  final by = tip.dy - uy * size;
  final p = Path()
    ..moveTo(tip.dx, tip.dy)
    ..lineTo(bx - uy * halfW, by + ux * halfW)
    ..lineTo(bx + uy * halfW, by - ux * halfW)
    ..close();
  canvas.drawPath(p, Paint()..color = color);
}
