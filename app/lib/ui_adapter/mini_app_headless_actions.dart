part of 'mini_app_skill_registry.dart';

/// Only the local state subset of the UI protocol is safe without a live
/// runner. Keep this closed by default: no Flutter context, host, clipboard,
/// fallback navigation or implicit approval. The controller is disposable
/// scratch state; only the registry can commit a fully successful plan.
class _ActionIssue implements Exception {
  const _ActionIssue(this.code, this.path, this.message);
  final String code;
  final String path;
  final String message;
}

class _StepBindings extends GbExpressionContext {
  _StepBindings(Map<String, dynamic> state, this.args, this.path) : super(state: state);
  final Map<String, dynamic> args;
  final String path;

  // Resolve parameters exactly once. Values supplied by callers are data, not
  // another round of templates, actions, destination keys or confirmation flags.
  @override
  Object? evaluate(String rawExpr) {
    final expression = rawExpr.trim();
    if (expression.startsWith('args.')) {
      final name = expression.substring(5);
      if (!args.containsKey(name)) {
        throw _ActionIssue('MISSING_ARGUMENT', path, '缺少技能引用的参数，请检查 args。');
      }
      return args[name];
    }
    return super.evaluate(expression);
  }
}

class _LocalActionPlan {
  static const _permitted = {
    'set_state',
    'toggle_state',
    'increment',
    'append_item',
    'toggle_item',
    'remove_item',
    'reset_state',
  };
  static const _foreground = {
    'navigate',
    'pop',
    'toast',
    'copy',
    'open_url',
    'open_host_settings',
    'dsh_prompt',
    'sdui_action',
  };
  final _steps = <({String path, GbUiAction action})>[];
  int _count = 0;

  _LocalActionPlan(Map<String, dynamic> root) {
    _check(root, 'action', 0);
  }

  void _check(Object? node, String path, int depth) {
    Never bad(String message) => throw _ActionIssue('INVALID_ACTION', path, message);
    if (depth > 16 || ++_count > 256) bad('批次过深或步骤过多，请拆分。');
    if (node is! Map<String, dynamic>) bad('步骤必须是包含 type 的动作对象。');
    if (node['type'] is! String) bad('请声明动作 type。');
    final kind = (node['type'] as String).trim().toLowerCase();
    if (_foreground.contains(kind) ||
        node['destructive'] == true ||
        node['style'] == 'danger' ||
        node['confirm'] == true ||
        node['requiresConfirmation'] == true ||
        ['confirmTitle', 'confirmText', 'confirmMessage']
            .any((k) => node[k]?.toString().isNotEmpty == true)) {
      throw _ActionIssue('FOREGROUND_REQUIRED', path, '需要前台操作或单独确认，请自行打开小程序。');
    }
    if (kind == 'batch') {
      final children = node['steps'];
      if (children is! List || children.isEmpty) bad('batch 需要非空 steps 数组。');
      for (var i = 0; i < children.length; i++) {
        _check(children[i], '$path.steps[$i]', depth + 1);
      }
      return;
    }
    if (!_permitted.contains(kind)) {
      throw _ActionIssue('UNSUPPORTED_ACTION', path, '此动作不支持后台执行，请检查技能定义。');
    }
    if (node.containsKey('steps')) bad('只有 batch 可以包含步骤。');
    if (node['payload'] != null && node['payload'] is! Map<String, dynamic>) bad('payload 必须是对象。');
    final action = GbUiAction.tryParse(node);
    if (action == null) bad('动作格式无效。');
    if (kind != 'reset_state') {
      final target = node['target'] ?? node['key'] ?? node['id'];
      if (target is! String ||
          target.trim().isEmpty ||
          action.target != target ||
          target.contains('{{') ||
          target.split('.').any((p) => p.trim().isEmpty)) {
        bad('请指定固定的本地状态 target。');
      }
      if (kind.endsWith('_item') && target.contains('.')) bad('列表动作须指向顶层列表。');
      if (kind == 'set_state' && action.value == null && !node.containsKey('value')) bad('缺少 value。');
    }
    _steps.add((path: path, action: action));
  }

  Future<void> stage(GbMiniAppController ctrl, Map<String, dynamic> args) async {
    for (final step in _steps) {
      final action = step.action;
      final path = step.path;
      Never bad(String reason) => throw _ActionIssue('INVALID_STATE_ACTION', path, reason);
      final target = action.target?.trim() ?? '';
      final kind = action.type.trim().toLowerCase();
      final expr = _StepBindings(ctrl.state, args, path);
      final payload = action.payload ?? const <String, dynamic>{};
      Object? value(Object? raw) => expr.resolve(raw, deep: true);
      num number(Object? raw) {
        final parsed = raw is num
            ? raw
            : raw is String
                ? num.tryParse(raw)
                : null;
        if (parsed == null || !parsed.isFinite) bad('需要有效数字。');
        return parsed;
      }

      final segments = target.split('.');
      Object? parent = ctrl.state;
      for (final segment in segments.take(segments.length - 1)) {
        parent = (parent as Map?)?[segment];
        if (parent != null && parent is! Map) bad('目标路径会覆盖已有的非对象数据。');
      }
      final old = ctrl.readStateValue(target);
      switch (kind) {
        case 'set_state':
          final next = value(action.value);
          if (next == null && action.value != null) bad('未找到要设置的值。');
          ctrl.setStateValue(target, next);
        case 'toggle_state':
          ctrl.toggleState(target);
        case 'increment':
          final by = number(value(action.value ?? payload['by'] ?? 1));
          final min = payload['min'] == null ? null : number(value(payload['min']));
          final max = payload['max'] == null ? null : number(value(payload['max']));
          if (min != null && max != null && min > max) bad('min 不能大于 max。');
          if (old != null) number(old);
          ctrl.increment(target, by: by, min: min, max: max);
          number(ctrl.readStateValue(target));
        case 'append_item':
          if (old != null && old is! List) bad('目标不是列表。');
          final clear = payload['clearKey'];
          if (clear != null &&
              (clear is! String || clear.contains('.') || clear.contains('{{') || clear.trim() == target)) {
            bad('请检查 clearKey。');
          }
          if (!ctrl.appendItem(target, value(action.value ?? payload['item']), clearKey: clear as String?)) {
            bad('要添加的内容为空。');
          }
        case 'toggle_item':
        case 'remove_item':
          final index = number(value(action.value ?? payload['index']));
          if (index < 0 || index != index.truncateToDouble() || old is! List || index >= old.length) {
            bad('列表位置不存在，请先读取最新数据。');
          }
          if (kind == 'toggle_item') {
            final field = payload['field'] ?? 'done';
            if (field is! String ||
                field.trim().isEmpty ||
                field.contains('{{') ||
                !ctrl.toggleListItemField(target, index.toInt(), field.trim())) {
              bad('无法切换该字段。');
            }
          } else if (!ctrl.removeItem(target, index.toInt())) {
            bad('无法移除该项。');
          }
        case 'reset_state':
          if (!await ctrl.resetState()) bad('重置未完成。');
        default:
          bad('此动作没有本地实现。');
      }
    }
  }
}

// =============================================================================
// Phase 3-C: Headless Multi-Entry Host (`intent.tsx` / `widget.tsx` /
//            `assistant_tool.tsx`) & `remoteResource` Update Checker
// =============================================================================

/// Result of executing a headless `intent.tsx` or `app_intents.tsx` entrypoint.
@immutable
class MiniAppIntentExecutionResult {
  const MiniAppIntentExecutionResult({
    required this.ok,
    required this.appId,
    required this.entryFile,
    this.output,
    this.outputType = 'void',
    this.outputText = '',
    this.error,
    this.errorStack,
    this.consoleLogs = const <String>[],
    this.durationMs = 0,
  });

  final bool ok;
  final String appId;
  final String entryFile;
  final Object? output;
  final String outputType;
  final String outputText;
  final String? error;
  final String? errorStack;
  final List<String> consoleLogs;
  final int durationMs;

