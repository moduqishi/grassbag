import '../agent_kernel_port.dart';
import '../kernel_models.dart';
import 'hermes_settings_port.dart';

/// Bidirectional model provider & parameter codec for remote Hermes Gateways.
///
/// Maps Hermes `/api/model/options` (or `/api/models/options`), `/api/model/info`,
/// `/api/model/auxiliary`, `/api/model/moa`, and `/api/providers/custom-endpoints`
/// into GrassBag's neutral [ProviderProfile], [ProviderModelProfile], and
/// `ModelCatalogGroup`-compatible `getModels()` structures (including reasoning
/// effort tiers, Mixture-of-Agents (MoA), and custom OpenAI-compatible endpoints).
class HermesProviderCodec implements ProviderCodecPort {
  const HermesProviderCodec();

  static const HermesProviderCodec instance = HermesProviderCodec();

  static const String nsMultiProvider = HermesSettingsPort.nsModels;
  static const String nsBuiltinOfficial = 'nous';
  static const String nsBuiltinAccount = 'nous-oauth';
  static const String nsBuiltinAux = HermesSettingsPort.nsAuxiliary;
  static const String nsCustomEndpoints = 'custom-endpoints';
  static const String nsMoa = 'moa';

  static const List<String> kSupportedApiProtocols = <String>[
    'openai-completions',
    'openai-responses',
    'anthropic-messages',
    'google-gemini',
  ];

  static const List<(String, String)> kSupportedApiProtocolOptions =
      <(String, String)>[
    ('openai-completions', 'OpenAI 兼容'),
    ('openai-responses', 'OpenAI Responses'),
    ('anthropic-messages', 'Anthropic'),
    ('google-gemini', 'Google Gemini'),
  ];

  static const Set<String> _allowedProtocols = <String>{
    'openai-completions',
    'openai-responses',
    'anthropic-messages',
    'google-gemini',
  };

  static const List<(String, String)> kCanonicalReasoningLevels =
      <(String, String)>[
    ('off', '关闭'),
    ('minimal', '极轻'),
    ('low', '轻度'),
    ('medium', '均衡'),
    ('high', '深度'),
    ('xhigh', '超高'),
    ('max', '极限'),
  ];

  static final Set<String> _reasoningLevelIds = <String>{
    for (final l in kCanonicalReasoningLevels) l.$1,
  };

  @override
  String get multiProviderNamespace => nsMultiProvider;

  @override
  String get builtinOfficialNamespace => nsBuiltinOfficial;

  @override
  String get builtinAccountNamespace => nsBuiltinAccount;

  @override
  String get builtinCommandCodeNamespace => nsBuiltinAux;

  @override
  List<String> get supportedApiProtocols => kSupportedApiProtocols;

  @override
  List<(String, String)> get supportedApiProtocolOptions =>
      kSupportedApiProtocolOptions;

  @override
  List<(String, String)> get canonicalReasoningLevels =>
      kCanonicalReasoningLevels;

  @override
  bool isSupportedApiProtocol(String protocol) =>
      _allowedProtocols.contains(protocol.trim());

  @override
  ProviderStorageKind classifyStorageNamespace(String namespaceId) {
    final clean = namespaceId.trim().toLowerCase();
    if (clean == nsBuiltinOfficial) return ProviderStorageKind.builtinOfficial;
    if (clean == nsBuiltinAccount || clean == 'account') {
      return ProviderStorageKind.accountManaged;
    }
    if (clean == nsMultiProvider || clean == nsCustomEndpoints) {
      return ProviderStorageKind.multiProviderRegistry;
    }
    if (clean == 'plugin-managed') return ProviderStorageKind.pluginManaged;
    return ProviderStorageKind.customNamespace;
  }

  @override
  bool isMultiProviderNamespace(String namespaceId) {
    final clean = namespaceId.trim().toLowerCase();
    return clean == nsMultiProvider || clean == nsCustomEndpoints;
  }

  @override
  bool isBuiltinOfficialNamespace(String namespaceId) =>
      namespaceId.trim().toLowerCase() == nsBuiltinOfficial;

  @override
  bool isManagedOrReadonlyNamespace(String namespaceId) {
    final clean = namespaceId.trim().toLowerCase();
    return clean.isEmpty ||
        clean == nsBuiltinAccount ||
        clean == 'account' ||
        clean == 'plugin-managed';
  }

