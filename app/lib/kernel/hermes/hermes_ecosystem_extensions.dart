import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:hermes_client/hermes_client.dart';

import '../agent_kernel_port.dart';

/// Concrete Hermes Gateway implementation of the Milestone 4-B neutral ports:
/// - [KernelGatewayPort] (21 messaging platforms, pairing, webhooks, group chats)
/// - [KernelVoiceLivePort] (4 server-held realtime voice engines, streaming STT/TTS, wake word)
/// - [KernelRemoteScreenPort] (virtual screen observation, thumbnails, takeover lease)
/// - [KernelGitReviewPort] (full 22 `/api/git/*` review & PR routes + Linear issue preview)
class HermesEcosystemExtensions
    implements KernelGatewayPort, KernelVoiceLivePort {
  HermesEcosystemExtensions({
    required HermesClient client,
    required String? Function() activeProfileGetter,
  })  : _client = client,
        _getProfile = activeProfileGetter;

  final HermesClient _client;
  final String? Function() _getProfile;
  final Map<String, String> _pairingPlatformById = <String, String>{};
  final Map<String, String> _onboardingPlatformById = <String, String>{};

  late final KernelRemoteScreenPort remoteScreenPort =
      _HermesRemoteScreenPortImpl(
    client: _client,
    ensureGatewayConnected: _ensureGatewayConnected,
  );

  late final KernelGitReviewPort gitReviewPort = _HermesGitReviewPortImpl(
    client: _client,
    activeProfileGetter: _getProfile,
  );

  String? get _profile => _getProfile();

  // ---------------------------------------------------------------------------
  // Canonical 21 Messaging Platform Catalog (enriched by live backend state)
  // ---------------------------------------------------------------------------

  static const List<
      ({
        String id,
        String name,
        String category,
        String desc,
        bool onboarding,
        String onboardingKind,
      })> _canonicalPlatforms = [
    (
      id: 'telegram',
      name: 'Telegram',
      category: '即时通讯',
      desc: 'Bot Token 接入与双向流式交互',
      onboarding: true,
      onboardingKind: 'bot_token',
    ),
    (
      id: 'discord',
      name: 'Discord',
      category: '社区协作',
      desc: '服务器频道、线程与斜杠指令网关',
      onboarding: false,
      onboardingKind: '',
    ),
    (
      id: 'slack',
      name: 'Slack',
      category: '企业办公',
      desc: 'Socket Mode / App Token 工作区消息桥接',
      onboarding: false,
      onboardingKind: '',
    ),
    (
      id: 'whatsapp',
      name: 'WhatsApp',
      category: '即时通讯',
      desc: '扫码配对个人或团队 WhatsApp 设备',
      onboarding: true,
      onboardingKind: 'qr',
    ),
    (
      id: 'whatsapp_cloud',
      name: 'WhatsApp Cloud',
      category: '企业办公',
      desc: 'Meta 官方 Cloud API 商业消息通道',
      onboarding: false,
      onboardingKind: '',
    ),
    (
      id: 'signal',
      name: 'Signal',
      category: '隐私通信',
      desc: '端到端加密 Signal 账号与群组接入',
      onboarding: true,
      onboardingKind: 'qr',
    ),
    (
      id: 'matrix',
      name: 'Matrix',
      category: '开放协议',
      desc: '自托管 Homeserver 与加密房间同步',
      onboarding: false,
      onboardingKind: '',
    ),
    (
      id: 'mattermost',
      name: 'Mattermost',
      category: '企业办公',
      desc: '私有化团队协作频道与机器人推送',
      onboarding: false,
      onboardingKind: '',
    ),
    (
      id: 'teams',
      name: 'Microsoft Teams',
      category: '企业办公',
      desc: 'Teams 机器人与企业工作流卡片',
      onboarding: false,
      onboardingKind: '',
    ),
    (
      id: 'google_chat',
      name: 'Google Chat',
      category: '企业办公',
      desc: 'Workspace Spaces 群聊与异步通知',
      onboarding: false,
      onboardingKind: '',
    ),
    (
      id: 'line',
      name: 'LINE',
      category: '即时通讯',
      desc: 'LINE Messaging API 官方号接入',
      onboarding: false,
      onboardingKind: '',
    ),
    (
      id: 'irc',
      name: 'IRC',
      category: '开放协议',
      desc: '经典 IRC 频道常驻机器人监听',
      onboarding: false,
      onboardingKind: '',
    ),
    (
      id: 'email',
      name: 'Email',
      category: '邮件通知',
      desc: 'IMAP/SMTP 双向邮件收发与摘要回复',
      onboarding: false,
      onboardingKind: '',
    ),
    (
      id: 'sms',
      name: 'SMS',
      category: '移动通信',
      desc: '短信网关告警与轻指令回复',
      onboarding: false,
      onboardingKind: '',
    ),
    (
      id: 'bluebubbles',
      name: 'BlueBubbles',
      category: '即时通讯',
      desc: 'macOS iMessage 桥接与富媒体同步',
      onboarding: false,
      onboardingKind: '',
    ),
    (
      id: 'ntfy',
      name: 'ntfy',
      category: '通知推送',
      desc: '轻量级自托管主题推送通道',
      onboarding: false,
      onboardingKind: '',
    ),
    (
      id: 'simplex',
      name: 'SimpleX',
      category: '隐私通信',
      desc: '无用户标识高隐私中继通信协议',
      onboarding: false,
      onboardingKind: '',
    ),
    (
      id: 'photon',
      name: 'Photon',
      category: '即时通讯',
      desc: '高速轻客户端消息桥接通道',
      onboarding: false,
      onboardingKind: '',
    ),
    (
      id: 'buzz',
      name: 'Buzz',
      category: '社区协作',
      desc: '团队实时广播与频道聚合网关',
      onboarding: false,
      onboardingKind: '',
    ),
    (
      id: 'raft',
      name: 'Raft',
      category: '开放协议',
      desc: '分布式节点消息路由与共识通道',
      onboarding: false,
      onboardingKind: '',
    ),
    (
      id: 'a2a',
      name: 'A2A Protocol',
      category: '智能体互联',
      desc: 'Agent-to-Agent 标准跨智能体任务转发',
      onboarding: false,
      onboardingKind: '',
    ),
  ];

  static const List<
      ({
        String id,
        String name,
        String protocol,
        String desc,
        String defaultModel,
        String defaultVoice,
      })> _canonicalVoiceEngines = [
    (
      id: 'gpt-live',
      name: 'GPT-Live',
      protocol: 'WebRTC SDP',
      desc: '超低延迟双工 WebRTC 实时语音对话',
      defaultModel: 'gpt-realtime',
      defaultVoice: 'alloy',
    ),
    (
      id: 'gemini-live',
      name: 'Gemini Live',
      protocol: 'Bidi Ephemeral Token',
      desc: '多模态双向流式实时语音引擎',
      defaultModel: 'gemini-2.5-flash-native-audio',
      defaultVoice: 'Aoede',
    ),
    (
      id: 'grok-voice',
      name: 'Grok Voice',
      protocol: 'Realtime WS',
      desc: '快速响应自然语调实时语音通道',
      defaultModel: 'grok-voice-live',
      defaultVoice: 'Ara',
    ),
    (
      id: 'elevenlabs-realtime',
      name: 'ElevenLabs Realtime',
      protocol: 'Signed WS',
      desc: '高拟真定制音色实时对话流',
      defaultModel: 'eleven_flash_v2_5',
      defaultVoice: 'Rachel',
    ),
  ];

  // ===========================================================================
  // 1. KernelGatewayPort
  // ===========================================================================

  @override
  Future<List<KernelMessagingPlatform>> listPlatforms() async {
    List<HermesMessagingPlatform> raw;
    try {
      raw = await _client.messaging.listMessagingPlatforms(profile: _profile);
    } on HermesException catch (e) {
      if (e.isNotFound) {
        raw = await _client.messaging.listPlatforms(profile: _profile);
      } else {
        rethrow;
      }
    }

    final byId = <String, HermesMessagingPlatform>{
      for (final p in raw) p.id.trim().toLowerCase(): p,
    };
    final out = <KernelMessagingPlatform>[];
    final seen = <String>{};

    KernelMessagingPlatform buildEntry({
      required String id,
      required String fallbackName,
      required String fallbackCategory,
      required String fallbackDesc,
      required bool fallbackOnboarding,
      required String fallbackOnboardingKind,
      HermesMessagingPlatform? live,
    }) {
      final rawMap = live?.raw ?? const <String, dynamic>{};
      final rawFields = asJsonMapList(rawMap['fields'] ?? rawMap['schema']);
      final fields = rawFields
          .map(
            (f) => KernelMessagingPlatformField(
              key: (f['key'] ?? f['name'] ?? '').toString(),
              label: (f['label'] ?? f['title'] ?? f['key'] ?? '').toString(),
              secret: f['secret'] == true ||
                  (f['key']?.toString().toLowerCase().contains('token') ??
                      false) ||
                  (f['key']?.toString().toLowerCase().contains('secret') ??
                      false) ||
                  (f['key']?.toString().toLowerCase().contains('password') ??
                      false),
              required: f['required'] == true,
              placeholder: f['placeholder']?.toString() ?? '',
              description: f['description']?.toString() ?? '',
            ),
          )
          .where((f) => f.key.isNotEmpty)
          .toList(growable: false);

      final rawState =
          (rawMap['status'] ?? rawMap['state'] ?? rawMap['gateway_state'] ?? '')
              .toString()
              .trim()
              .toLowerCase();
      final connected = live?.connected == true ||
          rawState == 'connected' ||
          rawState == 'online' ||
          rawState == 'running';
      final enabled = live?.enabled == true || connected;
      final configured =
          rawMap['configured'] == true || rawMap['is_configured'] == true || connected;
      final status = rawState.isNotEmpty
          ? rawState
          : (connected
              ? 'connected'
              : (configured
                  ? 'configured'
                  : (enabled ? 'pending' : 'disabled')));

      return KernelMessagingPlatform(
        id: id,
        displayName: (live != null && live.name.trim().isNotEmpty)
            ? live.name.trim()
            : fallbackName,
        category: asNonEmptyString(rawMap['category']) ?? fallbackCategory,
        description: asNonEmptyString(rawMap['description']) ?? fallbackDesc,
        enabled: enabled,
        configured: configured,
        connected: connected,
        status: status,
        statusDetail: asNonEmptyString(
              rawMap['status_detail'] ?? rawMap['detail'] ?? rawMap['account'],
            ) ??
            '',
        supportsOnboarding:
            rawMap['supports_onboarding'] == true || fallbackOnboarding,
        onboardingKind:
            asNonEmptyString(rawMap['onboarding_kind']) ?? fallbackOnboardingKind,
        config: asJsonMap(rawMap['config']),
        fields: fields,
      );
    }

    for (final c in _canonicalPlatforms) {
      seen.add(c.id);
      out.add(
        buildEntry(
          id: c.id,
          fallbackName: c.name,
          fallbackCategory: c.category,
          fallbackDesc: c.desc,
          fallbackOnboarding: c.onboarding,
          fallbackOnboardingKind: c.onboardingKind,
          live: byId[c.id],
        ),
      );
    }
    for (final entry in byId.entries) {
      if (entry.key.isEmpty || seen.contains(entry.key)) continue;
      out.add(
        buildEntry(
          id: entry.key,
          fallbackName: entry.value.name,
          fallbackCategory: '扩展渠道',
          fallbackDesc: '自定义消息平台插件',
          fallbackOnboarding: false,
          fallbackOnboardingKind: '',
          live: entry.value,
        ),
      );
    }
    return out;
  }

  @override
  Future<String> getPlatformsSignature() async {
    try {
      final res = await _client.messaging
          .getMessagingPlatformsSignature(profile: _profile);
      return (res['signature'] ?? res['etag'] ?? res['hash'] ?? '').toString();
    } catch (_) {
      return '';
    }
  }

  @override
  Future<void> savePlatformConfig(
    String platformId,
    Map<String, dynamic> config,
  ) async {
    try {
      await _client.messaging.updateMessagingPlatform(
        platformId,
        config,
        profile: _profile,
      );
    } on HermesException catch (e) {
      if (e.isNotFound) {
        await _client.messaging.updatePlatform(
          platformId,
          config,
          profile: _profile,
        );
        return;
      }
      rethrow;
    }
  }

  @override
  Future<KernelPlatformTestResult> testPlatform(String platformId) async {
    Map<String, dynamic> res;
    try {
      res = await _client.messaging.testMessagingPlatform(
        platformId,
        profile: _profile,
      );
    } on HermesException catch (e) {
      if (e.isNotFound) {
        res = await _client.messaging.testPlatform(
          platformId,
          profile: _profile,
        );
      } else {
        rethrow;
      }
    }
    return KernelPlatformTestResult(
      ok: res['ok'] != false && res['connected'] != false,
      message: asNonEmptyString(res['message'] ?? res['detail'] ?? res['status']) ??
          '连通测试完成',
      latencyMs: asIntOrNull(res['latency_ms'] ?? res['latency']),
      botIdentity:
          asNonEmptyString(res['bot_username'] ?? res['identity'] ?? res['account']) ??
              '',
    );
  }

  @override
  Future<KernelPlatformOnboardingSession> startPlatformOnboarding(
    String platformId, {
    Map<String, dynamic>? params,
  }) async {
    final res = await _client.messaging.startPlatformOnboarding(
      platformId,
      params: params,
      profile: _profile,
    );
    final session = _parseOnboardingSession(res, fallbackPlatformId: platformId);
    if (session.id.isNotEmpty) {
      _onboardingPlatformById[session.id] = platformId;
    }
    return session;
  }

  @override
  Future<KernelPlatformOnboardingSession> pollPlatformOnboarding(
    String onboardingId,
  ) async {
    final platformId = _onboardingPlatformById[onboardingId];
    final res = await _client.messaging.getPlatformOnboarding(
      onboardingId,
      platformId: platformId ?? 'telegram',
      profile: _profile,
    );
    return _parseOnboardingSession(
      res,
      fallbackId: onboardingId,
      fallbackPlatformId: platformId ?? '',
    );
  }

  @override
  Future<KernelPlatformOnboardingSession> applyPlatformOnboarding(
    String onboardingId, {
    Map<String, dynamic>? params,
  }) async {
    final platformId = _onboardingPlatformById[onboardingId];
    final res = await _client.messaging.applyPlatformOnboarding(
      onboardingId,
      platformId: platformId ?? 'telegram',
      params: params,
      profile: _profile,
    );
    return _parseOnboardingSession(
      res,
      fallbackId: onboardingId,
      fallbackPlatformId: platformId ?? '',
    );
  }

  @override
  Future<void> cancelPlatformOnboarding(String onboardingId) async {
    final platformId = _onboardingPlatformById.remove(onboardingId);
    await _client.messaging.cancelPlatformOnboarding(
      onboardingId,
      platformId: platformId ?? 'telegram',
      profile: _profile,
    );
  }

  KernelPlatformOnboardingSession _parseOnboardingSession(
    Map<String, dynamic> res, {
    String fallbackId = '',
    String fallbackPlatformId = '',
  }) {
    final m = res['session'] is Map ? asJsonMap(res['session']) : res;
    return KernelPlatformOnboardingSession(
      id: (m['id'] ?? m['onboarding_id'] ?? fallbackId).toString(),
      platformId: (m['platform'] ?? m['platform_id'] ?? fallbackPlatformId)
          .toString(),
      status: (m['status'] ?? 'pending').toString().toLowerCase(),
      stepTitle: asNonEmptyString(m['step_title'] ?? m['title']) ?? '',
      instructions: asNonEmptyString(m['instructions'] ?? m['message']) ?? '',
      qrPayload: asNonEmptyString(m['qr_payload'] ?? m['qr'] ?? m['qr_text']) ??
          '',
      qrImageBase64: asNonEmptyString(m['qr_image_base64'] ?? m['qr_png']) ?? '',
      pairingCode: asNonEmptyString(m['pairing_code'] ?? m['code']) ?? '',
      botUsername: asNonEmptyString(m['bot_username'] ?? m['username']) ?? '',
      canApply: m['can_apply'] == true ||
          m['ready'] == true ||
          m['status'] == 'ready',
      error: asNonEmptyString(m['error']) ?? '',
    );
  }

  @override
  Future<KernelPairingSnapshot> loadPairings() async {
    final res = await _client.messaging.listPairings(profile: _profile);
    KernelPairingEntry parseEntry(
      Map<String, dynamic> m,
      String fallbackStatus,
    ) {
      final code = (m['code'] ?? m['pairing_code'] ?? m['id'] ?? '').toString();
      final id = (m['request_id'] ?? m['user_id'] ?? m['id'] ?? code).toString();
      final platform = (m['platform'] ?? m['channel'] ?? 'unknown').toString();
      if (platform != 'unknown') {
        if (code.isNotEmpty) _pairingPlatformById[code] = platform;
        if (id.isNotEmpty) _pairingPlatformById[id] = platform;
      }
      return KernelPairingEntry(
        id: id,
        code: code,
        platform: platform,
        userLabel: asNonEmptyString(
              m['user_name'] ?? m['username'] ?? m['sender'] ?? m['user_id'],
            ) ??
            '未知用户',
        deviceLabel:
            asNonEmptyString(m['device'] ?? m['device_name'] ?? m['chat_title']) ??
                '',
        status: (m['status'] ?? fallbackStatus).toString().toLowerCase(),
        createdAt: asNonEmptyString(m['created_at'] ?? m['requested_at']) ?? '',
        approvedAt: asNonEmptyString(m['approved_at']) ?? '',
      );
    }

    final pending = asJsonMapList(res['pending'] ?? res['requests'])
        .map((m) => parseEntry(m, 'pending'))
        .toList(growable: false);
    final approved = asJsonMapList(res['approved'] ?? res['paired'] ?? res['devices'])
        .map((m) => parseEntry(m, 'approved'))
        .toList(growable: false);
    return KernelPairingSnapshot(pending: pending, approved: approved);
  }

  @override
  Future<void> approvePairing(String codeOrId) async {
    await _client.messaging.approvePairing(
      codeOrId,
      platform: _pairingPlatformById[codeOrId],
      profile: _profile,
    );
  }

  @override
  Future<void> revokePairing(String codeOrId) async {
    final platform = _pairingPlatformById[codeOrId];
    try {
      await _client.messaging.revokePairing(
        codeOrId,
        platform: platform,
        profile: _profile,
      );
    } on HermesException catch (e) {
      if (e.isNotFound) {
        await _client.messaging.rejectPairing(
          codeOrId,
          platform: platform,
          profile: _profile,
        );
        return;
      }
      rethrow;
    }
  }

  @override
  Future<void> clearPendingPairings() async {
    await _client.messaging.clearPendingPairings(profile: _profile);
  }

  @override
  Future<({bool globalEnabled, List<KernelWebhookEntry> webhooks})>
      listWebhooks() async {
    final json = await _client.transport.requestJson(
      'GET',
      '/api/webhooks',
      query: _profile != null && _profile!.isNotEmpty
          ? <String, String>{'profile': _profile!}
          : null,
    );
    final list = asJsonMapList(
      json['subscriptions'] ?? json['webhooks'] ?? json['items'] ?? json['data'],
    )
        .map(
          (m) => KernelWebhookEntry(
            name: (m['name'] ?? m['id'] ?? '').toString(),
            displayName: asNonEmptyString(m['display_name'] ?? m['title']) ??
                (m['name'] ?? m['id'] ?? '').toString(),
            path: asNonEmptyString(m['path'] ?? m['url'] ?? m['route']) ?? '',
            description: (m['description'] ?? '').toString(),
            enabled: m['enabled'] == true,
            events: asStringList(m['events']),
            lastTriggeredAt:
                asNonEmptyString(m['last_triggered_at'] ?? m['last_seen']) ?? '',
          ),
        )
        .where((w) => w.name.isNotEmpty)
        .toList(growable: false);
    final globalEnabled = json.containsKey('enabled')
        ? json['enabled'] == true
        : (json.containsKey('global_enabled')
            ? json['global_enabled'] == true
            : list.any((w) => w.enabled));
    return (globalEnabled: globalEnabled, webhooks: list);
  }

  @override
  Future<void> setWebhooksGlobalEnabled(bool enabled) async {
    await _client.messaging.setWebhooksEnabled(enabled, profile: _profile);
  }

  @override
  Future<void> setWebhookEnabled(String name, {required bool enabled}) async {
    await _client.messaging.setWebhookEnabled(
      name,
      enabled: enabled,
      profile: _profile,
    );
  }

  Future<void> _ensureGatewayConnected() async {
    if (_client.gateway.phase != HermesConnectionPhase.connected) {
      await _client.gateway.connect();
    }
  }

  List<KernelGroupMember> _parseGroupMembers(Object? raw) {
    if (raw is! List) return const <KernelGroupMember>[];
    final out = <KernelGroupMember>[];
    for (final item in raw) {
      if (item is String && item.trim().isNotEmpty) {
        final clean = item.trim();
        final isRemote = clean.contains('@') || clean.contains(':');
        out.add(
          KernelGroupMember(
            id: clean,
            displayName: clean,
            isRemote: isRemote,
          ),
        );
      } else if (item is Map) {
        final m = asJsonMap(item);
        final id = (m['id'] ?? m['profile'] ?? m['handle'] ?? m['name'] ?? '')
            .toString()
            .trim();
        if (id.isEmpty) continue;
        final host = asNonEmptyString(m['host'] ?? m['machine'] ?? m['peer']) ?? '';
        out.add(
          KernelGroupMember(
            id: id,
            displayName: asNonEmptyString(m['display_name'] ?? m['name']) ?? id,
            role: asNonEmptyString(m['role']) ?? '',
            hostLabel: host,
            isRemote: m['remote'] == true || m['is_remote'] == true || host.isNotEmpty,
            online: m['online'] != false,
          ),
        );
      }
    }
    return out;
  }

  KernelGroupChatSummary _parseGroupSummary(Map<String, dynamic> m) {
    final members = _parseGroupMembers(m['members'] ?? m['participants']);
    return KernelGroupChatSummary(
      roomId: (m['room_id'] ?? m['id'] ?? '').toString(),
      name: (m['name'] ?? m['title'] ?? m['room_id'] ?? '未命名群聊').toString(),
      goal: (m['goal'] ?? m['topic'] ?? m['shared_goal'] ?? '').toString(),
      status: (m['status'] ?? m['state'] ?? 'idle').toString().toLowerCase(),
      members: members,
      messageCount: asIntOrNull(m['message_count'] ?? m['messages_count']) ?? 0,
      pendingApprovalsCount:
          asIntOrNull(m['pending_approvals_count'] ?? m['pending_approvals']) ??
              asJsonMapList(m['approvals']).length,
      lastSeq: asIntOrNull(m['last_seq'] ?? m['seq']) ?? 0,
      updatedAt: asNonEmptyString(m['updated_at'] ?? m['last_activity']) ?? '',
      hasRemotePeers:
          m['has_remote_peers'] == true || members.any((mem) => mem.isRemote),
    );
  }

  @override
  Future<List<KernelGroupChatSummary>> listGroupChats({
    bool includeAll = true,
  }) async {
    await _ensureGatewayConnected();
    Map<String, dynamic> res;
    if (includeAll) {
      try {
        res = await _client.messaging.callGroupRpc('groups.list_all');
      } catch (_) {
        res = await _client.messaging.callGroupRpc('groups.list');
      }
    } else {
      res = await _client.messaging.callGroupRpc('groups.list');
    }
    final raw = asJsonMapList(res['groups'] ?? res['rooms'] ?? res['data']);
    return raw.map(_parseGroupSummary).where((g) => g.roomId.isNotEmpty).toList(
          growable: false,
        );
  }

  @override
  Future<KernelGroupChatSummary> createGroupChat({
    required String name,
    required List<String> members,
    String? goal,
    String? notes,
  }) async {
    await _ensureGatewayConnected();
    final res = await _client.messaging.callGroupRpc(
      'groups.create',
      <String, dynamic>{
        'name': name,
        'members': members,
        if (goal != null && goal.trim().isNotEmpty) 'goal': goal.trim(),
        if (goal != null && goal.trim().isNotEmpty) 'topic': goal.trim(),
        if (notes != null && notes.trim().isNotEmpty) 'notes': notes.trim(),
      },
    );
    final map = res['group'] is Map
        ? asJsonMap(res['group'])
        : (res['room'] is Map ? asJsonMap(res['room']) : res);
    return _parseGroupSummary(map);
  }

  @override
  Future<KernelGroupChatState> loadGroupState(String roomId) async {
    await _ensureGatewayConnected();
    final res = await _client.messaging.getGroupStateRpc(roomId);
    final m = res['state'] is Map
        ? asJsonMap(res['state'])
        : (res['room'] is Map ? asJsonMap(res['room']) : res);
    final rawApprovals = asJsonMapList(
      m['pending_approvals'] ?? m['approvals'] ?? res['pending_approvals'],
    );
    final approvals = rawApprovals
        .map(
          (a) => KernelGroupApprovalItem(
            id: (a['approval_id'] ?? a['request_id'] ?? a['id'] ?? '')
                .toString(),
            command: (a['command'] ?? a['tool'] ?? a['action'] ?? '').toString(),
            agentName: (a['agent'] ?? a['member'] ?? a['sender'] ?? '智能体')
                .toString(),
            summary: (a['summary'] ?? a['description'] ?? a['why'] ?? '')
                .toString(),
            risk: (a['risk'] ?? 'medium').toString().toLowerCase(),
            allowSession: a['allow_session'] != false,
            createdAt: asNonEmptyString(a['created_at']) ?? '',
          ),
        )
        .where((a) => a.id.isNotEmpty)
        .toList(growable: false);
    final ctx = asJsonMap(m['context']);
    final status = (m['status'] ?? 'idle').toString().toLowerCase();
    return KernelGroupChatState(
      roomId: (m['room_id'] ?? roomId).toString(),
      name: (m['name'] ?? m['title'] ?? roomId).toString(),
      goal: (m['goal'] ?? ctx['goal'] ?? m['topic'] ?? '').toString(),
      notes: (m['notes'] ?? ctx['notes'] ?? '').toString(),
      status: status,
      pausedReason: asNonEmptyString(m['paused_reason'] ?? m['reason']) ?? '',
      members: _parseGroupMembers(m['members'] ?? m['participants']),
      pendingApprovals: approvals,
      lastSeq: asIntOrNull(m['last_seq'] ?? m['seq']) ?? 0,
      canContinue: m['can_continue'] == true || status == 'paused',
    );
  }

  @override
  Future<({List<KernelGroupMessage> messages, int lastSeq})> loadGroupLog(
    String roomId, {
    int? sinceSeq,
    int? limit,
  }) async {
    await _ensureGatewayConnected();
    final res = await _client.messaging.getGroupLogRpc(
      roomId,
      sinceSeq: sinceSeq,
      limit: limit,
    );
    final raw = asJsonMapList(
      res['events'] ?? res['messages'] ?? res['entries'] ?? res['log'],
    );
    var maxSeq = asIntOrNull(res['last_seq'] ?? res['seq']) ?? (sinceSeq ?? 0);
    final msgs = <KernelGroupMessage>[];
    for (final m in raw) {
      final seq = asIntOrNull(m['seq']) ?? (maxSeq + 1);
      if (seq > maxSeq) maxSeq = seq;
      // Real `groups.log` emits canonical events with nested `actor` and `payload`.
      final actor = m['actor'] is Map ? asJsonMap(m['actor']) : const <String, dynamic>{};
      final payload =
          m['payload'] is Map ? asJsonMap(m['payload']) : const <String, dynamic>{};
      final text = (payload['text'] ??
              payload['message'] ??
              m['text'] ??
              m['content'] ??
              m['body'] ??
              '')
          .toString();
      if (text.isEmpty && m['kind'] != null && !m['kind'].toString().startsWith('message')) {
        continue;
      }
      final kind = (m['kind'] ?? '').toString().toLowerCase();
      final senderKind = (m['sender_kind'] ??
              actor['kind'] ??
              m['role'] ??
              (kind == 'message.user' ? 'user' : 'agent'))
          .toString()
          .toLowerCase();
      msgs.add(
        KernelGroupMessage(
          seq: seq,
          senderId: (m['sender_id'] ??
                  actor['id'] ??
                  actor['profile'] ??
                  m['sender'] ??
                  m['author'] ??
                  'agent')
              .toString(),
          senderName: (m['sender_name'] ??
                  actor['display_name'] ??
                  actor['profile'] ??
                  m['sender'] ??
                  m['author'] ??
                  '智能体')
              .toString(),
          text: text,
          senderKind: senderKind,
          hostLabel: asNonEmptyString(
                m['host'] ?? actor['host'] ?? m['machine'],
              ) ??
              '',
          timestamp: asNonEmptyString(m['timestamp'] ?? m['created_at']) ?? '',
          mentions: asStringList(payload['mentions'] ?? m['mentions']),
        ),
      );
    }
    return (messages: msgs, lastSeq: maxSeq);
  }

  @override
  Future<void> sendGroupMessage(String roomId, String text) async {
    await _ensureGatewayConnected();
    await _client.messaging.sendGroupMessageRpc(roomId, text);
  }

  @override
  Future<void> approveGroupAction(
    String roomId,
    String approvalId, {
    required String choice,
    String? reason,
  }) async {
    await _ensureGatewayConnected();
    await _client.messaging.approveGroupRpc(
      roomId,
      approvalId,
      choice: choice,
      reason: reason,
    );
  }

  @override
  Future<void> stopGroupChat(String roomId) async {
    await _ensureGatewayConnected();
    await _client.messaging.stopGroupRpc(roomId);
  }

  @override
  Future<void> continueGroupChat(String roomId) async {
    await _ensureGatewayConnected();
    await _client.messaging.continueGroupRpc(roomId);
  }

  @override
  Future<void> retryGroupChat(String roomId) async {
    await _ensureGatewayConnected();
    await _client.messaging.retryGroupRpc(roomId);
  }

  @override
  Future<void> discardGroupChat(String roomId) async {
    await _ensureGatewayConnected();
    await _client.messaging.discardGroupRpc(roomId);
  }

  @override
  Future<void> renameGroupChat(String roomId, String name) async {
    await _ensureGatewayConnected();
    await _client.messaging.renameGroupRpc(roomId, name);
  }

  @override
  Future<void> disbandGroupChat(String roomId) async {
    await _ensureGatewayConnected();
    await _client.messaging.disbandGroupRpc(roomId);
  }

  @override
  Future<void> updateGroupContext(
    String roomId, {
    String? goal,
    String? notes,
  }) async {
    await _ensureGatewayConnected();
    await _client.messaging.updateGroupContextRpc(
      roomId,
      goal: goal,
      notes: notes,
    );
  }

  @override
  Future<void> updateGroupMembers(String roomId, List<String> members) async {
    await _ensureGatewayConnected();
    await _client.messaging.updateGroupMembersRpc(roomId, members);
  }

  // ===========================================================================
  // 2. KernelVoiceLivePort
  // ===========================================================================

  @override
  Future<KernelVoiceConfig> loadVoiceConfig() async {
    final res = await _client.chat
        .getVoiceConfig(profile: _profile)
        .catchError((_) => const <String, dynamic>{});
    // Real `hermes_cli/web_routers/audio.py` returns
    // `{ok, stt: {mode, provider, ...}, tts: {mode, provider, voice, ...}}`.
    final sttMap = res['stt'] is Map ? asJsonMap(res['stt']) : const <String, dynamic>{};
    final ttsMap = res['tts'] is Map ? asJsonMap(res['tts']) : const <String, dynamic>{};
    final mode = (res['mode'] ?? sttMap['mode'] ?? 'relay').toString().toLowerCase();
    final sttProvider = asNonEmptyString(
          res['stt_provider'] ??
              sttMap['provider'] ??
              (res['stt'] is String ? res['stt'] : null),
        ) ??
        '内置流式 STT';
    final ttsProvider = asNonEmptyString(
          res['tts_provider'] ??
              ttsMap['provider'] ??
              (res['tts'] is String ? res['tts'] : null),
        ) ??
        '内置流式 TTS';
    return KernelVoiceConfig(
      mode: mode,
      serverHeldKeys: res['server_held_keys'] != false,
      lanDirectAvailable: res['lan_direct_available'] == true ||
          res['client_direct_voice'] == true ||
          mode == 'direct',
      sttProvider: sttProvider,
      ttsProvider: ttsProvider,
      defaultEngine:
          asNonEmptyString(res['default_engine'] ?? res['engine']) ?? 'gpt-live',
      defaultVoice: asNonEmptyString(
            res['default_voice'] ?? res['voice'] ?? ttsMap['voice'],
          ) ??
          '',
      sampleRate: asIntOrNull(res['sample_rate'] ?? sttMap['sample_rate']) ?? 16000,
    );
  }

  @override
  Future<KernelVoiceLiveStatus> loadVoiceLiveStatus() async {
    final res = await _client.chat.getVoiceLiveStatus(profile: _profile);
    final rawEngines = res['engines'];
    final byId = <String, Map<String, dynamic>>{};
    if (rawEngines is List) {
      for (final item in asJsonMapList(rawEngines)) {
        final id = (item['id'] ?? item['engine'] ?? item['name'] ?? '')
            .toString()
            .toLowerCase();
        if (id.isNotEmpty) byId[id] = item;
      }
    } else if (rawEngines is Map) {
      for (final entry in rawEngines.entries) {
        final id = entry.key.toString().toLowerCase();
        byId[id] = entry.value is Map
            ? asJsonMap(entry.value)
            : <String, dynamic>{'available': entry.value == true};
      }
    }

    final engines = <KernelVoiceLiveEngineInfo>[];
    for (final c in _canonicalVoiceEngines) {
      final m = byId[c.id];
      final available = m?['available'] == true || m?['configured'] == true;
      engines.add(
        KernelVoiceLiveEngineInfo(
          id: c.id,
          displayName: asNonEmptyString(m?['display_name']) ?? c.name,
          protocolLabel: asNonEmptyString(m?['protocol']) ?? c.protocol,
          description: asNonEmptyString(m?['description']) ?? c.desc,
          available: available,
          serverKeyConfigured:
              m?['server_key_configured'] == true || m?['configured'] == true || available,
          defaultModel:
              asNonEmptyString(m?['default_model'] ?? m?['model']) ?? c.defaultModel,
          defaultVoice:
              asNonEmptyString(m?['default_voice'] ?? m?['voice']) ?? c.defaultVoice,
        ),
      );
    }

    return KernelVoiceLiveStatus(
      engines: engines,
      activeSessionId: asNonEmptyString(res['active_session_id'] ?? res['session_id']),
      activeEngineId: asNonEmptyString(res['active_engine'] ?? res['engine']),
      serverHeldKeys: res['server_held_keys'] != false,
    );
  }

  @override
  Future<List<KernelVoiceModelOption>> listRealtimeModels(
    String engineId,
  ) async {
    if (engineId == 'gemini-live') {
      try {
        final raw = await _client.chat.listGeminiLiveModels(profile: _profile);
        if (raw.isNotEmpty) {
          return raw
              .map(
                (m) => KernelVoiceModelOption(
                  id: (m['id'] ?? m['name'] ?? '').toString(),
                  label: (m['display_name'] ?? m['label'] ?? m['id'] ?? '')
                      .toString(),
                  description: (m['description'] ?? '').toString(),
                ),
              )
              .where((m) => m.id.isNotEmpty)
              .toList(growable: false);
        }
      } catch (_) {}
    }
    return switch (engineId) {
      'gpt-live' => const [
          KernelVoiceModelOption(
            id: 'gpt-realtime',
            label: 'GPT Realtime',
            description: 'WebRTC 实时双工默认模型',
          ),
          KernelVoiceModelOption(
            id: 'gpt-realtime-mini',
            label: 'GPT Realtime Mini',
            description: '低延迟轻量实时模型',
          ),
        ],
      'gemini-live' => const [
          KernelVoiceModelOption(
            id: 'gemini-2.5-flash-native-audio',
            label: 'Gemini 2.5 Flash Native Audio',
            description: '原生多模态低延迟音频流',
          ),
        ],
      'grok-voice' => const [
          KernelVoiceModelOption(
            id: 'grok-voice-live',
            label: 'Grok Voice Live',
            description: '实时对话语音模型',
          ),
        ],
      _ => const [
          KernelVoiceModelOption(
            id: 'eleven_flash_v2_5',
            label: 'ElevenLabs Flash v2.5',
            description: '超低延迟实时合成与对话',
          ),
        ],
    };
  }

  @override
  Future<List<KernelVoiceOption>> listVoices(String engineId) async {
    if (engineId == 'elevenlabs-realtime') {
      try {
        final raw = await _client.chat.listElevenLabsVoices(profile: _profile);
        if (raw.isNotEmpty) {
          return raw
              .map(
                (v) => KernelVoiceOption(
                  id: (v['voice_id'] ?? v['id'] ?? v['name'] ?? '').toString(),
                  name: (v['name'] ?? v['label'] ?? v['id'] ?? '').toString(),
                  category: (v['category'] ?? '').toString(),
                  previewLabel: (v['accent'] ?? v['description'] ?? '').toString(),
                ),
              )
              .where((v) => v.id.isNotEmpty)
              .toList(growable: false);
        }
      } catch (_) {}
    }
    return switch (engineId) {
      'gpt-live' => const [
          KernelVoiceOption(id: 'alloy', name: 'Alloy', category: '中性平衡'),
          KernelVoiceOption(id: 'verse', name: 'Verse', category: '自然温暖'),
          KernelVoiceOption(id: 'coral', name: 'Coral', category: '清澈明快'),
        ],
      'gemini-live' => const [
          KernelVoiceOption(id: 'Aoede', name: 'Aoede', category: '自然女声'),
          KernelVoiceOption(id: 'Puck', name: 'Puck', category: '轻快男声'),
          KernelVoiceOption(id: 'Charon', name: 'Charon', category: '沉稳低音'),
        ],
      'grok-voice' => const [
          KernelVoiceOption(id: 'Ara', name: 'Ara', category: '自然清晰'),
          KernelVoiceOption(id: 'Rex', name: 'Rex', category: '沉稳流畅'),
        ],
      _ => const [
          KernelVoiceOption(id: 'Rachel', name: 'Rachel', category: '精选拟真'),
          KernelVoiceOption(id: 'Adam', name: 'Adam', category: '沉稳叙事'),
        ],
    };
  }

  @override
  Future<KernelVoiceLiveSession> startVoiceLiveSession({
    required String engineId,
    String? model,
    String? voice,
    String? sdpOffer,
    Map<String, dynamic>? options,
  }) async {
    final res = await _client.chat.createVoiceLiveSession(
      <String, dynamic>{
        'engine': engineId,
        'provider': engineId,
        if (model != null && model.isNotEmpty) 'model': model,
        if (voice != null && voice.isNotEmpty) 'voice': voice,
        if (sdpOffer != null && sdpOffer.isNotEmpty) 'sdp': sdpOffer,
        if (options != null) ...options,
      },
      profile: _profile,
    );
    return KernelVoiceLiveSession(
      sessionId:
          (res['session_id'] ?? res['id'] ?? 'voice-${DateTime.now().millisecondsSinceEpoch}')
              .toString(),
      engineId: asNonEmptyString(res['engine'] ?? res['provider']) ?? engineId,
      transport: asNonEmptyString(res['transport']) ??
          (engineId == 'gpt-live' ? 'webrtc' : 'websocket'),
      model: asNonEmptyString(res['model']) ?? (model ?? ''),
      voice: asNonEmptyString(res['voice']) ?? (voice ?? ''),
      endpointUrl:
          asNonEmptyString(res['ws_url'] ?? res['url'] ?? res['endpoint']) ?? '',
      ephemeralToken:
          asNonEmptyString(res['ephemeral_token'] ?? res['token'] ?? res['client_secret']) ??
              '',
      sdpAnswer: asNonEmptyString(res['sdp_answer'] ?? res['sdp']) ?? '',
      expiresInSeconds: asIntOrNull(res['expires_in'] ?? res['ttl_seconds']),
      status: asNonEmptyString(res['status']) ?? 'active',
    );
  }

  @override
  Future<void> releaseVoiceLiveSession(String sessionId) async {
    await _client.chat.releaseVoiceLiveSession(sessionId, profile: _profile);
  }

  @override
  Future<KernelTranscribeStreamHandle> openTranscribeStream({
    int sampleRate = 16000,
    int channels = 1,
    String? language,
  }) async {
    final sock = await _client.chat.openTranscribeStream(profile: _profile);
    sock.start(sampleRate: sampleRate, channels: channels, language: language);
    return _HermesTranscribeHandle(sock);
  }

  @override
  Future<KernelSpeakStreamHandle> openSpeakStream() async {
    final sock = await _client.chat.openSpeakStream(profile: _profile);
    return _HermesSpeakHandle(sock);
  }

  KernelWakeWordStatus _parseWakeStatus(Map<String, dynamic> res) {
    return KernelWakeWordStatus(
      enabled: res['enabled'] == true || res['running'] == true,
      running: res['running'] == true ||
          res['state']?.toString().toLowerCase() == 'listening',
      paused: res['paused'] == true ||
          res['state']?.toString().toLowerCase() == 'paused',
      phrase: asNonEmptyString(res['phrase'] ?? res['wake_word']) ?? 'Hey Agent',
      sensitivity: (asDoubleOrNull(res['sensitivity']) ?? 0.5).clamp(0.0, 1.0),
      detail: asNonEmptyString(res['detail'] ?? res['message'] ?? res['state']) ?? '',
    );
  }

  @override
  Future<KernelWakeWordStatus> loadWakeStatus() async {
    await _ensureGatewayConnected();
    return _parseWakeStatus(await _client.chat.wakeStatusRpc());
  }

  @override
  Future<KernelWakeWordStatus> startWake({String? phrase}) async {
    await _ensureGatewayConnected();
    return _parseWakeStatus(await _client.chat.wakeStartRpc(phrase: phrase));
  }

  @override
  Future<KernelWakeWordStatus> stopWake() async {
    await _ensureGatewayConnected();
    return _parseWakeStatus(await _client.chat.wakeStopRpc());
  }

  @override
  Future<KernelWakeWordStatus> pauseWake() async {
    await _ensureGatewayConnected();
    return _parseWakeStatus(await _client.chat.wakePauseRpc());
  }

  @override
  Future<KernelWakeWordStatus> resumeWake() async {
    await _ensureGatewayConnected();
    return _parseWakeStatus(await _client.chat.wakeResumeRpc());
  }
}