  Map<String, dynamic> toJson() => <String, dynamic>{
        'ok': ok,
        'appId': appId,
        'entryFile': entryFile,
        'outputType': outputType,
        if (output != null) 'output': output,
        if (outputText.isNotEmpty) 'outputText': outputText,
        if (error != null && error!.isNotEmpty) 'error': error,
        if (errorStack != null && errorStack!.isNotEmpty) 'errorStack': errorStack,
        if (consoleLogs.isNotEmpty) 'consoleLogs': consoleLogs,
        'durationMs': durationMs,
      };
}

/// Reload policy captured from `Widget.present(view, reloadPolicy)` in `widget.tsx`.
@immutable
class MiniAppWidgetReloadPolicy {
  const MiniAppWidgetReloadPolicy({
    this.policy = 'atEnd',
    this.nextReloadAtMs,
    this.raw = const <String, dynamic>{},
  });

  /// `'atEnd'` | `'after'` | `'never'`
  final String policy;
  final int? nextReloadAtMs;
  final Map<String, dynamic> raw;

  Map<String, dynamic> toJson() => <String, dynamic>{
        'policy': policy,
        if (nextReloadAtMs != null) 'nextReloadAtMs': nextReloadAtMs,
        if (raw.isNotEmpty) 'raw': raw,
      };
}

/// Result of executing a `widget.tsx` entrypoint for a given WidgetKit family & parameter.
@immutable
class MiniAppWidgetExecutionResult {
  const MiniAppWidgetExecutionResult({
    required this.ok,
    required this.appId,
    required this.entryFile,
    required this.family,
    this.parameter = '',
    this.vnode,
    this.vnodeJson,
    this.reloadPolicy = const MiniAppWidgetReloadPolicy(),
    this.reloadRequested = false,
    this.error,
    this.errorStack,
    this.consoleLogs = const <String>[],
    this.durationMs = 0,
  });

  final bool ok;
  final String appId;
  final String entryFile;
  final String family;
  final String parameter;
  final ScriptingVNode? vnode;
  final Map<String, dynamic>? vnodeJson;
  final MiniAppWidgetReloadPolicy reloadPolicy;
  final bool reloadRequested;
  final String? error;
  final String? errorStack;
  final List<String> consoleLogs;
  final int durationMs;

  Map<String, dynamic> toJson() => <String, dynamic>{
        'ok': ok,
        'appId': appId,
        'entryFile': entryFile,
        'family': family,
        if (parameter.isNotEmpty) 'parameter': parameter,
        if (vnodeJson != null) 'vnode': vnodeJson,
        'reloadPolicy': reloadPolicy.toJson(),
        if (reloadRequested) 'reloadRequested': true,
        if (error != null && error!.isNotEmpty) 'error': error,
        if (errorStack != null && errorStack!.isNotEmpty) 'errorStack': errorStack,
        if (consoleLogs.isNotEmpty) 'consoleLogs': consoleLogs,
        'durationMs': durationMs,
      };
}

/// Result of executing an `AssistantTool` from `assistant_tool.tsx`.
@immutable
class MiniAppAssistantToolExecutionResult {
  const MiniAppAssistantToolExecutionResult({
    required this.ok,
    required this.appId,
    required this.entryFile,
    required this.toolName,
    this.result,
    this.summary = '',
    this.requiresApproval = false,
    this.approvalPrompt,
    this.availableTools = const <MiniAppAssistantToolDescriptor>[],
    this.error,
    this.errorStack,
    this.consoleLogs = const <String>[],
    this.durationMs = 0,
  });

  final bool ok;
  final String appId;
  final String entryFile;
  final String toolName;
  final Object? result;
  final String summary;
  final bool requiresApproval;
  final String? approvalPrompt;
  final List<MiniAppAssistantToolDescriptor> availableTools;
  final String? error;
  final String? errorStack;
  final List<String> consoleLogs;
  final int durationMs;

  Map<String, dynamic> toJson() => <String, dynamic>{
        'ok': ok,
        'appId': appId,
        'entryFile': entryFile,
        'toolName': toolName,
        if (result != null) 'result': result,
        if (summary.isNotEmpty) 'summary': summary,
        if (requiresApproval) 'requiresApproval': true,
        if (approvalPrompt != null && approvalPrompt!.isNotEmpty)
          'approvalPrompt': approvalPrompt,
        if (availableTools.isNotEmpty)
          'availableTools': [for (final t in availableTools) t.toJson()],
        if (error != null && error!.isNotEmpty) 'error': error,
        if (errorStack != null && errorStack!.isNotEmpty) 'errorStack': errorStack,
        if (consoleLogs.isNotEmpty) 'consoleLogs': consoleLogs,
        'durationMs': durationMs,
      };
}

/// Lightweight HTTP response model for `checkRemoteResourceUpdate` (injectable for offline tests).
@immutable
class MiniAppRemoteResourceResponse {
  const MiniAppRemoteResourceResponse({
    required this.status,
    required this.url,
    this.headers = const <String, String>{},
    required this.bodyBytes,
  });

  final int status;
  final String url;
  final Map<String, String> headers;
  final List<int> bodyBytes;

  bool get ok => status >= 200 && status < 300;
  String get bodyText => utf8.decode(bodyBytes, allowMalformed: true);
}

typedef MiniAppRemoteResourceFetcher = Future<MiniAppRemoteResourceResponse> Function(
  Uri uri,
  Map<String, String> headers,
  Duration timeout,
);

/// Result of checking `script.json`'s `remoteResource` for available updates.
@immutable
class MiniAppRemoteResourceCheckResult {
  const MiniAppRemoteResourceCheckResult({
    required this.ok,
    required this.hasUpdate,
    required this.url,
    this.autoUpdateInterval,
    this.localVersion,
    this.remoteVersion,
    this.localEtag,
    this.remoteEtag,
    this.localHash,
    this.remoteHash,
    this.statusCode,
    this.changeSummary = '',
    this.error,
    this.ssrfBlocked = false,
  });

  final bool ok;
  final bool hasUpdate;
  final String url;
  final num? autoUpdateInterval;
  final String? localVersion;
  final String? remoteVersion;
  final String? localEtag;
  final String? remoteEtag;
  final String? localHash;
  final String? remoteHash;
  final int? statusCode;
  final String changeSummary;
  final String? error;
  final bool ssrfBlocked;

  Map<String, dynamic> toJson() => <String, dynamic>{
        'ok': ok,
        'hasUpdate': hasUpdate,
        'url': url,
        if (autoUpdateInterval != null) 'autoUpdateInterval': autoUpdateInterval,
        if (localVersion != null) 'localVersion': localVersion,
        if (remoteVersion != null) 'remoteVersion': remoteVersion,
        if (localEtag != null) 'localEtag': localEtag,
        if (remoteEtag != null) 'remoteEtag': remoteEtag,
        if (localHash != null) 'localHash': localHash,
        if (remoteHash != null) 'remoteHash': remoteHash,
        if (statusCode != null) 'statusCode': statusCode,
        if (changeSummary.isNotEmpty) 'changeSummary': changeSummary,
        if (error != null && error!.isNotEmpty) 'error': error,
        if (ssrfBlocked) 'ssrfBlocked': true,
      };
}

class _RegisteredAssistantTool {
  const _RegisteredAssistantTool({
    required this.descriptor,
    required this.handler,
  });

  final MiniAppAssistantToolDescriptor descriptor;
  final ScriptingCallable handler;
}

/// Headless multi-entry execution host for `.scripting` packages (`widget.tsx`,
/// `intent.tsx` / `app_intents.tsx`, `assistant_tool.tsx`) and `remoteResource`
/// update verification.
abstract final class MiniAppMultiEntryHost {
  static List<MiniAppEntrypointDescriptor> discoverEntrypoints(
    GbMiniAppPackage package, {
    Map<String, String>? filesOverride,
  }) =>
      MiniAppEntrypointRegistry.discoverEntrypoints(package, overrideFiles: filesOverride);

  static List<MiniAppAssistantToolDescriptor> listAssistantTools(
    Iterable<GbMiniAppPackage> packages,
  ) {
    final out = <MiniAppAssistantToolDescriptor>[];
    for (final pkg in packages) {
      out.addAll(MiniAppEntrypointRegistry.discoverAssistantTools(pkg));
    }
    return out;
  }

