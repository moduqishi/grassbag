import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';

import 'scripting_parser.dart';

class ScriptingRuntimeError implements Exception {
  const ScriptingRuntimeError(this.message);
  final String message;

  @override
  String toString() => message;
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
}

/// Boxed JS Promise preventing Dart's `async` function return-unwrapping from implicitly
/// awaiting non-`await`ed calls (such as `Navigation.present(<App />)` without `await`).
class ScriptingPromise {
  const ScriptingPromise(this.future);
  final Future<Object?> future;
}

/// Callable function abstraction shared by user JS/TSX closures and native/host APIs.
abstract class ScriptingCallable {
  Object? callSync(List<Object?> args, {Object? thisObj});
  Future<Object?> callAsync(List<Object?> args, {Object? thisObj});
}

class ScriptingHostFunction extends ScriptingCallable {
  ScriptingHostFunction(this._syncFn, [this._asyncFn]);

  final Object? Function(List<Object?> args)? _syncFn;
  final Future<Object?> Function(List<Object?> args)? _asyncFn;

  factory ScriptingHostFunction.sync(Object? Function(List<Object?> args) fn) =>
      ScriptingHostFunction(fn);

  factory ScriptingHostFunction.async(Future<Object?> Function(List<Object?> args) fn) =>
      ScriptingHostFunction(null, fn);

  @override
  Object? callSync(List<Object?> args, {Object? thisObj}) {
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
  });

  final ScriptingEngine engine;
  final _JsEnv closureEnv;
  final List<ScFuncParam> params;
  final ScNode body;
  final bool isAsync;
  final String? name;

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

/// Sentinel exceptions for control flow inside statement evaluation.
class _ReturnSignal {
  const _ReturnSignal(this.value);
  final Object? value;
}

class _BreakSignal {
  const _BreakSignal();
}

class _ContinueSignal {
  const _ContinueSignal();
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

/// Scripting-compatible `Observable<T>` (`.value`, `.setValue(...)`, `.subscribe(...)`).
class ScriptingObservable {
  ScriptingObservable(this._value, this._onNotify);

  Object? _value;
  final VoidCallback _onNotify;
  final List<ScriptingCallable> _listeners = <ScriptingCallable>[];

  Object? get value => _value;

  void setValue(Object? next) {
    if (_value == next) return;
    _value = next;
    for (final fn in List<ScriptingCallable>.of(_listeners)) {
      fn.callSync([next]);
    }
    _onNotify();
  }

