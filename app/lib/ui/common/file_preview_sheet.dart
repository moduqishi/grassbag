import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/cupertino.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../services/native_bridge.dart';
import '../../state/app_state.dart';
import '../../theme/grassbag_glass.dart';
import '../../theme/grassbag_theme.dart';
import '../chat/latex_math_view.dart';
import '../web/web_embed.dart';
import 'archive_preview_utils.dart';
import 'file_preview_panes.dart';
import 'grassbag_sheets.dart';
import 'preview_highlight_utils.dart';
import 'preview_webview_pane.dart';
import 'temporary_attachment_preview.dart';

enum FilePreviewSourceKind {
  workspace,
  deliverable,
  memoryBytes,
  sessionAttachment,
}

/// Source descriptor for the unified flagship file, deliverable & attachment previewer.
class FilePreviewSource {
  const FilePreviewSource._({
    required this.kind,
    required this.name,
    this.path,
    this.inlineContent,
    this.bytes,
    this.attachmentId,
    this.mimeType,
    this.sessionId,
    this.sizeBytes,
    this.width,
    this.height,
  });

  const FilePreviewSource.workspace({
    required String path,
    required String name,
    String? inlineContent,
  }) : this._(
          kind: FilePreviewSourceKind.workspace,
          name: name,
          path: path,
          inlineContent: inlineContent,
        );

  const FilePreviewSource.deliverable({
    required String name,
    String? path,
  }) : this._(
          kind: FilePreviewSourceKind.deliverable,
          name: name,
          path: path,
        );

  const FilePreviewSource.memoryBytes({
    required String name,
    required Uint8List bytes,
    String? mimeType,
  }) : this._(
          kind: FilePreviewSourceKind.memoryBytes,
          name: name,
          bytes: bytes,
          mimeType: mimeType,
        );

  const FilePreviewSource.sessionAttachment({
    required String name,
    required String attachmentId,
    Uint8List? localBytes,
    String? mimeType,
    String? sessionId,
    int? sizeBytes,
    int? width,
    int? height,
  }) : this._(
          kind: FilePreviewSourceKind.sessionAttachment,
          name: name,
          attachmentId: attachmentId,
          bytes: localBytes,
          mimeType: mimeType,
          sessionId: sessionId,
          sizeBytes: sizeBytes,
          width: width,
          height: height,
        );

  final FilePreviewSourceKind kind;
  final String name;
  final String? path;
  final String? inlineContent;
  final Uint8List? bytes;
  final String? attachmentId;
  final String? mimeType;
  final String? sessionId;
  final int? sizeBytes;
  final int? width;
  final int? height;
}

/// Opens the unified flagship workspace file preview sheet from any page.
/// Supports optional `#L123-L145` line anchor parsing directly inside [path] or via
/// explicit [initialLine] / [highlightEndLine].
void showWorkspaceFilePreviewSheet(
  BuildContext context, {
  required String path,
  String? title,
  int? initialLine,
  int? highlightEndLine,
  String? inlineContent,
  ValueChanged<String>? onApplyReference,
  bool popOnApplyReference = false,
  bool initialEditMode = false,
  ChatSessionScope? temporaryOwner,
}) {
  final parsed = parseFilePathAnchor(path);
  final clean = parsed.path.trim();
  if (clean.isEmpty) return;
  final parts = clean.split(RegExp(r'[/\\]')).where((p) => p.isNotEmpty).toList(growable: false);
  final displayName = (title != null && title.trim().isNotEmpty)
      ? title.trim()
      : (parts.isNotEmpty ? parts.last : clean);
  final startLine = initialLine ?? parsed.startLine;
  final endLine = highlightEndLine ?? parsed.endLine ?? startLine;
  final lineSuffix = startLine != null
      ? (endLine != null && endLine > startLine ? ' · L$startLine-L$endLine' : ' · L$startLine')
      : '';
  showUnifiedFilePreviewSheet(
    context,
    source: FilePreviewSource.workspace(
      path: clean,
      name: displayName,
      inlineContent: inlineContent,
    ),
    title: displayName,
    subtitle: '$clean$lineSuffix',
    initialLine: startLine,
    highlightEndLine: endLine,
    onApplyReference: onApplyReference,
    popOnApplyReference: popOnApplyReference,
    initialEditMode: initialEditMode,
    temporaryOwner: temporaryOwner,
  );
}

/// Opens the unified previewer for an in-memory file (e.g. composer pending attachment).
void showMemoryFilePreviewSheet(
  BuildContext context, {
  required String name,
  required Uint8List bytes,
  ChatSessionScope? temporaryOwner,
  String? mimeType,
  String? subtitle,
}) {
  final sizeLabel = formatPreviewBytes(bytes.length);
  final sub = subtitle ??
      [
        if (mimeType != null && mimeType.isNotEmpty) mimeType,
        if (sizeLabel.isNotEmpty) sizeLabel,
      ].join(' · ');
  showUnifiedFilePreviewSheet(
    context,
    temporaryOwner: temporaryOwner,
    source: FilePreviewSource.memoryBytes(
      name: name,
      bytes: bytes,
      mimeType: mimeType,
    ),
    title: name,
    subtitle: sub.isEmpty ? '本地附件预览' : sub,
  );
}

/// Opens the unified previewer for an uploaded session attachment (local bytes or remote download).
void showSessionAttachmentPreviewSheet(
  BuildContext context, {
  required String name,
  required String attachmentId,
  ChatSessionScope? temporaryOwner,
  String? mimeType,
  String? sizeLabel,
  Uint8List? localBytes,
  String? sessionId,
  int? sizeBytes,
  int? width,
  int? height,
}) {
  final sub = [
    if (mimeType != null && mimeType.isNotEmpty) mimeType,
    if (sizeLabel != null && sizeLabel.isNotEmpty) sizeLabel,
  ].join(' · ');
  showUnifiedFilePreviewSheet(
    context,
    temporaryOwner: temporaryOwner,
    source: FilePreviewSource.sessionAttachment(
      name: name,
      attachmentId: attachmentId,
      localBytes: localBytes,
      mimeType: mimeType,
      sessionId: sessionId,
      sizeBytes: sizeBytes,
      width: width,
      height: height,
    ),
    title: name,
    subtitle: sub.isEmpty ? '对话附件' : sub,
  );
}

/// Opens the unified previewer for a generated deliverable file.
void showDeliverableFilePreviewSheet(
  BuildContext context, {
  required String name,
  String? path,
  String subtitle = '生成产物',
  String sizeLabel = '',
  ChatSessionScope? temporaryOwner,
}) {
  final parsed = path != null && path.trim().isNotEmpty
      ? parseFilePathAnchor(path)
      : null;
  final cleanPath = parsed?.path.trim();
  final sub = [
    if (cleanPath != null && cleanPath.isNotEmpty) cleanPath else subtitle,
    if (sizeLabel.isNotEmpty) sizeLabel,
  ].join(' · ');
  showUnifiedFilePreviewSheet(
    context,
    source: FilePreviewSource.deliverable(
      name: name,
      path: cleanPath,
    ),
    title: name,
    subtitle: sub,
    initialLine: parsed?.startLine,
    highlightEndLine: parsed?.endLine,
    temporaryOwner: temporaryOwner,
  );
}

/// Core launcher for the unified flagship File / Deliverable / Attachment Previewer.
void showUnifiedFilePreviewSheet(
  BuildContext context, {
  required FilePreviewSource source,
  String? title,
  String? subtitle,
  int? initialLine,
  int? highlightEndLine,
  ValueChanged<String>? onApplyReference,
  bool popOnApplyReference = false,
  bool initialEditMode = false,
  ChatSessionScope? temporaryOwner,
}) {
  final displayTitle = (title != null && title.trim().isNotEmpty) ? title.trim() : source.name;
  final kind = classifyPreviewFile(
    source.path ?? source.name,
    mimeType: source.mimeType,
  );
  // Raster payloads use the same lease-owned renderer on every platform.
  // Preserve the existing non-raster platform routing.
  final owner = kind == PreviewFileKind.rasterImage
      ? currentTemporaryPreviewOwner(context)
      : androidTemporaryPreviewOwner(context);
  if (!context.mounted || (temporaryOwner != null && owner != temporaryOwner)) {
    return;
  }
  if (owner != null) {
    // An uploaded attachment cannot be transferred to a different chat
    // by tapping its old widget during a navigation transition.
    if (source.sessionId != null && source.sessionId != owner.session) return;
    final container = ProviderScope.containerOf(context, listen: false);
    final ctrl = container.read(appProvider.notifier);
    showAndroidTemporaryAttachmentPreview(
      context,
      owner: owner,
      name: displayTitle,
      expectedBytes: source.bytes?.lengthInBytes ?? source.sizeBytes,
      kind: kind,
      readBytes: () async {
        // A route may build after the opening turn or session was replaced.
        if (container.read(appProvider).chatScope != owner) return null;
        if (source.bytes != null) return source.bytes;
        final sid = owner.session;
        final hasSession = sid != null && sid.isNotEmpty &&
            !sid.startsWith('pending-session-');
        final id = source.attachmentId;
        if (id != null) {
          if (!hasSession) return null;
          return ctrl.downloadSessionAttachment(
            id,
            sessionId: sid,
            mediaType: source.mimeType,
            sizeBytes: source.sizeBytes,
            width: source.width,
            height: source.height,
          );
        }
        if (source.inlineContent != null) {
          final text = source.inlineContent!;
          // The temporary preview shows only its first small excerpt.
          return Uint8List.fromList(utf8.encode(
            text.substring(0, math.min(text.length, 64 * 1024 + 1)),
          ));
        }
        final path = source.path;
        if (!hasSession || path == null || path.isEmpty) return null;
        return ctrl.readWorkspaceFileBytes(path);
      },
    );
    return;
  }
  final icon = previewFileIcon(
    source.path?.isNotEmpty == true ? source.path! : source.name,
    mimeType: source.mimeType,
  );
  showGrassBagSheet<void>(
    context,
    title: displayTitle,
    subtitle: subtitle,
    icon: icon,
    expandable: true,
    initialExpanded: true,
    wideLayout: true,
    scrollableBody: false,
    bodyBuilder: (_) => _UnifiedFilePreviewBody(
      source: source,
      initialLine: initialLine,
      highlightEndLine: highlightEndLine,
      onApplyReference: onApplyReference,
      popOnApplyReference: popOnApplyReference,
      initialEditMode: initialEditMode,
    ),
  );
}

enum _RichViewMode {
  rich,
  source,
  diff,
}

class _UnifiedFilePreviewBody extends ConsumerStatefulWidget {
  const _UnifiedFilePreviewBody({
    required this.source,
    this.initialLine,
    this.highlightEndLine,
    this.onApplyReference,
    this.popOnApplyReference = false,
    this.initialEditMode = false,
  });

  final FilePreviewSource source;
  final int? initialLine;
  final int? highlightEndLine;
  final ValueChanged<String>? onApplyReference;
  final bool popOnApplyReference;
  final bool initialEditMode;

  @override
  ConsumerState<_UnifiedFilePreviewBody> createState() => _UnifiedFilePreviewBodyState();
}

class _UnifiedFilePreviewBodyState extends ConsumerState<_UnifiedFilePreviewBody> {
  final ScrollController _vScrollCtrl = ScrollController();
  final ScrollController _hScrollCtrl = ScrollController();
  final TextEditingController _searchCtrl = TextEditingController();
  final FocusNode _searchFocus = FocusNode();
  final TextEditingController _editCtrl = TextEditingController();
  final FocusNode _editFocus = FocusNode();
  final UndoHistoryController _editUndoCtrl = UndoHistoryController();

  bool _editing = false;
  bool _editDirty = false;
  bool _savingEdit = false;
  bool _preparingEdit = false;
  num? _loadedMtimeMs;

  bool _loading = true;
  bool _loadingMore = false;
  bool _eof = true;
  bool _binary = false;
  bool _softWrap = false;
  bool _showSearch = false;
  bool _copiedFlash = false;
  bool _savingImage = false;
  bool _savedImageFlash = false;
  Timer? _flashTimer;

  double _fontSize = 12.0;
  int _firstLineNumber = 1;
  int _nextOffset = 1;
  int? _totalLines;
  int? _byteSize;
  int? _pickedLineStart;
  int? _pickedLineEnd;
  bool _lineRangeInitialized = false;

  String _resolvedPath = '';
  String _rawText = '';
  String _selectedCodeText = '';
  List<String> _lines = const [];
  List<bool> _blockCommentStates = const [];
  double _maxLinePx = 280.0;
  Uint8List? _imageBytes;
  Uint8List? _binaryBytes;
  Uint8List? _renderedPdfBytes;
  int? _pdfPageCount;
  bool _convertingOfficePdf = false;
  String? _officePdfError;
  Size? _imageDims;
  String? _error;
  String? _loadMoreError;

  bool get _isPdfDocument => _fileKind == PreviewFileKind.pdf;

  bool get _isOfficeDocument => _fileKind == PreviewFileKind.office;

  static int? _estimatePdfPages(Uint8List bytes) {
    if (bytes.length < 8) return null;
    // Scan lightweight ASCII header/objects for `/Type /Page` (excluding `/Pages`).
    final sample = latin1.decode(
      bytes.length > 2 * 1024 * 1024 ? bytes.sublist(0, 2 * 1024 * 1024) : bytes,
      allowInvalid: true,
    );
    final matches = RegExp(r'/Type\s*/Page(?![a-zA-Z])').allMatches(sample).length;
    return matches > 0 ? matches : null;
  }

  static String _withPartialRangeSuffix(String filename, int startLine, int endLine) {
    final dot = filename.lastIndexOf('.');
    final tag = '.L$startLine-L$endLine.partial';
    if (dot > 0 && dot < filename.length - 1) {
      return '${filename.substring(0, dot)}$tag${filename.substring(dot)}';
    }
    return '$filename$tag';
  }

  // Format-specific caches
  String? _prettyJsonText;
  List<String>? _prettyJsonLines;
  String? _prettyXmlText;
  List<String>? _prettyXmlLines;
  List<List<String>>? _csvRows;
  ArchiveListing? _archiveListing;
  bool _archiveFromWorkspace = false;
  String? _officeDocxMarkdown;
  List<XlsxSheetData>? _officeXlsxSheets;
  List<PptxSlideData>? _officePptxSlides;
  String? _officeRtfText;
  ArchiveListing? _officeArchiveListing;
  bool _officeShowArchive = false;
  bool _officePreferPdf = false;
  bool _showBinaryHex = false;
  bool _loadingEarlier = false;
  bool _citedFlash = false;
  Timer? _citeTimer;
  double? _prettyJsonMaxLinePx;
  double? _prettyXmlMaxLinePx;
  _RichViewMode _viewMode = _RichViewMode.source;

  // Search state
  String _searchQuery = '';
  List<int> _matchLineIndices = const [];
  int _activeMatchCursor = 0;

  ImageStream? _imgInfoStream;
  ImageStreamListener? _imgInfoListener;

  String get _effectiveName =>
      _resolvedPath.isNotEmpty ? _resolvedPath : widget.source.name;

  PreviewFileKind get _fileKind => classifyPreviewFile(
        _effectiveName,
        mimeType: widget.source.mimeType,
      );

  String get _lang => languageFromFilename(
        _effectiveName,
        mimeType: widget.source.mimeType,
      );

  bool get _isLogFile => _lang == 'log';

  bool get _isJsonlFile {
    final lower = _effectiveName.toLowerCase();
    return lower.endsWith('.jsonl') || lower.endsWith('.ndjson');
  }

  bool get _hasNativeOfficePreview =>
      (_officeDocxMarkdown != null && _officeDocxMarkdown!.isNotEmpty) ||
      (_officeXlsxSheets != null && _officeXlsxSheets!.isNotEmpty) ||
      (_officePptxSlides != null && _officePptxSlides!.isNotEmpty) ||
      (_officeRtfText != null && _officeRtfText!.isNotEmpty);

  bool get _supportsPlainTextReading =>
      _fileKind == PreviewFileKind.text && !_isLogFile && _rawText.trim().isNotEmpty;

  bool get _supportsRichMode =>
      _fileKind == PreviewFileKind.markdown ||
      _fileKind == PreviewFileKind.html ||
      _fileKind == PreviewFileKind.svg ||
      (_fileKind == PreviewFileKind.json && _prettyJsonText != null) ||
      (_fileKind == PreviewFileKind.xml && _prettyXmlText != null) ||
      (_fileKind == PreviewFileKind.csv && _csvRows != null && _csvRows!.isNotEmpty) ||
      _supportsPlainTextReading;

  @override
  void initState() {
    super.initState();
    unawaited(_loadInitial());
  }

  @override
  void dispose() {
    _disposeImageStream();
    _flashTimer?.cancel();
    _citeTimer?.cancel();
    _vScrollCtrl.dispose();
    _hScrollCtrl.dispose();
    _searchCtrl.dispose();
    _searchFocus.dispose();
    _editCtrl.dispose();
    _editFocus.dispose();
    _editUndoCtrl.dispose();
    super.dispose();
  }

  void _disposeImageStream() {
    if (_imgInfoStream != null && _imgInfoListener != null) {
      _imgInfoStream!.removeListener(_imgInfoListener!);
    }
    _imgInfoStream = null;
    _imgInfoListener = null;
  }

  static Size? _tryParseImageDimsSync(Uint8List bytes) {
    final len = bytes.length;
    if (len < 10) return null;
    // PNG: 8-byte signature + IHDR chunk (width @ 16..19, height @ 20..23 big-endian)
    if (len >= 24 &&
        bytes[0] == 0x89 &&
        bytes[1] == 0x50 &&
        bytes[2] == 0x4E &&
        bytes[3] == 0x47) {
      final w = (bytes[16] << 24) | (bytes[17] << 16) | (bytes[18] << 8) | bytes[19];
      final h = (bytes[20] << 24) | (bytes[21] << 16) | (bytes[22] << 8) | bytes[23];
      if (w > 0 && h > 0) return Size(w.toDouble(), h.toDouble());
    }
    // GIF87a / GIF89a (width @ 6..7, height @ 8..9 little-endian)
    if (bytes[0] == 0x47 && bytes[1] == 0x49 && bytes[2] == 0x46) {
      final w = bytes[6] | (bytes[7] << 8);
      final h = bytes[8] | (bytes[9] << 8);
      if (w > 0 && h > 0) return Size(w.toDouble(), h.toDouble());
    }
    // JPEG SOF0..SOF15 markers
    if (bytes[0] == 0xFF && bytes[1] == 0xD8) {
      var i = 2;
      while (i + 8 < len) {
        if (bytes[i] != 0xFF) {
          i++;
          continue;
        }
        while (i < len && bytes[i] == 0xFF) {
          i++;
        }
        if (i >= len) break;
        final marker = bytes[i++];
        if (marker == 0xD9 || marker == 0xDA) break;
        if (i + 1 >= len) break;
        final segLen = (bytes[i] << 8) | bytes[i + 1];
        if (segLen < 2) break;
        if (marker >= 0xC0 &&
            marker <= 0xCF &&
            marker != 0xC4 &&
            marker != 0xC8 &&
            marker != 0xCC &&
            i + 6 < len) {
          final h = (bytes[i + 3] << 8) | bytes[i + 4];
          final w = (bytes[i + 5] << 8) | bytes[i + 6];
          if (w > 0 && h > 0) return Size(w.toDouble(), h.toDouble());
        }
        i += segLen;
      }
    }
    // WebP (RIFF....WEBP)
    if (len >= 30 &&
        bytes[0] == 0x52 &&
        bytes[1] == 0x49 &&
        bytes[2] == 0x46 &&
        bytes[3] == 0x46 &&
        bytes[8] == 0x57 &&
        bytes[9] == 0x45 &&
        bytes[10] == 0x42 &&
        bytes[11] == 0x50) {
      if (bytes[12] == 0x56 && bytes[13] == 0x50 && bytes[14] == 0x38) {
        final subtype = bytes[15];
        if (subtype == 0x20 && len >= 30) {
          final w = (bytes[26] | (bytes[27] << 8)) & 0x3FFF;
          final h = (bytes[28] | (bytes[29] << 8)) & 0x3FFF;
          if (w > 0 && h > 0) return Size(w.toDouble(), h.toDouble());
        } else if (subtype == 0x4C && len >= 25) {
          final b0 = bytes[21], b1 = bytes[22], b2 = bytes[23], b3 = bytes[24];
          final w = 1 + (b0 | ((b1 & 0x3F) << 8));
          final h = 1 + (((b1 & 0xC0) >> 6) | (b2 << 2) | ((b3 & 0x0F) << 10));
          if (w > 0 && h > 0) return Size(w.toDouble(), h.toDouble());
        } else if (subtype == 0x58 && len >= 30) {
          final w = 1 + (bytes[24] | (bytes[25] << 8) | (bytes[26] << 16));
          final h = 1 + (bytes[27] | (bytes[28] << 8) | (bytes[29] << 16));
          if (w > 0 && h > 0) return Size(w.toDouble(), h.toDouble());
        }
      }
    }
    return null;
  }

  void _resolveImageDims(Uint8List bytes) {
    _disposeImageStream();
    final syncDims = _tryParseImageDimsSync(bytes);
    if (syncDims != null) {
      _imageDims = syncDims;
      return;
    }
    final stream = MemoryImage(bytes).resolve(ImageConfiguration.empty);
    final listener = ImageStreamListener(
      (info, _) {
        if (!mounted) return;
        setState(() {
          _imageDims = Size(info.image.width.toDouble(), info.image.height.toDouble());
        });
      },
      onError: (_, __) {},
    );
    _imgInfoStream = stream;
    _imgInfoListener = listener;
    stream.addListener(listener);
  }

