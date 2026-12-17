import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../data/grassbag_storage.dart';
import '../services/native_bridge.dart';
import '../state/app_state.dart';
import '../theme/grassbag_glass.dart';
import '../theme/grassbag_theme.dart';
import '../ui/common/grassbag_sheets.dart';
import '../ui/sdui/schemastery_form.dart';
import 'declarative_surface.dart';
import 'flutter_impeller_backend.dart';
import 'mini_app_capabilities.dart';
import 'mini_app_floating_capsule.dart';
import 'mini_app_home.dart';
import 'mini_app_progress.dart';
import 'mini_app_registry.dart';
import 'mini_app_permissions.dart';
import 'mini_app_skill_registry.dart';
import 'mini_app_test_runner.dart';
import 'scripting_runtime.dart';
import 'scripting_surface.dart';
import 'surface_host.dart';
import 'surface_tree.dart';
import 'scripting_widget_renderer.dart';
import 'ui_adapter_renderer.dart';
import 'ui_backend.dart';
import 'ui_expression.dart';
import 'ui_protocol.dart';
import 'ui_viewport.dart';

/// Deep-clones JSON-safe structures so Mini-App state mutations never mutate package templates.
Object? _deepCloneJson(Object? value) {
  if (value is Map) {
    return <String, dynamic>{
      for (final e in value.entries) e.key.toString(): _deepCloneJson(e.value),
    };
  }
  if (value is List) {
    return [for (final item in value) _deepCloneJson(item)];
  }
  return value;
}

/// Reactive state container, page navigator, and action executor for a running GrassBag Mini-App.
///
/// Completely UI-backend agnostic: drives `FlutterImpellerUiBackend` today and any future
/// native SwiftUI/AppKit/UIKit backend tomorrow through the exact same `GbUiProtocol v1` contract.
class GbMiniAppController extends ChangeNotifier {
  GbMiniAppController({
    required GbMiniAppPackage package,
    bool persistState = true,
    this.ownsStorage,
    this.onSaveFailure,
    this.autoPersist = true,
  })  : _persistState = persistState,
        _package = package,
        _state = _cloneState(package.initialState),
        _pageStack = <String>[package.initialPage];

  final bool _persistState;
  final bool Function()? ownsStorage;
  final void Function(MiniAppStateWrite)? onSaveFailure;
  // Headless actions own their final commit and must never also flush on disposal.
  final bool autoPersist;
  String? _storedJson;
  int _editRevision = 0;
  // A removed or replaced revision must not reacquire storage, even if its
  // route was requested before deletion but only built afterwards.
  bool get persistState => _persistState && ownsStorage?.call() != false &&
      identical(GbMiniAppRegistry.instance.findById(_package.id), _package);
  GbMiniAppPackage _package;
  Map<String, dynamic> _state;
  List<String> _pageStack;
  bool _hydrated = false;
  bool _disposed = false;
  Timer? _persistTimer;

  static Map<String, dynamic> _cloneState(Map<String, dynamic> src) {
    final cloned = _deepCloneJson(src);
    return cloned is Map<String, dynamic> ? cloned : <String, dynamic>{};
  }

  GbMiniAppPackage get package => _package;
  Map<String, dynamic> get state => Map<String, dynamic>.unmodifiable(_state);
  List<String> get pageStack => List<String>.unmodifiable(_pageStack);
  String get currentPageId => _pageStack.isNotEmpty ? _pageStack.last : _package.initialPage;
  bool get canPopPage => _pageStack.length > 1;
  bool get hydrated => _hydrated;

  GbMiniAppPageSpec? get currentPage => _package.pageById(currentPageId);

  /// Hydrates saved local state from [GrassBagStorage] without discarding new schema defaults.
  Future<void> hydrate() async {
    if (!persistState || _hydrated) {
      _hydrated = true;
      return;
    }
    final owner = _package;
    final saved = await GrassBagStorage.instance.loadMiniAppState(owner.id);
    if (_disposed || !identical(owner, _package) || !persistState) return;
    _storedJson = jsonEncode(saved);
    if (saved != null && saved.isNotEmpty) {
      final merged = _cloneState(_package.initialState);
      for (final entry in saved.entries) {
        merged[entry.key] = _deepCloneJson(entry.value);
      }
      _state = merged;
    }
    _hydrated = true;
    notifyListeners();
  }

  /// Hot-reloads the controller with an updated package schema (used by the Live Studio Editor!).
  void updatePackage(GbMiniAppPackage next, {bool resetStateIfMissing = false}) {
    final sameId = next.id == _package.id;
    if (!identical(next, _package) || resetStateIfMissing) {
      _editRevision++;
      _persistTimer?.cancel();
      _persistTimer = null;
      _storedJson = null;
      _hydrated = false;
    }
    _package = next;
    if (!sameId || resetStateIfMissing) {
      _state = _cloneState(next.initialState);
      _pageStack = <String>[next.initialPage];
    } else {
      for (final entry in next.initialState.entries) {
        _state.putIfAbsent(entry.key, () => _deepCloneJson(entry.value));
      }
      if (!_package.pages.containsKey(currentPageId)) {
        _pageStack = <String>[next.initialPage];
      }
    }
    notifyListeners();
  }

  GbExpressionContext buildContext({Map<String, dynamic> host = const <String, dynamic>{}}) {
    return GbExpressionContext(state: _state, host: host);
  }

  void _schedulePersist() {
    _editRevision++;
    if (!autoPersist || !persistState || !_hydrated || _disposed) return;
    _persistTimer?.cancel();
    _persistTimer = Timer(const Duration(milliseconds: 180), () {
      unawaited(_saveForm());
    });
  }

  Future<MiniAppStateWrite> _saveForm({bool clear = false}) async {
    _persistTimer?.cancel();
    _persistTimer = null;
    if (_disposed || !persistState) return MiniAppStateWrite.retired;
    final owner = _package;
    final snapshot = clear ? null : _cloneState(_state);
    bool current() => identical(_package, owner) && persistState;
    final result = await GrassBagStorage.instance.commitMiniAppState(
      owner.id, snapshot,
      stillCurrent: current,
      expectedJson: () => _storedJson,
    );
    if (!current()) return MiniAppStateWrite.retired;
    if (result == MiniAppStateWrite.saved) {
      _storedJson = jsonEncode(snapshot);
    } else if (result != MiniAppStateWrite.retired) {
      onSaveFailure?.call(result);
    }
    return result;
  }

  /// Save detached state only after the invoker validated the entire plan.
  Future<MiniAppStateWrite> commitStagedState() {
    if (autoPersist || !_hydrated) return Future.value(MiniAppStateWrite.retired);
    return _saveForm();
  }

  void setStateValue(String key, Object? value) {
    final trimmed = key.trim();
    if (trimmed.isEmpty) return;
    final parts = trimmed.split('.');
    if (parts.length == 1) {
      _state[trimmed] = _deepCloneJson(value);
    } else {
      Map<String, dynamic> cursor = _state;
      for (var i = 0; i < parts.length - 1; i++) {
        final seg = parts[i];
        final existing = cursor[seg];
        if (existing is Map<String, dynamic>) {
          cursor = existing;
        } else if (existing is Map) {
          final copy = Map<String, dynamic>.from(existing);
          cursor[seg] = copy;
          cursor = copy;
        } else {
          final created = <String, dynamic>{};
          cursor[seg] = created;
          cursor = created;
        }
      }
      cursor[parts.last] = _deepCloneJson(value);
    }
    _schedulePersist();
    notifyListeners();
  }

  Object? readStateValue(String key) {
    final parts = key.trim().split('.');
    Object? cur = _state;
    for (final seg in parts) {
      if (cur is Map && cur.containsKey(seg)) {
        cur = cur[seg];
      } else {
        return null;
      }
    }
    return cur;
  }

  void toggleState(String key) {
    final cur = GbExpressionContext.isTruthy(readStateValue(key));
    setStateValue(key, !cur);
  }

  void increment(String key, {num by = 1, num? min, num? max}) {
    final raw = readStateValue(key);
    final current = raw is num ? raw : (num.tryParse(raw?.toString() ?? '') ?? 0);
    num next = current + by;
    if (min != null && next < min) next = min;
    if (max != null && next > max) next = max;
    if (next is double && next == next.roundToDouble() && by is int && current is int) {
      next = next.toInt();
    }
    setStateValue(key, next);
  }

  bool appendItem(
    String listKey,
    Object? item, {
    String? clearKey,
    bool rejectEmptyString = true,
  }) {
    if (item == null) return false;
    if (rejectEmptyString && item is String && item.trim().isEmpty) return false;
    if (rejectEmptyString && item is Map) {
      final title = item['title'] ?? item['label'] ?? item['text'];
      if (title is String && title.trim().isEmpty) return false;
    }
    final rawList = readStateValue(listKey);
    final nextList = rawList is List ? List<dynamic>.from(rawList) : <dynamic>[];
    nextList.add(_deepCloneJson(item));
    _state[listKey] = nextList;
    if (clearKey != null && clearKey.trim().isNotEmpty) {
      _state[clearKey.trim()] = '';
    }
    _schedulePersist();
    notifyListeners();
    return true;
  }

