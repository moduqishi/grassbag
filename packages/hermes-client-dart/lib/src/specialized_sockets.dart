import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:meta/meta.dart';

import 'auth.dart';
import 'gateway_socket.dart';
import 'models.dart';
import 'transport.dart';
import 'ws_connector.dart';

// -----------------------------------------------------------------------------
// 1. Host Terminal WebSocket (/api/host-terminal)
// -----------------------------------------------------------------------------

@immutable
class HermesTerminalEvent {
  const HermesTerminalEvent({
    required this.type,
    this.data,
    this.sessionId,
    this.exitCode,
    this.error,
    this.raw = const <String, dynamic>{},
  });

  final String type;
  final String? data;
  final String? sessionId;
  final int? exitCode;
  final String? error;
  final Map<String, dynamic> raw;
}

/// Interactive remote PTY terminal channel (`WS /api/host-terminal`).
///
/// SECURITY RULE: Hermes Gateway forbids `?token=` on `/api/host-terminal`.
/// This client ALWAYS mints a single-use `socket=host-terminal` ticket via
/// `POST /api/webapp/socket-ticket` before upgrading.
class HermesHostTerminalSocket {
  HermesHostTerminalSocket._(this._socket) {
    _sub = _socket.messages.listen(
      (frame) {
        if (frame is String) {
          _handleTextFrame(frame);
        } else if (frame is Uint8List) {
          _controller.add(HermesTerminalEvent(
            type: 'output',
            data: utf8.decode(frame, allowMalformed: true),
          ));
        }
      },
      onError: (Object err, StackTrace st) {
        if (!_controller.isClosed) _controller.addError(err, st);
      },
      onDone: () {
        if (!_controller.isClosed) _controller.close();
      },
    );
  }

  final HermesRawWebSocket _socket;
  final StreamController<HermesTerminalEvent> _controller =
      StreamController<HermesTerminalEvent>.broadcast();
  late final StreamSubscription<Object> _sub;
  String? _sessionId;

  String? get sessionId => _sessionId;
  Stream<HermesTerminalEvent> get events => _controller.stream;
  Future<void> get done => _socket.done;

  /// Connects to `/api/host-terminal` using a freshly minted `host-terminal` ticket.
  /// Pass [sessionId] within 120s of disconnect to resume an existing PTY session.
  static Future<HermesHostTerminalSocket> connect({
    required HermesHttpTransport transport,
    required HermesAuthManager authManager,
    String? sessionId,
    String? cwd,
    String? profile,
    bool useSubprotocolTicket = false,
    Duration timeout = const Duration(seconds: 15),
  }) async {
    final ticket = await authManager.mintSocketTicket(
      socket: 'host-terminal',
      profile: profile,
    );
    final query = <String, String>{
      if (!useSubprotocolTicket) 'ticket': ticket.ticket,
      if (sessionId != null && sessionId.isNotEmpty) 'session_id': sessionId,
      if (cwd != null && cwd.isNotEmpty) 'cwd': cwd,
    };
    final protocols = useSubprotocolTicket
        ? <String>['hermes-gateway-v1', 'hermes-gateway-ticket.${ticket.ticket}']
        : null;
    final uri = transport.endpoint.resolveWsUri('/api/host-terminal', query);
    final socket = await connectHermesWebSocket(
      uri,
      protocols: protocols,
      transport: transport,
      timeout: timeout,
    );
    return HermesHostTerminalSocket._(socket);
  }

  void _handleTextFrame(String text) {
    try {
      final decoded = jsonDecode(text);
      if (decoded is Map) {
        final map = asJsonMap(decoded);
        final type = map['type']?.toString() ?? 'output';
        final sid = asNonEmptyString(map['session_id']);
        if (sid != null) _sessionId = sid;
        _controller.add(HermesTerminalEvent(
          type: type,
          data: map['data']?.toString(),
          sessionId: sid ?? _sessionId,
          exitCode: asIntOrNull(map['exit_code'] ?? map['code']),
          error: asNonEmptyString(map['error'] ?? map['message']),
          raw: Map<String, dynamic>.unmodifiable(map),
        ));
        return;
      }
    } catch (_) {
      // Plain text terminal output
    }
    _controller.add(HermesTerminalEvent(type: 'output', data: text));
  }

