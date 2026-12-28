import 'dart:math' as math;

import 'package:flutter/foundation.dart' show immutable;
import 'package:gbridge_client/gbridge_client.dart'
    show AgentKernelClient, HostEndpoint, HostProbeResult;

import 'kernel_feature_models.dart';
import 'kernel_models.dart';

export 'kernel_feature_models.dart';

/// Kernel-agnostic authentication and sensitive-cookie redaction contract.
abstract interface class KernelAuthPolicy {
  /// Regular expressions identifying kernel-specific auth/session cookies.
  List<RegExp> get sensitiveCookiePatterns;

  /// Canonical cookie name prefixes minted by this kernel's web auth flow.
  List<String> get sessionCookiePrefixes;

  /// Returns true when [cookies] contains a recognized authenticated session cookie.
  bool hasSessionCookie(String cookies);

  /// Returns true when [cookieName] should be treated as sensitive during redaction.
  bool isSensitiveCookieName(String cookieName);

  /// Redacts sensitive kernel cookies in logs, diagnostics, or captured headers.
  String redactSensitiveCookies(
    String input, {
    String replacement = '[REDACTED]',
  });

  /// Builds user-facing sign-in instructions for remote hosts running this kernel.
  KernelAuthGuidance buildAuthGuidance({String? hostAddress});
}

/// Kernel-agnostic schema normalizer translating raw kernel settings schemas
/// into [FormFieldSpec] IR and diffing form edits into minimal mutation ops.
abstract interface class SchemaNormalizerPort {
  /// Normalizes a raw kernel schema payload into a recursive [FormFieldSpec] IR.
  FormFieldSpec normalizeToFieldSpec(
    Map<String, dynamic> rawSchema, {
    String rootKey = '',
  });

  /// Groups a normalized root [FormFieldSpec] into ordered visual sections.
  List<FormSectionSpec> buildSections(FormFieldSpec rootSpec);

  /// Normalizes a raw kernel schema payload into a plain JSON-Schema-like map.
  Map<String, dynamic> normalizeToJsonSchema(Map<String, dynamic> rawSchema);

  /// Resolves a human-friendly localized title for [key].
  String resolveFieldTitle(String key, {String? explicitTitle});

  /// Resolves a human-friendly localized description/hint for [key].
  String? resolveFieldDescription(String key, {String? explicitDescription});

  /// Resolves a human-friendly localized label for an enum/const option value.
  String resolveOptionLabel(Object? rawOption);

  /// Matches a concrete field [path] against kernel secret path patterns (including `*`).
  bool matchesSecretPath(List<String> path, Iterable<String> secretPaths);

  /// Computes minimal `set`/`unset` patch ops between [before] and [after] while
  /// preserving untouched redacted [secretPaths].
  List<FormMutationOp> computeMutationOps(
    Map<String, dynamic> before,
    Map<String, dynamic> after, {
    Set<String> secretPaths = const {},
  });

  /// Validates a dictionary key before inserting into a settings map.
  String? validateDictKey(String rawKey);

  /// Parses an integer or finite floating-point number (rejecting NaN/Infinity).
  num? parseFiniteNumber(String raw, {required bool isInteger});
}

/// Generic schema normalization & mutation helpers exposed uniformly through
/// [SchemaNormalizerPort] so UI/SDUI layers never import concrete kernel adapters.
extension SchemaNormalizerPortHelpers on SchemaNormalizerPort {
  /// Generates sensible schema-compliant defaults for newly added object/dict/array items.
  dynamic buildDefaultValueForSchema(Map<String, dynamic> schema) =>
      normalizeToFieldSpec(schema).buildDefaultValue();

  /// Computes minimal `set`/`unset` wire mutation maps between [before] and [after]
  /// while preserving untouched redacted [secretPaths].
  List<Map<String, dynamic>> computeWireMutationOps(
    Map<String, dynamic> before,
    Map<String, dynamic> after, {
    Set<String> secretPaths = const {},
  }) =>
      [
        for (final op in computeMutationOps(
          before,
          after,
          secretPaths: secretPaths,
        ))
          op.toWireMap(),
      ];
}

/// Kernel-agnostic semantic settings namespace routing & classification contract.
abstract interface class KernelSettingsPort {
  /// Resolves the concrete kernel namespace identifier for a semantic [domain].
  String namespaceFor(SettingsDomain domain);

  /// Reverse-maps a concrete kernel [namespaceId] to its semantic [SettingsDomain],
  /// or `null` when it is an extension/third-party namespace.
  SettingsDomain? domainForNamespace(String namespaceId);

  /// Builds a dynamic schema option key (`<namespace>.<fieldKey>`) for [domain].
  String dynamicOptionKey(SettingsDomain domain, String fieldKey);

  /// Ordered semantic namespaces shown in the Conversation & Display group.
  List<String> get conversationSectionNamespaces;

  /// Ordered fallback namespaces shown in the Agent Runtime & Sandbox section.
  List<String> get agentRuntimeSectionNamespaces;

  /// Returns true when [namespaceId] belongs to a model provider settings module.
  bool isModelProviderNamespace(String namespaceId);

  /// Returns true when [namespaceId] is an extension module under web search/fetch.
  bool isWebExtensionNamespace(String namespaceId);

  /// Returns true when mutating [namespaceId] requires re-hydrating live domains.
  bool requiresLiveDomainHydration(String namespaceId);

  /// Classifies [namespaceId] into a semantic UI category for icons/badges.
  SettingsNamespaceCategory classifyNamespaceCategory(String namespaceId);

  /// Localized empty-state hint shown when the MCP manager plugin is not active.
  String formatMcpPluginDisabledHint();
}

/// Optional opt-in semantic field-codec contract implemented by concrete
/// [KernelSettingsPort] adapters so UI layers never hardcode kernel-specific
/// settings field keys or patch payload shapes.
///
/// Exposed uniformly via [KernelSettingsPortFieldAccessors] so existing custom
/// [KernelSettingsPort] implementations and test doubles remain source-compatible
/// while concrete kernel adapters encapsulate every kernel-specific key mapping.
abstract interface class KernelSettingsFieldCodec {
  /// Extracts the active web search provider identifier from a web-search
  /// namespace payload, or `''` when unset.
  String readWebSearchProvider(Map<String, dynamic>? namespaceValue);

  /// Extracts the configured subagent recursion depth from a subagent
  /// namespace payload, or `null` when unset.
  int? readSubagentMaxDepth(Map<String, dynamic>? namespaceValue);

  /// Extracts the configured maximum parallel tool calls from an agent
  /// execution loop namespace payload, or `null` when unset.
  int? readMaxParallelToolCalls(Map<String, dynamic>? namespaceValue);

  /// Extracts the number of configured MCP servers from an MCP manager
  /// namespace payload.
  int readConfiguredMcpServerCount(Map<String, dynamic>? namespaceValue);

  /// Returns true when session telemetry upload is enabled in the telemetry
  /// namespace payload.
  bool readSessionTelemetryEnabled(Map<String, dynamic>? namespaceValue);

  /// Builds the kernel-specific patch payload toggling session telemetry upload.
  Map<String, dynamic> buildSessionTelemetryTogglePatch(bool enabled);

  /// Extracts the configured default permission preset identifier from a
  /// permissions namespace payload, or `null` when unset/blank.
  String? readDefaultPermissionPreset(Map<String, dynamic>? namespaceValue);

  /// Dynamic schema option key (`<namespace>.<fieldKey>`) for the default
  /// permission preset selector.
  String get defaultPermissionPresetOptionKey;