  bool toggleListItemField(String listKey, int index, String field) {
    final rawList = readStateValue(listKey);
    if (rawList is! List || index < 0 || index >= rawList.length) return false;
    final nextList = List<dynamic>.from(rawList);
    final row = nextList[index];
    if (row is! Map) return false;
    final updated = Map<String, dynamic>.from(row);
    updated[field] = !GbExpressionContext.isTruthy(updated[field]);
    nextList[index] = updated;
    _state[listKey] = nextList;
    _schedulePersist();
    notifyListeners();
    return true;
  }

  bool removeItem(String listKey, int index) {
    final rawList = readStateValue(listKey);
    if (rawList is! List || index < 0 || index >= rawList.length) return false;
    final nextList = List<dynamic>.from(rawList)..removeAt(index);
    _state[listKey] = nextList;
    _schedulePersist();
    notifyListeners();
    return true;
  }

  void navigate(String pageId) {
    final id = pageId.trim();
    if (id.isEmpty || !_package.pages.containsKey(id)) return;
    if (_pageStack.isNotEmpty && _pageStack.last == id) return;
    _pageStack = <String>[..._pageStack, id];
    notifyListeners();
  }

  bool popPage() {
    if (_pageStack.length <= 1) return false;
    _pageStack = _pageStack.sublist(0, _pageStack.length - 1);
    notifyListeners();
    return true;
  }

  Future<bool> resetState() async {
    if (persistState && !_hydrated) return false;
    final revision = ++_editRevision;
    _persistTimer?.cancel();
    if (autoPersist && persistState && await _saveForm(clear: true) != MiniAppStateWrite.saved) {
      return false;
    }
    if (_disposed || revision != _editRevision) return false;
    _state = _cloneState(_package.initialState);
    _pageStack = <String>[_package.initialPage];
    notifyListeners();
    return true;
  }

  /// Executes any declarative [GbUiAction] in the context of the live Mini-App state & host.
  Future<String?> executeAction(
    GbUiAction action, {
    BuildContext? context,
    Map<String, dynamic> host = const <String, dynamic>{},
    FutureOr<void> Function(String prompt)? onSendPrompt,
    Future<bool> Function(String prompt)? chatHandoff,
    VoidCallback? onAborted,
    FutureOr<String?> Function(String actionId, Map<String, dynamic>? payload)? onSduiAction,
    VoidCallback? onOpenHostSettings,
    void Function(String msg, ToastTone tone)? onToast,
  }) async {
    final expr = buildContext(host: host);

    if (context != null &&
        ((action.confirmTitle != null && action.confirmTitle!.isNotEmpty) ||
            (action.confirmMessage != null && action.confirmMessage!.isNotEmpty))) {
      final ok = await showGrassBagConfirmDialog(
        context,
        title: expr.resolveString(action.confirmTitle, fallback: '确认执行操作'),
        message: expr.resolveString(action.confirmMessage, fallback: '是否继续执行该操作？'),
        confirmLabel: action.destructive ? '确认删除' : '确认',
        isDestructive: action.destructive,
      );
      if (!ok) {
        onAborted?.call();
        return null;
      }
    }

    final type = action.type.trim().toLowerCase();
    final target = action.target != null ? expr.resolveString(action.target) : '';
    final payload = action.payload != null
        ? Map<String, dynamic>.from(
            expr.resolve(action.payload, deep: true) as Map,
          )
        : const <String, dynamic>{};

    switch (type) {
      case 'set_state':
        if (target.isNotEmpty) {
          setStateValue(target, expr.resolve(action.value, deep: true));
        }
        return null;

      case 'toggle_state':
        if (target.isNotEmpty) {
          toggleState(target);
        }
        return null;

      case 'increment':
        if (target.isNotEmpty) {
          final byVal = expr.resolveDouble(action.value ?? payload['by'], fallback: 1.0);
          final minVal = payload['min'] is num ? payload['min'] as num : null;
          final maxVal = payload['max'] is num ? payload['max'] as num : null;
          final byNum = byVal == byVal.roundToDouble() ? byVal.toInt() : byVal;
          increment(target, by: byNum, min: minVal, max: maxVal);
        }
        return null;

      case 'append_item':
        if (target.isNotEmpty) {
          final rawItem = expr.resolve(action.value ?? payload['item'], deep: true);
          final clearKey = payload['clearKey']?.toString();
          final added = appendItem(target, rawItem, clearKey: clearKey);
          if (!added) {
            final emptyMsg = payload['emptyMessage']?.toString();
            if (emptyMsg != null && emptyMsg.isNotEmpty) {
              onToast?.call(emptyMsg, ToastTone.info);
            }
          }
        }
        return null;

      case 'toggle_item':
        if (target.isNotEmpty) {
          final idx = expr.resolveInt(action.value ?? payload['index'], fallback: -1);
          final field = payload['field']?.toString().trim().isNotEmpty == true
              ? payload['field'].toString().trim()
              : 'done';
          toggleListItemField(target, idx, field);
        }
        return null;

      case 'remove_item':
        if (target.isNotEmpty) {
          final idx = expr.resolveInt(action.value ?? payload['index'], fallback: -1);
          removeItem(target, idx);
        }
        return null;

      case 'reset_state':
        if (await resetState()) {
          onToast?.call('已恢复初始状态', ToastTone.info);
        } else {
          onAborted?.call();
        }
        return null;

      case 'navigate':
        if (target.isNotEmpty) {
          navigate(target);
        }
        return null;

      case 'pop':
        popPage();
        return null;

      case 'toast':
        final msg = expr.resolveString(action.value ?? payload['message'] ?? target);
        if (msg.isNotEmpty) {
          final toneStr = payload['tone']?.toString().toLowerCase() ?? 'info';
          final tone = switch (toneStr) {
            'ok' || 'good' || 'success' => ToastTone.ok,
            'error' || 'err' || 'danger' => ToastTone.error,
            _ => ToastTone.info,
          };
          onToast?.call(msg, tone);
        }
        return null;

      case 'copy':
        final text = expr.resolveString(action.value ?? payload['text'] ?? target);
        if (text.isNotEmpty) {
          await Clipboard.setData(ClipboardData(text: text));
          onToast?.call(
            payload['toast']?.toString() ?? '已复制到剪贴板',
            ToastTone.ok,
          );
        }
        return null;

      case 'open_url':
        final url = expr.resolveString(action.value ?? payload['url'] ?? target).trim();
        if (url.startsWith('http://') || url.startsWith('https://')) {
          await GrassBagNativeBridge.instance.openExternalUrl(url);
        } else if (url.isNotEmpty) {
          onToast?.call('仅允许打开 http(s) 安全链接', ToastTone.error);
        }
        return null;

      case 'dsh_prompt':
        final prompt = expr.resolveString(action.value ?? payload['prompt'] ?? target).trim();
        if (prompt.isEmpty) {
          onToast?.call('请输入要发送的内容', ToastTone.info);
        } else if (chatHandoff != null) {
          if (await chatHandoff(prompt)) return null;
        } else if (onSendPrompt != null) {
          await onSendPrompt(prompt);
        } else {
          onToast?.call('未发送，当前没有可用对话', ToastTone.warn);
        }
        // Do not run dependent steps (such as clearing an input or showing
        // a success toast) when this or any nested handoff is unconfirmed.
        onAborted?.call();
        return null;

      case 'sdui_action':
        if (target.isNotEmpty && onSduiAction != null) {
          return await onSduiAction(target, payload.isEmpty ? null : payload);
        }
        return null;

      case 'open_host_settings':
        onOpenHostSettings?.call();
        return null;

      case 'batch':
        String? lastMsg;
        var aborted = false;
        for (final step in action.steps) {
          final res = await executeAction(
            step,
            context: (context != null && context.mounted) ? context : null,
            host: host,
            onSendPrompt: onSendPrompt,
            chatHandoff: chatHandoff,
            onAborted: () => aborted = true,
            onSduiAction: onSduiAction,
            onOpenHostSettings: onOpenHostSettings,
            onToast: onToast,
          );
          if (aborted || _disposed) {
            onAborted?.call();
            return null;
          }
          if (res != null && res.isNotEmpty) lastMsg = res;
        }
        return lastMsg;

      default:
        return null;
    }
  }

