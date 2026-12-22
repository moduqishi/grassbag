import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/cupertino.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/physics.dart';
import 'package:flutter/rendering.dart' show ScrollDirection;
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:gbridge_client/gbridge_client.dart';
import 'package:liquid_glass_widgets/liquid_glass_widgets.dart';

import '../../services/native_bridge.dart';
import '../../state/app_state.dart';
import '../../theme/grassbag_glass.dart';
import '../../theme/grassbag_theme.dart';
import '../common/file_preview_sheet.dart';
import '../common/grassbag_sheets.dart';
import '../common/live_port_preview_sheet.dart';
import '../common/temporary_attachment_image.dart';
import '../common/preview_highlight_utils.dart';
import '../common/preview_webview_pane.dart';
import '../sdui/sdui_renderer.dart';
import '../web/deepseek_signin_page.dart';
import '../web/web_embed.dart';
import 'latex_math_view.dart';
import 'thinking_process_timeline.dart';

/// Byte-budgeted true LRU cache (max 24 MiB / 48 items) for base64-decoded user image
/// attachments so 42Hz streaming rebuilds never re-decode large payloads or OOM on photos.
final Map<String, Uint8List> _decodedAttachmentBytesCache = <String, Uint8List>{};
int _decodedAttachmentCacheBytes = 0;
// Invalidate late isolate decodes and preview loads *before* clearing
// private bytes. An ordinary memory-pressure eviction need not retire a view.
int _attachmentLoadEpoch = 0;
const int _kMaxAttachmentCacheEntries = 48;
const int _kMaxAttachmentCacheBytes = 24 * 1024 * 1024;
const int _kAsyncDecodeThresholdChars = 64 * 1024;

// Cross-mount bounded LRU caches so downward/upward scroll recycling NEVER cold-parses
// Markdown blocks, syntax-highlighted code spans, LaTeX formatting, or table column widths!
final Map<String, List<_RawMdBlock>> _mdBlockSplitLru = <String, List<_RawMdBlock>>{};
final Map<String, List<InlineSpan>> _mdInlineSpansLru = <String, List<InlineSpan>>{};
final Map<String, String> _latexReadableLru = <String, String>{};
final Map<String, TextSpan> _codeHighlightSpanLru = <String, TextSpan>{};
final Map<String, List<double>> _tableRawWidthsLru = <String, List<double>>{};

const int _kMaxMdBlockSplitLru = 96;
const int _kMaxMdInlineSpansLru = 320;
const int _kMaxLatexReadableLru = 160;
const int _kMaxCodeHighlightSpanLru = 96;
const int _kMaxTableRawWidthsLru = 64;

V? _lruGet<V>(Map<String, V> cache, String key) {
  final hit = cache.remove(key);
  if (hit != null) {
    cache[key] = hit;
  }
  return hit;
}

void _lruPut<V>(Map<String, V> cache, String key, V value, int maxEntries) {
  cache.remove(key);
  cache[key] = value;
  while (cache.length > maxEntries) {
    cache.remove(cache.keys.first);
  }
}

@visibleForTesting
int get debugMdBlockSplitCacheLength => _mdBlockSplitLru.length;

@visibleForTesting
int get debugCodeHighlightCacheLength => _codeHighlightSpanLru.length;

@visibleForTesting
int get debugMdInlineSpansCacheLength => _mdInlineSpansLru.length;

void _clearMarkdownAndCodeRenderLrus() {
  _mdBlockSplitLru.clear();
  _mdInlineSpansLru.clear();
  _latexReadableLru.clear();
  _codeHighlightSpanLru.clear();
  _tableRawWidthsLru.clear();
  clearLatexAstCacheForTest();
}

@visibleForTesting
void clearPreviewRenderCachesForTest() => _clearMarkdownAndCodeRenderLrus();

@visibleForTesting
int snapStreamingRevealBoundaryForTest(String text, int rawNext) =>
    _AssistantBodyState._snapRevealBoundary(text, rawNext, text.length);

/// Parsed local development server URL target eligible for in-app Live Port Preview.
@immutable
class LocalDevServerTarget {
  const LocalDevServerTarget({
    required this.port,
    required this.initialPath,
    required this.originalUrl,
  });

  final int port;
  final String initialPath;
  final String originalUrl;

  @override
  bool operator ==(Object other) =>
      other is LocalDevServerTarget &&
      other.port == port &&
      other.initialPath == initialPath &&
      other.originalUrl == originalUrl;

  @override
  int get hashCode => Object.hash(port, initialPath, originalUrl);

  @override
  String toString() =>
      'LocalDevServerTarget(port: $port, initialPath: $initialPath, originalUrl: $originalUrl)';
}

final RegExp _localDevServerControlCharsRe = RegExp(r'[\x00-\x1F\x7F]');
final RegExp _localDevServerExactRe = RegExp(
  r'^https?://(?:localhost|127\.0\.0\.1|0\.0\.0\.0|\[::1\]):(\d{1,5})([/?#].*)?$',
  caseSensitive: false,
);
final RegExp _localDevServerUrlScanRe = RegExp(
  r'''https?://(?:localhost|127\.0\.0\.1|0\.0\.0\.0|\[::1\]):\d{1,5}(?:[^\s<>"'`\x00-\x1F\x7F]*)''',
  caseSensitive: false,
);

/// Parses a local development server URL (`http(s)://localhost:<port>...`,
/// `127.0.0.1`, `0.0.0.0`, or `[::1]` with an explicit valid port `1..65535`).
///
/// Returns `null` for external hosts, missing/invalid ports, userinfo URLs,
/// non-HTTP(S) schemes, or control-character payloads.
LocalDevServerTarget? parseLocalDevServerUrl(String rawUrl) {
  if (rawUrl.isEmpty || _localDevServerControlCharsRe.hasMatch(rawUrl)) {
    return null;
  }
  final trimmed = rawUrl.trim();
  if (trimmed.isEmpty) return null;
  final match = _localDevServerExactRe.firstMatch(trimmed);
  if (match == null) return null;
  final port = int.tryParse(match.group(1) ?? '');
  if (port == null || port < 1 || port > 65535) return null;

  final uri = Uri.tryParse(trimmed);
  if (uri == null || !uri.hasScheme || !uri.hasAuthority || uri.userInfo.isNotEmpty) {
    return null;
  }
  final rawTail = match.group(2) ?? '/';
  final candidatePath = rawTail.startsWith('/') ? rawTail : '/$rawTail';
  final safePath = sanitizeLivePortInitialPath(candidatePath);
  return LocalDevServerTarget(
    port: port,
    initialPath: safePath,
    originalUrl: trimmed,
  );
}

/// Extracts unique local dev server targets (deduplicated by port, preserving
/// first-seen order) from command/tool output text (e.g. Vite/Next.js/Flutter Web logs).
List<LocalDevServerTarget> extractLocalDevServerTargets(String rawText) {
  if (rawText.isEmpty || !rawText.contains('://')) {
    return const <LocalDevServerTarget>[];
  }
  final clean = _stripAnsiEscapes(rawText);
  final seenPorts = <int>{};
  final results = <LocalDevServerTarget>[];
  for (final m in _localDevServerUrlScanRe.allMatches(clean)) {
    var candidate = m.group(0) ?? '';
    while (candidate.isNotEmpty) {
      final last = candidate[candidate.length - 1];
      if ('.,;:!?'.contains(last)) {
        candidate = candidate.substring(0, candidate.length - 1);
      } else if (last == ')' &&
          '('.allMatches(candidate).length < ')'.allMatches(candidate).length) {
        candidate = candidate.substring(0, candidate.length - 1);
      } else if (last == ']' &&
          '['.allMatches(candidate).length < ']'.allMatches(candidate).length) {
        candidate = candidate.substring(0, candidate.length - 1);
      } else {
        break;
      }
    }
    final parsed = parseLocalDevServerUrl(candidate);
    if (parsed != null && seenPorts.add(parsed.port)) {
      results.add(parsed);
    }
  }
  return results;
}

Uint8List _decodeBase64Payload(String payload) {
  try {
    return base64Decode(payload);
  } catch (_) {
    return Uint8List(0);
  }
}

Uint8List? _getCachedAttachmentBytes(String key) {
  final hit = _decodedAttachmentBytesCache.remove(key);
  if (hit == null) return null;
  _decodedAttachmentBytesCache[key] = hit; // refresh LRU recency
  return hit;
}

void _putCachedAttachmentBytes(String key, Uint8List bytes) {
  final prev = _decodedAttachmentBytesCache.remove(key);
  if (prev != null) _decodedAttachmentCacheBytes -= prev.lengthInBytes;
  _decodedAttachmentBytesCache[key] = bytes;
  _decodedAttachmentCacheBytes += bytes.lengthInBytes;
  while ((_decodedAttachmentBytesCache.length > _kMaxAttachmentCacheEntries ||
          _decodedAttachmentCacheBytes > _kMaxAttachmentCacheBytes) &&
      _decodedAttachmentBytesCache.length > 1) {
    final oldestKey = _decodedAttachmentBytesCache.keys.first;
    final oldest = _decodedAttachmentBytesCache.remove(oldestKey);
    if (oldest != null) _decodedAttachmentCacheBytes -= oldest.lengthInBytes;
  }
}

/// Clears module-level decoded attachment bytes & typewriter reveal caches on host switch
/// (and optionally all parsed Markdown/code/LaTeX LRUs when closing a temporary chat)
/// so cached images, code spans, or turn offsets never linger in memory.
void clearTurnProcessCaches({bool includeMarkdownCaches = false, bool retireAttachmentLoads = false}) {
  if (retireAttachmentLoads) _attachmentLoadEpoch++;
  _decodedAttachmentBytesCache.clear();
  _decodedAttachmentCacheBytes = 0;
  _AssistantBodyState._revealedProgressByTurn.clear();
  _ToolStepRowState._toolStartedAtMs.clear();
  _ToolStepRowState._kDetailCache.clear();
  _ToolStepRowState._kDetailCacheChars.clear();
  _ToolStepRowState._kDetailCacheTotalChars = 0;
  if (includeMarkdownCaches) {
    _clearMarkdownAndCodeRenderLrus();
    _FencedCodeBlockState._persistedCodeExpandedState.clear();
  }
}

/// Decodes large (>64 KB) base64 image attachments off the UI thread via `compute`
/// so opening history or streaming turns with pasted photos never drops a frame.
Widget _attachmentThumbnailImage({
  required Uint8List bytes,
  required int edge,
  required Color iconColor,
  required ChatSessionScope? temporaryOwner,
}) {
  final placeholder = Center(
    child: Icon(CupertinoIcons.photo_fill, size: 20, color: iconColor),
  );
  if (temporaryOwner != null) {
    return TemporaryAttachmentRaster(
      owner: temporaryOwner,
      bytes: bytes,
      maxEdge: edge,
      fit: BoxFit.cover,
      fallback: placeholder,
    );
  }
  return Image.memory(
    bytes,
    fit: BoxFit.cover,
    gaplessPlayback: true,
    cacheWidth: edge,
    errorBuilder: (_, __, ___) => placeholder,
  );
}

/// Resolves the effective ambient glass tier and high-contrast flag for
/// chat-flow micro-surfaces (attachment rims, capsules, footnote blocks).
({GrassBagGlassTier tier, bool isSolid, bool isLiquid, bool highContrast})
    _resolveTurnGlassSpec(BuildContext context) {
  final tier = resolveAmbientGlassTier(context);
  final highContrast = MediaQuery.maybeHighContrastOf(context) ?? false;
  return (
    tier: tier,
    isSolid: tier == GrassBagGlassTier.solid,
    isLiquid: tier == GrassBagGlassTier.liquid,
    highContrast: highContrast,
  );
}

/// Wraps an attachment/image thumbnail in a delicate Fresnel specular glass rim
/// for `liquid` / `frosted` tiers, reserving hard solid outlines exclusively
/// for `solid` and `highContrast` accessibility modes.
Widget _wrapAttachmentThumbRim({
  required BuildContext context,
  required GrassBagTokens t,
  required double borderRadius,
  required double solidBorderWidth,
  required Widget child,
}) {
  final spec = _resolveTurnGlassSpec(context);
  if (spec.isSolid || spec.highContrast) {
    return DecoratedBox(
      position: DecorationPosition.foreground,
      decoration: ShapeDecoration(
        shape: RoundedSuperellipseBorder(
          borderRadius: BorderRadius.circular(borderRadius),
          side: BorderSide(
            color: spec.highContrast
                ? t.text.withValues(alpha: t.isDark ? 0.44 : 0.34)
                : t.sepStrong,
            width: spec.highContrast ? solidBorderWidth + 0.25 : solidBorderWidth,
          ),
        ),
      ),
      child: child,
    );
  }
  return CustomPaint(
    foregroundPainter: GrassBagFresnelRimPainter(
      isDark: t.isDark,
      borderRadius: borderRadius,
      frosted: spec.tier == GrassBagGlassTier.frosted,
      paintTopSheen: false,
      strokeWidth: spec.isLiquid ? 0.5 : 0.58,
    ),
    child: child,
  );
}

/// Builds a crisp neutral iOS 27 Liquid Glass `ShapeDecoration` using
/// `RoundedSuperellipseBorder` for chat-flow capsules, live subagent peek
/// strips, and Markdown footnote blocks — zero brand/dusk dirty tinting,
/// borderless in `liquid` / `frosted` tiers, and clean light hairlines in
/// `solid` / `highContrast`.
ShapeDecoration _buildTurnNeutralGlassDecoration({
  required BuildContext context,
  required GrassBagTokens t,
  required double borderRadius,
  Color? solidColor,
  double solidBorderWidth = 0.55,
}) {
  final spec = _resolveTurnGlassSpec(context);
  final Color fill;
  if (spec.isSolid || spec.highContrast) {
    fill = solidColor ?? t.fill1;
  } else if (t.isDark) {
    fill = Colors.white.withValues(alpha: spec.isLiquid ? 0.06 : 0.10);
  } else {
    fill = Colors.white.withValues(alpha: spec.isLiquid ? 0.58 : 0.78);
  }
  final BorderSide side;
  if (spec.highContrast) {
    side = BorderSide(
      color: t.text.withValues(alpha: t.isDark ? 0.42 : 0.30),
      width: solidBorderWidth + 0.25,
    );
  } else if (spec.isSolid) {
    side = BorderSide(color: t.sep, width: solidBorderWidth);
  } else {
    side = BorderSide.none;
  }
  return ShapeDecoration(
    color: fill,
    shape: RoundedSuperellipseBorder(
      borderRadius: BorderRadius.circular(borderRadius),
      side: side,
    ),
  );
}

/// Wraps a neutral glass surface with a delicate Fresnel specular rim when
/// rendered in `liquid` / `frosted` tiers (no-op in `solid` / `highContrast`).
Widget _wrapTurnNeutralFresnelRim({
  required BuildContext context,
  required GrassBagTokens t,
  required double borderRadius,
  bool innerWell = false,
  bool isPill = false,
  required Widget child,
}) {
  final spec = _resolveTurnGlassSpec(context);
  if (spec.isSolid || spec.highContrast) {
    return child;
  }
  return CustomPaint(
    foregroundPainter: GrassBagFresnelRimPainter(
      isDark: t.isDark,
      borderRadius: borderRadius,
      isPill: isPill,
      innerWell: innerWell,
      frosted: spec.tier == GrassBagGlassTier.frosted,
      paintTopSheen: false,
      strokeWidth: spec.isLiquid ? 0.48 : 0.56,
    ),
    child: child,
  );
}

class _AsyncAttachmentThumb extends ConsumerStatefulWidget {
  const _AsyncAttachmentThumb({
    required this.cacheKey,
    required this.payload,
    required this.title,
    required this.thumbCachePx,
    this.temporaryOwner,
  });

  final String cacheKey;
  final String payload;
  final String title;
  final int thumbCachePx;
  final ChatSessionScope? temporaryOwner;

  @override
  ConsumerState<_AsyncAttachmentThumb> createState() => _AsyncAttachmentThumbState();
}

class _AsyncAttachmentThumbState extends ConsumerState<_AsyncAttachmentThumb> {
  Uint8List? _bytes;
  bool _failed = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void didUpdateWidget(covariant _AsyncAttachmentThumb oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.cacheKey != widget.cacheKey || oldWidget.temporaryOwner != widget.temporaryOwner) {
      _bytes = null;
      _failed = false;
      _load();
    }
  }

  void _load() {
    final owner = widget.temporaryOwner;
    if (owner != null && owner != ref.read(appProvider).chatScope) return;
    final hit = owner == null ? _getCachedAttachmentBytes(widget.cacheKey) : null;
    if (hit != null) {
      _bytes = hit;
      return;
    }
    final key = widget.cacheKey;
    final epoch = _attachmentLoadEpoch;
    compute(_decodeBase64Payload, widget.payload).then((decoded) {
      if (!mounted || widget.cacheKey != key || epoch != _attachmentLoadEpoch ||
          widget.temporaryOwner != owner ||
          (owner != null && ref.read(appProvider).chatScope != owner)) {
        return;
      }
      if (owner == null && decoded.isNotEmpty) {
        _putCachedAttachmentBytes(key, decoded);
      }
      setState(() {
        if (decoded.isEmpty) {
          _failed = true;
        } else {
          _bytes = decoded;
        }
      });
    });
  }

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final bytes = _bytes;
    final owner = widget.temporaryOwner;
    return GestureDetector(
      onTap: bytes != null
          ? () => showImagePreviewDialog(
                context,
                bytes: bytes,
                title: widget.title,
                temporaryOwner: owner,
              )
          : null,
      child: SizedBox(
        width: 76,
        height: 76,
        child: _wrapAttachmentThumbRim(
          context: context,
          t: t,
          borderRadius: 12,
          solidBorderWidth: 0.7,
          child: ClipRSuperellipse(
            borderRadius: BorderRadius.circular(12),
            child: ColoredBox(
              color: t.fill1,
              child: bytes != null
                  ? _attachmentThumbnailImage(
                      bytes: bytes,
                      edge: widget.thumbCachePx,
                      iconColor: t.primary,
                      temporaryOwner: owner,
                    )
                  : Center(
                      child: _failed
                          ? Icon(CupertinoIcons.photo_fill, size: 20, color: t.text3)
                          : GrassBagActivityIndicator(radius: 8, color: t.text3),
                    ),
            ),
          ),
        ),
      ),
    );
  }
}

Map<String, dynamic>? _tryParseJsonMap(String raw) {
  final trimmed = raw.trim();
  if (!trimmed.startsWith('{') || !trimmed.endsWith('}')) return null;
  try {
    final decoded = jsonDecode(trimmed);
    if (decoded is Map) return Map<String, dynamic>.from(decoded);
  } catch (_) {}
  return null;
}

String _humanizeToolName(String name) {
  final n = name.toLowerCase().trim();
  switch (n) {
    case 'phone_batch':
      return '批量操控手机';
    case 'phone_scroll':
      return '滚动屏幕';
    case 'phone_virtual_display':
      return '虚拟屏控制';
    case 'phone_open':
      return '打开应用';
    case 'phone_tap':
      return '点击屏幕';
    case 'phone_long_press':
      return '长按元素';
    case 'phone_swipe':
      return '滑动屏幕';
    case 'phone_type':
      return '输入文本';
    case 'phone_screen':
      return '读取当前屏幕';
    case 'phone_screenshot':
      return '截取当前屏幕';
    case 'phone_apps':
      return '获取应用列表';
    case 'phone_key':
      return '模拟系统按键';
    case 'phone_intent':
      return '执行快捷动作';
    case 'phone_wait':
      return '等待界面响应';
    case 'phone_handoff':
      return '等待人工接管';
    case 'phone_return_app':
      return '返回 GrassBag';
    case 'todo_write':
    case 'todowrite':
      return '更新待办清单';
    case 'read':
    case 'read_file':
      return '读取文件';
    case 'write':
    case 'write_file':
    case 'create_file':
      return '写入文件';
    case 'edit':
    case 'edit_file':
    case 'apply_patch':
      return '编辑文件';
    case 'bash':
    case 'shell':
    case 'cmd':
    case 'exec':
    case 'terminal':
      return '执行终端命令';
    case 'grep':
    case 'search':
    case 'ripgrep':
      return '检索代码';
    case 'glob':
    case 'find':
    case 'find_files':
      return '查找文件';
    case 'ls':
    case 'list_dir':
    case 'list_directory':
    case 'listdir':
      return '浏览目录';
    case 'delete':
    case 'delete_file':
    case 'remove_file':
    case 'rm':
      return '删除文件';
    case 'subagent':
    case 'task':
    case 'delegate':
    case 'spawn_subagent':
      return '委派子代理';
    case 'ask_user':
    case 'user_questions':
      return '向你确认';
    case 'web_search':
      return '联网搜索';
    case 'web_fetch':
    case 'fetch_url':
      return '抓取网页';
    default:
      if (n.startsWith('phone_')) return '操控手机';
      if (n.startsWith('mcp__') || n.startsWith('mcp.')) {
        final parts = name.split(RegExp(r'__|[:./]')).where((p) => p.isNotEmpty).toList();
        return parts.length >= 2 ? 'MCP · ${parts.last}' : 'MCP 工具';
      }
      return name;
  }
}

String _humanizeToolDisplayTitle(ToolStep step) {
  final prefix = '${step.name} · ';
  final stripped = step.title.startsWith(prefix) && step.title.length > prefix.length
      ? step.title.substring(prefix.length).trim()
      : step.title.trim();
  final n = step.name.toLowerCase().trim();
  if (stripped.isNotEmpty && stripped.toLowerCase() != n) {
    return stripped;
  }
  final parsed = _tryParseJsonMap(step.summary);
  if (parsed != null) {
    final opened = (parsed['opened'] ?? parsed['label'] ?? parsed['appLabel'] ?? parsed['appName'] ?? '')
        .toString()
        .trim();
    if (opened.isNotEmpty) return opened;
    final pkg = (parsed['package'] ?? parsed['packageName'] ?? '').toString().trim();
    if (pkg.isNotEmpty) return pkg;
  }
  switch (n) {
    case 'phone_batch':
      return '连续动作';
    case 'phone_scroll':
      return '页面滚动';
    case 'phone_virtual_display':
      return '后台虚拟屏';
    case 'phone_open':
      return '目标应用';
    case 'phone_screen':
      return '当前界面';
    case 'phone_screenshot':
      return '当前屏幕';
    case 'phone_apps':
      return '已安装应用';
    case 'phone_return_app':
      return '回到 GrassBag';
    case 'phone_tap':
      return '屏幕元素';
    case 'phone_long_press':
      return '目标元素';
    case 'phone_swipe':
      return '屏幕滑动';
    case 'phone_type':
      return '文本输入';
    case 'phone_key':
      return '系统按键';
    case 'phone_wait':
      return '界面稳定';
    case 'phone_handoff':
      return '人工确认';
    case 'todo_write':
    case 'todowrite':
      return '任务进度';
    default:
      return stripped.isNotEmpty ? stripped : _humanizeToolName(step.name);
  }
}

String _humanizeSummaryPill(ToolStep step) {
  final raw = step.summary.trim();
  if (raw.isEmpty) return '';
  final looksJson = raw.startsWith('{') || raw.startsWith('[');
  if (!looksJson) return raw;
  final parsed = _tryParseJsonMap(raw);
  if (parsed == null) return '';
  if (parsed['ok'] == false || parsed['error'] != null) {
    final err = parsed['error'] ?? parsed['message'] ?? '失败';
    return err.toString().trim();
  }
  final n = step.name.toLowerCase().trim();
  if (n == 'phone_batch') {
    final done = parsed['completedSteps'];
    final total = parsed['totalSteps'];
    if (done is num && total is num) return '完成 ${done.round()}/${total.round()} 步';
    return parsed['ok'] == true ? '批量完成' : '';
  }
  if (n == 'phone_virtual_display') {
    return parsed['active'] == true ? '虚拟屏运行中' : '已完成';
  }
  if (n == 'phone_open') {
    final opened = (parsed['opened'] ?? parsed['label'] ?? '').toString().trim();
    return opened.isNotEmpty ? '已打开 $opened' : '已打开';
  }
  if (n == 'phone_screenshot') {
    if (parsed['width'] != null && parsed['height'] != null) {
      return '${parsed['width']}×${parsed['height']}';
    }
    return parsed['ok'] == true ? '截屏完成' : '';
  }
  if (n == 'phone_screen') {
    final nodes = parsed['nodes'];
    if (nodes is List) return '${nodes.length} 元素';
    return parsed['ok'] == true ? '已读取' : '';
  }
  if (n == 'phone_apps') {
    final apps = parsed['apps'];
    if (apps is List) return '${apps.length} 个应用';
    return parsed['ok'] == true ? '已列出' : '';
  }
  if (n == 'phone_return_app') {
    return parsed['ok'] == true ? '已返回' : '';
  }
  final msg = (parsed['summary'] ?? parsed['message'] ?? '').toString().trim();
  if (msg.isNotEmpty) return msg;
  if (n.startsWith('phone_') && parsed['ok'] == true) return '已完成';
  return '';
}

String _prettyFormatJsonIfApplicable(String raw) {
  final trimmed = raw.trim();
  if ((trimmed.startsWith('{') && trimmed.endsWith('}')) ||
      (trimmed.startsWith('[') && trimmed.endsWith(']'))) {
    try {
      return const JsonEncoder.withIndent('  ').convert(jsonDecode(trimmed));
    } catch (_) {}
  }
  return raw;
}

bool _isMostlyChinese(String text) {
  var cjk = 0;
  var letters = 0;
  var sampled = 0;
  for (final rune in text.runes) {
    if (rune >= 0x4E00 && rune <= 0x9FFF) {
      cjk++;
      letters++;
    } else if ((rune >= 0x41 && rune <= 0x5A) || (rune >= 0x61 && rune <= 0x7A)) {
      letters++;
    }
    if (++sampled >= 400 && letters >= 40) break;
  }
  return letters > 0 && (cjk / letters) >= 0.30;
}

/// Scoped in-chat search query propagated ONLY when search is open so idle turns do zero work.
class GrassBagChatSearchScope extends InheritedWidget {
  const GrassBagChatSearchScope({
    super.key,
    required this.query,
    this.activeTurnId,
    this.activeOccurrenceInTurn = -1,
    required super.child,
  });

  final String query;
  final String? activeTurnId;
  final int activeOccurrenceInTurn;

  static GrassBagChatSearchScope? maybeOf(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<GrassBagChatSearchScope>();

  @override
  bool updateShouldNotify(GrassBagChatSearchScope oldWidget) =>
      oldWidget.query != query ||
      oldWidget.activeTurnId != activeTurnId ||
      oldWidget.activeOccurrenceInTurn != activeOccurrenceInTurn;
}

/// Counts total case-insensitive occurrences of [query] across all visible surfaces of [turn]
/// (user prompt, assistant prose, intermediate prose, thinking text, and tool titles/summaries).
/// Returns relative vertical positions (`0.0..1.0`) for each occurrence inside [turn] so long
/// turns can scroll directly to the focused match!
List<double> locateSearchOccurrencesInTurn(NormalizedTurn turn, String query) {
  final q = query.trim().toLowerCase();
  if (q.isEmpty) return const [];
  final chunks = <({String text, int weight})>[];
  if (turn.userMessage != null && turn.userMessage!.text.isNotEmpty) {
    chunks.add((text: turn.userMessage!.text.toLowerCase(), weight: turn.userMessage!.text.length + 40));
  }
  for (final s in turn.steps) {
    if (s is ReasoningStep && s.text.isNotEmpty) {
      chunks.add((text: s.text.toLowerCase(), weight: math.min(600, s.text.length)));
    } else if (s is ToolStep) {
      final combined = '${s.name} ${s.title} ${s.summary}'.toLowerCase();
      chunks.add((text: combined, weight: 80));
    }
  }
  if (turn.assistantText.isNotEmpty) {
    chunks.add((text: turn.assistantText.toLowerCase(), weight: turn.assistantText.length + 120));
  }
  if (turn.errorMessage != null && turn.errorMessage!.isNotEmpty) {
    chunks.add((text: turn.errorMessage!.toLowerCase(), weight: turn.errorMessage!.length + 40));
  }
  final totalWeight = chunks.fold<int>(0, (acc, c) => acc + math.max(1, c.weight));
  if (totalWeight <= 0) return const [];

  final offsets = <double>[];
  var accWeight = 0;
  for (final c in chunks) {
    final len = c.text.length;
    if (len > 0) {
      var idx = c.text.indexOf(q);
      while (idx >= 0) {
        final localFrac = len > 0 ? (idx / len).clamp(0.0, 1.0) : 0.0;
        final globalFrac = ((accWeight + c.weight * localFrac) / totalWeight).clamp(0.0, 1.0);
        offsets.add(globalFrac);
        idx = c.text.indexOf(q, idx + q.length);
      }
    }
    accWeight += math.max(1, c.weight);
  }
  return offsets;
}

TextStyle _searchMatchHighlightStyle(GrassBagTokens t, {required bool active}) {
  final bg = active
      ? (t.isDark
          ? const Color(0xFFF59E0B).withValues(alpha: 0.44)
          : const Color(0xFFF59E0B).withValues(alpha: 0.38))
      : (t.isDark
          ? const Color(0xFFF59E0B).withValues(alpha: 0.22)
          : const Color(0xFFF59E0B).withValues(alpha: 0.19));
  return TextStyle(
    backgroundColor: bg,
    color: t.text,
    fontWeight: active ? FontWeight.w700 : null,
  );
}

List<InlineSpan> _buildHighlightedTextSpans(
  String text,
  String query,
  GrassBagTokens t, {
  bool isActiveTurn = false,
  TextStyle? baseStyle,
  TapGestureRecognizer? recognizer,
}) {
  final q = query.trim();
  if (q.isEmpty || text.isEmpty) {
    return [TextSpan(text: text, style: baseStyle, recognizer: recognizer)];
  }
  final lowerText = text.toLowerCase();
  final lowerQ = q.toLowerCase();
  var idx = lowerText.indexOf(lowerQ);
  if (idx < 0) {
    return [TextSpan(text: text, style: baseStyle, recognizer: recognizer)];
  }
  final hlStyle = (baseStyle ?? const TextStyle()).merge(
    _searchMatchHighlightStyle(t, active: isActiveTurn),
  );
  final out = <InlineSpan>[];
  var cursor = 0;
  while (idx >= 0) {
    if (idx > cursor) {
      out.add(TextSpan(
        text: text.substring(cursor, idx),
        style: baseStyle,
        recognizer: recognizer,
      ));
    }
    final end = idx + q.length;
    out.add(TextSpan(
      text: text.substring(idx, end),
      style: hlStyle,
      recognizer: recognizer,
    ));
    cursor = end;
    idx = lowerText.indexOf(lowerQ, cursor);
  }
  if (cursor < text.length) {
    out.add(TextSpan(
      text: text.substring(cursor),
      style: baseStyle,
      recognizer: recognizer,
    ));
  }
  return out;
}

TextSpan _applySearchHighlightToTextSpan(
  TextSpan span,
  String query,
  GrassBagTokens t, {
  required bool isActiveTurn,
}) {
  final q = query.trim();
  if (q.isEmpty) return span;
  List<InlineSpan>? nextChildren;
  if (span.children != null && span.children!.isNotEmpty) {
    nextChildren = <InlineSpan>[];
    for (final child in span.children!) {
      if (child is TextSpan) {
        nextChildren.add(
          _applySearchHighlightToTextSpan(child, q, t, isActiveTurn: isActiveTurn),
        );
      } else {
        nextChildren.add(child);
      }
    }
  }
  if (span.text != null && span.text!.isNotEmpty) {
    final highlighted = _buildHighlightedTextSpans(
      span.text!,
      q,
      t,
      isActiveTurn: isActiveTurn,
      baseStyle: span.style,
      recognizer: span.recognizer is TapGestureRecognizer
          ? span.recognizer as TapGestureRecognizer
          : null,
    );
    if (highlighted.length > 1 || nextChildren != null) {
      return TextSpan(
        style: span.style,
        children: [
          ...highlighted,
          if (nextChildren != null) ...nextChildren,
        ],
      );
    }
  }
  if (nextChildren != null) {
    return TextSpan(
      text: span.text,
      style: span.style,
      recognizer: span.recognizer,
      children: nextChildren,
    );
  }
  return span;
}

/// Converts Markdown prose to clean plain text for pasting into chat apps, emails, or docs.
String _stripMarkdownToPlainText(String md) {
  var out = md.replaceAll('\r\n', '\n');
  out = out.replaceAllMapped(
    RegExp(r'^```[^\n]*\n([\s\S]*?)^```[ \t]*$', multiLine: true),
    (m) => m.group(1)?.trimRight() ?? '',
  );
  out = out.replaceAllMapped(RegExp(r'!\[([^\]]*)\]\([^)]+\)'), (m) => m.group(1) ?? '');
  out = out.replaceAllMapped(RegExp(r'\[([^\]]+)\]\([^)]+\)'), (m) => m.group(1) ?? '');
  out = out.replaceAll(RegExp(r'^[ \t]{0,3}#{1,6}[ \t]+', multiLine: true), '');
  out = out.replaceAll(RegExp(r'^[ \t]*>[ \t]?', multiLine: true), '');
  out = out.replaceAllMapped(RegExp(r'`([^`\n]+)`'), (m) => m.group(1) ?? '');
  out = out.replaceAllMapped(RegExp(r'\*\*([^*]+)\*\*'), (m) => m.group(1) ?? '');
  out = out.replaceAllMapped(RegExp(r'__([^_]+)__'), (m) => m.group(1) ?? '');
  out = out.replaceAllMapped(RegExp(r'~~([^~]+)~~'), (m) => m.group(1) ?? '');
  out = out.replaceAllMapped(RegExp(r'(?<!\w)\*([^*\n]+)\*(?!\w)'), (m) => m.group(1) ?? '');
  out = out.replaceAll(RegExp(r'<br\s*/?>', caseSensitive: false), '\n');
  out = out.replaceAll(RegExp(r'\n{3,}'), '\n\n');
  return out.trim();
}

final RegExp _inlineWorkspaceFileExtRe = RegExp(
  r'^@?(?:\./|\.\./|/)?[A-Za-z0-9_.\-/]+\.(?:dart|ts|tsx|js|jsx|mjs|cjs|py|go|rs|kt|kts|java|swift|m|mm|c|cc|cpp|h|hpp|cs|rb|php|sh|zsh|bash|sql|json|yaml|yml|toml|xml|html|css|scss|less|md|mdx|txt|env|gradle|plist|proto|lock|cfg|ini|conf|vue|svelte)(?:(?::L?\d+(?:\s*-\s*L?\d+|:\d+)?)|(?:#L?\d+(?:-L?\d+)?))?$',
  caseSensitive: false,
);

/// Matches bare workspace relative/absolute paths with at least one directory slash
/// (e.g. `app/lib/main.dart:42:12`, `@lib/foo.dart:L10-L25`, `./scripts/run.sh`) in prose or stack traces.
final RegExp _bareDirectoryFilePathRe = RegExp(
  r'(?<![A-Za-z0-9_:/\\])(@?(?:\./|\.\./|/)?[A-Za-z0-9_.\-]+(?:/[A-Za-z0-9_.\-]+)+\.(?:dart|ts|tsx|js|jsx|mjs|cjs|py|go|rs|kt|kts|java|swift|m|mm|c|cc|cpp|h|hpp|cs|rb|php|sh|zsh|bash|sql|json|yaml|yml|toml|xml|html|css|scss|less|md|mdx|txt|env|gradle|plist|proto|lock|cfg|ini|conf|vue|svelte)(?:(?::L?\d+(?:-\s*L?\d+|:\d+)?)|(?:#L?\d+(?:-L?\d+)?))?)(?![A-Za-z0-9_/\-])',
  caseSensitive: false,
);

bool _looksLikeWorkspaceFilePath(String raw) {
  var s = raw.trim();
  if (s.startsWith('@')) s = s.substring(1);
  if (s.length < 3 || s.length > 180) return false;
  if (s.contains(' ') || s.contains('\t') || s.contains('\n')) return false;
  if (s.contains('://') || s.startsWith('-') || s.startsWith('http')) {
    return false;
  }
  return _inlineWorkspaceFileExtRe.hasMatch(s);
}

ScrollableState? _findNearestVerticalScrollable(BuildContext context) {
  ScrollableState? found;
  context.visitAncestorElements((element) {
    if (element is StatefulElement && element.state is ScrollableState) {
      final s = element.state as ScrollableState;
      final dir = s.axisDirection;
      if (dir == AxisDirection.down || dir == AxisDirection.up) {
        found = s;
        return false;
      }
    }
    return true;
  });
  return found;
}

/// Dispatches a coordinated viewport action up to `GrassBagShell`, falling back
/// cleanly to the nearest vertical [Scrollable] when hosted standalone (e.g. unit
/// tests or embedded preview surfaces).
void _dispatchThinkingViewportAction(
  BuildContext context, {
  required ThinkingViewportAction action,
  GlobalKey? anchorKey,
  bool isStreamingTurn = false,
}) {
  final notification = ThinkingViewportNotification(
    action: action,
    anchorKey: anchorKey,
    isStreamingTurn: isStreamingTurn,
  );
  notification.dispatch(context);
  if (notification.handled) return;

  final verticalScrollable = _findNearestVerticalScrollable(context);
  if (verticalScrollable == null) return;
  final reduceMotion = GrassBagMotion.reduceMotion(context);

  if (action == ThinkingViewportAction.followLiveTail) {
    void glideToTail({required int remainingPasses}) {
      if (!verticalScrollable.mounted) return;
      final pos = verticalScrollable.position;
      if (!pos.hasPixels || !pos.hasContentDimensions) return;
      // Respect user drag/fling ownership even in standalone scrollables.
      if (pos.isScrollingNotifier.value && pos.userScrollDirection != ScrollDirection.idle) {
        return;
      }
      final target = pos.maxScrollExtent;
      final gap = target - pos.pixels;
      if (gap > 1.5) {
        if (reduceMotion) {
          pos.jumpTo(target);
        } else {
          unawaited(
            pos.animateTo(
              target,
              duration: const Duration(milliseconds: 260),
              curve: Curves.easeOutCubic,
            ),
          );
        }
      }
      if (remainingPasses > 0 && !reduceMotion) {
        Future<void>.delayed(const Duration(milliseconds: 140), () {
          glideToTail(remainingPasses: remainingPasses - 1);
        });
      }
    }

    WidgetsBinding.instance.addPostFrameCallback((_) {
      glideToTail(remainingPasses: 2);
    });
  } else if (action == ThinkingViewportAction.ensureExpandedVisible && anchorKey != null) {
    void nudgeVisible() {
      if (!verticalScrollable.mounted) return;
      final ro = anchorKey.currentContext?.findRenderObject();
      final scrollRo = verticalScrollable.context.findRenderObject();
      if (ro is! RenderBox ||
          !ro.hasSize ||
          !ro.attached ||
          scrollRo is! RenderBox ||
          !scrollRo.hasSize ||
          !scrollRo.attached) {
        return;
      }
      final pos = verticalScrollable.position;
      if (!pos.hasPixels || !pos.hasContentDimensions) return;
      final vpTop = scrollRo.localToGlobal(Offset.zero).dy;
      final vpBottom = vpTop + scrollRo.size.height - 16.0;
      final itemTop = ro.localToGlobal(Offset.zero).dy;
      final itemBottom = itemTop + ro.size.height;
      if (itemBottom <= vpBottom) return;
      final maxShift = math.max(0.0, itemTop - (vpTop + 12.0));
      final shift = math.min(itemBottom - vpBottom, maxShift);
      if (shift <= 4.0) return;
      final target = (pos.pixels + shift).clamp(pos.minScrollExtent, pos.maxScrollExtent);
      if ((target - pos.pixels).abs() <= 4.0) return;
      if (reduceMotion) {
        pos.jumpTo(target);
      } else {
        unawaited(
          pos.animateTo(
            target,
            duration: const Duration(milliseconds: 220),
            curve: Curves.easeOutCubic,
          ),
        );
      }
    }

    if (reduceMotion) {
      WidgetsBinding.instance.addPostFrameCallback((_) => nudgeVisible());
    } else {
      Future<void>.delayed(const Duration(milliseconds: 250), nudgeVisible);
    }
  }
}

/// Collapses an expanded card/timeline from its bottom button while smoothly compensating
/// the vertical scroll offset whenever [headerKey] has scrolled above the top reading safe
/// zone, keeping the collapsed summary row and following reply anchored right in view.
void _collapseWithViewportAnchor({
  required BuildContext context,
  required GlobalKey headerKey,
  required VoidCallback onCollapse,
  bool isStreamingTurn = false,
}) {
  final notification = ThinkingViewportNotification(
    action: ThinkingViewportAction.anchorAfterCollapse,
    anchorKey: headerKey,
    isStreamingTurn: isStreamingTurn,
  );
  notification.dispatch(context);
  if (notification.handled) {
    onCollapse();
    return;
  }

  final verticalScrollable = _findNearestVerticalScrollable(context);
  final headerRo = headerKey.currentContext?.findRenderObject();
  double? preHeaderTopGlobal;
  double viewportTop = 0.0;
  double desiredGlobalY = 84.0;
  if (verticalScrollable != null &&
      headerRo is RenderBox &&
      headerRo.hasSize &&
      headerRo.attached) {
    final scrollRo = verticalScrollable.context.findRenderObject();
    if (scrollRo is RenderBox && scrollRo.hasSize && scrollRo.attached) {
      viewportTop = scrollRo.localToGlobal(Offset.zero).dy;
      final topPad = MediaQuery.paddingOf(context).top;
      final safeOffset = math.min(topPad + 76.0, scrollRo.size.height * 0.24);
      desiredGlobalY = viewportTop + safeOffset;
    }
    preHeaderTopGlobal = headerRo.localToGlobal(Offset.zero).dy;
  }

  final reduceMotion = GrassBagMotion.reduceMotion(context);
  final dur = GrassBagMotion.duration(context, GrassBagMotion.disclosureDuration);

  onCollapse();

  if (verticalScrollable == null || preHeaderTopGlobal == null) return;
  if (preHeaderTopGlobal >= desiredGlobalY - 4.0) return;

  final pos = verticalScrollable.position;
  if (!pos.hasPixels || !pos.hasContentDimensions) return;
  final delta = preHeaderTopGlobal - desiredGlobalY;
  final target = (pos.pixels + delta).clamp(pos.minScrollExtent, pos.maxScrollExtent);

  void verifyPostSettle() {
    if (!verticalScrollable.mounted) return;
    final postRo = headerKey.currentContext?.findRenderObject();
    if (postRo is! RenderBox || !postRo.hasSize || !postRo.attached) return;
    final livePos = verticalScrollable.position;
    if (!livePos.hasPixels || !livePos.hasContentDimensions) return;
    final postTop = postRo.localToGlobal(Offset.zero).dy;
    if (postTop < viewportTop + 8.0 || postTop < desiredGlobalY - 24.0) {
      final fixTarget = (livePos.pixels + (postTop - desiredGlobalY))
          .clamp(livePos.minScrollExtent, livePos.maxScrollExtent);
      if ((fixTarget - livePos.pixels).abs() > 2.0) {
        if (reduceMotion) {
          livePos.jumpTo(fixTarget);
        } else {
          unawaited(
            livePos.animateTo(
              fixTarget,
              duration: const Duration(milliseconds: 120),
              curve: Curves.easeOutCubic,
            ),
          );
        }
      }
    }
  }

  if ((target - pos.pixels).abs() <= 2.0) {
    WidgetsBinding.instance.addPostFrameCallback((_) => verifyPostSettle());
    return;
  }

  if (reduceMotion || dur == Duration.zero) {
    pos.jumpTo(target);
    WidgetsBinding.instance.addPostFrameCallback((_) => verifyPostSettle());
  } else {
    unawaited(
      pos
          .animateTo(
            target,
            duration: dur,
            curve: Curves.easeOutCubic,
          )
          .whenComplete(verifyPostSettle),
    );
  }
}

/// Renders one `NormalizedTurn`: Apple iOS 26 luminous user bubble (with secret redaction
/// & long-press [GlassContextMenu]), borderless `StreamRow` + `StreamThread`
/// multi-step timeline, and rich inline-Markdown assistant reply + deliverable cards.
/// Tracks the most recent pointer-down turn & section inside the root `SelectionArea` so
/// cross-viewport text selection quotes (`引用回复`) preserve exact `turnId` & `sourceLabel`
/// jump-to-source metadata without nesting `SelectionArea`s!
class GrassBagSelectionOriginTracker {
  GrassBagSelectionOriginTracker._();

  static String? lastTurnId;
  static String? lastSourceLabel;

  static void record({String? turnId, String? sourceLabel}) {
    if (turnId != null && turnId.isNotEmpty) {
      lastTurnId = turnId;
    }
    if (sourceLabel != null && sourceLabel.isNotEmpty) {
      lastSourceLabel = sourceLabel;
    }
  }
}

class TurnView extends ConsumerWidget {
  const TurnView({
    super.key,
    required this.turn,
    required this.onOpenTerminal,
    this.turnIndex,
    this.isLastTurn = true,
    this.animateEntrance = false,
    this.onPrefillPrompt,
    this.onQuoteExcerpt,
    this.onQuoteRichExcerpt,
    this.onEditTurn,
    this.onRegenerate,
    this.onOpenModelSettings,
    this.onOpenHostSettings,
    this.onTypingActiveChanged,
    this.onScrollToTurnTop,
  });

  final NormalizedTurn turn;
  final VoidCallback onOpenTerminal;
  final int? turnIndex;
  final bool isLastTurn;
  final bool animateEntrance;
  final ValueChanged<String>? onPrefillPrompt;
  final ValueChanged<String>? onQuoteExcerpt;
  final void Function(String text, {String? sourceLabel, String? turnId})? onQuoteRichExcerpt;
  final ValueChanged<NormalizedTurn>? onEditTurn;
  final VoidCallback? onRegenerate;
  final VoidCallback? onOpenModelSettings;
  final VoidCallback? onOpenHostSettings;
  final ValueChanged<bool>? onTypingActiveChanged;
  final VoidCallback? onScrollToTurnTop;

  static List<String> _extractModifiedFiles(List<NormalizedStep> steps) {
    final out = <String>[];
    final seen = <String>{};
    for (final s in steps) {
      if (s is! ToolStep || s.status == 'error' || s.status == 'cancelled') continue;
      final n = s.name.toLowerCase();
      if (n.contains('todo')) continue;
      final isEdit = n.contains('edit') ||
          n.contains('write') ||
          n.contains('patch') ||
          n.contains('create') ||
          n.contains('replace');
      if (!isEdit) continue;
      final prefix = '${s.name} · ';
      final candidate = s.title.startsWith(prefix)
          ? s.title.substring(prefix.length).trim()
          : s.title.trim();
      if (candidate.isEmpty ||
          candidate.toLowerCase() == n ||
          (candidate.contains(' ') && !candidate.contains('/')) ||
          (!candidate.contains('/') && !candidate.contains('.'))) {
        continue;
      }
      if (seen.add(candidate)) out.add(candidate);
    }
    return out;
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final visibleProcessSteps = turn.steps
        .where((s) => !(s is NoticeStep && s.level == 'error'))
        .toList(growable: false);

    // Split visible steps into chronological segments so intermediate assistant prose
    // (questions, explanations, progress updates emitted before tools or subsequent thinking)
    // ALWAYS renders inline as full visible Markdown prose instead of being swallowed or
    // overwritten inside a collapsed thinking/process drawer!
    final segments = <_TurnTimelineSegment>[];
    final currentProcessGroup = <NormalizedStep>[];
    var processSegmentCount = 0;
    void flushProcessGroup() {
      if (currentProcessGroup.isEmpty) return;
      final segIdx = processSegmentCount++;
      final segKey = segIdx == 0 ? turn.stableKey : '${turn.stableKey}#seg$segIdx';
      segments.add(_TurnProcessSegment(
        segmentKey: segKey,
        isFirstProcessSegment: segIdx == 0,
        steps: List<NormalizedStep>.unmodifiable(currentProcessGroup),
      ));
      currentProcessGroup.clear();
    }

    for (final step in visibleProcessSteps) {
      if (step is ReasoningStep && step.isIntermediateProse) {
        if (step.text.trim().isNotEmpty) {
          flushProcessGroup();
          segments.add(_TurnProseSegment(step: step));
        }
      } else if (step is ActionCardStep) {
        // Keep interactive SDUI cards always visible at top level instead of burying them
        // inside auto-folded tool/reasoning drawers!
        flushProcessGroup();
        segments.add(_TurnActionCardSegment(step: step));
      } else {
        currentProcessGroup.add(step);
      }
    }
    flushProcessGroup();

    final processSegments = segments.whereType<_TurnProcessSegment>().toList(growable: false);
    final hasIntermediateProse = segments.any((s) => s is _TurnProseSegment);
    final hasNonProseSteps = processSegments.isNotEmpty;
    final lastProcessSegment = processSegments.isNotEmpty ? processSegments.last : null;
    final trailingIsProcess = segments.isNotEmpty && segments.last is _TurnProcessSegment;

    final ctrl = ref.read(appProvider.notifier);
    final slice = ref.watch(
      appProvider.select(
        (s) => (
          activeHostId: s.activeHostId,
          sessionRenderGen: s.sessionRenderGen,
          autoFoldSteps: s.autoFoldSteps,
          expandedSegMask: (processSegments.isEmpty || s.expandedTurnProcessIds.isEmpty)
              ? ''
              : _computeSegmentBitmask(
                  processSegments,
                  (seg) =>
                      s.expandedTurnProcessIds.contains(seg.segmentKey) ||
                      (seg.isFirstProcessSegment &&
                          s.expandedTurnProcessIds.contains(turn.turnId)),
                ),
          collapsedSegMask: (processSegments.isEmpty || s.collapsedTurnProcessIds.isEmpty)
              ? ''
              : _computeSegmentBitmask(
                  processSegments,
                  (seg) =>
                      s.collapsedTurnProcessIds.contains(seg.segmentKey) ||
                      (seg.isFirstProcessSegment &&
                          s.collapsedTurnProcessIds.contains(turn.turnId)),
                ),
          childExpandedSegMask: (processSegments.isEmpty || s.expandedStepIds.isEmpty)
              ? ''
              : _computeSegmentBitmask(
                  processSegments,
                  (seg) => seg.steps.any(
                    (st) =>
                        (st is ReasoningStep && s.expandedStepIds.contains(st.id)) ||
                        (st is ToolStep && s.expandedStepIds.contains(st.callId)),
                  ),
                ),
          glassTier: s.glassTier,
          feedback: s.turnFeedback.isEmpty || s.activeSessionId == null
              ? null
              : (s.turnFeedback['${s.activeHostId}:${s.activeSessionId}:${turn.assistantMessageId ?? turn.turnId}'] ??
                  s.turnFeedback['${s.activeHostId}:${s.activeSessionId}:${turn.turnId}'] ??
                  s.turnFeedback['${s.activeSessionId}:${turn.assistantMessageId ?? turn.turnId}'] ??
                  s.turnFeedback['${s.activeSessionId}:${turn.turnId}']),
          isCreatingSession: turn.isStreaming ? s.isCreatingSession : false,
          sendStage: turn.isStreaming ? s.sendStage : SendStage.idle,
          uploadDoneCount: turn.isStreaming ? s.uploadDoneCount : 0,
          uploadTotalCount: turn.isStreaming ? s.uploadTotalCount : 0,
          streamStalled: turn.isStreaming ? s.streamStalled : false,
          waitingInteractionLabel: (turn.isStreaming || (isLastTurn && s.isStreaming))
              ? (s.pendingApprovalCommand != null
                  ? s.kernel.formatWaitingInteractionLabel(InteractionKind.toolApproval)
                  : (s.activeQuestion != null
                      ? s.kernel.formatWaitingInteractionLabel(InteractionKind.userQuestions)
                      : (s.activeCordisRequest != null
                          ? s.kernel.formatWaitingInteractionLabel(
                              InteractionKind.runtimeModuleApproval,
                            )
                          : null)))
              : null,
          isTemporaryChat: s.isTemporaryChat,
          totalTurnsCount: s.turns.length,
          resolvedTurnIdx: turnIndex ??
              s.turns.indexWhere(( candidate) => candidate.turnId == turn.turnId),
          branchInfo: () {
            final idx = turnIndex ??
                s.turns.indexWhere((candidate) => candidate.turnId == turn.turnId);
            return idx >= 0 ? s.branchSiblingsForTurn(idx) : null;
          }(),
          temporarySpeechScope: s.isTemporaryChat ? s.chatScope : null,
          isSpeakingThisTurn:
              s.isTtsSpeaking && ctrl.ownsSpeakingTurn(turn.turnId, s.chatScope),
        ),
      ),
    );
    final t = GrassBagTokens.of(context);
    final isCancelledTurn = turn.status == 'cancelled' || turn.status == 'interrupted';
    final effectiveRegenerate = onRegenerate ??
        (turn.userMessage != null
            ? () {
                unawaited(
                  ctrl.regenerateOrRetryTurn(
                    turn,
                    // Fork before any server-persisted turn (even if it errored mid-stream!)
                    // so retrying creates a clean `< 1 / 2 >` sibling branch without stacking
                    // duplicate consecutive prompts; unsent `client-turn-*` shells replace in place.
                    forkBefore: !turn.turnId.startsWith('client-turn-'),
                  ),
                );
              }
            : null);
    final hasEditableUserPayload = turn.userMessage != null &&
        (turn.userMessage!.text.trim().isNotEmpty || turn.userMessage!.attachments.isNotEmpty);
    final effectiveEditTurn = hasEditableUserPayload
        ? () {
            if (onEditTurn != null) {
              onEditTurn!(turn);
            } else {
              onPrefillPrompt?.call(turn.userMessage!.text);
            }
          }
        : null;

    Future<void> handleRecallTurn() async {
      if (turn.userMessage == null) return;
      final afterCount = (slice.resolvedTurnIdx >= 0 &&
              slice.totalTurnsCount > slice.resolvedTurnIdx + 1)
          ? (slice.totalTurnsCount - slice.resolvedTurnIdx - 1)
          : 0;
      if (!turn.isStreaming && afterCount > 0) {
        final confirmed = await showGrassBagConfirmDialog(
          context,
          title: '撤回此条消息？',
          message: '撤回后将回退本条及后续 $afterCount 轮对话，并将消息文字、附件与引用放回输入框重新编辑。',
          confirmLabel: '撤回并编辑',
          isDestructive: false,
        );
        if (!confirmed || !context.mounted) return;
      }
      GrassBagHaptics.selection();
      await ctrl.recallTurn(turn);
    }

    final completedToolCount = visibleProcessSteps.whereType<ToolStep>().length;
    final subagentSteps = visibleProcessSteps
        .whereType<ToolStep>()
        .where((s) => (s.subagentSessionId ?? '').trim().isNotEmpty)
        .toList(growable: false);
    // Surface modified-file pills immediately as soon as any edit/write tool completes —
    // even while the turn is still streaming subsequent verification steps or prose!
    final modifiedFiles = _extractModifiedFiles(visibleProcessSteps);
    void handleQuoteExcerpt(String rawExcerpt, {String? sourceLabel}) {
      final clean = rawExcerpt.trim();
      if (clean.isEmpty) return;
      if (onQuoteRichExcerpt != null) {
        onQuoteRichExcerpt!(clean, sourceLabel: sourceLabel, turnId: turn.turnId);
        return;
      }
      if (onQuoteExcerpt != null) {
        onQuoteExcerpt!(clean);
        return;
      }
      final runes = clean.runes.toList(growable: false);
      final clipped = runes.length > 360
          ? '${String.fromCharCodes(runes.take(360))}…'
          : clean;
      final quoted = clipped.split('\n').map((l) => '> $l').join('\n');
      final existingDraft = ctrl.getComposerDraftForActiveHost().trim();
      final nextText = existingDraft.isEmpty ? '$quoted\n\n' : '$existingDraft\n\n$quoted\n\n';
      if (onPrefillPrompt != null) {
        onPrefillPrompt!(nextText);
      } else {
        ctrl.setComposerDraftForActiveHost(nextText);
        ctrl.bumpDraftHydratedSignal();
      }
      ctrl.showToast('已引用到输入框', tone: ToastTone.info);
    }

    void scrollToTurnTop() {
      if (!context.mounted) return;
      final verticalScrollable = _findNearestVerticalScrollable(context);
      final turnRo = context.findRenderObject();
      if (verticalScrollable == null ||
          turnRo is! RenderBox ||
          !turnRo.hasSize ||
          !turnRo.attached) {
        return;
      }
      final pos = verticalScrollable.position;
      if (!pos.hasPixels || !pos.hasContentDimensions) return;
      final scrollRo = verticalScrollable.context.findRenderObject();
      final topInset = math.max(
        MediaQuery.viewPaddingOf(context).top,
        MediaQuery.paddingOf(context).top,
      );
      double desiredGlobalY = topInset + 88.0;
      if (scrollRo is RenderBox && scrollRo.hasSize && scrollRo.attached) {
        final viewportTop = scrollRo.localToGlobal(Offset.zero).dy;
        final safeOffset = math.min(
          topInset + 88.0,
          math.max(topInset + 64.0, scrollRo.size.height * 0.28),
        );
        desiredGlobalY = viewportTop + safeOffset;
      }
      final turnTopGlobal = turnRo.localToGlobal(Offset.zero).dy;
      final target =
          (pos.pixels + (turnTopGlobal - desiredGlobalY)).clamp(pos.minScrollExtent, pos.maxScrollExtent);
      if ((target - pos.pixels).abs() <= 2.0) return;
      if (GrassBagMotion.reduceMotion(context)) {
        pos.jumpTo(target);
      } else {
        unawaited(
          pos.animateTo(
            target,
            duration: GrassBagMotion.duration(context, const Duration(milliseconds: 240)),
            curve: Curves.easeOutCubic,
          ),
        );
      }
    }
    final isLocalEphemeralTurn = turn.turnId.startsWith('client-turn-');
    final effectiveDismissLocal = isLocalEphemeralTurn
        ? () => ctrl.dismissLocalFailedTurn(turn.turnId)
        : null;
    final hasAnyProse = turn.assistantText.isNotEmpty || hasIntermediateProse;
    final isExplicitlyCancelled = !turn.isStreaming &&
        (turn.status == 'cancelled' || turn.status == 'interrupted') &&
        !turn.hasError;
    final isEmptyStoppedTurn = !turn.isStreaming &&
        !turn.hasError &&
        !hasAnyProse &&
        turn.deliverables.isEmpty &&
        !hasNonProseSteps &&
        turn.userMessage != null;
    final showCancelledRow = (isExplicitlyCancelled &&
            !hasAnyProse &&
            turn.deliverables.isEmpty &&
            turn.userMessage != null) ||
        isEmptyStoppedTurn;
    final showCancelledPartialBadge = isExplicitlyCancelled &&
        (hasAnyProse || turn.deliverables.isNotEmpty);

    final isCompactW = MediaQuery.sizeOf(context).width < 600;
    var renderedProcessIdx = 0;
    final timelineWidgets = <Widget>[];
    for (var segIndex = 0; segIndex < segments.length; segIndex++) {
      final seg = segments[segIndex];
      final topGap = segIndex == 0 ? (isCompactW ? 10.0 : 14.0) : 10.0;
      if (seg is _TurnProcessSegment) {
        final pIdx = renderedProcessIdx++;
        final segExpanded = _segmentMaskBit(slice.expandedSegMask, pIdx);
        final segCollapsed = _segmentMaskBit(slice.collapsedSegMask, pIdx);
        final segChildExpanded = _segmentMaskBit(slice.childExpandedSegMask, pIdx);
        final isLastProcessSeg = identical(seg, lastProcessSegment);
        // Fold cleanly as soon as assistant prose starts streaming (Codex rhythm): prevents a
        // 200-400px process block from collapsing ABOVE the paragraph the user is reading!
        final segHasToolError =
            seg.steps.any((st) => st is ToolStep && st.status == 'error');
        final isLiveSeg = turn.isStreaming &&
            trailingIsProcess &&
            isLastProcessSeg &&
            turn.assistantText.isEmpty;
        final autoOpenDueToTerminalError =
            !turn.isStreaming && segHasToolError && !hasAnyProse;
        final autoFoldOnSettle = slice.autoFoldSteps &&
            !(isCancelledTurn && isLastProcessSeg) &&
            !autoOpenDueToTerminalError;
        final segOpen = isLiveSeg
            ? !segCollapsed
            : ((isCancelledTurn && isLastProcessSeg) || autoOpenDueToTerminalError
                ? !segCollapsed
                : (slice.autoFoldSteps
                    ? (segExpanded || segChildExpanded)
                    : !segCollapsed));
        final segChildStepIds = <String>[
          for (final st in seg.steps)
            if (st is ReasoningStep)
              st.id
            else if (st is ToolStep)
              st.callId,
        ];
        timelineWidgets.add(SizedBox(height: topGap));
        timelineWidgets.add(
          RepaintBoundary(
            child: _TurnProcessBlock(
              key: ValueKey('proc-${seg.segmentKey}'),
              segmentKey: seg.segmentKey,
              turn: turn,
              visibleSteps: seg.steps,
              tier: slice.glassTier,
              open: segOpen,
              hasExpandedChild: segChildExpanded,
              isLiveSegment: isLiveSeg,
              isLastProcessSegment: isLastProcessSeg,
              autoFoldOnSettle: autoFoldOnSettle,
              waitingInteractionLabel: isLiveSeg ? slice.waitingInteractionLabel : null,
              onToggleOpen: () => ctrl.toggleTurnProcessFor(
                seg.segmentKey,
                currentlyOpen: segOpen,
                aliasTurnId: seg.isFirstProcessSegment ? turn.turnId : null,
                childStepIds: segChildStepIds,
              ),
              onAutoFoldAfterStream: () => ctrl.toggleTurnProcessFor(
                seg.segmentKey,
                currentlyOpen: true,
                aliasTurnId: seg.isFirstProcessSegment ? turn.turnId : null,
                childStepIds: segChildStepIds,
              ),
              onToggleStep: ctrl.toggleStepExpanded,
              onOpenTerminal: onOpenTerminal,
              onLoadToolDetail: ctrl.loadToolDetail,
              onSduiAction: (viewId, actionId, payload) =>
                  ctrl.invokeSduiAction(viewId, actionId, payload),
            ),
          ),
        );
      } else if (seg is _TurnActionCardSegment) {
        timelineWidgets.add(SizedBox(height: topGap));
        timelineWidgets.add(
          RepaintBoundary(
            child: SduiNodeRenderer(
              key: ValueKey('sdui-${seg.step.id}'),
              node: seg.step.sdui,
              tier: slice.glassTier,
              onAction: (actionId, payload) =>
                  ctrl.invokeSduiAction(seg.step.viewId ?? seg.step.id, actionId, payload),
            ),
          ),
        );
      } else if (seg is _TurnProseSegment) {
        final proseText = seg.step.text.trim();
        timelineWidgets.add(SizedBox(height: topGap));
        timelineWidgets.add(
          RepaintBoundary(
            child: _AssistantBody(
              key: ValueKey('prose-${seg.step.id}'),
              turnId: '${slice.activeHostId}:${turn.stableKey}:prose:${seg.step.id}',
              rawTurnId: turn.turnId,
              text: proseText,
              isStreaming: false,
              showFooter: false,
              deliverables: const [],
              onCopy: () {
                Clipboard.setData(ClipboardData(text: proseText));
              },
              onQuoteText: (excerpt) => handleQuoteExcerpt(excerpt, sourceLabel: 'AI 回复'),
              onFork: null,
              onFeedback: (_) {},
              onDeliverableTap: (_) {},
            ),
          ),
        );
      }
    }

    final combinedProseForActions =
        turn.combinedAssistantProse.isNotEmpty ? turn.combinedAssistantProse : turn.assistantText;

    final body = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (turn.userMessage != null)
          RepaintBoundary(
            child: _UserMessageBlock(
              msg: turn.userMessage!,
              turnId: turn.turnId,
              isSteer: turn.isSteer,
              isTurnStreaming: turn.isStreaming,
              branchInfo: slice.branchInfo,
              onSwitchBranch: slice.resolvedTurnIdx >= 0
                  ? (delta) => ctrl.switchBranchVariant(slice.resolvedTurnIdx, delta)
                  : null,
              onCopy: () {
                Clipboard.setData(ClipboardData(text: turn.userMessage!.text));
              },
              onPrefillPrompt: effectiveEditTurn != null ? (_) => effectiveEditTurn() : onPrefillPrompt,
              onQuoteText: (excerpt) {
                final cleanQuote = GrassBagController.splitLeadingMarkdownQuote(excerpt).body.trim();
                handleQuoteExcerpt(
                  cleanQuote.isNotEmpty ? cleanQuote : excerpt,
                  sourceLabel: '我的提问',
                );
              },
              onRecallTurn: () => unawaited(handleRecallTurn()),
              onRegenerate: (!turn.isStreaming && effectiveRegenerate != null)
                  ? effectiveRegenerate
                  : null,
              onForkBefore: (!slice.isTemporaryChat && slice.resolvedTurnIdx > 0)
                  ? () {
                      final allTurns = ref.read(appProvider).turns;
                      if (slice.resolvedTurnIdx - 1 < allTurns.length) {
                        unawaited(
                          ctrl.forkActiveSession(
                            turnId: allTurns[slice.resolvedTurnIdx - 1].turnId,
                          ),
                        );
                      }
                    }
                  : null,
            ),
          ),
        if (timelineWidgets.isNotEmpty)
          ...timelineWidgets
        else if (turn.isStreaming && turn.assistantText.isEmpty) ...[
          SizedBox(height: isCompactW ? 10 : 14),
          RepaintBoundary(
            child: _LiveAwaitingResponseRow(
              isCreatingSession: slice.isCreatingSession,
              sendStage: slice.sendStage,
              uploadDone: slice.uploadDoneCount,
              uploadTotal: slice.uploadTotalCount,
              startedAtMs: turn.userMessage?.createdAt,
              waitingInteractionLabel: slice.waitingInteractionLabel,
            ),
          ),
        ],
        if (turn.isStreaming)
          GrassBagSmoothDisclosure(
            expanded: slice.streamStalled,
            child: Padding(
              padding: const EdgeInsets.only(top: 10),
              child: _StalledStreamActionRow(
                onSync: () => ctrl.syncStalledStream(showFeedback: true),
                onStop: ctrl.cancelStreaming,
              ),
            ),
          ),
        if (showCancelledRow) ...[
          const SizedBox(height: 12),
          SelectionContainer.disabled(
            child: Consumer(
              builder: (_, ref, __) {
              final streaming = ref.watch(appProvider.select((s) => s.isStreaming));
              return Wrap(
                spacing: 8,
                runSpacing: 6,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(CupertinoIcons.stop_circle, size: 14, color: t.text3),
                      const SizedBox(width: 6),
                      Text(
                        '已停止生成',
                        style: TextStyle(fontSize: 12.5, color: t.text3),
                      ),
                    ],
                  ),
                  if (effectiveRegenerate != null)
                    GrassBagSpringTap(
                      enabled: !streaming,
                      onTap: effectiveRegenerate,
                      pressedScale: 0.94,
                      child: GrassBagFresnelGlassSurface(
                        isPill: true,
                        innerWell: true,
                        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(
                              CupertinoIcons.arrow_clockwise,
                              size: 11.5,
                              color: streaming ? t.text3.withValues(alpha: 0.45) : t.primary,
                            ),
                            const SizedBox(width: 4),
                            Text(
                              '重试',
                              style: TextStyle(
                                fontSize: 11.5,
                                fontWeight: FontWeight.w600,
                                color: streaming ? t.text3.withValues(alpha: 0.45) : t.primary,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  if (turn.userMessage != null)
                    GrassBagSpringTap(
                      key: const ValueKey('cancelled-turn-recall-btn'),
                      enabled: !streaming,
                      onTap: () => unawaited(handleRecallTurn()),
                      pressedScale: 0.94,
                      child: GrassBagFresnelGlassSurface(
                        isPill: true,
                        innerWell: true,
                        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(
                              CupertinoIcons.arrow_uturn_left,
                              size: 11.5,
                              color: streaming ? t.text3.withValues(alpha: 0.45) : t.primary,
                            ),
                            const SizedBox(width: 4),
                            Text(
                              '撤回重改',
                              style: TextStyle(
                                fontSize: 11.5,
                                fontWeight: FontWeight.w600,
                                color: streaming ? t.text3.withValues(alpha: 0.45) : t.primary,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  if (effectiveEditTurn != null)
                    GrassBagSpringTap(
                      enabled: !streaming,
                      onTap: effectiveEditTurn,
                      pressedScale: 0.94,
                      child: GrassBagFresnelGlassSurface(
                        isPill: true,
                        innerWell: true,
                        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(
                              CupertinoIcons.pencil,
                              size: 11.5,
                              color: streaming ? t.text3.withValues(alpha: 0.45) : t.text2,
                            ),
                            const SizedBox(width: 4),
                            Text(
                              '编辑修改',
                              style: TextStyle(
                                fontSize: 11.5,
                                fontWeight: FontWeight.w600,
                                color: streaming ? t.text3.withValues(alpha: 0.45) : t.text2,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  if (effectiveDismissLocal != null)
                    GrassBagSpringTap(
                      enabled: !streaming,
                      onTap: effectiveDismissLocal,
                      pressedScale: 0.94,
                      child: GrassBagFresnelGlassSurface(
                        isPill: true,
                        innerWell: true,
                        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(
                              CupertinoIcons.xmark,
                              size: 11,
                              color: streaming ? t.text3.withValues(alpha: 0.45) : t.text3,
                            ),
                            const SizedBox(width: 4),
                            Text(
                              '移除',
                              style: TextStyle(
                                fontSize: 11.5,
                                fontWeight: FontWeight.w600,
                                color: streaming ? t.text3.withValues(alpha: 0.45) : t.text3,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                ],
              );
            },
          ),
          ),
        ],
        if (turn.assistantText.isNotEmpty ||
            turn.deliverables.isNotEmpty ||
            (!turn.isStreaming && hasIntermediateProse) ||
            (!turn.isStreaming &&
                hasNonProseSteps &&
                !turn.hasError &&
                turn.status != 'cancelled' &&
                turn.status != 'interrupted'))
          Padding(
            padding: EdgeInsets.only(
              top: (turn.assistantText.isEmpty && hasIntermediateProse && turn.deliverables.isEmpty)
                  ? 6
                  : 14,
            ),
            child: RepaintBoundary(
              child: _AssistantBody(
                turnId: '${slice.activeHostId}:${turn.stableKey}',
                rawTurnId: turn.turnId,
                text: turn.assistantText,
                quoteText: combinedProseForActions,
                isStreaming: turn.isStreaming,
                startedAtMs: turn.userMessage?.createdAt,
                hasPriorProse: hasIntermediateProse,
                deliverables: turn.deliverables,
                modifiedFiles: modifiedFiles,
                subagentSteps: subagentSteps,
                completedToolCount: completedToolCount,
                cancelledPartial: showCancelledPartialBadge,
                usage: turn.usage,
                feedback: slice.feedback,
                branchInfo: turn.userMessage == null ? slice.branchInfo : null,
                onSwitchBranch: (turn.userMessage == null && slice.resolvedTurnIdx >= 0)
                    ? (delta) => ctrl.switchBranchVariant(slice.resolvedTurnIdx, delta)
                    : null,
                isTtsSpeaking: slice.isSpeakingThisTurn,
                onToggleSpeak: combinedProseForActions.trim().isNotEmpty
                    ? () => unawaited(ctrl.toggleSpeakTurn(
                          turn.turnId,
                          combinedProseForActions,
                          temporaryView: slice.temporarySpeechScope,
                        ))
                    : null,
                onCopy: () {
                  Clipboard.setData(ClipboardData(text: combinedProseForActions));
                },
                onCopyPlainText: combinedProseForActions.trim().isNotEmpty
                    ? () {
                        Clipboard.setData(
                          ClipboardData(text: _stripMarkdownToPlainText(combinedProseForActions)),
                        );
                        ctrl.showToast('已复制纯文本', tone: ToastTone.ok);
                      }
                    : null,
                onExportTurnMarkdown: () {
                  final buf = StringBuffer();
                  final u = turn.userMessage?.text.trim() ?? '';
                  if (u.isNotEmpty) {
                    buf.writeln('## 提问\n');
                    buf.writeln(u);
                    buf.writeln();
                  }
                  if (combinedProseForActions.trim().isNotEmpty) {
                    buf.writeln('## 回复\n');
                    buf.writeln(combinedProseForActions.trim());
                  }
                  Clipboard.setData(ClipboardData(text: buf.toString().trim()));
                  ctrl.showToast('已复制本轮 Markdown', tone: ToastTone.ok);
                },
                onQuoteText: (excerpt) => handleQuoteExcerpt(excerpt, sourceLabel: 'AI 回复'),
                onScrollToTurnTop: onScrollToTurnTop ?? scrollToTurnTop,
                onOpenSubagent: (step) => ctrl.openSubagentSession(
                  step.subagentSessionId!,
                  childTitle: step.title,
                ),
                onFork: slice.isTemporaryChat
                    ? null
                    : () => ctrl.forkActiveSession(turnId: turn.turnId),
                onRecallTurn: turn.userMessage != null
                    ? () => unawaited(handleRecallTurn())
                    : null,
                onFeedback: (rating) => ctrl.putTurnFeedback(turn.turnId, rating),
                onRegenerate: turn.hasError ? null : effectiveRegenerate,
                onSwitchModelAndRetry: (!turn.hasError && effectiveRegenerate != null)
                    ? () => showModelSheet(
                          context,
                          ref,
                          sheetTitle: '换模型重新生成',
                          onOpenModelSettings: onOpenModelSettings,
                          onAfterModelSelected: effectiveRegenerate,
                        )
                    : null,
                onContinue: (showCancelledPartialBadge && isLastTurn)
                    ? () => unawaited(ctrl.continueTurn(turn))
                    : null,
                onTypingActiveChanged: onTypingActiveChanged,
                onDeliverableTap: (item) {
                  final name = (item['name'] ?? '附件').toString();
                  showDeliverablePreviewSheet(
                    context,
                    ref,
                    name: name,
                    path: item['path']?.toString(),
                    subtitle: (item['note'] ?? '生成产物').toString(),
                    sizeLabel: (item['size'] ?? '').toString(),
                  );
                },
              ),
            ),
          ),
        if (turn.hasError) ...[
          const SizedBox(height: 12),
          _TurnErrorCard(
            turn: turn,
            tier: slice.glassTier,
            onCopy: (txt) {
              Clipboard.setData(ClipboardData(text: txt));
            },
            onRetry: effectiveRegenerate,
            onContinue: (isLastTurn && hasAnyProse)
                ? () => unawaited(ctrl.continueTurn(turn))
                : null,
            onEdit: effectiveEditTurn,
            onRecall: turn.userMessage != null ? () => unawaited(handleRecallTurn()) : null,
            onOpenModel: () => showModelSheet(
              context,
              ref,
              onOpenModelSettings: onOpenModelSettings,
            ),
            onSwitchModelAndRetry: effectiveRegenerate != null
                ? () => showModelSheet(
                      context,
                      ref,
                      sheetTitle: '换模型并重试',
                      onOpenModelSettings: onOpenModelSettings,
                      onAfterModelSelected: effectiveRegenerate,
                    )
                : null,
            onOpenHost: onOpenHostSettings ??
                () => showHostQuickSheet(
                      context,
                      ref,
                      onOpenHostSettings: onOpenHostSettings,
                    ),
            onSignIn: () => launchDeepSeekSignInFlow(context, ref),
            onCompact: () => unawaited(ctrl.compactContext()),
            onDismiss: effectiveDismissLocal,
          ),
        ],
        // The scroll tail already reserves a gap above the input. On small
        // phones reserve inter-turn spacing only between different turns.
        if (!isLastTurn || MediaQuery.sizeOf(context).width >= 360)
          SizedBox(height: isCompactW ? 26 : 30),
      ],
    );

    // ALWAYS mount `_TurnEntrance` unconditionally so flipping `animateEntrance`
    // from `true -> false` on the 2nd build NEVER unmounts/remounts the turn subtree!
    return Listener(
      behavior: HitTestBehavior.translucent,
      onPointerDown: (_) => GrassBagSelectionOriginTracker.record(
        turnId: turn.turnId,
        sourceLabel: 'AI 回复',
      ),
      child: _ModelTurnOwnership(
        key: ValueKey(turn.stableKey),
        child: _TurnEntrance(animate: animateEntrance, child: body),
      ),
    );
  }
}

/// Calm fade + subtle 6px compositor-only vertical settle for a newly sent live turn
/// (zero layout height change so scroll anchoring stays locked, respects Reduce Motion).
class _TurnEntrance extends StatefulWidget {
  const _TurnEntrance({required this.animate, required this.child});
  final bool animate;
  final Widget child;

  @override
  State<_TurnEntrance> createState() => _TurnEntranceState();
}

class _TurnEntranceState extends State<_TurnEntrance>
    with SingleTickerProviderStateMixin {
  AnimationController? _ctrl;
  CurvedAnimation? _curve;
  bool _started = false;

  @override
  void initState() {
    super.initState();
    if (widget.animate) {
      _ctrl = AnimationController(
        vsync: this,
        duration: const Duration(milliseconds: 220),
      );
      _curve = CurvedAnimation(parent: _ctrl!, curve: Curves.easeOutCubic);
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (!_started && _ctrl != null) {
      _started = true;
      if (GrassBagMotion.reduceMotion(context)) {
        _ctrl!.value = 1.0;
      } else {
        _ctrl!.forward();
      }
    }
  }

  @override
  void dispose() {
    _curve?.dispose();
    _ctrl?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final curve = _curve;
    if (curve == null) return widget.child;
    final reduceMotion = GrassBagMotion.reduceMotion(context);
    return AnimatedBuilder(
      animation: curve,
      child: widget.child,
      builder: (_, child) {
        final v = curve.value;
        final settled = v >= 0.999;
        // Constant widget depth across v < 1.0 and v == 1.0 so TurnView NEVER unmounts/remounts
        // at t = 220ms (`GrassBagControlledOpacity` elides OpacityLayer at 1.0 automatically!).
        return GrassBagControlledOpacity(
          opacity: settled ? 1.0 : v,
          child: Transform.translate(
            offset: (reduceMotion || settled) ? Offset.zero : Offset(0, (1.0 - v) * 6.0),
            child: child,
          ),
        );
      },
    );
  }
}

/// Calm, zero-jitter live waiting row shown right below the user's message from Frame 0
/// until the first thinking step, tool call, or assistant character arrives.
/// Mirrors `_TurnProcessBlock`'s exact 34px header geometry so transitioning into steps never jumps!
class _LiveAwaitingResponseRow extends ConsumerStatefulWidget {
  const _LiveAwaitingResponseRow({
    required this.isCreatingSession,
    this.sendStage = SendStage.idle,
    this.uploadDone = 0,
    this.uploadTotal = 0,
    this.startedAtMs,
    this.waitingInteractionLabel,
  });

  final bool isCreatingSession;
  final SendStage sendStage;
  final int uploadDone;
  final int uploadTotal;
  final int? startedAtMs;
  final String? waitingInteractionLabel;

  @override
  ConsumerState<_LiveAwaitingResponseRow> createState() => _LiveAwaitingResponseRowState();
}

class _LiveAwaitingResponseRowState extends ConsumerState<_LiveAwaitingResponseRow> {
  Timer? _timer;
  bool _slowTimerMode = false;
  late final ValueNotifier<int> _elapsedTenthsNotifier;
  late final int _originMs;

  void _syncTimer({bool forceRestart = false}) {
    final active = WidgetsBinding.instance is WidgetsFlutterBinding &&
        widget.waitingInteractionLabel == null &&
        TickerMode.valuesOf(context).enabled &&
        (ModalRoute.of(context)?.isCurrent ?? true);
    if (active) {
      final elapsedTenths = (DateTime.now().millisecondsSinceEpoch - _originMs) ~/ 100;
      final wantSlow = elapsedTenths >= 100;
      if (_timer != null && !forceRestart && _slowTimerMode == wantSlow) return;
      _timer?.cancel();
      _slowTimerMode = wantSlow;
      // Downgrade from 10Hz to 1Hz once elapsed >= 10s (when only integer seconds are displayed).
      _timer = Timer.periodic(
        wantSlow ? const Duration(seconds: 1) : const Duration(milliseconds: 100),
        (_) {
          if (!mounted || widget.waitingInteractionLabel != null) return;
          final tenths = (DateTime.now().millisecondsSinceEpoch - _originMs) ~/ 100;
          if (!_slowTimerMode && tenths >= 100) {
            _syncTimer(forceRestart: true);
          }
          final prev = _elapsedTenthsNotifier.value;
          if (tenths >= 100 ? (tenths ~/ 10 != prev ~/ 10) : (tenths != prev)) {
            _elapsedTenthsNotifier.value = tenths;
          }
        },
      );
    } else {
      _timer?.cancel();
      _timer = null;
      _slowTimerMode = false;
    }
  }

  @override
  void initState() {
    super.initState();
    final now = DateTime.now().millisecondsSinceEpoch;
    final started = widget.startedAtMs;
    if (started != null && started > 0 && now - started > 0 && now - started < 3600 * 1000) {
      _originMs = started;
      _elapsedTenthsNotifier = ValueNotifier<int>((now - started) ~/ 100);
    } else {
      _originMs = now;
      _elapsedTenthsNotifier = ValueNotifier<int>(0);
    }
  }

  @override
  void didUpdateWidget(covariant _LiveAwaitingResponseRow oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.waitingInteractionLabel != widget.waitingInteractionLabel) {
      _syncTimer();
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _syncTimer();
  }

  @override
  void dispose() {
    _timer?.cancel();
    _elapsedTenthsNotifier.dispose();
    super.dispose();
  }

  String _phaseLabel(String? livePhase, int elapsedTenths) {
    final waitingLabel = widget.waitingInteractionLabel;
    if (waitingLabel != null && waitingLabel.isNotEmpty) {
      return waitingLabel;
    }
    if (widget.isCreatingSession || widget.sendStage == SendStage.creatingSession) {
      return '正在创建对话并接入工作区…';
    }
    if (widget.sendStage == SendStage.uploadingAttachments) {
      if (widget.uploadTotal > 1) {
        return '正在上传附件 (${widget.uploadDone}/${widget.uploadTotal})…';
      }
      return '正在上传附件…';
    }
    // Debounce transient sub-350ms `sending` HTTP handshake so fast sends settle on ONE calm
    // waiting label instead of flashing "正在发送消息…" -> "已发送，等待模型响应…" in 80ms!
    if (widget.sendStage == SendStage.sending && elapsedTenths >= 4) {
      return '正在发送消息…';
    }
    final p = (livePhase ?? '').toLowerCase();
    if (p.contains('reason') || p.contains('think')) return '正在深度思考…';
    if (p.contains('tool')) return '正在准备执行工具…';
    if (p.contains('stream') || p.contains('text') || p.contains('answer')) return '正在组织回复…';
    return '已发送，等待模型响应…';
  }

  @override
  Widget build(BuildContext context) {
    final livePhase = ref.watch(appProvider.select((s) => s.sessionTelemetry.livePhase));
    final t = GrassBagTokens.of(context);
    final isWaitingUser = widget.waitingInteractionLabel != null;
    final statusDotColor = isWaitingUser ? t.warn : t.primary;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 5, horizontal: 2),
      child: Row(
        children: [
          SizedBox(
            width: 24,
            height: 24,
            child: Center(
              child: _BreathingStatusDot(color: statusDotColor),
            ),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: ValueListenableBuilder<int>(
              valueListenable: _elapsedTenthsNotifier,
              builder: (_, tenths, __) => isWaitingUser
                  ? Text(
                      _phaseLabel(livePhase, tenths),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w600,
                        color: t.warn,
                      ),
                    )
                  : GrassBagShimmerText(
                      _phaseLabel(livePhase, tenths),
                      style: TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w500,
                        color: t.text2,
                      ),
                    ),
            ),
          ),
          RepaintBoundary(
            child: ValueListenableBuilder<int>(
              valueListenable: _elapsedTenthsNotifier,
              builder: (_, tenths, __) {
                return ConstrainedBox(
                  constraints: const BoxConstraints(minWidth: 34),
                  child: Align(
                    alignment: Alignment.centerRight,
                    widthFactor: 1.0,
                    child: AnimatedOpacity(
                      opacity: tenths < 3 ? 0.0 : 1.0,
                      duration: GrassBagMotion.duration(context, const Duration(milliseconds: 160)),
                      child: tenths < 3
                          ? const SizedBox.shrink()
                          : Text(
                              '${(tenths * 0.1).toStringAsFixed(1)}s',
                              style: TextStyle(
                                fontSize: 11.5,
                                fontWeight: FontWeight.w500,
                                fontFeatures: const [FontFeature.tabularFigures()],
                                color: t.text3,
                              ),
                            ),
                    ),
                  ),
                );
              },
            ),
          ),
        ],
      ),
    );
  }
}

/// Compact `< 1 / N >` inline conversation branch variant switcher pill.
class _TurnBranchVariantPill extends StatelessWidget {
  const _TurnBranchVariantPill({
    required this.currentIndex,
    required this.totalCount,
    required this.onSwitch,
  });

  final int currentIndex;
  final int totalCount;
  final ValueChanged<int> onSwitch;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final canPrev = totalCount > 1;
    final canNext = totalCount > 1;
    return Semantics(
      label: '对话分支 $currentIndex / $totalCount',
      child: GrassBagFresnelGlassSurface(
        isPill: true,
        innerWell: true,
        padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Semantics(
              button: true,
              label: '上一分支',
              child: GrassBagSpringTap(
                enabled: canPrev,
                onTap: () => onSwitch(-1),
                pressedScale: 0.88,
                enablePointerGlow: false,
                haptic: true,
                minHitWidth: 34,
                minHitHeight: 32,
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 5),
                  child: Icon(
                    CupertinoIcons.chevron_left,
                    size: 11.5,
                    color: t.primary,
                  ),
                ),
              ),
            ),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 2),
              child: Text(
                '$currentIndex / $totalCount',
                style: TextStyle(
                  fontSize: 10.5,
                  fontWeight: FontWeight.w600,
                  fontFeatures: const [FontFeature.tabularFigures()],
                  color: t.text2,
                ),
              ),
            ),
            Semantics(
              button: true,
              label: '下一分支',
              child: GrassBagSpringTap(
                enabled: canNext,
                onTap: () => onSwitch(1),
                pressedScale: 0.88,
                enablePointerGlow: false,
                haptic: true,
                minHitWidth: 34,
                minHitHeight: 32,
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 5),
                  child: Icon(
                    CupertinoIcons.chevron_right,
                    size: 11.5,
                    color: t.primary,
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _UserMessageBlock extends StatefulWidget {
  const _UserMessageBlock({
    required this.msg,
    required this.onCopy,
    this.turnId,
    this.isSteer = false,
    this.isTurnStreaming = false,
    this.branchInfo,
    this.onSwitchBranch,
    this.onPrefillPrompt,
    this.onQuoteText,
    this.onRecallTurn,
    this.onRegenerate,
    this.onForkBefore,
  });

  final NormalizedUserMessage msg;
  final String? turnId;
  final bool isSteer;
  final bool isTurnStreaming;
  final BranchSiblingInfo? branchInfo;
  final ValueChanged<int>? onSwitchBranch;
  final VoidCallback onCopy;
  final ValueChanged<String>? onPrefillPrompt;
  final ValueChanged<String>? onQuoteText;
  final VoidCallback? onRecallTurn;
  final VoidCallback? onRegenerate;
  final VoidCallback? onForkBefore;

  @override
  State<_UserMessageBlock> createState() => _UserMessageBlockState();
}

class _UserMessageBlockState extends State<_UserMessageBlock> {
  final GlobalKey _headerKey = GlobalKey();
  bool _hovered = false;
  bool _actionsFocused = false;
  bool _copied = false;
  bool _secretRevealed = false;
  bool _longExpanded = false;
  String _selectedPlainText = '';

  String? _formatTime(int? ms) {
    if (ms == null || ms <= 0) return null;
    final dt = DateTime.fromMillisecondsSinceEpoch(ms);
    final now = DateTime.now();
    final hh = dt.hour.toString().padLeft(2, '0');
    final mm = dt.minute.toString().padLeft(2, '0');
    final today = DateTime(now.year, now.month, now.day);
    final msgDay = DateTime(dt.year, dt.month, dt.day);
    final diffDays = today.difference(msgDay).inDays;
    if (diffDays == 0) return '$hh:$mm';
    if (diffDays == 1) return '昨天 $hh:$mm';
    if (dt.year == now.year) return '${dt.month}月${dt.day}日 $hh:$mm';
    return '${dt.year}/${dt.month}/${dt.day} $hh:$mm';
  }

  String _maskedCopyText() {
    final msg = widget.msg;
    if (msg.maskedRanges.isEmpty || _secretRevealed) return msg.text;
    final ranges = List<MaskedRange>.of(msg.maskedRanges)
      ..sort((a, b) => a.start.compareTo(b.start));
    final buf = StringBuffer();
    var cursor = 0;
    for (final range in ranges) {
      final start = range.start.clamp(cursor, msg.text.length);
      final end = range.end.clamp(start, msg.text.length);
      if (start > cursor) buf.write(msg.text.substring(cursor, start));
      final rawSecret = msg.text.substring(start, end);
      buf.write(
        '${rawSecret.substring(0, range.visiblePrefix.clamp(0, rawSecret.length))}••••••••',
      );
      cursor = end;
    }
    if (cursor < msg.text.length) buf.write(msg.text.substring(cursor));
    return buf.toString();
  }

  void _handleCopy() {
    if (widget.msg.maskedRanges.isNotEmpty && !_secretRevealed) {
      Clipboard.setData(ClipboardData(text: _maskedCopyText()));
    } else {
      widget.onCopy();
    }
    if (!_copied) {
      setState(() => _copied = true);
      Future<void>.delayed(const Duration(milliseconds: 1400), () {
        if (mounted) setState(() => _copied = false);
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final timeStr = _formatTime(widget.msg.createdAt);
    // Use defaultTargetPlatform (which Flutter Web also reports accurately as iOS/Android on mobile browsers)
    // so touch-only Mobile Web users NEVER lose hover-gated user bubble actions!
    final isDesktop = defaultTargetPlatform == TargetPlatform.macOS ||
        defaultTargetPlatform == TargetPlatform.windows ||
        defaultTargetPlatform == TargetPlatform.linux;

    final ambientTier = resolveAmbientGlassTier(context);
    final isSolid = ambientTier == GrassBagGlassTier.solid;
    final highContrast = MediaQuery.highContrastOf(context);
    const bubbleRadius = BorderRadius.only(
      topLeft: Radius.circular(21),
      topRight: Radius.circular(21),
      bottomLeft: Radius.circular(21),
      bottomRight: Radius.circular(6),
    );
    final bubbleSurface = Container(
      key: _headerKey,
      padding: const EdgeInsets.symmetric(horizontal: 15.5, vertical: 11.5),
      decoration: ShapeDecoration(
        color: isSolid ? t.userBubble : null,
        gradient: isSolid
            ? null
            : LinearGradient(
                begin: Alignment.topCenter,
                end: Alignment.bottomCenter,
                colors: t.isDark
                    ? [
                        Color.lerp(
                          Color.lerp(t.userBubble, t.primary, 0.08)!,
                          Colors.white,
                          0.07,
                        )!.withValues(alpha: 0.86),
                        Color.lerp(t.userBubble, Colors.white, 0.01)!
                            .withValues(alpha: 0.78),
                      ]
                    : [
                        Color.lerp(t.userBubble, Colors.white, 0.22)!
                            .withValues(alpha: 0.88),
                        t.userBubble.withValues(alpha: 0.76),
                      ],
              ),
        shape: RoundedSuperellipseBorder(
          borderRadius: bubbleRadius,
          side: highContrast
              ? BorderSide(
                  color: widget.isSteer ? t.primary : t.sepStrong,
                  width: widget.isSteer ? 1.1 : 0.9,
                )
              : (isSolid
                  ? BorderSide(
                      color: widget.isSteer
                          ? (t.isDark
                              ? t.primaryHi.withValues(alpha: 0.42)
                              : t.primary.withValues(alpha: 0.28))
                          : t.sep,
                      width: widget.isSteer ? 0.75 : 0.6,
                    )
                  : BorderSide.none),
        ),
        shadows: isSolid
            ? const []
            : [
                BoxShadow(
                  color: Colors.black.withValues(alpha: t.isDark ? 0.10 : 0.03),
                  blurRadius: t.isDark ? 10 : 8,
                  offset: const Offset(0, 2),
                ),
              ],
      ),
      child: _UserMessageContent(
        msg: widget.msg,
        turnId: widget.turnId,
        revealed: _secretRevealed,
        onToggleReveal: () => setState(() => _secretRevealed = !_secretRevealed),
        longExpanded: _longExpanded,
        onToggleLongExpand: () {
          if (_longExpanded) {
            _collapseWithViewportAnchor(
              context: context,
              headerKey: _headerKey,
              onCollapse: () => setState(() => _longExpanded = false),
            );
          } else {
            setState(() => _longExpanded = true);
          }
        },
      ),
    );
    final bubbleBox = (isSolid || highContrast)
        ? bubbleSurface
        : CustomPaint(
            foregroundPainter: GrassBagFresnelRimPainter(
              isDark: t.isDark,
              customBorderRadius: bubbleRadius,
              accent: widget.isSteer ? (t.isDark ? t.primaryHi : t.primary) : null,
              tinted: true,
              frosted: ambientTier == GrassBagGlassTier.frosted,
              paintTopSheen: false,
              strokeWidth: widget.isSteer ? 0.65 : 0.5,
            ),
            child: bubbleSurface,
          );
    void openUserBubbleMenu(Offset globalPos, Rect? targetRect) {
      unawaited(
        showGrassBagGlassContextMenu(
          context,
          tier: ambientTier,
          targetRect: targetRect,
          globalAnchor: globalPos,
          menuWidth: 232.0,
          items: [
            if (widget.onRecallTurn != null)
              GrassBagContextMenuItem(
                label: widget.isTurnStreaming ? '停止并撤回' : '撤回消息',
                icon: CupertinoIcons.arrow_uturn_left,
                accentColor: t.primary,
                onTap: widget.onRecallTurn!,
              ),
            if (widget.onPrefillPrompt != null &&
                (widget.msg.text.trim().isNotEmpty || widget.msg.attachments.isNotEmpty))
              GrassBagContextMenuItem(
                label: '编辑重发',
                icon: CupertinoIcons.pencil,
                onTap: () => widget.onPrefillPrompt!(widget.msg.text),
              ),
            if (widget.onRegenerate != null && !widget.isTurnStreaming)
              GrassBagContextMenuItem(
                label: '重新生成回复',
                icon: CupertinoIcons.arrow_clockwise,
                onTap: widget.onRegenerate!,
              ),
            if (widget.onQuoteText != null && widget.msg.text.trim().isNotEmpty)
              GrassBagContextMenuItem(
                label: '引用提问',
                icon: CupertinoIcons.quote_bubble,
                dividerBefore: true,
                onTap: () => widget.onQuoteText!(widget.msg.text),
              ),
            if (widget.msg.text.isNotEmpty)
              GrassBagContextMenuItem(
                label: '复制全文',
                icon: CupertinoIcons.doc_on_doc,
                onTap: _handleCopy,
              ),
            if (widget.onForkBefore != null && !widget.isTurnStreaming)
              GrassBagContextMenuItem(
                label: '从此处分叉对话',
                icon: CupertinoIcons.arrow_branch,
                dividerBefore: true,
                onTap: widget.onForkBefore!,
              ),
          ],
        ),
      );
    }

    final bubble = Listener(
      behavior: HitTestBehavior.translucent,
      onPointerDown: (_) => GrassBagSelectionOriginTracker.record(
        turnId: widget.turnId,
        sourceLabel: '我的提问',
      ),
      child: GestureDetector(
        behavior: HitTestBehavior.translucent,
        onLongPressStart: widget.msg.text.trim().isEmpty
            ? (d) {
                final box = _headerKey.currentContext?.findRenderObject();
                final rect = (box is RenderBox && box.hasSize && box.attached)
                    ? (box.localToGlobal(Offset.zero) & box.size)
                    : null;
                GrassBagHaptics.selection();
                openUserBubbleMenu(d.globalPosition, rect);
              }
            : null,
        onSecondaryTapUp: (d) {
          final box = _headerKey.currentContext?.findRenderObject();
          final rect = (box is RenderBox && box.hasSize && box.attached)
              ? (box.localToGlobal(Offset.zero) & box.size)
              : null;
          openUserBubbleMenu(d.globalPosition, rect);
        },
        child: Material(
          type: MaterialType.transparency,
          child: bubbleBox,
        ),
      ),
    );

    return LayoutBuilder(
      builder: (context, constraints) {
        final maxBubbleW = constraints.maxWidth.isFinite
            ? math.min(480.0, math.max(220.0, constraints.maxWidth * 0.84))
            : 480.0;
        return Align(
          alignment: Alignment.centerRight,
          child: MouseRegion(
            onEnter: (_) => setState(() => _hovered = true),
            onExit: (_) => setState(() => _hovered = false),
            child: ConstrainedBox(
              constraints: BoxConstraints(maxWidth: maxBubbleW),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.end,
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (widget.isSteer)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 5, right: 2),
                      child: Container(
                        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2.5),
                        decoration: ShapeDecoration(
                          color: t.primarySoft,
                          shape: const StadiumBorder(),
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(
                              CupertinoIcons.arrow_turn_down_right,
                              size: 10.5,
                              color: t.primary,
                            ),
                            const SizedBox(width: 4),
                            Text(
                              '插话引导',
                              style: TextStyle(
                                fontSize: 10.5,
                                fontWeight: FontWeight.w600,
                                color: t.primary,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  GrassBagSelectableScope(
                    onSelectionChanged: (content) {
                      _selectedPlainText = content?.plainText ?? '';
                    },
                    contextMenuBuilder: widget.onQuoteText != null
                        ? buildGrassBagSelectableContextMenuWithQuote(
                            onQuoteSelectedText: widget.onQuoteText!,
                            getSelectedText: () => _selectedPlainText,
                          )
                        : buildGrassBagSelectableContextMenu,
                    child: bubble,
                  ),
                  SelectionContainer.disabled(
                    child: Padding(
                    padding: const EdgeInsets.only(top: 3, right: 2),
                    child: Wrap(
                      alignment: WrapAlignment.end,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      spacing: 4,
                      runSpacing: 2,
                      children: [
                        if (widget.branchInfo != null &&
                            widget.branchInfo!.totalCount > 1 &&
                            widget.onSwitchBranch != null)
                          _TurnBranchVariantPill(
                            currentIndex: widget.branchInfo!.currentIndex,
                            totalCount: widget.branchInfo!.totalCount,
                            onSwitch: widget.onSwitchBranch!,
                          ),
                        if (timeStr != null)
                          GestureDetector(
                            behavior: HitTestBehavior.opaque,
                            onTap: () {
                              final box = _headerKey.currentContext?.findRenderObject();
                              final rect = (box is RenderBox && box.hasSize && box.attached)
                                  ? (box.localToGlobal(Offset.zero) & box.size)
                                  : null;
                              GrassBagHaptics.selection();
                              openUserBubbleMenu(rect?.bottomRight ?? Offset.zero, rect);
                            },
                            onLongPressStart: (d) {
                              final box = _headerKey.currentContext?.findRenderObject();
                              final rect = (box is RenderBox && box.hasSize && box.attached)
                                  ? (box.localToGlobal(Offset.zero) & box.size)
                                  : null;
                              GrassBagHaptics.selection();
                              openUserBubbleMenu(d.globalPosition, rect);
                            },
                            child: Padding(
                              padding: const EdgeInsets.symmetric(vertical: 4, horizontal: 2),
                              child: Text(
                                timeStr,
                                style: TextStyle(
                                  fontSize: 10.5,
                                  fontFeatures: const [FontFeature.tabularFigures()],
                                  color: t.text3.withValues(alpha: 0.74),
                                ),
                              ),
                            ),
                          ),
                        if (widget.isTurnStreaming && widget.onRecallTurn != null)
                          Tooltip(
                            message: '停止当前生成并将本条消息撤回输入框重新编辑',
                            child: GrassBagSpringTap(
                              key: const ValueKey('user-msg-live-recall-btn'),
                              onTap: widget.onRecallTurn!,
                              pressedScale: 0.92,
                              enablePointerGlow: false,
                              haptic: true,
                              minHitHeight: 36,
                              child: Container(
                                padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 3.5),
                                decoration: ShapeDecoration(
                                  color: t.primary.withValues(alpha: t.isDark ? 0.20 : 0.11),
                                  shape: const StadiumBorder(),
                                ),
                                child: Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    Icon(
                                      CupertinoIcons.arrow_uturn_left,
                                      size: 11,
                                      color: t.primary,
                                    ),
                                    const SizedBox(width: 4),
                                    Text(
                                      '停止并撤回',
                                      style: TextStyle(
                                        fontSize: 11,
                                        fontWeight: FontWeight.w600,
                                        color: t.primary,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                          ),
                        Focus(
                          canRequestFocus: false,
                          onFocusChange: (focused) {
                            if (_actionsFocused != focused) {
                              setState(() => _actionsFocused = focused);
                            }
                          },
                          child: () {
                            final iconColor =
                                isDesktop ? t.text3 : t.text3.withValues(alpha: 0.62);
                            final row = Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                if (timeStr != null || widget.isTurnStreaming)
                                  const SizedBox(width: 3),
                                if (widget.msg.text.isNotEmpty)
                                  Tooltip(
                                    message: _copied
                                        ? (widget.msg.maskedRanges.isNotEmpty && !_secretRevealed
                                            ? '已复制脱敏文本'
                                            : '已复制')
                                        : '复制消息',
                                    child: FocusableActionDetector(
                                      shortcuts: const {
                                        SingleActivator(LogicalKeyboardKey.enter): ActivateIntent(),
                                        SingleActivator(LogicalKeyboardKey.space): ActivateIntent(),
                                      },
                                      actions: {
                                        ActivateIntent: CallbackAction<ActivateIntent>(
                                          onInvoke: (_) {
                                            _handleCopy();
                                            return null;
                                          },
                                        ),
                                      },
                                      child: GrassBagSpringTap(
                                        onTap: _handleCopy,
                                        pressedScale: 0.9,
                                        enablePointerGlow: false,
                                        haptic: true,
                                        minHitWidth: 36,
                                        minHitHeight: 34,
                                        child: SizedBox(
                                          width: 32,
                                          height: 28,
                                          child: Center(
                                            child: GrassBagCopyMorphIcon(
                                              copied: _copied,
                                              color: iconColor,
                                              copiedColor: t.ok,
                                              size: 13.5,
                                            ),
                                          ),
                                        ),
                                      ),
                                    ),
                                  ),
                                if (!widget.isTurnStreaming && widget.onRecallTurn != null) ...[
                                  const SizedBox(width: 2),
                                  Tooltip(
                                    message: '撤回消息到输入框',
                                    child: FocusableActionDetector(
                                      shortcuts: const {
                                        SingleActivator(LogicalKeyboardKey.enter): ActivateIntent(),
                                        SingleActivator(LogicalKeyboardKey.space): ActivateIntent(),
                                      },
                                      actions: {
                                        ActivateIntent: CallbackAction<ActivateIntent>(
                                          onInvoke: (_) {
                                            widget.onRecallTurn!();
                                            return null;
                                          },
                                        ),
                                      },
                                      child: GrassBagSpringTap(
                                        key: const ValueKey('user-msg-recall-btn'),
                                        onTap: widget.onRecallTurn!,
                                        pressedScale: 0.9,
                                        enablePointerGlow: false,
                                        haptic: true,
                                        minHitWidth: 36,
                                        minHitHeight: 34,
                                        child: SizedBox(
                                          width: 32,
                                          height: 28,
                                          child: Center(
                                            child: Icon(
                                              CupertinoIcons.arrow_uturn_left,
                                              size: 13.5,
                                              color: iconColor,
                                            ),
                                          ),
                                        ),
                                      ),
                                    ),
                                  ),
                                ],
                                if (widget.onQuoteText != null && widget.msg.text.trim().isNotEmpty) ...[
                                  const SizedBox(width: 2),
                                  Tooltip(
                                    message: '引用消息',
                                    child: FocusableActionDetector(
                                      shortcuts: const {
                                        SingleActivator(LogicalKeyboardKey.enter): ActivateIntent(),
                                        SingleActivator(LogicalKeyboardKey.space): ActivateIntent(),
                                      },
                                      actions: {
                                        ActivateIntent: CallbackAction<ActivateIntent>(
                                          onInvoke: (_) {
                                            GrassBagHaptics.selection();
                                            widget.onQuoteText!(widget.msg.text.trim());
                                            return null;
                                          },
                                        ),
                                      },
                                      child: GrassBagSpringTap(
                                        onTap: () {
                                          widget.onQuoteText!(widget.msg.text.trim());
                                        },
                                        pressedScale: 0.9,
                                        enablePointerGlow: false,
                                        haptic: true,
                                        minHitWidth: 36,
                                        minHitHeight: 34,
                                        child: SizedBox(
                                          width: 32,
                                          height: 28,
                                          child: Center(
                                            child: Icon(
                                              CupertinoIcons.quote_bubble,
                                              size: 13.5,
                                              color: iconColor,
                                            ),
                                          ),
                                        ),
                                      ),
                                    ),
                                  ),
                                ],
                                if (widget.onPrefillPrompt != null &&
                                    (widget.msg.text.trim().isNotEmpty ||
                                        widget.msg.attachments.isNotEmpty)) ...[
                                  const SizedBox(width: 2),
                                  Tooltip(
                                    message: '编辑重发',
                                    child: FocusableActionDetector(
                                      shortcuts: const {
                                        SingleActivator(LogicalKeyboardKey.enter): ActivateIntent(),
                                        SingleActivator(LogicalKeyboardKey.space): ActivateIntent(),
                                      },
                                      actions: {
                                        ActivateIntent: CallbackAction<ActivateIntent>(
                                          onInvoke: (_) {
                                            widget.onPrefillPrompt!(widget.msg.text);
                                            return null;
                                          },
                                        ),
                                      },
                                      child: GrassBagSpringTap(
                                        onTap: () => widget.onPrefillPrompt!(widget.msg.text),
                                        pressedScale: 0.9,
                                        enablePointerGlow: false,
                                        haptic: true,
                                        minHitWidth: 36,
                                        minHitHeight: 34,
                                        child: SizedBox(
                                          width: 32,
                                          height: 28,
                                          child: Center(
                                            child: Icon(
                                              CupertinoIcons.pencil,
                                              size: 13.5,
                                              color: iconColor,
                                            ),
                                          ),
                                        ),
                                      ),
                                    ),
                                  ),
                                ],
                                const SizedBox(width: 2),
                                Builder(
                                  builder: (moreCtx) => Tooltip(
                                    message: '更多消息操作',
                                    child: GrassBagSpringTap(
                                      key: const ValueKey('user-msg-more-btn'),
                                      onTap: () {
                                        final box = _headerKey.currentContext?.findRenderObject() ??
                                            moreCtx.findRenderObject();
                                        final rect = (box is RenderBox && box.hasSize && box.attached)
                                            ? (box.localToGlobal(Offset.zero) & box.size)
                                            : null;
                                        openUserBubbleMenu(rect?.bottomRight ?? Offset.zero, rect);
                                      },
                                      pressedScale: 0.9,
                                      enablePointerGlow: false,
                                      haptic: true,
                                      minHitWidth: 36,
                                      minHitHeight: 34,
                                      child: SizedBox(
                                        width: 30,
                                        height: 28,
                                        child: Center(
                                          child: Icon(
                                            CupertinoIcons.ellipsis,
                                            size: 13.5,
                                            color: iconColor,
                                          ),
                                        ),
                                      ),
                                    ),
                                  ),
                                ),
                              ],
                            );
                            if (!isDesktop) return row;
                            final showActions = _hovered || _copied || _actionsFocused;
                            // Collapse horizontal width to 0 when unhovered on desktop so the
                            // timestamp & `< 1 / N >` branch pill sit flush-right under the bubble tail!
                            return IgnorePointer(
                              ignoring: !showActions,
                              child: ClipRect(
                                child: AnimatedAlign(
                                  alignment: Alignment.centerLeft,
                                  widthFactor: showActions ? 1.0 : 0.0,
                                  duration: const Duration(milliseconds: 160),
                                  curve: Curves.easeOutCubic,
                                  child: AnimatedOpacity(
                                    opacity: showActions ? 1.0 : 0.0,
                                    duration: const Duration(milliseconds: 140),
                                    child: row,
                                  ),
                                ),
                              ),
                            );
                          }(),
                        ),
                      ],
                    ),
                  ),
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }
}

class _UserMessageContent extends ConsumerWidget {
  const _UserMessageContent({
    required this.msg,
    this.turnId,
    required this.revealed,
    required this.onToggleReveal,
    required this.longExpanded,
    required this.onToggleLongExpand,
  });

  final NormalizedUserMessage msg;
  final String? turnId;
  final bool revealed;
  final VoidCallback onToggleReveal;
  final bool longExpanded;
  final VoidCallback onToggleLongExpand;

  static int _countLines(String s) {
    var count = 1;
    for (var i = 0; i < s.length; i++) {
      if (s.codeUnitAt(i) == 0x0A) count++;
    }
    return count;
  }

  static String _formatBytes(num? raw) {
    if (raw == null || raw <= 0) return '';
    final b = raw.toDouble();
    if (b < 1024) return '${b.round()} B';
    if (b < 1024 * 1024) return '${(b / 1024).toStringAsFixed(1)} KB';
    return '${(b / (1024 * 1024)).toStringAsFixed(1)} MB';
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final t = GrassBagTokens.of(context);
    final hasAttachments = msg.attachments.isNotEmpty;
    final detachedReferences = <Map<String, dynamic>?>[
      for (final refItem in msg.references)
        () {
          final kind = (refItem['kind'] ?? refItem['type'] ?? 'file').toString();
          final path =
              (refItem['path'] ?? refItem['value'] ?? refItem['id'] ?? '').toString().trim();
          if (kind != 'session' &&
              path.isNotEmpty &&
              (msg.text.contains('@$path') || msg.text.contains('＠$path'))) {
            return null;
          }
          return refItem;
        }(),
    ].whereType<Map<String, dynamic>>().toList(growable: false);
    final hasReferences = detachedReferences.isNotEmpty;
    final lineCount = _countLines(msg.text);
    final isLongMessage = lineCount > 10 || msg.text.length > 620;
    final expandLabel = longExpanded
        ? '收起内容'
        : (lineCount > 7 ? '展开全部（共 $lineCount 行）' : '展开全部（共 ${msg.text.length} 字）');

    Widget buildExpandToggle() {
      return SelectionContainer.disabled(
        child: GrassBagSpringTap(
          onTap: onToggleLongExpand,
          pressedScale: 0.95,
          enablePointerGlow: false,
          haptic: true,
          child: GrassBagFresnelGlassSurface(
            isPill: true,
            innerWell: true,
            interactive: true,
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  expandLabel,
                  style: TextStyle(
                    fontSize: 11.5,
                    fontWeight: FontWeight.w600,
                    color: t.primary,
                  ),
                ),
                const SizedBox(width: 3),
                Icon(
                  longExpanded ? CupertinoIcons.chevron_up : CupertinoIcons.chevron_down,
                  size: 11,
                  color: t.primary,
                ),
              ],
            ),
          ),
        ),
      );
    }

    Widget buildQuoteCard(String quoteText, String searchQ, bool isActiveSearchTurn) {
      final quoteStyle = TextStyle(
        fontSize: 12.5,
        height: 1.42,
        color: t.text2,
      );
      return Padding(
        padding: const EdgeInsets.only(bottom: 8),
        child: ClipRSuperellipse(
          borderRadius: BorderRadius.circular(12),
          child: Container(
            padding: const EdgeInsets.fromLTRB(9, 6, 10, 6),
            decoration: BoxDecoration(
              color: t.isDark
                  ? Colors.white.withValues(alpha: 0.065)
                  : Colors.black.withValues(alpha: 0.045),
              border: Border(
                left: BorderSide(color: t.primary.withValues(alpha: 0.85), width: 2.5),
              ),
            ),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Padding(
                  padding: const EdgeInsets.only(top: 2),
                  child: Icon(
                    CupertinoIcons.quote_bubble_fill,
                    size: 11,
                    color: t.primary.withValues(alpha: 0.85),
                  ),
                ),
                const SizedBox(width: 6),
                Flexible(
                  child: searchQ.isEmpty
                      ? Text(
                          quoteText,
                          maxLines: longExpanded ? null : 3,
                          overflow: longExpanded ? TextOverflow.visible : TextOverflow.ellipsis,
                          style: quoteStyle,
                        )
                      : Text.rich(
                          TextSpan(
                            style: quoteStyle,
                            children: _buildHighlightedTextSpans(
                              quoteText,
                              searchQ,
                              t,
                              isActiveTurn: isActiveSearchTurn,
                              baseStyle: quoteStyle,
                            ),
                          ),
                          maxLines: longExpanded ? null : 3,
                          overflow: longExpanded ? TextOverflow.visible : TextOverflow.ellipsis,
                        ),
                ),
              ],
            ),
          ),
        ),
      );
    }

    ({String quote, String body})? splitLeadingQuote(String raw) {
      if (!raw.startsWith('>')) return null;
      final lines = raw.split('\n');
      final quoteLines = <String>[];
      var i = 0;
      while (i < lines.length) {
        final l = lines[i];
        if (l.startsWith('> ')) {
          quoteLines.add(l.substring(2));
          i++;
        } else if (l == '>') {
          quoteLines.add('');
          i++;
        } else if (l.startsWith('>')) {
          quoteLines.add(l.substring(1));
          i++;
        } else {
          break;
        }
      }
      if (quoteLines.isEmpty) return null;
      while (i < lines.length && lines[i].trim().isEmpty) {
        i++;
      }
      final q = quoteLines.join('\n').trim();
      if (q.isEmpty) return null;
      return (quote: q, body: i < lines.length ? lines.sublist(i).join('\n') : '');
    }

    Widget buildTextWidget() {
      final searchScope = GrassBagChatSearchScope.maybeOf(context);
      final searchQ = searchScope?.query.trim() ?? '';
      final isActiveSearchTurn = searchScope?.activeTurnId != null &&
          turnId != null &&
          searchScope!.activeTurnId == turnId;
      Widget buildHighlightedUserText(
        String text, {
        required TextStyle style,
        int? maxLines,
        TextOverflow? overflow,
        bool fadeBottom = false,
      }) {
        Widget inner;
        if (searchQ.isNotEmpty) {
          inner = Text.rich(
            TextSpan(
              style: style,
              children: _buildHighlightedTextSpans(
                text,
                searchQ,
                t,
                isActiveTurn: isActiveSearchTurn,
                baseStyle: style,
              ),
            ),
            maxLines: maxLines,
            overflow: overflow,
          );
        } else if (!text.contains('`') && !text.contains('@') && !text.contains('＠')) {
          inner = Text(text, maxLines: maxLines, overflow: overflow, style: style);
        } else {
          final tokenRe = RegExp(
            r'(`[^`\n]+`)|((?:^|(?<=[^a-zA-Z0-9._+-]))[@＠][^\s\u3000，。！？；：、（）【】《》“”"' "'" r'()\[\]{}<>,;!?]+)',
          );
          final spans = <InlineSpan>[];
          var last = 0;
          for (final m in tokenRe.allMatches(text)) {
            if (m.start > last) {
              spans.add(TextSpan(text: text.substring(last, m.start)));
            }
            final tok = m.group(0)!;
            if (tok.startsWith('`')) {
              final codeInner = tok.substring(1, tok.length - 1);
              spans.add(
                TextSpan(
                  text: codeInner,
                  style: style.copyWith(
                    fontFamily: 'monospace',
                    fontSize: (style.fontSize ?? 14.5) - 1.0,
                    fontWeight: FontWeight.w500,
                    color: t.isDark ? t.primaryHi : t.primary,
                    backgroundColor: t.isDark
                        ? Colors.white.withValues(alpha: 0.10)
                        : Colors.black.withValues(alpha: 0.06),
                  ),
                ),
              );
            } else {
              final isSess = tok.startsWith('@session:') || tok.startsWith('＠session:');
              final rawPath = tok.substring(1);
              final isFolder = !isSess && rawPath.endsWith('/') && rawPath.length > 1;
              final canPreview = !isSess && !isFolder && _looksLikeWorkspaceFilePath(rawPath);
              final anchor = canPreview ? parseFilePathAnchor(rawPath) : null;
              if (!isSess && !isFolder && !canPreview) {
                spans.add(
                  TextSpan(
                    text: tok,
                    style: style.copyWith(
                      fontWeight: FontWeight.w600,
                      color: t.isDark ? t.primaryHi : t.primary,
                    ),
                  ),
                );
              } else {
                final cleanPath = anchor?.path ?? rawPath;
                final String baseLabel;
                if (isSess) {
                  baseLabel = rawPath.replaceFirst(RegExp(r'^session:'), '');
                } else if (isFolder) {
                  final noTrail = rawPath.substring(0, rawPath.length - 1);
                  final segs = noTrail.split('/').where((s) => s.isNotEmpty).toList(growable: false);
                  baseLabel = segs.isNotEmpty ? '${segs.last}/' : rawPath;
                } else {
                  final segs =
                      cleanPath.split('/').where((s) => s.isNotEmpty).toList(growable: false);
                  baseLabel = segs.isNotEmpty ? segs.last : cleanPath;
                }
                final startL = anchor?.startLine;
                final endL = anchor?.endLine;
                final lineBadge = startL != null
                    ? ((endL != null && endL > startL) ? 'L$startL-$endL' : 'L$startL')
                    : '';
                final accent = isSess ? t.dusk : (isFolder ? t.ok : t.primary);
                final fg = isSess
                    ? t.dusk
                    : (isFolder ? t.ok : (t.isDark ? t.primaryHi : t.primary));
                final icon = isSess
                    ? CupertinoIcons.chat_bubble_text_fill
                    : (isFolder ? CupertinoIcons.folder_fill : previewFileIcon(cleanPath));
                spans.add(
                  WidgetSpan(
                    alignment: PlaceholderAlignment.middle,
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 1.5, vertical: 0.5),
                      child: GestureDetector(
                        behavior: HitTestBehavior.opaque,
                        onTap: anchor != null
                            ? () => showWorkspaceFilePreviewSheet(
                                  context,
                                  path: anchor.path,
                                  title: baseLabel,
                                  initialLine: anchor.startLine,
                                  highlightEndLine: anchor.endLine,
                                )
                            : null,
                        child: Container(
                          padding: const EdgeInsets.symmetric(horizontal: 6.5, vertical: 2.0),
                          decoration: ShapeDecoration(
                            color: accent.withValues(alpha: t.isDark ? 0.22 : 0.12),
                            shape: RoundedSuperellipseBorder(
                              borderRadius: BorderRadius.circular(7),
                              side: BorderSide(
                                color: accent.withValues(alpha: t.isDark ? 0.36 : 0.24),
                                width: 0.65,
                              ),
                            ),
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(icon, size: 11.5, color: fg),
                              const SizedBox(width: 4),
                              ConstrainedBox(
                                constraints: const BoxConstraints(maxWidth: 164),
                                child: Text(
                                  baseLabel,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: style.copyWith(
                                    fontFamily: isSess ? null : 'monospace',
                                    fontSize: (style.fontSize ?? 14.5) - 2.0,
                                    height: 1.2,
                                    fontWeight: FontWeight.w600,
                                    color: fg,
                                  ),
                                ),
                              ),
                              if (lineBadge.isNotEmpty) ...[
                                const SizedBox(width: 4),
                                Container(
                                  padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 0.5),
                                  decoration: ShapeDecoration(
                                    color: accent.withValues(alpha: t.isDark ? 0.26 : 0.14),
                                    shape: RoundedSuperellipseBorder(
                                      borderRadius: BorderRadius.circular(4),
                                    ),
                                  ),
                                  child: Text(
                                    lineBadge,
                                    style: TextStyle(
                                      fontFamily: 'monospace',
                                      fontSize: 10,
                                      height: 1.15,
                                      fontWeight: FontWeight.w700,
                                      fontFeatures: const [FontFeature.tabularFigures()],
                                      color: fg,
                                    ),
                                  ),
                                ),
                              ],
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
                );
              }
            }
            last = m.end;
          }
          if (last < text.length) {
            spans.add(TextSpan(text: text.substring(last)));
          }
          inner = Text.rich(
            TextSpan(style: style, children: spans),
            maxLines: maxLines,
            overflow: overflow,
          );
        }
        if (!fadeBottom) return inner;
        return ShaderMask(
          shaderCallback: (bounds) => const LinearGradient(
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
            stops: [0.0, 0.76, 1.0],
            colors: [Colors.white, Colors.white, Color(0x18FFFFFF)],
          ).createShader(bounds),
          blendMode: BlendMode.dstIn,
          child: inner,
        );
      }

      if (msg.maskedRanges.isEmpty) {
        final parsedQuote = splitLeadingQuote(msg.text);
        if (parsedQuote != null) {
          final bodyText = parsedQuote.body;
          final bodyLines = _countLines(bodyText);
          final isLongBody = bodyLines > 9 || bodyText.length > 560;
          final isLongQuote = _countLines(parsedQuote.quote) > 3 || parsedQuote.quote.length > 150;
          final bodyStyle = TextStyle(
            fontSize: 14.5,
            height: 1.55,
            letterSpacing: -0.1,
            color: t.text,
          );
          return AnimatedSize(
            duration: GrassBagMotion.duration(context, const Duration(milliseconds: 200)),
            curve: Curves.easeOutCubic,
            alignment: Alignment.topLeft,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                buildQuoteCard(parsedQuote.quote, searchQ, isActiveSearchTurn),
                if (bodyText.isNotEmpty)
                  buildHighlightedUserText(
                    bodyText,
                    style: bodyStyle,
                    maxLines: (isLongBody && !longExpanded) ? 7 : null,
                    overflow: (isLongBody && !longExpanded)
                        ? TextOverflow.ellipsis
                        : TextOverflow.visible,
                    fadeBottom: isLongBody && !longExpanded,
                  ),
                if (isLongBody || isLongQuote) ...[
                  const SizedBox(height: 6),
                  buildExpandToggle(),
                ],
              ],
            ),
          );
        }
        if (msg.text.contains('```') && (!isLongMessage || longExpanded)) {
          final fenceRe = RegExp(r'```([^\n`]*)\n([\s\S]*?)```');
          final matches = fenceRe.allMatches(msg.text).toList(growable: false);
          if (matches.isNotEmpty) {
            final baseStyle =
                TextStyle(fontSize: 14.5, height: 1.55, letterSpacing: -0.1, color: t.text);
            final blocks = <Widget>[];
            var cursor = 0;
            for (final m in matches) {
              if (m.start > cursor) {
                final prose = msg.text.substring(cursor, m.start).trim();
                if (prose.isNotEmpty) {
                  blocks.add(buildHighlightedUserText(prose, style: baseStyle));
                  blocks.add(const SizedBox(height: 8));
                }
              }
              final lang = (m.group(1) ?? '').trim();
              final code = (m.group(2) ?? '').trimRight();
              blocks.add(
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.fromLTRB(10, 7, 10, 8),
                  decoration: ShapeDecoration(
                    color: t.isDark
                        ? Colors.black.withValues(alpha: 0.28)
                        : Colors.black.withValues(alpha: 0.055),
                    shape: RoundedSuperellipseBorder(
                      borderRadius: BorderRadius.circular(12),
                      side: BorderSide(
                        color: t.isDark ? Colors.white.withValues(alpha: 0.09) : t.sep,
                        width: 0.55,
                      ),
                    ),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Row(
                        children: [
                          Text(
                            lang.isEmpty ? 'code' : lang,
                            style: TextStyle(
                              fontFamily: 'monospace',
                              fontSize: 10.5,
                              fontWeight: FontWeight.w600,
                              color: t.text3,
                            ),
                          ),
                          const Spacer(),
                          SelectionContainer.disabled(
                            child: GestureDetector(
                              behavior: HitTestBehavior.opaque,
                              onTap: () {
                                Clipboard.setData(ClipboardData(text: code));
                                GrassBagHaptics.selection();
                              },
                              child: Padding(
                                padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
                                child: Icon(CupertinoIcons.doc_on_doc, size: 12, color: t.text3),
                              ),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 4),
                      Text(
                        code,
                        style: TextStyle(
                          fontFamily: 'monospace',
                          fontSize: 12.5,
                          height: 1.45,
                          color: t.text,
                        ),
                      ),
                    ],
                  ),
                ),
              );
              blocks.add(const SizedBox(height: 8));
              cursor = m.end;
            }
            if (cursor < msg.text.length) {
              final tail = msg.text.substring(cursor).trim();
              if (tail.isNotEmpty) {
                blocks.add(buildHighlightedUserText(tail, style: baseStyle));
              }
            }
            if (blocks.isNotEmpty && blocks.last is SizedBox) {
              blocks.removeLast();
            }
            if (isLongMessage) {
              blocks.add(const SizedBox(height: 6));
              blocks.add(buildExpandToggle());
            }
            return Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: blocks,
            );
          }
        }
        if (!isLongMessage) {
          return buildHighlightedUserText(
            msg.text,
            style: TextStyle(fontSize: 14.5, height: 1.55, letterSpacing: -0.1, color: t.text),
          );
        }
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            AnimatedSize(
              duration: GrassBagMotion.duration(context, const Duration(milliseconds: 220)),
              curve: Curves.easeOutCubic,
              alignment: Alignment.topLeft,
              child: buildHighlightedUserText(
                msg.text,
                maxLines: longExpanded ? null : 7,
                overflow: longExpanded ? TextOverflow.visible : TextOverflow.ellipsis,
                fadeBottom: !longExpanded,
                style: TextStyle(fontSize: 14.5, height: 1.55, letterSpacing: -0.1, color: t.text),
              ),
            ),
            const SizedBox(height: 6),
            buildExpandToggle(),
          ],
        );
      }

      final maskedBaseStyle = TextStyle(
        fontSize: 14.5,
        height: 1.55,
        letterSpacing: -0.1,
        color: t.text,
      );
      final spans = <InlineSpan>[];
      var cursor = 0;
      for (final range in msg.maskedRanges) {
        final start = range.start.clamp(0, msg.text.length);
        final end = range.end.clamp(start, msg.text.length);
        if (start > cursor) {
          final plainSeg = msg.text.substring(cursor, start);
          if (searchQ.isEmpty) {
            spans.add(TextSpan(text: plainSeg));
          } else {
            spans.addAll(
              _buildHighlightedTextSpans(
                plainSeg,
                searchQ,
                t,
                isActiveTurn: isActiveSearchTurn,
                baseStyle: maskedBaseStyle,
              ),
            );
          }
        }
        final rawSecret = msg.text.substring(start, end);
        final masked = revealed
            ? rawSecret
            : '${rawSecret.substring(0, range.visiblePrefix.clamp(0, rawSecret.length))}••••••••';
        spans.add(
          WidgetSpan(
            alignment: PlaceholderAlignment.middle,
            child: SelectionContainer.disabled(
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 2),
                child: GrassBagSpringTap(
                  onTap: onToggleReveal,
                  pressedScale: 0.94,
                  enablePointerGlow: false,
                  haptic: true,
                  child: GrassBagFresnelGlassSurface(
                    borderRadius: 8,
                    innerWell: true,
                    interactive: true,
                    tintColor: t.primarySoft,
                    padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2.5),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Flexible(
                          child: Text(
                            masked,
                            softWrap: true,
                            style: TextStyle(
                              fontFamily: 'monospace',
                              fontSize: 11.5,
                              fontWeight: FontWeight.w500,
                              color: t.text,
                            ),
                          ),
                        ),
                        const SizedBox(width: 5),
                        Icon(
                          revealed ? CupertinoIcons.eye_slash : CupertinoIcons.eye,
                          size: 13,
                          color: t.primary,
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
        cursor = end;
      }
      if (cursor < msg.text.length) {
        final tailSeg = msg.text.substring(cursor);
        if (searchQ.isEmpty) {
          spans.add(TextSpan(text: tailSeg));
        } else {
          spans.addAll(
            _buildHighlightedTextSpans(
              tailSeg,
              searchQ,
              t,
              isActiveTurn: isActiveSearchTurn,
              baseStyle: maskedBaseStyle,
            ),
          );
        }
      }
      final richText = Text.rich(
        TextSpan(
          style: TextStyle(fontSize: 14.5, height: 1.55, letterSpacing: -0.1, color: t.text),
          children: spans,
        ),
      );
      if (!isLongMessage) return richText;
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          AnimatedSize(
            duration: const Duration(milliseconds: 220),
            curve: Curves.easeOutCubic,
            alignment: Alignment.topLeft,
            child: longExpanded
                ? richText
                : ConstrainedBox(
                    constraints: const BoxConstraints(maxHeight: 168),
                    child: ClipRect(
                      child: ShaderMask(
                        blendMode: BlendMode.dstIn,
                        shaderCallback: (bounds) => const LinearGradient(
                          begin: Alignment.topCenter,
                          end: Alignment.bottomCenter,
                          colors: [Colors.white, Colors.white, Colors.transparent],
                          stops: [0.0, 0.72, 1.0],
                        ).createShader(bounds),
                        child: SingleChildScrollView(
                          physics: const NeverScrollableScrollPhysics(),
                          child: richText,
                        ),
                      ),
                    ),
                  ),
          ),
          const SizedBox(height: 6),
          buildExpandToggle(),
        ],
      );
    }

    if (!hasAttachments && !hasReferences) return buildTextWidget();

    final temporaryOwner = GrassBagNativeBridge.instance.isAndroidNative
        ? ref.watch(appProvider.select((s) => s.isTemporaryChat ? s.chatScope : null))
        : null;

    ({Uint8List? bytes, String? payload, String? cacheKey}) resolveAttImage(
      Map<String, dynamic> att,
    ) {
      final rawBytes = att['previewBytes'] ?? att['bytes'];
      if (rawBytes is Uint8List && rawBytes.isNotEmpty) {
        return (bytes: rawBytes, payload: null, cacheKey: null);
      }
      if (rawBytes is List<int> && rawBytes.isNotEmpty) {
        return (bytes: Uint8List.fromList(rawBytes), payload: null, cacheKey: null);
      }
      final b64 = (att['data'] ?? att['base64'])?.toString().trim() ?? '';
      if (b64.isEmpty) return (bytes: null, payload: null, cacheKey: null);
      final comma = b64.indexOf(',');
      final payload = (b64.startsWith('data:') && comma > 0) ? b64.substring(comma + 1) : b64;
      final payloadLen = payload.length;
      final midStart = payloadLen > 48 ? (payloadLen ~/ 2) - 12 : 0;
      final tailStart = payloadLen > 24 ? payloadLen - 24 : 0;
      final cacheKey =
          '$payloadLen:${payload.substring(0, math.min(24, payloadLen))}:${payload.substring(midStart, math.min(midStart + 24, payloadLen))}:${payload.substring(tailStart)}';
      if (temporaryOwner != null &&
          payloadLen > (temporaryAttachmentMaxInputBytes + 2) ~/ 3 * 4) {
        return (bytes: null, payload: null, cacheKey: null);
      }
      final cached = temporaryOwner == null ? _getCachedAttachmentBytes(cacheKey) : null;
      if (cached != null) {
        return (bytes: cached, payload: null, cacheKey: cacheKey);
      }
      if (payloadLen <= _kAsyncDecodeThresholdChars) {
        final decoded = _decodeBase64Payload(payload);
        if (decoded.isEmpty) return (bytes: null, payload: null, cacheKey: null);
        if (temporaryOwner == null) _putCachedAttachmentBytes(cacheKey, decoded);
        return (bytes: decoded, payload: null, cacheKey: cacheKey);
      }
      return (bytes: null, payload: payload, cacheKey: cacheKey);
    }

    final thumbCachePx = (76 * MediaQuery.devicePixelRatioOf(context)).round();

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        if (hasAttachments)
          SelectionContainer.disabled(
            child: Builder(
              builder: (wrapCtx) {
                // Pre-collect sibling raster images so tapping any sent photo opens a
                // swipeable multi-image lightbox gallery!
                final bubbleGallery = <GrassBagImagePreviewItem>[];
                final attGalleryIndex = <int, int>{};
                for (var idx = 0; idx < msg.attachments.length; idx++) {
                  final a = msg.attachments[idx];
                  final n = (a['name'] ?? a['filename'] ?? '附件').toString();
                  final m = (a['mimeType'] ?? a['mediaType'] ?? '').toString();
                  final kind = classifyPreviewFile(n, mimeType: m);
                  final isRaster = kind == PreviewFileKind.rasterImage ||
                      (kind != PreviewFileKind.svg && a['type']?.toString() == 'image');
                  if (!isRaster) continue;
                  final res = resolveAttImage(a);
                  final u = (a['url'] ?? a['previewUrl'] ?? a['src'] ?? a['uri'])
                      ?.toString()
                      .trim();
                  if (res.bytes != null ||
                      (u != null && (u.startsWith('http://') || u.startsWith('https://')))) {
                    attGalleryIndex[idx] = bubbleGallery.length;
                    bubbleGallery.add(
                      GrassBagImagePreviewItem(
                        bytes: res.bytes,
                        url: (u != null && (u.startsWith('http://') || u.startsWith('https://')))
                            ? u
                            : null,
                        title: n,
                        mimeType: m.isNotEmpty ? m : null,
                      ),
                    );
                  }
                }
                return Wrap(
                  spacing: 6,
                  runSpacing: 6,
                  children: [
                    for (var idx = 0; idx < msg.attachments.length; idx++)
                      Builder(
                        builder: (ctx) {
                          final att = msg.attachments[idx];
                          final name = (att['name'] ?? att['filename'] ?? '附件').toString();
                          final mime = (att['mimeType'] ?? att['mediaType'] ?? '').toString();
                          final sizeNum = att['size'] is num
                              ? att['size'] as num
                              : (att['bytes'] is num ? att['bytes'] as num : null);
                          final sizeStr = _formatBytes(sizeNum);
                          final attId = (att['attachmentId'] ?? att['receiptId'] ?? att['id'])
                                  ?.toString()
                                  .trim() ??
                              '';
                          final fileKind = classifyPreviewFile(name, mimeType: mime);
                          // Explicitly exclude `.svg` / `image/svg+xml` from raster Image.memory decoding!
                          final isImg = fileKind == PreviewFileKind.rasterImage ||
                              (fileKind != PreviewFileKind.svg &&
                                  att['type']?.toString() == 'image');
                          final resolved = isImg
                              ? resolveAttImage(att)
                              : (bytes: null, payload: null, cacheKey: null);
                          final imgBytes = resolved.bytes;
                          final imgPayload = resolved.payload;
                          final imgCacheKey = resolved.cacheKey;
                          final imgUrl = isImg
                              ? (att['url'] ?? att['previewUrl'] ?? att['src'] ?? att['uri'])
                                  ?.toString()
                                  .trim()
                              : null;
                          if (imgPayload != null && imgCacheKey != null) {
                            return _AsyncAttachmentThumb(
                              cacheKey: imgCacheKey,
                              payload: imgPayload,
                              title: name,
                              thumbCachePx: thumbCachePx,
                              temporaryOwner: temporaryOwner,
                            );
                          }
                          if (imgBytes != null ||
                              (imgUrl != null &&
                                  (temporaryOwner == null || attId.isEmpty) &&
                                  (imgUrl.startsWith('http://') || imgUrl.startsWith('https://')))) {
                            final galleryIdx = attGalleryIndex[idx];
                            final heroTag = 'chat-att-img-${msg.id}-$idx-${name.hashCode}';
                            return GrassBagSpringTap(
                              pressedScale: 0.95,
                              enablePointerGlow: false,
                              haptic: true,
                              onTap: () => galleryIdx != null && bubbleGallery.isNotEmpty
                                  ? showImagePreviewDialog(
                                      ctx,
                                      items: [
                                        for (var gi = 0; gi < bubbleGallery.length; gi++)
                                          gi == galleryIdx
                                              ? GrassBagImagePreviewItem(
                                                  bytes: bubbleGallery[gi].bytes,
                                                  url: bubbleGallery[gi].url,
                                                  title: bubbleGallery[gi].title,
                                                  mimeType: bubbleGallery[gi].mimeType,
                                                  heroTag: heroTag,
                                                )
                                              : bubbleGallery[gi],
                                      ],
                                      initialIndex: galleryIdx,
                                      temporaryOwner: temporaryOwner,
                                    )
                                  : showImagePreviewDialog(
                                      ctx,
                                      bytes: imgBytes,
                                      url: imgUrl,
                                      title: name,
                                      mimeType: mime.isNotEmpty ? mime : null,
                                      heroTag: heroTag,
                                      temporaryOwner: temporaryOwner,
                                    ),
                              child: Hero(
                                tag: heroTag,
                                child: SizedBox(
                                  width: 76,
                                  height: 76,
                                  child: _wrapAttachmentThumbRim(
                                    context: ctx,
                                    t: t,
                                    borderRadius: 12,
                                    solidBorderWidth: 0.7,
                                    child: ClipRSuperellipse(
                                      borderRadius: BorderRadius.circular(12),
                                      child: imgBytes != null
                                          ? _attachmentThumbnailImage(
                                              bytes: imgBytes,
                                              edge: thumbCachePx,
                                              iconColor: t.primary,
                                              temporaryOwner: temporaryOwner,
                                            )
                                          : temporaryOwner != null
                                              ? Center(child: Icon(CupertinoIcons.photo,
                                                  size: 20, color: t.text3))
                                              : Image.network(
                                              imgUrl!,
                                              headers: ProviderScope.containerOf(context, listen: false)
                                                  .read(appProvider.notifier)
                                                  .buildActiveHostImageHeaders(imgUrl),
                                              fit: BoxFit.cover,
                                              gaplessPlayback: true,
                                              cacheWidth: thumbCachePx,
                                              errorBuilder: (_, __, ___) => Center(
                                                child: Icon(CupertinoIcons.photo_fill, size: 20, color: t.primary),
                                              ),
                                            ),
                                    ),
                                  ),
                                ),
                              ),
                            );
                          }
                          final attSizeNum = att['bytes'] is num
                              ? (att['bytes'] as num).toInt()
                              : ((att['bytesLength'] ?? att['size']) is num
                                  ? ((att['bytesLength'] ?? att['size']) as num).toInt()
                                  : null);
                          final attWidth = (att['width'] as num?)?.toInt();
                          final attHeight = (att['height'] as num?)?.toInt();
                          final attSessionId = att['sessionId']?.toString();
                          if (isImg && attId.isNotEmpty) {
                            return _RemoteAttachmentThumb(
                              attachmentId: attId,
                              title: name,
                              thumbCachePx: thumbCachePx,
                              temporaryOwner: temporaryOwner,
                              sessionId: attSessionId,
                              mediaType: mime.isNotEmpty ? mime : null,
                              sizeBytes: attSizeNum,
                              width: attWidth,
                              height: attHeight,
                            );
                          }
                          final attPath = (att['path'] ?? att['workspacePath'])?.toString().trim() ?? '';
                          final rawLocalFileBytes = att['previewBytes'] ?? att['bytes'];
                          final localFileBytes = rawLocalFileBytes is Uint8List
                              ? rawLocalFileBytes
                              : (rawLocalFileBytes is List<int>
                                  ? Uint8List.fromList(rawLocalFileBytes)
                                  : null);
                          final chip = _wrapTurnNeutralFresnelRim(
                            context: ctx,
                            t: t,
                            borderRadius: 10,
                            child: Container(
                              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4.5),
                              decoration: _buildTurnNeutralGlassDecoration(
                                context: ctx,
                                t: t,
                                borderRadius: 10,
                                solidBorderWidth: 0.5,
                              ),
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Icon(previewFileIcon(name, mimeType: mime), size: 12.5, color: t.primary),
                                  const SizedBox(width: 5),
                                  ConstrainedBox(
                                    constraints: const BoxConstraints(maxWidth: 160),
                                    child: Text(
                                      name,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w500, color: t.text2),
                                    ),
                                  ),
                                  if (sizeStr.isNotEmpty) ...[
                                    const SizedBox(width: 5),
                                    Text(
                                      sizeStr,
                                      style: TextStyle(
                                        fontSize: 10.5,
                                        fontFeatures: const [FontFeature.tabularFigures()],
                                        color: t.text3,
                                      ),
                                    ),
                                  ],
                                ],
                              ),
                            ),
                          );
                          if (attPath.isNotEmpty) {
                            return GrassBagSpringTap(
                              onTap: () => showWorkspaceFilePreviewSheet(
                                ctx, path: attPath, title: name,
                                temporaryOwner: temporaryOwner,
                              ),
                              pressedScale: 0.95,
                              child: chip,
                            );
                          }
                          if (localFileBytes != null || attId.isNotEmpty) {
                            return GrassBagSpringTap(
                              onTap: () => showSessionAttachmentPreviewSheet(
                                ctx,
                                name: name,
                                attachmentId: attId,
                                mimeType: mime,
                                sizeLabel: sizeStr,
                                localBytes: localFileBytes,
                                sessionId: attSessionId,
                                sizeBytes: attSizeNum,
                                width: attWidth,
                                height: attHeight,
                                temporaryOwner: temporaryOwner,
                              ),
                              pressedScale: 0.95,
                              child: chip,
                            );
                          }
                          return chip;
                        },
                      ),
                  ],
                );
              },
            ),
          ),
        if (hasReferences) ...[
          if (hasAttachments) const SizedBox(height: 6),
          SelectionContainer.disabled(
            child: Wrap(
              spacing: 5,
              runSpacing: 5,
              children: [
                for (final refItem in detachedReferences)
                  () {
                    final kind = (refItem['kind'] ?? refItem['type'] ?? 'file').toString();
                    final path = (refItem['path'] ?? refItem['value'] ?? refItem['id'] ?? '').toString().trim();
                    final label = (refItem['label'] ?? refItem['name'] ?? path).toString().trim();
                    if (label.isEmpty) return const SizedBox.shrink();
                    final isSession = kind == 'session';
                    final isFolder = !isSession && (kind == 'folder' || path.endsWith('/'));
                    final anchor = (!isSession && !isFolder && path.isNotEmpty)
                        ? parseFilePathAnchor(path)
                        : null;
                    final String baseLabel;
                    if (isSession) {
                      baseLabel = label;
                    } else if (isFolder) {
                      final noTrail = path.endsWith('/') && path.length > 1
                          ? path.substring(0, path.length - 1)
                          : path;
                      final segs = noTrail.split('/').where((s) => s.isNotEmpty).toList();
                      baseLabel = segs.isNotEmpty ? '${segs.last}/' : label;
                    } else {
                      final clean = anchor?.path ?? label;
                      baseLabel = clean.contains('/')
                          ? (clean.split('/').where((s) => s.isNotEmpty).lastOrNull ?? clean)
                          : clean;
                    }
                    final lineBadge = anchor?.startLine != null
                        ? (anchor!.endLine != null && anchor.endLine! > anchor.startLine!
                            ? ' L${anchor.startLine}-${anchor.endLine}'
                            : ' L${anchor.startLine}')
                        : '';
                    final accent = isSession ? t.dusk : (isFolder ? t.ok : t.primary);
                    final fg = isSession
                        ? t.dusk
                        : (isFolder ? t.ok : (t.isDark ? t.primaryHi : t.primary));
                    final pill = Container(
                      padding: const EdgeInsets.symmetric(horizontal: 7.5, vertical: 3.5),
                      decoration: ShapeDecoration(
                        color: t.isDark
                            ? accent.withValues(alpha: 0.18)
                            : Colors.white.withValues(alpha: 0.78),
                        shape: RoundedSuperellipseBorder(
                          borderRadius: BorderRadius.circular(9),
                          side: BorderSide(
                            color: accent.withValues(alpha: 0.30),
                            width: 0.6,
                          ),
                        ),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(
                            isSession
                                ? CupertinoIcons.chat_bubble_text_fill
                                : (isFolder
                                    ? CupertinoIcons.folder_fill
                                    : previewFileIcon(anchor?.path ?? path)),
                            size: 11.5,
                            color: fg,
                          ),
                          const SizedBox(width: 4),
                          ConstrainedBox(
                            constraints: const BoxConstraints(maxWidth: 180),
                            child: Text(
                              '$baseLabel$lineBadge',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontFamily: isSession ? null : 'monospace',
                                fontSize: 11,
                                fontWeight: FontWeight.w600,
                                color: fg,
                              ),
                            ),
                          ),
                        ],
                      ),
                    );
                    if (!isSession && !isFolder && anchor != null && anchor.path.isNotEmpty) {
                      return GrassBagSpringTap(
                        onTap: () => showWorkspaceFilePreviewSheet(
                          context,
                          path: anchor.path,
                          title: baseLabel,
                          initialLine: anchor.startLine,
                          highlightEndLine: anchor.endLine,
                        ),
                        pressedScale: 0.95,
                        child: pill,
                      );
                    }
                    if (isSession && path.isNotEmpty) {
                      final cleanSid = path.replaceFirst(RegExp(r'^session:'), '');
                      return GrassBagSpringTap(
                        onTap: () {
                          try {
                            ProviderScope.containerOf(context, listen: false)
                                .read(appProvider.notifier)
                                .selectSession(cleanSid);
                          } catch (_) {}
                        },
                        pressedScale: 0.95,
                        child: pill,
                      );
                    }
                    return pill;
                  }(),
              ],
            ),
          ),
        ],
        if (msg.text.isNotEmpty) ...[
          const SizedBox(height: 8),
          buildTextWidget(),
        ],
      ],
    );
  }
}

/// Fetches and caches a historical session image attachment via `downloadSessionAttachment`
/// so past photos in chat history render as crisp tappable 76×76 thumbnails instead of dead chips!
class _RemoteAttachmentThumb extends ConsumerStatefulWidget {
  const _RemoteAttachmentThumb({
    required this.attachmentId,
    required this.title,
    required this.thumbCachePx,
    this.temporaryOwner,
    this.sessionId,
    this.mediaType,
    this.sizeBytes,
    this.width,
    this.height,
  });

  final String attachmentId;
  final String title;
  final int thumbCachePx;
  final ChatSessionScope? temporaryOwner;
  final String? sessionId;
  final String? mediaType;
  final int? sizeBytes;
  final int? width;
  final int? height;

  @override
  ConsumerState<_RemoteAttachmentThumb> createState() => _RemoteAttachmentThumbState();
}

class _RemoteAttachmentThumbState extends ConsumerState<_RemoteAttachmentThumb> {
  Uint8List? _bytes;
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void didUpdateWidget(covariant _RemoteAttachmentThumb oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.attachmentId != widget.attachmentId ||
        oldWidget.sessionId != widget.sessionId ||
        oldWidget.temporaryOwner != widget.temporaryOwner) {
      _bytes = null;
      _loading = true;
      _load();
    }
  }

  Future<void> _load() async {
    final targetId = widget.attachmentId;
    // Use only the controller's scoped cache. A second host-only LRU
    // would bypass its session and lease checks.
    final scope = ref.read(appProvider).chatScope;
    if (widget.temporaryOwner != null && scope != widget.temporaryOwner) return;
    final session = widget.sessionId;
    final epoch = _attachmentLoadEpoch;
    final data = await ref.read(appProvider.notifier).downloadSessionAttachment(
          targetId,
          sessionId: widget.sessionId,
          mediaType: widget.mediaType,
          sizeBytes: widget.sizeBytes,
          width: widget.width,
          height: widget.height,
        );
    if (!mounted ||
        epoch != _attachmentLoadEpoch ||
        widget.attachmentId != targetId ||
        widget.sessionId != session ||
        ref.read(appProvider).chatScope != scope) {
      return;
    }
    setState(() {
      _bytes = data;
      _loading = false;
    });
  }

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final bytes = _bytes;
    final owner = widget.temporaryOwner;
    return GestureDetector(
      onTap: bytes != null
          ? () => showImagePreviewDialog(
                context, bytes: bytes, title: widget.title, temporaryOwner: owner,
              )
          : (!_loading
              ? () {
                  HapticFeedback.selectionClick();
                  setState(() => _loading = true);
                  unawaited(_load());
                }
              : null),
      child: SizedBox(
        width: 76,
        height: 76,
        child: _wrapAttachmentThumbRim(
          context: context,
          t: t,
          borderRadius: 12,
          solidBorderWidth: 0.7,
          child: ClipRSuperellipse(
            borderRadius: BorderRadius.circular(12),
            child: ColoredBox(
              color: t.fill2,
              child: bytes != null
                  ? _attachmentThumbnailImage(
                      bytes: bytes,
                      edge: widget.thumbCachePx,
                      iconColor: t.primary,
                      temporaryOwner: owner,
                    )
                  : Center(
                      child: _loading
                          ? GrassBagActivityIndicator(radius: 7, color: t.text3)
                          : Column(
                              mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(CupertinoIcons.refresh, size: 16, color: t.text3),
                          const SizedBox(height: 3),
                          Text(
                            '点击重试',
                            style: TextStyle(fontSize: 9.5, color: t.text3),
                          ),
                        ],
                      ),
                    ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Tiny `RepaintBoundary`-isolated live tabular elapsed timer (`0.4s`, `12s`) with
/// smooth 100ms tenth progression (no skipped odd tenths!), ValueNotifier zero-rebuild ticks,
/// and automatic off-route/test pause.
class _LiveElapsedClock extends StatefulWidget {
  const _LiveElapsedClock({
    this.startedAtMs,
    this.style,
    this.minTenths = 3,
    this.paused = false,
  });

  final int? startedAtMs;
  final TextStyle? style;
  final int minTenths;
  final bool paused;

  @override
  State<_LiveElapsedClock> createState() => _LiveElapsedClockState();
}

class _LiveElapsedClockState extends State<_LiveElapsedClock> {
  Timer? _timer;
  bool _slowTimerMode = false;
  late final ValueNotifier<int> _tenthsNotifier;
  late int _originMs;

  void _initOrigin() {
    final now = DateTime.now().millisecondsSinceEpoch;
    final started = widget.startedAtMs;
    if (started != null && started > 0 && now - started >= 0 && now - started < 3600 * 1000) {
      _originMs = started;
      _tenthsNotifier.value = (now - started) ~/ 100;
    } else {
      _originMs = now;
      _tenthsNotifier.value = 0;
    }
  }

  void _syncTimer({bool forceRestart = false}) {
    final active = WidgetsBinding.instance is WidgetsFlutterBinding &&
        !widget.paused &&
        TickerMode.valuesOf(context).enabled &&
        (ModalRoute.of(context)?.isCurrent ?? true);
    if (active) {
      final elapsedTenths = (DateTime.now().millisecondsSinceEpoch - _originMs) ~/ 100;
      final wantSlow = elapsedTenths >= 100;
      if (_timer != null && !forceRestart && _slowTimerMode == wantSlow) return;
      _timer?.cancel();
      _slowTimerMode = wantSlow;
      // Downgrade timer wakeups from 10Hz to 1Hz once elapsed >= 10s (integer seconds only).
      _timer = Timer.periodic(
        wantSlow ? const Duration(seconds: 1) : const Duration(milliseconds: 100),
        (_) {
          if (!mounted || widget.paused) return;
          final tenths = (DateTime.now().millisecondsSinceEpoch - _originMs) ~/ 100;
          if (!_slowTimerMode && tenths >= 100) {
            _syncTimer(forceRestart: true);
          }
          final prev = _tenthsNotifier.value;
          if (tenths >= 100 ? (tenths ~/ 10 != prev ~/ 10) : (tenths != prev)) {
            _tenthsNotifier.value = tenths;
          }
        },
      );
    } else {
      _timer?.cancel();
      _timer = null;
      _slowTimerMode = false;
    }
  }

  @override
  void initState() {
    super.initState();
    _tenthsNotifier = ValueNotifier<int>(0);
    _initOrigin();
  }

  @override
  void didUpdateWidget(covariant _LiveElapsedClock oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.startedAtMs != widget.startedAtMs && widget.startedAtMs != null) {
      _initOrigin();
    }
    if (oldWidget.paused != widget.paused) {
      _syncTimer();
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _syncTimer();
  }

  @override
  void dispose() {
    _timer?.cancel();
    _tenthsNotifier.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final resolvedStyle = widget.style ??
        TextStyle(
          fontSize: 11.5,
          fontWeight: FontWeight.w500,
          fontFeatures: const [FontFeature.tabularFigures()],
          color: t.text3,
        );
    return RepaintBoundary(
      child: ValueListenableBuilder<int>(
        valueListenable: _tenthsNotifier,
        builder: (_, tenths, __) {
          final visible = tenths >= widget.minTenths;
          final label = tenths >= 100
              ? '${tenths ~/ 10}s'
              : '${(tenths * 0.1).toStringAsFixed(1)}s';
          return ConstrainedBox(
            constraints: const BoxConstraints(minWidth: 32),
            child: Align(
              alignment: Alignment.centerRight,
              widthFactor: 1.0,
              child: AnimatedOpacity(
                opacity: visible ? 1.0 : 0.0,
                duration: GrassBagMotion.duration(context, const Duration(milliseconds: 160)),
                child: visible ? Text(label, style: resolvedStyle) : const SizedBox.shrink(),
              ),
            ),
          );
        },
      ),
    );
  }
}

/// Tiny isolated consumer for live phase + concrete tool target + rounded t/s so speed ticks
/// NEVER rebuild the entire TurnView!
class _LiveProcessSummaryText extends ConsumerWidget {
  const _LiveProcessSummaryText({
    required this.runningTool,
    required this.runningToolCount,
    required this.hasAssistantText,
    required this.hasReasoning,
  });

  final ToolStep? runningTool;
  final int runningToolCount;
  final bool hasAssistantText;
  final bool hasReasoning;

  static String _shortTargetFor(ToolStep tool) {
    final raw = _humanizeToolDisplayTitle(tool).trim();
    final humanName = _humanizeToolName(tool.name).trim();
    if (raw.isEmpty || raw == humanName || raw.toLowerCase() == tool.name.toLowerCase()) {
      return '';
    }
    final n = tool.name.toLowerCase();
    final isFileOrDir = n == 'read' ||
        n == 'read_file' ||
        n.contains('read_file') ||
        n == 'write' ||
        n == 'write_file' ||
        n == 'create_file' ||
        n == 'edit' ||
        n == 'edit_file' ||
        n == 'patch' ||
        n == 'apply_patch' ||
        n == 'ls' ||
        n == 'list_dir' ||
        n == 'list_directory' ||
        n == 'listdir';
    if (isFileOrDir && raw.contains('/')) {
      final segs = raw.split('/').where((s) => s.isNotEmpty).toList();
      if (segs.isNotEmpty) {
        final tail = segs.last;
        return tail.length > 26 ? '${tail.substring(0, 25)}…' : tail;
      }
    }
    if (raw.startsWith('http://') || raw.startsWith('https://')) {
      final uri = Uri.tryParse(raw);
      if (uri != null && uri.host.isNotEmpty) {
        final compact = uri.path.length > 1 ? '${uri.host}${uri.path}' : uri.host;
        return compact.length > 26 ? '${compact.substring(0, 25)}…' : compact;
      }
    }
    return raw.length > 26 ? '${raw.substring(0, 25)}…' : raw;
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final live = ref.watch(
      appProvider.select(
        (s) => (
          phase: s.sessionTelemetry.livePhase,
          tpsRounded: s.sessionTelemetry.liveTps != null && s.sessionTelemetry.liveTps! > 1.0
              ? s.sessionTelemetry.liveTps!.round()
              : null,
        ),
      ),
    );
    final t = GrassBagTokens.of(context);
    final p = (live.phase ?? '').toLowerCase();
    final isToolPhase = runningTool != null || p.contains('tool');
    // Keep live t/s telemetry strictly OUTSIDE GrassBagShimmerText so numeric updates every
    // 250ms NEVER reset or jitter the shimmer sweep across the phase label!
    final speedLabel = (!isToolPhase && live.tpsRounded != null) ? '${live.tpsRounded} t/s' : null;
    final String summaryText;
    if (runningTool != null) {
      final verb = _humanizeToolName(runningTool!.name);
      final target = _shortTargetFor(runningTool!);
      if (runningToolCount > 1) {
        summaryText = target.isNotEmpty
            ? '正在并行执行 $runningToolCount 项操作 · $target'
            : '正在并行执行 $runningToolCount 项操作…';
      } else {
        summaryText = target.isNotEmpty ? '正在$verb $target' : '正在$verb…';
      }
    } else if (p.contains('stream') || p.contains('text') || p.contains('answer') || hasAssistantText) {
      summaryText = '正在生成回复';
    } else if (p.contains('reason') || p.contains('think') || hasReasoning) {
      summaryText = '正在深度思考…';
    } else {
      summaryText = '正在思考与执行步骤…';
    }
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Flexible(
          child: GrassBagShimmerText(
            summaryText,
            style: TextStyle(
              fontSize: 13.0,
              height: 1.28,
              fontWeight: FontWeight.w600,
              color: t.text2,
            ),
          ),
        ),
        if (speedLabel != null) ...[
          const SizedBox(width: 6),
          Text(
            speedLabel,
            style: TextStyle(
              fontSize: 11.5,
              fontWeight: FontWeight.w500,
              fontFeatures: const [FontFeature.tabularFigures()],
              color: t.text3,
            ),
          ),
        ],
      ],
    );
  }
}

sealed class _TurnTimelineSegment {
  const _TurnTimelineSegment();
}

class _TurnProcessSegment extends _TurnTimelineSegment {
  const _TurnProcessSegment({
    required this.segmentKey,
    required this.isFirstProcessSegment,
    required this.steps,
  });

  final String segmentKey;
  final bool isFirstProcessSegment;
  final List<NormalizedStep> steps;
}

class _TurnProseSegment extends _TurnTimelineSegment {
  const _TurnProseSegment({required this.step});
  final ReasoningStep step;
}

class _TurnActionCardSegment extends _TurnTimelineSegment {
  const _TurnActionCardSegment({required this.step});
  final ActionCardStep step;
}

String _computeSegmentBitmask(
  List<_TurnProcessSegment> segs,
  bool Function(_TurnProcessSegment) test,
) {
  if (segs.isEmpty) return '';
  final buf = StringBuffer();
  for (final s in segs) {
    buf.write(test(s) ? '1' : '0');
  }
  return buf.toString();
}

bool _segmentMaskBit(String mask, int idx) =>
    idx >= 0 && idx < mask.length && mask.codeUnitAt(idx) == 0x31;

/// Clips long inline previews by line/char budget so expanded tool/thinking cards stay
/// directly inside the root `CustomScrollView` with zero nested vertical scroll traps.
({String text, bool clipped, int totalLines}) _clipInlinePreview(
  String raw, {
  required int maxLines,
  required int maxChars,
}) {
  if (raw.isEmpty) return (text: '', clipped: false, totalLines: 0);
  var lineCount = 1;
  var cutOffset = raw.length;
  var foundCut = false;
  for (var i = 0; i < raw.length; i++) {
    if (raw.codeUnitAt(i) == 0x0A) {
      if (lineCount == maxLines && !foundCut) {
        cutOffset = i;
        foundCut = true;
      }
      lineCount++;
    }
    if (!foundCut && i >= maxChars) {
      final prevNl = raw.lastIndexOf('\n', i);
      cutOffset = prevNl > (maxChars ~/ 2) ? prevNl : i;
      foundCut = true;
    }
  }
  if (!foundCut) {
    return (text: raw, clipped: false, totalLines: lineCount);
  }
  return (
    text: raw.substring(0, cutOffset).trimRight(),
    clipped: true,
    totalLines: lineCount,
  );
}

/// Borderless TurnProcess summary + `1px` vertical StreamThread rail (`x = 12px`).
class _TurnProcessBlock extends StatefulWidget {
  const _TurnProcessBlock({
    super.key,
    required this.segmentKey,
    required this.turn,
    required this.visibleSteps,
    required this.tier,
    required this.open,
    this.hasExpandedChild = false,
    this.isLiveSegment = true,
    this.isLastProcessSegment = true,
    this.autoFoldOnSettle = true,
    this.waitingInteractionLabel,
    required this.onToggleOpen,
    this.onAutoFoldAfterStream,
    required this.onToggleStep,
    required this.onOpenTerminal,
    required this.onLoadToolDetail,
    required this.onSduiAction,
  });

  final String segmentKey;
  final NormalizedTurn turn;
  final List<NormalizedStep> visibleSteps;
  final GrassBagGlassTier tier;
  final bool open;
  final bool hasExpandedChild;
  final bool isLiveSegment;
  final bool isLastProcessSegment;
  final bool autoFoldOnSettle;
  final String? waitingInteractionLabel;
  final VoidCallback onToggleOpen;
  final VoidCallback? onAutoFoldAfterStream;
  final ValueChanged<String> onToggleStep;
  final VoidCallback onOpenTerminal;
  final Future<Map<String, dynamic>> Function(String callId, {bool forceRefresh}) onLoadToolDetail;
  final FutureOr<String?> Function(String viewId, String actionId, Map<String, dynamic>? payload)
      onSduiAction;

  @override
  State<_TurnProcessBlock> createState() => _TurnProcessBlockState();
}

class _TurnProcessBlockState extends State<_TurnProcessBlock> {
  final GlobalKey _blockKey = GlobalKey();
  final GlobalKey _headerKey = GlobalKey();
  bool _copiedReasoning = false;
  final Set<String> _collapsedReasonIds = <String>{};
  final Set<String> _expandedStreamingReasonIds = <String>{};
  bool _settledAutoCollapsePending = false;
  int _settleGen = 0;
  ({String text, bool isError})? _cachedLivePreview;

  NormalizedTurn get turn => widget.turn;
  List<NormalizedStep> get visibleSteps => widget.visibleSteps;
  GrassBagGlassTier get tier => widget.tier;
  bool get open => widget.open;
  bool get isLiveSegment => widget.isLiveSegment;
  bool get isLastProcessSegment => widget.isLastProcessSegment;
  VoidCallback get onToggleOpen => widget.onToggleOpen;
  ValueChanged<String> get onToggleStep => widget.onToggleStep;
  VoidCallback get onOpenTerminal => widget.onOpenTerminal;
  Future<Map<String, dynamic>> Function(String callId, {bool forceRefresh}) get onLoadToolDetail =>
      widget.onLoadToolDetail;
  FutureOr<String?> Function(String viewId, String actionId, Map<String, dynamic>? payload)
      get onSduiAction => widget.onSduiAction;

  @override
  void didUpdateWidget(covariant _TurnProcessBlock oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.segmentKey != widget.segmentKey) {
      _copiedReasoning = false;
      _collapsedReasonIds.clear();
      _expandedStreamingReasonIds.clear();
      _settledAutoCollapsePending = false;
      _cachedLivePreview = null;
      _settleGen++;
      return;
    }
    if (oldWidget.open && !widget.open) {
      _collapsedReasonIds.clear();
      _settledAutoCollapsePending = false;
    }
    if (oldWidget.isLiveSegment && !widget.isLiveSegment) {
      _expandedStreamingReasonIds.clear();
      _collapsedReasonIds.clear();
      if (widget.autoFoldOnSettle && widget.open) {
        _settledAutoCollapsePending = true;
        final gen = ++_settleGen;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!mounted || gen != _settleGen) return;
          // Invoke provider fold BEFORE clearing `_settledAutoCollapsePending` so
          // there is zero 1-frame reopen flash while `widget.open` flips to false.
          if (widget.open) {
            widget.onAutoFoldAfterStream?.call();
          } else if (_settledAutoCollapsePending) {
            setState(() => _settledAutoCollapsePending = false);
          }
        });
      }
    }
  }

  void _handleHeaderTap() {
    _settleGen++;
    final segStreaming = turn.isStreaming && isLiveSegment;
    if (_settledAutoCollapsePending) {
      setState(() => _settledAutoCollapsePending = false);
      if (!widget.open) {
        onToggleOpen();
      }
      _dispatchThinkingViewportAction(
        context,
        action: segStreaming
            ? ThinkingViewportAction.followLiveTail
            : ThinkingViewportAction.ensureExpandedVisible,
        anchorKey: _blockKey,
        isStreamingTurn: segStreaming,
      );
      return;
    }
    final willOpen = !widget.open;
    if (willOpen) {
      onToggleOpen();
      _dispatchThinkingViewportAction(
        context,
        action: segStreaming
            ? ThinkingViewportAction.followLiveTail
            : ThinkingViewportAction.ensureExpandedVisible,
        anchorKey: _blockKey,
        isStreamingTurn: segStreaming,
      );
    } else {
      _collapseWithViewportAnchor(
        context: context,
        headerKey: _headerKey,
        isStreamingTurn: segStreaming,
        onCollapse: onToggleOpen,
      );
    }
  }

  void _toggleReasoningSegment(String stepId, {required bool segStreaming}) {
    setState(() {
      if (segStreaming) {
        if (!_expandedStreamingReasonIds.add(stepId)) {
          _expandedStreamingReasonIds.remove(stepId);
        }
      } else {
        if (!_collapsedReasonIds.add(stepId)) {
          _collapsedReasonIds.remove(stepId);
        }
      }
    });
  }

  void _copyReasoningText(String text) {
    Clipboard.setData(ClipboardData(text: text));
    if (!_copiedReasoning) {
      setState(() => _copiedReasoning = true);
      Future<void>.delayed(const Duration(milliseconds: 1400), () {
        if (mounted) setState(() => _copiedReasoning = false);
      });
    }
  }

  void _openFullscreenThinkingSheet(BuildContext context, String text) {
    final charCount = text.trim().length;
    showGrassBagSheet<void>(
      context,
      title: '思考过程',
      subtitle: '约 $charCount 字 · 可长按选取或一键复制',
      icon: CupertinoIcons.sparkles,
      expandable: true,
      initialExpanded: true,
      scrollableBody: false,
      bodyBuilder: (ctx) {
        final st = GrassBagTokens.of(ctx);
        final sheetTier = ProviderScope.containerOf(ctx, listen: false).read(appProvider).glassTier;
        var copiedAll = false;
        return StatefulBuilder(
          builder: (ctx, setSheetState) => Column(
            mainAxisSize: MainAxisSize.max,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Expanded(
                child: GrassBagFresnelGlassSurface(
                  borderRadius: 18,
                  innerWell: true,
                  tintColor: st.isDark
                      ? const Color(0xFF101926).withValues(alpha: 0.42)
                      : Colors.white.withValues(alpha: 0.62),
                  padding: const EdgeInsets.fromLTRB(16, 14, 16, 14),
                  child: _AutoScrollSelectableTextSheetBody(
                    child: _ThinkingRichProse(
                      text: text,
                      fontSize: 13.5,
                      lineHeight: 1.68,
                      bodyColor: st.text2,
                      headingColor: st.text,
                      mutedColor: st.text3,
                      codeBg: st.isDark
                          ? Colors.white.withValues(alpha: 0.08)
                          : st.primary.withValues(alpha: 0.08),
                      codeFg: st.isDark ? st.primaryHi : st.primary,
                      accentColor: st.primary,
                    ),
                  ),
                ),
              ),
              const SizedBox(height: 12),
              GrassBagSecondaryGlassButton(
                label: copiedAll ? '已复制全部思考内容' : '复制全部思考内容',
                icon: copiedAll ? CupertinoIcons.checkmark : CupertinoIcons.doc_on_doc,
                height: 40,
                tier: sheetTier,
                insideGlass: true,
                accentForeground: copiedAll,
                onTap: () {
                  Clipboard.setData(ClipboardData(text: text));
                  setSheetState(() => copiedAll = true);
                  ProviderScope.containerOf(ctx, listen: false)
                      .read(appProvider.notifier)
                      .showToast('已复制全部思考内容', tone: ToastTone.ok);
                },
              ),
            ],
          ),
        );
      },
    );
  }

  static String _shortVerbForTool(String name) {
    final n = name.toLowerCase().trim();
    if (n.startsWith('phone_')) return '操控';
    if (n.contains('todo')) return '待办';
    if (n == 'read' || n == 'read_file' || n.contains('read_file')) return '读取';
    if (n == 'write' || n == 'write_file' || n == 'create_file' || n == 'create') return '写入';
    if (n == 'edit' || n == 'edit_file' || n == 'patch' || n == 'apply_patch' || n.contains('edit')) {
      return '编辑';
    }
    if (n == 'delete' || n == 'delete_file' || n == 'remove_file' || n == 'rm') return '删除';
    if (n == 'ls' || n == 'list_dir' || n == 'list_directory' || n == 'listdir') return '目录';
    if (_isCodeExecToolName(n)) return '执行';
    if (n.contains('web') || n.contains('fetch') || n.contains('http')) return '联网';
    if (n == 'task' || n.contains('subagent') || n.contains('delegate')) return '委派';
    return '检索';
  }

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final ink = ThinkingInkPalette.resolve(context, t);
    final segStreaming = turn.isStreaming && isLiveSegment;
    var toolCount = 0;
    var reasonCount = 0;
    var errTools = 0;
    var cancelledTools = 0;
    var runningToolCount = 0;
    var sumReasonMs = 0;
    var hasReasonMs = false;
    ToolStep? runningTool;
    final reasoningTexts = <String>[];
    for (final s in visibleSteps) {
      if (s is ToolStep) {
        toolCount++;
        if (s.status == 'running') {
          runningTool = s;
          runningToolCount++;
        }
        if (s.status == 'error') errTools++;
        if (s.status == 'cancelled') cancelledTools++;
      } else if (s is ReasoningStep) {
        reasonCount++;
        final trimmed = s.text.trim();
        if (trimmed.isNotEmpty) reasoningTexts.add(trimmed);
        if (s.durationMs != null && s.durationMs! > 0) {
          sumReasonMs += s.durationMs!;
          hasReasonMs = true;
        }
      }
    }
    final combinedReasoning = reasoningTexts.join('\n\n');
    final isCancelledTurn = !segStreaming &&
        (turn.status == 'cancelled' || turn.status == 'interrupted') &&
        !turn.hasError;
    final int? reasonDurMs = hasReasonMs ? sumReasonMs : null;
    final int? totalDurMs = isLastProcessSegment ? turn.usage?.durationMs : null;
    final reasonSec = (reasonDurMs != null && reasonDurMs >= 100)
        ? '${(reasonDurMs / 1000).toStringAsFixed(1)}s'
        : null;
    final totalSec = (totalDurMs != null && totalDurMs >= 100)
        ? '${(totalDurMs / 1000).toStringAsFixed(1)}s'
        : null;
    final hasSegmentError = errTools > 0 || (isLastProcessSegment && turn.hasError);
    final settledSummaryText = () {
      final bits = <String>[];
      if (isCancelledTurn) {
        bits.add('已停止');
      }
      if (reasonCount > 0 && !isCancelledTurn) {
        bits.add(reasonSec != null ? '已思考 $reasonSec' : '已思考');
        if (reasonSec == null && totalSec != null && toolCount > 0) {
          bits.add('耗时 $totalSec');
        }
      } else if (totalSec != null || reasonSec != null) {
        bits.add('耗时 ${totalSec ?? reasonSec}');
      } else if (reasonCount > 0 && toolCount == 0) {
        bits.add('思考已中断');
      }
      if (toolCount > 0) {
        bits.add('$toolCount 步');
      }
      if (cancelledTools > 0 && errTools == 0 && !isCancelledTurn) bits.add('已中断');
      if (bits.isEmpty) {
        return hasSegmentError ? '执行遇到错误' : '执行过程 (${visibleSteps.length})';
      }
      return bits.join(' · ');
    }();

    final lastVisibleStep = visibleSteps.isNotEmpty ? visibleSteps.last : null;
    final procSearchQ = (GrassBagChatSearchScope.maybeOf(context)?.query ?? '').trim().toLowerCase();
    final hasProcessSearchHit = procSearchQ.isNotEmpty &&
        visibleSteps.any((st) {
          if (st is ReasoningStep) {
            return st.text.toLowerCase().contains(procSearchQ);
          }
          if (st is ToolStep) {
            return st.name.toLowerCase().contains(procSearchQ) ||
                st.title.toLowerCase().contains(procSearchQ) ||
                st.summary.toLowerCase().contains(procSearchQ);
          }
          return false;
        });
    final effectiveOpen = (open && !_settledAutoCollapsePending) || hasProcessSearchHit;
    final nonEmptyReasonCount = reasoningTexts.length;
    final showFullscreenBtn = effectiveOpen &&
        !segStreaming &&
        (combinedReasoning.length > 220 || '\n'.allMatches(combinedReasoning).length >= 7);
    final showBottomBar = effectiveOpen &&
        !hasProcessSearchHit &&
        (!segStreaming || visibleSteps.length >= 3 || widget.hasExpandedChild);
    final liveCollapsedPreview = (!effectiveOpen && segStreaming)
        ? buildLiveStreamingPreview(
            visibleSteps,
            displayTitleFor: _humanizeToolDisplayTitle,
            verbFor: _shortVerbForTool,
          )
        : null;
    if (liveCollapsedPreview != null) {
      _cachedLivePreview = liveCollapsedPreview;
    }

    return Column(
      key: _blockKey,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SelectionContainer.disabled(
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              Expanded(
                child: GrassBagSpringTap(
                  key: _headerKey,
                  onTap: _handleHeaderTap,
                  pressedScale: 0.99,
                  enablePointerGlow: false,
                  haptic: true,
                  minHitHeight: 42,
                  child: Padding(
                    padding: const EdgeInsets.symmetric(vertical: 7.0),
                    child: Row(
                      children: [
                        SizedBox(
                          width: 14,
                          height: 18,
                          child: Center(
                            child: segStreaming
                                ? _BreathingStatusDot(
                                    size: 14,
                                    color: widget.waitingInteractionLabel != null
                                        ? t.warn
                                        : ink.accent,
                                  )
                                : Icon(
                                    hasSegmentError
                                        ? CupertinoIcons.exclamationmark_circle_fill
                                        : (isCancelledTurn
                                            ? CupertinoIcons.stop_circle
                                            : CupertinoIcons.sparkles),
                                    size: 13.5,
                                    color: hasSegmentError
                                        ? t.err
                                        : (isCancelledTurn
                                            ? ink.iconQuiet
                                            : (effectiveOpen ? ink.accent : ink.iconQuiet)),
                                  ),
                          ),
                        ),
                        const SizedBox(width: 8.5),
                        Flexible(
                          child: segStreaming
                              ? (widget.waitingInteractionLabel != null
                                  ? Text(
                                      widget.waitingInteractionLabel!,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        fontSize: 13.0,
                                        height: 1.28,
                                        fontWeight: FontWeight.w600,
                                        color: t.warn,
                                      ),
                                    )
                                  : _LiveProcessSummaryText(
                                      runningTool: runningTool,
                                      runningToolCount: runningToolCount,
                                      hasAssistantText: turn.assistantText.isNotEmpty,
                                      hasReasoning: reasonCount > 0,
                                    ))
                              : Text(
                                  settledSummaryText,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: 13.0,
                                    height: 1.28,
                                    fontWeight:
                                        effectiveOpen ? FontWeight.w600 : FontWeight.w500,
                                    fontFeatures: const [FontFeature.tabularFigures()],
                                    color:
                                        effectiveOpen ? ink.primaryAction : ink.thoughtProse,
                                  ),
                                ),
                        ),
                        const SizedBox(width: 5.5),
                        AnimatedRotation(
                          turns: effectiveOpen ? 0.25 : 0.0,
                          duration: GrassBagMotion.duration(
                            context,
                            GrassBagMotion.disclosureDuration,
                          ),
                          curve: Curves.easeOutCubic,
                          child: Icon(
                            CupertinoIcons.chevron_right,
                            size: 11.4,
                            color: effectiveOpen ? ink.thoughtProse : ink.chevronQuiet,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
              if (segStreaming) ...[
                const SizedBox(width: 8),
                _LiveElapsedClock(
                  startedAtMs: turn.userMessage?.createdAt,
                  paused: widget.waitingInteractionLabel != null,
                  style: TextStyle(
                    fontFamily: 'monospace',
                    fontSize: 11.2,
                    fontWeight: FontWeight.w500,
                    fontFeatures: const [FontFeature.tabularFigures()],
                    color: ink.metaQuiet,
                  ),
                ),
              ] else ...[
                if (errTools > 0) ...[
                  const SizedBox(width: 8),
                  Text(
                    '$errTools 项异常',
                    style: TextStyle(
                      fontSize: 11.2,
                      fontWeight: FontWeight.w600,
                      fontFeatures: const [FontFeature.tabularFigures()],
                      color: t.err,
                    ),
                  ),
                ],
                if (effectiveOpen && combinedReasoning.isNotEmpty) ...[
                  const SizedBox(width: 4),
                  Semantics(
                    button: true,
                    label: _copiedReasoning ? '已复制思考' : '复制思考',
                    child: GrassBagSpringTap(
                      key: ValueKey('process-copy-${widget.segmentKey}'),
                      onTap: () => _copyReasoningText(combinedReasoning),
                      pressedScale: 0.92,
                      enablePointerGlow: false,
                      haptic: true,
                      minHitWidth: 38,
                      minHitHeight: 40,
                      child: Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 6),
                        child: GrassBagCopyMorphIcon(
                          copied: _copiedReasoning,
                          color: ink.iconQuiet,
                          copiedColor: t.ok,
                          size: 12.6,
                        ),
                      ),
                    ),
                  ),
                ],
                if (showFullscreenBtn) ...[
                  const SizedBox(width: 4),
                  Semantics(
                    button: true,
                    label: '全屏查看思考',
                    child: GrassBagSpringTap(
                      key: ValueKey('process-fullscreen-${widget.segmentKey}'),
                      onTap: () => _openFullscreenThinkingSheet(context, combinedReasoning),
                      pressedScale: 0.92,
                      enablePointerGlow: false,
                      haptic: true,
                      minHitWidth: 38,
                      minHitHeight: 40,
                      child: Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 6),
                        child: Icon(
                          CupertinoIcons.arrow_up_left_arrow_down_right,
                          size: 12.0,
                          color: ink.iconQuiet,
                        ),
                      ),
                    ),
                  ),
                ],
              ],
            ],
          ),
        ),
        _SmoothDisclosure(
          expanded: liveCollapsedPreview != null,
          builder: () {
            final preview = liveCollapsedPreview ?? _cachedLivePreview;
            if (preview == null) return const SizedBox.shrink();
            return SelectionContainer.disabled(
              child: GrassBagSpringTap(
                onTap: _handleHeaderTap,
                pressedScale: 0.992,
                enablePointerGlow: false,
                haptic: true,
                minHitHeight: 40,
                child: Padding(
                  key: ValueKey('process-live-preview-${widget.segmentKey}'),
                  padding: const EdgeInsets.only(top: 1, bottom: 4),
                  child: CustomPaint(
                    painter: ThinkingTimelineRailPainter(
                      color: ink.railColor,
                      axisX: 7.0,
                      strokeWidth: ink.highContrast ? 1.3 : 1.0,
                      fadeEnds: !ink.highContrast,
                      fadeBottomOnly: true,
                    ),
                    child: Padding(
                      padding: const EdgeInsets.only(left: 22.5, right: 6, top: 1.5, bottom: 3),
                      child: () {
                        final previewTextWidget = Text(
                          preview.text,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 12.2,
                            height: 1.50,
                            color: preview.isError
                                ? t.err.withValues(alpha: 0.84)
                                : ink.previewProse,
                          ),
                        );
                        if (ink.highContrast ||
                            GrassBagGlassConfig.thermalReliefLevel >= 2 ||
                            preview.text.length < 28) {
                          return previewTextWidget;
                        }
                        return ShaderMask(
                          blendMode: BlendMode.dstIn,
                          shaderCallback: (bounds) => const LinearGradient(
                            begin: Alignment.topCenter,
                            end: Alignment.bottomCenter,
                            stops: [0.0, 0.58, 1.0],
                            colors: [
                              Color(0xFFFFFFFF),
                              Color(0xEBFFFFFF),
                              Color(0x8EFFFFFF),
                            ],
                          ).createShader(bounds),
                          child: previewTextWidget,
                        );
                      }(),
                    ),
                  ),
                ),
              ),
            );
          },
        ),
        _SmoothDisclosure(
          expanded: effectiveOpen,
          animateOnMount: segStreaming,
          builder: () => CustomPaint(
            painter: ThinkingTimelineRailPainter(
              color: ink.railColor,
              axisX: 7.0,
              strokeWidth: ink.highContrast ? 1.3 : 1.0,
              fadeEnds: !ink.highContrast,
            ),
            child: Padding(
              padding: const EdgeInsets.only(left: 22.5, top: 4, bottom: 5),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  ..._buildGroupedProcessStepWidgets(
                    context: context,
                    t: t,
                    ink: ink,
                    visibleSteps: visibleSteps,
                    lastVisibleStep: lastVisibleStep,
                    runningTool: runningTool,
                    segStreaming: segStreaming,
                    nonEmptyReasonCount: nonEmptyReasonCount,
                    tier: tier,
                  ),
                  if (segStreaming &&
                      runningTool == null &&
                      turn.assistantText.isEmpty &&
                      !(lastVisibleStep is ReasoningStep &&
                          !lastVisibleStep.isIntermediateProse))
                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: 5),
                      child: Row(
                        children: [
                          SizedBox(
                            width: 14,
                            height: 16,
                            child: Center(
                              child: Icon(
                                CupertinoIcons.sparkles,
                                size: 11.8,
                                color: ink.accent.withValues(alpha: 0.82),
                              ),
                            ),
                          ),
                          const SizedBox(width: 7),
                          Expanded(
                            child: Text(
                              '正在分析结果并规划下一步…',
                              style: TextStyle(
                                fontSize: 12.2,
                                fontWeight: FontWeight.w500,
                                color: ink.thoughtProse,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  if (showBottomBar)
                    SelectionContainer.disabled(
                      child: Padding(
                        key: ValueKey('process-bottom-bar-${widget.segmentKey}'),
                        padding: const EdgeInsets.only(top: 7, bottom: 2),
                        child: DecoratedBox(
                          decoration: BoxDecoration(
                            border: Border(
                              top: BorderSide(
                                color: ink.railColor.withValues(alpha: ink.railColor.a * 0.68),
                                width: 0.5,
                              ),
                            ),
                          ),
                          child: Padding(
                            padding: const EdgeInsets.only(top: 3),
                            child: Row(
                              children: [
                                if (!segStreaming && combinedReasoning.isNotEmpty) ...[
                                  ThinkingFramelessAction(
                                    tapKey: ValueKey('process-bottom-copy-${widget.segmentKey}'),
                                    semanticsLabel: _copiedReasoning ? '已复制思考' : '复制思考',
                                    iconWidget: GrassBagCopyMorphIcon(
                                      copied: _copiedReasoning,
                                      color: ink.iconQuiet,
                                      copiedColor: t.ok,
                                      size: 11.8,
                                    ),
                                    label: _copiedReasoning ? '已复制' : '复制',
                                    color: _copiedReasoning ? t.ok : ink.metaQuiet,
                                    fontSize: 11.6,
                                    fontWeight: FontWeight.w500,
                                    minHitHeight: 40.0,
                                    padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 7),
                                    onTap: () => _copyReasoningText(combinedReasoning),
                                  ),
                                ],
                                if (showFullscreenBtn) ...[
                                  const SizedBox(width: 8),
                                  ThinkingFramelessAction(
                                    tapKey: ValueKey('process-bottom-fullscreen-${widget.segmentKey}'),
                                    semanticsLabel: '全屏查看思考',
                                    icon: CupertinoIcons.arrow_up_left_arrow_down_right,
                                    label: '全屏',
                                    color: ink.metaQuiet,
                                    fontSize: 11.6,
                                    fontWeight: FontWeight.w500,
                                    minHitHeight: 40.0,
                                    padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 7),
                                    onTap: () =>
                                        _openFullscreenThinkingSheet(context, combinedReasoning),
                                  ),
                                ],
                                const Spacer(),
                                ThinkingFramelessAction(
                                  tapKey: ValueKey('process-bottom-collapse-${widget.segmentKey}'),
                                  semanticsLabel: '收起',
                                  icon: CupertinoIcons.chevron_up,
                                  label: '收起',
                                  color: ink.thoughtProse,
                                  fontSize: 11.8,
                                  fontWeight: FontWeight.w600,
                                  minHitHeight: 40.0,
                                  padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 7),
                                  onTap: () => _collapseWithViewportAnchor(
                                    context: context,
                                    headerKey: _headerKey,
                                    isStreamingTurn: segStreaming,
                                    onCollapse: () {
                                      _settleGen++;
                                      if (_settledAutoCollapsePending) {
                                        setState(() => _settledAutoCollapsePending = false);
                                      }
                                      if (widget.open) {
                                        onToggleOpen();
                                      }
                                    },
                                  ),
                                ),
                              ],
                            ),
                          ),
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

  static bool _isBurstGroupableReadStep(NormalizedStep step) {
    if (step is! ToolStep) return false;
    if (step.status != 'ok') return false;
    if (step.images.isNotEmpty) return false;
    if (step.subagentSessionId != null && step.subagentSessionId!.trim().isNotEmpty) {
      return false;
    }
    final low = step.name.toLowerCase().trim();
    return low == 'read' ||
        low == 'read_file' ||
        low == 'view' ||
        low == 'grep' ||
        low == 'search' ||
        low == 'ripgrep' ||
        low == 'glob' ||
        low == 'find' ||
        low == 'find_files' ||
        low == 'ls' ||
        low == 'list_dir' ||
        low == 'list_directory' ||
        low == 'listdir';
  }

  List<Widget> _buildGroupedProcessStepWidgets({
    required BuildContext context,
    required GrassBagTokens t,
    required ThinkingInkPalette ink,
    required List<NormalizedStep> visibleSteps,
    required NormalizedStep? lastVisibleStep,
    required ToolStep? runningTool,
    required bool segStreaming,
    required int nonEmptyReasonCount,
    required GrassBagGlassTier tier,
  }) {
    final out = <Widget>[];

    // During active streaming, keep vertical footprint razor-compact: if >= 2 settled steps
    // already finished ahead of the active step, condense earlier settled steps into one quiet
    // inline digest line while keeping the active thinking/tool step front and center.
    var startIndex = 0;
    if (segStreaming && visibleSteps.length >= 3) {
      final settledPrefix = <ToolStep>[];
      while (startIndex < visibleSteps.length - 1) {
        final st = visibleSteps[startIndex];
        if (st is ToolStep && st.status != 'running') {
          settledPrefix.add(st);
          startIndex++;
        } else {
          break;
        }
      }
      if (settledPrefix.length >= 2) {
        final lastSettled = settledPrefix.last;
        final target = compactTimelineFileTarget(_humanizeToolDisplayTitle(lastSettled));
        out.add(
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 4.5),
            child: Row(
              children: [
                SizedBox(
                  width: 14,
                  height: 16,
                  child: Center(
                    child: Icon(
                      CupertinoIcons.checkmark_alt,
                      size: 12,
                      color: ink.iconQuiet,
                    ),
                  ),
                ),
                const SizedBox(width: 7),
                Expanded(
                  child: Text(
                    '已完成 ${settledPrefix.length} 步 · ${_shortVerbForTool(lastSettled.name)} $target',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 11.8,
                      color: ink.metaQuiet,
                    ),
                  ),
                ),
              ],
            ),
          ),
        );
      } else {
        startIndex = 0;
      }
    }

    var reasonOrdinal = 0;
    var i = startIndex;
    while (i < visibleSteps.length) {
      final step = visibleSteps[i];
      // Render <= 5 consecutive read/search steps flat as compact micro-index rows
      // (ZERO nested Matryoshka folders!). Only condense overflow when >= 6 consecutive reads occur.
      if (_isBurstGroupableReadStep(step)) {
        var j = i + 1;
        while (j < visibleSteps.length && _isBurstGroupableReadStep(visibleSteps[j])) {
          j++;
        }
        if (j - i >= 6) {
          final burstSteps = visibleSteps.sublist(i, j).cast<ToolStep>();
          out.add(
            _ToolBurstGroupRow(
              key: ValueKey('burst-${turn.stableKey}-${burstSteps.first.callId}'),
              steps: burstSteps,
              isStreaming: segStreaming,
              onToggleStep: onToggleStep,
              onOpenTerminal: onOpenTerminal,
              onLoadToolDetail: onLoadToolDetail,
            ),
          );
          i = j;
          continue;
        }
      }

      if (step is ReasoningStep) {
        if (step.text.trim().isNotEmpty) {
          reasonOrdinal++;
        }
        final isActivelyThinking = segStreaming &&
            runningTool == null &&
            turn.assistantText.isEmpty &&
            identical(step, lastVisibleStep) &&
            !step.isIntermediateProse;
        final isSegmentExpanded = segStreaming
            ? (isActivelyThinking || _expandedStreamingReasonIds.contains(step.id))
            : !_collapsedReasonIds.contains(step.id);
        out.add(
          _ThinkingStepRow(
            key: ValueKey('reason-${step.id}'),
            step: step,
            turnId: turn.turnId,
            isStreaming: segStreaming,
            isActivelyThinking: isActivelyThinking,
            segmentOrdinal: reasonOrdinal > 0 ? reasonOrdinal : null,
            totalReasoningSegments: nonEmptyReasonCount,
            isSegmentExpanded: isSegmentExpanded,
            onToggleSegment: () => _toggleReasoningSegment(step.id, segStreaming: segStreaming),
            onToggleExpand: () => onToggleStep(step.id),
          ),
        );
      } else if (step is ToolStep) {
        out.add(
          _ToolStepRow(
            key: ValueKey('tool-${step.callId}'),
            step: step,
            turnId: turn.turnId,
            isStreaming: segStreaming,
            onToggleExpand: () => onToggleStep(step.callId),
            onOpenTerminal: onOpenTerminal,
            onLoadToolDetail: onLoadToolDetail,
          ),
        );
      } else if (step is ActionCardStep) {
        out.add(
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 5),
            child: SduiNodeRenderer(
              node: step.sdui,
              tier: tier,
              onAction: (actionId, payload) =>
                  onSduiAction(step.viewId ?? step.id, actionId, payload),
            ),
          ),
        );
      } else if (step is NoticeStep && step.level != 'error') {
        if (step.level == 'compaction') {
          out.add(
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 4),
              child: Row(
                children: [
                  Icon(
                    CupertinoIcons.arrow_down_right_arrow_up_left,
                    size: 12,
                    color: ink.accent,
                  ),
                  const SizedBox(width: 7),
                  Expanded(
                    child: Text(
                      step.text,
                      style: TextStyle(
                        fontSize: 11.6,
                        fontWeight: FontWeight.w500,
                        color: ink.metaQuiet,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          );
        } else {
          out.add(
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 3.5),
              child: ThinkingDetailWellSurface(
                tokens: t,
                isError: false,
                borderRadius: 10,
                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6.5),
                child: Text(
                  step.text,
                  style: TextStyle(
                    fontSize: 11.8,
                    color: step.level == 'warn' ? t.warn : ink.thoughtProse,
                  ),
                ),
              ),
            ),
          );
        }
      }
      i++;
    }
    return out;
  }
}

/// Flat inline overflow expander for massive (>= 6) consecutive read/search bursts.
/// Shows the first 2 steps flat and folds the remainder behind a single calm inline row
/// with ZERO nested sub-rail and ZERO redundant bottom collapse bar.
class _ToolBurstGroupRow extends ConsumerStatefulWidget {
  const _ToolBurstGroupRow({
    super.key,
    required this.steps,
    required this.isStreaming,
    required this.onToggleStep,
    required this.onOpenTerminal,
    required this.onLoadToolDetail,
  });

  final List<ToolStep> steps;
  final bool isStreaming;
  final ValueChanged<String> onToggleStep;
  final VoidCallback onOpenTerminal;
  final Future<Map<String, dynamic>> Function(String callId, {bool forceRefresh}) onLoadToolDetail;

  @override
  ConsumerState<_ToolBurstGroupRow> createState() => _ToolBurstGroupRowState();
}

class _ToolBurstGroupRowState extends ConsumerState<_ToolBurstGroupRow> {
  bool _open = false;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final ink = ThinkingInkPalette.resolve(context, t);
    final anyChildExpanded = ref.watch(
      appProvider.select(
        (s) => widget.steps.any((st) => s.expandedStepIds.contains(st.callId)),
      ),
    );
    final searchQ = (GrassBagChatSearchScope.maybeOf(context)?.query ?? '').trim().toLowerCase();
    final hasSearchHit = searchQ.isNotEmpty &&
        widget.steps.any(
          (st) =>
              st.name.toLowerCase().contains(searchQ) ||
              st.title.toLowerCase().contains(searchQ) ||
              st.summary.toLowerCase().contains(searchQ),
        );
    final effectiveOpen = _open || anyChildExpanded || hasSearchHit;

    final headSteps = effectiveOpen ? widget.steps : widget.steps.take(2).toList();
    final hiddenCount = widget.steps.length - 2;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        for (final st in headSteps)
          _ToolStepRow(
            key: ValueKey('tool-${st.callId}'),
            step: st,
            isStreaming: widget.isStreaming,
            onToggleExpand: () => widget.onToggleStep(st.callId),
            onOpenTerminal: widget.onOpenTerminal,
            onLoadToolDetail: widget.onLoadToolDetail,
          ),
        if (!hasSearchHit && hiddenCount > 0)
          SelectionContainer.disabled(
            child: GrassBagSpringTap(
              key: ValueKey('burst-toggle-${widget.steps.first.callId}'),
              pressedScale: 0.985,
              enablePointerGlow: false,
              haptic: true,
              minHitHeight: 40,
              onTap: () {
                if (effectiveOpen) {
                  setState(() => _open = false);
                  ref
                      .read(appProvider.notifier)
                      .collapseSteps(widget.steps.skip(2).map((st) => st.callId));
                } else {
                  setState(() => _open = true);
                }
              },
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 5.5),
                child: Row(
                  children: [
                    SizedBox(
                      width: 14,
                      height: 16,
                      child: Center(
                        child: Icon(
                          effectiveOpen ? CupertinoIcons.chevron_up : CupertinoIcons.ellipsis,
                          size: 11.5,
                          color: ink.iconQuiet,
                        ),
                      ),
                    ),
                    const SizedBox(width: 7),
                    Text(
                      effectiveOpen ? '收起其余 $hiddenCount 项探索' : '展开其余 $hiddenCount 项只读探索',
                      style: TextStyle(
                        fontSize: 11.6,
                        fontWeight: FontWeight.w500,
                        color: ink.metaQuiet,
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
}

/// Toggle-only smooth disclosure (`SizeTransition` + `FadeTransition`).
/// Unlike `AnimatedSize`, once settled open (`controller.isCompleted`) it renders the
/// child directly with zero implicit size-change re-animations, completely eliminating
/// nested rubber-band jitter when streaming or toggling inner thinking/tool rows.
class _SmoothDisclosure extends StatefulWidget {
  const _SmoothDisclosure({
    required this.expanded,
    required this.builder,
    this.animateOnMount = false,
  });

  final bool expanded;
  final Widget Function() builder;
  final bool animateOnMount;

  @override
  State<_SmoothDisclosure> createState() => _SmoothDisclosureState();
}

class _SmoothDisclosureState extends State<_SmoothDisclosure>
    with SingleTickerProviderStateMixin {
  late final AnimationController _ctrl;
  bool _didInitialMount = false;
  late final bool _startCollapsed;
  int _animGen = 0;

  @override
  void initState() {
    super.initState();
    _startCollapsed = widget.animateOnMount && widget.expanded;
    _ctrl = AnimationController(
      vsync: this,
      duration: GrassBagMotion.disclosureDuration,
      reverseDuration: const Duration(milliseconds: 190),
      value: _startCollapsed ? 0.0 : (widget.expanded ? 1.0 : 0.0),
    )..addStatusListener(_onStatus);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (!_didInitialMount) {
      _didInitialMount = true;
      if (_startCollapsed) {
        if (GrassBagMotion.reduceMotion(context)) {
          _ctrl.value = 1.0;
        } else {
          _animateSpringTo(1.0);
        }
      }
    }
  }

  void _animateSpringTo(double target) {
    final gen = ++_animGen;
    final spring = GrassBagMotion.smooth(
      duration: target > _ctrl.value
          ? GrassBagMotion.disclosureDuration
          : const Duration(milliseconds: 200),
    );
    final sim = SpringSimulation(
      spring,
      _ctrl.value.clamp(0.0, 1.0),
      target,
      _ctrl.velocity.clamp(-6.0, 6.0),
      tolerance: const Tolerance(distance: 0.002, velocity: 0.01),
    );
    final ticker = target < _ctrl.value
        ? _ctrl.animateBackWith(sim)
        : _ctrl.animateWith(sim);
    ticker.whenCompleteOrCancel(() {
      if (!mounted || gen != _animGen) return;
      if (!widget.expanded && _ctrl.value <= 0.005) {
        _ctrl.value = 0.0;
        setState(() {});
      } else if (widget.expanded && _ctrl.value >= 0.995) {
        _ctrl.value = 1.0;
        setState(() {});
      }
    });
  }

  void _onStatus(AnimationStatus status) {
    if (mounted) setState(() {});
  }

  @override
  void didUpdateWidget(covariant _SmoothDisclosure oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.expanded == oldWidget.expanded) return;
    final target = widget.expanded ? 1.0 : 0.0;
    if (mounted && GrassBagMotion.reduceMotion(context)) {
      _animGen++;
      _ctrl.value = target;
      return;
    }
    _animateSpringTo(target);
  }

  @override
  void dispose() {
    _ctrl.removeStatusListener(_onStatus);
    _ctrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (GrassBagMotion.reduceMotion(context)) {
      return widget.expanded ? widget.builder() : const SizedBox.shrink();
    }
    if (!widget.expanded && _ctrl.isDismissed) {
      return const SizedBox.shrink();
    }
    final child = widget.builder();
    final settledOpen = widget.expanded && _ctrl.isCompleted;
    // Keep wrapper topology 100% constant between animating and settled-open AND omit
    // FadeTransition (`OpacityLayer` saveLayer) so inner `BlendMode.plus` Fresnel glass rims
    // never flash brightly when crossing opacity 0.999 <-> 1.0!
    return ClipRect(
      clipBehavior: settledOpen ? Clip.none : Clip.hardEdge,
      child: SizeTransition(
        sizeFactor: _ctrl,
        axisAlignment: -1.0,
        child: child,
      ),
    );
  }
}

/// Zero-layout, RepaintBoundary-isolated 120Hz breathing dot (NEVER dirties parent TurnView!).
class _BreathingStatusDot extends StatefulWidget {
  const _BreathingStatusDot({required this.color, this.size = 20.0});
  final Color color;
  final double size;

  @override
  State<_BreathingStatusDot> createState() => _BreathingStatusDotState();
}

class _BreathingStatusDotState extends State<_BreathingStatusDot>
    with SingleTickerProviderStateMixin {
  late final AnimationController _ctrl;
  bool _running = false;

  @override
  void initState() {
    super.initState();
    _ctrl = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 950),
    );
    GrassBagGlassConfig.thermalReliefLevelNotifier.addListener(_syncRunState);
  }

  void _syncRunState() {
    if (!mounted) return;
    final shouldRun = WidgetsBinding.instance is WidgetsFlutterBinding &&
        GrassBagGlassConfig.thermalReliefLevel < 2 &&
        TickerMode.valuesOf(context).enabled &&
        (ModalRoute.of(context)?.isCurrent ?? true) &&
        !GrassBagMotion.reduceMotion(context);
    if (shouldRun && !_running) {
      _running = true;
      _ctrl.repeat(reverse: true);
    } else if (!shouldRun && _running) {
      _running = false;
      _ctrl.stop();
      _ctrl.value = 0.5;
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _syncRunState();
  }

  @override
  void dispose() {
    GrassBagGlassConfig.thermalReliefLevelNotifier.removeListener(_syncRunState);
    _ctrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return RepaintBoundary(
      child: SizedBox(
        width: widget.size,
        height: widget.size,
        child: CustomPaint(
          painter: _BreathingDotPainter(animation: _ctrl, color: widget.color),
        ),
      ),
    );
  }
}

class _BreathingDotPainter extends CustomPainter {
  _BreathingDotPainter({required this.animation, required this.color})
      : super(repaint: animation);

  final Animation<double> animation;
  final Color color;
  final Paint _haloPaint = Paint();
  final Paint _corePaint = Paint();

  @override
  void paint(Canvas canvas, Size size) {
    final v = Curves.easeInOutSine.transform(animation.value);
    final dim = math.min(size.width, size.height);
    final scale = (dim / 20.0).clamp(0.55, 1.25);
    final center = Offset(size.width * 0.5, size.height * 0.5);
    _haloPaint.color = color.withValues(alpha: 0.28 * (1.0 - v) + 0.08);
    _corePaint.color = color;
    canvas.drawCircle(center, (5.0 + 4.0 * v) * scale, _haloPaint);
    canvas.drawCircle(center, 3.75 * scale, _corePaint);
  }

  @override
  bool shouldRepaint(covariant _BreathingDotPainter oldDelegate) =>
      oldDelegate.color != color || oldDelegate.animation != animation;
}

/// Clean editorial paragraph & inline emphasis renderer for Thinking Detail cards and sheets.
/// Gives reasoning traces comfortable paragraph spacing, crisp **bold** / `code` / bullet hierarchy,
/// and zero heavy layout cost so scrolling stays 120Hz silky.
class _ThinkingRichProse extends StatelessWidget {
  const _ThinkingRichProse({
    required this.text,
    this.turnId,
    required this.fontSize,
    required this.lineHeight,
    required this.bodyColor,
    required this.headingColor,
    required this.mutedColor,
    required this.codeBg,
    required this.codeFg,
    required this.accentColor,
  });

  final String text;
  final String? turnId;
  final double fontSize;
  final double lineHeight;
  final Color bodyColor;
  final Color headingColor;
  final Color mutedColor;
  final Color codeBg;
  final Color codeFg;
  final Color accentColor;

  static final RegExp _inlineTokenRe = RegExp(r'(\*\*[^*\n]+\*\*|`[^`\n]+`)');
  static final RegExp _bulletLineRe = RegExp(r'^(\s*)([-*•]|\d+[.)])\s+(.*)$');
  static final RegExp _headingLineRe = RegExp(r'^#{1,4}\s+(.*)$');

  List<InlineSpan> _parseInline(
    String line,
    TextStyle baseStyle,
    GrassBagTokens t, {
    required String searchQuery,
    required bool isActiveTurn,
  }) {
    List<InlineSpan> emitText(String seg, TextStyle style) {
      if (searchQuery.isEmpty) return [TextSpan(text: seg, style: style)];
      return _buildHighlightedTextSpans(
        seg,
        searchQuery,
        t,
        isActiveTurn: isActiveTurn,
        baseStyle: style,
      );
    }

    final matches = _inlineTokenRe.allMatches(line);
    if (matches.isEmpty) return emitText(line, baseStyle);
    final spans = <InlineSpan>[];
    var cursor = 0;
    for (final m in matches) {
      if (m.start > cursor) {
        spans.addAll(emitText(line.substring(cursor, m.start), baseStyle));
      }
      final tok = m.group(0)!;
      if (tok.startsWith('**') && tok.endsWith('**') && tok.length > 4) {
        spans.addAll(
          emitText(
            tok.substring(2, tok.length - 2),
            baseStyle.copyWith(fontWeight: FontWeight.w600, color: headingColor),
          ),
        );
      } else if (tok.startsWith('`') && tok.endsWith('`') && tok.length > 2) {
        spans.addAll(
          emitText(
            ' ${tok.substring(1, tok.length - 1)} ',
            TextStyle(
              fontFamily: 'monospace',
              fontSize: fontSize - 0.8,
              height: lineHeight,
              color: codeFg,
              backgroundColor: codeBg,
            ),
          ),
        );
      } else {
        spans.addAll(emitText(tok, baseStyle));
      }
      cursor = m.end;
    }
    if (cursor < line.length) {
      spans.addAll(emitText(line.substring(cursor), baseStyle));
    }
    return spans;
  }

  static final RegExp _multiNewlineRe = RegExp(r'\n{2,}');

  @override
  Widget build(BuildContext context) {
    final trimmed = text.trim();
    if (trimmed.isEmpty) return const SizedBox.shrink();
    final t = GrassBagTokens.of(context);
    final searchScope = GrassBagChatSearchScope.maybeOf(context);
    final searchQ = searchScope?.query.trim() ?? '';
    final isActiveSearchTurn = searchScope?.activeTurnId != null &&
        turnId != null &&
        searchScope!.activeTurnId == turnId;
    final baseStyle = TextStyle(
      fontSize: fontSize,
      height: lineHeight,
      color: bodyColor,
    );
    final rawBlocks = trimmed.split(_multiNewlineRe);
    final children = <Widget>[];
    for (var bi = 0; bi < rawBlocks.length; bi++) {
      final block = rawBlocks[bi].trim();
      if (block.isEmpty) continue;
      if (children.isNotEmpty) {
        children.add(const SizedBox(height: 8.5));
      }
      final lines = block.split('\n');
      for (var li = 0; li < lines.length; li++) {
        final rawLine = lines[li];
        final lineTrim = rawLine.trim();
        if (lineTrim.isEmpty) continue;
        if (li > 0) children.add(const SizedBox(height: 4.0));
        final headMatch = _headingLineRe.firstMatch(lineTrim);
        if (headMatch != null) {
          children.add(Text.rich(
            TextSpan(
              children: _parseInline(
                headMatch.group(1)!,
                baseStyle.copyWith(
                  fontSize: fontSize + 0.4,
                  fontWeight: FontWeight.w600,
                  color: headingColor,
                ),
                t,
                searchQuery: searchQ,
                isActiveTurn: isActiveSearchTurn,
              ),
            ),
          ));
          continue;
        }
        final bulletMatch = _bulletLineRe.firstMatch(rawLine);
        if (bulletMatch != null) {
          final indentSpaces = bulletMatch.group(1)!.length;
          final marker = bulletMatch.group(2)!;
          final content = bulletMatch.group(3)!;
          final isOrdered = marker.length > 1;
          children.add(Padding(
            padding: EdgeInsets.only(left: (indentSpaces * 4.0).clamp(0.0, 20.0)),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Padding(
                  padding: EdgeInsets.only(top: isOrdered ? 0.5 : 8.0, right: 7.5),
                  child: isOrdered
                      ? Text(
                          marker,
                          style: TextStyle(
                            fontSize: fontSize - 0.5,
                            fontWeight: FontWeight.w600,
                            fontFeatures: const [FontFeature.tabularFigures()],
                            color: accentColor.withValues(alpha: 0.84),
                          ),
                        )
                      : DecoratedBox(
                          decoration: BoxDecoration(
                            color: accentColor.withValues(alpha: 0.72),
                            shape: BoxShape.circle,
                          ),
                          child: const SizedBox(width: 4.5, height: 4.5),
                        ),
                ),
                Expanded(
                  child: Text.rich(
                    TextSpan(
                      children: _parseInline(
                        content,
                        baseStyle,
                        t,
                        searchQuery: searchQ,
                        isActiveTurn: isActiveSearchTurn,
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ));
          continue;
        }
        children.add(
          Text.rich(
            TextSpan(
              children: _parseInline(
                rawLine,
                baseStyle,
                t,
                searchQuery: searchQ,
                isActiveTurn: isActiveSearchTurn,
              ),
            ),
          ),
        );
      }
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: children,
    );
  }
}

class _ThinkingStepRow extends ConsumerStatefulWidget {
  const _ThinkingStepRow({
    super.key,
    required this.step,
    this.turnId,
    required this.isStreaming,
    this.isActivelyThinking = false,
    this.segmentOrdinal,
    this.totalReasoningSegments = 1,
    this.isSegmentExpanded = true,
    this.onToggleSegment,
    required this.onToggleExpand,
  });

  final ReasoningStep step;
  final String? turnId;
  final bool isStreaming;
  final bool isActivelyThinking;
  final int? segmentOrdinal;
  final int totalReasoningSegments;
  final bool isSegmentExpanded;
  final VoidCallback? onToggleSegment;
  final VoidCallback onToggleExpand;

  @override
  ConsumerState<_ThinkingStepRow> createState() => _ThinkingStepRowState();
}

class _ThinkingStepRowState extends ConsumerState<_ThinkingStepRow> {
  final GlobalKey _anchorKey = GlobalKey();
  final GlobalKey _segHeaderKey = GlobalKey();
  final GlobalKey _segContainerKey = GlobalKey();
  final ScrollController _thinkScrollCtrl = ScrollController();
  bool _scrollScheduled = false;
  int _lastLiveTextLen = 0;
  int _liveTickerSliceStart = 0;
  bool _inlineFullExpanded = false;
  bool _liveExpanded = false;
  bool _justExpandedLive = false;
  String _selectedPlainText = '';

  @override
  void didUpdateWidget(covariant _ThinkingStepRow oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.step.id != widget.step.id) {
      _lastLiveTextLen = 0;
      _liveTickerSliceStart = 0;
      _inlineFullExpanded = false;
      _liveExpanded = false;
      _justExpandedLive = false;
    } else if (oldWidget.isActivelyThinking && !widget.isActivelyThinking) {
      _liveExpanded = false;
      _justExpandedLive = false;
    }
  }

  @override
  void dispose() {
    _thinkScrollCtrl.dispose();
    super.dispose();
  }

  int _lastAutoFollowMs = 0;

  void _maybeAutoFollowLiveTicker(bool showLiveTicker, int textLen) {
    if (!showLiveTicker) {
      _lastLiveTextLen = textLen;
      return;
    }
    if (textLen > _lastLiveTextLen) {
      _lastLiveTextLen = textLen;
      final nowMs = DateTime.now().millisecondsSinceEpoch;
      final minIntervalMs = GrassBagGlassConfig.thermalReliefLevel >= 2 ? 180 : 85;
      if (!_scrollScheduled && nowMs - _lastAutoFollowMs >= minIntervalMs) {
        _scrollScheduled = true;
        _lastAutoFollowMs = nowMs;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          _scrollScheduled = false;
          if (!mounted || !_thinkScrollCtrl.hasClients) return;
          final max = _thinkScrollCtrl.position.maxScrollExtent;
          final delta = max - _thinkScrollCtrl.offset;
          if (max > 0 && delta > 1.5) {
            if (GrassBagGlassConfig.thermalReliefLevel == 0 &&
                !GrassBagMotion.reduceMotion(context) &&
                delta < 140.0) {
              unawaited(
                _thinkScrollCtrl.animateTo(
                  max,
                  duration: const Duration(milliseconds: 110),
                  curve: Curves.easeOutCubic,
                ),
              );
            } else {
              _thinkScrollCtrl.jumpTo(max);
            }
          }
        });
      }
    } else {
      _lastLiveTextLen = textLen;
    }
  }

  String _stableLiveTickerWindow(String raw) {
    final trimmed = raw.trimRight();
    if (_liveTickerSliceStart > trimmed.length) {
      _liveTickerSliceStart = 0;
    }
    // Hysteresis slicing on clean newline/space boundaries: only advance the
    // slice head when buffered tail exceeds 560 chars, keeping ~360 chars so
    // existing lines NEVER re-wrap jitterily on every arriving streaming token!
    if (trimmed.length - _liveTickerSliceStart > 560) {
      var cut = trimmed.length - 360;
      final nl = trimmed.indexOf('\n', cut);
      if (nl >= 0 && nl < trimmed.length - 60) {
        cut = nl + 1;
      } else {
        final sp = trimmed.indexOf(' ', cut);
        if (sp >= 0 && sp < cut + 24 && sp < trimmed.length - 40) {
          cut = sp + 1;
        }
      }
      if (cut > 0 && cut < trimmed.length) {
        final cu = trimmed.codeUnitAt(cut);
        if (cu >= 0xDC00 && cu <= 0xDFFF) cut++;
      }
      _liveTickerSliceStart = cut.clamp(0, trimmed.length);
    }
    if (_liveTickerSliceStart <= 0) return trimmed;
    return '…${trimmed.substring(_liveTickerSliceStart)}';
  }

  static String _compactReasoningSnippet(ReasoningStep step) {
    final raw = step.collapsedPreview.trim().isNotEmpty
        ? step.collapsedPreview.trim()
        : step.text.trim();
    if (raw.isEmpty) return '';
    final cleaned = raw
        .replaceAll(RegExp(r'^#{1,4}\s+', multiLine: true), '')
        .replaceAll(RegExp(r'^[\s]*[-*•]\s+', multiLine: true), '')
        .replaceAll('**', '')
        .replaceAll('`', '')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
    return cleaned.length > 72 ? '${cleaned.substring(0, 71)}…' : cleaned;
  }

  @override
  Widget build(BuildContext context) {
    final step = widget.step;
    final t = GrassBagTokens.of(context);
    final ink = ThinkingInkPalette.resolve(context, t);
    final bodyText = step.text;
    final cleanBody = bodyText.trim();
    if (cleanBody.isEmpty) return const SizedBox.shrink();

    final charCount = cleanBody.length;
    final isLiveThinking = widget.isActivelyThinking && step.durationMs == null;
    final searchQ = (GrassBagChatSearchScope.maybeOf(context)?.query ?? '').trim().toLowerCase();
    final hasSearchHit = searchQ.isNotEmpty && cleanBody.toLowerCase().contains(searchQ);
    final forceStepExpanded = ref.watch(
      appProvider.select((s) => s.expandedStepIds.contains(step.id)),
    );
    final userExpandedLive = isLiveThinking && (_liveExpanded || forceStepExpanded || hasSearchHit);
    final showLiveTicker = isLiveThinking && !userExpandedLive;
    _maybeAutoFollowLiveTicker(showLiveTicker, bodyText.length);

    if (showLiveTicker) {
      // State 1 · Streaming compact 2-3 line living ticker directly on the optical rail
      // (ZERO nested "思考中" sub-header, ZERO box, pure Alpha ShaderMask fade when >3 lines).
      final tickerText = _stableLiveTickerWindow(bodyText);
      final lineCount = '\n'.allMatches(tickerText).length + 1;
      final needsAlphaFade =
          (lineCount > 3 || tickerText.length > 95) &&
          GrassBagGlassConfig.thermalReliefLevel < 2;

      Widget proseWindow = ConstrainedBox(
        constraints: const BoxConstraints(maxHeight: 64),
        child: IgnorePointer(
          child: SingleChildScrollView(
            controller: _thinkScrollCtrl,
            physics: const NeverScrollableScrollPhysics(),
            child: Text(
              tickerText,
              style: TextStyle(
                fontSize: 12.4,
                height: 1.54,
                color: ink.thoughtProse,
              ),
            ),
          ),
        ),
      );

      if (needsAlphaFade) {
        proseWindow = RepaintBoundary(
          child: ShaderMask(
            blendMode: BlendMode.dstIn,
            shaderCallback: (bounds) => const LinearGradient(
              begin: Alignment.topCenter,
              end: Alignment.bottomCenter,
              stops: [0.0, 0.24, 1.0],
              colors: [
                Color(0x26FFFFFF),
                Color(0xFFFFFFFF),
                Color(0xFFFFFFFF),
              ],
            ).createShader(bounds),
            child: proseWindow,
          ),
        );
      } else {
        proseWindow = RepaintBoundary(child: proseWindow);
      }

      return Padding(
        key: const ValueKey('thinking-live-ticker'),
        padding: const EdgeInsets.only(top: 6, bottom: 5),
        child: GrassBagSpringTap(
          pressedScale: 0.992,
          enablePointerGlow: false,
          haptic: true,
          minHitHeight: 40,
          onTap: () {
            setState(() {
              _liveExpanded = true;
              _justExpandedLive = true;
            });
            _dispatchThinkingViewportAction(
              context,
              action: ThinkingViewportAction.followLiveTail,
              anchorKey: _anchorKey,
              isStreamingTurn: true,
            );
          },
          child: proseWindow,
        ),
      );
    }

    // Build editorial thinking prose body (ZERO Container, ZERO Divider, ZERO Fresnel rim).
    Widget buildProseBody() {
      // During live expanded streaming, NEVER hide the newest arriving tokens behind
      // a 18-line head clip! Keep the live tail fully visible so auto-follow tracks
      // the latest thinking tokens seamlessly.
      final ({String text, bool clipped, int totalLines}) clipped;
      if (userExpandedLive) {
        const liveDisplayBudget = 24000;
        if (cleanBody.length > liveDisplayBudget) {
          var cut = cleanBody.length - liveDisplayBudget;
          final nl = cleanBody.indexOf('\n', cut);
          if (nl >= 0 && nl < cleanBody.length - 100) cut = nl + 1;
          clipped = (
            text: '…\n${cleanBody.substring(cut)}',
            clipped: false,
            totalLines: 0,
          );
        } else {
          clipped = (text: cleanBody, clipped: false, totalLines: 0);
        }
      } else if (_inlineFullExpanded) {
        clipped = (text: cleanBody, clipped: false, totalLines: 0);
      } else {
        clipped = _clipInlinePreview(cleanBody, maxLines: 18, maxChars: 1400);
      }
      final displayBody = clipped.text;

      return Padding(
        key: const ValueKey('thinking-expanded-card'),
        padding: EdgeInsets.only(
          top: 2,
          bottom: widget.totalReasoningSegments >= 2 ? 10 : 8,
        ),
        child: Column(
          key: _anchorKey,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            GrassBagSelectableScope(
              onSelectionChanged: (content) {
                _selectedPlainText = content?.plainText ?? '';
              },
              contextMenuBuilder: buildGrassBagSelectableContextMenuWithQuote(
                onQuoteSelectedText: (excerpt) {
                  ref.read(appProvider.notifier).insertComposerQuote(
                        excerpt,
                        sourceLabel: '思考过程',
                        turnId: widget.turnId,
                      );
                },
                getSelectedText: () => _selectedPlainText,
              ),
              key: ValueKey('think-body-${step.id}'),
              child: _ThinkingRichProse(
                text: displayBody,
                turnId: widget.turnId,
                fontSize: 12.8,
                lineHeight: 1.58,
                bodyColor: ink.thoughtProse,
                headingColor: ink.primaryAction,
                mutedColor: ink.metaQuiet,
                codeBg: t.isDark
                    ? Colors.white.withValues(alpha: 0.068)
                    : t.text.withValues(alpha: 0.055),
                codeFg: ink.accent,
                accentColor: ink.accent,
              ),
            ),
            if (clipped.clipped ||
                _inlineFullExpanded ||
                userExpandedLive ||
                (widget.totalReasoningSegments >= 2 &&
                    !isLiveThinking &&
                    (charCount > 240 || '\n'.allMatches(cleanBody).length >= 5)))
              SelectionContainer.disabled(
                child: Padding(
                  padding: const EdgeInsets.only(top: 4),
                  child: Wrap(
                    spacing: 10,
                    runSpacing: 2,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      if (clipped.clipped)
                        ThinkingFramelessAction(
                          tapKey: ValueKey('thinking-expand-rest-${step.id}'),
                          icon: CupertinoIcons.chevron_down,
                          label: '展开完整思考（共 $charCount 字）',
                          color: ink.accent,
                          fontSize: 11.6,
                          fontWeight: FontWeight.w500,
                          minHitHeight: 40.0,
                          padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 7),
                          onTap: () {
                            setState(() => _inlineFullExpanded = true);
                            _dispatchThinkingViewportAction(
                              context,
                              action: widget.isStreaming
                                  ? ThinkingViewportAction.followLiveTail
                                  : ThinkingViewportAction.ensureExpandedVisible,
                              anchorKey: _anchorKey,
                              isStreamingTurn: widget.isStreaming,
                            );
                          },
                        )
                      else if (_inlineFullExpanded)
                        ThinkingFramelessAction(
                          tapKey: ValueKey('thinking-bottom-collapse-${step.id}'),
                          semanticsLabel: '收起长思考',
                          icon: CupertinoIcons.chevron_up,
                          label: '收起长思考',
                          color: ink.metaQuiet,
                          fontSize: 11.6,
                          fontWeight: FontWeight.w500,
                          minHitHeight: 40.0,
                          padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 7),
                          onTap: () => _collapseWithViewportAnchor(
                            context: context,
                            headerKey: _anchorKey,
                            isStreamingTurn: widget.isStreaming,
                            onCollapse: () {
                              if (mounted) setState(() => _inlineFullExpanded = false);
                            },
                          ),
                        ),
                      if (userExpandedLive)
                        ThinkingFramelessAction(
                          tapKey: ValueKey('thinking-collapse-live-${step.id}'),
                          semanticsLabel: '收起实时思考',
                          icon: CupertinoIcons.chevron_up,
                          label: '收起实时思考',
                          color: ink.metaQuiet,
                          fontSize: 11.6,
                          fontWeight: FontWeight.w500,
                          minHitHeight: 40.0,
                          padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 7),
                          onTap: () => _collapseWithViewportAnchor(
                            context: context,
                            headerKey: _anchorKey,
                            isStreamingTurn: true,
                            onCollapse: () {
                              if (mounted) {
                                setState(() {
                                  _liveExpanded = false;
                                  _justExpandedLive = false;
                                });
                              }
                              if (forceStepExpanded) {
                                widget.onToggleExpand();
                              }
                            },
                          ),
                        ),
                      if (widget.totalReasoningSegments >= 2 &&
                          !isLiveThinking &&
                          (charCount > 240 || '\n'.allMatches(cleanBody).length >= 5))
                        ThinkingFramelessAction(
                          tapKey: ValueKey('thinking-seg-bottom-collapse-${step.id}'),
                          semanticsLabel: '收起本段',
                          icon: CupertinoIcons.chevron_up,
                          label: '收起本段',
                          color: ink.metaQuiet,
                          fontSize: 11.4,
                          fontWeight: FontWeight.w500,
                          minHitHeight: 40.0,
                          padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 7),
                          onTap: () => _collapseWithViewportAnchor(
                            context: context,
                            headerKey: _segHeaderKey,
                            isStreamingTurn: widget.isStreaming,
                            onCollapse: widget.onToggleSegment ?? widget.onToggleExpand,
                          ),
                        ),
                    ],
                  ),
                ),
              ),
          ],
        ),
      );
    }

    // Multi-segment thinking (>= 2 reasoning segments in one turn, or earlier settled reasoning
    // while the turn is still streaming): provide a whisper-quiet frameless section toggle bar so
    // each reasoning phase has clear rhythm and can be independently collapsed or expanded!
    final showSegmentToggle =
        !isLiveThinking && (widget.totalReasoningSegments >= 2 || widget.isStreaming);
    if (!showSegmentToggle) {
      if (userExpandedLive && _justExpandedLive) {
        return _SmoothDisclosure(
          expanded: true,
          animateOnMount: true,
          builder: buildProseBody,
        );
      }
      return buildProseBody();
    }

    final segOpen = widget.isSegmentExpanded || hasSearchHit;
    final durLabel = step.durationMs != null && step.durationMs! >= 100
        ? '${(step.durationMs! / 1000).toStringAsFixed(1)}s'
        : null;
    final segLabel = widget.segmentOrdinal != null
        ? (durLabel != null ? '思考 ${widget.segmentOrdinal} · $durLabel' : '思考 ${widget.segmentOrdinal}')
        : (durLabel != null ? '思考 · $durLabel' : '思考');
    final snippet = !segOpen ? _compactReasoningSnippet(step) : '';

    return Padding(
      padding: EdgeInsets.only(top: (widget.segmentOrdinal ?? 1) > 1 ? 4 : 0),
      child: Column(
        key: _segContainerKey,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          SelectionContainer.disabled(
            child: KeyedSubtree(
              key: _segHeaderKey,
              child: GrassBagSpringTap(
                key: ValueKey('thinking-seg-toggle-${step.id}'),
                onTap: () {
                  final toggleFn = widget.onToggleSegment ?? widget.onToggleExpand;
                  if (segOpen) {
                    _collapseWithViewportAnchor(
                      context: context,
                      headerKey: _segHeaderKey,
                      isStreamingTurn: widget.isStreaming,
                      onCollapse: toggleFn,
                    );
                  } else {
                    toggleFn();
                    _dispatchThinkingViewportAction(
                      context,
                      action: ThinkingViewportAction.ensureExpandedVisible,
                      anchorKey: _segContainerKey,
                      isStreamingTurn: widget.isStreaming,
                    );
                  }
                },
                pressedScale: 0.99,
                enablePointerGlow: false,
                haptic: true,
                minHitHeight: 40,
                child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 5.5),
                child: Row(
                  children: [
                    SizedBox(
                      width: 14,
                      height: 16,
                      child: Center(
                        child: Icon(
                          CupertinoIcons.sparkles,
                          size: 11.8,
                          color: segOpen ? ink.accent.withValues(alpha: 0.85) : ink.iconQuiet,
                        ),
                      ),
                    ),
                    const SizedBox(width: 7),
                    Text(
                      segLabel,
                      style: TextStyle(
                        fontSize: 12.0,
                        fontWeight: FontWeight.w500,
                        fontFeatures: const [FontFeature.tabularFigures()],
                        color: segOpen ? ink.primaryAction : ink.thoughtProse,
                      ),
                    ),
                    if (snippet.isNotEmpty) ...[
                      Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 5.5),
                        child: Text(
                          '·',
                          style: TextStyle(
                            fontSize: 11.4,
                            color: ink.metaQuiet.withValues(alpha: ink.metaQuiet.a * 0.72),
                          ),
                        ),
                      ),
                      Expanded(
                        child: Text(
                          snippet,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 11.8,
                            color: ink.metaQuiet,
                          ),
                        ),
                      ),
                    ] else
                      const Spacer(),
                    const SizedBox(width: 6),
                    AnimatedRotation(
                      turns: segOpen ? 0.25 : 0.0,
                      duration: GrassBagMotion.duration(
                        context,
                        GrassBagMotion.disclosureDuration,
                      ),
                      curve: Curves.easeOutCubic,
                      child: Icon(
                        CupertinoIcons.chevron_right,
                        size: 10.4,
                        color: segOpen ? ink.thoughtProse : ink.chevronQuiet,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
          ),
          _SmoothDisclosure(
            expanded: segOpen,
            builder: buildProseBody,
          ),
        ],
      ),
    );
  }
}

final RegExp _exitCodeSummaryRe = RegExp(
  r'\bexit(?:\s+code)?\s+(-?\d+)\b',
  caseSensitive: false,
);
final RegExp _redundantExitOnlyRe = RegExp(
  r'^(?:ok|done|success|succeeded|exit(?:\s+code)?\s+0|通过)$',
  caseSensitive: false,
);
final RegExp _redundantErrExitOnlyRe = RegExp(
  r'^(?:error|failed|failure|exit(?:\s+code)?\s+-?\d+|失败)$',
  caseSensitive: false,
);

bool _isCodeExecToolName(String lowerName) {
  final n = lowerName.trim();
  return n == 'cmd' ||
      n == 'bash' ||
      n == 'sh' ||
      n == 'zsh' ||
      n == 'fish' ||
      n == 'shell' ||
      n == 'exec' ||
      n == 'run' ||
      n == 'run_command' ||
      n == 'terminal' ||
      n == 'command' ||
      n == 'powershell' ||
      n == 'pwsh' ||
      n == 'python' ||
      n == 'python3' ||
      n == 'ipython' ||
      n == 'code_execution' ||
      n == 'execute_code' ||
      n == 'eval' ||
      n == 'node' ||
      n == 'deno' ||
      n == 'bun' ||
      n == 'ruby' ||
      n == 'perl' ||
      n == 'js' ||
      n == 'ts' ||
      n.contains('bash') ||
      n.contains('shell') ||
      n.contains('exec') ||
      n.contains('run_command') ||
      n.contains('code_execution');
}

({String label, bool isShell}) _codeExecLangInfo(String lowerName) {
  final n = lowerName.trim();
  if (n == 'python' || n == 'python3' || n == 'ipython' || n.contains('python')) {
    return (label: 'python', isShell: false);
  }
  if (n == 'code_execution' || n == 'execute_code' || n == 'eval' || n.contains('code_execution')) {
    return (label: 'code', isShell: false);
  }
  if (n == 'node' || n == 'deno' || n == 'bun' || n == 'js') {
    return (label: 'js', isShell: false);
  }
  if (n == 'ts') return (label: 'ts', isShell: false);
  if (n == 'ruby') return (label: 'ruby', isShell: false);
  if (n == 'perl') return (label: 'perl', isShell: false);
  if (n == 'powershell' || n == 'pwsh') return (label: 'ps1', isShell: true);
  if (n == 'zsh') return (label: 'zsh', isShell: true);
  if (n == 'fish') return (label: 'fish', isShell: true);
  if (n == 'sh') return (label: 'sh', isShell: true);
  return (label: 'bash', isShell: true);
}

Color _codeLangAccentColor(String lang, GrassBagTokens t) {
  final l = lang.trim().toLowerCase();
  return switch (l) {
    'dart' => t.isDark ? const Color(0xFF40C4FF) : const Color(0xFF0175C2),
    'ts' || 'tsx' || 'typescript' || 'js' || 'jsx' || 'javascript' || 'mjs' || 'cjs' =>
      t.isDark ? const Color(0xFFF5B74F) : const Color(0xFFD97706),
    'py' || 'python' => t.isDark ? const Color(0xFF4ADE80) : const Color(0xFF2F855A),
    'sh' || 'bash' || 'zsh' || 'shell' || 'fish' || 'powershell' || 'ps1' =>
      t.isDark ? const Color(0xFFC084FC) : const Color(0xFF7C3AED),
    'json' || 'jsonc' || 'yaml' || 'yml' || 'toml' =>
      t.isDark ? const Color(0xFF22D3EE) : const Color(0xFF0891B2),
    'swift' => t.isDark ? const Color(0xFFFB923C) : const Color(0xFFEA580C),
    'kt' || 'kotlin' || 'kts' => t.isDark ? const Color(0xFFA78BFA) : const Color(0xFF6D28D9),
    'go' || 'golang' => t.isDark ? const Color(0xFF38BDF8) : const Color(0xFF0284C7),
    'rs' || 'rust' => t.isDark ? const Color(0xFFF97316) : const Color(0xFFC2410C),
    'html' || 'htm' || 'xml' || 'svg' =>
      t.isDark ? const Color(0xFFF87171) : const Color(0xFFDC2626),
    'css' || 'scss' || 'sass' || 'less' =>
      t.isDark ? const Color(0xFF60A5FA) : const Color(0xFF2563EB),
    'sql' => t.isDark ? const Color(0xFF34D399) : const Color(0xFF059669),
    'c' || 'cpp' || 'c++' || 'cc' || 'h' || 'hpp' || 'objc' || 'java' || 'cs' || 'csharp' =>
      t.isDark ? const Color(0xFF818CF8) : const Color(0xFF4F46E5),
    _ => t.text3,
  };
}

int? _extractCodeExitCode(ToolStep step, Map<String, dynamic>? detail) {
  final raw = detail?['exitCode'] ??
      detail?['exit_code'] ??
      detail?['returnCode'] ??
      detail?['returncode'] ??
      detail?['status_code'];
  if (raw is num) return raw.toInt();
  if (raw is String) {
    final parsed = int.tryParse(raw.trim());
    if (parsed != null) return parsed;
  }
  final m = _exitCodeSummaryRe.firstMatch(step.summary);
  if (m != null) return int.tryParse(m.group(1) ?? '');
  return null;
}

String _shortCwdPath(String raw) {
  final cleaned = raw.trim().replaceAll(RegExp(r'/+$'), '');
  if (cleaned.isEmpty) return '';
  final segs = cleaned.split('/').where((s) => s.isNotEmpty).toList();
  if (segs.length <= 2) return cleaned;
  return '${segs[segs.length - 2]}/${segs.last}';
}

String _firstLineCommandPreview(String raw) {
  final lines = raw.split('\n').map((l) => l.trim()).where((l) => l.isNotEmpty).toList();
  if (lines.isEmpty) return raw.trim();
  if (lines.length == 1) return lines.first;
  return '${lines.first} …';
}

bool _isRedundantExitSummary(String raw, {required bool isErr}) {
  final trimmed = raw.trim();
  if (trimmed.isEmpty) return true;
  if (_redundantExitOnlyRe.hasMatch(trimmed)) return true;
  if (isErr && _redundantErrExitOnlyRe.hasMatch(trimmed)) return true;
  return false;
}

class _ToolStepRow extends ConsumerStatefulWidget {
  const _ToolStepRow({
    super.key,
    required this.step,
    this.turnId,
    required this.isStreaming,
    required this.onToggleExpand,
    required this.onOpenTerminal,
    required this.onLoadToolDetail,
  });

  final ToolStep step;
  final String? turnId;
  final bool isStreaming;
  final VoidCallback onToggleExpand;
  final VoidCallback onOpenTerminal;
  final Future<Map<String, dynamic>> Function(String callId, {bool forceRefresh}) onLoadToolDetail;

  @override
  ConsumerState<_ToolStepRow> createState() => _ToolStepRowState();
}

class _ToolStepRowState extends ConsumerState<_ToolStepRow> {
  /// Synchronous LRU cache scoped by `(hostId, sessionRenderGen, callId)` so re-mounted or
  /// re-expanded tool cards render full output immediately on frame 0 without cross-host/session bleed.
  static final Map<String, Map<String, dynamic>> _kDetailCache = {};
  static final Map<String, int> _kDetailCacheChars = {};
  static int _kDetailCacheTotalChars = 0;
  static const int _kDetailCacheMaxTotalChars = 4 * 1024 * 1024; // ~8 MiB UTF-16 budget
  static const int _kDetailCacheMaxSingleChars = 1536 * 1024;
  static final Map<String, int> _toolStartedAtMs = <String, int>{};
  final GlobalKey _rowContainerKey = GlobalKey();
  final GlobalKey _headerKey = GlobalKey();
  String _selectedPlainText = '';

  SelectableRegionContextMenuBuilder _quoteContextMenuBuilder() {
    return buildGrassBagSelectableContextMenuWithQuote(
      onQuoteSelectedText: (excerpt) {
        ref.read(appProvider.notifier).insertComposerQuote(
              excerpt,
              sourceLabel: _humanizeToolName(widget.step.name),
              turnId: widget.turnId,
            );
      },
      getSelectedText: () => _selectedPlainText,
    );
  }

  static int _estimateDetailChars(Map<String, dynamic> detail) {
    var total = 64;
    void walk(Object? v, int depth) {
      if (v == null || depth > 4) return;
      if (v is String) {
        total += v.length;
      } else if (v is Map) {
        for (final entry in v.entries) {
          total += entry.key.toString().length + 8;
          walk(entry.value, depth + 1);
        }
      } else if (v is List) {
        for (final item in v) {
          walk(item, depth + 1);
        }
      }
    }
    walk(detail, 0);
    return total;
  }

  static void _putDetailCache(String cacheKey, Map<String, dynamic> detail) {
    final prevChars = _kDetailCacheChars.remove(cacheKey);
    if (prevChars != null) {
      _kDetailCacheTotalChars = math.max(0, _kDetailCacheTotalChars - prevChars);
    }
    _kDetailCache.remove(cacheKey);
    final chars = _estimateDetailChars(detail);
    if (chars > _kDetailCacheMaxSingleChars) return;
    _kDetailCache[cacheKey] = detail;
    _kDetailCacheChars[cacheKey] = chars;
    _kDetailCacheTotalChars += chars;
    while ((_kDetailCache.length > 128 || _kDetailCacheTotalChars > _kDetailCacheMaxTotalChars) &&
        _kDetailCache.isNotEmpty) {
      final evictKey = _kDetailCache.keys.first;
      _kDetailCache.remove(evictKey);
      final evicted = _kDetailCacheChars.remove(evictKey) ?? 0;
      _kDetailCacheTotalChars = math.max(0, _kDetailCacheTotalChars - evicted);
    }
  }

  static int _startedMsForTool(String callId) {
    final existing = _toolStartedAtMs[callId];
    if (existing != null) return existing;
    if (_toolStartedAtMs.length >= 64) {
      _toolStartedAtMs.remove(_toolStartedAtMs.keys.first);
    }
    return _toolStartedAtMs[callId] = DateTime.now().millisecondsSinceEpoch;
  }

  Map<String, dynamic>? _detail;
  String _loadedCacheKey = '';
  bool _loading = false;
  bool _loadedOnce = false;
  bool _initialFetchAttempted = false;
  bool _pendingForceReload = false;
  bool _copied = false;
  bool _copiedCmd = false;
  bool _stdoutExpanded = false;
  bool _stderrExpanded = false;
  Timer? _livePollTimer;

  void _syncLivePollTimer(bool expanded, bool isRunning) {
    final shouldPoll = expanded &&
        isRunning &&
        WidgetsBinding.instance is WidgetsFlutterBinding &&
        (ModalRoute.of(context)?.isCurrent ?? true);
    if (shouldPoll) {
      _livePollTimer ??= Timer.periodic(const Duration(milliseconds: 1500), (_) {
        if (!mounted || widget.step.status != 'running' || !widget.isStreaming) {
          _livePollTimer?.cancel();
          _livePollTimer = null;
          return;
        }
        if (!_loading) {
          _ensureLoaded(forceRefresh: true);
        }
      });
    } else {
      _livePollTimer?.cancel();
      _livePollTimer = null;
    }
  }

  @override
  void dispose() {
    _livePollTimer?.cancel();
    super.dispose();
  }

  // Memoized display labels & JSON summary so streaming flushes run 0 repeated jsonDecodes!
  String? _memoName;
  String? _memoTitle;
  String? _memoSummary;
  String _memoDisplayTitle = '';
  String _memoSummaryPill = '';
  String? _memoFormattedSummaryRaw;
  String _memoFormattedSummary = '';
  Map<String, dynamic>? _memoDiffDetail;
  bool? _memoDiffIsDark;
  ({int added, int removed, String unified})? _memoSynthDiff;
  TextSpan? _memoDiffSpan;
  String? _memoOutRaw;
  bool? _memoOutIsErr;
  bool? _memoOutIsDark;
  String _memoOutClean = '';
  TextSpan? _memoOutJsonSpan;

  ({String clean, TextSpan? jsonSpan}) _resolveMemoizedOutput(
    String raw, {
    required bool isErr,
    required bool isDark,
  }) {
    if (_memoOutRaw == raw && _memoOutIsErr == isErr && _memoOutIsDark == isDark) {
      return (clean: _memoOutClean, jsonSpan: _memoOutJsonSpan);
    }
    _memoOutRaw = raw;
    _memoOutIsErr = isErr;
    _memoOutIsDark = isDark;
    final cleanOut = _stripAnsiEscapes(raw);
    _memoOutClean = cleanOut;
    final trimmedOut = cleanOut.trim();
    final looksJson = !isErr &&
        cleanOut.length <= 16000 &&
        ((trimmedOut.startsWith('{') && trimmedOut.endsWith('}')) ||
            (trimmedOut.startsWith('[') && trimmedOut.endsWith(']')));
    _memoOutJsonSpan = looksJson ? _highlightCodeSpan(cleanOut, 'json', isDark: isDark) : null;
    return (clean: _memoOutClean, jsonSpan: _memoOutJsonSpan);
  }

  ({({int added, int removed, String unified})? diff, TextSpan? span}) _resolveMemoizedDiff(
    bool isEdit,
    Map argsMap,
    bool isDark,
  ) {
    if (!isEdit) return (diff: null, span: null);
    if (identical(_memoDiffDetail, _detail) &&
        _memoDiffDetail != null &&
        _memoDiffIsDark == isDark) {
      return (diff: _memoSynthDiff, span: _memoDiffSpan);
    }
    _memoDiffDetail = _detail;
    _memoDiffIsDark = isDark;
    _memoSynthDiff = _synthesizeInlineDiffFromArgs(argsMap);
    _memoDiffSpan = _memoSynthDiff != null
        ? _highlightDiffSpan(_memoSynthDiff!.unified, isDark: isDark)
        : null;
    return (diff: _memoSynthDiff, span: _memoDiffSpan);
  }

  String _formattedSummaryFor(String raw) {
    if (_memoFormattedSummaryRaw == raw) return _memoFormattedSummary;
    _memoFormattedSummaryRaw = raw;
    _memoFormattedSummary = _prettyFormatJsonIfApplicable(raw);
    return _memoFormattedSummary;
  }

  void _syncMemoizedLabels(ToolStep step) {
    if (_memoName == step.name && _memoTitle == step.title && _memoSummary == step.summary) {
      return;
    }
    _memoName = step.name;
    _memoTitle = step.title;
    _memoSummary = step.summary;
    _memoDisplayTitle = _humanizeToolDisplayTitle(step);
    _memoSummaryPill = _humanizeSummaryPill(step);
  }

  String _currentCacheKey() {
    final s = ref.read(appProvider);
    return '${s.activeHostId}:${s.sessionRenderGen}:${widget.step.callId}';
  }

  void _primeFromCache() {
    final key = _currentCacheKey();
    _loadedCacheKey = key;
    final cached = _kDetailCache[key];
    if (cached != null) {
      _detail = cached;
      _loadedOnce = widget.step.status != 'running';
      _initialFetchAttempted = _loadedOnce;
    }
  }

  @override
  void initState() {
    super.initState();
    _primeFromCache();
    if (ref.read(appProvider).expandedStepIds.contains(widget.step.callId) && !_loadedOnce) {
      _ensureLoaded();
    }
  }

  @override
  void didUpdateWidget(covariant _ToolStepRow oldWidget) {
    super.didUpdateWidget(oldWidget);
    final expanded = ref.read(appProvider).expandedStepIds.contains(widget.step.callId);
    final nextKey = _currentCacheKey();
    if (oldWidget.step.callId != widget.step.callId || nextKey != _loadedCacheKey) {
      _detail = null;
      _loading = false;
      _loadedOnce = false;
      _initialFetchAttempted = false;
      _pendingForceReload = false;
      _copied = false;
      _copiedCmd = false;
      _stdoutExpanded = false;
      _stderrExpanded = false;
      _primeFromCache();
      if (expanded && !_loadedOnce) {
        _ensureLoaded();
      }
      return;
    }
    final statusChanged = oldWidget.step.status != widget.step.status;
    final settledFromStream = oldWidget.isStreaming && !widget.isStreaming;
    final runningMetaChanged = widget.step.status == 'running' &&
        (oldWidget.step.title != widget.step.title || oldWidget.step.summary != widget.step.summary);
    if (expanded &&
        ((!_loadedOnce && !_initialFetchAttempted) ||
            statusChanged ||
            settledFromStream ||
            runningMetaChanged)) {
      _ensureLoaded(forceRefresh: statusChanged || settledFromStream || runningMetaChanged);
    }
  }

  Future<void> _ensureLoaded({bool forceRefresh = false}) async {
    if (_loading) {
      if (forceRefresh) _pendingForceReload = true;
      return;
    }
    _initialFetchAttempted = true;
    setState(() => _loading = true);
    final callId = widget.step.callId;
    final cacheKey = _currentCacheKey();
    final res = await widget.onLoadToolDetail(callId, forceRefresh: forceRefresh);
    if (!mounted || widget.step.callId != callId || _currentCacheKey() != cacheKey) return;
    if (res.isNotEmpty) {
      _putDetailCache(cacheKey, res);
    }
    final shouldReload = _pendingForceReload;
    _pendingForceReload = false;
    setState(() {
      if (res.isNotEmpty || _detail == null) {
        _detail = res;
      }
      _loading = false;
      // Never lock `_loadedOnce = true` on an empty 404 while the tool is still running!
      _loadedOnce = widget.step.status != 'running' || res.isNotEmpty;
    });
    if (shouldReload) {
      _ensureLoaded(forceRefresh: true);
    }
  }

  void _openFullOutputSheet(
    BuildContext context, {
    required bool isCmd,
    required bool isErr,
    required String commandOrTitle,
    required String fullOut,
  }) {
    showCommandOutputSheet(
      context,
      title: isCmd ? '命令输出' : widget.step.title,
      subtitle: isErr ? '执行失败 · 完整输出' : (isCmd ? '命令执行结果' : '执行完成 · 完整输出'),
      command: isCmd ? commandOrTitle : '',
      failed: isErr,
      outputText: fullOut,
      onOpenTerminal: isCmd ? widget.onOpenTerminal : null,
    );
  }

  @override
  Widget build(BuildContext context) {
    final expanded = ref.watch(
      appProvider.select((s) => s.expandedStepIds.contains(widget.step.callId)),
    );
    if (expanded && !_loadedOnce && !_initialFetchAttempted && !_loading) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && !_loadedOnce && !_initialFetchAttempted && !_loading) {
          _ensureLoaded();
        }
      });
    }
    final t = GrassBagTokens.of(context);
    final step = widget.step;
    final n = step.name.toLowerCase();
    final isTodo = n.contains('todo');
    final isWrite = !isTodo &&
        (n == 'write' || n == 'write_file' || n == 'create_file' || n == 'create');
    final isEdit = !isTodo &&
        (isWrite ||
            n == 'edit' ||
            n == 'edit_file' ||
            n == 'patch' ||
            n == 'apply_patch' ||
            n == 'replace' ||
            n.contains('edit') ||
            n.contains('write'));
    final isCmd = _isCodeExecToolName(n);
    final codeMeta = isCmd ? _codeExecLangInfo(n) : null;
    final isWeb = n.contains('web') || n.contains('fetch') || n.contains('http');
    final isSubagent = n == 'task' ||
        n == 'spawn_subagent' ||
        n.contains('subagent') ||
        n.contains('agent') ||
        n.contains('delegate');
    final isPhone = n.startsWith('phone_');
    final isErr = step.status == 'error';
    final isCancelled = step.status == 'cancelled';
    final isRunning = widget.isStreaming && step.status == 'running';
    _syncLivePollTimer(expanded, isRunning);

    final ink = ThinkingInkPalette.resolve(context, t);
    final IconData stepIcon;
    final String verb;
    if (isPhone) {
      switch (n) {
        case 'phone_batch':
          stepIcon = CupertinoIcons.bolt_horizontal_circle;
          verb = '批控';
          break;
        case 'phone_scroll':
          stepIcon = CupertinoIcons.arrow_up_arrow_down;
          verb = '滚动';
          break;
        case 'phone_virtual_display':
          stepIcon = CupertinoIcons.rectangle_on_rectangle;
          verb = '虚屏';
          break;
        case 'phone_tap':
          stepIcon = CupertinoIcons.hand_point_right;
          verb = '点按';
          break;
        case 'phone_long_press':
          stepIcon = CupertinoIcons.hand_draw;
          verb = '长按';
          break;
        case 'phone_swipe':
          stepIcon = CupertinoIcons.arrow_up_arrow_down;
          verb = '滑动';
          break;
        case 'phone_type':
          stepIcon = CupertinoIcons.keyboard;
          verb = '输入';
          break;
        case 'phone_open':
          stepIcon = CupertinoIcons.app_badge;
          verb = '打开';
          break;
        case 'phone_screen':
          stepIcon = CupertinoIcons.viewfinder;
          verb = '识屏';
          break;
        case 'phone_screenshot':
          stepIcon = CupertinoIcons.camera_viewfinder;
          verb = '截屏';
          break;
        case 'phone_apps':
          stepIcon = CupertinoIcons.square_grid_2x2;
          verb = '应用';
          break;
        case 'phone_key':
          stepIcon = CupertinoIcons.return_icon;
          verb = '按键';
          break;
        case 'phone_intent':
          stepIcon = CupertinoIcons.bolt;
          verb = '快捷';
          break;
        case 'phone_wait':
          stepIcon = CupertinoIcons.clock;
          verb = '等待';
          break;
        case 'phone_handoff':
          stepIcon = CupertinoIcons.person_crop_circle_badge_checkmark;
          verb = '接管';
          break;
        case 'phone_return_app':
          stepIcon = CupertinoIcons.arrow_uturn_left;
          verb = '返回';
          break;
        default:
          stepIcon = CupertinoIcons.device_phone_portrait;
          verb = '操控';
          break;
      }
    } else if (isTodo) {
      stepIcon = CupertinoIcons.checkmark_circle;
      verb = '待办';
    } else {
      final isRead = n == 'read' || n == 'read_file' || n.contains('read_file');
      final isDir = n == 'ls' || n == 'list_dir' || n == 'list_directory' || n == 'listdir';
      final isDel = n == 'delete' || n == 'delete_file' || n == 'remove_file' || n == 'rm';
      final isMcp = n.startsWith('mcp__') || n.startsWith('mcp.');
      stepIcon = isDel
          ? CupertinoIcons.trash
          : isEdit
              ? CupertinoIcons.pencil
              : isCmd
                  ? CupertinoIcons.chevron_left_slash_chevron_right
                  : isWeb
                      ? CupertinoIcons.globe
                      : isSubagent
                          ? CupertinoIcons.arrow_branch
                          : isRead
                              ? CupertinoIcons.doc_text
                              : isDir
                                  ? CupertinoIcons.folder
                                  : isMcp
                                      ? CupertinoIcons.cube_box
                                      : CupertinoIcons.search;
      verb = isDel
          ? '删除'
          : isWrite
              ? '写入'
              : (isEdit
                  ? '编辑'
                  : (isCmd
                      ? '执行'
                      : (isWeb
                          ? '联网'
                          : (isSubagent
                              ? '委派'
                              : (isRead
                                  ? '读取'
                                  : (isDir ? '目录' : (isMcp ? 'MCP' : '检索')))))));
    }
    _syncMemoizedLabels(step);
    final rawDisplayTitle = _memoDisplayTitle;
    final isFileTool = isEdit ||
        isWrite ||
        n == 'read' ||
        n == 'read_file' ||
        n.contains('read_file') ||
        n == 'delete' ||
        n == 'delete_file' ||
        n == 'remove_file';
    final isDirTool = n == 'ls' || n == 'list_dir' || n == 'list_directory' || n == 'listdir';
    // Only middle-shorten deep file/directory paths; preserve bash command prefixes and format URLs cleanly!
    final displayTitle = () {
      if ((isFileTool || isDirTool) && rawDisplayTitle.length > 28 && rawDisplayTitle.contains('/')) {
        final segs = rawDisplayTitle.split('/').where((s) => s.isNotEmpty).toList();
        if (segs.length >= 3) {
          final tail2 = '${segs[segs.length - 2]}/${segs.last}';
          if (tail2.length <= 26 && tail2.length < rawDisplayTitle.length - 3) {
            return '…/$tail2';
          }
          if (segs.last.length < rawDisplayTitle.length - 3) {
            return '…/${segs.last}';
          }
        }
      } else if (isWeb && (rawDisplayTitle.startsWith('http://') || rawDisplayTitle.startsWith('https://'))) {
        final uri = Uri.tryParse(rawDisplayTitle);
        if (uri != null && uri.host.isNotEmpty) {
          final segs = uri.pathSegments.where((s) => s.isNotEmpty).toList();
          if (segs.length >= 2) {
            return '${uri.host}/…/${segs.last}';
          }
          return segs.isEmpty ? uri.host : '${uri.host}/${segs.first}';
        }
      }
      return rawDisplayTitle;
    }();
    final summaryPill = _memoSummaryPill;
    final durLabel = step.durationMs != null
        ? (step.durationMs! < 1000
            ? '${step.durationMs}ms'
            : '${(step.durationMs! / 1000).toStringAsFixed(1)}s')
        : null;

    final quickFilePath = (isFileTool &&
            rawDisplayTitle.trim().isNotEmpty &&
            _looksLikeWorkspaceFilePath(rawDisplayTitle.trim()))
        ? parseFilePathAnchor(rawDisplayTitle.trim())
        : null;
    final ambientTier = resolveAmbientGlassTier(context);
    final isHighContrast = MediaQuery.maybeHighContrastOf(context) ?? false;
    final isSolidTier = ambientTier == GrassBagGlassTier.solid;
    final isFrostedTier = ambientTier == GrassBagGlassTier.frosted;
    final isSolidLike = isSolidTier || isHighContrast;
    final exitCode = isCmd ? _extractCodeExitCode(step, _detail) : null;

    final railColor = isRunning
        ? (t.isDark ? t.primaryHi : t.primary)
        : isErr
            ? t.err
            : isCancelled
                ? t.text3.withValues(alpha: t.isDark ? 0.45 : 0.36)
                : (isCmd
                    ? t.ok.withValues(alpha: t.isDark ? 0.42 : 0.34)
                    : t.ok.withValues(alpha: t.isDark ? 0.82 : 0.72));

    final collapsedBg = isRunning
        ? t.primary.withValues(alpha: t.isDark ? 0.08 : 0.05)
        : isErr
            ? t.err.withValues(alpha: t.isDark ? 0.085 : 0.045)
            : isCancelled
                ? t.fill1.withValues(alpha: t.fill1.a * (t.isDark ? 0.78 : 0.85))
                : isSolidTier
                    ? (t.isDark ? Color.lerp(t.cardSolid, Colors.white, 0.03)! : t.cardSolid)
                    : (t.isDark
                        ? Colors.white.withValues(alpha: isFrostedTier ? 0.062 : 0.040)
                        : Colors.white.withValues(alpha: isFrostedTier ? 0.86 : 0.70));

    final collapsedBorder = isHighContrast
        ? t.text.withValues(alpha: t.isDark ? 0.40 : 0.30)
        : isRunning
            ? t.primary.withValues(alpha: t.isDark ? 0.24 : 0.16)
            : isErr
                ? t.err.withValues(alpha: t.isDark ? 0.28 : 0.18)
                : isCancelled
                    ? (t.isDark ? Colors.white.withValues(alpha: 0.075) : t.sep.withValues(alpha: t.sep.a * 0.8))
                    : isSolidTier
                        ? (t.isDark ? Colors.white.withValues(alpha: 0.10) : t.sep)
                        : (t.isDark
                            ? Colors.white.withValues(alpha: 0.075)
                            : t.sep.withValues(alpha: t.sep.a * 0.65));

    final cardRadius = expanded ? 14.0 : 12.0;
    final outerBg = expanded ? t.codeBg : collapsedBg;
    final outerBorder = expanded
        ? (isSolidLike
            ? (isErr
                ? t.err.withValues(alpha: isHighContrast ? 0.60 : 0.44)
                : (isHighContrast
                    ? t.text.withValues(alpha: t.isDark ? 0.42 : 0.32)
                    : (t.isDark ? Colors.white.withValues(alpha: 0.11) : t.sep)))
            : (isErr
                ? t.err.withValues(alpha: t.isDark ? 0.30 : 0.22)
                : (t.isDark
                    ? Colors.white.withValues(alpha: 0.075)
                    : const Color(0x140E1E32))))
        : collapsedBorder;

    final hairlineColor = t.isDark
        ? Colors.white.withValues(alpha: 0.07)
        : t.sep.withValues(alpha: t.sep.a * 0.78);

    final Widget? durWidget = isRunning
        ? _LiveElapsedClock(
            startedAtMs: _startedMsForTool(step.callId),
            minTenths: 5,
            style: TextStyle(
              fontFamily: isCmd ? 'monospace' : null,
              fontSize: 10.5,
              fontWeight: FontWeight.w500,
              fontFeatures: const [FontFeature.tabularFigures()],
              color: t.isDark ? t.primaryHi : t.primary,
            ),
          )
        : (durLabel != null
            ? Text(
                durLabel,
                style: TextStyle(
                  fontFamily: isCmd ? 'monospace' : null,
                  fontSize: 10.5,
                  fontFeatures: const [FontFeature.tabularFigures()],
                  color: isErr ? t.err.withValues(alpha: 0.80) : t.text3,
                ),
              )
            : null);

    final Widget? statusBadge = isCancelled
        ? GrassBagFresnelGlassSurface(
            isPill: true,
            innerWell: true,
            tintColor: t.fill2,
            padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
            child: Text(
              '已中断',
              style: TextStyle(
                fontSize: 10.2,
                fontWeight: FontWeight.w600,
                color: t.text3,
              ),
            ),
          )
        : (isErr
            ? GrassBagFresnelGlassSurface(
                isPill: true,
                innerWell: true,
                tintColor: t.errSoft,
                padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      '失败',
                      style: TextStyle(
                        fontSize: 10.2,
                        fontWeight: FontWeight.w600,
                        color: t.err,
                      ),
                    ),
                    if (isCmd && exitCode != null && exitCode != 0) ...[
                      Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 4),
                        child: Text(
                          '·',
                          style: TextStyle(
                            fontSize: 10.0,
                            fontWeight: FontWeight.w700,
                            color: t.err.withValues(alpha: 0.55),
                          ),
                        ),
                      ),
                      Text(
                        'exit $exitCode',
                        style: TextStyle(
                          fontFamily: 'monospace',
                          fontSize: 10.0,
                          fontWeight: FontWeight.w600,
                          fontFeatures: const [FontFeature.tabularFigures()],
                          color: t.err,
                        ),
                      ),
                    ],
                  ],
                ),
              )
            : null);

    void openQuickDiffForFile() {
      if (quickFilePath == null) return;
      GrassBagHaptics.selection();
      final hasWsDiff = ref.read(appProvider).workspaceDiffs.any(
            (d) =>
                d.path == quickFilePath.path ||
                quickFilePath.path.endsWith('/${d.path}') ||
                d.path.endsWith('/${quickFilePath.path}'),
          );
      if (hasWsDiff) {
        showDiffSheet(context, quickFilePath.path);
      } else {
        showWorkspaceFilePreviewSheet(
          context,
          path: quickFilePath.path,
          initialLine: quickFilePath.startLine,
          highlightEndLine: quickFilePath.endLine,
        );
      }
    }

    final Widget? summaryBadge = (isCmd &&
            summaryPill.isNotEmpty &&
            !isErr &&
            !isCancelled &&
            !expanded &&
            !_isRedundantExitSummary(summaryPill, isErr: false))
        ? ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 104),
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 6.5, vertical: 2),
              decoration: BoxDecoration(
                color: t.fill1,
                borderRadius: BorderRadius.circular(99),
              ),
              child: Text(
                summaryPill,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontFamily: 'monospace',
                  fontSize: 10.2,
                  fontWeight: FontWeight.w600,
                  fontFeatures: const [FontFeature.tabularFigures()],
                  color: t.text2,
                ),
              ),
            ),
          )
        : null;

    void copyText(String text, {bool isCommand = false}) {
      Clipboard.setData(ClipboardData(text: text));
      setState(() {
        if (isCommand) {
          _copiedCmd = true;
        } else {
          _copied = true;
        }
      });
      Future<void>.delayed(const Duration(milliseconds: 1400), () {
        if (!mounted) return;
        setState(() {
          if (isCommand) {
            _copiedCmd = false;
          } else {
            _copied = false;
          }
        });
      });
    }

    Widget buildUnifiedCard({required Widget header, required Widget expandedBody}) {
      final surface = Container(
        margin: const EdgeInsets.symmetric(vertical: 5.0),
        decoration: ShapeDecoration(
          color: outerBg,
          shape: RoundedSuperellipseBorder(
            borderRadius: BorderRadius.circular(cardRadius),
            side: BorderSide(
              color: outerBorder,
              width: isHighContrast ? 0.85 : (expanded ? 0.55 : 0.55),
            ),
          ),
        ),
        child: ClipRSuperellipse(
          borderRadius: BorderRadius.circular(cardRadius),
          child: Stack(
            children: [
              // Subtle semantic left rail (zero neon boxShadow; kept clean/transparent on code exec
              // cards so status glyph & stderr bar never collide with a duplicate edge rail).
              Positioned(
                left: expanded ? 0 : 4.5,
                top: expanded ? 0 : 7.0,
                bottom: expanded ? 0 : 7.0,
                width: (isCmd || expanded) ? 0.0 : 2.0,
                child: DecoratedBox(
                  key: ValueKey('tool-rail-${step.callId}'),
                  decoration: BoxDecoration(
                    color: (isCmd || expanded) ? Colors.transparent : railColor,
                    borderRadius: BorderRadius.circular(99),
                  ),
                ),
              ),
              Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  header,
                  expandedBody,
                ],
              ),
            ],
          ),
        ),
      );
      if (!expanded || isSolidLike) return surface;
      return CustomPaint(
        foregroundPainter: GrassBagFresnelRimPainter(
          isDark: t.isDark,
          borderRadius: cardRadius,
          innerWell: true,
          frosted: isFrostedTier,
          paintTopSheen: true,
          strokeWidth: 0.72,
          accent: isErr ? t.err : t.primaryHi,
        ),
        child: surface,
      );
    }

    Widget buildStatusGlyph({double dotSize = 6.5}) {
      if (isRunning) {
        return GrassBagActivityIndicator(
          radius: 5.5,
          color: t.isDark ? t.primaryHi : t.primary,
        );
      }
      if (isErr) {
        return Container(
          width: dotSize,
          height: dotSize,
          decoration: BoxDecoration(color: t.err, shape: BoxShape.circle),
        );
      }
      if (isCancelled) {
        return Container(
          width: dotSize - 0.5,
          height: dotSize - 0.5,
          decoration: BoxDecoration(
            color: t.text3.withValues(alpha: 0.65),
            shape: BoxShape.circle,
          ),
        );
      }
      return Icon(
        CupertinoIcons.checkmark_alt,
        size: 12.5,
        color: t.ok.withValues(alpha: t.isDark ? 0.90 : 0.82),
      );
    }

    final argsMap = _detail?['args'] is Map ? _detail!['args'] as Map : const {};
    final cmdTextForHeader = (argsMap['command'] ??
            argsMap['cmd'] ??
            argsMap['code'] ??
            argsMap['script'] ??
            argsMap['source'])
        ?.toString()
        .trim() ??
        '';
    final effectiveCmdCopy = cmdTextForHeader.isNotEmpty ? cmdTextForHeader : rawDisplayTitle.trim();
    final cwdRaw = (argsMap['cwd'] ??
            argsMap['workdir'] ??
            argsMap['working_dir'] ??
            argsMap['workingDirectory'] ??
            _detail?['cwd'])
        ?.toString()
        .trim() ??
        '';
    final shortCwd = _shortCwdPath(cwdRaw);

    final Widget headerWidget = SelectionContainer.disabled(
      child: GrassBagGlassLongPressTrigger(
        tier: ambientTier,
        anticipationBorderRadius: cardRadius,
        menuBuilder: (_) => GrassBagLongPressMenuSpec(
          headerTitle: '$verb · ${displayTitle.isNotEmpty ? displayTitle : step.name}',
          menuWidth: 236.0,
          items: [
            GrassBagContextMenuItem(
              label: expanded ? '收起步骤详情' : '展开步骤详情',
              icon: expanded ? CupertinoIcons.chevron_up : CupertinoIcons.chevron_down,
              onTap: () {
                widget.onToggleExpand();
                if (!expanded) _ensureLoaded();
              },
            ),
            if (quickFilePath != null)
              GrassBagContextMenuItem(
                label: isEdit ? '查看文件 Diff' : '预览文件',
                icon: CupertinoIcons.doc_text_search,
                accentColor: t.primary,
                onTap: () {
                  final hasWsDiff = isEdit &&
                      ref.read(appProvider).workspaceDiffs.any(
                            (d) =>
                                d.path == quickFilePath.path ||
                                quickFilePath.path.endsWith('/${d.path}') ||
                                d.path.endsWith('/${quickFilePath.path}'),
                          );
                  if (hasWsDiff) {
                    showDiffSheet(context, quickFilePath.path);
                  } else {
                    showWorkspaceFilePreviewSheet(
                      context,
                      path: quickFilePath.path,
                      initialLine: quickFilePath.startLine,
                      highlightEndLine: quickFilePath.endLine,
                    );
                  }
                },
              ),
            if (isCmd)
              GrassBagContextMenuItem(
                label: '打开终端',
                icon: CupertinoIcons.chevron_left_slash_chevron_right,
                onTap: widget.onOpenTerminal,
              ),
            if (effectiveCmdCopy.isNotEmpty)
              GrassBagContextMenuItem(
                label: isCmd
                    ? '复制命令'
                    : (isFileTool ? '复制文件路径' : '复制步骤标题'),
                icon: CupertinoIcons.doc_on_doc,
                dividerBefore: true,
                onTap: () {
                  Clipboard.setData(ClipboardData(text: effectiveCmdCopy));
                  ref.read(appProvider.notifier).showToast('已复制', tone: ToastTone.ok);
                },
              ),
          ],
        ),
        child: GrassBagSpringTap(
          key: _headerKey,
          pressedScale: expanded ? 1.0 : 0.988,
          enablePointerGlow: false,
          haptic: true,
          minHitHeight: isCmd ? null : 34,
          onTap: () {
            if (expanded) {
              _collapseWithViewportAnchor(
                context: context,
                headerKey: _headerKey,
                isStreamingTurn: widget.isStreaming,
                onCollapse: widget.onToggleExpand,
              );
            } else {
              widget.onToggleExpand();
              _ensureLoaded();
              _dispatchThinkingViewportAction(
                context,
                action: ThinkingViewportAction.ensureExpandedVisible,
                anchorKey: _rowContainerKey,
                isStreamingTurn: widget.isStreaming,
              );
            }
          },
          child: () {
            // === Specialized sleek terminal header for code execution tools ===
            if (isCmd && codeMeta != null) {
              final langDot = _codeLangAccentColor(codeMeta.label, t);
              if (expanded) {
                return Container(
                  padding: const EdgeInsets.fromLTRB(12, 7.5, 8, 7.5),
                  decoration: BoxDecoration(
                    color: t.codeBar,
                    border: Border(
                      bottom: BorderSide(color: hairlineColor, width: 0.5),
                    ),
                  ),
                  child: Row(
                    children: [
                      SizedBox(
                        width: 15,
                        height: 15,
                        child: Center(child: buildStatusGlyph(dotSize: 6.5)),
                      ),
                      const SizedBox(width: 7),
                      Text(
                        codeMeta.label,
                        style: TextStyle(
                          fontFamily: 'monospace',
                          fontSize: 11.4,
                          fontWeight: FontWeight.w600,
                          color: t.isDark
                              ? Color.lerp(const Color(0xFFD6E0EE), langDot, 0.28)!
                              : Color.lerp(t.text, langDot, 0.24)!,
                        ),
                      ),
                      if (shortCwd.isNotEmpty) ...[
                        Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 5.5),
                          child: Text(
                            '·',
                            style: TextStyle(fontSize: 11, color: t.text3),
                          ),
                        ),
                        Expanded(
                          child: Text(
                            shortCwd,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontFamily: 'monospace',
                              fontSize: 10.8,
                              color: t.text3,
                            ),
                          ),
                        ),
                      ] else
                        const Spacer(),
                      if (statusBadge != null) ...[
                        const SizedBox(width: 6),
                        statusBadge,
                      ],
                      if (durWidget != null) ...[
                        const SizedBox(width: 7),
                        durWidget,
                      ],
                      if (effectiveCmdCopy.isNotEmpty) ...[
                        const SizedBox(width: 4),
                        Semantics(
                          button: true,
                          label: codeMeta.isShell ? '复制命令' : '复制代码',
                          child: GrassBagSpringTap(
                            haptic: true,
                            enablePointerGlow: false,
                            onTap: () => copyText(effectiveCmdCopy, isCommand: true),
                            child: Padding(
                              padding: const EdgeInsets.all(5),
                              child: GrassBagCopyMorphIcon(
                                copied: _copiedCmd,
                                color: t.text3,
                                copiedColor: t.isDark ? const Color(0xFF34D399) : t.ok,
                                size: 12.5,
                              ),
                            ),
                          ),
                        ),
                      ],
                      const SizedBox(width: 2),
                      Padding(
                        padding: const EdgeInsets.only(right: 2),
                        child: AnimatedRotation(
                          turns: 0.5,
                          duration: GrassBagMotion.duration(
                            context,
                            GrassBagMotion.disclosureDuration,
                          ),
                          curve: Curves.easeOutCubic,
                          child: Icon(
                            CupertinoIcons.chevron_down,
                            size: 11.5,
                            color: t.text3,
                          ),
                        ),
                      ),
                    ],
                  ),
                );
              }

              // Collapsed code execution single-line capsule row
              final isRedundantTitle = displayTitle.trim().isEmpty ||
                  displayTitle.trim() == _humanizeToolName(step.name).trim() ||
                  displayTitle.trim().toLowerCase() == step.name.trim().toLowerCase();
              final shownCmd = isRedundantTitle
                  ? (isRunning ? '准备执行…' : codeMeta.label)
                  : _firstLineCommandPreview(displayTitle);
              final searchScope = GrassBagChatSearchScope.maybeOf(context);
              final searchQ = searchScope?.query.trim() ?? '';
              final isActiveTurn = searchScope?.activeTurnId != null &&
                  widget.turnId != null &&
                  searchScope!.activeTurnId == widget.turnId;
              final cmdStyle = TextStyle(
                fontFamily: 'monospace',
                fontSize: 12.2,
                fontWeight: FontWeight.w500,
                height: 1.25,
                color: isErr
                    ? t.err
                    : (isCancelled
                        ? t.text2
                        : (isRedundantTitle && isRunning ? t.text3 : t.text)),
              );
              final showErrHint = isErr &&
                  step.summary.trim().isNotEmpty &&
                  !_isRedundantExitSummary(
                    _memoSummaryPill.isNotEmpty ? _memoSummaryPill : step.summary,
                    isErr: true,
                  );

              return Padding(
                padding: const EdgeInsets.fromLTRB(12, 8.5, 9.5, 8.5),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Row(
                      children: [
                        SizedBox(
                          width: 15,
                          height: 15,
                          child: Center(child: buildStatusGlyph(dotSize: 6.5)),
                        ),
                        const SizedBox(width: 7),
                        if (codeMeta.isShell)
                          Text(
                            '\$',
                            style: TextStyle(
                              fontFamily: 'monospace',
                              fontSize: 11.8,
                              fontWeight: FontWeight.w400,
                              color: isErr
                                  ? t.err.withValues(alpha: 0.58)
                                  : t.text3.withValues(alpha: 0.50),
                            ),
                          )
                        else
                          Text(
                            codeMeta.label == 'python' ? 'py' : codeMeta.label,
                            style: TextStyle(
                              fontFamily: 'monospace',
                              fontSize: 10.6,
                              fontWeight: FontWeight.w600,
                              color: isErr
                                  ? t.err.withValues(alpha: 0.80)
                                  : langDot.withValues(alpha: t.isDark ? 0.90 : 0.86),
                            ),
                          ),
                        const SizedBox(width: 5.5),
                        Expanded(
                          child: searchQ.isEmpty
                              ? Text(
                                  shownCmd,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: cmdStyle,
                                )
                              : Text.rich(
                                  TextSpan(
                                    style: cmdStyle,
                                    children: _buildHighlightedTextSpans(
                                      shownCmd,
                                      searchQ,
                                      t,
                                      isActiveTurn: isActiveTurn,
                                      baseStyle: cmdStyle,
                                    ),
                                  ),
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                ),
                        ),
                        if (summaryBadge != null) ...[
                          const SizedBox(width: 6),
                          summaryBadge,
                        ],
                        if (statusBadge != null) ...[
                          const SizedBox(width: 6),
                          statusBadge,
                        ],
                        if (durWidget != null) ...[
                          const SizedBox(width: 7),
                          durWidget,
                        ],
                        const SizedBox(width: 4.5),
                        Icon(
                          CupertinoIcons.chevron_down,
                          size: 11.5,
                          color: t.text3.withValues(alpha: 0.78),
                        ),
                      ],
                    ),
                    if (showErrHint)
                      Padding(
                        padding: const EdgeInsets.only(left: 22, top: 4),
                        child: Text(
                          _firstLineCommandPreview(
                            _memoSummaryPill.isNotEmpty ? _memoSummaryPill : step.summary,
                          ),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontFamily: 'monospace',
                            fontSize: 11.2,
                            height: 1.32,
                            color: t.err.withValues(alpha: 0.88),
                          ),
                        ),
                      ),
                    if (step.images.isNotEmpty)
                      Padding(
                        padding: const EdgeInsets.only(left: 22, top: 6, bottom: 1),
                        child: _ToolResultImageStrip(
                          images: step.images,
                          toolTitle: _humanizeToolName(step.name),
                        ),
                      ),
                  ],
                ),
              );
            }

            // === V2 Ultra-Compact 26px Precision Micro-Index Row (13px bespoke icon + 4-tier ink) ===
            final isRedundantTitle = displayTitle.trim().isEmpty ||
                displayTitle.trim() == _humanizeToolName(step.name).trim() ||
                displayTitle.trim().toLowerCase() == step.name.trim().toLowerCase();
            var shownTitle = isRedundantTitle
                ? (isRunning ? '准备参数…' : _humanizeToolName(step.name))
                : ((isFileTool || isDirTool || isWeb)
                    ? compactTimelineFileTarget(rawDisplayTitle)
                    : displayTitle);
            if (verb == 'MCP' && shownTitle.startsWith('MCP · ')) {
              shownTitle = shownTitle.substring('MCP · '.length);
            }
            final searchScope = GrassBagChatSearchScope.maybeOf(context);
            final searchQ = searchScope?.query.trim() ?? '';
            final isActiveTurn = searchScope?.activeTurnId != null &&
                widget.turnId != null &&
                searchScope!.activeTurnId == widget.turnId;
            final isMonoTarget = !isRedundantTitle &&
                (isFileTool ||
                    isDirTool ||
                    n.contains('grep') ||
                    n.contains('glob') ||
                    n.contains('search'));
            final titleStyle = TextStyle(
              fontFamily: isMonoTarget ? 'monospace' : null,
              fontSize: isMonoTarget ? 12.0 : 12.3,
              height: 1.26,
              fontWeight: FontWeight.w500,
              color: isErr
                  ? t.err
                  : (isRedundantTitle && isRunning ? ink.metaQuiet : ink.primaryAction),
            );
            final iconColor = isRunning
                ? ink.accent
                : isErr
                    ? t.err
                    : isCancelled
                        ? ink.metaQuiet
                        : (isEdit || isWrite)
                            ? ink.accent.withValues(alpha: t.isDark ? 0.88 : 0.84)
                            : (expanded ? ink.primaryAction : ink.iconQuiet);
            final showInlineDiffDelta =
                !expanded && !isErr && !isCancelled && isEdit && ThinkingDiffDeltaText.matches(summaryPill);
            final compactMeta = (!expanded && !isErr && !isCancelled && !showInlineDiffDelta)
                ? formatCompactStepMeta(summaryPill)
                : '';
            final quietMetaParts = <String>[
              if (compactMeta.isNotEmpty) compactMeta,
              if (!isRunning && durLabel != null) durLabel,
            ];

            return Padding(
              padding: const EdgeInsets.symmetric(vertical: 6.0),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Row(
                    children: [
                      if (isRunning)
                        SizedBox(
                          width: 14,
                          height: 16,
                          child: Stack(
                            alignment: Alignment.center,
                            children: [
                              SizedBox(
                                width: 0,
                                height: 0,
                                child: DecoratedBox(
                                  key: ValueKey('tool-rail-${step.callId}'),
                                  decoration: BoxDecoration(
                                    color: iconColor,
                                    shape: BoxShape.circle,
                                  ),
                                ),
                              ),
                              _BreathingStatusDot(size: 13, color: iconColor),
                            ],
                          ),
                        )
                      else
                        ThinkingStepIconNode(
                          railKey: ValueKey('tool-rail-${step.callId}'),
                          icon: stepIcon,
                          color: iconColor,
                          size: 13.0,
                        ),
                      const SizedBox(width: 7.5),
                      Text(
                        verb,
                        style: TextStyle(
                          fontSize: 12.2,
                          height: 1.26,
                          fontWeight: FontWeight.w500,
                          color: isErr ? t.err : ink.thoughtProse,
                        ),
                      ),
                      const SizedBox(width: 6.0),
                      Expanded(
                        child: searchQ.isEmpty
                            ? Text(
                                shownTitle,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: titleStyle,
                              )
                            : Text.rich(
                                TextSpan(
                                  style: titleStyle,
                                  children: _buildHighlightedTextSpans(
                                    shownTitle,
                                    searchQ,
                                    t,
                                    isActiveTurn: isActiveTurn,
                                    baseStyle: titleStyle,
                                  ),
                                ),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                              ),
                      ),
                      if (showInlineDiffDelta) ...[
                        const SizedBox(width: 6),
                        if (quickFilePath != null)
                          GestureDetector(
                            key: ValueKey('tool-quick-diff-${quickFilePath.path}'),
                            behavior: HitTestBehavior.opaque,
                            onTap: openQuickDiffForFile,
                            child: Padding(
                              padding: const EdgeInsets.symmetric(horizontal: 2, vertical: 1),
                              child: ThinkingDiffDeltaText(
                                summary: summaryPill,
                                palette: ink,
                              ),
                            ),
                          )
                        else
                          ThinkingDiffDeltaText(
                            summary: summaryPill,
                            palette: ink,
                          ),
                      ] else if (quickFilePath != null && !expanded && !isErr && isEdit) ...[
                        const SizedBox(width: 6),
                        GestureDetector(
                          key: ValueKey('tool-quick-diff-${quickFilePath.path}'),
                          behavior: HitTestBehavior.opaque,
                          onTap: openQuickDiffForFile,
                          child: Padding(
                            padding: const EdgeInsets.symmetric(horizontal: 2, vertical: 1),
                            child: Text(
                              'Diff',
                              style: TextStyle(
                                fontFamily: 'monospace',
                                fontSize: 10.6,
                                fontWeight: FontWeight.w600,
                                color: ink.accent.withValues(alpha: 0.85),
                              ),
                            ),
                          ),
                        ),
                      ],
                      if (isErr) ...[
                        const SizedBox(width: 6),
                        Text(
                          '失败',
                          style: TextStyle(
                            fontSize: 10.6,
                            fontWeight: FontWeight.w600,
                            color: t.err,
                          ),
                        ),
                      ] else if (isCancelled) ...[
                        const SizedBox(width: 6),
                        Text(
                          '已中断',
                          style: TextStyle(
                            fontSize: 10.6,
                            fontWeight: FontWeight.w500,
                            color: ink.metaQuiet,
                          ),
                        ),
                      ],
                      if (isRunning) ...[
                        const SizedBox(width: 6),
                        _LiveElapsedClock(
                          startedAtMs: _startedMsForTool(step.callId),
                          minTenths: 5,
                          style: TextStyle(
                            fontFamily: 'monospace',
                            fontSize: 10.4,
                            fontWeight: FontWeight.w500,
                            fontFeatures: const [FontFeature.tabularFigures()],
                            color: ink.accent,
                          ),
                        ),
                      ] else if (quietMetaParts.isNotEmpty) ...[
                        if (showInlineDiffDelta) ...[
                          const SizedBox(width: 4),
                          Text(
                            '·',
                            style: TextStyle(
                              fontFamily: 'monospace',
                              fontSize: 10.4,
                              color: ink.metaQuiet.withValues(alpha: ink.metaQuiet.a * 0.72),
                            ),
                          ),
                          const SizedBox(width: 4),
                        ] else
                          const SizedBox(width: 6),
                        Text(
                          quietMetaParts.join(' · '),
                          style: TextStyle(
                            fontFamily: 'monospace',
                            fontSize: 10.8,
                            fontFeatures: const [FontFeature.tabularFigures()],
                            color: isErr ? t.err.withValues(alpha: 0.78) : ink.metaQuiet,
                          ),
                        ),
                      ],
                      const SizedBox(width: 5.5),
                      AnimatedRotation(
                        turns: expanded ? 0.25 : 0.0,
                        duration: GrassBagMotion.duration(
                          context,
                          GrassBagMotion.disclosureDuration,
                        ),
                        curve: Curves.easeOutCubic,
                        child: Icon(
                          CupertinoIcons.chevron_right,
                          size: 10.5,
                          color: expanded ? ink.thoughtProse : ink.chevronQuiet,
                        ),
                      ),
                    ],
                  ),
                  GrassBagSmoothDisclosure(
                    expanded: isErr && !expanded && step.summary.isNotEmpty,
                    child: Padding(
                      padding: const EdgeInsets.only(left: 21, top: 3),
                      child: Text(
                        _memoSummaryPill.isNotEmpty ? _memoSummaryPill : step.summary,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontFamily: 'monospace',
                          fontSize: 11.0,
                          height: 1.38,
                          color: t.err,
                        ),
                      ),
                    ),
                  ),
                  if (step.images.isNotEmpty)
                    Padding(
                      padding: const EdgeInsets.only(left: 21, top: 5, bottom: 2),
                      child: _ToolResultImageStrip(
                        images: step.images,
                        toolTitle: _humanizeToolName(step.name),
                      ),
                    ),
                  _InlineSubagentLivePeekRow(step: step),
                ],
              ),
            );
          }(),
        ),
      ),
    );

    final Widget expandedDisclosure = _SmoothDisclosure(
      expanded: expanded,
      builder: () {
        final rawArgs = (_detail?['argsText']?.toString() ?? '').trim();
        final rawOut = (_detail?['outputText']?.toString() ?? '').trim();
        final rawStdout = (_detail?['stdout']?.toString() ?? '').trim();
        final rawStderr = (_detail?['stderr']?.toString() ?? '').trim();
        final mutedInk = t.isDark ? const Color(0xFF94A3B8) : t.text3;
        final linkSky = t.isDark ? const Color(0xFF7DD3FC) : t.primary;
        final linkBlue = t.isDark ? const Color(0xFF60A5FA) : t.primary;
        final linkViolet = t.isDark ? const Color(0xFFC4B5FD) : t.dusk;
        final okInk = t.isDark ? const Color(0xFF34D399) : t.ok;
        final errInk = t.isDark ? const Color(0xFFFCA5A5) : const Color(0xFF9F2220);
        final subtleActionInk = t.isDark ? const Color(0xFFCBD5E1) : t.text2;

        // === Specialized precision terminal body for code execution tools ===
        if (isCmd && codeMeta != null) {
          final commandBody = cmdTextForHeader.isNotEmpty
              ? cmdTextForHeader
              : (rawDisplayTitle.isNotEmpty ? rawDisplayTitle : '');

          String stdoutText = '';
          String stderrText = '';
          if (rawStderr.isNotEmpty) {
            stderrText = rawStderr;
            stdoutText = rawStdout.isNotEmpty ? rawStdout : (rawOut != rawStderr ? rawOut : '');
          } else if (rawStdout.isNotEmpty) {
            if (isErr) {
              stderrText = rawStdout;
            } else {
              stdoutText = rawStdout;
            }
          } else if (rawOut.isNotEmpty) {
            if (isErr) {
              stderrText = rawOut;
            } else {
              stdoutText = rawOut;
            }
          } else if (step.summary.trim().isNotEmpty &&
              !_isRedundantExitSummary(step.summary, isErr: isErr)) {
            final formatted = _formattedSummaryFor(step.summary);
            if (isErr) {
              stderrText = formatted;
            } else {
              stdoutText = formatted;
            }
          }

          final hasAnyOutput = stdoutText.isNotEmpty || stderrText.isNotEmpty;
          final combinedOutput = [
            if (stdoutText.isNotEmpty) stdoutText,
            if (stderrText.isNotEmpty) stderrText,
          ].join('\n');
          final detectedDevServers = hasAnyOutput
              ? extractLocalDevServerTargets(combinedOutput)
              : const <LocalDevServerTarget>[];

          final searchScope = GrassBagChatSearchScope.maybeOf(context);
          final searchQ = searchScope?.query.trim() ?? '';
          final isActiveTurn = searchScope?.activeTurnId != null &&
              widget.turnId != null &&
              searchScope!.activeTurnId == widget.turnId;

          final stdoutBg = t.isDark
              ? Color.lerp(t.codeBg, Colors.black, 0.16)!
              : Color.lerp(t.codeBg, t.text, 0.024)!;
          final stderrBg = t.err.withValues(alpha: t.isDark ? 0.072 : 0.042);

          Widget buildOutputSection({
            required String label,
            required String rawText,
            required bool isErrorSection,
            required bool isExpandedSection,
            required VoidCallback onExpandSection,
            required VoidCallback onCollapseSection,
            required Color bgColor,
          }) {
            final clean = _stripAnsiEscapes(rawText);
            final lines = clean.split('\n');
            final totalLines = lines.length;
            const previewCap = 12;
            final isLongOut = totalLines > previewCap || clean.length > 1400;
            final clipped = isLongOut && !isExpandedSection;
            final displayed = clipped
                ? _clipInlinePreview(clean, maxLines: previewCap, maxChars: 1400).text
                : clean;
            final trimmed = clean.trim();
            final looksJson = !isErrorSection &&
                !clipped &&
                searchQ.isEmpty &&
                clean.length <= 16000 &&
                ((trimmed.startsWith('{') && trimmed.endsWith('}')) ||
                    (trimmed.startsWith('[') && trimmed.endsWith(']')));
            final jsonSpan = looksJson ? _highlightCodeSpan(clean, 'json', isDark: t.isDark) : null;
            final outStyle = TextStyle(
              fontFamily: 'monospace',
              fontSize: 12.2,
              height: 1.50,
              fontFeatures: const [FontFeature.tabularFigures()],
              color: isErrorSection ? errInk : t.codeFg,
            );
            final textWidget = jsonSpan != null
                ? Text.rich(jsonSpan, style: outStyle)
                : (searchQ.isNotEmpty
                    ? Text.rich(
                        TextSpan(
                          style: outStyle,
                          children: _buildHighlightedTextSpans(
                            displayed,
                            searchQ,
                            t,
                            isActiveTurn: isActiveTurn,
                            baseStyle: outStyle,
                          ),
                        ),
                      )
                    : Text(displayed, style: outStyle));

            final inner = Padding(
              padding: EdgeInsets.fromLTRB(isErrorSection ? 16 : 13, 8, 13, clipped ? 28 : 10),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  SelectionContainer.disabled(
                    child: Padding(
                      padding: const EdgeInsets.only(bottom: 5),
                      child: Row(
                        children: [
                          Text(
                            label,
                            style: TextStyle(
                              fontSize: 10.4,
                              fontWeight: FontWeight.w600,
                              letterSpacing: 0.2,
                              color: isErrorSection ? errInk.withValues(alpha: 0.90) : mutedInk,
                            ),
                          ),
                          const Spacer(),
                          if (totalLines > 1)
                            Text(
                              '$totalLines 行',
                              style: TextStyle(
                                fontFamily: 'monospace',
                                fontSize: 10.0,
                                fontFeatures: const [FontFeature.tabularFigures()],
                                color: isErrorSection
                                    ? errInk.withValues(alpha: 0.72)
                                    : mutedInk.withValues(alpha: 0.85),
                              ),
                            ),
                        ],
                      ),
                    ),
                  ),
                  GrassBagSelectableScope(
                    onSelectionChanged: (c) => _selectedPlainText = c?.plainText ?? '',
                    contextMenuBuilder: _quoteContextMenuBuilder(),
                    child: isExpandedSection && isLongOut
                        ? ConstrainedBox(
                            constraints: const BoxConstraints(maxHeight: 340),
                            child: SingleChildScrollView(
                              physics: const ClampingScrollPhysics(),
                              child: textWidget,
                            ),
                          )
                        : textWidget,
                  ),
                  if (isExpandedSection && isLongOut)
                    SelectionContainer.disabled(
                      child: Align(
                        alignment: Alignment.centerRight,
                        child: GrassBagSpringTap(
                          haptic: true,
                          enablePointerGlow: false,
                          onTap: onCollapseSection,
                          child: Padding(
                            padding: const EdgeInsets.only(top: 6),
                            child: Text(
                              '收起部分输出',
                              style: TextStyle(
                                fontSize: 10.8,
                                fontWeight: FontWeight.w600,
                                color: linkBlue,
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                ],
              ),
            );

            return Container(
              decoration: BoxDecoration(
                color: bgColor,
                border: Border(
                  top: BorderSide(color: hairlineColor, width: 0.5),
                ),
              ),
              child: Stack(
                children: [
                  if (isErrorSection)
                    Positioned(
                      left: 6.5,
                      top: 10,
                      bottom: 10,
                      width: 2.5,
                      child: DecoratedBox(
                        decoration: BoxDecoration(
                          color: t.err.withValues(alpha: t.isDark ? 0.88 : 0.78),
                          borderRadius: BorderRadius.circular(99),
                        ),
                      ),
                    ),
                  inner,
                  if (clipped) ...[
                    Positioned(
                      left: 0,
                      right: 0,
                      bottom: 0,
                      height: 58,
                      child: IgnorePointer(
                        child: DecoratedBox(
                          decoration: BoxDecoration(
                            gradient: LinearGradient(
                              begin: Alignment.topCenter,
                              end: Alignment.bottomCenter,
                              stops: const [0.0, 0.52, 1.0],
                              colors: [
                                bgColor.withValues(alpha: 0.0),
                                bgColor.withValues(alpha: 0.82),
                                bgColor,
                              ],
                            ),
                          ),
                        ),
                      ),
                    ),
                    Positioned(
                      left: 12,
                      right: 12,
                      bottom: 8,
                      child: Center(
                        child: SelectionContainer.disabled(
                          child: GrassBagSpringTap(
                            haptic: true,
                            pressedScale: 0.97,
                            enablePointerGlow: false,
                            onTap: onExpandSection,
                            child: GrassBagFresnelGlassSurface(
                              isPill: true,
                              innerWell: false,
                              tintColor: t.isDark
                                  ? Color.lerp(t.codeBar, Colors.white, 0.08)!
                                      .withValues(alpha: 0.92)
                                  : Colors.white.withValues(alpha: 0.92),
                              padding: const EdgeInsets.symmetric(horizontal: 11.5, vertical: 4.5),
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Icon(
                                    CupertinoIcons.chevron_down,
                                    size: 10.5,
                                    color: t.isDark ? t.primaryHi : t.primary,
                                  ),
                                  const SizedBox(width: 4.5),
                                  Text(
                                    '展开全部 $totalLines 行',
                                    style: TextStyle(
                                      fontSize: 11.0,
                                      fontWeight: FontWeight.w600,
                                      fontFeatures: const [FontFeature.tabularFigures()],
                                      color: t.text,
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
                ],
              ),
            );
          }

          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              // Command / code area
              if (commandBody.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.fromLTRB(13, 10.5, 13, 10.5),
                  child: codeMeta.isShell
                      ? Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            SelectionContainer.disabled(
                              child: Padding(
                                padding: const EdgeInsets.only(right: 7),
                                child: Text(
                                  '\$',
                                  style: TextStyle(
                                    fontFamily: 'monospace',
                                    fontSize: 12.6,
                                    height: 1.50,
                                    fontWeight: FontWeight.w500,
                                    color: t.text3.withValues(alpha: 0.56),
                                  ),
                                ),
                              ),
                            ),
                            Expanded(
                              child: GrassBagSelectableScope(
                                onSelectionChanged: (c) => _selectedPlainText = c?.plainText ?? '',
                                contextMenuBuilder: _quoteContextMenuBuilder(),
                                child: Text.rich(
                                  _highlightCodeSpan(commandBody, 'bash', isDark: t.isDark),
                                  style: TextStyle(
                                    fontFamily: 'monospace',
                                    fontSize: 12.6,
                                    height: 1.50,
                                    fontFeatures: const [FontFeature.tabularFigures()],
                                    color: t.codeFg,
                                  ),
                                ),
                              ),
                            ),
                          ],
                        )
                      : SingleChildScrollView(
                          scrollDirection: Axis.horizontal,
                          physics: const ClampingScrollPhysics(),
                          child: GrassBagSelectableScope(
                            onSelectionChanged: (c) => _selectedPlainText = c?.plainText ?? '',
                            contextMenuBuilder: _quoteContextMenuBuilder(),
                            child: Text.rich(
                              _highlightCodeSpan(commandBody, codeMeta.label, isDark: t.isDark),
                              style: TextStyle(
                                fontFamily: 'monospace',
                                fontSize: 12.4,
                                height: 1.50,
                                fontFeatures: const [FontFeature.tabularFigures()],
                                color: t.codeFg,
                              ),
                            ),
                          ),
                        ),
                ),

              // Loading / running placeholder (only while still loading or actively running with no output)
              if (_loading && _detail == null)
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 9),
                  decoration: BoxDecoration(
                    border: Border(top: BorderSide(color: hairlineColor, width: 0.5)),
                  ),
                  child: Row(
                    children: [
                      GrassBagActivityIndicator(
                        radius: 6,
                        color: t.isDark ? t.primaryHi : t.primary,
                      ),
                      const SizedBox(width: 7),
                      Text(
                        '正在加载输出…',
                        style: TextStyle(fontSize: 11.4, color: mutedInk),
                      ),
                    ],
                  ),
                )
              else if (isRunning && !hasAnyOutput)
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 9),
                  decoration: BoxDecoration(
                    border: Border(top: BorderSide(color: hairlineColor, width: 0.5)),
                  ),
                  child: Row(
                    children: [
                      GrassBagActivityIndicator(
                        radius: 6,
                        color: t.isDark ? t.primaryHi : t.primary,
                      ),
                      const SizedBox(width: 7),
                      Text(
                        '正在执行中…',
                        style: TextStyle(fontSize: 11.4, color: mutedInk),
                      ),
                    ],
                  ),
                )
              else ...[
                if (stdoutText.isNotEmpty)
                  buildOutputSection(
                    label: '执行结果',
                    rawText: stdoutText,
                    isErrorSection: false,
                    isExpandedSection: _stdoutExpanded,
                    onExpandSection: () => setState(() => _stdoutExpanded = true),
                    onCollapseSection: () => setState(() => _stdoutExpanded = false),
                    bgColor: stdoutBg,
                  ),
                if (stderrText.isNotEmpty)
                  buildOutputSection(
                    label: '错误输出',
                    rawText: stderrText,
                    isErrorSection: true,
                    isExpandedSection: _stderrExpanded,
                    onExpandSection: () => setState(() => _stderrExpanded = true),
                    onCollapseSection: () => setState(() => _stderrExpanded = false),
                    bgColor: stderrBg,
                  ),
              ],

              // Sleek compact bottom action bar
              SelectionContainer.disabled(
                child: Container(
                  padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                  decoration: BoxDecoration(
                    color: t.codeBar.withValues(alpha: t.isDark ? 0.60 : 0.65),
                    border: Border(top: BorderSide(color: hairlineColor, width: 0.5)),
                  ),
                  child: Row(
                    children: [
                      Expanded(
                        child: Wrap(
                          spacing: 2,
                          runSpacing: 0,
                          crossAxisAlignment: WrapCrossAlignment.center,
                          children: [
                            if (hasAnyOutput)
                              GrassBagSpringTap(
                                haptic: true,
                                enablePointerGlow: false,
                                onTap: () => copyText(combinedOutput),
                                child: Padding(
                                  padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 6.5),
                                  child: Row(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      GrassBagCopyMorphIcon(
                                        copied: _copied,
                                        color: mutedInk,
                                        copiedColor: okInk,
                                        size: 11.5,
                                      ),
                                      const SizedBox(width: 4),
                                      Text(
                                        _copied ? '已复制' : '复制输出',
                                        style: TextStyle(
                                          fontSize: 11.2,
                                          fontWeight: FontWeight.w500,
                                          color: _copied ? okInk : subtleActionInk,
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                            if (!_loading &&
                                _initialFetchAttempted &&
                                (_detail == null || _detail!.isEmpty))
                              GrassBagSpringTap(
                                haptic: true,
                                enablePointerGlow: false,
                                onTap: () => _ensureLoaded(forceRefresh: true),
                                child: Padding(
                                  padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 6.5),
                                  child: Row(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      Icon(CupertinoIcons.refresh, size: 11.2, color: linkBlue),
                                      const SizedBox(width: 4),
                                      Text(
                                        '重试加载',
                                        style: TextStyle(
                                          fontSize: 11.2,
                                          fontWeight: FontWeight.w600,
                                          color: linkBlue,
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                            if (combinedOutput.length > 260 ||
                                '\n'.allMatches(combinedOutput).length >= 10)
                              GrassBagSpringTap(
                                onTap: () => _openFullOutputSheet(
                                  context,
                                  isCmd: true,
                                  isErr: isErr,
                                  commandOrTitle: commandBody,
                                  fullOut: combinedOutput,
                                ),
                                child: Padding(
                                  padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 6.5),
                                  child: Row(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      Icon(
                                        CupertinoIcons.arrow_up_left_arrow_down_right,
                                        size: 11,
                                        color: linkBlue,
                                      ),
                                      const SizedBox(width: 4),
                                      Text(
                                        '全屏查看',
                                        style: TextStyle(
                                          fontSize: 11.2,
                                          fontWeight: FontWeight.w600,
                                          color: linkBlue,
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                            GrassBagSpringTap(
                              onTap: widget.onOpenTerminal,
                              child: Padding(
                                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 6.5),
                                child: Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    Icon(
                                      CupertinoIcons.chevron_left_slash_chevron_right,
                                      size: 11,
                                      color: mutedInk,
                                    ),
                                    const SizedBox(width: 4),
                                    Text(
                                      '打开终端',
                                      style: TextStyle(
                                        fontSize: 11.2,
                                        fontWeight: FontWeight.w500,
                                        color: subtleActionInk,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                            for (final target in detectedDevServers.take(3))
                              Semantics(
                                button: true,
                                label: '预览本地端口 ${target.port}',
                                child: GrassBagSpringTap(
                                  key: ValueKey('tool-live-preview-${step.callId}-${target.port}'),
                                  haptic: true,
                                  enablePointerGlow: false,
                                  onTap: () => showLivePortPreviewSheet(
                                    context,
                                    initialPort: target.port,
                                    initialPath: target.initialPath,
                                    externalUrl: target.originalUrl,
                                  ),
                                  child: Padding(
                                    padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 6.5),
                                    child: Row(
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        Icon(
                                          CupertinoIcons.globe,
                                          size: 11.2,
                                          color: linkBlue,
                                        ),
                                        const SizedBox(width: 4),
                                        Text(
                                          '预览 :${target.port}',
                                          style: TextStyle(
                                            fontSize: 11.2,
                                            fontWeight: FontWeight.w600,
                                            fontFeatures: const [FontFeature.tabularFigures()],
                                            color: linkBlue,
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                                ),
                              ),
                          ],
                        ),
                      ),
                      Semantics(
                        button: true,
                        label: '收起工具输出',
                        child: GrassBagSpringTap(
                          key: ValueKey('tool-bottom-collapse-${step.callId}'),
                          haptic: true,
                          enablePointerGlow: false,
                          onTap: () => _collapseWithViewportAnchor(
                            context: context,
                            headerKey: _headerKey,
                            onCollapse: widget.onToggleExpand,
                          ),
                          child: Padding(
                            padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 6.5),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Icon(CupertinoIcons.chevron_up, size: 11, color: mutedInk),
                                const SizedBox(width: 3),
                                Text(
                                  '收起',
                                  style: TextStyle(
                                    fontSize: 11.2,
                                    fontWeight: FontWeight.w600,
                                    color: subtleActionInk,
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ],
          );
        }

        // === Non-code tool expanded body (unified inside the same container) ===
        final argsText = rawArgs;
        final outputText = rawOut;
        final effectiveOutput = outputText.isNotEmpty
            ? outputText
            : (step.summary.isNotEmpty
                ? _formattedSummaryFor(step.summary)
                : (isRunning ? '正在执行中…' : (isCancelled ? '已中断该操作' : '（该操作无额外输出）')));
        final filePath = (argsMap['file_path'] ??
                argsMap['filePath'] ??
                argsMap['path'] ??
                argsMap['target_file'] ??
                argsMap['filename'])
            ?.toString()
            .trim() ??
            '';
        final resolvedFilePath = filePath.isNotEmpty
            ? filePath
            : (isFileTool && rawDisplayTitle.isNotEmpty && !rawDisplayTitle.contains(' ')
                ? rawDisplayTitle
                : '');
        final resolvedDiff = _resolveMemoizedDiff(isEdit, argsMap, t.isDark);
        final synthDiff = resolvedDiff.diff;
        final synthDiffSpan = resolvedDiff.span;
        final synthDiffRecord = (synthDiff != null && resolvedFilePath.isNotEmpty)
            ? WorkspaceDiffRecord(
                path: resolvedFilePath,
                summary: '+${synthDiff.added} -${synthDiff.removed}',
                added: synthDiff.added,
                removed: synthDiff.removed,
                unifiedDiff: synthDiff.unified,
              )
            : null;

        final isSimpleFileRead =
            (n == 'read' || n == 'read_file' || n.contains('read_file')) && synthDiff == null;
        final compactPathCaption = () {
          if (resolvedFilePath.isEmpty) return '';
          final sLine = argsMap['start_line'] ?? argsMap['startLine'] ?? argsMap['offset'];
          final eLine = argsMap['end_line'] ?? argsMap['endLine'];
          if (sLine != null && eLine != null) {
            return '$resolvedFilePath · L$sLine-$eLine';
          }
          if (step.summary.trim().startsWith('L')) {
            return '$resolvedFilePath · ${step.summary.trim()}';
          }
          return resolvedFilePath;
        }();

        return Padding(
          key: ValueKey('tool-detail-well-${step.callId}'),
          padding: const EdgeInsets.only(left: 4, top: 3, bottom: 8),
          child: ThinkingDetailWellSurface(
            tokens: t,
            isError: isErr,
            borderRadius: 11.5,
            padding: const EdgeInsets.fromLTRB(12, 9.5, 12, 6.5),
            child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (_loading && _detail == null)
                Row(
                  children: [
                    GrassBagActivityIndicator(
                        radius: 6.5, color: ink.accent),
                    const SizedBox(width: 7),
                    Text(
                      '正在加载详情…',
                      style: TextStyle(fontSize: 11.2, color: ink.metaQuiet),
                    ),
                  ],
                )
              else ...[
                if (synthDiff != null) ...[
                  SelectionContainer.disabled(
                    child: Row(
                      children: [
                        Text(
                          '改动预览',
                          style: TextStyle(
                            fontSize: 10.4,
                            fontWeight: FontWeight.w600,
                            color: ink.metaQuiet,
                          ),
                        ),
                        const SizedBox(width: 8),
                        if (synthDiff.added > 0)
                          Text(
                            '+${synthDiff.added}',
                            style: TextStyle(
                              fontFamily: 'monospace',
                              fontSize: 10.4,
                              fontWeight: FontWeight.w600,
                              color: ink.diffAdd,
                            ),
                          ),
                        if (synthDiff.added > 0 && synthDiff.removed > 0) const SizedBox(width: 5),
                        if (synthDiff.removed > 0)
                          Text(
                            '-${synthDiff.removed}',
                            style: TextStyle(
                              fontFamily: 'monospace',
                              fontSize: 10.4,
                              fontWeight: FontWeight.w600,
                              color: ink.diffRemove,
                            ),
                          ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 4),
                  () {
                    final diffClip = _clipInlinePreview(
                      synthDiff.unified,
                      maxLines: 10,
                      maxChars: 1100,
                    );
                    final span = diffClip.clipped
                        ? _highlightDiffSpan('${diffClip.text}\n…', isDark: t.isDark)
                        : (synthDiffSpan ??
                            _highlightDiffSpan(synthDiff.unified, isDark: t.isDark));
                    return GrassBagSelectableScope(
                      onSelectionChanged: (c) => _selectedPlainText = c?.plainText ?? '',
                      contextMenuBuilder: _quoteContextMenuBuilder(),
                      child: SingleChildScrollView(
                        scrollDirection: Axis.horizontal,
                        physics: const ClampingScrollPhysics(),
                        child: Text.rich(span),
                      ),
                    );
                  }(),
                  const SizedBox(height: 6),
                ] else if (isSimpleFileRead && compactPathCaption.isNotEmpty) ...[
                  SelectionContainer.disabled(
                    child: Text(
                      compactPathCaption,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontFamily: 'monospace',
                        fontSize: 10.2,
                        color: ink.metaQuiet,
                      ),
                    ),
                  ),
                  const SizedBox(height: 5),
                ] else if (argsText.isNotEmpty) ...[
                  SelectionContainer.disabled(
                    child: Text(
                      '参数',
                      style: TextStyle(
                        fontSize: 10.2,
                        fontWeight: FontWeight.w600,
                        color: ink.metaQuiet,
                      ),
                    ),
                  ),
                  const SizedBox(height: 3),
                  () {
                    final argsClip = _clipInlinePreview(argsText, maxLines: 5, maxChars: 480);
                    return GrassBagSelectableScope(
                      onSelectionChanged: (c) => _selectedPlainText = c?.plainText ?? '',
                      contextMenuBuilder: _quoteContextMenuBuilder(),
                      child: Text(
                        argsClip.clipped ? '${argsClip.text}\n…' : argsClip.text,
                        style: TextStyle(
                          fontFamily: 'monospace',
                          fontSize: 11.2,
                          height: 1.42,
                          color: ink.accent,
                        ),
                      ),
                    );
                  }(),
                  const SizedBox(height: 6),
                ],
                if (!isSimpleFileRead && synthDiff == null) ...[
                  SelectionContainer.disabled(
                    child: Text(
                      isErr ? '错误输出' : '执行结果',
                      style: TextStyle(
                        fontSize: 10.2,
                        fontWeight: FontWeight.w600,
                        color: isErr ? errInk : ink.metaQuiet,
                      ),
                    ),
                  ),
                  const SizedBox(height: 3),
                ],
                if (synthDiff == null || isErr)
                  GrassBagSelectableScope(
                    onSelectionChanged: (c) => _selectedPlainText = c?.plainText ?? '',
                    contextMenuBuilder: _quoteContextMenuBuilder(),
                    child: () {
                      final searchScope = GrassBagChatSearchScope.maybeOf(context);
                      final searchQ = searchScope?.query.trim() ?? '';
                      final isActiveTurn = searchScope?.activeTurnId != null &&
                          widget.turnId != null &&
                          searchScope!.activeTurnId == widget.turnId;
                      final memoOut = _resolveMemoizedOutput(
                        effectiveOutput,
                        isErr: isErr,
                        isDark: t.isDark,
                      );
                      final outClip = _clipInlinePreview(
                        memoOut.clean,
                        maxLines: 10,
                        maxChars: 1100,
                      );
                      if (!outClip.clipped && memoOut.jsonSpan != null && searchQ.isEmpty) {
                        return Text.rich(
                          memoOut.jsonSpan!,
                          style: TextStyle(
                            fontFamily: 'monospace',
                            fontSize: 11.5,
                            height: 1.46,
                            color: t.codeFg,
                          ),
                        );
                      }
                      final displayOut = outClip.clipped
                          ? '${outClip.text}\n…（共 ${outClip.totalLines} 行）'
                          : outClip.text;
                      final outStyle = TextStyle(
                        fontFamily: 'monospace',
                        fontSize: 11.5,
                        height: 1.46,
                        color: isErr ? errInk : t.codeFg,
                      );
                      if (searchQ.isNotEmpty) {
                        return Text.rich(
                          TextSpan(
                            style: outStyle,
                            children: _buildHighlightedTextSpans(
                              displayOut,
                              searchQ,
                              t,
                              isActiveTurn: isActiveTurn,
                              baseStyle: outStyle,
                            ),
                          ),
                        );
                      }
                      return Text(displayOut, style: outStyle);
                    }(),
                  ),
                const SizedBox(height: 6),
                SelectionContainer.disabled(
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.center,
                    children: [
                      Expanded(
                        child: Wrap(
                          spacing: 8,
                          runSpacing: 2,
                          crossAxisAlignment: WrapCrossAlignment.center,
                          children: [
                            GrassBagSpringTap(
                              haptic: true,
                              enablePointerGlow: false,
                              minHitHeight: 40,
                              onTap: () => copyText(effectiveOutput),
                              child: Padding(
                                padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 6),
                                child: Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    GrassBagCopyMorphIcon(
                                      copied: _copied,
                                      color: ink.iconQuiet,
                                      copiedColor: okInk,
                                      size: 11.5,
                                    ),
                                    const SizedBox(width: 4),
                                    Text(
                                      _copied ? '已复制' : '复制',
                                      style: TextStyle(
                                        fontSize: 11.2,
                                        fontWeight: FontWeight.w500,
                                        color: _copied ? okInk : ink.thoughtProse,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                            if (!_loading &&
                                _initialFetchAttempted &&
                                (_detail == null || _detail!.isEmpty))
                              GrassBagSpringTap(
                                haptic: true,
                                enablePointerGlow: false,
                                minHitHeight: 40,
                                onTap: () => _ensureLoaded(forceRefresh: true),
                                child: Padding(
                                  padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 6),
                                  child: Row(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      Icon(CupertinoIcons.refresh, size: 11.2, color: linkBlue),
                                      const SizedBox(width: 4),
                                      Text(
                                        '重试',
                                        style: TextStyle(
                                          fontSize: 11.2,
                                          fontWeight: FontWeight.w600,
                                          color: linkBlue,
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                            if (effectiveOutput.length > 260 ||
                                '\n'.allMatches(effectiveOutput).length >= 10)
                              GrassBagSpringTap(
                                haptic: true,
                                enablePointerGlow: false,
                                minHitHeight: 40,
                                onTap: () => _openFullOutputSheet(
                                  context,
                                  isCmd: false,
                                  isErr: isErr,
                                  commandOrTitle: rawDisplayTitle,
                                  fullOut: effectiveOutput,
                                ),
                                child: Padding(
                                  padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 6),
                                  child: Row(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      Icon(
                                        CupertinoIcons.arrow_up_left_arrow_down_right,
                                        size: 10.8,
                                        color: linkBlue,
                                      ),
                                      const SizedBox(width: 4),
                                      Text(
                                        '全屏',
                                        style: TextStyle(
                                          fontSize: 11.2,
                                          fontWeight: FontWeight.w500,
                                          color: linkBlue,
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                            if (resolvedFilePath.isNotEmpty && !isErr)
                              GrassBagSpringTap(
                                haptic: true,
                                enablePointerGlow: false,
                                minHitHeight: 40,
                                onTap: () => showWorkspaceFilePreviewSheet(
                                  context,
                                  path: resolvedFilePath,
                                ),
                                child: Padding(
                                  padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 6),
                                  child: Row(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      Icon(CupertinoIcons.doc_text, size: 11.4, color: linkSky),
                                      const SizedBox(width: 4),
                                      Text(
                                        '查看文件',
                                        style: TextStyle(
                                          fontSize: 11.2,
                                          fontWeight: FontWeight.w500,
                                          color: linkSky,
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                            if (isEdit && !isErr)
                              GrassBagSpringTap(
                                haptic: true,
                                enablePointerGlow: false,
                                minHitHeight: 40,
                                onTap: () => showDiffSheet(
                                  context,
                                  resolvedFilePath.isNotEmpty ? resolvedFilePath : rawDisplayTitle,
                                  record: synthDiffRecord,
                                ),
                                child: Padding(
                                  padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 6),
                                  child: Row(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      Icon(CupertinoIcons.doc_text_search, size: 11.4, color: linkBlue),
                                      const SizedBox(width: 4),
                                      Text(
                                        '查看 Diff',
                                        style: TextStyle(
                                          fontSize: 11.2,
                                          fontWeight: FontWeight.w500,
                                          color: linkBlue,
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                            if (step.subagentSessionId != null && step.subagentSessionId!.isNotEmpty)
                              GrassBagSpringTap(
                                haptic: true,
                                enablePointerGlow: false,
                                minHitHeight: 40,
                                onTap: () => ref.read(appProvider.notifier).openSubagentSession(
                                      step.subagentSessionId!,
                                      childTitle: step.title,
                                    ),
                                child: Padding(
                                  padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 6),
                                  child: Row(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      Icon(CupertinoIcons.arrow_branch, size: 11.4, color: linkViolet),
                                      const SizedBox(width: 4),
                                      Text(
                                        '查看子代理',
                                        style: TextStyle(
                                          fontSize: 11.2,
                                          fontWeight: FontWeight.w500,
                                          color: linkViolet,
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                            for (final target in extractLocalDevServerTargets(effectiveOutput).take(3))
                              Semantics(
                                button: true,
                                label: '预览本地端口 ${target.port}',
                                child: GrassBagSpringTap(
                                  key: ValueKey('tool-live-preview-${step.callId}-${target.port}'),
                                  haptic: true,
                                  enablePointerGlow: false,
                                  minHitHeight: 40,
                                  onTap: () => showLivePortPreviewSheet(
                                    context,
                                    initialPort: target.port,
                                    initialPath: target.initialPath,
                                    externalUrl: target.originalUrl,
                                  ),
                                  child: Padding(
                                    padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 6),
                                    child: Row(
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        Icon(CupertinoIcons.globe, size: 11.2, color: linkBlue),
                                        const SizedBox(width: 4),
                                        Text(
                                          '预览 :${target.port}',
                                          style: TextStyle(
                                            fontSize: 11.2,
                                            fontWeight: FontWeight.w500,
                                            fontFeatures: const [FontFeature.tabularFigures()],
                                            color: linkBlue,
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                                ),
                              ),
                          ],
                        ),
                      ),
                      const SizedBox(width: 6),
                      Semantics(
                        button: true,
                        label: '收起工具详情',
                        child: GrassBagSpringTap(
                          key: ValueKey('tool-bottom-collapse-${step.callId}'),
                          haptic: true,
                          enablePointerGlow: false,
                          minHitHeight: 40,
                          onTap: () => _collapseWithViewportAnchor(
                            context: context,
                            headerKey: _headerKey,
                            isStreamingTurn: widget.isStreaming,
                            onCollapse: widget.onToggleExpand,
                          ),
                          child: Padding(
                            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 6),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Icon(CupertinoIcons.chevron_up, size: 11.0, color: ink.iconQuiet),
                                const SizedBox(width: 3),
                                Text(
                                  '收起',
                                  style: TextStyle(
                                    fontSize: 11.2,
                                    fontWeight: FontWeight.w600,
                                    color: ink.thoughtProse,
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ],
          ),
        ),
      );
      },
    );

    if (!isCmd) {
      return KeyedSubtree(
        key: _rowContainerKey,
        child: Column(
          key: ValueKey('tool-frameless-${step.callId}'),
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            headerWidget,
            expandedDisclosure,
          ],
        ),
      );
    }

    return KeyedSubtree(
      key: _rowContainerKey,
      child: buildUnifiedCard(
        header: headerWidget,
        expandedBody: expandedDisclosure,
      ),
    );
  }
}

/// Inline rounded thumbnail strip for `ToolStep.images` (`phone_screenshot` & MCP vision tool outputs).
bool _isModelWebImage(String raw) {
  final uri = Uri.tryParse(raw.trim());
  return uri != null && (uri.scheme == 'https' || uri.scheme == 'http' ||
      (uri.hasAuthority && !uri.hasScheme));
}

bool _canLoadPrivateModelImage(String raw, GrassBagController ctrl) {
  final uri = Uri.tryParse(raw.trim());
  // Native transport rejects redirects. On Web the browser's request stack
  // may follow a host redirect, so a temporary chat doesn't autoload URLs.
  return !kIsWeb && uri != null && uri.hasScheme && uri.userInfo.isEmpty &&
      ctrl.isSameOriginAsActiveHost(raw);
}

typedef _GeneratedThumbnailScope = ({
  ChatSessionScope chat,
  String workspace,
  String? scratch,
});

_GeneratedThumbnailScope _generatedThumbnailScope(GrassBagAppState state) => (
      chat: state.chatScope,
      workspace: state.activeWorkspace,
      scratch: state.isTemporaryChat ? state.temporaryChatCwd : null,
    );

bool _hasMaterializedSession(ChatSessionScope scope) =>
    scope.session?.isNotEmpty == true && !scope.session!.startsWith('pending-session-');

// A temporary result cannot adopt an ordinary identity when an older
// bubble is still mounted during a route/turn transition.
class _ModelTurnOrigin extends InheritedWidget {
  const _ModelTurnOrigin({
    required this.privateOwner,
    required this.thumbnailScope,
    required super.child,
  });

  final ChatSessionScope? privateOwner;
  final _GeneratedThumbnailScope thumbnailScope;

  @override
  bool updateShouldNotify(_ModelTurnOrigin oldWidget) =>
      privateOwner != oldWidget.privateOwner ||
      thumbnailScope != oldWidget.thumbnailScope;
}

class _ModelTurnOwnership extends ConsumerStatefulWidget {
  const _ModelTurnOwnership({super.key, required this.child});

  final Widget child;

  @override
  ConsumerState<_ModelTurnOwnership> createState() => _ModelTurnOwnershipState();
}

class _ModelTurnOwnershipState extends ConsumerState<_ModelTurnOwnership> {
  ChatSessionScope? _owner;
  late _GeneratedThumbnailScope _thumbnailScope;

  @override
  void initState() {
    super.initState();
    _thumbnailScope = _generatedThumbnailScope(ref.read(appProvider));
    if (_thumbnailScope.chat.temporary) _owner = _thumbnailScope.chat;
  }

  @override
  Widget build(BuildContext context) {
    final live = ref.watch(appProvider.select(_generatedThumbnailScope));
    final chat = live.chat;
    bool isSameTurnPromotion(ChatSessionScope prior) =>
        prior.host == chat.host &&
        prior.generation == chat.generation &&
        prior.temporary == chat.temporary &&
        !_hasMaterializedSession(prior) &&
        _hasMaterializedSession(chat);

    final prior = _owner;
    if (prior != null && isSameTurnPromotion(prior)) {
      _owner = chat;
    }
    // A reload or a change of host/workspace cannot reassign a mounted turn.
    // The only rebind is the current turn acquiring its real session ID.
    if (isSameTurnPromotion(_thumbnailScope.chat) &&
        _thumbnailScope.workspace == live.workspace &&
        (_thumbnailScope.scratch == null || _thumbnailScope.scratch == live.scratch)) {
      _thumbnailScope = live;
    }
    return _ModelTurnOrigin(
      privateOwner: _owner,
      thumbnailScope: _thumbnailScope,
      child: widget.child,
    );
  }
}

class _ScopedModelMedia extends ConsumerStatefulWidget {
  const _ScopedModelMedia({required this.builder});

  final Widget Function(BuildContext, WidgetRef, ChatSessionScope?) builder;

  @override
  ConsumerState<_ScopedModelMedia> createState() => _ScopedModelMediaState();
}

class _ScopedModelMediaState extends ConsumerState<_ScopedModelMedia> {
  ChatSessionScope? _originalTemporaryOwner;

  @override
  void initState() {
    super.initState();
    final owner = ref.read(appProvider).chatScope;
    if (owner.temporary) _originalTemporaryOwner = owner;
  }

  @override
  Widget build(BuildContext context) {
    final live = ref.watch(
      appProvider.select((s) => s.isTemporaryChat ? s.chatScope : null),
    );
    final turnOrigin = context.dependOnInheritedWidgetOfExactType<_ModelTurnOrigin>();
    final original = turnOrigin?.privateOwner ?? _originalTemporaryOwner;
    if (original != null && live != original) return const SizedBox.shrink();
    return widget.builder(context, ref, live);
  }
}

class _PrivateModelImageNotice extends StatelessWidget {
  const _PrivateModelImageNotice({required this.label});

  final String label;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    return GrassBagFresnelGlassSurface(
      borderRadius: 14,
      tintColor: t.fill1,
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(CupertinoIcons.photo, size: 19, color: t.text3),
          const SizedBox(width: 8),
          Flexible(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (label.isNotEmpty)
                  Text(label, maxLines: 1, overflow: TextOverflow.ellipsis,
                      style: TextStyle(color: t.text2, fontSize: 12)),
                Text('临时聊天不会自动加载外部图片',
                    style: TextStyle(color: t.text3, fontSize: 11)),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _ToolResultImageStrip extends ConsumerWidget {
  const _ToolResultImageStrip({
    required this.images,
    required this.toolTitle,
  });

  final List<Map<String, dynamic>> images;
  final String toolTitle;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final dpr = MediaQuery.devicePixelRatioOf(context);
    final thumbCachePx = (96 * dpr).round().clamp(128, 384);
    return _ScopedModelMedia(builder: (context, ref, owner) => Wrap(
      spacing: 8,
      runSpacing: 8,
      children: [
        for (var i = 0; i < images.length; i++)
          _ToolResultSingleThumb(
            key: ValueKey('tool-img-$i-${images[i]['attachmentId'] ?? images[i]['id'] ?? i}'),
            imageMeta: images[i],
            title: images[i]['name']?.toString().trim().isNotEmpty == true
                ? images[i]['name'].toString().trim()
                : toolTitle,
            thumbCachePx: thumbCachePx,
            temporaryOwner: owner,
          ),
      ],
    ));
  }
}

class _ToolResultSingleThumb extends ConsumerStatefulWidget {
  const _ToolResultSingleThumb({
    super.key,
    required this.imageMeta,
    required this.title,
    required this.thumbCachePx,
    required this.temporaryOwner,
  });

  final Map<String, dynamic> imageMeta;
  final String title;
  final int thumbCachePx;
  final ChatSessionScope? temporaryOwner;

  @override
  ConsumerState<_ToolResultSingleThumb> createState() => _ToolResultSingleThumbState();
}

class _ToolResultSingleThumbState extends ConsumerState<_ToolResultSingleThumb> {
  Uint8List? _bytes;
  bool _failed = false;

  @override
  void initState() {
    super.initState();
    _resolveBytes();
  }

  @override
  void didUpdateWidget(covariant _ToolResultSingleThumb oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.temporaryOwner != widget.temporaryOwner ||
        (widget.temporaryOwner != null && !identical(oldWidget.imageMeta, widget.imageMeta))) {
      _bytes = null;
      _failed = false;
      unawaited(_resolveBytes());
    }
  }

  String? _externalOnlySource() {
    final m = widget.imageMeta;
    if (m['bytes'] is Uint8List || (m['attachmentId'] ?? m['id'] ?? m['fileId']) != null) {
      return null;
    }
    final inline = m['data']?.toString().trim() ?? '';
    if (inline.isNotEmpty && !_isModelWebImage(inline)) return null;
    for (final k in const ['url', 'previewUrl', 'src', 'uri', 'data']) {
      final value = m[k]?.toString().trim();
      if (value != null && _isModelWebImage(value)) return value;
    }
    return null;
  }

  Future<void> _resolveBytes() async {
    final m = widget.imageMeta;
    final epoch = _attachmentLoadEpoch;
    final owner = widget.temporaryOwner;
    bool current() {
      if (!mounted || epoch != _attachmentLoadEpoch ||
          widget.temporaryOwner != owner || !identical(m, widget.imageMeta)) {
        return false;
      }
      try {
        return owner == null || owner == ref.read(appProvider).chatScope;
      } on StateError {
        return false;
      }
    }
    if (!current() || (owner != null && _externalOnlySource() != null)) return;
    final rawBytes = m['bytes'];
    if (rawBytes is Uint8List && rawBytes.isNotEmpty) {
      _bytes = rawBytes;
      return;
    }
    final inlineData = m['data']?.toString() ?? '';
    if (inlineData.isNotEmpty) {
      final cleanB64 = inlineData.contains(',') ? inlineData.split(',').last : inlineData;
      final cacheKey = 'tool-inline:${cleanB64.hashCode}:${cleanB64.length}';
      final cached = owner == null ? _getCachedAttachmentBytes(cacheKey) : null;
      if (cached != null) {
        _bytes = cached;
        return;
      }
      final decoded = cleanB64.length > _kAsyncDecodeThresholdChars
          ? await compute(_decodeBase64Payload, cleanB64)
          : _decodeBase64Payload(cleanB64);
      if (!current()) return;
      if (owner == null && decoded.isNotEmpty) {
        _putCachedAttachmentBytes(cacheKey, decoded);
      }
      setState(() {
        if (decoded.isEmpty) {
          _failed = true;
        } else {
          _bytes = decoded;
        }
      });
      return;
    }
    final attId = (m['attachmentId'] ?? m['id'] ?? m['fileId'])?.toString().trim() ?? '';
    if (attId.isEmpty) {
      setState(() => _failed = true);
      return;
    }
    final sizeVal = m['bytes'] is num
        ? (m['bytes'] as num).toInt()
        : ((m['bytesLength'] ?? m['size']) is num
            ? ((m['bytesLength'] ?? m['size']) as num).toInt()
            : null);
    final dl = await ref.read(appProvider.notifier).downloadSessionAttachment(
          attId,
          sessionId: m['sessionId']?.toString(),
          mediaType: (m['mediaType'] ?? m['mimeType'])?.toString(),
          sizeBytes: sizeVal,
          width: (m['width'] as num?)?.toInt(),
          height: (m['height'] as num?)?.toInt(),
        );
    if (!current()) return;
    setState(() {
      if (dl == null || dl.isEmpty) {
        _failed = true;
      } else {
        _bytes = dl;
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final owner = widget.temporaryOwner;
    final source = owner == null ? null : _externalOnlySource();
    if (source != null && owner != null) {
      return _PrivateModelImageNotice(label: widget.title);
    }
    final bytes = _bytes;
    return GestureDetector(
      onTap: bytes != null
          ? () => showImagePreviewDialog(
                context,
                bytes: bytes,
                title: widget.title,
                temporaryOwner: owner,
                mimeType: (widget.imageMeta['mediaType'] ?? widget.imageMeta['mimeType'])?.toString(),
              )
          : null,
      child: SizedBox(
        width: 88,
        height: 88,
        child: _wrapAttachmentThumbRim(
          context: context,
          t: t,
          borderRadius: 12,
          solidBorderWidth: 0.7,
          child: ClipRSuperellipse(
            borderRadius: BorderRadius.circular(12),
            child: ColoredBox(
              color: t.fill1,
              child: bytes != null
                  ? _attachmentThumbnailImage(
                      bytes: bytes,
                      edge: widget.thumbCachePx,
                      iconColor: t.primary,
                      temporaryOwner: owner,
                    )
                  : Center(
                      child: _failed
                          ? Icon(CupertinoIcons.photo_fill, size: 20, color: t.text3)
                          : GrassBagActivityIndicator(radius: 8, color: t.text3),
                    ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Live inline subagent peek strip rendered directly under a subagent tool call row
/// (even while `status == 'running'`), displaying role, live output preview, and 1-tap drill-down!
class _InlineSubagentLivePeekRow extends ConsumerWidget {
  const _InlineSubagentLivePeekRow({required this.step});

  final ToolStep step;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final explicitSubSid = step.subagentSessionId?.trim() ?? '';
    final lowName = step.name.toLowerCase().trim();
    final isSubagentTool = explicitSubSid.isNotEmpty ||
        lowName == 'subagent' ||
        lowName == 'task' ||
        lowName == 'delegate' ||
        lowName == 'spawn_subagent';
    if (!isSubagentTool) return const SizedBox.shrink();

    final matchedSub = ref.watch(
      appProvider.select((s) {
        if (explicitSubSid.isNotEmpty) {
          return s.subagents.where((sub) => sub.id == explicitSubSid).firstOrNull;
        }
        final running = s.subagents.where((sub) => sub.status == 'running').toList();
        return running.length == 1 ? running.first : null;
      }),
    );
    final targetSid = explicitSubSid.isNotEmpty ? explicitSubSid : (matchedSub?.id ?? '');
    if (targetSid.isEmpty && matchedSub == null) return const SizedBox.shrink();

    final t = GrassBagTokens.of(context);
    final roleLabel = matchedSub?.role.trim().isNotEmpty == true
        ? matchedSub!.role.trim()
        : (matchedSub?.name.trim().isNotEmpty == true ? matchedSub!.name.trim() : '子代理');
    final preview = matchedSub?.outputPreview.trim().isNotEmpty == true
        ? matchedSub!.outputPreview.trim()
        : (matchedSub?.taskSummary.trim() ?? '');
    final isSubRunning = (matchedSub?.status ?? step.status) == 'running';

    return Padding(
      padding: const EdgeInsets.only(left: 28, top: 5),
      child: GrassBagSpringTap(
        enabled: targetSid.isNotEmpty,
        pressedScale: 0.98,
        enablePointerGlow: false,
        haptic: true,
        onTap: () {
          if (targetSid.isEmpty) return;
          ref.read(appProvider.notifier).openSubagentSession(
                targetSid,
                childTitle: matchedSub?.name ?? step.title,
                worktree: matchedSub?.worktreeBranch,
              );
        },
        child: _wrapTurnNeutralFresnelRim(
          context: context,
          t: t,
          borderRadius: 11,
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 5.5),
            decoration: _buildTurnNeutralGlassDecoration(
              context: context,
              t: t,
              borderRadius: 11,
              solidBorderWidth: 0.6,
            ),
            child: Row(
            children: [
              GrassBagStatusDot(
                color: isSubRunning ? t.primary : t.ok,
                pulsing: isSubRunning,
                size: 6,
              ),
              const SizedBox(width: 6),
              if (preview.isNotEmpty) ...[
                ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 132),
                  child: Text(
                    roleLabel,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 11.2,
                      fontWeight: FontWeight.w600,
                      color: t.isDark ? t.text : t.dusk,
                    ),
                  ),
                ),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    preview,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 11, color: t.text2),
                  ),
                ),
              ] else
                Expanded(
                  child: Text(
                    roleLabel,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 11.2,
                      fontWeight: FontWeight.w600,
                      color: t.isDark ? t.text : t.dusk,
                    ),
                  ),
                ),
              if (targetSid.isNotEmpty) ...[
                const SizedBox(width: 6),
                Text(
                  '查看子代理',
                  style: TextStyle(
                    fontSize: 11,
                    fontWeight: FontWeight.w600,
                    color: t.primary,
                  ),
                ),
                const SizedBox(width: 2),
                Icon(CupertinoIcons.chevron_right, size: 10.5, color: t.primary),
              ],
            ],
          ),
        ),
        ),
      ),
    );
  }
}

/// Unmistakable, always-visible Turn Error Banner Card for failed turns —
/// never hidden inside collapsed steps, always selectable & copyable!
class _TurnErrorCard extends StatefulWidget {
  const _TurnErrorCard({
    required this.turn,
    required this.tier,
    required this.onCopy,
    this.onRetry,
    this.onContinue,
    this.onEdit,
    this.onRecall,
    this.onOpenModel,
    this.onSwitchModelAndRetry,
    this.onOpenHost,
    this.onSignIn,
    this.onCompact,
    this.onDismiss,
  });

  final NormalizedTurn turn;
  final GrassBagGlassTier tier;
  final ValueChanged<String> onCopy;
  final VoidCallback? onRetry;
  final VoidCallback? onContinue;
  final VoidCallback? onEdit;
  final VoidCallback? onRecall;
  final VoidCallback? onOpenModel;
  final VoidCallback? onSwitchModelAndRetry;
  final VoidCallback? onOpenHost;
  final VoidCallback? onSignIn;
  final VoidCallback? onCompact;
  final VoidCallback? onDismiss;

  @override
  State<_TurnErrorCard> createState() => _TurnErrorCardState();
}

class _TurnErrorCardState extends State<_TurnErrorCard> {
  bool _showTechDetail = false;
  bool _copied = false;
  String _selectedPlainText = '';

  SelectableRegionContextMenuBuilder _quoteErrorMenu(BuildContext context) {
    return buildGrassBagSelectableContextMenuWithQuote(
      onQuoteSelectedText: (excerpt) {
        try {
          ProviderScope.containerOf(context, listen: false)
              .read(appProvider.notifier)
              .insertComposerQuote(
                excerpt,
                sourceLabel: '报错详情',
                turnId: widget.turn.turnId,
              );
        } catch (_) {}
      },
      getSelectedText: () => _selectedPlainText,
    );
  }

  void _handleCopy(String payload) {
    widget.onCopy(payload);
    if (!_copied) {
      setState(() => _copied = true);
      Future<void>.delayed(const Duration(milliseconds: 1400), () {
        if (mounted) setState(() => _copied = false);
      });
    }
  }

  static Widget _buildLinkedErrorDetailText(
    BuildContext context,
    String text,
    GrassBagTokens t,
    TextStyle baseStyle,
  ) {
    final matches = _bareDirectoryFilePathRe.allMatches(text).toList(growable: false);
    if (matches.isEmpty) {
      return Text(text, style: baseStyle);
    }
    final linkColor = t.isDark ? t.primaryHi : t.primary;
    final spans = <InlineSpan>[];
    var cursor = 0;
    for (final m in matches) {
      if (m.start > cursor) {
        spans.add(TextSpan(text: text.substring(cursor, m.start)));
      }
      final rawMatch = m.group(1)!;
      final cleanRaw = rawMatch.startsWith('@') ? rawMatch.substring(1) : rawMatch;
      final anchor = parseFilePathAnchor(cleanRaw);
      spans.add(
        WidgetSpan(
          alignment: PlaceholderAlignment.baseline,
          baseline: TextBaseline.alphabetic,
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: () => showWorkspaceFilePreviewSheet(
              context,
              path: anchor.path,
              initialLine: anchor.startLine,
              highlightEndLine: anchor.endLine,
            ),
            child: Text(
              rawMatch,
              style: baseStyle.copyWith(
                color: linkColor,
                decoration: TextDecoration.underline,
                decorationColor: linkColor.withValues(alpha: 0.55),
              ),
            ),
          ),
        ),
      );
      cursor = m.end;
    }
    if (cursor < text.length) {
      spans.add(TextSpan(text: text.substring(cursor)));
    }
    return Text.rich(TextSpan(style: baseStyle, children: spans));
  }

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final turn = widget.turn;
    final noticeErrors = turn.steps
        .whereType<NoticeStep>()
        .where((s) => s.level == 'error' && s.text.trim().isNotEmpty)
        .map((s) => s.text.trim())
        .toList(growable: false);
    final rawDetail = (turn.errorMessage != null && turn.errorMessage!.trim().isNotEmpty)
        ? turn.errorMessage!.trim()
        : (noticeErrors.isNotEmpty ? noticeErrors.join('\n') : '本轮请求未能完成，请查看报错日志或重试。');
    final code = turn.errorCode?.trim();
    final copyPayload = (code != null && code.isNotEmpty && !rawDetail.contains(code))
        ? '[$code] $rawDetail'
        : rawDetail;
    final classified = GrassBagController.classifyReadableError(rawDetail, code: code);
    final showCompactRawInDefault = _isMostlyChinese(rawDetail);
    final primaryBody = showCompactRawInDefault ? rawDetail : classified.guidance;
    final primaryIsLongClipped = showCompactRawInDefault &&
        (rawDetail.length > 320 || '\n'.allMatches(rawDetail).length >= 6);
    final hasInspectableDetail = copyPayload.isNotEmpty &&
        (copyPayload != primaryBody ||
            primaryIsLongClipped ||
            (code != null && code.isNotEmpty));

    final isSolid = widget.tier == GrassBagGlassTier.solid;
    final blendedErrBg = Color.alphaBlend(
      t.err.withValues(alpha: t.isDark ? 0.085 : 0.042),
      t.cardSolid,
    );
    final errBody = Container(
      padding: const EdgeInsets.all(14),
      decoration: ShapeDecoration(
        color: isSolid ? blendedErrBg : null,
        gradient: isSolid
            ? null
            : LinearGradient(
                begin: Alignment.topCenter,
                end: Alignment.bottomCenter,
                colors: [
                  Color.lerp(
                    blendedErrBg,
                    Colors.white,
                    t.isDark ? 0.04 : 0.28,
                  )!.withValues(alpha: t.isDark ? 0.84 : 0.90),
                  blendedErrBg.withValues(alpha: t.isDark ? 0.74 : 0.82),
                ],
              ),
        shape: RoundedSuperellipseBorder(
          borderRadius: BorderRadius.circular(20),
          side: isSolid
              ? BorderSide(
                  color: t.err.withValues(alpha: t.isDark ? 0.30 : 0.22),
                  width: 0.65,
                )
              : BorderSide.none,
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SelectionContainer.disabled(
            child: Row(
              children: [
                Container(
                  width: 24,
                  height: 24,
                  decoration: ShapeDecoration(
                    color: t.errSoft,
                    shape: RoundedSuperellipseBorder(
                      borderRadius: BorderRadius.circular(8),
                    ),
                  ),
                  child: Center(
                    child: Icon(
                      CupertinoIcons.exclamationmark_triangle_fill,
                      size: 13.5,
                      color: t.err,
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    classified.title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 13.5,
                      fontWeight: FontWeight.w600,
                      color: t.err,
                    ),
                  ),
                ),
                if (hasInspectableDetail)
                  GrassBagSpringTap(
                    onTap: () => setState(() => _showTechDetail = !_showTechDetail),
                    pressedScale: 0.94,
                    child: Container(
                      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                      decoration: ShapeDecoration(
                        color: t.isDark
                            ? Colors.white.withValues(alpha: 0.06)
                            : Colors.black.withValues(alpha: 0.045),
                        shape: const StadiumBorder(),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text(
                            _showTechDetail ? '收起详情' : '技术详情',
                            style: TextStyle(
                              fontSize: 11.2,
                              fontWeight: FontWeight.w600,
                              color: t.text2,
                            ),
                          ),
                          const SizedBox(width: 3),
                          AnimatedRotation(
                            turns: _showTechDetail ? 0.5 : 0.0,
                            duration: const Duration(milliseconds: 180),
                            child: Icon(
                              CupertinoIcons.chevron_down,
                              size: 10.5,
                              color: t.text2,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
              ],
            ),
          ),
          if (code != null && code.isNotEmpty) ...[
            const SizedBox(height: 8),
            Align(
              alignment: Alignment.centerLeft,
              child: Container(
                key: const ValueKey('error-card-code-pill'),
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                decoration: ShapeDecoration(
                  color: t.isDark
                      ? t.err.withValues(alpha: 0.14)
                      : t.err.withValues(alpha: 0.085),
                  shape: RoundedSuperellipseBorder(
                    borderRadius: BorderRadius.circular(7),
                    side: BorderSide(
                      color: t.err.withValues(alpha: t.isDark ? 0.32 : 0.22),
                      width: 0.6,
                    ),
                  ),
                ),
                child: Text(
                  code,
                  style: TextStyle(
                    fontFamily: 'monospace',
                    fontSize: 11.0,
                    fontWeight: FontWeight.w600,
                    letterSpacing: 0.2,
                    fontFeatures: const [FontFeature.tabularFigures()],
                    color: t.err,
                  ),
                ),
              ),
            ),
          ],
          const SizedBox(height: 8),
          GrassBagSelectableScope(
            onSelectionChanged: (c) => _selectedPlainText = c?.plainText ?? '',
            contextMenuBuilder: _quoteErrorMenu(context),
            child: Text(
              primaryBody,
              key: const ValueKey('error-card-primary-body'),
              maxLines: showCompactRawInDefault ? 6 : null,
              overflow: showCompactRawInDefault ? TextOverflow.ellipsis : null,
              style: TextStyle(
                fontSize: 13.0,
                height: 1.50,
                color: t.text,
              ),
            ),
          ),
          if (!showCompactRawInDefault &&
              classified.actionKind == null &&
              rawDetail.isNotEmpty &&
              !_showTechDetail) ...[
            const SizedBox(height: 8),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
              decoration: ShapeDecoration(
                color: t.isDark ? Colors.black.withValues(alpha: 0.24) : t.codeBg,
                shape: RoundedSuperellipseBorder(
                  borderRadius: BorderRadius.circular(10),
                  side: BorderSide(
                    color: t.isDark ? Colors.white.withValues(alpha: 0.08) : t.sep,
                    width: 0.6,
                  ),
                ),
              ),
              child: Text(
                rawDetail,
                maxLines: 3,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontFamily: 'monospace',
                  fontSize: 11.2,
                  height: 1.44,
                  color: t.text2,
                ),
              ),
            ),
          ],
          _SmoothDisclosure(
            expanded: _showTechDetail && hasInspectableDetail,
            builder: () => Padding(
              padding: const EdgeInsets.only(top: 10),
              child: Container(
                key: const ValueKey('error-card-tech-well'),
                constraints: const BoxConstraints(maxHeight: 240),
                padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 9),
                decoration: ShapeDecoration(
                  color: t.isDark
                      ? Colors.black.withValues(alpha: 0.30)
                      : t.codeBg,
                  shape: RoundedSuperellipseBorder(
                    borderRadius: BorderRadius.circular(13),
                    side: BorderSide(
                      color: t.isDark
                          ? Colors.white.withValues(alpha: 0.09)
                          : t.sep,
                      width: 0.65,
                    ),
                  ),
                ),
                child: GrassBagSelectableScope(
                  onSelectionChanged: (c) => _selectedPlainText = c?.plainText ?? '',
                  contextMenuBuilder: _quoteErrorMenu(context),
                  child: SingleChildScrollView(
                    physics: const BouncingScrollPhysics(),
                    child: _buildLinkedErrorDetailText(
                      context,
                      copyPayload,
                      t,
                      TextStyle(
                        fontFamily: 'monospace',
                        fontSize: 11.5,
                        height: 1.46,
                        color: t.isDark ? const Color(0xFFD5DFEC) : t.text,
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
          const SizedBox(height: 12),
          SelectionContainer.disabled(
            child: Consumer(
              builder: (_, ref, __) {
              final errSlice = ref.watch(
                appProvider.select(
                  (s) {
                    var routableCount = 0;
                    for (final g in s.modelGroups) {
                      if (g.routable) {
                        routableCount += g.models.length;
                        if (routableCount > 1) break;
                      }
                    }
                    return (
                      streaming: s.isStreaming,
                      compacting: s.isCompactingContext,
                      hasMultipleRoutableModels: routableCount > 1,
                      signInActionLabel: s.kernel.signInActionLabel,
                    );
                  },
                ),
              );
              final streaming = errSlice.streaming;
              final showSwitchModelRetry = widget.onSwitchModelAndRetry != null &&
                  errSlice.hasMultipleRoutableModels &&
                  (classified.actionKind == null ||
                      classified.actionKind == 'retry' ||
                      classified.actionKind == 'model');
              return Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  if (widget.onContinue != null)
                    GrassBagPrimaryGlassButton(
                      label: '继续生成',
                      icon: CupertinoIcons.play_arrow_solid,
                      height: 34,
                      padding: const EdgeInsets.symmetric(horizontal: 13),
                      tier: widget.tier,
                      insideGlass: true,
                      enabled: !streaming,
                      onTap: widget.onContinue,
                    ),
                  if (widget.onRetry != null)
                    widget.onContinue != null
                        ? GrassBagSecondaryGlassButton(
                            label: '重新发送',
                            icon: CupertinoIcons.arrow_clockwise,
                            height: 34,
                            padding: const EdgeInsets.symmetric(horizontal: 13),
                            tier: widget.tier,
                            insideGlass: true,
                            enabled: !streaming,
                            onTap: widget.onRetry,
                          )
                        : GrassBagPrimaryGlassButton(
                            label: '重新发送',
                            icon: CupertinoIcons.arrow_clockwise,
                            height: 34,
                            padding: const EdgeInsets.symmetric(horizontal: 13),
                            tier: widget.tier,
                      insideGlass: true,
                      enabled: !streaming,
                      color: t.isDark ? const Color(0xFFD94444) : t.err,
                      foregroundColor: Colors.white,
                      onTap: widget.onRetry!,
                    ),
                  if (showSwitchModelRetry)
                    GrassBagSecondaryGlassButton(
                      label: '换模型重试',
                      icon: CupertinoIcons.cube_box,
                      height: 34,
                      padding: const EdgeInsets.symmetric(horizontal: 12),
                      tier: widget.tier,
                      insideGlass: true,
                      enabled: !streaming,
                      onTap: widget.onSwitchModelAndRetry!,
                    ),
                  if (widget.onRecall != null)
                    GrassBagSecondaryGlassButton(
                      key: const ValueKey('error-turn-recall-btn'),
                      label: '撤回重改',
                      icon: CupertinoIcons.arrow_uturn_left,
                      height: 34,
                      padding: const EdgeInsets.symmetric(horizontal: 12),
                      tier: widget.tier,
                      insideGlass: true,
                      enabled: !streaming,
                      onTap: widget.onRecall!,
                    ),
                  if (widget.onEdit != null)
                    GrassBagSecondaryGlassButton(
                      label: '编辑修改',
                      icon: CupertinoIcons.pencil,
                      height: 34,
                      padding: const EdgeInsets.symmetric(horizontal: 12),
                      tier: widget.tier,
                      insideGlass: true,
                      enabled: !streaming,
                      onTap: widget.onEdit!,
                    ),
                  if (classified.actionKind == 'signin' && widget.onSignIn != null)
                    GrassBagSecondaryGlassButton(
                      label: errSlice.signInActionLabel,
                      icon: CupertinoIcons.person_crop_circle_badge_checkmark,
                      height: 34,
                      padding: const EdgeInsets.symmetric(horizontal: 12),
                      tier: widget.tier,
                      insideGlass: true,
                      onTap: widget.onSignIn!,
                    ),
                  if (classified.actionKind == 'host' && widget.onOpenHost != null)
                    GrassBagSecondaryGlassButton(
                      label: '检查主机',
                      icon: CupertinoIcons.antenna_radiowaves_left_right,
                      height: 34,
                      padding: const EdgeInsets.symmetric(horizontal: 12),
                      tier: widget.tier,
                      insideGlass: true,
                      onTap: widget.onOpenHost!,
                    ),
                  if (classified.actionKind == 'model' &&
                      !showSwitchModelRetry &&
                      widget.onOpenModel != null)
                    GrassBagSecondaryGlassButton(
                      label: '切换模型 / 密钥',
                      icon: CupertinoIcons.sparkles,
                      height: 34,
                      padding: const EdgeInsets.symmetric(horizontal: 12),
                      tier: widget.tier,
                      insideGlass: true,
                      onTap: widget.onOpenModel!,
                    ),
                  if (classified.actionKind == 'compact' && widget.onCompact != null)
                    GrassBagSecondaryGlassButton(
                      label: errSlice.compacting ? '精简中…' : '精简上下文',
                      icon: errSlice.compacting
                          ? null
                          : CupertinoIcons.arrow_down_right_arrow_up_left,
                      height: 34,
                      padding: const EdgeInsets.symmetric(horizontal: 12),
                      tier: widget.tier,
                      insideGlass: true,
                      enabled: !streaming && !errSlice.compacting,
                      onTap: (streaming || errSlice.compacting) ? null : widget.onCompact!,
                    ),
                  GrassBagSecondaryGlassButton(
                    label: _copied ? '已复制' : '复制报错',
                    icon: _copied ? CupertinoIcons.checkmark : CupertinoIcons.doc_on_doc,
                    height: 34,
                    padding: const EdgeInsets.symmetric(horizontal: 12),
                    tier: widget.tier,
                    insideGlass: true,
                    onTap: () => _handleCopy(copyPayload),
                  ),
                  if (widget.onDismiss != null)
                    GrassBagSecondaryGlassButton(
                      label: '移除',
                      icon: CupertinoIcons.xmark,
                      height: 34,
                      padding: const EdgeInsets.symmetric(horizontal: 12),
                      tier: widget.tier,
                      insideGlass: true,
                      enabled: !streaming,
                      onTap: widget.onDismiss!,
                    ),
                ],
              );
            },
          ),
          ),
        ],
      ),
    );
    if (isSolid) return errBody;
    return CustomPaint(
      foregroundPainter: GrassBagFresnelRimPainter(
        isDark: t.isDark,
        borderRadius: 20,
        accent: t.err,
        innerWell: true,
        frosted: widget.tier == GrassBagGlassTier.frosted,
        paintTopSheen: false,
        strokeWidth: 0.55,
      ),
      child: errBody,
    );
  }
}

class _AssistantBody extends StatefulWidget {
  const _AssistantBody({
    super.key,
    required this.turnId,
    this.rawTurnId = '',
    required this.text,
    this.quoteText,
    required this.isStreaming,
    this.startedAtMs,
    this.showFooter = true,
    this.hasPriorProse = false,
    required this.deliverables,
    this.modifiedFiles = const [],
    this.subagentSteps = const [],
    this.completedToolCount = 0,
    this.cancelledPartial = false,
    this.usage,
    this.feedback,
    this.branchInfo,
    this.onSwitchBranch,
    this.isTtsSpeaking = false,
    this.onToggleSpeak,
    required this.onCopy,
    this.onCopyPlainText,
    this.onExportTurnMarkdown,
    this.onQuoteText,
    this.onScrollToTurnTop,
    this.onOpenSubagent,
    this.onFork,
    this.onRecallTurn,
    required this.onFeedback,
    this.onRegenerate,
    this.onSwitchModelAndRetry,
    this.onContinue,
    this.onTypingActiveChanged,
    required this.onDeliverableTap,
  });

  final String turnId;
  final String rawTurnId;
  final String text;
  final String? quoteText;
  final bool isStreaming;
  final int? startedAtMs;
  final bool showFooter;
  final bool hasPriorProse;
  final List<Map<String, dynamic>> deliverables;
  final List<String> modifiedFiles;
  final List<ToolStep> subagentSteps;
  final int completedToolCount;
  final bool cancelledPartial;
  final TurnUsage? usage;
  final String? feedback;
  final BranchSiblingInfo? branchInfo;
  final ValueChanged<int>? onSwitchBranch;
  final bool isTtsSpeaking;
  final VoidCallback? onToggleSpeak;
  final VoidCallback onCopy;
  final VoidCallback? onCopyPlainText;
  final VoidCallback? onExportTurnMarkdown;
  final ValueChanged<String>? onQuoteText;
  final VoidCallback? onScrollToTurnTop;
  final ValueChanged<ToolStep>? onOpenSubagent;
  final VoidCallback? onFork;
  final VoidCallback? onRecallTurn;
  final ValueChanged<String> onFeedback;
  final VoidCallback? onRegenerate;
  final VoidCallback? onSwitchModelAndRetry;
  final VoidCallback? onContinue;
  final ValueChanged<bool>? onTypingActiveChanged;
  final ValueChanged<Map<String, dynamic>> onDeliverableTap;

  @override
  State<_AssistantBody> createState() => _AssistantBodyState();
}

enum _MdBlockKind { code, math, heading, hr, table, quote, bullet, image, footnote, paragraph }

class _RawMdBlock {
  const _RawMdBlock({
    required this.kind,
    required this.raw,
    this.lang = '',
    this.level = 0,
    this.marker = '',
    this.indent = 0.0,
    this.body = '',
    this.imageUrl = '',
    this.taskChecked,
    this.tableLines = const [],
  });

  final _MdBlockKind kind;
  final String raw;
  final String lang;
  final int level;
  final String marker;
  final double indent;
  final String body;
  final String imageUrl;
  final bool? taskChecked;
  final List<String> tableLines;
}

class _CachedMdBlock {
  const _CachedMdBlock({
    required this.kind,
    required this.raw,
    required this.hasCursor,
    required this.widget,
    required this.recognizers,
  });

  final _MdBlockKind kind;
  final String raw;
  final bool hasCursor;
  final Widget widget;
  final List<TapGestureRecognizer> recognizers;

  void dispose() {
    for (final r in recognizers) {
      r.dispose();
    }
  }
}

enum _MdImageKind { http, data, workspace }

final RegExp _kWorkspaceImageExtRe = RegExp(
  r'\.(?:png|jpe?g|webp|gif|bmp)$',
  caseSensitive: false,
);
final RegExp _kLinkTitleSuffixRe = RegExp(r'''\s+(?:"[^"]*"|'[^']*')\s*$''');
final RegExp _kWindowsFileUriPathRe = RegExp(r'^/[A-Za-z]:/');

/// Decodes a `file://` URI into a local filesystem path, leaving non-`file://` inputs intact.
@visibleForTesting
String decodeMarkdownFileUriForTest(String raw) => _decodeMarkdownFileUri(raw);

String _decodeMarkdownFileUri(String raw) {
  final lower = raw.toLowerCase();
  if (!lower.startsWith('file://')) return raw;
  final stripped = lower.startsWith('file://localhost/')
      ? raw.substring('file://localhost'.length)
      : raw.substring('file://'.length);
  String decoded;
  try {
    decoded = Uri.decodeFull(stripped);
  } catch (_) {
    decoded = stripped;
  }
  if (_kWindowsFileUriPathRe.hasMatch(decoded)) {
    decoded = decoded.substring(1);
  }
  return decoded;
}

/// Unwraps a CommonMark link/image destination from inside `(...)`, stripping
/// optional `"title"` / `'title'` suffixes and surrounding `<...>` angle brackets.
@visibleForTesting
String normalizeMarkdownLinkDestinationForTest(String rawInner) =>
    _normalizeMarkdownLinkDestination(rawInner);

String _normalizeMarkdownLinkDestination(String rawInner) {
  final trimmed = rawInner.trim();
  if (trimmed.isEmpty) return '';
  if (trimmed.startsWith('<')) {
    var i = 1;
    final buf = StringBuffer();
    var closed = false;
    while (i < trimmed.length) {
      final c = trimmed[i];
      if (c == r'\' && i + 1 < trimmed.length) {
        final next = trimmed[i + 1];
        if (next == '<' || next == '>' || next == r'\') {
          buf.write(next);
        } else {
          buf.write(c);
          buf.write(next);
        }
        i += 2;
        continue;
      }
      if (c == '>') {
        closed = true;
        i++;
        break;
      }
      if (c == '<' || c == '\n') return '';
      buf.write(c);
      i++;
    }
    if (!closed) return '';
    final tail = trimmed.substring(i).trim();
    if (tail.isNotEmpty) {
      final isQuotedTitle =
          (tail.length >= 2 && tail.startsWith('"') && tail.endsWith('"')) ||
          (tail.length >= 2 && tail.startsWith("'") && tail.endsWith("'"));
      if (!isQuotedTitle) return '';
    }
    return buf.toString().trim();
  }
  return trimmed.replaceFirst(_kLinkTitleSuffixRe, '').trim();
}

({ _MdImageKind kind, String url })? _classifyMarkdownImageDestination(String rawInner) {
  final dest = _normalizeMarkdownLinkDestination(rawInner);
  if (dest.isEmpty) return null;
  final lower = dest.toLowerCase();
  if (lower.startsWith('http://') || lower.startsWith('https://')) {
    return (kind: _MdImageKind.http, url: dest);
  }
  if (lower.startsWith('data:image/')) {
    return (kind: _MdImageKind.data, url: dest);
  }
  if (lower.startsWith('file://')) {
    final filePath = _decodeMarkdownFileUri(dest);
    if (_kWorkspaceImageExtRe.hasMatch(filePath)) {
      return (kind: _MdImageKind.workspace, url: filePath);
    }
    return null;
  }
  if (!dest.contains('://') && _kWorkspaceImageExtRe.hasMatch(dest)) {
    return (kind: _MdImageKind.workspace, url: dest);
  }
  return null;
}

@visibleForTesting
({String alt, String url})? parseStandaloneMarkdownImageForTest(String line) =>
    _AssistantBodyState._tryParseStandaloneMarkdownImage(line);

class _AssistantBodyState extends State<_AssistantBody>
    with SingleTickerProviderStateMixin {
  static final RegExp _openFenceRe = RegExp(r'^(`{3,}|~{3,})(.*)$');
  static final RegExp _headingPattern = RegExp(r'^(#{1,6})\s+(.+)$');
  static final RegExp _hrPattern = RegExp(r'^([-*_])(?:\s*\1){2,}$');
  static final RegExp _tableSepPattern = RegExp(r'^\|?[\s:]*-+[\s:]*(?:\|[\s:]*-+[\s:]*)*\|?$');
  // Matches a table separator row mid-stream once at least one `-` cell exists (even with trailing `| ` or `| :`),
  // preventing the table card from violently flickering back to raw pipe text on every column!
  static final RegExp _streamingTableSepPartialRe =
      RegExp(r'^\|?[\s:]*-+[\s:]*(?:\|[\s:\-]*)*$');
  static final RegExp _bulletPattern = RegExp(r'^([-*+•]|\d+[.)])\s+(.+)$');
  static final RegExp _taskPrefixPattern = RegExp(r'^\[([ xX])\]\s+(.*)$');
  static final Map<String, int> _revealedProgressByTurn = <String, int>{};

  bool _copied = false;
  bool _allFilesExpanded = false;
  String _selectedPlainText = '';
  Widget? _cachedRichBody;
  bool? _cachedStreaming;
  bool? _cachedDark;
  GrassBagAccent? _cachedAccent;
  Color? _cachedTextColor;
  Color? _cachedPrimaryColor;
  Color? _cachedCardSolidColor;
  Color? _cachedCodeBgColor;
  Color? _cachedSepColor;
  GrassBagGlassTier? _cachedGlassTier;
  String _activeSearchQuery = '';
  bool _activeSearchIsFocused = false;
  String _cachedSearchQuery = '';
  bool _cachedSearchFocused = false;
  final List<_CachedMdBlock> _settledCachedBlocks = [];
  final List<_CachedMdBlock> _tailCachedBlocks = [];
  final Set<int> _streamedBlockIndices = <int>{};
  final List<TapGestureRecognizer> _fallbackRecognizers = [];
  final List<TapGestureRecognizer> _pendingDisposeRecognizers = [];
  bool _pendingDisposeScheduled = false;
  int _settledLen = 0;
  String _settledHeadAnchor = '';
  String _settledTailAnchor = '';
  int _cachedSettledLen = -1;
  int _cachedVisibleLen = -1;
  String? _cachedSourceText;
  String? _cachedTailText;
  int _lastPrefixScanLen = 0;
  bool _animateActionStripEntrance = false;

  static const int _anchorSampleLen = 24;

  bool _matchesSettledAnchor(String source) {
    if (_settledLen == 0) return true;
    if (source.length < _settledLen) return false;
    if (_settledHeadAnchor.isNotEmpty && !source.startsWith(_settledHeadAnchor)) {
      return false;
    }
    if (_settledTailAnchor.isNotEmpty) {
      final tailStart = _settledLen - _settledTailAnchor.length;
      if (tailStart < 0 || !source.startsWith(_settledTailAnchor, tailStart)) {
        return false;
      }
    }
    return true;
  }

  static bool _fastStartsWithPrev(String next, String prev) {
    if (prev.isEmpty) return true;
    final pLen = prev.length;
    if (next.length < pLen) return false;
    if (pLen <= 64) return next.startsWith(prev);
    // O(1) prefix/mid/tail check avoids O(N) string scan on every streaming chunk!
    final sample = 24;
    if (!next.startsWith(prev.substring(0, sample))) return false;
    final mid = pLen >> 1;
    if (!next.startsWith(prev.substring(mid, mid + sample), mid)) return false;
    final tailStart = pLen - sample;
    return next.startsWith(prev.substring(tailStart), tailStart);
  }

  static void _rememberRevealed(String turnId, int len) {
    if (_revealedProgressByTurn.length > 64 && !_revealedProgressByTurn.containsKey(turnId)) {
      _revealedProgressByTurn.remove(_revealedProgressByTurn.keys.first);
    }
    _revealedProgressByTurn[turnId] = len;
  }

  void _deferDisposeRecognizers(Iterable<TapGestureRecognizer> list) {
    _pendingDisposeRecognizers.addAll(list);
    if (_pendingDisposeScheduled || _pendingDisposeRecognizers.isEmpty) return;
    _pendingDisposeScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _pendingDisposeScheduled = false;
      for (final r in _pendingDisposeRecognizers) {
        r.dispose();
      }
      _pendingDisposeRecognizers.clear();
    });
  }

  void _disposeAllCachedBlocks({bool immediate = false}) {
    for (final b in _settledCachedBlocks) {
      if (immediate) {
        b.dispose();
      } else {
        _deferDisposeRecognizers(b.recognizers);
      }
    }
    _settledCachedBlocks.clear();
    for (final b in _tailCachedBlocks) {
      if (immediate) {
        b.dispose();
      } else {
        _deferDisposeRecognizers(b.recognizers);
      }
    }
    _tailCachedBlocks.clear();
    if (immediate) {
      for (final r in _fallbackRecognizers) {
        r.dispose();
      }
      for (final r in _pendingDisposeRecognizers) {
        r.dispose();
      }
      _pendingDisposeRecognizers.clear();
    } else {
      _deferDisposeRecognizers(_fallbackRecognizers);
    }
    _fallbackRecognizers.clear();
    _settledLen = 0;
    _settledHeadAnchor = '';
    _settledTailAnchor = '';
    _cachedSettledLen = -1;
    _cachedVisibleLen = -1;
    _cachedSourceText = null;
    _cachedTailText = null;
    _lastPrefixScanLen = 0;
  }

  static int _codePointAt(String s, int index) {
    final cu = s.codeUnitAt(index);
    if (cu >= 0xD800 && cu <= 0xDBFF && index + 1 < s.length) {
      final low = s.codeUnitAt(index + 1);
      if (low >= 0xDC00 && low <= 0xDFFF) {
        return 0x10000 + ((cu - 0xD800) << 10) + (low - 0xDC00);
      }
    }
    return cu;
  }

  static int _codePointLen(String s, int index) {
    final cu = s.codeUnitAt(index);
    if (cu >= 0xD800 && cu <= 0xDBFF && index + 1 < s.length) {
      final low = s.codeUnitAt(index + 1);
      if (low >= 0xDC00 && low <= 0xDFFF) return 2;
    }
    return 1;
  }

  static bool _isCombiningOrEmojiExtend(int cp) {
    return cp == 0xFE0E ||
        cp == 0xFE0F ||
        cp == 0x20E3 ||
        (cp >= 0x1F3FB && cp <= 0x1F3FF) || // Emoji skin tones
        (cp >= 0x0300 && cp <= 0x036F) || // Combining diacritics
        (cp >= 0x1AB0 && cp <= 0x1AFF) ||
        (cp >= 0x1DC0 && cp <= 0x1DFF) ||
        (cp >= 0x20D0 && cp <= 0x20FF) ||
        (cp >= 0xFE20 && cp <= 0xFE2F) ||
        (cp >= 0xE0020 && cp <= 0xE007F); // Tag sequence (subdivision flags)
  }

  static bool _isRegionalIndicator(int cp) => cp >= 0x1F1E6 && cp <= 0x1F1FF;

  /// Advances [pos] past any incomplete UTF-16 surrogate pair, regional-indicator flag pair,
  /// ZWJ sequence, skin-tone modifier, variation selector, or combining mark so multi-codepoint
  /// emoji and accented characters NEVER split mid-cluster during streaming!
  static int _advancePastGraphemeCluster(String text, int pos, int targetLen) {
    var next = pos.clamp(0, targetLen);
    if (next <= 0 || next >= targetLen) return next;
    // 1. Never split a UTF-16 surrogate pair.
    final prevCu = text.codeUnitAt(next - 1);
    if (prevCu >= 0xD800 && prevCu <= 0xDBFF) {
      next++;
      if (next >= targetLen) return targetLen;
    }
    // 2. Keep Regional Indicator flag pairs atomic (count consecutive RIs before `next`).
    var riStart = next;
    var riCount = 0;
    while (riStart >= 2) {
      final hi = text.codeUnitAt(riStart - 2);
      final lo = text.codeUnitAt(riStart - 1);
      if (hi >= 0xD800 && hi <= 0xDBFF && lo >= 0xDC00 && lo <= 0xDFFF) {
        final cp = 0x10000 + ((hi - 0xD800) << 10) + (lo - 0xDC00);
        if (_isRegionalIndicator(cp)) {
          riCount++;
          riStart -= 2;
          continue;
        }
      }
      break;
    }
    if (riCount.isOdd && next < targetLen && _isRegionalIndicator(_codePointAt(text, next))) {
      next += _codePointLen(text, next);
      if (next >= targetLen) return targetLen;
    }
    // 3. Absorb trailing variation selectors, skin-tone modifiers, combining marks, and ZWJ chains.
    var guard = 0;
    while (next < targetLen && guard++ < 16) {
      final cp = _codePointAt(text, next);
      if (_isCombiningOrEmojiExtend(cp)) {
        next += _codePointLen(text, next);
        continue;
      }
      if (cp == 0x200D /* ZWJ */) {
        next += 1;
        if (next < targetLen) {
          next += _codePointLen(text, next);
        }
        continue;
      }
      // If the previous char itself was a ZWJ, absorb the joined codepoint too.
      if (next > 0 && text.codeUnitAt(next - 1) == 0x200D) {
        next += _codePointLen(text, next);
        continue;
      }
      break;
    }
    return next.clamp(0, targetLen);
  }

  static int _safeInitialReveal(String text) {
    if (text.isEmpty) return 0;
    return _advancePastGraphemeCluster(text, 1, text.length);
  }

  // Smooth 60/120Hz EMA-paced adaptive typewriter engine (Codex-grade liquid cadence)
  late int _revealedLen;
  double _charBudget = 0.0;
  double _incomingRateCps = 72.0;
  int _lastArrivalAtMs = 0;
  int _idleTicks = 0;
  bool _reportedTypingActive = false;
  Duration? _lastEmitElapsed;
  Ticker? _typeTicker;
  Duration? _lastTickElapsed;

  void _syncTypingActiveReport({bool forceFalse = false}) {
    final nextActive = !forceFalse &&
        mounted &&
        (widget.isStreaming || _revealedLen < widget.text.length);
    if (nextActive == _reportedTypingActive) return;
    _reportedTypingActive = nextActive;
    final cb = widget.onTypingActiveChanged;
    if (cb == null) return;
    // Defer notification out of build/initState/didUpdateWidget to keep parent setState clean.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      cb(nextActive);
    });
  }

  @override
  void initState() {
    super.initState();
    // Completed historical turns mount at 100% immediately (zero replay!).
    // Streaming turns restore prior progress if remounted after scrolling out & back,
    // and reveal at least 1 full grapheme on Frame 0 so the assistant block never collapses.
    if (widget.isStreaming) {
      _animateActionStripEntrance = true;
      _lastArrivalAtMs = DateTime.now().millisecondsSinceEpoch;
      final prev = _revealedProgressByTurn[widget.turnId] ?? 0;
      if (prev > 0) {
        _revealedLen = prev.clamp(0, widget.text.length);
      } else if (widget.text.length > 64) {
        // Switching back to an already-populated live stream: snap to the live frontier
        // so users don't watch hundreds of already-generated chars replay from char 1!
        _revealedLen = widget.text.length;
        _rememberRevealed(widget.turnId, _revealedLen);
      } else {
        _revealedLen = _safeInitialReveal(widget.text);
      }
    } else {
      _revealedLen = widget.text.length;
    }
    if (widget.isStreaming && _revealedLen < widget.text.length) {
      _startTypeTicker();
    }
    _syncTypingActiveReport();
  }

  @override
  void didUpdateWidget(covariant _AssistantBody oldWidget) {
    super.didUpdateWidget(oldWidget);
    final targetLen = widget.text.length;
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    var snappedBackgroundGap = false;
    if (oldWidget.turnId != widget.turnId) {
      _disposeAllCachedBlocks();
      _streamedBlockIndices.clear();
      _incomingRateCps = 72.0;
      _lastArrivalAtMs = widget.isStreaming ? nowMs : 0;
      _idleTicks = 0;
      if (widget.isStreaming) {
        final prev = _revealedProgressByTurn[widget.turnId] ?? 0;
        if (prev > 0) {
          _revealedLen = prev.clamp(0, targetLen);
        } else if (targetLen > 64) {
          _revealedLen = targetLen;
          _rememberRevealed(widget.turnId, _revealedLen);
        } else {
          _revealedLen = _safeInitialReveal(widget.text);
        }
      } else {
        _revealedLen = targetLen;
      }
      _charBudget = 0.0;
    } else if (targetLen == 0) {
      // Narration promoted to step / cleared -> purge stale progress so the final reply types cleanly!
      _disposeAllCachedBlocks();
      _streamedBlockIndices.clear();
      _revealedLen = 0;
      _charBudget = 0.0;
      _incomingRateCps = 72.0;
      _lastArrivalAtMs = 0;
      _idleTicks = 0;
      _revealedProgressByTurn.remove(widget.turnId);
    } else if (oldWidget.text != widget.text) {
      final isPureAppend = oldWidget.text.isNotEmpty &&
          targetLen >= oldWidget.text.length &&
          _fastStartsWithPrev(widget.text, oldWidget.text);
      if (!isPureAppend &&
          (targetLen < _revealedLen ||
              (oldWidget.text.isNotEmpty &&
                  _revealedLen > 0 &&
                  !_fastStartsWithPrev(
                    widget.text,
                    oldWidget.text.substring(0, _revealedLen.clamp(0, oldWidget.text.length)),
                  )))) {
        // If text shrank or replaced completely (e.g. narration promoted to step), snap cleanly.
        _disposeAllCachedBlocks();
        _revealedLen = targetLen;
        _charBudget = 0.0;
        _rememberRevealed(widget.turnId, _revealedLen);
      } else {
        final deltaChars = targetLen - oldWidget.text.length;
        if (widget.isStreaming && deltaChars > 0) {
          final dtMs = _lastArrivalAtMs > 0 ? (nowMs - _lastArrivalAtMs) : 0;
          if (dtMs > 1200 && (targetLen - _revealedLen) > 240) {
            // App resumed from background or large reconnect snapshot arrived -> snap instantly
            // instead of replaying thousands of buffered characters!
            _revealedLen = targetLen;
            _charBudget = 0.0;
            _rememberRevealed(widget.turnId, _revealedLen);
            snappedBackgroundGap = true;
          } else if (dtMs >= 10 && dtMs <= 1200) {
            final instRate = (deltaChars * 1000.0 / dtMs).clamp(18.0, 1600.0);
            _incomingRateCps = _incomingRateCps * 0.72 + instRate * 0.28;
          }
          _lastArrivalAtMs = nowMs;
          _idleTicks = 0;
        }
        if (!snappedBackgroundGap && widget.isStreaming && _revealedLen == 0 && targetLen > 0) {
          // First token arrived while streaming -> reveal 1 grapheme immediately so Frame 0 never collapses!
          _revealedLen = _safeInitialReveal(widget.text);
        }
      }
    } else if (widget.isStreaming && _revealedLen == 0 && targetLen > 0) {
      _revealedLen = _safeInitialReveal(widget.text);
    }
    final stillRevealingCompletedTail = !widget.isStreaming &&
        !oldWidget.isStreaming &&
        (_typeTicker?.isActive == true) &&
        _revealedLen < targetLen &&
        (oldWidget.text == widget.text || _fastStartsWithPrev(widget.text, oldWidget.text));
    if (mounted && GrassBagMotion.reduceMotion(context)) {
      _revealedLen = targetLen;
      _revealedProgressByTurn.remove(widget.turnId);
      _stopTypeTicker();
    } else if (!widget.isStreaming && !oldWidget.isStreaming && !stillRevealingCompletedTail) {
      // Static completed turn update -> show immediately (without snapping an active
      // post-turn typewriter catch-up tail during session reconcile!).
      _revealedLen = targetLen;
      _revealedProgressByTurn.remove(widget.turnId);
      _stopTypeTicker();
    } else if (oldWidget.isStreaming &&
        !widget.isStreaming &&
        (widget.cancelledPartial || (targetLen - _revealedLen) > 360)) {
      // User tapped Stop OR a huge final tail arrived on completion -> snap cleanly immediately!
      _revealedLen = targetLen;
      _revealedProgressByTurn.remove(widget.turnId);
      _stopTypeTicker();
    } else if (_revealedLen < targetLen) {
      _startTypeTicker();
    } else if (!widget.isStreaming && _revealedLen >= targetLen) {
      _revealedProgressByTurn.remove(widget.turnId);
      _stopTypeTicker();
    }
    _syncTypingActiveReport();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final routeActive = ModalRoute.of(context)?.isCurrent ?? true;
    final reduced = GrassBagMotion.reduceMotion(context);
    if (reduced) {
      if (_revealedLen < widget.text.length) {
        _revealedLen = widget.text.length;
      }
      _stopTypeTicker();
    } else if (!routeActive) {
      _stopTypeTicker();
    } else if (_revealedLen < widget.text.length) {
      _startTypeTicker();
    }
  }

  @override
  void dispose() {
    if (_reportedTypingActive) {
      _reportedTypingActive = false;
      final cb = widget.onTypingActiveChanged;
      if (cb != null) {
        WidgetsBinding.instance.addPostFrameCallback((_) => cb(false));
      }
    }
    if (widget.isStreaming && _revealedLen > 0 && widget.text.isNotEmpty) {
      _rememberRevealed(widget.turnId, _revealedLen);
    } else if (widget.text.isEmpty) {
      _revealedProgressByTurn.remove(widget.turnId);
    }
    _typeTicker?.dispose();
    _disposeAllCachedBlocks(immediate: true);
    super.dispose();
  }

  void _startTypeTicker() {
    _typeTicker ??= createTicker(_onTypeTick);
    _idleTicks = 0;
    if (!_typeTicker!.isActive) {
      _lastTickElapsed = null;
      _typeTicker!.start();
    }
  }

  void _stopTypeTicker() {
    if (_typeTicker != null && _typeTicker!.isActive) {
      _typeTicker!.stop();
    }
    _lastTickElapsed = null;
    _lastEmitElapsed = null;
    _charBudget = 0.0;
    _idleTicks = 0;
  }

  void _onTypeTick(Duration elapsed) {
    if (!mounted) {
      _stopTypeTicker();
      return;
    }
    final prev = _lastTickElapsed;
    _lastTickElapsed = elapsed;
    final dtSec = prev == null
        ? 0.016
        : ((elapsed - prev).inMicroseconds / 1000000.0).clamp(0.004, 0.05);

    final targetLen = widget.text.length;
    final lag = targetLen - _revealedLen;
    if (lag <= 0) {
      // Keep ticker & fractional budget alive briefly (~80ms / 5 ticks) between live WS frames
      // so micro-pauses in token arrival never cause stop-start staccato beats!
      if (widget.isStreaming && _idleTicks < 5) {
        _idleTicks++;
        return;
      }
      _stopTypeTicker();
      _syncTypingActiveReport();
      return;
    }
    _idleTicks = 0;

    // EMA-paced liquid token cadence (Codex / Claude iOS feel):
    // matches actual model output velocity with gentle lag spring (never drains-and-stalls on
    // slow reasoning models, never lags behind on fast burst streams, and finishes within ~220ms!).
    final charsPerSec = widget.isStreaming
        ? math.max(22.0, _incomingRateCps * 1.08 + lag * 6.5).clamp(22.0, 1800.0)
        : math.max(480.0, lag / 0.22).clamp(480.0, 4800.0);
    _charBudget += charsPerSec * dtSec;
    final step = _charBudget.floor();
    if (step <= 0) return;

    // Adaptive pacing: keep crisp 60Hz (15.5ms) for normal prose when cool, and smoothly
    // step down to ~35Hz (28.5ms) / ~24Hz (42ms) during long open code/table tails or
    // device thermal relief so Flutter never re-layouts 300-line paragraphs at 60Hz!
    final unsettledTailLen = _revealedLen - _settledLen;
    final thermalLevel = GrassBagGlassConfig.thermalReliefLevel;
    final int minEmitUs;
    if (thermalLevel >= 2 || unsettledTailLen > 5000) {
      minEmitUs = 42000;
    } else if (thermalLevel >= 1 || unsettledTailLen > 1800) {
      minEmitUs = 28500;
    } else {
      minEmitUs = 15500;
    }
    if (_lastEmitElapsed != null &&
        (elapsed - _lastEmitElapsed!).inMicroseconds < minEmitUs &&
        _revealedLen + step < targetLen) {
      return;
    }
    _lastEmitElapsed = elapsed;

    final nextLen = _snapRevealBoundary(
      widget.text,
      (_revealedLen + step).clamp(0, targetLen),
      targetLen,
    );
    final actualDelta = nextLen - _revealedLen;
    _charBudget = (_charBudget - actualDelta).clamp(-4.0, 64.0);
    if (nextLen != _revealedLen) {
      _rememberRevealed(widget.turnId, nextLen);
      setState(() {
        _revealedLen = nextLen;
      });
    }
    if (_revealedLen >= targetLen && !widget.isStreaming) {
      _revealedProgressByTurn.remove(widget.turnId);
      _stopTypeTicker();
      _syncTypingActiveReport();
    }
  }

  /// Snaps streaming frontier cleanly to full Unicode grapheme clusters (surrogates, ZWJ emoji,
  /// flags, skin tones, variation selectors, combining marks), paired Markdown delimiters
  /// (`**`, `__`, `~~`, `$$`, `` `` ``), and short ASCII word tails (<=4 chars) so words &
  /// inline formatting materialize smoothly without mid-word/mid-emoji/mid-syntax flicker.
  static int _snapRevealBoundary(String text, int rawNext, int targetLen) {
    var next = _advancePastGraphemeCluster(text, rawNext, targetLen);
    if (next <= 0 || next >= targetLen) return next;
    // Keep paired 2-char Markdown delimiters atomic (`**`, `__`, `~~`, `$$`, `` `` ``).
    final cBefore = text.codeUnitAt(next - 1);
    final cAt = text.codeUnitAt(next);
    if (cBefore == cAt &&
        (cBefore == 0x2A /* * */ ||
            cBefore == 0x5F /* _ */ ||
            cBefore == 0x7E /* ~ */ ||
            cBefore == 0x24 /* $ */ ||
            cBefore == 0x60 /* ` */)) {
      next++;
      if (next >= targetLen) return targetLen;
    }
    // Snap short remaining ASCII word tail (<=4 alnum chars) so words pop cleanly whole.
    bool isAsciiWord(int cu) =>
        (cu >= 0x30 && cu <= 0x39) ||
        (cu >= 0x41 && cu <= 0x5A) ||
        (cu >= 0x61 && cu <= 0x7A);
    if (isAsciiWord(text.codeUnitAt(next - 1)) && isAsciiWord(text.codeUnitAt(next))) {
      var look = next;
      final limit = math.min(targetLen, next + 4);
      while (look < limit && isAsciiWord(text.codeUnitAt(look))) {
        look++;
      }
      if (look >= targetLen || !isAsciiWord(text.codeUnitAt(look))) {
        next = look;
      }
    }
    return _advancePastGraphemeCluster(text, next, targetLen);
  }

  static bool _isClosingFence(String trimmedLine, String fenceChar, int fenceLen) {
    if (trimmedLine.length < fenceLen) return false;
    var count = 0;
    while (count < trimmedLine.length && trimmedLine[count] == fenceChar) {
      count++;
    }
    if (count < fenceLen) return false;
    return trimmedLine.substring(count).trim().isEmpty;
  }

  static final RegExp _incompleteLinkTailRe = RegExp(r'(!?)\[([^\]\n]+)\]\([^)\n]*$');
  static final RegExp _incompleteBlockStarterRe = RegExp(
    r'^(?:#{1,6}\s*|-{1,2}|\*{1,2}|_{1,2}|~{1,2}|`{1,2}|>+\s*(?:\[![A-Za-z]*\]?)?|[-*+]\s+(?:\[[ xX]?\]?\s*)?|\d+[.)]\s+)$',
  );
  static final RegExp _partialPipeLessTableSepRe = RegExp(r'^\|?[\s:\-]+$');
  static final RegExp _bareMathEnvOpenRe = RegExp(
    r'^\\begin\{(align\*?|aligned|equation\*?|gather\*?|gathered|multline\*?|pmatrix|bmatrix|Bmatrix|vmatrix|Vmatrix|cases|dcases|array)\}',
  );
  static final RegExp _footnoteDefLineRe = RegExp(r'^\[\^([^\]]+)\]:\s*(.+)$');
  static final RegExp _bareCurrencyAmountRe =
      RegExp(r'^\d[\d,.]*(?:\s*(?:k|m|b|万|亿|元|美元|USD))?$', caseSensitive: false);

  /// Stabilize dangling unclosed block & inline syntax at the streaming tail
  /// (`**`, `__`, `*`, `_`, `***`, `` ` ``, `~~`, `$...$`, `\(...\)`, `[label](url`,
  /// GFM table separators, partial code/math fences) using a LIFO delimiter stack so tokens
  /// render styled smoothly with ZERO raw-syntax flash on spaces, nested markers, or card flicker.
  static String _stabilizeStreamingText(String raw, [int settledOffset = 0]) {
    if (raw.isEmpty) return raw;
    String? openChar;
    var openLen = 0;
    var openFenceLineStart = -1;
    var inMathBlock = false;
    var mathBlockLineStart = -1;
    var mathBlockCloser = r'$$';
    var pos = settledOffset.clamp(0, raw.length);
    final rawLen = raw.length;
    var lastLineStart = pos;
    while (pos < rawLen) {
      final nl = raw.indexOf('\n', pos);
      final end = nl < 0 ? rawLen : nl;
      lastLineStart = pos;
      final rawLine = raw.substring(pos, end);
      final t = rawLine.trimLeft();
      final exactTrim = rawLine.trim();
      if (openChar == null && !inMathBlock) {
        final m = _openFenceRe.firstMatch(t);
        if (m != null) {
          final f = m.group(1)!;
          final info = m.group(2) ?? '';
          if (!(f[0] == '`' && info.contains('`'))) {
            openChar = f[0];
            openLen = f.length;
            openFenceLineStart = pos;
          }
        } else if (exactTrim.startsWith(r'$$') && !exactTrim.substring(2).contains(r'$$')) {
          inMathBlock = true;
          mathBlockLineStart = pos;
          mathBlockCloser = r'$$';
        } else if (exactTrim.startsWith(r'\[') && !exactTrim.substring(2).contains(r'\]')) {
          inMathBlock = true;
          mathBlockLineStart = pos;
          mathBlockCloser = r'\]';
        } else if (exactTrim.startsWith(r'\begin{')) {
          final envM = _bareMathEnvOpenRe.firstMatch(exactTrim);
          if (envM != null) {
            final closer = '\\end{${envM.group(1)!}}';
            if (!exactTrim.contains(closer)) {
              inMathBlock = true;
              mathBlockLineStart = pos;
              mathBlockCloser = closer;
            }
          }
        }
      } else if (inMathBlock) {
        if (exactTrim.contains(mathBlockCloser)) {
          inMathBlock = false;
          mathBlockLineStart = -1;
        }
      } else if (_isClosingFence(t, openChar!, openLen)) {
        openChar = null;
        openLen = 0;
        openFenceLineStart = -1;
      }
      if (nl < 0) break;
      pos = nl + 1;
    }

    // 1. Inside an open fenced code block:
    //    - If still streaming the opening fence header line (` ```da` with no `\n` yet),
    //      hold it cleanly so a half-typed language badge doesn't flash an empty code card!
    //    - Strip a half-typed closing fence (`\n`` `) so literal backticks never flash!
    if (openChar != null) {
      if (lastLineStart == openFenceLineStart) {
        return openFenceLineStart > 0 ? raw.substring(0, openFenceLineStart - 1) : '';
      }
      final lastLine = raw.substring(lastLineStart);
      final lt = lastLine.trimLeft();
      if (lastLineStart > settledOffset &&
          lt.isNotEmpty &&
          lt.length < openLen &&
          lt.split('').every((c) => c == openChar)) {
        return raw.substring(0, lastLineStart > 0 ? lastLineStart - 1 : 0);
      }
      return raw;
    }

    // 2. Inside an open display math block:
    //    - Hold bare `$$` or `\[` opener line until formula body arrives (no empty math card flash!)
    //    - Strip trailing single `$` or `\` partial closer on subsequent lines.
    if (inMathBlock) {
      final mathOpenLine = raw.substring(mathBlockLineStart).trim();
      if (lastLineStart == mathBlockLineStart &&
          (mathOpenLine == r'$$' || mathOpenLine == r'\[')) {
        return mathBlockLineStart > 0 ? raw.substring(0, mathBlockLineStart - 1) : '';
      }
      final bodyAfterOpener = raw.substring(mathBlockLineStart + 2).trim();
      if (bodyAfterOpener.isEmpty) {
        return mathBlockLineStart > 0 ? raw.substring(0, mathBlockLineStart - 1) : '';
      }
      final lastLine = raw.substring(lastLineStart).trim();
      if ((mathBlockCloser == r'$$' && lastLine == r'$') ||
          (mathBlockCloser == r'\]' && lastLine == r'\')) {
        return raw.substring(0, lastLineStart > 0 ? lastLineStart - 1 : 0);
      }
      return raw;
    }

    // 3. Stabilize prose / table tail on the last line.
    final lastNl = raw.lastIndexOf('\n');
    final prefix = lastNl >= 0 ? raw.substring(0, lastNl + 1) : '';
    var tail = lastNl >= 0 ? raw.substring(lastNl + 1) : raw;
    final tailTrim = tail.trim();

    // 3a. GFM table streaming protection (handles BOTH piped `| a | b |` AND pipe-less `a | b`!):
    if (lastNl > 0) {
      final prevNl = raw.lastIndexOf('\n', lastNl - 1);
      final prevLine = raw.substring(prevNl + 1, lastNl).trim();
      if (prevLine.contains('|') && !_hrPattern.hasMatch(prevLine)) {
        if (tailTrim == '|' ||
            tailTrim == '| -' ||
            tailTrim == '| :' ||
            tailTrim == '| :-' ||
            (!tailTrim.contains('|') && _partialPipeLessTableSepRe.hasMatch(tailTrim))) {
          // Hold bare `|` or pipe-less `---` separator prefix until `|` arrives (zero <Divider> flash!)
          return raw.substring(0, lastNl);
        }
        if (_streamingTableSepPartialRe.hasMatch(tailTrim) &&
            !_tableSepPattern.hasMatch(tailTrim)) {
          // Close trailing partial cell (`| ` or `| :`) cleanly so table card never unmounts!
          final cleaned = tailTrim.replaceFirst(RegExp(r'\|[\s:]*$'), '|');
          if (_tableSepPattern.hasMatch(cleaned)) {
            return '$prefix$cleaned';
          }
          return raw.substring(0, lastNl);
        }
      }
    }

    // 3b. Hold bare line-start block tokens (`#`, `- `, `1. `, `> `, `> [!`, `- [x]`, `**`, `~~`) until content arrives.
    if (tailTrim.isNotEmpty && _incompleteBlockStarterRe.hasMatch(tailTrim)) {
      return lastNl >= 0 ? raw.substring(0, lastNl) : '';
    }

    // 3c. Sanitize incomplete `[label](https://...` or `![alt](https://...` at the end of the tail
    //     so bare-URL autolink never hijacks half-streamed links and collapses lines when `)` arrives!
    final linkMatch = _incompleteLinkTailRe.firstMatch(tail);
    if (linkMatch != null) {
      final isImg = linkMatch.group(1) == '!';
      final label = linkMatch.group(2) ?? '';
      tail = '${tail.substring(0, linkMatch.start)}${isImg ? '' : label}';
    }

    // 3d. Single-pass LIFO delimiter stack over the active paragraph so nested inline styles
    //     (`***bold italic`, `**bold *italic`, `**bold \`code`, `__bold__`, `_italic_`,
    //     `$x + y`, `\(x+y`) stabilize with ZERO raw-syntax flash even on trailing spaces!
    var paraStart = settledOffset.clamp(0, prefix.length);
    final blankBreak = prefix.lastIndexOf('\n\n');
    if (blankBreak >= paraStart) {
      paraStart = blankBreak + 2;
    }
    final activePara = '${prefix.substring(paraStart)}$tail';
    final stack = <({String kind, int start, int len})>[];

    bool isWs(String c) => c == ' ' || c == '\t' || c == '\n';
    int findInStack(String kind) {
      for (var s = stack.length - 1; s >= 0; s--) {
        if (stack[s].kind == kind) return s;
      }
      return -1;
    }

    var i = 0;
    final pLen = activePara.length;
    while (i < pLen) {
      final ch = activePara[i];
      final topKind = stack.isNotEmpty ? stack.last.kind : null;

      if (topKind == 'code') {
        if (ch == '`') {
          var end = i;
          while (end < pLen && activePara[end] == '`') {
            end++;
          }
          if (end - i == stack.last.len) {
            stack.removeLast();
          }
          i = end;
          continue;
        }
        i++;
        continue;
      }

      if (ch == r'\' && i + 1 < pLen) {
        final nextCh = activePara[i + 1];
        if (topKind != 'parenMath' && topKind != 'dollarMath' && nextCh == '(') {
          stack.add((kind: 'parenMath', start: i, len: 2));
          i += 2;
          continue;
        }
        if (topKind == 'parenMath' && nextCh == ')') {
          stack.removeLast();
          i += 2;
          continue;
        }
        i += 2;
        continue;
      }

      if (topKind == 'parenMath') {
        i++;
        continue;
      }

      if (topKind == 'dollarMath') {
        if (ch == '\n') {
          stack.removeLast();
          i++;
          continue;
        }
        if (ch == r'$') {
          final prevSpace = i > 0 && (activePara[i - 1] == ' ' || activePara[i - 1] == '\t');
          if (!prevSpace) {
            stack.removeLast();
          }
        }
        i++;
        continue;
      }

      if (ch == '`') {
        var end = i;
        while (end < pLen && activePara[end] == '`') {
          end++;
        }
        stack.add((kind: 'code', start: i, len: end - i));
        i = end;
        continue;
      }

      if (ch == r'$') {
        final isDouble = i + 1 < pLen && activePara[i + 1] == r'$';
        if (isDouble) {
          i += 2;
          continue;
        }
        final prevWord = i > 0 && _isWordChar(activePara.codeUnitAt(i - 1));
        final nextSpace = i + 1 < pLen && isWs(activePara[i + 1]);
        final isShellBrace = i + 1 < pLen && activePara[i + 1] == '{';
        if (!prevWord && !nextSpace && !isShellBrace) {
          stack.add((kind: 'dollarMath', start: i, len: 1));
        }
        i++;
        continue;
      }

      // Triple asterisk `***` (bold + italic)
      if (ch == '*' && i + 2 < pLen && activePara[i + 1] == '*' && activePara[i + 2] == '*') {
        final triIdx = findInStack('boldItalic');
        if (triIdx >= 0) {
          stack.removeRange(triIdx, stack.length);
        } else {
          final bIdx = findInStack('boldStar');
          final iIdx = findInStack('italicStar');
          if (bIdx >= 0 && iIdx >= 0) {
            stack.removeRange(math.min(bIdx, iIdx), stack.length);
          } else {
            final nextSpace = i + 3 < pLen && isWs(activePara[i + 3]);
            if (!nextSpace) {
              stack.add((kind: 'boldItalic', start: i, len: 3));
            }
          }
        }
        i += 3;
        continue;
      }

      // Double asterisk `**`
      if (ch == '*' && i + 1 < pLen && activePara[i + 1] == '*') {
        final bIdx = findInStack('boldStar');
        if (bIdx >= 0) {
          final prevSpace = i > 0 && isWs(activePara[i - 1]);
          if (!prevSpace) {
            stack.removeRange(bIdx, stack.length);
          }
        } else {
          final nextSpace = i + 2 < pLen && isWs(activePara[i + 2]);
          if (!nextSpace) {
            stack.add((kind: 'boldStar', start: i, len: 2));
          }
        }
        i += 2;
        continue;
      }

      // Single asterisk `*` (supports nesting inside `**bold**` AND CJK adjacency!)
      if (ch == '*') {
        final iIdx = findInStack('italicStar');
        if (iIdx >= 0) {
          final prevNonSpace = i > 0 && !isWs(activePara[i - 1]);
          if (prevNonSpace) {
            stack.removeRange(iIdx, stack.length);
          }
        } else {
          final prevAllows = i == 0 || !_isWordChar(activePara.codeUnitAt(i - 1));
          final nextAllows = i + 1 == pLen || (!isWs(activePara[i + 1]) && activePara[i + 1] != '*');
          if (prevAllows && nextAllows) {
            stack.add((kind: 'italicStar', start: i, len: 1));
          }
        }
        i++;
        continue;
      }

      // Double underscore `__`
      if (ch == '_' && i + 1 < pLen && activePara[i + 1] == '_') {
        final buIdx = findInStack('boldUnder');
        final prevWord = i > 0 && _isWordChar(activePara.codeUnitAt(i - 1));
        final nextWord = i + 2 < pLen && _isWordChar(activePara.codeUnitAt(i + 2));
        if (buIdx >= 0) {
          final prevSpace = i > 0 && isWs(activePara[i - 1]);
          if (!prevSpace && !nextWord) {
            stack.removeRange(buIdx, stack.length);
          }
        } else {
          final nextSpace = i + 2 < pLen && isWs(activePara[i + 2]);
          if (!prevWord && !nextSpace) {
            stack.add((kind: 'boldUnder', start: i, len: 2));
          }
        }
        i += 2;
        continue;
      }

      // Single underscore `_` (never triggers mid-snake_case!)
      if (ch == '_') {
        final iuIdx = findInStack('italicUnder');
        final prevWord = i > 0 && _isWordChar(activePara.codeUnitAt(i - 1));
        final nextWord = i + 1 < pLen && _isWordChar(activePara.codeUnitAt(i + 1));
        if (iuIdx >= 0) {
          final prevNonSpace = i > 0 && !isWs(activePara[i - 1]);
          if (prevNonSpace && !nextWord) {
            stack.removeRange(iuIdx, stack.length);
          }
        } else {
          final nextAllows = i + 1 == pLen || (!isWs(activePara[i + 1]) && activePara[i + 1] != '_');
          if (!prevWord && nextAllows) {
            stack.add((kind: 'italicUnder', start: i, len: 1));
          }
        }
        i++;
        continue;
      }

      // Strikethrough `~~`
      if (ch == '~' && i + 1 < pLen && activePara[i + 1] == '~') {
        final stIdx = findInStack('strike');
        if (stIdx >= 0) {
          final prevSpace = i > 0 && isWs(activePara[i - 1]);
          if (!prevSpace) {
            stack.removeRange(stIdx, stack.length);
          }
        } else {
          final nextSpace = i + 2 < pLen && isWs(activePara[i + 2]);
          if (!nextSpace) {
            stack.add((kind: 'strike', start: i, len: 2));
          }
        }
        i += 2;
        continue;
      }

      i++;
    }

    if (stack.isEmpty) {
      return '$prefix$tail';
    }

    final basePrefix = prefix.substring(0, paraStart);
    var out = activePara;

    // 1. Strip any empty bare openers sitting right at the streaming frontier (e.g. `Hello **`, `Hello \(`).
    while (stack.isNotEmpty) {
      final top = stack.last;
      final body = out.substring(top.start + top.len);
      if (body.isEmpty) {
        out = out.substring(0, top.start);
        stack.removeLast();
        continue;
      }
      if (top.kind == 'parenMath' && (body.trim().isEmpty || body == r'\')) {
        out = out.substring(0, top.start);
        stack.removeLast();
        continue;
      }
      if (top.kind == 'dollarMath' &&
          (_looksLikeCurrencyNotMath(body.trimRight(), false) ||
              _bareCurrencyAmountRe.hasMatch(body.trim()))) {
        stack.removeLast();
        continue;
      }
      if (top.kind != 'code' && body.trim().isEmpty) {
        out = out.substring(0, top.start);
        stack.removeLast();
        continue;
      }
      break;
    }

    if (stack.isEmpty) {
      return '$basePrefix$out';
    }

    // 2. Close inline code / parenMath first if on top of stack (they preserve internal spaces).
    final closers = StringBuffer();
    if (stack.isNotEmpty && stack.last.kind == 'code') {
      final codeOp = stack.removeLast();
      closers.write('`' * codeOp.len);
    } else if (stack.isNotEmpty && stack.last.kind == 'parenMath') {
      stack.removeLast();
      if (out.endsWith(r'\')) {
        out = out.substring(0, out.length - 1);
      }
      closers.write(r'\)');
    }

    // 3. For formatting & `$` inline math delimiters, lift trailing horizontal spaces OUTSIDE
    //    the synthetic closers so typing a space inside `*italic ` / `**bold ` / `$x + ` NEVER
    //    flashes raw punctuation before the next word arrives!
    var trailingSpace = '';
    if (stack.isNotEmpty && closers.isEmpty) {
      var trimEnd = out.length;
      final minContentEnd = stack.last.start + stack.last.len;
      while (trimEnd > minContentEnd && (out[trimEnd - 1] == ' ' || out[trimEnd - 1] == '\t')) {
        trimEnd--;
      }
      if (trimEnd < out.length) {
        trailingSpace = out.substring(trimEnd);
        out = out.substring(0, trimEnd);
      }
    }

    // 4. Emit remaining closers in strict LIFO order, completing half-typed 2-char closers cleanly!
    while (stack.isNotEmpty) {
      final op = stack.removeLast();
      switch (op.kind) {
        case 'dollarMath':
          closers.write(r'$');
          break;
        case 'boldItalic':
          if (closers.isEmpty && out.endsWith('**') && out.length >= op.start + 5) {
            closers.write('*');
          } else if (closers.isEmpty && out.endsWith('*') && out.length >= op.start + 4) {
            closers.write('**');
          } else {
            closers.write('***');
          }
          break;
        case 'boldStar':
          if (closers.isEmpty &&
              out.endsWith('*') &&
              out.length >= op.start + 3 &&
              out[out.length - 2] != ' ') {
            closers.write('*');
          } else {
            closers.write('**');
          }
          break;
        case 'boldUnder':
          if (closers.isEmpty &&
              out.endsWith('_') &&
              out.length >= op.start + 3 &&
              out[out.length - 2] != ' ') {
            closers.write('_');
          } else {
            closers.write('__');
          }
          break;
        case 'italicStar':
          closers.write('*');
          break;
        case 'italicUnder':
          closers.write('_');
          break;
        case 'strike':
          if (closers.isEmpty &&
              out.endsWith('~') &&
              out.length >= op.start + 3 &&
              out[out.length - 2] != ' ') {
            closers.write('~');
          } else {
            closers.write('~~');
          }
          break;
      }
    }

    return '$basePrefix$out${closers.toString()}$trailingSpace';
  }

  void _handleCopy() {
    widget.onCopy();
    if (!_copied) {
      setState(() => _copied = true);
      Future<void>.delayed(const Duration(milliseconds: 1600), () {
        if (mounted) setState(() => _copied = false);
      });
    }
  }

  static final RegExp _unicodeWordRe = RegExp(r'[\p{L}\p{N}_]', unicode: true);
  static final RegExp _htmlBrTagRe = RegExp(r'<br\s*/?>', caseSensitive: false);

  static bool _isWordChar(int cu) {
    if ((cu >= 0x30 && cu <= 0x39) ||
        (cu >= 0x41 && cu <= 0x5A) ||
        (cu >= 0x61 && cu <= 0x7A) ||
        cu == 0x5F) {
      return true;
    }
    if (cu < 0x80) return false;
    return _unicodeWordRe.hasMatch(String.fromCharCode(cu));
  }

  static bool _isAsciiDigit(int cu) => cu >= 0x30 && cu <= 0x39;

  static final RegExp _currencyProseRe = RegExp(r'^\d[\d,.]*(?:\s+[a-zA-Z\u4e00-\u9fff])');
  static final RegExp _mathOperatorRe = RegExp(r'[\\^_=+*/<>\{\}\[\]\(\)]');

  static bool _looksLikeCurrencyNotMath(String body, bool afterIsDigitOrWord) {
    if (afterIsDigitOrWord) return true;
    // Reject obvious monetary prose like `$5 to $10` or `$19.99 per month` when no LaTeX/math ops exist.
    if (_currencyProseRe.hasMatch(body) && !_mathOperatorRe.hasMatch(body)) {
      return true;
    }
    return false;
  }

  static TapGestureRecognizer _makeUrlRecognizer(
    String url,
    BuildContext? previewContext,
  ) {
    return TapGestureRecognizer()
      ..onTap = () {
        final localTarget = parseLocalDevServerUrl(url);
        if (localTarget != null && previewContext != null && previewContext.mounted) {
          showLivePortPreviewSheet(
            previewContext,
            initialPort: localTarget.port,
            initialPath: localTarget.initialPath,
            externalUrl: localTarget.originalUrl,
          );
          return;
        }
        if (!openUrlInNewTab(url)) {
          if (GrassBagNativeBridge.instance.hasNativeChannel) {
            GrassBagNativeBridge.instance.openExternalUrl(url);
          } else {
            Clipboard.setData(ClipboardData(text: url));
            if (previewContext != null && previewContext.mounted) {
              ProviderScope.containerOf(previewContext, listen: false)
                  .read(appProvider.notifier)
                  .showToast('已复制链接');
            }
          }
        }
      };
  }

  /// Parses inline `**bold**` / `__bold__`, `***bold italic***`, `*italic*` / `_italic_` (with flanking rules),
  /// `~~strike~~`, `$math$` / `$$math$$` (currency-safe & protected from `_` italic mangling!),
  /// `![alt](url)`, `[**rich** label](url)` (balanced parens + recursive inline formatting!),
  /// bare `https://...` autolinks, selection-friendly `` `code` `` & zero-jitter cursor.
  /// Find closing delimiter [delim] starting at [start], skipping backslash escapes and
  /// inline code spans (`` `...` ``) so `**use `a**b` here**` and `$\$5 + x$` parse cleanly!
  static int _findClosingDelim(
    String input,
    int start,
    String delim, {
    bool allowNewline = true,
  }) {
    final len = input.length;
    final dLen = delim.length;
    if (start > len - dLen) return -1;
    // O(1) native indexOf pre-check: immediately bail when streaming partial `*`/`**`/`$` has no closer!
    final firstHit = input.indexOf(delim, start);
    if (firstHit < 0) return -1;
    final delimFirstCu = delim.codeUnitAt(0);
    var scan = start;
    while (scan <= len - dLen) {
      final cu = input.codeUnitAt(scan);
      if (!allowNewline && cu == 0x0A /* '\n' */) return -1;
      if (delimFirstCu == 0x5C /* '\\' */ &&
          cu == 0x5C &&
          (dLen == 1 || input.startsWith(delim, scan))) {
        return scan;
      }
      if (cu == 0x5C /* '\\' */ && scan + 1 < len) {
        scan += 2;
        continue;
      }
      if (cu == 0x60 /* '`' */) {
        var tickEnd = scan;
        while (tickEnd < len && input.codeUnitAt(tickEnd) == 0x60) {
          tickEnd++;
        }
        final tickLen = tickEnd - scan;
        final closeCode = _findExactBacktickClose(input, tickEnd, tickLen);
        if (closeCode >= 0) {
          scan = closeCode + tickLen;
          continue;
        }
        scan = tickEnd;
        continue;
      }
      if (cu == delimFirstCu && (dLen == 1 || input.startsWith(delim, scan))) {
        return scan;
      }
      scan++;
    }
    return -1;
  }

  /// Find an exact run of [tickLen] backticks (not preceded or followed by another backtick).
  static int _findExactBacktickClose(String input, int start, int tickLen) {
    final len = input.length;
    var scan = start;
    while (scan < len) {
      final hit = input.indexOf('`', scan);
      if (hit < 0) return -1;
      var end = hit + 1;
      while (end < len && input.codeUnitAt(end) == 0x60) {
        end++;
      }
      if (end - hit == tickLen) return hit;
      scan = end;
    }
    return -1;
  }

  /// Find balanced `]` matching `[` at [startIdx] (hoisted static helper to avoid per-char closures).
  static int _findBalancedBracketClose(String input, int startIdx) {
    final len = input.length;
    var scan = startIdx;
    var bDepth = 0;
    while (scan < len) {
      final c = input[scan];
      if (c == r'\' && scan + 1 < len) {
        scan += 2;
        continue;
      }
      if (c == '`') {
        var te = scan;
        while (te < len && input[te] == '`') {
          te++;
        }
        final cc = _findExactBacktickClose(input, te, te - scan);
        scan = cc >= 0 ? cc + (te - scan) : te;
        continue;
      }
      if (c == '[') {
        bDepth++;
      } else if (c == ']') {
        if (bDepth == 0) return scan;
        bDepth--;
      } else if (c == '\n') {
        return -1;
      }
      scan++;
    }
    return -1;
  }

  /// Find balanced `)` matching `(` at [startIdx], supporting CommonMark `<...>`
  /// angle-bracket destinations (including spaces/parentheses) and optional `"title"` / `'title'`.
  static int _findBalancedParenClose(String input, int startIdx) {
    final len = input.length;
    var scan = startIdx;
    while (scan < len && (input[scan] == ' ' || input[scan] == '\t')) {
      scan++;
    }
    if (scan < len && input[scan] == '<') {
      scan++;
      var foundCloseAngle = false;
      while (scan < len) {
        final c = input[scan];
        if (c == r'\' && scan + 1 < len) {
          scan += 2;
          continue;
        }
        if (c == '>') {
          foundCloseAngle = true;
          scan++;
          break;
        }
        if (c == '<' || c == '\n') return -1;
        scan++;
      }
      if (!foundCloseAngle) return -1;
      while (scan < len && (input[scan] == ' ' || input[scan] == '\t')) {
        scan++;
      }
      if (scan < len && (input[scan] == '"' || input[scan] == "'")) {
        final quote = input[scan];
        scan++;
        var closedQuote = false;
        while (scan < len) {
          final c = input[scan];
          if (c == r'\' && scan + 1 < len) {
            scan += 2;
            continue;
          }
          if (c == quote) {
            closedQuote = true;
            scan++;
            break;
          }
          if (c == '\n') return -1;
          scan++;
        }
        if (!closedQuote) return -1;
        while (scan < len && (input[scan] == ' ' || input[scan] == '\t')) {
          scan++;
        }
      }
      return (scan < len && input[scan] == ')') ? scan : -1;
    }
    var pDepth = 0;
    String? quote;
    while (scan < len) {
      final c = input[scan];
      if (quote != null) {
        if (c == r'\' && scan + 1 < len) {
          scan += 2;
          continue;
        }
        if (c == quote) {
          quote = null;
        } else if (c == '\n') {
          return -1;
        }
        scan++;
        continue;
      }
      if (c == '(') {
        pDepth++;
      } else if (c == ')') {
        if (pDepth == 0) return scan;
        pDepth--;
      } else if (c == '\n') {
        return -1;
      } else if (c == ' ' || c == '\t') {
        var nextNonWs = scan + 1;
        while (nextNonWs < len && (input[nextNonWs] == ' ' || input[nextNonWs] == '\t')) {
          nextNonWs++;
        }
        if (nextNonWs < len && (input[nextNonWs] == '"' || input[nextNonWs] == "'")) {
          quote = input[nextNonWs];
          scan = nextNonWs + 1;
          continue;
        }
        if (nextNonWs < len && input[nextNonWs] == ')') {
          scan = nextNonWs;
          continue;
        }
        return -1;
      }
      scan++;
    }
    return -1;
  }

  static (String decoded, int consumed)? _tryDecodeHtmlEntity(String input, int i) {
    const table = <String, String>{
      '&amp;': '&',
      '&lt;': '<',
      '&gt;': '>',
      '&quot;': '"',
      '&#39;': "'",
      '&#x27;': "'",
      '&apos;': "'",
      '&nbsp;': ' ',
      '&mdash;': '—',
      '&ndash;': '–',
      '&hellip;': '…',
      '&rarr;': '→',
      '&larr;': '←',
    };
    for (final entry in table.entries) {
      if (input.startsWith(entry.key, i)) {
        return (entry.value, entry.key.length);
      }
    }
    return null;
  }

  static final RegExp _inlineHtmlBrRe = RegExp(r'^<br\s*/?>', caseSensitive: false);

  static List<InlineSpan> _buildMarkdownSpans(
    String input,
    GrassBagTokens t,
    List<TapGestureRecognizer> outRecognizers, {
    bool showCursor = false,
    double caretHeight = 15.0,
    int depth = 0,
    BuildContext? previewContext,
    TapGestureRecognizer? linkRecognizer,
    String searchQuery = '',
    bool isActiveSearchTurn = false,
  }) {
    final String? spanCacheKey = (!showCursor &&
            depth == 0 &&
            linkRecognizer == null &&
            searchQuery.isEmpty &&
            input.length <= 4096 &&
            !input.contains(r'$') &&
            !input.contains(r'\(') &&
            !input.contains(r'\['))
        ? '${t.isDark ? 1 : 0}|${t.accent.index}|$input'
        : null;
    if (spanCacheKey != null) {
      final cached = _lruGet(_mdInlineSpansLru, spanCacheKey);
      if (cached != null) return cached;
    }
    final recCountBefore = outRecognizers.length;
    final spans = <InlineSpan>[];
    final buf = StringBuffer();
    final len = input.length;

    void flushBuf() {
      if (buf.isNotEmpty) {
        final chunk = buf.toString();
        if (searchQuery.isEmpty) {
          spans.add(TextSpan(text: chunk, recognizer: linkRecognizer));
        } else {
          spans.addAll(
            _buildHighlightedTextSpans(
              chunk,
              searchQuery,
              t,
              isActiveTurn: isActiveSearchTurn,
              recognizer: linkRecognizer,
            ),
          );
        }
        buf.clear();
      }
    }

    var i = 0;
    while (i < len) {
      final ch = input[i];

      // Convert `<br>` / `<br/>` tags cleanly into real line breaks across prose, lists & quotes!
      if (ch == '<' && i + 3 < len && (input[i + 1] == 'b' || input[i + 1] == 'B')) {
        final brMatch = _inlineHtmlBrRe.matchAsPrefix(input, i);
        if (brMatch != null) {
          buf.write('\n');
          i = brMatch.end;
          continue;
        }
      }

      // DeepSeek / OpenAI inline/display LaTeX `\(...\)` and `\[...\]` routed through 2D `GrassBagLatexMath`!
      if (ch == r'\' && i + 1 < len && (input[i + 1] == '(' || input[i + 1] == '[')) {
        final isBracket = input[i + 1] == '[';
        final closeToken = isBracket ? r'\]' : r'\)';
        final closeIdx = _findClosingDelim(input, i + 2, closeToken, allowNewline: isBracket);
        if (closeIdx > i + 2) {
          final mathBody = input.substring(i + 2, closeIdx).trim();
          if (mathBody.isNotEmpty) {
            flushBuf();
            final mathMatchedSearch = searchQuery.isNotEmpty &&
                mathBody.toLowerCase().contains(searchQuery.toLowerCase());
            final mathHighlightBg = mathMatchedSearch
                ? _searchMatchHighlightStyle(t, active: isActiveSearchTurn).backgroundColor
                : null;
            final rawCopy = isBracket ? '\\[$mathBody\\]' : '\\($mathBody\\)';
            final useBaseline =
                !isBracket && GrassBagLatexMath.prefersBaselineAlignment(mathBody);
            spans.add(
              WidgetSpan(
                alignment: useBaseline
                    ? PlaceholderAlignment.baseline
                    : PlaceholderAlignment.middle,
                baseline: useBaseline ? TextBaseline.alphabetic : null,
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 1.5),
                  child: GrassBagLatexMath(
                    latex: mathBody,
                    isDisplay: isBracket && mathBody.contains('\n'),
                    fontSize: 14.4,
                    color: t.isDark ? t.primaryHi : t.primary,
                    highlightBackground: mathHighlightBg,
                    selectableCopyText: rawCopy,
                    onCopied: previewContext != null
                        ? () {
                            try {
                              ProviderScope.containerOf(previewContext, listen: false)
                                  .read(appProvider.notifier)
                                  .showToast('已复制 LaTeX 公式');
                            } catch (_) {}
                          }
                        : null,
                  ),
                ),
              ),
            );
            i = closeIdx + 2;
            continue;
          }
        }
      }

      // Escaped markdown punctuation
      if (ch == r'\' && i + 1 < len && r'\`*_{}[]()#+-.!~|$'.contains(input[i + 1])) {
        buf.write(input[i + 1]);
        i += 2;
        continue;
      }

      // Inline/display LaTeX math `$...$` or `$$...$$` — currency-safe, shell `${VAR}`-safe & escape-aware!
      if (ch == r'$') {
        final isDouble = i + 1 < len && input[i + 1] == r'$';
        final prevBlocked = !isDouble && i > 0 && _isWordChar(input.codeUnitAt(i - 1));
        final delim = isDouble ? r'$$' : r'$';
        final start = i + delim.length;
        // Never misparse shell variable expansions like `${HOME}/bin:${PATH}` as inline LaTeX!
        final isShellBraceVar = !isDouble && start < len && input[start] == '{';
        if (!prevBlocked &&
            !isShellBraceVar &&
            start < len &&
            (isDouble || (input[start] != ' ' && input[start] != '\t' && input[start] != r'$'))) {
          final closeIdx = _findClosingDelim(input, start, delim, allowNewline: false);
          if (closeIdx > start && (isDouble || (input[closeIdx - 1] != ' ' && input[closeIdx - 1] != '\t'))) {
            final afterIdx = closeIdx + delim.length;
            final afterIsDigitOrWord = !isDouble &&
                afterIdx < len &&
                (_isAsciiDigit(input.codeUnitAt(afterIdx)) || _isWordChar(input.codeUnitAt(afterIdx)));
            final mathBody = input.substring(start, closeIdx).trim();
            if (mathBody.isNotEmpty &&
                !mathBody.contains('\n') &&
                !mathBody.contains('`') &&
                (isDouble || !_looksLikeCurrencyNotMath(mathBody, afterIsDigitOrWord))) {
              flushBuf();
              final mathMatchedSearch = searchQuery.isNotEmpty &&
                  mathBody.toLowerCase().contains(searchQuery.toLowerCase());
              final mathHighlightBg = mathMatchedSearch
                  ? _searchMatchHighlightStyle(t, active: isActiveSearchTurn).backgroundColor
                  : null;
              final useBaseline = GrassBagLatexMath.prefersBaselineAlignment(mathBody);
              spans.add(
                WidgetSpan(
                  alignment: useBaseline
                      ? PlaceholderAlignment.baseline
                      : PlaceholderAlignment.middle,
                  baseline: useBaseline ? TextBaseline.alphabetic : null,
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 1.5),
                    child: GrassBagLatexMath(
                      latex: mathBody,
                      isDisplay: false,
                      fontSize: 14.4,
                      color: t.isDark ? t.primaryHi : t.primary,
                      highlightBackground: mathHighlightBg,
                      selectableCopyText: '$delim$mathBody$delim',
                      onCopied: previewContext != null
                          ? () {
                              try {
                                ProviderScope.containerOf(previewContext, listen: false)
                                    .read(appProvider.notifier)
                                    .showToast('已复制 LaTeX 公式');
                              } catch (_) {}
                            }
                          : null,
                    ),
                  ),
                ),
              );
              i = closeIdx + delim.length;
              continue;
            }
          }
        }
      }

      // Inline code span `` `code` `` rendered as pure TextSpan WITHOUT invisible NBSP (\u00A0)
      // so copying commands, flags, or paths pastes cleanly into shells & IDEs!
      if (ch == '`') {
        var tickEnd = i;
        while (tickEnd < len && input[tickEnd] == '`') {
          tickEnd++;
        }
        final tickLen = tickEnd - i;
        final closeIdx = _findExactBacktickClose(input, tickEnd, tickLen);
        if (closeIdx > tickEnd) {
          flushBuf();
          final code = input.substring(tickEnd, closeIdx).trim();
          TapGestureRecognizer? codeRecognizer = linkRecognizer;
          if (codeRecognizer == null &&
              previewContext != null &&
              _looksLikeWorkspaceFilePath(code)) {
            final anchor = parseFilePathAnchor(code);
            codeRecognizer = TapGestureRecognizer()
              ..onTap = () {
                if (previewContext.mounted) {
                  showWorkspaceFilePreviewSheet(
                    previewContext,
                    path: anchor.path,
                    initialLine: anchor.startLine,
                    highlightEndLine: anchor.endLine,
                  );
                }
              };
            outRecognizers.add(codeRecognizer);
          }
          final isLinkCode = codeRecognizer != null;
          final linkCodeColor = t.isDark ? t.primaryHi : t.primary;
          final codeStyle = TextStyle(
            fontFamily: 'monospace',
            fontSize: 13,
            fontWeight: FontWeight.w500,
            letterSpacing: 0.1,
            decoration: isLinkCode ? TextDecoration.underline : TextDecoration.none,
            decorationColor: isLinkCode
                ? linkCodeColor.withValues(alpha: 0.48)
                : null,
            color: isLinkCode ? linkCodeColor : t.text,
            backgroundColor: isLinkCode
                ? t.primarySoft
                : (t.isDark
                    ? Color.lerp(t.cardSolid, Colors.white, 0.11)
                    : t.fill2),
          );
          if (searchQuery.isEmpty) {
            spans.add(
              TextSpan(
                text: code,
                recognizer: codeRecognizer,
                style: codeStyle,
              ),
            );
          } else {
            spans.addAll(
              _buildHighlightedTextSpans(
                code,
                searchQuery,
                t,
                isActiveTurn: isActiveSearchTurn,
                baseStyle: codeStyle,
                recognizer: codeRecognizer,
              ),
            );
          }
          i = closeIdx + tickLen;
          continue;
        }
        // Unmatched multi-backtick run: emit entire run literally instead of re-scanning!
        buf.write(input.substring(i, tickEnd));
        i = tickEnd;
        continue;
      }

      // Common HTML entities outside inline code spans (`&amp;`, `&lt;`, `&gt;`, `&quot;`, `&#39;`, `&nbsp;`)
      if (ch == '&') {
        final ent = _tryDecodeHtmlEntity(input, i);
        if (ent != null) {
          buf.write(ent.$1);
          i += ent.$2;
          continue;
        }
      }

      // Inline Markdown image `![alt](https://...)` / `![alt](</tmp/...>)` -> tappable preview link
      if (linkRecognizer == null && ch == '!' && i + 1 < len && input[i + 1] == '[') {
        final closeBracket = _findBalancedBracketClose(input, i + 2);
        if (closeBracket > i + 1 && closeBracket + 1 < len && input[closeBracket + 1] == '(') {
          final closeParen = _findBalancedParenClose(input, closeBracket + 2);
          if (closeParen > closeBracket + 2) {
            final alt = input.substring(i + 2, closeBracket).trim();
            final classifiedImg = _classifyMarkdownImageDestination(
              input.substring(closeBracket + 2, closeParen),
            );
            if (classifiedImg != null) {
              final imgUrl = classifiedImg.url;
              final isHttpImg = classifiedImg.kind == _MdImageKind.http;
              final isDataImg = classifiedImg.kind == _MdImageKind.data;
              final isWorkspaceImg = classifiedImg.kind == _MdImageKind.workspace;
              flushBuf();
              final recognizer = TapGestureRecognizer()
                ..onTap = () {
                  if (previewContext != null && previewContext.mounted) {
                    if (isDataImg) {
                      final comma = imgUrl.indexOf(',');
                      final b64 = comma >= 0 ? imgUrl.substring(comma + 1) : '';
                      final bytes = _decodeBase64Payload(b64);
                      if (bytes.isNotEmpty) {
                        showImagePreviewDialog(
                          previewContext,
                          bytes: bytes,
                          title: alt.isEmpty ? '图片预览' : alt,
                        );
                      }
                    } else if (isWorkspaceImg) {
                      showWorkspaceFilePreviewSheet(
                        previewContext,
                        path: imgUrl,
                        title: alt.isEmpty ? null : alt,
                      );
                    } else {
                      showImagePreviewDialog(
                        previewContext,
                        url: imgUrl,
                        title: alt.isEmpty ? '图片预览' : alt,
                      );
                    }
                  } else if (isHttpImg &&
                      !openUrlInNewTab(imgUrl) &&
                      GrassBagNativeBridge.instance.hasNativeChannel) {
                    GrassBagNativeBridge.instance.openExternalUrl(imgUrl);
                  }
                };
              outRecognizers.add(recognizer);
              spans.add(
                TextSpan(
                  text: '[图片: ${alt.isEmpty ? imgUrl : alt}]',
                  style: TextStyle(
                    color: t.isDark ? t.primaryHi : t.primary,
                    fontWeight: FontWeight.w500,
                    decoration: TextDecoration.underline,
                  ),
                  recognizer: recognizer,
                ),
              );
              i = closeParen + 1;
              continue;
            }
          }
        }
      }

      // Link `[label](url)` — supports `https://`, `file://`, `<...>` angle-bracket paths, and workspace file paths!
      if (linkRecognizer == null && ch == '[') {
        final closeBracket = _findBalancedBracketClose(input, i + 1);
        if (closeBracket > i + 1 && closeBracket + 1 < len && input[closeBracket + 1] == '(') {
          final validEnd = _findBalancedParenClose(input, closeBracket + 2);
          if (validEnd > closeBracket + 2) {
            final linkLabel = input.substring(i + 1, closeBracket);
            final linkUrl = _normalizeMarkdownLinkDestination(
              input.substring(closeBracket + 2, validEnd),
            );
            final lowerLinkUrl = linkUrl.toLowerCase();
            final isWebUrl = lowerLinkUrl.startsWith('http://') || lowerLinkUrl.startsWith('https://');
            final isFileUri = lowerLinkUrl.startsWith('file://');
            final hasOtherUriScheme = !isFileUri &&
                RegExp(r'^[a-zA-Z][a-zA-Z0-9+.-]{1,}:').hasMatch(linkUrl);
            final isFileLink = isFileUri ||
                (linkUrl.isNotEmpty &&
                    !hasOtherUriScheme &&
                    !linkUrl.contains('://') &&
                    !linkUrl.startsWith('#') &&
                    !lowerLinkUrl.startsWith('mailto:') &&
                    (linkUrl.contains('/') ||
                        RegExp(r'\.[a-zA-Z0-9]{1,8}(?:#L\d+(?:-L?\d+)?)?$').hasMatch(linkUrl)));
            if (isWebUrl || isFileLink) {
              flushBuf();
              final TapGestureRecognizer recognizer;
              if (isWebUrl) {
                recognizer = _makeUrlRecognizer(linkUrl, previewContext);
              } else {
                final cleanPath = isFileUri ? _decodeMarkdownFileUri(linkUrl) : linkUrl;
                final anchor = parseFilePathAnchor(cleanPath);
                recognizer = TapGestureRecognizer()
                  ..onTap = () {
                    if (previewContext != null && previewContext.mounted) {
                      showWorkspaceFilePreviewSheet(
                        previewContext,
                        path: anchor.path,
                        title: linkLabel.trim().isNotEmpty ? linkLabel.trim() : null,
                        initialLine: anchor.startLine,
                        highlightEndLine: anchor.endLine,
                      );
                    }
                  };
              }
              outRecognizers.add(recognizer);
              final labelChildren = depth < 4
                  ? _buildMarkdownSpans(
                      linkLabel,
                      t,
                      outRecognizers,
                      depth: depth + 1,
                      previewContext: previewContext,
                      linkRecognizer: recognizer,
                      searchQuery: searchQuery,
                      isActiveSearchTurn: isActiveSearchTurn,
                    )
                  : <InlineSpan>[TextSpan(text: linkLabel, recognizer: recognizer)];
              spans.add(
                TextSpan(
                  style: TextStyle(
                    color: t.isDark ? t.primaryHi : t.primary,
                    fontWeight: FontWeight.w500,
                    decoration: TextDecoration.underline,
                    decorationColor: (t.isDark ? t.primaryHi : t.primary).withValues(alpha: 0.45),
                  ),
                  children: labelChildren,
                ),
              );
              i = validEnd + 1;
              continue;
            }
          }
        }
      }

      // Inline Markdown Footnote reference `[^1]` / `[^note]`
      if (linkRecognizer == null && ch == '[' && i + 2 < len && input[i + 1] == '^') {
        final closeBr = input.indexOf(']', i + 2);
        if (closeBr > i + 2 &&
            closeBr - (i + 2) <= 24 &&
            (closeBr + 1 >= len || input[closeBr + 1] != ':') &&
            !input.substring(i + 2, closeBr).contains(' ') &&
            !input.substring(i + 2, closeBr).contains('\n')) {
          final fnId = input.substring(i + 2, closeBr);
          flushBuf();
          spans.add(
            WidgetSpan(
              alignment: PlaceholderAlignment.top,
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 1.5),
                child: Container(
                  padding: const EdgeInsets.symmetric(horizontal: 4.5, vertical: 0.5),
                  decoration: BoxDecoration(
                    color: t.primarySoft,
                    borderRadius: BorderRadius.circular(5),
                  ),
                  child: Text(
                    fnId,
                    style: TextStyle(
                      fontSize: 9.8,
                      fontWeight: FontWeight.w700,
                      height: 1.2,
                      color: t.isDark ? t.primaryHi : t.primary,
                    ),
                  ),
                ),
              ),
            ),
          );
          i = closeBr + 1;
          continue;
        }
      }

      // Bare URL autolink `https://...` / `http://...`
      if (linkRecognizer == null &&
          ch == 'h' &&
          (i == 0 || !_isWordChar(input.codeUnitAt(i - 1))) &&
          (input.startsWith('https://', i) || input.startsWith('http://', i))) {
        var end = i;
        while (end < len) {
          final c = input[end];
          final cu = input.codeUnitAt(end);
          if (c == ' ' ||
              c == '\n' ||
              c == '\t' ||
              c == '<' ||
              c == '>' ||
              c == '"' ||
              c == "'" ||
              cu >= 0x3000) {
            break;
          }
          end++;
        }
        var url = input.substring(i, end);
        // Strip trailing sentence punctuation while keeping balanced `(...)` in Wikipedia-like URLs
        while (url.isNotEmpty) {
          final last = url[url.length - 1];
          if ('.,;:!?'.contains(last)) {
            url = url.substring(0, url.length - 1);
          } else if (last == ')' && '('.allMatches(url).length < ')'.allMatches(url).length) {
            url = url.substring(0, url.length - 1);
          } else if (last == ']' && '['.allMatches(url).length < ']'.allMatches(url).length) {
            url = url.substring(0, url.length - 1);
          } else {
            break;
          }
        }
        if (url.length > 10) {
          flushBuf();
          final recognizer = _makeUrlRecognizer(url, previewContext);
          outRecognizers.add(recognizer);
          spans.add(
            TextSpan(
              text: url,
              style: TextStyle(
                color: t.isDark ? t.primaryHi : t.primary,
                decoration: TextDecoration.underline,
                decorationColor: (t.isDark ? t.primaryHi : t.primary).withValues(alpha: 0.45),
              ),
              recognizer: recognizer,
            ),
          );
          i += url.length;
          continue;
        }
      }

      // Bare workspace file-path autolink (`app/lib/foo.dart:42:12`, `@lib/bar.dart:L10-L25`)
      if (linkRecognizer == null &&
          previewContext != null &&
          (ch == '@' || ch == '.' || ch == '/' || _isWordChar(input.codeUnitAt(i))) &&
          (i == 0 || (!_isWordChar(input.codeUnitAt(i - 1)) && input[i - 1] != '/' && input[i - 1] != ':'))) {
        final pm = _bareDirectoryFilePathRe.matchAsPrefix(input, i);
        if (pm != null) {
          final matchedPath = pm.group(1)!;
          final rawTarget = matchedPath.startsWith('@') ? matchedPath.substring(1) : matchedPath;
          if (_looksLikeWorkspaceFilePath(rawTarget)) {
            flushBuf();
            final anchor = parseFilePathAnchor(rawTarget);
            final rec = TapGestureRecognizer()
              ..onTap = () {
                if (previewContext.mounted) {
                  showWorkspaceFilePreviewSheet(
                    previewContext,
                    path: anchor.path,
                    initialLine: anchor.startLine,
                    highlightEndLine: anchor.endLine,
                  );
                }
              };
            outRecognizers.add(rec);
            final linkCol = t.isDark ? t.primaryHi : t.primary;
            spans.add(
              TextSpan(
                text: matchedPath,
                recognizer: rec,
                style: TextStyle(
                  fontFamily: 'monospace',
                  fontSize: 13.2,
                  fontWeight: FontWeight.w500,
                  color: linkCol,
                  backgroundColor: t.primarySoft,
                  decoration: TextDecoration.underline,
                  decorationColor: linkCol.withValues(alpha: 0.45),
                ),
              ),
            );
            i += matchedPath.length;
            continue;
          }
        }
      }

      // Bold+Italic `***...***` (must be matched before `**...**`!)
      if (depth < 4 && ch == '*' && i + 2 < len && input[i + 1] == '*' && input[i + 2] == '*') {
        final closeIdx = _findClosingDelim(input, i + 3, '***');
        if (closeIdx > i + 3 && input[i + 3] != ' ') {
          flushBuf();
          final inner = input.substring(i + 3, closeIdx);
          spans.add(
            TextSpan(
              style: TextStyle(
                fontWeight: FontWeight.w600,
                fontStyle: FontStyle.italic,
                color: linkRecognizer == null ? t.text : null,
              ),
              children: _buildMarkdownSpans(
                inner,
                t,
                outRecognizers,
                depth: depth + 1,
                previewContext: previewContext,
                linkRecognizer: linkRecognizer,
                searchQuery: searchQuery,
                isActiveSearchTurn: isActiveSearchTurn,
              ),
            ),
          );
          i = closeIdx + 3;
          continue;
        }
      }

      // Bold `**...**` or `__...__` (supports recursive nested inline spans & inline code!)
      if (depth < 4 &&
          ((ch == '*' && i + 1 < len && input[i + 1] == '*') ||
              (ch == '_' &&
                  i + 1 < len &&
                  input[i + 1] == '_' &&
                  (i == 0 || !_isWordChar(input.codeUnitAt(i - 1)))))) {
        final delim = ch == '*' ? '**' : '__';
        var closeIdx = _findClosingDelim(input, i + 2, delim);
        if (ch == '_' &&
            closeIdx > i + 2 &&
            closeIdx + 2 < len &&
            _isWordChar(input.codeUnitAt(closeIdx + 2))) {
          closeIdx = -1;
        }
        // Handle `**bold *italic***`: when closing `**` is immediately followed by `*`,
        // check if the interior contains an unmatched single `*` so `*italic*` closes first!
        if (ch == '*' &&
            closeIdx > i + 2 &&
            closeIdx + 2 < len &&
            input[closeIdx + 2] == '*') {
          final candidateInner = input.substring(i + 2, closeIdx);
          var singleStarCount = 0;
          for (var s = 0; s < candidateInner.length; s++) {
            if (candidateInner[s] == '*') {
              if ((s == 0 || candidateInner[s - 1] != '*') &&
                  (s + 1 >= candidateInner.length || candidateInner[s + 1] != '*')) {
                singleStarCount++;
              }
            }
          }
          if (singleStarCount.isOdd) {
            closeIdx += 1;
          }
        }
        if (closeIdx > i + 2 && input[i + 2] != ' ') {
          flushBuf();
          final inner = input.substring(i + 2, closeIdx);
          spans.add(
            TextSpan(
              style: TextStyle(
                fontWeight: FontWeight.w600,
                color: linkRecognizer == null ? t.text : null,
              ),
              children: _buildMarkdownSpans(
                inner,
                t,
                outRecognizers,
                depth: depth + 1,
                previewContext: previewContext,
                linkRecognizer: linkRecognizer,
                searchQuery: searchQuery,
                isActiveSearchTurn: isActiveSearchTurn,
              ),
            ),
          );
          i = closeIdx + 2;
          continue;
        }
      }

      // Strikethrough `~~...~~`
      if (depth < 4 && ch == '~' && i + 1 < len && input[i + 1] == '~') {
        final closeIdx = _findClosingDelim(input, i + 2, '~~');
        if (closeIdx > i + 2 && input[i + 2] != ' ') {
          flushBuf();
          final inner = input.substring(i + 2, closeIdx);
          spans.add(
            TextSpan(
              style: TextStyle(
                decoration: TextDecoration.lineThrough,
                color: linkRecognizer == null ? t.text3 : null,
              ),
              children: _buildMarkdownSpans(
                inner,
                t,
                outRecognizers,
                depth: depth + 1,
                previewContext: previewContext,
                linkRecognizer: linkRecognizer,
                searchQuery: searchQuery,
                isActiveSearchTurn: isActiveSearchTurn,
              ),
            ),
          );
          i = closeIdx + 2;
          continue;
        }
      }

      // Italic `*...*` or `_..._` — skips escaped chars, inline code & multi-char `**`/`__` runs
      // so nested `*italic **bold** italic*` renders cleanly!
      if (depth < 4 && (ch == '*' || ch == '_')) {
        final prevIsWord = i > 0 && _isWordChar(input.codeUnitAt(i - 1));
        final nextIsSame = i + 1 < len && input[i + 1] == ch;
        final nextIsSpace = i + 1 >= len || input[i + 1] == ' ' || input[i + 1] == '\n';
        final canOpen = !nextIsSame && !nextIsSpace && (ch == '*' || !prevIsWord);
        if (canOpen) {
          var closeIdx = -1;
          var scan = i + 1;
          while (scan < len) {
            final sc = input[scan];
            if (sc == '\\' && scan + 1 < len) {
              scan += 2;
              continue;
            }
            if (sc == '`') {
              var tickEnd = scan;
              while (tickEnd < len && input[tickEnd] == '`') {
                tickEnd++;
              }
              final tickLen = tickEnd - scan;
              final closeCode = _findExactBacktickClose(input, tickEnd, tickLen);
              scan = closeCode >= 0 ? closeCode + tickLen : tickEnd;
              continue;
            }
            if (sc == ch) {
              // Skip any multi-character run (`**` / `***` / `__`) intact!
              var runEnd = scan + 1;
              while (runEnd < len && input[runEnd] == ch) {
                runEnd++;
              }
              if (runEnd - scan > 1) {
                scan = runEnd;
                continue;
              }
              final beforeSpace = input[scan - 1] == ' ' || input[scan - 1] == '\n';
              final afterIsWord = scan + 1 < len && _isWordChar(input.codeUnitAt(scan + 1));
              if (!beforeSpace && (ch == '*' || !afterIsWord)) {
                closeIdx = scan;
                break;
              }
            }
            scan++;
          }
          if (closeIdx > i + 1) {
            flushBuf();
            final inner = input.substring(i + 1, closeIdx);
            spans.add(
              TextSpan(
                style: TextStyle(
                  fontStyle: FontStyle.italic,
                  color: linkRecognizer == null ? t.text : null,
                ),
                children: _buildMarkdownSpans(
                  inner,
                  t,
                  outRecognizers,
                  depth: depth + 1,
                  previewContext: previewContext,
                  linkRecognizer: linkRecognizer,
                  searchQuery: searchQuery,
                  isActiveSearchTurn: isActiveSearchTurn,
                ),
              ),
            );
            i = closeIdx + 1;
            continue;
          }
        }
      }

      buf.write(ch);
      i++;
    }
    flushBuf();
    if (showCursor) {
      // Non-copyable, Word-Joiner-anchored breathing capsule caret (NEVER orphans onto a blank
      // line, NEVER copies into clipboard when selecting text mid-stream, and matches line height!).
      spans.add(const TextSpan(text: '\u2060'));
      spans.add(
        WidgetSpan(
          alignment: PlaceholderAlignment.middle,
          child: SelectionContainer.disabled(
            child: _LiveStreamingCaret(
              key: const ValueKey('stream-caret'),
              color: t.primary,
              height: caretHeight,
            ),
          ),
        ),
      );
    }
    if (spanCacheKey != null && outRecognizers.length == recCountBefore) {
      final immutable = List<InlineSpan>.unmodifiable(spans);
      _lruPut(_mdInlineSpansLru, spanCacheKey, immutable, _kMaxMdInlineSpansLru);
      return immutable;
    }
    return spans;
  }

  static List<String> _splitTableRow(String r) {
    var s = r.trim();
    if (s.startsWith('|')) s = s.substring(1);
    if (s.endsWith('|') && !s.endsWith(r'\|')) s = s.substring(0, s.length - 1);
    final cells = <String>[];
    final buf = StringBuffer();
    var openTickLen = 0;
    var k = 0;
    while (k < s.length) {
      final ch = s[k];
      if (openTickLen == 0 && ch == r'\' && k + 1 < s.length) {
        final next = s[k + 1];
        if (next == '|') {
          buf.write('|');
          k += 2;
          continue;
        }
        if (next == '`') {
          buf.write(r'\`');
          k += 2;
          continue;
        }
      }
      if (ch == '`') {
        var end = k;
        while (end < s.length && s[end] == '`') {
          end++;
        }
        final runLen = end - k;
        if (openTickLen > 0) {
          if (runLen == openTickLen) openTickLen = 0;
        } else if (_findExactBacktickClose(s, end, runLen) >= 0) {
          // Only enter inline code span when a matching closing backtick run exists in this row,
          // so a lone unclosed backtick never swallows the remaining columns!
          openTickLen = runLen;
        }
        buf.write(s.substring(k, end));
        k = end;
        continue;
      }
      if (ch == '|' && openTickLen == 0) {
        cells.add(buf.toString().trim());
        buf.clear();
        k++;
      } else {
        buf.write(ch);
        k++;
      }
    }
    cells.add(buf.toString().trim());
    return cells;
  }

  static TextAlign _parseTableAlign(String spec) {
    final s = spec.trim();
    final left = s.startsWith(':');
    final right = s.endsWith(':');
    if (left && right) return TextAlign.center;
    if (right) return TextAlign.right;
    return TextAlign.left;
  }

  /// Fast single-pass linear block splitter with cross-mount LRU cache so scroll recycling
  /// never cold-parses identical Markdown blocks again.
  static List<_RawMdBlock> _splitMarkdownBlocks(String sourceText) {
    final cached = _lruGet(_mdBlockSplitLru, sourceText);
    if (cached != null) return cached;
    final out = <_RawMdBlock>[];
    final lines = sourceText.split('\n');
    final paraBuf = <String>[];
    var i = 0;

    void flushParagraph() {
      if (paraBuf.isEmpty) return;
      final joined = paraBuf.join('\n').trimRight();
      paraBuf.clear();
      if (joined.isEmpty) return;
      out.add(_RawMdBlock(kind: _MdBlockKind.paragraph, raw: joined, body: joined));
    }

    while (i < lines.length) {
      final line = lines[i];
      final trimmed = line.trimLeft();

      // Fenced code block (` ```lang ` or ` ~~~lang `, matching exact char & length >= 3;
      // CommonMark forbids backticks in a backtick fence's info string so ```` ```foo``` ```` stays inline!)
      final openFence = _openFenceRe.firstMatch(trimmed);
      if (openFence != null &&
          !(openFence.group(1)![0] == '`' && (openFence.group(2) ?? '').contains('`'))) {
        flushParagraph();
        final startIdx = i;
        final fenceStr = openFence.group(1)!;
        final fenceChar = fenceStr[0];
        final fenceLen = fenceStr.length;
        final fenceIndent = line.length - trimmed.length;
        final lang = (openFence.group(2) ?? '').trim();
        final codeLines = <String>[];
        i++;
        while (i < lines.length && !_isClosingFence(lines[i].trimLeft(), fenceChar, fenceLen)) {
          var codeLine = lines[i];
          if (fenceIndent > 0 && codeLine.isNotEmpty) {
            var strip = 0;
            while (strip < fenceIndent &&
                strip < codeLine.length &&
                (codeLine.codeUnitAt(strip) == 0x20 || codeLine.codeUnitAt(strip) == 0x09)) {
              strip++;
            }
            if (strip > 0) codeLine = codeLine.substring(strip);
          }
          codeLines.add(codeLine);
          i++;
        }
        if (i < lines.length) i++;
        final codeBody = codeLines.join('\n');
        out.add(
          _RawMdBlock(
            kind: _MdBlockKind.code,
            raw: lines.sublist(startIdx, i).join('\n'),
            lang: lang,
            body: codeBody,
          ),
        );
        continue;
      }

      // Display LaTeX math block (`$$ ... $$` or DeepSeek `\[ ... \]`, single-line or multi-line).
      // CRITICAL: If a closer appears mid-line with trailing prose (e.g. `$$E=mc^2$$ 是质能方程`),
      // leave the line to inline paragraph parsing so we NEVER swallow the rest of the message!
      if (trimmed.startsWith(r'$$') || trimmed.startsWith(r'\[')) {
        final isBracketMath = trimmed.startsWith(r'\[');
        final closer = isBracketMath ? r'\]' : r'$$';
        final rest = trimmed.substring(2).trim();
        final closerIdxInRest = rest.indexOf(closer);
        if (closerIdxInRest >= 0) {
          // Single-line display math ONLY when the closer is cleanly at the very end!
          if (closerIdxInRest == rest.length - closer.length && rest.length > closer.length) {
            flushParagraph();
            final formula = rest.substring(0, closerIdxInRest).trim();
            out.add(_RawMdBlock(kind: _MdBlockKind.math, raw: line, body: formula));
            i++;
            continue;
          }
          // Otherwise fall through to paragraph inline math parsing!
        } else {
          // Multi-line display math: `$$\nexpr\n$$` or `$$expr\n...$$` (even with trailing `。` / prose)
          flushParagraph();
          final startIdx = i;
          final mathLines = <String>[if (rest.isNotEmpty) rest];
          var trailingAfterCloser = '';
          i++;
          while (i < lines.length) {
            final curTrim = lines[i].trim();
            final closerPos = curTrim.indexOf(closer);
            if (closerPos >= 0) {
              final beforeCloser = curTrim.substring(0, closerPos).trim();
              if (beforeCloser.isNotEmpty) mathLines.add(beforeCloser);
              trailingAfterCloser = curTrim.substring(closerPos + closer.length).trim();
              i++;
              break;
            }
            mathLines.add(lines[i]);
            i++;
          }
          out.add(
            _RawMdBlock(
              kind: _MdBlockKind.math,
              raw: lines.sublist(startIdx, i).join('\n'),
              body: mathLines.join('\n').trim(),
            ),
          );
          if (trailingAfterCloser.isNotEmpty) {
            paraBuf.add(trailingAfterCloser);
          }
          continue;
        }
      }

      // Bare top-level LaTeX environments (`\begin{align*}...\end{align*}`, `equation`, `pmatrix`, `cases`, etc.)
      if (trimmed.startsWith(r'\begin{')) {
        final envMatch = _bareMathEnvOpenRe.firstMatch(trimmed);
        if (envMatch != null) {
          flushParagraph();
          final envName = envMatch.group(1)!;
          final endToken = '\\end{$envName}';
          final startIdx = i;
          final mathLines = <String>[];
          while (i < lines.length) {
            mathLines.add(lines[i]);
            if (lines[i].contains(endToken)) {
              i++;
              break;
            }
            i++;
          }
          final joined = mathLines.join('\n').trim();
          out.add(_RawMdBlock(kind: _MdBlockKind.math, raw: lines.sublist(startIdx, i).join('\n'), body: joined));
          continue;
        }
      }

      // Footnote definitions (`[^1]: Reference details...`)
      final fnMatch = _footnoteDefLineRe.firstMatch(trimmed);
      if (fnMatch != null) {
        flushParagraph();
        final startIdx = i;
        final fnLines = <String>[];
        while (i < lines.length) {
          final curTrim = lines[i].trimLeft();
          final fm = _footnoteDefLineRe.firstMatch(curTrim);
          if (fm != null) {
            fnLines.add('[${fm.group(1)!}] ${fm.group(2)!}');
            i++;
          } else if (fnLines.isNotEmpty && (lines[i].startsWith('  ') || lines[i].startsWith('\t')) && curTrim.isNotEmpty) {
            fnLines[fnLines.length - 1] = '${fnLines.last} $curTrim';
            i++;
          } else {
            break;
          }
        }
        out.add(
          _RawMdBlock(
            kind: _MdBlockKind.footnote,
            raw: lines.sublist(startIdx, i).join('\n'),
            tableLines: fnLines,
            body: fnLines.join('\n'),
          ),
        );
        continue;
      }

      // Headings (# through ######)
      final headingMatch = _headingPattern.firstMatch(trimmed);
      if (headingMatch != null) {
        flushParagraph();
        out.add(
          _RawMdBlock(
            kind: _MdBlockKind.heading,
            raw: line,
            level: headingMatch.group(1)!.length,
            body: headingMatch.group(2)!,
          ),
        );
        i++;
        continue;
      }

      // Horizontal rule (`---`, `----`, `- - -`, `***`, `___`)
      if (_hrPattern.hasMatch(trimmed.trim())) {
        flushParagraph();
        out.add(_RawMdBlock(kind: _MdBlockKind.hr, raw: trimmed));
        i++;
        continue;
      }

      // Standalone Markdown Image `![alt](https://...)` / `![alt](</tmp/...>)` / `![alt](file:///...)`
      final imgMatch = _tryParseStandaloneMarkdownImage(trimmed);
      if (imgMatch != null) {
        flushParagraph();
        out.add(
          _RawMdBlock(
            kind: _MdBlockKind.image,
            raw: line,
            body: imgMatch.alt,
            imageUrl: imgMatch.url,
          ),
        );
        i++;
        continue;
      }

      // Markdown GFM table (supports both `| a | b |` AND leading-pipe-less `a | b`!)
      if (trimmed.contains('|') &&
          i + 1 < lines.length &&
          lines[i + 1].contains('|') &&
          _tableSepPattern.hasMatch(lines[i + 1].trim())) {
        flushParagraph();
        final tableStartIdx = i;
        i += 2;
        while (i < lines.length) {
          final rowTrim = lines[i].trim();
          if (rowTrim.isEmpty || !rowTrim.contains('|') || rowTrim == '|') break;
          i++;
        }
        final tLines = lines.sublist(tableStartIdx, i);
        out.add(
          _RawMdBlock(
            kind: _MdBlockKind.table,
            raw: tLines.join('\n'),
            tableLines: tLines,
          ),
        );
        continue;
      }

      // Cohesive multi-line Blockquote (supports `> ...` AND bare `>`)
      if (trimmed == '>' || trimmed.startsWith('>')) {
        flushParagraph();
        final quoteLines = <String>[];
        while (i < lines.length) {
          final qt = lines[i].trimLeft();
          if (qt == '>') {
            quoteLines.add('');
            i++;
          } else if (qt.startsWith('> ')) {
            quoteLines.add(qt.substring(2));
            i++;
          } else if (qt.startsWith('>')) {
            quoteLines.add(qt.substring(1));
            i++;
          } else {
            break;
          }
        }
        final qBody = quoteLines.join('\n');
        out.add(_RawMdBlock(kind: _MdBlockKind.quote, raw: qBody, body: qBody));
        continue;
      }

      // Bullet, numbered list, or task-checkbox item (`- [x]`, `- [ ]`, `1.`, `1)`)
      // Accumulate indented continuation lines cleanly into the same bullet body!
      final bulletMatch = _bulletPattern.firstMatch(trimmed);
      if (bulletMatch != null) {
        flushParagraph();
        var leadingCols = 0;
        for (var ci = 0; ci < line.length - trimmed.length; ci++) {
          leadingCols += line.codeUnitAt(ci) == 0x09 /* '\t' */ ? 2 : 1;
        }
        final indent = (leadingCols ~/ 2).clamp(0, 4) * 14.0;
        var itemBody = bulletMatch.group(2)!;
        bool? taskChecked;
        final taskMatch = _taskPrefixPattern.firstMatch(itemBody);
        if (taskMatch != null) {
          taskChecked = taskMatch.group(1)!.toLowerCase() == 'x';
          itemBody = taskMatch.group(2)!;
        }
        final rawLines = <String>[line];
        final bodyLines = <String>[itemBody];
        var nextI = i + 1;
        while (nextI < lines.length) {
          final cont = lines[nextI];
          final contTrim = cont.trim();
          if (contTrim.isEmpty) break;
          final contLead = cont.length - cont.trimLeft().length;
          if (contLead < leadingCols + 2) break;
          if (_bulletPattern.hasMatch(contTrim) ||
              contTrim.startsWith('```') ||
              contTrim.startsWith('~~~') ||
              contTrim.startsWith('>') ||
              contTrim.startsWith('#') ||
              contTrim.startsWith('|')) {
            break;
          }
          rawLines.add(cont);
          bodyLines.add(contTrim);
          nextI++;
        }
        out.add(
          _RawMdBlock(
            kind: _MdBlockKind.bullet,
            raw: rawLines.join('\n'),
            marker: bulletMatch.group(1)!,
            indent: indent,
            body: bodyLines.join('\n'),
            taskChecked: taskChecked,
          ),
        );
        i = nextI;
        continue;
      }

      if (trimmed.isEmpty) {
        flushParagraph();
      } else {
        paraBuf.add(line);
      }
      i++;
    }
    flushParagraph();
    final result = List<_RawMdBlock>.unmodifiable(out);
    if (sourceText.length <= 64000) {
      _lruPut(_mdBlockSplitLru, sourceText, result, _kMaxMdBlockSplitLru);
    }
    return result;
  }

  static ({String alt, String url})? _tryParseStandaloneMarkdownImage(String line) {
    final trimmed = line.trim();
    if (!trimmed.startsWith('![')) return null;
    final closeBracket = _findBalancedBracketClose(trimmed, 2);
    if (closeBracket < 2 || closeBracket + 1 >= trimmed.length || trimmed[closeBracket + 1] != '(') {
      return null;
    }
    final closeParen = _findBalancedParenClose(trimmed, closeBracket + 2);
    if (closeParen != trimmed.length - 1 || closeParen <= closeBracket + 2) {
      return null;
    }
    final classified = _classifyMarkdownImageDestination(
      trimmed.substring(closeBracket + 2, closeParen),
    );
    if (classified == null) return null;
    return (alt: trimmed.substring(2, closeBracket), url: classified.url);
  }

  static List<({String alt, String url})> _extractMarkdownGalleryImages(String text) {
    final out = <({String alt, String url})>[];
    var i = 0;
    final len = text.length;
    while (i < len - 3) {
      if (text[i] == '!' && text[i + 1] == '[') {
        final closeBracket = _findBalancedBracketClose(text, i + 2);
        if (closeBracket >= i + 2 && closeBracket + 1 < len && text[closeBracket + 1] == '(') {
          final closeParen = _findBalancedParenClose(text, closeBracket + 2);
          if (closeParen > closeBracket + 2) {
            final classified = _classifyMarkdownImageDestination(
              text.substring(closeBracket + 2, closeParen),
            );
            if (classified != null) {
              out.add((
                alt: text.substring(i + 2, closeBracket).trim(),
                url: classified.url,
              ));
              i = closeParen + 1;
              continue;
            }
          }
        }
      }
      i++;
    }
    return out;
  }

  Widget _buildSingleBlockWidget(
    int idx,
    _RawMdBlock blk,
    GrassBagTokens t,
    List<TapGestureRecognizer> recognizers, {
    required bool showCursor,
    bool isStreamingBlock = false,
    int quoteDepth = 0,
  }) {
    final key = ValueKey('md-blk-$idx');
    switch (blk.kind) {
      case _MdBlockKind.code:
        if (isStreamingBlock) {
          _streamedBlockIndices.add(idx);
        } else if (!widget.isStreaming) {
          _streamedBlockIndices.remove(idx);
        }
        return _FencedCodeBlock(
          key: key,
          lang: blk.lang,
          code: blk.body,
          turnId: widget.rawTurnId,
          isStreaming: isStreamingBlock,
          isTurnStreaming: widget.isStreaming,
          initiallyExpanded: isStreamingBlock,
        );
      case _MdBlockKind.math:
        return _DisplayMathCard(
          key: key,
          rawLatex: blk.body,
          isStreaming: isStreamingBlock,
        );
      case _MdBlockKind.heading:
        final fontSize = switch (blk.level) {
          1 => 20.0,
          2 => 17.5,
          3 => 15.5,
          _ => 15.0,
        };
        final lineHeight = switch (blk.level) {
          1 => 1.32,
          2 => 1.35,
          3 => 1.40,
          _ => 1.45,
        };
        final topPad = idx == 0
            ? 0.0
            : switch (blk.level) {
                1 => 18.0,
                2 => 16.0,
                3 => 12.0,
                _ => 10.0,
              };
        final botPad = switch (blk.level) {
          1 => 8.0,
          2 => 6.0,
          _ => 4.0,
        };
        return Padding(
          key: key,
          padding: EdgeInsets.only(top: topPad, bottom: botPad),
          child: Text.rich(
            TextSpan(
              style: TextStyle(
                fontSize: fontSize,
                height: lineHeight,
                fontWeight: blk.level <= 3 ? FontWeight.w700 : FontWeight.w600,
                letterSpacing: -0.25,
                color: t.text,
              ),
              children: _buildMarkdownSpans(
                blk.body,
                t,
                recognizers,
                showCursor: showCursor,
                caretHeight: fontSize,
                previewContext: context,
                searchQuery: _activeSearchQuery,
                isActiveSearchTurn: _activeSearchIsFocused,
              ),
            ),
          ),
        );
      case _MdBlockKind.hr:
        return Padding(
          key: key,
          padding: const EdgeInsets.symmetric(vertical: 14),
          child: Divider(height: 0.75, thickness: 0.75, color: t.sepStrong),
        );
      case _MdBlockKind.image:
        final gallery = <GrassBagImagePreviewItem>[];
        var galleryIdx = 0;
        var matchedGallery = false;
        for (final item in _extractMarkdownGalleryImages(widget.text)) {
          final u = item.url.trim();
          final a = item.alt.trim();
          if (u.isEmpty) continue;
          if (!matchedGallery && u == blk.imageUrl) {
            galleryIdx = gallery.length;
            matchedGallery = true;
          }
          gallery.add(
            GrassBagImagePreviewItem(
              url: u,
              title: a.isEmpty ? '图片预览' : a,
            ),
          );
        }
        return Padding(
          key: key,
          padding: const EdgeInsets.only(top: 4, bottom: 10),
          child: Align(
            alignment: Alignment.centerLeft,
            child: _ScopedModelMedia(builder: (context, ref, owner) {
              final ctrl = ref.read(appProvider.notifier);
              if (owner != null && _isModelWebImage(blk.imageUrl) &&
                  !_canLoadPrivateModelImage(blk.imageUrl, ctrl)) {
                return _PrivateModelImageNotice(label: blk.body);
              }
              return _MarkdownImageCard(
                key: ValueKey(owner),
                temporaryOwner: owner,
                imageUrl: blk.imageUrl,
                altText: blk.body,
                gallery: gallery,
                galleryIndex: galleryIdx,
              );
            }),
          ),
        );
      case _MdBlockKind.table:
        final headers = _splitTableRow(blk.tableLines[0].trimLeft());
        final sepCells = _splitTableRow(blk.tableLines[1].trim());
        final alignments = [
          for (int ci = 0; ci < headers.length; ci++)
            ci < sepCells.length ? _parseTableAlign(sepCells[ci]) : TextAlign.left,
        ];
        final rows = <List<String>>[
          for (int ri = 2; ri < blk.tableLines.length; ri++)
            _splitTableRow(blk.tableLines[ri].trim()),
        ];
        return _MarkdownTableCard(
          key: key,
          headers: headers,
          alignments: alignments,
          rows: rows,
          rawMarkdown: blk.raw,
          isStreaming: isStreamingBlock,
          spanBuilder: (cellText, tokens, cellRecognizers) => _buildMarkdownSpans(
            cellText.replaceAll(_htmlBrTagRe, '\n'),
            tokens,
            cellRecognizers,
            previewContext: context,
            searchQuery: _activeSearchQuery,
            isActiveSearchTurn: _activeSearchIsFocused,
          ),
        );
      case _MdBlockKind.quote:
        final calloutMatch = _mdCalloutRe.firstMatch(blk.body.trimLeft());
        final String? calloutKind = calloutMatch?.group(1)?.toUpperCase();
        final effectiveQuoteBody = calloutMatch != null
            ? blk.body.trimLeft().substring(calloutMatch.end).trim()
            : blk.body;
        final Color accentColor;
        final Color bgColor;
        final IconData? calloutIcon;
        final String? calloutLabel;
        switch (calloutKind) {
          case 'NOTE':
            accentColor = t.primary;
            bgColor = t.primarySoft;
            calloutIcon = CupertinoIcons.info_circle_fill;
            calloutLabel = '备注';
            break;
          case 'TIP':
            accentColor = t.ok;
            bgColor = t.okSoft;
            calloutIcon = CupertinoIcons.lightbulb_fill;
            calloutLabel = '提示';
            break;
          case 'IMPORTANT':
            accentColor = const Color(0xFF8B5CF6);
            bgColor = const Color(0xFF8B5CF6).withValues(alpha: t.isDark ? 0.16 : 0.10);
            calloutIcon = CupertinoIcons.exclamationmark_circle_fill;
            calloutLabel = '重要';
            break;
          case 'WARNING':
            accentColor = t.warn;
            bgColor = t.warnSoft;
            calloutIcon = CupertinoIcons.exclamationmark_triangle_fill;
            calloutLabel = '注意';
            break;
          case 'CAUTION':
            accentColor = t.err;
            bgColor = t.errSoft;
            calloutIcon = CupertinoIcons.xmark_octagon_fill;
            calloutLabel = '警告';
            break;
          default:
            accentColor = t.primary;
            bgColor = t.fill1;
            calloutIcon = null;
            calloutLabel = null;
        }
        final nestedBlocks = quoteDepth < 3
            ? _splitMarkdownBlocks(effectiveQuoteBody)
            : const <_RawMdBlock>[];
        final hasRichNested = quoteDepth < 3 &&
            (nestedBlocks.length > 1 ||
                (nestedBlocks.length == 1 && nestedBlocks.first.kind != _MdBlockKind.paragraph));
        final quoteTier = resolveAmbientGlassTier(context);
        final quoteSolid = quoteTier == GrassBagGlassTier.solid;
        final quoteContent = ClipRSuperellipse(
          borderRadius: BorderRadius.circular(13),
          child: DecoratedBox(
            decoration: BoxDecoration(
              color: quoteSolid ? bgColor : null,
              gradient: quoteSolid
                  ? null
                  : LinearGradient(
                      begin: Alignment.topCenter,
                      end: Alignment.bottomCenter,
                      colors: [
                        Color.lerp(
                          bgColor,
                          Colors.white.withValues(alpha: bgColor.a),
                          t.isDark ? 0.06 : 0.22,
                        )!,
                        bgColor,
                      ],
                    ),
              border: Border(
                left: BorderSide(
                  color: accentColor.withValues(alpha: t.isDark ? 0.86 : 0.76),
                  width: 3.0,
                ),
              ),
            ),
            child: Padding(
              padding: const EdgeInsets.fromLTRB(11, 8, 12, 8),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (calloutLabel != null && calloutIcon != null) ...[
                    Row(
                      children: [
                        Icon(calloutIcon, size: 13.5, color: accentColor),
                        const SizedBox(width: 5),
                        Text(
                          calloutLabel,
                          style: TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.w700,
                            color: accentColor,
                          ),
                        ),
                      ],
                    ),
                    if (effectiveQuoteBody.isNotEmpty) const SizedBox(height: 5),
                  ],
                  if (effectiveQuoteBody.isNotEmpty)
                    hasRichNested
                        ? Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              for (var ni = 0; ni < nestedBlocks.length; ni++)
                                _buildSingleBlockWidget(
                                  -((idx + 1) * 1000 + ni + 1),
                                  nestedBlocks[ni],
                                  t,
                                  recognizers,
                                  showCursor: showCursor && ni == nestedBlocks.length - 1,
                                  isStreamingBlock:
                                      isStreamingBlock && ni == nestedBlocks.length - 1,
                                  quoteDepth: quoteDepth + 1,
                                ),
                            ],
                          )
                        : Text.rich(
                            TextSpan(
                              style: TextStyle(fontSize: 14, height: 1.58, color: t.text2),
                              children: _buildMarkdownSpans(
                                effectiveQuoteBody,
                                t,
                                recognizers,
                                showCursor: showCursor,
                                previewContext: context,
                                searchQuery: _activeSearchQuery,
                                isActiveSearchTurn: _activeSearchIsFocused,
                              ),
                            ),
                          ),
                ],
              ),
            ),
          ),
        );
        final quoteBox = quoteSolid
            ? quoteContent
            : CustomPaint(
                foregroundPainter: GrassBagFresnelRimPainter(
                  isDark: t.isDark,
                  borderRadius: 13,
                  accent: calloutKind != null ? accentColor : null,
                  innerWell: true,
                  frosted: quoteTier == GrassBagGlassTier.frosted,
                  paintTopSheen: false,
                  strokeWidth: 0.5,
                ),
                child: quoteContent,
              );
        return Padding(
          key: key,
          padding: const EdgeInsets.only(bottom: 9),
          child: quoteBox,
        );
      case _MdBlockKind.bullet:
        final bulletLevel = (blk.indent / 14.0).round();
        final bulletGlyph = (blk.marker == '-' || blk.marker == '*' || blk.marker == '+')
            ? (bulletLevel == 0 ? '•' : (bulletLevel == 1 ? '◦' : '▪'))
            : blk.marker;
        return Padding(
          key: key,
          padding: EdgeInsets.only(left: 4 + blk.indent, bottom: 5),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              SelectionContainer.disabled(
                child: ConstrainedBox(
                  constraints: const BoxConstraints(minWidth: 22),
                  child: Padding(
                    padding: EdgeInsets.only(right: 4, top: blk.taskChecked != null ? 4.5 : 0),
                    child: blk.taskChecked != null
                        ? Icon(
                            blk.taskChecked!
                                ? CupertinoIcons.checkmark_square_fill
                                : CupertinoIcons.square,
                            size: 15,
                            color: blk.taskChecked! ? t.ok : t.text3,
                          )
                        : Text(
                            bulletGlyph,
                            style: TextStyle(
                              fontSize: 14.5,
                              height: 1.65,
                              fontWeight: FontWeight.w600,
                              fontFeatures: const [FontFeature.tabularFigures()],
                              color: t.primary,
                            ),
                          ),
                  ),
                ),
              ),
              Expanded(
                child: Text.rich(
                  TextSpan(
                    style: TextStyle(
                      fontSize: 15,
                      height: 1.65,
                      decoration: blk.taskChecked == true ? TextDecoration.lineThrough : null,
                      color: blk.taskChecked == true ? t.text3 : t.text,
                    ),
                    children: _buildMarkdownSpans(
                      blk.body,
                      t,
                      recognizers,
                      showCursor: showCursor,
                      previewContext: context,
                      searchQuery: _activeSearchQuery,
                      isActiveSearchTurn: _activeSearchIsFocused,
                    ),
                  ),
                ),
              ),
            ],
          ),
        );
      case _MdBlockKind.footnote:
        return Padding(
          key: key,
          padding: const EdgeInsets.only(top: 6, bottom: 10),
          child: _wrapTurnNeutralFresnelRim(
            context: context,
            t: t,
            borderRadius: 12,
            innerWell: true,
            child: DecoratedBox(
              decoration: _buildTurnNeutralGlassDecoration(
                context: context,
                t: t,
                borderRadius: 12,
                solidColor: t.fill1,
                solidBorderWidth: 0.6,
              ),
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 8),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    for (var fi = 0; fi < blk.tableLines.length; fi++)
                      Padding(
                        padding: EdgeInsets.only(bottom: fi + 1 < blk.tableLines.length ? 4 : 0),
                        child: Text.rich(
                          TextSpan(
                            style: TextStyle(fontSize: 12.6, height: 1.52, color: t.text2),
                            children: _buildMarkdownSpans(
                              blk.tableLines[fi],
                              t,
                              recognizers,
                              showCursor: showCursor && fi == blk.tableLines.length - 1,
                              previewContext: context,
                              searchQuery: _activeSearchQuery,
                              isActiveSearchTurn: _activeSearchIsFocused,
                            ),
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            ),
          ),
        );
      case _MdBlockKind.paragraph:
        return Padding(
          key: key,
          padding: const EdgeInsets.only(bottom: 12),
          child: Text.rich(
            TextSpan(
              style: TextStyle(
                fontSize: 15,
                height: 1.72,
                letterSpacing: -0.1,
                decoration: TextDecoration.none,
                color: t.text,
              ),
              children: _buildMarkdownSpans(
                blk.body,
                t,
                recognizers,
                showCursor: showCursor,
                previewContext: context,
                searchQuery: _activeSearchQuery,
                isActiveSearchTurn: _activeSearchIsFocused,
              ),
            ),
          ),
        );
    }
  }

  /// Finds the latest safe blank-line boundary outside any open code/math fence within the
  /// revealed tail `[settledLen .. revealedLen)`, settles completed blocks ONCE into an isolated
  /// `RepaintBoundary` (`_settledColumnCache`), and keeps ONLY the final active block mutable!
  void _advanceSettledPrefix(String fullSource, int revealedLen, GrassBagTokens t) {
    final tailLen = revealedLen - _settledLen;
    if (tailLen < 160) return;
    if (revealedLen < _lastPrefixScanLen + 64) return;
    _lastPrefixScanLen = revealedLen;

    // Leave at least 48 chars as mutable tail so the latest active block stays live.
    final maxCut = revealedLen - 48;
    if (maxCut <= _settledLen) return;

    final startPos = _settledLen;
    String? openChar;
    var openLen = 0;
    var inMathBlock = false;
    var mathBlockCloser = r'$$';
    var pos = startPos;
    var lastSafeCut = -1;
    while (pos < maxCut) {
      final nl = fullSource.indexOf('\n', pos);
      if (nl < 0 || nl >= maxCut) break;
      final line = fullSource.substring(pos, nl);
      final trimmed = line.trimLeft();
      final exactTrim = line.trim();
      if (openChar == null && !inMathBlock) {
        final m = _openFenceRe.firstMatch(trimmed);
        if (m != null && !(m.group(1)![0] == '`' && (m.group(2) ?? '').contains('`'))) {
          final f = m.group(1)!;
          openChar = f[0];
          openLen = f.length;
        } else if (exactTrim.startsWith(r'$$')) {
          // Mirror `_splitMarkdownBlocks`: only enter multi-line math when NO closer appears on this line!
          final rest = exactTrim.substring(2);
          if (!rest.contains(r'$$')) {
            inMathBlock = true;
            mathBlockCloser = r'$$';
          }
        } else if (exactTrim.startsWith(r'\[')) {
          final rest = exactTrim.substring(2);
          if (!rest.contains(r'\]')) {
            inMathBlock = true;
            mathBlockCloser = r'\]';
          }
        } else if (exactTrim.startsWith(r'\begin{')) {
          final envM = _bareMathEnvOpenRe.firstMatch(exactTrim);
          if (envM != null) {
            final closer = '\\end{${envM.group(1)!}}';
            if (!exactTrim.contains(closer)) {
              inMathBlock = true;
              mathBlockCloser = closer;
            }
          }
        } else if (exactTrim.isEmpty && nl + 1 < revealedLen) {
          // A blank line outside open fences guarantees clean block flush before nl + 1.
          lastSafeCut = nl + 1;
        } else if (tailLen > 600 &&
            pos > startPos &&
            !trimmed.contains('|') &&
            !trimmed.startsWith('>') &&
            (_bulletPattern.hasMatch(trimmed) || _headingPattern.hasMatch(trimmed)) &&
            !line.startsWith(' ') &&
            !line.startsWith('\t')) {
          // Also settle long tight bullet lists / heading chains so 50-item lists stay O(tail)!
          lastSafeCut = pos;
        }
      } else if (inMathBlock) {
        if (exactTrim.contains(mathBlockCloser)) {
          inMathBlock = false;
        }
      } else if (_isClosingFence(trimmed, openChar as String, openLen)) {
        openChar = null;
        openLen = 0;
      }
      pos = nl + 1;
    }
    if (lastSafeCut > startPos) {
      final deltaSlice = fullSource.substring(startPos, lastSafeCut);
      final deltaBlocks = _splitMarkdownBlocks(deltaSlice);
      if (deltaBlocks.isEmpty) return;

      // Keep identical `_StreamingBlockInkReveal(key: ValueKey('md-blk-$absIdx'))` wrapper
      // across new -> updated -> settled transitions so Flutter NEVER unmounts/remounts
      // code blocks, tables, or paragraphs on Token #2 or prefix settle, AND omit redundant
      // per-block RepaintBoundary layers (TurnView & SliverList already isolate each turn!).
      final baseIdx = _settledCachedBlocks.length;
      for (var i = 0; i < deltaBlocks.length; i++) {
        final blk = deltaBlocks[i];
        final absIdx = baseIdx + i;
        final recs = <TapGestureRecognizer>[];
        final w = _StreamingBlockInkReveal(
          key: ValueKey('md-blk-$absIdx'),
          animate: false,
          child: _buildSingleBlockWidget(
            absIdx,
            blk,
            t,
            recs,
            showCursor: false,
            isStreamingBlock: false,
          ),
        );
        _settledCachedBlocks.add(
          _CachedMdBlock(
            kind: blk.kind,
            raw: blk.raw,
            hasCursor: false,
            widget: w,
            recognizers: recs,
          ),
        );
      }

      _settledLen = lastSafeCut;
      _settledHeadAnchor = fullSource.substring(
        0,
        math.min(_anchorSampleLen, fullSource.length),
      );
      final tailAnchorStart = math.max(0, lastSafeCut - _anchorSampleLen);
      _settledTailAnchor = fullSource.substring(tailAnchorStart, lastSafeCut);

      // Clear cached tail blocks since their indices shifted into settled!
      for (final b in _tailCachedBlocks) {
        _deferDisposeRecognizers(b.recognizers);
      }
      _tailCachedBlocks.clear();
    }
  }

  /// Renders rich block Markdown in true O(tail) time per 120Hz typewriter frame:
  /// settled prefix blocks live in their own `RepaintBoundary` (`_settledColumnCache`) and are
  /// NEVER repainted or re-sliced; ONLY the active streaming tail is parsed & painted!
  Widget _buildRichMarkdownBody(
    String tailText,
    GrassBagTokens t, {
    required bool showCursor,
  }) {
    final tailBlocks = tailText.isEmpty ? const <_RawMdBlock>[] : _splitMarkdownBlocks(tailText);

    if (_settledCachedBlocks.isEmpty && tailBlocks.isEmpty) {
      for (final b in _tailCachedBlocks) {
        _deferDisposeRecognizers(b.recognizers);
      }
      _tailCachedBlocks.clear();
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          Text.rich(
            TextSpan(
              style: TextStyle(fontSize: 15, height: 1.72, color: t.text),
              children: _buildMarkdownSpans(
                tailText,
                t,
                _fallbackRecognizers,
                showCursor: showCursor,
                previewContext: context,
                searchQuery: _activeSearchQuery,
                isActiveSearchTurn: _activeSearchIsFocused,
              ),
            ),
          ),
        ],
      );
    }

    if (_fallbackRecognizers.isNotEmpty) {
      _deferDisposeRecognizers(_fallbackRecognizers);
      _fallbackRecognizers.clear();
    }

    // Defer-dispose any excess tail blocks if tail shrank
    while (_tailCachedBlocks.length > tailBlocks.length) {
      _deferDisposeRecognizers(_tailCachedBlocks.removeLast().recognizers);
    }

    final baseIdx = _settledCachedBlocks.length;
    for (var ti = 0; ti < tailBlocks.length; ti++) {
      final blk = tailBlocks[ti];
      final absIdx = baseIdx + ti;
      final isLast = ti == tailBlocks.length - 1;
      final isStreamingRichBlock = showCursor &&
          isLast &&
          (blk.kind == _MdBlockKind.code ||
              blk.kind == _MdBlockKind.math ||
              blk.kind == _MdBlockKind.table);
      final wantsCursor = showCursor &&
          isLast &&
          (blk.kind == _MdBlockKind.paragraph ||
              blk.kind == _MdBlockKind.bullet ||
              blk.kind == _MdBlockKind.heading ||
              blk.kind == _MdBlockKind.quote);
      final cacheFlag = wantsCursor || isStreamingRichBlock;

      if (ti < _tailCachedBlocks.length) {
        final existing = _tailCachedBlocks[ti];
        if (existing.kind == blk.kind &&
            existing.raw == blk.raw &&
            existing.hasCursor == cacheFlag) {
          continue; // O(1) cache hit! Preserves Widget identity, tables, code blocks & links!
        }
        _deferDisposeRecognizers(existing.recognizers);
        final recs = <TapGestureRecognizer>[];
        final w = _StreamingBlockInkReveal(
          key: ValueKey('md-blk-$absIdx'),
          animate: false,
          child: _buildSingleBlockWidget(
            absIdx,
            blk,
            t,
            recs,
            showCursor: wantsCursor,
            isStreamingBlock: isStreamingRichBlock,
          ),
        );
        _tailCachedBlocks[ti] = _CachedMdBlock(
          kind: blk.kind,
          raw: blk.raw,
          hasCursor: cacheFlag,
          widget: w,
          recognizers: recs,
        );
      } else {
        final recs = <TapGestureRecognizer>[];
        final w = _StreamingBlockInkReveal(
          key: ValueKey('md-blk-$absIdx'),
          animate: showCursor,
          child: _buildSingleBlockWidget(
            absIdx,
            blk,
            t,
            recs,
            showCursor: wantsCursor,
            isStreamingBlock: isStreamingRichBlock,
          ),
        );
        _tailCachedBlocks.add(
          _CachedMdBlock(
            kind: blk.kind,
            raw: blk.raw,
            hasCursor: cacheFlag,
            widget: w,
            recognizers: recs,
          ),
        );
      }
    }

    // Flatten settled + tail blocks into ONE single parent Column with stable `md-blk-$absIdx`
    // keys so settling a prefix NEVER unmounts/remounts code blocks or wipes user text selection!
    if (_settledCachedBlocks.isEmpty && _tailCachedBlocks.isEmpty) {
      return const SizedBox.shrink();
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        for (final b in _settledCachedBlocks) b.widget,
        for (final b in _tailCachedBlocks) b.widget,
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final isTyping = widget.isStreaming || _revealedLen < widget.text.length;
    final visibleLen = _revealedLen.clamp(0, widget.text.length);

    // Keep the last lines of a long answer in the reading window. When space
    // is tight the existing More menu hosts Fork instead of wrapping the
    // jump-to-start action onto an extra row above the keyboard.
    final showJump = widget.showFooter &&
        !isTyping &&
        widget.onScrollToTurnTop != null &&
        (widget.text.length >= 360 ||
            '\n'.allMatches(widget.text).length >= 10 ||
            widget.completedToolCount >= 3 ||
            widget.deliverables.length >= 2);
    final footerWidth = showJump ? MediaQuery.sizeOf(context).width : 0.0;
    final groupFork = showJump && footerWidth < 430;

    final glassTier = resolveAmbientGlassTier(context);
    final searchScope = GrassBagChatSearchScope.maybeOf(context);
    _activeSearchQuery = searchScope?.query.trim() ?? '';
    _activeSearchIsFocused = _activeSearchQuery.isNotEmpty &&
        widget.rawTurnId.isNotEmpty &&
        searchScope?.activeTurnId == widget.rawTurnId;
    final searchChanged = _cachedSearchQuery != _activeSearchQuery ||
        _cachedSearchFocused != _activeSearchIsFocused;
    final themeChanged = _cachedDark != t.isDark ||
        _cachedAccent != t.accent ||
        _cachedTextColor != t.text ||
        _cachedPrimaryColor != t.primary ||
        _cachedCardSolidColor != t.cardSolid ||
        _cachedCodeBgColor != t.codeBg ||
        _cachedSepColor != t.sep ||
        _cachedGlassTier != glassTier ||
        searchChanged;
    if (themeChanged ||
        (_settledLen > 0 && (visibleLen < _settledLen || !_matchesSettledAnchor(widget.text)))) {
      _disposeAllCachedBlocks();
    }

    // O(1) fast-path short-circuit: skip substring(), prefix scan, and _stabilizeStreamingText()
    // whenever neither visible frontier, streaming state, nor theme changed — including when
    // incoming WS deltas purely append BEYOND the current typewriter `visibleLen`!
    final sourcePrefixUnchanged = _cachedSourceText != null &&
        (identical(_cachedSourceText, widget.text) ||
            (widget.text.length >= visibleLen &&
                _cachedSourceText!.length >= visibleLen &&
                _fastStartsWithPrev(widget.text, _cachedSourceText!)));
    final canReuseCachedBody = !themeChanged &&
        _cachedRichBody != null &&
        _cachedVisibleLen == visibleLen &&
        _cachedSettledLen == _settledLen &&
        _cachedStreaming == isTyping &&
        sourcePrefixUnchanged;

    late final String displayTail;
    if (canReuseCachedBody) {
      displayTail = _cachedTailText ?? '';
    } else {
      // Incrementally settle completed prefix blocks ONLY while streaming (`isTyping`);
      // completed historical turns skip prefix scanning & substring copies and hit the
      // cross-mount `_mdBlockSplitLru` cache directly on `widget.text`!
      if (isTyping && visibleLen - _settledLen >= 160) {
        _advanceSettledPrefix(widget.text, visibleLen, t);
      }

      final rawTail = _settledLen == 0 && visibleLen >= widget.text.length
          ? widget.text
          : widget.text.substring(_settledLen, visibleLen);
      // _settledLen always ends at a blank line outside open code/math fences -> offset 0 is exact!
      displayTail = isTyping ? _stabilizeStreamingText(rawTail, 0) : rawTail;

      if (_cachedRichBody == null ||
          _cachedSettledLen != _settledLen ||
          _cachedTailText != displayTail ||
          _cachedStreaming != isTyping ||
          themeChanged) {
        _cachedRichBody = _buildRichMarkdownBody(displayTail, t, showCursor: isTyping);
        _cachedSettledLen = _settledLen;
        _cachedTailText = displayTail;
        _cachedStreaming = isTyping;
        _cachedDark = t.isDark;
        _cachedAccent = t.accent;
        _cachedTextColor = t.text;
        _cachedPrimaryColor = t.primary;
        _cachedCardSolidColor = t.cardSolid;
        _cachedCodeBgColor = t.codeBg;
        _cachedSepColor = t.sep;
        _cachedGlassTier = glassTier;
        _cachedSearchQuery = _activeSearchQuery;
        _cachedSearchFocused = _activeSearchIsFocused;
      }
      _cachedVisibleLen = visibleLen;
      _cachedSourceText = widget.text;
    }
    final richBody = _cachedRichBody!;
    final thumbnailScope = widget.deliverables.isEmpty
        ? null
        : context.dependOnInheritedWidgetOfExactType<_ModelTurnOrigin>()?.thumbnailScope;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // Pure SelectionArea (no GlassContextMenu gesture hijack!) so users can freely
        // select & copy any snippet on both mobile long-press and desktop mouse drag.
        // Keep mounted whenever typing with non-empty source text so Frame 0 never collapses
        // if the first character is temporarily stripped syntax (e.g. leading `**`).
        if (_settledLen > 0 || displayTail.isNotEmpty || (isTyping && widget.text.isNotEmpty))
          GrassBagSelectableScope(
            onSelectionChanged: (content) {
              _selectedPlainText = content?.plainText ?? '';
            },
            contextMenuBuilder: widget.onQuoteText != null
                ? buildGrassBagSelectableContextMenuWithQuote(
                    onQuoteSelectedText: widget.onQuoteText!,
                    getSelectedText: () => _selectedPlainText,
                  )
                : buildGrassBagSelectableContextMenu,
            child: richBody,
          )
        else if (widget.showFooter &&
            !widget.hasPriorProse &&
            !isTyping &&
            widget.text.isEmpty &&
            widget.deliverables.isEmpty &&
            widget.completedToolCount > 0)
          SelectionContainer.disabled(
            child: Padding(
              padding: const EdgeInsets.only(bottom: 4),
              child: Row(
                children: [
                  Icon(CupertinoIcons.checkmark_circle_fill, size: 14, color: t.ok),
                  const SizedBox(width: 6),
                  Text(
                    '已完成 ${widget.completedToolCount} 项操作',
                    style: TextStyle(fontSize: 13, fontWeight: FontWeight.w500, color: t.text2),
                  ),
                ],
              ),
            ),
          ),
        for (final item in widget.deliverables) ...[
          const SizedBox(height: 14),
          SelectionContainer.disabled(
            child: GrassBagSpringTap(
              pressedScale: 0.975,
              enablePointerGlow: false,
              haptic: true,
              onTap: () {
                final store = ProviderScope.containerOf(context, listen: false);
                if (thumbnailScope != null &&
                    _generatedThumbnailScope(store.read(appProvider)) == thumbnailScope) {
                  widget.onDeliverableTap(item);
                }
              },
              child: GrassBagCard(
                borderRadius: 22,
                interactive: true,
                padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 12),
                child: Row(
                  children: [
                    Builder(
                      builder: (_) {
                        final nameLow = (item['name'] ?? '').toString().toLowerCase();
                        final pathStr = (item['path'] ?? '').toString();
                        final isImgDeliverable = RegExp(
                          r'\.(?:png|jpe?g|webp|gif|bmp)$',
                          caseSensitive: false,
                        ).hasMatch(nameLow.isNotEmpty ? nameLow : pathStr);
                        if (isImgDeliverable && pathStr.isNotEmpty && thumbnailScope != null) {
                          return _WorkspaceImageMiniThumb(path: pathStr, owner: thumbnailScope);
                        }
                        return GrassBagSquircleIcon(
                          icon: isImgDeliverable
                              ? CupertinoIcons.photo_fill
                              : CupertinoIcons.doc_text_fill,
                          color: t.ok,
                          size: 38,
                          iconSize: 18,
                        );
                      },
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            (item['name'] ?? '产物').toString(),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 14,
                              fontWeight: FontWeight.w600,
                              letterSpacing: -0.2,
                              color: t.text,
                            ),
                          ),
                          const SizedBox(height: 1.5),
                          Text(
                            () {
                              final note = (item['note'] ?? '生成产物').toString().trim();
                              final size = (item['size'] ?? '').toString().trim();
                              return size.isEmpty ? note : '$note · $size';
                            }(),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 11.5,
                              fontFeatures: const [FontFeature.tabularFigures()],
                              color: t.text3,
                            ),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(width: 8),
                    GrassBagFresnelGlassSurface(
                      isPill: true,
                      innerWell: true,
                      tintColor: t.primarySoft,
                      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text(
                            '预览',
                            style: TextStyle(
                              fontSize: 12,
                              fontWeight: FontWeight.w600,
                              color: t.primary,
                            ),
                          ),
                          const SizedBox(width: 2),
                          Icon(CupertinoIcons.chevron_right, size: 11.5, color: t.primary),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ],
        if (widget.subagentSteps.isNotEmpty && widget.onOpenSubagent != null) ...[
          const SizedBox(height: 10),
          SelectionContainer.disabled(
            child: Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                for (final sub in widget.subagentSteps)
                  GrassBagSpringTap(
                    pressedScale: 0.96,
                    enablePointerGlow: false,
                    haptic: true,
                    onTap: () => widget.onOpenSubagent!(sub),
                    child: GrassBagFresnelGlassSurface(
                      borderRadius: 12,
                      innerWell: true,
                      interactive: true,
                      tintColor: t.dusk.withValues(alpha: t.isDark ? 0.20 : 0.10),
                      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6.5),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          GrassBagStatusDot(
                            color: sub.status == 'running'
                                ? t.primary
                                : (sub.status == 'error' ? t.err : t.ok),
                            pulsing: sub.status == 'running',
                            size: 6.5,
                          ),
                          const SizedBox(width: 6),
                          ConstrainedBox(
                            constraints: const BoxConstraints(maxWidth: 190),
                            child: Text(
                              sub.title.trim().isNotEmpty ? sub.title.trim() : '子代理任务',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 12,
                                fontWeight: FontWeight.w600,
                                color: t.text,
                              ),
                            ),
                          ),
                          const SizedBox(width: 6),
                          Text(
                            '查看过程',
                            style: TextStyle(
                              fontSize: 11,
                              fontWeight: FontWeight.w600,
                              color: t.primary,
                            ),
                          ),
                          const SizedBox(width: 2),
                          Icon(CupertinoIcons.chevron_right, size: 11, color: t.primary),
                        ],
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ],
        // Single persistent slot for modified files across BOTH streaming and settled states
        // so stream completion NEVER unmounts & re-expands file pills from 0px!
        if (widget.showFooter &&
            (widget.isStreaming || !isTyping) &&
            widget.modifiedFiles.isNotEmpty) ...[
          const SizedBox(height: 10),
          SelectionContainer.disabled(
            child: _ModifiedFilesWrapStrip(
              files: widget.modifiedFiles,
              allExpanded: _allFilesExpanded,
              onExpandAll: () => setState(() => _allFilesExpanded = true),
            ),
          ),
        ],
        // Unified streaming -> completed footer cross-fade (constant >=44px slot & constant tree depth
        // so streaming completion NEVER suffers a 44px height dip!).
        SelectionContainer.disabled(
          child: GrassBagMotion.resize(
            context,
            duration: const Duration(milliseconds: 180),
            alignment: Alignment.topLeft,
            child: AnimatedSwitcher(
            duration: GrassBagMotion.duration(context, const Duration(milliseconds: 200)),
            switchInCurve: Curves.easeOutCubic,
            switchOutCurve: Curves.easeInCubic,
            layoutBuilder: (currentChild, previousChildren) => Stack(
              alignment: Alignment.topLeft,
              children: [
                ...previousChildren,
                if (currentChild != null) currentChild,
              ],
            ),
            child: (widget.showFooter &&
                    widget.isStreaming &&
                    (widget.text.isNotEmpty || widget.hasPriorProse))
                ? ConstrainedBox(
                    key: const ValueKey('reply-footer-live'),
                    constraints: const BoxConstraints(minHeight: 44),
                    child: Padding(
                      padding: const EdgeInsets.only(top: 6),
                      child: _LiveStreamFooterRow(
                        startedAtMs: widget.startedAtMs,
                        copied: _copied,
                        onCopy: _handleCopy,
                      ),
                    ),
                  )
                : (widget.showFooter && !isTyping)
                    ? ConstrainedBox(
                        key: const ValueKey('reply-footer-settled'),
                        constraints: const BoxConstraints(minHeight: 44),
                        child: _ReplyActionStripReveal(
                          animate: _animateActionStripEntrance,
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            mainAxisSize: MainAxisSize.min,
                            children: [
                Padding(
                  padding: const EdgeInsets.only(top: 6),
                  child: Wrap(
                    spacing: 6,
                    runSpacing: 6,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      if (widget.branchInfo != null &&
                          widget.branchInfo!.totalCount > 1 &&
                          widget.onSwitchBranch != null)
                        Padding(
                          padding: const EdgeInsets.only(right: 4),
                          child: _TurnBranchVariantPill(
                            currentIndex: widget.branchInfo!.currentIndex,
                            totalCount: widget.branchInfo!.totalCount,
                            onSwitch: widget.onSwitchBranch!,
                          ),
                        ),
                      if (widget.text.isNotEmpty || widget.hasPriorProse)
                        _QuietReplyAction(
                          icon: _copied ? CupertinoIcons.checkmark : CupertinoIcons.doc_on_doc,
                          iconWidget: GrassBagCopyMorphIcon(
                            copied: _copied,
                            color: t.text3,
                            copiedColor: t.ok,
                            size: 14,
                          ),
                          label: _copied ? '已复制' : '复制',
                          showLabel: false,
                          active: _copied,
                          onTap: _handleCopy,
                        ),
                      if (widget.onToggleSpeak != null &&
                          (widget.text.isNotEmpty || widget.hasPriorProse))
                        _QuietReplyAction(
                          icon: widget.isTtsSpeaking
                              ? CupertinoIcons.stop_circle_fill
                              : CupertinoIcons.speaker_2,
                          label: widget.isTtsSpeaking ? '停止朗读' : '朗读回复',
                          active: widget.isTtsSpeaking,
                          onTap: widget.onToggleSpeak!,
                        ),
                      if ((widget.text.isNotEmpty || widget.hasPriorProse) &&
                          widget.onQuoteText != null)
                        _QuietReplyAction(
                          icon: CupertinoIcons.quote_bubble,
                          label: '引用',
                          onTap: () {
                            final selected = _selectedPlainText.trim();
                            final payload = selected.isNotEmpty
                                ? selected
                                : (widget.quoteText ?? widget.text).trim();
                            if (payload.isNotEmpty) widget.onQuoteText!(payload);
                          },
                        ),
                      Consumer(
                        builder: (footerCtx, ref, __) {
                          final streaming = ref.watch(appProvider.select((s) => s.isStreaming));
                          final compactFooter = MediaQuery.sizeOf(footerCtx).width < 430;
                          return Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              if (widget.cancelledPartial && widget.onContinue != null) ...[
                                _QuietReplyAction(
                                  icon: CupertinoIcons.play_arrow_solid,
                                  label: '继续',
                                  showLabel: true,
                                  enabled: !streaming,
                                  onTap: widget.onContinue!,
                                ),
                                const SizedBox(width: 6),
                              ],
                              if (widget.onFork != null && !groupFork)
                                _QuietReplyAction(
                                  icon: CupertinoIcons.arrow_branch,
                                  label: '分叉对话',
                                  enabled: !streaming,
                                  onTap: widget.onFork!,
                                ),
                              if (widget.onRegenerate != null) ...[
                                if (widget.onFork != null && !groupFork) const SizedBox(width: 6),
                                Builder(
                                  builder: (regenCtx) => _QuietReplyAction(
                                    icon: CupertinoIcons.arrow_clockwise,
                                    label: '重新生成',
                                    enabled: !streaming,
                                    onTap: () {
                                      final snap = ref.read(appProvider);
                                      final ctrl = ref.read(appProvider.notifier);
                                      final activeEntry = snap.effectiveActiveModelEntry;
                                      final deepOpt = activeEntry?.efforts
                                          .where((e) =>
                                              e.id == 'high' ||
                                              e.id == 'xhigh' ||
                                              e.zhLabel == '高' ||
                                              e.zhLabel == '超高')
                                          .lastOrNull;
                                      final canUpgradeDepth = deepOpt != null &&
                                          deepOpt.id.toLowerCase() !=
                                              snap.modelEffortId.trim().toLowerCase();
                                      if (widget.onSwitchModelAndRetry == null && !canUpgradeDepth) {
                                        widget.onRegenerate!();
                                        return;
                                      }
                                      final box = regenCtx.findRenderObject();
                                      final Rect? targetRect =
                                          (box is RenderBox && box.hasSize && box.attached)
                                              ? (box.localToGlobal(Offset.zero) & box.size)
                                              : null;
                                      unawaited(
                                        showGrassBagGlassContextMenu(
                                          regenCtx,
                                          tier: snap.glassTier,
                                          targetRect: targetRect,
                                          preferAbove: true,
                                          menuWidth: 236.0,
                                          headerTitle: '重新生成回复',
                                          items: [
                                            GrassBagContextMenuItem(
                                              label: '直接重新生成',
                                              icon: CupertinoIcons.arrow_clockwise,
                                              accentColor: t.primary,
                                              onTap: widget.onRegenerate!,
                                            ),
                                            if (canUpgradeDepth)
                                              GrassBagContextMenuItem(
                                                label: '以「${deepOpt.zhLabel}」思考重答',
                                                icon: CupertinoIcons.sparkles,
                                                onTap: () {
                                                  unawaited(() async {
                                                    await ctrl.setReasoningEffort(deepOpt.id);
                                                    widget.onRegenerate!();
                                                  }());
                                                },
                                              ),
                                            if (widget.onSwitchModelAndRetry != null)
                                              GrassBagContextMenuItem(
                                                label: '换模型重新生成…',
                                                icon: CupertinoIcons.cube_box,
                                                dividerBefore: true,
                                                onTap: widget.onSwitchModelAndRetry!,
                                              ),
                                          ],
                                        ),
                                      );
                                    },
                                  ),
                                ),
                              ],
                              if (widget.onSwitchModelAndRetry != null ||
                                  widget.onExportTurnMarkdown != null ||
                                  widget.onCopyPlainText != null ||
                                  compactFooter) ...[
                                const SizedBox(width: 6),
                                Builder(
                                  builder: (moreCtx) => _QuietReplyAction(
                                    icon: CupertinoIcons.ellipsis,
                                    label: '更多操作',
                                    onTap: () {
                                      final box = moreCtx.findRenderObject();
                                      var anchor = Offset(
                                        MediaQuery.sizeOf(moreCtx).width * 0.5,
                                        MediaQuery.sizeOf(moreCtx).height * 0.65,
                                      );
                                      Rect? moreRect;
                                      if (box is RenderBox && box.hasSize && box.attached) {
                                        final p = box.localToGlobal(Offset.zero);
                                        moreRect = p & box.size;
                                        anchor = moreRect.center;
                                      }
                                      unawaited(
                                        showGrassBagGlassContextMenu(
                                          moreCtx,
                                          tier: ref.read(appProvider).glassTier,
                                          targetRect: moreRect,
                                          globalAnchor: anchor,
                                          preferAbove: true,
                                          menuWidth: 232.0,
                                          quickActions: compactFooter
                                              ? [
                                                  GrassBagContextMenuQuickAction(
                                                    label: '有帮助',
                                                    icon: widget.feedback == 'up'
                                                        ? CupertinoIcons.hand_thumbsup_fill
                                                        : CupertinoIcons.hand_thumbsup,
                                                    selected: widget.feedback == 'up',
                                                    onTap: () => widget.onFeedback('up'),
                                                  ),
                                                  GrassBagContextMenuQuickAction(
                                                    label: '需改进',
                                                    icon: widget.feedback == 'down'
                                                        ? CupertinoIcons.hand_thumbsdown_fill
                                                        : CupertinoIcons.hand_thumbsdown,
                                                    selected: widget.feedback == 'down',
                                                    accentColor:
                                                        widget.feedback == 'down' ? t.warn : null,
                                                    onTap: () => widget.onFeedback('down'),
                                                  ),
                                                ]
                                              : const [],
                                          items: [
                                            if (groupFork && widget.onFork != null)
                                              GrassBagContextMenuItem(
                                                label: '分叉对话',
                                                icon: CupertinoIcons.arrow_branch,
                                                enabled: !streaming,
                                                onTap: widget.onFork!,
                                              ),
                                            if (widget.onCopyPlainText != null)
                                              GrassBagContextMenuItem(
                                                label: '复制纯文本',
                                                icon: CupertinoIcons.doc_plaintext,
                                                onTap: widget.onCopyPlainText!,
                                              ),
                                            if (widget.onExportTurnMarkdown != null)
                                              GrassBagContextMenuItem(
                                                label: '复制本轮 Markdown',
                                                icon: CupertinoIcons.share,
                                                onTap: widget.onExportTurnMarkdown!,
                                              ),
                                            if (widget.onRecallTurn != null && !streaming)
                                              GrassBagContextMenuItem(
                                                label: '撤回本轮消息',
                                                icon: CupertinoIcons.arrow_uturn_left,
                                                dividerBefore: true,
                                                onTap: widget.onRecallTurn!,
                                              ),
                                            if (widget.onSwitchModelAndRetry != null && !streaming)
                                              GrassBagContextMenuItem(
                                                label: '换模型重新生成',
                                                icon: CupertinoIcons.cube_box,
                                                dividerBefore: true,
                                                onTap: widget.onSwitchModelAndRetry!,
                                              ),
                                            if (widget.onScrollToTurnTop != null &&
                                                (widget.text.length >= 240 ||
                                                    '\n'.allMatches(widget.text).length >= 8 ||
                                                    widget.completedToolCount >= 2 ||
                                                    widget.deliverables.isNotEmpty))
                                              GrassBagContextMenuItem(
                                                label: '回到本轮开头',
                                                icon: CupertinoIcons.arrow_up_to_line,
                                                dividerBefore: true,
                                                onTap: widget.onScrollToTurnTop!,
                                              ),
                                          ],
                                        ),
                                      );
                                    },
                                  ),
                                ),
                              ],
                            ],
                          );
                        },
                      ),
                      if (showJump)
                        _QuietReplyAction(
                          key: ValueKey('reply-scroll-turn-top-${widget.rawTurnId}'),
                          icon: CupertinoIcons.arrow_up_to_line,
                          label: '回到开头',
                          showLabel: footerWidth >= 360,
                          onTap: widget.onScrollToTurnTop!,
                        ),
                      if (MediaQuery.sizeOf(context).width >= 430 || widget.feedback == 'up')
                        _QuietReplyAction(
                          icon: widget.feedback == 'up'
                              ? CupertinoIcons.hand_thumbsup_fill
                              : CupertinoIcons.hand_thumbsup,
                          label: '赞',
                          active: widget.feedback == 'up',
                          onTap: () => widget.onFeedback('up'),
                        ),
                      if (MediaQuery.sizeOf(context).width >= 430 || widget.feedback == 'down')
                        _QuietReplyAction(
                          icon: widget.feedback == 'down'
                              ? CupertinoIcons.hand_thumbsdown_fill
                              : CupertinoIcons.hand_thumbsdown,
                          label: '踩',
                          active: widget.feedback == 'down',
                          warnActive: true,
                          onTap: () => widget.onFeedback('down'),
                        ),
                      if (widget.cancelledPartial)
                        Padding(
                          padding: const EdgeInsets.only(left: 4),
                          child: GrassBagFresnelGlassSurface(
                            isPill: true,
                            innerWell: true,
                            padding: const EdgeInsets.symmetric(horizontal: 8.5, vertical: 4),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Icon(CupertinoIcons.stop_circle, size: 11.5, color: t.text3),
                                const SizedBox(width: 4),
                                Text(
                                  '已停止生成',
                                  style: TextStyle(fontSize: 11, fontWeight: FontWeight.w500, color: t.text3),
                                ),
                              ],
                            ),
                          ),
                        ),
                      if (widget.usage != null &&
                          (widget.usage!.inputTokens > 0 ||
                              widget.usage!.outputTokens > 0 ||
                              (widget.usage!.cacheReadTokens ?? 0) > 0))
                        Padding(
                          padding: const EdgeInsets.only(left: 4),
                          child: _TurnUsageMicroBadge(
                            usage: widget.usage!,
                            toolCount: widget.completedToolCount,
                          ),
                        ),
                    ],
                  ),
                ),
              ],
            ),
          ),
          )
                    : const SizedBox.shrink(key: ValueKey('reply-footer-empty')),
            ),
          ),
        ),
      ],
    );
  }
}

class _AutoScrollSelectableTextSheetBody extends StatefulWidget {
  const _AutoScrollSelectableTextSheetBody({required this.child});

  final Widget child;

  @override
  State<_AutoScrollSelectableTextSheetBody> createState() =>
      _AutoScrollSelectableTextSheetBodyState();
}

class _AutoScrollSelectableTextSheetBodyState
    extends State<_AutoScrollSelectableTextSheetBody> {
  final ScrollController _ctrl = ScrollController();

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return SelectionArea(
      contextMenuBuilder: buildGrassBagSelectableContextMenu,
      child: GrassBagSelectionAutoScrollScope(
        scrollController: _ctrl,
        hotZoneExtent: 40.0,
        child: SingleChildScrollView(
          controller: _ctrl,
          physics: const BouncingScrollPhysics(),
          child: widget.child,
        ),
      ),
    );
  }
}

class _TableScrollMetrics {
  const _TableScrollMetrics({
    this.offset = 0.0,
    this.maxExtent = 0.0,
    this.viewport = 0.0,
  });

  final double offset;
  final double maxExtent;
  final double viewport;
}

class _MarkdownTableCard extends StatefulWidget {
  const _MarkdownTableCard({
    super.key,
    required this.headers,
    required this.alignments,
    required this.rows,
    required this.rawMarkdown,
    required this.spanBuilder,
    this.isStreaming = false,
  });

  final List<String> headers;
  final List<TextAlign> alignments;
  final List<List<String>> rows;
  final String rawMarkdown;
  final bool isStreaming;
  final List<InlineSpan> Function(
    String text,
    GrassBagTokens t,
    List<TapGestureRecognizer> outRecognizers,
  ) spanBuilder;

  @override
  State<_MarkdownTableCard> createState() => _MarkdownTableCardState();
}

class _CachedTableCell {
  const _CachedTableCell({
    required this.text,
    required this.spans,
    required this.recognizers,
  });

  final String text;
  final List<InlineSpan> spans;
  final List<TapGestureRecognizer> recognizers;
}

class _MarkdownTableCardState extends State<_MarkdownTableCard> {
  final GlobalKey _headerKey = GlobalKey();
  final ScrollController _hCtrl = ScrollController();
  final ValueNotifier<_TableScrollMetrics> _metricsNotifier =
      ValueNotifier<_TableScrollMetrics>(const _TableScrollMetrics());
  final ValueNotifier<bool> _draggingThumb = ValueNotifier<bool>(false);
  final ValueNotifier<bool> _hoveringTrack = ValueNotifier<bool>(false);
  final ValueNotifier<bool> _copied = ValueNotifier<bool>(false);
  final ValueNotifier<bool> _copiedCsv = ValueNotifier<bool>(false);
  bool _rowsExpanded = false;
  final List<_CachedTableCell> _headerCache = [];
  final List<List<_CachedTableCell>> _rowCache = [];
  bool? _cachedDark;
  Color? _cachedTextColor;
  Color? _cachedPrimaryColor;
  final List<TapGestureRecognizer> _pendingDisposeRecognizers = [];
  bool _pendingDisposeScheduled = false;
  bool _metricsSyncScheduled = false;
  double _dragStartLocalX = 0;
  double _dragStartOffset = 0;

  void _deferDisposeCellRecognizers(Iterable<TapGestureRecognizer> list) {
    _pendingDisposeRecognizers.addAll(list);
    if (_pendingDisposeScheduled || _pendingDisposeRecognizers.isEmpty) return;
    _pendingDisposeScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _pendingDisposeScheduled = false;
      for (final r in _pendingDisposeRecognizers) {
        r.dispose();
      }
      _pendingDisposeRecognizers.clear();
    });
  }

  void _clearCellCache({bool immediate = false}) {
    for (final c in _headerCache) {
      if (immediate) {
        for (final r in c.recognizers) {
          r.dispose();
        }
      } else {
        _deferDisposeCellRecognizers(c.recognizers);
      }
    }
    _headerCache.clear();
    for (final row in _rowCache) {
      for (final c in row) {
        if (immediate) {
          for (final r in c.recognizers) {
            r.dispose();
          }
        } else {
          _deferDisposeCellRecognizers(c.recognizers);
        }
      }
    }
    _rowCache.clear();
    if (immediate) {
      for (final r in _pendingDisposeRecognizers) {
        r.dispose();
      }
      _pendingDisposeRecognizers.clear();
    }
  }

  void _scheduleMetricsSync() {
    if (_metricsSyncScheduled) return;
    _metricsSyncScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _metricsSyncScheduled = false;
      _syncFromController();
    });
  }

  static final RegExp _cellMarkdownStripRe = RegExp(r'[*_`~\[\]]');
  static final RegExp _cellUrlStripRe = RegExp(r'\(https?://[^)]+\)');

  int _cachedWidthRowCount = -1;
  int _cachedWidthColCount = -1;
  double _cachedWidthCardW = -1;
  double _cachedTextScale = -1;
  String _cachedHeadersSig = '';
  String _cachedWidthSig = '';
  List<double>? _cachedRawWidths;
  Map<int, TableColumnWidth>? _cachedColWidths;

  @override
  void initState() {
    super.initState();
    _hCtrl.addListener(_syncFromController);
    _scheduleMetricsSync();
  }

  @override
  void didUpdateWidget(covariant _MarkdownTableCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.isStreaming && !widget.isStreaming) {
      // Recompute final settled column widths cleanly once streaming finishes so any
      // cell that shrank or settled after streaming doesn't retain stale max widths.
      _cachedRawWidths = null;
      _cachedColWidths = null;
    }
    if (oldWidget.rows.length != widget.rows.length ||
        oldWidget.headers.length != widget.headers.length ||
        oldWidget.isStreaming != widget.isStreaming) {
      _scheduleMetricsSync();
    }
  }

  @override
  void dispose() {
    _hCtrl.removeListener(_syncFromController);
    _hCtrl.dispose();
    _metricsNotifier.dispose();
    _draggingThumb.dispose();
    _hoveringTrack.dispose();
    _copied.dispose();
    _copiedCsv.dispose();
    _clearCellCache(immediate: true);
    super.dispose();
  }

  void _syncFromController() {
    if (!mounted || !_hCtrl.hasClients) return;
    final pos = _hCtrl.position;
    if (!pos.hasContentDimensions || !pos.hasViewportDimension) return;
    _applyMetrics(pos.pixels, pos.maxScrollExtent, pos.viewportDimension);
  }

  void _applyMetrics(double offset, double maxExtent, double viewport) {
    final nextOffset = offset.clamp(0.0, maxExtent < 0 ? 0.0 : maxExtent);
    final nextMax = maxExtent < 0 ? 0.0 : maxExtent;
    final nextVp = viewport < 0 ? 0.0 : viewport;
    final cur = _metricsNotifier.value;
    if ((nextOffset - cur.offset).abs() > 0.5 ||
        (nextMax - cur.maxExtent).abs() > 0.5 ||
        (nextVp - cur.viewport).abs() > 0.5) {
      // Pure ValueNotifier update -> ZERO Table rebuilds & ZERO IntrinsicColumnWidth re-layout during scroll!
      _metricsNotifier.value = _TableScrollMetrics(
        offset: nextOffset,
        maxExtent: nextMax,
        viewport: nextVp,
      );
    }
  }

  void _nudgeBy(double delta) {
    final maxExt = _metricsNotifier.value.maxExtent;
    if (!_hCtrl.hasClients || maxExt <= 0) return;
    final target = (_hCtrl.offset + delta).clamp(0.0, maxExt);
    _hCtrl.animateTo(
      target,
      duration: const Duration(milliseconds: 220),
      curve: Curves.easeOutCubic,
    );
  }

  void _handlePointerSignal(PointerSignalEvent event) {
    final maxExt = _metricsNotifier.value.maxExtent;
    if (event is! PointerScrollEvent || !_hCtrl.hasClients || maxExt <= 0) return;
    final dx = event.scrollDelta.dx;
    final dy = event.scrollDelta.dy;
    double delta = 0;
    if (dx.abs() > 0.1) {
      delta = dx;
    } else if (HardwareKeyboard.instance.isShiftPressed && dy.abs() > 0.1) {
      delta = dy;
    }
    if (delta == 0) return;
    final target = (_hCtrl.offset + delta).clamp(0.0, maxExt);
    if ((target - _hCtrl.offset).abs() > 0.1) {
      GestureBinding.instance.pointerSignalResolver.register(event, (PointerSignalEvent _) {
        if (!mounted || !_hCtrl.hasClients) return;
        final liveMax = _hCtrl.position.maxScrollExtent;
        final liveTarget = (_hCtrl.offset + delta).clamp(0.0, liveMax);
        if ((liveTarget - _hCtrl.offset).abs() > 0.1) {
          _hCtrl.jumpTo(liveTarget);
        }
      });
    }
  }

  void _copyMarkdown() {
    Clipboard.setData(ClipboardData(text: widget.rawMarkdown));
    _copied.value = true;
    Future<void>.delayed(const Duration(milliseconds: 1400), () {
      if (mounted) _copied.value = false;
    });
  }

  void _copyCsv() {
    String csvCell(String raw) {
      final clean = raw
          .replaceAll(_AssistantBodyState._htmlBrTagRe, ' ')
          .replaceAll('\n', ' ')
          .trim();
      if (clean.contains(',') || clean.contains('"') || clean.contains('\n')) {
        return '"${clean.replaceAll('"', '""')}"';
      }
      return clean;
    }

    final buf = StringBuffer();
    buf.writeln(widget.headers.map(csvCell).join(','));
    for (final row in widget.rows) {
      final padded = [
        for (var ci = 0; ci < widget.headers.length; ci++)
          csvCell(ci < row.length ? row[ci] : ''),
      ];
      buf.writeln(padded.join(','));
    }
    Clipboard.setData(ClipboardData(text: buf.toString().trimRight()));
    _copiedCsv.value = true;
    Future<void>.delayed(const Duration(milliseconds: 1400), () {
      if (mounted) _copiedCsv.value = false;
    });
  }

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final isSolid = resolveAmbientGlassTier(context) == GrassBagGlassTier.solid;
    final cardBg = isSolid
        ? t.cardSolid
        : (t.isDark
            ? t.cardSolid.withValues(alpha: 0.78)
            : Colors.white.withValues(alpha: 0.76));
    final headerBg = isSolid
        ? (t.isDark ? Color.lerp(t.cardSolid, Colors.white, 0.075)! : t.bgGrouped)
        : (t.isDark
            ? Colors.white.withValues(alpha: 0.06)
            : const Color(0x0B0F2840));
    final stripeBg = t.isDark
        ? Colors.white.withValues(alpha: 0.025)
        : t.text.withValues(alpha: 0.025);

    // Incremental per-cell inline Markdown span cache: completed rows in a growing streaming table
    // hit O(1) string equality with ZERO re-parsing or TapGestureRecognizer churn!
    if (_cachedDark != t.isDark ||
        _cachedTextColor != t.text ||
        _cachedPrimaryColor != t.primary) {
      _clearCellCache();
      _cachedDark = t.isDark;
      _cachedTextColor = t.text;
      _cachedPrimaryColor = t.primary;
    }

    final colCount = widget.headers.length;
    while (_headerCache.length > colCount) {
      _deferDisposeCellRecognizers(_headerCache.removeLast().recognizers);
    }
    final headerSpans = List<List<InlineSpan>>.generate(colCount, (ci) {
      final text = widget.headers[ci];
      if (ci < _headerCache.length && _headerCache[ci].text == text) {
        return _headerCache[ci].spans;
      }
      final recs = <TapGestureRecognizer>[];
      final spans = widget.spanBuilder(text, t, recs);
      final cell = _CachedTableCell(text: text, spans: spans, recognizers: recs);
      if (ci < _headerCache.length) {
        _deferDisposeCellRecognizers(_headerCache[ci].recognizers);
        _headerCache[ci] = cell;
      } else {
        _headerCache.add(cell);
      }
      return spans;
    }, growable: false);

    final rowCount = widget.rows.length;
    while (_rowCache.length > rowCount) {
      for (final c in _rowCache.removeLast()) {
        _deferDisposeCellRecognizers(c.recognizers);
      }
    }
    final rowSpans = List<List<List<InlineSpan>>>.generate(rowCount, (ri) {
      if (ri >= _rowCache.length) {
        _rowCache.add(<_CachedTableCell>[]);
      }
      final cachedRow = _rowCache[ri];
      while (cachedRow.length > colCount) {
        _deferDisposeCellRecognizers(cachedRow.removeLast().recognizers);
      }
      final srcRow = widget.rows[ri];
      return List<List<InlineSpan>>.generate(colCount, (ci) {
        final text = ci < srcRow.length ? srcRow[ci] : '';
        if (ci < cachedRow.length && cachedRow[ci].text == text) {
          return cachedRow[ci].spans;
        }
        final recs = <TapGestureRecognizer>[];
        final spans = widget.spanBuilder(text, t, recs);
        final cell = _CachedTableCell(text: text, spans: spans, recognizers: recs);
        if (ci < cachedRow.length) {
          _deferDisposeCellRecognizers(cachedRow[ci].recognizers);
          cachedRow[ci] = cell;
        } else {
          cachedRow.add(cell);
        }
        return spans;
      }, growable: false);
    }, growable: false);

    return LayoutBuilder(
      builder: (context, constraints) {
        final maxCardW = constraints.maxWidth.isFinite ? constraints.maxWidth : 640.0;
        final textScale = MediaQuery.textScalerOf(context).scale(1.0).clamp(0.85, 2.2);
        final cellMaxW = (maxCardW >= 620 ? 300.0 : (maxCardW >= 420 ? 235.0 : 195.0)) *
            math.min(textScale, 1.35);

        // Precompute fixed column widths incrementally during streaming:
        // hysteresis-lock column widths during active streaming on completed row count so
        // table columns NEVER thrash horizontally on every single streamed character!
        final sampleLimit = widget.rows.length < 80 ? widget.rows.length : 80;
        final headersSig = widget.headers.join('|');
        final lastRowSig = (!widget.isStreaming && sampleLimit > 0)
            ? widget.rows[sampleLimit - 1].join('|')
            : 'stream:$sampleLimit';
        final widthSig = '$headersSig#$lastRowSig';
        Map<int, TableColumnWidth> colWidths;
        if (_cachedColWidths != null &&
            _cachedWidthColCount == colCount &&
            _cachedWidthRowCount == sampleLimit &&
            (_cachedWidthCardW - maxCardW).abs() < 1.0 &&
            (_cachedTextScale - textScale).abs() < 0.01 &&
            _cachedWidthSig == widthSig) {
          colWidths = _cachedColWidths!;
        } else {
          double estimatedCellWidth(String raw, {bool isHeader = false}) {
            // Split on `<br>` / `\n` so multi-line table cells measure max single-line width
            // instead of summing all wrapped lines onto one giant inflated column!
            final lines = raw.replaceAll(_AssistantBodyState._htmlBrTagRe, '\n').split('\n');
            double maxUnits = 0;
            for (final ln in lines) {
              final stripped = ln
                  .replaceAll(_cellMarkdownStripRe, '')
                  .replaceAll(_cellUrlStripRe, '');
              double units = 0;
              for (final rune in stripped.runes) {
                units += (rune > 0x2E80) ? 1.85 : 0.96;
              }
              if (units > maxUnits) maxUnits = units;
            }
            final px = maxUnits * (isHeader ? 8.2 : 7.8) * textScale + 30.0;
            return px.clamp(68.0, cellMaxW);
          }

          final canIncremental = _cachedRawWidths != null &&
              _cachedRawWidths!.length == colCount &&
              _cachedWidthColCount == colCount &&
              _cachedHeadersSig == headersSig &&
              (_cachedWidthCardW - maxCardW).abs() < 1.0 &&
              (_cachedTextScale - textScale).abs() < 0.01 &&
              sampleLimit >= _cachedWidthRowCount &&
              _cachedWidthRowCount >= 0;

          final String? tableLruKey = !widget.isStreaming
              ? '${widget.rawMarkdown.hashCode}|${widget.rawMarkdown.length}|${maxCardW.round()}|${textScale.toStringAsFixed(2)}'
              : null;
          final List<double>? crossMountWidths =
              tableLruKey != null ? _lruGet(_tableRawWidthsLru, tableLruKey) : null;

          final List<double> rawWidths;
          if (crossMountWidths != null && crossMountWidths.length == colCount) {
            rawWidths = crossMountWidths;
            _cachedRawWidths = rawWidths;
          } else if (canIncremental) {
            rawWidths = _cachedRawWidths!;
            final startRow = math.max(0, _cachedWidthRowCount - 1);
            for (int ri = startRow; ri < sampleLimit; ri++) {
              final row = widget.rows[ri];
              final len = math.min(colCount, row.length);
              for (int ci = 0; ci < len; ci++) {
                final cw = estimatedCellWidth(row[ci]);
                if (cw > rawWidths[ci]) rawWidths[ci] = cw;
              }
            }
          } else {
            rawWidths = List<double>.filled(colCount, 68.0);
            for (int ci = 0; ci < colCount; ci++) {
              double w = estimatedCellWidth(widget.headers[ci], isHeader: true);
              for (int ri = 0; ri < sampleLimit; ri++) {
                final row = widget.rows[ri];
                if (ci < row.length) {
                  final cw = estimatedCellWidth(row[ci]);
                  if (cw > w) w = cw;
                }
              }
              rawWidths[ci] = w;
            }
            _cachedRawWidths = rawWidths;
            if (tableLruKey != null) {
              _lruPut(
                _tableRawWidthsLru,
                tableLruKey,
                List<double>.of(rawWidths, growable: false),
                _kMaxTableRawWidthsLru,
              );
            }
          }

          double totalW = 0;
          for (int ci = 0; ci < colCount; ci++) {
            totalW += rawWidths[ci];
          }
          colWidths = <int, TableColumnWidth>{};
          // If total table width is narrower than card width, gently stretch columns
          // proportionally so compact tables fill the card cleanly.
          if (totalW > 0 && totalW < maxCardW - 2 && colCount > 0) {
            final scale = ((maxCardW - 2) / totalW).clamp(1.0, 1.85);
            for (int ci = 0; ci < colCount; ci++) {
              colWidths[ci] = FixedColumnWidth((rawWidths[ci] * scale).clamp(68.0, cellMaxW));
            }
          } else {
            for (int ci = 0; ci < colCount; ci++) {
              colWidths[ci] = FixedColumnWidth(rawWidths[ci]);
            }
          }
          _cachedColWidths = colWidths;
          _cachedWidthColCount = colCount;
          _cachedWidthRowCount = sampleLimit;
          _cachedWidthCardW = maxCardW;
          _cachedTextScale = textScale;
          _cachedHeadersSig = headersSig;
          _cachedWidthSig = widthSig;
        }

        final tableContent = Listener(
          onPointerSignal: _handlePointerSignal,
          child: NotificationListener<ScrollMetricsNotification>(
            onNotification: (n) {
              if (n.metrics.axis == Axis.horizontal) {
                _scheduleMetricsSync();
              }
              return false;
            },
            child: ScrollConfiguration(
              behavior: ScrollConfiguration.of(context).copyWith(
                scrollbars: false,
                dragDevices: const {
                  PointerDeviceKind.touch,
                  PointerDeviceKind.trackpad,
                  PointerDeviceKind.stylus,
                },
              ),
              child: SingleChildScrollView(
                controller: _hCtrl,
                scrollDirection: Axis.horizontal,
                physics: const ClampingScrollPhysics(),
                child: Table(
                  columnWidths: colWidths,
                  defaultColumnWidth: FixedColumnWidth(cellMaxW),
                  defaultVerticalAlignment: TableCellVerticalAlignment.middle,
                  border: TableBorder(
                    horizontalInside: BorderSide(color: t.sep, width: 0.5),
                    verticalInside: BorderSide(
                      color: t.sep.withValues(alpha: t.sep.a * 0.65),
                      width: 0.5,
                    ),
                  ),
                  children: [
                    TableRow(
                      decoration: BoxDecoration(color: headerBg),
                      children: [
                        for (int ci = 0; ci < widget.headers.length; ci++)
                          ConstrainedBox(
                            constraints: BoxConstraints(
                              minWidth: 56,
                              maxWidth: cellMaxW,
                            ),
                            child: Padding(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 13,
                                vertical: 9.5,
                              ),
                              child: Text.rich(
                                TextSpan(
                                  style: TextStyle(
                                    fontSize: 12.5,
                                    fontWeight: FontWeight.w600,
                                    height: 1.38,
                                    color: t.text,
                                  ),
                                  children: headerSpans[ci],
                                ),
                                textAlign: ci < widget.alignments.length
                                    ? widget.alignments[ci]
                                    : TextAlign.left,
                              ),
                            ),
                          ),
                      ],
                    ),
                    for (int ri = 0;
                        ri <
                            ((!widget.isStreaming && !_rowsExpanded && widget.rows.length > 25)
                                ? 25
                                : widget.rows.length);
                        ri++)
                      TableRow(
                        decoration: ri.isOdd ? BoxDecoration(color: stripeBg) : null,
                        children: [
                          for (int ci = 0; ci < widget.headers.length; ci++)
                            ConstrainedBox(
                              constraints: BoxConstraints(
                                minWidth: 56,
                                maxWidth: cellMaxW,
                              ),
                              child: Padding(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 13,
                                  vertical: 8.5,
                                ),
                                child: Text.rich(
                                  TextSpan(
                                    style: TextStyle(
                                      fontSize: 13,
                                      height: 1.48,
                                      color: t.text2,
                                    ),
                                    children: rowSpans[ri][ci],
                                  ),
                                  textAlign: ci < widget.alignments.length
                                      ? widget.alignments[ci]
                                      : TextAlign.left,
                                ),
                              ),
                            ),
                        ],
                      ),
                  ],
                ),
              ),
            ),
          ),
        );

        final double tableTotalW = colWidths.values.fold<double>(
          0.0,
          (acc, w) => acc + (w is FixedColumnWidth ? w.value : cellMaxW),
        );
        final tableTier = resolveAmbientGlassTier(context);
        final tableSolid = tableTier == GrassBagGlassTier.solid;
        final tableCard = DecoratedBox(
          key: _headerKey,
          decoration: ShapeDecoration(
            color: cardBg,
            shape: RoundedSuperellipseBorder(
              borderRadius: BorderRadius.circular(16),
              side: tableSolid
                  ? BorderSide(
                      color: t.isDark ? Colors.white.withValues(alpha: 0.11) : t.sep,
                      width: 0.75,
                    )
                  : BorderSide.none,
            ),
          ),
          child: ClipRSuperellipse(
            borderRadius: BorderRadius.circular(16),
            child: ValueListenableBuilder<_TableScrollMetrics>(
              valueListenable: _metricsNotifier,
              child: tableContent,
              builder: (context, m, staticTable) {
                final canScroll = m.maxExtent > 1.0;
                final canScrollLeft = canScroll && m.offset > 2.0;
                final canScrollRight = canScroll && m.offset < m.maxExtent - 2.0;

                final edgeFadeBg = isSolid ? t.cardSolid : cardBg.withValues(alpha: 0.94);
                return Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    // Constant-depth Stack (never wraps/unwraps ShaderMask around staticTable)
                    // so horizontal scroll metrics sync NEVER unmounts the Table or wipes selection!
                    Stack(
                      children: [
                        staticTable!,
                        if (canScrollLeft)
                          Positioned(
                            top: 0,
                            bottom: 0,
                            left: 0,
                            width: 18,
                            child: IgnorePointer(
                              child: DecoratedBox(
                                decoration: BoxDecoration(
                                  gradient: LinearGradient(
                                    begin: Alignment.centerLeft,
                                    end: Alignment.centerRight,
                                    colors: [edgeFadeBg, edgeFadeBg.withValues(alpha: 0.0)],
                                  ),
                                ),
                              ),
                            ),
                          ),
                        if (canScrollRight)
                          Positioned(
                            top: 0,
                            bottom: 0,
                            right: 0,
                            width: 22,
                            child: IgnorePointer(
                              child: DecoratedBox(
                                decoration: BoxDecoration(
                                  gradient: LinearGradient(
                                    begin: Alignment.centerRight,
                                    end: Alignment.centerLeft,
                                    colors: [edgeFadeBg, edgeFadeBg.withValues(alpha: 0.0)],
                                  ),
                                ),
                              ),
                            ),
                          ),
                      ],
                    ),
                    SelectionContainer.disabled(
                      child: Container(
                        width: canScroll
                            ? maxCardW
                            : math.min(
                                math.max(
                                  248.0,
                                  m.viewport > 1.0 ? m.viewport : tableTotalW,
                                ),
                                maxCardW,
                              ),
                        height: 34,
                        padding: const EdgeInsets.symmetric(horizontal: 8),
                        decoration: BoxDecoration(
                          color: headerBg.withValues(alpha: headerBg.a * 0.72),
                          border: Border(top: BorderSide(color: t.sep, width: 0.5)),
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.max,
                          mainAxisAlignment:
                              canScroll ? MainAxisAlignment.start : MainAxisAlignment.end,
                          children: [
                            if (canScroll) ...[
                              _TableNudgeButton(
                                icon: CupertinoIcons.chevron_left,
                                enabled: canScrollLeft,
                                onTap: () =>
                                    _nudgeBy(-(m.viewport > 0 ? m.viewport * 0.65 : 180.0)),
                              ),
                              const SizedBox(width: 4),
                              Expanded(
                                child: ListenableBuilder(
                                  listenable: Listenable.merge([_draggingThumb, _hoveringTrack]),
                                  builder: (_, __) {
                                    final dragging = _draggingThumb.value;
                                    final hovering = _hoveringTrack.value;
                                    return MouseRegion(
                                      cursor: dragging
                                          ? SystemMouseCursors.grabbing
                                          : SystemMouseCursors.grab,
                                      onEnter: (_) => _hoveringTrack.value = true,
                                      onExit: (_) => _hoveringTrack.value = false,
                                      child: LayoutBuilder(
                                        builder: (ctx, trackBox) {
                                          final trackW = trackBox.maxWidth;
                                          final totalW = m.viewport + m.maxExtent;
                                          final thumbW = (totalW > 0 && trackW > 34.0)
                                              ? (trackW * (m.viewport / totalW)).clamp(34.0, trackW)
                                              : trackW;
                                          final avail = (trackW - thumbW).clamp(0.0, trackW);
                                          final thumbLeft = m.maxExtent > 0
                                              ? avail * (m.offset / m.maxExtent).clamp(0.0, 1.0)
                                              : 0.0;

                                          return GestureDetector(
                                            behavior: HitTestBehavior.opaque,
                                            onTapDown: (d) {
                                              if (!_hCtrl.hasClients || avail <= 0) return;
                                              final ratio =
                                                  ((d.localPosition.dx - thumbW / 2) / avail)
                                                      .clamp(0.0, 1.0);
                                              _hCtrl.animateTo(
                                                ratio * m.maxExtent,
                                                duration: const Duration(milliseconds: 180),
                                                curve: Curves.easeOutCubic,
                                              );
                                            },
                                            onHorizontalDragStart: (d) {
                                              if (!_hCtrl.hasClients) return;
                                              _draggingThumb.value = true;
                                              _dragStartLocalX = d.localPosition.dx;
                                              _dragStartOffset = _hCtrl.offset;
                                            },
                                            onHorizontalDragUpdate: (d) {
                                              if (!_hCtrl.hasClients || avail <= 0) return;
                                              final dx = d.localPosition.dx - _dragStartLocalX;
                                              final next =
                                                  (_dragStartOffset + (dx / avail) * m.maxExtent)
                                                      .clamp(0.0, m.maxExtent);
                                              _hCtrl.jumpTo(next);
                                            },
                                            onHorizontalDragEnd: (_) {
                                              if (mounted) _draggingThumb.value = false;
                                            },
                                            onHorizontalDragCancel: () {
                                              if (mounted) _draggingThumb.value = false;
                                            },
                                            child: SizedBox(
                                              height: 26,
                                              child: Stack(
                                                alignment: Alignment.centerLeft,
                                                children: [
                                                  Container(
                                                    height: 6,
                                                    decoration: BoxDecoration(
                                                      color: t.isDark
                                                          ? Colors.white.withValues(alpha: 0.08)
                                                          : Colors.black.withValues(alpha: 0.07),
                                                      borderRadius: BorderRadius.circular(999),
                                                    ),
                                                  ),
                                                  Positioned(
                                                    left: thumbLeft,
                                                    child: AnimatedContainer(
                                                      duration: const Duration(milliseconds: 100),
                                                      width: thumbW,
                                                      height: (dragging || hovering) ? 7.5 : 6.0,
                                                      decoration: BoxDecoration(
                                                        color: dragging
                                                            ? t.primary
                                                            : (hovering
                                                                ? t.text2.withValues(alpha: 0.65)
                                                                : t.text3.withValues(alpha: 0.55)),
                                                        borderRadius: BorderRadius.circular(999),
                                                      ),
                                                    ),
                                                  ),
                                                ],
                                              ),
                                            ),
                                          );
                                        },
                                      ),
                                    );
                                  },
                                ),
                              ),
                              const SizedBox(width: 4),
                              _TableNudgeButton(
                                icon: CupertinoIcons.chevron_right,
                                enabled: canScrollRight,
                                onTap: () =>
                                    _nudgeBy(m.viewport > 0 ? m.viewport * 0.65 : 180.0),
                              ),
                              Container(
                                width: 0.5,
                                height: 14,
                                margin: const EdgeInsets.symmetric(horizontal: 6),
                                color: t.sep,
                              ),
                            ],
                            if (widget.isStreaming) ...[
                              SizedBox(
                                width: 14,
                                height: 14,
                                child: _BreathingStatusDot(color: t.primary),
                              ),
                              const SizedBox(width: 6),
                            ],
                            if (!widget.isStreaming && widget.rows.length > 25) ...[
                              GrassBagSpringTap(
                                onTap: () {
                                  if (_rowsExpanded) {
                                    _collapseWithViewportAnchor(
                                      context: context,
                                      headerKey: _headerKey,
                                      onCollapse: () => setState(() => _rowsExpanded = false),
                                    );
                                  } else {
                                    setState(() => _rowsExpanded = true);
                                  }
                                },
                                pressedScale: 0.94,
                                enablePointerGlow: false,
                                haptic: true,
                                child: GrassBagFresnelGlassSurface(
                                  isPill: true,
                                  innerWell: true,
                                  interactive: true,
                                  tintColor: t.primarySoft,
                                  padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3.5),
                                  child: Text(
                                    _rowsExpanded
                                        ? '收起表格'
                                        : '展开剩余 ${widget.rows.length - 25} 行',
                                    style: TextStyle(
                                      fontSize: 11,
                                      fontWeight: FontWeight.w600,
                                      color: t.primary,
                                    ),
                                  ),
                                ),
                              ),
                              const SizedBox(width: 6),
                            ],
                            ValueListenableBuilder<bool>(
                              valueListenable: _copiedCsv,
                              builder: (_, copiedCsv, __) => GrassBagSpringTap(
                                onTap: _copyCsv,
                                pressedScale: 0.92,
                                enablePointerGlow: false,
                                haptic: true,
                                child: GrassBagFresnelGlassSurface(
                                  isPill: true,
                                  innerWell: true,
                                  interactive: true,
                                  tintColor: copiedCsv ? t.okSoft : null,
                                  padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3.5),
                                  child: Text(
                                    copiedCsv ? '已复制 CSV' : 'CSV',
                                    style: TextStyle(
                                      fontSize: 11,
                                      fontWeight: FontWeight.w600,
                                      color: copiedCsv ? t.ok : t.text3,
                                    ),
                                  ),
                                ),
                              ),
                            ),
                            const SizedBox(width: 6),
                            ValueListenableBuilder<bool>(
                              valueListenable: _copied,
                              builder: (_, copied, __) => GrassBagSpringTap(
                                onTap: _copyMarkdown,
                                pressedScale: 0.92,
                                enablePointerGlow: false,
                                haptic: true,
                                child: GrassBagFresnelGlassSurface(
                                  isPill: true,
                                  innerWell: true,
                                  interactive: true,
                                  tintColor: copied ? t.okSoft : null,
                                  padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3.5),
                                  child: Row(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      Icon(
                                        copied
                                            ? CupertinoIcons.checkmark
                                            : CupertinoIcons.doc_on_doc,
                                        size: 11.5,
                                        color: copied ? t.ok : t.text3,
                                      ),
                                      const SizedBox(width: 3.5),
                                      Text(
                                        copied ? '已复制' : '复制表格',
                                        style: TextStyle(
                                          fontSize: 11,
                                          fontWeight: FontWeight.w600,
                                          color: copied ? t.ok : t.text3,
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ],
                );
              },
            ),
          ),
        );

        return Align(
          alignment: Alignment.centerLeft,
          child: Padding(
            padding: const EdgeInsets.only(top: 4, bottom: 12),
            child: tableSolid
                ? tableCard
                : CustomPaint(
                    foregroundPainter: GrassBagFresnelRimPainter(
                      isDark: t.isDark,
                      borderRadius: 16,
                      innerWell: true,
                      frosted: tableTier == GrassBagGlassTier.frosted,
                      paintTopSheen: false,
                      strokeWidth: 0.8,
                    ),
                    child: tableCard,
                  ),
          ),
        );
      },
    );
  }
}

class _TableNudgeButton extends StatelessWidget {
  const _TableNudgeButton({
    required this.icon,
    required this.enabled,
    required this.onTap,
  });

  final IconData icon;
  final bool enabled;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: enabled ? onTap : null,
      child: SizedBox(
        width: 34,
        height: 32,
        child: Center(
          child: Icon(
            icon,
            size: 12.5,
            color: enabled ? t.text2 : t.text3.withValues(alpha: 0.30),
          ),
        ),
      ),
    );
  }
}

final RegExp _mdCalloutRe = RegExp(
  r'^\[!(NOTE|TIP|IMPORTANT|WARNING|CAUTION)\](?:\s+|$)',
  caseSensitive: false,
);
final RegExp _latexEnvRe = RegExp(
  r'\\(?:begin|end)\{(?:aligned|align\*?|gather\*?|equation\*?|cases|split|matrix|pmatrix|bmatrix|Bmatrix|vmatrix|Vmatrix|array)\}',
);
final RegExp _latexLineBreakRe = RegExp(r'\\\\(?:\[[^\]]*\])?');
final RegExp _latexBbRe = RegExp(r'\\mathbb\{([RNZQC])\}');
final RegExp _latexSymbolRe = RegExp(r'\\[a-zA-Z]+|\\[,;!]');
final RegExp _latexSupBracedRe = RegExp(r'\^\{([0-9+\-ni=()]+)\}');
final RegExp _latexSubBracedRe = RegExp(r'_\{([0-9+\-ijknx=()]+)\}');
final RegExp _latexSupSingleRe = RegExp(r'\^([0-9+\-ni])');
final RegExp _latexSubSingleRe = RegExp(r'_([0-9+\-ijknx])');

const Map<String, String> _latexBbMap = <String, String>{
  'R': 'ℝ',
  'N': 'ℕ',
  'Z': 'ℤ',
  'Q': 'ℚ',
  'C': 'ℂ',
};

const Map<String, String> _latexSymbolMap = <String, String>{
  r'\alpha': 'α',
  r'\beta': 'β',
  r'\gamma': 'γ',
  r'\delta': 'δ',
  r'\epsilon': 'ε',
  r'\varepsilon': 'ε',
  r'\theta': 'θ',
  r'\lambda': 'λ',
  r'\mu': 'μ',
  r'\nu': 'ν',
  r'\xi': 'ξ',
  r'\pi': 'π',
  r'\rho': 'ρ',
  r'\sigma': 'σ',
  r'\tau': 'τ',
  r'\phi': 'φ',
  r'\varphi': 'φ',
  r'\chi': 'χ',
  r'\psi': 'ψ',
  r'\omega': 'ω',
  r'\Gamma': 'Γ',
  r'\Delta': 'Δ',
  r'\Theta': 'Θ',
  r'\Lambda': 'Λ',
  r'\Pi': 'Π',
  r'\Sigma': 'Σ',
  r'\Phi': 'Φ',
  r'\Psi': 'Ψ',
  r'\Omega': 'Ω',
  r'\infty': '∞',
  r'\pm': '±',
  r'\mp': '∓',
  r'\times': '×',
  r'\div': '÷',
  r'\cdot': '·',
  r'\dots': '…',
  r'\cdots': '⋯',
  r'\ldots': '…',
  r'\leq': '≤',
  r'\le': '≤',
  r'\geq': '≥',
  r'\ge': '≥',
  r'\neq': '≠',
  r'\ne': '≠',
  r'\approx': '≈',
  r'\equiv': '≡',
  r'\sim': '∼',
  r'\propto': '∝',
  r'\rightarrow': '→',
  r'\to': '→',
  r'\leftarrow': '←',
  r'\leftrightarrow': '↔',
  r'\Rightarrow': '⇒',
  r'\Leftarrow': '⇐',
  r'\Leftrightarrow': '⇔',
  r'\iff': '⇔',
  r'\implies': '⇒',
  r'\impliedby': '⇐',
  r'\mapsto': '↦',
  r'\in': '∈',
  r'\notin': '∉',
  r'\subset': '⊂',
  r'\subseteq': '⊆',
  r'\cup': '∪',
  r'\cap': '∩',
  r'\emptyset': '∅',
  r'\forall': '∀',
  r'\exists': '∃',
  r'\partial': '∂',
  r'\nabla': '∇',
  r'\sum': '∑',
  r'\prod': '∏',
  r'\int': '∫',
  r'\cong': '≅',
  r'\simeq': '≃',
  r'\perp': '⊥',
  r'\parallel': '∥',
  r'\mid': '∣',
  r'\sin': 'sin',
  r'\cos': 'cos',
  r'\tan': 'tan',
  r'\log': 'log',
  r'\ln': 'ln',
  r'\lim': 'lim',
  r'\max': 'max',
  r'\min': 'min',
  r'\sup': 'sup',
  r'\inf': 'inf',
  r'\exp': 'exp',
  r'\det': 'det',
  r'\arg': 'arg',
  r'\gcd': 'gcd',
  r'\deg': 'deg',
  r'\degree': '°',
  r'\vdots': '⋮',
  r'\ddots': '⋱',
  r'\quad': '  ',
  r'\qquad': '   ',
  r'\,': ' ',
  r'\;': ' ',
  r'\!': '',
  r'\left': '',
  r'\right': '',
};

const Map<String, String> _latexCalMap = <String, String>{
  'A': '𝒜',
  'B': 'ℬ',
  'C': '𝒞',
  'D': '𝒟',
  'E': 'ℰ',
  'F': 'ℱ',
  'G': '𝒢',
  'H': 'ℋ',
  'I': 'ℐ',
  'J': '𝒥',
  'K': '𝒦',
  'L': 'ℒ',
  'M': 'ℳ',
  'N': '𝒩',
  'O': '𝒪',
  'P': '𝒫',
  'Q': '𝒬',
  'R': 'ℛ',
  'S': '𝒮',
  'T': '𝒯',
  'U': '𝒰',
  'V': '𝒱',
  'W': '𝒲',
  'X': '𝒳',
  'Y': '𝒴',
  'Z': '𝒵',
};

const Map<String, String> _latexSupMap = <String, String>{
  '0': '⁰',
  '1': '¹',
  '2': '²',
  '3': '³',
  '4': '⁴',
  '5': '⁵',
  '6': '⁶',
  '7': '⁷',
  '8': '⁸',
  '9': '⁹',
  '+': '⁺',
  '-': '⁻',
  '=': '⁼',
  '(': '⁽',
  ')': '⁾',
  'n': 'ⁿ',
  'i': 'ⁱ',
};

const Map<String, String> _latexSubMap = <String, String>{
  '0': '₀',
  '1': '₁',
  '2': '₂',
  '3': '₃',
  '4': '₄',
  '5': '₅',
  '6': '₆',
  '7': '₇',
  '8': '₈',
  '9': '₉',
  '+': '₊',
  '-': '₋',
  '=': '₌',
  '(': '₍',
  ')': '₎',
  'i': 'ᵢ',
  'j': 'ⱼ',
  'k': 'ₖ',
  'n': 'ₙ',
  'x': 'ₓ',
};

String _mapScriptChars(String raw, Map<String, String> table) {
  final sb = StringBuffer();
  for (var i = 0; i < raw.length; i++) {
    final ch = raw[i];
    sb.write(table[ch] ?? ch);
  }
  return sb.toString();
}

/// Lightweight, balanced-brace LaTeX -> Unicode math pretty-formatter for inline & display math.
/// Preserves readability without external font bundles while display cards keep exact raw LaTeX on copy.
@visibleForTesting
String formatReadableLatexForTest(String tex) => _formatReadableLatex(tex);

@visibleForTesting
String stabilizeStreamingMarkdownForTest(String raw) =>
    _AssistantBodyState._stabilizeStreamingText(raw);

@visibleForTesting
List<String> splitMarkdownBlocksSummaryForTest(String raw) =>
    _AssistantBodyState._splitMarkdownBlocks(raw)
        .map((b) => '${b.kind.name}:${b.body}')
        .toList(growable: false);

int _findMatchingLatexBrace(String s, int openIdx) {
  if (openIdx < 0 || openIdx >= s.length || s.codeUnitAt(openIdx) != 0x7B /* '{' */) return -1;
  var depth = 0;
  for (var i = openIdx; i < s.length; i++) {
    final cu = s.codeUnitAt(i);
    if (cu == 0x5C /* '\' */ && i + 1 < s.length) {
      i++;
      continue;
    }
    if (cu == 0x7B) {
      depth++;
    } else if (cu == 0x7D) {
      depth--;
      if (depth == 0) return i;
    }
  }
  return -1;
}

bool _isAsciiLetter(int cu) =>
    (cu >= 0x41 && cu <= 0x5A) || (cu >= 0x61 && cu <= 0x7A);

String _replaceLatexCmd1(
  String s,
  List<String> cmds,
  String Function(String arg) fmt,
) {
  final sb = StringBuffer();
  var i = 0;
  final len = s.length;
  while (i < len) {
    if (s.codeUnitAt(i) == 0x5C /* '\' */) {
      String? matched;
      for (final cmd in cmds) {
        if (s.startsWith(cmd, i)) {
          final afterCmd = i + cmd.length;
          if (afterCmd < len && _isAsciiLetter(s.codeUnitAt(afterCmd))) continue;
          matched = cmd;
          break;
        }
      }
      if (matched != null) {
        var j = i + matched.length;
        while (j < len && (s.codeUnitAt(j) == 0x20 || s.codeUnitAt(j) == 0x09)) {
          j++;
        }
        final close = _findMatchingLatexBrace(s, j);
        if (close > j) {
          sb.write(fmt(s.substring(j + 1, close)));
          i = close + 1;
          continue;
        }
      }
    }
    sb.writeCharCode(s.codeUnitAt(i));
    i++;
  }
  return sb.toString();
}

String _replaceLatexCmd2(
  String s,
  List<String> cmds,
  String Function(String a, String b) fmt,
) {
  final sb = StringBuffer();
  var i = 0;
  final len = s.length;
  while (i < len) {
    if (s.codeUnitAt(i) == 0x5C /* '\' */) {
      String? matched;
      for (final cmd in cmds) {
        if (s.startsWith(cmd, i)) {
          final afterCmd = i + cmd.length;
          if (afterCmd < len && _isAsciiLetter(s.codeUnitAt(afterCmd))) continue;
          matched = cmd;
          break;
        }
      }
      if (matched != null) {
        var j = i + matched.length;
        while (j < len && (s.codeUnitAt(j) == 0x20 || s.codeUnitAt(j) == 0x09)) {
          j++;
        }
        final close1 = _findMatchingLatexBrace(s, j);
        if (close1 > j) {
          var k = close1 + 1;
          while (k < len && (s.codeUnitAt(k) == 0x20 || s.codeUnitAt(k) == 0x09)) {
            k++;
          }
          final close2 = _findMatchingLatexBrace(s, k);
          if (close2 > k) {
            sb.write(fmt(s.substring(j + 1, close1), s.substring(k + 1, close2)));
            i = close2 + 1;
            continue;
          }
        }
      }
    }
    sb.writeCharCode(s.codeUnitAt(i));
    i++;
  }
  return sb.toString();
}

final RegExp _latexRawSupBraceRe = RegExp(r'\^\{([^{}]+)\}');
final RegExp _latexRawSubBraceRe = RegExp(r'_\{([^{}]+)\}');

String _formatReadableLatex(String tex) {
  var s = tex.trim();
  if (s.isEmpty) return s;
  final cached = _lruGet(_latexReadableLru, s);
  if (cached != null) return cached;
  final cacheKey = s;
  // Unwrap aligned/equation environments & line-break markers cleanly
  s = s.replaceAll(_latexEnvRe, '').trim();
  s = s.replaceAll(_latexLineBreakRe, '\n').replaceAll('&', ' ');
  // Expand `\mathbb{R}` and balanced-brace `\text`/`\mathrm`/`\sqrt`/`\frac` commands
  // so nested expressions like `\frac{x^{2}+1}{y_{i}-1}` and `\sqrt{a^{2}+b^{2}}` format cleanly!
  s = s.replaceAllMapped(_latexBbRe, (m) => _latexBbMap[m.group(1)!] ?? m.group(0)!);
  const textCmds = <String>[
    r'\operatorname',
    r'\boldsymbol',
    r'\mathrm',
    r'\mathbf',
    r'\mathit',
    r'\mathsf',
    r'\mathtt',
    r'\text',
  ];
  const sqrtCmds = <String>[r'\sqrt'];
  const calCmds = <String>[r'\mathcal', r'\mathscr'];
  const fracCmds = <String>[r'\dfrac', r'\tfrac', r'\frac'];
  const binomCmds = <String>[r'\binom', r'\dbinom', r'\tbinom'];
  for (var pass = 0; pass < 4; pass++) {
    final prev = s;
    s = _replaceLatexCmd1(s, textCmds, (arg) => arg);
    s = _replaceLatexCmd1(
      s,
      calCmds,
      (arg) => arg.split('').map((c) => _latexCalMap[c] ?? c).join(),
    );
    s = _replaceLatexCmd1(s, sqrtCmds, (arg) => '√(${arg.trim()})');
    s = _replaceLatexCmd2(s, fracCmds, (a, b) => '(${a.trim()}) / (${b.trim()})');
    s = _replaceLatexCmd2(s, binomCmds, (a, b) => 'C(${a.trim()}, ${b.trim()})');
    if (s == prev) break;
  }
  s = s.replaceAllMapped(_latexSymbolRe, (m) {
    final tok = m.group(0)!;
    return _latexSymbolMap[tok] ?? tok;
  });
  s = s.replaceAllMapped(_latexSupBracedRe, (m) => _mapScriptChars(m.group(1)!, _latexSupMap));
  s = s.replaceAllMapped(_latexSubBracedRe, (m) => _mapScriptChars(m.group(1)!, _latexSubMap));
  s = s.replaceAllMapped(_latexSupSingleRe, (m) => _latexSupMap[m.group(1)!] ?? m.group(0)!);
  s = s.replaceAllMapped(_latexSubSingleRe, (m) => _latexSubMap[m.group(1)!] ?? m.group(0)!);
  // Strip raw braces on non-Unicode superscripts/subscripts like `e^{x}`, `x_{max}`, `A^{T}`
  s = s.replaceAllMapped(_latexRawSupBraceRe, (m) => '^${m.group(1)!}');
  s = s.replaceAllMapped(_latexRawSubBraceRe, (m) => '_${m.group(1)!}');
  final res = s.trim();
  if (cacheKey.length <= 2048) {
    _lruPut(_latexReadableLru, cacheKey, res, _kMaxLatexReadableLru);
  }
  return res;
}

class _DisplayMathCard extends StatefulWidget {
  const _DisplayMathCard({
    super.key,
    required this.rawLatex,
    this.isStreaming = false,
  });

  final String rawLatex;
  final bool isStreaming;

  @override
  State<_DisplayMathCard> createState() => _DisplayMathCardState();
}

class _DisplayMathCardState extends State<_DisplayMathCard> {
  bool _copied = false;

  void _copyLatex() {
    Clipboard.setData(ClipboardData(text: widget.rawLatex));
    if (!_copied) {
      setState(() => _copied = true);
      Future<void>.delayed(const Duration(milliseconds: 1400), () {
        if (mounted) setState(() => _copied = false);
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final searchScope = GrassBagChatSearchScope.maybeOf(context);
    final searchQ = searchScope?.query.trim() ?? '';
    final matchedSearch = searchQ.isNotEmpty &&
        widget.rawLatex.toLowerCase().contains(searchQ.toLowerCase());
    return Padding(
      padding: const EdgeInsets.only(top: 4, bottom: 10),
      child: GrassBagFresnelGlassSurface(
        borderRadius: 15,
        innerWell: true,
        width: double.infinity,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            SelectionContainer.disabled(
              child: Padding(
                padding: const EdgeInsets.fromLTRB(12, 6, 8, 2),
                child: Row(
                  children: [
                    if (widget.isStreaming) ...[
                      SizedBox(
                        width: 14,
                        height: 14,
                        child: _BreathingStatusDot(color: t.primary),
                      ),
                      const SizedBox(width: 5),
                    ],
                    Text(
                      '公式',
                      style: TextStyle(
                        fontSize: 10.5,
                        fontWeight: FontWeight.w600,
                        color: t.text3,
                      ),
                    ),
                    const Spacer(),
                    Tooltip(
                      message: _copied ? '已复制 LaTeX' : '复制 LaTeX 源码',
                      excludeFromSemantics: true,
                      child: Semantics(
                        button: true,
                        label: _copied ? '已复制 LaTeX' : '复制 LaTeX 源码',
                        child: GrassBagSpringTap(
                          onTap: _copyLatex,
                          pressedScale: 0.94,
                          haptic: true,
                          child: Padding(
                            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Icon(
                                  _copied ? CupertinoIcons.checkmark : CupertinoIcons.doc_on_doc,
                                  size: 11.5,
                                  color: _copied ? t.ok : t.text3,
                                ),
                                const SizedBox(width: 4),
                                Text(
                                  _copied ? '已复制 LaTeX' : '复制 LaTeX',
                                  style: TextStyle(
                                    fontSize: 10.5,
                                    fontWeight: FontWeight.w600,
                                    color: _copied ? t.ok : t.text3,
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
            SelectionContainer.disabled(
              child: LayoutBuilder(
                builder: (_, box) => ConstrainedBox(
                  constraints: BoxConstraints(
                    minWidth: box.maxWidth.isFinite ? math.max(0.0, box.maxWidth) : 0.0,
                  ),
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(16, 4, 16, 12),
                    child: Center(
                      child: GrassBagLatexMath(
                        latex: widget.rawLatex,
                        isDisplay: true,
                        fontSize: 16.5,
                        color: t.text,
                        highlightBackground: matchedSearch
                            ? _searchMatchHighlightStyle(t, active: true).backgroundColor
                            : null,
                        onCopied: _copyLatex,
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

final RegExp _ansiEscapeRe = RegExp(r'\x1B\[[0-?]*[ -/]*[@-~]');

String _stripAnsiEscapes(String raw) {
  if (!raw.contains('\x1B')) return raw;
  return raw.replaceAll(_ansiEscapeRe, '');
}

/// Synthesizes a clean unified diff preview from tool call args (`old_string`/`new_string`,
/// `oldText`/`newText`, or `patch`/`diff`) for inline display inside expanded edit tool rows.
({String unified, int added, int removed})? _synthesizeInlineDiffFromArgs(Map argsMap) {
  if (argsMap.isEmpty) return null;
  final rawPatch = (argsMap['patch'] ?? argsMap['diff'] ?? argsMap['unifiedDiff'])?.toString().trim();
  if (rawPatch != null && rawPatch.isNotEmpty) {
    var added = 0;
    var removed = 0;
    for (final line in rawPatch.split('\n')) {
      if (line.startsWith('+') && !line.startsWith('+++')) added++;
      if (line.startsWith('-') && !line.startsWith('---')) removed++;
    }
    return (unified: rawPatch, added: added, removed: removed);
  }
  final oldStr = (argsMap['old_string'] ?? argsMap['oldString'] ?? argsMap['oldText'] ?? argsMap['target'])
      ?.toString();
  final newStr = (argsMap['new_string'] ?? argsMap['newString'] ?? argsMap['newText'] ?? argsMap['replacement'])
      ?.toString();
  if (oldStr == null && newStr == null) {
    final content = (argsMap['content'] ?? argsMap['text'] ?? argsMap['body'])?.toString();
    if (content == null || content.isEmpty) return null;
    final allLines = content.split('\n');
    const previewCap = 160;
    final shown = allLines.length > previewCap ? allLines.sublist(0, previewCap) : allLines;
    final buf = StringBuffer('@@ -0,0 +1,${allLines.length} @@\n');
    for (final l in shown) {
      buf.writeln('+$l');
    }
    if (allLines.length > previewCap) {
      buf.writeln('... (+${allLines.length - previewCap} more lines)');
    }
    return (
      unified: buf.toString().trimRight(),
      added: allLines.length,
      removed: 0,
    );
  }
  final oldLines = (oldStr != null && oldStr.isNotEmpty) ? oldStr.split('\n') : const <String>[];
  final newLines = (newStr != null && newStr.isNotEmpty) ? newStr.split('\n') : const <String>[];
  if (oldLines.isEmpty && newLines.isEmpty) return null;
  // Trim shared unchanged prefix & suffix lines (keeping up to 2 context lines around the edit)
  // so 1-line fixes inside 30-line context snippets remain crisp and readable!
  var prefix = 0;
  final minLen = math.min(oldLines.length, newLines.length);
  while (prefix < minLen && oldLines[prefix] == newLines[prefix]) {
    prefix++;
  }
  var suffix = 0;
  while (suffix < (minLen - prefix) &&
      oldLines[oldLines.length - 1 - suffix] == newLines[newLines.length - 1 - suffix]) {
    suffix++;
  }
  final ctxBeforeStart = math.max(0, prefix - 2);
  final oldDiffEnd = oldLines.length - suffix;
  final newDiffEnd = newLines.length - suffix;
  final ctxAfterEndOld = math.min(oldLines.length, oldDiffEnd + 2);
  final removedCount = oldDiffEnd - prefix;
  final addedCount = newDiffEnd - prefix;
  final buf = StringBuffer(
    '@@ -${ctxBeforeStart + 1},${ctxAfterEndOld - ctxBeforeStart} +${ctxBeforeStart + 1},${(newDiffEnd - ctxBeforeStart) + (ctxAfterEndOld - oldDiffEnd)} @@\n',
  );
  for (var i = ctxBeforeStart; i < prefix; i++) {
    buf.writeln(' ${oldLines[i]}');
  }
  for (var i = prefix; i < oldDiffEnd; i++) {
    buf.writeln('-${oldLines[i]}');
  }
  for (var i = prefix; i < newDiffEnd; i++) {
    buf.writeln('+${newLines[i]}');
  }
  for (var i = oldDiffEnd; i < ctxAfterEndOld; i++) {
    buf.writeln(' ${oldLines[i]}');
  }
  return (
    unified: buf.toString().trimRight(),
    added: addedCount,
    removed: removedCount,
  );
}

/// Syntax-colored unified diff span (distinguishes `+++`/`---` headers, `@@` hunks, `+` adds, `-` removes).
/// Adapts between crisp Xcode Light ink (on luminous pearl `codeBg`) and Obsidian Dark ink.
TextSpan _highlightDiffSpan(String displayText, {bool isDark = true}) {
  final displayLines = displayText.split('\n');
  final baseColor = isDark ? const Color(0xFFE2E8F0) : const Color(0xFF142436);
  final hdrStyle = TextStyle(
    color: isDark ? const Color(0xFF94A3B8) : const Color(0xFF5D728A),
    fontWeight: FontWeight.w600,
  );
  final hunkStyle = TextStyle(
    color: isDark ? const Color(0xFFC4B5FD) : const Color(0xFF6D35C7),
    backgroundColor: isDark ? const Color(0x1F8B5CF6) : const Color(0x168B5CF6),
    fontWeight: FontWeight.w600,
  );
  final addStyle = TextStyle(
    color: isDark ? const Color(0xFF6EE7B7) : const Color(0xFF0D7A4F),
    backgroundColor: isDark ? const Color(0x1F10B981) : const Color(0x1C10B981),
  );
  final delStyle = TextStyle(
    color: isDark ? const Color(0xFFFCA5A5) : const Color(0xFFC42B2B),
    backgroundColor: isDark ? const Color(0x1FEF4444) : const Color(0x1AEF4444),
  );
  return TextSpan(
    style: TextStyle(
      fontFamily: 'monospace',
      fontSize: 12,
      height: 1.52,
      color: baseColor,
    ),
    children: [
      for (int li = 0; li < displayLines.length; li++)
        () {
          final line = displayLines[li];
          final text = li == displayLines.length - 1 ? line : '$line\n';
          if (line.startsWith('+++') || line.startsWith('---') || line.startsWith('diff ')) {
            return TextSpan(text: text, style: hdrStyle);
          }
          if (line.startsWith('@@')) {
            return TextSpan(text: text, style: hunkStyle);
          }
          if (line.startsWith('+')) {
            return TextSpan(text: text, style: addStyle);
          }
          if (line.startsWith('-')) {
            return TextSpan(text: text, style: delStyle);
          }
          return TextSpan(text: text);
        }(),
    ],
  );
}

/// Zero-dependency, single-pass O(N) syntax highlighter for dark code cards.
/// Cached by `_FencedCodeBlockState` so scrolling and sibling rebuilds cost 0ms.
const String _kCodeTokenTailPattern =
    r'|"(?:\\.|[^"\\\n])*"' // double-quoted strings
    r"|'(?:\\.|[^'\\\n])*'" // single-quoted strings
    r'|`(?:\\.|[^`\\])*`' // backtick strings
    r'|@[A-Za-z_][A-Za-z0-9_]*' // annotations
    r'|\b0[xX][0-9a-fA-F_]+\b|\b\d+(?:\.\d+)?\b' // numbers
    r'|\b[A-Z][A-Za-z0-9_]*\b' // PascalCase types
    r'|\b[a-z_][A-Za-z0-9_]*\b'; // identifiers & keywords

final RegExp _codeTokenReGeneric = RegExp(
  r'(?://[^\n]*|/\*[\s\S]*?\*/|#[^\n]*)' + _kCodeTokenTailPattern,
);
final RegExp _codeTokenReCStyle = RegExp(
  r'(?://[^\n]*|/\*[\s\S]*?\*/)' + _kCodeTokenTailPattern,
);
final RegExp _codeTokenReHashOnly = RegExp(
  r'(?:#[^\n]*)' + _kCodeTokenTailPattern,
);

const Set<String> _codeKeywords = <String>{
  'abstract', 'as', 'async', 'await', 'bool', 'break', 'case', 'catch', 'class',
  'const', 'continue', 'covariant', 'def', 'default', 'defer', 'del', 'do', 'double',
  'dynamic', 'elif', 'else', 'enum', 'except', 'export', 'extends', 'extension',
  'external', 'factory', 'false', 'final', 'finally', 'float', 'fn', 'for', 'from',
  'func', 'function', 'get', 'go', 'if', 'impl', 'implements', 'import', 'in', 'int',
  'interface', 'is', 'lambda', 'late', 'let', 'match', 'mixin', 'mut', 'new', 'nil',
  'none', 'null', 'object', 'on', 'override', 'package', 'part', 'pass', 'private',
  'protected', 'pub', 'public', 'raise', 'required', 'return', 'sealed', 'select',
  'self', 'set', 'static', 'str', 'string', 'struct', 'super', 'switch', 'sync',
  'this', 'throw', 'trait', 'true', 'try', 'type', 'typedef', 'typeof', 'use', 'val',
  'var', 'void', 'where', 'while', 'with', 'yield',
  'SELECT', 'FROM', 'WHERE', 'INSERT', 'INTO', 'UPDATE', 'DELETE', 'JOIN', 'LEFT',
  'RIGHT', 'INNER', 'GROUP', 'ORDER', 'BY', 'LIMIT', 'CREATE', 'TABLE', 'ALTER',
};

const Set<String> _hashCommentLangs = <String>{
  'py', 'python', 'sh', 'bash', 'zsh', 'shell', 'yaml', 'yml', 'toml', 'rb', 'ruby', 'r', 'perl',
};

const Set<String> _noBlockCommentLangs = <String>{
  'py', 'python', 'sh', 'bash', 'zsh', 'shell', 'yaml', 'yml', 'toml', 'rb', 'ruby', 'r', 'perl',
  'ini', 'conf', 'cfg', 'env', 'dockerfile', 'makefile', 'json', 'md', 'markdown', 'txt', 'text',
  'plaintext', 'csv', 'tsv', 'html', 'xml', 'svg',
};

const TextStyle _kCodeCommentStyleDark = TextStyle(
  color: Color(0xFF8B9EB5),
  fontStyle: FontStyle.italic,
);
const TextStyle _kCodeCommentStyleLight = TextStyle(
  color: Color(0xFF6B7C93),
  fontStyle: FontStyle.italic,
);

TextSpan _highlightCodeSpan(String code, String rawLang, {bool isDark = true}) {
  final lang = rawLang.trim().toLowerCase();
  if (lang == 'diff' || lang == 'patch') {
    return _highlightDiffSpan(code, isDark: isDark);
  }
  final baseStyle = TextStyle(
    fontFamily: 'monospace',
    fontSize: 12,
    height: 1.52,
    color: isDark ? const Color(0xFFE2E8F0) : const Color(0xFF142436),
  );
  // Skip tokenization on giant blobs (> 24k chars) to guarantee zero frame hitch.
  if (code.length > 24000) {
    return TextSpan(text: code, style: baseStyle);
  }
  final commentStyle = isDark ? _kCodeCommentStyleDark : _kCodeCommentStyleLight;
  final strStyle = TextStyle(
    color: isDark ? const Color(0xFF86EFAC) : const Color(0xFF0F7A52),
  );
  final keyOrFnStyle = TextStyle(
    color: isDark ? const Color(0xFF7DD3FC) : const Color(0xFF0E689D),
  );
  final annoStyle = TextStyle(
    color: isDark ? const Color(0xFFFDE68A) : const Color(0xFF9E5A00),
  );
  final numStyle = TextStyle(
    color: isDark ? const Color(0xFFFDBA74) : const Color(0xFFB84A0A),
  );
  final kwStyle = TextStyle(
    color: isDark ? const Color(0xFFC084FC) : const Color(0xFF8B2FC9),
    fontWeight: FontWeight.w600,
  );
  final typeStyle = TextStyle(
    color: isDark ? const Color(0xFF93C5FD) : const Color(0xFF1B56B5),
  );

  // Bypass code tokenization for plain prose/text/markdown/tabular languages so normal English
  // words (`if`, `in`, `from`) and `https://` URLs are never mangled as code keywords/comments!
  const plainTextLangs = {'txt', 'text', 'plaintext', 'plain', 'markdown', 'md', 'csv', 'tsv', 'log'};
  if (plainTextLangs.contains(lang)) {
    return TextSpan(text: code, style: baseStyle);
  }

  final isHashOnly = _hashCommentLangs.contains(lang);
  final allowHashComment = lang.isEmpty || isHashOnly;
  final tokenRe = isHashOnly
      ? _codeTokenReHashOnly
      : (lang.isEmpty ? _codeTokenReGeneric : _codeTokenReCStyle);
  final isJson = lang == 'json' || lang == 'jsonc';
  final spans = <TextSpan>[];
  var cursor = 0;

  for (final m in tokenRe.allMatches(code)) {
    if (m.start > cursor) {
      spans.add(TextSpan(text: code.substring(cursor, m.start)));
    }
    final tok = m.group(0)!;
    final first = tok.codeUnitAt(0);
    TextStyle? style;
    if (!isHashOnly && (tok.startsWith('//') || tok.startsWith('/*'))) {
      style = commentStyle;
    } else if (first == 0x23 /* '#' */) {
      if (allowHashComment) {
        style = commentStyle;
      }
    } else if (first == 0x22 /* '"' */ || first == 0x27 /* "'" */ || first == 0x60 /* '`' */) {
      if (isJson && first == 0x22) {
        // Check if followed by `:` (JSON key vs string value)
        var look = m.end;
        while (look < code.length && (code.codeUnitAt(look) == 0x20 || code.codeUnitAt(look) == 0x09)) {
          look++;
        }
        style = (look < code.length && code.codeUnitAt(look) == 0x3A /* ':' */)
            ? keyOrFnStyle
            : strStyle;
      } else {
        style = strStyle;
      }
    } else if (first == 0x40 /* '@' */) {
      style = annoStyle;
    } else if (first >= 0x30 && first <= 0x39) {
      style = numStyle;
    } else if (first >= 0x41 && first <= 0x5A) {
      style = _codeKeywords.contains(tok) ? kwStyle : typeStyle;
    } else {
      if (_codeKeywords.contains(tok)) {
        style = kwStyle;
      } else if (m.end < code.length && code.codeUnitAt(m.end) == 0x28 /* '(' */) {
        style = keyOrFnStyle;
      }
    }
    spans.add(TextSpan(text: tok, style: style));
    cursor = m.end;
  }
  if (cursor < code.length) {
    spans.add(TextSpan(text: code.substring(cursor)));
  }
  return TextSpan(style: baseStyle, children: spans);
}

/// Scans `line` starting at `from` for an unquoted C-style `/*` block-comment opener,
/// skipping `'...'`, `"..."`, and `` `...` `` string literals (with `\` escapes) and
/// stopping cleanly at unquoted `//` (or `#` when `allowHashComment` is true).
int _findUnquotedBlockCommentOpen(
  String line,
  int from, {
  required bool allowHashComment,
}) {
  final len = line.length;
  var i = from;
  while (i < len) {
    final cu = line.codeUnitAt(i);
    if (cu == 0x22 /* '"' */ || cu == 0x27 /* "'" */ || cu == 0x60 /* '`' */) {
      final quote = cu;
      i++;
      while (i < len) {
        final c = line.codeUnitAt(i);
        if (c == 0x5C /* '\' */ && i + 1 < len) {
          i += 2;
          continue;
        }
        if (c == quote) {
          i++;
          break;
        }
        i++;
      }
      continue;
    }
    if (allowHashComment && cu == 0x23 /* '#' */) {
      return -1;
    }
    if (cu == 0x2F && i + 1 < len) {
      final next = line.codeUnitAt(i + 1);
      if (next == 0x2F) return -1;
      if (next == 0x2A) return i;
    }
    i++;
  }
  return -1;
}

@visibleForTesting
({InlineSpan span, bool endInBlockComment}) highlightCodeLineForTest(
  String lineWithNl,
  String rawLang, {
  bool startInBlockComment = false,
}) =>
    _highlightLineIncremental(lineWithNl, rawLang, startInBlockComment);

/// Highlights a single line while propagating multi-line `/* ... */` block-comment state
/// ONLY for C-style-comment languages and strictly outside string literals!
({InlineSpan span, bool endInBlockComment}) _highlightLineIncremental(
  String lineWithNl,
  String rawLang,
  bool startInBlockComment, {
  bool isDark = true,
}) {
  final lang = rawLang.trim().toLowerCase();
  final commentStyle = isDark ? _kCodeCommentStyleDark : _kCodeCommentStyleLight;
  final supportsBlockComments = !_noBlockCommentLangs.contains(lang);
  if (!supportsBlockComments || (!startInBlockComment && !lineWithNl.contains('/*'))) {
    return (span: _highlightCodeSpan(lineWithNl, rawLang, isDark: isDark), endInBlockComment: false);
  }
  final allowHashComment = lang.isEmpty || _hashCommentLangs.contains(lang);
  final spans = <InlineSpan>[];
  var cursor = 0;
  var inComment = startInBlockComment;
  final len = lineWithNl.length;
  while (cursor < len) {
    if (inComment) {
      final closeIdx = lineWithNl.indexOf('*/', cursor);
      if (closeIdx < 0) {
        spans.add(TextSpan(text: lineWithNl.substring(cursor), style: commentStyle));
        return (span: TextSpan(children: spans), endInBlockComment: true);
      }
      spans.add(TextSpan(text: lineWithNl.substring(cursor, closeIdx + 2), style: commentStyle));
      cursor = closeIdx + 2;
      inComment = false;
    } else {
      final openIdx = _findUnquotedBlockCommentOpen(
        lineWithNl,
        cursor,
        allowHashComment: allowHashComment,
      );
      if (openIdx < 0) {
        spans.add(_highlightCodeSpan(lineWithNl.substring(cursor), rawLang, isDark: isDark));
        return (span: TextSpan(children: spans), endInBlockComment: false);
      }
      if (openIdx > cursor) {
        spans.add(_highlightCodeSpan(lineWithNl.substring(cursor, openIdx), rawLang, isDark: isDark));
      }
      final closeIdx = lineWithNl.indexOf('*/', openIdx + 2);
      if (closeIdx < 0) {
        spans.add(TextSpan(text: lineWithNl.substring(openIdx), style: commentStyle));
        return (span: TextSpan(children: spans), endInBlockComment: true);
      }
      spans.add(TextSpan(text: lineWithNl.substring(openIdx, closeIdx + 2), style: commentStyle));
      cursor = closeIdx + 2;
    }
  }
  return (span: TextSpan(children: spans), endInBlockComment: inComment);
}

class _FencedCodeBlock extends StatefulWidget {
  const _FencedCodeBlock({
    super.key,
    required this.lang,
    required this.code,
    this.turnId,
    this.isStreaming = false,
    this.isTurnStreaming = false,
    this.initiallyExpanded = false,
  });
  final String lang;
  final String code;
  final String? turnId;
  final bool isStreaming;
  final bool isTurnStreaming;
  final bool initiallyExpanded;

  @override
  State<_FencedCodeBlock> createState() => _FencedCodeBlockState();
}

class _FencedCodeBlockState extends State<_FencedCodeBlock> {
  static const int _collapseThreshold = 40;
  static const int _collapsedPreviewLines = 24;

  final GlobalKey _headerKey = GlobalKey();
  final ScrollController _hCtrl = ScrollController();
  bool _copied = false;
  bool _softWrap = false;
  bool _showLineNumbers = false;
  bool _userToggledWrap = false;
  bool _userToggled = false;
  bool? _previewOverride;
  ProviderSubscription<bool>? _wrapPrefSub;

  ({String lang, String? filePath}) get _parsedFenceMeta =>
      splitFenceInfoAndFilePath(widget.lang, widget.code);

  static String? _previewKindForLang(String rawLang, String code) {
    final l = splitFenceInfoAndFilePath(rawLang, code).lang.trim().toLowerCase();
    if (l == 'mermaid' || l == 'mmd') return 'mermaid';
    if (l == 'svg' || (l == 'xml' && code.trimLeft().startsWith('<svg'))) return 'svg';
    if (l == 'html' || l == 'htm') return 'html';
    return null;
  }
  static final Map<String, bool> _persistedCodeExpandedState = <String, bool>{};

  String get _persistenceKey =>
      '${widget.lang}|${widget.code.length}|${widget.code.hashCode}';

  void _recordUserExpanded(bool next) {
    if (_persistedCodeExpandedState.length >= 256) {
      _persistedCodeExpandedState.remove(_persistedCodeExpandedState.keys.first);
    }
    _persistedCodeExpandedState[_persistenceKey] = next;
  }

  late bool _expanded;
  String? _cachedHighlightLang;
  bool? _cachedHighlightStreaming;
  bool? _cachedHighlightIsDark;
  String? _cachedHighlightText;
  TextSpan? _cachedBaseSpan;
  TextSpan? _cachedHighlightSpan;
  String? _cachedLineCountCode;
  int _cachedLineCount = 1;
  // Line-level incremental highlight cache with block-comment state propagation so streaming
  // even a 300-line block with `/* ... */` tokenizes ONLY the active tail line in O(line)!
  String _cachedLineLang = '';
  bool? _cachedLineIsDark;
  String _cachedLineSource = '';
  int _cachedLastLineOffset = 0;
  final List<String> _cachedLines = [];
  final List<bool> _cachedLineEndInComment = [];
  final List<InlineSpan> _cachedLineSpans = [];

  @override
  void initState() {
    super.initState();
    final saved = !widget.isStreaming ? _persistedCodeExpandedState[_persistenceKey] : null;
    if (saved != null) {
      _userToggled = true;
      _expanded = saved;
    } else {
      _expanded = widget.isStreaming || widget.initiallyExpanded;
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_wrapPrefSub == null) {
      try {
        final container = ProviderScope.containerOf(context, listen: false);
        final pref = container.read(appProvider).codeBlockWrap;
        if (!_userToggledWrap && _softWrap != pref) {
          _softWrap = pref;
        }
        _wrapPrefSub = container.listen<bool>(
          appProvider.select((s) => s.codeBlockWrap),
          (prev, next) {
            if (!_userToggledWrap && mounted && _softWrap != next) {
              setState(() => _softWrap = next);
            }
          },
        );
      } catch (_) {
        // Standalone markdown widget test without ProviderScope: keep local default safely.
      }
    }
  }

  @override
  void didUpdateWidget(covariant _FencedCodeBlock oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!_userToggled) {
      if (widget.isStreaming && !_expanded) {
        _expanded = true;
      }
      // Note: when `oldWidget.isStreaming && !widget.isStreaming`, we intentionally leave
      // `_expanded = true` on this live instance (zero collapse jump!), WITHOUT writing into
      // `_persistedCodeExpandedState`, so a separate historical turn with identical code still
      // defaults to `widget.initiallyExpanded` unless manually toggled by the user.
    }
  }

  @override
  void dispose() {
    _wrapPrefSub?.close();
    _wrapPrefSub = null;
    _hCtrl.dispose();
    super.dispose();
  }

  int _lineCountFor(String s) {
    if (identical(_cachedLineCountCode, s) || _cachedLineCountCode == s) {
      return _cachedLineCount;
    }
    var count = 1;
    final len = s.length;
    for (var i = 0; i < len; i++) {
      if (s.codeUnitAt(i) == 0x0A /* '\n' */) count++;
    }
    _cachedLineCountCode = s;
    _cachedLineCount = count;
    return count;
  }

  static String _takeFirstLines(String s, int maxLines) {
    var seen = 0;
    var pos = 0;
    while (seen < maxLines) {
      final nl = s.indexOf('\n', pos);
      if (nl < 0) return s;
      seen++;
      if (seen == maxLines) return s.substring(0, nl);
      pos = nl + 1;
    }
    return s;
  }

  TextSpan _ensureBaseSpan(String displayText, bool isDark) {
    final effectiveLang = _parsedFenceMeta.lang;
    if (_cachedBaseSpan != null &&
        _cachedHighlightLang == effectiveLang &&
        _cachedHighlightIsDark == isDark &&
        _cachedHighlightText == displayText) {
      return _cachedBaseSpan!;
    }
    final lang = effectiveLang.trim().toLowerCase();
    final String? lruKey = (!widget.isStreaming && displayText.length <= 24000)
        ? '$lang|${isDark ? 1 : 0}|$displayText'
        : null;
    if (lruKey != null) {
      final hit = _lruGet(_codeHighlightSpanLru, lruKey);
      if (hit != null) {
        _cachedBaseSpan = hit;
        return hit;
      }
    }
    final canIncremental = displayText.length <= 24000 && lang != 'diff' && lang != 'patch';
    TextSpan baseSpan;
    if (canIncremental) {
      if (_cachedLineLang != lang || _cachedLineIsDark != isDark) {
        _cachedLineLang = lang;
        _cachedLineIsDark = isDark;
        _cachedLineSource = '';
        _cachedLastLineOffset = 0;
        _cachedLines.clear();
        _cachedLineEndInComment.clear();
        _cachedLineSpans.clear();
      }
      // O(tail) monotonic-append fast path: avoids `displayText.split('\n')` allocating
      // hundreds of String objects on every streaming frame of a 200-500 line code block!
      final canAppendFastPath = _cachedLines.isNotEmpty &&
          _cachedLineSource.isNotEmpty &&
          _cachedLastLineOffset <= _cachedLineSource.length &&
          displayText.length >= _cachedLineSource.length &&
          displayText.startsWith(_cachedLineSource);
      if (canAppendFastPath) {
        final common = _cachedLines.length - 1;
        _cachedLines.removeLast();
        _cachedLineEndInComment.removeLast();
        _cachedLineSpans.removeLast();
        var inComment = common > 0 ? _cachedLineEndInComment[common - 1] : false;
        final tailLines = displayText.substring(_cachedLastLineOffset).split('\n');
        for (var i = 0; i < tailLines.length; i++) {
          final lineText = tailLines[i];
          final lineWithNl = i == tailLines.length - 1 ? lineText : '$lineText\n';
          final res =
              _highlightLineIncremental(lineWithNl, effectiveLang, inComment, isDark: isDark);
          inComment = res.endInBlockComment;
          _cachedLines.add(lineText);
          _cachedLineEndInComment.add(inComment);
          _cachedLineSpans.add(res.span);
        }
      } else {
        final lines = displayText.split('\n');
        var common = 0;
        final limit = math.min(_cachedLines.length, lines.length);
        // Completed lines before the final line hit O(1) string equality!
        while (common < limit - 1 && _cachedLines[common] == lines[common]) {
          common++;
        }
        if (common < _cachedLines.length) {
          _cachedLines.removeRange(common, _cachedLines.length);
          _cachedLineEndInComment.removeRange(common, _cachedLineEndInComment.length);
          _cachedLineSpans.removeRange(common, _cachedLineSpans.length);
        }
        var inComment = common > 0 ? _cachedLineEndInComment[common - 1] : false;
        for (var i = common; i < lines.length; i++) {
          final lineText = lines[i];
          final lineWithNl = i == lines.length - 1 ? lineText : '$lineText\n';
          final res =
              _highlightLineIncremental(lineWithNl, effectiveLang, inComment, isDark: isDark);
          inComment = res.endInBlockComment;
          _cachedLines.add(lineText);
          _cachedLineEndInComment.add(inComment);
          _cachedLineSpans.add(res.span);
        }
      }
      _cachedLineSource = displayText;
      final lastNl = displayText.lastIndexOf('\n');
      _cachedLastLineOffset = lastNl >= 0 ? lastNl + 1 : 0;
      baseSpan = TextSpan(
        style: TextStyle(
          fontFamily: 'monospace',
          fontSize: 12,
          height: 1.52,
          color: isDark ? const Color(0xFFE2E8F0) : const Color(0xFF142436),
        ),
        children: List<InlineSpan>.of(_cachedLineSpans, growable: false),
      );
    } else {
      baseSpan = _highlightCodeSpan(displayText, effectiveLang, isDark: isDark);
    }
    _cachedBaseSpan = baseSpan;
    if (lruKey != null) {
      _lruPut(_codeHighlightSpanLru, lruKey, baseSpan, _kMaxCodeHighlightSpanLru);
    }
    return baseSpan;
  }

  static Color _codeLangDotColor(String lang, GrassBagTokens t) =>
      _codeLangAccentColor(lang, t);

  Widget _buildCodeViewport(
    String displayText,
    GrassBagTokens t, {
    required bool collapsedOverlay,
  }) {
    final effectiveLang = _parsedFenceMeta.lang;
    if (_cachedHighlightSpan == null ||
        _cachedHighlightLang != effectiveLang ||
        _cachedHighlightIsDark != t.isDark ||
        _cachedHighlightStreaming != widget.isStreaming ||
        _cachedHighlightText != displayText) {
      final baseSpan = _ensureBaseSpan(displayText, t.isDark);
      _cachedHighlightLang = effectiveLang;
      _cachedHighlightIsDark = t.isDark;
      _cachedHighlightStreaming = widget.isStreaming;
      _cachedHighlightText = displayText;
      _cachedHighlightSpan = widget.isStreaming
          ? TextSpan(
              style: baseSpan.style,
              children: [
                if (baseSpan.children != null) ...baseSpan.children! else baseSpan,
                const TextSpan(text: '\u2060'),
                WidgetSpan(
                  alignment: PlaceholderAlignment.middle,
                  child: SelectionContainer.disabled(
                    child: _LiveStreamingCaret(
                      color: t.isDark ? t.primaryHi : t.primary,
                      height: 13.5,
                    ),
                  ),
                ),
              ],
            )
          : baseSpan;
    }
    final searchScope = GrassBagChatSearchScope.maybeOf(context);
    final searchQ = searchScope?.query.trim() ?? '';
    final isActiveTurn = searchScope?.activeTurnId != null &&
        widget.turnId != null &&
        searchScope!.activeTurnId == widget.turnId;
    final effectiveSpan = searchQ.isEmpty
        ? _cachedHighlightSpan!
        : _applySearchHighlightToTextSpan(
            _cachedHighlightSpan!,
            searchQ,
            t,
            isActiveTurn: isActiveTurn,
          );
    const codeFontSize = 12.0;
    const codeLineHeight = 1.52;
    const codeStrut = StrutStyle(
      fontFamily: 'monospace',
      fontSize: codeFontSize,
      height: codeLineHeight,
      forceStrutHeight: true,
    );
    final bottomPad = collapsedOverlay ? 44.0 : 16.0;
    return Consumer(
      builder: (ctx, ref, _) {
        final fontPrefs = ref.watch(
          appProvider.select(
            (s) => (code: s.codeFontSize, chat: s.chatFontSize),
          ),
        );
        final needsCustomCodeScale = fontPrefs.code != 12 || fontPrefs.chat != 14;
        final TextScaler? codeScaler = needsCustomCodeScale
            ? TextScaler.linear(
                MediaQuery.textScalerOf(ctx).scale(1.0) *
                    (fontPrefs.code / 12.0) *
                    (14.0 / fontPrefs.chat),
              )
            : null;
        final codeWidget = Text.rich(
          effectiveSpan,
          softWrap: _softWrap,
          textScaler: codeScaler,
          strutStyle: codeStrut,
        );
        if (_softWrap) {
          return Padding(
            padding: EdgeInsets.fromLTRB(12, 11, 12, bottomPad),
            child: codeWidget,
          );
        }
        if (!_showLineNumbers) {
          return _HorizontalCodeScroller(
            controller: _hCtrl,
            fadeColor: t.codeBg,
            padding: EdgeInsets.fromLTRB(12, 11, 12, bottomPad),
            child: codeWidget,
          );
        }
        final visibleLineCount = _lineCountFor(displayText);
        final digits = math.max(2, visibleLineCount.toString().length);
        final gutterText =
            List<String>.generate(visibleLineCount, (i) => '${i + 1}'.padLeft(digits)).join('\n');
        return Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            SelectionContainer.disabled(
              child: Container(
                padding: EdgeInsets.fromLTRB(10, 11, 10, bottomPad),
                decoration: BoxDecoration(
                  color: t.isDark
                      ? Colors.white.withValues(alpha: 0.028)
                      : t.primary.withValues(alpha: 0.032),
                  border: Border(
                    right: BorderSide(
                      color: t.isDark
                          ? Colors.white.withValues(alpha: 0.085)
                          : t.sep.withValues(alpha: t.sep.a * 0.90),
                      width: 0.5,
                    ),
                  ),
                ),
                child: Text(
                  gutterText,
                  key: const ValueKey('code-line-number-gutter'),
                  textAlign: TextAlign.right,
                  textScaler: codeScaler,
                  strutStyle: codeStrut,
                  style: TextStyle(
                    fontFamily: 'monospace',
                    fontSize: codeFontSize,
                    height: codeLineHeight,
                    fontFeatures: const [FontFeature.tabularFigures()],
                    color: t.text3.withValues(alpha: t.isDark ? 0.56 : 0.62),
                  ),
                ),
              ),
            ),
            Expanded(
              child: _HorizontalCodeScroller(
                controller: _hCtrl,
                fadeColor: t.codeBg,
                padding: EdgeInsets.fromLTRB(11, 11, 12, bottomPad),
                child: codeWidget,
              ),
            ),
          ],
        );
      },
    );
  }

  void _openFullscreenCode(BuildContext context, int lineCount) {
    if (!context.mounted) return;
    final container = ProviderScope.containerOf(context, listen: false);
    final ownerProvider = appProvider.select((state) => state.chatScope);
    final live = container.read(ownerProvider);
    final privateOwner =
        context.getInheritedWidgetOfExactType<_ModelTurnOrigin>()?.privateOwner ??
        (live.temporary ? live : null);
    if (privateOwner != null && privateOwner != live) return;

    // The originating temporary chat cannot reacquire this viewer after it
    // leaves, even if the same identity is restored before the next frame.
    var retired = false;
    final ownerSubscription = privateOwner == null
        ? null
        : container.listen(ownerProvider, (_, current) {
            if (current != privateOwner) retired = true;
          });
    final privateContent = privateOwner == null
        ? null
        : (code: widget.code, softWrap: _softWrap);
    final meta = _parsedFenceMeta;
    final cleanLang = meta.lang;
    final label = meta.filePath != null
        ? '${meta.filePath} · $lineCount 行'
        : (cleanLang.isEmpty ? '代码查看' : '$cleanLang · $lineCount 行');
    unawaited(showGrassBagSheet<void>(
      context,
      title: label,
      subtitle: '支持行号、搜索、字号缩放、自动换行与导出',
      icon: CupertinoIcons.chevron_left_slash_chevron_right,
      expandable: true,
      initialExpanded: true,
      wideLayout: true,
      scrollableBody: false,
      bodyBuilder: (_) => _FullscreenCodeViewer(
        code: privateContent?.code ?? widget.code,
        lang: cleanLang,
        initialSoftWrap: privateContent?.softWrap ?? _softWrap,
        privateExportAlive: privateOwner == null
            ? null
            : () => !retired && container.read(ownerProvider) == privateOwner,
      ),
    ).whenComplete(() {
      retired = true;
      ownerSubscription?.close();
    }));
  }

  void _openFullscreenPreview(BuildContext context, String previewKind) {
    final isDark = GrassBagTokens.of(context).isDark;
    final title = switch (previewKind) {
      'mermaid' => 'Mermaid 架构图预览',
      'svg' => 'SVG 矢量图预览',
      _ => 'HTML 页面预览',
    };
    showGrassBagSheet(
      context,
      title: title,
      subtitle: previewKind == 'mermaid' ? '支持双指缩放与拖拽浏览' : '交互式实时预览',
      icon: previewKind == 'mermaid' ? CupertinoIcons.flowchart : CupertinoIcons.eye,
      expandable: true,
      initialExpanded: true,
      wideLayout: true,
      scrollableBody: false,
      bodyBuilder: (_) => switch (previewKind) {
        'mermaid' => MermaidDiagramPreviewPane(source: widget.code),
        'svg' => SvgVectorPreviewPane(svgMarkup: widget.code, isDark: isDark),
        _ => HtmlWebPreviewPane(html: widget.code, isDark: isDark),
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final lineCount = _lineCountFor(widget.code);
    final meta = _parsedFenceMeta;
    final cleanLang = meta.lang;
    final extractedFilePath = meta.filePath;
    final previewKind = _previewKindForLang(widget.lang, widget.code);
    final searchActive = (GrassBagChatSearchScope.maybeOf(context)?.query.trim() ?? '').isNotEmpty;
    // Pure-Flutter Mermaid mounts smoothly once its fence closes; native WebView (`svg`/`html`)
    // waits until `!widget.isTurnStreaming` (unless explicitly toggled by user) so streaming
    // follow-up prose never triggers a mid-stream Android platform-view layout jolt!
    final defaultAutoPreview = previewKind == 'mermaid' ||
        (previewKind == 'svg' && !widget.isTurnStreaming);
    final showingPreview = previewKind != null &&
        !widget.isStreaming &&
        !searchActive &&
        (_previewOverride ?? defaultAutoPreview);
    final isLong = !widget.isStreaming && lineCount > _collapseThreshold;
    final showFullscreenBtn = !widget.isStreaming && (lineCount > 12 || widget.code.length > 500);
    final displayText =
        (isLong && !_expanded) ? _takeFirstLines(widget.code, _collapsedPreviewLines) : widget.code;
    final barMuted = t.isDark ? const Color(0xFF94A3B8) : t.text2;
    final barDim = t.isDark ? const Color(0xFF8B9EB5) : t.text3;
    final barCopy = t.isDark ? const Color(0xFFCBD5E1) : t.text;
    final barOk = t.isDark ? const Color(0xFF34D399) : t.ok;

    final codeTier = resolveAmbientGlassTier(context);
    final codeHighContrast = MediaQuery.maybeHighContrastOf(context) ?? false;
    final codeSolid = codeTier == GrassBagGlassTier.solid;
    final codeSolidLike = codeSolid || codeHighContrast;
    final codeIsLiquid = codeTier == GrassBagGlassTier.liquid;
    final codeBox = DecoratedBox(
      decoration: ShapeDecoration(
        color: t.codeBg,
        shape: RoundedSuperellipseBorder(
          borderRadius: BorderRadius.circular(16),
          side: BorderSide(
            color: codeSolid
                ? (t.isDark ? Colors.white.withValues(alpha: 0.12) : t.sep)
                : (t.isDark
                    ? Colors.white.withValues(alpha: 0.085)
                    : t.primary.withValues(alpha: 0.10)),
            width: 0.65,
          ),
        ),
      ),
      child: ClipRSuperellipse(
        borderRadius: BorderRadius.circular(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            SelectionContainer.disabled(
              child: Container(
                key: _headerKey,
                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 3),
                decoration: BoxDecoration(
                  color: t.codeBar,
                  border: Border(
                    bottom: BorderSide(
                      color: t.isDark
                          ? Colors.white.withValues(alpha: 0.065)
                          : t.sep.withValues(alpha: t.sep.a * 0.72),
                      width: 0.5,
                    ),
                  ),
                ),
                child: LayoutBuilder(
                  builder: (headerCtx, headerBox) {
                    final compactBar =
                        headerBox.maxWidth < (extractedFilePath != null ? 385 : 310) ||
                            MediaQuery.textScalerOf(headerCtx).scale(1.0) > 1.15;
                    final actionPad = compactBar
                        ? const EdgeInsets.symmetric(horizontal: 8, vertical: 9)
                        : const EdgeInsets.symmetric(horizontal: 8, vertical: 8);
                    return Row(
                      children: [
                        Expanded(
                          child: Row(
                            children: [
                              if (widget.isStreaming) ...[
                                SizedBox(
                                  width: 14,
                                  height: 14,
                                  child: _BreathingStatusDot(
                                    color: t.isDark ? t.primaryHi : t.primary,
                                  ),
                                ),
                                const SizedBox(width: 5),
                              ],
                              Flexible(
                                child: () {
                                  final langLabel = cleanLang.isEmpty ? 'code' : cleanLang;
                                  final dotColor = _codeLangDotColor(cleanLang, t);
                                  return Container(
                                    key: ValueKey('code-lang-pill-${langLabel.toLowerCase()}'),
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 7.5,
                                      vertical: 2.5,
                                    ),
                                    decoration: ShapeDecoration(
                                      color: codeSolidLike
                                          ? (t.isDark
                                              ? Color.lerp(t.codeBar, Colors.white, 0.06)!
                                              : t.fill1)
                                          : (t.isDark
                                              ? Colors.white.withValues(
                                                  alpha: codeIsLiquid ? 0.06 : 0.095,
                                                )
                                              : Colors.white.withValues(
                                                  alpha: codeIsLiquid ? 0.56 : 0.74,
                                                )),
                                      shape: StadiumBorder(
                                        side: BorderSide(
                                          color: codeHighContrast
                                              ? t.text.withValues(alpha: t.isDark ? 0.44 : 0.32)
                                              : codeSolid
                                                  ? t.sep.withValues(
                                                      alpha: t.isDark ? 0.70 : 0.90,
                                                    )
                                                  : dotColor.withValues(
                                                      alpha: t.isDark ? 0.24 : 0.20,
                                                    ),
                                          width: codeHighContrast ? 0.85 : 0.5,
                                        ),
                                      ),
                                    ),
                                    child: Row(
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        Container(
                                          width: 6.5,
                                          height: 6.5,
                                          decoration: BoxDecoration(
                                            color: dotColor,
                                            shape: BoxShape.circle,
                                            boxShadow: codeSolidLike
                                                ? null
                                                : [
                                                    BoxShadow(
                                                      color: dotColor.withValues(
                                                        alpha: t.isDark ? 0.45 : 0.25,
                                                      ),
                                                      blurRadius: 4,
                                                    ),
                                                  ],
                                          ),
                                        ),
                                        const SizedBox(width: 5.5),
                                        Flexible(
                                          child: Text(
                                            langLabel,
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: TextStyle(
                                              fontFamily: 'monospace',
                                              fontSize: 11,
                                              fontWeight: FontWeight.w600,
                                              color: t.isDark
                                                  ? const Color(0xFFD6E0EE)
                                                  : t.text,
                                            ),
                                          ),
                                        ),
                                      ],
                                    ),
                                  );
                                }(),
                              ),
                              if (extractedFilePath != null) ...[
                                const SizedBox(width: 6),
                                Flexible(
                                  flex: 2,
                                  child: GrassBagSpringTap(
                                    haptic: true,
                                    enablePointerGlow: false,
                                    onTap: () {
                                      final anchor = parseFilePathAnchor(extractedFilePath);
                                      showWorkspaceFilePreviewSheet(
                                        context,
                                        path: anchor.path,
                                        initialLine: anchor.startLine,
                                        highlightEndLine: anchor.endLine,
                                      );
                                    },
                                    child: Container(
                                      padding: const EdgeInsets.symmetric(horizontal: 6.5, vertical: 2),
                                      decoration: ShapeDecoration(
                                        color: t.primarySoft,
                                        shape: RoundedSuperellipseBorder(
                                          borderRadius: BorderRadius.circular(6.5),
                                        ),
                                      ),
                                      child: Text(
                                        extractedFilePath,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: TextStyle(
                                          fontFamily: 'monospace',
                                          fontSize: 10.4,
                                          fontWeight: FontWeight.w600,
                                          color: t.isDark ? t.primaryHi : t.primary,
                                        ),
                                      ),
                                    ),
                                  ),
                                ),
                              ],
                              if (lineCount > 10 && !compactBar) ...[
                                const SizedBox(width: 6),
                                Text(
                                  '$lineCount 行',
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: 10.5,
                                    fontFeatures: const [FontFeature.tabularFigures()],
                                    color: barDim,
                                  ),
                                ),
                              ],
                            ],
                          ),
                        ),
                        if (previewKind != null && !widget.isStreaming) ...[
                          Padding(
                            padding: const EdgeInsets.only(right: 4),
                            child: Semantics(
                              button: true,
                              toggled: showingPreview,
                              label: showingPreview ? '切换查看源码' : '切换实时预览',
                              child: GrassBagSpringTap(
                                borderRadius: 999,
                                haptic: true,
                                onTap: () => setState(() => _previewOverride = !showingPreview),
                                child: Container(
                                  padding: const EdgeInsets.symmetric(horizontal: 8.5, vertical: 4),
                                  decoration: ShapeDecoration(
                                    color: showingPreview
                                        ? t.primary.withValues(alpha: t.isDark ? 0.22 : 0.14)
                                        : (t.isDark
                                            ? Colors.white.withValues(alpha: 0.06)
                                            : Colors.black.withValues(alpha: 0.05)),
                                    shape: StadiumBorder(
                                      side: BorderSide(
                                        color: showingPreview
                                            ? t.primary.withValues(alpha: 0.42)
                                            : Colors.transparent,
                                        width: 0.6,
                                      ),
                                    ),
                                  ),
                                child: Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    Icon(
                                      showingPreview
                                          ? CupertinoIcons.chevron_left_slash_chevron_right
                                          : CupertinoIcons.eye,
                                      size: 11.5,
                                      color: showingPreview
                                          ? (t.isDark ? t.primaryHi : t.primary)
                                          : barMuted,
                                    ),
                                    const SizedBox(width: 4),
                                    Text(
                                      showingPreview ? '源码' : '预览',
                                      style: TextStyle(
                                        fontSize: 10.8,
                                        fontWeight: FontWeight.w600,
                                        color: showingPreview
                                            ? (t.isDark ? t.primaryHi : t.primary)
                                            : barMuted,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                          ),
                          ),
                        ],
                        if (isLong && !showingPreview)
                          Semantics(
                            button: true,
                            label: _expanded ? '收起代码' : '展开代码',
                            child: Tooltip(
                              message: _expanded ? '收起代码' : '展开代码',
                              excludeFromSemantics: true,
                              child: GrassBagSpringTap(
                                haptic: true,
                                onTap: () => setState(() {
                                  _userToggled = true;
                                  _expanded = !_expanded;
                                  _recordUserExpanded(_expanded);
                                }),
                                child: Padding(
                                  padding: actionPad,
                                  child: compactBar
                                      ? Icon(
                                          _expanded
                                              ? CupertinoIcons.chevron_up
                                              : CupertinoIcons.chevron_down,
                                          size: 13,
                                          color: barMuted,
                                        )
                                      : Text(
                                          _expanded ? '收起' : '展开',
                                          style: TextStyle(
                                            fontSize: 11,
                                            fontWeight: FontWeight.w600,
                                            color: barMuted,
                                          ),
                                        ),
                                ),
                              ),
                            ),
                          ),
                        if (showFullscreenBtn || showingPreview)
                          Semantics(
                            button: true,
                            label: showingPreview ? '全屏预览' : '全屏查看代码',
                            child: Tooltip(
                              message: showingPreview ? '全屏预览' : '全屏查看代码',
                              excludeFromSemantics: true,
                              child: GrassBagSpringTap(
                                haptic: true,
                                onTap: () => showingPreview
                                    ? _openFullscreenPreview(context, previewKind)
                                    : _openFullscreenCode(context, lineCount),
                                child: Padding(
                                  padding: actionPad,
                                  child: compactBar
                                      ? Icon(
                                          CupertinoIcons.arrow_up_left_arrow_down_right,
                                          size: 12.5,
                                          color: barMuted,
                                        )
                                      : Text(
                                          '全屏',
                                          style: TextStyle(
                                            fontSize: 11,
                                            fontWeight: FontWeight.w600,
                                            color: barMuted,
                                          ),
                                        ),
                                ),
                              ),
                            ),
                          ),
                        if (!showingPreview && !_softWrap && lineCount > 1 && !compactBar)
                          Semantics(
                            button: true,
                            toggled: _showLineNumbers,
                            label: _showLineNumbers ? '隐藏行号' : '显示行号',
                            child: Tooltip(
                              message: _showLineNumbers ? '隐藏行号' : '显示行号',
                              excludeFromSemantics: true,
                              child: GrassBagSpringTap(
                                haptic: true,
                                onTap: () => setState(() => _showLineNumbers = !_showLineNumbers),
                                child: Padding(
                                  padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 8),
                                  child: Text(
                                    '#',
                                    style: TextStyle(
                                      fontFamily: 'monospace',
                                      fontSize: 11.5,
                                      fontWeight: FontWeight.w700,
                                      color: _showLineNumbers
                                          ? (t.isDark ? t.primaryHi : t.primary)
                                          : barMuted,
                                    ),
                                  ),
                                ),
                              ),
                            ),
                          ),
                        if (!showingPreview)
                          Semantics(
                            button: true,
                            toggled: _softWrap,
                            label: _softWrap ? '切换单行滚动' : '切换自动换行',
                            child: Tooltip(
                              message: _softWrap ? '切换单行滚动' : '切换自动换行',
                              excludeFromSemantics: true,
                              child: GrassBagSpringTap(
                                haptic: true,
                                onTap: () => setState(() {
                                  _userToggledWrap = true;
                                  _softWrap = !_softWrap;
                                }),
                                child: Padding(
                                  padding: actionPad,
                                  child: compactBar
                                      ? Icon(
                                          CupertinoIcons.text_alignleft,
                                          size: 13,
                                          color: _softWrap
                                              ? (t.isDark ? t.primaryHi : t.primary)
                                              : barMuted,
                                        )
                                      : Text(
                                          _softWrap ? '单行' : '换行',
                                          style: TextStyle(
                                            fontSize: 11,
                                            fontWeight: FontWeight.w600,
                                            color: _softWrap
                                                ? (t.isDark ? t.primaryHi : t.primary)
                                                : barMuted,
                                          ),
                                        ),
                                ),
                              ),
                            ),
                          ),
                        const SizedBox(width: 4),
                        GrassBagSpringTap(
                          enablePointerGlow: false,
                          haptic: true,
                          onTap: () {
                            Clipboard.setData(ClipboardData(text: widget.code));
                            setState(() => _copied = true);
                            Future<void>.delayed(const Duration(milliseconds: 1400), () {
                              if (mounted) setState(() => _copied = false);
                            });
                          },
                          child: DecoratedBox(
                            decoration: ShapeDecoration(
                              color: _copied
                                  ? t.okSoft
                                  : (t.isDark
                                      ? Colors.white.withValues(alpha: 0.065)
                                      : Colors.black.withValues(alpha: 0.045)),
                              shape: RoundedSuperellipseBorder(
                                borderRadius: BorderRadius.circular(9),
                              ),
                            ),
                            child: Padding(
                              padding: const EdgeInsets.symmetric(horizontal: 8.5, vertical: 4.5),
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  GrassBagCopyMorphIcon(
                                    copied: _copied,
                                    color: barCopy,
                                    copiedColor: barOk,
                                    size: 11.5,
                                  ),
                                  const SizedBox(width: 4),
                                  Text(
                                    _copied ? '已复制' : '复制',
                                    style: TextStyle(
                                      fontSize: 11,
                                      fontWeight: FontWeight.w600,
                                      color: _copied ? barOk : barCopy,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ),
                        ),
                      ],
                    );
                  },
                ),
                ),
              ),
              if (showingPreview)
                SelectionContainer.disabled(
                  child: SizedBox(
                    height: previewKind == 'mermaid' ? 250 : 270,
                    child: switch (previewKind) {
                      'mermaid' => MermaidDiagramPreviewPane(
                          source: widget.code,
                          interactive: false,
                          onTapFullscreen: () => _openFullscreenPreview(context, 'mermaid'),
                        ),
                      'svg' => SvgVectorPreviewPane(svgMarkup: widget.code, isDark: t.isDark),
                      _ => HtmlWebPreviewPane(html: widget.code, isDark: t.isDark),
                    },
                  ),
                )
              else if (widget.isStreaming || !isLong)
                _buildCodeViewport(displayText, t, collapsedOverlay: false)
              else
                AnimatedSize(
                  duration: GrassBagMotion.duration(
                    context,
                    GrassBagMotion.disclosureDuration,
                    reduced: const Duration(milliseconds: 1),
                  ),
                  curve: Curves.easeOutCubic,
                  alignment: Alignment.topCenter,
                  child: Stack(
                    children: [
                      _buildCodeViewport(
                        displayText,
                        t,
                        collapsedOverlay: isLong && !_expanded,
                      ),
                      if (isLong && !_expanded)
                        Positioned(
                          left: 0,
                          right: 0,
                          bottom: 0,
                          height: 82,
                          child: IgnorePointer(
                            child: DecoratedBox(
                              decoration: BoxDecoration(
                                gradient: LinearGradient(
                                  begin: Alignment.topCenter,
                                  end: Alignment.bottomCenter,
                                  stops: const [0.0, 0.42, 0.78, 1.0],
                                  colors: [
                                    t.codeBg.withValues(alpha: 0.0),
                                    t.codeBg.withValues(alpha: 0.64),
                                    t.codeBg.withValues(alpha: 0.94),
                                    t.codeBg,
                                  ],
                                ),
                              ),
                            ),
                          ),
                        ),
                      if (isLong && !_expanded)
                        Positioned(
                          left: 12,
                          right: 12,
                          bottom: 10,
                          child: Center(
                            child: SelectionContainer.disabled(
                              child: Semantics(
                                button: true,
                                label: '展开剩余 ${lineCount - _collapsedPreviewLines} 行代码',
                                child: GrassBagSpringTap(
                                  key: const ValueKey('code-collapsed-expand-pill'),
                                  haptic: true,
                                  pressedScale: 0.97,
                                  enablePointerGlow: false,
                                  onTap: () => setState(() {
                                    _userToggled = true;
                                    _expanded = true;
                                    _recordUserExpanded(true);
                                  }),
                                  child: GrassBagFresnelGlassSurface(
                                    isPill: true,
                                    innerWell: false,
                                    interactive: true,
                                    tintColor: t.isDark
                                        ? Color.lerp(t.codeBar, Colors.white, 0.07)!
                                            .withValues(alpha: 0.90)
                                        : Colors.white.withValues(alpha: 0.92),
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 14,
                                      vertical: 7,
                                    ),
                                    child: Row(
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        Icon(
                                          CupertinoIcons.chevron_down,
                                          size: 11.5,
                                          color: t.isDark ? t.primaryHi : t.primary,
                                        ),
                                        const SizedBox(width: 5.5),
                                        Flexible(
                                          child: Text(
                                            '展开剩余 ${lineCount - _collapsedPreviewLines} 行（共 $lineCount 行）',
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: TextStyle(
                                              fontSize: 11.5,
                                              fontWeight: FontWeight.w600,
                                              fontFeatures: const [FontFeature.tabularFigures()],
                                              color: t.text,
                                            ),
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
              if (!showingPreview && !widget.isStreaming && ((isLong && _expanded) || (!isLong && lineCount >= 20)))
                SelectionContainer.disabled(
                  child: Container(
                    constraints: const BoxConstraints(minHeight: 36),
                    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
                    decoration: BoxDecoration(
                      color: t.codeBar.withValues(alpha: t.isDark ? 0.72 : 0.84),
                      border: Border(
                        top: BorderSide(
                          color: t.isDark ? Colors.white.withValues(alpha: 0.08) : t.sep,
                          width: 0.6,
                        ),
                      ),
                    ),
                    child: Row(
                      children: [
                        if (isLong && _expanded) ...[
                          Flexible(
                            fit: FlexFit.loose,
                            child: Semantics(
                              button: true,
                              label: '收起代码',
                              child: GrassBagSpringTap(
                                key: const ValueKey('code-bottom-collapse-btn'),
                                haptic: true,
                                pressedScale: 0.98,
                                enablePointerGlow: false,
                                minHitHeight: 36,
                                onTap: () => _collapseWithViewportAnchor(
                                  context: context,
                                  headerKey: _headerKey,
                                  onCollapse: () => setState(() {
                                    _userToggled = true;
                                    _expanded = false;
                                    _recordUserExpanded(false);
                                  }),
                                ),
                                child: Padding(
                                  padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 6),
                                  child: Row(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      Icon(CupertinoIcons.chevron_up, size: 12, color: t.text2),
                                      const SizedBox(width: 5),
                                      Flexible(
                                        child: Text(
                                          '收起代码（共 $lineCount 行）',
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: TextStyle(
                                            fontSize: 11.5,
                                            fontWeight: FontWeight.w600,
                                            color: t.text2,
                                          ),
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                            ),
                          ),
                          const Spacer(),
                        ] else
                          Expanded(
                            child: Text(
                              '${cleanLang.isEmpty ? 'code' : cleanLang} · 共 $lineCount 行',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontFamily: 'monospace',
                                fontSize: 10.8,
                                fontFeatures: const [FontFeature.tabularFigures()],
                                color: barDim,
                              ),
                            ),
                          ),
                        const SizedBox(width: 6),
                        GrassBagSpringTap(
                          enablePointerGlow: false,
                          haptic: true,
                          onTap: () => _openFullscreenCode(context, lineCount),
                          child: GrassBagFresnelGlassSurface(
                            isPill: true,
                            innerWell: true,
                            interactive: true,
                            padding: const EdgeInsets.symmetric(horizontal: 8.5, vertical: 5),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Icon(
                                  CupertinoIcons.arrow_up_left_arrow_down_right,
                                  size: 11,
                                  color: t.text2,
                                ),
                                const SizedBox(width: 4),
                                Text(
                                  '全屏',
                                  style: TextStyle(
                                    fontSize: 11,
                                    fontWeight: FontWeight.w600,
                                    color: t.text2,
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                        const SizedBox(width: 6),
                        GrassBagSpringTap(
                          key: const ValueKey('code-bottom-copy-btn'),
                          enablePointerGlow: false,
                          haptic: true,
                          onTap: () {
                            Clipboard.setData(ClipboardData(text: widget.code));
                            setState(() => _copied = true);
                            Future<void>.delayed(const Duration(milliseconds: 1400), () {
                              if (mounted) setState(() => _copied = false);
                            });
                          },
                          child: GrassBagFresnelGlassSurface(
                            isPill: true,
                            innerWell: true,
                            interactive: true,
                            tintColor: _copied ? t.okSoft : null,
                            padding: const EdgeInsets.symmetric(horizontal: 8.5, vertical: 5),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                GrassBagCopyMorphIcon(
                                  copied: _copied,
                                  color: t.text2,
                                  copiedColor: t.ok,
                                  size: 11,
                                ),
                                const SizedBox(width: 4),
                                Text(
                                  _copied ? '已复制' : '复制',
                                  style: TextStyle(
                                    fontSize: 11,
                                    fontWeight: FontWeight.w600,
                                    color: _copied ? t.ok : t.text2,
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
            ],
          ),
        ),
      );

    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: codeSolid
          ? codeBox
          : CustomPaint(
              foregroundPainter: GrassBagFresnelRimPainter(
                isDark: t.isDark,
                borderRadius: 16,
                innerWell: true,
                frosted: codeTier == GrassBagGlassTier.frosted,
                paintTopSheen: false,
                strokeWidth: 0.70,
                accent: t.primaryHi,
              ),
              child: codeBox,
            ),
    );
  }
}

class _TurnUsageMicroBadge extends ConsumerWidget {
  const _TurnUsageMicroBadge({required this.usage, this.toolCount = 0});
  final TurnUsage usage;
  final int toolCount;

  static String _fmtTok(int n) {
    if (n >= 1000000) return '${(n / 1000000).toStringAsFixed(1)}M';
    if (n >= 10000) return '${(n / 1000).toStringAsFixed(1)}K';
    if (n >= 1000) return '${(n / 1000).toStringAsFixed(2)}K';
    return '$n';
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final t = GrassBagTokens.of(context);
    final cacheRead = usage.cacheReadTokens ?? 0;
    final totalIn = usage.inputTokens + cacheRead + (usage.cacheWriteTokens ?? 0);
    final hitPct = totalIn > 0 && cacheRead > 0
        ? ((cacheRead / totalIn) * 100).toStringAsFixed(0)
        : null;
    final durMs = usage.durationMs ?? 0;
    final durLabel = durMs >= 500 ? '${(durMs / 1000).toStringAsFixed(1)}s' : null;
    // Only display `t/s` when no multi-second tool calls polluted wall-clock `durationMs`.
    final tps = (toolCount == 0 && durMs >= 500 && usage.outputTokens > 0)
        ? (usage.outputTokens / (durMs / 1000.0))
        : null;
    final parts = <String>[
      if (totalIn > 0) '↑${_fmtTok(totalIn)}',
      if (usage.outputTokens > 0) '↓${_fmtTok(usage.outputTokens)}',
      if (hitPct != null) '缓存 $hitPct%',
      if (durLabel != null) durLabel,
      if (tps != null && tps >= 1.0) '${tps.round()} t/s',
    ];
    if (parts.isEmpty) return const SizedBox.shrink();
    return Tooltip(
      message: '点击查看上下文与 Token 明细',
      child: GrassBagSpringTap(
        onTap: () => showContextSheet(context, ref),
        pressedScale: 0.95,
        borderRadius: 999,
        minHitHeight: 32,
        enablePointerGlow: false,
        haptic: true,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 8.5, vertical: 3.5),
          decoration: ShapeDecoration(
            color: t.fill1.withValues(alpha: t.fill1.a * (t.isDark ? 0.48 : 0.44)),
            shape: StadiumBorder(
              side: BorderSide(
                color: t.sep.withValues(alpha: t.sep.a * (t.isDark ? 0.40 : 0.34)),
                width: 0.5,
              ),
            ),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                CupertinoIcons.chart_pie,
                size: 10.0,
                color: t.text3.withValues(alpha: t.isDark ? 0.68 : 0.72),
              ),
              const SizedBox(width: 4),
              Flexible(
                child: Text(
                  parts.join(' · '),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 10.5,
                    height: 1.15,
                    fontFeatures: const [FontFeature.tabularFigures()],
                    color: t.text3.withValues(alpha: t.isDark ? 0.74 : 0.78),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Smooth height + fade reveal when a freshly streamed reply finishes typing
/// (historical turns mount immediately at full height & opacity with zero animation!).
class _ReplyActionStripReveal extends StatefulWidget {
  const _ReplyActionStripReveal({
    required this.animate,
    required this.child,
  });

  final bool animate;
  final Widget child;

  @override
  State<_ReplyActionStripReveal> createState() => _ReplyActionStripRevealState();
}

class _ReplyActionStripRevealState extends State<_ReplyActionStripReveal>
    with SingleTickerProviderStateMixin {
  AnimationController? _ctrl;
  Animation<double>? _size;
  Animation<double>? _fade;

  @override
  void initState() {
    super.initState();
    if (widget.animate) {
      _ctrl = AnimationController(
        vsync: this,
        duration: const Duration(milliseconds: 220),
      );
      _size = CurvedAnimation(parent: _ctrl!, curve: Curves.easeOutCubic);
      _fade = CurvedAnimation(
        parent: _ctrl!,
        curve: const Interval(0.15, 1.0, curve: Curves.easeOut),
      );
      _ctrl!.forward();
    }
  }

  @override
  void dispose() {
    _ctrl?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final size = _size;
    final fade = _fade;
    final ctrl = _ctrl;
    if (size == null || fade == null || ctrl == null || GrassBagMotion.reduceMotion(context)) {
      return widget.child;
    }
    return AnimatedBuilder(
      animation: ctrl,
      child: widget.child,
      builder: (_, child) {
        final done = ctrl.status == AnimationStatus.completed;
        return ClipRect(
          clipBehavior: done ? Clip.none : Clip.hardEdge,
          child: SizeTransition(
            sizeFactor: size,
            axisAlignment: -1.0,
            child: GrassBagControlledOpacity(
              opacity: fade.value,
              child: child,
            ),
          ),
        );
      },
    );
  }
}

/// Zero-layout-twitch, non-copyable phase-locked breathing capsule caret for streaming prose & code blocks.
class _LiveStreamingCaret extends StatefulWidget {
  const _LiveStreamingCaret({
    super.key,
    required this.color,
    this.height = 15.0,
  });

  final Color color;
  final double height;

  @override
  State<_LiveStreamingCaret> createState() => _LiveStreamingCaretState();
}

class _LiveStreamingCaretState extends State<_LiveStreamingCaret>
    with SingleTickerProviderStateMixin {
  late final AnimationController _ctrl;
  bool _running = false;

  @override
  void initState() {
    super.initState();
    _ctrl = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 780),
      value: 1.0,
    );
    GrassBagGlassConfig.thermalReliefLevelNotifier.addListener(_onThermalChanged);
  }

  void _onThermalChanged() {
    if (!mounted) return;
    final prevRunning = _running;
    _syncRunState();
    if (prevRunning != _running) {
      setState(() {});
    }
  }

  void _syncRunState() {
    final shouldRun = WidgetsBinding.instance is WidgetsFlutterBinding &&
        GrassBagGlassConfig.thermalReliefLevel < 2 &&
        TickerMode.valuesOf(context).enabled &&
        (ModalRoute.of(context)?.isCurrent ?? true) &&
        !GrassBagMotion.reduceMotion(context);
    if (shouldRun && !_running) {
      _running = true;
      _ctrl.repeat(reverse: true);
    } else if (!shouldRun && _running) {
      _running = false;
      _ctrl.stop();
      _ctrl.value = 1.0;
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _syncRunState();
  }

  @override
  void dispose() {
    GrassBagGlassConfig.thermalReliefLevelNotifier.removeListener(_onThermalChanged);
    _ctrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final dotSize = (widget.height * 0.44).clamp(6.5, 9.5);
    return RepaintBoundary(
      child: Padding(
        padding: const EdgeInsets.only(left: 3.5),
        child: SizedBox(
          width: dotSize,
          height: widget.height,
          child: CustomPaint(
            painter: _StreamingCaretPainter(
              animation: _ctrl,
              color: widget.color,
              animated: _running,
            ),
          ),
        ),
      ),
    );
  }
}

class _StreamingCaretPainter extends CustomPainter {
  _StreamingCaretPainter({
    required this.animation,
    required this.color,
    required this.animated,
  }) : super(repaint: animation);

  final Animation<double> animation;
  final Color color;
  final bool animated;
  final Paint _paint = Paint()..isAntiAlias = true;

  @override
  void paint(Canvas canvas, Size size) {
    // Phase-lock to a shared monotonic 1560ms cycle so WidgetSpan shifts across paragraphs,
    // headings, bullets, or inline spans NEVER stutter or reset the breathing rhythm!
    final double rawPhase;
    if (!animated) {
      rawPhase = 1.0;
    } else {
      final ms = DateTime.now().millisecondsSinceEpoch % 1560;
      rawPhase = ms < 780 ? (ms / 780.0) : ((1560 - ms) / 780.0);
    }
    final v = Curves.easeInOutSine.transform(rawPhase);
    final baseR = size.width * 0.5;
    final r = baseR * (0.86 + 0.14 * v);
    final center = Offset(size.width * 0.5, size.height * 0.52);
    _paint.color = color.withValues(alpha: 0.34 + 0.56 * v);
    canvas.drawCircle(center, r, _paint);
  }

  @override
  bool shouldRepaint(covariant _StreamingCaretPainter oldDelegate) =>
      oldDelegate.color != color ||
      oldDelegate.animation != animation ||
      oldDelegate.animated != animated;
}

/// Pure compositor-only soft ink-in reveal (opacity 0.28 -> 1.0 over 135ms) for newly minted
/// Markdown blocks during live streaming — zero vertical shift, zero layout jitter, zero
/// animation on historical/completed turns or under Reduce Motion!
class _StreamingBlockInkReveal extends StatefulWidget {
  const _StreamingBlockInkReveal({
    super.key,
    required this.animate,
    required this.child,
  });

  final bool animate;
  final Widget child;

  @override
  State<_StreamingBlockInkReveal> createState() => _StreamingBlockInkRevealState();
}

class _StreamingBlockInkRevealState extends State<_StreamingBlockInkReveal>
    with SingleTickerProviderStateMixin {
  AnimationController? _ctrl;
  CurvedAnimation? _curve;
  bool _started = false;

  @override
  void initState() {
    super.initState();
    if (widget.animate) {
      _ctrl = AnimationController(
        vsync: this,
        duration: const Duration(milliseconds: 135),
      );
      _curve = CurvedAnimation(parent: _ctrl!, curve: Curves.easeOutCubic);
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (!_started && _ctrl != null) {
      _started = true;
      if (GrassBagMotion.reduceMotion(context)) {
        _ctrl!.value = 1.0;
      } else {
        _ctrl!.forward();
      }
    }
  }

  @override
  void dispose() {
    _curve?.dispose();
    _ctrl?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final curve = _curve;
    if (curve == null) return widget.child;
    return AnimatedBuilder(
      animation: curve,
      child: widget.child,
      builder: (_, child) {
        final v = curve.value;
        // Keep identical widget depth across v < 1.0 and v == 1.0 (`GrassBagControlledOpacity`
        // elides OpacityLayer at 1.0 automatically) so child State NEVER remounts at 135ms!
        return GrassBagControlledOpacity(
          opacity: v >= 0.999 ? 1.0 : (0.28 + 0.72 * v),
          child: child!,
        );
      },
    );
  }
}

/// Stateful inline Markdown image card with calm frosted placeholder, 180ms fade-in,
/// zero duplicate alt-text on error, one-tap retry with imageCache eviction, external open,
/// and swipeable gallery lightbox launch.
class _MarkdownImageCard extends ConsumerStatefulWidget {
  const _MarkdownImageCard({
    super.key,
    required this.temporaryOwner,
    required this.imageUrl,
    required this.altText,
    required this.gallery,
    required this.galleryIndex,
  });

  final ChatSessionScope? temporaryOwner;
  final String imageUrl;
  final String altText;
  final List<GrassBagImagePreviewItem> gallery;
  final int galleryIndex;

  @override
  ConsumerState<_MarkdownImageCard> createState() => _MarkdownImageCardState();
}

class _MarkdownImageCardState extends ConsumerState<_MarkdownImageCard> {
  // Globally unique per mounted card so repeated image URLs across turns or within
  // the same message never collide on Flutter's Hero tag registry.
  late final Object _heroTag = Object();
  int _retryNonce = 0;
  bool _hasError = false;
  Uint8List? _localBytes;
  bool _loadingLocal = false;

  bool get _isHttp =>
      widget.imageUrl.startsWith('http://') || widget.imageUrl.startsWith('https://');
  bool get _isDataUri => widget.imageUrl.startsWith('data:image/');

  bool _ownerCurrent() {
    if (!mounted) return false;
    try {
      final live = ref.read(appProvider).chatScope;
      return widget.temporaryOwner == null ? !live.temporary : live == widget.temporaryOwner;
    } on StateError {
      return false;
    }
  }

  @override
  void initState() {
    super.initState();
    _loadLocalOrDataBytesIfNeeded();
  }

  @override
  void didUpdateWidget(covariant _MarkdownImageCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.imageUrl != widget.imageUrl) {
      _localBytes = null;
      _hasError = false;
      _loadLocalOrDataBytesIfNeeded();
    }
  }

  Future<void> _loadLocalOrDataBytesIfNeeded() async {
    final epoch = _attachmentLoadEpoch;
    final url = widget.imageUrl;
    bool current() => _ownerCurrent() && epoch == _attachmentLoadEpoch && widget.imageUrl == url;
    if (!_ownerCurrent()) return;
    if (_isHttp) {
      final ctrl = ProviderScope.containerOf(context, listen: false).read(appProvider.notifier);
      if (widget.temporaryOwner == null
          ? !ctrl.isSameOriginAsActiveHost(widget.imageUrl)
          : !_canLoadPrivateModelImage(widget.imageUrl, ctrl)) {
        return;
      }
      setState(() => _loadingLocal = true);
      final bytes = await ctrl.fetchAuthenticatedHostBytes(widget.imageUrl);
      if (!current()) return;
      setState(() {
        _loadingLocal = false;
        _localBytes = (bytes != null && bytes.isNotEmpty) ? bytes : null;
        _hasError = _localBytes == null;
      });
      return;
    }
    if (_isDataUri) {
      final comma = widget.imageUrl.indexOf(',');
      final b64 = comma >= 0 ? widget.imageUrl.substring(comma + 1) : '';
      final cacheKey = 'md-data:${b64.hashCode}:${b64.length}';
      if (widget.temporaryOwner != null &&
          b64.length > (temporaryAttachmentMaxInputBytes + 2) ~/ 3 * 4) {
        setState(() => _hasError = true);
        return;
      }
      final cached = widget.temporaryOwner == null ? _getCachedAttachmentBytes(cacheKey) : null;
      if (cached != null) {
        _localBytes = cached;
        return;
      }
      setState(() => _loadingLocal = true);
      final decoded = b64.length > _kAsyncDecodeThresholdChars
          ? await compute(_decodeBase64Payload, b64)
          : _decodeBase64Payload(b64);
      if (!current()) return;
      if (widget.temporaryOwner == null && decoded.isNotEmpty) {
        _putCachedAttachmentBytes(cacheKey, decoded);
      }
      setState(() {
        _loadingLocal = false;
        _localBytes = decoded.isEmpty ? null : decoded;
        _hasError = decoded.isEmpty;
      });
      return;
    }
    // Relative workspace image path
    setState(() => _loadingLocal = true);
    try {
      final bytes = await ProviderScope.containerOf(context, listen: false)
          .read(appProvider.notifier)
          .readWorkspaceFileBytes(widget.imageUrl);
      if (!current()) return;
      setState(() {
        _loadingLocal = false;
        _localBytes = (bytes != null && bytes.isNotEmpty) ? bytes : null;
        _hasError = _localBytes == null;
      });
    } catch (_) {
      if (!current()) return;
      setState(() {
        _loadingLocal = false;
        _hasError = true;
      });
    }
  }

  void _retry() {
    if (!_ownerCurrent()) return;
    GrassBagHaptics.selection();
    final ctrl = ProviderScope.containerOf(context, listen: false).read(appProvider.notifier);
    if (widget.temporaryOwner == null && _isHttp &&
        !ctrl.isSameOriginAsActiveHost(widget.imageUrl)) {
      PaintingBinding.instance.imageCache.evict(NetworkImage(widget.imageUrl));
      setState(() {
        _hasError = false;
        _retryNonce++;
      });
    } else {
      setState(() {
        _localBytes = null;
        _hasError = false;
      });
      _loadLocalOrDataBytesIfNeeded();
    }
  }

  void _openLightbox(BuildContext context) {
    if (!_ownerCurrent()) return;
    if (_localBytes != null) {
      showImagePreviewDialog(
        context,
        bytes: _localBytes,
        temporaryOwner: widget.temporaryOwner,
        title: widget.altText.isEmpty ? '图片预览' : widget.altText,
        heroTag: _heroTag,
      );
      return;
    }
    if (widget.temporaryOwner != null) return;
    if (widget.gallery.isNotEmpty) {
      final safeIdx = widget.galleryIndex.clamp(0, widget.gallery.length - 1);
      showImagePreviewDialog(
        context,
        items: [
          for (var i = 0; i < widget.gallery.length; i++)
            i == safeIdx
                ? GrassBagImagePreviewItem(
                    bytes: widget.gallery[i].bytes,
                    url: widget.gallery[i].url,
                    title: widget.gallery[i].title,
                    mimeType: widget.gallery[i].mimeType,
                    heroTag: _heroTag,
                  )
                : widget.gallery[i],
        ],
        initialIndex: safeIdx,
      );
    } else {
      showImagePreviewDialog(
        context,
        url: widget.imageUrl,
        title: widget.altText.isEmpty ? '图片预览' : widget.altText,
        heroTag: _heroTag,
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    return GrassBagSpringTap(
      pressedScale: 0.96,
      enablePointerGlow: false,
      haptic: true,
      onTap: _hasError ? _retry : () => _openLightbox(context),
      child: DecoratedBox(
        position: DecorationPosition.foreground,
        decoration: ShapeDecoration(
          shape: RoundedSuperellipseBorder(
            borderRadius: BorderRadius.circular(14),
            side: BorderSide(color: t.sep, width: 0.7),
          ),
        ),
        child: ClipRSuperellipse(
          borderRadius: BorderRadius.circular(14),
          child: Container(
            // Stable minHeight prevents 144 -> 0 -> 280 layout bounces while images decode
            // during downward scroll, and removing AnimatedSize avoids 210ms list relayouts!
            constraints: const BoxConstraints(
              minWidth: 160,
              minHeight: 144,
              maxWidth: 360,
              maxHeight: 280,
            ),
            color: t.fill1,
            child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Flexible(
              child: Hero(
                tag: _heroTag,
                child: (!_isHttp || _localBytes != null || _loadingLocal ||
                    widget.temporaryOwner != null)
                    ? (_localBytes != null
                        ? widget.temporaryOwner != null
                            ? TemporaryAttachmentRaster(
                                owner: widget.temporaryOwner!,
                                bytes: _localBytes!,
                                maxEdge: 900,
                                fallback: Center(child: Icon(CupertinoIcons.photo, color: t.text3)),
                              )
                            : Image.memory(
                            _localBytes!,
                            cacheWidth: 900,
                            fit: BoxFit.contain,
                            gaplessPlayback: true,
                          )
                        : SizedBox(
                            width: 248,
                            height: 144,
                            child: Center(
                              child: _loadingLocal
                                  ? GrassBagActivityIndicator(radius: 9, color: t.text3)
                                  : Icon(CupertinoIcons.photo, size: 22, color: t.text3),
                            ),
                          ))
                    : Image.network(
                        widget.imageUrl,
                        key: ValueKey('md-img-${widget.imageUrl}-$_retryNonce'),
                        headers: ProviderScope.containerOf(context, listen: false)
                            .read(appProvider.notifier)
                            .buildActiveHostImageHeaders(widget.imageUrl),
                  cacheWidth: 900,
                  fit: BoxFit.contain,
                  gaplessPlayback: true,
                  frameBuilder: (ctx, child, frame, wasSynchronouslyLoaded) {
                    if (wasSynchronouslyLoaded || frame != null) return child;
                    return const SizedBox(width: 248, height: 144);
                  },
                loadingBuilder: (ctx, child, progress) {
                  if (progress == null) return child;
                  final total = progress.expectedTotalBytes;
                  final pct = total != null && total > 0
                      ? (progress.cumulativeBytesLoaded / total).clamp(0.0, 1.0)
                      : null;
                  return Container(
                    width: 248,
                    height: 144,
                    alignment: Alignment.center,
                    decoration: ShapeDecoration(
                      color: t.fill1,
                      shape: RoundedSuperellipseBorder(
                        borderRadius: BorderRadius.circular(14),
                        side: BorderSide(
                          color: Colors.white.withValues(alpha: t.isDark ? 0.12 : 0.65),
                          width: 0.55,
                        ),
                      ),
                    ),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        if (pct != null)
                          GrassBagGlassProgressRing(
                            value: pct,
                            size: 30,
                            strokeWidth: 2.4,
                            color: t.primary,
                            trackColor: t.isDark
                                ? Colors.white.withValues(alpha: 0.14)
                                : Colors.black.withValues(alpha: 0.08),
                            surfaceColor: t.isDark
                                ? Colors.white.withValues(alpha: 0.055)
                                : Colors.white.withValues(alpha: 0.50),
                            rimColor: Colors.white.withValues(alpha: t.isDark ? 0.18 : 0.72),
                            semanticLabel: '图片加载进度',
                          )
                        else
                          GrassBagActivityIndicator(
                            radius: 9.5,
                            color: t.text2.withValues(alpha: t.isDark ? 0.85 : 0.78),
                          ),
                        const SizedBox(height: 8),
                        Text(
                          pct != null ? '加载图片 ${(pct * 100).round()}%' : '加载图片中…',
                          style: TextStyle(
                            fontSize: 11,
                            fontWeight: FontWeight.w500,
                            fontFeatures: const [FontFeature.tabularFigures()],
                            color: t.text2.withValues(alpha: t.isDark ? 0.82 : 0.78),
                          ),
                        ),
                      ],
                    ),
                  );
                },
                errorBuilder: (_, __, ___) {
                  if (!_hasError) {
                    WidgetsBinding.instance.addPostFrameCallback((_) {
                      if (mounted && !_hasError) setState(() => _hasError = true);
                    });
                  }
                  return Padding(
                    padding: const EdgeInsets.fromLTRB(12, 11, 12, 11),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(CupertinoIcons.photo, size: 16, color: t.text3),
                            const SizedBox(width: 6),
                            Flexible(
                              child: Text(
                                widget.altText.isEmpty ? '图片加载失败' : widget.altText,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 12.2,
                                  fontWeight: FontWeight.w600,
                                  color: t.text2,
                                ),
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 8),
                        Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            GrassBagSpringTap(
                              onTap: _retry,
                              pressedScale: 0.94,
                              child: GrassBagFresnelGlassSurface(
                                isPill: true,
                                innerWell: true,
                                tintColor: t.primarySoft,
                                padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 4),
                                child: Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    Icon(CupertinoIcons.refresh, size: 11.5, color: t.primary),
                                    const SizedBox(width: 4),
                                    Text(
                                      '重试',
                                      style: TextStyle(
                                        fontSize: 11,
                                        fontWeight: FontWeight.w600,
                                        color: t.primary,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                            const SizedBox(width: 6),
                            GrassBagSpringTap(
                              onTap: () async {
                                if (!_ownerCurrent() || widget.temporaryOwner != null) return;
                                ProviderContainer? container;
                                try {
                                  container = ProviderScope.containerOf(context, listen: false);
                                } catch (_) {}
                                var opened = openUrlInNewTab(widget.imageUrl);
                                if (!opened && GrassBagNativeBridge.instance.hasNativeChannel) {
                                  opened = await GrassBagNativeBridge.instance
                                      .openExternalUrl(widget.imageUrl);
                                }
                                if (!opened) {
                                  await Clipboard.setData(ClipboardData(text: widget.imageUrl));
                                  if (mounted) {
                                    container
                                        ?.read(appProvider.notifier)
                                        .showToast('已复制图片链接', tone: ToastTone.info);
                                  }
                                }
                              },
                              pressedScale: 0.94,
                              child: GrassBagFresnelGlassSurface(
                                isPill: true,
                                innerWell: true,
                                padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 4),
                                child: Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    Icon(CupertinoIcons.arrow_up_right_square,
                                        size: 11.5, color: t.text2),
                                    const SizedBox(width: 4),
                                    Text(
                                      '打开原图',
                                      style: TextStyle(
                                        fontSize: 11,
                                        fontWeight: FontWeight.w600,
                                        color: t.text2,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                          ],
                        ),
                      ],
                    ),
                  );
                },
              ),
                ),
            ),
            if (widget.altText.isNotEmpty && !_hasError)
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                child: Text(
                  widget.altText,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 11.5, color: t.text3),
                ),
              ),
            ],
          ),
        ),
        ),
      ),
    );
  }
}

/// Flagship fullscreen code snippet viewer opened from Markdown fenced code blocks:
/// pinned toolbar, non-selectable line numbers, in-code search, A-/A+ font stepper,
/// soft-wrap toggle, theme-reactive per-line syntax highlighting, and Share/Export.
class _FullscreenCodeViewer extends ConsumerStatefulWidget {
  const _FullscreenCodeViewer({
    required this.code,
    required this.lang,
    this.initialSoftWrap = false,
    this.privateExportAlive,
  });

  final String code;
  final String lang;
  final bool initialSoftWrap;
  final bool Function()? privateExportAlive;

  @override
  ConsumerState<_FullscreenCodeViewer> createState() => _FullscreenCodeViewerState();
}

class _FullscreenCodeViewerState extends ConsumerState<_FullscreenCodeViewer> {
  final ScrollController _vCtrl = ScrollController();
  final ScrollController _hCtrl = ScrollController();
  final TextEditingController _searchCtrl = TextEditingController();
  final FocusNode _searchFocus = FocusNode();

  late final List<String> _lines;
  late final List<bool> _blockStates;
  late final double _maxLinePx;

  late bool _softWrap;
  bool _showSearch = false;
  bool _copiedFlash = false;
  int _privateCopyAttempt = 0;
  Timer? _copyTimer;
  double _fontSize = 12.2;
  String _searchQuery = '';
  List<int> _matches = const [];
  int _activeMatch = 0;

  @override
  void initState() {
    super.initState();
    _softWrap = widget.initialSoftWrap;
    final norm = widget.code.replaceAll('\r\n', '\n');
    final split = norm.isEmpty ? const <String>[''] : norm.split('\n');
    if (split.length > 1 && split.last.isEmpty) {
      split.removeLast();
    }
    _lines = split;
    _blockStates = computeBlockCommentStates(_lines, widget.lang);
    var maxPx = 220.0;
    for (final l in _lines) {
      final px = estimateMonospaceLinePx(l, fontSize: 12.0);
      if (px > maxPx) maxPx = px;
    }
    _maxLinePx = maxPx.clamp(220.0, 9600.0);
  }

  @override
  void dispose() {
    _copyTimer?.cancel();
    _vCtrl.dispose();
    _hCtrl.dispose();
    _searchCtrl.dispose();
    _searchFocus.dispose();
    super.dispose();
  }

  void _recomputeMatches() {
    final q = _searchQuery.trim().toLowerCase();
    if (q.isEmpty) {
      _matches = const [];
      _activeMatch = 0;
      return;
    }
    final hits = <int>[];
    for (var i = 0; i < _lines.length; i++) {
      if (_lines[i].toLowerCase().contains(q)) hits.add(i);
    }
    _matches = hits;
    if (hits.isEmpty || _activeMatch >= hits.length) _activeMatch = 0;
  }

  void _jumpMatch(int delta) {
    if (_matches.isEmpty) return;
    HapticFeedback.selectionClick();
    final next = (_activeMatch + delta) % _matches.length;
    setState(() => _activeMatch = next < 0 ? next + _matches.length : next);
    if (_vCtrl.hasClients) {
      final extent = math.max(18.0, MediaQuery.textScalerOf(context).scale(_fontSize) * 1.54);
      final target = math.max(0.0, (_matches[_activeMatch] - 2) * extent);
      _vCtrl.animateTo(
        target.clamp(0.0, _vCtrl.position.maxScrollExtent),
        duration: const Duration(milliseconds: 200),
        curve: Curves.easeOutCubic,
      );
    }
  }

  Future<void> _copyCode() async {
    if (!mounted) return;
    final privateScopeIsLive = widget.privateExportAlive;
    final route = privateScopeIsLive == null ? null : ModalRoute.of(context);
    bool isLive() => mounted &&
        (privateScopeIsLive == null ||
            (route?.isCurrent == true && privateScopeIsLive()));

    if (!isLive()) return;
    HapticFeedback.selectionClick();
    if (!isLive()) return;
    if (privateScopeIsLive == null) {
      // Ordinary viewers keep their immediate feedback.
      unawaited(Clipboard.setData(ClipboardData(text: widget.code)));
    } else {
      final attempt = ++_privateCopyAttempt;
      bool canReport() => attempt == _privateCopyAttempt && isLive();
      try {
        await Clipboard.setData(ClipboardData(text: widget.code));
      } catch (_) {
        if (canReport()) {
          _copyTimer?.cancel();
          if (_copiedFlash) setState(() => _copiedFlash = false);
          ref.read(appProvider.notifier).showToast('复制失败', tone: ToastTone.warn);
        }
        return;
      }
      // A submitted system write cannot be undone. Ignore only stale feedback.
      if (!canReport()) return;
    }

    ref.read(appProvider.notifier).showToast('已复制代码');
    _copyTimer?.cancel();
    setState(() => _copiedFlash = true);
    _copyTimer = Timer(const Duration(milliseconds: 1600), () {
      if (mounted) setState(() => _copiedFlash = false);
    });
  }

  Future<void> _exportCode() async {
    if (!mounted) return;
    final privateExportAlive = widget.privateExportAlive;
    final exportRoute = privateExportAlive == null ? null : ModalRoute.of(context);
    bool canExport() => privateExportAlive == null ||
        (mounted && exportRoute?.isCurrent == true && privateExportAlive());
    if (!canExport()) return;
    HapticFeedback.selectionClick();
    final ext = switch (widget.lang.trim().toLowerCase()) {
      'dart' => 'dart',
      'typescript' || 'ts' => 'ts',
      'tsx' => 'tsx',
      'javascript' || 'js' => 'js',
      'python' || 'py' => 'py',
      'json' => 'json',
      'yaml' || 'yml' => 'yaml',
      'bash' || 'sh' || 'zsh' => 'sh',
      'kotlin' || 'kt' => 'kt',
      'swift' => 'swift',
      'rust' || 'rs' => 'rs',
      'go' => 'go',
      'sql' => 'sql',
      'html' => 'html',
      'css' => 'css',
      'markdown' || 'md' => 'md',
      _ => 'txt',
    };
    final filename = 'grassbag-snippet.$ext';
    final ctrl = ref.read(appProvider.notifier);
    if (GrassBagNativeBridge.instance.hasNativeChannel) {
      final ok = await GrassBagNativeBridge.instance.shareTextFile(
        text: widget.code,
        filename: filename,
        mimeType: 'text/plain',
      );
      if (!ok && canExport()) {
        await GrassBagNativeBridge.instance.shareText(widget.code);
      }
    } else if (downloadWebBytes(
      filename,
      Uint8List.fromList(utf8.encode(widget.code)),
      mimeType: 'text/plain',
    )) {
      ctrl.showToast(kIsWeb ? '已下载 $filename' : '已保存至下载目录 · $filename');
    } else {
      await Clipboard.setData(ClipboardData(text: widget.code));
      if (canExport()) ctrl.showToast('已复制代码到剪贴板');
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final tier = ref.watch(appProvider.select((s) => s.glassTier));
    final matchBg = t.isDark ? const Color(0xCC9A6700) : const Color(0xFFFFE58F);
    final matchFg = t.isDark ? Colors.white : const Color(0xFF1F2937);
    final activeLine = _matches.isNotEmpty
        ? _matches[_activeMatch.clamp(0, _matches.length - 1)]
        : -1;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.only(bottom: 8),
          child: SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            physics: const BouncingScrollPhysics(),
            child: Row(
              children: [
                GrassBagSpringTap(
                  pressedScale: 0.94,
                  haptic: true,
                  onTap: () {
                    setState(() {
                      _showSearch = !_showSearch;
                      if (!_showSearch) {
                        _searchQuery = '';
                        _searchCtrl.clear();
                        _recomputeMatches();
                      }
                    });
                    if (_showSearch) {
                      WidgetsBinding.instance.addPostFrameCallback((_) {
                        if (mounted) _searchFocus.requestFocus();
                      });
                    }
                  },
                  child: GrassBagFresnelGlassSurface(
                    isPill: true,
                    innerWell: true,
                    interactive: true,
                    tintColor: _showSearch ? t.primarySoft : null,
                    padding: const EdgeInsets.symmetric(horizontal: 9.5, vertical: 5),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(
                          CupertinoIcons.search,
                          size: 12,
                          color: _showSearch ? (t.isDark ? t.primaryHi : t.primary) : t.text2,
                        ),
                        const SizedBox(width: 4),
                        Text(
                          '查找',
                          style: TextStyle(
                            fontSize: 11.4,
                            fontWeight: FontWeight.w600,
                            color: _showSearch ? (t.isDark ? t.primaryHi : t.primary) : t.text2,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
                const SizedBox(width: 6),
                GrassBagSpringTap(
                  pressedScale: 0.94,
                  haptic: true,
                  onTap: () => setState(() => _softWrap = !_softWrap),
                  child: GrassBagFresnelGlassSurface(
                    isPill: true,
                    innerWell: true,
                    interactive: true,
                    tintColor: _softWrap ? t.primarySoft : null,
                    padding: const EdgeInsets.symmetric(horizontal: 9.5, vertical: 5),
                    child: Text(
                      _softWrap ? '切换单行' : '自动换行',
                      style: TextStyle(
                        fontSize: 11.4,
                        fontWeight: FontWeight.w600,
                        color: _softWrap ? (t.isDark ? t.primaryHi : t.primary) : t.text2,
                      ),
                    ),
                  ),
                ),
                const SizedBox(width: 6),
                GrassBagFresnelGlassSurface(
                  isPill: true,
                  innerWell: true,
                  padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      GestureDetector(
                        behavior: HitTestBehavior.opaque,
                        onTap: _fontSize > 10.0
                            ? () {
                                HapticFeedback.selectionClick();
                                setState(() => _fontSize = (_fontSize - 1.0).clamp(10.0, 18.0));
                              }
                            : null,
                        child: Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 3),
                          child: Text(
                            'A-',
                            style: TextStyle(
                              fontSize: 11,
                              fontWeight: FontWeight.w700,
                              color: _fontSize > 10.0 ? t.text2 : t.text3.withValues(alpha: 0.4),
                            ),
                          ),
                        ),
                      ),
                      Text(
                        '${_fontSize.round()}',
                        style: TextStyle(
                          fontSize: 10.8,
                          fontWeight: FontWeight.w600,
                          fontFeatures: const [FontFeature.tabularFigures()],
                          color: t.text3,
                        ),
                      ),
                      GestureDetector(
                        behavior: HitTestBehavior.opaque,
                        onTap: _fontSize < 18.0
                            ? () {
                                HapticFeedback.selectionClick();
                                setState(() => _fontSize = (_fontSize + 1.0).clamp(10.0, 18.0));
                              }
                            : null,
                        child: Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 3),
                          child: Text(
                            'A+',
                            style: TextStyle(
                              fontSize: 11,
                              fontWeight: FontWeight.w700,
                              color: _fontSize < 18.0 ? t.text2 : t.text3.withValues(alpha: 0.4),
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
        if (_showSearch)
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: Row(
              children: [
                Expanded(
                  child: GrassBagTextField(
                    controller: _searchCtrl,
                    focusNode: _searchFocus,
                    placeholder: '在代码段中查找…',
                    insideGlass: true,
                    fontSize: 12.5,
                    padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 7.5),
                    onChanged: (v) {
                      setState(() {
                        _searchQuery = v;
                        _activeMatch = 0;
                        _recomputeMatches();
                      });
                      if (_matches.isNotEmpty) _jumpMatch(0);
                    },
                    onSubmitted: (_) => _jumpMatch(1),
                  ),
                ),
                const SizedBox(width: 6),
                Text(
                  _searchQuery.trim().isEmpty
                      ? ''
                      : (_matches.isEmpty
                          ? '0 匹配'
                          : '${_activeMatch + 1}/${_matches.length}'),
                  style: TextStyle(
                    fontSize: 11,
                    fontWeight: FontWeight.w600,
                    fontFeatures: const [FontFeature.tabularFigures()],
                    color: _matches.isEmpty && _searchQuery.trim().isNotEmpty ? t.warn : t.text3,
                  ),
                ),
                const SizedBox(width: 4),
                GrassBagSpringTap(
                  onTap: () => _jumpMatch(-1),
                  child: GrassBagFresnelGlassSurface(
                    isCircle: true,
                    innerWell: true,
                    width: 28,
                    height: 28,
                    alignment: Alignment.center,
                    child: Icon(CupertinoIcons.chevron_up, size: 12.5, color: t.text2),
                  ),
                ),
                const SizedBox(width: 4),
                GrassBagSpringTap(
                  onTap: () => _jumpMatch(1),
                  child: GrassBagFresnelGlassSurface(
                    isCircle: true,
                    innerWell: true,
                    width: 28,
                    height: 28,
                    alignment: Alignment.center,
                    child: Icon(CupertinoIcons.chevron_down, size: 12.5, color: t.text2),
                  ),
                ),
              ],
            ),
          ),
        Expanded(
          child: CustomPaint(
            foregroundPainter: tier == GrassBagGlassTier.solid
                ? null
                : GrassBagFresnelRimPainter(
                    isDark: t.isDark,
                    borderRadius: 16,
                    accent: t.isDark ? t.primaryHi : null,
                    innerWell: true,
                    frosted: tier == GrassBagGlassTier.frosted,
                    paintTopSheen: false,
                    strokeWidth: 0.8,
                  ),
            child: ClipRSuperellipse(
              borderRadius: BorderRadius.circular(16),
              child: Container(
                decoration: ShapeDecoration(
                  color: t.codeBg,
                  shape: RoundedSuperellipseBorder(
                    borderRadius: BorderRadius.circular(16),
                    side: tier == GrassBagGlassTier.solid
                        ? BorderSide(
                            color: t.isDark ? Colors.white.withValues(alpha: 0.11) : t.sep,
                            width: 0.7,
                          )
                        : BorderSide.none,
                  ),
                ),
                child: LayoutBuilder(
                  builder: (ctx, box) {
                    final scaler = MediaQuery.textScalerOf(ctx);
                    final lineExtent = math.max(18.0, scaler.scale(_fontSize) * 1.54).ceilToDouble();
                    final digits = math.max(2, _lines.length.toString().length);
                    final gutterW = (digits * scaler.scale(_fontSize * 0.62) + 16.0)
                        .ceilToDouble()
                        .clamp(32.0, 74.0);

                    Widget buildRow(int idx, {required bool wrap}) {
                      final hl = highlightCodeLineIncremental(
                        _lines[idx],
                        widget.lang,
                        isDark: t.isDark,
                        fontSize: _fontSize,
                        height: 1.52,
                        inBlockComment: idx < _blockStates.length ? _blockStates[idx] : false,
                        searchQuery: _searchQuery,
                        matchBg: matchBg,
                        matchFg: matchFg,
                      );
                      return Container(
                        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 0.5),
                        color: idx == activeLine
                            ? t.warn.withValues(alpha: t.isDark ? 0.22 : 0.16)
                            : null,
                        child: Row(
                          crossAxisAlignment:
                              wrap ? CrossAxisAlignment.start : CrossAxisAlignment.center,
                          children: [
                            SelectionContainer.disabled(
                              child: SizedBox(
                                width: gutterW,
                                child: Padding(
                                  padding: const EdgeInsets.only(right: 10),
                                  child: Text(
                                    '${idx + 1}',
                                    textAlign: TextAlign.right,
                                    style: TextStyle(
                                      fontFamily: 'monospace',
                                      fontSize: math.max(9.5, _fontSize - 1.5),
                                      height: 1.52,
                                      fontFeatures: const [FontFeature.tabularFigures()],
                                      color: t.text3.withValues(alpha: 0.54),
                                    ),
                                  ),
                                ),
                              ),
                            ),
                            Expanded(
                              child: Text.rich(
                                hl.span,
                                softWrap: wrap,
                                maxLines: wrap ? null : 1,
                                overflow: wrap ? TextOverflow.clip : TextOverflow.visible,
                              ),
                            ),
                          ],
                        ),
                      );
                    }

                    if (_softWrap) {
                      return SelectionArea(
                        contextMenuBuilder: buildGrassBagSelectableContextMenu,
                        child: MediaQuery.removePadding(
                          context: context,
                          removeTop: true,
                          removeBottom: true,
                          removeLeft: true,
                          removeRight: true,
                          child: Scrollbar(
                            controller: _vCtrl,
                            notificationPredicate: (n) => n.metrics.axis == Axis.vertical,
                            child: ListView.builder(
                              controller: _vCtrl,
                              padding: const EdgeInsets.symmetric(vertical: 8),
                              itemCount: _lines.length,
                              physics: const BouncingScrollPhysics(),
                              itemBuilder: (_, idx) => buildRow(idx, wrap: true),
                            ),
                          ),
                        ),
                      );
                    }

                    final availW = box.maxWidth.isFinite ? box.maxWidth : 320.0;
                    final scaledPx = (_maxLinePx * (scaler.scale(_fontSize) / 12.0)).clamp(200.0, 12000.0);
                    final contentW = math.max(availW, scaledPx + gutterW + 36.0);
                    return SelectionArea(
                      contextMenuBuilder: buildGrassBagSelectableContextMenu,
                      child: MediaQuery.removePadding(
                        context: context,
                        removeTop: true,
                        removeBottom: true,
                        removeLeft: true,
                        removeRight: true,
                        child: Scrollbar(
                          controller: _vCtrl,
                          notificationPredicate: (n) => n.metrics.axis == Axis.vertical,
                          child: Scrollbar(
                            controller: _hCtrl,
                            notificationPredicate: (n) => n.metrics.axis == Axis.horizontal,
                            child: SingleChildScrollView(
                              controller: _hCtrl,
                              scrollDirection: Axis.horizontal,
                              physics: const BouncingScrollPhysics(),
                              child: SizedBox(
                                width: contentW,
                                height: box.maxHeight,
                                child: ListView.builder(
                                  controller: _vCtrl,
                                  padding: const EdgeInsets.fromLTRB(0, 8, 0, 14),
                                  itemCount: _lines.length,
                                  itemExtent: lineExtent,
                                  physics: const BouncingScrollPhysics(),
                                  itemBuilder: (_, idx) => buildRow(idx, wrap: false),
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                    );
                  },
                ),
              ),
            ),
          ),
        ),
        const SizedBox(height: 10),
        Row(
          children: [
            Expanded(
              child: GrassBagSecondaryGlassButton(
                label: '分享 / 导出',
                icon: CupertinoIcons.share,
                height: 38,
                tier: tier,
                insideGlass: true,
                onTap: _exportCode,
              ),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: GrassBagPrimaryGlassButton(
                label: _copiedFlash ? '已复制' : '复制代码',
                icon: _copiedFlash ? CupertinoIcons.checkmark : CupertinoIcons.doc_on_doc,
                height: 38,
                tier: tier,
                insideGlass: true,
                onTap: _copyCode,
              ),
            ),
          ],
        ),
      ],
    );
  }
}

/// Zero-AnimationController quiet footer icon button (mounted 6x per completed turn).
/// Avoids allocating ~30 idle AnimationControllers per historical turn while providing
/// instant tactile press scale, Tooltip, 42x42 touch target, haptic feedback & semantics.
class _QuietReplyAction extends StatefulWidget {
  const _QuietReplyAction({
    super.key,
    required this.icon,
    required this.label,
    required this.onTap,
    this.iconWidget,
    this.showLabel = false,
    this.active = false,
    this.warnActive = false,
    this.enabled = true,
  });

  final IconData icon;
  final Widget? iconWidget;
  final String label;
  final VoidCallback onTap;
  final bool showLabel;
  final bool active;
  final bool warnActive;
  final bool enabled;

  @override
  State<_QuietReplyAction> createState() => _QuietReplyActionState();
}

class _QuietReplyActionState extends State<_QuietReplyAction> {
  bool _pressed = false;
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final activeFg = widget.warnActive ? t.warn : t.ok;
    final activeBg = widget.warnActive ? t.warnSoft : t.okSoft;
    final fg = !widget.enabled
        ? t.text3.withValues(alpha: 0.34)
        : (widget.active ? activeFg : (_hovered ? t.text2 : t.text3));
    final reduceMotion = GrassBagMotion.reduceMotion(context);
    final bgColor = widget.active && widget.enabled
        ? activeBg
        : (_pressed && widget.enabled
            ? t.fill2
            : (_hovered && widget.enabled
                ? t.fill1
                : (widget.showLabel && widget.enabled
                    ? t.fill1.withValues(alpha: t.fill1.a * 0.55)
                    : Colors.transparent)));
    return Tooltip(
      message: widget.label,
      excludeFromSemantics: true,
      child: Semantics(
        button: true,
        selected: widget.active,
        enabled: widget.enabled,
        label: widget.label,
        child: MouseRegion(
          cursor: widget.enabled ? SystemMouseCursors.click : SystemMouseCursors.basic,
          onEnter: (_) {
            if (!_hovered) setState(() => _hovered = true);
          },
          onExit: (_) {
            if (_hovered) setState(() => _hovered = false);
          },
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTapDown: widget.enabled ? (_) => setState(() => _pressed = true) : null,
            onTapUp: (_) {
              if (_pressed) setState(() => _pressed = false);
            },
            onTapCancel: () {
              if (_pressed) setState(() => _pressed = false);
            },
            onTap: widget.enabled
                ? () {
                    GrassBagHaptics.selection();
                    widget.onTap();
                  }
                : null,
            child: AnimatedScale(
              scale: (_pressed && widget.enabled && !reduceMotion) ? 0.91 : 1.0,
              duration: GrassBagMotion.duration(context, const Duration(milliseconds: 110)),
              curve: Curves.easeOutCubic,
              child: Container(
                constraints: const BoxConstraints(minWidth: 40, minHeight: 40),
                padding: EdgeInsets.symmetric(
                  horizontal: widget.showLabel ? 10.5 : 9.0,
                  vertical: 7.5,
                ),
                decoration: ShapeDecoration(
                  color: bgColor,
                  shape: StadiumBorder(
                    side: BorderSide(
                      color: widget.active && widget.enabled
                          ? activeFg.withValues(alpha: 0.28)
                          : (widget.showLabel && widget.enabled
                              ? t.sep.withValues(alpha: t.sep.a * 0.45)
                              : Colors.transparent),
                      width: 0.55,
                    ),
                  ),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    AnimatedScale(
                      scale: (widget.active && !reduceMotion) ? 1.08 : 1.0,
                      duration: GrassBagMotion.duration(context, const Duration(milliseconds: 160)),
                      curve: Curves.easeOutCubic,
                      child: widget.iconWidget ?? Icon(widget.icon, size: 14, color: fg),
                    ),
                    if (widget.showLabel) ...[
                      const SizedBox(width: 4),
                      Text(
                        widget.label,
                        style: TextStyle(
                          fontSize: 11.5,
                          fontWeight: FontWeight.w500,
                          color: fg,
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Horizontal code block scroller that ONLY renders left/right gradient fades when
/// horizontal overflow exists (`maxScrollExtent > 2`), prevents desktop Shift+Wheel
/// from simultaneously scrolling the outer chat list vertically via `pointerSignalResolver`.
class _HorizontalCodeScroller extends StatefulWidget {
  const _HorizontalCodeScroller({
    required this.controller,
    required this.fadeColor,
    required this.child,
    this.padding = const EdgeInsets.fromLTRB(12, 11, 12, 16),
  });

  final ScrollController controller;
  final Color fadeColor;
  final Widget child;
  final EdgeInsetsGeometry padding;

  @override
  State<_HorizontalCodeScroller> createState() => _HorizontalCodeScrollerState();
}

class _HorizontalCodeScrollerState extends State<_HorizontalCodeScroller> {
  final ValueNotifier<(bool, bool)> _fadeEdges = ValueNotifier<(bool, bool)>((false, false));

  void _syncFade(ScrollMetrics m) {
    final canLeft = m.maxScrollExtent > 2.0 && m.pixels > 2.0;
    final canRight = m.maxScrollExtent > 2.0 && m.pixels < m.maxScrollExtent - 2.0;
    if (_fadeEdges.value.$1 != canLeft || _fadeEdges.value.$2 != canRight) {
      _fadeEdges.value = (canLeft, canRight);
    }
  }

  @override
  void dispose() {
    _fadeEdges.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Stack(
      children: [
        Listener(
          onPointerSignal: (event) {
            if (event is PointerScrollEvent &&
                HardwareKeyboard.instance.isShiftPressed &&
                widget.controller.hasClients &&
                widget.controller.position.maxScrollExtent > 0) {
              GestureBinding.instance.pointerSignalResolver.register(event, (PointerSignalEvent resolved) {
                if (resolved is! PointerScrollEvent || !widget.controller.hasClients) return;
                final next = (widget.controller.offset + resolved.scrollDelta.dy)
                    .clamp(0.0, widget.controller.position.maxScrollExtent);
                widget.controller.jumpTo(next);
              });
            }
          },
          child: NotificationListener<ScrollMetricsNotification>(
            onNotification: (n) {
              _syncFade(n.metrics);
              return false;
            },
            child: NotificationListener<ScrollNotification>(
              onNotification: (n) {
                _syncFade(n.metrics);
                return false;
              },
              child: MediaQuery.removePadding(
                context: context,
                removeTop: true,
                removeBottom: true,
                removeLeft: true,
                removeRight: true,
                child: CupertinoScrollbar(
                  controller: widget.controller,
                  notificationPredicate: (n) => n.metrics.axis == Axis.horizontal,
                  thumbVisibility: false,
                  thickness: 3.0,
                  radius: const Radius.circular(2.0),
                  child: ScrollConfiguration(
                    behavior: ScrollConfiguration.of(context).copyWith(
                      scrollbars: false,
                      dragDevices: const {
                        PointerDeviceKind.touch,
                        PointerDeviceKind.trackpad,
                        PointerDeviceKind.stylus,
                      },
                    ),
                    child: SingleChildScrollView(
                      controller: widget.controller,
                      scrollDirection: Axis.horizontal,
                      physics: const BouncingScrollPhysics(),
                      padding: widget.padding,
                      child: widget.child,
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
        Positioned(
          top: 0,
          bottom: 0,
          left: 0,
          width: 16,
          child: IgnorePointer(
            child: ValueListenableBuilder<(bool, bool)>(
              valueListenable: _fadeEdges,
              builder: (ctx, edges, __) => AnimatedOpacity(
                opacity: edges.$1 ? 1.0 : 0.0,
                duration: GrassBagMotion.duration(ctx, const Duration(milliseconds: 160)),
                curve: Curves.easeOutCubic,
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    gradient: LinearGradient(
                      begin: Alignment.centerLeft,
                      end: Alignment.centerRight,
                      colors: [
                        widget.fadeColor.withValues(alpha: 0.90),
                        widget.fadeColor.withValues(alpha: 0.0),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
        Positioned(
          top: 0,
          bottom: 0,
          right: 0,
          width: 18,
          child: IgnorePointer(
            child: ValueListenableBuilder<(bool, bool)>(
              valueListenable: _fadeEdges,
              builder: (ctx, edges, __) => AnimatedOpacity(
                opacity: edges.$2 ? 1.0 : 0.0,
                duration: GrassBagMotion.duration(ctx, const Duration(milliseconds: 160)),
                curve: Curves.easeOutCubic,
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    gradient: LinearGradient(
                      begin: Alignment.centerLeft,
                      end: Alignment.centerRight,
                      colors: [
                        widget.fadeColor.withValues(alpha: 0.0),
                        widget.fadeColor.withValues(alpha: 0.90),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }
}

/// Interactive stalled-stream recovery row: live spinner while syncing + adjacent Stop shortcut.
class _StalledStreamActionRow extends StatefulWidget {
  const _StalledStreamActionRow({
    required this.onSync,
    required this.onStop,
  });

  final Future<void> Function() onSync;
  final VoidCallback onStop;

  @override
  State<_StalledStreamActionRow> createState() => _StalledStreamActionRowState();
}

class _StalledStreamActionRowState extends State<_StalledStreamActionRow> {
  bool _syncing = false;

  Future<void> _handleSync() async {
    if (_syncing) return;
    setState(() => _syncing = true);
    try {
      await widget.onSync();
    } finally {
      if (mounted) setState(() => _syncing = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    return Wrap(
      spacing: 8,
      runSpacing: 6,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        GrassBagSpringTap(
          key: const ValueKey('stalled-stream-sync-btn'),
          enabled: !_syncing,
          pressedScale: 0.95,
          haptic: true,
          onTap: () => unawaited(_handleSync()),
          child: GrassBagFresnelGlassSurface(
            isPill: true,
            innerWell: true,
            tintColor: t.warnSoft,
            padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 6.5),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (_syncing)
                  GrassBagActivityIndicator(radius: 6.5, color: t.warn)
                else
                  Icon(CupertinoIcons.arrow_2_circlepath, size: 12.5, color: t.warn),
                const SizedBox(width: 6),
                Text(
                  _syncing ? '正在同步状态…' : '响应较慢 · 点击同步状态',
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                    color: t.warn,
                  ),
                ),
              ],
            ),
          ),
        ),
        GrassBagSpringTap(
          key: const ValueKey('stalled-stream-stop-btn'),
          pressedScale: 0.95,
          haptic: true,
          onTap: widget.onStop,
          child: GrassBagFresnelGlassSurface(
            isPill: true,
            innerWell: true,
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6.5),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(CupertinoIcons.stop_circle, size: 12.5, color: t.text2),
                const SizedBox(width: 4),
                Text(
                  '停止',
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                    color: t.text2,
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

/// Quiet isolated live-streaming footer beneath active assistant prose: shows breathing status,
/// live `t/s` throughput, elapsed clock, and immediate 1-tap partial Copy without rebuilding prose!
class _LiveStreamFooterRow extends ConsumerWidget {
  const _LiveStreamFooterRow({
    required this.startedAtMs,
    required this.copied,
    required this.onCopy,
  });

  final int? startedAtMs;
  final bool copied;
  final VoidCallback onCopy;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final t = GrassBagTokens.of(context);
    final tpsRounded = ref.watch(
      appProvider.select(
        (s) => s.sessionTelemetry.liveTps != null && s.sessionTelemetry.liveTps! > 1.0
            ? s.sessionTelemetry.liveTps!.round()
            : null,
      ),
    );
    return Row(
      key: const ValueKey('live-stream-footer-row'),
      children: [
        SizedBox(
          width: 14,
          height: 14,
          child: Center(child: _BreathingStatusDot(color: t.primary)),
        ),
        const SizedBox(width: 6),
        Text(
          '正在生成',
          style: TextStyle(
            fontSize: 11.5,
            fontWeight: FontWeight.w600,
            color: t.text3,
          ),
        ),
        if (tpsRounded != null) ...[
          const SizedBox(width: 8),
          Text(
            '$tpsRounded t/s',
            style: TextStyle(
              fontSize: 11.5,
              fontWeight: FontWeight.w500,
              fontFeatures: const [FontFeature.tabularFigures()],
              color: t.text3,
            ),
          ),
        ],
        if (startedAtMs != null) ...[
          const SizedBox(width: 8),
          _LiveElapsedClock(startedAtMs: startedAtMs),
        ],
        const Spacer(),
        _QuietReplyAction(
          icon: copied ? CupertinoIcons.checkmark : CupertinoIcons.doc_on_doc,
          iconWidget: GrassBagCopyMorphIcon(
            copied: copied,
            color: t.text3,
            copiedColor: t.ok,
            size: 13.5,
          ),
          label: copied ? '已复制' : '复制当前内容',
          showLabel: copied,
          active: copied,
          onTap: onCopy,
        ),
      ],
    );
  }
}

/// Live & post-turn modified-file pill strip enriched with `+added / -removed` stats from
/// `state.workspaceDiffs` and a 1-tap `审阅全部` multi-file review CTA when >= 2 files changed.
class _ModifiedFilesWrapStrip extends ConsumerWidget {
  const _ModifiedFilesWrapStrip({
    required this.files,
    required this.allExpanded,
    required this.onExpandAll,
  });

  final List<String> files;
  final bool allExpanded;
  final VoidCallback onExpandAll;

  static String _norm(String p) => p.trim().replaceAll(r'\', '/').replaceFirst(RegExp(r'^\./+'), '');

  static WorkspaceDiffRecord? _matchDiff(List<WorkspaceDiffRecord> diffs, String path) {
    if (diffs.isEmpty) return null;
    final target = _norm(path);
    for (final d in diffs) {
      final dp = _norm(d.path);
      if (dp == target || dp.endsWith('/$target') || target.endsWith('/$dp')) {
        return d;
      }
    }
    return null;
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final t = GrassBagTokens.of(context);
    final diffs = ref.watch(appProvider.select((s) => s.workspaceDiffs));
    final baseCounts = <String, int>{};
    String baseOf(String p) =>
        p.contains('/') ? (p.split('/').where((s) => s.isNotEmpty).lastOrNull ?? p) : p;
    for (final p in files) {
      final b = baseOf(p);
      baseCounts[b] = (baseCounts[b] ?? 0) + 1;
    }
    String labelOf(String p) {
      final b = baseOf(p);
      if ((baseCounts[b] ?? 0) <= 1 || !p.contains('/')) return b;
      final segs = p.split('/').where((s) => s.isNotEmpty).toList();
      if (segs.length >= 2) {
        return '${segs[segs.length - 2]}/${segs.last}';
      }
      return b;
    }

    final shownFiles = allExpanded ? files : files.take(5);
    return Wrap(
      spacing: 6,
      runSpacing: 6,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(CupertinoIcons.pencil_outline, size: 12.5, color: t.text3),
            const SizedBox(width: 4),
            Text(
              '已修改 ${files.length} 个文件',
              style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w500, color: t.text3),
            ),
          ],
        ),
        for (final path in shownFiles)
          Builder(
            builder: (_) {
              final rec = _matchDiff(diffs, path);
              final added = rec?.added ?? 0;
              final removed = rec?.removed ?? 0;
              return GrassBagSpringTap(
                pressedScale: 0.95,
                enablePointerGlow: false,
                haptic: true,
                onTap: () => showDiffSheet(
                  context,
                  path,
                  record: rec,
                  scopedPaths: files.length >= 2 ? files : null,
                ),
                child: GrassBagFresnelGlassSurface(
                  borderRadius: 10,
                  innerWell: true,
                  interactive: true,
                  padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(CupertinoIcons.doc_text, size: 11.5, color: t.primary),
                      const SizedBox(width: 4),
                      ConstrainedBox(
                        constraints: const BoxConstraints(maxWidth: 158),
                        child: Text(
                          labelOf(path),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontFamily: 'monospace',
                            fontSize: 11,
                            fontWeight: FontWeight.w500,
                            color: t.text2,
                          ),
                        ),
                      ),
                      if (added > 0 || removed > 0) ...[
                        const SizedBox(width: 5),
                        if (added > 0)
                          Text(
                            '+$added',
                            style: TextStyle(
                              fontFamily: 'monospace',
                              fontSize: 10.2,
                              fontWeight: FontWeight.w600,
                              color: t.ok,
                            ),
                          ),
                        if (added > 0 && removed > 0) const SizedBox(width: 3),
                        if (removed > 0)
                          Text(
                            '-$removed',
                            style: TextStyle(
                              fontFamily: 'monospace',
                              fontSize: 10.2,
                              fontWeight: FontWeight.w600,
                              color: t.err,
                            ),
                          ),
                      ],
                    ],
                  ),
                ),
              );
            },
          ),
        if (files.length > 5 && !allExpanded)
          GrassBagSpringTap(
            pressedScale: 0.95,
            enablePointerGlow: false,
            haptic: true,
            onTap: onExpandAll,
            child: GrassBagFresnelGlassSurface(
              borderRadius: 10,
              innerWell: true,
              interactive: true,
              tintColor: t.primarySoft,
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
              child: Text(
                '+${files.length - 5} 更多',
                style: TextStyle(
                  fontSize: 11,
                  fontWeight: FontWeight.w600,
                  color: t.primary,
                ),
              ),
            ),
          ),
        if (files.length >= 2)
          GrassBagSpringTap(
            pressedScale: 0.95,
            enablePointerGlow: false,
            haptic: true,
            onTap: () => showDiffSheet(
              context,
              files.first,
              record: _matchDiff(diffs, files.first),
              scopedPaths: files,
            ),
            child: GrassBagFresnelGlassSurface(
              borderRadius: 10,
              innerWell: true,
              interactive: true,
              tintColor: t.primarySoft,
              padding: const EdgeInsets.symmetric(horizontal: 8.5, vertical: 4),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(CupertinoIcons.doc_on_doc, size: 11, color: t.primary),
                  const SizedBox(width: 4),
                  Text(
                    '审阅全部',
                    style: TextStyle(
                      fontSize: 11,
                      fontWeight: FontWeight.w600,
                      color: t.primary,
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

/// Compact 38x38 squircle thumbnail preview for image deliverables inside `_AssistantBody`.
class _WorkspaceImageMiniThumb extends ConsumerStatefulWidget {
  const _WorkspaceImageMiniThumb({required this.path, required this.owner});

  final String path;
  final _GeneratedThumbnailScope owner;

  @override
  ConsumerState<_WorkspaceImageMiniThumb> createState() => _WorkspaceImageMiniThumbState();
}

class _WorkspaceImageMiniThumbState extends ConsumerState<_WorkspaceImageMiniThumb> {
  Uint8List? _bytes;
  int _loadRevision = 0;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  @override
  void didUpdateWidget(covariant _WorkspaceImageMiniThumb oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.path != widget.path || oldWidget.owner != widget.owner) {
      _bytes = null;
      unawaited(_load());
    }
  }

  Future<void> _load() async {
    final revision = ++_loadRevision;
    final epoch = _attachmentLoadEpoch;
    final path = widget.path;
    final owner = widget.owner;
    final chat = owner.chat;
    bool stillOwned() {
      if (!mounted ||
          revision != _loadRevision ||
          epoch != _attachmentLoadEpoch ||
          widget.path != path ||
          widget.owner != owner) {
        return false;
      }
      try {
        return _generatedThumbnailScope(ref.read(appProvider)) == owner;
      } on StateError {
        return false;
      }
    }

    if (!stillOwned()) return;
    final controller = ref.read(appProvider.notifier);
    if (chat.temporary
        ? !_hasMaterializedSession(chat)
        : controller.isEphemeralSessionId(chat.session)) {
      return;
    }

    // Only ordinary thumbnails participate in the bounded shared bytes LRU.
    // Serialize the full scope so filenames and delimiter characters cannot collide.
    final cacheKey = chat.temporary
        ? null
        : 'ws-deliv:${jsonEncode([chat.host, chat.session, chat.generation, owner.workspace, path])}';
    if (cacheKey != null) {
      final hit = _getCachedAttachmentBytes(cacheKey);
      if (hit != null) {
        _bytes = hit;
        return;
      }
    }
    final bytes = await controller.readWorkspaceFileBytes(path);
    if (!stillOwned() || bytes == null || bytes.isEmpty ||
        (chat.temporary && bytes.lengthInBytes > temporaryAttachmentMaxInputBytes)) {
      return;
    }
    if (cacheKey != null) _putCachedAttachmentBytes(cacheKey, bytes);
    setState(() => _bytes = bytes);
  }

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final owner = widget.owner;
    final owned = ref.watch(
      appProvider.select((s) => _generatedThumbnailScope(s) == owner),
    );
    final placeholder = GrassBagSquircleIcon(
      icon: CupertinoIcons.photo_fill,
      color: t.ok,
      size: 38,
      iconSize: 18,
    );
    if (!owned) _bytes = null;
    final bytes = _bytes;
    if (bytes == null) return placeholder;
    return SizedBox(
      width: 38,
      height: 38,
      child: _wrapAttachmentThumbRim(
        context: context,
        t: t,
        borderRadius: 11,
        solidBorderWidth: 0.6,
        child: ClipRSuperellipse(
          borderRadius: BorderRadius.circular(11),
          child: owner.chat.temporary
              ? TemporaryAttachmentRaster(
                  owner: owner.chat,
                  bytes: bytes,
                  fallback: placeholder,
                  fit: BoxFit.cover,
                  maxEdge: 114,
                )
              : Image.memory(
                  bytes,
                  fit: BoxFit.cover,
                  cacheWidth: 114,
                  gaplessPlayback: true,
                ),
        ),
      ),
    );
  }
}
