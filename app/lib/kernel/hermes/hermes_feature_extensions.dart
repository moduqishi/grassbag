import 'package:hermes_client/hermes_client.dart';

import '../agent_kernel_port.dart';
import 'hermes_ecosystem_extensions.dart';

/// Concrete implementation of GrassBag's neutral advanced feature ports
/// ([KernelMemoryPort], [KernelSkillsPort], [KernelProfilesPort],
/// [KernelSystemOpsPort], [KernelCronExtensionsPort]) backed by a live
/// [HermesClient] connected to a remote Hermes Gateway Webapp Listener.
class HermesFeatureExtensions
    implements
        KernelFeatureExtensionsProvider,
        KernelMemoryPort,
        KernelSkillsPort,
        KernelProfilesPort,
        KernelSystemOpsPort,
        KernelCronExtensionsPort {
  HermesFeatureExtensions({
    required HermesClient client,
    required String? Function() activeProfileGetter,
    required void Function(String? profile) activeProfileSetter,
  })  : _client = client,
        _getProfile = activeProfileGetter,
        _setProfile = activeProfileSetter;

  final HermesClient _client;
  final String? Function() _getProfile;
  final void Function(String? profile) _setProfile;
  late final HermesEcosystemExtensions _ecosystem = HermesEcosystemExtensions(
    client: _client,
    activeProfileGetter: _getProfile,
  );

  String? get _profile => _getProfile();

  @override
  KernelMemoryPort get memoryPort => this;

  @override
  KernelSkillsPort get skillsPort => this;

  @override
  KernelProfilesPort get profilesPort => this;

  @override
  KernelSystemOpsPort get systemOpsPort => this;

  @override
  KernelCronExtensionsPort get cronExtensionsPort => this;

  @override
  KernelGatewayPort get gatewayPort => _ecosystem;

  @override
  KernelVoiceLivePort get voiceLivePort => _ecosystem;

  @override
  KernelRemoteScreenPort get remoteScreenPort => _ecosystem.remoteScreenPort;

  @override
  KernelGitReviewPort get gitReviewPort => _ecosystem.gitReviewPort;

  // ---------------------------------------------------------------------------
  // Canonical Catalog Fallbacks (enriched by live backend responses)
  // ---------------------------------------------------------------------------

  static const List<({String id, String name, String desc, bool oauth})>
      _canonicalMemoryProviders = [
    (
      id: 'honcho',
      name: 'Honcho',
      desc: '多 Agent 跨会话辩证推理与深度用户画像（Plastic Labs）',
      oauth: true,
    ),
    (
      id: 'openviking',
      name: 'OpenViking',
      desc: '分层文件系统式上下文与知识记忆库（ByteDance / Volcengine）',
      oauth: false,
    ),
    (
      id: 'mem0',
      name: 'Mem0',
      desc: '向量语义事实抽取与自适应个性化长期记忆引擎',
      oauth: true,
    ),
    (
      id: 'hindsight',
      name: 'Hindsight',
      desc: '时间轴反思记忆与情景回顾检索服务',
      oauth: false,
    ),
    (
      id: 'holographic',
      name: 'Holographic',
      desc: '全息关联图谱记忆与多跳语义联想索引',
      oauth: false,
    ),
    (
      id: 'supermemory',
      name: 'Supermemory',
      desc: '云端统一知识库与跨设备即时记忆同步',
      oauth: true,
    ),
    (
      id: 'byterover',
      name: 'ByteRover',
      desc: '研发上下文与代码决策长期沉淀记忆层',
      oauth: true,
    ),
    (
      id: 'retaindb',
      name: 'RetainDB',
      desc: '高吞吐结构化长期记忆与低延迟混合检索引擎',
      oauth: false,
    ),
  ];

  static const List<({String id, String name, String desc})>
      _canonicalHubSources = [
    (id: 'official', name: '官方精选', desc: '官方维护的可选标准技能库'),
    (id: 'hermes-index', name: '社区索引', desc: '审核精选的高质量社区技能目录'),
    (id: 'well-known', name: '知名站点', desc: '基于 .well-known 协议发布的组织技能'),
    (id: 'github', name: 'GitHub', desc: '直接检索并导入 GitHub 仓库技能'),
    (id: 'lobehub', name: 'LobeHub', desc: 'LobeHub 开放技能市场聚合'),
    (id: 'browse-sh', name: 'Browse.sh', desc: 'Browse.sh 命令行与自动化技能源'),
    (id: 'url', name: '自定义 URL', desc: '通过远端链接拉取并经隔离区扫描安装'),
  ];

  static const List<({String id, String name})> _canonicalTerminalBackends = [
    (id: 'local', name: 'Local'),
    (id: 'docker', name: 'Docker'),
    (id: 'ssh', name: 'SSH'),
    (id: 'modal', name: 'Modal'),
    (id: 'daytona', name: 'Daytona'),
    (id: 'vercel_sandbox', name: 'Vercel Sandbox'),
  ];

  // ===========================================================================
  // 1. KernelMemoryPort
  // ===========================================================================

  @override
  Future<KernelMemorySnapshot> loadMemory() async {
    final mem = await _client.memory
        .getMemory(profile: _profile)
        .catchError((_) => const HermesMemoryState());
    List<Map<String, dynamic>> rawProviders = mem.providers;
    if (rawProviders.isEmpty) {
      try {
        rawProviders = await _client.memory.listProviders(profile: _profile);
      } catch (_) {}
    }

    // Real Hermes `GET /api/memory` returns `{active, providers, builtin_files:
    // {memory: bytes, user: bytes}, pending_count}` rather than inline markdown.
    // When inline markdown is absent, pull real memory entries from
    // `GET /api/learning/graph` (where `kind == 'memory'` exposes both
    // `memorySource == 'memory'` and `memorySource == 'profile'`/`'user'`)!
    var memoryDoc = mem.memoryMd;
    var userDoc = mem.userMd;
    if (memoryDoc.isEmpty && userDoc.isEmpty) {
      try {
        final graph = await _client.skills.getLearningGraph(profile: _profile);
        final rawNodes = asJsonMapList(
          graph['nodes'] ?? graph['frames'] ?? graph['items'] ?? graph['data'],
        );
        final memLines = <String>[];
        final userLines = <String>[];
        for (final node in rawNodes) {
          final kind = (node['kind'] ?? node['type'] ?? '').toString().toLowerCase();
          if (kind != 'memory') continue;
          final source =
              (node['memorySource'] ?? node['memory_source'] ?? node['source'] ?? 'memory')
                  .toString()
                  .toLowerCase();
          final body = (node['content'] ?? node['body'] ?? node['summary'] ?? node['title'] ?? '')
              .toString()
              .trim();
          if (body.isEmpty) continue;
          if (source == 'profile' || source == 'user' || source == 'user.md') {
            userLines.add('- $body');
          } else {
            memLines.add('- $body');
          }
        }
        if (memLines.isNotEmpty) memoryDoc = memLines.join('\n');
        if (userLines.isNotEmpty) userDoc = userLines.join('\n');
      } catch (_) {}
    }

    // Also probe pending writes status for `write_approval` flag if absent.
    var writeApproval = mem.raw['write_approval'] == true ||
        mem.raw['writeApproval'] == true ||
        asJsonMap(mem.raw['config'])['write_approval'] == true;
    if (!writeApproval && !mem.raw.containsKey('write_approval')) {
      try {
        final pendingRaw = await _client.transport.requestJson(
          'GET',
          '/api/memory/pending',
          query: _profile != null && _profile!.isNotEmpty
              ? <String, String>{'profile': _profile!}
              : null,
        );
        writeApproval = pendingRaw['write_approval'] == true;
      } catch (_) {}
    }

    final providers = _mergeMemoryProviders(
      rawProviders,
      activeProvider: mem.activeProvider,
    );
    return KernelMemorySnapshot(
      memoryDoc: memoryDoc,
      userDoc: userDoc,
      activeProvider: mem.activeProvider,
      providers: providers,
      writeApprovalEnabled: writeApproval,
    );
  }

  @override
  Future<void> saveMemory({String? memoryDoc, String? userDoc}) async {
    try {
      await _client.memory.updateMemory(
        memoryMd: memoryDoc,
        userMd: userDoc,
        profile: _profile,
      );
    } on HermesException catch (e) {
      // Upstream Hermes `ops.py` exposes `GET /api/memory` without `PUT /api/memory`;
      // fall back cleanly to writing `~/.hermes/memories/MEMORY.md` / `USER.md`
      // via `/api/fs/write-text` if available.
      if (e.status == 404 || e.status == 405) {
        if (memoryDoc != null) {
          await _client.files.writeWorkspaceFile(
            '~/.hermes/memories/MEMORY.md',
            memoryDoc,
            profile: _profile,
          );
        }
        if (userDoc != null) {
          await _client.files.writeWorkspaceFile(
            '~/.hermes/memories/USER.md',
            userDoc,
            profile: _profile,
          );
        }
        return;
      }
      rethrow;
    }
  }

  @override
  Future<void> resetMemory({String? target}) async {
    await _client.memory.resetMemory(target: target, profile: _profile);
  }

  @override
  Future<List<KernelPendingMemoryItem>> listPendingWrites() async {
    final list = await _client.memory.listPending(profile: _profile);
    return list
        .map(
          (item) => KernelPendingMemoryItem(
            id: item.id,
            content: item.content,
            target: item.target,
            action: item.action,
            source: asNonEmptyString(item.raw['source']) ??
                asNonEmptyString(item.raw['origin']) ??
                asNonEmptyString(item.raw['agent']) ??
                (item.sessionId != null ? '会话 ${item.sessionId}' : '智能体提议'),
            sessionId: item.sessionId,
            createdAt: item.createdAt,
            diffPreview: asNonEmptyString(item.raw['diff']) ??
                asNonEmptyString(item.raw['preview']) ??
                '',
          ),
        )
        .toList(growable: false);
  }

  @override
  Future<void> approvePendingWrite(
    String pendingId, {
    String? editedContent,
  }) async {
    await _client.memory.approvePending(
      pendingId,
      editedContent: editedContent,
      profile: _profile,
    );
  }

  @override
  Future<void> discardPendingWrite(String pendingId) async {
    await _client.memory.discardPending(pendingId, profile: _profile);
  }

  @override
  Future<List<KernelMemoryProviderInfo>> listExternalProviders() async {
    final results = await Future.wait<Object?>(<Future<Object?>>[
      _client.memory
          .listProviders(profile: _profile)
          .catchError((_) => const <Map<String, dynamic>>[]),
      _client.memory
          .getMemory(profile: _profile)
          .catchError((_) => const HermesMemoryState()),
    ]);
    final raw = results[0] as List<Map<String, dynamic>>;
    final mem = results[1] as HermesMemoryState;
    return _mergeMemoryProviders(
      raw.isNotEmpty ? raw : mem.providers,
      activeProvider: mem.activeProvider,
    );
  }

  @override
  Future<void> selectExternalProvider(String providerId) async {
    await _client.memory.setActiveProvider(providerId, profile: _profile);
  }

  @override
  Future<Map<String, dynamic>> loadProviderConfig(String providerId) async {
    try {
      final res = await _client.memory.getProviderConfig(
        providerId,
        profile: _profile,
      );
      if (res['config'] is Map) return asJsonMap(res['config']);
      return res;
    } catch (_) {
      return const <String, dynamic>{};
    }
  }

  @override
  Future<void> saveProviderConfig(
    String providerId,
    Map<String, dynamic> config,
  ) async {
    try {
      await _client.memory.updateProviderConfig(
        providerId,
        config,
        profile: _profile,
      );
    } on HermesException catch (e) {
      if (e.isNotFound) {
        await _client.memory.configureProvider(
          providerId,
          config,
          profile: _profile,
        );
        return;
      }
      rethrow;
    }
  }

  @override
  Future<String> setupProvider(
    String providerId, {
    Map<String, dynamic>? params,
  }) async {
    final res = await _client.memory.setupProvider(
      providerId,
      params: params,
      profile: _profile,
    );
    return asNonEmptyString(res['message']) ??
        asNonEmptyString(res['status']) ??
        '已完成初始化配置';
  }

  @override
  Future<KernelOAuthLaunchResult> startProviderOAuth(String providerId) async {
    final res = await _client.memory.startProviderOAuth(
      providerId,
      profile: _profile,
    );
    return KernelOAuthLaunchResult(
      authorizeUrl: asNonEmptyString(res['authorize_url']) ??
          asNonEmptyString(res['auth_url']) ??
          asNonEmptyString(res['url']),
      status: asNonEmptyString(res['status']) ?? 'pending',
      message: asNonEmptyString(res['message']) ?? '',
      connected: res['connected'] == true || res['status'] == 'connected',
    );
  }

  @override
  Future<KernelOAuthLaunchResult> pollProviderOAuthStatus(
    String providerId,
  ) async {
    final res = await _client.memory.getProviderOAuthStatus(
      providerId,
      profile: _profile,
    );
    return KernelOAuthLaunchResult(
      authorizeUrl: asNonEmptyString(res['authorize_url']) ??
          asNonEmptyString(res['url']),
      status: asNonEmptyString(res['status']) ?? 'unknown',
      message: asNonEmptyString(res['message']) ?? '',
      connected: res['connected'] == true ||
          res['authenticated'] == true ||
          res['status'] == 'connected',
    );
  }

  List<KernelMemoryProviderInfo> _mergeMemoryProviders(
    List<Map<String, dynamic>> rawList, {
    String? activeProvider,
  }) {
    final byId = <String, Map<String, dynamic>>{};
    for (final item in rawList) {
      final id = (item['id'] ?? item['name'] ?? item['provider'] ?? '')
          .toString()
          .trim()
          .toLowerCase();
      if (id.isNotEmpty) byId[id] = item;
    }
    final activeLower = (activeProvider ?? '').trim().toLowerCase();
    final out = <KernelMemoryProviderInfo>[];
    final seen = <String>{};

    KernelMemoryProviderInfo buildEntry(
      String id,
      String fallbackName,
      String fallbackDesc,
      bool fallbackOAuth,
      Map<String, dynamic>? m,
    ) {
      final rawFields = asJsonMapList(m?['schema'] ?? m?['fields']);
      final fields = rawFields
          .map(
            (f) => KernelMemoryProviderField(
              key: (f['key'] ?? f['name'] ?? '').toString(),
              label: (f['label'] ?? f['title'] ?? f['key'] ?? '').toString(),
              type: (f['type'] ?? 'string').toString(),
              secret: f['secret'] == true ||
                  (f['key']?.toString().toLowerCase().contains('key') ?? false) ||
                  (f['key']?.toString().toLowerCase().contains('token') ?? false),
              required: f['required'] == true,
              placeholder: f['placeholder']?.toString() ?? '',
              description: f['description']?.toString() ?? '',
              defaultValue: f['default']?.toString() ?? '',
              options: asStringList(f['options'] ?? f['enum']),
            ),
          )
          .where((f) => f.key.isNotEmpty)
          .toList(growable: false);

      final isActive =
          (m?['active'] == true) || (activeLower.isNotEmpty && activeLower == id);
      final isConfigured = m?['configured'] == true ||
          m?['is_configured'] == true ||
          isActive;
      final oauthConnected =
          m?['oauth_connected'] == true || m?['authenticated'] == true;
      return KernelMemoryProviderInfo(
        id: id,
        displayName: asNonEmptyString(m?['display_name']) ??
            asNonEmptyString(m?['title']) ??
            fallbackName,
        description: asNonEmptyString(m?['description']) ?? fallbackDesc,
        active: isActive,
        configured: isConfigured,
        supportsOAuth: m?['supports_oauth'] == true ||
            m?['oauth'] == true ||
            fallbackOAuth,
        oauthConnected: oauthConnected,
        statusLabel: asNonEmptyString(m?['status']) ??
            (isActive ? '已激活' : (isConfigured ? '已配置' : '未配置')),
        config: asJsonMap(m?['config']),
        schemaFields: fields,
      );
    }

    for (final c in _canonicalMemoryProviders) {
      seen.add(c.id);
      out.add(buildEntry(c.id, c.name, c.desc, c.oauth, byId[c.id]));
    }
    for (final entry in byId.entries) {
      if (seen.contains(entry.key)) continue;
      out.add(
        buildEntry(
          entry.key,
          entry.key,
          '外部记忆提供方插件',
          false,
          entry.value,
        ),
      );
    }
    return out;
  }

  // ===========================================================================
  // 2. KernelSkillsPort
  // ===========================================================================

  @override
  Future<List<KernelSkillEntry>> listInstalledSkills() async {
    final skills = await _client.skills.listSkills(profile: _profile);
    return skills
        .map(
          (s) => KernelSkillEntry(
            name: s.name,
            description: s.description,
            source: s.source,
            enabled: s.enabled,
            locked: s.locked,
            usageCount: asIntOrNull(
                  s.raw['usage_count'] ?? s.raw['invocations'] ?? s.raw['uses'],
                ) ??
                0,
            lastUsedAt: asNonEmptyString(s.raw['last_used_at']) ??
                asNonEmptyString(s.raw['last_used']) ??
                '',
            path: s.path,
            version: asNonEmptyString(s.raw['version']) ?? '',
          ),
        )
        .toList(growable: false);
  }

  @override
  Future<KernelSkillDocument> loadSkillDocument(String name) async {
    final res = await _client.skills.getSkill(name, profile: _profile);
    return KernelSkillDocument(
      name: asNonEmptyString(res['name']) ?? name,
      content: (res['content'] ?? res['skill_md'] ?? res['markdown'] ?? '')
          .toString(),
      description: res['description']?.toString() ?? '',
      path: res['path']?.toString() ?? '',
      files: asStringList(res['files']),
      enabled: res['disabled'] == true ? false : (res['enabled'] != false),
      locked: res['locked'] == true,
    );
  }

  @override
  Future<void> createSkill({
    required String name,
    required String content,
    String? description,
  }) async {
    await _client.skills.createSkill(
      <String, dynamic>{
        'name': name,
        'content': content,
        if (description != null && description.trim().isNotEmpty)
          'description': description.trim(),
      },
      profile: _profile,
    );
  }

  @override
  Future<void> saveSkillDocument(
    String name,
    String content, {
    String? description,
  }) async {
    await _client.skills.updateSkill(
      name,
      <String, dynamic>{
        'name': name,
        'content': content,
        if (description != null) 'description': description,
      },
      profile: _profile,
    );
  }

  @override
  Future<void> toggleSkill(String name, {required bool enabled}) async {
    await _client.skills.toggleSkill(name, enabled: enabled, profile: _profile);
  }

  @override
  Future<void> setSkillLock(String name, {required bool locked}) async {
    await _client.skills.setSkillLock(name, locked: locked, profile: _profile);
  }

  @override
  Future<void> reloadSkills() async {
    await _client.skills.reloadSkills(profile: _profile);
  }

  @override
  Future<List<KernelSkillHubSource>> listHubSources() async {
    List<Map<String, dynamic>> raw = const <Map<String, dynamic>>[];
    try {
      raw = await _client.skills.listHubSources();
    } catch (_) {}
    if (raw.isEmpty) {
      return _canonicalHubSources
          .map(
            (s) => KernelSkillHubSource(
              id: s.id,
              displayName: s.name,
              description: s.desc,
            ),
          )
          .toList(growable: false);
    }
    return raw.map((m) {
      final id = (m['id'] ?? m['name'] ?? '').toString();
      final canonical = _canonicalHubSources
          .where((s) => s.id == id)
          .firstOrNull;
      return KernelSkillHubSource(
        id: id,
        displayName: asNonEmptyString(m['display_name']) ??
            asNonEmptyString(m['label']) ??
            canonical?.name ??
            id,
        description: asNonEmptyString(m['description']) ??
            canonical?.desc ??
            '',
        count: asIntOrNull(m['count']),
      );
    }).toList(growable: false);
  }

  @override
  Future<List<KernelHubSkillEntry>> searchHub({
    String query = '',
    String? source,
  }) async {
    final q = query.trim();
    final list = (q.isEmpty && (source == null || source.isEmpty || source == 'official'))
        ? await _client.skills.listOfficialHubSkills().catchError(
              (_) => _client.skills.searchHub('', source: source),
            )
        : await _client.skills.searchHub(q, source: source);
    return list
        .map(
          (item) => KernelHubSkillEntry(
            identifier: item.identifier,
            name: item.name,
            source: item.source.isNotEmpty ? item.source : (source ?? 'official'),
            description: item.description,
            version: asNonEmptyString(item.raw['version']) ?? '',
            author: asNonEmptyString(item.raw['author']) ?? '',
            installed: item.installed,
            hasUpdate: item.raw['has_update'] == true ||
                item.raw['update_available'] == true,
            tags: asStringList(item.raw['tags']),
          ),
        )
        .toList(growable: false);
  }

  @override
  Future<KernelHubSkillPreview> previewHubSkill(
    String identifier, {
    String? source,
  }) async {
    final res = await _client.skills.previewHubSkill(identifier, source: source);
    return KernelHubSkillPreview(
      identifier: asNonEmptyString(res['identifier']) ?? identifier,
      name: asNonEmptyString(res['name']) ?? identifier,
      source: asNonEmptyString(res['source']) ?? source ?? '',
      description: res['description']?.toString() ?? '',
      skillMd: (res['skill_md'] ?? res['content'] ?? res['readme'] ?? '')
          .toString(),
      files: asStringList(res['files']),
    );
  }

  @override
  Future<KernelSkillScanReport> scanHubSkill(
    String identifier, {
    String? source,
  }) async {
    final scan = await _client.skills.scanHubSkill(identifier, source: source);
    final findings = scan.findings
        .map(
          (f) => KernelSkillScanFinding(
            severity:
                (f['severity'] ?? f['level'] ?? 'low').toString().toLowerCase(),
            title: (f['title'] ?? f['rule'] ?? f['message'] ?? '安全提示')
                .toString(),
            detail: (f['detail'] ?? f['description'] ?? f['message'] ?? '')
                .toString(),
            location: (f['location'] ?? f['file'] ?? f['path'] ?? '').toString(),
          ),
        )
        .toList(growable: false);
    final tier1Summary = asNonEmptyString(scan.tier1['summary']) ??
        asNonEmptyString(scan.tier1['verdict']) ??
        '';
    return KernelSkillScanReport(
      verdict: scan.verdict,
      policy: scan.policy,
      summary: asNonEmptyString(scan.raw['summary']) ??
          asNonEmptyString(scan.raw['message']) ??
          '',
      findings: findings,
      confirmationToken: asNonEmptyString(scan.raw['confirmation_token']) ??
          asNonEmptyString(scan.raw['token']),
      tier1Summary: tier1Summary,
    );
  }

  @override
  Future<String> installHubSkill(
    String identifier, {
    String? source,
    bool force = false,
    String? confirmationToken,
  }) async {
    final res = confirmationToken != null && confirmationToken.isNotEmpty
        ? await _client.skills.confirmHubInstall(
            confirmationToken,
            profile: _profile,
          )
        : await _client.skills.installHubSkill(
            identifier,
            source: source,
            force: force,
            profile: _profile,
          );
    return asNonEmptyString(res['message']) ??
        asNonEmptyString(res['status']) ??
        '安装成功';
  }

  @override
  Future<String> updateHubSkill(String name) async {
    final res = await _client.skills.updateHubSkill(name, profile: _profile);
    return asNonEmptyString(res['message']) ??
        asNonEmptyString(res['status']) ??
        '已更新至最新版本';
  }

  @override
  Future<String> uninstallHubSkill(String name) async {
    final res = await _client.skills.uninstallHubSkill(name, profile: _profile);
    return asNonEmptyString(res['message']) ??
        asNonEmptyString(res['status']) ??
        '已卸载';
  }

  @override
  Future<KernelCuratorStatus> loadCuratorStatus() async {
    final res = await _client.skills.getCuratorStatus(profile: _profile);
    return KernelCuratorStatus(
      paused: res['paused'] == true,
      running: res['running'] == true || res['status'] == 'running',
      lastRunAt: asNonEmptyString(res['last_run_at']) ?? '',
      nextRunAt: asNonEmptyString(res['next_run_at']) ?? '',
      totalNodes: asIntOrNull(res['total_nodes'] ?? res['nodes_count']) ?? 0,
      pendingRefinements:
          asIntOrNull(res['pending_refinements'] ?? res['pending']) ?? 0,
      summary: asNonEmptyString(res['summary']) ??
          asNonEmptyString(res['message']) ??
          '',
    );
  }

  @override
  Future<void> setCuratorPaused(bool paused) async {
    await _client.skills.setCuratorPaused(paused, profile: _profile);
  }

  @override
  Future<String> runCuratorNow() async {
    final res = await _client.skills.runCurator(profile: _profile);
    return asNonEmptyString(res['message']) ??
        asNonEmptyString(res['status']) ??
        '已触发后台自进化整理';
  }

  @override
  Future<List<KernelLearningNode>> listLearningNodes() async {
    final res = await _client.skills.getLearningGraph(profile: _profile);
    final rawNodes =
        asJsonMapList(res['nodes'] ?? res['frames'] ?? res['items'] ?? res['data']);
    return rawNodes.map(_parseLearningNode).toList(growable: false);
  }

  @override
  Future<KernelLearningNode> loadLearningNode(String nodeId) async {
    final res = await _client.skills.getLearningNode(nodeId, profile: _profile);
    final nodeMap = res['node'] is Map ? asJsonMap(res['node']) : res;
    return _parseLearningNode(nodeMap, fallbackId: nodeId);
  }

  @override
  Future<void> updateLearningNode(
    String nodeId, {
    String? title,
    String? summary,
    String? content,
    bool? archived,
  }) async {
    await _client.skills.updateLearningNode(
      nodeId,
      <String, dynamic>{
        if (title != null) 'title': title,
        if (summary != null) 'summary': summary,
        if (content != null) 'content': content,
        if (archived != null) 'archived': archived,
      },
      profile: _profile,
    );
  }

  @override
  Future<void> deleteLearningNode(String nodeId) async {
    await _client.skills.deleteLearningNode(nodeId, profile: _profile);
  }

  KernelLearningNode _parseLearningNode(
    Map<String, dynamic> m, {
    String fallbackId = '',
  }) {
    final id = (m['id'] ?? m['node_id'] ?? fallbackId).toString();
    return KernelLearningNode(
      id: id,
      title: (m['title'] ?? m['label'] ?? m['name'] ?? id).toString(),
      kind: (m['kind'] ?? m['type'] ?? 'insight').toString(),
      summary: (m['summary'] ?? m['description'] ?? '').toString(),
      content: (m['content'] ?? m['body'] ?? m['detail'] ?? '').toString(),
      archived: m['archived'] == true,
      updatedAt: asNonEmptyString(m['updated_at'] ?? m['created_at']) ?? '',
      tags: asStringList(m['tags']),
      relatedIds: asStringList(m['related_ids'] ?? m['links']),
    );
  }

  // ===========================================================================
  // 3. KernelProfilesPort
  // ===========================================================================

  @override
  Future<List<KernelRuntimeProfile>> listProfiles() async {
    final profiles = await _client.profiles.listProfiles();
    return profiles.map((p) {
      final disabledSkills = asStringList(p.raw['disabled_skills']);
      final enabledToolsets = asStringList(p.raw['enabled_toolsets']);
      final skillsCount =
          asIntOrNull(p.raw['skills_count']) ?? asStringList(p.raw['skills']).length;
      final toolsetsCount =
          asIntOrNull(p.raw['toolsets_count']) ?? enabledToolsets.length;
      return KernelRuntimeProfile(
        name: p.name,
        displayName: p.displayName.isNotEmpty ? p.displayName : p.name,
        description: p.description,
        model: p.model,
        provider: p.provider,
        isActive: p.isActive || (_profile != null && _profile == p.name),
        disabledSkills: disabledSkills,
        enabledToolsets: enabledToolsets,
        skillsCount: skillsCount,
        toolsetsCount: toolsetsCount,
        soulPreview: asNonEmptyString(p.raw['soul_preview']) ?? '',
      );
    }).toList(growable: false);
  }

  @override
  Future<void> switchProfile(String name) async {
    await _client.profiles.switchProfile(name);
    _setProfile(name);
  }

  @override
  Future<KernelRuntimeProfile> createProfile({
    required String name,
    String? displayName,
    String? description,
    String? model,
    String? provider,
  }) async {
    final created = await _client.profiles.createProfile(<String, dynamic>{
      'name': name,
      if (displayName != null && displayName.trim().isNotEmpty)
        'display_name': displayName.trim(),
      if (description != null && description.trim().isNotEmpty)
        'description': description.trim(),
      if (model != null && model.trim().isNotEmpty) 'model': model.trim(),
      if (provider != null && provider.trim().isNotEmpty)
        'provider': provider.trim(),
    });
    return KernelRuntimeProfile(
      name: created.name,
      displayName:
          created.displayName.isNotEmpty ? created.displayName : created.name,
      description: created.description,
      model: created.model,
      provider: created.provider,
      isActive: created.isActive,
    );
  }

  @override
  Future<String> loadProfileSoul(String name) async {
    final res = await _client.profiles.getSoul(name);
    return (res['content'] ?? res['soul'] ?? '').toString();
  }

  @override
  Future<void> saveProfileSoul(String name, String content) async {
    await _client.profiles.updateSoul(name, content);
  }

  @override
  Future<void> updateProfileConfig(
    String name, {
    String? displayName,
    String? description,
    String? model,
    String? provider,
    List<String>? disabledSkills,
  }) async {
    if (description != null) {
      try {
        await _client.profiles.updateDescription(name, description);
      } catch (_) {}
    }
    if (model != null && model.trim().isNotEmpty) {
      await _client.profiles.setProfileModel(
        name,
        model: model.trim(),
        provider: provider?.trim(),
      );
    }
    final patch = <String, dynamic>{
      if (displayName != null) 'display_name': displayName,
      if (description != null) 'description': description,
      if (disabledSkills != null) 'disabled_skills': disabledSkills,
    };
    if (patch.isNotEmpty) {
      await _client.profiles.updateProfile(name, patch);
    }
  }

  @override
  Future<String> autoDescribeProfile(String name) async {
    final res = await _client.profiles.describeAuto(name);
    return asNonEmptyString(res['description']) ??
        asNonEmptyString(res['summary']) ??
        '';
  }

  @override
  Future<Map<String, dynamic>> exportProfile(String name) =>
      _client.profiles.exportProfile(name);

  @override
  Future<List<KernelEnvSecretEntry>> listEnvSecrets() async {
    final entries = await _client.config.listEnv(profile: _profile);
    return entries
        .map(
          (e) => KernelEnvSecretEntry(
            key: e.key,
            isSet: e.isSet,
            redactedValue: e.redactedValue,
            provider: (e.provider != null && e.provider!.trim().isNotEmpty)
                ? e.provider!.trim()
                : '通用环境',
            channelManaged: e.channelManaged,
            description: asNonEmptyString(e.raw['description']) ?? '',
          ),
        )
        .toList(growable: false);
  }

  @override
  Future<KernelEnvRevealResult> revealEnvSecret(String key) async {
    final res = await _client.config.revealEnv(key, profile: _profile);
    return KernelEnvRevealResult(
      key: asNonEmptyString(res['key']) ?? key,
      value: (res['value'] ?? '').toString(),
      remainingQuota: asIntOrNull(res['remaining'] ?? res['remaining_quota']),
      windowSeconds: asIntOrNull(res['window_seconds']) ?? 30,
    );
  }

  @override
  Future<void> setEnvSecret(String key, String value) async {
    await _client.config.setEnv(key, value, profile: _profile);
  }

  @override
  Future<void> deleteEnvSecret(String key) async {
    await _client.config.deleteEnv(key, profile: _profile);
  }

  // ===========================================================================
  // 4. KernelSystemOpsPort
  // ===========================================================================

  @override
  Future<List<KernelToolsetEntry>> listToolsets() async {
    final res = await _client.tools
        .listToolsets(profile: _profile)
        .catchError((_) => const <String, dynamic>{});
    final raw = res['toolsets'] ?? res['items'] ?? res['data'];
    final out = <KernelToolsetEntry>[];
    if (raw is List) {
      for (final item in asJsonMapList(raw)) {
        final name = (item['name'] ?? item['id'] ?? '').toString();
        if (name.isEmpty) continue;
        // Real `hermes_cli/web_routers/tools.py` returns `label` and `configured`.
        out.add(
          KernelToolsetEntry(
            name: name,
            displayName: asNonEmptyString(item['label']) ??
                asNonEmptyString(item['display_name']) ??
                name,
            description: item['description']?.toString() ?? '',
            enabled: item['enabled'] == true,
            toolsCount: asIntOrNull(item['tools_count']) ??
                asStringList(item['tools']).length,
            needsSetup: item['needs_setup'] == true ||
                item['configured'] == false,
          ),
        );
      }
    } else if (raw is Map) {
      for (final entry in raw.entries) {
        final m = asJsonMap(entry.value);
        out.add(
          KernelToolsetEntry(
            name: entry.key.toString(),
            displayName: asNonEmptyString(m['label']) ??
                asNonEmptyString(m['display_name']) ??
                entry.key.toString(),
            description: m['description']?.toString() ?? '',
            enabled: m['enabled'] == true,
            toolsCount: asIntOrNull(m['tools_count']) ??
                asStringList(m['tools']).length,
            needsSetup: m['needs_setup'] == true || m['configured'] == false,
          ),
        );
      }
    }
    return out;
  }

  @override
  Future<void> toggleToolset(String name, {required bool enabled}) async {
    try {
      await _client.tools.toggleToolset(
        name,
        enabled: enabled,
        profile: _profile,
      );
    } on HermesException catch (e) {
      if (e.isNotFound) {
        await _client.tools.updateToolsets(
          <String, dynamic>{name: enabled},
          profile: _profile,
        );
        return;
      }
      rethrow;
    }
  }

  @override
  Future<List<KernelTerminalBackendStatus>> listTerminalBackends() async {
    final res = await _client.tools
        .listTerminalBackends(profile: _profile)
        .catchError((_) => const <String, dynamic>{});
    final activeId = (res['active'] ?? res['current'] ?? '').toString();
    final raw = asJsonMapList(res['backends'] ?? res['items'] ?? res['data']);
    final byId = <String, Map<String, dynamic>>{
      for (final m in raw)
        (m['id'] ?? m['name'] ?? '').toString().toLowerCase(): m,
    };
    final out = <KernelTerminalBackendStatus>[];
    final seen = <String>{};
    for (final c in _canonicalTerminalBackends) {
      seen.add(c.id);
      final m = byId[c.id];
      out.add(
        KernelTerminalBackendStatus(
          id: c.id,
          displayName: asNonEmptyString(m?['label']) ??
              asNonEmptyString(m?['display_name']) ??
              c.name,
          status: (m?['status'] ?? 'unavailable').toString().toLowerCase(),
          active: m?['active'] == true || activeId == c.id,
          detail: (m?['detail'] ?? m?['message'] ?? '').toString(),
        ),
      );
    }
    for (final entry in byId.entries) {
      if (entry.key.isEmpty || seen.contains(entry.key)) continue;
      final m = entry.value;
      out.add(
        KernelTerminalBackendStatus(
          id: entry.key,
          displayName: asNonEmptyString(m['label']) ??
              asNonEmptyString(m['display_name']) ??
              entry.key,
          status: (m['status'] ?? 'unavailable').toString().toLowerCase(),
          active: m['active'] == true || activeId == entry.key,
          detail: (m['detail'] ?? m['message'] ?? '').toString(),
        ),
      );
    }
    return out;
  }

  @override
  Future<void> selectTerminalBackend(String backendId) async {
    await _client.tools.setTerminalBackend(backendId, profile: _profile);
  }

  @override
  Future<({
    KernelLocalGpuHardware hardware,
    List<KernelLocalModelEntry> installed,
    List<KernelLocalModelJob> jobs,
  })> loadLocalComputeState() async {
    final results = await Future.wait<Object?>(<Future<Object?>>[
      _client.models
          .getLocalModelsHardware()
          .catchError((_) => const <String, dynamic>{}),
      _client.models
          .getLocalModelsStatus()
          .catchError((_) => const <String, dynamic>{}),
      _client.models
          .listLocalModels()
          .catchError((_) => const <String, dynamic>{}),
      _client.models
          .listLocalModelJobs()
          .catchError((_) => const <Map<String, dynamic>>[]),
    ]);
    final hw = results[0] as Map<String, dynamic>;
    final status = results[1] as Map<String, dynamic>;
    final listRes = results[2] as Map<String, dynamic>;
    final rawJobs = results[3] as List<Map<String, dynamic>>;

    int bytesToMb(Object? mbVal, Object? bytesVal) {
      final direct = asIntOrNull(mbVal);
      if (direct != null) return direct;
      final bytes = asIntOrNull(bytesVal);
      return bytes != null ? (bytes ~/ (1024 * 1024)) : 0;
    }

    final activeModelId = asNonEmptyString(
      status['active_model_id'] ??
          status['active_model'] ??
          listRes['active_model_id'],
    );
    final ramTotalMb = bytesToMb(hw['ram_total_mb'], hw['ram_total_bytes']);
    final ramAvailableMb =
        bytesToMb(hw['ram_available_mb'], hw['ram_available_bytes']);
    final ramUsedMb = asIntOrNull(hw['ram_used_mb']) ??
        (hw['ram_used_bytes'] != null
            ? bytesToMb(null, hw['ram_used_bytes'])
            : (ramTotalMb > 0 && ramAvailableMb > 0
                ? (ramTotalMb - ramAvailableMb).clamp(0, ramTotalMb)
                : 0));
    final hardware = KernelLocalGpuHardware(
      gpuName: asNonEmptyString(hw['gpu_name'] ?? hw['gpu'] ?? hw['device']) ??
          '未检测到独立 GPU',
      backend: asNonEmptyString(
            hw['backend'] ??
                status['runtime_backend'] ??
                hw['accelerator'],
          ) ??
          'CPU',
      vramTotalMb: bytesToMb(
        hw['vram_total_mb'] ?? hw['vram_mb'],
        hw['vram_total_bytes'],
      ),
      vramUsedMb: bytesToMb(hw['vram_used_mb'], hw['vram_used_bytes']),
      ramTotalMb: ramTotalMb,
      ramUsedMb: ramUsedMb,
      runtimeInstalled: status['runtime_installed'] == true ||
          status['installed'] == true ||
          hw['runtime_installed'] == true,
      serverRunning: status['server_running'] == true ||
          status['running'] == true,
      activeModelId: activeModelId,
      activeModelName: asNonEmptyString(status['active_model_name']) ??
          activeModelId,
    );

    final rawModels = asJsonMapList(
      listRes['models'] ?? listRes['installed'] ?? status['models'] ?? listRes['data'],
    );
    final installed = rawModels.map((m) {
      final id = (m['id'] ?? m['model_id'] ?? m['name'] ?? '').toString();
      return KernelLocalModelEntry(
        id: id,
        name: (m['display_name'] ?? m['name'] ?? id).toString(),
        filename: (m['filename'] ?? m['file'] ?? '').toString(),
        quantization: (m['quantization'] ?? m['quant'] ?? '').toString(),
        sizeBytes: asIntOrNull(m['size_bytes'] ?? m['size']) ?? 0,
        active: m['active'] == true ||
            (activeModelId != null && activeModelId == id),
        downloaded: m['downloaded'] != false,
        repoId: (m['repo_id'] ?? m['repo'] ?? '').toString(),
      );
    }).toList(growable: false);

    final jobs = rawJobs
        .map(
          (j) => KernelLocalModelJob(
            id: (j['id'] ?? j['job_id'] ?? '').toString(),
            modelId: (j['model_id'] ?? j['repo_id'] ?? j['name'] ?? '').toString(),
            filename: (j['filename'] ?? j['file'] ?? '').toString(),
            status: (j['status'] ?? 'downloading').toString().toLowerCase(),
            progress: (asDoubleOrNull(j['progress']) ?? 0.0).clamp(0.0, 1.0),
            detail: (j['detail'] ?? j['speed'] ?? j['error'] ?? '').toString(),
          ),
        )
        .toList(growable: false);

    return (hardware: hardware, installed: installed, jobs: jobs);
  }

  @override
  Future<List<KernelLocalModelEntry>> searchLocalModels(String query) async {
    final raw = await _client.models.searchLocalModels(query);
    return raw.map((m) {
      final id = (m['id'] ?? m['repo_id'] ?? m['name'] ?? '').toString();
      return KernelLocalModelEntry(
        id: id,
        name: (m['name'] ?? id).toString(),
        filename: (m['filename'] ?? m['default_file'] ?? '').toString(),
        quantization: (m['quantization'] ?? m['quant'] ?? '').toString(),
        sizeBytes: asIntOrNull(m['size_bytes'] ?? m['size']) ?? 0,
        active: false,
        downloaded: m['downloaded'] == true,
        repoId: (m['repo_id'] ?? id).toString(),
      );
    }).toList(growable: false);
  }

  @override
  Future<void> activateLocalModel(String modelId) async {
    await _client.models.activateLocalModel(modelId);
  }

  @override
  Future<void> ejectLocalModel() async {
    await _client.models.ejectLocalModel();
  }

  @override
  Future<void> downloadLocalModel(KernelLocalModelEntry model) async {
    await _client.models.downloadLocalModel(<String, dynamic>{
      'model_id': model.id,
      if (model.repoId.isNotEmpty) 'repo_id': model.repoId,
      if (model.filename.isNotEmpty) 'filename': model.filename,
    });
  }

  @override
  Future<void> pauseLocalModelDownload(String jobId) async {
    await _client.models.pauseLocalModelDownload(jobId);
  }

  @override
  Future<void> resumeLocalModelDownload(String jobId) async {
    await _client.models.resumeLocalModelDownload(jobId);
  }

  @override
  Future<void> deleteLocalModel(String modelId) async {
    await _client.models.deleteLocalModel(modelId);
  }

  @override
  Future<KernelSystemStats> loadSystemStats() async {
    final res = await _client.ops
        .getSystemStats()
        .catchError((_) => const <String, dynamic>{});
    final mem = asJsonMap(res['memory']);
    final cpu = res['cpu_percent'] ??
        asJsonMap(res['cpu'])['percent'] ??
        res['cpu'];
    // Real `hermes_cli/web_routers/ops.py` returns `memory.used` & `memory.total`
    // in BYTES (not MB) and `hermes_version` + `platform`/`system`.
    int resolveMb(Object? directMb, Object? bytesVal) {
      final direct = asIntOrNull(directMb);
      if (direct != null) return direct;
      final bytes = asIntOrNull(bytesVal);
      if (bytes == null) return 0;
      return bytes > 1000000 ? (bytes ~/ (1024 * 1024)) : bytes;
    }

    return KernelSystemStats(
      cpuPercent: (asDoubleOrNull(cpu) ?? 0.0).clamp(0.0, 100.0),
      memoryUsedMb: resolveMb(res['memory_used_mb'] ?? mem['used_mb'], mem['used']),
      memoryTotalMb:
          resolveMb(res['memory_total_mb'] ?? mem['total_mb'], mem['total']),
      uptimeSeconds: asIntOrNull(res['uptime_seconds'] ?? res['uptime']) ?? 0,
      hostname: asNonEmptyString(res['hostname']) ?? '',
      osLabel: asNonEmptyString(res['os'] ?? res['platform'] ?? res['system']) ?? '',
      version:
          asNonEmptyString(res['hermes_version'] ?? res['version']) ?? '',
    );
  }

  @override
  Future<List<KernelLogEntry>> loadLogs({
    int lines = 80,
    String? level,
    String? search,
  }) async {
    final res = await _client.ops
        .getLogs(
          lines: lines,
          level: level,
          search: search,
        )
        .catchError((_) => const <String, dynamic>{});
    final raw = res['entries'] ?? res['logs'] ?? res['lines'] ?? res['data'];
    final out = <KernelLogEntry>[];
    if (raw is List) {
      for (final item in raw) {
        if (item is Map) {
          final m = asJsonMap(item);
          out.add(
            KernelLogEntry(
              timestamp: (m['timestamp'] ?? m['ts'] ?? '').toString(),
              level: (m['level'] ?? 'INFO').toString().toUpperCase(),
              component: (m['component'] ?? m['source'] ?? '').toString(),
              message: (m['message'] ?? m['line'] ?? '').toString(),
            ),
          );
        } else if (item != null) {
          out.add(KernelLogEntry(message: item.toString()));
        }
      }
    }
    if (search != null && search.trim().isNotEmpty) {
      final q = search.trim().toLowerCase();
      return out
          .where(
            (e) =>
                e.message.toLowerCase().contains(q) ||
                e.component.toLowerCase().contains(q),
          )
          .toList(growable: false);
    }
    return out;
  }

  @override
  Future<KernelOpsReport> runDoctor() async {
    final res = await _client.ops.runDoctor();
    return _parseOpsReport('doctor', res);
  }

  @override
  Future<KernelOpsReport> runSecurityAudit() async {
    final res = await _client.ops.runSecurityAudit();
    return _parseOpsReport('security_audit', res);
  }

  KernelOpsReport _parseOpsReport(String kind, Map<String, dynamic> res) {
    final rawChecks = asJsonMapList(res['checks'] ?? res['findings'] ?? res['items']);
    final checks = rawChecks
        .map(
          (c) => KernelOpsCheckItem(
            name: (c['name'] ?? c['check'] ?? c['title'] ?? '检查项').toString(),
            status: (c['status'] ?? c['severity'] ?? 'ok').toString().toLowerCase(),
            message: (c['message'] ?? c['detail'] ?? '').toString(),
          ),
        )
        .toList(growable: false);
    final pid = res['pid'];
    final fallbackSummary = pid != null
        ? '已启动后台任务（PID $pid）'
        : (checks.isEmpty ? '诊断已完成' : '共完成 ${checks.length} 项检查');
    return KernelOpsReport(
      kind: kind,
      ok: res['ok'] != false &&
          !checks.any((c) => c.status == 'fail' || c.status == 'error' || c.status == 'critical'),
      summary: asNonEmptyString(res['summary'] ?? res['message']) ?? fallbackSummary,
      checks: checks,
      rawText: (res['output'] ?? res['raw'] ?? '').toString(),
    );
  }

  @override
  Future<KernelUpdateStatus> checkSelfUpdate() async {
    final res = await _client.ops.checkUpdate();
    return KernelUpdateStatus(
      currentVersion:
          asNonEmptyString(res['current_version'] ?? res['current']) ?? '',
      latestVersion:
          asNonEmptyString(res['latest_version'] ?? res['latest']) ?? '',
      updateAvailable: res['update_available'] == true ||
          res['available'] == true,
      channel: asNonEmptyString(res['channel']) ?? 'stable',
      activeWorkCount: asIntOrNull(res['active_work_count']) ?? 0,
      summary: asNonEmptyString(res['summary'] ?? res['message']) ?? '',
    );
  }

  // ===========================================================================
  // 5. KernelCronExtensionsPort
  // ===========================================================================

  @override
  Future<List<KernelCronDeliveryTarget>> listDeliveryTargets() async {
    final raw = await _client.cron.listDeliveryTargets(profile: _profile);
    return raw.map((m) {
      final id = (m['id'] ?? m['target'] ?? m['value'] ?? '').toString();
      return KernelCronDeliveryTarget(
        id: id,
        label: (m['label'] ?? m['name'] ?? id).toString(),
        kind: (m['kind'] ?? m['platform'] ?? 'local').toString(),
        detail: (m['detail'] ?? m['description'] ?? '').toString(),
      );
    }).where((t) => t.id.isNotEmpty).toList(growable: false);
  }

  @override
  Future<List<KernelCronBlueprint>> listBlueprints() async {
    final raw = await _client.cron
        .listBlueprints()
        .catchError((_) => const <Map<String, dynamic>>[]);
    return raw.map((m) {
      final id = (m['id'] ?? m['blueprint_id'] ?? m['name'] ?? '').toString();
      final prefill = asJsonMap(m['prefill']);
      final rawFields = asJsonMapList(m['fields'] ?? m['parameters'] ?? m['schema']);
      final fields = rawFields
          .map(
            (f) {
              final fKey = (f['key'] ?? f['name'] ?? '').toString();
              return KernelCronBlueprintField(
                key: fKey,
                label: (f['label'] ?? f['title'] ?? fKey).toString(),
                type: (f['type'] ?? 'string').toString(),
                required: f['required'] == true,
                defaultValue:
                    (f['default'] ?? prefill[fKey] ?? '').toString(),
                placeholder: f['placeholder']?.toString() ?? '',
                options: asStringList(f['options'] ?? f['enum']),
              );
            },
          )
          .where((f) => f.key.isNotEmpty)
          .toList(growable: false);
      return KernelCronBlueprint(
        id: id,
        name: (m['name'] ?? m['title'] ?? id).toString(),
        description: (m['description'] ?? '').toString(),
        schedule: (m['schedule'] ??
                m['default_schedule'] ??
                prefill['schedule'] ??
                '')
            .toString(),
        category: (m['category'] ?? '').toString(),
        fields: fields,
      );
    }).where((b) => b.id.isNotEmpty).toList(growable: false);
  }

  @override
  Future<Map<String, dynamic>> instantiateBlueprint(
    String blueprintId, {
    Map<String, dynamic>? overrides,
  }) =>
      _client.cron.instantiateBlueprint(
        blueprintId,
        overrides: overrides,
        profile: _profile,
      );

  @override
  Future<List<KernelCronInboxItem>> listInbox() async {
    final raw = await _client.cron
        .listInbox(profile: _profile)
        .catchError((_) => const <Map<String, dynamic>>[]);
    return raw.map((m) {
      // Real canonical `inbox.list` returns `{session_id, job_id, job_name,
      // delivered_at, preview, unread, running}`.
      final id = (m['session_id'] ?? m['id'] ?? m['item_id'] ?? '').toString();
      final isRead = m.containsKey('unread')
          ? m['unread'] != true
          : (m['read'] == true || m['is_read'] == true);
      return KernelCronInboxItem(
        id: id,
        jobId: (m['job_id'] ?? '').toString(),
        jobName: (m['job_name'] ?? m['source'] ?? '').toString(),
        title: (m['title'] ?? m['job_name'] ?? '定时任务产物').toString(),
        summary: (m['summary'] ?? m['preview'] ?? '').toString(),
        content: (m['content'] ?? m['output'] ?? m['body'] ?? m['preview'] ?? '')
            .toString(),
        createdAt: asNonEmptyString(
              m['delivered_at'] ?? m['created_at'] ?? m['timestamp'],
            ) ??
            '',
        read: isRead,
        status: m['running'] == true
            ? 'running'
            : (m['status'] ?? 'completed').toString(),
      );
    }).where((item) => item.id.isNotEmpty).toList(growable: false);
  }

  @override
  Future<void> markInboxRead(String itemId) async {
    await _client.cron.markInboxRead(itemId, profile: _profile);
  }
}
