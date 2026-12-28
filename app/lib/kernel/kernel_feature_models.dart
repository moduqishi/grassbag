import 'dart:async';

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

// -----------------------------------------------------------------------------
// 5. Messaging Gateway (21 Platforms), Pairing, Webhooks & Group Chats Models
// -----------------------------------------------------------------------------

@immutable
class KernelMessagingPlatformField {
  const KernelMessagingPlatformField({
    required this.key,
    required this.label,
    this.secret = false,
    this.required = false,
    this.placeholder = '',
    this.description = '',
  });

  final String key;
  final String label;
  final bool secret;
  final bool required;
  final String placeholder;
  final String description;
}

@immutable
class KernelMessagingPlatform {
  const KernelMessagingPlatform({
    required this.id,
    required this.displayName,
    this.category = 'chat',
    this.description = '',
    this.enabled = false,
    this.configured = false,
    this.connected = false,
    this.status = 'disabled', // connected | configured | pending | error | disabled
    this.statusDetail = '',
    this.supportsOnboarding = false,
    this.onboardingKind = '', // qr | bot_token | wizard
    this.config = const <String, dynamic>{},
    this.fields = const <KernelMessagingPlatformField>[],
  });

  final String id;
  final String displayName;
  final String category;
  final String description;
  final bool enabled;
  final bool configured;
  final bool connected;
  final String status;
  final String statusDetail;
  final bool supportsOnboarding;
  final String onboardingKind;
  final Map<String, dynamic> config;
  final List<KernelMessagingPlatformField> fields;

  KernelMessagingPlatform copyWith({
    bool? enabled,
    bool? configured,
    bool? connected,
    String? status,
    String? statusDetail,
    Map<String, dynamic>? config,
  }) {
    return KernelMessagingPlatform(
      id: id,
      displayName: displayName,
      category: category,
      description: description,
      enabled: enabled ?? this.enabled,
      configured: configured ?? this.configured,
      connected: connected ?? this.connected,
      status: status ?? this.status,
      statusDetail: statusDetail ?? this.statusDetail,
      supportsOnboarding: supportsOnboarding,
      onboardingKind: onboardingKind,
      config: config ?? this.config,
      fields: fields,
    );
  }
}

@immutable
class KernelPlatformTestResult {
  const KernelPlatformTestResult({
    required this.ok,
    this.message = '',
    this.latencyMs,
    this.botIdentity = '',
  });

  final bool ok;
  final String message;
  final int? latencyMs;
  final String botIdentity;
}

@immutable
class KernelPlatformOnboardingSession {
  const KernelPlatformOnboardingSession({
    required this.id,
    required this.platformId,
    this.status = 'pending', // pending | qr_ready | ready | applied | failed | cancelled
    this.stepTitle = '',
    this.instructions = '',
    this.qrPayload = '',
    this.qrImageBase64 = '',
    this.pairingCode = '',
    this.botUsername = '',
    this.canApply = false,
    this.error = '',
  });

  final String id;
  final String platformId;
  final String status;
  final String stepTitle;
  final String instructions;
  final String qrPayload;
  final String qrImageBase64;
  final String pairingCode;
  final String botUsername;
  final bool canApply;
  final String error;
}

@immutable
class KernelPairingEntry {
  const KernelPairingEntry({
    required this.id,
    required this.code,
    this.platform = '',
    this.userLabel = '',
    this.deviceLabel = '',
    this.status = 'pending', // pending | approved | revoked
    this.createdAt = '',
    this.approvedAt = '',
  });

  final String id;
  final String code;
  final String platform;
  final String userLabel;
  final String deviceLabel;
  final String status;
  final String createdAt;
  final String approvedAt;
}

@immutable
class KernelPairingSnapshot {
  const KernelPairingSnapshot({
    this.pending = const <KernelPairingEntry>[],
    this.approved = const <KernelPairingEntry>[],
  });

  final List<KernelPairingEntry> pending;
  final List<KernelPairingEntry> approved;
}

@immutable
class KernelWebhookEntry {
  const KernelWebhookEntry({
    required this.name,
    this.displayName = '',
    this.path = '',
    this.description = '',
    this.enabled = false,
    this.events = const <String>[],
    this.lastTriggeredAt = '',
  });

  final String name;
  final String displayName;
  final String path;
  final String description;
  final bool enabled;
  final List<String> events;
  final String lastTriggeredAt;

