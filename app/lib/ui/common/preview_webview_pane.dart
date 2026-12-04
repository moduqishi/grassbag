import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:webview_flutter/webview_flutter.dart';

import '../../services/native_bridge.dart';
import '../../theme/grassbag_glass.dart';
import '../../theme/grassbag_theme.dart';
import '../web/web_embed.dart';
import 'preview_highlight_utils.dart';

bool get _isWebViewPlatformReady => WebViewPlatform.instance != null;

/// Safe inline HTML previewer powered by `webview_flutter` on Android/iOS/macOS,
/// gracefully falling back to a readable structured text preview on platforms
/// without a native WebView (e.g. headless widget tests or Linux).
class HtmlWebPreviewPane extends StatefulWidget {
  const HtmlWebPreviewPane({
    super.key,
    required this.html,
    required this.isDark,
  });

  final String html;
  final bool isDark;

  @override
  State<HtmlWebPreviewPane> createState() => _HtmlWebPreviewPaneState();
}

class _HtmlWebPreviewPaneState extends State<HtmlWebPreviewPane> {
  WebViewController? _controller;
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    _initController();
  }

  @override
  void didUpdateWidget(covariant HtmlWebPreviewPane oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.html != widget.html && _controller != null) {
      setState(() => _loading = true);
      _controller!.loadHtmlString(_prepareHtml(widget.html));
    }
  }

  static String _prepareHtml(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) {
      return '<!doctype html><html><body style="font-family:-apple-system,sans-serif;padding:24px;color:#888">Empty HTML document</body></html>';
    }
    final lower = trimmed.toLowerCase();
    final hasHtmlTag = lower.contains('<html') || lower.contains('<!doctype');
    final hasViewport = lower.contains('name="viewport"') || lower.contains("name='viewport'");
    const viewportMeta =
        '<meta name="viewport" content="width=device-width, initial-scale=1.0, maximum-scale=3.0">';
    if (!hasHtmlTag) {
      return '<!doctype html><html><head><meta charset="utf-8">$viewportMeta'
          '<style>body{font-family:-apple-system,BlinkMacSystemFont,"Segoe UI",Roboto,sans-serif;margin:16px;line-height:1.6;word-break:break-word;}img,svg,table,pre{max-width:100%;height:auto;}</style>'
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

  void _initController() {
    if (!_isWebViewPlatformReady) {
      _loading = false;
      return;
    }
    try {
      final ctrl = WebViewController()
        ..setJavaScriptMode(JavaScriptMode.unrestricted)
        ..setBackgroundColor(widget.isDark ? const Color(0xFF141820) : Colors.white)
        ..setNavigationDelegate(
          NavigationDelegate(
            onPageFinished: (_) {
              if (mounted) setState(() => _loading = false);
            },
            onWebResourceError: (_) {
              if (mounted) setState(() => _loading = false);
            },
            onNavigationRequest: (request) {
              final url = request.url.trim();
              if (url == 'about:blank' ||
                  url.startsWith('data:') ||
                  url.startsWith('blob:') ||
                  url.startsWith('#')) {
                return NavigationDecision.navigate;
              }
              if (url.startsWith('http://') || url.startsWith('https://')) {
                if (!openUrlInNewTab(url) && GrassBagNativeBridge.instance.isAndroidNative) {
                  GrassBagNativeBridge.instance.openExternalUrl(url);
                }
                return NavigationDecision.prevent;
              }
              return NavigationDecision.prevent;
            },
          ),
        )
        ..loadHtmlString(_prepareHtml(widget.html));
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
    if (_controller == null) {
      final fallbackText = _extractReadableFallbackText(widget.html);
      return ListView(
        padding: const EdgeInsets.all(14),
        physics: const BouncingScrollPhysics(),
        children: [
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
            margin: const EdgeInsets.only(bottom: 10),
            decoration: BoxDecoration(
              color: t.primarySoft.withValues(alpha: 0.45),
              borderRadius: BorderRadius.circular(10),
              border: Border.all(color: t.primary.withValues(alpha: 0.25), width: 0.7),
            ),
            child: Row(
              children: [
                Icon(CupertinoIcons.globe, size: 14, color: t.primary),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    '当前环境未挂载原生 WebView，已展示 HTML 文本结构预览（可切换源码查看完整 HTML）',
                    style: TextStyle(fontSize: 11.5, color: t.text2),
                  ),
                ),
              ],
            ),
          ),
          SelectableText(
            fallbackText,
            style: TextStyle(fontSize: 13.5, height: 1.56, color: t.text),
          ),
        ],
      );
    }

    return Stack(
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
        ..setBackgroundColor(Colors.transparent)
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
  WebViewController? _controller;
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
    if (hint != null && hint.trim().isNotEmpty) return hint.trim();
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
      _initController();
    } else {
      _loading = false;
    }
  }

  void _initController() {
    try {
      final mime = inferMediaMime(widget.filename, widget.mimeType, widget.isVideo);
      final b64 = base64Encode(widget.bytes);
      final bg = widget.isDark ? '#11151d' : '#f4f6fa';
      final fg = widget.isDark ? '#e6edf3' : '#1f2937';
      final safeName = const HtmlEscape().convert(widget.filename);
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

      final ctrl = WebViewController()
        ..setJavaScriptMode(JavaScriptMode.unrestricted)
        ..setBackgroundColor(widget.isDark ? const Color(0xFF11151D) : const Color(0xFFF4F6FA))
        ..setNavigationDelegate(
          NavigationDelegate(
            onPageFinished: (_) {
              if (mounted) setState(() => _loading = false);
            },
            onNavigationRequest: (req) =>
                req.url == 'about:blank' ? NavigationDecision.navigate : NavigationDecision.prevent,
          ),
        )
        ..loadHtmlString(html);
      _controller = ctrl;
    } catch (_) {
      _controller = null;
      _loading = false;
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
