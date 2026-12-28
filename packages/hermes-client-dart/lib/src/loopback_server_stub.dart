import 'models.dart';

/// Result delivered by [HermesLoopbackCallbackServer].
class HermesLoopbackCallbackResult {
  const HermesLoopbackCallbackResult({
    required this.code,
    required this.state,
  });

  final String code;
  final String state;
}

/// Web/non-IO stub for [HermesLoopbackCallbackServer].
///
/// Browsers cannot bind `127.0.0.1:<port>` listeners; Web clients should use
/// standard popup/redirect flows or token exchange instead.
class HermesLoopbackCallbackServer {
  int get port => throw UnsupportedError('Loopback HTTP server requires dart:io');

  Uri get redirectUri =>
      throw UnsupportedError('Loopback HTTP server requires dart:io');

  bool get isClosed => true;

  static Future<HermesLoopbackCallbackServer> start({
    String callbackPath = '/callback',
  }) async {
    throw const HermesException(
      status: 501,
      code: 'hermes/loopback_unsupported',
      message: 'RFC 8252 loopback server is not supported on Web platforms',
    );
  }

  Future<HermesLoopbackCallbackResult> waitForCallback({
    required String expectedState,
    Duration timeout = const Duration(minutes: 5),
    bool failOnStateMismatch = false,
    Future<void>? cancelSignal,
    String? returnAppUri,
  }) async {
    throw const HermesException(
      status: 501,
      code: 'hermes/loopback_unsupported',
      message: 'RFC 8252 loopback server is not supported on Web platforms',
    );
  }

  Future<void> close() async {}
}
