import 'dart:math' as math;

/// Maximum nesting depth allowed when sanitizing or rendering SDUI / schema trees.
const int kSduiMaxDepth = 24;

/// Maximum total node/item budget allowed per SDUI tree render pass.
const int kSduiMaxNodes = 512;

/// Maximum URL length accepted for external SDUI links and action URLs.
const int kSduiMaxUrlLength = 2048;

/// Maximum action identifier length accepted for SDUI actions.
const int kSduiMaxActionIdLength = 256;

/// Per-widget structural bounds to prevent main-thread lockups or GPU texture OOM.
const int kSduiMaxTableColumns = 64;
const int kSduiMaxTableRows = 200;
const int kSduiMaxChartSeries = 16;
const int kSduiMaxChartPointsPerSeries = 200;
const int kSduiMaxMarkdownLines = 300;
const int kSduiMaxCodeDiffLines = 400;

/// Synthetic internal node type emitted by [sduiSanitizeNodeTree] when a subtree
/// exceeds depth, cycle, or node budget limits.
const String kSduiTruncatedNodeType = '__sdui_truncated__';

final RegExp _kControlCharsRe = RegExp(r'[\x00-\x1F\x7F]');
final RegExp _kBidiAndZeroWidthControlRe = RegExp(
  r'[\u200E\u200F\u202A-\u202E\u2066-\u2069\uFEFF]',
);
final RegExp _kWhitespaceRe = RegExp(r'\s');
final RegExp _kSchemePrefixRe = RegExp(r'^[a-zA-Z][a-zA-Z0-9+.-]*:');

/// Strictly matches colon-namespaced SDUI action identifiers such as
/// `grassbag:host-capability-details` or `plugin.v1:sync_now` without
/// allowing authority (`://`), query/fragment, whitespace, or script syntax.
final RegExp _kNamespacedActionIdRe = RegExp(
  r'^[a-zA-Z][a-zA-Z0-9._-]*(:[a-zA-Z0-9][a-zA-Z0-9._-]*)+$',
);

/// URI schemes that must never be accepted as a colon-namespaced action ID
/// prefix, even when the rest of the string resembles an identifier.
const Set<String> _kBlockedActionSchemes = {
  'about',
  'android-app',
  'blob',
  'chrome',
  'chrome-extension',
  'cmd',
  'content',
  'data',
  'edge',
  'file',
  'filesystem',
  'ftp',
  'ftps',
  'geo',
  'http',
  'https',
  'intent',
  'itms',
  'itms-apps',
  'jar',
  'javascript',
  'livescript',
  'mailto',
  'market',
  'mms',
  'mocha',
  'ms-settings',
  'safari',
  'shell',
  'sms',
  'smsto',
  'tel',
  'vbscript',
  'view-source',
  'ws',
  'wss',
  'wyciwyg',
};

bool _isSafeNamespacedActionId(String trimmedId) {
  if (!_kNamespacedActionIdRe.hasMatch(trimmedId)) return false;
  final colonIdx = trimmedId.indexOf(':');
  if (colonIdx <= 0) return false;
  final prefix = trimmedId.substring(0, colonIdx).toLowerCase();
  return !_kBlockedActionSchemes.contains(prefix);
}

const Set<String> _kStrictUrlFieldKeys = {
  'url',
  'href',
  'openUrl',
  'targetUrl',
  'redirectUrl',
};

const Set<String> _kInspectableLinkKeys = {
  'url',
  'href',
  'openUrl',
  'targetUrl',
  'redirectUrl',
  'link',
};

/// Safely converts an untyped [Map] (including maps with non-String keys) into a
/// fresh `Map<String, dynamic>`, returning an empty map when [raw] is not a [Map].
Map<String, dynamic> sduiToStringKeyMap(Object? raw) {
  if (raw is! Map) return const <String, dynamic>{};
  final out = <String, dynamic>{};
  for (final entry in raw.entries) {
    out[entry.key.toString()] = entry.value;
  }
  return out;
}

/// Safely converts a [List] of untyped maps into a `List<Map<String, dynamic>>`.
List<Map<String, dynamic>> sduiToMapList(Object? raw) {
  if (raw is! List) return const <Map<String, dynamic>>[];
  final out = <Map<String, dynamic>>[];
  for (final item in raw) {
    if (item is Map) {
      out.add(sduiToStringKeyMap(item));
    }
  }
  return out;
}