  @override
  void dispose() {
    // Back with reduced motion can dispose the page before the 180 ms
    // debounce. Enqueue synchronously so an immediate reopen waits for it.
    if (_persistTimer?.isActive == true) unawaited(_saveForm());
    _disposed = true;
    _persistTimer?.cancel();
    super.dispose();
  }
}

/// Native Mini-App Runner powered by GrassBag's decoupled UI Adapter Layer.
///
/// Works seamlessly both as a full pushable native screen (`embedded: false`) and as a
/// live hot-reloading preview canvas inside the Mini-App Studio Editor (`embedded: true`).
class GbMiniAppHostRunner extends ConsumerStatefulWidget {
  const GbMiniAppHostRunner({
    super.key,
    required this.package,
    this.controller,
    this.embedded = false,
    this.homeShortcut = false,
    this.fromChat = false,
    this.installedOnly = false,
    this.onReopenInstalled,
    this.onEditSchema,
    this.onAiTune,
    this.onSendPrompt,
    this.onOpenHostSettings,
    this.onConsoleChanged,
  });

  final GbMiniAppPackage package;
  final GbMiniAppController? controller;
  final bool embedded;
  final bool homeShortcut;
  final bool fromChat;
  /// Workshop routes run only the precise installed object they opened.
  final bool installedOnly;
  final ValueChanged<GbMiniAppPackage>? onReopenInstalled;
  final VoidCallback? onEditSchema;
  final ValueChanged<String>? onAiTune;
  final FutureOr<void> Function(String prompt)? onSendPrompt;
  final VoidCallback? onOpenHostSettings;
  final ValueChanged<List<ScriptingConsoleEntry>>? onConsoleChanged;

  @override
  ConsumerState<GbMiniAppHostRunner> createState() => _GbMiniAppHostRunnerState();
}