  /// Sends raw keyboard input to the remote PTY.
  void sendInput(String data) {
    _socket.sendText(jsonEncode(<String, dynamic>{
      'type': 'input',
      'data': data,
    }));
  }

  /// Sends raw unframed bytes/text (for gateways accepting direct stdin text).
  void sendRawText(String text) => _socket.sendText(text);

  /// Resizes the remote PTY window.
  void resize({required int cols, required int rows}) {
    _socket.sendText(jsonEncode(<String, dynamic>{
      'type': 'resize',
      'cols': cols,
      'rows': rows,
    }));
  }

  void ping() {
    _socket.sendText(jsonEncode(const <String, dynamic>{'type': 'ping'}));
  }

  Future<void> close([int? code, String? reason]) async {
    await _socket.close(code, reason);
    await _sub.cancel();
    if (!_controller.isClosed) await _controller.close();
  }
}

// -----------------------------------------------------------------------------
// 2. Streaming STT WebSocket (/api/audio/transcribe-stream)
// -----------------------------------------------------------------------------

@immutable
class HermesTranscribeEvent {
  const HermesTranscribeEvent({
    required this.type,
    this.text,
    this.isFinal = false,
    this.error,
    this.raw = const <String, dynamic>{},
  });

  final String type;
  final String? text;
  final bool isFinal;
  final String? error;
  final Map<String, dynamic> raw;
}

/// Real-time streaming Speech-to-Text WebSocket (`WS /api/audio/transcribe-stream`).
///
/// Protocol:
/// 1. Send `start(sampleRate: 16000, channels: 1)` JSON control frame;
/// 2. Stream binary little-endian Int16 PCM chunks via `sendPcm(bytes)`;
/// 3. Send `commit()` or `stop()` to finalize;
/// 4. Receive `ready`, `partial`, `final`, and `error` events.
class HermesTranscribeStreamSocket {
  HermesTranscribeStreamSocket._(this._socket) {
    _sub = _socket.messages.listen(
      (frame) {
        if (frame is! String) return;
        try {
          final map = asJsonMap(jsonDecode(frame));
          final type = map['type']?.toString() ?? 'unknown';
          _controller.add(HermesTranscribeEvent(
            type: type,
            text: asNonEmptyString(map['text'] ?? map['transcript']),
            isFinal: type == 'final' || map['is_final'] == true,
            error: asNonEmptyString(map['error'] ?? map['message']),
            raw: Map<String, dynamic>.unmodifiable(map),
          ));
        } catch (_) {}
      },
      onError: (Object err, StackTrace st) {
        if (!_controller.isClosed) _controller.addError(err, st);
      },
      onDone: () {
        if (!_controller.isClosed) _controller.close();
      },
    );
  }

  final HermesRawWebSocket _socket;
  final StreamController<HermesTranscribeEvent> _controller =
      StreamController<HermesTranscribeEvent>.broadcast();
  late final StreamSubscription<Object> _sub;

  Stream<HermesTranscribeEvent> get events => _controller.stream;
  Future<void> get done => _socket.done;

  static Future<HermesTranscribeStreamSocket> connect({
    required HermesHttpTransport transport,
    required HermesAuthManager authManager,
    String? profile,
    Duration timeout = const Duration(seconds: 15),
  }) async {
    final query = <String, String>{};
    if (authManager.credentials.isAuthenticated) {
      final ticket = await authManager.mintSocketTicket(
        socket: 'transcribe-stream',
        profile: profile,
      );
      query['ticket'] = ticket.ticket;
    }
    final uri =
        transport.endpoint.resolveWsUri('/api/audio/transcribe-stream', query);
    final socket = await connectHermesWebSocket(
      uri,
      transport: transport,
      timeout: timeout,
    );
    return HermesTranscribeStreamSocket._(socket);
  }

  void start({
    int sampleRate = 16000,
    int channels = 1,
    String? language,
  }) {
    _socket.sendText(jsonEncode(<String, dynamic>{
      'type': 'start',
      'sample_rate': sampleRate,
      'channels': channels,
      if (language != null && language.isNotEmpty) 'language': language,
    }));
  }

  /// Sends little-endian Int16 PCM audio samples.
  void sendPcm(Uint8List pcmBytes) => _socket.sendBinary(pcmBytes);

