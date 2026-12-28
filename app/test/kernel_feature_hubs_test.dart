import 'dart:convert';
import 'dart:io';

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
import 'package:grassbag/ui/features/memory_center_page.dart';
import 'package:grassbag/ui/features/profiles_and_env_page.dart';
import 'package:grassbag/ui/features/schedules_page.dart';
import 'package:grassbag/ui/features/skills_center_page.dart';
import 'package:grassbag/ui/settings/settings_page.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 100% offline loopback mock remote Gateway covering all Milestone 4-A APIs:
/// Memory (core + pending approve/discard + external providers/config/setup/OAuth),
/// Skills (local toggle/lock/create/edit/reload + 7-source Hub search/preview/scan/install/update/uninstall + Curator + Learning Graph),
/// Profiles (list/switch/create/SOUL/auto-describe/update/export) + `.env` (list/reveal w/ 429 rate-limit/set/delete),
/// Toolsets + Terminal Backends + Local GPU/GGUF Models (hardware/activate/eject/search/download/pause/resume) + Ops (stats/logs/doctor/audit/update),
/// and Cron extensions (delivery-targets/blueprints/instantiate/inbox/read).
class _LoopbackFeatureGateway {
  _LoopbackFeatureGateway._(this._server);

  final HttpServer _server;
  Uri get baseUri => Uri.parse('http://127.0.0.1:${_server.port}');

  String memoryDoc = '# MEMORY.md\n- 偏好使用 Flutter Apple 液态玻璃原生组件\n- 所有测试必须 100% 离线可重复';
  String userDoc = '# USER.md\n- 架构师：专注多端原生性能与安全边界';
  String activeMemoryProvider = 'honcho';
  final Map<String, Map<String, dynamic>> providerConfigs = <String, Map<String, dynamic>>{
    'honcho': <String, dynamic>{'workspace': 'main-team'},
  };
  final List<Map<String, dynamic>> pendingMemory = <Map<String, dynamic>>[
    <String, dynamic>{
      'id': 'pm-101',
      'target': 'memory',
      'action': 'add',
      'source': '会话 #409 · 发布回归复盘',
      'created_at': '2026-12-28 17:42',
      'content': '构建 iOS Release 前需确认 ios-runtime-lock.json SHA-256 已刷新。',
      'diff': '+ 构建 iOS Release 前需确认 ios-runtime-lock.json SHA-256 已刷新。',
    },
    <String, dynamic>{
      'id': 'pm-102',
      'target': 'user',
      'action': 'update',
      'source': '会话 #411 · 主题偏好',
      'created_at': '2026-12-28 17:58',
      'content': '夜间偏好深色午夜黑灰玻璃，白天偏好瓷白高通透模式。',
    },
  ];
  final List<String> approvedPendingIds = <String>[];
  final List<String> discardedPendingIds = <String>[];
  String? lastApprovedEditedContent;

  final List<Map<String, dynamic>> installedSkills = <Map<String, dynamic>>[
    <String, dynamic>{
      'name': 'git-review-pro',
      'description': '自动审查 PR 改动、识别边界条件并输出结构化建议',
      'source': 'bundled',
      'enabled': true,
      'locked': true,
      'usage_count': 42,
      'last_used_at': '10 分钟前',
      'path': 'skills/git-review-pro/SKILL.md',
    },
    <String, dynamic>{
      'name': 'docker-ops-helper',
      'description': '检查容器健康、日志与卷挂载状态',
      'source': 'hub',
      'enabled': true,
      'locked': false,
      'usage_count': 15,
      'last_used_at': '2 小时前',
      'path': 'skills/docker-ops-helper/SKILL.md',
    },
  ];
  final Map<String, String> skillContents = <String, String>{
    'git-review-pro': '# git-review-pro\n\n审查每个修改文件的边界条件与安全不变量。',
    'docker-ops-helper': '# docker-ops-helper\n\n安全排查容器运行状态。',
  };
  int reloadSkillsCount = 0;

  bool curatorPaused = false;
  int curatorRunCount = 0;
  final List<Map<String, dynamic>> learningNodes = <Map<String, dynamic>>[
    <String, dynamic>{
      'id': 'ln-1',
      'title': '单飞刷新令牌互斥锁模式',
      'kind': 'architecture',
      'summary': '针对滚动 Refresh Token 必须采用单飞互斥锁防止并发 401 误吊销会话。',
      'content': '在并发请求返回 401 时，共享同一 Completer 仅执行一次刷新请求。',
      'archived': false,
      'updated_at': '2026-12-28 16:20',
      'tags': ['auth', 'concurrency'],
    },
  ];

  String activeProfile = 'default';
  final List<Map<String, dynamic>> profiles = <Map<String, dynamic>>[
    <String, dynamic>{
      'name': 'default',
      'display_name': '全栈主力助手',
      'description': '负责日常代码设计、调试与多仓库巡检',
      'model': 'claude-sonnet-4',
      'provider': 'openrouter',
      'active': true,
      'skills_count': 12,
      'toolsets_count': 6,
      'disabled_skills': <String>[],
    },
    <String, dynamic>{
      'name': 'ops-guardian',
      'display_name': '运维守护专家',
      'description': '聚焦容器集群健康检查、告警排查与安全审计',
      'model': 'gpt-5-codex',
      'provider': 'openai',
      'active': false,
      'skills_count': 8,
      'toolsets_count': 4,
      'disabled_skills': <String>['browser-auto'],
    },
  ];
  final Map<String, String> profileSouls = <String, String>{
    'default': '# SOUL.md\n冷静、严谨、优先用实证和最小改动解决问题。',
    'ops-guardian': '# SOUL.md\n安全第一，任何写操作前先备份并提示风险。',
  };

  final List<Map<String, dynamic>> envEntries = <Map<String, dynamic>>[
    <String, dynamic>{
      'key': 'OPENROUTER_API_KEY',
      'is_set': true,
      'redacted_value': 'sk-or-••••8b2f',
      'provider': 'OpenRouter',
      'channel_managed': false,
    },
    <String, dynamic>{
      'key': 'TELEGRAM_BOT_TOKEN',
      'is_set': true,
      'redacted_value': '7812••••:AAH•x9',
      'provider': 'Messaging Channels',
      'channel_managed': true,
    },
  ];
  final Map<String, String> envPlaintext = <String, String>{
    'OPENROUTER_API_KEY': 'sk-or-v1-secret-998877668b2f',
    'TELEGRAM_BOT_TOKEN': '78123456:AAH-channel-managed-token-x9',
  };
  int revealAttempts = 0;
  int revealLimit = 5;

  final List<Map<String, dynamic>> toolsets = <Map<String, dynamic>>[
    <String, dynamic>{
      'name': 'terminal',
      'display_name': 'Terminal Shell',
      'description': '远程命令与脚本执行',
      'enabled': true,
      'tools_count': 4,
    },
    <String, dynamic>{
      'name': 'web_search',
      'display_name': 'Web Search',
      'description': '实时检索与网页正文抓取',
      'enabled': false,
      'tools_count': 3,
    },
  ];
  String activeTerminalBackend = 'docker';

  String? activeLocalModelId = 'qwen3-14b-q4';
  int vramUsedMb = 9420;
  final List<Map<String, dynamic>> localModels = <Map<String, dynamic>>[
    <String, dynamic>{
      'id': 'qwen3-14b-q4',
      'name': 'Qwen3-14B-Instruct',
      'filename': 'qwen3-14b-instruct-q4_k_m.gguf',
      'quantization': 'Q4_K_M',
      'size_bytes': 9126805504,
      'active': true,
    },
    <String, dynamic>{
      'id': 'llama-3.3-8b-q8',
      'name': 'Llama-3.3-8B-Instruct',
      'filename': 'llama-3.3-8b-q8_0.gguf',
      'quantization': 'Q8_0',
      'size_bytes': 8589934592,
      'active': false,
    },
  ];
  final List<Map<String, dynamic>> localJobs = <Map<String, dynamic>>[
    <String, dynamic>{
      'id': 'dl-job-1',
      'model_id': 'deepseek-r1-32b-q4',
      'filename': 'deepseek-r1-32b-q4_k_m.gguf',
      'status': 'downloading',
      'progress': 0.64,
    },
  ];

