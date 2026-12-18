import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../theme/grassbag_glass.dart';
import '../../theme/grassbag_ios27_primitives.dart';
import '../../theme/grassbag_theme.dart';
import '../../ui_adapter/ui_adapter.dart';

/// Active inspector tab inside [MiniAppInspectorPane].
enum MiniAppInspectorSection {
  vnode,
  storage,
}

/// Immutable virtual UI node model displayed in the Studio IDE VNode inspector.
///
/// Built from either a live [ScriptingVNode] tree, a parsed `uiOutline` string
/// produced by transient hot-preview pushes, or a declarative [GbMiniAppPageSpec].
@immutable
class MiniAppInspectorNode {
  const MiniAppInspectorNode({
    required this.id,
    required this.tag,
    this.summary,
    this.props = const <String, Object?>{},
    this.children = const <MiniAppInspectorNode>[],
    this.isInteractive = false,
    this.previewSafe = true,
    this.depth = 0,
  });

  final String id;
  final String tag;
  final String? summary;
  final Map<String, Object?> props;
  final List<MiniAppInspectorNode> children;
  final bool isInteractive;
  final bool previewSafe;
  final int depth;

  bool get hasChildren => children.isNotEmpty;

  int get totalNodeCount {
    var count = 1;
    for (final child in children) {
      count += child.totalNodeCount;
    }
    return count;
  }

  static const Set<String> _interactiveTags = <String>{
    'Button',
    'Toggle',
    'TextField',
    'SecureField',
    'TextEditor',
    'Slider',
    'Picker',
    'Stepper',
    'SearchBar',
    'DatePicker',
    'ColorPicker',
    'ActionButton',
    'Input',
    'Switch',
  };

  static const Set<String> _layoutTags = <String>{
    'NavigationStack',
    'NavigationView',
    'Navigation',
    'VStack',
    'HStack',
    'ZStack',
    'LazyVStack',
    'LazyHStack',
    'ScrollView',
    'List',
    'Form',
    'Section',
    'Group',
    'GroupBox',
    'TabView',
    'Tab',
    'MetricGrid',
    'Grid',
    'Column',
    'Row',
    'Card',
  };

  static const Set<String> _richTags = <String>{
    'HeroCard',
    'MetricCard',
    'Chart',
    'BarMark',
    'LineMark',
    'QRImage',
    'TimerIntervalLabel',
    'WebView',
    'Markdown',
    'CodeBlock',
  };

  /// Categorizes tags for understated semantic color coding in the VNode tree.
  static bool isLayoutTag(String tag) => _layoutTags.contains(tag);

  static bool isRichTag(String tag) => _richTags.contains(tag);

  /// Converts a resolved [ScriptingVNode] into inspectable [MiniAppInspectorNode] roots.
  static List<MiniAppInspectorNode> fromScriptingVNode(
    ScriptingVNode? root, {
    int maxNodes = 256,
    int maxDepth = 16,
  }) {
    if (root == null) return const <MiniAppInspectorNode>[];
    final visited = <int>[0];
    return _convertScriptingNode(
      root,
      pathPrefix: '0',
      depth: 0,
      maxNodes: maxNodes,
      maxDepth: maxDepth,
      visited: visited,
    );
  }

  static List<MiniAppInspectorNode> _convertScriptingNode(
    ScriptingVNode node, {
    required String pathPrefix,
    required int depth,
    required int maxNodes,
    required int maxDepth,
    required List<int> visited,
  }) {
    if (visited[0] >= maxNodes || depth > maxDepth) {
      return const <MiniAppInspectorNode>[];
    }

    if (node.isFragment || node.tag.trim().isEmpty) {
      final lifted = <MiniAppInspectorNode>[];
      var idx = 0;
      for (final child in node.children) {
        if (visited[0] >= maxNodes) break;
        if (child is ScriptingVNode) {
          lifted.addAll(
            _convertScriptingNode(
              child,
              pathPrefix: '$pathPrefix/$idx',
              depth: depth,
              maxNodes: maxNodes,
              maxDepth: maxDepth,
              visited: visited,
            ),
          );
          idx++;
        }
      }
      return lifted;
    }

    visited[0]++;

    final cleanedProps = <String, Object?>{};
    for (final entry in node.props.entries) {
      if (entry.key == 'children') continue;
      cleanedProps[entry.key] = _sanitizePropValue(entry.value);
    }
    if (node.key != null && !cleanedProps.containsKey('key')) {
      cleanedProps['key'] = _sanitizePropValue(node.key);
    }

    final textParts = <String>[];
    final childNodes = <MiniAppInspectorNode>[];
    var childIdx = 0;
    for (final child in node.children) {
      if (visited[0] >= maxNodes) break;
      if (child is ScriptingVNode) {
        childNodes.addAll(
          _convertScriptingNode(
            child,
            pathPrefix: '$pathPrefix/$childIdx',
            depth: depth + 1,
            maxNodes: maxNodes,
            maxDepth: maxDepth,
            visited: visited,
          ),
        );
        childIdx++;
      } else if (child is String || child is num || child is bool) {
        final str = child.toString().trim();
        if (str.isNotEmpty) textParts.add(str);
      }
    }

    final textContent = textParts.join(' ');
    if (textContent.isNotEmpty && !cleanedProps.containsKey('text')) {
      cleanedProps['text'] = textContent;
    }

    final rawSummary = node.props['title'] ??
        node.props['navigationTitle'] ??
        node.props['label'] ??
        node.props['header'] ??
        node.props['placeholder'] ??
        (textContent.isNotEmpty ? textContent : node.props['value']);
    final summary = _trimSummary(rawSummary?.toString());

    final interactive = _interactiveTags.contains(node.tag) ||
        node.props['action'] != null ||
        node.props['onTapGesture'] != null ||
        node.props['onChanged'] != null ||
        node.props['onSubmitted'] != null;

    return <MiniAppInspectorNode>[
      MiniAppInspectorNode(
        id: pathPrefix,
        tag: node.tag,
        summary: summary,
        props: Map<String, Object?>.unmodifiable(cleanedProps),
        children: List<MiniAppInspectorNode>.unmodifiable(childNodes),
        isInteractive: interactive,
        previewSafe: node.previewSafe,
        depth: depth,
      ),
    ];
  }

  /// Parses an indented `<Tag "summary">` `uiOutline` string (e.g. from transient
  /// hot-preview RPCs or headless test reports) into a hierarchical tree.
  static List<MiniAppInspectorNode> parseUiOutline(String uiOutline) {
    final trimmed = uiOutline.trimRight();
    if (trimmed.isEmpty) return const <MiniAppInspectorNode>[];

    final lineRe = RegExp(r'^(\s*)<([A-Za-z0-9_.:-]+)(?:\s+"(.*)")?\s*>\s*$');
    final roots = <_MutableOutlineNode>[];
    final stack = <({int depth, _MutableOutlineNode node})>[];
    var seq = 0;

    for (final rawLine in trimmed.split('\n')) {
      if (rawLine.trim().isEmpty) continue;
      final match = lineRe.firstMatch(rawLine);
      if (match == null) continue;
      final indentSpaces = match.group(1)?.length ?? 0;
      final depth = indentSpaces ~/ 2;
      final tag = match.group(2) ?? 'Node';
      final label = match.group(3);
      final props = <String, Object?>{
        if (label != null && label.isNotEmpty) 'label': label,
      };
      final node = _MutableOutlineNode(
        id: 'outline-$seq',
        tag: tag,
        summary: _trimSummary(label),
        props: props,
        isInteractive: _interactiveTags.contains(tag),
        depth: depth,
      );
      seq++;

      while (stack.isNotEmpty && stack.last.depth >= depth) {
        stack.removeLast();
      }
      if (stack.isEmpty) {
        roots.add(node);
      } else {
        stack.last.node.children.add(node);
      }
      stack.add((depth: depth, node: node));
    }

    return List<MiniAppInspectorNode>.unmodifiable(
      roots.map((n) => n.freeze(0)),
    );
  }

  /// Converts a declarative [GbMiniAppPageSpec] into inspectable nodes.
  static List<MiniAppInspectorNode> fromDeclarativePage(GbMiniAppPageSpec? page) {
    if (page == null) return const <MiniAppInspectorNode>[];
    final visited = <int>[0];
    final bodyNode = _convertDeclarativeMap(
      page.body,
      pathPrefix: '0/0',
      depth: 1,
      visited: visited,
    );
    return <MiniAppInspectorNode>[
      MiniAppInspectorNode(
        id: '0',
        tag: 'Page',
        summary: _trimSummary(page.title.isNotEmpty ? page.title : page.id),
        props: Map<String, Object?>.unmodifiable(<String, Object?>{
          'id': page.id,
          if (page.title.isNotEmpty) 'title': page.title,
          if (page.subtitle != null && page.subtitle!.isNotEmpty) 'subtitle': page.subtitle,
        }),
        children: List<MiniAppInspectorNode>.unmodifiable(
          bodyNode != null ? <MiniAppInspectorNode>[bodyNode] : const <MiniAppInspectorNode>[],
        ),
        depth: 0,
      ),
    ];
  }

