import 'package:flutter/cupertino.dart';
import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/material.dart' show Colors, Tooltip;
import 'package:flutter/rendering.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:liquid_glass_widgets/liquid_glass_widgets.dart';

import '../../services/native_bridge.dart';
import '../../state/app_state.dart';
import '../../theme/grassbag_glass.dart';
import '../../theme/grassbag_mascot.dart';
import '../../theme/grassbag_theme.dart';
import '../common/grassbag_sheets.dart';
import '../web/deepseek_signin_page.dart';

/// Flagship Apple iOS 26 Empty New Chat Screen:
/// - Floating cute GrassBag mascot silhouette (zero clunky box!)
/// - Light-weight 28pt time greeting + quiet subtitle (fixed typography; pure-GPU scale on IME!)
/// - Crystal Liquid Glass floating Workspace capsule
/// - Whisper-light borderless SetupItem row (Preset + 4-Tier Permission)
/// - 2×2 continuous superellipse frosted Suggestion cards with staggered GPU exit/bloom choreography
/// - Interactive rotating tip line (exits first on keyboard rise, blooms last on dismiss)
class ChatEmptyState extends ConsumerWidget {
  const ChatEmptyState({
    super.key,
    required this.onSuggestionTap,
    this.onPrefillSuggestion,
    this.onOpenModelSettings,
    this.onOpenHostSettings,
    this.onOpenDiagnostics,
    this.keyboardOpen = false,
    this.keyboardProgress = 0.0,
    this.keyboardProgressListenable,
    this.onHeroHeightChanged,
    this.onDeckHeightChanged,
  });

  final ValueChanged<String> onSuggestionTap;
  final ValueChanged<String>? onPrefillSuggestion;
  final VoidCallback? onOpenModelSettings;
  final VoidCallback? onOpenHostSettings;
  final VoidCallback? onOpenDiagnostics;
  final bool keyboardOpen;

  /// Smooth continuous keyboard-elevation progress `0.0` (closed) → `1.0` (open).
  /// Used when [keyboardProgressListenable] is not supplied (e.g., standalone / tests).
  final double keyboardProgress;

  /// Optional 120Hz spring-driven progress listenable so IME choreography updates
  /// pure GPU transforms & opacities with ZERO full-widget rebuilds or layout jitter!
  final ValueListenable<double>? keyboardProgressListenable;

  /// Reports resting hero section height (above suggestion deck) to the parent stage
  /// for mathematically monotonic vertical centering with zero down-then-up bounce.
  final ValueChanged<double>? onHeroHeightChanged;

  /// Reports resting suggestion deck + tip height to the parent stage.
  final ValueChanged<double>? onDeckHeightChanged;

