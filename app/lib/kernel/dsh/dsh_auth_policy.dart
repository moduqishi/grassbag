import '../agent_kernel_port.dart';
import '../kernel_models.dart';

/// DSH-specific authentication cookie policy (`dsh-auth-*` and `gbridge-lan-auth-*`).
///
/// Centralizes session cookie detection, diagnostics redaction, and remote
/// sign-in guidance so web views and diagnostic exporters never hardcode DSH
/// cookie prefixes directly.
class DshAuthPolicy implements KernelAuthPolicy {
  const DshAuthPolicy();

  static const DshAuthPolicy instance = DshAuthPolicy();

  static const List<String> kSessionCookiePrefixes = [
    'dsh-auth-',
    'gbridge-lan-auth-',
  ];

  /// Matches any `dsh-auth*=<val>` or `gbridge-lan-auth*=<val>` cookie pair.
  static final RegExp namedAuthCookiePattern = RegExp(
    r'''\b(dsh-auth[A-Za-z0-9_-]*|gbridge-lan-auth[A-Za-z0-9_-]*)=([^;\s"'`<>},]+)''',
    caseSensitive: false,
  );

  /// Matches `dsh-auth*` / `gbridge-lan-auth*` with non-empty values inside a
  /// Cookie header string.
  static final RegExp _sessionCookiePresencePattern = RegExp(
    r'(?:^|;\s*)(?:dsh-auth|gbridge-lan-auth)[A-Za-z0-9_-]*=[^;\s]+',
    caseSensitive: false,
  );

  static final RegExp _cookieHeaderLinePattern = RegExp(
    r'''(["']?(?:Set-)?Cookie["']?\s*:\s*["']?)([^\r\n"']+)''',
    caseSensitive: false,
  );

  static final RegExp _cookiePairPattern = RegExp(
    r'''([^=;\s]+)=([^;\s"'`<>},]+)''',
  );

  static const Set<String> _safeCookieAttributes = {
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
    r'(?:^dsh-auth|^gbridge-lan-auth|session|token|auth|secret|key|jwt|csrf|sid|pass)',
    caseSensitive: false,
  );

  @override
  List<String> get sessionCookiePrefixes => kSessionCookiePrefixes;

  @override
  List<RegExp> get sensitiveCookiePatterns => [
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
        : '远端 DSH 主机';
    return KernelAuthGuidance(
      title: '登录远端 DSH 主机',
      summary: '在内置浏览器完成认证或粘贴一次性 `dsh web` 启动链接，自动捕获 30 天免登会话凭证。',
      steps: [
        '在宿主机运行 `dsh web` 获取带一次性 Token 的访问链接。',
        '打开 $addr 完成登录，客户端将自动捕获 `dsh-auth-*` / `gbridge-lan-auth-*` 会话 Cookie。',
        '若浏览器环境受限，也可在系统浏览器登录后复制 Cookie 或直接粘贴启动链接。',
      ],
      manualHint: '支持直接粘贴带 token 的 `dsh web` 链接，或形如 `dsh-auth-...=...` 的 Cookie 字符串。',
    );
  }
}