// =============================================================================
// 3. KernelRemoteScreenPort
// =============================================================================

class _HermesRemoteScreenPortImpl implements KernelRemoteScreenPort {
  _HermesRemoteScreenPortImpl({
    required HermesClient client,
    required Future<void> Function() ensureGatewayConnected,
  })  : _client = client,
        _ensureGatewayConnected = ensureGatewayConnected;

  final HermesClient _client;
  final Future<void> Function() _ensureGatewayConnected;

  KernelRemoteScreenStatus _parseDisplayStatus(Map<String, dynamic> res) {
    // Real canonical `display.status` returns `lease: {holder: 'agent'|'human', ...}`
    // and `geometry: '1280x800'`, `blocker`, `supported`, `installed`, `running`.
    final lease = res['lease'] is Map ? asJsonMap(res['lease']) : const <String, dynamic>{};
    final ownerRaw = (res['control_owner'] ??
            res['lease_owner'] ??
            lease['holder'] ??
            (res['human_control'] == true || res['lease_active'] == true
                ? 'human'
                : 'agent'))
        .toString()
        .toLowerCase();
    final isHuman = ownerRaw == 'human' || ownerRaw == 'user' || ownerRaw == 'operator';
    var width = asIntOrNull(res['width']) ?? 1280;
    var height = asIntOrNull(res['height']) ?? 800;
    final geom = asNonEmptyString(res['geometry']);
    if (geom != null && geom.contains('x')) {
      final parts = geom.toLowerCase().split('x');
      if (parts.length == 2) {
        width = int.tryParse(parts[0].trim()) ?? width;
        height = int.tryParse(parts[1].trim()) ?? height;
      }
    }
    return KernelRemoteScreenStatus(
      installed: res['installed'] != false,
      running: res['running'] == true ||
          res['status']?.toString().toLowerCase() == 'running',
      width: width,
      height: height,
      controlOwner: isHuman ? 'human' : 'agent',
      leaseHolder: asNonEmptyString(
            res['lease_holder'] ?? res['viewer_id'] ?? lease['holder'],
          ) ??
          '',
      leaseExpiresInSeconds:
          asIntOrNull(res['lease_expires_in'] ?? res['ttl_seconds']),
      activeViewers: asIntOrNull(res['active_viewers'] ?? res['viewers']) ?? 0,
      detail: asNonEmptyString(
            res['detail'] ?? res['message'] ?? res['blocker'] ?? lease['reason'],
          ) ??
          '',
    );
  }