  String _resolveDeliverablePath() {
    final rawPath = widget.source.path?.trim() ?? '';
    if (rawPath.isNotEmpty) return rawPath;
    final targetName = widget.source.name;
    final state = ref.read(appProvider);
    String found = targetName;
    bool hit = false;
    void walk(List<WorkspaceFileNode> nodes) {
      for (final n in nodes) {
        if (hit) return;
        if (!n.isDir &&
            (n.name == targetName ||
                n.path == targetName ||
                n.path.endsWith('/$targetName'))) {
          found = n.path;
          hit = true;
          return;
        }
        if (n.children.isNotEmpty) walk(n.children);
      }
    }

    walk(state.workspaceFiles);
    return found;
  }

  void _ingestTextContent(
    String txt, {
    bool append = false,
    bool setInitialRichMode = false,
  }) {
    final normalized = txt.replaceAll('\r\n', '\n').replaceAll('\r', '\n');
    if (append && _rawText.isNotEmpty) {
      final newLines = normalized.isEmpty ? <String>[] : normalized.split('\n');
      if (newLines.length > 1 && newLines.last.isEmpty) {
        newLines.removeLast();
      }
      final sep = _rawText.endsWith('\n') ? '' : '\n';
      _rawText = '$_rawText$sep$normalized';
      _lines = [..._lines, ...newLines];
      var maxPx = _maxLinePx;
      for (final line in newLines) {
        final px = estimateMonospaceLinePx(line, fontSize: 12.0);
        if (px > maxPx) maxPx = px;
      }
      _maxLinePx = maxPx.clamp(160.0, 9600.0);
    } else {
      _rawText = normalized;
      if (normalized.isEmpty) {
        _lines = const [];
        _maxLinePx = 160.0;
      } else {
        final split = normalized.split('\n');
        // Trim a single trailing empty element produced by a trailing newline on non-empty files.
        if (split.length > 1 && split.last.isEmpty) {
          split.removeLast();
        }
        _lines = split;
        var maxPx = 160.0;
        for (final line in split) {
          final px = estimateMonospaceLinePx(line, fontSize: 12.0);
          if (px > maxPx) maxPx = px;
        }
        _maxLinePx = maxPx.clamp(160.0, 9600.0);
      }
    }

    _blockCommentStates = computeBlockCommentStates(_lines, _lang);
    _prepareFormatViews(setInitialRichMode: setInitialRichMode);
    _recomputeSearchMatches();
  }

  void _prepareFormatViews({required bool setInitialRichMode}) {
    _prettyJsonText = null;
    _prettyJsonLines = null;
    _prettyJsonMaxLinePx = null;
    _prettyXmlText = null;
    _prettyXmlLines = null;
    _prettyXmlMaxLinePx = null;
    _csvRows = null;

    if (_fileKind == PreviewFileKind.json &&
        _rawText.trim().isNotEmpty &&
        _rawText.length <= 400000) {
      final formatted = prettyFormatJsonOrJsonl(_rawText, isJsonl: _isJsonlFile);
      if (formatted != null) {
        _prettyJsonText = formatted;
        final lines = formatted.split('\n');
        _prettyJsonLines = lines;
        var maxPx = 160.0;
        for (final line in lines) {
          final px = estimateMonospaceLinePx(line, fontSize: 12.0);
          if (px > maxPx) maxPx = px;
        }
        _prettyJsonMaxLinePx = maxPx.clamp(160.0, 9600.0);
      }
    } else if (_fileKind == PreviewFileKind.xml &&
        _rawText.trim().isNotEmpty &&
        _rawText.length <= 400000) {
      final formatted = prettyFormatXml(_rawText);
      if (formatted != null) {
        _prettyXmlText = formatted;
        final lines = formatted.split('\n');
        _prettyXmlLines = lines;
        var maxPx = 160.0;
        for (final line in lines) {
          final px = estimateMonospaceLinePx(line, fontSize: 12.0);
          if (px > maxPx) maxPx = px;
        }
        _prettyXmlMaxLinePx = maxPx.clamp(160.0, 9600.0);
      }
    } else if (_fileKind == PreviewFileKind.csv && _rawText.trim().isNotEmpty) {
      final delimiter = detectCsvDelimiter(
        _rawText,
        filename: _effectiveName,
        mimeType: widget.source.mimeType,
      );
      final parsed = parseDelimitedTable(
        _rawText,
        delimiter: delimiter,
        maxRows: 250,
        maxCols: 32,
      );
      if (parsed.isNotEmpty) {
        _csvRows = parsed;
      }
    }

    if (setInitialRichMode) {
      if (widget.initialLine != null) {
        // When jumping straight to `#L123`, keep unwrapped line-numbered source code for exact landing!
        _softWrap = false;
        _viewMode = _RichViewMode.source;
      } else {
        if (_fileKind == PreviewFileKind.text) {
          _softWrap = true;
        }
        if (_supportsRichMode) {
          _viewMode = _RichViewMode.rich;
        } else {
          _viewMode = _RichViewMode.source;
        }
      }
    }
  }

  void _extractNativeOfficeContent(Uint8List bytes) {
    _officeDocxMarkdown = null;
    _officeXlsxSheets = null;
    _officePptxSlides = null;
    _officeRtfText = null;
    _officeArchiveListing = null;
    final lower = _effectiveName.toLowerCase();
    if (lower.endsWith('.rtf')) {
      final raw = decodeTextBytesSmart(bytes);
      final plain = extractRtfPlainText(raw);
      if (plain.isNotEmpty) _officeRtfText = plain;
      return;
    }
    if (lower.endsWith('.docx')) {
      _officeDocxMarkdown = extractDocxMarkdown(bytes);
    } else if (lower.endsWith('.xlsx')) {
      final sheets = extractXlsxSheets(bytes);
      if (sheets.isNotEmpty) _officeXlsxSheets = sheets;
    } else if (lower.endsWith('.pptx')) {
      final slides = extractPptxSlides(bytes);
      if (slides.isNotEmpty) _officePptxSlides = slides;
    }
    final arch = parseArchiveBytes(bytes, filename: _effectiveName);
    if (arch.format == 'zip' && arch.entries.isNotEmpty) {
      _officeArchiveListing = arch;
    }
  }

  Future<Uint8List?> _extractArchiveEntry(ArchiveEntry entry) async {
    if (_archiveFromWorkspace && _resolvedPath.isNotEmpty) {
      final fromHost = await ref
          .read(appProvider.notifier)
          .readWorkspaceArchiveEntry(_resolvedPath, entry.path);
      if (fromHost != null) return fromHost;
    }
    final raw = _binaryBytes ?? widget.source.bytes;
    if (raw != null && raw.isNotEmpty) {
      return extractArchiveEntryBytes(raw, entry.path, filename: _effectiveName);
    }
    if (_resolvedPath.isNotEmpty) {
      final fetched = await ref.read(appProvider.notifier).readWorkspaceFileBytes(_resolvedPath);
      if (fetched != null && fetched.isNotEmpty) {
        _binaryBytes = fetched;
        return extractArchiveEntryBytes(fetched, entry.path, filename: _effectiveName);
      }
    }
    return null;
  }

  void _openExtractedArchiveEntry(ArchiveEntry entry, Uint8List bytes) {
    if (!mounted) return;
    showMemoryFilePreviewSheet(
      context,
      name: entry.name,
      bytes: bytes,
      subtitle: '${widget.source.name} › ${entry.path} · ${formatPreviewBytes(bytes.length)}',
    );
  }

