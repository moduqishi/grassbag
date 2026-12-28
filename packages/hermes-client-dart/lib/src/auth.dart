import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:meta/meta.dart';

import 'crypto_utils.dart';
import 'loopback_server.dart';
import 'models.dart';
import 'transport.dart';

/// Generated RFC 7636 PKCE verifier/challenge + CSRF state tuple.
@immutable
class HermesPkcePair {
  const HermesPkcePair({
    required this.codeVerifier,
    required this.codeChallenge,
    required this.state,
    this.codeChallengeMethod = 'S256',
  });

  factory HermesPkcePair.generate({math.Random? random}) {
    final verifier = generateSecureRandomBase64Url(byteLength: 32, random: random);
    final challenge = computePkceS256Challenge(verifier);
    final state = generateSecureRandomBase64Url(byteLength: 32, random: random);
    return HermesPkcePair(
      codeVerifier: verifier,
      codeChallenge: challenge,
      state: state,
    );
  }

  final String codeVerifier;
  final String codeChallenge;
  final String state;
  final String codeChallengeMethod;
}

/// Complete remote Hermes Gateway authentication engine:
/// 1. Headless Native Password Login (3-step RFC 8252 PKCE Broker, zero WebView)
///    + legacy Cookie fallback when gateway lacks `native_pkce`;
/// 2. Browser Login (RFC 8252 Native PKCE Broker + loopback callback server);
/// 3. Deployment Session Token (`Authorization: Bearer` or `X-Hermes-Session-Token`);
/// 4. Singleflight Refresh Token mutex (serializes concurrent 401 refreshes so
///    Nous Portal 24h rotating RT reuse detection is NEVER triggered!);
/// 5. Single-device logout (`POST /auth/native/logout` with `login_id`);
/// 6. One-time WebSocket ticket minting (`/api/auth/ws-ticket` & `/api/webapp/socket-ticket`).
class HermesAuthManager {
  HermesAuthManager(
    this._transport, {
    HermesTokenBundle initialCredentials = const HermesTokenBundle.none(),
    this.onCredentialsChanged,
    this.onAuthRevoked,
    math.Random? random,
  })  : _credentials = initialCredentials,
        _random = random {
    _transport.credentialsProvider = () => _credentials;
    _transport.onUnauthorizedRefresh = tryRefreshOnUnauthorized;
  }

  final HermesHttpTransport _transport;
  final void Function(HermesTokenBundle bundle)? onCredentialsChanged;
  final void Function(HermesException error)? onAuthRevoked;
  final math.Random? _random;

  HermesTokenBundle _credentials;
  Future<HermesTokenBundle>? _inFlightRefresh;

  HermesTokenBundle get credentials => _credentials;

  void setCredentials(HermesTokenBundle next, {bool notify = true}) {
    _credentials = next;
    if (notify) {
      onCredentialsChanged?.call(next);
    }
  }

  void clearCredentials({bool notify = true}) {
    _credentials = const HermesTokenBundle.none();
    if (notify) {
      onCredentialsChanged?.call(_credentials);
    }
  }

  // ---------------------------------------------------------------------------
  // 1. Headless Native Password Login (3-step RFC 8252 PKCE Broker)
  // ---------------------------------------------------------------------------

