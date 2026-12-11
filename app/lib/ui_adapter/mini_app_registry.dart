import 'dart:async';

import 'package:flutter/foundation.dart';

import '../data/grassbag_storage.dart';
import 'ui_protocol.dart';

/// Persistent registry managing GrassBag's built-in showcase Mini-Apps and user-authored
/// custom native apps built on top of `GbUiProtocol v1` & the UI Adapter Layer.
class GbMiniAppRegistry extends ChangeNotifier {
  GbMiniAppRegistry._();

  static final GbMiniAppRegistry instance = GbMiniAppRegistry._();

  bool _loaded = false;
  List<GbMiniAppPackage> _customApps = const [];

  bool get loaded => _loaded;
  List<GbMiniAppPackage> get customApps => List<GbMiniAppPackage>.unmodifiable(_customApps);
  List<GbMiniAppPackage> get builtInApps => kBuiltInMiniApps;

  /// All installed apps: user custom apps first, followed by built-in apps not overridden by id.
  List<GbMiniAppPackage> get allApps {
    final customIds = {for (final a in _customApps) a.id};
    return <GbMiniAppPackage>[
      ..._customApps,
      for (final b in kBuiltInMiniApps)
        if (!customIds.contains(b.id)) b,
    ];
  }

  GbMiniAppPackage? findById(String id) {
    for (final a in _customApps) {
      if (a.id == id) return a;
    }
    for (final b in kBuiltInMiniApps) {
      if (b.id == id) return b;
    }
    return null;
  }

  Future<void> ensureLoaded({bool force = false}) async {
    if (_loaded && !force) return;
    final rawList = await GrassBagStorage.instance.loadCustomMiniApps();
    final parsed = <GbMiniAppPackage>[];
    for (final map in rawList) {
      try {
        final pkg = GbMiniAppPackage.fromJson(map);
        if (pkg.id.isNotEmpty && pkg.pages.isNotEmpty) {
          parsed.add(pkg);
        }
      } catch (_) {}
    }
    _customApps = parsed;
    _loaded = true;
    notifyListeners();
  }

  Future<void> upsertCustomApp(GbMiniAppPackage package) async {
    await ensureLoaded();
    final stamped = package.copyWith(
      builtIn: false,
      updatedAtMs: DateTime.now().millisecondsSinceEpoch,
    );
    final next = <GbMiniAppPackage>[
      stamped,
      for (final a in _customApps)
        if (a.id != stamped.id) a,
    ];
    _customApps = next;
    await GrassBagStorage.instance.saveCustomMiniApps(
      [for (final a in next) a.toJson()],
    );
    notifyListeners();
  }

  Future<void> deleteCustomApp(String id) async {
    await ensureLoaded();
    final next = _customApps.where((a) => a.id != id).toList(growable: false);
    if (next.length == _customApps.length) return;
    _customApps = next;
    await GrassBagStorage.instance.saveCustomMiniApps(
      [for (final a in next) a.toJson()],
    );
    await GrassBagStorage.instance.clearMiniAppState(id);
    notifyListeners();
  }

  Future<GbMiniAppValidationResult> importFromJson(String rawJson) async {
    final result = GbMiniAppValidationResult.parseAndValidateJson(rawJson);
    if (!result.ok || result.package == null) return result;
    await upsertCustomApp(result.package!);
    return result;
  }

  Future<GbMiniAppPackage> duplicateApp(GbMiniAppPackage source) async {
    await ensureLoaded();
    final existingIds = {for (final a in allApps) a.id};
    var idx = 1;
    var candidateId = '${source.id}-custom';
    while (existingIds.contains(candidateId)) {
      idx++;
      candidateId = '${source.id}-custom-$idx';
    }
    final copy = source.copyWith(
      id: candidateId,
      name: '${source.name}（副本）',
      author: '我',
      builtIn: false,
      updatedAtMs: DateTime.now().millisecondsSinceEpoch,
    );
    await upsertCustomApp(copy);
    return copy;
  }

