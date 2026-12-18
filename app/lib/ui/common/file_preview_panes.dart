import 'dart:async';
import 'dart:collection';
import 'dart:math' as math;

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../services/native_bridge.dart';
import '../../theme/grassbag_glass.dart';
import '../../theme/grassbag_theme.dart';
import 'archive_preview_utils.dart';
import 'preview_highlight_utils.dart';

const int kDefaultPreviewImageMaxCacheWidth = 2048;
const int kZoomedPreviewImageMaxCacheWidth = 3072;
const int kMinPreviewImageCacheWidth = 64;

/// Computes a bounded GPU decode `cacheWidth` (in physical pixels) for
/// `Image.memory` previews so high-resolution bitmaps cannot trigger OOM.
///
/// Always returns a safe positive integer clamped to `[minPixels, maxPixels]`,
/// safely handling `<= 0`, `NaN`, and `Infinity` inputs.
int computePreviewImageCacheWidth(
  double logicalWidth,
  double devicePixelRatio, {
  int maxPixels = kDefaultPreviewImageMaxCacheWidth,
  int minPixels = kMinPreviewImageCacheWidth,
}) {
  final safeMax = maxPixels > 0 ? maxPixels : kDefaultPreviewImageMaxCacheWidth;
  final safeMin = minPixels > 0 ? math.min(minPixels, safeMax) : 1;

  if (logicalWidth == double.infinity) {
    return safeMax;
  }
  if (!logicalWidth.isFinite || logicalWidth <= 0) {
    return math.min(1024, safeMax).clamp(safeMin, safeMax);
  }

  if (devicePixelRatio == double.infinity) {
    return safeMax;
  }
  final safeDpr =
      (!devicePixelRatio.isFinite || devicePixelRatio <= 0) ? 1.0 : devicePixelRatio;

  final rawPixels = logicalWidth * safeDpr;
  if (!rawPixels.isFinite || rawPixels <= 0) {
    return math.min(1024, safeMax).clamp(safeMin, safeMax);
  }
  if (rawPixels >= safeMax) {
    return safeMax;
  }
  return rawPixels.round().clamp(safeMin, safeMax);
}

// ═══════════════════════════════════════════════════════════════════════════
// 1. Archive Browser Pane (ZIP / TAR / TAR.GZ / GZIP)
// ═══════════════════════════════════════════════════════════════════════════

class ArchiveBrowserPreviewPane extends StatefulWidget {
  const ArchiveBrowserPreviewPane({
    super.key,
    required this.listing,
    required this.archiveName,
    required this.onExtractEntry,
    required this.onOpenExtracted,
    required this.onShare,
  });

  final ArchiveListing listing;
  final String archiveName;
  final Future<Uint8List?> Function(ArchiveEntry entry) onExtractEntry;
  final void Function(ArchiveEntry entry, Uint8List bytes) onOpenExtracted;
  final VoidCallback onShare;

  @override
  State<ArchiveBrowserPreviewPane> createState() => _ArchiveBrowserPreviewPaneState();
}

class _ArchiveBrowserPreviewPaneState extends State<ArchiveBrowserPreviewPane> {
  final TextEditingController _filterCtrl = TextEditingController();
  String _currentDir = '';
  String _query = '';
  String? _extractingPath;
  String? _extractError;
  int _loadSeq = 0;

