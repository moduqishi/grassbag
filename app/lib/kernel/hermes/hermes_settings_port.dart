import '../agent_kernel_port.dart';
import '../kernel_models.dart';

/// Hermes concrete implementation of [KernelSettingsPort].
///
/// Maps GrassBag's semantic [SettingsDomain] buckets to Hermes Gateway's
/// `config.yaml` / `/api/config/schema` tab namespaces (`general`, `agent`,
/// `terminal`, `display`, `delegation`, `memory`, `compression`, `security`,
/// `browser`, `voice`, `tts`, `stt`, `logging`, `discord`, `auxiliary`, `mcp`,
/// `models`).
class HermesSettingsPort
    implements
        KernelSettingsPort,
        KernelSettingsFieldCodec,
        KernelSettingsPreferenceFieldCodec {
  const HermesSettingsPort();

  static const HermesSettingsPort instance = HermesSettingsPort();

  static const String nsGeneral = 'general';
  static const String nsAgent = 'agent';
  static const String nsTerminal = 'terminal';
  static const String nsDisplay = 'display';
  static const String nsDelegation = 'delegation';
  static const String nsMemory = 'memory';
  static const String nsCompression = 'compression';
  static const String nsSecurity = 'security';
  static const String nsBrowser = 'browser';
  static const String nsVoice = 'voice';
  static const String nsTts = 'tts';
  static const String nsStt = 'stt';
  static const String nsLogging = 'logging';
  static const String nsDiscord = 'discord';
  static const String nsAuxiliary = 'auxiliary';
  static const String nsModels = 'models';
  static const String nsMcp = 'mcp';
  static const String nsProfiles = 'profiles';

  /// Official 15 Hermes config schema tab order (`config_env.py`).
  static const List<String> canonicalConfigTabs = <String>[
    nsGeneral,
    nsAgent,
    nsTerminal,
    nsDisplay,
    nsDelegation,
    nsMemory,
    nsCompression,
    nsSecurity,
    nsBrowser,
    nsVoice,
    nsTts,
    nsStt,
    nsLogging,
    nsDiscord,
    nsAuxiliary,
  ];

  static const Map<SettingsDomain, String> _domainToNamespace =
      <SettingsDomain, String>{
    SettingsDomain.defaultModel: nsModels,
    SettingsDomain.presetRegistry: nsProfiles,
    SettingsDomain.permissions: nsSecurity,
    SettingsDomain.conversation: nsDisplay,
    SettingsDomain.theme: nsDisplay,
    SettingsDomain.chatDisplay: nsDisplay,
    SettingsDomain.locale: nsGeneral,
    SettingsDomain.accountOptions: nsGeneral,
    SettingsDomain.sessionTelemetry: nsLogging,
    SettingsDomain.webSearch: nsBrowser,
    SettingsDomain.mcpManager: nsMcp,
    SettingsDomain.subagent: nsDelegation,
    SettingsDomain.subagentModelSelection: nsAuxiliary,
    SettingsDomain.agentLoop: nsAgent,
    SettingsDomain.shellSandbox: nsTerminal,
    SettingsDomain.multiProviderRegistry: nsModels,
    SettingsDomain.builtinOfficialProvider: nsModels,
    SettingsDomain.builtinAccountProvider: nsModels,
    SettingsDomain.builtinCommandCodeProvider: nsAuxiliary,
  };

  static const Map<String, SettingsDomain> _namespaceToDomain =
      <String, SettingsDomain>{
    nsModels: SettingsDomain.defaultModel,
    nsProfiles: SettingsDomain.presetRegistry,
    nsSecurity: SettingsDomain.permissions,
    nsDisplay: SettingsDomain.chatDisplay,
    nsGeneral: SettingsDomain.locale,
    nsLogging: SettingsDomain.sessionTelemetry,
    nsBrowser: SettingsDomain.webSearch,
    nsMcp: SettingsDomain.mcpManager,
    nsDelegation: SettingsDomain.subagent,
    nsAuxiliary: SettingsDomain.subagentModelSelection,
    nsAgent: SettingsDomain.agentLoop,
    nsTerminal: SettingsDomain.shellSandbox,
  };

  static const List<String> _conversationNamespaces = <String>[
    nsGeneral,
    nsDisplay,
    nsVoice,
    nsTts,
    nsStt,
  ];

  static const List<String> _agentRuntimeNamespaces = <String>[
    nsAgent,
    nsDelegation,
    nsTerminal,
    nsSecurity,
    nsMemory,
    nsCompression,
    nsBrowser,
    nsAuxiliary,
    nsLogging,
    nsDiscord,
  ];

  @override
  String namespaceFor(SettingsDomain domain) =>
      _domainToNamespace[domain] ?? nsGeneral;

  @override
  SettingsDomain? domainForNamespace(String namespaceId) =>
      _namespaceToDomain[namespaceId.trim().toLowerCase()];

  @override
  String dynamicOptionKey(SettingsDomain domain, String fieldKey) =>
      '${namespaceFor(domain)}.$fieldKey';

  @override
  List<String> get conversationSectionNamespaces => _conversationNamespaces;

  @override
  List<String> get agentRuntimeSectionNamespaces => _agentRuntimeNamespaces;

  @override
  bool isModelProviderNamespace(String namespaceId) {
    final ns = namespaceId.trim().toLowerCase();
    return ns == nsModels || ns == nsAuxiliary || ns == 'moa' || ns == 'providers';
  }

  @override
  bool isWebExtensionNamespace(String namespaceId) =>
      namespaceId.trim().toLowerCase() == nsBrowser;

  @override
  bool requiresLiveDomainHydration(String namespaceId) {
    final ns = namespaceId.trim().toLowerCase();
    return ns == nsModels ||
        ns == nsAuxiliary ||
        ns == nsMcp ||
        ns == nsProfiles ||
        ns == nsSecurity ||
        ns == nsMemory ||
        ns == nsGeneral;
  }

  @override
  SettingsNamespaceCategory classifyNamespaceCategory(String namespaceId) {
    final ns = namespaceId.trim().toLowerCase();
    switch (ns) {
      case nsModels:
      case nsAuxiliary:
      case 'moa':
        return SettingsNamespaceCategory.model;
      case nsTerminal:
        return SettingsNamespaceCategory.sandbox;
      case nsSecurity:
        return SettingsNamespaceCategory.permission;
      case nsDelegation:
      case nsAgent:
        return SettingsNamespaceCategory.subagent;
      case nsProfiles:
        return SettingsNamespaceCategory.preset;
      case nsBrowser:
        return SettingsNamespaceCategory.web;
      case nsMcp:
        return SettingsNamespaceCategory.mcp;
      case nsDisplay:
        return SettingsNamespaceCategory.appearance;
      case nsVoice:
      case nsTts:
      case nsStt:
      case nsDiscord:
        return SettingsNamespaceCategory.chat;
      default:
        return SettingsNamespaceCategory.general;
    }
  }

  @override
  String formatMcpPluginDisabledHint() =>
      '远程 Hermes Gateway 支持直接管理 stdio / HTTP / OAuth MCP 服务器。';

  @override
  String readWebSearchProvider(Map<String, dynamic>? namespaceValue) =>
      (namespaceValue?['search_provider'] ??
              namespaceValue?['provider'] ??
              namespaceValue?['searchProvider'] ??
              '')
          .toString()
          .trim();

  @override
  int? readSubagentMaxDepth(Map<String, dynamic>? namespaceValue) =>
      _parseInt(namespaceValue?['max_depth'] ?? namespaceValue?['maxDepth']);

  @override
  int? readMaxParallelToolCalls(Map<String, dynamic>? namespaceValue) =>
      _parseInt(
        namespaceValue?['max_parallel_tool_calls'] ??
            namespaceValue?['max_iterations'] ??
            namespaceValue?['maxParallelToolCalls'],
      );

  @override
  int readConfiguredMcpServerCount(Map<String, dynamic>? namespaceValue) {
    final servers = namespaceValue?['servers'];
    if (servers is Map) return servers.length;
    if (servers is List) return servers.length;
    return 0;
  }

  @override
  bool readSessionTelemetryEnabled(Map<String, dynamic>? namespaceValue) =>
      namespaceValue?['shared_metrics'] == true ||
      namespaceValue?['telemetry_enabled'] == true ||
      namespaceValue?['enabled'] == true;

  @override
  Map<String, dynamic> buildSessionTelemetryTogglePatch(bool enabled) =>
      <String, dynamic>{'shared_metrics': enabled};

  @override
  String? readDefaultPermissionPreset(Map<String, dynamic>? namespaceValue) {
    final raw = namespaceValue?['approval_mode'] ??
        namespaceValue?['defaultPreset'] ??
        (namespaceValue?['yolo'] == true ? 'yolo' : null);
    if (raw is! String) return null;
    final clean = raw.trim();
    return clean.isEmpty ? null : clean;
  }

  @override
  String get defaultPermissionPresetOptionKey =>
      dynamicOptionKey(SettingsDomain.permissions, 'approval_mode');

  @override
  String get defaultPresetOptionKey =>
      dynamicOptionKey(SettingsDomain.presetRegistry, 'active_profile');

  @override
  String readBusyEnterMode(Map<String, dynamic>? namespaceValue) {
    final raw = (namespaceValue?['busy_enter'] ??
            namespaceValue?['busyEnter'] ??
            'queue')
        .toString()
        .trim()
        .toLowerCase();
    return raw == 'steer' ? 'steer' : 'queue';
  }

  @override
  Map<String, dynamic> buildBusyEnterModePatch(String mode) => <String, dynamic>{
        'busy_enter': mode.trim().toLowerCase() == 'steer' ? 'steer' : 'queue',
      };

  @override
  int readChatFontSize(Map<String, dynamic>? namespaceValue) {
    final parsed = _parseRoundedInt(
      namespaceValue?['font_size'] ?? namespaceValue?['fontSize'],
    );
    return (parsed ?? 14).clamp(12, 20);
  }

  @override
  int readCodeFontSize(Map<String, dynamic>? namespaceValue) {
    final parsed = _parseRoundedInt(
      namespaceValue?['code_font_size'] ?? namespaceValue?['codeFontSize'],
    );
    return (parsed ?? 12).clamp(10, 16);
  }

  @override
  Map<String, dynamic> buildDefaultPermissionPresetPatch(String presetId) =>
      <String, dynamic>{'approval_mode': presetId.trim()};

  @override
  String? readSelectedDefaultPreset(Map<String, dynamic>? namespaceValue) {
    final raw = namespaceValue?['active_profile'] ??
        namespaceValue?['selectedDefault'];
    if (raw is! String) return null;
    final clean = raw.trim();
    return clean.isEmpty ? null : clean;
  }

  static int? _parseInt(Object? raw) {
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
}