  /// Resets in-memory cache for unit/widget tests.
  void resetForTest() {
    _loaded = false;
    _customApps = const [];
  }

  /// Generates a concise, protocol-accurate prompt so users can ask GrassBag AI
  /// to author a brand-new native Mini-App JSON ready for 1-tap import.
  static String buildAiMiniAppGeneratorPrompt(String userIdea) {
    final idea = userIdea.trim().isEmpty ? '一个番茄钟与每日习惯追踪小程序' : userIdea.trim();
    return '''请为我设计一个可直接导入 GrassBag 原生小程序引擎（GbUiProtocol v1）的 JSON 配置，只输出一个 ```grassbag-miniapp 代码块，不要夹杂多余解释。

需求：$idea

协议规范（严格遵守）：
1. 顶层字段：
   - "schemaVersion": 1
   - "id": 唯一英文 kebab-case 标识（如 "habit-tracker"）
   - "name": 中文名称
   - "subtitle": 一句话简介
   - "icon": 图标名（可选 sparkles / bolt / clock / check / list / folder / doc / terminal / chart / gauge / desktop / globe / gear / flame / star / heart / cube / chat）
   - "initialPage": 首页 ID（如 "home"）
   - "initialState": 初始状态 JSON 对象
   - "pages": { "<pageId>": { "title": "...", "subtitle": "...", "body": { ... } } }
2. 可用节点 type：
   - 布局：column / row / wrap / grid / spacer / divider / if（when + then + else）/ for_each（items + itemTemplate + emptyText）
   - 展示：hero / card / section / tabs / list_tile / text / markdown / metric / kv_list / progress / badge / alert / empty_state
   - 交互：button / actions / switch / slider / segmented / text_field / chips
3. 表达式绑定：支持 {{state.xxx}}、{{host.name}}、{{host.connected}}、{{host.model}}、{{host.workspace}}、{{item.xxx}}、{{index}}、三元运算、加减乘除与比较、list.length。
4. 可用 action.type：
   - set_state / toggle_state / increment / append_item（payload.clearKey 可清空输入框）/ toggle_item（payload.field 默认 "done"）/ remove_item / reset_state
   - navigate / pop / toast / copy / open_url / dsh_prompt（发送指令到 GrassBag 对话）/ batch（steps 数组）
5. 设计要求：结构清晰、卡片分组美观、至少包含可交互的本地状态更新与有实用价值的按钮或工作流，保证在 iPhone / iPad / macOS / Android 上不挤压、不溢出。''';
  }
}