  @override
  Future<KernelRemoteScreenStatus> loadStatus() async {
    try {
      await _ensureGatewayConnected();
      return _parseDisplayStatus(await _client.ops.displayStatusRpc());
    } catch (_) {
      return _parseDisplayStatus(await _client.ops.getDisplayStatus());
    }
  }

  @override
  Future<KernelRemoteScreenStatus> startScreen() async {
    await _ensureGatewayConnected();
    final res = await _client.ops.displayStartRpc();
    return _parseDisplayStatus(<String, dynamic>{'running': true, ...res});
  }

  @override
  Future<KernelRemoteScreenStatus> stopScreen() async {
    await _ensureGatewayConnected();
    final res = await _client.ops.displayStopRpc();
    return _parseDisplayStatus(<String, dynamic>{'running': false, ...res});
  }

  @override
  Future<String> installScreen() async {
    await _ensureGatewayConnected();
    final res = await _client.ops.displayInstallRpc();
    return asNonEmptyString(res['message'] ?? res['status']) ??
        '虚拟屏幕运行时安装已触发';
  }

  @override
  Future<KernelRemoteScreenObserveTicket> observeScreen({
    String? sessionId,
  }) async {
    await _ensureGatewayConnected();
    final res = await _client.ops.displayObserveRpc(sessionId: sessionId);
    final ticket =
        asNonEmptyString(res['display_ticket'] ?? res['ticket']) ?? '';
    final viewerId = asNonEmptyString(res['viewer_id']) ?? '';
    final wsUrl = asNonEmptyString(res['ws_url']) ??
        (ticket.isNotEmpty
            ? _client.ops.resolveDisplayWsUri(ticket).toString()
            : '');
    return KernelRemoteScreenObserveTicket(
      displayTicket: ticket,
      viewerId: viewerId,
      wsUrl: wsUrl,
      width: asIntOrNull(res['width']) ?? 1280,
      height: asIntOrNull(res['height']) ?? 800,
    );
  }

