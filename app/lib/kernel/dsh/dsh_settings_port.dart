import '../agent_kernel_port.dart';
import '../kernel_models.dart';

/// DSH concrete implementation of [KernelSettingsPort].
///
/// Concentrates all DSH settings namespace identifiers (`agent-default-model`,
/// `agent-preset-registry`, `bash-sandbox`, `mcp-manager`, `ui-chat`,
/// `ui-conversation`, `ui-theme`, `ui-settings-account`, `session-log-deepseek`,
/// `llm-*`, `web-*`, etc.) inside `lib/kernel/dsh/`.
class DshSettingsPort implements KernelSettingsPort {
  const DshSettingsPort();

  static const DshSettingsPort instance = DshSettingsPort();

  static const String nsDefaultModel = 'agent-default-model';
  static const String nsPresetRegistry = 'agent-preset-registry';
  static const String nsPermissions = 'permission';
  static const String nsConversation = 'ui-conversation';
  static const String nsTheme = 'ui-theme';
  static const String nsChatDisplay = 'ui-chat';
  static const String nsLocale = 'locale';
  static const String nsAccountOptions = 'ui-settings-account';
  static const String nsSessionTelemetry = 'session-log-deepseek';
  static const String nsWebSearch = 'web';
  static const String nsMcpManager = 'mcp-manager';
  static const String nsSubagent = 'subagent';
  static const String nsSubagentModelSelection =
      'subagent-model-selection-settings';
  static const String nsAgentLoop = 'agent-loop';
  static const String nsShellSandbox = 'bash-sandbox';
  static const String nsMultiProvider = 'llm-pi-ai';
  static const String nsBuiltinOfficial = 'llm-deepseek';
  static const String nsBuiltinAccount = 'llm-deepseek-account';
  static const String nsBuiltinCommandCode = 'llm-commandcode';

  static const Map<SettingsDomain, String> _domainToNamespace = {
    SettingsDomain.defaultModel: nsDefaultModel,
    SettingsDomain.presetRegistry: nsPresetRegistry,
    SettingsDomain.permissions: nsPermissions,
    SettingsDomain.conversation: nsConversation,
    SettingsDomain.theme: nsTheme,
    SettingsDomain.chatDisplay: nsChatDisplay,
    SettingsDomain.locale: nsLocale,
    SettingsDomain.accountOptions: nsAccountOptions,
    SettingsDomain.sessionTelemetry: nsSessionTelemetry,
    SettingsDomain.webSearch: nsWebSearch,
    SettingsDomain.mcpManager: nsMcpManager,
    SettingsDomain.subagent: nsSubagent,
    SettingsDomain.subagentModelSelection: nsSubagentModelSelection,
    SettingsDomain.agentLoop: nsAgentLoop,
    SettingsDomain.shellSandbox: nsShellSandbox,
    SettingsDomain.multiProviderRegistry: nsMultiProvider,
    SettingsDomain.builtinOfficialProvider: nsBuiltinOfficial,
    SettingsDomain.builtinAccountProvider: nsBuiltinAccount,
    SettingsDomain.builtinCommandCodeProvider: nsBuiltinCommandCode,
  };

  static const Map<String, SettingsDomain> _namespaceToDomain = {
    nsDefaultModel: SettingsDomain.defaultModel,
    nsPresetRegistry: SettingsDomain.presetRegistry,
    nsPermissions: SettingsDomain.permissions,
    nsConversation: SettingsDomain.conversation,
    nsTheme: SettingsDomain.theme,
    nsChatDisplay: SettingsDomain.chatDisplay,
    nsLocale: SettingsDomain.locale,
    nsAccountOptions: SettingsDomain.accountOptions,
    nsSessionTelemetry: SettingsDomain.sessionTelemetry,
    nsWebSearch: SettingsDomain.webSearch,
    nsMcpManager: SettingsDomain.mcpManager,
    nsSubagent: SettingsDomain.subagent,
    nsSubagentModelSelection: SettingsDomain.subagentModelSelection,
    nsAgentLoop: SettingsDomain.agentLoop,
    nsShellSandbox: SettingsDomain.shellSandbox,
    nsMultiProvider: SettingsDomain.multiProviderRegistry,
    nsBuiltinOfficial: SettingsDomain.builtinOfficialProvider,
    nsBuiltinAccount: SettingsDomain.builtinAccountProvider,
    nsBuiltinCommandCode: SettingsDomain.builtinCommandCodeProvider,
  };

  static const List<String> _kConversationSectionNamespaces = [
    nsChatDisplay,
    nsConversation,
    nsTheme,
    nsLocale,
    nsAccountOptions,
  ];

  static const List<String> _kAgentRuntimeSectionNamespaces = [
    nsSubagent,
    nsSubagentModelSelection,
    nsAgentLoop,
    nsShellSandbox,
  ];

  @override
  String namespaceFor(SettingsDomain domain) => _domainToNamespace[domain]!;

  @override
  SettingsDomain? domainForNamespace(String namespaceId) =>
      _namespaceToDomain[namespaceId.trim()];

  @override
  String dynamicOptionKey(SettingsDomain domain, String fieldKey) =>
      '${namespaceFor(domain)}.$fieldKey';

  @override
  List<String> get conversationSectionNamespaces =>
      _kConversationSectionNamespaces;

  @override
  List<String> get agentRuntimeSectionNamespaces =>
      _kAgentRuntimeSectionNamespaces;

  @override
  bool isModelProviderNamespace(String namespaceId) =>
      namespaceId.startsWith('llm-');

  @override
  bool isWebExtensionNamespace(String namespaceId) =>
      namespaceId.startsWith('web-');

  @override
  bool requiresLiveDomainHydration(String namespaceId) {
    final ns = namespaceId.trim();
    return ns == nsMcpManager ||
        ns.startsWith('llm-') ||
        ns == nsDefaultModel ||
        ns == nsPresetRegistry ||
        ns == nsPermissions;
  }

  @override
  SettingsNamespaceCategory classifyNamespaceCategory(String namespaceId) {
    final ns = namespaceId.trim();
    if (ns.contains('model') || ns.startsWith('llm-')) {
      return SettingsNamespaceCategory.model;
    }
    if (ns.contains('sandbox') || ns.contains('bash')) {
      return SettingsNamespaceCategory.sandbox;
    }
    if (ns.contains('permission')) {
      return SettingsNamespaceCategory.permission;
    }
    if (ns.contains('subagent') || ns.contains('loop')) {
      return SettingsNamespaceCategory.subagent;
    }
    if (ns.contains('preset')) {
      return SettingsNamespaceCategory.preset;
    }
    if (ns.contains('web')) {
      return SettingsNamespaceCategory.web;
    }
    if (ns.contains('mcp')) {
      return SettingsNamespaceCategory.mcp;
    }
    if (ns.contains('theme') || ns.contains('locale')) {
      return SettingsNamespaceCategory.appearance;
    }
    if (ns.contains('chat') || ns.contains('conversation')) {
      return SettingsNamespaceCategory.chat;
    }
    return SettingsNamespaceCategory.general;
  }

  @override
  String formatMcpPluginDisabledHint() =>
      '在插件中心启用 mcp-manager 后即可在此添加 stdio / HTTP MCP 服务。';
}
