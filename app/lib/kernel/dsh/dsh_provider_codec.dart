import '../agent_kernel_port.dart';
import '../kernel_models.dart';

/// Bidirectional provider & model profile codec for DSH settings namespaces:
/// - `llm-pi-ai` (`providers`, `customProviders`, `models`, `modelOverrides`)
/// - `llm-deepseek` (`baseURL`, `apiKeyEnv`)
/// - `llm-deepseek-account` (official account-managed channel)
/// - `llm-commandcode` (`apiBase`, `apiKeyEnv`)
class DshProviderCodec implements ProviderCodecPort {
  const DshProviderCodec();

  static const DshProviderCodec instance = DshProviderCodec();

  static const String nsPiAi = 'llm-pi-ai';
  static const String nsDeepSeek = 'llm-deepseek';
  static const String nsDeepSeekAccount = 'llm-deepseek-account';
  static const String nsCommandCode = 'llm-commandcode';
  static const String nsAccountManaged = 'account';
  static const String nsPluginManaged = 'plugin-managed';

  static const List<String> kSupportedApiProtocols = [
    'openai-completions',
    'openai-responses',
    'anthropic-messages',
  ];

  static const List<(String, String)> kSupportedApiProtocolOptions = [
    ('openai-completions', 'OpenAI 兼容'),
    ('openai-responses', 'Responses'),
    ('anthropic-messages', 'Anthropic'),
  ];

  static const Set<String> _kAllowedApiProtocols = {
    'openai-completions',
    'openai-responses',
    'anthropic-messages',
  };

  /// Canonical DSH `dsh-llm-pi-ai` `THINKING_LEVELS` in exact escalation order.
  static const List<(String, String)> kCanonicalThinkingLevels = [
    ('off', '关闭'),
    ('minimal', '极轻'),
    ('low', '轻度'),
    ('medium', '均衡'),
    ('high', '深度'),
    ('xhigh', '超高'),
    ('max', '极限'),
  ];

  static final Set<String> _kThinkingLevelIds = {
    for (final l in kCanonicalThinkingLevels) l.$1,
  };

  @override
  String get multiProviderNamespace => nsPiAi;

  @override
  String get builtinOfficialNamespace => nsDeepSeek;

  @override
  String get builtinAccountNamespace => nsDeepSeekAccount;

  @override
  String get builtinCommandCodeNamespace => nsCommandCode;

  @override
  List<String> get supportedApiProtocols => kSupportedApiProtocols;

  @override
  List<(String, String)> get supportedApiProtocolOptions =>
      kSupportedApiProtocolOptions;

  @override
  List<(String, String)> get canonicalReasoningLevels =>
      kCanonicalThinkingLevels;

  @override
  bool isSupportedApiProtocol(String protocol) =>
      _kAllowedApiProtocols.contains(protocol.trim());

  @override
  String resolveApiProtocol({
    String? explicit,
    String providerId = '',
    String baseUrl = '',
  }) {
    final clean = explicit?.trim() ?? '';
    if (_kAllowedApiProtocols.contains(clean)) return clean;
    final pid = providerId.trim().toLowerCase();
    final url = baseUrl.trim().toLowerCase();
    if (pid == 'anthropic' ||
        pid.contains('claude') ||
        url.contains('anthropic')) {
      return 'anthropic-messages';
    }
    if (pid == 'openai' || (url.contains('api.openai.com') && pid.isEmpty)) {
      return 'openai-responses';
    }
    return 'openai-completions';
  }

  @override
  String protocolDisplayLabel(String? protocol) => switch (protocol) {
        'openai-completions' => 'OpenAI 兼容',
        'openai-responses' => 'OpenAI Responses',
        'anthropic-messages' => 'Anthropic',
        nsDeepSeek => 'DeepSeek 官方',
        nsDeepSeekAccount => 'DeepSeek 账号',
        _ => (protocol == null || protocol.isEmpty || protocol == nsPiAi)
            ? '标准渠道'
            : protocol,
      };

  @override
  String normalizeBaseUrl(String rawUrl) {
    var trimmed = rawUrl.trim();
    while (trimmed.endsWith('/')) {
      trimmed = trimmed.substring(0, trimmed.length - 1);
    }
    return trimmed;
  }

  /// Classifies a DSH settings namespace into a kernel-agnostic [ProviderStorageKind].
  @override
  ProviderStorageKind classifyStorageNamespace(String ns) {
    final clean = ns.trim();
    if (clean == nsDeepSeek || clean == nsCommandCode) {
      return ProviderStorageKind.builtinOfficial;
    }
    if (clean == nsPiAi) return ProviderStorageKind.multiProviderRegistry;
    if (clean == nsAccountManaged || clean == nsDeepSeekAccount) {
      return ProviderStorageKind.accountManaged;
    }
    if (clean == nsPluginManaged) return ProviderStorageKind.pluginManaged;
    return ProviderStorageKind.customNamespace;
  }

  @override
  bool isMultiProviderNamespace(String namespaceId) =>
      namespaceId.trim() == nsPiAi;

  @override
  bool isBuiltinOfficialNamespace(String namespaceId) =>
      namespaceId.trim() == nsDeepSeek;

  @override
  bool isManagedOrReadonlyNamespace(String namespaceId) {
    final clean = namespaceId.trim();
    return clean.isEmpty ||
        clean == nsAccountManaged ||
        clean == nsPluginManaged;
  }

  @override
  Map<String, dynamic> extractMultiProviderEntries(
    Map<String, dynamic> multiProviderNamespaceValue,
  ) {
    final raw = multiProviderNamespaceValue['providers'];
    return raw is Map
        ? Map<String, dynamic>.from(raw)
        : const <String, dynamic>{};
  }

  @override
  Map<String, dynamic>? extractProviderEntry(
    Map<String, dynamic> multiProviderNamespaceValue,
    String providerId,
  ) {
    final cleanId = providerId.trim();
    if (cleanId.isEmpty) return null;
    final pMap = multiProviderNamespaceValue['providers'];
    if (pMap is Map && pMap[cleanId] is Map) {
      return Map<String, dynamic>.from(pMap[cleanId] as Map);
    }
    final cRaw = multiProviderNamespaceValue['customProviders'];
    if (cRaw is Map && cRaw[cleanId] is Map) {
      return Map<String, dynamic>.from(cRaw[cleanId] as Map);
    }
    if (cRaw is List) {
      for (final item in cRaw) {
        if (item is Map &&
            (item['id'] ?? item['provider'] ?? item['name'])
                    ?.toString()
                    .trim() ==
                cleanId) {
          return Map<String, dynamic>.from(item);
        }
      }
    }
    return null;
  }

  @override
  Map<String, dynamic>? extractStoredModelRaw(
    Map<String, dynamic> multiProviderNamespaceValue,
    String providerId,
    String modelId,
  ) {
    final cleanModelId = modelId.trim();
    if (cleanModelId.isEmpty) return null;
    final provCfg =
        extractProviderEntry(multiProviderNamespaceValue, providerId);
    if (provCfg == null) return null;
    final rawModels = provCfg['models'];
    if (rawModels is List) {
      for (final item in rawModels) {
        if (item is Map && item['id']?.toString() == cleanModelId) {
          return Map<String, dynamic>.from(item);
        }
      }
    }
    final rawOverrides = provCfg['modelOverrides'];
    if (rawOverrides is Map && rawOverrides[cleanModelId] is Map) {
      return Map<String, dynamic>.from(rawOverrides[cleanModelId] as Map);
    }
    return null;
  }