/// Parses a finite `double` from dynamic SDUI/schema payloads, falling back when
/// the input is null, non-numeric, `NaN`, or `±Infinity`.
double sduiParseFiniteDouble(Object? raw, {double fallback = 0.0}) {
  final v = raw is num
      ? raw.toDouble()
      : double.tryParse(raw?.toString().trim() ?? '');
  return (v != null && v.isFinite) ? v : fallback;
}

/// Validates and resolves slider bounds for numeric schema fields.
///
/// Returns `null` when bounds are missing, non-finite (`NaN`/`Infinity`),
/// inverted (`min >= max`), or exceed [maxSpan]. When [isInteger] is true,
/// `divisions` is omitted (`null`) whenever `(max - min).round() <= 0` or
/// `> 100` so Flutter `Slider` never receives invalid `divisions <= 0`.
({double min, double max, int? divisions})? sduiResolveSliderBounds({
  required num? minimum,
  required num? maximum,
  required bool isInteger,
  double maxSpan = 100.0,
}) {
  if (minimum == null || maximum == null) return null;
  final lo = minimum.toDouble();
  final hi = maximum.toDouble();
  if (!lo.isFinite || !hi.isFinite || lo >= hi) return null;
  final span = hi - lo;
  if (!span.isFinite || span <= 0.0 || span > maxSpan) return null;
  if (isInteger) {
    final divs = span.round();
    return (
      min: lo,
      max: hi,
      divisions: (divs > 0 && divs <= 100) ? divs : null,
    );
  }
  return (min: lo, max: hi, divisions: null);
}

/// Clamps a raw numeric value into validated finite `[min, max]` slider bounds.
double sduiClampSliderValue(
  Object? rawValue, {
  required double min,
  required double max,
}) {
  final parsed = sduiParseFiniteDouble(rawValue, fallback: min);
  if (parsed < min) return min;
  if (parsed > max) return max;
  return parsed;
}

/// Strictly validates an external URL for SDUI links and actions.
///
/// Only `https` and `http` schemes with a non-empty host, empty userinfo,
/// valid port, and zero control/bidi/whitespace/authority-backslash characters
/// are permitted. Returns the normalized URL string on success or `null` when
/// blocked.
String? sduiSanitizeExternalUrl(String? raw) {
  if (raw == null || raw.isEmpty || raw.length > kSduiMaxUrlLength) {
    return null;
  }
  if (_kControlCharsRe.hasMatch(raw) || _kBidiAndZeroWidthControlRe.hasMatch(raw)) {
    return null;
  }
  final trimmed = raw.trim();
  if (trimmed.isEmpty ||
      trimmed.length > kSduiMaxUrlLength ||
      _kWhitespaceRe.hasMatch(trimmed)) {
    return null;
  }
  // Reject backslashes before query/fragment to prevent authority confusion
  // (e.g. `https://evil.com\@trusted.com`).
  final queryOrFrag = trimmed.indexOf(RegExp(r'[?#]'));
  final head = queryOrFrag >= 0 ? trimmed.substring(0, queryOrFrag) : trimmed;
  if (head.contains('\\')) {
    return null;
  }

  final uri = Uri.tryParse(trimmed);
  if (uri == null || !uri.hasScheme) return null;
  if (uri.scheme != 'https' && uri.scheme != 'http') return null;
  if (!uri.hasAuthority || uri.host.isEmpty || uri.userInfo.isNotEmpty) {
    return null;
  }
  if (_kControlCharsRe.hasMatch(uri.host) ||
      _kWhitespaceRe.hasMatch(uri.host) ||
      uri.host.contains('\\')) {
    return null;
  }
  if (uri.hasPort && (uri.port < 1 || uri.port > 65535)) {
    return null;
  }
  final normalized = uri.toString();
  if (normalized.length > kSduiMaxUrlLength ||
      _kControlCharsRe.hasMatch(normalized)) {
    return null;
  }
  return normalized;
}