  void commit() {
    _socket.sendText(jsonEncode(const <String, dynamic>{'type': 'commit'}));
  }

  void stop() {
    _socket.sendText(jsonEncode(const <String, dynamic>{'type': 'stop'}));
  }

  Future<void> close([int? code, String? reason]) async {
    await _socket.close(code, reason);
    await _sub.cancel();
    if (!_controller.isClosed) await _controller.close();
  }
}

// -----------------------------------------------------------------------------
// 3. Streaming TTS WebSocket (/api/audio/speak-stream)
// -----------------------------------------------------------------------------

@immutable
class HermesSpeakEvent {
  const HermesSpeakEvent({
    required this.type,
    this.utteranceId,
    this.pcmBytes,
    this.sampleRate,
    this.channels,
    this.error,
    this.raw = const <String, dynamic>{},
  });

  final String type;
  final String? utteranceId;
  final Uint8List? pcmBytes;
  final int? sampleRate;
  final int? channels;
  final String? error;
  final Map<String, dynamic> raw;
}

/// Real-time streaming Text-to-Speech WebSocket (`WS /api/audio/speak-stream`).
class HermesSpeakStreamSocket {
  HermesSpeakStreamSocket._(this._socket) {
    _sub = _socket.messages.listen(
      (frame) {
        if (frame is Uint8List) {
          _controller.add(HermesSpeakEvent(
            type: 'audio_chunk',
            pcmBytes: frame,
          ));
        } else if (frame is String) {
          try {
            final map = asJsonMap(jsonDecode(frame));
            final type = map['type']?.toString() ?? 'unknown';
            _controller.add(HermesSpeakEvent(
              type: type,
              utteranceId: asNonEmptyString(map['utterance_id']),
              sampleRate: asIntOrNull(map['sample_rate']),
              channels: asIntOrNull(map['channels']),
              error: asNonEmptyString(map['error'] ?? map['message']),
              raw: Map<String, dynamic>.unmodifiable(map),
            ));
          } catch (_) {}
        }
      },
      onError: (Object err, StackTrace st) {
        if (!_controller.isClosed) _controller.addError(err, st);
      },
      onDone: () {
        if (!_controller.isClosed) _controller.close();
      },
    );
  }

  final HermesRawWebSocket _socket;
  final StreamController<HermesSpeakEvent> _controller =
      StreamController<HermesSpeakEvent>.broadcast();
  late final StreamSubscription<Object> _sub;

  Stream<HermesSpeakEvent> get events => _controller.stream;
  Future<void> get done => _socket.done;

  static Future<HermesSpeakStreamSocket> connect({
    required HermesHttpTransport transport,
    required HermesAuthManager authManager,
    String? profile,
    Duration timeout = const Duration(seconds: 15),
  }) async {
    final query = <String, String>{};
    if (authManager.credentials.isAuthenticated) {
      final ticket = await authManager.mintSocketTicket(
        socket: 'speak-stream',
        profile: profile,
      );
      query['ticket'] = ticket.ticket;
    }
    final uri =
        transport.endpoint.resolveWsUri('/api/audio/speak-stream', query);
    final socket = await connectHermesWebSocket(
      uri,
      transport: transport,
      timeout: timeout,
    );
    return HermesSpeakStreamSocket._(socket);
  }

  void speak(
    String text, {
    String? utteranceId,
    String? voice,
  }) {
    _socket.sendText(jsonEncode(<String, dynamic>{
      'type': 'speak',
      'text': text,
      if (utteranceId != null) 'utterance_id': utteranceId,
      if (voice != null) 'voice': voice,
    }));
  }

  void cancel({String? utteranceId}) {
    _socket.sendText(jsonEncode(<String, dynamic>{
      'type': 'cancel',
      if (utteranceId != null) 'utterance_id': utteranceId,
    }));
  }

  void stop() {
    _socket.sendText(jsonEncode(const <String, dynamic>{'type': 'stop'}));
  }

  Future<void> close([int? code, String? reason]) async {
    await _socket.close(code, reason);
    await _sub.cancel();
    if (!_controller.isClosed) await _controller.close();
  }
}

// -----------------------------------------------------------------------------
// 4. Bot Screen Display RFB/VNC WebSocket (/api/display/ws)
// -----------------------------------------------------------------------------

