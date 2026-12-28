import 'dart:async';

import 'package:flutter/cupertino.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../state/app_state.dart';
import '../../ui_adapter/surface_host.dart';
import '../../ui_adapter/surface_tree.dart';
import '../../theme/grassbag_glass.dart';
import '../../theme/grassbag_theme.dart';
import '../common/grassbag_sheets.dart';
import '../features/plugin_detail_page.dart';
import '../features/plugins_center_page.dart';
import '../features/presets_manager_page.dart';
import '../sdui/schemastery_form.dart';
import 'dsh_settings_sheets.dart';

part 'dsh_settings_surface.dart';

class _DshOfflineBannerCard extends StatelessWidget {
  const _DshOfflineBannerCard({
    required this.hostName,
    required this.kernelName,
    required this.tier,
    required this.onRetry,
  });

  final String hostName;
  final String kernelName;
  final GrassBagGlassTier tier;
  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    return GrassBagCard(
      padding: const EdgeInsets.all(14),
      child: Row(
        children: [
          GrassBagSquircleIcon(
            icon: CupertinoIcons.wifi_exclamationmark,
            color: t.warn,
            size: 34,
            iconSize: 16,
          ),
          const SizedBox(width: 11),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '未连接到 $hostName 的 $kernelName 核心',
                  style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600, color: t.text),
                ),
                const SizedBox(height: 2),
                Text(
                  '所有权限、角色预设与引擎参数均由 $kernelName 统一读取与保存，连接后自动同步。',
                  style: TextStyle(fontSize: 11.5, height: 1.35, color: t.text3),
                ),
              ],
            ),
          ),
          const SizedBox(width: 8),
          GrassBagSecondaryGlassButton(
            label: '重试',
            height: 30,
            padding: const EdgeInsets.symmetric(horizontal: 11),
            tier: tier,
            insideGlass: true,
            accentForeground: true,
            onTap: onRetry,
          ),
        ],
      ),
    );
  }
}

/// Opens the Apple Liquid Glass sheet for selecting the default host used when
/// launching GrassBag into the home screen.
Future<void> showHomeDefaultHostPickerSheet(
  BuildContext context,
  WidgetRef ref,
) {
  return showGrassBagSheet<void>(
    context,
    title: '选择主页默认主机',
    subtitle: '下次启动应用时生效，不影响当前对话',
    icon: CupertinoIcons.house_fill,
    bodyBuilder: (sheetCtx) => HomeDefaultHostPickerSheetBody(
      onSelected: () {
        if (sheetCtx.mounted) {
          Navigator.of(sheetCtx).pop();
        }
      },
    ),
  );
}

/// Reusable Liquid Glass body for the home default host picker sheet.
class HomeDefaultHostPickerSheetBody extends ConsumerWidget {
  const HomeDefaultHostPickerSheetBody({
    super.key,
    this.onSelected,
  });

  final VoidCallback? onSelected;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    ref.watch(
      appProvider.select(
        (s) => (
          hosts: s.hosts,
          activeHostId: s.activeHostId,
          homeDefaultHostMode: s.homeDefaultHostMode,
          homeDefaultHostId: s.homeDefaultHostId,
          glassTier: s.glassTier,
        ),
      ),
    );
    final state = ref.read(appProvider);
    final ctrl = ref.read(appProvider.notifier);
    final t = GrassBagTokens.of(context);
    final local = state.localHost;
    final remotes = state.hosts.where((h) => !h.isLocal).toList(growable: false);
    final isMobilePlatform = !kIsWeb &&
        (defaultTargetPlatform == TargetPlatform.android ||
            defaultTargetPlatform == TargetPlatform.iOS);
    final isLastUsed = state.homeDefaultHostMode == HomeDefaultHostMode.lastUsed;
    final isLocalSelected = state.homeDefaultHostMode == HomeDefaultHostMode.local;

    Widget buildCurrentBadge() => Container(
          padding: const EdgeInsets.symmetric(horizontal: 6.5, vertical: 2),
          decoration: ShapeDecoration(
            color: t.fill1,
            shape: const StadiumBorder(),
          ),
          child: Text(
            '当前',
            style: TextStyle(
              fontSize: 10.5,
              fontWeight: FontWeight.w600,
              color: t.text2,
            ),
          ),
        );

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        GrassBagSheetSection(
          dividerIndent: 59,
          children: [
            GrassBagListTile(
              key: const ValueKey('home-default-host-opt-lastUsed'),
              leading: GrassBagSquircleIcon(
                icon: CupertinoIcons.clock_fill,
                color: t.primary,
                size: 32,
                iconSize: 15,
                filled: isLastUsed,
              ),
              title: Text(
                '记住上次使用的主机',
                style: TextStyle(fontWeight: FontWeight.w600, color: t.text),
              ),
              subtitle: const Text('启动时自动回到上次退出时所在的主机（默认）'),
              trailing: isLastUsed
                  ? Icon(
                      CupertinoIcons.checkmark_circle_fill,
                      size: 19,
                      color: t.primary,
                    )
                  : null,
              onTap: () {
                ctrl.setHomeDefaultHost(
                  HomeDefaultHostMode.lastUsed,
                  persistImmediately: true,
                );
                ctrl.showToast('启动时将记住上次使用的主机', tone: ToastTone.info);
                onSelected?.call();
              },
            ),
            GrassBagListTile(
              key: const ValueKey('home-default-host-opt-local'),
              leading: GrassBagSquircleIcon(
                icon: isMobilePlatform
                    ? CupertinoIcons.device_phone_portrait
                    : CupertinoIcons.desktopcomputer,
                color: t.primary,
                size: 32,
                iconSize: 15,
                filled: isLocalSelected,
              ),
              title: Row(
                children: [
                  Flexible(
                    child: Text(
                      local.name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontWeight: FontWeight.w600, color: t.text),
                    ),
                  ),
                  if (state.activeHostId == local.id) ...[
                    const SizedBox(width: 6),
                    buildCurrentBadge(),
                  ],
                ],
              ),
              subtitle: Text(
                local.address,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
              trailing: isLocalSelected
                  ? Icon(
                      CupertinoIcons.checkmark_circle_fill,
                      size: 19,
                      color: t.primary,
                    )
                  : null,
              onTap: () {
                ctrl.setHomeDefaultHost(
                  HomeDefaultHostMode.local,
                  persistImmediately: true,
                );
                ctrl.showToast('已将主页默认主机设为「${local.name}」', tone: ToastTone.ok);
                onSelected?.call();
              },
            ),
            for (final remote in remotes)
              () {
                final isSelected =
                    state.homeDefaultHostMode == HomeDefaultHostMode.specificHost &&
                        state.homeDefaultHostId == remote.id;
                return GrassBagListTile(
                  key: ValueKey('home-default-host-opt-${remote.id}'),
                  leading: GrassBagSquircleIcon(
                    icon: CupertinoIcons.desktopcomputer,
                    color: remote.isConnectedUsable ? t.ok : t.primary,
                    size: 32,
                    iconSize: 15,
                    filled: isSelected,
                  ),
                  title: Row(
                    children: [
                      Flexible(
                        child: Text(
                          remote.name,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(fontWeight: FontWeight.w600, color: t.text),
                        ),
                      ),
                      if (remote.kernelId != kDefaultKernelId) ...[
                        const SizedBox(width: 6),
                        GrassBagKernelBadge(
                          key: ValueKey('home-default-kernel-badge-${remote.id}'),
                          label: KernelRegistry.resolve(remote.kernelId)
                              .descriptor
                              .effectiveShortName,
                          compact: true,
                        ),
                      ],
                      if (state.activeHostId == remote.id) ...[
                        const SizedBox(width: 6),
                        buildCurrentBadge(),
                      ],
                    ],
                  ),
                  subtitle: Text(
                    remote.address,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontFamily: 'monospace',
                      fontSize: 11.5,
                      color: t.text3,
                    ),
                  ),
                  trailing: isSelected
                      ? Icon(
                          CupertinoIcons.checkmark_circle_fill,
                          size: 19,
                          color: t.primary,
                        )
                      : null,
                  onTap: () {
                    ctrl.setHomeDefaultHost(
                      HomeDefaultHostMode.specificHost,
                      hostId: remote.id,
                      persistImmediately: true,
                    );
                    ctrl.showToast('已将主页默认主机设为「${remote.name}」', tone: ToastTone.ok);
                    onSelected?.call();
                  },
                );
              }(),
          ],
        ),
        if (remotes.isEmpty)
          Padding(
            padding: const EdgeInsets.fromLTRB(6, 10, 6, 2),
            child: Text(
              '在「本机与远程主机」保存远程主机后，也可在此将其设为启动默认主机。',
              style: TextStyle(fontSize: 12, height: 1.4, color: t.text3),
            ),
          ),
      ],
    );
  }
}

