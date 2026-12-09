import 'dart:async';

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../services/native_bridge.dart';
import '../../state/app_state.dart';
import '../../theme/grassbag_glass.dart';
import '../../theme/grassbag_theme.dart';
import '../common/grassbag_sheets.dart';

/// Standalone pushable Permissions Center page (can be opened from Phone Control,
/// Local Host storage toggle, or directly inside Settings -> Permissions).
class PermissionsCenterPage extends ConsumerWidget {
  const PermissionsCenterPage({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final tier = ref.watch(appProvider.select((s) => s.glassTier));
    final topPad = MediaQuery.viewPaddingOf(context).top;
    final botPad = MediaQuery.viewPaddingOf(context).bottom;
    final isWide = MediaQuery.sizeOf(context).width >= 760;

    return GrassBagGlassPage(
      child: Scaffold(
        backgroundColor: Colors.transparent,
        body: GrassBagScrollProgressHost(
          builder: (context, scrollProgress) => Stack(
            children: [
              Positioned.fill(
                child: RefreshIndicator.adaptive(
                  edgeOffset: topPad + 86,
                  onRefresh: () => ref.read(appProvider.notifier).refreshNativeStatus(
                        skipAutoConnect: true,
                        forceFresh: true,
                        awaitPermissions: true,
                      ),
                  child: SingleChildScrollView(
                    physics: const BouncingScrollPhysics(parent: AlwaysScrollableScrollPhysics()),
                    padding: EdgeInsets.fromLTRB(16, topPad + 86, 16, 40 + botPad),
                    child: Center(
                      child: ConstrainedBox(
                        constraints: BoxConstraints(maxWidth: isWide ? 720 : double.infinity),
                        child: const PermissionsCenterView(),
                      ),
                    ),
                  ),
                ),
              ),
              Positioned(
                top: 0,
                left: 0,
                right: 0,
                child: GrassBagUnifiedHeader(
                  title: '权限管理',
                  subtitle: '统一管理对话工具权限、命令自动放行与系统授权',
                  tier: tier,
                  scrollProgressListenable: scrollProgress,
                  onBack: () => Navigator.of(context).pop(),
                  trailing: GrassBagGlassCircleButton(
                    icon: CupertinoIcons.refresh,
                    tooltip: '重新检测所有权限',
                    tier: tier,
                    useOwnLayer: false,
                    onTap: () async {
                      final ctrl = ref.read(appProvider.notifier);
                      await ctrl.refreshNativeStatus(
                        skipAutoConnect: true,
                        forceFresh: true,
                        awaitPermissions: true,
                      );
                      if (!context.mounted) return;
                      final permsOk = ctrl.lastPermissionsRefreshSucceeded;
                      ctrl.showToast(
                        permsOk ? '已刷新系统权限与安全状态' : '部分系统权限或安全状态查询失败，已保留原状态',
                        tone: permsOk ? ToastTone.info : ToastTone.warn,
                      );
                    },
                  ),
                ),
              ),
              const GrassBagToastOverlay(bottomOffset: 28),
            ],
          ),
        ),
      ),
    );
  }
}

/// Shared Android 13+ Restricted Settings 3-step unlock guide invoked by both
/// [PermissionsCenterView] and [PhoneControlView].
void showRestrictedSettingsGuideSheet(BuildContext context, GrassBagGlassTier tier) {
  final native = GrassBagNativeBridge.instance;
  showGrassBagSheet<void>(
    context,
    title: 'Android 13+ 开启无障碍分步引导',
    subtitle: '若系统提示「受限设置」或开启开关后服务未生效，按顺序完成以下 3 步即可解锁',
    icon: CupertinoIcons.hand_draw_fill,
    bodyBuilder: (ctx) => Consumer(
      builder: (ctx, ref, _) {
        final t = GrassBagTokens.of(ctx);
        final perms = ref.watch(appProvider.select((s) => s.nativePermissions));
        final steps = <(String, String, bool)>[
          (
            '1. 打开应用信息 → 允许受限设置',
            '进入系统「应用信息」页，点右上角「⋮」（部分机型在页面底部），选择「允许受限设置」。',
            perms.accessibilityEnabled,
          ),
          (
            '2. 前往无障碍 → 开启 GrassBag 手机操控助手',
            '找到「GrassBag 手机操控助手」并打开开关；若原本已开但失效，请先关闭再重新打开。',
            perms.accessibilityEnabled,
          ),
          (
            '3. 关闭电池优化（防止后台掉线）',
            '将耗电策略设为「无限制」，避免切后台或锁屏后系统自动终止无障碍服务。',
            perms.batteryOptIgnored,
          ),
        ];
        return Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            GrassBagSheetSection(
              dividerIndent: 14,
              children: [
                for (final s in steps)
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 11),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            Expanded(
                              child: Text(
                                s.$1,
                                style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600, color: t.text),
                              ),
                            ),
                            if (s.$3)
                              _PermBadge(label: '已完成', bg: t.okSoft, fg: t.ok),
                          ],
                        ),
                        const SizedBox(height: 3),
                        Text(
                          s.$2,
                          style: TextStyle(fontSize: 12, height: 1.4, color: t.text3),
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
                    label: '1. 应用信息',
                    icon: CupertinoIcons.info_circle,
                    padding: const EdgeInsets.symmetric(horizontal: 10),
                    height: 42,
                    tier: tier,
                    insideGlass: true,
                    onTap: () => native.openPermissionSettings('app_details'),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: GrassBagPrimaryGlassButton(
                    label: '2. 前往无障碍',
                    icon: CupertinoIcons.hand_draw_fill,
                    padding: const EdgeInsets.symmetric(horizontal: 10),
                    height: 42,
                    tier: tier,
                    insideGlass: true,
                    onTap: () => native.openPermissionSettings('accessibility'),
                  ),
                ),
              ],
            ),
            if (!perms.batteryOptIgnored) ...[
              const SizedBox(height: 8),
              GrassBagSecondaryGlassButton(
                label: '3. 关闭电池优化（推荐）',
                icon: CupertinoIcons.battery_100,
                height: 42,
                tier: tier,
                insideGlass: true,
                accentForeground: true,
                onTap: () => native.openPermissionSettings('battery'),
              ),
            ],
          ],
        );
      },
    ),
  );
}