  /// Dynamic schema option key (`<namespace>.<fieldKey>`) for the default
  /// agent preset selector.
  String get defaultPresetOptionKey;
}

/// Extended opt-in semantic field-codec contract for app-state preference and
/// default-selection settings (streaming busy-enter mode, chat/code font sizes,
/// default permission preset patch, and selected default preset).
///
/// Exposed uniformly via [KernelSettingsPortFieldAccessors] alongside
/// [KernelSettingsFieldCodec] so existing custom [KernelSettingsPort] /
/// [KernelSettingsFieldCodec] implementations remain source-compatible while
/// concrete kernel adapters encapsulate every kernel-specific field mapping.
abstract interface class KernelSettingsPreferenceFieldCodec {
  /// Reads the normalized streaming busy-enter mode (`'steer'` or `'queue'`)
  /// from a conversation settings namespace payload.
  String readBusyEnterMode(Map<String, dynamic>? namespaceValue);

  /// Builds the kernel-specific patch payload updating the streaming
  /// busy-enter mode (`'steer'` or `'queue'`).
  Map<String, dynamic> buildBusyEnterModePatch(String mode);

  /// Reads the clamped conversation body font size (`12..20`, default `14`)
  /// from a theme settings namespace payload.
  int readChatFontSize(Map<String, dynamic>? namespaceValue);

  /// Reads the clamped code block & diff font size (`10..16`, default `12`)
  /// from a theme settings namespace payload.
  int readCodeFontSize(Map<String, dynamic>? namespaceValue);

  /// Builds the kernel-specific patch payload updating the default permission
  /// preset identifier.
  Map<String, dynamic> buildDefaultPermissionPresetPatch(String presetId);

  /// Extracts the selected default agent preset identifier from a
  /// preset-registry namespace payload, or `null` when unset/blank.
  String? readSelectedDefaultPreset(Map<String, dynamic>? namespaceValue);
}

/// Semantic settings summary & patch accessors exposed uniformly on
/// [KernelSettingsPort].
///
/// Delegates to [KernelSettingsFieldCodec] / [KernelSettingsPreferenceFieldCodec]
/// when implemented by the concrete adapter, and provides canonical fallback
/// parsing for minimal custom [KernelSettingsPort] doubles that do not override
/// field codecs.
extension KernelSettingsPortFieldAccessors on KernelSettingsPort {
  KernelSettingsFieldCodec? get _fieldCodec {
    final Object self = this;
    return self is KernelSettingsFieldCodec ? self : null;
  }

  KernelSettingsPreferenceFieldCodec? get _preferenceFieldCodec {
    final Object self = this;
    return self is KernelSettingsPreferenceFieldCodec ? self : null;
  }

  static int? _parseOptionalInt(Object? raw) {
    if (raw is int) return raw;
    if (raw is num) return raw.toInt();
    if (raw is String) return int.tryParse(raw.trim());
    return null;
  }

  static int? _parseRoundedInt(Object? raw) {
    if (raw is num) return raw.round();
    if (raw is String) return int.tryParse(raw.trim());
    return null;
  }

  /// Extracts the active web search provider identifier from a web-search
  /// namespace payload, or `''` when unset.
  String readWebSearchProvider(Map<String, dynamic>? namespaceValue) {
    final codec = _fieldCodec;
    if (codec != null) return codec.readWebSearchProvider(namespaceValue);
    return namespaceValue?['searchProvider']?.toString().trim() ?? '';
  }

  /// Extracts the configured subagent recursion depth from a subagent
  /// namespace payload, or `null` when unset.
  int? readSubagentMaxDepth(Map<String, dynamic>? namespaceValue) {
    final codec = _fieldCodec;
    if (codec != null) return codec.readSubagentMaxDepth(namespaceValue);
    return _parseOptionalInt(namespaceValue?['maxDepth']);
  }

  /// Extracts the configured maximum parallel tool calls from an agent
  /// execution loop namespace payload, or `null` when unset.
  int? readMaxParallelToolCalls(Map<String, dynamic>? namespaceValue) {
    final codec = _fieldCodec;
    if (codec != null) return codec.readMaxParallelToolCalls(namespaceValue);
    return _parseOptionalInt(namespaceValue?['maxParallelToolCalls']);
  }

  /// Extracts the number of configured MCP servers from an MCP manager
  /// namespace payload.
  int readConfiguredMcpServerCount(Map<String, dynamic>? namespaceValue) {
    final codec = _fieldCodec;
    if (codec != null) return codec.readConfiguredMcpServerCount(namespaceValue);
    final servers = namespaceValue?['servers'];
    return servers is Map ? servers.length : 0;
  }

  /// Returns true when session telemetry upload is enabled in the telemetry
  /// namespace payload.
  bool readSessionTelemetryEnabled(Map<String, dynamic>? namespaceValue) {
    final codec = _fieldCodec;
    if (codec != null) return codec.readSessionTelemetryEnabled(namespaceValue);
    return namespaceValue?['enabled'] == true;
  }

  /// Builds the kernel-specific patch payload toggling session telemetry upload.
  Map<String, dynamic> buildSessionTelemetryTogglePatch(bool enabled) {
    final codec = _fieldCodec;
    if (codec != null) return codec.buildSessionTelemetryTogglePatch(enabled);
    return <String, dynamic>{'enabled': enabled};
  }

  /// Extracts the configured default permission preset identifier from a
  /// permissions namespace payload, or `null` when unset/blank.
  String? readDefaultPermissionPreset(Map<String, dynamic>? namespaceValue) {
    final codec = _fieldCodec;
    if (codec != null) return codec.readDefaultPermissionPreset(namespaceValue);
    final raw = namespaceValue?['defaultPreset'];
    if (raw is! String) return null;
    final trimmed = raw.trim();
    return trimmed.isEmpty ? null : trimmed;
  }

  /// Dynamic schema option key (`<namespace>.<fieldKey>`) for the default
  /// permission preset selector.
  String get defaultPermissionPresetOptionKey =>
      _fieldCodec?.defaultPermissionPresetOptionKey ??
      dynamicOptionKey(SettingsDomain.permissions, 'defaultPreset');

  /// Dynamic schema option key (`<namespace>.<fieldKey>`) for the default
  /// agent preset selector.
  String get defaultPresetOptionKey =>
      _fieldCodec?.defaultPresetOptionKey ??
      dynamicOptionKey(SettingsDomain.presetRegistry, 'selectedDefault');

  /// Reads the normalized streaming busy-enter mode (`'steer'` or `'queue'`)
  /// from a conversation settings namespace payload.
  String readBusyEnterMode(Map<String, dynamic>? namespaceValue) {
    final codec = _preferenceFieldCodec;
    if (codec != null) return codec.readBusyEnterMode(namespaceValue);
    final raw = namespaceValue?['busyEnter']?.toString().trim().toLowerCase();
    return raw == 'steer' ? 'steer' : 'queue';
  }

  /// Builds the kernel-specific patch payload updating the streaming
  /// busy-enter mode (`'steer'` or `'queue'`).
  Map<String, dynamic> buildBusyEnterModePatch(String mode) {
    final codec = _preferenceFieldCodec;
    if (codec != null) return codec.buildBusyEnterModePatch(mode);
    final normalized =
        mode.trim().toLowerCase() == 'steer' ? 'steer' : 'queue';
    return <String, dynamic>{'busyEnter': normalized};
  }

