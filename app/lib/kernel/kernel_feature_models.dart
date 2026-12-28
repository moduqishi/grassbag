import 'package:flutter/foundation.dart';

// =============================================================================
// Kernel-Neutral Models for Advanced Feature Hubs
// (Memory Center, Skills Center, Runtime Profiles & Secrets, Compute & Ops,
//  and Scheduled Task Delivery / Blueprints / Inbox)
// =============================================================================

// -----------------------------------------------------------------------------
// 1. Memory Management Models
// -----------------------------------------------------------------------------

@immutable
class KernelMemoryProviderField {
  const KernelMemoryProviderField({
    required this.key,
    required this.label,
    this.type = 'string',
    this.secret = false,
    this.required = false,
    this.placeholder = '',
    this.description = '',
    this.defaultValue = '',
    this.options = const <String>[],
  });

  final String key;
  final String label;
  final String type; // string | bool | int | select
  final bool secret;
  final bool required;
  final String placeholder;
  final String description;
  final String defaultValue;
  final List<String> options;
}

@immutable
class KernelMemoryProviderInfo {
  const KernelMemoryProviderInfo({
    required this.id,
    required this.displayName,
    this.description = '',
    this.active = false,
    this.configured = false,
    this.supportsOAuth = false,
    this.oauthConnected = false,
    this.statusLabel = '',
    this.config = const <String, dynamic>{},
    this.schemaFields = const <KernelMemoryProviderField>[],
  });

  final String id;
  final String displayName;
  final String description;
  final bool active;
  final bool configured;
  final bool supportsOAuth;
  final bool oauthConnected;
  final String statusLabel;
  final Map<String, dynamic> config;
  final List<KernelMemoryProviderField> schemaFields;

  KernelMemoryProviderInfo copyWith({
    bool? active,
    bool? configured,
    bool? oauthConnected,
    String? statusLabel,
    Map<String, dynamic>? config,
    List<KernelMemoryProviderField>? schemaFields,
  }) {
    return KernelMemoryProviderInfo(
      id: id,
      displayName: displayName,
      description: description,
      active: active ?? this.active,
      configured: configured ?? this.configured,
      supportsOAuth: supportsOAuth,
      oauthConnected: oauthConnected ?? this.oauthConnected,
      statusLabel: statusLabel ?? this.statusLabel,
      config: config ?? this.config,
      schemaFields: schemaFields ?? this.schemaFields,
    );
  }
}

@immutable
class KernelPendingMemoryItem {
  const KernelPendingMemoryItem({
    required this.id,
    required this.content,
    this.target = 'memory',
    this.action = 'add',
    this.source = '',
    this.sessionId,
    this.createdAt,
    this.diffPreview = '',
  });

  final String id;
  final String content;
  final String target; // memory | user
  final String action; // add | replace | remove
  final String source;
  final String? sessionId;
  final String? createdAt;
  final String diffPreview;
}

@immutable
class KernelMemorySnapshot {
  const KernelMemorySnapshot({
    this.memoryDoc = '',
    this.userDoc = '',
    this.activeProvider,
    this.providers = const <KernelMemoryProviderInfo>[],
    this.writeApprovalEnabled = false,
  });

  final String memoryDoc;
  final String userDoc;
  final String? activeProvider;
  final List<KernelMemoryProviderInfo> providers;
  final bool writeApprovalEnabled;

  KernelMemorySnapshot copyWith({
    String? memoryDoc,
    String? userDoc,
    String? activeProvider,
    bool clearActiveProvider = false,
    List<KernelMemoryProviderInfo>? providers,
    bool? writeApprovalEnabled,
  }) {
    return KernelMemorySnapshot(
      memoryDoc: memoryDoc ?? this.memoryDoc,
      userDoc: userDoc ?? this.userDoc,
      activeProvider:
          clearActiveProvider ? null : (activeProvider ?? this.activeProvider),
      providers: providers ?? this.providers,
      writeApprovalEnabled: writeApprovalEnabled ?? this.writeApprovalEnabled,
    );
  }
}

