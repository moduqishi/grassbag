import 'package:flutter/foundation.dart';

/// Declares the capability matrix supported by the currently active Agent kernel.
///
/// The App uses this matrix to enable deep optimizations for full-featured
/// kernels while gracefully degrading when connecting to simpler or alternative
/// Agent runtimes.
@immutable
class KernelCapabilities {
  const KernelCapabilities({
    this.workspaceSearch = false,
    this.streamingFollow = false,
    this.turnQueueSteer = false,
    this.subagentStreams = false,
    this.dynamicModules = false,
    this.schemaSettings = false,
    this.localContainer = false,
    this.mcpServers = false,
    this.scheduledTasks = false,
    this.sessionGoals = false,
    this.encryptedCredentialVault = false,
    this.sduiExtensions = false,
    this.miniAppRpcTools = false,
    this.miniAppHotPreview = false,
    this.miniAppOfflineValidator = false,
    this.miniAppSkillAutoSeed = false,
    this.memoryManagement = false,
    this.skillsManagement = false,
    this.messagingGateway = false,
    this.runtimeProfiles = false,
    this.envSecretsManagement = false,
    this.gitReviewWorkbench = false,
    this.hostTerminal = false,
    this.voiceRealtime = false,
    this.botScreen = false,
    this.globalUsageInsights = false,
    this.passwordAuth = false,
    this.browserPkceAuth = false,
    this.portalCloudAuth = false,
    this.groupChats = false,
  });

  /// Minimal baseline capability profile for generic/unknown kernels.
  const KernelCapabilities.minimal()
      : workspaceSearch = false,
        streamingFollow = true,
        turnQueueSteer = false,
        subagentStreams = false,
        dynamicModules = false,
        schemaSettings = false,
        localContainer = false,
        mcpServers = false,
        scheduledTasks = false,
        sessionGoals = false,
        encryptedCredentialVault = false,
        sduiExtensions = false,
        miniAppRpcTools = false,
        miniAppHotPreview = false,
        miniAppOfflineValidator = false,
        miniAppSkillAutoSeed = false,
        memoryManagement = false,
        skillsManagement = false,
        messagingGateway = false,
        runtimeProfiles = false,
        envSecretsManagement = false,
        gitReviewWorkbench = false,
        hostTerminal = false,
        voiceRealtime = false,
        botScreen = false,
        globalUsageInsights = false,
        passwordAuth = false,
        browserPkceAuth = false,
        portalCloudAuth = false,
        groupChats = false;

  /// Full capability profile for kernels implementing the complete feature set.
  const KernelCapabilities.full()
      : workspaceSearch = true,
        streamingFollow = true,
        turnQueueSteer = true,
        subagentStreams = true,
        dynamicModules = true,
        schemaSettings = true,
        localContainer = true,
        mcpServers = true,
        scheduledTasks = true,
        sessionGoals = true,
        encryptedCredentialVault = true,
        sduiExtensions = true,
        miniAppRpcTools = true,
        miniAppHotPreview = true,
        miniAppOfflineValidator = true,
        miniAppSkillAutoSeed = true,
        memoryManagement = true,
        skillsManagement = true,
        messagingGateway = true,
        runtimeProfiles = true,
        envSecretsManagement = true,
        gitReviewWorkbench = true,
        hostTerminal = true,
        voiceRealtime = true,
        botScreen = true,
        globalUsageInsights = true,
        passwordAuth = true,
        browserPkceAuth = true,
        portalCloudAuth = true,
        groupChats = true;

  final bool workspaceSearch;
  final bool streamingFollow;
  final bool turnQueueSteer;
  final bool subagentStreams;
  final bool dynamicModules;
  final bool schemaSettings;
  final bool localContainer;
  final bool mcpServers;
  final bool scheduledTasks;
  final bool sessionGoals;
  final bool encryptedCredentialVault;
  final bool sduiExtensions;

  /// Whether the kernel supports live bidirectional device Mini-App RPC tools (`miniapp:v2/v3`).
  final bool miniAppRpcTools;

  /// Whether the kernel supports transient hot-reload preview push without persisting and runtime telemetry feedback.
  final bool miniAppHotPreview;

  /// Whether the kernel provides a built-in offline static validator for Mini-App bundles.
  final bool miniAppOfflineValidator;

  /// Whether the kernel automatically seeds `grassbag-miniapp-builder` and dynamic Mini-App skills.
  final bool miniAppSkillAutoSeed;

  /// Whether the kernel exposes structured persistent memory management.
  final bool memoryManagement;

  /// Whether the kernel exposes interactive skill registry / editor management.
  final bool skillsManagement;

  /// Whether the kernel exposes a multi-channel messaging gateway control plane.
  final bool messagingGateway;

  /// Whether the kernel supports switching isolated runtime profiles.
  final bool runtimeProfiles;

  /// Whether the kernel supports generic `.env` / environment secrets management.
  final bool envSecretsManagement;

  /// Whether the kernel exposes a dedicated Git review workbench surface.
  final bool gitReviewWorkbench;

  /// Whether the kernel exposes a dedicated remote host terminal panel.
  final bool hostTerminal;

  /// Whether the kernel supports real-time duplex voice streaming.
  final bool voiceRealtime;

  /// Whether the kernel exposes a live remote bot/display screen stream.
  final bool botScreen;

  /// Whether the kernel exposes global cross-session usage and cost insights.
  final bool globalUsageInsights;

  /// Whether the kernel supports username/password authentication.
  final bool passwordAuth;

  /// Whether the kernel supports native/browser PKCE OAuth sign-in.
  final bool browserPkceAuth;

  /// Whether the kernel supports cloud portal authentication/pairing.
  final bool portalCloudAuth;

  /// Whether the kernel supports multi-participant group chat sessions.
  final bool groupChats;

