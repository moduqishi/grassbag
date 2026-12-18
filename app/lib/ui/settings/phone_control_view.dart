import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart' show Colors, SelectableText;
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../services/native_bridge.dart';
import '../../state/app_state.dart';
import '../../theme/grassbag_glass.dart';
import '../../theme/grassbag_ios27_primitives.dart';
import '../../theme/grassbag_theme.dart';
import '../common/grassbag_sheets.dart';
import '../web/official_web_page.dart';
import 'permissions_center_page.dart';
import 'settings_page.dart';

/// Flagship Apple iOS 27 Liquid Glass Phone Control Center:
/// - Unified `GrassBagNeutralGlassCard` + `GrassBagFrostedIconBadge` + `GrassBagIos27ActionButton`
///   primitives with zero nested glass wells, zero heavy solid blocks, and zero diagonal glare
/// - Live status & readiness hero card with miniature rounded-corner organic Edge Aurora &
///   top-safe-zone slim capsule preview, plus inline live supplement instruction dispatch
/// - Automated completion auto-return, organic Edge Aurora glow, and live touch/swipe FX switches
/// - SafetyGate policy control, hard-protected app rules sheet, and 1-tap Emergency Stop
/// - Human-readable Chinese audit timeline with frameless `GrassBagFramelessEmptyState`
class PhoneControlView extends ConsumerStatefulWidget {
  const PhoneControlView({
    super.key,
    this.onOpenModelSettings,
    this.isAndroidOverride,
  });

  final VoidCallback? onOpenModelSettings;

  /// Optional platform override for deterministic cross-platform widget testing.
  final bool? isAndroidOverride;

  @override
  ConsumerState<PhoneControlView> createState() => _PhoneControlViewState();
}