@immutable
class KernelOAuthLaunchResult {
  const KernelOAuthLaunchResult({
    this.authorizeUrl,
    this.status = 'pending',
    this.message = '',
    this.connected = false,
  });

  final String? authorizeUrl;
  final String status;
  final String message;
  final bool connected;
}

// -----------------------------------------------------------------------------
// 2. Skills Management, Marketplace Hub, Security Scan & Learning Graph Models
// -----------------------------------------------------------------------------

@immutable
class KernelSkillEntry {
  const KernelSkillEntry({
    required this.name,
    this.description = '',
    this.source = 'local', // bundled | hub | external | local
    this.enabled = true,
    this.locked = false,
    this.usageCount = 0,
    this.lastUsedAt = '',
    this.path,
    this.version = '',
  });

  final String name;
  final String description;
  final String source;
  final bool enabled;
  final bool locked;
  final int usageCount;
  final String lastUsedAt;
  final String? path;
  final String version;

  KernelSkillEntry copyWith({
    String? description,
    String? source,
    bool? enabled,
    bool? locked,
    int? usageCount,
    String? lastUsedAt,
    String? path,
    String? version,
  }) {
    return KernelSkillEntry(
      name: name,
      description: description ?? this.description,
      source: source ?? this.source,
      enabled: enabled ?? this.enabled,
      locked: locked ?? this.locked,
      usageCount: usageCount ?? this.usageCount,
      lastUsedAt: lastUsedAt ?? this.lastUsedAt,
      path: path ?? this.path,
      version: version ?? this.version,
    );
  }
}

@immutable
class KernelSkillDocument {
  const KernelSkillDocument({
    required this.name,
    required this.content,
    this.description = '',
    this.path = '',
    this.files = const <String>[],
    this.enabled = true,
    this.locked = false,
  });

  final String name;
  final String content;
  final String description;
  final String path;
  final List<String> files;
  final bool enabled;
  final bool locked;
}

@immutable
class KernelSkillHubSource {
  const KernelSkillHubSource({
    required this.id,
    required this.displayName,
    this.description = '',
    this.count,
  });

  final String id;
  final String displayName;
  final String description;
  final int? count;
}

@immutable
class KernelHubSkillEntry {
  const KernelHubSkillEntry({
    required this.identifier,
    required this.name,
    this.source = '',
    this.description = '',
    this.version = '',
    this.author = '',
    this.installed = false,
    this.hasUpdate = false,
    this.tags = const <String>[],
  });

  final String identifier;
  final String name;
  final String source;
  final String description;
  final String version;
  final String author;
  final bool installed;
  final bool hasUpdate;
  final List<String> tags;

  KernelHubSkillEntry copyWith({
    bool? installed,
    bool? hasUpdate,
  }) {
    return KernelHubSkillEntry(
      identifier: identifier,
      name: name,
      source: source,
      description: description,
      version: version,
      author: author,
      installed: installed ?? this.installed,
      hasUpdate: hasUpdate ?? this.hasUpdate,
      tags: tags,
    );
  }
}

@immutable
class KernelHubSkillPreview {
  const KernelHubSkillPreview({
    required this.identifier,
    required this.name,
    this.source = '',
    this.description = '',
    this.skillMd = '',
    this.files = const <String>[],
  });

  final String identifier;
  final String name;
  final String source;
  final String description;
  final String skillMd;
  final List<String> files;
}

@immutable
class KernelSkillScanFinding {
  const KernelSkillScanFinding({
    required this.severity, // critical | high | medium | low | info
    required this.title,
    this.detail = '',
    this.location = '',
  });

  final String severity;
  final String title;
  final String detail;
  final String location;
}

@immutable
class KernelSkillScanReport {
  const KernelSkillScanReport({
    required this.verdict, // safe | caution | dangerous | blocked | unknown
    this.policy = 'ask', // allow | ask | block
    this.summary = '',
    this.findings = const <KernelSkillScanFinding>[],
    this.confirmationToken,
    this.tier1Summary = '',
  });