  /// Executes `intent.tsx` or `app_intents.tsx` headlessly with injected `Intent`
  /// and `Script.queryParameters` bindings, returning structured output/error details.
  static Future<MiniAppIntentExecutionResult> runIntentEntrypoint({
    required GbMiniAppPackage package,
    Object? intentInput,
    List<String>? textsParameter,
    List<String> urlsParameter = const <String>[],
    List<String> filePathsParameter = const <String>[],
    Map<String, Object?> queryParameters = const <String, Object?>{},
    String? intentName,
    String? entryFileOverride,
    Map<String, String>? filesOverride,
    bool calledFromShortcuts = true,
    bool calledFromShareSheet = false,
    bool persistStorage = false,
    Duration timeout = const Duration(seconds: 20),
  }) async {
    final sw = Stopwatch()..start();
    final files = filesOverride ?? package.files;
    final targetFile = _resolveEntryFile(
      package: package,
      files: files,
      kind: MiniAppEntrypointKind.intent,
      entryFileOverride: entryFileOverride,
    );
    if (targetFile == null) {
      return MiniAppIntentExecutionResult(
        ok: false,
        appId: package.id,
        entryFile: entryFileOverride ?? 'intent.tsx',
        error: '未在小程序「${package.name}」中找到 intent.tsx / app_intents.tsx 入口',
        durationMs: sw.elapsedMilliseconds,
      );
    }

    final effectiveTexts = textsParameter ??
        (intentInput is String
            ? <String>[intentInput]
            : intentInput is List
                ? <String>[for (final item in intentInput) item.toString()]
                : const <String>[]);
    final effectiveShortcutParam =
        intentInput ?? (effectiveTexts.isNotEmpty ? effectiveTexts.first : null);

    var exitCalled = false;
    Object? exitValue;
    final registeredIntents = <String, ScriptingCallable>{};

    final bridge = MiniAppHostBridge(
      package: package,
      persistKv: persistStorage,
    );
    final engine = ScriptingEngine(
      files: files,
      entryFile: targetFile,
      hostBindingsBuilder: (eng) {
        final base = Map<String, Object?>.from(bridge.buildBindings(eng));
        final baseScript = base['Script'] is Map
            ? Map<String, Object?>.from(base['Script'] as Map)
            : <String, Object?>{};
        baseScript['env'] = 'intent';
        baseScript['queryParameters'] = Map<String, Object?>.from(queryParameters);
        baseScript['exit'] = ScriptingHostFunction.sync((args) {
          exitCalled = true;
          exitValue = args.isNotEmpty ? args[0] : null;
          eng.requestExit(exitValue);
          return null;
        });
        base['Script'] = baseScript;

        final baseIntent = base['Intent'] is Map
            ? Map<String, Object?>.from(base['Intent'] as Map)
            : <String, Object?>{};
        baseIntent['isCalledFromShortcuts'] = calledFromShortcuts;
        baseIntent['isCalledFromShareSheet'] = calledFromShareSheet;
        baseIntent['textsParameter'] = List<String>.of(effectiveTexts);
        baseIntent['urlsParameter'] = List<String>.of(urlsParameter);
        baseIntent['filePathsParameter'] = List<String>.of(filePathsParameter);
        baseIntent['shortcutParameter'] = effectiveShortcutParam;
        base['Intent'] = baseIntent;

        final baseAppIntentMgr = base['AppIntentManager'] is Map
            ? Map<String, Object?>.from(base['AppIntentManager'] as Map)
            : <String, Object?>{};
        final origRegister = baseAppIntentMgr['register'];
        baseAppIntentMgr['register'] = ScriptingHostFunction.sync((args) {
          String name = 'default';
          ScriptingCallable? perform;
          if (args.isNotEmpty && args[0] is Map) {
            final cfg = args[0] as Map;
            name = (cfg['name'] ?? cfg['id'] ?? 'default').toString();
            if (cfg['perform'] is ScriptingCallable) {
              perform = cfg['perform'] as ScriptingCallable;
            }
          } else {
            name = args.isNotEmpty ? args[0]?.toString() ?? 'default' : 'default';
            if (args.length > 1 && args[1] is ScriptingCallable) {
              perform = args[1] as ScriptingCallable;
            }
          }
          if (perform != null) {
            registeredIntents[name] = perform;
          }
          if (origRegister is ScriptingCallable) {
            return origRegister.callSync(args);
          }
          return <String, Object?>{'name': name};
        });
        base['AppIntentManager'] = baseAppIntentMgr;
        return base;
      },
    );

    try {
      await bridge.hydrate();
      final exports = await engine.loadModuleExports(targetFile).timeout(timeout);
      if (!exitCalled && registeredIntents.isEmpty) {
        await Future<void>.delayed(Duration.zero);
      }

      Object? rawResult;
      final callArg = intentInput ?? (queryParameters.isNotEmpty ? queryParameters : null);

      if (intentName != null && registeredIntents.containsKey(intentName)) {
        rawResult = await _invokeCallable(
          registeredIntents[intentName]!,
          callArg != null ? <Object?>[callArg] : const <Object?>[],
          timeout,
        );
      } else if (exitCalled) {
        rawResult = exitValue;
      } else if (intentName != null && exports[intentName] is ScriptingCallable) {
        rawResult = await _invokeCallable(
          exports[intentName] as ScriptingCallable,
          callArg != null ? <Object?>[callArg] : const <Object?>[],
          timeout,
        );
      } else if (registeredIntents.isNotEmpty) {
        final target = registeredIntents.values.first;
        rawResult = await _invokeCallable(
          target,
          callArg != null ? <Object?>[callArg] : const <Object?>[],
          timeout,
        );
      } else if (exports['default'] is ScriptingCallable) {
        rawResult = await _invokeCallable(
          exports['default'] as ScriptingCallable,
          callArg != null ? <Object?>[callArg] : const <Object?>[],
          timeout,
        );
      } else if (exports['run'] is ScriptingCallable) {
        rawResult = await _invokeCallable(
          exports['run'] as ScriptingCallable,
          callArg != null ? <Object?>[callArg] : const <Object?>[],
          timeout,
        );
      } else if (exports['perform'] is ScriptingCallable) {
        rawResult = await _invokeCallable(
          exports['perform'] as ScriptingCallable,
          callArg != null ? <Object?>[callArg] : const <Object?>[],
          timeout,
        );
      } else if (exports.containsKey('default')) {
        rawResult = exports['default'];
      }

      if (exitCalled && rawResult == null) {
        rawResult = exitValue;
      }

      if (persistStorage) {
        await bridge.flushStorageNow();
      }

      final normalized = _normalizeIntentOutput(rawResult);
      return MiniAppIntentExecutionResult(
        ok: true,
        appId: package.id,
        entryFile: targetFile,
        output: normalized.value,
        outputType: normalized.type,
        outputText: normalized.text,
        consoleLogs: _collectConsoleLogs(engine),
        durationMs: sw.elapsedMilliseconds,
      );
    } catch (e, st) {
      return MiniAppIntentExecutionResult(
        ok: false,
        appId: package.id,
        entryFile: targetFile,
        error: _formatRuntimeError(e),
        errorStack: st.toString(),
        consoleLogs: _collectConsoleLogs(engine),
        durationMs: sw.elapsedMilliseconds,
      );
    } finally {
      engine.dispose();
      bridge.dispose();
    }
  }