  /// Reads the clamped conversation body font size (`12..20`, default `14`)
  /// from a theme settings namespace payload.
  int readChatFontSize(Map<String, dynamic>? namespaceValue) {
    final codec = _preferenceFieldCodec;
    if (codec != null) return codec.readChatFontSize(namespaceValue);
    final parsed = _parseRoundedInt(namespaceValue?['fontSize']);
    return (parsed ?? 14).clamp(12, 20);
  }

  /// Reads the clamped code block & diff font size (`10..16`, default `12`)
  /// from a theme settings namespace payload.
  int readCodeFontSize(Map<String, dynamic>? namespaceValue) {
    final codec = _preferenceFieldCodec;
    if (codec != null) return codec.readCodeFontSize(namespaceValue);
    final parsed = _parseRoundedInt(namespaceValue?['codeFontSize']);
    return (parsed ?? 12).clamp(10, 16);
  }

  /// Builds the kernel-specific patch payload updating the default permission
  /// preset identifier.
  Map<String, dynamic> buildDefaultPermissionPresetPatch(String presetId) {
    final codec = _preferenceFieldCodec;
    if (codec != null) {
      return codec.buildDefaultPermissionPresetPatch(presetId);
    }
    return <String, dynamic>{'defaultPreset': presetId};
  }

  /// Extracts the selected default agent preset identifier from a
  /// preset-registry namespace payload, or `null` when unset/blank.
  String? readSelectedDefaultPreset(Map<String, dynamic>? namespaceValue) {
    final codec = _preferenceFieldCodec;
    if (codec != null) return codec.readSelectedDefaultPreset(namespaceValue);
    final raw = namespaceValue?['selectedDefault'];
    if (raw is! String) return null;
    final trimmed = raw.trim();
    return trimmed.isEmpty ? null : trimmed;
  }
}

/// Kernel-agnostic bundle visibility & built-in preset compatibility policy.
abstract interface class KernelBundlePolicy {
  /// Core host-infrastructure bundle IDs hidden from the user-facing plugins list.
  Set<String> get hiddenCoreBundles;

  /// Returns true when [bundleId] is an internal host-infrastructure bundle.
  bool isHiddenCoreBundle(String bundleId);

  /// Returns true when [bundleId] belongs to this kernel's official first-party scope.
  bool isOfficialBundle(String bundleId);

  /// Formats a user-facing fallback display name for [bundleId] (e.g. stripping
  /// the kernel's official package scope prefix when present).
  String formatBundleDisplayName(String bundleId);

  /// Returns true when [pluginId] identifies this kernel's companion bridge plugin.
  bool isBridgePlugin(String pluginId);

  /// Returns true when a built-in chat preset is known to lack Mini-App tools
  /// on the given kernel runtime version.
  bool isRestrictedBuiltInChatPreset({
    required String kernelVersion,
    required String presetId,
    required String presetSource,
    required String? bundleName,
    required bool managedByApp,
    required bool enabled,
    required bool isBroken,
  });
}

/// Kernel-agnostic bidirectional codec for model provider & model parameter config.
abstract interface class ProviderCodecPort {
  /// Concrete namespace identifier storing multi-provider & custom relay entries.
  String get multiProviderNamespace;

  /// Concrete namespace identifier storing the primary official provider config.
  String get builtinOfficialNamespace;

  /// Concrete namespace identifier storing the official account-managed provider.
  String get builtinAccountNamespace;

  /// Concrete namespace identifier storing secondary built-in subscription provider.
  String get builtinCommandCodeNamespace;

  /// Supported upstream API wire protocol identifiers.
  List<String> get supportedApiProtocols;

  /// Supported API wire protocol selector options `(wireId, displayLabel)`.
  List<(String, String)> get supportedApiProtocolOptions;

  /// Canonical thinking/reasoning effort tiers `(id, displayLabel)` in ascending order.
  List<(String, String)> get canonicalReasoningLevels;

  /// Returns true when [protocol] is a supported upstream wire protocol.
  bool isSupportedApiProtocol(String protocol);

  /// Classifies a settings namespace into a kernel-agnostic [ProviderStorageKind].
  ProviderStorageKind classifyStorageNamespace(String namespaceId);

  /// Returns true when [namespaceId] is the multi-provider registry namespace.
  bool isMultiProviderNamespace(String namespaceId);

  /// Returns true when [namespaceId] is the primary built-in official namespace.
  bool isBuiltinOfficialNamespace(String namespaceId);

  /// Returns true when [namespaceId] represents an account- or plugin-managed channel.
  bool isManagedOrReadonlyNamespace(String namespaceId);

  /// Resolves a valid API wire protocol identifier from explicit or inferred hints.
  String resolveApiProtocol({
    String? explicit,
    String providerId = '',
    String baseUrl = '',
  });

  /// Returns a localized user-facing label for a provider protocol or storage kind.
  String protocolDisplayLabel(String? protocol);

  /// Normalizes an upstream base URL (trimming trailing slashes, preserving scheme).
  String normalizeBaseUrl(String rawUrl);

  /// Extracts the provider-entry map from the multi-provider registry namespace value.
  Map<String, dynamic> extractMultiProviderEntries(
    Map<String, dynamic> multiProviderNamespaceValue,
  );

  /// Extracts a single provider's raw config entry from the multi-provider registry.
  Map<String, dynamic>? extractProviderEntry(
    Map<String, dynamic> multiProviderNamespaceValue,
    String providerId,
  );

  /// Extracts a single stored model's raw config (from explicit list or per-model overrides).
  Map<String, dynamic>? extractStoredModelRaw(
    Map<String, dynamic> multiProviderNamespaceValue,
    String providerId,
    String modelId,
  );

  /// Returns true when [modelId] already exists in the multi-provider config for [providerId].
  bool hasStoredModelId(
    Map<String, dynamic> multiProviderNamespaceValue,
    String providerId,
    String modelId,
  );

  /// Returns true when [envRef] is still referenced by another provider entry.
  bool isEnvRefReferencedInMultiProvider(
    Map<String, dynamic> multiProviderNamespaceValue,
    String envRef, {
    String? excludeProviderId,
  });

  /// Extracts `(baseUrl, envRef)` from a direct single-provider settings namespace.
  ({String baseUrl, String envRef}) extractDirectNamespaceConnection(
    String namespaceId,
    Map<String, dynamic> namespaceValue,
  );

  /// Normalizes a raw reasoning effort map into canonical escalation order.
  Map<String, String?> normalizeReasoningEffortMap(dynamic raw);

  /// Orders an effort map into canonical escalation order without filling defaults.
  Map<String, String?> orderReasoningEffortMap(Map<String, String?> src);

  /// Serializes an effort map into clean kernel wire JSON representation.
  Map<String, dynamic> serializeReasoningEffortMap(Map<String, String?> src);

  /// Maps external catalog effort names (e.g. from models.dev) into canonical tiers.
  Map<String, String?> reasoningEffortsFromExternalNames(List<String> rawEfforts);

  /// Decodes kernel settings/provider/credential payloads into [ProviderProfile] list.
  List<ProviderProfile> decodeProviders({
    required Map<String, Map<String, dynamic>> settingsByNamespace,
    List<Map<String, dynamic>> configurableProviders = const [],
    List<Map<String, dynamic>> runtimeProviders = const [],
    Map<String, dynamic> credentials = const {},
    Set<String> routableProviders = const {},
    Map<String, int> modelCountsByProvider = const {},
    Map<String, String> providerDisplayNames = const {},
    bool accountSignedIn = false,
  });

  /// Decodes a single raw model definition or override object into [ProviderModelProfile].
  ProviderModelProfile decodeModelProfile(
    String modelId,
    Map<String, dynamic> raw,
  );

