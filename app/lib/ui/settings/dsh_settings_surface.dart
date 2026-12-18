part of 'dsh_dynamic_sections.dart';

String _effectiveDefaultPermissionId(
  GrassBagAppState state,
  Map<String, DshSettingsNamespace> namespaces,
) {
  final flagged = state.effectivePermissionTiers
      .where((t) => t.isDefault && t.id != 'auto')
      .firstOrNull;
  if (flagged != null) return flagged.id;
  final nsDefault = namespaces['permission']?.value['defaultPreset'];
  if (nsDefault is String && nsDefault.trim().isNotEmpty && nsDefault.trim() != 'auto') {
    return nsDefault.trim();
  }
  return state.activePermissionId == 'auto' ? 'workspace-write' : state.activePermissionId;
}

// Both renderers must pass the same permission check. Never turn a remote
// preset identifier, role or namespace into an executable native command.
Future<void> _selectPermission(
    BuildContext context, WidgetRef ref, PermissionTier option) async {
  final state = ref.read(appProvider);
  if (option.id == 'auto' || !state.effectivePermissionTiers.contains(option)) return;
  final namespaces = {for (final n in state.effectiveDshNamespaces) n.ns: n};
  final currentDefault = _effectiveDefaultPermissionId(state, namespaces);
  if (option.risky && currentDefault != option.id) {
    final ok = await showGrassBagConfirmDialog(
      context,
      title: '将新对话默认权限设为「${option.name}」？',
      message: '该模式可能跳过敏感命令或文件写入的手动审批，请确认你信任后续新建对话与工作区操作。',
      confirmLabel: '确认开启',
      isDestructive: true,
    );
    if (!ok || !context.mounted) return;
  }
  if (!ref.read(appProvider).effectivePermissionTiers.contains(option)) return;
  await ref.read(appProvider.notifier).setDefaultPermission(option.id);
}

void _selectPreset(BuildContext context, WidgetRef ref, PresetOption preset) {
  if (preset.isBroken || preset.pendingRestart) {
    showPresetDetailSheet(context, ref, preset);
  } else {
    unawaited(ref.read(appProvider.notifier).setDefaultPreset(preset.id));
  }
}

String _presetTitle(PresetOption preset, GrassBagAppState state) =>
    '${preset.name}'
    '${preset.isDefault ? ' · 默认' : ''}'
    '${!preset.isDefault && state.activePresetId == preset.id ? ' · 当前对话' : ''}'
    '${preset.bundled ? ' · 内置' : (preset.isLocal ? ' · 本地' : '')}'
    '${preset.isBroken ? ' · 异常' : (preset.pendingRestart ? ' · 待重启' : '')}';

/// Own the viewport above the compatibility scroll view. The same code serves
/// phone push routes and split-view details; no platform view in a list tile.
class DshSettingsViewport extends ConsumerWidget {
  const DshSettingsViewport({
    super.key,
    required this.sectionId,
    required this.padding,
    required this.child,
    required this.keyboardDismissBehavior,
    this.physics,
    this.phoneBar,
  });

  // Only the two fully native detail forms own their navigation bar. Split
  // panes, sheets and unsupported sections retain the caller's chrome.
  static bool supportsSection(String id) =>
      id == 'general' || id == 'agent-runtime';

  final ({String title, double top, Widget fallback})? phoneBar;
  final String sectionId;
  final EdgeInsets padding;
  final ScrollViewKeyboardDismissBehavior keyboardDismissBehavior;
  final ScrollPhysics? physics;
  final Widget child;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final bar = phoneBar;
    Widget compatibility(BuildContext context) {
      final body = SingleChildScrollView(
          keyboardDismissBehavior: keyboardDismissBehavior,
          physics: physics,
          padding: padding,
          child: child);
      if (bar == null) return body;
      return Stack(children: [
        Positioned.fill(child: body),
        Positioned(top: 0, left: 0, right: 0, child: bar.fallback),
      ]);
    }

    if (!supportsSection(sectionId) || GbPageScope.of(context) == null) {
      return compatibility(context);
    }