  Future<void> _loadInitial() async {
    setState(() {
      _loading = true;
      _error = null;
      _loadMoreError = null;
      _imageBytes = null;
      _binaryBytes = null;
      _renderedPdfBytes = null;
      _pdfPageCount = null;
      _convertingOfficePdf = false;
      _officePdfError = null;
      _archiveListing = null;
      _archiveFromWorkspace = false;
      _officeDocxMarkdown = null;
      _officeXlsxSheets = null;
      _officePptxSlides = null;
      _officeRtfText = null;
      _officeArchiveListing = null;
      _officeShowArchive = false;
      _officePreferPdf = false;
      _showBinaryHex = false;
      _imageDims = null;
      _binary = false;
      _lines = const [];
      _rawText = '';
    });

    try {
      final ctrl = ref.read(appProvider.notifier);
      final src = widget.source;

      if (src.kind == FilePreviewSourceKind.memoryBytes ||
          src.kind == FilePreviewSourceKind.sessionAttachment) {
        Uint8List? bytes = src.bytes;
        if ((bytes == null || bytes.isEmpty) &&
            src.attachmentId != null &&
            src.attachmentId!.isNotEmpty) {
          bytes = await ctrl.downloadSessionAttachment(
            src.attachmentId!,
            sessionId: src.sessionId,
            mediaType: src.mimeType,
            sizeBytes: src.sizeBytes,
            width: src.width,
            height: src.height,
          );
        }
        if (!mounted) return;
        if (bytes == null) {
          setState(() {
            _loading = false;
            _error = '暂无法加载该附件内容（可能主机离线或附件已过期）。';
          });
          return;
        }
        _byteSize = bytes.length;
        if (_fileKind == PreviewFileKind.rasterImage) {
          if (bytes.isEmpty) {
            setState(() {
              _loading = false;
              _error = '图片字节为空。';
            });
            return;
          }
          _resolveImageDims(bytes);
          setState(() {
            _loading = false;
            _imageBytes = bytes;
          });
          return;
        }
        if (bytes.isEmpty) {
          setState(() {
            _loading = false;
            _eof = true;
            _totalLines = 0;
            _ingestTextContent('', setInitialRichMode: false);
          });
          return;
        }
        if (_fileKind == PreviewFileKind.archive) {
          final listing = parseArchiveBytes(bytes, filename: _effectiveName);
          setState(() {
            _loading = false;
            _binary = true;
            _binaryBytes = bytes;
            _archiveListing = listing;
            _archiveFromWorkspace = false;
            _eof = true;
          });
          return;
        }
        if (_fileKind == PreviewFileKind.pdf) {
          final pdfBytes = bytes;
          setState(() {
            _loading = false;
            _binary = true;
            _binaryBytes = pdfBytes;
            _renderedPdfBytes = pdfBytes;
            _pdfPageCount = _estimatePdfPages(pdfBytes);
            _eof = true;
          });
          return;
        }
        if (_fileKind == PreviewFileKind.office) {
          _extractNativeOfficeContent(bytes);
          setState(() {
            _loading = false;
            _binary = true;
            _binaryBytes = bytes;
            _eof = true;
          });
          return;
        }
        if (_fileKind == PreviewFileKind.audio || _fileKind == PreviewFileKind.video) {
          setState(() {
            _loading = false;
            _binary = true;
            _binaryBytes = bytes;
            _eof = true;
          });
          return;
        }
        if (_fileKind == PreviewFileKind.binary || looksLikeBinaryBytesSmart(bytes)) {
          setState(() {
            _loading = false;
            _binary = true;
            _binaryBytes = bytes;
            _eof = true;
          });
          return;
        }
        final decoded = decodeTextBytesSmart(bytes);
        setState(() {
          _loading = false;
          _eof = true;
          _ingestTextContent(decoded, setInitialRichMode: true);
          _totalLines = _lines.length;
        });
        _scheduleScrollToInitialLine();
        return;
      }

      // Workspace or deliverable source
      final targetPath = src.kind == FilePreviewSourceKind.deliverable
          ? _resolveDeliverablePath()
          : (src.path ?? src.name);
      _resolvedPath = targetPath;

      if (_fileKind == PreviewFileKind.rasterImage) {
        final bytes = await ctrl.readWorkspaceFileBytes(targetPath);
        if (!mounted) return;
        if (bytes == null || bytes.isEmpty) {
          setState(() {
            _loading = false;
            _error = '无法加载图片字节，可能不在当前会话工作区或文件过大。';
          });
          return;
        }
        _byteSize = bytes.length;
        _resolveImageDims(bytes);
        setState(() {
          _loading = false;
          _imageBytes = bytes;
        });
        return;
      }

      if (_fileKind == PreviewFileKind.archive) {
        final archMap = await ctrl.listWorkspaceArchive(targetPath);
        if (!mounted) return;
        if (archMap != null) {
          final listing = ArchiveListing.fromJson(archMap);
          setState(() {
            _loading = false;
            _binary = true;
            _archiveListing = listing;
            _archiveFromWorkspace = true;
            _byteSize = listing.archiveBytes > 0 ? listing.archiveBytes : _byteSize;
            _eof = true;
          });
          return;
        }
        final bytes = await ctrl.readWorkspaceFileBytes(targetPath);
        if (!mounted) return;
        if (bytes == null || bytes.isEmpty) {
          setState(() {
            _loading = false;
            _error = '无法读取压缩包内容，可能文件过大或不在当前工作区。';
          });
          return;
        }
        final listing = parseArchiveBytes(bytes, filename: targetPath);
        setState(() {
          _loading = false;
          _binary = true;
          _binaryBytes = bytes;
          _byteSize = bytes.length;
          _archiveListing = listing;
          _archiveFromWorkspace = false;
          _eof = true;
        });
        return;
      }

      if (_fileKind == PreviewFileKind.pdf) {
        final bytes = await ctrl.readWorkspaceFileBytes(targetPath);
        if (!mounted) return;
        if (bytes == null || bytes.isEmpty) {
          setState(() {
            _loading = false;
            _error = '无法读取该 PDF 文件（可能体积超出预览上限、权限不足或主机未连接）';
          });
          return;
        }
        setState(() {
          _loading = false;
          _binary = true;
          _binaryBytes = bytes;
          _renderedPdfBytes = bytes;
          _byteSize = bytes.length;
          _pdfPageCount = _estimatePdfPages(bytes);
          _eof = true;
        });
        return;
      }

      if (_fileKind == PreviewFileKind.office) {
        final bytes = await ctrl.readWorkspaceFileBytes(targetPath);
        if (!mounted) return;
        if (bytes != null && bytes.isNotEmpty) {
          _extractNativeOfficeContent(bytes);
        }
        setState(() {
          _loading = false;
          _binary = true;
          _binaryBytes = bytes;
          _byteSize = bytes?.length;
          _eof = true;
        });
        if (!_hasNativeOfficePreview) {
          unawaited(_convertOfficeToPdf());
        }
        return;
      }

      if (_fileKind == PreviewFileKind.audio ||
          _fileKind == PreviewFileKind.video ||
          _fileKind == PreviewFileKind.binary) {
        final bytes = await ctrl.readWorkspaceFileBytes(targetPath);
        if (!mounted) return;
        if (bytes == null || bytes.isEmpty) {
          setState(() {
            _loading = false;
            _error = '无法读取该文件（可能体积过大、权限不足或主机未连接）';
          });
          return;
        }
        setState(() {
          _loading = false;
          _binary = true;
          _binaryBytes = bytes;
          _byteSize = bytes.length;
          _eof = true;
        });
        return;
      }

      if (src.inlineContent != null) {
        _byteSize = utf8.encode(src.inlineContent!).length;
        if (!mounted) return;
        setState(() {
          _loading = false;
          _eof = true;
          _ingestTextContent(src.inlineContent!, setInitialRichMode: true);
          _totalLines = _lines.length;
        });
        _scheduleScrollToInitialLine();
        return;
      }

      final startLine = widget.initialLine;
      final fetchOffset = (startLine != null && startLine > 320) ? math.max(1, startLine - 40) : 1;
      const pageLimit = 400;
      final page = await ctrl.readWorkspaceFilePage(
        targetPath,
        offset: fetchOffset,
        limit: pageLimit,
      );
      if (!mounted) return;

      final txt = (page['text'] ?? '').toString();
      final isError = page['error'] == true;
      final isBin = page['binary'] == true;
      final pageLines = (page['lines'] as num?)?.toInt() ??
          (txt.isEmpty ? 0 : txt.split('\n').length);
      final totalLines = (page['totalLines'] as num?)?.toInt();
      final pageBytes = (page['bytes'] as num?)?.toInt();
      final pageMtimeMs = page['mtimeMs'] as num?;
      Uint8List? fetchedBin;
      if (!isError && isBin) {
        fetchedBin = await ctrl.readWorkspaceFileBytes(targetPath);
        if (!mounted) return;
      }

      var accumulatedTxt = txt;
      var effectiveEof = page['eof'] != false;
      var curNextOffset = fetchOffset + (pageLines > 0 ? pageLines : (txt.isEmpty ? 0 : txt.split('\n').length));
      var latestTotalLines = totalLines;
      final isWholeDocRichFormat = fetchOffset == 1 &&
          widget.initialLine == null &&
          (_fileKind == PreviewFileKind.svg ||
              _fileKind == PreviewFileKind.json ||
              _fileKind == PreviewFileKind.xml ||
              _fileKind == PreviewFileKind.html ||
              _fileKind == PreviewFileKind.markdown ||
              _fileKind == PreviewFileKind.csv);
      if (!isError &&
          !isBin &&
          !effectiveEof &&
          isWholeDocRichFormat &&
          (pageBytes == null || pageBytes <= 512 * 1024) &&
          (latestTotalLines == null || latestTotalLines <= 4000)) {
        var extraPages = 0;
        while (!effectiveEof && extraPages < 9 && accumulatedTxt.length <= 512 * 1024) {
          extraPages++;
          final more = await ctrl.readWorkspaceFilePage(
            targetPath,
            offset: curNextOffset,
            limit: pageLimit,
          );
          if (!mounted) return;
          if (more['error'] == true) break;
          final moreChunk = (more['text'] ?? '').toString();
          final moreLines = (more['lines'] as num?)?.toInt() ??
              (moreChunk.isEmpty ? 0 : moreChunk.split('\n').length);
          latestTotalLines = (more['totalLines'] as num?)?.toInt() ?? latestTotalLines;
          if (moreChunk.isNotEmpty) {
            final sep = (accumulatedTxt.isEmpty || accumulatedTxt.endsWith('\n')) ? '' : '\n';
            accumulatedTxt = '$accumulatedTxt$sep$moreChunk';
          }
          effectiveEof = more['eof'] != false || moreLines == 0;
          curNextOffset += moreLines > 0 ? moreLines : pageLimit;
        }
      }

      setState(() {
        _loading = false;
        _firstLineNumber = fetchOffset;
        _binary = isBin;
        _binaryBytes = fetchedBin;
        _byteSize = pageBytes ?? fetchedBin?.length ?? _byteSize;
        _loadedMtimeMs = pageMtimeMs ?? _loadedMtimeMs;
        _totalLines = latestTotalLines;
        if (isError) {
          _error = txt.isNotEmpty ? txt : '读取文件失败';
          _eof = true;
        } else if (isBin) {
          _eof = true;
        } else {
          _ingestTextContent(accumulatedTxt, setInitialRichMode: true);
          _eof = effectiveEof;
          _nextOffset = curNextOffset;
          if (_eof && _totalLines == null && fetchOffset == 1) {
            _totalLines = _lines.length;
          }
        }
      });
      _scheduleScrollToInitialLine();
      if (widget.initialEditMode &&
          !isError &&
          !isBin &&
          widget.source.kind == FilePreviewSourceKind.workspace) {
        unawaited(_enterEditMode());
      }
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = GrassBagController.formatReadableError(e);
      });
    }
  }

  bool _loadingRemainingForSearch = false;

  Future<void> _loadRemainingForSearch() async {
    if (_loadingRemainingForSearch || _eof || _resolvedPath.isEmpty) return;
    _loadingRemainingForSearch = true;
    try {
      var pages = 0;
      while (mounted && !_eof && pages < 10 && _rawText.length <= 512 * 1024) {
        pages++;
        await _loadMore();
        if (_loadMoreError != null) break;
      }
      if (mounted && _showSearch && _searchQuery.trim().isNotEmpty) {
        setState(_recomputeSearchMatches);
      }
    } finally {
      _loadingRemainingForSearch = false;
    }
  }

  WorkspaceDiffRecord? _matchingWorkspaceDiff() {
    final target = _resolvedPath.trim();
    if (target.isEmpty) return null;
    final diffs = ref.read(appProvider).workspaceDiffs;
    for (final d in diffs) {
      if (d.path == target || target.endsWith('/${d.path}') || d.path.endsWith('/$target')) {
        return d;
      }
    }
    return null;
  }

  Future<void> _loadMore() async {
    if (_loadingMore || _eof || _resolvedPath.isEmpty) return;
    setState(() {
      _loadingMore = true;
      _loadMoreError = null;
    });
    try {
      final page = await ref.read(appProvider.notifier).readWorkspaceFilePage(
            _resolvedPath,
            offset: _nextOffset,
            limit: 400,
          );
      if (!mounted) return;
      final chunk = (page['text'] ?? '').toString();
      final pageLines = (page['lines'] as num?)?.toInt() ??
          (chunk.isEmpty ? 0 : chunk.split('\n').length);
      final totalLines = (page['totalLines'] as num?)?.toInt();
      setState(() {
        _loadingMore = false;
        if (page['error'] == true) {
          _loadMoreError = chunk.isNotEmpty ? chunk : '继续加载失败，请重试';
        } else {
          if (totalLines != null) _totalLines = totalLines;
          if (chunk.isNotEmpty) {
            _ingestTextContent(chunk, append: true);
          }
          _eof = page['eof'] != false || pageLines == 0;
          _nextOffset += pageLines > 0 ? pageLines : 400;
        }
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loadingMore = false;
        _loadMoreError = GrassBagController.formatReadableError(e);
      });
    }
  }

  Future<void> _loadEarlier() async {
    if (_loadingEarlier || _firstLineNumber <= 1 || _resolvedPath.isEmpty) return;
    final fetchStart = math.max(1, _firstLineNumber - 400);
    final fetchCount = _firstLineNumber - fetchStart;
    if (fetchCount <= 0) return;
    setState(() => _loadingEarlier = true);
    try {
      final page = await ref.read(appProvider.notifier).readWorkspaceFilePage(
            _resolvedPath,
            offset: fetchStart,
            limit: fetchCount,
          );
      if (!mounted) return;
      final chunk = (page['text'] ?? '').toString();
      if (page['error'] == true) {
        setState(() => _loadingEarlier = false);
        ref.read(appProvider.notifier).showToast(
              chunk.isNotEmpty ? chunk : '加载上方内容失败',
              tone: ToastTone.warn,
            );
        return;
      }
      final normChunk = chunk.replaceAll('\r\n', '\n');
      final combined = normChunk.endsWith('\n') ? '$normChunk$_rawText' : '$normChunk\n$_rawText';
      setState(() {
        _loadingEarlier = false;
        _firstLineNumber = fetchStart;
        _ingestTextContent(combined, setInitialRichMode: false);
      });
    } catch (e) {
      if (!mounted) return;
      setState(() => _loadingEarlier = false);
      ref.read(appProvider.notifier).showToast(
            '加载上方内容失败：${GrassBagController.formatReadableError(e)}',
            tone: ToastTone.warn,
          );
    }
  }

  static String _inferMimeFromFilename(String name, {String fallback = 'application/octet-stream'}) {
    final lower = name.trim().toLowerCase();
    if (lower.endsWith('.png')) return 'image/png';
    if (lower.endsWith('.jpg') || lower.endsWith('.jpeg')) return 'image/jpeg';
    if (lower.endsWith('.webp')) return 'image/webp';
    if (lower.endsWith('.gif')) return 'image/gif';
    if (lower.endsWith('.svg')) return 'image/svg+xml';
    if (lower.endsWith('.pdf')) return 'application/pdf';
    if (lower.endsWith('.docx')) {
      return 'application/vnd.openxmlformats-officedocument.wordprocessingml.document';
    }
    if (lower.endsWith('.xlsx')) {
      return 'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet';
    }
    if (lower.endsWith('.pptx')) {
      return 'application/vnd.openxmlformats-officedocument.presentationml.presentation';
    }
    if (lower.endsWith('.zip')) return 'application/zip';
    if (lower.endsWith('.mp4')) return 'video/mp4';
    if (lower.endsWith('.mp3')) return 'audio/mpeg';
    if (lower.endsWith('.wav')) return 'audio/wav';
    if (lower.endsWith('.json') || lower.endsWith('.jsonl')) return 'application/json';
    if (lower.endsWith('.md')) return 'text/markdown';
    if (lower.endsWith('.csv')) return 'text/csv';
    return fallback;
  }

  List<String> get _activeCodeLines {
    if (_viewMode == _RichViewMode.diff) {
      final diffRec = _matchingWorkspaceDiff();
      if (diffRec != null && diffRec.unifiedDiff.trim().isNotEmpty) {
        return diffRec.unifiedDiff.trim().split('\n');
      }
    }
    if (_fileKind == PreviewFileKind.json &&
        _viewMode == _RichViewMode.rich &&
        _prettyJsonLines != null) {
      return _prettyJsonLines!;
    }
    if (_fileKind == PreviewFileKind.xml &&
        _viewMode == _RichViewMode.rich &&
        _prettyXmlLines != null) {
      return _prettyXmlLines!;
    }
    return _lines;
  }

  String get _activeCopyText {
    if (_fileKind == PreviewFileKind.json &&
        _viewMode == _RichViewMode.rich &&
        _prettyJsonText != null) {
      return _prettyJsonText!;
    }
    if (_fileKind == PreviewFileKind.xml &&
        _viewMode == _RichViewMode.rich &&
        _prettyXmlText != null) {
      return _prettyXmlText!;
    }
    return _rawText;
  }

  String? get _activeBinaryCopyText {
    if (_showBinaryHex && _binaryBytes != null && _binaryBytes!.isNotEmpty) {
      return formatHexDumpLines(_binaryBytes!, maxBytes: 4096).join('\n');
    }
    if (_fileKind == PreviewFileKind.archive && _archiveListing != null) {
      if (_archiveListing!.entries.isNotEmpty) {
        return _archiveListing!.entries.map((e) => e.path).join('\n');
      }
    }
    if (_fileKind == PreviewFileKind.office && !_officeShowArchive && !_officePreferPdf) {
      if (_officeDocxMarkdown != null && _officeDocxMarkdown!.isNotEmpty) {
        return _officeDocxMarkdown!;
      }
      if (_officeRtfText != null && _officeRtfText!.isNotEmpty) {
        return _officeRtfText!;
      }
      if (_officePptxSlides != null && _officePptxSlides!.isNotEmpty) {
        return _officePptxSlides!
            .map((s) => '# ${s.title}\n${s.lines.map((l) => '- $l').join('\n')}')
            .join('\n\n');
      }
      if (_officeXlsxSheets != null && _officeXlsxSheets!.isNotEmpty) {
        return _officeXlsxSheets!
            .map((s) => '[${s.name}]\n${s.rows.map((r) => r.join('\t')).join('\n')}')
            .join('\n\n');
      }
    }
    return null;
  }

  double _lineExtentFor(BuildContext ctx) {
    final scaler = MediaQuery.textScalerOf(ctx);
    return math.max(18.0, scaler.scale(_fontSize) * 1.54).ceilToDouble();
  }

  void _scheduleScrollToInitialLine() {
    final target = widget.initialLine;
    if (target == null) return;
    final idx = target - _firstLineNumber;
    if (idx < 0 || idx >= _activeCodeLines.length) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_vScrollCtrl.hasClients || _vScrollCtrl.positions.length != 1) return;
      final extent = _lineExtentFor(context);
      final offset = math.max(0.0, (idx - 3) * extent).clamp(0.0, _vScrollCtrl.position.maxScrollExtent);
      if (GrassBagMotion.reduceMotion(context)) {
        _vScrollCtrl.jumpTo(offset);
      } else {
        _vScrollCtrl.animateTo(
          offset,
          duration: const Duration(milliseconds: 260),
          curve: Curves.easeOutCubic,
        );
      }
    });
  }

  void _recomputeSearchMatches() {
    final q = _searchQuery.trim().toLowerCase();
    if (q.isEmpty) {
      _matchLineIndices = const [];
      _activeMatchCursor = 0;
      return;
    }
    final lines = _activeCodeLines;
    final matches = <int>[];
    for (var i = 0; i < lines.length; i++) {
      if (lines[i].toLowerCase().contains(q)) {
        matches.add(i);
      }
    }
    _matchLineIndices = matches;
    if (matches.isEmpty) {
      _activeMatchCursor = 0;
    } else if (_activeMatchCursor >= matches.length) {
      _activeMatchCursor = 0;
    }
  }

  void _jumpToMatch(int cursorDelta, {bool haptic = true}) {
    if (_matchLineIndices.isEmpty) return;
    if (haptic) HapticFeedback.selectionClick();
    final next = (_activeMatchCursor + cursorDelta) % _matchLineIndices.length;
    setState(() {
      _activeMatchCursor = next < 0 ? next + _matchLineIndices.length : next;
    });
    final lineIdx = _matchLineIndices[_activeMatchCursor];
    if (_vScrollCtrl.hasClients && _vScrollCtrl.positions.length == 1) {
      final extent = _lineExtentFor(context);
      final offset = math.max(0.0, (lineIdx - 3) * extent).clamp(0.0, _vScrollCtrl.position.maxScrollExtent);
      if (GrassBagMotion.reduceMotion(context)) {
        _vScrollCtrl.jumpTo(offset);
      } else {
        _vScrollCtrl.animateTo(
          offset,
          duration: const Duration(milliseconds: 200),
          curve: Curves.easeOutCubic,
        );
      }
    }
  }

  void _stepFontSize(double delta) {
    setState(() {
      _fontSize = (_fontSize + delta).clamp(10.0, 18.0);
    });
  }

  void _triggerCopiedFlash(String toastMsg) {
    _flashTimer?.cancel();
    setState(() => _copiedFlash = true);
    ref.read(appProvider.notifier).showToast(toastMsg);
    _flashTimer = Timer(const Duration(milliseconds: 1600), () {
      if (mounted) setState(() => _copiedFlash = false);
    });
  }

  void _handleGutterLineTap(int lineNum) {
    if (_resolvedPath.isEmpty || lineNum <= 0) return;
    HapticFeedback.selectionClick();
    setState(() {
      if (_pickedLineStart == null) {
        _pickedLineStart = lineNum;
        _pickedLineEnd = lineNum;
      } else if (_pickedLineStart == _pickedLineEnd) {
        if (_pickedLineStart == lineNum) {
          _pickedLineStart = null;
          _pickedLineEnd = null;
        } else {
          final lo = math.min(_pickedLineStart!, lineNum);
          final hi = math.max(_pickedLineStart!, lineNum);
          _pickedLineStart = lo;
          _pickedLineEnd = hi;
        }
      } else {
        _pickedLineStart = lineNum;
        _pickedLineEnd = lineNum;
      }
    });
  }

  void _clearPickedLineRange() {
    HapticFeedback.selectionClick();
    setState(() {
      _pickedLineStart = null;
      _pickedLineEnd = null;
    });
  }

  void _insertPathReference() {
    final refPath = _resolvedPath.isNotEmpty ? _resolvedPath : widget.source.name;
    if (refPath.isEmpty) return;
    final startL = _pickedLineStart;
    final endL = _pickedLineEnd;
    final targetRef = startL != null
        ? ((endL != null && endL > startL) ? '$refPath:L$startL-L$endL' : '$refPath:L$startL')
        : refPath;
    if (widget.onApplyReference != null) {
      HapticFeedback.selectionClick();
      widget.onApplyReference!(targetRef);
      if (widget.popOnApplyReference && mounted && Navigator.of(context).canPop()) {
        Navigator.of(context).pop();
        return;
      }
    } else {
      // Keep preview sheet clean and unobstructed: do not pop the soft keyboard underneath!
      ref.read(appProvider.notifier).insertComposerReference(
            targetRef,
            requestFocus: false,
          );
      if (widget.popOnApplyReference && mounted && Navigator.of(context).canPop()) {
        Navigator.of(context).pop();
        return;
      }
    }
    _citeTimer?.cancel();
    setState(() => _citedFlash = true);
    _citeTimer = Timer(const Duration(milliseconds: 1600), () {
      if (mounted) setState(() => _citedFlash = false);
    });
  }

  void _insertSelectedCodeReference(String rawSelected) {
    final selected = rawSelected.trim();
    final refPath = _resolvedPath.isNotEmpty ? _resolvedPath : widget.source.name;
    if (refPath.isEmpty) return;
    HapticFeedback.selectionClick();
    String targetRef = refPath;
    if (selected.isNotEmpty && _lines.isNotEmpty) {
      final normRaw = _rawText.replaceAll('\r\n', '\n');
      final normSel = selected.replaceAll('\r\n', '\n');
      int? startLine;
      int? endLine;
      final hitIdx = normRaw.indexOf(normSel);
      if (hitIdx >= 0) {
        var lineOffset = 0;
        for (var i = 0; i < hitIdx; i++) {
          if (normRaw.codeUnitAt(i) == 0x0A) lineOffset++;
        }
        var spanLines = 0;
        for (var i = 0; i < normSel.length; i++) {
          if (normSel.codeUnitAt(i) == 0x0A) spanLines++;
        }
        startLine = _firstLineNumber + lineOffset;
        endLine = startLine + spanLines;
      } else {
        final selLines = normSel.split('\n').map((l) => l.trim()).where((l) => l.isNotEmpty).toList();
        if (selLines.isNotEmpty) {
          final firstNeedle = selLines.first;
          final idx = _lines.indexWhere((l) => l.contains(firstNeedle));
          if (idx >= 0) {
            startLine = _firstLineNumber + idx;
            endLine = startLine + math.max(0, selLines.length - 1);
          }
        }
      }
      if (startLine != null) {
        targetRef = (endLine != null && endLine > startLine)
            ? '$refPath:L$startLine-L$endLine'
            : '$refPath:L$startLine';
      }
    }
    ref.read(appProvider.notifier).insertComposerReference(targetRef);
    final sz = MediaQuery.sizeOf(context);
    final isSplit = (sz.width >= 840 && sz.height >= 480) || (sz.width >= 680 && sz.height >= 640);
    if (mounted && !isSplit && Navigator.of(context).canPop()) {
      Navigator.of(context).pop();
    }
  }

  void _quoteRichSnippetToChat(String rawSelected) {
    final selected = rawSelected.trim();
    if (selected.isEmpty) return;
    final refLabel = _resolvedPath.isNotEmpty ? _resolvedPath : _effectiveName;
    ref.read(appProvider.notifier).insertComposerQuote(
          selected,
          sourceLabel: refLabel.isNotEmpty ? refLabel : null,
        );
    GrassBagHaptics.selection();
    final sz = MediaQuery.sizeOf(context);
    final isSplit = (sz.width >= 840 && sz.height >= 480) || (sz.width >= 680 && sz.height >= 640);
    if (mounted && !isSplit && Navigator.of(context).canPop()) {
      Navigator.of(context).pop();
    }
  }

  bool get _canEditWorkspaceTextFile =>
      !_loading &&
      _error == null &&
      !_binary &&
      _imageBytes == null &&
      _resolvedPath.isNotEmpty &&
      (widget.source.kind == FilePreviewSourceKind.workspace ||
          widget.source.kind == FilePreviewSourceKind.deliverable) &&
      !ref.read(appProvider).activeHost.directMode;

  Future<void> _enterEditMode() async {
    if (_preparingEdit || !_canEditWorkspaceTextFile) return;
    final ctrl = ref.read(appProvider.notifier);
    var fullText = _rawText;
    if (!_eof || _firstLineNumber > 1) {
      setState(() => _preparingEdit = true);
      try {
        final rawBytes = await ctrl.readWorkspaceFileBytes(_resolvedPath);
        if (!mounted) return;
        if (rawBytes != null) {
          if (rawBytes.length > 2 * 1024 * 1024) {
            ctrl.showToast('文件超过 2MB，暂不支持在手机端内联编辑', tone: ToastTone.warn);
            setState(() => _preparingEdit = false);
            return;
          }
          fullText = utf8.decode(rawBytes, allowMalformed: true).replaceAll('\r\n', '\n');
        }
      } finally {
        if (mounted) setState(() => _preparingEdit = false);
      }
    }
    _editCtrl.text = fullText;
    setState(() {
      _editing = true;
      _editDirty = false;
      _showSearch = false;
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _editFocus.requestFocus();
    });
  }

  Future<void> _exitEditMode({bool confirmDiscard = true}) async {
    if (_editDirty && confirmDiscard) {
      final discard = await showGrassBagConfirmDialog(
        context,
        title: '放弃未保存的代码修改？',
        message: '退出编辑模式将丢弃当前尚未保存的更改。',
        confirmLabel: '放弃修改',
        isDestructive: true,
      );
      if (!discard || !mounted) return;
    }
    _editFocus.unfocus();
    setState(() {
      _editing = false;
      _editDirty = false;
    });
  }

  Future<void> _saveEditedFile() async {
    if (_savingEdit || _resolvedPath.isEmpty) return;
    setState(() => _savingEdit = true);
    final nextText = _editCtrl.text;
    final res = await ref.read(appProvider.notifier).writeWorkspaceFileContent(
          _resolvedPath,
          nextText,
          expectedMtimeMs: _loadedMtimeMs,
        );
    if (!mounted) return;
    if (!res.ok) {
      setState(() => _savingEdit = false);
      return;
    }
    _editFocus.unfocus();
    setState(() {
      _savingEdit = false;
      _editing = false;
      _editDirty = false;
      _loadedMtimeMs = res.mtimeMs ?? _loadedMtimeMs;
      _firstLineNumber = 1;
      _eof = true;
      _byteSize = utf8.encode(nextText).length;
      _ingestTextContent(nextText, setInitialRichMode: false);
      _totalLines = _lines.length;
    });
    GrassBagHaptics.confirm();
    ref.read(appProvider.notifier).showToast('已保存 $_resolvedPath', tone: ToastTone.ok);
  }

  void _insertCodingSymbol(String symbol, {int cursorBack = 0}) {
    final val = _editCtrl.value;
    final text = val.text;
    final start = val.selection.isValid ? val.selection.start : text.length;
    final end = val.selection.isValid ? val.selection.end : text.length;
    final nextText = text.replaceRange(start, end, symbol);
    final nextOffset = (start + symbol.length - cursorBack).clamp(0, nextText.length);
    _editCtrl.value = TextEditingValue(
      text: nextText,
      selection: TextSelection.collapsed(offset: nextOffset),
    );
    if (!_editDirty) {
      setState(() => _editDirty = true);
    }
    HapticFeedback.selectionClick();
  }

  Future<void> _convertOfficeToPdf() async {
    if (_convertingOfficePdf || _resolvedPath.isEmpty) return;
    setState(() {
      _convertingOfficePdf = true;
      _officePdfError = null;
    });
    final pdfBytes =
        await ref.read(appProvider.notifier).renderWorkspaceOfficeToPdf(_resolvedPath);
    if (!mounted) return;
    setState(() {
      _convertingOfficePdf = false;
      if (pdfBytes != null && pdfBytes.isNotEmpty) {
        _renderedPdfBytes = pdfBytes;
        _pdfPageCount = _estimatePdfPages(pdfBytes);
        _officePreferPdf = true;
        _officeShowArchive = false;
        _byteSize ??= pdfBytes.length;
      } else if (_binaryBytes == null || _binaryBytes!.isEmpty) {
        _error = '无法读取该 Office 文档且 PDF 转换不可用，请检查主机连接或文件权限';
      } else {
        _officePdfError = '主机未启用 Office 转 PDF 插件或当前为直连模式，仍可直接导出原文件';
      }
    });
  }

  Future<void> _sharePdfBytes(Uint8List pdfBytes) async {
    final ctrl = ref.read(appProvider.notifier);
    final rawBase = (_resolvedPath.isNotEmpty
            ? _resolvedPath.split(RegExp(r'[/\\]')).where((s) => s.isNotEmpty).lastOrNull
            : null) ??
        widget.source.name;
    final pdfName = rawBase.toLowerCase().endsWith('.pdf') ? rawBase : '$rawBase.pdf';
    if (GrassBagNativeBridge.instance.hasNativeChannel) {
      final ok = await GrassBagNativeBridge.instance.shareFileBytes(
        bytes: pdfBytes,
        filename: pdfName,
        mimeType: 'application/pdf',
      );
      if (!ok) ctrl.showToast('调用系统 PDF 打开/分享失败');
    } else if (downloadWebBytes(pdfName, pdfBytes, mimeType: 'application/pdf')) {
      ctrl.showToast(kIsWeb ? '已下载 $pdfName' : '已保存至下载目录 · $pdfName');
    } else {
      ctrl.showToast('当前环境暂不支持导出 PDF');
    }
  }

  Future<void> _shareOrExport() async {
    final ctrl = ref.read(appProvider.notifier);
    final baseName = (_resolvedPath.isNotEmpty
            ? _resolvedPath.split(RegExp(r'[/\\]')).where((s) => s.isNotEmpty).lastOrNull
            : null) ??
        widget.source.name;

    if (_imageBytes != null && _imageBytes!.isNotEmpty) {
      final mime = widget.source.mimeType ?? _inferMimeFromFilename(baseName, fallback: 'image/png');
      if (GrassBagNativeBridge.instance.hasNativeChannel) {
        final ok = await GrassBagNativeBridge.instance.shareFileBytes(
          bytes: _imageBytes!,
          filename: baseName,
          mimeType: mime,
        );
        if (!ok) ctrl.showToast('调用系统分享失败');
      } else if (downloadWebBytes(baseName, _imageBytes!, mimeType: mime)) {
        ctrl.showToast(kIsWeb ? '已下载 $baseName' : '已保存至下载目录 · $baseName');
      } else {
        ctrl.showToast('当前环境暂不支持导出');
      }
      return;
    }

    if (_binary) {
      Uint8List? binBytes = _binaryBytes ?? widget.source.bytes;
      if ((binBytes == null || binBytes.isEmpty) && _resolvedPath.isNotEmpty) {
        binBytes = await ctrl.readWorkspaceFileBytes(_resolvedPath);
        if (!mounted) return;
        if (binBytes != null && binBytes.isNotEmpty) {
          _binaryBytes = binBytes;
        }
      }
      if (binBytes != null && binBytes.isNotEmpty) {
        final mime = widget.source.mimeType ??
            _inferMimeFromFilename(
              baseName,
              fallback: _isPdfDocument ? 'application/pdf' : 'application/octet-stream',
            );
        if (GrassBagNativeBridge.instance.hasNativeChannel) {
          final ok = await GrassBagNativeBridge.instance.shareFileBytes(
            bytes: binBytes,
            filename: baseName,
            mimeType: mime,
          );
          if (!ok) ctrl.showToast('调用系统分享失败');
        } else if (downloadWebBytes(baseName, binBytes, mimeType: mime)) {
          ctrl.showToast(kIsWeb ? '已下载 $baseName' : '已保存至下载目录 · $baseName');
        } else {
          ctrl.showToast('当前环境暂不支持导出');
        }
        return;
      }
      ctrl.showToast('暂无法导出该二进制文件');
      return;
    }

    // For paged/sliced workspace text files (`_firstLineNumber > 1` or `!_eof`), ALWAYS prefer
    // the full raw byte channel first so we NEVER silently export a truncated slice under the original name!
    final isPartialPreview = !_eof || _firstLineNumber > 1;
    final mime = widget.source.mimeType ?? 'text/plain';
    if (isPartialPreview && _resolvedPath.isNotEmpty) {
      final rawBytes = await ctrl.readWorkspaceFileBytes(_resolvedPath);
      if (!mounted) return;
      if (rawBytes != null && rawBytes.isNotEmpty) {
        if (GrassBagNativeBridge.instance.hasNativeChannel) {
          final ok = await GrassBagNativeBridge.instance.shareFileBytes(
            bytes: rawBytes,
            filename: baseName,
            mimeType: mime,
          );
          if (!ok) ctrl.showToast('调用系统分享完整原文件失败');
        } else if (downloadWebBytes(baseName, rawBytes, mimeType: mime)) {
          ctrl.showToast(kIsWeb ? '已下载完整原文件 $baseName' : '已保存完整原文件 · $baseName');
        } else {
          ctrl.showToast('当前环境暂不支持导出完整原文件');
        }
        return;
      }
    }

    final text = _activeCopyText;
    if (text.isEmpty) {
      ctrl.showToast('文件内容为空');
      return;
    }
    final endLine = _firstLineNumber + math.max<int>(0, _activeCodeLines.length - 1);
    final exportName = isPartialPreview
        ? _withPartialRangeSuffix(baseName, _firstLineNumber, endLine)
        : baseName;
    if (isPartialPreview) {
      ctrl.showToast(
        '无法读取完整原文件，已导出当前预览片段（第 $_firstLineNumber–$endLine 行）',
        tone: ToastTone.warn,
      );
    }
    if (GrassBagNativeBridge.instance.hasNativeChannel) {
      final ok = await GrassBagNativeBridge.instance.shareTextFile(
        text: text,
        filename: exportName,
        mimeType: mime,
      );
      if (!ok) {
        await GrassBagNativeBridge.instance.shareText(text);
      }
    } else if (downloadWebBytes(
      exportName,
      Uint8List.fromList(utf8.encode(text)),
      mimeType: mime,
    )) {
      ctrl.showToast(kIsWeb ? '已下载 $exportName' : '已保存至下载目录 · $exportName');
    } else {
      await Clipboard.setData(ClipboardData(text: text));
      ctrl.showToast('已复制文件内容到剪贴板');
    }
  }

  Future<void> _saveImageToGallery() async {
    final bytes = _imageBytes;
    if (bytes == null || bytes.isEmpty || _savingImage) return;
    setState(() => _savingImage = true);
    try {
      final ctrl = ref.read(appProvider.notifier);
      final baseName = (_resolvedPath.isNotEmpty
              ? _resolvedPath.split(RegExp(r'[/\\]')).where((s) => s.isNotEmpty).lastOrNull
              : null) ??
          widget.source.name;
      final mime = widget.source.mimeType ?? _inferMimeFromFilename(baseName, fallback: 'image/png');
      if (GrassBagNativeBridge.instance.hasNativeChannel) {
        final res = await GrassBagNativeBridge.instance.saveImageBytes(
          bytes: bytes,
          filename: baseName,
          mimeType: mime,
        );
        if (!mounted) return;
        if (res.ok) {
          _flashTimer?.cancel();
          setState(() => _savedImageFlash = true);
          ctrl.showToast('已保存至相册 · ${res.location ?? baseName}');
          _flashTimer = Timer(const Duration(milliseconds: 1800), () {
            if (mounted) setState(() => _savedImageFlash = false);
          });
        } else {
          ctrl.showToast(res.error ?? '保存失败');
        }
      } else if (downloadWebBytes(baseName, bytes, mimeType: mime)) {
        ctrl.showToast(kIsWeb ? '已下载 $baseName' : '已保存至下载目录 · $baseName');
      }
    } finally {
      if (mounted) setState(() => _savingImage = false);
    }
  }

  WorkspaceDiffRecord? _findMatchingDiff(List<WorkspaceDiffRecord> diffs, String wsRoot) {
    if (diffs.isEmpty || _resolvedPath.isEmpty) return null;
    final cleanRoot = wsRoot.trim().replaceAll('\\', '/').replaceFirst(RegExp(r'/+$'), '');
    String normRel(String rawPath) {
      var p = rawPath.trim().replaceAll('\\', '/');
      if (cleanRoot.startsWith('/') && p.startsWith('$cleanRoot/')) {
        p = p.substring(cleanRoot.length + 1);
      }
      return p.replaceFirst(RegExp(r'^\./+'), '').replaceFirst(RegExp(r'^/+'), '');
    }

    final normTarget = normRel(_resolvedPath);
    for (final d in diffs) {
      if (normRel(d.path) == normTarget) {
        return d;
      }
    }
    return null;
  }

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final tier = ref.watch(appProvider.select((s) => s.glassTier));
    final matchingDiff = ref.watch(
      appProvider.select(
        (s) => _findMatchingDiff(
          s.workspaceDiffs,
          s.activeSession?.cwd ?? s.activeWorkspaceItem?.path ?? '',
        ),
      ),
    );
    final isImage = _fileKind == PreviewFileKind.rasterImage && _imageBytes != null;
    final isCodeLike = !isImage && !_binary && !_loading && _error == null;
    final showingDiff = _viewMode == _RichViewMode.diff && matchingDiff != null;
    final showingMarkdownRich =
        !showingDiff && _fileKind == PreviewFileKind.markdown && _viewMode == _RichViewMode.rich;
    final showingHtmlRich =
        !showingDiff && _fileKind == PreviewFileKind.html && _viewMode == _RichViewMode.rich;
    final showingSvgRich =
        !showingDiff && _fileKind == PreviewFileKind.svg && _viewMode == _RichViewMode.rich;
    final showingTextRich =
        !showingDiff && _supportsPlainTextReading && _viewMode == _RichViewMode.rich;
    final showingCsvRich = !showingDiff &&
        _fileKind == PreviewFileKind.csv &&
        _viewMode == _RichViewMode.rich &&
        _csvRows != null &&
        _csvRows!.isNotEmpty;
    final showingCodeLines = isCodeLike &&
        !showingDiff &&
        !showingMarkdownRich &&
        !showingHtmlRich &&
        !showingSvgRich &&
        !showingTextRich &&
        !showingCsvRich;

    final showingBinaryHex = _binary &&
        _showBinaryHex &&
        _binaryBytes != null &&
        _binaryBytes!.isNotEmpty;
    final showingOfficeNative = _binary &&
        _fileKind == PreviewFileKind.office &&
        !showingBinaryHex &&
        !_officeShowArchive &&
        !(_officePreferPdf && _renderedPdfBytes != null && _renderedPdfBytes!.isNotEmpty) &&
        _hasNativeOfficePreview;
    final showingFontAdjustable = showingCodeLines ||
        showingDiff ||
        showingMarkdownRich ||
        showingTextRich ||
        showingBinaryHex ||
        (showingOfficeNative &&
            (_officeDocxMarkdown != null ||
                _officePptxSlides != null ||
                _officeRtfText != null));

    final langBadge = switch (_fileKind) {
      PreviewFileKind.svg => 'SVG',
      PreviewFileKind.html => 'HTML',
      PreviewFileKind.markdown => 'MD',
      PreviewFileKind.archive => _archiveListing?.formatLabel ?? 'ARCHIVE',
      PreviewFileKind.pdf => 'PDF',
      PreviewFileKind.office => _effectiveName.split('.').last.toUpperCase(),
      PreviewFileKind.audio => 'AUDIO',
      PreviewFileKind.video => 'VIDEO',
      PreviewFileKind.xml => 'XML',
      PreviewFileKind.json => _isJsonlFile ? 'JSONL' : 'JSON',
      PreviewFileKind.csv => _effectiveName.toLowerCase().endsWith('.tsv') ? 'TSV' : 'CSV',
      PreviewFileKind.binary => 'BINARY',
      _ => _lang == 'plaintext' ? 'TEXT' : _lang.toUpperCase(),
    };
    final lineMeta = _totalLines != null && !_eof
        ? '${_lines.length} / $_totalLines 行'
        : '${_activeCodeLines.length} 行${_eof ? '' : '+'}';
    final csvMeta = (showingCsvRich && _csvRows != null && _csvRows!.isNotEmpty)
        ? '${_csvRows!.length} 行 × ${_csvRows!.fold<int>(0, (mx, r) => math.max(mx, r.length))} 列'
        : '';
    final archiveMeta = (_fileKind == PreviewFileKind.archive &&
            _archiveListing != null &&
            _archiveListing!.isSupported)
        ? '${_archiveListing!.entries.where((e) => !e.isDir).length} 个文件'
        : '';
    final sizeStr = formatPreviewBytes(_byteSize);
    final metaSummary = [
      langBadge,
      if (csvMeta.isNotEmpty)
        csvMeta
      else if (archiveMeta.isNotEmpty)
        archiveMeta
      else if (!isImage && !_binary && !_loading && _error == null)
        lineMeta,
      if (isImage && _imageDims != null)
        '${_imageDims!.width.round()} × ${_imageDims!.height.round()}',
      if (sizeStr.isNotEmpty) sizeStr,
    ].join(' · ');

    final binaryCopyText = _binary ? _activeBinaryCopyText : null;
    final copyBtnLabel = _copiedFlash
        ? '已复制'
        : (_binary
            ? (showingBinaryHex
                ? '复制 Hex'
                : (binaryCopyText != null
                    ? (_fileKind == PreviewFileKind.archive ? '复制目录' : '复制文本')
                    : '复制路径'))
            : (showingDiff ? '复制 Diff' : (_eof ? '复制全部' : '复制已加载')));

    return PopScope(
      canPop: !_showSearch,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop && _showSearch) {
          setState(() {
            _showSearch = false;
            _searchQuery = '';
            _searchCtrl.clear();
            _recomputeSearchMatches();
          });
        }
      },
      child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // ── Top compact glass toolbar (always reserves 30+8px height during loading so viewport NEVER jumps!) ──
        if (_loading)
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: SizedBox(
              height: 30,
              child: Align(
                alignment: Alignment.centerLeft,
                child: GrassBagFresnelGlassSurface(
                  isPill: true,
                  innerWell: true,
                  padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 5),
                  child: Text(
                    '$langBadge · 正在加载…',
                    style: TextStyle(
                      fontSize: 11.2,
                      fontWeight: FontWeight.w600,
                      fontFeatures: const [FontFeature.tabularFigures()],
                      color: t.text3,
                    ),
                  ),
                ),
              ),
            ),
          )
        else if (_error == null)
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              physics: const BouncingScrollPhysics(),
              child: Row(
                children: [
                  GrassBagFresnelGlassSurface(
                    isPill: true,
                    innerWell: true,
                    padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 5),
                    child: Text(
                      _editing
                          ? '$langBadge · 编辑中${_editDirty ? ' · 未保存' : ''}'
                          : metaSummary,
                      style: TextStyle(
                        fontSize: 11.2,
                        fontWeight: FontWeight.w600,
                        fontFeatures: const [FontFeature.tabularFigures()],
                        color: (_editing && _editDirty) ? t.warn : t.text2,
                      ),
                    ),
                  ),
                  if (_canEditWorkspaceTextFile) ...[
                    const SizedBox(width: 6),
                    _PreviewToolbarPill(
                      icon: _editing ? CupertinoIcons.eye : CupertinoIcons.pencil,
                      label: _preparingEdit
                          ? '读取全文…'
                          : (_editing ? '退出编辑' : '编辑'),
                      active: _editing,
                      onTap: () {
                        if (_editing) {
                          unawaited(_exitEditMode());
                        } else {
                          unawaited(_enterEditMode());
                        }
                      },
                    ),
                  ],
                  if (isCodeLike && _supportsRichMode) ...[
                    const SizedBox(width: 6),
                    _PreviewToolbarPill(
                      icon: _viewMode == _RichViewMode.rich
                          ? CupertinoIcons.chevron_left_slash_chevron_right
                          : switch (_fileKind) {
                              PreviewFileKind.csv => CupertinoIcons.table,
                              PreviewFileKind.html => CupertinoIcons.globe,
                              PreviewFileKind.svg => CupertinoIcons.sparkles,
                              PreviewFileKind.text => CupertinoIcons.book,
                              _ => CupertinoIcons.doc_richtext,
                            },
                      label: switch (_fileKind) {
                        PreviewFileKind.markdown =>
                          _viewMode == _RichViewMode.rich ? '源码' : '渲染预览',
                        PreviewFileKind.html =>
                          _viewMode == _RichViewMode.rich ? '源码' : '网页预览',
                        PreviewFileKind.svg =>
                          _viewMode == _RichViewMode.rich ? '源码' : '矢量预览',
                        PreviewFileKind.json || PreviewFileKind.xml =>
                          _viewMode == _RichViewMode.rich ? '原始' : '格式化',
                        PreviewFileKind.csv =>
                          _viewMode == _RichViewMode.rich ? '原始' : '表格视图',
                        PreviewFileKind.text =>
                          _viewMode == _RichViewMode.rich ? '行号视图' : '阅读视图',
                        _ => '切换视图',
                      },
                      active: _viewMode == _RichViewMode.rich,
                      onTap: () {
                        setState(() {
                          _viewMode = _viewMode == _RichViewMode.rich
                              ? _RichViewMode.source
                              : _RichViewMode.rich;
                          _recomputeSearchMatches();
                        });
                      },
                    ),
                  ],
                  if (_binary &&
                      _fileKind == PreviewFileKind.office &&
                      _officeArchiveListing != null) ...[
                    const SizedBox(width: 6),
                    _PreviewToolbarPill(
                      icon: CupertinoIcons.archivebox,
                      label: _officeShowArchive ? '返回文档' : '包内容',
                      active: _officeShowArchive,
                      onTap: () {
                        setState(() {
                          _officeShowArchive = !_officeShowArchive;
                          if (_officeShowArchive) _showBinaryHex = false;
                        });
                      },
                    ),
                  ],
                  if (_binary &&
                      _fileKind == PreviewFileKind.office &&
                      _resolvedPath.isNotEmpty &&
                      !_convertingOfficePdf) ...[
                    const SizedBox(width: 6),
                    _PreviewToolbarPill(
                      icon: CupertinoIcons.doc_text_viewfinder,
                      label: (_renderedPdfBytes != null && _renderedPdfBytes!.isNotEmpty)
                          ? (_officePreferPdf ? '文档视图' : 'PDF 视图')
                          : '转 PDF',
                      active: _officePreferPdf && _renderedPdfBytes != null,
                      onTap: () {
                        if (_renderedPdfBytes != null && _renderedPdfBytes!.isNotEmpty) {
                          setState(() {
                            _officePreferPdf = !_officePreferPdf;
                            _officeShowArchive = false;
                            _showBinaryHex = false;
                          });
                        } else {
                          unawaited(_convertOfficeToPdf());
                        }
                      },
                    ),
                  ],
                  if (_showBinaryHex ||
                      (_binary &&
                          _binaryBytes != null &&
                          _binaryBytes!.isNotEmpty &&
                          (_fileKind == PreviewFileKind.binary ||
                              _fileKind == PreviewFileKind.archive ||
                              _fileKind == PreviewFileKind.pdf ||
                              _fileKind == PreviewFileKind.office))) ...[
                    const SizedBox(width: 6),
                    _PreviewToolbarPill(
                      icon: CupertinoIcons.rectangle_grid_3x2,
                      label: _showBinaryHex ? '返回预览' : 'Hex 视图',
                      active: _showBinaryHex,
                      onTap: () {
                        setState(() => _showBinaryHex = !_showBinaryHex);
                      },
                    ),
                  ],
                  if (matchingDiff != null) ...[
                    const SizedBox(width: 6),
                    _PreviewToolbarPill(
                      icon: CupertinoIcons.arrow_left_right,
                      label: showingDiff
                          ? '完整文件'
                          : 'Diff +${matchingDiff.added} -${matchingDiff.removed}',
                      active: showingDiff,
                      onTap: () {
                        setState(() {
                          _viewMode = showingDiff
                              ? (_supportsRichMode ? _RichViewMode.rich : _RichViewMode.source)
                              : _RichViewMode.diff;
                        });
                      },
                    ),
                  ],
                  if (showingCodeLines || showingDiff) ...[
                    const SizedBox(width: 6),
                    _PreviewToolbarPill(
                      icon: CupertinoIcons.search,
                      label: _showSearch && _matchLineIndices.isNotEmpty
                          ? '${_activeMatchCursor + 1}/${_matchLineIndices.length}'
                          : '查找',
                      active: _showSearch,
                      onTap: () {
                        setState(() {
                          _showSearch = !_showSearch;
                          if (!_showSearch) {
                            _searchQuery = '';
                            _searchCtrl.clear();
                            _recomputeSearchMatches();
                          } else {
                            _recomputeSearchMatches();
                          }
                        });
                        if (_showSearch) {
                          if (!_eof && !showingDiff) {
                            unawaited(_loadRemainingForSearch());
                          }
                          WidgetsBinding.instance.addPostFrameCallback((_) {
                            if (mounted) _searchFocus.requestFocus();
                          });
                        }
                      },
                    ),
                    const SizedBox(width: 6),
                    _PreviewToolbarPill(
                      icon: CupertinoIcons.text_alignleft,
                      label: _softWrap ? '自动换行' : '单行',
                      active: _softWrap,
                      onTap: () {
                        setState(() => _softWrap = !_softWrap);
                      },
                    ),
                  ],
                  if (showingFontAdjustable) ...[
                    const SizedBox(width: 6),
                    _FontStepperPill(
                      fontSize: _fontSize,
                      onDecrease: () => _stepFontSize(-1.0),
                      onIncrease: () => _stepFontSize(1.0),
                      onReset: (_fontSize - 12.0).abs() > 0.1
                          ? () => setState(() => _fontSize = 12.0)
                          : null,
                    ),
                  ],
                ],
              ),
            ),
          ),

        // ── Collapsible in-file search bar ────────────────────────────────────
        GrassBagSmoothDisclosure(
          expanded: _showSearch && (showingCodeLines || showingDiff),
          child: Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: Row(
              children: [
                Expanded(
                  child: GrassBagTextField(
                    controller: _searchCtrl,
                    focusNode: _searchFocus,
                    placeholder: (!_eof || _firstLineNumber > 1)
                        ? '在已加载行（第 $_firstLineNumber–${_firstLineNumber + math.max<int>(0, _activeCodeLines.length - 1)} 行）中查找…'
                        : '在文件中查找关键词…',
                    insideGlass: true,
                    fontSize: 12.5,
                    padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 8),
                    prefix: Padding(
                      padding: const EdgeInsets.only(left: 2, right: 6),
                      child: Icon(CupertinoIcons.search, size: 13.5, color: t.text3),
                    ),
                    suffix: _searchQuery.isEmpty
                        ? null
                        : GrassBagSpringTap(
                            pressedScale: 0.88,
                            enablePointerGlow: false,
                            onTap: () {
                              _searchCtrl.clear();
                              setState(() {
                                _searchQuery = '';
                                _recomputeSearchMatches();
                              });
                            },
                            child: Padding(
                              padding: const EdgeInsets.symmetric(horizontal: 6),
                              child: Icon(CupertinoIcons.xmark_circle_fill, size: 14, color: t.text3),
                            ),
                          ),
                    onChanged: (v) {
                      setState(() {
                        _searchQuery = v;
                        _activeMatchCursor = 0;
                        _recomputeSearchMatches();
                      });
                      if (_matchLineIndices.isNotEmpty) {
                        _jumpToMatch(0, haptic: false);
                      }
                    },
                    onSubmitted: (_) => _jumpToMatch(1),
                  ),
                ),
                const SizedBox(width: 6),
                Text(
                  _searchQuery.trim().isEmpty
                      ? ''
                      : (_matchLineIndices.isEmpty
                          ? '0 匹配'
                          : '${_activeMatchCursor + 1}/${_matchLineIndices.length}'),
                  style: TextStyle(
                    fontSize: 11.5,
                    fontWeight: FontWeight.w600,
                    fontFeatures: const [FontFeature.tabularFigures()],
                    color: _matchLineIndices.isEmpty && _searchQuery.trim().isNotEmpty
                        ? t.warn
                        : t.text3,
                  ),
                ),
                const SizedBox(width: 4),
                _MiniNavButton(
                  icon: CupertinoIcons.chevron_up,
                  enabled: _matchLineIndices.isNotEmpty,
                  tooltip: '上一个匹配',
                  onTap: () => _jumpToMatch(-1),
                ),
                const SizedBox(width: 4),
                _MiniNavButton(
                  icon: CupertinoIcons.chevron_down,
                  enabled: _matchLineIndices.isNotEmpty,
                  tooltip: '下一个匹配',
                  onTap: () => _jumpToMatch(1),
                ),
              ],
            ),
          ),
        ),

        // ── Main bounded viewport ─────────────────────────────────────────────
        Expanded(
          child: CustomPaint(
            foregroundPainter: tier == GrassBagGlassTier.solid
                ? null
                : GrassBagFresnelRimPainter(
                    isDark: t.isDark,
                    borderRadius: 16,
                    accent: (showingCodeLines && t.isDark) ? t.primaryHi : null,
                    innerWell: true,
                    frosted: tier == GrassBagGlassTier.frosted,
                    paintTopSheen: false,
                    strokeWidth: 0.8,
                  ),
            child: ClipRSuperellipse(
              borderRadius: BorderRadius.circular(16),
              child: Builder(
                builder: (context) {
                  final predictRichFillWhileLoading = _loading &&
                      (_fileKind == PreviewFileKind.rasterImage ||
                          _fileKind == PreviewFileKind.pdf ||
                          _fileKind == PreviewFileKind.office ||
                          _fileKind == PreviewFileKind.archive ||
                          _fileKind == PreviewFileKind.audio ||
                          _fileKind == PreviewFileKind.video ||
                          _fileKind == PreviewFileKind.binary ||
                          (widget.initialLine == null &&
                              (_fileKind == PreviewFileKind.markdown ||
                                  _fileKind == PreviewFileKind.html ||
                                  _fileKind == PreviewFileKind.svg ||
                                  _supportsPlainTextReading)));
                  final useLightViewportFill = !_editing &&
                      (predictRichFillWhileLoading ||
                          isImage ||
                          (_binary && !showingBinaryHex) ||
                          showingMarkdownRich ||
                          showingHtmlRich ||
                          showingSvgRich ||
                          showingTextRich);
                  return AnimatedContainer(
                    duration: GrassBagMotion.duration(
                      context,
                      const Duration(milliseconds: 185),
                    ),
                    curve: Curves.easeOutCubic,
                    decoration: ShapeDecoration(
                      color: useLightViewportFill ? t.fill1 : t.codeBg,
                      shape: RoundedSuperellipseBorder(
                        borderRadius: BorderRadius.circular(16),
                        side: tier == GrassBagGlassTier.solid
                            ? BorderSide(
                                color: useLightViewportFill
                                    ? t.sep
                                    : (t.isDark
                                        ? Colors.white.withValues(alpha: 0.11)
                                        : t.sep),
                                width: 0.7,
                              )
                            : BorderSide.none,
                      ),
                    ),
                    child: AnimatedSwitcher(
                      duration: GrassBagMotion.duration(
                        context,
                        const Duration(milliseconds: 185),
                      ),
                      switchInCurve: Curves.easeOutCubic,
                      switchOutCurve: Curves.easeInCubic,
                      layoutBuilder: (currentChild, previousChildren) {
                        final curKey = currentChild?.key;
                        return Stack(
                          alignment: Alignment.center,
                          children: [
                            for (final prev in previousChildren)
                              if (prev.key != curKey) prev,
                            if (currentChild != null) currentChild,
                          ],
                        );
                      },
                      child: KeyedSubtree(
                        key: ValueKey(
                          _loading
                              ? 'fp-loading'
                              : (_error != null
                                  ? 'fp-error'
                                  : (_editing
                                      ? 'fp-edit'
                                      : (isImage
                                          ? 'fp-img'
                                          : (_binary
                                              ? (showingBinaryHex
                                                  ? 'fp-hex'
                                                  : 'fp-bin-${_officeShowArchive ? 'arch' : (_officePreferPdf ? 'pdf' : _fileKind.name)}')
                                              : (showingDiff
                                                  ? 'fp-diff'
                                                  : (showingMarkdownRich
                                                      ? 'fp-md'
                                                      : (showingHtmlRich
                                                          ? 'fp-html'
                                                          : (showingSvgRich
                                                              ? 'fp-svg'
                                                              : (showingTextRich
                                                                  ? 'fp-txt'
                                                                  : (showingCsvRich && _csvRows != null
                                                                      ? 'fp-csv'
                                                                      : 'fp-code')))))))))),
                        ),
                        child: _editing
                            ? _buildInlineCodeEditor(context, t: t)
                            : _buildViewportContent(
                                context,
                                t: t,
                                tier: tier,
                                matchingDiff: matchingDiff,
                                isImage: isImage,
                                showingDiff: showingDiff,
                                showingMarkdownRich: showingMarkdownRich,
                                showingHtmlRich: showingHtmlRich,
                                showingSvgRich: showingSvgRich,
                                showingTextRich: showingTextRich,
                                showingCsvRich: showingCsvRich,
                                showingBinaryHex: showingBinaryHex,
                              ),
                      ),
                    ),
                  );
                },
              ),
            ),
          ),
        ),

        // ── Pagination & Load-more bar ────────────────────────────────────────
        GrassBagSmoothDisclosure(
          expanded: _loadMoreError != null,
          child: Padding(
            padding: const EdgeInsets.only(top: 8),
            child: GrassBagStatusBanner(
              tone: GrassBagBannerTone.warn,
              message: '继续加载失败：${_loadMoreError ?? ''}',
              borderRadius: 12,
              padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 7),
            ),
          ),
        ),
        GrassBagSmoothDisclosure(
          expanded: isCodeLike && !showingDiff && _firstLineNumber > 1,
          child: Padding(
            padding: const EdgeInsets.only(top: 8),
            child: GrassBagSecondaryGlassButton(
              label: _loadingEarlier
                  ? '正在加载上方行…'
                  : '加载上方行（第 1–${_firstLineNumber - 1} 行）',
              icon: CupertinoIcons.chevron_up,
              height: 36,
              tier: tier,
              insideGlass: true,
              accentForeground: true,
              enabled: !_loadingEarlier,
              onTap: _loadingEarlier ? null : _loadEarlier,
            ),
          ),
        ),
        GrassBagSmoothDisclosure(
          expanded: isCodeLike && !showingDiff && !_eof,
          child: Padding(
            padding: const EdgeInsets.only(top: 8),
            child: GrassBagSecondaryGlassButton(
              label: _loadingMore
                  ? '正在加载更多行…'
                  : (_loadMoreError != null
                      ? '重试加载（第 $_nextOffset 行起）'
                      : (_totalLines != null
                          ? '加载下 400 行（已加载 ${_lines.length} / $_totalLines 行）'
                          : '加载下 400 行（从第 $_nextOffset 行起）')),
              icon: _loadMoreError != null ? CupertinoIcons.refresh : CupertinoIcons.chevron_down,
              height: 36,
              tier: tier,
              insideGlass: true,
              accentForeground: true,
              enabled: !_loadingMore,
              onTap: _loadingMore ? null : _loadMore,
            ),
          ),
        ),

        // ── Interactive Line-Range Selection Bar ──────────────────────────────
        GrassBagSmoothDisclosure(
          expanded: showingCodeLines && _resolvedPath.isNotEmpty && _pickedLineStart != null,
          child: _pickedLineStart == null
              ? const SizedBox.shrink()
              : Padding(
                  padding: const EdgeInsets.only(top: 8),
                  child: GrassBagFresnelGlassSurface(
                    borderRadius: 12,
                    innerWell: true,
                    tintColor: t.primarySoft,
                    padding: const EdgeInsets.fromLTRB(10, 5, 6, 5),
                    child: Row(
                      children: [
                        Icon(CupertinoIcons.text_badge_checkmark, size: 13.5, color: t.primary),
                        const SizedBox(width: 6),
                        Expanded(
                          child: Text(
                            _pickedLineEnd != null && _pickedLineEnd! > _pickedLineStart!
                                ? '已选第 $_pickedLineStart–$_pickedLineEnd 行（点击左侧行号可重新选范围）'
                                : '已选第 $_pickedLineStart 行（再点另一行号可选区间）',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 11.5,
                              fontWeight: FontWeight.w600,
                              color: t.primary,
                            ),
                          ),
                        ),
                        GrassBagSpringTap(
                          key: const ValueKey('preview-clear-line-range-btn'),
                          pressedScale: 0.9,
                          enablePointerGlow: false,
                          onTap: _clearPickedLineRange,
                          child: Padding(
                            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                            child: Text(
                              '清除选行',
                              style: TextStyle(
                                fontSize: 11.5,
                                fontWeight: FontWeight.w600,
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

        // ── Mobile Coding Symbol Bar (shown smoothly in Edit Mode) ────────────
        GrassBagSmoothDisclosure(
          expanded: _editing && !_loading && !_binary && _error == null,
          fade: false,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const SizedBox(height: 8),
              SizedBox(
                height: 36,
                child: ListView(
                  scrollDirection: Axis.horizontal,
                  physics: const BouncingScrollPhysics(),
                  children: [
                    for (final sym in const <(String, String, int)>[
                      ('Tab', '  ', 0),
                      ('{ }', '{}', 1),
                      ('( )', '()', 1),
                      ('[ ]', '[]', 1),
                      ('< >', '<>', 1),
                      ('=', ' = ', 0),
                      (';', ';', 0),
                      (':', ': ', 0),
                      ('"', '""', 1),
                      ("'", "''", 1),
                      ('/', '/', 0),
                      ('=>', ' => ', 0),
                    ])
                      Padding(
                        padding: const EdgeInsets.only(right: 6),
                        child: GrassBagSpringTap(
                          pressedScale: 0.92,
                          enablePointerGlow: false,
                          onTap: () => _insertCodingSymbol(sym.$2, cursorBack: sym.$3),
                          child: GrassBagFresnelGlassSurface(
                            borderRadius: 10,
                            innerWell: true,
                            interactive: true,
                            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                            child: Text(
                              sym.$1,
                              style: TextStyle(
                                fontFamily: 'monospace',
                                fontSize: 12,
                                fontWeight: FontWeight.w700,
                                color: t.text,
                              ),
                            ),
                          ),
                        ),
                      ),
                    ValueListenableBuilder<UndoHistoryValue>(
                      valueListenable: _editUndoCtrl,
                      builder: (_, undoVal, __) => Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Padding(
                            padding: const EdgeInsets.only(right: 6),
                            child: GrassBagSpringTap(
                              enabled: undoVal.canUndo,
                              pressedScale: 0.92,
                              onTap: () => _editUndoCtrl.undo(),
                              child: GrassBagFresnelGlassSurface(
                                borderRadius: 10,
                                innerWell: true,
                                interactive: undoVal.canUndo,
                                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                                child: Icon(
                                  CupertinoIcons.arrow_uturn_left,
                                  size: 13.5,
                                  color: undoVal.canUndo ? t.text : t.text3,
                                ),
                              ),
                            ),
                          ),
                          GrassBagSpringTap(
                            enabled: undoVal.canRedo,
                            pressedScale: 0.92,
                            onTap: () => _editUndoCtrl.redo(),
                            child: GrassBagFresnelGlassSurface(
                              borderRadius: 10,
                              innerWell: true,
                              interactive: undoVal.canRedo,
                              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                              child: Icon(
                                CupertinoIcons.arrow_uturn_right,
                                size: 13.5,
                                color: undoVal.canRedo ? t.text : t.text3,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),

        // ── Pinned Footer Actions (never auto-pops on copy!) ──────────────────
        const SizedBox(height: 10),
        if (_editing)
          Row(
            children: [
              Expanded(
                child: GrassBagSecondaryGlassButton(
                  label: '取消编辑',
                  icon: CupertinoIcons.xmark,
                  height: 38,
                  tier: tier,
                  insideGlass: true,
                  enabled: !_savingEdit,
                  onTap: _savingEdit ? null : () => unawaited(_exitEditMode()),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: GrassBagPrimaryGlassButton(
                  key: const ValueKey('preview-save-edit-btn'),
                  label: _savingEdit ? '正在保存…' : '保存修改',
                  icon: CupertinoIcons.checkmark_alt,
                  height: 38,
                  tier: tier,
                  insideGlass: true,
                  enabled: !_savingEdit && _editDirty,
                  onTap: (!_savingEdit && _editDirty) ? _saveEditedFile : null,
                ),
              ),
            ],
          )
        else
        Row(
          children: [
            if (_resolvedPath.isNotEmpty) ...[
              () {
                final startL = _pickedLineStart;
                final endL = _pickedLineEnd;
                final rangeTag = startL != null
                    ? ((endL != null && endL > startL) ? 'L$startL-$endL' : 'L$startL')
                    : '';
                final citeLabel = _citedFlash
                    ? '已引用'
                    : (rangeTag.isNotEmpty
                        ? (widget.onApplyReference != null ? '更新 $rangeTag' : '引用 $rangeTag')
                        : (widget.onApplyReference != null ? '引用整份文件' : '引用'));
                return GrassBagSecondaryGlassButton(
                  key: const ValueKey('preview-cite-file-btn'),
                  label: citeLabel,
                  icon: _citedFlash ? CupertinoIcons.checkmark : CupertinoIcons.at,
                  padding: const EdgeInsets.symmetric(horizontal: 11),
                  height: 38,
                  tier: tier,
                  insideGlass: true,
                  accentForeground: true,
                  onTap: _insertPathReference,
                );
              }(),
              const SizedBox(width: 8),
            ],
            if (isImage) ...[
              Expanded(
                child: GrassBagSecondaryGlassButton(
                  label: '分享',
                  icon: CupertinoIcons.share,
                  height: 38,
                  tier: tier,
                  insideGlass: true,
                  onTap: _shareOrExport,
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: GrassBagPrimaryGlassButton(
                  label: _savingImage
                      ? '保存中…'
                      : (_savedImageFlash ? '已保存' : '保存图片'),
                  icon: _savedImageFlash
                      ? CupertinoIcons.checkmark
                      : CupertinoIcons.arrow_down_to_line,
                  height: 38,
                  tier: tier,
                  insideGlass: true,
                  enabled: !_savingImage,
                  onTap: _savingImage ? null : _saveImageToGallery,
                ),
              ),
            ] else ...[
              Expanded(
                child: GrassBagSecondaryGlassButton(
                  label: '分享 / 导出',
                  icon: CupertinoIcons.share,
                  height: 38,
                  tier: tier,
                  insideGlass: true,
                  enabled: !_loading && _error == null,
                  onTap: (_loading || _error != null) ? null : _shareOrExport,
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: GrassBagPrimaryGlassButton(
                  label: copyBtnLabel,
                  icon: _copiedFlash ? CupertinoIcons.checkmark : CupertinoIcons.doc_on_doc,
                  height: 38,
                  tier: tier,
                  insideGlass: true,
                  enabled: !_loading && _error == null,
                  onTap: (_loading || _error != null)
                      ? null
                      : () {
                          final copyText = _binary
                              ? (binaryCopyText ??
                                  (_resolvedPath.isNotEmpty ? _resolvedPath : widget.source.name))
                              : (showingDiff ? matchingDiff.unifiedDiff : _activeCopyText);
                          Clipboard.setData(ClipboardData(text: copyText));
                          _triggerCopiedFlash(
                            _binary
                                ? (showingBinaryHex
                                    ? '已复制 Hex 字节转储'
                                    : (binaryCopyText != null
                                        ? (_fileKind == PreviewFileKind.archive
                                            ? '已复制压缩包目录清单'
                                            : '已复制文档文本')
                                        : '已复制路径'))
                                : (showingDiff
                                    ? '已复制 Diff'
                                    : (_eof ? '已复制文件内容' : '已复制已加载片段')),
                          );
                        },
                ),
              ),
            ],
          ],
        ),
      ],
    ),
    );
  }

  Widget _buildInlineCodeEditor(BuildContext context, {required GrassBagTokens t}) {
    return Container(
      color: t.codeBg,
      padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
      child: TextField(
        controller: _editCtrl,
        focusNode: _editFocus,
        undoController: _editUndoCtrl,
        maxLines: null,
        expands: true,
        keyboardType: TextInputType.multiline,
        textAlignVertical: TextAlignVertical.top,
        autocorrect: false,
        enableSuggestions: false,
        smartDashesType: SmartDashesType.disabled,
        smartQuotesType: SmartQuotesType.disabled,
        contextMenuBuilder: buildGrassBagEditableContextMenu,
        style: TextStyle(
          fontFamily: 'monospace',
          fontSize: _fontSize,
          height: 1.52,
          color: t.codeFg,
        ),
        cursorColor: t.primaryHi,
        decoration: const InputDecoration(
          border: InputBorder.none,
          isCollapsed: true,
          contentPadding: EdgeInsets.zero,
        ),
        onChanged: (_) {
          if (!_editDirty) {
            setState(() => _editDirty = true);
          }
        },
      ),
    );
  }

  Widget _buildViewportContent(
    BuildContext context, {
    required GrassBagTokens t,
    required GrassBagGlassTier tier,
    required WorkspaceDiffRecord? matchingDiff,
    required bool isImage,
    required bool showingDiff,
    required bool showingMarkdownRich,
    required bool showingHtmlRich,
    required bool showingSvgRich,
    required bool showingTextRich,
    required bool showingCsvRich,
    required bool showingBinaryHex,
  }) {
    if (_loading) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            GrassBagActivityIndicator(
              radius: 11,
              color: t.isDark ? Colors.white70 : t.primary,
            ),
            const SizedBox(height: 10),
            Text(
              '正在读取 ${widget.source.name}…',
              style: TextStyle(fontSize: 12.5, color: t.text3),
            ),
          ],
        ),
      );
    }

    if (_error != null) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(20),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(CupertinoIcons.exclamationmark_triangle, size: 28, color: t.err),
              const SizedBox(height: 8),
              Text(
                _error!,
                textAlign: TextAlign.center,
                style: TextStyle(
                  fontSize: 12.5,
                  height: 1.45,
                  color: t.isDark ? const Color(0xFFFF8582) : t.err,
                ),
              ),
              const SizedBox(height: 12),
              GrassBagSecondaryGlassButton(
                label: '重新加载',
                icon: CupertinoIcons.refresh,
                height: 34,
                tier: tier,
                insideGlass: true,
                onTap: _loadInitial,
              ),
            ],
          ),
        ),
      );
    }

    if (isImage) {
      final bytes = _imageBytes!;
      return _PreviewInteractiveImageStage(
        bytes: bytes,
        name: widget.source.name,
        mimeType: widget.source.mimeType,
        heroTag: 'file-preview-img-${widget.source.path ?? widget.source.name}-${bytes.length}',
        isDark: t.isDark,
        errColor: t.err,
      );
    }

    if (_binary) {
      if (showingBinaryHex) {
        final bytes = _binaryBytes!;
        return BinaryHexInspectorPane(
          bytes: bytes,
          magicLabel: detectBinaryMagicLabel(bytes, filename: _effectiveName),
          fontSize: _fontSize,
        );
      }

      // 1. Archive Browser (ZIP / TAR / TAR.GZ / GZIP / 7z / RAR)
      if (_fileKind == PreviewFileKind.archive && _archiveListing != null) {
        return ArchiveBrowserPreviewPane(
          listing: _archiveListing!,
          archiveName: widget.source.name,
          onExtractEntry: _extractArchiveEntry,
          onOpenExtracted: _openExtractedArchiveEntry,
          onShare: () => unawaited(_shareOrExport()),
        );
      }

      // 2. Audio / Video Inline Player
      if ((_fileKind == PreviewFileKind.audio || _fileKind == PreviewFileKind.video) &&
          _binaryBytes != null &&
          _binaryBytes!.isNotEmpty) {
        return MediaWebPreviewPane(
          bytes: _binaryBytes!,
          filename: widget.source.name,
          mimeType: widget.source.mimeType ?? '',
          isVideo: _fileKind == PreviewFileKind.video,
          isDark: t.isDark,
          onShare: () => unawaited(_shareOrExport()),
        );
      }

      // 3. Native PDF Viewer (direct PDF or converted Office PDF)
      final isPdf = _isPdfDocument;
      final isOffice = _isOfficeDocument;
      final pdfReady = _renderedPdfBytes != null && _renderedPdfBytes!.isNotEmpty;
      if (isPdf && pdfReady) {
        return NativePdfPreviewPane(
          pdfBytes: _renderedPdfBytes!,
          filename: widget.source.name,
          estimatedPageCount: _pdfPageCount,
          onSharePdf: () => unawaited(_sharePdfBytes(_renderedPdfBytes!)),
        );
      }

      // 4. Native Office Preview (DOCX / XLSX / PPTX / RTF) + optional ZIP / PDF views
      if (isOffice) {
        if (_officeShowArchive && _officeArchiveListing != null) {
          return ArchiveBrowserPreviewPane(
            listing: _officeArchiveListing!,
            archiveName: widget.source.name,
            onExtractEntry: _extractArchiveEntry,
            onOpenExtracted: _openExtractedArchiveEntry,
            onShare: () => unawaited(_shareOrExport()),
          );
        }
        if (pdfReady && (_officePreferPdf || !_hasNativeOfficePreview)) {
          return NativePdfPreviewPane(
            pdfBytes: _renderedPdfBytes!,
            filename: widget.source.name,
            estimatedPageCount: _pdfPageCount,
            onSharePdf: () => unawaited(_sharePdfBytes(_renderedPdfBytes!)),
          );
        }
        if (_officeDocxMarkdown != null && _officeDocxMarkdown!.isNotEmpty) {
          return _RichMarkdownPreviewPane(
            markdown: _officeDocxMarkdown!,
            fontSize: _fontSize,
            currentWorkspacePath: _resolvedPath,
            onQuoteSelectedText: _quoteRichSnippetToChat,
          );
        }
        if (_officeXlsxSheets != null && _officeXlsxSheets!.isNotEmpty) {
          return XlsxWorkbookPreviewPane(
            sheets: _officeXlsxSheets!,
            tableBuilder: (rows) => _CompactTableCard(rows: rows),
            onQuoteSelectedText: _quoteRichSnippetToChat,
          );
        }
        if (_officePptxSlides != null && _officePptxSlides!.isNotEmpty) {
          return PptxDeckPreviewPane(
            slides: _officePptxSlides!,
            fontSize: _fontSize,
            onQuoteSelectedText: _quoteRichSnippetToChat,
          );
        }
        if (_officeRtfText != null && _officeRtfText!.isNotEmpty) {
          return PlainTextReadingPane(
            text: _officeRtfText!,
            fontSize: _fontSize,
            onQuoteSelectedText: _quoteRichSnippetToChat,
          );
        }
      }

      // 5. Generic Binary / Office Conversion Fallback Card
      final sizeDesc = _byteSize != null ? formatPreviewBytes(_byteSize!) : '';
      final magicDesc = (_binaryBytes != null && _binaryBytes!.isNotEmpty)
          ? detectBinaryMagicLabel(_binaryBytes!, filename: _effectiveName)
          : '';
      final metaLine = [
        if (magicDesc.isNotEmpty) magicDesc,
        if (sizeDesc.isNotEmpty) sizeDesc,
      ].join(' · ');

      return Center(
        child: Padding(
          padding: const EdgeInsets.all(20),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                previewFileIcon(_effectiveName, mimeType: widget.source.mimeType),
                size: 38,
                color: isOffice ? t.primary : t.text3,
              ),
              const SizedBox(height: 10),
              Text(
                isOffice
                    ? (_convertingOfficePdf ? '正在通过 DSH 桥转换 Office 为 PDF…' : 'Office 文档')
                    : '二进制文件',
                style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600, color: t.text),
              ),
              if (metaLine.isNotEmpty) ...[
                const SizedBox(height: 4),
                Text(
                  metaLine,
                  textAlign: TextAlign.center,
                  style: TextStyle(fontSize: 12, color: t.text2),
                ),
              ],
              const SizedBox(height: 8),
              if (_convertingOfficePdf)
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 10),
                  child: GrassBagActivityIndicator(radius: 10, color: t.primary),
                )
              else if (isOffice && _officePdfError != null) ...[
                Text(
                  _officePdfError!,
                  textAlign: TextAlign.center,
                  style: TextStyle(fontSize: 12, color: t.text3),
                ),
                const SizedBox(height: 10),
                GrassBagPrimaryGlassButton(
                  label: '重试转 PDF',
                  icon: CupertinoIcons.arrow_clockwise,
                  height: 36,
                  tier: tier,
                  onTap: () => unawaited(_convertOfficeToPdf()),
                ),
              ] else ...[
                Text(
                  _binaryBytes != null && _binaryBytes!.isNotEmpty
                      ? '可切换顶部「Hex 视图」查看二进制头信息，或点击下方「分享 / 导出」使用外部应用打开'
                      : (_resolvedPath.isNotEmpty
                          ? '可点击下方「分享 / 导出」下载原文件或引用路径到对话检查'
                          : '可点击下方「分享 / 导出」使用外部应用打开'),
                  textAlign: TextAlign.center,
                  style: TextStyle(fontSize: 12, color: t.text3),
                ),
                if (_binaryBytes != null && _binaryBytes!.isNotEmpty) ...[
                  const SizedBox(height: 12),
                  GrassBagSecondaryGlassButton(
                    label: '查看 Hex 字节信息',
                    icon: CupertinoIcons.rectangle_grid_3x2,
                    height: 36,
                    tier: tier,
                    insideGlass: true,
                    onTap: () => setState(() => _showBinaryHex = true),
                  ),
                ],
              ],
            ],
          ),
        ),
      );
    }

    if (showingDiff && matchingDiff != null) {
      final activeMatchLine = _matchLineIndices.isNotEmpty
          ? _matchLineIndices[_activeMatchCursor.clamp(0, _matchLineIndices.length - 1)]
          : -1;
      return _InlineDiffPreviewPane(
        record: matchingDiff,
        fontSize: _fontSize,
        softWrap: _softWrap,
        searchQuery: _searchQuery,
        activeMatchLine: activeMatchLine,
        scrollController: _vScrollCtrl,
        onQuoteSelectedText: _quoteRichSnippetToChat,
      );
    }

    if (showingHtmlRich) {
      return HtmlWebPreviewPane(html: _rawText, isDark: t.isDark);
    }

    if (showingSvgRich) {
      return SvgVectorPreviewPane(svgMarkup: _rawText, isDark: t.isDark);
    }

    if (showingMarkdownRich) {
      return _RichMarkdownPreviewPane(
        markdown: _rawText,
        fontSize: _fontSize,
        currentWorkspacePath: _resolvedPath,
        onQuoteSelectedText: _quoteRichSnippetToChat,
      );
    }

    if (showingTextRich) {
      return PlainTextReadingPane(
        text: _rawText,
        fontSize: _fontSize,
        onQuoteSelectedText: _quoteRichSnippetToChat,
      );
    }

    if (showingCsvRich && _csvRows != null) {
      return _CsvTablePreviewPane(
        rows: _csvRows!,
        onQuoteSelectedText: _quoteRichSnippetToChat,
      );
    }

    final lines = _activeCodeLines;
    if (lines.isEmpty) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(CupertinoIcons.doc, size: 28, color: t.text3),
            const SizedBox(height: 8),
            Text(
              '空文件（0 行）',
              style: TextStyle(fontSize: 13, fontWeight: FontWeight.w500, color: t.text3),
            ),
          ],
        ),
      );
    }

    return LayoutBuilder(
      builder: (ctx, box) {
        final textScaler = MediaQuery.textScalerOf(ctx);
        final lineExtent = _lineExtentFor(ctx);
        final maxLineNum = _firstLineNumber + lines.length - 1;
        final digits = math.max(2, maxLineNum.toString().length);
        final gutterW = (digits * textScaler.scale(_fontSize * 0.62) + 16.0)
            .ceilToDouble()
            .clamp(32.0, 78.0);
        final availW = box.maxWidth.isFinite ? box.maxWidth : 320.0;
        final matchBg = t.isDark ? const Color(0xCC9A6700) : const Color(0xFFFFE58F);
        final matchFg = t.isDark ? Colors.white : const Color(0xFF1F2937);
        final activeMatchLine = _matchLineIndices.isNotEmpty
            ? _matchLineIndices[_activeMatchCursor.clamp(0, _matchLineIndices.length - 1)]
            : -1;
        final usePrettyLines =
            (_fileKind == PreviewFileKind.json || _fileKind == PreviewFileKind.xml) &&
                _viewMode == _RichViewMode.rich;
        final effectiveBlockStates = usePrettyLines ? const <bool>[] : _blockCommentStates;
        if (!_lineRangeInitialized) {
          _lineRangeInitialized = true;
          if (widget.onApplyReference != null && widget.initialLine != null) {
            _pickedLineStart = widget.initialLine;
            _pickedLineEnd = widget.highlightEndLine ?? widget.initialLine;
          }
        }
        final targetStart = _pickedLineStart ??
            (widget.onApplyReference != null ? null : widget.initialLine);
        final targetEnd = _pickedLineStart != null
            ? (_pickedLineEnd ?? _pickedLineStart)
            : (widget.onApplyReference != null ? null : (widget.highlightEndLine ?? targetStart));

        Widget buildLineRow(int idx, {required bool wrap}) {
          final realLineNum = _firstLineNumber + idx;
          final isAnchorHighlighted = targetStart != null &&
              targetEnd != null &&
              realLineNum >= targetStart &&
              realLineNum <= targetEnd;
          final isActiveSearchRow = idx == activeMatchLine;
          final rowBg = isActiveSearchRow
              ? t.warn.withValues(alpha: t.isDark ? 0.22 : 0.18)
              : (isAnchorHighlighted
                  ? t.primary.withValues(alpha: t.isDark ? 0.20 : 0.13)
                  : null);
          final inBlock = idx < effectiveBlockStates.length ? effectiveBlockStates[idx] : false;
          final highlighted = highlightCodeLineIncremental(
            lines[idx],
            _lang,
            isDark: t.isDark,
            fontSize: _fontSize,
            height: 1.52,
            inBlockComment: inBlock,
            searchQuery: _searchQuery,
            matchBg: matchBg,
            matchFg: matchFg,
          );

          return Container(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 0.5),
            decoration: BoxDecoration(
              color: rowBg,
              border: isAnchorHighlighted
                  ? Border(left: BorderSide(color: t.primary, width: 2.5))
                  : null,
            ),
            child: Row(
              crossAxisAlignment: wrap ? CrossAxisAlignment.start : CrossAxisAlignment.center,
              children: [
                SelectionContainer.disabled(
                  child: GestureDetector(
                    key: ValueKey('preview-gutter-line-$realLineNum'),
                    behavior: HitTestBehavior.opaque,
                    onTap: _resolvedPath.isNotEmpty
                        ? () => _handleGutterLineTap(realLineNum)
                        : null,
                    child: SizedBox(
                      width: gutterW,
                      child: Padding(
                        padding: const EdgeInsets.only(right: 10),
                        child: Text(
                          '$realLineNum',
                          textAlign: TextAlign.right,
                          style: TextStyle(
                            fontFamily: 'monospace',
                            fontSize: math.max(9.5, _fontSize - 1.5),
                            height: 1.52,
                            fontWeight: isAnchorHighlighted ? FontWeight.w700 : FontWeight.w400,
                            fontFeatures: const [FontFeature.tabularFigures()],
                            color: isAnchorHighlighted
                                ? (t.isDark ? t.primaryHi : t.primary)
                                : t.text3.withValues(alpha: 0.56),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
                Expanded(
                  child: Text.rich(
                    highlighted.span,
                    softWrap: wrap,
                    maxLines: wrap ? null : 1,
                    overflow: wrap ? TextOverflow.clip : TextOverflow.visible,
                  ),
                ),
              ],
            ),
          );
        }

        final codeMenuBuilder = buildGrassBagSelectableContextMenuWithQuote(
          onQuoteSelectedText: _insertSelectedCodeReference,
          getSelectedText: () => _selectedCodeText,
          quoteLabel: '引用选中代码',
        );

        if (_softWrap) {
          return NotificationListener<ScrollNotification>(
            onNotification: (n) {
              if (!_eof &&
                  !_loadingMore &&
                  _loadMoreError == null &&
                  n.metrics.axis == Axis.vertical &&
                  n.metrics.pixels >= n.metrics.maxScrollExtent - 320) {
                unawaited(_loadMore());
              }
              return false;
            },
            child: SelectionArea(
              onSelectionChanged: (content) {
                _selectedCodeText = content?.plainText ?? '';
              },
              contextMenuBuilder: codeMenuBuilder,
              child: MediaQuery.removePadding(
                context: context,
                removeTop: true,
                removeBottom: true,
                removeLeft: true,
                removeRight: true,
                child: Scrollbar(
                  controller: _vScrollCtrl,
                  notificationPredicate: (n) => n.metrics.axis == Axis.vertical,
                  child: ListView.builder(
                    controller: _vScrollCtrl,
                    keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.manual,
                    padding: const EdgeInsets.symmetric(vertical: 8),
                    itemCount: lines.length,
                    physics: const BouncingScrollPhysics(),
                    itemBuilder: (_, idx) => buildLineRow(idx, wrap: true),
                  ),
                ),
              ),
            ),
          );
        }

        // CRITICAL: SelectionArea is placed OUTSIDE horizontal SingleChildScrollView
        // so Android horizontal swipe NEVER gets stolen by SelectableRegion!
        // Place the vertical Scrollbar OUTSIDE the horizontal scroller so wide source files
        // never push the vertical scrollbar off-screen!
        final activeMaxLinePx = (_fileKind == PreviewFileKind.json &&
                _viewMode == _RichViewMode.rich &&
                _prettyJsonMaxLinePx != null)
            ? _prettyJsonMaxLinePx!
            : ((_fileKind == PreviewFileKind.xml &&
                    _viewMode == _RichViewMode.rich &&
                    _prettyXmlMaxLinePx != null)
                ? _prettyXmlMaxLinePx!
                : _maxLinePx);
        final fontScaleRatio = textScaler.scale(_fontSize) / 12.0;
        final scaledMaxCodePx = (activeMaxLinePx * fontScaleRatio).clamp(160.0, 12000.0);
        final contentW = math.max(availW, scaledMaxCodePx + gutterW + 36.0);

        return SelectionArea(
          onSelectionChanged: (content) {
            _selectedCodeText = content?.plainText ?? '';
          },
          contextMenuBuilder: codeMenuBuilder,
          child: MediaQuery.removePadding(
            context: context,
            removeTop: true,
            removeBottom: true,
            removeLeft: true,
            removeRight: true,
            child: Scrollbar(
              controller: _vScrollCtrl,
              notificationPredicate: (n) => n.metrics.axis == Axis.vertical,
              child: Scrollbar(
                controller: _hScrollCtrl,
                notificationPredicate: (n) => n.metrics.axis == Axis.horizontal,
                child: SingleChildScrollView(
                  controller: _hScrollCtrl,
                  scrollDirection: Axis.horizontal,
                  physics: const BouncingScrollPhysics(),
                  child: SizedBox(
                    width: contentW,
                    height: box.maxHeight,
                    child: NotificationListener<ScrollNotification>(
                      onNotification: (n) {
                        if (!_eof &&
                            !_loadingMore &&
                            _loadMoreError == null &&
                            n.metrics.axis == Axis.vertical &&
                            n.metrics.pixels >= n.metrics.maxScrollExtent - 320) {
                          unawaited(_loadMore());
                        }
                        return false;
                      },
                      child: ListView.builder(
                        controller: _vScrollCtrl,
                        keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.manual,
                        padding: const EdgeInsets.fromLTRB(0, 8, 0, 14),
                        itemCount: lines.length,
                        itemExtent: lineExtent,
                    physics: const BouncingScrollPhysics(),
                    itemBuilder: (_, idx) => buildLineRow(idx, wrap: false),
                  ),
                  ),
                ),
              ),
            ),
          ),
          ),
        );
      },
    );
  }
}

class _SubtleCheckerboardPainter extends CustomPainter {
  const _SubtleCheckerboardPainter({required this.isDark});
  final bool isDark;

  @override
  void paint(Canvas canvas, Size size) {
    const sq = 14.0;
    final c1 = isDark ? const Color(0xFF1A1F29) : const Color(0xFFE7EBF2);
    final c2 = isDark ? const Color(0xFF232A37) : const Color(0xFFD5DCE7);
    final p1 = Paint()..color = c1;
    final p2 = Paint()..color = c2;
    canvas.drawRect(Offset.zero & size, p1);
    final cols = (size.width / sq).ceil();
    final rows = (size.height / sq).ceil();
    for (var r = 0; r < rows; r++) {
      for (var c = (r.isEven ? 0 : 1); c < cols; c += 2) {
        canvas.drawRect(Rect.fromLTWH(c * sq, r * sq, sq, sq), p2);
      }
    }
  }

  @override
  bool shouldRepaint(covariant _SubtleCheckerboardPainter old) => old.isDark != isDark;
}

class _PreviewToolbarPill extends StatelessWidget {
  const _PreviewToolbarPill({
    required this.icon,
    required this.label,
    required this.onTap,
    this.active = false,
  });

  final IconData icon;
  final String label;
  final VoidCallback onTap;
  final bool active;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final fg = active ? (t.isDark ? t.primaryHi : t.primary) : t.text2;
    return GrassBagSpringTap(
      onTap: onTap,
      pressedScale: 0.94,
      enablePointerGlow: false,
      haptic: true,
      child: GrassBagFresnelGlassSurface(
        isPill: true,
        innerWell: true,
        interactive: false,
        tintColor: active ? t.primarySoft : null,
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 12, color: fg),
            const SizedBox(width: 4.5),
            Text(
              label,
              style: TextStyle(
                fontSize: 11.4,
                fontWeight: FontWeight.w600,
                color: fg,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _PreviewInteractiveImageStage extends StatefulWidget {
  const _PreviewInteractiveImageStage({
    required this.bytes,
    required this.name,
    required this.mimeType,
    required this.heroTag,
    required this.isDark,
    required this.errColor,
  });

  final Uint8List bytes;
  final String name;
  final String? mimeType;
  final Object heroTag;
  final bool isDark;
  final Color errColor;

  @override
  State<_PreviewInteractiveImageStage> createState() =>
      _PreviewInteractiveImageStageState();
}

class _PreviewInteractiveImageStageState extends State<_PreviewInteractiveImageStage>
    with SingleTickerProviderStateMixin {
  final TransformationController _ctrl = TransformationController();
  late final AnimationController _zoomCtrl;
  late final CurvedAnimation _zoomCurve;
  Animation<Matrix4>? _zoomAnim;
  Offset _doubleTapPos = Offset.zero;
  Size _viewportSize = Size.zero;
  late GrassBagImagePreviewSurface _surface;
  bool _hudVisible = true;
  double _verticalDismissDy = 0.0;
  int _activePointers = 0;

  @override
  void initState() {
    super.initState();
    _surface = widget.isDark
        ? GrassBagImagePreviewSurface.darkGrid
        : GrassBagImagePreviewSurface.lightGrid;
    _zoomCtrl = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 220),
    )..addListener(() {
        final anim = _zoomAnim;
        if (anim != null) _ctrl.value = anim.value;
      });
    _zoomCurve = CurvedAnimation(parent: _zoomCtrl, curve: Curves.easeOutCubic);
  }

  @override
  void dispose() {
    _zoomCurve.dispose();
    _zoomCtrl.dispose();
    _ctrl.dispose();
    super.dispose();
  }

  void _animateTo(Matrix4 end) {
    if (mounted && MediaQuery.disableAnimationsOf(context)) {
      _ctrl.value = end;
      return;
    }
    _zoomAnim = Matrix4Tween(begin: Matrix4.copy(_ctrl.value), end: end)
        .animate(_zoomCurve);
    _zoomCtrl.forward(from: 0.0);
  }

  void _handleDoubleTap() {
    if (_ctrl.value.getMaxScaleOnAxis() > 1.05) {
      _animateTo(Matrix4.identity());
      return;
    }
    const targetScale = 2.4;
    var tx = -_doubleTapPos.dx * (targetScale - 1.0);
    var ty = -_doubleTapPos.dy * (targetScale - 1.0);
    if (_viewportSize.width > 0 && _viewportSize.height > 0) {
      tx = tx.clamp(-_viewportSize.width * (targetScale - 1.0), 0.0);
      ty = ty.clamp(-_viewportSize.height * (targetScale - 1.0), 0.0);
    }
    _animateTo(
      Matrix4.identity()
        ..translateByDouble(tx, ty, 0.0, 1.0)
        ..scaleByDouble(targetScale, targetScale, 1.0, 1.0),
    );
  }

  @override
  Widget build(BuildContext context) {
    final tier = resolveAmbientGlassTier(context);
    final appTokens = GrassBagTokens.of(context);
    final surfaceTokens = GrassBagTokens.resolve(
      appTokens.accent,
      _surface.isLight ? Brightness.light : Brightness.dark,
    );
    return LayoutBuilder(
      builder: (ctx, box) {
        _viewportSize = box.biggest;
        return Stack(
          fit: StackFit.expand,
          children: [
            RepaintBoundary(
              child: switch (_surface) {
                GrassBagImagePreviewSurface.dark => const SizedBox.expand(
                    child: ColoredBox(color: Color(0xFF0A0E15)),
                  ),
                GrassBagImagePreviewSurface.light => const SizedBox.expand(
                    child: ColoredBox(color: Color(0xFFF5F7FB)),
                  ),
                GrassBagImagePreviewSurface.darkGrid => const SizedBox.expand(
                    child: CustomPaint(
                      painter: _SubtleCheckerboardPainter(isDark: true),
                    ),
                  ),
                GrassBagImagePreviewSurface.lightGrid => const SizedBox.expand(
                    child: CustomPaint(
                      painter: _SubtleCheckerboardPainter(isDark: false),
                    ),
                  ),
              },
            ),
            Listener(
              onPointerDown: (_) => _activePointers++,
              onPointerUp: (_) => _activePointers = math.max(0, _activePointers - 1),
              onPointerCancel: (_) => _activePointers = math.max(0, _activePointers - 1),
              child: GestureDetector(
                behavior: HitTestBehavior.translucent,
                onTap: () => setState(() => _hudVisible = !_hudVisible),
                onDoubleTapDown: (d) => _doubleTapPos = d.localPosition,
                onDoubleTap: _handleDoubleTap,
                onVerticalDragUpdate: (d) {
                  if (_activePointers > 1 || _ctrl.value.getMaxScaleOnAxis() > 1.03) return;
                  setState(() {
                    _verticalDismissDy = (_verticalDismissDy + d.delta.dy).clamp(-90.0, 260.0);
                  });
                },
                onVerticalDragEnd: (d) {
                  final vel = d.primaryVelocity ?? 0.0;
                  if (_activePointers <= 1 &&
                      _ctrl.value.getMaxScaleOnAxis() <= 1.03 &&
                      (_verticalDismissDy > 82.0 || vel > 650.0)) {
                    Navigator.of(context).maybePop();
                    return;
                  }
                  if (_verticalDismissDy != 0.0) {
                    setState(() => _verticalDismissDy = 0.0);
                  }
                },
                onVerticalDragCancel: () {
                  if (_verticalDismissDy != 0.0) {
                    setState(() => _verticalDismissDy = 0.0);
                  }
                },
                child: Transform.translate(
                  offset: Offset(0, _verticalDismissDy * 0.65),
                  child: InteractiveViewer(
                    transformationController: _ctrl,
                    clipBehavior: Clip.none,
                    minScale: 0.75,
                    maxScale: 4.5,
                    onInteractionStart: (_) {
                      if (_zoomCtrl.isAnimating) _zoomCtrl.stop();
                    },
                    onInteractionEnd: (_) {
                      if (_ctrl.value.getMaxScaleOnAxis() < 0.99) {
                        _animateTo(Matrix4.identity());
                      }
                    },
                    child: Center(
                      child: Hero(
                        tag: widget.heroTag,
                        child: Image.memory(
                          widget.bytes,
                          fit: BoxFit.contain,
                          gaplessPlayback: true,
                          errorBuilder: (_, __, ___) => Text(
                            '图片解码失败',
                            style: TextStyle(fontSize: 13, color: widget.errColor),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
            if (_hudVisible)
              Positioned(
              left: 10,
              right: 10,
              bottom: 10,
              child: Theme(
                data: surfaceTokens.toMaterialTheme(),
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    Flexible(
                      child: SingleChildScrollView(
                        scrollDirection: Axis.horizontal,
                        child: GrassBagGlass(
                          tier: tier,
                          clearGlass: true,
                          borderRadius: 999,
                          height: 30,
                          padding: const EdgeInsets.symmetric(horizontal: 3),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              for (final opt in GrassBagImagePreviewSurface.values)
                                GestureDetector(
                                  behavior: HitTestBehavior.opaque,
                                  onTap: () => setState(() => _surface = opt),
                                  child: AnimatedContainer(
                                    duration: const Duration(milliseconds: 150),
                                    curve: Curves.easeOutCubic,
                                    height: 24,
                                    padding: const EdgeInsets.symmetric(horizontal: 7.5),
                                    decoration: ShapeDecoration(
                                      color: _surface == opt
                                          ? (surfaceTokens.isDark
                                              ? Colors.white.withValues(alpha: 0.18)
                                              : Colors.black.withValues(alpha: 0.09))
                                          : (surfaceTokens.isDark
                                              ? Colors.white.withValues(alpha: 0.0)
                                              : Colors.black.withValues(alpha: 0.0)),
                                      shape: const StadiumBorder(),
                                    ),
                                    alignment: Alignment.center,
                                    child: Text(
                                      opt.shortLabel,
                                      style: TextStyle(
                                        fontSize: 11,
                                        fontWeight: FontWeight.w600,
                                        color: _surface == opt
                                            ? surfaceTokens.text
                                            : surfaceTokens.text.withValues(alpha: 0.72),
                                      ),
                                    ),
                                  ),
                                ),
                            ],
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    GrassBagGlassPillButton(
                      tier: tier,
                      clearGlass: true,
                      height: 30,
                      padding: const EdgeInsets.symmetric(horizontal: 10),
                      onTap: () => showImagePreviewDialog(
                        context,
                        bytes: widget.bytes,
                        title: widget.name,
                        mimeType: widget.mimeType,
                        heroTag: widget.heroTag,
                        initialSurface: _surface,
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(
                            CupertinoIcons.arrow_up_left_arrow_down_right,
                            size: 12,
                            color: surfaceTokens.text,
                          ),
                          const SizedBox(width: 5),
                          Text(
                            '全屏灯箱',
                            style: TextStyle(
                              fontSize: 11.5,
                              fontWeight: FontWeight.w600,
                              color: surfaceTokens.text,
                            ),
                          ),
                        ],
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

class _FontStepperPill extends StatelessWidget {
  const _FontStepperPill({
    required this.fontSize,
    required this.onDecrease,
    required this.onIncrease,
    this.onReset,
  });

  final double fontSize;
  final VoidCallback onDecrease;
  final VoidCallback onIncrease;
  final VoidCallback? onReset;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final isCustomSize = onReset != null;
    return GrassBagFresnelGlassSurface(
      isPill: true,
      innerWell: true,
      padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          GrassBagSpringTap(
            enabled: fontSize > 10.0,
            pressedScale: 0.88,
            enablePointerGlow: false,
            haptic: true,
            onTap: onDecrease,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
              child: Text(
                'A-',
                style: TextStyle(
                  fontSize: 11.5,
                  fontWeight: FontWeight.w700,
                  color: fontSize > 10.0 ? t.text2 : t.text3.withValues(alpha: 0.4),
                ),
              ),
            ),
          ),
          Tooltip(
            message: isCustomSize ? '点击重置为默认字号 (12)' : '当前默认字号 (12)',
            child: GrassBagSpringTap(
              enabled: isCustomSize,
              pressedScale: 0.90,
              enablePointerGlow: false,
              haptic: true,
              onTap: () => onReset?.call(),
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 4),
                child: Text(
                  '${fontSize.round()}',
                  style: TextStyle(
                    fontSize: 11,
                    fontWeight: isCustomSize ? FontWeight.w700 : FontWeight.w600,
                    fontFeatures: const [FontFeature.tabularFigures()],
                    color: isCustomSize ? t.primary : t.text3,
                  ),
                ),
              ),
            ),
          ),
          GrassBagSpringTap(
            enabled: fontSize < 18.0,
            pressedScale: 0.88,
            enablePointerGlow: false,
            haptic: true,
            onTap: onIncrease,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
              child: Text(
                'A+',
                style: TextStyle(
                  fontSize: 11.5,
                  fontWeight: FontWeight.w700,
                  color: fontSize < 18.0 ? t.text2 : t.text3.withValues(alpha: 0.4),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _MiniNavButton extends StatelessWidget {
  const _MiniNavButton({
    required this.icon,
    required this.enabled,
    required this.tooltip,
    required this.onTap,
  });

  final IconData icon;
  final bool enabled;
  final String tooltip;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    return Tooltip(
      message: tooltip,
      child: GrassBagSpringTap(
        enabled: enabled,
        onTap: enabled ? onTap : () {},
        pressedScale: 0.9,
        borderRadius: 999,
        enablePointerGlow: true,
        child: GrassBagFresnelGlassSurface(
          isCircle: true,
          innerWell: true,
          width: 30,
          height: 30,
          alignment: Alignment.center,
          child: Icon(
            icon,
            size: 13,
            color: enabled ? t.text2 : t.text3.withValues(alpha: 0.35),
          ),
        ),
      ),
    );
  }
}

/// Self-contained rich Markdown renderer for `.md` & `.docx` files inside the unified previewer
/// (supports YAML frontmatter metadata cards, headings, paragraphs, bold/italic/code/clickable links,
/// syntax-highlighted code blocks, blockquotes, lists, checklists, tables, horizontal rules, and images).
class _RichMarkdownPreviewPane extends StatefulWidget {
  const _RichMarkdownPreviewPane({
    required this.markdown,
    this.fontSize = 12.0,
    this.currentWorkspacePath = '',
    this.onQuoteSelectedText,
  });

  final String markdown;
  final double fontSize;
  final String currentWorkspacePath;
  final ValueChanged<String>? onQuoteSelectedText;

  @override
  State<_RichMarkdownPreviewPane> createState() => _RichMarkdownPreviewPaneState();
}

class _RichMarkdownPreviewPaneState extends State<_RichMarkdownPreviewPane> {
  final List<TapGestureRecognizer> _recognizers = <TapGestureRecognizer>[];
  String _selectedText = '';
  String? _cachedRawMarkdown;
  List<String> _cachedNormalizedLines = const <String>[];

  List<String> _getNormalizedLines(String raw) {
    if (identical(_cachedRawMarkdown, raw) || _cachedRawMarkdown == raw) {
      return _cachedNormalizedLines;
    }
    _cachedRawMarkdown = raw;
    _cachedNormalizedLines = raw.replaceAll('\r\n', '\n').split('\n');
    return _cachedNormalizedLines;
  }

  void _clearRecognizers() {
    for (final r in _recognizers) {
      r.dispose();
    }
    _recognizers.clear();
  }

  @override
  void dispose() {
    _clearRecognizers();
    super.dispose();
  }

  void _handleLinkTap(String rawTarget) {
    final target = rawTarget.trim();
    if (target.isEmpty) return;
    HapticFeedback.selectionClick();
    if (target.startsWith('http://') || target.startsWith('https://')) {
      if (!openUrlInNewTab(target) && GrassBagNativeBridge.instance.hasNativeChannel) {
        unawaited(GrassBagNativeBridge.instance.openExternalUrl(target));
      }
      return;
    }
    if (target.startsWith('#') || target.startsWith('mailto:') || target.startsWith('javascript:')) {
      return;
    }
    var linkPath = target;
    if (linkPath.startsWith('file://')) {
      final uri = Uri.tryParse(linkPath);
      if (uri != null) {
        try {
          linkPath = uri.toFilePath(windows: false);
        } catch (_) {
          linkPath = Uri.decodeFull(uri.path);
        }
      }
    }
    int? initialLine;
    final hashIdx = linkPath.indexOf('#');
    if (hashIdx >= 0) {
      final frag = linkPath.substring(hashIdx + 1);
      final lineMatch = RegExp(r'^L(\d+)', caseSensitive: false).firstMatch(frag);
      if (lineMatch != null) {
        initialLine = int.tryParse(lineMatch.group(1)!);
      }
      linkPath = linkPath.substring(0, hashIdx);
    }
    if (linkPath.trim().isEmpty) return;
    // Resolve relative or absolute path against currentWorkspacePath cleanly.
    final resolved = _resolveRelativeWorkspacePath(widget.currentWorkspacePath, linkPath);
    if (resolved.isNotEmpty) {
      showWorkspaceFilePreviewSheet(
        context,
        path: resolved,
        initialLine: initialLine,
      );
    }
  }

  static String _resolveRelativeWorkspacePath(String currentPath, String link) {
    final cleanLink = link.replaceAll('\\', '/').trim();
    if (cleanLink.isEmpty) return '';
    if (cleanLink.startsWith('/')) {
      final normParts = <String>[];
      for (final seg in cleanLink.split('/')) {
        if (seg.isEmpty || seg == '.') continue;
        if (seg == '..') {
          if (normParts.isNotEmpty) normParts.removeLast();
        } else {
          normParts.add(seg);
        }
      }
      return '/${normParts.join('/')}';
    }
    final normCurrent = currentPath.replaceAll('\\', '/').trim();
    final isAbsBase = normCurrent.startsWith('/');
    final baseParts = normCurrent.split('/').where((s) => s.isNotEmpty).toList();
    if (baseParts.isNotEmpty) baseParts.removeLast(); // drop current filename
    for (final seg in cleanLink.split('/')) {
      if (seg.isEmpty || seg == '.') continue;
      if (seg == '..') {
        if (baseParts.isNotEmpty) baseParts.removeLast();
      } else {
        baseParts.add(seg);
      }
    }
    final joined = baseParts.join('/');
    return isAbsBase ? '/$joined' : joined;
  }

  @override
  Widget build(BuildContext context) {
    _clearRecognizers();
    final t = GrassBagTokens.of(context);
    final scale = (widget.fontSize / 12.0).clamp(0.84, 1.5);
    final lines = _getNormalizedLines(widget.markdown);
    final widgets = <Widget>[];

    var i = 0;

    // Optional YAML frontmatter block (`---\nkey: value\n---`) at top of file.
    if (lines.length >= 3 && lines[0].trim() == '---') {
      var closeIdx = -1;
      for (var k = 1; k < math.min(lines.length, 40); k++) {
        final lt = lines[k].trim();
        if (lt == '---' || lt == '...') {
          closeIdx = k;
          break;
        }
      }
      if (closeIdx > 1) {
        final fmPairs = <({String k, String v})>[];
        for (var k = 1; k < closeIdx; k++) {
          final m = RegExp(r'^([A-Za-z0-9_.-]+)\s*:\s*(.*)$').firstMatch(lines[k].trim());
          if (m != null) {
            final val = m.group(2)!.trim().replaceAll(RegExp(r'^["\x27]|["\x27]$'), '');
            if (val.isNotEmpty) {
              fmPairs.add((k: m.group(1)!, v: val));
            }
          }
        }
        if (fmPairs.isNotEmpty) {
          widgets.add(
            Container(
              margin: const EdgeInsets.only(bottom: 10),
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                color: t.fill2.withValues(alpha: t.fill2.a * (t.isDark ? 0.55 : 0.75)),
                borderRadius: BorderRadius.circular(12),
                border: Border.all(color: t.sep, width: 0.6),
              ),
              child: Wrap(
                spacing: 8,
                runSpacing: 6,
                children: [
                  for (final pair in fmPairs)
                    Container(
                      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3.5),
                      decoration: BoxDecoration(
                        color: t.fill1,
                        borderRadius: BorderRadius.circular(7),
                        border: Border.all(color: t.sep.withValues(alpha: 0.7), width: 0.5),
                      ),
                      child: Text.rich(
                        TextSpan(
                          style: TextStyle(fontSize: 11.2 * scale, color: t.text2),
                          children: [
                            TextSpan(
                              text: '${pair.k}: ',
                              style: TextStyle(fontWeight: FontWeight.w700, color: t.text3),
                            ),
                            TextSpan(text: pair.v),
                          ],
                        ),
                      ),
                    ),
                ],
              ),
            ),
          );
          i = closeIdx + 1;
        }
      }
    }

    while (i < lines.length) {
      final line = lines[i];
      final trimmed = line.trim();

      if (trimmed.isEmpty) {
        i++;
        continue;
      }

      // Display LaTeX math block (`$$...$$` or `\[...\]`)
      if (trimmed.startsWith(r'$$') || trimmed.startsWith(r'\[')) {
        final closer = trimmed.startsWith(r'\[') ? r'\]' : r'$$';
        final rest = trimmed.substring(2).trim();
        final closerIdx = rest.indexOf(closer);
        String formula;
        if (closerIdx >= 0 && closerIdx == rest.length - closer.length) {
          formula = rest.substring(0, closerIdx).trim();
          i++;
        } else {
          final mathLines = <String>[if (rest.isNotEmpty) rest];
          i++;
          while (i < lines.length) {
            final ct = lines[i].trim();
            final cp = ct.indexOf(closer);
            if (cp >= 0) {
              final before = ct.substring(0, cp).trim();
              if (before.isNotEmpty) mathLines.add(before);
              i++;
              break;
            }
            mathLines.add(lines[i]);
            i++;
          }
          formula = mathLines.join('\n').trim();
        }
        if (formula.isNotEmpty) {
          widgets.add(
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 6),
              child: DecoratedBox(
                decoration: BoxDecoration(
                  color: t.fill1,
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(color: t.sep, width: 0.6),
                ),
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                  child: GrassBagLatexMath(
                    latex: formula,
                    isDisplay: true,
                    fontSize: 15.5 * scale,
                    color: t.text,
                  ),
                ),
              ),
            ),
          );
          continue;
        }
      }

      // Fenced code block (with Mermaid / SVG preview & `lang:filepath` extraction!)
      if (trimmed.startsWith('```') || trimmed.startsWith('~~~')) {
        final fence = trimmed.substring(0, 3);
        final rawLang = trimmed.substring(3).trim();
        final codeLines = <String>[];
        i++;
        while (i < lines.length && !lines[i].trim().startsWith(fence)) {
          codeLines.add(lines[i]);
          i++;
        }
        if (i < lines.length) i++;
        final codeBody = codeLines.join('\n');
        final meta = splitFenceInfoAndFilePath(rawLang, codeBody);
        final lang = meta.lang;
        final lowerLang = lang.toLowerCase();
        if (lowerLang == 'mermaid' || lowerLang == 'mmd') {
          widgets.add(
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 6),
              child: Container(
                height: 240,
                decoration: BoxDecoration(
                  color: t.codeBg,
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(color: t.sep, width: 0.6),
                ),
                child: MermaidDiagramPreviewPane(
                  source: codeBody,
                  interactive: false,
                  onTapFullscreen: () => showGrassBagSheet(
                    context,
                    title: 'Mermaid 架构图预览',
                    subtitle: '支持双指缩放与拖拽浏览',
                    icon: CupertinoIcons.flowchart,
                    expandable: true,
                    initialExpanded: true,
                    wideLayout: true,
                    scrollableBody: false,
                    bodyBuilder: (_) => MermaidDiagramPreviewPane(source: codeBody),
                  ),
                ),
              ),
            ),
          );
          continue;
        }
        final blockStates = computeBlockCommentStates(codeLines, lang);
        widgets.add(
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 6),
            child: Container(
              decoration: BoxDecoration(
                color: t.codeBg,
                borderRadius: BorderRadius.circular(12),
                border: Border.all(color: t.sep, width: 0.6),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (lang.isNotEmpty || meta.filePath != null)
                    Container(
                      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                      decoration: BoxDecoration(
                        color: t.codeBar,
                        borderRadius: const BorderRadius.vertical(top: Radius.circular(12)),
                      ),
                      child: Text(
                        meta.filePath != null && lang.isNotEmpty
                            ? '$lang · ${meta.filePath}'
                            : (meta.filePath ?? lang),
                        style: TextStyle(
                          fontFamily: 'monospace',
                          fontSize: 10.5 * scale,
                          fontWeight: FontWeight.w600,
                          color: t.text3,
                        ),
                      ),
                    ),
                  SingleChildScrollView(
                    scrollDirection: Axis.horizontal,
                    padding: const EdgeInsets.all(10),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        for (var k = 0; k < codeLines.length; k++)
                          Text.rich(
                            highlightCodeLineIncremental(
                              codeLines[k],
                              lang,
                              isDark: t.isDark,
                              fontSize: 11.8 * scale,
                              height: 1.48,
                              inBlockComment: k < blockStates.length ? blockStates[k] : false,
                            ).span,
                            softWrap: false,
                          ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
        );
        continue;
      }

      // Horizontal rule
      if (RegExp(r'^(?:-{3,}|\*{3,}|_{3,})$').hasMatch(trimmed)) {
        widgets.add(
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 10),
            child: Divider(height: 0.8, thickness: 0.8, color: t.sepStrong),
          ),
        );
        i++;
        continue;
      }

      // Headings
      final hMatch = RegExp(r'^(#{1,6})\s+(.*)$').firstMatch(trimmed);
      if (hMatch != null) {
        final level = hMatch.group(1)!.length;
        final headingText = hMatch.group(2)!.trim();
        final fs = (switch (level) {
              1 => 19.5,
              2 => 16.8,
              3 => 15.0,
              _ => 13.8,
            }) *
            scale;
        widgets.add(
          Padding(
            padding: EdgeInsets.only(top: widgets.isEmpty ? 0 : 12, bottom: 5),
            child: Text.rich(
              _buildInlineMdSpan(headingText, t,
                  baseSize: fs, baseWeight: FontWeight.w700, baseColor: t.text),
            ),
          ),
        );
        i++;
        continue;
      }

      // Standalone image `![alt](https://... | ./relative/path.png)`
      final imgMatch = RegExp(r'^!\[([^\]]*)\]\(([^)\s]+)\)$').firstMatch(trimmed);
      if (imgMatch != null) {
        final alt = imgMatch.group(1)!.trim();
        final url = imgMatch.group(2)!.trim();
        final isHttp = url.startsWith('http://') || url.startsWith('https://');
        widgets.add(
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 6),
            child: isHttp
                ? GestureDetector(
                    onTap: () => showImagePreviewDialog(
                      context,
                      url: url,
                      title: alt.isEmpty ? '图片预览' : alt,
                    ),
                    child: ClipRRect(
                      borderRadius: BorderRadius.circular(12),
                      child: ConstrainedBox(
                        constraints: const BoxConstraints(maxHeight: 220),
                        child: Image.network(
                          url,
                          headers: ProviderScope.containerOf(context, listen: false)
                              .read(appProvider.notifier)
                              .buildActiveHostImageHeaders(url),
                          fit: BoxFit.contain,
                          errorBuilder: (_, __, ___) => Container(
                            padding: const EdgeInsets.all(10),
                            color: t.fill2,
                            child: Text(
                              alt.isEmpty ? url : alt,
                              style: TextStyle(fontSize: 12, color: t.text3),
                            ),
                          ),
                        ),
                      ),
                    ),
                  )
                : _WorkspaceMarkdownRelativeImage(
                    rawTargetPath: url,
                    currentMarkdownPath: widget.currentWorkspacePath,
                    altText: alt,
                  ),
          ),
        );
        i++;
        continue;
      }

      // Pipe table (supports leading-pipe & pipe-less GFM tables + `:---:` / `---:` alignments)
      if (trimmed.contains('|') &&
          i + 1 < lines.length &&
          RegExp(r'^\|?[\s:|-]+\|[\s:|-]*$').hasMatch(lines[i + 1].trim())) {
        final tableRows = <List<String>>[];
        List<String> splitPipe(String r) {
          var s = r.trim();
          if (s.startsWith('|')) s = s.substring(1);
          if (s.endsWith('|')) s = s.substring(0, s.length - 1);
          return s.split('|').map((c) => c.trim()).toList();
        }

        tableRows.add(splitPipe(lines[i]));
        final sepCells = splitPipe(lines[i + 1]);
        final alignments = <TextAlign>[
          for (final spec in sepCells)
            (spec.startsWith(':') && spec.endsWith(':'))
                ? TextAlign.center
                : (spec.endsWith(':') ? TextAlign.right : TextAlign.left),
        ];
        i += 2; // skip separator
        while (i < lines.length && lines[i].trim().contains('|')) {
          tableRows.add(splitPipe(lines[i]));
          i++;
        }
        widgets.add(
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 6),
            child: _CompactTableCard(rows: tableRows, alignments: alignments),
          ),
        );
        continue;
      }

      // Blockquote + GitHub Alert callouts (`> [!NOTE]`, `> [!TIP]`, `> [!IMPORTANT]`, `> [!WARNING]`, `> [!CAUTION]`)
      if (trimmed.startsWith('>')) {
        final quoteLines = <String>[];
        while (i < lines.length && lines[i].trim().startsWith('>')) {
          quoteLines.add(lines[i].trim().replaceFirst(RegExp(r'^>\s?'), ''));
          i++;
        }
        final joinedQuote = quoteLines.join('\n').trimLeft();
        final alertM = RegExp(
          r'^\[!(NOTE|TIP|IMPORTANT|WARNING|CAUTION)\](?:\s+|$)',
          caseSensitive: false,
        ).firstMatch(joinedQuote);
        final alertKind = alertM?.group(1)?.toUpperCase();
        final bodyQuote = alertM != null ? joinedQuote.substring(alertM.end).trim() : joinedQuote;
        final (accentCol, bgCol, alertIcon, alertTitle) = switch (alertKind) {
          'TIP' => (t.ok, t.okSoft, CupertinoIcons.lightbulb_fill, '提示'),
          'IMPORTANT' => (
              const Color(0xFF8B5CF6),
              const Color(0xFF8B5CF6).withValues(alpha: t.isDark ? 0.16 : 0.10),
              CupertinoIcons.exclamationmark_circle_fill,
              '重要',
            ),
          'WARNING' => (t.warn, t.warnSoft, CupertinoIcons.exclamationmark_triangle_fill, '注意'),
          'CAUTION' => (t.err, t.errSoft, CupertinoIcons.xmark_octagon_fill, '警告'),
          'NOTE' => (t.primary, t.primarySoft, CupertinoIcons.info_circle_fill, '备注'),
          _ => (
              t.primary,
              t.primary.withValues(alpha: t.isDark ? 0.10 : 0.06),
              null,
              null,
            ),
        };
        widgets.add(
          Container(
            margin: const EdgeInsets.symmetric(vertical: 5),
            padding: const EdgeInsets.fromLTRB(11, 7, 10, 7),
            decoration: BoxDecoration(
              color: bgCol,
              border: Border(left: BorderSide(color: accentCol, width: 3.2)),
              borderRadius: const BorderRadius.horizontal(right: Radius.circular(10)),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                if (alertTitle != null && alertIcon != null) ...[
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(alertIcon, size: 13 * scale, color: accentCol),
                      const SizedBox(width: 5),
                      Text(
                        alertTitle,
                        style: TextStyle(
                          fontSize: 11.8 * scale,
                          fontWeight: FontWeight.w700,
                          color: accentCol,
                        ),
                      ),
                    ],
                  ),
                  if (bodyQuote.isNotEmpty) const SizedBox(height: 4),
                ],
                if (bodyQuote.isNotEmpty)
                  Text.rich(
                    _buildInlineMdSpan(bodyQuote, t, baseSize: 13.0 * scale, baseColor: t.text2),
                  ),
              ],
            ),
          ),
        );
        continue;
      }

      // Bullet / checklist / numbered list item
      final listMatch = RegExp(r'^(\s*)([-*+]|\d+\.)\s+(.*)$').firstMatch(line);
      if (listMatch != null) {
        final indent = (listMatch.group(1)!.length ~/ 2).clamp(0, 4) * 14.0;
        final marker = listMatch.group(2)!;
        var body = listMatch.group(3)!;
        bool? checked;
        if (body.startsWith('[ ] ')) {
          checked = false;
          body = body.substring(4);
        } else if (body.startsWith('[x] ') || body.startsWith('[X] ')) {
          checked = true;
          body = body.substring(4);
        }
        widgets.add(
          Padding(
            padding: EdgeInsets.fromLTRB(indent, 2.5, 0, 2.5),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (checked != null)
                  Padding(
                    padding: const EdgeInsets.only(top: 3, right: 6),
                    child: Icon(
                      checked
                          ? CupertinoIcons.checkmark_square_fill
                          : CupertinoIcons.square,
                      size: 14 * scale,
                      color: checked ? t.ok : t.text3,
                    ),
                  )
                else
                  Padding(
                    padding: const EdgeInsets.only(top: 1, right: 7),
                    child: Text(
                      marker.endsWith('.') ? marker : '•',
                      style: TextStyle(
                        fontSize: 13.5 * scale,
                        fontWeight: FontWeight.w700,
                        color: t.primary,
                      ),
                    ),
                  ),
                Expanded(
                  child: Text.rich(
                    _buildInlineMdSpan(body, t, baseSize: 13.4 * scale, baseColor: t.text),
                  ),
                ),
              ],
            ),
          ),
        );
        i++;
        continue;
      }

      // Paragraph
      final para = <String>[line];
      i++;
      while (i < lines.length) {
        final next = lines[i].trim();
        if (next.isEmpty ||
            next.startsWith('#') ||
            next.startsWith('```') ||
            next.startsWith('~~~') ||
            next.startsWith('>') ||
            next.startsWith('|') ||
            RegExp(r'^([-*+]|\d+\.)\s+').hasMatch(next)) {
          break;
        }
        para.add(lines[i]);
        i++;
      }
      widgets.add(
        Padding(
          padding: const EdgeInsets.symmetric(vertical: 4),
          child: Text.rich(
            _buildInlineMdSpan(para.join('\n'), t, baseSize: 13.5 * scale, baseColor: t.text),
          ),
        ),
      );
    }

    return SelectionArea(
      onSelectionChanged: (c) => _selectedText = c?.plainText ?? '',
      contextMenuBuilder: widget.onQuoteSelectedText == null
          ? buildGrassBagSelectableContextMenu
          : buildGrassBagSelectableContextMenuWithQuote(
              quoteLabel: '引用到对话',
              getSelectedText: () => _selectedText,
              onQuoteSelectedText: widget.onQuoteSelectedText!,
            ),
      child: ListView(
        padding: const EdgeInsets.all(14),
        physics: const BouncingScrollPhysics(),
        children: widgets,
      ),
    );
  }

  TextSpan _buildInlineMdSpan(
    String text,
    GrassBagTokens t, {
    required double baseSize,
    required Color baseColor,
    FontWeight baseWeight = FontWeight.w400,
  }) {
    final baseStyle = TextStyle(
      fontSize: baseSize,
      height: 1.56,
      fontWeight: baseWeight,
      color: baseColor,
    );
    final spans = <InlineSpan>[];
    final tokenRe = RegExp(
      r'`([^`]+)`|\\\(([^)\n]+)\\\)|(?<![\\A-Za-z0-9])\$(?![\s$])([^$\n`]+?)(?<![\s\\])\$(?![0-9A-Za-z])|\*\*([^*]+)\*\*|(?<![a-zA-Z0-9_])__([^_]+)__(?![a-zA-Z0-9_])|~~([^~]+)~~|\*([^*]+)\*|\[([^\]]+)\]\(([^)]+)\)',
    );
    var cursor = 0;
    for (final m in tokenRe.allMatches(text)) {
      if (m.start > cursor) {
        spans.add(TextSpan(text: text.substring(cursor, m.start)));
      }
      if (m.group(1) != null) {
        spans.add(
          TextSpan(
            text: m.group(1),
            style: TextStyle(
              fontFamily: 'monospace',
              fontSize: baseSize - 0.8,
              backgroundColor: t.fill2,
              color: t.isDark ? t.primaryHi : t.primary,
            ),
          ),
        );
      } else if (m.group(2) != null || m.group(3) != null) {
        final formula = (m.group(2) ?? m.group(3))!.trim();
        final useBaseline = GrassBagLatexMath.prefersBaselineAlignment(formula);
        spans.add(
          WidgetSpan(
            alignment: useBaseline ? PlaceholderAlignment.baseline : PlaceholderAlignment.middle,
            baseline: useBaseline ? TextBaseline.alphabetic : null,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 1.5),
              child: GrassBagLatexMath(
                latex: formula,
                isDisplay: false,
                fontSize: baseSize,
                color: t.isDark ? t.primaryHi : t.primary,
                selectableCopyText: m.group(0),
              ),
            ),
          ),
        );
      } else if (m.group(4) != null || m.group(5) != null) {
        spans.add(
          TextSpan(
            text: m.group(4) ?? m.group(5),
            style: const TextStyle(fontWeight: FontWeight.w700),
          ),
        );
      } else if (m.group(6) != null) {
        spans.add(
          TextSpan(
            text: m.group(6),
            style: TextStyle(
              decoration: TextDecoration.lineThrough,
              color: t.text3,
            ),
          ),
        );
      } else if (m.group(7) != null) {
        spans.add(
          TextSpan(
            text: m.group(7),
            style: const TextStyle(fontStyle: FontStyle.italic),
          ),
        );
      } else if (m.group(8) != null && m.group(9) != null) {
        final targetUrl = m.group(9)!;
        final recognizer = TapGestureRecognizer()..onTap = () => _handleLinkTap(targetUrl);
        _recognizers.add(recognizer);
        spans.add(
          TextSpan(
            text: m.group(8),
            recognizer: recognizer,
            style: TextStyle(
              color: t.isDark ? t.primaryHi : t.primary,
              decoration: TextDecoration.underline,
            ),
          ),
        );
      }
      cursor = m.end;
    }
    if (cursor < text.length) {
      spans.add(TextSpan(text: text.substring(cursor)));
    }
    return TextSpan(style: baseStyle, children: spans);
  }
}

/// Interactive horizontal+vertical scrollable CSV/TSV table previewer.
class _CsvTablePreviewPane extends StatefulWidget {
  const _CsvTablePreviewPane({
    required this.rows,
    this.onQuoteSelectedText,
  });
  final List<List<String>> rows;
  final ValueChanged<String>? onQuoteSelectedText;

  @override
  State<_CsvTablePreviewPane> createState() => _CsvTablePreviewPaneState();
}

class _CsvTablePreviewPaneState extends State<_CsvTablePreviewPane> {
  String _selectedText = '';

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.all(8),
      child: SelectionArea(
        onSelectionChanged: (c) => _selectedText = c?.plainText ?? '',
        contextMenuBuilder: widget.onQuoteSelectedText == null
            ? buildGrassBagSelectableContextMenu
            : buildGrassBagSelectableContextMenuWithQuote(
                quoteLabel: '引用到对话',
                getSelectedText: () => _selectedText,
                onQuoteSelectedText: widget.onQuoteSelectedText!,
              ),
        child: SingleChildScrollView(
          physics: const BouncingScrollPhysics(),
          child: _CompactTableCard(rows: widget.rows),
        ),
      ),
    );
  }
}

class _CompactTableCard extends StatelessWidget {
  const _CompactTableCard({
    required this.rows,
    this.alignments = const [],
  });
  final List<List<String>> rows;
  final List<TextAlign> alignments;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    if (rows.isEmpty) return const SizedBox.shrink();
    final colCount = rows.fold<int>(0, (m, r) => math.max(m, r.length));
    if (colCount == 0) return const SizedBox.shrink();

    return SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      physics: const BouncingScrollPhysics(),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(10),
        child: Table(
          defaultColumnWidth: const IntrinsicColumnWidth(),
          border: TableBorder.all(color: t.sep, width: 0.6),
          children: [
            for (var r = 0; r < rows.length; r++)
              TableRow(
                decoration: BoxDecoration(
                  color: r == 0
                      ? (t.isDark
                          ? Colors.white.withValues(alpha: 0.08)
                          : t.primarySoft.withValues(alpha: 0.55))
                      : (r.isOdd
                          ? Colors.transparent
                          : (t.isDark
                              ? Colors.white.withValues(alpha: 0.045)
                              : Colors.black.withValues(alpha: 0.028))),
                ),
                children: [
                  for (var c = 0; c < colCount; c++)
                    ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 260),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6.5),
                        child: Text(
                          c < rows[r].length ? rows[r][c] : '',
                          textAlign: c < alignments.length ? alignments[c] : TextAlign.left,
                          style: TextStyle(
                            fontSize: 11.8,
                            fontWeight: r == 0 ? FontWeight.w700 : FontWeight.w400,
                            color: r == 0 ? t.text : t.text2,
                          ),
                        ),
                      ),
                    ),
                ],
              ),
          ],
        ),
      ),
    );
  }
}