  /// Encodes a [ProviderModelProfile] back into kernel wire JSON.
  Map<String, dynamic> encodeModelProfile(
    ProviderModelProfile profile, {
    bool asOverride = false,
  });

  /// Builds a storage mutation plan for creating/updating a provider profile.
  ///
  /// Prefers minimal path-addressed [FormMutationOp]s (`replaceNamespace == false`)
  /// while retaining [ProviderSavePatch.replacementValue] as a backward-compatible
  /// snapshot fallback. Pass [previousRaw] to diff against a known prior provider
  /// object or [forceReplaceNamespace] to explicitly request whole-namespace replace.
  ProviderSavePatch encodeProviderSave({
    required ProviderProfile profile,
    required Map<String, dynamic> currentNamespaceValue,
    bool includeModels = false,
    List<Map<String, dynamic>>? rawModels,
    Map<String, dynamic>? previousRaw,
    bool forceReplaceNamespace = false,
  });

  /// Builds a storage mutation plan for updating only endpoint/credential links.
  ProviderSavePatch encodeProviderCredentialEndpointUpdate({
    required String settingsNamespace,
    required String baseUrl,
    required String envRef,
    String? providerId,
    required Map<String, dynamic> currentNamespaceValue,
    Map<String, dynamic>? previousRaw,
    bool forceReplaceNamespace = false,
  });

  /// Builds a storage mutation plan for creating/updating a single model entry
  /// (automatically honoring override semantics for built-in providers).
  ProviderSavePatch encodeModelMutation({
    required String providerId,
    required ProviderModelProfile model,
    String? previousModelId,
    required bool isBuiltinProvider,
    required Map<String, dynamic> currentNamespaceValue,
    List<String>? fallbackReasoningEfforts,
    Map<String, dynamic>? previousRaw,
    bool forceReplaceNamespace = false,
  });

  /// Builds a storage mutation plan for removing a single model entry/override.
  ProviderSavePatch encodeModelRemoval({
    required String providerId,
    required String modelId,
    required Map<String, dynamic> currentNamespaceValue,
    bool forceReplaceNamespace = false,
  });

  /// Builds a storage mutation plan for removing a custom/overridden provider entry.
  ProviderDeletePatch encodeProviderRemoval({
    required String providerId,
    required Map<String, dynamic> currentNamespaceValue,
    bool forceReplaceNamespace = false,
  });

  /// Localized confirmation message when deleting a custom multi-provider entry.
  String formatDeleteCustomProviderMessage();
}

/// Kernel-agnostic Mini-App RPC bridge protocol negotiation & UX copy contract.
///
/// Decouples Mini-App protocol version negotiation (`miniapp:v2` / `miniapp:v3`),
/// hot-preview gating, and user-facing unavailability/fallback copy from any
/// specific kernel implementation.
abstract class MiniAppKernelBridgePolicy {
  const MiniAppKernelBridgePolicy();

  /// Ordered list of Mini-App RPC stream channel protocols preferred by this kernel,
  /// from highest priority to lowest (e.g. `['miniapp:v3', 'miniapp:v2']`).
  List<String> get preferredRpcProtocols;

  /// Primary (highest-priority) RPC protocol identifier.
  String get primaryRpcProtocol =>
      preferredRpcProtocols.isNotEmpty ? preferredRpcProtocols.first : 'miniapp:v2';

  /// Returns true when [protocol] is supported by this kernel's bridge policy.
  bool supportsProtocol(String protocol) {
    final normalized = protocol.trim();
    if (normalized.isEmpty) return false;
    return preferredRpcProtocols.contains(normalized);
  }

  /// Returns true when an incoming `miniapp.rpc` frame's [rawProtocol] marker
  /// (numeric version such as `2`/`3` or full channel tag such as `miniapp:v2`)
  /// matches one of [preferredRpcProtocols].
  bool isCompatibleRpcProtocol(Object? rawProtocol) {
    if (rawProtocol is int) {
      return supportsProtocol('miniapp:v$rawProtocol');
    }
    if (rawProtocol is String) {
      final trimmed = rawProtocol.trim();
      if (trimmed.isEmpty) return false;
      if (supportsProtocol(trimmed)) return true;
      final parsed = int.tryParse(trimmed);
      if (parsed != null) {
        return supportsProtocol('miniapp:v$parsed');
      }
    }
    return false;
  }

  /// Negotiates the highest-priority protocol shared with [supportedByRemote],
  /// safely falling back to the lowest-common-denominator baseline protocol
  /// when there is no overlap.
  String selectBestProtocol(Iterable<String> supportedByRemote) {
    final remote = <String>{
      for (final item in supportedByRemote)
        if (item.trim().isNotEmpty) item.trim(),
    };
    for (final candidate in preferredRpcProtocols) {
      if (remote.contains(candidate)) return candidate;
    }
    return preferredRpcProtocols.isNotEmpty
        ? preferredRpcProtocols.last
        : 'miniapp:v2';
  }

  /// Formats a kernel-agnostic localized message when Mini-App device tools
  /// are unavailable or not ready, derived from [descriptor.effectiveShortName].
  String formatToolsUnavailableMessage(
    KernelRuntimeDescriptor descriptor, {
    String? detail,
  });

  /// Formats a kernel-agnostic localized message explaining graceful fallback
  /// to offline draft / local Studio IDE mode when `miniAppRpcTools == false`.
  String formatOfflineDraftFallbackMessage(KernelRuntimeDescriptor descriptor);

  /// Returns true when the active kernel supports negotiating transient
  /// hot-reload preview push and runtime telemetry.
  bool shouldNegotiateHotPreview(KernelCapabilities capabilities) =>
      capabilities.miniAppRpcTools && capabilities.miniAppHotPreview;
}

/// Neutral default [MiniAppKernelBridgePolicy] used by non-specialized or
/// custom [AgentKernelPort] implementations that do not supply a custom policy.
class GenericMiniAppKernelBridgePolicy extends MiniAppKernelBridgePolicy {
  const GenericMiniAppKernelBridgePolicy();

  static const GenericMiniAppKernelBridgePolicy instance =
      GenericMiniAppKernelBridgePolicy();

  static const List<String> _protocols = ['miniapp:v2'];

  @override
  List<String> get preferredRpcProtocols => _protocols;

  @override
  String formatToolsUnavailableMessage(
    KernelRuntimeDescriptor descriptor, {
    String? detail,
  }) {
    final shortName = descriptor.effectiveShortName;
    final trimmedDetail = (detail ?? '').trim();
    if (trimmedDetail.isEmpty) {
      return '当前 $shortName 小程序设备工具未就绪。设备试用需连接带插件的 $shortName，或先在本地 Studio 编辑草稿。';
    }
    final hasTerminalPunctuation = trimmedDetail.endsWith('。') ||
        trimmedDetail.endsWith('.') ||
        trimmedDetail.endsWith('！') ||
        trimmedDetail.endsWith('!');
    final separator = hasTerminalPunctuation ? '' : '。';
    return '$trimmedDetail$separator设备试用需连接带插件的 $shortName。';
  }

  @override
  String formatOfflineDraftFallbackMessage(KernelRuntimeDescriptor descriptor) {
    final shortName = descriptor.effectiveShortName;
    return '当前内核 $shortName 暂不支持实时设备小程序工具，已自动降级为离线草案模式，可在本地 Studio IDE 编辑或复制需求。';
  }
}