class _PhoneControlViewState extends ConsumerState<PhoneControlView> {
  bool _showAllAudit = false;
  final TextEditingController _supplementCtrl = TextEditingController();
  bool _submittingSupplement = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && GrassBagNativeBridge.instance.isAndroidNative) {
        unawaited(ref.read(appProvider.notifier).refreshPermissionsOnly());
      }
    });
  }

  @override
  void dispose() {
    _supplementCtrl.dispose();
    super.dispose();
  }

  Future<void> _submitInlineSupplement(GrassBagController ctrl) async {
    final text = _supplementCtrl.text.trim();
    if (text.isEmpty || _submittingSupplement) return;
    setState(() => _submittingSupplement = true);
    try {
      final ok = await ctrl.handlePhoneSupplementInstruction(text: text);
      if (ok && mounted) {
        _supplementCtrl.clear();
      }
    } finally {
      if (mounted) {
        setState(() => _submittingSupplement = false);
      }
    }
  }

  void _showProtectedRulesSheet(BuildContext context, GrassBagGlassTier tier) {
    showGrassBagSheet<void>(
      context,
      title: '安全护栏规则',
      subtitle: '由原生层强制执行，不受免确认策略影响',
      icon: CupertinoIcons.shield_lefthalf_fill,
      bodyBuilder: (ctx) {
        final t = GrassBagTokens.of(ctx);
        const rules = <(IconData, String, String)>[
          (
            CupertinoIcons.creditcard_fill,
            '银行与支付应用拦截',
            '银行、支付宝与数字钱包始终禁止自动读取和操作，需由你本人接管。',
          ),
          (
            CupertinoIcons.lock_shield_fill,
            '密码与验证码框拦截',
            '识别到密码、验证码或支付输入框时自动脱敏并禁止点击输入。',
          ),
          (
            CupertinoIcons.gear_alt_fill,
            '系统设置与安装器只读',
            '系统设置、权限弹窗与应用安装器仅允许读取，禁止自动点击或安装。',
          ),
          (
            CupertinoIcons.chat_bubble_2_fill,
            '高风险操作二次确认',
            '微信及发送、删除、支付、下单、卸载等操作需通过悬浮确认卡确认。',
          ),
        ];
        return Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            GrassBagSheetSection(
              dividerIndent: 52,
              children: [
                for (final r in rules)
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 11),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        GrassBagFrostedIconBadge(
                          icon: r.$1,
                          accent: t.primary,
                          size: 32,
                          iconSize: 15,
                        ),
                        const SizedBox(width: 11),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                r.$2,
                                style: TextStyle(
                                  fontSize: 13.5,
                                  fontWeight: FontWeight.w600,
                                  color: t.text,
                                ),
                              ),
                              const SizedBox(height: 3),
                              Text(
                                r.$3,
                                style: TextStyle(fontSize: 12, height: 1.4, color: t.text3),
                              ),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
              ],
            ),
            const SizedBox(height: 14),
            GrassBagIos27ActionButton(
              label: '知道了',
              variant: GrassBagIos27ButtonStyle.primary,
              expanded: true,
              onTap: () => Navigator.of(ctx).pop(),
            ),
          ],
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final slice = ref.watch(
      appProvider.select(
        (s) => (
          glassTier: s.glassTier,
          isLocalHost: s.activeHost.isLocal,
          isConnected: s.connectionPhase == ConnectionPhase.connected,
          connectionPhase: s.connectionPhase,
          localEngineState: s.nativeRuntimeStatus.engineState,
          localInitialized: s.nativeRuntimeStatus.initialized,
          hasModels: s.routableProviders.isNotEmpty && s.effectiveActiveModelEntry != null,
          perms: s.nativePermissions,
          adb: s.adbPrivilege,
          phoneConfirmHighRisk: s.phoneConfirmHighRisk,
          phoneAutoReturn: s.phoneAutoReturn,
          phoneShowEdgeAurora: s.phoneShowEdgeAurora,
          phoneShowGestureFx: s.phoneShowGestureFx,
          phoneVirtualDisplayEnabled: s.phoneVirtualDisplayEnabled,
          virtualDisplayActive: s.virtualDisplayActive,
          virtualDisplayId: s.virtualDisplayId,
          virtualDisplayAppLabel: s.virtualDisplayAppLabel,
          phoneLiveActive: s.phoneLiveActive,
          phoneLivePaused: s.phoneLivePaused,
          phoneSupplementInputActive: s.phoneSupplementInputActive,
          phoneHandoffReason: s.phoneHandoffReason,
          phoneLiveAction: s.phoneLiveAction,
          phoneLiveApp: s.phoneLiveApp,
          phoneLiveSteps: s.phoneLiveSteps,
          emergencyStopped: s.emergencyStopped,
          safetyPolicy: s.safetyPolicy,
          safetyAudit: s.safetyAudit,
        ),
      ),
    );
    final ctrl = ref.read(appProvider.notifier);
    final t = GrassBagTokens.of(context);
    final style = GrassBagIos27Style.of(context);
    final native = GrassBagNativeBridge.instance;
    final isAndroid = widget.isAndroidOverride ?? native.isAndroidNative;
    final perms = slice.perms;
    final needsRetoggle = perms.accessibilityNeedsRetoggle;
    final isReady = isAndroid && perms.accessibilityEnabled && !slice.emergencyStopped;
    final canRunDemo = isReady && slice.isLocalHost && slice.isConnected && slice.hasModels;
    const policies = ['ask', 'allow_turn', 'always'];
    final polIdx = policies.indexOf(slice.safetyPolicy).clamp(0, 2);

    if (!isAndroid) {
      return GrassBagFramelessEmptyState(
        icon: CupertinoIcons.device_phone_portrait,
        accentColor: t.primary,
        title: '仅 Android 设备支持本机屏幕操控',
        subtitle: '在 Android 客户端开启无障碍服务后，可通过自然语言跨应用操控手机，并由顶部纤薄液态玻璃胶囊随时补充要求。',
        padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 36),
      );
    }

    final needsTakeover = slice.phoneHandoffReason.trim().isNotEmpty;
    final heroColor = slice.emergencyStopped
        ? t.err
        : (slice.phoneLiveActive
            ? (slice.phoneSupplementInputActive || slice.phoneLivePaused || needsTakeover ? t.warn : t.primary)
            : (needsRetoggle ? t.err : (perms.accessibilityEnabled ? t.ok : t.warn)));

    final heroTitle = slice.emergencyStopped
        ? '手机操控已急停锁定'
        : (slice.phoneLiveActive
            ? (needsTakeover
                ? '需要你接管操作'
                : (slice.phoneSupplementInputActive
                    ? '正在等待补充要求'
                    : (slice.phoneLivePaused
                        ? '已暂停 · 由你接管'
                        : '正在操控手机 · 第 ${slice.phoneLiveSteps} 步')))
            : (needsRetoggle
                ? '无障碍服务未绑定'
                : (perms.accessibilityEnabled ? '手机操控已就绪' : '需要开启无障碍权限')));

    final heroSub = slice.emergencyStopped
        ? '已中止所有屏幕操作，解除锁定后可继续使用'
        : (slice.phoneLiveActive
            ? [
                if (slice.phoneLiveApp.isNotEmpty) slice.phoneLiveApp,
                if (needsTakeover)
                  slice.phoneHandoffReason
                else if (slice.phoneSupplementInputActive)
                  '键盘输入期间已自动挂起触控，发送后无缝继续'
                else if (slice.phoneLivePaused)
                  '自动触控与截屏已暂停，完成后可随时交还 AI'
                else if (slice.phoneLiveAction.isNotEmpty)
                  slice.phoneLiveAction,
              ].join(' · ')
            : (needsRetoggle
                ? '系统开关已开启但尚未绑定，请先关闭再重开'
                : (perms.accessibilityEnabled
                    ? '顶部纤薄液态玻璃胶囊与 Siri 级贴圆角流光均已就绪'
                    : '开启无障碍服务后即可用自然语言安全跨应用操控手机')));

    final statusLabel = slice.emergencyStopped
        ? '已锁定'
        : (slice.phoneLiveActive
            ? (needsTakeover
                ? '请接管'
                : (slice.phoneSupplementInputActive
                    ? '补充输入中'
                    : (slice.phoneLivePaused ? '接管中' : '运行中')))
            : (perms.accessibilityEnabled
                ? '就绪'
                : (needsRetoggle ? '需重开' : '待开启')));

    final visibleAudit = _showAllAudit ? slice.safetyAudit : slice.safetyAudit.take(5).toList();

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // 1. Flagship Apple iOS 27 Hero Card with Organic Glow & Slim Capsule Preview
        GrassBagNeutralGlassCard(
          borderRadius: 24,
          padding: const EdgeInsets.all(16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                crossAxisAlignment: CrossAxisAlignment.center,
                children: [
                  GrassBagFrostedIconBadge(
                    icon: slice.emergencyStopped
                        ? CupertinoIcons.exclamationmark_octagon_fill
                        : (slice.phoneLiveActive
                            ? CupertinoIcons.hand_draw_fill
                            : (perms.accessibilityEnabled
                                ? CupertinoIcons.sparkles
                                : CupertinoIcons.hand_raised_fill)),
                    accent: heroColor,
                    size: 46,
                    iconSize: 22,
                  ),
                  const SizedBox(width: 13),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            Expanded(
                              child: Text(
                                heroTitle,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: style.textStyle(
                                  fontSize: 16,
                                  fontWeight: FontWeight.w700,
                                  letterSpacing: -0.25,
                                  color: style.text,
                                ),
                              ),
                            ),
                            const SizedBox(width: 8),
                            _InlineStatusPill(
                              label: statusLabel,
                              color: heroColor,
                              pulsing: slice.phoneLiveActive && !slice.phoneLivePaused,
                            ),
                          ],
                        ),
                        const SizedBox(height: 3),
                        Text(
                          heroSub.isEmpty ? '通过安全护栏与无障碍通道操控设备' : heroSub,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: style.textStyle(
                            fontSize: 12.2,
                            height: 1.38,
                            color: style.textMuted,
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),

              const SizedBox(height: 14),

              // Live Visual Preview of Top Slim Liquid Glass Capsule + Organic Screen Edge Aurora
              _OverlayLivePreviewStrip(
                glowEnabled: slice.phoneShowEdgeAurora,
                isListening: slice.phoneSupplementInputActive,
                isStopped: slice.emergencyStopped,
                activeAction: slice.phoneLiveActive && slice.phoneLiveAction.isNotEmpty
                    ? slice.phoneLiveAction
                    : '顶部安全区纤薄胶囊 · 自动避让点击与截屏',
                onPreviewTap: () => unawaited(ctrl.previewPhoneOverlay(mode: 'interactive')),
              ),

              const SizedBox(height: 14),

              // Live Action Controls (Takeover / Pause / Hand-Back-AI + inline supplement bar)
              if (slice.phoneLiveActive) ...[
                if (needsTakeover || slice.phoneLivePaused) ...[
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                    decoration: BoxDecoration(
                      color: t.warn.withValues(alpha: t.isDark ? 0.16 : 0.10),
                      borderRadius: BorderRadius.circular(14),
                      border: Border.all(
                        color: t.warn.withValues(alpha: t.isDark ? 0.40 : 0.30),
                      ),
                    ),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Icon(CupertinoIcons.hand_raised_fill, size: 17, color: t.warn),
                        const SizedBox(width: 9),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                needsTakeover ? 'AI 请求你接管操作' : '已暂停 · 由你接管',
                                style: style.textStyle(
                                  fontSize: 13,
                                  fontWeight: FontWeight.w700,
                                  color: t.warn,
                                ),
                              ),
                              const SizedBox(height: 2),
                              Text(
                                needsTakeover
                                    ? slice.phoneHandoffReason
                                    : '已暂停自动触控与截屏，完成后可一键交还 AI 继续。',
                                style: style.textStyle(
                                  fontSize: 12,
                                  height: 1.38,
                                  color: style.text,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 10),
                ],
                _InlineSupplementBar(
                  controller: _supplementCtrl,
                  submitting: _submittingSupplement,
                  onSubmit: () => unawaited(_submitInlineSupplement(ctrl)),
                ),
                const SizedBox(height: 10),
                Row(
                  children: [
                    Expanded(
                      child: (slice.phoneLivePaused || needsTakeover)
                          ? GrassBagIos27ActionButton(
                              label: '交还 AI 继续',
                              icon: CupertinoIcons.sparkles,
                              height: 38,
                              variant: GrassBagIos27ButtonStyle.primary,
                              expanded: true,
                              onTap: () => unawaited(ctrl.handBackPhoneControlToAi()),
                            )
                          : GrassBagIos27ActionButton(
                              label: '暂停 / 接管',
                              icon: CupertinoIcons.pause_fill,
                              height: 38,
                              variant: GrassBagIos27ButtonStyle.secondary,
                              expanded: true,
                              onTap: () => unawaited(ctrl.requestPhoneTakeover()),
                            ),
                    ),
                    const SizedBox(width: 9),
                    Expanded(
                      child: GrassBagIos27ActionButton(
                        label: '结束任务',
                        icon: CupertinoIcons.stop_fill,
                        height: 38,
                        variant: GrassBagIos27ButtonStyle.destructive,
                        expanded: true,
                        onTap: ctrl.triggerEmergencyStop,
                      ),
                    ),
                  ],
                ),
              ] else if (slice.emergencyStopped)
                GrassBagIos27ActionButton(
                  label: '解除急停锁',
                  icon: CupertinoIcons.play_circle_fill,
                  height: 40,
                  variant: GrassBagIos27ButtonStyle.primary,
                  expanded: true,
                  onTap: ctrl.resetEmergencyStop,
                )
              else if (!perms.accessibilityEnabled)
                Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    if (slice.adb.privilegeReady ||
                        perms.adbPrivilegeReady ||
                        slice.adb.writeSecureSettingsGranted ||
                        perms.writeSecureSettingsGranted) ...[
                      GrassBagIos27ActionButton(
                        label: slice.adb.grantAllBusy
                            ? '正在通过 ${slice.adb.activeChannelShortLabel} 一键开启…'
                            : ((slice.adb.privilegeReady || perms.adbPrivilegeReady)
                                ? '一键开启无障碍与全部权限（${slice.adb.activeChannelShortLabel}）'
                                : '一键开启无障碍服务（免连 ADB）'),
                        icon: CupertinoIcons.bolt_fill,
                        height: 40,
                        variant: GrassBagIos27ButtonStyle.primary,
                        loading: slice.adb.grantAllBusy,
                        expanded: true,
                        onTap: ctrl.grantAllSystemPermissionsOneTap,
                      ),
                      const SizedBox(height: 8),
                    ],
                    Row(
                      children: [
                        Expanded(
                          child: GrassBagIos27ActionButton(
                            label: (slice.adb.privilegeReady ||
                                    perms.adbPrivilegeReady ||
                                    slice.adb.writeSecureSettingsGranted ||
                                    perms.writeSecureSettingsGranted)
                                ? (needsRetoggle ? '手动重开无障碍' : '去系统设置')
                                : (needsRetoggle ? '重开无障碍开关' : '去开启无障碍'),
                            icon: CupertinoIcons.hand_draw_fill,
                            height: 38,
                            variant: (slice.adb.privilegeReady ||
                                    perms.adbPrivilegeReady ||
                                    slice.adb.writeSecureSettingsGranted ||
                                    perms.writeSecureSettingsGranted)
                                ? GrassBagIos27ButtonStyle.secondary
                                : GrassBagIos27ButtonStyle.primary,
                            expanded: true,
                            onTap: () => native.openPermissionSettings('accessibility'),
                          ),
                        ),
                        const SizedBox(width: 9),
                        GrassBagIos27ActionButton(
                          label: (slice.adb.shizukuRunning && !slice.adb.shizukuUnhealthy)
                              ? 'Shizuku 一键开'
                              : (slice.adb.wirelessPairingSupported ? 'ADB 开启' : '权限管理'),
                          height: 38,
                          padding: const EdgeInsets.symmetric(horizontal: 14),
                          variant: GrassBagIos27ButtonStyle.secondary,
                          onTap: () {
                            if (slice.adb.shizukuRunning &&
                                !slice.adb.shizukuAuthorized &&
                                !slice.adb.shizukuUnhealthy) {
                              unawaited(ctrl.authorizeViaShizuku());
                            } else {
                              Navigator.of(context).push(
                                GrassBagPageRoute<void>(
                                  builder: (_) => const PermissionsCenterPage(),
                                ),
                              );
                            }
                          },
                        ),
                      ],
                    ),
                  ],
                )
              else
                Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Builder(
                      builder: (_) {
                        final localConnecting = slice.isLocalHost &&
                            !slice.isConnected &&
                            slice.localInitialized &&
                            slice.localEngineState != 'error' &&
                            (slice.connectionPhase == ConnectionPhase.connecting ||
                                slice.connectionPhase == ConnectionPhase.bootstrapping);
                        final localNeedsStart =
                            slice.isLocalHost && !slice.isConnected && !localConnecting;
                        return Row(
                          children: [
                            Expanded(
                              child: GrassBagIos27ActionButton(
                                label: canRunDemo
                                    ? '实操试一试'
                                    : (!slice.isLocalHost
                                        ? '切回本机'
                                        : (localConnecting
                                            ? '本机连接中…'
                                            : (localNeedsStart
                                                ? (slice.localInitialized ? '启动本机引擎' : '部署本机环境')
                                                : '去配置模型'))),
                                icon: canRunDemo
                                    ? CupertinoIcons.play_fill
                                    : (!slice.isLocalHost
                                        ? CupertinoIcons.arrow_2_circlepath
                                        : (localNeedsStart
                                            ? CupertinoIcons.power
                                            : CupertinoIcons.slider_horizontal_3)),
                                height: 38,
                                variant: GrassBagIos27ButtonStyle.primary,
                                expanded: true,
                                loading: localConnecting,
                                enabled: canRunDemo ||
                                    !slice.isLocalHost ||
                                    localNeedsStart ||
                                    slice.isConnected,
                                onTap: canRunDemo
                                    ? () {
                                        ctrl.startNewChat();
                                        Navigator.of(context).popUntil((route) => route.isFirst);
                                        unawaited(
                                          ctrl.sendPrompt(
                                            '请用手机操控打开计算器或时钟确认屏幕画面，操作完成后告诉我结果',
                                          ),
                                        );
                                      }
                                    : (!slice.isLocalHost
                                        ? () => unawaited(ctrl.switchHost('local'))
                                        : (localNeedsStart
                                            ? () => Navigator.of(context).push(
                                                  GrassBagPageRoute<void>(
                                                    builder: (routeCtx) => SettingsPage(
                                                      initialSection: SettingsSection.local,
                                                      onOpenWebUi: () => Navigator.of(routeCtx).push(
                                                        GrassBagPageRoute<void>(
                                                          builder: (_) => const OfficialWebPage(),
                                                        ),
                                                      ),
                                                    ),
                                                  ),
                                                )
                                            : (slice.isConnected
                                                ? () {
                                                    if (widget.onOpenModelSettings != null) {
                                                      widget.onOpenModelSettings!();
                                                      return;
                                                    }
                                                    Navigator.of(context).push(
                                                      GrassBagPageRoute<void>(
                                                        builder: (routeCtx) => SettingsPage(
                                                          initialSection: SettingsSection.model,
                                                          onOpenWebUi: () =>
                                                              Navigator.of(routeCtx).push(
                                                            GrassBagPageRoute<void>(
                                                              builder: (_) =>
                                                                  const OfficialWebPage(),
                                                            ),
                                                          ),
                                                        ),
                                                      ),
                                                    );
                                                  }
                                                : null))),
                              ),
                            ),
                            const SizedBox(width: 9),
                            Expanded(
                              child: GrassBagIos27ActionButton(
                                label: '预览悬浮胶囊',
                                icon: CupertinoIcons.sparkles,
                                height: 38,
                                variant: GrassBagIos27ButtonStyle.secondary,
                                expanded: true,
                                onTap: () => unawaited(ctrl.previewPhoneOverlay(mode: 'interactive')),
                              ),
                            ),
                          ],
                        );
                      },
                    ),
                    if (!canRunDemo) ...[
                      const SizedBox(height: 8),
                      Text(
                        !slice.isLocalHost
                            ? '切回「本机引擎」即可使用自然语言操控。'
                            : (!slice.isConnected
                                ? (slice.localInitialized
                                    ? '本机引擎未连接，点击上方按钮可启动或查看状态。'
                                    : '部署并启动本机运行环境后即可使用自然语言操控。')
                                : '配置可用模型后即可发起自然语言操控。'),
                        style: style.textStyle(fontSize: 11.5, height: 1.35, color: style.textMuted),
                      ),
                    ],
                  ],
                ),
            ],
          ),
        ),

        const SizedBox(height: 16),

        // 2. Capsule, Edge Aurora & Motion Preferences
        _PhoneSectionCard(
          header: '悬浮胶囊与屏幕流光',
          footer: '胶囊默认停靠顶部安全区，随时可呼出键盘补充要求；截屏与点击期间自动避让零遮挡。',
          children: [
            _PhoneSettingRow(
              icon: CupertinoIcons.rays,
              accent: t.isDark ? const Color(0xFF64B5F6) : const Color(0xFF2B7CD3),
              title: '贴圆角屏幕流光',
              subtitle: '按设备物理圆角羽化有机极光，运行/输入/完成态平滑切换',
              trailing: GrassBagGlassSwitch(
                value: slice.phoneShowEdgeAurora,
                tier: slice.glassTier,
                onChanged: (v) => ctrl.setPhoneSetting(showEdgeAurora: v),
              ),
            ),
            _PhoneSettingRow(
              icon: CupertinoIcons.hand_point_right_fill,
              accent: t.isDark ? const Color(0xFF5EEAD4) : const Color(0xFF0E9F8B),
              title: '触控轨迹反馈',
              subtitle: '柔和展示点击波纹、滑动轨迹与文本输入微提示',
              trailing: GrassBagGlassSwitch(
                value: slice.phoneShowGestureFx,
                tier: slice.glassTier,
                onChanged: (v) => ctrl.setPhoneSetting(showGestureFx: v),
              ),
            ),
            _PhoneSettingRow(
              icon: CupertinoIcons.arrow_uturn_left_circle_fill,
              accent: t.primary,
              title: '完成后自动返回',
              subtitle: '手机操控任务结束后自动切回 GrassBag 对话页',
              trailing: GrassBagGlassSwitch(
                value: slice.phoneAutoReturn,
                tier: slice.glassTier,
                onChanged: (v) => ctrl.setPhoneSetting(autoReturn: v),
              ),
            ),
            _PhoneSettingRow(
              icon: CupertinoIcons.wand_stars,
              accent: t.dusk,
              title: '演示胶囊与流光动效',
              subtitle: '体验顶部液态玻璃胶囊、键盘补充输入条与边缘流光',
              showChevron: true,
              onTap: () {
                if (!perms.accessibilityEnabled && !perms.overlayGranted) {
                  ctrl.showToast('请先开启无障碍服务或悬浮窗权限以演示动效', tone: ToastTone.warn);
                  return;
                }
                unawaited(ctrl.previewPhoneOverlay(mode: 'gestures'));
              },
            ),
          ],
        ),

        const SizedBox(height: 16),

        // 3. Isolated Virtual Display
        _PhoneSectionCard(
          header: '后台虚拟屏',
          footer: slice.adb.privilegeReady || perms.adbPrivilegeReady
              ? '已启用焦点隔离：应用在独立虚拟屏运行，支持浮窗监看与随时接管。'
              : '开启 Shizuku 或无线调试配对后可启用系统级焦点隔离。',
          children: [
            _PhoneSettingRow(
              icon: CupertinoIcons.rectangle_on_rectangle_angled,
              accent: slice.virtualDisplayActive
                  ? t.ok
                  : (t.isDark ? const Color(0xFF64D2FF) : const Color(0xFF0A84FF)),
              title: '虚拟屏后台操控',
              badgeLabel: slice.virtualDisplayActive
                  ? (slice.virtualDisplayId > 0 ? '运行中 #${slice.virtualDisplayId}' : '运行中')
                  : null,
              badgeColor: t.ok,
              subtitle: slice.virtualDisplayActive
                  ? (slice.virtualDisplayAppLabel.isNotEmpty
                      ? '正在运行「${slice.virtualDisplayAppLabel}」'
                      : '虚拟屏运行中，不占用主屏')
                  : '在独立虚拟屏执行任务，不打断当前主屏使用',
              trailing: GrassBagGlassSwitch(
                value: slice.phoneVirtualDisplayEnabled,
                tier: slice.glassTier,
                onChanged: (v) => ctrl.setPhoneSetting(virtualDisplayEnabled: v),
              ),
            ),
            _PhoneSettingRow(
              icon: slice.virtualDisplayActive
                  ? CupertinoIcons.xmark_circle_fill
                  : CupertinoIcons.play_rectangle_fill,
              accent: slice.virtualDisplayActive ? t.err : t.primary,
              title: slice.virtualDisplayActive ? '关闭监看浮窗' : '打开监看浮窗',
              subtitle: slice.virtualDisplayActive
                  ? '停止虚拟屏并释放资源'
                  : '查看后台虚拟屏画面并支持点击接管',
              showChevron: true,
              onTap: () {
                if (slice.virtualDisplayActive) {
                  unawaited(ctrl.stopVirtualDisplayMonitor());
                } else {
                  if (!perms.accessibilityEnabled && !perms.overlayGranted) {
                    ctrl.showToast('请先开启无障碍服务或悬浮窗权限以展示监看浮窗', tone: ToastTone.warn);
                    return;
                  }
                  unawaited(ctrl.startVirtualDisplayMonitor());
                }
              },
            ),
          ],
        ),

        const SizedBox(height: 16),

        // 4. SafetyGate Policy & Emergency Stop
        GrassBagNeutralGlassCard(
          borderRadius: 22,
          padding: const EdgeInsets.all(15),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  GrassBagFrostedIconBadge(
                    icon: CupertinoIcons.shield_lefthalf_fill,
                    accent: t.primary,
                    size: 36,
                    iconSize: 17,
                  ),
                  const SizedBox(width: 11),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          '安全护栏',
                          style: style.textStyle(
                            fontSize: 14.5,
                            fontWeight: FontWeight.w600,
                            color: style.text,
                          ),
                        ),
                        Text(
                          '银行、支付、系统设置与密码框始终拦截',
                          style: style.textStyle(fontSize: 11.5, color: style.textMuted),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(width: 8),
                  GrassBagIos27ActionButton(
                    label: '规则详情',
                    height: 32,
                    padding: const EdgeInsets.symmetric(horizontal: 11),
                    variant: GrassBagIos27ButtonStyle.ghost,
                    onTap: () => _showProtectedRulesSheet(context, slice.glassTier),
                  ),
                ],
              ),
              const SizedBox(height: 12),
              GrassBagSegmentedControl(
                labels: const ['每次询问', '本轮允许', '免确认'],
                selectedIndex: polIdx,
                tier: slice.glassTier,
                onSelected: (i) async {
                  final next = policies[i];
                  if (next == 'always' && slice.safetyPolicy != 'always') {
                    final ok = await showGrassBagConfirmDialog(
                      context,
                      title: '切换为「免确认」？',
                      message: '日常应用将免弹窗直接执行；银行、支付、系统设置与密码框仍强制拦截。',
                      confirmLabel: '开启',
                      isDestructive: true,
                    );
                    if (!ok || !context.mounted) return;
                  }
                  ctrl.setSafetyPolicy(next);
                },
              ),
              const SizedBox(height: 8),
              AnimatedSize(
                duration: GrassBagMotion.duration(
                  context,
                  const Duration(milliseconds: 180),
                ),
                curve: Curves.easeOutCubic,
                alignment: Alignment.topLeft,
                child: AnimatedSwitcher(
                  duration: GrassBagMotion.duration(
                    context,
                    const Duration(milliseconds: 180),
                  ),
                  switchInCurve: Curves.easeOutCubic,
                  switchOutCurve: Curves.easeInCubic,
                  layoutBuilder: (currentChild, previousChildren) => Stack(
                    alignment: Alignment.topLeft,
                    children: [
                      for (final prev in previousChildren)
                        Positioned(top: 0, left: 0, right: 0, child: prev),
                      if (currentChild != null) currentChild,
                    ],
                  ),
                  child: polIdx == 2
                      ? Container(
                          key: const ValueKey('policy-desc-always'),
                          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
                          decoration: ShapeDecoration(
                            color: style.warnSoft,
                            shape: RoundedSuperellipseBorder(
                              borderRadius: BorderRadius.circular(11),
                            ),
                          ),
                          child: Row(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Padding(
                                padding: const EdgeInsets.only(top: 1.5),
                                child: Icon(
                                  CupertinoIcons.exclamationmark_triangle_fill,
                                  size: 13.5,
                                  color: style.warn,
                                ),
                              ),
                              const SizedBox(width: 7),
                              Expanded(
                                child: Text(
                                  '日常应用免弹窗执行；银行、支付、系统设置与密码框仍受强制拦截。',
                                  style: style.textStyle(
                                    fontSize: 11.5,
                                    height: 1.38,
                                    fontWeight: FontWeight.w500,
                                    color: style.warn,
                                  ),
                                ),
                              ),
                            ],
                          ),
                        )
                      : Align(
                          key: ValueKey('policy-desc-$polIdx'),
                          alignment: Alignment.centerLeft,
                          child: Text(
                            switch (polIdx) {
                              0 => '每次操作前弹出确认卡，可单步放行或升级为本轮允许。',
                              _ => '确认一次后本轮连续执行；银行、支付与微信敏感操作仍强制确认。',
                            },
                            style: style.textStyle(
                              fontSize: 11.5,
                              height: 1.4,
                              color: style.textMuted,
                            ),
                          ),
                        ),
                ),
              ),
              const SizedBox(height: 10),
              GrassBagListTile(
                contentPadding: EdgeInsets.zero,
                title: const Text('高风险操作确认'),
                subtitle: const Text('发送、删除、支付、卸载前弹出确认卡'),
                trailing: GrassBagGlassSwitch(
                  value: slice.phoneConfirmHighRisk,
                  tier: slice.glassTier,
                  onChanged: (v) async {
                    if (!v && slice.phoneConfirmHighRisk) {
                      final ok = await showGrassBagConfirmDialog(
                        context,
                        title: '关闭高风险操作确认？',
                        message: '发送、删除或卸载等操作将不再弹窗确认，仅保留银行、支付、系统设置与密码框拦截。',
                        confirmLabel: '关闭',
                        isDestructive: true,
                      );
                      if (!ok || !context.mounted) return;
                    }
                    ctrl.setPhoneSetting(confirmHighRisk: v);
                  },
                ),
              ),
              if (!slice.emergencyStopped && !slice.phoneLiveActive) ...[
                const SizedBox(height: 8),
                GrassBagIos27ActionButton(
                  label: '紧急急停锁定',
                  icon: CupertinoIcons.stop_circle_fill,
                  height: 38,
                  variant: GrassBagIos27ButtonStyle.destructive,
                  expanded: true,
                  onTap: () async {
                    final ok = await showGrassBagConfirmDialog(
                      context,
                      title: '锁定手机操控？',
                      message: '锁定后将拦截所有自动操作，直到手动解除；不影响普通对话。',
                      confirmLabel: '锁定',
                      isDestructive: true,
                    );
                    if (ok) {
                      unawaited(ctrl.triggerEmergencyStop());
                    }
                  },
                ),
              ],
            ],
          ),
        ),

        const SizedBox(height: 16),

        // 5. Readiness & System Permissions Checklist
        _PhoneSectionCard(
          header: '权限检查',
          children: [
            _PhoneSettingRow(
              icon: CupertinoIcons.hand_draw_fill,
              accent: perms.accessibilityEnabled
                  ? t.ok
                  : (needsRetoggle ? t.err : t.warn),
              title: '无障碍服务',
              subtitle: perms.accessibilityEnabled
                  ? '运行正常'
                  : (needsRetoggle ? '已开但未绑定，请先关再开' : '必需 · 点击前往开启'),
              trailing: _InlineStatusPill(
                label: perms.accessibilityEnabled
                    ? '运行中'
                    : (needsRetoggle ? '需重开' : '去开启'),
                color: perms.accessibilityEnabled
                    ? t.ok
                    : (needsRetoggle ? t.err : t.warn),
              ),
              onTap: () {
                if (!perms.accessibilityEnabled && !needsRetoggle && perms.sdkInt >= 33) {
                  showRestrictedSettingsGuideSheet(context, slice.glassTier);
                } else {
                  native.openPermissionSettings('accessibility');
                }
              },
            ),
            _PhoneSettingRow(
              icon: CupertinoIcons.layers_alt_fill,
              accent: perms.overlayGranted ? t.ok : t.primary,
              title: '悬浮窗权限',
              subtitle: perms.overlayGranted ? '已授权' : '用于显示液态玻璃胶囊与安全确认卡',
              trailing: _InlineStatusPill(
                label: perms.overlayGranted ? '已授权' : '去开启',
                color: perms.overlayGranted ? t.ok : t.text2,
              ),
              onTap: () => native.openPermissionSettings('overlay'),
            ),
            _PhoneSettingRow(
              icon: CupertinoIcons.battery_100,
              accent: (perms.batteryOptIgnored && !perms.backgroundRestricted) ? t.ok : t.warn,
              title: '忽略电池优化',
              subtitle: perms.backgroundRestricted
                  ? '后台受限，请设为无限制'
                  : (perms.batteryOptIgnored ? '已允许后台保活' : '防止切出应用时断连'),
              trailing: _InlineStatusPill(
                label: perms.backgroundRestricted
                    ? '受限·去解除'
                    : (perms.batteryOptIgnored ? '已允许' : '去设置'),
                color: (perms.batteryOptIgnored && !perms.backgroundRestricted) ? t.ok : t.warn,
              ),
              onTap: () => native.openPermissionSettings(
                (perms.backgroundRestricted || perms.batteryOptIgnored)
                    ? 'oem_keepalive'
                    : 'battery',
              ),
            ),
            _PhoneSettingRow(
              icon: CupertinoIcons.checkmark_shield_fill,
              accent: t.primary,
              title: '权限管理中心',
              subtitle: '已授权 ${perms.grantedCoreCount}/6 项核心权限',
              showChevron: true,
              onTap: () => Navigator.of(context).push(
                GrassBagPageRoute<void>(builder: (_) => const PermissionsCenterPage()),
              ),
            ),
          ],
        ),

        // 6. Readable Audit Timeline (Frameless empty state on open canvas!)
        const SizedBox(height: 16),
        if (slice.safetyAudit.isEmpty) ...[
          Padding(
            padding: const EdgeInsets.only(left: 10, bottom: 4),
            child: Text(
              '最近安全审计记录',
              style: style.textStyle(
                fontSize: 12,
                fontWeight: FontWeight.w600,
                color: style.textMuted,
              ),
            ),
          ),
          const GrassBagFramelessEmptyState(
            icon: CupertinoIcons.doc_text_search,
            title: '暂无审计记录',
            subtitle: '读屏、点击、滑动或安全护栏拦截记录会按时间清晰记录在这里',
            padding: EdgeInsets.symmetric(horizontal: 20, vertical: 24),
          ),
        ] else
          _PhoneSectionCard(
            header: '最近安全审计记录 (${slice.safetyAudit.length})',
            children: [
              for (final entry in visibleAudit) _AuditRowTile(entry: entry),
              if (slice.safetyAudit.length > 5)
                GrassBagListTile(
                  title: SizedBox(
                    width: double.infinity,
                    child: Text(
                      _showAllAudit ? '收起审计记录' : '展开全部 ${slice.safetyAudit.length} 条记录',
                      style: style.textStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w600,
                        color: style.primary,
                      ),
                      textAlign: TextAlign.center,
                    ),
                  ),
                  onTap: () => setState(() => _showAllAudit = !_showAllAudit),
                ),
            ],
          ),
      ],
    );
  }
}

