import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';

import 'scripting_modules.dart';
import 'scripting_parser.dart';
import 'scripting_zlib.dart';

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

class _TraversalBudget {
  _TraversalBudget({
    required this.maxNodes,
    this.maxOutputLength,
    this.onStep,
  });

  final int maxNodes;
  final int? maxOutputLength;
  final void Function()? onStep;
  int nodes = 0;
  int outputLength = 0;

  void visitNode(String context) {
    onStep?.call();
    if (++nodes > maxNodes) {
      ScriptingEngine._throwJsRangeError(
        '$context: maximum traversal node limit exceeded',
      );
    }
  }

  void addOutputLength(int delta, String context) {
    if (delta <= 0) return;
    outputLength += delta;
    if (maxOutputLength != null && outputLength > maxOutputLength!) {
      ScriptingEngine._throwJsRangeError(
        '$context: maximum string length exceeded',
      );
    }
  }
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
    this.isGenerator = false,
    this.name,
    this.superClass,
  });

  final ScriptingEngine engine;
  final _JsEnv closureEnv;
  final List<ScFuncParam> params;
  final ScNode body;
  final bool isAsync;
  final bool isGenerator;
  final String? name;
  final _ScClassDef? superClass;

  @override
  Object? callSync(List<Object?> args, {Object? thisObj}) {
    if (isGenerator) {
      if (isAsync) {
        return engine._createAsyncGenerator(this, args, thisObj: thisObj);
      }
      return engine._createSyncGenerator(this, args, thisObj: thisObj);
    }
    if (isAsync) {
      return ScriptingPromise(callAsync(args, thisObj: thisObj));
    }
    return engine._invokeUserSync(this, args, thisObj: thisObj);
  }

  @override
  Future<Object?> callAsync(List<Object?> args, {Object? thisObj}) async {
    if (isGenerator) {
      if (isAsync) {
        return engine._createAsyncGenerator(this, args, thisObj: thisObj);
      }
      return engine._createSyncGenerator(this, args, thisObj: thisObj);
    }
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
  final Map<String, ScriptingCallable> methods;
  final Map<String, ScriptingCallable> getters;
  final Map<String, ScriptingCallable> setters;

  bool isSubclassOf(_ScClassDef target) {
    _ScClassDef? cur = this;
    while (cur != null) {
      if (identical(cur, target)) return true;
      cur = cur.superClass;
    }
    return false;
  }

  ScriptingCallable? lookupMethod(String key) {
    _ScClassDef? cur = this;
    while (cur != null) {
      final m = cur.methods[key];
      if (m != null) return m;
      cur = cur.superClass;
    }
    return null;
  }

  ScriptingCallable? lookupGetter(String key) {
    _ScClassDef? cur = this;
    while (cur != null) {
      final g = cur.getters[key];
      if (g != null) return g;
      cur = cur.superClass;
    }
    return null;
  }

  ScriptingCallable? lookupSetter(String key) {
    _ScClassDef? cur = this;
    while (cur != null) {
      final s = cur.setters[key];
      if (s != null) return s;
      cur = cur.superClass;
    }
    return null;
  }
}

/// JS-compatible RegExp match array exposing `.groups`, `.index`, and `.input`.
class _ScRegExpMatch extends ListBase<Object?> {
  _ScRegExpMatch(
    this._items, {
    required this.index,
    required this.input,
    this.groups,
  });

  final List<Object?> _items;
  final int index;
  final String input;
  final Map<String, Object?>? groups;

  @override
  int get length => _items.length;

  @override
  set length(int newLength) => _items.length = newLength;

  @override
  Object? operator [](int i) => _items[i];

  @override
  void operator []=(int i, Object? value) => _items[i] = value;

  static _ScRegExpMatch fromDartMatch(RegExpMatch m, String input) {
    final items = <Object?>[for (var i = 0; i <= m.groupCount; i++) m.group(i)];
    Map<String, Object?>? groups;
    final names = m.groupNames;
    if (names.isNotEmpty) {
      groups = <String, Object?>{
        for (final name in names) name: m.namedGroup(name),
      };
    }
    return _ScRegExpMatch(items, index: m.start, input: input, groups: groups);
  }
}

enum _ScTypedArrayKind {
  int8('Int8Array', 1, false),
  int16('Int16Array', 2, false),
  uint16('Uint16Array', 2, false),
  int32('Int32Array', 4, false),
  uint32('Uint32Array', 4, false),
  float32('Float32Array', 4, true),
  float64('Float64Array', 8, true);

  const _ScTypedArrayKind(this.typeName, this.bytesPerElement, this.isFloat);

  final String typeName;
  final int bytesPerElement;
  final bool isFloat;
}

/// Fixed-length ECMA-262 numeric TypedArray (`Int8Array`, `Int16Array`,
/// `Uint16Array`, `Int32Array`, `Uint32Array`, `Float32Array`, `Float64Array`)
/// backed by a shared [Uint8List] / `ArrayBuffer` view with safe coerced element
/// writes and Dart [List] interoperability.
class _ScTypedArray extends ListBase<Object?> {
  _ScTypedArray._view(
    this.kind,
    this._bufferBytes,
    this.bufferObject,
    this.byteOffset,
    this._length,
  ) : _byteData = ByteData.sublistView(
          _bufferBytes,
          byteOffset,
          byteOffset + _length * kind.bytesPerElement,
        );

  factory _ScTypedArray.filled(
    _ScTypedArrayKind kind,
    int length, {
    void Function(int)? consumeSteps,
  }) {
    final bytes = Uint8List(length * kind.bytesPerElement);
    final bufferObj = ScriptingEngine._createArrayBufferObject(
      bytes,
      consumeSteps: consumeSteps,
    );
    return _ScTypedArray._view(kind, bytes, bufferObj, 0, length);
  }

  factory _ScTypedArray.onBuffer(
    _ScTypedArrayKind kind,
    Uint8List bufferBytes,
    Map<String, Object?> bufferObject,
    int byteOffset,
    int length,
  ) {
    return _ScTypedArray._view(
      kind,
      bufferBytes,
      bufferObject,
      byteOffset,
      length,
    );
  }

  final _ScTypedArrayKind kind;
  final Uint8List _bufferBytes;
  final Map<String, Object?> bufferObject;
  final int byteOffset;
  final int _length;
  final ByteData _byteData;

  int get bytesPerElement => kind.bytesPerElement;
  int get byteLength => _length * kind.bytesPerElement;
  Uint8List get viewBytes =>
      Uint8List.sublistView(_bufferBytes, byteOffset, byteOffset + byteLength);

  _ScTypedArray clone({void Function(int)? consumeSteps}) {
    final copy = Uint8List(byteLength);
    if (byteLength > 0) {
      copy.setRange(0, byteLength, _bufferBytes, byteOffset);
    }
    final bufferObj = ScriptingEngine._createArrayBufferObject(
      copy,
      consumeSteps: consumeSteps,
    );
    return _ScTypedArray._view(kind, copy, bufferObj, 0, _length);
  }

  _ScTypedArray sliceRange(
    int start,
    int end, {
    void Function(int)? consumeSteps,
  }) {
    final count = end - start;
    final sliceByteLen = count * kind.bytesPerElement;
    final copy = Uint8List(sliceByteLen);
    if (sliceByteLen > 0) {
      copy.setRange(
        0,
        sliceByteLen,
        _bufferBytes,
        byteOffset + start * kind.bytesPerElement,
      );
    }
    final bufferObj = ScriptingEngine._createArrayBufferObject(
      copy,
      consumeSteps: consumeSteps,
    );
    return _ScTypedArray._view(kind, copy, bufferObj, 0, count);
  }

  _ScTypedArray subarrayRange(int start, int end) {
    return _ScTypedArray._view(
      kind,
      _bufferBytes,
      bufferObject,
      byteOffset + start * kind.bytesPerElement,
      end - start,
    );
  }

  @override
  int get length => _length;

  @override
  set length(int newLength) {
    ScriptingEngine._throwJsTypeError(
      'Cannot redefine property: length on ${kind.typeName}',
    );
  }

  @override
  num operator [](int index) {
    final off = index * kind.bytesPerElement;
    return switch (kind) {
      _ScTypedArrayKind.int8 => _byteData.getInt8(off),
      _ScTypedArrayKind.int16 => _byteData.getInt16(off, Endian.host),
      _ScTypedArrayKind.uint16 => _byteData.getUint16(off, Endian.host),
      _ScTypedArrayKind.int32 => _byteData.getInt32(off, Endian.host),
      _ScTypedArrayKind.uint32 => _byteData.getUint32(off, Endian.host),
      _ScTypedArrayKind.float32 => _byteData.getFloat32(off, Endian.host),
      _ScTypedArrayKind.float64 => _byteData.getFloat64(off, Endian.host),
    };
  }

  @override
  void operator []=(int index, Object? value) {
    if (index < 0 || index >= _length) return;
    final off = index * kind.bytesPerElement;
    switch (kind) {
      case _ScTypedArrayKind.int8:
        _byteData.setInt8(off, ScriptingEngine._coerceTypedArrayInt(kind, value));
        break;
      case _ScTypedArrayKind.int16:
        _byteData.setInt16(
          off,
          ScriptingEngine._coerceTypedArrayInt(kind, value),
          Endian.host,
        );
        break;
      case _ScTypedArrayKind.uint16:
        _byteData.setUint16(
          off,
          ScriptingEngine._coerceTypedArrayInt(kind, value),
          Endian.host,
        );
        break;
      case _ScTypedArrayKind.int32:
        _byteData.setInt32(
          off,
          ScriptingEngine._coerceTypedArrayInt(kind, value),
          Endian.host,
        );
        break;
      case _ScTypedArrayKind.uint32:
        _byteData.setUint32(
          off,
          ScriptingEngine._coerceTypedArrayInt(kind, value),
          Endian.host,
        );
        break;
      case _ScTypedArrayKind.float32:
        _byteData.setFloat32(
          off,
          ScriptingEngine._jsToNumber(value).toDouble(),
          Endian.host,
        );
        break;
      case _ScTypedArrayKind.float64:
        _byteData.setFloat64(
          off,
          ScriptingEngine._jsToNumber(value).toDouble(),
          Endian.host,
        );
        break;
    }
  }
}

/// JS-compatible RegExp wrapper preserving flags (`d`, `g`, `i`, `m`, `s`, `u`, `v`, `y`) alongside Dart's [RegExp].
class _ScRegExp {
  _ScRegExp(String source, this.flags)
      : source = source.isEmpty ? '(?:)' : source,
        regex = RegExp(
          source.isEmpty ? '(?:)' : source,
          caseSensitive: !flags.contains('i'),
          multiLine: flags.contains('m'),
          dotAll: flags.contains('s'),
          unicode: flags.contains('u') || flags.contains('v'),
        );

  final String source;
  final String flags;
  final RegExp regex;
  int lastIndex = 0;

  bool get hasIndices => flags.contains('d');
  bool get global => flags.contains('g');
  bool get ignoreCase => flags.contains('i');
  bool get multiline => flags.contains('m');
  bool get dotAll => flags.contains('s');
  bool get unicode => flags.contains('u');
  bool get unicodeSets => flags.contains('v');
  bool get sticky => flags.contains('y');

  RegExpMatch? execMatch(String input) {
    if (!global && !sticky) {
      return regex.firstMatch(input);
    }
    final startIndex = lastIndex < 0 ? 0 : lastIndex;
    if (startIndex > input.length) {
      lastIndex = 0;
      return null;
    }
    if (sticky) {
      final m = regex.matchAsPrefix(input, startIndex) as RegExpMatch?;
      if (m == null) {
        lastIndex = 0;
        return null;
      }
      lastIndex = m.end;
      return m;
    }
    final m = regex.allMatches(input, startIndex).firstOrNull;
    if (m == null) {
      lastIndex = 0;
      return null;
    }
    lastIndex = m.end;
    return m;
  }

  @override
  String toString() => '/$source/$flags';
}

/// ES6 `Proxy(target, handler)` runtime wrapper.
class _ScProxy {
  _ScProxy(this.target, this.handler, {int? proxyDepth})
      : proxyDepth = proxyDepth ??
            ((target is _ScProxy ? target.proxyDepth : 0) >
                    (handler is _ScProxy ? handler.proxyDepth : 0)
                ? (target is _ScProxy ? target.proxyDepth : 0) + 1
                : (handler is _ScProxy ? handler.proxyDepth : 0) + 1);

  final Object target;
  final Object handler;
  final int proxyDepth;
  bool revoked = false;
}

/// Sentinel for WeakMap null values so `.has(k)` distinguishes stored `null` from missing keys.
final Object _weakMapNullSentinel = Object();

/// Sentinel for JS Map NaN keys so SameValueZero matches `NaN` with `NaN`.
final Object _mapNaNSentinel = Object();

/// Reactive hook state backing `useAgentResponse()`.
class _AgentResponseState {
  String status = 'idle';
  String text = '';
  Object? error;
  int requestId = 0;
  bool cancelled = false;
}

/// WidgetsBindingObserver bridge for `useWindowDimensions` and `useKeyboardVisible`.
class _ViewportMetricsObserver with WidgetsBindingObserver {
  _ViewportMetricsObserver(this.onMetricsChanged);

  final VoidCallback onMetricsChanged;

  @override
  void didChangeMetrics() {
    onMetricsChanged();
  }
}

/// Internal pause signal thrown inside a sync generator step when a `yield` or `yield*` is hit.
class _SyncYieldPause {
  const _SyncYieldPause(this.value, {this.delegate = false});
  final Object? value;
  final bool delegate;
}

/// Internal resume command sent into an `async function*` coroutine.
class _AsyncGenResume {
  const _AsyncGenResume.next(this.value)
      : isReturn = false,
        isThrow = false;
  const _AsyncGenResume.ret(this.value)
      : isReturn = true,
        isThrow = false;
  const _AsyncGenResume.err(this.value)
      : isReturn = false,
        isThrow = true;

  final Object? value;
  final bool isReturn;
  final bool isThrow;
}

/// Active coroutine context for `async function*` execution.
class _AsyncGenContext {
  Completer<Map<String, Object?>>? pendingStep;
  Completer<_AsyncGenResume>? resumeCompleter;
  bool started = false;
  bool done = false;

  Future<Object?> yieldValue(Object? value) async {
    final step = pendingStep;
    pendingStep = null;
    if (step != null && !step.isCompleted) {
      step.complete(<String, Object?>{'value': value, 'done': false});
    }
    final nextResume = Completer<_AsyncGenResume>();
    resumeCompleter = nextResume;
    final cmd = await nextResume.future;
    if (cmd.isReturn) {
      throw _ReturnSignal(cmd.value);
    }
    if (cmd.isThrow) {
      throw _JsThrown(cmd.value);
    }
    return cmd.value;
  }
}

sealed class _SyncGenFrame {}

class _SyncBlockFrame extends _SyncGenFrame {
  _SyncBlockFrame(this.stmts, this.env);
  List<ScStmt> stmts;
  final _JsEnv env;
  int index = 0;
}

class _SyncExprResumeFrame extends _SyncGenFrame {
  _SyncExprResumeFrame(this.expr, this.env, this.onComplete);
  final ScExpr expr;
  final _JsEnv env;
  final void Function(Object? value) onComplete;
  final List<Object?> yieldResults = <Object?>[];
}

abstract class _SyncLoopFrame extends _SyncGenFrame {
  _SyncLoopFrame(this.label);
  final String? label;
}

class _SyncWhileFrame extends _SyncLoopFrame {
  _SyncWhileFrame(this.stmt, this.env) : super(null);
  final ScWhileStmt stmt;
  final _JsEnv env;
}

class _SyncDoWhileFrame extends _SyncLoopFrame {
  _SyncDoWhileFrame(this.stmt, this.env) : super(null);
  final ScDoWhileStmt stmt;
  final _JsEnv env;
  bool first = true;
}

class _SyncForFrame extends _SyncLoopFrame {
  _SyncForFrame(this.stmt, this.loopEnv) : super(null);
  final ScForStmt stmt;
  final _JsEnv loopEnv;
  bool initialized = false;
  bool needsUpdate = false;
}

class _SyncForOfFrame extends _SyncLoopFrame {
  _SyncForOfFrame(this.stmt, this.items, this.env) : super(null);
  final ScForOfInStmt stmt;
  final List<Object?> items;
  final _JsEnv env;
  int index = 0;
}

class _SyncTryFrame extends _SyncGenFrame {
  _SyncTryFrame(this.stmt, this.env);
  final ScTryStmt stmt;
  final _JsEnv env;
  bool enteredTry = false;
  int phase = 0; // 0 = try, 1 = catch, 2 = finally
  Object? pendingAbrupt;
}

class _SyncYieldStarFrame extends _SyncGenFrame {
  _SyncYieldStarFrame({
    required this.iterator,
    required this.nextFn,
    this.returnFn,
    this.throwFn,
  });
  final Map<String, Object?> iterator;
  final ScriptingCallable nextFn;
  final ScriptingCallable? returnFn;
  final ScriptingCallable? throwFn;
  bool hasStepped = false;
  Object? pendingSent;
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

/// Exception thrown by host functions to throw/reject with a JS value directly
/// (preserving custom Error / AbortError / reason values in JS `try/catch`).
class ScriptingJsException implements Exception {
  const ScriptingJsException(this.value);
  final Object? value;

  @override
  String toString() {
    final v = value;
    if (v is Map) {
      final name = v['name']?.toString();
      final msg = v['message']?.toString();
      if (name != null && name.isNotEmpty) {
        return (msg != null && msg.isNotEmpty) ? '$name: $msg' : name;
      }
    }
    return v?.toString() ?? 'ScriptingJsException';
  }
}

class _JsThrown extends ScriptingJsException {
  const _JsThrown(super.value);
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
  bool readKeyboardVisible = false;
  bool? keyboardVisible;
  bool readWindowDimensions = false;
  Map<String, Object?>? windowDimensions;
  final Map<Object, Object?> contexts = <Object, Object?>{};
}

class _MemoDepFrame {
  _MemoDepFrame({
    required this.entryThemeSnapshot,
    required this.entryReducedMotion,
    required this.entryColorScheme,
    required this.entryKeyboardVisible,
    required this.entryWindowDimensions,
    required this.entryContextDepth,
  });

  final Map<String, Object?> entryThemeSnapshot;
  final bool entryReducedMotion;
  final String entryColorScheme;
  final bool entryKeyboardVisible;
  final Map<String, Object?> entryWindowDimensions;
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
    required this.id,
    required this.element,
    required this.completer,
    this.title,
    this.asSheet = false,
  });

  final int id;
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
    this.keyboardVisibleProvider,
    this.windowDimensionsProvider,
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
  final bool Function()? keyboardVisibleProvider;
  final Map<String, Object?> Function()? windowDimensionsProvider;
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
  static const int _maxStringLength = 1 << 20;
  static const int _maxArrayLength = 100000;
  static const int _maxBufferLength = 1 << 20;
  static const int _maxStreamQueueEntries = 4096;
  static const int _maxStreamQueueBytes = 2 * _maxBufferLength;
  static const int _maxTraversalNodes = 65536;
  static const int _maxJsonDepth = 128;
  static const int _maxProxyDepth = 64;
  static const int _maxPromiseCombinatorItems = 65536;
  static const int _maxBigIntBits = 65536;
  static const int _maxBigIntStringLength = 131072;
  static const int maxActiveTimers = 256;
  static const int maxPendingMicrotasks = 4096;
  static const int maxMicrotasksPerTurn = 2048;
  static final BigInt _minDartInt64 = BigInt.parse('-9223372036854775808');
  static final BigInt _maxDartInt64 = BigInt.parse('9223372036854775807');
  int _steps = 0;
  int _lastRenderSteps = 0;
  int _proxyRecursionDepth = 0;
  int _pendingMicrotasks = 0;
  int _microtasksThisTurn = 0;
  bool _microtaskCircuitLoggedThisTurn = false;
  Timer? _microtaskTurnResetTimer;
  Map<String, Object?>? _cachedScriptingExports;
  Map<String, Object?>? _cachedWebStreamCtors;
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
  int _nextPresentedId = 1;

  // Reactive viewport & keyboard subscription state
  _ViewportMetricsObserver? _viewportObserver;
  final Set<String> _keyboardVisibleSubscribers = <String>{};
  final Set<String> _windowDimensionSubscribers = <String>{};
  bool? _viewportKeyboardOverride;
  Map<String, Object?>? _viewportDimensionsOverride;
  bool? _lastObservedKeyboardVisible;
  Map<String, Object?>? _lastObservedWindowDimensions;
  final List<_AsyncGenContext> _asyncGenStack = <_AsyncGenContext>[];

  void _ensureViewportObserverAttached() {
    if (_disposed || _viewportObserver != null) return;
    try {
      final binding = WidgetsBinding.instance;
      _lastObservedKeyboardVisible = _readCurrentKeyboardVisible();
      _lastObservedWindowDimensions = _readCurrentWindowDimensions();
      final obs = _ViewportMetricsObserver(_onPlatformMetricsChanged);
      binding.addObserver(obs);
      _viewportObserver = obs;
    } catch (_) {
      // Pure Dart unit tests without WidgetsFlutterBinding initialized.
    }
  }

  void _onPlatformMetricsChanged() {
    if (_disposed) return;
    final nextKb = _readCurrentKeyboardVisible();
    final nextDims = _readCurrentWindowDimensions();
    var changed = false;
    if (_lastObservedKeyboardVisible != nextKb) {
      _lastObservedKeyboardVisible = nextKb;
      for (final slotKey in _keyboardVisibleSubscribers) {
        _markSlotDirty(slotKey);
      }
      changed = true;
    }
    if (!_windowDimsEqual(_lastObservedWindowDimensions, nextDims)) {
      _lastObservedWindowDimensions = nextDims;
      for (final slotKey in _windowDimensionSubscribers) {
        _markSlotDirty(slotKey);
      }
      changed = true;
    }
    if (changed) {
      _scheduleNotify();
    }
  }

  static bool _windowDimsEqual(Map<String, Object?>? a, Map<String, Object?>? b) {
    if (a == null || b == null) return a == b;
    return a['width'] == b['width'] &&
        a['height'] == b['height'] &&
        a['scale'] == b['scale'];
  }

  /// Updates viewport dimensions and/or keyboard visibility explicitly (e.g. from host
  /// MediaQuery or tests) and triggers reactive re-renders for subscribed components.
  void updateViewportMetrics({
    double? width,
    double? height,
    double? scale,
    bool? keyboardVisible,
  }) {
    if (_disposed) return;
    var changed = false;
    if (keyboardVisible != null) {
      final prev = _readCurrentKeyboardVisible();
      _viewportKeyboardOverride = keyboardVisible;
      _lastObservedKeyboardVisible = keyboardVisible;
      if (prev != keyboardVisible) {
        for (final slotKey in _keyboardVisibleSubscribers) {
          _markSlotDirty(slotKey);
        }
        changed = true;
      }
    }
    if (width != null || height != null || scale != null) {
      final prev = _readCurrentWindowDimensions();
      final next = <String, Object?>{
        'width': width ?? prev['width'] ?? 390.0,
        'height': height ?? prev['height'] ?? 844.0,
        'scale': scale ?? prev['scale'] ?? 2.0,
      };
      _viewportDimensionsOverride = next;
      _lastObservedWindowDimensions = next;
      if (!_windowDimsEqual(prev, next)) {
        for (final slotKey in _windowDimensionSubscribers) {
          _markSlotDirty(slotKey);
        }
        changed = true;
      }
    }
    if (changed) {
      _scheduleNotify();
    }
  }

  /// Syncs viewport metrics from a Flutter [BuildContext] via `MediaQuery`.
  void syncViewportFromContext(BuildContext context) {
    final mq = MediaQuery.maybeOf(context);
    if (mq == null) return;
    updateViewportMetrics(
      width: mq.size.width,
      height: mq.size.height,
      scale: mq.devicePixelRatio,
      keyboardVisible: mq.viewInsets.bottom > 0,
    );
  }

  bool _readCurrentKeyboardVisible() {
    if (_viewportKeyboardOverride != null) return _viewportKeyboardOverride!;
    if (keyboardVisibleProvider != null) return keyboardVisibleProvider!();
    try {
      final views = WidgetsBinding.instance.platformDispatcher.views;
      if (views.isNotEmpty) {
        final v = views.first;
        final dpr = v.devicePixelRatio > 0 ? v.devicePixelRatio : 1.0;
        return (v.viewInsets.bottom / dpr) > 0;
      }
    } catch (_) {}
    return false;
  }

  Map<String, Object?> _readCurrentWindowDimensions([Map<String, Object?>? hostBindings]) {
    if (_viewportDimensionsOverride != null) {
      return Map<String, Object?>.from(_viewportDimensionsOverride!);
    }
    if (windowDimensionsProvider != null) {
      return Map<String, Object?>.from(windowDimensionsProvider!());
    }
    try {
      final views = WidgetsBinding.instance.platformDispatcher.views;
      if (views.isNotEmpty) {
        final v = views.first;
        if (v.physicalSize.width > 0 && v.physicalSize.height > 0) {
          final dpr = v.devicePixelRatio > 0 ? v.devicePixelRatio : 1.0;
          return <String, Object?>{
            'width': v.physicalSize.width / dpr,
            'height': v.physicalSize.height / dpr,
            'scale': dpr,
          };
        }
      }
    } catch (_) {}
    final dev = hostBindings?['Device'];
    if (dev is Map && dev['screen'] is Map) {
      return Map<String, Object?>.from(dev['screen'] as Map);
    }
    return const <String, Object?>{'width': 390.0, 'height': 844.0, 'scale': 2.0};
  }

  void _runSlotCleanups(_HookSlot slot) {
    _keyboardVisibleSubscribers.remove(slot.slotKey);
    _windowDimensionSubscribers.remove(slot.slotKey);
    for (final cleanup in slot.effectCleanups.values) {
      try {
        cleanup?.callSync(const []);
      } catch (_) {}
    }
    slot.effectCleanups.clear();
  }

  void _cleanupHookSlotsWithPrefix(String prefix) {
    final matching = _hookSlots.keys
        .where((k) => k == prefix || k.startsWith('$prefix/') || k.startsWith('$prefix[') || k.startsWith('$prefix.'))
        .toList(growable: false);
    for (final path in matching) {
      _mountedPathsLastRender.remove(path);
      final slot = _hookSlots.remove(path);
      if (slot != null) {
        _runSlotCleanups(slot);
      }
    }
  }

  @visibleForTesting
  int get activeTimerCount => _timers.length;

  @visibleForTesting
  int get lastRenderSteps => _lastRenderSteps;

  @visibleForTesting
  int get pendingMicrotaskCount => _pendingMicrotasks;

  @visibleForTesting
  int get microtasksThisTurn => _microtasksThisTurn;

  void _resetMicrotaskTurnCounter() {
    _microtasksThisTurn = 0;
    _microtaskCircuitLoggedThisTurn = false;
  }

  void _ensureMicrotaskTurnResetScheduled() {
    if (_disposed || _microtaskTurnResetTimer != null) return;
    _microtaskTurnResetTimer = Timer(Duration.zero, () {
      _microtaskTurnResetTimer = null;
      _resetMicrotaskTurnCounter();
    });
  }

  void _recordMicrotaskCircuitError(_ScriptingResourceLimitError err) {
    _lastError = err.message;
    if (!_microtaskCircuitLoggedThisTurn) {
      _microtaskCircuitLoggedThisTurn = true;
      logConsole('error', ['微任务熔断:', err.message]);
      _scheduleNotify();
    }
  }

  _ScriptingResourceLimitError? _tryReserveMicrotaskSlot(String source) {
    if (_disposed) return null;
    _ensureMicrotaskTurnResetScheduled();
    if (_pendingMicrotasks >= maxPendingMicrotasks) {
      final err = _ScriptingResourceLimitError(
        '$source: 待执行微任务数量超过安全上限 ($maxPendingMicrotasks)，已自动中止',
      );
      _recordMicrotaskCircuitError(err);
      return err;
    }
    if (_microtasksThisTurn >= maxMicrotasksPerTurn) {
      final err = _ScriptingResourceLimitError(
        '$source: 单轮微任务执行次数超过安全上限 ($maxMicrotasksPerTurn)，可能存在无限微任务死循环，已自动中止',
      );
      _recordMicrotaskCircuitError(err);
      return err;
    }
    _pendingMicrotasks++;
    return null;
  }

  void _reserveMicrotaskSlot(String source) {
    final err = _tryReserveMicrotaskSlot(source);
    if (err != null) throw err;
  }

  bool _beginReservedMicrotask(String source, {bool rethrowLimit = false}) {
    if (_pendingMicrotasks > 0) _pendingMicrotasks--;
    if (_disposed) return false;
    _ensureMicrotaskTurnResetScheduled();
    if (++_microtasksThisTurn > maxMicrotasksPerTurn) {
      final err = _ScriptingResourceLimitError(
        '$source: 单轮微任务执行次数超过安全上限 ($maxMicrotasksPerTurn)，可能存在无限微任务死循环，已自动中止',
      );
      _recordMicrotaskCircuitError(err);
      if (rethrowLimit) throw err;
      return false;
    }
    return true;
  }

  void _enqueueJsMicrotask(
    ScriptingCallable cb,
    List<Object?> extra,
    String source,
  ) {
    if (_disposed) return;
    _reserveMicrotaskSlot(source);
    scheduleMicrotask(() {
      if (!_beginReservedMicrotask(source)) return;
      unawaited(invokeCallback(cb, extra));
    });
  }

  T _withProxyGuard<T>(T Function() action) {
    _tickStep();
    if (_proxyRecursionDepth >= _maxProxyDepth) {
      _throwJsRangeError('Maximum proxy call stack size exceeded');
    }
    _proxyRecursionDepth++;
    try {
      return action();
    } finally {
      _proxyRecursionDepth--;
    }
  }

  ScriptingCallable? _getProxyTrap(_ScProxy proxy, String trapName) {
    final handler = proxy.handler;
    final Object? rawTrap;
    if (handler is _ScProxy) {
      rawTrap = _getProperty(handler, trapName);
    } else if (handler is Map) {
      rawTrap = handler[trapName];
    } else {
      return null;
    }
    if (rawTrap == null) return null;
    final fn = _asCallable(rawTrap);
    if (fn == null) {
      _throwJsTypeError("'$trapName' on proxy: trap returned non-callable value");
    }
    return fn;
  }

  static bool _isJsObject(Object? v) {
    return v != null && v is! bool && v is! num && v is! String && v is! BigInt;
  }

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

  void logConsole(
    String level,
    List<Object?> args, {
    bool countSteps = false,
  }) {
    if (level == 'error') _consoleErrorCount++;
    final stepFn = countSteps ? _tickStep : null;
    final sb = StringBuffer();
    for (var i = 0; i < args.length; i++) {
      if (i > 0) sb.write(' ');
      final part = _formatJsValue(args[i], onStep: stepFn);
      if (sb.length + part.length > _maxStringLength) {
        final remain = _maxStringLength - sb.length;
        if (remain > 0) sb.write(part.substring(0, remain));
        sb.write('...[truncated]');
        break;
      }
      sb.write(part);
    }
    final msg = sb.toString();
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
    final id = _nextPresentedId++;
    if (_rootElement == null && !asSheet) {
      _rootElement = element;
      _scheduleNotify();
      // For the primary root `Navigation.present(<App />)`, keep promise pending until dismissed or exit.
      _presentedStack.add(_PresentedEntry(id: id, element: element, completer: completer, title: title));
    } else {
      _presentedStack.add(
        _PresentedEntry(id: id, element: element, completer: completer, title: title, asSheet: asSheet),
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
      _cleanupHookSlotsWithPrefix('present_${top.id}');
      if (!top.completer.isCompleted) top.completer.complete(result);
      _scheduleNotify();
      return true;
    }
    if (_presentedStack.length == 1 && _rootElement != _presentedStack.first.element) {
      final top = _presentedStack.removeLast();
      _cleanupHookSlotsWithPrefix('present_${top.id}');
      if (!top.completer.isCompleted) top.completer.complete(result);
      _scheduleNotify();
      return true;
    }
    if (_presentedStack.isNotEmpty) {
      final top = _presentedStack.removeLast();
      _cleanupHookSlotsWithPrefix('present_${top.id}');
      _cleanupHookSlotsWithPrefix('root');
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
      _cleanupHookSlotsWithPrefix('present_${top.id}');
      if (!top.completer.isCompleted) top.completer.complete(value);
    }
    _cleanupHookSlotsWithPrefix('root');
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
      _lastError = e is ScriptingJsException ? _formatJsValue(e.value) : e.toString();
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
      final rootPath = _presentedStack.isNotEmpty && !identical(active, _rootElement)
          ? 'present_${_presentedStack.last.id}'
          : 'root';
      final expanded = _expandVNode(active, rootPath, seenPaths);
      _lastRenderSteps = _steps;
      _dirtySlotKeys.clear();
      // Cleanup unmounted component hooks
      final unmounted = _mountedPathsLastRender.difference(seenPaths);
      for (final path in unmounted) {
        final slot = _hookSlots.remove(path);
        if (slot != null) {
          _runSlotCleanups(slot);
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
                error is ScriptingJsException ? _formatJsValue(error.value) : error.toString();
            logConsole('error', ['useEffect error:', message]);
          }

          for (final eff in batch) {
            // Skip effects for components that unmounted before the microtask ran.
            if (!identical(_hookSlots[eff.slot.slotKey], eff.slot)) continue;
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
                if (identical(_hookSlots[eff.slot.slotKey], eff.slot)) {
                  eff.slot.effectCleanups[eff.index] = ret;
                } else {
                  try {
                    ret.callSync(const []);
                  } catch (_) {}
                }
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
      _lastError = e is ScriptingJsException ? _formatJsValue(e.value) : e.toString();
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
      final msg = e is ScriptingJsException ? _formatJsValue(e.value) : e.toString();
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

    // For controlled TabView (`selection` or `tabIndex` prop), only expand the active tab's
    // component subtree so switching tabs unmounts inactive tabs and runs their useEffect cleanups.
    if (node.tag == 'TabView' &&
        (node.props.containsKey('selection') || node.props.containsKey('tabIndex'))) {
      final flatRawTabs = <ScriptingVNode>[];
      void collectTabChildren(List<Object?> list) {
        for (final item in list) {
          if (item is List) {
            collectTabChildren(item);
          } else if (item is ScriptingVNode) {
            if (item.isFragment) {
              collectTabChildren(item.children);
            } else {
              flatRawTabs.add(item);
            }
          }
        }
      }
      collectTabChildren(node.children);
      if (flatRawTabs.isNotEmpty) {
        final rawSel = node.props['selection'] ?? node.props['tabIndex'];
        Object? resolvedSel = rawSel;
        if (rawSel is Map && rawSel['__gb_observable__'] is ScriptingObservable) {
          resolvedSel = (rawSel['__gb_observable__'] as ScriptingObservable).value;
        }
        var activeIdx = 0;
        if (resolvedSel is num) {
          final byVal = flatRawTabs.indexWhere(
            (tab) => tab.props['value'] == resolvedSel || tab.props['tag'] == resolvedSel,
          );
          activeIdx = (byVal >= 0 ? byVal : _toSafeInt(resolvedSel)).clamp(0, flatRawTabs.length - 1);
        } else if (resolvedSel is String && resolvedSel.isNotEmpty) {
          final matched = flatRawTabs.indexWhere(
            (tab) => (tab.props['value'] ?? tab.props['tag'] ?? tab.props['title']).toString() == resolvedSel,
          );
          if (matched >= 0) activeIdx = matched;
        }
        final tabChildren = <Object?>[];
        for (var i = 0; i < flatRawTabs.length; i++) {
          final tab = flatRawTabs[i];
          if (i == activeIdx) {
            final expandedTab = _expandVNode(tab, '$path[$i]', seenPaths);
            if (expandedTab != null) tabChildren.add(expandedTab);
          } else {
            final metaProps = <String, Object?>{};
            tab.props.forEach((k, v) {
              if (v is! ScriptingVNode) metaProps[k] = v;
            });
            tabChildren.add(
              ScriptingVNode(
                tag: tab.componentFn != null ? 'Group' : tab.tag,
                props: metaProps,
                children: const <Object?>[],
                key: tab.key,
              ),
            );
          }
        }
        return ScriptingVNode(
          tag: node.tag,
          props: expandedProps,
          children: tabChildren,
          key: node.key,
          isFragment: node.isFragment,
        );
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
    if (err is ScriptingJsException) {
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
          final cbMsg = cbErr is ScriptingJsException ? _formatJsValue(cbErr.value) : cbErr.toString();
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
      final fbMsg = fbErr is ScriptingJsException ? _formatJsValue(fbErr.value) : fbErr.toString();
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
    if (deps.readKeyboardVisible && deps.keyboardVisible != _readCurrentKeyboardVisible()) {
      return false;
    }
    if (deps.readWindowDimensions &&
        !_windowDimsEqual(deps.windowDimensions, _readCurrentWindowDimensions())) {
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
      if (childDeps.readKeyboardVisible && !frame.deps.readKeyboardVisible) {
        frame.deps.readKeyboardVisible = true;
        frame.deps.keyboardVisible = frame.entryKeyboardVisible;
      }
      if (childDeps.readWindowDimensions && !frame.deps.readWindowDimensions) {
        frame.deps.readWindowDimensions = true;
        frame.deps.windowDimensions = Map<String, Object?>.from(frame.entryWindowDimensions);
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
      entryKeyboardVisible: _readCurrentKeyboardVisible(),
      entryWindowDimensions: _readCurrentWindowDimensions(),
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
        _ensureViewportObserverAttached();
        final slot = _activeHookSlot;
        if (slot != null) {
          _windowDimensionSubscribers.add(slot.slotKey);
        }
        final current = _readCurrentWindowDimensions(hostBindings);
        for (final frame in _memoDepStack) {
          if (!frame.deps.readWindowDimensions) {
            frame.deps.readWindowDimensions = true;
            frame.deps.windowDimensions = Map<String, Object?>.from(frame.entryWindowDimensions);
          }
        }
        return current;
      }),
      'useNavigation': ScriptingHostFunction.sync((_) => hostBindings['Navigation']),
      'useKeyboardVisible': ScriptingHostFunction.sync((_) {
        _ensureViewportObserverAttached();
        final slot = _activeHookSlot;
        if (slot != null) {
          _keyboardVisibleSubscribers.add(slot.slotKey);
        }
        for (final frame in _memoDepStack) {
          if (!frame.deps.readKeyboardVisible) {
            frame.deps.readKeyboardVisible = true;
            frame.deps.keyboardVisible = frame.entryKeyboardVisible;
          }
        }
        return _readCurrentKeyboardVisible();
      }),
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
        final slot = _activeHookSlot;
        _AgentResponseState state;
        String? ownerSlotKey;
        if (slot != null) {
          ownerSlotKey = slot.slotKey;
          final idx = _activeHookIndex++;
          if (idx >= slot.hooks.length) {
            state = _AgentResponseState();
            slot.hooks.add(state);
          } else if (slot.hooks[idx] is _AgentResponseState) {
            state = slot.hooks[idx] as _AgentResponseState;
          } else {
            state = _AgentResponseState();
            slot.hooks[idx] = state;
          }
        } else {
          state = _AgentResponseState();
        }

        void notifyStateChange() {
          if (ownerSlotKey != null) _markSlotDirty(ownerSlotKey);
          _scheduleNotify();
        }

        return <String, Object?>{
          'status': state.status,
          'text': state.text,
          'error': state.error,
          'loading': state.status == 'loading' || state.status == 'streaming',
          'send': ScriptingHostFunction.async((sendArgs) async {
            final reqId = ++state.requestId;
            state.cancelled = false;
            state.status = 'loading';
            state.text = '';
            state.error = null;
            notifyStateChange();
            try {
              Object? rawResult = '';
              if (gb is Map && gb['ai'] is Map && (gb['ai'] as Map)['ask'] is ScriptingCallable) {
                rawResult = await ((gb['ai'] as Map)['ask'] as ScriptingCallable).callAsync(sendArgs);
                if (rawResult is ScriptingPromise) {
                  rawResult = await rawResult.future;
                }
              }
              if (_disposed || state.cancelled || state.requestId != reqId) {
                return state.text;
              }
              final resolvedText = rawResult is String
                  ? rawResult
                  : (rawResult is Map && rawResult['text'] != null
                      ? rawResult['text'].toString()
                      : _toJsString(rawResult));
              state.status = 'done';
              state.text = resolvedText;
              state.error = null;
              notifyStateChange();
              return resolvedText;
            } catch (e) {
              if (_disposed || state.cancelled || state.requestId != reqId) {
                return '';
              }
              state.status = 'error';
              state.error = e is ScriptingJsException ? _formatJsValue(e.value) : e.toString();
              notifyStateChange();
              return '';
            }
          }),
          'cancel': ScriptingHostFunction.sync((_) {
            state.requestId++;
            state.cancelled = true;
            state.status = 'cancelled';
            notifyStateChange();
            return null;
          }),
          'reset': ScriptingHostFunction.sync((_) {
            state.requestId++;
            state.cancelled = false;
            state.status = 'idle';
            state.text = '';
            state.error = null;
            notifyStateChange();
            return null;
          }),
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
      ..._webStreamCtors(),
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
              'x': a.isNotEmpty ? _jsToNumber(a[0]) : 0.0,
              'y': a.length > 1 ? _jsToNumber(a[1]) : 0.0,
            }),
      },
      'MapCoordinate': <String, Object?>{
        '__ctor__': ScriptingHostFunction.sync((a) => <String, Object?>{
              'latitude': a.isNotEmpty ? _jsToNumber(a[0]) : 0.0,
              'longitude': a.length > 1 ? _jsToNumber(a[1]) : 0.0,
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
        logConsole('log', args, countSteps: true);
        return null;
      }),
      'info': ScriptingHostFunction.sync((args) {
        logConsole('info', args, countSteps: true);
        return null;
      }),
      'warn': ScriptingHostFunction.sync((args) {
        logConsole('warn', args, countSteps: true);
        return null;
      }),
      'error': ScriptingHostFunction.sync((args) {
        logConsole('error', args, countSteps: true);
        return null;
      }),
      'debug': ScriptingHostFunction.sync((args) {
        logConsole('debug', args, countSteps: true);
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
        logConsole('log', args, countSteps: true);
        return null;
      }),
      'dir': ScriptingHostFunction.sync((args) {
        logConsole('log', args, countSteps: true);
        return null;
      }),
      'trace': ScriptingHostFunction.sync((args) {
        logConsole('debug', args, countSteps: true);
        return null;
      }),
      'assert': ScriptingHostFunction.sync((args) {
        if (args.isNotEmpty && !_isTruthy(args.first)) {
          logConsole('error', ['Assertion failed:', ...args.skip(1)], countSteps: true);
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
        if (args.isEmpty) {
          throw _JsThrown(<String, Object?>{
            '__gb_error__': true,
            'name': 'SyntaxError',
            'message': 'Unexpected end of JSON input',
          });
        }
        final rawText = args.first == null ? 'null' : _toJsString(args.first);
        _validateJsonParseInput(rawText, maxDepth: _maxJsonDepth);
        Object? parsed;
        try {
          parsed = jsonDecode(rawText);
        } on FormatException catch (e) {
          throw _JsThrown(<String, Object?>{
            '__gb_error__': true,
            'name': 'SyntaxError',
            'message': 'Unexpected JSON syntax: ${e.message}',
          });
        } on StackOverflowError {
          _throwJsRangeError('JSON.parse: maximum nesting depth exceeded');
        }
        final reviver = args.length >= 2 ? _asCallable(args[1]) : null;
        if (reviver != null) {
          final root = <String, Object?>{'': parsed};
          return _reviveJson(
            root,
            '',
            reviver,
            onStep: _tickStep,
          );
        }
        return parsed;
      }),
      'stringify': ScriptingHostFunction.sync((args) {
        if (args.isEmpty) return null;
        final value = args.first;
        final replacerArg = args.length >= 2 ? args[1] : null;
        final replacerFn = _asCallable(replacerArg);
        final List<String>? whitelist = replacerFn == null && replacerArg is List
            ? <String>{
                for (final item in replacerArg)
                  if (item is String || item is num) _toJsString(item),
              }.toList()
            : null;
        final spaceArg = args.length >= 3 ? args[2] : null;
        String? indent;
        if (spaceArg is num) {
          if (!spaceArg.isNaN && spaceArg > 0) {
            final count = spaceArg.isInfinite ? 10 : spaceArg.truncate().clamp(0, 10);
            if (count > 0) indent = ' ' * count;
          }
        } else if (spaceArg is String && spaceArg.isNotEmpty) {
          indent = spaceArg.length > 10 ? spaceArg.substring(0, 10) : spaceArg;
        }
        final enc = indent != null ? JsonEncoder.withIndent(indent) : const JsonEncoder();
        final indentStep = indent?.length ?? 0;
        if (replacerFn != null || whitelist != null) {
          final holder = <String, Object?>{'': value};
          final prepared = _prepareJsonValue(
            holder,
            '',
            value,
            replacerFn: replacerFn,
            whitelist: whitelist,
            onStep: _tickStep,
            indentStep: indentStep,
          );
          if (identical(prepared, _jsonOmitSentinel)) return null;
          final out = enc.convert(prepared);
          if (out.length > _maxStringLength) {
            _throwJsRangeError('JSON.stringify: maximum string length exceeded');
          }
          return out;
        }
        final prepared = _toJsonSafe(
          value,
          onStep: _tickStep,
          indentStep: indentStep,
        );
        if (identical(prepared, _jsonOmitSentinel)) return null;
        final out = enc.convert(prepared);
        if (out.length > _maxStringLength) {
          _throwJsRangeError('JSON.stringify: maximum string length exceeded');
        }
        return out;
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
      'abs': ScriptingHostFunction.sync((a) => _jsToNumber(a.firstOrNull).abs()),
      'floor': ScriptingHostFunction.sync((a) => _jsMathFloor(_jsToNumber(a.firstOrNull))),
      'ceil': ScriptingHostFunction.sync((a) => _jsMathCeil(_jsToNumber(a.firstOrNull))),
      'round': ScriptingHostFunction.sync((a) => _jsMathRound(_jsToNumber(a.firstOrNull))),
      'trunc': ScriptingHostFunction.sync((a) => _jsMathTrunc(_jsToNumber(a.firstOrNull))),
      'sqrt': ScriptingHostFunction.sync((a) => math.sqrt(_jsToNumber(a.firstOrNull))),
      'cbrt': ScriptingHostFunction.sync((a) {
        final v = _jsToNumber(a.firstOrNull).toDouble();
        if (v.isNaN || v == 0 || v.isInfinite) return v;
        return v < 0 ? -math.pow(-v, 1.0 / 3.0) : math.pow(v, 1.0 / 3.0);
      }),
      'pow': ScriptingHostFunction.sync(
        (a) => _jsPow(
          _jsToNumber(a.firstOrNull),
          _jsToNumber(a.length > 1 ? a[1] : null),
        ),
      ),
      'min': ScriptingHostFunction.sync((a) {
        if (a.isEmpty) return double.infinity;
        num best = double.infinity;
        for (final raw in a) {
          final v = _jsToNumber(raw);
          if (v.isNaN) return double.nan;
          if (v < best || (v == 0 && best == 0 && v.isNegative)) {
            best = v;
          }
        }
        return best;
      }),
      'max': ScriptingHostFunction.sync((a) {
        if (a.isEmpty) return double.negativeInfinity;
        num best = double.negativeInfinity;
        for (final raw in a) {
          final v = _jsToNumber(raw);
          if (v.isNaN) return double.nan;
          if (v > best || (v == 0 && best == 0 && !v.isNegative && best.isNegative)) {
            best = v;
          }
        }
        return best;
      }),
      'sin': ScriptingHostFunction.sync((a) => math.sin(_jsToNumber(a.firstOrNull))),
      'cos': ScriptingHostFunction.sync((a) => math.cos(_jsToNumber(a.firstOrNull))),
      'tan': ScriptingHostFunction.sync((a) => math.tan(_jsToNumber(a.firstOrNull))),
      'asin': ScriptingHostFunction.sync((a) => math.asin(_jsToNumber(a.firstOrNull))),
      'acos': ScriptingHostFunction.sync((a) => math.acos(_jsToNumber(a.firstOrNull))),
      'atan': ScriptingHostFunction.sync((a) => math.atan(_jsToNumber(a.firstOrNull))),
      'atan2': ScriptingHostFunction.sync(
        (a) => math.atan2(_jsToNumber(a.firstOrNull), _jsToNumber(a.length > 1 ? a[1] : null)),
      ),
      'sinh': ScriptingHostFunction.sync((a) {
        final x = _jsToNumber(a.firstOrNull).toDouble();
        if (x.isNaN || x == 0) return x;
        return (math.exp(x) - math.exp(-x)) / 2.0;
      }),
      'cosh': ScriptingHostFunction.sync((a) {
        final x = _jsToNumber(a.firstOrNull).toDouble();
        return (math.exp(x) + math.exp(-x)) / 2.0;
      }),
      'tanh': ScriptingHostFunction.sync((a) {
        final x = _jsToNumber(a.firstOrNull).toDouble();
        if (x.isNaN || x == 0) return x;
        if (x >= 20.0) return 1.0;
        if (x <= -20.0) return -1.0;
        final ep = math.exp(x);
        final em = math.exp(-x);
        return (ep - em) / (ep + em);
      }),
      'asinh': ScriptingHostFunction.sync((a) {
        final x = _jsToNumber(a.firstOrNull).toDouble();
        if (x.isNaN || x == 0.0 || x.isInfinite) return x;
        final absX = x.abs();
        if (absX < 1e-8) return x;
        final mag = absX >= 1e150
            ? (math.log(absX) + math.ln2)
            : math.log(absX + math.sqrt(absX * absX + 1.0));
        return x.isNegative ? -mag : mag;
      }),
      'acosh': ScriptingHostFunction.sync(
        (a) => _jsMathAcosh(_jsToNumber(a.firstOrNull).toDouble()),
      ),
      'atanh': ScriptingHostFunction.sync(
        (a) => _jsMathAtanh(_jsToNumber(a.firstOrNull).toDouble()),
      ),
      'exp': ScriptingHostFunction.sync((a) => math.exp(_jsToNumber(a.firstOrNull))),
      'expm1': ScriptingHostFunction.sync(
        (a) => _jsMathExpm1(_jsToNumber(a.firstOrNull).toDouble()),
      ),
      'log': ScriptingHostFunction.sync((a) => math.log(_jsToNumber(a.firstOrNull))),
      'log1p': ScriptingHostFunction.sync(
        (a) => _jsMathLog1p(_jsToNumber(a.firstOrNull).toDouble()),
      ),
      'log10': ScriptingHostFunction.sync((a) => math.log(_jsToNumber(a.firstOrNull)) / math.ln10),
      'log2': ScriptingHostFunction.sync((a) => math.log(_jsToNumber(a.firstOrNull)) / math.ln2),
      'imul': ScriptingHostFunction.sync((a) {
        final x = _toInt32(_jsToNumber(a.firstOrNull));
        final y = _toInt32(_jsToNumber(a.length > 1 ? a[1] : null));
        final prod = ((x & 0xFFFF) * y + ((((x >>> 16) & 0xFFFF) * y) << 16)) & 0xFFFFFFFF;
        return prod >= 0x80000000 ? prod - 0x100000000 : prod;
      }),
      'clz32': ScriptingHostFunction.sync((a) {
        var v = _toInt32(_jsToNumber(a.firstOrNull)) & 0xFFFFFFFF;
        if (v == 0) return 32;
        var count = 0;
        for (var bit = 31; bit >= 0; bit--) {
          if ((v & (1 << bit)) != 0) break;
          count++;
        }
        return count;
      }),
      'fround': ScriptingHostFunction.sync((a) {
        final bd = ByteData(4)..setFloat32(0, _jsToNumber(a.firstOrNull).toDouble(), Endian.host);
        return bd.getFloat32(0, Endian.host);
      }),
      'hypot': ScriptingHostFunction.sync((a) {
        if (a.isEmpty) return 0.0;
        final coerced = <double>[
          for (final v in a) _jsToNumber(v).toDouble(),
        ];
        for (final n in coerced) {
          if (n.isInfinite) return double.infinity;
        }
        var maxAbs = 0.0;
        for (final n in coerced) {
          if (n.isNaN) return double.nan;
          final absN = n.abs();
          if (absN > maxAbs) maxAbs = absN;
        }
        if (maxAbs == 0.0) return 0.0;
        var sum = 0.0;
        for (final n in coerced) {
          final scaled = n / maxAbs;
          sum += scaled * scaled;
        }
        return maxAbs * math.sqrt(sum);
      }),
      'random': ScriptingHostFunction.sync((_) => math.Random().nextDouble()),
      'sign': ScriptingHostFunction.sync((a) => _jsToNumber(a.firstOrNull).sign),
    });

    env.define('Object', <String, Object?>{
      'keys': ScriptingHostFunction.sync((a) => a.isNotEmpty ? _enumerableKeysOf(a.first) : <Object?>[]),
      'values': ScriptingHostFunction.sync((a) {
        if (a.isEmpty || a.first == null) return <Object?>[];
        final target = a.first!;
        return [for (final k in _enumerableKeysOf(target)) _getProperty(target, k)];
      }),
      'entries': ScriptingHostFunction.sync((a) {
        if (a.isEmpty || a.first == null) return <Object?>[];
        final target = a.first!;
        return [for (final k in _enumerableKeysOf(target)) <Object?>[k, _getProperty(target, k)]];
      }),
      'assign': ScriptingHostFunction.sync((a) {
        if (a.isEmpty || a.first == null) {
          _throwJsTypeError('Cannot convert undefined or null to object');
        }
        final target = a.first!;
        for (var i = 1; i < a.length; i++) {
          final src = a[i];
          if (src is Map || src is _ScProxy || src is List) {
            for (final k in _enumerableKeysOf(src)) {
              _setProperty(target, k, _getProperty(src!, k));
            }
          } else if (src is String) {
            for (var idx = 0; idx < src.length; idx++) {
              _setProperty(target, idx.toString(), src[idx]);
            }
          }
        }
        return target;
      }),
      'fromEntries': ScriptingHostFunction.sync((a) {
        final src = a.firstOrNull;
        final iterable = _extractIterable(src) ?? (src is String ? _iterateStringCodePoints(src) : null);
        if (iterable == null) {
          _throwJsTypeError('Object.fromEntries requires an iterable argument');
        }
        final out = <String, Object?>{};
        for (final entry in iterable) {
          if (entry == null || entry is num || entry is bool || entry is String) {
            _throwJsTypeError('Iterator value is not an entry object');
          }
          final Object? rawKey;
          final Object? rawVal;
          if (entry is List) {
            rawKey = entry.isNotEmpty ? entry[0] : null;
            rawVal = entry.length > 1 ? entry[1] : null;
          } else {
            rawKey = _getProperty(entry, '0');
            rawVal = _getProperty(entry, '1');
          }
          final key = rawKey == null ? 'undefined' : _toJsString(rawKey);
          out[key] = rawVal;
        }
        return out;
      }),
      'hasOwn': ScriptingHostFunction.sync((a) {
        if (a.length < 2 || a.first == null) return false;
        return _hasOwnKey(a.first!, a[1]?.toString() ?? '');
      }),
      'is': ScriptingHostFunction.sync((a) {
        final x = a.isNotEmpty ? a[0] : null;
        final y = a.length > 1 ? a[1] : null;
        if (x is num && y is num) {
          if (x.isNaN && y.isNaN) return true;
          if (x == 0 && y == 0) return x.isNegative == y.isNegative;
          return x == y;
        }
        return _strictEq(x, y);
      }),
      'groupBy': ScriptingHostFunction.sync((a) {
        final src = a.isNotEmpty ? a[0] : null;
        final items = _extractIterable(src) ?? (src is String ? _iterateStringCodePoints(src) : null);
        if (items == null) {
          throw _JsThrown(<String, Object?>{
            '__gb_error__': true,
            'name': 'TypeError',
            'message': 'Object.groupBy requires an iterable first argument',
          });
        }
        final cb = a.length > 1 ? _asCallable(a[1]) : null;
        if (cb == null) {
          throw _JsThrown(<String, Object?>{
            '__gb_error__': true,
            'name': 'TypeError',
            'message': 'Object.groupBy callback must be a function',
          });
        }
        final out = <String, Object?>{};
        for (var i = 0; i < items.length; i++) {
          final item = items[i];
          final rawKey = cb.callSync([item, i]);
          final key = rawKey == null ? 'undefined' : _toJsString(rawKey);
          (out.putIfAbsent(key, () => <Object?>[]) as List<Object?>).add(item);
        }
        return out;
      }),
      'getOwnPropertyNames': ScriptingHostFunction.sync(
        (a) => a.isNotEmpty ? _ownKeysOf(a.first) : <Object?>[],
      ),
      'getOwnPropertyDescriptor': ScriptingHostFunction.sync((a) {
        if (a.length < 2) return null;
        return _getOwnPropertyDescriptorImpl(a[0], a[1]);
      }),
      'getPrototypeOf': ScriptingHostFunction.sync((_) => <String, Object?>{}),
      'setPrototypeOf': ScriptingHostFunction.sync((a) => a.firstOrNull),
      'prototype': <String, Object?>{
        'hasOwnProperty': ScriptingHostFunction.withThis((thisObj, a) {
          final key = a.isNotEmpty ? (a[0]?.toString() ?? '') : '';
          return thisObj != null && _hasOwnKey(thisObj, key);
        }),
        'propertyIsEnumerable': ScriptingHostFunction.withThis((thisObj, a) {
          final key = a.isNotEmpty ? (a[0]?.toString() ?? '') : '';
          if (thisObj is Map) {
            return _hasOwnKey(thisObj, key) && _isEnumerableKey(thisObj, key);
          }
          return false;
        }),
        'toString': ScriptingHostFunction.withThis((thisObj, _) {
          if (thisObj == null) return '[object Null]';
          if (thisObj is _ScTypedArray) return '[object ${thisObj.kind.typeName}]';
          if (thisObj is List) return '[object Array]';
          if (thisObj is String) return '[object String]';
          if (thisObj is num) return '[object Number]';
          if (thisObj is BigInt) return '[object BigInt]';
          if (thisObj is bool) return '[object Boolean]';
          if (thisObj is ScriptingCallable) return '[object Function]';
          if (thisObj is _ScRegExp || thisObj is RegExp) return '[object RegExp]';
          if (thisObj is _ScProxy) return '[object Object]';
          if (thisObj is Map) {
            if (thisObj.containsKey('__gb_date__')) return '[object Date]';
            if (thisObj.containsKey('__gb_map__')) return '[object Map]';
            if (thisObj.containsKey('__gb_set__')) return '[object Set]';
            if (thisObj.containsKey('__gb_weakmap__')) return '[object WeakMap]';
            if (thisObj.containsKey('__gb_weakset__')) return '[object WeakSet]';
            if (thisObj.containsKey('__gb_arraybuffer__') ||
                thisObj.containsKey('__gb_array_buffer__')) {
              return '[object ArrayBuffer]';
            }
            if (thisObj.containsKey('__gb_data_view__')) return '[object DataView]';
            if (thisObj.containsKey('__gb_uint8_clamped__')) return '[object Uint8ClampedArray]';
            if (thisObj.containsKey('__gb_uint8__')) return '[object Uint8Array]';
            if (thisObj['__gb_stream__'] is String) {
              return '[object ${thisObj['__gb_stream__']}]';
            }
            if (thisObj['__gb_stream_reader__'] is String) {
              return '[object ${thisObj['__gb_stream_reader__']}]';
            }
            if (thisObj['__gb_stream_writer__'] is String) {
              return '[object ${thisObj['__gb_stream_writer__']}]';
            }
            if (thisObj['__gb_stream_controller__'] is String) {
              return '[object ${thisObj['__gb_stream_controller__']}]';
            }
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
        if (a.length >= 3) {
          _definePropertyImpl(a[0], a[1], a[2]);
        }
        return a.firstOrNull;
      }),
      'defineProperties': ScriptingHostFunction.sync((a) {
        if (a.length >= 2 && a[1] is Map) {
          final target = a[0];
          final props = a[1] as Map;
          for (final k in _enumerableKeysOf(props)) {
            _definePropertyImpl(target, k, props[k]);
          }
        }
        return a.firstOrNull;
      }),
    });

    env.define('Array', <String, Object?>{
      '__gb_builtin_type__': 'Array',
      'isArray': ScriptingHostFunction.sync((a) => a.isNotEmpty && a.first is List && a.first is! _ScTypedArray),
      'of': ScriptingHostFunction.sync((a) => List<Object?>.from(a)),
      'from': ScriptingHostFunction.sync((a) {
        _tickStep();
        if (a.isEmpty || a.first == null) {
          _throwJsTypeError('Cannot convert undefined or null to object');
        }
        final src = a.first!;
        ScriptingCallable? mapper;
        if (a.length > 1 && a[1] != null) {
          mapper = _asCallable(a[1]);
          if (mapper == null) {
            _throwJsTypeError('${_toJsString(a[1])} is not a function');
          }
        }
        final thisArg = a.length > 2 ? a[2] : null;
        List<Object?> list;
        final extracted = _extractIterable(src);
        if (extracted != null) {
          if (extracted.length > _maxArrayLength) {
            _throwJsRangeError('Array.from: maximum array length exceeded');
          }
          _consumeSteps(extracted.length >> 4);
          list = List<Object?>.from(extracted);
        } else if (src is String) {
          list = _iterateStringCodePoints(src, methodName: 'Array.from');
        } else if (src is Map || src is _ScProxy || src is ScriptingCallable) {
          final rawLength = _getProperty(src, 'length');
          final len = _toSafeInt(rawLength, fallback: 0, min: 0, max: 10000);
          list = <Object?>[
            for (var i = 0; i < len; i++)
              () {
                _tickStep();
                return _getProperty(src, '$i');
              }(),
          ];
        } else {
          list = <Object?>[];
        }
        if (mapper != null) {
          return <Object?>[
            for (var i = 0; i < list.length; i++)
              () {
                _tickStep();
                return mapper!.callSync(<Object?>[list[i], i], thisObj: thisArg);
              }(),
          ];
        }
        return list;
      }),
    });

    env.define('Date', <String, Object?>{
      '__gb_builtin_type__': 'Date',
      'now': ScriptingHostFunction.sync((_) => DateTime.now().millisecondsSinceEpoch),
      'parse': ScriptingHostFunction.sync((a) {
        if (a.isEmpty) return double.nan;
        final dt = _parseJsDateString(a.first?.toString() ?? '');
        return dt == null ? double.nan : dt.millisecondsSinceEpoch;
      }),
      'UTC': ScriptingHostFunction.sync((args) {
        if (args.isEmpty) return double.nan;
        final y = _toSafeDateInt(args[0]);
        final m = args.length > 1 ? _toSafeDateInt(args[1]) : 0;
        final d = args.length > 2 ? _toSafeDateInt(args[2]) : 1;
        final h = args.length > 3 ? _toSafeDateInt(args[3]) : 0;
        final min = args.length > 4 ? _toSafeDateInt(args[4]) : 0;
        final s = args.length > 5 ? _toSafeDateInt(args[5]) : 0;
        final ms = args.length > 6 ? _toSafeDateInt(args[6]) : 0;
        if (y == null ||
            m == null ||
            d == null ||
            h == null ||
            min == null ||
            s == null ||
            ms == null) {
          return double.nan;
        }
        final fullYear = (y >= 0 && y <= 99) ? 1900 + y : y;
        final dt = _tryBuildJsDateTime(
          year: fullYear,
          month0: m,
          day: d,
          hour: h,
          minute: min,
          second: s,
          millisecond: ms,
          isUtc: true,
        );
        return dt == null ? double.nan : dt.millisecondsSinceEpoch;
      }),
      '__call__': ScriptingHostFunction.sync((_) => _formatDateToString(DateTime.now())),
      '__ctor__': ScriptingHostFunction.sync((args) {
        DateTime? dt;
        if (args.isEmpty) {
          dt = DateTime.now();
        } else if (args.length >= 2) {
          final y = _toSafeDateInt(args[0]);
          final m = _toSafeDateInt(args[1]);
          final d = args.length > 2 ? _toSafeDateInt(args[2]) : 1;
          final h = args.length > 3 ? _toSafeDateInt(args[3]) : 0;
          final min = args.length > 4 ? _toSafeDateInt(args[4]) : 0;
          final s = args.length > 5 ? _toSafeDateInt(args[5]) : 0;
          final ms = args.length > 6 ? _toSafeDateInt(args[6]) : 0;
          if (y == null ||
              m == null ||
              d == null ||
              h == null ||
              min == null ||
              s == null ||
              ms == null) {
            dt = null;
          } else {
            final fullYear = (y >= 0 && y <= 99) ? 1900 + y : y;
            dt = _tryBuildJsDateTime(
              year: fullYear,
              month0: m,
              day: d,
              hour: h,
              minute: min,
              second: s,
              millisecond: ms,
              isUtc: false,
            );
          }
        } else {
          final first = args.first;
          if (first is Map && first.containsKey('__gb_date__')) {
            final rawDt = first['__gb_date__'];
            dt = rawDt is DateTime
                ? _tryFromJsMilliseconds(rawDt.millisecondsSinceEpoch)
                : null;
          } else if (first is String) {
            dt = _parseJsDateString(first);
          } else {
            final ms = _toSafeDateInt(first);
            dt = ms == null ? null : _tryFromJsMilliseconds(ms);
          }
        }
        return _wrapDate(dt);
      }),
    });

    Future<Object?> toPromiseFuture(Object? item) {
      if (item is ScriptingPromise) return item.future;
      if (item is Future<Object?>) return item;
      if (item is Future) return item.then<Object?>((v) => v);
      return Future<Object?>.value(item);
    }

    Map<String, Object?> makeAggregateError(
      List<Object?> errors, [
      String message = 'All promises were rejected',
    ]) =>
        <String, Object?>{
          '__gb_error__': true,
          '__gb_aggregate_error__': true,
          'name': 'AggregateError',
          'message': message,
          'errors': errors,
        };

    ScriptingPromise makeTypeErrorPromise(String message) => ScriptingPromise(
          Future<Object?>.error(
            _JsThrown(<String, Object?>{
              '__gb_error__': true,
              'name': 'TypeError',
              'message': message,
            }),
          ),
        );

    List<Object?>? extractPromiseIterable(Object? raw, String methodName) {
      _tickStep();
      if (raw == null) return null;
      void checkLimit(int len) {
        if (len > _maxPromiseCombinatorItems) {
          _throwJsRangeError(
            '$methodName: maximum iterable length exceeded ($_maxPromiseCombinatorItems)',
          );
        }
      }

      if (raw is String) {
        if (raw.length > _maxPromiseCombinatorItems * 2) {
          _throwJsRangeError(
            '$methodName: maximum iterable length exceeded ($_maxPromiseCombinatorItems)',
          );
        }
        final out = <Object?>[];
        var i = 0;
        while (i < raw.length) {
          if ((out.length & 0x3F) == 0) _tickStep();
          if (out.length >= _maxPromiseCombinatorItems) {
            _throwJsRangeError(
              '$methodName: maximum iterable length exceeded ($_maxPromiseCombinatorItems)',
            );
          }
          final cu = raw.codeUnitAt(i);
          if (cu >= 0xD800 && cu <= 0xDBFF && i + 1 < raw.length) {
            final next = raw.codeUnitAt(i + 1);
            if (next >= 0xDC00 && next <= 0xDFFF) {
              out.add(raw.substring(i, i + 2));
              i += 2;
              continue;
            }
          }
          out.add(raw[i]);
          i++;
        }
        return out;
      }
      if (raw is List) {
        checkLimit(raw.length);
        return raw.cast<Object?>();
      }
      if (raw is Map) {
        if (raw['__gb_map__'] is Map<Object?, Object?>) {
          final m = raw['__gb_map__'] as Map<Object?, Object?>;
          checkLimit(m.length);
          _consumeSteps(m.length >> 4);
          return [for (final e in m.entries) <Object?>[_denormalizeMapKey(e.key), e.value]];
        }
        if (raw['__gb_set__'] is Set<Object?>) {
          final s = raw['__gb_set__'] as Set<Object?>;
          checkLimit(s.length);
          _consumeSteps(s.length >> 4);
          return [for (final k in s) _denormalizeMapKey(k)];
        }
        if (raw['__gb_uint8__'] is List<int>) {
          final bytes = raw['__gb_uint8__'] as List<int>;
          checkLimit(bytes.length);
          _consumeSteps(bytes.length >> 4);
          return List<Object?>.from(bytes);
        }
        if (raw['__gb_usp__'] is List<List<String>>) {
          final pairs = raw['__gb_usp__'] as List<List<String>>;
          checkLimit(pairs.length);
          _consumeSteps(pairs.length >> 4);
          return [for (final pair in pairs) <Object?>[pair[0], pair[1]]];
        }
        if (raw['__gb_headers__'] is Map<String, String>) {
          final h = raw['__gb_headers__'] as Map<String, String>;
          checkLimit(h.length);
          _consumeSteps(h.length >> 4);
          return [for (final e in h.entries) <Object?>[e.key, e.value]];
        }
        if (raw['__gb_formdata__'] is List<List<Object?>>) {
          final f = raw['__gb_formdata__'] as List<List<Object?>>;
          checkLimit(f.length);
          _consumeSteps(f.length >> 4);
          return [for (final pair in f) <Object?>[pair[0], pair[1]]];
        }
        final iterMethod = raw['Symbol(Symbol.iterator)'];
        if (iterMethod is ScriptingCallable) {
          final iterator = iterMethod.callSync(const [], thisObj: raw);
          if (iterator is Map && iterator['next'] is ScriptingCallable) {
            final nextFn = iterator['next'] as ScriptingCallable;
            final out = <Object?>[];
            while (true) {
              _tickStep();
              final step = nextFn.callSync(const [], thisObj: iterator);
              if (step is! Map || _isTruthy(step['done'])) break;
              if (out.length >= _maxPromiseCombinatorItems) {
                _throwJsRangeError(
                  '$methodName: maximum iterable length exceeded ($_maxPromiseCombinatorItems)',
                );
              }
              out.add(step['value']);
            }
            return out;
          }
        }
      }
      return null;
    }

    env.define('Promise', <String, Object?>{
      '__ctor__': ScriptingHostFunction.sync((args) {
        final executor = _asCallable(args.firstOrNull);
        if (executor == null) {
          _throwJsTypeError('Promise resolver is not a function');
        }
        final completer = Completer<Object?>();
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
            completer.completeError(_JsThrown(rArgs.isEmpty ? null : rArgs.first));
          }
          return null;
        });
        try {
          executor.callSync([resolveFn, rejectFn]);
        } catch (err) {
          if (err is _ScriptingResourceLimitError) rethrow;
          if (!completer.isCompleted) completer.completeError(err);
        }
        return ScriptingPromise(completer.future);
      }),
      'resolve': ScriptingHostFunction.sync((a) {
        final val = a.firstOrNull;
        if (val is ScriptingPromise) return val;
        if (val is Future<Object?>) return ScriptingPromise(val);
        if (val is Future) return ScriptingPromise(val.then<Object?>((v) => v));
        return ScriptingPromise(Future<Object?>.value(val));
      }),
      'reject': ScriptingHostFunction.sync(
        (a) => ScriptingPromise(Future<Object?>.error(_JsThrown(a.isEmpty ? null : a.first))),
      ),
      'try': ScriptingHostFunction.sync((a) {
        final cb = _asCallable(a.firstOrNull);
        if (cb == null) {
          return makeTypeErrorPromise('Promise.try callback is not a function');
        }
        final callArgs = a.length > 1 ? a.sublist(1) : const <Object?>[];
        try {
          final result = cb.callSync(callArgs);
          if (result is ScriptingPromise) return ScriptingPromise(result.future);
          if (result is Future<Object?>) return ScriptingPromise(result);
          if (result is Future) return ScriptingPromise(result.then<Object?>((v) => v));
          return ScriptingPromise(Future<Object?>.value(result));
        } catch (err) {
          if (err is _ScriptingResourceLimitError) rethrow;
          return ScriptingPromise(Future<Object?>.error(err));
        }
      }),
      'withResolvers': ScriptingHostFunction.sync((_) {
        final completer = Completer<Object?>();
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
            completer.completeError(_JsThrown(rArgs.isEmpty ? null : rArgs.first));
          }
          return null;
        });
        return <String, Object?>{
          'promise': ScriptingPromise(completer.future),
          'resolve': resolveFn,
          'reject': rejectFn,
        };
      }),
      'all': ScriptingHostFunction.sync((a) {
        final List<Object?>? list;
        try {
          list = extractPromiseIterable(a.firstOrNull, 'Promise.all');
        } catch (err) {
          if (err is _ScriptingResourceLimitError) rethrow;
          return ScriptingPromise(Future<Object?>.error(err));
        }
        if (list == null) {
          return makeTypeErrorPromise('Promise.all requires an iterable argument');
        }
        if (list.isEmpty) {
          return ScriptingPromise(Future<Object?>.value(<Object?>[]));
        }
        final completer = Completer<Object?>();
        final results = List<Object?>.filled(list.length, null);
        var remaining = list.length;
        for (var i = 0; i < list.length; i++) {
          _tickStep();
          final idx = i;
          toPromiseFuture(list[idx]).then(
            (val) {
              if (_disposed) return;
              results[idx] = val;
              remaining--;
              if (remaining == 0 && !completer.isCompleted) {
                completer.complete(results);
              }
            },
            onError: (Object err, StackTrace st) {
              if (_disposed) return;
              if (!completer.isCompleted) {
                completer.completeError(err, st);
              }
            },
          );
        }
        return ScriptingPromise(completer.future);
      }),
      'allSettled': ScriptingHostFunction.sync((a) {
        final List<Object?>? list;
        try {
          list = extractPromiseIterable(a.firstOrNull, 'Promise.allSettled');
        } catch (err) {
          if (err is _ScriptingResourceLimitError) rethrow;
          return ScriptingPromise(Future<Object?>.error(err));
        }
        if (list == null) {
          return makeTypeErrorPromise('Promise.allSettled requires an iterable argument');
        }
        if (list.isEmpty) {
          return ScriptingPromise(Future<Object?>.value(<Object?>[]));
        }
        final completer = Completer<Object?>();
        final results = List<Object?>.filled(list.length, null);
        var remaining = list.length;
        for (var i = 0; i < list.length; i++) {
          _tickStep();
          final idx = i;
          toPromiseFuture(list[idx]).then(
            (val) {
              if (_disposed) return;
              results[idx] = <String, Object?>{'status': 'fulfilled', 'value': val};
              remaining--;
              if (remaining == 0 && !completer.isCompleted) {
                completer.complete(results);
              }
            },
            onError: (Object err, StackTrace st) {
              if (_disposed) return;
              if (err is _ScriptingResourceLimitError) {
                if (!completer.isCompleted) completer.completeError(err, st);
                return;
              }
              final reason = _unwrapJsError(err);
              results[idx] = <String, Object?>{'status': 'rejected', 'reason': reason};
              remaining--;
              if (remaining == 0 && !completer.isCompleted) {
                completer.complete(results);
              }
            },
          );
        }
        return ScriptingPromise(completer.future);
      }),
      'race': ScriptingHostFunction.sync((a) {
        final List<Object?>? list;
        try {
          list = extractPromiseIterable(a.firstOrNull, 'Promise.race');
        } catch (err) {
          if (err is _ScriptingResourceLimitError) rethrow;
          return ScriptingPromise(Future<Object?>.error(err));
        }
        if (list == null) {
          return makeTypeErrorPromise('Promise.race requires an iterable argument');
        }
        if (list.isEmpty) {
          return ScriptingPromise(Completer<Object?>().future);
        }
        final completer = Completer<Object?>();
        for (final item in list) {
          _tickStep();
          toPromiseFuture(item).then(
            (val) {
              if (_disposed) return;
              if (!completer.isCompleted) completer.complete(val);
            },
            onError: (Object err, StackTrace st) {
              if (_disposed) return;
              if (!completer.isCompleted) completer.completeError(err, st);
            },
          );
        }
        return ScriptingPromise(completer.future);
      }),
      'any': ScriptingHostFunction.sync((a) {
        final List<Object?>? list;
        try {
          list = extractPromiseIterable(a.firstOrNull, 'Promise.any');
        } catch (err) {
          if (err is _ScriptingResourceLimitError) rethrow;
          return ScriptingPromise(Future<Object?>.error(err));
        }
        if (list == null) {
          return makeTypeErrorPromise('Promise.any requires an iterable argument');
        }
        if (list.isEmpty) {
          return ScriptingPromise(
            Future<Object?>.error(_JsThrown(makeAggregateError(<Object?>[]))),
          );
        }
        final completer = Completer<Object?>();
        final errors = List<Object?>.filled(list.length, null);
        var remaining = list.length;
        for (var i = 0; i < list.length; i++) {
          _tickStep();
          final idx = i;
          toPromiseFuture(list[idx]).then(
            (val) {
              if (_disposed) return;
              if (!completer.isCompleted) {
                completer.complete(val);
              }
            },
            onError: (Object err, StackTrace st) {
              if (_disposed) return;
              if (err is _ScriptingResourceLimitError) {
                if (!completer.isCompleted) completer.completeError(err, st);
                return;
              }
              errors[idx] = _unwrapJsError(err);
              remaining--;
              if (remaining == 0 && !completer.isCompleted) {
                completer.completeError(_JsThrown(makeAggregateError(errors)));
              }
            },
          );
        }
        return ScriptingPromise(completer.future);
      }),
    });

    env.define('Number', <String, Object?>{
      '__call__': ScriptingHostFunction.sync((a) => a.isEmpty ? 0 : _jsToNumber(a.first)),
      '__ctor__': ScriptingHostFunction.sync((a) => a.isEmpty ? 0 : _jsToNumber(a.first)),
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
      '__call__': ScriptingHostFunction.sync((a) => _toJsString(a.firstOrNull, onStep: _tickStep)),
      '__ctor__': ScriptingHostFunction.sync((a) => _toJsString(a.firstOrNull, onStep: _tickStep)),
      'fromCharCode': ScriptingHostFunction.sync(
        (a) => String.fromCharCodes([for (final c in a) _toUint32(_jsToNumber(c)) & 0xFFFF]),
      ),
      'fromCodePoint': ScriptingHostFunction.sync((a) {
        final codePoints = <int>[];
        for (final c in a) {
          final n = _jsToNumber(c);
          if (!n.isFinite || n != n.truncateToDouble() || n < 0 || n > 0x10FFFF) {
            throw _JsThrown(<String, Object?>{
              '__gb_error__': true,
              'name': 'RangeError',
              'message': 'Invalid code point $n',
            });
          }
          codePoints.add(n.toInt());
        }
        return String.fromCharCodes(codePoints);
      }),
      'raw': ScriptingHostFunction.sync((a) {
        if (a.isEmpty || a[0] == null) {
          _throwJsTypeError('Cannot convert undefined or null to object');
        }
        final first = a[0]!;
        final List<Object?> rawList;
        if (first is List) {
          rawList = first;
        } else if (first is Map || first is _ScProxy) {
          final rawProp = _getProperty(first, 'raw');
          if (rawProp == null) {
            _throwJsTypeError('Cannot convert undefined or null to object');
          } else if (rawProp is List) {
            rawList = rawProp;
          } else if (rawProp is String) {
            rawList = rawProp.split('');
          } else if (rawProp is Map || rawProp is _ScProxy) {
            final rawLen = _toSafeInt(_getProperty(rawProp, 'length'), fallback: 0, min: 0, max: 10000);
            rawList = <Object?>[
              for (var i = 0; i < rawLen; i++) _getProperty(rawProp, '$i'),
            ];
          } else {
            _throwJsTypeError('String.raw requires an array-like raw property');
          }
        } else {
          _throwJsTypeError('String.raw requires an object template argument');
        }
        final sb = StringBuffer();
        for (var i = 0; i < rawList.length; i++) {
          sb.write(_toJsString(rawList[i]));
          if (i + 1 < rawList.length && i + 1 < a.length) {
            sb.write(_toJsString(a[i + 1]));
          }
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
      final v = _jsToNumber(a.firstOrNull);
      return v is double && v.isNaN;
    }));
    env.define('isFinite', ScriptingHostFunction.sync((a) => _jsToNumber(a.firstOrNull).isFinite));
    env.define('encodeURIComponent', ScriptingHostFunction.sync((a) {
      final input = a.isEmpty || a[0] == null ? 'undefined' : _toJsString(a[0]);
      return _jsEncodeUri(input, preserveReserved: false, consumeSteps: _consumeSteps);
    }));
    env.define('decodeURIComponent', ScriptingHostFunction.sync((a) {
      final input = a.isEmpty || a[0] == null ? 'undefined' : _toJsString(a[0]);
      return _jsDecodeUri(input, preserveReserved: false, consumeSteps: _consumeSteps);
    }));
    env.define('encodeURI', ScriptingHostFunction.sync((a) {
      final input = a.isEmpty || a[0] == null ? 'undefined' : _toJsString(a[0]);
      return _jsEncodeUri(input, preserveReserved: true, consumeSteps: _consumeSteps);
    }));
    env.define('decodeURI', ScriptingHostFunction.sync((a) {
      final input = a.isEmpty || a[0] == null ? 'undefined' : _toJsString(a[0]);
      return _jsDecodeUri(input, preserveReserved: true, consumeSteps: _consumeSteps);
    }));
    env.define('btoa', ScriptingHostFunction.sync((a) {
      final input = a.firstOrNull?.toString() ?? '';
      _consumeSteps(1);
      final encodedLen = ((input.length + 2) ~/ 3) * 4;
      if (encodedLen > _maxStringLength) {
        _throwJsRangeError('btoa: maximum string length exceeded');
      }
      final bytes = List<int>.filled(input.length, 0);
      for (var i = 0; i < input.length; i++) {
        if ((i & 0x3F) == 0) _consumeSteps(1);
        final cu = input.codeUnitAt(i);
        if (cu > 0xFF) {
          throw _JsThrown(<String, Object?>{
            '__gb_error__': true,
            'name': 'InvalidCharacterError',
            'message': 'The string to be encoded contains characters outside of the Latin1 range.',
          });
        }
        bytes[i] = cu;
      }
      final out = base64Encode(bytes);
      if (out.length > _maxStringLength) {
        _throwJsRangeError('btoa: maximum string length exceeded');
      }
      return out;
    }));
    env.define('atob', ScriptingHostFunction.sync((a) {
      final raw = a.firstOrNull?.toString() ?? '';
      _consumeSteps(1 + (raw.length >> 6));
      // WHATWG Infra forgiving-base64 decode: strip ASCII whitespace (TAB, LF, FF, CR, SPACE).
      var cleaned = raw.replaceAll(RegExp(r'[\t\n\f\r ]'), '');
      if (cleaned.length % 4 == 0) {
        if (cleaned.endsWith('==')) {
          cleaned = cleaned.substring(0, cleaned.length - 2);
        } else if (cleaned.endsWith('=')) {
          cleaned = cleaned.substring(0, cleaned.length - 1);
        }
      }
      if (cleaned.length % 4 == 1 ||
          !RegExp(r'^[A-Za-z0-9+/]*$').hasMatch(cleaned)) {
        throw _JsThrown(<String, Object?>{
          '__gb_error__': true,
          'name': 'InvalidCharacterError',
          'message': 'The string to be decoded is not correctly encoded.',
        });
      }
      final estimatedDecodedLen = (cleaned.length * 3) ~/ 4;
      if (estimatedDecodedLen > _maxStringLength) {
        _throwJsRangeError('atob: maximum string length exceeded');
      }
      final padded = switch (cleaned.length % 4) {
        2 => '$cleaned==',
        3 => '$cleaned=',
        _ => cleaned,
      };
      try {
        final decodedBytes = base64Decode(padded);
        if (decodedBytes.length > _maxStringLength) {
          _throwJsRangeError('atob: maximum string length exceeded');
        }
        return String.fromCharCodes(decodedBytes);
      } on FormatException {
        throw _JsThrown(<String, Object?>{
          '__gb_error__': true,
          'name': 'InvalidCharacterError',
          'message': 'The string to be decoded is not correctly encoded.',
        });
      }
    }));
    env.define('structuredClone', ScriptingHostFunction.sync((a) => _deepCloneValue(a.firstOrNull)));

    // Standard JS Built-in Constructors: RegExp, Map, Set, URL, URLSearchParams, Uint8Array,
    // TextEncoder, TextDecoder, AbortController, Intl
    env.define('RegExp', <String, Object?>{
      '__gb_builtin_type__': 'RegExp',
      '__call__': ScriptingHostFunction.sync((a) => _createScRegExp(a, isConstructor: false)),
      '__ctor__': ScriptingHostFunction.sync((a) => _createScRegExp(a, isConstructor: true)),
      'escape': ScriptingHostFunction.sync((a) => _regExpEscape(a, consumeSteps: _consumeSteps)),
    });

    env.define('Map', <String, Object?>{
      '__gb_builtin_type__': 'Map',
      '__gb_jsx_tag__': 'Map',
      '__ctor__': ScriptingHostFunction.sync((a) => _createJsMap(a.firstOrNull)),
      'groupBy': ScriptingHostFunction.sync((a) {
        _consumeSteps(1);
        final src = a.isNotEmpty ? a[0] : null;
        final items = _extractIterable(src) ?? (src is String ? _iterateStringCodePoints(src) : null);
        if (items == null) {
          _throwJsTypeError('Map.groupBy requires an iterable first argument');
        }
        final cb = a.length > 1 ? _asCallable(a[1]) : null;
        if (cb == null) {
          _throwJsTypeError('Map.groupBy callback must be a function');
        }
        final out = _createJsMap(null);
        final store = out['__gb_map__'] as Map<Object?, Object?>;
        for (var i = 0; i < items.length; i++) {
          if ((i & 0x1F) == 0) _consumeSteps(1);
          final item = items[i];
          final key = _normalizeMapKey(cb.callSync([item, i]));
          final existing = store[key];
          if (existing == null) {
            if (store.length >= _maxArrayLength) {
              _throwJsRangeError('Map.groupBy: maximum Map size exceeded');
            }
            store[key] = <Object?>[item];
          } else {
            final bucket = existing as List<Object?>;
            if (bucket.length >= _maxArrayLength) {
              _throwJsRangeError('Map.groupBy: maximum array length exceeded');
            }
            bucket.add(item);
          }
        }
        return out;
      }),
    });

    env.define('Set', <String, Object?>{
      '__gb_builtin_type__': 'Set',
      '__ctor__': ScriptingHostFunction.sync((a) => _createJsSet(a.firstOrNull)),
    });

    env.define('WeakMap', <String, Object?>{
      '__gb_builtin_type__': 'WeakMap',
      '__ctor__': ScriptingHostFunction.sync((a) => _createJsWeakMap(a.firstOrNull)),
    });

    env.define('WeakSet', <String, Object?>{
      '__gb_builtin_type__': 'WeakSet',
      '__ctor__': ScriptingHostFunction.sync((a) => _createJsWeakSet(a.firstOrNull)),
    });

    _ScProxy createProxy(List<Object?> a) {
      if (a.length < 2 || !_isJsObject(a[0]) || !_isJsObject(a[1])) {
        _throwJsTypeError('Cannot create proxy with a non-object as target or handler');
      }
      final target = a[0]!;
      final handler = a[1]!;
      if ((target is _ScProxy && target.revoked) ||
          (handler is _ScProxy && handler.revoked)) {
        _throwJsTypeError('Cannot create proxy with a revoked proxy as target or handler');
      }
      final targetDepth = target is _ScProxy ? target.proxyDepth : 0;
      final handlerDepth = handler is _ScProxy ? handler.proxyDepth : 0;
      final depth = (targetDepth > handlerDepth ? targetDepth : handlerDepth) + 1;
      if (depth > _maxProxyDepth) {
        _throwJsRangeError('Maximum proxy nesting depth exceeded ($_maxProxyDepth)');
      }
      return _ScProxy(target, handler, proxyDepth: depth);
    }

    env.define('Proxy', <String, Object?>{
      '__gb_builtin_type__': 'Proxy',
      '__ctor__': ScriptingHostFunction.sync((a) => createProxy(a)),
      'revocable': ScriptingHostFunction.sync((a) {
        final proxy = createProxy(a);
        return <String, Object?>{
          'proxy': proxy,
          'revoke': ScriptingHostFunction.sync((_) {
            proxy.revoked = true;
            return null;
          }),
        };
      }),
    });

    env.define('Reflect', <String, Object?>{
      'get': ScriptingHostFunction.sync((a) {
        if (a.isEmpty || a[0] == null) return null;
        final target = a[0]!;
        final prop = a.length > 1 ? a[1] : null;
        final receiver = a.length > 2 ? a[2] : target;
        return _reflectGet(target, prop, receiver);
      }),
      'set': ScriptingHostFunction.sync((a) {
        if (a.length < 2 || a[0] == null) return false;
        final target = a[0]!;
        final prop = a[1];
        final value = a.length > 2 ? a[2] : null;
        final receiver = a.length > 3 ? a[3] : target;
        return _reflectSet(target, prop, value, receiver);
      }),
      'has': ScriptingHostFunction.sync((a) {
        if (a.length < 2) return false;
        return _hasProperty(a[0], a[1]);
      }),
      'deleteProperty': ScriptingHostFunction.sync((a) {
        if (a.length < 2) return false;
        return _deleteProperty(a[0], a[1]);
      }),
      'ownKeys': ScriptingHostFunction.sync((a) => a.isNotEmpty ? _ownKeysOf(a[0]) : <Object?>[]),
      'apply': ScriptingHostFunction.sync((a) {
        if (a.isEmpty) return null;
        final target = a[0];
        final thisArg = a.length > 1 ? a[1] : null;
        final argList = a.length > 2 ? (_extractIterable(a[2]) ?? const <Object?>[]) : const <Object?>[];
        return _invokeCallableSync(target, argList, thisObj: thisArg);
      }),
      'construct': ScriptingHostFunction.sync((a) {
        if (a.isEmpty) return <String, Object?>{};
        final target = a[0];
        final argList = a.length > 1 ? (_extractIterable(a[1]) ?? const <Object?>[]) : const <Object?>[];
        return _constructTargetSync(target, argList);
      }),
      'defineProperty': ScriptingHostFunction.sync((a) {
        if (a.length < 3) return false;
        return _definePropertyImpl(a[0], a[1], a[2]);
      }),
      'getOwnPropertyDescriptor': ScriptingHostFunction.sync((a) {
        if (a.length < 2) return null;
        return _getOwnPropertyDescriptorImpl(a[0], a[1]);
      }),
      'getPrototypeOf': ScriptingHostFunction.sync((_) => <String, Object?>{}),
      'setPrototypeOf': ScriptingHostFunction.sync((_) => true),
    });

    env.define('URLSearchParams', <String, Object?>{
      '__gb_builtin_type__': 'URLSearchParams',
      '__ctor__': ScriptingHostFunction.sync((a) => _createUrlSearchParams(a.firstOrNull)),
    });

    env.define('URL', <String, Object?>{
      '__gb_builtin_type__': 'URL',
      '__ctor__': ScriptingHostFunction.sync((a) => _createUrlObject(
            a.isNotEmpty && a[0] != null ? _urlArgToString(a[0]) : '',
            a.length > 1 && a[1] != null ? _urlArgToString(a[1]) : null,
          )),
      'canParse': ScriptingHostFunction.sync((a) {
        if (a.isEmpty) return false;
        final raw = a[0] != null ? _urlArgToString(a[0]) : 'undefined';
        final base = a.length > 1 && a[1] != null ? _urlArgToString(a[1]) : null;
        return _tryParseWhatwgUri(raw, base) != null;
      }),
      'parse': ScriptingHostFunction.sync((a) {
        if (a.isEmpty) return null;
        final raw = a[0] != null ? _urlArgToString(a[0]) : 'undefined';
        final base = a.length > 1 && a[1] != null ? _urlArgToString(a[1]) : null;
        final uri = _tryParseWhatwgUri(raw, base);
        if (uri == null) return null;
        return _buildUrlObjectFromUri(uri);
      }),
    });

    env.define('Uint8Array', <String, Object?>{
      '__gb_builtin_type__': 'Uint8Array',
      'BYTES_PER_ELEMENT': 1,
      'from': ScriptingHostFunction.sync(
        (a) => _createUint8ArrayFromStatic(a, clamped: false),
      ),
      'of': ScriptingHostFunction.sync((a) => _createUint8Array(a)),
      '__ctor__': ScriptingHostFunction.sync(
        (a) => _createUint8ArrayFromArgs(a, clamped: false),
      ),
    });

    env.define('TextEncoder', <String, Object?>{
      '__ctor__': ScriptingHostFunction.sync((_) => <String, Object?>{
            'encoding': 'utf-8',
            'encode': ScriptingHostFunction.sync((a) {
              final str = a.firstOrNull?.toString() ?? '';
              _consumeSteps(1);
              if (str.length > _maxBufferLength) {
                _throwJsRangeError('TextEncoder.encode: maximum buffer length exceeded');
              }
              var byteLen = 0;
              var iter = 0;
              for (var i = 0; i < str.length; i++) {
                if ((iter++ & 0x3F) == 0) _consumeSteps(1);
                final cu = str.codeUnitAt(i);
                if (cu <= 0x7F) {
                  byteLen += 1;
                } else if (cu <= 0x7FF) {
                  byteLen += 2;
                } else if (cu >= 0xD800 && cu <= 0xDBFF && i + 1 < str.length) {
                  final next = str.codeUnitAt(i + 1);
                  if (next >= 0xDC00 && next <= 0xDFFF) {
                    byteLen += 4;
                    i++;
                  } else {
                    byteLen += 3;
                  }
                } else {
                  byteLen += 3;
                }
                if (byteLen > _maxBufferLength) {
                  _throwJsRangeError('TextEncoder.encode: maximum buffer length exceeded');
                }
              }
              final encoded = utf8.encode(str);
              if (encoded.length > _maxBufferLength) {
                _throwJsRangeError('TextEncoder.encode: maximum buffer length exceeded');
              }
              return _createUint8Array(encoded);
            }),
            'encodeInto': ScriptingHostFunction.sync((a) {
              _consumeSteps(1);
              final str = a.isNotEmpty && a[0] != null ? _toJsString(a[0]) : '';
              final dest = a.length > 1 ? a[1] : null;
              if (dest is! Map || dest['__gb_uint8__'] is! List<int>) {
                throw _JsThrown(<String, Object?>{
                  '__gb_error__': true,
                  'name': 'TypeError',
                  'message': 'The destination argument must be a Uint8Array.',
                });
              }
              final destBytes = dest['__gb_uint8__'] as List<int>;
              final cap = destBytes.length;
              var read = 0;
              var written = 0;
              var i = 0;
              var iter = 0;
              while (i < str.length) {
                if ((iter++ & 0x3F) == 0) _consumeSteps(1);
                final cu = str.codeUnitAt(i);
                int codePoint;
                int cuCount;
                if (cu >= 0xD800 && cu <= 0xDBFF && i + 1 < str.length) {
                  final next = str.codeUnitAt(i + 1);
                  if (next >= 0xDC00 && next <= 0xDFFF) {
                    codePoint = 0x10000 + ((cu - 0xD800) << 10) + (next - 0xDC00);
                    cuCount = 2;
                  } else {
                    codePoint = 0xFFFD;
                    cuCount = 1;
                  }
                } else if (cu >= 0xD800 && cu <= 0xDFFF) {
                  codePoint = 0xFFFD;
                  cuCount = 1;
                } else {
                  codePoint = cu;
                  cuCount = 1;
                }
                final encoded = utf8.encode(String.fromCharCode(codePoint));
                if (written + encoded.length > cap) break;
                for (final b in encoded) {
                  destBytes[written++] = b;
                }
                read += cuCount;
                i += cuCount;
              }
              return <String, Object?>{'read': read, 'written': written};
            }),
          }),
    });

    env.define('TextDecoder', <String, Object?>{
      '__ctor__': ScriptingHostFunction.sync((ctorArgs) {
        final rawLabel = ctorArgs.isNotEmpty && ctorArgs[0] != null
            ? ctorArgs[0].toString().trim().toLowerCase()
            : 'utf-8';
        final String encoding;
        switch (rawLabel) {
          case '':
          case 'utf-8':
          case 'utf8':
          case 'unicode-1-1-utf-8':
            encoding = 'utf-8';
            break;
          case 'latin1':
          case 'iso-8859-1':
          case 'iso8859-1':
          case 'iso88591':
          case 'iso_8859-1':
          case 'l1':
          case 'windows-1252':
            encoding = 'iso-8859-1';
            break;
          case 'ascii':
          case 'us-ascii':
            encoding = 'ascii';
            break;
          default:
            throw _JsThrown(<String, Object?>{
              '__gb_error__': true,
              'name': 'RangeError',
              'message': 'The encoding label provided (\'$rawLabel\') is invalid.',
            });
        }
        final opts = ctorArgs.length > 1 && ctorArgs[1] is Map
            ? ctorArgs[1] as Map
            : const <String, Object?>{};
        final fatal = _isTruthy(opts['fatal']);
        final ignoreBOM = _isTruthy(opts['ignoreBOM']);

        return <String, Object?>{
          'encoding': encoding,
          'fatal': fatal,
          'ignoreBOM': ignoreBOM,
          'decode': ScriptingHostFunction.sync((a) {
            _consumeSteps(1);
            final raw = a.firstOrNull;
            if (raw == null) return '';
            final bytes = _extractBufferSourceBytes(raw);
            if (bytes == null) return '';
            _consumeSteps(bytes.length >> 6);
            switch (encoding) {
              case 'iso-8859-1':
                if (bytes.length > _maxStringLength) {
                  _throwJsRangeError('TextDecoder.decode: maximum string length exceeded');
                }
                return latin1.decode(bytes);
              case 'ascii':
                if (bytes.length > _maxStringLength) {
                  _throwJsRangeError('TextDecoder.decode: maximum string length exceeded');
                }
                try {
                  return ascii.decode(bytes, allowInvalid: !fatal);
                } on FormatException {
                  throw _JsThrown(<String, Object?>{
                    '__gb_error__': true,
                    'name': 'TypeError',
                    'message': 'The encoded data was not valid for encoding ascii.',
                  });
                }
              case 'utf-8':
              default:
                if (bytes.length > _maxStringLength * 4) {
                  _throwJsRangeError('TextDecoder.decode: maximum string length exceeded');
                }
                final hasBom = bytes.length >= 3 &&
                    bytes[0] == 0xEF &&
                    bytes[1] == 0xBB &&
                    bytes[2] == 0xBF;
                final slice = hasBom ? bytes.sublist(3) : bytes;
                try {
                  final decoded = utf8.decode(slice, allowMalformed: !fatal);
                  final result = (hasBom && ignoreBOM) ? '\uFEFF$decoded' : decoded;
                  if (result.length > _maxStringLength) {
                    _throwJsRangeError('TextDecoder.decode: maximum string length exceeded');
                  }
                  return result;
                } on FormatException {
                  throw _JsThrown(<String, Object?>{
                    '__gb_error__': true,
                    'name': 'TypeError',
                    'message': 'The encoded data was not valid for encoding utf-8.',
                  });
                }
            }
          }),
        };
      }),
    });

    env.define('AbortController', _buildAbortControllerCtor());
    env.define('AbortSignal', _buildAbortSignalNamespace());

    int parseBigIntBitsArg(Object? rawBits) {
      if (rawBits == null) return 0;
      final n = _jsToNumber(rawBits);
      if (n.isNaN) return 0;
      if (n.isInfinite) {
        return n.isNegative ? 0 : _maxBigIntBits;
      }
      final trunc = n.truncateToDouble();
      if (trunc <= 0) return 0;
      if (trunc > _maxBigIntBits) {
        _throwJsRangeError('BigInt bit width exceeds safe maximum ($_maxBigIntBits)');
      }
      return trunc.toInt();
    }

    BigInt toBigIntArg(Object? raw) {
      final prim = (raw is List || raw is Map) ? _toPrimitive(raw, onStep: _tickStep) : raw;
      if (prim == null) return BigInt.zero;
      if (prim is BigInt) return prim;
      if (prim is int) return BigInt.from(prim);
      if (prim is bool) return prim ? BigInt.one : BigInt.zero;
      if (prim is double) {
        if (!prim.isFinite) return BigInt.from(_toSafeInt(prim));
        return BigInt.from(prim.truncateToDouble());
      }
      if (prim is String) {
        return _parseJsBigIntString(prim);
      }
      return BigInt.zero;
    }

    env.define('BigInt', <String, Object?>{
      '__gb_builtin_type__': 'BigInt',
      '__call__': ScriptingHostFunction.sync((a) {
        final raw = a.firstOrNull;
        final v = (raw is List || raw is Map) ? _toPrimitive(raw, onStep: _tickStep) : raw;
        if (v is BigInt) return _compactBigInt(v);
        if (v is int) return v;
        if (v is bool) return v ? 1 : 0;
        if (v is num) {
          if (!v.isFinite) return _toSafeInt(v);
          return _compactBigInt(BigInt.from(v.truncateToDouble()));
        }
        if (v is String) {
          return _compactBigInt(_parseJsBigIntString(v));
        }
        return 0;
      }),
      'asUintN': ScriptingHostFunction.sync((a) {
        final bits = a.isNotEmpty ? parseBigIntBitsArg(a[0]) : 0;
        if (bits == 0) return 0;
        final v = a.length > 1 ? toBigIntArg(a[1]) : BigInt.zero;
        return _compactBigInt(v.toUnsigned(bits));
      }),
      'asIntN': ScriptingHostFunction.sync((a) {
        final bits = a.isNotEmpty ? parseBigIntBitsArg(a[0]) : 0;
        if (bits == 0) return 0;
        final v = a.length > 1 ? toBigIntArg(a[1]) : BigInt.zero;
        return _compactBigInt(v.toSigned(bits));
      }),
    });

    env.define('DataView', <String, Object?>{
      '__gb_builtin_type__': 'DataView',
      '__ctor__': ScriptingHostFunction.sync((args) {
        final rawBuf = args.firstOrNull;
        final ab = _tryExtractArrayBuffer(rawBuf, consumeSteps: _consumeSteps);
        final Uint8List bytes;
        final Map<String, Object?> bufferObj;
        final int baseOffset;
        final int availLength;
        if (ab != null) {
          bytes = ab.bytes;
          bufferObj = ab.bufferObj;
          baseOffset = 0;
          availLength = bytes.length;
        } else if (rawBuf is Map && rawBuf['__gb_uint8__'] is List<int>) {
          final u8Bytes = rawBuf['__gb_uint8__'] as List<int>;
          final backingAb = _tryExtractArrayBuffer(
            rawBuf['buffer'],
            consumeSteps: _consumeSteps,
          );
          if (backingAb != null) {
            bytes = backingAb.bytes;
            bufferObj = backingAb.bufferObj;
            baseOffset = (rawBuf['byteOffset'] as int?) ?? 0;
            availLength = u8Bytes.length;
          } else {
            bytes = u8Bytes is Uint8List ? u8Bytes : Uint8List.fromList(u8Bytes);
            bufferObj = _createArrayBufferObject(bytes, consumeSteps: _consumeSteps);
            baseOffset = 0;
            availLength = bytes.length;
          }
        } else if (rawBuf is List<int>) {
          bytes = rawBuf is Uint8List ? rawBuf : Uint8List.fromList(rawBuf);
          bufferObj = _createArrayBufferObject(bytes, consumeSteps: _consumeSteps);
          baseOffset = 0;
          availLength = bytes.length;
        } else {
          _throwJsTypeError('First argument to DataView constructor must be an ArrayBuffer');
        }
        final relOffset = args.length > 1 && args[1] != null
            ? _toJsIndex(args[1], 'Start offset is outside the bounds of the buffer')
            : 0;
        if (relOffset > availLength) {
          _throwJsRangeError('Start offset $relOffset is outside the bounds of the buffer');
        }
        final int byteLength;
        if (args.length > 2 && args[2] != null) {
          byteLength = _toJsIndex(args[2], 'Invalid DataView length');
          if (byteLength > availLength - relOffset) {
            _throwJsRangeError('Invalid DataView length $byteLength');
          }
        } else {
          byteLength = availLength - relOffset;
        }
        return _createDataViewObject(
          bytes,
          bufferObj,
          baseOffset + relOffset,
          byteLength,
        );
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
      'isView': ScriptingHostFunction.sync((a) {
        final v = a.firstOrNull;
        if (v is _ScTypedArray) return true;
        if (v is! Map) return false;
        if (v.containsKey('__gb_array_buffer__') || v.containsKey('__gb_arraybuffer__')) {
          return false;
        }
        return v.containsKey('__gb_uint8__') || v.containsKey('__gb_data_view__');
      }),
      '__ctor__': ScriptingHostFunction.sync((a) {
        final len = a.isNotEmpty ? _resolveBufferLength(a.first, 'ArrayBuffer') : 0;
        _consumeSteps(1 + (len >> 6));
        return _createArrayBufferObject(Uint8List(len), consumeSteps: _consumeSteps);
      }),
    });
    for (final kind in _ScTypedArrayKind.values) {
      env.define(kind.typeName, <String, Object?>{
        '__gb_builtin_type__': kind.typeName,
        'BYTES_PER_ELEMENT': kind.bytesPerElement,
        'from': ScriptingHostFunction.sync((a) {
          final raw = a.firstOrNull;
          final mapFn = a.length > 1 && a[1] != null ? _asCallable(a[1]) : null;
          if (a.length > 1 && a[1] != null && mapFn == null) {
            _throwJsTypeError('${_toJsString(a[1])} is not a function');
          }
          final thisArg = a.length > 2 ? a[2] : null;
          return _createNumericTypedArray(
            kind,
            raw,
            fromMode: true,
            mapFn: mapFn,
            thisArg: thisArg,
          );
        }),
        'of': ScriptingHostFunction.sync((a) => _createNumericTypedArray(kind, a, fromMode: true)),
        '__ctor__': ScriptingHostFunction.sync(
          (a) => _createNumericTypedArray(
            kind,
            a.firstOrNull,
            byteOffsetArg: a.length > 1 ? a[1] : null,
            lengthArg: a.length > 2 ? a[2] : null,
          ),
        ),
      });
    }
    env.define('Uint8ClampedArray', <String, Object?>{
      '__gb_builtin_type__': 'Uint8ClampedArray',
      'BYTES_PER_ELEMENT': 1,
      'from': ScriptingHostFunction.sync(
        (a) => _createUint8ArrayFromStatic(a, clamped: true),
      ),
      'of': ScriptingHostFunction.sync((a) => _createUint8ClampedArray(a)),
      '__ctor__': ScriptingHostFunction.sync(
        (a) => _createUint8ArrayFromArgs(a, clamped: true),
      ),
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
    env.define('Headers', <String, Object?>{
      '__gb_builtin_type__': 'Headers',
      '__ctor__': ScriptingHostFunction.sync((a) => createJsHeaders(a.firstOrNull)),
    });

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
        final safe = a.isNotEmpty ? _toJsonSafe(a[0], onStep: _tickStep) : null;
        final payload = identical(safe, _jsonOmitSentinel) ? 'null' : jsonEncode(safe);
        final init = a.length > 1 && a[1] is Map
            ? Map<String, Object?>.from(a[1] as Map)
            : <String, Object?>{};
        final headers = createJsHeaders(init['headers']);
        (headers['set'] as ScriptingCallable).callSync(['content-type', 'application/json; charset=utf-8']);
        init['headers'] = headers;
        return _createJsResponse([payload, init]);
      }),
      'error': ScriptingHostFunction.sync((_) => _createJsResponse([
            null,
            const <String, Object?>{
              'status': 0,
              'statusText': '',
              'type': 'error',
            },
          ])),
      'redirect': ScriptingHostFunction.sync((a) {
        final rawUrl = a.isNotEmpty ? a[0] : null;
        final url = rawUrl is Map && rawUrl['__gb_url__'] == true
            ? (rawUrl['href']?.toString() ?? '')
            : (rawUrl?.toString() ?? '');
        if (url.isEmpty || Uri.tryParse(url) == null) {
          throw _JsThrown(const <String, Object?>{
            '__gb_error__': true,
            'name': 'TypeError',
            'message': 'Invalid URL for Response.redirect',
          });
        }
        final int status;
        if (a.length > 1 && a[1] != null) {
          final n = _jsToNumber(a[1]);
          if (n.isNaN || n.isInfinite) {
            throw _JsThrown(const <String, Object?>{
              '__gb_error__': true,
              'name': 'RangeError',
              'message': 'Invalid redirect status code',
            });
          }
          status = n.toInt();
        } else {
          status = 302;
        }
        const allowedRedirectStatuses = <int>{301, 302, 303, 307, 308};
        if (!allowedRedirectStatuses.contains(status)) {
          throw _JsThrown(<String, Object?>{
            '__gb_error__': true,
            'name': 'RangeError',
            'message': 'Invalid redirect status code: $status',
          });
        }
        return _createJsResponse([
          null,
          <String, Object?>{
            'status': status,
            'headers': <String, Object?>{'location': url},
          },
        ]);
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

    // Standard Web Streams API: ReadableStream, WritableStream, TransformStream
    _webStreamCtors().forEach(env.define);
    env.define('CountQueuingStrategy', <String, Object?>{
      '__ctor__': ScriptingHostFunction.sync((a) {
        final init = a.isNotEmpty && a[0] is Map ? a[0] as Map : const <String, Object?>{};
        if (!init.containsKey('highWaterMark')) {
          _throwJsTypeError('CountQueuingStrategy requires highWaterMark');
        }
        final hwm = _jsToNumber(init['highWaterMark']).toDouble();
        return <String, Object?>{
          'highWaterMark': hwm,
          'size': ScriptingHostFunction.sync((_) => 1),
        };
      }),
    });
    env.define('ByteLengthQueuingStrategy', <String, Object?>{
      '__ctor__': ScriptingHostFunction.sync((a) {
        final init = a.isNotEmpty && a[0] is Map ? a[0] as Map : const <String, Object?>{};
        if (!init.containsKey('highWaterMark')) {
          _throwJsTypeError('ByteLengthQueuingStrategy requires highWaterMark');
        }
        final hwm = _jsToNumber(init['highWaterMark']).toDouble();
        return <String, Object?>{
          'highWaterMark': hwm,
          'size': ScriptingHostFunction.sync((sArgs) {
            final chunk = sArgs.firstOrNull;
            if (chunk is _ScTypedArray) return chunk.byteLength;
            if (chunk is Map && chunk['byteLength'] is num) return chunk['byteLength'];
            return 0;
          }),
        };
      }),
    });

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
      final ms = args.length > 1 ? _toSafeInt(args[1], min: 0, max: 3600000) : 0;
      final extra = args.length > 2 ? args.sublist(2) : const <Object?>[];
      final id = _nextTimerId++;
      _timers[id] = Timer(Duration(milliseconds: ms), () {
        _timers.remove(id);
        if (_disposed) return;
        _resetMicrotaskTurnCounter();
        unawaited(invokeCallback(cb, extra));
      });
      return id;
    }));
    env.define('clearTimeout', ScriptingHostFunction.sync((args) {
      final raw = args.firstOrNull;
      final id = raw is Map && raw['__gb_timer_id__'] is int
          ? raw['__gb_timer_id__'] as int
          : _toSafeInt(raw, fallback: -1);
      _timers.remove(id)?.cancel();
      return null;
    }));
    env.define('setInterval', ScriptingHostFunction.sync((args) {
      if (args.isEmpty || args.first is! ScriptingCallable || _disposed) return 0;
      _ensureTimerCapacity();
      final cb = args.first as ScriptingCallable;
      final ms = args.length > 1 ? _toSafeInt(args[1], min: 16, max: 3600000) : 1000;
      final extra = args.length > 2 ? args.sublist(2) : const <Object?>[];
      final id = _nextTimerId++;
      _timers[id] = Timer.periodic(Duration(milliseconds: ms), (_) {
        if (_disposed) return;
        _resetMicrotaskTurnCounter();
        unawaited(invokeCallback(cb, extra));
      });
      return id;
    }));
    env.define('clearInterval', ScriptingHostFunction.sync((args) {
      final raw = args.firstOrNull;
      final id = raw is Map && raw['__gb_timer_id__'] is int
          ? raw['__gb_timer_id__'] as int
          : _toSafeInt(raw, fallback: -1);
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
        if (_disposed) return;
        _resetMicrotaskTurnCounter();
        unawaited(invokeCallback(cb, extra));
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
          : _toSafeInt(raw, fallback: -1);
      _timers.remove(id)?.cancel();
      return null;
    }));
    env.define('queueMicrotask', ScriptingHostFunction.sync((args) {
      if (args.isEmpty || _disposed) return null;
      final cb = _asCallable(args.first);
      if (cb == null) return null;
      _enqueueJsMicrotask(cb, const <Object?>[], 'queueMicrotask');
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
    env.define('AggregateError', <String, Object?>{
      '__gb_builtin_type__': 'AggregateError',
      '__call__': ScriptingHostFunction.sync((a) {
        final errs = _extractIterable(a.firstOrNull) ?? const <Object?>[];
        final msg = a.length > 1 && a[1] != null ? _toJsString(a[1]) : '';
        return makeAggregateError(List<Object?>.from(errs), msg);
      }),
      '__ctor__': ScriptingHostFunction.sync((a) {
        final errs = _extractIterable(a.firstOrNull) ?? const <Object?>[];
        final msg = a.length > 1 && a[1] != null ? _toJsString(a[1]) : '';
        return makeAggregateError(List<Object?>.from(errs), msg);
      }),
    });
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

  static Map<String, Object?> _makeJsTypeError(String message) => <String, Object?>{
        '__gb_error__': true,
        'name': 'TypeError',
        'message': message,
        'toString': ScriptingHostFunction.sync((_) => 'TypeError: $message'),
      };

  static Map<String, Object?> _makeJsRangeError(String message) => <String, Object?>{
        '__gb_error__': true,
        'name': 'RangeError',
        'message': message,
        'toString': ScriptingHostFunction.sync((_) => 'RangeError: $message'),
      };

  static Object _wrapStreamError(Object? reason) {
    if (reason is _ScriptingResourceLimitError) return reason;
    if (reason is _JsThrown) return reason;
    if (reason is ScriptingJsException) return _JsThrown(reason.value);
    return _JsThrown(reason);
  }

  static Object? _unwrapStreamError(Object err) {
    if (err is _JsThrown) return err.value;
    if (err is ScriptingJsException) return err.value;
    return <String, Object?>{
      '__gb_error__': true,
      'name': 'Error',
      'message': err.toString(),
      'toString': ScriptingHostFunction.sync((_) => err.toString()),
    };
  }

  static int _estimateStreamChunkBytes(Object? chunk) {
    if (chunk == null) return 8;
    if (chunk is String) return math.max(1, chunk.length * 2);
    if (chunk is Uint8List) return math.max(1, chunk.length);
    if (chunk is _ScTypedArray) return math.max(1, chunk.byteLength);
    if (chunk is Map) {
      if (chunk['__gb_uint8__'] is List<int>) {
        return math.max(1, (chunk['__gb_uint8__'] as List<int>).length);
      }
      if (chunk.containsKey('__gb_data_view__')) {
        return math.max(1, _toSafeInt(chunk['byteLength'], min: 0));
      }
      if (chunk.containsKey('__gb_arraybuffer__') ||
          chunk.containsKey('__gb_array_buffer__')) {
        return math.max(1, _toSafeInt(chunk['byteLength'], min: 0));
      }
      if (chunk['__gb_blob__'] is List<int>) {
        return math.max(1, (chunk['__gb_blob__'] as List<int>).length);
      }
      return math.max(16, chunk.length * 16);
    }
    if (chunk is List) return math.max(16, chunk.length * 8);
    return 16;
  }

  static ({double highWaterMark, ScriptingCallable? sizeFn}) _parseQueuingStrategy(
    Object? rawStrategy, {
    double defaultHighWaterMark = 1.0,
  }) {
    if (rawStrategy == null) {
      return (highWaterMark: defaultHighWaterMark, sizeFn: null);
    }
    if (rawStrategy is! Map) {
      _throwJsTypeError('Queuing strategy must be an object');
    }
    var hwm = defaultHighWaterMark;
    if (rawStrategy.containsKey('highWaterMark') &&
        rawStrategy['highWaterMark'] != null) {
      final parsed = _jsToNumber(rawStrategy['highWaterMark']).toDouble();
      if (parsed.isNaN || parsed < 0) {
        _throwJsRangeError('Invalid highWaterMark: $parsed');
      }
      hwm = parsed;
    }
    ScriptingCallable? sizeFn;
    if (rawStrategy.containsKey('size') && rawStrategy['size'] != null) {
      sizeFn = _asCallable(rawStrategy['size']);
      if (sizeFn == null) {
        _throwJsTypeError('Queuing strategy size must be a function');
      }
    }
    return (highWaterMark: hwm, sizeFn: sizeFn);
  }

  static Map<String, Object?> createJsReadableStreamFromBytes(
    List<int> rawBytes, {
    void Function()? onTick,
    void Function(int)? consumeSteps,
    bool Function()? isDisposed,
  }) {
    final snapshot = Uint8List.fromList(rawBytes);
    const int chunkSize = 65536;
    var offset = 0;
    final source = <String, Object?>{
      'start': ScriptingHostFunction.sync((a) {
        final ctrl = a.firstOrNull;
        if (snapshot.isEmpty && ctrl is Map && ctrl['close'] is ScriptingCallable) {
          (ctrl['close'] as ScriptingCallable).callSync(const []);
        }
        return null;
      }),
      'pull': ScriptingHostFunction.sync((a) {
        onTick?.call();
        final ctrl = a.firstOrNull;
        if (ctrl is! Map) return null;
        if (offset >= snapshot.length) {
          final closeFn = ctrl['close'];
          if (closeFn is ScriptingCallable) {
            closeFn.callSync(const []);
          }
          return null;
        }
        final end = math.min(offset + chunkSize, snapshot.length);
        final slice = Uint8List.fromList(snapshot.sublist(offset, end));
        offset = end;
        final chunkObj = createJsUint8Array(slice, consumeSteps: consumeSteps);
        final enqueueFn = ctrl['enqueue'];
        if (enqueueFn is ScriptingCallable) {
          enqueueFn.callSync(<Object?>[chunkObj]);
        }
        if (offset >= snapshot.length) {
          final closeFn = ctrl['close'];
          if (closeFn is ScriptingCallable) {
            closeFn.callSync(const []);
          }
        }
        return null;
      }),
    };
    return _ScReadableStream(
      underlyingSource: source,
      strategy: null,
      onTick: onTick,
      consumeSteps: consumeSteps,
      isDisposed: isDisposed,
    ).jsObject;
  }

  /// Creates a Web-standard `ReadableStream` yielding `Uint8Array` chunks for [bytes].
  Map<String, Object?> createReadableStreamFromBytes(List<int> bytes) =>
      createJsReadableStreamFromBytes(
        bytes,
        onTick: _tickStep,
        consumeSteps: _consumeSteps,
        isDisposed: () => _disposed,
      );

  /// Creates a Web-standard `Blob` from [bytes] and optional MIME [type].
  Map<String, Object?> createJsBlobFromBytes(
    List<int> bytes, {
    String type = '',
  }) =>
      _createJsBlob(<Object?>[
        <Object?>[_createUint8Array(bytes)],
        <String, Object?>{'type': type},
      ]);

  Map<String, Object?> _webStreamCtors() {
    return _cachedWebStreamCtors ??= <String, Object?>{
      'ReadableStream': <String, Object?>{
        '__gb_builtin_type__': 'ReadableStream',
        '__ctor__': ScriptingHostFunction.sync((a) => _createReadableStream(a)),
      },
      'ReadableStreamDefaultController': <String, Object?>{
        '__gb_builtin_type__': 'ReadableStreamDefaultController',
        '__ctor__': ScriptingHostFunction.sync(
          (_) => _throwJsTypeError('Illegal constructor: ReadableStreamDefaultController'),
        ),
      },
      'ReadableStreamDefaultReader': <String, Object?>{
        '__gb_builtin_type__': 'ReadableStreamDefaultReader',
        '__ctor__': ScriptingHostFunction.sync((a) {
          final stream = a.firstOrNull;
          if (stream is! Map || stream['__gb_readable_stream__'] is! _ScReadableStream) {
            _throwJsTypeError('ReadableStreamDefaultReader requires a ReadableStream argument');
          }
          return (stream['__gb_readable_stream__'] as _ScReadableStream).getReader();
        }),
      },
      'WritableStream': <String, Object?>{
        '__gb_builtin_type__': 'WritableStream',
        '__ctor__': ScriptingHostFunction.sync((a) => _createWritableStream(a)),
      },
      'WritableStreamDefaultController': <String, Object?>{
        '__gb_builtin_type__': 'WritableStreamDefaultController',
        '__ctor__': ScriptingHostFunction.sync(
          (_) => _throwJsTypeError('Illegal constructor: WritableStreamDefaultController'),
        ),
      },
      'WritableStreamDefaultWriter': <String, Object?>{
        '__gb_builtin_type__': 'WritableStreamDefaultWriter',
        '__ctor__': ScriptingHostFunction.sync((a) {
          final stream = a.firstOrNull;
          if (stream is! Map || stream['__gb_writable_stream__'] is! _ScWritableStream) {
            _throwJsTypeError('WritableStreamDefaultWriter requires a WritableStream argument');
          }
          return (stream['__gb_writable_stream__'] as _ScWritableStream).getWriter();
        }),
      },
      'TransformStream': <String, Object?>{
        '__gb_builtin_type__': 'TransformStream',
        '__ctor__': ScriptingHostFunction.sync((a) => _createTransformStream(a)),
      },
      'TransformStreamDefaultController': <String, Object?>{
        '__gb_builtin_type__': 'TransformStreamDefaultController',
        '__ctor__': ScriptingHostFunction.sync(
          (_) => _throwJsTypeError('Illegal constructor: TransformStreamDefaultController'),
        ),
      },
    };
  }

  Map<String, Object?> _createReadableStream(List<Object?> args) {
    _tickStep();
    final rawSource = args.isNotEmpty ? args[0] : null;
    if (rawSource != null && rawSource is! Map) {
      _throwJsTypeError('ReadableStream underlyingSource must be an object');
    }
    final rawStrategy = args.length > 1 ? args[1] : null;
    return _ScReadableStream(
      underlyingSource: rawSource is Map ? rawSource : null,
      strategy: rawStrategy,
      onTick: _tickStep,
      consumeSteps: _consumeSteps,
      isDisposed: () => _disposed,
    ).jsObject;
  }

  Map<String, Object?> _createWritableStream(List<Object?> args) {
    _tickStep();
    final rawSink = args.isNotEmpty ? args[0] : null;
    if (rawSink != null && rawSink is! Map) {
      _throwJsTypeError('WritableStream underlyingSink must be an object');
    }
    final rawStrategy = args.length > 1 ? args[1] : null;
    final abortPair = _createAbortSignalObject();
    return _ScWritableStream(
      underlyingSink: rawSink is Map ? rawSink : null,
      strategy: rawStrategy,
      controllerSignal: abortPair.signal,
      triggerAbortSignal: abortPair.triggerAbort,
      onTick: _tickStep,
      consumeSteps: _consumeSteps,
      isDisposed: () => _disposed,
    ).jsObject;
  }

  Map<String, Object?> _createTransformStream(List<Object?> args) {
    _tickStep();
    final rawTransformer = args.isNotEmpty ? args[0] : null;
    if (rawTransformer != null && rawTransformer is! Map) {
      _throwJsTypeError('TransformStream transformer must be an object');
    }
    final rawWritableStrategy = args.length > 1 ? args[1] : null;
    final rawReadableStrategy = args.length > 2 ? args[2] : null;
    final abortPair = _createAbortSignalObject();
    return _ScTransformStream(
      transformer: rawTransformer is Map ? rawTransformer : null,
      writableStrategy: rawWritableStrategy,
      readableStrategy: rawReadableStrategy,
      writableSignal: abortPair.signal,
      triggerWritableAbort: abortPair.triggerAbort,
      onTick: _tickStep,
      consumeSteps: _consumeSteps,
      isDisposed: () => _disposed,
    ).jsObject;
  }

  Map<String, Object?> _createNodeStream({
    required bool readable,
    required bool writable,
    bool isTransform = false,
    bool isPassThrough = false,
    Map<dynamic, dynamic>? options,
  }) {
    _tickStep();
    final listeners = <String, List<ScriptingCallable>>{};
    final rQueue = ListQueue<_StreamQueueEntry>();
    var rQueuedBytes = 0;
    final asyncWaiters = ListQueue<Completer<Object?>>();
    var readableEnded = false;
    var endEmitted = false;
    var flowing = false;
    var drainScheduled = false;
    var readingInProgress = false;
    var pushedDuringRead = false;
    var destroyed = false;
    Object? streamError;

    // Writable / Transform state
    final wQueue = ListQueue<({
      bool isEnd,
      Object? chunk,
      String encoding,
      int bytes,
      ScriptingCallable? cb,
    })>();
    var wQueuedBytes = 0;
    var writableEnded = false;
    var writableFinished = false;
    var wProcessing = false;

    final hwm = options != null && options['highWaterMark'] is num
        ? math.max(1, _toSafeInt(options['highWaterMark'], fallback: 16, min: 1))
        : 16;

    late final Map<String, Object?> stream;

    bool emitEvent(String ev, List<Object?> args) {
      final list = List<ScriptingCallable>.of(listeners[ev] ?? const []);
      for (final fn in list) {
        _tickStep();
        fn.callSync(args, thisObj: stream);
      }
      return list.isNotEmpty;
    }

    void failAsyncWaiters(Object? err) {
      final wrapped = _wrapStreamError(err);
      while (asyncWaiters.isNotEmpty) {
        final w = asyncWaiters.removeFirst();
        if (!w.isCompleted) w.completeError(wrapped);
      }
    }

    void finishAsyncWaiters() {
      while (asyncWaiters.isNotEmpty) {
        final w = asyncWaiters.removeFirst();
        if (!w.isCompleted) {
          w.complete(const <String, Object?>{'value': null, 'done': true});
        }
      }
    }

    ScriptingCallable? resolveReadFn() {
      final optRead = options != null ? _asCallable(options['read']) : null;
      if (optRead != null) return optRead;
      return _asCallable(stream['_read']);
    }

    ScriptingCallable? resolveWriteFn() {
      final optWrite = options != null ? _asCallable(options['write']) : null;
      if (optWrite != null) return optWrite;
      return _asCallable(stream['_write']);
    }

    ScriptingCallable? resolveFinalFn() {
      final optFinal = options != null ? _asCallable(options['final']) : null;
      if (optFinal != null) return optFinal;
      return _asCallable(stream['_final']);
    }

    ScriptingCallable? resolveTransformFn() {
      final optTransform = options != null ? _asCallable(options['transform']) : null;
      if (optTransform != null) return optTransform;
      return _asCallable(stream['_transform']);
    }

    ScriptingCallable? resolveFlushFn() {
      final optFlush = options != null ? _asCallable(options['flush']) : null;
      if (optFlush != null) return optFlush;
      return _asCallable(stream['_flush']);
    }

    void triggerEndIfReady() {
      if (!readable || destroyed || endEmitted) return;
      if (readableEnded && rQueue.isEmpty) {
        endEmitted = true;
        finishAsyncWaiters();
        emitEvent('end', const []);
      }
    }

    void invokeReadOnce() {
      if (!readable || destroyed || readableEnded || readingInProgress) return;
      final readFn = resolveReadFn();
      if (readFn == null) return;
      readingInProgress = true;
      pushedDuringRead = false;
      try {
        final res = readFn.callSync(<Object?>[hwm], thisObj: stream);
        if (res is ScriptingPromise || res is Future) {
          final fut = res is ScriptingPromise ? res.future : (res as Future);
          fut.then(
            (_) {},
            onError: (Object err, StackTrace _) {
              if (err is _ScriptingResourceLimitError) return;
              final jsErr = _unwrapStreamError(err);
              streamError = jsErr;
              failAsyncWaiters(jsErr);
              emitEvent('error', <Object?>[jsErr]);
            },
          );
        }
      } catch (err) {
        if (err is _ScriptingResourceLimitError) rethrow;
        final jsErr = _unwrapStreamError(err);
        streamError = jsErr;
        failAsyncWaiters(jsErr);
        emitEvent('error', <Object?>[jsErr]);
      } finally {
        readingInProgress = false;
      }
    }

    void scheduleDrain() {
      if (!readable || destroyed || !flowing || drainScheduled) return;
      drainScheduled = true;
      Future<void>.microtask(() {
        drainScheduled = false;
        if (_disposed || destroyed || !flowing) return;
        while (flowing && !destroyed) {
          _tickStep();
          if (rQueue.isNotEmpty) {
            final entry = rQueue.removeFirst();
            rQueuedBytes -= entry.bytes;
            emitEvent('data', <Object?>[entry.value]);
            continue;
          }
          if (readableEnded) {
            triggerEndIfReady();
            break;
          }
          if (resolveReadFn() != null) {
            final prevEnded = readableEnded;
            final prevLen = rQueue.length;
            invokeReadOnce();
            if (rQueue.isNotEmpty || (readableEnded && !prevEnded) || pushedDuringRead) {
              pushedDuringRead = false;
              continue;
            }
            if (rQueue.length == prevLen) break;
          }
          break;
        }
      });
    }

    bool pushChunk(Object? chunk) {
      _tickStep();
      if (!readable || destroyed || readableEnded) return false;
      pushedDuringRead = true;
      if (chunk == null) {
        readableEnded = true;
        finishAsyncWaiters();
        if (flowing && rQueue.isEmpty) {
          scheduleDrain();
        }
        return false;
      }
      final estBytes = _estimateStreamChunkBytes(chunk);
      if (asyncWaiters.isNotEmpty) {
        final w = asyncWaiters.removeFirst();
        if (!w.isCompleted) {
          w.complete(<String, Object?>{'value': chunk, 'done': false});
        }
        return rQueue.length < hwm;
      }
      if (flowing && rQueue.isEmpty && !drainScheduled &&
          (listeners['data']?.isNotEmpty ?? false)) {
        emitEvent('data', <Object?>[chunk]);
        return true;
      }
      if (rQueue.length >= _maxStreamQueueEntries ||
          rQueuedBytes + estBytes > _maxStreamQueueBytes) {
        _throwJsRangeError('node:stream Readable queue exceeded maximum capacity');
      }
      rQueue.addLast(_StreamQueueEntry(value: chunk, size: 1.0, bytes: estBytes));
      rQueuedBytes += estBytes;
      if (flowing) {
        scheduleDrain();
      }
      return rQueue.length < hwm;
    }

    void processWritableQueue() {
      if (!writable || wProcessing || destroyed) return;
      if (wQueue.isEmpty) return;
      wProcessing = true;

      void stepNext() {
        if (_disposed || destroyed) {
          wProcessing = false;
          return;
        }
        if (wQueue.isEmpty) {
          wProcessing = false;
          return;
        }
        _tickStep();
        final entry = wQueue.removeFirst();
        wQueuedBytes -= entry.bytes;

        if (entry.isEnd) {
          void finishWriteSide([Object? err]) {
            if (err != null) {
              streamError = err;
              failAsyncWaiters(err);
              emitEvent('error', <Object?>[err]);
              entry.cb?.callSync(<Object?>[err], thisObj: stream);
              wProcessing = false;
              return;
            }
            if (isTransform) {
              pushChunk(null);
            }
            writableFinished = true;
            entry.cb?.callSync(const [], thisObj: stream);
            wProcessing = false;
            Future<void>.microtask(() {
              if (_disposed || destroyed) return;
              emitEvent('finish', const []);
            });
          }

          if (isTransform) {
            final flushFn = resolveFlushFn();
            if (flushFn != null) {
              var called = false;
              final doneCb = ScriptingHostFunction.sync((cbArgs) {
                if (called) return null;
                called = true;
                final err = cbArgs.isNotEmpty ? cbArgs[0] : null;
                if (err == null && cbArgs.length > 1 && cbArgs[1] != null) {
                  pushChunk(cbArgs[1]);
                }
                finishWriteSide(err);
                return null;
              });
              try {
                final res = flushFn.callSync(<Object?>[doneCb], thisObj: stream);
                if (res is ScriptingPromise || res is Future) {
                  final fut = res is ScriptingPromise ? res.future : (res as Future);
                  fut.then(
                    (_) {
                      if (!called) {
                        called = true;
                        finishWriteSide();
                      }
                    },
                    onError: (Object err, StackTrace _) {
                      if (err is _ScriptingResourceLimitError) return;
                      if (!called) {
                        called = true;
                        finishWriteSide(_unwrapStreamError(err));
                      }
                    },
                  );
                }
              } catch (err) {
                if (err is _ScriptingResourceLimitError) rethrow;
                if (!called) {
                  called = true;
                  finishWriteSide(_unwrapStreamError(err));
                }
              }
              return;
            }
            finishWriteSide();
            return;
          }

          final finalFn = resolveFinalFn();
          if (finalFn != null) {
            var called = false;
            final doneCb = ScriptingHostFunction.sync((cbArgs) {
              if (called) return null;
              called = true;
              finishWriteSide(cbArgs.isNotEmpty ? cbArgs[0] : null);
              return null;
            });
            try {
              final res = finalFn.callSync(<Object?>[doneCb], thisObj: stream);
              if (res is ScriptingPromise || res is Future) {
                final fut = res is ScriptingPromise ? res.future : (res as Future);
                fut.then(
                  (_) {
                    if (!called) {
                      called = true;
                      finishWriteSide();
                    }
                  },
                  onError: (Object err, StackTrace _) {
                    if (err is _ScriptingResourceLimitError) return;
                    if (!called) {
                      called = true;
                      finishWriteSide(_unwrapStreamError(err));
                    }
                  },
                );
              }
            } catch (err) {
              if (err is _ScriptingResourceLimitError) rethrow;
              if (!called) {
                called = true;
                finishWriteSide(_unwrapStreamError(err));
              }
            }
            return;
          }
          finishWriteSide();
          return;
        }

        // Regular write entry
        void onWriteDone([Object? err, Object? transformedData]) {
          if (err != null) {
            streamError = err;
            failAsyncWaiters(err);
            emitEvent('error', <Object?>[err]);
            entry.cb?.callSync(<Object?>[err], thisObj: stream);
            wProcessing = false;
            return;
          }
          if (isTransform && transformedData != null) {
            pushChunk(transformedData);
          }
          entry.cb?.callSync(const [], thisObj: stream);
          stepNext();
        }

        if (isTransform) {
          final transformFn = isPassThrough ? null : resolveTransformFn();
          if (transformFn == null) {
            pushChunk(entry.chunk);
            onWriteDone();
            return;
          }
          var called = false;
          final doneCb = ScriptingHostFunction.sync((cbArgs) {
            if (called) return null;
            called = true;
            final err = cbArgs.isNotEmpty ? cbArgs[0] : null;
            final data = cbArgs.length > 1 ? cbArgs[1] : null;
            onWriteDone(err, data);
            return null;
          });
          try {
            final res = transformFn.callSync(
              <Object?>[entry.chunk, entry.encoding, doneCb],
              thisObj: stream,
            );
            if (res is ScriptingPromise || res is Future) {
              final fut = res is ScriptingPromise ? res.future : (res as Future);
              fut.then(
                (_) {
                  if (!called) {
                    called = true;
                    onWriteDone();
                  }
                },
                onError: (Object err, StackTrace _) {
                  if (err is _ScriptingResourceLimitError) return;
                  if (!called) {
                    called = true;
                    onWriteDone(_unwrapStreamError(err));
                  }
                },
              );
            }
          } catch (err) {
            if (err is _ScriptingResourceLimitError) rethrow;
            if (!called) {
              called = true;
              onWriteDone(_unwrapStreamError(err));
            }
          }
          return;
        }

        final writeFn = resolveWriteFn();
        if (writeFn == null) {
          onWriteDone();
          return;
        }
        var called = false;
        final doneCb = ScriptingHostFunction.sync((cbArgs) {
          if (called) return null;
          called = true;
          onWriteDone(cbArgs.isNotEmpty ? cbArgs[0] : null);
          return null;
        });
        try {
          final res = writeFn.callSync(
            <Object?>[entry.chunk, entry.encoding, doneCb],
            thisObj: stream,
          );
          if (res is ScriptingPromise || res is Future) {
            final fut = res is ScriptingPromise ? res.future : (res as Future);
            fut.then(
              (_) {
                if (!called) {
                  called = true;
                  onWriteDone();
                }
              },
              onError: (Object err, StackTrace _) {
                if (err is _ScriptingResourceLimitError) return;
                if (!called) {
                  called = true;
                  onWriteDone(_unwrapStreamError(err));
                }
              },
            );
          }
        } catch (err) {
          if (err is _ScriptingResourceLimitError) rethrow;
          if (!called) {
            called = true;
            onWriteDone(_unwrapStreamError(err));
          }
        }
      }

      stepNext();
    }

    ScriptingHostFunction makeOnListener() => ScriptingHostFunction.sync((a) {
          final ev = a.firstOrNull?.toString() ?? '';
          final fn = a.length > 1 ? _asCallable(a[1]) : null;
          if (fn != null) {
            listeners.putIfAbsent(ev, () => <ScriptingCallable>[]).add(fn);
            if (readable && ev == 'data') {
              flowing = true;
              scheduleDrain();
            }
          }
          return stream;
        });

    stream = <String, Object?>{
      '__gb_node_stream__': true,
      '__gb_getters__': <String, ScriptingCallable>{
        'readable': ScriptingHostFunction.sync((_) => readable && !destroyed && !endEmitted),
        'readableEnded': ScriptingHostFunction.sync((_) => endEmitted),
        'readableLength': ScriptingHostFunction.sync((_) => rQueue.length),
        'writable': ScriptingHostFunction.sync((_) => writable && !destroyed && !writableEnded),
        'writableEnded': ScriptingHostFunction.sync((_) => writableEnded),
        'writableFinished': ScriptingHostFunction.sync((_) => writableFinished),
        'destroyed': ScriptingHostFunction.sync((_) => destroyed),
      },
      'on': makeOnListener(),
      'addListener': makeOnListener(),
      'once': ScriptingHostFunction.sync((a) {
        final ev = a.firstOrNull?.toString() ?? '';
        final fn = a.length > 1 ? _asCallable(a[1]) : null;
        if (fn != null) {
          late ScriptingHostFunction wrapper;
          wrapper = ScriptingHostFunction.sync((wArgs) {
            listeners[ev]?.remove(wrapper);
            return fn.callSync(wArgs, thisObj: stream);
          });
          listeners.putIfAbsent(ev, () => <ScriptingCallable>[]).add(wrapper);
          if (readable && ev == 'data') {
            flowing = true;
            scheduleDrain();
          }
        }
        return stream;
      }),
      'off': ScriptingHostFunction.sync((a) {
        final ev = a.firstOrNull?.toString() ?? '';
        if (a.length > 1) listeners[ev]?.remove(a[1]);
        return stream;
      }),
      'removeListener': ScriptingHostFunction.sync((a) {
        final ev = a.firstOrNull?.toString() ?? '';
        if (a.length > 1) listeners[ev]?.remove(a[1]);
        return stream;
      }),
      'removeAllListeners': ScriptingHostFunction.sync((a) {
        if (a.isEmpty) {
          listeners.clear();
        } else {
          listeners.remove(a.first?.toString() ?? '');
        }
        return stream;
      }),
      'emit': ScriptingHostFunction.sync((a) {
        final ev = a.firstOrNull?.toString() ?? '';
        final rest = a.length > 1 ? a.sublist(1) : const <Object?>[];
        return emitEvent(ev, rest);
      }),
      'destroy': ScriptingHostFunction.sync((a) {
        if (destroyed) return stream;
        destroyed = true;
        rQueue.clear();
        rQueuedBytes = 0;
        wQueue.clear();
        wQueuedBytes = 0;
        final err = a.isNotEmpty ? a[0] : null;
        if (err != null) {
          streamError = err;
          failAsyncWaiters(err);
          emitEvent('error', <Object?>[err]);
        } else {
          finishAsyncWaiters();
        }
        emitEvent('close', const []);
        return stream;
      }),
      if (readable) ...<String, Object?>{
        'push': ScriptingHostFunction.sync((a) => pushChunk(a.firstOrNull)),
        'read': ScriptingHostFunction.sync((_) {
          _tickStep();
          if (destroyed) return null;
          if (rQueue.isEmpty && !readableEnded) {
            invokeReadOnce();
          }
          if (rQueue.isEmpty) {
            if (readableEnded && !endEmitted) {
              triggerEndIfReady();
            }
            return null;
          }
          final entry = rQueue.removeFirst();
          rQueuedBytes -= entry.bytes;
          if (rQueue.isEmpty && readableEnded && !endEmitted) {
            Future<void>.microtask(triggerEndIfReady);
          }
          return entry.value;
        }),
        'pause': ScriptingHostFunction.sync((_) {
          flowing = false;
          return stream;
        }),
        'resume': ScriptingHostFunction.sync((_) {
          flowing = true;
          scheduleDrain();
          return stream;
        }),
        'isPaused': ScriptingHostFunction.sync((_) => !flowing),
        'pipe': ScriptingHostFunction.sync((a) {
          final dest = a.firstOrNull;
          if (dest is! Map || dest['write'] is! ScriptingCallable) {
            _throwJsTypeError('pipe destination must be a Writable stream');
          }
          final pipeOpts = a.length > 1 && a[1] is Map ? a[1] as Map : const <String, Object?>{};
          final endDest = pipeOpts.containsKey('end') ? _isTruthy(pipeOpts['end']) : true;
          final writeFn = dest['write'] as ScriptingCallable;
          final endFn = dest['end'] is ScriptingCallable ? dest['end'] as ScriptingCallable : null;
          final onData = ScriptingHostFunction.sync((dArgs) {
            writeFn.callSync(<Object?>[dArgs.firstOrNull], thisObj: dest);
            return null;
          });
          final onEnd = ScriptingHostFunction.sync((_) {
            if (endDest && endFn != null) {
              endFn.callSync(const [], thisObj: dest);
            }
            return null;
          });
          (stream['on'] as ScriptingCallable).callSync(<Object?>['data', onData], thisObj: stream);
          (stream['on'] as ScriptingCallable).callSync(<Object?>['end', onEnd], thisObj: stream);
          return dest;
        }),
        'Symbol(Symbol.asyncIterator)': ScriptingHostFunction.sync((_) {
          late final Map<String, Object?> iter;
          iter = <String, Object?>{
            'Symbol(Symbol.asyncIterator)': ScriptingHostFunction.sync((_) => iter),
            'next': ScriptingHostFunction.sync((_) {
              _tickStep();
              if (rQueue.isNotEmpty) {
                final entry = rQueue.removeFirst();
                rQueuedBytes -= entry.bytes;
                if (rQueue.isEmpty && readableEnded) {
                  endEmitted = true;
                }
                return ScriptingPromise(
                  Future<Object?>.value(<String, Object?>{'value': entry.value, 'done': false}),
                );
              }
              if (streamError != null) {
                return ScriptingPromise(Future<Object?>.error(_wrapStreamError(streamError)));
              }
              if (readableEnded || destroyed) {
                endEmitted = true;
                return ScriptingPromise(
                  Future<Object?>.value(const <String, Object?>{'value': null, 'done': true}),
                );
              }
              final completer = Completer<Object?>();
              asyncWaiters.addLast(completer);
              invokeReadOnce();
              if (rQueue.isEmpty && (readableEnded || destroyed) && !completer.isCompleted) {
                asyncWaiters.remove(completer);
                completer.complete(const <String, Object?>{'value': null, 'done': true});
              }
              return ScriptingPromise(completer.future);
            }),
            'return': ScriptingHostFunction.sync((a) {
              final retVal = a.isNotEmpty ? a[0] : null;
              (stream['destroy'] as ScriptingCallable).callSync(const [], thisObj: stream);
              return ScriptingPromise(
                Future<Object?>.value(<String, Object?>{'value': retVal, 'done': true}),
              );
            }),
          };
          return iter;
        }),
      },
      if (writable) ...<String, Object?>{
        'write': ScriptingHostFunction.sync((a) {
          _tickStep();
          final chunk = a.firstOrNull;
          var encoding = 'utf8';
          ScriptingCallable? cb;
          if (a.length > 1) {
            if (_asCallable(a[1]) != null) {
              cb = _asCallable(a[1]);
            } else {
              if (a[1] != null) encoding = a[1].toString();
              if (a.length > 2) cb = _asCallable(a[2]);
            }
          }
          if (destroyed || writableEnded) {
            final err = _makeJsTypeError('write after end');
            emitEvent('error', <Object?>[err]);
            cb?.callSync(<Object?>[err], thisObj: stream);
            return false;
          }
          final estBytes = _estimateStreamChunkBytes(chunk);
          if (wQueue.length >= _maxStreamQueueEntries ||
              wQueuedBytes + estBytes > _maxStreamQueueBytes) {
            _throwJsRangeError('node:stream Writable queue exceeded maximum capacity');
          }
          wQueue.addLast((
            isEnd: false,
            chunk: chunk,
            encoding: encoding,
            bytes: estBytes,
            cb: cb,
          ));
          wQueuedBytes += estBytes;
          processWritableQueue();
          return wQueue.length < hwm;
        }),
        'end': ScriptingHostFunction.sync((a) {
          _tickStep();
          ScriptingCallable? cb;
          Object? finalChunk;
          String encoding = 'utf8';
          var hasChunk = false;
          if (a.isNotEmpty) {
            if (_asCallable(a[0]) != null) {
              cb = _asCallable(a[0]);
            } else if (a[0] != null) {
              hasChunk = true;
              finalChunk = a[0];
              if (a.length > 1) {
                if (_asCallable(a[1]) != null) {
                  cb = _asCallable(a[1]);
                } else {
                  if (a[1] != null) encoding = a[1].toString();
                  if (a.length > 2) cb = _asCallable(a[2]);
                }
              }
            }
          }
          if (hasChunk && !writableEnded && !destroyed) {
            (stream['write'] as ScriptingCallable).callSync(
              <Object?>[finalChunk, encoding],
              thisObj: stream,
            );
          }
          if (writableEnded) {
            cb?.callSync(const [], thisObj: stream);
            return stream;
          }
          writableEnded = true;
          wQueue.addLast((
            isEnd: true,
            chunk: null,
            encoding: 'utf8',
            bytes: 0,
            cb: cb,
          ));
          processWritableQueue();
          return stream;
        }),
      },
    };

    return stream;
  }

  Map<String, Object?> _buildNodeStreamModule() {
    Map<String, Object?> makeReadableFrom(List<Object?> args) {
      _tickStep();
      final source = args.firstOrNull;
      final opts = args.length > 1 && args[1] is Map ? args[1] as Map : null;
      if (source == null) {
        _throwJsTypeError('Readable.from requires an iterable argument');
      }
      // Async iterable (e.g. async generator, ReadableStream, another Readable)
      if (source is Map && source['Symbol(Symbol.asyncIterator)'] is ScriptingCallable) {
        final iterFn = source['Symbol(Symbol.asyncIterator)'] as ScriptingCallable;
        final iter = iterFn.callSync(const [], thisObj: source);
        if (iter is Map && iter['next'] is ScriptingCallable) {
          final nextFn = iter['next'] as ScriptingCallable;
          var pulling = false;
          late final Map<String, Object?> r;
          r = _createNodeStream(
            readable: true,
            writable: false,
            options: <String, Object?>{
              if (opts != null) ...Map<String, Object?>.from(opts),
              'read': ScriptingHostFunction.sync((_) {
                if (pulling) return null;
                pulling = true;
                () async {
                  try {
                    _tickStep();
                    final raw = nextFn.callSync(const [], thisObj: iter);
                    final step = raw is ScriptingPromise
                        ? await raw.future
                        : (raw is Future ? await raw : raw);
                    pulling = false;
                    if (_disposed) return;
                    if (step is! Map || _isTruthy(step['done'])) {
                      (r['push'] as ScriptingCallable).callSync(const [null], thisObj: r);
                    } else {
                      (r['push'] as ScriptingCallable).callSync(<Object?>[step['value']], thisObj: r);
                    }
                  } catch (err) {
                    pulling = false;
                    if (err is _ScriptingResourceLimitError) rethrow;
                    (r['destroy'] as ScriptingCallable).callSync(
                      <Object?>[_unwrapStreamError(err)],
                      thisObj: r,
                    );
                  }
                }();
                return null;
              }),
            },
          );
          return r;
        }
      }
      // Sync iterable
      List<Object?> items;
      if (source is String) {
        items = _iterateStringCodePoints(source);
      } else {
        final extracted = _extractIterable(source);
        if (extracted == null) {
          _throwJsTypeError('Readable.from requires an iterable argument');
        }
        items = extracted;
      }
      var index = 0;
      late final Map<String, Object?> r;
      r = _createNodeStream(
        readable: true,
        writable: false,
        options: <String, Object?>{
          if (opts != null) ...Map<String, Object?>.from(opts),
          'read': ScriptingHostFunction.sync((_) {
            _tickStep();
            if (index < items.length) {
              (r['push'] as ScriptingCallable).callSync(<Object?>[items[index++]], thisObj: r);
            } else {
              (r['push'] as ScriptingCallable).callSync(const [null], thisObj: r);
            }
            return null;
          }),
        },
      );
      return r;
    }

    final readableCtor = <String, Object?>{
      'from': ScriptingHostFunction.sync(makeReadableFrom),
      '__ctor__': ScriptingHostFunction.sync(
        (a) => _createNodeStream(
          readable: true,
          writable: false,
          options: a.isNotEmpty && a[0] is Map ? a[0] as Map : null,
        ),
      ),
    };
    final writableCtor = <String, Object?>{
      '__ctor__': ScriptingHostFunction.sync(
        (a) => _createNodeStream(
          readable: false,
          writable: true,
          options: a.isNotEmpty && a[0] is Map ? a[0] as Map : null,
        ),
      ),
    };
    final duplexCtor = <String, Object?>{
      '__ctor__': ScriptingHostFunction.sync(
        (a) => _createNodeStream(
          readable: true,
          writable: true,
          options: a.isNotEmpty && a[0] is Map ? a[0] as Map : null,
        ),
      ),
    };
    final transformCtor = <String, Object?>{
      '__ctor__': ScriptingHostFunction.sync(
        (a) => _createNodeStream(
          readable: true,
          writable: true,
          isTransform: true,
          options: a.isNotEmpty && a[0] is Map ? a[0] as Map : null,
        ),
      ),
    };
    final passThroughCtor = <String, Object?>{
      '__ctor__': ScriptingHostFunction.sync(
        (a) => _createNodeStream(
          readable: true,
          writable: true,
          isTransform: true,
          isPassThrough: true,
          options: a.isNotEmpty && a[0] is Map ? a[0] as Map : null,
        ),
      ),
    };
    final streamApi = <String, Object?>{
      'Stream': duplexCtor,
      'Readable': readableCtor,
      'Writable': writableCtor,
      'Transform': transformCtor,
      'PassThrough': passThroughCtor,
      'Duplex': duplexCtor,
    };
    return <String, Object?>{
      'default': streamApi,
      ...streamApi,
    };
  }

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
        spec['delay'] = a.isNotEmpty ? _jsToNumber(a[0]).toDouble() : 0.0;
        return spec;
      });
      spec['speed'] = ScriptingHostFunction.sync((a) {
        spec['speed'] = a.isNotEmpty ? _jsToNumber(a[0]).toDouble() : 1.0;
        return spec;
      });
      spec['repeatCount'] = ScriptingHostFunction.sync((a) {
        spec['repeatCount'] = a.isNotEmpty ? _toSafeInt(a[0], fallback: 1, min: 0) : 1;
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
      'easeIn': ScriptingHostFunction.sync((a) => makeAnim('easeIn', {'duration': a.isNotEmpty ? _jsToNumber(a[0]).toDouble() : 0.3})),
      'easeOut': ScriptingHostFunction.sync((a) => makeAnim('easeOut', {'duration': a.isNotEmpty ? _jsToNumber(a[0]).toDouble() : 0.3})),
      'easeInOut': ScriptingHostFunction.sync((a) => makeAnim('easeInOut', {'duration': a.isNotEmpty ? _jsToNumber(a[0]).toDouble() : 0.3})),
      'linear': ScriptingHostFunction.sync((a) => makeAnim('linear', {'duration': a.isNotEmpty ? _jsToNumber(a[0]).toDouble() : 0.3})),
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
        'scale': ScriptingHostFunction.sync((a) => <String, Object?>{'kind': 'scale', 'scale': a.isNotEmpty ? _jsToNumber(a[0]).toDouble() : 0.9}),
        'slide': const <String, Object?>{'kind': 'slide'},
        'identity': const <String, Object?>{'kind': 'identity'},
        'move': ScriptingHostFunction.sync((a) => <String, Object?>{'kind': 'move', 'edge': a.firstOrNull?.toString() ?? 'bottom'}),
        'offset': ScriptingHostFunction.sync((a) => <String, Object?>{'kind': 'offset'}),
        'push': ScriptingHostFunction.sync((a) => <String, Object?>{'kind': 'push', 'edge': a.firstOrNull?.toString() ?? 'trailing'}),
        'asymmetric': ScriptingHostFunction.sync((a) => <String, Object?>{'kind': 'asymmetric'}),
        'combine': ScriptingHostFunction.sync((a) => <String, Object?>{'kind': 'combine'}),
      };

  static Object _makeAbortReason(
    Object? rawReason, {
    String defaultName = 'AbortError',
    String defaultMessage = 'The operation was aborted.',
  }) {
    if (rawReason != null) return rawReason;
    return <String, Object?>{
      '__gb_error__': true,
      'name': defaultName,
      'message': defaultMessage,
      'toString': ScriptingHostFunction.sync((_) => '$defaultName: $defaultMessage'),
    };
  }

  ({
    Map<String, Object?> signal,
    void Function([Object? reason]) triggerAbort,
  }) _createAbortSignalObject({
    bool initialAborted = false,
    Object? initialReason,
  }) {
    final jsListeners = <ScriptingCallable>[];
    final dartListeners = <void Function(Object? reason)>[];
    late final Map<String, Object?> signal;

    void triggerAbort([Object? rawReason]) {
      if (signal['aborted'] == true) return;
      final resolvedReason = _makeAbortReason(rawReason);
      signal['aborted'] = true;
      signal['reason'] = resolvedReason;

      final event = <String, Object?>{
        'type': 'abort',
        'target': signal,
        'currentTarget': signal,
        'reason': resolvedReason,
      };

      final onabort = signal['onabort'];
      if (onabort is ScriptingCallable && !_disposed) {
        try {
          onabort.callSync(<Object?>[event], thisObj: signal);
        } catch (_) {}
      }

      final jsCopy = List<ScriptingCallable>.of(jsListeners);
      jsListeners.clear();
      for (final fn in jsCopy) {
        if (_disposed) break;
        try {
          fn.callSync(<Object?>[event], thisObj: signal);
        } catch (_) {}
      }

      final dartCopy = List<void Function(Object? reason)>.of(dartListeners);
      dartListeners.clear();
      for (final fn in dartCopy) {
        try {
          fn(resolvedReason);
        } catch (_) {}
      }
    }

    signal = <String, Object?>{
      '__gb_abort_signal__': true,
      'aborted': initialAborted,
      'reason': initialAborted ? _makeAbortReason(initialReason) : null,
      'onabort': null,
      'throwIfAborted': ScriptingHostFunction.sync((_) {
        if (signal['aborted'] == true) {
          throw _JsThrown(signal['reason'] ?? _makeAbortReason(null));
        }
        return null;
      }),
      'addEventListener': ScriptingHostFunction.sync((a) {
        if (a.length < 2) return null;
        final type = a[0]?.toString();
        final fn = a[1];
        if (type != 'abort' || fn is! ScriptingCallable) return null;
        if (signal['aborted'] == true) return null;
        if (!jsListeners.contains(fn)) {
          jsListeners.add(fn);
        }
        return null;
      }),
      'removeEventListener': ScriptingHostFunction.sync((a) {
        if (a.length < 2) return null;
        if (a[0]?.toString() == 'abort') {
          jsListeners.remove(a[1]);
        }
        return null;
      }),
      '__gb_add_abort_listener__': (void Function(Object? reason) listener) {
        if (signal['aborted'] == true) {
          try {
            listener(signal['reason']);
          } catch (_) {}
          return;
        }
        if (!dartListeners.contains(listener)) {
          dartListeners.add(listener);
        }
      },
      '__gb_remove_abort_listener__': (void Function(Object? reason) listener) {
        dartListeners.remove(listener);
      },
    };

    return (signal: signal, triggerAbort: triggerAbort);
  }

  Map<String, Object?> _buildAbortSignalNamespace() => <String, Object?>{
        'abort': ScriptingHostFunction.sync((a) {
          return _createAbortSignalObject(
            initialAborted: true,
            initialReason: a.firstOrNull,
          ).signal;
        }),
        'timeout': ScriptingHostFunction.sync((a) {
          final ms = a.isNotEmpty ? _toSafeInt(a.first, min: 0, max: 3600000) : 0;
          final created = _createAbortSignalObject();
          _ensureTimerCapacity();
          final id = _nextTimerId++;
          _timers[id] = Timer(Duration(milliseconds: ms), () {
            _timers.remove(id);
            if (_disposed) return;
            created.triggerAbort(
              _makeAbortReason(
                null,
                defaultName: 'TimeoutError',
                defaultMessage: 'The operation was aborted due to timeout.',
              ),
            );
          });
          return created.signal;
        }),
        'any': ScriptingHostFunction.sync((a) {
          final rawSignals = a.isNotEmpty ? _extractIterable(a.first) : null;
          final sourceSignals = <Map<String, Object?>>[];
          if (rawSignals != null) {
            for (final item in rawSignals) {
              if (item is Map) {
                final sig = item.cast<String, Object?>();
                if (sig['aborted'] == true) {
                  return _createAbortSignalObject(
                    initialAborted: true,
                    initialReason: sig['reason'],
                  ).signal;
                }
                sourceSignals.add(sig);
              }
            }
          }
          final created = _createAbortSignalObject();
          final unsubscribers = <void Function()>[];
          var settled = false;

          void cleanupSources() {
            final copy = List<void Function()>.of(unsubscribers);
            unsubscribers.clear();
            for (final unsub in copy) {
              try {
                unsub();
              } catch (_) {}
            }
          }

          void onSourceAbort(Object? reason) {
            if (settled) return;
            settled = true;
            cleanupSources();
            created.triggerAbort(reason);
          }

          for (final src in sourceSignals) {
            final addDart = src['__gb_add_abort_listener__'];
            final removeDart = src['__gb_remove_abort_listener__'];
            if (addDart is void Function(void Function(Object?))) {
              addDart(onSourceAbort);
              if (removeDart is void Function(void Function(Object?))) {
                unsubscribers.add(() => removeDart(onSourceAbort));
              }
            } else {
              final addJs = src['addEventListener'];
              final removeJs = src['removeEventListener'];
              if (addJs is ScriptingCallable) {
                final cb = ScriptingHostFunction.sync((_) {
                  onSourceAbort(src['reason']);
                  return null;
                });
                addJs.callSync(<Object?>['abort', cb], thisObj: src);
                if (removeJs is ScriptingCallable) {
                  unsubscribers.add(() {
                    removeJs.callSync(<Object?>['abort', cb], thisObj: src);
                  });
                }
              }
            }
          }
          return created.signal;
        }),
      };

  Map<String, Object?> _buildProcessObject() => <String, Object?>{
        'env': <String, Object?>{'NODE_ENV': 'production'},
        'platform': 'darwin',
        'version': 'v22.0.0',
        'versions': const <String, Object?>{'node': '22.0.0', 'scripting': '3.1.0'},
        'cwd': ScriptingHostFunction.sync((_) => '/'),
        'nextTick': ScriptingHostFunction.sync((args) {
          if (args.isEmpty || _disposed) return null;
          final cb = _asCallable(args.first);
          if (cb == null) return null;
          final extra = args.length > 1 ? args.sublist(1) : const <Object?>[];
          _enqueueJsMicrotask(cb, extra, 'process.nextTick');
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
            final ms = args.isNotEmpty ? _toSafeInt(args[0], min: 0, max: 600000) : 0;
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
              final ms = args.isNotEmpty ? _toSafeInt(args[0], min: 0, max: 600000) : 0;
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
              _tickStep();
              final first = a.firstOrNull;
              final enc = a.length > 1 && a[1] != null
                  ? a[1].toString().toLowerCase()
                  : 'utf8';
              if (first is String) {
                final encoded = _encodeNodeBufferString(
                  first,
                  enc,
                  methodName: 'Buffer.from',
                );
                return _createNodeBuffer(encoded);
              }
              if (_tryExtractArrayBuffer(first, consumeSteps: _consumeSteps) != null) {
                return _createUint8ArrayFromArgs(
                  a,
                  clamped: false,
                  isNodeBuffer: true,
                );
              }
              return _createNodeBuffer(first);
            }),
            'alloc': ScriptingHostFunction.sync((a) {
              _tickStep();
              final len = a.isNotEmpty ? _resolveBufferLength(a.first, 'Buffer.alloc') : 0;
              _consumeSteps(1 + (len >> 6));
              final bytes = Uint8List(len);
              if (len > 0 && a.length > 1 && a[1] != null) {
                final fill = a[1];
                final enc = a.length > 2 && a[2] != null
                    ? a[2].toString().toLowerCase()
                    : 'utf8';
                if (fill is num) {
                  bytes.fillRange(0, len, _toByte(fill));
                } else if (fill is bool) {
                  bytes.fillRange(0, len, fill ? 1 : 0);
                } else if (fill is String) {
                  if (fill.isNotEmpty) {
                    final pattern = _encodeNodeBufferString(
                      fill,
                      enc,
                      methodName: 'Buffer.alloc',
                    );
                    if (pattern.isNotEmpty) {
                      final patLen = pattern.length;
                      for (var i = 0; i < len; i++) {
                        if ((i & 63) == 63) _tickStep();
                        bytes[i] = pattern[i % patLen] & 0xFF;
                      }
                    }
                  }
                } else {
                  final pattern = _extractBufferSourceBytes(fill) ??
                      (fill is Map && fill['__gb_uint8__'] is List<int>
                          ? fill['__gb_uint8__'] as List<int>
                          : (fill is List<int> ? fill : null));
                  if (pattern != null && pattern.isNotEmpty) {
                    final patLen = pattern.length;
                    for (var i = 0; i < len; i++) {
                      if ((i & 63) == 63) _tickStep();
                      bytes[i] = pattern[i % patLen] & 0xFF;
                    }
                  }
                }
              }
              final bufferObj = _createArrayBufferObject(bytes, consumeSteps: _consumeSteps);
              return _buildUint8ArrayObject(
                bytes,
                bufferObj,
                0,
                clamped: false,
                isNodeBuffer: true,
                consumeSteps: _consumeSteps,
              );
            }),
            'allocUnsafe': ScriptingHostFunction.sync((a) {
              final len = a.isNotEmpty ? _resolveBufferLength(a.first, 'Buffer.allocUnsafe') : 0;
              return _createNodeBuffer(len);
            }),
            'concat': ScriptingHostFunction.sync((a) {
              _tickStep();
              final list = a.isNotEmpty && a.first is List ? a.first as List : const <Object?>[];
              int? explicitTotal;
              if (a.length > 1 && a[1] != null) {
                final rawTotal = _jsToNumber(a[1]).toDouble();
                if (rawTotal.isNaN || rawTotal < 0 || rawTotal.isInfinite) {
                  _throwJsRangeError(
                    'Buffer.concat: invalid totalLength value: $rawTotal',
                  );
                }
                final truncTotal = rawTotal.truncateToDouble();
                if (truncTotal > _maxBufferLength) {
                  _throwJsRangeError(
                    'Buffer.concat: maximum buffer length exceeded',
                  );
                }
                explicitTotal = truncTotal.toInt();
              }
              var totalBytes = 0;
              for (final item in list) {
                _tickStep();
                var itemLen = 0;
                if (item is Map && item['__gb_uint8__'] is List<int>) {
                  itemLen = (item['__gb_uint8__'] as List<int>).length;
                } else if (item is List) {
                  itemLen = item.length;
                }
                if (explicitTotal == null && totalBytes + itemLen > _maxBufferLength) {
                  _throwJsRangeError(
                    'Buffer.concat: maximum buffer length exceeded',
                  );
                }
                totalBytes += itemLen;
                if (explicitTotal != null && totalBytes >= explicitTotal) {
                  break;
                }
              }
              final targetLen = explicitTotal ?? totalBytes;
              if (targetLen > _maxBufferLength) {
                _throwJsRangeError(
                  'Buffer.concat: maximum buffer length exceeded',
                );
              }
              _consumeSteps(targetLen >> 6);
              final merged = <int>[];
              for (final item in list) {
                if (merged.length >= targetLen) break;
                if (item is Map && item['__gb_uint8__'] is List<int>) {
                  final bytes = item['__gb_uint8__'] as List<int>;
                  final take = math.min(bytes.length, targetLen - merged.length);
                  merged.addAll(take == bytes.length ? bytes : bytes.sublist(0, take));
                } else if (item is List) {
                  final take = math.min(item.length, targetLen - merged.length);
                  for (var i = 0; i < take; i++) {
                    merged.add(_toByte(item[i]));
                  }
                }
              }
              if (explicitTotal != null && merged.length < explicitTotal) {
                merged.addAll(List<int>.filled(explicitTotal - merged.length, 0));
              }
              return _createNodeBuffer(merged);
            }),
            'byteLength': ScriptingHostFunction.sync((a) {
              final first = a.firstOrNull;
              if (first is String) {
                final enc = a.length > 1 && a[1] != null
                    ? a[1].toString().toLowerCase()
                    : 'utf8';
                return _encodeNodeBufferString(
                  first,
                  enc,
                  methodName: 'Buffer.byteLength',
                ).length;
              }
              if (first is _ScTypedArray) return first.byteLength;
              if (first is Map) {
                if (first['__gb_uint8__'] is List<int>) {
                  return (first['__gb_uint8__'] as List<int>).length;
                }
                if (first.containsKey('__gb_data_view__')) {
                  return _toSafeInt(first['byteLength'], min: 0);
                }
                final ab = _tryExtractArrayBuffer(first);
                if (ab != null) return ab.bytes.length;
              }
              return 0;
            }),
            'isBuffer': ScriptingHostFunction.sync((a) {
              final first = a.firstOrNull;
              return first is Map &&
                  first.containsKey('__gb_uint8__') &&
                  !first.containsKey('__gb_arraybuffer__') &&
                  !first.containsKey('__gb_array_buffer__');
            }),
          },
        };
      case 'util':
        return <String, Object?>{
          'TextEncoder': _globalEnv.get('TextEncoder'),
          'TextDecoder': _globalEnv.get('TextDecoder'),
          'format': ScriptingHostFunction.sync(
            (a) => a.map((v) => _formatJsValue(v, onStep: _tickStep)).join(' '),
          ),
          'inspect': ScriptingHostFunction.sync(
            (a) => _formatJsValue(a.firstOrNull, onStep: _tickStep),
          ),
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
            return _parseQueryStringLenient(clean);
          }),
          'stringify': ScriptingHostFunction.sync((a) {
            if (a.isEmpty || a.first is! Map) return '';
            final m = a.first as Map;
            return m.entries
                .map((e) => '${Uri.encodeQueryComponent(e.key.toString())}=${Uri.encodeQueryComponent(e.value?.toString() ?? '')}')
                .join('&');
          }),
          'escape': ScriptingHostFunction.sync((a) => Uri.encodeQueryComponent(a.firstOrNull?.toString() ?? '')),
          'unescape': ScriptingHostFunction.sync((a) => _decodeQueryComponentLenient(a.firstOrNull?.toString() ?? '')),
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
        return _buildNodeStreamModule();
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
          'gzipSync': ScriptingHostFunction.sync(
            (a) => _runNodeZlibSync(a, 'zlib.gzipSync', scriptingGzipSync),
          ),
          'gunzipSync': ScriptingHostFunction.sync(
            (a) => _runNodeZlibSync(a, 'zlib.gunzipSync', scriptingGunzipSync),
          ),
          'deflateSync': ScriptingHostFunction.sync(
            (a) => _runNodeZlibSync(a, 'zlib.deflateSync', scriptingDeflateSync),
          ),
          'inflateSync': ScriptingHostFunction.sync(
            (a) => _runNodeZlibSync(a, 'zlib.inflateSync', scriptingInflateSync),
          ),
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
          final created = _createAbortSignalObject();
          return <String, Object?>{
            'signal': created.signal,
            'abort': ScriptingHostFunction.sync((a) {
              created.triggerAbort(a.firstOrNull);
              return null;
            }),
          };
        }),
      };

  static const int _kJsDateMinMs = -8640000000000000;
  static const int _kJsDateMaxMs = 8640000000000000;
  static const double _kJsDateMaxSafeIntDouble = 9007199254740991.0;

  static int? _toSafeDateInt(Object? raw) {
    final n = _jsToNumber(raw);
    if (!n.isFinite) return null;
    final truncated = n.truncateToDouble();
    if (truncated.abs() > _kJsDateMaxSafeIntDouble) return null;
    return truncated.toInt();
  }

  static DateTime? _tryFromJsMilliseconds(int ms, {bool isUtc = false}) {
    if (ms < _kJsDateMinMs || ms > _kJsDateMaxMs) return null;
    try {
      return DateTime.fromMillisecondsSinceEpoch(ms, isUtc: isUtc);
    } on ArgumentError {
      return null;
    } on UnsupportedError {
      return null;
    }
  }

  static BigInt _daysFromCivil(BigInt y, int m, BigInt d) {
    final yr = m <= 2 ? y - BigInt.one : y;
    final era = (yr >= BigInt.zero ? yr : yr - BigInt.from(399)) ~/ BigInt.from(400);
    final yoe = (yr - era * BigInt.from(400)).toInt();
    final mp = m > 2 ? m - 3 : m + 9;
    final doy = (153 * mp + 2) ~/ 5;
    final doe = yoe * 365 + yoe ~/ 4 - yoe ~/ 100 + doy;
    return era * BigInt.from(146097) +
        BigInt.from(doe) -
        BigInt.from(719468) +
        (d - BigInt.one);
  }

  static ({int year, int month, int day}) _civilFromDays(int z) {
    final shifted = z + 719468;
    final era = (shifted >= 0 ? shifted : shifted - 146096) ~/ 146097;
    final doe = shifted - era * 146097;
    final yoe = (doe - doe ~/ 1460 + doe ~/ 36524 - doe ~/ 146096) ~/ 365;
    final y = yoe + era * 400;
    final doy = doe - (365 * yoe + yoe ~/ 4 - yoe ~/ 100);
    final mp = (5 * doy + 2) ~/ 153;
    final d = doy - (153 * mp + 2) ~/ 5 + 1;
    final m = mp < 10 ? mp + 3 : mp - 9;
    return (year: m <= 2 ? y + 1 : y, month: m, day: d);
  }

  static DateTime? _tryBuildJsDateTime({
    required int year,
    required int month0,
    required int day,
    int hour = 0,
    int minute = 0,
    int second = 0,
    int millisecond = 0,
    required bool isUtc,
  }) {
    final totalMonths = BigInt.from(month0);
    final monthRem = totalMonths.remainder(BigInt.from(12)).toInt();
    final m0Norm = monthRem < 0 ? monthRem + 12 : monthRem;
    final yearCarry = (totalMonths - BigInt.from(m0Norm)) ~/ BigInt.from(12);
    final normYear = BigInt.from(year) + yearCarry;
    final days = _daysFromCivil(normYear, m0Norm + 1, BigInt.from(day));
    final dayMs = BigInt.from(86400000);
    final totalMs = days * dayMs +
        BigInt.from(hour) * BigInt.from(3600000) +
        BigInt.from(minute) * BigInt.from(60000) +
        BigInt.from(second) * BigInt.from(1000) +
        BigInt.from(millisecond);
    if (isUtc) {
      if (totalMs < BigInt.from(_kJsDateMinMs) ||
          totalMs > BigInt.from(_kJsDateMaxMs)) {
        return null;
      }
      return _tryFromJsMilliseconds(totalMs.toInt(), isUtc: true);
    }
    if (totalMs < BigInt.from(_kJsDateMinMs - 86400000) ||
        totalMs > BigInt.from(_kJsDateMaxMs + 86400000)) {
      return null;
    }
    var remMs = totalMs.remainder(dayMs).toInt();
    if (remMs < 0) remMs += 86400000;
    final exactDays = ((totalMs - BigInt.from(remMs)) ~/ dayMs).toInt();
    final civil = _civilFromDays(exactDays);
    final h = remMs ~/ 3600000;
    final min = (remMs % 3600000) ~/ 60000;
    final s = (remMs % 60000) ~/ 1000;
    final ms = remMs % 1000;
    try {
      final candidate = DateTime(
        civil.year,
        civil.month,
        civil.day,
        h,
        min,
        s,
        ms,
      );
      final msSinceEpoch = candidate.millisecondsSinceEpoch;
      if (msSinceEpoch < _kJsDateMinMs || msSinceEpoch > _kJsDateMaxMs) {
        return null;
      }
      return candidate;
    } on ArgumentError {
      return null;
    } on UnsupportedError {
      return null;
    }
  }
  static const List<String> _kJsWeekdays = <String>[
    'Sun',
    'Mon',
    'Tue',
    'Wed',
    'Thu',
    'Fri',
    'Sat',
  ];
  static const List<String> _kJsMonths = <String>[
    'Jan',
    'Feb',
    'Mar',
    'Apr',
    'May',
    'Jun',
    'Jul',
    'Aug',
    'Sep',
    'Oct',
    'Nov',
    'Dec',
  ];
  static const Map<String, int> _kJsMonthLookup = <String, int>{
    'jan': 1,
    'feb': 2,
    'mar': 3,
    'apr': 4,
    'may': 5,
    'jun': 6,
    'jul': 7,
    'aug': 8,
    'sep': 9,
    'oct': 10,
    'nov': 11,
    'dec': 12,
  };
  static final RegExp _kIsoDateOnlyRe = RegExp(r'^\d{4}-\d{2}-\d{2}$');
  static final RegExp _kHttpDateRe = RegExp(
    r'^(?:[A-Za-z]{3},\s*)?(\d{1,2})\s+([A-Za-z]{3})\s+(\d{4})\s+(\d{2}):(\d{2}):(\d{2})\s+(GMT|UTC)$',
  );

  static DateTime? _parseJsDateString(String raw) {
    final s = raw.trim();
    if (s.isEmpty) return null;
    if (_kIsoDateOnlyRe.hasMatch(s)) {
      return DateTime.tryParse('${s}T00:00:00.000Z');
    }
    final iso = DateTime.tryParse(s);
    if (iso != null) return iso;
    final httpMatch = _kHttpDateRe.firstMatch(s);
    if (httpMatch != null) {
      final day = int.tryParse(httpMatch.group(1)!);
      final mon = _kJsMonthLookup[httpMatch.group(2)!.toLowerCase()];
      final year = int.tryParse(httpMatch.group(3)!);
      final hour = int.tryParse(httpMatch.group(4)!);
      final min = int.tryParse(httpMatch.group(5)!);
      final sec = int.tryParse(httpMatch.group(6)!);
      if (day != null &&
          mon != null &&
          year != null &&
          hour != null &&
          min != null &&
          sec != null) {
        return _tryBuildJsDateTime(
          year: year,
          month0: mon - 1,
          day: day,
          hour: hour,
          minute: min,
          second: sec,
          isUtc: true,
        );
      }
    }
    return null;
  }

  static String _formatJsYear(int year) {
    if (year < 0) return '-${(-year).toString().padLeft(4, '0')}';
    return year.toString().padLeft(4, '0');
  }

  static String _formatDateToDateString(DateTime dt) {
    final local = dt.toLocal();
    final wday = _kJsWeekdays[local.weekday % 7];
    final mon = _kJsMonths[local.month - 1];
    final day = local.day.toString().padLeft(2, '0');
    final year = _formatJsYear(local.year);
    return '$wday $mon $day $year';
  }

  static String _formatDateToTimeString(DateTime dt) {
    final local = dt.toLocal();
    final hh = local.hour.toString().padLeft(2, '0');
    final mm = local.minute.toString().padLeft(2, '0');
    final ss = local.second.toString().padLeft(2, '0');
    final offsetMin = local.timeZoneOffset.inMinutes;
    final sign = offsetMin >= 0 ? '+' : '-';
    final absMin = offsetMin.abs();
    final oh = (absMin ~/ 60).toString().padLeft(2, '0');
    final om = (absMin % 60).toString().padLeft(2, '0');
    final tz = local.timeZoneName;
    final suffix = tz.isNotEmpty ? ' ($tz)' : '';
    return '$hh:$mm:$ss GMT$sign$oh$om$suffix';
  }

  static String _formatDateToString(DateTime dt) =>
      '${_formatDateToDateString(dt)} ${_formatDateToTimeString(dt)}';

  static String _formatDateToUtcString(DateTime dt) {
    final u = dt.toUtc();
    final wday = _kJsWeekdays[u.weekday % 7];
    final day = u.day.toString().padLeft(2, '0');
    final mon = _kJsMonths[u.month - 1];
    final year = _formatJsYear(u.year);
    final hh = u.hour.toString().padLeft(2, '0');
    final mm = u.minute.toString().padLeft(2, '0');
    final ss = u.second.toString().padLeft(2, '0');
    return '$wday, $day $mon $year $hh:$mm:$ss GMT';
  }

  Map<String, Object?> _wrapDate(DateTime? dt) {
    DateTime? current = dt?.toLocal();
    if (current != null) {
      final ms = current.millisecondsSinceEpoch;
      if (ms < _kJsDateMinMs || ms > _kJsDateMaxMs) {
        current = null;
      }
    }

    late final Map<String, Object?> obj;

    int? finiteInt(Object? raw) => _toSafeDateInt(raw);

    Object setCurrent(DateTime? next) {
      if (next == null) {
        current = null;
        obj['__gb_date__'] = null;
        return double.nan;
      }
      final ms = next.millisecondsSinceEpoch;
      if (ms < _kJsDateMinMs || ms > _kJsDateMaxMs) {
        current = null;
        obj['__gb_date__'] = null;
        return double.nan;
      }
      current = next.toLocal();
      obj['__gb_date__'] = current;
      return current!.millisecondsSinceEpoch;
    }

    Object setLocalComponents({
      required List<Object?> args,
      required bool allowFromInvalid,
      required DateTime? Function(DateTime base, List<int> vals) builder,
      required int maxArgs,
    }) {
      if (args.isEmpty) return setCurrent(null);
      final base = current ?? (allowFromInvalid ? DateTime(1970, 1, 1) : null);
      if (base == null) return setCurrent(null);
      final count = args.length < maxArgs ? args.length : maxArgs;
      final vals = <int>[];
      for (var i = 0; i < count; i++) {
        final v = finiteInt(args[i]);
        if (v == null) return setCurrent(null);
        vals.add(v);
      }
      return setCurrent(builder(base, vals));
    }

    Object setUtcComponents({
      required List<Object?> args,
      required bool allowFromInvalid,
      required DateTime? Function(DateTime baseUtc, List<int> vals) builder,
      required int maxArgs,
    }) {
      if (args.isEmpty) return setCurrent(null);
      final base = current?.toUtc() ?? (allowFromInvalid ? DateTime.utc(1970, 1, 1) : null);
      if (base == null) return setCurrent(null);
      final count = args.length < maxArgs ? args.length : maxArgs;
      final vals = <int>[];
      for (var i = 0; i < count; i++) {
        final v = finiteInt(args[i]);
        if (v == null) return setCurrent(null);
        vals.add(v);
      }
      return setCurrent(builder(base, vals));
    }

    obj = <String, Object?>{
      '__gb_date__': current,
      // Timestamp / primitive
      'getTime': ScriptingHostFunction.sync((_) => current?.millisecondsSinceEpoch ?? double.nan),
      'valueOf': ScriptingHostFunction.sync((_) => current?.millisecondsSinceEpoch ?? double.nan),
      'getTimezoneOffset': ScriptingHostFunction.sync(
        (_) => current == null ? double.nan : -current!.timeZoneOffset.inMinutes,
      ),
      // Local getters
      'getFullYear': ScriptingHostFunction.sync((_) => current?.year ?? double.nan),
      'getMonth': ScriptingHostFunction.sync((_) => current == null ? double.nan : current!.month - 1),
      'getDate': ScriptingHostFunction.sync((_) => current?.day ?? double.nan),
      'getDay': ScriptingHostFunction.sync((_) => current == null ? double.nan : current!.weekday % 7),
      'getHours': ScriptingHostFunction.sync((_) => current?.hour ?? double.nan),
      'getMinutes': ScriptingHostFunction.sync((_) => current?.minute ?? double.nan),
      'getSeconds': ScriptingHostFunction.sync((_) => current?.second ?? double.nan),
      'getMilliseconds': ScriptingHostFunction.sync((_) => current?.millisecond ?? double.nan),
      // UTC getters
      'getUTCFullYear': ScriptingHostFunction.sync((_) => current?.toUtc().year ?? double.nan),
      'getUTCMonth': ScriptingHostFunction.sync((_) => current == null ? double.nan : current!.toUtc().month - 1),
      'getUTCDate': ScriptingHostFunction.sync((_) => current?.toUtc().day ?? double.nan),
      'getUTCDay': ScriptingHostFunction.sync((_) => current == null ? double.nan : current!.toUtc().weekday % 7),
      'getUTCHours': ScriptingHostFunction.sync((_) => current?.toUtc().hour ?? double.nan),
      'getUTCMinutes': ScriptingHostFunction.sync((_) => current?.toUtc().minute ?? double.nan),
      'getUTCSeconds': ScriptingHostFunction.sync((_) => current?.toUtc().second ?? double.nan),
      'getUTCMilliseconds': ScriptingHostFunction.sync((_) => current?.toUtc().millisecond ?? double.nan),
      // Mutable setters (timestamp & local)
      'setTime': ScriptingHostFunction.sync((args) {
        if (args.isEmpty) return setCurrent(null);
        final ms = finiteInt(args[0]);
        if (ms == null) return setCurrent(null);
        return setCurrent(_tryFromJsMilliseconds(ms));
      }),
      'setFullYear': ScriptingHostFunction.sync(
        (args) => setLocalComponents(
          args: args,
          allowFromInvalid: true,
          maxArgs: 3,
          builder: (b, v) => _tryBuildJsDateTime(
            year: v[0],
            month0: v.length > 1 ? v[1] : b.month - 1,
            day: v.length > 2 ? v[2] : b.day,
            hour: b.hour,
            minute: b.minute,
            second: b.second,
            millisecond: b.millisecond,
            isUtc: false,
          ),
        ),
      ),
      'setMonth': ScriptingHostFunction.sync(
        (args) => setLocalComponents(
          args: args,
          allowFromInvalid: false,
          maxArgs: 2,
          builder: (b, v) => _tryBuildJsDateTime(
            year: b.year,
            month0: v[0],
            day: v.length > 1 ? v[1] : b.day,
            hour: b.hour,
            minute: b.minute,
            second: b.second,
            millisecond: b.millisecond,
            isUtc: false,
          ),
        ),
      ),
      'setDate': ScriptingHostFunction.sync(
        (args) => setLocalComponents(
          args: args,
          allowFromInvalid: false,
          maxArgs: 1,
          builder: (b, v) => _tryBuildJsDateTime(
            year: b.year,
            month0: b.month - 1,
            day: v[0],
            hour: b.hour,
            minute: b.minute,
            second: b.second,
            millisecond: b.millisecond,
            isUtc: false,
          ),
        ),
      ),
      'setHours': ScriptingHostFunction.sync(
        (args) => setLocalComponents(
          args: args,
          allowFromInvalid: false,
          maxArgs: 4,
          builder: (b, v) => _tryBuildJsDateTime(
            year: b.year,
            month0: b.month - 1,
            day: b.day,
            hour: v[0],
            minute: v.length > 1 ? v[1] : b.minute,
            second: v.length > 2 ? v[2] : b.second,
            millisecond: v.length > 3 ? v[3] : b.millisecond,
            isUtc: false,
          ),
        ),
      ),
      'setMinutes': ScriptingHostFunction.sync(
        (args) => setLocalComponents(
          args: args,
          allowFromInvalid: false,
          maxArgs: 3,
          builder: (b, v) => _tryBuildJsDateTime(
            year: b.year,
            month0: b.month - 1,
            day: b.day,
            hour: b.hour,
            minute: v[0],
            second: v.length > 1 ? v[1] : b.second,
            millisecond: v.length > 2 ? v[2] : b.millisecond,
            isUtc: false,
          ),
        ),
      ),
      'setSeconds': ScriptingHostFunction.sync(
        (args) => setLocalComponents(
          args: args,
          allowFromInvalid: false,
          maxArgs: 2,
          builder: (b, v) => _tryBuildJsDateTime(
            year: b.year,
            month0: b.month - 1,
            day: b.day,
            hour: b.hour,
            minute: b.minute,
            second: v[0],
            millisecond: v.length > 1 ? v[1] : b.millisecond,
            isUtc: false,
          ),
        ),
      ),
      'setMilliseconds': ScriptingHostFunction.sync(
        (args) => setLocalComponents(
          args: args,
          allowFromInvalid: false,
          maxArgs: 1,
          builder: (b, v) => _tryBuildJsDateTime(
            year: b.year,
            month0: b.month - 1,
            day: b.day,
            hour: b.hour,
            minute: b.minute,
            second: b.second,
            millisecond: v[0],
            isUtc: false,
          ),
        ),
      ),
      // Mutable UTC setters
      'setUTCFullYear': ScriptingHostFunction.sync(
        (args) => setUtcComponents(
          args: args,
          allowFromInvalid: true,
          maxArgs: 3,
          builder: (b, v) => _tryBuildJsDateTime(
            year: v[0],
            month0: v.length > 1 ? v[1] : b.month - 1,
            day: v.length > 2 ? v[2] : b.day,
            hour: b.hour,
            minute: b.minute,
            second: b.second,
            millisecond: b.millisecond,
            isUtc: true,
          ),
        ),
      ),
      'setUTCMonth': ScriptingHostFunction.sync(
        (args) => setUtcComponents(
          args: args,
          allowFromInvalid: false,
          maxArgs: 2,
          builder: (b, v) => _tryBuildJsDateTime(
            year: b.year,
            month0: v[0],
            day: v.length > 1 ? v[1] : b.day,
            hour: b.hour,
            minute: b.minute,
            second: b.second,
            millisecond: b.millisecond,
            isUtc: true,
          ),
        ),
      ),
      'setUTCDate': ScriptingHostFunction.sync(
        (args) => setUtcComponents(
          args: args,
          allowFromInvalid: false,
          maxArgs: 1,
          builder: (b, v) => _tryBuildJsDateTime(
            year: b.year,
            month0: b.month - 1,
            day: v[0],
            hour: b.hour,
            minute: b.minute,
            second: b.second,
            millisecond: b.millisecond,
            isUtc: true,
          ),
        ),
      ),
      'setUTCHours': ScriptingHostFunction.sync(
        (args) => setUtcComponents(
          args: args,
          allowFromInvalid: false,
          maxArgs: 4,
          builder: (b, v) => _tryBuildJsDateTime(
            year: b.year,
            month0: b.month - 1,
            day: b.day,
            hour: v[0],
            minute: v.length > 1 ? v[1] : b.minute,
            second: v.length > 2 ? v[2] : b.second,
            millisecond: v.length > 3 ? v[3] : b.millisecond,
            isUtc: true,
          ),
        ),
      ),
      'setUTCMinutes': ScriptingHostFunction.sync(
        (args) => setUtcComponents(
          args: args,
          allowFromInvalid: false,
          maxArgs: 3,
          builder: (b, v) => _tryBuildJsDateTime(
            year: b.year,
            month0: b.month - 1,
            day: b.day,
            hour: b.hour,
            minute: v[0],
            second: v.length > 1 ? v[1] : b.second,
            millisecond: v.length > 2 ? v[2] : b.millisecond,
            isUtc: true,
          ),
        ),
      ),
      'setUTCSeconds': ScriptingHostFunction.sync(
        (args) => setUtcComponents(
          args: args,
          allowFromInvalid: false,
          maxArgs: 2,
          builder: (b, v) => _tryBuildJsDateTime(
            year: b.year,
            month0: b.month - 1,
            day: b.day,
            hour: b.hour,
            minute: b.minute,
            second: v[0],
            millisecond: v.length > 1 ? v[1] : b.millisecond,
            isUtc: true,
          ),
        ),
      ),
      'setUTCMilliseconds': ScriptingHostFunction.sync(
        (args) => setUtcComponents(
          args: args,
          allowFromInvalid: false,
          maxArgs: 1,
          builder: (b, v) => _tryBuildJsDateTime(
            year: b.year,
            month0: b.month - 1,
            day: b.day,
            hour: b.hour,
            minute: b.minute,
            second: b.second,
            millisecond: v[0],
            isUtc: true,
          ),
        ),
      ),
      // Formatting & serialization
      'toISOString': ScriptingHostFunction.sync((_) {
        if (current == null) {
          throw _JsThrown(const <String, Object?>{
            '__gb_error__': true,
            'name': 'RangeError',
            'message': 'Invalid time value',
          });
        }
        return current!.toUtc().toIso8601String();
      }),
      'toJSON': ScriptingHostFunction.sync(
        (_) => current?.toUtc().toIso8601String(),
      ),
      'toUTCString': ScriptingHostFunction.sync(
        (_) => current == null ? 'Invalid Date' : _formatDateToUtcString(current!),
      ),
      'toGMTString': ScriptingHostFunction.sync(
        (_) => current == null ? 'Invalid Date' : _formatDateToUtcString(current!),
      ),
      'toDateString': ScriptingHostFunction.sync(
        (_) => current == null ? 'Invalid Date' : _formatDateToDateString(current!),
      ),
      'toTimeString': ScriptingHostFunction.sync(
        (_) => current == null ? 'Invalid Date' : _formatDateToTimeString(current!),
      ),
      'toString': ScriptingHostFunction.sync(
        (_) => current == null ? 'Invalid Date' : _formatDateToString(current!),
      ),
      'toLocaleTimeString': ScriptingHostFunction.sync((_) {
        if (current == null) return 'Invalid Date';
        return '${current!.hour.toString().padLeft(2, '0')}:${current!.minute.toString().padLeft(2, '0')}:${current!.second.toString().padLeft(2, '0')}';
      }),
      'toLocaleDateString': ScriptingHostFunction.sync((_) {
        if (current == null) return 'Invalid Date';
        return '${current!.year}-${current!.month.toString().padLeft(2, '0')}-${current!.day.toString().padLeft(2, '0')}';
      }),
      'toLocaleString': ScriptingHostFunction.sync((_) {
        if (current == null) return 'Invalid Date';
        return '${current!.year}-${current!.month.toString().padLeft(2, '0')}-${current!.day.toString().padLeft(2, '0')} '
            '${current!.hour.toString().padLeft(2, '0')}:${current!.minute.toString().padLeft(2, '0')}:${current!.second.toString().padLeft(2, '0')}';
      }),
    };
    return obj;
  }

  /// Iterates a JS string by Unicode code points (preserving surrogate pairs
  /// and lone surrogates in order) per ECMA-262 `%StringIteratorPrototype%`,
  /// bounded by [_maxArrayLength] and engine step accounting.
  List<Object?> _iterateStringCodePoints(
    String s, {
    String methodName = 'String[Symbol.iterator]',
  }) =>
      _iterateStringCodePointsBounded(
        s,
        maxLength: _maxArrayLength,
        consumeSteps: _consumeSteps,
        methodName: methodName,
      );

  static List<Object?> _iterateStringCodePointsBounded(
    String s, {
    int? maxLength = _maxArrayLength,
    void Function(int)? consumeSteps,
    String methodName = 'String[Symbol.iterator]',
  }) {
    consumeSteps?.call(1);
    if (s.isEmpty) return <Object?>[];
    final len = s.length;
    if (maxLength != null && (len + 1) ~/ 2 > maxLength) {
      _throwJsRangeError('$methodName: maximum array length exceeded');
    }
    final out = <Object?>[];
    var i = 0;
    while (i < len) {
      if (maxLength != null && out.length >= maxLength) {
        _throwJsRangeError('$methodName: maximum array length exceeded');
      }
      if ((out.length & 0xF) == 0) {
        consumeSteps?.call(1);
      }
      final first = s.codeUnitAt(i);
      if (first >= 0xD800 && first <= 0xDBFF && i + 1 < len) {
        final second = s.codeUnitAt(i + 1);
        if (second >= 0xDC00 && second <= 0xDFFF) {
          out.add(s.substring(i, i + 2));
          i += 2;
          continue;
        }
      }
      out.add(s[i]);
      i += 1;
    }
    return out;
  }

  static List<Object?>? _extractIterable(Object? raw) {
    if (raw == null) return null;
    if (raw is List) return raw.cast<Object?>();
    if (raw is Map) {
      if (raw['__gb_map__'] is Map<Object?, Object?>) {
        final m = raw['__gb_map__'] as Map<Object?, Object?>;
        return [for (final e in m.entries) <Object?>[_denormalizeMapKey(e.key), e.value]];
      }
      if (raw['__gb_set__'] is Set<Object?>) {
        return [for (final k in raw['__gb_set__'] as Set<Object?>) _denormalizeMapKey(k)];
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
      final iterMethod = raw['Symbol(Symbol.iterator)'];
      if (iterMethod is ScriptingCallable) {
        final iterator = iterMethod.callSync(const [], thisObj: raw);
        if (iterator is Map && iterator['next'] is ScriptingCallable) {
          final nextFn = iterator['next'] as ScriptingCallable;
          final out = <Object?>[];
          var guard = 0;
          while (guard++ < 100000) {
            final step = nextFn.callSync(const [], thisObj: iterator);
            if (step is! Map || _isTruthy(step['done'])) break;
            out.add(step['value']);
          }
          return out;
        }
      }
    }
    return null;
  }

  /// Creates a case-insensitive Web/Scripting-standard `Headers` JS object.
  static Map<String, Object?> createJsHeaders([Object? init]) {
    final store = <String, String>{};
    final setCookies = <String>[];

    void appendEntry(String rawKey, Object? rawVal) {
      final k = rawKey.toLowerCase();
      final v = _toJsString(rawVal);
      if (k == 'set-cookie') {
        setCookies.add(v);
      }
      store[k] = store.containsKey(k) ? '${store[k]}, $v' : v;
    }

    if (init is Map) {
      if (init['__gb_headers__'] is Map<String, String>) {
        store.addAll(init['__gb_headers__'] as Map<String, String>);
        if (init['__gb_set_cookies__'] is List<String>) {
          setCookies.addAll(init['__gb_set_cookies__'] as List<String>);
        } else if (store.containsKey('set-cookie')) {
          setCookies.add(store['set-cookie']!);
        }
      } else {
        init.forEach((k, v) {
          final ks = k.toString();
          if (!ks.startsWith('__gb_') && v is! ScriptingCallable) {
            final kl = ks.toLowerCase();
            final vs = _toJsString(v);
            store[kl] = vs;
            if (kl == 'set-cookie') {
              setCookies
                ..clear()
                ..add(vs);
            }
          }
        });
      }
    } else if (init is List) {
      for (final row in init) {
        if (row is List && row.length >= 2) {
          appendEntry(row[0].toString(), row[1]);
        }
      }
    }

    late final Map<String, Object?> obj;
    obj = <String, Object?>{
      '__gb_headers__': store,
      '__gb_set_cookies__': setCookies,
      'get': ScriptingHostFunction.sync((a) {
        final k = a.firstOrNull?.toString().toLowerCase() ?? '';
        return store[k];
      }),
      'getSetCookie': ScriptingHostFunction.sync((_) => List<Object?>.from(setCookies)),
      'has': ScriptingHostFunction.sync((a) {
        final k = a.firstOrNull?.toString().toLowerCase() ?? '';
        return store.containsKey(k);
      }),
      'set': ScriptingHostFunction.sync((a) {
        if (a.isNotEmpty) {
          final k = a[0].toString().toLowerCase();
          final v = a.length > 1 ? _toJsString(a[1]) : '';
          store[k] = v;
          if (k == 'set-cookie') {
            setCookies
              ..clear()
              ..add(v);
          }
        }
        return null;
      }),
      'append': ScriptingHostFunction.sync((a) {
        if (a.isNotEmpty) {
          final k = a[0].toString().toLowerCase();
          final v = a.length > 1 ? _toJsString(a[1]) : '';
          appendEntry(k, v);
        }
        return null;
      }),
      'delete': ScriptingHostFunction.sync((a) {
        if (a.isNotEmpty) {
          final k = a[0].toString().toLowerCase();
          store.remove(k);
          if (k == 'set-cookie') {
            setCookies.clear();
          }
        }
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

  static List<int>? _tryExtractByteList(Object? raw) {
    if (raw is List<int>) return raw;
    if (raw is List) {
      return <int>[for (final v in raw) _toByte(v)];
    }
    return null;
  }

  static List<int>? _extractBufferSourceBytes(Object? raw) {
    if (raw == null) return null;
    if (raw is _ScTypedArray) return raw.viewBytes;
    if (raw is Map) {
      if (raw.containsKey('__gb_data_view__')) {
        List<int>? baseBytes = _tryExtractByteList(raw['__gb_data_view__']);
        baseBytes ??= _extractBufferSourceBytes(raw['buffer']);
        if (baseBytes == null) return const <int>[];
        final offset = raw['byteOffset'] != null
            ? _toSafeInt(raw['byteOffset'], min: 0, max: baseBytes.length)
            : 0;
        final length = raw['byteLength'] != null
            ? _toSafeInt(raw['byteLength'], min: 0, max: baseBytes.length - offset)
            : baseBytes.length - offset;
        return baseBytes.sublist(offset, offset + length);
      }
      if (raw.containsKey('__gb_array_buffer__')) {
        final ab = _tryExtractByteList(raw['__gb_array_buffer__']);
        if (ab != null) return ab;
        if (raw['__gb_uint8__'] is List<int>) {
          return raw['__gb_uint8__'] as List<int>;
        }
      }
      if (raw.containsKey('__gb_arraybuffer__')) {
        final ab = _tryExtractByteList(raw['__gb_arraybuffer__']);
        if (ab != null) return ab;
        if (raw['__gb_uint8__'] is List<int>) {
          return raw['__gb_uint8__'] as List<int>;
        }
      }
      if (raw['__gb_uint8__'] is List<int>) {
        return raw['__gb_uint8__'] as List<int>;
      }
    }
    final iter = _extractIterable(raw);
    if (iter == null) return null;
    return <int>[for (final b in iter) _toByte(b)];
  }

  static List<int> _extractBodyBytes(Object? rawBody) {
    if (rawBody == null) return const <int>[];
    if (rawBody is _ScTypedArray) {
      return List<int>.from(rawBody.viewBytes);
    }
    if (rawBody is Map && rawBody.containsKey('__gb_data_view__')) {
      final dvBytes = _extractBufferSourceBytes(rawBody);
      if (dvBytes != null) return List<int>.from(dvBytes);
    }
    if (rawBody is Map && rawBody['__gb_uint8__'] is List<int>) {
      return List<int>.from(rawBody['__gb_uint8__'] as List<int>);
    }
    if (rawBody is Map &&
        (rawBody.containsKey('__gb_arraybuffer__') ||
            rawBody.containsKey('__gb_array_buffer__'))) {
      final ab = _tryExtractByteList(
        rawBody['__gb_arraybuffer__'] ?? rawBody['__gb_array_buffer__'],
      );
      if (ab != null) return List<int>.from(ab);
    }
    if (rawBody is Map && rawBody['__gb_blob__'] is List<int>) {
      return List<int>.from(rawBody['__gb_blob__'] as List<int>);
    }
    if (rawBody is Map &&
        rawBody.containsKey('__gb_usp__') &&
        rawBody['toString'] is ScriptingCallable) {
      final s = (rawBody['toString'] as ScriptingCallable).callSync(const <Object?>[])?.toString() ?? '';
      return utf8.encode(s);
    }
    if (rawBody is List<int>) {
      return List<int>.from(rawBody);
    }
    return utf8.encode(_toJsString(rawBody));
  }

  Map<String, Object?> _createJsBlob(List<Object?> args) {
    final parts = args.isNotEmpty && args[0] is List ? args[0] as List : const <Object?>[];
    final opts = args.length > 1 && args[1] is Map ? args[1] as Map : const <String, Object?>{};
    final bytes = <int>[];
    for (final p in parts) {
      if (p is String) {
        bytes.addAll(utf8.encode(p));
      } else if (p is _ScTypedArray) {
        bytes.addAll(p.viewBytes);
      } else if (p is Map && p.containsKey('__gb_data_view__')) {
        final dvBytes = _extractBufferSourceBytes(p);
        if (dvBytes != null) bytes.addAll(dvBytes);
      } else if (p is Map && p['__gb_uint8__'] is List<int>) {
        bytes.addAll(p['__gb_uint8__'] as List<int>);
      } else if (p is Map &&
          (p.containsKey('__gb_arraybuffer__') ||
              p.containsKey('__gb_array_buffer__'))) {
        final ab = _tryExtractByteList(
          p['__gb_arraybuffer__'] ?? p['__gb_array_buffer__'],
        );
        if (ab != null) bytes.addAll(ab);
      } else if (p is Map && p['__gb_blob__'] is List<int>) {
        bytes.addAll(p['__gb_blob__'] as List<int>);
      } else if (p is List<int>) {
        bytes.addAll(p);
      } else if (p != null) {
        bytes.addAll(utf8.encode(_toJsString(p)));
      }
    }
    final mime = (opts['type']?.toString() ?? '').toLowerCase();
    return <String, Object?>{
      '__gb_blob__': bytes,
      'size': bytes.length,
      'type': mime,
      'text': ScriptingHostFunction.async((_) async => utf8.decode(bytes, allowMalformed: true)),
      'bytes': ScriptingHostFunction.async((_) async => _createUint8Array(bytes)),
      'arrayBuffer': ScriptingHostFunction.async(
        (_) async => createJsArrayBuffer(bytes, consumeSteps: _consumeSteps),
      ),
      'stream': ScriptingHostFunction.sync((_) => createReadableStreamFromBytes(bytes)),
      'slice': ScriptingHostFunction.sync((a) {
        final len = bytes.length;
        int clampOffset(Object? raw, int fallback) {
          if (raw == null) return fallback;
          final n = _jsToNumber(raw);
          if (n.isNaN) return 0;
          if (n == double.infinity) return len;
          if (n == double.negativeInfinity) return 0;
          final i = n.truncate();
          return i < 0 ? (len + i).clamp(0, len) : i.clamp(0, len);
        }

        final s = clampOffset(a.isNotEmpty ? a[0] : null, 0);
        var e = clampOffset(a.length > 1 ? a[1] : null, len);
        if (e < s) e = s;
        final sliceType = a.length > 2 && a[2] != null ? a[2].toString().toLowerCase() : '';
        return _createJsBlob([
          <Object?>[_createUint8Array(bytes.sublist(s, e))],
          <String, Object?>{'type': sliceType},
        ]);
      }),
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
    final bytes = _extractBodyBytes(body);
    final textBody = utf8.decode(bytes, allowMalformed: true);
    late final Map<String, Object?> req;
    req = <String, Object?>{
      '__gb_request__': true,
      'url': url,
      'method': method,
      'headers': headers,
      'body': body,
      'signal': signal,
      'text': ScriptingHostFunction.async((_) async => textBody),
      'json': ScriptingHostFunction.async((_) async => jsonDecode(textBody)),
      'bytes': ScriptingHostFunction.async((_) async => _createUint8Array(bytes)),
      'arrayBuffer': ScriptingHostFunction.async(
        (_) async => createJsArrayBuffer(bytes, consumeSteps: _consumeSteps),
      ),
      'blob': ScriptingHostFunction.async((_) async {
        final headerType = (headers['get'] as ScriptingCallable).callSync(['content-type'])?.toString();
        final blobType = headerType ??
            (body is Map && body.containsKey('__gb_blob__') ? (body['type']?.toString() ?? '') : '');
        return _createJsBlob([
          <Object?>[_createUint8Array(bytes)],
          <String, Object?>{'type': blobType},
        ]);
      }),
      'clone': ScriptingHostFunction.sync((_) => _createJsRequest([req])),
    };
    return req;
  }

  Map<String, Object?> _createJsResponse(List<Object?> args) {
    final rawBody = args.isNotEmpty ? args[0] : '';
    final init = args.length > 1 && args[1] is Map
        ? Map<String, Object?>.from(args[1] as Map)
        : const <String, Object?>{};
    final status = init['status'] != null ? _toSafeInt(init['status'], fallback: 200) : 200;
    final statusText = init['statusText']?.toString() ?? (status >= 200 && status < 300 ? 'OK' : '');
    final type = init['type']?.toString() ?? 'default';
    final headers = createJsHeaders(init['headers']);
    final bytes = _extractBodyBytes(rawBody);
    final textBody = utf8.decode(bytes, allowMalformed: true);
    Map<String, Object?>? cachedBodyStream =
        rawBody is Map<String, Object?> && rawBody['__gb_stream__'] == 'ReadableStream'
            ? rawBody
            : null;
    late final Map<String, Object?> resp;
    resp = <String, Object?>{
      '__gb_response__': true,
      '__gb_getters__': <String, ScriptingCallable>{
        'body': ScriptingHostFunction.sync(
          (_) => cachedBodyStream ??= createReadableStreamFromBytes(bytes),
        ),
      },
      'type': type,
      'ok': status >= 200 && status < 300,
      'status': status,
      'statusText': statusText,
      'url': init['url']?.toString() ?? '',
      'headers': headers,
      'text': ScriptingHostFunction.async((_) async => textBody),
      'json': ScriptingHostFunction.async((_) async => jsonDecode(textBody)),
      'bytes': ScriptingHostFunction.async((_) async => _createUint8Array(bytes)),
      'arrayBuffer': ScriptingHostFunction.async(
        (_) async => createJsArrayBuffer(bytes, consumeSteps: _consumeSteps),
      ),
      'blob': ScriptingHostFunction.async((_) async => _createJsBlob([
            <Object?>[_createUint8Array(bytes)],
            <String, Object?>{
              'type': (headers['get'] as ScriptingCallable).callSync(['content-type']) ?? '',
            },
          ])),
      'clone': ScriptingHostFunction.sync((_) => _createJsResponse([
            _createUint8Array(bytes),
            <String, Object?>{
              'status': status,
              'statusText': statusText,
              'type': type,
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
          'code': a.isNotEmpty ? _toSafeInt(a[0], fallback: 1000) : 1000,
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

  Object? _deepCloneValue(Object? v) {
    const maxDepth = 128;
    const maxNodes = 65536;
    final seen = Map<Object, Object>.identity();
    var nodeCount = 0;

    Object? clone(Object? value, int depth) {
      if (value == null || value is bool || value is num || value is String) {
        return value;
      }
      final existing = seen[value];
      if (existing != null) return existing;
      if (depth > maxDepth) {
        _throwJsRangeError('structuredClone: maximum clone depth exceeded');
      }
      nodeCount++;
      if (nodeCount > maxNodes) {
        _throwJsRangeError('structuredClone: maximum clone node limit exceeded');
      }
      if (value is _ScRegExp) {
        final copy = _ScRegExp(value.source, value.flags);
        seen[value] = copy;
        return copy;
      }
      if (value is RegExp) {
        final copy = RegExp(
          value.pattern,
          multiLine: value.isMultiLine,
          caseSensitive: value.isCaseSensitive,
          unicode: value.isUnicode,
          dotAll: value.isDotAll,
        );
        seen[value] = copy;
        return copy;
      }
      if (value is DateTime) {
        final copy = DateTime.fromMicrosecondsSinceEpoch(
          value.microsecondsSinceEpoch,
          isUtc: value.isUtc,
        );
        seen[value] = copy;
        return copy;
      }
      if (value is _ScTypedArray) {
        _consumeSteps(1 + (value.length >> 6));
        final cloned = value.clone(consumeSteps: _consumeSteps);
        seen[value] = cloned;
        return cloned;
      }
      if (value is List) {
        final out = <Object?>[];
        seen[value] = out;
        var idx = 0;
        for (final e in value) {
          if ((idx++ & 0x3F) == 0) _consumeSteps(1);
          out.add(clone(e, depth + 1));
        }
        return out;
      }
      if (value is Map) {
        if (value.containsKey('__gb_date__')) {
          final rawDt = value['__gb_date__'];
          final dtCopy = rawDt is DateTime
              ? DateTime.fromMillisecondsSinceEpoch(
                  rawDt.millisecondsSinceEpoch,
                  isUtc: rawDt.isUtc,
                )
              : null;
          final clonedDate = _wrapDate(dtCopy);
          seen[value] = clonedDate;
          return clonedDate;
        }
        if (value.containsKey('__gb_arraybuffer__') ||
            value.containsKey('__gb_array_buffer__')) {
          final ab = _tryExtractArrayBuffer(value, consumeSteps: _consumeSteps);
          final srcBytes = ab?.bytes ?? Uint8List(0);
          _consumeSteps(1 + (srcBytes.length >> 6));
          final copy = Uint8List.fromList(srcBytes);
          final clonedAb = _createArrayBufferObject(copy, consumeSteps: _consumeSteps);
          seen[value] = clonedAb;
          return clonedAb;
        }
        if (value.containsKey('__gb_data_view__')) {
          final sliceBytes = _extractBufferSourceBytes(value) ?? const <int>[];
          _consumeSteps(1 + (sliceBytes.length >> 6));
          final copy = Uint8List.fromList(sliceBytes);
          final clonedAb = _createArrayBufferObject(copy, consumeSteps: _consumeSteps);
          final clonedDv = _createDataViewObject(copy, clonedAb, 0, copy.length);
          seen[value] = clonedDv;
          return clonedDv;
        }
        if (value['__gb_uint8__'] is List<int>) {
          final rawBytes = value['__gb_uint8__'] as List<int>;
          final isClamped = value['__gb_uint8_clamped__'] == true;
          final clonedTyped = createJsUint8Array(
            List<int>.from(rawBytes),
            clamped: isClamped,
            consumeSteps: _consumeSteps,
          );
          seen[value] = clonedTyped;
          return clonedTyped;
        }
        if (value['__gb_map__'] is Map<Object?, Object?>) {
          final srcStore = value['__gb_map__'] as Map<Object?, Object?>;
          if (srcStore.length > _maxArrayLength) {
            _throwJsRangeError('structuredClone: maximum Map size exceeded');
          }
          final clonedMap = _createJsMap(null);
          seen[value] = clonedMap;
          final dstStore = clonedMap['__gb_map__'] as Map<Object?, Object?>;
          var idx = 0;
          for (final entry in srcStore.entries) {
            if ((idx++ & 0x1F) == 0) _consumeSteps(1);
            nodeCount++;
            if (nodeCount > maxNodes) {
              _throwJsRangeError('structuredClone: maximum clone node limit exceeded');
            }
            final origKey = _denormalizeMapKey(entry.key);
            final clonedKey = _normalizeMapKey(clone(origKey, depth + 1));
            if (!dstStore.containsKey(clonedKey) && dstStore.length >= _maxArrayLength) {
              _throwJsRangeError('structuredClone: maximum Map size exceeded');
            }
            dstStore[clonedKey] = clone(entry.value, depth + 1);
          }
          return clonedMap;
        }
        if (value['__gb_set__'] is Set<Object?>) {
          final srcSet = value['__gb_set__'] as Set<Object?>;
          if (srcSet.length > _maxArrayLength) {
            _throwJsRangeError('structuredClone: maximum Set size exceeded');
          }
          final clonedSet = _createJsSet(null);
          seen[value] = clonedSet;
          final dstSet = clonedSet['__gb_set__'] as Set<Object?>;
          var idx = 0;
          for (final rawItem in srcSet) {
            if ((idx++ & 0x1F) == 0) _consumeSteps(1);
            nodeCount++;
            if (nodeCount > maxNodes) {
              _throwJsRangeError('structuredClone: maximum clone node limit exceeded');
            }
            final origItem = _denormalizeMapKey(rawItem);
            final clonedItem = _normalizeMapKey(clone(origItem, depth + 1));
            if (!dstSet.contains(clonedItem)) {
              if (dstSet.length >= _maxArrayLength) {
                _throwJsRangeError('structuredClone: maximum Set size exceeded');
              }
              dstSet.add(clonedItem);
            }
          }
          return clonedSet;
        }
        final out = <String, Object?>{};
        seen[value] = out;
        var idx = 0;
        for (final e in value.entries) {
          if ((idx++ & 0x3F) == 0) _consumeSteps(1);
          out[e.key.toString()] = clone(e.value, depth + 1);
        }
        return out;
      }
      return value;
    }

    return clone(v, 0);
  }

  Map<String, Object?> _createJsMap(Object? init) {
    _consumeSteps(1);
    final store = <Object?, Object?>{};
    void setEntry(Object? rawKey, Object? rawVal, String methodName) {
      final key = _normalizeMapKey(rawKey);
      if (!store.containsKey(key) && store.length >= _maxArrayLength) {
        _throwJsRangeError('$methodName: maximum Map size exceeded');
      }
      store[key] = rawVal;
    }

    if (init != null) {
      final items = _extractIterable(init) ?? (init is String ? _iterateStringCodePoints(init) : null);
      if (items == null) {
        _throwJsTypeError('Map constructor argument is not iterable');
      }
      for (var i = 0; i < items.length; i++) {
        if ((i & 0x3F) == 0) _consumeSteps(1);
        final entry = items[i];
        if (entry == null || entry is num || entry is bool || entry is String) {
          _throwJsTypeError('Iterator value is not an entry object');
        }
        final Object? rawKey;
        final Object? rawVal;
        if (entry is List) {
          rawKey = entry.isNotEmpty ? entry[0] : null;
          rawVal = entry.length > 1 ? entry[1] : null;
        } else {
          rawKey = _getProperty(entry, '0');
          rawVal = _getProperty(entry, '1');
        }
        setEntry(rawKey, rawVal, 'Map');
      }
    }
    late final Map<String, Object?> obj;
    obj = <String, Object?>{
      '__gb_map__': store,
      'get': ScriptingHostFunction.sync((a) {
        _consumeSteps(1);
        return store[_normalizeMapKey(a.firstOrNull)];
      }),
      'set': ScriptingHostFunction.sync((a) {
        _consumeSteps(1);
        setEntry(a.firstOrNull, a.length > 1 ? a[1] : null, 'Map.prototype.set');
        return obj;
      }),
      'has': ScriptingHostFunction.sync((a) {
        _consumeSteps(1);
        return store.containsKey(_normalizeMapKey(a.firstOrNull));
      }),
      'delete': ScriptingHostFunction.sync((a) {
        _consumeSteps(1);
        final key = _normalizeMapKey(a.firstOrNull);
        if (!store.containsKey(key)) return false;
        store.remove(key);
        return true;
      }),
      'clear': ScriptingHostFunction.sync((_) {
        _consumeSteps(1);
        store.clear();
        return null;
      }),
      'keys': ScriptingHostFunction.sync((_) {
        _consumeSteps(1 + (store.length >> 5));
        return [for (final k in store.keys) _denormalizeMapKey(k)];
      }),
      'values': ScriptingHostFunction.sync((_) {
        _consumeSteps(1 + (store.length >> 5));
        return store.values.toList();
      }),
      'entries': ScriptingHostFunction.sync((_) {
        _consumeSteps(1 + (store.length >> 5));
        return [
          for (final e in store.entries) <Object?>[_denormalizeMapKey(e.key), e.value],
        ];
      }),
      'forEach': ScriptingHostFunction.sync((a) {
        _consumeSteps(1);
        final fn = _requireCallable(a.firstOrNull, 'Map.prototype.forEach');
        final thisArg = a.length > 1 ? a[1] : null;
        final snapshot = List<MapEntry<Object?, Object?>>.of(store.entries);
        for (var i = 0; i < snapshot.length; i++) {
          if ((i & 0x1F) == 0) _consumeSteps(1);
          final e = snapshot[i];
          fn.callSync([e.value, _denormalizeMapKey(e.key), obj], thisObj: thisArg);
        }
        return null;
      }),
    };
    return obj;
  }

  ({Object other, double size, ScriptingCallable hasFn, ScriptingCallable keysFn}) _getSetRecord(
    Object? other,
  ) {
    if (other == null || other is num || other is bool || other is String) {
      _throwJsTypeError('Set operation argument must be a set-like object');
    }
    final rawSize = _getProperty(other, 'size');
    final numSize = _jsToNumber(rawSize);
    if (numSize.isNaN) {
      _throwJsTypeError('Set-like size is not a valid number');
    }
    final intSize = numSize.isInfinite ? numSize.toDouble() : numSize.truncateToDouble();
    if (intSize < 0) {
      throw _JsThrown(const <String, Object?>{
        '__gb_error__': true,
        'name': 'RangeError',
        'message': 'Set-like size must be non-negative',
      });
    }
    final hasFn = _asCallable(_getProperty(other, 'has'));
    if (hasFn == null) {
      _throwJsTypeError('Set-like object must have a callable has method');
    }
    final keysFn = _asCallable(_getProperty(other, 'keys'));
    if (keysFn == null) {
      _throwJsTypeError('Set-like object must have a callable keys method');
    }
    return (other: other, size: intSize, hasFn: hasFn, keysFn: keysFn);
  }

  List<Object?> _extractSetLikeKeys(Object other, ScriptingCallable keysFn) {
    _consumeSteps(1);
    final iter = keysFn.callSync(const [], thisObj: other);
    if (iter is Map) {
      final nextFn = _asCallable(iter['next']);
      if (nextFn != null) {
        final out = <Object?>[];
        var guard = 0;
        while (true) {
          if ((guard++ & 0x1F) == 0) _consumeSteps(1);
          final step = nextFn.callSync(const [], thisObj: iter);
          if (step is! Map || _isTruthy(step['done'])) break;
          if (out.length >= _maxArrayLength) {
            _throwJsRangeError('Set: maximum Set size exceeded');
          }
          out.add(step['value']);
        }
        return out;
      }
    }
    final extracted = _extractIterable(iter) ??
        (iter is String ? _iterateStringCodePoints(iter) : null);
    if (extracted != null) {
      if (extracted.length > _maxArrayLength) {
        _throwJsRangeError('Set: maximum Set size exceeded');
      }
      _consumeSteps(extracted.length >> 5);
      return extracted;
    }
    _throwJsTypeError('Set-like keys() did not return an iterator');
  }

  Map<String, Object?> _createJsSet(Object? init) {
    _consumeSteps(1);
    final store = <Object?>{};
    void addItem(Object? val, String methodName) {
      final key = _normalizeMapKey(val);
      if (!store.contains(key)) {
        if (store.length >= _maxArrayLength) {
          _throwJsRangeError('$methodName: maximum Set size exceeded');
        }
        store.add(key);
      }
    }

    if (init != null) {
      final initial = _extractIterable(init) ?? (init is String ? _iterateStringCodePoints(init) : null);
      if (initial == null) {
        _throwJsTypeError('Set constructor argument is not iterable');
      }
      for (var i = 0; i < initial.length; i++) {
        if ((i & 0x3F) == 0) _consumeSteps(1);
        addItem(initial[i], 'Set');
      }
    }
    late final Map<String, Object?> obj;
    obj = <String, Object?>{
      '__gb_set__': store,
      'add': ScriptingHostFunction.sync((a) {
        _consumeSteps(1);
        addItem(a.firstOrNull, 'Set.prototype.add');
        return obj;
      }),
      'has': ScriptingHostFunction.sync((a) {
        _consumeSteps(1);
        return store.contains(_normalizeMapKey(a.firstOrNull));
      }),
      'delete': ScriptingHostFunction.sync((a) {
        _consumeSteps(1);
        return store.remove(_normalizeMapKey(a.firstOrNull));
      }),
      'clear': ScriptingHostFunction.sync((_) {
        _consumeSteps(1);
        store.clear();
        return null;
      }),
      'keys': ScriptingHostFunction.sync((_) {
        _consumeSteps(1 + (store.length >> 5));
        return [for (final k in store) _denormalizeMapKey(k)];
      }),
      'values': ScriptingHostFunction.sync((_) {
        _consumeSteps(1 + (store.length >> 5));
        return [for (final k in store) _denormalizeMapKey(k)];
      }),
      'entries': ScriptingHostFunction.sync((_) {
        _consumeSteps(1 + (store.length >> 5));
        return [
          for (final k in store)
            <Object?>[_denormalizeMapKey(k), _denormalizeMapKey(k)],
        ];
      }),
      'forEach': ScriptingHostFunction.sync((a) {
        _consumeSteps(1);
        final fn = _requireCallable(a.firstOrNull, 'Set.prototype.forEach');
        final thisArg = a.length > 1 ? a[1] : null;
        final snapshot = List<Object?>.of(store);
        for (var i = 0; i < snapshot.length; i++) {
          if ((i & 0x1F) == 0) _consumeSteps(1);
          final v = _denormalizeMapKey(snapshot[i]);
          fn.callSync([v, v, obj], thisObj: thisArg);
        }
        return null;
      }),
      'union': ScriptingHostFunction.sync((a) {
        _consumeSteps(1 + (store.length >> 5));
        final rec = _getSetRecord(a.firstOrNull);
        final result = _createJsSet(null);
        final resultStore = result['__gb_set__'] as Set<Object?>;
        resultStore.addAll(store);
        final otherKeys = _extractSetLikeKeys(rec.other, rec.keysFn);
        for (var i = 0; i < otherKeys.length; i++) {
          if ((i & 0x1F) == 0) _consumeSteps(1);
          final key = _normalizeMapKey(otherKeys[i]);
          if (!resultStore.contains(key)) {
            if (resultStore.length >= _maxArrayLength) {
              _throwJsRangeError('Set.prototype.union: maximum Set size exceeded');
            }
            resultStore.add(key);
          }
        }
        return result;
      }),
      'intersection': ScriptingHostFunction.sync((a) {
        _consumeSteps(1);
        final rec = _getSetRecord(a.firstOrNull);
        final result = _createJsSet(null);
        final resultStore = result['__gb_set__'] as Set<Object?>;
        if (store.length <= rec.size) {
          final snapshot = List<Object?>.of(store);
          for (var i = 0; i < snapshot.length; i++) {
            if ((i & 0x1F) == 0) _consumeSteps(1);
            final k = snapshot[i];
            final v = _denormalizeMapKey(k);
            if (_isTruthy(rec.hasFn.callSync([v], thisObj: rec.other))) {
              resultStore.add(k);
            }
          }
        } else {
          final otherKeys = _extractSetLikeKeys(rec.other, rec.keysFn);
          for (var i = 0; i < otherKeys.length; i++) {
            if ((i & 0x1F) == 0) _consumeSteps(1);
            final key = _normalizeMapKey(otherKeys[i]);
            if (store.contains(key)) {
              resultStore.add(key);
            }
          }
        }
        return result;
      }),
      'difference': ScriptingHostFunction.sync((a) {
        _consumeSteps(1 + (store.length >> 5));
        final rec = _getSetRecord(a.firstOrNull);
        final result = _createJsSet(null);
        final resultStore = result['__gb_set__'] as Set<Object?>;
        resultStore.addAll(store);
        if (store.length <= rec.size) {
          final snapshot = List<Object?>.of(store);
          for (var i = 0; i < snapshot.length; i++) {
            if ((i & 0x1F) == 0) _consumeSteps(1);
            final k = snapshot[i];
            final v = _denormalizeMapKey(k);
            if (_isTruthy(rec.hasFn.callSync([v], thisObj: rec.other))) {
              resultStore.remove(k);
            }
          }
        } else {
          final otherKeys = _extractSetLikeKeys(rec.other, rec.keysFn);
          for (var i = 0; i < otherKeys.length; i++) {
            if ((i & 0x1F) == 0) _consumeSteps(1);
            resultStore.remove(_normalizeMapKey(otherKeys[i]));
          }
        }
        return result;
      }),
      'symmetricDifference': ScriptingHostFunction.sync((a) {
        _consumeSteps(1 + (store.length >> 5));
        final rec = _getSetRecord(a.firstOrNull);
        final result = _createJsSet(null);
        final resultStore = result['__gb_set__'] as Set<Object?>;
        resultStore.addAll(store);
        final otherKeys = _extractSetLikeKeys(rec.other, rec.keysFn);
        for (var i = 0; i < otherKeys.length; i++) {
          if ((i & 0x1F) == 0) _consumeSteps(1);
          final key = _normalizeMapKey(otherKeys[i]);
          if (store.contains(key)) {
            resultStore.remove(key);
          } else if (!resultStore.contains(key)) {
            if (resultStore.length >= _maxArrayLength) {
              _throwJsRangeError('Set.prototype.symmetricDifference: maximum Set size exceeded');
            }
            resultStore.add(key);
          }
        }
        return result;
      }),
      'isSubsetOf': ScriptingHostFunction.sync((a) {
        _consumeSteps(1);
        final rec = _getSetRecord(a.firstOrNull);
        if (store.length > rec.size) return false;
        final snapshot = List<Object?>.of(store);
        for (var i = 0; i < snapshot.length; i++) {
          if ((i & 0x1F) == 0) _consumeSteps(1);
          final v = _denormalizeMapKey(snapshot[i]);
          if (!_isTruthy(rec.hasFn.callSync([v], thisObj: rec.other))) {
            return false;
          }
        }
        return true;
      }),
      'isSupersetOf': ScriptingHostFunction.sync((a) {
        _consumeSteps(1);
        final rec = _getSetRecord(a.firstOrNull);
        if (store.length < rec.size) return false;
        final otherKeys = _extractSetLikeKeys(rec.other, rec.keysFn);
        for (var i = 0; i < otherKeys.length; i++) {
          if ((i & 0x1F) == 0) _consumeSteps(1);
          if (!store.contains(_normalizeMapKey(otherKeys[i]))) {
            return false;
          }
        }
        return true;
      }),
      'isDisjointFrom': ScriptingHostFunction.sync((a) {
        _consumeSteps(1);
        final rec = _getSetRecord(a.firstOrNull);
        if (store.length <= rec.size) {
          final snapshot = List<Object?>.of(store);
          for (var i = 0; i < snapshot.length; i++) {
            if ((i & 0x1F) == 0) _consumeSteps(1);
            final v = _denormalizeMapKey(snapshot[i]);
            if (_isTruthy(rec.hasFn.callSync([v], thisObj: rec.other))) {
              return false;
            }
          }
        } else {
          final otherKeys = _extractSetLikeKeys(rec.other, rec.keysFn);
          for (var i = 0; i < otherKeys.length; i++) {
            if ((i & 0x1F) == 0) _consumeSteps(1);
            if (store.contains(_normalizeMapKey(otherKeys[i]))) {
              return false;
            }
          }
        }
        return true;
      }),
    };
    return obj;
  }

  static bool _isValidWeakKey(Object? key) {
    return key != null && key is! num && key is! String && key is! bool;
  }

  Map<String, Object?> _createJsWeakMap(Object? init) {
    final store = Expando<Object>('ScWeakMap');
    void setEntry(Object? k, Object? v) {
      if (!_isValidWeakKey(k)) {
        throw _JsThrown(const <String, Object?>{
          '__gb_error__': true,
          'name': 'TypeError',
          'message': 'Invalid value used as weak map key',
        });
      }
      store[k!] = v ?? _weakMapNullSentinel;
    }

    final initial = _extractIterable(init);
    if (initial != null) {
      for (final entry in initial) {
        if (entry is List && entry.isNotEmpty) {
          setEntry(entry[0], entry.length > 1 ? entry[1] : null);
        }
      }
    }
    late final Map<String, Object?> obj;
    obj = <String, Object?>{
      '__gb_weakmap__': store,
      'get': ScriptingHostFunction.sync((a) {
        final k = a.firstOrNull;
        if (!_isValidWeakKey(k)) return null;
        final raw = store[k!];
        if (raw == null || identical(raw, _weakMapNullSentinel)) return null;
        return raw;
      }),
      'set': ScriptingHostFunction.sync((a) {
        setEntry(a.firstOrNull, a.length > 1 ? a[1] : null);
        return obj;
      }),
      'has': ScriptingHostFunction.sync((a) {
        final k = a.firstOrNull;
        if (!_isValidWeakKey(k)) return false;
        return store[k!] != null;
      }),
      'delete': ScriptingHostFunction.sync((a) {
        final k = a.firstOrNull;
        if (!_isValidWeakKey(k)) return false;
        final existed = store[k!] != null;
        if (existed) store[k] = null;
        return existed;
      }),
    };
    return obj;
  }

  Map<String, Object?> _createJsWeakSet(Object? init) {
    final store = Expando<bool>('ScWeakSet');
    void addEntry(Object? v) {
      if (!_isValidWeakKey(v)) {
        throw _JsThrown(const <String, Object?>{
          '__gb_error__': true,
          'name': 'TypeError',
          'message': 'Invalid value used in weak set',
        });
      }
      store[v!] = true;
    }

    final initial = _extractIterable(init);
    if (initial != null) {
      for (final v in initial) {
        addEntry(v);
      }
    }
    late final Map<String, Object?> obj;
    obj = <String, Object?>{
      '__gb_weakset__': store,
      'add': ScriptingHostFunction.sync((a) {
        addEntry(a.firstOrNull);
        return obj;
      }),
      'has': ScriptingHostFunction.sync((a) {
        final v = a.firstOrNull;
        if (!_isValidWeakKey(v)) return false;
        return store[v!] == true;
      }),
      'delete': ScriptingHostFunction.sync((a) {
        final v = a.firstOrNull;
        if (!_isValidWeakKey(v)) return false;
        final existed = store[v!] == true;
        if (existed) store[v] = null;
        return existed;
      }),
    };
    return obj;
  }

  static bool _isInternalMapKey(String key) =>
      key.startsWith('__gb_') || key == '__ctor__' || key == '__call__';

  static bool _isEnumerableKey(Map target, String key) {
    if (_isInternalMapKey(key)) return false;
    final descriptors = target['__gb_descriptors__'];
    if (descriptors is Map && descriptors[key] is Map) {
      final desc = descriptors[key] as Map;
      if (desc.containsKey('enumerable')) {
        return _isTruthy(desc['enumerable']);
      }
    }
    return true;
  }

  bool _hasOwnKey(Object target, String key) {
    if (_isInternalMapKey(key)) return false;
    if (target is _ScProxy) {
      return _withProxyGuard(() {
        if (target.revoked) {
          _throwJsTypeError("Cannot perform 'has' on a proxy that has been revoked");
        }
        return _hasOwnKey(target.target, key);
      });
    }
    if (target is Map) {
      if (target.containsKey(key)) return true;
      final getters = target['__gb_getters__'];
      if (getters is Map && getters.containsKey(key)) return true;
      final setters = target['__gb_setters__'];
      if (setters is Map && setters.containsKey(key)) return true;
      return false;
    }
    if (target is List) {
      if (key == 'length') return true;
      final idx = int.tryParse(key);
      return idx != null && idx >= 0 && idx < target.length;
    }
    return false;
  }

  List<Object?> _ownKeysOf(Object? target) {
    if (target == null) return <Object?>[];
    if (target is _ScProxy) {
      return _withProxyGuard(() {
        if (target.revoked) {
          _throwJsTypeError("Cannot perform 'ownKeys' on a proxy that has been revoked");
        }
        final trap = _getProxyTrap(target, 'ownKeys');
        if (trap != null) {
          final res = trap.callSync(<Object?>[target.target], thisObj: target.handler);
          return _extractIterable(res) ?? <Object?>[];
        }
        return _ownKeysOf(target.target);
      });
    }
    if (target is Map) {
      final seen = <String>{};
      final out = <Object?>[];
      for (final k in target.keys) {
        final ks = k.toString();
        if (!_isInternalMapKey(ks) && seen.add(ks)) {
          out.add(ks);
        }
      }
      final getters = target['__gb_getters__'];
      if (getters is Map) {
        for (final k in getters.keys) {
          final ks = k.toString();
          if (!_isInternalMapKey(ks) && seen.add(ks)) out.add(ks);
        }
      }
      final setters = target['__gb_setters__'];
      if (setters is Map) {
        for (final k in setters.keys) {
          final ks = k.toString();
          if (!_isInternalMapKey(ks) && seen.add(ks)) out.add(ks);
        }
      }
      return out;
    }
    if (target is List) {
      return [...List<String>.generate(target.length, (i) => i.toString()), 'length'];
    }
    return <Object?>[];
  }

  List<Object?> _enumerableKeysOf(Object? target) {
    if (target == null) return <Object?>[];
    if (target is _ScProxy) {
      final keys = _ownKeysOf(target);
      Object rawTarget = target.target;
      var unwrapSteps = 0;
      while (rawTarget is _ScProxy && unwrapSteps < _maxProxyDepth) {
        rawTarget = rawTarget.target;
        unwrapSteps++;
      }
      if (rawTarget is Map) {
        return [
          for (final k in keys)
            if (_isEnumerableKey(rawTarget, k.toString())) k,
        ];
      }
      return keys;
    }
    if (target is Map) {
      return [
        for (final k in _ownKeysOf(target))
          if (_isEnumerableKey(target, k.toString())) k,
      ];
    }
    if (target is List) {
      return List<Object?>.generate(target.length, (i) => i.toString());
    }
    return <Object?>[];
  }

  bool _definePropertyImpl(Object? target, Object? prop, Object? descriptor) {
    if (target == null || descriptor is! Map) return false;
    final key = prop?.toString() ?? '';
    if (target is _ScProxy) {
      return _withProxyGuard(() {
        if (target.revoked) {
          _throwJsTypeError("Cannot perform 'defineProperty' on a proxy that has been revoked");
        }
        final trap = _getProxyTrap(target, 'defineProperty');
        if (trap != null) {
          return _isTruthy(
            trap.callSync(<Object?>[target.target, key, descriptor], thisObj: target.handler),
          );
        }
        return _definePropertyImpl(target.target, prop, descriptor);
      });
    }
    if (target is! Map) return false;
    final descriptors = target.putIfAbsent(
      '__gb_descriptors__',
      () => <String, Map<String, Object?>>{},
    ) as Map<String, Map<String, Object?>>;
    final existed = _hasOwnKey(target, key);
    final prevDesc = descriptors[key];
    final isAccessor = descriptor.containsKey('get') || descriptor.containsKey('set');
    final nextDesc = <String, Object?>{
      'enumerable': descriptor.containsKey('enumerable')
          ? _isTruthy(descriptor['enumerable'])
          : (prevDesc != null ? _isTruthy(prevDesc['enumerable']) : existed),
      'configurable': descriptor.containsKey('configurable')
          ? _isTruthy(descriptor['configurable'])
          : (prevDesc != null ? _isTruthy(prevDesc['configurable']) : existed),
    };
    if (isAccessor) {
      target.remove(key);
      final getters = target.putIfAbsent('__gb_getters__', () => <String, ScriptingCallable>{})
          as Map<String, ScriptingCallable>;
      final setters = target.putIfAbsent('__gb_setters__', () => <String, ScriptingCallable>{})
          as Map<String, ScriptingCallable>;
      if (descriptor.containsKey('get')) {
        if (descriptor['get'] is ScriptingCallable) {
          getters[key] = descriptor['get'] as ScriptingCallable;
          nextDesc['get'] = descriptor['get'];
        } else {
          getters.remove(key);
          nextDesc['get'] = null;
        }
      } else if (getters.containsKey(key)) {
        nextDesc['get'] = getters[key];
      } else {
        nextDesc['get'] = null;
      }
      if (descriptor.containsKey('set')) {
        if (descriptor['set'] is ScriptingCallable) {
          setters[key] = descriptor['set'] as ScriptingCallable;
          nextDesc['set'] = descriptor['set'];
        } else {
          setters.remove(key);
          nextDesc['set'] = null;
        }
      } else if (setters.containsKey(key)) {
        nextDesc['set'] = setters[key];
      } else {
        nextDesc['set'] = null;
      }
    } else {
      final getters = target['__gb_getters__'];
      if (getters is Map) getters.remove(key);
      final setters = target['__gb_setters__'];
      if (setters is Map) setters.remove(key);
      if (descriptor.containsKey('value')) {
        target[key] = descriptor['value'];
      } else if (!target.containsKey(key)) {
        target[key] = null;
      }
      nextDesc['value'] = target[key];
      nextDesc['writable'] = descriptor.containsKey('writable')
          ? _isTruthy(descriptor['writable'])
          : (prevDesc != null && prevDesc.containsKey('writable')
              ? _isTruthy(prevDesc['writable'])
              : existed);
    }
    descriptors[key] = nextDesc;
    return true;
  }

  Map<String, Object?>? _getOwnPropertyDescriptorImpl(Object? target, Object? prop) {
    if (target == null) return null;
    final key = prop?.toString() ?? '';
    if (target is _ScProxy) {
      return _withProxyGuard(() {
        if (target.revoked) {
          _throwJsTypeError(
            "Cannot perform 'getOwnPropertyDescriptor' on a proxy that has been revoked",
          );
        }
        final trap = _getProxyTrap(target, 'getOwnPropertyDescriptor');
        if (trap != null) {
          final res = trap.callSync(<Object?>[target.target, key], thisObj: target.handler);
          return res is Map ? Map<String, Object?>.from(res) : null;
        }
        return _getOwnPropertyDescriptorImpl(target.target, prop);
      });
    }
    if (target is Map) {
      if (!_hasOwnKey(target, key)) return null;
      final descriptors = target['__gb_descriptors__'];
      if (descriptors is Map && descriptors[key] is Map) {
        final stored = Map<String, Object?>.from(descriptors[key] as Map);
        if (!stored.containsKey('get') && !stored.containsKey('set')) {
          stored['value'] = target[key];
        }
        return stored;
      }
      final getters = target['__gb_getters__'];
      final setters = target['__gb_setters__'];
      final hasGet = getters is Map && getters.containsKey(key);
      final hasSet = setters is Map && setters.containsKey(key);
      if (hasGet || hasSet) {
        return <String, Object?>{
          'get': hasGet ? getters[key] : null,
          'set': hasSet ? setters[key] : null,
          'enumerable': true,
          'configurable': true,
        };
      }
      return <String, Object?>{
        'value': target[key],
        'writable': true,
        'enumerable': true,
        'configurable': true,
      };
    }
    if (target is List) {
      if (key == 'length') {
        return <String, Object?>{
          'value': target.length,
          'writable': true,
          'enumerable': false,
          'configurable': false,
        };
      }
      final idx = int.tryParse(key);
      if (idx != null && idx >= 0 && idx < target.length) {
        return <String, Object?>{
          'value': target[idx],
          'writable': true,
          'enumerable': true,
          'configurable': true,
        };
      }
    }
    return null;
  }

  Object? _reflectGet(Object target, Object? prop, Object? receiver) {
    if (target is _ScProxy) {
      return _withProxyGuard(() {
        if (target.revoked) {
          _throwJsTypeError("Cannot perform 'get' on a proxy that has been revoked");
        }
        final trap = _getProxyTrap(target, 'get');
        if (trap != null) {
          return trap.callSync(
            <Object?>[target.target, prop?.toString() ?? '', receiver],
            thisObj: target.handler,
          );
        }
        return _reflectGet(target.target, prop, receiver);
      });
    }
    if (target is Map) {
      final key = prop?.toString() ?? '';
      if (target.containsKey('__gb_getters__')) {
        final getters = target['__gb_getters__'] as Map<String, ScriptingCallable>;
        final getter = getters[key];
        if (getter != null) return getter.callSync(const [], thisObj: receiver);
      }
      if (target.containsKey('__gb_instance_of__')) {
        final clsDef = target['__gb_instance_of__'] as _ScClassDef;
        if (!target.containsKey(key)) {
          final getter = clsDef.lookupGetter(key);
          if (getter != null) return getter.callSync(const [], thisObj: receiver);
        }
      }
    }
    return _getProperty(target, prop);
  }

  bool _reflectSet(Object target, Object? prop, Object? value, Object? receiver) {
    if (target is _ScProxy) {
      return _withProxyGuard(() {
        if (target.revoked) {
          _throwJsTypeError("Cannot perform 'set' on a proxy that has been revoked");
        }
        final trap = _getProxyTrap(target, 'set');
        if (trap != null) {
          return _isTruthy(
            trap.callSync(
              <Object?>[target.target, prop?.toString() ?? '', value, receiver],
              thisObj: target.handler,
            ),
          );
        }
        return _reflectSet(target.target, prop, value, receiver);
      });
    }
    if (target is Map) {
      final key = prop?.toString() ?? '';
      final descriptors = target['__gb_descriptors__'];
      if (descriptors is Map && descriptors[key] is Map) {
        final desc = descriptors[key] as Map;
        if (desc.containsKey('writable') && !_isTruthy(desc['writable'])) {
          return false;
        }
      }
      if (target.containsKey('__gb_setters__')) {
        final setters = target['__gb_setters__'] as Map<String, ScriptingCallable>;
        final setter = setters[key];
        if (setter != null) {
          setter.callSync([value], thisObj: receiver);
          return true;
        }
      }
    }
    _setProperty(target, prop, value);
    return true;
  }

  bool _hasProperty(Object? target, Object? prop) {
    if (target == null) return false;
    final key = prop?.toString() ?? '';
    if (target is _ScProxy) {
      return _withProxyGuard(() {
        if (target.revoked) {
          _throwJsTypeError("Cannot perform 'has' on a proxy that has been revoked");
        }
        final trap = _getProxyTrap(target, 'has');
        if (trap != null) {
          return _isTruthy(trap.callSync(<Object?>[target.target, key], thisObj: target.handler));
        }
        return _hasProperty(target.target, prop);
      });
    }
    if (target is Map) {
      if (key.startsWith('#')) {
        final priv = target['__gb_private__'];
        if (priv is Map && priv.containsKey(key)) return true;
        if (target['__gb_instance_of__'] is _ScClassDef) {
          final clsDef = target['__gb_instance_of__'] as _ScClassDef;
          return clsDef.lookupMethod(key) != null ||
              clsDef.lookupGetter(key) != null ||
              clsDef.lookupSetter(key) != null;
        }
        return false;
      }
      if (target.containsKey(key)) return true;
      final getters = target['__gb_getters__'];
      if (getters is Map && getters.containsKey(key)) return true;
      final setters = target['__gb_setters__'];
      if (setters is Map && setters.containsKey(key)) return true;
      if (target['__gb_instance_of__'] is _ScClassDef) {
        final clsDef = target['__gb_instance_of__'] as _ScClassDef;
        if (clsDef.lookupMethod(key) != null ||
            clsDef.lookupGetter(key) != null ||
            clsDef.lookupSetter(key) != null) {
          return true;
        }
      }
      return false;
    }
    if (target is List) {
      if (key == 'length') return true;
      final idx = _toIndexOrNull(prop);
      return idx != null && idx >= 0 && idx < target.length;
    }
    return false;
  }

  bool _deleteProperty(Object? target, Object? prop) {
    if (target == null) return false;
    final key = prop?.toString() ?? '';
    if (target is _ScProxy) {
      return _withProxyGuard(() {
        if (target.revoked) {
          _throwJsTypeError("Cannot perform 'deleteProperty' on a proxy that has been revoked");
        }
        final trap = _getProxyTrap(target, 'deleteProperty');
        if (trap != null) {
          return _isTruthy(trap.callSync(<Object?>[target.target, key], thisObj: target.handler));
        }
        return _deleteProperty(target.target, prop);
      });
    }
    if (target is Map) {
      final descriptors = target['__gb_descriptors__'];
      if (descriptors is Map && descriptors[key] is Map) {
        final desc = descriptors[key] as Map;
        if (desc.containsKey('configurable') && !_isTruthy(desc['configurable'])) {
          return false;
        }
        descriptors.remove(key);
      }
      target.remove(key);
      final getters = target['__gb_getters__'];
      if (getters is Map) getters.remove(key);
      final setters = target['__gb_setters__'];
      if (setters is Map) setters.remove(key);
      return true;
    }
    return false;
  }

  Object? _invokeCallableSync(Object? target, List<Object?> args, {Object? thisObj}) {
    if (target is _ScProxy) {
      return _withProxyGuard(() {
        if (target.revoked) {
          _throwJsTypeError("Cannot perform 'apply' on a proxy that has been revoked");
        }
        final trap = _getProxyTrap(target, 'apply');
        if (trap != null) {
          return trap.callSync(<Object?>[target.target, thisObj, args], thisObj: target.handler);
        }
        return _invokeCallableSync(target.target, args, thisObj: thisObj);
      });
    }
    Object? callee = target;
    if (callee is Map && callee['__call__'] is ScriptingCallable) {
      callee = callee['__call__'];
    }
    if (callee is ScriptingCallable) {
      return callee.callSync(args, thisObj: thisObj);
    }
    throw ScriptingRuntimeError('尝试调用非函数对象 ($target)');
  }

  Object? _constructTargetSync(Object? target, List<Object?> args) {
    if (target is _ScProxy) {
      return _withProxyGuard(() {
        if (target.revoked) {
          _throwJsTypeError("Cannot perform 'construct' on a proxy that has been revoked");
        }
        final trap = _getProxyTrap(target, 'construct');
        if (trap != null) {
          return trap.callSync(<Object?>[target.target, args, target], thisObj: target.handler);
        }
        return _constructTargetSync(target.target, args);
      });
    }
    if (target is Map && target['__ctor__'] is ScriptingCallable) {
      return (target['__ctor__'] as ScriptingCallable).callSync(args);
    }
    if (target is ScriptingCallable) {
      return target.callSync(args);
    }
    return <String, Object?>{};
  }

  Map<String, Object?> _createUrlSearchParams(Object? init, {VoidCallback? onMutate}) {
    _consumeSteps(1);
    final pairs = <List<String>>[];
    void addPair(String k, String v, String methodName) {
      if (pairs.length >= _maxArrayLength) {
        _throwJsRangeError('$methodName: maximum entry count exceeded');
      }
      pairs.add(<String>[k, v]);
    }

    if (init is String) {
      _consumeSteps(init.length >> 6);
      final clean = init.startsWith('?') ? init.substring(1) : init;
      if (clean.isNotEmpty) {
        var pos = 0;
        var segCount = 0;
        while (pos <= clean.length) {
          if ((segCount++ & 0x3F) == 0) _consumeSteps(1);
          final amp = clean.indexOf('&', pos);
          final end = amp < 0 ? clean.length : amp;
          if (end > pos) {
            final seg = clean.substring(pos, end);
            final eq = seg.indexOf('=');
            if (eq < 0) {
              addPair(_decodeQueryComponentLenient(seg), '', 'URLSearchParams');
            } else {
              addPair(
                _decodeQueryComponentLenient(seg.substring(0, eq)),
                _decodeQueryComponentLenient(seg.substring(eq + 1)),
                'URLSearchParams',
              );
            }
          }
          if (amp < 0) break;
          pos = amp + 1;
        }
      }
    } else if (init is List) {
      for (var i = 0; i < init.length; i++) {
        if ((i & 0x3F) == 0) _consumeSteps(1);
        final row = init[i];
        if (row is List && row.length >= 2) {
          addPair(
            _toJsString(row[0], onStep: _tickStep),
            _toJsString(row[1], onStep: _tickStep),
            'URLSearchParams',
          );
        }
      }
    } else if (init is Map) {
      if (init['__gb_usp__'] is List<List<String>>) {
        final src = init['__gb_usp__'] as List<List<String>>;
        if (src.length > _maxArrayLength) {
          _throwJsRangeError('URLSearchParams: maximum entry count exceeded');
        }
        _consumeSteps(src.length >> 6);
        for (final p in src) {
          pairs.add(<String>[p[0], p[1]]);
        }
      } else {
        var i = 0;
        for (final entry in init.entries) {
          if ((i++ & 0x3F) == 0) _consumeSteps(1);
          final ks = entry.key.toString();
          if (!ks.startsWith('__gb_')) {
            addPair(ks, _toJsString(entry.value, onStep: _tickStep), 'URLSearchParams');
          }
        }
      }
    }

    String serialize() {
      _consumeSteps(1);
      final sb = StringBuffer();
      void writeEncoded(String s) {
        if (s.isEmpty) return;
        var pos = 0;
        while (pos < s.length) {
          var end = pos + 1024;
          if (end >= s.length) {
            end = s.length;
          } else {
            final lastCu = s.codeUnitAt(end - 1);
            if (lastCu >= 0xD800 && lastCu <= 0xDBFF) {
              end++;
            }
          }
          final chunk = (pos == 0 && end == s.length) ? s : s.substring(pos, end);
          final enc = Uri.encodeQueryComponent(chunk);
          if (sb.length + enc.length > _maxStringLength) {
            _throwJsRangeError('URLSearchParams.prototype.toString: maximum string length exceeded');
          }
          sb.write(enc);
          _consumeSteps(1 + (enc.length >> 6));
          pos = end;
        }
      }

      for (var i = 0; i < pairs.length; i++) {
        if ((i & 0x3F) == 0) _consumeSteps(1);
        if (i > 0) {
          if (sb.length + 1 > _maxStringLength) {
            _throwJsRangeError('URLSearchParams.prototype.toString: maximum string length exceeded');
          }
          sb.writeCharCode(0x26); // &
        }
        final p = pairs[i];
        writeEncoded(p[0]);
        if (sb.length + 1 > _maxStringLength) {
          _throwJsRangeError('URLSearchParams.prototype.toString: maximum string length exceeded');
        }
        sb.writeCharCode(0x3D); // =
        writeEncoded(p[1]);
      }
      return sb.toString();
    }

    late final Map<String, Object?> obj;
    obj = <String, Object?>{
      '__gb_usp__': pairs,
      'get': ScriptingHostFunction.sync((a) {
        _consumeSteps(1);
        final k = a.firstOrNull?.toString() ?? '';
        for (var i = 0; i < pairs.length; i++) {
          if ((i & 0x3F) == 0) _consumeSteps(1);
          if (pairs[i][0] == k) return pairs[i][1];
        }
        return null;
      }),
      'getAll': ScriptingHostFunction.sync((a) {
        _consumeSteps(1 + (pairs.length >> 6));
        final k = a.firstOrNull?.toString() ?? '';
        return <Object?>[for (final p in pairs) if (p[0] == k) p[1]];
      }),
      'has': ScriptingHostFunction.sync((a) {
        _consumeSteps(1);
        final k = a.firstOrNull?.toString() ?? '';
        for (var i = 0; i < pairs.length; i++) {
          if ((i & 0x3F) == 0) _consumeSteps(1);
          if (pairs[i][0] == k) return true;
        }
        return false;
      }),
      'set': ScriptingHostFunction.sync((a) {
        _consumeSteps(1 + (pairs.length >> 6));
        final k = a.firstOrNull?.toString() ?? '';
        final v = a.length > 1 ? _toJsString(a[1], onStep: _tickStep) : '';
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
        if (!replaced) {
          if (next.length >= _maxArrayLength) {
            _throwJsRangeError('URLSearchParams.prototype.set: maximum entry count exceeded');
          }
          next.add([k, v]);
        }
        pairs
          ..clear()
          ..addAll(next);
        onMutate?.call();
        return null;
      }),
      'append': ScriptingHostFunction.sync((a) {
        _consumeSteps(1);
        final k = a.firstOrNull?.toString() ?? '';
        final v = a.length > 1 ? _toJsString(a[1], onStep: _tickStep) : '';
        addPair(k, v, 'URLSearchParams.prototype.append');
        onMutate?.call();
        return null;
      }),
      'delete': ScriptingHostFunction.sync((a) {
        _consumeSteps(1 + (pairs.length >> 6));
        final k = a.firstOrNull?.toString() ?? '';
        pairs.removeWhere((p) => p[0] == k);
        onMutate?.call();
        return null;
      }),
      'sort': ScriptingHostFunction.sync((_) {
        _consumeSteps(1 + (pairs.length >> 4));
        pairs.sort((a, b) => a[0].compareTo(b[0]));
        onMutate?.call();
        return null;
      }),
      'keys': ScriptingHostFunction.sync((_) {
        _consumeSteps(1 + (pairs.length >> 6));
        return <Object?>[for (final p in pairs) p[0]];
      }),
      'values': ScriptingHostFunction.sync((_) {
        _consumeSteps(1 + (pairs.length >> 6));
        return <Object?>[for (final p in pairs) p[1]];
      }),
      'entries': ScriptingHostFunction.sync((_) {
        _consumeSteps(1 + (pairs.length >> 6));
        return <Object?>[for (final p in pairs) <Object?>[p[0], p[1]]];
      }),
      'forEach': ScriptingHostFunction.sync((a) {
        _consumeSteps(1);
        final fn = _asCallable(a.firstOrNull);
        final thisArg = a.length > 1 ? a[1] : null;
        if (fn != null) {
          final snapshot = List<List<String>>.of(pairs);
          for (var i = 0; i < snapshot.length; i++) {
            if ((i & 0x1F) == 0) _consumeSteps(1);
            final p = snapshot[i];
            fn.callSync([p[1], p[0], obj], thisObj: thisArg);
          }
        }
        return null;
      }),
      'toString': ScriptingHostFunction.sync((_) => serialize()),
    };
    return obj;
  }

  static String _urlArgToString(Object? v) {
    if (v is Map && v['__gb_url__'] == true) {
      return v['href']?.toString() ?? '';
    }
    return v?.toString() ?? '';
  }

  static bool _isSpecialUrlScheme(String scheme) {
    switch (scheme.toLowerCase()) {
      case 'http':
      case 'https':
      case 'ws':
      case 'wss':
      case 'ftp':
        return true;
      default:
        return false;
    }
  }

  static Uri? _tryParseWhatwgUri(String raw, [String? base]) {
    final trimmedRaw = raw.trim();
    if (trimmedRaw.isEmpty && (base == null || base.trim().isEmpty)) {
      return null;
    }
    try {
      Uri uri;
      if (base != null) {
        final trimmedBase = base.trim();
        if (trimmedBase.isEmpty) return null;
        final baseUri = Uri.parse(trimmedBase);
        if (baseUri.scheme.isEmpty) return null;
        if (_isSpecialUrlScheme(baseUri.scheme) && baseUri.host.isEmpty) {
          return null;
        }
        uri = baseUri.resolve(trimmedRaw);
      } else {
        uri = Uri.parse(trimmedRaw);
      }
      if (uri.scheme.isEmpty) return null;
      if (_isSpecialUrlScheme(uri.scheme)) {
        if (uri.host.isEmpty) return null;
        if (uri.hasPort && (uri.port < 0 || uri.port > 65535)) return null;
      }
      return uri;
    } on FormatException {
      return null;
    } on ArgumentError {
      return null;
    }
  }

  Map<String, Object?> _createUrlObject(String raw, [String? base]) {
    final uri = _tryParseWhatwgUri(raw, base);
    if (uri == null) {
      throw _JsThrown(<String, Object?>{
        '__gb_error__': true,
        'name': 'TypeError',
        'message': 'Invalid URL: $raw',
      });
    }
    return _buildUrlObjectFromUri(uri);
  }

  Map<String, Object?> _buildUrlObjectFromUri(Uri uri) {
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

  static int _toJsIndex(Object? raw, String message) {
    if (raw == null) return 0;
    final n = _jsToNumber(raw).toDouble();
    if (n.isNaN) return 0;
    if (!n.isFinite) {
      _throwJsRangeError(message);
    }
    final trunc = n.truncateToDouble();
    if (trunc < 0 || trunc > 9007199254740991.0) {
      _throwJsRangeError(message);
    }
    return trunc.toInt();
  }

  /// Creates a Web/Scripting-standard `ArrayBuffer` JS object backed by a copy of [bytes].
  static Map<String, Object?> createJsArrayBuffer(
    List<int> bytes, {
    void Function(int)? consumeSteps,
  }) {
    if (bytes.length > _maxBufferLength) {
      _throwJsRangeError('ArrayBuffer: maximum buffer length exceeded');
    }
    consumeSteps?.call(1 + (bytes.length >> 6));
    final copy = Uint8List.fromList(bytes);
    return _createArrayBufferObject(copy, consumeSteps: consumeSteps);
  }

  static Map<String, Object?> _createArrayBufferObject(
    Uint8List bytes, {
    void Function(int)? consumeSteps,
  }) {
    return <String, Object?>{
      '__gb_arraybuffer__': bytes,
      '__gb_array_buffer__': bytes,
      'byteLength': bytes.length,
      'slice': ScriptingHostFunction.sync((a) {
        final len = bytes.length;
        var s = a.isNotEmpty && a[0] != null ? _toSafeInt(a[0], min: -len, max: len) : 0;
        var e = a.length > 1 && a[1] != null ? _toSafeInt(a[1], min: -len, max: len) : len;
        if (s < 0) s = (len + s).clamp(0, len);
        if (e < 0) e = (len + e).clamp(0, len);
        s = s.clamp(0, len);
        e = e.clamp(s, len);
        consumeSteps?.call(1 + ((e - s) >> 6));
        final copy = Uint8List(e - s);
        if (e > s) {
          copy.setRange(0, e - s, bytes, s);
        }
        return _createArrayBufferObject(copy, consumeSteps: consumeSteps);
      }),
    };
  }

  static ({Map<String, Object?> bufferObj, Uint8List bytes})? _tryExtractArrayBuffer(
    Object? raw, {
    void Function(int)? consumeSteps,
  }) {
    if (raw is! Map) return null;
    if (!raw.containsKey('__gb_arraybuffer__') &&
        !raw.containsKey('__gb_array_buffer__')) {
      return null;
    }
    final storage = raw['__gb_arraybuffer__'] ?? raw['__gb_array_buffer__'];
    final Uint8List bytes;
    if (storage is Uint8List) {
      bytes = storage;
    } else if (storage is List) {
      if (storage.length > _maxBufferLength) {
        _throwJsRangeError('ArrayBuffer: maximum buffer length exceeded');
      }
      bytes = Uint8List(storage.length);
      for (var i = 0; i < storage.length; i++) {
        bytes[i] = _toByte(storage[i]);
      }
      if (raw is Map<String, Object?>) {
        try {
          raw['__gb_arraybuffer__'] = bytes;
          raw['__gb_array_buffer__'] = bytes;
          raw['byteLength'] ??= bytes.length;
        } catch (_) {}
      }
    } else {
      return null;
    }
    final bufferObj = raw is Map<String, Object?>
        ? raw
        : _createArrayBufferObject(bytes, consumeSteps: consumeSteps);
    return (bufferObj: bufferObj, bytes: bytes);
  }

  Map<String, Object?> _createDataViewObject(
    Uint8List bytes,
    Map<String, Object?> bufferObj,
    int byteOffset,
    int byteLength,
  ) {
    int checkOffset(Object? rawOffset, int width) {
      final off = _toJsIndex(rawOffset, 'Offset is outside the bounds of the DataView');
      if (off < 0 || off + width > byteLength || byteOffset + off + width > bytes.length) {
        _throwJsRangeError('Offset is outside the bounds of the DataView');
      }
      return off;
    }

    int at(int off) => bytes[byteOffset + off] & 0xFF;

    void put(int off, int val) {
      bytes[byteOffset + off] = val & 0xFF;
    }

    ByteData readBytes(Object? rawOffset, int width) {
      final o = checkOffset(rawOffset, width);
      final bd = ByteData(width);
      for (var i = 0; i < width; i++) {
        bd.setUint8(i, at(o + i));
      }
      return bd;
    }

    void writeBytes(Object? rawOffset, int width, void Function(ByteData bd) fill) {
      final o = checkOffset(rawOffset, width);
      final bd = ByteData(width);
      fill(bd);
      for (var i = 0; i < width; i++) {
        put(o + i, bd.getUint8(i));
      }
    }

    return <String, Object?>{
      '__gb_data_view__': bytes,
      'buffer': bufferObj,
      'byteOffset': byteOffset,
      'byteLength': byteLength,
      'getInt8': ScriptingHostFunction.sync((a) {
        final o = checkOffset(a.firstOrNull, 1);
        final u = at(o);
        return u >= 0x80 ? u - 0x100 : u;
      }),
      'setInt8': ScriptingHostFunction.sync((a) {
        final o = checkOffset(a.firstOrNull, 1);
        put(o, a.length > 1 ? _toByte(a[1]) : 0);
        return null;
      }),
      'getUint8': ScriptingHostFunction.sync((a) {
        final o = checkOffset(a.firstOrNull, 1);
        return at(o);
      }),
      'setUint8': ScriptingHostFunction.sync((a) {
        final o = checkOffset(a.firstOrNull, 1);
        put(o, a.length > 1 ? _toByte(a[1]) : 0);
        return null;
      }),
      'getInt16': ScriptingHostFunction.sync((a) {
        final o = checkOffset(a.firstOrNull, 2);
        final le = a.length > 1 && _isTruthy(a[1]);
        final u = le ? (at(o) | (at(o + 1) << 8)) : ((at(o) << 8) | at(o + 1));
        return u >= 0x8000 ? u - 0x10000 : u;
      }),
      'setInt16': ScriptingHostFunction.sync((a) {
        final o = checkOffset(a.firstOrNull, 2);
        final v = a.length > 1 ? (_toUint32(_jsToNumber(a[1])) & 0xFFFF) : 0;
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
      'getUint16': ScriptingHostFunction.sync((a) {
        final o = checkOffset(a.firstOrNull, 2);
        final le = a.length > 1 && _isTruthy(a[1]);
        return le ? (at(o) | (at(o + 1) << 8)) : ((at(o) << 8) | at(o + 1));
      }),
      'setUint16': ScriptingHostFunction.sync((a) {
        final o = checkOffset(a.firstOrNull, 2);
        final v = a.length > 1 ? (_toUint32(_jsToNumber(a[1])) & 0xFFFF) : 0;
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
        final o = checkOffset(a.firstOrNull, 4);
        final le = a.length > 1 && _isTruthy(a[1]);
        return le
            ? (at(o) | (at(o + 1) << 8) | (at(o + 2) << 16) | (at(o + 3) << 24))
            : ((at(o) << 24) | (at(o + 1) << 16) | (at(o + 2) << 8) | at(o + 3));
      }),
      'setUint32': ScriptingHostFunction.sync((a) {
        final o = checkOffset(a.firstOrNull, 4);
        final v = a.length > 1 ? _toUint32(_jsToNumber(a[1])) : 0;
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
        final o = checkOffset(a.firstOrNull, 4);
        final le = a.length > 1 && _isTruthy(a[1]);
        final u = le
            ? (at(o) | (at(o + 1) << 8) | (at(o + 2) << 16) | (at(o + 3) << 24))
            : ((at(o) << 24) | (at(o + 1) << 16) | (at(o + 2) << 8) | at(o + 3));
        return u >= 0x80000000 ? u - 0x100000000 : u;
      }),
      'setInt32': ScriptingHostFunction.sync((a) {
        final o = checkOffset(a.firstOrNull, 4);
        final v = a.length > 1 ? _toUint32(_jsToNumber(a[1])) : 0;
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
      'getFloat32': ScriptingHostFunction.sync((a) {
        final bd = readBytes(a.firstOrNull, 4);
        final le = a.length > 1 && _isTruthy(a[1]);
        return bd.getFloat32(0, le ? Endian.little : Endian.big);
      }),
      'setFloat32': ScriptingHostFunction.sync((a) {
        final v = _jsToNumber(a.length > 1 ? a[1] : null).toDouble();
        final le = a.length > 2 && _isTruthy(a[2]);
        writeBytes(a.firstOrNull, 4, (bd) => bd.setFloat32(0, v, le ? Endian.little : Endian.big));
        return null;
      }),
      'getFloat64': ScriptingHostFunction.sync((a) {
        final bd = readBytes(a.firstOrNull, 8);
        final le = a.length > 1 && _isTruthy(a[1]);
        return bd.getFloat64(0, le ? Endian.little : Endian.big);
      }),
      'setFloat64': ScriptingHostFunction.sync((a) {
        final v = _jsToNumber(a.length > 1 ? a[1] : null).toDouble();
        final le = a.length > 2 && _isTruthy(a[2]);
        writeBytes(a.firstOrNull, 8, (bd) => bd.setFloat64(0, v, le ? Endian.little : Endian.big));
        return null;
      }),
    };
  }

  Map<String, Object?> _runNodeZlibSync(
    List<Object?> args,
    String fnName,
    Uint8List Function(Uint8List data, {required int maxOutputBytes}) codec,
  ) {
    _tickStep();
    final raw = args.firstOrNull;
    final Uint8List inputBytes;
    if (raw is String) {
      if (raw.length > _maxBufferLength) {
        _throwJsRangeError('$fnName: input exceeds maximum buffer length');
      }
      _consumeSteps(1 + (raw.length >> 6));
      final encoded = utf8.encode(raw);
      if (encoded.length > _maxBufferLength) {
        _throwJsRangeError('$fnName: input exceeds maximum buffer length');
      }
      inputBytes = Uint8List.fromList(encoded);
    } else if (raw is _ScTypedArray) {
      inputBytes = raw.viewBytes;
    } else if (raw is Map &&
        (raw.containsKey('__gb_uint8__') ||
            raw.containsKey('__gb_arraybuffer__') ||
            raw.containsKey('__gb_array_buffer__') ||
            raw.containsKey('__gb_data_view__'))) {
      final extracted = _extractBufferSourceBytes(raw) ?? const <int>[];
      if (extracted.length > _maxBufferLength) {
        _throwJsRangeError('$fnName: input exceeds maximum buffer length');
      }
      inputBytes = extracted is Uint8List ? extracted : Uint8List.fromList(extracted);
    } else {
      _throwJsTypeError(
        '$fnName: The "buffer" argument must be of type string or an instance of Buffer, TypedArray, DataView, or ArrayBuffer.',
      );
    }
    var maxOutputBytes = _maxBufferLength;
    if (args.length > 1 && args[1] is Map) {
      final opts = args[1] as Map;
      if (opts['maxOutputLength'] != null) {
        final requested = _toJsIndex(
          opts['maxOutputLength'],
          '$fnName: invalid maxOutputLength',
        );
        maxOutputBytes = math.min(requested, _maxBufferLength);
      }
    }
    _consumeSteps(1 + (inputBytes.length >> 6));
    try {
      final output = codec(inputBytes, maxOutputBytes: maxOutputBytes);
      _consumeSteps(1 + (output.length >> 6));
      final bufferObj = _createArrayBufferObject(output, consumeSteps: _consumeSteps);
      return _buildUint8ArrayObject(
        output,
        bufferObj,
        0,
        clamped: false,
        consumeSteps: _consumeSteps,
      );
    } on RangeError catch (e) {
      _throwJsRangeError(e.message?.toString() ?? e.toString());
    } on UnsupportedError catch (e) {
      throw _JsThrown(<String, Object?>{
        '__gb_error__': true,
        'name': 'Error',
        'message': e.message ?? e.toString(),
      });
    } catch (e) {
      if (e is _JsThrown || e is _ScriptingResourceLimitError) rethrow;
      throw _JsThrown(<String, Object?>{
        '__gb_error__': true,
        'name': 'Error',
        'message': '$fnName failed: $e',
      });
    }
  }

  _ScTypedArray _createNumericTypedArray(
    _ScTypedArrayKind kind,
    Object? raw, {
    bool fromMode = false,
    ScriptingCallable? mapFn,
    Object? thisArg,
    Object? byteOffsetArg,
    Object? lengthArg,
  }) {
    if (raw == null) {
      _tickStep();
      return _ScTypedArray.filled(kind, 0, consumeSteps: _consumeSteps);
    }
    if (!fromMode) {
      final ab = _tryExtractArrayBuffer(raw, consumeSteps: _consumeSteps);
      if (ab != null) {
        final elementSize = kind.bytesPerElement;
        final offset = byteOffsetArg != null
            ? _toJsIndex(
                byteOffsetArg,
                'start offset of ${kind.typeName} is outside the bounds of the buffer',
              )
            : 0;
        if (offset % elementSize != 0) {
          _throwJsRangeError(
            'start offset of ${kind.typeName} should be a multiple of $elementSize',
          );
        }
        if (offset > ab.bytes.length) {
          _throwJsRangeError(
            'Start offset $offset is outside the bounds of the buffer',
          );
        }
        final int len;
        if (lengthArg != null) {
          len = _toJsIndex(lengthArg, 'Invalid typed array length');
          if (len > (ab.bytes.length - offset) ~/ elementSize) {
            _throwJsRangeError('Invalid typed array length: $len');
          }
        } else {
          final remaining = ab.bytes.length - offset;
          if (remaining % elementSize != 0) {
            _throwJsRangeError(
              'byte length of ${kind.typeName} should be a multiple of $elementSize',
            );
          }
          len = remaining ~/ elementSize;
        }
        if (len > _maxArrayLength) {
          _throwJsRangeError('${kind.typeName}: maximum array length exceeded');
        }
        _tickStep();
        return _ScTypedArray.onBuffer(kind, ab.bytes, ab.bufferObj, offset, len);
      }
      if (raw is num || raw is String) {
        final len = _resolveTypedArrayLength(raw, kind.typeName);
        _consumeSteps(1 + (len >> 6));
        return _ScTypedArray.filled(kind, len, consumeSteps: _consumeSteps);
      }
    }
    final items = _extractIterable(raw) ??
        (fromMode && raw is String
            ? _iterateStringCodePoints(raw, methodName: '${kind.typeName}.from')
            : null);
    if (items == null) {
      _tickStep();
      return _ScTypedArray.filled(kind, 0, consumeSteps: _consumeSteps);
    }
    if (items.length > _maxArrayLength) {
      _throwJsRangeError('${kind.typeName}: maximum array length exceeded');
    }
    _consumeSteps(1 + (items.length >> 6));
    final out = _ScTypedArray.filled(kind, items.length, consumeSteps: _consumeSteps);
    for (var i = 0; i < items.length; i++) {
      final v = mapFn != null
          ? () {
              _tickStep();
              return mapFn.callSync(<Object?>[items[i], i], thisObj: thisArg);
            }()
          : items[i];
      out[i] = v;
    }
    return out;
  }

  Map<String, Object?> _createUint8Array(Object? init) =>
      createJsUint8Array(init, consumeSteps: _consumeSteps);

  Map<String, Object?> _createNodeBuffer(Object? init) =>
      createJsUint8Array(init, isNodeBuffer: true, consumeSteps: _consumeSteps);

  List<int> _encodeNodeBufferString(
    String raw,
    String enc, {
    required String methodName,
  }) {
    switch (enc) {
      case 'utf8':
      case 'utf-8':
        _consumeSteps(1 + (raw.length >> 6));
        final encoded = utf8.encode(raw);
        if (encoded.length > _maxBufferLength) {
          _throwJsRangeError('$methodName: maximum buffer length exceeded');
        }
        return encoded;
      case 'base64':
      case 'base64url':
        _consumeSteps(1 + (raw.length >> 6));
        final decoded = _decodeBase64Bytes(raw, isUrl: enc == 'base64url');
        if (decoded.length > _maxBufferLength) {
          _throwJsRangeError('$methodName: maximum buffer length exceeded');
        }
        return decoded;
      case 'hex':
        final maxPairBytes = raw.length ~/ 2;
        if (maxPairBytes > _maxBufferLength) {
          _throwJsRangeError('$methodName: maximum buffer length exceeded');
        }
        _consumeSteps(1 + (maxPairBytes >> 6));
        final out = <int>[];
        for (var i = 0; i + 1 < raw.length; i += 2) {
          if ((i & 127) == 126) _tickStep();
          final hi = _hexDigitValue(raw.codeUnitAt(i));
          final lo = _hexDigitValue(raw.codeUnitAt(i + 1));
          if (hi < 0 || lo < 0) break;
          out.add((hi << 4) | lo);
        }
        return out;
      case 'ascii':
      case 'latin1':
      case 'binary':
        if (raw.length > _maxBufferLength) {
          _throwJsRangeError('$methodName: maximum buffer length exceeded');
        }
        _consumeSteps(1 + (raw.length >> 6));
        final out = Uint8List(raw.length);
        for (var i = 0; i < raw.length; i++) {
          if ((i & 63) == 63) _tickStep();
          out[i] = raw.codeUnitAt(i) & 0xFF;
        }
        return out;
      default:
        _throwJsTypeError('Unknown encoding: $enc');
    }
  }

  static String _formatNodeBufferToString(
    List<int> bytes,
    List<Object?> args, {
    void Function(int)? consumeSteps,
  }) {
    consumeSteps?.call(1);
    final rawEnc = args.isNotEmpty && args[0] != null ? args[0].toString().trim() : '';
    final enc = rawEnc.isEmpty ? 'utf8' : rawEnc.toLowerCase();
    final len = bytes.length;
    var start = args.length > 1 && args[1] != null ? _toSafeInt(args[1]) : 0;
    var end = args.length > 2 && args[2] != null ? _toSafeInt(args[2]) : len;
    if (start < 0) start = 0;
    if (start > len) start = len;
    if (end < 0) end = 0;
    if (end > len) end = len;
    if (end <= start) return '';
    final slice = (start == 0 && end == len) ? bytes : bytes.sublist(start, end);
    consumeSteps?.call(1 + (slice.length >> 6));

    switch (enc) {
      case 'utf8':
      case 'utf-8':
        if (slice.length > _maxStringLength) {
          _throwJsRangeError('Buffer.prototype.toString: maximum string length exceeded');
        }
        return utf8.decode(slice, allowMalformed: true);
      case 'hex':
        if (slice.length * 2 > _maxStringLength) {
          _throwJsRangeError('Buffer.prototype.toString: maximum string length exceeded');
        }
        const digits = '0123456789abcdef';
        final sb = StringBuffer();
        for (var i = 0; i < slice.length; i++) {
          final b = slice[i] & 0xFF;
          sb.write(digits[b >> 4]);
          sb.write(digits[b & 0x0F]);
          if ((i & 63) == 63) consumeSteps?.call(1);
        }
        return sb.toString();
      case 'base64':
        if (((slice.length + 2) ~/ 3) * 4 > _maxStringLength) {
          _throwJsRangeError('Buffer.prototype.toString: maximum string length exceeded');
        }
        return base64Encode(slice);
      case 'base64url':
        if (((slice.length + 2) ~/ 3) * 4 > _maxStringLength) {
          _throwJsRangeError('Buffer.prototype.toString: maximum string length exceeded');
        }
        final encoded = base64UrlEncode(slice);
        var trimmedEnd = encoded.length;
        while (trimmedEnd > 0 && encoded.codeUnitAt(trimmedEnd - 1) == 0x3D) {
          trimmedEnd--;
        }
        return trimmedEnd == encoded.length ? encoded : encoded.substring(0, trimmedEnd);
      case 'ascii':
        if (slice.length > _maxStringLength) {
          _throwJsRangeError('Buffer.prototype.toString: maximum string length exceeded');
        }
        return String.fromCharCodes(List<int>.generate(slice.length, (i) => slice[i] & 0x7F));
      case 'latin1':
      case 'binary':
        if (slice.length > _maxStringLength) {
          _throwJsRangeError('Buffer.prototype.toString: maximum string length exceeded');
        }
        return String.fromCharCodes(List<int>.generate(slice.length, (i) => slice[i] & 0xFF));
      default:
        _throwJsTypeError('Unknown encoding: $enc');
    }
  }

  Map<String, Object?> _createUint8ClampedArray(Object? init) =>
      createJsUint8Array(init, clamped: true, consumeSteps: _consumeSteps);

  Map<String, Object?> _createUint8ArrayFromArgs(
    List<Object?> args, {
    required bool clamped,
    bool isNodeBuffer = false,
  }) {
    final typeName = clamped ? 'Uint8ClampedArray' : 'Uint8Array';
    final raw = args.firstOrNull;
    final ab = _tryExtractArrayBuffer(raw, consumeSteps: _consumeSteps);
    if (ab != null) {
      final offset = args.length > 1 && args[1] != null
          ? _toJsIndex(
              args[1],
              'Start offset of $typeName is outside the bounds of the buffer',
            )
          : 0;
      if (offset > ab.bytes.length) {
        _throwJsRangeError(
          'Start offset $offset is outside the bounds of the buffer',
        );
      }
      final int len;
      if (args.length > 2 && args[2] != null) {
        len = _toJsIndex(args[2], 'Invalid typed array length');
        if (len > ab.bytes.length - offset) {
          _throwJsRangeError('Invalid typed array length: $len');
        }
      } else {
        len = ab.bytes.length - offset;
      }
      if (len > _maxBufferLength) {
        _throwJsRangeError('$typeName: maximum buffer length exceeded');
      }
      _tickStep();
      final view = Uint8List.sublistView(ab.bytes, offset, offset + len);
      return _buildUint8ArrayObject(
        view,
        ab.bufferObj,
        offset,
        clamped: clamped,
        isNodeBuffer: isNodeBuffer,
        consumeSteps: _consumeSteps,
      );
    }
    return createJsUint8Array(
      raw,
      clamped: clamped,
      isNodeBuffer: isNodeBuffer,
      consumeSteps: _consumeSteps,
    );
  }

  Map<String, Object?> _createUint8ArrayFromStatic(
    List<Object?> a, {
    required bool clamped,
  }) {
    _tickStep();
    final typeName = clamped ? 'Uint8ClampedArray' : 'Uint8Array';
    final coerce = clamped ? _toUint8Clamp : _toByte;
    final raw = a.firstOrNull;
    final mapFn = a.length > 1 && a[1] != null ? _asCallable(a[1]) : null;
    if (a.length > 1 && a[1] != null && mapFn == null) {
      _throwJsTypeError('${_toJsString(a[1])} is not a function');
    }
    final thisArg = a.length > 2 ? a[2] : null;
    List<Object?>? items = _extractIterable(raw);
    if (items == null && raw is String) {
      items = _iterateStringCodePoints(raw, methodName: '$typeName.from');
    } else if (items == null &&
        raw != null &&
        (raw is Map || raw is _ScProxy || raw is ScriptingCallable)) {
      final rawLength = _getProperty(raw, 'length');
      if (rawLength != null) {
        final len = _resolveBufferLength(rawLength, '$typeName.from');
        items = <Object?>[
          for (var i = 0; i < len; i++)
            () {
              _tickStep();
              return _getProperty(raw, '$i');
            }(),
        ];
      }
    }
    if (items == null) {
      return createJsUint8Array(
        const <int>[],
        clamped: clamped,
        consumeSteps: _consumeSteps,
      );
    }
    if (items.length > _maxBufferLength) {
      _throwJsRangeError('$typeName.from: maximum buffer length exceeded');
    }
    _consumeSteps(1 + (items.length >> 6));
    final bytes = Uint8List(items.length);
    for (var i = 0; i < items.length; i++) {
      final v = mapFn != null
          ? () {
              _tickStep();
              return mapFn.callSync(<Object?>[items![i], i], thisObj: thisArg);
            }()
          : items[i];
      bytes[i] = coerce(v);
    }
    final bufferObj = _createArrayBufferObject(bytes, consumeSteps: _consumeSteps);
    return _buildUint8ArrayObject(
      bytes,
      bufferObj,
      0,
      clamped: clamped,
      consumeSteps: _consumeSteps,
    );
  }

  static ScriptingHostFunction? _buildUint8ArrayMethod(
    Map<String, Object?> obj,
    List<int> bytes,
    String name, {
    required bool clamped,
    bool isNodeBuffer = false,
    void Function(int)? consumeSteps,
  }) {
    final coerce = clamped ? _toUint8Clamp : _toByte;
    switch (name) {
      case 'fill':
        return ScriptingHostFunction.sync((a) {
          final val = a.isNotEmpty ? coerce(a[0]) : 0;
          final len = bytes.length;
          var s = a.length > 1 && a[1] != null ? _toSafeInt(a[1], min: -len, max: len) : 0;
          var e = a.length > 2 && a[2] != null ? _toSafeInt(a[2], min: -len, max: len) : len;
          if (s < 0) s = (len + s).clamp(0, len);
          if (e < 0) e = (len + e).clamp(0, len);
          s = s.clamp(0, len);
          e = e.clamp(s, len);
          consumeSteps?.call(1 + ((e - s) >> 6));
          for (var i = s; i < e; i++) {
            bytes[i] = val;
          }
          return obj;
        });
      case 'slice':
        return ScriptingHostFunction.sync((a) {
          final len = bytes.length;
          var s = a.isNotEmpty ? _toSafeInt(a[0], min: -len, max: len) : 0;
          var e = a.length > 1 && a[1] != null ? _toSafeInt(a[1], min: -len, max: len) : len;
          if (s < 0) s = (len + s).clamp(0, len);
          if (e < 0) e = (len + e).clamp(0, len);
          s = s.clamp(0, len);
          e = e.clamp(s, len);
          consumeSteps?.call(1 + ((e - s) >> 6));
          final copy = Uint8List(e - s);
          if (e > s) {
            copy.setRange(0, e - s, bytes, s);
          }
          final bufferObj = _createArrayBufferObject(copy, consumeSteps: consumeSteps);
          return _buildUint8ArrayObject(
            copy,
            bufferObj,
            0,
            clamped: clamped,
            isNodeBuffer: isNodeBuffer,
            consumeSteps: consumeSteps,
          );
        });
      case 'subarray':
        return ScriptingHostFunction.sync((a) {
          final len = bytes.length;
          var s = a.isNotEmpty ? _toSafeInt(a[0], min: -len, max: len) : 0;
          var e = a.length > 1 && a[1] != null ? _toSafeInt(a[1], min: -len, max: len) : len;
          if (s < 0) s = (len + s).clamp(0, len);
          if (e < 0) e = (len + e).clamp(0, len);
          s = s.clamp(0, len);
          e = e.clamp(s, len);
          consumeSteps?.call(1 + ((e - s) >> 6));
          final parentOffset = (obj['byteOffset'] as int?) ?? 0;
          final rawBuffer = obj['buffer'];
          if (bytes is Uint8List) {
            final subBytes = Uint8List.sublistView(bytes, s, e);
            final bufferObj = rawBuffer is Map<String, Object?>
                ? rawBuffer
                : _createArrayBufferObject(bytes, consumeSteps: consumeSteps);
            return _buildUint8ArrayObject(
              subBytes,
              bufferObj,
              parentOffset + s,
              clamped: clamped,
              isNodeBuffer: isNodeBuffer,
              consumeSteps: consumeSteps,
            );
          }
          return createJsUint8Array(
            bytes.sublist(s, e),
            clamped: clamped,
            isNodeBuffer: isNodeBuffer,
            consumeSteps: consumeSteps,
          );
        });
      case 'set':
        return ScriptingHostFunction.sync((a) {
          final src = _extractIterable(a.firstOrNull);
          final offset = a.length > 1 ? _toSafeInt(a[1], min: 0, max: bytes.length) : 0;
          if (src != null) {
            final count = math.min(src.length, bytes.length - offset);
            consumeSteps?.call(1 + (count >> 6));
            for (var i = 0; i < count; i++) {
              bytes[offset + i] = coerce(src[i]);
            }
          } else {
            consumeSteps?.call(1);
          }
          return null;
        });
      case 'indexOf':
        return ScriptingHostFunction.sync((a) {
          consumeSteps?.call(1);
          if (a.isEmpty) return -1;
          final from = _resolveArrayFromIndex(a, bytes.length);
          if (from == null) return -1;
          final needle = _toUint8SearchTarget(a[0]);
          if (needle == null) return -1;
          consumeSteps?.call((bytes.length - from) >> 6);
          return bytes.indexOf(needle, from);
        });
      case 'includes':
        return ScriptingHostFunction.sync((a) {
          consumeSteps?.call(1);
          if (a.isEmpty) return false;
          final from = _resolveArrayFromIndex(a, bytes.length);
          if (from == null) return false;
          final needle = _toUint8SearchTarget(a[0]);
          if (needle == null) return false;
          consumeSteps?.call((bytes.length - from) >> 6);
          return bytes.indexOf(needle, from) != -1;
        });
      case 'join':
        return ScriptingHostFunction.sync((a) {
          final sep = a.isNotEmpty && a.first != null
              ? _toJsString(
                  a.first,
                  onStep: consumeSteps != null ? () => consumeSteps(1) : null,
                )
              : ',';
          return _joinJsUint8Array(
            bytes,
            sep,
            methodName: 'Uint8Array.prototype.join',
            consumeSteps: consumeSteps,
          );
        });
      case 'forEach':
        return ScriptingHostFunction.sync((a) {
          consumeSteps?.call(1);
          final fn = _asCallable(a.firstOrNull);
          final thisArg = a.length > 1 ? a[1] : null;
          if (fn != null) {
            for (var i = 0; i < bytes.length; i++) {
              consumeSteps?.call(1);
              fn.callSync([bytes[i], i, obj], thisObj: thisArg);
            }
          }
          return null;
        });
      case 'map':
        return ScriptingHostFunction.sync((a) {
          consumeSteps?.call(1);
          final fn = _asCallable(a.firstOrNull);
          final thisArg = a.length > 1 ? a[1] : null;
          if (fn == null) {
            return createJsUint8Array(
              bytes,
              clamped: clamped,
              consumeSteps: consumeSteps,
            );
          }
          final out = Uint8List(bytes.length);
          for (var i = 0; i < bytes.length; i++) {
            consumeSteps?.call(1);
            out[i] = coerce(fn.callSync([bytes[i], i, obj], thisObj: thisArg));
          }
          final bufferObj = _createArrayBufferObject(out, consumeSteps: consumeSteps);
          return _buildUint8ArrayObject(
            out,
            bufferObj,
            0,
            clamped: clamped,
            consumeSteps: consumeSteps,
          );
        });
      case 'filter':
        return ScriptingHostFunction.sync((a) {
          consumeSteps?.call(1);
          final fn = _asCallable(a.firstOrNull);
          final thisArg = a.length > 1 ? a[1] : null;
          if (fn == null) {
            return createJsUint8Array(
              const <int>[],
              clamped: clamped,
              consumeSteps: consumeSteps,
            );
          }
          final out = <int>[];
          for (var i = 0; i < bytes.length; i++) {
            consumeSteps?.call(1);
            if (_isTruthy(fn.callSync([bytes[i], i, obj], thisObj: thisArg))) {
              out.add(bytes[i]);
            }
          }
          return createJsUint8Array(
            out,
            clamped: clamped,
            consumeSteps: consumeSteps,
          );
        });
      case 'every':
        return ScriptingHostFunction.sync((a) {
          consumeSteps?.call(1);
          final fn = _asCallable(a.firstOrNull);
          final thisArg = a.length > 1 ? a[1] : null;
          if (fn == null) return true;
          for (var i = 0; i < bytes.length; i++) {
            consumeSteps?.call(1);
            if (!_isTruthy(fn.callSync([bytes[i], i, obj], thisObj: thisArg))) return false;
          }
          return true;
        });
      case 'some':
        return ScriptingHostFunction.sync((a) {
          consumeSteps?.call(1);
          final fn = _asCallable(a.firstOrNull);
          final thisArg = a.length > 1 ? a[1] : null;
          if (fn == null) return false;
          for (var i = 0; i < bytes.length; i++) {
            consumeSteps?.call(1);
            if (_isTruthy(fn.callSync([bytes[i], i, obj], thisObj: thisArg))) return true;
          }
          return false;
        });
      case 'at':
        return ScriptingHostFunction.sync((a) {
          consumeSteps?.call(1);
          final idx = a.isNotEmpty ? _toSafeInt(a[0]) : 0;
          final norm = idx < 0 ? bytes.length + idx : idx;
          return (norm >= 0 && norm < bytes.length) ? bytes[norm] : null;
        });
      case 'toString':
        if (isNodeBuffer) {
          return ScriptingHostFunction.sync(
            (a) => _formatNodeBufferToString(
              bytes,
              a,
              consumeSteps: consumeSteps,
            ),
          );
        }
        return ScriptingHostFunction.sync(
          (_) => _joinJsUint8Array(
            bytes,
            ',',
            methodName: 'Uint8Array.prototype.toString',
            consumeSteps: consumeSteps,
          ),
        );
      default:
        return null;
    }
  }

  static Map<String, Object?> _buildUint8ArrayObject(
    Uint8List viewBytes,
    Map<String, Object?> bufferObj,
    int byteOffset, {
    required bool clamped,
    bool isNodeBuffer = false,
    void Function(int)? consumeSteps,
  }) {
    final obj = <String, Object?>{
      '__gb_uint8__': viewBytes,
      if (clamped) '__gb_uint8_clamped__': true,
      if (isNodeBuffer) '__gb_node_buffer__': true,
      if (consumeSteps != null) '__gb_uint8_step_bound__': true,
      'buffer': bufferObj,
      'byteOffset': byteOffset,
      'byteLength': viewBytes.length,
      'BYTES_PER_ELEMENT': 1,
    };
    for (final methodName in const <String>[
      'fill',
      'slice',
      'subarray',
      'set',
      'indexOf',
      'includes',
      'join',
      'forEach',
      'map',
      'filter',
      'every',
      'some',
      'at',
      'toString',
    ]) {
      obj[methodName] = _buildUint8ArrayMethod(
        obj,
        viewBytes,
        methodName,
        clamped: clamped,
        isNodeBuffer: isNodeBuffer,
        consumeSteps: consumeSteps,
      );
    }
    return obj;
  }

  /// Creates a Web/Scripting-standard `Uint8Array` (or `Uint8ClampedArray`) JS object.
  static Map<String, Object?> createJsUint8Array(
    Object? init, {
    bool clamped = false,
    bool isNodeBuffer = false,
    void Function(int)? consumeSteps,
  }) {
    final typeName = clamped ? 'Uint8ClampedArray' : 'Uint8Array';
    final coerce = clamped ? _toUint8Clamp : _toByte;
    final ab = _tryExtractArrayBuffer(init, consumeSteps: consumeSteps);
    if (ab != null) {
      consumeSteps?.call(1);
      final view = Uint8List.sublistView(ab.bytes);
      return _buildUint8ArrayObject(
        view,
        ab.bufferObj,
        0,
        clamped: clamped,
        isNodeBuffer: isNodeBuffer,
        consumeSteps: consumeSteps,
      );
    }
    final Uint8List bytes;
    if (init is num) {
      final n = _resolveBufferLength(init, typeName);
      consumeSteps?.call(1 + (n >> 6));
      bytes = Uint8List(n);
    } else if (init is Uint8List) {
      if (init.length > _maxBufferLength) {
        _throwJsRangeError('$typeName: maximum buffer length exceeded');
      }
      consumeSteps?.call(1 + (init.length >> 6));
      bytes = Uint8List.fromList(init);
    } else {
      final iter = _extractIterable(init);
      if (iter != null) {
        if (iter.length > _maxBufferLength) {
          _throwJsRangeError('$typeName: maximum buffer length exceeded');
        }
        consumeSteps?.call(1 + (iter.length >> 6));
        bytes = Uint8List(iter.length);
        for (var i = 0; i < iter.length; i++) {
          bytes[i] = coerce(iter[i]);
        }
      } else {
        consumeSteps?.call(1);
        bytes = Uint8List(0);
      }
    }
    final bufferObj = _createArrayBufferObject(bytes, consumeSteps: consumeSteps);
    return _buildUint8ArrayObject(
      bytes,
      bufferObj,
      0,
      clamped: clamped,
      isNodeBuffer: isNodeBuffer,
      consumeSteps: consumeSteps,
    );
  }

  /// ECMA-262 `%TypedArray%.prototype.includes` / `indexOf` exact target check for
  /// 8-bit unsigned integer typed arrays (`Uint8Array` / `Uint8ClampedArray`).
  /// Only finite integer JS numbers within `[0, 255]` can ever match an element
  /// (with `-0.0` matching `0`); strings, booleans, objects, NaN, infinities,
  /// non-integers, and out-of-range numbers never match.
  static int? _toUint8SearchTarget(Object? raw) {
    if (raw is! num) return null;
    if (!raw.isFinite || raw < 0 || raw > 255) return null;
    if (raw is int) return raw;
    if (raw != raw.truncateToDouble()) return null;
    return raw.toInt();
  }

  /// Bounded `Uint8Array.prototype.join` / `toString` guarded by [_maxStringLength]
  /// and optional step accounting to prevent OOM / CPU amplification DoS.
  static String _joinJsUint8Array(
    List<int> bytes,
    String sep, {
    required String methodName,
    void Function(int)? consumeSteps,
  }) {
    consumeSteps?.call(1);
    final len = bytes.length;
    if (len == 0) return '';
    if (len > _maxStringLength ||
        (len > 1 &&
            sep.isNotEmpty &&
            sep.length > (_maxStringLength - len) ~/ (len - 1))) {
      _throwJsRangeError('$methodName: maximum string length exceeded');
    }
    final sb = StringBuffer();
    for (var i = 0; i < len; i++) {
      if (i > 0 && sep.isNotEmpty) {
        if (sb.length + sep.length > _maxStringLength) {
          _throwJsRangeError('$methodName: maximum string length exceeded');
        }
        sb.write(sep);
      }
      final part = bytes[i].toString();
      if (sb.length + part.length > _maxStringLength) {
        _throwJsRangeError('$methodName: maximum string length exceeded');
      }
      sb.write(part);
      if ((i & 63) == 63) {
        consumeSteps?.call(1);
      }
    }
    consumeSteps?.call(1 + (sb.length >> 6));
    return sb.toString();
  }

  Map<String, Object?> _createIntlNumberFormat(List<Object?> args) {
    final opts = args.length > 1 && args[1] is Map
        ? Map<String, Object?>.from(args[1] as Map)
        : const <String, Object?>{};
    final style = (opts['style'] ?? 'decimal').toString().toLowerCase();
    final currency = (opts['currency'] ?? 'CNY').toString().toUpperCase();
    final defaultMaxFrac = style == 'currency' ? 2 : (style == 'percent' ? 0 : 2);
    final defaultMinFrac = style == 'currency' ? 2 : 0;
    final maxFrac = opts['maximumFractionDigits'] is num
        ? _toSafeInt(opts['maximumFractionDigits'], fallback: defaultMaxFrac)
        : defaultMaxFrac;
    final minFrac = opts['minimumFractionDigits'] is num
        ? _toSafeInt(opts['minimumFractionDigits'], fallback: defaultMinFrac)
        : defaultMinFrac;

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
        var n = _jsToNumber(a.firstOrNull).toDouble();
        if (!n.isFinite) {
          return n.isNaN ? 'NaN' : (n.isNegative ? '-Infinity' : 'Infinity');
        }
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
          dt = raw.isFinite && raw.abs() <= 8640000000000000
              ? DateTime.fromMillisecondsSinceEpoch(_toSafeInt(raw))
              : DateTime.now();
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

  Object? _defineClassSync(ScClassDecl stmt, _JsEnv env) {
    _ScClassDef? superDef;
    if (stmt.superClass != null) {
      final sv = _evalSync(stmt.superClass!, env);
      if (sv is Map && sv['__gb_class__'] is _ScClassDef) {
        superDef = sv['__gb_class__'] as _ScClassDef;
      }
    }
    return _assembleClassObjectSync(stmt, env, superDef);
  }

  Future<Object?> _defineClassAsync(ScClassDecl stmt, _JsEnv env) async {
    _ScClassDef? superDef;
    if (stmt.superClass != null) {
      final sv = await _evalAsync(stmt.superClass!, env);
      if (sv is Map && sv['__gb_class__'] is _ScClassDef) {
        superDef = sv['__gb_class__'] as _ScClassDef;
      }
    }
    return _assembleClassObjectAsync(stmt, env, superDef);
  }

  ({
    Map<String, Object?> classObj,
    _ScClassDef def,
    Map<String, Object?> protoTarget,
  }) _createClassSkeleton(ScClassDecl stmt, _JsEnv env, _ScClassDef? superDef) {
    _ScUserFunction? ctor;
    final instanceMethods = <String, ScriptingCallable>{};
    final getters = <String, ScriptingCallable>{};
    final setters = <String, ScriptingCallable>{};
    final staticMethods = <String, ScriptingCallable>{};
    final staticPrivateMethods = <String, ScriptingCallable>{};
    final instanceFields = <ScClassField>[];

    for (final m in stmt.methods) {
      final fn = _ScUserFunction(
        engine: this,
        closureEnv: env,
        params: m.params,
        body: m.body,
        isAsync: m.isAsync,
        isGenerator: m.isGenerator,
        name: m.name,
        superClass: superDef,
      );
      if (m.kind == 'constructor') {
        ctor = fn;
      } else if (m.isStatic) {
        if (m.name.startsWith('#')) {
          staticPrivateMethods[m.name] = fn;
        } else {
          staticMethods[m.name] = fn;
        }
      } else if (m.kind == 'get') {
        getters[m.name] = fn;
      } else if (m.kind == 'set') {
        setters[m.name] = fn;
      } else {
        instanceMethods[m.name] = fn;
      }
    }

    for (final f in stmt.fields) {
      if (!f.isStatic) {
        instanceFields.add(f);
      }
    }

    final classObj = <String, Object?>{
      'name': stmt.name,
    };
    classObj.addAll(staticMethods);
    if (staticPrivateMethods.isNotEmpty) {
      final priv = classObj.putIfAbsent('__gb_private__', () => <String, Object?>{})
          as Map<String, Object?>;
      priv.addAll(staticPrivateMethods);
    }

    final protoTarget = <String, Object?>{
      ...instanceMethods,
      if (getters.isNotEmpty) '__gb_getters__': Map<String, ScriptingCallable>.from(getters),
      if (setters.isNotEmpty) '__gb_setters__': Map<String, ScriptingCallable>.from(setters),
    };
    classObj['prototype'] = protoTarget;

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
        final Object? val;
        if (f.init != null) {
          final fEnv = _JsEnv(d.closureEnv)..define('this', inst);
          val = _evalSync(f.init!, fEnv);
        } else {
          val = null;
        }
        if (f.name.startsWith('#')) {
          final priv = inst.putIfAbsent('__gb_private__', () => <String, Object?>{})
              as Map<String, Object?>;
          priv[f.name] = val;
        } else if (f.init != null) {
          if (d.lookupSetter(f.name) != null) {
            _setProperty(inst, f.name, val);
          } else {
            inst[f.name] = val;
          }
        } else if (d.lookupGetter(f.name) == null && d.lookupSetter(f.name) == null) {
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

    return (classObj: classObj, def: def, protoTarget: protoTarget);
  }

  void _applyMemberDecorators(
    ScClassDecl stmt,
    Map<String, Object?> classObj,
    _ScClassDef def,
    Map<String, Object?> protoTarget,
    List<List<Object?>> methodDecFns,
    List<List<Object?>> fieldDecFns,
  ) {
    // Method decorators (applied bottom-up per TS/TC39 spec)
    for (var i = 0; i < stmt.methods.length; i++) {
      final m = stmt.methods[i];
      final decs = methodDecFns[i];
      if (decs.isEmpty) continue;
      final target = m.isStatic ? classObj : protoTarget;
      Object? currentFn;
      if (m.isStatic) {
        final privMap = classObj['__gb_private__'];
        currentFn = m.name.startsWith('#')
            ? (privMap is Map ? privMap[m.name] : null)
            : classObj[m.name];
      } else if (m.kind == 'get') {
        currentFn = def.getters[m.name];
      } else if (m.kind == 'set') {
        currentFn = def.setters[m.name];
      } else {
        currentFn = def.methods[m.name];
      }
      var descriptor = <String, Object?>{
        if (m.kind == 'get') 'get': currentFn,
        if (m.kind == 'set') 'set': currentFn,
        if (m.kind != 'get' && m.kind != 'set') 'value': currentFn,
        'writable': true,
        'enumerable': false,
        'configurable': true,
      };
      for (final dec in decs.reversed) {
        if (dec is! ScriptingCallable) continue;
        final res = dec.callSync(<Object?>[target, m.name, descriptor]);
        if (res is Map) {
          descriptor = Map<String, Object?>.from(res);
        } else if (res is ScriptingCallable) {
          if (m.kind == 'get') {
            descriptor['get'] = res;
          } else if (m.kind == 'set') {
            descriptor['set'] = res;
          } else {
            descriptor['value'] = res;
          }
        }
      }
      if (m.isStatic) {
        final nextVal = descriptor['value'];
        if (nextVal != null) {
          if (m.name.startsWith('#')) {
            final priv = classObj.putIfAbsent('__gb_private__', () => <String, Object?>{})
                as Map<String, Object?>;
            priv[m.name] = nextVal;
          } else {
            classObj[m.name] = nextVal;
          }
        }
      } else if (m.kind == 'get') {
        final g = descriptor['get'];
        if (g is ScriptingCallable) {
          def.getters[m.name] = g;
        }
      } else if (m.kind == 'set') {
        final s = descriptor['set'];
        if (s is ScriptingCallable) {
          def.setters[m.name] = s;
        }
      } else {
        final nextFn = descriptor['value'];
        if (nextFn is ScriptingCallable) {
          def.methods[m.name] = nextFn;
          protoTarget[m.name] = nextFn;
        }
      }
    }

    // Field / property decorators
    for (var i = 0; i < stmt.fields.length; i++) {
      final f = stmt.fields[i];
      final decs = fieldDecFns[i];
      if (decs.isEmpty) continue;
      final target = f.isStatic ? classObj : protoTarget;
      for (final dec in decs.reversed) {
        if (dec is! ScriptingCallable) continue;
        final res = dec.callSync(<Object?>[target, f.name]);
        if (res is Map) {
          _definePropertyImpl(target, f.name, res);
        }
      }
      if (!f.isStatic) {
        final pg = protoTarget['__gb_getters__'];
        if (pg is Map && pg[f.name] is ScriptingCallable) {
          def.getters[f.name] = pg[f.name] as ScriptingCallable;
        }
        final ps = protoTarget['__gb_setters__'];
        if (ps is Map && ps[f.name] is ScriptingCallable) {
          def.setters[f.name] = ps[f.name] as ScriptingCallable;
        }
      }
    }
  }

  Object? _applyClassDecorators(List<Object?> classDecFns, Object? classObj) {
    Object? current = classObj;
    for (final dec in classDecFns.reversed) {
      if (dec is! ScriptingCallable) continue;
      final res = dec.callSync(<Object?>[current]);
      if (res != null) {
        current = res;
      }
    }
    return current;
  }

  Object? _assembleClassObjectSync(ScClassDecl stmt, _JsEnv env, _ScClassDef? superDef) {
    final skel = _createClassSkeleton(stmt, env, superDef);
    final classObj = skel.classObj;
    final def = skel.def;
    final protoTarget = skel.protoTarget;

    final methodDecFns = [
      for (final m in stmt.methods) [for (final d in m.decorators) _evalSync(d, env)],
    ];
    final fieldDecFns = [
      for (final f in stmt.fields) [for (final d in f.decorators) _evalSync(d, env)],
    ];
    final classDecFns = [for (final d in stmt.decorators) _evalSync(d, env)];

    final staticItems = stmt.staticItems.isNotEmpty
        ? stmt.staticItems
        : [for (final f in stmt.fields) if (f.isStatic) ScClassStaticItem.field(f)];
    for (final item in staticItems) {
      if (item.field != null) {
        final f = item.field!;
        final sEnv = _JsEnv(env)..define('this', classObj);
        final val = f.init != null ? _evalSync(f.init!, sEnv) : null;
        if (f.name.startsWith('#')) {
          final priv = classObj.putIfAbsent('__gb_private__', () => <String, Object?>{})
              as Map<String, Object?>;
          priv[f.name] = val;
        } else {
          classObj[f.name] = val;
        }
      } else if (item.block != null) {
        final bEnv = _JsEnv(env)..define('this', classObj);
        _execBlockSync(item.block!, bEnv);
      }
    }

    _applyMemberDecorators(stmt, classObj, def, protoTarget, methodDecFns, fieldDecFns);
    return _applyClassDecorators(classDecFns, classObj);
  }

  Future<Object?> _assembleClassObjectAsync(ScClassDecl stmt, _JsEnv env, _ScClassDef? superDef) async {
    final skel = _createClassSkeleton(stmt, env, superDef);
    final classObj = skel.classObj;
    final def = skel.def;
    final protoTarget = skel.protoTarget;

    final methodDecFns = <List<Object?>>[];
    for (final m in stmt.methods) {
      final list = <Object?>[];
      for (final d in m.decorators) {
        list.add(await _evalAsync(d, env));
      }
      methodDecFns.add(list);
    }
    final fieldDecFns = <List<Object?>>[];
    for (final f in stmt.fields) {
      final list = <Object?>[];
      for (final d in f.decorators) {
        list.add(await _evalAsync(d, env));
      }
      fieldDecFns.add(list);
    }
    final classDecFns = <Object?>[];
    for (final d in stmt.decorators) {
      classDecFns.add(await _evalAsync(d, env));
    }

    final staticItems = stmt.staticItems.isNotEmpty
        ? stmt.staticItems
        : [for (final f in stmt.fields) if (f.isStatic) ScClassStaticItem.field(f)];
    for (final item in staticItems) {
      if (item.field != null) {
        final f = item.field!;
        final sEnv = _JsEnv(env)..define('this', classObj);
        final val = f.init != null ? await _evalAsync(f.init!, sEnv) : null;
        if (f.name.startsWith('#')) {
          final priv = classObj.putIfAbsent('__gb_private__', () => <String, Object?>{})
              as Map<String, Object?>;
          priv[f.name] = val;
        } else {
          classObj[f.name] = val;
        }
      } else if (item.block != null) {
        final bEnv = _JsEnv(env)..define('this', classObj);
        await _execBlockAsync(item.block!, bEnv);
      }
    }

    _applyMemberDecorators(stmt, classObj, def, protoTarget, methodDecFns, fieldDecFns);
    return _applyClassDecorators(classDecFns, classObj);
  }

  Map<String, Object?> _resolveOrCreateNamespaceTarget(List<String> path, _JsEnv env) {
    final rootName = path.first;
    Map<String, Object?> rootNs;
    if (env.hasLocal(rootName)) {
      final existing = env.get(rootName);
      if (existing is Map<String, Object?>) {
        rootNs = existing;
      } else if (existing is ScriptingCallable) {
        rootNs = <String, Object?>{
          '__call__': existing,
          '__gb_ns_merged__': true,
        };
        env.define(rootName, rootNs);
      } else {
        rootNs = <String, Object?>{};
        env.define(rootName, rootNs);
      }
    } else {
      rootNs = <String, Object?>{};
      env.define(rootName, rootNs);
    }
    var cur = rootNs;
    for (var i = 1; i < path.length; i++) {
      final seg = path[i];
      final existing = cur[seg];
      if (existing is Map<String, Object?>) {
        cur = existing;
      } else if (existing is ScriptingCallable) {
        final merged = <String, Object?>{
          '__call__': existing,
          '__gb_ns_merged__': true,
        };
        cur[seg] = merged;
        cur = merged;
      } else {
        final next = <String, Object?>{};
        cur[seg] = next;
        cur = next;
      }
    }
    return cur;
  }

  void _execNamespaceSync(ScNamespaceDecl stmt, _JsEnv env) {
    final targetNs = _resolveOrCreateNamespaceTarget(stmt.path, env);
    final nsEnv = _JsEnv(env);
    for (final s in stmt.body) {
      final inner = s is ScExportNamedDecl ? s.declaration : s;
      if (inner is ScFuncDecl) {
        final fn = _ScUserFunction(
          engine: this,
          closureEnv: nsEnv,
          params: inner.params,
          body: inner.body,
          isAsync: inner.isAsync,
          isGenerator: inner.isGenerator,
          name: inner.name,
        );
        nsEnv.define(inner.name, fn);
        if (s is ScExportNamedDecl) targetNs[inner.name] = fn;
      }
    }
    for (final s in stmt.body) {
      if (s is ScFuncDecl) continue;
      if (s is ScExportNamedDecl) {
        final decl = s.declaration;
        if (decl is ScFuncDecl) continue;
        if (decl != null) {
          _execStmtSync(decl, nsEnv);
          if (decl is ScVarDecl) {
            for (final item in decl.declarations) {
              for (final name in _collectPatternNames(item.pattern)) {
                targetNs[name] = nsEnv.get(name);
              }
            }
          } else if (decl is ScClassDecl) {
            targetNs[decl.name] = nsEnv.get(decl.name);
          } else if (decl is ScEnumDecl) {
            targetNs[decl.name] = nsEnv.get(decl.name);
          } else if (decl is ScNamespaceDecl) {
            targetNs[decl.path.first] = nsEnv.get(decl.path.first);
          }
        }
        for (final spec in s.specifiers) {
          targetNs[spec.local] = nsEnv.get(spec.imported);
        }
      } else {
        _execStmtSync(s, nsEnv);
      }
    }
  }

  Future<void> _execNamespaceAsync(ScNamespaceDecl stmt, _JsEnv env) async {
    final targetNs = _resolveOrCreateNamespaceTarget(stmt.path, env);
    final nsEnv = _JsEnv(env);
    for (final s in stmt.body) {
      final inner = s is ScExportNamedDecl ? s.declaration : s;
      if (inner is ScFuncDecl) {
        final fn = _ScUserFunction(
          engine: this,
          closureEnv: nsEnv,
          params: inner.params,
          body: inner.body,
          isAsync: inner.isAsync,
          isGenerator: inner.isGenerator,
          name: inner.name,
        );
        nsEnv.define(inner.name, fn);
        if (s is ScExportNamedDecl) targetNs[inner.name] = fn;
      }
    }
    for (final s in stmt.body) {
      if (s is ScFuncDecl) continue;
      if (s is ScExportNamedDecl) {
        final decl = s.declaration;
        if (decl is ScFuncDecl) continue;
        if (decl != null) {
          await _execStmtAsync(decl, nsEnv);
          if (decl is ScVarDecl) {
            for (final item in decl.declarations) {
              for (final name in _collectPatternNames(item.pattern)) {
                targetNs[name] = nsEnv.get(name);
              }
            }
          } else if (decl is ScClassDecl) {
            targetNs[decl.name] = nsEnv.get(decl.name);
          } else if (decl is ScEnumDecl) {
            targetNs[decl.name] = nsEnv.get(decl.name);
          } else if (decl is ScNamespaceDecl) {
            targetNs[decl.path.first] = nsEnv.get(decl.path.first);
          }
        }
        for (final spec in s.specifiers) {
          targetNs[spec.local] = nsEnv.get(spec.imported);
        }
      } else {
        await _execStmtAsync(s, nsEnv);
      }
    }
  }

  /// Creates a spec-compliant JS synchronous generator (`function*`).
  Map<String, Object?> _createSyncGenerator(
    _ScUserFunction fn,
    List<Object?> args, {
    Object? thisObj,
  }) {
    final callEnv = _JsEnv(fn.closureEnv);
    if (thisObj != null) callEnv.define('this', thisObj);
    if (fn.superClass != null) callEnv.define('super', _buildSuperProxy(fn.superClass!, thisObj));
    for (var i = 0; i < fn.params.length; i++) {
      final p = fn.params[i];
      if (p.isRest) {
        _bindPatternSync(p.pattern, args.skip(i).toList(), callEnv, isConst: false);
        break;
      }
      _bindPatternSync(p.pattern, i < args.length ? args[i] : null, callEnv, isConst: false);
    }

    final bodyStmts = fn.body is ScBlockStmt
        ? (fn.body as ScBlockStmt).body
        : <ScStmt>[ScReturnStmt(fn.body as ScExpr)];

    // Hoist inner function declarations
    for (final s in bodyStmts) {
      if (s is ScFuncDecl) {
        callEnv.define(
          s.name,
          _ScUserFunction(
            engine: this,
            closureEnv: callEnv,
            params: s.params,
            body: s.body,
            isAsync: s.isAsync,
            isGenerator: s.isGenerator,
            name: s.name,
          ),
        );
      }
    }

    final stack = <_SyncGenFrame>[_SyncBlockFrame(bodyStmts, callEnv)];
    var done = false;
    var started = false;

    Object? evalGenExpr(ScExpr expr, _JsEnv env, List<Object?> yieldResults, List<int> cursor) {
      if (expr is ScYieldExpr) {
        final idx = cursor[0]++;
        if (idx < yieldResults.length) {
          return yieldResults[idx];
        }
        final val = expr.argument != null ? evalGenExpr(expr.argument!, env, yieldResults, cursor) : null;
        throw _SyncYieldPause(val, delegate: expr.delegate);
      }
      if (!_containsYield(expr)) {
        return _evalSync(expr, env);
      }
      if (expr is ScBinaryExpr) {
        if (expr.op == '&&') {
          final l = evalGenExpr(expr.left, env, yieldResults, cursor);
          return _isTruthy(l) ? evalGenExpr(expr.right, env, yieldResults, cursor) : l;
        }
        if (expr.op == '||') {
          final l = evalGenExpr(expr.left, env, yieldResults, cursor);
          return _isTruthy(l) ? l : evalGenExpr(expr.right, env, yieldResults, cursor);
        }
        if (expr.op == '??') {
          final l = evalGenExpr(expr.left, env, yieldResults, cursor);
          return l ?? evalGenExpr(expr.right, env, yieldResults, cursor);
        }
        final l = evalGenExpr(expr.left, env, yieldResults, cursor);
        final r = evalGenExpr(expr.right, env, yieldResults, cursor);
        if (expr.op == 'in') return _hasProperty(r, l);
        return _applyBinary(expr.op, l, r, onStep: _tickStep);
      }
      if (expr is ScUnaryExpr) {
        return _applyUnary(expr.op, evalGenExpr(expr.argument, env, yieldResults, cursor));
      }
      if (expr is ScConditionalExpr) {
        final t = evalGenExpr(expr.test, env, yieldResults, cursor);
        return _isTruthy(t)
            ? evalGenExpr(expr.consequent, env, yieldResults, cursor)
            : evalGenExpr(expr.alternate, env, yieldResults, cursor);
      }
      if (expr is ScAssignExpr) {
        final rhs = evalGenExpr(expr.right, env, yieldResults, cursor);
        final next = expr.op == '='
            ? rhs
            : _applyCompoundAssign(
                expr.op,
                evalGenExpr(expr.left, env, yieldResults, cursor),
                () => rhs,
                onStep: _tickStep,
              );
        _assignTargetSync(expr.left, next, env);
        return next;
      }
      if (expr is ScArrayExpr) {
        final out = <Object?>[];
        for (final e in expr.elements) {
          final v = evalGenExpr(e.expr, env, yieldResults, cursor);
          if (e.isSpread) {
            final iter = _extractIterable(v);
            if (iter != null) {
              if (out.length + iter.length > _maxArrayLength) {
                _throwJsRangeError('Array literal: maximum array length exceeded');
              }
              _consumeSteps(iter.length >> 4);
              out.addAll(iter);
            } else if (v is String) {
              final cps = _iterateStringCodePoints(v, methodName: 'Array literal');
              if (out.length + cps.length > _maxArrayLength) {
                _throwJsRangeError('Array literal: maximum array length exceeded');
              }
              out.addAll(cps);
            }
          } else {
            if (out.length >= _maxArrayLength) {
              _throwJsRangeError('Array literal: maximum array length exceeded');
            }
            out.add(v);
          }
        }
        return out;
      }
      if (expr is ScCallExpr) {
        final callee = evalGenExpr(expr.callee, env, yieldResults, cursor);
        final callArgs = <Object?>[
          for (final a in expr.args) evalGenExpr(a.expr, env, yieldResults, cursor),
        ];
        return _invokeCallableSync(callee, callArgs);
      }
      if (expr is ScTemplateLiteralExpr) {
        final sb = StringBuffer();
        for (final p in expr.parts) {
          final String part;
          if (p.text != null) {
            part = p.text!;
          } else if (p.expr != null) {
            part = _toJsString(
              evalGenExpr(p.expr!, env, yieldResults, cursor),
              onStep: _tickStep,
            );
          } else {
            continue;
          }
          if (sb.length + part.length > _maxStringLength) {
            _throwJsRangeError('Invalid string length');
          }
          sb.write(part);
        }
        return sb.toString();
      }
      return _evalSync(expr, env);
    }

    Map<String, Object?> step({Object? sent, bool isReturn = false, bool isThrow = false}) {
      if (done) {
        if (isThrow) throw _JsThrown(sent);
        return <String, Object?>{'value': isReturn ? sent : null, 'done': true};
      }
      if (!started && isReturn) {
        done = true;
        return <String, Object?>{'value': sent, 'done': true};
      }
      if (!started && isThrow) {
        done = true;
        throw _JsThrown(sent);
      }

      Object? pendingAbrupt;
      if (started) {
        if (isReturn) {
          pendingAbrupt = _ReturnSignal(sent);
        } else if (isThrow) {
          pendingAbrupt = _JsThrown(sent);
        } else if (stack.isNotEmpty && stack.last is _SyncYieldStarFrame) {
          final ysf = stack.last as _SyncYieldStarFrame;
          ysf.pendingSent = sent;
        } else if (stack.isNotEmpty && stack.last is _SyncExprResumeFrame) {
          (stack.last as _SyncExprResumeFrame).yieldResults.add(sent);
        }
      }
      started = true;

      while (stack.isNotEmpty) {
        _tickStep();
        final top = stack.last;

        if (pendingAbrupt != null) {
          if (top is _SyncYieldStarFrame) {
            if (pendingAbrupt is _ReturnSignal) {
              final retFn = top.returnFn;
              stack.removeLast();
              if (retFn != null) {
                final r = retFn.callSync([pendingAbrupt.value], thisObj: top.iterator);
                if (r is Map && !_isTruthy(r['done'])) {
                  return <String, Object?>{'value': r['value'], 'done': false};
                }
              }
              continue;
            }
            if (pendingAbrupt is ScriptingJsException && top.throwFn != null) {
              final errVal = pendingAbrupt.value;
              pendingAbrupt = null;
              try {
                final r = top.throwFn!.callSync([errVal], thisObj: top.iterator);
                if (r is Map && !_isTruthy(r['done'])) {
                  return <String, Object?>{'value': r['value'], 'done': false};
                }
                stack.removeLast();
                if (stack.isNotEmpty && stack.last is _SyncExprResumeFrame) {
                  (stack.last as _SyncExprResumeFrame).yieldResults.add(r is Map ? r['value'] : null);
                }
                continue;
              } catch (e) {
                stack.removeLast();
                pendingAbrupt = e;
                continue;
              }
            }
            stack.removeLast();
            continue;
          }
          if (top is _SyncTryFrame) {
            if (top.phase == 0 && pendingAbrupt is ScriptingJsException && top.stmt.catchBlock != null) {
              top.phase = 1;
              final cEnv = _JsEnv(top.env);
              if (top.stmt.catchPattern != null) {
                _bindPatternSync(top.stmt.catchPattern!, pendingAbrupt.value, cEnv, isConst: false);
              } else if (top.stmt.catchParam != null) {
                cEnv.define(top.stmt.catchParam!, pendingAbrupt.value);
              }
              pendingAbrupt = null;
              stack.add(_SyncBlockFrame(top.stmt.catchBlock!.body, cEnv));
              continue;
            }
            if (top.phase < 2 && top.stmt.finallyBlock != null) {
              top.phase = 2;
              top.pendingAbrupt = pendingAbrupt;
              pendingAbrupt = null;
              stack.add(_SyncBlockFrame(top.stmt.finallyBlock!.body, _JsEnv(top.env)));
              continue;
            }
            stack.removeLast();
            continue;
          }
          if (top is _SyncLoopFrame) {
            if (pendingAbrupt is _BreakSignal &&
                (pendingAbrupt.label == null || pendingAbrupt.label == top.label)) {
              pendingAbrupt = null;
              stack.removeLast();
              continue;
            }
            if (pendingAbrupt is _ContinueSignal &&
                (pendingAbrupt.label == null || pendingAbrupt.label == top.label)) {
              pendingAbrupt = null;
              continue;
            }
          }
          stack.removeLast();
          continue;
        }

        try {
          if (top is _SyncYieldStarFrame) {
            final res = top.nextFn.callSync(
              top.hasStepped ? [top.pendingSent] : const [],
              thisObj: top.iterator,
            );
            top.hasStepped = true;
            top.pendingSent = null;
            if (res is Map && !_isTruthy(res['done'])) {
              return <String, Object?>{'value': res['value'], 'done': false};
            }
            final finalVal = res is Map ? res['value'] : null;
            stack.removeLast();
            if (stack.isNotEmpty && stack.last is _SyncExprResumeFrame) {
              (stack.last as _SyncExprResumeFrame).yieldResults.add(finalVal);
            }
            continue;
          }

          if (top is _SyncExprResumeFrame) {
            final cursor = <int>[0];
            final val = evalGenExpr(top.expr, top.env, top.yieldResults, cursor);
            stack.removeLast();
            top.onComplete(val);
            continue;
          }

          if (top is _SyncTryFrame) {
            if (top.phase == 0) {
              if (!top.enteredTry) {
                top.enteredTry = true;
                stack.add(_SyncBlockFrame(top.stmt.block.body, _JsEnv(top.env)));
                continue;
              }
              if (top.stmt.finallyBlock != null) {
                top.phase = 2;
                stack.add(_SyncBlockFrame(top.stmt.finallyBlock!.body, _JsEnv(top.env)));
                continue;
              }
              stack.removeLast();
              continue;
            }
            if (top.phase == 1) {
              if (top.stmt.finallyBlock != null) {
                top.phase = 2;
                stack.add(_SyncBlockFrame(top.stmt.finallyBlock!.body, _JsEnv(top.env)));
                continue;
              }
              stack.removeLast();
              continue;
            }
            final saved = top.pendingAbrupt;
            stack.removeLast();
            if (saved != null) pendingAbrupt = saved;
            continue;
          }

          if (top is _SyncWhileFrame) {
            if (_isTruthy(_evalSync(top.stmt.test, top.env))) {
              stack.add(_SyncBlockFrame(
                top.stmt.body is ScBlockStmt ? (top.stmt.body as ScBlockStmt).body : [top.stmt.body],
                _JsEnv(top.env),
              ));
            } else {
              stack.removeLast();
            }
            continue;
          }

          if (top is _SyncDoWhileFrame) {
            if (top.first || _isTruthy(_evalSync(top.stmt.test, top.env))) {
              top.first = false;
              stack.add(_SyncBlockFrame(
                top.stmt.body is ScBlockStmt ? (top.stmt.body as ScBlockStmt).body : [top.stmt.body],
                _JsEnv(top.env),
              ));
            } else {
              stack.removeLast();
            }
            continue;
          }

          if (top is _SyncForFrame) {
            if (!top.initialized) {
              top.initialized = true;
              if (top.stmt.init is ScVarDecl) {
                _execStmtSync(top.stmt.init as ScVarDecl, top.loopEnv);
              } else if (top.stmt.init is ScExpr) {
                _evalSync(top.stmt.init as ScExpr, top.loopEnv);
              }
            } else if (top.needsUpdate) {
              top.needsUpdate = false;
              if (top.stmt.update != null) _evalSync(top.stmt.update!, top.loopEnv);
            }
            if (top.stmt.test == null || _isTruthy(_evalSync(top.stmt.test!, top.loopEnv))) {
              top.needsUpdate = true;
              stack.add(_SyncBlockFrame(
                top.stmt.body is ScBlockStmt ? (top.stmt.body as ScBlockStmt).body : [top.stmt.body],
                _JsEnv(top.loopEnv),
              ));
            } else {
              stack.removeLast();
            }
            continue;
          }

          if (top is _SyncForOfFrame) {
            if (top.index < top.items.length) {
              final item = top.items[top.index++];
              final iterEnv = _JsEnv(top.env);
              if (top.stmt.declKind == null && top.stmt.left is ScIdentPattern) {
                top.env.set((top.stmt.left as ScIdentPattern).name, item);
              } else {
                _bindPatternSync(top.stmt.left, item, iterEnv, isConst: top.stmt.declKind == 'const');
              }
              stack.add(_SyncBlockFrame(
                top.stmt.body is ScBlockStmt ? (top.stmt.body as ScBlockStmt).body : [top.stmt.body],
                iterEnv,
              ));
            } else {
              stack.removeLast();
            }
            continue;
          }

          if (top is _SyncBlockFrame) {
            if (top.index >= top.stmts.length) {
              stack.removeLast();
              continue;
            }
            final stmt = top.stmts[top.index++];
            if (stmt is ScEmptyStmt || stmt is ScFuncDecl) continue;
            if (stmt is ScBlockStmt) {
              stack.add(_SyncBlockFrame(stmt.body, _JsEnv(top.env)));
              continue;
            }
            if (stmt is ScExprStmt) {
              if (_containsYield(stmt.expr)) {
                stack.add(_SyncExprResumeFrame(stmt.expr, top.env, (_) {}));
              } else {
                _evalSync(stmt.expr, top.env);
              }
              continue;
            }
            if (stmt is ScVarDecl) {
              var pushed = false;
              for (var dIdx = 0; dIdx < stmt.declarations.length; dIdx++) {
                final d = stmt.declarations[dIdx];
                if (d.init != null && _containsYield(d.init!)) {
                  // Push remaining declarations after this one
                  if (dIdx + 1 < stmt.declarations.length) {
                    top.stmts = [
                      ...top.stmts.sublist(0, top.index),
                      ScVarDecl(kind: stmt.kind, declarations: stmt.declarations.sublist(dIdx + 1)),
                      ...top.stmts.sublist(top.index),
                    ];
                  }
                  stack.add(_SyncExprResumeFrame(
                    d.init!,
                    top.env,
                    (v) => _bindPatternSync(d.pattern, v, top.env, isConst: stmt.kind == 'const'),
                  ));
                  pushed = true;
                  break;
                }
                final val = d.init != null ? _evalSync(d.init!, top.env) : null;
                _bindPatternSync(d.pattern, val, top.env, isConst: stmt.kind == 'const');
              }
              if (pushed) continue;
              continue;
            }
            if (stmt is ScReturnStmt) {
              if (stmt.argument != null && _containsYield(stmt.argument!)) {
                stack.add(_SyncExprResumeFrame(
                  stmt.argument!,
                  top.env,
                  (v) => throw _ReturnSignal(v),
                ));
                continue;
              }
              pendingAbrupt = _ReturnSignal(stmt.argument != null ? _evalSync(stmt.argument!, top.env) : null);
              continue;
            }
            if (stmt is ScThrowStmt) {
              pendingAbrupt = _JsThrown(_evalSync(stmt.argument, top.env));
              continue;
            }
            if (stmt is ScBreakStmt) {
              pendingAbrupt = _BreakSignal(stmt.label);
              continue;
            }
            if (stmt is ScContinueStmt) {
              pendingAbrupt = _ContinueSignal(stmt.label);
              continue;
            }
            if (stmt is ScIfStmt) {
              if (_isTruthy(_evalSync(stmt.test, top.env))) {
                stack.add(_SyncBlockFrame(
                  stmt.consequent is ScBlockStmt ? (stmt.consequent as ScBlockStmt).body : [stmt.consequent],
                  _JsEnv(top.env),
                ));
              } else if (stmt.alternate != null) {
                stack.add(_SyncBlockFrame(
                  stmt.alternate is ScBlockStmt ? (stmt.alternate as ScBlockStmt).body : [stmt.alternate!],
                  _JsEnv(top.env),
                ));
              }
              continue;
            }
            if (stmt is ScWhileStmt) {
              stack.add(_SyncWhileFrame(stmt, top.env));
              continue;
            }
            if (stmt is ScDoWhileStmt) {
              stack.add(_SyncDoWhileFrame(stmt, top.env));
              continue;
            }
            if (stmt is ScForStmt) {
              stack.add(_SyncForFrame(stmt, _JsEnv(top.env)));
              continue;
            }
            if (stmt is ScForOfInStmt) {
              final rhs = _evalSync(stmt.right, top.env);
              final items = stmt.isIn
                  ? _enumerableKeysOf(rhs)
                  : (_extractIterable(rhs) ?? (rhs is String ? _iterateStringCodePoints(rhs) : const <Object?>[]));
              stack.add(_SyncForOfFrame(stmt, items.toList(), top.env));
              continue;
            }
            if (stmt is ScTryStmt) {
              stack.add(_SyncTryFrame(stmt, top.env));
              continue;
            }
            // Fallback for non-yielding statements (enum, class, namespace, switch, etc.)
            _execStmtSync(stmt, top.env);
            continue;
          }
        } on _SyncYieldPause catch (pause) {
          if (pause.delegate) {
            final sub = pause.value;
            Map<String, Object?>? subIter;
            if (sub is Map && sub['Symbol(Symbol.iterator)'] is ScriptingCallable) {
              final res = (sub['Symbol(Symbol.iterator)'] as ScriptingCallable).callSync(const [], thisObj: sub);
              if (res is Map<String, Object?>) subIter = res;
            } else {
              final list = _extractIterable(sub) ?? (sub is String ? _iterateStringCodePoints(sub) : const <Object?>[]);
              var idx = 0;
              subIter = <String, Object?>{
                'next': ScriptingHostFunction.sync((_) {
                  if (idx < list.length) {
                    return <String, Object?>{'value': list[idx++], 'done': false};
                  }
                  return const <String, Object?>{'value': null, 'done': true};
                }),
              };
            }
            if (subIter != null && subIter['next'] is ScriptingCallable) {
              stack.add(_SyncYieldStarFrame(
                iterator: subIter,
                nextFn: subIter['next'] as ScriptingCallable,
                returnFn: subIter['return'] is ScriptingCallable ? subIter['return'] as ScriptingCallable : null,
                throwFn: subIter['throw'] is ScriptingCallable ? subIter['throw'] as ScriptingCallable : null,
              ));
              continue;
            }
          }
          return <String, Object?>{'value': pause.value, 'done': false};
        } on _ReturnSignal catch (r) {
          pendingAbrupt = r;
        } on _BreakSignal catch (b) {
          pendingAbrupt = b;
        } on _ContinueSignal catch (c) {
          pendingAbrupt = c;
        } on ScriptingJsException catch (err) {
          pendingAbrupt = err;
        }
      }

      done = true;
      if (pendingAbrupt is _ReturnSignal) {
        return <String, Object?>{'value': pendingAbrupt.value, 'done': true};
      }
      if (pendingAbrupt is ScriptingJsException) {
        throw pendingAbrupt;
      }
      return const <String, Object?>{'value': null, 'done': true};
    }

    late final Map<String, Object?> genObj;
    genObj = <String, Object?>{
      '__gb_generator__': true,
      'next': ScriptingHostFunction.sync((a) => step(sent: a.firstOrNull)),
      'return': ScriptingHostFunction.sync((a) => step(sent: a.firstOrNull, isReturn: true)),
      'throw': ScriptingHostFunction.sync((a) => step(sent: a.firstOrNull, isThrow: true)),
      'Symbol(Symbol.iterator)': ScriptingHostFunction.sync((_) => genObj),
    };
    return genObj;
  }

  static bool _containsYield(ScNode? node) {
    if (node == null) return false;
    if (node is ScYieldExpr) return true;
    if (node is ScBinaryExpr) return _containsYield(node.left) || _containsYield(node.right);
    if (node is ScUnaryExpr) return _containsYield(node.argument);
    if (node is ScAssignExpr) return _containsYield(node.left) || _containsYield(node.right);
    if (node is ScConditionalExpr) {
      return _containsYield(node.test) || _containsYield(node.consequent) || _containsYield(node.alternate);
    }
    if (node is ScCallExpr) {
      return _containsYield(node.callee) || node.args.any((a) => _containsYield(a.expr));
    }
    if (node is ScArrayExpr) return node.elements.any((e) => _containsYield(e.expr));
    if (node is ScObjectExpr) return node.entries.any((e) => _containsYield(e.value) || _containsYield(e.keyExpr));
    if (node is ScTemplateLiteralExpr) return node.parts.any((p) => _containsYield(p.expr));
    if (node is ScMemberExpr) return _containsYield(node.object) || _containsYield(node.property);
    if (node is ScSequenceExpr) return node.expressions.any(_containsYield);
    return false;
  }

  Future<Object?> _yieldStarAsync(_AsyncGenContext ctx, Object? sub) async {
    Future<Object?> unwrap(Object? v) async {
      if (v is ScriptingPromise) return await v.future;
      if (v is Future) return await v;
      return v;
    }

    if (sub is Map && sub['Symbol(Symbol.asyncIterator)'] is ScriptingCallable) {
      final iter = (sub['Symbol(Symbol.asyncIterator)'] as ScriptingCallable).callSync(const [], thisObj: sub);
      if (iter is Map && iter['next'] is ScriptingCallable) {
        final nextFn = iter['next'] as ScriptingCallable;
        Object? sent;
        var first = true;
        while (true) {
          final step = await unwrap(nextFn.callSync(first ? const [] : [sent], thisObj: iter));
          first = false;
          if (step is! Map || _isTruthy(step['done'])) {
            return step is Map ? step['value'] : null;
          }
          sent = await ctx.yieldValue(await unwrap(step['value']));
        }
      }
    }
    if (sub is Map && sub['Symbol(Symbol.iterator)'] is ScriptingCallable) {
      final iter = (sub['Symbol(Symbol.iterator)'] as ScriptingCallable).callSync(const [], thisObj: sub);
      if (iter is Map && iter['next'] is ScriptingCallable) {
        final nextFn = iter['next'] as ScriptingCallable;
        Object? sent;
        var first = true;
        while (true) {
          final step = nextFn.callSync(first ? const [] : [sent], thisObj: iter);
          first = false;
          if (step is! Map || _isTruthy(step['done'])) {
            return step is Map ? step['value'] : null;
          }
          sent = await ctx.yieldValue(await unwrap(step['value']));
        }
      }
    }
    final list = _extractIterable(sub) ?? (sub is String ? _iterateStringCodePoints(sub) : const <Object?>[]);
    for (final item in list) {
      await ctx.yieldValue(await unwrap(item));
    }
    return null;
  }

  /// Creates a spec-compliant JS asynchronous generator (`async function*`).
  Map<String, Object?> _createAsyncGenerator(
    _ScUserFunction fn,
    List<Object?> args, {
    Object? thisObj,
  }) {
    final ctx = _AsyncGenContext();

    void startCoroutine() {
      ctx.started = true;
      unawaited(() async {
        final callEnv = _JsEnv(fn.closureEnv);
        if (thisObj != null) callEnv.define('this', thisObj);
        if (fn.superClass != null) callEnv.define('super', _buildSuperProxy(fn.superClass!, thisObj));
        for (var i = 0; i < fn.params.length; i++) {
          final p = fn.params[i];
          if (p.isRest) {
            await _bindPatternAsync(p.pattern, args.skip(i).toList(), callEnv, isConst: false);
            break;
          }
          await _bindPatternAsync(p.pattern, i < args.length ? args[i] : null, callEnv, isConst: false);
        }
        _asyncGenStack.add(ctx);
        try {
          Object? finalValue;
          if (fn.body is ScBlockStmt) {
            await _execBlockAsync(fn.body as ScBlockStmt, callEnv);
          } else if (fn.body is ScExpr) {
            finalValue = await _evalAsync(fn.body as ScExpr, callEnv);
          }
          ctx.done = true;
          final step = ctx.pendingStep;
          ctx.pendingStep = null;
          if (step != null && !step.isCompleted) {
            step.complete(<String, Object?>{'value': finalValue, 'done': true});
          }
        } on _ReturnSignal catch (r) {
          ctx.done = true;
          final step = ctx.pendingStep;
          ctx.pendingStep = null;
          if (step != null && !step.isCompleted) {
            step.complete(<String, Object?>{'value': r.value, 'done': true});
          }
        } catch (err) {
          ctx.done = true;
          final step = ctx.pendingStep;
          ctx.pendingStep = null;
          if (step != null && !step.isCompleted) {
            step.completeError(err);
          }
        } finally {
          _asyncGenStack.remove(ctx);
        }
      }());
    }

    ScriptingPromise drive(_AsyncGenResume cmd) {
      if (ctx.done) {
        if (cmd.isThrow) {
          return ScriptingPromise(Future<Object?>.error(_JsThrown(cmd.value)));
        }
        return ScriptingPromise(
          Future<Object?>.value(<String, Object?>{'value': cmd.isReturn ? cmd.value : null, 'done': true}),
        );
      }
      if (!ctx.started) {
        if (cmd.isReturn) {
          ctx.done = true;
          return ScriptingPromise(Future<Object?>.value(<String, Object?>{'value': cmd.value, 'done': true}));
        }
        if (cmd.isThrow) {
          ctx.done = true;
          return ScriptingPromise(Future<Object?>.error(_JsThrown(cmd.value)));
        }
        final stepCompleter = Completer<Map<String, Object?>>();
        ctx.pendingStep = stepCompleter;
        startCoroutine();
        return ScriptingPromise(stepCompleter.future);
      }
      final stepCompleter = Completer<Map<String, Object?>>();
      ctx.pendingStep = stepCompleter;
      final resume = ctx.resumeCompleter;
      ctx.resumeCompleter = null;
      if (resume != null && !resume.isCompleted) {
        resume.complete(cmd);
      }
      return ScriptingPromise(stepCompleter.future);
    }

    late final Map<String, Object?> genObj;
    genObj = <String, Object?>{
      '__gb_async_generator__': true,
      'next': ScriptingHostFunction.sync((a) => drive(_AsyncGenResume.next(a.firstOrNull))),
      'return': ScriptingHostFunction.sync((a) => drive(_AsyncGenResume.ret(a.firstOrNull))),
      'throw': ScriptingHostFunction.sync((a) => drive(_AsyncGenResume.err(a.firstOrNull))),
      'Symbol(Symbol.asyncIterator)': ScriptingHostFunction.sync((_) => genObj),
    };
    return genObj;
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
            isGenerator: stmt.isGenerator,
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
          isGenerator: f.isGenerator,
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
          isGenerator: f.isGenerator,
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
        } else if (d is ScNamespaceDecl) {
          exports[d.path.first] = env.get(d.path.first);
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

  void _consumeSteps(int count) {
    if (count <= 0) return;
    _steps += count;
    if (_steps > _maxSteps) {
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
      final list = _extractIterable(src) ?? (src is String ? _iterateStringCodePoints(src) : const <Object?>[]);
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
            isGenerator: stmt.isGenerator,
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
    if (stmt is ScNamespaceDecl) {
      _execNamespaceSync(stmt, env);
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
      var abortedByResourceLimit = false;
      try {
        _execBlockSync(stmt.block, _JsEnv(env));
      } on ScriptingJsException catch (err) {
        if (stmt.catchBlock != null) {
          final cEnv = _JsEnv(env);
          try {
            if (stmt.catchPattern != null) {
              _bindPatternSync(stmt.catchPattern!, err.value, cEnv, isConst: false);
            } else if (stmt.catchParam != null) {
              cEnv.define(stmt.catchParam!, err.value);
            }
            _execBlockSync(stmt.catchBlock!, cEnv);
          } on _ScriptingResourceLimitError {
            abortedByResourceLimit = true;
            rethrow;
          }
        } else {
          rethrow;
        }
      } catch (err) {
        if (err is _ScriptingResourceLimitError) {
          abortedByResourceLimit = true;
          rethrow;
        }
        if (err is _ReturnSignal || err is _BreakSignal || err is _ContinueSignal) rethrow;
        if (stmt.catchBlock != null) {
          final cEnv = _JsEnv(env);
          final errObj = <String, Object?>{
            '__gb_error__': true,
            'name': 'Error',
            'message': err.toString(),
          };
          try {
            if (stmt.catchPattern != null) {
              _bindPatternSync(stmt.catchPattern!, errObj, cEnv, isConst: false);
            } else if (stmt.catchParam != null) {
              cEnv.define(stmt.catchParam!, errObj);
            }
            _execBlockSync(stmt.catchBlock!, cEnv);
          } on _ScriptingResourceLimitError {
            abortedByResourceLimit = true;
            rethrow;
          }
        } else {
          rethrow;
        }
      } finally {
        if (!abortedByResourceLimit && stmt.finallyBlock != null) {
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
      if (stmt.isIn) {
        final keys = _enumerableKeysOf(rhs);
        for (final key in keys) {
          _tickStep();
          final iterEnv = _JsEnv(env);
          if (stmt.declKind == null && stmt.left is ScIdentPattern) {
            env.set((stmt.left as ScIdentPattern).name, key);
          } else {
            _bindPatternSync(stmt.left, key, iterEnv, isConst: stmt.declKind == 'const');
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
        return;
      }
      if (rhs is Map && rhs['Symbol(Symbol.iterator)'] is ScriptingCallable) {
        final iterFn = rhs['Symbol(Symbol.iterator)'] as ScriptingCallable;
        final iterator = iterFn.callSync(const [], thisObj: rhs);
        if (iterator is Map && iterator['next'] is ScriptingCallable) {
          final nextFn = iterator['next'] as ScriptingCallable;
          final returnFn = iterator['return'] is ScriptingCallable
              ? iterator['return'] as ScriptingCallable
              : null;
          while (true) {
            _tickStep();
            final step = nextFn.callSync(const [], thisObj: iterator);
            if (step is! Map || _isTruthy(step['done'])) break;
            final item = step['value'];
            final iterEnv = _JsEnv(env);
            if (stmt.declKind == null && stmt.left is ScIdentPattern) {
              env.set((stmt.left as ScIdentPattern).name, item);
            } else {
              _bindPatternSync(stmt.left, item, iterEnv, isConst: stmt.declKind == 'const');
            }
            try {
              _execStmtSync(stmt.body, iterEnv);
            } on _BreakSignal catch (b) {
              returnFn?.callSync(const [], thisObj: iterator);
              if (b.label != null && b.label != label) rethrow;
              break;
            } on _ContinueSignal catch (c) {
              if (c.label != null && c.label != label) rethrow;
              continue;
            } on _ReturnSignal {
              returnFn?.callSync(const [], thisObj: iterator);
              rethrow;
            }
          }
          return;
        }
      }
      final Iterable<Object?> items =
          _extractIterable(rhs) ?? (rhs is String ? _iterateStringCodePoints(rhs) : const <Object?>[]);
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
      return _createScRegExp(<Object?>[expr.pattern, expr.flags], isConstructor: true);
    }
    if (expr is ScIdentExpr) return env.get(expr.name);
    if (expr is ScTemplateLiteralExpr) {
      final sb = StringBuffer();
      for (final p in expr.parts) {
        final String part;
        if (p.text != null) {
          part = p.text!;
        } else if (p.expr != null) {
          part = _toJsString(_evalSync(p.expr!, env), onStep: _tickStep);
        } else {
          continue;
        }
        if (sb.length + part.length > _maxStringLength) {
          _throwJsRangeError('Invalid string length');
        }
        sb.write(part);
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
            if (out.length + iter.length > _maxArrayLength) {
              _throwJsRangeError('Array literal: maximum array length exceeded');
            }
            _consumeSteps(iter.length >> 4);
            out.addAll(iter);
          } else if (val is String) {
            final cps = _iterateStringCodePoints(val, methodName: 'Array literal');
            if (out.length + cps.length > _maxArrayLength) {
              _throwJsRangeError('Array literal: maximum array length exceeded');
            }
            out.addAll(cps);
          }
        } else {
          if (out.length >= _maxArrayLength) {
            _throwJsRangeError('Array literal: maximum array length exceeded');
          }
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
        isGenerator: expr.isGenerator,
        name: expr.name,
      );
    }
    if (expr is ScUnaryExpr) {
      if (expr.op == 'delete' && expr.argument is ScMemberExpr) {
        final m = expr.argument as ScMemberExpr;
        final target = _evalSync(m.object, env);
        final prop = m.computed ? _evalSync(m.property, env) : (m.property as ScLiteralExpr).value;
        return _deleteProperty(target, prop);
      }
      final v = _evalSync(expr.argument, env);
      return _applyUnary(expr.op, v);
    }
    if (expr is ScUpdateExpr) {
      final oldNum = _jsToNumber(_evalSync(expr.argument, env));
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
      if (expr.op == 'in') return _hasProperty(r, l);
      return _applyBinary(expr.op, l, r, onStep: _tickStep);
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
        next = _applyCompoundAssign(
          expr.op,
          prev,
          () => _evalSync(expr.right, env),
          onStep: _tickStep,
        );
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
      if (callee is _ScProxy) {
        final args = _evalCallArgsSync(expr.args, env);
        final res = _invokeCallableSync(callee, args, thisObj: thisObj);
        return res is Future ? ScriptingPromise(res) : res;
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
      return _constructTargetSync(callee, args);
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
      if (a.isSpread) {
        final iter = _extractIterable(val);
        if (iter != null) {
          out.addAll(iter);
        } else if (val is String) {
          out.addAll(_iterateStringCodePoints(val));
        }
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
      final list = _extractIterable(value) ?? (value is String ? _iterateStringCodePoints(value) : const <Object?>[]);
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
      final list = _extractIterable(src) ?? (src is String ? _iterateStringCodePoints(src) : const <Object?>[]);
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
            isGenerator: stmt.isGenerator,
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
    if (stmt is ScNamespaceDecl) {
      await _execNamespaceAsync(stmt, env);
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
      var abortedByResourceLimit = false;
      try {
        await _execBlockAsync(stmt.block, _JsEnv(env));
      } on ScriptingJsException catch (err) {
        if (stmt.catchBlock != null) {
          final cEnv = _JsEnv(env);
          try {
            if (stmt.catchPattern != null) {
              await _bindPatternAsync(stmt.catchPattern!, err.value, cEnv, isConst: false);
            } else if (stmt.catchParam != null) {
              cEnv.define(stmt.catchParam!, err.value);
            }
            await _execBlockAsync(stmt.catchBlock!, cEnv);
          } on _ScriptingResourceLimitError {
            abortedByResourceLimit = true;
            rethrow;
          }
        } else {
          rethrow;
        }
      } catch (err) {
        if (err is _ScriptingResourceLimitError) {
          abortedByResourceLimit = true;
          rethrow;
        }
        if (err is _ReturnSignal || err is _BreakSignal || err is _ContinueSignal) rethrow;
        if (stmt.catchBlock != null) {
          final cEnv = _JsEnv(env);
          final errObj = <String, Object?>{
            '__gb_error__': true,
            'name': 'Error',
            'message': err.toString(),
          };
          try {
            if (stmt.catchPattern != null) {
              await _bindPatternAsync(stmt.catchPattern!, errObj, cEnv, isConst: false);
            } else if (stmt.catchParam != null) {
              cEnv.define(stmt.catchParam!, errObj);
            }
            await _execBlockAsync(stmt.catchBlock!, cEnv);
          } on _ScriptingResourceLimitError {
            abortedByResourceLimit = true;
            rethrow;
          }
        } else {
          rethrow;
        }
      } finally {
        if (!abortedByResourceLimit && stmt.finallyBlock != null) {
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
      if (stmt.isIn) {
        final keys = _enumerableKeysOf(rhs);
        for (final key in keys) {
          _tickStep();
          final iterEnv = _JsEnv(env);
          if (stmt.declKind == null && stmt.left is ScIdentPattern) {
            env.set((stmt.left as ScIdentPattern).name, key);
          } else {
            await _bindPatternAsync(stmt.left, key, iterEnv, isConst: stmt.declKind == 'const');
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
        return;
      }

      Future<Object?> unwrapPromise(Object? v) async {
        if (v is ScriptingPromise) return await v.future;
        if (v is Future) return await v;
        return v;
      }

      if (stmt.isAwait) {
        if (rhs is Map && rhs['Symbol(Symbol.asyncIterator)'] is ScriptingCallable) {
          final iterFn = rhs['Symbol(Symbol.asyncIterator)'] as ScriptingCallable;
          final iterator = iterFn.callSync(const [], thisObj: rhs);
          if (iterator is Map && iterator['next'] is ScriptingCallable) {
            final nextFn = iterator['next'] as ScriptingCallable;
            final returnFn = iterator['return'] is ScriptingCallable
                ? iterator['return'] as ScriptingCallable
                : null;
            while (true) {
              _tickStep();
              final step = await unwrapPromise(nextFn.callSync(const [], thisObj: iterator));
              if (step is! Map || _isTruthy(step['done'])) break;
              final item = await unwrapPromise(step['value']);
              final iterEnv = _JsEnv(env);
              if (stmt.declKind == null && stmt.left is ScIdentPattern) {
                env.set((stmt.left as ScIdentPattern).name, item);
              } else {
                await _bindPatternAsync(stmt.left, item, iterEnv, isConst: stmt.declKind == 'const');
              }
              try {
                await _execStmtAsync(stmt.body, iterEnv);
              } on _BreakSignal catch (b) {
                if (returnFn != null) await unwrapPromise(returnFn.callSync(const [], thisObj: iterator));
                if (b.label != null && b.label != label) rethrow;
                break;
              } on _ContinueSignal catch (c) {
                if (c.label != null && c.label != label) rethrow;
                continue;
              } on _ReturnSignal {
                if (returnFn != null) await unwrapPromise(returnFn.callSync(const [], thisObj: iterator));
                rethrow;
              }
            }
            return;
          }
        }
        if (rhs is Map && rhs['getReader'] is ScriptingCallable) {
          final reader = (rhs['getReader'] as ScriptingCallable).callSync(const [], thisObj: rhs);
          if (reader is Map && reader['read'] is ScriptingCallable) {
            final readFn = reader['read'] as ScriptingCallable;
            final releaseFn = reader['releaseLock'] is ScriptingCallable
                ? reader['releaseLock'] as ScriptingCallable
                : null;
            try {
              while (true) {
                _tickStep();
                final step = await unwrapPromise(readFn.callSync(const [], thisObj: reader));
                if (step is! Map || _isTruthy(step['done'])) break;
                final item = await unwrapPromise(step['value']);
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
            } finally {
              releaseFn?.callSync(const [], thisObj: reader);
            }
            return;
          }
        }
      }

      if (rhs is Map && rhs['Symbol(Symbol.iterator)'] is ScriptingCallable) {
        final iterFn = rhs['Symbol(Symbol.iterator)'] as ScriptingCallable;
        final iterator = iterFn.callSync(const [], thisObj: rhs);
        if (iterator is Map && iterator['next'] is ScriptingCallable) {
          final nextFn = iterator['next'] as ScriptingCallable;
          final returnFn = iterator['return'] is ScriptingCallable
              ? iterator['return'] as ScriptingCallable
              : null;
          while (true) {
            _tickStep();
            final step = nextFn.callSync(const [], thisObj: iterator);
            if (step is! Map || _isTruthy(step['done'])) break;
            final item = stmt.isAwait ? await unwrapPromise(step['value']) : step['value'];
            final iterEnv = _JsEnv(env);
            if (stmt.declKind == null && stmt.left is ScIdentPattern) {
              env.set((stmt.left as ScIdentPattern).name, item);
            } else {
              await _bindPatternAsync(stmt.left, item, iterEnv, isConst: stmt.declKind == 'const');
            }
            try {
              await _execStmtAsync(stmt.body, iterEnv);
            } on _BreakSignal catch (b) {
              returnFn?.callSync(const [], thisObj: iterator);
              if (b.label != null && b.label != label) rethrow;
              break;
            } on _ContinueSignal catch (c) {
              if (c.label != null && c.label != label) rethrow;
              continue;
            } on _ReturnSignal {
              returnFn?.callSync(const [], thisObj: iterator);
              rethrow;
            }
          }
          return;
        }
      }

      final Iterable<Object?> items =
          _extractIterable(rhs) ?? (rhs is String ? _iterateStringCodePoints(rhs) : const <Object?>[]);
      for (final rawItem in items) {
        _tickStep();
        final item = stmt.isAwait ? await unwrapPromise(rawItem) : rawItem;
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
    if (expr is ScYieldExpr) {
      if (_asyncGenStack.isNotEmpty) {
        final ctx = _asyncGenStack.last;
        final val = expr.argument != null ? await _evalAsync(expr.argument!, env) : null;
        if (expr.delegate) {
          return await _yieldStarAsync(ctx, val);
        }
        final unwrapped = val is ScriptingPromise ? await val.future : (val is Future ? await val : val);
        return await ctx.yieldValue(unwrapped);
      }
      return expr.argument != null ? await _evalAsync(expr.argument!, env) : null;
    }
    if (expr is ScLiteralExpr || expr is ScRegexLiteralExpr || expr is ScIdentExpr || expr is ScFuncExpr) {
      return _evalSync(expr, env);
    }
    if (expr is ScTemplateLiteralExpr) {
      final sb = StringBuffer();
      for (final p in expr.parts) {
        final String part;
        if (p.text != null) {
          part = p.text!;
        } else if (p.expr != null) {
          part = _toJsString(await _evalAsync(p.expr!, env), onStep: _tickStep);
        } else {
          continue;
        }
        if (sb.length + part.length > _maxStringLength) {
          _throwJsRangeError('Invalid string length');
        }
        sb.write(part);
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
            if (out.length + iter.length > _maxArrayLength) {
              _throwJsRangeError('Array literal: maximum array length exceeded');
            }
            _consumeSteps(iter.length >> 4);
            out.addAll(iter);
          } else if (val is String) {
            final cps = _iterateStringCodePoints(val, methodName: 'Array literal');
            if (out.length + cps.length > _maxArrayLength) {
              _throwJsRangeError('Array literal: maximum array length exceeded');
            }
            out.addAll(cps);
          }
        } else {
          if (out.length >= _maxArrayLength) {
            _throwJsRangeError('Array literal: maximum array length exceeded');
          }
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
        return _deleteProperty(target, prop);
      }
      return _applyUnary(expr.op, await _evalAsync(expr.argument, env));
    }
    if (expr is ScUpdateExpr) {
      final oldNum = _jsToNumber(await _evalAsync(expr.argument, env));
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
      if (expr.op == 'in') return _hasProperty(r, l);
      return _applyBinary(expr.op, l, r, onStep: _tickStep);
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
        next = _applyCompoundAssign(expr.op, prev, () => rhs, onStep: _tickStep);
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
      if (callee is _ScProxy) {
        final args = <Object?>[];
        for (final a in expr.args) {
          final val = await _evalAsync(a.expr, env);
          if (a.isSpread) {
            final iter = _extractIterable(val);
            if (iter != null) {
              args.addAll(iter);
            } else if (val is String) {
              args.addAll(_iterateStringCodePoints(val));
            }
          } else {
            args.add(val);
          }
        }
        final res = _invokeCallableSync(callee, args, thisObj: thisObj);
        return res is Future ? ScriptingPromise(res) : res;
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
            args.addAll(_iterateStringCodePoints(val));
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
        if (a.isSpread) {
          final iter = _extractIterable(val);
          if (iter != null) {
            args.addAll(iter);
          } else if (val is String) {
            args.addAll(_iterateStringCodePoints(val));
          }
        } else {
          args.add(val);
        }
      }
      return _constructTargetSync(callee, args);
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
      final list = _extractIterable(value) ?? (value is String ? _iterateStringCodePoints(value) : const <Object?>[]);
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
    if (obj is _ScProxy) {
      return _withProxyGuard(() {
        if (obj.revoked) {
          _throwJsTypeError("Cannot perform 'get' on a proxy that has been revoked");
        }
        final trap = _getProxyTrap(obj, 'get');
        if (trap != null) {
          return trap.callSync(<Object?>[obj.target, key, obj], thisObj: obj.handler);
        }
        return _getProperty(obj.target, prop);
      });
    }
    if (obj is Map) {
      if (key.startsWith('#')) {
        final priv = obj['__gb_private__'];
        if (priv is Map && priv.containsKey(key)) return priv[key];
        if (obj.containsKey('__gb_instance_of__')) {
          final clsDef = obj['__gb_instance_of__'] as _ScClassDef;
          final getter = clsDef.lookupGetter(key);
          if (getter != null) return getter.callSync(const [], thisObj: obj);
          final method = clsDef.lookupMethod(key);
          if (method != null) return method;
        }
        return null;
      }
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
        return (obj['__gb_set__'] as Set<Object?>).length;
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
        final idx = _toIndexOrNull(prop);
        if (idx != null) return (idx >= 0 && idx < bytes.length) ? bytes[idx] : null;
        if (obj['__gb_uint8_step_bound__'] != true) {
          final boundMethod = _buildUint8ArrayMethod(
            obj as Map<String, Object?>,
            bytes,
            key,
            clamped: obj['__gb_uint8_clamped__'] == true,
            isNodeBuffer: obj['__gb_node_buffer__'] == true,
            consumeSteps: _consumeSteps,
          );
          if (boundMethod != null) return boundMethod;
        }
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
    if (obj is _ScRegExpMatch) {
      if (key == 'groups') return obj.groups;
      if (key == 'index') return obj.index;
      if (key == 'input') return obj.input;
    }
    if (obj is _ScTypedArray) {
      if (key == 'length') return obj.length;
      if (key == 'byteLength') return obj.byteLength;
      if (key == 'byteOffset') return obj.byteOffset;
      if (key == 'BYTES_PER_ELEMENT') return obj.bytesPerElement;
      if (key == 'buffer') return obj.bufferObject;
      final idx = _toIndexOrNull(prop);
      if (idx != null) return (idx >= 0 && idx < obj.length) ? obj[idx] : null;
      return _typedArrayMethod(obj, key);
    }
    if (obj is List) {
      if (key == 'length') return obj.length;
      final idx = _toIndexOrNull(prop);
      if (idx != null) return (idx >= 0 && idx < obj.length) ? obj[idx] : null;
      return _arrayMethod(obj, key);
    }
    if (obj is String) {
      if (key == 'length') return obj.length;
      final idx = _toIndexOrNull(prop);
      if (idx != null) return (idx >= 0 && idx < obj.length) ? obj[idx] : null;
      return _stringMethod(obj, key);
    }
    if (obj is num) {
      return _numberMethod(obj, key);
    }
    if (obj is BigInt) {
      return _bigIntMethod(obj, key);
    }
    if (obj is _ScRegExp) {
      if (key == 'source') return obj.source;
      if (key == 'flags') return obj.flags;
      if (key == 'hasIndices') return obj.hasIndices;
      if (key == 'global') return obj.global;
      if (key == 'ignoreCase') return obj.ignoreCase;
      if (key == 'multiline') return obj.multiline;
      if (key == 'dotAll') return obj.dotAll;
      if (key == 'unicode') return obj.unicode;
      if (key == 'unicodeSets') return obj.unicodeSets;
      if (key == 'sticky') return obj.sticky;
      if (key == 'lastIndex') return obj.lastIndex;
      if (key == 'toString') {
        return ScriptingHostFunction.sync((_) => obj.toString());
      }
      if (key == 'test') {
        return ScriptingHostFunction.sync((a) {
          final input = a.isEmpty || a[0] == null ? 'undefined' : _toJsString(a[0]);
          return obj.execMatch(input) != null;
        });
      }
      if (key == 'exec') {
        return ScriptingHostFunction.sync((a) {
          final input = a.isEmpty || a[0] == null ? 'undefined' : _toJsString(a[0]);
          final m = obj.execMatch(input);
          if (m == null) return null;
          return _ScRegExpMatch.fromDartMatch(m, input);
        });
      }
      return null;
    }
    if (obj is ScriptingPromise) {
      Object? unwrapRejectedError(Object err) {
        if (err is ScriptingJsException) return err.value;
        return <String, Object?>{
          '__gb_error__': true,
          'name': 'Error',
          'message': err.toString(),
        };
      }

      Object? invokePromiseCallback(
        ScriptingCallable fn,
        List<Object?> args,
      ) {
        if (fn is _ScUserFunction && !fn.isAsync && !fn.isGenerator) {
          final res = fn.callSync(args);
          return res is ScriptingPromise ? res.future : res;
        }
        return fn.callAsync(args).then<Object?>(
          (res) => res is ScriptingPromise ? res.future : res,
        );
      }

      if (key == 'then') {
        return ScriptingHostFunction.sync((a) {
          if (_disposed) return ScriptingPromise(Completer<Object?>().future);
          final onFulfilled = a.isNotEmpty ? _asCallable(a[0]) : null;
          final onRejected = a.length > 1 ? _asCallable(a[1]) : null;
          final hasCallback = onFulfilled != null || onRejected != null;
          if (hasCallback) {
            final limitErr = _tryReserveMicrotaskSlot('Promise.then');
            if (limitErr != null) {
              return ScriptingPromise(Future<Object?>.error(limitErr));
            }
          }
          return ScriptingPromise(
            obj.future.then<Object?>(
              (val) {
                if (hasCallback) {
                  if (!_beginReservedMicrotask('Promise.then', rethrowLimit: true)) {
                    return null;
                  }
                } else if (_disposed) {
                  return null;
                }
                return onFulfilled != null
                    ? invokePromiseCallback(onFulfilled, [val])
                    : val;
              },
              onError: (Object err, StackTrace st) {
                if (hasCallback) {
                  if (!_beginReservedMicrotask('Promise.then', rethrowLimit: true)) {
                    return null;
                  }
                } else if (_disposed) {
                  return null;
                }
                if (err is _ScriptingResourceLimitError) {
                  Error.throwWithStackTrace(err, st);
                }
                if (onRejected != null) {
                  return invokePromiseCallback(onRejected, [unwrapRejectedError(err)]);
                }
                Error.throwWithStackTrace(err, st);
              },
            ),
          );
        });
      }
      if (key == 'catch') {
        return ScriptingHostFunction.sync((a) {
          if (_disposed) return ScriptingPromise(Completer<Object?>().future);
          final onRejected = a.isNotEmpty ? _asCallable(a[0]) : null;
          final hasCallback = onRejected != null;
          if (hasCallback) {
            final limitErr = _tryReserveMicrotaskSlot('Promise.catch');
            if (limitErr != null) {
              return ScriptingPromise(Future<Object?>.error(limitErr));
            }
          }
          return ScriptingPromise(
            obj.future.then<Object?>(
              (val) {
                if (hasCallback && _pendingMicrotasks > 0) _pendingMicrotasks--;
                return val;
              },
              onError: (Object err, StackTrace st) {
                if (hasCallback) {
                  if (!_beginReservedMicrotask('Promise.catch', rethrowLimit: true)) {
                    return null;
                  }
                } else if (_disposed) {
                  return null;
                }
                if (err is _ScriptingResourceLimitError) {
                  Error.throwWithStackTrace(err, st);
                }
                if (onRejected != null) {
                  return invokePromiseCallback(onRejected, [unwrapRejectedError(err)]);
                }
                Error.throwWithStackTrace(err, st);
              },
            ),
          );
        });
      }
      if (key == 'finally') {
        return ScriptingHostFunction.sync((a) {
          if (_disposed) return ScriptingPromise(Completer<Object?>().future);
          final onFinally = a.isNotEmpty ? _asCallable(a[0]) : null;
          final hasCallback = onFinally != null;
          if (hasCallback) {
            final limitErr = _tryReserveMicrotaskSlot('Promise.finally');
            if (limitErr != null) {
              return ScriptingPromise(Future<Object?>.error(limitErr));
            }
          }
          return ScriptingPromise(
            obj.future.then<Object?>(
              (val) {
                if (hasCallback) {
                  if (!_beginReservedMicrotask('Promise.finally', rethrowLimit: true)) {
                    return null;
                  }
                } else if (_disposed) {
                  return null;
                }
                if (onFinally != null) {
                  final res = invokePromiseCallback(onFinally, const []);
                  if (res is Future) return res.then<Object?>((_) => val);
                }
                return val;
              },
              onError: (Object err, StackTrace st) {
                if (hasCallback) {
                  if (!_beginReservedMicrotask('Promise.finally', rethrowLimit: true)) {
                    return null;
                  }
                } else if (_disposed) {
                  return null;
                }
                if (err is _ScriptingResourceLimitError) {
                  Error.throwWithStackTrace(err, st);
                }
                if (onFinally != null) {
                  final res = invokePromiseCallback(onFinally, const []);
                  if (res is Future) {
                    return res.then<Object?>((_) => Error.throwWithStackTrace(err, st));
                  }
                }
                Error.throwWithStackTrace(err, st);
              },
            ),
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
    if (obj is _ScProxy) {
      _withProxyGuard(() {
        if (obj.revoked) {
          _throwJsTypeError("Cannot perform 'set' on a proxy that has been revoked");
        }
        final key = prop?.toString() ?? '';
        final trap = _getProxyTrap(obj, 'set');
        if (trap != null) {
          trap.callSync(<Object?>[obj.target, key, value, obj], thisObj: obj.handler);
          return;
        }
        _setProperty(obj.target, prop, value);
      });
      return;
    }
    if (obj is _ScRegExp) {
      if (prop?.toString() == 'lastIndex') {
        obj.lastIndex = _toSafeInt(value, min: 0, max: 0x7FFFFFFF);
      }
      return;
    }
    if (obj is Map) {
      final key = prop?.toString() ?? '';
      if (key.startsWith('#')) {
        if (obj.containsKey('__gb_instance_of__')) {
          final clsDef = obj['__gb_instance_of__'] as _ScClassDef;
          final setter = clsDef.lookupSetter(key);
          if (setter != null) {
            setter.callSync([value], thisObj: obj);
            return;
          }
        }
        final priv = obj.putIfAbsent('__gb_private__', () => <String, Object?>{}) as Map<String, Object?>;
        priv[key] = value;
        return;
      }
      if (obj.containsKey('__gb_observable__') && key == 'value') {
        (obj['__gb_observable__'] as ScriptingObservable).setValue(value);
        obj['value'] = value;
        return;
      }
      if (obj.containsKey('__gb_uint8__')) {
        final bytes = obj['__gb_uint8__'] as List<int>;
        final idx = _toIndexOrNull(prop);
        if (idx != null && idx >= 0 && idx < bytes.length) {
          final isClamped = obj['__gb_uint8_clamped__'] == true;
          bytes[idx] = isClamped ? _toUint8Clamp(value) : _toByte(value);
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
      final descriptors = obj['__gb_descriptors__'];
      if (descriptors is Map && descriptors[key] is Map) {
        final desc = descriptors[key] as Map;
        if (desc.containsKey('writable') && !_isTruthy(desc['writable'])) {
          return;
        }
        if (desc.containsKey('get') && desc['set'] == null) {
          return;
        }
      }
      obj[key] = value;
      return;
    }
    if (obj is _ScTypedArray) {
      final idx = _toIndexOrNull(prop);
      if (idx != null && idx >= 0 && idx < obj.length) {
        obj[idx] = value;
      }
      return;
    }
    if (obj is List) {
      if (prop?.toString() == 'length') {
        final rawLen = _jsToNumber(value).toDouble();
        if (!rawLen.isFinite ||
            rawLen < 0 ||
            rawLen != rawLen.truncateToDouble() ||
            rawLen > 0xFFFFFFFF) {
          _throwJsRangeError('Invalid array length');
        }
        final targetLen = rawLen.toInt();
        if (targetLen > _maxArrayLength) {
          _throwJsRangeError(
            'Array length assignment: maximum array length exceeded',
          );
        }
        if (targetLen < obj.length) {
          obj.removeRange(targetLen, obj.length);
        } else if (targetLen > obj.length) {
          final growth = targetLen - obj.length;
          _consumeSteps(growth);
          while (obj.length < targetLen) {
            obj.add(null);
          }
        }
        return;
      }
      final idx = _toIndexOrNull(prop);
      if (idx != null && idx >= 0) {
        if (idx >= _maxArrayLength) {
          _throwJsRangeError(
            'Array index assignment: maximum array length exceeded',
          );
        }
        if (idx >= obj.length) {
          final growth = idx - obj.length + 1;
          _consumeSteps(growth);
          while (obj.length <= idx) {
            obj.add(null);
          }
        }
        obj[idx] = value;
      }
    }
  }

  ScriptingHostFunction? _typedArrayMethod(_ScTypedArray arr, String name) {
    switch (name) {
      case 'fill':
        return ScriptingHostFunction.sync((a) {
          _tickStep();
          final val = a.firstOrNull;
          final len = arr.length;
          var s = a.length > 1 && a[1] != null ? _toSafeInt(a[1], min: -len, max: len) : 0;
          var e = a.length > 2 && a[2] != null ? _toSafeInt(a[2], min: -len, max: len) : len;
          if (s < 0) s = (len + s).clamp(0, len);
          if (e < 0) e = (len + e).clamp(0, len);
          s = s.clamp(0, len);
          e = e.clamp(s, len);
          _consumeSteps((e - s) >> 6);
          for (var i = s; i < e; i++) {
            arr[i] = val;
          }
          return arr;
        });
      case 'subarray':
        return ScriptingHostFunction.sync((a) {
          _tickStep();
          final len = arr.length;
          var start = a.isNotEmpty ? _toSafeInt(a[0], min: -len, max: len) : 0;
          var end = a.length > 1 && a[1] != null ? _toSafeInt(a[1], min: -len, max: len) : len;
          if (start < 0) start = (len + start).clamp(0, len);
          if (end < 0) end = (len + end).clamp(0, len);
          start = start.clamp(0, len);
          end = end.clamp(start, len);
          _consumeSteps((end - start) >> 6);
          return arr.subarrayRange(start, end);
        });
      case 'slice':
        return ScriptingHostFunction.sync((a) {
          _tickStep();
          final len = arr.length;
          var start = a.isNotEmpty ? _toSafeInt(a[0], min: -len, max: len) : 0;
          var end = a.length > 1 && a[1] != null ? _toSafeInt(a[1], min: -len, max: len) : len;
          if (start < 0) start = (len + start).clamp(0, len);
          if (end < 0) end = (len + end).clamp(0, len);
          start = start.clamp(0, len);
          end = end.clamp(start, len);
          _consumeSteps((end - start) >> 6);
          return arr.sliceRange(start, end, consumeSteps: _consumeSteps);
        });
      case 'set':
        return ScriptingHostFunction.sync((a) {
          _tickStep();
          final rawSrc = a.firstOrNull;
          final src = _extractIterable(rawSrc);
          final offset = a.length > 1 ? _toSafeInt(a[1], min: 0, max: arr.length) : 0;
          if (src != null) {
            final count = math.min(src.length, arr.length - offset);
            _consumeSteps(count >> 6);
            final values = (rawSrc is _ScTypedArray &&
                    identical(rawSrc._bufferBytes, arr._bufferBytes))
                ? List<Object?>.generate(count, (i) => src[i], growable: false)
                : src;
            for (var i = 0; i < count; i++) {
              arr[offset + i] = values[i];
            }
          }
          return null;
        });
      case 'copyWithin':
        return ScriptingHostFunction.sync((a) {
          _tickStep();
          final len = arr.length;
          if (len == 0) return arr;
          final relTarget = _toSafeInt(a.firstOrNull, min: -len, max: len);
          final to = relTarget < 0 ? (len + relTarget).clamp(0, len) : relTarget.clamp(0, len);
          final relStart = a.length > 1 ? _toSafeInt(a[1], min: -len, max: len) : 0;
          final from = relStart < 0 ? (len + relStart).clamp(0, len) : relStart.clamp(0, len);
          final relEnd = a.length > 2 && a[2] != null ? _toSafeInt(a[2], min: -len, max: len) : len;
          final finalEnd = relEnd < 0 ? (len + relEnd).clamp(0, len) : relEnd.clamp(0, len);
          var count = math.min(finalEnd - from, len - to);
          if (count > 0) {
            _consumeSteps(count >> 6);
            var direction = 1;
            var fromIdx = from;
            var toIdx = to;
            if (from < to && to < from + count) {
              direction = -1;
              fromIdx = from + count - 1;
              toIdx = to + count - 1;
            }
            while (count > 0) {
              arr[toIdx] = arr[fromIdx];
              fromIdx += direction;
              toIdx += direction;
              count--;
            }
          }
          return arr;
        });
      case 'reverse':
        return ScriptingHostFunction.sync((_) {
          _tickStep();
          _consumeSteps(arr.length >> 4);
          for (var l = 0, r = arr.length - 1; l < r; l++, r--) {
            final tmp = arr[l];
            arr[l] = arr[r];
            arr[r] = tmp;
          }
          return arr;
        });
      case 'toReversed':
        return ScriptingHostFunction.sync((_) {
          _tickStep();
          _consumeSteps(arr.length >> 4);
          final copy = arr.clone(consumeSteps: _consumeSteps);
          for (var l = 0, r = copy.length - 1; l < r; l++, r--) {
            final tmp = copy[l];
            copy[l] = copy[r];
            copy[r] = tmp;
          }
          return copy;
        });
      case 'with':
        return ScriptingHostFunction.sync((a) {
          _tickStep();
          final len = arr.length;
          final idx = _toSafeInt(a.firstOrNull);
          final resolved = idx < 0 ? idx + len : idx;
          if (resolved < 0 || resolved >= len) {
            _throwJsRangeError('Invalid index : $idx');
          }
          _consumeSteps(len >> 4);
          final copy = arr.clone(consumeSteps: _consumeSteps);
          copy[resolved] = a.length > 1 ? a[1] : null;
          return copy;
        });
      case 'indexOf':
        return ScriptingHostFunction.sync((a) {
          _tickStep();
          final start = _resolveArrayFromIndex(a, arr.length);
          if (start == null) return -1;
          final target = a.firstOrNull;
          if (target is! num) return -1;
          for (var i = start; i < arr.length; i++) {
            if ((i & 0x3F) == 0) _tickStep();
            if (_strictEq(arr[i], target)) return i;
          }
          return -1;
        });
      case 'lastIndexOf':
        return ScriptingHostFunction.sync((a) {
          _tickStep();
          final start = _resolveArrayLastFromIndex(a, arr.length);
          if (start == null) return -1;
          final target = a.firstOrNull;
          if (target is! num) return -1;
          for (var i = start; i >= 0; i--) {
            if ((i & 0x3F) == 0) _tickStep();
            if (_strictEq(arr[i], target)) return i;
          }
          return -1;
        });
      case 'includes':
        return ScriptingHostFunction.sync((a) {
          _tickStep();
          final start = _resolveArrayFromIndex(a, arr.length);
          if (start == null) return false;
          final target = a.firstOrNull;
          if (target is! num) return false;
          for (var i = start; i < arr.length; i++) {
            if ((i & 0x3F) == 0) _tickStep();
            if (_sameValueZero(arr[i], target)) return true;
          }
          return false;
        });
      case 'map':
        return ScriptingHostFunction.sync((a) {
          _tickStep();
          final fn = _requireCallable(a.firstOrNull, '${arr.kind.typeName}.prototype.map');
          final out = _ScTypedArray.filled(
            arr.kind,
            arr.length,
            consumeSteps: _consumeSteps,
          );
          for (var i = 0; i < arr.length; i++) {
            _tickStep();
            out[i] = fn.callSync([arr[i], i, arr]);
          }
          return out;
        });
      case 'filter':
        return ScriptingHostFunction.sync((a) {
          _tickStep();
          final fn = _requireCallable(a.firstOrNull, '${arr.kind.typeName}.prototype.filter');
          final kept = <Object?>[];
          for (var i = 0; i < arr.length; i++) {
            _tickStep();
            if (_isTruthy(fn.callSync([arr[i], i, arr]))) {
              kept.add(arr[i]);
            }
          }
          return _createNumericTypedArray(arr.kind, kept, fromMode: true);
        });
      case 'forEach':
        return ScriptingHostFunction.sync((a) {
          _tickStep();
          final fn = _requireCallable(a.firstOrNull, '${arr.kind.typeName}.prototype.forEach');
          for (var i = 0; i < arr.length; i++) {
            _tickStep();
            fn.callSync([arr[i], i, arr]);
          }
          return null;
        });
      case 'reduce':
        return ScriptingHostFunction.sync((a) {
          _tickStep();
          final fn = _requireCallable(a.firstOrNull, '${arr.kind.typeName}.prototype.reduce');
          final hasInit = a.length > 1;
          if (!hasInit && arr.isEmpty) {
            _throwJsTypeError('Reduce of empty array with no initial value');
          }
          Object? acc = hasInit ? a[1] : arr.first;
          for (var i = hasInit ? 0 : 1; i < arr.length; i++) {
            _tickStep();
            acc = fn.callSync([acc, arr[i], i, arr]);
          }
          return acc;
        });
      case 'reduceRight':
        return ScriptingHostFunction.sync((a) {
          _tickStep();
          final fn = _requireCallable(a.firstOrNull, '${arr.kind.typeName}.prototype.reduceRight');
          final hasInit = a.length > 1;
          if (!hasInit && arr.isEmpty) {
            _throwJsTypeError('Reduce of empty array with no initial value');
          }
          Object? acc = hasInit ? a[1] : arr.last;
          for (var i = hasInit ? arr.length - 1 : arr.length - 2; i >= 0; i--) {
            _tickStep();
            acc = fn.callSync([acc, arr[i], i, arr]);
          }
          return acc;
        });
      case 'find':
        return ScriptingHostFunction.sync((a) {
          _tickStep();
          final fn = _requireCallable(a.firstOrNull, '${arr.kind.typeName}.prototype.find');
          for (var i = 0; i < arr.length; i++) {
            _tickStep();
            if (_isTruthy(fn.callSync([arr[i], i, arr]))) return arr[i];
          }
          return null;
        });
      case 'findIndex':
        return ScriptingHostFunction.sync((a) {
          _tickStep();
          final fn = _requireCallable(a.firstOrNull, '${arr.kind.typeName}.prototype.findIndex');
          for (var i = 0; i < arr.length; i++) {
            _tickStep();
            if (_isTruthy(fn.callSync([arr[i], i, arr]))) return i;
          }
          return -1;
        });
      case 'findLast':
        return ScriptingHostFunction.sync((a) {
          _tickStep();
          final fn = _requireCallable(a.firstOrNull, '${arr.kind.typeName}.prototype.findLast');
          for (var i = arr.length - 1; i >= 0; i--) {
            _tickStep();
            if (_isTruthy(fn.callSync([arr[i], i, arr]))) return arr[i];
          }
          return null;
        });
      case 'findLastIndex':
        return ScriptingHostFunction.sync((a) {
          _tickStep();
          final fn = _requireCallable(a.firstOrNull, '${arr.kind.typeName}.prototype.findLastIndex');
          for (var i = arr.length - 1; i >= 0; i--) {
            _tickStep();
            if (_isTruthy(fn.callSync([arr[i], i, arr]))) return i;
          }
          return -1;
        });
      case 'some':
        return ScriptingHostFunction.sync((a) {
          _tickStep();
          final fn = _requireCallable(a.firstOrNull, '${arr.kind.typeName}.prototype.some');
          for (var i = 0; i < arr.length; i++) {
            _tickStep();
            if (_isTruthy(fn.callSync([arr[i], i, arr]))) return true;
          }
          return false;
        });
      case 'every':
        return ScriptingHostFunction.sync((a) {
          _tickStep();
          final fn = _requireCallable(a.firstOrNull, '${arr.kind.typeName}.prototype.every');
          for (var i = 0; i < arr.length; i++) {
            _tickStep();
            if (!_isTruthy(fn.callSync([arr[i], i, arr]))) return false;
          }
          return true;
        });
      case 'at':
        return ScriptingHostFunction.sync((a) {
          _tickStep();
          final idx = _toSafeInt(a.firstOrNull);
          final resolved = idx < 0 ? arr.length + idx : idx;
          return (resolved >= 0 && resolved < arr.length) ? arr[resolved] : null;
        });
      case 'keys':
        return ScriptingHostFunction.sync((_) {
          _tickStep();
          _consumeSteps(arr.length >> 4);
          return <Object?>[for (var i = 0; i < arr.length; i++) i];
        });
      case 'values':
        return ScriptingHostFunction.sync((_) {
          _tickStep();
          _consumeSteps(arr.length >> 4);
          return <Object?>[for (var i = 0; i < arr.length; i++) arr[i]];
        });
      case 'entries':
        return ScriptingHostFunction.sync((_) {
          _tickStep();
          _consumeSteps(arr.length >> 4);
          return <Object?>[for (var i = 0; i < arr.length; i++) <Object?>[i, arr[i]]];
        });
      case 'sort':
        return ScriptingHostFunction.sync((a) {
          _tickStep();
          final rawCmp = a.firstOrNull;
          final cmp = _asCallable(rawCmp);
          if (rawCmp != null && cmp == null) {
            _throwJsTypeError('The comparison function must be either a function or undefined');
          }
          _consumeSteps(arr.length >> 4);
          _stableSortJsList(arr, cmp, numericDefault: true);
          return arr;
        });
      case 'toSorted':
        return ScriptingHostFunction.sync((a) {
          _tickStep();
          final rawCmp = a.firstOrNull;
          final cmp = _asCallable(rawCmp);
          if (rawCmp != null && cmp == null) {
            _throwJsTypeError('The comparison function must be either a function or undefined');
          }
          _consumeSteps(arr.length >> 4);
          final copy = arr.clone(consumeSteps: _consumeSteps);
          _stableSortJsList(copy, cmp, numericDefault: true);
          return copy;
        });
      case 'join':
        return ScriptingHostFunction.sync((a) {
          final sep = a.isNotEmpty && a[0] != null ? _toJsString(a[0], onStep: _tickStep) : ',';
          return _joinJsArray(arr, sep, onStep: _tickStep);
        });
      case 'toString':
        return ScriptingHostFunction.sync((_) => _joinJsArray(arr, ',', onStep: _tickStep));
      default:
        return null;
    }
  }

  ScriptingHostFunction? _arrayMethod(List<Object?> list, String name) {
    switch (name) {
      case 'map':
        return ScriptingHostFunction.sync((a) {
          _tickStep();
          final fn = _requireCallable(a.firstOrNull, 'Array.prototype.map');
          return <Object?>[
            for (var i = 0; i < list.length; i++)
              () {
                _tickStep();
                return fn.callSync([list[i], i, list]);
              }(),
          ];
        });
      case 'filter':
        return ScriptingHostFunction.sync((a) {
          _tickStep();
          final fn = _requireCallable(a.firstOrNull, 'Array.prototype.filter');
          return <Object?>[
            for (var i = 0; i < list.length; i++)
              if (() {
                _tickStep();
                return _isTruthy(fn.callSync([list[i], i, list]));
              }())
                list[i],
          ];
        });
      case 'reduce':
        return ScriptingHostFunction.sync((a) {
          _tickStep();
          final fn = _requireCallable(a.firstOrNull, 'Array.prototype.reduce');
          final hasInit = a.length > 1;
          if (!hasInit && list.isEmpty) {
            _throwJsTypeError('Reduce of empty array with no initial value');
          }
          var acc = hasInit ? a[1] : list.first;
          for (var i = hasInit ? 0 : 1; i < list.length; i++) {
            _tickStep();
            acc = fn.callSync([acc, list[i], i, list]);
          }
          return acc;
        });
      case 'forEach':
        return ScriptingHostFunction.sync((a) {
          _tickStep();
          final fn = _requireCallable(a.firstOrNull, 'Array.prototype.forEach');
          for (var i = 0; i < list.length; i++) {
            _tickStep();
            fn.callSync([list[i], i, list]);
          }
          return null;
        });
      case 'find':
        return ScriptingHostFunction.sync((a) {
          _tickStep();
          final fn = _requireCallable(a.firstOrNull, 'Array.prototype.find');
          for (var i = 0; i < list.length; i++) {
            _tickStep();
            if (_isTruthy(fn.callSync([list[i], i, list]))) return list[i];
          }
          return null;
        });
      case 'findIndex':
        return ScriptingHostFunction.sync((a) {
          _tickStep();
          final fn = _requireCallable(a.firstOrNull, 'Array.prototype.findIndex');
          for (var i = 0; i < list.length; i++) {
            _tickStep();
            if (_isTruthy(fn.callSync([list[i], i, list]))) return i;
          }
          return -1;
        });
      case 'some':
        return ScriptingHostFunction.sync((a) {
          _tickStep();
          final fn = _requireCallable(a.firstOrNull, 'Array.prototype.some');
          for (var i = 0; i < list.length; i++) {
            _tickStep();
            if (_isTruthy(fn.callSync([list[i], i, list]))) return true;
          }
          return false;
        });
      case 'every':
        return ScriptingHostFunction.sync((a) {
          _tickStep();
          final fn = _requireCallable(a.firstOrNull, 'Array.prototype.every');
          for (var i = 0; i < list.length; i++) {
            _tickStep();
            if (!_isTruthy(fn.callSync([list[i], i, list]))) return false;
          }
          return true;
        });
      case 'includes':
        return ScriptingHostFunction.sync((a) {
          _tickStep();
          final start = _resolveArrayFromIndex(a, list.length);
          if (start == null) return false;
          final target = a.firstOrNull;
          for (var i = start; i < list.length; i++) {
            if (((i - start) & 0xF) == 0) _tickStep();
            if (_sameValueZero(list[i], target)) return true;
          }
          return false;
        });
      case 'indexOf':
        return ScriptingHostFunction.sync((a) {
          _tickStep();
          final start = _resolveArrayFromIndex(a, list.length);
          if (start == null) return -1;
          final target = a.firstOrNull;
          for (var i = start; i < list.length; i++) {
            if (((i - start) & 0xF) == 0) _tickStep();
            if (_strictEq(list[i], target)) return i;
          }
          return -1;
        });
      case 'join':
        return ScriptingHostFunction.sync((a) {
          final sep = a.isNotEmpty && a[0] != null ? _toJsString(a[0], onStep: _tickStep) : ',';
          return _joinJsArray(list, sep, onStep: _tickStep);
        });
      case 'copyWithin':
        return ScriptingHostFunction.sync((a) {
          _tickStep();
          final len = list.length;
          if (len == 0) return list;
          final relTarget = _toSafeInt(a.firstOrNull, min: -len, max: len);
          final to = relTarget < 0
              ? (len + relTarget).clamp(0, len)
              : relTarget.clamp(0, len);
          final relStart = a.length > 1
              ? _toSafeInt(a[1], min: -len, max: len)
              : 0;
          final from = relStart < 0
              ? (len + relStart).clamp(0, len)
              : relStart.clamp(0, len);
          final relEnd = a.length > 2 && a[2] != null
              ? _toSafeInt(a[2], min: -len, max: len)
              : len;
          final finalEnd = relEnd < 0
              ? (len + relEnd).clamp(0, len)
              : relEnd.clamp(0, len);
          var count = math.min(finalEnd - from, len - to);
          if (count > 0) {
            _consumeSteps(count >> 4);
            var direction = 1;
            var fromIdx = from;
            var toIdx = to;
            if (from < to && to < from + count) {
              direction = -1;
              fromIdx = from + count - 1;
              toIdx = to + count - 1;
            }
            while (count > 0) {
              list[toIdx] = list[fromIdx];
              fromIdx += direction;
              toIdx += direction;
              count--;
            }
          }
          return list;
        });
      case 'fill':
        return ScriptingHostFunction.sync((a) {
          _tickStep();
          final val = a.firstOrNull;
          final len = list.length;
          var s = a.length > 1 && a[1] != null ? _toSafeInt(a[1], min: -len, max: len) : 0;
          var e = a.length > 2 && a[2] != null ? _toSafeInt(a[2], min: -len, max: len) : len;
          if (s < 0) s = (len + s).clamp(0, len);
          if (e < 0) e = (len + e).clamp(0, len);
          s = s.clamp(0, len);
          e = e.clamp(s, len);
          _consumeSteps((e - s) >> 4);
          for (var i = s; i < e; i++) {
            list[i] = val;
          }
          return list;
        });
      case 'subarray':
      case 'slice':
        return ScriptingHostFunction.sync((a) {
          _tickStep();
          final len = list.length;
          var start = a.isNotEmpty ? _toSafeInt(a[0], min: -len, max: len) : 0;
          var end = a.length > 1 && a[1] != null ? _toSafeInt(a[1], min: -len, max: len) : len;
          if (start < 0) start = (len + start).clamp(0, len);
          if (end < 0) end = (len + end).clamp(0, len);
          start = start.clamp(0, len);
          end = end.clamp(start, len);
          _consumeSteps((end - start) >> 4);
          return list.sublist(start, end);
        });
      case 'concat':
        return ScriptingHostFunction.sync((a) {
          _tickStep();
          var totalLen = list.length;
          if (totalLen > _maxArrayLength) {
            _throwJsRangeError(
              'Array.prototype.concat: maximum array length exceeded',
            );
          }
          for (final item in a) {
            _tickStep();
            final addLen = item is List ? item.length : 1;
            if (totalLen + addLen > _maxArrayLength) {
              _throwJsRangeError(
                'Array.prototype.concat: maximum array length exceeded',
              );
            }
            totalLen += addLen;
          }
          _consumeSteps(totalLen >> 4);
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
          _tickStep();
          final newLen = list.length + a.length;
          if (newLen > _maxArrayLength) {
            _throwJsRangeError(
              'Array.prototype.push: maximum array length exceeded',
            );
          }
          _consumeSteps(a.length >> 4);
          list.addAll(a);
          return list.length;
        });
      case 'pop':
        return ScriptingHostFunction.sync((_) {
          _tickStep();
          return list.isEmpty ? null : list.removeLast();
        });
      case 'shift':
        return ScriptingHostFunction.sync((_) {
          _tickStep();
          if (list.isEmpty) return null;
          _consumeSteps(list.length >> 4);
          return list.removeAt(0);
        });
      case 'unshift':
        return ScriptingHostFunction.sync((a) {
          _tickStep();
          final newLen = list.length + a.length;
          if (newLen > _maxArrayLength) {
            _throwJsRangeError(
              'Array.prototype.unshift: maximum array length exceeded',
            );
          }
          if (a.isNotEmpty) {
            _consumeSteps(newLen >> 4);
            list.insertAll(0, a);
          }
          return list.length;
        });
      case 'splice':
        return ScriptingHostFunction.sync((a) {
          _tickStep();
          final len = list.length;
          var start = a.isNotEmpty ? _toSafeInt(a[0], min: -len, max: len) : 0;
          if (start < 0) start = (len + start).clamp(0, len);
          final delCount = a.isEmpty
              ? 0
              : (a.length > 1
                  ? _toSafeInt(a[1], min: 0, max: len - start)
                  : len - start);
          final insertCount = a.length > 2 ? a.length - 2 : 0;
          final newLen = len - delCount + insertCount;
          if (newLen > _maxArrayLength) {
            _throwJsRangeError(
              'Array.prototype.splice: maximum array length exceeded',
            );
          }
          final work = delCount +
              insertCount +
              (delCount != insertCount ? (len - start - delCount) : 0);
          _consumeSteps(work >> 4);
          final removed = list.sublist(start, start + delCount);
          list.removeRange(start, start + delCount);
          if (insertCount > 0) list.insertAll(start, a.sublist(2));
          return removed;
        });
      case 'reverse':
        return ScriptingHostFunction.sync((_) {
          _tickStep();
          _consumeSteps(list.length >> 4);
          for (var l = 0, r = list.length - 1; l < r; l++, r--) {
            final tmp = list[l];
            list[l] = list[r];
            list[r] = tmp;
          }
          return list;
        });
      case 'sort':
        return ScriptingHostFunction.sync((a) {
          _tickStep();
          final rawCmp = a.firstOrNull;
          final cmp = _asCallable(rawCmp);
          if (rawCmp != null && cmp == null) {
            _throwJsTypeError('The comparison function must be either a function or undefined');
          }
          _consumeSteps(list.length >> 4);
          _stableSortJsList(list, cmp);
          return list;
        });
      case 'flat':
        return ScriptingHostFunction.sync((a) {
          const maxFlatDepth = 1024;
          const maxFlatElements = _maxArrayLength;
          var depth = 1;
          if (a.isNotEmpty && a[0] != null) {
            final raw = _jsToNumber(a[0]);
            if (raw.isNaN || raw <= 0) {
              depth = 0;
            } else if (raw.isInfinite || raw >= maxFlatDepth) {
              depth = maxFlatDepth;
            } else {
              depth = raw.truncate();
            }
          }
          final out = <Object?>[];
          void flatten(List<Object?> src, int d) {
            _tickStep();
            for (final e in src) {
              _tickStep();
              if (d > 0 && e is List) {
                flatten(e.cast<Object?>(), d - 1);
              } else {
                if (out.length >= maxFlatElements) {
                  _throwJsRangeError(
                    'Array.prototype.flat: maximum flattened array length exceeded',
                  );
                }
                out.add(e);
              }
            }
          }

          flatten(list, depth);
          return out;
        });
      case 'flatMap':
        return ScriptingHostFunction.sync((a) {
          const maxFlatElements = _maxArrayLength;
          final fn = _requireCallable(a.firstOrNull, 'Array.prototype.flatMap');
          final thisArg = a.length > 1 ? a[1] : null;
          final out = <Object?>[];
          final len = list.length;
          for (var i = 0; i < len && i < list.length; i++) {
            _tickStep();
            final res = fn.callSync([list[i], i, list], thisObj: thisArg);
            if (res is List) {
              if (out.length + res.length > maxFlatElements) {
                _throwJsRangeError(
                  'Array.prototype.flatMap: maximum flattened array length exceeded',
                );
              }
              for (final item in res) {
                _tickStep();
                out.add(item);
              }
            } else {
              if (out.length >= maxFlatElements) {
                _throwJsRangeError(
                  'Array.prototype.flatMap: maximum flattened array length exceeded',
                );
              }
              out.add(res);
            }
          }
          return out;
        });
      case 'findLast':
        return ScriptingHostFunction.sync((a) {
          _tickStep();
          final fn = _requireCallable(a.firstOrNull, 'Array.prototype.findLast');
          for (var i = list.length - 1; i >= 0; i--) {
            _tickStep();
            if (_isTruthy(fn.callSync([list[i], i, list]))) return list[i];
          }
          return null;
        });
      case 'findLastIndex':
        return ScriptingHostFunction.sync((a) {
          _tickStep();
          final fn = _requireCallable(a.firstOrNull, 'Array.prototype.findLastIndex');
          for (var i = list.length - 1; i >= 0; i--) {
            _tickStep();
            if (_isTruthy(fn.callSync([list[i], i, list]))) return i;
          }
          return -1;
        });
      case 'lastIndexOf':
        return ScriptingHostFunction.sync((a) {
          _tickStep();
          final start = _resolveArrayLastFromIndex(a, list.length);
          if (start == null) return -1;
          final target = a.firstOrNull;
          for (var i = start; i >= 0; i--) {
            if (((start - i) & 0xF) == 0) _tickStep();
            if (_strictEq(list[i], target)) return i;
          }
          return -1;
        });
      case 'reduceRight':
        return ScriptingHostFunction.sync((a) {
          _tickStep();
          final fn = _requireCallable(a.firstOrNull, 'Array.prototype.reduceRight');
          final hasInit = a.length > 1;
          if (!hasInit && list.isEmpty) {
            _throwJsTypeError('Reduce of empty array with no initial value');
          }
          var acc = hasInit ? a[1] : list.last;
          for (var i = hasInit ? list.length - 1 : list.length - 2; i >= 0; i--) {
            _tickStep();
            acc = fn.callSync([acc, list[i], i, list]);
          }
          return acc;
        });
      case 'toSorted':
        return ScriptingHostFunction.sync((a) {
          _tickStep();
          final rawCmp = a.firstOrNull;
          final cmp = _asCallable(rawCmp);
          if (rawCmp != null && cmp == null) {
            _throwJsTypeError('The comparison function must be either a function or undefined');
          }
          _consumeSteps(list.length >> 4);
          final copy = List<Object?>.from(list);
          _stableSortJsList(copy, cmp);
          return copy;
        });
      case 'toReversed':
        return ScriptingHostFunction.sync((_) {
          _tickStep();
          _consumeSteps(list.length >> 4);
          return list.reversed.toList();
        });
      case 'at':
        return ScriptingHostFunction.sync((a) {
          final idx = _toSafeInt(a.firstOrNull);
          final resolved = idx < 0 ? list.length + idx : idx;
          return (resolved >= 0 && resolved < list.length) ? list[resolved] : null;
        });
      case 'keys':
        return ScriptingHostFunction.sync((_) {
          _tickStep();
          _consumeSteps(list.length >> 4);
          return <Object?>[for (var i = 0; i < list.length; i++) i];
        });
      case 'values':
        return ScriptingHostFunction.sync((_) {
          _tickStep();
          _consumeSteps(list.length >> 4);
          return List<Object?>.from(list);
        });
      case 'entries':
        return ScriptingHostFunction.sync((_) {
          _tickStep();
          _consumeSteps(list.length >> 4);
          return <Object?>[for (var i = 0; i < list.length; i++) <Object?>[i, list[i]]];
        });
      case 'toSpliced':
        return ScriptingHostFunction.sync((a) {
          _tickStep();
          final len = list.length;
          var start = a.isNotEmpty ? _toSafeInt(a[0], min: -len, max: len) : 0;
          if (start < 0) start = (len + start).clamp(0, len);
          final delCount = a.isEmpty
              ? 0
              : (a.length > 1
                  ? _toSafeInt(a[1], min: 0, max: len - start)
                  : len - start);
          final insertCount = a.length > 2 ? a.length - 2 : 0;
          final newLen = len - delCount + insertCount;
          if (newLen > _maxArrayLength) {
            _throwJsRangeError(
              'Array.prototype.toSpliced: maximum array length exceeded',
            );
          }
          _consumeSteps((len + newLen) >> 4);
          final copy = <Object?>[
            ...list.getRange(0, start),
            if (insertCount > 0) ...a.getRange(2, a.length),
            ...list.getRange(start + delCount, len),
          ];
          return copy;
        });
      case 'with':
        return ScriptingHostFunction.sync((a) {
          _tickStep();
          final len = list.length;
          final idx = _toSafeInt(a.firstOrNull);
          final resolved = idx < 0 ? idx + len : idx;
          if (resolved < 0 || resolved >= len) {
            _throwJsRangeError('Invalid index : $idx');
          }
          _consumeSteps(len >> 4);
          final copy = List<Object?>.from(list);
          copy[resolved] = a.length > 1 ? a[1] : null;
          return copy;
        });
      case 'toString':
        return ScriptingHostFunction.sync((_) => _joinJsArray(list, ',', onStep: _tickStep));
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
        return ScriptingHostFunction.sync((a) {
          _tickStep();
          if (s.length > _maxStringLength) {
            _throwJsRangeError(
              'String.prototype.concat: maximum string length exceeded',
            );
          }
          final sb = StringBuffer(s);
          for (final arg in a) {
            _tickStep();
            final part = _toJsString(arg, onStep: _tickStep);
            if (sb.length + part.length > _maxStringLength) {
              _throwJsRangeError(
                'String.prototype.concat: maximum string length exceeded',
              );
            }
            sb.write(part);
          }
          _consumeSteps(sb.length >> 6);
          return sb.toString();
        });
      case 'toString':
      case 'valueOf':
        return ScriptingHostFunction.sync((_) => s);
      case 'toWellFormed':
        return ScriptingHostFunction.sync((_) => _toWellFormedUtf16(s));
      case 'isWellFormed':
        return ScriptingHostFunction.sync((_) => _isWellFormedUtf16(s));
      case 'includes':
        return ScriptingHostFunction.sync((a) {
          final first = a.firstOrNull;
          if (first is _ScRegExp || first is RegExp) {
            _throwJsTypeError('First argument to String.prototype.includes must not be a regular expression');
          }
          final search = first == null ? 'undefined' : _toJsString(first);
          final pos = a.length > 1 && a[1] != null
              ? _clampJsStringIndex(_jsToNumber(a[1]), s.length)
              : 0;
          return s.contains(search, pos);
        });
      case 'startsWith':
        return ScriptingHostFunction.sync((a) {
          final first = a.firstOrNull;
          if (first is _ScRegExp || first is RegExp) {
            _throwJsTypeError('First argument to String.prototype.startsWith must not be a regular expression');
          }
          final search = first == null ? 'undefined' : _toJsString(first);
          final pos = a.length > 1 && a[1] != null
              ? _clampJsStringIndex(_jsToNumber(a[1]), s.length)
              : 0;
          if (pos + search.length > s.length) return false;
          return s.startsWith(search, pos);
        });
      case 'endsWith':
        return ScriptingHostFunction.sync((a) {
          final first = a.firstOrNull;
          if (first is _ScRegExp || first is RegExp) {
            _throwJsTypeError('First argument to String.prototype.endsWith must not be a regular expression');
          }
          final search = first == null ? 'undefined' : _toJsString(first);
          final endPos = a.length > 1 && a[1] != null
              ? _clampJsStringIndex(_jsToNumber(a[1]), s.length)
              : s.length;
          final start = endPos - search.length;
          if (start < 0) return false;
          return s.startsWith(search, start);
        });
      case 'indexOf':
        return ScriptingHostFunction.sync((a) {
          final first = a.firstOrNull;
          final search = first == null ? 'undefined' : _toJsString(first);
          final pos = a.length > 1 && a[1] != null
              ? _clampJsStringIndex(_jsToNumber(a[1]), s.length)
              : 0;
          return s.indexOf(search, pos);
        });
      case 'lastIndexOf':
        return ScriptingHostFunction.sync((a) {
          final first = a.firstOrNull;
          final search = first == null ? 'undefined' : _toJsString(first);
          var pos = s.length;
          if (a.length > 1 && a[1] != null) {
            final raw = _jsToNumber(a[1]);
            pos = raw.isNaN ? s.length : _clampJsStringIndex(raw, s.length);
          }
          return s.lastIndexOf(search, pos);
        });
      case 'split':
        return ScriptingHostFunction.sync((a) {
          _tickStep();
          int? limit;
          if (a.length > 1 && a[1] != null) {
            final n = _jsToNumber(a[1]);
            if (n.isNaN || n.isInfinite || n == 0) {
              limit = 0;
            } else {
              limit = _toInt32(n) & 0xFFFFFFFF;
            }
          }
          if (limit == 0) return <Object?>[];
          if (a.isEmpty || a[0] == null) return <Object?>[s];
          final sep = a.first;
          if (sep is _ScRegExp || sep is RegExp) {
            final re = sep is _ScRegExp ? sep.regex : sep as RegExp;
            final out = <Object?>[];
            if (s.isEmpty) {
              if (re.firstMatch(s) != null) return out;
              out.add('');
              return out;
            }
            var p = 0;
            var q = 0;
            while (q < s.length) {
              _tickStep();
              final m = re.allMatches(s, q).firstOrNull;
              if (m == null) {
                _consumeSteps((s.length - q) >> 6);
                break;
              }
              final matchStart = m.start;
              final matchEnd = m.end;
              if (matchStart > q) {
                _consumeSteps((matchStart - q) >> 6);
              }
              if (matchEnd == p) {
                q = matchEnd + 1;
                continue;
              }
              if (out.length >= _maxArrayLength) {
                _throwJsRangeError(
                  'String.prototype.split: maximum array length exceeded',
                );
              }
              out.add(s.substring(p, matchStart));
              if (limit != null && out.length >= limit) return out;
              for (var i = 1; i <= m.groupCount; i++) {
                _tickStep();
                if (out.length >= _maxArrayLength) {
                  _throwJsRangeError(
                    'String.prototype.split: maximum array length exceeded',
                  );
                }
                out.add(m.group(i));
                if (limit != null && out.length >= limit) return out;
              }
              p = matchEnd;
              q = p;
            }
            if (out.length >= _maxArrayLength) {
              _throwJsRangeError(
                'String.prototype.split: maximum array length exceeded',
              );
            }
            out.add(s.substring(p));
            if (limit != null && out.length > limit) return out.sublist(0, limit);
            return out;
          }
          final sepStr = _toJsString(sep, onStep: _tickStep);
          if (sepStr.isEmpty) {
            if (s.isEmpty) return <Object?>[];
            final count = (limit != null && limit < s.length) ? limit : s.length;
            if (count > _maxArrayLength) {
              _throwJsRangeError(
                'String.prototype.split: maximum array length exceeded',
              );
            }
            _consumeSteps(count);
            return List<Object?>.generate(count, (i) => s[i], growable: true);
          }
          final out = <Object?>[];
          var pos = 0;
          while (true) {
            _tickStep();
            final idx = s.indexOf(sepStr, pos);
            if (idx < 0) {
              _consumeSteps((s.length - pos) >> 6);
              if (out.length >= _maxArrayLength) {
                _throwJsRangeError(
                  'String.prototype.split: maximum array length exceeded',
                );
              }
              out.add(s.substring(pos));
              break;
            }
            _consumeSteps((idx - pos) >> 6);
            if (out.length >= _maxArrayLength) {
              _throwJsRangeError(
                'String.prototype.split: maximum array length exceeded',
              );
            }
            out.add(s.substring(pos, idx));
            if (limit != null && out.length >= limit) return out;
            pos = idx + sepStr.length;
          }
          return out;
        });
      case 'substr':
        return ScriptingHostFunction.sync((a) {
          final len = s.length;
          var start = a.isNotEmpty ? _toSafeInt(a[0], min: -len, max: len) : 0;
          if (start < 0) start = (len + start).clamp(0, len);
          if (start >= len) return '';
          final count = a.length > 1 && a[1] != null
              ? _toSafeInt(a[1], min: 0, max: len)
              : len - start;
          if (count <= 0) return '';
          final end = (start + count).clamp(start, len);
          return s.substring(start, end);
        });
      case 'slice':
        return ScriptingHostFunction.sync((a) {
          final len = s.length;
          int resolveSliceIdx(Object? arg, int defaultVal) {
            if (arg == null) return defaultVal;
            final n = _jsToNumber(arg);
            if (n.isNaN) return 0;
            if (n.isInfinite) return n.isNegative ? 0 : len;
            if (n >= len) return len;
            if (n <= -len) return 0;
            final truncated = n.truncate();
            if (truncated < 0) return (len + truncated).clamp(0, len);
            return truncated.clamp(0, len);
          }

          final start = a.isNotEmpty ? resolveSliceIdx(a[0], 0) : 0;
          final end = a.length > 1 ? resolveSliceIdx(a[1], len) : len;
          if (start >= end) return '';
          return s.substring(start, end);
        });
      case 'substring':
        return ScriptingHostFunction.sync((a) {
          final len = s.length;
          var start = a.isNotEmpty && a[0] != null
              ? _clampJsStringIndex(_jsToNumber(a[0]), len)
              : 0;
          var end = a.length > 1 && a[1] != null
              ? _clampJsStringIndex(_jsToNumber(a[1]), len)
              : len;
          if (start > end) {
            final tmp = start;
            start = end;
            end = tmp;
          }
          return s.substring(start, end);
        });
      case 'replace':
        return ScriptingHostFunction.sync((a) {
          _tickStep();
          if (a.isEmpty) return s;
          final target = a[0];
          final repArg = a.length > 1 ? a[1] : null;
          final repFn = _asCallable(repArg);
          final staticRepStr = repFn == null
              ? (repArg == null ? 'undefined' : _toJsString(repArg, onStep: _tickStep))
              : null;
          String evalRep(Match m, int maxLen) {
            if (repFn != null) {
              final groups = <Object?>[
                for (var i = 0; i <= m.groupCount; i++) m.group(i),
                m.start,
                s,
              ];
              if (m is RegExpMatch && m.groupNames.isNotEmpty) {
                groups.add(<String, Object?>{
                  for (final name in m.groupNames) name: m.namedGroup(name),
                });
              }
              final res = repFn.callSync(groups);
              final out = res == null ? 'undefined' : _toJsString(res, onStep: _tickStep);
              if (out.length > maxLen) {
                _throwJsRangeError('String.prototype.replace: maximum string length exceeded');
              }
              return out;
            }
            return _expandReplacePattern(
              staticRepStr!,
              m,
              s,
              maxLength: maxLen,
              onStep: _tickStep,
              methodName: 'String.prototype.replace',
            );
          }

          if (target is _ScRegExp) {
            if (target.global && target.sticky) {
              target.lastIndex = 0;
              final matches = _collectStickyMatches(target, s, onStep: _tickStep);
              target.lastIndex = 0;
              return _applyRegExpMatchesReplacement(
                s,
                matches,
                evalRep,
                onStep: _tickStep,
                methodName: 'String.prototype.replace',
              );
            }
            if (target.sticky) {
              final startIndex = target.lastIndex < 0 ? 0 : target.lastIndex;
              if (startIndex > s.length) {
                target.lastIndex = 0;
                return s;
              }
              final m = target.regex.matchAsPrefix(s, startIndex) as RegExpMatch?;
              if (m == null) {
                target.lastIndex = 0;
                return s;
              }
              target.lastIndex = m.end;
              final fixedLen = m.start + (s.length - m.end);
              if (fixedLen > _maxStringLength) {
                _throwJsRangeError('String.prototype.replace: maximum string length exceeded');
              }
              final replacement = evalRep(m, _maxStringLength - fixedLen);
              final totalLen = fixedLen + replacement.length;
              if (totalLen > _maxStringLength) {
                _throwJsRangeError('String.prototype.replace: maximum string length exceeded');
              }
              _consumeSteps(totalLen >> 6);
              return '${s.substring(0, m.start)}$replacement${s.substring(m.end)}';
            }
            if (target.global) {
              target.lastIndex = 0;
              return _boundedReplaceAllMapped(
                s,
                target.regex,
                evalRep,
                methodName: 'String.prototype.replace',
              );
            }
            return _boundedReplaceFirstMapped(
              s,
              target.regex,
              evalRep,
              methodName: 'String.prototype.replace',
            );
          }
          if (target is RegExp) {
            return _boundedReplaceFirstMapped(
              s,
              target,
              evalRep,
              methodName: 'String.prototype.replace',
            );
          }
          return _boundedReplaceFirstMapped(
            s,
            _toJsString(target, onStep: _tickStep),
            evalRep,
            methodName: 'String.prototype.replace',
          );
        });
      case 'replaceAll':
        return ScriptingHostFunction.sync((a) {
          _tickStep();
          if (a.isNotEmpty && a[0] is _ScRegExp && !(a[0] as _ScRegExp).global) {
            throw _JsThrown(const <String, Object?>{
              '__gb_error__': true,
              'name': 'TypeError',
              'message': 'String.prototype.replaceAll called with a non-global RegExp argument',
            });
          }
          if (a.isEmpty) return s;
          final target = a[0];
          final repArg = a.length > 1 ? a[1] : null;
          final repFn = _asCallable(repArg);
          final staticRepStr = repFn == null
              ? (repArg == null ? 'undefined' : _toJsString(repArg, onStep: _tickStep))
              : null;
          String evalRep(Match m, int maxLen) {
            if (repFn != null) {
              final groups = <Object?>[
                for (var i = 0; i <= m.groupCount; i++) m.group(i),
                m.start,
                s,
              ];
              if (m is RegExpMatch && m.groupNames.isNotEmpty) {
                groups.add(<String, Object?>{
                  for (final name in m.groupNames) name: m.namedGroup(name),
                });
              }
              final res = repFn.callSync(groups);
              final out = res == null ? 'undefined' : _toJsString(res, onStep: _tickStep);
              if (out.length > maxLen) {
                _throwJsRangeError('String.prototype.replaceAll: maximum string length exceeded');
              }
              return out;
            }
            return _expandReplacePattern(
              staticRepStr!,
              m,
              s,
              maxLength: maxLen,
              onStep: _tickStep,
              methodName: 'String.prototype.replaceAll',
            );
          }

          if (target is _ScRegExp) {
            target.lastIndex = 0;
            if (target.sticky) {
              final matches = _collectStickyMatches(target, s, onStep: _tickStep);
              target.lastIndex = 0;
              return _applyRegExpMatchesReplacement(
                s,
                matches,
                evalRep,
                onStep: _tickStep,
                methodName: 'String.prototype.replaceAll',
              );
            }
            return _boundedReplaceAllMapped(
              s,
              target.regex,
              evalRep,
              methodName: 'String.prototype.replaceAll',
            );
          }
          if (target is RegExp) {
            return _boundedReplaceAllMapped(
              s,
              target,
              evalRep,
              methodName: 'String.prototype.replaceAll',
            );
          }
          return _boundedReplaceAllMapped(
            s,
            _toJsString(target, onStep: _tickStep),
            evalRep,
            methodName: 'String.prototype.replaceAll',
          );
        });
      case 'padStart':
        return ScriptingHostFunction.sync((a) => _jsPadString(s, a, start: true));
      case 'padEnd':
        return ScriptingHostFunction.sync((a) => _jsPadString(s, a, start: false));
      case 'repeat':
        return ScriptingHostFunction.sync((a) {
          _tickStep();
          if (a.isEmpty || a.first == null) return '';
          final raw = _jsToNumber(a.first).toDouble();
          if (raw.isNaN) return '';
          if (raw.isInfinite) {
            _throwJsRangeError('Invalid count value: $raw');
          }
          final trunc = raw.truncateToDouble();
          if (trunc < 0) {
            _throwJsRangeError('Invalid count value: $raw');
          }
          if (trunc == 0 || s.isEmpty) return '';
          if (trunc > _maxStringLength) {
            _throwJsRangeError(
              'String.prototype.repeat: maximum string length exceeded',
            );
          }
          final count = trunc.toInt();
          if (count > _maxStringLength ~/ s.length) {
            _throwJsRangeError(
              'String.prototype.repeat: maximum string length exceeded',
            );
          }
          final resultLen = count * s.length;
          _consumeSteps(1 + (resultLen >> 6));
          return s * count;
        });
      case 'charAt':
        return ScriptingHostFunction.sync((a) {
          final idx = _toSafeInt(a.firstOrNull);
          return (idx >= 0 && idx < s.length) ? s[idx] : '';
        });
      case 'charCodeAt':
        return ScriptingHostFunction.sync((a) {
          final idx = _toSafeInt(a.firstOrNull);
          return (idx >= 0 && idx < s.length) ? s.codeUnitAt(idx) : double.nan;
        });
      case 'codePointAt':
        return ScriptingHostFunction.sync((a) {
          final idx = _toSafeInt(a.firstOrNull);
          if (idx < 0 || idx >= s.length) return null;
          final first = s.codeUnitAt(idx);
          if (first >= 0xD800 && first <= 0xDBFF && idx + 1 < s.length) {
            final second = s.codeUnitAt(idx + 1);
            if (second >= 0xDC00 && second <= 0xDFFF) {
              return 0x10000 + ((first - 0xD800) << 10) + (second - 0xDC00);
            }
          }
          return first;
        });
      case 'at':
        return ScriptingHostFunction.sync((a) {
          final idx = _toSafeInt(a.firstOrNull);
          final resolved = idx < 0 ? s.length + idx : idx;
          return (resolved >= 0 && resolved < s.length) ? s[resolved] : null;
        });
      case 'search':
        return ScriptingHostFunction.sync((a) {
          final arg = a.firstOrNull;
          if (arg is _ScRegExp) {
            final prevLastIndex = arg.lastIndex;
            arg.lastIndex = 0;
            try {
              final m = arg.sticky
                  ? arg.regex.matchAsPrefix(s, 0)
                  : arg.regex.firstMatch(s);
              return m?.start ?? -1;
            } finally {
              arg.lastIndex = prevLastIndex;
            }
          }
          final re = _coerceToDartRegExp(arg);
          final m = re.firstMatch(s);
          return m?.start ?? -1;
        });
      case 'match':
        return ScriptingHostFunction.sync((a) {
          _consumeSteps(1 + (s.length >> 6));
          final arg = a.firstOrNull;
          if (arg is _ScRegExp && arg.global) {
            arg.lastIndex = 0;
            if (arg.sticky) {
              final matches = _collectStickyMatches(
                arg,
                s,
                onStep: _tickStep,
                maxMatches: _maxArrayLength,
                methodName: 'String.prototype.match',
              );
              arg.lastIndex = 0;
              if (matches.isEmpty) return null;
              return <Object?>[for (final m in matches) m.group(0)];
            }
            final all = <Object?>[];
            for (final m in arg.regex.allMatches(s)) {
              _tickStep();
              if (all.length >= _maxArrayLength) {
                _throwJsRangeError(
                  'String.prototype.match: maximum array length exceeded',
                );
              }
              all.add(m.group(0));
            }
            return all.isEmpty ? null : all;
          }
          if (arg is _ScRegExp && arg.sticky) {
            final m = arg.execMatch(s);
            if (m == null) return null;
            return _ScRegExpMatch.fromDartMatch(m, s);
          }
          final re = _coerceToDartRegExp(arg);
          final m = re.firstMatch(s);
          if (m == null) return null;
          return _ScRegExpMatch.fromDartMatch(m, s);
        });
      case 'matchAll':
        return ScriptingHostFunction.sync((a) {
          final arg = a.firstOrNull;
          if (arg is _ScRegExp) {
            if (!arg.global) {
              throw _JsThrown(const <String, Object?>{
                '__gb_error__': true,
                'name': 'TypeError',
                'message': 'String.prototype.matchAll called with a non-global RegExp argument',
              });
            }
            final rawLastIndex = arg.lastIndex;
            if (rawLastIndex > s.length) {
              _tickStep();
              return <Object?>[];
            }
            final startIndex = rawLastIndex < 0 ? 0 : rawLastIndex;
            _consumeSteps(1 + ((s.length - startIndex) >> 6));
            if (arg.sticky) {
              final matches = _collectStickyMatches(
                arg,
                s,
                startIndex: startIndex,
                onStep: _tickStep,
                maxMatches: _maxArrayLength,
                methodName: 'String.prototype.matchAll',
              );
              return <Object?>[
                for (final m in matches) _ScRegExpMatch.fromDartMatch(m, s),
              ];
            }
            final out = <Object?>[];
            for (final m in arg.regex.allMatches(s, startIndex)) {
              _tickStep();
              if (out.length >= _maxArrayLength) {
                _throwJsRangeError(
                  'String.prototype.matchAll: maximum array length exceeded',
                );
              }
              out.add(_ScRegExpMatch.fromDartMatch(m, s));
            }
            return out;
          }
          final RegExp re;
          if (arg is RegExp) {
            re = arg;
          } else {
            final pattern = arg == null ? '' : _toJsString(arg);
            try {
              re = RegExp(pattern);
            } on FormatException catch (e) {
              throw _JsThrown(<String, Object?>{
                '__gb_error__': true,
                'name': 'SyntaxError',
                'message': 'Invalid regular expression: ${e.message}',
              });
            }
          }
          _consumeSteps(1 + (s.length >> 6));
          final out = <Object?>[];
          for (final m in re.allMatches(s)) {
            _tickStep();
            if (out.length >= _maxArrayLength) {
              _throwJsRangeError(
                'String.prototype.matchAll: maximum array length exceeded',
              );
            }
            out.add(_ScRegExpMatch.fromDartMatch(m, s));
          }
          return out;
        });
      case 'Symbol(Symbol.iterator)':
        return ScriptingHostFunction.sync((_) {
          final chars = _iterateStringCodePoints(s, methodName: 'String[Symbol.iterator]');
          var idx = 0;
          late final Map<String, Object?> iter;
          iter = <String, Object?>{
            'next': ScriptingHostFunction.sync((_) {
              if (idx < chars.length) {
                return <String, Object?>{'value': chars[idx++], 'done': false};
              }
              return const <String, Object?>{'value': null, 'done': true};
            }),
            'Symbol(Symbol.iterator)': ScriptingHostFunction.sync((_) => iter),
          };
          return iter;
        });
      default:
        return null;
    }
  }

  static Never _throwJsRangeError(String message) {
    throw _JsThrown(<String, Object?>{
      '__gb_error__': true,
      'name': 'RangeError',
      'message': message,
    });
  }

  static Never _throwJsSyntaxError(String message) {
    throw _JsThrown(<String, Object?>{
      '__gb_error__': true,
      'name': 'SyntaxError',
      'message': message,
    });
  }

  static void _checkBigIntBitLimit(BigInt value) {
    if (value.bitLength > _maxBigIntBits) {
      _throwJsRangeError('Maximum BigInt size exceeded ($_maxBigIntBits bits)');
    }
  }

  static Object _compactBigInt(BigInt value) {
    _checkBigIntBitLimit(value);
    if (value >= _minDartInt64 && value <= _maxDartInt64) {
      return value.toInt();
    }
    return value;
  }

  static BigInt _parseJsBigIntString(String raw) {
    if (raw.length > _maxBigIntStringLength) {
      _throwJsRangeError(
        'BigInt string exceeds maximum length ($_maxBigIntStringLength)',
      );
    }
    final s = raw.trim();
    if (s.isEmpty) return BigInt.zero;

    if (s.length >= 2 && s[0] == '0') {
      final prefix = s[1];
      if (prefix == 'x' || prefix == 'X') {
        final digits = s.substring(2);
        if (digits.isEmpty || !RegExp(r'^[0-9a-fA-F]+$').hasMatch(digits)) {
          _throwJsSyntaxError('Cannot convert $raw to a BigInt');
        }
        final trimmed = digits.replaceFirst(RegExp(r'^0+'), '');
        if (trimmed.isEmpty) return BigInt.zero;
        if (trimmed.length > (_maxBigIntBits >> 2)) {
          _throwJsRangeError('Maximum BigInt size exceeded ($_maxBigIntBits bits)');
        }
        final parsed = BigInt.parse(trimmed, radix: 16);
        _checkBigIntBitLimit(parsed);
        return parsed;
      }
      if (prefix == 'b' || prefix == 'B') {
        final digits = s.substring(2);
        if (digits.isEmpty || !RegExp(r'^[01]+$').hasMatch(digits)) {
          _throwJsSyntaxError('Cannot convert $raw to a BigInt');
        }
        final trimmed = digits.replaceFirst(RegExp(r'^0+'), '');
        if (trimmed.isEmpty) return BigInt.zero;
        if (trimmed.length > _maxBigIntBits) {
          _throwJsRangeError('Maximum BigInt size exceeded ($_maxBigIntBits bits)');
        }
        final parsed = BigInt.parse(trimmed, radix: 2);
        _checkBigIntBitLimit(parsed);
        return parsed;
      }
      if (prefix == 'o' || prefix == 'O') {
        final digits = s.substring(2);
        if (digits.isEmpty || !RegExp(r'^[0-7]+$').hasMatch(digits)) {
          _throwJsSyntaxError('Cannot convert $raw to a BigInt');
        }
        final trimmed = digits.replaceFirst(RegExp(r'^0+'), '');
        if (trimmed.isEmpty) return BigInt.zero;
        if (trimmed.length > ((_maxBigIntBits + 2) ~/ 3)) {
          _throwJsRangeError('Maximum BigInt size exceeded ($_maxBigIntBits bits)');
        }
        final parsed = BigInt.parse(trimmed, radix: 8);
        _checkBigIntBitLimit(parsed);
        return parsed;
      }
    }

    var negative = false;
    var digits = s;
    if (s[0] == '+' || s[0] == '-') {
      negative = s[0] == '-';
      digits = s.substring(1);
    }
    if (digits.isEmpty || !RegExp(r'^\d+$').hasMatch(digits)) {
      _throwJsSyntaxError('Cannot convert $raw to a BigInt');
    }
    final trimmed = digits.replaceFirst(RegExp(r'^0+'), '');
    if (trimmed.isEmpty) return BigInt.zero;
    // floor(65536 * log10(2)) + 1 = 19729
    if (trimmed.length > 19729) {
      _throwJsRangeError('Maximum BigInt size exceeded ($_maxBigIntBits bits)');
    }
    final parsed = BigInt.parse(trimmed, radix: 10);
    _checkBigIntBitLimit(parsed);
    return negative ? -parsed : parsed;
  }

  static ScriptingHostFunction? _bigIntMethod(BigInt n, String name) {
    switch (name) {
      case 'toString':
        return ScriptingHostFunction.sync((a) {
          if (a.isEmpty || a.first == null) {
            return n.toString();
          }
          final raw = _jsToNumber(a.first);
          if (raw.isNaN || !raw.isFinite) {
            _throwJsRangeError('toString() radix argument must be between 2 and 36');
          }
          final trunc = raw.truncateToDouble();
          if (trunc < 2 || trunc > 36) {
            _throwJsRangeError('toString() radix argument must be between 2 and 36');
          }
          return n.toRadixString(trunc.toInt());
        });
      case 'valueOf':
        return ScriptingHostFunction.sync((_) => n);
      case 'toLocaleString':
        return ScriptingHostFunction.sync((_) => n.toString());
      default:
        return null;
    }
  }

  static Object _applyBigIntBinary(String op, BigInt lb, BigInt rb) {
    switch (op) {
      case '+':
        return _compactBigInt(lb + rb);
      case '-':
        return _compactBigInt(lb - rb);
      case '*':
        if (lb != BigInt.zero &&
            rb != BigInt.zero &&
            (lb.bitLength + rb.bitLength - 1) > _maxBigIntBits) {
          _throwJsRangeError('Maximum BigInt size exceeded ($_maxBigIntBits bits)');
        }
        return _compactBigInt(lb * rb);
      case '/':
        if (rb == BigInt.zero) {
          _throwJsRangeError('Division by zero');
        }
        return _compactBigInt(lb ~/ rb);
      case '%':
        if (rb == BigInt.zero) {
          _throwJsRangeError('Division by zero');
        }
        return _compactBigInt(lb.remainder(rb));
      case '**':
        if (rb < BigInt.zero) {
          _throwJsRangeError('Exponent must be positive');
        }
        if (rb == BigInt.zero) return 1;
        if (lb == BigInt.zero) return 0;
        if (lb == BigInt.one) return 1;
        if (lb == -BigInt.one) return rb.isOdd ? -1 : 1;
        if (rb > BigInt.from(_maxBigIntBits)) {
          _throwJsRangeError('Maximum BigInt size exceeded ($_maxBigIntBits bits)');
        }
        final exp = rb.toInt();
        if (lb.bitLength > 1 && (lb.bitLength - 1) * exp >= _maxBigIntBits) {
          _throwJsRangeError('Maximum BigInt size exceeded ($_maxBigIntBits bits)');
        }
        return _compactBigInt(lb.pow(exp));
      case '|':
        return _compactBigInt(lb | rb);
      case '^':
        return _compactBigInt(lb ^ rb);
      case '&':
        return _compactBigInt(lb & rb);
      case '<<':
        if (rb < BigInt.zero) {
          final neg = -rb;
          if (neg > BigInt.from(_maxBigIntBits)) {
            return lb.isNegative ? -1 : 0;
          }
          return _compactBigInt(lb >> neg.toInt());
        }
        if (lb == BigInt.zero) return 0;
        if (rb > BigInt.from(_maxBigIntBits) ||
            lb.bitLength + rb.toInt() > _maxBigIntBits) {
          _throwJsRangeError('Maximum BigInt size exceeded ($_maxBigIntBits bits)');
        }
        return _compactBigInt(lb << rb.toInt());
      case '>>':
        if (rb < BigInt.zero) {
          final neg = -rb;
          if (lb == BigInt.zero) return 0;
          if (neg > BigInt.from(_maxBigIntBits) ||
              lb.bitLength + neg.toInt() > _maxBigIntBits) {
            _throwJsRangeError('Maximum BigInt size exceeded ($_maxBigIntBits bits)');
          }
          return _compactBigInt(lb << neg.toInt());
        }
        if (rb > BigInt.from(_maxBigIntBits)) {
          return lb.isNegative ? -1 : 0;
        }
        return _compactBigInt(lb >> rb.toInt());
      case '>>>':
        _throwJsTypeError('BigInts have no unsigned right shift, use >> instead');
      default:
        _throwJsTypeError('Unsupported BigInt operator: $op');
    }
  }

  static int? _compareBigIntAndNum(BigInt b, num n) {
    if (n.isNaN) return null;
    if (n == double.infinity) return -1;
    if (n == double.negativeInfinity) return 1;
    if (n is int) return b.compareTo(BigInt.from(n));
    final d = n.toDouble();
    final trunc = d.truncateToDouble();
    final truncBig = BigInt.from(trunc);
    final cmp = b.compareTo(truncBig);
    if (cmp != 0) return cmp;
    if (d > trunc) return -1;
    if (d < trunc) return 1;
    return 0;
  }

  static bool _compareBigIntOp(String op, Object? l, Object? r) {
    int? cmp;
    if (l is BigInt && r is BigInt) {
      cmp = l.compareTo(r);
    } else if (l is BigInt) {
      if (r is String) {
        try {
          cmp = l.compareTo(_parseJsBigIntString(r));
        } catch (_) {
          cmp = _compareBigIntAndNum(l, _jsToNumber(r));
        }
      } else {
        cmp = _compareBigIntAndNum(l, _jsToNumber(r));
      }
    } else if (r is BigInt) {
      int? rev;
      if (l is String) {
        try {
          rev = r.compareTo(_parseJsBigIntString(l));
        } catch (_) {
          rev = _compareBigIntAndNum(r, _jsToNumber(l));
        }
      } else {
        rev = _compareBigIntAndNum(r, _jsToNumber(l));
      }
      cmp = rev == null ? null : -rev;
    }
    if (cmp == null) return false;
    switch (op) {
      case '<':
        return cmp < 0;
      case '<=':
        return cmp <= 0;
      case '>':
        return cmp > 0;
      case '>=':
        return cmp >= 0;
      default:
        return false;
    }
  }

  static String _numToBase10String(num n) {
    if (n.isNaN) return 'NaN';
    if (n == double.infinity) return 'Infinity';
    if (n == double.negativeInfinity) return '-Infinity';
    if (n == 0) return '0';
    if (n is double && n == n.truncateToDouble() && n.abs() <= 9007199254740991.0) {
      return n.toInt().toString();
    }
    return n.toString();
  }

  static String _doubleToRadixString(double value, int radix) {
    if (value == 0) return '0';
    final negative = value < 0;
    final absVal = value.abs();
    final intPart = absVal.truncateToDouble();
    var frac = absVal - intPart;
    final String intStr;
    if (intPart <= 9007199254740991.0) {
      intStr = intPart.toInt().toRadixString(radix);
    } else {
      intStr = BigInt.from(intPart).toRadixString(radix);
    }
    if (frac == 0) {
      return negative ? '-$intStr' : intStr;
    }
    const digits = '0123456789abcdefghijklmnopqrstuvwxyz';
    final sb = StringBuffer(negative ? '-$intStr.' : '$intStr.');
    for (var i = 0; i < 52 && frac > 0; i++) {
      frac *= radix;
      final d = frac.floor();
      sb.write(digits[d]);
      frac -= d;
    }
    return sb.toString();
  }

  ScriptingHostFunction? _numberMethod(num n, String name) {
    switch (name) {
      case 'toFixed':
        return ScriptingHostFunction.sync((a) {
          final int digits;
          if (a.isEmpty || a.first == null) {
            digits = 0;
          } else {
            final raw = _jsToNumber(a.first);
            if (raw.isNaN) {
              digits = 0;
            } else if (!raw.isFinite) {
              _throwJsRangeError('toFixed() digits argument must be between 0 and 100');
            } else {
              final trunc = raw.truncateToDouble();
              if (trunc < 0 || trunc > 100) {
                _throwJsRangeError('toFixed() digits argument must be between 0 and 100');
              }
              digits = trunc.toInt();
            }
          }
          if (!n.isFinite) return _numToBase10String(n);
          final normalized = n == 0 ? 0 : n;
          if (normalized.abs() >= 1e21) return _numToBase10String(normalized);
          if (digits <= 20) return normalized.toStringAsFixed(digits);
          final base = normalized.toStringAsFixed(20);
          if (base.contains('e') || base.contains('E')) return base;
          return '$base${'0' * (digits - 20)}';
        });
      case 'toString':
        return ScriptingHostFunction.sync((a) {
          if (a.isEmpty || a.first == null) {
            return _numToBase10String(n);
          }
          final raw = _jsToNumber(a.first);
          if (raw.isNaN || !raw.isFinite) {
            _throwJsRangeError('toString() radix argument must be between 2 and 36');
          }
          final trunc = raw.truncateToDouble();
          if (trunc < 2 || trunc > 36) {
            _throwJsRangeError('toString() radix argument must be between 2 and 36');
          }
          final radix = trunc.toInt();
          if (!n.isFinite) return _numToBase10String(n);
          if (radix == 10) return _numToBase10String(n);
          if (n == 0) return '0';
          if (n is int) return n.toRadixString(radix);
          return _doubleToRadixString(n.toDouble(), radix);
        });
      case 'toPrecision':
        return ScriptingHostFunction.sync((a) {
          if (a.isEmpty || a.first == null) {
            return _numToBase10String(n);
          }
          final raw = _jsToNumber(a.first);
          if (!n.isFinite) return _numToBase10String(n);
          if (raw.isNaN || !raw.isFinite) {
            _throwJsRangeError('toPrecision() argument must be between 1 and 100');
          }
          final trunc = raw.truncateToDouble();
          if (trunc < 1 || trunc > 100) {
            _throwJsRangeError('toPrecision() argument must be between 1 and 100');
          }
          final precision = trunc.toInt();
          final normalized = n == 0 ? 0 : n;
          if (precision <= 21) return normalized.toStringAsPrecision(precision);
          final base = normalized.toStringAsPrecision(21);
          final expIdx = base.indexOf('e');
          final pad = '0' * (precision - 21);
          if (expIdx >= 0) {
            final mantissa = base.substring(0, expIdx);
            final exp = base.substring(expIdx);
            return '${mantissa.contains('.') ? mantissa : '$mantissa.'}$pad$exp';
          }
          return '${base.contains('.') ? base : '$base.'}$pad';
        });
      case 'toExponential':
        return ScriptingHostFunction.sync((a) {
          if (a.isEmpty || a.first == null) {
            if (!n.isFinite) return _numToBase10String(n);
            final normalized = n == 0 ? 0 : n;
            return normalized.toStringAsExponential();
          }
          final raw = _jsToNumber(a.first);
          if (!n.isFinite) return _numToBase10String(n);
          final int digits;
          if (raw.isNaN) {
            digits = 0;
          } else if (!raw.isFinite) {
            _throwJsRangeError('toExponential() argument must be between 0 and 100');
          } else {
            final trunc = raw.truncateToDouble();
            if (trunc < 0 || trunc > 100) {
              _throwJsRangeError('toExponential() argument must be between 0 and 100');
            }
            digits = trunc.toInt();
          }
          final normalized = n == 0 ? 0 : n;
          if (digits <= 20) return normalized.toStringAsExponential(digits);
          final base = normalized.toStringAsExponential(20);
          final expIdx = base.indexOf('e');
          return '${base.substring(0, expIdx)}${'0' * (digits - 20)}${base.substring(expIdx)}';
        });
      case 'valueOf':
        return ScriptingHostFunction.sync((_) => n);
      case 'toLocaleString':
        return ScriptingHostFunction.sync((_) => _numToBase10String(n));
      default:
        return null;
    }
  }

  String _boundedReplaceAllMapped(
    String s,
    Pattern pattern,
    String Function(Match, int) evalRep, {
    required String methodName,
  }) {
    _tickStep();
    final sb = StringBuffer();
    var nextSourcePos = 0;
    for (final m in pattern.allMatches(s)) {
      _tickStep();
      if (m.start >= nextSourcePos) {
        final unchangedLen = m.start - nextSourcePos;
        if (sb.length + unchangedLen > _maxStringLength) {
          _throwJsRangeError('$methodName: maximum string length exceeded');
        }
        if (unchangedLen > 0) {
          sb.write(s.substring(nextSourcePos, m.start));
        }
        final remaining = _maxStringLength - sb.length;
        final replacement = evalRep(m, remaining);
        if (sb.length + replacement.length > _maxStringLength) {
          _throwJsRangeError('$methodName: maximum string length exceeded');
        }
        sb.write(replacement);
        nextSourcePos = m.end;
      }
    }
    final tailLen = s.length - nextSourcePos;
    if (sb.length + tailLen > _maxStringLength) {
      _throwJsRangeError('$methodName: maximum string length exceeded');
    }
    if (tailLen > 0) {
      sb.write(s.substring(nextSourcePos));
    }
    _consumeSteps(sb.length >> 6);
    return sb.toString();
  }

  String _boundedReplaceFirstMapped(
    String s,
    Pattern pattern,
    String Function(Match, int) evalRep, {
    required String methodName,
  }) {
    _tickStep();
    final it = pattern.allMatches(s).iterator;
    if (!it.moveNext()) return s;
    final m = it.current;
    final fixedLen = m.start + (s.length - m.end);
    if (fixedLen > _maxStringLength) {
      _throwJsRangeError('$methodName: maximum string length exceeded');
    }
    final replacement = evalRep(m, _maxStringLength - fixedLen);
    final totalLen = fixedLen + replacement.length;
    if (totalLen > _maxStringLength) {
      _throwJsRangeError('$methodName: maximum string length exceeded');
    }
    _consumeSteps(totalLen >> 6);
    return '${s.substring(0, m.start)}$replacement${s.substring(m.end)}';
  }

  static String _expandReplacePattern(
    String template,
    Match m,
    String input, {
    int maxLength = _maxStringLength,
    void Function()? onStep,
    String methodName = 'String.prototype.replace',
  }) {
    if (!template.contains(r'$')) {
      if (template.length > maxLength) {
        _throwJsRangeError('$methodName: maximum string length exceeded');
      }
      return template;
    }
    final sb = StringBuffer();
    void appendBounded(String chunk) {
      if (sb.length + chunk.length > maxLength) {
        _throwJsRangeError('$methodName: maximum string length exceeded');
      }
      sb.write(chunk);
    }

    var i = 0;
    while (i < template.length) {
      if (template.codeUnitAt(i) == 0x24 /* $ */ && i + 1 < template.length) {
        onStep?.call();
        final next = template[i + 1];
        if (next == r'$') {
          appendBounded(r'$');
          i += 2;
          continue;
        }
        if (next == '&') {
          appendBounded(m.group(0) ?? '');
          i += 2;
          continue;
        }
        if (next == '`') {
          if (sb.length + m.start > maxLength) {
            _throwJsRangeError('$methodName: maximum string length exceeded');
          }
          sb.write(input.substring(0, m.start));
          i += 2;
          continue;
        }
        if (next == "'") {
          final tailLen = input.length - m.end;
          if (sb.length + tailLen > maxLength) {
            _throwJsRangeError('$methodName: maximum string length exceeded');
          }
          sb.write(input.substring(m.end));
          i += 2;
          continue;
        }
        if (next == '<' && m is RegExpMatch && m.groupNames.isNotEmpty) {
          final close = template.indexOf('>', i + 2);
          if (close >= i + 2) {
            final groupName = template.substring(i + 2, close);
            if (m.groupNames.contains(groupName)) {
              appendBounded(m.namedGroup(groupName) ?? '');
            }
            i = close + 1;
            continue;
          }
        }
        final d1 = next.codeUnitAt(0) - 0x30;
        if (d1 >= 0 && d1 <= 9) {
          var numIdx = d1;
          var consumed = 2;
          if (i + 2 < template.length) {
            final d2 = template.codeUnitAt(i + 2) - 0x30;
            if (d2 >= 0 && d2 <= 9 && (numIdx * 10 + d2) <= m.groupCount) {
              numIdx = numIdx * 10 + d2;
              consumed = 3;
            }
          }
          if (numIdx > 0 && numIdx <= m.groupCount) {
            appendBounded(m.group(numIdx) ?? '');
            i += consumed;
            continue;
          }
        }
      }
      if (sb.length + 1 > maxLength) {
        _throwJsRangeError('$methodName: maximum string length exceeded');
      }
      sb.write(template[i]);
      i++;
    }
    return sb.toString();
  }

  static Object? _applyUnary(String op, Object? v) {
    switch (op) {
      case '!':
        return !_isTruthy(v);
      case '-':
        if (v is BigInt) return _compactBigInt(-v);
        final n = _jsToNumber(v);
        if (n == 0) return n.isNegative ? 0.0 : -0.0;
        return -n;
      case '+':
        if (v is BigInt) {
          _throwJsTypeError('Cannot convert a BigInt value to a number');
        }
        return _jsToNumber(v);
      case '~':
        if (v is BigInt) return _compactBigInt(~v);
        return ~_toInt32(_jsToNumber(v));
      case 'void':
        return null;
      case 'typeof':
        if (v == null) return 'undefined';
        if (v is bool) return 'boolean';
        if (v is num) return 'number';
        if (v is BigInt) return 'bigint';
        if (v is String) return 'string';
        if (v is ScriptingCallable) return 'function';
        if (v is Map && (v['__call__'] is ScriptingCallable || v['__gb_class__'] is _ScClassDef)) {
          return 'function';
        }
        if (v is _ScProxy) {
          Object t = v.target;
          var unwrapSteps = 0;
          while (t is _ScProxy && unwrapSteps < _maxProxyDepth) {
            t = t.target;
            unwrapSteps++;
          }
          if (t is ScriptingCallable ||
              (t is Map && (t['__call__'] is ScriptingCallable || t['__gb_class__'] is _ScClassDef))) {
            return 'function';
          }
          return 'object';
        }
        return 'object';
      default:
        return v;
    }
  }

  Object? _applyBinary(
    String op,
    Object? l,
    Object? r, {
    void Function()? onStep,
  }) {
    BigInt? tryCoerceBigIntOperand(Object? v) {
      if (v is BigInt) return v;
      if (v is int) return BigInt.from(v);
      if (v is double && v.isFinite && v == v.truncateToDouble()) {
        return BigInt.from(v);
      }
      return null;
    }

    switch (op) {
      case '+':
        final lp = (l is List || l is Map)
            ? _toPrimitive(
                l,
                preferString: l is Map && l.containsKey('__gb_date__'),
                onStep: onStep,
              )
            : l;
        final rp = (r is List || r is Map)
            ? _toPrimitive(
                r,
                preferString: r is Map && r.containsKey('__gb_date__'),
                onStep: onStep,
              )
            : r;
        if (lp is String || rp is String) {
          final ls = _toJsString(lp, onStep: onStep);
          final rs = _toJsString(rp, onStep: onStep);
          if (ls.length + rs.length > _maxStringLength) {
            _throwJsRangeError('Invalid string length');
          }
          return '$ls$rs';
        }
        if (lp is BigInt || rp is BigInt) {
          final lb = tryCoerceBigIntOperand(lp);
          final rb = tryCoerceBigIntOperand(rp);
          if (lb != null && rb != null) return _applyBigIntBinary('+', lb, rb);
        }
        return _jsToNumber(lp) + _jsToNumber(rp);
      case '-':
      case '*':
      case '/':
      case '%':
      case '**':
      case '|':
      case '^':
      case '&':
      case '<<':
      case '>>':
      case '>>>':
        if (l is BigInt || r is BigInt) {
          final lb = tryCoerceBigIntOperand(l);
          final rb = tryCoerceBigIntOperand(r);
          if (lb != null && rb != null) return _applyBigIntBinary(op, lb, rb);
        }
        switch (op) {
          case '-':
            return _jsToNumber(l) - _jsToNumber(r);
          case '*':
            return _jsToNumber(l) * _jsToNumber(r);
          case '/':
            return _jsToNumber(l) / _jsToNumber(r);
          case '%':
            final lv = _jsToNumber(l);
            final rv = _jsToNumber(r);
            if (lv.isNaN || rv.isNaN || lv.isInfinite || rv == 0) return double.nan;
            if (rv.isInfinite) return lv;
            return lv.remainder(rv);
          case '**':
            return _jsPow(_jsToNumber(l), _jsToNumber(r));
          case '|':
            return _toInt32(_jsToNumber(l)) | _toInt32(_jsToNumber(r));
          case '^':
            return _toInt32(_jsToNumber(l)) ^ _toInt32(_jsToNumber(r));
          case '&':
            return _toInt32(_jsToNumber(l)) & _toInt32(_jsToNumber(r));
          case '<<':
            return (_toInt32(_jsToNumber(l)) << (_toUint32(_jsToNumber(r)) & 0x1F)).toSigned(32);
          case '>>':
            return _toInt32(_jsToNumber(l)) >> (_toUint32(_jsToNumber(r)) & 0x1F);
          case '>>>':
            return _toUint32(_jsToNumber(l)) >>> (_toUint32(_jsToNumber(r)) & 0x1F);
        }
        return null;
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
        if (l is BigInt || r is BigInt) return _compareBigIntOp('<', l, r);
        return _jsToNumber(l) < _jsToNumber(r);
      case '<=':
        if (l is String && r is String) return l.compareTo(r) <= 0;
        if (l is BigInt || r is BigInt) return _compareBigIntOp('<=', l, r);
        return _jsToNumber(l) <= _jsToNumber(r);
      case '>':
        if (l is String && r is String) return l.compareTo(r) > 0;
        if (l is BigInt || r is BigInt) return _compareBigIntOp('>', l, r);
        return _jsToNumber(l) > _jsToNumber(r);
      case '>=':
        if (l is String && r is String) return l.compareTo(r) >= 0;
        if (l is BigInt || r is BigInt) return _compareBigIntOp('>=', l, r);
        return _jsToNumber(l) >= _jsToNumber(r);
      case 'in':
        return _evalInOperator(l, r);
      case 'instanceof':
        return _checkInstanceOf(l, r);
      default:
        return null;
    }
  }

  bool _evalInOperator(Object? l, Object? r) {
    if (r is _ScProxy) {
      return _withProxyGuard(() {
        if (r.revoked) {
          _throwJsTypeError("Cannot perform 'has' on a proxy that has been revoked");
        }
        final trap = _getProxyTrap(r, 'has');
        if (trap != null) {
          final key = l?.toString() ?? '';
          return _isTruthy(trap.callSync(<Object?>[r.target, key], thisObj: r.handler));
        }
        return _evalInOperator(l, r.target);
      });
    }
    if (r is Map) {
      return r.containsKey(l?.toString());
    }
    if (r is List) {
      final key = l?.toString() ?? '';
      if (key == 'length') return true;
      final idx = _toIndexOrNull(l);
      return idx != null && idx >= 0 && idx < r.length;
    }
    return false;
  }

  static int? _resolveArrayFromIndex(List<Object?> args, int len) {
    if (len == 0) return null;
    if (args.length <= 1 || args[1] == null) return 0;
    final raw = _jsToNumber(args[1]);
    if (raw.isNaN) return 0;
    if (raw >= len) return null;
    if (raw <= -len) return 0;
    final n = raw.truncate();
    if (n >= 0) return n;
    final k = len + n;
    return k < 0 ? 0 : k;
  }

  static int? _resolveArrayLastFromIndex(List<Object?> args, int len) {
    if (len == 0) return null;
    if (args.length <= 1) return len - 1;
    final raw = _jsToNumber(args[1]);
    if (raw.isNaN) return 0;
    if (raw >= len - 1) return len - 1;
    if (raw <= -(len + 1)) return null;
    final n = raw.truncate();
    if (n >= 0) return n < len ? n : len - 1;
    final k = len + n;
    return k < 0 ? null : k;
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
      'Array' => instance is List && instance is! _ScTypedArray,
      'Float32Array' => instance is _ScTypedArray && instance.kind == _ScTypedArrayKind.float32,
      'Float64Array' => instance is _ScTypedArray && instance.kind == _ScTypedArrayKind.float64,
      'Int32Array' => instance is _ScTypedArray && instance.kind == _ScTypedArrayKind.int32,
      'Uint32Array' => instance is _ScTypedArray && instance.kind == _ScTypedArrayKind.uint32,
      'Uint16Array' => instance is _ScTypedArray && instance.kind == _ScTypedArrayKind.uint16,
      'Int16Array' => instance is _ScTypedArray && instance.kind == _ScTypedArrayKind.int16,
      'Int8Array' => instance is _ScTypedArray && instance.kind == _ScTypedArrayKind.int8,
      'RegExp' => instance is _ScRegExp || instance is RegExp,
      'Date' => instance is Map && instance.containsKey('__gb_date__'),
      'Map' => instance is Map && instance.containsKey('__gb_map__'),
      'Set' => instance is Map && instance.containsKey('__gb_set__'),
      'WeakMap' => instance is Map && instance.containsKey('__gb_weakmap__'),
      'WeakSet' => instance is Map && instance.containsKey('__gb_weakset__'),
      'URL' => instance is Map && instance.containsKey('__gb_url__'),
      'URLSearchParams' => instance is Map && instance.containsKey('__gb_usp__'),
      'Uint8ClampedArray' => instance is Map && instance['__gb_uint8_clamped__'] == true,
      'Uint8Array' => instance is Map &&
          instance.containsKey('__gb_uint8__') &&
          instance['__gb_uint8_clamped__'] != true &&
          !instance.containsKey('__gb_array_buffer__') &&
          !instance.containsKey('__gb_arraybuffer__'),
      'ArrayBuffer' => instance is Map &&
          (instance.containsKey('__gb_array_buffer__') ||
              instance.containsKey('__gb_arraybuffer__')),
      'DataView' => instance is Map && instance.containsKey('__gb_data_view__'),
      'Headers' => instance is Map && instance.containsKey('__gb_headers__'),
      'FormData' => instance is Map && instance.containsKey('__gb_formdata__'),
      'Blob' => instance is Map && instance.containsKey('__gb_blob__'),
      'Request' => instance is Map && instance['__gb_request__'] == true,
      'Response' => instance is Map && instance['__gb_response__'] == true,
      'Observable' => instance is Map && instance.containsKey('__gb_observable__'),
      'WebSocket' => instance is Map && instance['__gb_ws__'] == true,
      'ReadableStream' => instance is Map && instance['__gb_stream__'] == 'ReadableStream',
      'WritableStream' => instance is Map && instance['__gb_stream__'] == 'WritableStream',
      'TransformStream' => instance is Map && instance['__gb_stream__'] == 'TransformStream',
      'ReadableStreamDefaultReader' => instance is Map &&
          instance['__gb_stream_reader__'] == 'ReadableStreamDefaultReader',
      'ReadableStreamDefaultController' => instance is Map &&
          instance['__gb_stream_controller__'] == 'ReadableStreamDefaultController',
      'WritableStreamDefaultWriter' => instance is Map &&
          instance['__gb_stream_writer__'] == 'WritableStreamDefaultWriter',
      'WritableStreamDefaultController' => instance is Map &&
          instance['__gb_stream_controller__'] == 'WritableStreamDefaultController',
      'TransformStreamDefaultController' => instance is Map &&
          instance['__gb_stream_controller__'] == 'TransformStreamDefaultController',
      'AggregateError' => instance is Map &&
          (instance['__gb_aggregate_error__'] == true ||
              (instance['__gb_error__'] == true && instance['name'] == 'AggregateError')),
      'Error' => instance is Map && instance['__gb_error__'] == true,
      _ => false,
    };
  }

  Object? _applyCompoundAssign(
    String op,
    Object? prev,
    Object? Function() rhsFn, {
    void Function()? onStep,
  }) {
    switch (op) {
      case '??=':
        return prev ?? rhsFn();
      case '||=':
        return _isTruthy(prev) ? prev : rhsFn();
      case '&&=':
        return _isTruthy(prev) ? rhsFn() : prev;
      case '+=':
        return _applyBinary('+', prev, rhsFn(), onStep: onStep);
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
    var radix = radixArg != null ? _toInt32(_jsToNumber(radixArg)) : 0;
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
    final slice = lower.substring(0, end);
    final parsed = int.tryParse(slice, radix: radix);
    if (parsed != null) {
      if (parsed == 0) return sign < 0 ? -0.0 : 0;
      return sign * parsed;
    }
    var firstNonZero = 0;
    while (firstNonZero < slice.length && slice.codeUnitAt(firstNonZero) == 0x30) {
      firstNonZero++;
    }
    if (firstNonZero == slice.length) {
      return sign < 0 ? -0.0 : 0;
    }
    final sig = slice.substring(firstNonZero);
    if (sig.length > 1025) {
      return sign < 0 ? double.negativeInfinity : double.infinity;
    }
    final big = BigInt.tryParse(sig, radix: radix);
    double value;
    if (big != null) {
      value = big.toDouble();
    } else {
      value = 0.0;
      final r = radix.toDouble();
      for (var i = 0; i < sig.length; i++) {
        final cu = sig.codeUnitAt(i);
        final digit = cu <= 0x39 ? cu - 0x30 : cu - 0x61 + 10;
        value = value * r + digit;
        if (value.isInfinite) break;
      }
    }
    return sign < 0 ? -value : value;
  }

  static const String _kJsUriHexUpper = '0123456789ABCDEF';

  static Never _throwJsUriError(String message) {
    throw _JsThrown(<String, Object?>{
      '__gb_error__': true,
      'name': 'URIError',
      'message': message,
    });
  }

  static bool _isJsUriAlwaysUnescaped(int cu) {
    return (cu >= 0x41 && cu <= 0x5A) || // A-Z
        (cu >= 0x61 && cu <= 0x7A) || // a-z
        (cu >= 0x30 && cu <= 0x39) || // 0-9
        cu == 0x2D || // -
        cu == 0x5F || // _
        cu == 0x2E || // .
        cu == 0x21 || // !
        cu == 0x7E || // ~
        cu == 0x2A || // *
        cu == 0x27 || // '
        cu == 0x28 || // (
        cu == 0x29; // )
  }

  static bool _isJsUriReservedOrHash(int cu) {
    return cu == 0x3B || // ;
        cu == 0x2F || // /
        cu == 0x3F || // ?
        cu == 0x3A || // :
        cu == 0x40 || // @
        cu == 0x26 || // &
        cu == 0x3D || // =
        cu == 0x2B || // +
        cu == 0x24 || // $
        cu == 0x2C || // ,
        cu == 0x23; // #
  }

  static int _jsUriHexDigit(int cu) {
    if (cu >= 0x30 && cu <= 0x39) return cu - 0x30;
    if (cu >= 0x41 && cu <= 0x46) return cu - 0x41 + 10;
    if (cu >= 0x61 && cu <= 0x66) return cu - 0x61 + 10;
    return -1;
  }

  static void _writePercentByte(StringBuffer sb, int byte) {
    sb
      ..writeCharCode(0x25) // %
      ..write(_kJsUriHexUpper[(byte >> 4) & 0x0F])
      ..write(_kJsUriHexUpper[byte & 0x0F]);
  }

  static String _jsEncodeUri(
    String input, {
    required bool preserveReserved,
    void Function(int)? consumeSteps,
  }) {
    consumeSteps?.call(1);
    final methodName = preserveReserved ? 'encodeURI' : 'encodeURIComponent';
    final len = input.length;
    final sb = StringBuffer();
    var iter = 0;
    var lastStepLen = 0;
    void ensureCapacity(int add) {
      if (sb.length + add > _maxStringLength) {
        _throwJsRangeError('$methodName: maximum string length exceeded');
      }
      final nextLen = sb.length + add;
      if (nextLen - lastStepLen >= 64) {
        consumeSteps?.call((nextLen - lastStepLen) >> 6);
        lastStepLen = nextLen;
      }
    }

    for (var i = 0; i < len; i++) {
      if ((iter++ & 0x3F) == 0) consumeSteps?.call(1);
      final cu = input.codeUnitAt(i);
      if (cu < 0x80 &&
          (_isJsUriAlwaysUnescaped(cu) ||
              (preserveReserved && _isJsUriReservedOrHash(cu)))) {
        ensureCapacity(1);
        sb.writeCharCode(cu);
        continue;
      }
      if (cu >= 0xDC00 && cu <= 0xDFFF) {
        _throwJsUriError('URI malformed: lone trailing surrogate');
      }
      int cp;
      if (cu >= 0xD800 && cu <= 0xDBFF) {
        if (i + 1 >= len) {
          _throwJsUriError('URI malformed: lone leading surrogate');
        }
        final next = input.codeUnitAt(i + 1);
        if (next < 0xDC00 || next > 0xDFFF) {
          _throwJsUriError('URI malformed: lone leading surrogate');
        }
        cp = 0x10000 + ((cu - 0xD800) << 10) + (next - 0xDC00);
        i++;
      } else {
        cp = cu;
      }
      if (cp <= 0x7F) {
        ensureCapacity(3);
        _writePercentByte(sb, cp);
      } else if (cp <= 0x7FF) {
        ensureCapacity(6);
        _writePercentByte(sb, 0xC0 | (cp >> 6));
        _writePercentByte(sb, 0x80 | (cp & 0x3F));
      } else if (cp <= 0xFFFF) {
        ensureCapacity(9);
        _writePercentByte(sb, 0xE0 | (cp >> 12));
        _writePercentByte(sb, 0x80 | ((cp >> 6) & 0x3F));
        _writePercentByte(sb, 0x80 | (cp & 0x3F));
      } else {
        ensureCapacity(12);
        _writePercentByte(sb, 0xF0 | (cp >> 18));
        _writePercentByte(sb, 0x80 | ((cp >> 12) & 0x3F));
        _writePercentByte(sb, 0x80 | ((cp >> 6) & 0x3F));
        _writePercentByte(sb, 0x80 | (cp & 0x3F));
      }
    }
    return sb.toString();
  }

  static String _jsDecodeUri(
    String input, {
    required bool preserveReserved,
    void Function(int)? consumeSteps,
  }) {
    consumeSteps?.call(1);
    final methodName = preserveReserved ? 'decodeURI' : 'decodeURIComponent';
    final len = input.length;
    final sb = StringBuffer();
    var lastStepIdx = 0;
    void ensureCapacity(int add) {
      if (sb.length + add > _maxStringLength) {
        _throwJsRangeError('$methodName: maximum string length exceeded');
      }
    }

    for (var i = 0; i < len; i++) {
      if (i - lastStepIdx >= 64) {
        consumeSteps?.call((i - lastStepIdx) >> 6);
        lastStepIdx = i;
      }
      final cu = input.codeUnitAt(i);
      if (cu != 0x25) {
        ensureCapacity(1);
        sb.writeCharCode(cu);
        continue;
      }
      final start = i;
      if (i + 2 >= len) {
        _throwJsUriError('URI malformed');
      }
      final hi = _jsUriHexDigit(input.codeUnitAt(i + 1));
      final lo = _jsUriHexDigit(input.codeUnitAt(i + 2));
      if (hi < 0 || lo < 0) {
        _throwJsUriError('URI malformed');
      }
      final b = (hi << 4) | lo;
      i += 2;
      if ((b & 0x80) == 0) {
        if (preserveReserved && _isJsUriReservedOrHash(b)) {
          ensureCapacity(3);
          sb.write(input.substring(start, start + 3));
        } else {
          ensureCapacity(1);
          sb.writeCharCode(b);
        }
        continue;
      }
      int n;
      int cp;
      int minCp;
      if ((b & 0xE0) == 0xC0) {
        n = 2;
        cp = b & 0x1F;
        minCp = 0x80;
      } else if ((b & 0xF0) == 0xE0) {
        n = 3;
        cp = b & 0x0F;
        minCp = 0x800;
      } else if ((b & 0xF8) == 0xF0) {
        n = 4;
        cp = b & 0x07;
        minCp = 0x10000;
      } else {
        _throwJsUriError('URI malformed');
      }
      if (i + 3 * (n - 1) >= len) {
        _throwJsUriError('URI malformed');
      }
      for (var j = 1; j < n; j++) {
        i++;
        if (input.codeUnitAt(i) != 0x25) {
          _throwJsUriError('URI malformed');
        }
        final cHi = _jsUriHexDigit(input.codeUnitAt(i + 1));
        final cLo = _jsUriHexDigit(input.codeUnitAt(i + 2));
        if (cHi < 0 || cLo < 0) {
          _throwJsUriError('URI malformed');
        }
        final nextByte = (cHi << 4) | cLo;
        if ((nextByte & 0xC0) != 0x80) {
          _throwJsUriError('URI malformed');
        }
        cp = (cp << 6) | (nextByte & 0x3F);
        i += 2;
      }
      if (cp < minCp || cp > 0x10FFFF || (cp >= 0xD800 && cp <= 0xDFFF)) {
        _throwJsUriError('URI malformed');
      }
      ensureCapacity(cp > 0xFFFF ? 2 : 1);
      sb.writeCharCode(cp);
    }
    return sb.toString();
  }

  static double _jsParseFloat(Object? raw) {
    if (raw == null) return double.nan;
    final s = _toJsString(raw).trimLeft();
    if (s.startsWith('Infinity') || s.startsWith('+Infinity')) {
      return double.infinity;
    }
    if (s.startsWith('-Infinity')) {
      return double.negativeInfinity;
    }
    final m = RegExp(r'^[+-]?(?:\d+\.?\d*|\.\d+)(?:[eE][+-]?\d+)?').firstMatch(s);
    if (m == null) return double.nan;
    return double.tryParse(m.group(0)!) ?? double.nan;
  }

  static bool _isTruthy(Object? v) {
    if (v == null) return false;
    if (v is bool) return v;
    if (v is num) return v != 0 && !v.isNaN;
    if (v is BigInt) return v != BigInt.zero;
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

  static ScriptingCallable _requireCallable(Object? v, String methodName) {
    final fn = _asCallable(v);
    if (fn == null) {
      _throwJsTypeError('$methodName callback is not a function');
    }
    return fn;
  }

  static Object? _toPrimitive(
    Object? v, {
    bool preferString = false,
    void Function()? onStep,
  }) {
    if (v == null || v is bool || v is num || v is BigInt || v is String) return v;
    if (v is List) {
      return _joinJsArray(v, ',', onStep: onStep);
    }
    if (v is Map) {
      ScriptingCallable? lookupMethod(String name) {
        final own = _asCallable(v[name]);
        if (own != null) return own;
        if (v.containsKey('__gb_instance_of__')) {
          final clsDef = v['__gb_instance_of__'] as _ScClassDef;
          return clsDef.lookupMethod(name);
        }
        return null;
      }

      final firstMethod = preferString ? 'toString' : 'valueOf';
      final secondMethod = preferString ? 'valueOf' : 'toString';
      for (final name in <String>[firstMethod, secondMethod]) {
        final fn = lookupMethod(name);
        if (fn != null) {
          final res = fn.callSync(const <Object?>[], thisObj: v);
          if (res == null || res is bool || res is num || res is BigInt || res is String) {
            return res;
          }
        }
      }
      if (v['__gb_error__'] == true ||
          (v['name'] is String &&
              v['message'] is String &&
              (v['name'] as String).endsWith('Error'))) {
        final name = v['name']?.toString() ?? 'Error';
        final msg = v['message']?.toString() ?? '';
        return msg.isEmpty ? name : '$name: $msg';
      }
      return '[object Object]';
    }
    return v.toString();
  }

  static num _jsToNumber(Object? v) {
    final prim = (v is List || v is Map) ? _toPrimitive(v) : v;
    if (prim == null) return double.nan;
    if (prim is num) return prim;
    if (prim is BigInt) return prim.toDouble();
    if (prim is bool) return prim ? 1 : 0;
    if (prim is! String) return double.nan;
    final s = prim.trim();
    if (s.isEmpty) return 0;
    if (s == 'Infinity' || s == '+Infinity') return double.infinity;
    if (s == '-Infinity') return double.negativeInfinity;
    if (s.length > 2 && s[0] == '0') {
      final prefix = s[1];
      if (prefix == 'x' || prefix == 'X') {
        final digits = s.substring(2);
        if (!RegExp(r'^[0-9a-fA-F]+$').hasMatch(digits)) return double.nan;
        return int.tryParse(digits, radix: 16) ?? BigInt.parse(digits, radix: 16).toDouble();
      }
      if (prefix == 'b' || prefix == 'B') {
        final digits = s.substring(2);
        if (!RegExp(r'^[01]+$').hasMatch(digits)) return double.nan;
        return int.tryParse(digits, radix: 2) ?? BigInt.parse(digits, radix: 2).toDouble();
      }
      if (prefix == 'o' || prefix == 'O') {
        final digits = s.substring(2);
        if (!RegExp(r'^[0-7]+$').hasMatch(digits)) return double.nan;
        return int.tryParse(digits, radix: 8) ?? BigInt.parse(digits, radix: 8).toDouble();
      }
    }
    if (RegExp(r'^[+-]?(?:\d+\.?\d*|\.\d+)(?:[eE][+-]?\d+)?$').hasMatch(s)) {
      final parsed = num.tryParse(s);
      if (parsed != null) {
        return (parsed == 0 && s.startsWith('-')) ? -0.0 : parsed;
      }
    }
    return double.nan;
  }

  static int _toSafeInt(Object? raw, {int fallback = 0, int? min, int? max}) {
    int clampResult(int v) {
      var out = v;
      if (min != null && out < min) out = min;
      if (max != null && out > max) out = max;
      return out;
    }

    if (raw == null) return clampResult(fallback);
    final n = _jsToNumber(raw);
    if (n.isNaN) return clampResult(fallback);
    if (n.isInfinite) {
      if (n.isNegative) {
        return clampResult(min ?? -0x7FFFFFFF);
      }
      return clampResult(max ?? 0x7FFFFFFF);
    }
    if (n is int) return clampResult(n);
    final trunc = n.truncateToDouble();
    if (trunc >= 9007199254740991.0) {
      return clampResult(max ?? 0x7FFFFFFF);
    }
    if (trunc <= -9007199254740991.0) {
      return clampResult(min ?? -0x7FFFFFFF);
    }
    return clampResult(trunc.toInt());
  }

  static int _toByte(Object? raw) {
    final n = _jsToNumber(raw);
    if (!n.isFinite || n == 0) return 0;
    if (n is int) return n & 0xFF;
    final d = n.truncateToDouble();
    final mod = d.remainder(256.0).toInt();
    return mod & 0xFF;
  }

  /// ECMA-262 `ToUint8Clamp`: NaN/<=0 -> 0, >=255 -> 255, round-half-to-even.
  static int _toUint8Clamp(Object? raw) {
    final n = _jsToNumber(raw);
    if (n.isNaN || n <= 0) return 0;
    if (n >= 255) return 255;
    final d = n.toDouble();
    final f = d.floor();
    final diff = d - f;
    if (diff < 0.5) return f;
    if (diff > 0.5) return f + 1;
    return f.isOdd ? f + 1 : f;
  }

  static int? _toIndexOrNull(Object? raw) {
    if (raw is int) return raw >= 0 ? raw : null;
    if (raw is num) {
      if (!raw.isFinite || raw < 0 || raw != raw.truncateToDouble() || raw > 0xFFFFFFFE) {
        return null;
      }
      return raw.toInt();
    }
    if (raw is String) {
      final parsed = int.tryParse(raw);
      return (parsed != null && parsed >= 0) ? parsed : null;
    }
    return null;
  }

  static int _toUint32(num v) {
    if (v.isNaN || v.isInfinite || v == 0) return 0;
    if (v is int) return v & 0xFFFFFFFF;
    final d = v.truncateToDouble();
    final mod = d.remainder(4294967296.0).toInt();
    return mod & 0xFFFFFFFF;
  }

  static int _toInt32(num v) {
    final u = _toUint32(v);
    return u >= 0x80000000 ? u - 0x100000000 : u;
  }

  static int _toInt8(Object? raw) {
    final v = _toByte(raw);
    return v >= 0x80 ? v - 0x100 : v;
  }

  static int _toUint16(Object? raw) => _toUint32(_jsToNumber(raw)) & 0xFFFF;

  static int _toInt16(Object? raw) {
    final v = _toUint16(raw);
    return v >= 0x8000 ? v - 0x10000 : v;
  }

  static int _coerceTypedArrayInt(_ScTypedArrayKind kind, Object? raw) {
    return switch (kind) {
      _ScTypedArrayKind.int8 => _toInt8(raw),
      _ScTypedArrayKind.int16 => _toInt16(raw),
      _ScTypedArrayKind.uint16 => _toUint16(raw),
      _ScTypedArrayKind.int32 => _toInt32(_jsToNumber(raw)),
      _ScTypedArrayKind.uint32 => _toUint32(_jsToNumber(raw)),
      _ScTypedArrayKind.float32 || _ScTypedArrayKind.float64 => 0,
    };
  }

  static int _resolveBufferLength(Object? raw, String typeName) {
    if (raw == null) return 0;
    final n = _jsToNumber(raw).toDouble();
    if (n.isNaN || n <= 0) return 0;
    if (n.isInfinite || n.truncateToDouble() > _maxBufferLength) {
      _throwJsRangeError('$typeName: maximum buffer length exceeded');
    }
    return n.truncate();
  }

  static int _resolveTypedArrayLength(Object? raw, String typeName) {
    if (raw == null) return 0;
    final n = _jsToNumber(raw).toDouble();
    if (n.isNaN || n <= 0) return 0;
    if (n.isInfinite || n.truncateToDouble() > _maxArrayLength) {
      _throwJsRangeError('$typeName: maximum array length exceeded');
    }
    return n.truncate();
  }

  static num _jsMathFloor(num v) {
    if (!v.isFinite || v == 0) return v;
    if (v is int) return v;
    if (v.abs() >= 9007199254740992.0) return v;
    return v.floor();
  }

  static num _jsMathCeil(num v) {
    if (!v.isFinite || v == 0) return v;
    if (v is int) return v;
    if (v < 0 && v > -1) return -0.0;
    if (v.abs() >= 9007199254740992.0) return v;
    return v.ceil();
  }

  static num _jsMathTrunc(num v) {
    if (!v.isFinite || v == 0) return v;
    if (v is int) return v;
    if (v < 0 && v > -1) return -0.0;
    if (v.abs() >= 9007199254740992.0) return v;
    return v.truncate();
  }

  static num _jsMathRound(num v) {
    if (!v.isFinite || v == 0) return v;
    if (v is int) return v;
    final d = v.toDouble();
    if (d >= -0.5 && d < 0) return -0.0;
    if (d > 0 && d < 0.5) return 0;
    if (d.abs() >= 4503599627370496.0) return d;
    final f = d.floor();
    return (d - f) >= 0.5 ? f + 1 : f;
  }

  static num _jsPow(num base, num exp) {
    if (exp.isNaN) return double.nan;
    if (exp == 0) return 1;
    if (base.isNaN) return double.nan;

    final b = base.toDouble();
    final e = exp.toDouble();
    final isOddIntExp =
        e.isFinite && e == e.truncateToDouble() && e.remainder(2).abs() == 1;

    if (b.isInfinite) {
      if (!b.isNegative) {
        return e > 0 ? double.infinity : 0;
      }
      if (e > 0) {
        return isOddIntExp ? double.negativeInfinity : double.infinity;
      }
      return isOddIntExp ? -0.0 : 0;
    }

    if (b == 0) {
      if (!b.isNegative) {
        return e > 0 ? 0 : double.infinity;
      }
      if (e > 0) {
        return isOddIntExp ? -0.0 : 0;
      }
      return isOddIntExp ? double.negativeInfinity : double.infinity;
    }

    if (e.isInfinite) {
      final absB = b.abs();
      if (absB == 1) return double.nan;
      if (e > 0) {
        return absB > 1 ? double.infinity : 0;
      }
      return absB > 1 ? 0 : double.infinity;
    }

    if (b < 0 && e != e.truncateToDouble()) return double.nan;

    return math.pow(b, e);
  }

  static bool _isJsFunction(Object? v) {
    if (v is ScriptingCallable) return true;
    if (v is Map && (v['__call__'] is ScriptingCallable || v['__gb_class__'] is _ScClassDef)) {
      return true;
    }
    return false;
  }

  static Object? _unwrapJsError(Object err) {
    if (err is _JsThrown) return err.value;
    if (err is ScriptingJsException) return err.value;
    return err.toString();
  }

  static RegExp _coerceToDartRegExp(Object? arg) {
    if (arg is _ScRegExp) return arg.regex;
    if (arg is RegExp) return arg;
    final pattern = arg == null ? '' : _toJsString(arg);
    try {
      return RegExp(pattern);
    } on FormatException catch (e) {
      throw _JsThrown(<String, Object?>{
        '__gb_error__': true,
        'name': 'SyntaxError',
        'message': 'Invalid regular expression: ${e.message}',
      });
    }
  }

  static List<int> _decodeBase64Bytes(String raw, {required bool isUrl}) {
    final encoding = isUrl ? 'base64url' : 'base64';
    var cleaned = raw.replaceAll(RegExp(r'\s+'), '');
    if (cleaned.isEmpty) return const <int>[];
    cleaned = cleaned.replaceAll('-', '+').replaceAll('_', '/');
    if (!RegExp(r'^[A-Za-z0-9+/]*={0,2}$').hasMatch(cleaned)) {
      throw _JsThrown(<String, Object?>{
        '__gb_error__': true,
        'name': 'TypeError',
        'message': 'Invalid $encoding string',
      });
    }
    var body = cleaned;
    while (body.endsWith('=')) {
      body = body.substring(0, body.length - 1);
    }
    if (body.isEmpty || body.length % 4 == 1) {
      throw _JsThrown(<String, Object?>{
        '__gb_error__': true,
        'name': 'TypeError',
        'message': 'Invalid $encoding string',
      });
    }
    final padded = switch (body.length % 4) {
      2 => '$body==',
      3 => '$body=',
      _ => body,
    };
    try {
      return base64Decode(padded);
    } on FormatException catch (e) {
      throw _JsThrown(<String, Object?>{
        '__gb_error__': true,
        'name': 'TypeError',
        'message': 'Invalid $encoding string: ${e.message}',
      });
    }
  }

  static String _regExpEscape(
    List<Object?> args, {
    void Function(int)? consumeSteps,
  }) {
    if (args.isEmpty || args.first is! String) {
      _throwJsTypeError('RegExp.escape requires a string argument');
    }
    consumeSteps?.call(1);
    final s = args.first as String;
    if (s.isEmpty) return '';
    if (s.length > _maxStringLength) {
      _throwJsRangeError('RegExp.escape: maximum string length exceeded');
    }
    const syntaxAndSolidus = r'^$\.*+?()[]{}|/';
    const otherPunctuators = ',-=<>#&!%:;@~\'`"';
    final sb = StringBuffer();
    var iter = 0;
    var lastStepLen = 0;
    void ensureCapacity(int add) {
      if (sb.length + add > _maxStringLength) {
        _throwJsRangeError('RegExp.escape: maximum string length exceeded');
      }
      final nextLen = sb.length + add;
      if (nextLen - lastStepLen >= 64) {
        consumeSteps?.call((nextLen - lastStepLen) >> 6);
        lastStepLen = nextLen;
      }
    }

    for (var i = 0; i < s.length; i++) {
      if ((iter++ & 0x3F) == 0) consumeSteps?.call(1);
      final cu = s.codeUnitAt(i);
      if (cu >= 0xD800 && cu <= 0xDBFF && i + 1 < s.length) {
        final next = s.codeUnitAt(i + 1);
        if (next >= 0xDC00 && next <= 0xDFFF) {
          ensureCapacity(2);
          sb.writeCharCode(cu);
          sb.writeCharCode(next);
          i++;
          continue;
        }
      }
      if (sb.isEmpty &&
          ((cu >= 0x30 && cu <= 0x39) ||
              (cu >= 0x41 && cu <= 0x5A) ||
              (cu >= 0x61 && cu <= 0x7A))) {
        ensureCapacity(4);
        sb.write('\\x${cu.toRadixString(16).padLeft(2, '0')}');
        continue;
      }
      final ch = s[i];
      if (syntaxAndSolidus.contains(ch)) {
        ensureCapacity(2);
        sb.write('\\$ch');
        continue;
      }
      switch (cu) {
        case 0x09:
          ensureCapacity(2);
          sb.write(r'\t');
          continue;
        case 0x0A:
          ensureCapacity(2);
          sb.write(r'\n');
          continue;
        case 0x0B:
          ensureCapacity(2);
          sb.write(r'\v');
          continue;
        case 0x0C:
          ensureCapacity(2);
          sb.write(r'\f');
          continue;
        case 0x0D:
          ensureCapacity(2);
          sb.write(r'\r');
          continue;
      }
      final isSpaceOrLineSep = cu == 0x20 ||
          cu == 0xA0 ||
          cu == 0x1680 ||
          (cu >= 0x2000 && cu <= 0x200A) ||
          cu == 0x2028 ||
          cu == 0x2029 ||
          cu == 0x202F ||
          cu == 0x205F ||
          cu == 0x3000 ||
          cu == 0xFEFF;
      final isLoneSurrogate = cu >= 0xD800 && cu <= 0xDFFF;
      if (otherPunctuators.contains(ch) || isSpaceOrLineSep || isLoneSurrogate) {
        if (cu <= 0xFF) {
          ensureCapacity(4);
          sb.write('\\x${cu.toRadixString(16).padLeft(2, '0')}');
        } else {
          ensureCapacity(6);
          sb.write('\\u${cu.toRadixString(16).padLeft(4, '0')}');
        }
        continue;
      }
      ensureCapacity(1);
      sb.writeCharCode(cu);
    }
    return sb.toString();
  }

  static _ScRegExp _createScRegExp(List<Object?> args, {required bool isConstructor}) {
    final patternArg = args.isNotEmpty ? args[0] : null;
    final hasFlagsArg = args.length > 1 && args[1] != null;
    if (!isConstructor && patternArg is _ScRegExp && !hasFlagsArg) {
      return patternArg;
    }
    final String pattern;
    final String flags;
    if (patternArg is _ScRegExp) {
      pattern = patternArg.source;
      flags = hasFlagsArg ? _toJsString(args[1]) : patternArg.flags;
    } else if (patternArg is RegExp) {
      pattern = patternArg.pattern;
      if (hasFlagsArg) {
        flags = _toJsString(args[1]);
      } else {
        final sb = StringBuffer();
        if (!patternArg.isCaseSensitive) sb.write('i');
        if (patternArg.isMultiLine) sb.write('m');
        if (patternArg.isDotAll) sb.write('s');
        if (patternArg.isUnicode) sb.write('u');
        flags = sb.toString();
      }
    } else {
      pattern = patternArg == null ? '' : _toJsString(patternArg);
      flags = hasFlagsArg ? _toJsString(args[1]) : '';
    }
    const validFlags = 'dgimsuvy';
    final seen = <int>{};
    for (var i = 0; i < flags.length; i++) {
      final ch = flags[i];
      if (!validFlags.contains(ch) || !seen.add(flags.codeUnitAt(i))) {
        throw _JsThrown(<String, Object?>{
          '__gb_error__': true,
          'name': 'SyntaxError',
          'message': 'Invalid flags supplied to RegExp constructor \'$flags\'',
        });
      }
    }
    if (seen.contains(0x75) && seen.contains(0x76)) {
      throw _JsThrown(<String, Object?>{
        '__gb_error__': true,
        'name': 'SyntaxError',
        'message': 'Invalid flags supplied to RegExp constructor \'$flags\'',
      });
    }
    final normalizedFlags = StringBuffer();
    for (var i = 0; i < validFlags.length; i++) {
      if (seen.contains(validFlags.codeUnitAt(i))) {
        normalizedFlags.write(validFlags[i]);
      }
    }
    final normalizedPattern = pattern.isEmpty ? '(?:)' : pattern;
    try {
      return _ScRegExp(normalizedPattern, normalizedFlags.toString());
    } on FormatException catch (e) {
      throw _JsThrown(<String, Object?>{
        '__gb_error__': true,
        'name': 'SyntaxError',
        'message': 'Invalid regular expression: ${e.message}',
      });
    }
  }

  static final Object _jsonOmitSentinel = Object();

  void _validateJsonParseInput(String rawText, {required int maxDepth}) {
    _consumeSteps(1);
    var inString = false;
    var escaped = false;
    var depth = 0;
    final len = rawText.length;
    for (var i = 0; i < len; i++) {
      if ((i & 0x3F) == 0) _consumeSteps(1);
      final cu = rawText.codeUnitAt(i);
      if (inString) {
        if (escaped) {
          escaped = false;
        } else if (cu == 0x5C /* \ */) {
          escaped = true;
        } else if (cu == 0x22 /* " */) {
          inString = false;
        }
        continue;
      }
      if (cu == 0x22 /* " */) {
        inString = true;
      } else if (cu == 0x5B /* [ */ || cu == 0x7B /* { */) {
        depth++;
        if (depth > maxDepth) {
          _throwJsRangeError('JSON.parse: maximum nesting depth exceeded');
        }
      } else if (cu == 0x5D /* ] */ || cu == 0x7D /* } */) {
        if (depth > 0) depth--;
      }
    }
  }

  static Object? _reviveJson(
    Object holder,
    String name,
    ScriptingCallable reviver, {
    int depth = 0,
    _TraversalBudget? budget,
    void Function()? onStep,
    Set<Object>? activeAncestors,
  }) {
    if (depth > _maxJsonDepth) {
      _throwJsRangeError('JSON.parse: maximum reviver depth exceeded');
    }
    final b = budget ??
        _TraversalBudget(
          maxNodes: _maxTraversalNodes,
          onStep: onStep,
        );
    b.visitNode('JSON.parse');
    final Object? val;
    if (holder is Map) {
      val = holder[name];
    } else if (holder is List) {
      final idx = int.tryParse(name);
      val = (idx != null && idx >= 0 && idx < holder.length) ? holder[idx] : null;
    } else {
      val = null;
    }
    final ancestors = activeAncestors ?? Set<Object>.identity();
    if (val is List) {
      if (ancestors.add(val)) {
        try {
          for (var i = 0; i < val.length; i++) {
            final newEl = _reviveJson(
              val,
              '$i',
              reviver,
              depth: depth + 1,
              budget: b,
              activeAncestors: ancestors,
            );
            if (i < val.length) {
              val[i] = newEl;
            }
          }
        } finally {
          ancestors.remove(val);
        }
      }
    } else if (val is Map) {
      if (ancestors.add(val)) {
        try {
          final keys = val.keys.map((k) => k.toString()).toList();
          for (final k in keys) {
            final oldVal = val[k];
            final newEl = _reviveJson(
              val,
              k,
              reviver,
              depth: depth + 1,
              budget: b,
              activeAncestors: ancestors,
            );
            if (newEl == null) {
              if (oldVal != null) val.remove(k);
            } else {
              val[k] = newEl;
            }
          }
        } finally {
          ancestors.remove(val);
        }
      }
    }
    return reviver.callSync([name, val], thisObj: holder);
  }

  static void _addJsonEscapedStringBudget(
    _TraversalBudget b,
    String s, {
    int extra = 0,
    String context = 'JSON.stringify',
  }) {
    b.addOutputLength(2 + extra, context);
    final maxOut = b.maxOutputLength;
    var acc = 0;
    for (var i = 0; i < s.length; i++) {
      if ((i & 0x3F) == 0) {
        b.onStep?.call();
      }
      final cu = s.codeUnitAt(i);
      if (cu < 0x20) {
        if (cu == 0x08 || cu == 0x09 || cu == 0x0A || cu == 0x0C || cu == 0x0D) {
          acc += 2;
        } else {
          acc += 6;
        }
      } else if (cu == 0x22 || cu == 0x5C) {
        acc += 2;
      } else {
        acc += 1;
      }
      if (maxOut != null && b.outputLength + acc > maxOut) {
        b.addOutputLength(acc, context);
      }
    }
    b.addOutputLength(acc, context);
  }

  static Never _throwJsTypeError(String message) {
    throw _JsThrown(<String, Object?>{
      '__gb_error__': true,
      'name': 'TypeError',
      'message': message,
    });
  }

  static int _hexDigitValue(int codeUnit) {
    if (codeUnit >= 0x30 && codeUnit <= 0x39) return codeUnit - 0x30;
    if (codeUnit >= 0x41 && codeUnit <= 0x46) return codeUnit - 0x41 + 10;
    if (codeUnit >= 0x61 && codeUnit <= 0x66) return codeUnit - 0x61 + 10;
    return -1;
  }

  static String _decodeQueryComponentLenient(String input) {
    if (input.isEmpty) return '';
    try {
      return Uri.decodeQueryComponent(input);
    } on ArgumentError {
      // Fall through to lenient percent-decoding below.
    } on FormatException {
      // Fall through to lenient percent-decoding below.
    }
    final sb = StringBuffer();
    final byteBuf = <int>[];
    void flushBytes() {
      if (byteBuf.isEmpty) return;
      sb.write(utf8.decode(byteBuf, allowMalformed: true));
      byteBuf.clear();
    }

    var i = 0;
    while (i < input.length) {
      final cu = input.codeUnitAt(i);
      if (cu == 0x25 /* % */ && i + 2 < input.length) {
        final hi = _hexDigitValue(input.codeUnitAt(i + 1));
        final lo = _hexDigitValue(input.codeUnitAt(i + 2));
        if (hi >= 0 && lo >= 0) {
          byteBuf.add((hi << 4) | lo);
          i += 3;
          continue;
        }
      }
      flushBytes();
      if (cu == 0x2B /* + */) {
        sb.write(' ');
      } else {
        sb.writeCharCode(cu);
      }
      i++;
    }
    flushBytes();
    return sb.toString();
  }

  static Map<String, Object?> _parseQueryStringLenient(String clean) {
    final result = <String, Object?>{};
    if (clean.isEmpty) return result;
    for (final seg in clean.split('&')) {
      if (seg.isEmpty) continue;
      final eq = seg.indexOf('=');
      if (eq < 0) {
        result[_decodeQueryComponentLenient(seg)] = '';
      } else {
        result[_decodeQueryComponentLenient(seg.substring(0, eq))] =
            _decodeQueryComponentLenient(seg.substring(eq + 1));
      }
    }
    return result;
  }

  static List<RegExpMatch> _collectStickyMatches(
    _ScRegExp re,
    String s, {
    int startIndex = 0,
    int? maxMatches,
    void Function()? onStep,
    String methodName = 'String.prototype.match',
  }) {
    final matches = <RegExpMatch>[];
    final unicode = re.unicode || re.unicodeSets;
    var pos = startIndex;
    while (pos <= s.length) {
      onStep?.call();
      final m = re.regex.matchAsPrefix(s, pos) as RegExpMatch?;
      if (m == null) break;
      if (maxMatches != null && matches.length >= maxMatches) {
        _throwJsRangeError('$methodName: maximum array length exceeded');
      }
      matches.add(m);
      if (m.end == m.start) {
        pos = _advanceRegExpIndex(s, pos, unicode);
      } else {
        pos = m.end;
      }
    }
    return matches;
  }

  static String _applyRegExpMatchesReplacement(
    String s,
    List<RegExpMatch> matches,
    String Function(Match, int) evalRep, {
    void Function()? onStep,
    String methodName = 'String.prototype.replace',
  }) {
    if (matches.isEmpty) return s;
    final sb = StringBuffer();
    var nextSourcePos = 0;
    for (final m in matches) {
      onStep?.call();
      if (m.start >= nextSourcePos) {
        final unchangedLen = m.start - nextSourcePos;
        if (sb.length + unchangedLen > _maxStringLength) {
          _throwJsRangeError('$methodName: maximum string length exceeded');
        }
        if (unchangedLen > 0) {
          sb.write(s.substring(nextSourcePos, m.start));
        }
        final remaining = _maxStringLength - sb.length;
        final replacement = evalRep(m, remaining);
        if (sb.length + replacement.length > _maxStringLength) {
          _throwJsRangeError('$methodName: maximum string length exceeded');
        }
        sb.write(replacement);
        nextSourcePos = m.end;
      }
    }
    final tailLen = s.length - nextSourcePos;
    if (sb.length + tailLen > _maxStringLength) {
      _throwJsRangeError('$methodName: maximum string length exceeded');
    }
    if (tailLen > 0) {
      sb.write(s.substring(nextSourcePos));
    }
    return sb.toString();
  }

  static int _advanceRegExpIndex(String s, int index, bool unicode) {
    if (!unicode || index + 1 >= s.length) return index + 1;
    final first = s.codeUnitAt(index);
    if (first >= 0xD800 && first <= 0xDBFF) {
      final second = s.codeUnitAt(index + 1);
      if (second >= 0xDC00 && second <= 0xDFFF) {
        return index + 2;
      }
    }
    return index + 1;
  }

  static ScriptingCallable? _lookupToJsonCallable(Map<dynamic, dynamic> map) {
    final own = _asCallable(map['toJSON']);
    if (own != null) return own;
    final clsDef = map['__gb_instance_of__'];
    if (clsDef is _ScClassDef) {
      return clsDef.lookupMethod('toJSON');
    }
    return null;
  }

  static Object? _prepareJsonValue(
    Object holder,
    String key,
    Object? rawVal, {
    ScriptingCallable? replacerFn,
    List<String>? whitelist,
    int depth = 0,
    Set<Object>? activeAncestors,
    _TraversalBudget? budget,
    void Function()? onStep,
    int indentStep = 0,
  }) {
    final b = budget ??
        _TraversalBudget(
          maxNodes: _maxTraversalNodes,
          maxOutputLength: _maxStringLength,
          onStep: onStep,
        );
    b.visitNode('JSON.stringify');
    if (depth > 64) return null;
    var val = rawVal;
    if (val is Map) {
      final toJsonFn = _lookupToJsonCallable(val);
      if (toJsonFn != null) {
        final converted = toJsonFn.callSync([key], thisObj: val);
        if (!identical(converted, val)) {
          val = converted;
        }
      }
    }
    if (replacerFn != null) {
      final before = val;
      val = replacerFn.callSync([key, val], thisObj: holder);
      if (val == null && before != null) {
        return _jsonOmitSentinel;
      }
    }
    if (_isJsFunction(val)) return _jsonOmitSentinel;
    if (val is String) {
      _addJsonEscapedStringBudget(b, val);
      return val;
    }
    if (val == null || val is bool) {
      b.addOutputLength(5, 'JSON.stringify');
      return val;
    }
    if (val is num) {
      b.addOutputLength(8, 'JSON.stringify');
      if (val is double && (val.isNaN || val.isInfinite)) return null;
      return val;
    }
    if (val is _ScRegExp || val is RegExp) {
      b.addOutputLength(2, 'JSON.stringify');
      return <String, Object?>{};
    }
    final ancestors = activeAncestors ?? Set<Object>.identity();
    if (val is List) {
      if (!ancestors.add(val)) {
        _throwJsTypeError('Converting circular structure to JSON');
      }
      b.addOutputLength(2, 'JSON.stringify');
      try {
        final out = <Object?>[];
        final perItemOverhead = indentStep > 0 ? 2 + indentStep * (depth + 1) : 1;
        for (var i = 0; i < val.length; i++) {
          b.addOutputLength(perItemOverhead, 'JSON.stringify');
          final el = _prepareJsonValue(
            val,
            '$i',
            val[i],
            replacerFn: replacerFn,
            whitelist: whitelist,
            depth: depth + 1,
            activeAncestors: ancestors,
            budget: b,
            indentStep: indentStep,
          );
          out.add(identical(el, _jsonOmitSentinel) ? null : el);
        }
        return out;
      } finally {
        ancestors.remove(val);
      }
    }
    if (val is Map) {
      final mapVal = val;
      if (!ancestors.add(mapVal)) {
        _throwJsTypeError('Converting circular structure to JSON');
      }
      b.addOutputLength(2, 'JSON.stringify');
      try {
        final out = <String, Object?>{};
        final Iterable<String> keys = whitelist != null
            ? whitelist.where((k) => mapVal.containsKey(k) && !k.startsWith('__gb_'))
            : mapVal.keys.map((k) => k.toString()).where((k) => !k.startsWith('__gb_'));
        final indentOverhead = indentStep > 0 ? 2 + indentStep * (depth + 1) : 1;
        for (final k in keys) {
          _addJsonEscapedStringBudget(b, k, extra: 1 + indentOverhead);
          final propVal = mapVal[k];
          final prepared = _prepareJsonValue(
            mapVal,
            k,
            propVal,
            replacerFn: replacerFn,
            whitelist: whitelist,
            depth: depth + 1,
            activeAncestors: ancestors,
            budget: b,
            indentStep: indentStep,
          );
          if (!identical(prepared, _jsonOmitSentinel)) {
            out[k] = prepared;
          }
        }
        return out;
      } finally {
        ancestors.remove(mapVal);
      }
    }
    final str = _safeFallbackToString(val);
    _addJsonEscapedStringBudget(b, str);
    return str;
  }

  static String _toJsString(
    Object? v, {
    void Function()? onStep,
    _TraversalBudget? budget,
  }) {
    if (v == null) return '';
    if (v is String) return v;
    if (v is double && v == v.roundToDouble() && v.isFinite) {
      if (v.abs() <= 9007199254740991) return v.toInt().toString();
      final s = v.toString();
      return s.endsWith('.0') ? s.substring(0, s.length - 2) : s;
    }
    if (v is List) {
      return _joinJsArray(v, ',', budget: budget, onStep: onStep);
    }
    if (v is Map) {
      final customToString = _asCallable(v['toString']);
      if (customToString != null) {
        final res = customToString.callSync(const <Object?>[], thisObj: v);
        if (res == null) return '';
        if (res is String) return res;
        if (res is num || res is BigInt || res is bool) {
          return _toJsString(res, onStep: onStep, budget: budget);
        }
        return '[object Object]';
      }
      if (v.containsKey('__gb_instance_of__')) {
        final clsDef = v['__gb_instance_of__'] as _ScClassDef;
        final method = clsDef.lookupMethod('toString');
        if (method != null) {
          final res = method.callSync(const <Object?>[], thisObj: v);
          if (res == null) return '';
          if (res is String) return res;
          if (res is num || res is BigInt || res is bool) {
            return _toJsString(res, onStep: onStep, budget: budget);
          }
          return '[object Object]';
        }
      }
      if (v['__gb_error__'] == true ||
          (v['name'] is String &&
              v['message'] is String &&
              (v['name'] as String).endsWith('Error'))) {
        final name = v['name']?.toString() ?? 'Error';
        final msg = v['message']?.toString() ?? '';
        return msg.isEmpty ? name : '$name: $msg';
      }
      return '[object Object]';
    }
    return v.toString();
  }

  static String _joinJsArray(
    List<Object?> list,
    String sep, {
    Set<Object>? active,
    _TraversalBudget? budget,
    void Function()? onStep,
  }) {
    final seen = active ?? Set<Object>.identity();
    if (!seen.add(list)) return '';
    final b = budget ??
        _TraversalBudget(
          maxNodes: _maxTraversalNodes,
          maxOutputLength: _maxStringLength,
          onStep: onStep,
        );
    b.visitNode('Array.prototype.join');
    try {
      final sb = StringBuffer();
      for (var i = 0; i < list.length; i++) {
        b.visitNode('Array.prototype.join');
        if (i > 0 && sep.isNotEmpty) {
          b.addOutputLength(sep.length, 'Array.prototype.join');
          sb.write(sep);
        }
        final el = list[i];
        if (el == null) continue;
        if (el is List) {
          sb.write(_joinJsArray(el, ',', active: seen, budget: b));
        } else {
          final part = _toJsString(el, onStep: b.onStep, budget: b);
          b.addOutputLength(part.length, 'Array.prototype.join');
          sb.write(part);
        }
      }
      return sb.toString();
    } finally {
      seen.remove(list);
    }
  }

  static bool _isWellFormedUtf16(String s) {
    final len = s.length;
    for (var i = 0; i < len; i++) {
      final cu = s.codeUnitAt(i);
      if (cu >= 0xD800 && cu <= 0xDBFF) {
        if (i + 1 < len) {
          final next = s.codeUnitAt(i + 1);
          if (next >= 0xDC00 && next <= 0xDFFF) {
            i++;
            continue;
          }
        }
        return false;
      }
      if (cu >= 0xDC00 && cu <= 0xDFFF) {
        return false;
      }
    }
    return true;
  }

  static String _toWellFormedUtf16(String s) {
    if (_isWellFormedUtf16(s)) return s;
    final len = s.length;
    final sb = StringBuffer();
    for (var i = 0; i < len; i++) {
      final cu = s.codeUnitAt(i);
      if (cu >= 0xD800 && cu <= 0xDBFF) {
        if (i + 1 < len) {
          final next = s.codeUnitAt(i + 1);
          if (next >= 0xDC00 && next <= 0xDFFF) {
            sb.writeCharCode(cu);
            sb.writeCharCode(next);
            i++;
            continue;
          }
        }
        sb.writeCharCode(0xFFFD);
      } else if (cu >= 0xDC00 && cu <= 0xDFFF) {
        sb.writeCharCode(0xFFFD);
      } else {
        sb.writeCharCode(cu);
      }
    }
    return sb.toString();
  }

  static bool _strictEq(Object? a, Object? b) {
    if (a is num && b is num) return a == b;
    if (identical(a, b)) return true;
    return a == b;
  }

  static bool _sameValueZero(Object? a, Object? b) {
    if (a is num && b is num) {
      if (a.isNaN && b.isNaN) return true;
      return a == b;
    }
    return _strictEq(a, b);
  }

  static Object? _normalizeMapKey(Object? key) {
    if (key is double) {
      if (key.isNaN) return _mapNaNSentinel;
      if (key == 0) return 0;
    }
    return key;
  }

  static Object? _denormalizeMapKey(Object? key) {
    return identical(key, _mapNaNSentinel) ? double.nan : key;
  }

  static int _compareResultToSign(num v) {
    if (v.isNaN || v == 0) return 0;
    return v < 0 ? -1 : 1;
  }

  static void _stableSortJsList(
    List<Object?> target,
    ScriptingCallable? cmp, {
    bool numericDefault = false,
  }) {
    final len = target.length;
    if (len <= 1) return;

    int compare(Object? x, Object? y) {
      if (x == null && y == null) return 0;
      if (x == null) return 1;
      if (y == null) return -1;
      if (cmp != null) {
        return _compareResultToSign(_jsToNumber(cmp.callSync([x, y])));
      }
      if (numericDefault) {
        final nx = _jsToNumber(x).toDouble();
        final ny = _jsToNumber(y).toDouble();
        if (nx.isNaN && ny.isNaN) return 0;
        if (nx.isNaN) return 1;
        if (ny.isNaN) return -1;
        if (nx < ny) return -1;
        if (nx > ny) return 1;
        if (nx == 0 && ny == 0) {
          if (nx.isNegative && !ny.isNegative) return -1;
          if (!nx.isNegative && ny.isNegative) return 1;
        }
        return 0;
      }
      return _toJsString(x).compareTo(_toJsString(y));
    }

    final work = List<Object?>.from(target);
    final scratch = List<Object?>.filled(len, null);

    void mergeSort(int start, int end) {
      final count = end - start;
      if (count <= 1) return;
      final mid = start + (count >> 1);
      mergeSort(start, mid);
      mergeSort(mid, end);

      var i = start;
      var j = mid;
      var k = start;
      while (i < mid && j < end) {
        if (compare(work[i], work[j]) <= 0) {
          scratch[k++] = work[i++];
        } else {
          scratch[k++] = work[j++];
        }
      }
      while (i < mid) {
        scratch[k++] = work[i++];
      }
      while (j < end) {
        scratch[k++] = work[j++];
      }
      for (var idx = start; idx < end; idx++) {
        work[idx] = scratch[idx];
      }
    }

    mergeSort(0, len);
    if (target is _ScTypedArray) {
      for (var i = 0; i < len; i++) {
        target[i] = work[i];
      }
    } else {
      target
        ..clear()
        ..addAll(work);
    }
  }

  static int _clampJsStringIndex(num raw, int len) {
    if (raw.isNaN || raw <= 0) return 0;
    if (raw.isInfinite || raw >= len) return len;
    return raw.truncate();
  }

  String _jsPadString(String s, List<Object?> a, {required bool start}) {
    _tickStep();
    if (a.isEmpty || a[0] == null) return s;
    final rawLen = _jsToNumber(a[0]).toDouble();
    if (rawLen.isNaN || rawLen <= s.length) return s;
    final trunc = rawLen.isInfinite ? double.infinity : rawLen.truncateToDouble();
    if (trunc <= s.length) return s;
    final pad = (a.length > 1 && a[1] != null) ? _toJsString(a[1], onStep: _tickStep) : ' ';
    if (pad.isEmpty) return s;
    final methodName = start ? 'String.prototype.padStart' : 'String.prototype.padEnd';
    if (trunc.isInfinite || trunc > _maxStringLength) {
      _throwJsRangeError('$methodName: maximum string length exceeded');
    }
    final targetLen = trunc.toInt();
    final fillLen = targetLen - s.length;
    _consumeSteps(1 + (targetLen >> 6));
    final fullRepeats = fillLen ~/ pad.length;
    final remainder = fillLen % pad.length;
    final sb = StringBuffer();
    if (!start) sb.write(s);
    if (fullRepeats > 0) {
      if (fullRepeats == 1) {
        sb.write(pad);
      } else if (pad.length <= 64) {
        sb.write(pad * fullRepeats);
      } else {
        for (var i = 0; i < fullRepeats; i++) {
          sb.write(pad);
        }
      }
    }
    if (remainder > 0) {
      sb.write(pad.substring(0, remainder));
    }
    if (start) sb.write(s);
    return sb.toString();
  }

  static bool _looseEq(Object? a, Object? b) {
    if (a == null && b == null) return true;
    if (a is num && b is num) return a == b;
    if (a is BigInt && b is BigInt) return a == b;
    if (a is BigInt && b is num) return _compareBigIntAndNum(a, b) == 0;
    if (a is num && b is BigInt) return _compareBigIntAndNum(b, a) == 0;
    if (a is BigInt && b is String) {
      try {
        return a == _parseJsBigIntString(b);
      } catch (_) {
        return false;
      }
    }
    if (a is String && b is BigInt) {
      try {
        return _parseJsBigIntString(a) == b;
      } catch (_) {
        return false;
      }
    }
    if (a is String && b is num) return num.tryParse(a) == b;
    if (a is num && b is String) return a == num.tryParse(b);
    return a == b;
  }

  static Object? _toJsonSafe(
    Object? v, {
    String key = '',
    int depth = 0,
    Set<Object>? activeAncestors,
    _TraversalBudget? budget,
    void Function()? onStep,
    int indentStep = 0,
  }) {
    final b = budget ??
        _TraversalBudget(
          maxNodes: _maxTraversalNodes,
          maxOutputLength: _maxStringLength,
          onStep: onStep,
        );
    b.visitNode('JSON.stringify');
    if (depth > 64) return null;
    if (v is Map) {
      final toJsonFn = _lookupToJsonCallable(v);
      if (toJsonFn != null) {
        final converted = toJsonFn.callSync([key], thisObj: v);
        if (!identical(converted, v)) {
          v = converted;
        }
      }
    }
    if (_isJsFunction(v)) return _jsonOmitSentinel;
    if (v is String) {
      _addJsonEscapedStringBudget(b, v);
      return v;
    }
    if (v == null || v is bool) {
      b.addOutputLength(5, 'JSON.stringify');
      return v;
    }
    if (v is num) {
      b.addOutputLength(8, 'JSON.stringify');
      if (v is double && (v.isNaN || v.isInfinite)) return null;
      return v;
    }
    if (v is BigInt) {
      _throwJsTypeError('Do not know how to serialize a BigInt');
    }
    if (v is _ScRegExp || v is RegExp) {
      b.addOutputLength(2, 'JSON.stringify');
      return <String, Object?>{};
    }
    final ancestors = activeAncestors ?? Set<Object>.identity();
    if (v is List) {
      if (!ancestors.add(v)) {
        _throwJsTypeError('Converting circular structure to JSON');
      }
      b.addOutputLength(2, 'JSON.stringify');
      try {
        final out = <Object?>[];
        final perItemOverhead = indentStep > 0 ? 2 + indentStep * (depth + 1) : 1;
        for (var i = 0; i < v.length; i++) {
          b.addOutputLength(perItemOverhead, 'JSON.stringify');
          final el = _toJsonSafe(
            v[i],
            key: '$i',
            depth: depth + 1,
            activeAncestors: ancestors,
            budget: b,
            indentStep: indentStep,
          );
          out.add(identical(el, _jsonOmitSentinel) ? null : el);
        }
        return out;
      } finally {
        ancestors.remove(v);
      }
    }
    if (v is Map) {
      if (!ancestors.add(v)) {
        _throwJsTypeError('Converting circular structure to JSON');
      }
      b.addOutputLength(2, 'JSON.stringify');
      try {
        final out = <String, Object?>{};
        final indentOverhead = indentStep > 0 ? 2 + indentStep * (depth + 1) : 1;
        for (final e in v.entries) {
          final propKey = e.key.toString();
          if (propKey.startsWith('__gb_')) continue;
          _addJsonEscapedStringBudget(b, propKey, extra: 1 + indentOverhead);
          final prepared = _toJsonSafe(
            e.value,
            key: propKey,
            depth: depth + 1,
            activeAncestors: ancestors,
            budget: b,
            indentStep: indentStep,
          );
          if (!identical(prepared, _jsonOmitSentinel)) {
            out[propKey] = prepared;
          }
        }
        return out;
      } finally {
        ancestors.remove(v);
      }
    }
    final str = _safeFallbackToString(v);
    _addJsonEscapedStringBudget(b, str);
    return str;
  }

  static String _safeFallbackToString(Object? v) {
    if (v == null) return 'undefined';
    if (v is String) return v;
    if (v is num || v is BigInt || v is bool) return v.toString();
    if (v is List) return '[Array(${v.length})]';
    if (v is Map) {
      if (v['__gb_error__'] == true ||
          (v['name'] is String &&
              v['message'] is String &&
              (v['name'] as String).endsWith('Error'))) {
        final name = v['name']?.toString() ?? 'Error';
        final msg = v['message']?.toString() ?? '';
        return msg.isEmpty ? name : '$name: $msg';
      }
      return '[Object]';
    }
    return v.toString();
  }

  static String _formatJsValue(Object? v, {void Function()? onStep}) {
    if (v == null) return 'undefined';
    if (v is String) return v;
    if (v is num || v is BigInt || v is bool) return v.toString();
    try {
      final safe = _toJsonSafe(v, onStep: onStep);
      if (identical(safe, _jsonOmitSentinel)) return _safeFallbackToString(v);
      return jsonEncode(safe);
    } on _ScriptingResourceLimitError {
      rethrow;
    } catch (_) {
      return _safeFallbackToString(v);
    }
  }

  static double _jsMathAcosh(double x) {
    if (x.isNaN || x < 1.0) return double.nan;
    if (x == 1.0) return 0.0;
    if (x.isInfinite) return double.infinity;
    if (x >= 1e150) return math.log(x) + math.ln2;
    final d = x - 1.0;
    return _jsMathLog1p(d + math.sqrt(d * (x + 1.0)));
  }

  static double _jsMathExpm1(double x) {
    if (x.isNaN || x == 0.0) return x;
    if (x == double.negativeInfinity) return -1.0;
    if (x == double.infinity) return double.infinity;
    final absX = x.abs();
    if (absX < 1e-5) {
      final x2 = x * x;
      return x + 0.5 * x2 + (x2 * x) / 6.0 + (x2 * x2) / 24.0;
    }
    if (absX < 0.5) {
      final u = math.exp(x);
      return (u - 1.0) * (x / math.log(u));
    }
    return math.exp(x) - 1.0;
  }

  static double _jsMathLog1p(double x) {
    if (x.isNaN || x < -1.0) return double.nan;
    if (x == 0.0) return x;
    if (x == -1.0) return double.negativeInfinity;
    if (x.isInfinite) return double.infinity;
    final u = 1.0 + x;
    if (u == 1.0) return x;
    if (x.abs() < 1e-5) {
      final x2 = x * x;
      return x - 0.5 * x2 + (x2 * x) / 3.0 - (x2 * x2) / 4.0;
    }
    if (x.abs() >= 1.0) return math.log(u);
    return math.log(u) * (x / (u - 1.0));
  }

  static double _jsMathAtanh(double x) {
    if (x.isNaN || x.abs() > 1.0) return double.nan;
    if (x == 0.0) return x;
    if (x == 1.0) return double.infinity;
    if (x == -1.0) return double.negativeInfinity;
    final absX = x.abs();
    final mag = 0.5 * _jsMathLog1p((2.0 * absX) / (1.0 - absX));
    return x.isNegative ? -mag : mag;
  }

  @override
  void dispose() {
    _disposed = true;
    _microtaskTurnResetTimer?.cancel();
    _microtaskTurnResetTimer = null;
    _pendingMicrotasks = 0;
    _microtasksThisTurn = 0;
    _microtaskCircuitLoggedThisTurn = false;
    final obs = _viewportObserver;
    _viewportObserver = null;
    if (obs != null) {
      try {
        WidgetsBinding.instance.removeObserver(obs);
      } catch (_) {}
    }
    _keyboardVisibleSubscribers.clear();
    _windowDimensionSubscribers.clear();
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
    _mountedPathsLastRender.clear();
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

Future<Object?> _awaitStreamJsValue(Object? v) async {
  if (v is ScriptingPromise) return await v.future;
  if (v is Future) return await v;
  return v;
}

class _StreamQueueEntry {
  _StreamQueueEntry({
    required this.value,
    required this.size,
    required this.bytes,
  });

  final Object? value;
  final double size;
  final int bytes;
}

class _ScReadableStreamReader {
  _ScReadableStreamReader(this.stream) {
    closedPromise = ScriptingPromise(closedCompleter.future);
    if (stream.state == 'closed') {
      closedCompleter.complete(null);
    } else if (stream.state == 'errored') {
      closedCompleter.completeError(
        ScriptingEngine._wrapStreamError(stream.storedError),
      );
    }
    jsObject = <String, Object?>{
      '__gb_stream_reader__': 'ReadableStreamDefaultReader',
      '__gb_getters__': <String, ScriptingCallable>{
        'closed': ScriptingHostFunction.sync((_) => closedPromise),
      },
      'read': ScriptingHostFunction.sync((_) => stream.readFromReader(this)),
      'cancel': ScriptingHostFunction.sync(
        (a) => stream.cancelFromReader(this, a.isNotEmpty ? a[0] : null),
      ),
      'releaseLock': ScriptingHostFunction.sync((_) {
        stream.releaseLock(this);
        return null;
      }),
    };
  }

  final _ScReadableStream stream;
  bool released = false;
  final Completer<Object?> closedCompleter = Completer<Object?>();
  late final ScriptingPromise closedPromise;
  late final Map<String, Object?> jsObject;
}

class _ScReadableStream {
  _ScReadableStream({
    required this.underlyingSource,
    required Object? strategy,
    this.onTick,
    this.consumeSteps,
    this.isDisposed,
    this.onDequeue,
  }) {
    final parsed = ScriptingEngine._parseQueuingStrategy(
      strategy,
      defaultHighWaterMark: 1.0,
    );
    highWaterMark = parsed.highWaterMark;
    sizeFn = parsed.sizeFn;

    ScriptingCallable? startFn;
    if (underlyingSource != null) {
      if (underlyingSource!.containsKey('start') && underlyingSource!['start'] != null) {
        startFn = ScriptingEngine._asCallable(underlyingSource!['start']);
        if (startFn == null) {
          ScriptingEngine._throwJsTypeError('ReadableStream start must be a function');
        }
      }
      if (underlyingSource!.containsKey('pull') && underlyingSource!['pull'] != null) {
        pullFn = ScriptingEngine._asCallable(underlyingSource!['pull']);
        if (pullFn == null) {
          ScriptingEngine._throwJsTypeError('ReadableStream pull must be a function');
        }
      }
      if (underlyingSource!.containsKey('cancel') && underlyingSource!['cancel'] != null) {
        cancelFn = ScriptingEngine._asCallable(underlyingSource!['cancel']);
        if (cancelFn == null) {
          ScriptingEngine._throwJsTypeError('ReadableStream cancel must be a function');
        }
      }
    }

    controllerObj = <String, Object?>{
      '__gb_stream_controller__': 'ReadableStreamDefaultController',
      '__gb_getters__': <String, ScriptingCallable>{
        'desiredSize': ScriptingHostFunction.sync((_) => desiredSize),
      },
      'enqueue': ScriptingHostFunction.sync((a) {
        enqueue(a.isNotEmpty ? a[0] : null);
        return null;
      }),
      'close': ScriptingHostFunction.sync((_) {
        close();
        return null;
      }),
      'error': ScriptingHostFunction.sync((a) {
        error(a.isNotEmpty ? a[0] : null);
        return null;
      }),
    };

    jsObject = <String, Object?>{
      '__gb_stream__': 'ReadableStream',
      '__gb_readable_stream__': this,
      '__gb_getters__': <String, ScriptingCallable>{
        'locked': ScriptingHostFunction.sync((_) => isLocked),
      },
      'getReader': ScriptingHostFunction.sync((_) => getReader()),
      'cancel': ScriptingHostFunction.sync(
        (a) => cancel(a.isNotEmpty ? a[0] : null),
      ),
      'pipeTo': ScriptingHostFunction.sync(
        (a) => pipeTo(
          a.isNotEmpty ? a[0] : null,
          a.length > 1 ? a[1] : null,
        ),
      ),
      'pipeThrough': ScriptingHostFunction.sync(
        (a) => pipeThrough(
          a.isNotEmpty ? a[0] : null,
          a.length > 1 ? a[1] : null,
        ),
      ),
      'tee': ScriptingHostFunction.sync((_) => tee()),
      'values': ScriptingHostFunction.sync((a) {
        final opts = a.isNotEmpty && a[0] is Map ? a[0] as Map : null;
        final preventCancel = opts != null && ScriptingEngine._isTruthy(opts['preventCancel']);
        return createAsyncIterator(preventCancel: preventCancel);
      }),
      'Symbol(Symbol.asyncIterator)': ScriptingHostFunction.sync((_) => createAsyncIterator()),
    };

    if (startFn != null) {
      final startRes = startFn.callSync(<Object?>[controllerObj], thisObj: underlyingSource);
      if (startRes is ScriptingPromise || startRes is Future) {
        final fut = startRes is ScriptingPromise ? startRes.future : (startRes as Future);
        fut.then(
          (_) {
            if (isDisposed?.call() == true) return;
            started = true;
            _callPullIfNeeded();
          },
          onError: (Object err, StackTrace _) {
            if (err is _ScriptingResourceLimitError) return;
            error(ScriptingEngine._unwrapStreamError(err));
          },
        );
      } else {
        started = true;
        if (pullFn != null && _shouldCallPull()) {
          Future<void>.microtask(() {
            if (isDisposed?.call() == true) return;
            _callPullIfNeeded();
          });
        }
      }
    } else {
      started = true;
      if (pullFn != null && _shouldCallPull()) {
        Future<void>.microtask(() {
          if (isDisposed?.call() == true) return;
          _callPullIfNeeded();
        });
      }
    }
  }

  final Map<dynamic, dynamic>? underlyingSource;
  final void Function()? onTick;
  final void Function(int)? consumeSteps;
  final bool Function()? isDisposed;
  final void Function()? onDequeue;

  late final double highWaterMark;
  ScriptingCallable? sizeFn;
  ScriptingCallable? pullFn;
  ScriptingCallable? cancelFn;

  String state = 'readable';
  Object? storedError;
  bool closeRequested = false;
  bool started = false;
  bool pulling = false;
  bool pullAgain = false;
  bool disturbed = false;

  final ListQueue<_StreamQueueEntry> queue = ListQueue<_StreamQueueEntry>();
  double queueTotalSize = 0.0;
  int queuedBytes = 0;

  _ScReadableStreamReader? reader;
  final ListQueue<Completer<Object?>> readRequests = ListQueue<Completer<Object?>>();

  late final Map<String, Object?> controllerObj;
  late final Map<String, Object?> jsObject;

  bool get isLocked => reader != null;

  double? get desiredSize {
    if (state == 'errored') return null;
    if (state == 'closed') return 0.0;
    return highWaterMark - queueTotalSize;
  }

  bool _shouldCallPull() {
    if (state != 'readable' || closeRequested || !started || pullFn == null) {
      return false;
    }
    if (reader != null && readRequests.isNotEmpty) return true;
    final ds = desiredSize;
    return ds != null && ds > 0;
  }

  void _callPullIfNeeded() {
    if (!_shouldCallPull()) return;
    if (pulling) {
      pullAgain = true;
      return;
    }
    pulling = true;
    try {
      onTick?.call();
      final res = pullFn!.callSync(<Object?>[controllerObj], thisObj: underlyingSource);
      if (res is ScriptingPromise || res is Future) {
        final fut = res is ScriptingPromise ? res.future : (res as Future);
        fut.then(
          (_) {
            pulling = false;
            if (isDisposed?.call() == true) return;
            if (pullAgain) {
              pullAgain = false;
              _callPullIfNeeded();
            }
          },
          onError: (Object err, StackTrace _) {
            pulling = false;
            if (err is _ScriptingResourceLimitError) return;
            error(ScriptingEngine._unwrapStreamError(err));
          },
        );
      } else {
        pulling = false;
        if (pullAgain) {
          pullAgain = false;
          Future<void>.microtask(() {
            if (isDisposed?.call() == true) return;
            _callPullIfNeeded();
          });
        }
      }
    } catch (err) {
      pulling = false;
      if (err is _ScriptingResourceLimitError) rethrow;
      error(ScriptingEngine._unwrapStreamError(err));
    }
  }

  void _closeStream() {
    if (state != 'readable') return;
    state = 'closed';
    while (readRequests.isNotEmpty) {
      final req = readRequests.removeFirst();
      if (!req.isCompleted) {
        req.complete(const <String, Object?>{'value': null, 'done': true});
      }
    }
    final r = reader;
    if (r != null && !r.closedCompleter.isCompleted) {
      r.closedCompleter.complete(null);
    }
    onDequeue?.call();
  }

  void _errorStream(Object? reason) {
    if (state != 'readable') return;
    state = 'errored';
    storedError = reason;
    queue.clear();
    queueTotalSize = 0.0;
    queuedBytes = 0;
    final wrapped = ScriptingEngine._wrapStreamError(reason);
    while (readRequests.isNotEmpty) {
      final req = readRequests.removeFirst();
      if (!req.isCompleted) {
        req.completeError(wrapped);
      }
    }
    final r = reader;
    if (r != null && !r.closedCompleter.isCompleted) {
      r.closedCompleter.completeError(wrapped);
    }
    onDequeue?.call();
  }

  void enqueue(Object? chunk) {
    onTick?.call();
    if (closeRequested || state != 'readable') {
      ScriptingEngine._throwJsTypeError(
        'Cannot enqueue chunk into a closed or errored ReadableStream',
      );
    }
    final estBytes = ScriptingEngine._estimateStreamChunkBytes(chunk);
    if (readRequests.isNotEmpty) {
      final req = readRequests.removeFirst();
      if (!req.isCompleted) {
        req.complete(<String, Object?>{'value': chunk, 'done': false});
      }
      _callPullIfNeeded();
      return;
    }
    if (queue.length >= ScriptingEngine._maxStreamQueueEntries ||
        queuedBytes + estBytes > ScriptingEngine._maxStreamQueueBytes) {
      ScriptingEngine._throwJsRangeError(
        'ReadableStream: queue capacity exceeded',
      );
    }
    var chunkSize = 1.0;
    if (sizeFn != null) {
      try {
        final rawSize = sizeFn!.callSync(<Object?>[chunk]);
        chunkSize = ScriptingEngine._jsToNumber(rawSize).toDouble();
      } catch (err) {
        if (err is _ScriptingResourceLimitError) rethrow;
        _errorStream(ScriptingEngine._unwrapStreamError(err));
        rethrow;
      }
      if (chunkSize.isNaN || chunkSize < 0 || chunkSize.isInfinite) {
        final rangeErr = ScriptingEngine._makeJsRangeError('Invalid chunk size: $chunkSize');
        _errorStream(rangeErr);
        throw _JsThrown(rangeErr);
      }
    }
    queue.addLast(_StreamQueueEntry(value: chunk, size: chunkSize, bytes: estBytes));
    queueTotalSize += chunkSize;
    queuedBytes += estBytes;
    _callPullIfNeeded();
  }

  void close() {
    onTick?.call();
    if (closeRequested || state != 'readable') {
      ScriptingEngine._throwJsTypeError(
        'Cannot close a closed or errored ReadableStream',
      );
    }
    closeRequested = true;
    if (queue.isEmpty) {
      _closeStream();
    }
  }

  void error(Object? reason) {
    if (state != 'readable') return;
    _errorStream(reason);
  }

  Map<String, Object?> getReader() {
    onTick?.call();
    if (isLocked) {
      ScriptingEngine._throwJsTypeError('ReadableStream is already locked to a reader');
    }
    final r = _ScReadableStreamReader(this);
    reader = r;
    return r.jsObject;
  }

  ScriptingPromise readFromReader(_ScReadableStreamReader r) {
    onTick?.call();
    if (r.released || !identical(reader, r)) {
      return ScriptingPromise(
        Future<Object?>.error(
          _JsThrown(ScriptingEngine._makeJsTypeError('Cannot read from a released reader')),
        ),
      );
    }
    disturbed = true;
    if (queue.isNotEmpty) {
      final entry = queue.removeFirst();
      queueTotalSize = math.max(0.0, queueTotalSize - entry.size);
      queuedBytes = math.max(0, queuedBytes - entry.bytes);
      onDequeue?.call();
      if (closeRequested && queue.isEmpty) {
        _closeStream();
      } else {
        _callPullIfNeeded();
      }
      return ScriptingPromise(
        Future<Object?>.value(<String, Object?>{'value': entry.value, 'done': false}),
      );
    }
    if (state == 'closed') {
      return ScriptingPromise(
        Future<Object?>.value(const <String, Object?>{'value': null, 'done': true}),
      );
    }
    if (state == 'errored') {
      return ScriptingPromise(
        Future<Object?>.error(ScriptingEngine._wrapStreamError(storedError)),
      );
    }
    final req = Completer<Object?>();
    readRequests.addLast(req);
    _callPullIfNeeded();
    return ScriptingPromise(req.future);
  }

  ScriptingPromise _cancelInternal(Object? reason) {
    onTick?.call();
    disturbed = true;
    if (state == 'closed') {
      return ScriptingPromise(Future<Object?>.value(null));
    }
    if (state == 'errored') {
      return ScriptingPromise(
        Future<Object?>.error(ScriptingEngine._wrapStreamError(storedError)),
      );
    }
    queue.clear();
    queueTotalSize = 0.0;
    queuedBytes = 0;
    _closeStream();
    final fn = cancelFn;
    if (fn == null) {
      return ScriptingPromise(Future<Object?>.value(null));
    }
    return ScriptingPromise(() async {
      final res = fn.callSync(<Object?>[reason], thisObj: underlyingSource);
      await _awaitStreamJsValue(res);
      return null;
    }());
  }

  ScriptingPromise cancelFromReader(_ScReadableStreamReader r, Object? reason) {
    if (r.released || !identical(reader, r)) {
      return ScriptingPromise(
        Future<Object?>.error(
          _JsThrown(ScriptingEngine._makeJsTypeError('Cannot cancel a released reader')),
        ),
      );
    }
    return _cancelInternal(reason);
  }

  ScriptingPromise cancel(Object? reason) {
    if (isLocked) {
      return ScriptingPromise(
        Future<Object?>.error(
          _JsThrown(ScriptingEngine._makeJsTypeError('Cannot cancel a locked ReadableStream')),
        ),
      );
    }
    return _cancelInternal(reason);
  }

  void releaseLock(_ScReadableStreamReader r) {
    if (r.released || !identical(reader, r)) return;
    r.released = true;
    reader = null;
    final releasedErr = _JsThrown(
      ScriptingEngine._makeJsTypeError('ReadableStream reader lock was released'),
    );
    while (readRequests.isNotEmpty) {
      final req = readRequests.removeFirst();
      if (!req.isCompleted) {
        req.completeError(releasedErr);
      }
    }
    if (!r.closedCompleter.isCompleted) {
      r.closedCompleter.completeError(releasedErr);
    }
  }

  ScriptingPromise pipeTo(Object? dest, [Object? options]) {
    onTick?.call();
    if (dest is! Map || dest['getWriter'] is! ScriptingCallable) {
      return ScriptingPromise(
        Future<Object?>.error(
          _JsThrown(ScriptingEngine._makeJsTypeError('pipeTo destination must be a WritableStream')),
        ),
      );
    }
    if (isLocked) {
      return ScriptingPromise(
        Future<Object?>.error(
          _JsThrown(ScriptingEngine._makeJsTypeError('Cannot pipeTo from a locked ReadableStream')),
        ),
      );
    }
    final destWritable = dest['__gb_writable_stream__'] is _ScWritableStream
        ? dest['__gb_writable_stream__'] as _ScWritableStream
        : null;
    if (destWritable != null && destWritable.isLocked) {
      return ScriptingPromise(
        Future<Object?>.error(
          _JsThrown(ScriptingEngine._makeJsTypeError('Cannot pipeTo a locked WritableStream')),
        ),
      );
    }
    final opts = options is Map ? options : const <String, Object?>{};
    final preventClose = ScriptingEngine._isTruthy(opts['preventClose']);
    final preventAbort = ScriptingEngine._isTruthy(opts['preventAbort']);
    final preventCancel = ScriptingEngine._isTruthy(opts['preventCancel']);
    final signal = opts['signal'] is Map ? opts['signal'] as Map : null;

    final readerObj = getReader();
    final Object? writerObj;
    try {
      writerObj = (dest['getWriter'] as ScriptingCallable).callSync(const [], thisObj: dest);
    } catch (err) {
      (readerObj['releaseLock'] as ScriptingCallable).callSync(const [], thisObj: readerObj);
      if (err is _ScriptingResourceLimitError) rethrow;
      return ScriptingPromise(Future<Object?>.error(err));
    }
    if (writerObj is! Map) {
      (readerObj['releaseLock'] as ScriptingCallable).callSync(const [], thisObj: readerObj);
      return ScriptingPromise(
        Future<Object?>.error(
          _JsThrown(ScriptingEngine._makeJsTypeError('WritableStream.getWriter() did not return a writer')),
        ),
      );
    }
    final writerMap = writerObj;

    final readerRead = readerObj['read'] as ScriptingCallable;
    final readerCancel = readerObj['cancel'] as ScriptingCallable;
    final readerRelease = readerObj['releaseLock'] as ScriptingCallable;
    final writerWrite = writerMap['write'] as ScriptingCallable;
    final writerClose = writerMap['close'] as ScriptingCallable;
    final writerAbort = writerMap['abort'] as ScriptingCallable;
    final writerRelease = writerMap['releaseLock'] as ScriptingCallable;

    Object? readWriterReady() {
      final getters = writerMap['__gb_getters__'];
      if (getters is Map && getters['ready'] is ScriptingCallable) {
        return (getters['ready'] as ScriptingCallable).callSync(const [], thisObj: writerMap);
      }
      return writerMap['ready'];
    }

    return ScriptingPromise(() async {
      try {
        while (true) {
          if (isDisposed?.call() == true) break;
          onTick?.call();
          if (signal != null && signal['aborted'] == true) {
            final reason = signal['reason'] ?? ScriptingEngine._makeAbortReason(null);
            if (!preventAbort) {
              try {
                await _awaitStreamJsValue(writerAbort.callSync(<Object?>[reason], thisObj: writerObj));
              } catch (_) {}
            }
            if (!preventCancel) {
              try {
                await _awaitStreamJsValue(readerCancel.callSync(<Object?>[reason], thisObj: readerObj));
              } catch (_) {}
            }
            throw ScriptingEngine._wrapStreamError(reason);
          }

          try {
            await _awaitStreamJsValue(readWriterReady());
          } catch (writeErr) {
            if (writeErr is _ScriptingResourceLimitError) rethrow;
            if (!preventCancel) {
              try {
                await _awaitStreamJsValue(
                  readerCancel.callSync(
                    <Object?>[ScriptingEngine._unwrapStreamError(writeErr)],
                    thisObj: readerObj,
                  ),
                );
              } catch (_) {}
            }
            rethrow;
          }

          final Object? step;
          try {
            step = await _awaitStreamJsValue(readerRead.callSync(const [], thisObj: readerObj));
          } catch (readErr) {
            if (readErr is _ScriptingResourceLimitError) rethrow;
            if (!preventAbort) {
              try {
                await _awaitStreamJsValue(
                  writerAbort.callSync(
                    <Object?>[ScriptingEngine._unwrapStreamError(readErr)],
                    thisObj: writerObj,
                  ),
                );
              } catch (_) {}
            }
            rethrow;
          }

          if (step is! Map || ScriptingEngine._isTruthy(step['done'])) {
            if (!preventClose) {
              await _awaitStreamJsValue(writerClose.callSync(const [], thisObj: writerObj));
            }
            return null;
          }

          try {
            await _awaitStreamJsValue(
              writerWrite.callSync(<Object?>[step['value']], thisObj: writerObj),
            );
          } catch (writeErr) {
            if (writeErr is _ScriptingResourceLimitError) rethrow;
            if (!preventCancel) {
              try {
                await _awaitStreamJsValue(
                  readerCancel.callSync(
                    <Object?>[ScriptingEngine._unwrapStreamError(writeErr)],
                    thisObj: readerObj,
                  ),
                );
              } catch (_) {}
            }
            rethrow;
          }
        }
        return null;
      } finally {
        try {
          readerRelease.callSync(const [], thisObj: readerObj);
        } catch (_) {}
        try {
          writerRelease.callSync(const [], thisObj: writerObj);
        } catch (_) {}
      }
    }());
  }

  Object? pipeThrough(Object? transform, [Object? options]) {
    onTick?.call();
    if (transform is! Map || transform['readable'] == null || transform['writable'] == null) {
      ScriptingEngine._throwJsTypeError(
        'pipeThrough requires a transform object with readable and writable streams',
      );
    }
    if (isLocked) {
      ScriptingEngine._throwJsTypeError('Cannot pipeThrough a locked ReadableStream');
    }
    final writable = transform['writable'];
    if (writable is Map && writable['__gb_writable_stream__'] is _ScWritableStream) {
      if ((writable['__gb_writable_stream__'] as _ScWritableStream).isLocked) {
        ScriptingEngine._throwJsTypeError('pipeThrough writable stream is locked');
      }
    }
    pipeTo(writable, options);
    return transform['readable'];
  }

  List<Object?> tee() {
    onTick?.call();
    if (isLocked) {
      ScriptingEngine._throwJsTypeError('Cannot tee a locked ReadableStream');
    }
    final parentReaderObj = getReader();
    final parentRead = parentReaderObj['read'] as ScriptingCallable;
    final parentCancel = parentReaderObj['cancel'] as ScriptingCallable;
    final parentRelease = parentReaderObj['releaseLock'] as ScriptingCallable;

    var reading = false;
    var readAgain = false;
    var canceled1 = false;
    var canceled2 = false;
    Object? reason1;
    Object? reason2;
    final cancelCompleter = Completer<Object?>();
    late _ScReadableStream branch1;
    late _ScReadableStream branch2;

    void pullAlgorithm() {
      if (reading) {
        readAgain = true;
        return;
      }
      reading = true;
      () async {
        try {
          onTick?.call();
          final step = await _awaitStreamJsValue(
            parentRead.callSync(const [], thisObj: parentReaderObj),
          );
          reading = false;
          if (isDisposed?.call() == true) return;
          if (step is! Map || ScriptingEngine._isTruthy(step['done'])) {
            if (!canceled1 && branch1.state == 'readable' && !branch1.closeRequested) {
              branch1.close();
            }
            if (!canceled2 && branch2.state == 'readable' && !branch2.closeRequested) {
              branch2.close();
            }
            if (!cancelCompleter.isCompleted) cancelCompleter.complete(null);
            parentRelease.callSync(const [], thisObj: parentReaderObj);
            return;
          }
          final chunk = step['value'];
          final needAgain = readAgain;
          readAgain = false;
          if (!canceled1 && branch1.state == 'readable' && !branch1.closeRequested) {
            branch1.enqueue(chunk);
          }
          if (!canceled2 && branch2.state == 'readable' && !branch2.closeRequested) {
            branch2.enqueue(chunk);
          }
          if (needAgain) {
            pullAlgorithm();
          }
        } catch (err) {
          reading = false;
          if (err is _ScriptingResourceLimitError) rethrow;
          final jsErr = ScriptingEngine._unwrapStreamError(err);
          branch1.error(jsErr);
          branch2.error(jsErr);
          if (!cancelCompleter.isCompleted) {
            cancelCompleter.completeError(ScriptingEngine._wrapStreamError(jsErr));
          }
        }
      }();
    }

    ScriptingPromise cancelBranch(int which, Object? reason) {
      if (which == 1) {
        canceled1 = true;
        reason1 = reason;
      } else {
        canceled2 = true;
        reason2 = reason;
      }
      if (canceled1 && canceled2 && !cancelCompleter.isCompleted) {
        () async {
          try {
            await _awaitStreamJsValue(
              parentCancel.callSync(<Object?>[<Object?>[reason1, reason2]], thisObj: parentReaderObj),
            );
            parentRelease.callSync(const [], thisObj: parentReaderObj);
            if (!cancelCompleter.isCompleted) cancelCompleter.complete(null);
          } catch (err) {
            if (!cancelCompleter.isCompleted) cancelCompleter.completeError(err);
          }
        }();
      }
      return ScriptingPromise(cancelCompleter.future);
    }

    branch1 = _ScReadableStream(
      underlyingSource: <String, Object?>{
        'pull': ScriptingHostFunction.sync((_) {
          pullAlgorithm();
          return null;
        }),
        'cancel': ScriptingHostFunction.sync(
          (a) => cancelBranch(1, a.isNotEmpty ? a[0] : null),
        ),
      },
      strategy: null,
      onTick: onTick,
      consumeSteps: consumeSteps,
      isDisposed: isDisposed,
    );
    branch2 = _ScReadableStream(
      underlyingSource: <String, Object?>{
        'pull': ScriptingHostFunction.sync((_) {
          pullAlgorithm();
          return null;
        }),
        'cancel': ScriptingHostFunction.sync(
          (a) => cancelBranch(2, a.isNotEmpty ? a[0] : null),
        ),
      },
      strategy: null,
      onTick: onTick,
      consumeSteps: consumeSteps,
      isDisposed: isDisposed,
    );

    return <Object?>[branch1.jsObject, branch2.jsObject];
  }

  Map<String, Object?> createAsyncIterator({bool preventCancel = false}) {
    final readerObj = getReader();
    final readFn = readerObj['read'] as ScriptingCallable;
    final cancelFnObj = readerObj['cancel'] as ScriptingCallable;
    final releaseFn = readerObj['releaseLock'] as ScriptingCallable;
    var finished = false;
    late final Map<String, Object?> iter;
    iter = <String, Object?>{
      'Symbol(Symbol.asyncIterator)': ScriptingHostFunction.sync((_) => iter),
      'next': ScriptingHostFunction.sync((_) {
        if (finished) {
          return ScriptingPromise(
            Future<Object?>.value(const <String, Object?>{'value': null, 'done': true}),
          );
        }
        return ScriptingPromise(() async {
          try {
            final step = await _awaitStreamJsValue(
              readFn.callSync(const [], thisObj: readerObj),
            );
            if (step is! Map || ScriptingEngine._isTruthy(step['done'])) {
              finished = true;
              releaseFn.callSync(const [], thisObj: readerObj);
              return const <String, Object?>{'value': null, 'done': true};
            }
            return step;
          } catch (err) {
            finished = true;
            try {
              releaseFn.callSync(const [], thisObj: readerObj);
            } catch (_) {}
            rethrow;
          }
        }());
      }),
      'return': ScriptingHostFunction.sync((a) {
        final retVal = a.isNotEmpty ? a[0] : null;
        if (finished) {
          return ScriptingPromise(
            Future<Object?>.value(<String, Object?>{'value': retVal, 'done': true}),
          );
        }
        finished = true;
        return ScriptingPromise(() async {
          try {
            if (!preventCancel) {
              await _awaitStreamJsValue(
                cancelFnObj.callSync(<Object?>[retVal], thisObj: readerObj),
              );
            }
          } finally {
            try {
              releaseFn.callSync(const [], thisObj: readerObj);
            } catch (_) {}
          }
          return <String, Object?>{'value': retVal, 'done': true};
        }());
      }),
    };
    return iter;
  }
}

class _WriteQueueEntry {
  _WriteQueueEntry({
    required this.isClose,
    required this.chunk,
    required this.size,
    required this.bytes,
    required this.completer,
  });

  final bool isClose;
  final Object? chunk;
  final double size;
  final int bytes;
  final Completer<Object?> completer;
}

class _ScWritableStreamWriter {
  _ScWritableStreamWriter(this.stream) {
    closedPromise = ScriptingPromise(closedCompleter.future);
    readyPromise = ScriptingPromise(readyCompleter.future);
    if (stream.state == 'closed') {
      closedCompleter.complete(null);
      readyCompleter.complete(null);
    } else if (stream.state == 'errored') {
      final wrapped = ScriptingEngine._wrapStreamError(stream.storedError);
      closedCompleter.completeError(wrapped);
      readyCompleter.completeError(wrapped);
    } else {
      final ds = stream.desiredSize;
      if (ds != null && ds > 0) {
        readyCompleter.complete(null);
      }
    }
    jsObject = <String, Object?>{
      '__gb_stream_writer__': 'WritableStreamDefaultWriter',
      '__gb_getters__': <String, ScriptingCallable>{
        'desiredSize': ScriptingHostFunction.sync(
          (_) => released ? null : stream.desiredSize,
        ),
        'ready': ScriptingHostFunction.sync((_) => readyPromise),
        'closed': ScriptingHostFunction.sync((_) => closedPromise),
      },
      'write': ScriptingHostFunction.sync(
        (a) => stream.writeFromWriter(this, a.isNotEmpty ? a[0] : null),
      ),
      'close': ScriptingHostFunction.sync((_) => stream.closeFromWriter(this)),
      'abort': ScriptingHostFunction.sync(
        (a) => stream.abortFromWriter(this, a.isNotEmpty ? a[0] : null),
      ),
      'releaseLock': ScriptingHostFunction.sync((_) {
        stream.releaseLock(this);
        return null;
      }),
    };
  }

  final _ScWritableStream stream;
  bool released = false;
  Completer<Object?> closedCompleter = Completer<Object?>();
  late ScriptingPromise closedPromise;
  Completer<Object?> readyCompleter = Completer<Object?>();
  late ScriptingPromise readyPromise;
  late final Map<String, Object?> jsObject;

  void resetReadyPending() {
    if (readyCompleter.isCompleted) {
      readyCompleter = Completer<Object?>();
      readyPromise = ScriptingPromise(readyCompleter.future);
    }
  }

  void resolveReady() {
    if (!readyCompleter.isCompleted) {
      readyCompleter.complete(null);
    }
  }

  void rejectReady(Object wrappedErr) {
    if (!readyCompleter.isCompleted) {
      readyCompleter.completeError(wrappedErr);
    } else {
      readyCompleter = Completer<Object?>()..completeError(wrappedErr);
      readyPromise = ScriptingPromise(readyCompleter.future);
    }
  }
}

class _ScWritableStream {
  _ScWritableStream({
    required this.underlyingSink,
    required Object? strategy,
    this.controllerSignal,
    this.triggerAbortSignal,
    this.onTick,
    this.consumeSteps,
    this.isDisposed,
  }) {
    final parsed = ScriptingEngine._parseQueuingStrategy(
      strategy,
      defaultHighWaterMark: 1.0,
    );
    highWaterMark = parsed.highWaterMark;
    sizeFn = parsed.sizeFn;

    ScriptingCallable? startFn;
    if (underlyingSink != null) {
      if (underlyingSink!.containsKey('start') && underlyingSink!['start'] != null) {
        startFn = ScriptingEngine._asCallable(underlyingSink!['start']);
        if (startFn == null) {
          ScriptingEngine._throwJsTypeError('WritableStream start must be a function');
        }
      }
      if (underlyingSink!.containsKey('write') && underlyingSink!['write'] != null) {
        writeFn = ScriptingEngine._asCallable(underlyingSink!['write']);
        if (writeFn == null) {
          ScriptingEngine._throwJsTypeError('WritableStream write must be a function');
        }
      }
      if (underlyingSink!.containsKey('close') && underlyingSink!['close'] != null) {
        closeFn = ScriptingEngine._asCallable(underlyingSink!['close']);
        if (closeFn == null) {
          ScriptingEngine._throwJsTypeError('WritableStream close must be a function');
        }
      }
      if (underlyingSink!.containsKey('abort') && underlyingSink!['abort'] != null) {
        abortFn = ScriptingEngine._asCallable(underlyingSink!['abort']);
        if (abortFn == null) {
          ScriptingEngine._throwJsTypeError('WritableStream abort must be a function');
        }
      }
    }

    controllerObj = <String, Object?>{
      '__gb_stream_controller__': 'WritableStreamDefaultController',
      if (controllerSignal != null) 'signal': controllerSignal,
      'error': ScriptingHostFunction.sync((a) {
        error(a.isNotEmpty ? a[0] : null);
        return null;
      }),
    };

    jsObject = <String, Object?>{
      '__gb_stream__': 'WritableStream',
      '__gb_writable_stream__': this,
      '__gb_getters__': <String, ScriptingCallable>{
        'locked': ScriptingHostFunction.sync((_) => isLocked),
      },
      'getWriter': ScriptingHostFunction.sync((_) => getWriter()),
      'abort': ScriptingHostFunction.sync(
        (a) => abort(a.isNotEmpty ? a[0] : null),
      ),
      'close': ScriptingHostFunction.sync((_) => close()),
    };

    if (startFn != null) {
      final startRes = startFn.callSync(<Object?>[controllerObj], thisObj: underlyingSink);
      if (startRes is ScriptingPromise || startRes is Future) {
        final fut = startRes is ScriptingPromise ? startRes.future : (startRes as Future);
        fut.then(
          (_) {
            if (isDisposed?.call() == true) return;
            started = true;
            _advanceQueue();
          },
          onError: (Object err, StackTrace _) {
            if (err is _ScriptingResourceLimitError) return;
            error(ScriptingEngine._unwrapStreamError(err));
          },
        );
      } else {
        started = true;
      }
    } else {
      started = true;
    }
  }

  final Map<dynamic, dynamic>? underlyingSink;
  final Map<String, Object?>? controllerSignal;
  final void Function([Object? reason])? triggerAbortSignal;
  final void Function()? onTick;
  final void Function(int)? consumeSteps;
  final bool Function()? isDisposed;

  late final double highWaterMark;
  ScriptingCallable? sizeFn;
  ScriptingCallable? writeFn;
  ScriptingCallable? closeFn;
  ScriptingCallable? abortFn;

  String state = 'writable';
  Object? storedError;
  bool started = false;
  bool closeQueued = false;
  bool advancing = false;

  final ListQueue<_WriteQueueEntry> queue = ListQueue<_WriteQueueEntry>();
  double queueTotalSize = 0.0;
  int queuedBytes = 0;

  _ScWritableStreamWriter? writer;

  late final Map<String, Object?> controllerObj;
  late final Map<String, Object?> jsObject;

  bool get isLocked => writer != null;

  double? get desiredSize {
    if (state == 'errored') return null;
    if (state == 'closed') return 0.0;
    return highWaterMark - queueTotalSize;
  }

  void _updateReady() {
    final w = writer;
    if (w == null || w.released) return;
    if (state == 'errored') {
      w.rejectReady(ScriptingEngine._wrapStreamError(storedError));
      return;
    }
    if (state == 'closed') {
      w.resolveReady();
      return;
    }
    final ds = desiredSize;
    if (ds != null && ds > 0) {
      w.resolveReady();
    } else {
      w.resetReadyPending();
    }
  }

  void error(Object? reason) {
    if (state != 'writable') return;
    state = 'errored';
    storedError = reason;
    triggerAbortSignal?.call(reason);
    final wrapped = ScriptingEngine._wrapStreamError(reason);
    while (queue.isNotEmpty) {
      final entry = queue.removeFirst();
      if (!entry.completer.isCompleted) {
        entry.completer.completeError(wrapped);
      }
    }
    queueTotalSize = 0.0;
    queuedBytes = 0;
    final w = writer;
    if (w != null && !w.released) {
      w.rejectReady(wrapped);
      if (!w.closedCompleter.isCompleted) {
        w.closedCompleter.completeError(wrapped);
      }
    }
  }

  Map<String, Object?> getWriter() {
    onTick?.call();
    if (isLocked) {
      ScriptingEngine._throwJsTypeError('WritableStream is already locked to a writer');
    }
    final w = _ScWritableStreamWriter(this);
    writer = w;
    return w.jsObject;
  }

  void releaseLock(_ScWritableStreamWriter w) {
    if (w.released || !identical(writer, w)) return;
    w.released = true;
    writer = null;
    final releasedErr = _JsThrown(
      ScriptingEngine._makeJsTypeError('WritableStream writer lock was released'),
    );
    if (!w.readyCompleter.isCompleted) {
      w.readyCompleter.completeError(releasedErr);
    }
    if (!w.closedCompleter.isCompleted) {
      w.closedCompleter.completeError(releasedErr);
    }
  }

  ScriptingPromise writeFromWriter(_ScWritableStreamWriter w, Object? chunk) {
    onTick?.call();
    if (w.released || !identical(writer, w)) {
      return ScriptingPromise(
        Future<Object?>.error(
          _JsThrown(ScriptingEngine._makeJsTypeError('Cannot write to a released writer')),
        ),
      );
    }
    if (state == 'errored') {
      return ScriptingPromise(
        Future<Object?>.error(ScriptingEngine._wrapStreamError(storedError)),
      );
    }
    if (state != 'writable' || closeQueued) {
      return ScriptingPromise(
        Future<Object?>.error(
          _JsThrown(
            ScriptingEngine._makeJsTypeError('Cannot write to a closed or closing WritableStream'),
          ),
        ),
      );
    }
    final estBytes = ScriptingEngine._estimateStreamChunkBytes(chunk);
    if (queue.length >= ScriptingEngine._maxStreamQueueEntries ||
        queuedBytes + estBytes > ScriptingEngine._maxStreamQueueBytes) {
      return ScriptingPromise(
        Future<Object?>.error(
          _JsThrown(ScriptingEngine._makeJsRangeError('WritableStream: queue capacity exceeded')),
        ),
      );
    }
    var chunkSize = 1.0;
    if (sizeFn != null) {
      try {
        final rawSize = sizeFn!.callSync(<Object?>[chunk]);
        chunkSize = ScriptingEngine._jsToNumber(rawSize).toDouble();
      } catch (err) {
        if (err is _ScriptingResourceLimitError) rethrow;
        final jsErr = ScriptingEngine._unwrapStreamError(err);
        error(jsErr);
        return ScriptingPromise(Future<Object?>.error(ScriptingEngine._wrapStreamError(jsErr)));
      }
      if (chunkSize.isNaN || chunkSize < 0 || chunkSize.isInfinite) {
        final rangeErr = ScriptingEngine._makeJsRangeError('Invalid chunk size: $chunkSize');
        error(rangeErr);
        return ScriptingPromise(Future<Object?>.error(_JsThrown(rangeErr)));
      }
    }
    final completer = Completer<Object?>();
    queue.addLast(_WriteQueueEntry(
      isClose: false,
      chunk: chunk,
      size: chunkSize,
      bytes: estBytes,
      completer: completer,
    ));
    queueTotalSize += chunkSize;
    queuedBytes += estBytes;
    _updateReady();
    _advanceQueue();
    return ScriptingPromise(completer.future);
  }

  ScriptingPromise _enqueueClose() {
    onTick?.call();
    if (state == 'errored') {
      return ScriptingPromise(
        Future<Object?>.error(ScriptingEngine._wrapStreamError(storedError)),
      );
    }
    if (state != 'writable' || closeQueued) {
      return ScriptingPromise(
        Future<Object?>.error(
          _JsThrown(ScriptingEngine._makeJsTypeError('WritableStream is already closed or closing')),
        ),
      );
    }
    closeQueued = true;
    final completer = Completer<Object?>();
    queue.addLast(_WriteQueueEntry(
      isClose: true,
      chunk: null,
      size: 0.0,
      bytes: 0,
      completer: completer,
    ));
    _advanceQueue();
    return ScriptingPromise(completer.future);
  }

  ScriptingPromise closeFromWriter(_ScWritableStreamWriter w) {
    if (w.released || !identical(writer, w)) {
      return ScriptingPromise(
        Future<Object?>.error(
          _JsThrown(ScriptingEngine._makeJsTypeError('Cannot close a released writer')),
        ),
      );
    }
    return _enqueueClose();
  }

  ScriptingPromise close() {
    if (isLocked) {
      return ScriptingPromise(
        Future<Object?>.error(
          _JsThrown(ScriptingEngine._makeJsTypeError('Cannot close a locked WritableStream')),
        ),
      );
    }
    return _enqueueClose();
  }

  ScriptingPromise _abortInternal(Object? reason) {
    onTick?.call();
    if (state == 'closed') {
      return ScriptingPromise(Future<Object?>.value(null));
    }
    if (state == 'errored') {
      return ScriptingPromise(
        Future<Object?>.error(ScriptingEngine._wrapStreamError(storedError)),
      );
    }
    final abortReason = reason ??
        ScriptingEngine._makeAbortReason(
          null,
          defaultName: 'AbortError',
          defaultMessage: 'WritableStream aborted',
        );
    error(abortReason);
    final fn = abortFn;
    if (fn == null) {
      return ScriptingPromise(Future<Object?>.value(null));
    }
    return ScriptingPromise(() async {
      final res = fn.callSync(<Object?>[abortReason], thisObj: underlyingSink);
      await _awaitStreamJsValue(res);
      return null;
    }());
  }

  ScriptingPromise abortFromWriter(_ScWritableStreamWriter w, Object? reason) {
    if (w.released || !identical(writer, w)) {
      return ScriptingPromise(
        Future<Object?>.error(
          _JsThrown(ScriptingEngine._makeJsTypeError('Cannot abort a released writer')),
        ),
      );
    }
    return _abortInternal(reason);
  }

  ScriptingPromise abort(Object? reason) {
    if (isLocked) {
      return ScriptingPromise(
        Future<Object?>.error(
          _JsThrown(ScriptingEngine._makeJsTypeError('Cannot abort a locked WritableStream')),
        ),
      );
    }
    return _abortInternal(reason);
  }

  void _advanceQueue() {
    if (!started || advancing || state != 'writable' || queue.isEmpty) return;
    advancing = true;
    () async {
      try {
        while (state == 'writable' && queue.isNotEmpty) {
          if (isDisposed?.call() == true) break;
          onTick?.call();
          final entry = queue.removeFirst();
          if (entry.isClose) {
            try {
              if (closeFn != null) {
                final res = closeFn!.callSync(const [], thisObj: underlyingSink);
                await _awaitStreamJsValue(res);
              }
              if (state == 'writable') {
                state = 'closed';
                if (!entry.completer.isCompleted) entry.completer.complete(null);
                final w = writer;
                if (w != null && !w.released) {
                  w.resolveReady();
                  if (!w.closedCompleter.isCompleted) w.closedCompleter.complete(null);
                }
              } else if (!entry.completer.isCompleted) {
                entry.completer.completeError(
                  ScriptingEngine._wrapStreamError(storedError),
                );
              }
            } catch (err) {
              if (err is _ScriptingResourceLimitError) rethrow;
              final jsErr = ScriptingEngine._unwrapStreamError(err);
              error(jsErr);
              if (!entry.completer.isCompleted) {
                entry.completer.completeError(ScriptingEngine._wrapStreamError(jsErr));
              }
            }
            break;
          }

          try {
            if (writeFn != null) {
              final res = writeFn!.callSync(
                <Object?>[entry.chunk, controllerObj],
                thisObj: underlyingSink,
              );
              await _awaitStreamJsValue(res);
            }
            queueTotalSize = math.max(0.0, queueTotalSize - entry.size);
            queuedBytes = math.max(0, queuedBytes - entry.bytes);
            if (!entry.completer.isCompleted) entry.completer.complete(null);
            _updateReady();
          } catch (err) {
            if (err is _ScriptingResourceLimitError) rethrow;
            final jsErr = ScriptingEngine._unwrapStreamError(err);
            error(jsErr);
            if (!entry.completer.isCompleted) {
              entry.completer.completeError(ScriptingEngine._wrapStreamError(jsErr));
            }
            break;
          }
        }
      } finally {
        advancing = false;
      }
    }();
  }
}

class _ScTransformStream {
  _ScTransformStream({
    required Map<dynamic, dynamic>? transformer,
    required Object? writableStrategy,
    required Object? readableStrategy,
    Map<String, Object?>? writableSignal,
    void Function([Object? reason])? triggerWritableAbort,
    this.onTick,
    this.consumeSteps,
    this.isDisposed,
  }) {
    ScriptingCallable? startFn;
    ScriptingCallable? transformFn;
    ScriptingCallable? flushFn;

    if (transformer != null) {
      if (transformer.containsKey('start') && transformer['start'] != null) {
        startFn = ScriptingEngine._asCallable(transformer['start']);
        if (startFn == null) {
          ScriptingEngine._throwJsTypeError('TransformStream start must be a function');
        }
      }
      if (transformer.containsKey('transform') && transformer['transform'] != null) {
        transformFn = ScriptingEngine._asCallable(transformer['transform']);
        if (transformFn == null) {
          ScriptingEngine._throwJsTypeError('TransformStream transform must be a function');
        }
      }
      if (transformer.containsKey('flush') && transformer['flush'] != null) {
        flushFn = ScriptingEngine._asCallable(transformer['flush']);
        if (flushFn == null) {
          ScriptingEngine._throwJsTypeError('TransformStream flush must be a function');
        }
      }
    }

    Completer<void>? backpressureWaiter;
    final startCompleter = Completer<void>();

    void maybeReleaseBackpressure() {
      final w = backpressureWaiter;
      if (w != null && !w.isCompleted) {
        if (readable.state != 'readable' ||
            (readable.queue.length < 256 &&
                readable.queuedBytes < ScriptingEngine._maxStreamQueueBytes ~/ 2)) {
          backpressureWaiter = null;
          w.complete();
        }
      }
    }

    late final Map<String, Object?> transformControllerObj;

    readable = _ScReadableStream(
      underlyingSource: <String, Object?>{
        'start': ScriptingHostFunction.sync((_) => ScriptingPromise(startCompleter.future)),
        'cancel': ScriptingHostFunction.sync((a) {
          final reason = a.isNotEmpty ? a[0] : null;
          writable.error(reason);
          maybeReleaseBackpressure();
          return null;
        }),
      },
      strategy: readableStrategy,
      onTick: onTick,
      consumeSteps: consumeSteps,
      isDisposed: isDisposed,
      onDequeue: maybeReleaseBackpressure,
    );

    transformControllerObj = <String, Object?>{
      '__gb_stream_controller__': 'TransformStreamDefaultController',
      '__gb_getters__': <String, ScriptingCallable>{
        'desiredSize': ScriptingHostFunction.sync((_) => readable.desiredSize),
      },
      'enqueue': ScriptingHostFunction.sync((a) {
        readable.enqueue(a.isNotEmpty ? a[0] : null);
        return null;
      }),
      'terminate': ScriptingHostFunction.sync((_) {
        if (readable.state == 'readable' && !readable.closeRequested) {
          readable.close();
        }
        writable.error(
          ScriptingEngine._makeJsTypeError('TransformStream has been terminated'),
        );
        maybeReleaseBackpressure();
        return null;
      }),
      'error': ScriptingHostFunction.sync((a) {
        final reason = a.isNotEmpty ? a[0] : null;
        readable.error(reason);
        writable.error(reason);
        maybeReleaseBackpressure();
        return null;
      }),
    };

    writable = _ScWritableStream(
      underlyingSink: <String, Object?>{
        'start': ScriptingHostFunction.sync((_) => ScriptingPromise(startCompleter.future)),
        'write': ScriptingHostFunction.async((a) async {
          onTick?.call();
          final chunk = a.isNotEmpty ? a[0] : null;
          if (readable.state == 'errored') {
            throw ScriptingEngine._wrapStreamError(readable.storedError);
          }
          if (readable.state == 'closed' || readable.closeRequested) {
            ScriptingEngine._throwJsTypeError(
              'Cannot write to a TransformStream whose readable side is closed',
            );
          }
          if (readable.queue.length >= 256 ||
              readable.queuedBytes >= ScriptingEngine._maxStreamQueueBytes ~/ 2) {
            backpressureWaiter ??= Completer<void>();
            await backpressureWaiter!.future;
            if (readable.state == 'errored') {
              throw ScriptingEngine._wrapStreamError(readable.storedError);
            }
            if (readable.state == 'closed' || readable.closeRequested) {
              ScriptingEngine._throwJsTypeError(
                'Cannot write to a TransformStream whose readable side is closed',
              );
            }
          }
          try {
            if (transformFn == null) {
              readable.enqueue(chunk);
            } else {
              final res = transformFn.callSync(
                <Object?>[chunk, transformControllerObj],
                thisObj: transformer,
              );
              await _awaitStreamJsValue(res);
            }
          } catch (err) {
            if (err is _ScriptingResourceLimitError) rethrow;
            readable.error(ScriptingEngine._unwrapStreamError(err));
            rethrow;
          }
          return null;
        }),
        'close': ScriptingHostFunction.async((_) async {
          onTick?.call();
          try {
            if (flushFn != null) {
              final res = flushFn.callSync(
                <Object?>[transformControllerObj],
                thisObj: transformer,
              );
              await _awaitStreamJsValue(res);
            }
            if (readable.state == 'readable' && !readable.closeRequested) {
              readable.close();
            }
          } catch (err) {
            if (err is _ScriptingResourceLimitError) rethrow;
            readable.error(ScriptingEngine._unwrapStreamError(err));
            rethrow;
          }
          return null;
        }),
        'abort': ScriptingHostFunction.sync((a) {
          final reason = a.isNotEmpty ? a[0] : null;
          readable.error(reason);
          maybeReleaseBackpressure();
          return null;
        }),
      },
      strategy: writableStrategy,
      controllerSignal: writableSignal,
      triggerAbortSignal: triggerWritableAbort,
      onTick: onTick,
      consumeSteps: consumeSteps,
      isDisposed: isDisposed,
    );

    if (startFn != null) {
      final startRes = startFn.callSync(
        <Object?>[transformControllerObj],
        thisObj: transformer,
      );
      if (startRes is ScriptingPromise || startRes is Future) {
        final fut = startRes is ScriptingPromise ? startRes.future : (startRes as Future);
        fut.then(
          (_) {
            if (!startCompleter.isCompleted) startCompleter.complete();
          },
          onError: (Object err, StackTrace _) {
            if (err is _ScriptingResourceLimitError) return;
            final jsErr = ScriptingEngine._unwrapStreamError(err);
            readable.error(jsErr);
            writable.error(jsErr);
            if (!startCompleter.isCompleted) startCompleter.complete();
          },
        );
      } else {
        startCompleter.complete();
      }
    } else {
      startCompleter.complete();
    }

    jsObject = <String, Object?>{
      '__gb_stream__': 'TransformStream',
      '__gb_transform_stream__': this,
      'readable': readable.jsObject,
      'writable': writable.jsObject,
    };
  }

  final void Function()? onTick;
  final void Function(int)? consumeSteps;
  final bool Function()? isDisposed;

  late final _ScReadableStream readable;
  late final _ScWritableStream writable;
  late final Map<String, Object?> jsObject;
}