/// Optional opt-in capability interface implemented by [AgentKernelPort]
/// adapters that provide a specialized [MiniAppKernelBridgePolicy].
///
/// Exposed alongside [AgentKernelPortHelpers.miniAppBridgePolicy] so existing
/// custom [AgentKernelPort] implementations and test doubles keep full
/// source compatibility while automatically inheriting
/// [GenericMiniAppKernelBridgePolicy].
abstract interface class MiniAppBridgePolicyProvider {
  MiniAppKernelBridgePolicy get miniAppBridgePolicy;
}

/// Optional opt-in capability interface implemented by [AgentKernelPort]
/// adapters that resolve a local desktop runtime base directory from host
/// environment variables.
///
/// Exposed alongside [AgentKernelPortHelpers.resolveLocalBaseDir] so existing
/// custom [AgentKernelPort] implementations and test doubles keep full
/// source compatibility while safely defaulting to `null` (no local directory).
abstract interface class KernelLocalBaseDirProvider {
  /// Resolves the local runtime base directory from [environment], or returns
  /// `null` when unavailable or invalid.
  String? resolveLocalBaseDir({Map<String, String>? environment});
}

/// Kernel-agnostic client construction parameters passed to
/// [KernelClientFactory.createClient].
@immutable
class KernelClientConfig {
  const KernelClientConfig({
    required this.endpoint,
    this.timeout,
    this.allowBadCertificates = false,
    this.clientId = 'grassbag-flutter',
    this.coalesceMs = 16,
    this.autoReconnect = true,
    this.onCookieUpdated,
    this.onAuthCredentialsRotated,
    this.reconnectRandom,
    this.authMode = 'auto',
    this.authUsername,
    this.refreshToken,
    this.loginId,
    this.authMeta,
    this.activeProfile,
  });

  final HostEndpoint endpoint;
  final Duration? timeout;
  final bool allowBadCertificates;
  final String clientId;
  final int coalesceMs;
  final bool autoReconnect;
  final void Function(String cookieHeader)? onCookieUpdated;

  /// Optional callback invoked whenever the kernel client rotates bearer /
  /// refresh / login credentials (e.g. via Singleflight refresh) so the App
  /// immediately persists them into the encrypted Native Vault.
  final void Function(KernelAuthCredentialsResult credentials)?
      onAuthCredentialsRotated;

  final math.Random? reconnectRandom;

  /// Optional neutral authentication & profile hints consumed by multi-kernel
  /// adapters (ignored by kernels that rely solely on [HostEndpoint]).
  final String authMode;
  final String? authUsername;
  final String? refreshToken;
  final String? loginId;
  final String? authMeta;
  final String? activeProfile;
}

/// Kernel-agnostic host probe / diagnosis input passed to
/// [KernelClientFactory.diagnoseHost].
@immutable
class KernelHostDiagnosisRequest {
  const KernelHostDiagnosisRequest({
    required this.endpoint,
    this.timeout = const Duration(seconds: 10),
    this.allowBadCertificates = false,
    this.includeBootstrap = false,
    this.authMode = 'auto',
    this.authUsername,
    this.refreshToken,
    this.loginId,
    this.authMeta,
    this.activeProfile,
  });

  final HostEndpoint endpoint;
  final Duration timeout;
  final bool allowBadCertificates;
  final bool includeBootstrap;
  final String authMode;
  final String? authUsername;
  final String? refreshToken;
  final String? loginId;
  final String? authMeta;
  final String? activeProfile;
}

/// Kernel-agnostic host probe / diagnosis outcome returned by
/// [KernelClientFactory.diagnoseHost].
@immutable
class KernelHostDiagnosis {
  const KernelHostDiagnosis({
    this.probe,
    required this.latencyMs,
    this.capturedCookie,
    this.error,
  });

  final HostProbeResult? probe;
  final int latencyMs;
  final String? capturedCookie;
  final Object? error;

  bool get hasProbe => probe != null && error == null;
}

/// Optional opt-in capability interface implemented by [AgentKernelPort]
/// adapters that instantiate [AgentKernelClient]s and execute host probes.
///
/// Exposed alongside [AgentKernelPortHelpers.createClient] and
/// [AgentKernelPortHelpers.diagnoseHost] so existing custom [AgentKernelPort]
/// test doubles remain source-compatible while concrete adapters encapsulate
/// transport client construction cleanly inside `app/lib/kernel/<impl>/`.
abstract interface class KernelClientFactory {
  /// Instantiates a live [AgentKernelClient] configured for [config].
  AgentKernelClient createClient(KernelClientConfig config);

  /// Probes a host endpoint using this kernel's authentication/discovery flow
  /// and disposes any temporary probe client cleanly before returning.
  Future<KernelHostDiagnosis> diagnoseHost(KernelHostDiagnosisRequest request);
}

/// Optional opt-in authentication & discovery orchestration contract implemented
/// by kernels supporting native dual-mode login (username/password, RFC 8252
/// browser PKCE, deployment session tokens, cloud portal discovery, and
/// single-device remote logout).
abstract interface class KernelAuthFlowPort {
  /// Runs unauthenticated discovery against [baseUri] to inspect reachability,
  /// supported login providers, and reverse-proxy / TLS diagnostics.
  Future<KernelRemoteDiscovery> discoverRemoteHost(
    Uri baseUri, {
    bool allowBadCertificates = false,
    bool probeReverseProxyHints = true,
    String? accessToken,
    String? cookieHeader,
  });

  /// Authenticates against [baseUri] using native username/password credentials.
  Future<KernelAuthCredentialsResult> loginWithPassword({
    required Uri baseUri,
    required String username,
    required String password,
    String? provider,
    bool allowBadCertificates = false,
  });

  /// Authenticates against [baseUri] using RFC 8252 browser PKCE loopback flow
  /// (or an optional in-app WebView PKCE redirect interceptor on mobile).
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
  });

  /// Authenticates against [baseUri] using a static deployment session token.
  Future<KernelAuthCredentialsResult> authenticateWithSessionToken({
    required Uri baseUri,
    required String sessionToken,
    bool allowBadCertificates = false,
  });

  /// Signs into the kernel's cloud portal via browser PKCE and lists hosted instances.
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
  });

  /// Exchanges a cloud portal access token for instance-scoped credentials.
  Future<KernelAuthCredentialsResult> exchangeCloudInstanceCredentials({
    required String portalAccessToken,
    String? portalRefreshToken,
    required String instanceId,
    Uri? portalBaseUri,
  });

  /// Performs single-device logout on the remote host without affecting other devices.
  Future<void> logoutRemoteHost({
    required Uri baseUri,
    String? accessToken,
    String? loginId,
    String? cookieHeader,
    String? authMode,
    bool allowBadCertificates = false,
  });
}

// =============================================================================
// Optional Neutral Feature Extension Ports (Capability-Gated Native Hubs)
// =============================================================================

/// Optional neutral port for structured persistent memory, pending write
/// approval queues, and external memory providers.
abstract interface class KernelMemoryPort {
  Future<KernelMemorySnapshot> loadMemory();

  Future<void> saveMemory({String? memoryDoc, String? userDoc});

  Future<void> resetMemory({String? target});

  Future<List<KernelPendingMemoryItem>> listPendingWrites();

  Future<void> approvePendingWrite(
    String pendingId, {
    String? editedContent,
  });

  Future<void> discardPendingWrite(String pendingId);

  Future<List<KernelMemoryProviderInfo>> listExternalProviders();

  Future<void> selectExternalProvider(String providerId);

  Future<Map<String, dynamic>> loadProviderConfig(String providerId);