  @override
  Future<KernelRemoteScreenThumbnail> fetchThumbnail({
    int? maxWidth,
    int? quality,
  }) async {
    await _ensureGatewayConnected();
    final res = await _client.ops.displayThumbnailRpc(
      maxWidth: maxWidth,
      quality: quality,
    );
    var b64 = (res['image_base64'] ??
            res['thumbnail'] ??
            res['data_url'] ??
            res['data'] ??
            '')
        .toString()
        .trim();
    var mime = asNonEmptyString(res['mime_type']) ?? 'image/jpeg';
    if (b64.startsWith('data:')) {
      final comma = b64.indexOf(',');
      if (comma > 0) {
        final header = b64.substring(5, comma);
        final semi = header.indexOf(';');
        if (semi > 0) mime = header.substring(0, semi);
        b64 = b64.substring(comma + 1);
      }
    }
    final bytes =
        b64.isNotEmpty ? Uint8List.fromList(base64Decode(b64)) : Uint8List(0);
    return KernelRemoteScreenThumbnail(
      bytes: bytes,
      mimeType: mime,
      width: asIntOrNull(res['width']) ?? 0,
      height: asIntOrNull(res['height']) ?? 0,
      capturedAt: asNonEmptyString(res['captured_at'] ?? res['timestamp']) ?? '',
    );
  }