  KernelCapabilities copyWith({
    bool? workspaceSearch,
    bool? streamingFollow,
    bool? turnQueueSteer,
    bool? subagentStreams,
    bool? dynamicModules,
    bool? schemaSettings,
    bool? localContainer,
    bool? mcpServers,
    bool? scheduledTasks,
    bool? sessionGoals,
    bool? encryptedCredentialVault,
    bool? sduiExtensions,
    bool? miniAppRpcTools,
    bool? miniAppHotPreview,
    bool? miniAppOfflineValidator,
    bool? miniAppSkillAutoSeed,
    bool? memoryManagement,
    bool? skillsManagement,
    bool? messagingGateway,
    bool? runtimeProfiles,
    bool? envSecretsManagement,
    bool? gitReviewWorkbench,
    bool? hostTerminal,
    bool? voiceRealtime,
    bool? botScreen,
    bool? globalUsageInsights,
    bool? passwordAuth,
    bool? browserPkceAuth,
    bool? portalCloudAuth,
    bool? groupChats,
  }) {
    return KernelCapabilities(
      workspaceSearch: workspaceSearch ?? this.workspaceSearch,
      streamingFollow: streamingFollow ?? this.streamingFollow,
      turnQueueSteer: turnQueueSteer ?? this.turnQueueSteer,
      subagentStreams: subagentStreams ?? this.subagentStreams,
      dynamicModules: dynamicModules ?? this.dynamicModules,
      schemaSettings: schemaSettings ?? this.schemaSettings,
      localContainer: localContainer ?? this.localContainer,
      mcpServers: mcpServers ?? this.mcpServers,
      scheduledTasks: scheduledTasks ?? this.scheduledTasks,
      sessionGoals: sessionGoals ?? this.sessionGoals,
      encryptedCredentialVault:
          encryptedCredentialVault ?? this.encryptedCredentialVault,
      sduiExtensions: sduiExtensions ?? this.sduiExtensions,
      miniAppRpcTools: miniAppRpcTools ?? this.miniAppRpcTools,
      miniAppHotPreview: miniAppHotPreview ?? this.miniAppHotPreview,
      miniAppOfflineValidator:
          miniAppOfflineValidator ?? this.miniAppOfflineValidator,
      miniAppSkillAutoSeed: miniAppSkillAutoSeed ?? this.miniAppSkillAutoSeed,
      memoryManagement: memoryManagement ?? this.memoryManagement,
      skillsManagement: skillsManagement ?? this.skillsManagement,
      messagingGateway: messagingGateway ?? this.messagingGateway,
      runtimeProfiles: runtimeProfiles ?? this.runtimeProfiles,
      envSecretsManagement: envSecretsManagement ?? this.envSecretsManagement,
      gitReviewWorkbench: gitReviewWorkbench ?? this.gitReviewWorkbench,
      hostTerminal: hostTerminal ?? this.hostTerminal,
      voiceRealtime: voiceRealtime ?? this.voiceRealtime,
      botScreen: botScreen ?? this.botScreen,
      globalUsageInsights: globalUsageInsights ?? this.globalUsageInsights,
      passwordAuth: passwordAuth ?? this.passwordAuth,
      browserPkceAuth: browserPkceAuth ?? this.browserPkceAuth,
      portalCloudAuth: portalCloudAuth ?? this.portalCloudAuth,
      groupChats: groupChats ?? this.groupChats,
    );
  }

  Map<String, bool> toMap() => {
        'workspaceSearch': workspaceSearch,
        'streamingFollow': streamingFollow,
        'turnQueueSteer': turnQueueSteer,
        'subagentStreams': subagentStreams,
        'dynamicModules': dynamicModules,
        'schemaSettings': schemaSettings,
        'localContainer': localContainer,
        'mcpServers': mcpServers,
        'scheduledTasks': scheduledTasks,
        'sessionGoals': sessionGoals,
        'encryptedCredentialVault': encryptedCredentialVault,
        'sduiExtensions': sduiExtensions,
        'miniAppRpcTools': miniAppRpcTools,
        'miniAppHotPreview': miniAppHotPreview,
        'miniAppOfflineValidator': miniAppOfflineValidator,
        'miniAppSkillAutoSeed': miniAppSkillAutoSeed,
        'memoryManagement': memoryManagement,
        'skillsManagement': skillsManagement,
        'messagingGateway': messagingGateway,
        'runtimeProfiles': runtimeProfiles,
        'envSecretsManagement': envSecretsManagement,
        'gitReviewWorkbench': gitReviewWorkbench,
        'hostTerminal': hostTerminal,
        'voiceRealtime': voiceRealtime,
        'botScreen': botScreen,
        'globalUsageInsights': globalUsageInsights,
        'passwordAuth': passwordAuth,
        'browserPkceAuth': browserPkceAuth,
        'portalCloudAuth': portalCloudAuth,
        'groupChats': groupChats,
      };

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is KernelCapabilities &&
          runtimeType == other.runtimeType &&
          workspaceSearch == other.workspaceSearch &&
          streamingFollow == other.streamingFollow &&
          turnQueueSteer == other.turnQueueSteer &&
          subagentStreams == other.subagentStreams &&
          dynamicModules == other.dynamicModules &&
          schemaSettings == other.schemaSettings &&
          localContainer == other.localContainer &&
          mcpServers == other.mcpServers &&
          scheduledTasks == other.scheduledTasks &&
          sessionGoals == other.sessionGoals &&
          encryptedCredentialVault == other.encryptedCredentialVault &&
          sduiExtensions == other.sduiExtensions &&
          miniAppRpcTools == other.miniAppRpcTools &&
          miniAppHotPreview == other.miniAppHotPreview &&
          miniAppOfflineValidator == other.miniAppOfflineValidator &&
          miniAppSkillAutoSeed == other.miniAppSkillAutoSeed &&
          memoryManagement == other.memoryManagement &&
          skillsManagement == other.skillsManagement &&
          messagingGateway == other.messagingGateway &&
          runtimeProfiles == other.runtimeProfiles &&
          envSecretsManagement == other.envSecretsManagement &&
          gitReviewWorkbench == other.gitReviewWorkbench &&
          hostTerminal == other.hostTerminal &&
          voiceRealtime == other.voiceRealtime &&
          botScreen == other.botScreen &&
          globalUsageInsights == other.globalUsageInsights &&
          passwordAuth == other.passwordAuth &&
          browserPkceAuth == other.browserPkceAuth &&
          portalCloudAuth == other.portalCloudAuth &&
          groupChats == other.groupChats;