  @override
  void didUpdateWidget(covariant ArchiveBrowserPreviewPane oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.listing, widget.listing) ||
        oldWidget.archiveName != widget.archiveName) {
      _loadSeq++;
      _currentDir = '';
      _query = '';
      _filterCtrl.clear();
      _extractingPath = null;
      _extractError = null;
    }
  }

  @override
  void dispose() {
    _loadSeq++;
    _filterCtrl.dispose();
    super.dispose();
  }

  Future<void> _openEntry(ArchiveEntry entry) async {
    if (entry.isDir) {
      HapticFeedback.selectionClick();
      setState(() {
        _currentDir = entry.path;
        _extractError = null;
      });
      return;
    }
    if (entry.encrypted) {
      setState(() => _extractError = '「${entry.name}」为加密条目，暂不支持在线解压预览');
      return;
    }
    if (_extractingPath != null) return;
    final seq = ++_loadSeq;
    HapticFeedback.selectionClick();
    setState(() {
      _extractingPath = entry.path;
      _extractError = null;
    });
    try {
      final bytes = await widget.onExtractEntry(entry);
      if (!mounted || seq != _loadSeq) return;
      setState(() => _extractingPath = null);
      if (bytes == null) {
        setState(() => _extractError = '无法解压「${entry.name}」（可能超过 8 MB 预览上限或压缩算法不受支持）');
        return;
      }
      widget.onOpenExtracted(entry, bytes);
    } catch (e) {
      if (!mounted || seq != _loadSeq) return;
      setState(() {
        _extractingPath = null;
        _extractError = '解压失败：$e';
      });
    }
  }

  /// Synthesizes immediate child folders & files for `_currentDir` even if the
  /// archive omitted explicit directory entries.
  ({List<({String path, String name, int fileCount})> dirs, List<ArchiveEntry> files})
      _buildCurrentDirItems() {
    final prefix = _currentDir.isEmpty ? '' : '$_currentDir/';
    final dirCounts = <String, int>{};
    final files = <ArchiveEntry>[];

    for (final entry in widget.listing.entries) {
      if (prefix.isNotEmpty && !entry.path.startsWith(prefix)) continue;
      final rel = prefix.isEmpty ? entry.path : entry.path.substring(prefix.length);
      if (rel.isEmpty) continue;
      final slash = rel.indexOf('/');
      if (slash >= 0) {
        final subName = rel.substring(0, slash);
        final subPath = prefix.isEmpty ? subName : '$prefix$subName';
        dirCounts[subPath] = (dirCounts[subPath] ?? 0) + (entry.isDir ? 0 : 1);
      } else if (entry.isDir) {
        dirCounts.putIfAbsent(entry.path, () => 0);
      } else {
        files.add(entry);
      }
    }

    final dirs = dirCounts.entries
        .map((e) => (
              path: e.key,
              name: e.key.split('/').last,
              fileCount: e.value,
            ))
        .toList()
      ..sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));
    files.sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));
    return (dirs: dirs, files: files);
  }

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final tier = resolveAmbientGlassTier(context);
    final listing = widget.listing;

    if (!listing.isSupported || (listing.entries.isEmpty && listing.unsupportedReason != null)) {
      final sizeDesc = formatPreviewBytes(listing.archiveBytes);
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(20),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(CupertinoIcons.archivebox, size: 38, color: t.warn),
              const SizedBox(height: 10),
              Text(
                '${listing.formatLabel} 压缩包',
                style: TextStyle(fontSize: 14.5, fontWeight: FontWeight.w600, color: t.text),
              ),
              if (sizeDesc.isNotEmpty) ...[
                const SizedBox(height: 4),
                Text(sizeDesc, style: TextStyle(fontSize: 12, color: t.text2)),
              ],
              const SizedBox(height: 8),
              Text(
                listing.unsupportedReason ?? '暂不支持在线浏览该压缩包格式，可导出使用系统工具打开',
                textAlign: TextAlign.center,
                style: TextStyle(fontSize: 12.2, height: 1.45, color: t.text3),
              ),
              const SizedBox(height: 14),
              GrassBagPrimaryGlassButton(
                label: '导出 / 用其他应用打开',
                icon: CupertinoIcons.share,
                height: 38,
                tier: tier,
                onTap: widget.onShare,
              ),
            ],
          ),
        ),
      );
    }

    final fileCount = listing.entries.where((e) => !e.isDir).length;
    final totalSizeStr = formatPreviewBytes(listing.totalSize);
    final archiveSizeStr = formatPreviewBytes(listing.archiveBytes);
    final ratioText = (listing.totalSize > 0 && listing.archiveBytes > 0 && listing.archiveBytes < listing.totalSize)
        ? '节省 ${((1 - listing.archiveBytes / listing.totalSize) * 100).round()}%'
        : '';

    final q = _query.trim().toLowerCase();
    final isSearching = q.isNotEmpty;
    final matchedFiles = isSearching
        ? listing.entries
            .where((e) => !e.isDir && e.path.toLowerCase().contains(q))
            .toList(growable: false)
        : const <ArchiveEntry>[];
    final dirView = isSearching ? null : _buildCurrentDirItems();
    final crumbs = _currentDir.isEmpty ? const <String>[] : _currentDir.split('/');

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // ── Summary stats & search bar ────────────────────────────────────────
        Padding(
          padding: const EdgeInsets.fromLTRB(10, 10, 10, 6),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3.5),
                    decoration: BoxDecoration(
                      color: t.warn.withValues(alpha: t.isDark ? 0.22 : 0.14),
                      borderRadius: BorderRadius.circular(99),
                    ),
                    child: Text(
                      listing.formatLabel,
                      style: TextStyle(
                        fontSize: 10.8,
                        fontWeight: FontWeight.w700,
                        color: t.warn,
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      [
                        '$fileCount 个文件${listing.truncated ? '+' : ''}',
                        if (totalSizeStr.isNotEmpty) '解压约 $totalSizeStr',
                        if (archiveSizeStr.isNotEmpty) '包体 $archiveSizeStr',
                        if (ratioText.isNotEmpty) ratioText,
                      ].join(' · '),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 11.4,
                        fontWeight: FontWeight.w500,
                        color: t.text2,
                      ),
                    ),
                  ),
                ],
              ),
              if (listing.format == 'gzip' && listing.entries.length == 1) ...[
                const SizedBox(height: 8),
                GrassBagPrimaryGlassButton(
                  label: _extractingPath != null
                      ? '正在解压预览…'
                      : '解压并预览 ${listing.entries.first.name}',
                  icon: CupertinoIcons.doc_text_viewfinder,
                  height: 36,
                  tier: tier,
                  enabled: _extractingPath == null,
                  onTap: () => unawaited(_openEntry(listing.entries.first)),
                ),
              ],
              if (fileCount > 3) ...[
                const SizedBox(height: 8),
                GrassBagTextField(
                  controller: _filterCtrl,
                  placeholder: '在压缩包内搜索文件名或路径…',
                  insideGlass: true,
                  fontSize: 12.2,
                  padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
                  prefix: Padding(
                    padding: const EdgeInsets.only(left: 2, right: 6),
                    child: Icon(CupertinoIcons.search, size: 13, color: t.text3),
                  ),
                  suffix: _query.isEmpty
                      ? null
                      : GrassBagSpringTap(
                          onTap: () {
                            _filterCtrl.clear();
                            setState(() => _query = '');
                          },
                          child: Padding(
                            padding: const EdgeInsets.symmetric(horizontal: 6),
                            child: Icon(CupertinoIcons.xmark_circle_fill, size: 14, color: t.text3),
                          ),
                        ),
                  onChanged: (v) => setState(() => _query = v),
                ),
              ],
              if (!isSearching && crumbs.isNotEmpty) ...[
                const SizedBox(height: 7),
                SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  physics: const BouncingScrollPhysics(),
                  child: Row(
                    children: [
                      _BreadcrumbChip(
                        label: '根目录',
                        active: false,
                        onTap: () => setState(() => _currentDir = ''),
                      ),
                      for (var i = 0; i < crumbs.length; i++) ...[
                        Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 3),
                          child: Icon(CupertinoIcons.chevron_right, size: 11, color: t.text3),
                        ),
                        _BreadcrumbChip(
                          label: crumbs[i],
                          active: i == crumbs.length - 1,
                          onTap: i == crumbs.length - 1
                              ? null
                              : () => setState(
                                    () => _currentDir = crumbs.sublist(0, i + 1).join('/'),
                                  ),
                        ),
                      ],
                    ],
                  ),
                ),
              ],
              if (_extractError != null) ...[
                const SizedBox(height: 7),
                GrassBagStatusBanner(
                  tone: GrassBagBannerTone.warn,
                  message: _extractError!,
                  borderRadius: 10,
                  padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                ),
              ],
            ],
          ),
        ),
        Divider(height: 0.7, thickness: 0.7, color: t.sep),

        // ── Entry list ────────────────────────────────────────────────────────
        Expanded(
          child: isSearching
              ? (matchedFiles.isEmpty
                  ? Center(
                      child: Text(
                        '未找到匹配「$_query」的文件',
                        style: TextStyle(fontSize: 12.5, color: t.text3),
                      ),
                    )
                  : ListView.separated(
                      padding: const EdgeInsets.symmetric(vertical: 4),
                      physics: const BouncingScrollPhysics(),
                      itemCount: matchedFiles.length,
                      separatorBuilder: (_, __) => Divider(
                        height: 0.6,
                        indent: 48,
                        color: t.sep.withValues(alpha: 0.6),
                      ),
                      itemBuilder: (_, idx) {
                        final entry = matchedFiles[idx];
                        return _ArchiveEntryRow(
                          icon: previewFileIcon(entry.path),
                          iconColor: t.primary,
                          title: entry.name,
                          subtitle: entry.path,
                          trailingLabel: entry.encrypted ? '加密' : formatPreviewBytes(entry.size),
                          loading: _extractingPath == entry.path,
                          locked: entry.encrypted,
                          onTap: () => unawaited(_openEntry(entry)),
                        );
                      },
                    ))
              : (dirView!.dirs.isEmpty && dirView.files.isEmpty)
                  ? Center(
                      child: Text(
                        '空目录',
                        style: TextStyle(fontSize: 12.5, color: t.text3),
                      ),
                    )
                  : ListView.separated(
                      padding: const EdgeInsets.symmetric(vertical: 4),
                      physics: const BouncingScrollPhysics(),
                      itemCount: dirView.dirs.length + dirView.files.length,
                      separatorBuilder: (_, __) => Divider(
                        height: 0.6,
                        indent: 48,
                        color: t.sep.withValues(alpha: 0.6),
                      ),
                      itemBuilder: (_, idx) {
                        if (idx < dirView.dirs.length) {
                          final d = dirView.dirs[idx];
                          return _ArchiveEntryRow(
                            icon: CupertinoIcons.folder_fill,
                            iconColor: t.warn,
                            title: '${d.name}/',
                            subtitle: d.fileCount > 0 ? '${d.fileCount} 项' : '文件夹',
                            trailingLabel: '',
                            showChevron: true,
                            onTap: () => setState(() {
                              _currentDir = d.path;
                              _extractError = null;
                            }),
                          );
                        }
                        final entry = dirView.files[idx - dirView.dirs.length];
                        final kind = classifyPreviewFile(entry.path);
                        final iconColor = switch (kind) {
                          PreviewFileKind.rasterImage || PreviewFileKind.svg => t.ok,
                          PreviewFileKind.markdown || PreviewFileKind.html => t.primary,
                          PreviewFileKind.archive => t.warn,
                          PreviewFileKind.office || PreviewFileKind.pdf => t.err,
                          _ => t.text2,
                        };
                        return _ArchiveEntryRow(
                          icon: previewFileIcon(entry.path),
                          iconColor: iconColor,
                          title: entry.name,
                          subtitle: entry.compressedSize > 0 && entry.compressedSize < entry.size
                              ? '压缩后 ${formatPreviewBytes(entry.compressedSize)}'
                              : '',
                          trailingLabel: entry.encrypted ? '加密' : formatPreviewBytes(entry.size),
                          loading: _extractingPath == entry.path,
                          locked: entry.encrypted,
                          onTap: () => unawaited(_openEntry(entry)),
                        );
                      },
                    ),
        ),
      ],
    );
  }
}