/// Restrained iOS 27 grouped section card built on [GrassBagNeutralGlassCard] with 0.5px hairlines.
class _PhoneSectionCard extends StatelessWidget {
  const _PhoneSectionCard({
    required this.header,
    required this.children,
    this.footer,
  });

  final String header;
  final List<Widget> children;
  final String? footer;

  @override
  Widget build(BuildContext context) {
    final style = GrassBagIos27Style.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(10, 0, 10, 7),
          child: Text(
            header,
            style: style.textStyle(
              fontSize: 12,
              fontWeight: FontWeight.w600,
              letterSpacing: 0.1,
              color: style.textMuted,
            ),
          ),
        ),
        GrassBagNeutralGlassCard(
          borderRadius: 22,
          padding: EdgeInsets.zero,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              for (var i = 0; i < children.length; i++) ...[
                if (i > 0)
                  Padding(
                    padding: const EdgeInsets.only(left: 58),
                    child: Container(
                      height: 0.5,
                      color: style.border,
                    ),
                  ),
                children[i],
              ],
            ],
          ),
        ),
        if (footer != null && footer!.trim().isNotEmpty)
          Padding(
            padding: const EdgeInsets.fromLTRB(10, 6, 10, 0),
            child: Text(
              footer!,
              style: style.textStyle(
                fontSize: 11.5,
                height: 1.4,
                color: style.textMuted,
              ),
            ),
          ),
      ],
    );
  }
}