  @override
  int get hashCode => Object.hashAll([
        workspaceSearch,
        streamingFollow,
        turnQueueSteer,
        subagentStreams,
        dynamicModules,
        schemaSettings,
        localContainer,
        mcpServers,
        scheduledTasks,
        sessionGoals,
        encryptedCredentialVault,
        sduiExtensions,
        miniAppRpcTools,
        miniAppHotPreview,
        miniAppOfflineValidator,
        miniAppSkillAutoSeed,
        memoryManagement,
        skillsManagement,
        messagingGateway,
        runtimeProfiles,
        envSecretsManagement,
        gitReviewWorkbench,
        hostTerminal,
        voiceRealtime,
        botScreen,
        globalUsageInsights,
        passwordAuth,
        browserPkceAuth,
        portalCloudAuth,
        groupChats,
      ]);
}

/// Static identity & operational metadata for an Agent kernel runtime.
@immutable
class KernelRuntimeDescriptor {
  const KernelRuntimeDescriptor({
    required this.kernelId,
    required this.displayName,
    required this.configPathHint,
    required this.installGuide,
    this.shortName = '',
    this.versionSpec = '',
    this.defaultCoreVersion = '',
    this.defaultPort = 3080,
    this.supportsLocalContainer = false,
    this.bridgePackageName = '',
    this.lanTokenPathHint = '',
    this.presetPatchYamlPlaceholder = '',
    this.accountDisplayName = '',
    this.accountBadgeLabel = '',
    this.desktopAppDisplayName = '',
    this.cliBinaryName = '',
    this.desktopProfilePathHint = '',
  });

  final String kernelId;
  final String displayName;
  final String shortName;
  final String versionSpec;
  final String defaultCoreVersion;
  final String configPathHint;
  final String installGuide;
  final int defaultPort;
  final bool supportsLocalContainer;
  final String bridgePackageName;
  final String lanTokenPathHint;
  final String presetPatchYamlPlaceholder;
  final String accountDisplayName;
  final String accountBadgeLabel;
  final String desktopAppDisplayName;
  final String cliBinaryName;
  final String desktopProfilePathHint;

  String get effectiveShortName =>
      shortName.trim().isNotEmpty ? shortName.trim() : displayName;

  /// User-facing account/brand label used in sign-in actions
  /// (falls back to [effectiveShortName] when omitted).
  String get effectiveAccountDisplayName =>
      accountDisplayName.trim().isNotEmpty
          ? accountDisplayName.trim()
          : effectiveShortName;

  /// Compact 1-2 character avatar monogram for account identity badges.
  String get effectiveAccountBadgeLabel {
    final explicit = accountBadgeLabel.trim();
    if (explicit.isNotEmpty) return explicit;
    final clean = effectiveAccountDisplayName
        .replaceAll(RegExp(r'[^A-Za-z0-9\u4e00-\u9fff]'), '')
        .trim();
    if (clean.isEmpty) return 'AG';
    if (clean.length == 1) return clean.toUpperCase();
    return clean.substring(0, 2).toUpperCase();
  }

  /// Localized account section heading (e.g. `AgentCore 账号`).
  String get accountSectionTitle => '$effectiveAccountDisplayName 账号';

  /// Localized action button label prompting the user to re-authenticate.
  String get signInActionLabel => '重新登录 $effectiveAccountDisplayName';

  /// Desktop application product display name (falls back to [displayName]).
  String get effectiveDesktopAppDisplayName {
    final explicit = desktopAppDisplayName.trim();
    if (explicit.isNotEmpty) return explicit;
    final full = displayName.trim();
    return full.isNotEmpty ? full : effectiveShortName;
  }

  /// macOS desktop app bundle filename (e.g. `AgentCore.app`).
  String get desktopBundleName => '$effectiveDesktopAppDisplayName.app';

  /// Desktop core label shown in host & runtime panels (e.g. `AgentCore Desktop`).
  String get desktopCoreLabel => '$effectiveShortName Desktop';

  /// CLI executable binary name (falls back to [kernelId]).
  String get effectiveCliBinaryName {
    final explicit = cliBinaryName.trim();
    if (explicit.isNotEmpty) return explicit;
    final id = kernelId.trim();
    return id.isNotEmpty ? id : 'agent';
  }

  /// CLI web server launch command prefix (e.g. `agent web`).
  String get cliWebCommand => '$effectiveCliBinaryName web';

  /// Display path hint for the desktop core profile directory.
  String get effectiveDesktopProfilePathHint {
    final explicit = desktopProfilePathHint.trim();
    if (explicit.isNotEmpty) return explicit;
    final dir = configDirHint;
    if (dir.isNotEmpty) return '$dir/profiles/desktop';
    return configPathHint.trim();
  }

  /// Basename of the kernel config directory (e.g. `.agent-core`).
  String get configDirName {
    final dir = configDirHint.trim();
    if (dir.isNotEmpty) {
      final normalized =
          dir.endsWith('/') ? dir.substring(0, dir.length - 1) : dir;
      final slash = normalized.lastIndexOf('/');
      final base = slash >= 0 ? normalized.substring(slash + 1) : normalized;
      if (base.isNotEmpty && base != '~') return base;
    }
    return '.$effectiveCliBinaryName';
  }

  /// Container-side config directory path (e.g. `/root/.agent-core`).
  String get containerConfigDirPath => '/root/$configDirName';

  /// Canonical registry package name (or [effectiveShortName] fallback).
  String get corePackageName {
    final pkg = effectivePackageName;
    return pkg.isNotEmpty ? pkg : effectiveShortName;
  }

  /// Localized core settings group heading (e.g. `AgentCore 核心设置`).
  String get coreSettingsGroupTitle => '$effectiveShortName 核心设置';

  /// Localized capabilities & extensions group heading (e.g. `AgentCore 能力与扩展`).
  String get capabilitiesGroupTitle => '$effectiveShortName 能力与扩展';

  /// Localized raw namespaces section heading (e.g. `全部 AgentCore 原始配置`).
  String get rawSettingsSectionTitle => '全部 $effectiveShortName 原始配置';

