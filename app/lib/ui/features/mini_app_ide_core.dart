import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/material.dart';

import '../../theme/grassbag_theme.dart';
import '../../ui_adapter/scripting_modules.dart';
import '../../ui_adapter/ui_adapter.dart';

// ---------------------------------------------------------------------------
// Real-Time Syntax Highlighting TextEditingController (TS/TSX/JS/JSON/MD)
// ---------------------------------------------------------------------------

class MiniAppCodeHighlightController extends TextEditingController {
  MiniAppCodeHighlightController({
    super.text,
    String fileName = 'index.tsx',
  }) : _fileName = fileName;

  String _fileName;
  String _searchQuery = '';
  bool _searchCaseSensitive = false;
  bool _searchRegex = false;
  int _activeMatchIndex = -1;

  // Syntax highlight + search match overlay cache (excludes IME composing overlay
  // so cursor/selection changes and composing updates avoid re-running RegExp).
  String? _cachedSource;
  String? _cachedFileName;
  bool? _cachedIsDark;
  TextStyle? _cachedBaseStyle;
  String? _cachedSearchQuery;
  bool? _cachedSearchCaseSensitive;
  bool? _cachedSearchRegex;
  int? _cachedActiveMatchIndex;
  Color? _cachedMatchBg;
  Color? _cachedActiveBg;
  List<TextSpan>? _cachedSpans;
  int _highlightBuildCount = 0;

  @visibleForTesting
  int get debugHighlightBuildCount => _highlightBuildCount;

  String get fileName => _fileName;
  String get searchQuery => _searchQuery;
  bool get searchCaseSensitive => _searchCaseSensitive;
  bool get searchRegex => _searchRegex;
  int get activeMatchIndex => _activeMatchIndex;

  void setFileName(String name) {
    if (_fileName == name) return;
    _fileName = name;
    notifyListeners();
  }

  void setSearchHighlight({
    required String query,
    bool caseSensitive = false,
    bool useRegex = false,
    int activeMatchIndex = -1,
  }) {
    if (_searchQuery == query &&
        _searchCaseSensitive == caseSensitive &&
        _searchRegex == useRegex &&
        _activeMatchIndex == activeMatchIndex) {
      return;
    }
    _searchQuery = query;
    _searchCaseSensitive = caseSensitive;
    _searchRegex = useRegex;
    _activeMatchIndex = activeMatchIndex;
    notifyListeners();
  }

  static const Set<String> _tsKeywords = <String>{
    'import',
    'export',
    'from',
    'default',
    'as',
    'satisfies',
    'const',
    'let',
    'var',
    'function',
    'async',
    'await',
    'return',
    'if',
    'else',
    'switch',
    'case',
    'break',
    'continue',
    'for',
    'of',
    'in',
    'while',
    'do',
    'try',
    'catch',
    'finally',
    'throw',
    'new',
    'class',
    'extends',
    'implements',
    'interface',
    'type',
    'enum',
    'declare',
    'namespace',
    'abstract',
    'public',
    'private',
    'protected',
    'readonly',
    'static',
    'override',
    'get',
    'set',
    'typeof',
    'instanceof',
    'keyof',
    'infer',
    'void',
    'delete',
    'yield',
    'this',
    'super',
  };

  static const Set<String> _tsLiterals = <String>{
    'true',
    'false',
    'null',
    'undefined',
    'NaN',
    'Infinity',
  };

  static const Set<String> _tsBuiltinTypesAndApis = <String>{
    'string',
    'number',
    'boolean',
    'any',
    'unknown',
    'never',
    'object',
    'Record',
    'Partial',
    'Required',
    'Pick',
    'Omit',
    'Array',
    'Map',
    'Set',
    'Promise',
    'Date',
    'RegExp',
    'Error',
    'Uint8Array',
    'URL',
    'URLSearchParams',
    'Headers',
    'FormData',
    'Request',
    'Response',
    'AbortController',
    'WebSocket',
    'Navigation',
    'Script',
    'Widget',
    'Storage',
    'FileManager',
    'Path',
    'Dialog',
    'Device',
    'Crypto',
    'Data',
    'Location',
    'AudioPlayer',
    'Calendar',
    'Reminder',
    'Contacts',
    'Database',
    'Zip',
    'QuickLook',
    'LiveActivity',
    'Keychain',
    'Pasteboard',
    'HapticFeedback',
    'Notification',
    'Safari',
    'ShareSheet',
    'Speech',
    'Photos',
    'Camera',
    'DocumentPicker',
    'UIImage',
    'UUID',
    'SharedAudioSession',
    'VideoPlaybackController',
    'DragGesture',
    'GrassBag',
    'console',
    'JSON',
    'Math',
    'Object',
    'String',
    'Number',
    'Boolean',
    'fetch',
    'useState',
    'useEffect',
    'useLayoutEffect',
    'useMemo',
    'useCallback',
    'useRef',
    'useReducer',
    'useObservable',
    'useContext',
    'createContext',
    'useColorScheme',
    'useDismiss',
    'useWindowDimensions',
    'useNavigation',
    'useId',
    'memo',
    'forwardRef',
  };

  static final RegExp _codeTokenRe = RegExp(
    r'(//[^\n]*|/\*[\s\S]*?\*/|'
    r'`(?:\\.|[^`\\])*`|'
    r'"(?:\\.|[^"\\])*"|'
    r"'(?:\\.|[^'\\])*'|"
    r'</?[A-Z][A-Za-z0-9_.]*|'
    r'\b0[xX][0-9a-fA-F_]+n?\b|\b0[bB][01_]+n?\b|\b0[oO][0-7_]+n?\b|\b\d+(?:\.\d+)?(?:[eE][+-]?\d+)?n?\b|'
    r'\b[A-Za-z_$][A-Za-z0-9_$]*\b)',
  );

  static final RegExp _jsonTokenRe = RegExp(
    r'("(?:\\.|[^"\\])*"\s*:|'
    r'"(?:\\.|[^"\\])*"|'
    r'\b(?:true|false|null)\b|'
    r'-?\b\d+(?:\.\d+)?(?:[eE][+-]?\d+)?\b)',
  );

  /// Computes all in-file search match ranges for [text].
  List<({int start, int end})> findSearchMatches() {
    return computeSearchMatches(
      text,
      _searchQuery,
      caseSensitive: _searchCaseSensitive,
      useRegex: _searchRegex,
    );
  }

  static List<({int start, int end})> computeSearchMatches(
    String source,
    String query, {
    bool caseSensitive = false,
    bool useRegex = false,
  }) {
    if (query.isEmpty || source.isEmpty) return const [];
    try {
      final re = RegExp(
        useRegex ? query : RegExp.escape(query),
        caseSensitive: caseSensitive,
        multiLine: true,
      );
      final out = <({int start, int end})>[];
      for (final m in re.allMatches(source)) {
        if (m.end > m.start) {
          out.add((start: m.start, end: m.end));
          if (out.length >= 1000) break;
        }
      }
      return out;
    } catch (_) {
      return const [];
    }
  }