class _BreadcrumbChip extends StatelessWidget {
  const _BreadcrumbChip({
    required this.label,
    required this.active,
    this.onTap,
  });

  final String label;
  final bool active;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final chip = Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3.5),
      decoration: BoxDecoration(
        color: active ? t.primarySoft.withValues(alpha: 0.7) : t.fill2,
        borderRadius: BorderRadius.circular(8),
      ),
      child: Text(
        label,
        style: TextStyle(
          fontSize: 11.4,
          fontWeight: active ? FontWeight.w700 : FontWeight.w500,
          color: active ? (t.isDark ? t.primaryHi : t.primary) : t.text2,
        ),
      ),
    );
    if (onTap == null) return chip;
    return GrassBagSpringTap(
      onTap: onTap!,
      pressedScale: 0.94,
      enablePointerGlow: false,
      child: chip,
    );
  }
}

class _ArchiveEntryRow extends StatelessWidget {
  const _ArchiveEntryRow({
    required this.icon,
    required this.iconColor,
    required this.title,
    required this.subtitle,
    required this.trailingLabel,
    required this.onTap,
    this.showChevron = false,
    this.loading = false,
    this.locked = false,
  });

  final IconData icon;
  final Color iconColor;
  final String title;
  final String subtitle;
  final String trailingLabel;
  final VoidCallback onTap;
  final bool showChevron;
  final bool loading;
  final bool locked;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    return InkWell(
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
        child: Row(
          children: [
            Container(
              width: 28,
              height: 28,
              alignment: Alignment.center,
              decoration: BoxDecoration(
                color: iconColor.withValues(alpha: t.isDark ? 0.18 : 0.11),
                borderRadius: BorderRadius.circular(8),
              ),
              child: Icon(icon, size: 15, color: iconColor),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w500,
                      color: t.text,
                    ),
                  ),
                  if (subtitle.isNotEmpty)
                    Text(
                      subtitle,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 11, color: t.text3),
                    ),
                ],
              ),
            ),
            const SizedBox(width: 8),
            if (loading)
              GrassBagActivityIndicator(radius: 7.5, color: t.primary)
            else if (locked)
              Icon(CupertinoIcons.lock_fill, size: 13, color: t.warn)
            else if (trailingLabel.isNotEmpty)
              Text(
                trailingLabel,
                style: TextStyle(
                  fontSize: 11.2,
                  fontFeatures: const [FontFeature.tabularFigures()],
                  color: t.text3,
                ),
              ),
            if (showChevron) ...[
              const SizedBox(width: 4),
              Icon(CupertinoIcons.chevron_right, size: 13, color: t.text3),
            ],
          ],
        ),
      ),
    );
  }
}

