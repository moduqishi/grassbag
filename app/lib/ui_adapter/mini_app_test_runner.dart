import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/widgets.dart';

import '../state/app_state.dart';
import '../ui/features/mini_app_import_diagnostics.dart';
import 'mini_app_capabilities.dart';
import 'mini_app_permissions.dart';
import 'mini_app_registry.dart';
import 'mini_app_edit_scope.dart';
import 'mini_app_skill_registry.dart';
import 'mini_app_theme.dart';
import 'scripting_package_importer.dart';
import 'scripting_modules.dart';
import 'scripting_parser.dart';
import 'scripting_runtime.dart';
import 'ui_protocol.dart';

export '../ui/features/mini_app_import_diagnostics.dart'
    show
        MiniAppHotRepairCategory,
        MiniAppHotRepairDiagnostics,
        MiniAppHotRepairFrame,
        MiniAppHotRepairIssue,
        MiniAppHotRepairSeverity,
        MiniAppHotRepairSnapshot;

/// Single automated test check item produced by [GbMiniAppTestRunner].
@immutable
class GbMiniAppTestCheck {
  const GbMiniAppTestCheck({
    required this.id,
    required this.stage,
    required this.title,
    required this.status,
    required this.detail,
    this.file,
    this.line,
    this.column,
  });

  final String id;

  /// `'syntax'` | `'runtime'` | `'ui'` | `'skill'` | `'custom_test'`
  final String stage;
  final String title;

  /// `'pass'` | `'warn'` | `'fail'`
  final String status;
  final String detail;
  final String? file;
  final int? line;
  final int? column;

  bool get isFail => status == 'fail';
  bool get isWarn => status == 'warn';
  bool get isPass => status == 'pass';

  Map<String, dynamic> toJson() => <String, dynamic>{
        'id': id,
        'stage': stage,
        'title': title,
        'status': status,
        'detail': detail,
        if (file != null) 'file': file,
        if (line != null) 'line': line,
        if (column != null) 'column': column,
      };
}

/// Complete structured report from a 3-stage headless Mini-App automated test run:
/// 1) Static AST / JSON / relative import / banned-DOM checks
/// 2) Isolated headless runtime boot + render tree + UI outline + custom `runTests()`
/// 3) Registered AI Skill manifest & handler export checks
@immutable
class GbMiniAppTestReport {
  const GbMiniAppTestReport({
    required this.appId,
    required this.appName,
    required this.passed,
    required this.score,
    required this.checks,
    required this.syntaxErrors,
    required this.runtimeErrors,
    required this.consoleErrors,
    required this.renderedNodeCount,
    required this.interactiveCount,
    required this.uiOutline,
    required this.discoveredSkills,
    required this.elapsedMs,
    required this.testedAtMs,
    this.hotRepair,
  });

  final String appId;
  final String appName;
  final bool passed;
  final int score;
  final List<GbMiniAppTestCheck> checks;
  final List<String> syntaxErrors;
  final List<String> runtimeErrors;
  final List<String> consoleErrors;
  final int renderedNodeCount;
  final int interactiveCount;
  final String uiOutline;
  final List<GbMiniAppSkillSpec> discoveredSkills;
  final int elapsedMs;
  final int testedAtMs;
  final MiniAppHotRepairSnapshot? hotRepair;

  int get failCount => checks.where((c) => c.isFail).length;
  int get warnCount => checks.where((c) => c.isWarn).length;
  bool get cleanPass => passed && warnCount == 0;
  String get statusLabel => !passed ? '自测未通过' : cleanPass ? '自测通过' : '自测有 $warnCount 项警告';
  int get passCount => checks.where((c) => c.isPass).length;

  Map<String, dynamic> toJson() => <String, dynamic>{
        'appId': appId,
        'appName': appName,
        'passed': passed,
        'score': score,
        'passCount': passCount,
        'warnCount': warnCount,
        'failCount': failCount,
        'checks': [for (final c in checks) c.toJson()],
        'syntaxErrors': syntaxErrors,
        'runtimeErrors': runtimeErrors,
        'consoleErrors': consoleErrors,
        'renderedNodeCount': renderedNodeCount,
        'interactiveCount': interactiveCount,
        'uiOutline': uiOutline,
        'discoveredSkills': [for (final s in discoveredSkills) s.toJson()],
        'elapsedMs': elapsedMs,
        'testedAtMs': testedAtMs,
        if (hotRepair != null) 'hotRepair': hotRepair!.toJson(),
      };

  /// Formats a crisp, token-efficient feedback block for AI self-healing / auto-fix loops.
  String toAiFeedbackMarkdown() {
    final sb = StringBuffer();
    sb.writeln(
      '### 自动化测试报告：${passed && !cleanPass ? '有警告' : passed ? '通过' : '未通过'}（评分 $score/100 · 通过 $passCount / 警告 $warnCount / 失败 $failCount · 耗时 ${elapsedMs}ms）',
    );
    if (syntaxErrors.isNotEmpty) {
      sb.writeln('\n#### 静态语法与模块错误');
      for (final e in syntaxErrors.take(12)) {
        sb.writeln('- $e');
      }
    }
    if (runtimeErrors.isNotEmpty) {
      sb.writeln('\n#### 运行时 / 渲染错误');
      for (final e in runtimeErrors.take(10)) {
        sb.writeln('- $e');
      }
    }
    if (consoleErrors.isNotEmpty) {
      sb.writeln('\n#### 控制台报错日志');
      for (final e in consoleErrors.take(8)) {
        sb.writeln('- $e');
      }
    }
    final failedChecks = checks.where((c) => c.isFail || c.isWarn).toList();
    if (failedChecks.isNotEmpty) {
      sb.writeln('\n#### 待修复/待优化检查项');
      for (final c in failedChecks.take(12)) {
        final path = [c.file, c.line, c.column].whereType<Object>().join(':');
        final loc = c.file != null ? ' ($path)' : '';
        sb.writeln('- [${c.isFail ? "FAIL" : "WARN"}] ${c.title}$loc：${c.detail}');
      }
    }
    if (uiOutline.trim().isNotEmpty) {
      sb.writeln('\n#### 实时渲染 UI 树摘要（共 $renderedNodeCount 节点，$interactiveCount 个交互控件）');
      sb.writeln('```text');
      sb.writeln(uiOutline.trim());
      sb.writeln('```');
    }
    final repair = hotRepair;
    if (repair != null && !repair.healthy && repair.suggestedFixes.isNotEmpty) {
      sb.writeln('\n#### GrassBag.hotRepair 兼容修复建议');
      if (repair.missingSymbols.isNotEmpty) {
        sb.writeln('- 缺失符号：${repair.missingSymbols.map((s) => '`$s`').join('、')}');
      }
      if (repair.missingApis.isNotEmpty) {
        sb.writeln('- 缺失/不兼容 API：${repair.missingApis.map((s) => '`$s`').join('、')}');
      }
      for (final fix in repair.suggestedFixes.take(6)) {
        sb.writeln('- $fix');
      }
    }
    return sb.toString().trim();
  }
}

/// Deterministic headless automated test & diagnostic suite for GrassBag Mini-Apps.
/// Immutable review data stays local and is never included in the tool reply.
typedef MiniAppBuildReview = ({
  GbMiniAppPackage? previous,
  GbMiniAppPackage candidate,
  GbMiniAppTestReport report,
  List<String> changed,
  List<String> deleted,
});
typedef MiniAppBuildApproval = Future<bool> Function(MiniAppBuildReview proposal);

/// The model receives only an opaque handle after preflight. Approval consumes
/// one exact, already-tested candidate; a second request cannot replace code
/// under the reviewer's feet. Drafts never enter SharedPreferences or DSH files.
class MiniAppReviewQueue {
  MiniAppReviewQueue({this.ttl = const Duration(minutes: 3)});

  final Duration ttl;
  final _pending = <String, ({MiniAppBuildReview review, bool Function()? current, Timer expiry, bool direct})>{};

  String remember(MiniAppBuildReview review, bool Function()? current, {bool direct = false}) {
    while (_pending.length >= 3) {
      _pending.remove(_pending.keys.first)?.expiry.cancel();
    }
    final rng = math.Random.secure();
    final id = base64UrlEncode(List<int>.generate(18, (_) => rng.nextInt(256)));
    final expiry = Timer(ttl, () => _pending.remove(id));
    _pending[id] = (review: review, current: current, expiry: expiry, direct: direct);
    return id;
  }

  ({MiniAppBuildReview review, bool direct})? take(String id) {
    final entry = _pending.remove(id);
    entry?.expiry.cancel();
    return entry == null || entry.current?.call() == false ? null : (review: entry.review, direct: entry.direct);
  }

  void clear() {
    for (final entry in _pending.values) {
      entry.expiry.cancel();
    }
    _pending.clear();
  }
}

/// Derived from the bridge's registered definitions, never from a generic HTTP OK.
class MiniAppToolAccess {
  const MiniAppToolAccess(this.message, {this.tools = const {}});
  final Set<String> tools;
  final String message;
  bool get canBuild => tools.containsAll({'miniapp_list', 'miniapp_build', 'miniapp_inspect'});
  bool get canInvoke => tools.containsAll({'miniapp_list', 'miniapp_call_skill'});
  bool get canHotPreview => tools.contains('miniapp_preview_push');

  String get invocationMessage =>
      !canInvoke && tools.isNotEmpty ? '当前连接未提供技能调用工具，请更新插件。' : message;

  factory MiniAppToolAccess.fromResponse(Map<String, dynamic> response) {
    final caps = response['capabilities'];
    final proto = caps is Map ? caps['protocol'] : null;
    if (response['ok'] != true || caps is! Map || (proto != 2 && proto != 3)) {
      return const MiniAppToolAccess('未检测到新版工具。请更新 App 或电脑端插件，也可以先复制需求。');
    }
    if (caps['ready'] != true) {
      return MiniAppToolAccess(switch (caps['reason']) {
        'ambiguous' => '有多个窗口连接，请只保留要操作的设备或窗口。',
        'offline' => '设备尚未就绪，请在前台重新连接。',
        _ => '小程序工具未就绪，请更新 App 和插件后重试。',
      });
    }
    final names = caps['tools'];
    final tools = names is List ? names.whereType<String>().toSet() : <String>{};
    return MiniAppToolAccess(
      tools.containsAll({'miniapp_list', 'miniapp_build', 'miniapp_inspect'})
          ? '可以在设备上试用草稿。只有你确认后才保存。'
          : '当前连接未提供完整创作工具，请更新插件。',
      tools: tools,
    );
  }
}

typedef MiniAppSkillApproval = Future<bool> Function(
  GbMiniAppSkillSpec skill,
  Map<String, dynamic> args,
);

class GbMiniAppTestRunner {
  const GbMiniAppTestRunner._();

  static const Set<String> _interactiveTags = <String>{
    'Button',
    'Toggle',
    'TextField',
    'SecureField',
    'TextEditor',
    'SearchBar',
    'Slider',
    'Stepper',
    'Picker',
    'SegmentedControl',
    'DatePicker',
    'ColorPicker',
    'NavigationLink',
    'Link',
    'ShareLink',
    'Menu',
    'Chips',
    'RatingStars',
  };

  static final RegExp _bannedDomTagRe = RegExp(
    r'<\s*(div|span|p|h1|h2|h3|input|button|ul|li|table|form|a|img)\b',
  );
  static final RegExp _bannedDomApiRe = RegExp(
    r'\b(document\.(?:getElementById|querySelector|createElement|body)|window\.alert)\b',
  );
  static final RegExp _previewSessionIdRe = RegExp(r'^[A-Za-z0-9][A-Za-z0-9._:-]{0,63}$');

  /// Maximum concurrent transient preview sessions retained in memory (LRU evicted).
  static const int maxTransientPreviewSessions = 8;

  /// Maximum console log entries returned per transient preview push.
  static const int maxTransientConsoleLogs = 30;