/// Unified Android Permissions Center View embedded in Settings (`SettingsSection.permissions`)
/// and wrapped by [PermissionsCenterPage].
class PermissionsCenterView extends ConsumerStatefulWidget {
  const PermissionsCenterView({super.key});

  @override
  ConsumerState<PermissionsCenterView> createState() => _PermissionsCenterViewState();
}

class _PermissionsCenterViewState extends ConsumerState<PermissionsCenterView> {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        unawaited(ref.read(appProvider.notifier).refreshPermissionsOnly());
      }
    });
  }

  void _showRestrictedSettingsGuide(BuildContext context, GrassBagGlassTier tier) =>
      showRestrictedSettingsGuideSheet(context, tier);

  Widget _buildAiToolPermissionsSection({
    required BuildContext context,
    required GrassBagController ctrl,
    required GrassBagTokens t,
    required GrassBagGlassTier tier,
    required List<PermissionTier> permTiers,
    required String activePermissionId,
    required Set<String> allowedPrefixes,
  }) {
    final sortedPrefixes = allowedPrefixes.toList(growable: false)..sort();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        GrassBagGroupedSection(
          header: 'AI 工具与终端操作权限（全平台）',
          footer: '控制助手读写工作区文件与执行终端命令的默认审批级别；敏感命令的会话级自动放行规则可在此随时撤销。',
          dividerIndent: 58,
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
                  size: 34,
                  iconSize: 16,
                  filled: activePermissionId == tierOpt.id,
                ),
                title: Row(
                  children: [
                    Flexible(
                      child: Text(
                        tierOpt.name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontWeight: FontWeight.w600, color: t.text),
                      ),
                    ),
                    if (tierOpt.risky) ...[
                      const SizedBox(width: 6),
                      _PermBadge(label: '高权限', bg: t.warnSoft, fg: t.warn),
                    ],
                  ],
                ),
                subtitle: Text(tierOpt.desc),
                trailing: activePermissionId == tierOpt.id
                    ? Icon(
                        CupertinoIcons.checkmark_circle_fill,
                        size: 19,
                        color: tierOpt.risky ? t.warn : t.primary,
                      )
                    : null,
                onTap: () async {
                  if (tierOpt.risky && activePermissionId != tierOpt.id) {
                    final ok = await showGrassBagConfirmDialog(
                      context,
                      title: '切换到「${tierOpt.name}」高权限模式？',
                      message: '${tierOpt.desc}\n\n在此级别下助手可直接修改文件或执行终端命令而无需逐条询问，请确认当前工作区可信。',
                      confirmLabel: '确认开启',
                      isDestructive: true,
                    );
                    if (!ok || !context.mounted) return;
                  }
                  unawaited(ctrl.setPermission(tierOpt.id));
                },
              ),
            Padding(
              padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Icon(
                        sortedPrefixes.isEmpty
                            ? CupertinoIcons.shield_fill
                            : CupertinoIcons.checkmark_shield_fill,
                        size: 15,
                        color: sortedPrefixes.isEmpty ? t.text3 : t.ok,
                      ),
                      const SizedBox(width: 6),
                      Expanded(
                        child: Text(
                          sortedPrefixes.isEmpty
                              ? '本会话已自动放行的命令规则 (0)'
                              : '本会话已自动放行的命令规则 (${sortedPrefixes.length})',
                          style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: t.text),
                        ),
                      ),
                      if (sortedPrefixes.isNotEmpty)
                        GrassBagSpringTap(
                          pressedScale: 0.94,
                          enablePointerGlow: false,
                          haptic: true,
                          minHitHeight: 34,
                          onTap: () async {
                            if (sortedPrefixes.length >= 2) {
                              final ok = await showGrassBagConfirmDialog(
                                context,
                                title: '撤销全部自动放行规则？',
                                message: '撤销后，本会话执行上述 ${sortedPrefixes.length} 类命令时将重新询问确认。',
                                confirmLabel: '全部撤销',
                                isDestructive: true,
                              );
                              if (!ok) return;
                            }
                            ctrl.clearAllowedCommandPrefixesForActiveSession();
                          },
                          child: Padding(
                            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
                            child: Text(
                              '全部撤销',
                              style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: t.err),
                            ),
                          ),
                        ),
                    ],
                  ),
                  const SizedBox(height: 6),
                  if (sortedPrefixes.isEmpty)
                    Text(
                      '当前会话暂无记住的命令前缀；在审批卡片中点选「本会话允许此类命令」后可在此集中查看与一键撤销。',
                      style: TextStyle(fontSize: 12, height: 1.4, color: t.text3),
                    )
                  else
                    Wrap(
                      spacing: 6,
                      runSpacing: 6,
                      children: [
                        for (final p in sortedPrefixes)
                          GrassBagSpringTap(
                            pressedScale: 0.94,
                            enablePointerGlow: false,
                            haptic: true,
                            minHitHeight: 34,
                            onTap: () => ctrl.revokeAllowedCommandPrefix(p),
                            child: GrassBagFresnelGlassSurface(
                              isPill: true,
                              innerWell: true,
                              interactive: true,
                              padding: const EdgeInsets.fromLTRB(10, 5.5, 7, 5.5),
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Text(
                                    p,
                                    style: TextStyle(
                                      fontFamily: 'monospace',
                                      fontSize: 11.5,
                                      color: t.text,
                                    ),
                                  ),
                                  const SizedBox(width: 5),
                                  Icon(
                                    CupertinoIcons.xmark_circle_fill,
                                    size: 14.5,
                                    color: t.text3,
                                  ),
                                ],
                              ),
                            ),
                          ),
                      ],
                    ),
                ],
              ),
            ),
          ],
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final watched = ref.watch(
      appProvider.select(
        (s) => (
          glassTier: s.glassTier,
          perms: s.nativePermissions,
          permissionTiers: s.permissionTiers,
          activePermissionId: s.activePermissionId,
          allowedPrefixes: s.sessionAllowedCommandPrefixes,
        ),
      ),
    );
    final ctrl = ref.read(appProvider.notifier);
    final t = GrassBagTokens.of(context);
    final perms = watched.perms;
    final tier = watched.glassTier;
    final permTiers = watched.permissionTiers.isNotEmpty
        ? watched.permissionTiers
        : ref.read(appProvider).effectivePermissionTiers;
    final native = GrassBagNativeBridge.instance;

    if (!native.isAndroidNative) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _buildAiToolPermissionsSection(
            context: context,
            ctrl: ctrl,
            t: t,
            tier: tier,
            permTiers: permTiers,
            activePermissionId: watched.activePermissionId,
            allowedPrefixes: watched.allowedPrefixes,
          ),
          const SizedBox(height: 16),
          GrassBagCard(
            borderRadius: 24,
            padding: const EdgeInsets.all(18),
            child: Row(
              children: [
                GrassBagSquircleIcon(
                  icon: CupertinoIcons.desktopcomputer,
                  color: t.primary,
                  size: 38,
                  iconSize: 17,
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        '桌面 / 非 Android 客户端环境',
                        style: TextStyle(fontSize: 14.5, fontWeight: FontWeight.w600, color: t.text),
                      ),
                      const SizedBox(height: 3),
                      Text(
                        '上方 AI 工具操作权限与会话命令放行规则在所有平台实时生效；Android 专属无障碍屏幕操控、悬浮窗与后台电池保活仅在 Android 手机端显示。',
                        style: TextStyle(fontSize: 12, height: 1.4, color: t.text3),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ],
      );
    }

    final grantedCount = perms.grantedCoreCount;
    final needsRetoggle = perms.accessibilityNeedsRetoggle;
    final batteryReady = perms.batteryOptIgnored && !perms.backgroundRestricted;
    final coreReady = perms.accessibilityEnabled && batteryReady && !needsRetoggle;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // 1. Summary Hero Card with visual readiness progress bar
        GrassBagCard(
          borderRadius: 24,
          padding: const EdgeInsets.all(16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  GrassBagSquircleIcon(
                    icon: needsRetoggle
                        ? CupertinoIcons.exclamationmark_shield_fill
                        : (coreReady
                            ? CupertinoIcons.checkmark_shield_fill
                            : CupertinoIcons.shield_lefthalf_fill),
                    color: needsRetoggle
                        ? t.err
                        : (coreReady ? t.ok : t.primary),
                    size: 44,
                    iconSize: 21,
                    filled: true,
                  ),
                  const SizedBox(width: 13),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          '已开启 $grantedCount / 6 项系统权限',
                          style: TextStyle(fontSize: 15.5, fontWeight: FontWeight.w600, color: t.text),
                        ),
                        const SizedBox(height: 3),
                        Text(
                          needsRetoggle
                              ? '检测到无障碍开关已开但系统未绑定服务，请点击下方修复'
                              : '集中管理操控手机、后台保活、文件挂载与语音所需权限',
                          style: TextStyle(
                            fontSize: 12,
                            height: 1.35,
                            color: needsRetoggle ? t.err : t.text3,
                          ),
                        ),
                      ],
                    ),
                  ),
                  if (coreReady && !needsRetoggle && batteryReady) ...[
                    const SizedBox(width: 8),
                    _PermBadge(label: '核心就绪', bg: t.okSoft, fg: t.ok),
                  ],
                ],
              ),
              const SizedBox(height: 12),
              GrassBagProgressBar(
                value: (grantedCount / 6.0).clamp(0.0, 1.0),
                height: 5,
                color: needsRetoggle ? t.err : (coreReady ? t.ok : t.primary),
                trackColor: t.fill1,
              ),
              GrassBagSmoothDisclosure(
                expanded: needsRetoggle || !perms.accessibilityEnabled || !batteryReady,
                duration: const Duration(milliseconds: 220),
                child: Padding(
                  padding: const EdgeInsets.only(top: 12),
                  child: AnimatedSwitcher(
                    duration: GrassBagMotion.duration(context, const Duration(milliseconds: 180)),
                    child: needsRetoggle
                        ? GrassBagPrimaryGlassButton(
                            key: const ValueKey('perm-cta-retoggle'),
                            label: '前往修复无障碍服务',
                            icon: CupertinoIcons.wrench_fill,
                            height: 38,
                            tier: tier,
                            insideGlass: true,
                            onTap: () => native.openPermissionSettings('accessibility'),
                          )
                        : !perms.accessibilityEnabled
                            ? GrassBagPrimaryGlassButton(
                                key: const ValueKey('perm-cta-a11y'),
                                label: perms.sdkInt >= 33 ? '开启无障碍（含解锁指南）' : '开启无障碍服务',
                                icon: CupertinoIcons.hand_draw_fill,
                                height: 38,
                                tier: tier,
                                insideGlass: true,
                                onTap: () {
                                  if (perms.sdkInt >= 33) {
                                    _showRestrictedSettingsGuide(context, tier);
                                  } else {
                                    native.openPermissionSettings('accessibility');
                                  }
                                },
                              )
                            : GrassBagSecondaryGlassButton(
                                key: const ValueKey('perm-cta-battery'),
                                label: '开启后台保活（忽略电池优化）',
                                icon: CupertinoIcons.battery_100,
                                height: 38,
                                tier: tier,
                                insideGlass: true,
                                accentForeground: true,
                                onTap: () => native.openPermissionSettings(
                                  !perms.batteryOptIgnored ? 'battery' : 'oem_keepalive',
                                ),
                              ),
                  ),
                ),
              ),
            ],
          ),
        ),

        // 2. Special Diagnostic Card when Android Settings says ON but service is NOT bound!
        GrassBagSmoothDisclosure(
          expanded: needsRetoggle,
          duration: const Duration(milliseconds: 240),
          child: Padding(
            padding: const EdgeInsets.only(top: 12),
            child: GrassBagStatusBanner(
              tone: GrassBagBannerTone.error,
              title: '无障碍服务未绑定 / 系统提示「服务出现故障」',
              message: '覆盖安装更新、应用被后台强杀或 Android 13+ 受限设置会导致系统开关虽开但底层服务连接已断开（设置中常显示「服务出现故障」）。请进入系统无障碍设置先关闭再重新开启「GrassBag 手机操控助手」，并将电池策略设为无限制。',
              padding: const EdgeInsets.all(14),
              borderRadius: 20,
              action: Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  GrassBagPrimaryGlassButton(
                    label: '重新开关无障碍',
                    icon: CupertinoIcons.hand_draw_fill,
                    height: 34,
                    padding: const EdgeInsets.symmetric(horizontal: 12),
                    tier: tier,
                    insideGlass: true,
                    onTap: () => native.openPermissionSettings('accessibility'),
                  ),
                  GrassBagSecondaryGlassButton(
                    label: '允许受限设置',
                    icon: CupertinoIcons.info_circle,
                    height: 34,
                    padding: const EdgeInsets.symmetric(horizontal: 12),
                    tier: tier,
                    insideGlass: true,
                    onTap: () => _showRestrictedSettingsGuide(context, tier),
                  ),
                  if (!perms.batteryOptIgnored)
                    GrassBagSecondaryGlassButton(
                      label: '关闭电池优化',
                      icon: CupertinoIcons.battery_100,
                      height: 34,
                      padding: const EdgeInsets.symmetric(horizontal: 12),
                      tier: tier,
                      insideGlass: true,
                      onTap: () => native.openPermissionSettings('battery'),
                    ),
                ],
              ),
            ),
          ),
        ),

        const SizedBox(height: 16),

        // 3. Automation & Phone Control Permissions
        GrassBagGroupedSection(
          header: '操控手机与屏幕自动化（核心必需）',
          footer: '开启无障碍服务后，助手可在手机操控安全护栏保护下执行屏幕识别、点击、滑动、输入与打开应用操作。',
          dividerIndent: 58,
          children: [
            GrassBagListTile(
              leading: GrassBagSquircleIcon(
                icon: CupertinoIcons.hand_draw_fill,
                color: perms.accessibilityEnabled
                    ? t.ok
                    : (needsRetoggle ? t.err : t.warn),
                size: 34,
                iconSize: 16,
                filled: perms.accessibilityEnabled,
              ),
              title: const Text('无障碍屏幕操控'),
              subtitle: Text(
                perms.accessibilityEnabled
                    ? '服务运行正常 · 可识别屏幕内容并执行点击/滑动/输入'
                    : (needsRetoggle
                        ? '系统开关已开但未绑定，请点此关闭后重新开启'
                        : '核心必需 · 开启后即可让助手代劳操作手机'),
              ),
              trailing: _PermBadge(
                label: perms.accessibilityEnabled
                    ? '运行中'
                    : (needsRetoggle ? '需重开' : '去开启'),
                bg: perms.accessibilityEnabled
                    ? t.okSoft
                    : (needsRetoggle ? t.errSoft : t.warnSoft),
                fg: perms.accessibilityEnabled
                    ? t.ok
                    : (needsRetoggle ? t.err : t.warn),
                actionable: !perms.accessibilityEnabled,
              ),
              onTap: () {
                if (!perms.accessibilityEnabled && !needsRetoggle && perms.sdkInt >= 33) {
                  _showRestrictedSettingsGuide(context, tier);
                } else {
                  native.openPermissionSettings('accessibility');
                }
              },
            ),
            GrassBagListTile(
              leading: GrassBagSquircleIcon(
                icon: CupertinoIcons.layers_alt_fill,
                color: perms.overlayGranted ? t.ok : t.primary,
                size: 34,
                iconSize: 16,
                filled: perms.overlayGranted,
              ),
              title: const Text('悬浮窗权限（急停浮球）'),
              subtitle: const Text('推荐开启 · 跨应用自动操作时显示悬浮状态与一键急停按钮'),
              trailing: _PermBadge(
                label: perms.overlayGranted ? '已授权' : '去开启',
                bg: perms.overlayGranted ? t.okSoft : t.warnSoft,
                fg: perms.overlayGranted ? t.ok : t.warn,
                actionable: !perms.overlayGranted,
              ),
              onTap: () => native.openPermissionSettings('overlay'),
            ),
            if (perms.sdkInt >= 33 || perms.sdkInt == 0)
              GrassBagListTile(
                leading: GrassBagSquircleIcon(
                  icon: CupertinoIcons.question_circle_fill,
                  color: t.text2,
                  size: 34,
                  iconSize: 16,
                ),
                title: const Text('Android 13+ 受限设置解锁指南'),
                subtitle: const Text('解决无障碍灰显、无法开启或开启后不生效问题'),
                showChevron: true,
                onTap: () => _showRestrictedSettingsGuide(context, tier),
              ),
          ],
        ),

        const SizedBox(height: 16),

        // 4. Background Keepalive & Notifications
        GrassBagGroupedSection(
          header: '后台运行与通知（推荐开启）',
          footer: perms.backgroundRestricted
              ? '检测到系统已限制 GrassBag 后台活动，切到其他应用时极易触发网络断连或任务中断，请立即设为「允许后台高耗电 / 无限制」。'
              : '开启忽略电池优化并加入厂商后台高耗电与自启动白名单，可防止切到其他应用操作时被系统冻结断网或查杀容器。',
          dividerIndent: 58,
          children: [
            GrassBagListTile(
              leading: GrassBagSquircleIcon(
                icon: CupertinoIcons.battery_100,
                color: (perms.batteryOptIgnored && !perms.backgroundRestricted) ? t.ok : t.warn,
                size: 34,
                iconSize: 16,
                filled: perms.batteryOptIgnored && !perms.backgroundRestricted,
              ),
              title: const Text('忽略电池优化（后台保活）'),
              subtitle: Text(
                perms.backgroundRestricted
                    ? '当前受系统后台限制，请设为无限制以防止切应用断网'
                    : '保持本机 DSH 引擎、长对话与无障碍服务稳定在线',
              ),
              trailing: _PermBadge(
                label: perms.backgroundRestricted
                    ? '受限·去解除'
                    : (perms.batteryOptIgnored ? '已允许' : '去设置'),
                bg: (perms.batteryOptIgnored && !perms.backgroundRestricted) ? t.okSoft : t.warnSoft,
                fg: (perms.batteryOptIgnored && !perms.backgroundRestricted) ? t.ok : t.warn,
                actionable: !perms.batteryOptIgnored || perms.backgroundRestricted,
              ),
              onTap: () => native.openPermissionSettings(
                !perms.batteryOptIgnored ? 'battery' : 'oem_keepalive',
              ),
            ),
            GrassBagListTile(
              leading: GrassBagSquircleIcon(
                icon: CupertinoIcons.shield_lefthalf_fill,
                color: perms.engineServiceActive ? t.ok : t.primary,
                size: 34,
                iconSize: 16,
                filled: perms.engineServiceActive,
              ),
              title: const Text('厂商后台高耗电与自启动白名单'),
              subtitle: Text(
                perms.engineServiceActive
                    ? '前台保活通道运行中 · OriginOS / HyperOS / ColorOS 建议开启允许后台高耗电与自启动'
                    : '直达系统后台耗电管理，防止切换其他应用时触发传输中断或杀后台',
              ),
              showChevron: true,
              onTap: () => native.openPermissionSettings('oem_keepalive'),
            ),
            GrassBagListTile(
              leading: GrassBagSquircleIcon(
                icon: CupertinoIcons.bell_fill,
                color: perms.notificationsGranted ? t.ok : t.primary,
                size: 34,
                iconSize: 16,
                filled: perms.notificationsGranted,
              ),
              title: const Text('通知权限'),
              subtitle: const Text('展示引擎前台保活通知与操作确认提醒'),
              trailing: _PermBadge(
                label: perms.notificationsGranted ? '已授权' : '点击申请',
                bg: perms.notificationsGranted ? t.okSoft : t.primarySoft,
                fg: perms.notificationsGranted ? t.ok : t.primary,
                actionable: !perms.notificationsGranted,
              ),
              onTap: () {
                if (perms.notificationsGranted) {
                  native.openPermissionSettings('notifications');
                } else {
                  unawaited(ctrl.requestRuntimePermission('notifications'));
                }
              },
            ),
          ],
        ),

        const SizedBox(height: 16),

        // 5. Storage & Media Permissions
        GrassBagGroupedSection(
          header: '存储与多媒体（按需开启）',
          dividerIndent: 58,
          children: [
            GrassBagListTile(
              leading: GrassBagSquircleIcon(
                icon: CupertinoIcons.folder_fill,
                color: perms.allFilesGranted ? t.ok : t.primary,
                size: 34,
                iconSize: 16,
                filled: perms.allFilesGranted,
              ),
              title: const Text('手机公共存储（下载、文档等）'),
              subtitle: Text(
                perms.sdkInt >= 30
                    ? '允许容器读写手机下载、文档目录及导出加密备份'
                    : '允许访问手机存储空间与读写文件',
              ),
              trailing: _PermBadge(
                label: perms.allFilesGranted ? '已授权' : '去开启',
                bg: perms.allFilesGranted ? t.okSoft : t.fill1,
                fg: perms.allFilesGranted ? t.ok : t.text2,
                actionable: !perms.allFilesGranted,
              ),
              onTap: () {
                if (perms.sdkInt < 30 && !perms.allFilesGranted) {
                  unawaited(ctrl.requestRuntimePermission('storage'));
                } else {
                  native.openPermissionSettings('storage');
                }
              },
            ),
            GrassBagListTile(
              leading: GrassBagSquircleIcon(
                icon: CupertinoIcons.mic_fill,
                color: perms.microphoneGranted ? t.ok : t.primary,
                size: 34,
                iconSize: 16,
                filled: perms.microphoneGranted,
              ),
              title: const Text('麦克风权限'),
              subtitle: const Text('用于语音输入与语音转写功能'),
              trailing: _PermBadge(
                label: perms.microphoneGranted ? '已授权' : '点击申请',
                bg: perms.microphoneGranted ? t.okSoft : t.fill1,
                fg: perms.microphoneGranted ? t.ok : t.text2,
                actionable: !perms.microphoneGranted,
              ),
              onTap: () {
                if (perms.microphoneGranted) {
                  native.openPermissionSettings('app_details');
                } else {
                  unawaited(ctrl.requestRuntimePermission('microphone'));
                }
              },
            ),
            GrassBagListTile(
              leading: GrassBagSquircleIcon(
                icon: CupertinoIcons.gear_alt_fill,
                color: t.text2,
                size: 34,
                iconSize: 16,
              ),
              title: const Text('系统应用信息页'),
              subtitle: const Text('进入系统设置管理自启动、省电策略与所有权限'),
              showChevron: true,
              onTap: () => native.openPermissionSettings('app_details'),
            ),
          ],
        ),

        const SizedBox(height: 16),

        // 6. Cross-platform AI Tool Permissions & Session Command Rules
        _buildAiToolPermissionsSection(
          context: context,
          ctrl: ctrl,
          t: t,
          tier: tier,
          permTiers: permTiers,
          activePermissionId: watched.activePermissionId,
          allowedPrefixes: watched.allowedPrefixes,
        ),
      ],
    );
  }
}

class _PermBadge extends StatelessWidget {
  const _PermBadge({
    required this.label,
    required this.bg,
    required this.fg,
    this.actionable = false,
  });

  final String label;
  final Color bg;
  final Color fg;
  final bool actionable;

  @override
  Widget build(BuildContext context) {
    return GrassBagFresnelGlassSurface(
      isPill: true,
      innerWell: true,
      interactive: false,
      tintColor: bg,
      padding: EdgeInsets.only(
        left: 9.5,
        right: actionable ? 7.5 : 9.5,
        top: 4,
        bottom: 4,
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            label,
            style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w600, color: fg),
          ),
          if (actionable) ...[
            const SizedBox(width: 2),
            Icon(CupertinoIcons.chevron_right, size: 10.5, color: fg.withValues(alpha: 0.85)),
          ],
        ],
      ),
    );
  }
}