  String _timeGreeting() {
    final h = DateTime.now().hour;
    if (h >= 5 && h < 11) return '上午好';
    if (h >= 11 && h < 13) return '中午好';
    if (h >= 13 && h < 18) return '下午好';
    if (h >= 18 && h < 23) return '晚上好';
    return '夜深了';
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    // Narrow selector prevents engine_log / toast / background updates from rebuilding
    // the empty-state canvas or interrupting IME animations.
    final state = ref.watch(
      appProvider.select(
        (s) => (
          hostId: s.activeHostId,
          hostIsLocal: s.activeHost.isLocal,
          hostName: s.activeHost.name,
          hostNeedsAuth: s.activeHost.needsAuth,
          hostLastError: s.activeHost.lastError,
          hostLastErrorCode: s.activeHost.lastErrorCode,
          activePermission: s.activePermission,
          activePreset: s.activePreset,
          activeWorkspace: s.activeWorkspaceDisplayName,
          connectionPhase: s.connectionPhase,
          isDshConnected: s.isDshConnected,
          hydratingDomains: s.hydratingDomains,
          hasAvailableModels: s.hasAvailableModels,
          routableProvidersCount: s.routableProviders.length,
          glassTier: s.glassTier,
          isActiveHostDesktop: s.isActiveHostDesktop,
          tipIndex: s.tipIndex,
          nativeRuntimeStatus: s.nativeRuntimeStatus,
          nativeStatusHydrated: s.nativeStatusHydrated,
          runtimeProgressPct: s.runtimeProgressPct,
          runtimeProgressMsg: s.runtimeProgressMsg,
          runtimeProgressCanCancel: s.runtimeProgressCanCancel,
          isTemporaryChat: s.isTemporaryChat,
        ),
      ),
    );
    final ctrl = ref.read(appProvider.notifier);
    final t = GrassBagTokens.of(context);
    final perm = state.activePermission;
    final tip = kEmptyTips[state.tipIndex % kEmptyTips.length];
    final rt = state.nativeRuntimeStatus;
    final isAndroidNative = GrassBagNativeBridge.instance.isAndroidNative;
    final isHostTransientConnecting = state.connectionPhase == ConnectionPhase.connecting ||
        state.connectionPhase == ConnectionPhase.reconnecting ||
        state.connectionPhase == ConnectionPhase.bootstrapping;
    // When an initialized Android local container is simply waking up / connecting in the
    // background (no error, no active bundle extraction), keep the 4 starter cards steady in
    // their final layout instead of popping a large runtime banner in and out right after launch!
    final isLocalTransientBooting = rt.initialized &&
        rt.engineState != 'error' &&
        state.connectionPhase != ConnectionPhase.error &&
        !(state.runtimeProgressPct > 0 && state.runtimeProgressPct < 100) &&
        (rt.engineState == 'starting' || isHostTransientConnecting);
    final showLocalContainerBanner = isAndroidNative &&
        state.hostIsLocal &&
        state.nativeStatusHydrated &&
        !isLocalTransientBooting &&
        (!rt.engineRunning ||
            (state.runtimeProgressPct > 0 && state.runtimeProgressPct < 100) ||
            state.connectionPhase == ConnectionPhase.error);
    final showRemoteStatusBanner = !state.hostIsLocal &&
        !state.isDshConnected &&
        !isHostTransientConnecting;
    final isIosOrIpad = GrassBagAppleNativeUi.isIosOrIpad;
    final showLocalDesktopErrorBanner = !isAndroidNative &&
        state.hostIsLocal &&
        !state.isDshConnected &&
        !isHostTransientConnecting &&
        (isIosOrIpad ||
            GrassBagAppleNativeUi.isMacOs ||
            state.connectionPhase == ConnectionPhase.error);
    final showNoModelOnboarding = !showLocalContainerBanner &&
        !showRemoteStatusBanner &&
        !showLocalDesktopErrorBanner &&
        state.isDshConnected &&
        state.connectionPhase == ConnectionPhase.connected &&
        !state.hydratingDomains &&
        !state.hasAvailableModels;

    final isDesktopHost = state.isActiveHostDesktop;
    final suggestions = state.isTemporaryChat
        ? [
            (
              CupertinoIcons.eye_slash_fill,
              '无痕草拟文案',
              '敏感内容阅后即焚',
              t.dusk,
              '帮我润色或起草一段敏感邮件与沟通要点，无需保留任何记录',
              true,
            ),
            (
              CupertinoIcons.chevron_left_slash_chevron_right,
              '快速验证代码',
              '在隔离沙箱试跑片段',
              t.primary,
              '在临时沙箱里写一段脚本验证算法逻辑并输出结果，关闭后自动销毁',
              true,
            ),
            (
              CupertinoIcons.exclamationmark_triangle_fill,
              '排查报错堆栈',
              '粘贴日志定位根因',
              t.warn,
              '帮我分析下面这段报错日志与调用栈的根本原因，并给出最小修复方案：\n',
              true,
            ),
            (
              CupertinoIcons.lightbulb_fill,
              '临时头脑风暴',
              '不留历史的快速问答',
              t.ok,
              '针对以下问题给我 3 个简洁可落地的方案对比与取舍建议：\n',
              true,
            ),
          ]
        : [
            (
              CupertinoIcons.folder_fill,
              '看看工作区',
              state.activeWorkspace.isNotEmpty ? '查看目录结构与改动' : '浏览当前目录与文件',
              t.ok,
              '帮我查看当前工作区的目录结构与最近文件改动概览',
              false,
            ),
            state.activeWorkspace.isNotEmpty
                ? (
                    CupertinoIcons.chevron_left_slash_chevron_right,
                    '跑一遍测试',
                    '定位并修复失败项',
                    t.dusk,
                    '运行当前项目的测试或静态检查，定位问题并给出修复方案',
                    false,
                  )
                : (
                    CupertinoIcons.lightbulb_fill,
                    '快速解答疑问',
                    '代码、架构与日常提问',
                    t.dusk,
                    '帮我清晰解答以下技术或日常问题，并给出可直接使用的示例：\n',
                    true,
                  ),
            if (isDesktopHost || !isAndroidNative)
              state.activeWorkspace.isNotEmpty
                  ? (
                      CupertinoIcons.arrow_branch,
                      '梳理 Git 改动',
                      '总结未提交变更风险',
                      t.warn,
                      '检查当前工作区的 git 状态与最近提交，总结核心变更与潜在风险',
                      false,
                    )
                  : (
                      CupertinoIcons.exclamationmark_triangle_fill,
                      '排查报错日志',
                      '粘贴异常快速定位根因',
                      t.warn,
                      '帮我分析下面这段报错信息或异常现象的根本原因，并给出修复步骤：\n',
                      true,
                    )
            else
              (
                CupertinoIcons.tray_full_fill,
                '整理手机文件',
                '归类或清理下载目录',
                t.warn,
                '帮我查看手机下载目录的大文件，并按类型给出清理或压缩建议',
                false,
              ),
            if (isAndroidNative && state.hostIsLocal)
              (
                CupertinoIcons.device_phone_portrait,
                '操控手机',
                '填入指令按需修改',
                t.primary,
                '帮我打开系统设置，查看当前网络与电量状态后返回 GrassBag',
                true,
              )
            else
              (
                CupertinoIcons.doc_text_fill,
                '整理项目文档',
                '梳理架构与接口说明',
                t.primary,
                '阅读当前项目核心模块并整理一份清晰的架构与使用说明文档',
                false,
              ),
          ];
    void handleStarterTap(int i) {
      final item = suggestions[i];
      // Uniformly prefill the composer so the user always sees the instruction, active workspace,
      // and target host before deciding to send (never auto-sending some cards silently!).
      if (onPrefillSuggestion != null) {
        onPrefillSuggestion!(item.$5);
      } else {
        onSuggestionTap(item.$5);
      }
    }

    final fallbackProgress =
        (keyboardOpen ? 1.0 : keyboardProgress).clamp(0.0, 1.0);
    final listenable = keyboardProgressListenable;

    Widget buildHeroHeader() {
      final accentColor = state.isTemporaryChat ? t.dusk : t.primary;
      final mascot = RepaintBoundary(
        child: SizedBox(
          width: 64,
          height: 64,
          child: Stack(
            clipBehavior: Clip.none,
            alignment: Alignment.center,
            children: [
              // Subtle ambient aura medallion + delicate Fresnel ring for flagship depth
              Container(
                width: 62,
                height: 62,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  gradient: RadialGradient(
                    colors: [
                      accentColor.withValues(alpha: t.isDark ? 0.22 : 0.13),
                      accentColor.withValues(alpha: t.isDark ? 0.06 : 0.03),
                      accentColor.withValues(alpha: 0.0),
                    ],
                    stops: const [0.0, 0.68, 1.0],
                  ),
                  border: Border.all(
                    color: accentColor.withValues(alpha: t.isDark ? 0.22 : 0.14),
                    width: 0.6,
                  ),
                ),
              ),
              const _FloatingMascot(size: 46),
              if (state.isTemporaryChat)
                Positioned(
                  right: 0,
                  bottom: 0,
                  child: Container(
                    width: 20,
                    height: 20,
                    decoration: BoxDecoration(
                      color: t.dusk,
                      shape: BoxShape.circle,
                      border: Border.all(color: t.bgTop, width: 1.8),
                    ),
                    alignment: Alignment.center,
                    child: const Icon(
                      CupertinoIcons.eye_slash_fill,
                      size: 10.5,
                      color: Colors.white,
                    ),
                  ),
                ),
            ],
          ),
        ),
      );
      final greetingBlock = RepaintBoundary(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.center,
          children: [
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Container(
                  width: 5.0,
                  height: 5.0,
                  decoration: BoxDecoration(
                    color: state.isTemporaryChat
                        ? t.dusk
                        : (state.hostIsLocal ? t.primary : t.ok),
                    shape: BoxShape.circle,
                  ),
                ),
                const SizedBox(width: 6.0),
                Text(
                  state.isTemporaryChat ? '无痕沙箱模式' : _timeGreeting(),
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    fontSize: 12.5,
                    fontWeight: state.isTemporaryChat ? FontWeight.w600 : FontWeight.w500,
                    letterSpacing: 0.3,
                    color: state.isTemporaryChat ? t.dusk : t.text2,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 5.0),
            Text(
              state.isTemporaryChat ? '临时聊天' : '今天想做点什么？',
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: 24.5,
                fontWeight: FontWeight.w600,
                letterSpacing: -0.55,
                height: 1.22,
                color: t.text,
              ),
            ),
            if (state.isTemporaryChat)
              Padding(
                padding: const EdgeInsets.only(top: 5.0),
                child: Text(
                  '不进历史，关闭后清理临时文件。模型服务商可能保留请求',
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    fontSize: 12.5,
                    height: 1.32,
                    color: t.dusk,
                    fontWeight: FontWeight.w500,
                  ),
                ),
              ),
            const SizedBox(height: 16.0),
          ],
        ),
      );
      return _KbProgressBuilder(
        listenable: listenable,
        fallback: fallbackProgress,
        builder: (_, p, __) {
          // Pure GPU scale & parallax tuck phase-locked 1:1 to `_openProgressNotifier`
          // (no double-easing over OS/spring curve -> symmetric open & dismiss!).
          return Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Transform.translate(
                offset: Offset(0, 4.0 * p),
                child: Transform.scale(
                  scale: 1.0 - 0.14 * p,
                  alignment: Alignment.bottomCenter,
                  child: mascot,
                ),
              ),
              const SizedBox(height: 11.0),
              Transform.translate(
                offset: Offset(0, -2.0 * p),
                child: Transform.scale(
                  scale: 1.0 - 0.08 * p,
                  alignment: Alignment.topCenter,
                  child: greetingBlock,
                ),
              ),
            ],
          );
        },
      );
    }

    // Hoist static workspace capsule + setup row OUTSIDE _KbProgressBuilder so 120Hz
    // IME spring ticks only translate a cached layer instead of rebuilding widgets!
    // Uses crisp Layer-1 Fresnel surface (zero BackdropFilter inside SingleChildScrollView + FadeTransition!).
    final staticWorkspaceAndSetup = Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        GrassBagGlassPillButton(
          tier: state.glassTier,
          height: 38,
          padding: const EdgeInsets.symmetric(horizontal: 15),
          onTap: state.isTemporaryChat
              ? () => ctrl.exitTemporaryChat()
              : () => (state.activeWorkspace.isEmpty &&
                      (isHostTransientConnecting || state.hydratingDomains))
                  ? showHostQuickSheet(context, ref)
                  : showWorkspaceSheet(context, ref),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (state.isTemporaryChat) ...[
                Icon(CupertinoIcons.eye_slash_fill, size: 14.5, color: t.dusk),
                const SizedBox(width: 7),
              ] else if (isLocalTransientBooting ||
                  (isHostTransientConnecting && state.activeWorkspace.isNotEmpty)) ...[
                GrassBagStatusDot(color: t.primary, pulsing: true, size: 7),
                const SizedBox(width: 7),
              ] else ...[
                Icon(CupertinoIcons.folder_fill, size: 14.5, color: t.primary),
                const SizedBox(width: 7),
              ],
              Flexible(
                child: Text(
                  state.isTemporaryChat
                      ? '独立临时沙箱目录 · 点击退出无痕'
                      : (state.activeWorkspace.isEmpty
                          ? ((isLocalTransientBooting ||
                                  isHostTransientConnecting ||
                                  state.hydratingDomains)
                              ? (state.hostIsLocal ? '正在连接本机 DSH…' : '正在连接「${state.hostName}」…')
                              : '选择工作区')
                          : '在「${state.activeWorkspace}」中${state.hostIsLocal ? '' : ' · ${state.hostName}'}'),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w500,
                    letterSpacing: -0.15,
                    color: state.isTemporaryChat ? t.dusk : t.text,
                  ),
                ),
              ),
              const SizedBox(width: 4),
              Icon(
                state.isTemporaryChat ? CupertinoIcons.xmark_circle_fill : CupertinoIcons.chevron_down,
                size: state.isTemporaryChat ? 13.5 : 11.5,
                color: state.isTemporaryChat ? t.dusk.withValues(alpha: 0.8) : t.text3,
              ),
            ],
          ),
        ),
        const SizedBox(height: 10),

        // Unified single-line segmented metadata capsule (Preset · 4-Tier Permission · Temporary Chat)
        // Eliminates awkward 2-row orphan chip wrapping on 360–390dp phones while staying dead-centered!
        FittedBox(
          fit: BoxFit.scaleDown,
          child: GrassBagFresnelGlassSurface(
            isPill: true,
            innerWell: true,
            padding: const EdgeInsets.all(3),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                _SetupItem(
                  icon: CupertinoIcons.compass,
                  label: state.activePreset.name,
                  onTap: () => showPresetSheet(context, ref),
                ),
                Container(
                  width: 0.6,
                  height: 14,
                  margin: const EdgeInsets.symmetric(horizontal: 5),
                  color: t.sep,
                ),
                _SetupItem(
                  icon: perm.risky
                      ? CupertinoIcons.exclamationmark_shield_fill
                      : CupertinoIcons.shield,
                  label: perm.name,
                  warnTone: perm.risky,
                  onTap: () => showPermissionSheet(context, ref),
                ),
                Container(
                  width: 0.6,
                  height: 14,
                  margin: const EdgeInsets.symmetric(horizontal: 5),
                  color: t.sep,
                ),
                _SetupItem(
                  key: const ValueKey('empty-temp-chat-toggle'),
                  icon: state.isTemporaryChat
                      ? CupertinoIcons.eye_slash_fill
                      : CupertinoIcons.eye_slash,
                  label: state.isTemporaryChat ? '临时聊天已开启' : '临时聊天',
                  activeTone: state.isTemporaryChat,
                  showChevron: false,
                  onTap: () => ctrl.toggleTemporaryChatMode(),
                ),
              ],
            ),
          ),
        ),
      ],
    );

    final heroControls = Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        buildHeroHeader(),

        // Luminous translucent workspace capsule (vector-composited so scrolling inside
        // _KeyboardAwareEmptyStage stays 100% 120fps with zero scrolling Impeller shaders!)
        _KbProgressBuilder(
          listenable: listenable,
          fallback: fallbackProgress,
          child: RepaintBoundary(child: staticWorkspaceAndSetup),
          builder: (_, p, child) {
            return Transform.translate(
              offset: Offset(0, -7.0 * p),
              child: child,
            );
          },
        ),
      ],
    );

    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 560),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            _MeasureBoxHeight(
              onHeightChanged: onHeroHeightChanged,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  // The IME can leave less than one hero-height above the dock.
                  // Keep the one actionable local status ahead of decoration in
                  // both layouts: never move a button under the user's finger.
                  if (showLocalContainerBanner) ...[
                    _LocalRuntimeBanner(
                      rt: rt,
                      progressPct: state.runtimeProgressPct,
                      progressMsg: state.runtimeProgressMsg,
                      canCancel: state.runtimeProgressCanCancel,
                      isConnecting: isHostTransientConnecting,
                      hasConnectionError: state.connectionPhase == ConnectionPhase.error,
                      fallbackError: state.hostLastError,
                      tier: state.glassTier,
                      onOpenDiagnostics: onOpenDiagnostics,
                    ),
                    const SizedBox(height: 20),
                  ],
                  heroControls,
            if (showRemoteStatusBanner) ...[
              const SizedBox(height: 14),
              _RemoteEmptyStatusBanner(
                hostName: state.hostName,
                needsAuth: state.hostNeedsAuth || state.connectionPhase == ConnectionPhase.needsAuth,
                isTls: state.hostLastErrorCode == 'tls_cert',
                tier: state.glassTier,
                onPrimaryTap: () {
                  final activeHost = ref.read(appProvider).activeHost;
                  if (state.hostNeedsAuth || state.connectionPhase == ConnectionPhase.needsAuth) {
                    showRemoteHostAuthSheet(context, ref, activeHost);
                  } else if (state.hostLastErrorCode == 'tls_cert') {
                    ctrl.setHostAllowBadCertificates(state.hostId, true);
                  } else {
                    ctrl.probeAndRefreshHost(state.hostId);
                  }
                },
                onSecondaryTap: () {
                  final isNeedsAuth =
                      state.hostNeedsAuth || state.connectionPhase == ConnectionPhase.needsAuth;
                  if (isNeedsAuth) {
                    showHostQuickSheet(
                      context,
                      ref,
                      onOpenHostSettings: onOpenHostSettings,
                    );
                  } else if (onOpenHostSettings != null) {
                    onOpenHostSettings!();
                  } else {
                    showHostQuickSheet(context, ref);
                  }
                },
              ),
            ] else if (showLocalDesktopErrorBanner) ...[
              const SizedBox(height: 14),
              Builder(
                builder: (bannerCtx) {
                  final localNeedsAuth = GrassBagAppleNativeUi.isMacOs &&
                      (state.hostNeedsAuth || state.connectionPhase == ConnectionPhase.needsAuth);
                  return GrassBagCard(
                    borderRadius: 22,
                    padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
                    child: Row(
                      children: [
                        GrassBagSquircleIcon(
                          icon: isIosOrIpad
                              ? CupertinoIcons.desktopcomputer
                              : (localNeedsAuth
                                  ? CupertinoIcons.lock_shield_fill
                                  : CupertinoIcons.wifi_exclamationmark),
                          color: (isIosOrIpad || localNeedsAuth) ? t.primary : t.warn,
                          size: 34,
                          iconSize: 16,
                        ),
                        const SizedBox(width: 11),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                isIosOrIpad
                                    ? '尚未连接远程电脑主机'
                                    : (localNeedsAuth
                                        ? '已发现本机 DSH Desktop · 待授权'
                                        : (GrassBagAppleNativeUi.isMacOs
                                            ? '未检测到本机 Mac DSH 服务'
                                            : '未连接到本机 DSH 服务')),
                                style: TextStyle(
                                  fontSize: 13.5,
                                  fontWeight: FontWeight.w600,
                                  color: t.text,
                                ),
                              ),
                              const SizedBox(height: 2),
                              Text(
                                isIosOrIpad
                                    ? '扫码或粘贴电脑端连接链接，即可连接 Mac / Windows / Linux'
                                    : (localNeedsAuth
                                        ? '粘贴 DSH Desktop 连接令牌或网页授权一次后即可自动免密连接'
                                        : '请先启动 DSH Desktop 或 dsh web，或切换至其他远程主机'),
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(fontSize: 11.5, height: 1.35, color: t.text3),
                              ),
                            ],
                          ),
                        ),
                        const SizedBox(width: 8),
                        GrassBagPrimaryGlassButton(
                          label: isIosOrIpad
                              ? '连接电脑'
                              : (localNeedsAuth ? '授权连接' : '探测连接'),
                          height: 32,
                          padding: const EdgeInsets.symmetric(horizontal: 12),
                          tier: state.glassTier,
                          insideGlass: true,
                          onTap: isIosOrIpad
                              ? () => showHostQuickSheet(
                                    context,
                                    ref,
                                    onOpenHostSettings: onOpenHostSettings,
                                  )
                              : (localNeedsAuth
                                  ? () => showRemoteHostAuthSheet(
                                        context,
                                        ref,
                                        ref.read(appProvider).activeHost,
                                      )
                                  : () => ctrl.probeAndRefreshHost(state.hostId)),
                        ),
                      ],
                    ),
                  );
                },
              ),
            ] else if (showNoModelOnboarding) ...[
              const SizedBox(height: 14),
              GrassBagCard(
                borderRadius: 22,
                padding: const EdgeInsets.all(14),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Row(
                      children: [
                        GrassBagSquircleIcon(
                          icon: CupertinoIcons.sparkles,
                          color: t.primary,
                          size: 36,
                          iconSize: 17,
                          filled: true,
                        ),
                        const SizedBox(width: 11),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                '尚未配置可用模型渠道',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 13.5,
                                  fontWeight: FontWeight.w600,
                                  color: t.text,
                                ),
                              ),
                              const SizedBox(height: 2),
                              Text(
                                state.routableProvidersCount > 0
                                    ? '已配置模型渠道，但当前未启用可用模型，请前往模型设置检查或开启'
                                    : '一键登录 DeepSeek 账号，或添加常用 API Key / 中转站即可开始对话',
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(fontSize: 11.5, height: 1.35, color: t.text3),
                              ),
                            ],
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 11),
                    Row(
                      children: [
                        Expanded(
                          child: GrassBagPrimaryGlassButton(
                            label: '登录 DeepSeek',
                            icon: CupertinoIcons.person_crop_circle_badge_checkmark,
                            height: 34,
                            tier: state.glassTier,
                            insideGlass: true,
                            onTap: () => launchDeepSeekSignInFlow(context, ref),
                          ),
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: GrassBagSecondaryGlassButton(
                            label: 'API Key / 中转',
                            icon: CupertinoIcons.slider_horizontal_3,
                            height: 34,
                            tier: state.glassTier,
                            insideGlass: true,
                            onTap: onOpenModelSettings ??
                                () => showModelSheet(
                                      context,
                                      ref,
                                      onOpenModelSettings: onOpenModelSettings,
                                    ),
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ],
                ],
              ),
            ),
            // Hide dead-end starter cards & tips whenever a blocking connection banner
            // is displayed; when connected without models, keep starter cards visible below the setup card.
            if (showLocalContainerBanner ||
                showRemoteStatusBanner ||
                showLocalDesktopErrorBanner)
              _MeasureBoxHeight(
                onHeightChanged: onDeckHeightChanged,
                child: const SizedBox.shrink(),
              )
            else
            // Build only the active suggestion layout branch inside LayoutBuilder and isolate
            // each staggered slice in a RepaintBoundary so 120Hz IME springs composite cached layers!
            () {
              final tipRowContent = RepaintBoundary(
                child: Padding(
                  padding: const EdgeInsets.only(top: 14),
                  child: Center(
                    child: Tooltip(
                      message: '轻点切换使用提示',
                      child: GrassBagSpringTap(
                        onTap: ctrl.nextEmptyTip,
                        pressedScale: 0.97,
                        enablePointerGlow: false,
                        haptic: true,
                        child: GrassBagFresnelGlassSurface(
                          isPill: true,
                          innerWell: true,
                          interactive: true,
                          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6.5),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(
                                CupertinoIcons.sparkles,
                                size: 13.0,
                                color: t.primary.withValues(alpha: 0.85),
                              ),
                              const SizedBox(width: 6.5),
                              Flexible(
                                child: ClipRect(
                                  child: AnimatedSwitcher(
                                    duration: GrassBagMotion.duration(
                                      context,
                                      const Duration(milliseconds: 220),
                                    ),
                                    switchInCurve: Curves.linear,
                                    switchOutCurve: Curves.linear,
                                    transitionBuilder: (child, anim) => _TipSlideFadeTransition(
                                      animation: anim,
                                      child: child,
                                    ),
                                    child: Text(
                                      tip,
                                      key: ValueKey(tip),
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      textAlign: TextAlign.center,
                                      style: TextStyle(
                                        fontSize: 11.5,
                                        height: 1.3,
                                        color: t.text3,
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                              const SizedBox(width: 5.5),
                              Icon(
                                CupertinoIcons.arrow_2_circlepath,
                                size: 11.0,
                                color: t.text3.withValues(alpha: 0.65),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              );

              return _MeasureBoxHeight(
                onHeightChanged: onDeckHeightChanged,
                child: LayoutBuilder(
                  builder: (ctx, constraints) {
                    final twoCol = constraints.maxWidth >= 300;
                    final List<Widget>? singleColTiles = twoCol
                        ? null
                        : [
                            for (var i = 0; i < suggestions.length; i++)
                              RepaintBoundary(
                                child: Padding(
                                  padding: const EdgeInsets.only(bottom: 8),
                                  child: _SuggestionTile(
                                    icon: suggestions[i].$1,
                                    title: suggestions[i].$2,
                                    subtitle: suggestions[i].$3,
                                    accent: suggestions[i].$4,
                                    onTap: () => handleStarterTap(i),
                                  ),
                                ),
                              ),
                          ];
                    final Widget? twoColRow1 = twoCol
                        ? RepaintBoundary(
                            child: IntrinsicHeight(
                              child: Row(
                                crossAxisAlignment: CrossAxisAlignment.stretch,
                                children: [
                                  Expanded(
                                    child: _SuggestionTile(
                                      icon: suggestions[0].$1,
                                      title: suggestions[0].$2,
                                      subtitle: suggestions[0].$3,
                                      accent: suggestions[0].$4,
                                      onTap: () => handleStarterTap(0),
                                    ),
                                  ),
                                  const SizedBox(width: 10),
                                  Expanded(
                                    child: _SuggestionTile(
                                      icon: suggestions[1].$1,
                                      title: suggestions[1].$2,
                                      subtitle: suggestions[1].$3,
                                      accent: suggestions[1].$4,
                                      onTap: () => handleStarterTap(1),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          )
                        : null;
                    final Widget? twoColRow2 = twoCol
                        ? RepaintBoundary(
                            child: IntrinsicHeight(
                              child: Row(
                                crossAxisAlignment: CrossAxisAlignment.stretch,
                                children: [
                                  Expanded(
                                    child: _SuggestionTile(
                                      icon: suggestions[2].$1,
                                      title: suggestions[2].$2,
                                      subtitle: suggestions[2].$3,
                                      accent: suggestions[2].$4,
                                      onTap: () => handleStarterTap(2),
                                    ),
                                  ),
                                  const SizedBox(width: 10),
                                  Expanded(
                                    child: _SuggestionTile(
                                      icon: suggestions[3].$1,
                                      title: suggestions[3].$2,
                                      subtitle: suggestions[3].$3,
                                      accent: suggestions[3].$4,
                                      onTap: () => handleStarterTap(3),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          )
                        : null;
                    return _KbProgressBuilder(
                      listenable: listenable,
                      fallback: fallbackProgress,
                      builder: (_, p, __) {
                        return IgnorePointer(
                          ignoring: p > 0.08,
                          child: Column(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                const SizedBox(height: 18),
                                if (!twoCol)
                                  Column(
                                    children: [
                                      for (var i = 0; i < singleColTiles!.length; i++)
                                        _StaggeredDeckSlice(
                                          progress: p,
                                          start: 0.02 + 0.03 * (singleColTiles.length - 1 - i),
                                          end: 0.54 + 0.06 * (singleColTiles.length - 1 - i),
                                          dy: 14.0 + 3.0 * i,
                                          minScale: 0.93,
                                          child: singleColTiles[i],
                                        ),
                                    ],
                                  )
                                else
                                  Column(
                                    children: [
                                      _StaggeredDeckSlice(
                                        progress: p,
                                        start: 0.08,
                                        end: 0.72,
                                        dy: 16.0,
                                        minScale: 0.94,
                                        child: twoColRow1!,
                                      ),
                                      const SizedBox(height: 10),
                                      _StaggeredDeckSlice(
                                        progress: p,
                                        start: 0.02,
                                        end: 0.58,
                                        dy: 22.0,
                                        minScale: 0.92,
                                        child: twoColRow2!,
                                      ),
                                    ],
                                  ),
                                _StaggeredDeckSlice(
                                  progress: p,
                                  start: 0.0,
                                  end: 0.42,
                                  dy: 12.0,
                                  minScale: 0.96,
                                  child: tipRowContent,
                                ),
                              ],
                          ),
                        );
                      },
                    );
                  },
                ),
              );
            }(),
          ],
        ),
      ),
    );
  }
}

/// Subscribes to a 120Hz [ValueListenable] when provided (avoiding full-widget rebuilds
/// during IME spring ticks), or falls back to a static [fallback] progress value.
class _KbProgressBuilder extends StatelessWidget {
  const _KbProgressBuilder({
    required this.listenable,
    required this.fallback,
    required this.builder,
    this.child,
  });

  final ValueListenable<double>? listenable;
  final double fallback;
  final Widget Function(BuildContext context, double progress, Widget? child) builder;
  final Widget? child;

  @override
  Widget build(BuildContext context) {
    final l = listenable;
    if (l == null) {
      return builder(context, fallback.clamp(0.0, 1.0), child);
    }
    return ValueListenableBuilder<double>(
      valueListenable: l,
      child: child,
      builder: (ctx, value, cachedChild) =>
          builder(ctx, value.clamp(0.0, 1.0), cachedChild),
    );
  }
}

/// Pure-GPU staggered exit & bloom-in slice for suggestion rows and rotating tip.
/// Phase-locked linearly to `_openProgressNotifier` (symmetric open & dismiss!) and
/// skips painting completely once faded out while maintaining exact layout height.
class _StaggeredDeckSlice extends StatelessWidget {
  const _StaggeredDeckSlice({
    required this.progress,
    required this.start,
    required this.end,
    required this.dy,
    required this.minScale,
    required this.child,
  });

  final double progress;
  final double start;
  final double end;
  final double dy;
  final double minScale;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final span = (end - start).clamp(0.01, 1.0);
    final local = ((progress - start) / span).clamp(0.0, 1.0);
    final opacity = (1.0 - local).clamp(0.0, 1.0);
    final scale = 1.0 - (1.0 - minScale) * local;
    return Visibility(
      visible: opacity > 0.005,
      maintainSize: true,
      maintainAnimation: true,
      maintainState: true,
      child: GrassBagControlledOpacity(
        opacity: opacity,
        child: Transform.translate(
          offset: Offset(0, dy * local),
          child: Transform.scale(
            scale: scale,
            alignment: Alignment.topCenter,
            child: child,
          ),
        ),
      ),
    );
  }
}

/// Directional tip ticker transition: incoming tips glide up from below while outgoing
/// tips glide cleanly upward out of sight (owns & disposes its CurvedAnimations).
class _TipSlideFadeTransition extends StatefulWidget {
  const _TipSlideFadeTransition({
    required this.animation,
    required this.child,
  });

  final Animation<double> animation;
  final Widget child;

  @override
  State<_TipSlideFadeTransition> createState() => _TipSlideFadeTransitionState();
}

class _TipSlideFadeTransitionState extends State<_TipSlideFadeTransition> {
  late CurvedAnimation _fadeCurve;
  late CurvedAnimation _slideCurve;

  void _init() {
    _fadeCurve = CurvedAnimation(
      parent: widget.animation,
      curve: GrassBagMotion.nonOverlappingInCurve,
      reverseCurve: GrassBagMotion.nonOverlappingOutCurve,
    );
    _slideCurve = CurvedAnimation(
      parent: widget.animation,
      curve: Curves.easeOutCubic,
      reverseCurve: Curves.easeInCubic,
    );
  }

  @override
  void initState() {
    super.initState();
    _init();
  }

  @override
  void didUpdateWidget(covariant _TipSlideFadeTransition oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.animation != widget.animation) {
      _fadeCurve.dispose();
      _slideCurve.dispose();
      _init();
    }
  }

  @override
  void dispose() {
    _fadeCurve.dispose();
    _slideCurve.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final reduceMotion = GrassBagMotion.reduceMotion(context);
    return AnimatedBuilder(
      animation: widget.animation,
      child: widget.child,
      builder: (context, child) {
        final isReverse = widget.animation.status == AnimationStatus.reverse;
        final dy = reduceMotion ? 0.0 : (isReverse ? -0.32 : 0.32) * (1.0 - _slideCurve.value);
        return GrassBagControlledOpacity(
          opacity: _fadeCurve.value.clamp(0.0, 1.0),
          child: FractionalTranslation(
            translation: Offset(0, dy),
            child: child,
          ),
        );
      },
    );
  }
}

/// Lightweight layout height observer reporting resting section height only when it
/// actually changes by > 0.5px (zero layout loops, zero frame churn).
class _MeasureBoxHeight extends SingleChildRenderObjectWidget {
  const _MeasureBoxHeight({
    required this.onHeightChanged,
    required super.child,
  });

  final ValueChanged<double>? onHeightChanged;

  @override
  RenderObject createRenderObject(BuildContext context) =>
      _RenderMeasureBoxHeight(onHeightChanged);

  @override
  void updateRenderObject(BuildContext context, _RenderMeasureBoxHeight renderObject) {
    renderObject.onHeightChanged = onHeightChanged;
  }
}

class _RenderMeasureBoxHeight extends RenderProxyBox {
  _RenderMeasureBoxHeight(this.onHeightChanged);

  ValueChanged<double>? onHeightChanged;
  double _lastReported = -1.0;

  @override
  void performLayout() {
    super.performLayout();
    final cb = onHeightChanged;
    if (cb == null || !hasSize) return;
    final h = size.height;
    if (h >= 0 && (h - _lastReported).abs() > 0.5) {
      _lastReported = h;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        cb(h);
      });
    }
  }
}

class _RemoteEmptyStatusBanner extends StatelessWidget {
  const _RemoteEmptyStatusBanner({
    required this.hostName,
    required this.needsAuth,
    required this.isTls,
    required this.tier,
    required this.onPrimaryTap,
    required this.onSecondaryTap,
  });

  final String hostName;
  final bool needsAuth;
  final bool isTls;
  final GrassBagGlassTier tier;
  final VoidCallback onPrimaryTap;
  final VoidCallback onSecondaryTap;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final title = needsAuth
        ? '「$hostName」需要完成一次授权'
        : (isTls ? '「$hostName」证书未受信任' : '远程主机「$hostName」暂未连接');
    final sub = needsAuth
        ? '已连通目标设备，粘贴一次启动链接或网页登录后 30 天免填'
        : (isTls ? '检测到自签名 HTTPS 证书，信任后可立即恢复连接' : '可点击重试连接，或查看桌面端免命令引导 / 切换主机');
    final primaryLabel = needsAuth ? '去授权' : (isTls ? '信任证书' : '重试连接');
    return GrassBagCard(
      borderRadius: 22,
      padding: const EdgeInsets.all(14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              GrassBagSquircleIcon(
                icon: needsAuth
                    ? CupertinoIcons.lock_shield_fill
                    : CupertinoIcons.wifi_exclamationmark,
                color: needsAuth ? t.primary : t.warn,
                size: 34,
                iconSize: 16,
              ),
              const SizedBox(width: 11),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600, color: t.text),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      sub,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 11.5, height: 1.35, color: t.text3),
                    ),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: 11),
          Row(
            children: [
              Expanded(
                child: GrassBagPrimaryGlassButton(
                  label: primaryLabel,
                  height: 34,
                  tier: tier,
                  insideGlass: true,
                  onTap: onPrimaryTap,
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: GrassBagSecondaryGlassButton(
                  label: needsAuth ? '切换主机' : '连接引导',
                  height: 34,
                  tier: tier,
                  insideGlass: true,
                  onTap: onSecondaryTap,
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _LocalRuntimeBanner extends ConsumerStatefulWidget {
  const _LocalRuntimeBanner({
    required this.rt,
    required this.progressPct,
    required this.progressMsg,
    this.canCancel = false,
    this.isConnecting = false,
    this.hasConnectionError = false,
    this.fallbackError,
    required this.tier,
    this.onOpenDiagnostics,
  });

  final NativeRuntimeStatus rt;
  final int progressPct;
  final String progressMsg;
  final bool canCancel;
  final bool isConnecting;
  final bool hasConnectionError;
  final String? fallbackError;
  final GrassBagGlassTier tier;
  final VoidCallback? onOpenDiagnostics;

  @override
  ConsumerState<_LocalRuntimeBanner> createState() => _LocalRuntimeBannerState();
}

class _LocalRuntimeBannerState extends ConsumerState<_LocalRuntimeBanner> {
  bool _checking = false;

  Future<void> _requestSetup() async {
    if (_checking || !mounted) return;
    // Retain only identity, never a chat snapshot, across the consent dialog.
    (String, String?, int, bool) origin() {
      final s = ref.read(appProvider);
      return (s.activeHostId, s.activeSessionId, s.sessionRenderGen, s.isTemporaryChat);
    }

    final initial = origin();
    var refreshNeeded = false;
    bool stillCurrent(NativeRuntimeStatus fresh) {
      if (!mounted || origin() != initial) return false;
      final s = ref.read(appProvider);
      if (!s.activeHost.isLocal ||
          !s.nativeStatusHydrated ||
          s.nativeRuntimeStatus.initialized ||
          s.nativeRuntimeStatus.bootstrapActive ||
          (s.runtimeProgressPct > 0 && s.runtimeProgressPct < 100)) {
        return false;
      }
      refreshNeeded = fresh.initialized || fresh.bootstrapActive;
      return !refreshNeeded;
    }

    if (!stillCurrent(widget.rt)) return;
    _checking = true;
    try {
      await triggerLocalRuntimeBootstrapWithGuard(context, ref, stillApplicable: stillCurrent);
      // Another entry point already installed or started setup. Reconcile the
      // stale card without starting another download or requesting a connection.
      if (refreshNeeded && mounted && origin() == initial) {
        await ref
            .read(appProvider.notifier)
            .refreshNativeStatus(skipAutoConnect: true, forceFresh: true);
      }
    } finally {
      _checking = false;
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final ctrl = ref.read(appProvider.notifier);
    final rt = widget.rt;
    final tier = widget.tier;
    final onOpenDiagnostics = widget.onOpenDiagnostics;
    final progressPct = widget.progressPct;
    final hasProgress = progressPct > 0 && progressPct < 100;
    final deploying = hasProgress || rt.bootstrapActive;
    final starting =
        !deploying &&
        (rt.engineState == 'starting' ||
            (rt.initialized &&
                !rt.engineRunning &&
                widget.isConnecting &&
                rt.engineState != 'error'));
    final hasErr =
        !deploying && !starting && (rt.engineState == 'error' || widget.hasConnectionError);
    final onlineSetup = !rt.hasBundledRuntimePayloads;
    final pause = deploying && widget.canCancel;
    final progressTitle = pause ? '正在下载' : '正在部署';
    final progressLabel = hasProgress ? ' ($progressPct%)' : '';

    final String title;
    final String subtitle;
    ({String label, VoidCallback run})? command;
    if (deploying) {
      title = '$progressTitle本机运行环境$progressLabel';
      subtitle = widget.progressMsg.isNotEmpty ? widget.progressMsg : '正在准备本机运行环境…';
      if (pause) command = (label: '暂停', run: ctrl.cancelLocalRuntimeBootstrap);
    } else if (starting) {
      title = '正在启动本机引擎…';
      subtitle = '启动完成后会自动连接';
    } else if (!rt.initialized) {
      if (onlineSetup) {
        final size = '${rt.hasPartialDownload ? "还需约" : "约"} ${rt.formattedDownloadSize}';
        title = '按需下载本机 Ubuntu + DSH 环境';
        subtitle = '$size · ${rt.isMeteredNetwork ? "移动数据网络" : "支持断点续传"}\nUbuntu 24.04 · Node 24';
        command = (label: rt.hasPartialDownload ? '继续下载' : '下载部署', run: _requestSetup);
      } else {
        title = '本机 Linux + DSH 容器尚未部署';
        subtitle = '已内置 Ubuntu 24.04、Node 24 和 DSH，无需下载';
        command = (label: '一键部署', run: _requestSetup);
      }
    } else if (hasErr) {
      final error = rt.engineError?.trim().isNotEmpty == true
          ? rt.engineError!.trim()
          : widget.fallbackError?.trim();
      title = rt.engineRunning ? '本机引擎已启动，连接中断' : '本机 DSH 引擎启动异常';
      subtitle = error?.isNotEmpty == true ? error! : '请重试或查看引擎日志';
      command = rt.engineRunning
          ? (
              label: '重试连接',
              run: () {
                ctrl.probeAndRefreshHost('local');
              },
            )
          : (label: '重试启动', run: ctrl.restartLocalEngine);
    } else {
      title = '本机容器已就绪，引擎未启动';
      subtitle = '启动后即可使用本机工作区';
      command = (label: '启动', run: ctrl.restartLocalEngine);
    }
    final scaler = MediaQuery.textScalerOf(context);
    final targetHeight = (scaler.scale(13.5) * 1.5 + 8).clamp(48.0, double.infinity).toDouble();
    // The stock glass button and its label each contribute semantics. Expose
    // one spoken action with the same callback and an actual 48dp target.
    final action = command == null
        ? GrassBagActivityIndicator(radius: 9, color: t.primary)
        : Semantics(
            button: true,
            enabled: true,
            label: command.label,
            onTap: command.run,
            excludeSemantics: true,
            child: pause
                ? GrassBagSecondaryGlassButton(
                    label: command.label,
                    height: targetHeight,
                    padding: const EdgeInsets.symmetric(horizontal: 14),
                    tier: tier,
                    insideGlass: true,
                    onTap: command.run,
                  )
                : GrassBagPrimaryGlassButton(
                    label: command.label,
                    height: targetHeight,
                    padding: const EdgeInsets.symmetric(horizontal: 12),
                    tier: tier,
                    insideGlass: true,
                    onTap: command.run,
                  ),
          );
    final heading = TextStyle(
      fontSize: 13.5,
      height: 1.3,
      fontWeight: FontWeight.w600,
      color: hasErr ? t.err : t.text,
    );
    final detail = Text(
      subtitle,
      maxLines: hasErr || deploying ? 3 : null,
      overflow: hasErr || deploying ? TextOverflow.ellipsis : null,
      style: TextStyle(fontSize: 12, height: 1.37, color: t.text2),
    );
    final diagnostics = hasErr && onOpenDiagnostics != null;
    Widget info(Widget child) => diagnostics
        ? Semantics(
            button: true,
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: onOpenDiagnostics,
              child: ConstrainedBox(
                constraints: const BoxConstraints(minHeight: 48),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    child,
                    const SizedBox(height: 4),
                    Text(
                      '查看日志',
                      style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: t.primary),
                    ),
                  ],
                ),
              ),
            ),
          )
        : child;
    return TextFieldTapRegion(
      child: GrassBagCard(
        key: const ValueKey('chat-local-runtime-setup'),
        borderRadius: 22,
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
        child: LayoutBuilder(
          builder: (context, bounds) {
            final compact = bounds.maxWidth < 310 || scaler.scale(13.5) > 16;
            final summary = deploying ? '$progressTitle$progressLabel' : '本机 DSH';
            return Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  crossAxisAlignment: compact
                      ? CrossAxisAlignment.start
                      : CrossAxisAlignment.center,
                  children: [
                    if (!compact) ...[
                      GrassBagSquircleIcon(
                        icon: hasErr
                            ? CupertinoIcons.exclamationmark_triangle_fill
                            : onlineSetup && !rt.initialized
                            ? CupertinoIcons.cloud_download_fill
                            : CupertinoIcons.cube_box_fill,
                        color: hasErr ? t.err : t.primary,
                        size: 34,
                        iconSize: 16,
                      ),
                      const SizedBox(width: 11),
                    ],
                    Expanded(
                      child: compact
                          ? ConstrainedBox(
                              constraints: BoxConstraints(minHeight: targetHeight),
                              child: Align(
                                alignment: Alignment.centerLeft,
                                child: Text(summary, style: heading),
                              ),
                            )
                          : info(
                              Column(
                                mainAxisSize: MainAxisSize.min,
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(title, style: heading),
                                  const SizedBox(height: 3),
                                  detail,
                                ],
                              ),
                            ),
                    ),
                    const SizedBox(width: 8),
                    action,
                  ],
                ),
                if (compact) ...[
                  const SizedBox(height: 6),
                  info(
                    Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        if (rt.initialized && !deploying) Text(title, style: heading),
                        detail,
                      ],
                    ),
                  ),
                ],
                if (hasProgress) ...[
                  const SizedBox(height: 10),
                  GrassBagProgressBar(value: (progressPct / 100.0).clamp(0.0, 1.0), height: 5),
                ],
              ],
            );
          },
        ),
      ),
    );
  }
}

class _SetupItem extends StatelessWidget {
  const _SetupItem({
    super.key,
    required this.icon,
    required this.label,
    required this.onTap,
    this.warnTone = false,
    this.activeTone = false,
    this.showChevron = true,
  });

  final IconData icon;
  final String label;
  final VoidCallback onTap;
  final bool warnTone;
  final bool activeTone;
  final bool showChevron;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final fgColor = warnTone
        ? t.warn
        : (activeTone ? t.dusk : t.text2);
    final row = Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(icon, size: 13.0, color: fgColor),
        const SizedBox(width: 4.5),
        Flexible(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 116),
            child: Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 12.0,
                fontWeight: (warnTone || activeTone) ? FontWeight.w600 : FontWeight.w500,
                letterSpacing: -0.1,
                color: fgColor,
              ),
            ),
          ),
        ),
        if (showChevron) ...[
          const SizedBox(width: 2.5),
          Icon(
            CupertinoIcons.chevron_down,
            size: 10.0,
            color: warnTone ? t.warn : t.text3,
          ),
        ],
      ],
    );
    return GrassBagSpringTap(
      onTap: onTap,
      pressedScale: 0.94,
      enablePointerGlow: false,
      haptic: true,
      minHitHeight: 40,
      child: ConstrainedBox(
        constraints: const BoxConstraints(minHeight: 34),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 8.5, vertical: 6.0),
          decoration: ShapeDecoration(
            color: warnTone
                ? t.warnSoft
                : (activeTone
                    ? t.dusk.withValues(alpha: t.isDark ? 0.22 : 0.13)
                    : Colors.transparent),
            shape: const StadiumBorder(),
          ),
          child: row,
        ),
      ),
    );
  }
}

