import 'dart:async';
import 'dart:typed_data';

import 'bootstrap.dart';
import 'models.dart';

/// Confirmed against one bridge lifetime and one leased session only.
typedef TemporaryModelChoice = ({
  String bootId,
  String provider,
  String model,
  String effortId,
});

/// Kernel-agnostic real-time event stream contract for an Agent kernel client.
///
/// Decouples App state, terminal views, and UI listeners from concrete transport
/// implementations (`GbridgeStreamClient`, future `HermesStreamClient`, or test
/// doubles).
abstract interface class AgentKernelStream {
  Stream<StreamFrame> get frames;
  Stream<ConnectionPhase> get phases;
  Stream<WelcomeInfo> get welcomes;
  ConnectionPhase get phase;
  WelcomeInfo? get lastWelcome;
  int get lastSeq;
  int get reconnectAttempt;

  Future<WelcomeInfo> connect();
  void subscribe(String channel, {bool force = false});
  void unsubscribe(String channel);
  void sendTerminalInput(String terminalId, String data);
  void sendTerminalResize(String terminalId, int cols, int rows);
  void sendPing([String? id]);
  void pauseReconnect();
  void resumeReconnect();
  void reconnectNow();
  Future<bool> checkLiveness({
    Duration timeout = const Duration(seconds: 6),
    bool force = false,
  });
  Future<void> disconnect();
  Future<void> dispose();
}

/// Kernel-agnostic high-level client contract for communicating with a local or
/// remote Agent kernel host.
///
/// Reuses the neutral wire models ([SessionSummary], [NormalizedTurn],
/// [PendingInteraction], [Capabilities], [ConnectionPhase], [StreamFrame],
/// [HostEndpoint], [GbridgeException]) so App state and UI layers program
/// exclusively against [AgentKernelClient] while concrete kernel adapters
/// (`DshKernelAdapter` -> `GbridgeClient`, future `HermesKernelAdapter` ->
/// `HermesClient`) encapsulate transport & wire protocol specifics.
abstract interface class AgentKernelClient {
  HostEndpoint get endpoint;
  AgentKernelStream get stream;

  /// Whether this client is currently operating in zero-plugin direct mode.
  bool get isVanillaDirect;

  /// Currently active Cookie header managed by this client, if any.
  String? get cookieHeader;

  /// Updates the active Cookie header on the underlying transport.
  void setCookieHeader(String? cookie);

  /// Updates the callback invoked when the server rotates/mints session cookies.
  void setOnCookieUpdated(void Function(String cookieHeader)? callback);

  /// Clears any one-time pairing code held by the transport after handshake.
  void clearPairCode();

  /// Evicts stale kernel-specific session cookies while preserving unrelated
  /// reverse-proxy/SSO cookies where supported.
  void evictAuthCookies();

  /// Builds authenticated HTTP headers (e.g. `Authorization`, `Cookie`) for
  /// same-origin resource fetches such as inline images.
  Map<String, String> buildAuthHeaders();

  /// Performs an authenticated binary HTTP request against the active host.
  Future<Uint8List> requestAuthenticatedBytes(
    String method,
    String path, {
    Map<String, String>? query,
  });

  /// Reset pooled HTTP keep-alive sockets (e.g. after network transitions).
  void resetConnectionPool();

  /// Switch this client into zero-plugin direct mode when supported by the kernel.
  Capabilities enableVanillaDirectMode({
    required String dshVersion,
    String? hostName,
    dynamic initialSessionsRaw,
  });

  // ---------------------------------------------------------------------------
  // Discovery, Auth & Bootstrap
  // ---------------------------------------------------------------------------
  Future<bool> exchangeAuthToken([String? token]);
  Future<HostProbeResult> probeHost({bool includeBootstrap = false});
  Future<Capabilities> getCapabilities();
  Future<Map<String, dynamic>> getBootstrap({bool includeArchived = true});
  Future<OverviewSnapshot> getOverview();
  Future<WebTicket> createWebTicket({
    String? sessionId,
    String? navKind,
    String? navTarget,
  });

  /// Minimal fallback session RPCs used when a host is in bootstrap-only mode.
  Future<SessionSummary> createFallbackSession({
    String? workspaceId,
    String? title,
    bool ephemeral = false,
  });
  Future<Map<String, dynamic>> sendFallbackPrompt(String sessionId, String text);
  Future<Map<String, dynamic>> cancelFallbackSession(String sessionId);
  Future<Map<String, dynamic>> deleteFallbackSession(
    String sessionId, {
    bool ephemeral = false,
  });