  static MiniAppInspectorNode? _convertDeclarativeMap(
    Map<String, dynamic> node, {
    required String pathPrefix,
    required int depth,
    required List<int> visited,
  }) {
    if (visited[0] >= 256 || depth > 14) return null;
    visited[0]++;
    final rawType = node['type']?.toString() ?? 'node';
    final tag = _capitalizeDeclarativeType(rawType);
    final props = <String, Object?>{
      for (final e in node.entries)
        if (e.key != 'children' && e.key != 'type' && e.key != 'body')
          e.key: _sanitizePropValue(e.value),
    };
    final summary = _trimSummary(
      (node['title'] ??
              node['label'] ??
              node['text'] ??
              node['value'] ??
              node['placeholder'])
          ?.toString(),
    );
    final kids = <MiniAppInspectorNode>[];
    final rawChildren = node['children'];
    if (rawChildren is List) {
      for (var i = 0; i < rawChildren.length; i++) {
        final item = rawChildren[i];
        if (item is Map) {
          final child = _convertDeclarativeMap(
            Map<String, dynamic>.from(item),
            pathPrefix: '$pathPrefix/$i',
            depth: depth + 1,
            visited: visited,
          );
          if (child != null) kids.add(child);
        }
      }
    }
    final rawBody = node['body'];
    if (rawBody is Map) {
      final bodyChild = _convertDeclarativeMap(
        Map<String, dynamic>.from(rawBody),
        pathPrefix: '$pathPrefix/body',
        depth: depth + 1,
        visited: visited,
      );
      if (bodyChild != null) kids.add(bodyChild);
    }
    return MiniAppInspectorNode(
      id: pathPrefix,
      tag: tag,
      summary: summary,
      props: Map<String, Object?>.unmodifiable(props),
      children: List<MiniAppInspectorNode>.unmodifiable(kids),
      isInteractive: _interactiveTags.contains(tag) || node['action'] != null,
      depth: depth,
    );
  }

  static String _capitalizeDeclarativeType(String raw) {
    if (raw.isEmpty) return 'Node';
    return raw
        .split(RegExp(r'[_-]+'))
        .where((s) => s.isNotEmpty)
        .map((s) => '${s[0].toUpperCase()}${s.substring(1)}')
        .join();
  }

  static String? _trimSummary(String? raw) {
    if (raw == null) return null;
    final clean = raw.replaceAll('\n', ' ').trim();
    if (clean.isEmpty) return null;
    return clean.length > 36 ? '${clean.substring(0, 36)}…' : clean;
  }

  static Object? _sanitizePropValue(Object? value, {int depth = 0}) {
    if (value == null || value is bool || value is num || value is String) {
      return value;
    }
    if (value is ScriptingCallable) {
      return '<Function>';
    }
    if (depth >= 4) {
      return value is List ? '[…${value.length}]' : '{…}';
    }
    if (value is List) {
      return <Object?>[
        for (final item in value.take(24)) _sanitizePropValue(item, depth: depth + 1),
      ];
    }
    if (value is Map) {
      final out = <String, Object?>{};
      var count = 0;
      for (final e in value.entries) {
        if (++count > 24) break;
        out[e.key.toString()] = _sanitizePropValue(e.value, depth: depth + 1);
      }
      return out;
    }
    return value.toString();
  }

  /// Collects layout / sandbox safety warnings from a live [ScriptingVNode] tree,
  /// aligned with transient hot-preview diagnostics.
  static List<String> collectLayoutWarnings(ScriptingVNode? root) {
    if (root == null) return const <String>[];
    final warnings = <String>[];
    _walkWarnings(root, warnings, ancestorCardTag: null, visited: <int>[0]);
    return List<String>.unmodifiable(warnings);
  }

  static void _walkWarnings(
    ScriptingVNode node,
    List<String> warnings, {
    required String? ancestorCardTag,
    required List<int> visited,
  }) {
    if (warnings.length >= 16 || visited[0] >= 512) return;
    visited[0]++;
    const cardTags = <String>{'Card', 'Section', 'GroupBox'};
    var nextCard = ancestorCardTag;
    if (!node.isFragment && node.tag.isNotEmpty) {
      if (!node.previewSafe) {
        final msg = '组件 <${node.tag}> 在瞬态安全预览中被限制渲染';
        if (!warnings.contains(msg)) warnings.add(msg);
      }
      if (cardTags.contains(node.tag)) {
        if (ancestorCardTag != null) {
          final msg = '检测到嵌套容器：<${node.tag}> 嵌套在 <$ancestorCardTag> 内';
          if (!warnings.contains(msg)) warnings.add(msg);
        }
        nextCard = node.tag;
      }
    }
    for (final child in node.children) {
      if (warnings.length >= 16 || visited[0] >= 512) break;
      if (child is ScriptingVNode) {
        _walkWarnings(
          child,
          warnings,
          ancestorCardTag: nextCard,
          visited: visited,
        );
      }
    }
  }
}

class _MutableOutlineNode {
  _MutableOutlineNode({
    required this.id,
    required this.tag,
    this.summary,
    required this.props,
    required this.isInteractive,
    required this.depth,
  });

  final String id;
  final String tag;
  final String? summary;
  final Map<String, Object?> props;
  final bool isInteractive;
  final int depth;
  final List<_MutableOutlineNode> children = <_MutableOutlineNode>[];

  MiniAppInspectorNode freeze(int resolvedDepth) => MiniAppInspectorNode(
        id: id,
        tag: tag,
        summary: summary,
        props: Map<String, Object?>.unmodifiable(props),
        children: List<MiniAppInspectorNode>.unmodifiable(
          children.map((c) => c.freeze(resolvedDepth + 1)),
        ),
        isInteractive: isInteractive,
        depth: resolvedDepth,
      );
}

/// Telemetry & runtime health snapshot shown in [MiniAppInspectorPane] HUD.
@immutable
class MiniAppInspectorTelemetry {
  const MiniAppInspectorTelemetry({
    this.hotPreviewActive = false,
    this.hotPreviewSupported = false,
    this.hotPreviewSourceLabel,
    this.previewSessionId,
    this.renderMs,
    this.consoleWarnCount = 0,
    this.consoleErrorCount = 0,
    this.layoutWarnings = const <String>[],
    this.nodeCount = 0,
    this.interactiveCount = 0,
    this.transientStorageIsolated = true,
  });

  final bool hotPreviewActive;
  final bool hotPreviewSupported;
  final String? hotPreviewSourceLabel;
  final String? previewSessionId;
  final int? renderMs;
  final int consoleWarnCount;
  final int consoleErrorCount;
  final List<String> layoutWarnings;
  final int nodeCount;
  final int interactiveCount;
  final bool transientStorageIsolated;

  int get consoleIssueCount => consoleWarnCount + consoleErrorCount;

  bool get isLiveHotPreview => hotPreviewSupported && hotPreviewActive;
}

/// Snapshot received from a transient `preview_push` execution or Studio hot reload.
@immutable
class MiniAppHotPreviewSnapshot {
  const MiniAppHotPreviewSnapshot({
    required this.previewSessionId,
    this.previewActive = true,
    this.transient = true,
    this.renderMs = 0,
    this.uiOutline = '',
    this.layoutWarnings = const <String>[],
    this.errors = const <String>[],
    this.consoleLogs = const <ScriptingConsoleEntry>[],
    this.renderedNodeCount = 0,
    this.interactiveCount = 0,
    this.files,
    this.storage,
    this.receivedAtMs = 0,
  });

  final String previewSessionId;
  final bool previewActive;
  final bool transient;
  final int renderMs;
  final String uiOutline;
  final List<String> layoutWarnings;
  final List<String> errors;
  final List<ScriptingConsoleEntry> consoleLogs;
  final int renderedNodeCount;
  final int interactiveCount;
  final Map<String, String>? files;
  final Map<String, Object?>? storage;
  final int receivedAtMs;