  @override
  TextSpan buildTextSpan({
    required BuildContext context,
    TextStyle? style,
    required bool withComposing,
  }) {
    final baseStyle = style ?? const TextStyle();
    final source = text;
    if (source.isEmpty) {
      return TextSpan(style: baseStyle, text: '');
    }
    // Performance guard for huge data-URL binary assets or enormous pasted files
    if (source.length > 60000 || source.startsWith('data:')) {
      return super.buildTextSpan(
        context: context,
        style: baseStyle,
        withComposing: withComposing,
      );
    }

    final t = GrassBagTokens.of(context);
    final isDark = t.isDark;
    final matchBg = t.warn.withValues(alpha: isDark ? 0.34 : 0.28);
    final activeBg = t.primary.withValues(alpha: isDark ? 0.55 : 0.42);

    List<TextSpan> spans;
    final cacheHit = _cachedSpans != null &&
        _cachedSource == source &&
        _cachedFileName == _fileName &&
        _cachedIsDark == isDark &&
        _cachedBaseStyle == baseStyle &&
        _cachedSearchQuery == _searchQuery &&
        _cachedSearchCaseSensitive == _searchCaseSensitive &&
        _cachedSearchRegex == _searchRegex &&
        _cachedActiveMatchIndex == _activeMatchIndex &&
        _cachedMatchBg == matchBg &&
        _cachedActiveBg == activeBg;

    if (cacheHit) {
      spans = _cachedSpans!;
    } else {
      _highlightBuildCount++;
      final palette = _IdeSyntaxPalette.forTheme(isDark, t);
      final lower = _fileName.toLowerCase();
      final isJson = lower.endsWith('.json');
      final isMd = lower.endsWith('.md') || lower.endsWith('.txt');

      var computed = isMd
          ? _highlightMarkdown(source, baseStyle, palette)
          : (isJson
              ? _highlightJson(source, baseStyle, palette)
              : _highlightCode(source, baseStyle, palette));

      // Overlay search match background highlights while preserving exact 1:1 text offsets
      if (_searchQuery.isNotEmpty) {
        final matches = findSearchMatches();
        if (matches.isNotEmpty) {
          computed = _overlayMatchHighlights(
            computed,
            matches,
            activeIndex: _activeMatchIndex,
            matchBg: matchBg,
            activeBg: activeBg,
          );
        }
      }

      spans = List<TextSpan>.unmodifiable(computed);
      _cachedSource = source;
      _cachedFileName = _fileName;
      _cachedIsDark = isDark;
      _cachedBaseStyle = baseStyle;
      _cachedSearchQuery = _searchQuery;
      _cachedSearchCaseSensitive = _searchCaseSensitive;
      _cachedSearchRegex = _searchRegex;
      _cachedActiveMatchIndex = _activeMatchIndex;
      _cachedMatchBg = matchBg;
      _cachedActiveBg = activeBg;
      _cachedSpans = spans;
    }

    if (withComposing && value.isComposingRangeValid) {
      final compStart = value.composing.start.clamp(0, source.length);
      final compEnd = value.composing.end.clamp(0, source.length);
      if (compEnd > compStart) {
        return TextSpan(
          style: baseStyle,
          children: _overlayComposingUnderline(
            spans,
            compStart,
            compEnd,
            baseStyle,
          ),
        );
      }
    }

    return TextSpan(style: baseStyle, children: spans);
  }

  static List<TextSpan> _overlayComposingUnderline(
    List<TextSpan> spans,
    int compStart,
    int compEnd,
    TextStyle baseStyle,
  ) {
    final out = <TextSpan>[];
    var offset = 0;

    for (final span in spans) {
      final txt = span.text ?? '';
      if (txt.isEmpty) continue;
      final spanStart = offset;
      final spanEnd = offset + txt.length;

      if (spanEnd <= compStart || spanStart >= compEnd) {
        out.add(span);
      } else {
        final localStart = math.max(compStart, spanStart) - spanStart;
        final localEnd = math.min(compEnd, spanEnd) - spanStart;
        if (localStart > 0) {
          out.add(TextSpan(text: txt.substring(0, localStart), style: span.style));
        }
        if (localEnd > localStart) {
          final existingDeco = (span.style ?? baseStyle).decoration;
          final mergedDeco =
              (existingDeco == null || existingDeco == TextDecoration.none)
                  ? TextDecoration.underline
                  : TextDecoration.combine(<TextDecoration>[
                      existingDeco,
                      TextDecoration.underline,
                    ]);
          out.add(
            TextSpan(
              text: txt.substring(localStart, localEnd),
              style: (span.style ?? const TextStyle()).copyWith(
                decoration: mergedDeco,
              ),
            ),
          );
        }
        if (localEnd < txt.length) {
          out.add(TextSpan(text: txt.substring(localEnd), style: span.style));
        }
      }
      offset = spanEnd;
    }
    return out;
  }

  List<TextSpan> _highlightCode(
    String source,
    TextStyle base,
    _IdeSyntaxPalette p,
  ) {
    final out = <TextSpan>[];
    var cursor = 0;
    for (final m in _codeTokenRe.allMatches(source)) {
      if (m.start > cursor) {
        out.add(TextSpan(text: source.substring(cursor, m.start)));
      }
      final tok = m.group(0)!;
      TextStyle? tokStyle;
      if (tok.startsWith('//') || tok.startsWith('/*')) {
        tokStyle = base.copyWith(color: p.comment, fontStyle: FontStyle.italic);
      } else if (tok.startsWith('"') || tok.startsWith("'") || tok.startsWith('`')) {
        tokStyle = base.copyWith(color: p.string);
      } else if (tok.startsWith('<')) {
        tokStyle = base.copyWith(color: p.jsxTag, fontWeight: FontWeight.w600);
      } else if (tok.codeUnitAt(0) >= 0x30 && tok.codeUnitAt(0) <= 0x39) {
        tokStyle = base.copyWith(color: p.number);
      } else if (_tsKeywords.contains(tok)) {
        tokStyle = base.copyWith(color: p.keyword, fontWeight: FontWeight.w600);
      } else if (_tsLiterals.contains(tok)) {
        tokStyle = base.copyWith(color: p.number, fontWeight: FontWeight.w600);
      } else if (_tsBuiltinTypesAndApis.contains(tok)) {
        tokStyle = base.copyWith(color: p.apiType);
      } else if (m.end < source.length && source.codeUnitAt(m.end) == 0x28 /* ( */) {
        tokStyle = base.copyWith(color: p.functionCall);
      } else if (tok.codeUnitAt(0) >= 0x41 && tok.codeUnitAt(0) <= 0x5A) {
        tokStyle = base.copyWith(color: p.typeName);
      }
      out.add(TextSpan(text: tok, style: tokStyle));
      cursor = m.end;
    }
    if (cursor < source.length) {
      out.add(TextSpan(text: source.substring(cursor)));
    }
    return out;
  }

  List<TextSpan> _highlightJson(
    String source,
    TextStyle base,
    _IdeSyntaxPalette p,
  ) {
    final out = <TextSpan>[];
    var cursor = 0;
    for (final m in _jsonTokenRe.allMatches(source)) {
      if (m.start > cursor) {
        out.add(TextSpan(text: source.substring(cursor, m.start)));
      }
      final tok = m.group(0)!;
      if (tok.startsWith('"') && tok.endsWith(':')) {
        final keyEnd = tok.lastIndexOf('"') + 1;
        out.add(TextSpan(
          text: tok.substring(0, keyEnd),
          style: base.copyWith(color: p.jsxTag, fontWeight: FontWeight.w600),
        ));
        if (keyEnd < tok.length) {
          out.add(TextSpan(text: tok.substring(keyEnd)));
        }
      } else if (tok.startsWith('"')) {
        out.add(TextSpan(text: tok, style: base.copyWith(color: p.string)));
      } else if (tok == 'true' || tok == 'false' || tok == 'null') {
        out.add(TextSpan(
          text: tok,
          style: base.copyWith(color: p.keyword, fontWeight: FontWeight.w600),
        ));
      } else {
        out.add(TextSpan(text: tok, style: base.copyWith(color: p.number)));
      }
      cursor = m.end;
    }
    if (cursor < source.length) {
      out.add(TextSpan(text: source.substring(cursor)));
    }
    return out;
  }