  /// Installs/upgrades the optional companion helper bundle when supported.
  Future<HelperInstallResult> installHelperBundle({
    String packageSpec = kOfficialGbridgeAcceleratedUrl,
    String? registryUrl,
    String? expectedSha256,
    String? officialReleaseTag,
    Future<Uint8List> Function(Uri uri)? fetchRemoteBytes,
    Duration pollTimeout = const Duration(seconds: 35),
    Duration pollInterval = const Duration(milliseconds: 900),
    void Function(String stage)? onProgress,
  });

  // ---------------------------------------------------------------------------
  // SDUI v1
  // ---------------------------------------------------------------------------
  Future<List<SduiSurfaceMeta>> listSduiSurfaces();
  Future<SduiView> getSduiView(String viewId, {String? sessionId});
  Future<Map<String, dynamic>> invokeSduiAction(
    String viewId,
    String actionId, [
    Map<String, dynamic>? payload,
  ]);

  // ---------------------------------------------------------------------------
  // Chat, Sessions & Interactions
  // ---------------------------------------------------------------------------
  Future<List<SessionSummary>> listSessions({
    String? workspaceId,
    bool includeArchived = false,
  });

  Future<SessionSummary> createSession({
    String? workspaceId,
    String? cwd,
    String? title,
    String? presetId,
    String? permission,
    String? provider,
    String? model,
    String? reasoningEffort,
    bool ephemeral = false,
    TemporaryModelChoice? temporaryModel,
  });

  Future<List<Map<String, dynamic>>> searchSessions(String query, {int? limit});

  Future<Map<String, dynamic>> patchSession(
    String sessionId, {
    String? title,
    bool? archived,
    bool? pinned,
  });

  Future<Map<String, dynamic>> deleteSession(
    String sessionId, {
    bool ephemeral = false,
    String? ephemeralLease,
  });

  Future<bool> confirmIdleChatInput(String sessionId, {required bool ephemeral});

  Future<TurnsPage> getSessionTurns(
    String sessionId, {
    int limit = 40,
    String? before,
    bool withProjections = true,
    Set<String> checkRequestIds = const {},
  });

  Future<Map<String, dynamic>> getToolOutput(
    String sessionId,
    String callId, {
    int? beforeSeq,
  });

  Future<({bool current, bool accepted})> checkTemporaryOwner(
    String sessionId, {
    required String lease,
    String? requestId,
  });

  Future<Map<String, dynamic>> sendMessage(
    String sessionId, {
    required String text,
    String mode = 'auto',
    List<Map<String, dynamic>>? attachments,
    List<Map<String, dynamic>>? references,
    String? clientRequestId,
    bool? clearQueue,
    bool ephemeral = false,
    String? ephemeralLease,
  });

  Future<Map<String, dynamic>> cancelSession(
    String sessionId, {
    bool clearQueue = false,
    bool ephemeral = false,
    String? ephemeralLease,
  });

  Future<bool> moveQueuedTurnFirst(
    String sessionId, {
    required String id,
    required List<String> expected,
    required String bootId,
    required bool ephemeral,
    String? ephemeralLease,
  });

  Future<Map<String, dynamic>> updateQueue(
    String sessionId,
    Map<String, dynamic> body, {
    bool ephemeral = false,
  });

  Future<Map<String, dynamic>> forkSession(
    String sessionId, {
    String? turnId,
    int? atSeq,
    String? title,
    bool replaceEphemeral = false,
  });

  Future<Map<String, dynamic>> exportSessionMarkdown(String sessionId);
  Future<Uint8List> exportSessionZip(
    String sessionId, {
    bool includeDescendants = true,
  });

  Future<Map<String, dynamic>> listMessageFeedback(String sessionId);
  Future<Map<String, dynamic>> putMessageFeedback(
    String sessionId, {
    required String messageId,
    required String rating,
    String? comment,
    String? ifVersion,
  });
  Future<Map<String, dynamic>> deleteMessageFeedback(
    String sessionId, {
    required String messageId,
    String? ifVersion,
  });

  Future<Map<String, dynamic>> getSessionReferences(
    String sessionId, {
    String query = '',
  });
  Future<Map<String, dynamic>> listCommands({String? sessionId});
  Future<Map<String, dynamic>> listSkills({String? sessionId});

  Future<Uint8List> downloadAttachment(
    String attachmentId, {
    String? sessionId,
    String? mediaType,
    int? bytes,
    int? width,
    int? height,
  });

  Future<Map<String, dynamic>> getSessionGoals(String sessionId);
  Future<Map<String, dynamic>> mutateSessionGoal(
    String sessionId, {
    required String action,
    Map<String, dynamic> payload = const {},
  });