/// App-local persistent grouped section for Home startup host & initial view display.
/// Fully interactive even when offline or no host is currently connected.
class HomeStartupSettingsSection extends ConsumerWidget {
  const HomeStartupSettingsSection({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    ref.watch(
      appProvider.select(
        (s) => (
          hosts: s.hosts,
          homeDefaultHostMode: s.homeDefaultHostMode,
          homeDefaultHostId: s.homeDefaultHostId,
          homeStartupDisplay: s.homeStartupDisplay,
          glassTier: s.glassTier,
        ),
      ),
    );
    final state = ref.read(appProvider);
    final ctrl = ref.read(appProvider.notifier);
    final t = GrassBagTokens.of(context);
    final configuredHost = state.configuredHomeDefaultHost;
    final defaultHostTrailing = switch (state.homeDefaultHostMode) {
      HomeDefaultHostMode.lastUsed => '记住上次',
      HomeDefaultHostMode.local => state.localHost.name,
      HomeDefaultHostMode.specificHost => configuredHost?.name ?? '记住上次',
    };
    final defaultHostSubtitle = switch (state.homeDefaultHostMode) {
      HomeDefaultHostMode.lastUsed => '启动时回到上次主机',
      HomeDefaultHostMode.local => '启动时固定进入本机',
      HomeDefaultHostMode.specificHost => configuredHost != null
          ? '启动时固定进入此主机'
          : '启动时回到上次主机',
    };
    final isNewChat = state.homeStartupDisplay == HomeStartupDisplay.newChat;

    return GrassBagGroupedSection(
      key: const ValueKey('settings-home-startup-section'),
      header: '启动与主页',
      dividerIndent: 57,
      children: [
        GrassBagListTile(
          key: const ValueKey('setting-home-default-host-tile'),
          leading: GrassBagSquircleIcon(
            icon: CupertinoIcons.house_fill,
            color: t.primary,
            size: 30,
            iconSize: 15,
          ),
          title: const Text('主页默认主机'),
          subtitle: Text(
            defaultHostSubtitle,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
          trailing: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 144),
            child: Text(
              defaultHostTrailing,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              textAlign: TextAlign.right,
              style: TextStyle(
                fontSize: 13,
                fontWeight: FontWeight.w500,
                color: t.text2,
              ),
            ),
          ),
          showChevron: true,
          onTap: () => showHomeDefaultHostPickerSheet(context, ref),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(15, 12, 15, 13),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  GrassBagSquircleIcon(
                    icon: isNewChat
                        ? CupertinoIcons.square_pencil
                        : CupertinoIcons.chat_bubble_text_fill,
                    color: t.isDark ? const Color(0xFF7FA3F2) : const Color(0xFF425EA8),
                    size: 30,
                    iconSize: 14.5,
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          '启动默认显示',
                          style: TextStyle(
                            fontSize: 14.5,
                            fontWeight: FontWeight.w500,
                            color: t.text,
                          ),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          isNewChat
                              ? '启动进入主页时直接展示新会话欢迎页'
                              : '启动进入主页时自动恢复上次打开的聊天',
                          style: TextStyle(
                            fontSize: 12,
                            height: 1.35,
                            color: t.text3,
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 10),
              GrassBagSegmentedControl(
                key: const ValueKey('setting-home-startup-display-seg'),
                labels: const ['上次的聊天', '新会话'],
                selectedIndex: isNewChat ? 1 : 0,
                tier: state.glassTier,
                height: 36,
                onSelected: (idx) {
                  ctrl.setHomeStartupDisplay(
                    idx == 1 ? HomeStartupDisplay.newChat : HomeStartupDisplay.lastChat,
                    persistImmediately: true,
                  );
                },
              ),
            ],
          ),
        ),
      ],
    );
  }
}