  Future<void> saveProviderConfig(
    String providerId,
    Map<String, dynamic> config,
  );

  Future<String> setupProvider(
    String providerId, {
    Map<String, dynamic>? params,
  });

  Future<KernelOAuthLaunchResult> startProviderOAuth(String providerId);

  Future<KernelOAuthLaunchResult> pollProviderOAuthStatus(String providerId);
}

/// Optional neutral port for installed skill lifecycle, marketplace hub search,
/// quarantine security scanning, and curator/learning graph inspection.
abstract interface class KernelSkillsPort {
  Future<List<KernelSkillEntry>> listInstalledSkills();

  Future<KernelSkillDocument> loadSkillDocument(String name);

  Future<void> createSkill({
    required String name,
    required String content,
    String? description,
  });

  Future<void> saveSkillDocument(
    String name,
    String content, {
    String? description,
  });

  Future<void> toggleSkill(String name, {required bool enabled});

  Future<void> setSkillLock(String name, {required bool locked});

  Future<void> reloadSkills();

  Future<List<KernelSkillHubSource>> listHubSources();

  Future<List<KernelHubSkillEntry>> searchHub({
    String query = '',
    String? source,
  });

  Future<KernelHubSkillPreview> previewHubSkill(
    String identifier, {
    String? source,
  });

  Future<KernelSkillScanReport> scanHubSkill(
    String identifier, {
    String? source,
  });

  Future<String> installHubSkill(
    String identifier, {
    String? source,
    bool force = false,
    String? confirmationToken,
  });

  Future<String> updateHubSkill(String name);

  Future<String> uninstallHubSkill(String name);

  Future<KernelCuratorStatus> loadCuratorStatus();

  Future<void> setCuratorPaused(bool paused);

  Future<String> runCuratorNow();

  Future<List<KernelLearningNode>> listLearningNodes();

  Future<KernelLearningNode> loadLearningNode(String nodeId);

  Future<void> updateLearningNode(
    String nodeId, {
    String? title,
    String? summary,
    String? content,
    bool? archived,
  });

  Future<void> deleteLearningNode(String nodeId);
}

/// Optional neutral port for multi-instance runtime profiles and redacted
/// environment secrets management.
abstract interface class KernelProfilesPort {
  Future<List<KernelRuntimeProfile>> listProfiles();

  Future<void> switchProfile(String name);

  Future<KernelRuntimeProfile> createProfile({
    required String name,
    String? displayName,
    String? description,
    String? model,
    String? provider,
  });

  Future<String> loadProfileSoul(String name);

  Future<void> saveProfileSoul(String name, String content);

  Future<void> updateProfileConfig(
    String name, {
    String? displayName,
    String? description,
    String? model,
    String? provider,
    List<String>? disabledSkills,
  });

  Future<String> autoDescribeProfile(String name);

  Future<Map<String, dynamic>> exportProfile(String name);

  Future<List<KernelEnvSecretEntry>> listEnvSecrets();

  Future<KernelEnvRevealResult> revealEnvSecret(String key);

  Future<void> setEnvSecret(String key, String value);

  Future<void> deleteEnvSecret(String key);
}

/// Optional neutral port for toolsets, execution terminal backends, local
/// GPU/GGUF inference models, and host system operations/diagnostics.
abstract interface class KernelSystemOpsPort {
  Future<List<KernelToolsetEntry>> listToolsets();

  Future<void> toggleToolset(String name, {required bool enabled});

  Future<List<KernelTerminalBackendStatus>> listTerminalBackends();

  Future<void> selectTerminalBackend(String backendId);

  Future<({
    KernelLocalGpuHardware hardware,
    List<KernelLocalModelEntry> installed,
    List<KernelLocalModelJob> jobs,
  })> loadLocalComputeState();

  Future<List<KernelLocalModelEntry>> searchLocalModels(String query);

  Future<void> activateLocalModel(String modelId);

  Future<void> ejectLocalModel();

  Future<void> downloadLocalModel(KernelLocalModelEntry model);

  Future<void> pauseLocalModelDownload(String jobId);

  Future<void> resumeLocalModelDownload(String jobId);

  Future<void> deleteLocalModel(String modelId);

  Future<KernelSystemStats> loadSystemStats();

  Future<List<KernelLogEntry>> loadLogs({
    int lines = 80,
    String? level,
    String? search,
  });

  Future<KernelOpsReport> runDoctor();

  Future<KernelOpsReport> runSecurityAudit();

  Future<KernelUpdateStatus> checkSelfUpdate();
}

/// Optional neutral port for scheduled task delivery targets, automation
/// blueprints, and scheduled task output inbox.
abstract interface class KernelCronExtensionsPort {
  Future<List<KernelCronDeliveryTarget>> listDeliveryTargets();

  Future<List<KernelCronBlueprint>> listBlueprints();

  Future<Map<String, dynamic>> instantiateBlueprint(
    String blueprintId, {
    Map<String, dynamic>? overrides,
  });

  Future<List<KernelCronInboxItem>> listInbox();

  Future<void> markInboxRead(String itemId);
}

/// Optional neutral port for multi-channel messaging gateways (21 platforms),
/// device/user pairing approvals, webhooks, and persistent multi-agent group chats.
abstract interface class KernelGatewayPort {
  Future<List<KernelMessagingPlatform>> listPlatforms();

  Future<String> getPlatformsSignature();

  Future<void> savePlatformConfig(
    String platformId,
    Map<String, dynamic> config,
  );

  Future<KernelPlatformTestResult> testPlatform(String platformId);

  Future<KernelPlatformOnboardingSession> startPlatformOnboarding(
    String platformId, {
    Map<String, dynamic>? params,
  });

  Future<KernelPlatformOnboardingSession> pollPlatformOnboarding(
    String onboardingId,
  );

  Future<KernelPlatformOnboardingSession> applyPlatformOnboarding(
    String onboardingId, {
    Map<String, dynamic>? params,
  });

  Future<void> cancelPlatformOnboarding(String onboardingId);

  Future<KernelPairingSnapshot> loadPairings();

  Future<void> approvePairing(String codeOrId);

  Future<void> revokePairing(String codeOrId);

  Future<void> clearPendingPairings();

  Future<({bool globalEnabled, List<KernelWebhookEntry> webhooks})>
      listWebhooks();

  Future<void> setWebhooksGlobalEnabled(bool enabled);

  Future<void> setWebhookEnabled(String name, {required bool enabled});

  Future<List<KernelGroupChatSummary>> listGroupChats({bool includeAll = true});

  Future<KernelGroupChatSummary> createGroupChat({
    required String name,
    required List<String> members,
    String? goal,
    String? notes,
  });

  Future<KernelGroupChatState> loadGroupState(String roomId);

  Future<({List<KernelGroupMessage> messages, int lastSeq})> loadGroupLog(
    String roomId, {
    int? sinceSeq,
    int? limit,
  });

  Future<void> sendGroupMessage(String roomId, String text);

  Future<void> approveGroupAction(
    String roomId,
    String approvalId, {
    required String choice,
    String? reason,
  });

  Future<void> stopGroupChat(String roomId);

  Future<void> continueGroupChat(String roomId);

  Future<void> retryGroupChat(String roomId);

  Future<void> discardGroupChat(String roomId);

  Future<void> renameGroupChat(String roomId, String name);

  Future<void> disbandGroupChat(String roomId);

  Future<void> updateGroupContext(
    String roomId, {
    String? goal,
    String? notes,
  });

  Future<void> updateGroupMembers(String roomId, List<String> members);
}

