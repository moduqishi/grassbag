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

/// Shizuku-style Direct Wireless Debugging Pairing & Connection Sheet (Android 11+).
void showWirelessAdbPairingSheet(BuildContext context, GrassBagGlassTier tier) {
  showGrassBagSheet<void>(
    context,
    title: '无线调试直接配对（本机 ADB）',
    subtitle: '像 Shizuku 一样免电脑配对：开启后不仅可一键开放全部系统权限，容器内也可直接使用预装的 adb 工具',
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
            title: '当前系统版本低于 Android 11',
            message: '系统自带的「无线调试配对码」功能需要 Android 11 (SDK 30) 及以上系统。低版本设备请使用通过电脑 ADB 激活的 Shizuku 授权。',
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
            title: '需先初始化本机容器以启用预装 ADB',
            message: 'Android Platform Tools (adb 34.0.4) 已预装在容器更新包中，初始化本机 Ubuntu 容器后即可免装第三方应用直接无线配对；若手机已运行 Shizuku，也可直接用 Shizuku 授权。',
          ),
          const SizedBox(height: 12),
          GrassBagPrimaryGlassButton(
            label: rt.bootstrapActive ? '本机容器部署中…' : '初始化本机容器（含预装 ADB）',
            icon: CupertinoIcons.cube_box_fill,
            tier: tier,
            insideGlass: true,
            enabled: !rt.bootstrapActive,
            onTap: () => unawaited(_prepareContainer()),
          ),
          if (adb.shizukuInstalled) ...[
            const SizedBox(height: 8),
            GrassBagSecondaryGlassButton(
              label: '改用 Shizuku 直接授权（免初始化容器）',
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
            title: '本机无线 ADB 已连接 (${adb.connectedAdbSerial})',
            message: '容器内 adb 命令与一键权限授权均已就绪，持久密钥已保存在 /root/.android，后续开启无线调试将自动重连。',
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
                ? '已自动发现配对端口 :${adb.discoveredPairingPort}'
                : (adb.pairingModeActive ? '正在监听本机无线调试配对服务…' : '准备启动无线调试配对'),
            message: adb.lastError ??
                (hasDiscoveredPairPort
                    ? '请直接在下拉通知栏点击「输入 6 位配对码」发送，或在下方分屏输入 6 位数字。'
                    : '点击下方按钮前往系统「无线调试 → 使用配对码配对设备」，弹窗出现后直接在下拉通知栏输入 6 位配对码即可（切勿关闭系统配对弹窗）。'),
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
                        ? '连接 WLAN 后打开「无线调试」开关（Xiaomi / HyperOS 建议同时开启「USB 调试（安全设置）」）。'
                        : '若尚未开启开发者选项，请先在「关于手机」中连续点击 7 次版本号开启，再连接 WLAN 打开「无线调试」。',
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
                    '2. 点「使用配对码配对设备」并在通知栏填入',
                    style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600, color: t.text),
                  ),
                  const SizedBox(height: 3),
                  Text(
                    '系统显示 6 位配对码弹窗时切回其他应用会使配对码立即失效——请保持弹窗打开，直接下拉顶部通知栏，在 GrassBag 通知中点击「输入 6 位配对码」发送！',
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
          header: customHeader ?? 'AI 工具与终端操作权限（全平台）',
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
                  final openingScope = ref.read(appProvider).chatScope;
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
            title: '麦克风访问',
            subtitle: '用于对话语音输入与主机 Whisper 音频录制',
            granted: perms.microphoneGranted,
          ),
          (
            key: 'speech',
            icon: CupertinoIcons.waveform,
            color: t.dusk,
            title: '系统语音识别',
            subtitle: '用于 Apple 原生实时连续语音听写',
            granted: perms.speechGranted,
          ),
          (
            key: 'camera',
            icon: CupertinoIcons.camera_fill,
            color: t.ok,
            title: '摄像头访问',
            subtitle: GrassBagAppleNativeUi.isMacOs
                ? '用于扫描配对二维码'
                : '用于扫描电脑端配对二维码与拍摄对话图片附件',
            granted: perms.cameraGranted,
          ),
          if (GrassBagAppleNativeUi.isIosOrIpad)
            (
              key: 'photos',
              icon: CupertinoIcons.photo_fill,
              color: t.warn,
              title: '保存图片到相册',
              subtitle: '仅写入权限（选图使用系统隐私 PHPicker，无需读取全相册权限）',
              granted: perms.photosGranted,
            ),
          (
            key: 'notifications',
            icon: CupertinoIcons.bell_fill,
            color: t.primaryHi,
            title: '系统通知提醒',
            subtitle: '长任务完成或需要审批确认时发送本地通知',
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
              header: GrassBagAppleNativeUi.isMacOs
                  ? 'macOS 系统隐私与硬件权限'
                  : (GrassBagAppleNativeUi.isIpad(context)
                      ? 'iPadOS 系统隐私与硬件权限'
                      : 'iOS 系统隐私与硬件权限'),
              footer: '本地网络（局域网发现电脑 DSH 服务）权限由系统在首次局域网扫描或连接时自动提示，也可在系统设置中随时调整。',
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
                                  ? '检测到无障碍服务未绑定，可点击下方通过 ${adb.activeChannelShortLabel} 一键自动修复'
                                  : '检测到无障碍开关已开但系统未绑定服务，请点击下方修复')
                              : (adbReady && anyPermMissing
                                  ? '${adb.activeChannelDetailLabel} 已就绪 · 点击下方免进设置一键开放全部权限'
                                  : (canOfflineSelfHealA11y
                                      ? '已持有本机持久化安全权限 · 免连 ADB 即可一键开启无障碍'
                                      : '集中管理操控手机、后台保活、文件挂载与语音所需权限')),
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
              title: '无障碍服务未绑定 / 系统提示「服务出现故障」',
              message: '覆盖安装更新、应用被后台强杀或 Android 13+ 受限设置会导致系统开关虽开但底层服务连接已断开（设置中常显示「服务出现故障」）。可直接使用下方 ADB / Shizuku 一键自动重绑修复，或进入无障碍设置关闭后重新开启。',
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
              title: '检测到 Shizuku 服务进程无响应（已自动拦截假在线）',
              message: adb.lastError ??
                  'Shizuku 处于已授权状态，但底层 Binder / Shell 未响应（OriginOS / Android 17 后台冻结常见现象）。请打开 Shizuku 先「停止」再「启动」，或直接改用下方更稳定的「无线调试直接配对」。',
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
          header: 'ADB 免设置授权与一键开放权限',
          footer: adb.sdk37ShizukuAppListBug
              ? 'ADB 工具链已预装在容器内。注：Android 17 (SDK 37) 变更了系统 IPackageManager 接口，会导致官方 Shizuku (≤13.6.0) 内的「已授权应用」列表显示为空（属 Shizuku 已知兼容问题，不影响 GrassBag 底层 Binder / Rish 直连）；若 Shizuku 后台易被系统冻结，推荐直接使用「无线调试直接配对」。'
              : 'ADB 工具链已预装在容器内并随更新自动发放。通过 Shizuku 授权或本机无线调试直接配对后，既可在容器与智能体中使用 adb 功能，也能免去逐个进系统设置的繁琐，一键自动开放全部权限。',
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
              title: const Text('Shizuku 快捷授权'),
              subtitle: Text(
                adb.shizukuUnhealthy
                    ? 'Shizuku 已授权但服务进程无响应（后台被冻结）· 点此重测或改用无线调试直连'
                    : (adb.shizukuReady
                        ? '已通过 Shizuku 授权 (${adb.shizukuUid == 0 ? 'Root UID 0' : 'ADB Shell UID 2000'}) · Binder 直连与容器 adb 自检正常'
                        : (adb.shizukuRunning
                            ? '检测到 Shizuku 正在运行 · 点击弹窗一键授予 ADB 权限'
                            : (adb.shizukuInstalled || perms.shizukuInstalled
                                ? '已安装 Shizuku 但服务未启动 · 点击打开 Shizuku 启动服务'
                                : '未安装 Shizuku · 已安装用户可直接授权，免配对使用 ADB'))),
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
              title: const Text('无线调试直接配对（免装 Shizuku）'),
              subtitle: Text(
                adb.adbConnected
                    ? '已连接本机 ADB (${adb.connectedAdbSerial}) · 容器预装 adb 就绪'
                    : (adb.pairingModeActive
                        ? (adb.discoveredPairingPort > 0
                            ? '已发现配对端口 :${adb.discoveredPairingPort} · 请在通知栏或点此输入配对码'
                            : '正在监听无线调试配对服务 · 点此查看配对引导')
                        : (adb.hasSavedKeypair
                            ? '已保存配对密钥 · 开启系统无线调试即可自动连接本机预装 ADB'
                            : 'Android 11+ 免电脑直接配对 · 支持在下拉通知栏直输 6 位配对码')),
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
                    ? '正在通过 ${adb.activeChannelShortLabel} 自动配置权限…'
                    : '一键开放全部系统权限',
              ),
              subtitle: Text(
                adbReady
                    ? '通过 ${adb.activeChannelDetailLabel} 自动开启无障碍（含解锁受限设置与持久化自愈权限）、悬浮窗、电池白名单、存储与通知'
                    : (canOfflineSelfHealA11y
                        ? '当前未连 ADB，但已持有本机持久化安全权限 · 点击可直接自动开启/修复无障碍服务'
                        : '请先完成上方 Shizuku 授权或无线调试直接配对，即可解锁一键自动配置'),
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
