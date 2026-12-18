import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';

import 'scripting_modules.dart';
import 'scripting_parser.dart';

class ScriptingRuntimeError implements Exception {
  const ScriptingRuntimeError(this.message);
  final String message;

  @override
  String toString() => message;
}

/// Fatal resource-guard error (step limit / timer cap) that component-level
/// [ErrorBoundary] nodes must never swallow or bypass.
class _ScriptingResourceLimitError extends ScriptingRuntimeError {
  const _ScriptingResourceLimitError(super.message);
}

/// Live console log record emitted by `console.log/info/warn/error/debug` inside a Mini-App.
class ScriptingConsoleEntry {
  const ScriptingConsoleEntry({
    required this.level,
    required this.message,
    required this.timestampMs,
  });

  /// `log` | `info` | `warn` | `error` | `debug`
  final String level;
  final String message;
  final int timestampMs;
}

/// Immutable virtual UI node produced by JSX/TSX evaluation.
class ScriptingVNode {
  const ScriptingVNode({
    required this.tag,
    this.componentFn,
    this.props = const <String, Object?>{},
    this.children = const <Object?>[],
    this.key,
    this.isFragment = false,
  });

  final String tag;
  final ScriptingCallable? componentFn;
  final Map<String, Object?> props;
  final List<Object?> children;
  final Object? key;
  final bool isFragment;

  /// The native lowering and compatibility renderer enforce the same trial boundary.
  bool get previewSafe => isFragment || const {
      'Navigation', 'NavigationStack', 'NavigationView', 'ScrollView',
      'VStack', 'HStack', 'ZStack', 'LazyVStack', 'LazyHStack', 'Group',
      'Text', 'Button', 'Divider', 'Spacer', 'Toggle', 'Slider', 'ProgressView',
      'List', 'Form', 'Section', 'TextField', 'TextEditor', 'Label', 'Picker',
      'Stepper', 'Gauge', 'LabeledContent', 'RoundedRectangle', 'Rectangle', 'Circle',
    }.contains(tag);
}

/// Boxed JS Promise preventing Dart's `async` function return-unwrapping from implicitly
/// awaiting non-`await`ed calls (such as `Navigation.present(<App />)` without `await`).
class ScriptingPromise {
  ScriptingPromise(this.future) {
    // Prevent Dart's Zone from crashing on eagerly rejected promises (e.g.
    // `Promise.allSettled([Promise.reject("x")])`) before JS awaits or chains `.catch()`.
    future.ignore();
  }
  final Future<Object?> future;
}

/// Callable function abstraction shared by user JS/TSX closures and native/host APIs.
abstract class ScriptingCallable {
  Object? callSync(List<Object?> args, {Object? thisObj});
  Future<Object?> callAsync(List<Object?> args, {Object? thisObj});
}

class ScriptingHostFunction extends ScriptingCallable {
  ScriptingHostFunction(this._syncFn, [this._asyncFn, this._thisSyncFn]);

  final Object? Function(List<Object?> args)? _syncFn;
  final Future<Object?> Function(List<Object?> args)? _asyncFn;
  final Object? Function(Object? thisObj, List<Object?> args)? _thisSyncFn;

  factory ScriptingHostFunction.sync(Object? Function(List<Object?> args) fn) =>
      ScriptingHostFunction(fn);

  factory ScriptingHostFunction.withThis(
    Object? Function(Object? thisObj, List<Object?> args) fn,
  ) =>
      ScriptingHostFunction(null, null, fn);

  factory ScriptingHostFunction.async(Future<Object?> Function(List<Object?> args) fn) =>
      ScriptingHostFunction(null, fn);

  @override
  Object? callSync(List<Object?> args, {Object? thisObj}) {
    final thisSyncFn = _thisSyncFn;
    if (thisSyncFn != null) {
      final res = thisSyncFn(thisObj, args);
      return res is Future ? ScriptingPromise(res) : res;
    }
    final syncFn = _syncFn;
    if (syncFn != null) {
      final res = syncFn(args);
      return res is Future ? ScriptingPromise(res) : res;
    }
    final asyncFn = _asyncFn;
    if (asyncFn != null) return ScriptingPromise(asyncFn(args));
    return null;
  }

  @override
  Future<Object?> callAsync(List<Object?> args, {Object? thisObj}) async {
    final thisSyncFn = _thisSyncFn;
    if (thisSyncFn != null) {
      final res = thisSyncFn(thisObj, args);
      if (res is ScriptingPromise) return await res.future;
      return res is Future ? await res : res;
    }
    final asyncFn = _asyncFn;
    if (asyncFn != null) {
      final res = await asyncFn(args);
      return res is ScriptingPromise ? await res.future : res;
    }
    final syncFn = _syncFn;
    if (syncFn != null) {
      final res = syncFn(args);
      if (res is ScriptingPromise) return await res.future;
      return res is Future ? await res : res;
    }
    return null;
  }
}

class _ScUserFunction extends ScriptingCallable {
  _ScUserFunction({
    required this.engine,
    required this.closureEnv,
    required this.params,
    required this.body,
    required this.isAsync,
    this.name,
    this.superClass,
  });

  final ScriptingEngine engine;
  final _JsEnv closureEnv;
  final List<ScFuncParam> params;
  final ScNode body;
  final bool isAsync;
  final String? name;
  final _ScClassDef? superClass;

  @override
  Object? callSync(List<Object?> args, {Object? thisObj}) {
    if (isAsync) {
      return ScriptingPromise(callAsync(args, thisObj: thisObj));
    }
    return engine._invokeUserSync(this, args, thisObj: thisObj);
  }

  @override
  Future<Object?> callAsync(List<Object?> args, {Object? thisObj}) {
    return engine._invokeUserAsync(this, args, thisObj: thisObj);
  }
}

/// Runtime representation of an ES6 `class` declaration with inheritance, getters/setters, and statics.
class _ScClassDef {
  _ScClassDef({
    required this.name,
    required this.closureEnv,
    this.superClass,
    this.ctor,
    required this.instanceFields,
    required this.methods,
    required this.getters,
    required this.setters,
  });

  final String name;
  final _JsEnv closureEnv;
  final _ScClassDef? superClass;
  final _ScUserFunction? ctor;
  final List<ScClassField> instanceFields;
  final Map<String, _ScUserFunction> methods;
  final Map<String, _ScUserFunction> getters;
  final Map<String, _ScUserFunction> setters;

  bool isSubclassOf(_ScClassDef target) {
    _ScClassDef? cur = this;
    while (cur != null) {
      if (identical(cur, target)) return true;
      cur = cur.superClass;
    }
    return false;
  }

  _ScUserFunction? lookupMethod(String key) {
    _ScClassDef? cur = this;
    while (cur != null) {
      final m = cur.methods[key];
      if (m != null) return m;
      cur = cur.superClass;
    }
    return null;
  }

  _ScUserFunction? lookupGetter(String key) {
    _ScClassDef? cur = this;
    while (cur != null) {
      final g = cur.getters[key];
      if (g != null) return g;
      cur = cur.superClass;
    }
    return null;
  }

  _ScUserFunction? lookupSetter(String key) {
    _ScClassDef? cur = this;
    while (cur != null) {
      final s = cur.setters[key];
      if (s != null) return s;
      cur = cur.superClass;
    }
    return null;
  }
}

/// JS-compatible RegExp wrapper preserving flags (`g`, `i`, `m`, `s`) alongside Dart's [RegExp].
class _ScRegExp {
  _ScRegExp(this.source, this.flags)
      : regex = RegExp(
          source,
          caseSensitive: !flags.contains('i'),
          multiLine: flags.contains('m'),
          dotAll: flags.contains('s'),
        );

  final String source;
  final String flags;
  final RegExp regex;

  bool get global => flags.contains('g');
  bool get ignoreCase => flags.contains('i');
  bool get multiline => flags.contains('m');

  @override
  String toString() => '/$source/$flags';
}

/// Sentinel exceptions for control flow inside statement evaluation.
class _ReturnSignal {
  const _ReturnSignal(this.value);
  final Object? value;
}

class _BreakSignal {
  const _BreakSignal([this.label]);
  final String? label;
}

class _ContinueSignal {
  const _ContinueSignal([this.label]);
  final String? label;
}

class _JsThrown {
  const _JsThrown(this.value);
  final Object? value;
}

class _JsEnv {
  _JsEnv([this.parent]);

  final _JsEnv? parent;
  final Map<String, Object?> values = <String, Object?>{};
  final Set<String> constNames = <String>{};

  void define(String name, Object? value, {bool isConst = false}) {
    values[name] = value;
    if (isConst) constNames.add(name);
  }

  bool hasLocal(String name) => values.containsKey(name);

  Object? get(String name) {
    _JsEnv? cur = this;
    while (cur != null) {
      if (cur.values.containsKey(name)) return cur.values[name];
      cur = cur.parent;
    }
    return null;
  }

  void set(String name, Object? value) {
    _JsEnv? cur = this;
    while (cur != null) {
      if (cur.values.containsKey(name)) {
        cur.values[name] = value;
        return;
      }
      cur = cur.parent;
    }
    values[name] = value;
  }
}

/// Scripting-compatible `Observable<T>` (`.value`, `.setValue(...)`, `.subscribe(...)`, `.unsubscribe(...)`, `.dispose()`).
class ScriptingObservable {
  ScriptingObservable(this._value, this._onNotify);

  Object? _value;
  final VoidCallback _onNotify;
  final List<ScriptingCallable> _listeners = <ScriptingCallable>[];
  bool _disposed = false;

  Object? get value => _value;

  void setValue(Object? nextOrUpdater) {
    if (_disposed) return;
    final next = nextOrUpdater is ScriptingCallable
        ? nextOrUpdater.callSync([_value])
        : nextOrUpdater;
    if (_value == next && next is! List && next is! Map) return;
    _value = next;
    for (final fn in List<ScriptingCallable>.of(_listeners)) {
      fn.callSync([next]);
    }
    _onNotify();
  }

  ScriptingHostFunction subscribe(ScriptingCallable listener) {
    if (!_disposed && !_listeners.contains(listener)) {
      _listeners.add(listener);
    }
    return ScriptingHostFunction.sync((_) {
      _listeners.remove(listener);
      return null;
    });
  }

  void unsubscribe(ScriptingCallable listener) {
    _listeners.remove(listener);
  }

  void dispose() {
    _disposed = true;
    _listeners.clear();
  }

  Map<String, Object?> toJsObject() => <String, Object?>{
        '__gb_observable__': this,
        'value': _value,
        'setValue': ScriptingHostFunction.sync((args) {
          setValue(args.isNotEmpty ? args.first : null);
          return null;
        }),
        'subscribe': ScriptingHostFunction.sync((args) {
          if (args.isNotEmpty && args.first is ScriptingCallable) {
            return subscribe(args.first as ScriptingCallable);
          }
          return ScriptingHostFunction.sync((_) => null);
        }),
        'unsubscribe': ScriptingHostFunction.sync((args) {
          if (args.isNotEmpty && args.first is ScriptingCallable) {
            unsubscribe(args.first as ScriptingCallable);
          }
          return null;
        }),
        'dispose': ScriptingHostFunction.sync((_) {
          dispose();
          return null;
        }),
      };
}

class _ScMemoComponent extends ScriptingCallable {
  _ScMemoComponent({
    required this.render,
    this.areEqual,
  });

  final ScriptingCallable render;
  final ScriptingCallable? areEqual;

  @override
  Object? callSync(List<Object?> args, {Object? thisObj}) =>
      render.callSync(args, thisObj: thisObj);

  @override
  Future<Object?> callAsync(List<Object?> args, {Object? thisObj}) =>
      render.callAsync(args, thisObj: thisObj);
}

class _MemoDeps {
  bool readTheme = false;
  Map<String, Object?>? themeSnapshot;
  bool readReducedMotion = false;
  bool? reducedMotion;
  bool readColorScheme = false;
  String? colorScheme;
  final Map<Object, Object?> contexts = <Object, Object?>{};
}

class _MemoDepFrame {
  _MemoDepFrame({
    required this.entryThemeSnapshot,
    required this.entryReducedMotion,
    required this.entryColorScheme,
    required this.entryContextDepth,
  });

  final Map<String, Object?> entryThemeSnapshot;
  final bool entryReducedMotion;
  final String entryColorScheme;
  final int entryContextDepth;
  final _MemoDeps deps = _MemoDeps();
}

class _HookSlot {
  _HookSlot(this.slotKey);

  final String slotKey;
  final List<Object?> hooks = <Object?>[];
  final Map<int, ScriptingHostFunction> hookSetters = <int, ScriptingHostFunction>{};
  final Map<int, ScriptingCallable?> hookReducers = <int, ScriptingCallable?>{};
  final Map<int, List<Object?>?> effectDeps = <int, List<Object?>?>{};
  final Map<int, ScriptingCallable?> effectCleanups = <int, ScriptingCallable?>{};

  // Memoization cache for `memo(Component, areEqual?)`
  bool hasMemoCache = false;
  ScriptingCallable? memoTarget;
  ScriptingCallable? memoAreEqual;
  Map<String, Object?>? memoProps;
  ScriptingVNode? memoResult;
  Set<String> memoSubtreePaths = <String>{};
  _MemoDeps? memoDeps;
}

class _PendingEffect {
  const _PendingEffect({
    required this.slot,
    required this.index,
    required this.callback,
    required this.deps,
  });

  final _HookSlot slot;
  final int index;
  final ScriptingCallable callback;
  final List<Object?>? deps;
}

class _PresentedEntry {
  _PresentedEntry({
    required this.element,
    required this.completer,
    this.title,
    this.asSheet = false,
  });

  final ScriptingVNode element;
  final Completer<Object?> completer;
  final String? title;
  final bool asSheet;
}

/// Complete iOS Scripting-compatible TSX / JSX / TS / JS Runtime Engine.
class ScriptingEngine extends ChangeNotifier {
  ScriptingEngine({
    required this.files,
    required this.entryFile,
    required Map<String, Object?> Function(ScriptingEngine engine) hostBindingsBuilder,
    this.colorSchemeProvider,
    this.themeSnapshotProvider,
    this.reducedMotionProvider,
    this.onExitRequested,
    this.restrictedPreview = false,
    this.isolationLabel = '试用中已隔离',
    String? packageId,
    String? sandboxRoot,
  })  : _hostBindingsBuilder = hostBindingsBuilder,
        _packageId = packageId,
        _sandboxRoot = sandboxRoot;

  final Map<String, String> files;
  final String entryFile;
  final Map<String, Object?> Function(ScriptingEngine engine) _hostBindingsBuilder;
  final String Function()? colorSchemeProvider;
  final Map<String, dynamic> Function()? themeSnapshotProvider;
  final bool Function()? reducedMotionProvider;
  final VoidCallback? onExitRequested;

  final String isolationLabel;

  /// In a trial or offline shortcut, do not open URLs or load remote
  /// images or access platform UI, even when script bindings are isolated.
  final bool restrictedPreview;

  String? _packageId;
  String? _sandboxRoot;

  /// Host-bound package ID (immutable from JS), used by native renderers for permission checks.
  String? get packageId => _packageId;

  /// Host-bound sandbox root directory (immutable from JS), used by native renderers for file reads.
  String? get sandboxRoot => _sandboxRoot;

  /// Called by the Dart host bridge when attaching bindings so scripts cannot spoof `Script.directory`.
  void configureHostSandbox({
    required String packageId,
    required String sandboxRoot,
  }) {
    _packageId = packageId;
    _sandboxRoot = sandboxRoot;
  }

  static const int _maxSteps = 500000;
  static const int maxActiveTimers = 256;
  int _steps = 0;
  int _lastRenderSteps = 0;
  Map<String, Object?>? _cachedScriptingExports;
  bool _disposed = false;
  bool _renderScheduled = false;
  bool _exited = false;
  bool _widgetMode = false;
  String? _lastError;

  final List<ScriptingConsoleEntry> _console = <ScriptingConsoleEntry>[];
  final Map<String, Map<String, Object?>> _moduleCache = <String, Map<String, Object?>>{};
  final Map<String, _HookSlot> _hookSlots = <String, _HookSlot>{};
  final Set<String> _mountedPathsLastRender = <String>{};
  final Set<String> _dirtySlotKeys = <String>{};
  final List<_PendingEffect> _pendingEffects = <_PendingEffect>[];
  final Map<int, Timer> _timers = <int, Timer>{};
  int _nextTimerId = 1;

  @visibleForTesting
  int get activeTimerCount => _timers.length;

  @visibleForTesting
  int get lastRenderSteps => _lastRenderSteps;

  void _markSlotDirty(String slotKey) {
    _dirtySlotKeys.add(slotKey);
  }

  void _ensureTimerCapacity() {
    if (_timers.length >= maxActiveTimers) {
      throw const _ScriptingResourceLimitError(
        '活跃定时器数量已达到安全上限 ($maxActiveTimers)，请先调用 clearTimeout / clearInterval 释放',
      );
    }
  }

  // Root UI element (either from `export default`, `Navigation.present`, or `Widget.present`)
  ScriptingVNode? _rootElement;
  final List<_PresentedEntry> _presentedStack = <_PresentedEntry>[];
  final List<Map<Object, Object?>> _contextStack = <Map<Object, Object?>>[];
  final List<Map<String, Object?>> _themeStack = <Map<String, Object?>>[];
  final List<_MemoDepFrame> _memoDepStack = <_MemoDepFrame>[];
  Map<String, Object?>? _renderRootThemeSnapshot;
  bool? _renderRootReducedMotion;

  // Active component hook cursor during render pass
  _HookSlot? _activeHookSlot;
  int _activeHookIndex = 0;

  late final _JsEnv _globalEnv = _buildGlobalEnv();

  /// Names only, for offline tooling. A binding can be a compatibility stub.
  Set<String> get registeredExportNames => Set.unmodifiable(_scriptingExports().keys);

  bool get disposed => _disposed;
  bool get exited => _exited;
  bool get isWidgetMode => _widgetMode;
  String? get lastError => _lastError;
  List<ScriptingConsoleEntry> get consoleEntries => List<ScriptingConsoleEntry>.unmodifiable(_console);
  bool get hasPresentedModal => _presentedStack.isNotEmpty;
  int get presentedDepth => _presentedStack.length;

  /// Current active root VNode (top of presented stack if any, else default root).
  ScriptingVNode? get activeVNode =>
      _presentedStack.isNotEmpty ? _presentedStack.last.element : _rootElement;

  bool get activeIsSheet =>
      _presentedStack.isNotEmpty ? _presentedStack.last.asSheet : false;

  // Validation must see failed assertions even when a test clears the UI
  // console or its bounded buffer rolls over. Never retain extra log text.
  int _consoleErrorCount = 0;
  int get consoleErrorCount => _consoleErrorCount;

  void logConsole(String level, List<Object?> args) {
    if (level == 'error') _consoleErrorCount++;
    final msg = args.map(_formatJsValue).join(' ');
    _console.add(
      ScriptingConsoleEntry(
        level: level,
        message: msg,
        timestampMs: DateTime.now().millisecondsSinceEpoch,
      ),
    );
    if (_console.length > 300) {
      _console.removeRange(0, _console.length - 300);
    }
    _scheduleNotify();
  }

  void clearConsole() {
    _console.clear();
    _scheduleNotify();
  }

  void _scheduleNotify() {
    if (_disposed || _renderScheduled) return;
    _renderScheduled = true;
    scheduleMicrotask(() {
      _renderScheduled = false;
      if (!_disposed) {
        notifyListeners();
      }
    });
  }

  /// Presents a JSX view (Scripting `Navigation.present(<View />)`).
  Future<Object?> presentElement(
    ScriptingVNode element, {
    String? title,
    bool asSheet = false,
  }) {
    final completer = Completer<Object?>();
    if (_rootElement == null && !asSheet) {
      _rootElement = element;
      _scheduleNotify();
      // For the primary root `Navigation.present(<App />)`, keep promise pending until dismissed or exit.
      _presentedStack.add(_PresentedEntry(element: element, completer: completer, title: title));
    } else {
      _presentedStack.add(
        _PresentedEntry(element: element, completer: completer, title: title, asSheet: asSheet),
      );
      _scheduleNotify();
    }
    return completer.future;
  }

  /// Presents a Scripting Home Screen Widget preview (`Widget.present(<VStack />)`).
  void presentWidget(ScriptingVNode element) {
    _widgetMode = true;
    _rootElement = element;
    _scheduleNotify();
  }

  /// Dismisses the top-most presented view (`Navigation.dismiss()` / `useDismiss()`).
  bool dismissPresented([Object? result]) {
    if (_presentedStack.length > 1) {
      final top = _presentedStack.removeLast();
      if (!top.completer.isCompleted) top.completer.complete(result);
      _scheduleNotify();
      return true;
    }
    if (_presentedStack.length == 1 && _rootElement != _presentedStack.first.element) {
      final top = _presentedStack.removeLast();
      if (!top.completer.isCompleted) top.completer.complete(result);
      _scheduleNotify();
      return true;
    }
    if (_presentedStack.isNotEmpty) {
      final top = _presentedStack.removeLast();
      if (!top.completer.isCompleted) top.completer.complete(result);
      _scheduleNotify();
      return false;
    }
    return false;
  }

  void requestExit([Object? value]) {
    _exited = true;
    while (_presentedStack.isNotEmpty) {
      final top = _presentedStack.removeLast();
      if (!top.completer.isCompleted) top.completer.complete(value);
    }
    onExitRequested?.call();
    _scheduleNotify();
  }

  /// Triggers an explicit re-render (e.g. `Widget.reloadAll()`).
  void triggerRerender() {
    _scheduleNotify();
  }

  /// Parses & boots the entrypoint TSX/JS module and resolves the initial UI tree.
  Future<void> start() async {
    _steps = 0;
    _lastError = null;
    _exited = false;
    _widgetMode = false;
    _rootElement = null;
    _presentedStack.clear();
    _moduleCache.clear();
    _dirtySlotKeys.clear();
    _themeStack.clear();
    _memoDepStack.clear();
    _renderRootThemeSnapshot = null;
    _renderRootReducedMotion = null;
    _cachedScriptingExports = null;
    try {
      final exports = await _loadModuleAsync(entryFile);
      if (_disposed) return;
      if (_rootElement == null && _presentedStack.isEmpty) {
        final def = exports['default'] ??
            exports['App'] ??
            exports['MainView'] ??
            exports['View'] ??
            exports['Home'];
        if (def is ScriptingVNode) {
          _rootElement = def;
        } else if (def is ScriptingCallable) {
          _rootElement = ScriptingVNode(tag: 'DefaultApp', componentFn: def);
        }
      }
      if (!_disposed) notifyListeners();
    } catch (e) {
      _lastError = e is _JsThrown ? _formatJsValue(e.value) : e.toString();
      logConsole('error', [_lastError]);
      if (!_disposed) notifyListeners();
    }
  }

  /// Evaluates [modulePath] (defaulting to [entryFile]) without mutating UI presentation
  /// state and returns its exported symbol map (used by headless Skills & automated tests).
  Future<Map<String, Object?>> loadModuleExports([String? modulePath]) async {
    _steps = 0;
    final target = (modulePath != null && modulePath.trim().isNotEmpty)
        ? modulePath.trim()
        : entryFile;
    return _loadModuleAsync(target);
  }

  /// Invokes an exported JS/TS function [exportName] from [modulePath] (or `default` object
  /// property) with [args], awaiting returned Promises cleanly.
  Future<Object?> callExport(
    String exportName, {
    String? modulePath,
    List<Object?> args = const [],
  }) async {
    final exports = await loadModuleExports(modulePath);
    Object? target = exports[exportName];
    if (target == null && exports['default'] is Map) {
      target = (exports['default'] as Map)[exportName];
    }
    if (target == null && exportName == 'default') {
      target = exports['default'];
    }
    if (target is! ScriptingCallable) {
      throw StateError('未在 ${modulePath ?? entryFile} 中找到可调用的导出函数 "$exportName"');
    }
    _steps = 0;
    final res = await target.callAsync(args);
    return res is ScriptingPromise ? await res.future : res;
  }

  /// Expands the active root VNode tree into resolved host UI primitives, running hooks & effects.
  ScriptingVNode? renderResolvedTree() {
    final active = activeVNode;
    if (active == null) return null;
    _steps = 0;
    final seenPaths = <String>{};
    _pendingEffects.clear();
    _themeStack.clear();
    _memoDepStack.clear();
    _renderRootReducedMotion = reducedMotionProvider?.call();
    _renderRootThemeSnapshot = _resolveRootThemeSnapshot();
    try {
      final expanded = _expandVNode(active, 'root', seenPaths);
      _lastRenderSteps = _steps;
      _dirtySlotKeys.clear();
      // Cleanup unmounted component hooks
      final unmounted = _mountedPathsLastRender.difference(seenPaths);
      for (final path in unmounted) {
        final slot = _hookSlots.remove(path);
        if (slot != null) {
          for (final cleanup in slot.effectCleanups.values) {
            try {
              cleanup?.callSync(const []);
            } catch (_) {}
          }
        }
      }
      _mountedPathsLastRender
        ..clear()
        ..addAll(seenPaths);

      // Schedule post-render useEffect hooks
      if (_pendingEffects.isNotEmpty) {
        final batch = List<_PendingEffect>.of(_pendingEffects);
        _pendingEffects.clear();
        scheduleMicrotask(() {
          if (_disposed) return;
          void reportError(Object error) {
            if (_disposed) return;
            final message =
                error is _JsThrown ? _formatJsValue(error.value) : error.toString();
            logConsole('error', ['useEffect error:', message]);
          }

          for (final eff in batch) {
            final prevCleanup = eff.slot.effectCleanups[eff.index];
            if (prevCleanup != null) {
              try {
                prevCleanup.callSync(const []);
              } catch (_) {}
              eff.slot.effectCleanups[eff.index] = null;
            }
            try {
              final ret = eff.callback.callSync(const []);
              if (ret is ScriptingCallable) {
                eff.slot.effectCleanups[eff.index] = ret;
              } else if (ret is ScriptingPromise) {
                ret.future.catchError((Object err) {
                  reportError(err);
                  return null;
                });
              } else if (ret is Future) {
                ret.catchError((Object err) {
                  reportError(err);
                  return null;
                });
              }
            } catch (e) {
              reportError(e);
            }
          }
        });
      }
      return expanded;
    } catch (e) {
      _lastRenderSteps = _steps;
      _lastError = e is _JsThrown ? _formatJsValue(e.value) : e.toString();
      logConsole('error', ['渲染错误:', _lastError]);
      return null;
    } finally {
      _themeStack.clear();
      _memoDepStack.clear();
      _renderRootThemeSnapshot = null;
      _renderRootReducedMotion = null;
    }
  }

  /// Safely invokes a JS/TSX event callback (`action`, `onChanged`, `onTapGesture`, etc.).
  Future<Object?> invokeCallback(Object? fn, [List<Object?> args = const []]) async {
    if (fn is! ScriptingCallable || _disposed) return null;
    _steps = 0;
    try {
      final res = await fn.callAsync(args);
      return res is ScriptingPromise ? await res.future : res;
    } catch (e) {
      final msg = e is _JsThrown ? _formatJsValue(e.value) : e.toString();
      _lastError = msg;
      logConsole('error', ['回调执行错误:', msg]);
      _scheduleNotify();
      return null;
    }
  }

  ScriptingVNode? _expandVNode(ScriptingVNode node, String path, Set<String> seenPaths) {
    _tickStep();
    // Component-level ErrorBoundary (`<ErrorBoundary fallback={...} onError={...}>`)
    if (node.props['__gb_error_boundary__'] == true ||
        (node.componentFn == null && node.tag == 'ErrorBoundary')) {
      return _expandErrorBoundary(node, path, seenPaths);
    }

    // Theme context provider (`<ThemeProvider value={...} preset="..." accentColor="..." theme={...}>`)
    if (node.props['__gb_theme_provider__'] == true ||
        (node.componentFn == null && node.tag == 'ThemeProvider')) {
      return _expandThemeProvider(node, path, seenPaths);
    }

    // Context Provider support (`<MyCtx.Provider value={...}>`)
    if (node.props.containsKey('__gb_context_obj__') && node.tag.endsWith('.Provider')) {
      final ctxObj = node.props['__gb_context_obj__']!;
      _contextStack.add(<Object, Object?>{ctxObj: node.props['value']});
      try {
        final expandedChildren = _expandChildren(node.children, path, seenPaths);
        return ScriptingVNode(tag: '', isFragment: true, children: expandedChildren);
      } finally {
        _contextStack.removeLast();
      }
    }

    if (node.componentFn != null) {
      final slotKey = '$path/${node.tag}#${node.key ?? ''}';
      final slot = _hookSlots.putIfAbsent(slotKey, () => _HookSlot(slotKey));
      final callProps = <String, Object?>{
        ...node.props,
        if (node.children.isNotEmpty)
          'children': node.children.length == 1 ? node.children.first : node.children,
      };
      final fn = node.componentFn!;
      if (fn is _ScMemoComponent) {
        return _expandMemoComponent(
          memoComp: fn,
          slot: slot,
          slotKey: slotKey,
          callProps: callProps,
          seenPaths: seenPaths,
        );
      }
      seenPaths.add(slotKey);
      final prevSlot = _activeHookSlot;
      final prevIdx = _activeHookIndex;
      _activeHookSlot = slot;
      _activeHookIndex = 0;
      try {
        final result = fn.callSync([callProps]);
        if (result == null || result is bool) return null;
        if (result is ScriptingVNode) {
          return _expandVNode(result, slotKey, seenPaths);
        }
        if (result is List) {
          final flat = _expandChildren(result, slotKey, seenPaths);
          return ScriptingVNode(tag: '', isFragment: true, children: flat);
        }
        return ScriptingVNode(tag: 'Text', children: [result.toString()]);
      } finally {
        _activeHookSlot = prevSlot;
        _activeHookIndex = prevIdx;
      }
    }

    // Expand VNode props that hold JSX elements (e.g. `header={<Text>...</Text>}`, `toolbar={...}`, `label={...}`)
    // CRITICAL SwiftUI semantics: do NOT eagerly expand modal/destination `content`/`element` when `isPresented` is false!
    final expandedProps = <String, Object?>{};
    for (final entry in node.props.entries) {
      final v = entry.value;
      if (v is ScriptingVNode) {
        expandedProps[entry.key] = _expandVNode(v, '$path.prop.${entry.key}', seenPaths);
      } else if (v is Map &&
          (v.containsKey('content') || v.containsKey('element')) &&
          v.containsKey('isPresented') &&
          !_isTruthy(v['isPresented'])) {
        final copy = Map<String, Object?>.from(v);
        copy['content'] = null;
        copy['element'] = null;
        expandedProps[entry.key] = copy;
      } else if (v is Map && v.containsKey('content') && v['content'] is ScriptingVNode) {
        final copy = Map<String, Object?>.from(v);
        copy['content'] = _expandVNode(
          v['content'] as ScriptingVNode,
          '$path.prop.${entry.key}.content',
          seenPaths,
        );
        expandedProps[entry.key] = copy;
      } else if (v is Map && v.containsKey('element') && v['element'] is ScriptingVNode) {
        final copy = Map<String, Object?>.from(v);
        copy['element'] = _expandVNode(
          v['element'] as ScriptingVNode,
          '$path.prop.${entry.key}.element',
          seenPaths,
        );
        expandedProps[entry.key] = copy;
      } else if (v is Map &&
          entry.key == 'toolbar' &&
          v.values.any((e) => e is ScriptingVNode || (e is List && e.any((x) => x is ScriptingVNode)))) {
        final copy = <String, Object?>{};
        v.forEach((tk, tv) {
          if (tv is ScriptingVNode) {
            copy[tk.toString()] = _expandVNode(tv, '$path.prop.toolbar.$tk', seenPaths);
          } else if (tv is List && tv.any((x) => x is ScriptingVNode)) {
            copy[tk.toString()] = _expandChildren(tv, '$path.prop.toolbar.$tk', seenPaths);
          } else {
            copy[tk.toString()] = tv;
          }
        });
        expandedProps[entry.key] = copy;
      } else if (v is List && v.any((e) => e is ScriptingVNode)) {
        expandedProps[entry.key] = _expandChildren(v, '$path.prop.${entry.key}', seenPaths);
      } else {
        expandedProps[entry.key] = v;
      }
    }

    final expandedChildren = _expandChildren(node.children, path, seenPaths);
    return ScriptingVNode(
      tag: node.tag,
      props: expandedProps,
      children: expandedChildren,
      key: node.key,
      isFragment: node.isFragment,
    );
  }

  List<Object?> _expandChildren(List<Object?> raw, String parentPath, Set<String> seenPaths) {
    final out = <Object?>[];
    var idx = 0;
    for (final item in raw) {
      if (item == null || item is bool) {
        idx++;
        continue;
      }
      if (item is List) {
        out.addAll(_expandChildren(item, '$parentPath[$idx]', seenPaths));
      } else if (item is ScriptingVNode) {
        final expanded = _expandVNode(item, '$parentPath[$idx]', seenPaths);
        if (expanded != null) {
          if (expanded.isFragment) {
            out.addAll(expanded.children);
          } else {
            out.add(expanded);
          }
        }
      } else {
        out.add(item);
      }
      idx++;
    }
    return out;
  }

  // -------------------------------------------------------------------------
  // React / Scripting Hooks Implementation
  // -------------------------------------------------------------------------

  Object? _hookUseState(List<Object?> args) {
    final slot = _activeHookSlot;
    if (slot == null) {
      throw const ScriptingRuntimeError('useState 必须在组件渲染函数内调用');
    }
    final idx = _activeHookIndex++;
    if (idx >= slot.hooks.length) {
      while (slot.hooks.length < idx) {
        slot.hooks.add(null);
      }
      final rawInit = args.isNotEmpty ? args.first : null;
      final initVal = rawInit is ScriptingCallable ? rawInit.callSync(const []) : rawInit;
      slot.hooks.add(initVal);
    }
    final setter = slot.hookSetters.putIfAbsent(
      idx,
      () => ScriptingHostFunction.sync((sArgs) {
        final arg = sArgs.isNotEmpty ? sArgs.first : null;
        final prev = slot.hooks[idx];
        final next = arg is ScriptingCallable ? arg.callSync([prev]) : arg;
        if (prev != next || next is List || next is Map) {
          slot.hooks[idx] = next;
          _markSlotDirty(slot.slotKey);
          _scheduleNotify();
        }
        return null;
      }),
    );
    return <Object?>[slot.hooks[idx], setter];
  }

  Object? _hookUseObservable(List<Object?> args) {
    final slot = _activeHookSlot;
    if (slot == null) {
      final initVal = args.isNotEmpty ? args.first : null;
      return ScriptingObservable(initVal, _scheduleNotify).toJsObject();
    }
    final idx = _activeHookIndex++;
    if (idx >= slot.hooks.length || slot.hooks[idx] is! ScriptingObservable) {
      while (slot.hooks.length <= idx) {
        slot.hooks.add(null);
      }
      final rawInit = args.isNotEmpty ? args.first : null;
      final initVal = rawInit is ScriptingCallable ? rawInit.callSync(const []) : rawInit;
      slot.hooks[idx] = ScriptingObservable(initVal, () {
        _markSlotDirty(slot.slotKey);
        _scheduleNotify();
      });
    }
    final obs = slot.hooks[idx] as ScriptingObservable;
    return obs.toJsObject();
  }

  Object? _hookUseRef(List<Object?> args) {
    final slot = _activeHookSlot;
    if (slot == null) return <String, Object?>{'current': args.isNotEmpty ? args.first : null};
    final idx = _activeHookIndex++;
    if (idx >= slot.hooks.length || slot.hooks[idx] is! Map<String, Object?>) {
      while (slot.hooks.length <= idx) {
        slot.hooks.add(null);
      }
      slot.hooks[idx] = <String, Object?>{'current': args.isNotEmpty ? args.first : null};
    }
    return slot.hooks[idx];
  }