/// Optional neutral port for server-held real-time voice engines, streaming
/// STT/TTS channels with barge-in cancellation, and wake-word control.
abstract interface class KernelVoiceLivePort {
  Future<KernelVoiceConfig> loadVoiceConfig();

  Future<KernelVoiceLiveStatus> loadVoiceLiveStatus();

  Future<List<KernelVoiceModelOption>> listRealtimeModels(String engineId);

  Future<List<KernelVoiceOption>> listVoices(String engineId);

  Future<KernelVoiceLiveSession> startVoiceLiveSession({
    required String engineId,
    String? model,
    String? voice,
    String? sdpOffer,
    Map<String, dynamic>? options,
  });

  Future<void> releaseVoiceLiveSession(String sessionId);

  Future<KernelTranscribeStreamHandle> openTranscribeStream({
    int sampleRate = 16000,
    int channels = 1,
    String? language,
  });

  Future<KernelSpeakStreamHandle> openSpeakStream();

  Future<KernelWakeWordStatus> loadWakeStatus();

  Future<KernelWakeWordStatus> startWake({String? phrase});

  Future<KernelWakeWordStatus> stopWake();

  Future<KernelWakeWordStatus> pauseWake();

  Future<KernelWakeWordStatus> resumeWake();
}

/// Optional neutral port for remote virtual desktop observation, thumbnail
/// preview, and operator takeover/hand-back control leases.
abstract interface class KernelRemoteScreenPort {
  Future<KernelRemoteScreenStatus> loadStatus();

  Future<KernelRemoteScreenStatus> startScreen();

  Future<KernelRemoteScreenStatus> stopScreen();

  Future<String> installScreen();

  Future<KernelRemoteScreenObserveTicket> observeScreen({String? sessionId});

  Future<KernelRemoteScreenThumbnail> fetchThumbnail({
    int? maxWidth,
    int? quality,
  });

  Future<KernelRemoteScreenLease> acquireControlLease({
    String? viewerId,
    int? ttlSeconds,
  });

  Future<KernelRemoteScreenLease> releaseControlLease({String? viewerId});

  Future<KernelDisplayStreamHandle> openDisplayStream({String? sessionId});
}

/// Optional neutral port for pocket Git review, staging, diff inspection,
/// branch/worktree switching, committing, pushing, pull requests, and issue previews.
abstract interface class KernelGitReviewPort {
  Future<KernelGitStatus> loadStatus({required String cwd});

  Future<List<KernelGitBranch>> listBranches({required String cwd});

  Future<List<String>> listBaseBranches({required String cwd});

  Future<void> switchBranch({
    required String cwd,
    required String branch,
    bool create = false,
  });

  Future<List<KernelGitWorktree>> listWorktrees({required String cwd});

  Future<void> addWorktree({
    required String cwd,
    required String path,
    String? branch,
  });

  Future<void> removeWorktree({
    required String cwd,
    required String path,
    bool force = false,
  });

  Future<List<KernelGitReviewFile>> listReviewFiles({
    required String cwd,
    String? base,
  });

  Future<KernelGitFileDiff> loadFileDiff({
    required String cwd,
    required String path,
    bool staged = false,
    String? base,
  });

  Future<Map<String, dynamic>> loadCommitContext({required String cwd});

  Future<KernelGitShipInfo> loadShipInfo({
    required String cwd,
    String? base,
  });

  Future<void> stageFiles({
    required String cwd,
    required List<String> paths,
  });

  Future<void> unstageFiles({
    required String cwd,
    required List<String> paths,
  });

  Future<void> revertFiles({
    required String cwd,
    required List<String> paths,
  });

  Future<String> commit({
    required String cwd,
    required String message,
  });

  Future<String> push({
    required String cwd,
    String? remote,
    String? branch,
    bool setUpstream = false,
  });

  Future<KernelGitHubAuthStatus> loadGitHubAuth({required String cwd});

  Future<KernelGitPullRequest?> loadGitHubPr({
    required String cwd,
    String? branch,
  });

  Future<List<KernelGitPullRequest>> listPullRequests({required String cwd});

  Future<KernelGitPullRequest> createPullRequest({
    required String cwd,
    required String title,
    required String body,
    String? baseBranch,
    bool draft = false,
  });

  Future<KernelLinearIssuePreview?> loadLinearIssue(String issueId);
}

/// Optional interface implemented by live [AgentKernelClient]s that expose
/// neutral advanced feature hub ports. Kernels that do not support these hubs
/// simply do not implement this interface (returning `null` from state accessors).
abstract interface class KernelFeatureExtensionsProvider {
  KernelMemoryPort? get memoryPort;
  KernelSkillsPort? get skillsPort;
  KernelProfilesPort? get profilesPort;
  KernelSystemOpsPort? get systemOpsPort;
  KernelCronExtensionsPort? get cronExtensionsPort;
  KernelGatewayPort? get gatewayPort;
  KernelVoiceLivePort? get voiceLivePort;
  KernelRemoteScreenPort? get remoteScreenPort;
  KernelGitReviewPort? get gitReviewPort;
}

/// Top-level Agent Kernel adapter contract.
///
/// All App UI, general state, and shared services MUST program against
/// [AgentKernelPort] (and its sub-ports) rather than hardcoding kernel-specific
/// protocol details, namespaces, cookie prefixes, or runtime identifiers.
abstract interface class AgentKernelPort {
  /// Static identity and operational hints of this kernel runtime.
  KernelRuntimeDescriptor get descriptor;

  /// Capability matrix governing feature availability and graceful degradation.
  KernelCapabilities get capabilities;

  /// Authentication cookie detection, redaction, and remote login guidance.
  KernelAuthPolicy get authPolicy;

  /// Semantic settings namespace routing and classification policy.
  KernelSettingsPort get settingsPort;

  /// Core bundle visibility and built-in preset compatibility policy.
  KernelBundlePolicy get bundlePolicy;

  /// Dynamic settings schema normalizer and mutation diff engine.
  SchemaNormalizerPort get schemaNormalizer;

  /// Model provider & model parameter bidirectional codec.
  ProviderCodecPort get providerCodec;

  /// Maps a kernel wire interaction type string to a canonical [InteractionKind].
  InteractionKind classifyInteractionKind(String wireKind);

  /// Maps a canonical [InteractionKind] back to this kernel's wire identifier.
  String wireKindForInteraction(InteractionKind kind);

  /// Decodes a runtime dynamic-module approval payload when applicable.
  RuntimeModuleApproval? decodeRuntimeModuleApproval({
    required String interactionId,
    required String wireKind,
    required Map<String, dynamic> payload,
    String? sessionId,
    String? subagentLabel,
    String? defaultModuleName,
    String? defaultSummary,
  });

  /// Decodes a runtime dynamic-module inventory response payload.
  List<RuntimeDynamicModuleEntry> decodeDynamicModules(
    Map<String, dynamic> rawResponse,
  );

  /// Localized submit button label for dynamic settings forms.
  String formatSavingLabel({
    required bool saving,
    required bool dirty,
    required String submitLabel,
  });

  /// Localized error banner title when persisting settings fails.
  String formatSaveErrorTitle();

  /// Localized confirmation message when deleting a complex settings entry.
  String formatDeleteEntryMessage();
}

/// Read-only convenience accessors on [AgentKernelPort] derived from
/// [AgentKernelPort.descriptor] and [AgentKernelPort.capabilities].
///
/// Exposed as an extension so existing custom [AgentKernelPort] implementations
/// and test doubles remain source-compatible without boilerplate overrides.
extension AgentKernelPortHelpers on AgentKernelPort {
  /// Convenience alias for [bundlePolicy].
  KernelBundlePolicy get bundles => bundlePolicy;