  KernelWebhookEntry copyWith({bool? enabled}) {
    return KernelWebhookEntry(
      name: name,
      displayName: displayName,
      path: path,
      description: description,
      enabled: enabled ?? this.enabled,
      events: events,
      lastTriggeredAt: lastTriggeredAt,
    );
  }
}

@immutable
class KernelGroupMember {
  const KernelGroupMember({
    required this.id,
    required this.displayName,
    this.role = '',
    this.hostLabel = '',
    this.isRemote = false,
    this.online = true,
  });

  final String id;
  final String displayName;
  final String role;
  final String hostLabel;
  final bool isRemote;
  final bool online;
}

@immutable
class KernelGroupApprovalItem {
  const KernelGroupApprovalItem({
    required this.id,
    required this.command,
    this.agentName = '',
    this.summary = '',
    this.risk = 'medium', // low | medium | high | critical
    this.allowSession = true,
    this.createdAt = '',
  });

  final String id;
  final String command;
  final String agentName;
  final String summary;
  final String risk;
  final bool allowSession;
  final String createdAt;
}

@immutable
class KernelGroupMessage {
  const KernelGroupMessage({
    required this.seq,
    required this.senderId,
    required this.senderName,
    required this.text,
    this.senderKind = 'agent', // user | agent | system
    this.hostLabel = '',
    this.timestamp = '',
    this.mentions = const <String>[],
  });

  final int seq;
  final String senderId;
  final String senderName;
  final String text;
  final String senderKind;
  final String hostLabel;
  final String timestamp;
  final List<String> mentions;
}

@immutable
class KernelGroupChatSummary {
  const KernelGroupChatSummary({
    required this.roomId,
    required this.name,
    this.goal = '',
    this.status = 'idle', // running | paused | awaiting_approval | idle | disbanded
    this.members = const <KernelGroupMember>[],
    this.messageCount = 0,
    this.pendingApprovalsCount = 0,
    this.lastSeq = 0,
    this.updatedAt = '',
    this.hasRemotePeers = false,
  });

  final String roomId;
  final String name;
  final String goal;
  final String status;
  final List<KernelGroupMember> members;
  final int messageCount;
  final int pendingApprovalsCount;
  final int lastSeq;
  final String updatedAt;
  final bool hasRemotePeers;
}

@immutable
class KernelGroupChatState {
  const KernelGroupChatState({
    required this.roomId,
    required this.name,
    this.goal = '',
    this.notes = '',
    this.status = 'idle',
    this.pausedReason = '',
    this.members = const <KernelGroupMember>[],
    this.pendingApprovals = const <KernelGroupApprovalItem>[],
    this.lastSeq = 0,
    this.canContinue = false,
  });

  final String roomId;
  final String name;
  final String goal;
  final String notes;
  final String status;
  final String pausedReason;
  final List<KernelGroupMember> members;
  final List<KernelGroupApprovalItem> pendingApprovals;
  final int lastSeq;
  final bool canContinue;
}

// -----------------------------------------------------------------------------
// 6. Real-Time Voice Live (4 Engines), Streaming STT/TTS & Wake Word Models
// -----------------------------------------------------------------------------

@immutable
class KernelVoiceConfig {
  const KernelVoiceConfig({
    this.mode = 'relay', // relay | direct
    this.serverHeldKeys = true,
    this.lanDirectAvailable = false,
    this.sttProvider = '',
    this.ttsProvider = '',
    this.defaultEngine = 'gpt-live',
    this.defaultVoice = '',
    this.sampleRate = 16000,
  });

  final String mode;
  final bool serverHeldKeys;
  final bool lanDirectAvailable;
  final String sttProvider;
  final String ttsProvider;
  final String defaultEngine;
  final String defaultVoice;
  final int sampleRate;
}

@immutable
class KernelVoiceLiveEngineInfo {
  const KernelVoiceLiveEngineInfo({
    required this.id,
    required this.displayName,
    this.protocolLabel = '',
    this.description = '',
    this.available = false,
    this.serverKeyConfigured = false,
    this.defaultModel = '',
    this.defaultVoice = '',
  });

  final String id; // gpt-live | gemini-live | grok-voice | elevenlabs-realtime
  final String displayName;
  final String protocolLabel;
  final String description;
  final bool available;
  final bool serverKeyConfigured;
  final String defaultModel;
  final String defaultVoice;
}

@immutable
class KernelVoiceLiveStatus {
  const KernelVoiceLiveStatus({
    this.engines = const <KernelVoiceLiveEngineInfo>[],
    this.activeSessionId,
    this.activeEngineId,
    this.serverHeldKeys = true,
  });