  /// Executes `widget.tsx` with injected `Widget.family` / `Widget.parameter`, capturing
  /// the resolved VNode tree from `Widget.present(...)` and its `reloadPolicy`.
  static Future<MiniAppWidgetExecutionResult> runWidgetEntrypoint({
    required GbMiniAppPackage package,
    String family = 'systemMedium',
    String parameter = '',
    String? entryFileOverride,
    Map<String, String>? filesOverride,
    bool persistStorage = false,
    Duration timeout = const Duration(seconds: 20),
  }) async {
    final sw = Stopwatch()..start();
    final normFamily = family.trim();
    final displaySize = kScriptingWidgetFamilySizes[normFamily];
    if (displaySize == null) {
      return MiniAppWidgetExecutionResult(
        ok: false,
        appId: package.id,
        entryFile: entryFileOverride ?? 'widget.tsx',
        family: normFamily,
        parameter: parameter,
        error: '不支持的小组件尺寸家族 "$normFamily"（支持：${kScriptingWidgetFamilies.join(", ")}）',
        durationMs: sw.elapsedMilliseconds,
      );
    }

    final files = filesOverride ?? package.files;
    final targetFile = _resolveEntryFile(
      package: package,
      files: files,
      kind: MiniAppEntrypointKind.widget,
      entryFileOverride: entryFileOverride,
    );
    if (targetFile == null) {
      return MiniAppWidgetExecutionResult(
        ok: false,
        appId: package.id,
        entryFile: entryFileOverride ?? 'widget.tsx',
        family: normFamily,
        parameter: parameter,
        error: '未在小程序「${package.name}」中找到 widget.tsx 入口',
        durationMs: sw.elapsedMilliseconds,
      );
    }

    var reloadPolicy = const MiniAppWidgetReloadPolicy();
    var reloadRequested = false;

    void capturePresentation(ScriptingEngine eng, List<Object?> args) {
      final raw = args.isNotEmpty ? args[0] : null;
      if (raw is ScriptingVNode) {
        eng.presentWidget(raw);
      } else if (raw is ScriptingCallable) {
        eng.presentWidget(ScriptingVNode(tag: 'WidgetRoot', componentFn: raw));
      }
      if (args.length > 1 && args[1] != null) {
        reloadPolicy = _parseWidgetReloadPolicy(args[1]);
      }
    }

    final bridge = MiniAppHostBridge(
      package: package,
      persistKv: persistStorage,
    );
    final engine = ScriptingEngine(
      files: files,
      entryFile: targetFile,
      hostBindingsBuilder: (eng) {
        final base = Map<String, Object?>.from(bridge.buildBindings(eng));
        final baseScript = base['Script'] is Map
            ? Map<String, Object?>.from(base['Script'] as Map)
            : <String, Object?>{};
        baseScript['env'] = 'widget';
        baseScript['widgetParameter'] = parameter;
        baseScript['createWidget'] = ScriptingHostFunction.sync((args) {
          capturePresentation(eng, args);
          return args.isNotEmpty ? args[0] : null;
        });
        base['Script'] = baseScript;

        final baseWidget = base['Widget'] is Map
            ? Map<String, Object?>.from(base['Widget'] as Map)
            : <String, Object?>{};
        baseWidget['family'] = normFamily;
        baseWidget['parameter'] = parameter;
        baseWidget['displaySize'] = Map<String, Object?>.from(displaySize);
        baseWidget['present'] = ScriptingHostFunction.sync((args) {
          capturePresentation(eng, args);
          return null;
        });
        baseWidget['preview'] = ScriptingHostFunction.async((args) async {
          capturePresentation(eng, args);
          return null;
        });
        for (final reloadKey in const <String>[
          'reloadAll',
          'reloadUserWidgets',
          'reloadTestWidgets',
        ]) {
          baseWidget[reloadKey] = ScriptingHostFunction.sync((_) {
            reloadRequested = true;
            eng.triggerRerender();
            return true;
          });
        }
        base['Widget'] = baseWidget;
        return base;
      },
    );

    try {
      await bridge.hydrate();
      final exports = await engine.loadModuleExports(targetFile).timeout(timeout);
      if (engine.activeVNode == null) {
        await Future<void>.delayed(Duration.zero);
      }
      if (engine.activeVNode == null) {
        final def = exports['default'] ?? exports['WidgetView'] ?? exports['View'];
        if (def is ScriptingVNode) {
          engine.presentWidget(def);
        } else if (def is ScriptingCallable) {
          engine.presentWidget(ScriptingVNode(tag: 'WidgetRoot', componentFn: def));
        }
      }

      if (persistStorage) {
        await bridge.flushStorageNow();
      }

      final resolvedTree = engine.renderResolvedTree();
      if (resolvedTree == null) {
        return MiniAppWidgetExecutionResult(
          ok: false,
          appId: package.id,
          entryFile: targetFile,
          family: normFamily,
          parameter: parameter,
          reloadPolicy: reloadPolicy,
          reloadRequested: reloadRequested,
          error: 'widget.tsx 未调用 Widget.present(...) 且未导出默认视图组件',
          consoleLogs: _collectConsoleLogs(engine),
          durationMs: sw.elapsedMilliseconds,
        );
      }

      return MiniAppWidgetExecutionResult(
        ok: true,
        appId: package.id,
        entryFile: targetFile,
        family: normFamily,
        parameter: parameter,
        vnode: resolvedTree,
        vnodeJson: _serializeVNode(resolvedTree),
        reloadPolicy: reloadPolicy,
        reloadRequested: reloadRequested,
        consoleLogs: _collectConsoleLogs(engine),
        durationMs: sw.elapsedMilliseconds,
      );
    } catch (e, st) {
      return MiniAppWidgetExecutionResult(
        ok: false,
        appId: package.id,
        entryFile: targetFile,
        family: normFamily,
        parameter: parameter,
        reloadPolicy: reloadPolicy,
        reloadRequested: reloadRequested,
        error: _formatRuntimeError(e),
        errorStack: st.toString(),
        consoleLogs: _collectConsoleLogs(engine),
        durationMs: sw.elapsedMilliseconds,
      );
    } finally {
      engine.dispose();
      bridge.dispose();
    }
  }

  /// Loads `assistant_tool.tsx` in a sandboxed [ScriptingEngine] and returns the full
  /// runtime-registered & exported `AssistantTool` catalog for [package].
  static Future<List<MiniAppAssistantToolDescriptor>> discoverRuntimeAssistantTools({
    required GbMiniAppPackage package,
    String? entryFileOverride,
    Map<String, String>? filesOverride,
    Duration timeout = const Duration(seconds: 15),
  }) async {
    final files = filesOverride ?? package.files;
    final targetFile = _resolveEntryFile(
      package: package,
      files: files,
      kind: MiniAppEntrypointKind.assistantTool,
      entryFileOverride: entryFileOverride,
    );
    if (targetFile == null) return const <MiniAppAssistantToolDescriptor>[];

    final collected = <String, _RegisteredAssistantTool>{};
    final approvalHandlers = <String, ScriptingCallable>{};
    final bridge = MiniAppHostBridge(package: package, persistKv: false);
    final engine = ScriptingEngine(
      files: files,
      entryFile: targetFile,
      hostBindingsBuilder: (eng) => _buildAssistantToolBindings(
        package: package,
        targetFile: targetFile,
        base: bridge.buildBindings(eng),
        collected: collected,
        approvalHandlers: approvalHandlers,
      ),
    );
    try {
      await bridge.hydrate();
      final exports = await engine.loadModuleExports(targetFile).timeout(timeout);
      _collectExportedAssistantTools(
        package: package,
        targetFile: targetFile,
        exports: exports,
        collected: collected,
      );
      return [for (final item in collected.values) item.descriptor];
    } catch (_) {
      return MiniAppEntrypointRegistry.discoverAssistantTools(
        package,
        overrideFiles: filesOverride,
      );
    } finally {
      engine.dispose();
      bridge.dispose();
    }
  }

