import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'crypto_utils.dart';
import 'models.dart';

/// Result delivered by [HermesLoopbackCallbackServer] once the browser redirects
/// back to `http://127.0.0.1:<port>/callback?code=...&state=...`.
class HermesLoopbackCallbackResult {
  const HermesLoopbackCallbackResult({
    required this.code,
    required this.state,
  });

  final String code;
  final String state;
}

/// Ephemeral RFC 8252 loopback HTTP callback server (`127.0.0.1:0`) for native
/// browser login against Hermes Gateway (`/auth/native/authorize`) or Nous Portal.
///
/// Validates `state` in constant time to block CSRF, serves a clean bilingual
/// completion page, and always closes the listening socket on completion or timeout.
class HermesLoopbackCallbackServer {
  HermesLoopbackCallbackServer._(this._server, this.callbackPath);

  final HttpServer _server;
  final String callbackPath;
  bool _closed = false;

  int get port => _server.port;

  Uri get redirectUri => Uri(
        scheme: 'http',
        host: '127.0.0.1',
        port: _server.port,
        path: callbackPath,
      );

  bool get isClosed => _closed;

  static Future<HermesLoopbackCallbackServer> start({
    String callbackPath = '/callback',
  }) async {
    final normalizedPath =
        callbackPath.startsWith('/') ? callbackPath : '/$callbackPath';
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    return HermesLoopbackCallbackServer._(server, normalizedPath);
  }

  /// Waits for a valid callback matching [expectedState], rejecting forged states
  /// and automatically shutting down the socket on completion or [timeout].
  Future<HermesLoopbackCallbackResult> waitForCallback({
    required String expectedState,
    Duration timeout = const Duration(minutes: 3),
    bool failOnStateMismatch = true,
  }) async {
    if (_closed) {
      throw const HermesException(
        status: 0,
        code: 'hermes/loopback_closed',
        message: 'Loopback callback server is already closed',
      );
    }

    final completer = Completer<HermesLoopbackCallbackResult>();
    late final StreamSubscription<HttpRequest> sub;
    Timer? timer;

    var finishing = false;

    Future<void> finishError(HermesException err) async {
      if (finishing) return;
      finishing = true;
      timer?.cancel();
      try {
        await sub.cancel();
      } catch (_) {}
      await close();
      if (!completer.isCompleted) {
        completer.completeError(err);
      }
    }

    Future<void> finishSuccess(HermesLoopbackCallbackResult result) async {
      if (finishing) return;
      finishing = true;
      timer?.cancel();
      try {
        await sub.cancel();
      } catch (_) {}
      await close();
      if (!completer.isCompleted) {
        completer.complete(result);
      }
    }

    timer = Timer(timeout, () {
      unawaited(finishError(const HermesException(
        status: 408,
        code: 'hermes/browser_login_timeout',
        message: 'Browser login timed out waiting for loopback callback',
      )));
    });

    sub = _server.listen((HttpRequest req) async {
      try {
        if (req.uri.path != callbackPath) {
          req.response.statusCode = HttpStatus.notFound;
          req.response.headers.contentType = ContentType.text;
          req.response.write('Not found');
          await req.response.close();
          return;
        }

        final error = req.uri.queryParameters['error']?.trim();
        final errorDesc = req.uri.queryParameters['error_description']?.trim();
        if (error != null && error.isNotEmpty) {
          await _writeHtml(
            req.response,
            HttpStatus.badRequest,
            title: '登录未完成 / Sign-in Cancelled',
            body:
                '授权未通过：$error${errorDesc != null && errorDesc.isNotEmpty ? ' ($errorDesc)' : ''}。请返回 GrassBag 重试。',
          );
          await finishError(HermesException(
            status: 400,
            code: 'hermes/oauth_error',
            message: errorDesc?.isNotEmpty == true ? '$error: $errorDesc' : error,
          ));
          return;
        }

        final code = req.uri.queryParameters['code']?.trim() ?? '';
        final state = req.uri.queryParameters['state']?.trim() ?? '';
        if (code.isEmpty) {
          await _writeHtml(
            req.response,
            HttpStatus.badRequest,
            title: '缺少授权码 / Missing Code',
            body: '回调请求缺少 authorization code，请返回 GrassBag 重新发起登录。',
          );
          if (failOnStateMismatch) {
            await finishError(const HermesException(
              status: 400,
              code: 'hermes/missing_auth_code',
              message: 'Loopback callback missing authorization code',
            ));
          }
          return;
        }

        if (state.isEmpty || !constantTimeEquals(state, expectedState)) {
          await _writeHtml(
            req.response,
            HttpStatus.badRequest,
            title: '安全校验失败 / State Mismatch',
            body: '检测到无效或已过期的登录状态（CSRF state mismatch），已拦截本次回调。',
          );
          if (failOnStateMismatch) {
            await finishError(const HermesException(
              status: 400,
              code: 'hermes/state_mismatch',
              message: 'Loopback callback state mismatch (possible CSRF)',
            ));
          }
          return;
        }

        await _writeHtml(
          req.response,
          HttpStatus.ok,
          title: '登录成功 / Sign-in Complete',
          body: '已安全完成 Hermes 授权，你现在可以关闭此页面并返回 GrassBag。',
        );
        await finishSuccess(HermesLoopbackCallbackResult(code: code, state: state));
      } catch (e) {
        await finishError(HermesException(
          status: 500,
          code: 'hermes/loopback_error',
          message: 'Loopback callback handler error: $e',
          details: e,
        ));
      }
    });

    return completer.future;
  }

  Future<void> _writeHtml(
    HttpResponse response,
    int statusCode, {
    required String title,
    required String body,
  }) async {
    response.statusCode = statusCode;
    response.headers.contentType = ContentType.html;
    response.headers.set('Cache-Control', 'no-store');
    final escapedTitle = const HtmlEscape().convert(title);
    final escapedBody = const HtmlEscape().convert(body);
    response.write('''<!doctype html>
<html lang="zh-CN">
<head>
  <meta charset="utf-8" />
  <meta name="viewport" content="width=device-width,initial-scale=1" />
  <title>$escapedTitle</title>
  <style>
    body{font-family:-apple-system,BlinkMacSystemFont,Segoe UI,Roboto,sans-serif;display:flex;align-items:center;justify-content:center;min-height:100vh;margin:0;background:#0e141b;color:#f3f6fa}
    .card{max-width:420px;padding:28px 32px;border-radius:20px;background:rgba(255,255,255,0.06);border:1px solid rgba(255,255,255,0.14);text-align:center}
    h1{font-size:19px;margin:0 0 10px}
    p{font-size:14px;line-height:1.55;margin:0;color:#c2ccd8}
  </style>
</head>
<body>
  <div class="card">
    <h1>$escapedTitle</h1>
    <p>$escapedBody</p>
  </div>
</body>
</html>''');
    await response.close();
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    await _server.close(force: true);
  }
}