  final String verdict;
  final String policy;
  final String summary;
  final List<KernelSkillScanFinding> findings;
  final String? confirmationToken;
  final String tier1Summary;

  int countBySeverity(String level) =>
      findings.where((f) => f.severity.toLowerCase() == level).length;

  int get criticalCount => countBySeverity('critical');
  int get highCount => countBySeverity('high');
  int get mediumCount => countBySeverity('medium');
  int get lowCount => countBySeverity('low');
}

@immutable
class KernelCuratorStatus {
  const KernelCuratorStatus({
    this.paused = false,
    this.running = false,
    this.lastRunAt = '',
    this.nextRunAt = '',
    this.totalNodes = 0,
    this.pendingRefinements = 0,
    this.summary = '',
  });

  final bool paused;
  final bool running;
  final String lastRunAt;
  final String nextRunAt;
  final int totalNodes;
  final int pendingRefinements;
  final String summary;

  KernelCuratorStatus copyWith({
    bool? paused,
    bool? running,
    String? lastRunAt,
    String? nextRunAt,
    int? totalNodes,
    int? pendingRefinements,
    String? summary,
  }) {
    return KernelCuratorStatus(
      paused: paused ?? this.paused,
      running: running ?? this.running,
      lastRunAt: lastRunAt ?? this.lastRunAt,
      nextRunAt: nextRunAt ?? this.nextRunAt,
      totalNodes: totalNodes ?? this.totalNodes,
      pendingRefinements: pendingRefinements ?? this.pendingRefinements,
      summary: summary ?? this.summary,
    );
  }
}

@immutable
class KernelLearningNode {
  const KernelLearningNode({
    required this.id,
    required this.title,
    this.kind = 'insight',
    this.summary = '',
    this.content = '',
    this.archived = false,
    this.updatedAt = '',
    this.tags = const <String>[],
    this.relatedIds = const <String>[],
  });

  final String id;
  final String title;
  final String kind;
  final String summary;
  final String content;
  final bool archived;
  final String updatedAt;
  final List<String> tags;
  final List<String> relatedIds;

  KernelLearningNode copyWith({
    String? title,
    String? summary,
    String? content,
    bool? archived,
    String? updatedAt,
    List<String>? tags,
  }) {
    return KernelLearningNode(
      id: id,
      title: title ?? this.title,
      kind: kind,
      summary: summary ?? this.summary,
      content: content ?? this.content,
      archived: archived ?? this.archived,
      updatedAt: updatedAt ?? this.updatedAt,
      tags: tags ?? this.tags,
      relatedIds: relatedIds,
    );
  }
}

// -----------------------------------------------------------------------------
// 3. Runtime Profiles, Environment Secrets, Compute & System Ops Models
// -----------------------------------------------------------------------------

@immutable
class KernelRuntimeProfile {
  const KernelRuntimeProfile({
    required this.name,
    required this.displayName,
    this.description = '',
    this.model,
    this.provider,
    this.isActive = false,
    this.disabledSkills = const <String>[],
    this.enabledToolsets = const <String>[],
    this.skillsCount = 0,
    this.toolsetsCount = 0,
    this.soulPreview = '',
  });

  final String name;
  final String displayName;
  final String description;
  final String? model;
  final String? provider;
  final bool isActive;
  final List<String> disabledSkills;
  final List<String> enabledToolsets;
  final int skillsCount;
  final int toolsetsCount;
  final String soulPreview;

  KernelRuntimeProfile copyWith({
    String? displayName,
    String? description,
    String? model,
    String? provider,
    bool? isActive,
    List<String>? disabledSkills,
    List<String>? enabledToolsets,
    int? skillsCount,
    int? toolsetsCount,
    String? soulPreview,
  }) {
    return KernelRuntimeProfile(
      name: name,
      displayName: displayName ?? this.displayName,
      description: description ?? this.description,
      model: model ?? this.model,
      provider: provider ?? this.provider,
      isActive: isActive ?? this.isActive,
      disabledSkills: disabledSkills ?? this.disabledSkills,
      enabledToolsets: enabledToolsets ?? this.enabledToolsets,
      skillsCount: skillsCount ?? this.skillsCount,
      toolsetsCount: toolsetsCount ?? this.toolsetsCount,
      soulPreview: soulPreview ?? this.soulPreview,
    );
  }
}