  /// Performs headless native username/password authentication via Hermes Gateway's
  /// 3-step RFC 8252 PKCE Broker — zero WebView, zero local listening port!
  ///
  /// - Step 1: `GET /auth/native/authorize?...&redirect_uri=http://127.0.0.1:1/callback`
  ///   with `followRedirects: false`, collecting all `Set-Cookie` PKCE pairs.
  /// - Step 2: `POST /auth/password-login` forwarding Step 1 Cookie + JSON credentials
  ///   (never spoofing `Origin` / `Sec-Fetch-Site`), verifying returned `state` in
  ///   constant time and extracting `code`.
  /// - Step 3: `POST /auth/native/token` redeeming `code` + `code_verifier` for
  ///   persistent first-class Bearer AT/RT + `X-Hermes-Login-Id`.
  Future<HermesTokenBundle> loginWithPasswordNative({
    required String username,
    required String password,
    String provider = 'basic',
    String loopbackRedirectUri = 'http://127.0.0.1:1/callback',
  }) async {
    final pkce = HermesPkcePair.generate(random: _random);

    // Step 1: GET /auth/native/authorize without following 302
    var step1 = await _transport.sendRaw(
      method: 'GET',
      path: '/auth/native/authorize',
      query: <String, String>{
        'provider': provider,
        'code_challenge': pkce.codeChallenge,
        'code_challenge_method': pkce.codeChallengeMethod,
        'redirect_uri': loopbackRedirectUri,
        'state': pkce.state,
      },
      followRedirects: false,
      includeAuth: false,
      allowAuthRetry: false,
    );

    // Follow at most one `public_host_hop=1` redirect when gateway is reached via an alias host.
    if (step1.statusCode >= 300 &&
        step1.statusCode < 400 &&
        step1.headerValues('set-cookie').isEmpty) {
      final loc = step1.headerValue('location')?.trim() ?? '';
      final locUri = Uri.tryParse(loc);
      if (locUri != null &&
          locUri.hasScheme &&
          locUri.path.endsWith('/auth/native/authorize')) {
        step1 = await _transport.sendRaw(
          method: 'GET',
          path: '/auth/native/authorize',
          overrideUri: locUri,
          followRedirects: false,
          includeAuth: false,
          allowAuthRetry: false,
        );
      }
    }

    if (step1.statusCode == 404 ||
        step1.statusCode == 405 ||
        step1.statusCode == 501) {
      throw HermesException(
        status: step1.statusCode,
        code: 'hermes/native_pkce_unsupported',
        message: 'Gateway does not support /auth/native/authorize',
      );
    }
    if (step1.statusCode < 200 || step1.statusCode >= 400) {
      throw buildHttpException(step1);
    }

    final pkceCookie = mergeSetCookieHeaders(
      null,
      step1.headerValues('set-cookie'),
    );

    // Step 2: POST /auth/password-login with Step 1 PKCE Cookie and NO spoofed Origin
    final step2Headers = <String, String>{
      if (pkceCookie.isNotEmpty) 'Cookie': pkceCookie,
    };
    final step2Body = Uint8List.fromList(utf8.encode(jsonEncode(<String, dynamic>{
      'provider': provider,
      'username': username,
      'password': password,
    })));
    final step2 = await _transport.sendRaw(
      method: 'POST',
      path: '/auth/password-login',
      headers: step2Headers.isEmpty ? null : step2Headers,
      bodyBytes: step2Body,
      contentType: 'application/json',
      followRedirects: false,
      includeAuth: false,
      allowAuthRetry: false,
    );

    if (step2.statusCode == 429) {
      throw HermesException(
        status: 429,
        code: 'hermes/rate_limited',
        message: 'Too many password login attempts (HTTP 429)',
        retryAfterSeconds: step2.retryAfterSeconds,
      );
    }
    if (step2.statusCode < 200 || step2.statusCode >= 300) {
      throw buildHttpException(step2);
    }

    final step2ContentType = (step2.contentType ?? '').toLowerCase();
    final step2Text = step2.decodeText().trimLeft();
    if (step2ContentType.contains('text/html') ||
        step2Text.startsWith('<!doctype') ||
        step2Text.startsWith('<!DOCTYPE') ||
        step2Text.startsWith('<html')) {
      throw const HermesException(
        status: 502,
        code: 'hermes/proxy_html_intercepted',
        message: 'Reverse proxy intercepted /auth/password-login and returned HTML',
      );
    }

    final Object? decodedStep2;
    try {
      decodedStep2 = step2.decodeJson();
    } on FormatException catch (e) {
      throw HermesException(
        status: 502,
        code: 'hermes/invalid_response',
        message: 'Invalid JSON response from /auth/password-login: ${e.message}',
        details: e,
      );
    }

    final step2Json = asJsonMap(decodedStep2);
    if (step2Json['ok'] == false) {
      throw HermesException(
        status: 401,
        code: 'hermes/invalid_credentials',
        message: step2Json['detail']?.toString() ??
            step2Json['error']?.toString() ??
            'Invalid username or password',
        details: step2Json,
      );
    }

    final nextRaw = asNonEmptyString(step2Json['next']);
    final nextUri = nextRaw != null ? Uri.tryParse(nextRaw) : null;
    final authCode = nextUri?.queryParameters['code']?.trim() ?? '';
    final returnedState = nextUri?.queryParameters['state']?.trim() ?? '';

    if (authCode.isEmpty) {
      // If the gateway authenticated the credentials directly via session cookies
      // (e.g. proxy stripped PKCE cookie or older server ignored broker), accept it cleanly.
      final fallbackCookies = mergeSetCookieHeaders(
        null,
        step2.headerValues('set-cookie'),
      );
      if (fallbackCookies.isNotEmpty) {
        final bundle = HermesTokenBundle(
          kind: HermesAuthKind.legacyCookie,
          provider: provider,
          userId: username,
          cookieHeader: fallbackCookies,
        );
        setCredentials(bundle);
        return bundle;
      }
      if (nextRaw == null) {
        throw const HermesException(
          status: 502,
          code: 'hermes/missing_broker_redirect',
          message: 'Password login succeeded without returning PKCE broker next URL',
        );
      }
      throw HermesException(
        status: 502,
        code: 'hermes/missing_auth_code',
        message: 'Password login next URL did not include authorization code: $nextRaw',
      );
    }
    if (returnedState.isEmpty || !constantTimeEquals(returnedState, pkce.state)) {
      throw const HermesException(
        status: 400,
        code: 'hermes/state_mismatch',
        message: 'PKCE state mismatch in password-login redirect',
      );
    }

    // Step 3: POST /auth/native/token
    return exchangeAuthorizationCode(
      code: authCode,
      codeVerifier: pkce.codeVerifier,
      fallbackProvider: provider,
      fallbackUserId: username,
    );
  }