  /// Maximum total serialized UTF-8 byte budget per transient preview session (512 KiB).
  static const int maxTransientStorageBytes = 512 * 1024;

  /// Idle TTL after which transient preview sessions are lazily evicted.
  static const Duration transientPreviewSessionTtl = Duration(minutes: 15);

  static const int _maxTransientStorageKeys = 256;
  static const int _maxLayoutWarnings = 16;

  static DateTime Function() _transientClock = DateTime.now;

  static final LinkedHashMap<String, _TransientPreviewSessionEntry>
      _transientPreviewStorage =
      LinkedHashMap<String, _TransientPreviewSessionEntry>();

  /// Last transient preview package constructed by [runTransientPreviewPush],
  /// exposed for deterministic verification of merged metadata & theme.
  @visibleForTesting
  static GbMiniAppPackage? debugLastTransientPreviewPackage;

  /// Overrides the clock used for transient preview TTL eviction in unit tests.
  @visibleForTesting
  static void setTransientPreviewClockForTest(DateTime Function()? clock) {
    _transientClock = clock ?? DateTime.now;
  }

  static void _evictExpiredTransientSessions([DateTime? now]) {
    if (_transientPreviewStorage.isEmpty) return;
    final current = now ?? _transientClock();
    final expired = <String>[];
    for (final entry in _transientPreviewStorage.entries) {
      if (current.difference(entry.value.lastAccessedAt) >=
          transientPreviewSessionTtl) {
        expired.add(entry.key);
      }
    }
    for (final key in expired) {
      _transientPreviewStorage.remove(key);
    }
  }

  /// Clears isolated ephemeral memory storage for a single transient preview session.
  static void clearTransientPreviewSession(String previewSessionId) {
    _transientPreviewStorage.remove(previewSessionId);
  }

  /// Clears all isolated ephemeral memory storage for transient preview sessions.
  static void clearAllTransientPreviewSessions() {
    _transientPreviewStorage.clear();
    debugLastTransientPreviewPackage = null;
  }

  /// Exposes active transient preview session count for unit testing & diagnostics.
  @visibleForTesting
  static int get transientPreviewSessionCount {
    _evictExpiredTransientSessions();
    return _transientPreviewStorage.length;
  }

  /// Returns an isolated snapshot of a transient preview session's memory storage.
  @visibleForTesting
  static Map<String, Object?>? debugTransientPreviewStorage(String previewSessionId) {
    _evictExpiredTransientSessions();
    final entry = _transientPreviewStorage[previewSessionId];
    if (entry == null) return null;
    return Map<String, Object?>.unmodifiable(
      _cloneTransientValue(entry.store) as Map<String, Object?>,
    );
  }

  /// Returns tracked byte usage of a transient preview session's memory storage.
  @visibleForTesting
  static int? debugTransientPreviewStorageBytes(String previewSessionId) {
    _evictExpiredTransientSessions();
    return _transientPreviewStorage[previewSessionId]?.totalBytes;
  }

  static _TransientPreviewSessionEntry _acquireTransientStorage(
    String sessionId, {
    required bool resetStorage,
  }) {
    final now = _transientClock();
    _evictExpiredTransientSessions(now);
    if (resetStorage) {
      _transientPreviewStorage.remove(sessionId);
    }
    final existing = _transientPreviewStorage.remove(sessionId);
    final entry = existing ??
        _TransientPreviewSessionEntry(
          store: <String, Object?>{},
          lastAccessedAt: now,
        );
    entry.lastAccessedAt = now;
    _transientPreviewStorage[sessionId] = entry;
    while (_transientPreviewStorage.length > maxTransientPreviewSessions) {
      _transientPreviewStorage.remove(_transientPreviewStorage.keys.first);
    }
    return entry;
  }

  static int _estimateTransientEntryBytes(String key, Object? value) {
    final keyBytes = utf8.encode(key).length;
    try {
      return keyBytes + utf8.encode(jsonEncode(value)).length;
    } catch (_) {
      return keyBytes + utf8.encode(value.toString()).length;
    }
  }

  static Map<String, dynamic> _cloneThemeMap(
    Map<Object?, Object?> raw, {
    int depth = 0,
  }) {
    if (depth > 16) return <String, dynamic>{};
    final out = <String, dynamic>{};
    var count = 0;
    for (final entry in raw.entries) {
      if (++count > 256) break;
      final key = entry.key?.toString();
      if (key == null || key.isEmpty) continue;
      out[key] = _cloneThemeValue(entry.value, depth: depth + 1);
    }
    return out;
  }

  static dynamic _cloneThemeValue(Object? value, {int depth = 0}) {
    if (depth > 16 ||
        value == null ||
        value is bool ||
        value is num ||
        value is String) {
      return value;
    }
    if (value is Map) {
      return _cloneThemeMap(value, depth: depth + 1);
    }
    if (value is List) {
      return <dynamic>[
        for (final item in value.take(256))
          _cloneThemeValue(item, depth: depth + 1),
      ];
    }
    return value.toString();
  }

  static Map<String, dynamic> _mergeThemeMaps(
    Map<String, dynamic> base,
    Map<String, dynamic> override, {
    int depth = 0,
  }) {
    final merged = _cloneThemeMap(base, depth: depth);
    if (depth > 16) return merged;
    for (final entry in override.entries) {
      final existing = merged[entry.key];
      final incoming = entry.value;
      if (existing is Map && incoming is Map) {
        merged[entry.key] = _mergeThemeMaps(
          _cloneThemeMap(existing, depth: depth + 1),
          _cloneThemeMap(incoming, depth: depth + 1),
          depth: depth + 1,
        );
      } else {
        merged[entry.key] = _cloneThemeValue(incoming, depth: depth + 1);
      }
    }
    return merged;
  }

  static Object? _cloneTransientValue(Object? value, {int depth = 0}) {
    if (depth > 24 || value == null || value is bool || value is num || value is String) {
      return value;
    }
    if (value is List) {
      return <Object?>[
        for (final item in value.take(2048)) _cloneTransientValue(item, depth: depth + 1),
      ];
    }
    if (value is Map) {
      final out = <String, Object?>{};
      var count = 0;
      for (final e in value.entries) {
        if (++count > 1024) break;
        out[e.key.toString()] = _cloneTransientValue(e.value, depth: depth + 1);
      }
      return out;
    }
    return value.toString();
  }

  static Map<String, Object?> _buildTransientStorageApi(
    _TransientPreviewSessionEntry entry, {
    void Function(String message)? onDiagnosticError,
  }) {
    final store = entry.store;

    Object? getFn(List<Object?> args) {
      final key = args.isNotEmpty ? args[0]?.toString() ?? '' : '';
      if (key.isEmpty) return null;
      return _cloneTransientValue(store[key]);
    }

    Object? setFn(List<Object?> args) {
      final key = args.isNotEmpty ? args[0]?.toString() ?? '' : '';
      if (key.isEmpty) return false;
      final val = args.length > 1 ? _cloneTransientValue(args[1]) : null;
      if (val == null) {
        if (store.containsKey(key)) {
          final oldBytes = _estimateTransientEntryBytes(key, store.remove(key));
          entry.totalBytes = math.max(0, entry.totalBytes - oldBytes);
        }
        return true;
      }
      final hadKey = store.containsKey(key);
      if (!hadKey && store.length >= _maxTransientStorageKeys) {
        onDiagnosticError?.call(
          '瞬态预览 Storage 超出单会话 $_maxTransientStorageKeys 键上限，已拒绝写入键 "$key"',
        );
        return false;
      }
      final oldBytes = hadKey ? _estimateTransientEntryBytes(key, store[key]) : 0;
      final newBytes = _estimateTransientEntryBytes(key, val);
      final nextTotalBytes = math.max(0, entry.totalBytes - oldBytes) + newBytes;
      if (nextTotalBytes > maxTransientStorageBytes) {
        onDiagnosticError?.call(
          '瞬态预览 Storage 超出单会话 ${maxTransientStorageBytes ~/ 1024} KiB 字节上限，'
          '已拒绝写入键 "$key"（预计 $nextTotalBytes B > $maxTransientStorageBytes B）',
        );
        return false;
      }
      store[key] = val;
      entry.totalBytes = nextTotalBytes;
      return true;
    }

    Object? removeFn(List<Object?> args) {
      final key = args.isNotEmpty ? args[0]?.toString() ?? '' : '';
      if (key.isEmpty) return false;
      if (!store.containsKey(key)) return false;
      final oldBytes = _estimateTransientEntryBytes(key, store.remove(key));
      entry.totalBytes = math.max(0, entry.totalBytes - oldBytes);
      return true;
    }

    return <String, Object?>{
      'get': ScriptingHostFunction.sync(getFn),
      'getItem': ScriptingHostFunction.sync(getFn),
      'set': ScriptingHostFunction.sync(setFn),
      'setItem': ScriptingHostFunction.sync(setFn),
      'remove': ScriptingHostFunction.sync(removeFn),
      'removeItem': ScriptingHostFunction.sync(removeFn),
      'contains': ScriptingHostFunction.sync((args) {
        final key = args.isNotEmpty ? args[0]?.toString() ?? '' : '';
        return key.isNotEmpty && store.containsKey(key);
      }),
      'keys': ScriptingHostFunction.sync((_) => store.keys.toList()),
      'clear': ScriptingHostFunction.sync((_) {
        store.clear();
        entry.totalBytes = 0;
        return true;
      }),
    };
  }