/// In-place Diff view toggled inside the unified previewer (zero post-pop context bug!).
class _InlineDiffPreviewPane extends StatefulWidget {
  const _InlineDiffPreviewPane({
    required this.record,
    required this.fontSize,
    this.softWrap = false,
    this.searchQuery = '',
    this.activeMatchLine = -1,
    this.scrollController,
    this.onQuoteSelectedText,
  });

  final WorkspaceDiffRecord record;
  final double fontSize;
  final bool softWrap;
  final String searchQuery;
  final int activeMatchLine;
  final ScrollController? scrollController;
  final ValueChanged<String>? onQuoteSelectedText;

  @override
  State<_InlineDiffPreviewPane> createState() => _InlineDiffPreviewPaneState();
}

class _InlineDiffPreviewPaneState extends State<_InlineDiffPreviewPane> {
  String _selectedText = '';

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final raw = widget.record.unifiedDiff.trim();
    if (raw.isEmpty) {
      return Center(
        child: Text(
          '暂无 Diff 补丁内容',
          style: TextStyle(fontSize: 12.5, color: t.text3),
        ),
      );
    }
    final lines = raw.split('\n');
    return LayoutBuilder(
      builder: (ctx, box) {
        var maxPx = box.maxWidth.isFinite ? box.maxWidth : 320.0;
        for (final l in lines) {
          final px = estimateMonospaceLinePx(l, fontSize: widget.fontSize) + 40.0;
          if (px > maxPx) maxPx = px;
        }
        Widget buildDiffList({required bool wrap}) {
          final qLower = widget.searchQuery.trim().toLowerCase();
          return ListView.builder(
            controller: widget.scrollController,
            padding: const EdgeInsets.symmetric(vertical: 8),
            itemCount: lines.length,
            physics: const BouncingScrollPhysics(),
            itemBuilder: (_, idx) {
              final line = expandTabs(lines[idx]);
              final isAdd = line.startsWith('+') && !line.startsWith('+++');
              final isDel = line.startsWith('-') && !line.startsWith('---');
              final isHunk = line.startsWith('@@');
              final isMeta = line.startsWith('diff ') ||
                  line.startsWith('index ') ||
                  line.startsWith('---') ||
                  line.startsWith('+++');
              final isActiveMatch = idx == widget.activeMatchLine;
              final isPassiveMatch =
                  !isActiveMatch && qLower.isNotEmpty && line.toLowerCase().contains(qLower);
              return Container(
                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 1.5),
                color: isActiveMatch
                    ? t.warn.withValues(alpha: t.isDark ? 0.28 : 0.22)
                    : (isPassiveMatch
                        ? t.warn.withValues(alpha: t.isDark ? 0.14 : 0.11)
                        : (isAdd
                            ? t.ok.withValues(alpha: t.isDark ? 0.16 : 0.12)
                            : (isDel
                                ? t.err.withValues(alpha: t.isDark ? 0.16 : 0.12)
                                : (isHunk
                                    ? t.primary.withValues(alpha: t.isDark ? 0.14 : 0.09)
                                    : null)))),
                child: Text(
                  line,
                  softWrap: wrap,
                  overflow: wrap ? TextOverflow.clip : TextOverflow.visible,
                  style: TextStyle(
                    fontFamily: 'monospace',
                    fontSize: widget.fontSize,
                    height: 1.48,
                    fontWeight: isHunk ? FontWeight.w600 : FontWeight.w400,
                    color: isAdd
                        ? (t.isDark ? const Color(0xFF6EE7B7) : const Color(0xFF0D7A4F))
                        : (isDel
                            ? (t.isDark ? const Color(0xFFFCA5A5) : const Color(0xFFC42B2B))
                            : (isHunk
                                ? (t.isDark ? const Color(0xFF93C5FD) : const Color(0xFF2563EB))
                                : (isMeta ? t.text3 : t.codeFg))),
                  ),
                ),
              );
            },
          );
        }

        return SelectionArea(
          onSelectionChanged: (c) => _selectedText = c?.plainText ?? '',
          contextMenuBuilder: widget.onQuoteSelectedText == null
              ? buildGrassBagSelectableContextMenu
              : buildGrassBagSelectableContextMenuWithQuote(
                  quoteLabel: '引用到对话',
                  getSelectedText: () => _selectedText,
                  onQuoteSelectedText: (sel) =>
                      widget.onQuoteSelectedText!('```diff\n$sel\n```'),
                ),
          child: widget.softWrap
              ? buildDiffList(wrap: true)
              : SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  physics: const BouncingScrollPhysics(),
                  child: SizedBox(
                    width: maxPx.clamp(240.0, 9600.0),
                    height: box.maxHeight,
                    child: buildDiffList(wrap: false),
                  ),
                ),
        );
      },
    );
  }
}

