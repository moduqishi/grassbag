import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';

import 'agent_kernel_client.dart';
import 'models.dart';
import 'raw_ws.dart';
import 'vanilla_mux.dart';

/// Web/non-IO stub transport so GrassBag Flutter Web preview compiles seamlessly.
class GbridgeHttpTransport {
  GbridgeHttpTransport(
    this.endpoint, {
    Duration? timeout,
    bool allowBadCertificates = false,
    void Function(String cookieHeader)? onCookieUpdated,
  }) : _onCookieUpdated = onCookieUpdated,
       _activePairCode = endpoint.pairCode;

  static const int defaultMaxJsonBytes = 16 * 1024 * 1024;
  static const int defaultMaxBytes = 64 * 1024 * 1024;

  final HostEndpoint endpoint;
  void Function(String cookieHeader)? _onCookieUpdated;
  String? _activePairCode;

  String? get cookieHeader => null;
  String? get activePairCode => _activePairCode;
  String? get lastAuthErrorCode => null;
  void Function(String cookieHeader)? get onCookieUpdated => _onCookieUpdated;
  void setOnCookieUpdated(void Function(String cookieHeader)? callback) {
    _onCookieUpdated = callback;
  }

  void clearPairCode() {
    _activePairCode = null;
  }

  Map<String, String> buildAuthHeaders() => const <String, String>{};
  void setCookieHeader(String? cookie) {}
  void evictDshAuthCookies() {}
  void resetConnectionPool() {}

  Future<bool> exchangeAuthToken([String? tokenOverride]) async => false;

  Future<String?> probeDshSseVersion({Duration timeout = const Duration(seconds: 4)}) async => null;

  Future<GbridgeRawWebSocket> openRawWebSocket(String path) async {
    throw const GbridgeException(
      status: 503,
      code: 'gbridge/web_preview_only',
      message: 'WebSocket transport is disabled in stub mode.',
    );
  }

  Future<Map<String, dynamic>> requestJson(
    String method,
    String path, {
    Map<String, String>? query,
    Object? body,
    bool retryAuth = true,
    int reloadRetryAttempt = 0,
  }) async {
    throw const GbridgeException(
      status: 503,
      code: 'gbridge/web_preview_only',
      message: 'Direct socket transport is disabled in Flutter Web preview mode.',
    );
  }

  Future<Map<String, dynamic>> requestJsonCancellable(
    String method,
    String path, {
    Map<String, String>? query,
    Object? body,
    bool retryAuth = true,
    int reloadRetryAttempt = 0,
    Future<void>? cancelSignal,
  }) async {
    throw const GbridgeException(
      status: 503,
      code: 'gbridge/web_preview_only',
      message: 'Direct socket transport is disabled in Flutter Web preview mode.',
    );
  }

  Future<Uint8List> requestBytes(
    String method,
    String path, {
    Map<String, String>? query,
    Uint8List? bodyBytes,
    String? contentType,
    int maxBytes = defaultMaxBytes,
    bool retryAuth = true,
    int reloadRetryAttempt = 0,
  }) async {
    throw const GbridgeException(
      status: 503,
      code: 'gbridge/web_preview_only',
      message: 'Direct socket transport is disabled in Flutter Web preview mode.',
    );
  }

  Future<int> downloadToSink(
    String method,
    String path,
    Sink<List<int>> sink, {
    Map<String, String>? query,
    Uint8List? bodyBytes,
    String? contentType,
    int? maxBytes,
    Future<void>? cancelSignal,
    void Function(int received, int? total)? onProgress,
    bool retryAuth = true,
    int reloadRetryAttempt = 0,
    bool closeSink = false,
  }) async {
    throw const GbridgeException(
      status: 503,
      code: 'gbridge/web_preview_only',
      message: 'Direct socket transport is disabled in Flutter Web preview mode.',
    );
  }

  Future<PreviewHttpResult> requestPreview(
    String method,
    String path, {
    Map<String, String>? query,
    String? rawQuery,
    Uint8List? bodyBytes,
    String? contentType,
    int maxBytes = defaultMaxBytes,
    bool retryAuth = true,
    int reloadRetryAttempt = 0,
  }) async {
    throw const GbridgeException(
      status: 503,
      code: 'gbridge/web_preview_only',
      message: 'Direct socket transport is disabled in Flutter Web preview mode.',
    );
  }

  void close({bool force = false}) {}
}

class GbridgeStreamClient implements AgentKernelStream {
  GbridgeStreamClient(
    this.transport, {
    this.wsPath = '/gbridge/v1/stream',
    this.clientId = 'grassbag-web',
    this.coalesceMs = 16,
    this.toolOutputCoalesceMs = 100,
    this.autoReconnect = true,
    math.Random? reconnectRandom,
  });

  final GbridgeHttpTransport transport;
  final String wsPath;
  final String clientId;
  final int coalesceMs;
  final int toolOutputCoalesceMs;
  final bool autoReconnect;

  final _framesController = StreamController<StreamFrame>.broadcast();
  final _phaseController = StreamController<ConnectionPhase>.broadcast();
  final _welcomeController = StreamController<WelcomeInfo>.broadcast();

  Stream<StreamFrame> get frames => _framesController.stream;
  Stream<ConnectionPhase> get phases => _phaseController.stream;
  Stream<WelcomeInfo> get welcomes => _welcomeController.stream;
  ConnectionPhase get phase => ConnectionPhase.disconnected;
  WelcomeInfo? get lastWelcome => null;
  int get lastSeq => 0;
  int get reconnectAttempt => 0;

  void attachVanillaMux(VanillaDshMuxEngine? engine) {}

  Future<WelcomeInfo> connect() async {
    throw const GbridgeException(
      status: 503,
      code: 'gbridge/web_preview_only',
      message: 'WebSocket transport is disabled in Flutter Web preview mode.',
    );
  }

  void subscribe(String channel, {bool force = false}) {}
  void unsubscribe(String channel) {}
  void sendTerminalInput(String terminalId, String data) {}
  void sendTerminalResize(String terminalId, int cols, int rows) {}
  void sendPing([String? id]) {}
  void pauseReconnect() {}
  void resumeReconnect() {}
  void reconnectNow() {}
  Future<bool> checkLiveness({
    Duration timeout = const Duration(seconds: 3),
    bool force = false,
  }) async =>
      false;
  Future<void> disconnect() async {}

  Future<void> dispose() async {
    await _framesController.close();
    await _phaseController.close();
    await _welcomeController.close();
  }
}