  /// Legacy Cookie password login fallback for older Hermes gateways that do not
  /// advertise `native_pkce` in `/api/status`.
  Future<HermesTokenBundle> loginWithPasswordLegacyCookie({
    required String username,
    required String password,
    String provider = 'basic',
    String next = '/',
  }) async {
    final res = await _transport.sendRaw(
      method: 'POST',
      path: '/auth/password-login',
      bodyBytes: Uint8List.fromList(utf8.encode(jsonEncode(<String, dynamic>{
        'provider': provider,
        'username': username,
        'password': password,
        'next': next,
      }))),
      contentType: 'application/json',
      followRedirects: false,
      includeAuth: false,
      allowAuthRetry: false,
    );
    if (res.statusCode == 429) {
      throw HermesException(
        status: 429,
        code: 'hermes/rate_limited',
        message: 'Too many password login attempts (HTTP 429)',
        retryAfterSeconds: res.retryAfterSeconds,
      );
    }
    if (res.statusCode < 200 || res.statusCode >= 300) {
      throw buildHttpException(res);
    }
    final cookieHeader = mergeSetCookieHeaders(
      null,
      res.headerValues('set-cookie'),
    );
    if (cookieHeader.isEmpty) {
      throw const HermesException(
        status: 502,
        code: 'hermes/missing_session_cookie',
        message: 'Legacy password login did not return any session cookies',
      );
    }
    final bundle = HermesTokenBundle(
      kind: HermesAuthKind.legacyCookie,
      provider: provider,
      userId: username,
      cookieHeader: cookieHeader,
    );
    setCredentials(bundle);
    return bundle;
  }