  final List<KernelVoiceLiveEngineInfo> engines;
  final String? activeSessionId;
  final String? activeEngineId;
  final bool serverHeldKeys;
}

@immutable
class KernelVoiceModelOption {
  const KernelVoiceModelOption({
    required this.id,
    required this.label,
    this.description = '',
  });

  final String id;
  final String label;
  final String description;
}

@immutable
class KernelVoiceOption {
  const KernelVoiceOption({
    required this.id,
    required this.name,
    this.category = '',
    this.previewLabel = '',
  });

  final String id;
  final String name;
  final String category;
  final String previewLabel;
}

@immutable
class KernelVoiceLiveSession {
  const KernelVoiceLiveSession({
    required this.sessionId,
    required this.engineId,
    this.transport = 'webrtc', // webrtc | websocket | token
    this.model = '',
    this.voice = '',
    this.endpointUrl = '',
    this.ephemeralToken = '',
    this.sdpAnswer = '',
    this.expiresInSeconds,
    this.status = 'active',
  });

  final String sessionId;
  final String engineId;
  final String transport;
  final String model;
  final String voice;
  final String endpointUrl;
  final String ephemeralToken;
  final String sdpAnswer;
  final int? expiresInSeconds;
  final String status;
}

@immutable
class KernelWakeWordStatus {
  const KernelWakeWordStatus({
    this.enabled = false,
    this.running = false,
    this.paused = false,
    this.phrase = '',
    this.sensitivity = 0.5,
    this.detail = '',
  });

  final bool enabled;
  final bool running;
  final bool paused;
  final String phrase;
  final double sensitivity;
  final String detail;
}

@immutable
class KernelVoiceStreamEvent {
  const KernelVoiceStreamEvent({
    required this.type, // ready | partial | final | audio_start | audio_chunk | audio_end | error
    this.text,
    this.isFinal = false,
    this.utteranceId,
    this.pcmBytes,
    this.sampleRate,
    this.error,
  });

  final String type;
  final String? text;
  final bool isFinal;
  final String? utteranceId;
  final Uint8List? pcmBytes;
  final int? sampleRate;
  final String? error;
}

abstract interface class KernelTranscribeStreamHandle {
  Stream<KernelVoiceStreamEvent> get events;
  void start({int sampleRate = 16000, int channels = 1, String? language});
  void sendPcm(Uint8List pcmBytes);
  void commit();
  void stop();
  Future<void> close();
}

abstract interface class KernelSpeakStreamHandle {
  Stream<KernelVoiceStreamEvent> get events;
  void speak(String text, {String? utteranceId, String? voice});
  void bargeInStop({String? utteranceId});
  Future<void> close();
}

// -----------------------------------------------------------------------------
// 7. Remote Virtual Screen Observation & Control Lease Models
// -----------------------------------------------------------------------------

@immutable
class KernelRemoteScreenStatus {
  const KernelRemoteScreenStatus({
    this.installed = true,
    this.running = false,
    this.width = 1280,
    this.height = 800,
    this.controlOwner = 'agent', // agent | human
    this.leaseHolder = '',
    this.leaseExpiresInSeconds,
    this.activeViewers = 0,
    this.detail = '',
  });

  final bool installed;
  final bool running;
  final int width;
  final int height;
  final String controlOwner;
  final String leaseHolder;
  final int? leaseExpiresInSeconds;
  final int activeViewers;
  final String detail;

  bool get isHumanControl => controlOwner == 'human';

  String get resolutionLabel => '${width}x$height';
}

@immutable
class KernelRemoteScreenObserveTicket {
  const KernelRemoteScreenObserveTicket({
    required this.displayTicket,
    required this.viewerId,
    required this.wsUrl,
    this.width = 1280,
    this.height = 800,
  });

  final String displayTicket;
  final String viewerId;
  final String wsUrl;
  final int width;
  final int height;
}

@immutable
class KernelRemoteScreenThumbnail {
  const KernelRemoteScreenThumbnail({
    required this.bytes,
    this.mimeType = 'image/jpeg',
    this.width = 0,
    this.height = 0,
    this.capturedAt = '',
  });

  final Uint8List bytes;
  final String mimeType;
  final int width;
  final int height;
  final String capturedAt;
}

@immutable
class KernelRemoteScreenLease {
  const KernelRemoteScreenLease({
    required this.owner, // agent | human
    this.viewerId = '',
    this.ttlSeconds,
    this.message = '',
  });

