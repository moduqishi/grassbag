import 'kernel_models.dart';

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

/// Kernel-agnostic bidirectional codec for model provider & model parameter config.
abstract interface class ProviderCodecPort {
  /// Supported upstream API wire protocol identifiers.
  List<String> get supportedApiProtocols;

  /// Canonical thinking/reasoning effort tiers `(id, displayLabel)` in ascending order.
  List<(String, String)> get canonicalReasoningLevels;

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

  /// Decodes kernel settings/provider/credential payloads into [ProviderProfile] list.
  List<ProviderProfile> decodeProviders({
    required Map<String, Map<String, dynamic>> settingsByNamespace,
    List<Map<String, dynamic>> configurableProviders = const [],
    List<Map<String, dynamic>> runtimeProviders = const [],
    Map<String, dynamic> credentials = const {},
    Set<String> routableProviders = const {},
    Map<String, int> modelCountsByProvider = const {},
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
  ProviderSavePatch encodeProviderSave({
    required ProviderProfile profile,
    required Map<String, dynamic> currentNamespaceValue,
    bool includeModels = false,
  });

  /// Builds a storage mutation plan for creating/updating a single model entry
  /// (automatically honoring override semantics for built-in providers).
  ProviderSavePatch encodeModelMutation({
    required String providerId,
    required ProviderModelProfile model,
    String? previousModelId,
    required bool isBuiltinProvider,
    required Map<String, dynamic> currentNamespaceValue,
  });

  /// Builds a storage mutation plan for removing a single model entry/override.
  ProviderSavePatch encodeModelRemoval({
    required String providerId,
    required String modelId,
    required Map<String, dynamic> currentNamespaceValue,
  });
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
  });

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
