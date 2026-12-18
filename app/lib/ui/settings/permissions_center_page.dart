import 'dart:async';

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../services/native_bridge.dart';
import '../../state/app_state.dart';
import '../../theme/grassbag_glass.dart';
import '../../theme/grassbag_theme.dart';
import '../../ui_adapter/ui_adapter.dart';
import '../common/grassbag_sheets.dart';

/// Standalone pushable Permissions Center page (can be opened from Phone Control,
/// Local Host storage toggle, or directly inside Settings -> Permissions).
class PermissionsCenterPage extends ConsumerWidget {
  const PermissionsCenterPage({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final tier = ref.watch(appProvider.select((s) => s.glassTier));
    final metrics = GbViewportMetrics.of(context);
    final topPad = metrics.effectiveTopInset;
    final botPad = metrics.bottomSafeInset;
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
    title: '无障碍解锁引导',
    subtitle: '提示「受限设置」或开启无效时，按以下 3 步操作',
    icon: CupertinoIcons.hand_draw_fill,
    bodyBuilder: (ctx) => Consumer(
      builder: (ctx, ref, _) {
        final t = GrassBagTokens.of(ctx);
        final perms = ref.watch(appProvider.select((s) => s.nativePermissions));
        final steps = <(String, String, bool)>[
          (
            '1. 允许受限设置',
            '在「应用信息」右上角菜单（⋮）中选择「允许受限设置」。',
            perms.accessibilityEnabled,
          ),
          (
            '2. 开启无障碍服务',
            '开启「GrassBag 手机操控助手」；若已开但无效，请先关再开。',
            perms.accessibilityEnabled,
          ),
          (
            '3. 关闭电池优化',
            '将耗电策略设为「无限制」，避免切后台后服务中断。',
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

/// Shizuku-style Direct Wireless Debugging Pairing & Connection Sheet (Android 11+).
void showWirelessAdbPairingSheet(BuildContext context, GrassBagGlassTier tier) {
  showGrassBagSheet<void>(
    context,
    title: '无线调试配对',
    subtitle: '免电脑配对本机 ADB，支持一键开放权限',
    icon: CupertinoIcons.wifi,
    bodyBuilder: (_) => _WirelessAdbPairingSheetBody(tier: tier),
  );
}

class _WirelessAdbPairingSheetBody extends ConsumerStatefulWidget {
  const _WirelessAdbPairingSheetBody({required this.tier});

  final GrassBagGlassTier tier;

  @override
  ConsumerState<_WirelessAdbPairingSheetBody> createState() => _WirelessAdbPairingSheetBodyState();
}

class _WirelessAdbPairingSheetBodyState extends ConsumerState<_WirelessAdbPairingSheetBody> {
  final TextEditingController _codeCtrl = TextEditingController();
  final TextEditingController _pairPortCtrl = TextEditingController();
  final TextEditingController _connectPortCtrl = TextEditingController();
  bool _checkingBootstrap = false;

  Future<void> _prepareContainer() async {
    if (_checkingBootstrap) return;
    _checkingBootstrap = true;
    final route = ModalRoute.of(context);
    try {
      await triggerLocalRuntimeBootstrapWithGuard(
        context,
        ref,
        stillApplicable: (rt) =>
            mounted &&
            route?.isCurrent == true &&
            !rt.containerExtracted &&
            !ref.read(appProvider).adbPrivilege.containerExtracted,
        onApproved: () => Navigator.of(context).pop(),
      );
    } finally {
      _checkingBootstrap = false;
    }
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final s = ref.read(appProvider);
      if (s.nativeRuntimeStatus.containerExtracted &&
          s.adbPrivilege.wirelessPairingSupported &&
          !s.adbPrivilege.adbConnected &&
          !s.adbPrivilege.pairingModeActive) {
        unawaited(ref.read(appProvider.notifier).startWirelessAdbPairingMode());
      } else {
        unawaited(ref.read(appProvider.notifier).refreshPermissionsOnly(forceProbeAdb: true));
      }
    });
  }

  @override
  void dispose() {
    _codeCtrl.dispose();
    _pairPortCtrl.dispose();
    _connectPortCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final slice = ref.watch(
      appProvider.select(
        (s) => (
          rt: s.nativeRuntimeStatus,
          perms: s.nativePermissions,
          adb: s.adbPrivilege,
        ),
      ),
    );
    final ctrl = ref.read(appProvider.notifier);
    final native = GrassBagNativeBridge.instance;
    final t = GrassBagTokens.of(context);
    final tier = widget.tier;
    final adb = slice.adb;
    final rt = slice.rt;
    final containerReady = rt.containerExtracted || adb.containerExtracted;

    if (!adb.wirelessPairingSupported) {
      return Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          GrassBagStatusBanner(
            tone: GrassBagBannerTone.warn,
            title: '需要 Android 11 及以上系统',
            message: '无线调试配对码仅支持 Android 11+，低版本请使用 Shizuku。',
          ),
          const SizedBox(height: 12),
          GrassBagPrimaryGlassButton(
            label: adb.shizukuInstalled ? '使用 Shizuku 授权' : '了解 Shizuku',
            icon: CupertinoIcons.bolt_fill,
            tier: tier,
            insideGlass: true,
            onTap: () {
              Navigator.of(context).pop();
              if (adb.shizukuInstalled) {
                unawaited(ctrl.authorizeViaShizuku());
              } else {
                native.openPermissionSettings('shizuku');
              }
            },
          ),
        ],
      );
    }

    if (!containerReady) {
      return Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          GrassBagStatusBanner(
            tone: GrassBagBannerTone.info,
            title: '需先初始化本机容器',
            message: '预装 ADB 位于容器内，初始化后即可无线配对；也可直接使用 Shizuku。',
          ),
          const SizedBox(height: 12),
          GrassBagPrimaryGlassButton(
            label: rt.bootstrapActive ? '正在部署容器…' : '初始化本机容器',
            icon: CupertinoIcons.cube_box_fill,
            tier: tier,
            insideGlass: true,
            enabled: !rt.bootstrapActive,
            onTap: () => unawaited(_prepareContainer()),
          ),
          if (adb.shizukuInstalled) ...[
            const SizedBox(height: 8),
            GrassBagSecondaryGlassButton(
              label: '改用 Shizuku 授权',
              icon: CupertinoIcons.bolt_fill,
              tier: tier,
              insideGlass: true,
              accentForeground: true,
              onTap: () {
                Navigator.of(context).pop();
                unawaited(ctrl.authorizeViaShizuku());
              },
            ),
          ],
        ],
      );
    }

    final hasDiscoveredPairPort = adb.discoveredPairingPort > 0;
    final hasDiscoveredConnPort = adb.discoveredConnectPort > 0;

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // Live Connection / mDNS Discovery Status Banner
        if (adb.adbConnected)
          GrassBagStatusBanner(
            tone: GrassBagBannerTone.ok,
            title: '本机 ADB 已连接 (${adb.connectedAdbSerial})',
            message: '已就绪，后续开启无线调试将自动重连。',
            action: Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                GrassBagPrimaryGlassButton(
                  key: const ValueKey('sheet-adb-grant-all'),
                  label: adb.grantAllBusy ? '正在一键开放权限…' : '一键开放全部系统权限',
                  icon: CupertinoIcons.checkmark_shield_fill,
                  height: 36,
                  padding: const EdgeInsets.symmetric(horizontal: 14),
                  tier: tier,
                  insideGlass: true,
                  enabled: !adb.grantAllBusy,
                  onTap: () async {
                    final ok = await ctrl.grantAllSystemPermissionsOneTap();
                    if (ok && context.mounted) {
                      Navigator.of(context).pop();
                    }
                  },
                ),
                GrassBagSecondaryGlassButton(
                  label: '断开连接',
                  height: 36,
                  padding: const EdgeInsets.symmetric(horizontal: 12),
                  tier: tier,
                  insideGlass: true,
                  onTap: ctrl.disconnectWirelessAdb,
                ),
              ],
            ),
          )
        else
          GrassBagStatusBanner(
            tone: adb.lastError != null
                ? GrassBagBannerTone.warn
                : (hasDiscoveredPairPort ? GrassBagBannerTone.ok : GrassBagBannerTone.info),
            title: hasDiscoveredPairPort
                ? '已发现配对端口 :${adb.discoveredPairingPort}'
                : (adb.pairingModeActive ? '正在等待无线调试配对…' : '准备无线调试配对'),
            message: adb.lastError ??
                (hasDiscoveredPairPort
                    ? '请在下拉通知栏输入 6 位配对码，或在下方分屏输入。'
                    : '前往「无线调试 → 使用配对码配对设备」，保持弹窗打开并在通知栏输入 6 位配对码。'),
          ),