class _SuggestionTile extends StatefulWidget {
  const _SuggestionTile({
    required this.icon,
    required this.title,
    required this.subtitle,
    required this.accent,
    required this.onTap,
  });

  final IconData icon;
  final String title;
  final String subtitle;
  final Color accent;
  final VoidCallback onTap;

  @override
  State<_SuggestionTile> createState() => _SuggestionTileState();
}

class _SuggestionTileState extends State<_SuggestionTile> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) {
        if (!_hovered) setState(() => _hovered = true);
      },
      onExit: (_) {
        if (_hovered) setState(() => _hovered = false);
      },
      child: GrassBagSpringTap(
        onTap: widget.onTap,
        pressedScale: 0.96,
        enablePointerGlow: false,
        haptic: true,
        child: AnimatedScale(
          scale: _hovered && !GrassBagMotion.reduceMotion(context) ? 1.012 : 1.0,
          duration: GrassBagMotion.duration(context, const Duration(milliseconds: 140)),
          curve: Curves.easeOutCubic,
          child: GrassBagCard(
            borderRadius: 20,
            interactive: true,
            padding: const EdgeInsets.fromLTRB(13, 12, 13, 12),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Row(
                  children: [
                    GrassBagSquircleIcon(
                      icon: widget.icon,
                      color: widget.accent,
                      size: 30,
                      iconSize: 14.5,
                    ),
                    const Spacer(),
                    Icon(
                      CupertinoIcons.arrow_up_right,
                      size: 12.0,
                      color: _hovered
                          ? widget.accent
                          : t.text3.withValues(alpha: 0.50),
                    ),
                  ],
                ),
                const SizedBox(height: 10),
                Text(
                  widget.title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 13.5,
                    fontWeight: FontWeight.w600,
                    letterSpacing: -0.2,
                    color: t.text,
                  ),
                ),
                const SizedBox(height: 2.5),
                Text(
                  widget.subtitle,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 11.5,
                    height: 1.28,
                    color: t.text3,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// Tactile spring-in mascot entrance (`GlassSpring.bouncy`) — playful lift on New Chat
/// mount with zero idle battery drain.
class _FloatingMascot extends StatefulWidget {
  const _FloatingMascot({required this.size});
  final double size;

  @override
  State<_FloatingMascot> createState() => _FloatingMascotState();
}

class _FloatingMascotState extends State<_FloatingMascot>
    with SingleTickerProviderStateMixin {
  late final SingleSpringController _spring;
  bool _started = false;

  @override
  void initState() {
    super.initState();
    _spring = SingleSpringController(
      vsync: this,
      spring: GlassSpring.bouncy(duration: const Duration(milliseconds: 520)),
      initialValue: 0.0,
    );
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (!_started) {
      _started = true;
      if (GrassBagMotion.reduceMotion(context)) {
        _spring.setValue(1.0);
      } else {
        _spring.animateTo(1.0);
      }
    }
  }

  @override
  void dispose() {
    _spring.dispose();
    super.dispose();
  }

  void _bounceMascot() {
    GrassBagHaptics.selection();
    if (GrassBagMotion.reduceMotion(context)) return;
    _spring.setValue(0.86);
    _spring.animateTo(1.0, fromVelocity: 3.2);
  }

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: _bounceMascot,
      child: ListenableBuilder(
        listenable: _spring,
        child: GrassBagMascot(size: widget.size, withShadow: true),
        builder: (_, child) {
          final v = _spring.value;
          final clamped = v.clamp(0.0, 1.0);
          return GrassBagControlledOpacity(
            opacity: clamped >= 0.995 ? 1.0 : clamped,
            child: Transform.translate(
              offset: Offset(0, (1.0 - v) * 10.0),
              child: Transform.scale(
                scale: (0.86 + 0.14 * v).clamp(0.80, 1.12),
                child: child,
              ),
            ),
          );
        },
      ),
    );
  }
}