  Object? _hookUseMemo(List<Object?> args) {
    final factory = args.isNotEmpty ? args[0] : null;
    final deps = args.length > 1 && args[1] is List ? List<Object?>.from(args[1] as List) : null;
    final slot = _activeHookSlot;
    if (slot == null) {
      return factory is ScriptingCallable ? factory.callSync(const []) : null;
    }
    final idx = _activeHookIndex++;
    if (idx >= slot.hooks.length || slot.hooks[idx] is! Map<String, Object?>) {
      while (slot.hooks.length <= idx) {
        slot.hooks.add(null);
      }
      final val = factory is ScriptingCallable ? factory.callSync(const []) : null;
      slot.hooks[idx] = <String, Object?>{'value': val, 'deps': deps};
      return val;
    }
    final rec = slot.hooks[idx] as Map<String, Object?>;
    final prevDeps = rec['deps'] as List<Object?>?;
    if (!_depsEqual(prevDeps, deps)) {
      final val = factory is ScriptingCallable ? factory.callSync(const []) : null;
      rec['value'] = val;
      rec['deps'] = deps;
    }
    return rec['value'];
  }

  Object? _hookUseCallback(List<Object?> args) {
    final fn = args.isNotEmpty ? args[0] : null;
    final deps = args.length > 1 && args[1] is List ? List<Object?>.from(args[1] as List) : null;
    return _hookUseMemo([ScriptingHostFunction.sync((_) => fn), deps]);
  }

  Object? _hookUseReducer(List<Object?> args) {
    final reducer = args.isNotEmpty ? args[0] as ScriptingCallable? : null;
    final initArg = args.length > 1 ? args[1] : null;
    final slot = _activeHookSlot;
    if (slot == null) return <Object?>[initArg, ScriptingHostFunction.sync((_) => null)];
    final idx = _activeHookIndex++;
    if (idx >= slot.hooks.length) {
      while (slot.hooks.length < idx) {
        slot.hooks.add(null);
      }
      slot.hooks.add(initArg);
    }
    slot.hookReducers[idx] = reducer;
    final dispatch = slot.hookSetters.putIfAbsent(
      idx,
      () => ScriptingHostFunction.sync((dArgs) {
        final activeReducer = slot.hookReducers[idx];
        if (activeReducer == null) return null;
        final action = dArgs.isNotEmpty ? dArgs.first : null;
        final prev = slot.hooks[idx];
        final next = activeReducer.callSync([prev, action]);
        if (prev != next || next is List || next is Map) {
          slot.hooks[idx] = next;
          _markSlotDirty(slot.slotKey);
          _scheduleNotify();
        }
        return null;
      }),
    );
    return <Object?>[slot.hooks[idx], dispatch];
  }

  Object? _hookUseEffect(List<Object?> args) {
    final cb = args.isNotEmpty ? args[0] as ScriptingCallable? : null;
    final deps = args.length > 1 && args[1] is List ? List<Object?>.from(args[1] as List) : null;
    final slot = _activeHookSlot;
    if (slot == null || cb == null) return null;
    final idx = _activeHookIndex++;
    while (slot.hooks.length <= idx) {
      slot.hooks.add(null);
    }
    final hasPrev = slot.effectDeps.containsKey(idx);
    final prevDeps = slot.effectDeps[idx];
    final shouldRun = !hasPrev || deps == null || !_depsEqual(prevDeps, deps);
    if (shouldRun) {
      slot.effectDeps[idx] = deps;
      _pendingEffects.add(_PendingEffect(slot: slot, index: idx, callback: cb, deps: deps));
    }
    return null;
  }

  Object? _hookCreateContext(List<Object?> args) {
    final defaultVal = args.isNotEmpty ? args.first : null;
    final ctxObj = <String, Object?>{'__default__': defaultVal};
    ctxObj['Provider'] = ScriptingHostFunction.sync((pArgs) {
      final props = pArgs.isNotEmpty && pArgs.first is Map
          ? Map<String, Object?>.from(pArgs.first as Map)
          : <String, Object?>{};
      final children = props.remove('children');
      return ScriptingVNode(
        tag: 'Context.Provider',
        props: {...props, '__gb_context_obj__': ctxObj},
        children: children is List ? children : (children != null ? [children] : const []),
      );
    });
    return ctxObj;
  }

  Object? _lookupContextValue(Object ctxObj, [int? maxDepth]) {
    final limit = maxDepth ?? _contextStack.length;
    final start = (limit < _contextStack.length ? limit : _contextStack.length) - 1;
    for (var i = start; i >= 0; i--) {
      if (_contextStack[i].containsKey(ctxObj)) {
        return _contextStack[i][ctxObj];
      }
    }
    if (ctxObj is Map && ctxObj.containsKey('__default__')) {
      return ctxObj['__default__'];
    }
    return null;
  }

  Object? _hookUseContext(List<Object?> args) {
    final ctxObj = args.isNotEmpty ? args.first : null;
    if (ctxObj == null) return null;
    for (final frame in _memoDepStack) {
      frame.deps.contexts.putIfAbsent(
        ctxObj,
        () => _lookupContextValue(ctxObj, frame.entryContextDepth),
      );
    }
    return _lookupContextValue(ctxObj);
  }

  // -------------------------------------------------------------------------
  // Theme Context, Reduced Motion, ErrorBoundary & Memoization Helpers
  // -------------------------------------------------------------------------

  /// Built-in default Apple iOS 27 Liquid Glass theme snapshot exposed to scripts
  /// when no host [themeSnapshotProvider] is injected (or as base for partial overrides).
  static Map<String, Object?> defaultThemeSnapshot({
    bool isDark = true,
    bool reducedMotion = false,
  }) {
    final accent = isDark ? '#38BDF8' : '#0284C7';
    return <String, Object?>{
      'preset': 'liquidGlass',
      'surfaceStyle': 'liquidGlass',
      'colorScheme': isDark ? 'dark' : 'light',
      'isDark': isDark,
      'accentColor': accent,
      'reduceMotion': reducedMotion,
      'reducedMotion': reducedMotion,
      'highContrast': false,
      'glassTier': 'liquidGlass',
      'density': 'comfortable',
      'colors': isDark
          ? <String, Object?>{
              'primary': accent,
              'onPrimary': '#082F49',
              'accent': accent,
              'surface': 'rgba(28, 36, 52, 0.70)',
              'surfaceSecondary': 'rgba(38, 48, 68, 0.62)',
              'background': '#141B29',
              'backgroundTop': '#1B2333',
              'backgroundBottom': '#121824',
              'text': '#F4F7FB',
              'textSecondary': '#B4C0D2',
              'textMuted': '#7E8DA4',
              'border': 'rgba(255, 255, 255, 0.08)',
              'ok': '#34D399',
              'warn': '#FBBF24',
              'error': '#F87171',
            }
          : <String, Object?>{
              'primary': accent,
              'onPrimary': '#FFFFFF',
              'accent': accent,
              'surface': 'rgba(255, 255, 255, 0.78)',
              'surfaceSecondary': 'rgba(241, 245, 251, 0.84)',
              'background': '#F2F6FB',
              'backgroundTop': '#F2F6FB',
              'backgroundBottom': '#EEF3F9',
              'text': '#0F172A',
              'textSecondary': '#475569',
              'textMuted': '#64748B',
              'border': 'rgba(14, 30, 50, 0.08)',
              'ok': '#10B981',
              'warn': '#D97706',
              'error': '#DC2626',
            },
      'radius': <String, Object?>{
        'sm': 10.0,
        'md': 14.0,
        'lg': 20.0,
        'xl': 24.0,
        'pill': 999.0,
        'card': 20.0,
        'section': 24.0,
        'control': 12.0,
        'badge': 11.5,
        'scale': 1.0,
      },
      'radii': <String, Object?>{
        'sm': 10.0,
        'md': 14.0,
        'lg': 20.0,
        'xl': 24.0,
        'pill': 999.0,
      },
      'spacing': <String, Object?>{
        'xs': 4.0,
        'sm': 8.0,
        'md': 12.0,
        'lg': 16.0,
        'xl': 24.0,
      },
      'glass': <String, Object?>{
        'blur': 20.0,
        'opacity': isDark ? 0.70 : 0.78,
        'borderWidth': 0.5,
        'tier': 'liquidGlass',
      },
      'typography': <String, Object?>{
        'fontFamily': 'system',
        'scale': 1.0,
        'largeTitle': 30.0,
        'title': 22.0,
        'headline': 17.0,
        'body': 15.0,
        'callout': 14.0,
        'caption': 12.0,
      },
    };
  }

  static String? _defaultSurfaceStyleForPreset(String preset) {
    switch (preset) {
      case 'liquidGlass':
      case 'ios27-liquid-glass':
        return 'liquidGlass';
      case 'minimalFlat':
        return 'outlined';
      case 'editorial':
      case 'solidNative':
        return 'solid';
      default:
        return null;
    }
  }

  static Object? _deepCloneThemeValue(Object? value) {
    if (value is Map) {
      final out = <String, Object?>{};
      value.forEach((k, v) {
        out[k.toString()] = _deepCloneThemeValue(v);
      });
      return out;
    }
    if (value is List) {
      return <Object?>[for (final item in value) _deepCloneThemeValue(item)];
    }
    return value;
  }

  static Map<String, Object?> _deepCloneThemeMap(Map<Object?, Object?> source) {
    final out = <String, Object?>{};
    source.forEach((k, v) {
      out[k.toString()] = _deepCloneThemeValue(v);
    });
    return out;
  }

  static void _deepMergeMaps(Map<String, Object?> target, Map<Object?, Object?> patch) {
    patch.forEach((rawKey, rawVal) {
      final key = rawKey.toString();
      if (key.startsWith('__gb_')) return;
      if (rawVal is Map && target[key] is Map<String, Object?>) {
        _deepMergeMaps(target[key] as Map<String, Object?>, rawVal);
      } else {
        target[key] = _deepCloneThemeValue(rawVal);
      }
    });
  }

  static bool _deepValueEquals(Object? a, Object? b) {
    if (identical(a, b)) return true;
    if (a is Map && b is Map) {
      if (a.length != b.length) return false;
      for (final entry in a.entries) {
        if (!b.containsKey(entry.key)) return false;
        if (!_deepValueEquals(entry.value, b[entry.key])) return false;
      }
      return true;
    }
    if (a is List && b is List) {
      if (a.length != b.length) return false;
      for (var i = 0; i < a.length; i++) {
        if (!_deepValueEquals(a[i], b[i])) return false;
      }
      return true;
    }
    return _sameValue(a, b);
  }

  static bool _sameValue(Object? a, Object? b) {
    if (identical(a, b)) return true;
    if (a is num && b is num) {
      if (a.isNaN && b.isNaN) return true;
      return a == b;
    }
    return a == b;
  }

  static bool _shallowPropsEqual(Map<String, Object?>? a, Map<String, Object?> b) {
    if (a == null) return false;
    if (identical(a, b)) return true;
    if (a.length != b.length) return false;
    for (final entry in b.entries) {
      if (!a.containsKey(entry.key)) return false;
      if (!_sameValue(a[entry.key], entry.value)) return false;
    }
    return true;
  }

  static void _syncDerivedThemeFields(
    Map<String, Object?> merged,
    Map<String, Object?> overrideLayer,
  ) {
    final hasExplicitSurface = overrideLayer.containsKey('surfaceStyle');
    if (!hasExplicitSurface && overrideLayer['preset'] is String) {
      final derivedSurface = _defaultSurfaceStyleForPreset(overrideLayer['preset'] as String);
      if (derivedSurface != null) {
        merged['surfaceStyle'] = derivedSurface;
      }
    }

    final hasExplicitIsDark = overrideLayer['isDark'] is bool;
    final hasExplicitColorScheme = overrideLayer['colorScheme'] is String;
    if (hasExplicitIsDark && !hasExplicitColorScheme) {
      merged['colorScheme'] = (overrideLayer['isDark'] as bool) ? 'dark' : 'light';
    } else if (hasExplicitColorScheme && !hasExplicitIsDark) {
      merged['isDark'] = (overrideLayer['colorScheme'] as String).toLowerCase() == 'dark';
    }

    final hasExplicitReduced = overrideLayer['reducedMotion'] is bool;
    final hasExplicitReduce = overrideLayer['reduceMotion'] is bool;
    if (hasExplicitReduced && !hasExplicitReduce) {
      merged['reduceMotion'] = overrideLayer['reducedMotion'];
    } else if (hasExplicitReduce && !hasExplicitReduced) {
      merged['reducedMotion'] = overrideLayer['reduceMotion'];
    }

    final colorsOverride = overrideLayer['colors'] is Map ? overrideLayer['colors'] as Map : null;
    final hasExplicitPrimary = colorsOverride != null && colorsOverride.containsKey('primary');
    if (overrideLayer['accentColor'] is String && !hasExplicitPrimary) {
      final accent = overrideLayer['accentColor'] as String;
      final colors = merged['colors'] is Map<String, Object?>
          ? merged['colors'] as Map<String, Object?>
          : <String, Object?>{};
      colors['primary'] = accent;
      if (colorsOverride == null || !colorsOverride.containsKey('accent')) {
        colors['accent'] = accent;
      }
      merged['colors'] = colors;
    } else if (hasExplicitPrimary &&
        !overrideLayer.containsKey('accentColor') &&
        colorsOverride['primary'] is String) {
      merged['accentColor'] = colorsOverride['primary'];
    }
  }

  Map<String, Object?> _resolveRootThemeSnapshot() {
    final raw = themeSnapshotProvider?.call();
    final isDark = raw != null && raw['isDark'] is bool
        ? raw['isDark'] as bool
        : (raw != null && raw['colorScheme'] is String
            ? (raw['colorScheme'] as String).toLowerCase() == 'dark'
            : (colorSchemeProvider?.call() ?? 'dark').toLowerCase() == 'dark');
    final providerReduced = _renderRootReducedMotion ?? reducedMotionProvider?.call();
    final reducedMotion = providerReduced ??
        (raw != null && raw['reducedMotion'] is bool
            ? raw['reducedMotion'] as bool
            : (raw != null && raw['reduceMotion'] is bool ? raw['reduceMotion'] as bool : false));

    final merged = defaultThemeSnapshot(isDark: isDark, reducedMotion: reducedMotion);
    if (raw != null) {
      final normalizedRaw = _deepCloneThemeMap(raw);
      _deepMergeMaps(merged, normalizedRaw);
      _syncDerivedThemeFields(merged, normalizedRaw);
      if (providerReduced != null) {
        merged['reducedMotion'] = providerReduced;
        merged['reduceMotion'] = providerReduced;
      }
    }
    return merged;
  }

  Map<String, Object?> _currentThemeSnapshot() {
    if (_themeStack.isNotEmpty) return _themeStack.last;
    return _renderRootThemeSnapshot ?? _resolveRootThemeSnapshot();
  }

  bool _currentReducedMotion() {
    final current = _currentThemeSnapshot();
    if (current['reducedMotion'] is bool) return current['reducedMotion'] as bool;
    if (current['reduceMotion'] is bool) return current['reduceMotion'] as bool;
    return _renderRootReducedMotion ?? reducedMotionProvider?.call() ?? false;
  }

  Map<String, Object?> _mergeThemeFromProps(
    Map<String, Object?> parentTheme,
    Map<String, Object?> props,
  ) {
    final merged = _deepCloneThemeMap(parentTheme);
    final combinedOverride = <String, Object?>{};

    final valueProp = props['value'];
    if (valueProp is Map) {
      _deepMergeMaps(combinedOverride, valueProp);
    }
    final themeProp = props['theme'];
    if (themeProp is Map) {
      _deepMergeMaps(combinedOverride, themeProp);
    }
    props.forEach((key, val) {
      if (key == 'value' ||
          key == 'theme' ||
          key == 'children' ||
          key == 'key' ||
          key.startsWith('__gb_')) {
        return;
      }
      if (val is Map && combinedOverride[key] is Map<String, Object?>) {
        _deepMergeMaps(combinedOverride[key] as Map<String, Object?>, val);
      } else {
        combinedOverride[key] = _deepCloneThemeValue(val);
      }
    });

    if (combinedOverride.isNotEmpty) {
      _deepMergeMaps(merged, combinedOverride);
      _syncDerivedThemeFields(merged, combinedOverride);
    }
    return merged;
  }

  ScriptingVNode _expandThemeProvider(
    ScriptingVNode node,
    String path,
    Set<String> seenPaths,
  ) {
    final nextTheme = _mergeThemeFromProps(_currentThemeSnapshot(), node.props);
    _themeStack.add(nextTheme);
    try {
      final expandedChildren = _expandChildren(node.children, path, seenPaths);
      return ScriptingVNode(tag: '', isFragment: true, children: expandedChildren);
    } finally {
      _themeStack.removeLast();
    }
  }

  Object? _hookUseTheme(List<Object?> args) {
    for (final frame in _memoDepStack) {
      if (!frame.deps.readTheme) {
        frame.deps.readTheme = true;
        frame.deps.themeSnapshot = _deepCloneThemeMap(frame.entryThemeSnapshot);
      }
    }
    return _deepCloneThemeMap(_currentThemeSnapshot());
  }

  Object? _hookUseReducedMotion(List<Object?> args) {
    for (final frame in _memoDepStack) {
      if (!frame.deps.readReducedMotion) {
        frame.deps.readReducedMotion = true;
        frame.deps.reducedMotion = frame.entryReducedMotion;
      }
    }
    return _currentReducedMotion();
  }

  static Map<String, Object?> _normalizeBoundaryError(Object err) {
    if (err is _JsThrown) {
      final raw = err.value;
      if (raw is Map) {
        final copy = <String, Object?>{};
        raw.forEach((k, v) => copy[k.toString()] = v);
        copy.putIfAbsent('__gb_error__', () => true);
        copy.putIfAbsent('name', () => 'Error');
        copy.putIfAbsent('message', () => _formatJsValue(raw));
        return copy;
      }
      return <String, Object?>{
        '__gb_error__': true,
        'name': 'Error',
        'message': _formatJsValue(raw),
        'value': raw,
      };
    }
    return <String, Object?>{
      '__gb_error__': true,
      'name': 'Error',
      'message': err.toString(),
    };
  }

  static ScriptingVNode _defaultErrorBoundaryFallback(String errorMessage) {
    return ScriptingVNode(
      tag: 'AlertBanner',
      props: <String, Object?>{
        'title': '组件渲染异常',
        'message': errorMessage,
        'tone': 'error',
        'errorBoundaryFallback': true,
      },
      children: <Object?>[errorMessage],
    );
  }

  ScriptingVNode? _expandErrorBoundary(
    ScriptingVNode node,
    String path,
    Set<String> seenPaths,
  ) {
    final effectsBefore = _pendingEffects.length;
    final seenBefore = Set<String>.of(seenPaths);
    final ctxDepthBefore = _contextStack.length;
    final themeDepthBefore = _themeStack.length;
    final memoDepDepthBefore = _memoDepStack.length;
    try {
      final expandedChildren = _expandChildren(node.children, path, seenPaths);
      return ScriptingVNode(tag: '', isFragment: true, children: expandedChildren);
    } catch (err) {
      // Never allow ErrorBoundary to bypass engine resource limit guards (steps / timers).
      if (err is _ScriptingResourceLimitError) rethrow;

      if (_pendingEffects.length > effectsBefore) {
        _pendingEffects.removeRange(effectsBefore, _pendingEffects.length);
      }
      seenPaths.removeWhere((p) => !seenBefore.contains(p));
      while (_contextStack.length > ctxDepthBefore) {
        _contextStack.removeLast();
      }
      while (_themeStack.length > themeDepthBefore) {
        _themeStack.removeLast();
      }
      while (_memoDepStack.length > memoDepDepthBefore) {
        _memoDepStack.removeLast();
      }

      final errorObj = _normalizeBoundaryError(err);
      final errorMessage = (errorObj['message'] ?? _formatJsValue(errorObj)).toString();
      final infoObj = <String, Object?>{
        'componentStack': path,
        'boundaryPath': path,
        'errorMessage': errorMessage,
      };

      logConsole('warn', ['ErrorBoundary 捕获子组件异常:', errorMessage]);

      final onError = _asCallable(node.props['onError']);
      if (onError != null) {
        try {
          onError.callSync(<Object?>[errorObj, infoObj]);
        } catch (cbErr) {
          if (cbErr is _ScriptingResourceLimitError) rethrow;
          final cbMsg = cbErr is _JsThrown ? _formatJsValue(cbErr.value) : cbErr.toString();
          logConsole('warn', ['ErrorBoundary onError 回调异常:', cbMsg]);
        }
      }

      final fallbackProp = node.props['fallback'] ?? node.props['fallbackRender'];
      return _resolveErrorBoundaryFallback(
        fallbackProp,
        errorObj: errorObj,
        infoObj: infoObj,
        errorMessage: errorMessage,
        path: '$path.fallback',
        seenPaths: seenPaths,
      );
    }
  }

  ScriptingVNode? _resolveErrorBoundaryFallback(
    Object? fallbackProp, {
    required Map<String, Object?> errorObj,
    required Map<String, Object?> infoObj,
    required String errorMessage,
    required String path,
    required Set<String> seenPaths,
  }) {
    if (fallbackProp == null) {
      return _defaultErrorBoundaryFallback(errorMessage);
    }
    try {
      Object? rawFallback = fallbackProp;
      final callable = _asCallable(fallbackProp);
      if (callable != null) {
        rawFallback = callable.callSync(<Object?>[errorObj, infoObj]);
      }
      if (rawFallback == null || rawFallback is bool) return null;
      if (rawFallback is ScriptingVNode) {
        return _expandVNode(rawFallback, path, seenPaths);
      }
      if (rawFallback is List) {
        return ScriptingVNode(
          tag: '',
          isFragment: true,
          children: _expandChildren(rawFallback, path, seenPaths),
        );
      }
      return ScriptingVNode(tag: 'Text', children: <Object?>[_toJsString(rawFallback)]);
    } catch (fbErr) {
      if (fbErr is _ScriptingResourceLimitError) rethrow;
      final fbMsg = fbErr is _JsThrown ? _formatJsValue(fbErr.value) : fbErr.toString();
      logConsole('warn', ['ErrorBoundary fallback 渲染异常:', fbMsg]);
      return _defaultErrorBoundaryFallback(errorMessage);
    }
  }

  Object? _createMemoComponent(List<Object?> args) {
    final target = args.isNotEmpty ? args[0] : null;
    final callable = _asCallable(target);
    if (callable == null) return target;
    final areEqual = args.length > 1 ? _asCallable(args[1]) : null;
    return _ScMemoComponent(render: callable, areEqual: areEqual);
  }

  bool _isSlotOrSubtreeDirty(String slotKey, Set<String> subtreePaths) {
    if (_dirtySlotKeys.isEmpty) return false;
    if (_dirtySlotKeys.contains(slotKey)) return true;
    for (final dirty in _dirtySlotKeys) {
      if (subtreePaths.contains(dirty)) return true;
    }
    return false;
  }

  bool _memoDepsStillValid(_MemoDeps? deps) {
    if (deps == null) return true;
    if (deps.readTheme && !_deepValueEquals(deps.themeSnapshot, _currentThemeSnapshot())) {
      return false;
    }
    if (deps.readReducedMotion && deps.reducedMotion != _currentReducedMotion()) {
      return false;
    }
    if (deps.readColorScheme && deps.colorScheme != (colorSchemeProvider?.call() ?? 'dark')) {
      return false;
    }
    for (final entry in deps.contexts.entries) {
      if (!_sameValue(entry.value, _lookupContextValue(entry.key))) {
        return false;
      }
    }
    return true;
  }

  void _propagateMemoDepsToEnclosingFrames(_MemoDeps childDeps) {
    for (final frame in _memoDepStack) {
      if (childDeps.readTheme && !frame.deps.readTheme) {
        frame.deps.readTheme = true;
        frame.deps.themeSnapshot = _deepCloneThemeMap(frame.entryThemeSnapshot);
      }
      if (childDeps.readReducedMotion && !frame.deps.readReducedMotion) {
        frame.deps.readReducedMotion = true;
        frame.deps.reducedMotion = frame.entryReducedMotion;
      }
      if (childDeps.readColorScheme && !frame.deps.readColorScheme) {
        frame.deps.readColorScheme = true;
        frame.deps.colorScheme = frame.entryColorScheme;
      }
      for (final ctxObj in childDeps.contexts.keys) {
        frame.deps.contexts.putIfAbsent(
          ctxObj,
          () => _lookupContextValue(ctxObj, frame.entryContextDepth),
        );
      }
    }
  }

  ScriptingVNode? _expandMemoComponent({
    required _ScMemoComponent memoComp,
    required _HookSlot slot,
    required String slotKey,
    required Map<String, Object?> callProps,
    required Set<String> seenPaths,
  }) {
    final canCheckCache = slot.hasMemoCache &&
        identical(slot.memoTarget, memoComp.render) &&
        identical(slot.memoAreEqual, memoComp.areEqual) &&
        !_isSlotOrSubtreeDirty(slotKey, slot.memoSubtreePaths) &&
        _memoDepsStillValid(slot.memoDeps);

    if (canCheckCache) {
      final propsEqual = memoComp.areEqual != null
          ? _isTruthy(memoComp.areEqual!.callSync(<Object?>[slot.memoProps, callProps]))
          : _shallowPropsEqual(slot.memoProps, callProps);
      if (propsEqual) {
        seenPaths.add(slotKey);
        seenPaths.addAll(slot.memoSubtreePaths);
        if (slot.memoDeps != null) {
          _propagateMemoDepsToEnclosingFrames(slot.memoDeps!);
        }
        return slot.memoResult;
      }
    }

    final frame = _MemoDepFrame(
      entryThemeSnapshot: _currentThemeSnapshot(),
      entryReducedMotion: _currentReducedMotion(),
      entryColorScheme: colorSchemeProvider?.call() ?? 'dark',
      entryContextDepth: _contextStack.length,
    );
    _memoDepStack.add(frame);
    final childSeen = <String>{};
    final prevSlot = _activeHookSlot;
    final prevIdx = _activeHookIndex;
    _activeHookSlot = slot;
    _activeHookIndex = 0;
    try {
      final result = memoComp.render.callSync(<Object?>[callProps]);
      ScriptingVNode? expanded;
      if (result == null || result is bool) {
        expanded = null;
      } else if (result is ScriptingVNode) {
        expanded = _expandVNode(result, slotKey, childSeen);
      } else if (result is List) {
        final flat = _expandChildren(result, slotKey, childSeen);
        expanded = ScriptingVNode(tag: '', isFragment: true, children: flat);
      } else {
        expanded = ScriptingVNode(tag: 'Text', children: <Object?>[result.toString()]);
      }
      seenPaths.add(slotKey);
      seenPaths.addAll(childSeen);
      slot.hasMemoCache = true;
      slot.memoTarget = memoComp.render;
      slot.memoAreEqual = memoComp.areEqual;
      slot.memoProps = callProps;
      slot.memoResult = expanded;
      slot.memoSubtreePaths = childSeen;
      slot.memoDeps = frame.deps;
      return expanded;
    } finally {
      _activeHookSlot = prevSlot;
      _activeHookIndex = prevIdx;
      _memoDepStack.removeLast();
      _propagateMemoDepsToEnclosingFrames(frame.deps);
    }
  }

