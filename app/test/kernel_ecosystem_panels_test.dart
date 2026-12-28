import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gbridge_client/gbridge_client.dart';
import 'package:grassbag/kernel/dsh/dsh_kernel_adapter.dart';
import 'package:grassbag/kernel/hermes/hermes_kernel_adapter.dart';
import 'package:grassbag/kernel/hermes/hermes_kernel_client.dart';
import 'package:grassbag/state/app_state.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui/features/all_features_page.dart';
import 'package:grassbag/ui/features/gateway_center_page.dart';
import 'package:grassbag/ui/features/git_review_page.dart';
import 'package:grassbag/ui/features/remote_screen_page.dart';
import 'package:grassbag/ui/features/voice_live_sheet.dart';
import 'package:grassbag/ui/settings/settings_page.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 1x1 valid transparent PNG bytes for offline thumbnail decoding.
const String _kTinyPngBase64 =
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==';

/// 100% offline loopback mock Hermes Gateway covering all Milestone 4-B protocols:
/// - REST: 21 messaging platforms, signature, config, test, onboarding, pairing, webhooks
/// - REST: Voice config, 4 realtime voice-live engines, gemini models, elevenlabs voices, session/release
/// - REST: Full 22 `/api/git/*` review/branch/worktree/stage/unstage/revert/commit/push/create-pr/gh-auth/github-pr + `/api/linear/issue`
/// - WS `/api/ws`: JSON-RPC 2.0 `groups.*`, `wake.*`, `display.*`
/// - Specialized WS: `/api/audio/transcribe-stream`, `/api/audio/speak-stream`, `/api/display/ws`
class _LoopbackEcosystemGateway {
  _LoopbackEcosystemGateway._(this._server);

  final HttpServer _server;
  Uri get baseUri => Uri.parse('http://127.0.0.1:${_server.port}');

  // Platforms, Pairing & Webhooks state
  final Map<String, Map<String, dynamic>> platformOverrides = {
    'telegram': {
      'id': 'telegram',
      'name': 'Telegram',
      'enabled': true,
      'configured': true,
      'connected': true,
      'status': 'connected',
      'status_detail': '@grassbag_ops_bot · 在线',
      'supports_onboarding': true,
      'onboarding_kind': 'bot_token',
      'config': {'bot_token': '7812:demo-token'},
    },
    'discord': {
      'id': 'discord',
      'name': 'Discord',
      'enabled': true,
      'configured': true,
      'connected': true,
      'status': 'connected',
      'status_detail': 'DevOps Guild · 3 频道',
    },
    'whatsapp': {
      'id': 'whatsapp',
      'name': 'WhatsApp',
      'enabled': true,
      'configured': false,
      'connected': false,
      'status': 'pending',
      'status_detail': '等待扫码配对',
      'supports_onboarding': true,
      'onboarding_kind': 'qr',
    },
    'slack': {
      'id': 'slack',
      'name': 'Slack',
      'enabled': true,
      'configured': true,
      'connected': true,
      'status': 'connected',
      'status_detail': 'Acme Workspace',
    },
  };
  String platformSignature = 'sig-v1-20261228';
  String onboardingStatus = 'qr_ready';

  final List<Map<String, dynamic>> pendingPairings = [
    {
      'id': 'pair-1',
      'code': 'PAIR-8492',
      'platform': 'telegram',
      'user_name': '陈架构师 (@arch_chen)',
      'device_name': 'iPhone 17 Pro',
      'status': 'pending',
      'created_at': '2 分钟前',
    },
  ];
  final List<Map<String, dynamic>> approvedPairings = [
    {
      'id': 'pair-0',
      'code': 'PAIR-1001',
      'platform': 'discord',
      'user_name': '运维值班账号',
      'device_name': 'Mac Studio',
      'status': 'approved',
      'approved_at': '昨天 21:00',
    },
  ];
  bool webhooksGlobalEnabled = true;
  final List<Map<String, dynamic>> webhooks = [
    {
      'name': 'github-ci',
      'display_name': 'GitHub CI 失败告警',
      'path': '/hooks/github-ci',
      'description': '工作流红灯时自动通知值班群聊',
      'enabled': true,
      'events': ['workflow_run.completed'],
    },
    {
      'name': 'sentry-alerts',
      'display_name': 'Sentry 线上异常',
      'path': '/hooks/sentry',
      'description': '严重崩溃自动建单并拉起排障',
      'enabled': false,
      'events': ['issue.created'],
    },
  ];

  // Persistent Group Chats state
  final List<Map<String, dynamic>> groupRooms = [
    {
      'room_id': 'room-arch-01',
      'name': 'M4-B 发布评审与压测群',
      'goal': '审阅 4 引擎语音、远程虚拟屏幕与 Git Review 工作台质量门禁',
      'notes': '所有单元测试须 100% 离线可复现',
      'status': 'awaiting_approval',
      'can_continue': true,
      'has_remote_peers': true,
      'last_seq': 2,
      'message_count': 2,
      'pending_approvals_count': 1,
      'members': [
        {'id': 'architect', 'display_name': '架构师', 'online': true},
        {
          'id': 'gpu-bench',
          'display_name': '压测节点',
          'host': 'gpu-lab-02',
          'remote': true,
          'online': true,
        },
        {'id': 'reviewer', 'display_name': '代码审查员', 'online': true},
      ],
    },
  ];
  final Map<String, List<Map<String, dynamic>>> groupMessages = {
    'room-arch-01': [
      {
        'seq': 1,
        'sender_id': 'architect',
        'sender_name': '架构师',
        'sender_kind': 'agent',
        'text': '@gpu-bench 请核对 4 引擎实时语音会话创建与释放延迟。',
        'timestamp': '21:10',
      },
      {
        'seq': 2,
        'sender_id': 'gpu-bench',
        'sender_name': '压测节点',
        'sender_kind': 'agent',
        'host': 'gpu-lab-02',
        'text': '已完成回环压测：GPT-Live / Gemini Live 建连均值 38ms，申请执行脚本导出报告。',
        'timestamp': '21:12',
      },
    ],
  };
  final Map<String, List<Map<String, dynamic>>> groupApprovals = {
    'room-arch-01': [
      {
        'approval_id': 'grp-app-99',
        'agent': '压测节点@gpu-lab-02',
        'command': 'python3 tools/export_voice_bench.py --out reports/m4b.json',
        'summary': '在压测机写入语音基准报告文件',
        'risk': 'medium',
        'allow_session': true,
      },
    ],
  };
  final List<String> groupControlHistory = <String>[];

  // Voice Live & Wake Word state
  String? activeVoiceSessionId;
  String? activeVoiceEngine;
  final List<String> createdVoiceEngines = <String>[];
  bool wakeRunning = true;
  bool wakePaused = false;
  String wakePhrase = 'Hey Assistant';

  // Remote Screen state
  bool displayInstalled = true;
  bool displayRunning = true;
  String displayOwner = 'agent';
  String displayLeaseViewer = '';
  int? displayLeaseTtl;

  // Git Review state
  String gitBranch = 'feat/m4b-ecosystem';
  int gitAhead = 2;
  final List<Map<String, dynamic>> gitBranches = [
    {'name': 'feat/m4b-ecosystem', 'current': true, 'subject': 'feat: M4-B panels'},
    {'name': 'main', 'current': false, 'subject': 'Merge PR #783'},
  ];
  final List<Map<String, dynamic>> gitWorktrees = [
    {'path': '/srv/grassbag', 'branch': 'main', 'is_main': true, 'is_current': false},
    {
      'path': '/srv/grassbag-m4b',
      'branch': 'feat/m4b-ecosystem',
      'is_main': false,
      'is_current': true,
    },
  ];
  final List<Map<String, dynamic>> gitStaged = [
    {
      'path': 'app/lib/ui/features/gateway_center_page.dart',
      'status': 'A',
      'staged': true,
      'added': 128,
      'removed': 0,
    },
  ];
  final List<Map<String, dynamic>> gitUnstaged = [
    {
      'path': 'app/lib/ui/features/git_review_page.dart',
      'status': 'M',
      'staged': false,
      'added': 42,
      'removed': 7,
    },
  ];
  final List<String> commitHistory = <String>[];
  int pushCount = 0;
  Map<String, dynamic>? activePr;