  ScriptingHostFunction subscribe(ScriptingCallable listener) {
    _listeners.add(listener);
    return ScriptingHostFunction.sync((_) {
      _listeners.remove(listener);
      return null;
    });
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
      };
}

class _HookSlot {
  final List<Object?> hooks = <Object?>[];
  final Map<int, List<Object?>?> effectDeps = <int, List<Object?>?>{};
  final Map<int, ScriptingCallable?> effectCleanups = <int, ScriptingCallable?>{};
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
    this.onExitRequested,
  }) : _hostBindingsBuilder = hostBindingsBuilder;

  final Map<String, String> files;
  final String entryFile;
  final Map<String, Object?> Function(ScriptingEngine engine) _hostBindingsBuilder;
  final String Function()? colorSchemeProvider;
  final VoidCallback? onExitRequested;

  static const int _maxSteps = 300000;
  int _steps = 0;
  bool _disposed = false;
  bool _renderScheduled = false;
  bool _exited = false;
  bool _widgetMode = false;
  String? _lastError;

  final List<ScriptingConsoleEntry> _console = <ScriptingConsoleEntry>[];
  final Map<String, Map<String, Object?>> _moduleCache = <String, Map<String, Object?>>{};
  final Map<String, _HookSlot> _hookSlots = <String, _HookSlot>{};
  final Set<String> _mountedPathsLastRender = <String>{};
  final List<_PendingEffect> _pendingEffects = <_PendingEffect>[];
  final Map<int, Timer> _timers = <int, Timer>{};
  int _nextTimerId = 1;

  // Root UI element (either from `export default`, `Navigation.present`, or `Widget.present`)
  ScriptingVNode? _rootElement;
  final List<_PresentedEntry> _presentedStack = <_PresentedEntry>[];
  final List<Map<Object, Object?>> _contextStack = <Map<Object, Object?>>[];

  // Active component hook cursor during render pass
  _HookSlot? _activeHookSlot;
  int _activeHookIndex = 0;

  late final _JsEnv _globalEnv = _buildGlobalEnv();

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

  void logConsole(String level, List<Object?> args) {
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
    _lastError = null;
    _exited = false;
    _widgetMode = false;
    _rootElement = null;
    _presentedStack.clear();
    _moduleCache.clear();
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

  /// Expands the active root VNode tree into resolved host UI primitives, running hooks & effects.
  ScriptingVNode? renderResolvedTree() {
    final active = activeVNode;
    if (active == null) return null;
    _steps = 0;
    final seenPaths = <String>{};
    _pendingEffects.clear();
    try {
      final expanded = _expandVNode(active, 'root', seenPaths);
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
                  logConsole('error', ['useEffect error:', err.toString()]);
                  return null;
                });
              } else if (ret is Future) {
                ret.catchError((Object err) {
                  logConsole('error', ['useEffect error:', err.toString()]);
                  return null;
                });
              }
            } catch (e) {
              logConsole('error', ['useEffect error:', e.toString()]);
            }
          }
        });
      }
      return expanded;
    } catch (e) {
      _lastError = e is _JsThrown ? _formatJsValue(e.value) : e.toString();
      logConsole('error', ['渲染错误:', _lastError]);
      return null;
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
      seenPaths.add(slotKey);
      final slot = _hookSlots.putIfAbsent(slotKey, _HookSlot.new);
      final prevSlot = _activeHookSlot;
      final prevIdx = _activeHookIndex;
      _activeHookSlot = slot;
      _activeHookIndex = 0;
      try {
        final callProps = <String, Object?>{
          ...node.props,
          if (node.children.isNotEmpty)
            'children': node.children.length == 1 ? node.children.first : node.children,
        };
        final result = node.componentFn!.callSync([callProps]);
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
    final expandedProps = <String, Object?>{};
    for (final entry in node.props.entries) {
      final v = entry.value;
      if (v is ScriptingVNode) {
        expandedProps[entry.key] = _expandVNode(v, '$path.prop.${entry.key}', seenPaths);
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
      final rawInit = args.isNotEmpty ? args.first : null;
      final initVal = rawInit is ScriptingCallable ? rawInit.callSync(const []) : rawInit;
      slot.hooks.add(initVal);
    }
    final setter = ScriptingHostFunction.sync((sArgs) {
      final arg = sArgs.isNotEmpty ? sArgs.first : null;
      final prev = slot.hooks[idx];
      final next = arg is ScriptingCallable ? arg.callSync([prev]) : arg;
      if (prev != next || next is List || next is Map) {
        slot.hooks[idx] = next;
        _scheduleNotify();
      }
      return null;
    });
    return <Object?>[slot.hooks[idx], setter];
  }

  Object? _hookUseObservable(List<Object?> args) {
    final slot = _activeHookSlot;
    if (slot == null) {
      final initVal = args.isNotEmpty ? args.first : null;
      return ScriptingObservable(initVal, _scheduleNotify).toJsObject();
    }
    final idx = _activeHookIndex++;
    if (idx >= slot.hooks.length) {
      final rawInit = args.isNotEmpty ? args.first : null;
      final initVal = rawInit is ScriptingCallable ? rawInit.callSync(const []) : rawInit;
      slot.hooks.add(ScriptingObservable(initVal, _scheduleNotify));
    }
    final obs = slot.hooks[idx] as ScriptingObservable;
    return obs.toJsObject();
  }

  Object? _hookUseRef(List<Object?> args) {
    final slot = _activeHookSlot;
    if (slot == null) return <String, Object?>{'current': args.isNotEmpty ? args.first : null};
    final idx = _activeHookIndex++;
    if (idx >= slot.hooks.length) {
      slot.hooks.add(<String, Object?>{'current': args.isNotEmpty ? args.first : null});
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
    if (idx >= slot.hooks.length) {
      final val = factory is ScriptingCallable ? factory.callSync(const []) : null;
      slot.hooks.add(<String, Object?>{'value': val, 'deps': deps});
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
      slot.hooks.add(initArg);
    }
    final dispatch = ScriptingHostFunction.sync((dArgs) {
      if (reducer == null) return null;
      final action = dArgs.isNotEmpty ? dArgs.first : null;
      slot.hooks[idx] = reducer.callSync([slot.hooks[idx], action]);
      _scheduleNotify();
      return null;
    });
    return <Object?>[slot.hooks[idx], dispatch];
  }

  Object? _hookUseEffect(List<Object?> args) {
    final cb = args.isNotEmpty ? args[0] as ScriptingCallable? : null;
    final deps = args.length > 1 && args[1] is List ? List<Object?>.from(args[1] as List) : null;
    final slot = _activeHookSlot;
    if (slot == null || cb == null) return null;
    final idx = _activeHookIndex++;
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

  Object? _hookUseContext(List<Object?> args) {
    final ctxObj = args.isNotEmpty ? args.first : null;
    if (ctxObj == null) return null;
    for (var i = _contextStack.length - 1; i >= 0; i--) {
      if (_contextStack[i].containsKey(ctxObj)) {
        return _contextStack[i][ctxObj];
      }
    }
    if (ctxObj is Map && ctxObj.containsKey('__default__')) {
      return ctxObj['__default__'];
    }
    return null;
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

  String? _resolveModulePath(String specifier, String fromFile) {
    var clean = specifier.trim();
    if (clean.startsWith('./') || clean.startsWith('../')) {
      final baseParts = fromFile.split('/')..removeLast();
      for (final seg in clean.split('/')) {
        if (seg.isEmpty || seg == '.') continue;
        if (seg == '..') {
          if (baseParts.isNotEmpty) baseParts.removeLast();
        } else {
          baseParts.add(seg);
        }
      }
      clean = baseParts.join('/');
    }
    final candidates = <String>[
      clean,
      '$clean.tsx',
      '$clean.ts',
      '$clean.jsx',
      '$clean.js',
      '$clean.json',
      '$clean/index.tsx',
      '$clean/index.ts',
      '$clean/index.jsx',
      '$clean/index.js',
    ];
    for (final cand in candidates) {
      if (files.containsKey(cand)) return cand;
    }
    return null;
  }

  Map<String, Object?> _scriptingExports() {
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
      'useColorScheme': ScriptingHostFunction.sync((_) => colorSchemeProvider?.call() ?? 'dark'),
      'Fragment': 'Fragment',
    };
    // Export every supported Scripting & GrassBag host UI primitive name as its canonical tag string!
    const uiTagNames = <String>[
      'NavigationStack',
      'NavigationLink',
      'VStack',
      'HStack',
      'ZStack',
      'LazyVStack',
      'LazyHStack',
      'LazyVGrid',
      'Grid',
      'GridRow',
      'ScrollView',
      'List',
      'Form',
      'Section',
      'Group',
      'GroupBox',
      'DisclosureGroup',
      'TabView',
      'Tab',
      'Text',
      'Label',
      'Image',
      'AsyncImage',
      'Button',
      'Link',
      'Toggle',
      'TextField',
      'SecureField',
      'TextEditor',
      'Slider',
      'Stepper',
      'Picker',
      'DatePicker',
      'ColorPicker',
      'ProgressView',
      'Gauge',
      'Spacer',
      'Divider',
      'Menu',
      'ContentUnavailableView',
      'Markdown',
      'WebView',
      'Chart',
      'BarMark',
      'LineMark',
      'AreaMark',
      'SectorMark',
      'Rectangle',
      'RoundedRectangle',
      'Circle',
      'Capsule',
      'Ellipse',
      'ForEach',
      'EmptyView',
      // GrassBag flagship extended UI components!
      'HeroCard',
      'MetricCard',
      'Badge',
      'AlertBanner',
      'Sparkline',
      'Timeline',
      'Avatar',
      'QrCode',
      'CodeBlock',
      'Mermaid',
      'SvgView',
      'TtsBar',
      'SearchBar',
      'Chips',
      'Card',
    ];
    final out = <String, Object?>{
      for (final tag in uiTagNames) tag: tag,
      ...hooks,
      ...hostBindings,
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
      'abs': ScriptingHostFunction.sync((a) => _toNum(a.firstOrNull).abs()),
      'floor': ScriptingHostFunction.sync((a) => _toNum(a.firstOrNull).floor()),
      'ceil': ScriptingHostFunction.sync((a) => _toNum(a.firstOrNull).ceil()),
      'round': ScriptingHostFunction.sync((a) => _toNum(a.firstOrNull).round()),
      'trunc': ScriptingHostFunction.sync((a) => _toNum(a.firstOrNull).truncate()),
      'sqrt': ScriptingHostFunction.sync((a) => math.sqrt(_toNum(a.firstOrNull))),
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
      'random': ScriptingHostFunction.sync((_) => math.Random().nextDouble()),
      'sign': ScriptingHostFunction.sync((a) => _toNum(a.firstOrNull).sign),
    });

    env.define('Object', <String, Object?>{
      'keys': ScriptingHostFunction.sync(
        (a) => a.isNotEmpty && a.first is Map ? (a.first as Map).keys.map((k) => k.toString()).toList() : <Object?>[],
      ),
      'values': ScriptingHostFunction.sync(
        (a) => a.isNotEmpty && a.first is Map ? (a.first as Map).values.toList() : <Object?>[],
      ),
      'entries': ScriptingHostFunction.sync(
        (a) => a.isNotEmpty && a.first is Map
            ? (a.first as Map).entries.map((e) => <Object?>[e.key.toString(), e.value]).toList()
            : <Object?>[],
      ),
      'assign': ScriptingHostFunction.sync((a) {
        if (a.isEmpty || a.first is! Map) return <String, Object?>{};
        final target = a.first as Map;
        for (var i = 1; i < a.length; i++) {
          if (a[i] is Map) {
            (a[i] as Map).forEach((k, v) => target[k.toString()] = v);
          }
        }
        return target;
      }),
      'fromEntries': ScriptingHostFunction.sync((a) {
        final out = <String, Object?>{};
        if (a.isNotEmpty && a.first is List) {
          for (final pair in a.first as List) {
            if (pair is List && pair.length >= 2) {
              out[pair[0].toString()] = pair[1];
            }
          }
        }
        return out;
      }),
    });

    env.define('Array', <String, Object?>{
      'isArray': ScriptingHostFunction.sync((a) => a.isNotEmpty && a.first is List),
      'from': ScriptingHostFunction.sync((a) {
        if (a.isEmpty) return <Object?>[];
        final src = a.first;
        final mapper = a.length > 1 && a[1] is ScriptingCallable ? a[1] as ScriptingCallable : null;
        List<Object?> list;
        if (src is List) {
          list = List<Object?>.from(src);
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
      'now': ScriptingHostFunction.sync((_) => DateTime.now().millisecondsSinceEpoch),
      'parse': ScriptingHostFunction.sync(
        (a) => DateTime.tryParse(a.firstOrNull?.toString() ?? '')?.millisecondsSinceEpoch ?? 0,
      ),
      '__ctor__': ScriptingHostFunction.sync((args) {
        DateTime dt;
        if (args.isEmpty) {
          dt = DateTime.now();
        } else if (args.first is num) {
          dt = DateTime.fromMillisecondsSinceEpoch((args.first as num).toInt());
        } else {
          dt = DateTime.tryParse(args.first.toString()) ?? DateTime.now();
        }
        return _wrapDate(dt);
      }),
    });

    env.define('Promise', <String, Object?>{
      'resolve': ScriptingHostFunction.async((a) async => a.firstOrNull),
      'reject': ScriptingHostFunction.async((a) async => throw _JsThrown(a.firstOrNull ?? 'Rejected')),
      'all': ScriptingHostFunction.async((a) async {
        final list = a.isNotEmpty && a.first is List ? a.first as List : const <Object?>[];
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
    });

    env.define('Number', ScriptingHostFunction.sync((a) => _toNum(a.firstOrNull)));
    env.define('String', ScriptingHostFunction.sync((a) => _toJsString(a.firstOrNull)));
    env.define('Boolean', ScriptingHostFunction.sync((a) => _isTruthy(a.firstOrNull)));
    env.define('parseInt', ScriptingHostFunction.sync((a) {
      final s = a.firstOrNull?.toString().trim() ?? '';
      final radix = a.length > 1 ? _toNum(a[1]).toInt() : 10;
      return int.tryParse(s, radix: radix.clamp(2, 36)) ?? double.nan;
    }));
    env.define('parseFloat', ScriptingHostFunction.sync(
      (a) => double.tryParse(a.firstOrNull?.toString().trim() ?? '') ?? double.nan,
    ));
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
    env.define('btoa', ScriptingHostFunction.sync(
      (a) => base64Encode(utf8.encode(a.firstOrNull?.toString() ?? '')),
    ));
    env.define('atob', ScriptingHostFunction.sync(
      (a) => utf8.decode(base64Decode(a.firstOrNull?.toString().trim() ?? ''), allowMalformed: true),
    ));

    // Safe auto-cleaned Timers
    env.define('setTimeout', ScriptingHostFunction.sync((args) {
      if (args.isEmpty || args.first is! ScriptingCallable || _disposed) return 0;
      final cb = args.first as ScriptingCallable;
      final ms = args.length > 1 ? _toNum(args[1]).toInt().clamp(0, 3600000) : 0;
      final id = _nextTimerId++;
      _timers[id] = Timer(Duration(milliseconds: ms), () {
        _timers.remove(id);
        if (!_disposed) unawaited(invokeCallback(cb));
      });
      return id;
    }));
    env.define('clearTimeout', ScriptingHostFunction.sync((args) {
      final id = _toNum(args.firstOrNull).toInt();
      _timers.remove(id)?.cancel();
      return null;
    }));
    env.define('setInterval', ScriptingHostFunction.sync((args) {
      if (args.isEmpty || args.first is! ScriptingCallable || _disposed) return 0;
      final cb = args.first as ScriptingCallable;
      final ms = args.length > 1 ? _toNum(args[1]).toInt().clamp(16, 3600000) : 1000;
      final id = _nextTimerId++;
      _timers[id] = Timer.periodic(Duration(milliseconds: ms), (_) {
        if (!_disposed) unawaited(invokeCallback(cb));
      });
      return id;
    }));
    env.define('clearInterval', ScriptingHostFunction.sync((args) {
      final id = _toNum(args.firstOrNull).toInt();
      _timers.remove(id)?.cancel();
      return null;
    }));

    env.define('Error', ScriptingHostFunction.sync((a) => <String, Object?>{
          'name': 'Error',
          'message': a.firstOrNull?.toString() ?? '',
        }));

    return env;
  }

  Map<String, Object?> _wrapDate(DateTime dt) => <String, Object?>{
        '__gb_date__': dt,
        'getTime': ScriptingHostFunction.sync((_) => dt.millisecondsSinceEpoch),
        'getFullYear': ScriptingHostFunction.sync((_) => dt.year),
        'getMonth': ScriptingHostFunction.sync((_) => dt.month - 1),
        'getDate': ScriptingHostFunction.sync((_) => dt.day),
        'getDay': ScriptingHostFunction.sync((_) => dt.weekday % 7),
        'getHours': ScriptingHostFunction.sync((_) => dt.hour),
        'getMinutes': ScriptingHostFunction.sync((_) => dt.minute),
        'getSeconds': ScriptingHostFunction.sync((_) => dt.second),
        'toISOString': ScriptingHostFunction.sync((_) => dt.toUtc().toIso8601String()),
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

  Future<Map<String, Object?>> _loadModuleAsync(String filePath) async {
    final cached = _moduleCache[filePath];
    if (cached != null) return cached;
    final src = files[filePath];
    if (src == null) {
      throw ScriptingRuntimeError('找不到模块文件：$filePath');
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

    for (final stmt in program.body) {
      if (_exited || _disposed) break;
      await _execModuleStmtAsync(stmt, modEnv, exports, filePath);
    }
    return exports;
  }

  Future<void> _execModuleStmtAsync(
    ScStmt stmt,
    _JsEnv env,
    Map<String, Object?> exports,
    String currentFile,
  ) async {
    if (stmt is ScImportDecl) {
      final src = stmt.source.trim();
      Map<String, Object?> modExports;
      if (src == 'scripting' || src == 'react' || src == 'grassbag' || src == '@grassbag/scripting') {
        modExports = _scriptingExports();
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
      if (stmt.declaration is ScExpr) {
        exports['default'] = await _evalAsync(stmt.declaration as ScExpr, env);
      }
      return;
    }
    if (stmt is ScExportNamedDecl) {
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
      throw const ScriptingRuntimeError('脚本执行步数超过安全上限（可能存在死循环），已自动中止');
    }
  }

  Object? _invokeUserSync(_ScUserFunction fn, List<Object?> args, {Object? thisObj}) {
    final callEnv = _JsEnv(fn.closureEnv);
    if (thisObj != null) callEnv.define('this', thisObj);
    _bindParamsSync(fn.params, args, callEnv);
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

  void _bindParamsSync(List<ScFuncParam> params, List<Object?> args, _JsEnv env) {
    for (var i = 0; i < params.length; i++) {
      final p = params[i];
      if (p.isRest) {
        final rest = i < args.length ? args.sublist(i) : <Object?>[];
        _bindPatternSync(p.pattern, rest, env, isConst: false);
      } else {
        final val = i < args.length ? args[i] : null;
        _bindPatternSync(p.pattern, val, env, isConst: false);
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
        _bindPatternSync(prop.pattern, map[prop.key], env, isConst: isConst);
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
    if (stmt is ScReturnStmt) {
      throw _ReturnSignal(stmt.argument != null ? _evalSync(stmt.argument!, env) : null);
    }
    if (stmt is ScBreakStmt) throw const _BreakSignal();
    if (stmt is ScContinueStmt) throw const _ContinueSignal();
    if (stmt is ScThrowStmt) throw _JsThrown(_evalSync(stmt.argument, env));
    if (stmt is ScIfStmt) {
      if (_isTruthy(_evalSync(stmt.test, env))) {
        _execStmtSync(stmt.consequent, env);
      } else if (stmt.alternate != null) {
        _execStmtSync(stmt.alternate!, env);
      }
      return;
    }
    if (stmt is ScWhileStmt) {
      while (_isTruthy(_evalSync(stmt.test, env))) {
        _tickStep();
        try {
          _execStmtSync(stmt.body, env);
        } on _BreakSignal {
          break;
        } on _ContinueSignal {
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
        } on _BreakSignal {
          break;
        } on _ContinueSignal {
          // continue to condition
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
        } on _BreakSignal {
          break;
        } on _ContinueSignal {
          // run update
        }
        if (stmt.update != null) _evalSync(stmt.update!, loopEnv);
      }
      return;
    }
    if (stmt is ScForOfInStmt) {
      final rhs = _evalSync(stmt.right, env);
      final Iterable<Object?> items = stmt.isIn
          ? (rhs is Map
              ? rhs.keys.map((k) => k.toString())
              : (rhs is List ? List<Object?>.generate(rhs.length, (i) => i.toString()) : const []))
          : (rhs is List
              ? rhs
              : (rhs is String ? rhs.split('') : const <Object?>[]));
      for (final item in items) {
        _tickStep();
        final iterEnv = _JsEnv(env);
        _bindPatternSync(stmt.left, item, iterEnv, isConst: stmt.declKind == 'const');
        try {
          _execStmtSync(stmt.body, iterEnv);
        } on _BreakSignal {
          break;
        } on _ContinueSignal {
          continue;
        }
      }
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
          continue;
        }
        if (!matched && _strictEq(disc, _evalSync(c.test!, env))) {
          matched = true;
        }
        if (matched) {
          try {
            for (final s in c.consequent) {
              _execStmtSync(s, env);
            }
          } on _BreakSignal {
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
        } on _BreakSignal {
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
          if (stmt.catchParam != null) cEnv.define(stmt.catchParam!, err.value);
          _execBlockSync(stmt.catchBlock!, cEnv);
        } else {
          rethrow;
        }
      } catch (err) {
        if (err is _ReturnSignal || err is _BreakSignal || err is _ContinueSignal) rethrow;
        if (stmt.catchBlock != null) {
          final cEnv = _JsEnv(env);
          if (stmt.catchParam != null) {
            cEnv.define(stmt.catchParam!, <String, Object?>{'message': err.toString()});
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

  Object? _evalSync(ScExpr expr, _JsEnv env) {
    _tickStep();
    if (expr is ScLiteralExpr) return expr.value;
    if (expr is ScRegexLiteralExpr) {
      return RegExp(expr.pattern, caseSensitive: !expr.flags.contains('i'), multiLine: expr.flags.contains('m'));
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
        if (e.isSpread && val is Iterable) {
          out.addAll(val);
        } else {
          out.add(val);
        }
      }
      return out;
    }
    if (expr is ScObjectExpr) {
      final out = <String, Object?>{};
      for (final e in expr.entries) {
        if (e.isSpread) {
          final val = _evalSync(e.value, env);
          if (val is Map) {
            val.forEach((k, v) => out[k.toString()] = v);
          }
        } else {
          final key = e.staticKey ?? _toJsString(_evalSync(e.keyExpr!, env));
          out[key] = _evalSync(e.value, env);
        }
      }
      return out;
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
      if (expr.callee is ScMemberExpr) {
        final m = expr.callee as ScMemberExpr;
        thisObj = _evalSync(m.object, env);
        if (thisObj == null && (m.optional || expr.optional)) return null;
        final prop = m.computed ? _evalSync(m.property, env) : (m.property as ScLiteralExpr).value;
        callee = thisObj != null ? _getProperty(thisObj, prop) : null;
      } else {
        callee = _evalSync(expr.callee, env);
      }
      if (callee == null && expr.optional) return null;
      if (callee is! ScriptingCallable) {
        if (expr.optional) return null;
        throw ScriptingRuntimeError('尝试调用非函数对象 (${expr.callee.runtimeType})');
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
    }
  }

  // -------------------------------------------------------------------------
  // Async Evaluator (Event Callbacks, Top-level Module & async/await)
  // -------------------------------------------------------------------------

  Future<Object?> _invokeUserAsync(_ScUserFunction fn, List<Object?> args, {Object? thisObj}) async {
    final callEnv = _JsEnv(fn.closureEnv);
    if (thisObj != null) callEnv.define('this', thisObj);
    await _bindParamsAsync(fn.params, args, callEnv);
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

  Future<void> _bindParamsAsync(List<ScFuncParam> params, List<Object?> args, _JsEnv env) async {
    for (var i = 0; i < params.length; i++) {
      final p = params[i];
      if (p.isRest) {
        final rest = i < args.length ? args.sublist(i) : <Object?>[];
        await _bindPatternAsync(p.pattern, rest, env, isConst: false);
      } else {
        final val = i < args.length ? args[i] : null;
        await _bindPatternAsync(p.pattern, val, env, isConst: false);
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
        await _bindPatternAsync(prop.pattern, map[prop.key], env, isConst: isConst);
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
    if (stmt is ScReturnStmt) {
      throw _ReturnSignal(stmt.argument != null ? await _evalAsync(stmt.argument!, env) : null);
    }
    if (stmt is ScBreakStmt) throw const _BreakSignal();
    if (stmt is ScContinueStmt) throw const _ContinueSignal();
    if (stmt is ScThrowStmt) throw _JsThrown(await _evalAsync(stmt.argument, env));
    if (stmt is ScIfStmt) {
      if (_isTruthy(await _evalAsync(stmt.test, env))) {
        await _execStmtAsync(stmt.consequent, env);
      } else if (stmt.alternate != null) {
        await _execStmtAsync(stmt.alternate!, env);
      }
      return;
    }
    if (stmt is ScWhileStmt) {
      while (_isTruthy(await _evalAsync(stmt.test, env))) {
        _tickStep();
        try {
          await _execStmtAsync(stmt.body, env);
        } on _BreakSignal {
          break;
        } on _ContinueSignal {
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
        } on _BreakSignal {
          break;
        } on _ContinueSignal {
          // continue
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
        } on _BreakSignal {
          break;
        } on _ContinueSignal {
          // run update
        }
        if (stmt.update != null) await _evalAsync(stmt.update!, loopEnv);
      }
      return;
    }
    if (stmt is ScForOfInStmt) {
      final rhs = await _evalAsync(stmt.right, env);
      final Iterable<Object?> items = stmt.isIn
          ? (rhs is Map
              ? rhs.keys.map((k) => k.toString())
              : (rhs is List ? List<Object?>.generate(rhs.length, (i) => i.toString()) : const []))
          : (rhs is List
              ? rhs
              : (rhs is String ? rhs.split('') : const <Object?>[]));
      for (final item in items) {
        _tickStep();
        final iterEnv = _JsEnv(env);
        await _bindPatternAsync(stmt.left, item, iterEnv, isConst: stmt.declKind == 'const');
        try {
          await _execStmtAsync(stmt.body, iterEnv);
        } on _BreakSignal {
          break;
        } on _ContinueSignal {
          continue;
        }
      }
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
          continue;
        }
        if (!matched && _strictEq(disc, await _evalAsync(c.test!, env))) {
          matched = true;
        }
        if (matched) {
          try {
            for (final s in c.consequent) {
              await _execStmtAsync(s, env);
            }
          } on _BreakSignal {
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
        } on _BreakSignal {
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
          if (stmt.catchParam != null) cEnv.define(stmt.catchParam!, err.value);
          await _execBlockAsync(stmt.catchBlock!, cEnv);
        } else {
          rethrow;
        }
      } catch (err) {
        if (err is _ReturnSignal || err is _BreakSignal || err is _ContinueSignal) rethrow;
        if (stmt.catchBlock != null) {
          final cEnv = _JsEnv(env);
          if (stmt.catchParam != null) {
            cEnv.define(stmt.catchParam!, <String, Object?>{'message': err.toString()});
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
        if (e.isSpread && val is Iterable) {
          out.addAll(val);
        } else {
          out.add(val);
        }
      }
      return out;
    }
    if (expr is ScObjectExpr) {
      final out = <String, Object?>{};
      for (final e in expr.entries) {
        if (e.isSpread) {
          final val = await _evalAsync(e.value, env);
          if (val is Map) val.forEach((k, v) => out[k.toString()] = v);
        } else {
          final key = e.staticKey ?? _toJsString(await _evalAsync(e.keyExpr!, env));
          out[key] = await _evalAsync(e.value, env);
        }
      }
      return out;
    }
    if (expr is ScUnaryExpr) {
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
      if (expr.callee is ScMemberExpr) {
        final m = expr.callee as ScMemberExpr;
        thisObj = await _evalAsync(m.object, env);
        if (thisObj == null && (m.optional || expr.optional)) return null;
        final prop = m.computed ? await _evalAsync(m.property, env) : (m.property as ScLiteralExpr).value;
        callee = thisObj != null ? _getProperty(thisObj, prop) : null;
      } else {
        callee = await _evalAsync(expr.callee, env);
      }
      if (callee == null && expr.optional) return null;
      if (callee is! ScriptingCallable) {
        if (expr.optional) return null;
        throw ScriptingRuntimeError('尝试调用非函数对象 (${expr.callee.runtimeType})');
      }
      final args = <Object?>[];
      for (final a in expr.args) {
        final val = await _evalAsync(a.expr, env);
        if (a.isSpread && val is Iterable) {
          args.addAll(val);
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
    }
  }

  // -------------------------------------------------------------------------
  // JS Operators & Built-in Prototype Methods (Array / String / Number / Map)
  // -------------------------------------------------------------------------

  Object? _getProperty(Object obj, Object? prop) {
    final key = prop?.toString() ?? '';
    if (obj is Map) {
      if (obj.containsKey('__gb_observable__') && key == 'value') {
        return (obj['__gb_observable__'] as ScriptingObservable).value;
      }
      if (obj.containsKey(key)) return obj[key];
      if (obj.containsKey(prop)) return obj[prop];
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
    if (obj is ScriptingPromise) {
      if (key == 'then') {
        return ScriptingHostFunction.sync((a) {
          final onFulfilled = a.isNotEmpty && a[0] is ScriptingCallable
              ? a[0] as ScriptingCallable
              : null;
          final onRejected = a.length > 1 && a[1] is ScriptingCallable
              ? a[1] as ScriptingCallable
              : null;
          return ScriptingPromise(
            obj.future.then<Object?>(
              (val) => onFulfilled != null ? onFulfilled.callAsync([val]) : val,
              onError: onRejected != null ? (Object err) => onRejected.callAsync([err.toString()]) : null,
            ),
          );
        });
      }
      if (key == 'catch') {
        return ScriptingHostFunction.sync((a) {
          final onRejected = a.isNotEmpty && a[0] is ScriptingCallable
              ? a[0] as ScriptingCallable
              : null;
          return ScriptingPromise(
            obj.future.catchError((Object err) {
              if (onRejected != null) return onRejected.callAsync([err.toString()]);
              return null;
            }),
          );
        });
      }
      if (key == 'finally') {
        return ScriptingHostFunction.sync((a) {
          final onFinally = a.isNotEmpty && a[0] is ScriptingCallable
              ? a[0] as ScriptingCallable
              : null;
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
          final fn = a.firstOrNull as ScriptingCallable?;
          if (fn == null) return <Object?>[];
          return <Object?>[
            for (var i = 0; i < list.length; i++) fn.callSync([list[i], i, list]),
          ];
        });
      case 'filter':
        return ScriptingHostFunction.sync((a) {
          final fn = a.firstOrNull as ScriptingCallable?;
          if (fn == null) return List<Object?>.from(list);
          return <Object?>[
            for (var i = 0; i < list.length; i++)
              if (_isTruthy(fn.callSync([list[i], i, list]))) list[i],
          ];
        });
      case 'reduce':
        return ScriptingHostFunction.sync((a) {
          final fn = a.firstOrNull as ScriptingCallable?;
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
          final fn = a.firstOrNull as ScriptingCallable?;
          if (fn != null) {
            for (var i = 0; i < list.length; i++) {
              fn.callSync([list[i], i, list]);
            }
          }
          return null;
        });
      case 'find':
        return ScriptingHostFunction.sync((a) {
          final fn = a.firstOrNull as ScriptingCallable?;
          if (fn == null) return null;
          for (var i = 0; i < list.length; i++) {
            if (_isTruthy(fn.callSync([list[i], i, list]))) return list[i];
          }
          return null;
        });
      case 'findIndex':
        return ScriptingHostFunction.sync((a) {
          final fn = a.firstOrNull as ScriptingCallable?;
          if (fn == null) return -1;
          for (var i = 0; i < list.length; i++) {
            if (_isTruthy(fn.callSync([list[i], i, list]))) return i;
          }
          return -1;
        });
      case 'some':
        return ScriptingHostFunction.sync((a) {
          final fn = a.firstOrNull as ScriptingCallable?;
          if (fn == null) return false;
          for (var i = 0; i < list.length; i++) {
            if (_isTruthy(fn.callSync([list[i], i, list]))) return true;
          }
          return false;
        });
      case 'every':
        return ScriptingHostFunction.sync((a) {
          final fn = a.firstOrNull as ScriptingCallable?;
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
          final cmp = a.firstOrNull as ScriptingCallable?;
          list.sort((x, y) {
            if (cmp != null) return _toNum(cmp.callSync([x, y])).round();
            return _toJsString(x).compareTo(_toJsString(y));
          });
          return list;
        });
      case 'flat':
        return ScriptingHostFunction.sync((_) {
          final out = <Object?>[];
          for (final e in list) {
            if (e is List) {
              out.addAll(e);
            } else {
              out.add(e);
            }
          }
          return out;
        });
      case 'at':
        return ScriptingHostFunction.sync((a) {
          final idx = _toNum(a.firstOrNull).toInt();
          final resolved = idx < 0 ? list.length + idx : idx;
          return (resolved >= 0 && resolved < list.length) ? list[resolved] : null;
        });
      default:
        return null;
    }
  }

  ScriptingHostFunction? _stringMethod(String s, String name) {
    switch (name) {
      case 'trim':
        return ScriptingHostFunction.sync((_) => s.trim());
      case 'trimStart':
        return ScriptingHostFunction.sync((_) => s.trimLeft());
      case 'trimEnd':
        return ScriptingHostFunction.sync((_) => s.trimRight());
      case 'toLowerCase':
        return ScriptingHostFunction.sync((_) => s.toLowerCase());
      case 'toUpperCase':
        return ScriptingHostFunction.sync((_) => s.toUpperCase());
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
          if (sep is RegExp) return s.split(sep).cast<Object?>().toList();
          return s.split(sep.toString()).cast<Object?>().toList();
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
          final rep = _toJsString(a[1]);
          if (target is RegExp) return s.replaceFirst(target, rep);
          return s.replaceFirst(target.toString(), rep);
        });
      case 'replaceAll':
        return ScriptingHostFunction.sync((a) {
          if (a.length < 2) return s;
          final target = a[0];
          final rep = _toJsString(a[1]);
          if (target is RegExp) return s.replaceAll(target, rep);
          return s.replaceAll(target.toString(), rep);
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
      case 'match':
        return ScriptingHostFunction.sync((a) {
          final arg = a.firstOrNull;
          final re = arg is RegExp ? arg : RegExp(arg?.toString() ?? '');
          final m = re.firstMatch(s);
          if (m == null) return null;
          return [for (var i = 0; i <= m.groupCount; i++) m.group(i)];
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
        return _toNum(l) < _toNum(r);
      case '<=':
        return _toNum(l) <= _toNum(r);
      case '>':
        return _toNum(l) > _toNum(r);
      case '>=':
        return _toNum(l) >= _toNum(r);
      case 'in':
        return r is Map && r.containsKey(l?.toString());
      default:
        return null;
    }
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
      default:
        return rhsFn();
    }
  }

  static bool _isTruthy(Object? v) {
    if (v == null) return false;
    if (v is bool) return v;
    if (v is num) return v != 0 && !v.isNaN;
    if (v is String) return v.isNotEmpty;
    return true;
  }

  static num _toNum(Object? v) {
    if (v is num) return v;
    if (v is bool) return v ? 1 : 0;
    if (v == null) return 0;
    return num.tryParse(v.toString().trim()) ?? 0;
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
    while (_presentedStack.isNotEmpty) {
      final top = _presentedStack.removeLast();
      if (!top.completer.isCompleted) top.completer.complete(null);
    }
    super.dispose();
  }
}