  /// Parses the response map returned by `GbMiniAppTestRunner.runTransientPreviewPush`.
  factory MiniAppHotPreviewSnapshot.fromRpcResponse(
    Map<String, dynamic> rpc, {
    Map<String, String>? files,
    Map<String, Object?>? storage,
  }) {
    final sessionId = rpc['previewSessionId']?.toString() ?? '';
    final rawLogs = rpc['consoleLogs'];
    final logs = <ScriptingConsoleEntry>[];
    if (rawLogs is List) {
      for (final item in rawLogs) {
        if (item is Map) {
          logs.add(
            ScriptingConsoleEntry(
              level: item['level']?.toString() ?? 'log',
              message: item['message']?.toString() ?? '',
              timestampMs: (item['timestampMs'] is num)
                  ? (item['timestampMs'] as num).toInt()
                  : DateTime.now().millisecondsSinceEpoch,
            ),
          );
        }
      }
    }
    final rawWarnings = rpc['layoutWarnings'];
    final warnings = rawWarnings is List
        ? rawWarnings.map((e) => e.toString()).toList(growable: false)
        : const <String>[];
    final rawErrors = rpc['errors'];
    final errs = rawErrors is List
        ? rawErrors.map((e) => e.toString()).toList(growable: false)
        : const <String>[];

    Map<String, Object?>? resolvedStorage = storage;
    if (resolvedStorage == null && sessionId.isNotEmpty) {
      // ignore: invalid_use_of_visible_for_testing_member
      resolvedStorage = GbMiniAppTestRunner.debugTransientPreviewStorage(sessionId);
    }

    return MiniAppHotPreviewSnapshot(
      previewSessionId: sessionId,
      previewActive: rpc['previewActive'] == true || rpc['ok'] == true,
      transient: rpc['transient'] != false,
      renderMs: rpc['renderMs'] is num ? (rpc['renderMs'] as num).toInt() : 0,
      uiOutline: rpc['uiOutline']?.toString() ?? '',
      layoutWarnings: warnings,
      errors: errs,
      consoleLogs: logs,
      renderedNodeCount: rpc['renderedNodeCount'] is num
          ? (rpc['renderedNodeCount'] as num).toInt()
          : 0,
      interactiveCount: rpc['interactiveCount'] is num
          ? (rpc['interactiveCount'] as num).toInt()
          : 0,
      files: files != null ? Map<String, String>.unmodifiable(files) : null,
      storage: resolvedStorage != null
          ? Map<String, Object?>.unmodifiable(resolvedStorage)
          : null,
      receivedAtMs: DateTime.now().millisecondsSinceEpoch,
    );
  }
}

/// Broadcast bus allowing transient `preview_push` callers to notify mounted
/// Studio IDE instances without coupling `ui_adapter` to UI widgets.
class MiniAppHotPreviewBus {
  MiniAppHotPreviewBus._();

  static final MiniAppHotPreviewBus instance = MiniAppHotPreviewBus._();

  final StreamController<MiniAppHotPreviewSnapshot> _controller =
      StreamController<MiniAppHotPreviewSnapshot>.broadcast();
  MiniAppHotPreviewSnapshot? _latest;

  Stream<MiniAppHotPreviewSnapshot> get stream => _controller.stream;

  MiniAppHotPreviewSnapshot? get latest => _latest;

  void publish(MiniAppHotPreviewSnapshot snapshot) {
    _latest = snapshot;
    if (!_controller.isClosed) {
      _controller.add(snapshot);
    }
  }

  void publishRpcResponse(
    Map<String, dynamic> rpc, {
    Map<String, String>? files,
    Map<String, Object?>? storage,
  }) {
    publish(
      MiniAppHotPreviewSnapshot.fromRpcResponse(
        rpc,
        files: files,
        storage: storage,
      ),
    );
  }

  void clear() {
    _latest = null;
  }
}

/// Apple iOS 27 Liquid Glass real-time Inspector for Mini-App Studio IDE.
///
/// Includes:
/// 1. Live Telemetry HUD micro-bar (hot-preview status pill, `renderMs`, Console
///    warning/error capsule, layout warning capsule, one-click Reset Preview State).
/// 2. Interactive VNode component tree with 1px indentation guides, expand/collapse
///    chevrons, tag capsules, selection accent bar, and monospace Props table.
/// 3. Real-time Storage key-value viewer & editor (search filter, JSON formatting,
///    add/edit/delete/clear with immediate preview refresh callback, strictly
///    isolated from persisted Storage when in transient preview mode).
class MiniAppInspectorPane extends StatefulWidget {
  const MiniAppInspectorPane({
    super.key,
    required this.telemetry,
    this.vnodeRoots = const <MiniAppInspectorNode>[],
    this.uiOutline,
    required this.storageEntries,
    this.initialSection = MiniAppInspectorSection.vnode,
    this.onSectionChanged,
    this.onStorageSet,
    this.onStorageDelete,
    this.onStorageClear,
    this.onResetPreviewState,
    this.onOpenConsole,
  });

  final MiniAppInspectorTelemetry telemetry;
  final List<MiniAppInspectorNode> vnodeRoots;
  final String? uiOutline;
  final Map<String, Object?> storageEntries;
  final MiniAppInspectorSection initialSection;
  final ValueChanged<MiniAppInspectorSection>? onSectionChanged;
  final FutureOr<void> Function(String key, Object? value)? onStorageSet;
  final FutureOr<void> Function(String key)? onStorageDelete;
  final FutureOr<void> Function()? onStorageClear;
  final FutureOr<void> Function()? onResetPreviewState;
  final VoidCallback? onOpenConsole;

  @override
  State<MiniAppInspectorPane> createState() => _MiniAppInspectorPaneState();
}

class _MiniAppInspectorPaneState extends State<MiniAppInspectorPane> {
  late MiniAppInspectorSection _section;
  final Set<String> _collapsedNodeIds = <String>{};
  String? _selectedNodeId;
  bool _showLayoutWarningsBanner = false;

  // Storage editor state
  final TextEditingController _storageSearchCtrl = TextEditingController();
  final TextEditingController _editKeyCtrl = TextEditingController();
  final TextEditingController _editValueCtrl = TextEditingController();
  bool _isAddingStorageEntry = false;
  String? _editingStorageKey;
  String? _storageEditorError;
  String? _copiedBadgeTag;
  Timer? _copiedResetTimer;

  List<MiniAppInspectorNode> get _resolvedRoots {
    if (widget.vnodeRoots.isNotEmpty) return widget.vnodeRoots;
    final outline = widget.uiOutline;
    if (outline != null && outline.trim().isNotEmpty) {
      return MiniAppInspectorNode.parseUiOutline(outline);
    }
    return const <MiniAppInspectorNode>[];
  }

  @override
  void initState() {
    super.initState();
    _section = widget.initialSection;
    _ensureValidSelection();
  }