  @override
  Future<KernelRemoteScreenLease> acquireControlLease({
    String? viewerId,
    int? ttlSeconds,
  }) async {
    await _ensureGatewayConnected();
    final res = await _client.ops.displayAcquireLeaseRpc(
      viewerId: viewerId,
      ttlSeconds: ttlSeconds,
    );
    return KernelRemoteScreenLease(
      owner: 'human',
      viewerId: asNonEmptyString(res['viewer_id']) ?? (viewerId ?? ''),
      ttlSeconds: asIntOrNull(res['ttl_seconds'] ?? res['expires_in']) ??
          ttlSeconds,
      message: asNonEmptyString(res['message']) ?? '已接管远程虚拟屏幕控制权',
    );
  }

  @override
  Future<KernelRemoteScreenLease> releaseControlLease({
    String? viewerId,
  }) async {
    await _ensureGatewayConnected();
    final res = await _client.ops.displayReleaseLeaseRpc(viewerId: viewerId);
    return KernelRemoteScreenLease(
      owner: 'agent',
      viewerId: asNonEmptyString(res['viewer_id']) ?? (viewerId ?? ''),
      message: asNonEmptyString(res['message']) ?? '已交还控制权给智能体',
    );
  }

  @override
  Future<KernelDisplayStreamHandle> openDisplayStream({
    String? sessionId,
  }) async {
    await _ensureGatewayConnected();
    final sock = await _client.ops.openDisplay(sessionId: sessionId);
    return _HermesDisplayHandle(
      sock,
      wsUrl: _client.ops.resolveDisplayWsUri(sock.displayTicket).toString(),
    );
  }
}