  static Future<_LoopbackEcosystemGateway> start() async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final gw = _LoopbackEcosystemGateway._(server);
    server.listen(gw._handle);
    return gw;
  }

  Future<void> close() => _server.close(force: true);

  Future<void> _handle(HttpRequest req) async {
    final path = req.uri.path;
    final method = req.method.toUpperCase();

    // Specialized & Main WebSockets
    if (WebSocketTransformer.isUpgradeRequest(req)) {
      if (path == '/api/ws') {
        final ws = await WebSocketTransformer.upgrade(req);
        _handleGatewayWs(ws);
        return;
      }
      if (path == '/api/audio/transcribe-stream') {
        final ws = await WebSocketTransformer.upgrade(req);
        _handleTranscribeWs(ws);
        return;
      }
      if (path == '/api/audio/speak-stream') {
        final ws = await WebSocketTransformer.upgrade(req);
        _handleSpeakWs(ws);
        return;
      }
      if (path == '/api/display/ws') {
        final ws = await WebSocketTransformer.upgrade(req);
        _handleDisplayWs(ws);
        return;
      }
    }

    final rawBody = await utf8.decoder.bind(req).join();
    final body = rawBody.trim().isNotEmpty
        ? (jsonDecode(rawBody) as Map).cast<String, dynamic>()
        : const <String, dynamic>{};

    // Auth socket ticket
    if (method == 'POST' &&
        (path == '/api/webapp/socket-ticket' || path == '/api/auth/ws-ticket')) {
      return _json(req, 200, {'ticket': 'tkt-offline-001', 'expires_in': 30});
    }

    // --- Messaging Platforms, Onboarding, Pairing, Webhooks ---
    if (method == 'GET' && path == '/api/messaging/platforms') {
      return _json(req, 200, {
        'platforms': platformOverrides.values.toList(),
        'signature': platformSignature,
      });
    }
    if (method == 'GET' && path == '/api/messaging/platforms/signature') {
      return _json(req, 200, {'signature': platformSignature});
    }
    if (method == 'PUT' && path.startsWith('/api/messaging/platforms/')) {
      final pid = Uri.decodeComponent(
        path.substring('/api/messaging/platforms/'.length),
      );
      final prev = platformOverrides[pid] ?? {'id': pid, 'name': pid};
      platformOverrides[pid] = {
        ...prev,
        'enabled': body['enabled'] != false,
        'configured': true,
        'config': Map<String, dynamic>.from(body),
      };
      platformSignature = 'sig-v2-$pid';
      return _json(req, 200, {'ok': true});
    }
    if (method == 'POST' &&
        path.startsWith('/api/messaging/platforms/') &&
        path.endsWith('/test')) {
      final pid = Uri.decodeComponent(
        path.substring(
          '/api/messaging/platforms/'.length,
          path.length - '/test'.length,
        ),
      );
      return _json(req, 200, {
        'ok': true,
        'connected': true,
        'latency_ms': 42,
        'bot_username': '@${pid}_gateway_bot',
        'message': '网关握手与消息回环正常',
      });
    }
    if (method == 'POST' &&
        path.startsWith('/api/messaging/') &&
        path.endsWith('/onboarding/start')) {
      final pid = Uri.decodeComponent(
        path.substring(
          '/api/messaging/'.length,
          path.length - '/onboarding/start'.length,
        ),
      );
      onboardingStatus = 'qr_ready';
      return _json(req, 200, {
        'id': 'onb-$pid-1',
        'platform': pid,
        'status': onboardingStatus,
        'instructions': '请使用手机扫描下方二维码或输入配对码完成接入。',
        'qr_payload': 'qr://pair/$pid/session-991',
        'pairing_code': 'WA-4829-K7',
        'can_apply': true,
      });
    }
    if (method == 'POST' &&
        path.startsWith('/api/messaging/') &&
        path.contains('/onboarding/') &&
        path.endsWith('/apply')) {
      final idx = path.indexOf('/onboarding/');
      final oid = Uri.decodeComponent(
        path.substring(idx + '/onboarding/'.length, path.length - '/apply'.length),
      );
      onboardingStatus = 'applied';
      return _json(req, 200, {
        'id': oid,
        'status': 'applied',
        'instructions': '平台凭据已写入并激活。',
      });
    }
    if (method == 'GET' &&
        path.startsWith('/api/messaging/') &&
        path.contains('/onboarding/')) {
      final idx = path.indexOf('/onboarding/');
      final oid = Uri.decodeComponent(path.substring(idx + '/onboarding/'.length));
      return _json(req, 200, {
        'id': oid,
        'status': onboardingStatus,
        'instructions': '已检测到扫码确认，可点击应用接入。',
        'pairing_code': 'WA-4829-K7',
        'can_apply': true,
      });
    }
    if (method == 'DELETE' &&
        path.startsWith('/api/messaging/') &&
        path.contains('/onboarding/')) {
      onboardingStatus = 'cancelled';
      return _json(req, 200, {'ok': true});
    }

    if (method == 'GET' && path == '/api/pairing') {
      return _json(req, 200, {
        'pending': pendingPairings,
        'approved': approvedPairings,
      });
    }
    if (method == 'POST' && path == '/api/pairing/approve') {
      final code = body['code']?.toString() ?? '';
      final idx = pendingPairings
          .indexWhere((e) => e['code'] == code || e['id'] == code);
      if (idx >= 0) {
        final item = Map<String, dynamic>.from(pendingPairings.removeAt(idx));
        item['status'] = 'approved';
        approvedPairings.insert(0, item);
      }
      return _json(req, 200, {'ok': true});
    }
    if (method == 'POST' && path == '/api/pairing/revoke') {
      final key = (body['user_id'] ?? body['code'] ?? body['id'] ?? '').toString();
      pendingPairings.removeWhere((e) => e['code'] == key || e['id'] == key);
      approvedPairings.removeWhere((e) => e['code'] == key || e['id'] == key);
      return _json(req, 200, {'ok': true});
    }
    if (method == 'POST' && path == '/api/pairing/clear-pending') {
      pendingPairings.clear();
      return _json(req, 200, {'ok': true});
    }

    if (method == 'GET' && path == '/api/webhooks') {
      return _json(req, 200, {
        'enabled': webhooksGlobalEnabled,
        'webhooks': webhooks,
      });
    }
    if (method == 'POST' && path == '/api/webhooks/enable') {
      webhooksGlobalEnabled = body['enabled'] == true;
      return _json(req, 200, {'ok': true, 'enabled': webhooksGlobalEnabled});
    }
    if (method == 'PUT' &&
        path.startsWith('/api/webhooks/') &&
        path.endsWith('/enabled')) {
      final name = Uri.decodeComponent(
        path.substring('/api/webhooks/'.length, path.length - '/enabled'.length),
      );
      for (final w in webhooks) {
        if (w['name'] == name) w['enabled'] = body['enabled'] == true;
      }
      return _json(req, 200, {'ok': true});
    }

    // --- Voice Live REST ---
    if (method == 'GET' && path == '/api/audio/voice-config') {
      return _json(req, 200, {
        'mode': 'direct',
        'server_held_keys': true,
        'lan_direct_available': true,
        'stt_provider': 'Whisper Streaming',
        'tts_provider': 'Neural PCM 24kHz',
        'default_engine': 'gpt-live',
        'sample_rate': 16000,
      });
    }
    if (method == 'GET' && path == '/api/audio/voice-live/status') {
      return _json(req, 200, {
        'server_held_keys': true,
        'active_session_id': activeVoiceSessionId,
        'active_engine': activeVoiceEngine,
        'engines': [
          {'id': 'gpt-live', 'available': true, 'configured': true},
          {'id': 'gemini-live', 'available': true, 'configured': true},
          {'id': 'grok-voice', 'available': true, 'configured': true},
          {'id': 'elevenlabs-realtime', 'available': true, 'configured': true},
        ],
      });
    }
    if (method == 'GET' && path == '/api/audio/voice-live/gemini/models') {
      return _json(req, 200, {
        'models': [
          {
            'id': 'gemini-2.5-flash-native-audio',
            'display_name': 'Gemini 2.5 Flash Live',
          },
        ],
      });
    }
    if (method == 'GET' && path == '/api/audio/elevenlabs/voices') {
      return _json(req, 200, {
        'voices': [
          {'voice_id': 'el-rachel', 'name': 'Rachel', 'category': '清澈自然'},
          {'voice_id': 'el-adam', 'name': 'Adam', 'category': '沉稳播报'},
        ],
      });
    }
    if (method == 'POST' && path == '/api/audio/voice-live/session') {
      final eng = (body['engine'] ?? 'gpt-live').toString();
      createdVoiceEngines.add(eng);
      activeVoiceEngine = eng;
      activeVoiceSessionId = 'vs-${createdVoiceEngines.length}-$eng';
      return _json(req, 200, {
        'session_id': activeVoiceSessionId,
        'engine': eng,
        'transport': eng == 'gpt-live' ? 'webrtc' : 'websocket',
        'model': body['model'] ?? 'default-live',
        'voice': body['voice'] ?? 'alloy',
        'ephemeral_token': 'eph-tok-secure-123',
        'expires_in': 120,
        'status': 'active',
      });
    }
    if (method == 'POST' && path == '/api/audio/voice-live/release') {
      activeVoiceSessionId = null;
      activeVoiceEngine = null;
      return _json(req, 200, {'ok': true});
    }

    // --- Git Review 22 routes + Linear Issue ---
    if (method == 'GET' && path == '/api/git/status') {
      return _json(req, 200, {
        'is_repo': true,
        'cwd': req.uri.queryParameters['cwd'] ?? '/srv/grassbag-m4b',
        'repo_name': 'grassbag',
        'branch': gitBranch,
        'upstream': 'origin/$gitBranch',
        'ahead': gitAhead,
        'behind': 0,
        'staged_count': gitStaged.length,
        'unstaged_count': gitUnstaged.length,
        'untracked_count': 0,
        'clean': gitStaged.isEmpty && gitUnstaged.isEmpty,
      });
    }
    if (method == 'GET' && path == '/api/git/branches') {
      return _json(req, 200, {
        'current': gitBranch,
        'branches': gitBranches,
      });
    }
    if (method == 'GET' && path == '/api/git/base-branches') {
      return _json(req, 200, {
        'base_branches': ['main', 'release/v1.0'],
      });
    }
    if (method == 'POST' && path == '/api/git/branch/switch') {
      gitBranch = (body['branch'] ?? gitBranch).toString();
      if (!gitBranches.any((b) => b['name'] == gitBranch)) {
        gitBranches.insert(0, {'name': gitBranch, 'current': true});
      }
      for (final b in gitBranches) {
        b['current'] = b['name'] == gitBranch;
      }
      return _json(req, 200, {'ok': true, 'branch': gitBranch});
    }
    if (method == 'GET' && path == '/api/git/worktrees') {
      return _json(req, 200, {'worktrees': gitWorktrees});
    }
    if (method == 'POST' && path == '/api/git/worktree/add') {
      gitWorktrees.add({
        'path': body['name'] ?? body['worktreePath'] ?? body['path'],
        'branch': body['branch'] ?? 'wt-new',
        'is_main': false,
        'is_current': false,
      });
      return _json(req, 200, {'ok': true});
    }
    if (method == 'POST' && path == '/api/git/worktree/remove') {
      final target = body['worktreePath'] ?? body['path'];
      gitWorktrees.removeWhere((w) => w['path'] == target);
      return _json(req, 200, {'ok': true});
    }
    if (method == 'GET' && path == '/api/git/review/list') {
      return _json(req, 200, {
        'staged': gitStaged,
        'unstaged': gitUnstaged,
      });
    }
    if (method == 'GET' &&
        (path == '/api/git/review/diff' || path == '/api/git/file-diff')) {
      final fp = req.uri.queryParameters['file'] ?? req.uri.queryParameters['path'] ?? '';
      return _json(req, 200, {
        'path': fp,
        'staged': req.uri.queryParameters['staged'] == 'true',
        'added': 3,
        'removed': 1,
        'diff': '--- a/$fp\n'
            '+++ b/$fp\n'
            '@@ -18,4 +18,6 @@\n'
            ' final status = await port.loadStatus(cwd: cwd);\n'
            '-final title = "Old Title";\n'
            '+final title = "Pocket Git Review & PR";\n'
            '+final shipInfo = await port.loadShipInfo(cwd: cwd);\n'
            '+return shipInfo;',
      });
    }
    if (method == 'GET' && path == '/api/git/review/commit-context') {
      return _json(req, 200, {
        'recent_commits': ['feat(hubs): M4-A panels'],
      });
    }
    if (method == 'GET' && path == '/api/git/review/ship-info') {
      return _json(req, 200, {
        'branch': gitBranch,
        'base_branch': 'main',
        'commits_ahead': gitAhead,
        'can_push': true,
        'can_create_pr': true,
        'suggested_title': 'feat: 完成多渠道网关、语音、远程屏幕与 Git 审阅面板',
        'suggested_body': '完整对接 4 组扩展协议并补充离线回归测试。',
      });
    }
    if (method == 'POST' && path == '/api/git/review/stage') {
      final files = body['file'] != null
          ? <String>[body['file'].toString()]
          : (body['paths'] as List? ?? const []).cast<String>();
      for (final p in files) {
        final idx = gitUnstaged.indexWhere((f) => f['path'] == p);
        if (idx >= 0) {
          final f = Map<String, dynamic>.from(gitUnstaged.removeAt(idx));
          f['staged'] = true;
          gitStaged.add(f);
        }
      }
      return _json(req, 200, {'ok': true});
    }
    if (method == 'POST' && path == '/api/git/review/unstage') {
      final files = body['file'] != null
          ? <String>[body['file'].toString()]
          : (body['paths'] as List? ?? const []).cast<String>();
      for (final p in files) {
        final idx = gitStaged.indexWhere((f) => f['path'] == p);
        if (idx >= 0) {
          final f = Map<String, dynamic>.from(gitStaged.removeAt(idx));
          f['staged'] = false;
          gitUnstaged.add(f);
        }
      }
      return _json(req, 200, {'ok': true});
    }
    if (method == 'POST' && path == '/api/git/review/revert') {
      final files = body['file'] != null
          ? <String>[body['file'].toString()]
          : (body['paths'] as List? ?? const []).cast<String>();
      gitUnstaged.removeWhere((f) => files.contains(f['path']));
      return _json(req, 200, {'ok': true});
    }
    if (method == 'POST' && path == '/api/git/review/commit') {
      commitHistory.add(body['message']?.toString() ?? '');
      gitStaged.clear();
      gitAhead += 1;
      return _json(req, 200, {'ok': true, 'sha': 'a1b2c3d'});
    }
    if (method == 'POST' && path == '/api/git/review/push') {
      pushCount += 1;
      gitAhead = 0;
      return _json(req, 200, {'ok': true, 'message': '已推送至 origin/$gitBranch'});
    }
    if (method == 'GET' && path == '/api/git/gh-auth') {
      return _json(req, 200, {
        'authenticated': true,
        'username': 'moduqishi',
        'host': 'github.com',
      });
    }
    if (method == 'GET' && path == '/api/git/github-pr') {
      return _json(req, 200, {'pr': activePr});
    }
    if (method == 'POST' && path == '/api/git/review/pr-list') {
      return _json(req, 200, {
        'prs': activePr != null ? [activePr] : const <Map<String, dynamic>>[],
      });
    }
    if (method == 'POST' && path == '/api/git/review/create-pr') {
      activePr = {
        'number': 784,
        'title': body['title'] ?? 'feat: M4-B',
        'state': body['draft'] == true ? 'DRAFT' : 'OPEN',
        'url': 'https://github.com/moduqishi/grassbag/pull/784',
        'head_branch': gitBranch,
        'base_branch': body['base'] ?? 'main',
        'checks_summary': 'Quality Gate 5/5 · MERGEABLE',
        'draft': body['draft'] == true,
      };
      return _json(req, 200, {'pr': activePr});
    }
    if (method == 'GET' && path == '/api/linear/issue') {
      final id = req.uri.queryParameters['id'] ?? 'ENG-357';
      return _json(req, 200, {
        'issue': {
          'identifier': id,
          'title': '完成远程工作台与多渠道网关最终收官批次',
          'state': 'In Progress',
          'priority_label': 'High',
          'assignee': 'moduqishi',
          'url': 'https://linear.app/team/issue/$id',
        },
      });
    }

    return _json(req, 404, {'error': 'not_found', 'path': path});
  }

  void _handleGatewayWs(WebSocket ws) {
    ws.add(
      jsonEncode({
        'jsonrpc': '2.0',
        'method': 'gateway.ready',
        'params': {
          'replay_epoch': 'ep-m4b',
          'resumed_handshake': true,
          'heartbeat': true,
        },
      }),
    );

    ws.listen((raw) {
      if (raw is! String) return;
      final req = jsonDecode(raw) as Map<String, dynamic>;
      final id = req['id'];
      final method = req['method']?.toString() ?? '';
      final params = (req['params'] as Map?)?.cast<String, dynamic>() ??
          const <String, dynamic>{};

      void reply(Map<String, dynamic> result) {
        if (id == null) return;
        ws.add(jsonEncode({'jsonrpc': '2.0', 'id': id, 'result': result}));
      }

      switch (method) {
        case 'client.hello':
        case 'client.capabilities':
          reply({'ok': true, 'open_requests': []});
        case 'ping':
          reply({'pong': true});
        case 'groups.list':
        case 'groups.list_all':
          reply({'groups': groupRooms});
        case 'groups.create':
          final rid = 'room-${groupRooms.length + 1}';
          final members = ((params['members'] as List?) ?? const [])
              .map((m) => {'id': m.toString(), 'display_name': m.toString()})
              .toList();
          final room = {
            'room_id': rid,
            'name': params['name'] ?? '新群聊',
            'goal': params['goal'] ?? params['topic'] ?? '',
            'status': 'running',
            'members': members,
            'message_count': 0,
            'pending_approvals_count': 0,
            'last_seq': 0,
          };
          groupRooms.insert(0, room);
          groupMessages[rid] = [];
          groupApprovals[rid] = [];
          reply({'group': room});
        case 'groups.state':
          final rid = params['room_id']?.toString() ?? '';
          final room = groupRooms.firstWhere(
            (r) => r['room_id'] == rid,
            orElse: () => groupRooms.first,
          );
          reply({
            'state': {
              ...room,
              'pending_approvals': groupApprovals[rid] ?? const [],
            },
          });
        case 'groups.log':
          final rid = params['room_id']?.toString() ?? '';
          final since = (params['since_seq'] as num?)?.toInt() ?? 0;
          final all = groupMessages[rid] ?? const <Map<String, dynamic>>[];
          final filtered = all
              .where((m) => ((m['seq'] as num?)?.toInt() ?? 0) > since)
              .toList();
          final lastSeq = all.isEmpty
              ? since
              : (all.last['seq'] as num?)?.toInt() ?? since;
          reply({'messages': filtered, 'last_seq': lastSeq});
        case 'groups.send':
          final rid = params['room_id']?.toString() ?? '';
          final list = groupMessages.putIfAbsent(rid, () => []);
          final nextSeq = list.isEmpty ? 1 : ((list.last['seq'] as int) + 1);
          final payloadMap = params['payload'] is Map
              ? (params['payload'] as Map).cast<String, dynamic>()
              : const <String, dynamic>{};
          list.add({
            'seq': nextSeq,
            'sender_id': 'user',
            'sender_name': '我',
            'sender_kind': 'user',
            'text': payloadMap['text'] ?? params['text'] ?? '',
            'timestamp': '刚刚',
          });
          reply({'ok': true, 'seq': nextSeq});
        case 'groups.approve':
          final rid = params['room_id']?.toString() ?? '';
          final aid = (params['approval_id'] ?? params['request_id'] ?? '').toString();
          groupApprovals[rid]?.removeWhere((a) => a['approval_id'] == aid);
          for (final r in groupRooms) {
            if (r['room_id'] == rid) {
              r['pending_approvals_count'] = groupApprovals[rid]?.length ?? 0;
              r['status'] = 'running';
            }
          }
          groupControlHistory.add('approve:$aid:${params['choice']}');
          reply({'ok': true});
        case 'groups.continue':
        case 'groups.stop':
        case 'groups.retry':
        case 'groups.discard':
          final rid = params['room_id']?.toString() ?? '';
          final verb = method.split('.').last;
          groupControlHistory.add('$verb:$rid');
          for (final r in groupRooms) {
            if (r['room_id'] == rid) {
              r['status'] = verb == 'stop' ? 'paused' : 'running';
            }
          }
          reply({'ok': true});
        case 'groups.rename':
          final rid = params['room_id']?.toString() ?? '';
          for (final r in groupRooms) {
            if (r['room_id'] == rid) r['name'] = params['name'];
          }
          reply({'ok': true});
        case 'groups.context':
          final rid = params['room_id']?.toString() ?? '';
          for (final r in groupRooms) {
            if (r['room_id'] == rid) {
              if (params['goal'] != null) r['goal'] = params['goal'];
              if (params['notes'] != null) r['notes'] = params['notes'];
            }
          }
          reply({'ok': true});
        case 'groups.members.update':
          final rid = params['room_id']?.toString() ?? '';
          final mems = ((params['members'] as List?) ?? const [])
              .map((m) => {'id': m.toString(), 'display_name': m.toString()})
              .toList();
          for (final r in groupRooms) {
            if (r['room_id'] == rid) r['members'] = mems;
          }
          reply({'ok': true});
        case 'groups.disband':
          final rid = params['room_id']?.toString() ?? '';
          groupRooms.removeWhere((r) => r['room_id'] == rid);
          reply({'ok': true});

        // Wake Word RPCs
        case 'wake.status':
          reply({
            'enabled': wakeRunning,
            'running': wakeRunning,
            'paused': wakePaused,
            'phrase': wakePhrase,
            'sensitivity': 0.65,
          });
        case 'wake.start':
          wakeRunning = true;
          wakePaused = false;
          if (params['phrase'] is String) {
            wakePhrase = params['phrase'] as String;
          }
          reply({
            'enabled': true,
            'running': true,
            'paused': false,
            'phrase': wakePhrase,
            'sensitivity': 0.65,
          });
        case 'wake.stop':
          wakeRunning = false;
          wakePaused = false;
          reply({
            'enabled': false,
            'running': false,
            'paused': false,
            'phrase': wakePhrase,
            'sensitivity': 0.65,
          });
        case 'wake.pause':
          wakePaused = true;
          reply({
            'enabled': wakeRunning,
            'running': wakeRunning,
            'paused': true,
            'phrase': wakePhrase,
            'sensitivity': 0.65,
          });
        case 'wake.resume':
          wakePaused = false;
          reply({
            'enabled': wakeRunning,
            'running': wakeRunning,
            'paused': false,
            'phrase': wakePhrase,
            'sensitivity': 0.65,
          });

        // Display RPCs
        case 'display.status':
          reply({
            'installed': displayInstalled,
            'running': displayRunning,
            'width': 1280,
            'height': 800,
            'control_owner': displayOwner,
            'lease_holder': displayLeaseViewer,
            'lease_expires_in': displayLeaseTtl,
          });
        case 'display.start':
          displayRunning = true;
          reply({
            'installed': true,
            'running': true,
            'width': 1280,
            'height': 800,
            'control_owner': displayOwner,
          });
        case 'display.stop':
          displayRunning = false;
          displayOwner = 'agent';
          reply({
            'installed': true,
            'running': false,
            'width': 1280,
            'height': 800,
            'control_owner': 'agent',
          });
        case 'display.install':
          displayInstalled = true;
          reply({'ok': true, 'message': 'Xvnc 运行时安装完成'});
        case 'display.observe':
          reply({
            'display_ticket': 'disp-tkt-7788',
            'viewer_id': 'viewer-mobile-01',
            'width': 1280,
            'height': 800,
          });
        case 'display.thumbnail':
          reply({
            'image_base64': _kTinyPngBase64,
            'mime_type': 'image/png',
            'width': 1280,
            'height': 800,
            'captured_at': '21:20:05',
          });
        case 'display.lease.acquire':
          displayOwner = 'human';
          displayLeaseViewer =
              params['viewer_id']?.toString() ?? 'viewer-mobile-01';
          displayLeaseTtl = (params['ttl_seconds'] as num?)?.toInt() ?? 120;
          reply({
            'owner': 'human',
            'viewer_id': displayLeaseViewer,
            'ttl_seconds': displayLeaseTtl,
            'message': '人工接管租约已生效',
          });
        case 'display.lease.release':
          displayOwner = 'agent';
          displayLeaseViewer = '';
          displayLeaseTtl = null;
          reply({
            'owner': 'agent',
            'message': '已交还控制权给智能体',
          });
        default:
          reply({'ok': true});
      }
    });
  }

  void _handleTranscribeWs(WebSocket ws) {
    var bytesCount = 0;
    ws.add(jsonEncode({'type': 'ready'}));
    ws.listen((frame) {
      if (frame is List<int>) {
        bytesCount += frame.length;
        ws.add(jsonEncode({'type': 'partial', 'text': '正在识别 $bytesCount 字节…'}));
      } else if (frame is String) {
        final msg = jsonDecode(frame) as Map<String, dynamic>;
        if (msg['type'] == 'commit' || msg['type'] == 'stop') {
          ws.add(
            jsonEncode({
              'type': 'final',
              'text': '已完成流式转写（$bytesCount 字节 PCM）',
              'is_final': true,
            }),
          );
        }
      }
    });
  }

  void _handleSpeakWs(WebSocket ws) {
    ws.listen((frame) {
      if (frame is! String) return;
      final msg = jsonDecode(frame) as Map<String, dynamic>;
      final type = msg['type']?.toString();
      if (type == 'speak') {
        final uid = msg['utterance_id']?.toString() ?? 'u1';
        ws.add(
          jsonEncode({
            'type': 'audio_start',
            'utterance_id': uid,
            'sample_rate': 24000,
          }),
        );
        ws.add(Uint8List.fromList([1, 2, 3, 4, 5, 6]));
        ws.add(jsonEncode({'type': 'audio_end', 'utterance_id': uid}));
      } else if (type == 'stop' || type == 'cancel') {
        ws.add(jsonEncode({'type': 'audio_end', 'cancelled': true}));
      }
    });
  }

  void _handleDisplayWs(WebSocket ws) {
    ws.listen((frame) {
      if (frame is List<int>) {
        ws.add(Uint8List.fromList(frame));
      }
    });
  }

  Future<void> _json(
    HttpRequest req,
    int status,
    Map<String, dynamic> payload,
  ) async {
    req.response.statusCode = status;
    req.response.headers.contentType = ContentType.json;
    req.response.write(jsonEncode(payload));
    await req.response.close();
  }
}