  /// Smart password login: prefers 3-step RFC 8252 headless native PKCE and
  /// optionally falls back to legacy Cookie login on older gateways.
  Future<HermesTokenBundle> loginWithPassword({
    required String username,
    required String password,
    String provider = 'basic',
    bool allowLegacyCookieFallback = true,
  }) async {
    try {
      return await loginWithPasswordNative(
        username: username,
        password: password,
        provider: provider,
      );
    } on HermesException catch (e) {
      if (allowLegacyCookieFallback &&
          e.code == 'hermes/native_pkce_unsupported') {
        return loginWithPasswordLegacyCookie(
          username: username,
          password: password,
          provider: provider,
        );
      }
      rethrow;
    }
  }

  // ---------------------------------------------------------------------------
  // 2. Browser Login (RFC 8252 Native PKCE Broker)
  // ---------------------------------------------------------------------------

  /// Builds `{baseUrl}/auth/native/authorize?...` for system browser / SFSafariViewController
  /// / Chrome Custom Tabs login. Omit [provider] to let Gateway display its selector.
  Uri buildBrowserAuthorizeUri({
    required HermesPkcePair pkce,
    required Uri redirectUri,
    String? provider,
  }) {
    return _transport.endpoint.resolveHttpUri(
      '/auth/native/authorize',
      <String, String>{
        'code_challenge': pkce.codeChallenge,
        'code_challenge_method': pkce.codeChallengeMethod,
        'redirect_uri': redirectUri.toString(),
        'state': pkce.state,
        if (provider != null && provider.trim().isNotEmpty)
          'provider': provider.trim(),
      },
    );
  }

  /// Validates and extracts `code` + `state` from an intercepted RFC 8252 loopback
  /// callback URI (e.g. intercepted directly inside an in-app WebView on mobile).
  static HermesLoopbackCallbackResult parseAuthorizeCallbackUri(
    Uri callbackUri, {
    required String expectedState,
  }) {
    final error = callbackUri.queryParameters['error']?.trim();
    final errorDesc = callbackUri.queryParameters['error_description']?.trim();
    if (error != null && error.isNotEmpty) {
      throw HermesException(
        status: 400,
        code: 'hermes/oauth_error',
        message: errorDesc?.isNotEmpty == true ? '$error: $errorDesc' : error,
      );
    }
    final code = callbackUri.queryParameters['code']?.trim() ?? '';
    final state = callbackUri.queryParameters['state']?.trim() ?? '';
    if (code.isEmpty) {
      throw const HermesException(
        status: 400,
        code: 'hermes/missing_auth_code',
        message: 'Authorization callback missing code',
      );
    }
    if (state.isEmpty || !constantTimeEquals(state, expectedState)) {
      throw const HermesException(
        status: 400,
        code: 'hermes/state_mismatch',
        message: 'Authorization callback state mismatch (possible CSRF)',
      );
    }
    return HermesLoopbackCallbackResult(code: code, state: state);
  }

  /// Runs a complete RFC 8252 browser login flow using an ephemeral loopback
  /// callback server (`127.0.0.1:0`), delegating browser presentation to [openBrowser].
  Future<HermesTokenBundle> loginWithBrowser({
    required Future<void> Function(Uri authorizeUri) openBrowser,
    String? provider,
    Duration timeout = const Duration(minutes: 5),
    Future<void>? cancelSignal,
    String? returnAppUri,
  }) async {
    final pkce = HermesPkcePair.generate(random: _random);
    final loopback = await HermesLoopbackCallbackServer.start();
    Future<HermesLoopbackCallbackResult>? callbackFuture;
    try {
      final authorizeUri = buildBrowserAuthorizeUri(
        pkce: pkce,
        redirectUri: loopback.redirectUri,
        provider: provider,
      );
      callbackFuture = loopback.waitForCallback(
        expectedState: pkce.state,
        timeout: timeout,
        cancelSignal: cancelSignal,
        returnAppUri: returnAppUri,
      );
      try {
        await openBrowser(authorizeUri);
      } catch (_) {
        callbackFuture.ignore();
        rethrow;
      }
      final callback = await callbackFuture;
      return await exchangeAuthorizationCode(
        code: callback.code,
        codeVerifier: pkce.codeVerifier,
        fallbackProvider: provider,
      );
    } finally {
      await loopback.close();
    }
  }