  Future<Map<String, dynamic>> executeSlashCommand(
    String sessionId, {
    required String command,
    Map<String, dynamic>? args,
    bool ephemeral = false,
  });

  Future<List<PendingInteraction>> listPendingInteractions();
  Future<Map<String, dynamic>> respondInteraction(
    String interactionId, {
    Object? decision,
    Object? answers,
    Map<String, dynamic>? outcome,
    String? sessionId,
    String? callId,
  });

  Future<Map<String, dynamic>> getPermissionsCatalog();

  // ---------------------------------------------------------------------------
  // Workspaces, Files, Terminals, Subagents, Jobs & Schedules
  // ---------------------------------------------------------------------------
  Future<Map<String, dynamic>> listWorkspaces();
  Future<Map<String, dynamic>> createWorkspace({
    required String path,
    String? name,
  });
  Future<Map<String, dynamic>> patchWorkspace(
    String workspaceId, {
    String? name,
    String? beforeId,
  });
  Future<Map<String, dynamic>> deleteWorkspace(String workspaceId);
  Future<Map<String, dynamic>> browseFs({String? path});
  Future<Map<String, dynamic>> mkdirFs({required String path, String? name});
  Future<Uint8List> renderOfficePreview(
    String workspaceId, {
    required String path,
  });

  Future<Map<String, dynamic>> listTerminalShells({String? sessionId});
  Future<Map<String, dynamic>> patchTerminal(
    String terminalId, {
    String? sessionId,
    String? title,
    int? cols,
    int? rows,
    bool? retain,
  });

  Future<Map<String, dynamic>> getSessionProjections(String sessionId);

  Future<Map<String, dynamic>> promptSubagent(
    String subagentId, {
    required String text,
    String? parentSessionId,
    String delivery = 'steer',
  });
  Future<Map<String, dynamic>> interruptSubagent(
    String subagentId, {
    String? parentSessionId,
  });

  Future<Map<String, dynamic>> listJobs({String? sessionId});
  Future<Map<String, dynamic>> killJob(String jobId, {String? sessionId});

  Future<Map<String, dynamic>> listSchedules();
  Future<Map<String, dynamic>> createSchedule(Map<String, dynamic> body);
  Future<Map<String, dynamic>> pruneInactiveSchedules();
  Future<Map<String, dynamic>> getScheduleHistory(String scheduleId);
  Future<Map<String, dynamic>> patchSchedule(
    String scheduleId,
    Map<String, dynamic> body,
  );
  Future<Map<String, dynamic>> deleteSchedule(String scheduleId);
  Future<Map<String, dynamic>> runScheduleNow(String scheduleId);

  Future<Map<String, dynamic>> getWorkspaceFileTree(
    String workspaceId, {
    String? path,
    String? sessionId,
  });

  Future<WorkspaceSearchResult> searchWorkspaceFiles(
    String workspaceId, {
    required String query,
    bool regex = false,
    bool caseSensitive = false,
    String? glob,
    int? maxResults,
    String? path,
    String? sessionId,
    Future<void>? cancelSignal,
  });

  Future<Map<String, dynamic>> readWorkspaceFile(
    String workspaceId,
    String path, {
    int? offset,
    int? limit,
    String? sessionId,
  });

  Future<Uint8List> readWorkspaceFileBytes(
    String workspaceId,
    String path, {
    String? sessionId,
  });

  Future<Map<String, dynamic>> listWorkspaceArchive(
    String workspaceId,
    String path, {
    String? sessionId,
    int? maxEntries,
  });

  Future<Uint8List> readWorkspaceArchiveEntry(
    String workspaceId,
    String path, {
    required String entry,
    String? sessionId,
  });

  Future<Map<String, dynamic>> getWorkspaceFileChanges(
    String workspaceId, {
    String? sessionId,
    String? scope,
  });

  Future<Map<String, dynamic>> writeWorkspaceFile(
    String workspaceId, {
    required String path,
    required String content,
    String? encoding,
    num? expectedMtimeMs,
    bool createParents = true,
    String? sessionId,
  });

  Future<Map<String, dynamic>> mutateWorkspaceFile(
    String workspaceId, {
    required String action,
    required String path,
    String? newPath,
    String? content,
    bool overwrite = false,
    bool recursive = true,
    String? sessionId,
  });