  @override
  String resolveApiProtocol({
    String? explicit,
    String providerId = '',
    String baseUrl = '',
  }) {
    final clean = explicit?.trim() ?? '';
    if (_allowedProtocols.contains(clean)) return clean;
    final pid = providerId.trim().toLowerCase();
    final url = baseUrl.trim().toLowerCase();
    if (pid.contains('anthropic') || url.contains('anthropic')) {
      return 'anthropic-messages';
    }
    if (pid.contains('gemini') ||
        pid.contains('vertex') ||
        url.contains('generativelanguage.googleapis.com')) {
      return 'google-gemini';
    }
    if (pid == 'openai-codex' || pid == 'openai') {
      return 'openai-responses';
    }
    return 'openai-completions';
  }

  @override
  String protocolDisplayLabel(String? protocol) => switch (protocol) {
        'openai-completions' => 'OpenAI 兼容',
        'openai-responses' => 'OpenAI Responses',
        'anthropic-messages' => 'Anthropic',
        'google-gemini' => 'Google Gemini',
        nsBuiltinOfficial => 'Nous Research',
        nsMoa => 'Mixture of Agents (MoA)',
        _ => (protocol == null || protocol.isEmpty) ? 'Hermes Provider' : protocol,
      };

  @override
  String normalizeBaseUrl(String rawUrl) {
    var trimmed = rawUrl.trim();
    while (trimmed.endsWith('/')) {
      trimmed = trimmed.substring(0, trimmed.length - 1);
    }
    return trimmed;
  }

  @override
  Map<String, dynamic> extractMultiProviderEntries(
    Map<String, dynamic> multiProviderNamespaceValue,
  ) {
    final raw = multiProviderNamespaceValue['providers'] ??
        multiProviderNamespaceValue['custom_endpoints'];
    if (raw is Map) {
      return Map<String, dynamic>.from(raw);
    }
    if (raw is List) {
      final out = <String, dynamic>{};
      for (final item in raw) {
        if (item is Map) {
          final id = (item['id'] ?? item['name'] ?? item['provider'] ?? '')
              .toString()
              .trim();
          if (id.isNotEmpty) {
            out[id] = Map<String, dynamic>.from(item);
          }
        }
      }
      return out;
    }
    return const <String, dynamic>{};
  }

  @override
  Map<String, dynamic>? extractProviderEntry(
    Map<String, dynamic> multiProviderNamespaceValue,
    String providerId,
  ) {
    final cleanId = providerId.trim();
    if (cleanId.isEmpty) return null;
    final entries = extractMultiProviderEntries(multiProviderNamespaceValue);
    final found = entries[cleanId];
    return found is Map ? Map<String, dynamic>.from(found) : null;
  }

  @override
  Map<String, dynamic>? extractStoredModelRaw(
    Map<String, dynamic> multiProviderNamespaceValue,
    String providerId,
    String modelId,
  ) {
    final prov = extractProviderEntry(multiProviderNamespaceValue, providerId);
    if (prov == null) return null;
    final rawModels = prov['models'];
    if (rawModels is List) {
      for (final item in rawModels) {
        if (item is Map &&
            (item['id'] ?? item['model'])?.toString().trim() == modelId.trim()) {
          return Map<String, dynamic>.from(item);
        }
      }
    }
    return null;
  }

  @override
  bool hasStoredModelId(
    Map<String, dynamic> multiProviderNamespaceValue,
    String providerId,
    String modelId,
  ) =>
      extractStoredModelRaw(multiProviderNamespaceValue, providerId, modelId) !=
      null;

  @override
  bool isEnvRefReferencedInMultiProvider(
    Map<String, dynamic> multiProviderNamespaceValue,
    String envRef, {
    String? excludeProviderId,
  }) {
    final cleanEnv = envRef.trim();
    if (cleanEnv.isEmpty) return false;
    final entries = extractMultiProviderEntries(multiProviderNamespaceValue);
    for (final entry in entries.entries) {
      if (excludeProviderId != null && entry.key == excludeProviderId.trim()) {
        continue;
      }
      if (entry.value is Map) {
        final v = entry.value as Map;
        final ref = (v['api_key_env'] ?? v['apiKeyEnv'] ?? '').toString().trim();
        if (ref == cleanEnv) return true;
      }
    }
    return false;
  }