// ═══════════════════════════════════════════════════════════════════════════
// 2. Native Android PdfRenderer In-App PDF Viewer Pane
// ═══════════════════════════════════════════════════════════════════════════

class NativePdfPreviewPane extends StatefulWidget {
  const NativePdfPreviewPane({
    super.key,
    required this.pdfBytes,
    required this.filename,
    this.estimatedPageCount,
    required this.onSharePdf,
  });

  final Uint8List pdfBytes;
  final String filename;
  final int? estimatedPageCount;
  final VoidCallback onSharePdf;

  @override
  State<NativePdfPreviewPane> createState() => _NativePdfPreviewPaneState();
}

class _NativePdfPreviewPaneState extends State<NativePdfPreviewPane> {
  String? _handleId;
  int _pageCount = 0;
  int _loadSeq = 0;
  bool _opening = false;
  bool _nativeFailed = false;
  final LinkedHashMap<int, Uint8List> _pageCache = LinkedHashMap<int, Uint8List>();
  final Set<int> _inFlight = <int>{};
  final Set<int> _failedPages = <int>{};
  final TransformationController _transformCtrl = TransformationController();
  bool _isZoomed = false;
  static const int _maxCachedPages = 8;

  void _onTransformChanged() {
    final zoomed = _transformCtrl.value.getMaxScaleOnAxis() > 1.05;
    if (zoomed != _isZoomed && mounted) {
      setState(() => _isZoomed = zoomed);
    }
  }

  @override
  void initState() {
    super.initState();
    _transformCtrl.addListener(_onTransformChanged);
    if (GrassBagNativeBridge.instance.hasNativeChannel && widget.pdfBytes.isNotEmpty) {
      unawaited(_openNative());
    } else {
      _nativeFailed = true;
    }
  }