  /// Returns true when a settings manifest [group] represents core kernel settings.
  bool isCoreSettingsManifestGroup(String group) {
    final g = group.trim().toLowerCase();
    if (g.isEmpty) return false;
    final id = kernelId.trim().toLowerCase();
    return g == 'core' || (id.isNotEmpty && g == id);
  }

  /// Example remote host address placeholder derived from kernel defaults.
  String formatHostAddressPlaceholder() =>
      'http://192.168.x.x:$defaultPort 或 https://$effectiveCliBinaryName.example.com';

  /// Localized local host mode label (e.g. `本机 AgentCore`).
  String formatLocalHostTitle() => '本机 $effectiveShortName';

  /// Localized optional bridge helper installation sheet title.
  String formatOptionalHelperTitle() {
    final bridge = bridgePackageName.trim();
    return bridge.isNotEmpty ? '可选：安装连接助手 ($bridge)' : '可选：安装连接助手';
  }

  /// Localized warning toast when a desktop bridge plugin lacks Web UI support.
  String formatUpgradeBridgePluginToast() {
    final bridge = bridgePackageName.trim();
    return bridge.isNotEmpty
        ? '该桌面端桥接插件暂未挂载官方 Web 界面，请升级电脑端 $bridge 插件'
        : '该桌面端桥接插件暂未挂载官方 Web 界面，请升级电脑端桥接插件';
  }

  /// Resolved fallback core version string when native/host metadata omits one.
  ///
  /// Prefers explicit [defaultCoreVersion] and falls back to an `@<version>`
  /// suffix in [versionSpec] when present.
  String get effectiveDefaultCoreVersion {
    final explicit = defaultCoreVersion.trim();
    if (explicit.isNotEmpty) return explicit;
    final spec = versionSpec.trim();
    if (spec.isEmpty) return '';
    final pkg = effectivePackageName;
    if (spec.length > pkg.length + 1 && spec.startsWith('$pkg@')) {
      return spec.substring(pkg.length + 1).trim();
    }
    return '';
  }

  /// Formats the planned bootstrap core target label for this kernel
  /// (e.g. `AgentCore` or `AgentCore v1.0.0`).
  String formatBootstrapCoreLabel([String? bootstrapVersion]) {
    final ver = (bootstrapVersion ?? '').trim();
    final label = effectiveShortName;
    return ver.isEmpty ? label : '$label v$ver';
  }

  /// Localized unsupported-platform error when requesting macOS CLI core install.
  String formatMacCliInstallUnsupportedMessage() =>
      '仅 macOS 客户端支持本机一键安装 $effectiveShortName 命令行核心';

  /// Localized waiting-for-user status text for an interactive turn pause.
  String formatWaitingInteractionLabel(InteractionKind kind) => switch (kind) {
        InteractionKind.toolApproval => '等待你授权执行操作…',
        InteractionKind.userQuestions => '助手正在等待你回答问题…',
        InteractionKind.runtimeModuleApproval => '等待确认动态扩展运行…',
        InteractionKind.unknown => '等待你确认操作…',
      };

  /// Directory prefix derived from [configPathHint] (e.g. `~/.agent-runtime`).
  String get configDirHint {
    final trimmed = configPathHint.trim();
    if (trimmed.isEmpty) return '';
    final normalized = trimmed.replaceAll('\\', '/');
    final lastSlash = normalized.lastIndexOf('/');
    if (lastSlash <= 0) return normalized;
    return normalized.substring(0, lastSlash);
  }

  /// Display path hint for locating a desktop LAN pairing token file.
  String get effectiveLanTokenPathHint {
    final explicit = lanTokenPathHint.trim();
    if (explicit.isNotEmpty) return explicit;
    return configPathHint.trim();
  }

  /// Example YAML patch placeholder shown in the advanced preset editor.
  String get effectivePresetPatchYamlPlaceholder {
    final explicit = presetPatchYamlPlaceholder.trim();
    if (explicit.isNotEmpty) return explicit;
    return '- insert:\n    - id: preset-my-agent\n      ...';
  }

  /// Returns true when [pluginId] identifies this kernel's companion bridge plugin.
  bool isBridgePlugin(String pluginId) {
    final id = pluginId.trim().toLowerCase();
    final bridge = bridgePackageName.trim().toLowerCase();
    if (id.isEmpty || bridge.isEmpty) return false;
    return id == bridge || id.endsWith('/$bridge');
  }

  /// Strips a leading `<kernelId>-` prefix from a normalized module token when present.
  String stripKernelPackagePrefix(String rawModuleName) {
    final id = kernelId.trim().toLowerCase();
    if (id.isEmpty) return rawModuleName;
    final prefix = '$id-';
    return rawModuleName.toLowerCase().startsWith(prefix)
        ? rawModuleName.substring(prefix.length)
        : rawModuleName;
  }

  /// Canonical registry package name extracted from [versionSpec], stripping
  /// any trailing `@<version>` tag while preserving scoped `@scope/name` specs.
  String get effectivePackageName {
    final spec = versionSpec.trim();
    if (spec.isEmpty) return '';
    if (spec.startsWith('@')) {
      final slashIdx = spec.indexOf('/');
      if (slashIdx < 0) return spec;
      final atAfterScope = spec.indexOf('@', slashIdx + 1);
      return atAfterScope > 0 ? spec.substring(0, atAfterScope).trim() : spec;
    }
    final atIdx = spec.indexOf('@');
    return atIdx > 0 ? spec.substring(0, atIdx).trim() : spec;
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is KernelRuntimeDescriptor &&
          runtimeType == other.runtimeType &&
          kernelId == other.kernelId &&
          displayName == other.displayName &&
          shortName == other.shortName &&
          versionSpec == other.versionSpec &&
          defaultCoreVersion == other.defaultCoreVersion &&
          configPathHint == other.configPathHint &&
          installGuide == other.installGuide &&
          defaultPort == other.defaultPort &&
          supportsLocalContainer == other.supportsLocalContainer &&
          bridgePackageName == other.bridgePackageName &&
          lanTokenPathHint == other.lanTokenPathHint &&
          presetPatchYamlPlaceholder == other.presetPatchYamlPlaceholder &&
          accountDisplayName == other.accountDisplayName &&
          accountBadgeLabel == other.accountBadgeLabel &&
          desktopAppDisplayName == other.desktopAppDisplayName &&
          cliBinaryName == other.cliBinaryName &&
          desktopProfilePathHint == other.desktopProfilePathHint;

  @override
  int get hashCode => Object.hash(
        kernelId,
        displayName,
        shortName,
        versionSpec,
        defaultCoreVersion,
        configPathHint,
        installGuide,
        defaultPort,
        supportsLocalContainer,
        bridgePackageName,
        lanTokenPathHint,
        presetPatchYamlPlaceholder,
        accountDisplayName,
        accountBadgeLabel,
        desktopAppDisplayName,
        cliBinaryName,
        desktopProfilePathHint,
      );
}

/// User-facing guidance for authenticating with a remote kernel host.
@immutable
class KernelAuthGuidance {
  const KernelAuthGuidance({
    required this.title,
    required this.summary,
    this.steps = const [],
    this.manualHint = '',
  });

