import 'models.dart';
import 'transport.dart';

/// Unauthenticated Discovery Ladder & reverse-proxy/TLS diagnostic analyzer
/// for remote Hermes Gateway Webapp Listeners (`hermes_cli/dashboard_auth/public_paths.py`).
class HermesDiscoveryClient {
  HermesDiscoveryClient(this._transport);

  final HermesHttpTransport _transport;

  /// Returns true when [uri] uses cleartext `http://` targeting a public
  /// (non-loopback, non-RFC1918, non-Tailscale/CGNAT, non-local) host.
  static bool isPublicCleartextHttpUri(Uri uri) {
    if (uri.scheme.toLowerCase() != 'http') return false;
    final host = uri.host.trim().toLowerCase();
    if (host.isEmpty) return false;
    if (isLoopbackHost(host)) return false;
    if (host.endsWith('.local') ||
        host.endsWith('.lan') ||
        host.endsWith('.internal') ||
        host.endsWith('.home.arpa') ||
        host.endsWith('.ts.net')) {
      return false;
    }
    if (host.startsWith('fe80:') || host.startsWith('fc') || host.startsWith('fd')) {
      return false;
    }
    final ipv4 = RegExp(r'^(\d{1,3})\.(\d{1,3})\.(\d{1,3})\.(\d{1,3})$').firstMatch(host);
    if (ipv4 != null) {
      final a = int.tryParse(ipv4.group(1)!) ?? -1;
      final b = int.tryParse(ipv4.group(2)!) ?? -1;
      if (a == 10 || a == 127) return false;
      if (a == 192 && b == 168) return false;
      if (a == 172 && b >= 16 && b <= 31) return false;
      if (a == 100 && b >= 64 && b <= 127) return false; // CGNAT / Tailscale
      if (a == 169 && b == 254) return false; // Link-local
      return true;
    }
    if (!host.contains('.')) return false;
    return true;
  }

  /// Returns true for `localhost`, `127.*`, `0.0.0.0`, `::1`, or `[::1]`.
  static bool isLoopbackHost(String rawHost) {
    var h = rawHost.trim().toLowerCase();
    if (h.startsWith('[') && h.endsWith(']') && h.length > 2) {
      h = h.substring(1, h.length - 1);
    }
    return h == 'localhost' ||
        h.endsWith('.localhost') ||
        h == '::1' ||
        h == '::' ||
        h.startsWith('127.') ||
        h == '0.0.0.0';
  }