  final String owner;
  final String viewerId;
  final int? ttlSeconds;
  final String message;

  bool get isHumanControl => owner == 'human';
}

abstract interface class KernelDisplayStreamHandle {
  String get viewerId;
  String get displayTicket;
  String get wsUrl;
  Stream<Uint8List> get rfbFrames;
  void sendRfb(Uint8List bytes);
  Future<void> close();
}

// -----------------------------------------------------------------------------
// 8. Pocket Git Review, Branch/Worktree, Commit/Push & PR Workbench Models
// -----------------------------------------------------------------------------

@immutable
class KernelGitStatus {
  const KernelGitStatus({
    this.isRepo = true,
    this.cwd = '',
    this.repoName = '',
    this.branch = '',
    this.upstream = '',
    this.ahead = 0,
    this.behind = 0,
    this.stagedCount = 0,
    this.unstagedCount = 0,
    this.untrackedCount = 0,
    this.clean = true,
  });

  final bool isRepo;
  final String cwd;
  final String repoName;
  final String branch;
  final String upstream;
  final int ahead;
  final int behind;
  final int stagedCount;
  final int unstagedCount;
  final int untrackedCount;
  final bool clean;
}

@immutable
class KernelGitBranch {
  const KernelGitBranch({
    required this.name,
    this.isCurrent = false,
    this.isRemote = false,
    this.upstream = '',
    this.lastCommitSubject = '',
  });

  final String name;
  final bool isCurrent;
  final bool isRemote;
  final String upstream;
  final String lastCommitSubject;
}

@immutable
class KernelGitWorktree {
  const KernelGitWorktree({
    required this.path,
    this.branch = '',
    this.head = '',
    this.isMain = false,
    this.isCurrent = false,
  });

  final String path;
  final String branch;
  final String head;
  final bool isMain;
  final bool isCurrent;
}

@immutable
class KernelGitReviewFile {
  const KernelGitReviewFile({
    required this.path,
    this.status = 'M', // M | A | D | R | U
    this.staged = false,
    this.unstaged = false,
    this.added = 0,
    this.removed = 0,
    this.previousPath,
    this.binary = false,
  });

  final String path;
  final String status;
  final bool staged;
  final bool unstaged;
  final int added;
  final int removed;
  final String? previousPath;
  final bool binary;
}

@immutable
class KernelGitFileDiff {
  const KernelGitFileDiff({
    required this.path,
    required this.diffText,
    this.staged = false,
    this.added = 0,
    this.removed = 0,
    this.binary = false,
  });

  final String path;
  final String diffText;
  final bool staged;
  final int added;
  final int removed;
  final bool binary;
}

@immutable
class KernelGitShipInfo {
  const KernelGitShipInfo({
    this.branch = '',
    this.baseBranch = 'main',
    this.commitsAhead = 0,
    this.canPush = false,
    this.canCreatePr = false,
    this.suggestedTitle = '',
    this.suggestedBody = '',
  });

  final String branch;
  final String baseBranch;
  final int commitsAhead;
  final bool canPush;
  final bool canCreatePr;
  final String suggestedTitle;
  final String suggestedBody;
}

@immutable
class KernelGitHubAuthStatus {
  const KernelGitHubAuthStatus({
    this.authenticated = false,
    this.username = '',
    this.host = 'github.com',
    this.detail = '',
  });

  final bool authenticated;
  final String username;
  final String host;
  final String detail;
}

@immutable
class KernelGitPullRequest {
  const KernelGitPullRequest({
    required this.number,
    required this.title,
    this.state = 'OPEN', // OPEN | MERGED | CLOSED | DRAFT
    this.url = '',
    this.headBranch = '',
    this.baseBranch = 'main',
    this.body = '',
    this.author = '',
    this.checksSummary = '',
    this.draft = false,
  });

  final int number;
  final String title;
  final String state;
  final String url;
  final String headBranch;
  final String baseBranch;
  final String body;
  final String author;
  final String checksSummary;
  final bool draft;
}

@immutable
class KernelLinearIssuePreview {
  const KernelLinearIssuePreview({
    required this.identifier,
    required this.title,
    this.state = '',
    this.priority = '',
    this.assignee = '',
    this.url = '',
    this.description = '',
  });

  final String identifier;
  final String title;
  final String state;
  final String priority;
  final String assignee;
  final String url;
  final String description;
}