  final List<Map<String, dynamic>> cronInbox = <Map<String, dynamic>>[
    <String, dynamic>{
      'id': 'inb-1',
      'job_id': 'cron-daily',
      'job_name': '每日仓库体检',
      'title': '仓库健康晨报 · 全部绿灯',
      'summary': '5/5 不变量校验通过，无未清理临时分支。',
      'content': '完整晨报：所有离线测试通过，CPU 负载 18%，显存空闲。',
      'created_at': '2026-12-28 09:00',
      'read': false,
      'status': 'completed',
    },
  ];
  final List<String> instantiatedBlueprints = <String>[];

  static Future<_LoopbackFeatureGateway> start() async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final gw = _LoopbackFeatureGateway._(server);
    server.listen(gw._handle);
    return gw;
  }

  Future<void> close() => _server.close(force: true);

  Future<void> _handle(HttpRequest req) async {
    final path = req.uri.path;
    final method = req.method.toUpperCase();
    final rawBody = await utf8.decoder.bind(req).join();
    final body = rawBody.trim().isNotEmpty
        ? (jsonDecode(rawBody) as Map).cast<String, dynamic>()
        : const <String, dynamic>{};

    // --- Memory ---
    if (method == 'GET' && path == '/api/memory') {
      return _json(req, 200, <String, dynamic>{
        'memory': memoryDoc,
        'user': userDoc,
        'active': activeMemoryProvider,
        'write_approval': true,
        'providers': <Map<String, dynamic>>[
          <String, dynamic>{
            'id': 'honcho',
            'display_name': 'Honcho',
            'active': activeMemoryProvider == 'honcho',
            'configured': true,
            'supports_oauth': true,
            'oauth_connected': true,
          },
          <String, dynamic>{
            'id': 'mem0',
            'display_name': 'Mem0',
            'active': activeMemoryProvider == 'mem0',
            'configured': providerConfigs.containsKey('mem0'),
            'supports_oauth': true,
            'oauth_connected': false,
          },
        ],
      });
    }
    if (method == 'PUT' && path == '/api/memory') {
      if (body['memory'] is String) memoryDoc = body['memory'] as String;
      if (body['user'] is String) userDoc = body['user'] as String;
      return _json(req, 200, <String, dynamic>{'ok': true});
    }
    if (method == 'POST' && path == '/api/memory/reset') {
      final target = body['target']?.toString() ?? 'all';
      if (target == 'memory' || target == 'all') memoryDoc = '';
      if (target == 'user' || target == 'all') userDoc = '';
      return _json(req, 200, <String, dynamic>{'ok': true});
    }
    if (method == 'GET' && path == '/api/memory/pending') {
      return _json(req, 200, <String, dynamic>{'pending': pendingMemory});
    }
    if (method == 'POST' &&
        path.startsWith('/api/memory/pending/') &&
        path.endsWith('/approve')) {
      final id = Uri.decodeComponent(
        path.substring('/api/memory/pending/'.length, path.length - '/approve'.length),
      );
      approvedPendingIds.add(id);
      lastApprovedEditedContent = body['content']?.toString();
      pendingMemory.removeWhere((e) => e['id'] == id);
      return _json(req, 200, <String, dynamic>{'ok': true, 'status': 'approved'});
    }
    if (method == 'POST' &&
        path.startsWith('/api/memory/pending/') &&
        path.endsWith('/discard')) {
      final id = Uri.decodeComponent(
        path.substring('/api/memory/pending/'.length, path.length - '/discard'.length),
      );
      discardedPendingIds.add(id);
      pendingMemory.removeWhere((e) => e['id'] == id);
      return _json(req, 200, <String, dynamic>{'ok': true, 'status': 'discarded'});
    }
    if (method == 'GET' && path == '/api/memory/providers') {
      return _json(req, 200, <String, dynamic>{
        'providers': <Map<String, dynamic>>[
          <String, dynamic>{
            'id': 'honcho',
            'display_name': 'Honcho',
            'active': activeMemoryProvider == 'honcho',
            'configured': true,
            'supports_oauth': true,
            'oauth_connected': true,
          },
          <String, dynamic>{
            'id': 'mem0',
            'display_name': 'Mem0',
            'active': activeMemoryProvider == 'mem0',
            'configured': providerConfigs.containsKey('mem0'),
            'supports_oauth': true,
            'oauth_connected': false,
          },
        ],
      });
    }
    if (method == 'PUT' && path == '/api/memory/provider') {
      activeMemoryProvider = body['provider']?.toString() ?? activeMemoryProvider;
      return _json(req, 200, <String, dynamic>{'ok': true});
    }
    if (path.startsWith('/api/memory/providers/') && path.endsWith('/config')) {
      final name = Uri.decodeComponent(
        path.substring('/api/memory/providers/'.length, path.length - '/config'.length),
      );
      if (method == 'GET') {
        return _json(req, 200, <String, dynamic>{
          'config': providerConfigs[name] ?? const <String, dynamic>{},
        });
      }
      if (method == 'PUT') {
        final values = body['values'] is Map
            ? Map<String, dynamic>.from(body['values'] as Map)
            : Map<String, dynamic>.from(body);
        providerConfigs[name] = values;
        return _json(req, 200, <String, dynamic>{'ok': true});
      }
    }
    if (method == 'POST' &&
        path.startsWith('/api/memory/providers/') &&
        path.endsWith('/setup')) {
      return _json(req, 200, <String, dynamic>{
        'ok': true,
        'message': '初始化依赖与连接校验完成',
      });
    }
    if (method == 'POST' && path.endsWith('/oauth/start')) {
      return _json(req, 200, <String, dynamic>{
        'authorize_url': 'https://oauth.example.test/authorize?state=mem-1',
        'status': 'pending',
      });
    }
    if (method == 'GET' && path.endsWith('/oauth/status')) {
      return _json(req, 200, <String, dynamic>{
        'connected': true,
        'status': 'connected',
      });
    }

    // --- Skills, Hub, Curator & Learning Graph ---
    if (method == 'GET' && path == '/api/skills') {
      return _json(req, 200, <String, dynamic>{'skills': installedSkills});
    }
    if (method == 'POST' && path == '/api/skills') {
      final name = body['name']?.toString() ?? 'new-skill';
      installedSkills.add(<String, dynamic>{
        'name': name,
        'description': body['description']?.toString() ?? '',
        'source': 'local',
        'enabled': true,
        'locked': false,
        'usage_count': 0,
      });
      skillContents[name] = body['content']?.toString() ?? '';
      return _json(req, 200, <String, dynamic>{'ok': true});
    }
    if (method == 'POST' && path == '/api/skills/reload') {
      reloadSkillsCount += 1;
      return _json(req, 200, <String, dynamic>{'ok': true});
    }
    if (method == 'GET' && path == '/api/skills/hub/sources') {
      return _json(req, 200, <String, dynamic>{
        'sources': <Map<String, dynamic>>[
          <String, dynamic>{'id': 'official', 'display_name': '官方精选', 'count': 24},
          <String, dynamic>{'id': 'github', 'display_name': 'GitHub', 'count': 128},
          <String, dynamic>{'id': 'lobehub', 'display_name': 'LobeHub', 'count': 64},
        ],
      });
    }
    if (method == 'GET' &&
        (path == '/api/skills/hub/official' || path == '/api/skills/hub/search')) {
      final q = (req.uri.queryParameters['q'] ?? '').toLowerCase();
      final all = <Map<String, dynamic>>[
        <String, dynamic>{
          'identifier': 'official/k8s-audit',
          'name': 'k8s-audit',
          'source': 'official',
          'version': '1.4.0',
          'description': 'Kubernetes 集群安全策略巡检与 YAML 静态审查',
          'installed': false,
        },
        <String, dynamic>{
          'identifier': 'github/sql-tuning',
          'name': 'sql-tuning',
          'source': 'github',
          'version': '0.9.2',
          'description': '慢查询执行计划诊断与索引建议',
          'installed': true,
          'has_update': true,
        },
      ];
      final filtered = q.isEmpty
          ? all
          : all
              .where((s) =>
                  s['name'].toString().toLowerCase().contains(q) ||
                  s['description'].toString().toLowerCase().contains(q))
              .toList();
      return _json(req, 200, <String, dynamic>{'skills': filtered});
    }
    if (method == 'GET' && path == '/api/skills/hub/preview') {
      final id = req.uri.queryParameters['identifier'] ?? 'official/k8s-audit';
      return _json(req, 200, <String, dynamic>{
        'identifier': id,
        'name': id.split('/').last,
        'skill_md': '# ${id.split('/').last}\n\n只读检查工作负载安全基线，禁止修改集群状态。',
        'files': ['SKILL.md', 'checks/rbac.yaml', 'README.md'],
      });
    }
    if ((method == 'GET' || method == 'POST') && path == '/api/skills/hub/scan') {
      return _json(req, 200, <String, dynamic>{
        'verdict': 'caution',
        'policy': 'ask',
        'confirmation_token': 'confirm-tok-77',
        'tier1': <String, dynamic>{
          'summary': '检测到 1 处外网只读查询调用，无敏感凭证读取行为',
        },
        'findings': <Map<String, dynamic>>[
          <String, dynamic>{
            'severity': 'medium',
            'title': '声明了受限网络访问权限',
            'detail': '仅请求只读 kubectl API，建议人工确认后安装。',
          },
          <String, dynamic>{
            'severity': 'low',
            'title': '包含附加 YAML 规则文件',
            'detail': 'checks/rbac.yaml',
          },
        ],
      });
    }
    if (method == 'POST' &&
        (path == '/api/skills/hub/install' ||
            path == '/api/skills/hub/install/confirm')) {
      return _json(req, 200, <String, dynamic>{'ok': true, 'message': '已安全安装技能'});
    }
    if (method == 'POST' && path == '/api/skills/hub/update') {
      return _json(req, 200, <String, dynamic>{'ok': true, 'message': '已更新到最新版本'});
    }
    if (method == 'POST' && path == '/api/skills/hub/uninstall') {
      return _json(req, 200, <String, dynamic>{'ok': true, 'message': '已卸载该技能'});
    }
    if (method == 'GET' && (path == '/api/curator' || path == '/api/skills/curator')) {
      return _json(req, 200, <String, dynamic>{
        'paused': curatorPaused,
        'running': false,
        'last_run_at': '今天 14:30',
        'total_nodes': learningNodes.length,
        'pending_refinements': 2,
        'summary': '每晚自动提炼高频排查经验，已跳过加锁技能。',
      });
    }
    if (method == 'PUT' && path == '/api/curator/paused') {
      curatorPaused = body['paused'] == true;
      return _json(req, 200, <String, dynamic>{'ok': true, 'paused': curatorPaused});
    }
    if (method == 'POST' && (path == '/api/curator/run' || path == '/api/skills/curator/run')) {
      curatorRunCount += 1;
      return _json(req, 200, <String, dynamic>{'ok': true, 'message': '后台整理任务已启动'});
    }
    if (method == 'GET' && (path == '/api/learning/graph' || path == '/api/skills/learning-graph')) {
      return _json(req, 200, <String, dynamic>{'nodes': learningNodes});
    }
    if (path == '/api/learning/node') {
      final id = req.uri.queryParameters['id'] ?? body['id']?.toString() ?? 'ln-1';
      if (method == 'GET') {
        final found = learningNodes.firstWhere(
          (n) => n['id'] == id,
          orElse: () => learningNodes.first,
        );
        return _json(req, 200, <String, dynamic>{'node': found});
      }
      if (method == 'PUT') {
        final idx = learningNodes.indexWhere((n) => n['id'] == id);
        if (idx >= 0) {
          learningNodes[idx] = <String, dynamic>{...learningNodes[idx], ...body};
        }
        return _json(req, 200, <String, dynamic>{'ok': true});
      }
      if (method == 'DELETE') {
        learningNodes.removeWhere((n) => n['id'] == id);
        return _json(req, 200, <String, dynamic>{'ok': true});
      }
    }
    if (method == 'PUT' && path == '/api/skills/toggle') {
      final name = body['name']?.toString() ?? '';
      for (final s in installedSkills) {
        if (s['name'] == name) s['enabled'] = body['enabled'] == true;
      }
      return _json(req, 200, <String, dynamic>{'ok': true});
    }
    if (method == 'PUT' && path == '/api/skills/lock') {
      final name = body['name']?.toString() ?? '';
      for (final s in installedSkills) {
        if (s['name'] == name) s['locked'] = body['locked'] == true;
      }
      return _json(req, 200, <String, dynamic>{'ok': true});
    }
    if (path == '/api/skills/content') {
      final name = req.uri.queryParameters['name'] ?? body['name']?.toString() ?? '';
      if (method == 'GET') {
        return _json(req, 200, <String, dynamic>{
          'name': name,
          'content': skillContents[name] ?? '',
          'files': ['SKILL.md'],
        });
      }
      if (method == 'PUT') {
        skillContents[name] = body['content']?.toString() ?? '';
        return _json(req, 200, <String, dynamic>{'ok': true});
      }
    }

    // --- Profiles ---
    if (method == 'GET' && path == '/api/profiles') {
      return _json(req, 200, <String, dynamic>{
        'profiles': profiles
            .map((p) => <String, dynamic>{...p, 'active': p['name'] == activeProfile})
            .toList(),
      });
    }
    if (method == 'POST' && path == '/api/profiles') {
      final created = <String, dynamic>{
        'name': body['name'],
        'display_name': body['display_name'] ?? body['name'],
        'description': body['description'] ?? '',
        'model': body['model'],
        'active': false,
        'skills_count': 0,
        'toolsets_count': 2,
      };
      profiles.add(created);
      return _json(req, 200, <String, dynamic>{'profile': created});
    }
    if (method == 'POST' && path == '/api/profiles/active') {
      activeProfile = (body['name'] ?? body['profile'] ?? activeProfile).toString();
      return _json(req, 200, <String, dynamic>{'ok': true, 'active': activeProfile});
    }
    if (path.startsWith('/api/profiles/') && path.endsWith('/soul')) {
      final name = Uri.decodeComponent(
        path.substring('/api/profiles/'.length, path.length - '/soul'.length),
      );
      if (method == 'GET') {
        return _json(req, 200, <String, dynamic>{'content': profileSouls[name] ?? ''});
      }
      if (method == 'PUT') {
        profileSouls[name] = body['content']?.toString() ?? '';
        return _json(req, 200, <String, dynamic>{'ok': true});
      }
    }
    if (method == 'POST' &&
        path.startsWith('/api/profiles/') &&
        path.endsWith('/describe-auto')) {
      return _json(req, 200, <String, dynamic>{
        'description': 'AI 自动提炼：专注架构审查、离线回归保障与高并发排障。',
      });
    }
    if (method == 'PUT' &&
        path.startsWith('/api/profiles/') &&
        path.endsWith('/description')) {
      return _json(req, 200, <String, dynamic>{'ok': true});
    }
    if (method == 'PUT' &&
        path.startsWith('/api/profiles/') &&
        path.endsWith('/model')) {
      return _json(req, 200, <String, dynamic>{'ok': true});
    }
    if ((method == 'POST' || method == 'GET') &&
        path.startsWith('/api/profiles/') &&
        path.endsWith('/export')) {
      return _json(req, 200, <String, dynamic>{'version': 1, 'profile': activeProfile});
    }
    if (method == 'PATCH' && path.startsWith('/api/profiles/')) {
      return _json(req, 200, <String, dynamic>{'ok': true});
    }

    // --- Env Secrets ---
    if (method == 'GET' && path == '/api/env') {
      return _json(req, 200, <String, dynamic>{'entries': envEntries});
    }
    if (method == 'PUT' && path == '/api/env') {
      final key = body['key']?.toString() ?? '';
      final val = body['value']?.toString() ?? '';
      envPlaintext[key] = val;
      final idx = envEntries.indexWhere((e) => e['key'] == key);
      final redacted = val.length > 6
          ? '${val.substring(0, 3)}••••${val.substring(val.length - 3)}'
          : '••••••';
      if (idx >= 0) {
        envEntries[idx]['redacted_value'] = redacted;
        envEntries[idx]['is_set'] = true;
      } else {
        envEntries.add(<String, dynamic>{
          'key': key,
          'is_set': true,
          'redacted_value': redacted,
          'provider': '自定义',
          'channel_managed': false,
        });
      }
      return _json(req, 200, <String, dynamic>{'ok': true});
    }
    if (method == 'DELETE' && (path == '/api/env' || path.startsWith('/api/env/'))) {
      final key = path == '/api/env'
          ? (body['key']?.toString() ?? '')
          : Uri.decodeComponent(path.substring('/api/env/'.length));
      envEntries.removeWhere((e) => e['key'] == key);
      envPlaintext.remove(key);
      return _json(req, 200, <String, dynamic>{'ok': true});
    }
    if (method == 'POST' && path == '/api/env/reveal') {
      revealAttempts += 1;
      if (revealAttempts > revealLimit) {
        return _json(req, 429, <String, dynamic>{
          'error': 'rate_limited',
          'message': 'Too many reveal requests (5 per 30s)',
        });
      }
      final key = body['key']?.toString() ?? '';
      return _json(req, 200, <String, dynamic>{
        'key': key,
        'value': envPlaintext[key] ?? '',
        'remaining': revealLimit - revealAttempts,
        'window_seconds': 30,
      });
    }

    // --- Toolsets, Terminal Backends, Local GGUF & Ops ---
    if (method == 'GET' && (path == '/api/tools/toolsets' || path == '/api/toolsets')) {
      return _json(req, 200, <String, dynamic>{'toolsets': toolsets});
    }
    if (method == 'PUT' && path.startsWith('/api/tools/toolsets/')) {
      final name = Uri.decodeComponent(path.substring('/api/tools/toolsets/'.length));
      for (final ts in toolsets) {
        if (ts['name'] == name) ts['enabled'] = body['enabled'] == true;
      }
      return _json(req, 200, <String, dynamic>{'ok': true});
    }
    if (method == 'GET' && (path == '/api/tools/terminal/backends' || path == '/api/terminal/backends')) {
      return _json(req, 200, <String, dynamic>{
        'active': activeTerminalBackend,
        'backends': <Map<String, dynamic>>[
          <String, dynamic>{'id': 'local', 'status': 'ready', 'active': activeTerminalBackend == 'local'},
          <String, dynamic>{'id': 'docker', 'status': 'ready', 'active': activeTerminalBackend == 'docker'},
          <String, dynamic>{'id': 'ssh', 'status': 'needs_setup'},
          <String, dynamic>{'id': 'modal', 'status': 'unavailable'},
          <String, dynamic>{'id': 'daytona', 'status': 'needs_setup'},
          <String, dynamic>{'id': 'vercel_sandbox', 'status': 'unavailable'},
        ],
      });
    }
    if (method == 'PUT' && path == '/api/tools/terminal/backend') {
      activeTerminalBackend = body['backend']?.toString() ?? activeTerminalBackend;
      return _json(req, 200, <String, dynamic>{'ok': true});
    }
    if (method == 'GET' && path == '/api/local-models/hardware') {
      return _json(req, 200, <String, dynamic>{
        'gpu_name': 'NVIDIA RTX 4090 (24 GB)',
        'backend': 'CUDA',
        'vram_total_mb': 24576,
        'vram_used_mb': vramUsedMb,
        'runtime_installed': true,
      });
    }
    if (method == 'GET' && path == '/api/local-models/status') {
      return _json(req, 200, <String, dynamic>{
        'runtime_installed': true,
        'server_running': activeLocalModelId != null,
        'active_model_id': activeLocalModelId,
      });
    }
    if (method == 'GET' && (path == '/api/local-models/catalog' || path == '/api/local-models')) {
      return _json(req, 200, <String, dynamic>{
        'active_model_id': activeLocalModelId,
        'models': localModels
            .map((m) => <String, dynamic>{...m, 'active': m['id'] == activeLocalModelId})
            .toList(),
      });
    }
    if (method == 'GET' && path == '/api/local-models/jobs') {
      return _json(req, 200, <String, dynamic>{'jobs': localJobs});
    }
    if (method == 'GET' && path == '/api/local-models/search') {
      return _json(req, 200, <String, dynamic>{
        'results': <Map<String, dynamic>>[
          <String, dynamic>{
            'id': 'bartowski/Qwen3-32B-GGUF',
            'name': 'Qwen3-32B-GGUF',
            'filename': 'Qwen3-32B-Q4_K_M.gguf',
            'quantization': 'Q4_K_M',
            'size_bytes': 19327352832,
          },
        ],
      });
    }
    if (method == 'POST' && path == '/api/local-models/activate') {
      activeLocalModelId = body['model_id']?.toString();
      vramUsedMb = 8900;
      return _json(req, 200, <String, dynamic>{'ok': true});
    }
    if (method == 'POST' && path == '/api/local-models/eject') {
      activeLocalModelId = null;
      vramUsedMb = 0;
      return _json(req, 200, <String, dynamic>{'ok': true});
    }
    if (method == 'POST' && path == '/api/local-models/download') {
      localJobs.add(<String, dynamic>{
        'id': 'dl-job-new',
        'model_id': body['model_id'],
        'filename': body['filename'] ?? 'model.gguf',
        'status': 'downloading',
        'progress': 0.1,
      });
      return _json(req, 200, <String, dynamic>{'ok': true});
    }
    if (method == 'POST' && path == '/api/local-models/download/pause') {
      final jid = body['job_id']?.toString();
      for (final j in localJobs) {
        if (j['id'] == jid) j['status'] = 'paused';
      }
      return _json(req, 200, <String, dynamic>{'ok': true});
    }
    if (method == 'POST' && path == '/api/local-models/download/resume') {
      final jid = body['job_id']?.toString();
      for (final j in localJobs) {
        if (j['id'] == jid) j['status'] = 'downloading';
      }
      return _json(req, 200, <String, dynamic>{'ok': true});
    }
    if (method == 'GET' && path == '/api/system/stats') {
      return _json(req, 200, <String, dynamic>{
        'cpu_percent': 24.5,
        'memory_used_mb': 11264,
        'memory_total_mb': 32768,
        'hostname': 'lab-gpu-01',
        'os': 'Ubuntu 24.04 LTS',
        'version': '0.24.0',
      });
    }
    if (method == 'GET' && path == '/api/logs') {
      return _json(req, 200, <String, dynamic>{
        'entries': <Map<String, dynamic>>[
          <String, dynamic>{
            'timestamp': '18:10:02',
            'level': 'INFO',
            'component': 'gateway',
            'message': 'WebSocket listener ready on 127.0.0.1:9120',
          },
          <String, dynamic>{
            'timestamp': '18:11:19',
            'level': 'WARN',
            'component': 'memory',
            'message': '2 pending writes awaiting operator approval',
          },
        ],
      });
    }
    if (method == 'POST' && (path == '/api/ops/doctor' || path == '/api/doctor')) {
      return _json(req, 200, <String, dynamic>{
        'ok': true,
        'summary': '全部 3 项健康检查通过',
        'checks': <Map<String, dynamic>>[
          <String, dynamic>{'name': 'Gateway 监听', 'status': 'ok', 'message': '响应正常'},
          <String, dynamic>{'name': 'SQLite FTS5', 'status': 'ok', 'message': '索引完整'},
        ],
      });
    }
    if (method == 'POST' && (path == '/api/ops/security-audit' || path == '/api/security-audit')) {
      return _json(req, 200, <String, dynamic>{
        'ok': true,
        'summary': '未发现高危暴露端口',
        'checks': <Map<String, dynamic>>[
          <String, dynamic>{'name': '认证门禁', 'status': 'ok', 'message': 'Fail-Closed 已启用'},
        ],
      });
    }
    if (method == 'GET' && (path == '/api/hermes/update/check' || path == '/api/update/check')) {
      return _json(req, 200, <String, dynamic>{
        'current_version': '0.24.0',
        'latest_version': '0.24.1',
        'update_available': true,
        'channel': 'stable',
      });
    }

    // --- Cron Extensions ---
    if (method == 'GET' && path == '/api/cron/delivery-targets') {
      return _json(req, 200, <String, dynamic>{
        'targets': <Map<String, dynamic>>[
          <String, dynamic>{'id': 'inbox', 'label': '任务收件箱 (Inbox)', 'kind': 'inbox'},
          <String, dynamic>{'id': 'telegram:ops', 'label': 'Telegram · #ops-alerts', 'kind': 'telegram'},
          <String, dynamic>{'id': 'local', 'label': '仅本地记录', 'kind': 'local'},
        ],
      });
    }
    if (method == 'GET' && path == '/api/cron/blueprints') {
      return _json(req, 200, <String, dynamic>{
        'blueprints': <Map<String, dynamic>>[
          <String, dynamic>{
            'id': 'bp-morning-digest',
            'name': '每日研发晨报',
            'description': '自动汇总昨日 PR、未解决告警与待办事项',
            'schedule': '0 9 * * 1-5',
            'fields': <Map<String, dynamic>>[
              <String, dynamic>{
                'key': 'repo',
                'label': '目标仓库',
                'required': true,
                'default': 'grassbag',
              },
            ],
          },
        ],
      });
    }
    if (method == 'POST' && path == '/api/cron/blueprints/instantiate') {
      final bpId = (body['blueprint'] ?? body['id'] ?? '').toString();
      instantiatedBlueprints.add(bpId);
      return _json(req, 200, <String, dynamic>{'ok': true, 'job_id': 'cron-from-$bpId'});
    }
    if (method == 'GET' && path == '/api/cron/inbox') {
      return _json(req, 200, <String, dynamic>{'items': cronInbox});
    }
    if (method == 'POST' &&
        path.startsWith('/api/cron/inbox/') &&
        path.endsWith('/read')) {
      final id = Uri.decodeComponent(
        path.substring('/api/cron/inbox/'.length, path.length - '/read'.length),
      );
      for (final item in cronInbox) {
        if (item['id'] == id) item['read'] = true;
      }
      return _json(req, 200, <String, dynamic>{'ok': true});
    }

    return _json(req, 404, <String, dynamic>{'error': 'not_found', 'path': path});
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

class _TestAppController extends GrassBagController {
  _TestAppController(GrassBagAppState initialState) {
    state = initialState;
  }

  @override
  Future<void> refreshSchedules({bool silent = false}) async {}
}

/// Stateful pure-Dart fake implementing all 5 neutral extension ports for
/// fast, deterministic widget tests inside Flutter's FakeAsync test zone.
class _InMemoryWidgetFeaturePorts
    implements
        KernelMemoryPort,
        KernelSkillsPort,
        KernelProfilesPort,
        KernelSystemOpsPort,
        KernelCronExtensionsPort {
  final List<String> approvedPendingIds = <String>[];
  final List<KernelPendingMemoryItem> pending = <KernelPendingMemoryItem>[
    const KernelPendingMemoryItem(
      id: 'pm-101',
      target: 'memory',
      action: 'add',
      source: '会话 #409 · 发布回归复盘',
      createdAt: '2026-12-28 17:42',
      content: '构建 iOS Release 前需确认 ios-runtime-lock.json SHA-256 已刷新。',
      diffPreview: '+ 构建 iOS Release 前需确认 ios-runtime-lock.json SHA-256 已刷新。',
    ),
    const KernelPendingMemoryItem(
      id: 'pm-102',
      target: 'user',
      action: 'update',
      source: '会话 #411 · 主题偏好',
      createdAt: '2026-12-28 17:58',
      content: '夜间偏好深色午夜黑灰玻璃，白天偏好瓷白高通透模式。',
    ),
  ];
  int vramUsedMb = 9420;
  bool inboxRead = false;

  @override
  Future<KernelMemorySnapshot> loadMemory() async => const KernelMemorySnapshot(
        memoryDoc: '# MEMORY.md\n- 偏好 Apple 液态玻璃原生组件',
        userDoc: '# USER.md\n- 架构师',
        activeProvider: 'honcho',
        writeApprovalEnabled: true,
      );

  @override
  Future<List<KernelPendingMemoryItem>> listPendingWrites() async =>
      List<KernelPendingMemoryItem>.of(pending);

  @override
  Future<void> approvePendingWrite(String id, {String? editedContent}) async {
    approvedPendingIds.add(id);
    pending.removeWhere((e) => e.id == id);
  }

  @override
  Future<void> discardPendingWrite(String id) async =>
      pending.removeWhere((e) => e.id == id);

  @override
  Future<List<KernelMemoryProviderInfo>> listExternalProviders() async =>
      const <KernelMemoryProviderInfo>[
        KernelMemoryProviderInfo(
          id: 'honcho',
          displayName: 'Honcho',
          active: true,
          configured: true,
          supportsOAuth: true,
        ),
      ];

  @override
  Future<void> saveMemory({String? memoryDoc, String? userDoc}) async {}
  @override
  Future<void> resetMemory({String? target}) async {}
  @override
  Future<void> selectExternalProvider(String id) async {}
  @override
  Future<Map<String, dynamic>> loadProviderConfig(String id) async => const {};
  @override
  Future<void> saveProviderConfig(String id, Map<String, dynamic> c) async {}
  @override
  Future<String> setupProvider(String id, {Map<String, dynamic>? params}) async => 'ok';
  @override
  Future<KernelOAuthLaunchResult> startProviderOAuth(String id) async =>
      const KernelOAuthLaunchResult();
  @override
  Future<KernelOAuthLaunchResult> pollProviderOAuthStatus(String id) async =>
      const KernelOAuthLaunchResult();

  @override
  Future<List<KernelSkillEntry>> listInstalledSkills() async =>
      const <KernelSkillEntry>[
        KernelSkillEntry(
          name: 'git-review-pro',
          description: '自动审查 PR 改动',
          source: 'bundled',
          enabled: true,
          locked: true,
          usageCount: 42,
        ),
      ];

  @override
  Future<List<KernelSkillHubSource>> listHubSources() async =>
      const <KernelSkillHubSource>[
        KernelSkillHubSource(id: 'official', displayName: '官方精选', count: 24),
      ];

  @override
  Future<List<KernelHubSkillEntry>> searchHub({String query = '', String? source}) async =>
      const <KernelHubSkillEntry>[
        KernelHubSkillEntry(
          identifier: 'official/k8s-audit',
          name: 'k8s-audit',
          source: 'official',
          version: '1.4.0',
          description: 'Kubernetes 集群安全策略巡检',
        ),
      ];

  @override
  Future<KernelSkillScanReport> scanHubSkill(String identifier, {String? source}) async =>
      const KernelSkillScanReport(
        verdict: 'caution',
        policy: 'ask',
        findings: <KernelSkillScanFinding>[
          KernelSkillScanFinding(severity: 'medium', title: '受限网络访问'),
          KernelSkillScanFinding(severity: 'low', title: '附加 YAML 文件'),
        ],
      );

  @override
  Future<KernelCuratorStatus> loadCuratorStatus() async =>
      const KernelCuratorStatus(paused: false, totalNodes: 1);
  @override
  Future<List<KernelLearningNode>> listLearningNodes() async => const [];
  @override
  Future<KernelSkillDocument> loadSkillDocument(String name) async =>
      KernelSkillDocument(name: name, content: '# $name');
  @override
  Future<void> createSkill({required String name, required String content, String? description}) async {}
  @override
  Future<void> saveSkillDocument(String name, String content, {String? description}) async {}
  @override
  Future<void> toggleSkill(String name, {required bool enabled}) async {}
  @override
  Future<void> setSkillLock(String name, {required bool locked}) async {}
  @override
  Future<void> reloadSkills() async {}
  @override
  Future<KernelHubSkillPreview> previewHubSkill(String id, {String? source}) async =>
      KernelHubSkillPreview(identifier: id, name: id);
  @override
  Future<String> installHubSkill(String id, {String? source, bool force = false, String? confirmationToken}) async => 'ok';
  @override
  Future<String> updateHubSkill(String name) async => 'ok';
  @override
  Future<String> uninstallHubSkill(String name) async => 'ok';
  @override
  Future<void> setCuratorPaused(bool paused) async {}
  @override
  Future<String> runCuratorNow() async => 'ok';
  @override
  Future<KernelLearningNode> loadLearningNode(String id) async =>
      KernelLearningNode(id: id, title: id);
  @override
  Future<void> updateLearningNode(String id, {String? title, String? summary, String? content, bool? archived}) async {}
  @override
  Future<void> deleteLearningNode(String id) async {}

  @override
  Future<List<KernelRuntimeProfile>> listProfiles() async =>
      const <KernelRuntimeProfile>[
        KernelRuntimeProfile(
          name: 'default',
          displayName: '全栈主力助手',
          isActive: true,
          model: 'claude-sonnet-4',
          provider: 'openrouter',
        ),
      ];

  @override
  Future<List<KernelEnvSecretEntry>> listEnvSecrets() async =>
      const <KernelEnvSecretEntry>[
        KernelEnvSecretEntry(
          key: 'OPENROUTER_API_KEY',
          isSet: true,
          redactedValue: 'sk-or-••••8b2f',
          provider: 'OpenRouter',
          channelManaged: false,
        ),
        KernelEnvSecretEntry(
          key: 'TELEGRAM_BOT_TOKEN',
          isSet: true,
          redactedValue: '7812••••:AAH•x9',
          provider: 'Messaging Channels',
          channelManaged: true,
        ),
      ];

  @override
  Future<KernelEnvRevealResult> revealEnvSecret(String key) async =>
      KernelEnvRevealResult(
        key: key,
        value: 'sk-or-v1-secret-998877668b2f',
        remainingQuota: 4,
      );

  @override
  Future<void> switchProfile(String name) async {}
  @override
  Future<KernelRuntimeProfile> createProfile({required String name, String? displayName, String? description, String? model, String? provider}) async =>
      KernelRuntimeProfile(name: name, displayName: displayName ?? name);
  @override
  Future<String> loadProfileSoul(String name) async => '';
  @override
  Future<void> saveProfileSoul(String name, String content) async {}
  @override
  Future<void> updateProfileConfig(String name, {String? displayName, String? description, String? model, String? provider, List<String>? disabledSkills}) async {}
  @override
  Future<String> autoDescribeProfile(String name) async => '';
  @override
  Future<Map<String, dynamic>> exportProfile(String name) async => const {};
  @override
  Future<void> setEnvSecret(String key, String value) async {}
  @override
  Future<void> deleteEnvSecret(String key) async {}

  @override
  Future<({
    KernelLocalGpuHardware hardware,
    List<KernelLocalModelEntry> installed,
    List<KernelLocalModelJob> jobs,
  })> loadLocalComputeState() async => (
        hardware: KernelLocalGpuHardware(
          gpuName: 'NVIDIA RTX 4090 (24 GB)',
          backend: 'CUDA',
          vramTotalMb: 24576,
          vramUsedMb: vramUsedMb,
          runtimeInstalled: true,
          serverRunning: vramUsedMb > 0,
        ),
        installed: const <KernelLocalModelEntry>[],
        jobs: const <KernelLocalModelJob>[],
      );

  @override
  Future<void> ejectLocalModel() async {
    vramUsedMb = 0;
  }

  @override
  Future<List<KernelToolsetEntry>> listToolsets() async => const [];
  @override
  Future<void> toggleToolset(String name, {required bool enabled}) async {}
  @override
  Future<List<KernelTerminalBackendStatus>> listTerminalBackends() async => const [];
  @override
  Future<void> selectTerminalBackend(String id) async {}
  @override
  Future<List<KernelLocalModelEntry>> searchLocalModels(String q) async => const [];
  @override
  Future<void> activateLocalModel(String id) async {}
  @override
  Future<void> downloadLocalModel(KernelLocalModelEntry m) async {}
  @override
  Future<void> pauseLocalModelDownload(String id) async {}
  @override
  Future<void> resumeLocalModelDownload(String id) async {}
  @override
  Future<void> deleteLocalModel(String id) async {}
  @override
  Future<KernelSystemStats> loadSystemStats() async => const KernelSystemStats();
  @override
  Future<List<KernelLogEntry>> loadLogs({int lines = 80, String? level, String? search}) async => const [];
  @override
  Future<KernelOpsReport> runDoctor() async => const KernelOpsReport(kind: 'doctor', ok: true);
  @override
  Future<KernelOpsReport> runSecurityAudit() async => const KernelOpsReport(kind: 'security_audit', ok: true);
  @override
  Future<KernelUpdateStatus> checkSelfUpdate() async => const KernelUpdateStatus();

  @override
  Future<List<KernelCronDeliveryTarget>> listDeliveryTargets() async =>
      const <KernelCronDeliveryTarget>[
        KernelCronDeliveryTarget(id: 'inbox', label: '任务收件箱 (Inbox)', kind: 'inbox'),
      ];

  @override
  Future<List<KernelCronBlueprint>> listBlueprints() async =>
      const <KernelCronBlueprint>[
        KernelCronBlueprint(id: 'bp-1', name: '每日研发晨报', schedule: '0 9 * * 1-5'),
      ];

  @override
  Future<Map<String, dynamic>> instantiateBlueprint(String id, {Map<String, dynamic>? overrides}) async => const {};

  @override
  Future<List<KernelCronInboxItem>> listInbox() async => <KernelCronInboxItem>[
        KernelCronInboxItem(
          id: 'inb-1',
          title: '仓库健康晨报',
          summary: '全部绿灯',
          read: inboxRead,
        ),
      ];

  @override
  Future<void> markInboxRead(String id) async {
    inboxRead = true;
  }
}

Widget _wrapTestApp(
  Widget child, {
  required GrassBagAppState appState,
  bool isDark = false,
}) {
  return ProviderScope(
    overrides: [
      appProvider.overrideWith((_) => _TestAppController(appState)),
    ],
    child: MaterialApp(
      theme: GrassBagTokens.resolve(
        GrassBagAccent.teal,
        isDark ? Brightness.dark : Brightness.light,
      ).toMaterialTheme(),
      home: child,
    ),
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
  });

  group('Milestone 4-A E2E: HermesFeatureExtensions over local loopback gateway', () {
    late _LoopbackFeatureGateway gw;
    late HermesKernelClient client;

    setUp(() async {
      gw = await _LoopbackFeatureGateway.start();
      client = HermesKernelClient(
        KernelClientConfig(
          endpoint: HostEndpoint.http(
            baseUri: gw.baseUri,
            token: 'test-session-token',
          ),
          authMode: 'token',
          autoReconnect: false,
        ),
      );
    });

    tearDown(() async {
      await client.dispose();
      await gw.close();
    });

    test('MemoryPort: core read/write/reset, pending approve/edit/discard & 8 external providers', () async {
      final mem = client.memoryPort;
      final snap = await mem.loadMemory();
      expect(snap.memoryDoc, contains('液态玻璃'));
      expect(snap.userDoc, contains('架构师'));
      expect(snap.activeProvider, 'honcho');
      expect(snap.providers.length, greaterThanOrEqualTo(8));
      expect(
        snap.providers.map((p) => p.id),
        containsAll(['honcho', 'openviking', 'mem0', 'hindsight', 'holographic', 'supermemory', 'byterover', 'retaindb']),
      );

      await mem.saveMemory(memoryDoc: '# Updated Memory', userDoc: '# Updated User');
      expect(gw.memoryDoc, '# Updated Memory');
      expect(gw.userDoc, '# Updated User');

      final pending = await mem.listPendingWrites();
      expect(pending, hasLength(2));
      await mem.approvePendingWrite('pm-101', editedContent: '已人工修订的发布规则');
      expect(gw.approvedPendingIds, contains('pm-101'));
      expect(gw.lastApprovedEditedContent, '已人工修订的发布规则');

      await mem.discardPendingWrite('pm-102');
      expect(gw.discardedPendingIds, contains('pm-102'));
      expect(await mem.listPendingWrites(), isEmpty);

      await mem.selectExternalProvider('mem0');
      expect(gw.activeMemoryProvider, 'mem0');
      await mem.saveProviderConfig('mem0', {'api_key': 'm0-test'});
      expect((await mem.loadProviderConfig('mem0'))['api_key'], 'm0-test');
      expect(await mem.setupProvider('mem0'), contains('初始化'));
      final oauth = await mem.startProviderOAuth('mem0');
      expect(oauth.authorizeUrl, contains('oauth.example.test'));
      final oauthStatus = await mem.pollProviderOAuthStatus('mem0');
      expect(oauthStatus.connected, isTrue);

      await mem.resetMemory(target: 'user');
      expect(gw.userDoc, isEmpty);
    });

    test('SkillsPort: installed toggle/lock/editor/reload, Hub scan/install/update/uninstall & Curator/Learning', () async {
      final skills = client.skillsPort;
      final installed = await skills.listInstalledSkills();
      expect(installed, hasLength(2));
      expect(installed.first.locked, isTrue);

      await skills.toggleSkill('docker-ops-helper', enabled: false);
      await skills.setSkillLock('docker-ops-helper', locked: true);
      final updated = await skills.listInstalledSkills();
      final docker = updated.firstWhere((s) => s.name == 'docker-ops-helper');
      expect(docker.enabled, isFalse);
      expect(docker.locked, isTrue);

      final doc = await skills.loadSkillDocument('git-review-pro');
      expect(doc.content, contains('边界条件'));
      await skills.saveSkillDocument('git-review-pro', '# Updated SKILL');
      expect(gw.skillContents['git-review-pro'], '# Updated SKILL');

      await skills.createSkill(name: 'custom-qa', content: '# custom-qa');
      await skills.reloadSkills();
      expect(gw.reloadSkillsCount, 1);

      final sources = await skills.listHubSources();
      expect(sources, isNotEmpty);
      final hubList = await skills.searchHub(query: 'k8s');
      expect(hubList.single.identifier, 'official/k8s-audit');

      final preview = await skills.previewHubSkill('official/k8s-audit');
      expect(preview.files, contains('SKILL.md'));

      final scan = await skills.scanHubSkill('official/k8s-audit');
      expect(scan.verdict, 'caution');
      expect(scan.policy, 'ask');
      expect(scan.mediumCount, 1);
      expect(scan.lowCount, 1);

      expect(
        await skills.installHubSkill(
          'official/k8s-audit',
          confirmationToken: scan.confirmationToken,
        ),
        contains('安装'),
      );
      expect(await skills.updateHubSkill('sql-tuning'), contains('更新'));
      expect(await skills.uninstallHubSkill('sql-tuning'), contains('卸载'));

      final curator = await skills.loadCuratorStatus();
      expect(curator.paused, isFalse);
      await skills.setCuratorPaused(true);
      expect(gw.curatorPaused, isTrue);
      await skills.runCuratorNow();
      expect(gw.curatorRunCount, 1);

      final nodes = await skills.listLearningNodes();
      expect(nodes.single.id, 'ln-1');
      await skills.updateLearningNode('ln-1', title: '单飞刷新锁 v2', archived: true);
      final detail = await skills.loadLearningNode('ln-1');
      expect(detail.title, '单飞刷新锁 v2');
      expect(detail.archived, isTrue);
      await skills.deleteLearningNode('ln-1');
      expect(await skills.listLearningNodes(), isEmpty);
    });

    test('ProfilesPort & SystemOpsPort: multi-profile, .env reveal rate-limit, Toolsets, GGUF VRAM eject & Doctor', () async {
      final profiles = client.profilesPort;
      final ops = client.systemOpsPort;

      final list = await profiles.listProfiles();
      expect(list, hasLength(2));
      await profiles.switchProfile('ops-guardian');
      expect(gw.activeProfile, 'ops-guardian');

      final soul = await profiles.loadProfileSoul('ops-guardian');
      expect(soul, contains('安全第一'));
      await profiles.saveProfileSoul('ops-guardian', '# SOUL updated');
      expect(gw.profileSouls['ops-guardian'], '# SOUL updated');

      final autoDesc = await profiles.autoDescribeProfile('ops-guardian');
      expect(autoDesc, contains('AI 自动提炼'));
      final exported = await profiles.exportProfile('ops-guardian');
      expect(exported['profile'], 'ops-guardian');

      final secrets = await profiles.listEnvSecrets();
      expect(secrets.any((e) => e.key == 'TELEGRAM_BOT_TOKEN' && e.channelManaged), isTrue);

      final revealed = await profiles.revealEnvSecret('OPENROUTER_API_KEY');
      expect(revealed.value, 'sk-or-v1-secret-998877668b2f');
      expect(revealed.remainingQuota, 4);

      // Exhaust 5/30s reveal rate limit
      for (var i = 0; i < 4; i++) {
        await profiles.revealEnvSecret('OPENROUTER_API_KEY');
      }
      expect(
        () => profiles.revealEnvSecret('OPENROUTER_API_KEY'),
        throwsA(isA<Exception>()),
      );

      await profiles.setEnvSecret('ANTHROPIC_API_KEY', 'sk-ant-12345678');
      await profiles.deleteEnvSecret('ANTHROPIC_API_KEY');

      final toolsets = await ops.listToolsets();
      expect(toolsets, hasLength(2));
      await ops.toggleToolset('web_search', enabled: true);
      expect(gw.toolsets.firstWhere((t) => t['name'] == 'web_search')['enabled'], isTrue);

      final backends = await ops.listTerminalBackends();
      expect(backends.map((b) => b.id), containsAll(['local', 'docker', 'ssh', 'modal', 'daytona', 'vercel_sandbox']));
      await ops.selectTerminalBackend('local');
      expect(gw.activeTerminalBackend, 'local');

      final compute = await ops.loadLocalComputeState();
      expect(compute.hardware.gpuName, contains('4090'));
      expect(compute.hardware.vramUsedMb, 9420);
      expect(compute.installed, hasLength(2));
      expect(compute.jobs.single.status, 'downloading');

      await ops.pauseLocalModelDownload('dl-job-1');
      expect(gw.localJobs.single['status'], 'paused');
      await ops.resumeLocalModelDownload('dl-job-1');
      expect(gw.localJobs.single['status'], 'downloading');

      await ops.ejectLocalModel();
      expect(gw.vramUsedMb, 0);
      expect(gw.activeLocalModelId, isNull);
      await ops.activateLocalModel('llama-3.3-8b-q8');
      expect(gw.activeLocalModelId, 'llama-3.3-8b-q8');

      final searched = await ops.searchLocalModels('Qwen3');
      expect(searched.single.name, 'Qwen3-32B-GGUF');
      await ops.downloadLocalModel(searched.single);
      expect(gw.localJobs.length, 2);

      final stats = await ops.loadSystemStats();
      expect(stats.hostname, 'lab-gpu-01');
      final logs = await ops.loadLogs(level: 'WARN');
      expect(logs, isNotEmpty);
      final doctor = await ops.runDoctor();
      expect(doctor.ok, isTrue);
      final audit = await ops.runSecurityAudit();
      expect(audit.ok, isTrue);
      final update = await ops.checkSelfUpdate();
      expect(update.updateAvailable, isTrue);
      expect(update.latestVersion, '0.24.1');
    });

    test('CronExtensionsPort: delivery targets, blueprints instantiate & inbox mark-read', () async {
      final cron = client.cronExtensionsPort;
      final targets = await cron.listDeliveryTargets();
      expect(targets.map((t) => t.id), containsAll(['inbox', 'telegram:ops', 'local']));

      final blueprints = await cron.listBlueprints();
      expect(blueprints.single.id, 'bp-morning-digest');
      await cron.instantiateBlueprint('bp-morning-digest', overrides: {'repo': 'grassbag'});
      expect(gw.instantiatedBlueprints, contains('bp-morning-digest'));

      final inbox = await cron.listInbox();
      expect(inbox.single.read, isFalse);
      await cron.markInboxRead('inb-1');
      final inboxAfter = await cron.listInbox();
      expect(inboxAfter.single.read, isTrue);
    });
  });

  group('Milestone 4-A Widget & Capability Gating Verification', () {
    late _InMemoryWidgetFeaturePorts ports;

    const testHost = ManagedHost(
      id: 'local',
      name: '本机主机',
      address: 'http://127.0.0.1:3080',
      latency: '2ms',
      isLocal: true,
      online: true,
      bridged: true,
    );

    const remoteHost = ManagedHost(
      id: 'remote-1',
      name: '远程算力主机',
      address: 'http://127.0.0.1:9120',
      latency: '18ms',
      isLocal: false,
      kernelId: 'hermes',
      online: true,
      bridged: true,
      activeProfile: 'default',
    );

    setUp(() {
      ports = _InMemoryWidgetFeaturePorts();
    });

    testWidgets('DSH capabilities hide all new hub tiles in AllFeaturesPage & SettingsPage (zero regression)', (tester) async {
      const dshState = GrassBagAppState(
        kernel: DshKernelAdapter.instance,
        glassTier: GrassBagGlassTier.solid,
        hosts: <ManagedHost>[testHost],
        activeHostId: 'local',
      );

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

      expect(find.text('记忆中心'), findsNothing);
      expect(find.text('技能中心'), findsNothing);
      expect(find.text('多实例与算力'), findsNothing);

      // Verify controller extension ports stay null on DSH
      final container = ProviderContainer(
        overrides: [appProvider.overrideWith((_) => _TestAppController(dshState))],
      );
      addTearDown(container.dispose);
      final ctrl = container.read(appProvider.notifier);
      expect(ctrl.memoryPort, isNull);
      expect(ctrl.skillsPort, isNull);
      expect(ctrl.profilesPort, isNull);
      expect(ctrl.systemOpsPort, isNull);
      expect(ctrl.cronExtensionsPort, isNull);

      await tester.pumpWidget(
        _wrapTestApp(
          SettingsPage(onOpenWebUi: () {}),
          appState: dshState,
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('记忆中心'), findsNothing);
      expect(find.text('技能中心'), findsNothing);
      expect(find.text('多实例与密钥算力'), findsNothing);
    });

    testWidgets('Capability-enabled kernel illuminates AllFeaturesPage & SettingsPage hub entries with badges', (tester) async {
      const enabledState = GrassBagAppState(
        kernel: HermesKernelAdapter.instance,
        glassTier: GrassBagGlassTier.solid,
        hosts: <ManagedHost>[testHost, remoteHost],
        activeHostId: 'remote-1',
        pendingMemoryCount: 2,
        cronInboxUnreadCount: 1,
      );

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
          appState: enabledState,
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('记忆中心'), findsOneWidget);
      expect(find.text('2 待审'), findsOneWidget);
      expect(find.text('技能中心'), findsOneWidget);
      expect(find.text('多实例与算力'), findsOneWidget);
    });

    testWidgets('MemoryCenterPage renders core docs, approves pending write & switches external provider', (tester) async {
      const enabledState = GrassBagAppState(
        kernel: HermesKernelAdapter.instance,
        glassTier: GrassBagGlassTier.solid,
        hosts: <ManagedHost>[testHost, remoteHost],
        activeHostId: 'remote-1',
      );
      await tester.pumpWidget(
        _wrapTestApp(
          MemoryCenterPage(
            initialTabIndex: 1,
            memoryPortOverride: ports,
          ),
          appState: enabledState,
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('待审队列 (2)'), findsOneWidget);
      expect(find.byKey(const ValueKey('pending-memory-pm-101')), findsOneWidget);

      await tester.tap(find.text('批准写入').first);
      await tester.pumpAndSettle();
      expect(ports.approvedPendingIds, contains('pm-101'));
    });

    testWidgets('SkillsCenterPage renders quarantine scan shield & lock switch', (tester) async {
      const enabledState = GrassBagAppState(
        kernel: HermesKernelAdapter.instance,
        glassTier: GrassBagGlassTier.solid,
        hosts: <ManagedHost>[testHost, remoteHost],
        activeHostId: 'remote-1',
      );
      await tester.pumpWidget(
        _wrapTestApp(
          SkillsCenterPage(
            initialTabIndex: 1,
            skillsPortOverride: ports,
            initialPinnedScanIdentifier: 'official/k8s-audit',
          ),
          appState: enabledState,
        ),
      );
      await tester.pumpAndSettle();

      expect(find.byKey(const ValueKey('quarantine-scan-shield')), findsOneWidget);
      expect(find.text('策略：需确认 (ask)'), findsOneWidget);
      expect(find.text('中危 1'), findsOneWidget);
    });

    testWidgets('ProfilesAndEnvPage reveals rate-limited secret and masks on leave + ejects GPU VRAM', (tester) async {
      const enabledState = GrassBagAppState(
        kernel: HermesKernelAdapter.instance,
        glassTier: GrassBagGlassTier.solid,
        hosts: <ManagedHost>[testHost, remoteHost],
        activeHostId: 'remote-1',
      );
      await tester.pumpWidget(
        _wrapTestApp(
          ProfilesAndEnvPage(
            initialTabIndex: 1,
            profilesPortOverride: ports,
            systemOpsPortOverride: ports,
          ),
          appState: enabledState,
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('OPENROUTER_API_KEY'), findsOneWidget);
      expect(find.text('频道托管只读'), findsOneWidget);
      await tester.tap(find.text('查看明文').first);
      await tester.pumpAndSettle();
      expect(find.text('sk-or-v1-secret-998877668b2f'), findsOneWidget);

      // Switching away to tab 2 (Compute & Ops) masks revealed secrets & shows GPU VRAM
      await tester.tap(find.text('算力与运维'));
      await tester.pumpAndSettle();
      expect(find.text('NVIDIA RTX 4090 (24 GB)'), findsOneWidget);
      expect(find.text('释放显存'), findsOneWidget);

      await tester.tap(find.text('释放显存'));
      await tester.pumpAndSettle();
      expect(ports.vramUsedMb, 0);
    });

    testWidgets('SchedulesPage illuminates Blueprints and Inbox when cronExtensionsPort is present', (tester) async {
      const enabledState = GrassBagAppState(
        kernel: HermesKernelAdapter.instance,
        glassTier: GrassBagGlassTier.solid,
        hosts: <ManagedHost>[testHost, remoteHost],
        activeHostId: 'remote-1',
        connectionPhase: ConnectionPhase.connected,
      );
      await tester.pumpWidget(
        _wrapTestApp(
          SchedulesPage(cronExtensionsPortOverride: ports),
          appState: enabledState,
        ),
      );
      await tester.pumpAndSettle();

      expect(find.byKey(const ValueKey('schedules-blueprints-btn')), findsOneWidget);
      expect(find.byKey(const ValueKey('schedules-inbox-btn')), findsOneWidget);
      expect(find.text('任务收件箱 (1 未读)'), findsOneWidget);
    });

    test('100% neutral naming check: zero Hermes literals in new UI & neutral contract files', () {
      const neutralFiles = <String>[
        'lib/kernel/kernel_feature_models.dart',
        'lib/ui/features/memory_center_page.dart',
        'lib/ui/features/skills_center_page.dart',
        'lib/ui/features/profiles_and_env_page.dart',
      ];
      final forbidden = RegExp(r'hermes', caseSensitive: false);
      for (final rel in neutralFiles) {
        final content = File(rel).readAsStringSync();
        expect(
          forbidden.hasMatch(content),
          isFalse,
          reason: '$rel MUST remain 100% kernel-neutral with zero Hermes literals',
        );
      }
    });
  });
}