  final String title;
  final String summary;
  final List<String> steps;
  final String manualHint;
}

/// Kernel-agnostic classification of interactive approval/prompt requests.
enum InteractionKind {
  toolApproval,
  userQuestions,
  runtimeModuleApproval,
  unknown,
}

/// Kernel-agnostic model for runtime dynamic module execution approval prompts.
@immutable
class RuntimeModuleApproval {
  const RuntimeModuleApproval({
    required this.interactionId,
    required this.moduleName,
    required this.summary,
    this.codePreview = '',
    this.sessionId,
    this.subagentLabel,
  });

  final String interactionId;
  final String moduleName;
  final String summary;
  final String codePreview;
  final String? sessionId;
  final String? subagentLabel;

  RuntimeModuleApproval copyWith({
    String? moduleName,
    String? summary,
    String? codePreview,
    String? sessionId,
    String? subagentLabel,
  }) {
    return RuntimeModuleApproval(
      interactionId: interactionId,
      moduleName: moduleName ?? this.moduleName,
      summary: summary ?? this.summary,
      codePreview: codePreview ?? this.codePreview,
      sessionId: sessionId ?? this.sessionId,
      subagentLabel: subagentLabel ?? this.subagentLabel,
    );
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is RuntimeModuleApproval &&
          runtimeType == other.runtimeType &&
          interactionId == other.interactionId &&
          moduleName == other.moduleName &&
          summary == other.summary &&
          codePreview == other.codePreview &&
          sessionId == other.sessionId &&
          subagentLabel == other.subagentLabel;

  @override
  int get hashCode => Object.hash(
        interactionId,
        moduleName,
        summary,
        codePreview,
        sessionId,
        subagentLabel,
      );
}

/// Dynamic option injected from live kernel APIs into a structured settings form.
@immutable
class SchemaDynamicOption {
  const SchemaDynamicOption({
    required this.value,
    required this.label,
    this.description = '',
  });

  final String value;
  final String label;
  final String description;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is SchemaDynamicOption &&
          runtimeType == other.runtimeType &&
          value == other.value &&
          label == other.label &&
          description == other.description;

  @override
  int get hashCode => Object.hash(value, label, description);
}

/// Kernel-agnostic field type in the dynamic form intermediate representation.
enum FormFieldKind {
  object,
  dict,
  array,
  oneOf,
  constant,
  boolean,
  integer,
  number,
  string,
  any,
}

/// Semantic input role for text-like form fields.
enum FormFieldRole {
  standard,
  secret,
  credentialRef,
  textarea,
}

/// Kernel-agnostic recursive intermediate representation (IR) for dynamic forms.
///
/// Kernel adapters translate their native wire schema graphs into [FormFieldSpec]
/// so UI form renderers never parse kernel-specific schema formats directly.
@immutable
class FormFieldSpec {
  const FormFieldSpec({
    this.key = '',
    required this.kind,
    this.title = '',
    this.description,
    this.defaultValue,
    this.hasDefault = false,
    this.constValue,
    this.required = false,
    this.hidden = false,
    this.readOnly = false,
    this.nullable = false,
    this.allowCustom = false,
    this.isSecret = false,
    this.format,
    this.role = FormFieldRole.standard,
    this.enumValues = const [],
    this.optionLabels = const {},
    this.altConsts = const [],
    this.minimum,
    this.maximum,
    this.step,
    this.properties = const [],
    this.itemSpec,
    this.valueSpec,
    this.variants = const [],
    this.extraAttributes = const {},
  });

  final String key;
  final FormFieldKind kind;
  final String title;
  final String? description;
  final Object? defaultValue;
  final bool hasDefault;
  final Object? constValue;
  final bool required;
  final bool hidden;
  final bool readOnly;
  final bool nullable;
  final bool allowCustom;
  final bool isSecret;
  final String? format;
  final FormFieldRole role;
  final List<Object?> enumValues;
  final Map<String, String> optionLabels;
  final List<Object?> altConsts;
  final num? minimum;
  final num? maximum;
  final double? step;
  final List<FormFieldSpec> properties;
  final FormFieldSpec? itemSpec;
  final FormFieldSpec? valueSpec;
  final List<FormFieldSpec> variants;
  final Map<String, dynamic> extraAttributes;

  String get effectiveTitle => title.isNotEmpty ? title : key;

  bool get hasStructuredProperties =>
      properties.isNotEmpty || (kind == FormFieldKind.oneOf && variants.isNotEmpty);

  bool get isNumeric =>
      kind == FormFieldKind.integer || kind == FormFieldKind.number;

  bool get isPasswordFormat => format == 'password';

  FormFieldSpec? propertyByKey(String name) {
    for (final prop in properties) {
      if (prop.key == name) return prop;
    }
    return null;
  }

  String labelForOption(Object? rawOption) {
    final s = '$rawOption';
    return optionLabels[s] ?? s;
  }