  /// Executes a named `AssistantTool` exposed by `assistant_tool.tsx` with `{ toolName, arguments }`
  /// inside a sandboxed [ScriptingEngine], returning structured output for GrassBag AI Agent.
  static Future<MiniAppAssistantToolExecutionResult> runAssistantToolEntrypoint({
    required GbMiniAppPackage package,
    required String toolName,
    Map<String, Object?> arguments = const <String, Object?>{},
    bool approved = false,
    String? entryFileOverride,
    Map<String, String>? filesOverride,
    bool persistStorage = false,
    Duration timeout = const Duration(seconds: 20),
  }) async {
    final sw = Stopwatch()..start();
    final cleanToolName = toolName.trim();
    final files = filesOverride ?? package.files;
    final targetFile = _resolveEntryFile(
      package: package,
      files: files,
      kind: MiniAppEntrypointKind.assistantTool,
      entryFileOverride: entryFileOverride,
    );
    if (targetFile == null) {
      return MiniAppAssistantToolExecutionResult(
        ok: false,
        appId: package.id,
        entryFile: entryFileOverride ?? 'assistant_tool.tsx',
        toolName: cleanToolName,
        error: '未在小程序「${package.name}」中找到 assistant_tool.tsx 入口',
        durationMs: sw.elapsedMilliseconds,
      );
    }

    final collected = <String, _RegisteredAssistantTool>{};
    final approvalHandlers = <String, ScriptingCallable>{};
    final bridge = MiniAppHostBridge(
      package: package,
      persistKv: persistStorage,
    );
    final engine = ScriptingEngine(
      files: files,
      entryFile: targetFile,
      hostBindingsBuilder: (eng) => _buildAssistantToolBindings(
        package: package,
        targetFile: targetFile,
        base: bridge.buildBindings(eng),
        collected: collected,
        approvalHandlers: approvalHandlers,
      ),
    );

    try {
      await bridge.hydrate();
      final exports = await engine.loadModuleExports(targetFile).timeout(timeout);
      _collectExportedAssistantTools(
        package: package,
        targetFile: targetFile,
        exports: exports,
        collected: collected,
      );

      final available = [for (final item in collected.values) item.descriptor];
      final target = collected[cleanToolName];
      if (target == null) {
        return MiniAppAssistantToolExecutionResult(
          ok: false,
          appId: package.id,
          entryFile: targetFile,
          toolName: cleanToolName,
          availableTools: available,
          error: '未在 $targetFile 中找到 AssistantTool "$cleanToolName"',
          consoleLogs: _collectConsoleLogs(engine),
          durationMs: sw.elapsedMilliseconds,
        );
      }

      if (target.descriptor.requiresApproval && !approved) {
        String? approvalPrompt;
        final approvalFn = approvalHandlers[cleanToolName];
        if (approvalFn != null) {
          final promptRaw = await _invokeCallable(approvalFn, <Object?>[arguments], timeout);
          if (promptRaw is Map) {
            approvalPrompt =
                (promptRaw['message'] ?? promptRaw['title'] ?? promptRaw['reason'])?.toString();
          } else if (promptRaw != null) {
            approvalPrompt = promptRaw.toString();
          }
        }
        return MiniAppAssistantToolExecutionResult(
          ok: false,
          appId: package.id,
          entryFile: targetFile,
          toolName: cleanToolName,
          requiresApproval: true,
          approvalPrompt: approvalPrompt,
          availableTools: available,
          error: '工具「$cleanToolName」需要用户审批确认后才能执行',
          consoleLogs: _collectConsoleLogs(engine),
          durationMs: sw.elapsedMilliseconds,
        );
      }

      final callContext = <String, Object?>{
        'appId': package.id,
        'appName': package.name,
        'toolName': cleanToolName,
        'approved': approved,
        'timestamp': DateTime.now().millisecondsSinceEpoch,
      };
      final rawResult = await _invokeCallable(
        target.handler,
        <Object?>[Map<String, Object?>.from(arguments), callContext],
        timeout,
      );

      if (persistStorage) {
        await bridge.flushStorageNow();
      }

      final safeResult = GbMiniAppSkillRegistry._sanitizeJsonSafe(rawResult);
      String summary = '';
      if (safeResult is Map) {
        summary = (safeResult['summary'] ??
                safeResult['message'] ??
                safeResult['text'] ??
                safeResult['result'] ??
                '')
            .toString()
            .trim();
        if (safeResult['ok'] == false) {
          final errMsg = safeResult['error']?.toString().trim() ?? '';
          return MiniAppAssistantToolExecutionResult(
            ok: false,
            appId: package.id,
            entryFile: targetFile,
            toolName: cleanToolName,
            result: safeResult,
            summary: summary,
            availableTools: available,
            error: errMsg.isNotEmpty ? errMsg : (summary.isNotEmpty ? summary : '工具执行返回失败'),
            consoleLogs: _collectConsoleLogs(engine),
            durationMs: sw.elapsedMilliseconds,
          );
        }
      } else if (safeResult != null) {
        summary = safeResult.toString();
      }
      if (summary.isEmpty) {
        summary = '已执行工具「$cleanToolName」';
      }

      return MiniAppAssistantToolExecutionResult(
        ok: true,
        appId: package.id,
        entryFile: targetFile,
        toolName: cleanToolName,
        result: safeResult,
        summary: summary,
        availableTools: available,
        consoleLogs: _collectConsoleLogs(engine),
        durationMs: sw.elapsedMilliseconds,
      );
    } catch (e, st) {
      return MiniAppAssistantToolExecutionResult(
        ok: false,
        appId: package.id,
        entryFile: targetFile,
        toolName: cleanToolName,
        availableTools: [for (final item in collected.values) item.descriptor],
        error: _formatRuntimeError(e),
        errorStack: st.toString(),
        consoleLogs: _collectConsoleLogs(engine),
        durationMs: sw.elapsedMilliseconds,
      );
    } finally {
      engine.dispose();
      bridge.dispose();
    }
  }