  /// Returns true when [pluginId] identifies this kernel's companion bridge plugin.
  bool isBridgePlugin(String pluginId) => descriptor.isBridgePlugin(pluginId);

  /// Display path hint for locating a desktop LAN pairing token file.
  String get lanTokenPathHint => descriptor.effectiveLanTokenPathHint;

  /// Example YAML patch placeholder shown in the advanced preset editor.
  String get presetPatchYamlPlaceholder =>
      descriptor.effectivePresetPatchYamlPlaceholder;

  /// Fallback core runtime version string when native/host metadata omits one.
  String get defaultCoreVersion => descriptor.effectiveDefaultCoreVersion;

  /// Canonical registry package name (or short display fallback) for this kernel.
  String get corePackageName => descriptor.corePackageName;

  /// Concrete extension/namespace identifier for MCP server management.
  String get mcpExtensionId =>
      settingsPort.namespaceFor(SettingsDomain.mcpManager);

  /// Concrete extension/namespace identifier for the agent execution loop.
  String get agentLoopExtensionId =>
      settingsPort.namespaceFor(SettingsDomain.agentLoop);

  /// Concrete extension/namespace identifier for web search & fetch settings.
  String get webSearchExtensionId =>
      settingsPort.namespaceFor(SettingsDomain.webSearch);

  /// Concrete extension/namespace identifier for subagent orchestration settings.
  String get subagentExtensionId =>
      settingsPort.namespaceFor(SettingsDomain.subagent);

  /// Concrete settings namespace identifier storing conversation preferences
  /// (such as streaming busy-enter behavior).
  String get conversationSettingsNamespace =>
      settingsPort.namespaceFor(SettingsDomain.conversation);

  /// Resolves the normalized streaming busy-enter mode (`'steer'` or `'queue'`)
  /// from a conversation preferences settings payload.
  String resolveConversationBusyEnterMode(
    Map<String, dynamic>? settingsValue,
  ) =>
      settingsPort.readBusyEnterMode(settingsValue);

  /// Short display name for the active kernel runtime.
  String get kernelShortName => descriptor.effectiveShortName;

  /// Display name for the official account provider associated with this kernel.
  String get accountDisplayName => descriptor.effectiveAccountDisplayName;

  /// Compact 1-2 character avatar monogram for the official account row.
  String get accountBadgeLabel => descriptor.effectiveAccountBadgeLabel;

  /// Localized account section title (e.g. `AgentCore 账号`).
  String get accountSectionTitle => descriptor.accountSectionTitle;

  /// Localized action label prompting the user to re-authenticate.
  String get signInActionLabel => descriptor.signInActionLabel;

  /// Localized core settings group title.
  String get coreSettingsGroupTitle => descriptor.coreSettingsGroupTitle;

  /// Localized capabilities & extensions group title.
  String get capabilitiesGroupTitle => descriptor.capabilitiesGroupTitle;

  /// Localized raw namespaces section title.
  String get rawSettingsSectionTitle => descriptor.rawSettingsSectionTitle;

  /// Desktop application product display name.
  String get desktopAppDisplayName => descriptor.effectiveDesktopAppDisplayName;

  /// macOS desktop bundle filename (e.g. `AgentCore.app`).
  String get desktopBundleName => descriptor.desktopBundleName;

  /// Desktop core label (e.g. `AgentCore Desktop`).
  String get desktopCoreLabel => descriptor.desktopCoreLabel;

  /// Display path hint for the desktop core profile directory.
  String get desktopProfilePathHint =>
      descriptor.effectiveDesktopProfilePathHint;

  /// CLI executable binary name.
  String get cliBinaryName => descriptor.effectiveCliBinaryName;

  /// CLI web server launch command prefix.
  String get cliWebCommand => descriptor.cliWebCommand;

  /// Basename of the kernel config directory.
  String get configDirName => descriptor.configDirName;

  /// Container-side config directory path.
  String get containerConfigDirPath => descriptor.containerConfigDirPath;

  /// Returns true when a settings manifest [group] belongs to core kernel settings.
  bool isCoreSettingsManifestGroup(String group) =>
      descriptor.isCoreSettingsManifestGroup(group);

  /// Example remote host address placeholder derived from kernel defaults.
  String formatHostAddressPlaceholder() =>
      descriptor.formatHostAddressPlaceholder();

  /// Localized local host mode label.
  String formatLocalHostTitle() => descriptor.formatLocalHostTitle();

  /// Localized optional bridge helper installation sheet title.
  String formatOptionalHelperTitle() => descriptor.formatOptionalHelperTitle();

  /// Localized warning toast when a desktop bridge plugin lacks Web UI support.
  String formatUpgradeBridgePluginToast() =>
      descriptor.formatUpgradeBridgePluginToast();

  /// Formats the planned bootstrap core target label for this kernel.
  String formatBootstrapCoreLabel([String? bootstrapVersion]) =>
      descriptor.formatBootstrapCoreLabel(bootstrapVersion);

  /// Localized unsupported-platform error for macOS one-click CLI core install.
  String formatMacCliInstallUnsupportedMessage() =>
      descriptor.formatMacCliInstallUnsupportedMessage();

  /// Localized waiting-for-user status text for an interactive turn pause.
  String formatWaitingInteractionLabel(InteractionKind kind) =>
      descriptor.formatWaitingInteractionLabel(kind);

  /// Mini-App RPC bridge protocol negotiation and kernel-agnostic UX copy policy.
  MiniAppKernelBridgePolicy get miniAppBridgePolicy {
    final Object self = this;
    if (self is MiniAppBridgePolicyProvider) {
      return self.miniAppBridgePolicy;
    }
    return GenericMiniAppKernelBridgePolicy.instance;
  }

  /// Resolves the local desktop runtime base directory for this kernel from
  /// [environment], or returns `null` when the kernel does not expose a local
  /// directory or [environment] is missing/invalid.
  String? resolveLocalBaseDir({Map<String, String>? environment}) {
    final Object self = this;
    if (self is KernelLocalBaseDirProvider) {
      return self.resolveLocalBaseDir(environment: environment);
    }
    return null;
  }

  /// Returns true when this kernel adapter provides a [KernelClientFactory].
  bool get supportsClientFactory => this is KernelClientFactory;

  /// Returns this adapter's [KernelAuthFlowPort] when supported, or `null`.
  KernelAuthFlowPort? get authFlowPort {
    final Object self = this;
    return self is KernelAuthFlowPort ? self : null;
  }

  /// Returns true when this kernel supports native dual-mode authentication flows.
  bool get supportsAuthFlow => this is KernelAuthFlowPort;

  /// Instantiates a live [AgentKernelClient] via this kernel's client factory.
  AgentKernelClient createClient(KernelClientConfig config) {
    final Object self = this;
    if (self is KernelClientFactory) {
      return self.createClient(config);
    }
    throw UnsupportedError(
      'AgentKernelPort "${descriptor.kernelId}" does not implement KernelClientFactory.',
    );
  }

  /// Executes a one-shot host diagnosis probe via this kernel's client factory.
  Future<KernelHostDiagnosis> diagnoseHost(KernelHostDiagnosisRequest request) {
    final Object self = this;
    if (self is KernelClientFactory) {
      return self.diagnoseHost(request);
    }
    throw UnsupportedError(
      'AgentKernelPort "${descriptor.kernelId}" does not implement KernelClientFactory.',
    );
  }
}