class _PhoneSettingRow extends StatelessWidget {
  const _PhoneSettingRow({
    required this.icon,
    required this.accent,
    required this.title,
    this.subtitle,
    this.badgeLabel,
    this.badgeColor,
    this.trailing,
    this.showChevron = false,
    this.onTap,
  });

  final IconData icon;
  final Color accent;
  final String title;
  final String? subtitle;
  final String? badgeLabel;
  final Color? badgeColor;
  final Widget? trailing;
  final bool showChevron;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final style = GrassBagIos27Style.of(context);
    final row = Padding(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 11),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          GrassBagFrostedIconBadge(
            icon: icon,
            accent: accent,
            size: 34,
            iconSize: 16,
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Flexible(
                      child: Text(
                        title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: style.textStyle(
                          fontSize: 14,
                          fontWeight: FontWeight.w600,
                          color: style.text,
                        ),
                      ),
                    ),
                    if (badgeLabel != null) ...[
                      const SizedBox(width: 6),
                      _InlineStatusPill(
                        label: badgeLabel!,
                        color: badgeColor ?? accent,
                      ),
                    ],
                  ],
                ),
                if (subtitle != null && subtitle!.isNotEmpty) ...[
                  const SizedBox(height: 2),
                  Text(
                    subtitle!,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: style.textStyle(
                      fontSize: 11.8,
                      height: 1.35,
                      color: style.textMuted,
                    ),
                  ),
                ],
              ],
            ),
          ),
          if (trailing != null) ...[
            const SizedBox(width: 8),
            trailing!,
          ],
          if (showChevron) ...[
            const SizedBox(width: 6),
            Icon(
              CupertinoIcons.chevron_forward,
              size: 14,
              color: style.textMuted.withValues(alpha: 0.72),
            ),
          ],
        ],
      ),
    );
    if (onTap == null) return row;
    return GrassBagSpringTap(
      onTap: onTap!,
      pressedScale: 0.985,
      enablePointerGlow: false,
      child: row,
    );
  }
}

