import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:gbridge_client/gbridge_client.dart';
import 'package:grassbag/kernel/agent_kernel_port.dart';
import 'package:grassbag/kernel/hermes/hermes_kernel_client.dart';

/// Strict byte-level mock server replicating the REAL `NousResearch/hermes-agent`
/// FastAPI routers & canonical WebSocket gateway (`tui_gateway/ws.py`).
///
/// Unlike legacy mocks, this server rejects wrong HTTP methods, missing `?profile=`
/// scopes on cross-profile sessions, or invented paths with 404/400 so any drift
/// from upstream Hermes immediately fails CI.
class _StrictRealHermesServer {
  _StrictRealHermesServer._(this._server);

  final HttpServer _server;
  Uri get baseUri => Uri.parse('http://127.0.0.1:${_server.port}');

  bool simulateOldServer404s = false;
  final List<Map<String, dynamic>> recordedHttp = <Map<String, dynamic>>[];
  final List<Map<String, dynamic>> recordedRpcs = <Map<String, dynamic>>[];
  final List<WebSocket> sockets = <WebSocket>[];

  String currentProvider = 'openrouter';
  String currentModel = 'anthropic/claude-sonnet-4';
  String currentReasoning = 'high';

  static Future<_StrictRealHermesServer> start() async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final srv = _StrictRealHermesServer._(server);
    server.listen(srv._handle);
    return srv;
  }

  Future<void> close() async {
    for (final ws in List<WebSocket>.from(sockets)) {
      try {
        await ws.close(1000, 'test_done');
      } catch (_) {}
    }
    sockets.clear();
    await _server.close(force: true);
  }

  void pushCanonicalEvent(
    String type,
    Map<String, dynamic> payload, {
    String? sessionId,
    int? seq,
    int? executionGeneration,
  }) {
    sockets.last.add(jsonEncode(<String, dynamic>{
      'jsonrpc': '2.0',
      'method': 'event',
      'params': <String, dynamic>{
        'type': type,
        if (sessionId != null) 'session_id': sessionId,
        if (seq != null) 'seq': seq,
        if (executionGeneration != null)
          'execution_generation': executionGeneration,
        'payload': payload,
      },
    }));
  }

  Future<void> _handle(HttpRequest req) async {
    final path = req.uri.path;
    final method = req.method.toUpperCase();
    final query = Map<String, String>.from(req.uri.queryParameters);

    if (WebSocketTransformer.isUpgradeRequest(req) && path == '/api/ws') {
      final ws = await WebSocketTransformer.upgrade(
        req,
        protocolSelector: (protos) =>
            protos.contains('hermes-gateway-v1') ? 'hermes-gateway-v1' : null,
      );
      sockets.add(ws);
      // Real `tui_gateway/ws.py`: gateway.ready wrapped in `method: "event"`.
      ws.add(jsonEncode(<String, dynamic>{
        'jsonrpc': '2.0',
        'method': 'event',
        'params': <String, dynamic>{
          'type': 'gateway.ready',
          'payload': <String, dynamic>{
            'replay_epoch': 'ep-real-1',
            'resumed_handshake': true,
            'session_authority': true,
            'heartbeat': true,
            'change_events': true,
          },
        },
      }));
      ws.listen((dynamic raw) => _handleWsMessage(ws, raw));
      return;
    }

    final rawBody = await utf8.decoder.bind(req).join();
    final body = rawBody.trim().isNotEmpty
        ? (jsonDecode(rawBody) as Map).cast<String, dynamic>()
        : const <String, dynamic>{};
    recordedHttp.add(<String, dynamic>{
      'method': method,
      'path': path,
      'query': query,
      'body': body,
    });

    if (method == 'GET' && path == '/api/health') {
      return _json(req, 200, {'ok': true, 'version': '0.24.2', 'auth_required': false});
    }
    if (method == 'GET' && path == '/api/status') {
      return _json(req, 200, {
        'version': '0.24.2',
        'gateway_running': true,
        'gateway_state': 'running',
        'overall': 'healthy',
        'auth_required': false,
      });
    }
    if (method == 'GET' && path == '/api/host/identity') {
      return _json(req, 200, {
        'install_id': 'real-host-42',
        'profile': 'default',
        'surface': 'webapp',
        'hostname': 'hermes-real-box',
      });
    }
    if (method == 'POST' && path == '/api/auth/ws-ticket') {
      return _json(req, 200, {'ticket': 'real-ws-ticket-1', 'ttl_seconds': 30});
    }

    // ── Module 1: Real `hermes_cli/web_routers/models.py` ──
    if (method == 'GET' && path == '/api/model/options') {
      return _json(req, 200, {
        'provider': currentProvider,
        'model': currentModel,
        'providers': [
          {
            'slug': 'openrouter',
            'name': 'OpenRouter',
            'authenticated': true,
            'is_current': currentProvider == 'openrouter',
            'models': [
              'anthropic/claude-sonnet-4',
              'openai/gpt-5',
            ],
            'capabilities': {
              'anthropic/claude-sonnet-4': {
                'reasoning': true,
                'can_disable_reasoning': true,
                'reasoning_efforts': ['low', 'medium', 'high'],
                'context_window': 200000,
                'vision': true,
              },
              'openai/gpt-5': {
                'reasoning': true,
                'can_disable_reasoning': false,
                'reasoning_efforts': ['low', 'medium', 'high', 'xhigh'],
                'context_window': 400000,
                'vision': true,
              },
            },
          },
          {
            'slug': 'anthropic',
            'name': 'Anthropic',
            'authenticated': false,
            'is_current': false,
            'models': ['claude-opus-4'],
            'capabilities': {
              'claude-opus-4': {'reasoning': true, 'context_window': 200000},
            },
          },
          {
            'slug': 'nous',
            'name': 'Nous Research',
            'authenticated': true,
            'is_current': currentProvider == 'nous',
            'models': ['hermes-4-405b'],
            'capabilities': {
              'hermes-4-405b': {'reasoning': false, 'context_window': 131072},
            },
          },
        ],
      });
    }
    if (method == 'GET' && path == '/api/model/info') {
      return _json(req, 200, {
        'provider': currentProvider,
        'model': currentModel,
        'reasoning_effort': currentReasoning,
        'context_window': 200000,
      });
    }
    if (method == 'POST' && path == '/api/model/set') {
      if (body['scope'] != 'main' || body['confirm_expensive_model'] != true) {
        return _json(req, 400, {'detail': 'missing scope or confirm_expensive_model'});
      }
      currentProvider = (body['provider'] ?? currentProvider).toString();
      currentModel = (body['model'] ?? currentModel).toString();
      if (body['reasoning_effort'] != null) {
        currentReasoning = body['reasoning_effort'].toString();
      }
      return _json(req, 200, {
        'ok': true,
        'provider': currentProvider,
        'model': currentModel,
        'reasoning_effort': currentReasoning,
      });
    }

    // ── Module 2: Real `profiles.py` & `sessions.py` ──
    if (method == 'GET' && path == '/api/profiles/sessions/sidebar') {
      if (query['recents_profile'] != 'all') {
        return _json(req, 400, {'detail': 'recents_profile must be all'});
      }
      return _json(req, 200, {
        'recents': {
          'sessions': [
            {
              'id': 'default-chat-1',
              'title': '架构评审对话',
              'preview': '帮我检查一下模型目录同步',
              'profile': 'default',
              'source': 'gui',
              'model': 'anthropic/claude-sonnet-4',
              'provider': 'openrouter',
              'last_active': 1744001000.5,
              'started_at': 1744000900.0,
              'message_count': 6,
            },
            {
              'id': 'work-chat-1',
              'title': null,
              'preview': '修复生产环境连接池泄漏',
              'profile': 'work',
              'source': 'cli',
              'cwd': '/srv/api-gateway',
              'last_active': 1744002000.25,
              'started_at': 1744001500.0,
              'message_count': 4,
            },
            {
              'id': 'hidden-meta-1',
              'title': 'Internal Hidden',
              'profile': 'default',
              'source': 'gui',
              'hidden': true,
              'last_active': 1744003000.0,
            },
            {
              'id': 'child-subagent-1',
              'title': 'Subagent Child',
              'profile': 'default',
              'source': 'gui',
              'is_internal_child': true,
              'last_active': 1744003100.0,
            },
          ],
          'total': 4,
        },
        'messaging': {
          'sessions': [
            {
              'id': 'tg-chat-1',
              'title': 'Telegram 值班群',
              'profile': 'work',
              'source': 'telegram',
              'last_active': 1744001800.0,
              'message_count': 12,
            },
          ],
          'total': 1,
        },
        // Cron runs have newer timestamps to verify they NEVER drown user chats!
        'cron': {
          'sessions': [
            for (var i = 0; i < 5; i++)
              {
                'id': 'cron-run-$i',
                'title': '定时巡检 #$i',
                'profile': 'default',
                'source': 'cron',
                'last_active': 1744009000.0 + i,
              },
          ],
          'total': 5,
        },
      });
    }

    if (method == 'GET' && path == '/api/profiles/sessions') {
      if (query['archived'] == 'only') {
        return _json(req, 200, {
          'sessions': [
            {
              'id': 'work-archived-1',
              'title': '已归档排障记录',
              'profile': 'work',
              'source': 'gui',
              'archived': true,
              'last_active': 1743990000.0,
            },
          ],
          'total': 1,
        });
      }
      return _json(req, 200, {'sessions': const [], 'total': 0});
    }

    // Cross-profile session messages STRICTLY require `?profile=work`!
    if (method == 'GET' && path == '/api/sessions/work-chat-1/messages') {
      if (query['profile'] != 'work') {
        return _json(req, 404, {'detail': 'Session not found in default profile'});
      }
      return _json(req, 200, {
        'messages': [
          {
            'id': 101,
            'row_id': 101,
            'role': 'user',
            'content': [
              {'type': 'text', 'text': '分析服务器磁盘截图'},
              {
                'type': 'image_url',
                'image_url': {'url': 'https://example.invalid/disk.png'},
              },
            ],
            'timestamp': 1744001500.5,
          },
          {
            'id': 102,
            'row_id': 102,
            'role': 'assistant',
            'content': '我先执行 df -h 检查磁盘挂载与剩余容量。',
            'display_reasoning': '需要确认根分区与数据盘是否满载。',
            'tool_calls': jsonEncode([
              {
                'id': 'call_df_1',
                'type': 'function',
                'function': {'name': 'terminal', 'arguments': '{"cmd":"df -h"}'},
              },
            ]),
            'timestamp': 1744001502.0,
          },
          {
            'id': 103,
            'row_id': 103,
            'role': 'tool',
            'tool_call_id': 'call_df_1',
            'tool_name': 'terminal',
            'content': '/dev/nvme0n1p1  100G   58G   42G  58% /',
            'timestamp': 1744001503.0,
          },
          {
            'id': 104,
            'row_id': 104,
            'role': 'assistant',
            'display_kind': 'hidden',
            'content': 'INTERNAL_COMPACTION_MARKER',
            'timestamp': 1744001504.0,
          },
          {
            'id': 105,
            'row_id': 105,
            'role': 'assistant',
            'content': 'raw content fallback',
            'display_content': '磁盘剩余 42 GB，运行健康。',
            'timestamp': 1744001505.0,
          },
        ],
        'pagination': {
          'has_more': true,
          'next_cursor': 41,
          'total': 12,
        },
      });
    }

    if (simulateOldServer404s &&
        (path == '/api/learning/graph' ||
            path == '/api/tools/toolsets' ||
            path == '/api/local-models/hardware' ||
            path == '/api/audio/voice-config')) {
      return _json(req, 404, {'detail': 'Not Found on older Hermes'});
    }

    // ── Module 4: Extended Routers (Exact Upstream Shapes) ──
    if (method == 'GET' && path == '/api/memory') {
      // Real `ops.py`: NO inline markdown strings!
      return _json(req, 200, {
        'active': 'honcho',
        'providers': [
          {'id': 'honcho', 'name': 'Honcho', 'active': true, 'configured': true},
        ],
        'builtin_files': {'memory': 128, 'user': 64},
        'pending_count': 1,
      });
    }
    if (method == 'GET' && path == '/api/memory/pending') {
      return _json(req, 200, {
        'write_approval': true,
        'items': [
          {
            'id': 'pend-real-1',
            'summary': '记录数据库主从切换流程',
            'stale': false,
            'operations': [
              {
                'op': 'add',
                'target': 'memory',
                'content': '主库切换前先暂停写入队列',
              },
            ],
          },
        ],
      });
    }
    if (method == 'GET' && path == '/api/learning/graph') {
      return _json(req, 200, {
        'nodes': [
          {
            'id': 'mem-node-1',
            'kind': 'memory',
            'memorySource': 'memory',
            'title': '部署规范',
            'content': '每次发版前必须跑通 5/5 Quality Gate',
          },
          {
            'id': 'user-node-1',
            'kind': 'memory',
            'memorySource': 'profile',
            'title': '用户偏好',
            'content': '偏好简洁中文技术汇报',
          },
        ],
      });
    }
    if (method == 'GET' && path == '/api/skills') {
      // Real `skills.py`: top-level List!
      return _jsonAny(req, 200, [
        {
          'name': 'release-check',
          'description': '发版前巡检',
          'provenance': 'bundled',
          'enabled': true,
          'locked': false,
        },
      ]);
    }
    if (method == 'GET' && path == '/api/skills/content') {
      return _json(req, 200, {
        'name': query['name'] ?? '',
        'content': '# release-check\n检查构建与签名。',
        'files': ['SKILL.md'],
      });
    }
    if (method == 'PUT' && path == '/api/skills/toggle') {
      return _json(req, 200, {'ok': true, 'name': body['name'], 'enabled': body['enabled']});
    }
    if (method == 'PUT' && path == '/api/skills/lock') {
      return _json(req, 200, {'ok': true, 'name': body['name'], 'locked': body['locked']});
    }
    if (method == 'GET' && path == '/api/skills/hub/scan') {
      return _json(req, 200, {
        'verdict': 'safe',
        'policy': 'allow',
        'findings': const [],
        'tier1': {'summary': '无风险'},
      });
    }
    if (method == 'GET' && path == '/api/curator') {
      return _json(req, 200, {'paused': false, 'running': true, 'total_nodes': 2});
    }
    if (method == 'POST' && path == '/api/curator/run') {
      return _json(req, 200, {'ok': true, 'status': 'started'});
    }
    if (method == 'GET' && path == '/api/cron/jobs') {
      // Real `cron.py`: top-level List!
      return _jsonAny(req, 200, [
        {
          'id': 'job-real-1',
          'name': '每日备份',
          'schedule': '0 3 * * *',
          'prompt': '备份 SQLite',
          'enabled': true,
        },
      ]);
    }
    if (method == 'PUT' && path == '/api/cron/jobs/job-real-1') {
      if (body['updates'] is! Map) {
        return _json(req, 400, {'detail': 'expected {updates: ...}'});
      }
      return _json(req, 200, {'ok': true, 'updates': body['updates']});
    }
    if (method == 'GET' && path == '/api/cron/jobs/job-real-1/runs') {
      return _json(req, 200, {
        'runs': [
          {
            'id': 'cron-run-99',
            'session_id': 'cron-sess-99',
            'execution_outcome': {'status': 'succeeded'},
            'preview': 'SQLite 备份完成 (12 MB)',
            'started_at': 1744000000.0,
            'ended_at': 1744000005.0,
          },
        ],
      });
    }
    if (method == 'POST' && path == '/api/cron/blueprints/instantiate') {
      if (body['blueprint'] == null) {
        return _json(req, 400, {'detail': 'missing blueprint'});
      }
      return _json(req, 200, {'ok': true, 'job_id': 'instantiated-1'});
    }
    if (method == 'GET' && path == '/api/config/schema') {
      // Real `config_env.py`: category_order + fields Map!
      return _json(req, 200, {
        'category_order': ['models', 'security'],
        'fields': {
          'model.default': {
            'type': 'string',
            'category': 'models',
            'title': '默认模型',
            'default': 'anthropic/claude-sonnet-4',
          },
          'security.yolo': {
            'type': 'boolean',
            'category': 'security',
            'title': '自动放行',
            'default': false,
          },
        },
      });
    }
    if (method == 'GET' && path == '/api/config') {
      return _json(req, 200, {
        'models': {'default': 'anthropic/claude-sonnet-4'},
        'security': {'yolo': false},
      });
    }
    if (method == 'GET' && path == '/api/env') {
      // Real `config_env.py`: Map<String, EnvVarInfo>!
      return _json(req, 200, {
        'OPENROUTER_API_KEY': {
          'is_set': true,
          'redacted_value': 'sk-or-***',
          'provider_label': 'OpenRouter',
        },
      });
    }
    if (method == 'DELETE' && path == '/api/env') {
      if (body['key'] == null) {
        return _json(req, 400, {'detail': 'DELETE /api/env requires JSON {key}'});
      }
      return _json(req, 200, {'ok': true, 'deleted': body['key']});
    }
    if (method == 'GET' && path == '/api/tools/toolsets') {
      // Real `tools.py`: top-level List with `label` and `configured`!
      return _jsonAny(req, 200, [
        {
          'name': 'web_search',
          'label': '网页检索',
          'description': '实时搜索互联网',
          'enabled': false,
          'configured': false,
          'tools': ['web_search', 'web_extract'],
        },
      ]);
    }
    if (method == 'GET' && path == '/api/tools/terminal/backends') {
      return _json(req, 200, {
        'active': 'docker',
        'backends': [
          {'name': 'docker', 'label': 'Docker 容器沙箱', 'status': 'ready', 'active': true},
        ],
      });
    }
    if (method == 'GET' && path == '/api/local-models/hardware') {
      // Real `local_models.py`: BYTES, not MB!
      return _json(req, 200, {
        'gpu_name': 'Apple M4 Max',
        'backend': 'metal',
        'vram_total_bytes': 64 * 1024 * 1024 * 1024,
        'vram_used_bytes': 16 * 1024 * 1024 * 1024,
        'ram_total_bytes': 128 * 1024 * 1024 * 1024,
        'ram_available_bytes': 80 * 1024 * 1024 * 1024,
      });
    }
    if (method == 'GET' && path == '/api/local-models/status') {
      return _json(req, 200, {
        'runtime_installed': true,
        'runtime_backend': 'llama.cpp',
        'server_running': true,
        'active_model_id': 'qwen3-32b',
      });
    }
    if (method == 'GET' && path == '/api/local-models/catalog') {
      return _json(req, 200, {
        'models': [
          {
            'model_id': 'qwen3-32b',
            'display_name': 'Qwen3 32B Instruct',
            'quant': 'Q4_K_M',
            'size_bytes': 19 * 1024 * 1024 * 1024,
            'downloaded': true,
          },
        ],
      });
    }
    if (method == 'GET' && path == '/api/local-models/jobs') {
      return _json(req, 200, {'jobs': const []});
    }
    if (method == 'GET' && path == '/api/system/stats') {
      // Real `ops.py`: memory in BYTES + `hermes_version`!
      return _json(req, 200, {
        'cpu_percent': 31.2,
        'memory': {
          'used': 12 * 1024 * 1024 * 1024,
          'total': 32 * 1024 * 1024 * 1024,
          'percent': 37.5,
        },
        'uptime': 86400,
        'hostname': 'hermes-real-box',
        'system': 'Linux 6.8',
        'hermes_version': '0.24.2',
      });
    }
    if (method == 'POST' && path == '/api/ops/doctor') {
      // Real `ops.py`: spawns background action returning {ok, pid, name}!
      return _json(req, 200, {'ok': true, 'pid': 4321, 'name': 'doctor'});
    }
    if (method == 'GET' && path == '/api/webhooks') {
      // Real `messaging.py`: `subscriptions` key!
      return _json(req, 200, {
        'enabled': true,
        'subscriptions': [
          {
            'name': 'deploy-hook',
            'path': '/hooks/deploy',
            'enabled': true,
            'events': ['release.published'],
          },
        ],
      });
    }
    if (method == 'GET' && path == '/api/audio/voice-config') {
      // Real `audio.py`: nested `stt` & `tts` maps!
      return _json(req, 200, {
        'ok': true,
        'stt': {'mode': 'relay', 'provider': 'deepgram-nova-3', 'sample_rate': 16000},
        'tts': {'mode': 'relay', 'provider': 'elevenlabs-turbo', 'voice': 'Rachel'},
      });
    }
    if (method == 'GET' && path == '/api/git/status') {
      if (query['path'] == null) {
        return _json(req, 400, {'detail': 'missing path query param'});
      }
      return _json(req, 200, {
        'is_repo': true,
        'root': query['path'],
        'branch': 'main',
        'staged_count': 0,
        'unstaged_count': 1,
      });
    }
    if (method == 'GET' && path == '/api/git/review/diff') {
      if (query['path'] == null || query['file'] == null) {
        return _json(req, 400, {'detail': 'missing path or file query param'});
      }
      return _json(req, 200, {
        'path': query['file'],
        'diff': '@@ -1,1 +1,1 @@\n-old\n+new',
        'added': 1,
        'removed': 1,
      });
    }

    return _json(req, 404, {'detail': 'Strict real mock: route not found', 'path': path});
  }

  void _handleWsMessage(WebSocket ws, dynamic raw) {
    if (raw is! String) return;
    final msg = (jsonDecode(raw) as Map).cast<String, dynamic>();
    final id = msg['id'];
    final method = msg['method']?.toString() ?? '';
    final params = (msg['params'] as Map?)?.cast<String, dynamic>() ??
        const <String, dynamic>{};
    recordedRpcs.add(<String, dynamic>{'method': method, 'params': params});

    void reply(Map<String, dynamic> result) {
      if (id == null || ws.readyState != WebSocket.open) return;
      try {
        ws.add(jsonEncode({'jsonrpc': '2.0', 'id': id, 'result': result}));
      } catch (_) {}
    }

    switch (method) {
      case 'client.hello':
        reply({'capabilities_result': {'server_requests': ['approval', 'clarify']}, 'open_requests': []});
      case 'session.resume':
        reply({
          'session_id': params['session_id'],
          'execution_generation': 7,
          'revision': 3,
          'resumed': true,
        });
      case 'approval.respond':
        reply({'ok': true, 'settled': true, 'received': params});
      case 'inbox.list':
        reply({
          'items': [
            {
              'session_id': 'inbox-sess-1',
              'job_id': 'job-real-1',
              'job_name': '每日备份',
              'delivered_at': '2026-12-29T03:00:05Z',
              'preview': 'SQLite 备份完成',
              'unread': true,
              'running': false,
            },
          ],
        });
      case 'groups.log':
        reply({
          'last_seq': 1,
          'events': [
            {
              'seq': 1,
              'kind': 'message.member',
              'actor': {'kind': 'agent', 'id': 'ops-bot', 'profile': 'work', 'display_name': '运维助手'},
              'payload': {'text': '数据库主从延迟 2ms'},
              'created_at': '2026-12-29T04:00:00Z',
            },
          ],
        });
      case 'display.status':
        reply({
          'supported': true,
          'installed': true,
          'running': true,
          'geometry': '1920x1080',
          'lease': {'holder': 'human', 'epoch': 2, 'reason': 'operator takeover'},
        });
      default:
        reply({'ok': true});
    }
  }

  Future<void> _json(HttpRequest req, int status, Map<String, dynamic> body) =>
      _jsonAny(req, status, body);

  Future<void> _jsonAny(HttpRequest req, int status, Object body) async {
    req.response.statusCode = status;
    req.response.headers.contentType = ContentType.json;
    req.response.write(jsonEncode(body));
    await req.response.close();
  }
}

