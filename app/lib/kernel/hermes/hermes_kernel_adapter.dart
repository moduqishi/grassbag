import 'dart:convert';

import 'package:gbridge_client/gbridge_client.dart' show AgentKernelClient;
import 'package:hermes_client/hermes_client.dart';

import '../agent_kernel_port.dart';
import '../kernel_models.dart';
import 'hermes_auth_policy.dart';
import 'hermes_bundle_policy.dart';
import 'hermes_kernel_client.dart';
import 'hermes_provider_codec.dart';
import 'hermes_runtime_descriptor.dart';
import 'hermes_schema_normalizer.dart';
import 'hermes_settings_port.dart';

/// Concrete [AgentKernelPort] adapter for remote `NousResearch/hermes-agent`
/// Gateway Webapp Listeners (port 9120 by default).
///
/// Implements:
/// - [AgentKernelPort] (strictly remote: `supportsLocalContainer == false`)
/// - [KernelClientFactory] (instantiating [HermesKernelClient] & host probe)
/// - [KernelAuthFlowPort] (headless native password PKCE, browser RFC 8252
///   PKCE, deployment session token, Nous Portal cloud discovery + RFC 8693
///   Machine Pass exchange, and single-device logout)
class HermesKernelAdapter
    implements AgentKernelPort, KernelClientFactory, KernelAuthFlowPort {
  const HermesKernelAdapter({
    KernelRuntimeDescriptor descriptor = kHermesRuntimeDescriptor,
    KernelCapabilities capabilities = kHermesRuntimeCapabilities,
    KernelAuthPolicy authPolicy = HermesAuthPolicy.instance,
    KernelSettingsPort settingsPort = HermesSettingsPort.instance,
    KernelBundlePolicy bundlePolicy = HermesBundlePolicy.instance,
    SchemaNormalizerPort schemaNormalizer = HermesSchemaNormalizer.instance,
    ProviderCodecPort providerCodec = HermesProviderCodec.instance,
  })  : _descriptor = descriptor,
        _capabilities = capabilities,
        _authPolicy = authPolicy,
        _settingsPort = settingsPort,
        _bundlePolicy = bundlePolicy,
        _schemaNormalizer = schemaNormalizer,
        _providerCodec = providerCodec;

  static const HermesKernelAdapter instance = HermesKernelAdapter();

  final KernelRuntimeDescriptor _descriptor;
  final KernelCapabilities _capabilities;
  final KernelAuthPolicy _authPolicy;
  final KernelSettingsPort _settingsPort;
  final KernelBundlePolicy _bundlePolicy;
  final SchemaNormalizerPort _schemaNormalizer;
  final ProviderCodecPort _providerCodec;

  @override
  KernelRuntimeDescriptor get descriptor => _descriptor;

  @override
  KernelCapabilities get capabilities => _capabilities;

  @override
  KernelAuthPolicy get authPolicy => _authPolicy;

  @override
  KernelSettingsPort get settingsPort => _settingsPort;

  @override
  KernelBundlePolicy get bundlePolicy => _bundlePolicy;

  @override
  SchemaNormalizerPort get schemaNormalizer => _schemaNormalizer;

  @override
  ProviderCodecPort get providerCodec => _providerCodec;

  @override
  AgentKernelClient createClient(KernelClientConfig config) {
    return HermesKernelClient(config);
  }

  @override
  Future<KernelHostDiagnosis> diagnoseHost(
    KernelHostDiagnosisRequest request,
  ) async {
    final sw = Stopwatch()..start();
    AgentKernelClient? client;
    String? capturedCookie = request.endpoint.cookie?.trim();
    if (capturedCookie != null && capturedCookie.isEmpty) {
      capturedCookie = null;
    }
    try {
      client = createClient(
        KernelClientConfig(
          endpoint: request.endpoint,
          timeout: request.timeout,
          allowBadCertificates: request.allowBadCertificates,
          autoReconnect: false,
          onCookieUpdated: (c) {
            final clean = c.trim();
            if (clean.isNotEmpty) capturedCookie = clean;
          },
          authMode: request.authMode,
          authUsername: request.authUsername,
          refreshToken: request.refreshToken,
          loginId: request.loginId,
          authMeta: request.authMeta,
          activeProfile: request.activeProfile,
        ),
      );
      final probe = await client.probeHost(
        includeBootstrap: request.includeBootstrap,
      );
      final liveCookie = client.cookieHeader?.trim();
      if (liveCookie != null && liveCookie.isNotEmpty) {
        capturedCookie = liveCookie;
      }
      sw.stop();
      return KernelHostDiagnosis(
        probe: probe,
        latencyMs: sw.elapsedMilliseconds.clamp(1, 99999),
        capturedCookie: capturedCookie,
      );
    } catch (e) {
      sw.stop();
      return KernelHostDiagnosis(
        latencyMs: sw.elapsedMilliseconds.clamp(1, 99999),
        capturedCookie: capturedCookie,
        error: e,
      );
    } finally {
      await client?.dispose();
    }
  }

  // ---------------------------------------------------------------------------
  // KernelAuthFlowPort — Discovery, Dual-Mode Login, Portal Cloud & Logout
  // ---------------------------------------------------------------------------

  @override
  Future<KernelRemoteDiscovery> discoverRemoteHost(
    Uri baseUri, {
    bool allowBadCertificates = false,
    bool probeReverseProxyHints = true,
    String? accessToken,
    String? cookieHeader,
  }) async {
    final hasAuth = (accessToken != null && accessToken.trim().isNotEmpty) ||
        (cookieHeader != null && cookieHeader.trim().isNotEmpty);
    final client = HermesClient(
      endpoint: HermesEndpoint(
        baseUri: baseUri,
        tlsPolicy: HermesTlsPolicy(allowSelfSigned: allowBadCertificates),
      ),
      httpTimeout: const Duration(seconds: 12),
      initialCredentials: HermesTokenBundle(
        kind: (accessToken != null && accessToken.trim().isNotEmpty)
            ? HermesAuthKind.nativePkce
            : ((cookieHeader != null && cookieHeader.trim().isNotEmpty)
                ? HermesAuthKind.legacyCookie
                : HermesAuthKind.none),
        accessToken: accessToken?.trim(),
        cookieHeader: cookieHeader?.trim(),
      ),
      autoReconnect: false,
    );
    try {
      final result = await client.discovery.discover(
        includeAuthenticatedIdentity: hasAuth,
        probeReverseProxyHints: probeReverseProxyHints,
      );
      return KernelRemoteDiscovery(
        reachable: result.reachable,
        version: result.health?.displayVersion.isNotEmpty == true
            ? result.health!.displayVersion
            : (result.status?.version ?? ''),
        authRequired: result.authRequired,
        supportsNativePkce: result.supportsNativePkce,
        supportsPasswordLogin: result.supportsPasswordLogin,
        isSessionTokenOnly: result.isSessionTokenOnlyMode,
        providers: <KernelAuthProviderOption>[
          for (final p in result.providers)
            KernelAuthProviderOption(
              id: p.name,
              displayName: p.displayName,
              supportsPassword: p.supportsPassword || p.name == 'basic',
            ),
        ],
        diagnostics: <KernelDiscoveryDiagnostic>[
          for (final issue in result.issues)
            KernelDiscoveryDiagnostic(
              code: issue.code,
              severity: switch (issue.severity) {
                HermesDiagnosticSeverity.info => KernelDiagnosticSeverity.info,
                HermesDiagnosticSeverity.warning =>
                  KernelDiagnosticSeverity.warning,
                HermesDiagnosticSeverity.error => KernelDiagnosticSeverity.error,
              },
              title: issue.title,
              message: issue.message,
              suggestion: issue.suggestion,
            ),
        ],
        latencyMs: result.latencyMs,
        hostName: result.hostIdentity?.hostname.isNotEmpty == true
            ? result.hostIdentity!.hostname
            : baseUri.host,
        activeProfile: result.hostIdentity?.profile,
        authenticatedUser: result.user?.displayName.isNotEmpty == true
            ? result.user!.displayName
            : result.user?.userId,
      );
    } finally {
      await client.dispose();
    }
  }

  @override
  Future<KernelAuthCredentialsResult> loginWithPassword({
    required Uri baseUri,
    required String username,
    required String password,
    String? provider,
    bool allowBadCertificates = false,
  }) async {
    final client = HermesClient(
      endpoint: HermesEndpoint(
        baseUri: baseUri,
        tlsPolicy: HermesTlsPolicy(allowSelfSigned: allowBadCertificates),
      ),
      httpTimeout: const Duration(seconds: 15),
      autoReconnect: false,
    );
    try {
      final bundle = await client.auth.loginWithPassword(
        username: username.trim(),
        password: password,
        provider: (provider != null && provider.trim().isNotEmpty)
            ? provider.trim()
            : 'basic',
      );
      String? activeProfile;
      try {
        final identity = await client.discovery
            .fetchHostIdentity()
            .timeout(const Duration(seconds: 5));
        if (identity.profile.isNotEmpty) activeProfile = identity.profile;
      } catch (_) {}
      return _bundleToCredentialsResult(
        bundle,
        authMode: bundle.kind == HermesAuthKind.legacyCookie
            ? 'cookie'
            : 'password',
        fallbackUsername: username.trim(),
        activeProfile: activeProfile,
      );
    } on HermesException catch (e) {
      throw _localizeAuthError(e);
    } finally {
      await client.dispose();
    }
  }

  @override
  Future<KernelAuthCredentialsResult> loginWithBrowser({
    required Uri baseUri,
    required Future<void> Function(Uri authorizeUri) openBrowser,
    Future<void> Function()? onBrowserCallbackReceived,
    Future<Uri?> Function(Uri authorizeUri, String redirectPrefix)?
        runInAppBrowser,
    String? provider,
    bool allowBadCertificates = false,
    Duration timeout = const Duration(minutes: 5),
    Future<void>? cancelSignal,
    String? returnAppUri,
  }) async {
    final client = HermesClient(
      endpoint: HermesEndpoint(
        baseUri: baseUri,
        tlsPolicy: HermesTlsPolicy(allowSelfSigned: allowBadCertificates),
      ),
      httpTimeout: const Duration(seconds: 15),
      autoReconnect: false,
    );
    try {
      final HermesTokenBundle bundle;
      if (runInAppBrowser != null) {
        final pkce = HermesPkcePair.generate();
        final redirectUri = Uri.parse('http://127.0.0.1:1/callback');
        final authorizeUri = client.auth.buildBrowserAuthorizeUri(
          pkce: pkce,
          redirectUri: redirectUri,
          provider: provider,
        );
        final callbackUri = await runInAppBrowser(
          authorizeUri,
          'http://127.0.0.1:1/callback',
        );
        if (callbackUri == null) {
          throw const HermesException(
            status: 499,
            code: 'hermes/login_cancelled',
            message: 'Browser login was cancelled',
          );
        }
        final parsed = HermesAuthManager.parseAuthorizeCallbackUri(
          callbackUri,
          expectedState: pkce.state,
        );
        bundle = await client.auth.exchangeAuthorizationCode(
          code: parsed.code,
          codeVerifier: pkce.codeVerifier,
          fallbackProvider: provider,
        );
      } else {
        bundle = await client.auth.loginWithBrowser(
          openBrowser: openBrowser,
          provider: provider,
          timeout: timeout,
          cancelSignal: cancelSignal,
          returnAppUri: returnAppUri,
        );
      }
      if (onBrowserCallbackReceived != null) {
        try {
          await onBrowserCallbackReceived();
        } catch (_) {}
      }
      String? activeProfile;
      try {
        final identity = await client.discovery
            .fetchHostIdentity()
            .timeout(const Duration(seconds: 5));
        if (identity.profile.isNotEmpty) activeProfile = identity.profile;
      } catch (_) {}
      return _bundleToCredentialsResult(
        bundle,
        authMode: 'browser',
        activeProfile: activeProfile,
      );
    } on HermesException catch (e) {
      throw _localizeAuthError(e);
    } finally {
      await client.dispose();
    }
  }

  @override
  Future<KernelAuthCredentialsResult> authenticateWithSessionToken({
    required Uri baseUri,
    required String sessionToken,
    bool allowBadCertificates = false,
  }) async {
    final client = HermesClient(
      endpoint: HermesEndpoint(
        baseUri: baseUri,
        tlsPolicy: HermesTlsPolicy(allowSelfSigned: allowBadCertificates),
      ),
      httpTimeout: const Duration(seconds: 15),
      autoReconnect: false,
    );
    try {
      final bundle = client.auth.authenticateWithSessionToken(sessionToken.trim());
      String? userId;
      String? activeProfile;
      try {
        final me = await client.discovery
            .fetchAuthMe()
            .timeout(const Duration(seconds: 8));
        userId = me.displayName.isNotEmpty ? me.displayName : me.userId;
      } on HermesException catch (e) {
        if (e.isUnauthorized || e.isForbidden) {
          throw _localizeAuthError(e);
        }
      }
      try {
        final identity = await client.discovery
            .fetchHostIdentity()
            .timeout(const Duration(seconds: 5));
        if (identity.profile.isNotEmpty) activeProfile = identity.profile;
      } catch (_) {}
      return _bundleToCredentialsResult(
        bundle,
        authMode: 'token',
        fallbackUsername: userId,
        activeProfile: activeProfile,
      );
    } finally {
      await client.dispose();
    }
  }

  @override
  Future<KernelCloudDiscoveryResult> discoverCloudInstances({
    required Future<void> Function(Uri authorizeUri) openBrowser,
    Future<void> Function()? onBrowserCallbackReceived,
    Future<Uri?> Function(Uri authorizeUri, String redirectPrefix)?
        runInAppBrowser,
    Uri? portalBaseUri,
    Duration timeout = const Duration(minutes: 5),
    Future<void>? cancelSignal,
    String? returnAppUri,
    String? existingPortalAccessToken,
    String? existingPortalRefreshToken,
  }) async {
    final portal = HermesPortalClient(
      portalBaseUri: portalBaseUri,
      transport: createHermesHttpTransport(
        HermesEndpoint(
          baseUri: portalBaseUri ?? Uri.parse('https://portal.nousresearch.com'),
        ),
        timeout: const Duration(seconds: 15),
      ),
    );
    try {
      var portalAccessToken = existingPortalAccessToken?.trim() ?? '';
      var portalRefreshToken = existingPortalRefreshToken?.trim();

      if (portalAccessToken.isNotEmpty) {
        try {
          final cachedAgents = await portal.listCloudAgents(portalAccessToken);
          return KernelCloudDiscoveryResult(
            portalAccessToken: portalAccessToken,
            portalRefreshToken: portalRefreshToken,
            instances: <KernelCloudInstance>[
              for (final a in cachedAgents)
                KernelCloudInstance(
                  id: a.agentId,
                  name: a.name,
                  url: a.url,
                  status: a.status,
                ),
            ],
          );
        } on HermesException catch (e) {
          if (!e.isUnauthorized && !e.isForbidden) {
            throw _localizeAuthError(e, isCloudPortal: true);
          }
          portalAccessToken = '';
        }
      }

      final Map<String, dynamic> tokenMap;
      if (runInAppBrowser != null) {
        final pkce = HermesPkcePair.generate();
        final redirectUri = Uri.parse('http://127.0.0.1:1/callback');
        final authUri = portal.buildAuthorizeUri(
          pkce: pkce,
          redirectUri: redirectUri,
        );
        final callbackUri = await runInAppBrowser(
          authUri,
          'http://127.0.0.1:1/callback',
        );
        if (callbackUri == null) {
          throw const HermesException(
            status: 499,
            code: 'hermes/login_cancelled',
            message: 'Browser login was cancelled',
          );
        }
        final parsed = HermesAuthManager.parseAuthorizeCallbackUri(
          callbackUri,
          expectedState: pkce.state,
        );
        tokenMap = await portal.exchangeAuthorizationCode(
          code: parsed.code,
          codeVerifier: pkce.codeVerifier,
          redirectUri: redirectUri,
        );
      } else {
        tokenMap = await portal.loginWithBrowser(
          openBrowser: openBrowser,
          timeout: timeout,
          cancelSignal: cancelSignal,
          returnAppUri: returnAppUri,
        );
      }
      if (onBrowserCallbackReceived != null) {
        try {
          await onBrowserCallbackReceived();
        } catch (_) {}
      }
      portalAccessToken = (tokenMap['access_token'] ?? '').toString().trim();
      portalRefreshToken = asNonEmptyString(tokenMap['refresh_token']);
      if (portalAccessToken.isEmpty) {
        throw const HermesException(
          status: 502,
          code: 'hermes/empty_portal_token',
          message: 'Nous Portal 登录未返回有效的访问令牌',
        );
      }
      final agents = await portal.listCloudAgents(portalAccessToken);
      return KernelCloudDiscoveryResult(
        portalAccessToken: portalAccessToken,
        portalRefreshToken: portalRefreshToken,
        instances: <KernelCloudInstance>[
          for (final a in agents)
            KernelCloudInstance(
              id: a.agentId,
              name: a.name,
              url: a.url,
              status: a.status,
            ),
        ],
      );
    } on HermesException catch (e) {
      throw _localizeAuthError(e, isCloudPortal: true);
    } finally {
      portal.close();
    }
  }

  @override
  Future<KernelAuthCredentialsResult> exchangeCloudInstanceCredentials({
    required String portalAccessToken,
    String? portalRefreshToken,
    required String instanceId,
    Uri? portalBaseUri,
  }) async {
    final portal = HermesPortalClient(portalBaseUri: portalBaseUri);
    try {
      final bundle = await portal.exchangeMachinePass(
        portalAccessToken: portalAccessToken,
        portalRefreshToken: portalRefreshToken,
        agentId: instanceId,
      );
      return _bundleToCredentialsResult(bundle, authMode: 'portal');
    } on HermesException catch (e) {
      throw _localizeAuthError(e);
    } finally {
      portal.close();
    }
  }

  @override
  Future<void> logoutRemoteHost({
    required Uri baseUri,
    String? accessToken,
    String? loginId,
    String? cookieHeader,
    String? authMode,
    bool allowBadCertificates = false,
  }) async {
    final hasBearer = accessToken != null && accessToken.trim().isNotEmpty;
    final hasCookie = cookieHeader != null && cookieHeader.trim().isNotEmpty;
    if (!hasBearer && !hasCookie) return;
    final kind = hasBearer
        ? (authMode == 'token'
            ? HermesAuthKind.sessionToken
            : HermesAuthKind.nativePkce)
        : HermesAuthKind.legacyCookie;
    final client = HermesClient(
      endpoint: HermesEndpoint(
        baseUri: baseUri,
        tlsPolicy: HermesTlsPolicy(allowSelfSigned: allowBadCertificates),
      ),
      httpTimeout: const Duration(seconds: 12),
      initialCredentials: HermesTokenBundle(
        kind: kind,
        accessToken: hasBearer ? accessToken.trim() : null,
        loginId: loginId?.trim(),
        cookieHeader: hasCookie ? cookieHeader.trim() : null,
      ),
      autoReconnect: false,
    );
    try {
      await client.auth.logout();
    } finally {
      await client.dispose();
    }
  }

  // ---------------------------------------------------------------------------
  // Interaction & Copy Helpers
  // ---------------------------------------------------------------------------

  @override
  InteractionKind classifyInteractionKind(String wireKind) {
    switch (wireKind.trim().toLowerCase()) {
      case 'approval':
      case 'tool_approval':
      case 'permission':
        return InteractionKind.toolApproval;
      case 'clarify':
      case 'user_questions':
      case 'sudo':
      case 'secret':
      case 'vault.code':
      case 'vault.save_login':
      case 'vault.unlock_prompt':
      case 'display.install.sudo':
        return InteractionKind.userQuestions;
      default:
        return InteractionKind.unknown;
    }
  }

  @override
  String wireKindForInteraction(InteractionKind kind) => switch (kind) {
        InteractionKind.toolApproval => 'approval',
        InteractionKind.userQuestions => 'clarify',
        InteractionKind.runtimeModuleApproval => 'approval',
        InteractionKind.unknown => 'unknown',
      };

  @override
  RuntimeModuleApproval? decodeRuntimeModuleApproval({
    required String interactionId,
    required String wireKind,
    required Map<String, dynamic> payload,
    String? sessionId,
    String? subagentLabel,
    String? defaultModuleName,
    String? defaultSummary,
  }) =>
      null;

  @override
  List<RuntimeDynamicModuleEntry> decodeDynamicModules(
    Map<String, dynamic> rawResponse,
  ) =>
      const <RuntimeDynamicModuleEntry>[];

  @override
  String formatSavingLabel({
    required bool saving,
    required bool dirty,
    required String submitLabel,
  }) {
    if (saving) return '正在写入 ${descriptor.effectiveShortName}…';
    return dirty ? '$submitLabel（有未保存改动）' : submitLabel;
  }

  @override
  String formatSaveErrorTitle() =>
      '写入 ${descriptor.effectiveShortName} 配置失败（修改已保留）';

  @override
  String formatDeleteEntryMessage() =>
      '移除该配置条目后，点击底部保存按钮将同步写入远程 ${descriptor.effectiveShortName} 主机。';

  static KernelAuthCredentialsResult _bundleToCredentialsResult(
    HermesTokenBundle bundle, {
    required String authMode,
    String? fallbackUsername,
    String? activeProfile,
  }) {
    final username = (bundle.userId != null && bundle.userId!.isNotEmpty)
        ? bundle.userId
        : fallbackUsername;
    return KernelAuthCredentialsResult(
      accessToken: bundle.accessToken,
      refreshToken: bundle.refreshToken,
      loginId: bundle.loginId,
      cookieHeader: bundle.cookieHeader,
      authMode: authMode,
      provider: bundle.provider,
      username: username,
      expiresAtEpochSec: bundle.expiresAtEpochSec,
      authMetaJson: jsonEncode(<String, dynamic>{
        'kind': bundle.kind.name,
        if (bundle.provider != null) 'provider': bundle.provider,
        if (bundle.expiresAtEpochSec != null)
          'expires_at': bundle.expiresAtEpochSec,
        if (bundle.useSessionTokenHeader) 'use_session_token_header': true,
        if (bundle.cloudAgentId != null) 'cloud_agent_id': bundle.cloudAgentId,
      }),
      activeProfile: activeProfile,
    );
  }

  static HermesException _localizeAuthError(
    HermesException e, {
    bool isCloudPortal = false,
  }) {
    if (e.code == 'hermes/login_cancelled') {
      return const HermesException(
        status: 499,
        code: 'hermes/login_cancelled',
        message: '已取消浏览器登录。',
      );
    }
    if (e.code == 'hermes/browser_login_timeout') {
      return HermesException(
        status: 408,
        code: 'hermes/browser_login_timeout',
        message: isCloudPortal
            ? '等待 Nous Portal 浏览器登录回调超时。手机端请确认浏览器未拦截本机回环跳转，或切换「应用内浏览器」重试。'
            : '等待浏览器登录回调超时。若手机系统浏览器在后台未回跳，可改用「应用内浏览器登录」「反代网页登录」或「账号密码登录」。',
      );
    }
    if (e.code == 'hermes/proxy_html_intercepted') {
      return const HermesException(
        status: 502,
        code: 'hermes/proxy_html_intercepted',
        message: '请求被前置反向代理（如 Cloudflare Access / Authelia）拦截并返回了 HTML 页面，请改用「反代网页登录」。',
      );
    }
    if (e.code == 'hermes/timeout') {
      return HermesException(
        status: 0,
        code: e.code,
        message: isCloudPortal
            ? '连接 Nous Portal 超时，请检查当前网络或代理是否可访问 portal.nousresearch.com。'
            : '请求远程 Hermes 主机超时，请检查主机地址与网络连通性。',
      );
    }
    if (e.code == 'hermes/network_error' || e.code == 'hermes/http_io_error') {
      return HermesException(
        status: 0,
        code: e.code,
        message: isCloudPortal
            ? '无法连接 Nous Portal（portal.nousresearch.com），请检查网络或代理设置后重试。'
            : '无法连接到远程 Hermes 主机：${e.message}',
      );
    }
    if (e.isRateLimited) {
      final retry = e.retryAfterSeconds != null
          ? '，请 ${e.retryAfterSeconds} 秒后再试'
          : '，请稍后再试';
      return HermesException(
        status: 429,
        code: e.code,
        message: '密码登录尝试过于频繁（HTTP 429 限流）$retry。若经反向代理访问，请检查远端 trusted_proxies 配置。',
        retryAfterSeconds: e.retryAfterSeconds,
      );
    }
    if (e.isUnauthorized || e.code == 'hermes/invalid_credentials') {
      return HermesException(
        status: 401,
        code: 'hermes/invalid_credentials',
        message: '用户名、密码或令牌不正确，请检查后重试。',
        details: e.details,
      );
    }
    if (e.code == 'hermes/tls_error') {
      return HermesException(
        status: 0,
        code: e.code,
        message: 'HTTPS 证书未受信任，如为自签名证书请开启「信任自签名 HTTPS 证书」后重试。',
      );
    }
    return e;
  }
}