/// Returns `true` iff [raw] is a safe `http`/`https` external URL.
bool sduiIsSafeExternalUrl(String? raw) => sduiSanitizeExternalUrl(raw) != null;

/// Validates an SDUI action invocation (`actionId`, optional button metadata, and
/// optional `payload`) against scheme injection and control-character smuggling.
///
/// Returns `null` if safe, or a human-readable Chinese error message if blocked.
String? sduiValidateAction({
  required String actionId,
  Map<String, dynamic>? item,
  Map<String, dynamic>? payload,
}) {
  if (actionId.isEmpty ||
      actionId.length > kSduiMaxActionIdLength ||
      _kControlCharsRe.hasMatch(actionId) ||
      _kBidiAndZeroWidthControlRe.hasMatch(actionId)) {
    return '已拦截不安全动作标识';
  }
  final trimmedId = actionId.trim();
  if (trimmedId.isEmpty) {
    return '已拦截空动作标识';
  }
  if (_kSchemePrefixRe.hasMatch(trimmedId) &&
      !_isSafeNamespacedActionId(trimmedId) &&
      sduiSanitizeExternalUrl(trimmedId) == null) {
    return '已拦截不安全链接协议';
  }

  if (item != null) {
    for (final key in _kStrictUrlFieldKeys) {
      if (!item.containsKey(key) || item[key] == null) continue;
      final val = item[key];
      if (val is! String) {
        return '已拦截非法链接参数';
      }
      if (val.trim().isNotEmpty && sduiSanitizeExternalUrl(val) == null) {
        return '已拦截不安全链接协议';
      }
    }
  }

  if (payload != null) {
    final err = _validatePayloadUrls(
      payload,
      depth: 0,
      ancestors: Set<Object>.identity(),
    );
    if (err != null) return err;
  }
  return null;
}

String? _validatePayloadUrls(
  Object? node, {
  required int depth,
  required Set<Object> ancestors,
}) {
  if (node == null || depth > 8) return null;
  if (node is Map) {
    if (!ancestors.add(node)) return null;
    try {
      for (final entry in node.entries) {
        final key = entry.key.toString();
        final value = entry.value;
        if (_kInspectableLinkKeys.contains(key) && value != null) {
          if (value is String) {
            final trimmed = value.trim();
            final mustBeExternalUrl = _kStrictUrlFieldKeys.contains(key) ||
                _kSchemePrefixRe.hasMatch(trimmed) ||
                _kControlCharsRe.hasMatch(value);
            if (trimmed.isNotEmpty &&
                mustBeExternalUrl &&
                sduiSanitizeExternalUrl(value) == null) {
              return '已拦截不安全链接协议';
            }
          } else if (_kStrictUrlFieldKeys.contains(key)) {
            return '已拦截非法链接参数';
          }
        }
        final nested = _validatePayloadUrls(
          value,
          depth: depth + 1,
          ancestors: ancestors,
        );
        if (nested != null) return nested;
      }
    } finally {
      ancestors.remove(node);
    }
  } else if (node is List) {
    if (!ancestors.add(node)) return null;
    try {
      final limit = math.min(node.length, 256);
      for (var i = 0; i < limit; i++) {
        final nested = _validatePayloadUrls(
          node[i],
          depth: depth + 1,
          ancestors: ancestors,
        );
        if (nested != null) return nested;
      }
    } finally {
      ancestors.remove(node);
    }
  }
  return null;
}

/// Shared mutable render budget passed across recursive SDUI rendering passes.
class SduiRenderBudget {
  SduiRenderBudget({this.maxNodes = kSduiMaxNodes})
      : assert(maxNodes > 0, 'maxNodes must be positive');

  final int maxNodes;
  int _used = 0;

  int get used => _used;
  int get remaining => math.max(0, maxNodes - _used);
  bool get isExhausted => _used >= maxNodes;

  bool tryConsume([int count = 1]) {
    if (count <= 0) return true;
    if (_used + count > maxNodes) return false;
    _used += count;
    return true;
  }
}