  List<TextSpan> _highlightMarkdown(
    String source,
    TextStyle base,
    _IdeSyntaxPalette p,
  ) {
    final out = <TextSpan>[];
    final lines = source.split('\n');
    for (var i = 0; i < lines.length; i++) {
      final line = lines[i];
      final suffix = i + 1 < lines.length ? '\n' : '';
      if (line.startsWith('#')) {
        out.add(TextSpan(
          text: '$line$suffix',
          style: base.copyWith(color: p.jsxTag, fontWeight: FontWeight.w700),
        ));
      } else if (line.trimLeft().startsWith('```')) {
        out.add(TextSpan(
          text: '$line$suffix',
          style: base.copyWith(color: p.comment, fontWeight: FontWeight.w600),
        ));
      } else {
        out.add(TextSpan(text: '$line$suffix'));
      }
    }
    return out;
  }

  static List<TextSpan> _overlayMatchHighlights(
    List<TextSpan> spans,
    List<({int start, int end})> matches, {
    required int activeIndex,
    required Color matchBg,
    required Color activeBg,
  }) {
    final out = <TextSpan>[];
    var offset = 0;
    var mIdx = 0;

    for (final span in spans) {
      final txt = span.text ?? '';
      if (txt.isEmpty) continue;
      final spanStart = offset;
      final spanEnd = offset + txt.length;
      var local = 0;

      while (mIdx < matches.length && matches[mIdx].end <= spanStart) {
        mIdx++;
      }

      var curM = mIdx;
      while (curM < matches.length && matches[curM].start < spanEnd) {
        final m = matches[curM];
        final hlStart = math.max(m.start, spanStart) - spanStart;
        final hlEnd = math.min(m.end, spanEnd) - spanStart;
        if (hlStart > local) {
          out.add(TextSpan(text: txt.substring(local, hlStart), style: span.style));
        }
        if (hlEnd > hlStart) {
          final bg = curM == activeIndex ? activeBg : matchBg;
          out.add(TextSpan(
            text: txt.substring(hlStart, hlEnd),
            style: (span.style ?? const TextStyle()).copyWith(backgroundColor: bg),
          ));
        }
        local = hlEnd;
        if (m.end <= spanEnd) {
          curM++;
        } else {
          break;
        }
      }

      if (local < txt.length) {
        out.add(TextSpan(text: txt.substring(local), style: span.style));
      }
      offset = spanEnd;
    }
    return out;
  }
}

class _IdeSyntaxPalette {
  const _IdeSyntaxPalette({
    required this.keyword,
    required this.string,
    required this.comment,
    required this.number,
    required this.jsxTag,
    required this.apiType,
    required this.functionCall,
    required this.typeName,
  });

  final Color keyword;
  final Color string;
  final Color comment;
  final Color number;
  final Color jsxTag;
  final Color apiType;
  final Color functionCall;
  final Color typeName;

  factory _IdeSyntaxPalette.forTheme(bool isDark, GrassBagTokens t) {
    if (isDark) {
      return const _IdeSyntaxPalette(
        keyword: Color(0xFFFF7AB2),
        string: Color(0xFFFF9E64),
        comment: Color(0xFF7A869A),
        number: Color(0xFFD9C97C),
        jsxTag: Color(0xFF6BDFFF),
        apiType: Color(0xFF7EE787),
        functionCall: Color(0xFF79C0FF),
        typeName: Color(0xFFD2A8FF),
      );
    }
    return const _IdeSyntaxPalette(
      keyword: Color(0xFFAD2176),
      string: Color(0xFFC41A16),
      comment: Color(0xFF6A737D),
      number: Color(0xFF1C00CF),
      jsxTag: Color(0xFF0B6FA4),
      apiType: Color(0xFF0E7A5F),
      functionCall: Color(0xFF2855B8),
      typeName: Color(0xFF6F42C1),
    );
  }
}

// ---------------------------------------------------------------------------
// IDE Project Data Structures
// ---------------------------------------------------------------------------

class IdeTreeNode {
  const IdeTreeNode({
    required this.name,
    required this.path,
    required this.isFolder,
    this.depth = 0,
    this.children = const [],
  });

  final String name;
  final String path;
  final bool isFolder;
  final int depth;
  final List<IdeTreeNode> children;
}

class IdeDiagnostic {
  const IdeDiagnostic({
    required this.file,
    required this.line,
    required this.column,
    required this.message,
    this.severity = 'error',
  });

  final String file;
  final int line;
  final int column;
  final String message;
  final String severity; // error | warning

  String get formatted => line > 0 ? '$file:$line:$column — $message' : '$file — $message';
}

class IdeSearchHit {
  const IdeSearchHit({
    required this.file,
    required this.line,
    required this.column,
    required this.lineText,
    required this.offsetStart,
    required this.offsetEnd,
  });

  final String file;
  final int line;
  final int column;
  final String lineText;
  final int offsetStart;
  final int offsetEnd;
}

class _IdeProjectSnapshot {
  const _IdeProjectSnapshot({
    required this.files,
    required this.folders,
    required this.activeFile,
    required this.entryFile,
    required this.widgetFile,
    required this.label,
  });

  final Map<String, String> files;
  final Set<String> folders;
  final String activeFile;
  final String entryFile;
  final String? widgetFile;
  final String label;
}

// ---------------------------------------------------------------------------
// Mature Mini-App IDE Virtual File System, Diagnostics, Undo/Redo & Search
// ---------------------------------------------------------------------------

class MiniAppIdeProjectController extends ChangeNotifier {
  MiniAppIdeProjectController({required GbMiniAppPackage initialPackage}) {
    final editable = initialPackage.builtIn
        ? initialPackage.copyWith(
            id: '${initialPackage.id}-custom',
            name: '${initialPackage.name}（定制版）',
            author: '我',
            builtIn: false,
          )
        : initialPackage;
    _package = editable;
    if (editable.isScripting) {
      _files = Map<String, String>.from(editable.files);
      if (!_files.containsKey(editable.entryFile)) {
        _files[editable.entryFile] = '';
      }
      if (!_files.keys.any((k) => k.toLowerCase() == 'script.json')) {
        _files['script.json'] = GbMiniAppAiSkill.buildDefaultScriptJson(editable);
      }
      _activeFile = editable.entryFile;
    } else {
      _files = <String, String>{'schema.json': editable.toPrettyJson()};
      _activeFile = 'schema.json';
    }
    _openTabs = <String>[_activeFile];
    _rememberSavedFiles();
    _rebuildInferredFolders();
    _expandAllCurrentFolders();
    revalidate();
  }

  late GbMiniAppPackage _package;
  late Map<String, String> _files;
  late Map<String, String> _savedFilesSnapshot;
  final Set<String> _explicitFolders = <String>{};
  final Set<String> _expandedFolders = <String>{};
  late List<String> _openTabs;
  late String _activeFile;
  List<IdeDiagnostic> _diagnostics = const [];
  final List<_IdeProjectSnapshot> _undoStack = <_IdeProjectSnapshot>[];
  final List<_IdeProjectSnapshot> _redoStack = <_IdeProjectSnapshot>[];
  _IdeProjectSnapshot? _lastAiBackup;
  int _lastTypedAtMs = 0;

  static const int _maxHistory = 50;

  GbMiniAppPackage get package => _package;
  bool get isScripting => _package.isScripting;
  Map<String, String> get files => Map<String, String>.unmodifiable(_files);
  List<String> get openTabs => List<String>.unmodifiable(_openTabs);
  String get activeFile => _activeFile;
  String get activeContent => _files[_activeFile] ?? '';
  List<IdeDiagnostic> get diagnostics => List<IdeDiagnostic>.unmodifiable(_diagnostics);
  List<String> get errorStrings => [for (final d in _diagnostics) d.formatted];
  bool get hasErrors => _diagnostics.isNotEmpty;
  bool get canUndo => _undoStack.isNotEmpty;
  bool get canRedo => _redoStack.isNotEmpty;
  bool get canRevertLastAiPatch => _lastAiBackup != null;
  Set<String> get expandedFolders => Set<String>.unmodifiable(_expandedFolders);

