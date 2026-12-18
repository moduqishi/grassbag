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
  List<String> get supportedApiProtocols => kSupportedApiProtocols;

  @override
  List<(String, String)> get canonicalReasoningLevels =>
      kCanonicalThinkingLevels;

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

  /// Normalizes a reasoning effort map into canonical DSH escalation order.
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
      final rootCopy = _deepCopyMap(currentNamespaceValue);
      final providersMap = rootCopy['providers'] is Map
          ? Map<String, dynamic>.from(rootCopy['providers'] as Map)
          : <String, dynamic>{};
      final existingEntry = providersMap[cleanId] is Map
          ? Map<String, dynamic>.from(providersMap[cleanId] as Map)
          : <String, dynamic>{};

      existingEntry['displayName'] = cleanName;
      final resolvedProto = profile.apiProtocol.trim().isNotEmpty
          ? resolveApiProtocol(
              explicit: profile.apiProtocol,
              providerId: cleanId,
              baseUrl: cleanUrl,
            )
          : '';
      if (resolvedProto.isNotEmpty) {
        existingEntry['api'] = resolvedProto;
      }
      if (cleanUrl.isNotEmpty) {
        existingEntry['baseURL'] = cleanUrl;
      } else {
        existingEntry.remove('baseURL');
      }
      if (cleanEnv.isNotEmpty) {
        existingEntry['apiKeyEnv'] = cleanEnv;
      }
      if (includeModels) {
        if (profile.models.isNotEmpty) {
          existingEntry['models'] = [
            for (final m in profile.models) encodeModelProfile(m),
          ];
          existingEntry.remove('modelOverrides');
        } else {
          existingEntry.remove('models');
        }
      }
      providersMap[cleanId] = existingEntry;
      rootCopy['providers'] = providersMap;

      return ProviderSavePatch(
        targetNamespace: nsPiAi,
        replaceNamespace: true,
        replacementValue: rootCopy,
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
  ProviderSavePatch encodeModelMutation({
    required String providerId,
    required ProviderModelProfile model,
    String? previousModelId,
    required bool isBuiltinProvider,
    required Map<String, dynamic> currentNamespaceValue,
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
    final encodedModel = encodeModelProfile(
      model.copyWith(id: cleanId, extra: mergedExtra),
      asOverride: useModelOverrides,
    );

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
          nextEntry['models'] = freshModels;
          nextEntry.remove('modelOverrides');
        }
        return nextEntry;
      },
    );

    return ProviderSavePatch(
      targetNamespace: nsPiAi,
      replaceNamespace: true,
      replacementValue: nextRoot,
      usedPerModelOverrides: useModelOverrides,
    );
  }

  @override
  ProviderSavePatch encodeModelRemoval({
    required String providerId,
    required String modelId,
    required Map<String, dynamic> currentNamespaceValue,
  }) {
    final cleanProv = providerId.trim();
    final cleanId = modelId.trim();
    if (cleanProv.isEmpty || cleanId.isEmpty) {
      return const ProviderSavePatch(
        targetNamespace: nsPiAi,
        validationError: '渠道标识与模型 ID 不能为空',
      );
    }

    var usedOverrides = false;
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
          nextEntry['models'] = freshModels;
        }
        return nextEntry;
      },
    );

    return ProviderSavePatch(
      targetNamespace: nsPiAi,
      replaceNamespace: true,
      replacementValue: nextRoot,
      usedPerModelOverrides: usedOverrides,
    );
  }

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