/// Restrained inline status badge with hairline semantic tint (zero nested glass boxes).
class _InlineStatusPill extends StatelessWidget {
  const _InlineStatusPill({
    required this.label,
    required this.color,
    this.pulsing = false,
  });

  final String label;
  final Color color;
  final bool pulsing;

  @override
  Widget build(BuildContext context) {
    final style = GrassBagIos27Style.of(context);
    final fg = style.isDark ? Color.lerp(color, Colors.white, 0.18)! : color;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
      decoration: ShapeDecoration(
        color: color.withValues(alpha: style.isDark ? 0.18 : 0.10),
        shape: StadiumBorder(
          side: BorderSide(
            color: color.withValues(alpha: style.isDark ? 0.28 : 0.18),
            width: 0.5,
          ),
        ),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (pulsing) ...[
            Container(
              width: 6,
              height: 6,
              decoration: BoxDecoration(
                color: fg,
                shape: BoxShape.circle,
              ),
            ),
            const SizedBox(width: 5),
          ],
          Text(
            label,
            style: style.textStyle(
              fontSize: 11,
              fontWeight: FontWeight.w600,
              color: fg,
            ),
          ),
        ],
      ),
    );
  }
}

/// Miniature visual showcase strip showing the v2 Apple Intelligence physical-corner silk edge
/// glow and top-safe-zone real-blur liquid glass capsule (with keyboard supplement button).
class _OverlayLivePreviewStrip extends StatelessWidget {
  const _OverlayLivePreviewStrip({
    required this.glowEnabled,
    required this.isListening,
    required this.isStopped,
    required this.activeAction,
    required this.onPreviewTap,
  });