  bool isFileDirty(String path) => _files[path] != _savedFilesSnapshot[path];
  bool get hasUnsavedChanges {
    if (_files.length != _savedFilesSnapshot.length) return true;
    for (final e in _files.entries) {
      if (_savedFilesSnapshot[e.key] != e.value) return true;
    }
    return false;
  }

  bool isBinaryAsset(String path) => (_files[path] ?? '').startsWith('data:');

  List<IdeDiagnostic> diagnosticsForFile(String path) =>
      _diagnostics.where((d) => d.file == path).toList(growable: false);

  String? get activeFolderPath {
    final slash = _activeFile.lastIndexOf('/');
    return slash > 0 ? _activeFile.substring(0, slash) : null;
  }

  void _rebuildInferredFolders() {
    for (final path in _files.keys) {
      final parts = path.split('/');
      var acc = '';
      for (var i = 0; i < parts.length - 1; i++) {
        acc = acc.isEmpty ? parts[i] : '$acc/${parts[i]}';
        _explicitFolders.add(acc);
      }
    }
  }

  void _expandAllCurrentFolders() {
    _expandedFolders.addAll(_explicitFolders);
  }

  void toggleFolder(String folderPath) {
    if (_expandedFolders.contains(folderPath)) {
      _expandedFolders.remove(folderPath);
    } else {
      _expandedFolders.add(folderPath);
    }
    notifyListeners();
  }

  void expandAllFolders() {
    _rebuildInferredFolders();
    _expandedFolders.addAll(_explicitFolders);
    notifyListeners();
  }

  void collapseAllFolders() {
    _expandedFolders.clear();
    notifyListeners();
  }

  /// Builds a hierarchical sorted file tree (folders first, then files; case-insensitive).
  List<IdeTreeNode> buildFileTree({String filter = ''}) {
    final q = filter.trim().toLowerCase();
    final folderMap = <String, Set<String>>{'': <String>{}};
    final fileMap = <String, List<String>>{'': <String>[]};

    void ensureFolder(String folderPath) {
      if (folderPath.isEmpty) return;
      final parts = folderPath.split('/');
      var parent = '';
      for (final seg in parts) {
        final next = parent.isEmpty ? seg : '$parent/$seg';
        folderMap.putIfAbsent(parent, () => <String>{}).add(next);
        folderMap.putIfAbsent(next, () => <String>{});
        fileMap.putIfAbsent(next, () => <String>[]);
        parent = next;
      }
    }

    if (q.isEmpty) {
      for (final dir in _explicitFolders) {
        ensureFolder(dir);
      }
    }
    for (final path in _files.keys) {
      if (q.isNotEmpty && !path.toLowerCase().contains(q)) continue;
      final slash = path.lastIndexOf('/');
      final parent = slash > 0 ? path.substring(0, slash) : '';
      ensureFolder(parent);
      fileMap.putIfAbsent(parent, () => <String>[]).add(path);
    }

    List<IdeTreeNode> buildAt(String dirPath, int depth) {
      final childDirs = (folderMap[dirPath]?.toList() ?? <String>[])
        ..sort((a, b) => a.toLowerCase().compareTo(b.toLowerCase()));
      final childFiles = (fileMap[dirPath]?.toList() ?? <String>[])
        ..sort((a, b) {
          // Put entryFile and script.json prominently at root
          if (dirPath.isEmpty) {
            int rank(String p) {
              if (p == _package.entryFile) return 0;
              if (p == _package.widgetFile) return 1;
              if (p.toLowerCase() == 'script.json') return 2;
              return 3;
            }
            final diff = rank(a) - rank(b);
            if (diff != 0) return diff;
          }
          return a.toLowerCase().compareTo(b.toLowerCase());
        });

      final nodes = <IdeTreeNode>[];
      for (final d in childDirs) {
        final name = d.split('/').last;
        nodes.add(IdeTreeNode(
          name: name,
          path: d,
          isFolder: true,
          depth: depth,
          children: buildAt(d, depth + 1),
        ));
      }
      for (final f in childFiles) {
        final name = f.split('/').last;
        nodes.add(IdeTreeNode(
          name: name,
          path: f,
          isFolder: false,
          depth: depth,
        ));
      }
      return nodes;
    }

    return buildAt('', 0);
  }

  /// Flattens the visible tree honoring [_expandedFolders] (or expanding all while filtering).
  List<IdeTreeNode> buildVisibleTreeRows({String filter = ''}) {
    final forceExpand = filter.trim().isNotEmpty;
    final roots = buildFileTree(filter: filter);
    final rows = <IdeTreeNode>[];
    void walk(List<IdeTreeNode> list) {
      for (final n in list) {
        rows.add(n);
        if (n.isFolder && (forceExpand || _expandedFolders.contains(n.path))) {
          walk(n.children);
        }
      }
    }
    walk(roots);
    return rows;
  }

  // -------------------------------------------------------------------------
  // History (Undo / Redo)
  // -------------------------------------------------------------------------

  _IdeProjectSnapshot _captureSnapshot(String label) => _IdeProjectSnapshot(
        files: Map<String, String>.from(_files),
        folders: Set<String>.from(_explicitFolders),
        activeFile: _activeFile,
        entryFile: _package.entryFile,
        widgetFile: _package.widgetFile,
        label: label,
      );

  void _pushUndo(String label) {
    _undoStack.add(_captureSnapshot(label));
    if (_undoStack.length > _maxHistory) {
      _undoStack.removeAt(0);
    }
    _redoStack.clear();
  }

  void _restoreSnapshot(_IdeProjectSnapshot snap) {
    _files = Map<String, String>.from(snap.files);
    _explicitFolders
      ..clear()
      ..addAll(snap.folders);
    _rebuildInferredFolders();
    _openTabs.removeWhere((t) => !_files.containsKey(t));
    if (_files.containsKey(snap.activeFile)) {
      _activeFile = snap.activeFile;
    } else if (_files.isNotEmpty) {
      _activeFile = _files.keys.first;
    }
    if (!_openTabs.contains(_activeFile) && _files.containsKey(_activeFile)) {
      _openTabs.add(_activeFile);
    }
    _package = _package.copyWith(
      entryFile: _files.containsKey(snap.entryFile) ? snap.entryFile : _activeFile,
      widgetFile: (snap.widgetFile != null && _files.containsKey(snap.widgetFile))
          ? snap.widgetFile
          : null,
    );
    revalidate();
  }

  bool undo() {
    if (_undoStack.isEmpty) return false;
    final prev = _undoStack.removeLast();
    _redoStack.add(_captureSnapshot('redo'));
    _restoreSnapshot(prev);
    return true;
  }

  bool redo() {
    if (_redoStack.isEmpty) return false;
    final next = _redoStack.removeLast();
    _undoStack.add(_captureSnapshot('undo'));
    _restoreSnapshot(next);
    return true;
  }

  // -------------------------------------------------------------------------
  // Tab & File Content Operations
  // -------------------------------------------------------------------------

  void selectFile(String path) {
    if (!_files.containsKey(path)) return;
    _activeFile = path;
    if (!_openTabs.contains(path)) {
      _openTabs.add(path);
    }
    // Expand parent folders so the selected file is visible in Explorer
    final parts = path.split('/');
    var acc = '';
    for (var i = 0; i < parts.length - 1; i++) {
      acc = acc.isEmpty ? parts[i] : '$acc/${parts[i]}';
      _expandedFolders.add(acc);
    }
    notifyListeners();
  }

  void closeTab(String path) {
    if (_openTabs.length <= 1) return;
    final idx = _openTabs.indexOf(path);
    if (idx < 0) return;
    _openTabs.removeAt(idx);
    if (_activeFile == path) {
      _activeFile = _openTabs[math.max(0, idx - 1)];
    }
    notifyListeners();
  }