        const SizedBox(height: 12),

        // 3-Step Shizuku-style Guided Flow
        GrassBagSheetSection(
          dividerIndent: 14,
          children: [
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          '1. 开启开发者选项与「无线调试」',
                          style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600, color: t.text),
                        ),
                      ),
                      if (adb.developerOptionsEnabled)
                        _PermBadge(label: '开发者已开', bg: t.okSoft, fg: t.ok),
                    ],
                  ),
                  const SizedBox(height: 3),
                  Text(
                    adb.developerOptionsEnabled
                        ? '连接 Wi-Fi 后开启「无线调试」（小米机型建议同时开启 USB 调试安全设置）。'
                        : '在「关于手机」连续点击 7 次版本号开启开发者选项，再连接 Wi-Fi 打开「无线调试」。',
                    style: TextStyle(fontSize: 12, height: 1.38, color: t.text3),
                  ),
                ],
              ),
            ),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    '2. 在通知栏填入 6 位配对码',
                    style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600, color: t.text),
                  ),
                  const SizedBox(height: 3),
                  Text(
                    '切走会令配对码失效，请保持弹窗打开，直接下拉通知栏输入 6 位数字。',
                    style: TextStyle(fontSize: 12, height: 1.38, color: t.text3),
                  ),
                ],
              ),
            ),
          ],
        ),

        const SizedBox(height: 12),

        // Quick Jump Buttons to Wireless Debugging & Developer Options
        Row(
          children: [
            Expanded(
              flex: 3,
              child: GrassBagPrimaryGlassButton(
                key: const ValueKey('btn-open-wireless-debugging'),
                label: '启动通知配对并去无线调试',
                icon: CupertinoIcons.wifi,
                height: 42,
                padding: const EdgeInsets.symmetric(horizontal: 10),
                tier: tier,
                insideGlass: true,
                onTap: () => unawaited(
                  ctrl.startWirelessAdbPairingMode(openSystemWirelessSettings: true),
                ),
              ),
            ),
            const SizedBox(width: 8),
            Expanded(
              flex: 2,
              child: GrassBagSecondaryGlassButton(
                label: adb.developerOptionsEnabled ? '开发者选项' : '去开启开发者',
                icon: CupertinoIcons.gear_alt,
                height: 42,
                padding: const EdgeInsets.symmetric(horizontal: 10),
                tier: tier,
                insideGlass: true,
                onTap: () => native.openPermissionSettings('developer_options'),
              ),
            ),
          ],
        ),

        if (!adb.adbConnected) ...[
          const SizedBox(height: 14),
          Text(
            '分屏 / 小窗手动输入配对（可选）',
            style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600, color: t.text2),
          ),
          const SizedBox(height: 7),
          Row(
            children: [
              Expanded(
                flex: 3,
                child: GrassBagTextField(
                  key: const ValueKey('input-adb-pair-code'),
                  controller: _codeCtrl,
                  placeholder: '6 位配对码（如 482915）',
                  keyboardType: TextInputType.number,
                  textInputAction: TextInputAction.done,
                  monospace: true,
                  fontSize: 13.5,
                  onSubmitted: (_) => _submitManualPair(ctrl),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                flex: 2,
                child: GrassBagTextField(
                  key: const ValueKey('input-adb-pair-port'),
                  controller: _pairPortCtrl,
                  placeholder: hasDiscoveredPairPort
                      ? '自动 :${adb.discoveredPairingPort}'
                      : '配对端口',
                  keyboardType: TextInputType.number,
                  monospace: true,
                  fontSize: 13.5,
                  onSubmitted: (_) => _submitManualPair(ctrl),
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          GrassBagSecondaryGlassButton(
            key: const ValueKey('btn-submit-manual-adb-pair'),
            label: adb.pairingBusy ? '正在配对并连接…' : '立即配对并连接本机 ADB',
            icon: CupertinoIcons.link,
            height: 40,
            tier: tier,
            insideGlass: true,
            accentForeground: true,
            enabled: !adb.pairingBusy,
            onTap: () => _submitManualPair(ctrl),
          ),
        ],

        if (adb.hasSavedKeypair && !adb.adbConnected) ...[
          const SizedBox(height: 12),
          GrassBagSheetSection(
            dividerIndent: 14,
            children: [
              Padding(
                padding: const EdgeInsets.all(12),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Text(
                      hasDiscoveredConnPort
                          ? '检测到历史配对密钥与连接端口 :${adb.discoveredConnectPort}'
                          : '检测到已保存本机配对密钥（无需重复配对）',
                      style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600, color: t.text),
                    ),
                    const SizedBox(height: 6),
                    Row(
                      children: [
                        Expanded(
                          child: GrassBagTextField(
                            controller: _connectPortCtrl,
                            placeholder: hasDiscoveredConnPort
                                ? '自动连接端口 :${adb.discoveredConnectPort}'
                                : '无线调试主页面端口（可选）',
                            keyboardType: TextInputType.number,
                            monospace: true,
                            fontSize: 13,
                          ),
                        ),
                        const SizedBox(width: 8),
                        GrassBagSecondaryGlassButton(
                          label: '直接重连',
                          icon: CupertinoIcons.arrow_2_circlepath,
                          height: 38,
                          padding: const EdgeInsets.symmetric(horizontal: 13),
                          tier: tier,
                          insideGlass: true,
                          accentForeground: true,
                          onTap: () {
                            final p = int.tryParse(_connectPortCtrl.text.trim());
                            unawaited(ctrl.connectWirelessAdb(port: p));
                          },
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ],
          ),
        ],
      ],
    );
  }

  void _submitManualPair(GrassBagController ctrl) {
    final code = _codeCtrl.text.trim();
    final port = int.tryParse(_pairPortCtrl.text.trim());
    unawaited(ctrl.submitWirelessAdbPairingCode(code: code, port: port));
  }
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
    String? customHeader,
  }) {
    final sortedPrefixes = allowedPrefixes.toList(growable: false)..sort();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        GrassBagGroupedSection(
          header: customHeader ?? 'AI 工具与终端权限',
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
                  final openingScope = ref.read(appProvider).chatScope;
                  if (tierOpt.risky && activePermissionId != tierOpt.id) {
                    final ok = await showGrassBagConfirmDialog(
                      context,
                      title: '切换到「${tierOpt.name}」？',
                      message: '${tierOpt.desc}\n\n此级别允许直接修改文件和执行命令，请确认工作区可信。',
                      confirmLabel: '确认开启',
                      isDestructive: true,
                    );
                    if (!ok || !context.mounted) return;
                  }
                  if (ctrl.canApplyPermissionChoice(openingScope, activePermissionId, tierOpt)) {
                    unawaited(ctrl.setConversationPermission(tierOpt.id));
                  }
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
                      '暂无已放行的命令前缀。在审批卡片选择「本会话允许此类命令」后会显示在此处。',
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
          adb: s.adbPrivilege,
          containerExtracted: s.nativeRuntimeStatus.containerExtracted,
          permissionTiers: s.permissionTiers,
          activePermissionId: s.activePermissionId,
          allowedPrefixes: s.sessionAllowedCommandPrefixes,
          isLocalHost: s.activeHost.isLocal,
          hostName: s.activeHost.name,
        ),
      ),
    );
    final ctrl = ref.read(appProvider.notifier);
    final t = GrassBagTokens.of(context);
    final perms = watched.perms;
    final adb = watched.adb;
    final tier = watched.glassTier;
    final permTiers = watched.permissionTiers.isNotEmpty
        ? watched.permissionTiers
        : ref.read(appProvider).effectivePermissionTiers;
    final native = GrassBagNativeBridge.instance;

    if (!native.isAndroidNative) {
      if (native.isAppleNative) {
        final appleItems = <({
          String key,
          IconData icon,
          Color color,
          String title,
          String subtitle,
          bool granted,
        })>[
          (
            key: 'microphone',
            icon: CupertinoIcons.mic_fill,
            color: t.primary,
            title: '麦克风',
            subtitle: '语音输入与录音',
            granted: perms.microphoneGranted,
          ),
          (
            key: 'speech',
            icon: CupertinoIcons.waveform,
            color: t.dusk,
            title: '语音识别',
            subtitle: '系统实时听写',
            granted: perms.speechGranted,
          ),
          (
            key: 'camera',
            icon: CupertinoIcons.camera_fill,
            color: t.ok,
            title: '摄像头',
            subtitle: GrassBagAppleNativeUi.isMacOs
                ? '扫描配对二维码'
                : '扫描二维码或拍摄附件',
            granted: perms.cameraGranted,
          ),
          if (GrassBagAppleNativeUi.isIosOrIpad)
            (
              key: 'photos',
              icon: CupertinoIcons.photo_fill,
              color: t.warn,
              title: '保存到相册',
              subtitle: '仅写入导出图片',
              granted: perms.photosGranted,
            ),
          (
            key: 'notifications',
            icon: CupertinoIcons.bell_fill,
            color: t.primaryHi,
            title: '通知',
            subtitle: '任务完成与审批提醒',
            granted: perms.notificationsGranted,
          ),
        ];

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
            GrassBagGroupedSection(
              header: '系统隐私权限',
              footer: '本地网络权限在首次局域网发现时由系统提示。',
              dividerIndent: 58,
              children: [
                for (final item in appleItems)
                  GrassBagListTile(
                    leading: GrassBagSquircleIcon(
                      icon: item.icon,
                      color: item.granted ? t.ok : item.color,
                      size: 36,
                      iconSize: 17,
                      filled: item.granted,
                    ),
                    title: Text(item.title),
                    subtitle: Text(item.subtitle),
                    trailing: item.granted
                        ? Container(
                            padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 4),
                            decoration: ShapeDecoration(
                              color: t.okSoft,
                              shape: const StadiumBorder(),
                            ),
                            child: Text(
                              '已授权',
                              style: TextStyle(
                                fontSize: 11.5,
                                fontWeight: FontWeight.w600,
                                color: t.ok,
                              ),
                            ),
                          )
                        : GrassBagSecondaryGlassButton(
                            label: '授权',
                            height: 30,
                            padding: const EdgeInsets.symmetric(horizontal: 11),
                            tier: tier,
                            insideGlass: true,
                            accentForeground: true,
                            onTap: () async {
                              final res = await native.requestRuntimePermission(item.key);
                              await ctrl.refreshPermissionsOnly();
                              if (res['granted'] != true && res['permanentlyDenied'] == true) {
                                await native.openPermissionSettings(item.key);
                              }
                            },
                          ),
                    onTap: () async {
                      if (item.granted) {
                        await native.openPermissionSettings(item.key);
                      } else {
                        final res = await native.requestRuntimePermission(item.key);
                        await ctrl.refreshPermissionsOnly();
                        if (res['granted'] != true && res['permanentlyDenied'] == true) {
                          await native.openPermissionSettings(item.key);
                        }
                      }
                    },
                  ),
              ],
            ),
          ],
        );
      }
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
                        '当前平台说明',
                        style: TextStyle(fontSize: 14.5, fontWeight: FontWeight.w600, color: t.text),
                      ),
                      const SizedBox(height: 3),
                      Text(
                        'AI 工具权限在全平台生效；无障碍与悬浮窗仅 Android 支持。',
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
    final adbReady = adb.privilegeReady || perms.adbPrivilegeReady;
    final writeSecureReady =
        adb.writeSecureSettingsGranted || perms.writeSecureSettingsGranted;
    final canOfflineSelfHealA11y =
        !adbReady && writeSecureReady && (!perms.accessibilityEnabled || needsRetoggle);
    final anyPermMissing = grantedCount < 6 || needsRetoggle || !batteryReady;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (!watched.isLocalHost) ...[
          _buildAiToolPermissionsSection(
            context: context,
            ctrl: ctrl,
            t: t,
            tier: tier,
            permTiers: permTiers,
            activePermissionId: watched.activePermissionId,
            allowedPrefixes: watched.allowedPrefixes,
            customHeader: '当前连接电脑（${watched.hostName}）· AI 工具与终端权限',
          ),
          const SizedBox(height: 16),
        ],
        // 1. Summary Hero Card with visual readiness progress bar & 1-Tap ADB Auto-Grant CTA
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
                              ? ((adbReady || writeSecureReady)
                                  ? '无障碍未绑定，可通过 ${adb.activeChannelShortLabel} 一键修复'
                                  : '无障碍未绑定，请先关闭再重新开启')
                              : (adbReady && anyPermMissing
                                  ? '${adb.activeChannelDetailLabel} 已就绪，可一键开放全部权限'
                                  : (canOfflineSelfHealA11y
                                      ? '已持本机授权，可直接开启无障碍'
                                      : '管理操控、保活、存储与语音权限')),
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
                expanded: (adbReady && anyPermMissing) ||
                    needsRetoggle ||
                    !perms.accessibilityEnabled ||
                    !batteryReady,
                fade: false,
                duration: const Duration(milliseconds: 220),
                child: Padding(
                  padding: const EdgeInsets.only(top: 12),
                  child: ((adbReady && anyPermMissing) || canOfflineSelfHealA11y)
                      ? GrassBagPrimaryGlassButton(
                          key: const ValueKey('perm-cta-adb-grant-all'),
                          label: adb.grantAllBusy
                              ? '正在通过 ${adb.activeChannelShortLabel} 一键开放…'
                              : (canOfflineSelfHealA11y
                                  ? (needsRetoggle
                                      ? '一键自动修复无障碍（免连 ADB）'
                                      : '一键开启无障碍（本机安全权限）')
                                  : (needsRetoggle
                                      ? '一键修复无障碍并开放全部权限（${adb.activeChannelShortLabel}）'
                                      : '一键开放全部系统权限（通过 ${adb.activeChannelShortLabel}）')),
                          icon: CupertinoIcons.bolt_fill,
                          height: 40,
                          tier: tier,
                          insideGlass: true,
                          enabled: !adb.grantAllBusy,
                          onTap: ctrl.grantAllSystemPermissionsOneTap,
                        )
                      : needsRetoggle
                          ? GrassBagPrimaryGlassButton(
                              key: const ValueKey('perm-cta-retoggle'),
                              label: '前往修复无障碍服务',
                              icon: CupertinoIcons.wrench_fill,
                              height: 40,
                              tier: tier,
                              insideGlass: true,
                              onTap: () => native.openPermissionSettings('accessibility'),
                            )
                          : !perms.accessibilityEnabled
                              ? GrassBagPrimaryGlassButton(
                                  key: const ValueKey('perm-cta-a11y'),
                                  label: perms.sdkInt >= 33 ? '开启无障碍（含解锁指南）' : '开启无障碍服务',
                                  icon: CupertinoIcons.hand_draw_fill,
                                  height: 40,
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
                                  height: 40,
                                  tier: tier,
                                  insideGlass: true,
                                  accentForeground: true,
                                  onTap: () => native.openPermissionSettings(
                                    !perms.batteryOptIgnored ? 'battery' : 'oem_keepalive',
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
          fade: false,
          duration: const Duration(milliseconds: 240),
          child: Padding(
            padding: const EdgeInsets.only(top: 12),
            child: GrassBagStatusBanner(
              tone: GrassBagBannerTone.error,
              title: '无障碍服务未绑定',
              message: '覆盖安装、后台查杀或受限设置会导致开关异常断连，可一键修复或先关闭再重开。',
              padding: const EdgeInsets.all(14),
              borderRadius: 20,
              action: Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  if (adbReady || writeSecureReady)
                    GrassBagPrimaryGlassButton(
                      label: adb.grantAllBusy ? '正在自动修复…' : '通过 ${adb.activeChannelShortLabel} 一键修复',
                      icon: CupertinoIcons.bolt_fill,
                      height: 34,
                      padding: const EdgeInsets.symmetric(horizontal: 12),
                      tier: tier,
                      insideGlass: true,
                      enabled: !adb.grantAllBusy,
                      onTap: ctrl.grantAllSystemPermissionsOneTap,
                    ),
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

        // 2b. Live Warning Banner when Shizuku is authorized in memory/client but frozen/unresponsive!
        GrassBagSmoothDisclosure(
          expanded: adb.shizukuUnhealthy && !adb.adbConnected,
          duration: const Duration(milliseconds: 220),
          child: Padding(
            padding: const EdgeInsets.only(bottom: 12),
            child: GrassBagStatusBanner(
              key: const ValueKey('banner-shizuku-unhealthy'),
              tone: GrassBagBannerTone.warn,
              title: 'Shizuku 服务无响应',
              message: adb.lastError ??
                  '服务可能被后台冻结，请重启 Shizuku 或改用无线调试配对。',
              padding: const EdgeInsets.all(14),
              borderRadius: 20,
              action: Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  GrassBagPrimaryGlassButton(
                    key: const ValueKey('btn-switch-wireless-from-unhealthy'),
                    label: '改用无线调试直连（推荐）',
                    icon: CupertinoIcons.wifi,
                    height: 34,
                    padding: const EdgeInsets.symmetric(horizontal: 12),
                    tier: tier,
                    insideGlass: true,
                    onTap: () => showWirelessAdbPairingSheet(context, tier),
                  ),
                  GrassBagSecondaryGlassButton(
                    label: '打开 Shizuku 重启',
                    icon: CupertinoIcons.arrow_up_right_square,
                    height: 34,
                    padding: const EdgeInsets.symmetric(horizontal: 12),
                    tier: tier,
                    insideGlass: true,
                    onTap: () => native.openPermissionSettings('shizuku'),
                  ),
                  GrassBagSecondaryGlassButton(
                    key: const ValueKey('btn-reprobe-shizuku'),
                    label: '重新自检',
                    icon: CupertinoIcons.arrow_2_circlepath,
                    height: 34,
                    padding: const EdgeInsets.symmetric(horizontal: 12),
                    tier: tier,
                    insideGlass: true,
                    accentForeground: true,
                    onTap: () => unawaited(ctrl.authorizeViaShizuku()),
                  ),
                ],
              ),
            ),
          ),
        ),

        // 2c. Shizuku + Direct Wireless ADB Pairing + 1-Tap Grant All Permissions Section
        GrassBagGroupedSection(
          header: 'ADB 授权',
          footer: adb.sdk37ShizukuAppListBug
              ? 'Android 17 上 Shizuku 已授权列表可能显示为空（不影响使用）；若易被冻结，建议改用无线调试配对。'
              : '授权后可一键开放权限，并在容器中使用预装 adb。',
          dividerIndent: 58,
          children: [
            GrassBagListTile(
              key: const ValueKey('tile-shizuku-auth'),
              leading: GrassBagSquircleIcon(
                icon: CupertinoIcons.bolt_fill,
                color: adb.shizukuUnhealthy
                    ? t.warn
                    : (adb.shizukuReady
                        ? t.ok
                        : (adb.shizukuRunning ? t.primary : t.text2)),
                size: 34,
                iconSize: 16,
                filled: adb.shizukuReady || adb.shizukuUnhealthy,
              ),
              title: const Text('Shizuku 授权'),
              subtitle: Text(
                adb.shizukuUnhealthy
                    ? '服务无响应，点击重测或改用无线调试'
                    : (adb.shizukuReady
                        ? '已授权 (${adb.shizukuUid == 0 ? 'Root' : 'ADB'})'
                        : (adb.shizukuRunning
                            ? '运行中 · 点击授予权限'
                            : (adb.shizukuInstalled || perms.shizukuInstalled
                                ? '已安装，服务未启动'
                                : '未安装'))),
              ),
              trailing: _PermBadge(
                label: adb.shizukuUnhealthy
                    ? '响应异常'
                    : (adb.shizukuReady
                        ? '已就绪'
                        : (adb.shizukuRunning
                            ? '一键授权'
                            : ((adb.shizukuInstalled || perms.shizukuInstalled) ? '去启动' : '了解'))),
                bg: adb.shizukuUnhealthy
                    ? t.warnSoft
                    : (adb.shizukuReady
                        ? t.okSoft
                        : (adb.shizukuRunning ? t.primarySoft : t.fill1)),
                fg: adb.shizukuUnhealthy
                    ? t.warn
                    : (adb.shizukuReady
                        ? t.ok
                        : (adb.shizukuRunning ? t.primary : t.text2)),
                actionable: !adb.shizukuReady,
              ),
              onTap: () {
                if (adb.shizukuRunning || adb.shizukuAuthorized) {
                  unawaited(ctrl.authorizeViaShizuku());
                } else {
                  native.openPermissionSettings('shizuku');
                }
              },
            ),
            GrassBagListTile(
              key: const ValueKey('tile-wireless-adb-pair'),
              leading: GrassBagSquircleIcon(
                icon: CupertinoIcons.wifi,
                color: adb.adbConnected
                    ? t.ok
                    : (adb.pairingModeActive ? t.primary : t.primary),
                size: 34,
                iconSize: 16,
                filled: adb.adbConnected || adb.pairingModeActive,
              ),
              title: const Text('无线调试配对'),
              subtitle: Text(
                adb.adbConnected
                    ? '已连接 (${adb.connectedAdbSerial})'
                    : (adb.pairingModeActive
                        ? (adb.discoveredPairingPort > 0
                            ? '已发现端口 :${adb.discoveredPairingPort}，请输入配对码'
                            : '等待配对中 · 点击查看步骤')
                        : (adb.hasSavedKeypair
                            ? '已保存密钥 · 开启无线调试自动重连'
                            : 'Android 11+ 免电脑，通知栏直输配对码')),
              ),
              trailing: _PermBadge(
                label: adb.adbConnected
                    ? '已连接'
                    : (adb.pairingModeActive
                        ? '配对中'
                        : (adb.hasSavedKeypair ? '连接/配对' : '去配对')),
                bg: adb.adbConnected
                    ? t.okSoft
                    : (adb.pairingModeActive ? t.primarySoft : t.primarySoft),
                fg: adb.adbConnected ? t.ok : t.primary,
                actionable: true,
              ),
              onTap: () => showWirelessAdbPairingSheet(context, tier),
            ),
            GrassBagListTile(
              key: const ValueKey('tile-one-tap-grant-all'),
              leading: GrassBagSquircleIcon(
                icon: CupertinoIcons.wand_stars,
                color: (adbReady || canOfflineSelfHealA11y)
                    ? (anyPermMissing ? t.primary : t.ok)
                    : t.text3,
                size: 34,
                iconSize: 16,
                filled: adbReady || canOfflineSelfHealA11y,
              ),
              title: Text(
                adb.grantAllBusy
                    ? '正在配置权限…'
                    : '一键开放全部权限',
              ),
              subtitle: Text(
                adbReady
                    ? '自动开启无障碍、悬浮窗、电池白名单、存储与通知'
                    : (canOfflineSelfHealA11y
                        ? '已持本机授权 · 可直接修复无障碍'
                        : '完成上方 Shizuku 或无线调试授权后可用'),
              ),
              trailing: _PermBadge(
                label: adb.grantAllBusy
                    ? '执行中…'
                    : ((adbReady || canOfflineSelfHealA11y)
                        ? (anyPermMissing ? '立即执行' : '重新同步')
                        : '需先授权'),
                bg: (adbReady || canOfflineSelfHealA11y)
                    ? (anyPermMissing ? t.primarySoft : t.okSoft)
                    : t.fill1,
                fg: (adbReady || canOfflineSelfHealA11y)
                    ? (anyPermMissing ? t.primary : t.ok)
                    : t.text3,
                actionable: (adbReady || canOfflineSelfHealA11y) && !adb.grantAllBusy,
              ),
              onTap: () {
                if (adb.grantAllBusy) return;
                if (adbReady || canOfflineSelfHealA11y) {
                  unawaited(ctrl.grantAllSystemPermissionsOneTap());
                } else if (adb.shizukuRunning && !adb.shizukuUnhealthy) {
                  unawaited(ctrl.authorizeViaShizuku());
                } else {
                  showWirelessAdbPairingSheet(context, tier);
                }
              },
            ),
          ],
        ),

        const SizedBox(height: 16),

        // 3. Automation & Phone Control Permissions
        GrassBagGroupedSection(
          header: '手机操控',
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
              title: const Text('无障碍服务'),
              subtitle: Text(
                perms.accessibilityEnabled
                    ? '运行正常'
                    : (needsRetoggle
                        ? '已开启但未绑定，请先关再开'
                        : '读屏与跨应用操作必需'),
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
              title: const Text('悬浮窗权限'),
              subtitle: const Text('跨应用操作时显示悬浮状态与急停按钮'),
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
                title: const Text('受限设置解锁指南'),
                subtitle: const Text('无障碍灰显或开启无效时查看'),
                showChevron: true,
                onTap: () => _showRestrictedSettingsGuide(context, tier),
              ),
          ],
        ),

        const SizedBox(height: 16),

        // 4. Background Keepalive & Notifications
        GrassBagGroupedSection(
          header: '后台运行与通知',
          footer: perms.backgroundRestricted
              ? '系统已限制后台活动，切出应用可能断连，请设为无限制。'
              : null,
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
              title: const Text('忽略电池优化'),
              subtitle: Text(
                perms.backgroundRestricted
                    ? '后台受限，请设为无限制'
                    : '保持引擎与无障碍服务在线',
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
              title: const Text('厂商后台与自启动'),
              subtitle: Text(
                perms.engineServiceActive
                    ? '前台保活运行中 · 建议允许后台高耗电'
                    : '防止切出应用时断连或杀后台',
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
          header: '存储与媒体',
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
              title: const Text('公共存储访问'),
              subtitle: Text(
                perms.sdkInt >= 30
                    ? '读写下载、文档目录与导出备份'
                    : '访问存储空间与读写文件',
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
              subtitle: const Text('语音输入与转写'),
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
              title: const Text('应用信息'),
              subtitle: const Text('在系统设置中管理全部权限'),
              showChevron: true,
              onTap: () => native.openPermissionSettings('app_details'),
            ),
          ],
        ),

        if (watched.isLocalHost) ...[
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