  static bool _depsEqual(List<Object?>? a, List<Object?>? b) {
    if (a == null || b == null) return false;
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  // -------------------------------------------------------------------------
  // Module Loading & Global Environment
  // -------------------------------------------------------------------------

  String? _resolveModulePath(String specifier, String fromFile) =>
      resolveScriptingModule(specifier, fromFile, files);

  Map<String, Object?> _scriptingExports() {
    final cached = _cachedScriptingExports;
    if (cached != null) return cached;
    final hostBindings = _hostBindingsBuilder(this);
    final hooks = <String, Object?>{
      'useState': ScriptingHostFunction.sync(_hookUseState),
      'useEffect': ScriptingHostFunction.sync(_hookUseEffect),
      'useLayoutEffect': ScriptingHostFunction.sync(_hookUseEffect),
      'useMemo': ScriptingHostFunction.sync(_hookUseMemo),
      'useCallback': ScriptingHostFunction.sync(_hookUseCallback),
      'useRef': ScriptingHostFunction.sync(_hookUseRef),
      'useReducer': ScriptingHostFunction.sync(_hookUseReducer),
      'createContext': ScriptingHostFunction.sync(_hookCreateContext),
      'useContext': ScriptingHostFunction.sync(_hookUseContext),
      'useObservable': ScriptingHostFunction.sync(_hookUseObservable),
      'Observable': <String, Object?>{
        '__gb_builtin_type__': 'Observable',
        '__ctor__': ScriptingHostFunction.sync((a) {
          final initVal = a.isNotEmpty ? a.first : null;
          return ScriptingObservable(initVal, _scheduleNotify).toJsObject();
        }),
      },
      'useColorScheme': ScriptingHostFunction.sync((_) {
        for (final frame in _memoDepStack) {
          if (!frame.deps.readColorScheme) {
            frame.deps.readColorScheme = true;
            frame.deps.colorScheme = frame.entryColorScheme;
          }
        }
        return colorSchemeProvider?.call() ?? 'dark';
      }),
      'useTheme': ScriptingHostFunction.sync(_hookUseTheme),
      'useReducedMotion': ScriptingHostFunction.sync(_hookUseReducedMotion),
      'ThemeProvider': ScriptingHostFunction.sync((pArgs) {
        final props = pArgs.isNotEmpty && pArgs.first is Map
            ? Map<String, Object?>.from(pArgs.first as Map)
            : <String, Object?>{};
        final children = props.remove('children');
        return ScriptingVNode(
          tag: 'ThemeProvider',
          props: <String, Object?>{...props, '__gb_theme_provider__': true},
          children: children is List
              ? children
              : (children != null ? <Object?>[children] : const <Object?>[]),
          key: props['key'],
        );
      }),
      'ErrorBoundary': ScriptingHostFunction.sync((pArgs) {
        final props = pArgs.isNotEmpty && pArgs.first is Map
            ? Map<String, Object?>.from(pArgs.first as Map)
            : <String, Object?>{};
        final children = props.remove('children');
        return ScriptingVNode(
          tag: 'ErrorBoundary',
          props: <String, Object?>{...props, '__gb_error_boundary__': true},
          children: children is List
              ? children
              : (children != null ? <Object?>[children] : const <Object?>[]),
          key: props['key'],
        );
      }),
      'useDismiss': ScriptingHostFunction.sync((_) {
        return ScriptingHostFunction.sync((args) {
          dismissPresented(args.isNotEmpty ? args[0] : null);
          return null;
        });
      }),
      'useWindowDimensions': ScriptingHostFunction.sync((_) {
        final dev = hostBindings['Device'];
        if (dev is Map && dev['screen'] is Map) {
          return Map<String, Object?>.from(dev['screen'] as Map);
        }
        return const <String, Object?>{'width': 390.0, 'height': 844.0, 'scale': 2.0};
      }),
      'useNavigation': ScriptingHostFunction.sync((_) => hostBindings['Navigation']),
      'useKeyboardVisible': ScriptingHostFunction.sync((_) => false),
      'useEffectEvent': ScriptingHostFunction.sync((args) {
        final fn = args.isNotEmpty ? args[0] : null;
        return ScriptingHostFunction.sync((callArgs) {
          if (fn is ScriptingCallable) return fn.callSync(callArgs);
          return null;
        });
      }),
      'useSelector': ScriptingHostFunction.sync((args) {
        final source = args.isNotEmpty ? args[0] : null;
        final selector = args.length > 1 && args[1] is ScriptingCallable
            ? args[1] as ScriptingCallable
            : null;
        Object? currentVal = source;
        if (source is Map && source['__gb_observable__'] is ScriptingObservable) {
          currentVal = (source['__gb_observable__'] as ScriptingObservable).value;
        } else if (source is Map &&
            source.containsKey('__default__') &&
            source.containsKey('Provider')) {
          currentVal = _hookUseContext([source]);
        }
        return selector != null ? selector.callSync([currentVal]) : currentVal;
      }),
      'useCancelToken': ScriptingHostFunction.sync((_) => _createCancelTokenObject()),
      'useAgentResponse': ScriptingHostFunction.sync((args) {
        final gb = hostBindings['GrassBag'];
        return <String, Object?>{
          'status': 'idle',
          'text': '',
          'error': null,
          'send': ScriptingHostFunction.async((sendArgs) async {
            if (gb is Map && gb['ai'] is Map && (gb['ai'] as Map)['ask'] is ScriptingCallable) {
              return ((gb['ai'] as Map)['ask'] as ScriptingCallable).callAsync(sendArgs);
            }
            return '';
          }),
          'cancel': ScriptingHostFunction.sync((_) => null),
        };
      }),
      'CancelToken': <String, Object?>{
        '__ctor__': ScriptingHostFunction.sync((_) => _createCancelTokenObject()),
        'create': ScriptingHostFunction.sync((_) => _createCancelTokenObject()),
      },
      'CancelError': <String, Object?>{
        '__ctor__': ScriptingHostFunction.sync((a) => <String, Object?>{
              'name': 'CancelError',
              'message': a.isNotEmpty ? a[0]?.toString() ?? 'Cancelled' : 'Cancelled',
            }),
      },
      'AbortEvent': <String, Object?>{
        '__ctor__': ScriptingHostFunction.sync((a) => <String, Object?>{
              'type': 'abort',
              'reason': a.firstOrNull,
            }),
      },
      'ViewModifiers': <String, Object?>{
        '__ctor__': ScriptingHostFunction.sync((_) => _createModifiersChain()),
      },
      'modifiers': ScriptingHostFunction.sync((_) => _createModifiersChain()),
      'RotateGesture': ScriptingHostFunction.sync((_) => _buildGestureObject('rotate')),
      'ChartGesture': <String, Object?>{
        '__ctor__': ScriptingHostFunction.sync((_) => _buildGestureObject('chart')),
      },
      'ChartPlotProxy': <String, Object?>{
        '__ctor__': ScriptingHostFunction.sync((_) => <String, Object?>{
              'value': ScriptingHostFunction.sync((_) => null),
              'position': ScriptingHostFunction.sync((_) => null),
            }),
      },
      'ChartPlotStyle': <String, Object?>{
        '__ctor__': ScriptingHostFunction.sync((a) => a.firstOrNull is Map ? Map<String, Object?>.from(a.first as Map) : <String, Object?>{}),
      },
      'GestureInfo': <String, Object?>{
        '__ctor__': ScriptingHostFunction.sync((a) => a.firstOrNull is Map ? Map<String, Object?>.from(a.first as Map) : <String, Object?>{}),
      },
      'AppEventListenerManager': <String, Object?>{
        '__ctor__': ScriptingHostFunction.sync((_) => <String, Object?>{
              'addListener': ScriptingHostFunction.sync((_) => ScriptingHostFunction.sync((_) => null)),
              'removeListener': ScriptingHostFunction.sync((_) => null),
              'removeAllListeners': ScriptingHostFunction.sync((_) => null),
            }),
      },
      'AppIntentProtocol': const <String, Object?>{
        'AppIntent': 'AppIntent',
        'SetValueIntent': 'SetValueIntent',
        'AudioPlaybackIntent': 'AudioPlaybackIntent',
        'LiveActivityIntent': 'LiveActivityIntent',
      },
      'AlarmLiveActivity': <String, Object?>{
        '__ctor__': ScriptingHostFunction.sync((_) => <String, Object?>{
              'start': ScriptingHostFunction.async((_) async => true),
              'update': ScriptingHostFunction.async((_) async => true),
              'end': ScriptingHostFunction.async((_) async => true),
            }),
      },
      'CanvasGradient': <String, Object?>{
        '__ctor__': ScriptingHostFunction.sync((_) => <String, Object?>{
              'addColorStop': ScriptingHostFunction.sync((_) => null),
            }),
      },
      'CanvasPattern': <String, Object?>{
        '__ctor__': ScriptingHostFunction.sync((_) => <String, Object?>{}),
      },
      'CanvasRenderingContext': <String, Object?>{
        '__ctor__': ScriptingHostFunction.sync((_) => <String, Object?>{}),
      },
      'TextMetrics': <String, Object?>{
        '__ctor__': ScriptingHostFunction.sync((_) => const <String, Object?>{'width': 0.0}),
      },
      'IntentValue': <String, Object?>{'__ctor__': ScriptingHostFunction.sync((a) => <String, Object?>{'value': a.firstOrNull})},
      'IntentTextValue': <String, Object?>{'__ctor__': ScriptingHostFunction.sync((a) => <String, Object?>{'type': 'text', 'value': a.firstOrNull?.toString() ?? ''})},
      'IntentAttributedTextValue': <String, Object?>{'__ctor__': ScriptingHostFunction.sync((a) => <String, Object?>{'type': 'attributedText', 'value': a.firstOrNull?.toString() ?? ''})},
      'IntentJsonValue': <String, Object?>{'__ctor__': ScriptingHostFunction.sync((a) => <String, Object?>{'type': 'json', 'value': a.firstOrNull})},
      'IntentURLValue': <String, Object?>{'__ctor__': ScriptingHostFunction.sync((a) => <String, Object?>{'type': 'url', 'value': a.firstOrNull?.toString() ?? ''})},
      'IntentFileValue': <String, Object?>{'__ctor__': ScriptingHostFunction.sync((a) => <String, Object?>{'type': 'file', 'value': a.firstOrNull})},
      'IntentFileURLValue': <String, Object?>{'__ctor__': ScriptingHostFunction.sync((a) => <String, Object?>{'type': 'fileURL', 'value': a.firstOrNull?.toString() ?? ''})},
      'IntentImageValue': <String, Object?>{'__ctor__': ScriptingHostFunction.sync((a) => <String, Object?>{'type': 'image', 'value': a.firstOrNull})},
      'IntentViewValue': <String, Object?>{'__ctor__': ScriptingHostFunction.sync((a) => <String, Object?>{'type': 'view', 'value': a.firstOrNull})},
      'IntentRequestConfirmationValue': <String, Object?>{'__ctor__': ScriptingHostFunction.sync((a) => <String, Object?>{'type': 'confirmation', 'value': a.firstOrNull})},
      'IntentSnippetIntentValue': <String, Object?>{'__ctor__': ScriptingHostFunction.sync((a) => <String, Object?>{'type': 'snippet', 'value': a.firstOrNull})},
      'ReadableStream': _buildStreamStubCtor('ReadableStream'),
      'ReadableStreamDefaultController': _buildStreamStubCtor('ReadableStreamDefaultController'),
      'ReadableStreamDefaultReader': _buildStreamStubCtor('ReadableStreamDefaultReader'),
      'WritableStream': _buildStreamStubCtor('WritableStream'),
      'WritableStreamDefaultController': _buildStreamStubCtor('WritableStreamDefaultController'),
      'WritableStreamDefaultWriter': _buildStreamStubCtor('WritableStreamDefaultWriter'),
      'TransformStream': _buildStreamStubCtor('TransformStream'),
      'TransformStreamDefaultController': _buildStreamStubCtor('TransformStreamDefaultController'),
      'withAnimation': ScriptingHostFunction.sync((a) {
        ScriptingCallable? fn;
        if (a.length >= 2 && a[1] is ScriptingCallable) {
          fn = a[1] as ScriptingCallable;
        } else if (a.isNotEmpty && a[0] is ScriptingCallable) {
          fn = a[0] as ScriptingCallable;
        }
        final res = fn?.callSync(const []);
        _scheduleNotify();
        return res;
      }),
      'Animation': _buildAnimationNamespace(),
      'Transition': _buildTransitionNamespace(),
      'ButtonStyle': const <String, Object?>{
        'automatic': 'automatic',
        'plain': 'plain',
        'bordered': 'bordered',
        'borderedProminent': 'borderedProminent',
        'borderless': 'borderless',
        'glass': 'glass',
        'glassProminent': 'glassProminent',
      },
      'PickerStyle': const <String, Object?>{
        'automatic': 'automatic',
        'inline': 'inline',
        'menu': 'menu',
        'navigationLink': 'navigationLink',
        'palette': 'palette',
        'segmented': 'segmented',
        'wheel': 'wheel',
      },
      'ListStyle': const <String, Object?>{
        'automatic': 'automatic',
        'grouped': 'grouped',
        'inset': 'inset',
        'insetGrouped': 'insetGrouped',
        'plain': 'plain',
        'sidebar': 'sidebar',
      },
      'DatePickerStyle': const <String, Object?>{
        'automatic': 'automatic',
        'compact': 'compact',
        'graphical': 'graphical',
        'wheel': 'wheel',
      },
      'DatePickerComponents': const <String, Object?>{
        'date': 'date',
        'hourAndMinute': 'hourAndMinute',
        'dateAndTime': 'dateAndTime',
      },
      'ControlGroupStyle': const <String, Object?>{
        'automatic': 'automatic',
        'navigation': 'navigation',
        'menu': 'menu',
        'compactMenu': 'compactMenu',
        'palette': 'palette',
      },
      'Visibility': const <String, Object?>{
        'automatic': 'automatic',
        'visible': 'visible',
        'hidden': 'hidden',
      },
      'NavigationSplitViewVisibility': const <String, Object?>{
        'automatic': 'automatic',
        'all': 'all',
        'doubleColumn': 'doubleColumn',
        'detailOnly': 'detailOnly',
      },
      'NavigationSplitViewColumn': const <String, Object?>{
        'sidebar': 'sidebar',
        'content': 'content',
        'detail': 'detail',
      },
      'ChartMarkStackingMethod': const <String, Object?>{
        'standard': 'standard',
        'normalized': 'normalized',
        'center': 'center',
        'unstacked': 'unstacked',
      },
      'PIPStatus': const <String, Object?>{
        'idle': 'idle',
        'starting': 'starting',
        'active': 'active',
        'stopping': 'stopping',
        'stopped': 'stopped',
        'failed': 'failed',
      },
      'Font': const <String, Object?>{
        'largeTitle': 'largeTitle',
        'title': 'title',
        'title2': 'title2',
        'title3': 'title3',
        'headline': 'headline',
        'subheadline': 'subheadline',
        'body': 'body',
        'callout': 'callout',
        'footnote': 'footnote',
        'caption': 'caption',
        'caption2': 'caption2',
      },
      'Point': <String, Object?>{
        '__ctor__': ScriptingHostFunction.sync((a) => <String, Object?>{
              'x': a.isNotEmpty ? _toNum(a[0]) : 0.0,
              'y': a.length > 1 ? _toNum(a[1]) : 0.0,
            }),
      },
      'MapCoordinate': <String, Object?>{
        '__ctor__': ScriptingHostFunction.sync((a) => <String, Object?>{
              'latitude': a.isNotEmpty ? _toNum(a[0]) : 0.0,
              'longitude': a.length > 1 ? _toNum(a[1]) : 0.0,
            }),
      },
      'MapRegion': <String, Object?>{
        '__ctor__': ScriptingHostFunction.sync((a) => a.isNotEmpty && a.first is Map
            ? Map<String, Object?>.from(a.first as Map)
            : <String, Object?>{
                'center': const <String, Object?>{'latitude': 39.9042, 'longitude': 116.4074},
                'span': const <String, Object?>{'latitudeDelta': 0.05, 'longitudeDelta': 0.05},
              }),
      },
      'useId': ScriptingHostFunction.sync((_) {
        final slot = _activeHookSlot;
        if (slot == null) return ':gb-id:';
        final idx = _activeHookIndex++;
        if (idx >= slot.hooks.length || slot.hooks[idx] is! String) {
          while (slot.hooks.length <= idx) {
            slot.hooks.add(null);
          }
          slot.hooks[idx] = ':gb-${slot.hashCode.toRadixString(36)}-$idx:';
        }
        return slot.hooks[idx];
      }),
      'useTransition': ScriptingHostFunction.sync((_) {
        final startTransition = ScriptingHostFunction.sync((a) {
          if (a.isNotEmpty && a.first is ScriptingCallable) {
            (a.first as ScriptingCallable).callSync(const []);
          }
          return null;
        });
        return <Object?>[false, startTransition];
      }),
      'useDeferredValue': ScriptingHostFunction.sync((a) => a.firstOrNull),
      'useImperativeHandle': ScriptingHostFunction.sync((a) {
        final refObj = a.isNotEmpty ? a[0] : null;
        final createHandle = a.length > 1 ? a[1] : null;
        if (refObj is Map && createHandle is ScriptingCallable) {
          refObj['current'] = createHandle.callSync(const []);
        }
        return null;
      }),
      'useSyncExternalStore': ScriptingHostFunction.sync((a) {
        final getSnapshot = a.length > 1 ? a[1] : null;
        return getSnapshot is ScriptingCallable ? getSnapshot.callSync(const []) : null;
      }),
      'memo': ScriptingHostFunction.sync(_createMemoComponent),
      'forwardRef': ScriptingHostFunction.sync((a) {
        final renderFn = a.firstOrNull;
        if (renderFn is ScriptingCallable) {
          return ScriptingHostFunction.sync((pArgs) {
            final props = pArgs.isNotEmpty ? pArgs[0] : <String, Object?>{};
            final ref = props is Map ? props['ref'] : null;
            return renderFn.callSync([props, ref]);
          });
        }
        return renderFn;
      }),
      'Fragment': 'Fragment',
    };
    // Export every supported Scripting & GrassBag host UI primitive name as its canonical tag string
    // directly from the authoritative static catalog in `scripting_modules.dart`.
    final out = <String, Object?>{
      for (final tag in kScriptingBuiltinUiTagNames) tag: tag,
      // Dual-purpose `Map`: works both as `new Map()` JS collection AND `<Map />` SwiftUI MapKit JSX view!
      'Map': <String, Object?>{
        '__gb_builtin_type__': 'Map',
        '__gb_jsx_tag__': 'Map',
        '__ctor__': ScriptingHostFunction.sync((a) => _createJsMap(a.firstOrNull)),
      },
      ...hooks,
      ...hostBindings,
      // Constructors are available both as ECMAScript globals and as named
      // Scripting imports. They share implementations, not placeholder tags.
      'Headers': <String, Object?>{
        '__gb_builtin_type__': 'Headers',
        '__ctor__': ScriptingHostFunction.sync((a) => createJsHeaders(a.firstOrNull)),
      },
      'gradient': ScriptingHostFunction.sync((args) {
        final first = args.firstOrNull;
        final kind = first is String ? first : 'linear';
        final options = first is String ? (args.length > 1 ? args[1] : null) : first;
        return <String, Object?>{
          if (options is Map) ...Map<String, Object?>.from(options),
          if (options is List) (options.firstOrNull is Map ? 'stops' : 'colors'): options,
          'type': kind,
        };
      }),
      'AbortController': _buildAbortControllerCtor(),
      'AbortSignal': _buildAbortSignalNamespace(),
    };
    out['React'] = <String, Object?>{
      ...hooks,
      'createElement': ScriptingHostFunction.sync((args) {
        final rawTag = args.isNotEmpty ? args[0] : 'Group';
        final props = args.length > 1 && args[1] is Map
            ? Map<String, Object?>.from(args[1] as Map)
            : <String, Object?>{};
        final children = args.length > 2 ? args.sublist(2) : const <Object?>[];
        if (rawTag is ScriptingCallable) {
          return ScriptingVNode(
            tag: 'Component',
            componentFn: rawTag,
            props: props,
            children: children,
            key: props['key'],
          );
        }
        return ScriptingVNode(
          tag: rawTag?.toString() ?? 'Group',
          props: props,
          children: children,
          key: props['key'],
        );
      }),
    };
    _cachedScriptingExports = out;
    return out;
  }

  _JsEnv _buildGlobalEnv() {
    final env = _JsEnv();
    final scripting = _scriptingExports();
    scripting.forEach((k, v) => env.define(k, v));

    env.define('console', <String, Object?>{
      'log': ScriptingHostFunction.sync((args) {
        logConsole('log', args);
        return null;
      }),
      'info': ScriptingHostFunction.sync((args) {
        logConsole('info', args);
        return null;
      }),
      'warn': ScriptingHostFunction.sync((args) {
        logConsole('warn', args);
        return null;
      }),
      'error': ScriptingHostFunction.sync((args) {
        logConsole('error', args);
        return null;
      }),
      'debug': ScriptingHostFunction.sync((args) {
        logConsole('debug', args);
        return null;
      }),
      'clear': ScriptingHostFunction.sync((_) {
        clearConsole();
        return null;
      }),
      'present': ScriptingHostFunction.async((_) async => null),
      'dismiss': ScriptingHostFunction.sync((_) => null),
      'show': ScriptingHostFunction.async((_) async => null),
      'table': ScriptingHostFunction.sync((args) {
        logConsole('log', args);
        return null;
      }),
      'dir': ScriptingHostFunction.sync((args) {
        logConsole('log', args);
        return null;
      }),
      'trace': ScriptingHostFunction.sync((args) {
        logConsole('debug', args);
        return null;
      }),
      'assert': ScriptingHostFunction.sync((args) {
        if (args.isNotEmpty && !_isTruthy(args.first)) {
          logConsole('error', ['Assertion failed:', ...args.skip(1)]);
        }
        return null;
      }),
      'time': ScriptingHostFunction.sync((_) => null),
      'timeEnd': ScriptingHostFunction.sync((_) => null),
      'group': ScriptingHostFunction.sync((_) => null),
      'groupEnd': ScriptingHostFunction.sync((_) => null),
    });

    env.define('JSON', <String, Object?>{
      'parse': ScriptingHostFunction.sync((args) {
        if (args.isEmpty) return null;
        return jsonDecode(args.first.toString());
      }),
      'stringify': ScriptingHostFunction.sync((args) {
        if (args.isEmpty) return '';
        final space = args.length >= 3 ? args[2] : null;
        final enc = space is num && space.toInt() > 0
            ? JsonEncoder.withIndent(' ' * space.toInt().clamp(1, 8))
            : const JsonEncoder();
        return enc.convert(_toJsonSafe(args.first));
      }),
    });

    env.define('Math', <String, Object?>{
      'PI': math.pi,
      'E': math.e,
      'LN2': math.ln2,
      'LN10': math.ln10,
      'LOG2E': math.log2e,
      'LOG10E': math.log10e,
      'SQRT2': math.sqrt2,
      'SQRT1_2': math.sqrt1_2,
      'abs': ScriptingHostFunction.sync((a) => _toNum(a.firstOrNull).abs()),
      'floor': ScriptingHostFunction.sync((a) => _toNum(a.firstOrNull).floor()),
      'ceil': ScriptingHostFunction.sync((a) => _toNum(a.firstOrNull).ceil()),
      'round': ScriptingHostFunction.sync((a) => _toNum(a.firstOrNull).round()),
      'trunc': ScriptingHostFunction.sync((a) => _toNum(a.firstOrNull).truncate()),
      'sqrt': ScriptingHostFunction.sync((a) => math.sqrt(_toNum(a.firstOrNull))),
      'cbrt': ScriptingHostFunction.sync((a) {
        final v = _toNum(a.firstOrNull).toDouble();
        return v < 0 ? -math.pow(-v, 1.0 / 3.0) : math.pow(v, 1.0 / 3.0);
      }),
      'pow': ScriptingHostFunction.sync(
        (a) => math.pow(_toNum(a.firstOrNull), _toNum(a.length > 1 ? a[1] : 1)),
      ),
      'min': ScriptingHostFunction.sync(
        (a) => a.isEmpty ? double.infinity : a.map(_toNum).reduce((x, y) => x < y ? x : y),
      ),
      'max': ScriptingHostFunction.sync(
        (a) => a.isEmpty ? double.negativeInfinity : a.map(_toNum).reduce((x, y) => x > y ? x : y),
      ),
      'sin': ScriptingHostFunction.sync((a) => math.sin(_toNum(a.firstOrNull))),
      'cos': ScriptingHostFunction.sync((a) => math.cos(_toNum(a.firstOrNull))),
      'tan': ScriptingHostFunction.sync((a) => math.tan(_toNum(a.firstOrNull))),
      'asin': ScriptingHostFunction.sync((a) => math.asin(_toNum(a.firstOrNull))),
      'acos': ScriptingHostFunction.sync((a) => math.acos(_toNum(a.firstOrNull))),
      'atan': ScriptingHostFunction.sync((a) => math.atan(_toNum(a.firstOrNull))),
      'atan2': ScriptingHostFunction.sync(
        (a) => math.atan2(_toNum(a.firstOrNull), _toNum(a.length > 1 ? a[1] : 0)),
      ),
      'sinh': ScriptingHostFunction.sync((a) {
        final x = _toNum(a.firstOrNull).toDouble();
        return (math.exp(x) - math.exp(-x)) / 2.0;
      }),
      'cosh': ScriptingHostFunction.sync((a) {
        final x = _toNum(a.firstOrNull).toDouble();
        return (math.exp(x) + math.exp(-x)) / 2.0;
      }),
      'tanh': ScriptingHostFunction.sync((a) {
        final x = _toNum(a.firstOrNull).toDouble();
        final ep = math.exp(x);
        final em = math.exp(-x);
        return (ep - em) / (ep + em);
      }),
      'asinh': ScriptingHostFunction.sync((a) {
        final x = _toNum(a.firstOrNull).toDouble();
        return math.log(x + math.sqrt(x * x + 1.0));
      }),
      'acosh': ScriptingHostFunction.sync((a) {
        final x = _toNum(a.firstOrNull).toDouble();
        return math.log(x + math.sqrt(x * x - 1.0));
      }),
      'atanh': ScriptingHostFunction.sync((a) {
        final x = _toNum(a.firstOrNull).toDouble();
        return 0.5 * math.log((1.0 + x) / (1.0 - x));
      }),
      'exp': ScriptingHostFunction.sync((a) => math.exp(_toNum(a.firstOrNull))),
      'expm1': ScriptingHostFunction.sync((a) => math.exp(_toNum(a.firstOrNull).toDouble()) - 1.0),
      'log': ScriptingHostFunction.sync((a) => math.log(_toNum(a.firstOrNull))),
      'log1p': ScriptingHostFunction.sync((a) => math.log(1.0 + _toNum(a.firstOrNull).toDouble())),
      'log10': ScriptingHostFunction.sync((a) => math.log(_toNum(a.firstOrNull)) / math.ln10),
      'log2': ScriptingHostFunction.sync((a) => math.log(_toNum(a.firstOrNull)) / math.ln2),
      'imul': ScriptingHostFunction.sync((a) {
        final x = _toInt32(_toNum(a.firstOrNull));
        final y = _toInt32(_toNum(a.length > 1 ? a[1] : 0));
        final prod = ((x & 0xFFFF) * y + ((((x >>> 16) & 0xFFFF) * y) << 16)) & 0xFFFFFFFF;
        return prod >= 0x80000000 ? prod - 0x100000000 : prod;
      }),
      'clz32': ScriptingHostFunction.sync((a) {
        var v = _toInt32(_toNum(a.firstOrNull)) & 0xFFFFFFFF;
        if (v == 0) return 32;
        var count = 0;
        for (var bit = 31; bit >= 0; bit--) {
          if ((v & (1 << bit)) != 0) break;
          count++;
        }
        return count;
      }),
      'fround': ScriptingHostFunction.sync((a) {
        final bd = ByteData(4)..setFloat32(0, _toNum(a.firstOrNull).toDouble(), Endian.host);
        return bd.getFloat32(0, Endian.host);
      }),
      'hypot': ScriptingHostFunction.sync((a) {
        double sum = 0;
        for (final v in a) {
          final n = _toNum(v).toDouble();
          sum += n * n;
        }
        return math.sqrt(sum);
      }),
      'random': ScriptingHostFunction.sync((_) => math.Random().nextDouble()),
      'sign': ScriptingHostFunction.sync((a) => _toNum(a.firstOrNull).sign),
    });

    env.define('Object', <String, Object?>{
      'keys': ScriptingHostFunction.sync(
        (a) => a.isNotEmpty && a.first is Map
            ? (a.first as Map)
                .keys
                .map((k) => k.toString())
                .where((k) => !k.startsWith('__gb_') && k != '__ctor__' && k != '__call__')
                .toList()
            : <Object?>[],
      ),
      'values': ScriptingHostFunction.sync(
        (a) => a.isNotEmpty && a.first is Map
            ? [
                for (final e in (a.first as Map).entries)
                  if (!e.key.toString().startsWith('__gb_') && e.key != '__ctor__' && e.key != '__call__')
                    e.value,
              ]
            : <Object?>[],
      ),
      'entries': ScriptingHostFunction.sync(
        (a) => a.isNotEmpty && a.first is Map
            ? [
                for (final e in (a.first as Map).entries)
                  if (!e.key.toString().startsWith('__gb_') && e.key != '__ctor__' && e.key != '__call__')
                    <Object?>[e.key.toString(), e.value],
              ]
            : <Object?>[],
      ),
      'assign': ScriptingHostFunction.sync((a) {
        if (a.isEmpty || a.first is! Map) return <String, Object?>{};
        final target = a.first as Map;
        for (var i = 1; i < a.length; i++) {
          if (a[i] is Map) {
            (a[i] as Map).forEach((k, v) {
              final ks = k.toString();
              if (!ks.startsWith('__gb_')) target[ks] = v;
            });
          }
        }
        return target;
      }),
      'fromEntries': ScriptingHostFunction.sync((a) {
        final out = <String, Object?>{};
        final iterable = _extractIterable(a.firstOrNull);
        if (iterable != null) {
          for (final pair in iterable) {
            if (pair is List && pair.length >= 2) {
              out[pair[0].toString()] = pair[1];
            }
          }
        }
        return out;
      }),
      'hasOwn': ScriptingHostFunction.sync((a) {
        if (a.length < 2 || a.first is! Map) return false;
        return (a.first as Map).containsKey(a[1]?.toString() ?? '');
      }),
      'is': ScriptingHostFunction.sync((a) {
        final x = a.isNotEmpty ? a[0] : null;
        final y = a.length > 1 ? a[1] : null;
        if (x is num && y is num && x.isNaN && y.isNaN) return true;
        return _strictEq(x, y);
      }),
      'getOwnPropertyNames': ScriptingHostFunction.sync((a) {
        final target = a.firstOrNull;
        if (target is Map) {
          return target.keys
              .map((k) => k.toString())
              .where((k) => !k.startsWith('__gb_') && k != '__ctor__' && k != '__call__')
              .toList();
        }
        if (target is List) {
          return [...List<String>.generate(target.length, (i) => i.toString()), 'length'];
        }
        return <Object?>[];
      }),
      'getPrototypeOf': ScriptingHostFunction.sync((_) => <String, Object?>{}),
      'setPrototypeOf': ScriptingHostFunction.sync((a) => a.firstOrNull),
      'prototype': <String, Object?>{
        'hasOwnProperty': ScriptingHostFunction.withThis((thisObj, a) {
          final key = a.isNotEmpty ? (a[0]?.toString() ?? '') : '';
          if (thisObj is Map) {
            return !key.startsWith('__gb_') && thisObj.containsKey(key);
          }
          if (thisObj is List) {
            if (key == 'length') return true;
            final idx = int.tryParse(key);
            return idx != null && idx >= 0 && idx < thisObj.length;
          }
          return false;
        }),
        'propertyIsEnumerable': ScriptingHostFunction.withThis((thisObj, a) {
          final key = a.isNotEmpty ? (a[0]?.toString() ?? '') : '';
          if (thisObj is Map) {
            return !key.startsWith('__gb_') && thisObj.containsKey(key);
          }
          return false;
        }),
        'toString': ScriptingHostFunction.withThis((thisObj, _) {
          if (thisObj == null) return '[object Null]';
          if (thisObj is List) return '[object Array]';
          if (thisObj is String) return '[object String]';
          if (thisObj is num) return '[object Number]';
          if (thisObj is bool) return '[object Boolean]';
          if (thisObj is ScriptingCallable) return '[object Function]';
          if (thisObj is _ScRegExp || thisObj is RegExp) return '[object RegExp]';
          if (thisObj is Map) {
            if (thisObj.containsKey('__gb_date__')) return '[object Date]';
            if (thisObj.containsKey('__gb_map__')) return '[object Map]';
            if (thisObj.containsKey('__gb_set__')) return '[object Set]';
            if (thisObj.containsKey('__gb_uint8__')) return '[object Uint8Array]';
            if (thisObj['__gb_error__'] == true) return '[object Error]';
            return '[object Object]';
          }
          return '[object Object]';
        }),
        'valueOf': ScriptingHostFunction.withThis((thisObj, _) => thisObj),
        'isPrototypeOf': ScriptingHostFunction.withThis((_, __) => false),
      },
      'freeze': ScriptingHostFunction.sync((a) => a.firstOrNull),
      'seal': ScriptingHostFunction.sync((a) => a.firstOrNull),
      'create': ScriptingHostFunction.sync((a) {
        final proto = a.firstOrNull;
        final out = <String, Object?>{};
        if (proto is Map) {
          proto.forEach((k, v) {
            final ks = k.toString();
            if (!ks.startsWith('__gb_')) out[ks] = v;
          });
        }
        return out;
      }),
      'defineProperty': ScriptingHostFunction.sync((a) {
        if (a.length >= 3 && a[0] is Map && a[2] is Map) {
          final target = a[0] as Map;
          final key = a[1]?.toString() ?? '';
          final desc = a[2] as Map;
          if (desc.containsKey('value')) {
            target[key] = desc['value'];
          }
          if (desc['get'] is ScriptingCallable) {
            final getters = target.putIfAbsent('__gb_getters__', () => <String, ScriptingCallable>{})
                as Map<String, ScriptingCallable>;
            getters[key] = desc['get'] as ScriptingCallable;
          }
          if (desc['set'] is ScriptingCallable) {
            final setters = target.putIfAbsent('__gb_setters__', () => <String, ScriptingCallable>{})
                as Map<String, ScriptingCallable>;
            setters[key] = desc['set'] as ScriptingCallable;
          }
        }
        return a.firstOrNull;
      }),
    });

    env.define('Array', <String, Object?>{
      '__gb_builtin_type__': 'Array',
      'isArray': ScriptingHostFunction.sync((a) => a.isNotEmpty && a.first is List),
      'of': ScriptingHostFunction.sync((a) => List<Object?>.from(a)),
      'from': ScriptingHostFunction.sync((a) {
        if (a.isEmpty) return <Object?>[];
        final src = a.first;
        final mapper = a.length > 1 ? _asCallable(a[1]) : null;
        List<Object?> list;
        final extracted = _extractIterable(src);
        if (extracted != null) {
          list = List<Object?>.from(extracted);
        } else if (src is String) {
          list = src.split('');
        } else if (src is Map && src['length'] is num) {
          list = List<Object?>.filled((src['length'] as num).toInt().clamp(0, 10000), null);
        } else {
          list = <Object?>[];
        }
        if (mapper != null) {
          return [for (var i = 0; i < list.length; i++) mapper.callSync([list[i], i])];
        }
        return list;
      }),
    });

    env.define('Date', <String, Object?>{
      '__gb_builtin_type__': 'Date',
      'now': ScriptingHostFunction.sync((_) => DateTime.now().millisecondsSinceEpoch),
      'parse': ScriptingHostFunction.sync(
        (a) => DateTime.tryParse(a.firstOrNull?.toString() ?? '')?.millisecondsSinceEpoch ?? 0,
      ),
      'UTC': ScriptingHostFunction.sync((args) {
        if (args.isEmpty) return double.nan;
        final y = _toNum(args[0]).toInt();
        final fullYear = (y >= 0 && y <= 99) ? 1900 + y : y;
        final month = args.length > 1 ? _toNum(args[1]).toInt() + 1 : 1;
        final day = args.length > 2 ? _toNum(args[2]).toInt() : 1;
        final hour = args.length > 3 ? _toNum(args[3]).toInt() : 0;
        final min = args.length > 4 ? _toNum(args[4]).toInt() : 0;
        final sec = args.length > 5 ? _toNum(args[5]).toInt() : 0;
        final ms = args.length > 6 ? _toNum(args[6]).toInt() : 0;
        return DateTime.utc(fullYear, month, day, hour, min, sec, ms).millisecondsSinceEpoch;
      }),
      '__ctor__': ScriptingHostFunction.sync((args) {
        DateTime dt;
        if (args.isEmpty) {
          dt = DateTime.now();
        } else if (args.length >= 2 && args[0] is num && args[1] is num) {
          dt = DateTime(
            _toNum(args[0]).toInt(),
            _toNum(args[1]).toInt() + 1,
            args.length > 2 ? _toNum(args[2]).toInt() : 1,
            args.length > 3 ? _toNum(args[3]).toInt() : 0,
            args.length > 4 ? _toNum(args[4]).toInt() : 0,
            args.length > 5 ? _toNum(args[5]).toInt() : 0,
          );
        } else if (args.first is num) {
          dt = DateTime.fromMillisecondsSinceEpoch((args.first as num).toInt());
        } else {
          dt = DateTime.tryParse(args.first.toString()) ?? DateTime.now();
        }
        return _wrapDate(dt);
      }),
    });

    env.define('Promise', <String, Object?>{
      '__ctor__': ScriptingHostFunction.sync((args) {
        final completer = Completer<Object?>();
        final executor = args.firstOrNull;
        if (executor is ScriptingCallable) {
          final resolveFn = ScriptingHostFunction.sync((rArgs) {
            if (!completer.isCompleted) {
              final val = rArgs.firstOrNull;
              if (val is ScriptingPromise) {
                completer.complete(val.future);
              } else {
                completer.complete(val);
              }
            }
            return null;
          });
          final rejectFn = ScriptingHostFunction.sync((rArgs) {
            if (!completer.isCompleted) {
              completer.completeError(_JsThrown(rArgs.firstOrNull ?? 'Rejected'));
            }
            return null;
          });
          try {
            executor.callSync([resolveFn, rejectFn]);
          } catch (err) {
            if (!completer.isCompleted) completer.completeError(err);
          }
        } else {
          completer.complete(null);
        }
        return ScriptingPromise(completer.future);
      }),
      'resolve': ScriptingHostFunction.async((a) async => a.firstOrNull),
      'reject': ScriptingHostFunction.async((a) async => throw _JsThrown(a.firstOrNull ?? 'Rejected')),
      'all': ScriptingHostFunction.async((a) async {
        final list = _extractIterable(a.firstOrNull) ?? const <Object?>[];
        final out = <Object?>[];
        for (final item in list) {
          if (item is ScriptingPromise) {
            out.add(await item.future);
          } else if (item is Future) {
            out.add(await item);
          } else {
            out.add(item);
          }
        }
        return out;
      }),
      'allSettled': ScriptingHostFunction.async((a) async {
        final list = _extractIterable(a.firstOrNull) ?? const <Object?>[];
        final out = <Object?>[];
        for (final item in list) {
          try {
            final v = item is ScriptingPromise
                ? await item.future
                : (item is Future ? await item : item);
            out.add(<String, Object?>{'status': 'fulfilled', 'value': v});
          } catch (err) {
            final reason = err is _JsThrown ? err.value : err.toString();
            out.add(<String, Object?>{'status': 'rejected', 'reason': reason});
          }
        }
        return out;
      }),
      'race': ScriptingHostFunction.async((a) async {
        final list = _extractIterable(a.firstOrNull) ?? const <Object?>[];
        if (list.isEmpty) return null;
        final futures = <Future<Object?>>[
          for (final item in list)
            item is ScriptingPromise
                ? item.future
                : (item is Future<Object?> ? item : Future<Object?>.value(item)),
        ];
        return Future.any(futures);
      }),
      'any': ScriptingHostFunction.async((a) async {
        final list = _extractIterable(a.firstOrNull) ?? const <Object?>[];
        if (list.isEmpty) throw _JsThrown('All promises were rejected');
        Object? lastErr;
        for (final item in list) {
          try {
            if (item is ScriptingPromise) return await item.future;
            if (item is Future) return await item;
            return item;
          } catch (e) {
            lastErr = e;
          }
        }
        throw lastErr ?? _JsThrown('All promises were rejected');
      }),
    });

    env.define('Number', <String, Object?>{
      '__call__': ScriptingHostFunction.sync((a) => _toNum(a.firstOrNull)),
      '__ctor__': ScriptingHostFunction.sync((a) => _toNum(a.firstOrNull)),
      'MAX_SAFE_INTEGER': 9007199254740991,
      'MIN_SAFE_INTEGER': -9007199254740991,
      'MAX_VALUE': double.maxFinite,
      'MIN_VALUE': double.minPositive,
      'EPSILON': 2.220446049250313e-16,
      'NaN': double.nan,
      'POSITIVE_INFINITY': double.infinity,
      'NEGATIVE_INFINITY': double.negativeInfinity,
      'isFinite': ScriptingHostFunction.sync((a) => a.firstOrNull is num && (a.firstOrNull as num).isFinite),
      'isNaN': ScriptingHostFunction.sync((a) => a.firstOrNull is double && (a.firstOrNull as double).isNaN),
      'isInteger': ScriptingHostFunction.sync((a) {
        final v = a.firstOrNull;
        return v is int || (v is double && v.isFinite && v == v.roundToDouble());
      }),
      'isSafeInteger': ScriptingHostFunction.sync((a) {
        final v = a.firstOrNull;
        if (v is int) return v >= -9007199254740991 && v <= 9007199254740991;
        if (v is double) {
          return v.isFinite &&
              v == v.roundToDouble() &&
              v >= -9007199254740991.0 &&
              v <= 9007199254740991.0;
        }
        return false;
      }),
      'parseInt': ScriptingHostFunction.sync((a) => _jsParseInt(a.firstOrNull, a.length > 1 ? a[1] : null)),
      'parseFloat': ScriptingHostFunction.sync((a) => _jsParseFloat(a.firstOrNull)),
    });
    env.define('String', <String, Object?>{
      '__call__': ScriptingHostFunction.sync((a) => _toJsString(a.firstOrNull)),
      '__ctor__': ScriptingHostFunction.sync((a) => _toJsString(a.firstOrNull)),
      'fromCharCode': ScriptingHostFunction.sync(
        (a) => String.fromCharCodes([for (final c in a) _toNum(c).toInt() & 0xFFFF]),
      ),
      'fromCodePoint': ScriptingHostFunction.sync(
        (a) => String.fromCharCodes([for (final c in a) _toNum(c).toInt()]),
      ),
      'raw': ScriptingHostFunction.sync((a) {
        if (a.isEmpty) return '';
        final first = a[0];
        final rawList = first is List
            ? first
            : (first is Map && first['raw'] is List ? first['raw'] as List : const <Object?>[]);
        final sb = StringBuffer();
        for (var i = 0; i < rawList.length; i++) {
          sb.write(_toJsString(rawList[i]));
          if (i + 1 < a.length) sb.write(_toJsString(a[i + 1]));
        }
        return sb.toString();
      }),
    });
    env.define('Boolean', ScriptingHostFunction.sync((a) => _isTruthy(a.firstOrNull)));
    env.define('Symbol', <String, Object?>{
      '__call__': ScriptingHostFunction.sync((a) => 'Symbol(${a.firstOrNull ?? ''})'),
      'iterator': 'Symbol(Symbol.iterator)',
      'asyncIterator': 'Symbol(Symbol.asyncIterator)',
      'toStringTag': 'Symbol(Symbol.toStringTag)',
      'for': ScriptingHostFunction.sync((a) => 'Symbol(${a.firstOrNull ?? ''})'),
    });
    env.define('parseInt', ScriptingHostFunction.sync((a) => _jsParseInt(a.firstOrNull, a.length > 1 ? a[1] : null)));
    env.define('parseFloat', ScriptingHostFunction.sync((a) => _jsParseFloat(a.firstOrNull)));
    env.define('isNaN', ScriptingHostFunction.sync((a) {
      final v = _toNum(a.firstOrNull);
      return v is double && v.isNaN;
    }));
    env.define('isFinite', ScriptingHostFunction.sync((a) => _toNum(a.firstOrNull).isFinite));
    env.define('encodeURIComponent', ScriptingHostFunction.sync(
      (a) => Uri.encodeComponent(a.firstOrNull?.toString() ?? ''),
    ));
    env.define('decodeURIComponent', ScriptingHostFunction.sync(
      (a) => Uri.decodeComponent(a.firstOrNull?.toString() ?? ''),
    ));
    env.define('encodeURI', ScriptingHostFunction.sync(
      (a) => Uri.encodeFull(a.firstOrNull?.toString() ?? ''),
    ));
    env.define('decodeURI', ScriptingHostFunction.sync(
      (a) => Uri.decodeFull(a.firstOrNull?.toString() ?? ''),
    ));
    env.define('btoa', ScriptingHostFunction.sync(
      (a) => base64Encode(utf8.encode(a.firstOrNull?.toString() ?? '')),
    ));
    env.define('atob', ScriptingHostFunction.sync(
      (a) => utf8.decode(base64Decode(a.firstOrNull?.toString().trim() ?? ''), allowMalformed: true),
    ));
    env.define('structuredClone', ScriptingHostFunction.sync((a) => _deepCloneValue(a.firstOrNull)));
    env.define('queueMicrotask', ScriptingHostFunction.sync((a) {
      if (a.isNotEmpty && a.first is ScriptingCallable && !_disposed) {
        final cb = a.first as ScriptingCallable;
        scheduleMicrotask(() {
          if (!_disposed) unawaited(invokeCallback(cb));
        });
      }
      return null;
    }));

    // Standard JS Built-in Constructors: RegExp, Map, Set, URL, URLSearchParams, Uint8Array,
    // TextEncoder, TextDecoder, AbortController, Intl
    env.define('RegExp', <String, Object?>{
      '__gb_builtin_type__': 'RegExp',
      '__call__': ScriptingHostFunction.sync(
        (a) => _ScRegExp(a.firstOrNull?.toString() ?? '', a.length > 1 ? (a[1]?.toString() ?? '') : ''),
      ),
      '__ctor__': ScriptingHostFunction.sync(
        (a) => _ScRegExp(a.firstOrNull?.toString() ?? '', a.length > 1 ? (a[1]?.toString() ?? '') : ''),
      ),
    });

    env.define('Map', <String, Object?>{
      '__gb_builtin_type__': 'Map',
      '__gb_jsx_tag__': 'Map',
      '__ctor__': ScriptingHostFunction.sync((a) => _createJsMap(a.firstOrNull)),
    });

    env.define('Set', <String, Object?>{
      '__gb_builtin_type__': 'Set',
      '__ctor__': ScriptingHostFunction.sync((a) => _createJsSet(a.firstOrNull)),
    });

    env.define('URLSearchParams', <String, Object?>{
      '__gb_builtin_type__': 'URLSearchParams',
      '__ctor__': ScriptingHostFunction.sync((a) => _createUrlSearchParams(a.firstOrNull)),
    });

    env.define('URL', <String, Object?>{
      '__gb_builtin_type__': 'URL',
      '__ctor__': ScriptingHostFunction.sync((a) => _createUrlObject(
            a.firstOrNull?.toString() ?? '',
            a.length > 1 ? a[1]?.toString() : null,
          )),
    });

    env.define('Uint8Array', <String, Object?>{
      '__gb_builtin_type__': 'Uint8Array',
      'from': ScriptingHostFunction.sync((a) => _createUint8Array(a.firstOrNull)),
      'of': ScriptingHostFunction.sync((a) => _createUint8Array(a)),
      '__ctor__': ScriptingHostFunction.sync((a) => _createUint8Array(a.firstOrNull)),
    });

    env.define('TextEncoder', <String, Object?>{
      '__ctor__': ScriptingHostFunction.sync((_) => <String, Object?>{
            'encoding': 'utf-8',
            'encode': ScriptingHostFunction.sync(
              (a) => _createUint8Array(utf8.encode(a.firstOrNull?.toString() ?? '')),
            ),
          }),
    });

    env.define('TextDecoder', <String, Object?>{
      '__ctor__': ScriptingHostFunction.sync((_) => <String, Object?>{
            'encoding': 'utf-8',
            'decode': ScriptingHostFunction.sync((a) {
              final raw = a.firstOrNull;
              final list = _extractIterable(raw);
              if (list == null) return '';
              final bytes = <int>[for (final b in list) (_toNum(b).toInt() & 0xFF)];
              return utf8.decode(bytes, allowMalformed: true);
            }),
          }),
    });

    env.define('AbortController', _buildAbortControllerCtor());
    env.define('AbortSignal', _buildAbortSignalNamespace());

    env.define('BigInt', <String, Object?>{
      '__gb_builtin_type__': 'BigInt',
      '__call__': ScriptingHostFunction.sync((a) {
        final v = a.firstOrNull;
        if (v is int) return v;
        if (v is num) return v.toInt();
        if (v is String) {
          final clean = v.trim();
          if (clean.startsWith('0x') || clean.startsWith('0X')) {
            return int.tryParse(clean.substring(2), radix: 16) ?? 0;
          }
          return int.tryParse(clean) ?? 0;
        }
        return 0;
      }),
      'asUintN': ScriptingHostFunction.sync((a) {
        final bits = a.isNotEmpty ? _toNum(a[0]).toInt().clamp(1, 63) : 64;
        final v = a.length > 1 ? _toNum(a[1]).toInt() : 0;
        return bits >= 63 ? v : (v & ((1 << bits) - 1));
      }),
      'asIntN': ScriptingHostFunction.sync((a) {
        final bits = a.isNotEmpty ? _toNum(a[0]).toInt().clamp(1, 63) : 64;
        final v = a.length > 1 ? _toNum(a[1]).toInt() : 0;
        if (bits >= 63) return v;
        final mask = (1 << bits) - 1;
        final masked = v & mask;
        return (masked & (1 << (bits - 1))) != 0 ? masked - (1 << bits) : masked;
      }),
    });

    env.define('DataView', <String, Object?>{
      '__gb_builtin_type__': 'DataView',
      '__ctor__': ScriptingHostFunction.sync((args) {
        final rawBuf = args.firstOrNull;
        final List<int> bytes = (rawBuf is Map && rawBuf['__gb_uint8__'] is List<int>)
            ? rawBuf['__gb_uint8__'] as List<int>
            : (rawBuf is List<int> ? rawBuf : <int>[]);
        final byteOffset = args.length > 1 ? _toNum(args[1]).toInt().clamp(0, bytes.length) : 0;
        final byteLength = args.length > 2
            ? _toNum(args[2]).toInt().clamp(0, bytes.length - byteOffset)
            : bytes.length - byteOffset;
        int at(int off) {
          final idx = byteOffset + off;
          return (idx >= 0 && idx < bytes.length) ? (bytes[idx] & 0xFF) : 0;
        }

        void put(int off, int val) {
          final idx = byteOffset + off;
          if (idx >= 0 && idx < bytes.length) bytes[idx] = val & 0xFF;
        }

        return <String, Object?>{
          'buffer': rawBuf,
          'byteOffset': byteOffset,
          'byteLength': byteLength,
          'getUint8': ScriptingHostFunction.sync((a) => at(a.isNotEmpty ? _toNum(a[0]).toInt() : 0)),
          'setUint8': ScriptingHostFunction.sync((a) {
            put(a.isNotEmpty ? _toNum(a[0]).toInt() : 0, a.length > 1 ? _toNum(a[1]).toInt() : 0);
            return null;
          }),
          'getUint16': ScriptingHostFunction.sync((a) {
            final o = a.isNotEmpty ? _toNum(a[0]).toInt() : 0;
            final le = a.length > 1 && _isTruthy(a[1]);
            return le ? (at(o) | (at(o + 1) << 8)) : ((at(o) << 8) | at(o + 1));
          }),
          'setUint16': ScriptingHostFunction.sync((a) {
            final o = a.isNotEmpty ? _toNum(a[0]).toInt() : 0;
            final v = a.length > 1 ? _toNum(a[1]).toInt() : 0;
            final le = a.length > 2 && _isTruthy(a[2]);
            if (le) {
              put(o, v & 0xFF);
              put(o + 1, (v >> 8) & 0xFF);
            } else {
              put(o, (v >> 8) & 0xFF);
              put(o + 1, v & 0xFF);
            }
            return null;
          }),
          'getUint32': ScriptingHostFunction.sync((a) {
            final o = a.isNotEmpty ? _toNum(a[0]).toInt() : 0;
            final le = a.length > 1 && _isTruthy(a[1]);
            return le
                ? (at(o) | (at(o + 1) << 8) | (at(o + 2) << 16) | (at(o + 3) << 24))
                : ((at(o) << 24) | (at(o + 1) << 16) | (at(o + 2) << 8) | at(o + 3));
          }),
          'setUint32': ScriptingHostFunction.sync((a) {
            final o = a.isNotEmpty ? _toNum(a[0]).toInt() : 0;
            final v = a.length > 1 ? _toNum(a[1]).toInt() : 0;
            final le = a.length > 2 && _isTruthy(a[2]);
            if (le) {
              put(o, v & 0xFF);
              put(o + 1, (v >> 8) & 0xFF);
              put(o + 2, (v >> 16) & 0xFF);
              put(o + 3, (v >> 24) & 0xFF);
            } else {
              put(o, (v >> 24) & 0xFF);
              put(o + 1, (v >> 16) & 0xFF);
              put(o + 2, (v >> 8) & 0xFF);
              put(o + 3, v & 0xFF);
            }
            return null;
          }),
          'getInt32': ScriptingHostFunction.sync((a) {
            final o = a.isNotEmpty ? _toNum(a[0]).toInt() : 0;
            final le = a.length > 1 && _isTruthy(a[1]);
            final u = le
                ? (at(o) | (at(o + 1) << 8) | (at(o + 2) << 16) | (at(o + 3) << 24))
                : ((at(o) << 24) | (at(o + 1) << 16) | (at(o + 2) << 8) | at(o + 3));
            return u >= 0x80000000 ? u - 0x100000000 : u;
          }),
        };
      }),
    });

    // Official iOS 26 / Scripting `UIGlass` material descriptor
    Map<String, Object?> makeUiGlass(String style, {Object? tintColor, bool isInteractive = false}) {
      return <String, Object?>{
        '__gb_uiglass__': true,
        'style': style,
        if (tintColor != null) '__tint__': tintColor,
        '__interactive__': isInteractive,
        'tint': ScriptingHostFunction.sync(
          (a) => makeUiGlass(style, tintColor: a.firstOrNull, isInteractive: isInteractive),
        ),
        'interactive': ScriptingHostFunction.sync(
          (a) => makeUiGlass(style, tintColor: tintColor, isInteractive: a.isEmpty ? true : _isTruthy(a.first)),
        ),
      };
    }

    final uiGlassObj = <String, Object?>{
      'regular': ScriptingHostFunction.sync((_) => makeUiGlass('regular')),
      'clear': ScriptingHostFunction.sync((_) => makeUiGlass('clear')),
      'identity': ScriptingHostFunction.sync((_) => makeUiGlass('identity')),
      'tinted': ScriptingHostFunction.sync((a) => makeUiGlass('regular', tintColor: a.firstOrNull)),
    };
    env.define('UIGlass', uiGlassObj);

    env.define('ArrayBuffer', <String, Object?>{
      '__gb_builtin_type__': 'ArrayBuffer',
      'isView': ScriptingHostFunction.sync((a) => a.firstOrNull is Map && (a.firstOrNull as Map).containsKey('__gb_uint8__')),
      '__ctor__': ScriptingHostFunction.sync((a) => _createUint8Array(a.isNotEmpty ? _toNum(a.first).toInt().clamp(0, 1 << 20) : 0)),
    });
    env.define('Float32Array', <String, Object?>{
      '__gb_builtin_type__': 'Float32Array',
      'from': ScriptingHostFunction.sync((a) => _extractIterable(a.firstOrNull)?.map((e) => _toNum(e).toDouble()).toList() ?? <double>[]),
      '__ctor__': ScriptingHostFunction.sync((a) {
        final raw = a.firstOrNull;
        if (raw is num) return List<double>.filled(raw.toInt().clamp(0, 1 << 18), 0.0);
        return _extractIterable(raw)?.map((e) => _toNum(e).toDouble()).toList() ?? <double>[];
      }),
    });
    env.define('Float64Array', <String, Object?>{
      '__gb_builtin_type__': 'Float64Array',
      'from': ScriptingHostFunction.sync((a) => _extractIterable(a.firstOrNull)?.map((e) => _toNum(e).toDouble()).toList() ?? <double>[]),
      '__ctor__': ScriptingHostFunction.sync((a) {
        final raw = a.firstOrNull;
        if (raw is num) return List<double>.filled(raw.toInt().clamp(0, 1 << 18), 0.0);
        return _extractIterable(raw)?.map((e) => _toNum(e).toDouble()).toList() ?? <double>[];
      }),
    });
    env.define('Int32Array', <String, Object?>{
      '__gb_builtin_type__': 'Int32Array',
      'BYTES_PER_ELEMENT': 4,
      'from': ScriptingHostFunction.sync((a) => _extractIterable(a.firstOrNull)?.map((e) => _toInt32(_toNum(e))).toList() ?? <int>[]),
      '__ctor__': ScriptingHostFunction.sync((a) {
        final raw = a.firstOrNull;
        if (raw is num) return List<int>.filled(raw.toInt().clamp(0, 1 << 18), 0);
        return _extractIterable(raw)?.map((e) => _toInt32(_toNum(e))).toList() ?? <int>[];
      }),
    });
    env.define('Uint32Array', <String, Object?>{
      '__gb_builtin_type__': 'Uint32Array',
      'BYTES_PER_ELEMENT': 4,
      'from': ScriptingHostFunction.sync((a) => _extractIterable(a.firstOrNull)?.map((e) => _toNum(e).toInt() & 0xFFFFFFFF).toList() ?? <int>[]),
      '__ctor__': ScriptingHostFunction.sync((a) {
        final raw = a.firstOrNull;
        if (raw is num) return List<int>.filled(raw.toInt().clamp(0, 1 << 18), 0);
        return _extractIterable(raw)?.map((e) => _toNum(e).toInt() & 0xFFFFFFFF).toList() ?? <int>[];
      }),
    });
    env.define('Uint16Array', <String, Object?>{
      '__gb_builtin_type__': 'Uint16Array',
      'BYTES_PER_ELEMENT': 2,
      'from': ScriptingHostFunction.sync((a) => _extractIterable(a.firstOrNull)?.map((e) => _toNum(e).toInt() & 0xFFFF).toList() ?? <int>[]),
      '__ctor__': ScriptingHostFunction.sync((a) {
        final raw = a.firstOrNull;
        if (raw is num) return List<int>.filled(raw.toInt().clamp(0, 1 << 18), 0);
        return _extractIterable(raw)?.map((e) => _toNum(e).toInt() & 0xFFFF).toList() ?? <int>[];
      }),
    });
    env.define('Int16Array', <String, Object?>{
      '__gb_builtin_type__': 'Int16Array',
      'BYTES_PER_ELEMENT': 2,
      'from': ScriptingHostFunction.sync((a) => _extractIterable(a.firstOrNull)?.map((e) {
            final v = _toNum(e).toInt() & 0xFFFF;
            return v >= 0x8000 ? v - 0x10000 : v;
          }).toList() ?? <int>[]),
      '__ctor__': ScriptingHostFunction.sync((a) {
        final raw = a.firstOrNull;
        if (raw is num) return List<int>.filled(raw.toInt().clamp(0, 1 << 18), 0);
        return _extractIterable(raw)?.map((e) {
              final v = _toNum(e).toInt() & 0xFFFF;
              return v >= 0x8000 ? v - 0x10000 : v;
            }).toList() ?? <int>[];
      }),
    });
    env.define('Int8Array', <String, Object?>{
      '__gb_builtin_type__': 'Int8Array',
      'BYTES_PER_ELEMENT': 1,
      'from': ScriptingHostFunction.sync((a) => _extractIterable(a.firstOrNull)?.map((e) {
            final v = _toNum(e).toInt() & 0xFF;
            return v >= 0x80 ? v - 0x100 : v;
          }).toList() ?? <int>[]),
      '__ctor__': ScriptingHostFunction.sync((a) {
        final raw = a.firstOrNull;
        if (raw is num) return List<int>.filled(raw.toInt().clamp(0, 1 << 18), 0);
        return _extractIterable(raw)?.map((e) {
              final v = _toNum(e).toInt() & 0xFF;
              return v >= 0x80 ? v - 0x100 : v;
            }).toList() ?? <int>[];
      }),
    });
    env.define('Uint8ClampedArray', <String, Object?>{
      '__gb_builtin_type__': 'Uint8ClampedArray',
      'BYTES_PER_ELEMENT': 1,
      'from': ScriptingHostFunction.sync((a) => _createUint8Array(a.firstOrNull)),
      '__ctor__': ScriptingHostFunction.sync((a) => _createUint8Array(a.firstOrNull)),
    });

    env.define('Intl', <String, Object?>{
      'NumberFormat': <String, Object?>{
        '__call__': ScriptingHostFunction.sync((a) => _createIntlNumberFormat(a)),
        '__ctor__': ScriptingHostFunction.sync((a) => _createIntlNumberFormat(a)),
      },
      'DateTimeFormat': <String, Object?>{
        '__call__': ScriptingHostFunction.sync((a) => _createIntlDateTimeFormat(a)),
        '__ctor__': ScriptingHostFunction.sync((a) => _createIntlDateTimeFormat(a)),
      },
    });

    // Standard Web & Scripting Fetch/Network classes: Headers, FormData, Blob, Request, Response, WebSocket
    env.define('FormData', <String, Object?>{
      '__gb_builtin_type__': 'FormData',
      '__ctor__': ScriptingHostFunction.sync((_) => createJsFormData()),
    });

    env.define('Blob', <String, Object?>{
      '__gb_builtin_type__': 'Blob',
      '__ctor__': ScriptingHostFunction.sync((a) => _createJsBlob(a)),
    });

    env.define('Request', <String, Object?>{
      '__gb_builtin_type__': 'Request',
      '__ctor__': ScriptingHostFunction.sync((a) => _createJsRequest(a)),
    });

    env.define('Response', <String, Object?>{
      '__gb_builtin_type__': 'Response',
      'json': ScriptingHostFunction.sync((a) {
        final payload = a.isNotEmpty ? jsonEncode(_toJsonSafe(a[0])) : 'null';
        final init = a.length > 1 && a[1] is Map
            ? Map<String, Object?>.from(a[1] as Map)
            : <String, Object?>{};
        final headers = createJsHeaders(init['headers']);
        (headers['set'] as ScriptingCallable).callSync(['content-type', 'application/json; charset=utf-8']);
        init['headers'] = headers;
        return _createJsResponse([payload, init]);
      }),
      '__ctor__': ScriptingHostFunction.sync((a) => _createJsResponse(a)),
    });

    if (!env.hasLocal('WebSocket')) {
      env.define('WebSocket', <String, Object?>{
        '__gb_builtin_type__': 'WebSocket',
        'CONNECTING': 0,
        'OPEN': 1,
        'CLOSING': 2,
        'CLOSED': 3,
        '__ctor__': ScriptingHostFunction.sync((a) => _createFallbackWebSocket(a)),
      });
    }

    // Dynamic `import(...)` and `import.meta`
    env.define('import', <String, Object?>{
      'meta': <String, Object?>{
        'url': 'file:///$entryFile',
      },
      '__call__': ScriptingHostFunction.async((a) async {
        final spec = a.firstOrNull?.toString().trim() ?? '';
        if (_isBuiltinModule(spec)) {
          return _scriptingExports();
        }
        final resolved = _resolveModulePath(spec, entryFile);
        if (resolved == null) return <String, Object?>{};
        return _loadModuleAsync(resolved);
      }),
    });

    // Safe auto-cleaned Timers (supporting official Scripting variadic callback args + Node compat)
    env.define('setTimeout', ScriptingHostFunction.sync((args) {
      if (args.isEmpty || args.first is! ScriptingCallable || _disposed) return 0;
      _ensureTimerCapacity();
      final cb = args.first as ScriptingCallable;
      final ms = args.length > 1 ? _toNum(args[1]).toInt().clamp(0, 3600000) : 0;
      final extra = args.length > 2 ? args.sublist(2) : const <Object?>[];
      final id = _nextTimerId++;
      _timers[id] = Timer(Duration(milliseconds: ms), () {
        _timers.remove(id);
        if (!_disposed) unawaited(invokeCallback(cb, extra));
      });
      return id;
    }));
    env.define('clearTimeout', ScriptingHostFunction.sync((args) {
      final raw = args.firstOrNull;
      final id = raw is Map && raw['__gb_timer_id__'] is int
          ? raw['__gb_timer_id__'] as int
          : _toNum(raw).toInt();
      _timers.remove(id)?.cancel();
      return null;
    }));
    env.define('setInterval', ScriptingHostFunction.sync((args) {
      if (args.isEmpty || args.first is! ScriptingCallable || _disposed) return 0;
      _ensureTimerCapacity();
      final cb = args.first as ScriptingCallable;
      final ms = args.length > 1 ? _toNum(args[1]).toInt().clamp(16, 3600000) : 1000;
      final extra = args.length > 2 ? args.sublist(2) : const <Object?>[];
      final id = _nextTimerId++;
      _timers[id] = Timer.periodic(Duration(milliseconds: ms), (_) {
        if (!_disposed) unawaited(invokeCallback(cb, extra));
      });
      return id;
    }));
    env.define('clearInterval', ScriptingHostFunction.sync((args) {
      final raw = args.firstOrNull;
      final id = raw is Map && raw['__gb_timer_id__'] is int
          ? raw['__gb_timer_id__'] as int
          : _toNum(raw).toInt();
      _timers.remove(id)?.cancel();
      return null;
    }));
    env.define('setImmediate', ScriptingHostFunction.sync((args) {
      if (args.isEmpty || args.first is! ScriptingCallable || _disposed) return <String, Object?>{'__gb_timer_id__': 0};
      _ensureTimerCapacity();
      final cb = args.first as ScriptingCallable;
      final extra = args.length > 1 ? args.sublist(1) : const <Object?>[];
      final id = _nextTimerId++;
      _timers[id] = Timer(Duration.zero, () {
        _timers.remove(id);
        if (!_disposed) unawaited(invokeCallback(cb, extra));
      });
      return <String, Object?>{
        '__gb_timer_id__': id,
        'ref': ScriptingHostFunction.sync((_) => null),
        'unref': ScriptingHostFunction.sync((_) => null),
      };
    }));
    env.define('clearImmediate', ScriptingHostFunction.sync((args) {
      final raw = args.firstOrNull;
      final id = raw is Map && raw['__gb_timer_id__'] is int
          ? raw['__gb_timer_id__'] as int
          : _toNum(raw).toInt();
      _timers.remove(id)?.cancel();
      return null;
    }));
    env.define('queueMicrotask', ScriptingHostFunction.sync((args) {
      if (args.isEmpty || args.first is! ScriptingCallable || _disposed) return null;
      final cb = args.first as ScriptingCallable;
      scheduleMicrotask(() {
        if (!_disposed) unawaited(invokeCallback(cb));
      });
      return null;
    }));
    env.define('process', _buildProcessObject());

    Map<String, Object?> makeErrorType(String name) => <String, Object?>{
          '__gb_builtin_type__': 'Error',
          '__call__': ScriptingHostFunction.sync((a) => <String, Object?>{
                '__gb_error__': true,
                'name': name,
                'message': a.firstOrNull?.toString() ?? '',
              }),
          '__ctor__': ScriptingHostFunction.sync((a) => <String, Object?>{
                '__gb_error__': true,
                'name': name,
                'message': a.firstOrNull?.toString() ?? '',
              }),
        };

    env.define('Error', makeErrorType('Error'));
    env.define('TypeError', makeErrorType('TypeError'));
    env.define('RangeError', makeErrorType('RangeError'));
    env.define('SyntaxError', makeErrorType('SyntaxError'));
    env.define('ReferenceError', makeErrorType('ReferenceError'));
    env.define('URIError', makeErrorType('URIError'));
    env.define('NaN', double.nan);
    env.define('Infinity', double.infinity);

    // Expose globalThis / window / self referencing the global scope map
    env.define('globalThis', env.values);
    env.define('window', env.values);
    env.define('self', env.values);

    return env;
  }

  Map<String, Object?> _createCancelTokenObject() {
    var cancelled = false;
    final listeners = <ScriptingCallable>[];
    return <String, Object?>{
      'isCancelled': false,
      'reason': null,
      '__gb_getters__': <String, ScriptingCallable>{
        'isCancelled': ScriptingHostFunction.sync((_) => cancelled),
      },
      'cancel': ScriptingHostFunction.sync((a) {
        if (cancelled) return null;
        cancelled = true;
        final reason = a.isNotEmpty ? a[0] : 'Cancelled';
        for (final fn in List<ScriptingCallable>.of(listeners)) {
          fn.callSync([reason]);
        }
        return null;
      }),
      'onCancel': ScriptingHostFunction.sync((a) {
        if (a.isNotEmpty && a[0] is ScriptingCallable) {
          final fn = a[0] as ScriptingCallable;
          if (cancelled) {
            fn.callSync(const ['Cancelled']);
          } else {
            listeners.add(fn);
          }
        }
        return null;
      }),
      'throwIfCancelled': ScriptingHostFunction.sync((_) {
        if (cancelled) throw StateError('CancelError: Operation cancelled');
        return null;
      }),
    };
  }

  Map<String, Object?> _buildGestureObject(String kind) {
    late final Map<String, Object?> g;
    g = <String, Object?>{
      'kind': kind,
      'onChanged': ScriptingHostFunction.sync((_) => g),
      'onEnded': ScriptingHostFunction.sync((_) => g),
      'updating': ScriptingHostFunction.sync((_) => g),
      'simultaneously': ScriptingHostFunction.sync((_) => g),
      'sequenced': ScriptingHostFunction.sync((_) => g),
      'exclusively': ScriptingHostFunction.sync((_) => g),
    };
    return g;
  }

  Map<String, Object?> _buildStreamStubCtor(String name) => <String, Object?>{
        '__ctor__': ScriptingHostFunction.sync((_) => <String, Object?>{
              '__gb_stream__': name,
              'locked': false,
              'getReader': ScriptingHostFunction.sync((_) => <String, Object?>{
                    'read': ScriptingHostFunction.async((_) async => const <String, Object?>{'done': true, 'value': null}),
                    'cancel': ScriptingHostFunction.async((_) async => null),
                    'releaseLock': ScriptingHostFunction.sync((_) => null),
                  }),
              'getWriter': ScriptingHostFunction.sync((_) => <String, Object?>{
                    'write': ScriptingHostFunction.async((_) async => null),
                    'close': ScriptingHostFunction.async((_) async => null),
                    'abort': ScriptingHostFunction.async((_) async => null),
                    'releaseLock': ScriptingHostFunction.sync((_) => null),
                  }),
              'cancel': ScriptingHostFunction.async((_) async => null),
              'close': ScriptingHostFunction.async((_) async => null),
              'pipeThrough': ScriptingHostFunction.sync((a) => a.firstOrNull),
              'pipeTo': ScriptingHostFunction.async((_) async => null),
            }),
      };

  Map<String, Object?> _createModifiersChain() {
    final ops = <Map<String, Object?>>[];
    final chain = <String, Object?>{
      '__gb_modifiers_chain__': true,
      '__gb_modifiers_ops__': ops,
    };
    return chain;
  }

  Map<String, Object?> _buildAnimationNamespace() {
    Map<String, Object?> makeAnim(String kind, [Map<String, Object?>? params]) {
      final spec = <String, Object?>{'kind': kind, ...?params};
      spec['delay'] = ScriptingHostFunction.sync((a) {
        spec['delay'] = a.isNotEmpty ? _toNum(a[0]).toDouble() : 0.0;
        return spec;
      });
      spec['speed'] = ScriptingHostFunction.sync((a) {
        spec['speed'] = a.isNotEmpty ? _toNum(a[0]).toDouble() : 1.0;
        return spec;
      });
      spec['repeatCount'] = ScriptingHostFunction.sync((a) {
        spec['repeatCount'] = a.isNotEmpty ? _toNum(a[0]).toInt() : 1;
        return spec;
      });
      spec['repeatForever'] = ScriptingHostFunction.sync((a) {
        spec['repeatForever'] = true;
        return spec;
      });
      return spec;
    }

    return <String, Object?>{
      'default': makeAnim('default'),
      'easeIn': ScriptingHostFunction.sync((a) => makeAnim('easeIn', {'duration': a.isNotEmpty ? _toNum(a[0]).toDouble() : 0.3})),
      'easeOut': ScriptingHostFunction.sync((a) => makeAnim('easeOut', {'duration': a.isNotEmpty ? _toNum(a[0]).toDouble() : 0.3})),
      'easeInOut': ScriptingHostFunction.sync((a) => makeAnim('easeInOut', {'duration': a.isNotEmpty ? _toNum(a[0]).toDouble() : 0.3})),
      'linear': ScriptingHostFunction.sync((a) => makeAnim('linear', {'duration': a.isNotEmpty ? _toNum(a[0]).toDouble() : 0.3})),
      'spring': ScriptingHostFunction.sync((a) => makeAnim('spring', a.isNotEmpty && a[0] is Map ? Map<String, Object?>.from(a[0] as Map) : null)),
      'bouncy': ScriptingHostFunction.sync((a) => makeAnim('bouncy')),
      'smooth': ScriptingHostFunction.sync((a) => makeAnim('smooth')),
      'snappy': ScriptingHostFunction.sync((a) => makeAnim('snappy')),
      'interactiveSpring': ScriptingHostFunction.sync((a) => makeAnim('interactiveSpring')),
      'interpolatingSpring': ScriptingHostFunction.sync((a) => makeAnim('interpolatingSpring')),
      'timingCurve': ScriptingHostFunction.sync((a) => makeAnim('timingCurve')),
    };
  }

  Map<String, Object?> _buildTransitionNamespace() => <String, Object?>{
        'opacity': const <String, Object?>{'kind': 'opacity'},
        'scale': ScriptingHostFunction.sync((a) => <String, Object?>{'kind': 'scale', 'scale': a.isNotEmpty ? _toNum(a[0]).toDouble() : 0.9}),
        'slide': const <String, Object?>{'kind': 'slide'},
        'identity': const <String, Object?>{'kind': 'identity'},
        'move': ScriptingHostFunction.sync((a) => <String, Object?>{'kind': 'move', 'edge': a.firstOrNull?.toString() ?? 'bottom'}),
        'offset': ScriptingHostFunction.sync((a) => <String, Object?>{'kind': 'offset'}),
        'push': ScriptingHostFunction.sync((a) => <String, Object?>{'kind': 'push', 'edge': a.firstOrNull?.toString() ?? 'trailing'}),
        'asymmetric': ScriptingHostFunction.sync((a) => <String, Object?>{'kind': 'asymmetric'}),
        'combine': ScriptingHostFunction.sync((a) => <String, Object?>{'kind': 'combine'}),
      };

  Map<String, Object?> _buildAbortSignalNamespace() => <String, Object?>{
        'abort': ScriptingHostFunction.sync((a) => <String, Object?>{
              'aborted': true,
              'reason': a.firstOrNull ?? 'AbortError',
              'addEventListener': ScriptingHostFunction.sync((_) => null),
              'removeEventListener': ScriptingHostFunction.sync((_) => null),
            }),
        'timeout': ScriptingHostFunction.sync((a) {
          final ms = a.isNotEmpty ? _toNum(a.first).toInt().clamp(0, 3600000) : 0;
          final listeners = <ScriptingCallable>[];
          final signal = <String, Object?>{
            'aborted': false,
            'reason': null,
            'addEventListener': ScriptingHostFunction.sync((l) {
              if (l.length > 1 && l[1] is ScriptingCallable) {
                listeners.add(l[1] as ScriptingCallable);
              }
              return null;
            }),
            'removeEventListener': ScriptingHostFunction.sync((l) {
              if (l.length > 1) listeners.remove(l[1]);
              return null;
            }),
          };
          _ensureTimerCapacity();
          final id = _nextTimerId++;
          _timers[id] = Timer(Duration(milliseconds: ms), () {
            _timers.remove(id);
            signal['aborted'] = true;
            signal['reason'] = 'TimeoutError';
            for (final fn in List<ScriptingCallable>.of(listeners)) {
              if (!_disposed) fn.callSync(const []);
            }
          });
          return signal;
        }),
      };

  Map<String, Object?> _buildProcessObject() => <String, Object?>{
        'env': <String, Object?>{'NODE_ENV': 'production'},
        'platform': 'darwin',
        'version': 'v22.0.0',
        'versions': const <String, Object?>{'node': '22.0.0', 'scripting': '3.1.0'},
        'cwd': ScriptingHostFunction.sync((_) => '/'),
        'nextTick': ScriptingHostFunction.sync((args) {
          if (args.isEmpty || args.first is! ScriptingCallable || _disposed) return null;
          final cb = args.first as ScriptingCallable;
          final extra = args.length > 1 ? args.sublist(1) : const <Object?>[];
          scheduleMicrotask(() {
            if (!_disposed) unawaited(invokeCallback(cb, extra));
          });
          return null;
        }),
        'exit': ScriptingHostFunction.sync((_) {
          _exited = true;
          onExitRequested?.call();
          return null;
        }),
      };

  Map<String, Object?>? _resolveNodeCompatModule(String spec) {
    final clean = spec.startsWith('node:') ? spec.substring(5) : spec;
    switch (clean) {
      case 'timers':
        return <String, Object?>{
          'setTimeout': ScriptingHostFunction.sync((args) {
            final id = (_globalEnv.get('setTimeout') as ScriptingCallable).callSync(args);
            return <String, Object?>{
              '__gb_timer_id__': id,
              'ref': ScriptingHostFunction.sync((_) => null),
              'unref': ScriptingHostFunction.sync((_) => null),
            };
          }),
          'clearTimeout': _globalEnv.get('clearTimeout'),
          'setInterval': ScriptingHostFunction.sync((args) {
            final id = (_globalEnv.get('setInterval') as ScriptingCallable).callSync(args);
            return <String, Object?>{
              '__gb_timer_id__': id,
              'ref': ScriptingHostFunction.sync((_) => null),
              'unref': ScriptingHostFunction.sync((_) => null),
            };
          }),
          'clearInterval': _globalEnv.get('clearInterval'),
          'setImmediate': _globalEnv.get('setImmediate'),
          'clearImmediate': _globalEnv.get('clearImmediate'),
        };
      case 'timers/promises':
        return <String, Object?>{
          'setTimeout': ScriptingHostFunction.async((args) async {
            final ms = args.isNotEmpty ? _toNum(args[0]).toInt().clamp(0, 600000) : 0;
            final val = args.length > 1 ? args[1] : null;
            await Future<void>.delayed(Duration(milliseconds: ms));
            return val;
          }),
          'setImmediate': ScriptingHostFunction.async((args) async {
            await Future<void>.delayed(Duration.zero);
            return args.isNotEmpty ? args[0] : null;
          }),
          'scheduler': <String, Object?>{
            'wait': ScriptingHostFunction.async((args) async {
              final ms = args.isNotEmpty ? _toNum(args[0]).toInt().clamp(0, 600000) : 0;
              await Future<void>.delayed(Duration(milliseconds: ms));
              return null;
            }),
            'yield': ScriptingHostFunction.async((_) async {
              await Future<void>.delayed(Duration.zero);
              return null;
            }),
          },
        };
      case 'process':
        final proc = _buildProcessObject();
        return <String, Object?>{'default': proc, ...proc};
      case 'path':
        final p = _globalEnv.get('Path');
        if (p is Map<String, Object?>) return <String, Object?>{'default': p, ...p};
        return const <String, Object?>{};
      case 'url':
        return <String, Object?>{
          'URL': _globalEnv.get('URL'),
          'URLSearchParams': _globalEnv.get('URLSearchParams'),
        };
      case 'crypto':
        final c = _globalEnv.get('Crypto');
        if (c is Map<String, Object?>) return <String, Object?>{'default': c, ...c};
        return const <String, Object?>{};
      case 'events':
        return <String, Object?>{
          'EventEmitter': <String, Object?>{
            '__ctor__': ScriptingHostFunction.sync((_) {
              final map = <String, List<ScriptingCallable>>{};
              late final Map<String, Object?> emitter;
              emitter = <String, Object?>{
                'on': ScriptingHostFunction.sync((a) {
                  final ev = a.firstOrNull?.toString() ?? '';
                  if (a.length > 1 && a[1] is ScriptingCallable) {
                    map.putIfAbsent(ev, () => <ScriptingCallable>[]).add(a[1] as ScriptingCallable);
                  }
                  return emitter;
                }),
                'addListener': ScriptingHostFunction.sync((a) {
                  final ev = a.firstOrNull?.toString() ?? '';
                  if (a.length > 1 && a[1] is ScriptingCallable) {
                    map.putIfAbsent(ev, () => <ScriptingCallable>[]).add(a[1] as ScriptingCallable);
                  }
                  return emitter;
                }),
                'once': ScriptingHostFunction.sync((a) {
                  final ev = a.firstOrNull?.toString() ?? '';
                  if (a.length > 1 && a[1] is ScriptingCallable) {
                    final fn = a[1] as ScriptingCallable;
                    late ScriptingHostFunction wrapper;
                    wrapper = ScriptingHostFunction.sync((wArgs) {
                      map[ev]?.remove(wrapper);
                      return fn.callSync(wArgs);
                    });
                    map.putIfAbsent(ev, () => <ScriptingCallable>[]).add(wrapper);
                  }
                  return emitter;
                }),
                'off': ScriptingHostFunction.sync((a) {
                  final ev = a.firstOrNull?.toString() ?? '';
                  if (a.length > 1) map[ev]?.remove(a[1]);
                  return emitter;
                }),
                'removeListener': ScriptingHostFunction.sync((a) {
                  final ev = a.firstOrNull?.toString() ?? '';
                  if (a.length > 1) map[ev]?.remove(a[1]);
                  return emitter;
                }),
                'removeAllListeners': ScriptingHostFunction.sync((a) {
                  if (a.isEmpty) {
                    map.clear();
                  } else {
                    map.remove(a.first?.toString() ?? '');
                  }
                  return emitter;
                }),
                'emit': ScriptingHostFunction.sync((a) {
                  final ev = a.firstOrNull?.toString() ?? '';
                  final rest = a.length > 1 ? a.sublist(1) : const <Object?>[];
                  final list = List<ScriptingCallable>.of(map[ev] ?? const []);
                  for (final fn in list) {
                    fn.callSync(rest);
                  }
                  return list.isNotEmpty;
                }),
              };
              return emitter;
            }),
          },
        };
      case 'buffer':
        return <String, Object?>{
          'Buffer': <String, Object?>{
            'from': ScriptingHostFunction.sync((a) {
              final first = a.firstOrNull;
              final enc = a.length > 1 ? (a[1]?.toString().toLowerCase() ?? 'utf8') : 'utf8';
              if (first is String) {
                if (enc == 'base64') return _createUint8Array(base64Decode(first));
                if (enc == 'hex') {
                  final out = <int>[];
                  for (var i = 0; i + 1 < first.length; i += 2) {
                    out.add(int.tryParse(first.substring(i, i + 2), radix: 16) ?? 0);
                  }
                  return _createUint8Array(out);
                }
                return _createUint8Array(utf8.encode(first));
              }
              return _createUint8Array(first);
            }),
            'alloc': ScriptingHostFunction.sync((a) => _createUint8Array(a.isNotEmpty ? _toNum(a.first).toInt().clamp(0, 1 << 20) : 0)),
            'allocUnsafe': ScriptingHostFunction.sync((a) => _createUint8Array(a.isNotEmpty ? _toNum(a.first).toInt().clamp(0, 1 << 20) : 0)),
            'concat': ScriptingHostFunction.sync((a) {
              final list = a.isNotEmpty && a.first is List ? a.first as List : const <Object?>[];
              final merged = <int>[];
              for (final item in list) {
                if (item is Map && item['__gb_uint8__'] is List<int>) {
                  merged.addAll(item['__gb_uint8__'] as List<int>);
                } else if (item is List) {
                  merged.addAll(item.map((e) => _toNum(e).toInt() & 0xFF));
                }
              }
              return _createUint8Array(merged);
            }),
            'byteLength': ScriptingHostFunction.sync((a) {
              final first = a.firstOrNull;
              if (first is String) return utf8.encode(first).length;
              if (first is Map && first['__gb_uint8__'] is List<int>) {
                return (first['__gb_uint8__'] as List<int>).length;
              }
              return 0;
            }),
            'isBuffer': ScriptingHostFunction.sync((a) => a.firstOrNull is Map && (a.firstOrNull as Map).containsKey('__gb_uint8__')),
          },
        };
      case 'util':
        return <String, Object?>{
          'TextEncoder': _globalEnv.get('TextEncoder'),
          'TextDecoder': _globalEnv.get('TextDecoder'),
          'format': ScriptingHostFunction.sync((a) => a.map(_formatJsValue).join(' ')),
          'inspect': ScriptingHostFunction.sync((a) => _formatJsValue(a.firstOrNull)),
          'promisify': ScriptingHostFunction.sync((a) => a.firstOrNull),
        };
      case 'fs':
      case 'fs/promises':
        final fm = _globalEnv.get('FileManager');
        final fmMap = fm is Map<String, Object?> ? fm : const <String, Object?>{};
        final fsApi = <String, Object?>{
          'readFileSync': fmMap['readAsStringSync'] ?? ScriptingHostFunction.sync((_) => ''),
          'writeFileSync': fmMap['writeAsStringSync'] ?? ScriptingHostFunction.sync((_) => null),
          'existsSync': fmMap['existsSync'] ?? ScriptingHostFunction.sync((_) => false),
          'readdirSync': fmMap['readDirectorySync'] ?? ScriptingHostFunction.sync((_) => <Object?>[]),
          'mkdirSync': fmMap['createDirectorySync'] ?? ScriptingHostFunction.sync((_) => null),
          'unlinkSync': fmMap['removeSync'] ?? ScriptingHostFunction.sync((_) => null),
          'rmSync': fmMap['removeSync'] ?? ScriptingHostFunction.sync((_) => null),
          'statSync': fmMap['statSync'] ?? ScriptingHostFunction.sync((_) => const <String, Object?>{'size': 0}),
          'readFile': fmMap['readAsString'] ?? ScriptingHostFunction.async((_) async => ''),
          'writeFile': fmMap['writeAsString'] ?? ScriptingHostFunction.async((_) async => null),
          'readdir': fmMap['readDirectory'] ?? ScriptingHostFunction.async((_) async => <Object?>[]),
          'mkdir': fmMap['createDirectory'] ?? ScriptingHostFunction.async((_) async => null),
          'unlink': fmMap['remove'] ?? ScriptingHostFunction.async((_) async => null),
          'rm': fmMap['remove'] ?? ScriptingHostFunction.async((_) async => null),
          'stat': fmMap['stat'] ?? ScriptingHostFunction.async((_) async => const <String, Object?>{'size': 0}),
        };
        fsApi['promises'] = fsApi;
        return <String, Object?>{'default': fsApi, ...fsApi};
      case 'os':
        final osApi = <String, Object?>{
          'EOL': '\n',
          'platform': ScriptingHostFunction.sync((_) => 'darwin'),
          'arch': ScriptingHostFunction.sync((_) => 'arm64'),
          'type': ScriptingHostFunction.sync((_) => 'Darwin'),
          'release': ScriptingHostFunction.sync((_) => '24.0.0'),
          'homedir': ScriptingHostFunction.sync((_) => '/'),
          'tmpdir': ScriptingHostFunction.sync((_) => '/tmp'),
          'hostname': ScriptingHostFunction.sync((_) => 'grassbag'),
          'cpus': ScriptingHostFunction.sync((_) => const <Object?>[]),
          'totalmem': ScriptingHostFunction.sync((_) => 8 * 1024 * 1024 * 1024),
          'freemem': ScriptingHostFunction.sync((_) => 4 * 1024 * 1024 * 1024),
          'networkInterfaces': ScriptingHostFunction.sync((_) => <String, Object?>{}),
        };
        return <String, Object?>{'default': osApi, ...osApi};
      case 'querystring':
        final qsApi = <String, Object?>{
          'parse': ScriptingHostFunction.sync((a) {
            final raw = a.firstOrNull?.toString() ?? '';
            final clean = raw.startsWith('?') ? raw.substring(1) : raw;
            return Map<String, Object?>.from(Uri.splitQueryString(clean));
          }),
          'stringify': ScriptingHostFunction.sync((a) {
            if (a.isEmpty || a.first is! Map) return '';
            final m = a.first as Map;
            return m.entries
                .map((e) => '${Uri.encodeQueryComponent(e.key.toString())}=${Uri.encodeQueryComponent(e.value?.toString() ?? '')}')
                .join('&');
          }),
          'escape': ScriptingHostFunction.sync((a) => Uri.encodeQueryComponent(a.firstOrNull?.toString() ?? '')),
          'unescape': ScriptingHostFunction.sync((a) => Uri.decodeQueryComponent(a.firstOrNull?.toString() ?? '')),
        };
        return <String, Object?>{'default': qsApi, ...qsApi};
      case 'assert':
        final assertFn = ScriptingHostFunction.sync((a) {
          if (a.isEmpty || !_isTruthy(a.first)) {
            throw StateError(a.length > 1 ? a[1].toString() : 'AssertionError');
          }
          return null;
        });
        return <String, Object?>{
          'default': assertFn,
          'ok': assertFn,
          'strictEqual': ScriptingHostFunction.sync((a) {
            if (a.length >= 2 && a[0] != a[1]) {
              throw StateError(a.length > 2 ? a[2].toString() : 'AssertionError: ${a[0]} !== ${a[1]}');
            }
            return null;
          }),
          'equal': ScriptingHostFunction.sync((a) {
            if (a.length >= 2 && a[0] != a[1]) {
              throw StateError(a.length > 2 ? a[2].toString() : 'AssertionError: ${a[0]} != ${a[1]}');
            }
            return null;
          }),
        };
      case 'stream':
        final sCtor = _buildStreamStubCtor('Stream');
        return <String, Object?>{
          'Stream': sCtor,
          'Readable': sCtor,
          'Writable': sCtor,
          'Transform': sCtor,
          'PassThrough': sCtor,
          'Duplex': sCtor,
        };
      case 'string_decoder':
        return <String, Object?>{
          'StringDecoder': <String, Object?>{
            '__ctor__': ScriptingHostFunction.sync((_) => <String, Object?>{
                  'write': ScriptingHostFunction.sync((a) => _formatJsValue(a.firstOrNull)),
                  'end': ScriptingHostFunction.sync((a) => a.isNotEmpty ? _formatJsValue(a.first) : ''),
                }),
          },
        };
      case 'http':
      case 'https':
        return <String, Object?>{
          'request': ScriptingHostFunction.sync((_) => <String, Object?>{
                'on': ScriptingHostFunction.sync((_) => null),
                'write': ScriptingHostFunction.sync((_) => null),
                'end': ScriptingHostFunction.sync((_) => null),
                'destroy': ScriptingHostFunction.sync((_) => null),
              }),
          'get': ScriptingHostFunction.sync((_) => <String, Object?>{
                'on': ScriptingHostFunction.sync((_) => null),
                'end': ScriptingHostFunction.sync((_) => null),
              }),
          'createServer': ScriptingHostFunction.sync((_) => <String, Object?>{
                'listen': ScriptingHostFunction.sync((_) => null),
                'close': ScriptingHostFunction.sync((_) => null),
                'on': ScriptingHostFunction.sync((_) => null),
              }),
        };
      case 'zlib':
        return <String, Object?>{
          'gzipSync': ScriptingHostFunction.sync((a) => _createUint8Array(a.firstOrNull)),
          'gunzipSync': ScriptingHostFunction.sync((a) => _createUint8Array(a.firstOrNull)),
          'deflateSync': ScriptingHostFunction.sync((a) => _createUint8Array(a.firstOrNull)),
          'inflateSync': ScriptingHostFunction.sync((a) => _createUint8Array(a.firstOrNull)),
        };
      case 'vm':
        return <String, Object?>{
          'createContext': ScriptingHostFunction.sync((a) => a.firstOrNull is Map ? a.first : <String, Object?>{}),
          'runInNewContext': ScriptingHostFunction.sync((_) => null),
          'runInContext': ScriptingHostFunction.sync((_) => null),
          'runInThisContext': ScriptingHostFunction.sync((_) => null),
        };
      case 'module':
        return <String, Object?>{
          'createRequire': ScriptingHostFunction.sync((_) => ScriptingHostFunction.sync((_) => <String, Object?>{})),
          'builtinModules': const <String>[
            'assert', 'buffer', 'crypto', 'events', 'fs', 'fs/promises', 'http', 'https',
            'net', 'os', 'path', 'querystring', 'stream', 'string_decoder', 'timers',
            'timers/promises', 'tls', 'url', 'util', 'vm', 'zlib',
          ],
        };
      case 'net':
      case 'tls':
        Map<String, Object?> makeStubSocket() => <String, Object?>{
              'on': ScriptingHostFunction.sync((_) => null),
              'once': ScriptingHostFunction.sync((_) => null),
              'off': ScriptingHostFunction.sync((_) => null),
              'write': ScriptingHostFunction.sync((_) => false),
              'end': ScriptingHostFunction.sync((_) => null),
              'destroy': ScriptingHostFunction.sync((_) => null),
              'setNoDelay': ScriptingHostFunction.sync((_) => null),
              'setTimeout': ScriptingHostFunction.sync((_) => null),
            };
        return <String, Object?>{
          'createConnection': ScriptingHostFunction.sync((_) => makeStubSocket()),
          'connect': ScriptingHostFunction.sync((_) => makeStubSocket()),
          'isIP': ScriptingHostFunction.sync((a) {
            final s = a.firstOrNull?.toString() ?? '';
            if (RegExp(r'^(\d{1,3}\.){3}\d{1,3}$').hasMatch(s)) return 4;
            if (s.contains(':')) return 6;
            return 0;
          }),
          'Socket': <String, Object?>{'__ctor__': ScriptingHostFunction.sync((_) => makeStubSocket())},
        };
      default:
        return null;
    }
  }

  Map<String, Object?> _buildAbortControllerCtor() => <String, Object?>{
        '__ctor__': ScriptingHostFunction.sync((_) {
          final listeners = <ScriptingCallable>[];
          final signal = <String, Object?>{
            'aborted': false,
            'reason': null,
            'addEventListener': ScriptingHostFunction.sync((a) {
              if (a.length > 1 && a[1] is ScriptingCallable) {
                listeners.add(a[1] as ScriptingCallable);
              }
              return null;
            }),
            'removeEventListener': ScriptingHostFunction.sync((a) {
              if (a.length > 1) listeners.remove(a[1]);
              return null;
            }),
          };
          return <String, Object?>{
            'signal': signal,
            'abort': ScriptingHostFunction.sync((a) {
              if (signal['aborted'] == true) return null;
              signal['aborted'] = true;
              signal['reason'] = a.firstOrNull ?? 'AbortError';
              for (final fn in List<ScriptingCallable>.of(listeners)) {
                fn.callSync(const []);
              }
              return null;
            }),
          };
        }),
      };

  Map<String, Object?> _wrapDate(DateTime dt) => <String, Object?>{
        '__gb_date__': dt,
        'getTime': ScriptingHostFunction.sync((_) => dt.millisecondsSinceEpoch),
        'valueOf': ScriptingHostFunction.sync((_) => dt.millisecondsSinceEpoch),
        'getFullYear': ScriptingHostFunction.sync((_) => dt.year),
        'getMonth': ScriptingHostFunction.sync((_) => dt.month - 1),
        'getDate': ScriptingHostFunction.sync((_) => dt.day),
        'getDay': ScriptingHostFunction.sync((_) => dt.weekday % 7),
        'getHours': ScriptingHostFunction.sync((_) => dt.hour),
        'getMinutes': ScriptingHostFunction.sync((_) => dt.minute),
        'getSeconds': ScriptingHostFunction.sync((_) => dt.second),
        'getMilliseconds': ScriptingHostFunction.sync((_) => dt.millisecond),
        'toISOString': ScriptingHostFunction.sync((_) => dt.toUtc().toIso8601String()),
        'toString': ScriptingHostFunction.sync((_) => dt.toIso8601String()),
        'toLocaleTimeString': ScriptingHostFunction.sync(
          (_) => '${dt.hour.toString().padLeft(2, '0')}:${dt.minute.toString().padLeft(2, '0')}:${dt.second.toString().padLeft(2, '0')}',
        ),
        'toLocaleDateString': ScriptingHostFunction.sync(
          (_) => '${dt.year}-${dt.month.toString().padLeft(2, '0')}-${dt.day.toString().padLeft(2, '0')}',
        ),
        'toLocaleString': ScriptingHostFunction.sync(
          (_) => '${dt.year}-${dt.month.toString().padLeft(2, '0')}-${dt.day.toString().padLeft(2, '0')} '
              '${dt.hour.toString().padLeft(2, '0')}:${dt.minute.toString().padLeft(2, '0')}:${dt.second.toString().padLeft(2, '0')}',
        ),
      };

  static List<Object?>? _extractIterable(Object? raw) {
    if (raw == null) return null;
    if (raw is List) return raw.cast<Object?>();
    if (raw is Map) {
      if (raw['__gb_map__'] is Map<Object?, Object?>) {
        final m = raw['__gb_map__'] as Map<Object?, Object?>;
        return [for (final e in m.entries) <Object?>[e.key, e.value]];
      }
      if (raw['__gb_set__'] is List<Object?>) {
        return List<Object?>.from(raw['__gb_set__'] as List<Object?>);
      }
      if (raw['__gb_uint8__'] is List<int>) {
        return List<Object?>.from(raw['__gb_uint8__'] as List<int>);
      }
      if (raw['__gb_usp__'] is List<List<String>>) {
        return [for (final pair in raw['__gb_usp__'] as List<List<String>>) <Object?>[pair[0], pair[1]]];
      }
      if (raw['__gb_headers__'] is Map<String, String>) {
        final h = raw['__gb_headers__'] as Map<String, String>;
        return [for (final e in h.entries) <Object?>[e.key, e.value]];
      }
      if (raw['__gb_formdata__'] is List<List<Object?>>) {
        final f = raw['__gb_formdata__'] as List<List<Object?>>;
        return [for (final pair in f) <Object?>[pair[0], pair[1]]];
      }
    }
    return null;
  }

  /// Creates a case-insensitive Web/Scripting-standard `Headers` JS object.
  static Map<String, Object?> createJsHeaders([Object? init]) {
    final store = <String, String>{};
    if (init is Map) {
      if (init['__gb_headers__'] is Map<String, String>) {
        store.addAll(init['__gb_headers__'] as Map<String, String>);
      } else {
        init.forEach((k, v) {
          final ks = k.toString();
          if (!ks.startsWith('__gb_') && v is! ScriptingCallable) {
            store[ks.toLowerCase()] = _toJsString(v);
          }
        });
      }
    } else if (init is List) {
      for (final row in init) {
        if (row is List && row.length >= 2) {
          store[row[0].toString().toLowerCase()] = _toJsString(row[1]);
        }
      }
    }

    late final Map<String, Object?> obj;
    obj = <String, Object?>{
      '__gb_headers__': store,
      'get': ScriptingHostFunction.sync((a) {
        final k = a.firstOrNull?.toString().toLowerCase() ?? '';
        return store[k];
      }),
      'has': ScriptingHostFunction.sync((a) {
        final k = a.firstOrNull?.toString().toLowerCase() ?? '';
        return store.containsKey(k);
      }),
      'set': ScriptingHostFunction.sync((a) {
        if (a.isNotEmpty) {
          final k = a[0].toString().toLowerCase();
          final v = a.length > 1 ? _toJsString(a[1]) : '';
          store[k] = v;
        }
        return null;
      }),
      'append': ScriptingHostFunction.sync((a) {
        if (a.isNotEmpty) {
          final k = a[0].toString().toLowerCase();
          final v = a.length > 1 ? _toJsString(a[1]) : '';
          store[k] = store.containsKey(k) ? '${store[k]}, $v' : v;
        }
        return null;
      }),
      'delete': ScriptingHostFunction.sync((a) {
        if (a.isNotEmpty) store.remove(a[0].toString().toLowerCase());
        return null;
      }),
      'keys': ScriptingHostFunction.sync((_) => store.keys.toList()),
      'values': ScriptingHostFunction.sync((_) => store.values.toList()),
      'entries': ScriptingHostFunction.sync(
        (_) => <Object?>[for (final e in store.entries) <Object?>[e.key, e.value]],
      ),
      'forEach': ScriptingHostFunction.sync((a) {
        final fn = _asCallable(a.firstOrNull);
        if (fn != null) {
          for (final e in List<MapEntry<String, String>>.of(store.entries)) {
            fn.callSync([e.value, e.key, obj]);
          }
        }
        return null;
      }),
      'toObject': ScriptingHostFunction.sync((_) => Map<String, Object?>.from(store)),
    };
    return obj;
  }

  /// Creates a Web/Scripting-standard `FormData` JS object.
  static Map<String, Object?> createJsFormData() {
    final entries = <List<Object?>>[];
    late final Map<String, Object?> obj;
    obj = <String, Object?>{
      '__gb_formdata__': entries,
      'append': ScriptingHostFunction.sync((a) {
        if (a.isEmpty) return null;
        final name = a[0].toString();
        final value = a.length > 1 ? a[1] : '';
        final filename = a.length > 2 ? a[2]?.toString() : null;
        entries.add(<Object?>[name, value, filename]);
        return null;
      }),
      'set': ScriptingHostFunction.sync((a) {
        if (a.isEmpty) return null;
        final name = a[0].toString();
        final value = a.length > 1 ? a[1] : '';
        final filename = a.length > 2 ? a[2]?.toString() : null;
        entries.removeWhere((e) => e[0] == name);
        entries.add(<Object?>[name, value, filename]);
        return null;
      }),
      'get': ScriptingHostFunction.sync((a) {
        final name = a.firstOrNull?.toString() ?? '';
        for (final e in entries) {
          if (e[0] == name) return e[1];
        }
        return null;
      }),
      'getAll': ScriptingHostFunction.sync((a) {
        final name = a.firstOrNull?.toString() ?? '';
        return <Object?>[for (final e in entries) if (e[0] == name) e[1]];
      }),
      'has': ScriptingHostFunction.sync((a) {
        final name = a.firstOrNull?.toString() ?? '';
        return entries.any((e) => e[0] == name);
      }),
      'delete': ScriptingHostFunction.sync((a) {
        final name = a.firstOrNull?.toString() ?? '';
        entries.removeWhere((e) => e[0] == name);
        return null;
      }),
      'keys': ScriptingHostFunction.sync((_) => <Object?>[for (final e in entries) e[0]]),
      'values': ScriptingHostFunction.sync((_) => <Object?>[for (final e in entries) e[1]]),
      'entries': ScriptingHostFunction.sync(
        (_) => <Object?>[for (final e in entries) <Object?>[e[0], e[1]]],
      ),
      'forEach': ScriptingHostFunction.sync((a) {
        final fn = _asCallable(a.firstOrNull);
        if (fn != null) {
          for (final e in List<List<Object?>>.of(entries)) {
            fn.callSync([e[1], e[0], obj]);
          }
        }
        return null;
      }),
    };
    return obj;
  }

  Map<String, Object?> _createJsBlob(List<Object?> args) {
    final parts = args.isNotEmpty && args[0] is List ? args[0] as List : const <Object?>[];
    final opts = args.length > 1 && args[1] is Map ? args[1] as Map : const <String, Object?>{};
    final bytes = <int>[];
    for (final p in parts) {
      if (p is String) {
        bytes.addAll(utf8.encode(p));
      } else if (p is Map && p['__gb_uint8__'] is List<int>) {
        bytes.addAll(p['__gb_uint8__'] as List<int>);
      } else if (p is Map && p['__gb_blob__'] is List<int>) {
        bytes.addAll(p['__gb_blob__'] as List<int>);
      } else if (p != null) {
        bytes.addAll(utf8.encode(_toJsString(p)));
      }
    }
    final mime = opts['type']?.toString() ?? '';
    return <String, Object?>{
      '__gb_blob__': bytes,
      'size': bytes.length,
      'type': mime,
      'text': ScriptingHostFunction.async((_) async => utf8.decode(bytes, allowMalformed: true)),
      'bytes': ScriptingHostFunction.async((_) async => _createUint8Array(bytes)),
      'arrayBuffer': ScriptingHostFunction.async((_) async => _createUint8Array(bytes)),
    };
  }

  Map<String, Object?> _createJsRequest(List<Object?> args) {
    final input = args.isNotEmpty ? args[0] : '';
    final init = args.length > 1 && args[1] is Map
        ? Map<String, Object?>.from(args[1] as Map)
        : const <String, Object?>{};
    String url = '';
    String method = 'GET';
    Object? headersInit;
    Object? body;
    Object? signal;

    if (input is Map && input['__gb_request__'] == true) {
      url = input['url']?.toString() ?? '';
      method = input['method']?.toString() ?? 'GET';
      headersInit = input['headers'];
      body = input['body'];
      signal = input['signal'];
    } else if (input is Map && input['__gb_url__'] == true) {
      url = input['href']?.toString() ?? '';
    } else {
      url = input?.toString() ?? '';
    }

    if (init['method'] != null) method = init['method'].toString().toUpperCase();
    if (init['headers'] != null) headersInit = init['headers'];
    if (init.containsKey('body')) body = init['body'];
    if (init.containsKey('signal')) signal = init['signal'];

    final headers = createJsHeaders(headersInit);
    late final Map<String, Object?> req;
    req = <String, Object?>{
      '__gb_request__': true,
      'url': url,
      'method': method,
      'headers': headers,
      'body': body,
      'signal': signal,
      'clone': ScriptingHostFunction.sync((_) => _createJsRequest([req])),
    };
    return req;
  }

  Map<String, Object?> _createJsResponse(List<Object?> args) {
    final rawBody = args.isNotEmpty ? args[0] : '';
    final init = args.length > 1 && args[1] is Map
        ? Map<String, Object?>.from(args[1] as Map)
        : const <String, Object?>{};
    final status = (init['status'] as num?)?.toInt() ?? 200;
    final statusText = init['statusText']?.toString() ?? (status >= 200 && status < 300 ? 'OK' : '');
    final headers = createJsHeaders(init['headers']);
    final List<int> bytes;
    if (rawBody is Map && rawBody['__gb_uint8__'] is List<int>) {
      bytes = List<int>.from(rawBody['__gb_uint8__'] as List<int>);
    } else if (rawBody is Map && rawBody['__gb_blob__'] is List<int>) {
      bytes = List<int>.from(rawBody['__gb_blob__'] as List<int>);
    } else if (rawBody is List<int>) {
      bytes = List<int>.from(rawBody);
    } else if (rawBody == null) {
      bytes = const <int>[];
    } else {
      bytes = utf8.encode(_toJsString(rawBody));
    }
    final textBody = utf8.decode(bytes, allowMalformed: true);
    late final Map<String, Object?> resp;
    resp = <String, Object?>{
      '__gb_response__': true,
      'ok': status >= 200 && status < 300,
      'status': status,
      'statusText': statusText,
      'url': init['url']?.toString() ?? '',
      'headers': headers,
      'text': ScriptingHostFunction.async((_) async => textBody),
      'json': ScriptingHostFunction.async((_) async => jsonDecode(textBody)),
      'bytes': ScriptingHostFunction.async((_) async => _createUint8Array(bytes)),
      'arrayBuffer': ScriptingHostFunction.async((_) async => _createUint8Array(bytes)),
      'blob': ScriptingHostFunction.async((_) async => _createJsBlob([
            _createUint8Array(bytes),
            <String, Object?>{
              'type': (headers['get'] as ScriptingCallable).callSync(['content-type']) ?? '',
            },
          ])),
      'clone': ScriptingHostFunction.sync((_) => _createJsResponse([
            _createUint8Array(bytes),
            <String, Object?>{
              'status': status,
              'statusText': statusText,
              'headers': headers,
              'url': resp['url'],
            },
          ])),
    };
    return resp;
  }

  Map<String, Object?> _createFallbackWebSocket(List<Object?> args) {
    final url = args.firstOrNull?.toString() ?? '';
    final listeners = <String, List<ScriptingCallable>>{};
    late final Map<String, Object?> ws;
    void emit(String type, Map<String, Object?> event) {
      final propHandler = ws['on$type'];
      if (propHandler is ScriptingCallable) {
        unawaited(invokeCallback(propHandler, [event]));
      }
      for (final fn in List<ScriptingCallable>.of(listeners[type] ?? const [])) {
        unawaited(invokeCallback(fn, [event]));
      }
    }

    ws = <String, Object?>{
      '__gb_ws__': true,
      'url': url,
      'readyState': 3,
      'CONNECTING': 0,
      'OPEN': 1,
      'CLOSING': 2,
      'CLOSED': 3,
      'onopen': null,
      'onmessage': null,
      'onerror': null,
      'onclose': null,
      'send': ScriptingHostFunction.sync((_) {
        logConsole('warn', ['WebSocket 当前沙盒模式不支持直连，请改用 fetch 或 GrassBag.host']);
        return null;
      }),
      'close': ScriptingHostFunction.sync((a) {
        ws['readyState'] = 3;
        emit('close', <String, Object?>{
          'code': a.isNotEmpty ? _toNum(a[0]).toInt() : 1000,
          'reason': a.length > 1 ? a[1].toString() : '',
          'wasClean': true,
        });
        return null;
      }),
      'addEventListener': ScriptingHostFunction.sync((a) {
        if (a.length >= 2 && a[1] is ScriptingCallable) {
          listeners.putIfAbsent(a[0].toString(), () => <ScriptingCallable>[]).add(a[1] as ScriptingCallable);
        }
        return null;
      }),
      'removeEventListener': ScriptingHostFunction.sync((a) {
        if (a.length >= 2) listeners[a[0].toString()]?.remove(a[1]);
        return null;
      }),
    };
    return ws;
  }

  static Object? _deepCloneValue(Object? v) {
    if (v == null || v is bool || v is num || v is String) return v;
    if (v is List) return [for (final e in v) _deepCloneValue(e)];
    if (v is Map) {
      return <String, Object?>{
        for (final e in v.entries) e.key.toString(): _deepCloneValue(e.value),
      };
    }
    return v;
  }

  Map<String, Object?> _createJsMap(Object? init) {
    final store = <Object?, Object?>{};
    final items = _extractIterable(init);
    if (items != null) {
      for (final pair in items) {
        if (pair is List && pair.length >= 2) {
          store[pair[0]] = pair[1];
        }
      }
    }
    late final Map<String, Object?> obj;
    obj = <String, Object?>{
      '__gb_map__': store,
      'get': ScriptingHostFunction.sync((a) => store[a.firstOrNull]),
      'set': ScriptingHostFunction.sync((a) {
        if (a.isNotEmpty) store[a[0]] = a.length > 1 ? a[1] : null;
        return obj;
      }),
      'has': ScriptingHostFunction.sync((a) => a.isNotEmpty && store.containsKey(a[0])),
      'delete': ScriptingHostFunction.sync((a) => a.isNotEmpty && store.remove(a[0]) != null),
      'clear': ScriptingHostFunction.sync((_) {
        store.clear();
        return null;
      }),
      'keys': ScriptingHostFunction.sync((_) => store.keys.toList()),
      'values': ScriptingHostFunction.sync((_) => store.values.toList()),
      'entries': ScriptingHostFunction.sync(
        (_) => [for (final e in store.entries) <Object?>[e.key, e.value]],
      ),
      'forEach': ScriptingHostFunction.sync((a) {
        final fn = _asCallable(a.firstOrNull);
        if (fn != null) {
          for (final e in List<MapEntry<Object?, Object?>>.of(store.entries)) {
            fn.callSync([e.value, e.key, obj]);
          }
        }
        return null;
      }),
    };
    return obj;
  }

  Map<String, Object?> _createJsSet(Object? init) {
    final items = <Object?>[];
    void addItem(Object? val) {
      if (!items.any((e) => _strictEq(e, val))) items.add(val);
    }

    final initial = _extractIterable(init);
    if (initial != null) {
      for (final v in initial) {
        addItem(v);
      }
    } else if (init is String) {
      for (final ch in init.split('')) {
        addItem(ch);
      }
    }
    late final Map<String, Object?> obj;
    obj = <String, Object?>{
      '__gb_set__': items,
      'add': ScriptingHostFunction.sync((a) {
        addItem(a.firstOrNull);
        return obj;
      }),
      'has': ScriptingHostFunction.sync((a) => items.any((e) => _strictEq(e, a.firstOrNull))),
      'delete': ScriptingHostFunction.sync((a) {
        final idx = items.indexWhere((e) => _strictEq(e, a.firstOrNull));
        if (idx < 0) return false;
        items.removeAt(idx);
        return true;
      }),
      'clear': ScriptingHostFunction.sync((_) {
        items.clear();
        return null;
      }),
      'keys': ScriptingHostFunction.sync((_) => List<Object?>.from(items)),
      'values': ScriptingHostFunction.sync((_) => List<Object?>.from(items)),
      'entries': ScriptingHostFunction.sync((_) => [for (final v in items) <Object?>[v, v]]),
      'forEach': ScriptingHostFunction.sync((a) {
        final fn = _asCallable(a.firstOrNull);
        if (fn != null) {
          for (final v in List<Object?>.of(items)) {
            fn.callSync([v, v, obj]);
          }
        }
        return null;
      }),
    };
    return obj;
  }

  Map<String, Object?> _createUrlSearchParams(Object? init, {VoidCallback? onMutate}) {
    final pairs = <List<String>>[];
    if (init is String) {
      final clean = init.startsWith('?') ? init.substring(1) : init;
      if (clean.isNotEmpty) {
        for (final seg in clean.split('&')) {
          if (seg.isEmpty) continue;
          final eq = seg.indexOf('=');
          if (eq < 0) {
            pairs.add([Uri.decodeQueryComponent(seg), '']);
          } else {
            pairs.add([
              Uri.decodeQueryComponent(seg.substring(0, eq)),
              Uri.decodeQueryComponent(seg.substring(eq + 1)),
            ]);
          }
        }
      }
    } else if (init is List) {
      for (final row in init) {
        if (row is List && row.length >= 2) {
          pairs.add([_toJsString(row[0]), _toJsString(row[1])]);
        }
      }
    } else if (init is Map) {
      if (init['__gb_usp__'] is List<List<String>>) {
        for (final p in init['__gb_usp__'] as List<List<String>>) {
          pairs.add([p[0], p[1]]);
        }
      } else {
        init.forEach((k, v) {
          final ks = k.toString();
          if (!ks.startsWith('__gb_')) pairs.add([ks, _toJsString(v)]);
        });
      }
    }

    String serialize() => pairs
        .map((p) => '${Uri.encodeQueryComponent(p[0])}=${Uri.encodeQueryComponent(p[1])}')
        .join('&');

    late final Map<String, Object?> obj;
    obj = <String, Object?>{
      '__gb_usp__': pairs,
      'get': ScriptingHostFunction.sync((a) {
        final k = a.firstOrNull?.toString() ?? '';
        for (final p in pairs) {
          if (p[0] == k) return p[1];
        }
        return null;
      }),
      'getAll': ScriptingHostFunction.sync((a) {
        final k = a.firstOrNull?.toString() ?? '';
        return <Object?>[for (final p in pairs) if (p[0] == k) p[1]];
      }),
      'has': ScriptingHostFunction.sync((a) {
        final k = a.firstOrNull?.toString() ?? '';
        return pairs.any((p) => p[0] == k);
      }),
      'set': ScriptingHostFunction.sync((a) {
        final k = a.firstOrNull?.toString() ?? '';
        final v = a.length > 1 ? _toJsString(a[1]) : '';
        var replaced = false;
        final next = <List<String>>[];
        for (final p in pairs) {
          if (p[0] == k) {
            if (!replaced) {
              next.add([k, v]);
              replaced = true;
            }
          } else {
            next.add(p);
          }
        }
        if (!replaced) next.add([k, v]);
        pairs
          ..clear()
          ..addAll(next);
        onMutate?.call();
        return null;
      }),
      'append': ScriptingHostFunction.sync((a) {
        final k = a.firstOrNull?.toString() ?? '';
        final v = a.length > 1 ? _toJsString(a[1]) : '';
        pairs.add([k, v]);
        onMutate?.call();
        return null;
      }),
      'delete': ScriptingHostFunction.sync((a) {
        final k = a.firstOrNull?.toString() ?? '';
        pairs.removeWhere((p) => p[0] == k);
        onMutate?.call();
        return null;
      }),
      'sort': ScriptingHostFunction.sync((_) {
        pairs.sort((a, b) => a[0].compareTo(b[0]));
        onMutate?.call();
        return null;
      }),
      'keys': ScriptingHostFunction.sync((_) => <Object?>[for (final p in pairs) p[0]]),
      'values': ScriptingHostFunction.sync((_) => <Object?>[for (final p in pairs) p[1]]),
      'entries': ScriptingHostFunction.sync((_) => <Object?>[for (final p in pairs) <Object?>[p[0], p[1]]]),
      'forEach': ScriptingHostFunction.sync((a) {
        final fn = _asCallable(a.firstOrNull);
        if (fn != null) {
          for (final p in List<List<String>>.of(pairs)) {
            fn.callSync([p[1], p[0], obj]);
          }
        }
        return null;
      }),
      'toString': ScriptingHostFunction.sync((_) => serialize()),
    };
    return obj;
  }

  Map<String, Object?> _createUrlObject(String raw, [String? base]) {
    Uri uri;
    if (base != null && base.trim().isNotEmpty) {
      uri = Uri.parse(base.trim()).resolve(raw.trim());
    } else {
      uri = Uri.parse(raw.trim());
    }
    late final Map<String, Object?> obj;
    late final Map<String, Object?> paramsObj;

    void syncHref() {
      final q = (paramsObj['toString'] as ScriptingCallable).callSync(const [])?.toString() ?? '';
      final proto = uri.scheme.isNotEmpty ? '${uri.scheme}:' : '';
      final portStr = uri.hasPort ? ':${uri.port}' : '';
      final hostStr = '${uri.host}$portStr';
      final originStr = proto.isNotEmpty && uri.host.isNotEmpty ? '$proto//$hostStr' : '';
      final pathStr = uri.path.isEmpty ? '/' : uri.path;
      final searchStr = q.isNotEmpty ? '?$q' : '';
      final hashStr = uri.fragment.isNotEmpty ? '#${uri.fragment}' : '';
      obj['protocol'] = proto;
      obj['host'] = hostStr;
      obj['hostname'] = uri.host;
      obj['port'] = uri.hasPort ? '${uri.port}' : '';
      obj['origin'] = originStr;
      obj['pathname'] = pathStr;
      obj['search'] = searchStr;
      obj['hash'] = hashStr;
      obj['href'] = '$originStr$pathStr$searchStr$hashStr';
    }

    paramsObj = _createUrlSearchParams(uri.query, onMutate: syncHref);
    obj = <String, Object?>{
      '__gb_url__': true,
      'searchParams': paramsObj,
      'toString': ScriptingHostFunction.sync((_) => obj['href']?.toString() ?? ''),
    };
    syncHref();
    return obj;
  }

  Map<String, Object?> _createUint8Array(Object? init) => createJsUint8Array(init);

  /// Creates a Web/Scripting-standard `Uint8Array` JS object.
  static Map<String, Object?> createJsUint8Array(Object? init) {
    final bytes = <int>[];
    if (init is num) {
      final n = init.toInt().clamp(0, 1024 * 1024);
      bytes.addAll(List<int>.filled(n, 0));
    } else {
      final iter = _extractIterable(init);
      if (iter != null) {
        for (final v in iter) {
          bytes.add(_toNum(v).toInt() & 0xFF);
        }
      }
    }
    late final Map<String, Object?> obj;
    obj = <String, Object?>{
      '__gb_uint8__': bytes,
      'buffer': bytes,
      'byteOffset': 0,
      'byteLength': bytes.length,
      'fill': ScriptingHostFunction.sync((a) {
        final val = a.isNotEmpty ? (_toNum(a[0]).toInt() & 0xFF) : 0;
        final len = bytes.length;
        var s = a.length > 1 && a[1] != null ? _toNum(a[1]).toInt() : 0;
        var e = a.length > 2 && a[2] != null ? _toNum(a[2]).toInt() : len;
        if (s < 0) s = (len + s).clamp(0, len);
        if (e < 0) e = (len + e).clamp(0, len);
        s = s.clamp(0, len);
        e = e.clamp(s, len);
        for (var i = s; i < e; i++) {
          bytes[i] = val;
        }
        return obj;
      }),
      'slice': ScriptingHostFunction.sync((a) {
        final len = bytes.length;
        var s = a.isNotEmpty ? _toNum(a[0]).toInt() : 0;
        var e = a.length > 1 && a[1] != null ? _toNum(a[1]).toInt() : len;
        if (s < 0) s = (len + s).clamp(0, len);
        if (e < 0) e = (len + e).clamp(0, len);
        s = s.clamp(0, len);
        e = e.clamp(s, len);
        return createJsUint8Array(bytes.sublist(s, e));
      }),
      'subarray': ScriptingHostFunction.sync((a) {
        final len = bytes.length;
        var s = a.isNotEmpty ? _toNum(a[0]).toInt() : 0;
        var e = a.length > 1 && a[1] != null ? _toNum(a[1]).toInt() : len;
        if (s < 0) s = (len + s).clamp(0, len);
        if (e < 0) e = (len + e).clamp(0, len);
        s = s.clamp(0, len);
        e = e.clamp(s, len);
        return createJsUint8Array(bytes.sublist(s, e));
      }),
      'set': ScriptingHostFunction.sync((a) {
        final src = _extractIterable(a.firstOrNull);
        final offset = a.length > 1 ? _toNum(a[1]).toInt().clamp(0, bytes.length) : 0;
        if (src != null) {
          for (var i = 0; i < src.length && offset + i < bytes.length; i++) {
            bytes[offset + i] = _toNum(src[i]).toInt() & 0xFF;
          }
        }
        return null;
      }),
      'indexOf': ScriptingHostFunction.sync((a) {
        if (a.isEmpty) return -1;
        final needle = _toNum(a[0]).toInt() & 0xFF;
        final from = a.length > 1 ? _toNum(a[1]).toInt().clamp(0, bytes.length) : 0;
        return bytes.indexOf(needle, from);
      }),
      'includes': ScriptingHostFunction.sync((a) {
        if (a.isEmpty) return false;
        final needle = _toNum(a[0]).toInt() & 0xFF;
        return bytes.contains(needle);
      }),
      'join': ScriptingHostFunction.sync((a) {
        final sep = a.isNotEmpty && a.first != null ? a.first.toString() : ',';
        return bytes.join(sep);
      }),
      'forEach': ScriptingHostFunction.sync((a) {
        final fn = a.firstOrNull;
        if (fn is ScriptingCallable) {
          for (var i = 0; i < bytes.length; i++) {
            fn.callSync([bytes[i], i, obj]);
          }
        }
        return null;
      }),
      'map': ScriptingHostFunction.sync((a) {
        final fn = a.firstOrNull;
        if (fn is! ScriptingCallable) return createJsUint8Array(bytes);
        final out = <int>[];
        for (var i = 0; i < bytes.length; i++) {
          out.add(_toNum(fn.callSync([bytes[i], i, obj])).toInt() & 0xFF);
        }
        return createJsUint8Array(out);
      }),
      'every': ScriptingHostFunction.sync((a) {
        final fn = a.firstOrNull;
        if (fn is! ScriptingCallable) return true;
        for (var i = 0; i < bytes.length; i++) {
          if (!_isTruthy(fn.callSync([bytes[i], i, obj]))) return false;
        }
        return true;
      }),
      'some': ScriptingHostFunction.sync((a) {
        final fn = a.firstOrNull;
        if (fn is! ScriptingCallable) return false;
        for (var i = 0; i < bytes.length; i++) {
          if (_isTruthy(fn.callSync([bytes[i], i, obj]))) return true;
        }
        return false;
      }),
      'at': ScriptingHostFunction.sync((a) {
        final idx = a.isNotEmpty ? _toNum(a[0]).toInt() : 0;
        final norm = idx < 0 ? bytes.length + idx : idx;
        return (norm >= 0 && norm < bytes.length) ? bytes[norm] : null;
      }),
      'toString': ScriptingHostFunction.sync((_) => bytes.join(',')),
    };
    return obj;
  }

  Map<String, Object?> _createIntlNumberFormat(List<Object?> args) {
    final opts = args.length > 1 && args[1] is Map
        ? Map<String, Object?>.from(args[1] as Map)
        : const <String, Object?>{};
    final style = (opts['style'] ?? 'decimal').toString().toLowerCase();
    final currency = (opts['currency'] ?? 'CNY').toString().toUpperCase();
    final maxFrac = (opts['maximumFractionDigits'] as num?)?.toInt() ??
        (style == 'currency' ? 2 : (style == 'percent' ? 0 : 2));
    final minFrac = (opts['minimumFractionDigits'] as num?)?.toInt() ??
        (style == 'currency' ? 2 : 0);

    String addCommas(String intPart) {
      final neg = intPart.startsWith('-');
      final digits = neg ? intPart.substring(1) : intPart;
      final buf = StringBuffer();
      for (var i = 0; i < digits.length; i++) {
        if (i > 0 && (digits.length - i) % 3 == 0) buf.write(',');
        buf.write(digits[i]);
      }
      return neg ? '-${buf.toString()}' : buf.toString();
    }

    return <String, Object?>{
      'format': ScriptingHostFunction.sync((a) {
        var n = _toNum(a.firstOrNull).toDouble();
        if (style == 'percent') n *= 100;
        final fixed = n.toStringAsFixed(maxFrac.clamp(0, 8));
        final parts = fixed.split('.');
        var frac = parts.length > 1 ? parts[1] : '';
        while (frac.length > minFrac && frac.endsWith('0')) {
          frac = frac.substring(0, frac.length - 1);
        }
        final formatted = frac.isEmpty ? addCommas(parts[0]) : '${addCommas(parts[0])}.$frac';
        if (style == 'percent') return '$formatted%';
        if (style == 'currency') {
          final sym = switch (currency) {
            'USD' => r'$',
            'EUR' => '€',
            'GBP' => '£',
            'JPY' || 'CNY' => '¥',
            _ => '$currency ',
          };
          return '$sym$formatted';
        }
        return formatted;
      }),
    };
  }

  Map<String, Object?> _createIntlDateTimeFormat(List<Object?> args) {
    final opts = args.length > 1 && args[1] is Map
        ? Map<String, Object?>.from(args[1] as Map)
        : const <String, Object?>{};
    final dateStyle = opts['dateStyle']?.toString().toLowerCase();
    final timeStyle = opts['timeStyle']?.toString().toLowerCase();
    String two(int n) => n.toString().padLeft(2, '0');
    return <String, Object?>{
      'format': ScriptingHostFunction.sync((a) {
        final raw = a.firstOrNull;
        DateTime dt;
        if (raw is Map && raw['__gb_date__'] is DateTime) {
          dt = raw['__gb_date__'] as DateTime;
        } else if (raw is num) {
          dt = DateTime.fromMillisecondsSinceEpoch(raw.toInt());
        } else if (raw is String) {
          dt = DateTime.tryParse(raw) ?? DateTime.now();
        } else {
          dt = DateTime.now();
        }
        final dStr = '${dt.year}/${two(dt.month)}/${two(dt.day)}';
        final tStr = '${two(dt.hour)}:${two(dt.minute)}:${two(dt.second)}';
        if (dateStyle != null && timeStyle == null) return dStr;
        if (timeStyle != null && dateStyle == null) return tStr;
        return '$dStr $tStr';
      }),
    };
  }

  Map<String, Object?> _defineClassSync(ScClassDecl stmt, _JsEnv env) {
    _ScClassDef? superDef;
    if (stmt.superClass != null) {
      final sv = _evalSync(stmt.superClass!, env);
      if (sv is Map && sv['__gb_class__'] is _ScClassDef) {
        superDef = sv['__gb_class__'] as _ScClassDef;
      }
    }
    return _assembleClassObject(stmt, env, superDef, evalField: (e) => _evalSync(e, env));
  }

  Future<Map<String, Object?>> _defineClassAsync(ScClassDecl stmt, _JsEnv env) async {
    _ScClassDef? superDef;
    if (stmt.superClass != null) {
      final sv = await _evalAsync(stmt.superClass!, env);
      if (sv is Map && sv['__gb_class__'] is _ScClassDef) {
        superDef = sv['__gb_class__'] as _ScClassDef;
      }
    }
    final staticVals = <String, Object?>{};
    for (final f in stmt.fields) {
      if (f.isStatic) {
        staticVals[f.name] = f.init != null ? await _evalAsync(f.init!, env) : null;
      }
    }
    return _assembleClassObject(stmt, env, superDef, preEvaluatedStatics: staticVals);
  }

  Map<String, Object?> _assembleClassObject(
    ScClassDecl stmt,
    _JsEnv env,
    _ScClassDef? superDef, {
    Object? Function(ScExpr)? evalField,
    Map<String, Object?>? preEvaluatedStatics,
  }) {
    _ScUserFunction? ctor;
    final instanceMethods = <String, _ScUserFunction>{};
    final getters = <String, _ScUserFunction>{};
    final setters = <String, _ScUserFunction>{};
    final staticMethods = <String, _ScUserFunction>{};
    final instanceFields = <ScClassField>[];

    for (final m in stmt.methods) {
      final fn = _ScUserFunction(
        engine: this,
        closureEnv: env,
        params: m.params,
        body: m.body,
        isAsync: m.isAsync,
        name: m.name,
        superClass: superDef,
      );
      if (m.kind == 'constructor') {
        ctor = fn;
      } else if (m.isStatic) {
        staticMethods[m.name] = fn;
      } else if (m.kind == 'get') {
        getters[m.name] = fn;
      } else if (m.kind == 'set') {
        setters[m.name] = fn;
      } else {
        instanceMethods[m.name] = fn;
      }
    }

    final classObj = <String, Object?>{
      'name': stmt.name,
    };

    for (final f in stmt.fields) {
      if (f.isStatic) {
        if (preEvaluatedStatics != null) {
          classObj[f.name] = preEvaluatedStatics[f.name];
        } else {
          classObj[f.name] = (f.init != null && evalField != null) ? evalField(f.init!) : null;
        }
      } else {
        instanceFields.add(f);
      }
    }
    classObj.addAll(staticMethods);

    final def = _ScClassDef(
      name: stmt.name,
      closureEnv: env,
      superClass: superDef,
      ctor: ctor,
      instanceFields: instanceFields,
      methods: instanceMethods,
      getters: getters,
      setters: setters,
    );

    void initInstanceFields(_ScClassDef d, Map<String, Object?> inst) {
      if (d.superClass != null) initInstanceFields(d.superClass!, inst);
      for (final f in d.instanceFields) {
        if (f.init != null) {
          final fEnv = _JsEnv(d.closureEnv)..define('this', inst);
          inst[f.name] = _evalSync(f.init!, fEnv);
        } else {
          inst.putIfAbsent(f.name, () => null);
        }
      }
    }

    classObj['__gb_class__'] = def;
    classObj['__ctor__'] = ScriptingHostFunction.sync((args) {
      final inst = <String, Object?>{'__gb_instance_of__': def};
      initInstanceFields(def, inst);
      if (def.ctor != null) {
        final ret = def.ctor!.callSync(args, thisObj: inst);
        if (ret is Map) return ret;
      } else if (def.superClass?.ctor != null) {
        def.superClass!.ctor!.callSync(args, thisObj: inst);
      }
      return inst;
    });
    return classObj;
  }

  Future<Map<String, Object?>> _loadModuleAsync(String filePath) async {
    final cached = _moduleCache[filePath];
    if (cached != null) return cached;
    final src = files[filePath];
    if (src == null) {
      throw ScriptingRuntimeError('找不到模块文件：$filePath');
    }
    if (filePath.toLowerCase().endsWith('.d.ts')) {
      final exports = <String, Object?>{};
      _moduleCache[filePath] = exports;
      return exports;
    }
    if (filePath.toLowerCase().endsWith('.json')) {
      final decoded = jsonDecode(src);
      final exports = <String, Object?>{
        'default': decoded,
        if (decoded is Map)
          for (final e in decoded.entries) e.key.toString(): e.value,
      };
      _moduleCache[filePath] = exports;
      return exports;
    }
    final lowerPath = filePath.toLowerCase();
    final isCodeFile = lowerPath.endsWith('.tsx') ||
        lowerPath.endsWith('.ts') ||
        lowerPath.endsWith('.jsx') ||
        lowerPath.endsWith('.js') ||
        lowerPath.endsWith('.mjs') ||
        lowerPath.endsWith('.cjs');
    if (src.startsWith('data:') || !isCodeFile) {
      final exports = <String, Object?>{'default': src};
      _moduleCache[filePath] = exports;
      return exports;
    }

    final program = ScriptingParser.parse(src);
    final modEnv = _JsEnv(_globalEnv);
    final exports = <String, Object?>{};
    _moduleCache[filePath] = exports;

    // Hoist function declarations first
    for (final stmt in program.body) {
      if (stmt is ScFuncDecl) {
        modEnv.define(
          stmt.name,
          _ScUserFunction(
            engine: this,
            closureEnv: modEnv,
            params: stmt.params,
            body: stmt.body,
            isAsync: stmt.isAsync,
            name: stmt.name,
          ),
        );
      } else if (stmt is ScExportNamedDecl && stmt.declaration is ScFuncDecl) {
        final f = stmt.declaration as ScFuncDecl;
        final fn = _ScUserFunction(
          engine: this,
          closureEnv: modEnv,
          params: f.params,
          body: f.body,
          isAsync: f.isAsync,
          name: f.name,
        );
        modEnv.define(f.name, fn);
        exports[f.name] = fn;
      } else if (stmt is ScExportDefaultDecl && stmt.declaration is ScFuncDecl) {
        final f = stmt.declaration as ScFuncDecl;
        final fn = _ScUserFunction(
          engine: this,
          closureEnv: modEnv,
          params: f.params,
          body: f.body,
          isAsync: f.isAsync,
          name: f.name,
        );
        if (f.name != 'default') modEnv.define(f.name, fn);
        exports['default'] = fn;
      }
    }

    final prevSteps = _steps;
    _steps = 0;
    try {
      for (final stmt in program.body) {
        if (_exited || _disposed) break;
        await _execModuleStmtAsync(stmt, modEnv, exports, filePath);
      }
    } finally {
      _steps = prevSteps;
    }
    return exports;
  }

  bool _isBuiltinModule(String spec) => isScriptingBuiltin(spec);

  Future<void> _execModuleStmtAsync(
    ScStmt stmt,
    _JsEnv env,
    Map<String, Object?> exports,
    String currentFile,
  ) async {
    if (stmt is ScImportDecl) {
      final src = stmt.source.trim();
      Map<String, Object?> modExports;
      if (_isBuiltinModule(src)) {
        modExports = _scriptingExports();
      } else if (_resolveNodeCompatModule(src) case final nodeMod?) {
        modExports = nodeMod;
      } else {
        final resolved = _resolveModulePath(src, currentFile);
        if (resolved == null) {
          logConsole('warn', ['未找到导入模块 "$src"，已使用空命名空间回退']);
          modExports = const <String, Object?>{};
        } else {
          modExports = await _loadModuleAsync(resolved);
        }
      }
      if (stmt.defaultName != null) {
        env.define(stmt.defaultName!, modExports['default'] ?? modExports);
      }
      if (stmt.namespaceName != null) {
        env.define(stmt.namespaceName!, modExports);
      }
      for (final spec in stmt.named) {
        env.define(spec.local, modExports[spec.imported]);
      }
      return;
    }
    if (stmt is ScExportDefaultDecl) {
      if (stmt.declaration is ScFuncDecl) return; // already hoisted
      if (stmt.declaration is ScClassDecl) {
        final cls = stmt.declaration as ScClassDecl;
        final obj = await _defineClassAsync(cls, env);
        if (cls.name != 'default') env.define(cls.name, obj, isConst: true);
        exports['default'] = obj;
        return;
      }
      if (stmt.declaration is ScExpr) {
        exports['default'] = await _evalAsync(stmt.declaration as ScExpr, env);
      }
      return;
    }
    if (stmt is ScExportAllDecl) {
      final src = stmt.source.trim();
      Map<String, Object?> modExports;
      if (_isBuiltinModule(src)) {
        modExports = _scriptingExports();
      } else if (_resolveNodeCompatModule(src) case final nodeMod?) {
        modExports = nodeMod;
      } else {
        final resolved = _resolveModulePath(src, currentFile);
        if (resolved == null) {
          logConsole('warn', ['未找到重新导出模块 "$src"，已跳过']);
          return;
        }
        modExports = await _loadModuleAsync(resolved);
      }
      if (stmt.alias != null && stmt.alias!.isNotEmpty) {
        exports[stmt.alias!] = modExports;
      } else {
        modExports.forEach((k, v) {
          if (k != 'default') exports[k] = v;
        });
      }
      return;
    }
    if (stmt is ScExportNamedDecl) {
      if (stmt.source != null) {
        final src = stmt.source!.trim();
        Map<String, Object?> modExports;
        if (_isBuiltinModule(src)) {
          modExports = _scriptingExports();
        } else {
          final resolved = _resolveModulePath(src, currentFile);
          if (resolved == null) {
            logConsole('warn', ['未找到重新导出模块 "$src"，已跳过']);
            return;
          }
          modExports = await _loadModuleAsync(resolved);
        }
        for (final spec in stmt.specifiers) {
          exports[spec.local] = modExports[spec.imported];
        }
        return;
      }
      if (stmt.declaration is ScFuncDecl) return; // already hoisted
      if (stmt.declaration != null) {
        await _execStmtAsync(stmt.declaration!, env);
        final d = stmt.declaration!;
        if (d is ScVarDecl) {
          for (final item in d.declarations) {
            _collectPatternNames(item.pattern).forEach((name) => exports[name] = env.get(name));
          }
        } else if (d is ScEnumDecl) {
          exports[d.name] = env.get(d.name);
        } else if (d is ScClassDecl) {
          exports[d.name] = env.get(d.name);
        }
      }
      for (final spec in stmt.specifiers) {
        exports[spec.local] = env.get(spec.imported);
      }
      return;
    }
    if (stmt is ScFuncDecl) return; // already hoisted
    await _execStmtAsync(stmt, env);
  }

  List<String> _collectPatternNames(ScPattern pat) {
    if (pat is ScIdentPattern) return [pat.name];
    if (pat is ScArrayPattern) {
      return [
        for (final e in pat.elements)
          if (e != null) ..._collectPatternNames(e),
        if (pat.restName != null) pat.restName!,
      ];
    }
    if (pat is ScObjectPattern) {
      return [
        for (final p in pat.properties) ..._collectPatternNames(p.pattern),
        if (pat.restName != null) pat.restName!,
      ];
    }
    return const [];
  }

  // -------------------------------------------------------------------------
  // Synchronous Evaluator (Fast React/TSX Render Pass)
  // -------------------------------------------------------------------------

  void _tickStep() {
    if (++_steps > _maxSteps) {
      throw const _ScriptingResourceLimitError('脚本执行步数超过安全上限（可能存在死循环），已自动中止');
    }
  }

  Map<String, Object?> _buildSuperProxy(_ScClassDef superDef, Object? thisObj) {
    return <String, Object?>{
      '__gb_super__': superDef,
      '__gb_super_this__': thisObj,
      '__call__': ScriptingHostFunction.sync((args) {
        if (superDef.ctor != null) {
          return superDef.ctor!.callSync(args, thisObj: thisObj);
        }
        return null;
      }),
    };
  }

  Object? _invokeUserSync(_ScUserFunction fn, List<Object?> args, {Object? thisObj}) {
    final callEnv = _JsEnv(fn.closureEnv);
    if (thisObj != null) callEnv.define('this', thisObj);
    if (fn.superClass != null) {
      callEnv.define('super', _buildSuperProxy(fn.superClass!, thisObj));
    }
    _bindParamsSync(fn.params, args, callEnv, thisObj: thisObj);
    try {
      if (fn.body is ScExpr) {
        return _evalSync(fn.body as ScExpr, callEnv);
      }
      _execBlockSync(fn.body as ScBlockStmt, callEnv);
      return null;
    } on _ReturnSignal catch (ret) {
      return ret.value;
    }
  }

  void _bindParamsSync(List<ScFuncParam> params, List<Object?> args, _JsEnv env, {Object? thisObj}) {
    for (var i = 0; i < params.length; i++) {
      final p = params[i];
      if (p.isRest) {
        final rest = i < args.length ? args.sublist(i) : <Object?>[];
        _bindPatternSync(p.pattern, rest, env, isConst: false);
      } else {
        final val = i < args.length ? args[i] : null;
        _bindPatternSync(p.pattern, val, env, isConst: false);
      }
      if (p.isParameterProperty && thisObj is Map && p.pattern is ScIdentPattern) {
        final name = (p.pattern as ScIdentPattern).name;
        thisObj[name] = env.get(name);
      }
    }
  }

  void _bindPatternSync(ScPattern pat, Object? value, _JsEnv env, {required bool isConst}) {
    if (pat is ScIdentPattern) {
      final resolved = (value == null && pat.defaultValue != null)
          ? _evalSync(pat.defaultValue!, env)
          : value;
      env.define(pat.name, resolved, isConst: isConst);
      return;
    }
    if (pat is ScArrayPattern) {
      final src = (value == null && pat.defaultValue != null)
          ? _evalSync(pat.defaultValue!, env)
          : value;
      final list = src is List ? src : const <Object?>[];
      for (var i = 0; i < pat.elements.length; i++) {
        final el = pat.elements[i];
        if (el != null) {
          _bindPatternSync(el, i < list.length ? list[i] : null, env, isConst: isConst);
        }
      }
      if (pat.restName != null) {
        env.define(
          pat.restName!,
          pat.elements.length < list.length ? list.sublist(pat.elements.length) : <Object?>[],
          isConst: isConst,
        );
      }
      return;
    }
    if (pat is ScObjectPattern) {
      final src = (value == null && pat.defaultValue != null)
          ? _evalSync(pat.defaultValue!, env)
          : value;
      final map = src is Map ? src : const <String, Object?>{};
      final consumed = <String>{};
      for (final prop in pat.properties) {
        consumed.add(prop.key);
        _bindPatternSync(prop.pattern, _getProperty(map, prop.key), env, isConst: isConst);
      }
      if (pat.restName != null) {
        final rest = <String, Object?>{};
        map.forEach((k, v) {
          final ks = k.toString();
          if (!consumed.contains(ks)) rest[ks] = v;
        });
        env.define(pat.restName!, rest, isConst: isConst);
      }
    }
  }

  void _execBlockSync(ScBlockStmt block, _JsEnv env) {
    for (final stmt in block.body) {
      if (stmt is ScFuncDecl) {
        env.define(
          stmt.name,
          _ScUserFunction(
            engine: this,
            closureEnv: env,
            params: stmt.params,
            body: stmt.body,
            isAsync: stmt.isAsync,
            name: stmt.name,
          ),
        );
      }
    }
    for (final stmt in block.body) {
      if (stmt is ScFuncDecl) continue;
      _execStmtSync(stmt, env);
    }
  }

  void _execStmtSync(ScStmt stmt, _JsEnv env) {
    _tickStep();
    if (stmt is ScEmptyStmt) return;
    if (stmt is ScBlockStmt) {
      _execBlockSync(stmt, _JsEnv(env));
      return;
    }
    if (stmt is ScExprStmt) {
      _evalSync(stmt.expr, env);
      return;
    }
    if (stmt is ScVarDecl) {
      for (final d in stmt.declarations) {
        final val = d.init != null ? _evalSync(d.init!, env) : null;
        _bindPatternSync(d.pattern, val, env, isConst: stmt.kind == 'const');
      }
      return;
    }
    if (stmt is ScEnumDecl) {
      final enumObj = <String, Object?>{};
      num nextAuto = 0;
      for (final m in stmt.members) {
        if (m.value != null) {
          final v = _evalSync(m.value!, env);
          enumObj[m.name] = v;
          if (v is num) nextAuto = v + 1;
        } else {
          enumObj[m.name] = nextAuto;
          nextAuto += 1;
        }
      }
      env.define(stmt.name, enumObj, isConst: true);
      return;
    }
    if (stmt is ScClassDecl) {
      final cls = _defineClassSync(stmt, env);
      env.define(stmt.name, cls, isConst: true);
      return;
    }
    if (stmt is ScReturnStmt) {
      throw _ReturnSignal(stmt.argument != null ? _evalSync(stmt.argument!, env) : null);
    }
    if (stmt is ScBreakStmt) throw _BreakSignal(stmt.label);
    if (stmt is ScContinueStmt) throw _ContinueSignal(stmt.label);
    if (stmt is ScLabeledStmt) {
      final body = stmt.body;
      if (body is ScWhileStmt ||
          body is ScDoWhileStmt ||
          body is ScForStmt ||
          body is ScForOfInStmt) {
        _execLoopSync(body, env, label: stmt.label);
        return;
      }
      try {
        _execStmtSync(body, env);
      } on _BreakSignal catch (b) {
        if (b.label != null && b.label != stmt.label) rethrow;
      }
      return;
    }
    if (stmt is ScThrowStmt) throw _JsThrown(_evalSync(stmt.argument, env));
    if (stmt is ScIfStmt) {
      if (_isTruthy(_evalSync(stmt.test, env))) {
        _execStmtSync(stmt.consequent, env);
      } else if (stmt.alternate != null) {
        _execStmtSync(stmt.alternate!, env);
      }
      return;
    }
    if (stmt is ScWhileStmt ||
        stmt is ScDoWhileStmt ||
        stmt is ScForStmt ||
        stmt is ScForOfInStmt) {
      _execLoopSync(stmt, env);
      return;
    }
    if (stmt is ScSwitchStmt) {
      final disc = _evalSync(stmt.discriminant, env);
      var matched = false;
      var defaultIdx = -1;
      for (var i = 0; i < stmt.cases.length; i++) {
        final c = stmt.cases[i];
        if (c.test == null) {
          defaultIdx = i;
          if (!matched) continue;
        } else if (!matched && _strictEq(disc, _evalSync(c.test!, env))) {
          matched = true;
        }
        if (matched) {
          try {
            for (final s in c.consequent) {
              _execStmtSync(s, env);
            }
          } on _BreakSignal catch (b) {
            if (b.label != null) rethrow;
            return;
          }
        }
      }
      if (!matched && defaultIdx >= 0) {
        try {
          for (var i = defaultIdx; i < stmt.cases.length; i++) {
            for (final s in stmt.cases[i].consequent) {
              _execStmtSync(s, env);
            }
          }
        } on _BreakSignal catch (b) {
          if (b.label != null) rethrow;
          return;
        }
      }
      return;
    }
    if (stmt is ScTryStmt) {
      try {
        _execBlockSync(stmt.block, _JsEnv(env));
      } on _JsThrown catch (err) {
        if (stmt.catchBlock != null) {
          final cEnv = _JsEnv(env);
          if (stmt.catchPattern != null) {
            _bindPatternSync(stmt.catchPattern!, err.value, cEnv, isConst: false);
          } else if (stmt.catchParam != null) {
            cEnv.define(stmt.catchParam!, err.value);
          }
          _execBlockSync(stmt.catchBlock!, cEnv);
        } else {
          rethrow;
        }
      } catch (err) {
        if (err is _ReturnSignal || err is _BreakSignal || err is _ContinueSignal) rethrow;
        if (stmt.catchBlock != null) {
          final cEnv = _JsEnv(env);
          final errObj = <String, Object?>{'message': err.toString()};
          if (stmt.catchPattern != null) {
            _bindPatternSync(stmt.catchPattern!, errObj, cEnv, isConst: false);
          } else if (stmt.catchParam != null) {
            cEnv.define(stmt.catchParam!, errObj);
          }
          _execBlockSync(stmt.catchBlock!, cEnv);
        } else {
          rethrow;
        }
      } finally {
        if (stmt.finallyBlock != null) {
          _execBlockSync(stmt.finallyBlock!, _JsEnv(env));
        }
      }
    }
  }

  void _execLoopSync(ScStmt stmt, _JsEnv env, {String? label}) {
    if (stmt is ScWhileStmt) {
      while (_isTruthy(_evalSync(stmt.test, env))) {
        _tickStep();
        try {
          _execStmtSync(stmt.body, env);
        } on _BreakSignal catch (b) {
          if (b.label != null && b.label != label) rethrow;
          break;
        } on _ContinueSignal catch (c) {
          if (c.label != null && c.label != label) rethrow;
          continue;
        }
      }
      return;
    }
    if (stmt is ScDoWhileStmt) {
      do {
        _tickStep();
        try {
          _execStmtSync(stmt.body, env);
        } on _BreakSignal catch (b) {
          if (b.label != null && b.label != label) rethrow;
          break;
        } on _ContinueSignal catch (c) {
          if (c.label != null && c.label != label) rethrow;
        }
      } while (_isTruthy(_evalSync(stmt.test, env)));
      return;
    }
    if (stmt is ScForStmt) {
      final loopEnv = _JsEnv(env);
      if (stmt.init is ScVarDecl) {
        _execStmtSync(stmt.init as ScVarDecl, loopEnv);
      } else if (stmt.init is ScExpr) {
        _evalSync(stmt.init as ScExpr, loopEnv);
      }
      while (stmt.test == null || _isTruthy(_evalSync(stmt.test!, loopEnv))) {
        _tickStep();
        try {
          _execStmtSync(stmt.body, _JsEnv(loopEnv));
        } on _BreakSignal catch (b) {
          if (b.label != null && b.label != label) rethrow;
          break;
        } on _ContinueSignal catch (c) {
          if (c.label != null && c.label != label) rethrow;
        }
        if (stmt.update != null) _evalSync(stmt.update!, loopEnv);
      }
      return;
    }
    if (stmt is ScForOfInStmt) {
      final rhs = _evalSync(stmt.right, env);
      final Iterable<Object?> items = stmt.isIn
          ? (rhs is Map
              ? rhs.keys
                  .map((k) => k.toString())
                  .where((k) => !k.startsWith('__gb_') && k != '__ctor__' && k != '__call__')
              : (rhs is List ? List<Object?>.generate(rhs.length, (i) => i.toString()) : const []))
          : (_extractIterable(rhs) ?? (rhs is String ? rhs.split('') : const <Object?>[]));
      for (final item in items) {
        _tickStep();
        final iterEnv = _JsEnv(env);
        if (stmt.declKind == null && stmt.left is ScIdentPattern) {
          env.set((stmt.left as ScIdentPattern).name, item);
        } else {
          _bindPatternSync(stmt.left, item, iterEnv, isConst: stmt.declKind == 'const');
        }
        try {
          _execStmtSync(stmt.body, iterEnv);
        } on _BreakSignal catch (b) {
          if (b.label != null && b.label != label) rethrow;
          break;
        } on _ContinueSignal catch (c) {
          if (c.label != null && c.label != label) rethrow;
          continue;
        }
      }
    }
  }

  Object? _evalSync(ScExpr expr, _JsEnv env) {
    _tickStep();
    if (expr is ScLiteralExpr) return expr.value;
    if (expr is ScRegexLiteralExpr) {
      return _ScRegExp(expr.pattern, expr.flags);
    }
    if (expr is ScIdentExpr) return env.get(expr.name);
    if (expr is ScTemplateLiteralExpr) {
      final sb = StringBuffer();
      for (final p in expr.parts) {
        if (p.text != null) {
          sb.write(p.text);
        } else if (p.expr != null) {
          sb.write(_toJsString(_evalSync(p.expr!, env)));
        }
      }
      return sb.toString();
    }
    if (expr is ScArrayExpr) {
      final out = <Object?>[];
      for (final e in expr.elements) {
        final val = _evalSync(e.expr, env);
        if (e.isSpread) {
          final iter = _extractIterable(val);
          if (iter != null) {
            out.addAll(iter);
          } else if (val is String) {
            out.addAll(val.split(''));
          }
        } else {
          out.add(val);
        }
      }
      return out;
    }
    if (expr is ScObjectExpr) {
      final out = <String, Object?>{};
      Map<String, ScriptingCallable>? getters;
      Map<String, ScriptingCallable>? setters;
      for (final e in expr.entries) {
        if (e.isSpread) {
          final val = _evalSync(e.value, env);
          if (val is Map) {
            val.forEach((k, v) {
              final ks = k.toString();
              if (!ks.startsWith('__gb_')) out[ks] = v;
            });
          }
        } else {
          final key = e.staticKey ?? _toJsString(_evalSync(e.keyExpr!, env));
          final val = _evalSync(e.value, env);
          if (e.kind == 'get' && val is ScriptingCallable) {
            (getters ??= <String, ScriptingCallable>{})[key] = val;
          } else if (e.kind == 'set' && val is ScriptingCallable) {
            (setters ??= <String, ScriptingCallable>{})[key] = val;
          } else {
            out[key] = val;
          }
        }
      }
      if (getters != null) out['__gb_getters__'] = getters;
      if (setters != null) out['__gb_setters__'] = setters;
      return out;
    }
    if (expr is ScSequenceExpr) {
      Object? last;
      for (final sub in expr.expressions) {
        last = _evalSync(sub, env);
      }
      return last;
    }
    if (expr is ScClassExpr) {
      return _defineClassSync(expr.decl, env);
    }
    if (expr is ScFuncExpr) {
      return _ScUserFunction(
        engine: this,
        closureEnv: env,
        params: expr.params,
        body: expr.body,
        isAsync: expr.isAsync,
        name: expr.name,
      );
    }
    if (expr is ScUnaryExpr) {
      if (expr.op == 'delete' && expr.argument is ScMemberExpr) {
        final m = expr.argument as ScMemberExpr;
        final target = _evalSync(m.object, env);
        final prop = m.computed ? _evalSync(m.property, env) : (m.property as ScLiteralExpr).value;
        if (target is Map) {
          target.remove(prop?.toString() ?? '');
          return true;
        }
        return false;
      }
      final v = _evalSync(expr.argument, env);
      return _applyUnary(expr.op, v);
    }
    if (expr is ScUpdateExpr) {
      final oldNum = _toNum(_evalSync(expr.argument, env));
      final nextNum = expr.op == '++' ? oldNum + 1 : oldNum - 1;
      _assignTargetSync(expr.argument, nextNum, env);
      return expr.prefix ? nextNum : oldNum;
    }
    if (expr is ScBinaryExpr) {
      if (expr.op == '&&') {
        final l = _evalSync(expr.left, env);
        return _isTruthy(l) ? _evalSync(expr.right, env) : l;
      }
      if (expr.op == '||') {
        final l = _evalSync(expr.left, env);
        return _isTruthy(l) ? l : _evalSync(expr.right, env);
      }
      if (expr.op == '??') {
        final l = _evalSync(expr.left, env);
        return l ?? _evalSync(expr.right, env);
      }
      final l = _evalSync(expr.left, env);
      final r = _evalSync(expr.right, env);
      return _applyBinary(expr.op, l, r);
    }
    if (expr is ScConditionalExpr) {
      return _isTruthy(_evalSync(expr.test, env))
          ? _evalSync(expr.consequent, env)
          : _evalSync(expr.alternate, env);
    }
    if (expr is ScAssignExpr) {
      Object? next;
      if (expr.op == '=') {
        next = _evalSync(expr.right, env);
      } else {
        final prev = _evalSync(expr.left, env);
        next = _applyCompoundAssign(expr.op, prev, () => _evalSync(expr.right, env));
      }
      _assignTargetSync(expr.left, next, env);
      return next;
    }
    if (expr is ScMemberExpr) {
      final obj = _evalSync(expr.object, env);
      if (obj == null) {
        if (expr.optional) return null;
        return null;
      }
      final prop = expr.computed ? _evalSync(expr.property, env) : (expr.property as ScLiteralExpr).value;
      return _getProperty(obj, prop);
    }
    if (expr is ScCallExpr) {
      Object? thisObj;
      Object? callee;
      final isOptionalChain = expr.optional || _hasOptionalInChain(expr.callee);
      if (expr.callee is ScMemberExpr) {
        final m = expr.callee as ScMemberExpr;
        thisObj = _evalSync(m.object, env);
        if (thisObj == null && isOptionalChain) return null;
        final prop = m.computed ? _evalSync(m.property, env) : (m.property as ScLiteralExpr).value;
        callee = thisObj != null ? _getProperty(thisObj, prop) : null;
        if (thisObj is Map && thisObj.containsKey('__gb_super_this__')) {
          thisObj = thisObj['__gb_super_this__'];
        }
      } else {
        callee = _evalSync(expr.callee, env);
      }
      if (callee is Map && callee['__call__'] is ScriptingCallable) {
        callee = callee['__call__'];
      }
      if (callee == null && isOptionalChain) return null;
      if (callee is! ScriptingCallable) {
        if (isOptionalChain) return null;
        final label = _describeCallee(expr.callee);
        throw ScriptingRuntimeError('尝试调用非函数对象 ($label = $callee)');
      }
      final args = _evalCallArgsSync(expr.args, env);
      final res = callee.callSync(args, thisObj: thisObj);
      return res is Future ? ScriptingPromise(res) : res;
    }
    if (expr is ScNewExpr) {
      final callee = _evalSync(expr.callee, env);
      final args = _evalCallArgsSync(expr.args, env);
      if (callee is Map && callee['__ctor__'] is ScriptingCallable) {
        return (callee['__ctor__'] as ScriptingCallable).callSync(args);
      }
      if (callee is ScriptingCallable) {
        return callee.callSync(args);
      }
      return <String, Object?>{};
    }
    if (expr is ScJsxElementExpr) {
      return _evalJsxSync(expr, env);
    }
    if (expr is ScAwaitExpr) {
      return _evalSync(expr.argument, env);
    }
    return null;
  }

  List<Object?> _evalCallArgsSync(List<ScCallArg> raw, _JsEnv env) {
    final out = <Object?>[];
    for (final a in raw) {
      final val = _evalSync(a.expr, env);
      if (a.isSpread && val is Iterable) {
        out.addAll(val);
      } else {
        out.add(val);
      }
    }
    return out;
  }

  ScriptingVNode _evalJsxSync(ScJsxElementExpr expr, _JsEnv env) {
    if (expr.isFragment) {
      final children = [for (final c in expr.children) _evalSync(c, env)];
      return ScriptingVNode(tag: '', isFragment: true, children: children);
    }
    final props = <String, Object?>{};
    for (final attr in expr.attributes) {
      if (attr.spreadExpr != null) {
        final spread = _evalSync(attr.spreadExpr!, env);
        if (spread is Map) {
          spread.forEach((k, v) => props[k.toString()] = v);
        }
      } else if (attr.name != null) {
        props[attr.name!] = attr.value != null ? _evalSync(attr.value!, env) : true;
      }
    }
    final children = [for (final c in expr.children) _evalSync(c, env)];
    final resolvedTag = _lookupJsxTag(expr.tagName, env);
    if (resolvedTag is ScriptingCallable) {
      return ScriptingVNode(
        tag: expr.tagName,
        componentFn: resolvedTag,
        props: props,
        children: children,
        key: props['key'],
      );
    }
    if (resolvedTag is Map && resolvedTag['__gb_jsx_tag__'] is String) {
      return ScriptingVNode(
        tag: resolvedTag['__gb_jsx_tag__'] as String,
        props: props,
        children: children,
        key: props['key'],
      );
    }
    return ScriptingVNode(
      tag: resolvedTag is String ? resolvedTag : expr.tagName,
      props: props,
      children: children,
      key: props['key'],
    );
  }

  Object? _lookupJsxTag(String tagName, _JsEnv env) {
    if (!tagName.contains('.')) {
      return env.get(tagName);
    }
    final parts = tagName.split('.');
    Object? cur = env.get(parts.first);
    for (var i = 1; i < parts.length && cur != null; i++) {
      cur = _getProperty(cur, parts[i]);
    }
    return cur;
  }

  void _assignTargetSync(ScExpr target, Object? value, _JsEnv env) {
    if (target is ScIdentExpr) {
      env.set(target.name, value);
      return;
    }
    if (target is ScMemberExpr) {
      final obj = _evalSync(target.object, env);
      final prop = target.computed
          ? _evalSync(target.property, env)
          : (target.property as ScLiteralExpr).value;
      _setProperty(obj, prop, value);
      return;
    }
    if (target is ScAssignExpr && target.op == '=') {
      final resolved = value ?? _evalSync(target.right, env);
      _assignTargetSync(target.left, resolved, env);
      return;
    }
    if (target is ScArrayExpr) {
      final list = _extractIterable(value) ?? const <Object?>[];
      for (var i = 0; i < target.elements.length; i++) {
        final el = target.elements[i];
        if (el.isSpread) {
          final rest = i < list.length ? list.sublist(i) : <Object?>[];
          _assignTargetSync(el.expr, rest, env);
          break;
        }
        if (el.expr is ScLiteralExpr && (el.expr as ScLiteralExpr).value == null) continue;
        _assignTargetSync(el.expr, i < list.length ? list[i] : null, env);
      }
      return;
    }
    if (target is ScObjectExpr) {
      final map = value is Map ? value : const <String, Object?>{};
      final consumed = <String>{};
      for (final entry in target.entries) {
        if (entry.isSpread) {
          final rest = <String, Object?>{};
          map.forEach((k, v) {
            final ks = k.toString();
            if (!consumed.contains(ks) && !ks.startsWith('__gb_')) rest[ks] = v;
          });
          _assignTargetSync(entry.value, rest, env);
        } else {
          final key = entry.staticKey ?? _toJsString(_evalSync(entry.keyExpr!, env));
          consumed.add(key);
          _assignTargetSync(entry.value, _getProperty(map, key), env);
        }
      }
    }
  }

  // -------------------------------------------------------------------------
  // Async Evaluator (Event Callbacks, Top-level Module & async/await)
  // -------------------------------------------------------------------------

  Future<Object?> _invokeUserAsync(_ScUserFunction fn, List<Object?> args, {Object? thisObj}) async {
    final callEnv = _JsEnv(fn.closureEnv);
    if (thisObj != null) callEnv.define('this', thisObj);
    if (fn.superClass != null) {
      callEnv.define('super', _buildSuperProxy(fn.superClass!, thisObj));
    }
    await _bindParamsAsync(fn.params, args, callEnv, thisObj: thisObj);
    try {
      if (fn.body is ScExpr) {
        return await _evalAsync(fn.body as ScExpr, callEnv);
      }
      await _execBlockAsync(fn.body as ScBlockStmt, callEnv);
      return null;
    } on _ReturnSignal catch (ret) {
      return ret.value;
    }
  }

  Future<void> _bindParamsAsync(List<ScFuncParam> params, List<Object?> args, _JsEnv env, {Object? thisObj}) async {
    for (var i = 0; i < params.length; i++) {
      final p = params[i];
      if (p.isRest) {
        final rest = i < args.length ? args.sublist(i) : <Object?>[];
        await _bindPatternAsync(p.pattern, rest, env, isConst: false);
      } else {
        final val = i < args.length ? args[i] : null;
        await _bindPatternAsync(p.pattern, val, env, isConst: false);
      }
      if (p.isParameterProperty && thisObj is Map && p.pattern is ScIdentPattern) {
        final name = (p.pattern as ScIdentPattern).name;
        thisObj[name] = env.get(name);
      }
    }
  }

  Future<void> _bindPatternAsync(ScPattern pat, Object? value, _JsEnv env, {required bool isConst}) async {
    if (pat is ScIdentPattern) {
      final resolved = (value == null && pat.defaultValue != null)
          ? await _evalAsync(pat.defaultValue!, env)
          : value;
      env.define(pat.name, resolved, isConst: isConst);
      return;
    }
    if (pat is ScArrayPattern) {
      final src = (value == null && pat.defaultValue != null)
          ? await _evalAsync(pat.defaultValue!, env)
          : value;
      final list = src is List ? src : const <Object?>[];
      for (var i = 0; i < pat.elements.length; i++) {
        final el = pat.elements[i];
        if (el != null) {
          await _bindPatternAsync(el, i < list.length ? list[i] : null, env, isConst: isConst);
        }
      }
      if (pat.restName != null) {
        env.define(
          pat.restName!,
          pat.elements.length < list.length ? list.sublist(pat.elements.length) : <Object?>[],
          isConst: isConst,
        );
      }
      return;
    }
    if (pat is ScObjectPattern) {
      final src = (value == null && pat.defaultValue != null)
          ? await _evalAsync(pat.defaultValue!, env)
          : value;
      final map = src is Map ? src : const <String, Object?>{};
      final consumed = <String>{};
      for (final prop in pat.properties) {
        consumed.add(prop.key);
        await _bindPatternAsync(prop.pattern, _getProperty(map, prop.key), env, isConst: isConst);
      }
      if (pat.restName != null) {
        final rest = <String, Object?>{};
        map.forEach((k, v) {
          final ks = k.toString();
          if (!consumed.contains(ks)) rest[ks] = v;
        });
        env.define(pat.restName!, rest, isConst: isConst);
      }
    }
  }

  Future<void> _execBlockAsync(ScBlockStmt block, _JsEnv env) async {
    for (final stmt in block.body) {
      if (stmt is ScFuncDecl) {
        env.define(
          stmt.name,
          _ScUserFunction(
            engine: this,
            closureEnv: env,
            params: stmt.params,
            body: stmt.body,
            isAsync: stmt.isAsync,
            name: stmt.name,
          ),
        );
      }
    }
    for (final stmt in block.body) {
      if (stmt is ScFuncDecl) continue;
      await _execStmtAsync(stmt, env);
    }
  }

  Future<void> _execStmtAsync(ScStmt stmt, _JsEnv env) async {
    _tickStep();
    if (stmt is ScEmptyStmt) return;
    if (stmt is ScBlockStmt) {
      await _execBlockAsync(stmt, _JsEnv(env));
      return;
    }
    if (stmt is ScExprStmt) {
      await _evalAsync(stmt.expr, env);
      return;
    }
    if (stmt is ScVarDecl) {
      for (final d in stmt.declarations) {
        final val = d.init != null ? await _evalAsync(d.init!, env) : null;
        await _bindPatternAsync(d.pattern, val, env, isConst: stmt.kind == 'const');
      }
      return;
    }
    if (stmt is ScEnumDecl) {
      final enumObj = <String, Object?>{};
      num nextAuto = 0;
      for (final m in stmt.members) {
        if (m.value != null) {
          final v = await _evalAsync(m.value!, env);
          enumObj[m.name] = v;
          if (v is num) nextAuto = v + 1;
        } else {
          enumObj[m.name] = nextAuto;
          nextAuto += 1;
        }
      }
      env.define(stmt.name, enumObj, isConst: true);
      return;
    }
    if (stmt is ScClassDecl) {
      final cls = await _defineClassAsync(stmt, env);
      env.define(stmt.name, cls, isConst: true);
      return;
    }
    if (stmt is ScReturnStmt) {
      throw _ReturnSignal(stmt.argument != null ? await _evalAsync(stmt.argument!, env) : null);
    }
    if (stmt is ScBreakStmt) throw _BreakSignal(stmt.label);
    if (stmt is ScContinueStmt) throw _ContinueSignal(stmt.label);
    if (stmt is ScLabeledStmt) {
      final body = stmt.body;
      if (body is ScWhileStmt ||
          body is ScDoWhileStmt ||
          body is ScForStmt ||
          body is ScForOfInStmt) {
        await _execLoopAsync(body, env, label: stmt.label);
        return;
      }
      try {
        await _execStmtAsync(body, env);
      } on _BreakSignal catch (b) {
        if (b.label != null && b.label != stmt.label) rethrow;
      }
      return;
    }
    if (stmt is ScThrowStmt) throw _JsThrown(await _evalAsync(stmt.argument, env));
    if (stmt is ScIfStmt) {
      if (_isTruthy(await _evalAsync(stmt.test, env))) {
        await _execStmtAsync(stmt.consequent, env);
      } else if (stmt.alternate != null) {
        await _execStmtAsync(stmt.alternate!, env);
      }
      return;
    }
    if (stmt is ScWhileStmt ||
        stmt is ScDoWhileStmt ||
        stmt is ScForStmt ||
        stmt is ScForOfInStmt) {
      await _execLoopAsync(stmt, env);
      return;
    }
    if (stmt is ScSwitchStmt) {
      final disc = await _evalAsync(stmt.discriminant, env);
      var matched = false;
      var defaultIdx = -1;
      for (var i = 0; i < stmt.cases.length; i++) {
        final c = stmt.cases[i];
        if (c.test == null) {
          defaultIdx = i;
          if (!matched) continue;
        } else if (!matched && _strictEq(disc, await _evalAsync(c.test!, env))) {
          matched = true;
        }
        if (matched) {
          try {
            for (final s in c.consequent) {
              await _execStmtAsync(s, env);
            }
          } on _BreakSignal catch (b) {
            if (b.label != null) rethrow;
            return;
          }
        }
      }
      if (!matched && defaultIdx >= 0) {
        try {
          for (var i = defaultIdx; i < stmt.cases.length; i++) {
            for (final s in stmt.cases[i].consequent) {
              await _execStmtAsync(s, env);
            }
          }
        } on _BreakSignal catch (b) {
          if (b.label != null) rethrow;
          return;
        }
      }
      return;
    }
    if (stmt is ScTryStmt) {
      try {
        await _execBlockAsync(stmt.block, _JsEnv(env));
      } on _JsThrown catch (err) {
        if (stmt.catchBlock != null) {
          final cEnv = _JsEnv(env);
          if (stmt.catchPattern != null) {
            await _bindPatternAsync(stmt.catchPattern!, err.value, cEnv, isConst: false);
          } else if (stmt.catchParam != null) {
            cEnv.define(stmt.catchParam!, err.value);
          }
          await _execBlockAsync(stmt.catchBlock!, cEnv);
        } else {
          rethrow;
        }
      } catch (err) {
        if (err is _ReturnSignal || err is _BreakSignal || err is _ContinueSignal) rethrow;
        if (stmt.catchBlock != null) {
          final cEnv = _JsEnv(env);
          final errObj = <String, Object?>{'message': err.toString()};
          if (stmt.catchPattern != null) {
            await _bindPatternAsync(stmt.catchPattern!, errObj, cEnv, isConst: false);
          } else if (stmt.catchParam != null) {
            cEnv.define(stmt.catchParam!, errObj);
          }
          await _execBlockAsync(stmt.catchBlock!, cEnv);
        } else {
          rethrow;
        }
      } finally {
        if (stmt.finallyBlock != null) {
          await _execBlockAsync(stmt.finallyBlock!, _JsEnv(env));
        }
      }
    }
  }

  Future<void> _execLoopAsync(ScStmt stmt, _JsEnv env, {String? label}) async {
    if (stmt is ScWhileStmt) {
      while (_isTruthy(await _evalAsync(stmt.test, env))) {
        _tickStep();
        try {
          await _execStmtAsync(stmt.body, env);
        } on _BreakSignal catch (b) {
          if (b.label != null && b.label != label) rethrow;
          break;
        } on _ContinueSignal catch (c) {
          if (c.label != null && c.label != label) rethrow;
          continue;
        }
      }
      return;
    }
    if (stmt is ScDoWhileStmt) {
      do {
        _tickStep();
        try {
          await _execStmtAsync(stmt.body, env);
        } on _BreakSignal catch (b) {
          if (b.label != null && b.label != label) rethrow;
          break;
        } on _ContinueSignal catch (c) {
          if (c.label != null && c.label != label) rethrow;
        }
      } while (_isTruthy(await _evalAsync(stmt.test, env)));
      return;
    }
    if (stmt is ScForStmt) {
      final loopEnv = _JsEnv(env);
      if (stmt.init is ScVarDecl) {
        await _execStmtAsync(stmt.init as ScVarDecl, loopEnv);
      } else if (stmt.init is ScExpr) {
        await _evalAsync(stmt.init as ScExpr, loopEnv);
      }
      while (stmt.test == null || _isTruthy(await _evalAsync(stmt.test!, loopEnv))) {
        _tickStep();
        try {
          await _execStmtAsync(stmt.body, _JsEnv(loopEnv));
        } on _BreakSignal catch (b) {
          if (b.label != null && b.label != label) rethrow;
          break;
        } on _ContinueSignal catch (c) {
          if (c.label != null && c.label != label) rethrow;
        }
        if (stmt.update != null) await _evalAsync(stmt.update!, loopEnv);
      }
      return;
    }
    if (stmt is ScForOfInStmt) {
      final rhs = await _evalAsync(stmt.right, env);
      final Iterable<Object?> items = stmt.isIn
          ? (rhs is Map
              ? rhs.keys
                  .map((k) => k.toString())
                  .where((k) => !k.startsWith('__gb_') && k != '__ctor__' && k != '__call__')
              : (rhs is List ? List<Object?>.generate(rhs.length, (i) => i.toString()) : const []))
          : (_extractIterable(rhs) ?? (rhs is String ? rhs.split('') : const <Object?>[]));
      for (final item in items) {
        _tickStep();
        final iterEnv = _JsEnv(env);
        if (stmt.declKind == null && stmt.left is ScIdentPattern) {
          env.set((stmt.left as ScIdentPattern).name, item);
        } else {
          await _bindPatternAsync(stmt.left, item, iterEnv, isConst: stmt.declKind == 'const');
        }
        try {
          await _execStmtAsync(stmt.body, iterEnv);
        } on _BreakSignal catch (b) {
          if (b.label != null && b.label != label) rethrow;
          break;
        } on _ContinueSignal catch (c) {
          if (c.label != null && c.label != label) rethrow;
          continue;
        }
      }
    }
  }

  Future<Object?> _evalAsync(ScExpr expr, _JsEnv env) async {
    _tickStep();
    if (expr is ScAwaitExpr) {
      final val = await _evalAsync(expr.argument, env);
      if (val is ScriptingPromise) return await val.future;
      return val is Future ? await val : val;
    }
    if (expr is ScLiteralExpr || expr is ScRegexLiteralExpr || expr is ScIdentExpr || expr is ScFuncExpr) {
      return _evalSync(expr, env);
    }
    if (expr is ScTemplateLiteralExpr) {
      final sb = StringBuffer();
      for (final p in expr.parts) {
        if (p.text != null) {
          sb.write(p.text);
        } else if (p.expr != null) {
          sb.write(_toJsString(await _evalAsync(p.expr!, env)));
        }
      }
      return sb.toString();
    }
    if (expr is ScArrayExpr) {
      final out = <Object?>[];
      for (final e in expr.elements) {
        final val = await _evalAsync(e.expr, env);
        if (e.isSpread) {
          final iter = _extractIterable(val);
          if (iter != null) {
            out.addAll(iter);
          } else if (val is String) {
            out.addAll(val.split(''));
          }
        } else {
          out.add(val);
        }
      }
      return out;
    }
    if (expr is ScObjectExpr) {
      final out = <String, Object?>{};
      Map<String, ScriptingCallable>? getters;
      Map<String, ScriptingCallable>? setters;
      for (final e in expr.entries) {
        if (e.isSpread) {
          final val = await _evalAsync(e.value, env);
          if (val is Map) {
            val.forEach((k, v) {
              final ks = k.toString();
              if (!ks.startsWith('__gb_')) out[ks] = v;
            });
          }
        } else {
          final key = e.staticKey ?? _toJsString(await _evalAsync(e.keyExpr!, env));
          final val = await _evalAsync(e.value, env);
          if (e.kind == 'get' && val is ScriptingCallable) {
            (getters ??= <String, ScriptingCallable>{})[key] = val;
          } else if (e.kind == 'set' && val is ScriptingCallable) {
            (setters ??= <String, ScriptingCallable>{})[key] = val;
          } else {
            out[key] = val;
          }
        }
      }
      if (getters != null) out['__gb_getters__'] = getters;
      if (setters != null) out['__gb_setters__'] = setters;
      return out;
    }
    if (expr is ScSequenceExpr) {
      Object? last;
      for (final sub in expr.expressions) {
        last = await _evalAsync(sub, env);
      }
      return last;
    }
    if (expr is ScClassExpr) {
      return _defineClassAsync(expr.decl, env);
    }
    if (expr is ScUnaryExpr) {
      if (expr.op == 'delete' && expr.argument is ScMemberExpr) {
        final m = expr.argument as ScMemberExpr;
        final target = await _evalAsync(m.object, env);
        final prop = m.computed
            ? await _evalAsync(m.property, env)
            : (m.property as ScLiteralExpr).value;
        if (target is Map) {
          target.remove(prop?.toString() ?? '');
          return true;
        }
        return false;
      }
      return _applyUnary(expr.op, await _evalAsync(expr.argument, env));
    }
    if (expr is ScUpdateExpr) {
      final oldNum = _toNum(await _evalAsync(expr.argument, env));
      final nextNum = expr.op == '++' ? oldNum + 1 : oldNum - 1;
      await _assignTargetAsync(expr.argument, nextNum, env);
      return expr.prefix ? nextNum : oldNum;
    }
    if (expr is ScBinaryExpr) {
      if (expr.op == '&&') {
        final l = await _evalAsync(expr.left, env);
        return _isTruthy(l) ? await _evalAsync(expr.right, env) : l;
      }
      if (expr.op == '||') {
        final l = await _evalAsync(expr.left, env);
        return _isTruthy(l) ? l : await _evalAsync(expr.right, env);
      }
      if (expr.op == '??') {
        final l = await _evalAsync(expr.left, env);
        return l ?? await _evalAsync(expr.right, env);
      }
      final l = await _evalAsync(expr.left, env);
      final r = await _evalAsync(expr.right, env);
      return _applyBinary(expr.op, l, r);
    }
    if (expr is ScConditionalExpr) {
      return _isTruthy(await _evalAsync(expr.test, env))
          ? await _evalAsync(expr.consequent, env)
          : await _evalAsync(expr.alternate, env);
    }
    if (expr is ScAssignExpr) {
      Object? next;
      if (expr.op == '=') {
        next = await _evalAsync(expr.right, env);
      } else {
        final prev = await _evalAsync(expr.left, env);
        final rhs = await _evalAsync(expr.right, env);
        next = _applyCompoundAssign(expr.op, prev, () => rhs);
      }
      await _assignTargetAsync(expr.left, next, env);
      return next;
    }
    if (expr is ScMemberExpr) {
      final obj = await _evalAsync(expr.object, env);
      if (obj == null) return null;
      final prop = expr.computed ? await _evalAsync(expr.property, env) : (expr.property as ScLiteralExpr).value;
      return _getProperty(obj, prop);
    }
    if (expr is ScCallExpr) {
      Object? thisObj;
      Object? callee;
      final isOptionalChain = expr.optional || _hasOptionalInChain(expr.callee);
      if (expr.callee is ScMemberExpr) {
        final m = expr.callee as ScMemberExpr;
        thisObj = await _evalAsync(m.object, env);
        if (thisObj == null && isOptionalChain) return null;
        final prop = m.computed ? await _evalAsync(m.property, env) : (m.property as ScLiteralExpr).value;
        callee = thisObj != null ? _getProperty(thisObj, prop) : null;
        if (thisObj is Map && thisObj.containsKey('__gb_super_this__')) {
          thisObj = thisObj['__gb_super_this__'];
        }
      } else {
        callee = await _evalAsync(expr.callee, env);
      }
      if (callee is Map && callee['__call__'] is ScriptingCallable) {
        callee = callee['__call__'];
      }
      if (callee == null && isOptionalChain) return null;
      if (callee is! ScriptingCallable) {
        if (isOptionalChain) return null;
        final label = _describeCallee(expr.callee);
        throw ScriptingRuntimeError('尝试调用非函数对象 ($label = $callee)');
      }
      final args = <Object?>[];
      for (final a in expr.args) {
        final val = await _evalAsync(a.expr, env);
        if (a.isSpread) {
          final iter = _extractIterable(val);
          if (iter != null) {
            args.addAll(iter);
          } else if (val is String) {
            args.addAll(val.split(''));
          }
        } else {
          args.add(val);
        }
      }
      final res = callee.callSync(args, thisObj: thisObj);
      return res is Future ? ScriptingPromise(res) : res;
    }
    if (expr is ScNewExpr) {
      final callee = await _evalAsync(expr.callee, env);
      final args = <Object?>[];
      for (final a in expr.args) {
        final val = await _evalAsync(a.expr, env);
        if (a.isSpread && val is Iterable) {
          args.addAll(val);
        } else {
          args.add(val);
        }
      }
      if (callee is Map && callee['__ctor__'] is ScriptingCallable) {
        return (callee['__ctor__'] as ScriptingCallable).callSync(args);
      }
      if (callee is ScriptingCallable) return callee.callSync(args);
      return <String, Object?>{};
    }
    if (expr is ScJsxElementExpr) {
      return _evalJsxSync(expr, env);
    }
    return null;
  }

  Future<void> _assignTargetAsync(ScExpr target, Object? value, _JsEnv env) async {
    if (target is ScIdentExpr) {
      env.set(target.name, value);
      return;
    }
    if (target is ScMemberExpr) {
      final obj = await _evalAsync(target.object, env);
      final prop = target.computed
          ? await _evalAsync(target.property, env)
          : (target.property as ScLiteralExpr).value;
      _setProperty(obj, prop, value);
      return;
    }
    if (target is ScAssignExpr && target.op == '=') {
      final resolved = value ?? await _evalAsync(target.right, env);
      await _assignTargetAsync(target.left, resolved, env);
      return;
    }
    if (target is ScArrayExpr) {
      final list = _extractIterable(value) ?? const <Object?>[];
      for (var i = 0; i < target.elements.length; i++) {
        final el = target.elements[i];
        if (el.isSpread) {
          final rest = i < list.length ? list.sublist(i) : <Object?>[];
          await _assignTargetAsync(el.expr, rest, env);
          break;
        }
        if (el.expr is ScLiteralExpr && (el.expr as ScLiteralExpr).value == null) continue;
        await _assignTargetAsync(el.expr, i < list.length ? list[i] : null, env);
      }
      return;
    }
    if (target is ScObjectExpr) {
      final map = value is Map ? value : const <String, Object?>{};
      final consumed = <String>{};
      for (final entry in target.entries) {
        if (entry.isSpread) {
          final rest = <String, Object?>{};
          map.forEach((k, v) {
            final ks = k.toString();
            if (!consumed.contains(ks) && !ks.startsWith('__gb_')) rest[ks] = v;
          });
          await _assignTargetAsync(entry.value, rest, env);
        } else {
          final key = entry.staticKey ?? _toJsString(await _evalAsync(entry.keyExpr!, env));
          consumed.add(key);
          await _assignTargetAsync(entry.value, _getProperty(map, key), env);
        }
      }
    }
  }

  // -------------------------------------------------------------------------
  // JS Operators & Built-in Prototype Methods (Array / String / Number / Map)
  // -------------------------------------------------------------------------

  static String _describeCallee(ScExpr expr) {
    if (expr is ScIdentExpr) return expr.name;
    if (expr is ScMemberExpr) {
      final obj = _describeCallee(expr.object);
      final prop = expr.computed
          ? '[...]'
          : (expr.property is ScLiteralExpr ? (expr.property as ScLiteralExpr).value.toString() : '?');
      return '$obj.$prop';
    }
    if (expr is ScCallExpr) return '${_describeCallee(expr.callee)}()';
    return expr.runtimeType.toString();
  }

  static bool _hasOptionalInChain(ScExpr expr) {
    if (expr is ScMemberExpr) return expr.optional || _hasOptionalInChain(expr.object);
    if (expr is ScCallExpr) return expr.optional || _hasOptionalInChain(expr.callee);
    return false;
  }

  Object? _getProperty(Object obj, Object? prop) {
    final key = prop?.toString() ?? '';
    if (obj is Map) {
      if (obj.containsKey('__gb_modifiers_chain__')) {
        if (obj.containsKey(key)) return obj[key];
        final ops = obj['__gb_modifiers_ops__'] as List<Map<String, Object?>>;
        return ScriptingHostFunction.sync((args) {
          final Object? val = args.isEmpty
              ? true
              : (args.length == 1 ? args.first : List<Object?>.of(args));
          ops.add(<String, Object?>{'name': key, 'value': val});
          return obj;
        });
      }
      if (obj.containsKey('__gb_observable__') && key == 'value') {
        return (obj['__gb_observable__'] as ScriptingObservable).value;
      }
      if (obj.containsKey('__gb_map__') && key == 'size') {
        return (obj['__gb_map__'] as Map<Object?, Object?>).length;
      }
      if (obj.containsKey('__gb_set__') && key == 'size') {
        return (obj['__gb_set__'] as List<Object?>).length;
      }
      if (obj.containsKey('__gb_usp__') && key == 'size') {
        return (obj['__gb_usp__'] as List<List<String>>).length;
      }
      if (obj.containsKey('__gb_headers__')) {
        if (obj.containsKey(key)) return obj[key];
        final h = obj['__gb_headers__'] as Map<String, String>;
        final lk = key.toLowerCase();
        if (h.containsKey(lk)) return h[lk];
        return null;
      }
      if (obj.containsKey('__gb_uint8__')) {
        final bytes = obj['__gb_uint8__'] as List<int>;
        if (key == 'length' || key == 'byteLength') return bytes.length;
        final idx = prop is num ? prop.toInt() : int.tryParse(key);
        if (idx != null) return (idx >= 0 && idx < bytes.length) ? bytes[idx] : null;
      }
      if (obj.containsKey('__gb_super__')) {
        final superDef = obj['__gb_super__'] as _ScClassDef;
        final thisObj = obj['__gb_super_this__'];
        final getter = superDef.lookupGetter(key);
        if (getter != null) return getter.callSync(const [], thisObj: thisObj);
        return superDef.lookupMethod(key);
      }
      if (obj.containsKey('__gb_instance_of__')) {
        final clsDef = obj['__gb_instance_of__'] as _ScClassDef;
        if (obj.containsKey(key)) return obj[key];
        final getter = clsDef.lookupGetter(key);
        if (getter != null) return getter.callSync(const [], thisObj: obj);
        final method = clsDef.lookupMethod(key);
        if (method != null) return method;
      }
      if (obj.containsKey('__gb_getters__')) {
        final getters = obj['__gb_getters__'] as Map<String, ScriptingCallable>;
        final getter = getters[key];
        if (getter != null) return getter.callSync(const [], thisObj: obj);
      }
      if (obj.containsKey(key)) return obj[key];
      if (obj.containsKey(prop)) return obj[prop];
      if (key == 'hasOwnProperty') {
        return ScriptingHostFunction.sync((a) => obj.containsKey(a.firstOrNull?.toString() ?? ''));
      }
      if (key == 'toString') {
        return ScriptingHostFunction.sync((_) => '[object Object]');
      }
      return null;
    }
    if (obj is ScriptingCallable) {
      if (key == 'call') {
        return ScriptingHostFunction.sync((a) {
          final boundThis = a.isNotEmpty ? a.first : null;
          final rest = a.length > 1 ? a.sublist(1) : const <Object?>[];
          return obj.callSync(rest, thisObj: boundThis);
        });
      }
      if (key == 'apply') {
        return ScriptingHostFunction.sync((a) {
          final boundThis = a.isNotEmpty ? a.first : null;
          final argList = a.length > 1 ? (_extractIterable(a[1]) ?? const <Object?>[]) : const <Object?>[];
          return obj.callSync(argList, thisObj: boundThis);
        });
      }
      if (key == 'bind') {
        return ScriptingHostFunction.sync((a) {
          final boundThis = a.isNotEmpty ? a.first : null;
          final preArgs = a.length > 1 ? a.sublist(1) : const <Object?>[];
          return ScriptingHostFunction.sync(
            (callArgs) => obj.callSync([...preArgs, ...callArgs], thisObj: boundThis),
          );
        });
      }
      if (key == 'name') return obj is _ScUserFunction ? (obj.name ?? '') : '';
      if (key == 'length') return obj is _ScUserFunction ? obj.params.length : 0;
      return null;
    }
    if (obj is List) {
      if (key == 'length') return obj.length;
      final idx = prop is num ? prop.toInt() : int.tryParse(key);
      if (idx != null) return (idx >= 0 && idx < obj.length) ? obj[idx] : null;
      return _arrayMethod(obj, key);
    }
    if (obj is String) {
      if (key == 'length') return obj.length;
      final idx = prop is num ? prop.toInt() : int.tryParse(key);
      if (idx != null) return (idx >= 0 && idx < obj.length) ? obj[idx] : null;
      return _stringMethod(obj, key);
    }
    if (obj is num) {
      return _numberMethod(obj, key);
    }
    if (obj is _ScRegExp) {
      if (key == 'source') return obj.source;
      if (key == 'flags') return obj.flags;
      if (key == 'global') return obj.global;
      if (key == 'ignoreCase') return obj.ignoreCase;
      if (key == 'multiline') return obj.multiline;
      if (key == 'test') {
        return ScriptingHostFunction.sync((a) => obj.regex.hasMatch(a.firstOrNull?.toString() ?? ''));
      }
      if (key == 'exec') {
        return ScriptingHostFunction.sync((a) {
          final m = obj.regex.firstMatch(a.firstOrNull?.toString() ?? '');
          if (m == null) return null;
          return [for (var i = 0; i <= m.groupCount; i++) m.group(i)];
        });
      }
      return null;
    }
    if (obj is ScriptingPromise) {
      Object? unwrapRejectedError(Object err) {
        if (err is _JsThrown) return err.value;
        return <String, Object?>{
          '__gb_error__': true,
          'name': 'Error',
          'message': err.toString(),
        };
      }

      if (key == 'then') {
        return ScriptingHostFunction.sync((a) {
          final onFulfilled = a.isNotEmpty ? _asCallable(a[0]) : null;
          final onRejected = a.length > 1 ? _asCallable(a[1]) : null;
          return ScriptingPromise(
            obj.future.then<Object?>(
              (val) => onFulfilled != null ? onFulfilled.callAsync([val]) : val,
              onError: onRejected != null
                  ? (Object err) => onRejected.callAsync([unwrapRejectedError(err)])
                  : null,
            ),
          );
        });
      }
      if (key == 'catch') {
        return ScriptingHostFunction.sync((a) {
          final onRejected = a.isNotEmpty ? _asCallable(a[0]) : null;
          return ScriptingPromise(
            obj.future.catchError((Object err) {
              if (onRejected != null) {
                return onRejected.callAsync([unwrapRejectedError(err)]);
              }
              return null;
            }),
          );
        });
      }
      if (key == 'finally') {
        return ScriptingHostFunction.sync((a) {
          final onFinally = a.isNotEmpty ? _asCallable(a[0]) : null;
          return ScriptingPromise(
            obj.future.whenComplete(() async {
              if (onFinally != null) {
                await onFinally.callAsync(const []);
              }
            }),
          );
        });
      }
      return null;
    }
    if (obj is RegExp) {
      if (key == 'test') {
        return ScriptingHostFunction.sync((a) => obj.hasMatch(a.firstOrNull?.toString() ?? ''));
      }
      if (key == 'exec') {
        return ScriptingHostFunction.sync((a) {
          final m = obj.firstMatch(a.firstOrNull?.toString() ?? '');
          if (m == null) return null;
          return [for (var i = 0; i <= m.groupCount; i++) m.group(i)];
        });
      }
    }
    return null;
  }

  void _setProperty(Object? obj, Object? prop, Object? value) {
    if (obj is Map) {
      final key = prop?.toString() ?? '';
      if (obj.containsKey('__gb_observable__') && key == 'value') {
        (obj['__gb_observable__'] as ScriptingObservable).setValue(value);
        obj['value'] = value;
        return;
      }
      if (obj.containsKey('__gb_uint8__')) {
        final bytes = obj['__gb_uint8__'] as List<int>;
        final idx = prop is num ? prop.toInt() : int.tryParse(key);
        if (idx != null && idx >= 0 && idx < bytes.length) {
          bytes[idx] = _toNum(value).toInt() & 0xFF;
        }
        return;
      }
      if (obj.containsKey('__gb_instance_of__')) {
        final clsDef = obj['__gb_instance_of__'] as _ScClassDef;
        final setter = clsDef.lookupSetter(key);
        if (setter != null) {
          setter.callSync([value], thisObj: obj);
          return;
        }
      }
      if (obj.containsKey('__gb_setters__')) {
        final setters = obj['__gb_setters__'] as Map<String, ScriptingCallable>;
        final setter = setters[key];
        if (setter != null) {
          setter.callSync([value], thisObj: obj);
          return;
        }
      }
      obj[key] = value;
      return;
    }
    if (obj is List) {
      final idx = prop is num ? prop.toInt() : int.tryParse(prop?.toString() ?? '');
      if (idx != null && idx >= 0) {
        while (obj.length <= idx) {
          obj.add(null);
        }
        obj[idx] = value;
      }
    }
  }

  ScriptingHostFunction? _arrayMethod(List<Object?> list, String name) {
    switch (name) {
      case 'map':
        return ScriptingHostFunction.sync((a) {
          final fn = _asCallable(a.firstOrNull);
          if (fn == null) return <Object?>[];
          return <Object?>[
            for (var i = 0; i < list.length; i++) fn.callSync([list[i], i, list]),
          ];
        });
      case 'filter':
        return ScriptingHostFunction.sync((a) {
          final fn = _asCallable(a.firstOrNull);
          if (fn == null) return List<Object?>.from(list);
          return <Object?>[
            for (var i = 0; i < list.length; i++)
              if (_isTruthy(fn.callSync([list[i], i, list]))) list[i],
          ];
        });
      case 'reduce':
        return ScriptingHostFunction.sync((a) {
          final fn = _asCallable(a.firstOrNull);
          if (fn == null) return null;
          var hasInit = a.length > 1;
          if (!hasInit && list.isEmpty) return null;
          var acc = hasInit ? a[1] : list.first;
          for (var i = hasInit ? 0 : 1; i < list.length; i++) {
            acc = fn.callSync([acc, list[i], i, list]);
          }
          return acc;
        });
      case 'forEach':
        return ScriptingHostFunction.sync((a) {
          final fn = _asCallable(a.firstOrNull);
          if (fn != null) {
            for (var i = 0; i < list.length; i++) {
              fn.callSync([list[i], i, list]);
            }
          }
          return null;
        });
      case 'find':
        return ScriptingHostFunction.sync((a) {
          final fn = _asCallable(a.firstOrNull);
          if (fn == null) return null;
          for (var i = 0; i < list.length; i++) {
            if (_isTruthy(fn.callSync([list[i], i, list]))) return list[i];
          }
          return null;
        });
      case 'findIndex':
        return ScriptingHostFunction.sync((a) {
          final fn = _asCallable(a.firstOrNull);
          if (fn == null) return -1;
          for (var i = 0; i < list.length; i++) {
            if (_isTruthy(fn.callSync([list[i], i, list]))) return i;
          }
          return -1;
        });
      case 'some':
        return ScriptingHostFunction.sync((a) {
          final fn = _asCallable(a.firstOrNull);
          if (fn == null) return false;
          for (var i = 0; i < list.length; i++) {
            if (_isTruthy(fn.callSync([list[i], i, list]))) return true;
          }
          return false;
        });
      case 'every':
        return ScriptingHostFunction.sync((a) {
          final fn = _asCallable(a.firstOrNull);
          if (fn == null) return true;
          for (var i = 0; i < list.length; i++) {
            if (!_isTruthy(fn.callSync([list[i], i, list]))) return false;
          }
          return true;
        });
      case 'includes':
        return ScriptingHostFunction.sync((a) => list.any((e) => _strictEq(e, a.firstOrNull)));
      case 'indexOf':
        return ScriptingHostFunction.sync((a) => list.indexWhere((e) => _strictEq(e, a.firstOrNull)));
      case 'join':
        return ScriptingHostFunction.sync((a) {
          final sep = a.isNotEmpty && a.first != null ? a.first.toString() : ',';
          return list.map(_toJsString).join(sep);
        });
      case 'fill':
        return ScriptingHostFunction.sync((a) {
          final val = a.firstOrNull;
          final len = list.length;
          var s = a.length > 1 && a[1] != null ? _toNum(a[1]).toInt() : 0;
          var e = a.length > 2 && a[2] != null ? _toNum(a[2]).toInt() : len;
          if (s < 0) s = (len + s).clamp(0, len);
          if (e < 0) e = (len + e).clamp(0, len);
          s = s.clamp(0, len);
          e = e.clamp(s, len);
          for (var i = s; i < e; i++) {
            list[i] = val;
          }
          return list;
        });
      case 'subarray':
      case 'slice':
        return ScriptingHostFunction.sync((a) {
          final len = list.length;
          var start = a.isNotEmpty ? _toNum(a[0]).toInt() : 0;
          var end = a.length > 1 && a[1] != null ? _toNum(a[1]).toInt() : len;
          if (start < 0) start = (len + start).clamp(0, len);
          if (end < 0) end = (len + end).clamp(0, len);
          start = start.clamp(0, len);
          end = end.clamp(start, len);
          return list.sublist(start, end);
        });
      case 'concat':
        return ScriptingHostFunction.sync((a) {
          final out = List<Object?>.from(list);
          for (final item in a) {
            if (item is List) {
              out.addAll(item);
            } else {
              out.add(item);
            }
          }
          return out;
        });
      case 'push':
        return ScriptingHostFunction.sync((a) {
          list.addAll(a);
          return list.length;
        });
      case 'pop':
        return ScriptingHostFunction.sync((_) => list.isEmpty ? null : list.removeLast());
      case 'shift':
        return ScriptingHostFunction.sync((_) => list.isEmpty ? null : list.removeAt(0));
      case 'unshift':
        return ScriptingHostFunction.sync((a) {
          list.insertAll(0, a);
          return list.length;
        });
      case 'splice':
        return ScriptingHostFunction.sync((a) {
          final start = (a.isNotEmpty ? _toNum(a[0]).toInt() : 0).clamp(0, list.length);
          final delCount = (a.length > 1 ? _toNum(a[1]).toInt() : list.length - start)
              .clamp(0, list.length - start);
          final removed = list.sublist(start, start + delCount);
          list.removeRange(start, start + delCount);
          if (a.length > 2) list.insertAll(start, a.sublist(2));
          return removed;
        });
      case 'reverse':
        return ScriptingHostFunction.sync((_) {
          final rev = list.reversed.toList();
          list
            ..clear()
            ..addAll(rev);
          return list;
        });
      case 'sort':
        return ScriptingHostFunction.sync((a) {
          final cmp = _asCallable(a.firstOrNull);
          list.sort((x, y) {
            if (cmp != null) return _toNum(cmp.callSync([x, y])).round();
            return _toJsString(x).compareTo(_toJsString(y));
          });
          return list;
        });
      case 'flat':
        return ScriptingHostFunction.sync((a) {
          final depth = a.isNotEmpty ? _toNum(a[0]).toInt().clamp(0, 10) : 1;
          List<Object?> flatten(List<Object?> src, int d) {
            final out = <Object?>[];
            for (final e in src) {
              if (d > 0 && e is List) {
                out.addAll(flatten(e.cast<Object?>(), d - 1));
              } else {
                out.add(e);
              }
            }
            return out;
          }

          return flatten(list, depth);
        });
      case 'flatMap':
        return ScriptingHostFunction.sync((a) {
          final fn = _asCallable(a.firstOrNull);
          if (fn == null) return <Object?>[];
          final out = <Object?>[];
          for (var i = 0; i < list.length; i++) {
            final res = fn.callSync([list[i], i, list]);
            if (res is List) {
              out.addAll(res);
            } else {
              out.add(res);
            }
          }
          return out;
        });
      case 'findLast':
        return ScriptingHostFunction.sync((a) {
          final fn = _asCallable(a.firstOrNull);
          if (fn == null) return null;
          for (var i = list.length - 1; i >= 0; i--) {
            if (_isTruthy(fn.callSync([list[i], i, list]))) return list[i];
          }
          return null;
        });
      case 'findLastIndex':
        return ScriptingHostFunction.sync((a) {
          final fn = _asCallable(a.firstOrNull);
          if (fn == null) return -1;
          for (var i = list.length - 1; i >= 0; i--) {
            if (_isTruthy(fn.callSync([list[i], i, list]))) return i;
          }
          return -1;
        });
      case 'lastIndexOf':
        return ScriptingHostFunction.sync((a) {
          for (var i = list.length - 1; i >= 0; i--) {
            if (_strictEq(list[i], a.firstOrNull)) return i;
          }
          return -1;
        });
      case 'reduceRight':
        return ScriptingHostFunction.sync((a) {
          final fn = _asCallable(a.firstOrNull);
          if (fn == null) return null;
          final hasInit = a.length > 1;
          if (!hasInit && list.isEmpty) return null;
          var acc = hasInit ? a[1] : list.last;
          for (var i = hasInit ? list.length - 1 : list.length - 2; i >= 0; i--) {
            acc = fn.callSync([acc, list[i], i, list]);
          }
          return acc;
        });
      case 'toSorted':
        return ScriptingHostFunction.sync((a) {
          final copy = List<Object?>.from(list);
          final cmp = _asCallable(a.firstOrNull);
          copy.sort((x, y) {
            if (cmp != null) return _toNum(cmp.callSync([x, y])).round();
            return _toJsString(x).compareTo(_toJsString(y));
          });
          return copy;
        });
      case 'toReversed':
        return ScriptingHostFunction.sync((_) => list.reversed.toList());
      case 'at':
        return ScriptingHostFunction.sync((a) {
          final idx = _toNum(a.firstOrNull).toInt();
          final resolved = idx < 0 ? list.length + idx : idx;
          return (resolved >= 0 && resolved < list.length) ? list[resolved] : null;
        });
      case 'keys':
        return ScriptingHostFunction.sync((_) => <Object?>[for (var i = 0; i < list.length; i++) i]);
      case 'values':
        return ScriptingHostFunction.sync((_) => List<Object?>.from(list));
      case 'entries':
        return ScriptingHostFunction.sync((_) => <Object?>[for (var i = 0; i < list.length; i++) <Object?>[i, list[i]]]);
      case 'toSpliced':
        return ScriptingHostFunction.sync((a) {
          final copy = List<Object?>.from(list);
          final start = (a.isNotEmpty ? _toNum(a[0]).toInt() : 0).clamp(0, copy.length);
          final delCount = (a.length > 1 ? _toNum(a[1]).toInt() : copy.length - start).clamp(0, copy.length - start);
          copy.removeRange(start, start + delCount);
          if (a.length > 2) copy.insertAll(start, a.sublist(2));
          return copy;
        });
      case 'with':
        return ScriptingHostFunction.sync((a) {
          final copy = List<Object?>.from(list);
          var idx = _toNum(a.firstOrNull).toInt();
          if (idx < 0) idx += copy.length;
          if (idx >= 0 && idx < copy.length) copy[idx] = a.length > 1 ? a[1] : null;
          return copy;
        });
      case 'toString':
        return ScriptingHostFunction.sync((_) => list.map(_toJsString).join(','));
      default:
        return null;
    }
  }

  ScriptingHostFunction? _stringMethod(String s, String name) {
    switch (name) {
      case 'trim':
        return ScriptingHostFunction.sync((_) => s.trim());
      case 'trimStart':
      case 'trimLeft':
        return ScriptingHostFunction.sync((_) => s.trimLeft());
      case 'trimEnd':
      case 'trimRight':
        return ScriptingHostFunction.sync((_) => s.trimRight());
      case 'toLowerCase':
      case 'toLocaleLowerCase':
        return ScriptingHostFunction.sync((_) => s.toLowerCase());
      case 'toUpperCase':
      case 'toLocaleUpperCase':
        return ScriptingHostFunction.sync((_) => s.toUpperCase());
      case 'normalize':
        return ScriptingHostFunction.sync((_) => s);
      case 'localeCompare':
        return ScriptingHostFunction.sync((a) => s.compareTo(_toJsString(a.firstOrNull)));
      case 'concat':
        return ScriptingHostFunction.sync((a) => s + a.map(_toJsString).join());
      case 'toString':
      case 'valueOf':
      case 'toWellFormed':
        return ScriptingHostFunction.sync((_) => s);
      case 'isWellFormed':
        return ScriptingHostFunction.sync((_) => true);
      case 'includes':
        return ScriptingHostFunction.sync((a) => s.contains(a.firstOrNull?.toString() ?? ''));
      case 'startsWith':
        return ScriptingHostFunction.sync((a) => s.startsWith(a.firstOrNull?.toString() ?? ''));
      case 'endsWith':
        return ScriptingHostFunction.sync((a) => s.endsWith(a.firstOrNull?.toString() ?? ''));
      case 'indexOf':
        return ScriptingHostFunction.sync((a) => s.indexOf(a.firstOrNull?.toString() ?? ''));
      case 'lastIndexOf':
        return ScriptingHostFunction.sync((a) => s.lastIndexOf(a.firstOrNull?.toString() ?? ''));
      case 'split':
        return ScriptingHostFunction.sync((a) {
          if (a.isEmpty) return <Object?>[s];
          final sep = a.first;
          if (sep is _ScRegExp) return s.split(sep.regex).cast<Object?>().toList();
          if (sep is RegExp) return s.split(sep).cast<Object?>().toList();
          return s.split(sep.toString()).cast<Object?>().toList();
        });
      case 'substr':
        return ScriptingHostFunction.sync((a) {
          final len = s.length;
          var start = a.isNotEmpty ? _toNum(a[0]).toInt() : 0;
          if (start < 0) start = (len + start).clamp(0, len);
          if (start >= len) return '';
          final count = a.length > 1 && a[1] != null ? _toNum(a[1]).toInt() : len - start;
          if (count <= 0) return '';
          final end = (start + count).clamp(start, len);
          return s.substring(start, end);
        });
      case 'slice':
      case 'substring':
        return ScriptingHostFunction.sync((a) {
          final len = s.length;
          var start = a.isNotEmpty ? _toNum(a[0]).toInt() : 0;
          var end = a.length > 1 && a[1] != null ? _toNum(a[1]).toInt() : len;
          if (name == 'slice') {
            if (start < 0) start = (len + start).clamp(0, len);
            if (end < 0) end = (len + end).clamp(0, len);
          }
          start = start.clamp(0, len);
          end = end.clamp(start, len);
          return s.substring(start, end);
        });
      case 'replace':
        return ScriptingHostFunction.sync((a) {
          if (a.length < 2) return s;
          final target = a[0];
          final repArg = a[1];
          String evalRep(Match m) {
            if (repArg is ScriptingCallable) {
              final groups = <Object?>[
                for (var i = 0; i <= m.groupCount; i++) m.group(i),
                m.start,
                s,
              ];
              return _toJsString(repArg.callSync(groups));
            }
            return _toJsString(repArg);
          }

          if (target is _ScRegExp) {
            return target.global
                ? s.replaceAllMapped(target.regex, evalRep)
                : s.replaceFirstMapped(target.regex, evalRep);
          }
          if (target is RegExp) {
            return s.replaceFirstMapped(target, evalRep);
          }
          return s.replaceFirstMapped(target.toString(), evalRep);
        });
      case 'replaceAll':
        return ScriptingHostFunction.sync((a) {
          if (a.length < 2) return s;
          final target = a[0];
          final repArg = a[1];
          String evalRep(Match m) {
            if (repArg is ScriptingCallable) {
              final groups = <Object?>[
                for (var i = 0; i <= m.groupCount; i++) m.group(i),
                m.start,
                s,
              ];
              return _toJsString(repArg.callSync(groups));
            }
            return _toJsString(repArg);
          }

          if (target is _ScRegExp) return s.replaceAllMapped(target.regex, evalRep);
          if (target is RegExp) return s.replaceAllMapped(target, evalRep);
          return s.replaceAllMapped(target.toString(), evalRep);
        });
      case 'padStart':
        return ScriptingHostFunction.sync((a) {
          final len = _toNum(a.firstOrNull).toInt();
          final pad = a.length > 1 ? a[1].toString() : ' ';
          return s.padLeft(len, pad);
        });
      case 'padEnd':
        return ScriptingHostFunction.sync((a) {
          final len = _toNum(a.firstOrNull).toInt();
          final pad = a.length > 1 ? a[1].toString() : ' ';
          return s.padRight(len, pad);
        });
      case 'repeat':
        return ScriptingHostFunction.sync((a) => s * _toNum(a.firstOrNull).toInt().clamp(0, 1000));
      case 'charAt':
        return ScriptingHostFunction.sync((a) {
          final idx = _toNum(a.firstOrNull).toInt();
          return (idx >= 0 && idx < s.length) ? s[idx] : '';
        });
      case 'charCodeAt':
      case 'codePointAt':
        return ScriptingHostFunction.sync((a) {
          final idx = _toNum(a.firstOrNull).toInt();
          return (idx >= 0 && idx < s.length) ? s.codeUnitAt(idx) : double.nan;
        });
      case 'at':
        return ScriptingHostFunction.sync((a) {
          final idx = _toNum(a.firstOrNull).toInt();
          final resolved = idx < 0 ? s.length + idx : idx;
          return (resolved >= 0 && resolved < s.length) ? s[resolved] : null;
        });
      case 'search':
        return ScriptingHostFunction.sync((a) {
          final arg = a.firstOrNull;
          final re = arg is _ScRegExp
              ? arg.regex
              : (arg is RegExp ? arg : RegExp(arg?.toString() ?? ''));
          final m = re.firstMatch(s);
          return m?.start ?? -1;
        });
      case 'match':
        return ScriptingHostFunction.sync((a) {
          final arg = a.firstOrNull;
          if (arg is _ScRegExp && arg.global) {
            final all = arg.regex.allMatches(s).map((m) => m.group(0)).toList();
            return all.isEmpty ? null : all;
          }
          final re = arg is _ScRegExp
              ? arg.regex
              : (arg is RegExp ? arg : RegExp(arg?.toString() ?? ''));
          final m = re.firstMatch(s);
          if (m == null) return null;
          return [for (var i = 0; i <= m.groupCount; i++) m.group(i)];
        });
      case 'matchAll':
        return ScriptingHostFunction.sync((a) {
          final arg = a.firstOrNull;
          final re = arg is _ScRegExp
              ? arg.regex
              : (arg is RegExp ? arg : RegExp(arg?.toString() ?? ''));
          return [
            for (final m in re.allMatches(s))
              [for (var i = 0; i <= m.groupCount; i++) m.group(i)],
          ];
        });
      default:
        return null;
    }
  }

  ScriptingHostFunction? _numberMethod(num n, String name) {
    switch (name) {
      case 'toFixed':
        return ScriptingHostFunction.sync(
          (a) => n.toStringAsFixed(_toNum(a.firstOrNull).toInt().clamp(0, 12)),
        );
      case 'toString':
        return ScriptingHostFunction.sync((a) {
          if (a.isNotEmpty && n is int) {
            return n.toRadixString(_toNum(a.first).toInt().clamp(2, 36));
          }
          return n.toString();
        });
      case 'toPrecision':
        return ScriptingHostFunction.sync(
          (a) => a.isEmpty ? n.toString() : n.toStringAsPrecision(_toNum(a.first).toInt().clamp(1, 21)),
        );
      case 'toLocaleString':
        return ScriptingHostFunction.sync((_) => n.toString());
      default:
        return null;
    }
  }

  static Object? _applyUnary(String op, Object? v) {
    switch (op) {
      case '!':
        return !_isTruthy(v);
      case '-':
        return -_toNum(v);
      case '+':
        return _toNum(v);
      case '~':
        return ~_toNum(v).toInt();
      case 'void':
        return null;
      case 'typeof':
        if (v == null) return 'undefined';
        if (v is bool) return 'boolean';
        if (v is num) return 'number';
        if (v is String) return 'string';
        if (v is ScriptingCallable) return 'function';
        return 'object';
      default:
        return v;
    }
  }

  static Object? _applyBinary(String op, Object? l, Object? r) {
    switch (op) {
      case '+':
        if (l is String || r is String) return '${_toJsString(l)}${_toJsString(r)}';
        return _toNum(l) + _toNum(r);
      case '-':
        return _toNum(l) - _toNum(r);
      case '*':
        return _toNum(l) * _toNum(r);
      case '/':
        final rv = _toNum(r);
        return rv == 0 ? double.nan : _toNum(l) / rv;
      case '%':
        final rv = _toNum(r);
        return rv == 0 ? double.nan : _toNum(l) % rv;
      case '**':
        return math.pow(_toNum(l), _toNum(r));
      case '===':
        return _strictEq(l, r);
      case '!==':
        return !_strictEq(l, r);
      case '==':
        return _looseEq(l, r);
      case '!=':
        return !_looseEq(l, r);
      case '<':
        if (l is String && r is String) return l.compareTo(r) < 0;
        return _toNum(l) < _toNum(r);
      case '<=':
        if (l is String && r is String) return l.compareTo(r) <= 0;
        return _toNum(l) <= _toNum(r);
      case '>':
        if (l is String && r is String) return l.compareTo(r) > 0;
        return _toNum(l) > _toNum(r);
      case '>=':
        if (l is String && r is String) return l.compareTo(r) >= 0;
        return _toNum(l) >= _toNum(r);
      case '|':
        return _toNum(l).toInt() | _toNum(r).toInt();
      case '^':
        return _toNum(l).toInt() ^ _toNum(r).toInt();
      case '&':
        return _toNum(l).toInt() & _toNum(r).toInt();
      case '<<':
        return (_toNum(l).toInt() << (_toNum(r).toInt() & 0x1F)).toSigned(32);
      case '>>':
        return _toNum(l).toInt().toSigned(32) >> (_toNum(r).toInt() & 0x1F);
      case '>>>':
        return (_toNum(l).toInt() & 0xFFFFFFFF) >>> (_toNum(r).toInt() & 0x1F);
      case 'in':
        return r is Map && r.containsKey(l?.toString());
      case 'instanceof':
        return _checkInstanceOf(l, r);
      default:
        return null;
    }
  }

  static bool _checkInstanceOf(Object? instance, Object? ctor) {
    if (instance == null || ctor is! Map) return false;
    if (ctor['__gb_class__'] is _ScClassDef) {
      final target = ctor['__gb_class__'] as _ScClassDef;
      if (instance is Map && instance['__gb_instance_of__'] is _ScClassDef) {
        return (instance['__gb_instance_of__'] as _ScClassDef).isSubclassOf(target);
      }
      return false;
    }
    final builtin = ctor['__gb_builtin_type__']?.toString();
    return switch (builtin) {
      'Array' => instance is List,
      'RegExp' => instance is _ScRegExp || instance is RegExp,
      'Date' => instance is Map && instance.containsKey('__gb_date__'),
      'Map' => instance is Map && instance.containsKey('__gb_map__'),
      'Set' => instance is Map && instance.containsKey('__gb_set__'),
      'URL' => instance is Map && instance.containsKey('__gb_url__'),
      'URLSearchParams' => instance is Map && instance.containsKey('__gb_usp__'),
      'Uint8Array' => instance is Map && instance.containsKey('__gb_uint8__'),
      'Headers' => instance is Map && instance.containsKey('__gb_headers__'),
      'FormData' => instance is Map && instance.containsKey('__gb_formdata__'),
      'Blob' => instance is Map && instance.containsKey('__gb_blob__'),
      'Request' => instance is Map && instance['__gb_request__'] == true,
      'Response' => instance is Map && instance['__gb_response__'] == true,
      'Observable' => instance is Map && instance.containsKey('__gb_observable__'),
      'WebSocket' => instance is Map && instance['__gb_ws__'] == true,
      'Error' => instance is Map && instance['__gb_error__'] == true,
      _ => false,
    };
  }

  static Object? _applyCompoundAssign(String op, Object? prev, Object? Function() rhsFn) {
    switch (op) {
      case '??=':
        return prev ?? rhsFn();
      case '||=':
        return _isTruthy(prev) ? prev : rhsFn();
      case '&&=':
        return _isTruthy(prev) ? rhsFn() : prev;
      case '+=':
        return _applyBinary('+', prev, rhsFn());
      case '-=':
        return _applyBinary('-', prev, rhsFn());
      case '*=':
        return _applyBinary('*', prev, rhsFn());
      case '/=':
        return _applyBinary('/', prev, rhsFn());
      case '%=':
        return _applyBinary('%', prev, rhsFn());
      case '**=':
        return _applyBinary('**', prev, rhsFn());
      case '<<=':
        return _applyBinary('<<', prev, rhsFn());
      case '>>=':
        return _applyBinary('>>', prev, rhsFn());
      case '>>>=':
        return _applyBinary('>>>', prev, rhsFn());
      case '&=':
        return _applyBinary('&', prev, rhsFn());
      case '|=':
        return _applyBinary('|', prev, rhsFn());
      case '^=':
        return _applyBinary('^', prev, rhsFn());
      default:
        return rhsFn();
    }
  }

  static num _jsParseInt(Object? raw, Object? radixArg) {
    var s = raw?.toString().trimLeft() ?? '';
    if (s.isEmpty) return double.nan;
    var sign = 1;
    if (s.startsWith('-')) {
      sign = -1;
      s = s.substring(1);
    } else if (s.startsWith('+')) {
      s = s.substring(1);
    }
    var radix = radixArg != null ? _toNum(radixArg).toInt() : 0;
    if (radix == 0) {
      if (s.startsWith('0x') || s.startsWith('0X')) {
        radix = 16;
        s = s.substring(2);
      } else {
        radix = 10;
      }
    } else if (radix == 16 && (s.startsWith('0x') || s.startsWith('0X'))) {
      s = s.substring(2);
    }
    if (radix < 2 || radix > 36) return double.nan;
    const digits = '0123456789abcdefghijklmnopqrstuvwxyz';
    final allowed = digits.substring(0, radix);
    final lower = s.toLowerCase();
    var end = 0;
    while (end < lower.length && allowed.contains(lower[end])) {
      end++;
    }
    if (end == 0) return double.nan;
    final parsed = int.tryParse(lower.substring(0, end), radix: radix);
    return parsed == null ? double.nan : sign * parsed;
  }

  static double _jsParseFloat(Object? raw) {
    final s = raw?.toString().trimLeft() ?? '';
    final m = RegExp(r'^[+-]?(?:\d+\.?\d*|\.\d+)(?:[eE][+-]?\d+)?').firstMatch(s);
    if (m == null) return double.nan;
    return double.tryParse(m.group(0)!) ?? double.nan;
  }

  static bool _isTruthy(Object? v) {
    if (v == null) return false;
    if (v is bool) return v;
    if (v is num) return v != 0 && !v.isNaN;
    if (v is String) return v.isNotEmpty;
    return true;
  }

  static ScriptingCallable? _asCallable(Object? v) {
    if (v is ScriptingCallable) return v;
    if (v is Map && v['__call__'] is ScriptingCallable) {
      return v['__call__'] as ScriptingCallable;
    }
    return null;
  }

  static num _toNum(Object? v) {
    if (v is num) return v;
    if (v is bool) return v ? 1 : 0;
    if (v == null) return 0;
    return num.tryParse(v.toString().trim()) ?? 0;
  }

  static int _toInt32(num v) {
    if (v.isNaN || v.isInfinite || v == 0) return 0;
    final truncated = v.truncate() & 0xFFFFFFFF;
    return truncated >= 0x80000000 ? truncated - 0x100000000 : truncated;
  }

  static String _toJsString(Object? v) {
    if (v == null) return '';
    if (v is double && v == v.roundToDouble() && v.isFinite) return v.toInt().toString();
    return v.toString();
  }

  static bool _strictEq(Object? a, Object? b) {
    if (identical(a, b)) return true;
    if (a is num && b is num) return a == b;
    return a == b;
  }

  static bool _looseEq(Object? a, Object? b) {
    if (a == null && b == null) return true;
    if (a is num && b is num) return a == b;
    if (a is String && b is num) return num.tryParse(a) == b;
    if (a is num && b is String) return a == num.tryParse(b);
    return a == b;
  }

  static Object? _toJsonSafe(Object? v) {
    if (v == null || v is bool || v is num || v is String) return v;
    if (v is List) return [for (final e in v) _toJsonSafe(e)];
    if (v is Map) {
      return <String, Object?>{
        for (final e in v.entries)
          if (!e.key.toString().startsWith('__gb_') && e.value is! ScriptingCallable)
            e.key.toString(): _toJsonSafe(e.value),
      };
    }
    return v.toString();
  }

  static String _formatJsValue(Object? v) {
    if (v == null) return 'undefined';
    if (v is String) return v;
    if (v is num || v is bool) return v.toString();
    try {
      return jsonEncode(_toJsonSafe(v));
    } catch (_) {
      return v.toString();
    }
  }

  @override
  void dispose() {
    _disposed = true;
    for (final timer in _timers.values) {
      timer.cancel();
    }
    _timers.clear();
    for (final slot in _hookSlots.values) {
      for (final cleanup in slot.effectCleanups.values) {
        try {
          cleanup?.callSync(const []);
        } catch (_) {}
      }
    }
    _hookSlots.clear();
    _dirtySlotKeys.clear();
    _themeStack.clear();
    _memoDepStack.clear();
    _renderRootThemeSnapshot = null;
    _renderRootReducedMotion = null;
    while (_presentedStack.isNotEmpty) {
      final top = _presentedStack.removeLast();
      if (!top.completer.isCompleted) top.completer.complete(null);
    }
    super.dispose();
  }
}