  void closeOtherTabs(String keepPath) {
    if (!_files.containsKey(keepPath)) return;
    _openTabs = <String>[keepPath];
    _activeFile = keepPath;
    notifyListeners();
  }

  void updateActiveFileContent(String content, {bool forceHistoryCheckpoint = false}) {
    final prev = _files[_activeFile] ?? '';
    if (prev == content) return;
    final now = DateTime.now().millisecondsSinceEpoch;
    if (forceHistoryCheckpoint || (now - _lastTypedAtMs) > 900) {
      _pushUndo('edit:$_activeFile');
    }
    _lastTypedAtMs = now;
    _files[_activeFile] = content;
    revalidate();
  }

  // -------------------------------------------------------------------------
  // File & Folder CRUD
  // -------------------------------------------------------------------------

  static String normalizePath(String raw) {
    var p = raw.replaceAll('\\', '/').trim();
    p = p.replaceAll(RegExp(r'/+'), '/');
    p = p.replaceFirst(RegExp(r'^/+'), '');
    p = p.replaceFirst(RegExp(r'/+$'), '');
    if (p.split('/').any((seg) => seg == '..' || seg == '.')) return '';
    return p;
  }

  static String defaultStarterForPath(String path) {
    final lower = path.toLowerCase();
    final baseName = path.split('/').last.replaceAll(RegExp(r'\.[^.]+$'), '');
    final pascal = baseName
        .split(RegExp(r'[^a-zA-Z0-9]+'))
        .where((s) => s.isNotEmpty)
        .map((s) => '${s[0].toUpperCase()}${s.substring(1)}')
        .join();
    final compName = pascal.isNotEmpty ? pascal : 'CustomCard';

    if (lower == 'widget.tsx') {
      return '''import { Widget, VStack, HStack, Text, Badge } from "scripting";

Widget.present(
  <VStack spacing={8} padding={14}>
    <HStack>
      <Text font="headline">桌面小组件</Text>
      <Badge label="实时" tone="accent" />
    </HStack>
    <Text font="caption" foregroundStyle="secondaryLabel">
      在 widget.tsx 中自定义你的小组件视图
    </Text>
  </VStack>
);
''';
    }
    if (lower.endsWith('.tsx') || lower.endsWith('.jsx')) {
      return '''import { VStack, Text } from "scripting";

export interface ${compName}Props {
  title: string;
}

export function $compName({ title }: ${compName}Props) {
  return (
    <VStack spacing={6} padding={12}>
      <Text font="headline">{title}</Text>
    </VStack>
  );
}
''';
    }
    if (lower.endsWith('.json')) {
      return '{\n  "key": "value"\n}\n';
    }
    if (lower.endsWith('.md')) {
      return '# $compName\n\n在此编写模块说明文档。\n';
    }
    if (lower.endsWith('.ts') || lower.endsWith('.js')) {
      return '''export function formatLabel(input: string): string {
  return input.trim();
}
''';
    }
    return '';
  }

  String? createFile(String rawPath, {String? content}) {
    if (!isScripting) return '声明式 JSON 模式仅支持单文件 schema.json';
    final path = normalizePath(rawPath);
    if (path.isEmpty) return '文件名无效（不能包含 .. 或为空）';
    if (_files.containsKey(path)) {
      selectFile(path);
      return null;
    }
    _pushUndo('create:$path');
    final body = content ?? defaultStarterForPath(path);
    _files[path] = body;
    _rebuildInferredFolders();
    if (!_openTabs.contains(path)) _openTabs.add(path);
    _activeFile = path;
    // Expand parent folders
    final slash = path.lastIndexOf('/');
    if (slash > 0) _expandedFolders.add(path.substring(0, slash));
    if (path.toLowerCase() == 'widget.tsx' && _package.widgetFile == null) {
      _package = _package.copyWith(widgetFile: path);
    }
    revalidate();
    return null;
  }

  String? createFolder(String rawPath) {
    if (!isScripting) return '声明式 JSON 模式不支持目录';
    final path = normalizePath(rawPath);
    if (path.isEmpty) return '文件夹名称无效';
    _pushUndo('mkdir:$path');
    final parts = path.split('/');
    var acc = '';
    for (final seg in parts) {
      acc = acc.isEmpty ? seg : '$acc/$seg';
      _explicitFolders.add(acc);
      _expandedFolders.add(acc);
    }
    notifyListeners();
    return null;
  }

  String? renamePath(String oldRaw, String newRaw) {
    if (!isScripting) return '声明式 JSON 模式不支持重命名';
    final oldPath = normalizePath(oldRaw);
    final newPath = normalizePath(newRaw);
    if (oldPath.isEmpty || newPath.isEmpty) return '目标路径无效';
    if (oldPath == newPath) return null;

    final isFile = _files.containsKey(oldPath);
    final isFolder = !isFile &&
        (_explicitFolders.contains(oldPath) ||
            _files.keys.any((k) => k.startsWith('$oldPath/')));
    if (!isFile && !isFolder) return '找不到路径: $oldPath';

    if (isFile) {
      if (_files.containsKey(newPath)) return '目标文件已存在: $newPath';
      _pushUndo('rename:$oldPath->$newPath');
      final content = _files.remove(oldPath) ?? '';
      _files[newPath] = content;
      _openTabs = _openTabs.map((t) => t == oldPath ? newPath : t).toList();
      if (_activeFile == oldPath) _activeFile = newPath;
      if (_package.entryFile == oldPath) {
        _package = _package.copyWith(entryFile: newPath);
      }
      if (_package.widgetFile == oldPath) {
        _package = _package.copyWith(widgetFile: newPath);
      }
      _rebuildInferredFolders();
      revalidate();
      return null;
    }

    // Folder rename: move all nested files & subfolders
    if (newPath.startsWith('$oldPath/')) return '不能将文件夹移动到自身子目录下';
    _pushUndo('renameDir:$oldPath->$newPath');
    final prefix = '$oldPath/';
    final nextFiles = <String, String>{};
    for (final e in _files.entries) {
      if (e.key.startsWith(prefix)) {
        nextFiles['$newPath/${e.key.substring(prefix.length)}'] = e.value;
      } else {
        nextFiles[e.key] = e.value;
      }
    }
    _files = nextFiles;

    final nextFolders = <String>{};
    for (final dir in _explicitFolders) {
      if (dir == oldPath) {
        nextFolders.add(newPath);
      } else if (dir.startsWith(prefix)) {
        nextFolders.add('$newPath/${dir.substring(prefix.length)}');
      } else {
        nextFolders.add(dir);
      }
    }
    _explicitFolders
      ..clear()
      ..addAll(nextFolders);
    _expandedFolders.add(newPath);

    _openTabs = _openTabs
        .map((t) => t.startsWith(prefix) ? '$newPath/${t.substring(prefix.length)}' : t)
        .toList();
    if (_activeFile.startsWith(prefix)) {
      _activeFile = '$newPath/${_activeFile.substring(prefix.length)}';
    }
    if (_package.entryFile.startsWith(prefix)) {
      _package = _package.copyWith(
        entryFile: '$newPath/${_package.entryFile.substring(prefix.length)}',
      );
    }
    if (_package.widgetFile != null && _package.widgetFile!.startsWith(prefix)) {
      _package = _package.copyWith(
        widgetFile: '$newPath/${_package.widgetFile!.substring(prefix.length)}',
      );
    }
    revalidate();
    return null;
  }