  @override
  bool hasStoredModelId(
    Map<String, dynamic> multiProviderNamespaceValue,
    String providerId,
    String modelId,
  ) {
    final cleanModelId = modelId.trim();
    if (cleanModelId.isEmpty) return false;
    final provCfg =
        extractProviderEntry(multiProviderNamespaceValue, providerId);
    if (provCfg == null) return false;
    final rawModels = provCfg['models'];
    if (rawModels is List) {
      return rawModels.any(
        (m) => m is Map && m['id']?.toString().trim() == cleanModelId,
      );
    }
    return false;
  }

  @override
  bool isEnvRefReferencedInMultiProvider(
    Map<String, dynamic> multiProviderNamespaceValue,
    String envRef, {
    String? excludeProviderId,
  }) {
    final cleanEnv = envRef.trim();
    if (cleanEnv.isEmpty) return false;
    final skipId = excludeProviderId?.trim();
    final rawProviders = multiProviderNamespaceValue['providers'];
    if (rawProviders is Map) {
      for (final entry in rawProviders.entries) {
        if (skipId != null && entry.key.toString() == skipId) continue;
        final v = entry.value;
        if (v is Map && v['apiKeyEnv']?.toString().trim() == cleanEnv) {
          return true;
        }
      }
    }
    final rawCustom = multiProviderNamespaceValue['customProviders'];
    if (rawCustom is Map) {
      for (final entry in rawCustom.entries) {
        if (skipId != null && entry.key.toString() == skipId) continue;
        final v = entry.value;
        if (v is Map && v['apiKeyEnv']?.toString().trim() == cleanEnv) {
          return true;
        }
      }
    } else if (rawCustom is List) {
      for (final item in rawCustom) {
        if (item is! Map) continue;
        final pid =
            (item['id'] ?? item['provider'] ?? item['name'])?.toString().trim();
        if (skipId != null && pid == skipId) continue;
        if (item['apiKeyEnv']?.toString().trim() == cleanEnv) return true;
      }
    }
    return false;
  }

  @override
  ({String baseUrl, String envRef}) extractDirectNamespaceConnection(
    String namespaceId,
    Map<String, dynamic> namespaceValue,
  ) {
    final cleanNs = namespaceId.trim();
    if (cleanNs == nsDeepSeek) {
      return (
        baseUrl: namespaceValue['baseURL']?.toString() ?? '',
        envRef: namespaceValue['apiKeyEnv']?.toString() ?? '',
      );
    }
    if (cleanNs == nsCommandCode) {
      return (
        baseUrl: namespaceValue['apiBase']?.toString() ?? '',
        envRef: namespaceValue['apiKeyEnv']?.toString() ?? '',
      );
    }
    final urlKey = namespaceValue.containsKey('apiBase') &&
            !namespaceValue.containsKey('baseURL')
        ? 'apiBase'
        : 'baseURL';
    return (
      baseUrl: namespaceValue[urlKey]?.toString() ?? '',
      envRef: namespaceValue['apiKeyEnv']?.toString() ?? '',
    );
  }

  /// Normalizes a reasoning effort map into canonical DSH escalation order.
  @override
  Map<String, String?> normalizeReasoningEffortMap(dynamic raw) {
    final parsed = <String, String?>{};
    if (raw is Map) {
      for (final entry in raw.entries) {
        final k = entry.key.toString().trim().toLowerCase();
        if (!_kThinkingLevelIds.contains(k)) continue;
        final v = entry.value?.toString().trim();
        parsed[k] = k == 'off'
            ? (v == null || v.isEmpty ? null : v)
            : (v == null || v.isEmpty ? k : v);
      }
    }
    if (parsed.isEmpty) {
      return const <String, String?>{
        'off': null,
        'low': 'low',
        'medium': 'medium',
        'high': 'high',
      };
    }
    return _orderEffortMap(parsed);
  }

  @override
  Map<String, String?> orderReasoningEffortMap(Map<String, String?> src) =>
      _orderEffortMap(src);

  @override
  Map<String, dynamic> serializeReasoningEffortMap(Map<String, String?> src) {
    final ordered = _orderEffortMap(src);
    return <String, dynamic>{
      for (final entry in ordered.entries)
        entry.key: entry.key == 'off'
            ? (entry.value?.trim().isNotEmpty == true
                ? entry.value!.trim()
                : null)
            : (entry.value?.trim().isNotEmpty == true
                ? entry.value!.trim()
                : entry.key),
    };
  }

  @override
  Map<String, String?> reasoningEffortsFromExternalNames(
    List<String> rawEfforts,
  ) {
    if (rawEfforts.isEmpty) {
      return <String, String?>{
        'off': null,
        'low': 'low',
        'medium': 'medium',
        'high': 'high',
      };
    }
    final out = <String, String?>{'off': null};
    for (final raw in rawEfforts) {
      final norm = raw.trim().toLowerCase();
      if (norm.isEmpty) continue;
      final mappedKey = switch (norm) {
        'none' || 'off' => 'off',
        'minimal' => 'minimal',
        'low' => 'low',
        'medium' || 'mid' => 'medium',
        'high' => 'high',
        'xhigh' || 'very_high' || 'very-high' => 'xhigh',
        'max' || 'ultra' => 'max',
        _ => null,
      };
      if (mappedKey != null) {
        out[mappedKey] = mappedKey == 'off'
            ? (norm == 'off' ? null : norm)
            : raw.trim();
      }
    }
    if (!out.keys.any((k) => k != 'off')) {
      out['low'] = 'low';
      out['medium'] = 'medium';
      out['high'] = 'high';
    }
    return _orderEffortMap(out);
  }

  @override
  ProviderModelProfile decodeModelProfile(
    String modelId,
    Map<String, dynamic> raw,
  ) {
    final resolvedId = (raw['id']?.toString().trim().isNotEmpty == true)
        ? raw['id'].toString().trim()
        : modelId.trim();
    final displayName = raw['name']?.toString().trim() ?? '';
    final contextWindow = _asPositiveInt(raw['contextWindow']);
    final maxTokens = _asPositiveInt(raw['maxTokens']);

    final rawEfforts = raw['reasoningEfforts'];
    bool reasoningEnabled;
    Map<String, String?> efforts;
    if (rawEfforts == false) {
      reasoningEnabled = false;
      efforts = const {};
    } else if (rawEfforts is Map) {
      reasoningEnabled = true;
      efforts = normalizeReasoningEffortMap(rawEfforts);
    } else if (raw['reasoning'] is bool) {
      reasoningEnabled = raw['reasoning'] == true;
      efforts = reasoningEnabled
          ? const {'off': null, 'low': 'low', 'medium': 'medium', 'high': 'high'}
          : const {};
    } else {
      reasoningEnabled = false;
      efforts = const {};
    }

    final rawInput = raw['input'];
    final supportsImage = rawInput is List &&
        rawInput.any((e) => e?.toString().trim().toLowerCase() == 'image');

    const knownKeys = {
      'id',
      'name',
      'contextWindow',
      'maxTokens',
      'reasoning',
      'reasoningEfforts',
      'input',
    };
    final extra = <String, dynamic>{
      for (final e in raw.entries)
        if (!knownKeys.contains(e.key)) e.key: _deepCopy(e.value),
    };

    return ProviderModelProfile(
      id: resolvedId,
      displayName: displayName.isNotEmpty ? displayName : resolvedId,
      contextWindow: contextWindow,
      maxTokens: maxTokens,
      reasoningEnabled: reasoningEnabled,
      reasoningEfforts: efforts,
      supportsImage: supportsImage,
      extra: extra,
    );
  }