  @override
  void didUpdateWidget(covariant NativePdfPreviewPane oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.pdfBytes, widget.pdfBytes)) {
      _loadSeq++;
      final oldHandle = _handleId;
      _handleId = null;
      _pageCount = 0;
      _pageCache.clear();
      _inFlight.clear();
      _failedPages.clear();
      _isZoomed = false;
      _transformCtrl.value = Matrix4.identity();
      if (oldHandle != null) {
        unawaited(GrassBagNativeBridge.instance.closeNativePdf(oldHandle));
      }
      if (GrassBagNativeBridge.instance.hasNativeChannel && widget.pdfBytes.isNotEmpty) {
        unawaited(_openNative());
      } else {
        setState(() {
          _opening = false;
          _nativeFailed = true;
        });
      }
    }
  }

  @override
  void dispose() {
    _loadSeq++;
    _transformCtrl.removeListener(_onTransformChanged);
    _transformCtrl.dispose();
    _pageCache.clear();
    _inFlight.clear();
    _failedPages.clear();
    final hid = _handleId;
    _handleId = null;
    if (hid != null) {
      unawaited(GrassBagNativeBridge.instance.closeNativePdf(hid));
    }
    super.dispose();
  }

  Future<void> _openNative() async {
    final seq = ++_loadSeq;
    setState(() {
      _opening = true;
      _nativeFailed = false;
    });
    final res = await GrassBagNativeBridge.instance.openNativePdf(widget.pdfBytes);
    final docId = res.docId;
    if (!mounted || seq != _loadSeq) {
      if (docId != null && docId.isNotEmpty) {
        unawaited(GrassBagNativeBridge.instance.closeNativePdf(docId));
      }
      return;
    }
    if (!res.ok || docId == null || docId.isEmpty || res.pageCount <= 0) {
      setState(() {
        _opening = false;
        _nativeFailed = true;
      });
      return;
    }
    setState(() {
      _opening = false;
      _handleId = docId;
      _pageCount = res.pageCount;
    });
  }

  Future<void> _ensurePageRendered(int pageIndex, int targetWidthPx, {bool forceRetry = false}) async {
    final seq = _loadSeq;
    final hid = _handleId;
    if (hid == null || _pageCache.containsKey(pageIndex) || _inFlight.contains(pageIndex)) {
      return;
    }
    if (!forceRetry && _failedPages.contains(pageIndex)) return;
    _failedPages.remove(pageIndex);
    _inFlight.add(pageIndex);
    try {
      final png = await GrassBagNativeBridge.instance.renderNativePdfPage(
        docId: hid,
        pageIndex: pageIndex,
        widthPx: targetWidthPx,
      );
      if (!mounted || seq != _loadSeq || hid != _handleId) return;
      if (png == null || png.isEmpty) {
        setState(() => _failedPages.add(pageIndex));
        return;
      }
      _pageCache.remove(pageIndex);
      _pageCache[pageIndex] = png;
      while (_pageCache.length > _maxCachedPages) {
        _pageCache.remove(_pageCache.keys.first);
      }
      setState(() {});
    } catch (_) {
      if (mounted && seq == _loadSeq && hid == _handleId) {
        setState(() => _failedPages.add(pageIndex));
      }
    } finally {
      if (seq == _loadSeq) {
        _inFlight.remove(pageIndex);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final tier = resolveAmbientGlassTier(context);

    if (_opening) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            GrassBagActivityIndicator(radius: 10, color: t.primary),
            const SizedBox(height: 10),
            Text('正在渲染 PDF 页面…', style: TextStyle(fontSize: 12.5, color: t.text3)),
          ],
        ),
      );
    }

    if (_nativeFailed || _handleId == null || _pageCount <= 0) {
      final pages = widget.estimatedPageCount;
      final sizeDesc = formatPreviewBytes(widget.pdfBytes.length);
      final meta = [
        if (pages != null && pages > 0) '约 $pages 页',
        if (sizeDesc.isNotEmpty) sizeDesc,
      ].join(' · ');
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(20),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(CupertinoIcons.doc_richtext, size: 40, color: t.primary),
              const SizedBox(height: 10),
              Text(
                'PDF 文档已就绪',
                style: TextStyle(fontSize: 14.5, fontWeight: FontWeight.w600, color: t.text),
              ),
              if (meta.isNotEmpty) ...[
                const SizedBox(height: 4),
                Text(meta, style: TextStyle(fontSize: 12, color: t.text2)),
              ],
              const SizedBox(height: 14),
              GrassBagPrimaryGlassButton(
                label: '用系统阅读器打开 / 分享 PDF',
                icon: CupertinoIcons.doc_text_viewfinder,
                height: 40,
                tier: tier,
                onTap: widget.onSharePdf,
              ),
            ],
          ),
        ),
      );
    }

    return LayoutBuilder(
      builder: (ctx, box) {
        final rawDpr = MediaQuery.devicePixelRatioOf(ctx);
        final dpr = rawDpr.clamp(1.0, 2.5);
        final logicalWidth = box.maxWidth.isFinite ? box.maxWidth : 360.0;
        final widthPx = (logicalWidth * dpr).round().clamp(720, 1800);
        final pageCacheWidth = computePreviewImageCacheWidth(
          logicalWidth,
          rawDpr,
          maxPixels: _isZoomed
              ? kZoomedPreviewImageMaxCacheWidth
              : kDefaultPreviewImageMaxCacheWidth,
        );
        final placeholderH = (((box.maxWidth.isFinite ? box.maxWidth : 340.0) - 20.0) * 1.35)
            .clamp(260.0, 520.0);
        return Stack(
          fit: StackFit.expand,
          children: [
            InteractiveViewer(
              transformationController: _transformCtrl,
              minScale: 1.0,
              maxScale: 3.5,
              child: ListView.separated(
                padding: const EdgeInsets.fromLTRB(10, 10, 10, 52),
                physics: _isZoomed
                    ? const NeverScrollableScrollPhysics()
                    : const BouncingScrollPhysics(),
                itemCount: _pageCount,
                separatorBuilder: (_, __) => const SizedBox(height: 10),
                itemBuilder: (_, idx) {
                  final bytes = _pageCache[idx];
                  if (bytes != null) {
                    // Refresh true LRU recency on hit!
                    _pageCache.remove(idx);
                    _pageCache[idx] = bytes;
                  }
                  final failed = _failedPages.contains(idx);
                  if (bytes == null && !failed) {
                    WidgetsBinding.instance.addPostFrameCallback((_) {
                      if (mounted) unawaited(_ensurePageRendered(idx, widthPx));
                    });
                  }
                  return Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      ClipRRect(
                        borderRadius: BorderRadius.circular(10),
                        child: Container(
                          color: Colors.white,
                          constraints: bytes == null
                              ? BoxConstraints(minHeight: placeholderH)
                              : null,
                          child: bytes != null
                              ? Image.memory(
                                  bytes,
                                  fit: BoxFit.fitWidth,
                                  cacheWidth: pageCacheWidth,
                                  filterQuality: FilterQuality.medium,
                                  gaplessPlayback: true,
                                )
                              : (failed
                                  ? Center(
                                      child: GestureDetector(
                                        behavior: HitTestBehavior.opaque,
                                        onTap: () => unawaited(
                                          _ensurePageRendered(idx, widthPx, forceRetry: true),
                                        ),
                                        child: Padding(
                                          padding: const EdgeInsets.symmetric(
                                            horizontal: 16,
                                            vertical: 48,
                                          ),
                                          child: Column(
                                            mainAxisSize: MainAxisSize.min,
                                            children: [
                                              Icon(
                                                CupertinoIcons.exclamationmark_triangle,
                                                size: 22,
                                                color: t.warn,
                                              ),
                                              const SizedBox(height: 8),
                                              Text(
                                                '第 ${idx + 1} 页渲染失败 · 点击重试',
                                                style: TextStyle(
                                                  fontSize: 12,
                                                  fontWeight: FontWeight.w600,
                                                  color: t.primary,
                                                ),
                                              ),
                                            ],
                                          ),
                                        ),
                                      ),
                                    )
                                  : Center(
                                      child: Padding(
                                        padding: const EdgeInsets.symmetric(vertical: 84),
                                        child: GrassBagActivityIndicator(
                                          radius: 9,
                                          color: t.primary,
                                        ),
                                      ),
                                    )),
                        ),
                      ),
                      const SizedBox(height: 4),
                      Center(
                        child: Text(
                          '第 ${idx + 1} / $_pageCount 页',
                          style: TextStyle(
                            fontSize: 10.8,
                            fontFeatures: const [FontFeature.tabularFigures()],
                            color: t.text3,
                          ),
                        ),
                      ),
                    ],
                  );
                },
              ),
            ),
            Positioned(
              right: 10,
              bottom: 10,
              child: GrassBagGlassPillButton(
                tier: tier,
                height: 30,
                padding: const EdgeInsets.symmetric(horizontal: 10),
                tintColor: Colors.black.withValues(alpha: 0.56),
                onTap: widget.onSharePdf,
                child: const Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(CupertinoIcons.share, size: 12, color: Colors.white),
                    SizedBox(width: 5),
                    Text(
                      '系统阅读器',
                      style: TextStyle(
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
      },
    );
  }
}

// ═══════════════════════════════════════════════════════════════════════════
// 3. Native Office Preview Panes (XLSX Multi-Sheet / PPTX Slides)
// ═══════════════════════════════════════════════════════════════════════════

class XlsxWorkbookPreviewPane extends StatefulWidget {
  const XlsxWorkbookPreviewPane({
    super.key,
    required this.sheets,
    required this.tableBuilder,
    this.onQuoteSelectedText,
  });

  final List<XlsxSheetData> sheets;
  final Widget Function(List<List<String>> rows) tableBuilder;
  final ValueChanged<String>? onQuoteSelectedText;

  @override
  State<XlsxWorkbookPreviewPane> createState() => _XlsxWorkbookPreviewPaneState();
}

class _XlsxWorkbookPreviewPaneState extends State<XlsxWorkbookPreviewPane> {
  int _activeIndex = 0;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    if (widget.sheets.isEmpty) {
      return Center(
        child: Text('工作簿为空', style: TextStyle(fontSize: 12.5, color: t.text3)),
      );
    }
    final idx = _activeIndex.clamp(0, widget.sheets.length - 1);
    final sheet = widget.sheets[idx];
    final colCount = sheet.rows.fold<int>(0, (mx, r) => math.max(mx, r.length));

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(10, 8, 10, 6),
          child: SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            physics: const BouncingScrollPhysics(),
            child: Row(
              children: [
                for (var i = 0; i < widget.sheets.length; i++) ...[
                  if (i > 0) const SizedBox(width: 6),
                  GrassBagSpringTap(
                    onTap: () {
                      HapticFeedback.selectionClick();
                      setState(() => _activeIndex = i);
                    },
                    pressedScale: 0.94,
                    enablePointerGlow: false,
                    child: Container(
                      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                      decoration: BoxDecoration(
                        color: i == idx ? t.primarySoft : t.fill2,
                        borderRadius: BorderRadius.circular(99),
                        border: Border.all(
                          color: i == idx ? t.primary.withValues(alpha: 0.4) : t.sep,
                          width: 0.7,
                        ),
                      ),
                      child: Text(
                        widget.sheets[i].name,
                        style: TextStyle(
                          fontSize: 11.5,
                          fontWeight: i == idx ? FontWeight.w700 : FontWeight.w500,
                          color: i == idx ? (t.isDark ? t.primaryHi : t.primary) : t.text2,
                        ),
                      ),
                    ),
                  ),
                ],
                const SizedBox(width: 10),
                Text(
                  '${sheet.rows.length}${sheet.truncated ? '+' : ''} 行 × $colCount 列',
                  style: TextStyle(
                    fontSize: 11,
                    fontFeatures: const [FontFeature.tabularFigures()],
                    color: t.text3,
                  ),
                ),
              ],
            ),
          ),
        ),
        Divider(height: 0.7, thickness: 0.7, color: t.sep),
        Expanded(
          child: sheet.rows.isEmpty
              ? Center(
                  child: Text('该工作表无数据', style: TextStyle(fontSize: 12.5, color: t.text3)),
                )
              : Padding(
                  padding: const EdgeInsets.all(8),
                  child: _PreviewQuoteSelectionArea(
                    onQuoteSelectedText: widget.onQuoteSelectedText,
                    child: SingleChildScrollView(
                      physics: const BouncingScrollPhysics(),
                      child: widget.tableBuilder(sheet.rows),
                    ),
                  ),
                ),
        ),
      ],
    );
  }
}