  String? duplicateFile(String rawPath) {
    if (!isScripting) return '声明式 JSON 模式不支持复制文件';
    final path = normalizePath(rawPath);
    final src = _files[path];
    if (src == null) return '文件不存在';
    final dot = path.lastIndexOf('.');
    final stem = dot > path.lastIndexOf('/') ? path.substring(0, dot) : path;
    final ext = dot > path.lastIndexOf('/') ? path.substring(dot) : '';
    var idx = 2;
    var candidate = '${stem}_copy$ext';
    while (_files.containsKey(candidate)) {
      candidate = '${stem}_copy$idx$ext';
      idx++;
    }
    return createFile(candidate, content: src);
  }

  String? deletePath(String rawPath) {
    if (!isScripting) return '声明式 JSON 模式不能删除主配置';
    final path = normalizePath(rawPath);
    if (path.isEmpty) return '路径无效';
    if (path == _package.entryFile) return '不能删除当前入口文件，请先切换其他文件为入口';

    final isFile = _files.containsKey(path);
    final prefix = '$path/';
    final nestedFiles = _files.keys.where((k) => k.startsWith(prefix)).toList();
    if (!isFile && nestedFiles.isEmpty && !_explicitFolders.contains(path)) {
      return '找不到目标路径';
    }
    if (nestedFiles.contains(_package.entryFile)) {
      return '该目录包含主入口文件 ${_package.entryFile}，无法删除';
    }

    _pushUndo('delete:$path');
    if (isFile) {
      _files.remove(path);
      _openTabs.remove(path);
    } else {
      for (final f in nestedFiles) {
        _files.remove(f);
        _openTabs.remove(f);
      }
      _explicitFolders.removeWhere((d) => d == path || d.startsWith(prefix));
      _expandedFolders.removeWhere((d) => d == path || d.startsWith(prefix));
    }

    if (!_files.containsKey(_activeFile)) {
      _activeFile = _openTabs.isNotEmpty
          ? _openTabs.first
          : (_files.containsKey(_package.entryFile) ? _package.entryFile : _files.keys.first);
      if (!_openTabs.contains(_activeFile)) _openTabs.add(_activeFile);
    }
    if (_package.widgetFile != null && !_files.containsKey(_package.widgetFile)) {
      _package = _package.copyWith(widgetFile: null);
    }
    revalidate();
    return null;
  }

  String? importAssetBytes({
    required String rawPath,
    required Uint8List bytes,
    String mimeType = 'application/octet-stream',
  }) {
    if (!isScripting) return '声明式 JSON 模式不支持导入二进制资源';
    final path = normalizePath(rawPath);
    if (path.isEmpty) return '文件名无效';
    final lower = path.toLowerCase();
    final isText = mimeType.startsWith('text/') ||
        lower.endsWith('.tsx') ||
        lower.endsWith('.ts') ||
        lower.endsWith('.jsx') ||
        lower.endsWith('.js') ||
        lower.endsWith('.json') ||
        lower.endsWith('.md') ||
        lower.endsWith('.svg') ||
        lower.endsWith('.css');
    final content = isText
        ? utf8.decode(bytes, allowMalformed: true)
        : 'data:$mimeType;base64,${base64Encode(bytes)}';
    return createFile(path, content: content);
  }

  void setEntryFile(String path) {
    if (!isScripting || !_files.containsKey(path)) return;
    _pushUndo('entry:$path');
    _package = _package.copyWith(entryFile: path);
    revalidate();
  }

  void setWidgetFile(String? path) {
    if (!isScripting) return;
    if (path != null && !_files.containsKey(path)) return;
    _pushUndo('widget:${path ?? "none"}');
    _package = _package.copyWith(widgetFile: path);
    revalidate();
  }

  // -------------------------------------------------------------------------
  // Atomic AI Patch Application & Instant Rollback
  // -------------------------------------------------------------------------

  void applyAiPatch(GbMiniAppAiPatch patch) {
    if (patch.isEmpty) return;
    final backup = _captureSnapshot('ai:${patch.summary}');
    _lastAiBackup = backup;
    _pushUndo('ai:${patch.summary}');

    if (!isScripting) {
      final first = patch.changes.firstWhere(
        (c) => c.newContent != null,
        orElse: () => patch.changes.first,
      );
      if (first.newContent != null) {
        _files['schema.json'] = first.newContent!;
        _activeFile = 'schema.json';
      }
      revalidate();
      return;
    }

    _files = patch.applyToFiles(_files);
    _rebuildInferredFolders();
    _expandAllCurrentFolders();

    // Update entry/widget/metadata if specified by AI
    var nextEntry = _package.entryFile;
    if (patch.entryFile != null &&
        patch.entryFile!.isNotEmpty &&
        _files.containsKey(patch.entryFile)) {
      nextEntry = patch.entryFile!;
    }
    var nextWidget = _package.widgetFile;
    if (patch.widgetFile != null &&
        patch.widgetFile!.isNotEmpty &&
        _files.containsKey(patch.widgetFile)) {
      nextWidget = patch.widgetFile!;
    } else if (nextWidget == null && _files.containsKey('widget.tsx')) {
      nextWidget = 'widget.tsx';
    }

    _package = _package.copyWith(
      name: (patch.name != null && patch.name!.isNotEmpty) ? patch.name : _package.name,
      subtitle: (patch.description != null && patch.description!.isNotEmpty)
          ? patch.description
          : _package.subtitle,
      icon: (patch.icon != null && patch.icon!.isNotEmpty) ? patch.icon : _package.icon,
      accent: (patch.accent != null && patch.accent!.isNotEmpty) ? patch.accent : _package.accent,
      entryFile: nextEntry,
      widgetFile: nextWidget,
    );

    // Sync open tabs & jump to first modified/added code file
    _openTabs.removeWhere((t) => !_files.containsKey(t));
    final firstTouched = patch.changes
        .where((c) => c.kind != 'delete' && _files.containsKey(c.path))
        .map((c) => c.path)
        .firstWhere(
          (p) => p.toLowerCase() != 'script.json',
          orElse: () => _files.containsKey(nextEntry) ? nextEntry : _files.keys.first,
        );
    for (final c in patch.changes) {
      if (c.kind != 'delete' && _files.containsKey(c.path) && !_openTabs.contains(c.path)) {
        if (_openTabs.length < 10) _openTabs.add(c.path);
      }
    }
    _activeFile = firstTouched;
    if (!_openTabs.contains(_activeFile)) _openTabs.add(_activeFile);

    revalidate();
  }

  bool revertLastAiPatch() {
    final backup = _lastAiBackup;
    if (backup == null) return false;
    _pushUndo('revert-ai');
    _lastAiBackup = null;
    _restoreSnapshot(backup);
    return true;
  }

  /// Syncs an external update (e.g. saved by Main AI Chat via `miniapp_build`) into the live IDE.
  bool syncExternalPackageUpdate(GbMiniAppPackage updated) {
    if (updated.id != _package.id) return false;
    final nextFiles = <String, String>{};
    if (updated.isScripting) {
      if (updated.files.isNotEmpty) {
        for (final e in updated.files.entries) {
          final norm = normalizePath(e.key);
          if (norm.isNotEmpty) nextFiles[norm] = e.value;
        }
      } else {
        nextFiles[updated.entryFile] = updated.entrySource;
      }
      if (!nextFiles.containsKey('script.json')) {
        nextFiles['script.json'] = GbMiniAppAiSkill.buildDefaultScriptJson(updated);
      }
    } else {
      nextFiles['schema.json'] = const JsonEncoder.withIndent('  ').convert(updated.toJson());
    }

    var changed = nextFiles.length != _files.length ||
        updated.name != _package.name ||
        updated.entryFile != _package.entryFile ||
        updated.widgetFile != _package.widgetFile;
    if (!changed) {
      for (final e in nextFiles.entries) {
        if (_files[e.key] != e.value) {
          changed = true;
          break;
        }
      }
    }
    if (!changed) return false;

    _pushUndo('external-sync');
    _package = updated;
    _files = nextFiles;
    _rememberSavedFiles();
    _rebuildInferredFolders();
    _expandAllCurrentFolders();
    _openTabs.removeWhere((t) => !_files.containsKey(t));
    if (!_files.containsKey(_activeFile)) {
      _activeFile = _files.containsKey(updated.entryFile)
          ? updated.entryFile
          : _files.keys.first;
    }
    if (!_openTabs.contains(_activeFile)) {
      _openTabs.insert(0, _activeFile);
    }
    revalidate();
    return true;
  }