class _WorkspaceMarkdownRelativeImage extends StatefulWidget {
  const _WorkspaceMarkdownRelativeImage({
    required this.rawTargetPath,
    required this.currentMarkdownPath,
    required this.altText,
  });

  final String rawTargetPath;
  final String? currentMarkdownPath;
  final String altText;

  @override
  State<_WorkspaceMarkdownRelativeImage> createState() =>
      _WorkspaceMarkdownRelativeImageState();
}

class _WorkspaceMarkdownRelativeImageState
    extends State<_WorkspaceMarkdownRelativeImage> {
  Uint8List? _bytes;
  bool _loading = true;

  String _resolveWorkspacePath() {
    var raw = widget.rawTargetPath.trim().split('#').first.split('?').first;
    if (raw.startsWith('data:image/')) return raw;
    raw = raw.replaceAll('\\', '/');
    if (raw.startsWith('/')) return raw.substring(1);
    final baseDoc = (widget.currentMarkdownPath ?? '').replaceAll('\\', '/');
    final slashIdx = baseDoc.lastIndexOf('/');
    final baseDir = slashIdx > 0 ? baseDoc.substring(0, slashIdx) : '';
    final combined = baseDir.isEmpty ? raw : '$baseDir/$raw';
    final out = <String>[];
    for (final seg in combined.split('/')) {
      if (seg.isEmpty || seg == '.') continue;
      if (seg == '..') {
        if (out.isNotEmpty) out.removeLast();
      } else {
        out.add(seg);
      }
    }
    return out.join('/');
  }

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  @override
  void didUpdateWidget(covariant _WorkspaceMarkdownRelativeImage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.rawTargetPath != widget.rawTargetPath ||
        oldWidget.currentMarkdownPath != widget.currentMarkdownPath) {
      unawaited(_load());
    }
  }

  Future<void> _load() async {
    setState(() => _loading = true);
    final target = _resolveWorkspacePath();
    Uint8List? loaded;
    if (target.startsWith('data:image/')) {
      final comma = target.indexOf(',');
      if (comma > 0) {
        try {
          loaded = base64Decode(target.substring(comma + 1).trim());
        } catch (_) {}
      }
    } else if (target.isNotEmpty) {
      loaded = await ProviderScope.containerOf(context, listen: false)
          .read(appProvider.notifier)
          .readWorkspaceFileBytes(target);
    }
    if (!mounted) return;
    setState(() {
      _bytes = (loaded != null && loaded.isNotEmpty) ? loaded : null;
      _loading = false;
    });
  }

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    if (_loading) {
      return Container(
        height: 110,
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: t.fill1,
          borderRadius: BorderRadius.circular(12),
        ),
        child: GrassBagActivityIndicator(radius: 9, color: t.text3),
      );
    }
    final data = _bytes;
    if (data == null) {
      return Container(
        padding: const EdgeInsets.all(10),
        decoration: BoxDecoration(
          color: t.fill2,
          borderRadius: BorderRadius.circular(12),
        ),
        child: Text(
          widget.altText.isEmpty ? widget.rawTargetPath : widget.altText,
          style: TextStyle(fontSize: 12, color: t.text3),
        ),
      );
    }
    final cleanLower = widget.rawTargetPath.split('?').first.toLowerCase();
    if (cleanLower.endsWith('.svg')) {
      final svgText = utf8.decode(data, allowMalformed: true);
      return ClipRRect(
        borderRadius: BorderRadius.circular(12),
        child: SizedBox(
          height: 200,
          child: SvgVectorPreviewPane(svgMarkup: svgText, isDark: t.isDark),
        ),
      );
    }
    return GestureDetector(
      onTap: () => showImagePreviewDialog(
        context,
        bytes: data,
        title: widget.altText.isEmpty ? '图片预览' : widget.altText,
      ),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(12),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxHeight: 220),
          child: Image.memory(
            data,
            fit: BoxFit.contain,
            errorBuilder: (_, __, ___) => Container(
              padding: const EdgeInsets.all(10),
              color: t.fill2,
              child: Text(
                widget.altText.isEmpty ? widget.rawTargetPath : widget.altText,
                style: TextStyle(fontSize: 12, color: t.text3),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