  /// Step 3 of RFC 8252: exchanges a gateway authorization [code] + [codeVerifier]
  /// at `POST /auth/native/token` for first-class Bearer tokens + `X-Hermes-Login-Id`.
  Future<HermesTokenBundle> exchangeAuthorizationCode({
    required String code,
    required String codeVerifier,
    String? fallbackProvider,
    String? fallbackUserId,
  }) async {
    final res = await _transport.sendRaw(
      method: 'POST',
      path: '/auth/native/token',
      bodyBytes: Uint8List.fromList(utf8.encode(jsonEncode(<String, dynamic>{
        'code': code,
        'code_verifier': codeVerifier,
      }))),
      contentType: 'application/json',
      includeAuth: false,
      allowAuthRetry: false,
    );
    if (res.statusCode < 200 || res.statusCode >= 300) {
      throw buildHttpException(res);
    }
    final json = asJsonMap(res.decodeJson());
    final loginId = res.headerValue('x-hermes-login-id');
    final bundle = HermesTokenBundle.fromTokenJson(
      json,
      kind: HermesAuthKind.nativePkce,
      loginId: loginId,
      previousProvider: fallbackProvider,
      previousUserId: fallbackUserId,
    );
    if (!bundle.hasBearer) {
      throw const HermesException(
        status: 502,
        code: 'hermes/missing_access_token',
        message: '/auth/native/token response did not contain access_token',
      );
    }
    setCredentials(bundle);
    return bundle;
  }

  // ---------------------------------------------------------------------------
  // 3. Deployment Session Token
  // ---------------------------------------------------------------------------

  HermesTokenBundle authenticateWithSessionToken(
    String token, {
    bool useSessionTokenHeader = false,
  }) {
    final clean = token.trim();
    if (clean.isEmpty) {
      throw ArgumentError.value(token, 'token', 'Session token must not be empty');
    }
    final bundle = HermesTokenBundle.sessionToken(
      clean,
      useSessionTokenHeader: useSessionTokenHeader,
    );
    setCredentials(bundle);
    return bundle;
  }

  // ---------------------------------------------------------------------------
  // 4. Singleflight Refresh Token Mutex (CRITICAL for Rotating RTs!)
  // ---------------------------------------------------------------------------

  /// Refreshes the current access token using `POST /auth/native/refresh` under a
  /// strict per-host Singleflight mutex.
  ///
  /// Concurrent 401 callers share ONE in-flight refresh request so Nous Portal's
  /// 24h rotating Refresh Token reuse detector is NEVER triggered.
  /// Network timeouts and `5xx` errors NEVER clear stored credentials.
  Future<HermesTokenBundle> refreshAccessToken() {
    final existing = _inFlightRefresh;
    if (existing != null) return existing;

    final future = _performRefreshLocked();
    _inFlightRefresh = future;
    future.whenComplete(() {
      if (identical(_inFlightRefresh, future)) {
        _inFlightRefresh = null;
      }
    }).ignore();
    return future;
  }