  // -------------------------------------------------------------------------
  // Validation & Hot-Reload Snapshot
  // -------------------------------------------------------------------------

  void revalidate() {
    if (!isScripting) {
      final res = GbMiniAppValidationResult.parseAndValidateJson(_files['schema.json'] ?? '');
      if (res.ok && res.package != null) {
        final parsed = res.package!;
        _package =
            parsed.copyWith(id: _package.id, builtIn: false, updatedAtMs: _package.updatedAtMs);
        _diagnostics = const [];
      } else {
        _diagnostics = [
          for (final err in res.errors)
            IdeDiagnostic(file: 'schema.json', line: 1, column: 1, message: err),
        ];
      }
      notifyListeners();
      return;
    }

    final diags = <IdeDiagnostic>[];
    var nextName = _package.name;
    var nextSub = _package.subtitle;
    var nextIcon = _package.icon;
    var nextAccent = _package.accent;
    var nextMeta = _package.scriptingMeta;

    for (final entry in _files.entries) {
      final path = entry.key;
      final lower = path.toLowerCase();
      final content = entry.value;
      if (content.startsWith('data:')) continue;

      if (lower == 'script.json') {
        try {
          final decoded = jsonDecode(content);
          if (decoded is Map) {
            nextMeta = Map<String, dynamic>.from(decoded);
            // This is local provenance, not a permission the manifest can erase.
            if (_package.scriptingMeta['_gbAiReview'] == true) {
              nextMeta['_gbAiReview'] = true;
            }

            final declared = decoded['name']?.toString().trim();
            final original = _savedImportName;
            if (original != null && declared == original.declared) {
              nextName = original.local;
            } else if (declared != null && declared.isNotEmpty) {
              nextName = declared;
            }
            if (decoded['description']?.toString().trim().isNotEmpty == true) {
              nextSub = decoded['description'].toString().trim();
            }
            if (decoded['icon']?.toString().trim().isNotEmpty == true) {
              nextIcon = decoded['icon'].toString().trim();
            }
            if (decoded['color']?.toString().trim().isNotEmpty == true) {
              nextAccent = decoded['color'].toString().trim();
            }
          }
        } catch (e) {
          diags.add(IdeDiagnostic(file: path, line: 1, column: 1, message: 'JSON 格式错误: $e'));
        }
      } else if (lower.endsWith('.json')) {
        try {
          jsonDecode(content);
        } catch (e) {
          diags.add(IdeDiagnostic(file: path, line: 1, column: 1, message: 'JSON 格式错误: $e'));
        }
      } else if (isScriptModule(lower)) {
        try {
          final ast = ScriptingParser.parse(content);
          for (final issue in scriptingDependencyIssues(ast, path, _files)) {
            if (issue.missing) {
              diags.add(IdeDiagnostic(
                  file: path, line: issue.line, column: issue.column, message: issue.message));
            }
          }
        } on ScriptingSyntaxError catch (e) {
          diags.add(IdeDiagnostic(
            file: path,
            line: e.line,
            column: e.column,
            message: e.message,
          ));
        } catch (e) {
          diags.add(IdeDiagnostic(file: path, line: 1, column: 1, message: e.toString()));
        }
      }
    }

    _diagnostics = diags;
    if (diags.isEmpty) {
      final draft = _package.copyWith(
        name: nextName,
        subtitle: nextSub,
        icon: nextIcon,
        accent: nextAccent,
        files: Map<String, String>.from(_files),
        scriptingMeta: nextMeta,
      );
      final perms = GbMiniAppPermissionManager.detectPermissions(draft)
          .map((p) => p.id)
          .toList(growable: false);
      _package = draft.copyWith(permissions: perms);
    }
    notifyListeners();
  }

  // An imported project can have a local name different from script.json
  // (a collision alias or a localized title). Opening the IDE and saving
  // unrelated edits must not silently undo that name and break run links.
  ({String local, String? declared})? _savedImportName;

  void _rememberSavedFiles() {
    _savedFilesSnapshot = Map<String, String>.from(_files);
    _savedImportName = null;
    if (!_package.importedCopy || !_package.isScripting) return;
    final path = _files.keys.where((p) => p.toLowerCase() == 'script.json').firstOrNull;
    if (path == null) return;
    try {
      final metadata = jsonDecode(_files[path]!);
      if (metadata is Map) {
        _savedImportName = (local: _package.name, declared: metadata['name']?.toString().trim());
      }
    } on FormatException {
      // revalidate() reports malformed manifests at the original file.
    }
  }

  void markSaved() {
    _rememberSavedFiles();
    notifyListeners();
  }

  // -------------------------------------------------------------------------
  // Global Search, In-File Replace & Code Formatting
  // -------------------------------------------------------------------------

  List<IdeSearchHit> searchAcrossProject(
    String query, {
    bool caseSensitive = false,
    bool useRegex = false,
  }) {
    if (query.trim().isEmpty) return const [];
    RegExp re;
    try {
      re = RegExp(
        useRegex ? query : RegExp.escape(query),
        caseSensitive: caseSensitive,
        multiLine: true,
      );
    } catch (_) {
      return const [];
    }

    final hits = <IdeSearchHit>[];
    final sorted = _files.keys.toList()..sort();
    for (final path in sorted) {
      final text = _files[path] ?? '';
      if (text.startsWith('data:')) continue;
      for (final m in re.allMatches(text)) {
        if (m.end <= m.start) continue;
        final lc = lineColForOffset(text, m.start);
        final lineStart = text.lastIndexOf('\n', m.start > 0 ? m.start - 1 : 0);
        final lineEnd = text.indexOf('\n', m.start);
        final lineStr = text
            .substring(lineStart < 0 ? 0 : lineStart + 1, lineEnd < 0 ? text.length : lineEnd)
            .trim();
        hits.add(IdeSearchHit(
          file: path,
          line: lc.line,
          column: lc.column,
          lineText: lineStr,
          offsetStart: m.start,
          offsetEnd: m.end,
        ));
        if (hits.length >= 200) return hits;
      }
    }
    return hits;
  }

  int replaceAllInActive({
    required String query,
    required String replacement,
    bool caseSensitive = false,
    bool useRegex = false,
  }) {
    if (query.isEmpty) return 0;
    final src = activeContent;
    final matches = MiniAppCodeHighlightController.computeSearchMatches(
      src,
      query,
      caseSensitive: caseSensitive,
      useRegex: useRegex,
    );
    if (matches.isEmpty) return 0;
    final sb = StringBuffer();
    var cursor = 0;
    for (final m in matches) {
      sb.write(src.substring(cursor, m.start));
      sb.write(replacement);
      cursor = m.end;
    }
    sb.write(src.substring(cursor));
    updateActiveFileContent(sb.toString(), forceHistoryCheckpoint: true);
    return matches.length;
  }

  /// Formats the active file (pretty-prints JSON; smartly normalizes TS/TSX/JS indentation).
  bool formatActiveFile() {
    final path = _activeFile;
    final src = activeContent;
    if (src.trim().isEmpty || src.startsWith('data:')) return false;

    if (path.toLowerCase().endsWith('.json')) {
      try {
        final decoded = jsonDecode(src);
        final formatted = '${const JsonEncoder.withIndent('  ').convert(decoded)}\n';
        if (formatted == src) return false;
        updateActiveFileContent(formatted, forceHistoryCheckpoint: true);
        return true;
      } catch (_) {
        return false;
      }
    }

    final formatted = formatTsxSource(src);
    if (formatted == src) return false;
    updateActiveFileContent(formatted, forceHistoryCheckpoint: true);
    return true;
  }