@immutable
class KernelEnvSecretEntry {
  const KernelEnvSecretEntry({
    required this.key,
    required this.isSet,
    this.redactedValue = '',
    this.provider = '通用',
    this.channelManaged = false,
    this.description = '',
  });

  final String key;
  final bool isSet;
  final String redactedValue;
  final String provider;
  final bool channelManaged;
  final String description;
}

@immutable
class KernelEnvRevealResult {
  const KernelEnvRevealResult({
    required this.key,
    required this.value,
    this.remainingQuota,
    this.windowSeconds = 30,
  });

  final String key;
  final String value;
  final int? remainingQuota;
  final int windowSeconds;
}

@immutable
class KernelToolsetEntry {
  const KernelToolsetEntry({
    required this.name,
    required this.displayName,
    this.description = '',
    this.enabled = false,
    this.toolsCount = 0,
    this.needsSetup = false,
  });

  final String name;
  final String displayName;
  final String description;
  final bool enabled;
  final int toolsCount;
  final bool needsSetup;

  KernelToolsetEntry copyWith({bool? enabled}) {
    return KernelToolsetEntry(
      name: name,
      displayName: displayName,
      description: description,
      enabled: enabled ?? this.enabled,
      toolsCount: toolsCount,
      needsSetup: needsSetup,
    );
  }
}

@immutable
class KernelTerminalBackendStatus {
  const KernelTerminalBackendStatus({
    required this.id,
    required this.displayName,
    this.status = 'unavailable', // ready | needs_setup | unavailable
    this.active = false,
    this.detail = '',
  });

  final String id;
  final String displayName;
  final String status;
  final bool active;
  final String detail;
}

@immutable
class KernelLocalGpuHardware {
  const KernelLocalGpuHardware({
    this.gpuName = '',
    this.backend = '',
    this.vramTotalMb = 0,
    this.vramUsedMb = 0,
    this.ramTotalMb = 0,
    this.ramUsedMb = 0,
    this.runtimeInstalled = false,
    this.serverRunning = false,
    this.activeModelId,
    this.activeModelName,
  });

  final String gpuName;
  final String backend;
  final int vramTotalMb;
  final int vramUsedMb;
  final int ramTotalMb;
  final int ramUsedMb;
  final bool runtimeInstalled;
  final bool serverRunning;
  final String? activeModelId;
  final String? activeModelName;

  double get vramRatio =>
      vramTotalMb > 0 ? (vramUsedMb / vramTotalMb).clamp(0.0, 1.0) : 0.0;
}

@immutable
class KernelLocalModelEntry {
  const KernelLocalModelEntry({
    required this.id,
    required this.name,
    this.filename = '',
    this.quantization = '',
    this.sizeBytes = 0,
    this.active = false,
    this.downloaded = true,
    this.repoId = '',
  });

  final String id;
  final String name;
  final String filename;
  final String quantization;
  final int sizeBytes;
  final bool active;
  final bool downloaded;
  final String repoId;

  String get formattedSize {
    if (sizeBytes <= 0) return '';
    const gb = 1024 * 1024 * 1024;
    const mb = 1024 * 1024;
    if (sizeBytes >= gb) return '${(sizeBytes / gb).toStringAsFixed(1)} GB';
    if (sizeBytes >= mb) return '${(sizeBytes / mb).toStringAsFixed(0)} MB';
    return '${(sizeBytes / 1024).toStringAsFixed(0)} KB';
  }
}

@immutable
class KernelLocalModelJob {
  const KernelLocalModelJob({
    required this.id,
    required this.modelId,
    this.filename = '',
    this.status = 'downloading', // downloading | paused | completed | failed
    this.progress = 0.0,
    this.detail = '',
  });