  @override
  Map<String, dynamic> encodeModelProfile(
    ProviderModelProfile profile, {
    bool asOverride = false,
  }) {
    final out = <String, dynamic>{
      for (final e in profile.extra.entries) e.key: _deepCopy(e.value),
    };
    out.remove('reasoning');
    if (asOverride) {
      out.remove('id');
    } else {
      out['id'] = profile.id.trim();
    }
    out['name'] = profile.effectiveDisplayName;

    if (profile.contextWindow != null && profile.contextWindow! > 0) {
      out['contextWindow'] = profile.contextWindow;
    } else {
      out.remove('contextWindow');
    }
    if (profile.maxTokens != null && profile.maxTokens! > 0) {
      out['maxTokens'] = profile.maxTokens;
    } else {
      out.remove('maxTokens');
    }

    // Conform strictly to DSH `llm-pi-ai` modelProfile schema:
    // `reasoningEfforts` is either `false` or Map<Effort, String?>.
    if (profile.reasoningEnabled) {
      final normalized = normalizeReasoningEffortMap(profile.reasoningEfforts);
      out['reasoningEfforts'] = <String, dynamic>{
        for (final e in normalized.entries) e.key: e.value,
      };
    } else {
      out['reasoningEfforts'] = false;
    }

    out['input'] = profile.supportsImage
        ? const <String>['text', 'image']
        : const <String>['text'];
    return out;
  }

  @override
  List<ProviderProfile> decodeProviders({
    required Map<String, Map<String, dynamic>> settingsByNamespace,
    List<Map<String, dynamic>> configurableProviders = const [],
    List<Map<String, dynamic>> runtimeProviders = const [],
    Map<String, dynamic> credentials = const {},
    Set<String> routableProviders = const {},
    Map<String, int> modelCountsByProvider = const {},
    Map<String, String> providerDisplayNames = const {},
    bool accountSignedIn = false,
  }) {
    final credMap = _normalizeCredentialsMap(credentials);
    final piAiRoot = settingsByNamespace[nsPiAi] ?? const <String, dynamic>{};
    final piAiProviders = piAiRoot['providers'] is Map
        ? Map<String, dynamic>.from(piAiRoot['providers'] as Map)
        : const <String, dynamic>{};
    final deepSeekRoot =
        settingsByNamespace[nsDeepSeek] ?? const <String, dynamic>{};
    final deepSeekBaseUrl = deepSeekRoot['baseURL']?.toString().trim() ?? '';
    final deepSeekEnv = deepSeekRoot['apiKeyEnv']?.toString().trim() ?? '';
    final commandCodeRoot =
        settingsByNamespace[nsCommandCode] ?? const <String, dynamic>{};
    final commandCodeBaseUrl =
        commandCodeRoot['apiBase']?.toString().trim() ?? '';
    final commandCodeEnv =
        commandCodeRoot['apiKeyEnv']?.toString().trim() ?? '';

    final out = <ProviderProfile>[];
    final seenIds = <String>{};

    // 1. Configurable built-in providers reported by DSH host
    for (final p in configurableProviders) {
      final pid = (p['provider'] ?? p['id'] ?? '').toString().trim();
      if (pid.isEmpty || !seenIds.add(pid)) continue;
      final ns = p['settingsNs']?.toString().trim().isNotEmpty == true
          ? p['settingsNs'].toString().trim()
          : nsPiAi;
      final piCfg = piAiProviders[pid] is Map
          ? Map<String, dynamic>.from(piAiProviders[pid] as Map)
          : null;
      final envRef = _resolveEnvRef(
        providerId: pid,
        piCfg: piCfg,
        nativeAuth: p['nativeAuth'],
        deepSeekEnv: deepSeekEnv,
        commandCodeEnv: commandCodeEnv,
      );
      final cinfo = credMap[envRef];
      final credPresent = _isCredentialPresent(cinfo);
      final configured = credPresent ||
          routableProviders.contains(pid) ||
          (piCfg?['apiKey']?.toString().trim().isNotEmpty == true);
      final resolvedBaseUrl = _firstNonEmpty([
        piCfg?['baseURL']?.toString(),
        if (pid == 'deepseek-official') deepSeekBaseUrl,
        if (pid == 'commandcode') commandCodeBaseUrl,
        p['baseURL']?.toString(),
        p['defaultBaseURL']?.toString(),
      ]);
      final resolvedName = _firstNonEmpty([
        piCfg?['displayName']?.toString(),
        p['displayName']?.toString(),
        pid,
      ]);
      final decodedModels = _decodeModelsList(piCfg?['models']);
      final decodedOverrides = _decodeModelOverrides(piCfg?['modelOverrides']);
      final liveCount = modelCountsByProvider[pid] ?? 0;

      out.add(
        ProviderProfile(
          id: pid,
          displayName: resolvedName,
          storageNamespace: ns,
          storageKind: classifyStorageNamespace(ns),
          apiProtocol: ns == nsPiAi
              ? resolveApiProtocol(
                  explicit: piCfg?['api']?.toString(),
                  providerId: pid,
                  baseUrl: resolvedBaseUrl,
                )
              : ns,
          baseUrl: resolvedBaseUrl,
          credentialEnvRef: envRef,
          configured: configured,
          maskedCredential: configured ? _maskedPreview(cinfo, '已就绪') : '',
          modelsCount: liveCount > 0 ? liveCount : decodedModels.length,
          models: decodedModels,
          perModelOverrides: decodedOverrides,
          isBuiltin: true,
          description: piCfg?['api']?.toString() ?? ns,
        ),
      );
    }

    // 2. Custom providers declared under `llm-pi-ai.providers` & `llm-pi-ai.customProviders`
    void appendCustomPiAiRoute(String pid, Map<String, dynamic> cfg) {
      if (pid.isEmpty || !seenIds.add(pid)) return;
      final envRef = cfg['apiKeyEnv']?.toString().trim().isNotEmpty == true
          ? cfg['apiKeyEnv'].toString().trim()
          : _defaultEnvRefForProvider(pid);
      final cinfo = credMap[envRef];
      final credPresent = _isCredentialPresent(cinfo);
      final decodedModels = _decodeModelsList(cfg['models']);
      final decodedOverrides = _decodeModelOverrides(cfg['modelOverrides']);
      final baseUrl = cfg['baseURL']?.toString().trim() ?? '';
      final hasLocalRoute = baseUrl.isNotEmpty && decodedModels.isNotEmpty;
      final isConfigured = credPresent ||
          routableProviders.contains(pid) ||
          (cfg['apiKey']?.toString().trim().isNotEmpty == true) ||
          hasLocalRoute;
      final liveCount = modelCountsByProvider[pid] ?? 0;
      final displayName = _firstNonEmpty([
        cfg['displayName']?.toString(),
        cfg['name']?.toString(),
        pid,
      ]);
      final protocol = resolveApiProtocol(
        explicit: cfg['api']?.toString(),
        providerId: pid,
        baseUrl: baseUrl,
      );

      out.add(
        ProviderProfile(
          id: pid,
          displayName: displayName,
          storageNamespace: nsPiAi,
          storageKind: ProviderStorageKind.multiProviderRegistry,
          apiProtocol: protocol,
          baseUrl: baseUrl,
          credentialEnvRef: envRef,
          configured: isConfigured,
          maskedCredential: isConfigured
              ? _maskedPreview(
                  cinfo,
                  (hasLocalRoute && !credPresent) ? '免密钥端点' : '已配置',
                )
              : '',
          modelsCount: liveCount > 0 ? liveCount : decodedModels.length,
          models: decodedModels,
          perModelOverrides: decodedOverrides,
          description: protocol,
        ),
      );
    }

    for (final entry in piAiProviders.entries) {
      final cfg = entry.value is Map
          ? Map<String, dynamic>.from(entry.value as Map)
          : const <String, dynamic>{};
      appendCustomPiAiRoute(entry.key, cfg);
    }
    final rawCustom = piAiRoot['customProviders'];
    if (rawCustom is Map) {
      for (final entry in rawCustom.entries) {
        final cfg = entry.value is Map
            ? Map<String, dynamic>.from(entry.value as Map)
            : const <String, dynamic>{};
        appendCustomPiAiRoute(entry.key.toString().trim(), cfg);
      }
    } else if (rawCustom is List) {
      for (final item in rawCustom) {
        if (item is! Map) continue;
        final cfg = Map<String, dynamic>.from(item);
        final pid = (cfg['id'] ?? cfg['provider'] ?? cfg['name'] ?? '')
            .toString()
            .trim();
        appendCustomPiAiRoute(pid, cfg);
      }
    }

    // 3. Runtime account-managed (`deepseek-account`) & plugin-managed providers
    final runtimeMeta = <String, Map<String, dynamic>>{};
    for (final p in runtimeProviders) {
      final pid = (p['provider'] ?? p['id'] ?? '').toString().trim();
      if (pid.isNotEmpty) runtimeMeta[pid] = p;
    }
    final extraIds = <String>{
      ...runtimeMeta.keys,
      ...modelCountsByProvider.keys,
    };
    for (final pid in extraIds) {
      if (pid.isEmpty || seenIds.contains(pid)) continue;
      final meta = runtimeMeta[pid];
      final isRoutable = routableProviders.contains(pid);
      final modelCount = modelCountsByProvider[pid] ?? 0;
      final isAccount = pid == 'deepseek-account';
      if (!isRoutable && modelCount == 0 && !isAccount) continue;
      seenIds.add(pid);

      final matchedNs = isAccount
          ? nsAccountManaged
          : (_resolvePluginNsForProvider(pid, settingsByNamespace.keys) ??
              nsPluginManaged);
      final displayName = isAccount
          ? 'DeepSeek 账号登录'
          : _firstNonEmpty([
              providerDisplayNames[pid],
              meta?['displayName']?.toString(),
              meta?['name']?.toString(),
              pid,
            ]);
      final dsAcctRoot =
          settingsByNamespace[nsDeepSeekAccount] ?? const <String, dynamic>{};
      final acctOverrides =
          isAccount ? _decodeModelOverrides(dsAcctRoot['modelOverrides']) : const <String, ProviderModelProfile>{};

      out.add(
        ProviderProfile(
          id: pid,
          displayName: displayName,
          storageNamespace: matchedNs,
          storageKind: isAccount
              ? ProviderStorageKind.accountManaged
              : classifyStorageNamespace(matchedNs),
          apiProtocol: isAccount ? nsDeepSeekAccount : matchedNs,
          baseUrl: meta?['baseURL']?.toString().trim() ?? '',
          credentialEnvRef: isAccount ? 'DeepSeek OAuth' : '插件托管渠道',
          configured: isAccount ? (accountSignedIn || isRoutable) : isRoutable,
          maskedCredential: isAccount
              ? (accountSignedIn ? '已登录' : '')
              : (isRoutable ? '插件已授权' : ''),
          modelsCount: modelCount,
          perModelOverrides: acctOverrides,
          isBuiltin: isAccount,
          isPluginManaged: !isAccount,
          isAccountManaged: isAccount,
          description: isAccount ? nsDeepSeekAccount : '插件扩展渠道',
        ),
      );
    }

    return out;
  }