class PptxDeckPreviewPane extends StatelessWidget {
  const PptxDeckPreviewPane({
    super.key,
    required this.slides,
    required this.fontSize,
    this.onQuoteSelectedText,
  });

  final List<PptxSlideData> slides;
  final double fontSize;
  final ValueChanged<String>? onQuoteSelectedText;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    if (slides.isEmpty) {
      return Center(
        child: Text('未提取到幻灯片文本内容', style: TextStyle(fontSize: 12.5, color: t.text3)),
      );
    }
    final scale = (fontSize / 12.0).clamp(0.85, 1.45);
    return _PreviewQuoteSelectionArea(
      onQuoteSelectedText: onQuoteSelectedText,
      child: ListView.separated(
        padding: const EdgeInsets.all(12),
        physics: const BouncingScrollPhysics(),
        itemCount: slides.length,
        separatorBuilder: (_, __) => const SizedBox(height: 10),
        itemBuilder: (_, idx) {
          final slide = slides[idx];
          return Container(
            padding: const EdgeInsets.all(14),
            decoration: BoxDecoration(
              color: t.isDark
                  ? Colors.white.withValues(alpha: 0.045)
                  : Colors.white.withValues(alpha: 0.85),
              borderRadius: BorderRadius.circular(14),
              border: Border.all(color: t.sep, width: 0.7),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Container(
                      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2.5),
                      decoration: BoxDecoration(
                        color: t.primarySoft,
                        borderRadius: BorderRadius.circular(6),
                      ),
                      child: Text(
                        '幻灯片 ${slide.index} / ${slides.length}',
                        style: TextStyle(
                          fontSize: 10.5,
                          fontWeight: FontWeight.w700,
                          fontFeatures: const [FontFeature.tabularFigures()],
                          color: t.isDark ? t.primaryHi : t.primary,
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                Text(
                  slide.title,
                  style: TextStyle(
                    fontSize: 15.5 * scale,
                    fontWeight: FontWeight.w700,
                    height: 1.35,
                    color: t.text,
                  ),
                ),
                if (slide.lines.isNotEmpty) ...[
                  const SizedBox(height: 8),
                  for (final line in slide.lines)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 4),
                      child: Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            '•  ',
                            style: TextStyle(
                              fontSize: 13 * scale,
                              fontWeight: FontWeight.w700,
                              color: t.primary,
                            ),
                          ),
                          Expanded(
                            child: Text(
                              line,
                              style: TextStyle(
                                fontSize: 13 * scale,
                                height: 1.5,
                                color: t.text2,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                ],
              ],
            ),
          );
        },
      ),
    );
  }
}

// ═══════════════════════════════════════════════════════════════════════════
// 4. Plain Text Reading Pane & Binary Hex+ASCII Inspector Pane
// ═══════════════════════════════════════════════════════════════════════════

class PlainTextReadingPane extends StatefulWidget {
  const PlainTextReadingPane({
    super.key,
    required this.text,
    required this.fontSize,
    this.onQuoteSelectedText,
  });