  Future<HermesTokenBundle> _performRefreshLocked() async {
    final current = _credentials;
    if (!current.hasRefreshToken) {
      throw const HermesException(
        status: 401,
        code: 'hermes/no_refresh_token',
        message: 'No refresh_token available for renewal',
      );
    }
    final res = await _transport.sendRaw(
      method: 'POST',
      path: '/auth/native/refresh',
      bodyBytes: Uint8List.fromList(utf8.encode(jsonEncode(<String, dynamic>{
        'refresh_token': current.refreshToken,
        if (current.provider != null && current.provider!.isNotEmpty)
          'provider': current.provider,
      }))),
      contentType: 'application/json',
      includeAuth: false,
      allowAuthRetry: false,
    );

    if (res.statusCode == 401 || res.statusCode == 403) {
      final err = buildHttpException(res);
      onAuthRevoked?.call(err);
      throw err;
    }
    if (res.statusCode < 200 || res.statusCode >= 300) {
      // Transient 5xx / 429 / etc. — NEVER wipe stored credentials!
      throw buildHttpException(res);
    }

    final json = asJsonMap(res.decodeJson());
    final next = HermesTokenBundle.fromTokenJson(
      json,
      kind: current.kind,
      loginId: res.headerValue('x-hermes-login-id') ?? current.loginId,
      previousRefreshToken: current.refreshToken,
      previousProvider: current.provider,
      previousUserId: current.userId,
    ).copyWith(
      cookieHeader: current.cookieHeader,
      portalAccessToken: current.portalAccessToken,
      portalRefreshToken: current.portalRefreshToken,
      cloudAgentId: current.cloudAgentId,
    );
    if (!next.hasBearer) {
      throw const HermesException(
        status: 502,
        code: 'hermes/invalid_refresh_response',
        message: '/auth/native/refresh response missing access_token',
      );
    }
    setCredentials(next);
    return next;
  }

  /// Helper invoked by [HermesHttpTransport] upon receiving HTTP 401.
  /// Returns `true` iff a fresh token was obtained; never clears tokens on 5xx/timeout.
  Future<bool> tryRefreshOnUnauthorized() async {
    if (!_credentials.hasRefreshToken) return false;
    try {
      await refreshAccessToken();
      return true;
    } catch (_) {
      return false;
    }
  }

  // ---------------------------------------------------------------------------
  // 5. Single-Device Logout
  // ---------------------------------------------------------------------------

  Future<void> logout() async {
    final current = _credentials;
    try {
      if (current.kind == HermesAuthKind.nativePkce && current.hasBearer) {
        await _transport.sendRaw(
          method: 'POST',
          path: '/auth/native/logout',
          bodyBytes: Uint8List.fromList(utf8.encode(jsonEncode(<String, dynamic>{
            if (current.loginId != null && current.loginId!.isNotEmpty)
              'login_id': current.loginId,
            'token': current.accessToken,
            'access_token': current.accessToken,
          }))),
          contentType: 'application/json',
          includeAuth: true,
          allowAuthRetry: false,
        );
      } else if (current.kind == HermesAuthKind.legacyCookie && current.hasCookie) {
        await _transport.sendRaw(
          method: 'POST',
          path: '/auth/logout',
          includeAuth: true,
          allowAuthRetry: false,
        );
      }
    } finally {
      clearCredentials();
    }
  }

  // ---------------------------------------------------------------------------
  // 6. One-Time WebSocket Ticket Minting (NEVER reuse tickets across reconnects!)
  // ---------------------------------------------------------------------------

  /// Mints a 30-second single-use ticket for `/api/ws` via `POST /api/auth/ws-ticket`.
  Future<HermesWsTicket> mintGatewayWsTicket() async {
    final json = await _transport.requestJson(
      'POST',
      '/api/auth/ws-ticket',
    );
    final ticket = HermesWsTicket.fromJson(json, socket: 'gateway');
    if (ticket.ticket.isEmpty) {
      throw const HermesException(
        status: 502,
        code: 'hermes/empty_ws_ticket',
        message: 'POST /api/auth/ws-ticket returned an empty ticket',
      );
    }
    return ticket;
  }