  /// Checks `script.json`'s `remoteResource` (`url` / `autoUpdateInterval` / `version` /
  /// `hash` / `etag`) against the remote HTTPS endpoint while strictly enforcing SSRF
  /// rejection on loopback/private/link-local addresses.
  static Future<MiniAppRemoteResourceCheckResult> checkRemoteResourceUpdate({
    required GbMiniAppPackage package,
    Map<String, String>? filesOverride,
    String? urlOverride,
    String? currentVersionOverride,
    String? currentHashOverride,
    String? currentEtagOverride,
    Duration timeout = const Duration(seconds: 15),
    MiniAppRemoteResourceFetcher? fetcher,
  }) async {
    final spec = MiniAppEntrypointRegistry.readRemoteResource(
      package,
      overrideFiles: filesOverride,
    );
    final rawUrl = (urlOverride ?? spec?.url ?? '').trim();
    final localVersion = (currentVersionOverride ?? spec?.version)?.trim();
    final localHash = _normalizeHash(currentHashOverride ?? spec?.hash);
    final localEtag = _normalizeEtag(currentEtagOverride ?? spec?.etag);
    final autoUpdateInterval = spec?.autoUpdateInterval;

    if (rawUrl.isEmpty) {
      return MiniAppRemoteResourceCheckResult(
        ok: false,
        hasUpdate: false,
        url: '',
        autoUpdateInterval: autoUpdateInterval,
        localVersion: localVersion,
        localHash: localHash,
        localEtag: localEtag,
        error: 'script.json 未声明 remoteResource.url',
      );
    }

    final Uri validatedUri;
    try {
      validatedUri = MiniAppEntrypointRegistry.validateRemoteResourceUrl(rawUrl);
    } on StateError catch (e) {
      return MiniAppRemoteResourceCheckResult(
        ok: false,
        hasUpdate: false,
        url: rawUrl,
        autoUpdateInterval: autoUpdateInterval,
        localVersion: localVersion,
        localHash: localHash,
        localEtag: localEtag,
        error: e.message,
        ssrfBlocked: true,
      );
    } on ArgumentError catch (e) {
      return MiniAppRemoteResourceCheckResult(
        ok: false,
        hasUpdate: false,
        url: rawUrl,
        autoUpdateInterval: autoUpdateInterval,
        localVersion: localVersion,
        localHash: localHash,
        localEtag: localEtag,
        error: e.message?.toString() ?? e.toString(),
      );
    }

    final reqHeaders = <String, String>{
      'Accept': 'application/json, application/octet-stream, */*',
      if (localEtag != null && localEtag.isNotEmpty) 'If-None-Match': localEtag,
    };

    try {
      final MiniAppRemoteResourceResponse resp;
      if (fetcher != null) {
        resp = await fetcher(validatedUri, reqHeaders, timeout);
      } else {
        final raw = await MiniAppEntrypointRegistry.fetchRemoteResourceBytes(
          validatedUri.toString(),
          headers: reqHeaders,
          timeout: timeout,
        );
        resp = MiniAppRemoteResourceResponse(
          status: raw.status,
          url: raw.url,
          headers: raw.headers,
          bodyBytes: raw.bodyBytes,
        );
      }

      // Re-validate post-redirect final URL against SSRF policy as well.
      if (resp.url.trim().isNotEmpty) {
        MiniAppEntrypointRegistry.validateRemoteResourceUrl(resp.url);
      }

      final lowerHeaders = <String, String>{
        for (final entry in resp.headers.entries)
          entry.key.toLowerCase().trim(): entry.value.trim(),
      };
      final remoteEtag = _normalizeEtag(lowerHeaders['etag']);

      if (resp.status == 304) {
        return MiniAppRemoteResourceCheckResult(
          ok: true,
          hasUpdate: false,
          url: validatedUri.toString(),
          autoUpdateInterval: autoUpdateInterval,
          localVersion: localVersion,
          remoteVersion: localVersion,
          localEtag: localEtag,
          remoteEtag: remoteEtag ?? localEtag,
          localHash: localHash,
          remoteHash: localHash,
          statusCode: resp.status,
          changeSummary: '远程资源未变更（304 Not Modified）',
        );
      }

      if (!resp.ok) {
        return MiniAppRemoteResourceCheckResult(
          ok: false,
          hasUpdate: false,
          url: validatedUri.toString(),
          autoUpdateInterval: autoUpdateInterval,
          localVersion: localVersion,
          localEtag: localEtag,
          remoteEtag: remoteEtag,
          localHash: localHash,
          statusCode: resp.status,
          error: '拉取远程资源失败（HTTP ${resp.status}）',
        );
      }

      final computedHash = _bytesToHex(
        MiniAppCrypto.sha256(MiniAppEntrypointRegistry.toUint8List(resp.bodyBytes)),
      );
      String? remoteVersion =
          lowerHeaders['x-script-version'] ?? lowerHeaders['x-app-version'];
      String? remoteDeclaredHash;
      String? releaseNotes;

      final bodyText = resp.bodyText.trim();
      if (bodyText.startsWith('{') && bodyText.endsWith('}')) {
        try {
          final decoded = jsonDecode(bodyText);
          if (decoded is Map) {
            final v = decoded['version']?.toString().trim();
            if (v != null && v.isNotEmpty) remoteVersion = v;
            final h = (decoded['hash'] ?? decoded['sha256'])?.toString().trim();
            if (h != null && h.isNotEmpty) remoteDeclaredHash = _normalizeHash(h);
            final notes = (decoded['changelog'] ??
                    decoded['releaseNotes'] ??
                    decoded['summary'] ??
                    decoded['description'])
                ?.toString()
                .trim();
            if (notes != null && notes.isNotEmpty) releaseNotes = notes;
          }
        } catch (_) {}
      }

      final effectiveRemoteHash = remoteDeclaredHash ?? computedHash;
      final versionComparison = _compareVersions(localVersion, remoteVersion);
      final versionUpgraded = versionComparison != null && versionComparison < 0;
      final versionChanged = versionUpgraded ||
          (remoteVersion != null &&
              localVersion != null &&
              remoteVersion != localVersion &&
              versionComparison == null);
      final hashChanged =
          localHash != null && localHash.isNotEmpty && effectiveRemoteHash != localHash;
      final etagChanged = localEtag != null &&
          localEtag.isNotEmpty &&
          remoteEtag != null &&
          remoteEtag.isNotEmpty &&
          remoteEtag != localEtag;

      final hasUpdate = versionChanged || hashChanged || etagChanged;
      final reasons = <String>[];
      if (versionChanged && remoteVersion != null) {
        reasons.add(
          localVersion != null && localVersion.isNotEmpty
              ? '版本更新：$localVersion → $remoteVersion'
              : '发现远程版本 $remoteVersion',
        );
      }
      if (hashChanged) {
        reasons.add('内容哈希已变更');
      }
      if (etagChanged) {
        reasons.add('ETag 已更新');
      }
      if (releaseNotes != null && releaseNotes.isNotEmpty && hasUpdate) {
        reasons.add(releaseNotes);
      }

      final changeSummary = hasUpdate
          ? reasons.join('；')
          : (localVersion != null && localVersion.isNotEmpty
              ? '当前已是最新版本（$localVersion）'
              : '远程资源内容一致，无需更新');

      return MiniAppRemoteResourceCheckResult(
        ok: true,
        hasUpdate: hasUpdate,
        url: validatedUri.toString(),
        autoUpdateInterval: autoUpdateInterval,
        localVersion: localVersion,
        remoteVersion: remoteVersion,
        localEtag: localEtag,
        remoteEtag: remoteEtag,
        localHash: localHash,
        remoteHash: effectiveRemoteHash,
        statusCode: resp.status,
        changeSummary: changeSummary,
      );
    } on StateError catch (e) {
      final isSsrf = e.message.contains('安全策略拦截');
      return MiniAppRemoteResourceCheckResult(
        ok: false,
        hasUpdate: false,
        url: validatedUri.toString(),
        autoUpdateInterval: autoUpdateInterval,
        localVersion: localVersion,
        localEtag: localEtag,
        localHash: localHash,
        error: e.message,
        ssrfBlocked: isSsrf,
      );
    } catch (e) {
      return MiniAppRemoteResourceCheckResult(
        ok: false,
        hasUpdate: false,
        url: validatedUri.toString(),
        autoUpdateInterval: autoUpdateInterval,
        localVersion: localVersion,
        localEtag: localEtag,
        localHash: localHash,
        error: e.toString(),
      );
    }
  }

  // ---------------------------------------------------------------------------
  // Internal helpers
  // ---------------------------------------------------------------------------

  static String? _resolveEntryFile({
    required GbMiniAppPackage package,
    required Map<String, String> files,
    required MiniAppEntrypointKind kind,
    String? entryFileOverride,
  }) {
    if (entryFileOverride != null && entryFileOverride.trim().isNotEmpty) {
      final trimmed = entryFileOverride.trim();
      if (files[trimmed]?.trim().isNotEmpty == true) return trimmed;
      return null;
    }
    for (final ep in MiniAppEntrypointRegistry.discoverEntrypoints(
      package,
      overrideFiles: files,
    )) {
      if (ep.kind == kind) return ep.filePath;
    }
    return null;
  }

  static Future<Object?> _invokeCallable(
    ScriptingCallable fn,
    List<Object?> args,
    Duration timeout,
  ) async {
    final raw = await fn.callAsync(args).timeout(timeout);
    if (raw is ScriptingPromise) {
      return raw.future.timeout(timeout);
    }
    return raw;
  }

  static List<String> _collectConsoleLogs(ScriptingEngine engine) => <String>[
        for (final c in engine.consoleEntries.take(25)) '[${c.level}] ${c.message}',
      ];

  static String _formatRuntimeError(Object error) {
    final text = error.toString();
    if (text.contains('_JsThrown')) {
      try {
        final dynamic thrown = (error as dynamic).value;
        if (thrown is Map) {
          final name = thrown['name']?.toString().trim();
          final msg = thrown['message']?.toString().trim();
          if (name != null && name.isNotEmpty && msg != null && msg.isNotEmpty) {
            return '$name: $msg';
          }
          if (msg != null && msg.isNotEmpty) return msg;
          return jsonEncode(GbMiniAppSkillRegistry._sanitizeJsonSafe(thrown));
        }
        if (thrown != null) return thrown.toString();
      } catch (_) {}
    }
    return text;
  }