  @override
  ({String baseUrl, String envRef}) extractDirectNamespaceConnection(
    String namespaceId,
    Map<String, dynamic> namespaceValue,
  ) {
    return (
      baseUrl: (namespaceValue['base_url'] ??
              namespaceValue['baseURL'] ??
              namespaceValue['api_base'] ??
              '')
          .toString()
          .trim(),
      envRef: (namespaceValue['api_key_env'] ??
              namespaceValue['apiKeyEnv'] ??
              '')
          .toString()
          .trim(),
    );
  }

  @override
  Map<String, String?> normalizeReasoningEffortMap(dynamic raw) {
    final parsed = <String, String?>{};
    if (raw is Map) {
      for (final entry in raw.entries) {
        final k = entry.key.toString().trim().toLowerCase();
        if (!_reasoningLevelIds.contains(k)) continue;
        final v = entry.value?.toString().trim();
        parsed[k] = k == 'off'
            ? (v == null || v.isEmpty ? null : v)
            : (v == null || v.isEmpty ? k : v);
      }
    } else if (raw is List) {
      return reasoningEffortsFromExternalNames(
        raw.map((e) => e.toString()).toList(growable: false),
      );
    }
    if (parsed.isEmpty) {
      return const <String, String?>{
        'off': null,
        'low': 'low',
        'medium': 'medium',
        'high': 'high',
      };
    }
    return orderReasoningEffortMap(parsed);
  }

  @override
  Map<String, String?> orderReasoningEffortMap(Map<String, String?> src) {
    final out = <String, String?>{};
    for (final level in kCanonicalReasoningLevels) {
      if (src.containsKey(level.$1)) {
        out[level.$1] = src[level.$1];
      }
    }
    return out;
  }

  @override
  Map<String, dynamic> serializeReasoningEffortMap(Map<String, String?> src) {
    final ordered = orderReasoningEffortMap(src);
    return <String, dynamic>{
      for (final entry in ordered.entries)
        entry.key: entry.key == 'off' ? entry.value : (entry.value ?? entry.key),
    };
  }