    ref.watch(appProvider.select((s) => (
          s.activeHostId,
          s.hosts,
          s.connectionPhase,
          s.dshSettingsSections,
          s.dshNamespaces,
          s.permissionTiers,
          s.activePermissionId,
          s.presets,
          s.activePresetId,
          s.autoFoldSteps,
          s.enterToSend,
          s.codeBlockWrap,
          s.busyEnterMode,
        )));
    final state = ref.read(appProvider);
    final ctrl = ref.read(appProvider.notifier);
    final namespaces = {for (final n in state.effectiveDshNamespaces) n.ns: n};
    final entries = <GbElementNode>[];
    GbElementNode group(String id, String title, List<GbElementNode> children,
            {String? footer}) =>
        GbElementNode(
            id: GbNodeId('g:$id'),
            kind: GbElement.section,
            props: {'header': title, if (footer != null) 'footer': footer},
            children: children);
    GbElementNode item(String id, String title, String subtitle, String icon,
            VoidCallback callback,
            {bool selected = false, bool warn = false}) =>
        GbElementNode(id: GbNodeId(id), kind: GbElement.item, props: {
          'title': title,
          'subtitle': subtitle,
          'icon': icon,
          if (selected) 'selected': true,
          if (warn) 'warn': true
        }, handlers: {
          GbInput.press: (_) => callback()
        });
    GbElementNode toggle(String id, String title, String subtitle, bool value,
            ValueChanged<bool>? changed) =>
        GbElementNode(id: GbNodeId(id), kind: GbElement.toggle, props: {
          'title': title,
          'subtitle': subtitle,
          'value': value,
          if (changed == null) 'disabled': true
        }, handlers: {
          if (changed != null) GbInput.change: (v) => changed(v as bool)
        });
    GbElementNode namespace(DshSettingsNamespace n) => item(
        'ns:${n.ns}',
        n.title,
        n.subtitle,
        'slider.horizontal.3',
        () => showDshNamespaceEditorSheet(context, ref, n));
    GbElementNode retry(String title, String hint) => item(
        'retry',
        title,
        hint,
        'arrow.clockwise',
        () => unawaited(ctrl.probeAndRefreshHost(state.activeHostId)),
        warn: true);