/// Performs a bounded, cycle-safe deep copy of dynamic JSON-like structures.
///
/// Prevents [StackOverflowError] and OOM on cyclic references, excessively deep
/// payloads, or giant collections.
dynamic sduiSafeDeepCopy(
  dynamic src, {
  int maxDepth = kSduiMaxDepth,
  int maxNodes = kSduiMaxNodes,
}) {
  final budget = SduiRenderBudget(maxNodes: math.max(1, maxNodes));
  return _deepCopyRec(
    src,
    depth: 0,
    maxDepth: math.max(0, maxDepth),
    budget: budget,
    ancestors: Set<Object>.identity(),
    jsonSafe: false,
  );
}

/// Converts dynamic values into a strictly `jsonEncode`-safe, acyclic, bounded
/// structure (replacing `NaN`/`Infinity` with `null` and unknown objects with
/// their string representation).
dynamic sduiToJsonEncodable(
  dynamic src, {
  int maxDepth = kSduiMaxDepth,
  int maxNodes = kSduiMaxNodes,
}) {
  final budget = SduiRenderBudget(maxNodes: math.max(1, maxNodes));
  return _deepCopyRec(
    src,
    depth: 0,
    maxDepth: math.max(0, maxDepth),
    budget: budget,
    ancestors: Set<Object>.identity(),
    jsonSafe: true,
  );
}

dynamic _deepCopyRec(
  dynamic src, {
  required int depth,
  required int maxDepth,
  required SduiRenderBudget budget,
  required Set<Object> ancestors,
  required bool jsonSafe,
}) {
  if (src == null || src is bool || src is String || src is int) {
    return src;
  }
  if (src is double) {
    if (jsonSafe && !src.isFinite) return null;
    return src;
  }
  if (src is Map) {
    if (depth > maxDepth || !ancestors.add(src)) {
      return <String, dynamic>{};
    }
    try {
      final out = <String, dynamic>{};
      for (final entry in src.entries) {
        if (!budget.tryConsume()) break;
        out[entry.key.toString()] = _deepCopyRec(
          entry.value,
          depth: depth + 1,
          maxDepth: maxDepth,
          budget: budget,
          ancestors: ancestors,
          jsonSafe: jsonSafe,
        );
      }
      return out;
    } finally {
      ancestors.remove(src);
    }
  }
  if (src is List) {
    if (depth > maxDepth || !ancestors.add(src)) {
      return <dynamic>[];
    }
    try {
      final out = <dynamic>[];
      for (final item in src) {
        if (!budget.tryConsume()) break;
        out.add(
          _deepCopyRec(
            item,
            depth: depth + 1,
            maxDepth: maxDepth,
            budget: budget,
            ancestors: ancestors,
            jsonSafe: jsonSafe,
          ),
        );
      }
      return out;
    } finally {
      ancestors.remove(src);
    }
  }
  return jsonSafe ? src.toString() : src;
}

Map<String, dynamic> _truncatedNode(String reason) => <String, dynamic>{
      'type': kSduiTruncatedNodeType,
      'reason': reason,
    };

({String text, bool wasTruncated}) _truncateLines(String raw, int maxLines) {
  if (raw.isEmpty || maxLines <= 0) {
    return (text: '', wasTruncated: raw.isNotEmpty);
  }
  var lines = 1;
  var idx = 0;
  while (idx < raw.length) {
    final nl = raw.indexOf('\n', idx);
    if (nl < 0) return (text: raw, wasTruncated: false);
    if (lines >= maxLines) {
      return (text: raw.substring(0, nl), wasTruncated: true);
    }
    lines++;
    idx = nl + 1;
  }
  return (text: raw, wasTruncated: false);
}

/// Sanitizes an SDUI node tree once in `O(min(N, maxNodes))` time before render.
///
/// Guarantees:
/// - Nesting depth never exceeds [maxDepth] (default [kSduiMaxDepth] = 24).
/// - Total visited nodes and repeated items never exceed [maxNodes] (default [kSduiMaxNodes] = 2000).
/// - In-memory cyclic references are broken immediately via identity tracking.
/// - Every map key is safely normalized to [String].
/// - Oversized tables, charts, markdown, and code diffs are bounded cleanly.
Map<String, dynamic> sduiSanitizeNodeTree(
  Map<String, dynamic> root, {
  int initialDepth = 0,
  int maxDepth = kSduiMaxDepth,
  int maxNodes = kSduiMaxNodes,
}) {
  final safeMaxDepth = math.max(0, maxDepth);
  final safeInitialDepth = initialDepth < 0 ? 0 : initialDepth;
  final budget = SduiRenderBudget(maxNodes: math.max(1, maxNodes));
  return _sanitizeSduiNode(
    root,
    depth: safeInitialDepth,
    maxDepth: safeMaxDepth,
    budget: budget,
    ancestors: Set<Object>.identity(),
  );
}