  /// Generates a schema-compliant default value directly from this IR node.
  dynamic buildDefaultValue() {
    if (hasDefault && defaultValue != null) {
      return _deepCopyFormValue(defaultValue);
    }
    switch (kind) {
      case FormFieldKind.boolean:
        return false;
      case FormFieldKind.integer:
      case FormFieldKind.number:
        return minimum ?? 0;
      case FormFieldKind.array:
        return <dynamic>[];
      case FormFieldKind.dict:
        return <String, dynamic>{};
      case FormFieldKind.constant:
        return constValue;
      case FormFieldKind.oneOf:
        if (variants.isNotEmpty) {
          return variants.first.buildDefaultValue();
        }
        return <String, dynamic>{};
      case FormFieldKind.object:
        final out = <String, dynamic>{};
        for (final child in properties) {
          if (child.kind == FormFieldKind.constant) {
            out[child.key] = child.constValue;
          } else if (child.hasDefault && child.defaultValue != null) {
            out[child.key] = _deepCopyFormValue(child.defaultValue);
          } else if (child.required) {
            out[child.key] = child.buildDefaultValue();
          }
        }
        return out;
      case FormFieldKind.string:
      case FormFieldKind.any:
        if (enumValues.isNotEmpty) return enumValues.first;
        return '';
    }
  }

  /// Projects this IR node into a standard JSON-Schema-like map without any
  /// kernel-specific wire protocol envelope.
  Map<String, dynamic> toNormalizedSchemaMap() {
    final out = <String, dynamic>{
      ...extraAttributes,
      'type': _kindWireName(kind),
    };
    if (title.isNotEmpty) out['title'] = title;
    if (description != null && description!.isNotEmpty) {
      out['description'] = description;
    }
    if (hasDefault) out['default'] = _deepCopyFormValue(defaultValue);
    if (required) out['required'] = true;
    if (hidden) out['hidden'] = true;
    if (readOnly) out['readOnly'] = true;
    if (nullable) out['nullable'] = true;
    if (allowCustom) out['allowCustom'] = true;
    if (format != null && format!.isNotEmpty) out['format'] = format;
    if (role != FormFieldRole.standard) {
      out['secret'] = role == FormFieldRole.secret || isSecret;
      out['role'] = _roleWireName(role);
    } else if (isSecret) {
      out['secret'] = true;
    }
    if (kind == FormFieldKind.constant) {
      out['constValue'] = constValue;
    }
    if (enumValues.isNotEmpty) {
      out['enum'] = List<dynamic>.from(enumValues);
    }
    if (altConsts.isNotEmpty) {
      out['altConsts'] = List<dynamic>.from(altConsts);
    }
    if (minimum != null) out['minimum'] = minimum;
    if (maximum != null) out['maximum'] = maximum;
    if (step != null) out['step'] = step;
    if (kind == FormFieldKind.object) {
      out['properties'] = <String, dynamic>{
        for (final prop in properties) prop.key: prop.toNormalizedSchemaMap(),
      };
    } else if (kind == FormFieldKind.array) {
      out['items'] = (itemSpec ?? const FormFieldSpec(kind: FormFieldKind.string))
          .toNormalizedSchemaMap();
    } else if (kind == FormFieldKind.dict) {
      out['additionalProperties'] =
          (valueSpec ?? const FormFieldSpec(kind: FormFieldKind.any))
              .toNormalizedSchemaMap();
    } else if (kind == FormFieldKind.oneOf) {
      out['variants'] = [
        for (final v in variants) v.toNormalizedSchemaMap(),
      ];
    }
    return out;
  }

  /// Partitions top-level object properties into grouped visual sections:
  /// loose root fields first (if any), followed by each nested object section.
  List<FormSectionSpec> toSections() {
    if (kind != FormFieldKind.object) return const [];
    final sections = <FormSectionSpec>[];
    final looseFields = <FormFieldSpec>[];

    for (final prop in properties) {
      if (prop.hidden) continue;
      if (prop.kind == FormFieldKind.object && prop.properties.isNotEmpty) {
        final visibleChildren = [
          for (final child in prop.properties)
            if (!child.hidden) child,
        ];
        if (visibleChildren.isNotEmpty) {
          sections.add(
            FormSectionSpec(
              id: prop.key,
              title: prop.effectiveTitle,
              description: prop.description,
              pathPrefix: [prop.key],
              fields: visibleChildren,
            ),
          );
        }
      } else {
        looseFields.add(prop);
      }
    }

    if (looseFields.isNotEmpty) {
      sections.insert(
        0,
        FormSectionSpec(
          id: '__root__',
          fields: looseFields,
        ),
      );
    }
    return sections;
  }

  static String _kindWireName(FormFieldKind kind) => switch (kind) {
        FormFieldKind.object => 'object',
        FormFieldKind.dict => 'dict',
        FormFieldKind.array => 'array',
        FormFieldKind.oneOf => 'oneOf',
        FormFieldKind.constant => 'const',
        FormFieldKind.boolean => 'boolean',
        FormFieldKind.integer => 'integer',
        FormFieldKind.number => 'number',
        FormFieldKind.string => 'string',
        FormFieldKind.any => 'any',
      };

  static String _roleWireName(FormFieldRole role) => switch (role) {
        FormFieldRole.standard => 'standard',
        FormFieldRole.secret => 'secret',
        FormFieldRole.credentialRef => 'credential-ref',
        FormFieldRole.textarea => 'textarea',
      };
}

/// Visual grouping of normalized [FormFieldSpec] fields for a form page/sheet.
@immutable
class FormSectionSpec {
  const FormSectionSpec({
    required this.id,
    required this.fields,
    this.title,
    this.description,
    this.pathPrefix = const [],
  });

  final String id;
  final String? title;
  final String? description;
  final List<String> pathPrefix;
  final List<FormFieldSpec> fields;
}

/// Minimal settings patch operation type produced by diffing form snapshots.
enum FormMutationOpKind {
  set,
  unset,
}

/// Kernel-agnostic settings mutation operation (`set` or `unset` at [path]).
@immutable
class FormMutationOp {
  const FormMutationOp({
    required this.kind,
    required this.path,
    this.value,
  });

  final FormMutationOpKind kind;
  final List<String> path;
  final dynamic value;