/// General & Conversation Settings Page (`general` manifest section, driven by
/// [KernelSettingsPort] semantic domains).
class DshGeneralSettingsView extends ConsumerWidget {
  const DshGeneralSettingsView({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    ref.watch(
      appProvider.select(
        (s) => (
          connectionPhase: s.connectionPhase,
          activeHostId: s.activeHostId,
          dshNamespaces: s.dshNamespaces,
          dshDynamicOptions: s.dshDynamicOptions,
          permissionTiers: s.permissionTiers,
          activePermissionId: s.activePermissionId,
          presets: s.presets,
          activePresetId: s.activePresetId,
          autoFoldSteps: s.autoFoldSteps,
          enterToSend: s.enterToSend,
          codeBlockWrap: s.codeBlockWrap,
          busyEnterMode: s.busyEnterMode,
          glassTier: s.glassTier,
          kernel: s.kernel,
        ),
      ),
    );
    final state = ref.read(appProvider);
    final ctrl = ref.read(appProvider.notifier);
    final t = GrassBagTokens.of(context);
    final kernelDesc = state.kernel.descriptor;
    final kernelName = kernelDesc.effectiveShortName;
    final settingsPort = state.kernel.settingsPort;
    final normalizer = state.kernel.schemaNormalizer;
    final nsMap = {for (final n in state.effectiveDshNamespaces) n.ns: n};
    final sessionLogNsKey =
        settingsPort.namespaceFor(SettingsDomain.sessionTelemetry);
    final sessionLogNs = nsMap[sessionLogNsKey];
    final presetRegistryNs =
        nsMap[settingsPort.namespaceFor(SettingsDomain.presetRegistry)];
    final sessionLogEnabled =
        settingsPort.readSessionTelemetryEnabled(sessionLogNs?.value);
    final permTiers = state.effectivePermissionTiers.where((o) => o.id != 'auto').toList(growable: false);
    final defaultPermId = _effectiveDefaultPermissionId(state, nsMap);

    final convNamespaces = [
      for (final id in settingsPort.conversationSectionNamespaces)
        if (nsMap.containsKey(id)) nsMap[id]!,
    ];

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (!state.isDshConnected) ...[
          _DshOfflineBannerCard(
            hostName: state.activeHost.name,
            kernelName: kernelName,
            tier: state.glassTier,
            onRetry: () => ctrl.probeAndRefreshHost(state.activeHostId),
          ),
          const SizedBox(height: 16),
        ],
        // 0. App-local Startup & Home preferences (always available offline)
        const HomeStartupSettingsSection(),
        const SizedBox(height: 16),
        // 1. Default Permissions (Direct inline selector)
        GrassBagGroupedSection(
          header: '默认操作权限',
          dividerIndent: 60,
          children: [
            for (final tierOpt in permTiers)
              GrassBagListTile(
                leading: GrassBagSquircleIcon(
                  icon: switch (tierOpt.id.toLowerCase()) {
                    'readonly' || 'read-only' || 'plan' => CupertinoIcons.lock_shield_fill,
                    'workspace' || 'workspace-write' || 'edit' => CupertinoIcons.shield_lefthalf_fill,
                    _ => tierOpt.risky
                        ? CupertinoIcons.exclamationmark_shield_fill
                        : CupertinoIcons.checkmark_shield_fill,
                  },
                  color: tierOpt.risky ? t.warn : t.primary,
                  size: 32,
                  iconSize: 15,
                  filled: defaultPermId == tierOpt.id,
                ),
                title: Text(tierOpt.name, style: TextStyle(fontWeight: FontWeight.w600, color: t.text)),
                subtitle: Text(tierOpt.desc),
                trailing: defaultPermId == tierOpt.id
                    ? Icon(
                        CupertinoIcons.checkmark_circle_fill,
                        size: 19,
                        color: tierOpt.risky ? t.warn : t.primary,
                      )
                    : null,
                onTap: () => _selectPermission(context, ref, tierOpt),
              ),
          ],
        ),
        const SizedBox(height: 16),

        // 2. Default Agent Presets (Direct inline selector + Local Preset Import & Manager)
        GrassBagGroupedSection(
          header: '默认角色与 Agent 预设 (${state.presets.length})',
          dividerIndent: 60,
          children: [
            for (final preset in state.presets)
              GrassBagListTile(
                leading: GrassBagSquircleIcon(
                  icon: preset.isBroken
                      ? CupertinoIcons.exclamationmark_triangle_fill
                      : (preset.isLocal ? CupertinoIcons.sparkles : CupertinoIcons.compass_fill),
                  color: preset.isBroken
                      ? t.err
                      : (preset.isLocal
                          ? t.primary
                          : (t.isDark ? const Color(0xFFA993DE) : const Color(0xFF6B5B8E))),
                  size: 32,
                  iconSize: 15,
                  filled: preset.isDefault,
                ),
                title: Text(
                  _presetTitle(preset, state),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontWeight: FontWeight.w600, color: t.text),
                ),
                subtitle: Text(
                  preset.isBroken
                      ? '异常：${preset.broken}'
                      : (preset.desc.isNotEmpty ? preset.desc : 'ID: ${preset.id}'),
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: preset.isBroken ? TextStyle(color: t.err) : null,
                ),
                trailing: preset.isBroken || preset.pendingRestart
                    ? Icon(CupertinoIcons.chevron_right, size: 15, color: preset.isBroken ? t.err : t.text3)
                    : (preset.isDefault
                        ? Icon(CupertinoIcons.checkmark_circle_fill, size: 19, color: t.primary)
                        : null),
                onTap: () => _selectPreset(context, ref, preset),
              ),
            GrassBagListTile(
              leading: GrassBagSquircleIcon(
                icon: CupertinoIcons.tray_arrow_down_fill,
                color: t.primary,
                size: 32,
                iconSize: 15,
              ),
              title: Text('本地预设管理', style: TextStyle(color: t.primary, fontWeight: FontWeight.w600)),
              subtitle: const Text('导入、编辑与导出预设包'),
              showChevron: true,
              onTap: () => Navigator.of(context).push(
                GrassBagPageRoute<void>(builder: (_) => const PresetsManagerPage()),
              ),
            ),
            if (presetRegistryNs != null)
              GrassBagListTile(
                leading: GrassBagSquircleIcon(
                  icon: CupertinoIcons.slider_horizontal_3,
                  color: t.text2,
                  size: 32,
                  iconSize: 15,
                ),
                title: Text('预设注册表配置', style: TextStyle(fontWeight: FontWeight.w500, color: t.text)),
                showChevron: true,
                onTap: () => showDshNamespaceEditorSheet(context, ref, presetRegistryNs),
              ),
          ],
        ),
        const SizedBox(height: 16),

        // 3. Conversation & Display Controls (Directly synced to DSH namespaces!)
        if (convNamespaces.isNotEmpty) ...[
          GrassBagGroupedSection(
            header: '对话展示与交互',
            dividerIndent: 56,
            children: [
              for (final ns in convNamespaces)
                GrassBagListTile(
                  leading: GrassBagSquircleIcon(
                    icon: _iconForNs(ns.ns, settingsPort),
                    color: t.primary,
                    size: 30,
                    iconSize: 14,
                  ),
                  title: Text(ns.title, style: TextStyle(fontWeight: FontWeight.w500, color: t.text)),
                  subtitle: Text(_summarizeNamespaceValue(ns, normalizer)),
                  showChevron: true,
                  onTap: () => showDshNamespaceEditorSheet(context, ref, ns),
                ),
            ],
          ),
          const SizedBox(height: 16),
        ],

        // 4. Direct Input & Chat Interaction Controls
        GrassBagGroupedSection(
          header: '输入与对话交互',
          children: [
            GrassBagListTile(
              leading: GrassBagSquircleIcon(
                icon: CupertinoIcons.return_icon,
                color: t.primary,
                size: 30,
                iconSize: 15,
              ),
              title: const Text('回车发送消息'),
              subtitle: Text(
                state.enterToSend
                    ? '按回车发送，Shift+Enter 换行'
                    : '按回车换行，Ctrl/⌘+Enter 发送',
              ),
              trailing: GrassBagGlassSwitch(
                key: const ValueKey('setting-enter-to-send-switch'),
                value: state.enterToSend,
                tier: state.glassTier,
                onChanged: (v) {
                  ctrl.setEnterToSend(v, persistImmediately: true);
                },
              ),
            ),
            GrassBagListTile(
              leading: GrassBagSquircleIcon(
                icon: state.busyEnterMode == 'steer'
                    ? CupertinoIcons.arrow_turn_down_right
                    : CupertinoIcons.text_append,
                color: t.primary,
                size: 30,
                iconSize: 14.5,
              ),
              title: const Text('生成中发送方式'),
              subtitle: Text(
                state.busyEnterMode == 'steer'
                    ? '在步骤间隙立即插入指令'
                    : '本轮结束后自动发送',
              ),
              trailing: SizedBox(
                width: 108,
                child: GrassBagSegmentedControl(
                  key: const ValueKey('setting-busy-enter-mode-seg'),
                  labels: const ['排队', '插话'],
                  selectedIndex: state.busyEnterMode == 'steer' ? 1 : 0,
                  tier: state.glassTier,
                  height: 34,
                  onSelected: (idx) {
                    unawaited(ctrl.setBusyEnterMode(idx == 1 ? 'steer' : 'queue'));
                  },
                ),
              ),
            ),
            GrassBagListTile(
              leading: GrassBagSquircleIcon(
                icon: CupertinoIcons.text_alignleft,
                color: t.dusk,
                size: 30,
                iconSize: 14.5,
              ),
              title: const Text('代码块默认自动换行'),
              trailing: GrassBagGlassSwitch(
                key: const ValueKey('setting-code-block-wrap-switch'),
                value: state.codeBlockWrap,
                tier: state.glassTier,
                onChanged: (v) {
                  ctrl.setCodeBlockWrap(v, persistImmediately: true);
                },
              ),
            ),
            GrassBagListTile(
              leading: GrassBagSquircleIcon(
                icon: CupertinoIcons.rectangle_compress_vertical,
                color: t.text2,
                size: 30,
                iconSize: 14.5,
              ),
              title: const Text('回复后自动折叠思考过程'),
              trailing: GrassBagGlassSwitch(
                value: state.autoFoldSteps,
                tier: state.glassTier,
                onChanged: (v) => ctrl.setEngineFlags(autoFold: v),
              ),
            ),
            if (sessionLogNs != null)
              GrassBagListTile(
                leading: GrassBagSquircleIcon(
                  icon: CupertinoIcons.doc_text_fill,
                  color: t.ok,
                  size: 30,
                  iconSize: 14.5,
                ),
                title: const Text('使用官方 API 时上传 Session Log'),
                subtitle: Text('帮助改进 ${kernelDesc.effectiveAccountDisplayName} 模型与产品体验'),
                trailing: GrassBagGlassSwitch(
                  value: sessionLogEnabled,
                  tier: state.glassTier,
                  activeColor: t.ok,
                  onChanged: sessionLogNs.writable && state.isDshConnected
                      ? (v) => ctrl.patchDshNamespace(
                            sessionLogNsKey,
                            settingsPort.buildSessionTelemetryTogglePatch(v),
                          )
                      : null,
                ),
              ),
          ],
        ),
      ],
    );
  }
}