/// Bot Screen Display live viewer channel (`WS /api/display/ws`).
///
/// Acquires a `display_ticket` + `viewer_id` via `display.observe` RPC on the
/// main `/api/ws` gateway socket, then connects `/api/display/ws?display_ticket=...`
/// for binary RFB frames and interactive lease control.
class HermesDisplaySocket {
  HermesDisplaySocket._({
    required HermesRawWebSocket socket,
    required HermesGatewaySocket gateway,
    required this.viewerId,
    required this.displayTicket,
    this.observeMeta = const <String, dynamic>{},
  })  : _socket = socket,
        _gateway = gateway {
    _sub = _socket.messages.listen(
      (frame) {
        if (frame is Uint8List) {
          _rfbController.add(frame);
        } else if (frame is String) {
          try {
            _controlController.add(asJsonMap(jsonDecode(frame)));
          } catch (_) {}
        }
      },
      onError: (Object err, StackTrace st) {
        if (!_rfbController.isClosed) _rfbController.addError(err, st);
      },
      onDone: () {
        if (!_rfbController.isClosed) _rfbController.close();
        if (!_controlController.isClosed) _controlController.close();
      },
    );
  }

  final HermesRawWebSocket _socket;
  final HermesGatewaySocket _gateway;
  final String viewerId;
  final String displayTicket;
  final Map<String, dynamic> observeMeta;

  final StreamController<Uint8List> _rfbController =
      StreamController<Uint8List>.broadcast();
  final StreamController<Map<String, dynamic>> _controlController =
      StreamController<Map<String, dynamic>>.broadcast();
  late final StreamSubscription<Object> _sub;

  Stream<Uint8List> get rfbFrames => _rfbController.stream;
  Stream<Map<String, dynamic>> get controlEvents => _controlController.stream;
  Future<void> get done => _socket.done;

  /// Calls `display.observe` RPC on [gateway] to obtain a `display_ticket`
  /// and opens `WS /api/display/ws?display_ticket=...`.
  static Future<HermesDisplaySocket> observeAndConnect({
    required HermesHttpTransport transport,
    required HermesGatewaySocket gateway,
    String? sessionId,
    Duration timeout = const Duration(seconds: 15),
  }) async {
    final res = await gateway.requestMap('display.observe', <String, dynamic>{
      if (sessionId != null) 'session_id': sessionId,
    });
    final ticket = asNonEmptyString(res['display_ticket'] ?? res['ticket']);
    final viewerId = asNonEmptyString(res['viewer_id']) ?? '';
    if (ticket == null) {
      throw const HermesException(
        status: 502,
        code: 'hermes/missing_display_ticket',
        message: 'display.observe RPC did not return a display_ticket',
      );
    }
    final uri = transport.endpoint.resolveWsUri(
      '/api/display/ws',
      <String, String>{'display_ticket': ticket},
    );
    final socket = await connectHermesWebSocket(
      uri,
      transport: transport,
      timeout: timeout,
    );
    return HermesDisplaySocket._(
      socket: socket,
      gateway: gateway,
      viewerId: viewerId,
      displayTicket: ticket,
      observeMeta: Map<String, dynamic>.unmodifiable(res),
    );
  }

  /// Sends a raw RFB/VNC binary frame (pointer, key, framebuffer update request).
  void sendRfb(Uint8List bytes) => _socket.sendBinary(bytes);

  /// Acquires interactive keyboard/mouse control lease for this viewer.
  Future<Map<String, dynamic>> acquireLease({int? ttlSeconds}) =>
      _gateway.requestMap('display.lease.acquire', <String, dynamic>{
        'viewer_id': viewerId,
        if (ttlSeconds != null) 'ttl_seconds': ttlSeconds,
      });

  /// Releases interactive control lease back to the agent.
  Future<Map<String, dynamic>> releaseLease() =>
      _gateway.requestMap('display.lease.release', <String, dynamic>{
        'viewer_id': viewerId,
      });

  Future<void> close([int? code, String? reason]) async {
    await _socket.close(code, reason);
    await _sub.cancel();
    if (!_rfbController.isClosed) await _rfbController.close();
    if (!_controlController.isClosed) await _controlController.close();
  }
}