  static void _collectPreviewLayoutWarnings(
    ScriptingVNode node,
    List<String> warnings, {
    String? ancestorCardTag,
    List<int>? visited,
  }) {
    final counter = visited ?? <int>[0];
    if (warnings.length >= _maxLayoutWarnings || counter[0] >= 512) return;
    counter[0]++;
    const cardTags = <String>{'Card', 'Section', 'GroupBox'};
    var nextCardTag = ancestorCardTag;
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
        nextCardTag = node.tag;
      }
    }
    for (final child in node.children) {
      if (warnings.length >= _maxLayoutWarnings || counter[0] >= 512) break;
      if (child is ScriptingVNode) {
        _collectPreviewLayoutWarnings(
          child,
          warnings,
          ancestorCardTag: nextCardTag,
          visited: counter,
        );
      }
    }
  }

  /// Transient, strictly sandboxed hot-preview executor for DSH `miniapp:v3`
  /// `miniapp_preview_push` RPCs.
  ///
  /// Guarantees:
  /// - Never writes to [GbMiniAppRegistry].
  /// - Never reads or writes persisted Storage, filesystem, or Keychain.
  /// - Enforces `restrictedPreview: true` and `validationOnly: true`.
  /// - Retains isolated in-memory Storage per `previewSessionId` (LRU cap = 8).
  static Future<Map<String, dynamic>> runTransientPreviewPush(
    Map<String, dynamic> payload, {
    Duration runtimeTimeout = const Duration(seconds: 6),
  }) async {
    final sw = Stopwatch()..start();
    final rawSessionId = payload['previewSessionId'];
    final String sessionId;
    if (rawSessionId == null || (rawSessionId is String && rawSessionId.trim().isEmpty)) {
      sessionId = 'pv_${DateTime.now().microsecondsSinceEpoch}';
    } else if (rawSessionId is String && _previewSessionIdRe.hasMatch(rawSessionId.trim())) {
      sessionId = rawSessionId.trim();
    } else {
      return <String, dynamic>{
        'ok': false,
        'code': 'invalid_preview_session_id',
        'previewSessionId': '',
        'renderMs': sw.elapsedMilliseconds,
        'consoleLogs': const <Map<String, dynamic>>[],
        'layoutWarnings': const <String>[],
        'uiOutline': '',
        'errors': const <String>['previewSessionId 仅允许字母、数字与 . _ : -，且长度须在 1-64 字符之间'],
        'previewActive': false,
        'transient': true,
      };
    }

    Map<String, dynamic> failResult(
      List<String> errors, {
      String? code,
      List<Map<String, dynamic>> consoleLogs = const <Map<String, dynamic>>[],
      List<String> layoutWarnings = const <String>[],
      String uiOutline = '',
      int renderedNodeCount = 0,
      int interactiveCount = 0,
      Map<String, String> sourceFiles = const <String, String>{},
      String entryFile = 'index.tsx',
      String appName = '瞬态热预览',
    }) {
      final snapshot = MiniAppHotRepairDiagnostics.analyze(
        appId: '__transient_preview__$sessionId',
        appName: appName,
        entryFile: entryFile,
        files: sourceFiles,
        syntaxErrors: code == 'syntax_error' || code == 'invalid_manifest'
            ? errors
            : const <String>[],
        runtimeErrors: code == 'syntax_error' || code == 'invalid_manifest'
            ? const <String>[]
            : errors,
        consoleErrors: <String>[
          for (final log in consoleLogs)
            if (log['level'] == 'error' && log['message'] != null)
              log['message'].toString(),
        ],
        uiOutline: uiOutline,
      );
      return <String, dynamic>{
        'ok': false,
        if (code != null) 'code': code,
        'previewSessionId': sessionId,
        'renderMs': sw.elapsedMilliseconds,
        'consoleLogs': consoleLogs,
        'layoutWarnings': layoutWarnings,
        'uiOutline': uiOutline,
        'errors': errors,
        'renderedNodeCount': renderedNodeCount,
        'interactiveCount': interactiveCount,
        'previewActive': false,
        'transient': true,
        'hotRepair': snapshot.toJson(),
      };
    }

    final rawFiles = payload['files'];
    if (rawFiles is! Map || rawFiles.isEmpty || rawFiles.length > 256) {
      return failResult(
        const <String>['files 必须是非空相对路径映射对象，最多 256 个文件'],
        code: 'invalid_files',
      );
    }

    final files = <String, String>{};
    final seenLower = <String>{};
    var totalBytes = 0;
    for (final entry in rawFiles.entries) {
      final k = entry.key;
      final v = entry.value;
      if (k is! String || !isSafeScriptingPath(k) || v is! String) {
        return failResult(
          <String>['非法文件路径或非文本源码：${k.toString()}'],
          code: 'invalid_files',
        );
      }
      final lower = k.toLowerCase();
      if (!seenLower.add(lower)) {
        return failResult(
          <String>['存在大小写冲突的重复路径：$k'],
          code: 'duplicate_path',
        );
      }
      final fileBytes = utf8.encode(v).length;
      if (fileBytes > 2 * 1024 * 1024) {
        return failResult(
          <String>['单文件超出 2 MiB 预览上限：$k'],
          code: 'file_too_large',
        );
      }
      totalBytes += fileBytes;
      if (totalBytes > 8 * 1024 * 1024) {
        return failResult(
          const <String>['预览项目总大小超出 8 MiB 上限'],
          code: 'payload_too_large',
        );
      }
      files[k] = v;
    }

    Map<String, dynamic> meta = <String, dynamic>{};
    if (files.containsKey('script.json')) {
      try {
        final decoded = jsonDecode(files['script.json']!);
        if (decoded is! Map) {
          return failResult(const <String>['script.json:1:1 应为 JSON 对象'], code: 'invalid_manifest');
        }
        meta = Map<String, dynamic>.from(decoded);
      } catch (e) {
        return failResult(<String>['script.json: JSON 语法错误 ($e)'], code: 'invalid_manifest');
      }
    }

    final rawEntry = payload['entryFile']?.toString().trim() ?? '';
    final declaredEntry = (meta['entryFile'] ?? meta['entry'])?.toString().trim() ?? '';
    final resolvedEntry = (rawEntry.isNotEmpty
            ? rawEntry
            : (declaredEntry.isNotEmpty ? declaredEntry : 'index.tsx'))
        .replaceFirst(RegExp(r'^\./'), '');

    if (!isScriptModule(resolvedEntry) ||
        files[resolvedEntry]?.trim().isNotEmpty != true ||
        ScriptingPackageImporter.isExtensionOnly(resolvedEntry)) {
      return failResult(
        <String>['入口 $resolvedEntry 不存在、为空或仅能作为系统扩展'],
        code: 'invalid_entry_file',
      );
    }

    final errors = <String>[];
    for (final entry in files.entries) {
      final path = entry.key;
      final src = entry.value;
      final lower = path.toLowerCase();
      if (src.startsWith('data:') && src.length > 256) continue;
      if (lower.endsWith('.json') && lower != 'script.json') {
        try {
          final jsonText = (lower == 'tsconfig.json' || lower == 'jsconfig.json')
              ? _stripJsoncComments(src)
              : src;
          jsonDecode(jsonText);
        } catch (e) {
          errors.add('$path: JSON 语法错误 ($e)');
        }
        continue;
      }
      if (isScriptModule(lower)) {
        try {
          final program = ScriptingParser.parse(src);
          for (final issue in scriptingDependencyIssues(program, path, files)) {
            if (issue.missing) {
              errors.add('$path:${issue.line}:${issue.column} ${issue.message}');
            }
          }
        } catch (e) {
          errors.add('$path: $e');
        }
        final domApi = _bannedDomApiRe.firstMatch(src);
        if (domApi != null) {
          errors.add('$path: 不支持的浏览器 DOM API "${domApi.group(1)}"');
        }
      }
    }
    if (errors.isNotEmpty) {
      return failResult(
        errors,
        code: 'syntax_error',
        sourceFiles: files,
        entryFile: resolvedEntry,
      );
    }

    final captureTelemetry = payload['captureTelemetry'] != false;
    final resetStorage = payload['resetStorage'] == true;
    final sessionStore = _acquireTransientStorage(sessionId, resetStorage: resetStorage);

    final rawPayloadTheme = payload['theme'];
    if (rawPayloadTheme is Map) {
      final overrideTheme = _cloneThemeMap(rawPayloadTheme);
      final existingTheme = meta['theme'];
      if (existingTheme is Map) {
        meta['theme'] = _mergeThemeMaps(
          _cloneThemeMap(existingTheme),
          overrideTheme,
        );
      } else {
        meta['theme'] = overrideTheme;
      }
    }

    final previewName = (payload['name']?.toString().trim().isNotEmpty == true
            ? payload['name'].toString().trim()
            : (meta['name']?.toString().trim().isNotEmpty == true
                ? meta['name'].toString().trim()
                : '瞬态热预览'))
        .toString();

    final transientPkg = GbMiniAppPackage(
      id: '__transient_preview__$sessionId',
      name: previewName,
      subtitle: meta['description']?.toString() ?? '',
      icon: meta['icon']?.toString() ?? 'sparkles',
      accent: meta['color']?.toString() ?? 'teal',
      theme: MiniAppThemeConfig.tryParse(meta['theme']),
      version: '0.0.0-preview',
      author: 'Transient Preview',
      builtIn: false,
      runtimeKind: GbMiniAppRuntimeKind.scripting,
      initialPage: 'home',
      pages: const <String, GbMiniAppPageSpec>{},
      entryFile: resolvedEntry,
      files: files,
      permissions: const <String>[],
      scriptingMeta: meta,
      updatedAtMs: _transientClock().millisecondsSinceEpoch,
    );
    debugLastTransientPreviewPackage = transientPkg;

    final bridge = MiniAppHostBridge(
      package: transientPkg,
      validationOnly: true,
      persistKv: false,
    );
    final transientStorageApi = _buildTransientStorageApi(
      sessionStore,
      onDiagnosticError: (message) {
        if (!errors.contains(message)) errors.add(message);
      },
    );
    final engine = ScriptingEngine(
      files: files,
      entryFile: resolvedEntry,
      restrictedPreview: true,
      hostBindingsBuilder: (eng) {
        final bindings = Map<String, Object?>.of(bridge.buildBindings(eng));
        final scriptBinding = bindings['Script'];
        if (scriptBinding is Map<String, Object?>) {
          bindings['Script'] = <String, Object?>{
            ...scriptBinding,
            'metadata': <String, Object?>{
              'id': transientPkg.id,
              'name': transientPkg.name,
              'description': transientPkg.subtitle,
              'version': transientPkg.version,
              'author': transientPkg.author,
              'icon': transientPkg.icon,
              'color': transientPkg.accent,
              ..._cloneThemeMap(transientPkg.scriptingMeta),
            },
          };
        }
        bindings['Storage'] = transientStorageApi;
        bindings['localStorage'] = transientStorageApi;
        return _augmentBindingsWithHotRepair(bindings, eng, transientPkg, files);
      },
    );

    final consoleLogs = <Map<String, dynamic>>[];
    final layoutWarnings = <String>[];
    var uiOutline = '';
    var renderedNodeCount = 0;
    var interactiveCount = 0;
    ScriptingVNode? tree;

    try {
      await engine.start().timeout(runtimeTimeout);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      if (engine.lastError != null && engine.lastError!.trim().isNotEmpty) {
        errors.add(engine.lastError!.trim());
      }
      tree = engine.renderResolvedTree();
      if (engine.lastError != null &&
          engine.lastError!.trim().isNotEmpty &&
          !errors.contains(engine.lastError!.trim())) {
        errors.add(engine.lastError!.trim());
      }
      if (tree != null) {
        await Future<void>.delayed(Duration.zero);
        final outlineBuf = StringBuffer();
        final stats = _walkVNode(tree, outlineBuf, 0, maxLines: 28);
        renderedNodeCount = stats.nodes;
        interactiveCount = stats.interactive;
        if (captureTelemetry) {
          uiOutline = outlineBuf.toString().trimRight();
          _collectPreviewLayoutWarnings(tree, layoutWarnings);
        }
      } else {
        errors.add('入口文件未呈现任何视图树（请调用 Navigation.present(<App />) 或 export default function App()）');
      }

      final entries = engine.consoleEntries;
      for (final log in entries) {
        if (log.level == 'error' && log.message.trim().isNotEmpty) {
          final errText = log.message.trim();
          if (!errors.contains(errText)) errors.add(errText);
        }
      }
      if (captureTelemetry && entries.isNotEmpty) {
        final start = math.max(0, entries.length - maxTransientConsoleLogs);
        for (var i = start; i < entries.length; i++) {
          final entry = entries[i];
          final msg = entry.message.length > 400
              ? '${entry.message.substring(0, 400)}…'
              : entry.message;
          consoleLogs.add(<String, dynamic>{
            'level': entry.level,
            'message': msg,
            'timestampMs': entry.timestampMs,
          });
        }
      }
    } on TimeoutException {
      errors.add('瞬态预览启动超时（>${runtimeTimeout.inSeconds}s），可能存在死循环或阻塞调用');
    } catch (e) {
      errors.add(e.toString());
    } finally {
      engine.dispose();
      bridge.dispose();
    }

    final ok = errors.isEmpty && tree != null;
    final previewHotRepair = MiniAppHotRepairDiagnostics.analyze(
      appId: transientPkg.id,
      appName: transientPkg.name,
      entryFile: resolvedEntry,
      files: files,
      runtimeErrors: errors,
      consoleErrors: <String>[
        for (final log in consoleLogs)
          if (log['level'] == 'error' && log['message'] != null)
            log['message'].toString(),
      ],
      uiOutline: uiOutline,
    );
    return <String, dynamic>{
      'ok': ok,
      'previewSessionId': sessionId,
      'renderMs': sw.elapsedMilliseconds,
      'consoleLogs': consoleLogs,
      'layoutWarnings': layoutWarnings,
      'uiOutline': uiOutline,
      'errors': errors,
      'renderedNodeCount': renderedNodeCount,
      'interactiveCount': interactiveCount,
      'previewActive': ok,
      'transient': true,
      'hotRepair': previewHotRepair.toJson(),
    };
  }

  static Map<String, Object?> _augmentBindingsWithHotRepair(
    Map<String, Object?> bindings,
    ScriptingEngine engine,
    GbMiniAppPackage pkg,
    Map<String, String> files,
  ) {
    final existingGb = bindings['GrassBag'];
    final gbMap = existingGb is Map<String, Object?>
        ? Map<String, Object?>.of(existingGb)
        : <String, Object?>{};

    MiniAppHotRepairSnapshot buildLiveSnapshot(Map<Object?, Object?>? opts) {
      final extraRuntime = <String>[];
      final rawErr = opts?['error']?.toString().trim();
      if (rawErr != null && rawErr.isNotEmpty) {
        extraRuntime.add(rawErr);
      }
      final engineErr = engine.lastError?.trim();
      if (engineErr != null && engineErr.isNotEmpty && !extraRuntime.contains(engineErr)) {
        extraRuntime.add(engineErr);
      }
      final extraConsole = <String>[
        for (final entry in engine.consoleEntries)
          if (entry.level == 'error' && entry.message.trim().isNotEmpty)
            entry.message.trim(),
      ];
      final rawConsole = opts?['consoleErrors'];
      if (rawConsole is List) {
        for (final item in rawConsole) {
          final text = item?.toString().trim() ?? '';
          if (text.isNotEmpty && !extraConsole.contains(text)) {
            extraConsole.add(text);
          }
        }
      }
      return MiniAppHotRepairDiagnostics.analyze(
        appId: pkg.id,
        appName: pkg.name,
        entryFile: pkg.entryFile,
        files: files,
        runtimeErrors: extraRuntime,
        consoleErrors: extraConsole,
      );
    }

    gbMap['hotRepair'] = <String, Object?>{
      'analyze': ScriptingHostFunction.sync((args) {
        final raw = args.isNotEmpty ? args[0] : '';
        final message = raw is Map
            ? (raw['stack'] ?? raw['message'] ?? raw.toString()).toString()
            : (raw?.toString() ?? '');
        final opts = args.length > 1 && args[1] is Map ? args[1] as Map : null;
        final file = opts?['file']?.toString() ?? pkg.entryFile;
        final stage = opts?['stage']?.toString();
        final issue = MiniAppHotRepairDiagnostics.diagnoseError(
          message,
          defaultFile: file,
          stage: stage,
          files: files,
        );
        return issue.toJson();
      }),
      'suggestFix': ScriptingHostFunction.sync((args) {
        final message = args.isNotEmpty ? (args[0]?.toString() ?? '') : '';
        final issue = MiniAppHotRepairDiagnostics.diagnoseError(
          message,
          defaultFile: pkg.entryFile,
          files: files,
        );
        return issue.suggestion ?? '';
      }),
      'snapshot': ScriptingHostFunction.sync((args) {
        final opts = args.isNotEmpty && args[0] is Map ? args[0] as Map : null;
        return buildLiveSnapshot(opts).toJson();
      }),
      'buildPrompt': ScriptingHostFunction.sync((args) {
        final opts = args.isNotEmpty && args[0] is Map ? args[0] as Map : null;
        final instruction = opts?['instruction']?.toString();
        return buildLiveSnapshot(opts).toAiRepairPrompt(
          userInstruction: instruction,
        );
      }),
    };
    bindings['GrassBag'] = gbMap;
    return bindings;
  }

  /// Captures a complete [MiniAppHotRepairSnapshot] for one-click「AI 修报错」
  /// and hot-reload self-healing loops.
  static Future<MiniAppHotRepairSnapshot> captureHotRepairSnapshot(
    GbMiniAppPackage package, {
    Map<String, String>? overrideFiles,
    String? runtimeError,
    List<String> extraConsoleErrors = const <String>[],
    GrassBagAppState? appState,
    Duration runtimeTimeout = const Duration(seconds: 6),
  }) async {
    final report = await runFullSuite(
      package,
      overrideFiles: overrideFiles,
      appState: appState,
      runtimeTimeout: runtimeTimeout,
    );
    final files = overrideFiles ?? package.files;
    final mergedRuntime = <String>[
      ...report.runtimeErrors,
      if (runtimeError != null &&
          runtimeError.trim().isNotEmpty &&
          !report.runtimeErrors.contains(runtimeError.trim()))
        runtimeError.trim(),
    ];
    final mergedConsole = <String>[
      ...report.consoleErrors,
      for (final err in extraConsoleErrors)
        if (err.trim().isNotEmpty && !report.consoleErrors.contains(err.trim()))
          err.trim(),
    ];
    return MiniAppHotRepairDiagnostics.analyze(
      appId: package.id,
      appName: package.name,
      entryFile: package.entryFile,
      files: files,
      syntaxErrors: report.syntaxErrors,
      runtimeErrors: mergedRuntime,
      consoleErrors: mergedConsole,
      checkMaps: <Map<String, dynamic>>[
        for (final c in report.checks) c.toJson(),
      ],
      uiOutline: report.uiOutline,
    );
  }

  /// Builds the AI hot-repair markdown context from a [MiniAppHotRepairSnapshot].
  static String buildHotRepairContext(
    MiniAppHotRepairSnapshot snapshot, {
    String? userInstruction,
  }) =>
      snapshot.toAiRepairPrompt(userInstruction: userInstruction);

  /// Executes the full 3-stage headless test suite on [package] (optionally overriding [files]).
  static Future<GbMiniAppTestReport> runFullSuite(
    GbMiniAppPackage package, {
    Map<String, String>? overrideFiles,
    GrassBagAppState? appState,
    Duration runtimeTimeout = const Duration(seconds: 6),
  }) async {
    final sw = Stopwatch()..start();
    final checks = <GbMiniAppTestCheck>[];
    final syntaxErrors = <String>[];
    final runtimeErrors = <String>[];
    final consoleErrors = <String>[];
    final testExports = <(String, String), int>{};
    var renderedNodeCount = 0;
    var interactiveCount = 0;
    var uiOutline = '';

    final effectivePkg =
        overrideFiles != null ? package.copyWith(files: Map<String, String>.from(overrideFiles)) : package;
    final files = effectivePkg.files;
    final discoveredSkills = GbMiniAppSkillSpec.extractFromPackage(effectivePkg);
    if (effectivePkg.isScripting && ScriptingPackageImporter.isExtensionOnly(effectivePkg.entryFile)) {
      syntaxErrors.add('系统扩展入口不能在应用中执行，已保留静态诊断');
      checks.add(GbMiniAppTestCheck(
          id: 'source_only',
          stage: 'syntax',
          title: '系统扩展入口',
          status: 'fail',
          detail: syntaxErrors.first,
          file: effectivePkg.entryFile));
    }

    if (!effectivePkg.isScripting) {
      // Declarative GbUiProtocol JSON validation
      final rawJson = files['schema.json'] ?? effectivePkg.toPrettyJson();
      final val = GbMiniAppValidationResult.parseAndValidateJson(rawJson);
      if (!val.ok) {
        for (final e in val.errors) {
          syntaxErrors.add('schema.json: $e');
          checks.add(GbMiniAppTestCheck(
            id: 'json_syntax_${checks.length}',
            stage: 'syntax',
            title: '声明式协议校验',
            status: 'fail',
            detail: e,
            file: 'schema.json',
          ));
        }
      } else {
        checks.add(const GbMiniAppTestCheck(
          id: 'json_syntax_ok',
          stage: 'syntax',
          title: '声明式 JSON 协议校验',
          status: 'pass',
          detail: '协议版本、页面结构与状态绑定均合法',
          file: 'schema.json',
        ));
        final pageCount = effectivePkg.pages.length;
        renderedNodeCount = _countDeclarativeNodes(effectivePkg.pageById(effectivePkg.initialPage)?.body);
        checks.add(GbMiniAppTestCheck(
          id: 'json_pages',
          stage: 'ui',
          title: '页面树与节点完整性',
          status: renderedNodeCount > 0 ? 'pass' : 'fail',
          detail: '共 $pageCount 个页面，首页包含 $renderedNodeCount 个原生 UI 节点',
        ));
      }
      _checkDeclaredSkillsStatic(
        effectivePkg,
        discoveredSkills,
        checks,
        syntaxErrors,
      );
      return _finalizeReport(
        effectivePkg,
        checks: checks,
        syntaxErrors: syntaxErrors,
        runtimeErrors: runtimeErrors,
        consoleErrors: consoleErrors,
        renderedNodeCount: renderedNodeCount,
        interactiveCount: math.max(1, renderedNodeCount ~/ 4),
        uiOutline: uiOutline,
        discoveredSkills: discoveredSkills,
        elapsedMs: sw.elapsedMilliseconds,
      );
    }

    // -------------------------------------------------------------------------
    // Stage 1: Static AST, JSON, Import Graph, and Mobile Hygiene Checks
    // -------------------------------------------------------------------------
    var parsedCodeFiles = 0;
    for (final entry in files.entries) {
      final path = entry.key;
      final src = entry.value;
      final lower = path.toLowerCase();
      if (src.startsWith('data:') && src.length > 256) continue;

      if (lower.endsWith('.json')) {
        try {
          final jsonText = (lower == 'tsconfig.json' || lower == 'jsconfig.json')
              ? _stripJsoncComments(src)
              : src;
          jsonDecode(jsonText);
        } catch (e) {
          final msg = '$path: JSON 语法错误 ($e)';
          syntaxErrors.add(msg);
          checks.add(GbMiniAppTestCheck(
            id: 'json_$path',
            stage: 'syntax',
            title: 'JSON 校验 ($path)',
            status: 'fail',
            detail: e.toString(),
            file: path,
          ));
        }
        continue;
      }

      if (isScriptModule(lower)) {
        parsedCodeFiles++;
        try {
          final program = ScriptingParser.parse(src);
          if (src.contains('runTests') || src.contains('__test__')) {
            _recordTestExports(program, path, testExports);
          }
          for (final issue in scriptingDependencyIssues(program, path, files)) {
            final msg = '$path:${issue.line}:${issue.column} ${issue.message}';
            if (issue.missing) syntaxErrors.add(msg);
            checks.add(GbMiniAppTestCheck(
              id: 'import_${path}_${issue.line}_${issue.column}',
              stage: 'syntax',
              title: '模块导入检查 ($path)',
              status: issue.missing ? 'fail' : 'warn',
              detail: msg,
              file: path,
              line: issue.line,
              column: issue.column,
            ));
          }
        } catch (e) {
          final lineMatch =
              RegExp(r'第\s*(\d+)\s*行|line\s*(\d+)', caseSensitive: false).firstMatch(e.toString());
          final line =
              lineMatch != null ? int.tryParse(lineMatch.group(1) ?? lineMatch.group(2) ?? '') : null;
          final msg = '$path: $e';
          syntaxErrors.add(msg);
          checks.add(GbMiniAppTestCheck(
            id: 'ast_$path',
            stage: 'syntax',
            title: 'AST 语法检查 ($path)',
            status: 'fail',
            detail: e.toString(),
            file: path,
            line: line,
          ));
        }

        // Check banned browser DOM primitives
        final domTag = _bannedDomTagRe.firstMatch(src);
        if (domTag != null) {
          checks.add(GbMiniAppTestCheck(
            id: 'dom_tag_$path',
            stage: 'ui',
            title: '原生组件规范检查 ($path)',
            status: 'warn',
            detail: '检测到 HTML 标签 <${domTag.group(1)}>，请改用原生 VStack/HStack/Text/Button 等组件以获得最佳渲染效果',
            file: path,
          ));
        }
        final domApi = _bannedDomApiRe.firstMatch(src);
        if (domApi != null) {
          checks.add(GbMiniAppTestCheck(
            id: 'dom_api_$path',
            stage: 'ui',
            title: '无 DOM 依赖检查 ($path)',
            status: 'fail',
            detail: '检测到浏览器 DOM API "${domApi.group(1)}"，小程序运行在原生引擎中，请改用 React 状态或 Dialog/Storage API',
            file: path,
          ));
          syntaxErrors.add('$path: 不支持的浏览器 DOM API "${domApi.group(1)}"');
        }
      }
    }

    if (syntaxErrors.isEmpty) {
      checks.add(GbMiniAppTestCheck(
        id: 'syntax_all_pass',
        stage: 'syntax',
        title: '静态语法与多文件依赖校验',
        status: 'pass',
        detail: '已通过全部 $parsedCodeFiles 个代码文件 AST 解析与相对导入检查',
      ));
    }

    // -------------------------------------------------------------------------
    // Stage 2: Headless Isolated Runtime Boot, VNode Render & Custom Self-Tests
    // -------------------------------------------------------------------------
    if (syntaxErrors.isEmpty) {
      final bridge = MiniAppHostBridge(
        package: effectivePkg,
        validationOnly: true,
        persistKv: false,
      );
      final engine = ScriptingEngine(
        files: files,
        entryFile: effectivePkg.entryFile,
        hostBindingsBuilder: (eng) => _augmentBindingsWithHotRepair(
          Map<String, Object?>.of(bridge.buildBindings(eng)),
          eng,
          effectivePkg,
          files,
        ),
      );
      try {
        await bridge.hydrate();
        await engine.start().timeout(runtimeTimeout);
        // Allow 1 microtask turn for initial useEffect / async init
        await Future<void>.delayed(const Duration(milliseconds: 25));

        if (engine.lastError != null && engine.lastError!.trim().isNotEmpty) {
          runtimeErrors.add(engine.lastError!.trim());
          checks.add(GbMiniAppTestCheck(
            id: 'runtime_boot',
            stage: 'runtime',
            title: '沙箱启动执行',
            status: 'fail',
            detail: engine.lastError!.trim(),
            file: effectivePkg.entryFile,
          ));
        } else {
          checks.add(GbMiniAppTestCheck(
            id: 'runtime_boot',
            stage: 'runtime',
            title: '沙箱启动执行',
            status: 'pass',
            detail: '入口 ${effectivePkg.entryFile} 无异常启动完成',
            file: effectivePkg.entryFile,
          ));
        }

        final tree = engine.renderResolvedTree();
        if (engine.lastError != null &&
            engine.lastError!.trim().isNotEmpty &&
            !runtimeErrors.contains(engine.lastError!.trim())) {
          runtimeErrors.add(engine.lastError!.trim());
        }

        // The first render schedules mounted effects in a microtask. Observe
        // them and immediate promise continuations before taking the startup
        // snapshot or the error can be missed/misattributed to runTests().
        // Do not join effects that wait on timers, input or a long-lived promise.
        if (tree != null) await Future<void>.delayed(Duration.zero);
        final startupErrorCount = engine.consoleErrorCount;
        for (final log in engine.consoleEntries) {
          if (log.level == 'error') {
            consoleErrors.add(log.message);
          }
        }

        if (tree == null) {
          runtimeErrors.add('入口文件未呈现任何视图树（请调用 Navigation.present(<App />) 或 export default function App()）');
          checks.add(GbMiniAppTestCheck(
            id: 'render_tree',
            stage: 'ui',
            title: '首屏 UI 树渲染检查',
            status: 'fail',
            detail: '渲染结果为空，未检测到 Navigation.present(...) 或默认导出组件',
            file: effectivePkg.entryFile,
          ));
        } else {
          final outlineBuf = StringBuffer();
          final stats = _walkVNode(tree, outlineBuf, 0, maxLines: 28);
          renderedNodeCount = stats.nodes;
          interactiveCount = stats.interactive;
          uiOutline = outlineBuf.toString();
          checks.add(GbMiniAppTestCheck(
            id: 'render_tree',
            stage: 'ui',
            title: '首屏 UI 树渲染检查',
            status: renderedNodeCount > 0 ? 'pass' : 'fail',
            detail: '成功渲染 $renderedNodeCount 个原生组件节点，含 $interactiveCount 个可交互控件',
            file: effectivePkg.entryFile,
          ));
          if (interactiveCount == 0 && renderedNodeCount > 2) {
            checks.add(const GbMiniAppTestCheck(
              id: 'ui_interactivity',
              stage: 'ui',
              title: '交互完整性提示',
              status: 'warn',
              detail: '当前首屏未检测到按钮/输入框/开关等交互控件，建议补充可交互操作以提升移动端实用性',
            ));
          }
        }

        if (startupErrorCount > 0) {
          checks.add(GbMiniAppTestCheck(
            id: 'console_errors',
            stage: 'runtime',
            title: '首屏初始化错误检查',
            status: 'fail',
            detail: consoleErrors.isEmpty
                ? '首屏初始化出现 $startupErrorCount 条错误，日志已清空或移出缓冲区。请检查启动代码与 useEffect。'
                : '首屏初始化出现 $startupErrorCount 条错误：${consoleErrors.first}',
          ));
        }

        // Run optional custom `runTests()` / `__test__()` exported by entry or `tests/smoke.test.ts`
        await _runCustomSelfTests(engine, files, effectivePkg.entryFile, testExports, checks, runtimeErrors);

        // Stage 3: Verify declared + runtime-registered Skills
        await _verifyScriptingSkills(
          engine: engine,
          bridge: bridge,
          pkg: effectivePkg,
          declaredSkills: discoveredSkills,
          checks: checks,
          runtimeErrors: runtimeErrors,
        );
      } on TimeoutException {
        runtimeErrors.add('小程序启动超时（>${runtimeTimeout.inSeconds}s），可能存在死循环或阻塞调用');
        checks.add(GbMiniAppTestCheck(
          id: 'runtime_timeout',
          stage: 'runtime',
          title: '沙箱启动耗时检查',
          status: 'fail',
          detail: '启动超过 ${runtimeTimeout.inSeconds} 秒，已中止执行',
          file: effectivePkg.entryFile,
        ));
      } catch (e) {
        runtimeErrors.add(e.toString());
        checks.add(GbMiniAppTestCheck(
          id: 'runtime_exception',
          stage: 'runtime',
          title: '沙箱运行时异常',
          status: 'fail',
          detail: e.toString(),
          file: effectivePkg.entryFile,
        ));
      } finally {
        engine.dispose();
        bridge.dispose();
      }
    } else {
      _checkDeclaredSkillsStatic(effectivePkg, discoveredSkills, checks, syntaxErrors);
    }

    return _finalizeReport(
      effectivePkg,
      checks: checks,
      syntaxErrors: syntaxErrors,
      runtimeErrors: runtimeErrors,
      consoleErrors: consoleErrors,
      renderedNodeCount: renderedNodeCount,
      interactiveCount: interactiveCount,
      uiOutline: uiOutline,
      discoveredSkills: discoveredSkills,
      elapsedMs: sw.elapsedMilliseconds,
    );
  }

  // Retain only the relevant statement offsets from the existing syntax pass.
  // A comment or a string mentioning runTests must not move a diagnostic.
  static void _recordTestExports(
    ScProgram program,
    String path,
    Map<(String, String), int> offsets,
  ) {
    for (final statement in program.body.whereType<ScExportNamedDecl>()) {
      void record(String name) {
        if (name == 'runTests' || name == '__test__') offsets[(path, name)] = statement.offset;
      }

      final declaration = statement.declaration;
      if (declaration is ScFuncDecl) record(declaration.name);
      if (declaration is ScVarDecl) {
        for (final variable in declaration.declarations) {
          final pattern = variable.pattern;
          if (pattern is ScIdentPattern) record(pattern.name);
        }
      }
      for (final specifier in statement.specifiers) {
        record(specifier.local);
      }
    }
  }

  static ({String status, String detail}) _selfTestResult(String name, Object? result) {
    // Assertions that only throw on failure predate the explicit result shape.
    // Null/void remain non-blocking, but are not proof of a boolean result.
    if (result == null) {
      return (status: 'warn', detail: '$name() 未返回结果，未捕获异常。建议返回 true / false 或 {ok: 布尔值}。');
    }
    final verdict = result is Map ? result['ok'] : result;
    final error = result is Map ? result['error'] : null;
    final reportsError = error != null && error != false && (error is! String || error.trim().isNotEmpty);
    if (verdict is! bool || (verdict && reportsError)) {
      return (
        status: 'fail',
        detail: '[TEST_RESULT_FORMAT] $name() 必须返回布尔值 true / false，或 {ok: true, summary: "..."} / '
            '{ok: false, error: "..."}。不要给布尔值加引号，也不要在成功结果里报告错误。',
      );
    }
    if (!verdict) {
      final reason = result is Map ? error ?? result['message'] : null;
      return (status: 'fail', detail: reason is String && reason.trim().isNotEmpty ? reason : '$name() 返回 false');
    }
    final summary = result is Map ? result['summary'] : null;
    return (status: 'pass', detail: summary is String && summary.isNotEmpty ? summary : '自定义测试函数执行通过');
  }

  static Future<void> _runCustomSelfTests(
    ScriptingEngine engine,
    Map<String, String> files,
    String entryFile,
    Map<(String, String), int> offsets,
    List<GbMiniAppTestCheck> checks,
    List<String> runtimeErrors,
  ) async {
    final testCandidates = <String>{
      for (final p in files.keys)
        if (p.toLowerCase().endsWith('.test.ts') ||
            p.toLowerCase().endsWith('.test.tsx') ||
            p.toLowerCase().endsWith('.spec.ts'))
          p,
      entryFile,
    };
    for (final mod in testCandidates) {
      final src = files[mod];
      if (src == null || (!src.contains('runTests') && !src.contains('__test__'))) continue;
      final before = engine.consoleErrorCount;
      var name = 'runTests';
      ({String status, String detail}) verdict;
      try {
        final exports = await engine.loadModuleExports(mod);
        if (exports['runTests'] == null) name = '__test__';
        final fn = exports[name];
        if (fn is! ScriptingCallable) continue;
        final res = await fn.callAsync(const []).timeout(const Duration(seconds: 4));
        final resolved = res is ScriptingPromise ? await res.future.timeout(const Duration(seconds: 4)) : res;
        verdict = _selfTestResult(name, resolved);
        // console.assert(false) logs an error rather than throwing. Don't send
        // arbitrary console output back to a model or reread the UI log buffer.
        if (engine.consoleErrorCount > before && verdict.status != 'fail') {
          verdict = (status: 'fail', detail: '[TEST_CONSOLE_ERROR] $name() 执行期间出现 console.error 或断言失败，请修复后重试。');
        }
      } catch (e) {
        verdict = (status: 'fail', detail: '$name() 异常: $e');
      }

      final offset = offsets[(mod, name)];
      final line = offset == null ? null : '\n'.allMatches(src.substring(0, offset)).length + 1;
      final column = offset == null ? null : offset - src.lastIndexOf('\n', offset);
      if (verdict.status == 'fail') {
        final loc = offset == null ? mod : '$mod:$line:$column';
        runtimeErrors.add('$loc ${verdict.detail}');
      }
      checks.add(GbMiniAppTestCheck(
        id: 'custom_test_$mod',
        stage: 'custom_test',
        title: '自定义测试套件 ($mod)',
        status: verdict.status,
        detail: verdict.detail,
        file: mod,
        line: line,
        column: column,
      ));
    }
  }

  static Future<void> _verifyScriptingSkills({
    required ScriptingEngine engine,
    required MiniAppHostBridge bridge,
    required GbMiniAppPackage pkg,
    required List<GbMiniAppSkillSpec> declaredSkills,
    required List<GbMiniAppTestCheck> checks,
    required List<String> runtimeErrors,
  }) async {
    if (declaredSkills.isEmpty && bridge.runtimeSkills.isEmpty) return;
    final verified = <String>{};
    for (final s in declaredSkills) {
      verified.add(s.id);
      if (s.mode == 'foreground') {
        checks.add(GbMiniAppTestCheck(
          id: 'skill_${s.id}',
          stage: 'skill',
          title: 'AI 技能校验：${s.name} (${s.id})',
          status: 'pass',
          detail: '前台打开模式技能配置合法（${s.parameters.length} 个参数）',
        ));
        continue;
      }
      final targetMod = pkg.files.containsKey(s.entryFile)
          ? s.entryFile
          : (pkg.files.containsKey('skills.ts') ? 'skills.ts' : pkg.entryFile);
      try {
        final exports = await engine.loadModuleExports(targetMod);
        final hasExport = exports[s.effectiveHandlerName] is ScriptingCallable ||
            (exports['default'] is Map &&
                (exports['default'] as Map)[s.effectiveHandlerName] is ScriptingCallable) ||
            exports['runSkill'] is ScriptingCallable ||
            bridge.runtimeSkills.containsKey(s.id);
        if (!hasExport) {
          final err = '未在 $targetMod 找到技能处理函数 "${s.effectiveHandlerName}"';
          runtimeErrors.add(err);
          checks.add(GbMiniAppTestCheck(
            id: 'skill_${s.id}',
            stage: 'skill',
            title: 'AI 技能校验：${s.name} (${s.id})',
            status: 'fail',
            detail: err,
            file: targetMod,
          ));
        } else {
          checks.add(GbMiniAppTestCheck(
            id: 'skill_${s.id}',
            stage: 'skill',
            title: 'AI 技能校验：${s.name} (${s.id})',
            status: 'pass',
            detail: '入口 $targetMod · 处理函数 ${s.effectiveHandlerName} 就绪（${s.parameters.length} 个参数）',
            file: targetMod,
          ));
        }
      } catch (e) {
        runtimeErrors.add('技能模块 $targetMod 加载失败: $e');
        checks.add(GbMiniAppTestCheck(
          id: 'skill_${s.id}',
          stage: 'skill',
          title: 'AI 技能校验：${s.name} (${s.id})',
          status: 'fail',
          detail: '加载 $targetMod 失败：$e',
          file: targetMod,
        ));
      }
    }
    for (final rt in bridge.runtimeSkills.entries) {
      if (verified.contains(rt.key)) continue;
      checks.add(GbMiniAppTestCheck(
        id: 'skill_rt_${rt.key}',
        stage: 'skill',
        title: 'AI 运行时注册技能：${rt.key}',
        status: 'pass',
        detail: '已通过 GrassBag.skills.register 动态注册处理函数',
      ));
    }
  }

  static void _checkDeclaredSkillsStatic(
    GbMiniAppPackage pkg,
    List<GbMiniAppSkillSpec> skills,
    List<GbMiniAppTestCheck> checks,
    List<String> syntaxErrors,
  ) {
    for (final s in skills) {
      if (pkg.isScripting &&
          s.mode != 'foreground' &&
          !pkg.files.containsKey(s.entryFile) &&
          !pkg.files.containsKey(pkg.entryFile)) {
        syntaxErrors.add('技能 "${s.id}" 引用的入口文件 ${s.entryFile} 不存在');
        checks.add(GbMiniAppTestCheck(
          id: 'skill_static_${s.id}',
          stage: 'skill',
          title: 'AI 技能声明：${s.name}',
          status: 'fail',
          detail: '缺少技能文件 ${s.entryFile}',
        ));
      } else {
        checks.add(GbMiniAppTestCheck(
          id: 'skill_static_${s.id}',
          stage: 'skill',
          title: 'AI 技能声明：${s.name}',
          status: 'pass',
          detail: '已声明技能 ${s.qualifiedId}（${s.parameters.length} 个参数）',
        ));
      }
    }
  }

  static ({int nodes, int interactive}) _walkVNode(
    ScriptingVNode node,
    StringBuffer outline,
    int depth, {
    required int maxLines,
    List<int>? lineCounter,
  }) {
    final counter = lineCounter ?? <int>[0];
    var totalNodes = 0;
    var totalInteractive = 0;
    if (!node.isFragment && node.tag.isNotEmpty) {
      totalNodes++;
      final isInteractive = _interactiveTags.contains(node.tag) ||
          node.props['onTapGesture'] != null ||
          node.props['action'] != null;
      if (isInteractive) totalInteractive++;
      if (counter[0] < maxLines && depth <= 5) {
        final indent = '  ' * depth;
        final label = (node.props['title'] ??
                node.props['navigationTitle'] ??
                node.props['label'] ??
                node.props['header'] ??
                node.props['placeholder'] ??
                _firstTextChild(node))
            ?.toString()
            .replaceAll('\n', ' ')
            .trim();
        final shortLabel = (label != null && label.isNotEmpty)
            ? ' "${label.length > 26 ? '${label.substring(0, 26)}…' : label}"'
            : '';
        outline.writeln('$indent<${node.tag}$shortLabel>');
        counter[0]++;
      }
    }
    for (final child in node.children) {
      if (child is ScriptingVNode) {
        final sub = _walkVNode(
          child,
          outline,
          node.isFragment ? depth : depth + 1,
          maxLines: maxLines,
          lineCounter: counter,
        );
        totalNodes += sub.nodes;
        totalInteractive += sub.interactive;
      }
    }
    return (nodes: totalNodes, interactive: totalInteractive);
  }

  static String? _firstTextChild(ScriptingVNode node) {
    for (final c in node.children) {
      if (c is String && c.trim().isNotEmpty) return c.trim();
    }
    return null;
  }

  static int _countDeclarativeNodes(Map<String, dynamic>? node) {
    if (node == null) return 0;
    var count = 1;
    final children = node['children'];
    if (children is List) {
      for (final c in children) {
        if (c is Map) count += _countDeclarativeNodes(Map<String, dynamic>.from(c));
      }
    }
    final body = node['body'];
    if (body is Map) count += _countDeclarativeNodes(Map<String, dynamic>.from(body));
    return count;
  }

  static GbMiniAppTestReport _finalizeReport(
    GbMiniAppPackage pkg, {
    required List<GbMiniAppTestCheck> checks,
    required List<String> syntaxErrors,
    required List<String> runtimeErrors,
    required List<String> consoleErrors,
    required int renderedNodeCount,
    required int interactiveCount,
    required String uiOutline,
    required List<GbMiniAppSkillSpec> discoveredSkills,
    required int elapsedMs,
  }) {
    final fails = checks.where((c) => c.isFail).length;
    final warns = checks.where((c) => c.isWarn).length;
    final passed = fails == 0 && syntaxErrors.isEmpty && runtimeErrors.isEmpty;
    final rawScore = 100 - fails * 28 - warns * 8;
    final score = rawScore.clamp(0, 100);
    final hotRepair = MiniAppHotRepairDiagnostics.analyze(
      appId: pkg.id,
      appName: pkg.name,
      entryFile: pkg.entryFile,
      files: pkg.files,
      syntaxErrors: syntaxErrors,
      runtimeErrors: runtimeErrors,
      consoleErrors: consoleErrors,
      checkMaps: <Map<String, dynamic>>[
        for (final c in checks) c.toJson(),
      ],
      uiOutline: uiOutline,
    );
    return GbMiniAppTestReport(
      appId: pkg.id,
      appName: pkg.name,
      passed: passed,
      score: score,
      checks: List<GbMiniAppTestCheck>.unmodifiable(checks),
      syntaxErrors: List<String>.unmodifiable(syntaxErrors),
      runtimeErrors: List<String>.unmodifiable(runtimeErrors),
      consoleErrors: List<String>.unmodifiable(consoleErrors),
      renderedNodeCount: renderedNodeCount,
      interactiveCount: interactiveCount,
      uiOutline: uiOutline,
      discoveredSkills: List<GbMiniAppSkillSpec>.unmodifiable(discoveredSkills),
      elapsedMs: elapsedMs,
      testedAtMs: DateTime.now().millisecondsSinceEpoch,
      hotRepair: hotRepair,
    );
  }

  /// Unified local RPC dispatcher handling DSH `miniapp_*` tool calls pushed over
  /// `dsh-gbridge` (`StreamHub` channel `host`, type `miniapp.rpc`)!
  static Future<Map<String, dynamic>> handleDshMiniAppRpc({
    required String op,
    required Map<String, dynamic> payload,
    GrassBagAppState? appState,
    GrassBagController? appController,
    MiniAppBuildApproval? approveBuild,
    MiniAppReviewQueue? reviews,
    MiniAppSkillApproval? approveSkill,
    MiniAppEditScope? editScope,
    bool Function()? stillCurrent,
  }) async {
    await GbMiniAppSkillRegistry.instance.ensureLoaded();
    if (stillCurrent?.call() == false) {
      return {'ok': false, 'saved': false, 'retryable': false, 'error': '对话已变化，未继续操作'};
    }
    final targetId = (payload['appId'] ?? payload['id'] ?? '').toString().trim();
    if (op != 'list' &&
        op != 'call_skill' &&
        op != 'preview_push' &&
        targetId.startsWith(GbMiniAppRegistry.importPrefix) &&
        editScope?.allowsImportedTarget(targetId) != true) {
      return {'ok': false, 'saved': false, 'retryable': false, 'error': '外部副本需由你在工坊内预览；不会自动读取、修改或运行'};
    }
    switch (op) {
      case 'list':
        return <String, dynamic>{
          'ok': true,
          if (editScope?.canSuggestNewBuild == true) 'createHint': MiniAppEditScope.createHint,
          ...GbMiniAppSkillRegistry.instance.buildCatalogPayload(),
        };

      case 'call_skill':
        final appId = (payload['appId'] ?? '').toString().trim();
        final skillId = (payload['skillId'] ?? '').toString().trim();
        final rawArgs = payload['args'];
        if (rawArgs != null && rawArgs is! Map) {
          return {
            'ok': false,
            'retryable': false,
            'error': 'args 必须为 JSON 对象，请按 miniapp_list 的 parameters 提交'
          };
        }
        final args = rawArgs is Map ? Map<String, dynamic>.from(rawArgs) : <String, dynamic>{};
        final res = await GbMiniAppSkillRegistry.instance.invokeSkill(
          appId: appId,
          skillId: skillId,
          args: args,
          caller: 'dsh_ai',
          requireApproval: reviews != null,
          approve: approveSkill,
          stillCurrent: stillCurrent,
          appState: appState,
          appController: appController,
        );
        final result = res.toJson()..remove('consoleLogs');
        return {...result, 'retryable': false};

      case 'test':
        final appId = (payload['appId'] ?? '').toString().trim();
        final pkg = GbMiniAppRegistry.instance.findById(appId);
        if (pkg == null) {
          return <String, dynamic>{'ok': false, 'error': '未找到小程序 "$appId"'};
        }
        final report = await runFullSuite(pkg, appState: appState);
        return <String, dynamic>{
          'ok': report.passed,
          'report': report.toJson(),
          'markdown': report.toAiFeedbackMarkdown(),
          if (report.hotRepair != null) 'hotRepair': report.hotRepair!.toJson(),
          if (report.hotRepair != null)
            'repairPrompt': report.hotRepair!.toAiRepairPrompt(),
        };

      case 'hot_repair':
      case 'hotRepair':
        final appId = (payload['appId'] ?? '').toString().trim();
        final pkg = GbMiniAppRegistry.instance.findById(appId);
        if (pkg == null) {
          return <String, dynamic>{'ok': false, 'error': '未找到小程序 "$appId"'};
        }
        final extraErr = payload['runtimeError']?.toString();
        final rawExtraConsole = payload['consoleErrors'];
        final extraConsole = rawExtraConsole is List
            ? rawExtraConsole.whereType<String>().toList()
            : const <String>[];
        final snapshot = await captureHotRepairSnapshot(
          pkg,
          runtimeError: extraErr,
          extraConsoleErrors: extraConsole,
          appState: appState,
        );
        final instruction = payload['instruction']?.toString();
        return <String, dynamic>{
          'ok': true,
          'healthy': snapshot.healthy,
          'snapshot': snapshot.toJson(),
          'repairPrompt': snapshot.toAiRepairPrompt(userInstruction: instruction),
        };

      case 'inspect':
        final appId = (payload['appId'] ?? '').toString().trim();
        final pkg = GbMiniAppRegistry.instance.findById(appId);
        if (pkg == null) {
          return <String, dynamic>{'ok': false, 'error': '未找到小程序 "$appId"'};
        }
        final file = payload['file'];
        if (file != null) {
          if (file is! String || !pkg.files.containsKey(file)) {
            return {'ok': false, 'error': '未找到文件，请先读取 fileNames 列表'};
          }
          final source = pkg.files[file]!;
          final offset = payload['offset'] ?? 0;
          if (offset is! int ||
              offset < 0 ||
              offset > source.length ||
              (offset < source.length && _lowSurrogate(source.codeUnitAt(offset)))) {
            return {'ok': false, 'error': '请直接使用上一页的 nextOffset'};
          }
          if ((offset != 0 || payload.containsKey('revision')) && payload['revision'] != pkg.updatedAtMs) {
            return {'ok': false, 'retryable': false, 'error': '文件版本已变化，请从头重新读取'};
          }
          if (source.startsWith('data:') && source.length > 256) {
            return {'ok': false, 'error': '该文件为二进制资源，请在工坊查看'};
          }
          // Leave enough room for JSON escaping in the 32 KiB tool projection.
          var end = math.min(offset + 4608, source.length);
          if (end < source.length && _lowSurrogate(source.codeUnitAt(end))) end--;
          return {
            'ok': true,
            'appId': pkg.id,
            'revision': pkg.updatedAtMs,
            'file': file,
            'offset': offset,
            'source': source.substring(offset, end),
            if (end < source.length) 'nextOffset': end,
          };
        }
        final longFiles = jsonEncode(pkg.files).length > 20000;
        final includeFiles = payload['includeFiles'] != false && !longFiles;
        final skills = GbMiniAppSkillRegistry.instance.skillsForApp(pkg.id);
        return <String, dynamic>{
          'ok': true,
          'app': <String, dynamic>{
            'id': pkg.id,
            'name': pkg.name,
            'subtitle': pkg.subtitle,
            'icon': pkg.icon,
            'accent': pkg.accent,
            'runtimeKind': pkg.runtimeKind.name,
            'entryFile': pkg.entryFile,
            'widgetFile': pkg.widgetFile,
            'builtIn': pkg.builtIn,
            'importedCopy': pkg.importedCopy,
            'permissions': pkg.permissions,
            'revision': pkg.updatedAtMs,
          },
          if (!pkg.files.containsKey('script.json') && pkg.scriptingMeta.isNotEmpty)
            'manifest': pkg.scriptingMeta,
          'fileNames': pkg.files.keys.toList(),
          if (longFiles) 'readFiles': '使用 miniapp_inspect 的 file、revision 和 nextOffset 分页读取源码。',
          'skills': [for (final s in skills) s.toJson()],
          if (includeFiles)
            'files': <String, String>{
              for (final e in pkg.files.entries)
                e.key: (e.value.startsWith('data:') && e.value.length > 256)
                    ? '[binary data-url, ${e.value.length} chars]'
                    : e.value,
            },
        };

      case 'open':
        final appId = (payload['appId'] ?? '').toString().trim();
        final mode = (payload['mode'] ?? 'run').toString().trim().toLowerCase();
        final pkg = GbMiniAppRegistry.instance.findById(appId);
        if (pkg == null) {
          return <String, dynamic>{'ok': false, 'error': '未找到小程序 "$appId"'};
        }
        if (appController == null || !const {'run', 'ide', 'studio', 'edit'}.contains(mode)) {
          return {'ok': false, 'retryable': false, 'error': '请在前台使用 run 或 ide 模式打开项目'};
        }
        if (mode == 'run' && pkg.requiresSkillConsent) {
          if (editScope?.canRun(pkg) != true || appController.openChatProject?.call(pkg) != true) {
            return {'ok': false, 'retryable': false, 'error': '请点对话中的「打开小程序」或从工坊打开；未自动启动。'};
          }
        } else {
          final decision = await appController.requestChatMiniAppLaunch(
            pkg,
            openInStudioIde: mode != 'run',
            stillCurrent: stillCurrent,
          );
          if (decision != MiniAppLaunchDecision.requested) {
            final (code, error) = switch (decision) {
              MiniAppLaunchDecision.chatChanged =>
                ('open_chat_changed', '原对话已改变，未打开小程序。'),
              MiniAppLaunchDecision.revisionChanged =>
                ('open_revision_changed', '小程序已更新或删除，未打开。请重新确认当前版本。'),
              _ => ('open_unavailable', '当前界面没有接受打开请求，未打开小程序。请在 GrassBag 中手动打开。'),
            };
            return {'ok': false, 'requested': false, 'retryable': false, 'code': code, 'error': error};
          }
        }
        return {
          'ok': true,
          'appId': pkg.id,
          'mode': mode,
          'requested': true,
          'message': '已请求打开「${pkg.name}」，请在设备上确认实际显示。',
        };

      case 'build':
        return _handleBuildRpc(
          payload: payload,
          appState: appState,
          appController: appController,
          approveBuild: approveBuild,
          reviews: reviews,
          editScope: editScope,
          stillCurrent: stillCurrent,
        );

      case 'preview_push':
        return runTransientPreviewPush(payload);

      default:
        return <String, dynamic>{'ok': false, 'error': '不支持的 miniapp RPC 操作: $op'};
    }
  }

  static bool _lowSurrogate(int c) => c >= 0xdc00 && c <= 0xdfff;

  /// Strips `//` line comments, `/* ... */` block comments, and trailing commas
  /// from JSONC files such as `tsconfig.json` / `jsconfig.json` while
  /// preserving string literals intact.
  static String _stripJsoncComments(String src) {
    final out = StringBuffer();
    var inStr = false;
    var escaped = false;
    for (var i = 0; i < src.length; i++) {
      final ch = src[i];
      if (inStr) {
        out.write(ch);
        if (escaped) {
          escaped = false;
        } else if (ch == r'\') {
          escaped = true;
        } else if (ch == '"') {
          inStr = false;
        }
        continue;
      }
      if (ch == '"') {
        inStr = true;
        out.write(ch);
        continue;
      }
      if (ch == '/' && i + 1 < src.length) {
        final next = src[i + 1];
        if (next == '/') {
          i += 2;
          while (i < src.length && src[i] != '\n') {
            i++;
          }
          if (i < src.length) out.write('\n');
          continue;
        }
        if (next == '*') {
          i += 2;
          while (i + 1 < src.length && !(src[i] == '*' && src[i + 1] == '/')) {
            if (src[i] == '\n') out.write('\n');
            i++;
          }
          i++; // skip closing '/'
          continue;
        }
      }
      out.write(ch);
    }
    return out.toString().replaceAll(RegExp(r',(\s*[}\]])'), r'$1');
  }

  /// The only suggested recovery is a read of the same installed project.
  /// Do not send a new revision number by itself: swapping it into an old
  /// proposal would bypass the user's intervening changes.
  static Map<String, dynamic> _buildRevisionConflict(
    String id,
    GbMiniAppPackage? installed, {
    bool allowImported = false,
  }) {
    final canInspect = installed != null &&
        installed.isScripting &&
        !installed.builtIn &&
        (!installed.importedCopy || allowImported);
    return {
      'ok': false,
      'saved': false,
      'retryable': false,
      'code': 'revision_conflict',
      'error': canInspect
          ? '项目版本已变化，旧检查和草稿均不可用。请先用 miniapp_inspect 从头读取同一项目，再评估原需求；不要重发旧源码或只替换 baseRevision。'
          : '原项目已删除或不再可编辑，未保存。不要重新创建它或替换为其他项目，请先向用户确认。',
      if (canInspect)
        'recovery': {
          'tool': 'miniapp_inspect',
          'args': {'appId': id},
        },
    };
  }

  static Future<Map<String, dynamic>> _handleBuildRpc({
    required Map<String, dynamic> payload,
    GrassBagAppState? appState,
    GrassBagController? appController,
    MiniAppBuildApproval? approveBuild,
    MiniAppReviewQueue? reviews,
    MiniAppEditScope? editScope,
    bool Function()? stillCurrent,
  }) async {
    Map<String, dynamic> reject(String message, {bool retryable = false}) =>
        {'ok': false, 'saved': false, 'error': message, 'retryable': retryable};
    final proposalId = payload['proposalId'];
    if (proposalId != null) {
      if (proposalId is! String || payload.keys.any((k) => k != 'proposalId' && k != 'openAfter')) {
        return reject('提交审核时只传 proposalId，不可替换已预检的源码。');
      }
      final proposal = reviews?.take(proposalId);
      if (proposal == null) return reject('草稿已过期、已使用或对话已变化，未保存。请确认后重新预检。');
      if (editScope?.checkOnly == true) return reject('本轮只检查，不保存。');
      final original = proposal.review.previous;
      if (editScope?.allowsTarget(original) == false) {
        return reject('草稿不是当前选择的小程序，未保存。请重新确认目标。');
      }
      bool directAllowed() => editScope?.accepts(
          proposal.review.candidate, original: original, newId: original == null) == true;
      if (proposal.direct && !directAllowed()) return reject('对话、项目或权限已变化，未保存。');
      return _applyReview(proposal.review, approveBuild, stillCurrent, appController,
          payload['openAfter'] == true, direct: proposal.direct ? directAllowed : null);
    }
    final rawId = (payload['appId'] ?? payload['id'] ?? '').toString().trim();
    if (payload['id'] != null && payload['id'].toString().trim() != rawId) {
      return reject('appId 和 id 指向不同项目，未保存。请先确认目标。');
    }
    final name = (payload['name'] ?? '').toString().trim();
    final description = (payload['description'] ?? payload['subtitle'] ?? '').toString().trim();
    final icon = (payload['icon'] ?? '').toString().trim();
    final accent = (payload['accent'] ?? payload['color'] ?? '').toString().trim();
    final entryFile = (payload['entryFile'] ?? '').toString().trim();
    final rawFiles = payload['files'];
    final rawDeletes = payload['deleteFiles'];
    final openAfter = payload['openAfter'] == true;
    if (rawId.isNotEmpty && !RegExp(r'^[a-zA-Z0-9][a-zA-Z0-9_-]{0,127}$').hasMatch(rawId)) {
      return reject('请使用字母、数字、下划线或短横线作为项目 ID');
    }
    final registry = GbMiniAppRegistry.instance;
    final existing = rawId.isNotEmpty ? registry.findById(rawId) : null;
    if (editScope?.allowsTarget(existing) == false) {
      return reject('只能修改当前选择的小程序。请先核对 miniapp_list 的 activeProject 并重新读取，不要新建副本。');
    }
    final importedAuthorized = existing != null &&
        existing.importedCopy &&
        editScope?.allowsImportedTarget(existing.id) == true;
    if (existing != null &&
        (existing.builtIn || !existing.isScripting || (existing.importedCopy && !importedAuthorized))) {
      return reject('原始项目不能由此工具覆盖，请使用新 ID 创建副本');
    }
    if (reviews != null && existing != null && !payload.containsKey('baseRevision')) {
      return reject('请先 miniapp_inspect，使用 app.revision 作为 baseRevision 修改已有项目。');
    }
    // Models sometimes invent a slug (or a zero revision) from the title.
    // Do not issue a review ticket, silently strip identity or turn an edit
    // into a create. A corrected preflight still goes through every check.
    final base = payload['baseRevision'];
    if (reviews != null &&
        existing == null &&
        (rawId.isNotEmpty || base == 0) &&
        (base == null || base == 0) &&
        (rawDeletes == null || rawDeletes is List && rawDeletes.isEmpty) &&
        rawFiles is Map && rawFiles.isNotEmpty &&
        editScope?.canSuggestNewBuild == true) {
      return {
        ...reject('尚未预检或保存。保留完整源码及测试，移除顶层 appId、id、baseRevision 后重新预检。'
            '${MiniAppEditScope.createHint}', retryable: true),
        'code': 'new_app_identity',
      };
    }
    if (payload.containsKey('baseRevision') && payload['baseRevision'] != existing?.updatedAtMs) {
      return rawId.isEmpty
          ? reject('baseRevision 必须和已安装项目的 appId 一起提供。')
          : _buildRevisionConflict(
              rawId,
              existing,
              allowImported: editScope?.allowsImportedTarget(rawId) == true,
            );
    }
    if (rawFiles is! Map ||
        rawFiles.length > 256 ||
        rawFiles.entries
            .any((e) => e.key is! String || !isSafeScriptingPath(e.key as String) || e.value is! String) ||
        (rawDeletes != null &&
            (rawDeletes is! List ||
                rawDeletes.length > 256 ||
                rawDeletes.any((p) => p is! String || !isSafeScriptingPath(p))))) {
      return reject('请提交合法的相对文件路径和文本源码，最多 256 个文件', retryable: true);
    }
    final mergedFiles = <String, String>{
      if (existing != null) ...existing.files,
    };
    for (final e in rawFiles.entries) {
      mergedFiles[e.key as String] = e.value as String;
    }
    if (rawDeletes is List) {
      for (final d in rawDeletes) {
        mergedFiles.remove(d.toString().trim());
      }
    }
    if (mergedFiles.isEmpty) {
      return <String, dynamic>{
        'ok': false,
        'error': 'miniapp_build 需要至少提供一个源码文件（如 files: { "index.tsx": "..." }）',
      };
    }

    if (mergedFiles.length > 256 ||
        mergedFiles.keys.map((k) => k.toLowerCase()).toSet().length != mergedFiles.length ||
        mergedFiles.values.any((src) => src.length > 2 * 1024 * 1024) ||
        mergedFiles.values.fold<int>(0, (len, src) => len + src.length) > 8 * 1024 * 1024) {
      return reject('文件路径冲突或项目太大，请缩小后重试');
    }
    final resolvedId = rawId.isNotEmpty ? rawId : 'app-${DateTime.now().microsecondsSinceEpoch}';
    // Extract optional metadata / skills from `script.json`
    Map<String, dynamic> meta = Map<String, dynamic>.from(existing?.scriptingMeta ?? const {});
    if (mergedFiles.containsKey('script.json')) {
      try {
        final parsed = jsonDecode(mergedFiles['script.json']!);
        if (parsed is! Map) {
          return reject('script.json:1:1 应为 JSON 对象', retryable: true);
        }
        meta = Map<String, dynamic>.from(parsed);
      } on FormatException catch (e) {
        final source = mergedFiles['script.json']!;
        final prefix = source.substring(0, (e.offset ?? 0).clamp(0, source.length));
        final lines = prefix.split('\n');
        return reject('script.json:${lines.length}:${lines.last.length + 1} JSON 语法错误', retryable: true);
      }
    }
    if (payload['skills'] is List) {
      meta['skills'] = payload['skills'];
    }
    final declared = meta['entry'] ?? meta['entryFile'];
    if (declared != null && declared is! String) {
      return reject('script.json:1:1 入口必须是字符串', retryable: true);
    }
    final resolvedEntry =
        (entryFile.isNotEmpty ? entryFile : (declared?.toString() ?? existing?.entryFile ?? 'index.tsx'))
            .trim()
            .replaceFirst(RegExp(r'^\./'), '');
    if (!isScriptModule(resolvedEntry) ||
        mergedFiles[resolvedEntry]?.trim().isNotEmpty != true ||
        ScriptingPackageImporter.isExtensionOnly(resolvedEntry)) {
      return reject('入口 $resolvedEntry 不存在、为空或仅能作为系统扩展，请指定应用入口', retryable: true);
    }
    meta['_gbAiReview'] = true;
    final resolvedName = name.isNotEmpty
        ? name
        : (meta['name']?.toString().trim().isNotEmpty == true
            ? meta['name'].toString().trim()
            : (existing?.name ?? resolvedId));
    final resolvedDesc = description.isNotEmpty
        ? description
        : (meta['description']?.toString().trim() ?? existing?.subtitle ?? '');
    final resolvedIcon = icon.isNotEmpty
        ? icon
        : (meta['icon']?.toString().trim().isNotEmpty == true
            ? meta['icon'].toString().trim()
            : (existing?.icon ?? 'sparkles'));
    final resolvedAccent = accent.isNotEmpty
        ? accent
        : (meta['color']?.toString().trim().isNotEmpty == true
            ? meta['color'].toString().trim()
            : (existing?.accent ?? 'teal'));

    var pkg = GbMiniAppPackage(
      id: resolvedId,
      name: resolvedName,
      subtitle: resolvedDesc,
      icon: resolvedIcon,
      accent: resolvedAccent,
      version: existing?.version ?? '1.0.0',
      author: existing?.author ?? 'AI 协作构建',
      builtIn: false,
      runtimeKind: GbMiniAppRuntimeKind.scripting,
      initialPage: 'home',
      pages: const <String, GbMiniAppPageSpec>{},
      entryFile: resolvedEntry,
      widgetFile: mergedFiles.containsKey('widget.tsx') ? 'widget.tsx' : existing?.widgetFile,
      files: mergedFiles,
      permissions: existing?.permissions ?? const <String>[],
      scriptingMeta: meta,
      updatedAtMs: DateTime.now().millisecondsSinceEpoch,
    );

    if (!mergedFiles.containsKey('script.json') ||
        (entryFile.isNotEmpty && declared != resolvedEntry) ||
        payload['skills'] is List) {
      final withManifest = Map<String, String>.from(mergedFiles);
      withManifest['script.json'] = const JsonEncoder.withIndent('  ').convert(
        ScriptingPackageImporter.buildScriptJson(pkg),
      );
      pkg = pkg.copyWith(files: withManifest);
    }

    final permissions = GbMiniAppPermissionManager.detectPermissions(pkg);
    pkg = pkg.copyWith(permissions: permissions.map((p) => p.id).toList());
    Map<String, dynamic>? invalidatedPreflight() {
      // Do not disclose a recovery target or diagnostic to an old context.
      if (stillCurrent?.call() == false) return reject('对话已变化，未保存。');
      if (existing == null) return null;
      final installed = registry.findById(existing.id);
      return installed?.updatedAtMs == existing.updatedAtMs
          ? null
          : _buildRevisionConflict(
              existing.id,
              installed,
              allowImported: importedAuthorized,
            );
    }

    // Tests may not opt out of validation, see real user data or write the
    // existing project's sandbox. Nothing has been saved or launched yet.
    final GbMiniAppTestReport report;
    try {
      report = await runFullSuite(pkg).timeout(const Duration(seconds: 12));
    } on TimeoutException {
      return invalidatedPreflight() ?? reject('自测超时，未保存或启用程序');
    }
    // An IDE save or delete can finish while the snapshot is being tested.
    // Neither a fresh approval ticket nor retryable diagnostics are valid for it.
    final invalidated = invalidatedPreflight();
    if (invalidated != null) return invalidated;
    final summary = <String, dynamic>{
      'appId': pkg.id,
      'name': pkg.name,
      'fileCount': pkg.files.length,
      'testReport': report.toJson(),
      'testMarkdown': report.toAiFeedbackMarkdown(),
    };
    if (!report.passed) {
      return {...summary, ...reject('自测未通过，原项目未更改。请按文件、行号修复后重新提交完整修改。', retryable: true)};
    }
    final changed = [
      for (final k in pkg.files.keys)
        if (existing?.files[k] != pkg.files[k]) k
    ]..sort();
    final deleted = [
      for (final k in existing?.files.keys ?? const <String>[])
        if (!pkg.files.containsKey(k)) k
    ]..sort();
    final proposal = (previous: existing, candidate: pkg, report: report, changed: changed, deleted: deleted);
    if (reviews != null || payload['previewOnly'] == true) {
      final checkOnly = editScope?.checkOnly == true;
      final direct = !checkOnly && reviews != null && editScope?.accepts(
          pkg, original: existing, newId: rawId.isEmpty) == true;
      // No caller-controlled flag bypasses preflight. Even a full-access
      // request has to submit the exact, single-use ticket from this turn.
      bool valid() => stillCurrent?.call() != false && (!direct || editScope!.current());
      return {
        'ok': true,
        'saved': false,
        'preview': true,
        'savePolicy': checkOnly || reviews == null ? 'check_only' : direct ? 'direct' : 'review',
        if (reviews != null && !checkOnly) 'proposalId': reviews.remember(proposal, valid, direct: direct),
        'changedFiles': changed,
        'deletedFiles': deleted,
        'permissions': pkg.permissions,
        if (existing != null) 'baseRevision': existing.updatedAtMs,
        'next': reviews == null || checkOnly ? '本轮只检查，未保存，请勿提交。'
            : direct ? '仅传 proposalId 调用 miniapp_build 应用到当前项目，不再弹窗。'
            : '仅传 proposalId 调用 miniapp_build 请求用户审阅。',
        ...summary,
      };
    }
    return _applyReview(proposal, approveBuild, stillCurrent, appController, openAfter);
  }

  static Future<Map<String, dynamic>> _applyReview(
    MiniAppBuildReview proposal,
    MiniAppBuildApproval? approveBuild,
    bool Function()? stillCurrent,
    GrassBagController? appController,
    bool openAfter, {
    bool Function()? direct,
  }) async {
    final registry = GbMiniAppRegistry.instance;
    final (:previous, :candidate, :report, :changed, :deleted) = proposal;
    final pkg = candidate;
    final existing = previous;
    final summary = <String, dynamic>{
      'appId': pkg.id,
      'name': pkg.name,
      'fileCount': pkg.files.length,
      'testReport': report.toJson(),
      'testMarkdown': report.toAiFeedbackMarkdown(),
    };
    Map<String, dynamic> reject(String message) =>
        {'ok': false, 'saved': false, 'retryable': false, 'error': message};
    Map<String, dynamic>? revisionConflict() {
      final installed = registry.findById(pkg.id);
      if (installed?.updatedAtMs == existing?.updatedAtMs) return null;
      return existing == null
          ? reject('新项目 ID 已被占用，未保存。请勿覆盖现有项目。')
          : _buildRevisionConflict(
              existing.id,
              installed,
              allowImported: existing.importedCopy,
            );
    }

    if (stillCurrent?.call() == false) return reject('对话已变化，未保存。');
    final conflict = revisionConflict();
    if (conflict != null) return conflict;
    if (approveBuild == null) {
      return {...summary, ...reject('没有可接受变更的前台页面，未保存')};
    }
    final approved = direct != null ? direct() :
        await approveBuild(proposal).timeout(const Duration(seconds: 120), onTimeout: () => false);
    if (!approved || stillCurrent?.call() == false) {
      return {...summary, ...reject('未获确认或对话已变化，未保存。请勿自动重试。')};
    }
    try {
      final saved =
          await registry.saveIfCurrent(pkg, revision: existing?.updatedAtMs,
              stillCurrent: () => stillCurrent?.call() != false && direct?.call() != false);
      if (!saved) {
        return stillCurrent?.call() == false
            ? reject('对话已变化，未保存。')
            : revisionConflict() ?? reject('审批范围已变化，未保存。请勿自动重试。');
      }
    } catch (_) {
      return {...summary, ...reject('无法保存到设备，原项目已保留。请检查存储空间。')};
    }
    await GbMiniAppSkillRegistry.instance.ensureLoaded();
    final installed = registry.findById(pkg.id)!;
    final opened = direct == null && openAfter && appController != null && stillCurrent?.call() != false;
    if (opened) appController.requestLaunchMiniApp(installed, openInStudioIde: true);
    final skills = GbMiniAppSkillRegistry.instance.skillsForApp(pkg.id);
    return <String, dynamic>{
      ...summary,
      'ok': true,
      'saved': true,
      'revision': installed.updatedAtMs,
      'changedFiles': changed,
      'deletedFiles': deleted,
      'skills': [for (final s in skills) s.toJson()],
      if (opened) 'openedStudio': true,
    };
  }
}

class _TransientPreviewSessionEntry {
  _TransientPreviewSessionEntry({
    required this.store,
    required this.lastAccessedAt,
  });

  final Map<String, Object?> store;
  DateTime lastAccessedAt;
  int totalBytes = 0;
}