const ManagedHost _kLocalTestHost = ManagedHost(
  id: 'local',
  name: '本机主机',
  address: '',
  latency: '--',
  online: true,
  bridged: true,
  isLocal: true,
);

const ManagedHost _kRemoteTestHost = ManagedHost(
  id: 'remote-1',
  name: '远端工作站',
  address: 'http://127.0.0.1:9120',
  latency: '12ms',
  online: true,
  bridged: true,
  isLocal: false,
  kernelId: 'hermes',
);

class _TestAppController extends GrassBagController {
  _TestAppController(GrassBagAppState initialState) {
    state = initialState;
  }
}

Widget _wrapTestApp(
  Widget child, {
  required GrassBagAppState appState,
  Brightness brightness = Brightness.light,
}) {
  return ProviderScope(
    overrides: [
      appProvider.overrideWith((_) => _TestAppController(appState)),
    ],
    child: MaterialApp(
      theme: GrassBagTokens.resolve(
        GrassBagAccent.teal,
        brightness,
      ).toMaterialTheme(),
      builder: (ctx, c) => MediaQuery(
        data: MediaQuery.of(ctx).copyWith(disableAnimations: true),
        child: c!,
      ),
      home: child,
    ),
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('Milestone 4-B: Neutral Ecosystem Ports (Loopback Gateway E2E)', () {
    late _LoopbackEcosystemGateway gw;
    late HermesKernelClient client;

    setUp(() async {
      gw = await _LoopbackEcosystemGateway.start();
      client = HermesKernelClient(
        KernelClientConfig(
          endpoint: HostEndpoint.http(baseUri: gw.baseUri, token: 'test-token'),
          authMode: 'token',
          autoReconnect: false,
        ),
      );
    });

    tearDown(() async {
      await client.dispose();
      await gw.close();
    });

    test(
      'KernelGatewayPort covers 21 platforms, onboarding, pairings, webhooks & persistent group chats',
      () async {
        final port = client.gatewayPort;

        // 1. 21 messaging platforms, signature, save & connectivity test
        final platforms = await port.listPlatforms();
        expect(platforms.length, greaterThanOrEqualTo(21));
        expect(
          platforms.firstWhere((p) => p.id == 'telegram').connected,
          isTrue,
        );
        expect(await port.getPlatformsSignature(), 'sig-v1-20261228');

        await port.savePlatformConfig('matrix', {
          'enabled': true,
          'homeserver_url': 'https://matrix.example.org',
        });
        expect(await port.getPlatformsSignature(), 'sig-v2-matrix');

        final testRes = await port.testPlatform('telegram');
        expect(testRes.ok, isTrue);
        expect(testRes.latencyMs, 42);
        expect(testRes.botIdentity, '@telegram_gateway_bot');

        // 2. WhatsApp QR onboarding flow (start -> poll -> apply -> cancel)
        final onb = await port.startPlatformOnboarding('whatsapp');
        expect(onb.status, 'qr_ready');
        expect(onb.pairingCode, 'WA-4829-K7');
        final polled = await port.pollPlatformOnboarding(onb.id);
        expect(polled.canApply, isTrue);
        final applied = await port.applyPlatformOnboarding(onb.id);
        expect(applied.status, 'applied');
        await port.cancelPlatformOnboarding(onb.id);

        // 3. Pairings (list -> approve -> revoke -> clear-pending)
        final p0 = await port.loadPairings();
        expect(p0.pending, hasLength(1));
        expect(p0.approved, hasLength(1));
        await port.approvePairing('PAIR-8492');
        final p1 = await port.loadPairings();
        expect(p1.pending, isEmpty);
        expect(p1.approved, hasLength(2));
        await port.revokePairing('PAIR-1001');
        expect((await port.loadPairings()).approved, hasLength(1));
        await port.clearPendingPairings();

        // 4. Webhooks (list -> global toggle -> per-hook toggle)
        final hooks0 = await port.listWebhooks();
        expect(hooks0.globalEnabled, isTrue);
        expect(hooks0.webhooks, hasLength(2));
        await port.setWebhooksGlobalEnabled(false);
        await port.setWebhookEnabled('sentry-alerts', enabled: true);
        final hooks1 = await port.listWebhooks();
        expect(hooks1.globalEnabled, isFalse);
        expect(
          hooks1.webhooks.firstWhere((w) => w.name == 'sentry-alerts').enabled,
          isTrue,
        );

        // 5. Persistent Group Chats (list/create/send/log since_seq/state/approve/continue/stop/retry/rename/context/members/disband)
        final groups = await port.listGroupChats(includeAll: true);
        expect(groups, hasLength(1));
        final roomId = groups.first.roomId;

        final state0 = await port.loadGroupState(roomId);
        expect(state0.pendingApprovals, hasLength(1));
        final log0 = await port.loadGroupLog(roomId);
        expect(log0.messages, hasLength(2));
        expect(log0.lastSeq, 2);

        await port.sendGroupMessage(roomId, '@reviewer 请确认单测边界');
        final logDelta = await port.loadGroupLog(roomId, sinceSeq: log0.lastSeq);
        expect(logDelta.messages, hasLength(1));
        expect(logDelta.messages.single.seq, 3);

        await port.approveGroupAction(roomId, 'grp-app-99', choice: 'once');
        expect((await port.loadGroupState(roomId)).pendingApprovals, isEmpty);

        await port.continueGroupChat(roomId);
        await port.stopGroupChat(roomId);
        await port.retryGroupChat(roomId);
        await port.discardGroupChat(roomId);
        await port.renameGroupChat(roomId, 'M4-B 最终验收群');
        await port.updateGroupContext(roomId, goal: '全部 5/5 CI 绿灯');
        await port.updateGroupMembers(roomId, ['architect', 'reviewer']);

        final created = await port.createGroupChat(
          name: '临时压测群',
          members: ['architect', 'gpu-bench'],
          goal: '验证并发',
        );
        expect(created.name, '临时压测群');
        await port.disbandGroupChat(created.roomId);
        expect(gw.groupControlHistory, containsAll(['approve:grp-app-99:once', 'continue:$roomId', 'stop:$roomId', 'retry:$roomId']));
      },
    );

    test(
      'KernelVoiceLivePort covers voice config, 4 realtime engines session/release, streaming STT/TTS & wake word',
      () async {
        final port = client.voiceLivePort;

        final cfg = await port.loadVoiceConfig();
        expect(cfg.serverHeldKeys, isTrue);
        expect(cfg.lanDirectAvailable, isTrue);

        final status = await port.loadVoiceLiveStatus();
        expect(status.engines.map((e) => e.id), [
          'gpt-live',
          'gemini-live',
          'grok-voice',
          'elevenlabs-realtime',
        ]);

        final geminiModels = await port.listRealtimeModels('gemini-live');
        expect(geminiModels.first.id, 'gemini-2.5-flash-native-audio');
        final elVoices = await port.listVoices('elevenlabs-realtime');
        expect(elVoices.first.name, 'Rachel');

        for (final engId in const [
          'gpt-live',
          'gemini-live',
          'grok-voice',
          'elevenlabs-realtime',
        ]) {
          final sess = await port.startVoiceLiveSession(engineId: engId);
          expect(sess.engineId, engId);
          await port.releaseVoiceLiveSession(sess.sessionId);
        }
        expect(gw.createdVoiceEngines, hasLength(4));

        // Streaming STT
        final stt = await port.openTranscribeStream();
        final finalText = Completer<String>();
        final sttSub = stt.events.listen((ev) {
          if (ev.isFinal && ev.text != null && !finalText.isCompleted) {
            finalText.complete(ev.text!);
          }
        });
        stt.sendPcm(Uint8List(160));
        stt.commit();
        expect(
          await finalText.future.timeout(const Duration(seconds: 5)),
          contains('160'),
        );
        await sttSub.cancel();
        await stt.close();

        // Streaming TTS + Barge-in stop
        final tts = await port.openSpeakStream();
        final receivedPcm = <int>[];
        final ttsDone = Completer<void>();
        final ttsSub = tts.events.listen((ev) {
          if (ev.pcmBytes != null) receivedPcm.addAll(ev.pcmBytes!);
          if (ev.type == 'audio_end' && !ttsDone.isCompleted) {
            ttsDone.complete();
          }
        });
        tts.speak('测试语音播报', utteranceId: 'u-1');
        await ttsDone.future.timeout(const Duration(seconds: 5));
        expect(receivedPcm, [1, 2, 3, 4, 5, 6]);
        tts.bargeInStop(utteranceId: 'u-1');
        await ttsSub.cancel();
        await tts.close();

        // Wake word lifecycle
        expect((await port.loadWakeStatus()).running, isTrue);
        expect((await port.pauseWake()).paused, isTrue);
        expect((await port.resumeWake()).paused, isFalse);
        expect((await port.stopWake()).running, isFalse);
        expect((await port.startWake(phrase: 'Hey Studio')).running, isTrue);
      },
    );

    test(
      'KernelRemoteScreenPort covers status, start/stop/install, observe, thumbnail, takeover lease & RFB stream',
      () async {
        final port = client.remoteScreenPort;

        final st0 = await port.loadStatus();
        expect(st0.running, isTrue);
        expect(st0.isHumanControl, isFalse);

        final ticket = await port.observeScreen();
        expect(ticket.displayTicket, 'disp-tkt-7788');
        expect(ticket.viewerId, 'viewer-mobile-01');
        expect(ticket.wsUrl, contains('/api/display/ws'));

        final thumb = await port.fetchThumbnail();
        expect(thumb.bytes, isNotEmpty);

        final acquired = await port.acquireControlLease(
          viewerId: ticket.viewerId,
          ttlSeconds: 90,
        );
        expect(acquired.isHumanControl, isTrue);
        expect((await port.loadStatus()).isHumanControl, isTrue);

        final released = await port.releaseControlLease(
          viewerId: ticket.viewerId,
        );
        expect(released.isHumanControl, isFalse);

        // Live RFB WebSocket echo
        final stream = await port.openDisplayStream();
        final echoed = Completer<Uint8List>();
        final sub = stream.rfbFrames.listen((f) {
          if (!echoed.isCompleted) echoed.complete(f);
        });
        stream.sendRfb(Uint8List.fromList([5, 1, 0, 10, 0, 20]));
        expect(
          await echoed.future.timeout(const Duration(seconds: 5)),
          [5, 1, 0, 10, 0, 20],
        );
        await sub.cancel();
        await stream.close();

        expect((await port.stopScreen()).running, isFalse);
        expect((await port.startScreen()).running, isTrue);
        expect(await port.installScreen(), contains('安装完成'));
      },
    );

    test(
      'KernelGitReviewPort covers all Git review, branch/worktree, diff, stage/unstage/revert, commit/push, PR & Linear issue routes',
      () async {
        final port = client.gitReviewPort;
        const cwd = '/srv/grassbag-m4b';

        final st = await port.loadStatus(cwd: cwd);
        expect(st.branch, 'feat/m4b-ecosystem');
        expect(st.stagedCount, 1);
        expect(st.unstagedCount, 1);

        final branches = await port.listBranches(cwd: cwd);
        expect(branches.map((b) => b.name), contains('main'));
        expect(await port.listBaseBranches(cwd: cwd), contains('main'));

        final worktrees = await port.listWorktrees(cwd: cwd);
        expect(worktrees, hasLength(2));
        await port.addWorktree(cwd: cwd, path: '/srv/wt-test', branch: 'test');
        expect(await port.listWorktrees(cwd: cwd), hasLength(3));
        await port.removeWorktree(cwd: cwd, path: '/srv/wt-test');
        expect(await port.listWorktrees(cwd: cwd), hasLength(2));

        final files = await port.listReviewFiles(cwd: cwd);
        expect(files, hasLength(2));

        final diff = await port.loadFileDiff(
          cwd: cwd,
          path: 'app/lib/ui/features/git_review_page.dart',
        );
        expect(diff.diffText, contains('Pocket Git Review & PR'));

        await port.stageFiles(
          cwd: cwd,
          paths: ['app/lib/ui/features/git_review_page.dart'],
        );
        expect((await port.listReviewFiles(cwd: cwd)).every((f) => f.staged), isTrue);

        await port.unstageFiles(
          cwd: cwd,
          paths: ['app/lib/ui/features/git_review_page.dart'],
        );
        expect(
          (await port.listReviewFiles(cwd: cwd)).where((f) => !f.staged),
          hasLength(1),
        );

        final ctx = await port.loadCommitContext(cwd: cwd);
        expect(ctx['recent_commits'], isNotEmpty);
        final ship = await port.loadShipInfo(cwd: cwd);
        expect(ship.baseBranch, 'main');

        final sha = await port.commit(cwd: cwd, message: 'feat: pocket review');
        expect(sha, 'a1b2c3d');
        final pushMsg = await port.push(cwd: cwd);
        expect(pushMsg, contains('origin/'));
        expect(gw.pushCount, 1);

        final gh = await port.loadGitHubAuth(cwd: cwd);
        expect(gh.authenticated, isTrue);
        expect(gh.username, 'moduqishi');

        expect(await port.loadGitHubPr(cwd: cwd), isNull);
        final pr = await port.createPullRequest(
          cwd: cwd,
          title: 'feat: M4-B 收官',
          body: '质量门禁 5/5 绿灯',
          baseBranch: 'main',
        );
        expect(pr.number, 784);
        expect((await port.loadGitHubPr(cwd: cwd))?.number, 784);
        expect(await port.listPullRequests(cwd: cwd), hasLength(1));

        final issue = await port.loadLinearIssue('ENG-357');
        expect(issue?.identifier, 'ENG-357');

        await port.revertFiles(
          cwd: cwd,
          paths: ['app/lib/ui/features/git_review_page.dart'],
        );
        await port.switchBranch(cwd: cwd, branch: 'main');
        expect((await port.loadStatus(cwd: cwd)).branch, 'main');
      },
    );
  });

  group('Milestone 4-B: 4 Native Liquid Glass Panels Widget Tests', () {
    late _LoopbackEcosystemGateway gw;
    late HermesKernelClient client;
    const enabledState = GrassBagAppState(
      kernel: HermesKernelAdapter.instance,
      glassTier: GrassBagGlassTier.solid,
      hosts: <ManagedHost>[_kLocalTestHost, _kRemoteTestHost],
      activeHostId: 'remote-1',
      connectionPhase: ConnectionPhase.connected,
    );

    setUp(() async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      gw = await _LoopbackEcosystemGateway.start();
      client = HermesKernelClient(
        KernelClientConfig(
          endpoint: HostEndpoint.http(baseUri: gw.baseUri, token: 'test-token'),
          authMode: 'token',
          autoReconnect: false,
        ),
      );
    });

    tearDown(() async {
      await client.dispose();
      await gw.close();
    });

    testWidgets(
      'GatewayCenterPage renders 21 platforms, pairing/webhooks, and group chat with inline approval',
      (tester) async {
        tester.view.physicalSize = const Size(430, 920);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        await tester.runAsync(() async {
          await tester.pumpWidget(
            _wrapTestApp(
              GatewayCenterPage(gatewayPortOverride: client.gatewayPort),
              appState: enabledState,
            ),
          );
          await Future<void>.delayed(const Duration(milliseconds: 120));
        });
        await tester.pumpAndSettle();

        expect(find.text('多渠道网关与群聊'), findsOneWidget);
        expect(find.textContaining('21 渠道消息网关全景'), findsOneWidget);
        expect(find.text('Telegram'), findsOneWidget);
        expect(find.text('WhatsApp'), findsOneWidget);

        // Switch to Pairing & Webhooks tab
        await tester.tap(find.textContaining('配对与钩子'));
        await tester.pumpAndSettle();
        expect(find.text('PAIR-8492'), findsOneWidget);
        expect(find.text('GitHub CI 失败告警'), findsOneWidget);

        // Approve pending pairing
        await tester.runAsync(() async {
          await tester.tap(find.text('批准配对'));
          await Future<void>.delayed(const Duration(milliseconds: 80));
        });
        await tester.pumpAndSettle();
        expect(find.text('当前没有待审批的外部设备或用户配对请求'), findsOneWidget);

        // Switch to Persistent Group Chats tab and open room
        await tester.tap(find.textContaining('常驻群聊'));
        await tester.pumpAndSettle();
        expect(find.text('M4-B 发布评审与压测群'), findsOneWidget);

        await tester.runAsync(() async {
          await tester.tap(find.text('M4-B 发布评审与压测群'));
          await Future<void>.delayed(const Duration(milliseconds: 120));
        });
        await tester.pumpAndSettle();

        expect(find.textContaining('群内命令审批'), findsOneWidget);
        expect(find.text('继续讨论'), findsOneWidget);

        // Approve inline group command card
        await tester.runAsync(() async {
          await tester.tap(find.text('允许一次'));
          await Future<void>.delayed(const Duration(milliseconds: 120));
        });
        await tester.pumpAndSettle();
        expect(find.textContaining('群内命令审批'), findsNothing);
      },
    );

    testWidgets(
      'VoiceLivePage renders 4 realtime engines, starts/releases session, and controls Wake Word',
      (tester) async {
        tester.view.physicalSize = const Size(430, 920);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        await tester.runAsync(() async {
          await tester.pumpWidget(
            _wrapTestApp(
              VoiceLivePage(voicePortOverride: client.voiceLivePort),
              appState: enabledState,
            ),
          );
          await Future<void>.delayed(const Duration(milliseconds: 120));
        });
        await tester.pumpAndSettle();

        expect(find.text('实时语音与声控'), findsOneWidget);
        expect(find.text('服务端安全持钥'), findsOneWidget);
        expect(find.text('局域网直连可用'), findsOneWidget);
        expect(find.text('GPT-Live'), findsOneWidget);
        expect(find.text('Gemini Live'), findsOneWidget);
        expect(find.text('Grok Voice'), findsOneWidget);
        expect(find.text('ElevenLabs Realtime'), findsOneWidget);
        expect(find.text('唤醒词（Wake Word）'), findsOneWidget);

        // Start realtime call and hang up
        await tester.runAsync(() async {
          await tester.tap(find.text('开始实时通话'));
          await Future<void>.delayed(const Duration(milliseconds: 100));
        });
        await tester.pumpAndSettle();
        expect(find.text('挂断通话'), findsOneWidget);

        await tester.runAsync(() async {
          await tester.tap(find.text('挂断通话'));
          await Future<void>.delayed(const Duration(milliseconds: 100));
        });
        await tester.pumpAndSettle();
        expect(find.text('开始实时通话'), findsOneWidget);

        // Trigger Barge-in
        await tester.tap(find.text('瞬时打断'));
        await tester.pumpAndSettle();
        expect(find.textContaining('Barge-in'), findsOneWidget);
      },
    );

    testWidgets(
      'RemoteScreenPage renders status, acquires takeover lease with confirmation, and hands back',
      (tester) async {
        tester.view.physicalSize = const Size(430, 920);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        await tester.runAsync(() async {
          await tester.pumpWidget(
            _wrapTestApp(
              RemoteScreenPage(
                remoteScreenPortOverride: client.remoteScreenPort,
                enableThumbnailPolling: false,
              ),
              appState: enabledState,
            ),
          );
          await Future<void>.delayed(const Duration(milliseconds: 120));
        });
        await tester.pumpAndSettle();

        expect(find.text('远程虚拟屏幕'), findsOneWidget);
        expect(find.text('1280x800'), findsOneWidget);
        expect(find.text('Agent 控制中'), findsOneWidget);
        expect(find.text('人工接管'), findsOneWidget);

        // Take Over with safety confirmation dialog
        await tester.tap(find.text('人工接管'));
        await tester.pumpAndSettle();
        expect(find.text('确认人工接管远程屏幕？'), findsOneWidget);

        await tester.runAsync(() async {
          await tester.tap(find.text('确认接管'));
          await tester.pump();
          await Future<void>.delayed(const Duration(milliseconds: 150));
        });
        await tester.pumpAndSettle();
        expect(find.text('人工接管中'), findsOneWidget);
        expect(find.text('交还 Agent'), findsOneWidget);

        // Hand back to Agent
        await tester.tap(find.text('交还 Agent'));
        await tester.pumpAndSettle();
        expect(find.text('确认交还控制权给 Agent？'), findsOneWidget);

        await tester.runAsync(() async {
          await tester.tap(find.text('交还 Agent').last);
          await tester.pump();
          await Future<void>.delayed(const Duration(milliseconds: 150));
        });
        await tester.pumpAndSettle();
        expect(find.text('Agent 控制中'), findsOneWidget);
      },
    );

    testWidgets(
      'GitReviewPage renders staged/unstaged files, red-green diff, commit, push, and PR creation',
      (tester) async {
        tester.view.physicalSize = const Size(430, 920);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        await tester.runAsync(() async {
          await tester.pumpWidget(
            _wrapTestApp(
              GitReviewPage(
                initialCwd: '/srv/grassbag-m4b',
                initialLinearIssueId: 'ENG-357',
                initialExpandedDiffPath:
                    'app/lib/ui/features/git_review_page.dart',
                gitReviewPortOverride: client.gitReviewPort,
              ),
              appState: enabledState,
            ),
          );
          await Future<void>.delayed(const Duration(milliseconds: 150));
        });
        await tester.pumpAndSettle();

        expect(find.text('Git Review & PR'), findsOneWidget);
        expect(find.text('GH @moduqishi'), findsOneWidget);
        expect(find.text('ENG-357'), findsOneWidget);
        expect(find.textContaining('已暂存 Staged (1)'), findsOneWidget);
        expect(find.textContaining('未暂存 Unstaged (1)'), findsOneWidget);
        expect(find.textContaining('Pocket Git Review & PR'), findsOneWidget);

        // Scroll to Create PR button & submit
        final createPrBtn = find.text('创建 PR');
        await tester.drag(find.byType(CustomScrollView), const Offset(0, -450));
        await tester.pumpAndSettle();
        await tester.ensureVisible(createPrBtn);
        await tester.pumpAndSettle();
        await tester.tap(createPrBtn);
        await tester.pumpAndSettle();
        expect(find.text('创建 GitHub Pull Request'), findsOneWidget);

        await tester.runAsync(() async {
          await tester.tap(find.text('创建 PR').last);
          await Future<void>.delayed(const Duration(milliseconds: 120));
        });
        await tester.pumpAndSettle();

        expect(find.textContaining('#784'), findsAtLeastNWidgets(1));
        expect(find.text('在 GitHub 打开 PR'), findsOneWidget);
      },
    );
  });

  group('Milestone 4-B: DSH Zero-Exposure & Neutrality Invariant Guard', () {
    testWidgets(
      'DSH kernel hides all M4-B entries in AllFeaturesPage and SettingsPage with zero regression',
      (tester) async {
        SharedPreferences.setMockInitialValues(<String, Object>{});
        const dshState = GrassBagAppState(
          kernel: DshKernelAdapter.instance,
          glassTier: GrassBagGlassTier.solid,
          hosts: <ManagedHost>[_kLocalTestHost],
          activeHostId: 'local',
          connectionPhase: ConnectionPhase.connected,
        );
        final probeCtrl = _TestAppController(dshState);
        expect(probeCtrl.gatewayPort, isNull);
        expect(probeCtrl.voiceLivePort, isNull);
        expect(probeCtrl.remoteScreenPort, isNull);
        expect(probeCtrl.gitReviewPort, isNull);
        probeCtrl.dispose();

        await tester.pumpWidget(
          _wrapTestApp(
            AllFeaturesPage(
              onOpenTerminal: () {},
              onOpenSessionDetail: () {},
              onOpenHosts: () {},
              onOpenPlugins: () {},
              onOpenPhoneControl: () {},
              onOpenWebUi: () {},
            ),
            appState: dshState,
          ),
        );
        await tester.pumpAndSettle();

        expect(find.text('多渠道网关与群聊'), findsNothing);
        expect(find.text('实时语音对话'), findsNothing);
        expect(find.text('远程虚拟屏幕'), findsNothing);
        expect(find.text('Git 审阅与 PR'), findsNothing);

        await tester.pumpWidget(
          _wrapTestApp(
            SettingsPage(
              onOpenWebUi: () {},
            ),
            appState: dshState,
          ),
        );
        await tester.pumpAndSettle();

        expect(find.text('多渠道网关与群聊'), findsNothing);
        expect(find.text('实时语音对话'), findsNothing);
        expect(find.text('远程虚拟屏幕'), findsNothing);
        expect(find.text('Git 审阅与 PR 工作台'), findsNothing);
      },
    );

    test(
      'all new UI panels and neutral kernel contract files contain zero concrete kernel literals',
      () {
        final neutralFiles = <String>[
          'lib/kernel/agent_kernel_port.dart',
          'lib/kernel/kernel_feature_models.dart',
          'lib/ui/features/gateway_center_page.dart',
          'lib/ui/features/voice_live_sheet.dart',
          'lib/ui/features/remote_screen_page.dart',
          'lib/ui/features/git_review_page.dart',
        ];
        final forbiddenRe = RegExp(r'hermes', caseSensitive: false);
        for (final rel in neutralFiles) {
          final f = File(rel);
          expect(f.existsSync(), isTrue, reason: 'Missing file $rel');
          final content = f.readAsStringSync();
          expect(
            forbiddenRe.hasMatch(content),
            isFalse,
            reason: 'Found forbidden concrete kernel name in neutral file $rel',
          );
        }
      },
    );
  });
}