  static ({String type, Object? value, String text}) _normalizeIntentOutput(Object? raw) {
    final safe = GbMiniAppSkillRegistry._sanitizeJsonSafe(raw);
    if (safe == null) {
      return (type: 'void', value: null, text: '');
    }
    if (safe is Map && safe['type'] is String && safe.containsKey('value')) {
      final envelopeType = (safe['type'] as String).trim().toLowerCase();
      if (const <String>{'text', 'json', 'number', 'boolean', 'url', 'file', 'image'}
          .contains(envelopeType)) {
        final inner = safe['value'];
        final text = inner == null
            ? ''
            : (inner is String ? inner : jsonEncode(inner));
        return (type: envelopeType, value: inner, text: text);
      }
    }
    if (safe is String) return (type: 'text', value: safe, text: safe);
    if (safe is num) return (type: 'number', value: safe, text: safe.toString());
    if (safe is bool) return (type: 'boolean', value: safe, text: safe.toString());
    return (type: 'json', value: safe, text: jsonEncode(safe));
  }

  static MiniAppWidgetReloadPolicy _parseWidgetReloadPolicy(Object? raw) {
    if (raw is String) {
      final p = _normalizePolicyName(raw);
      return MiniAppWidgetReloadPolicy(policy: p, raw: <String, dynamic>{'policy': p});
    }
    if (raw is! Map) {
      return const MiniAppWidgetReloadPolicy();
    }
    final map = <String, dynamic>{};
    for (final entry in raw.entries) {
      map[entry.key.toString()] = GbMiniAppSkillRegistry._sanitizeJsonSafe(entry.value);
    }
    final nested = raw['reloadPolicy'];
    if (nested is Map) {
      return _parseWidgetReloadPolicy(nested);
    }
    final policyRaw = (raw['policy'] ?? raw['reloadPolicy'] ?? 'atEnd').toString();
    final policy = _normalizePolicyName(policyRaw);

    int? nextReloadAtMs;
    final dateVal = raw['date'] ?? raw['afterDate'] ?? raw['nextReloadDate'];
    if (dateVal is num && dateVal.isFinite) {
      nextReloadAtMs = dateVal.toInt();
    } else if (dateVal is DateTime) {
      nextReloadAtMs = dateVal.millisecondsSinceEpoch;
    } else if (dateVal is String) {
      nextReloadAtMs = DateTime.tryParse(dateVal.trim())?.millisecondsSinceEpoch;
    } else if (dateVal is Map) {
      final getTime = dateVal['getTime'];
      if (getTime is ScriptingCallable) {
        final ts = getTime.callSync(const <Object?>[]);
        if (ts is num && ts.isFinite) nextReloadAtMs = ts.toInt();
      } else if (dateVal['__gb_date_ms__'] is num) {
        nextReloadAtMs = (dateVal['__gb_date_ms__'] as num).toInt();
      }
    }
    if (nextReloadAtMs == null) {
      final secs = raw['afterSeconds'] ?? raw['intervalSeconds'];
      if (secs is num && secs.isFinite && secs > 0) {
        nextReloadAtMs = DateTime.now().millisecondsSinceEpoch + (secs * 1000).round();
      }
    }

    return MiniAppWidgetReloadPolicy(
      policy: policy,
      nextReloadAtMs: nextReloadAtMs,
      raw: map,
    );
  }

  static String _normalizePolicyName(String raw) {
    final lower = raw.trim().toLowerCase();
    return switch (lower) {
      'after' => 'after',
      'never' => 'never',
      'atend' || 'at_end' || 'at-end' => 'atEnd',
      _ => 'atEnd',
    };
  }

  static Map<String, dynamic> _serializeVNode(ScriptingVNode node, {int depth = 0}) {
    if (depth > 24) {
      return <String, dynamic>{'tag': node.tag, 'truncated': true};
    }
    final safeProps = <String, dynamic>{};
    for (final entry in node.props.entries) {
      if (entry.value is ScriptingCallable) continue;
      if (entry.value is ScriptingVNode) {
        safeProps[entry.key] = _serializeVNode(entry.value as ScriptingVNode, depth: depth + 1);
      } else {
        safeProps[entry.key] = GbMiniAppSkillRegistry._sanitizeJsonSafe(entry.value);
      }
    }
    final safeChildren = <Object?>[];
    for (final child in node.children) {
      if (child == null) continue;
      if (child is ScriptingVNode) {
        safeChildren.add(_serializeVNode(child, depth: depth + 1));
      } else {
        safeChildren.add(GbMiniAppSkillRegistry._sanitizeJsonSafe(child));
      }
    }
    return <String, dynamic>{
      'tag': node.tag,
      if (node.isFragment) 'isFragment': true,
      if (node.key != null) 'key': node.key.toString(),
      if (safeProps.isNotEmpty) 'props': safeProps,
      if (safeChildren.isNotEmpty) 'children': safeChildren,
    };
  }

  static Map<String, Object?> _buildAssistantToolBindings({
    required GbMiniAppPackage package,
    required String targetFile,
    required Map<String, Object?> base,
    required Map<String, _RegisteredAssistantTool> collected,
    required Map<String, ScriptingCallable> approvalHandlers,
  }) {
    final out = Map<String, Object?>.from(base);
    final baseScript = out['Script'] is Map
        ? Map<String, Object?>.from(out['Script'] as Map)
        : <String, Object?>{};
    baseScript['env'] = 'assistant_tool';
    out['Script'] = baseScript;

    void registerTool(List<Object?> args, {required bool requiresApproval}) {
      if (args.isEmpty) return;
      String name = '';
      String description = '';
      Map<String, dynamic> schema = const <String, dynamic>{};
      ScriptingCallable? handler;
      var needsApproval = requiresApproval;

      final first = args[0];
      if (first is String) {
        name = first.trim();
        if (args.length >= 2 && args[1] is ScriptingCallable) {
          handler = args[1] as ScriptingCallable;
        } else if (args.length >= 3 && args[1] is Map && args[2] is ScriptingCallable) {
          final opts = args[1] as Map;
          description = (opts['description'] ?? '').toString().trim();
          final rawParams = opts['parameters'] ?? opts['schema'];
          if (rawParams is Map) {
            schema = Map<String, dynamic>.from(
              GbMiniAppSkillRegistry._sanitizeJsonSafe(rawParams) as Map,
            );
          }
          if (opts['requiresApproval'] == true) needsApproval = true;
          handler = args[2] as ScriptingCallable;
        }
      } else if (first is Map) {
        name = (first['name'] ?? first['id'] ?? '').toString().trim();
        description = (first['description'] ?? '').toString().trim();
        final rawParams = first['parameters'] ?? first['schema'];
        if (rawParams is Map) {
          schema = Map<String, dynamic>.from(
            GbMiniAppSkillRegistry._sanitizeJsonSafe(rawParams) as Map,
          );
        }
        if (first['requiresApproval'] == true || first['approval'] == true) {
          needsApproval = true;
        }
        final rawFn = first['execute'] ?? first['handler'] ?? first['run'] ??
            (args.length > 1 ? args[1] : null);
        if (rawFn is ScriptingCallable) {
          handler = rawFn;
        }
      }

      if (name.isEmpty || handler == null) return;
      collected[name] = _RegisteredAssistantTool(
        descriptor: MiniAppAssistantToolDescriptor(
          appId: package.id,
          appName: package.name,
          entryFile: targetFile,
          name: name,
          description: description,
          parametersSchema: schema,
          requiresApproval: needsApproval,
        ),
        handler: handler,
      );
    }

    out['AssistantTool'] = <String, Object?>{
      'registerExecuteTool': ScriptingHostFunction.sync((args) {
        registerTool(args, requiresApproval: false);
        return null;
      }),
      'registerExecuteToolWithApproval': ScriptingHostFunction.sync((args) {
        registerTool(args, requiresApproval: true);
        return null;
      }),
      'registerApprovalRequest': ScriptingHostFunction.sync((args) {
        if (args.length >= 2 && args[0] is String && args[1] is ScriptingCallable) {
          final name = (args[0] as String).trim();
          if (name.isNotEmpty) {
            approvalHandlers[name] = args[1] as ScriptingCallable;
          }
        } else if (args.isNotEmpty && args[0] is Map) {
          final cfg = args[0] as Map;
          final name = (cfg['name'] ?? cfg['id'] ?? '').toString().trim();
          final fn = cfg['handler'] ?? cfg['request'] ?? cfg['execute'];
          if (name.isNotEmpty && fn is ScriptingCallable) {
            approvalHandlers[name] = fn;
          }
        }
        return null;
      }),
    };
    return out;
  }