  @override
  ProviderSavePatch encodeProviderSave({
    required ProviderProfile profile,
    required Map<String, dynamic> currentNamespaceValue,
    bool includeModels = false,
    List<Map<String, dynamic>>? rawModels,
    Map<String, dynamic>? previousRaw,
    bool forceReplaceNamespace = false,
  }) {
    final cleanId = profile.id.trim();
    final cleanEnv = profile.credentialEnvRef.trim();
    final cleanUrl = normalizeBaseUrl(profile.baseUrl);
    final cleanName =
        profile.displayName.trim().isEmpty ? cleanId : profile.displayName.trim();
    final targetNs = profile.storageNamespace.trim();

    if (cleanUrl.isNotEmpty) {
      final parsed = Uri.tryParse(cleanUrl);
      if (parsed == null ||
          (parsed.scheme != 'http' && parsed.scheme != 'https') ||
          parsed.host.isEmpty) {
        return ProviderSavePatch(
          targetNamespace: targetNs,
          validationError: '接口地址格式无效，请以 http:// 或 https:// 开头',
        );
      }
    }

    if (targetNs == nsDeepSeek) {
      final ops = <FormMutationOp>[
        if (cleanUrl.isNotEmpty)
          FormMutationOp(
            kind: FormMutationOpKind.set,
            path: const ['baseURL'],
            value: cleanUrl,
          )
        else
          const FormMutationOp(
            kind: FormMutationOpKind.unset,
            path: ['baseURL'],
          ),
        if (cleanEnv.isNotEmpty)
          FormMutationOp(
            kind: FormMutationOpKind.set,
            path: const ['apiKeyEnv'],
            value: cleanEnv,
          ),
      ];
      return ProviderSavePatch(targetNamespace: nsDeepSeek, mutationOps: ops);
    }

    if (targetNs == nsCommandCode) {
      final ops = <FormMutationOp>[
        if (cleanUrl.isNotEmpty)
          FormMutationOp(
            kind: FormMutationOpKind.set,
            path: const ['apiBase'],
            value: cleanUrl,
          )
        else
          const FormMutationOp(
            kind: FormMutationOpKind.unset,
            path: ['apiBase'],
          ),
        if (cleanEnv.isNotEmpty)
          FormMutationOp(
            kind: FormMutationOpKind.set,
            path: const ['apiKeyEnv'],
            value: cleanEnv,
          ),
      ];
      return ProviderSavePatch(
        targetNamespace: nsCommandCode,
        mutationOps: ops,
      );
    }

    if (targetNs == nsPiAi && cleanId.isNotEmpty) {
      final providersRoot = currentNamespaceValue['providers'];
      final canPathAddress =
          !forceReplaceNamespace && (providersRoot == null || providersRoot is Map);
      final rootCopy = _deepCopyMap(currentNamespaceValue);
      final providersMap = rootCopy['providers'] is Map
          ? Map<String, dynamic>.from(rootCopy['providers'] as Map)
          : <String, dynamic>{};
      final existingEntry = providersMap[cleanId] is Map
          ? _deepCopyMap(Map<String, dynamic>.from(providersMap[cleanId] as Map))
          : <String, dynamic>{};
      final nextEntry = _deepCopyMap(existingEntry);

      nextEntry['displayName'] = cleanName;
      final resolvedProto = profile.apiProtocol.trim().isNotEmpty
          ? resolveApiProtocol(
              explicit: profile.apiProtocol,
              providerId: cleanId,
              baseUrl: cleanUrl,
            )
          : '';
      if (resolvedProto.isNotEmpty) {
        nextEntry['api'] = resolvedProto;
      }
      if (cleanUrl.isNotEmpty) {
        nextEntry['baseURL'] = cleanUrl;
      } else {
        nextEntry.remove('baseURL');
      }
      if (cleanEnv.isNotEmpty) {
        nextEntry['apiKeyEnv'] = cleanEnv;
      }
      if (rawModels != null) {
        if (rawModels.isNotEmpty) {
          nextEntry['models'] = [
            for (final m in rawModels) _deepCopyMap(m),
          ];
          nextEntry.remove('modelOverrides');
        } else {
          nextEntry.remove('models');
        }
      } else if (includeModels) {
        if (profile.models.isNotEmpty) {
          nextEntry['models'] = [
            for (final m in profile.models) encodeModelProfile(m),
          ];
          nextEntry.remove('modelOverrides');
        } else {
          nextEntry.remove('models');
        }
      }
      providersMap[cleanId] = nextEntry;
      rootCopy['providers'] = providersMap;

      if (!canPathAddress) {
        return ProviderSavePatch(
          targetNamespace: nsPiAi,
          replaceNamespace: true,
          replacementValue: rootCopy,
        );
      }

      final baseline = previousRaw != null
          ? _deepCopyMap(previousRaw)
          : existingEntry;
      final ops = _diffMapFields(
        basePath: ['providers', cleanId],
        before: baseline,
        after: nextEntry,
      );

      return ProviderSavePatch(
        targetNamespace: nsPiAi,
        replaceNamespace: false,
        replacementValue: rootCopy,
        mutationOps: ops,
      );
    }

    if (targetNs.isEmpty ||
        targetNs == nsAccountManaged ||
        targetNs == nsPluginManaged) {
      return ProviderSavePatch(targetNamespace: targetNs);
    }

    final urlKey = currentNamespaceValue.containsKey('apiBase') &&
            !currentNamespaceValue.containsKey('baseURL')
        ? 'apiBase'
        : 'baseURL';
    final ops = <FormMutationOp>[
      if (cleanUrl.isNotEmpty)
        FormMutationOp(
          kind: FormMutationOpKind.set,
          path: [urlKey],
          value: cleanUrl,
        )
      else if (currentNamespaceValue.containsKey(urlKey))
        FormMutationOp(
          kind: FormMutationOpKind.unset,
          path: [urlKey],
        ),
      if (cleanEnv.isNotEmpty)
        FormMutationOp(
          kind: FormMutationOpKind.set,
          path: const ['apiKeyEnv'],
          value: cleanEnv,
        ),
    ];
    return ProviderSavePatch(targetNamespace: targetNs, mutationOps: ops);
  }