class _GbMiniAppHostRunnerState extends ConsumerState<GbMiniAppHostRunner> {
  final GlobalKey<GbMiniAppFloatingOverlayState> _overlayKey =
      GlobalKey<GbMiniAppFloatingOverlayState>();
  GbMiniAppController? _ownedController;
  ScriptingEngine? _scriptingEngine;
  MiniAppHostBridge? _scriptingBridge;
  String _lastScriptingSignature = '';
  bool _previewWidgetEntry = false;
  int _layoutSignal = 0;
  MiniAppHomeObserver? _homeWindow;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (!widget.embedded) {
      final next = MiniAppHomeObserver.forWindow(Navigator.of(context));
      if (_homeWindow != next) {
        _homeWindow?.leave(this);
        _homeWindow = next;
        next?.enter(this);
      }
    }
  }

  GbMiniAppController get _ctrl => widget.controller ?? _ownedController!;

  bool _hasWidgetEntry(GbMiniAppPackage pkg) =>
      pkg.widgetFile != null &&
      pkg.widgetFile!.trim().isNotEmpty &&
      pkg.files.containsKey(pkg.widgetFile);

  String _effectiveEntryFile(GbMiniAppPackage pkg) {
    if (_previewWidgetEntry && _hasWidgetEntry(pkg)) {
      return pkg.widgetFile!;
    }
    return pkg.entryFile;
  }

  // Bound once when the runner opens. Leaving Temporary Chat must never
  // convert an in-memory form or its delayed callbacks into a normal writer.
  late final bool _privateRun;
  late final bool _tracksInstalled;
  late final ChatSessionScope _openingScope;
  bool _retired = false;
  bool _revisionRetired = false;
  bool _installationRemoved = false;

  GbMiniAppRegistry get _registry => GbMiniAppRegistry.instance;

  bool _isInstalled(GbMiniAppPackage package) =>
      identical(_registry.findById(package.id), package);

  bool _canUseRunner() => mounted && !_retired && !_revisionRetired &&
      (!_tracksInstalled || _isInstalled(widget.package));

  bool _ownsStorage() => !_privateRun && !_retired && !_revisionRetired &&
      (!_tracksInstalled || _isInstalled(widget.package));

  void _onInstalledRevisionChanged() {
    final current = _registry.findById(widget.package.id);
    if (!_revisionRetired && identical(current, widget.package)) return;
    // Immediately stop this exact program, even behind its source editor.
    // The old route remains as an explanation, never a live stale preview.
    if (!_revisionRetired) {
      _revisionRetired = true;
      _disposeScripting();
      _ownedController?.dispose();
      _ownedController = null;
    }
    if (current == null) _installationRemoved = true;
    if (mounted) setState(() {});
  }

  void _reportSaveFailure(MiniAppStateWrite result) {
    if (!mounted || !_ownsStorage()) return;
    ref.read(appProvider.notifier).showToast(
      result == MiniAppStateWrite.conflict
          ? '小程序数据已更新，未覆盖新内容，请重新打开'
          : '小程序修改未保存，请检查设备可用空间',
      tone: ToastTone.warn,
    );
  }

  @override
  void initState() {
    super.initState();
    final opening = ref.read(appProvider);
    _privateRun = opening.isTemporaryChat;
    _openingScope = opening.chatScope;
    _tracksInstalled = widget.installedOnly || widget.fromChat;
    if (_tracksInstalled) {
      _registry.addListener(_onInstalledRevisionChanged);
      final current = _registry.findById(widget.package.id);
      _revisionRetired = !identical(current, widget.package);
      _installationRemoved = current == null;
      if (_revisionRetired) return;
    }
    if (widget.package.isScripting) {
      _bootScriptingEngine(widget.package);
    } else if (widget.controller == null) {
      _ownedController = GbMiniAppController(
        package: widget.package,
        persistState: !widget.embedded,
        ownsStorage: _ownsStorage,
        onSaveFailure: _reportSaveFailure,
      );
      unawaited(_ownedController!.hydrate());
    }
  }

  String _scriptingSignatureFor(GbMiniAppPackage pkg) =>
      jsonEncode(<String, Object?>{
        'id': pkg.id,
        'entry': _effectiveEntryFile(pkg),
        'files': pkg.files,
      });

  void _disposeScripting() {
    _scriptingEngine?.removeListener(_onScriptingEngineChanged);
    _scriptingEngine?.dispose();
    _scriptingEngine = null;
    _scriptingBridge?.dispose();
    _scriptingBridge = null;
  }

  void _onScriptingEngineChanged() {
    _layoutSignal++;
    final eng = _scriptingEngine;
    if (eng != null && widget.onConsoleChanged != null) {
      widget.onConsoleChanged!(eng.consoleEntries);
    }
  }

  void _returnToChat() {
    if (mounted && !widget.embedded && ModalRoute.isCurrentOf(context) == true) {
      Navigator.of(context).popUntil((r) => r.isFirst);
    }
  }

  final _handoff = MiniAppChatHandoff();

  Future<bool> _sendToChat(String text, GbMiniAppPackage package) async {
    if (!_canUseRunner() || widget.homeShortcut) return false;
    final ctrl = ref.read(appProvider.notifier);
    final installed = identical(GbMiniAppRegistry.instance.findById(package.id), package);
    var canContinue = false;
    await _handoff.send(
      text,
      package: package,
      source: ref.read(appProvider),
      controller: ctrl,
      context: context,
      current: () => _canUseRunner() && identical(package, widget.package) &&
          (!installed || identical(GbMiniAppRegistry.instance.findById(package.id), package)),
      toast: (message, tone) => ctrl.showToast(message, tone: tone),
      onSendPrompt: widget.onSendPrompt,
      onAccepted: () {
        canContinue = true;
        _returnToChat();
      },
    );
    return canContinue;
  }

  void _bootScriptingEngine(GbMiniAppPackage pkg) {
    if (!_canUseRunner()) return;
    _disposeScripting();
    _lastScriptingSignature = _scriptingSignatureFor(pkg);
    // Capture only the ordinary owner, not the conversation or its contents.
    // A quick Back may still flush Storage; a host or privacy switch cannot.
    final chatOwner = widget.fromChat ? ProviderScope.containerOf(context, listen: false) : null;
    final chatHost = chatOwner?.read(appProvider).activeHostId;
    final chatSession = chatOwner?.read(appProvider).activeSessionId;
    final chatTemporary = chatOwner?.read(appProvider).isTemporaryChat ?? false;
    bool current() {
      if (!_isInstalled(pkg)) return false;
      if (chatOwner == null) return true;
      try {
        final state = chatOwner.read(appProvider);
        return state.isTemporaryChat == chatTemporary &&
            state.activeHostId == chatHost &&
            (chatTemporary ? state.activeSessionId == chatSession : (chatSession != null && state.activeSessionId == chatSession));
      } catch (_) {
        return false;
      }
    }
    MiniAppProgressPublisher? publisher;
    if (!widget.embedded && GrassBagNativeBridge.instance.isAndroidNative &&
        current() && MiniAppProgressCard.supports(pkg)) {
      // Keep the identity only, never a chat snapshot. A fast Back can still
      // commit the last edit; a host switch or temporary session cannot.
      final owner = ProviderScope.containerOf(context, listen: false);
      final hostId = owner.read(appProvider).activeHostId;
      if (!owner.read(appProvider).isTemporaryChat) {
        publisher = MiniAppProgressPublisher(pkg, () {
          try {
            final state = owner.read(appProvider);
            return current() && !state.isTemporaryChat && hostId == state.activeHostId;
          } catch (_) {
            return false;
          }
        });
      }
    }
    final bridge = widget.homeShortcut
        ? MiniAppHostBridge(package: pkg, homeShortcut: true, stillInstalled: current,
            progressPublisher: publisher)
        : MiniAppHostBridge(
      package: pkg,
      progressPublisher: publisher,
      // A stale installed route never falls back to detached-program privileges.
      stillInstalled: _tracksInstalled || (!widget.embedded && current()) ? current : null,
      contextGetter: () => mounted ? context : null,
      readAppState: () => mounted ? ref.read(appProvider) : null,
      readAppController: () => mounted ? ref.read(appProvider.notifier) : null,
      onOpenHostSettings: widget.onOpenHostSettings,
      onToast: (msg, tone) {
        if (mounted) ref.read(appProvider.notifier).showToast(msg, tone: tone);
      },
      onSendPrompt: widget.onSendPrompt,
      onChatAccepted: _returnToChat,
      persistKv: !widget.embedded,
      ownsStorage: _ownsStorage,
    );

    final activeEntry = _effectiveEntryFile(pkg);
    final engine = ScriptingEngine(
      files: pkg.files.isNotEmpty
          ? pkg.files
          : <String, String>{activeEntry: ''},
      entryFile: activeEntry,
      restrictedPreview: widget.homeShortcut,
      isolationLabel: '桌面模式不支持，请在工坊中打开',
      hostBindingsBuilder: bridge.buildBindings,
      colorSchemeProvider: () {
        if (!mounted) return 'dark';
        return Theme.of(context).brightness == Brightness.dark ? 'dark' : 'light';
      },
      onExitRequested: () {
        // An outgoing runner stays mounted through its reverse transition.
        // Script.exit() may close only the route it owns, never the chat or
        // another page that became current while a script callback was pending.
        if (!widget.embedded &&
            mounted &&
            ModalRoute.isCurrentOf(context) == true) {
          unawaited(Navigator.of(context).maybePop());
        }
      },
    );
    engine.addListener(_onScriptingEngineChanged);
    _scriptingBridge = bridge;
    _scriptingEngine = engine;

    unawaited(() async {
      await bridge.hydrate();
      if (_scriptingEngine == engine && !engine.disposed &&
          (!(widget.homeShortcut || _tracksInstalled) || current())) {
        await engine.start();
      }
    }());
  }

  @override
  void didUpdateWidget(covariant GbMiniAppHostRunner oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (_revisionRetired) return;
    if (widget.package.isScripting) {
      if (_ownedController != null) {
        _ownedController?.dispose();
        _ownedController = null;
      }
      if (oldWidget.package.id != widget.package.id || !_hasWidgetEntry(widget.package)) {
        _previewWidgetEntry = false;
      }
      final nextSig = _scriptingSignatureFor(widget.package);
      if (_scriptingEngine == null || nextSig != _lastScriptingSignature) {
        _bootScriptingEngine(widget.package);
      }
      return;
    }

    if (_scriptingEngine != null) {
      _disposeScripting();
    }
    if (widget.controller == null) {
      if (_ownedController == null) {
        _ownedController = GbMiniAppController(
          package: widget.package,
          persistState: !widget.embedded,
          ownsStorage: _ownsStorage,
          onSaveFailure: _reportSaveFailure,
        );
        unawaited(_ownedController!.hydrate());
      } else if (oldWidget.package.id != widget.package.id ||
          jsonEncode(oldWidget.package.toJson()) != jsonEncode(widget.package.toJson())) {
        _ownedController!.updatePackage(
          widget.package,
          resetStateIfMissing: oldWidget.package.id != widget.package.id,
        );
        if (!_ownedController!.hydrated) unawaited(_ownedController!.hydrate());
      }
    }
  }

  @override
  void dispose() {
    if (_tracksInstalled) _registry.removeListener(_onInstalledRevisionChanged);
    _homeWindow?.leave(this);
    _disposeScripting();
    _ownedController?.dispose();
    super.dispose();
  }

  Map<String, dynamic> _buildHostContext(GrassBagAppState state) {
    final host = state.activeHost;
    final connected = state.connectionPhase == ConnectionPhase.connected;
    final modelLabel = state.activeModelId.trim().isNotEmpty
        ? state.activeModelId.trim()
        : (state.activeModelProvider.trim().isNotEmpty
            ? state.activeModelProvider.trim()
            : '默认模型');
    final ws = state.activeWorkspaceDisplayName.isNotEmpty
        ? state.activeWorkspaceDisplayName
        : (state.activeWorkspace.isNotEmpty ? state.activeWorkspace : '默认工作区');
    return <String, dynamic>{
      'id': host.id,
      'name': host.name,
      'address': host.address,
      'isLocal': host.isLocal,
      'connected': connected,
      'status': connected
          ? '已连接'
          : (host.needsAuth ? '待授权' : '离线'),
      'model': modelLabel,
      'provider': state.activeModelProvider,
      'workspace': ws,
      'platform': GrassBagAppleNativeUi.isMacOs
          ? 'macOS'
          : (GrassBagAppleNativeUi.isIosOrIpad ? 'iOS / iPadOS' : 'Android / Web'),
      'sessionCount': state.sessions.length,
      'pendingApprovals': state.pendingInteractions.length,
      'bridgeMode': host.bridged ? 'gbridge' : (host.directMode ? 'direct' : 'offline'),
    };
  }

  Future<String?> _handleAction(
    GbUiAction action,
    Map<String, dynamic> hostMap,
  ) async {
    if (!_canUseRunner()) return null;
    final appCtrl = ref.read(appProvider.notifier);
    final package = widget.package;
    return _ctrl.executeAction(
      action,
      context: context,
      host: hostMap,
      onToast: (msg, tone) => appCtrl.showToast(msg, tone: tone),
      onOpenHostSettings: widget.onOpenHostSettings ??
          () => appCtrl.showToast('请前往「设置 → 本机与远程主机」管理连接', tone: ToastTone.info),
      chatHandoff: (prompt) => _sendToChat(prompt, package),
      onSduiAction: (actionId, payload) async {
        return appCtrl.invokeSduiAction(
          'miniapp:${_ctrl.package.id}',
          actionId,
          payload,
        );
      },
    );
  }

  Future<void> _showScriptingConsoleSheet(GrassBagGlassTier tier) async {
    final engine = _scriptingEngine;
    if (engine == null) return;
    await showGrassBagSheet<void>(
      context,
      title: '开发者控制台',
      subtitle: '${widget.package.name} · 共 ${engine.consoleEntries.length} 条日志',
      icon: CupertinoIcons.chevron_left_slash_chevron_right,
      bodyBuilder: (sheetCtx) {
        final t = GrassBagTokens.of(sheetCtx);
        return ListenableBuilder(
          listenable: engine,
          builder: (ctx, _) {
            final logs = engine.consoleEntries;
            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              mainAxisSize: MainAxisSize.min,
              children: [
                Row(
                  children: [
                    Expanded(
                      child: GrassBagSecondaryGlassButton(
                        label: '复制全部日志',
                        icon: CupertinoIcons.doc_on_doc,
                        height: 36,
                        tier: tier,
                        onTap: () async {
                          final text = logs
                              .map((e) => '[${e.level.toUpperCase()}] ${e.message}')
                              .join('\n');
                          await Clipboard.setData(ClipboardData(text: text));
                          if (mounted) {
                            ref
                                .read(appProvider.notifier)
                                .showToast('已复制控制台输出', tone: ToastTone.ok);
                          }
                        },
                      ),
                    ),
                    const SizedBox(width: 8),
                    GrassBagSecondaryGlassButton(
                      label: '清空',
                      icon: CupertinoIcons.trash,
                      height: 36,
                      tier: tier,
                      onTap: engine.clearConsole,
                    ),
                  ],
                ),
                const SizedBox(height: 10),
                GrassBagSheetSection(
                  padding: const EdgeInsets.all(12),
                  children: [
                    if (logs.isEmpty)
                      Padding(
                        padding: const EdgeInsets.symmetric(vertical: 14),
                        child: Text(
                          '暂无控制台日志。脚本中的 console.log / warn / error 输出将实时显示在这里。',
                          style: TextStyle(fontSize: 12.5, color: t.text3),
                        ),
                      )
                    else
                      for (final entry in logs.reversed.take(80))
                        Padding(
                          padding: const EdgeInsets.symmetric(vertical: 4),
                          child: Row(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Container(
                                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1.5),
                                decoration: ShapeDecoration(
                                  color: (entry.level == 'error'
                                          ? t.err
                                          : (entry.level == 'warn' ? t.warn : t.primary))
                                      .withValues(alpha: 0.14),
                                  shape: const StadiumBorder(),
                                ),
                                child: Text(
                                  entry.level.toUpperCase(),
                                  style: TextStyle(
                                    fontSize: 10,
                                    fontWeight: FontWeight.w700,
                                    color: entry.level == 'error'
                                        ? t.err
                                        : (entry.level == 'warn' ? t.warn : t.primary),
                                  ),
                                ),
                              ),
                              const SizedBox(width: 8),
                              Expanded(
                                child: SelectableText(
                                  entry.message,
                                  style: TextStyle(
                                    fontSize: 12,
                                    height: 1.4,
                                    fontFamily: 'SF Mono',
                                    fontFamilyFallback: const ['Menlo', 'monospace'],
                                    color: t.text,
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                  ],
                ),
              ],
            );
          },
        );
      },
    );
  }

  Future<void> _showMiniAppQuickMenuSheet({
    BuildContext? hostContext,
    required GrassBagGlassTier tier,
    required bool isScripting,
    bool hasError = false,
    int errorCount = 0,
    bool canDismissModal = false,
  }) async {
    if (!_canUseRunner()) return;
    final pkg = widget.package;
    final hasWidgetMode = isScripting && _hasWidgetEntry(pkg);
    final dialogCtx = hostContext ?? context;
    await showGrassBagSheet<void>(
      dialogCtx,
      title: pkg.name,
      subtitle: pkg.subtitle.isNotEmpty
          ? pkg.subtitle
          : (isScripting ? 'Scripting TSX 原生小程序' : 'GrassBag 原生小程序'),
      icon: GrassBagUiAdapter.resolveIcon(pkg.icon, fallback: CupertinoIcons.cube_box_fill),
      bodyBuilder: (sheetCtx) {
        final t = GrassBagTokens.of(sheetCtx);
        final tiles = <Widget>[
          _QuickActionTile(
            icon: CupertinoIcons.arrow_counterclockwise,
            label: isScripting ? '重新运行' : '重置状态',
            color: t.primary,
            onTap: () {
              Navigator.of(sheetCtx).pop();
              if (!_canUseRunner()) return;
              if (isScripting) {
                final eng = _scriptingEngine;
                if (eng != null) unawaited(eng.start());
              } else {
                unawaited(_ctrl.resetState());
              }
            },
          ),
          if (widget.onAiTune != null)
            _QuickActionTile(
              icon: CupertinoIcons.sparkles,
              label: hasError ? 'AI 修报错' : 'AI 调优',
              color: const Color(0xFF0A84FF),
              badgeDot: hasError,
              onTap: () {
                Navigator.of(sheetCtx).pop();
                if (!_canUseRunner()) return;
                final engine = _scriptingEngine;
                final errText = engine?.lastError?.trim() ?? '';
                final errLogs = engine?.consoleEntries
                        .where((e) => e.level == 'error')
                        .map((e) => e.message)
                        .take(5)
                        .join('\n') ??
                    '';
                final ctxPrompt = (errText.isNotEmpty || errLogs.isNotEmpty)
                    ? '运行「${pkg.name}」时出现以下问题，请定位并修复后通过自测：\n$errText\n$errLogs'.trim()
                    : '请帮我调优「${pkg.name}」的手机端界面排版与交互体验：';
                widget.onAiTune!(ctxPrompt);
              },
            ),
          if (widget.onEditSchema != null)
            _QuickActionTile(
              icon: CupertinoIcons.pencil,
              label: '编辑源码',
              color: const Color(0xFF5856D6),
              onTap: () {
                Navigator.of(sheetCtx).pop();
                if (!_canUseRunner()) return;
                widget.onEditSchema!();
              },
            ),
          if (isScripting)
            _QuickActionTile(
              icon: CupertinoIcons.lock_shield_fill,
              label: '权限管理',
              color: const Color(0xFF34C759),
              onTap: () {
                Navigator.of(sheetCtx).pop();
                if (!_canUseRunner()) return;
                unawaited(showMiniAppPermissionsSheet(context, pkg, tier: tier));
              },
            ),
          if (isScripting)
            _QuickActionTile(
              icon: CupertinoIcons.chevron_left_slash_chevron_right,
              label: hasError ? '控制台 ($errorCount)' : '控制台',
              color: hasError ? t.err : const Color(0xFFFF9500),
              badgeDot: hasError,
              onTap: () {
                Navigator.of(sheetCtx).pop();
                if (!_canUseRunner()) return;
                unawaited(_showScriptingConsoleSheet(tier));
              },
            ),
        ];

        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            LayoutBuilder(
              builder: (_, box) {
                final cols = box.maxWidth >= 420 ? tiles.length.clamp(2, 4) : 2;
                final rows = <Widget>[];
                for (var i = 0; i < tiles.length; i += cols) {
                  if (i > 0) rows.add(const SizedBox(height: 8));
                  rows.add(
                    Row(
                      children: [
                        for (var c = 0; c < cols; c++) ...[
                          if (c > 0) const SizedBox(width: 8),
                          Expanded(
                            child: i + c < tiles.length
                                ? tiles[i + c]
                                : const SizedBox.shrink(),
                          ),
                        ],
                      ],
                    ),
                  );
                }
                return Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  mainAxisSize: MainAxisSize.min,
                  children: rows,
                );
              },
            ),
            const SizedBox(height: 12),
            GrassBagSheetSection(
              children: [
                if (hasWidgetMode)
                  GrassBagListTile(
                    leading: Icon(
                      _previewWidgetEntry
                          ? CupertinoIcons.app_fill
                          : CupertinoIcons.square_grid_2x2_fill,
                      size: 18,
                      color: t.primary,
                    ),
                    title: Text(
                      _previewWidgetEntry ? '切换为主应用 (index)' : '切换为桌面小组件 (widget)',
                      style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600, color: t.text),
                    ),
                    subtitle: Text(
                      _previewWidgetEntry ? '当前正在预览小组件视图' : '实时预览桌面小组件与锁屏布局',
                      style: TextStyle(fontSize: 12, color: t.text3),
                    ),
                    onTap: () {
                      Navigator.of(sheetCtx).pop();
                      if (!_canUseRunner()) return;
                      setState(() {
                        _previewWidgetEntry = !_previewWidgetEntry;
                        _layoutSignal++;
                      });
                      _bootScriptingEngine(pkg);
                    },
                  ),
                if (canDismissModal)
                  GrassBagListTile(
                    leading: Icon(CupertinoIcons.chevron_down_circle, size: 18, color: t.primary),
                    title: Text(
                      '关闭当前弹窗页',
                      style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600, color: t.text),
                    ),
                    onTap: () {
                      Navigator.of(sheetCtx).pop();
                      _scriptingEngine?.dismissPresented();
                    },
                  ),
                GrassBagListTile(
                  leading: Icon(CupertinoIcons.checkmark_shield_fill, size: 18, color: t.ok),
                  title: Text(
                    '一键运行自动化自测',
                    style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600, color: t.text),
                  ),
                  subtitle: Text(
                    '校验语法、沙箱渲染树与已注册 AI 技能（${GbMiniAppSkillSpec.extractFromPackage(pkg).length} 项）',
                    style: TextStyle(fontSize: 11.5, color: t.text3),
                  ),
                  onTap: () async {
                    Navigator.of(sheetCtx).pop();
                    final appState = ref.read(appProvider);
                    final appCtrl = ref.read(appProvider.notifier);
                    final report = await GbMiniAppTestRunner.runFullSuite(
                      pkg,
                      appState: appState,
                    );
                    if (!mounted) return;
                    appCtrl.showToast(
                      report.passed
                          ? '「${pkg.name}」${report.statusLabel} · ${report.score}/100 分（${report.renderedNodeCount} 组件）'
                          : '「${pkg.name}」发现 ${report.failCount} 项问题，可点「AI 修报错」自动修复',
                      tone: report.cleanPass ? ToastTone.ok : ToastTone.warn,
                    );
                  },
                ),
                GrassBagListTile(
                  leading: Icon(CupertinoIcons.xmark_circle_fill, size: 18, color: t.err),
                  title: Text(
                    '退出小程序',
                    style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600, color: t.err),
                  ),
                  onTap: () {
                    Navigator.of(sheetCtx).pop();
                    if (mounted) Navigator.of(context).maybePop();
                  },
                ),
              ],
            ),
          ],
        );
      },
    );
  }

  Widget _buildScriptingRunner(BuildContext context, GrassBagAppState appState) {
    final engine = _scriptingEngine;
    if (engine == null) {
      return const Center(child: CupertinoActivityIndicator());
    }

    return ListenableBuilder(
      listenable: engine,
      builder: (ctx, _) {
        final vnode = engine.renderResolvedTree();
        final err = engine.lastError;
        final errCount = engine.consoleEntries.where((e) => e.level == 'error').length;
        final hasErrLog = errCount > 0 || (err != null && err.isNotEmpty);
        final hasWidgetMode = _hasWidgetEntry(widget.package);

        Widget buildErrorView(BuildContext c) => Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              mainAxisSize: MainAxisSize.min,
              children: [
                GrassBagStatusBanner(
                  tone: GrassBagBannerTone.error,
                  icon: CupertinoIcons.exclamationmark_triangle_fill,
                  title: 'Scripting 运行错误',
                  message: err ?? '',
                  borderRadius: 18,
                  padding: const EdgeInsets.all(14),
                ),
                const SizedBox(height: 12),
                Row(
                  children: [
                    Expanded(
                      child: GrassBagPrimaryGlassButton(
                        label: '重新运行脚本',
                        icon: CupertinoIcons.refresh,
                        height: 38,
                        tier: appState.glassTier,
                        onTap: () => unawaited(engine.start()),
                      ),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: GrassBagSecondaryGlassButton(
                        label: widget.homeShortcut ? '关闭' : '查看控制台',
                        icon: widget.homeShortcut ? CupertinoIcons.xmark : CupertinoIcons.chevron_left_slash_chevron_right,
                        height: 38,
                        tier: appState.glassTier,
                        onTap: widget.homeShortcut
                            ? () => Navigator.of(c).maybePop()
                            : () => unawaited(_showScriptingConsoleSheet(appState.glassTier)),
                      ),
                    ),
                  ],
                ),
              ],
            );

        Widget buildEmptyBootView(BuildContext c) => GrassBagUiAdapter.of(c).buildEmptyState(
              c,
              icon: CupertinoIcons.sparkles,
              title: engine.exited ? '脚本已执行完成'
                  : widget.homeShortcut ? widget.package.name : '正在启动 Scripting 引擎…',
              subtitle: engine.exited
                  ? (engine.consoleEntries.isNotEmpty
                      ? engine.consoleEntries.last.message
                      : '可点击浮窗菜单查看控制台输出或重新运行')
                  : widget.homeShortcut ? '正在打开本机小程序…'
                  : '支持 TSX / React Hooks / SwiftUI 视图与 GrassBag 全部原生能力',
              actionLabel: engine.exited ? '重新运行' : null,
              onAction: engine.exited ? () => unawaited(engine.start()) : null,
              tier: appState.glassTier,
            );

        final surface = vnode != null && err == null && !widget.embedded && !engine.isWidgetMode
            ? ScriptingSurface.compile(vnode, engine)
            : null;
        Widget buildTree(BuildContext c) => Builder(
              builder: (_) => ScriptingVNodeRenderer(
                node: surface == null ? vnode! : ScriptingSurface.grassBagNode(surface),
                engine: engine,
                tier: appState.glassTier,
                onCopied: (label) =>
                    ref.read(appProvider.notifier).showToast('已复制 $label', tone: ToastTone.ok),
              ),
            );

        // Embedded Studio IDE Preview Mode
        if (widget.embedded) {
          Widget embeddedBody;
          final bool embeddedNeedsScroll;
          if (err != null && err.isNotEmpty) {
            embeddedBody = buildErrorView(ctx);
            embeddedNeedsScroll = true;
          } else if (vnode == null) {
            embeddedBody = buildEmptyBootView(ctx);
            embeddedNeedsScroll = true;
          } else if (engine.isWidgetMode) {
            embeddedBody = Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              mainAxisSize: MainAxisSize.min,
              children: [
                Padding(
                  padding: const EdgeInsets.only(bottom: 10),
                  child: Row(
                    children: [
                      GrassBagUiAdapter.of(ctx).buildBadge(
                        ctx,
                        label: 'Widget 桌面小组件预览',
                        tone: GbSemanticTone.accent,
                      ),
                    ],
                  ),
                ),
                GrassBagCard(
                  borderRadius: 26,
                  padding: const EdgeInsets.all(16),
                  child: buildTree(ctx),
                ),
              ],
            );
            embeddedNeedsScroll = true;
          } else {
            embeddedBody = buildTree(ctx);
            embeddedNeedsScroll = !ScriptingVNodeRenderer.prefersFullBleedViewport(vnode);
          }

          return LayoutBuilder(
            builder: (layoutCtx, box) {
              final hasBoundedH = box.hasBoundedHeight && box.maxHeight.isFinite;
              Widget body = embeddedBody;
              if (hasBoundedH && embeddedNeedsScroll) {
                body = SingleChildScrollView(
                  physics: const BouncingScrollPhysics(parent: AlwaysScrollableScrollPhysics()),
                  padding: const EdgeInsets.all(12),
                  child: body,
                );
              }
              if (!hasWidgetMode) return body;
              final switcher = Padding(
                padding: EdgeInsets.fromLTRB(hasBoundedH ? 12 : 0, hasBoundedH ? 10 : 0, hasBoundedH ? 12 : 0, 10),
                child: GrassBagSegmentedControl(
                  labels: const ['主应用 (index)', '桌面小组件 (widget)'],
                  selectedIndex: _previewWidgetEntry ? 1 : 0,
                  tier: appState.glassTier,
                  onSelected: (idx) {
                    final next = idx == 1;
                    if (next == _previewWidgetEntry) return;
                    setState(() => _previewWidgetEntry = next);
                    _bootScriptingEngine(widget.package);
                  },
                ),
              );
              return Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                mainAxisSize: hasBoundedH ? MainAxisSize.max : MainAxisSize.min,
                children: [
                  switcher,
                  if (hasBoundedH) Expanded(child: body) else body,
                ],
              );
            },
          );
        }

        // Full-Screen Native Mini-App Mode: 100% unobstructed edge-to-edge canvas + auto-dodging capsule!
        final hostTokens = GrassBagTokens.of(ctx);
        final preferredBrightness =
            (err == null && vnode != null) ? ScriptingVNodeRenderer.findPreferredBrightness(vnode) : null;
        final needsThemeOverride = preferredBrightness != null &&
            ((preferredBrightness == Brightness.dark) != hostTokens.isDark);
        final effectiveTheme = needsThemeOverride
            ? GrassBagTokens.resolve(hostTokens.accent, preferredBrightness).toMaterialTheme()
            : null;
        final effectiveIsDark = preferredBrightness != null
            ? (preferredBrightness == Brightness.dark)
            : hostTokens.isDark;

        Widget buildFullScreenStage(BuildContext stageCtx) {
          final metrics = GbViewportMetrics.of(stageCtx);
          final topPad = metrics.effectiveTopInset;
          final botPad = metrics.bottomSafeInset;
          final isWide = metrics.size.width >= 760.0;
          final st = GrassBagTokens.of(stageCtx);

          Widget canvasChild;
          if (err != null && err.isNotEmpty) {
            canvasChild = SingleChildScrollView(
              physics: const BouncingScrollPhysics(parent: AlwaysScrollableScrollPhysics()),
              padding: EdgeInsets.fromLTRB(16, topPad + 54, 16, 44 + botPad),
              child: Center(
                child: ConstrainedBox(
                  constraints: BoxConstraints(maxWidth: isWide ? 720.0 : double.infinity),
                  child: buildErrorView(stageCtx),
                ),
              ),
            );
          } else if (vnode == null) {
            canvasChild = Center(
              child: Padding(
                padding: EdgeInsets.fromLTRB(20, topPad + 32, 20, 32 + botPad),
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 460),
                  child: buildEmptyBootView(stageCtx),
                ),
              ),
            );
          } else if (engine.isWidgetMode) {
            canvasChild = SingleChildScrollView(
              physics: const BouncingScrollPhysics(parent: AlwaysScrollableScrollPhysics()),
              padding: EdgeInsets.fromLTRB(20, topPad + 56, 20, 44 + botPad),
              child: Center(
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 420),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Row(
                        children: [
                          GrassBagUiAdapter.of(stageCtx).buildBadge(
                            stageCtx,
                            label: 'Widget 桌面小组件预览',
                            tone: GbSemanticTone.accent,
                          ),
                          const Spacer(),
                          if (hasWidgetMode)
                            GrassBagSecondaryGlassButton(
                              label: '切回主应用',
                              icon: CupertinoIcons.app_fill,
                              height: 30,
                              tier: appState.glassTier,
                              onTap: () {
                                setState(() {
                                  _previewWidgetEntry = false;
                                  _layoutSignal++;
                                });
                                _bootScriptingEngine(widget.package);
                              },
                            ),
                        ],
                      ),
                      const SizedBox(height: 12),
                      GrassBagCard(
                        borderRadius: 26,
                        padding: const EdgeInsets.all(16),
                        child: buildTree(stageCtx),
                      ),
                    ],
                  ),
                ),
              ),
            );
          } else if (ScriptingVNodeRenderer.prefersFullBleedViewport(vnode)) {
            canvasChild = buildTree(stageCtx);
          } else {
            canvasChild = Builder(
              builder: (innerCtx) {
                final innerTopPad = math.max(topPad, MediaQuery.paddingOf(innerCtx).top);
                return SingleChildScrollView(
                  keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
                  physics: const BouncingScrollPhysics(parent: AlwaysScrollableScrollPhysics()),
                  padding: EdgeInsets.fromLTRB(16, innerTopPad + 20, 16, 40 + botPad),
                  child: Center(
                    child: ConstrainedBox(
                      constraints: BoxConstraints(maxWidth: isWide ? 760.0 : double.infinity),
                      child: buildTree(innerCtx),
                    ),
                  ),
                );
              },
            );
          }

          if (surface != null) {
            final compatibilityCanvas = canvasChild;
            canvasChild = GbSurfaceHost(
              owner: engine,
              tree: surface,
              padding: EdgeInsets.fromLTRB(16, topPad + 54, 16, 40 + botPad),
              fallback: (_) => compatibilityCanvas,
            );
          }

          final modalActive = engine.hasPresentedModal && engine.activeIsSheet;
          if (modalActive) {
            canvasChild = Container(
              color: st.isDark ? const Color(0xFF0C0E14) : st.bgSolid,
              child: SafeArea(
                bottom: false,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    // Subtle iOS modal grabber handle
                    Center(
                      child: Container(
                        margin: const EdgeInsets.only(top: 8, bottom: 4),
                        width: 36,
                        height: 4,
                        decoration: BoxDecoration(
                          color: st.text3.withValues(alpha: 0.35),
                          borderRadius: BorderRadius.circular(99),
                        ),
                      ),
                    ),
                    Expanded(child: canvasChild),
                  ],
                ),
              ),
            );
          }

          final overlayShell = Stack(
            fit: StackFit.expand,
            children: [
              GbMiniAppFloatingOverlay(
                key: _overlayKey,
                canNavigateBack: modalActive,
                hasError: hasErrLog,
                layoutSignal: _layoutSignal,
                tier: appState.glassTier,
                onOpenMenu: widget.homeShortcut
                    ? () => unawaited(showGrassBagSheet<void>(
                        stageCtx,
                        title: widget.package.name,
                        bodyBuilder: (_) => const Text(
                          '桌面模式仅使用此小程序的本机数据，不连接主机。编辑小程序请前往工坊。',
                        ),
                      ))
                    : () => unawaited(
                  _showMiniAppQuickMenuSheet(
                    hostContext: stageCtx,
                    tier: appState.glassTier,
                    isScripting: true,
                    hasError: hasErrLog,
                    errorCount: errCount > 0 ? errCount : (err != null ? 1 : 0),
                    canDismissModal: modalActive,
                  ),
                ),
                onBackOrClose: () {
                  if (modalActive) {
                    engine.dismissPresented();
                  } else {
                    Navigator.of(stageCtx).maybePop();
                  }
                },
                onForceClose: () => Navigator.of(stageCtx).maybePop(),
                child: canvasChild,
              ),
              const GrassBagToastOverlay(bottomOffset: 28),
            ],
          );

          final scaffold = Scaffold(
            backgroundColor: Colors.transparent,
            body: overlayShell,
          );

          // If the Mini-App locks preferredColorScheme="dark", paint a deep cinema-dark surface
          // instead of leaking a light-mode sky gradient behind white text!
          if (preferredBrightness != null) {
            return AnnotatedRegion<SystemUiOverlayStyle>(
              value: effectiveIsDark ? SystemUiOverlayStyle.light : SystemUiOverlayStyle.dark,
              child: ColoredBox(
                color: effectiveIsDark ? const Color(0xFF0A0C10) : const Color(0xFFF4F6FA),
                child: scaffold,
              ),
            );
          }
          return GrassBagGlassPage(child: scaffold);
        }

        if (effectiveTheme != null) {
          return Theme(
            data: effectiveTheme,
            child: Builder(builder: buildFullScreenStage),
          );
        }
        return buildFullScreenStage(ctx);
      },
    );
  }

  Widget _buildRetiredRevision(BuildContext context, GrassBagAppState appState) {
    final latest = _installationRemoved ? null : _registry.findById(widget.package.id);
    final action = widget.onReopenInstalled;
    final canReopen = latest != null && action != null && !_privateRun &&
        !_retired && appState.chatScope == _openingScope;
    return GrassBagGlassPage(
      child: SafeArea(
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 420),
            child: SingleChildScrollView(
              padding: const EdgeInsets.all(24),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  GrassBagUiAdapter.of(context).buildEmptyState(
                    context,
                    title: _installationRemoved ? '小程序已删除' : '小程序已有新版本',
                    subtitle: _installationRemoved
                        ? '旧版本已停止，不能再次打开。'
                        : (canReopen ? '旧版本已停止，打开已保存的版本可继续使用。' : '旧版本已停止，请从工坊打开当前版本。'),
                    icon: CupertinoIcons.cube_box,
                    tier: appState.glassTier,
                  ),
                  const SizedBox(height: 18),
                  if (canReopen) ...[
                    GrassBagPrimaryGlassButton(
                      label: '打开已保存的版本',
                      height: 48,
                      tier: appState.glassTier,
                      onTap: () {
                        if (!mounted || _retired ||
                            ref.read(appProvider).chatScope != _openingScope ||
                            ModalRoute.isCurrentOf(context) != true ||
                            !_isInstalled(latest)) {
                          return;
                        }
                        action(latest);
                      },
                    ),
                    const SizedBox(height: 8),
                  ],
                  GrassBagSecondaryGlassButton(
                    label: '返回',
                    height: 48,
                    tier: appState.glassTier,
                    onTap: () {
                      if (ModalRoute.isCurrentOf(context) == true) {
                        unawaited(Navigator.of(context).maybePop());
                      }
                    },
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final appState = ref.watch(appProvider);
    if (!widget.embedded && !widget.homeShortcut) {
      ref.listen(appProvider.select((s) => (
        host: s.activeHostId, address: s.activeHost.address, local: s.activeHost.isLocal,
        session: s.activeSessionId, temporary: s.isTemporaryChat, view: s.sessionRenderGen,
      )), (prev, next) {
        final privacyChanged = next.temporary != _privateRun;
        final privateOwnerChanged = _privateRun && (prev?.host != next.host ||
            prev?.address != next.address || prev?.local != next.local || prev?.view != next.view);
        if (_retired || !(widget.fromChat || privacyChanged || privateOwnerChanged)) return;
        _retired = true;
        final route = ModalRoute.of(context);
        if (route != null && route.isActive) route.navigator?.removeRoute(route);
      });
    }
    if (_revisionRetired) return _buildRetiredRevision(context, appState);
    if (widget.package.isScripting) {
      return _buildScriptingRunner(context, appState);
    }
    final t = GrassBagTokens.of(context);
    final hostMap = _buildHostContext(appState);

    return ListenableBuilder(
      listenable: _ctrl,
      builder: (ctx, _) {
        final page = _ctrl.currentPage;
        final expr = _ctrl.buildContext(host: hostMap);
        final pageTitle = page != null
            ? expr.resolveString(page.title, fallback: _ctrl.package.name)
            : _ctrl.package.name;
        final pageSubtitle = page?.subtitle != null && page!.subtitle!.isNotEmpty
            ? expr.resolveString(page.subtitle)
            : (_ctrl.canPopPage ? _ctrl.package.name : _ctrl.package.subtitle);

        final Widget renderedBody = page == null
            ? GrassBagUiAdapter.of(ctx).buildEmptyState(
                ctx,
                title: '页面未定义',
                subtitle: '该小程序未配置有效的页面节点',
                icon: CupertinoIcons.cube_box,
                tier: appState.glassTier,
              )
            : GbUiNodeRenderer(
                node: page.body,
                tier: appState.glassTier,
                exprContext: expr,
                onStateChange: (k, v) {
                  if (_canUseRunner()) _ctrl.setStateValue(k, v);
                },
                onAction: (action) => _handleAction(action, hostMap),
                onCopied: (label) => ref
                    .read(appProvider.notifier)
                    .showToast('已复制 $label', tone: ToastTone.ok),
              );

        if (widget.embedded) {
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (_ctrl.canPopPage)
                Padding(
                  padding: const EdgeInsets.only(bottom: 10),
                  child: Row(
                    children: [
                      GrassBagSecondaryGlassButton(
                        label: '返回上页',
                        icon: CupertinoIcons.chevron_back,
                        height: 34,
                        tier: appState.glassTier,
                        onTap: _ctrl.popPage,
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: Text(
                          pageTitle,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 14,
                            fontWeight: FontWeight.w600,
                            color: t.text,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              renderedBody,
            ],
          );
        }

        final metrics = GbViewportMetrics.of(ctx);
        final topPad = metrics.effectiveTopInset;
        final botPad = metrics.bottomSafeInset;
        final isWide = metrics.size.width >= 760.0;

        void handleBack() {
          if (_ctrl.canPopPage) {
            _ctrl.popPage();
          } else {
            Navigator.of(ctx).pop();
          }
        }

        return PopScope(
          canPop: !_ctrl.canPopPage,
          onPopInvokedWithResult: (didPop, _) {
            if (!didPop && _ctrl.canPopPage) {
              _ctrl.popPage();
            }
          },
          child: GrassBagGlassPage(
            child: Scaffold(
              backgroundColor: Colors.transparent,
              body: Stack(
                fit: StackFit.expand,
                children: [
                  GbMiniAppFloatingOverlay(
                    key: _overlayKey,
                    canNavigateBack: _ctrl.canPopPage,
                    layoutSignal: _ctrl.pageStack.length * 100 + _ctrl.state.length,
                    tier: appState.glassTier,
                    onOpenMenu: () => unawaited(
                      _showMiniAppQuickMenuSheet(
                        tier: appState.glassTier,
                        isScripting: false,
                      ),
                    ),
                    onBackOrClose: handleBack,
                    onForceClose: () => Navigator.of(ctx).maybePop(),
                    child: Builder(
                      builder: (innerCtx) {
                        // Don’t expose editable defaults while an earlier close is still saving.
                        if (_ownedController != null && !_ctrl.hydrated && _ctrl.persistState) {
                          return const Center(child: CircularProgressIndicator.adaptive(semanticsLabel: '正在读取小程序数据'));
                        }
                        final innerTopPad = math.max(topPad, MediaQuery.paddingOf(innerCtx).top);
                        Widget compatibility(BuildContext _) => SingleChildScrollView(
                          keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
                          physics: const BouncingScrollPhysics(
                            parent: AlwaysScrollableScrollPhysics(),
                          ),
                          padding: EdgeInsets.fromLTRB(
                            16,
                            innerTopPad + 20,
                            16,
                            44 + botPad,
                          ),
                          child: Center(
                            child: ConstrainedBox(
                              constraints: BoxConstraints(
                                maxWidth: isWide ? 760.0 : double.infinity,
                              ),
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.stretch,
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  if (pageTitle.trim().isNotEmpty)
                                    GbMiniAppAvoidanceRegion(
                                      weight: 3.0,
                                      label: 'json_page_title',
                                      child: Padding(
                                        padding: const EdgeInsets.only(bottom: 12, right: 86),
                                        child: Column(
                                          crossAxisAlignment: CrossAxisAlignment.start,
                                          mainAxisSize: MainAxisSize.min,
                                          children: [
                                            Text(
                                              pageTitle,
                                              maxLines: 1,
                                              overflow: TextOverflow.ellipsis,
                                              style: TextStyle(
                                                fontSize: 22,
                                                fontWeight: FontWeight.w800,
                                                letterSpacing: -0.4,
                                                color: t.text,
                                              ),
                                            ),
                                            if (pageSubtitle.isNotEmpty)
                                              Padding(
                                                padding: const EdgeInsets.only(top: 2),
                                                child: Text(
                                                  pageSubtitle,
                                                  maxLines: 1,
                                                  overflow: TextOverflow.ellipsis,
                                                  style: TextStyle(fontSize: 12.5, color: t.text3),
                                                ),
                                              ),
                                          ],
                                        ),
                                      ),
                                    ),
                                  renderedBody,
                                ],
                              ),
                            ),
                          ),
                        );
                        if (page == null || !GrassBagAppleNativeUi.isApplePlatform ||
                            _ctrl.package.schemaVersion < 1 ||
                            _ctrl.package.schemaVersion > kGbUiProtocolVersion) {
                          return compatibility(innerCtx);
                        }
                        final padding = EdgeInsets.fromLTRB(16, innerTopPad + 54, 16, 44 + botPad);
                        if (page.body['type'] == 'schema_form' &&
                            !page.body.containsKey('when') && page.body['schema'] is Map &&
                            page.body.keys.every(const {'type','schema','values','submitActionId'}.contains)) {
                          final data = expr.resolve(page.body, deep: true) as Map;
                          final id = data['submitActionId']?.toString() ?? 'submit';
                          return SchemasteryForm(
                            key: ValueKey((appState.activeHostId, page)), ownsViewport: true,
                            viewportTitle: pageTitle, viewportSubtitle: pageSubtitle, viewportPadding: padding,
                            tier: appState.glassTier,
                            schema: Map<String, dynamic>.from(data['schema'] as Map),
                            initialValues: data['values'] is Map
                                ? Map<String, dynamic>.from(data['values'] as Map) : const {},
                            onSubmit: (values) async {
                              if (!mounted || ref.read(appProvider).activeHostId != appState.activeHostId) {
                                return '主机已变化，请重新打开。';
                              }
                              return _handleAction(
                                GbUiAction(type: 'sdui_action', target: id, payload: values), hostMap);
                            },
                          );
                        }
                        if (GbPageScope.of(innerCtx) == null) return compatibility(innerCtx);
                        final surface = GbDeclarativeSurface.miniApp(
                          onChange: _ctrl.setStateValue,
                          onAction: (loop, action) => unawaited(
                            GbUiNodeRenderer.dispatchResolvedAction(innerCtx, loop, action, (resolved) {
                              if (!mounted || _ctrl.currentPage != page ||
                                  ref.read(appProvider).activeHostId != appState.activeHostId) {
                                return null;
                              }
                              return _handleAction(resolved, hostMap);
                            }),
                          ),
                          copy: (value) {
                            unawaited(Clipboard.setData(ClipboardData(text: value)));
                            ref.read(appProvider.notifier).showToast('已复制 $value', tone: ToastTone.ok);
                          },
                        ).compile(page.body, expression: expr, compact: !isWide, prefix: [
                          if (pageTitle.isNotEmpty)
                            GbElementNode(id: const GbNodeId('page-title'), kind: GbElement.text,
                              props: {'title': pageTitle, 'font': 'title2', 'bold': true}),
                          if (pageSubtitle.isNotEmpty)
                            GbElementNode(id: const GbNodeId('page-subtitle'), kind: GbElement.text,
                              props: {'title': pageSubtitle, 'foregroundStyle': 'secondary'}),
                        ]);
                        return surface == null ? compatibility(innerCtx) : GbSurfaceHost(
                          key: ValueKey((appState.activeHostId, _ctrl.pageStack.length)),
                          owner: page, tree: surface, padding: padding, fallback: compatibility,
                        );
                      },
                    ),
                  ),
                  const GrassBagToastOverlay(bottomOffset: 28),
                ],
              ),
            ),
          ),
        );
      },
    );
  }
}

class _QuickActionTile extends StatelessWidget {
  const _QuickActionTile({
    required this.icon,
    required this.label,
    required this.color,
    required this.onTap,
    this.badgeDot = false,
  });

  final IconData icon;
  final String label;
  final Color color;
  final VoidCallback onTap;
  final bool badgeDot;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    return GrassBagSpringTap(
      haptic: true,
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(vertical: 12, horizontal: 10),
        decoration: BoxDecoration(
          color: t.isDark
              ? Colors.white.withValues(alpha: 0.07)
              : Colors.black.withValues(alpha: 0.045),
          borderRadius: BorderRadius.circular(16),
          border: Border.all(
            color: t.isDark
                ? Colors.white.withValues(alpha: 0.10)
                : Colors.black.withValues(alpha: 0.06),
            width: 0.6,
          ),
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Stack(
              clipBehavior: Clip.none,
              children: [
                Container(
                  width: 34,
                  height: 34,
                  decoration: BoxDecoration(
                    color: color.withValues(alpha: t.isDark ? 0.22 : 0.14),
                    borderRadius: BorderRadius.circular(11),
                  ),
                  child: Icon(icon, size: 17, color: color),
                ),
                if (badgeDot)
                  Positioned(
                    right: -2,
                    top: -2,
                    child: Container(
                      width: 8,
                      height: 8,
                      decoration: BoxDecoration(
                        color: t.err,
                        shape: BoxShape.circle,
                        border: Border.all(color: t.cardSolid, width: 1.2),
                      ),
                    ),
                  ),
              ],
            ),
            const SizedBox(height: 7),
            Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w600,
                color: t.text,
              ),
            ),
          ],
        ),
      ),
    );
  }
}