  final String text;
  final double fontSize;
  final ValueChanged<String>? onQuoteSelectedText;

  @override
  State<PlainTextReadingPane> createState() => _PlainTextReadingPaneState();
}

class _PlainTextReadingPaneState extends State<PlainTextReadingPane> {
  static const int _chunkThresholdChars = 16384;
  static const int _targetChunkChars = 3200;
  List<String>? _cachedChunks;

  @override
  void initState() {
    super.initState();
    _recomputeChunks();
  }

  @override
  void didUpdateWidget(covariant PlainTextReadingPane oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.text != widget.text) {
      _recomputeChunks();
    }
  }

  void _recomputeChunks() {
    final src = widget.text;
    if (src.length <= _chunkThresholdChars) {
      _cachedChunks = null;
      return;
    }
    final lines = src.split('\n');
    final chunks = <String>[];
    final buf = StringBuffer();
    for (var i = 0; i < lines.length; i++) {
      if (buf.isNotEmpty) buf.write('\n');
      buf.write(lines[i]);
      if (buf.length >= _targetChunkChars &&
          (lines[i].trim().isEmpty || buf.length >= _targetChunkChars * 2)) {
        chunks.add(buf.toString());
        buf.clear();
      }
    }
    if (buf.isNotEmpty) {
      chunks.add(buf.toString());
    }
    _cachedChunks = chunks;
  }

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final bodySize = (widget.fontSize + 1.8).clamp(12.0, 20.0);
    if (widget.text.trim().isEmpty) {
      return Center(
        child: Text('空文本文件', style: TextStyle(fontSize: 13, color: t.text3)),
      );
    }
    final textStyle = TextStyle(
      fontSize: bodySize,
      height: 1.66,
      color: t.text,
    );
    final chunks = _cachedChunks;
    if (chunks != null && chunks.length > 1) {
      return _PreviewQuoteSelectionArea(
        onQuoteSelectedText: widget.onQuoteSelectedText,
        child: ListView.builder(
          padding: const EdgeInsets.fromLTRB(16, 14, 16, 18),
          physics: const BouncingScrollPhysics(),
          itemCount: chunks.length,
          itemBuilder: (_, idx) => Padding(
            padding: EdgeInsets.only(bottom: idx == chunks.length - 1 ? 0 : 4),
            child: Text(chunks[idx], style: textStyle),
          ),
        ),
      );
    }
    return _PreviewQuoteSelectionArea(
      onQuoteSelectedText: widget.onQuoteSelectedText,
      child: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(16, 14, 16, 18),
        physics: const BouncingScrollPhysics(),
        child: Text(
          widget.text,
          style: textStyle,
        ),
      ),
    );
  }
}