  static String formatTsxSource(String src) {
    final lines = src.replaceAll('\r\n', '\n').split('\n');
    final out = <String>[];
    var indent = 0;
    var inTemplateOrComment = false;

    for (final rawLine in lines) {
      final trimmed = rawLine.trim();
      if (trimmed.isEmpty) {
        if (out.isEmpty || out.last.isNotEmpty) out.add('');
        continue;
      }
      if (inTemplateOrComment) {
        out.add(rawLine.trimRight());
        if (trimmed.contains('*/')) inTemplateOrComment = false;
        continue;
      }
      if (trimmed.startsWith('/*') && !trimmed.contains('*/')) {
        inTemplateOrComment = true;
        out.add('${'  ' * indent}$trimmed');
        continue;
      }

      // Dedent lines starting with closing brackets/tags
      var leadingClose = 0;
      if (trimmed.startsWith('}') ||
          trimmed.startsWith(')') ||
          trimmed.startsWith(']') ||
          trimmed.startsWith('</')) {
        leadingClose = 1;
      }
      final lineIndent = math.max(0, indent - leadingClose);
      out.add('${'  ' * lineIndent}$trimmed');

      // Update indent delta based on net structural openers outside strings/comments
      var delta = 0;
      var quote = 0;
      for (var i = 0; i < trimmed.length; i++) {
        final c = trimmed.codeUnitAt(i);
        if (quote != 0) {
          if (c == 0x5C /* \ */) {
            i++;
          } else if (c == quote) {
            quote = 0;
          }
          continue;
        }
        if (c == 0x2F && i + 1 < trimmed.length && trimmed.codeUnitAt(i + 1) == 0x2F) break;
        if (c == 0x27 || c == 0x22 || c == 0x60) {
          quote = c;
          continue;
        }
        if (c == 0x7B || c == 0x28 || c == 0x5B) {
          delta++;
        } else if (c == 0x7D || c == 0x29 || c == 0x5D) {
          delta--;
        }
      }
      // Basic JSX tag indentation balance when line is pure opening or closing tag
      if (delta == 0) {
        if (RegExp(r'^<[A-Za-z][A-Za-z0-9_.]*(?:\s[^>]*)?>$').hasMatch(trimmed) &&
            !trimmed.endsWith('/>')) {
          delta = 1;
        } else if (trimmed.startsWith('</') && trimmed.endsWith('>')) {
          delta = -1;
        }
      }
      indent = math.max(0, indent + delta);
    }

    while (out.isNotEmpty && out.last.isEmpty) {
      out.removeLast();
    }
    return '${out.join('\n')}\n';
  }

  // -------------------------------------------------------------------------
  // Pure Text Editing Utilities (Indent / Outdent / Comment / Auto-Indent / Line Jump)
  // -------------------------------------------------------------------------

  static ({int line, int column}) lineColForOffset(String text, int offset) {
    final clamped = offset.clamp(0, text.length);
    var line = 1;
    var col = 1;
    for (var i = 0; i < clamped; i++) {
      if (text.codeUnitAt(i) == 0x0A) {
        line++;
        col = 1;
      } else {
        col++;
      }
    }
    return (line: line, column: col);
  }

  static int offsetForLine(String text, int targetLine, {int targetColumn = 1}) {
    if (targetLine <= 1) {
      return (targetColumn - 1).clamp(0, text.length);
    }
    var line = 1;
    var i = 0;
    while (i < text.length && line < targetLine) {
      if (text.codeUnitAt(i) == 0x0A) line++;
      i++;
    }
    final lineEnd = text.indexOf('\n', i);
    final maxCol = (lineEnd < 0 ? text.length : lineEnd) - i;
    return (i + (targetColumn - 1).clamp(0, math.max(0, maxCol)).toInt()).clamp(0, text.length).toInt();
  }

  static TextEditingValue indentSelection(
    TextEditingValue value, {
    bool outdent = false,
    String indentStr = '  ',
  }) {
    final text = value.text;
    final sel = value.selection;
    final start = sel.isValid ? sel.start : text.length;
    final end = sel.isValid ? sel.end : text.length;

    if (!outdent && start == end) {
      final next = text.replaceRange(start, end, indentStr);
      return TextEditingValue(
        text: next,
        selection: TextSelection.collapsed(offset: start + indentStr.length),
      );
    }

    final lineStart = text.lastIndexOf('\n', start > 0 ? start - 1 : 0);
    final blockStart = lineStart < 0 ? 0 : lineStart + 1;
    final lineEndIdx = text.indexOf('\n', end);
    final blockEnd = lineEndIdx < 0 ? text.length : lineEndIdx;
    final block = text.substring(blockStart, blockEnd);
    final lines = block.split('\n');
    final transformed = <String>[];
    for (final line in lines) {
      if (outdent) {
        if (line.startsWith(indentStr)) {
          transformed.add(line.substring(indentStr.length));
        } else if (line.startsWith('\t') || line.startsWith(' ')) {
          transformed.add(line.substring(1));
        } else {
          transformed.add(line);
        }
      } else {
        transformed.add('$indentStr$line');
      }
    }
    final nextBlock = transformed.join('\n');
    final nextText = text.replaceRange(blockStart, blockEnd, nextBlock);
    return TextEditingValue(
      text: nextText,
      selection: TextSelection(
        baseOffset: blockStart,
        extentOffset: blockStart + nextBlock.length,
      ),
    );
  }

  static TextEditingValue toggleLineComment(TextEditingValue value) {
    final text = value.text;
    final sel = value.selection;
    final start = sel.isValid ? sel.start : text.length;
    final end = sel.isValid ? sel.end : text.length;
    final lineStart = text.lastIndexOf('\n', start > 0 ? start - 1 : 0);
    final blockStart = lineStart < 0 ? 0 : lineStart + 1;
    final lineEndIdx = text.indexOf('\n', end);
    final blockEnd = lineEndIdx < 0 ? text.length : lineEndIdx;
    final lines = text.substring(blockStart, blockEnd).split('\n');

    final allCommented = lines.every((l) => l.trim().isEmpty || l.trimLeft().startsWith('//'));
    final nextLines = lines.map((line) {
      if (line.trim().isEmpty) return line;
      if (allCommented) {
        return line.replaceFirst(RegExp(r'^(\s*)//\s?'), r'$1');
      }
      final leadMatch = RegExp(r'^\s*').firstMatch(line);
      final lead = leadMatch?.group(0) ?? '';
      return '$lead// ${line.substring(lead.length)}';
    }).toList();

    final nextBlock = nextLines.join('\n');
    final nextText = text.replaceRange(blockStart, blockEnd, nextBlock);
    return TextEditingValue(
      text: nextText,
      selection: TextSelection.collapsed(offset: blockStart + nextBlock.length),
    );
  }

  static TextEditingValue insertSymbolPair(
    TextEditingValue value,
    String open, [
    String close = '',
  ]) {
    final text = value.text;
    final sel = value.selection;
    final start = sel.isValid ? sel.start : text.length;
    final end = sel.isValid ? sel.end : text.length;
    final selected = text.substring(start, end);
    final inserted = '$open$selected$close';
    final nextText = text.replaceRange(start, end, inserted);
    final cursorOffset = selected.isEmpty ? start + open.length : start + inserted.length;
    return TextEditingValue(
      text: nextText,
      selection: TextSelection.collapsed(offset: cursorOffset),
    );
  }
}
