import '../agent_kernel_port.dart';
import '../kernel_models.dart';

/// Hermes Gateway authentication policy covering:
/// - Session & PKCE cookie detection (`[__Host-|__Secure-]hermes_session_*`,
///   `hermes_webapp_signin*`, `hermes_native_pkce*`, `hermes_csrf*`)
/// - Bearer / `X-Hermes-Session-Token` / `X-Hermes-Login-Id` redaction in logs
/// - Dual-mode login user guidance (native password + browser PKCE + session token)
class HermesAuthPolicy implements KernelAuthPolicy {
  const HermesAuthPolicy();

  static const HermesAuthPolicy instance = HermesAuthPolicy();

  static const List<String> kSessionCookiePrefixes = <String>[
    'hermes_session_at',
    'hermes_session_rt',
    'hermes_session_provider',
    'hermes_webapp_signin',
    'hermes_session_pkce',
    'hermes_session',
    '__Host-hermes_session_',
    '__Secure-hermes_session_',
    '__Host-hermes_webapp_signin',
    '__Secure-hermes_webapp_signin',
  ];

  static final RegExp namedAuthCookiePattern = RegExp(
    r'''(?:^|(?<=[\s;,:"']))((?:__(?:Host|Secure)-)?(?:hermes_session[A-Za-z0-9_-]*|hermes_webapp_signin[A-Za-z0-9_-]*|hermes_native_pkce[A-Za-z0-9_-]*|hermes_csrf[A-Za-z0-9_-]*))=([^;\s"'`<>},]+)''',
    caseSensitive: false,
  );

  static final RegExp _sessionCookiePresencePattern = RegExp(
    r'(?:^|;\s*)(?:__(?:Host|Secure)-)?(?:hermes_session_at|hermes_session_rt|hermes_webapp_signin|hermes_session)[A-Za-z0-9_-]*=[^;\s]+',
    caseSensitive: false,
  );

  static final RegExp _bearerHeaderPattern = RegExp(
    r'''(Authorization\s*:\s*Bearer\s+)([^\s"'`,;]+)''',
    caseSensitive: false,
  );

  static final RegExp _hermesTokenHeaderPattern = RegExp(
    r'''((?:X-Hermes-Session-Token|X-Hermes-Login-Id|X-Hermes-Window-Ticket)\s*:\s*)([^\r\n"'`,;\s]+)''',
    caseSensitive: false,
  );

  static final RegExp _cookieHeaderLinePattern = RegExp(
    r'''(["']?(?:Set-)?Cookie["']?\s*:\s*["']?)([^\r\n"']+)''',
    caseSensitive: false,
  );

  static final RegExp _cookiePairPattern = RegExp(
    r'''([^=;\s]+)=([^;\s"'`<>},]+)''',
  );

  static const Set<String> _safeCookieAttributes = <String>{
    'path',
    'domain',
    'expires',
    'max-age',
    'samesite',
    'priority',
    'partitioned',
    'secure',
    'httponly',
  };

  static final RegExp sensitiveCookieNamePattern = RegExp(
    r'(?:hermes_session|hermes_webapp|hermes_native|hermes_csrf|session|token|auth|secret|key|jwt|csrf|sid|pass|pkce)',
    caseSensitive: false,
  );

  @override
  List<String> get sessionCookiePrefixes => kSessionCookiePrefixes;

  @override
  List<RegExp> get sensitiveCookiePatterns => <RegExp>[
        namedAuthCookiePattern,
        sensitiveCookieNamePattern,
      ];

  @override
  bool hasSessionCookie(String cookies) {
    final trimmed = cookies.trim();
    if (trimmed.isEmpty) return false;
    return _sessionCookiePresencePattern.hasMatch(trimmed);
  }

  @override
  bool isSensitiveCookieName(String cookieName) {
    final lower = cookieName.trim().toLowerCase();
    if (lower.isEmpty || _safeCookieAttributes.contains(lower)) return false;
    return sensitiveCookieNamePattern.hasMatch(lower);
  }

  @override
  String redactSensitiveCookies(
    String input, {
    String replacement = '[REDACTED]',
  }) {
    if (input.isEmpty) return input;
    var out = input.replaceAllMapped(
      namedAuthCookiePattern,
      (m) => '${m.group(1)}=$replacement',
    );
    out = out.replaceAllMapped(
      _bearerHeaderPattern,
      (m) => '${m.group(1)}$replacement',
    );
    out = out.replaceAllMapped(
      _hermesTokenHeaderPattern,
      (m) => '${m.group(1)}$replacement',
    );
    out = out.replaceAllMapped(_cookieHeaderLinePattern, (m) {
      final prefix = m.group(1)!;
      final value = m.group(2)!;
      final scrubbed = value.replaceAllMapped(_cookiePairPattern, (pair) {
        final name = pair.group(1)!;
        final rawVal = pair.group(2)!;
        if (rawVal.startsWith('[REDACTED')) return pair.group(0)!;
        if (!isSensitiveCookieName(name)) return pair.group(0)!;
        return '$name=$replacement';
      });
      return '$prefix$scrubbed';
    });
    return out;
  }

  @override
  KernelAuthGuidance buildAuthGuidance({String? hostAddress}) {
    final addr = (hostAddress != null && hostAddress.trim().isNotEmpty)
        ? hostAddress.trim()
        : '远端 Hermes Gateway';
    return KernelAuthGuidance(
      title: '登录远端 Hermes 主机',
      summary: '支持原生账号密码直连（零 WebView）与系统浏览器 OAuth/OIDC 登录，凭证加密存储于系统保险库。',
      steps: <String>[
        '输入 $addr（默认端口 9120）后自动探测远端可用登录方式与反代健康状态。',
        '账号密码模式：直接输入由 `hermes webapp password` 设置的用户名和密码，自动换取持久 Bearer Token 与自动续期 Refresh Token。',
        '浏览器登录模式：拉起原生安全浏览器完成 Nous OAuth / Self-Hosted OIDC / Passkey 登录，完成后自动回跳。',
        '若仅启用了静态部署令牌，请在高级选项填入 HERMES_DASHBOARD_SESSION_TOKEN。',
      ],
      manualHint: '如需经反代门禁（如 Cloudflare Access / Authelia），可使用「反代网页登录」完成前置认证。',
    );
  }
}