class _PreviewQuoteSelectionArea extends StatefulWidget {
  const _PreviewQuoteSelectionArea({
    required this.child,
    this.onQuoteSelectedText,
  });

  final Widget child;
  final ValueChanged<String>? onQuoteSelectedText;

  @override
  State<_PreviewQuoteSelectionArea> createState() => _PreviewQuoteSelectionAreaState();
}

class _PreviewQuoteSelectionAreaState extends State<_PreviewQuoteSelectionArea> {
  String _selectedText = '';

  @override
  Widget build(BuildContext context) {
    final cb = widget.onQuoteSelectedText;
    if (cb == null) {
      return SelectionArea(
        contextMenuBuilder: buildGrassBagSelectableContextMenu,
        child: widget.child,
      );
    }
    return SelectionArea(
      onSelectionChanged: (c) => _selectedText = c?.plainText ?? '',
      contextMenuBuilder: buildGrassBagSelectableContextMenuWithQuote(
        quoteLabel: '引用到对话',
        getSelectedText: () => _selectedText,
        onQuoteSelectedText: cb,
      ),
      child: widget.child,
    );
  }
}

class BinaryHexInspectorPane extends StatelessWidget {
  const BinaryHexInspectorPane({
    super.key,
    required this.bytes,
    required this.magicLabel,
    required this.fontSize,
  });

  final Uint8List bytes;
  final String magicLabel;
  final double fontSize;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    const maxPreviewBytes = 4096;
    final lines = formatHexDumpLines(bytes, maxBytes: maxPreviewBytes);
    final shownDesc = bytes.length > maxPreviewBytes
        ? '前 ${formatPreviewBytes(maxPreviewBytes)} / 共 ${formatPreviewBytes(bytes.length)}'
        : formatPreviewBytes(bytes.length);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
          decoration: BoxDecoration(
            color: t.codeBar,
            border: Border(bottom: BorderSide(color: t.sep, width: 0.6)),
          ),
          child: Row(
            children: [
              Icon(CupertinoIcons.rectangle_grid_3x2, size: 13, color: t.primary),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  '$magicLabel · $shownDesc',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 11.4,
                    fontWeight: FontWeight.w600,
                    color: t.text2,
                  ),
                ),
              ),
            ],
          ),
        ),
        Expanded(
          child: SelectionArea(
            contextMenuBuilder: buildGrassBagSelectableContextMenu,
            child: SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              physics: const BouncingScrollPhysics(),
              child: SizedBox(
                width: math.max(540.0, fontSize * 49.0),
                child: ListView.builder(
                  padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                  physics: const BouncingScrollPhysics(),
                  itemCount: lines.length,
                  itemBuilder: (_, idx) {
                    final line = lines[idx];
                    final offsetPart = line.substring(0, 8);
                    final rest = line.substring(8);
                    final asciiIdx = rest.indexOf('|');
                    final hexPart = asciiIdx >= 0 ? rest.substring(0, asciiIdx) : rest;
                    final asciiPart = asciiIdx >= 0 ? rest.substring(asciiIdx) : '';
                    return Text.rich(
                      TextSpan(
                        style: TextStyle(
                          fontFamily: 'monospace',
                          fontSize: (fontSize - 0.8).clamp(9.5, 16.0),
                          height: 1.52,
                        ),
                        children: [
                          TextSpan(
                            text: offsetPart,
                            style: TextStyle(color: t.text3),
                          ),
                          TextSpan(
                            text: hexPart,
                            style: TextStyle(color: t.text),
                          ),
                          if (asciiPart.isNotEmpty)
                            TextSpan(
                              text: asciiPart,
                              style: TextStyle(color: t.isDark ? t.primaryHi : t.primary),
                            ),
                        ],
                      ),
                      softWrap: false,
                    );
                  },
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }
}