/// DSH Web Search & Fetch Settings Page (`web-search` manifest section).
/// Directly renders `web` (live provider selection from `web/listProviders`) plus
/// all `web-*` plugin settings inline!
class DshWebSearchSettingsView extends ConsumerStatefulWidget {
  const DshWebSearchSettingsView({super.key, this.namespaces = const []});
  final List<String> namespaces;

  @override
  ConsumerState<DshWebSearchSettingsView> createState() => _DshWebSearchSettingsViewState();
}

class _DshWebSearchSettingsViewState extends ConsumerState<DshWebSearchSettingsView> {
  bool _formDirty = false;

  Future<void> _confirmDiscardAndPop() async {
    final ok = await showGrassBagConfirmDialog(
      context,
      title: '放弃未保存的联网搜索配置？',
      message: '你修改的搜索或抓取引擎设置尚未保存，返回将会丢失修改。',
      confirmLabel: '放弃修改',
      isDestructive: true,
    );
    if (!ok || !mounted) return;
    setState(() => _formDirty = false);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && Navigator.of(context).canPop()) {
        Navigator.of(context).pop();
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    ref.watch(
      appProvider.select(
        (s) => (
          connectionPhase: s.connectionPhase,
          activeHostId: s.activeHostId,
          dshNamespaces: s.dshNamespaces,
          dshDynamicOptions: s.dshDynamicOptions,
          glassTier: s.glassTier,
          kernel: s.kernel,
        ),
      ),
    );
    final state = ref.read(appProvider);
    final ctrl = ref.read(appProvider.notifier);
    final t = GrassBagTokens.of(context);
    final kernelName = state.kernel.descriptor.effectiveShortName;
    final settingsPort = state.kernel.settingsPort;
    final normalizer = state.kernel.schemaNormalizer;
    final nsMap = {for (final n in state.effectiveDshNamespaces) n.ns: n};
    final webNsKey = settingsPort.namespaceFor(SettingsDomain.webSearch);
    final webNs = nsMap[webNsKey];

    final extraWebNs = <DshSettingsNamespace>[
      for (final id in widget.namespaces)
        if (id != webNsKey && nsMap.containsKey(id)) nsMap[id]!,
    ];
    if (extraWebNs.isEmpty) {
      for (final ns in state.effectiveDshNamespaces) {
        if (settingsPort.isWebExtensionNamespace(ns.ns) &&
            !extraWebNs.any((e) => e.ns == ns.ns)) {
          extraWebNs.add(ns);
        }
      }
    }

    if (webNs == null && extraWebNs.isEmpty) {
      return GrassBagEmptyStateCard(
        icon: CupertinoIcons.globe,
        title: state.isDshConnected ? '当前主机未加载联网搜索模块' : '尚未连接到 $kernelName 核心',
        subtitle: state.isDshConnected
            ? '前往插件中心启用联网搜索插件后即可在此配置搜索引擎。'
            : '所有联网搜索与抓取配置均直接读取自运行中的 $kernelName 主机。',
        actionLabel: state.isDshConnected ? '打开插件中心' : '重试连接',
        actionIcon: state.isDshConnected
            ? CupertinoIcons.square_stack_3d_up
            : CupertinoIcons.refresh,
        onAction: state.isDshConnected
            ? () => Navigator.of(context).push(
                  GrassBagPageRoute<void>(builder: (_) => const PluginsCenterPage()),
                )
            : () => ctrl.probeAndRefreshHost(state.activeHostId),
        tier: state.glassTier,
      );
    }

    return PopScope(
      canPop: !_formDirty,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop && _formDirty) {
          unawaited(_confirmDiscardAndPop());
        }
      },
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (webNs != null) ...[
            SchemasteryForm(
              key: ValueKey('${state.activeHostId}:${webNs.ns}'),
              kernel: state.kernel,
              namespaceId: webNs.ns,
              secretPaths: webNs.secrets,
              schema: webNs.schema,
              initialValues: webNs.value,
              tier: state.glassTier,
              readOnly: !webNs.writable || !state.isDshConnected,
              readOnlyMessage: !state.isDshConnected
                  ? '当前主机未连接，恢复连接后即可修改保存。'
                  : null,
              dynamicOptions: buildDynamicSchemaOptions(state),
              submitLabel: '保存默认搜索与抓取引擎',
              showJsonToggle: false,
              insideGlass: false,
              onDirtyChanged: (dirty) {
                if (_formDirty != dirty && mounted) {
                  setState(() => _formDirty = dirty);
                }
              },
              onSubmit: (vals) async {
                final ops = [
                  for (final op in normalizer.computeMutationOps(
                    webNs.value,
                    vals,
                    secretPaths: webNs.secrets.toSet(),
                  ))
                    op.toWireMap(),
                ];
                if (ops.isEmpty) {
                  ctrl.showToast('配置未发生变化', tone: ToastTone.info);
                  return null;
                }
                return ctrl.mutateDshNamespace(webNs.ns, ops);
              },
            ),
            const SizedBox(height: 18),
          ],
          if (extraWebNs.isNotEmpty)
            GrassBagGroupedSection(
              header: '搜索引擎详细参数与计费',
              dividerIndent: 56,
              children: [
                for (final ns in extraWebNs)
                  GrassBagListTile(
                    leading: GrassBagSquircleIcon(
                      icon: CupertinoIcons.search,
                      color: t.isDark ? const Color(0xFF56C2B2) : const Color(0xFF2D746D),
                      size: 32,
                      iconSize: 15,
                    ),
                    title: Text(ns.title, style: TextStyle(fontWeight: FontWeight.w600, color: t.text)),
                    subtitle: Text(_summarizeNamespaceValue(ns, normalizer)),
                    showChevron: true,
                    onTap: () => showDshNamespaceEditorSheet(context, ref, ns),
                  ),
              ],
            ),
        ],
      ),
    );
  }
}

