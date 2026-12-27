import 'dart:async';
import 'dart:js_interop';
import 'dart:typed_data';

import 'models.dart';
import 'transport_common.dart';
import 'ws_connector_common.dart';

@JS('WebSocket')
extension type _JsWebSocket._(JSObject _) implements JSObject {
  external factory _JsWebSocket(String url, [JSAny? protocols]);

  external int get readyState;
  external String get protocol;
  external String get binaryType;
  external set binaryType(String value);
  external set onopen(JSFunction? fn);
  external set onmessage(JSFunction? fn);
  external set onerror(JSFunction? fn);
  external set onclose(JSFunction? fn);

  external void send(JSAny data);
  external void close([int? code, String? reason]);
}

@JS()
extension type _JsMessageEvent._(JSObject _) implements JSObject {
  external JSAny? get data;
}

@JS()
extension type _JsCloseEvent._(JSObject _) implements JSObject {
  external int? get code;
  external String? get reason;
}

/// Connects a browser `WebSocket` using `dart:js_interop`.
/// Note: Browser WebSockets cannot send custom HTTP headers; pass auth via
/// `Sec-WebSocket-Protocol` (`protocols`) or query parameter ticket.
Future<HermesRawWebSocket> connectHermesWebSocket(
  Uri uri, {
  Iterable<String>? protocols,
  Map<String, dynamic>? headers,
  HermesHttpTransport? transport,
  Duration timeout = const Duration(seconds: 15),
}) async {
  final protoList = protocols?.toList(growable: false);
  final jsProtocols = (protoList == null || protoList.isEmpty)
      ? null
      : protoList.map((p) => p.toJS).toList(growable: false).toJS;

  final ws = jsProtocols == null
      ? _JsWebSocket(uri.toString())
      : _JsWebSocket(uri.toString(), jsProtocols);
  ws.binaryType = 'arraybuffer';

  final openCompleter = Completer<void>();
  final wrapper = _WebHermesRawWebSocket(ws, openCompleter);

  try {
    await openCompleter.future.timeout(timeout);
    return wrapper;
  } on TimeoutException catch (e) {
    await wrapper.close(1000, 'connect_timeout');
    throw HermesException(
      status: 0,
      code: 'hermes/ws_timeout',
      message: 'WebSocket connection timed out: ${uri.path}',
      details: e,
    );
  }
}

class _WebHermesRawWebSocket implements HermesRawWebSocket {
  _WebHermesRawWebSocket(this._ws, Completer<void> openCompleter) {
    _ws.onopen = (() {
      if (!openCompleter.isCompleted) {
        openCompleter.complete();
      }
    }).toJS;

    _ws.onmessage = ((_JsMessageEvent event) {
      final data = event.data;
      if (data == null || data.isUndefinedOrNull) return;
      if (data.isA<JSString>()) {
        _controller.add((data as JSString).toDart);
      } else if (data.isA<JSArrayBuffer>()) {
        final buf = (data as JSArrayBuffer).toDart;
        _controller.add(buf.asUint8List());
      } else if (data.isA<JSUint8Array>()) {
        _controller.add((data as JSUint8Array).toDart);
      }
    }).toJS;

    _ws.onerror = ((JSAny? _) {
      if (!openCompleter.isCompleted) {
        openCompleter.completeError(
          const HermesException(
            status: 0,
            code: 'hermes/ws_upgrade_failed',
            message: 'Browser WebSocket connection error',
          ),
        );
      }
    }).toJS;

    _ws.onclose = ((_JsCloseEvent event) {
      _closeCode = event.code;
      _closeReason = event.reason;
      if (!openCompleter.isCompleted) {
        openCompleter.completeError(
          HermesException(
            status: 0,
            code: 'hermes/ws_closed_during_open',
            message:
                'WebSocket closed before opening (code: ${_closeCode ?? 'unknown'})',
          ),
        );
      }
      if (!_doneCompleter.isCompleted) {
        _doneCompleter.complete();
      }
      if (!_controller.isClosed) {
        _controller.close();
      }
    }).toJS;
  }

  final _JsWebSocket _ws;
  final StreamController<Object> _controller = StreamController<Object>.broadcast();
  final Completer<void> _doneCompleter = Completer<void>();
  int? _closeCode;
  String? _closeReason;

  @override
  Stream<Object> get messages => _controller.stream;

  @override
  Future<void> get done => _doneCompleter.future;

  @override
  String? get protocol => _ws.protocol.isEmpty ? null : _ws.protocol;

  @override
  int? get closeCode => _closeCode;

  @override
  String? get closeReason => _closeReason;

  @override
  void sendText(String text) {
    if (_ws.readyState == 1) {
      _ws.send(text.toJS);
    }
  }

  @override
  void sendBinary(Uint8List bytes) {
    if (_ws.readyState == 1) {
      _ws.send(bytes.toJS);
    }
  }

  @override
  Future<void> close([int? code, String? reason]) async {
    try {
      if (code != null && reason != null) {
        _ws.close(code, reason);
      } else if (code != null) {
        _ws.close(code);
      } else {
        _ws.close();
      }
    } catch (_) {}
    if (!_doneCompleter.isCompleted) {
      _doneCompleter.complete();
    }
    if (!_controller.isClosed) {
      await _controller.close();
    }
  }
}