  final String id;
  final String modelId;
  final String filename;
  final String status;
  final double progress;
  final String detail;
}

@immutable
class KernelSystemStats {
  const KernelSystemStats({
    this.cpuPercent = 0,
    this.memoryUsedMb = 0,
    this.memoryTotalMb = 0,
    this.uptimeSeconds = 0,
    this.hostname = '',
    this.osLabel = '',
    this.version = '',
  });

  final double cpuPercent;
  final int memoryUsedMb;
  final int memoryTotalMb;
  final int uptimeSeconds;
  final String hostname;
  final String osLabel;
  final String version;

  double get memoryRatio =>
      memoryTotalMb > 0 ? (memoryUsedMb / memoryTotalMb).clamp(0.0, 1.0) : 0.0;
}

@immutable
class KernelLogEntry {
  const KernelLogEntry({
    required this.message,
    this.timestamp = '',
    this.level = 'INFO',
    this.component = '',
  });

  final String message;
  final String timestamp;
  final String level;
  final String component;
}

@immutable
class KernelOpsCheckItem {
  const KernelOpsCheckItem({
    required this.name,
    required this.status, // ok | warn | fail
    this.message = '',
  });

  final String name;
  final String status;
  final String message;
}

@immutable
class KernelOpsReport {
  const KernelOpsReport({
    required this.kind, // doctor | security_audit
    required this.ok,
    this.summary = '',
    this.checks = const <KernelOpsCheckItem>[],
    this.rawText = '',
  });

  final String kind;
  final bool ok;
  final String summary;
  final List<KernelOpsCheckItem> checks;
  final String rawText;
}

@immutable
class KernelUpdateStatus {
  const KernelUpdateStatus({
    this.currentVersion = '',
    this.latestVersion = '',
    this.updateAvailable = false,
    this.channel = 'stable',
    this.activeWorkCount = 0,
    this.summary = '',
  });

  final String currentVersion;
  final String latestVersion;
  final bool updateAvailable;
  final String channel;
  final int activeWorkCount;
  final String summary;
}

// -----------------------------------------------------------------------------
// 4. Scheduled Tasks Delivery Targets, Blueprints & Inbox Models
// -----------------------------------------------------------------------------

@immutable
class KernelCronDeliveryTarget {
  const KernelCronDeliveryTarget({
    required this.id,
    required this.label,
    this.kind = 'local',
    this.detail = '',
  });

  final String id;
  final String label;
  final String kind;
  final String detail;
}

@immutable
class KernelCronBlueprintField {
  const KernelCronBlueprintField({
    required this.key,
    required this.label,
    this.type = 'string', // string | text | select | bool
    this.required = false,
    this.defaultValue = '',
    this.placeholder = '',
    this.options = const <String>[],
  });

  final String key;
  final String label;
  final String type;
  final bool required;
  final String defaultValue;
  final String placeholder;
  final List<String> options;
}

@immutable
class KernelCronBlueprint {
  const KernelCronBlueprint({
    required this.id,
    required this.name,
    this.description = '',
    this.schedule = '',
    this.category = '',
    this.fields = const <KernelCronBlueprintField>[],
  });

  final String id;
  final String name;
  final String description;
  final String schedule;
  final String category;
  final List<KernelCronBlueprintField> fields;
}

@immutable
class KernelCronInboxItem {
  const KernelCronInboxItem({
    required this.id,
    required this.title,
    this.jobId = '',
    this.jobName = '',
    this.summary = '',
    this.content = '',
    this.createdAt = '',
    this.read = false,
    this.status = 'completed',
  });

  final String id;
  final String title;
  final String jobId;
  final String jobName;
  final String summary;
  final String content;
  final String createdAt;
  final bool read;
  final String status;

  KernelCronInboxItem copyWith({bool? read}) {
    return KernelCronInboxItem(
      id: id,
      title: title,
      jobId: jobId,
      jobName: jobName,
      summary: summary,
      content: content,
      createdAt: createdAt,
      read: read ?? this.read,
      status: status,
    );
  }
}