  Future<Map<String, dynamic>> getWorkspaceGitStatus(
    String workspaceId, {
    String? sessionId,
  });
  Future<Map<String, dynamic>> stageWorkspaceGit(
    String workspaceId, {
    List<String>? paths,
    bool all = false,
    String? sessionId,
  });
  Future<Map<String, dynamic>> unstageWorkspaceGit(
    String workspaceId, {
    List<String>? paths,
    bool all = false,
    String? sessionId,
  });
  Future<Map<String, dynamic>> discardWorkspaceGit(
    String workspaceId, {
    required List<String> paths,
    String? sessionId,
  });
  Future<Map<String, dynamic>> commitWorkspaceGit(
    String workspaceId, {
    required String message,
    bool stageAll = false,
    String? sessionId,
  });
  Future<Map<String, dynamic>> pushWorkspaceGit(
    String workspaceId, {
    String? remote,
    String? sessionId,
  });
  Future<Map<String, dynamic>> checkoutWorkspaceGit(
    String workspaceId, {
    required String branch,
    bool create = false,
    String? sessionId,
  });

  Future<Map<String, dynamic>> listWorkspaceCheckpoints(
    String workspaceId, {
    String? sessionId,
  });
  Future<Map<String, dynamic>> createWorkspaceCheckpoint(
    String workspaceId, {
    String? label,
    String? sessionId,
  });
  Future<WorkspaceCheckpointDiffResult> getWorkspaceCheckpointDiff(
    String workspaceId,
    String checkpointId, {
    String? sessionId,
    Future<void>? cancelSignal,
  });
  Future<WorkspaceCheckpointDiffResult> getCheckpointDiff(
    String workspaceId,
    String checkpointId, {
    String? sessionId,
    Future<void>? cancelSignal,
  });
  Future<Map<String, dynamic>> restoreWorkspaceCheckpoint(
    String workspaceId, {
    required String checkpointId,
    List<String>? paths,
    bool skipAutoBackup = false,
    String? sessionId,
  });
  Future<Map<String, dynamic>> deleteWorkspaceCheckpoint(
    String workspaceId,
    String checkpointId, {
    String? sessionId,
  });

  Future<Map<String, dynamic>> listListeningPorts();
  Future<PreviewHttpResult> proxyPreviewHttp(
    int port,
    String subPath, {
    String method = 'GET',
    Map<String, String>? query,
    String? rawQuery,
    Uint8List? bodyBytes,
    String? contentType,
  });

  Future<Map<String, dynamic>> uploadTemporaryFile(
    String sessionId, {
    required String lease,
    required String name,
    required String data,
  });
  Future<Uint8List> uploadBinary(
    Uint8List bytes, {
    required String filename,
    String? sessionId,
    String contentType = 'application/octet-stream',
    bool ephemeral = false,
  });

  Future<Map<String, dynamic>> listTerminals({String? sessionId});
  Future<Map<String, dynamic>> createTerminal({
    String? cwd,
    String? shell,
    String? sessionId,
    int? cols,
    int? rows,
  });
  Future<Map<String, dynamic>> closeTerminal(
    String terminalId, {
    String? sessionId,
  });

  Future<Map<String, dynamic>> setSessionPermission(
    String sessionId,
    String preset,
  );

  // ---------------------------------------------------------------------------
  // Models, Presets, Settings, Plugins & CoT Translation
  // ---------------------------------------------------------------------------
  Future<Map<String, dynamic>> getModels({String? sessionId});
  Future<void> selectTemporaryModel(
    String sessionId, {
    required String lease,
    required TemporaryModelChoice choice,
  });
  Future<Map<String, dynamic>> selectModel(
    String sessionId,
    Map<String, dynamic> body,
  );

  Future<Map<String, dynamic>> listPresets();
  Future<Map<String, dynamic>> readPreset(String id);
  Future<Map<String, dynamic>> importPreset(Map<String, dynamic> body);
  Future<Map<String, dynamic>> createPreset(Map<String, dynamic> body);
  Future<Map<String, dynamic>> updatePreset(
    String id,
    Map<String, dynamic> body,
  );
  Future<Map<String, dynamic>> deletePreset(String id);
  Future<Uint8List> exportPresetZip(String id);
  Future<Uint8List> exportAllPresetsZip();
  Future<Map<String, dynamic>> selectPreset(Map<String, dynamic> body);

  Future<Map<String, dynamic>> getSettingsSchema({bool forceFresh = false});
  Future<Map<String, dynamic>> getSettingsManifest();
  Future<Map<String, dynamic>> checkSystemUpdate();
  Future<Map<String, dynamic>> organizeWorkspacesByCwd();
  Future<Map<String, dynamic>> attachSessionToWorkspace(
    String workspaceId,
    String sessionId,
  );
  Future<Map<String, dynamic>> patchSettings(Map<String, dynamic> patch);