  /// Mints a single-use socket-scoped ticket via `POST /api/webapp/socket-ticket`.
  ///
  /// Mandatory for `host-terminal` and `relay`; recommended for `gateway`,
  /// `transcribe-stream`, `speak-stream`, and `plugin`.
  Future<HermesWsTicket> mintSocketTicket({
    required String socket,
    String? profile,
    String? connectionId,
    String? plugin,
  }) async {
    final query = <String, String>{
      'socket': socket,
      if (profile != null && profile.isNotEmpty) 'profile': profile,
      if (connectionId != null && connectionId.isNotEmpty)
        'connection_id': connectionId,
      if (plugin != null && plugin.isNotEmpty) 'plugin': plugin,
    };
    final json = await _transport.requestJson(
      'POST',
      '/api/webapp/socket-ticket',
      query: query,
    );
    final ticket = HermesWsTicket.fromJson(json, socket: socket);
    if (ticket.ticket.isEmpty) {
      throw HermesException(
        status: 502,
        code: 'hermes/empty_socket_ticket',
        message: 'POST /api/webapp/socket-ticket?socket=$socket returned an empty ticket',
      );
    }
    return ticket;
  }

  /// Mints multiple socket tickets in a single round-trip via
  /// `POST /api/webapp/socket-ticket` with `{"sockets": [...]}`.
  Future<Map<String, HermesWsTicket>> mintSocketTicketsBatch(
    List<String> sockets, {
    String? profile,
  }) async {
    final json = await _transport.requestJson(
      'POST',
      '/api/webapp/socket-ticket',
      query: {
        if (profile != null && profile.isNotEmpty) 'profile': profile,
      },
      body: <String, dynamic>{
        'sockets': sockets,
      },
    );
    final rawMap = asJsonMap(json['tickets']);
    final out = <String, HermesWsTicket>{};
    for (final entry in rawMap.entries) {
      if (entry.value is String) {
        out[entry.key] = HermesWsTicket(
          ticket: entry.value as String,
          socket: entry.key,
          expiresInSeconds: asIntOrNull(json['expires_in']),
        );
      } else if (entry.value is Map) {
        out[entry.key] = HermesWsTicket.fromJson(
          asJsonMap(entry.value),
          socket: entry.key,
        );
      }
    }
    return out;
  }
}

// -----------------------------------------------------------------------------
// Hermes Cloud / Nous Portal OAuth (RFC 8252) + Machine Pass (RFC 8693)
// -----------------------------------------------------------------------------

/// Client for Nous Portal (`https://portal.nousresearch.com`) discovery &
/// RFC 8693 Machine Pass exchange for hosted Hermes Cloud instances.
class HermesPortalClient {
  HermesPortalClient({
    Uri? portalBaseUri,
    this.clientId = 'hermes-desktop',
    this.scope = 'agents:read agents:connect',
    HermesHttpTransport? transport,
    math.Random? random,
  })  : portalBaseUri = portalBaseUri ?? Uri.parse('https://portal.nousresearch.com'),
        _ownsTransport = transport == null,
        _transport = transport ??
            createHermesHttpTransport(
              HermesEndpoint(
                baseUri: portalBaseUri ?? Uri.parse('https://portal.nousresearch.com'),
              ),
            ),
        _random = random;

  final Uri portalBaseUri;
  final String clientId;
  final String scope;
  final bool _ownsTransport;
  final HermesHttpTransport _transport;
  final math.Random? _random;

  Uri buildAuthorizeUri({
    required HermesPkcePair pkce,
    required Uri redirectUri,
    String? scopeOverride,
  }) {
    // Official `portal-oauth.ts` contract: space in `scope` MUST be `%20` (not `+`).
    final base = _transport.endpoint.resolveHttpUri('/oauth/authorize');
    final params = <MapEntry<String, String>>[
      MapEntry('client_id', clientId),
      const MapEntry('response_type', 'code'),
      MapEntry('scope', scopeOverride ?? scope),
      MapEntry('code_challenge', pkce.codeChallenge),
      MapEntry('code_challenge_method', pkce.codeChallengeMethod),
      MapEntry('redirect_uri', redirectUri.toString()),
      MapEntry('state', pkce.state),
    ];
    final query = params
        .map(
          (e) =>
              '${Uri.encodeComponent(e.key)}=${Uri.encodeComponent(e.value)}',
        )
        .join('&');
    return base.replace(query: query);
  }