/// Starter template used when creating a blank Mini-App in the Studio Editor.
GbMiniAppPackage createBlankMiniAppTemplate() {
  final ts = DateTime.now().millisecondsSinceEpoch % 10000;
  return GbMiniAppPackage(
    id: 'my-miniapp-$ts',
    name: '我的原生小程序',
    subtitle: '由 GrassBag UI 转接层驱动的自定义原生应用',
    icon: 'cube',
    author: '我',
    initialPage: 'home',
    initialState: const <String, dynamic>{
      'count': 1,
      'proMode': true,
      'draft': '',
      'tabIndex': 0,
    },
    pages: <String, GbMiniAppPageSpec>{
      'home': GbMiniAppPageSpec(
        id: 'home',
        title: '我的原生小程序',
        subtitle: '实时编辑 · 原生 Impeller 渲染',
        body: const <String, dynamic>{
          'type': 'column',
          'spacing': 12,
          'children': [
            {
              'type': 'hero',
              'icon': 'cube',
              'title': '你好，{{host.name}}',
              'subtitle': '当前运行平台：{{host.platform}} · 状态：{{host.status}}',
              'badge': '计数 {{state.count}}',
              'tone': 'accent',
            },
            {
              'type': 'card',
              'title': '交互演示',
              'subtitle': '所有控件均走 GrassBag 自研 UI 转接层，无 PlatformView 裁切错位',
              'children': [
                {
                  'type': 'segmented',
                  'bind': 'tabIndex',
                  'options': ['概览', '高级', '提示词'],
                },
                {'type': 'spacer', 'height': 10},
                {
                  'type': 'list_tile',
                  'title': '专业模式',
                  'subtitle': '切换本地响应式状态',
                  'trailing': {
                    'type': 'switch',
                    'bind': 'proMode',
                  },
                },
                {'type': 'divider'},
                {
                  'type': 'text_field',
                  'bind': 'draft',
                  'label': '快速备忘或指令',
                  'placeholder': '输入内容，点击下方按钮发送到对话或弹窗提示...',
                },
                {'type': 'spacer', 'height': 10},
                {
                  'type': 'row',
                  'spacing': 8,
                  'children': [
                    {
                      'type': 'button',
                      'label': '+1 计数',
                      'variant': 'primary',
                      'icon': 'plus',
                      'flex': 1,
                      'action': {'type': 'increment', 'target': 'count', 'value': 1},
                    },
                    {
                      'type': 'button',
                      'label': '发送给 AI',
                      'variant': 'secondary',
                      'icon': 'send',
                      'flex': 1,
                      'action': {
                        'type': 'dsh_prompt',
                        'value': '{{state.draft || "请帮我检查当前工作区项目状态"}}',
                      },
                    },
                  ],
                },
              ],
            },
          ],
        },
      ),
    },
  );
}