/// DSH Agent Runtime & Shell Settings Page (`agent-runtime` manifest section):
/// Subagents, Subagent Model Selection, Agent Loop, and Shell Sandbox.
class DshAgentRuntimeSettingsView extends ConsumerWidget {
  const DshAgentRuntimeSettingsView({super.key, this.namespaces = const []});
  final List<String> namespaces;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    ref.watch(
      appProvider.select(
        (s) => (
          connectionPhase: s.connectionPhase,
          activeHostId: s.activeHostId,
          dshNamespaces: s.dshNamespaces,
          dshDynamicOptions: s.dshDynamicOptions,
          glassTier: s.glassTier,
          kernel: s.kernel,
        ),
      ),
    );
    final state = ref.read(appProvider);
    final ctrl = ref.read(appProvider.notifier);
    final t = GrassBagTokens.of(context);
    final kernelName = state.kernel.descriptor.effectiveShortName;
    final settingsPort = state.kernel.settingsPort;
    final normalizer = state.kernel.schemaNormalizer;
    final nsMap = {for (final n in state.effectiveDshNamespaces) n.ns: n};
    final targetIds = namespaces.isNotEmpty
        ? namespaces
        : settingsPort.agentRuntimeSectionNamespaces;
    final items = [for (final id in targetIds) if (nsMap.containsKey(id)) nsMap[id]!];

    if (items.isEmpty) {
      return GrassBagEmptyStateCard(
        icon: CupertinoIcons.person_2_fill,
        title: state.isDshConnected ? '暂无可配置的智能体与终端参数' : '尚未连接到 $kernelName 核心',
        subtitle: state.isDshConnected
            ? '当前 $kernelName 实例未暴露子智能体或沙箱配置命名空间。'
            : '连接运行中的 $kernelName 主机后将自动读取子智能体、并发循环与沙箱参数。',
        actionLabel: state.isDshConnected ? null : '重试连接',
        actionIcon: CupertinoIcons.refresh,
        onAction: state.isDshConnected ? null : () => ctrl.probeAndRefreshHost(state.activeHostId),
        tier: state.glassTier,
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        GrassBagGroupedSection(
          header: '智能体与沙箱',
          dividerIndent: 56,
          children: [
            for (final ns in items)
              GrassBagListTile(
                leading: GrassBagSquircleIcon(
                  icon: _iconForNs(ns.ns, settingsPort),
                  color: t.isDark ? const Color(0xFF4AC885) : t.ok,
                  size: 34,
                  iconSize: 16,
                ),
                title: Text(ns.title, style: TextStyle(fontWeight: FontWeight.w600, color: t.text)),
                subtitle: Text(_summarizeNamespaceValue(ns, normalizer)),
                showChevron: true,
                onTap: () => showDshNamespaceEditorSheet(context, ref, ns),
              ),
          ],
        ),
      ],
    );
  }
}

/// MCP Servers Management Page (`mcp` manifest section):
/// Live runtime server cards with Probe/Restart + inline recursive MCP editor.
class DshMcpSettingsView extends ConsumerStatefulWidget {
  const DshMcpSettingsView({super.key});

  @override
  ConsumerState<DshMcpSettingsView> createState() => _DshMcpSettingsViewState();
}

class _DshMcpSettingsViewState extends ConsumerState<DshMcpSettingsView> {
  bool _formDirty = false;