  /// Performs RFC 8252 loopback login against Nous Portal and returns the Portal token map.
  Future<Map<String, dynamic>> loginWithBrowser({
    required Future<void> Function(Uri authorizeUri) openBrowser,
    Duration timeout = const Duration(minutes: 5),
    Future<void>? cancelSignal,
    String? returnAppUri,
  }) async {
    final pkce = HermesPkcePair.generate(random: _random);
    final loopback = await HermesLoopbackCallbackServer.start();
    Future<HermesLoopbackCallbackResult>? cbFuture;
    try {
      final authUri = buildAuthorizeUri(pkce: pkce, redirectUri: loopback.redirectUri);
      cbFuture = loopback.waitForCallback(
        expectedState: pkce.state,
        timeout: timeout,
        cancelSignal: cancelSignal,
        returnAppUri: returnAppUri,
      );
      try {
        await openBrowser(authUri);
      } catch (_) {
        cbFuture.ignore();
        rethrow;
      }
      final cb = await cbFuture;
      return await exchangeAuthorizationCode(
        code: cb.code,
        codeVerifier: pkce.codeVerifier,
        redirectUri: loopback.redirectUri,
      );
    } finally {
      await loopback.close();
    }
  }

  Future<Map<String, dynamic>> exchangeAuthorizationCode({
    required String code,
    required String codeVerifier,
    required Uri redirectUri,
  }) {
    return _transport.requestJson(
      'POST',
      '/api/oauth/token',
      includeAuth: false,
      allowAuthRetry: false,
      body: <String, dynamic>{
        'grant_type': 'authorization_code',
        'client_id': clientId,
        'code': code,
        'code_verifier': codeVerifier,
        'redirect_uri': redirectUri.toString(),
      },
    );
  }

  /// Lists hosted Hermes Cloud agents (`GET /api/agents`).
  Future<List<HermesCloudAgent>> listCloudAgents(
    String portalAccessToken, {
    bool background = false,
  }) async {
    final json = await _transport.requestJson(
      'GET',
      '/api/agents',
      includeAuth: false,
      allowAuthRetry: false,
      background: background,
      headers: <String, String>{
        'Authorization': 'Bearer $portalAccessToken',
      },
    );
    final list = json['agents'] ?? json['data'];
    return asJsonMapList(list)
        .map(HermesCloudAgent.fromJson)
        .toList(growable: false);
  }

  /// Exchanges a Portal access token for an instance-scoped Machine Pass
  /// using RFC 8693 Token Exchange (`audience=agent:{agentId}`).
  Future<HermesTokenBundle> exchangeMachinePass({
    required String portalAccessToken,
    required String agentId,
    String? portalRefreshToken,
  }) async {
    final json = await _transport.requestJson(
      'POST',
      '/api/oauth/token',
      includeAuth: false,
      allowAuthRetry: false,
      body: <String, dynamic>{
        'grant_type': 'urn:ietf:params:oauth:grant-type:token-exchange',
        'client_id': clientId,
        'subject_token': portalAccessToken,
        'subject_token_type': 'urn:ietf:params:oauth:token-type:access_token',
        'audience': 'agent:$agentId',
      },
    );
    final bundle = HermesTokenBundle.fromTokenJson(
      json,
      kind: HermesAuthKind.cloudMachinePass,
      previousProvider: 'nous',
    ).copyWith(
      portalAccessToken: portalAccessToken,
      portalRefreshToken: portalRefreshToken,
      cloudAgentId: agentId,
    );
    if (!bundle.hasBearer) {
      throw const HermesException(
        status: 502,
        code: 'hermes/empty_machine_pass',
        message: 'RFC 8693 token exchange did not return access_token',
      );
    }
    return bundle;
  }

  void close() {
    if (_ownsTransport) _transport.close();
  }
}
