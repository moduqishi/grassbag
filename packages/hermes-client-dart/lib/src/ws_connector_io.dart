import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'models.dart';
import 'transport_common.dart';
import 'transport_io.dart';
import 'ws_connector_common.dart';

/// Connects a `dart:io` WebSocket inheriting per-host TLS self-signed / TOFU
/// certificate policy from [transport] when available.
Future<HermesRawWebSocket> connectHermesWebSocket(
  Uri uri, {
  Iterable<String>? protocols,
  Map<String, dynamic>? headers,
  HermesHttpTransport? transport,
  Duration timeout = const Duration(seconds: 15),
}) async {
  try {
    final customClient =
        transport is HermesIoHttpTransport ? transport.rawHttpClient : null;
    final socket = await WebSocket.connect(
      uri.toString(),
      protocols: protocols,
      headers: headers,
      customClient: customClient,
    ).timeout(timeout);
    return _IoHermesRawWebSocket(socket);
  } on TimeoutException catch (e) {
    throw HermesException(
      status: 0,
      code: 'hermes/ws_timeout',
      message: 'WebSocket connection timed out: ${uri.path}',
      details: e,
    );
  } on HandshakeException catch (e) {
    throw HermesException(
      status: 0,
      code: 'hermes/tls_error',
      message: 'WebSocket TLS handshake failed: ${e.message}',
      details: e,
    );
  } on WebSocketException catch (e) {
    throw HermesException(
      status: 0,
      code: 'hermes/ws_upgrade_failed',
      message: 'WebSocket upgrade failed: ${e.message}',
      details: e,
    );
  } on SocketException catch (e) {
    throw HermesException(
      status: 0,
      code: 'hermes/network_error',
      message: 'WebSocket network error: ${e.message}',
      details: e,
    );
  }
}

class _IoHermesRawWebSocket implements HermesRawWebSocket {
  _IoHermesRawWebSocket(this._socket) {
    _sub = _socket.listen(
      (dynamic event) {
        if (event is String) {
          _controller.add(event);
        } else if (event is Uint8List) {
          _controller.add(event);
        } else if (event is List<int>) {
          _controller.add(Uint8List.fromList(event));
        }
      },
      onError: (Object error, StackTrace st) {
        if (!_controller.isClosed) {
          _controller.addError(error, st);
        }
      },
      onDone: () {
        if (!_doneCompleter.isCompleted) {
          _doneCompleter.complete();
        }
        if (!_controller.isClosed) {
          _controller.close();
        }
      },
      cancelOnError: false,
    );
  }

  final WebSocket _socket;
  final StreamController<Object> _controller = StreamController<Object>.broadcast();
  final Completer<void> _doneCompleter = Completer<void>();
  late final StreamSubscription<dynamic> _sub;

  @override
  Stream<Object> get messages => _controller.stream;

  @override
  Future<void> get done => _doneCompleter.future;

  @override
  String? get protocol => _socket.protocol;

  @override
  int? get closeCode => _socket.closeCode;

  @override
  String? get closeReason => _socket.closeReason;

  @override
  void sendText(String text) {
    if (_socket.readyState == WebSocket.open) {
      _socket.add(text);
    }
  }

  @override
  void sendBinary(Uint8List bytes) {
    if (_socket.readyState == WebSocket.open) {
      _socket.add(bytes);
    }
  }

  @override
  Future<void> close([int? code, String? reason]) async {
    try {
      await _socket.close(code, reason);
    } catch (_) {}
    try {
      await _sub.cancel();
    } catch (_) {}
    if (!_doneCompleter.isCompleted) {
      _doneCompleter.complete();
    }
    if (!_controller.isClosed) {
      await _controller.close();
    }
  }
}