// =============================================================================
// 4. KernelGitReviewPort
// =============================================================================

class _HermesGitReviewPortImpl implements KernelGitReviewPort {
  _HermesGitReviewPortImpl({
    required HermesClient client,
    required String? Function() activeProfileGetter,
  })  : _client = client,
        _getProfile = activeProfileGetter;

  final HermesClient _client;
  final String? Function() _getProfile;

  String? get _profile => _getProfile();

  @override
  Future<KernelGitStatus> loadStatus({required String cwd}) async {
    final res = await _client.files.getGitStatus(cwd: cwd, profile: _profile);
    final staged = asIntOrNull(res['staged_count'] ?? res['staged']) ??
        asJsonMapList(res['staged_files']).length;
    final unstaged = asIntOrNull(res['unstaged_count'] ?? res['unstaged']) ??
        asJsonMapList(res['unstaged_files']).length;
    final untracked = asIntOrNull(res['untracked_count'] ?? res['untracked']) ??
        asStringList(res['untracked_files']).length;
    return KernelGitStatus(
      isRepo: res['is_repo'] != false && res['isRepo'] != false,
      cwd: asNonEmptyString(res['cwd'] ?? res['root']) ?? cwd,
      repoName: asNonEmptyString(res['repo_name'] ?? res['repo']) ??
          cwd.split('/').where((s) => s.isNotEmpty).lastOrNull ??
          cwd,
      branch: asNonEmptyString(res['branch'] ?? res['head']) ?? 'main',
      upstream: asNonEmptyString(res['upstream']) ?? '',
      ahead: asIntOrNull(res['ahead']) ?? 0,
      behind: asIntOrNull(res['behind']) ?? 0,
      stagedCount: staged,
      unstagedCount: unstaged,
      untrackedCount: untracked,
      clean: res['clean'] == true ||
          (staged == 0 && unstaged == 0 && untracked == 0),
    );
  }