  @override
  void didUpdateWidget(covariant MiniAppInspectorPane oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.initialSection != widget.initialSection) {
      _section = widget.initialSection;
    }
    _ensureValidSelection();
  }

  @override
  void dispose() {
    _copiedResetTimer?.cancel();
    _storageSearchCtrl.dispose();
    _editKeyCtrl.dispose();
    _editValueCtrl.dispose();
    super.dispose();
  }

  void _ensureValidSelection() {
    final roots = _resolvedRoots;
    if (roots.isEmpty) {
      _selectedNodeId = null;
      return;
    }
    if (_selectedNodeId != null && _findNodeById(roots, _selectedNodeId!) != null) {
      return;
    }
    _selectedNodeId = roots.first.id;
  }

  MiniAppInspectorNode? _findNodeById(
    List<MiniAppInspectorNode> nodes,
    String targetId,
  ) {
    for (final node in nodes) {
      if (node.id == targetId) return node;
      final found = _findNodeById(node.children, targetId);
      if (found != null) return found;
    }
    return null;
  }

  List<_FlattenedVNodeRow> _flattenVisibleNodes(List<MiniAppInspectorNode> roots) {
    final out = <_FlattenedVNodeRow>[];
    void visit(MiniAppInspectorNode node, List<bool> ancestorGuides) {
      final collapsed = _collapsedNodeIds.contains(node.id);
      out.add(
        _FlattenedVNodeRow(
          node: node,
          collapsed: collapsed,
          ancestorGuides: ancestorGuides,
        ),
      );
      if (!collapsed && node.children.isNotEmpty) {
        final nextGuides = <bool>[...ancestorGuides, true];
        for (final child in node.children) {
          visit(child, nextGuides);
        }
      }
    }

    for (final root in roots) {
      visit(root, const <bool>[]);
    }
    return out;
  }

  void _flashCopied(String tag) {
    _copiedResetTimer?.cancel();
    setState(() => _copiedBadgeTag = tag);
    _copiedResetTimer = Timer(const Duration(milliseconds: 1400), () {
      if (mounted) setState(() => _copiedBadgeTag = null);
    });
  }

  Future<void> _copyText(String text, String tag) async {
    GrassBagHaptics.selection();
    await Clipboard.setData(ClipboardData(text: text));
    if (mounted) _flashCopied(tag);
  }

  void _beginAddStorage() {
    GrassBagHaptics.selection();
    setState(() {
      _isAddingStorageEntry = true;
      _editingStorageKey = null;
      _storageEditorError = null;
      _editKeyCtrl.clear();
      _editValueCtrl.clear();
    });
  }

  void _beginEditStorage(String key, Object? currentValue) {
    GrassBagHaptics.selection();
    setState(() {
      _isAddingStorageEntry = false;
      _editingStorageKey = key;
      _storageEditorError = null;
      _editKeyCtrl.text = key;
      _editValueCtrl.text = _formatStorageForEditor(currentValue);
    });
  }

  void _cancelStorageEdit() {
    setState(() {
      _isAddingStorageEntry = false;
      _editingStorageKey = null;
      _storageEditorError = null;
    });
  }

  Future<void> _commitStorageEdit() async {
    final key = (_editingStorageKey ?? _editKeyCtrl.text).trim();
    if (key.isEmpty) {
      setState(() => _storageEditorError = '键名不能为空');
      return;
    }
    final parsed = _parseStorageInput(_editValueCtrl.text);
    GrassBagHaptics.confirm();
    setState(() {
      _isAddingStorageEntry = false;
      _editingStorageKey = null;
      _storageEditorError = null;
    });
    await widget.onStorageSet?.call(key, parsed);
  }

  static String _formatStorageForEditor(Object? value) {
    if (value == null) return 'null';
    if (value is String) return value;
    if (value is num || value is bool) return value.toString();
    try {
      return const JsonEncoder.withIndent('  ').convert(value);
    } catch (_) {
      return value.toString();
    }
  }

  static String _formatJsonCompact(Object? value) {
    if (value == null) return 'null';
    if (value is String) return '"$value"';
    if (value is num || value is bool) return value.toString();
    try {
      return jsonEncode(value);
    } catch (_) {
      return value.toString();
    }
  }

  static String _formatJsonPretty(Object? value) {
    if (value == null) return 'null';
    if (value is String) return value;
    if (value is num || value is bool) return value.toString();
    try {
      return const JsonEncoder.withIndent('  ').convert(value);
    } catch (_) {
      return value.toString();
    }
  }

  static Object? _parseStorageInput(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return '';
    if (trimmed == 'null') return null;
    if (trimmed == 'true') return true;
    if (trimmed == 'false') return false;
    final asInt = int.tryParse(trimmed);
    if (asInt != null) return asInt;
    final asDouble = double.tryParse(trimmed);
    if (asDouble != null) return asDouble;
    if ((trimmed.startsWith('{') && trimmed.endsWith('}')) ||
        (trimmed.startsWith('[') && trimmed.endsWith(']')) ||
        (trimmed.startsWith('"') && trimmed.endsWith('"'))) {
      try {
        return jsonDecode(trimmed);
      } catch (_) {
        return raw;
      }
    }
    return raw;
  }

  static ({String label, Color Function(GrassBagTokens t) color}) _typeBadgeFor(
    Object? value,
  ) {
    if (value == null) return (label: 'null', color: (t) => t.text3);
    if (value is bool) return (label: 'bool', color: (t) => t.warn);
    if (value is num) return (label: 'num', color: (t) => t.ok);
    if (value is List) return (label: 'arr', color: (t) => t.dusk);
    if (value is Map) return (label: 'obj', color: (t) => t.dusk);
    if (value is String && value == '<Function>') {
      return (label: 'fn', color: (t) => t.primary);
    }
    return (label: 'str', color: (t) => t.primary);
  }

  TextStyle _mono(
    GrassBagTokens t, {
    double fontSize = 12.0,
    double height = 1.45,
    FontWeight fontWeight = FontWeight.w500,
    Color? color,
    bool tabular = false,
  }) {
    return TextStyle(
      fontFamily: 'SF Mono',
      fontFamilyFallback: const ['Menlo', 'Consolas', 'monospace'],
      fontSize: fontSize,
      height: height,
      fontWeight: fontWeight,
      color: color ?? t.text,
      fontFeatures: tabular ? const [FontFeature.tabularFigures()] : null,
    );
  }

  Color _hairline(GrassBagTokens t) =>
      t.isDark ? Colors.white.withValues(alpha: 0.085) : const Color(0x140E1E32);

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final roots = _resolvedRoots;
    final totalNodes = widget.telemetry.nodeCount > 0
        ? widget.telemetry.nodeCount
        : roots.fold<int>(0, (sum, n) => sum + n.totalNodeCount);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _buildTelemetryHudBar(context, t),
        if (_showLayoutWarningsBanner && widget.telemetry.layoutWarnings.isNotEmpty)
          _buildLayoutWarningsStrip(t),
        Divider(height: 1, thickness: 0.5, color: _hairline(t)),
        _buildSectionSwitcher(t, nodeCount: totalNodes, storageCount: widget.storageEntries.length),
        Divider(height: 1, thickness: 0.5, color: _hairline(t)),
        Expanded(
          child: _section == MiniAppInspectorSection.vnode
              ? _buildVNodeInspector(context, t, roots)
              : _buildStorageInspector(context, t),
        ),
      ],
    );
  }

  // ---------------------------------------------------------------------------
  // 1. Live Telemetry HUD Micro-Bar
  // ---------------------------------------------------------------------------

  Widget _buildTelemetryHudBar(BuildContext context, GrassBagTokens t) {
    final tel = widget.telemetry;
    final isLive = tel.isLiveHotPreview;
    final renderMs = tel.renderMs;
    final renderColor = renderMs == null
        ? t.text3
        : (renderMs <= 40 ? t.ok : (renderMs <= 120 ? t.warn : t.err));

    final hasConsoleErr = tel.consoleErrorCount > 0;
    final hasConsoleWarn = tel.consoleWarnCount > 0;
    final consoleColor = hasConsoleErr
        ? t.err
        : (hasConsoleWarn ? t.warn : t.text3);
    final consoleLabel = hasConsoleErr
        ? '${tel.consoleErrorCount} 错误${hasConsoleWarn ? " · ${tel.consoleWarnCount} 告警" : ""}'
        : (hasConsoleWarn ? '${tel.consoleWarnCount} 告警' : '0 告警');

    final layoutWarnCount = tel.layoutWarnings.length;
    final layoutColor = layoutWarnCount > 0 ? t.warn : t.text3;

    final statusPill = Tooltip(
      message: isLive
          ? (tel.hotPreviewSourceLabel != null && tel.hotPreviewSourceLabel!.isNotEmpty
              ? '${tel.hotPreviewSourceLabel} 瞬态热预览通道运行中'
              : '实时热预览通道运行中（瞬态隔离）')
          : '当前使用本地沙箱运行',
      child: _HudPill(
        key: const ValueKey('inspector-hot-preview-badge'),
        accent: isLive ? t.ok : t.primary,
        neutral: !isLive,
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            GrassBagStatusDot(
              color: isLive ? t.ok : t.primary,
              size: 6.5,
              pulsing: isLive,
            ),
            const SizedBox(width: 6),
            Text(
              isLive ? '实时热预览中' : '本地运行',
              style: TextStyle(
                fontSize: 11.5,
                fontWeight: FontWeight.w600,
                letterSpacing: -0.1,
                color: isLive ? t.ok : t.text2,
              ),
            ),
          ],
        ),
      ),
    );

    final renderPill = _HudPill(
      key: const ValueKey('inspector-render-ms-pill'),
      accent: renderColor,
      neutral: renderMs == null,
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(CupertinoIcons.bolt_fill, size: 11.5, color: renderColor),
          const SizedBox(width: 4),
          Text(
            renderMs != null ? '${renderMs}ms' : '--ms',
            style: _mono(
              t,
              fontSize: 11.5,
              height: 1.2,
              fontWeight: FontWeight.w600,
              color: renderMs != null ? renderColor : t.text3,
              tabular: true,
            ),
          ),
        ],
      ),
    );

    final consolePill = _HudPill(
      key: const ValueKey('inspector-console-pill'),
      accent: consoleColor,
      neutral: !hasConsoleErr && !hasConsoleWarn,
      onTap: widget.onOpenConsole,
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(
            hasConsoleErr
                ? CupertinoIcons.xmark_circle_fill
                : CupertinoIcons.exclamationmark_triangle_fill,
            size: 11.5,
            color: consoleColor,
          ),
          const SizedBox(width: 4),
          Text(
            consoleLabel,
            style: TextStyle(
              fontSize: 11,
              fontWeight: FontWeight.w600,
              color: (hasConsoleErr || hasConsoleWarn) ? consoleColor : t.text3,
              fontFeatures: const [FontFeature.tabularFigures()],
            ),
          ),
        ],
      ),
    );

    final layoutPill = _HudPill(
      key: const ValueKey('inspector-layout-warn-pill'),
      accent: layoutColor,
      neutral: layoutWarnCount == 0,
      onTap: layoutWarnCount > 0
          ? () => setState(() => _showLayoutWarningsBanner = !_showLayoutWarningsBanner)
          : null,
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(
            layoutWarnCount > 0
                ? CupertinoIcons.rectangle_badge_xmark
                : CupertinoIcons.checkmark_alt_circle,
            size: 11.5,
            color: layoutWarnCount > 0 ? t.warn : t.ok,
          ),
          const SizedBox(width: 4),
          Text(
            layoutWarnCount > 0 ? '$layoutWarnCount 布局告警' : '布局正常',
            style: TextStyle(
              fontSize: 11,
              fontWeight: FontWeight.w600,
              color: layoutWarnCount > 0 ? t.warn : t.text3,
              fontFeatures: const [FontFeature.tabularFigures()],
            ),
          ),
        ],
      ),
    );

    final resetBtn = _HudActionCapsule(
      key: const ValueKey('inspector-reset-preview-btn'),
      icon: CupertinoIcons.arrow_counterclockwise,
      label: '重置预览状态',
      onTap: widget.onResetPreviewState == null
          ? null
          : () => unawaited(Future<void>.value(widget.onResetPreviewState!())),
    );

    return SizedBox(
      height: 40,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 10),
        child: Row(
          children: [
            Expanded(
              child: GrassBagEdgeFadeMask(
                fadeEnd: true,
                fadeWidth: 20,
                child: SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  padding: const EdgeInsets.only(right: 16),
                  child: Row(
                    children: [
                      statusPill,
                      const SizedBox(width: 6),
                      renderPill,
                      const SizedBox(width: 6),
                      consolePill,
                      const SizedBox(width: 6),
                      layoutPill,
                    ],
                  ),
                ),
              ),
            ),
            const SizedBox(width: 6),
            resetBtn,
          ],
        ),
      ),
    );
  }

  Widget _buildLayoutWarningsStrip(GrassBagTokens t) {
    return Container(
      padding: const EdgeInsets.fromLTRB(12, 6, 10, 6),
      color: t.warn.withValues(alpha: t.isDark ? 0.12 : 0.08),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.only(top: 2),
            child: Icon(CupertinoIcons.exclamationmark_triangle_fill, size: 13, color: t.warn),
          ),
          const SizedBox(width: 7),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                for (final w in widget.telemetry.layoutWarnings.take(4))
                  Text(
                    '• $w',
                    style: TextStyle(fontSize: 11.5, height: 1.4, color: t.text),
                  ),
              ],
            ),
          ),
          GestureDetector(
            onTap: () => setState(() => _showLayoutWarningsBanner = false),
            child: Padding(
              padding: const EdgeInsets.all(2),
              child: Icon(CupertinoIcons.xmark, size: 13, color: t.text3),
            ),
          ),
        ],
      ),
    );
  }

  // ---------------------------------------------------------------------------
  // Sub-Section Switcher (32pt Restrained Apple iOS 27 Segmented Control)
  // ---------------------------------------------------------------------------

  Widget _buildSectionSwitcher(
    GrassBagTokens t, {
    required int nodeCount,
    required int storageCount,
  }) {
    final trackFill = t.isDark
        ? Colors.white.withValues(alpha: 0.055)
        : const Color(0x0B0E1E32);
    final selectedFill = t.isDark
        ? Colors.white.withValues(alpha: 0.13)
        : Colors.white.withValues(alpha: 0.92);
    final rim = _hairline(t);

    Widget buildSegment({
      required Key key,
      required MiniAppInspectorSection value,
      required IconData icon,
      required String label,
      required int count,
    }) {
      final active = _section == value;
      return Expanded(
        child: GrassBagSpringTap(
          key: key,
          borderRadius: 9,
          pressedScale: 0.985,
          onTap: () {
            if (_section != value) {
              GrassBagHaptics.selection();
              setState(() => _section = value);
              widget.onSectionChanged?.call(value);
            }
          },
          child: AnimatedContainer(
            duration: GrassBagMotion.reduceMotion(context)
                ? Duration.zero
                : const Duration(milliseconds: 160),
            curve: Curves.easeOutCubic,
            alignment: Alignment.center,
            padding: const EdgeInsets.symmetric(horizontal: 8),
            decoration: ShapeDecoration(
              color: active ? selectedFill : Colors.transparent,
              shape: RoundedSuperellipseBorder(
                borderRadius: BorderRadius.circular(9),
                side: active ? BorderSide(color: rim, width: 0.5) : BorderSide.none,
              ),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(
                  icon,
                  size: 13,
                  color: active ? (t.isDark ? t.primaryHi : t.primary) : t.text3,
                ),
                const SizedBox(width: 5),
                Flexible(
                  child: Text(
                    label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: active ? FontWeight.w600 : FontWeight.w500,
                      letterSpacing: -0.1,
                      color: active ? t.text : t.text2,
                    ),
                  ),
                ),
                const SizedBox(width: 5),
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 5.5, vertical: 0.5),
                  decoration: ShapeDecoration(
                    color: (active ? t.primary : t.text3)
                        .withValues(alpha: t.isDark ? 0.18 : 0.11),
                    shape: const StadiumBorder(),
                  ),
                  child: Text(
                    '$count',
                    style: _mono(
                      t,
                      fontSize: 10.5,
                      height: 1.25,
                      fontWeight: FontWeight.w600,
                      color: active ? (t.isDark ? t.primaryHi : t.primary) : t.text3,
                      tabular: true,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      );
    }

    return Padding(
      padding: const EdgeInsets.fromLTRB(10, 6, 10, 6),
      child: Container(
        height: 32,
        padding: const EdgeInsets.all(2.5),
        decoration: ShapeDecoration(
          color: trackFill,
          shape: RoundedSuperellipseBorder(
            borderRadius: BorderRadius.circular(11),
            side: BorderSide(color: rim, width: 0.5),
          ),
        ),
        child: Row(
          children: [
            buildSegment(
              key: const ValueKey('inspector-tab-vnode'),
              value: MiniAppInspectorSection.vnode,
              icon: CupertinoIcons.square_stack_3d_up,
              label: '组件树 VNode',
              count: nodeCount,
            ),
            const SizedBox(width: 3),
            buildSegment(
              key: const ValueKey('inspector-tab-storage'),
              value: MiniAppInspectorSection.storage,
              icon: CupertinoIcons.tray_full,
              label: 'Storage 状态',
              count: storageCount,
            ),
          ],
        ),
      ),
    );
  }

  // ---------------------------------------------------------------------------
  // 2. VNode Tree & Props Inspector
  // ---------------------------------------------------------------------------

  Widget _buildVNodeInspector(
    BuildContext context,
    GrassBagTokens t,
    List<MiniAppInspectorNode> roots,
  ) {
    if (roots.isEmpty) {
      return LayoutBuilder(
        builder: (_, box) => SingleChildScrollView(
          child: ConstrainedBox(
            constraints: BoxConstraints(minHeight: box.maxHeight),
            child: Center(
              child: GrassBagFramelessEmptyState(
                key: const ValueKey('inspector-vnode-empty'),
                icon: CupertinoIcons.square_stack_3d_up,
                title: '暂无可检查的组件树',
                subtitle: '运行实时预览或推送热预览后，将在此展示 VNode 层级与 Props',
                padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 16),
              ),
            ),
          ),
        ),
      );
    }

    final flatRows = _flattenVisibleNodes(roots);
    final selectedNode =
        (_selectedNodeId != null ? _findNodeById(roots, _selectedNodeId!) : null) ??
            roots.first;

    return LayoutBuilder(
      builder: (ctx, box) {
        final sideBySide = box.maxWidth >= 520;
        final treePane = _buildVNodeTreeList(t, flatRows, selectedNode.id);
        final propsPane = _buildPropsDetailPane(t, selectedNode);

        if (sideBySide) {
          return Row(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Expanded(flex: 11, child: treePane),
              VerticalDivider(width: 1, thickness: 0.5, color: _hairline(t)),
              Expanded(flex: 9, child: propsPane),
            ],
          );
        }
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Expanded(flex: 11, child: treePane),
            Divider(height: 1, thickness: 0.5, color: _hairline(t)),
            Expanded(flex: 9, child: propsPane),
          ],
        );
      },
    );
  }

  Widget _buildVNodeTreeList(
    GrassBagTokens t,
    List<_FlattenedVNodeRow> rows,
    String selectedId,
  ) {
    return ListView.builder(
      key: const ValueKey('inspector-vnode-tree'),
      padding: const EdgeInsets.symmetric(vertical: 6, horizontal: 6),
      itemCount: rows.length,
      itemBuilder: (ctx, idx) {
        final row = rows[idx];
        final node = row.node;
        final isSelected = node.id == selectedId;
        final tagColor = _tagAccentColor(node, t);
        final hiddenChildCount = row.collapsed ? node.children.length : 0;

        return GestureDetector(
          key: ValueKey('vnode-row-${node.id}'),
          behavior: HitTestBehavior.opaque,
          onTap: () {
            GrassBagHaptics.selection();
            setState(() => _selectedNodeId = node.id);
          },
          child: Container(
            height: 30,
            margin: const EdgeInsets.symmetric(vertical: 1),
            padding: const EdgeInsets.only(right: 8),
            decoration: ShapeDecoration(
              color: isSelected
                  ? t.primary.withValues(alpha: t.isDark ? 0.14 : 0.09)
                  : Colors.transparent,
              shape: RoundedSuperellipseBorder(
                borderRadius: BorderRadius.circular(8),
                side: isSelected
                    ? BorderSide(
                        color: t.primary.withValues(alpha: t.isDark ? 0.24 : 0.16),
                        width: 0.5,
                      )
                    : BorderSide.none,
              ),
            ),
            child: Row(
              children: [
                // 3x16 Theme selection accent bar
                SizedBox(
                  width: 7,
                  child: isSelected
                      ? Align(
                          alignment: Alignment.centerLeft,
                          child: Container(
                            width: 3,
                            height: 16,
                            margin: const EdgeInsets.only(left: 2),
                            decoration: BoxDecoration(
                              color: t.isDark ? t.primaryHi : t.primary,
                              borderRadius: BorderRadius.circular(2),
                            ),
                          ),
                        )
                      : null,
                ),
                // 1px vertical indentation guide lines
                for (var g = 0; g < row.ancestorGuides.length; g++)
                  SizedBox(
                    width: 14,
                    height: 30,
                    child: Center(
                      child: Container(
                        width: 1,
                        height: 30,
                        color: t.isDark
                            ? Colors.white.withValues(alpha: 0.09)
                            : const Color(0x160E1E32),
                      ),
                    ),
                  ),
                // Expand / collapse chevron
                if (node.hasChildren)
                  GestureDetector(
                    key: ValueKey('vnode-toggle-${node.id}'),
                    behavior: HitTestBehavior.opaque,
                    onTap: () {
                      GrassBagHaptics.selection();
                      setState(() {
                        if (_collapsedNodeIds.contains(node.id)) {
                          _collapsedNodeIds.remove(node.id);
                        } else {
                          _collapsedNodeIds.add(node.id);
                        }
                      });
                    },
                    child: SizedBox(
                      width: 20,
                      height: 28,
                      child: Icon(
                        row.collapsed
                            ? CupertinoIcons.chevron_right
                            : CupertinoIcons.chevron_down,
                        size: 10.5,
                        color: t.text3,
                      ),
                    ),
                  )
                else
                  const SizedBox(width: 20),
                // Component Tag Capsule + Optional Summary
                Expanded(
                  child: Row(
                    children: [
                      Flexible(
                        flex: node.summary != null && node.summary!.isNotEmpty ? 0 : 1,
                        child: Container(
                          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1.5),
                          decoration: ShapeDecoration(
                            color: tagColor.withValues(alpha: t.isDark ? 0.16 : 0.10),
                            shape: RoundedSuperellipseBorder(
                              borderRadius: BorderRadius.circular(6),
                              side: BorderSide(
                                color: tagColor.withValues(alpha: t.isDark ? 0.26 : 0.18),
                                width: 0.5,
                              ),
                            ),
                          ),
                          child: Text(
                            '<${node.tag}>',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: _mono(
                              t,
                              fontSize: 11.5,
                              height: 1.25,
                              fontWeight: FontWeight.w600,
                              color: t.isDark
                                  ? Color.lerp(tagColor, Colors.white, 0.22)!
                                  : tagColor,
                            ),
                          ),
                        ),
                      ),
                      if (node.summary != null && node.summary!.isNotEmpty) ...[
                        const SizedBox(width: 6),
                        Expanded(
                          child: Text(
                            node.summary!,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 12,
                              height: 1.35,
                              color: isSelected ? t.text : t.text2,
                              fontWeight: isSelected ? FontWeight.w500 : FontWeight.w400,
                            ),
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
                if (hiddenChildCount > 0) ...[
                  const SizedBox(width: 4),
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
                    decoration: ShapeDecoration(
                      color: t.isDark
                          ? Colors.white.withValues(alpha: 0.08)
                          : const Color(0x0D0E1E32),
                      shape: const StadiumBorder(),
                    ),
                    child: Text(
                      '+$hiddenChildCount',
                      style: _mono(
                        t,
                        fontSize: 10,
                        height: 1.2,
                        color: t.text3,
                        tabular: true,
                      ),
                    ),
                  ),
                ],
                if (!node.previewSafe) ...[
                  const SizedBox(width: 4),
                  Icon(CupertinoIcons.shield_slash, size: 11.5, color: t.warn),
                ],
              ],
            ),
          ),
        );
      },
    );
  }

  Color _tagAccentColor(MiniAppInspectorNode node, GrassBagTokens t) {
    if (!node.previewSafe) return t.warn;
    if (node.isInteractive) return t.ok;
    if (MiniAppInspectorNode.isRichTag(node.tag)) return t.dusk;
    if (MiniAppInspectorNode.isLayoutTag(node.tag)) return t.primary;
    return t.text2;
  }

  Widget _buildPropsDetailPane(GrassBagTokens t, MiniAppInspectorNode node) {
    final entries = node.props.entries.toList(growable: false);
    final copiedAll = _copiedBadgeTag == 'props-all-${node.id}';

    return Column(
      key: const ValueKey('inspector-props-panel'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(10, 7, 8, 6),
          child: Row(
            children: [
              Expanded(
                child: Row(
                  children: [
                    Flexible(
                      child: Text(
                        '<${node.tag}>',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: _mono(
                          t,
                          fontSize: 12,
                          height: 1.3,
                          fontWeight: FontWeight.w700,
                          color: t.isDark ? t.primaryHi : t.primary,
                        ),
                      ),
                    ),
                    const SizedBox(width: 6),
                    Text(
                      'Props (${entries.length})',
                      maxLines: 1,
                      style: TextStyle(
                        fontSize: 11.5,
                        fontWeight: FontWeight.w600,
                        color: t.text3,
                        fontFeatures: const [FontFeature.tabularFigures()],
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 6),
              if (entries.isNotEmpty)
                GrassBagSpringTap(
                  key: const ValueKey('inspector-copy-props-btn'),
                  borderRadius: 8,
                  onTap: () => unawaited(
                    _copyText(
                      _formatJsonPretty(node.props),
                      'props-all-${node.id}',
                    ),
                  ),
                  child: Container(
                    padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 3),
                    decoration: ShapeDecoration(
                      color: copiedAll
                          ? t.ok.withValues(alpha: t.isDark ? 0.18 : 0.12)
                          : (t.isDark
                              ? Colors.white.withValues(alpha: 0.06)
                              : const Color(0x0A0E1E32)),
                      shape: RoundedSuperellipseBorder(
                        borderRadius: BorderRadius.circular(8),
                        side: BorderSide(color: _hairline(t), width: 0.5),
                      ),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(
                          copiedAll
                              ? CupertinoIcons.checkmark_alt
                              : CupertinoIcons.doc_on_doc,
                          size: 11.5,
                          color: copiedAll ? t.ok : t.text2,
                        ),
                        const SizedBox(width: 4),
                        Text(
                          copiedAll ? '已复制' : '复制 JSON',
                          style: TextStyle(
                            fontSize: 11,
                            fontWeight: FontWeight.w600,
                            color: copiedAll ? t.ok : t.text2,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
            ],
          ),
        ),
        Divider(height: 1, thickness: 0.5, color: _hairline(t)),
        Expanded(
          child: entries.isEmpty
              ? Center(
                  child: Padding(
                    padding: const EdgeInsets.all(14),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        GrassBagFrostedIconBadge(
                          icon: CupertinoIcons.slider_horizontal_3,
                          accent: t.text3,
                          neutral: true,
                          size: 38,
                          iconSize: 17,
                        ),
                        const SizedBox(height: 8),
                        Text(
                          '该组件无显式 Props',
                          style: TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.w600,
                            color: t.text2,
                          ),
                        ),
                      ],
                    ),
                  ),
                )
              : ListView.separated(
                  padding: const EdgeInsets.symmetric(vertical: 4),
                  itemCount: entries.length,
                  separatorBuilder: (_, __) =>
                      Divider(height: 1, thickness: 0.5, color: _hairline(t)),
                  itemBuilder: (ctx, i) {
                    final e = entries[i];
                    final badge = _typeBadgeFor(e.value);
                    final badgeColor = badge.color(t);
                    final valStr = _formatJsonCompact(e.value);
                    final copyTag = 'prop-${node.id}-${e.key}';
                    final copied = _copiedBadgeTag == copyTag;
                    return InkWell(
                      onTap: () => unawaited(_copyText(valStr, copyTag)),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                        child: Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            ConstrainedBox(
                              constraints: const BoxConstraints(minWidth: 68, maxWidth: 120),
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Flexible(
                                    child: Text(
                                      e.key,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: _mono(
                                        t,
                                        fontSize: 12,
                                        height: 1.45,
                                        fontWeight: FontWeight.w600,
                                        color: t.isDark ? t.primaryHi : t.primary,
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                            const SizedBox(width: 6),
                            Container(
                              margin: const EdgeInsets.only(top: 2),
                              padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 0.5),
                              decoration: ShapeDecoration(
                                color: badgeColor.withValues(alpha: t.isDark ? 0.16 : 0.10),
                                shape: const StadiumBorder(),
                              ),
                              child: Text(
                                badge.label,
                                style: _mono(
                                  t,
                                  fontSize: 9.5,
                                  height: 1.25,
                                  fontWeight: FontWeight.w600,
                                  color: badgeColor,
                                ),
                              ),
                            ),
                            const SizedBox(width: 8),
                            Expanded(
                              child: Text(
                                valStr,
                                maxLines: 3,
                                overflow: TextOverflow.ellipsis,
                                style: _mono(
                                  t,
                                  fontSize: 12,
                                  height: 1.45,
                                  color: t.text,
                                ),
                              ),
                            ),
                            const SizedBox(width: 4),
                            Padding(
                              padding: const EdgeInsets.only(top: 2),
                              child: Icon(
                                copied
                                    ? CupertinoIcons.checkmark_alt
                                    : CupertinoIcons.doc_on_doc,
                                size: 12,
                                color: copied ? t.ok : t.text3,
                              ),
                            ),
                          ],
                        ),
                      ),
                    );
                  },
                ),
        ),
      ],
    );
  }

  // ---------------------------------------------------------------------------
  // 3. Storage State Real-Time KV Editor
  // ---------------------------------------------------------------------------

  Widget _buildStorageInspector(BuildContext context, GrassBagTokens t) {
    final query = _storageSearchCtrl.text.trim().toLowerCase();
    final allEntries = widget.storageEntries.entries.toList()
      ..sort((a, b) => a.key.compareTo(b.key));
    final filtered = query.isEmpty
        ? allEntries
        : allEntries.where((e) {
            final k = e.key.toLowerCase();
            final v = _formatJsonCompact(e.value).toLowerCase();
            return k.contains(query) || v.contains(query);
          }).toList(growable: false);

    final showInlineEditor = _isAddingStorageEntry || _editingStorageKey != null;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // Search & Action Toolbar
        Padding(
          padding: const EdgeInsets.fromLTRB(10, 7, 10, 7),
          child: Row(
            children: [
              Expanded(
                child: GrassBagTextField(
                  key: const ValueKey('storage-search-field'),
                  controller: _storageSearchCtrl,
                  placeholder: '搜索 Storage 键名或值…',
                  fontSize: 12,
                  borderRadius: 10,
                  padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 6),
                  prefix: Padding(
                    padding: const EdgeInsets.only(right: 5),
                    child: Icon(CupertinoIcons.search, size: 13, color: t.text3),
                  ),
                  onChanged: (_) => setState(() {}),
                ),
              ),
              if (widget.telemetry.transientStorageIsolated) ...[
                const SizedBox(width: 6),
                Tooltip(
                  message: '瞬态内存隔离存储，修改不会污染正式小程序持久化 Storage',
                  child: _HudPill(
                    accent: t.ok,
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(CupertinoIcons.lock_shield_fill, size: 11, color: t.ok),
                        const SizedBox(width: 3),
                        Text(
                          '瞬态隔离',
                          style: TextStyle(
                            fontSize: 10.5,
                            fontWeight: FontWeight.w600,
                            color: t.ok,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ],
              const SizedBox(width: 6),
              _HudActionCapsule(
                key: const ValueKey('storage-add-btn'),
                icon: CupertinoIcons.plus,
                label: '新增',
                accent: t.primary,
                onTap: _beginAddStorage,
              ),
              const SizedBox(width: 5),
              _HudActionCapsule(
                key: const ValueKey('storage-clear-btn'),
                icon: CupertinoIcons.trash,
                label: '清空',
                accent: t.err,
                destructive: true,
                onTap: allEntries.isEmpty || widget.onStorageClear == null
                    ? null
                    : () => unawaited(Future<void>.value(widget.onStorageClear!())),
              ),
            ],
          ),
        ),
        if (showInlineEditor) ...[
          Divider(height: 1, thickness: 0.5, color: _hairline(t)),
          _buildStorageInlineEditor(t),
        ],
        Divider(height: 1, thickness: 0.5, color: _hairline(t)),
        Expanded(
          child: filtered.isEmpty
              ? LayoutBuilder(
                  builder: (_, box) => SingleChildScrollView(
                    child: ConstrainedBox(
                      constraints: BoxConstraints(minHeight: box.maxHeight),
                      child: Center(
                        child: GrassBagFramelessEmptyState(
                          key: const ValueKey('inspector-storage-empty'),
                          icon: CupertinoIcons.tray,
                          title: query.isNotEmpty ? '未找到匹配的键值' : 'Storage 暂无数据',
                          subtitle: query.isNotEmpty
                              ? '尝试清空搜索词或新增一个新的键名'
                              : '脚本调用 Storage.set() 或在此新增键值将实时驱动预览刷新',
                          actionLabel: query.isEmpty ? '新增键值' : null,
                          actionIcon: CupertinoIcons.plus,
                          onAction: query.isEmpty ? _beginAddStorage : null,
                          primaryAction: false,
                          padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 16),
                        ),
                      ),
                    ),
                  ),
                )
              : ListView.separated(
                  key: const ValueKey('inspector-storage-list'),
                  padding: const EdgeInsets.symmetric(vertical: 4),
                  itemCount: filtered.length,
                  separatorBuilder: (_, __) =>
                      Divider(height: 1, thickness: 0.5, color: _hairline(t)),
                  itemBuilder: (ctx, i) {
                    final entry = filtered[i];
                    final badge = _typeBadgeFor(entry.value);
                    final badgeColor = badge.color(t);
                    final prettyVal = _formatJsonPretty(entry.value);
                    final isEditingThis = _editingStorageKey == entry.key;
                    final copyTag = 'kv-${entry.key}';
                    final copied = _copiedBadgeTag == copyTag;

                    return Container(
                      key: ValueKey('storage-row-${entry.key}'),
                      color: isEditingThis
                          ? t.primary.withValues(alpha: t.isDark ? 0.12 : 0.08)
                          : Colors.transparent,
                      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
                      child: Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          // Selection indicator when editing
                          if (isEditingThis)
                            Container(
                              width: 3,
                              height: 18,
                              margin: const EdgeInsets.only(right: 6, top: 2),
                              decoration: BoxDecoration(
                                color: t.isDark ? t.primaryHi : t.primary,
                                borderRadius: BorderRadius.circular(2),
                              ),
                            ),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Row(
                                  children: [
                                    Flexible(
                                      child: Text(
                                        entry.key,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: _mono(
                                          t,
                                          fontSize: 12,
                                          height: 1.45,
                                          fontWeight: FontWeight.w600,
                                          color: t.isDark ? t.primaryHi : t.primary,
                                        ),
                                      ),
                                    ),
                                    const SizedBox(width: 6),
                                    Container(
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: 5.5,
                                        vertical: 0.5,
                                      ),
                                      decoration: ShapeDecoration(
                                        color: badgeColor.withValues(
                                          alpha: t.isDark ? 0.16 : 0.10,
                                        ),
                                        shape: const StadiumBorder(),
                                      ),
                                      child: Text(
                                        badge.label,
                                        style: _mono(
                                          t,
                                          fontSize: 9.5,
                                          height: 1.25,
                                          fontWeight: FontWeight.w600,
                                          color: badgeColor,
                                        ),
                                      ),
                                    ),
                                  ],
                                ),
                                const SizedBox(height: 2),
                                Text(
                                  prettyVal,
                                  maxLines: 4,
                                  overflow: TextOverflow.ellipsis,
                                  style: _mono(
                                    t,
                                    fontSize: 12,
                                    height: 1.45,
                                    color: t.text,
                                  ),
                                ),
                              ],
                            ),
                          ),
                          const SizedBox(width: 6),
                          Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              _TinyInspectorIconBtn(
                                icon: copied
                                    ? CupertinoIcons.checkmark_alt
                                    : CupertinoIcons.doc_on_doc,
                                tooltip: '复制值',
                                color: copied ? t.ok : t.text3,
                                onTap: () => unawaited(_copyText(prettyVal, copyTag)),
                              ),
                              _TinyInspectorIconBtn(
                                key: ValueKey('storage-edit-${entry.key}'),
                                icon: CupertinoIcons.pencil,
                                tooltip: '编辑键值',
                                color: isEditingThis ? t.primary : t.text2,
                                onTap: () => _beginEditStorage(entry.key, entry.value),
                              ),
                              _TinyInspectorIconBtn(
                                key: ValueKey('storage-delete-${entry.key}'),
                                icon: CupertinoIcons.trash,
                                tooltip: '删除键值',
                                color: t.err,
                                onTap: widget.onStorageDelete == null
                                    ? null
                                    : () {
                                        if (_editingStorageKey == entry.key) {
                                          _cancelStorageEdit();
                                        }
                                        unawaited(
                                          Future<void>.value(
                                            widget.onStorageDelete!(entry.key),
                                          ),
                                        );
                                      },
                              ),
                            ],
                          ),
                        ],
                      ),
                    );
                  },
                ),
        ),
      ],
    );
  }

  Widget _buildStorageInlineEditor(GrassBagTokens t) {
    final isEdit = _editingStorageKey != null;
    return Container(
      key: const ValueKey('storage-inline-editor'),
      padding: const EdgeInsets.fromLTRB(10, 8, 10, 8),
      color: t.primary.withValues(alpha: t.isDark ? 0.09 : 0.05),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              Icon(
                isEdit ? CupertinoIcons.pencil_circle_fill : CupertinoIcons.plus_circle_fill,
                size: 14,
                color: t.isDark ? t.primaryHi : t.primary,
              ),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  isEdit ? '编辑键值「$_editingStorageKey」' : '新增瞬态 Storage 键值',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                    color: t.text,
                  ),
                ),
              ),
              _HudActionCapsule(
                key: const ValueKey('storage-cancel-btn'),
                label: '取消',
                onTap: _cancelStorageEdit,
              ),
              const SizedBox(width: 5),
              _HudActionCapsule(
                key: const ValueKey('storage-save-btn'),
                icon: CupertinoIcons.checkmark_alt,
                label: '保存并刷新',
                accent: t.primary,
                filled: true,
                onTap: () => unawaited(_commitStorageEdit()),
              ),
            ],
          ),
          const SizedBox(height: 6),
          LayoutBuilder(
            builder: (_, box) {
              final keyField = GrassBagTextField(
                key: const ValueKey('storage-key-input'),
                controller: _editKeyCtrl,
                enabled: !isEdit,
                placeholder: '键名（如 theme / counter）',
                fontSize: 12,
                borderRadius: 9,
                padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 6),
              );
              final valueField = GrassBagTextField(
                key: const ValueKey('storage-value-input'),
                controller: _editValueCtrl,
                placeholder: '值（支持 JSON：42 / true / {"mode":"pro"} / 文本）',
                fontSize: 12,
                borderRadius: 9,
                padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 6),
                onSubmitted: (_) => unawaited(_commitStorageEdit()),
              );
              if (box.maxWidth >= 460) {
                return Row(
                  children: [
                    SizedBox(width: math.min(180, box.maxWidth * 0.34), child: keyField),
                    const SizedBox(width: 6),
                    Expanded(child: valueField),
                  ],
                );
              }
              return Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  keyField,
                  const SizedBox(height: 6),
                  valueField,
                ],
              );
            },
          ),
          if (_storageEditorError != null) ...[
            const SizedBox(height: 4),
            Text(
              _storageEditorError!,
              style: TextStyle(fontSize: 11, color: t.err, fontWeight: FontWeight.w600),
            ),
          ],
        ],
      ),
    );
  }
}