  /// Runs the full unauthenticated probe ladder:
  /// 1. `GET /api/health`
  /// 2. `GET /api/status`
  /// 3. `GET /api/auth/providers`
  ///
  /// When [includeAuthenticatedIdentity] is true (and credentials are loaded),
  /// also probes `GET /api/auth/me` and `GET /api/host/identity`.
  /// When [probeReverseProxyHints] is true on remote endpoints, additionally checks
  /// `/auth/native/authorize` redirect target to detect missing `webapp.public_url`.
  Future<HermesDiscoveryResult> discover({
    bool includeAuthenticatedIdentity = false,
    bool probeReverseProxyHints = false,
  }) async {
    final endpoint = _transport.endpoint;
    final issues = <HermesDiagnosticIssue>[];
    final sw = Stopwatch()..start();

    if (isPublicCleartextHttpUri(endpoint.baseUri)) {
      issues.add(const HermesDiagnosticIssue(
        code: 'public_cleartext_http',
        severity: HermesDiagnosticSeverity.warning,
        title: '公网明文 HTTP 风险',
        message: '目标地址为公网明文 http://，发送账号密码或 Bearer Token 存在明文截获风险。',
        suggestion: '建议改用 https://（例如 Tailscale Serve、Cloudflare Tunnel 或 Caddy 自动 TLS）。',
      ));
    }

    HermesHealth? health;
    try {
      final rawRes = await _transport.sendRaw(
        method: 'GET',
        path: '/api/health',
        includeAuth: false,
        allowAuthRetry: false,
      );
      if (rawRes.statusCode < 200 || rawRes.statusCode >= 300) {
        throw buildHttpException(rawRes);
      }
      final ct = (rawRes.contentType ?? '').toLowerCase();
      final bodyText = rawRes.decodeText().trimLeft();
      if (ct.contains('text/html') ||
          bodyText.startsWith('<!doctype') ||
          bodyText.startsWith('<!DOCTYPE') ||
          bodyText.startsWith('<html')) {
        sw.stop();
        issues.add(const HermesDiagnosticIssue(
          code: 'proxy_html_intercepted',
          severity: HermesDiagnosticSeverity.error,
          title: '反向代理拦截并返回了 HTML 登录页',
          message: '/api/health 返回了 HTML 而非 Hermes JSON，疑似 Cloudflare Access / Authelia / 网关前置认证拦截了 API 请求。',
          suggestion: '请放行 /api/* 与 /auth/* 路径，或先在浏览器完成前置代理认证。',
        ));
        return HermesDiscoveryResult(
          endpoint: endpoint,
          reachable: false,
          issues: List<HermesDiagnosticIssue>.unmodifiable(issues),
          latencyMs: sw.elapsedMilliseconds,
        );
      }
      final decoded = rawRes.decodeJson();
      if (decoded is! Map) {
        throw const FormatException('Expected JSON object from /api/health');
      }
      health = HermesHealth.fromJson(asJsonMap(decoded));
    } on FormatException catch (e) {
      sw.stop();
      issues.add(HermesDiagnosticIssue(
        code: 'proxy_html_intercepted',
        severity: HermesDiagnosticSeverity.error,
        title: '响应不是有效的 Hermes JSON',
        message: '/api/health 返回了非 JSON 响应：${e.message}',
        suggestion: '请检查地址是否指向 Hermes Webapp Listener（默认 9120 端口）且未被反代重定向至 HTML 页面。',
      ));
      return HermesDiscoveryResult(
        endpoint: endpoint,
        reachable: false,
        issues: List<HermesDiagnosticIssue>.unmodifiable(issues),
        latencyMs: sw.elapsedMilliseconds,
      );
    } on HermesException catch (e) {
      sw.stop();
      if (e.code == 'hermes/tls_error') {
        issues.add(HermesDiagnosticIssue(
          code: 'self_signed_tls',
          severity: HermesDiagnosticSeverity.error,
          title: 'HTTPS 证书未受信任',
          message: e.message,
          suggestion: '如为自签证书，请开启该主机的「信任自签证书 / TOFU 指纹钉扎」后重试。',
        ));
      } else {
        issues.add(HermesDiagnosticIssue(
          code: 'unreachable',
          severity: HermesDiagnosticSeverity.error,
          title: '无法连通 Hermes Gateway',
          message: e.message,
          suggestion: '请确认远端已运行 `hermes gateway run` 或 `hermes webapp --no-open`（默认端口 9120）。',
        ));
      }
      return HermesDiscoveryResult(
        endpoint: endpoint,
        reachable: false,
        issues: List<HermesDiagnosticIssue>.unmodifiable(issues),
        latencyMs: sw.elapsedMilliseconds,
      );
    }

    HermesGatewayStatus? status;
    try {
      final rawStatus = await _transport.requestJson(
        'GET',
        '/api/status',
        includeAuth: false,
        allowAuthRetry: false,
      );
      status = HermesGatewayStatus.fromJson(rawStatus);
    } on HermesException catch (e) {
      issues.add(HermesDiagnosticIssue(
        code: 'status_unavailable',
        severity: HermesDiagnosticSeverity.warning,
        title: '无法读取 /api/status 摘要',
        message: e.message,
      ));
    }

    List<HermesAuthProviderInfo> providers = status?.authProviders ?? const [];
    try {
      final rawProviders = await _transport.requestJson(
        'GET',
        '/api/auth/providers',
        includeAuth: false,
        allowAuthRetry: false,
      );
      final parsed = asJsonMapList(rawProviders['providers'])
          .map(HermesAuthProviderInfo.fromJson)
          .toList(growable: false);
      if (parsed.isNotEmpty || rawProviders.containsKey('providers')) {
        providers = parsed;
      }
    } on HermesException {
      // Fallback to status.authProviders if `/api/auth/providers` is missing on older versions.
    }

    final authRequired = status?.authRequired ?? health.authRequired;
    final supportsNativePkce = status?.supportsNativePkce ?? false;
    final hasOAuthProvider = providers.any((p) => !p.supportsPassword);
    final isRemote = !isLoopbackHost(endpoint.baseUri.host);

    if (authRequired && providers.isEmpty) {
      issues.add(const HermesDiagnosticIssue(
        code: 'session_token_mode',
        severity: HermesDiagnosticSeverity.info,
        title: '检测到静态部署令牌模式（Session Token）',
        message: '服务器开启了鉴权但未启用交互式登录插件（/api/auth/providers 为空）。',
        suggestion: '请使用 Deployment Session Token（HERMES_DASHBOARD_SESSION_TOKEN）连接。',
      ));
    }

    if (authRequired && providers.isNotEmpty && !supportsNativePkce) {
      issues.add(const HermesDiagnosticIssue(
        code: 'legacy_auth_no_native_pkce',
        severity: HermesDiagnosticSeverity.warning,
        title: '网关未声明 native_pkce 能力',
        message: '当前 Hermes 版本不支持 RFC 8252 Native PKCE Broker，将自动降级为传统 Cookie 会话模式。',
        suggestion: '建议升级远端 hermes-agent 以启用无头原生密码 Token 与单设备精准登出。',
      ));
    }

    if (isRemote && !endpoint.isHttps && hasOAuthProvider) {
      issues.add(const HermesDiagnosticIssue(
        code: 'http_oauth_samesite_risk',
        severity: HermesDiagnosticSeverity.warning,
        title: '非 HTTPS 远端 OAuth/OIDC Cookie 风险',
        message: '远端明文 HTTP 地址下，浏览器可能拒收 SameSite=None; Secure PKCE Cookie 导致 OAuth 回调失败。',
        suggestion: '建议改用 HTTPS 反代（Tailscale Serve / Caddy / Cloudflare Tunnel），或改用无头账号密码登录。',
      ));
    }

    // Reverse proxy public_url / trusted_proxies heuristic checks
    final peerAccess = status?.peerAccess ?? const <String, dynamic>{};
    final publicUrlHint = asNonEmptyString(
      status?.raw['public_url'] ?? peerAccess['public_url'],
    );
    if (isRemote && publicUrlHint != null) {
      final parsedPub = Uri.tryParse(publicUrlHint);
      if (parsedPub != null && isLoopbackHost(parsedPub.host)) {
        issues.add(const HermesDiagnosticIssue(
          code: 'missing_public_url',
          severity: HermesDiagnosticSeverity.warning,
          title: '疑似缺少或误配 webapp.public_url',
          message: '远端网关仍将 public_url 报告为回环地址，可能导致浏览器登录 OAuth 回调跳向 127.0.0.1。',
          suggestion: '请在远端 ~/.hermes/config.yaml 中配置正确的 webapp.public_url 与 dashboard.trusted_proxies。',
        ));
      }
    }

    if (isRemote &&
        endpoint.isHttps &&
        peerAccess.isNotEmpty &&
        peerAccess['trusted_proxy'] == false) {
      issues.add(const HermesDiagnosticIssue(
        code: 'trusted_proxies_suspect',
        severity: HermesDiagnosticSeverity.warning,
        title: '反向代理可能未加入 trusted_proxies',
        message: '网关未信任当前反代 X-Forwarded-* 头，可能导致限流桶共享或协议识别异常。',
        suggestion: '请在 ~/.hermes/config.yaml 添加 dashboard.trusted_proxies: ["127.0.0.1", "::1"]。',
      ));
    }

    if (probeReverseProxyHints && supportsNativePkce && providers.isNotEmpty) {
      try {
        final probeRes = await _transport.sendRaw(
          method: 'GET',
          path: '/auth/native/authorize',
          query: <String, String>{
            'provider': providers.first.name,
            'code_challenge': 'probe_challenge_012345678901234567890123456789012',
            'code_challenge_method': 'S256',
            'redirect_uri': 'http://127.0.0.1:1/callback',
            'state': 'probe_state',
          },
          followRedirects: false,
          includeAuth: false,
          allowAuthRetry: false,
        );
        final loc = probeRes.location;
        if (loc != null && loc.isNotEmpty) {
          final locUri = Uri.tryParse(loc);
          if (locUri != null &&
              locUri.hasAuthority &&
              isLoopbackHost(locUri.host) &&
              (isRemote || locUri.port != endpoint.effectivePort)) {
            issues.add(HermesDiagnosticIssue(
              code: 'missing_public_url',
              severity: HermesDiagnosticSeverity.warning,
              title: '反代重定向指向 127.0.0.1（缺少 public_url）',
              message: '检测到 /auth/native/authorize 返回的 Location 指向回环地址：$loc',
              suggestion: '请在远端 config.yaml 设置 webapp.public_url 与 dashboard.trusted_proxies。',
            ));
          }
        }
      } catch (_) {
        // Best-effort diagnostic only.
      }
    }

    HermesAuthUser? user;
    HermesHostIdentity? hostIdentity;
    if (includeAuthenticatedIdentity) {
      try {
        final meRaw = await _transport.requestJson('GET', '/api/auth/me');
        user = HermesAuthUser.fromJson(meRaw);
      } on HermesException catch (e) {
        if (!e.isUnauthorized && !e.isForbidden) {
          issues.add(HermesDiagnosticIssue(
            code: 'auth_me_failed',
            severity: HermesDiagnosticSeverity.info,
            title: '读取当前身份失败',
            message: e.message,
          ));
        }
      }
      try {
        final idRaw = await _transport.requestJson('GET', '/api/host/identity');
        hostIdentity = HermesHostIdentity.fromJson(idRaw);
      } on HermesException {
        // Optional when unauthenticated or on older versions.
      }
    }

    sw.stop();
    return HermesDiscoveryResult(
      endpoint: endpoint,
      reachable: true,
      health: health,
      status: status,
      providers: List<HermesAuthProviderInfo>.unmodifiable(providers),
      user: user,
      hostIdentity: hostIdentity,
      issues: List<HermesDiagnosticIssue>.unmodifiable(issues),
      latencyMs: sw.elapsedMilliseconds,
    );
  }

  /// Fetches the authenticated user identity (`GET /api/auth/me`).
  Future<HermesAuthUser> fetchAuthMe() async {
    final json = await _transport.requestJson('GET', '/api/auth/me');
    return HermesAuthUser.fromJson(json);
  }

  /// Fetches the remote Hermes Gateway host identity (`GET /api/host/identity`).
  Future<HermesHostIdentity> fetchHostIdentity() async {
    final json = await _transport.requestJson('GET', '/api/host/identity');
    return HermesHostIdentity.fromJson(json);
  }
}