  @override
  ProviderSavePatch encodeProviderCredentialEndpointUpdate({
    required String settingsNamespace,
    required String baseUrl,
    required String envRef,
    String? providerId,
    required Map<String, dynamic> currentNamespaceValue,
    Map<String, dynamic>? previousRaw,
    bool forceReplaceNamespace = false,
  }) {
    final targetNs = settingsNamespace.trim();
    final cleanUrl = normalizeBaseUrl(baseUrl);
    final cleanEnv = envRef.trim();
    if (cleanUrl.isEmpty) {
      return ProviderSavePatch(targetNamespace: targetNs);
    }
    if (targetNs == nsDeepSeek) {
      return ProviderSavePatch(
        targetNamespace: nsDeepSeek,
        mutationOps: [
          FormMutationOp(
            kind: FormMutationOpKind.set,
            path: const ['baseURL'],
            value: cleanUrl,
          ),
        ],
      );
    }
    final cleanProvId = providerId?.trim() ?? '';
    if (targetNs == nsPiAi && cleanProvId.isNotEmpty) {
      final providersRoot = currentNamespaceValue['providers'];
      final canPathAddress =
          !forceReplaceNamespace && (providersRoot == null || providersRoot is Map);
      final rootCopy = _deepCopyMap(currentNamespaceValue);
      final providersMap = rootCopy['providers'] is Map
          ? Map<String, dynamic>.from(rootCopy['providers'] as Map)
          : <String, dynamic>{};
      final existingEntry = providersMap[cleanProvId] is Map
          ? _deepCopyMap(Map<String, dynamic>.from(providersMap[cleanProvId] as Map))
          : <String, dynamic>{};
      final nextEntry = _deepCopyMap(existingEntry);
      nextEntry['baseURL'] = cleanUrl;
      if (cleanEnv.isNotEmpty) {
        nextEntry['apiKeyEnv'] = cleanEnv;
      }
      providersMap[cleanProvId] = nextEntry;
      rootCopy['providers'] = providersMap;

      if (!canPathAddress) {
        return ProviderSavePatch(
          targetNamespace: nsPiAi,
          replaceNamespace: true,
          replacementValue: rootCopy,
        );
      }

      final baseline = previousRaw != null
          ? _deepCopyMap(previousRaw)
          : existingEntry;
      final ops = _diffMapFields(
        basePath: ['providers', cleanProvId],
        before: baseline,
        after: nextEntry,
      );
      return ProviderSavePatch(
        targetNamespace: nsPiAi,
        replaceNamespace: false,
        replacementValue: rootCopy,
        mutationOps: ops,
      );
    }
    return ProviderSavePatch(targetNamespace: targetNs);
  }