  Future<void> _confirmDiscardAndPop() async {
    final ok = await showGrassBagConfirmDialog(
      context,
      title: '放弃未保存的 MCP 服务配置？',
      message: '你修改的 MCP 服务器配置尚未提交保存，返回将会丢失修改。',
      confirmLabel: '放弃修改',
      isDestructive: true,
    );
    if (!ok || !mounted) return;
    setState(() => _formDirty = false);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && Navigator.of(context).canPop()) {
        Navigator.of(context).pop();
      }
    });
  }

  void _showMcpServerDetailSheet(BuildContext context, McpServerItem mcp) {
    showGrassBagSheet<void>(
      context,
      title: mcp.name,
      subtitle: '${mcp.transport} · ${mcp.toolsCount} 个可用工具',
      icon: CupertinoIcons.antenna_radiowaves_left_right,
      bodyBuilder: (ctx) => Consumer(
        builder: (ctx, ref, _) {
          final t = GrassBagTokens.of(ctx);
          final tier = ref.watch(appProvider.select((s) => s.glassTier));
          final live = ref.watch(
            appProvider.select(
              (s) => s.mcpServers.where((e) => e.name == mcp.name).firstOrNull,
            ),
          ) ?? mcp;
          final ctrl = ref.read(appProvider.notifier);
          final statusZh = switch (live.status) {
            'connected' => '运行正常',
            'probing' => '探测中…',
            'error' => '连接异常',
            'stopped' => '已停止',
            _ => live.status,
          };
          return Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              GrassBagSheetSection(
                dividerIndent: 14,
                children: [
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 11),
                    child: Row(
                      children: [
                        Text('连接状态', style: TextStyle(fontSize: 13, color: t.text2)),
                        const Spacer(),
                        Text(
                          '$statusZh${live.lastLatencyMs != null ? ' · ${live.lastLatencyMs}ms' : ''}',
                          style: TextStyle(
                            fontSize: 13,
                            fontWeight: FontWeight.w600,
                            color: live.status == 'connected'
                                ? t.ok
                                : (live.status == 'error' ? t.err : t.warn),
                          ),
                        ),
                      ],
                    ),
                  ),
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 11),
                    child: Row(
                      children: [
                        Text('传输方式', style: TextStyle(fontSize: 13, color: t.text2)),
                        const Spacer(),
                        Text(
                          '${live.transport}（${live.toolsCount} 个工具）',
                          style: TextStyle(fontSize: 13, fontWeight: FontWeight.w500, color: t.text),
                        ),
                      ],
                    ),
                  ),
                  if (live.endpoint.trim().isNotEmpty)
                    Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 11),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            children: [
                              Text('启动命令 / 端点地址', style: TextStyle(fontSize: 12.5, color: t.text2)),
                              const Spacer(),
                              GrassBagSpringTap(
                                pressedScale: 0.93,
                                enablePointerGlow: false,
                                haptic: true,
                                onTap: () {
                                  Clipboard.setData(ClipboardData(text: live.endpoint));
                                  ctrl.showToast('已复制端点信息', tone: ToastTone.ok);
                                },
                                child: Text(
                                  '复制',
                                  style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: t.primary),
                                ),
                              ),
                            ],
                          ),
                          const SizedBox(height: 5),
                          SelectableText(
                            live.endpoint,
                            contextMenuBuilder: buildGrassBagEditableContextMenu,
                            style: TextStyle(fontFamily: 'monospace', fontSize: 12, height: 1.4, color: t.text),
                          ),
                        ],
                      ),
                    ),
                  if (live.error != null && live.error!.trim().isNotEmpty)
                    Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 11),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text('异常诊断详情', style: TextStyle(fontSize: 12.5, color: t.err)),
                          const SizedBox(height: 5),
                          SelectableText(
                            live.error!,
                            contextMenuBuilder: buildGrassBagEditableContextMenu,
                            style: TextStyle(fontFamily: 'monospace', fontSize: 12, height: 1.4, color: t.err),
                          ),
                        ],
                      ),
                    ),
                ],
              ),
              const SizedBox(height: 12),
              Row(
                children: [
                  Expanded(
                    child: GrassBagSecondaryGlassButton(
                      label: live.status == 'probing' ? '探测中…' : '立即探测',
                      icon: CupertinoIcons.antenna_radiowaves_left_right,
                      tier: tier,
                      insideGlass: true,
                      enabled: live.status != 'probing',
                      onTap: live.status == 'probing'
                          ? null
                          : () => unawaited(ctrl.probeMcpServer(live.name)),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: GrassBagPrimaryGlassButton(
                      label: '重启服务',
                      icon: CupertinoIcons.refresh,
                      tier: tier,
                      insideGlass: true,
                      enabled: live.status != 'probing',
                      onTap: live.status == 'probing'
                          ? null
                          : () async {
                              final ok = await showGrassBagConfirmDialog(
                                ctx,
                                title: '重启 MCP 服务「${live.name}」？',
                                message: '重启期间该服务暴露的工具将短暂不可用，完成后自动重连。',
                                confirmLabel: '确认重启',
                              );
                              if (ok) {
                                unawaited(ctrl.restartMcpServer(live.name));
                              }
                            },
                    ),
                  ),
                ],
              ),
            ],
          );
        },
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    ref.watch(
      appProvider.select(
        (s) => (
          connectionPhase: s.connectionPhase,
          activeHostId: s.activeHostId,
          dshNamespaces: s.dshNamespaces,
          mcpServers: s.mcpServers,
          glassTier: s.glassTier,
          kernel: s.kernel,
        ),
      ),
    );
    final state = ref.read(appProvider);
    final ctrl = ref.read(appProvider.notifier);
    final t = GrassBagTokens.of(context);
    final kernelName = state.kernel.descriptor.effectiveShortName;
    final settingsPort = state.kernel.settingsPort;
    final normalizer = state.kernel.schemaNormalizer;
    final mcpNsKey = settingsPort.namespaceFor(SettingsDomain.mcpManager);
    final mcpNs = state.effectiveDshNamespaces.where((n) => n.ns == mcpNsKey).firstOrNull;

    if (!state.isDshConnected && mcpNs == null && state.mcpServers.isEmpty) {
      return GrassBagEmptyStateCard(
        icon: CupertinoIcons.antenna_radiowaves_left_right,
        title: '尚未连接到 $kernelName 核心',
        subtitle: 'MCP 工具服务列表与服务器配置均由连接的 $kernelName 主机统一管理。',
        actionLabel: '重试连接',
        actionIcon: CupertinoIcons.refresh,
        onAction: () => ctrl.probeAndRefreshHost(state.activeHostId),
        tier: state.glassTier,
      );
    }

    return PopScope(
      canPop: !_formDirty,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop && _formDirty) {
          unawaited(_confirmDiscardAndPop());
        }
      },
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (state.mcpServers.isNotEmpty) ...[
            GrassBagGroupedSection(
              header: '运行中的 MCP 服务 (${state.mcpServers.length})',
              dividerIndent: 56,
              children: [
                for (final mcp in state.mcpServers)
                  GrassBagListTile(
                    leading: GrassBagSquircleIcon(
                      icon: CupertinoIcons.antenna_radiowaves_left_right,
                      color: mcp.status == 'connected'
                          ? t.ok
                          : (mcp.status == 'error' ? t.err : t.warn),
                      size: 32,
                      iconSize: 15,
                    ),
                    title: Text(
                      mcp.name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontWeight: FontWeight.w600, color: t.text),
                    ),
                    subtitle: Text(
                      mcp.error != null && mcp.error!.isNotEmpty
                          ? '${mcp.transport} · ${mcp.error}'
                          : '${mcp.transport} · ${mcp.toolsCount} 个工具${mcp.lastLatencyMs != null ? ' · ${mcp.lastLatencyMs}ms' : ''}',
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: mcp.error != null && mcp.error!.isNotEmpty
                          ? TextStyle(color: t.err)
                          : null,
                    ),
                    onTap: () => _showMcpServerDetailSheet(context, mcp),
                    trailing: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        GrassBagSecondaryGlassButton(
                          label: mcp.status == 'probing' ? '…' : '探测',
                          height: 30,
                          padding: const EdgeInsets.symmetric(horizontal: 8),
                          tier: state.glassTier,
                          insideGlass: true,
                          enabled: mcp.status != 'probing',
                          onTap: mcp.status == 'probing' ? null : () => ctrl.probeMcpServer(mcp.name),
                        ),
                        const SizedBox(width: 6),
                        GrassBagSecondaryGlassButton(
                          label: '重启',
                          height: 30,
                          padding: const EdgeInsets.symmetric(horizontal: 8),
                          tier: state.glassTier,
                          insideGlass: true,
                          enabled: mcp.status != 'probing',
                          onTap: mcp.status == 'probing'
                              ? null
                              : () async {
                                  final ok = await showGrassBagConfirmDialog(
                                    context,
                                    title: '重启 MCP 服务「${mcp.name}」？',
                                    message: '重启期间该服务暴露的工具将短暂不可用，完成后自动重连。',
                                    confirmLabel: '确认重启',
                                  );
                                  if (ok) {
                                    unawaited(ctrl.restartMcpServer(mcp.name));
                                  }
                                },
                        ),
                      ],
                    ),
                  ),
              ],
            ),
            const SizedBox(height: 16),
          ],
          if (mcpNs != null)
            SchemasteryForm(
              key: ValueKey('${state.activeHostId}:${mcpNs.ns}'),
              kernel: state.kernel,
              namespaceId: mcpNs.ns,
              secretPaths: mcpNs.secrets,
              schema: mcpNs.schema,
              initialValues: mcpNs.value,
              tier: state.glassTier,
              readOnly: !mcpNs.writable || !state.isDshConnected,
              readOnlyMessage: !state.isDshConnected
                  ? '当前主机未连接，恢复连接后即可修改保存。'
                  : null,
              submitLabel: '保存 MCP 服务器配置',
              insideGlass: false,
              onDirtyChanged: (dirty) {
                if (_formDirty != dirty && mounted) {
                  setState(() => _formDirty = dirty);
                }
              },
              onSubmit: (vals) async {
                final ops = [
                  for (final op in normalizer.computeMutationOps(
                    mcpNs.value,
                    vals,
                    secretPaths: mcpNs.secrets.toSet(),
                  ))
                    op.toWireMap(),
                ];
                if (ops.isEmpty) {
                  ctrl.showToast('配置未发生变化', tone: ToastTone.info);
                  return null;
                }
                final err = await ctrl.mutateDshNamespace(mcpNs.ns, ops);
                if (err == null) {
                  Future<void>.delayed(const Duration(milliseconds: 1500), () {
                    unawaited(ctrl.refreshMcpServersOnly());
                  });
                }
                return err;
              },
            )
          else
            GrassBagEmptyStateCard(
              icon: CupertinoIcons.antenna_radiowaves_left_right,
              title: '当前主机未启用 MCP 管理插件',
              subtitle: settingsPort.formatMcpPluginDisabledHint(),
              actionLabel: '打开插件中心',
              actionIcon: CupertinoIcons.square_stack_3d_up,
              onAction: () => Navigator.of(context).push(
                GrassBagPageRoute<void>(builder: (_) => const PluginsCenterPage()),
              ),
              tier: state.glassTier,
            ),
        ],
      ),
    );
  }
}

/// DSH Plugins & Auto-Discovered Third-Party Plugin Settings View (`plugins` manifest section).
class DshPluginsSettingsView extends ConsumerStatefulWidget {
  const DshPluginsSettingsView({super.key, this.thirdPartyNamespaces = const []});
  final List<String> thirdPartyNamespaces;