  @override
  Future<List<KernelGitBranch>> listBranches({required String cwd}) async {
    final res = await _client.files.getGitBranches(cwd: cwd, profile: _profile);
    final current = asNonEmptyString(res['current'] ?? res['active']) ?? '';
    final raw = res['branches'] ?? res['items'] ?? res['data'];
    final out = <KernelGitBranch>[];
    if (raw is List) {
      for (final item in raw) {
        if (item is String && item.trim().isNotEmpty) {
          final name = item.trim();
          out.add(KernelGitBranch(name: name, isCurrent: name == current));
        } else if (item is Map) {
          final m = asJsonMap(item);
          final name = (m['name'] ?? m['branch'] ?? '').toString().trim();
          if (name.isEmpty) continue;
          out.add(
            KernelGitBranch(
              name: name,
              isCurrent: m['current'] == true || m['is_current'] == true || name == current,
              isRemote: m['remote'] == true || m['is_remote'] == true,
              upstream: asNonEmptyString(m['upstream']) ?? '',
              lastCommitSubject:
                  asNonEmptyString(m['subject'] ?? m['last_commit']) ?? '',
            ),
          );
        }
      }
    }
    return out;
  }

  @override
  Future<List<String>> listBaseBranches({required String cwd}) async {
    final res =
        await _client.files.getGitBaseBranches(cwd: cwd, profile: _profile);
    final raw = res['branches'] ?? res['base_branches'] ?? res['data'];
    if (raw is List) {
      return raw
          .map((e) => e is Map ? (e['name'] ?? '').toString() : e.toString())
          .where((s) => s.trim().isNotEmpty)
          .toList(growable: false);
    }
    return const <String>['main'];
  }

  @override
  Future<void> switchBranch({
    required String cwd,
    required String branch,
    bool create = false,
  }) async {
    await _client.files.switchGitBranch(
      cwd: cwd,
      branch: branch,
      create: create,
      profile: _profile,
    );
  }

  @override
  Future<List<KernelGitWorktree>> listWorktrees({required String cwd}) async {
    final res =
        await _client.files.listGitWorktrees(cwd: cwd, profile: _profile);
    return asJsonMapList(res['worktrees'] ?? res['items'] ?? res['data'])
        .map(
          (m) => KernelGitWorktree(
            path: (m['path'] ?? '').toString(),
            branch: (m['branch'] ?? '').toString(),
            head: (m['head'] ?? '').toString(),
            isMain: m['is_main'] == true || m['main'] == true,
            isCurrent: m['is_current'] == true || m['path'] == cwd,
          ),
        )
        .where((w) => w.path.isNotEmpty)
        .toList(growable: false);
  }

  @override
  Future<void> addWorktree({
    required String cwd,
    required String path,
    String? branch,
  }) async {
    await _client.files.addGitWorktree(
      cwd: cwd,
      path: path,
      branch: branch,
      profile: _profile,
    );
  }

  @override
  Future<void> removeWorktree({
    required String cwd,
    required String path,
    bool force = false,
  }) async {
    await _client.files.removeGitWorktree(
      cwd: cwd,
      path: path,
      force: force,
      profile: _profile,
    );
  }

  @override
  Future<List<KernelGitReviewFile>> listReviewFiles({
    required String cwd,
    String? base,
  }) async {
    Map<String, dynamic> res;
    try {
      res = await _client.files.listGitReviewFiles(
        cwd: cwd,
        base: base,
        profile: _profile,
      );
    } on HermesException catch (e) {
      if (e.isNotFound) {
        res = await _client.files.getGitReview(
          cwd: cwd,
          base: base,
          profile: _profile,
        );
      } else {
        rethrow;
      }
    }

    final out = <KernelGitReviewFile>[];
    void parseList(Object? rawList, {bool? forcedStaged}) {
      for (final m in asJsonMapList(rawList)) {
        final path = (m['path'] ?? m['file'] ?? '').toString();
        if (path.isEmpty) continue;
        final isStaged = forcedStaged ?? (m['staged'] == true);
        final isUnstaged = forcedStaged != null
            ? !forcedStaged
            : (m['unstaged'] == true || !isStaged);
        out.add(
          KernelGitReviewFile(
            path: path,
            status: (m['status'] ?? m['kind'] ?? 'M').toString().toUpperCase(),
            staged: isStaged,
            unstaged: isUnstaged,
            added: asIntOrNull(m['added'] ?? m['additions']) ?? 0,
            removed: asIntOrNull(m['removed'] ?? m['deletions']) ?? 0,
            previousPath: asNonEmptyString(m['previous_path'] ?? m['old_path']),
            binary: m['binary'] == true,
          ),
        );
      }
    }

    if (res['staged'] is List || res['unstaged'] is List) {
      parseList(res['staged'], forcedStaged: true);
      parseList(res['unstaged'], forcedStaged: false);
      parseList(res['untracked'], forcedStaged: false);
    } else {
      parseList(res['files'] ?? res['items'] ?? res['changes'] ?? res['data']);
    }
    return out;
  }

  @override
  Future<KernelGitFileDiff> loadFileDiff({
    required String cwd,
    required String path,
    bool staged = false,
    String? base,
  }) async {
    Map<String, dynamic> res;
    try {
      res = await _client.files.getGitReviewDiff(
        cwd: cwd,
        path: path,
        staged: staged,
        base: base,
        profile: _profile,
      );
    } on HermesException catch (e) {
      if (e.isNotFound) {
        res = await _client.files.getGitFileDiff(
          cwd: cwd,
          path: path,
          staged: staged,
          profile: _profile,
        );
      } else {
        rethrow;
      }
    }
    return KernelGitFileDiff(
      path: asNonEmptyString(res['path']) ?? path,
      diffText: (res['diff'] ?? res['patch'] ?? res['content'] ?? '').toString(),
      staged: res['staged'] == true || staged,
      added: asIntOrNull(res['added'] ?? res['additions']) ?? 0,
      removed: asIntOrNull(res['removed'] ?? res['deletions']) ?? 0,
      binary: res['binary'] == true,
    );
  }

  @override
  Future<Map<String, dynamic>> loadCommitContext({required String cwd}) =>
      _client.files.getGitCommitContext(cwd: cwd, profile: _profile);

  @override
  Future<KernelGitShipInfo> loadShipInfo({
    required String cwd,
    String? base,
  }) async {
    final res = await _client.files.getGitShipInfo(
      cwd: cwd,
      base: base,
      profile: _profile,
    );
    return KernelGitShipInfo(
      branch: asNonEmptyString(res['branch']) ?? '',
      baseBranch: asNonEmptyString(res['base_branch'] ?? res['base']) ?? 'main',
      commitsAhead: asIntOrNull(res['commits_ahead'] ?? res['ahead']) ?? 0,
      canPush: res['can_push'] != false,
      canCreatePr: res['can_create_pr'] != false,
      suggestedTitle:
          asNonEmptyString(res['suggested_title'] ?? res['title']) ?? '',
      suggestedBody:
          asNonEmptyString(res['suggested_body'] ?? res['body']) ?? '',
    );
  }