  @override
  ProviderSavePatch encodeModelMutation({
    required String providerId,
    required ProviderModelProfile model,
    String? previousModelId,
    required bool isBuiltinProvider,
    required Map<String, dynamic> currentNamespaceValue,
    List<String>? fallbackReasoningEfforts,
    Map<String, dynamic>? previousRaw,
    bool forceReplaceNamespace = false,
  }) {
    final cleanProv = providerId.trim();
    final cleanId = model.id.trim();
    if (cleanProv.isEmpty || cleanId.isEmpty) {
      return const ProviderSavePatch(
        targetNamespace: nsPiAi,
        validationError: '渠道标识与模型 ID 不能为空',
      );
    }
    if (model.contextWindow != null &&
        model.contextWindow! > 0 &&
        model.maxTokens != null &&
        model.maxTokens! > 0 &&
        model.maxTokens! > model.contextWindow!) {
      return const ProviderSavePatch(
        targetNamespace: nsPiAi,
        validationError: '最大输出 Token 不能大于上下文窗口大小',
      );
    }

    final matchId = (previousModelId != null && previousModelId.trim().isNotEmpty)
        ? previousModelId.trim()
        : cleanId;
    final entry = _extractPiAiRouteEntry(currentNamespaceValue, cleanProv);
    final rawModels = entry['models'];
    final rawOverrides = entry['modelOverrides'];
    final hasExplicitModels = rawModels is List && rawModels.isNotEmpty;
    final hasOverrides = rawOverrides is Map && rawOverrides.isNotEmpty;

    // Built-in `llm-pi-ai` providers without an explicit `models` array MUST use
    // `modelOverrides` so editing a single model never wipes sibling built-in
    // models or violates DSH's `models` vs `modelOverrides` mutual exclusion.
    final useModelOverrides = !hasExplicitModels &&
        (hasOverrides || (isBuiltinProvider && matchId == cleanId));

    final modelsList = <Map<String, dynamic>>[
      if (rawModels is List)
        for (final m in rawModels)
          if (m is Map) Map<String, dynamic>.from(m),
    ];

    if (!useModelOverrides) {
      final existingIdx =
          modelsList.indexWhere((m) => m['id']?.toString() == matchId);
      final duplicateIdx =
          modelsList.indexWhere((m) => m['id']?.toString() == cleanId);
      if (duplicateIdx >= 0 && duplicateIdx != existingIdx) {
        return const ProviderSavePatch(
          targetNamespace: nsPiAi,
          validationError: '该渠道下已存在同名的模型 ID，请修改后再保存',
        );
      }
    }

    final existingBase = useModelOverrides
        ? (rawOverrides is Map && rawOverrides[matchId] is Map
            ? Map<String, dynamic>.from(rawOverrides[matchId] as Map)
            : const <String, dynamic>{})
        : (() {
            final idx =
                modelsList.indexWhere((m) => m['id']?.toString() == matchId);
            return idx >= 0
                ? Map<String, dynamic>.from(modelsList[idx])
                : const <String, dynamic>{};
          })();

    final mergedExtra = <String, dynamic>{
      ...existingBase,
      ...model.extra,
    };
    var effectiveEfforts = model.reasoningEfforts;
    if (model.reasoningEnabled && effectiveEfforts.isEmpty) {
      final existingRawEfforts = existingBase['reasoningEfforts'];
      final existingMap = existingRawEfforts is Map
          ? Map<String, dynamic>.from(existingRawEfforts)
          : const <String, dynamic>{};
      final effortsList = (fallbackReasoningEfforts != null &&
              fallbackReasoningEfforts.isNotEmpty)
          ? fallbackReasoningEfforts
          : (existingMap.isNotEmpty
              ? existingMap.keys
                  .map((e) => e.toString())
                  .toList(growable: false)
              : const ['off', 'low', 'medium', 'high']);
      effectiveEfforts = <String, String?>{
        for (final e in effortsList)
          e: existingMap.containsKey(e)
              ? existingMap[e]?.toString()
              : (e == 'off' ? null : e),
      };
    }
    final encodedModel = encodeModelProfile(
      model.copyWith(
        id: cleanId,
        reasoningEfforts: effectiveEfforts,
        extra: mergedExtra,
      ),
      asOverride: useModelOverrides,
    );

    List<Map<String, dynamic>>? updatedModelsList;
    final nextRoot = _mutatePiAiRoute(
      currentNamespaceValue,
      cleanProv,
      (routeObj) {
        final nextEntry = Map<String, dynamic>.from(routeObj);
        if (useModelOverrides) {
          final ovMap = nextEntry['modelOverrides'] is Map
              ? Map<String, dynamic>.from(nextEntry['modelOverrides'] as Map)
              : <String, dynamic>{};
          if (matchId != cleanId) ovMap.remove(matchId);
          ovMap[cleanId] = encodedModel;
          nextEntry['modelOverrides'] = ovMap;
          nextEntry.remove('models');
        } else {
          final freshModels = <Map<String, dynamic>>[
            if (nextEntry['models'] is List)
              for (final m in nextEntry['models'] as List)
                if (m is Map) Map<String, dynamic>.from(m),
          ];
          final idx =
              freshModels.indexWhere((m) => m['id']?.toString() == matchId);
          if (idx >= 0) {
            freshModels[idx] = encodedModel;
          } else {
            freshModels.add(encodedModel);
          }
          updatedModelsList = freshModels;
          nextEntry['models'] = freshModels;
          nextEntry.remove('modelOverrides');
        }
        return nextEntry;
      },
    );

    final routePath = forceReplaceNamespace
        ? null
        : _resolvePiAiRoutePath(currentNamespaceValue, cleanProv);
    if (routePath == null) {
      return ProviderSavePatch(
        targetNamespace: nsPiAi,
        replaceNamespace: true,
        replacementValue: nextRoot,
        usedPerModelOverrides: useModelOverrides,
      );
    }

    final ops = <FormMutationOp>[];
    if (useModelOverrides) {
      if (matchId != cleanId &&
          rawOverrides is Map &&
          rawOverrides.containsKey(matchId)) {
        ops.add(
          FormMutationOp(
            kind: FormMutationOpKind.unset,
            path: [...routePath, 'modelOverrides', matchId],
          ),
        );
      }
      final priorOverride = previousRaw != null
          ? _deepCopyMap(previousRaw)
          : (matchId == cleanId &&
                  rawOverrides is Map &&
                  rawOverrides[cleanId] is Map
              ? _deepCopyMap(
                  Map<String, dynamic>.from(rawOverrides[cleanId] as Map),
                )
              : null);
      if (priorOverride != null && matchId == cleanId) {
        ops.addAll(
          _diffMapFields(
            basePath: [...routePath, 'modelOverrides', cleanId],
            before: priorOverride,
            after: encodedModel,
          ),
        );
      } else {
        ops.add(
          FormMutationOp(
            kind: FormMutationOpKind.set,
            path: [...routePath, 'modelOverrides', cleanId],
            value: _deepCopyMap(encodedModel),
          ),
        );
      }
      if (entry.containsKey('models')) {
        ops.add(
          FormMutationOp(
            kind: FormMutationOpKind.unset,
            path: [...routePath, 'models'],
          ),
        );
      }
    } else {
      final freshModels = updatedModelsList ?? const <Map<String, dynamic>>[];
      if (!_deepEquals(rawModels, freshModels)) {
        ops.add(
          FormMutationOp(
            kind: FormMutationOpKind.set,
            path: [...routePath, 'models'],
            value: _deepCopy(freshModels),
          ),
        );
      }
      if (entry.containsKey('modelOverrides')) {
        ops.add(
          FormMutationOp(
            kind: FormMutationOpKind.unset,
            path: [...routePath, 'modelOverrides'],
          ),
        );
      }
    }

    return ProviderSavePatch(
      targetNamespace: nsPiAi,
      replaceNamespace: false,
      replacementValue: nextRoot,
      mutationOps: ops,
      usedPerModelOverrides: useModelOverrides,
    );
  }

  @override
  ProviderSavePatch encodeModelRemoval({
    required String providerId,
    required String modelId,
    required Map<String, dynamic> currentNamespaceValue,
    bool forceReplaceNamespace = false,
  }) {
    final cleanProv = providerId.trim();
    final cleanId = modelId.trim();
    if (cleanProv.isEmpty || cleanId.isEmpty) {
      return const ProviderSavePatch(
        targetNamespace: nsPiAi,
        validationError: '渠道标识与模型 ID 不能为空',
      );
    }

    final entry = _extractPiAiRouteEntry(currentNamespaceValue, cleanProv);
    var usedOverrides = false;
    List<Map<String, dynamic>>? updatedModelsList;
    final nextRoot = _mutatePiAiRoute(
      currentNamespaceValue,
      cleanProv,
      (routeObj) {
        final nextEntry = Map<String, dynamic>.from(routeObj);
        if (nextEntry['modelOverrides'] is Map) {
          final ovMap =
              Map<String, dynamic>.from(nextEntry['modelOverrides'] as Map);
          if (ovMap.remove(cleanId) != null) {
            usedOverrides = true;
          }
          if (ovMap.isEmpty) {
            nextEntry.remove('modelOverrides');
          } else {
            nextEntry['modelOverrides'] = ovMap;
          }
        }
        if (nextEntry['models'] is List) {
          final freshModels = <Map<String, dynamic>>[
            for (final m in nextEntry['models'] as List)
              if (m is Map && m['id']?.toString() != cleanId)
                Map<String, dynamic>.from(m),
          ];
          updatedModelsList = freshModels;
          nextEntry['models'] = freshModels;
        }
        return nextEntry;
      },
    );

    final routePath = forceReplaceNamespace
        ? null
        : _resolvePiAiRoutePath(currentNamespaceValue, cleanProv);
    if (routePath == null) {
      return ProviderSavePatch(
        targetNamespace: nsPiAi,
        replaceNamespace: true,
        replacementValue: nextRoot,
        usedPerModelOverrides: usedOverrides,
      );
    }

    final ops = <FormMutationOp>[];
    if (entry['modelOverrides'] is Map) {
      final ovMap = Map<String, dynamic>.from(entry['modelOverrides'] as Map);
      if (ovMap.containsKey(cleanId)) {
        if (ovMap.length <= 1) {
          ops.add(
            FormMutationOp(
              kind: FormMutationOpKind.unset,
              path: [...routePath, 'modelOverrides'],
            ),
          );
        } else {
          ops.add(
            FormMutationOp(
              kind: FormMutationOpKind.unset,
              path: [...routePath, 'modelOverrides', cleanId],
            ),
          );
        }
      }
    }
    if (entry['models'] is List && updatedModelsList != null) {
      if (!_deepEquals(entry['models'], updatedModelsList)) {
        ops.add(
          FormMutationOp(
            kind: FormMutationOpKind.set,
            path: [...routePath, 'models'],
            value: _deepCopy(updatedModelsList),
          ),
        );
      }
    }

    return ProviderSavePatch(
      targetNamespace: nsPiAi,
      replaceNamespace: false,
      replacementValue: nextRoot,
      mutationOps: ops,
      usedPerModelOverrides: usedOverrides,
    );
  }