class _FlattenedVNodeRow {
  const _FlattenedVNodeRow({
    required this.node,
    required this.collapsed,
    required this.ancestorGuides,
  });

  final MiniAppInspectorNode node;
  final bool collapsed;
  final List<bool> ancestorGuides;
}

/// Restrained iOS 27 flat-translucent telemetry micro-pill.
class _HudPill extends StatelessWidget {
  const _HudPill({
    super.key,
    required this.accent,
    required this.child,
    this.neutral = false,
    this.onTap,
  });

  final Color accent;
  final Widget child;
  final bool neutral;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final bg = neutral
        ? (t.isDark ? Colors.white.withValues(alpha: 0.055) : const Color(0x0A0E1E32))
        : accent.withValues(alpha: t.isDark ? 0.15 : 0.10);
    final rim = neutral
        ? (t.isDark ? Colors.white.withValues(alpha: 0.09) : const Color(0x140E1E32))
        : accent.withValues(alpha: t.isDark ? 0.25 : 0.18);

    final pill = Container(
      height: 25,
      padding: const EdgeInsets.symmetric(horizontal: 8.5),
      alignment: Alignment.center,
      decoration: ShapeDecoration(
        color: bg,
        shape: StadiumBorder(side: BorderSide(color: rim, width: 0.5)),
      ),
      child: child,
    );

