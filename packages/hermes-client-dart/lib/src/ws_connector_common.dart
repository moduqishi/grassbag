import 'dart:async';
import 'dart:typed_data';

/// Cross-platform raw WebSocket connection abstraction supporting both UTF-8
/// text frames (JSON-RPC 2.0, host terminal, STT/TTS control) and binary frames
/// (Int16 PCM audio, Bot Screen Display RFB).
abstract class HermesRawWebSocket {
  /// Broadcast or single-subscription stream of incoming frames:
  /// - `String` for text frames
  /// - `Uint8List` for binary frames
  Stream<Object> get messages;

  /// Completes when the underlying socket closes.
  Future<void> get done;

  /// Negotiated WebSocket subprotocol, if any.
  String? get protocol;

  /// WebSocket close code once closed, if reported.
  int? get closeCode;

  /// WebSocket close reason once closed, if reported.
  String? get closeReason;

  /// Sends a UTF-8 text frame.
  void sendText(String text);

  /// Sends a binary frame.
  void sendBinary(Uint8List bytes);

  /// Gracefully closes the WebSocket.
  Future<void> close([int? code, String? reason]);
}
