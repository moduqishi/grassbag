import 'package:gbridge_client/gbridge_client.dart'
    show AgentKernelClient, GbridgeClient, HostProbeNeedsAuth;

import '../agent_kernel_port.dart';
import '../kernel_models.dart';
import 'dsh_auth_policy.dart';
import 'dsh_bundle_policy.dart';
import 'dsh_miniapp_bridge_policy.dart';
import 'dsh_provider_codec.dart';
import 'dsh_runtime_descriptor.dart';
import 'dsh_schema_normalizer.dart';
import 'dsh_settings_port.dart';

/// Concrete [AgentKernelPort] adapter for DeepSeek Harness (`@deepseek-ai/dsh`).
///
/// Concentrates every DSH/Cordis/Schemastery protocol rule, capability flag,
/// auth policy, settings routing, bundle policy, provider codec, and schema
/// normalizer behind the kernel-agnostic port contract.
class DshKernelAdapter
    implements
        AgentKernelPort,
        MiniAppBridgePolicyProvider,
        KernelLocalBaseDirProvider,
        KernelClientFactory {
  const DshKernelAdapter({
    KernelRuntimeDescriptor descriptor = kDshRuntimeDescriptor,
    KernelCapabilities capabilities = kDshRuntimeCapabilities,
    KernelAuthPolicy authPolicy = DshAuthPolicy.instance,
    KernelSettingsPort settingsPort = DshSettingsPort.instance,
    KernelBundlePolicy bundlePolicy = DshBundlePolicy.instance,
    SchemaNormalizerPort schemaNormalizer = DshSchemaNormalizer.instance,
    ProviderCodecPort providerCodec = DshProviderCodec.instance,
    MiniAppKernelBridgePolicy miniAppBridgePolicy =
        DshMiniAppBridgePolicy.instance,
  })  : _descriptor = descriptor,
        _capabilities = capabilities,
        _authPolicy = authPolicy,
        _settingsPort = settingsPort,
        _bundlePolicy = bundlePolicy,
        _schemaNormalizer = schemaNormalizer,
        _providerCodec = providerCodec,
        _miniAppBridgePolicy = miniAppBridgePolicy;

  static const DshKernelAdapter instance = DshKernelAdapter();

  static const String wireKindToolApproval = 'tool_approval';
  static const String wireKindUserQuestions = 'user_questions';
  static const String wireKindCordisRun = 'cordis_run';

  final KernelRuntimeDescriptor _descriptor;
  final KernelCapabilities _capabilities;
  final KernelAuthPolicy _authPolicy;
  final KernelSettingsPort _settingsPort;
  final KernelBundlePolicy _bundlePolicy;
  final SchemaNormalizerPort _schemaNormalizer;
  final ProviderCodecPort _providerCodec;
  final MiniAppKernelBridgePolicy _miniAppBridgePolicy;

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
  MiniAppKernelBridgePolicy get miniAppBridgePolicy => _miniAppBridgePolicy;

  @override
  String? resolveLocalBaseDir({Map<String, String>? environment}) =>
      DshRuntimeDescriptor.resolveLocalBaseDir(environment: environment);

  @override
  AgentKernelClient createClient(KernelClientConfig config) {
    return GbridgeClient(
      config.endpoint,
      timeout: config.timeout,
      allowBadCertificates: config.allowBadCertificates,
      clientId: config.clientId,
      coalesceMs: config.coalesceMs,
      autoReconnect: config.autoReconnect,
      onCookieUpdated: config.onCookieUpdated,
      reconnectRandom: config.reconnectRandom,
    );
  }

  @override
  Future<KernelHostDiagnosis> diagnoseHost(
    KernelHostDiagnosisRequest request,
  ) async {
    final effectiveToken = request.endpoint.token?.trim();
    String? mintedCookie = request.endpoint.cookie?.trim();
    if (mintedCookie != null && mintedCookie.isEmpty) {
      mintedCookie = null;
    }
    final sw = Stopwatch()..start();
    AgentKernelClient? client;
    try {
      client = createClient(
        KernelClientConfig(
          endpoint: request.endpoint,
          timeout: request.timeout,
          allowBadCertificates: request.allowBadCertificates,
          autoReconnect: false,
          onCookieUpdated: (c) {
            final clean = c.trim();
            if (clean.isNotEmpty) mintedCookie = clean;
          },
          authMode: request.authMode,
          authUsername: request.authUsername,
          refreshToken: request.refreshToken,
          loginId: request.loginId,
          authMeta: request.authMeta,
          activeProfile: request.activeProfile,
        ),
      );
      var exchangedTokenThisAttempt = false;
      if ((mintedCookie == null || mintedCookie!.isEmpty) &&
          effectiveToken != null &&
          effectiveToken.isNotEmpty) {
        exchangedTokenThisAttempt = true;
        try {
          await client.exchangeAuthToken(effectiveToken);
        } catch (_) {}
      }
      var probe = await client.probeHost(
        includeBootstrap: request.includeBootstrap,
      );
      // If a stale DSH cookie failed auth while we have a fresh token, evict
      // only DSH auth cookies (preserving reverse-proxy SSO cookies) and retry
      // token exchange once.
      if (probe is HostProbeNeedsAuth &&
          !probe.isPairingCodeExpired &&
          !exchangedTokenThisAttempt &&
          effectiveToken != null &&
          effectiveToken.isNotEmpty) {
        client.evictAuthCookies();
        mintedCookie = client.cookieHeader;
        try {
          await client.exchangeAuthToken(effectiveToken);
        } catch (_) {}
        probe = await client.probeHost(
          includeBootstrap: request.includeBootstrap,
        );
      }
      final liveCookie = client.cookieHeader?.trim();
      if (liveCookie != null && liveCookie.isNotEmpty) {
        mintedCookie = liveCookie;
      }
      sw.stop();
      return KernelHostDiagnosis(
        probe: probe,
        latencyMs: sw.elapsedMilliseconds.clamp(1, 99999),
        capturedCookie: mintedCookie,
      );
    } catch (e) {
      sw.stop();
      return KernelHostDiagnosis(
        latencyMs: sw.elapsedMilliseconds.clamp(1, 99999),
        capturedCookie: mintedCookie,
        error: e,
      );
    } finally {
      await client?.dispose();
    }
  }

  @override
  InteractionKind classifyInteractionKind(String wireKind) {
    switch (wireKind.trim()) {
      case wireKindCordisRun:
        return InteractionKind.runtimeModuleApproval;
      case wireKindUserQuestions:
        return InteractionKind.userQuestions;
      case wireKindToolApproval:
      case 'permission':
      case 'approval':
        return InteractionKind.toolApproval;
      default:
        return InteractionKind.unknown;
    }
  }

  @override
  String wireKindForInteraction(InteractionKind kind) => switch (kind) {
        InteractionKind.runtimeModuleApproval => wireKindCordisRun,
        InteractionKind.userQuestions => wireKindUserQuestions,
        InteractionKind.toolApproval => wireKindToolApproval,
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
  }) {
    if (classifyInteractionKind(wireKind) !=
        InteractionKind.runtimeModuleApproval) {
      return null;
    }
    return RuntimeModuleApproval(
      interactionId: interactionId,
      moduleName: (payload['pluginName'] ??
              payload['name'] ??
              defaultModuleName ??
              'dynamic-plugin')
          .toString(),
      summary: (payload['summary'] ??
              payload['reason'] ??
              defaultSummary ??
              '请求加载动态 Cordis 模块')
          .toString(),
      codePreview: (payload['code'] ?? payload['source'] ?? '').toString(),
      sessionId: sessionId ?? payload['sessionId']?.toString(),
      subagentLabel: subagentLabel,
    );
  }

  @override
  List<RuntimeDynamicModuleEntry> decodeDynamicModules(
    Map<String, dynamic> rawResponse,
  ) {
    final rawCordis = rawResponse['inventory'] ??
        rawResponse['plugins'] ??
        rawResponse['items'] ??
        rawResponse['entries'];
    final mapped = <RuntimeDynamicModuleEntry>[];
    if (rawCordis is List) {
      for (final c in rawCordis) {
        if (c is! Map) continue;
        final pkgs = c['packages'];
        final firstPkg = (pkgs is List && pkgs.isNotEmpty && pkgs.first is Map)
            ? Map<String, dynamic>.from(pkgs.first as Map)
            : null;
        final id =
            (c['pluginId'] ?? c['id'] ?? firstPkg?['id'] ?? c['name'] ?? '')
                .toString();
        if (id.isEmpty) continue;
        final activeRun = c['activeRun'] ?? firstPkg?['activeRun'];
        final latestRun = c['latestRun'] ?? firstPkg?['latestRun'];
        final runStatus = (activeRun is Map ? activeRun['status'] : null)
                ?.toString() ??
            (latestRun is Map ? latestRun['status'] : null)?.toString() ??
            c['status']?.toString() ??
            ((activeRun != null || c['running'] == true)
                ? 'running'
                : 'stopped');
        mapped.add(
          RuntimeDynamicModuleEntry(
            id: id,
            name: (c['name'] ?? firstPkg?['name'] ?? id).toString(),
            status: runStatus,
            description:
                (c['description'] ?? firstPkg?['description'] ?? '').toString(),
            agentId: (c['agentId'] ?? firstPkg?['agentId'])?.toString() ?? '',
          ),
        );
      }
    }
    return mapped;
  }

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
      '移除该配置条目后，点击底部保存按钮将同步写入当前 ${descriptor.effectiveShortName} 主机。';

  /// Returns true when [pluginId] identifies the DSH companion bridge plugin.
  bool isBridgePlugin(String pluginId) => descriptor.isBridgePlugin(pluginId);
}