  @override
  Future<void> stageFiles({
    required String cwd,
    required List<String> paths,
  }) async {
    try {
      await _client.files.stageGitReviewFiles(
        cwd: cwd,
        paths: paths,
        profile: _profile,
      );
    } on HermesException catch (e) {
      if (e.isNotFound) {
        await _client.files.stageGitFiles(
          cwd: cwd,
          paths: paths,
          profile: _profile,
        );
        return;
      }
      rethrow;
    }
  }

  @override
  Future<void> unstageFiles({
    required String cwd,
    required List<String> paths,
  }) async {
    await _client.files.unstageGitReviewFiles(
      cwd: cwd,
      paths: paths,
      profile: _profile,
    );
  }

  @override
  Future<void> revertFiles({
    required String cwd,
    required List<String> paths,
  }) async {
    await _client.files.revertGitReviewFiles(
      cwd: cwd,
      paths: paths,
      profile: _profile,
    );
  }

  @override
  Future<String> commit({
    required String cwd,
    required String message,
  }) async {
    Map<String, dynamic> res;
    try {
      res = await _client.files.commitGitReview(
        cwd: cwd,
        message: message,
        profile: _profile,
      );
    } on HermesException catch (e) {
      if (e.isNotFound) {
        res = await _client.files.commitGitChanges(
          cwd: cwd,
          message: message,
          profile: _profile,
        );
      } else {
        rethrow;
      }
    }
    return asNonEmptyString(res['sha'] ?? res['commit'] ?? res['message']) ??
        '提交成功';
  }

  @override
  Future<String> push({
    required String cwd,
    String? remote,
    String? branch,
    bool setUpstream = false,
  }) async {
    final res = await _client.files.pushGitReview(
      cwd: cwd,
      remote: remote,
      branch: branch,
      setUpstream: setUpstream,
      profile: _profile,
    );
    return asNonEmptyString(res['message'] ?? res['output'] ?? res['status']) ??
        '推送成功';
  }

  @override
  Future<KernelGitHubAuthStatus> loadGitHubAuth({required String cwd}) async {
    final res = await _client.files.getGitGhAuth(cwd: cwd, profile: _profile);
    return KernelGitHubAuthStatus(
      authenticated: res['authenticated'] == true || res['logged_in'] == true,
      username: asNonEmptyString(res['username'] ?? res['user'] ?? res['login']) ?? '',
      host: asNonEmptyString(res['host']) ?? 'github.com',
      detail: asNonEmptyString(res['detail'] ?? res['message']) ?? '',
    );
  }

  KernelGitPullRequest _parsePr(Map<String, dynamic> m) {
    return KernelGitPullRequest(
      number: asIntOrNull(m['number'] ?? m['id']) ?? 0,
      title: (m['title'] ?? '').toString(),
      state: (m['state'] ?? (m['draft'] == true ? 'DRAFT' : 'OPEN'))
          .toString()
          .toUpperCase(),
      url: asNonEmptyString(m['url'] ?? m['html_url']) ?? '',
      headBranch: asNonEmptyString(m['head_branch'] ?? m['headRefName'] ?? m['head']) ?? '',
      baseBranch: asNonEmptyString(m['base_branch'] ?? m['baseRefName'] ?? m['base']) ?? 'main',
      body: (m['body'] ?? '').toString(),
      author: asNonEmptyString(m['author'] ?? asJsonMap(m['user'])['login']) ?? '',
      checksSummary:
          asNonEmptyString(m['checks_summary'] ?? m['mergeStateStatus'] ?? m['checks']) ??
              '',
      draft: m['draft'] == true || m['isDraft'] == true,
    );
  }

  @override
  Future<KernelGitPullRequest?> loadGitHubPr({
    required String cwd,
    String? branch,
  }) async {
    try {
      final res = await _client.files.getGitHubPr(
        cwd: cwd,
        branch: branch,
        profile: _profile,
      );
      if (res['pr'] == null && res['number'] == null) return null;
      final map = res['pr'] is Map ? asJsonMap(res['pr']) : res;
      final pr = _parsePr(map);
      return pr.number > 0 || pr.title.isNotEmpty ? pr : null;
    } catch (_) {
      return null;
    }
  }

  @override
  Future<List<KernelGitPullRequest>> listPullRequests({
    required String cwd,
  }) async {
    final res =
        await _client.files.listGitReviewPrs(cwd: cwd, profile: _profile);
    return asJsonMapList(res['prs'] ?? res['pull_requests'] ?? res['items'] ?? res['data'])
        .map(_parsePr)
        .where((p) => p.number > 0 || p.title.isNotEmpty)
        .toList(growable: false);
  }

  @override
  Future<KernelGitPullRequest> createPullRequest({
    required String cwd,
    required String title,
    required String body,
    String? baseBranch,
    bool draft = false,
  }) async {
    final res = await _client.files.createGitReviewPr(
      cwd: cwd,
      title: title,
      body: body,
      baseBranch: baseBranch,
      draft: draft,
      profile: _profile,
    );
    final map = res['pr'] is Map ? asJsonMap(res['pr']) : res;
    return _parsePr(map);
  }

  @override
  Future<KernelLinearIssuePreview?> loadLinearIssue(String issueId) async {
    try {
      final res = await _client.files.getLinearIssue(issueId, profile: _profile);
      final map = res['issue'] is Map ? asJsonMap(res['issue']) : res;
      final identifier =
          asNonEmptyString(map['identifier'] ?? map['id']) ?? issueId;
      final title = asNonEmptyString(map['title']) ?? '';
      if (title.isEmpty) return null;
      return KernelLinearIssuePreview(
        identifier: identifier,
        title: title,
        state: asNonEmptyString(map['state'] ?? asJsonMap(map['status'])['name']) ?? '',
        priority: asNonEmptyString(map['priority_label'] ?? map['priority']) ?? '',
        assignee: asNonEmptyString(map['assignee']) ?? '',
        url: asNonEmptyString(map['url']) ?? '',
        description: (map['description'] ?? '').toString(),
      );
    } catch (_) {
      return null;
    }
  }
}

class _HermesTranscribeHandle implements KernelTranscribeStreamHandle {
  _HermesTranscribeHandle(this._socket);

  final HermesTranscribeStreamSocket _socket;

  @override
  Stream<KernelVoiceStreamEvent> get events => _socket.events.map(
        (ev) => KernelVoiceStreamEvent(
          type: ev.type,
          text: ev.text,
          isFinal: ev.isFinal,
          error: ev.error,
        ),
      );

  @override
  void start({int sampleRate = 16000, int channels = 1, String? language}) =>
      _socket.start(
        sampleRate: sampleRate,
        channels: channels,
        language: language,
      );

  @override
  void sendPcm(Uint8List pcmBytes) => _socket.sendPcm(pcmBytes);

  @override
  void commit() => _socket.commit();

  @override
  void stop() => _socket.stop();

  @override
  Future<void> close() => _socket.close();
}

class _HermesSpeakHandle implements KernelSpeakStreamHandle {
  _HermesSpeakHandle(this._socket);

  final HermesSpeakStreamSocket _socket;

  @override
  Stream<KernelVoiceStreamEvent> get events => _socket.events.map(
        (ev) => KernelVoiceStreamEvent(
          type: ev.type,
          utteranceId: ev.utteranceId,
          pcmBytes: ev.pcmBytes,
          sampleRate: ev.sampleRate,
          error: ev.error,
        ),
      );

  @override
  void speak(String text, {String? utteranceId, String? voice}) =>
      _socket.speak(text, utteranceId: utteranceId, voice: voice);

  @override
  void bargeInStop({String? utteranceId}) {
    if (utteranceId != null && utteranceId.isNotEmpty) {
      _socket.cancel(utteranceId: utteranceId);
    }
    _socket.stop();
  }

  @override
  Future<void> close() => _socket.close();
}

class _HermesDisplayHandle implements KernelDisplayStreamHandle {
  _HermesDisplayHandle(this._socket, {required this.wsUrl});

  final HermesDisplaySocket _socket;

  @override
  final String wsUrl;

  @override
  String get viewerId => _socket.viewerId;

  @override
  String get displayTicket => _socket.displayTicket;

  @override
  Stream<Uint8List> get rfbFrames => _socket.rfbFrames;

  @override
  void sendRfb(Uint8List bytes) => _socket.sendRfb(bytes);

  @override
  Future<void> close() => _socket.close();
}