    if (onTap != null) {
      return GrassBagSpringTap(
        onTap: onTap!,
        borderRadius: 999,
        pressedScale: 0.96,
        child: pill,
      );
    }
    return pill;
  }
}

/// Compact 26pt glass action capsule used in the telemetry HUD & Storage bar.
class _HudActionCapsule extends StatelessWidget {
  const _HudActionCapsule({
    super.key,
    required this.label,
    this.icon,
    this.accent,
    this.destructive = false,
    this.filled = false,
    this.onTap,
  });

  final String label;
  final IconData? icon;
  final Color? accent;
  final bool destructive;
  final bool filled;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final enabled = onTap != null;
    final resolvedAccent = accent ?? (destructive ? t.err : t.primary);

    final Color bg;
    final Color fg;
    final Color rim;
    if (filled) {
      bg = resolvedAccent;
      fg = t.onPrimary;
      rim = Colors.transparent;
    } else if (destructive) {
      bg = t.err.withValues(alpha: t.isDark ? 0.14 : 0.09);
      fg = t.isDark ? Color.lerp(t.err, Colors.white, 0.16)! : t.err;
      rim = t.err.withValues(alpha: t.isDark ? 0.26 : 0.18);
    } else if (accent != null) {
      bg = resolvedAccent.withValues(alpha: t.isDark ? 0.15 : 0.10);
      fg = t.isDark ? Color.lerp(resolvedAccent, Colors.white, 0.22)! : resolvedAccent;
      rim = resolvedAccent.withValues(alpha: t.isDark ? 0.26 : 0.18);
    } else {
      bg = t.isDark ? Colors.white.withValues(alpha: 0.075) : Colors.white.withValues(alpha: 0.78);
      fg = t.text;
      rim = t.isDark ? Colors.white.withValues(alpha: 0.10) : const Color(0x160E1E32);
    }