  @override
  Map<String, String?> reasoningEffortsFromExternalNames(
    List<String> rawEfforts,
  ) {
    if (rawEfforts.isEmpty) {
      return const <String, String?>{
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
      final key = switch (norm) {
        'none' || 'off' => 'off',
        'minimal' => 'minimal',
        'low' => 'low',
        'medium' || 'mid' => 'medium',
        'high' => 'high',
        'xhigh' || 'very_high' || 'very-high' => 'xhigh',
        'max' || 'ultra' => 'max',
        _ => null,
      };
      if (key != null) {
        out[key] = key == 'off' ? null : raw.trim();
      }
    }
    return orderReasoningEffortMap(out);
  }

  /// Translates Hermes `/api/model/options`, `/api/model/info`, `/api/model/auxiliary`,
  /// `/api/model/moa`, and `/api/providers/custom-endpoints` payloads into GrassBag's
  /// unified `getModels()` catalog map (`catalog: {groups, routableProviders, default}`,
  /// plus `providers`, `current`, `auxiliary`, `moa`, `customEndpoints`).
  Map<String, dynamic> buildModelCatalogPayload({
    required Map<String, dynamic> optionsRaw,
    Map<String, dynamic> infoRaw = const <String, dynamic>{},
    Map<String, dynamic> auxiliaryRaw = const <String, dynamic>{},
    Map<String, dynamic> moaRaw = const <String, dynamic>{},
    List<Map<String, dynamic>> customEndpoints = const <Map<String, dynamic>>[],
  }) {
    final grouped = <String, List<Map<String, dynamic>>>{};
    final displayNames = <String, String>{};
    final routableSet = <String>{};
    final providerMeta = <String, Map<String, dynamic>>{};

    String labelForEffort(String id) {
      for (final level in kCanonicalReasoningLevels) {
        if (level.$1 == id) return level.$2;
      }
      return id;
    }

    void addModel(
      String providerId,
      Map<String, dynamic> rawModel, {
      Map<String, dynamic>? capabilityHint,
    }) {
      final cleanProv = providerId.trim().isEmpty ? 'hermes' : providerId.trim();
      final modelId =
          (rawModel['id'] ?? rawModel['model'] ?? rawModel['name'] ?? '')
              .toString()
              .trim();
      if (modelId.isEmpty) return;
      final list = grouped.putIfAbsent(cleanProv, () => <Map<String, dynamic>>[]);
      if (list.any((m) => m['id'] == modelId)) return;

      final merged = capabilityHint != null
          ? <String, dynamic>{...capabilityHint, ...rawModel}
          : rawModel;
      final effortsRaw = merged['reasoning_efforts'] ??
          merged['reasoningEfforts'] ??
          merged['efforts'];
      final canDisableReasoning = merged['can_disable_reasoning'] != false;
      final supportsReasoning = merged['reasoning'] == true ||
          merged['supports_reasoning'] == true ||
          (effortsRaw is List && effortsRaw.isNotEmpty) ||
          (effortsRaw is Map && effortsRaw.isNotEmpty);

      List<Map<String, dynamic>> effortOptions = const <Map<String, dynamic>>[];
      List<String> effortIds = const <String>[];
      if (supportsReasoning) {
        final normalized = normalizeReasoningEffortMap(effortsRaw);
        final keys = <String>[
          for (final k in normalized.keys)
            if (k != 'off' || canDisableReasoning) k,
        ];
        effortIds = keys;
        effortOptions = <Map<String, dynamic>>[
          for (final k in keys)
            <String, dynamic>{'id': k, 'name': labelForEffort(k)},
        ];
      }

      final supportsImage = merged['vision'] == true ||
          merged['supports_image'] == true ||
          merged['multimodal'] == true;
      final contextWindow = _asPositiveInt(
        merged['context_window'] ?? merged['contextWindow'] ?? merged['context_length'],
      );
      final maxTokens = _asPositiveInt(
        merged['max_tokens'] ?? merged['maxTokens'],
      );

      list.add(<String, dynamic>{
        'id': modelId,
        'name': (merged['display_name'] ?? merged['name'] ?? modelId).toString(),
        'provider': cleanProv,
        if (merged['description'] != null)
          'description': merged['description'].toString(),
        if (contextWindow != null) 'contextWindow': contextWindow,
        if (maxTokens != null) 'maxTokens': maxTokens,
        'inputModalities': <String>['text', if (supportsImage) 'image'],
        'supportsImage': supportsImage,
        if (supportsReasoning)
          'reasoning': <String, dynamic>{
            'supported': true,
            'efforts': effortOptions,
            if (effortIds.contains('medium'))
              'defaultEffort': 'medium'
            else if (effortIds.isNotEmpty)
              'defaultEffort': effortIds.first,
          },
        if (effortIds.isNotEmpty) 'reasoningEfforts': effortIds,
      });
    }

    // 1. Parse `providers` (real `GET /api/model/options` list or map)
    final rawProviders = optionsRaw['providers'];
    if (rawProviders is List) {
      for (final p in rawProviders) {
        if (p is! Map) continue;
        final pm = Map<String, dynamic>.from(p);
        // Real `hermes_cli/inventory.py::build_model_options_payload` uses `slug` + `name`!
        final pid = (pm['slug'] ?? pm['id'] ?? pm['provider'] ?? pm['name'] ?? '')
            .toString()
            .trim();
        if (pid.isEmpty) continue;
        displayNames[pid] =
            (pm['name'] ?? pm['display_name'] ?? pm['label'] ?? pid).toString();
        final isConfigured = pm['authenticated'] == true ||
            pm['configured'] == true ||
            pm['is_current'] == true ||
            pm['is_user_defined'] == true;
        if (isConfigured) {
          routableSet.add(pid);
        }
        providerMeta[pid] = pm;

        final rawCaps = pm['capabilities'];
        final capsMap = rawCaps is Map
            ? <String, Map<String, dynamic>>{
                for (final e in rawCaps.entries)
                  if (e.value is Map)
                    e.key.toString(): Map<String, dynamic>.from(e.value as Map),
              }
            : const <String, Map<String, dynamic>>{};

        final models = pm['models'];
        if (models is List) {
          for (final m in models) {
            if (m is Map) {
              final mm = Map<String, dynamic>.from(m);
              final mid = (mm['id'] ?? mm['model'] ?? mm['name'] ?? '').toString().trim();
              addModel(pid, mm, capabilityHint: capsMap[mid]);
            } else if (m is String && m.trim().isNotEmpty) {
              final mid = m.trim();
              addModel(
                pid,
                <String, dynamic>{'id': mid},
                capabilityHint: capsMap[mid],
              );
            }
          }
        }
      }
    } else if (rawProviders is Map) {
      for (final entry in rawProviders.entries) {
        final pid = entry.key.toString().trim();
        final v = entry.value;
        if (v is Map) {
          final vm = Map<String, dynamic>.from(v);
          displayNames[pid] =
              (vm['name'] ?? vm['display_name'] ?? vm['label'] ?? pid).toString();
          if (vm['authenticated'] != false && vm['configured'] != false) {
            routableSet.add(pid);
          }
          providerMeta[pid] = vm;
          final models = vm['models'];
          if (models is List) {
            for (final m in models) {
              if (m is Map) {
                addModel(pid, Map<String, dynamic>.from(m));
              } else if (m is String && m.trim().isNotEmpty) {
                addModel(pid, <String, dynamic>{'id': m.trim()});
              }
            }
          }
        } else if (v is List) {
          routableSet.add(pid);
          for (final m in v) {
            if (m is Map) {
              addModel(pid, Map<String, dynamic>.from(m));
            } else if (m is String && m.trim().isNotEmpty) {
              addModel(pid, <String, dynamic>{'id': m.trim()});
            }
          }
        }
      }
    }

    // 2. Parse flat `models` / `options` arrays when present
    final flatModels = optionsRaw['models'] ?? optionsRaw['options'];
    if (flatModels is List) {
      for (final m in flatModels) {
        if (m is Map) {
          final map = Map<String, dynamic>.from(m);
          final pid = (map['provider'] ?? 'hermes').toString();
          routableSet.add(pid);
          addModel(pid, map);
        } else if (m is String && m.trim().isNotEmpty) {
          final rawId = m.trim();
          final slash = rawId.indexOf('/');
          final pid = slash > 0 ? rawId.substring(0, slash) : 'hermes';
          routableSet.add(pid);
          addModel(pid, <String, dynamic>{'id': rawId});
        }
      }
    }

    // 3. Fold custom endpoints as routable provider groups
    for (final ep in customEndpoints) {
      final pid = (ep['id'] ?? ep['name'] ?? 'custom').toString().trim();
      if (pid.isEmpty) continue;
      routableSet.add(pid);
      displayNames[pid] =
          (ep['display_name'] ?? ep['name'] ?? pid).toString().trim();
      final epModel = ep['model']?.toString().trim();
      if (epModel != null && epModel.isNotEmpty) {
        addModel(pid, <String, dynamic>{
          'id': epModel,
          'name': ep['model_name'] ?? epModel,
          if (ep['context_length'] != null) 'context_window': ep['context_length'],
        });
      }
      final epModels = ep['models'];
      if (epModels is List) {
        for (final m in epModels) {
          if (m is Map) {
            addModel(pid, Map<String, dynamic>.from(m));
          } else if (m is String && m.trim().isNotEmpty) {
            addModel(pid, <String, dynamic>{'id': m.trim()});
          }
        }
      }
    }

    // 4. Fold Mixture-of-Agents (MoA) virtual entry if enabled
    if (moaRaw['enabled'] == true) {
      routableSet.add(nsMoa);
      displayNames[nsMoa] = 'Mixture of Agents (MoA)';
      final aggregator = (moaRaw['aggregator_model'] ?? 'moa/default').toString();
      addModel(nsMoa, <String, dynamic>{
        'id': aggregator,
        'name': 'MoA 聚合 · $aggregator',
        'reasoning': true,
      });
    }

    final activeModel = (infoRaw['model'] ??
            infoRaw['current_model'] ??
            optionsRaw['model'] ??
            optionsRaw['current_model'])
        ?.toString()
        .trim();
    final activeProvider = (infoRaw['provider'] ??
            infoRaw['current_provider'] ??
            optionsRaw['provider'] ??
            optionsRaw['current_provider'])
        ?.toString()
        .trim();
    final activeReasoning = (infoRaw['reasoning_effort'] ??
            optionsRaw['reasoning_effort'])
        ?.toString()
        .trim();

    if (activeModel != null && activeModel.isNotEmpty) {
      final pid = (activeProvider != null && activeProvider.isNotEmpty)
          ? activeProvider
          : (activeModel.contains('/') ? activeModel.split('/').first : 'hermes');
      routableSet.add(pid);
      addModel(pid, <String, dynamic>{
        'id': activeModel,
        if (infoRaw['context_length'] != null)
          'context_window': infoRaw['context_length'],
        'reasoning': activeReasoning != null && activeReasoning.isNotEmpty,
      });
    }

    // Ensure every group with models is routable if nothing explicitly advertised `authenticated`.
    if (routableSet.isEmpty) {
      routableSet.addAll(grouped.keys);
    }

    final catalogGroups = <Map<String, dynamic>>[
      for (final entry in grouped.entries)
        <String, dynamic>{
          'id': entry.key,
          'name': displayNames[entry.key] ?? entry.key,
          'provider': entry.key,
          'displayName': displayNames[entry.key] ?? entry.key,
          'configured': routableSet.contains(entry.key),
          'authenticated': providerMeta[entry.key]?['authenticated'] == true ||
              routableSet.contains(entry.key),
          if (providerMeta[entry.key]?['api_url'] != null)
            'base_url': providerMeta[entry.key]!['api_url'],
          if (providerMeta[entry.key]?['key_env'] != null)
            'api_key_env': providerMeta[entry.key]!['key_env'],
          'models': entry.value,
        },
    ];

    final defaultSelection = <String, dynamic>{
      if (activeProvider != null && activeProvider.isNotEmpty)
        'provider': activeProvider,
      if (activeModel != null && activeModel.isNotEmpty) 'model': activeModel,
      if (activeReasoning != null && activeReasoning.isNotEmpty)
        'reasoningEffort': activeReasoning,
    };

    return <String, dynamic>{
      'providers': catalogGroups,
      'catalog': <String, dynamic>{
        'groups': catalogGroups,
        'routableProviders': routableSet.toList(growable: false),
        'default': defaultSelection,
      },
      'current': defaultSelection,
      if (auxiliaryRaw.isNotEmpty) 'auxiliary': auxiliaryRaw,
      if (moaRaw.isNotEmpty) 'moa': moaRaw,
      if (customEndpoints.isNotEmpty) 'customEndpoints': customEndpoints,
    };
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
    final out = <String, ProviderProfile>{};

    void mergeRawProvider(Map<String, dynamic> raw, {bool isCustom = false}) {
      final id =
          (raw['id'] ?? raw['provider'] ?? raw['name'] ?? '').toString().trim();
      if (id.isEmpty) return;
      final displayName = (providerDisplayNames[id] ??
              raw['display_name'] ??
              raw['displayName'] ??
              raw['label'] ??
              raw['name'] ??
              id)
          .toString()
          .trim();
      final baseUrl = normalizeBaseUrl(
        (raw['base_url'] ?? raw['baseURL'] ?? raw['url'] ?? '').toString(),
      );
      final envRef =
          (raw['api_key_env'] ?? raw['apiKeyEnv'] ?? '').toString().trim();
      final rawModels = raw['models'];
      final models = <ProviderModelProfile>[];
      if (rawModels is List) {
        for (final m in rawModels) {
          if (m is Map) {
            final map = Map<String, dynamic>.from(m);
            final mid = (map['id'] ?? map['model'] ?? '').toString().trim();
            if (mid.isNotEmpty) {
              models.add(decodeModelProfile(mid, map));
            }
          } else if (m is String && m.trim().isNotEmpty) {
            models.add(ProviderModelProfile(id: m.trim()));
          }
        }
      }
      final configured = raw['configured'] == true ||
          raw['authenticated'] == true ||
          raw['enabled'] == true ||
          routableProviders.contains(id) ||
          (envRef.isNotEmpty && credentials[envRef] != null) ||
          (id == nsBuiltinOfficial && accountSignedIn);
      out[id] = ProviderProfile(
        id: id,
        displayName: displayName.isEmpty ? id : displayName,
        storageNamespace: isCustom ? nsCustomEndpoints : nsMultiProvider,
        storageKind: id == nsBuiltinOfficial
            ? ProviderStorageKind.builtinOfficial
            : ProviderStorageKind.multiProviderRegistry,
        apiProtocol: resolveApiProtocol(
          explicit: (raw['api'] ?? raw['protocol'])?.toString(),
          providerId: id,
          baseUrl: baseUrl,
        ),
        baseUrl: baseUrl,
        credentialEnvRef: envRef,
        configured: configured,
        modelsCount: modelCountsByProvider[id] ?? models.length,
        models: List<ProviderModelProfile>.unmodifiable(models),
        isBuiltin: !isCustom && raw['custom'] != true,
        isAccountManaged: raw['oauth'] == true || id == nsBuiltinAccount,
        description: (raw['description'] ?? '').toString(),
      );
    }

    for (final p in runtimeProviders) {
      mergeRawProvider(p);
    }
    for (final p in configurableProviders) {
      mergeRawProvider(p);
    }
    final nsVal = settingsByNamespace[nsMultiProvider] ?? const <String, dynamic>{};
    final entries = extractMultiProviderEntries(nsVal);
    for (final entry in entries.entries) {
      if (entry.value is Map) {
        mergeRawProvider(
          <String, dynamic>{'id': entry.key, ...Map<String, dynamic>.from(entry.value as Map)},
          isCustom: true,
        );
      }
    }

    return out.values.toList(growable: false);
  }

  @override
  ProviderModelProfile decodeModelProfile(
    String modelId,
    Map<String, dynamic> raw,
  ) {
    final resolvedId = (raw['id'] ?? raw['model'] ?? modelId).toString().trim();
    final effortsRaw = raw['reasoning_efforts'] ?? raw['reasoningEfforts'];
    final reasoningEnabled = raw['reasoning'] == true ||
        raw['supports_reasoning'] == true ||
        (effortsRaw is Map && effortsRaw.isNotEmpty) ||
        (effortsRaw is List && effortsRaw.isNotEmpty);
    return ProviderModelProfile(
      id: resolvedId.isEmpty ? modelId : resolvedId,
      displayName:
          (raw['display_name'] ?? raw['name'] ?? '').toString().trim(),
      contextWindow: _asPositiveInt(raw['context_window'] ?? raw['contextWindow']),
      maxTokens: _asPositiveInt(raw['max_tokens'] ?? raw['maxTokens']),
      reasoningEnabled: reasoningEnabled,
      reasoningEfforts: reasoningEnabled
          ? normalizeReasoningEffortMap(effortsRaw)
          : const <String, String?>{},
      supportsImage: raw['vision'] == true ||
          raw['supports_image'] == true ||
          raw['supportsImage'] == true,
    );
  }

  @override
  Map<String, dynamic> encodeModelProfile(
    ProviderModelProfile profile, {
    bool asOverride = false,
  }) {
    return <String, dynamic>{
      if (!asOverride) 'id': profile.id,
      if (profile.displayName.trim().isNotEmpty) 'name': profile.displayName.trim(),
      if (profile.contextWindow != null) 'context_window': profile.contextWindow,
      if (profile.maxTokens != null) 'max_tokens': profile.maxTokens,
      'reasoning': profile.reasoningEnabled,
      if (profile.reasoningEnabled && profile.reasoningEfforts.isNotEmpty)
        'reasoning_efforts': serializeReasoningEffortMap(profile.reasoningEfforts),
      if (profile.supportsImage) 'vision': true,
    };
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
    if (cleanId.isEmpty) {
      return const ProviderSavePatch(
        targetNamespace: nsMultiProvider,
        validationError: 'Provider ID 不能为空',
      );
    }
    final payload = <String, dynamic>{
      'id': cleanId,
      'name': profile.displayName.trim().isNotEmpty
          ? profile.displayName.trim()
          : cleanId,
      if (profile.baseUrl.trim().isNotEmpty)
        'base_url': normalizeBaseUrl(profile.baseUrl),
      if (profile.apiProtocol.trim().isNotEmpty) 'api': profile.apiProtocol.trim(),
      if (profile.credentialEnvRef.trim().isNotEmpty)
        'api_key_env': profile.credentialEnvRef.trim(),
      if (includeModels)
        'models': rawModels ??
            [for (final m in profile.models) encodeModelProfile(m)],
    };
    return ProviderSavePatch(
      targetNamespace: nsMultiProvider,
      replaceNamespace: forceReplaceNamespace,
      replacementValue: <String, dynamic>{
        ...currentNamespaceValue,
        'providers': <String, dynamic>{
          ...extractMultiProviderEntries(currentNamespaceValue),
          cleanId: payload,
        },
      },
      mutationOps: <FormMutationOp>[
        FormMutationOp(
          kind: FormMutationOpKind.set,
          path: <String>['providers', cleanId],
          value: payload,
        ),
      ],
    );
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
    final cleanUrl = normalizeBaseUrl(baseUrl);
    final cleanEnv = envRef.trim();
    final pid = providerId?.trim() ?? '';
    final pathPrefix = pid.isNotEmpty ? <String>['providers', pid] : <String>[];
    final ops = <FormMutationOp>[
      if (cleanUrl.isNotEmpty)
        FormMutationOp(
          kind: FormMutationOpKind.set,
          path: <String>[...pathPrefix, 'base_url'],
          value: cleanUrl,
        ),
      if (cleanEnv.isNotEmpty)
        FormMutationOp(
          kind: FormMutationOpKind.set,
          path: <String>[...pathPrefix, 'api_key_env'],
          value: cleanEnv,
        ),
    ];
    return ProviderSavePatch(
      targetNamespace: settingsNamespace.trim().isNotEmpty
          ? settingsNamespace.trim()
          : nsMultiProvider,
      replaceNamespace: forceReplaceNamespace,
      mutationOps: ops,
    );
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
    final encoded = encodeModelProfile(model);
    return ProviderSavePatch(
      targetNamespace: nsMultiProvider,
      replaceNamespace: forceReplaceNamespace,
      mutationOps: <FormMutationOp>[
        FormMutationOp(
          kind: FormMutationOpKind.set,
          path: <String>['providers', providerId.trim(), 'models', model.id.trim()],
          value: encoded,
        ),
      ],
    );
  }

  @override
  ProviderSavePatch encodeModelRemoval({
    required String providerId,
    required String modelId,
    required Map<String, dynamic> currentNamespaceValue,
    bool forceReplaceNamespace = false,
  }) {
    return ProviderSavePatch(
      targetNamespace: nsMultiProvider,
      replaceNamespace: forceReplaceNamespace,
      mutationOps: <FormMutationOp>[
        FormMutationOp(
          kind: FormMutationOpKind.unset,
          path: <String>['providers', providerId.trim(), 'models', modelId.trim()],
        ),
      ],
    );
  }

  @override
  ProviderDeletePatch encodeProviderRemoval({
    required String providerId,
    required Map<String, dynamic> currentNamespaceValue,
    bool forceReplaceNamespace = false,
  }) {
    final cleanId = providerId.trim();
    final existing = extractMultiProviderEntries(currentNamespaceValue);
    final removed = existing[cleanId];
    final nextProviders = Map<String, dynamic>.from(existing)..remove(cleanId);
    final envRef = removed is Map
        ? (removed['api_key_env'] ?? removed['apiKeyEnv'] ?? '').toString().trim()
        : '';
    return ProviderDeletePatch(
      targetNamespace: nsMultiProvider,
      replacementValue: <String, dynamic>{
        ...currentNamespaceValue,
        'providers': nextProviders,
      },
      changed: removed != null,
      removedCredentialEnvRef: envRef,
      replaceNamespace: forceReplaceNamespace,
      mutationOps: <FormMutationOp>[
        FormMutationOp(
          kind: FormMutationOpKind.unset,
          path: <String>['providers', cleanId],
        ),
      ],
    );
  }

  @override
  String formatDeleteCustomProviderMessage() =>
      '删除该自定义模型端点后，将从远端 Hermes Gateway 配置中移除。';

  static int? _asPositiveInt(Object? raw) {
    if (raw is int && raw > 0) return raw;
    if (raw is num && raw.toInt() > 0) return raw.toInt();
    if (raw is String) {
      final n = int.tryParse(raw.trim());
      return (n != null && n > 0) ? n : null;
    }
    return null;
  }
}