    if (sectionId == 'agent-runtime') {
      final manifest = state.dshSettingsSections
          .where((n) => n.id == 'agent-runtime')
          .firstOrNull;
      final ids = manifest?.namespaces.isNotEmpty == true
          ? manifest!.namespaces
          : const [
              'subagent',
              'subagent-model-selection-settings',
              'agent-loop',
              'bash-sandbox'
            ];
      final rows = [
        for (final id in ids)
          if (namespaces.containsKey(id)) namespace(namespaces[id]!)
      ];
      if (rows.isNotEmpty) {
        entries.add(group('agents', '子智能体、并发循环与 Shell 沙箱', rows,
            footer: '点按任意模块可编辑授权模型白名单、命令超时与输出上限等参数。'));
      } else if (state.isDshConnected) {
        entries.add(GbElementNode(
            id: const GbNodeId('no-agents'),
            kind: GbElement.hero,
            props: const {
              'title': '暂无可配置的智能体与终端参数',
              'subtitle': '当前 DSH 实例未暴露子智能体或沙箱配置命名空间。'
            }));
      } else {
        entries.add(retry('尚未连接到 DSH 核心 · 重试连接', '连接后自动读取子智能体、并发循环与沙箱参数。'));
      }
    } else {
      if (!state.isDshConnected) {
        entries.add(retry('未连接到 ${state.activeHost.name} 的 DSH 核心 · 重试',
            '所有权限、角色预设与引擎参数均由 DSH 统一读取与保存，连接后自动同步。'));
      }
      final log = namespaces['session-log-deepseek'];
      final registry = namespaces['agent-preset-registry'];
      final conversation = [
        for (final id in const [
          'ui-chat',
          'ui-conversation',
          'ui-theme',
          'locale',
          'ui-settings-account'
        ])
          if (namespaces.containsKey(id)) namespace(namespaces[id]!),
      ];
      final defaultPermId = _effectiveDefaultPermissionId(state, namespaces);
      entries.addAll([
        group('permissions', '默认操作权限（新建对话生效）', [
          for (final option in state.effectivePermissionTiers.where((o) => o.id != 'auto'))
            item(
                'permission:${option.id}',
                option.name,
                option.desc,
                option.risky
                    ? 'exclamationmark.shield.fill'
                    : 'checkmark.shield.fill',
                () => unawaited(_selectPermission(context, ref, option)),
                selected: defaultPermId == option.id,
                warn: option.risky)
        ]),
        group('presets', '默认角色与 Agent 预设 (${state.presets.length})', [
          for (final p in state.presets)
            item(
                'preset:${p.id}',
                _presetTitle(p, state),
                p.isBroken
                    ? '异常：${p.broken}'
                    : p.desc.isEmpty
                        ? 'ID: ${p.id}'
                        : p.desc,
                p.isBroken ? 'exclamationmark.triangle' : 'sparkles',
                () => _selectPreset(context, ref, p),
                selected: p.isDefault,
                warn: p.isBroken),
          item(
              'manage',
              '本地预设导入与管理',
              '导入 .zip / .yml / .md 预设包、编辑人设、导出与删除',
              'tray.and.arrow.down',
              () => Navigator.of(context).push(GrassBagPageRoute<void>(
                  builder: (_) => const PresetsManagerPage()))),
          if (registry != null)
            item(
                'registry',
                '高级：编辑 agent-preset-registry',
                '直接查看或修改底层 DSH 预设注册表配置',
                'slider.horizontal.3',
                () => showDshNamespaceEditorSheet(context, ref, registry)),
        ]),
        if (conversation.isNotEmpty)
          group('conversation', '对话展示与交互行为（实时同步至 DSH）', conversation),
        group('input', '输入与对话交互', [
          toggle(
              'enter',
              '回车发送消息',
              state.enterToSend
                  ? '按回车直接发送（Shift+Enter 换行；手机键盘回车键变为「发送」）'
                  : '按回车换行，适合编辑多行内容（Ctrl/⌘+Enter 快捷发送）',
              state.enterToSend,
              (v) => ctrl.setEnterToSend(v, persistImmediately: true)),
          GbElementNode(
              id: const GbNodeId('busy'),
              kind: GbElement.picker,
              props: {
                'title': '生成中发送方式',
                'options': const ['排队', '插话'],
                'subtitle': state.busyEnterMode == 'steer'
                    ? '插话引导：在当前步骤间隙立即注入新指令'
                    : '本轮后排队：等待当前回复结束后自动发送',
                'value': state.busyEnterMode == 'steer' ? 1 : 0,
                'pickerStyle': 'segmented'
              },
              handlers: {
                GbInput.change: (i) =>
                    unawaited(ctrl.setBusyEnterMode(i == 1 ? 'steer' : 'queue'))
              }),
          toggle(
              'wrap',
              '代码块默认自动换行',
              '窄屏阅读长命令或代码时免横向拖动，仍可单块切换',
              state.codeBlockWrap,
              (v) => ctrl.setCodeBlockWrap(v, persistImmediately: true)),
          toggle('fold', '回复完成后自动折叠思考过程', '保持对话流清爽，随时可点开查看详细步骤',
              state.autoFoldSteps, (v) => ctrl.setEngineFlags(autoFold: v)),
          if (log != null)
            toggle(
                'log',
                '使用官方 API 时上传 Session Log',
                '帮助改进 DeepSeek 模型与产品体验',
                log.value['enabled'] == true,
                log.writable && state.isDshConnected
                    ? (v) => ctrl.patchDshNamespace(
                        'session-log-deepseek', {'enabled': v})
                    : null),
        ]),
      ]);
    }
    try {
      return GbSurfaceHost(
          owner: context,
          key: ValueKey(state.activeHostId),
          padding: padding,
          tree: GbSurfaceTree(GbElementNode(
              id: GbNodeId('detail:$sectionId'),
              kind: GbElement.page,
              props: {
                if (bar != null) ...{
                  'nativeBack': true,
                  'barTitle': bar.title,
                  'barTop': bar.top,
                }
              },
              handlers: {
                if (bar != null)
                  GbInput.press: (_) => Navigator.of(context).maybePop()
              },
              children: entries)),
          fallback: compatibility);
    } on FormatException {
      return compatibility(context);
    }
  }
}