  @override
  ConsumerState<DshPluginsSettingsView> createState() => _DshPluginsSettingsViewState();
}

class _DshPluginsSettingsViewState extends ConsumerState<DshPluginsSettingsView> {
  final Set<String> _busyPluginIds = <String>{};

  @override
  Widget build(BuildContext context) {
    ref.watch(
      appProvider.select(
        (s) => (
          dshNamespaces: s.dshNamespaces,
          plugins: s.plugins,
          dynamicCordis: s.dynamicCordis,
          glassTier: s.glassTier,
          isDshConnected: s.isDshConnected,
          activeHostName: s.activeHost.name,
          kernel: s.kernel,
        ),
      ),
    );
    final state = ref.read(appProvider);
    final ctrl = ref.read(appProvider.notifier);
    final t = GrassBagTokens.of(context);
    final kernelName = state.kernel.descriptor.effectiveShortName;
    final nsMap = {for (final n in state.effectiveDshNamespaces) n.ns: n};
    final extraNs = [
      for (final id in widget.thirdPartyNamespaces)
        if (nsMap.containsKey(id)) nsMap[id]!,
    ];

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (!state.isDshConnected) ...[
          _DshOfflineBannerCard(
            hostName: state.activeHost.name,
            kernelName: kernelName,
            tier: state.glassTier,
            onRetry: () => ctrl.probeAndRefreshHost(state.activeHostId),
          ),
          const SizedBox(height: 14),
        ],
        GrassBagPrimaryGlassButton(
          label: '打开插件市场与动态扩展中心',
          icon: CupertinoIcons.sparkles,
          tier: state.glassTier,
          insideGlass: true,
          onTap: () => Navigator.of(context).push(
            GrassBagPageRoute<void>(builder: (_) => const PluginsCenterPage()),
          ),
        ),
        const SizedBox(height: 16),
        if (extraNs.isNotEmpty) ...[
          GrassBagGroupedSection(
            header: '扩展插件配置 (${extraNs.length})',
            dividerIndent: 56,
            children: [
              for (final ns in extraNs)
                GrassBagListTile(
                  leading: GrassBagSquircleIcon(
                    icon: CupertinoIcons.slider_horizontal_3,
                    color: t.primary,
                    size: 32,
                    iconSize: 15,
                  ),
                  title: Text(ns.title, style: TextStyle(fontWeight: FontWeight.w600, color: t.text)),
                  subtitle: Text(_summarizeNamespaceValue(ns, state.kernel.schemaNormalizer)),
                  showChevron: true,
                  onTap: () => showDshNamespaceEditorSheet(context, ref, ns),
                ),
            ],
          ),
          const SizedBox(height: 16),
        ],
        if (state.plugins.where((p) => !p.isHiddenCoreFor(state.kernel) && p.installed).isEmpty)
          GrassBagEmptyStateCard(
            icon: CupertinoIcons.square_stack_3d_up,
            title: '暂未安装第三方插件包',
            subtitle: '你可以前往插件市场搜索并一键热安装 $kernelName 扩展包。',
            actionLabel: '浏览插件市场',
            actionIcon: CupertinoIcons.search,
            tier: state.glassTier,
            onAction: () => Navigator.of(context).push(
              GrassBagPageRoute<void>(builder: (_) => const PluginsCenterPage()),
            ),
          )
        else
          GrassBagGroupedSection(
            header: '已安装插件 (${state.plugins.where((p) => !p.isHiddenCoreFor(state.kernel) && p.installed).length})',
            children: [
              for (final plugin in state.plugins.where((p) => !p.isHiddenCoreFor(state.kernel) && p.installed))
                () {
                  final busy = _busyPluginIds.contains(plugin.id);
                  final isCore = plugin.isManagementRequired;
                  final versionLabel = plugin.version.trim();
                  final descText = (plugin.readOnlyReason != null &&
                          plugin.readOnlyReason!.trim().isNotEmpty)
                      ? '${plugin.desc} · ${plugin.readOnlyReason!.trim()}'
                      : plugin.desc;
                  return GrassBagListTile(
                    leading: PluginIconAvatar(
                      iconDataUrl: plugin.iconDataUrl,
                      hasUi: plugin.hasInteractiveUi,
                      official: plugin.official,
                      enabled: plugin.enabled,
                      hasError: plugin.hasError,
                      size: 36,
                    ),
                    title: Text(
                      '${plugin.name}${plugin.hasInteractiveUi ? ' · 界面' : ''}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                    subtitle: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        if (versionLabel.isNotEmpty)
                          Padding(
                            padding: const EdgeInsets.only(bottom: 2),
                            child: Text(
                              versionLabel.startsWith('v') ? versionLabel : 'v$versionLabel',
                              maxLines: 1,
                              softWrap: false,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 11,
                                fontFamily: 'monospace',
                                color: t.text3,
                              ),
                            ),
                          ),
                        Text(
                          descText,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ],
                    ),
                    onTap: () => Navigator.of(context).push(
                      GrassBagPageRoute<void>(
                        builder: (_) => PluginDetailPage(pluginId: plugin.id, initialPlugin: plugin),
                      ),
                    ),
                    trailing: isCore
                        ? GrassBagFresnelGlassSurface(
                            isPill: true,
                            innerWell: true,
                            padding: const EdgeInsets.symmetric(horizontal: 9.5, vertical: 4),
                            child: Text(
                              '核心保护',
                              style: TextStyle(
                                fontSize: 11,
                                fontWeight: FontWeight.w600,
                                color: t.text3,
                              ),
                            ),
                          )
                        : busy
                            ? SizedBox(
                                width: 60,
                                child: Center(
                                  child: GrassBagActivityIndicator(radius: 7.5, color: t.primary),
                                ),
                              )
                            : GrassBagGlassSwitch(
                                value: plugin.enabled,
                                tier: state.glassTier,
                                activeColor: t.ok,
                                onChanged: !state.isDshConnected
                                    ? null
                                    : (_) async {
                                        setState(() => _busyPluginIds.add(plugin.id));
                                        try {
                                          await ctrl.togglePlugin(plugin.id);
                                        } finally {
                                          if (mounted) {
                                            setState(() => _busyPluginIds.remove(plugin.id));
                                          }
                                        }
                                      },
                              ),
                  );
                }(),
            ],
          ),
      ],
    );
  }
}