  Future<Map<String, dynamic>> listPluginBundles();
  Future<Map<String, dynamic>> listPluginEntries();
  Future<Map<String, dynamic>> listPluginInventory();
  Future<Map<String, dynamic>> listPluginRegistries();
  Future<Map<String, dynamic>> inspectPlugin(Map<String, dynamic> body);
  Future<Map<String, dynamic>> installPlugin(Map<String, dynamic> body);
  Future<Map<String, dynamic>> cancelPluginInstall(String requestId);
  Future<Map<String, dynamic>> setPluginBundleEnabled(
    String name,
    bool enabled,
  );
  Future<Map<String, dynamic>> setPluginEntryEnabled(String id, bool enabled);
  Future<Map<String, dynamic>> removePluginBundle(String name);

  Future<Map<String, dynamic>> listDynamicCordis();
  Future<Map<String, dynamic>> dynamicCordisAction(
    String id,
    String action, {
    String? agentId,
  });

  Future<Map<String, dynamic>> listProviders();
  Future<Map<String, dynamic>> discoverProviderModels(
    Map<String, dynamic> body,
  );
  Future<Map<String, dynamic>> getModelsAutocomplete({
    String? settingsNs,
    String? provider,
    String? query,
    String? baseUrl,
    bool overwrite = false,
    bool refresh = false,
  });
  Future<Map<String, dynamic>> applyModelsAutocomplete(
    Map<String, dynamic> body,
  );

  Future<Map<String, dynamic>> completeAccountSignInCallback(
    String callbackUrl,
  );
  Future<Map<String, dynamic>> getAccount({bool fast = false});
  Future<Map<String, dynamic>> accountAction(
    String action, [
    Map<String, dynamic> body = const {},
  ]);

  Future<Map<String, dynamic>> listMcpServers();
  Future<Map<String, dynamic>> mcpAction(String name, String action);
  Future<Map<String, dynamic>> listWebProviders();

  Future<Map<String, dynamic>> listPluginMarketIndexes();
  Future<Map<String, dynamic>> setPluginMarketIndexes(List<String> urls);
  Future<Map<String, dynamic>> searchPluginMarket(Map<String, dynamic> body);
  Future<Map<String, dynamic>> readPluginMarketDetail(
    Map<String, dynamic> body,
  );
  Future<Map<String, dynamic>> readPluginBundleDetail(
    String name, {
    String language = 'zh-CN',
    bool refresh = false,
  });
  Future<Uint8List> readPluginDetailFile({
    required String bundle,
    String document = 'README.md',
    required String path,
  });
  Future<Map<String, dynamic>> listPluginVersions(
    String name, {
    String? registry,
  });
  Future<Map<String, dynamic>> probeFastestPluginRegistry();
  Future<Map<String, dynamic>> listPluginClientModules();
  Future<Map<String, dynamic>> updatePluginBundle(
    String name, {
    String version = 'latest',
    Map<String, dynamic>? options,
  });
  Future<Map<String, dynamic>> getPluginAutoUpdateStatus({bool check = false});
  Future<Map<String, dynamic>> setPluginAutoUpdateConfig({
    bool? autoUpdateBridge,
    bool? autoUpdatePlugins,
  });
  Future<Map<String, dynamic>> applyPluginAutoUpdates({
    String target = 'all',
    List<String>? names,
    bool force = false,
  });

  Future<Map<String, dynamic>> setTeamMode(String sessionId, bool enabled);
  Future<Map<String, dynamic>> getCredentials({List<String>? refs});
  Future<Map<String, dynamic>> setCredential(Map<String, dynamic> body);
  Future<Map<String, dynamic>> unsetCredential(Map<String, dynamic> body);
  Future<Map<String, dynamic>> listSubscriptions();
  Future<Map<String, dynamic>> subscriptionAction(
    String action,
    Map<String, dynamic> body,
  );
  Future<Map<String, dynamic>> getAuthUsage();

  Future<Map<String, dynamic>> getSpeechConfig();
  Future<Map<String, dynamic>> updateSpeechConfig(Map<String, dynamic> body);
  Future<Map<String, dynamic>> transcribeSpeech(Map<String, dynamic> body);
  Future<Map<String, dynamic>> translateCot(
    String text, {
    String targetLang = 'zh-CN',
  });

  Future<Map<String, dynamic>> syncMiniAppCatalog(Map<String, dynamic> catalog);
  Future<Map<String, dynamic>> respondMiniAppRpc({
    required String callId,
    required bool ok,
    Map<String, dynamic>? result,
    String? error,
  });

  Future<void> dispose();
}