/// Built-in showcase native Mini-Apps proving GrassBag's UI Adapter across offline state,
/// multi-page navigation, forms, sliders, switches, segmented filters, and DSH AI dispatch.
final List<GbMiniAppPackage> kBuiltInMiniApps = <GbMiniAppPackage>[
  // 1. Standalone offline native app: Focus & Todo Studio (multi-page + persistent local state!)
  GbMiniAppPackage(
    id: 'focus-todo-studio',
    name: '原生待办与专注看板',
    subtitle: '离线可用的多页原生任务与专注时长管理小程序',
    icon: 'check',
    accent: 'teal',
    version: '1.0.0',
    author: 'GrassBag 官方示例',
    builtIn: true,
    initialPage: 'home',
    initialState: const <String, dynamic>{
      'filterIndex': 0,
      'newTask': '',
      'focusMinutes': 25,
      'deepFocus': true,
      'tasks': [
        {'title': '验证 macOS / iOS UI 转接层零挤压布局', 'done': true},
        {'title': '连接本机 DSH Desktop 并测试会话流', 'done': false},
        {'title': '用 AI 生成我的第一个自定义原生小程序', 'done': false},
      ],
    },
    pages: <String, GbMiniAppPageSpec>{
      'home': GbMiniAppPageSpec(
        id: 'home',
        title: '原生待办与专注看板',
        subtitle: '本地持久化 · 多页面导航',
        body: const <String, dynamic>{
          'type': 'column',
          'spacing': 12,
          'children': [
            {
              'type': 'hero',
              'icon': 'check',
              'title': '今日专注工作台',
              'subtitle': '纯 GrassBag UI 转接层声明式构建，支持 iPhone / iPad / macOS / Android',
              'badge': '{{state.tasks.length}} 项任务',
              'tone': 'accent',
            },
            {
              'type': 'grid',
              'columns': 2,
              'spacing': 10,
              'children': [
                {
                  'type': 'metric',
                  'label': '总任务数',
                  'value': '{{state.tasks.length}}',
                  'hint': '自动持久化保存',
                  'tone': 'accent',
                },
                {
                  'type': 'metric',
                  'label': '专注番茄时长',
                  'value': '{{state.focusMinutes}} 分钟',
                  'hint': '{{state.deepFocus ? "深度免打扰已开" : "标准模式"}}',
                  'tone': 'ok',
                },
              ],
            },
            {
              'type': 'card',
              'title': '快速新增任务',
              'children': [
                {
                  'type': 'text_field',
                  'bind': 'newTask',
                  'placeholder': '输入待办事项，例如：整理发版清单...',
                },
                {'type': 'spacer', 'height': 10},
                {
                  'type': 'row',
                  'spacing': 8,
                  'children': [
                    {
                      'type': 'button',
                      'label': '添加任务',
                      'icon': 'plus',
                      'variant': 'primary',
                      'flex': 2,
                      'action': {
                        'type': 'append_item',
                        'target': 'tasks',
                        'value': {'title': '{{state.newTask}}', 'done': false},
                        'payload': {
                          'clearKey': 'newTask',
                          'emptyMessage': '请先输入任务内容',
                        },
                      },
                    },
                    {
                      'type': 'button',
                      'label': '专注设置',
                      'icon': 'clock',
                      'variant': 'secondary',
                      'flex': 1,
                      'action': {'type': 'navigate', 'target': 'settings'},
                    },
                  ],
                },
              ],
            },
            {
              'type': 'card',
              'title': '任务清单',
              'trailing': {
                'type': 'badge',
                'label': '{{state.filterIndex == 0 ? "全部" : (state.filterIndex == 1 ? "待办" : "已完成")}}',
                'tone': 'accent',
              },
              'children': [
                {
                  'type': 'segmented',
                  'bind': 'filterIndex',
                  'options': ['全部', '待办', '已完成'],
                },
                {'type': 'spacer', 'height': 10},
                {
                  'type': 'for_each',
                  'items': '{{state.tasks}}',
                  'spacing': 6,
                  'emptyText': '还没有任务，点击上方「添加任务」开始吧！',
                  'itemTemplate': {
                    'type': 'if',
                    'when': '{{state.filterIndex == 0 || (state.filterIndex == 1 && !item.done) || (state.filterIndex == 2 && item.done)}}',
                    'then': {
                      'type': 'list_tile',
                      'icon': '{{item.done ? "check" : "list"}}',
                      'tone': '{{item.done ? "ok" : "accent"}}',
                      'title': '{{item.title}}',
                      'subtitle': '{{item.done ? "已完成 · 点击切换状态" : "进行中 · 点击标记完成"}}',
                      'onTap': {
                        'type': 'toggle_item',
                        'target': 'tasks',
                        'value': '{{index}}',
                        'payload': {'field': 'done'},
                      },
                      'trailing': {
                        'type': 'button',
                        'label': '删除',
                        'variant': 'ghost',
                        'height': 32,
                        'action': {
                          'type': 'remove_item',
                          'target': 'tasks',
                          'value': '{{index}}',
                        },
                      },
                    },
                  },
                },
              ],
            },
          ],
        },
      ),
      'settings': GbMiniAppPageSpec(
        id: 'settings',
        title: '专注节奏设置',
        subtitle: '多页面二级配置示例',
        body: const <String, dynamic>{
          'type': 'column',
          'spacing': 12,
          'children': [
            {
              'type': 'card',
              'title': '专注参数',
              'subtitle': '拖动滑块与切换开关实时更新首页指标',
              'children': [
                {
                  'type': 'slider',
                  'bind': 'focusMinutes',
                  'label': '单轮专注时长（分钟）',
                  'min': 10,
                  'max': 90,
                  'divisions': 16,
                  'unit': ' 分钟',
                },
                {'type': 'divider'},
                {
                  'type': 'list_tile',
                  'title': '深度免打扰模式',
                  'subtitle': '专注期间减少额外提示干扰',
                  'trailing': {
                    'type': 'switch',
                    'bind': 'deepFocus',
                  },
                },
              ],
            },
            {
              'type': 'button',
              'label': '让 AI 为我排一份 {{state.focusMinutes}} 分钟专注计划',
              'icon': 'sparkles',
              'variant': 'primary',
              'expanded': true,
              'action': {
                'type': 'dsh_prompt',
                'value': '请帮我制定一个单轮 {{state.focusMinutes}} 分钟的高效专注冲刺计划，当前我有 {{state.tasks.length}} 个待办任务，请给出节奏建议与休息安排。',
              },
            },
            {
              'type': 'button',
              'label': '返回任务清单',
              'variant': 'secondary',
              'expanded': true,
              'action': {'type': 'pop'},
            },
          ],
        },
      ),
    },
  ),

  // 2. AI Workflow Launcher: Compose structured engineering prompts & dispatch straight into DSH chat!
  GbMiniAppPackage(
    id: 'ai-workflow-launcher',
    name: 'AI 工程工作流启动器',
    subtitle: '可视化组装代码审查、架构设计与排障指令，一键派发给 DSH',
    icon: 'bolt',
    accent: 'indigo',
    version: '1.0.0',
    author: 'GrassBag 官方示例',
    builtIn: true,
    initialPage: 'home',
    initialState: const <String, dynamic>{
      'modeIndex': 0,
      'targetScope': '',
      'includeTests': true,
      'strictRiskAudit': true,
      'detailLevel': 2,
    },
    pages: <String, GbMiniAppPageSpec>{
      'home': GbMiniAppPageSpec(
        id: 'home',
        title: 'AI 工程工作流启动器',
        subtitle: '当前主机：{{host.name}} · {{host.model}}',
        body: const <String, dynamic>{
          'type': 'column',
          'spacing': 12,
          'children': [
            {
              'type': 'hero',
              'icon': 'bolt',
              'title': '结构化工程任务派发',
              'subtitle': '工作区：{{host.workspace}} · 状态：{{host.status}}',
              'badge': '{{host.connected ? "可直发对话" : "离线可复制"}}',
              'tone': '{{host.connected ? "ok" : "warn"}}',
            },
            {
              'type': 'card',
              'title': '1. 选择工作流模板',
              'children': [
                {
                  'type': 'segmented',
                  'bind': 'modeIndex',
                  'options': ['代码审查', '架构设计', '缺陷排查', '文档整理'],
                },
                {'type': 'spacer', 'height': 12},
                {
                  'type': 'text_field',
                  'bind': 'targetScope',
                  'label': '目标模块 / 文件 / 问题描述',
                  'placeholder': '例如：检查 macOS 窗口标题栏与 LAN 自动连接逻辑...',
                  'maxLines': 3,
                },
              ],
            },
            {
              'type': 'card',
              'title': '2. 输出质量选项',
              'children': [
                {
                  'type': 'list_tile',
                  'title': '附带自动化测试方案',
                  'subtitle': '要求输出关键边界用例与回归验证命令',
                  'trailing': {'type': 'switch', 'bind': 'includeTests'},
                },
                {'type': 'divider'},
                {
                  'type': 'list_tile',
                  'title': '严格风险与兼容性审计',
                  'subtitle': '重点排查跨平台回归、并发竞争与安全边界',
                  'trailing': {'type': 'switch', 'bind': 'strictRiskAudit'},
                },
                {'type': 'divider'},
                {
                  'type': 'slider',
                  'bind': 'detailLevel',
                  'label': '分析详尽度（1 精简 · 2 标准 · 3 深度）',
                  'min': 1,
                  'max': 3,
                  'divisions': 2,
                },
              ],
            },
            {
              'type': 'row',
              'spacing': 10,
              'children': [
                {
                  'type': 'button',
                  'label': '一键派发给 DSH',
                  'icon': 'send',
                  'variant': 'primary',
                  'flex': 2,
                  'action': {
                    'type': 'dsh_prompt',
                    'value': '请执行【{{state.modeIndex == 0 ? "代码审查" : (state.modeIndex == 1 ? "架构设计" : (state.modeIndex == 2 ? "缺陷排查" : "文档整理"))}}】任务。\n目标范围：{{state.targetScope || "当前工作区最新改动"}}\n分析深度：{{state.detailLevel}}/3\n附加要求：{{state.includeTests ? "包含自动化验证测试方案；" : ""}}{{state.strictRiskAudit ? "严格审计跨平台兼容性与边界风险。" : "保持简洁直接。"}}',
                  },
                },
                {
                  'type': 'button',
                  'label': '复制提示词',
                  'icon': 'copy',
                  'variant': 'secondary',
                  'flex': 1,
                  'action': {
                    'type': 'copy',
                    'value': '请执行【{{state.modeIndex == 0 ? "代码审查" : (state.modeIndex == 1 ? "架构设计" : (state.modeIndex == 2 ? "缺陷排查" : "文档整理"))}}】任务。目标范围：{{state.targetScope || "当前工作区最新改动"}}；分析深度：{{state.detailLevel}}/3。',
                    'payload': {'toast': '结构化提示词已复制'},
                  },
                },
              ],
            },
          ],
        },
      ),
    },
  ),

  // 3. Host Control Deck: Live telemetry & quick actions bound to active GrassBag host!
  GbMiniAppPackage(
    id: 'host-control-deck',
    name: '主机与工作台速控面板',
    subtitle: '实时查看当前 DSH 主机状态、工作区信息与一键健康巡检',
    icon: 'desktop',
    accent: 'emerald',
    version: '1.0.0',
    author: 'GrassBag 官方示例',
    builtIn: true,
    initialPage: 'home',
    initialState: const <String, dynamic>{
      'selectedAction': 0,
    },
    pages: <String, GbMiniAppPageSpec>{
      'home': GbMiniAppPageSpec(
        id: 'home',
        title: '主机与工作台速控面板',
        subtitle: '实时绑定 GrassBag 运行态上下文',
        body: const <String, dynamic>{
          'type': 'column',
          'spacing': 12,
          'children': [
            {
              'type': 'hero',
              'icon': 'desktop',
              'title': '{{host.name}}',
              'subtitle': '{{host.address}}',
              'badge': '{{host.status}}',
              'tone': '{{host.connected ? "ok" : "warn"}}',
            },
            {
              'type': 'grid',
              'columns': 2,
              'spacing': 10,
              'children': [
                {
                  'type': 'metric',
                  'label': '当前模型',
                  'value': '{{host.model}}',
                  'hint': '协议模式：{{host.bridgeMode}}',
                  'tone': 'accent',
                },
                {
                  'type': 'metric',
                  'label': '会话与审批',
                  'value': '{{host.sessionCount}} 会话',
                  'hint': '{{host.pendingApprovals}} 条待处理审批',
                  'tone': '{{host.pendingApprovals > 0 ? "warn" : "ok"}}',
                },
              ],
            },
            {
              'type': 'card',
              'title': '运行环境详情',
              'children': [
                {
                  'type': 'kv_list',
                  'items': [
                    {'key': '当前工作区', 'value': '{{host.workspace}}'},
                    {'key': '客户端平台', 'value': '{{host.platform}}'},
                    {'key': '连接协议', 'value': '{{host.bridgeMode}}'},
                    {'key': '连接地址', 'value': '{{host.address}}'},
                  ],
                },
              ],
            },
            {
              'type': 'card',
              'title': '一键快捷运维指令',
              'children': [
                {
                  'type': 'row',
                  'spacing': 8,
                  'children': [
                    {
                      'type': 'button',
                      'label': '仓库状态速览',
                      'icon': 'terminal',
                      'variant': 'primary',
                      'flex': 1,
                      'action': {
                        'type': 'dsh_prompt',
                        'value': '请帮我快速检查当前工作区的 git status、最近 5 条提交记录以及是否存在未解决的构建错误。',
                      },
                    },
                    {
                      'type': 'button',
                      'label': '主机连接设置',
                      'icon': 'gear',
                      'variant': 'secondary',
                      'flex': 1,
                      'action': {'type': 'open_host_settings'},
                    },
                  ],
                },
              ],
            },
          ],
        },
      ),
    },
  ),
];