  Map<String, dynamic> toWireMap() => switch (kind) {
        FormMutationOpKind.set => {
            'op': 'set',
            'path': List<String>.from(path),
            'value': _deepCopyFormValue(value),
          },
        FormMutationOpKind.unset => {
            'op': 'unset',
            'path': List<String>.from(path),
          },
      };
}

/// Storage category for a normalized model provider profile.
enum ProviderStorageKind {
  builtinOfficial,
  multiProviderRegistry,
  accountManaged,
  pluginManaged,
  customNamespace,
}

/// Kernel-agnostic model definition belonging to a [ProviderProfile].
@immutable
class ProviderModelProfile {
  const ProviderModelProfile({
    required this.id,
    this.displayName = '',
    this.contextWindow,
    this.maxTokens,
    this.reasoningEnabled = false,
    this.reasoningEfforts = const {},
    this.supportsImage = false,
    this.extra = const {},
  });

  final String id;
  final String displayName;
  final int? contextWindow;
  final int? maxTokens;
  final bool reasoningEnabled;

  /// Canonical effort tier -> upstream wire token (`null` disables effort for `off`).
  final Map<String, String?> reasoningEfforts;
  final bool supportsImage;

  /// Preserved upstream fields not modeled explicitly, ensuring lossless round-trip.
  final Map<String, dynamic> extra;

  String get effectiveDisplayName =>
      displayName.trim().isNotEmpty ? displayName.trim() : id;

  ProviderModelProfile copyWith({
    String? id,
    String? displayName,
    int? contextWindow,
    bool clearContextWindow = false,
    int? maxTokens,
    bool clearMaxTokens = false,
    bool? reasoningEnabled,
    Map<String, String?>? reasoningEfforts,
    bool? supportsImage,
    Map<String, dynamic>? extra,
  }) {
    return ProviderModelProfile(
      id: id ?? this.id,
      displayName: displayName ?? this.displayName,
      contextWindow:
          clearContextWindow ? null : (contextWindow ?? this.contextWindow),
      maxTokens: clearMaxTokens ? null : (maxTokens ?? this.maxTokens),
      reasoningEnabled: reasoningEnabled ?? this.reasoningEnabled,
      reasoningEfforts: reasoningEfforts ?? this.reasoningEfforts,
      supportsImage: supportsImage ?? this.supportsImage,
      extra: extra ?? this.extra,
    );
  }
}

/// Kernel-agnostic model provider configuration profile.
///
/// Isolates UI and general state from kernel-specific namespace names,
/// nested provider maps, and model override conventions.
@immutable
class ProviderProfile {
  const ProviderProfile({
    required this.id,
    required this.displayName,
    required this.storageNamespace,
    this.storageKind = ProviderStorageKind.multiProviderRegistry,
    this.apiProtocol = '',
    this.baseUrl = '',
    this.credentialEnvRef = '',
    this.configured = false,
    this.maskedCredential = '',
    this.modelsCount = 0,
    this.models = const [],
    this.perModelOverrides = const {},
    this.isBuiltin = false,
    this.isPluginManaged = false,
    this.isAccountManaged = false,
    this.description = '',
    this.extra = const {},
  });

  final String id;
  final String displayName;
  final String storageNamespace;
  final ProviderStorageKind storageKind;
  final String apiProtocol;
  final String baseUrl;
  final String credentialEnvRef;
  final bool configured;
  final String maskedCredential;
  final int modelsCount;
  final List<ProviderModelProfile> models;
  final Map<String, ProviderModelProfile> perModelOverrides;
  final bool isBuiltin;
  final bool isPluginManaged;
  final bool isAccountManaged;
  final String description;
  final Map<String, dynamic> extra;

  ProviderProfile copyWith({
    String? displayName,
    String? storageNamespace,
    ProviderStorageKind? storageKind,
    String? apiProtocol,
    String? baseUrl,
    String? credentialEnvRef,
    bool? configured,
    String? maskedCredential,
    int? modelsCount,
    List<ProviderModelProfile>? models,
    Map<String, ProviderModelProfile>? perModelOverrides,
    bool? isBuiltin,
    bool? isPluginManaged,
    bool? isAccountManaged,
    String? description,
    Map<String, dynamic>? extra,
  }) {
    return ProviderProfile(
      id: id,
      displayName: displayName ?? this.displayName,
      storageNamespace: storageNamespace ?? this.storageNamespace,
      storageKind: storageKind ?? this.storageKind,
      apiProtocol: apiProtocol ?? this.apiProtocol,
      baseUrl: baseUrl ?? this.baseUrl,
      credentialEnvRef: credentialEnvRef ?? this.credentialEnvRef,
      configured: configured ?? this.configured,
      maskedCredential: maskedCredential ?? this.maskedCredential,
      modelsCount: modelsCount ?? this.modelsCount,
      models: models ?? this.models,
      perModelOverrides: perModelOverrides ?? this.perModelOverrides,
      isBuiltin: isBuiltin ?? this.isBuiltin,
      isPluginManaged: isPluginManaged ?? this.isPluginManaged,
      isAccountManaged: isAccountManaged ?? this.isAccountManaged,
      description: description ?? this.description,
      extra: extra ?? this.extra,
    );
  }
}

/// Semantic settings domain identifiers decoupled from kernel-specific
/// namespace names.
enum SettingsDomain {
  defaultModel,
  presetRegistry,
  permissions,
  conversation,
  theme,
  chatDisplay,
  locale,
  accountOptions,
  sessionTelemetry,
  webSearch,
  mcpManager,
  subagent,
  subagentModelSelection,
  agentLoop,
  shellSandbox,
  multiProviderRegistry,
  builtinOfficialProvider,
  builtinAccountProvider,
  builtinCommandCodeProvider,
}

/// Semantic UI category for settings modules (used for icons & visual grouping).
enum SettingsNamespaceCategory {
  model,
  sandbox,
  permission,
  subagent,
  preset,
  web,
  mcp,
  appearance,
  chat,
  general,
}

/// Kernel-agnostic entry describing a dynamically loaded runtime module.
@immutable
class RuntimeDynamicModuleEntry {
  const RuntimeDynamicModuleEntry({
    required this.id,
    required this.name,
    required this.status,
    this.description = '',
    this.agentId = '',
  });