  @override
  ProviderDeletePatch encodeProviderRemoval({
    required String providerId,
    required Map<String, dynamic> currentNamespaceValue,
    bool forceReplaceNamespace = false,
  }) {
    final cleanId = providerId.trim();
    if (cleanId.isEmpty) {
      return ProviderDeletePatch(
        targetNamespace: nsPiAi,
        replacementValue: _deepCopyMap(currentNamespaceValue),
        changed: false,
      );
    }
    final mergedRoot = _deepCopyMap(currentNamespaceValue);
    var changed = false;
    var removedEnv = '';
    var touchedCustomList = false;
    final ops = <FormMutationOp>[];

    final rawProviders = mergedRoot['providers'];
    if (rawProviders is Map && rawProviders.containsKey(cleanId)) {
      final removedEntry = rawProviders[cleanId] is Map
          ? Map<String, dynamic>.from(rawProviders[cleanId] as Map)
          : const <String, dynamic>{};
      removedEnv = removedEntry['apiKeyEnv']?.toString().trim() ?? removedEnv;
      final providersMap = Map<String, dynamic>.from(rawProviders)
        ..remove(cleanId);
      mergedRoot['providers'] = providersMap;
      ops.add(
        FormMutationOp(
          kind: FormMutationOpKind.unset,
          path: ['providers', cleanId],
        ),
      );
      changed = true;
    }

    final rawCustom = mergedRoot['customProviders'];
    if (rawCustom is Map && rawCustom.containsKey(cleanId)) {
      final removedEntry = rawCustom[cleanId] is Map
          ? Map<String, dynamic>.from(rawCustom[cleanId] as Map)
          : const <String, dynamic>{};
      removedEnv = removedEntry['apiKeyEnv']?.toString().trim() ?? removedEnv;
      final customMap = Map<String, dynamic>.from(rawCustom)..remove(cleanId);
      mergedRoot['customProviders'] = customMap;
      ops.add(
        FormMutationOp(
          kind: FormMutationOpKind.unset,
          path: ['customProviders', cleanId],
        ),
      );
      changed = true;
    } else if (rawCustom is List) {
      final nextList = <dynamic>[];
      var removedFromList = false;
      for (final item in rawCustom) {
        final itemId = item is Map
            ? (item['id'] ?? item['provider'] ?? item['name'])
                ?.toString()
                .trim()
            : null;
        if (itemId == cleanId) {
          removedEnv =
              (item as Map)['apiKeyEnv']?.toString().trim() ?? removedEnv;
          changed = true;
          removedFromList = true;
        } else {
          nextList.add(item);
        }
      }
      if (removedFromList) {
        mergedRoot['customProviders'] = nextList;
        touchedCustomList = true;
      }
    }

    final shouldReplace =
        changed && (forceReplaceNamespace || touchedCustomList);
    return ProviderDeletePatch(
      targetNamespace: nsPiAi,
      replacementValue: mergedRoot,
      changed: changed,
      removedCredentialEnvRef: removedEnv,
      replaceNamespace: shouldReplace,
      mutationOps: shouldReplace ? const [] : ops,
    );
  }

  @override
  String formatDeleteCustomProviderMessage() =>
      '将从 DSH llm-pi-ai 配置中移除该自定义渠道、模型列表及凭据。';

  // -------------------------------------------------------------------------
  // Internal helpers
  // -------------------------------------------------------------------------

  Map<String, String?> _orderEffortMap(Map<String, String?> src) {
    final ordered = <String, String?>{};
    for (final lvl in kCanonicalThinkingLevels) {
      if (src.containsKey(lvl.$1)) {
        ordered[lvl.$1] = src[lvl.$1];
      }
    }
    return ordered;
  }

  List<ProviderModelProfile> _decodeModelsList(dynamic rawModels) {
    if (rawModels is! List) return const [];
    final out = <ProviderModelProfile>[];
    for (final item in rawModels) {
      if (item is! Map) continue;
      final m = Map<String, dynamic>.from(item);
      final id = m['id']?.toString().trim() ?? '';
      if (id.isEmpty) continue;
      out.add(decodeModelProfile(id, m));
    }
    return out;
  }

  Map<String, ProviderModelProfile> _decodeModelOverrides(dynamic rawOverrides) {
    if (rawOverrides is! Map) return const {};
    final out = <String, ProviderModelProfile>{};
    for (final entry in rawOverrides.entries) {
      final id = entry.key.toString().trim();
      if (id.isEmpty || entry.value is! Map) continue;
      out[id] = decodeModelProfile(
        id,
        Map<String, dynamic>.from(entry.value as Map),
      );
    }
    return out;
  }

  Map<String, dynamic> _extractPiAiRouteEntry(
    Map<String, dynamic> root,
    String providerId,
  ) {
    final pMap = root['providers'];
    if (pMap is Map && pMap[providerId] is Map) {
      return Map<String, dynamic>.from(pMap[providerId] as Map);
    }
    final cRaw = root['customProviders'];
    if (cRaw is Map && cRaw[providerId] is Map) {
      return Map<String, dynamic>.from(cRaw[providerId] as Map);
    }
    if (cRaw is List) {
      for (final item in cRaw) {
        if (item is Map &&
            (item['id'] ?? item['provider'] ?? item['name'])
                    ?.toString()
                    .trim() ==
                providerId) {
          return Map<String, dynamic>.from(item);
        }
      }
    }
    return <String, dynamic>{};
  }

  List<String>? _resolvePiAiRoutePath(
    Map<String, dynamic> baseRoot,
    String providerId,
  ) {
    final cRaw = baseRoot['customProviders'];
    if (cRaw is Map && cRaw.containsKey(providerId)) {
      return ['customProviders', providerId];
    }
    if (cRaw is List) {
      final idx = cRaw.indexWhere(
        (x) =>
            x is Map &&
            (x['id'] ?? x['provider'] ?? x['name'])?.toString().trim() ==
                providerId,
      );
      if (idx >= 0) {
        // Legacy list-shaped `customProviders` cannot be safely field-addressed
        // without risking index drift across concurrent edits.
        return null;
      }
    }
    final pRaw = baseRoot['providers'];
    if (pRaw != null && pRaw is! Map) {
      return null;
    }
    return ['providers', providerId];
  }