Map<String, dynamic> _sanitizeSduiNode(
  Map rawNode, {
  required int depth,
  required int maxDepth,
  required SduiRenderBudget budget,
  required Set<Object> ancestors,
}) {
  if (depth > maxDepth) {
    return _truncatedNode('depth');
  }
  if (!ancestors.add(rawNode)) {
    return _truncatedNode('cycle');
  }
  try {
    if (!budget.tryConsume()) {
      return _truncatedNode('budget');
    }

    final out = sduiToStringKeyMap(rawNode);
    final type = out['type']?.toString() ?? 'text';

    switch (type) {
      case 'column':
      case 'row':
      case 'card':
      case 'section':
        final rawChildren = out['children'];
        if (rawChildren is List) {
          final sanitizedChildren = <Map<String, dynamic>>[];
          for (final item in rawChildren) {
            if (item is! Map) continue;
            if (budget.used >= budget.maxNodes) {
              sanitizedChildren.add(_truncatedNode('budget'));
              break;
            }
            sanitizedChildren.add(
              _sanitizeSduiNode(
                item,
                depth: depth + 1,
                maxDepth: maxDepth,
                budget: budget,
                ancestors: ancestors,
              ),
            );
          }
          out['children'] = sanitizedChildren;
        } else {
          out['children'] = const <Map<String, dynamic>>[];
        }
        return out;

      case 'tabs':
        final rawItems = out['items'];
        if (rawItems is List) {
          final sanitizedTabs = <Map<String, dynamic>>[];
          var truncatedCount = 0;
          for (var i = 0; i < rawItems.length; i++) {
            final rawTab = rawItems[i];
            if (rawTab is! Map) continue;
            if (!budget.tryConsume()) {
              truncatedCount = rawItems.length - i;
              break;
            }
            final tabMap = sduiToStringKeyMap(rawTab);
            final rawChild = tabMap['child'];
            if (rawChild is Map) {
              tabMap['child'] = _sanitizeSduiNode(
                rawChild,
                depth: depth + 1,
                maxDepth: maxDepth,
                budget: budget,
                ancestors: ancestors,
              );
            } else {
              tabMap.remove('child');
            }
            sanitizedTabs.add(tabMap);
          }
          out['items'] = sanitizedTabs;
          if (truncatedCount > 0) {
            out['_sduiTruncatedCount'] = truncatedCount;
          }
        } else {
          out['items'] = const <Map<String, dynamic>>[];
        }
        return out;

      case 'kv_list':
        final rawItems = out['items'];
        if (rawItems is List) {
          final items = <Map<String, dynamic>>[];
          var truncatedCount = 0;
          for (var i = 0; i < rawItems.length; i++) {
            final item = rawItems[i];
            if (item is! Map) continue;
            if (!budget.tryConsume()) {
              truncatedCount = rawItems.length - i;
              break;
            }
            items.add(sduiToStringKeyMap(item));
          }
          out['items'] = items;
          if (truncatedCount > 0) {
            out['_sduiTruncatedCount'] = truncatedCount;
          }
        } else {
          out['items'] = const <Map<String, dynamic>>[];
        }
        return out;

      case 'actions':
        final rawItems = out['items'];
        if (rawItems is List) {
          final items = <Map<String, dynamic>>[];
          var truncatedCount = 0;
          for (var i = 0; i < rawItems.length; i++) {
            final item = rawItems[i];
            if (item is! Map) continue;
            if (!budget.tryConsume()) {
              truncatedCount = rawItems.length - i;
              break;
            }
            final actionMap = sduiToStringKeyMap(item);
            if (actionMap['payload'] is Map) {
              actionMap['payload'] = sduiSafeDeepCopy(
                actionMap['payload'],
                maxDepth: math.min(maxDepth, 12),
                maxNodes: 256,
              );
            }
            items.add(actionMap);
          }
          out['items'] = items;
          if (truncatedCount > 0) {
            out['_sduiTruncatedCount'] = truncatedCount;
          }
        } else {
          out['items'] = const <Map<String, dynamic>>[];
        }
        return out;

      case 'button':
        if (out['payload'] is Map) {
          out['payload'] = sduiSafeDeepCopy(
            out['payload'],
            maxDepth: math.min(maxDepth, 12),
            maxNodes: 256,
          );
        }
        return out;

      case 'table':
        final rawCols = out['columns'];
        final cols = <String>[];
        var truncatedCols = 0;
        if (rawCols is List) {
          final colLimit = math.min(rawCols.length, kSduiMaxTableColumns);
          for (var i = 0; i < colLimit; i++) {
            cols.add(rawCols[i]?.toString() ?? '');
          }
          if (rawCols.length > colLimit) {
            truncatedCols = rawCols.length - colLimit;
          }
        }
        final rawRows = out['rows'];
        final rows = <List<String>>[];
        var truncatedRows = 0;
        if (rawRows is List) {
          for (var i = 0; i < rawRows.length; i++) {
            final r = rawRows[i];
            if (r is! List) continue;
            if (rows.length >= kSduiMaxTableRows || !budget.tryConsume()) {
              truncatedRows = rawRows.length - i;
              break;
            }
            final limit = math.min(r.length, kSduiMaxTableColumns);
            rows.add([
              for (var j = 0; j < limit; j++) r[j]?.toString() ?? '',
            ]);
          }
        }
        out['columns'] = cols;
        out['rows'] = rows;
        if (truncatedRows > 0 || truncatedCols > 0) {
          out['_sduiTruncatedRows'] = truncatedRows;
          out['_sduiTruncatedCols'] = truncatedCols;
          out['_sduiTruncatedCount'] = truncatedRows + truncatedCols;
        }
        return out;

      case 'chart':
        final rawSeries = out['series'];
        if (rawSeries is List) {
          final seriesOut = <Map<String, dynamic>>[];
          for (final s in rawSeries) {
            if (s is! Map) continue;
            if (seriesOut.length >= kSduiMaxChartSeries) break;
            final sMap = sduiToStringKeyMap(s);
            final rawPoints = sMap['points'];
            final ptsOut = <Map<String, dynamic>>[];
            if (rawPoints is List) {
              for (final p in rawPoints) {
                if (p is! Map) continue;
                if (ptsOut.length >= kSduiMaxChartPointsPerSeries) break;
                if (!budget.tryConsume()) break;
                ptsOut.add(sduiToStringKeyMap(p));
              }
            }
            sMap['points'] = ptsOut;
            seriesOut.add(sMap);
          }
          out['series'] = seriesOut;
        } else {
          out['series'] = const <Map<String, dynamic>>[];
        }
        return out;

      case 'markdown':
        final raw = out['value']?.toString() ?? '';
        final truncated = _truncateLines(raw, kSduiMaxMarkdownLines);
        if (truncated.wasTruncated) {
          out['value'] = truncated.text;
          out['_sduiTruncatedLines'] = true;
        }
        return out;

      case 'code_diff':
        final raw = out['diff']?.toString() ?? '';
        final truncated = _truncateLines(raw, kSduiMaxCodeDiffLines);
        if (truncated.wasTruncated) {
          out['diff'] = truncated.text;
          out['_sduiTruncatedLines'] = true;
        }
        return out;

      case 'schema_form':
        out['schema'] = out['schema'] is Map
            ? sduiSafeDeepCopy(
                out['schema'],
                maxDepth: maxDepth,
                maxNodes: math.max(128, budget.maxNodes - budget.used),
              )
            : const <String, dynamic>{};
        out['values'] = out['values'] is Map
            ? sduiSafeDeepCopy(
                out['values'],
                maxDepth: maxDepth,
                maxNodes: math.max(128, budget.maxNodes - budget.used),
              )
            : const <String, dynamic>{};
        return out;

      default:
        return out;
    }
  } finally {
    ancestors.remove(rawNode);
  }
}