  final String id;
  final String name;
  final String status;
  final String description;
  final String agentId;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is RuntimeDynamicModuleEntry &&
          runtimeType == other.runtimeType &&
          id == other.id &&
          name == other.name &&
          status == other.status &&
          description == other.description &&
          agentId == other.agentId;

  @override
  int get hashCode => Object.hash(id, name, status, description, agentId);
}

/// Encoded settings mutation plan produced by [ProviderCodecPort].
@immutable
class ProviderSavePatch {
  const ProviderSavePatch({
    required this.targetNamespace,
    this.replaceNamespace = false,
    this.replacementValue,
    this.mutationOps = const [],
    this.usedPerModelOverrides = false,
    this.validationError,
  });

  final String targetNamespace;
  final bool replaceNamespace;
  final Map<String, dynamic>? replacementValue;
  final List<FormMutationOp> mutationOps;
  final bool usedPerModelOverrides;
  final String? validationError;

  bool get isValid => validationError == null;

  bool get hasChanges =>
      (replaceNamespace && replacementValue != null) || mutationOps.isNotEmpty;
}

/// Encoded provider removal plan produced by [ProviderCodecPort].
@immutable
class ProviderDeletePatch {
  const ProviderDeletePatch({
    required this.targetNamespace,
    required this.replacementValue,
    this.changed = false,
    this.removedCredentialEnvRef = '',
    this.replaceNamespace = false,
    this.mutationOps = const [],
  });

  final String targetNamespace;
  final Map<String, dynamic> replacementValue;
  final bool changed;
  final String removedCredentialEnvRef;
  final bool replaceNamespace;
  final List<FormMutationOp> mutationOps;
}

/// Kernel-agnostic authentication provider option advertised by a remote host.
@immutable
class KernelAuthProviderOption {
  const KernelAuthProviderOption({
    required this.id,
    required this.displayName,
    this.supportsPassword = false,
  });

  final String id;
  final String displayName;
  final bool supportsPassword;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is KernelAuthProviderOption &&
          runtimeType == other.runtimeType &&
          id == other.id &&
          displayName == other.displayName &&
          supportsPassword == other.supportsPassword;

  @override
  int get hashCode => Object.hash(id, displayName, supportsPassword);
}

/// Severity level for a remote host discovery / reverse-proxy diagnostic item.
enum KernelDiagnosticSeverity { info, warning, error }

/// Kernel-agnostic diagnostic finding produced during unauthenticated host discovery.
@immutable
class KernelDiscoveryDiagnostic {
  const KernelDiscoveryDiagnostic({
    required this.code,
    required this.severity,
    required this.title,
    required this.message,
    this.suggestion,
  });

  final String code;
  final KernelDiagnosticSeverity severity;
  final String title;
  final String message;
  final String? suggestion;
}

/// Result of unauthenticated remote host discovery (health, version, auth flows,
/// providers, and reverse-proxy / TLS diagnostic hints).
@immutable
class KernelRemoteDiscovery {
  const KernelRemoteDiscovery({
    required this.reachable,
    this.version = '',
    this.authRequired = false,
    this.supportsNativePkce = false,
    this.supportsPasswordLogin = false,
    this.isSessionTokenOnly = false,
    this.providers = const <KernelAuthProviderOption>[],
    this.diagnostics = const <KernelDiscoveryDiagnostic>[],
    this.latencyMs,
    this.hostName,
    this.activeProfile,
    this.authenticatedUser,
  });

  final bool reachable;
  final String version;
  final bool authRequired;
  final bool supportsNativePkce;
  final bool supportsPasswordLogin;
  final bool isSessionTokenOnly;
  final List<KernelAuthProviderOption> providers;
  final List<KernelDiscoveryDiagnostic> diagnostics;
  final int? latencyMs;
  final String? hostName;
  final String? activeProfile;
  final String? authenticatedUser;

  List<KernelAuthProviderOption> get browserProviders =>
      providers.where((p) => !p.supportsPassword).toList(growable: false);

  bool get hasErrors =>
      diagnostics.any((d) => d.severity == KernelDiagnosticSeverity.error);
  bool get hasWarnings =>
      diagnostics.any((d) => d.severity == KernelDiagnosticSeverity.warning);
}

/// Kernel-agnostic credential bundle returned by login / token rotation flows.
@immutable
class KernelAuthCredentialsResult {
  const KernelAuthCredentialsResult({
    this.accessToken,
    this.refreshToken,
    this.loginId,
    this.cookieHeader,
    this.authMode = 'auto',
    this.provider,
    this.username,
    this.expiresAtEpochSec,
    this.authMetaJson,
    this.activeProfile,
  });

  final String? accessToken;
  final String? refreshToken;
  final String? loginId;
  final String? cookieHeader;
  final String authMode;
  final String? provider;
  final String? username;
  final int? expiresAtEpochSec;
  final String? authMetaJson;
  final String? activeProfile;

  bool get hasCredentials =>
      (accessToken != null && accessToken!.trim().isNotEmpty) ||
      (cookieHeader != null && cookieHeader!.trim().isNotEmpty);
}

/// Hosted cloud agent/gateway instance discovered via a kernel's cloud portal.
@immutable
class KernelCloudInstance {
  const KernelCloudInstance({
    required this.id,
    required this.name,
    required this.url,
    this.status = 'unknown',
  });

  final String id;
  final String name;
  final String url;
  final String status;
}

/// Result of signing into a kernel's cloud portal and discovering hosted instances.
@immutable
class KernelCloudDiscoveryResult {
  const KernelCloudDiscoveryResult({
    required this.portalAccessToken,
    this.portalRefreshToken,
    this.instances = const <KernelCloudInstance>[],
  });

  final String portalAccessToken;
  final String? portalRefreshToken;
  final List<KernelCloudInstance> instances;
}

dynamic _deepCopyFormValue(dynamic src) {
  if (src is Map) {
    return <String, dynamic>{
      for (final e in src.entries) e.key.toString(): _deepCopyFormValue(e.value),
    };
  }
  if (src is List) {
    return [for (final item in src) _deepCopyFormValue(item)];
  }
  return src;
}