  List<FormMutationOp> _diffMapFields({
    required List<String> basePath,
    required Map<String, dynamic> before,
    required Map<String, dynamic> after,
  }) {
    final ops = <FormMutationOp>[];
    for (final entry in after.entries) {
      final key = entry.key;
      final nextVal = entry.value;
      if (!before.containsKey(key) || !_deepEquals(before[key], nextVal)) {
        ops.add(
          FormMutationOp(
            kind: FormMutationOpKind.set,
            path: [...basePath, key],
            value: _deepCopy(nextVal),
          ),
        );
      }
    }
    for (final key in before.keys) {
      if (!after.containsKey(key)) {
        ops.add(
          FormMutationOp(
            kind: FormMutationOpKind.unset,
            path: [...basePath, key],
          ),
        );
      }
    }
    return ops;
  }

  static bool _deepEquals(dynamic a, dynamic b) {
    if (identical(a, b)) return true;
    if (a is Map && b is Map) {
      if (a.length != b.length) return false;
      for (final entry in a.entries) {
        if (!b.containsKey(entry.key)) return false;
        if (!_deepEquals(entry.value, b[entry.key])) return false;
      }
      return true;
    }
    if (a is List && b is List) {
      if (a.length != b.length) return false;
      for (var i = 0; i < a.length; i++) {
        if (!_deepEquals(a[i], b[i])) return false;
      }
      return true;
    }
    return a == b;
  }

  Map<String, dynamic> _mutatePiAiRoute(
    Map<String, dynamic> baseRoot,
    String providerId,
    Map<String, dynamic> Function(Map<String, dynamic> routeObj) mutator,
  ) {
    final mergedRoot = _deepCopyMap(baseRoot);
    final cRaw = mergedRoot['customProviders'];
    if (cRaw is Map && cRaw.containsKey(providerId)) {
      final cMap = Map<String, dynamic>.from(cRaw);
      cMap[providerId] = mutator(
        cMap[providerId] is Map
            ? Map<String, dynamic>.from(cMap[providerId] as Map)
            : const {},
      );
      mergedRoot['customProviders'] = cMap;
      return mergedRoot;
    }
    if (cRaw is List) {
      final idx = cRaw.indexWhere(
        (x) =>
            x is Map &&
            (x['id'] ?? x['provider'] ?? x['name'])?.toString().trim() ==
                providerId,
      );
      if (idx >= 0) {
        final nextList = List<dynamic>.of(cRaw);
        nextList[idx] = mutator(Map<String, dynamic>.from(cRaw[idx] as Map));
        mergedRoot['customProviders'] = nextList;
        return mergedRoot;
      }
    }
    final freshProviders = mergedRoot['providers'] is Map
        ? Map<String, dynamic>.from(mergedRoot['providers'] as Map)
        : <String, dynamic>{};
    freshProviders[providerId] = mutator(
      freshProviders[providerId] is Map
          ? Map<String, dynamic>.from(freshProviders[providerId] as Map)
          : const {},
    );
    mergedRoot['providers'] = freshProviders;
    return mergedRoot;
  }

  static Map<String, dynamic> _normalizeCredentialsMap(
    Map<String, dynamic> rawCreds,
  ) {
    final out = <String, dynamic>{};
    final entries =
        rawCreds['entries'] ?? rawCreds['credentials'] ?? rawCreds['items'];
    if (entries is List) {
      for (final item in entries.whereType<Map>()) {
        final k = (item['ref'] ?? item['name'] ?? item['key'])?.toString();
        if (k != null && k.isNotEmpty) {
          out[k] = Map<String, dynamic>.from(item);
        }
      }
      return out;
    }
    for (final e in rawCreds.entries) {
      if (e.key != 'v') out[e.key] = e.value;
    }
    return out;
  }

  static bool _isCredentialPresent(dynamic cinfo) =>
      cinfo is Map &&
      (cinfo['present'] == true ||
          cinfo['configured'] == true ||
          cinfo['set'] == true);

  static String _maskedPreview(dynamic cinfo, String fallback) {
    if (cinfo is Map && (cinfo['masked'] ?? cinfo['preview']) != null) {
      return (cinfo['masked'] ?? cinfo['preview']).toString();
    }
    return fallback;
  }

  static String _resolveEnvRef({
    required String providerId,
    required Map<String, dynamic>? piCfg,
    required dynamic nativeAuth,
    required String deepSeekEnv,
    required String commandCodeEnv,
  }) {
    final explicit = piCfg?['apiKeyEnv']?.toString().trim() ?? '';
    if (explicit.isNotEmpty) return explicit;
    if (nativeAuth is Map &&
        nativeAuth['env'] is List &&
        (nativeAuth['env'] as List).isNotEmpty) {
      return (nativeAuth['env'] as List).first.toString();
    }
    if (providerId == 'deepseek-official') {
      return deepSeekEnv.isNotEmpty ? deepSeekEnv : 'DEEPSEEK_API_KEY';
    }
    if (providerId == 'commandcode') {
      return commandCodeEnv.isNotEmpty ? commandCodeEnv : 'COMMANDCODE_API_KEY';
    }
    if (providerId == 'openai') return 'OPENAI_API_KEY';
    if (providerId == 'anthropic') return 'ANTHROPIC_API_KEY';
    return _defaultEnvRefForProvider(providerId);
  }

  static String _defaultEnvRefForProvider(String providerId) =>
      '${providerId.toUpperCase().replaceAll(RegExp(r'[^A-Z0-9]+'), '_')}_API_KEY';

  static String? _resolvePluginNsForProvider(
    String pid,
    Iterable<String> availableNamespaces,
  ) {
    final lower = pid.toLowerCase();
    final collapsedPid = lower
        .replaceFirst(RegExp(r'-acct-.*$'), '')
        .replaceFirst(RegExp(r'^dsh-'), '')
        .replaceAll(RegExp(r'[-_./]+'), '');
    for (final ns in availableNamespaces) {
      if (ns == nsPiAi || ns == nsDeepSeek || ns == nsCommandCode) continue;
      final n = ns.toLowerCase();
      final collapsedNs = n
          .replaceFirst(RegExp(r'^llm-'), '')
          .replaceAll(RegExp(r'[-_./]+'), '');
      if (n == lower ||
          n == 'llm-$lower' ||
          (collapsedPid.length >= 5 && collapsedNs == collapsedPid)) {
        return ns;
      }
    }
    return null;
  }

  static String _firstNonEmpty(List<String?> values) {
    for (final v in values) {
      if (v != null && v.trim().isNotEmpty) return v.trim();
    }
    return '';
  }

  static int? _asPositiveInt(dynamic v) {
    if (v is int) return v > 0 ? v : null;
    if (v is num && v.isFinite && v > 0) return v.round();
    if (v is String) {
      final parsed = int.tryParse(v.trim());
      return (parsed != null && parsed > 0) ? parsed : null;
    }
    return null;
  }

  static Map<String, dynamic> _deepCopyMap(Map<String, dynamic> src) =>
      Map<String, dynamic>.from(_deepCopy(src) as Map);

  static dynamic _deepCopy(dynamic src) {
    if (src is Map) {
      return <String, dynamic>{
        for (final e in src.entries) e.key.toString(): _deepCopy(e.value),
      };
    }
    if (src is List) {
      return [for (final item in src) _deepCopy(item)];
    }
    return src;
  }
}