  final bool glowEnabled;
  final bool isListening;
  final bool isStopped;
  final String activeAction;
  final VoidCallback onPreviewTap;

  @override
  Widget build(BuildContext context) {
    final style = GrassBagIos27Style.of(context);
    final isDark = style.isDark;
    final viewportTop = isDark ? const Color(0xFF0A1018) : const Color(0xFF101724);
    final viewportBottom = isDark ? const Color(0xFF101824) : const Color(0xFF182233);

    return GrassBagSpringTap(
      onTap: onPreviewTap,
      pressedScale: 0.985,
      borderRadius: 20,
      enablePointerGlow: false,
      child: ClipRRect(
        borderRadius: BorderRadius.circular(20),
        child: CustomPaint(
          foregroundPainter: glowEnabled
              ? _MiniEdgeAuroraPainter(
                  isListening: isListening,
                  isStopped: isStopped,
                )
              : null,
          child: Container(
            height: 84,
            decoration: BoxDecoration(
              gradient: LinearGradient(
                begin: Alignment.topCenter,
                end: Alignment.bottomCenter,
                colors: [viewportTop, viewportBottom],
              ),
              borderRadius: BorderRadius.circular(20),
            ),
            padding: const EdgeInsets.fromLTRB(12, 11, 12, 10),
            child: Column(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                // Top-safe-zone translucent smoked Liquid Glass capsule preview
                Center(
                  child: Container(
                    height: 34,
                    padding: const EdgeInsets.fromLTRB(6, 0, 5, 0),
                    decoration: ShapeDecoration(
                      gradient: const LinearGradient(
                        begin: Alignment.topCenter,
                        end: Alignment.bottomCenter,
                        colors: [Color(0xB8182436), Color(0xCC0D1522)],
                      ),
                      shape: StadiumBorder(
                        side: BorderSide(
                          color: Colors.white.withValues(alpha: 0.22),
                          width: 0.65,
                        ),
                      ),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Container(
                          width: 22,
                          height: 22,
                          decoration: BoxDecoration(
                            shape: BoxShape.circle,
                            color: (isStopped
                                    ? const Color(0xFFF47C84)
                                    : (isListening
                                        ? const Color(0xFFF6D396)
                                        : const Color(0xFF8AC7FF)))
                                .withValues(alpha: 0.20),
                          ),
                          alignment: Alignment.center,
                          child: Container(
                            width: 7.5,
                            height: 7.5,
                            decoration: BoxDecoration(
                              shape: BoxShape.circle,
                              color: isStopped
                                  ? const Color(0xFFF47C84)
                                  : (isListening
                                      ? const Color(0xFFF6D396)
                                      : const Color(0xFF8AC7FF)),
                            ),
                          ),
                        ),
                        const SizedBox(width: 7),
                        Flexible(
                          child: Text(
                            activeAction,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: style.textStyle(
                              fontSize: 11.4,
                              fontWeight: FontWeight.w600,
                              color: const Color(0xFFF4F8FC),
                            ),
                          ),
                        ),
                        const SizedBox(width: 8),
                        Container(
                          width: 23,
                          height: 23,
                          decoration: BoxDecoration(
                            shape: BoxShape.circle,
                            color: Colors.white.withValues(alpha: 0.12),
                            border: Border.all(
                              color: Colors.white.withValues(alpha: 0.16),
                              width: 0.5,
                            ),
                          ),
                          child: const Icon(
                            CupertinoIcons.keyboard,
                            size: 11.5,
                            color: Color(0xFFF4F8FC),
                          ),
                        ),
                        const SizedBox(width: 4),
                        Container(
                          width: 23,
                          height: 23,
                          decoration: BoxDecoration(
                            shape: BoxShape.circle,
                            color: const Color(0xFFF47C84).withValues(alpha: 0.22),
                            border: Border.all(
                              color: const Color(0xFFF47C84).withValues(alpha: 0.36),
                              width: 0.5,
                            ),
                          ),
                          child: const Icon(
                            CupertinoIcons.stop_fill,
                            size: 9.5,
                            color: Color(0xFFF47C84),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
                // Bottom hint row
                Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    Text(
                      glowEnabled
                          ? '贴物理圆角液态丝光 · 真实背景模糊悬浮胶囊 · 轻点预览'
                          : '已关闭边缘流光 · 顶部硬件模糊液态玻璃胶囊已就绪',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: style.textStyle(
                        fontSize: 10.5,
                        color: const Color(0xFFA3B4C8),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _MiniEdgeAuroraPainter extends CustomPainter {
  const _MiniEdgeAuroraPainter({
    required this.isListening,
    required this.isStopped,
  });

  final bool isListening;
  final bool isStopped;

  @override
  void paint(Canvas canvas, Size size) {
    final rect = Offset.zero & size;
    final rrect = RRect.fromRectAndRadius(rect.deflate(1.0), const Radius.circular(19.0));
    final colors = isStopped
        ? const [
            Color(0x40F48B82),
            Color(0xE8F59B7E),
            Color(0xFFFFF0EE),
            Color(0xDCF47C84),
            Color(0x44F59B7E),
            Color(0xE0F8B4A8),
            Color(0x40F48B82),
          ]
        : (isListening
            ? const [
                Color(0x40F4D098),
                Color(0xE8F6D396),
                Color(0xFFFFFAF0),
                Color(0xDCF0B98C),
                Color(0x44F7DFBE),
                Color(0xE4F9E3BA),
                Color(0x40F4D098),
              ]
            : const [
                Color(0x4488C8FF),
                Color(0xEB8AC7FF),
                Color(0xFFF6FAFF),
                Color(0xD8B4A6FF),
                Color(0x469AD4FF),
                Color(0xE47CE8DC),
                Color(0x4488C8FF),
              ]);
    final shader = SweepGradient(
      colors: colors,
      stops: const [0.0, 0.16, 0.30, 0.50, 0.66, 0.84, 1.0],
      transform: const GradientRotation(math.pi * 0.15),
    ).createShader(rect);

    canvas.save();
    canvas.clipRRect(RRect.fromRectAndRadius(rect, const Radius.circular(20)));

    // Tight delicate inner feather (never muddies center preview)
    final innerPaint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 6.5
      ..shader = shader
      ..color = Colors.white.withValues(alpha: 0.18)
      ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 4.5);
    canvas.drawRRect(rrect, innerPaint);

    // Razor-fine crystalline outer silk filament
    final rimPaint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.9
      ..shader = shader
      ..color = Colors.white.withValues(alpha: 0.88);
    canvas.drawRRect(rrect, rimPaint);

    canvas.restore();
  }

  @override
  bool shouldRepaint(covariant _MiniEdgeAuroraPainter oldDelegate) =>
      oldDelegate.isListening != isListening || oldDelegate.isStopped != isStopped;
}

/// Compact single-line inline supplement instruction bar shown inside PhoneControlView when
/// a phone-control task is actively running.
class _InlineSupplementBar extends StatelessWidget {
  const _InlineSupplementBar({
    required this.controller,
    required this.submitting,
    required this.onSubmit,
  });

  final TextEditingController controller;
  final bool submitting;
  final VoidCallback onSubmit;

  @override
  Widget build(BuildContext context) {
    final style = GrassBagIos27Style.of(context);
    return Container(
      padding: const EdgeInsets.fromLTRB(12, 4, 5, 4),
      decoration: ShapeDecoration(
        color: style.isDark
            ? Colors.white.withValues(alpha: 0.07)
            : Colors.black.withValues(alpha: 0.04),
        shape: StadiumBorder(
          side: BorderSide(color: style.border, width: 0.5),
        ),
      ),
      child: Row(
        children: [
          Icon(
            CupertinoIcons.keyboard,
            size: 15,
            color: style.textMuted,
          ),
          const SizedBox(width: 8),
          Expanded(
            child: CupertinoTextField(
              controller: controller,
              placeholder: '随时补充要求或纠正下一步…',
              placeholderStyle: style.textStyle(fontSize: 12.8, color: style.textMuted),
              style: style.textStyle(fontSize: 13, color: style.text),
              decoration: null,
              padding: const EdgeInsets.symmetric(vertical: 7),
              textInputAction: TextInputAction.send,
              onSubmitted: (_) => onSubmit(),
            ),
          ),
          const SizedBox(width: 6),
          GrassBagIos27ActionButton(
            label: '发送',
            icon: CupertinoIcons.arrow_up,
            height: 32,
            padding: const EdgeInsets.symmetric(horizontal: 11),
            variant: GrassBagIos27ButtonStyle.primary,
            loading: submitting,
            onTap: onSubmit,
          ),
        ],
      ),
    );
  }
}

class _AuditRowTile extends StatelessWidget {
  const _AuditRowTile({required this.entry});

  final Map<String, dynamic> entry;

  static (IconData, String) _describeTool(String tool) {
    return switch (tool) {
      'phone_batch' => (CupertinoIcons.bolt_horizontal_circle_fill, '连续批量操控'),
      'phone_scroll' => (CupertinoIcons.arrow_up_arrow_down_circle, '智能滚动屏幕'),
      'phone_virtual_display' => (CupertinoIcons.rectangle_on_rectangle_angled, '后台虚拟屏'),
      'phone_tap' => (CupertinoIcons.hand_point_right_fill, '点击屏幕元素'),
      'phone_long_press' => (CupertinoIcons.hand_draw_fill, '长按屏幕元素'),
      'phone_swipe' => (CupertinoIcons.arrow_up_arrow_down, '滑动屏幕'),
      'phone_type' => (CupertinoIcons.keyboard, '输入文本'),
      'phone_open' => (CupertinoIcons.app_badge, '打开应用或链接'),
      'phone_screen' => (CupertinoIcons.viewfinder, '读取屏幕界面'),
      'phone_screenshot' => (CupertinoIcons.camera_viewfinder, '截取当前屏幕'),
      'phone_apps' => (CupertinoIcons.square_grid_2x2, '查询已安装应用'),
      'phone_key' => (CupertinoIcons.return_icon, '执行系统导航键'),
      'phone_intent' => (CupertinoIcons.bolt_fill, '调用系统快捷动作'),
      'phone_wait' => (CupertinoIcons.clock, '等待界面稳定'),
      'phone_handoff' => (CupertinoIcons.person_crop_circle_badge_checkmark, '安全交由人工操作'),
      'phone_return_app' => (CupertinoIcons.arrow_uturn_left_circle, '返回 GrassBag'),
      'emergency_stop' => (CupertinoIcons.stop_circle_fill, '触发紧急急停'),
      'confirm' => (CupertinoIcons.checkmark_shield, '本轮操作授权'),
      'policy' => (CupertinoIcons.slider_horizontal_3, '更新安全策略'),
      _ => (CupertinoIcons.device_phone_portrait, tool),
    };
  }

  static String _formatReason(String reason) {
    if (reason.startsWith('allowed:safe_tool')) return '安全只读/导航动作';
    if (reason.startsWith('allowed:full_access')) return '完全权限模式放行';
    if (reason.startsWith('allowed:turn_granted')) return '本轮允许放行';
    if (reason.startsWith('allowed:native_overlay_once')) return '悬浮确认卡单次允许';
    if (reason.startsWith('allowed:policy_always')) return '免确认策略放行';
    if (reason.startsWith('allowed:scroll')) return '常规滑动放行';
    if (reason.contains('blocked_sensitive_package')) return '硬安全拦截：金融/受保护应用';
    if (reason.contains('blocked_sensitive_input_field')) return '硬安全拦截：密码/验证码框';
    if (reason.contains('blocked_system_settings_write')) return '硬安全拦截：系统设置只读';
    if (reason.contains('user_cancelled')) return '用户手动取消';
    if (reason.contains('emergency_stop')) return '急停保护阻断';
    if (reason.contains('confirm_timeout')) return '确认卡片超时未响应';
    if (reason.contains('policy_updated')) return '策略已更新';
    if (reason.contains('user_granted_turn_allow')) return '用户授予本轮允许';
    return reason;
  }

  static String _formatTime(dynamic rawTs) {
    final ms = (rawTs as num?)?.toInt();
    if (ms == null || ms <= 0) return '';
    final diff = DateTime.now().difference(DateTime.fromMillisecondsSinceEpoch(ms));
    if (diff.inSeconds < 60) return '刚刚';
    if (diff.inMinutes < 60) return '${diff.inMinutes}分钟前';
    if (diff.inHours < 24) return '${diff.inHours}小时前';
    return '${diff.inDays}天前';
  }

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final tool = entry['tool']?.toString() ?? 'tool';
    final target = entry['target']?.toString() ?? '';
    final reason = entry['reason']?.toString() ?? '';
    final allowed = entry['allowed'] == true;
    final (icon, label) = _describeTool(tool);
    final timeStr = _formatTime(entry['ts']);
    final subParts = <String>[
      _formatReason(reason),
      if (target.isNotEmpty && target != 'screen' && target != '-' && target != 'all') target,
      if (timeStr.isNotEmpty) timeStr,
    ];

    return _PhoneSettingRow(
      icon: icon,
      accent: allowed ? t.primary : t.err,
      title: label,
      subtitle: subParts.join(' · '),
      trailing: _InlineStatusPill(
        label: allowed ? '放行' : '拦截',
        color: allowed ? t.ok : t.err,
      ),
      showChevron: true,
      onTap: () {
        showGrassBagSheet<void>(
          context,
          title: label,
          subtitle: [allowed ? '已放行' : '已拦截', if (timeStr.isNotEmpty) timeStr].join(' · '),
          icon: icon,
          iconColor: allowed ? t.primary : t.err,
          bodyBuilder: (sheetCtx) {
            final st = GrassBagTokens.of(sheetCtx);
            return GrassBagNeutralGlassCard(
              borderRadius: 16,
              padding: const EdgeInsets.all(14),
              child: SelectableText(
                [
                  '工具：$tool',
                  '决策：${_formatReason(reason)}',
                  if (target.isNotEmpty && target != '-') '目标：$target',
                  if (reason.isNotEmpty) '原始标记：$reason',
                ].join('\n'),
                contextMenuBuilder: buildGrassBagEditableContextMenu,
                style: TextStyle(fontFamily: 'monospace', fontSize: 12, height: 1.55, color: st.text),
              ),
            );
          },
        );
      },
    );
  }
}