    final pill = Container(
      height: 26,
      padding: const EdgeInsets.symmetric(horizontal: 9),
      alignment: Alignment.center,
      decoration: ShapeDecoration(
        color: bg,
        shape: StadiumBorder(
          side: rim == Colors.transparent
              ? BorderSide.none
              : BorderSide(color: rim, width: 0.5),
        ),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (icon != null) ...[
            Icon(icon, size: 12, color: fg),
            const SizedBox(width: 4),
          ],
          Text(
            label,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: 11.5,
              fontWeight: FontWeight.w600,
              letterSpacing: -0.1,
              color: fg,
            ),
          ),
        ],
      ),
    );

    if (!enabled) {
      return Opacity(opacity: 0.42, child: pill);
    }
    return GrassBagSpringTap(
      onTap: onTap!,
      borderRadius: 999,
      pressedScale: 0.96,
      child: pill,
    );
  }
}

class _TinyInspectorIconBtn extends StatelessWidget {
  const _TinyInspectorIconBtn({
    super.key,
    required this.icon,
    required this.tooltip,
    required this.color,
    this.onTap,
  });

  final IconData icon;
  final String tooltip;
  final Color color;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final enabled = onTap != null;
    final btn = SizedBox(
      width: 26,
      height: 26,
      child: Icon(
        icon,
        size: 13.5,
        color: enabled ? color : color.withValues(alpha: 0.35),
      ),
    );
    return Tooltip(
      message: tooltip,
      child: enabled
          ? GrassBagSpringTap(
              borderRadius: 7,
              onTap: onTap!,
              child: btn,
            )
          : btn,
    );
  }
}