  static void _collectExportedAssistantTools({
    required GbMiniAppPackage package,
    required String targetFile,
    required Map<String, Object?> exports,
    required Map<String, _RegisteredAssistantTool> collected,
  }) {
    void addToolMap(Map<Object?, Object?> map) {
      final name = (map['name'] ?? map['id'] ?? '').toString().trim();
      final fn = map['execute'] ?? map['handler'] ?? map['run'];
      if (name.isEmpty || fn is! ScriptingCallable) return;
      final desc = (map['description'] ?? '').toString().trim();
      final rawParams = map['parameters'] ?? map['schema'];
      final schema = rawParams is Map
          ? Map<String, dynamic>.from(GbMiniAppSkillRegistry._sanitizeJsonSafe(rawParams) as Map)
          : const <String, dynamic>{};
      collected.putIfAbsent(
        name,
        () => _RegisteredAssistantTool(
          descriptor: MiniAppAssistantToolDescriptor(
            appId: package.id,
            appName: package.name,
            entryFile: targetFile,
            name: name,
            description: desc,
            parametersSchema: schema,
            requiresApproval: map['requiresApproval'] == true || map['approval'] == true,
          ),
          handler: fn,
        ),
      );
    }

    final rawTools = exports['tools'];
    if (rawTools is List) {
      for (final item in rawTools) {
        if (item is Map) addToolMap(item);
      }
    }
    if (exports['tool'] is Map) {
      addToolMap(exports['tool'] as Map);
    }
    if (exports['default'] is Map) {
      addToolMap(exports['default'] as Map);
    }
    for (final entry in exports.entries) {
      final key = entry.key;
      if (key == 'default' || key == 'tools' || key == 'tool') continue;
      if (entry.value is ScriptingCallable) {
        collected.putIfAbsent(
          key,
          () => _RegisteredAssistantTool(
            descriptor: MiniAppAssistantToolDescriptor(
              appId: package.id,
              appName: package.name,
              entryFile: targetFile,
              name: key,
              exportName: key,
            ),
            handler: entry.value as ScriptingCallable,
          ),
        );
      }
    }
  }

  static String? _normalizeHash(String? raw) {
    if (raw == null) return null;
    var s = raw.trim().toLowerCase();
    if (s.startsWith('sha256:')) s = s.substring(7).trim();
    if (s.startsWith('sha-256:')) s = s.substring(8).trim();
    return s.isEmpty ? null : s;
  }

  static String? _normalizeEtag(String? raw) {
    if (raw == null) return null;
    var s = raw.trim();
    if (s.startsWith('W/') || s.startsWith('w/')) {
      s = s.substring(2).trim();
    }
    if (s.length >= 2 && s.startsWith('"') && s.endsWith('"')) {
      s = s.substring(1, s.length - 1);
    }
    return s.isEmpty ? null : s;
  }

  static String _bytesToHex(List<int> bytes) {
    final sb = StringBuffer();
    for (final b in bytes) {
      sb.write(b.toRadixString(16).padLeft(2, '0'));
    }
    return sb.toString();
  }

  /// Compares two dot-separated numeric/semver strings (`1.2.0` vs `1.10.0`).
  /// Returns negative if [a] < [b], 0 if equal, positive if [a] > [b], or `null` if non-semver.
  static int? _compareVersions(String? a, String? b) {
    if (a == null || b == null) return null;
    final cleanA = a.trim().replaceFirst(RegExp(r'^[vV]'), '').split('-').first;
    final cleanB = b.trim().replaceFirst(RegExp(r'^[vV]'), '').split('-').first;
    final partsA = cleanA.split('.');
    final partsB = cleanB.split('.');
    final numsA = <int>[];
    final numsB = <int>[];
    for (final p in partsA) {
      final n = int.tryParse(p);
      if (n == null) return null;
      numsA.add(n);
    }
    for (final p in partsB) {
      final n = int.tryParse(p);
      if (n == null) return null;
      numsB.add(n);
    }
    final maxLen = numsA.length > numsB.length ? numsA.length : numsB.length;
    for (var i = 0; i < maxLen; i++) {
      final va = i < numsA.length ? numsA[i] : 0;
      final vb = i < numsB.length ? numsB[i] : 0;
      if (va != vb) return va.compareTo(vb);
    }
    return 0;
  }
}

/// Top-level convenience wrappers for multi-entry discovery, headless execution,
/// and `remoteResource` update checking.
List<MiniAppEntrypointDescriptor> discoverEntrypoints(
  GbMiniAppPackage package, {
  Map<String, String>? filesOverride,
}) =>
    MiniAppMultiEntryHost.discoverEntrypoints(package, filesOverride: filesOverride);

Future<MiniAppIntentExecutionResult> runIntentEntrypoint({
  required GbMiniAppPackage package,
  Object? intentInput,
  List<String>? textsParameter,
  List<String> urlsParameter = const <String>[],
  List<String> filePathsParameter = const <String>[],
  Map<String, Object?> queryParameters = const <String, Object?>{},
  String? intentName,
  String? entryFileOverride,
  Map<String, String>? filesOverride,
  bool calledFromShortcuts = true,
  bool calledFromShareSheet = false,
  bool persistStorage = false,
  Duration timeout = const Duration(seconds: 20),
}) =>
    MiniAppMultiEntryHost.runIntentEntrypoint(
      package: package,
      intentInput: intentInput,
      textsParameter: textsParameter,
      urlsParameter: urlsParameter,
      filePathsParameter: filePathsParameter,
      queryParameters: queryParameters,
      intentName: intentName,
      entryFileOverride: entryFileOverride,
      filesOverride: filesOverride,
      calledFromShortcuts: calledFromShortcuts,
      calledFromShareSheet: calledFromShareSheet,
      persistStorage: persistStorage,
      timeout: timeout,
    );

Future<MiniAppWidgetExecutionResult> runWidgetEntrypoint({
  required GbMiniAppPackage package,
  String family = 'systemMedium',
  String parameter = '',
  String? entryFileOverride,
  Map<String, String>? filesOverride,
  bool persistStorage = false,
  Duration timeout = const Duration(seconds: 20),
}) =>
    MiniAppMultiEntryHost.runWidgetEntrypoint(
      package: package,
      family: family,
      parameter: parameter,
      entryFileOverride: entryFileOverride,
      filesOverride: filesOverride,
      persistStorage: persistStorage,
      timeout: timeout,
    );

Future<MiniAppAssistantToolExecutionResult> runAssistantToolEntrypoint({
  required GbMiniAppPackage package,
  required String toolName,
  Map<String, Object?> arguments = const <String, Object?>{},
  bool approved = false,
  String? entryFileOverride,
  Map<String, String>? filesOverride,
  bool persistStorage = false,
  Duration timeout = const Duration(seconds: 20),
}) =>
    MiniAppMultiEntryHost.runAssistantToolEntrypoint(
      package: package,
      toolName: toolName,
      arguments: arguments,
      approved: approved,
      entryFileOverride: entryFileOverride,
      filesOverride: filesOverride,
      persistStorage: persistStorage,
      timeout: timeout,
    );

Future<MiniAppRemoteResourceCheckResult> checkRemoteResourceUpdate({
  required GbMiniAppPackage package,
  Map<String, String>? filesOverride,
  String? urlOverride,
  String? currentVersionOverride,
  String? currentHashOverride,
  String? currentEtagOverride,
  Duration timeout = const Duration(seconds: 15),
  MiniAppRemoteResourceFetcher? fetcher,
}) =>
    MiniAppMultiEntryHost.checkRemoteResourceUpdate(
      package: package,
      filesOverride: filesOverride,
      urlOverride: urlOverride,
      currentVersionOverride: currentVersionOverride,
      currentHashOverride: currentHashOverride,
      currentEtagOverride: currentEtagOverride,
      timeout: timeout,
      fetcher: fetcher,
    );