/// Power-user searchable sheet showing ALL raw DSH namespaces (accessible from Diagnostics).
void showAllRawNamespacesSheet(BuildContext context, WidgetRef ref) {
  var query = '';
  final rawTitle = ref.read(appProvider).kernel.descriptor.rawSettingsSectionTitle;
  showGrassBagSheet<void>(
    context,
    title: rawTitle,
    subtitle: '支持可视化编辑与 JSON 源码切换',
    bodyBuilder: (sheetCtx) {
      return StatefulBuilder(
        builder: (ctx, setSheetState) {
          return Consumer(
            builder: (ctx, sheetRef, _) {
              sheetRef.watch(
                appProvider.select(
                  (s) => (dshNamespaces: s.dshNamespaces, glassTier: s.glassTier),
                ),
              );
              final state = sheetRef.read(appProvider);
              final t = GrassBagTokens.of(ctx);
              final q = query.trim().toLowerCase();
              final list = state.effectiveDshNamespaces.where((ns) {
                if (q.isEmpty) return true;
                return ns.ns.toLowerCase().contains(q) ||
                    ns.title.toLowerCase().contains(q) ||
                    ns.subtitle.toLowerCase().contains(q);
              }).toList(growable: false);

              return Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  GrassBagGlassSearchBar(
                    placeholder: '筛选命名空间…',
                    tier: state.glassTier,
                    insideGlass: true,
                    onChanged: (v) => setSheetState(() => query = v),
                  ),
              const SizedBox(height: 10),
              if (list.isEmpty)
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 18),
                  child: Center(
                    child: Text('没有匹配的命名空间', style: TextStyle(fontSize: 13, color: t.text3)),
                  ),
                )
              else
                GrassBagSheetSection(
                  dividerIndent: 52,
                  children: [
                    for (final ns in list)
                      GrassBagListTile(
                        leading: GrassBagSquircleIcon(
                          icon: _iconForNs(ns.ns, state.kernel.settingsPort),
                          color: t.primary,
                          size: 30,
                          iconSize: 14,
                        ),
                        title: Text(ns.title, style: TextStyle(fontWeight: FontWeight.w500, color: t.text)),
                        subtitle: Text('${ns.ns} · ${_summarizeNamespaceValue(ns, state.kernel.schemaNormalizer)}'),
                        showChevron: true,
                        onTap: () => showDshNamespaceEditorSheet(ctx, ref, ns),
                      ),
                  ],
                ),
              ],
            );
            },
          );
        },
      );
    },
  );
}

/// Recent errors inspection card shown in Diagnostics with explicit copy & clear actions.
class RecentErrorsDiagnosticsCard extends StatelessWidget {
  const RecentErrorsDiagnosticsCard({
    super.key,
    required this.errors,
    this.onClear,
  });
  final List<AppErrorRecord> errors;
  final VoidCallback? onClear;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    if (errors.isEmpty) return const SizedBox.shrink();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(6, 0, 6, 6),
          child: Row(
            children: [
              Expanded(
                child: Text(
                  '最近捕获的错误 (${errors.length})',
                  style: TextStyle(fontSize: 12, fontWeight: FontWeight.w500, color: t.text3),
                ),
              ),
              if (onClear != null)
                GrassBagSpringTap(
                  pressedScale: 0.94,
                  haptic: true,
                  onTap: onClear!,
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                    child: Text(
                      '清空记录',
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                        color: t.primary,
                      ),
                    ),
                  ),
                ),
            ],
          ),
        ),
        GrassBagGroupedSection(
          children: [
            for (final e in errors.take(8))
              GrassBagListTile(
                leading: GrassBagSquircleIcon(
                  icon: CupertinoIcons.exclamationmark_triangle_fill,
                  color: t.err,
                  size: 30,
                  iconSize: 14,
                ),
                title: Text(e.summary, style: TextStyle(fontWeight: FontWeight.w600, color: t.err)),
                subtitle: Text(
                  e.detail,
                  maxLines: 3,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontFamily: 'monospace', fontSize: 11.5, color: t.text2),
                ),
                showChevron: true,
                onTap: () {
                  showGrassBagSheet<void>(
                    context,
                    title: e.summary,
                    icon: CupertinoIcons.exclamationmark_triangle_fill,
                    iconColor: t.err,
                    expandable: true,
                    bodyBuilder: (ctx) {
                      final st = GrassBagTokens.of(ctx);
                      final container = ProviderScope.containerOf(ctx, listen: false);
                      final tier = container.read(appProvider).glassTier;
                      return Column(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          GrassBagFresnelGlassSurface(
                            borderRadius: 15,
                            innerWell: true,
                            tintColor: st.errSoft,
                            padding: const EdgeInsets.all(12),
                            child: ConstrainedBox(
                              constraints: const BoxConstraints(maxHeight: 280),
                              child: SingleChildScrollView(
                                physics: const BouncingScrollPhysics(),
                                child: SelectableText(
                                  e.detail,
                                  contextMenuBuilder: buildGrassBagEditableContextMenu,
                                  style: TextStyle(
                                    fontFamily: 'monospace',
                                    fontSize: 12,
                                    height: 1.5,
                                    color: st.err,
                                  ),
                                ),
                              ),
                            ),
                          ),
                          const SizedBox(height: 12),
                          Row(
                            children: [
                              Expanded(
                                child: GrassBagSecondaryGlassButton(
                                  label: '关闭',
                                  tier: tier,
                                  insideGlass: true,
                                  onTap: () => Navigator.of(ctx).pop(),
                                ),
                              ),
                              const SizedBox(width: 10),
                              Expanded(
                                child: GrassBagPrimaryGlassButton(
                                  label: '复制详情',
                                  icon: CupertinoIcons.doc_on_doc,
                                  tier: tier,
                                  insideGlass: true,
                                  onTap: () {
                                    Clipboard.setData(
                                      ClipboardData(text: '${e.summary}\n${e.detail}'),
                                    );
                                    Navigator.of(ctx).pop();
                                    container
                                        .read(appProvider.notifier)
                                        .showToast('已复制错误详情', tone: ToastTone.ok);
                                  },
                                ),
                              ),
                            ],
                          ),
                        ],
                      );
                    },
                  );
                },
              ),
          ],
        ),
      ],
    );
  }
}

IconData _iconForNs(String ns, KernelSettingsPort settingsPort) {
  return switch (settingsPort.classifyNamespaceCategory(ns)) {
    SettingsNamespaceCategory.model => CupertinoIcons.sparkles,
    SettingsNamespaceCategory.sandbox =>
      CupertinoIcons.chevron_left_slash_chevron_right,
    SettingsNamespaceCategory.permission =>
      CupertinoIcons.shield_lefthalf_fill,
    SettingsNamespaceCategory.subagent => CupertinoIcons.person_2_fill,
    SettingsNamespaceCategory.preset => CupertinoIcons.compass_fill,
    SettingsNamespaceCategory.web => CupertinoIcons.globe,
    SettingsNamespaceCategory.mcp =>
      CupertinoIcons.antenna_radiowaves_left_right,
    SettingsNamespaceCategory.appearance => CupertinoIcons.paintbrush_fill,
    SettingsNamespaceCategory.chat => CupertinoIcons.chat_bubble_2_fill,
    SettingsNamespaceCategory.general => CupertinoIcons.slider_horizontal_3,
  };
}

final RegExp _secretKeyRe = RegExp(
  r'(key|secret|token|password|credential)',
  caseSensitive: false,
);

String _summarizeNamespaceValue(
  DshSettingsNamespace ns,
  SchemaNormalizerPort normalizer,
) {
  if (ns.value.isEmpty) return ns.subtitle;
  final secretKeys = ns.secrets.toSet();
  final bits = <String>[];
  for (final e in ns.value.entries) {
    if (bits.length >= 3) break;
    final key = e.key;
    final label = normalizer.resolveFieldTitle(key);
    final isSecret = secretKeys.contains(key) ||
        secretKeys.any((p) => p.startsWith('$key.')) ||
        (_secretKeyRe.hasMatch(key) && !key.toLowerCase().endsWith('env'));
    final v = e.value;
    if (isSecret && v != null && v.toString().isNotEmpty) {
      bits.add('$label: ••••••');
    } else if (v is Map) {
      bits.add('$label: ${v.length} 项');
    } else if (v is List) {
      bits.add('$label: ${v.length} 项');
    } else if (v is bool) {
      bits.add('$label: ${v ? '开' : '关'}');
    } else if (v != null && v.toString().isNotEmpty) {
      final str = normalizer.resolveOptionLabel(v);
      bits.add('$label: $str');
    }
  }
  return bits.isEmpty ? ns.subtitle : bits.join(' · ');
}