void main() {
  group('Hermes Real Upstream Protocol Parity E2E', () {
    late _StrictRealHermesServer server;
    late HermesKernelClient client;

    setUp(() async {
      server = await _StrictRealHermesServer.start();
      client = HermesKernelClient(
        KernelClientConfig(
          endpoint: HostEndpoint.http(baseUri: server.baseUri),
          activeProfile: 'default',
        ),
      );
    });

    tearDown(() async {
      await client.dispose();
      await server.close();
    });

    test('Module 1: parses real /api/model/options + /api/model/info into ModelCatalogGroup schema and switches via POST /api/model/set', () async {
      final resp = await client.getModels();
      final catalog = resp['catalog'] as Map<String, dynamic>;
      final groups = (catalog['groups'] as List).cast<Map<String, dynamic>>();
      final routable = (catalog['routableProviders'] as List).cast<String>();
      final def = catalog['default'] as Map<String, dynamic>;

      // Authenticated providers & real String[] model lists are fully hydrated.
      expect(routable, containsAll(['openrouter', 'nous']));
      expect(routable, isNot(contains('anthropic')));
      final openRouter = groups.firstWhere((g) => g['id'] == 'openrouter');
      expect(openRouter['name'], 'OpenRouter');
      final models = (openRouter['models'] as List).cast<Map<String, dynamic>>();
      expect(models.map((m) => m['id']), containsAll(['anthropic/claude-sonnet-4', 'openai/gpt-5']));

      final claude = models.firstWhere((m) => m['id'] == 'anthropic/claude-sonnet-4');
      expect(claude['contextWindow'], 200000);
      expect(claude['inputModalities'], containsAll(['text', 'image']));
      final reasoning = claude['reasoning'] as Map<String, dynamic>;
      final efforts = (reasoning['efforts'] as List).cast<Map<String, dynamic>>();
      expect(efforts.map((e) => e['id']), containsAll(['off', 'low', 'medium', 'high']));

      // Active default selection matches `/api/model/options` + `/api/model/info`.
      expect(def['provider'], 'openrouter');
      expect(def['model'], 'anthropic/claude-sonnet-4');
      expect(def['reasoningEffort'], 'high');

      // Switch model -> POST /api/model/set with `scope: main` & `confirm_expensive_model: true`.
      final setRes = await client.selectModel('default-chat-1', <String, dynamic>{
        'provider': 'openrouter',
        'model': 'openai/gpt-5',
        'reasoningEffort': 'xhigh',
      });
      expect(setRes['ok'], isTrue);
      expect(server.currentModel, 'openai/gpt-5');
      expect(server.currentReasoning, 'xhigh');
    });

    test('Module 2: fetches all cross-profile user chats (never drowned by cron) and renders cross-profile multimodal/tool turns', () async {
      final sessions = await client.listSessions(includeArchived: true);

      // Must include default chat, cross-profile work chat (with preview title!),
      // Telegram messaging chat, and archived work chat — ZERO hidden/child/cron rows!
      final ids = sessions.map((s) => s.id).toList();
      expect(ids, containsAll(['work-chat-1', 'tg-chat-1', 'default-chat-1', 'work-archived-1']));
      expect(ids, isNot(contains('hidden-meta-1')));
      expect(ids, isNot(contains('child-subagent-1')));
      expect(ids.where((id) => id.startsWith('cron-run-')), isEmpty);

      // Sorted by `last_active` desc: work-chat-1 (1744002000) > tg-chat-1 (1744001800) > default-chat-1 (1744001000)
      expect(ids.first, 'work-chat-1');
      final workChat = sessions.firstWhere((s) => s.id == 'work-chat-1');
      expect(workChat.title, '修复生产环境连接池泄漏'); // fell back to `preview` when `title` was null!
      expect(workChat.agentPreset, 'work');
      expect(workChat.workspaceName, 'work');

      final tgChat = sessions.firstWhere((s) => s.id == 'tg-chat-1');
      expect(tgChat.workspaceName, 'work · Telegram');

      // Opening cross-profile session sends `?profile=work` and returns exact requested `sessionId`!
      final page = await client.getSessionTurns('work-chat-1');
      expect(page.sessionId, 'work-chat-1');
      expect(page.hasMore, isTrue);
      expect(page.nextCursor, '41');
      expect(page.turns, hasLength(1));

      final turn = page.turns.single;
      expect(turn.userMessage?.text, contains('分析服务器磁盘截图'));
      expect(turn.userMessage?.text, contains('[图片附件]'));
      expect(turn.assistantText, '磁盘剩余 42 GB，运行健康。');
      expect(turn.assistantText, isNot(contains('INTERNAL_COMPACTION_MARKER')));

      // Reasoning + interim prose + terminal tool step all preserved in chronological order!
      final reasoningSteps = turn.steps.whereType<ReasoningStep>().toList();
      expect(reasoningSteps.map((r) => r.text), contains('需要确认根分区与数据盘是否满载。'));
      expect(reasoningSteps.map((r) => r.text), contains('我先执行 df -h 检查磁盘挂载与剩余容量。'));

      final toolSteps = turn.steps.whereType<ToolStep>().toList();
      expect(toolSteps, hasLength(1));
      expect(toolSteps.single.callId, 'call_df_1');
      expect(toolSteps.single.name, 'terminal');
      expect(toolSteps.single.summary, contains('42G'));

      // Cached tool output available on demand without extra round-trip.
      final fullOut = await client.getToolOutput('work-chat-1', 'call_df_1');
      expect(fullOut['output'], contains('/dev/nvme0n1p1'));
    });

    test('Module 3: canonical WS streaming dedupes already_streamed interim, updates tools via tool.result, and resolves canonical approval with execution_generation', () async {
      await client.stream.connect();
      client.stream.subscribe('session:work-chat-1');
      // Allow background `session.resume` RPC to capture `execution_generation: 7`.
      await Future<void>.delayed(const Duration(milliseconds: 60));

      final frames = <StreamFrame>[];
      final sub = client.stream.frames.listen(frames.add);
      addTearDown(sub.cancel);

      server.pushCanonicalEvent('message.start', {'turn_id': 't-1'}, sessionId: 'work-chat-1', seq: 10, executionGeneration: 7);
      server.pushCanonicalEvent('reasoning.delta', {'text': '先检查日志。', 'turn_id': 't-1'}, sessionId: 'work-chat-1', seq: 11);
      server.pushCanonicalEvent('tool.start', {'tool_id': 'tc-9', 'name': 'shell', 'turn_id': 't-1'}, sessionId: 'work-chat-1', seq: 12);
      server.pushCanonicalEvent('tool.complete', {'tool_id': 'tc-9', 'name': 'shell', 'result': {'exit_code': 0, 'stdout': 'ok'}, 'duration_s': 0.25, 'turn_id': 't-1'}, sessionId: 'work-chat-1', seq: 13);
      server.pushCanonicalEvent('message.delta', {'text': '最终结论：', 'turn_id': 't-1'}, sessionId: 'work-chat-1', seq: 14);
      // Duplicate interim text MUST be dropped!
      server.pushCanonicalEvent('message.interim', {'text': '最终结论：', 'already_streamed': true, 'turn_id': 't-1'}, sessionId: 'work-chat-1', seq: 15);
      server.pushCanonicalEvent('message.delta', {'text': '一切正常。', 'turn_id': 't-1'}, sessionId: 'work-chat-1', seq: 16);
      // Canonical approval notification (not reverse JSON-RPC request)
      server.pushCanonicalEvent(
        'approval.request',
        {'prompt_id': 'ap-77', 'command': 'rm -rf /tmp/cache', 'risk': 'high'},
        sessionId: 'work-chat-1',
        seq: 17,
        executionGeneration: 7,
      );
      server.pushCanonicalEvent('message.complete', {'status': 'complete', 'turn_id': 't-1'}, sessionId: 'work-chat-1', seq: 18);

      await Future<void>.delayed(const Duration(milliseconds: 80));

      // Verify TurnStreamReducer produces exact single turn with zero duplicate text!
      final reducer = TurnStreamReducer();
      for (final f in frames.where((f) => f.channel == 'session:work-chat-1')) {
        reducer.apply(f);
      }
      expect(reducer.turns, hasLength(1));
      final t = reducer.turns.single;
      expect(t.status, 'completed');
      expect(t.assistantText, '最终结论：一切正常。');
      expect(t.steps.whereType<ReasoningStep>().single.text, '先检查日志。');
      final tool = t.steps.whereType<ToolStep>().single;
      expect(tool.callId, 'tc-9');
      expect(tool.status, 'ok');
      expect(tool.summary, contains('"stdout": "ok"'));

      // Verify canonical approval notification registered & responds with execution_generation: 7!
      final pending = await client.listPendingInteractions();
      expect(pending.map((p) => p.id), contains('ap-77'));
      await client.respondInteraction('ap-77', decision: 'once', sessionId: 'work-chat-1');
      final approvalRpc = server.recordedRpcs.lastWhere((r) => r['method'] == 'approval.respond');
      final approvalParams = approvalRpc['params'] as Map<String, dynamic>;
      expect(approvalParams['prompt_id'], 'ap-77');
      expect(approvalParams['choice'], 'once');
      expect(approvalParams['execution_generation'], 7);
    });

    test('Module 4: all extended routers match real Hermes upstream schemas & degrade gracefully on 404', () async {
      await client.stream.connect();

      // Memory (hydrated from /api/learning/graph when /api/memory has no inline markdown)
      final mem = await client.memoryPort.loadMemory();
      expect(mem.activeProvider, 'honcho');
      expect(mem.writeApprovalEnabled, isTrue);
      expect(mem.memoryDoc, contains('Quality Gate'));
      expect(mem.userDoc, contains('偏好简洁中文技术汇报'));
      final pendingMem = await client.memoryPort.listPendingWrites();
      expect(pendingMem.single.id, 'pend-real-1');
      expect(pendingMem.single.content, contains('主库切换前先暂停写入队列'));

      // Skills (top-level list, /content, PUT /toggle, PUT /lock, GET /hub/scan, /curator)
      final skills = await client.skillsPort.listInstalledSkills();
      expect(skills.single.name, 'release-check');
      expect(skills.single.source, 'bundled');
      final doc = await client.skillsPort.loadSkillDocument('release-check');
      expect(doc.content, contains('检查构建与签名'));
      await client.skillsPort.toggleSkill('release-check', enabled: false);
      await client.skillsPort.setSkillLock('release-check', locked: true);
      final scan = await client.skillsPort.scanHubSkill('official/release-check');
      expect(scan.verdict, 'safe');
      final curator = await client.skillsPort.loadCuratorStatus();
      expect(curator.running, isTrue);

      // Cron (top-level list, PUT {updates}, session-shaped runs, instantiate, WS inbox.list)
      final schedules = await client.listSchedules();
      expect((schedules['schedules'] as List), hasLength(1));
      await client.patchSchedule('job-real-1', {'schedule': '0 4 * * *'});
      final hist = await client.getScheduleHistory('job-real-1');
      final run = ((hist['runs'] as List).single as Map<String, dynamic>);
      expect(run['status'], 'succeeded');
      expect(run['outputPreview'], contains('12 MB'));
      await client.cronExtensionsPort.instantiateBlueprint('bp-backup', overrides: {'dir': '/data'});
      final inbox = await client.cronExtensionsPort.listInbox();
      expect(inbox.single.id, 'inbox-sess-1');
      expect(inbox.single.read, isFalse);

      // Config Schema (category_order + fields Map) & .env (Map + DELETE body {key})
      final schemaResp = await client.getSettingsSchema();
      final namespaces = (schemaResp['namespaces'] as List).cast<Map<String, dynamic>>();
      expect(namespaces.map((n) => n['namespace']), containsAll(['models', 'security']));
      final envList = await client.profilesPort.listEnvSecrets();
      expect(envList.single.key, 'OPENROUTER_API_KEY');
      expect(envList.single.provider, 'OpenRouter');
      await client.profilesPort.deleteEnvSecret('OPENROUTER_API_KEY');

      // Toolsets (label + configured: false), Terminal Backends (label),
      // Local Models (bytes -> MB), System Stats (bytes -> MB + hermes_version), Doctor (PID)
      final toolsets = await client.systemOpsPort.listToolsets();
      expect(toolsets.single.displayName, '网页检索');
      expect(toolsets.single.needsSetup, isTrue);
      final backends = await client.systemOpsPort.listTerminalBackends();
      expect(backends.firstWhere((b) => b.id == 'docker').displayName, 'Docker 容器沙箱');
      final compute = await client.systemOpsPort.loadLocalComputeState();
      expect(compute.hardware.vramTotalMb, 65536);
      expect(compute.hardware.vramUsedMb, 16384);
      expect(compute.hardware.ramTotalMb, 131072);
      expect(compute.hardware.ramUsedMb, 49152);
      expect(compute.installed.single.name, 'Qwen3 32B Instruct');
      final stats = await client.systemOpsPort.loadSystemStats();
      expect(stats.memoryUsedMb, 12288);
      expect(stats.memoryTotalMb, 32768);
      expect(stats.version, '0.24.2');
      final doctor = await client.systemOpsPort.runDoctor();
      expect(doctor.ok, isTrue);
      expect(doctor.summary, contains('4321'));

      // Webhooks (`subscriptions`), Group Chat (`events` + nested actor/payload),
      // Voice (nested stt/tts), Display (`lease.holder` + `geometry`), Git (`path` + `file`)
      final webhooks = await client.gatewayPort.listWebhooks();
      expect(webhooks.webhooks.single.name, 'deploy-hook');
      final groupLog = await client.gatewayPort.loadGroupLog('room-1');
      expect(groupLog.messages.single.senderName, '运维助手');
      expect(groupLog.messages.single.text, '数据库主从延迟 2ms');
      final voiceCfg = await client.voiceLivePort.loadVoiceConfig();
      expect(voiceCfg.sttProvider, 'deepgram-nova-3');
      expect(voiceCfg.ttsProvider, 'elevenlabs-turbo');
      expect(voiceCfg.defaultVoice, 'Rachel');
      final disp = await client.remoteScreenPort.loadStatus();
      expect(disp.width, 1920);
      expect(disp.height, 1080);
      expect(disp.controlOwner, 'human');
      final gitStatus = await client.gitReviewPort.loadStatus(cwd: '/srv/app');
      expect(gitStatus.branch, 'main');
      final gitDiff = await client.gitReviewPort.loadFileDiff(cwd: '/srv/app', path: 'lib/a.dart');
      expect(gitDiff.diffText, contains('+new'));

      // Graceful 404 degradation when targeting an older Hermes host
      server.simulateOldServer404s = true;
      expect(await client.systemOpsPort.listToolsets(), isEmpty);
      expect((await client.systemOpsPort.loadLocalComputeState()).hardware.vramTotalMb, 0);
      expect((await client.voiceLivePort.loadVoiceConfig()).sttProvider, isNotEmpty);
      expect((await client.memoryPort.loadMemory()).activeProvider, 'honcho');
    });
  });
}
