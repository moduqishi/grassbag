import 'dart:math' as math;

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
import '../common/android_runtime_action.dart';
import '../common/grassbag_sheets.dart';
import '../web/deepseek_signin_page.dart';

/// Apple iOS 27 Flagship New Chat Welcome Screen (V3 — Crystal Emblem × Dual Floating Liquid Glass Capsules):
/// - Sculptural crystal Liquid Glass mascot emblem (`70×70` continuous squircle) floating over a
///   delicate zenith optical atmosphere with serene sinusoidal breathing (respecting Reduce Motion)
/// - Crisp Apple display typography (live ambient eyebrow + confident tight-tracked headline)
/// - Lightweight centered dual Liquid Glass floating capsules:
///   1. Primary Workspace Capsule (`📁 grassbag ⌄`, content-hugging crystal pill)
///   2. Unified Segmented Control Capsule (`🧭 标准模式 ⌄ | 🛡 工作区内修改 ⌄ | 👁 临时聊天`)
///      with concentric inner active pills for Temporary Chat & elevated Permission states
/// - Zero AI suggestion cards, zero bulky settings forms, zero toggle switches, zero Toast overlap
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
    this.availableHeight,
    this.onHeroHeightChanged,
    this.onDeckHeightChanged,
  });

  /// Kept for caller compatibility; AI suggestion cards are intentionally removed.
  final ValueChanged<String> onSuggestionTap;

  /// Kept for caller compatibility; AI suggestion cards are intentionally removed.
  final ValueChanged<String>? onPrefillSuggestion;
  final VoidCallback? onOpenModelSettings;
  final VoidCallback? onOpenHostSettings;
  final VoidCallback? onOpenDiagnostics;
  final bool keyboardOpen;

  /// Smooth continuous keyboard-elevation progress `0.0` (closed) → `1.0` (open).
  /// Used when [keyboardProgressListenable] is not supplied (e.g., standalone / tests).
  final double keyboardProgress;

  /// Optional 120Hz spring-driven progress listenable so IME choreography updates
  /// pure GPU transforms & offsets with zero full-widget rebuilds or layout jitter.
  final ValueListenable<double>? keyboardProgressListenable;

  /// Optional visible stage height between top floating chrome and bottom composer.
  /// Enables exact Frame-0 golden optical centering with zero jump or Toast overlap.
  final double? availableHeight;

  /// Reports resting hero section height to the parent stage for monotonic IME glide.
  final ValueChanged<double>? onHeroHeightChanged;

  /// Kept for caller compatibility (reports 0 when no suggestion deck exists).
  final ValueChanged<double>? onDeckHeightChanged;

  String _timeGreeting() {
    final h = DateTime.now().hour;
    if (h >= 5 && h < 11) return '早安';
    if (h >= 11 && h < 13) return '中午好';
    if (h >= 13 && h < 18) return '下午好';
    if (h >= 18 && h < 23) return '晚上好';
    return '夜深了';
  }

  GrassBagGlassTier _resolveEffectiveTier(
    BuildContext context,
    GrassBagGlassTier requestedTier,
  ) {
    final ambientTier = resolveAmbientGlassTier(context);
    final highContrast = MediaQuery.maybeHighContrastOf(context) ?? false;
    if (highContrast ||
        requestedTier == GrassBagGlassTier.solid ||
        ambientTier == GrassBagGlassTier.solid) {
      return GrassBagGlassTier.solid;
    }
    if (requestedTier == GrassBagGlassTier.frosted ||
        ambientTier == GrassBagGlassTier.frosted) {
      return GrassBagGlassTier.frosted;
    }
    return GrassBagGlassTier.liquid;
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final state = ref.watch(
      appProvider.select(
        (s) => (
          hostId: s.activeHostId,
          hostIsLocal: s.activeHost.isLocal,
          hostName: s.activeHost.name,
          hostNeedsAuth: s.activeHost.needsAuth,
          hostLastError: s.activeHost.lastError,
          hostLastErrorCode: s.activeHost.lastErrorCode,
          activePreset: s.activePreset,
          activeWorkspace: s.activeWorkspaceDisplayName,
          connectionPhase: s.connectionPhase,
          isDshConnected: s.isDshConnected,
          hydratingDomains: s.hydratingDomains,
          hasAvailableModels: s.hasAvailableModels,
          routableProvidersCount: s.routableProviders.length,
          glassTier: s.glassTier,
          nativeRuntimeStatus: s.nativeRuntimeStatus,
          localStep: AndroidRuntimeStep.read(s),
          runtimeProgressPct: s.runtimeProgressPct,
          runtimeProgressMsg: s.runtimeProgressMsg,
          isTemporaryChat: s.isTemporaryChat,
          kernelShortName: s.kernel.kernelShortName,
        ),
      ),
    );
    final kernelShortName = state.kernelShortName;
    final ctrl = ref.read(appProvider.notifier);
    final t = GrassBagTokens.of(context);
    final rt = state.nativeRuntimeStatus;
    final isMobileContainer = GrassBagNativeBridge.instance.supportsMobileContainer;
    final isHostTransientConnecting =
        state.connectionPhase == ConnectionPhase.connecting ||
            state.connectionPhase == ConnectionPhase.reconnecting ||
            state.connectionPhase == ConnectionPhase.bootstrapping;
    final step = state.localStep;
    final isLocalTransientBooting =
        step == AndroidRuntimeStep.starting || step == AndroidRuntimeStep.connecting;
    final showLocalContainerBanner = step != null && !step.transient;
    final showRemoteStatusBanner =
        !state.hostIsLocal && !state.isDshConnected && !isHostTransientConnecting;
    final isIosOrIpad = GrassBagAppleNativeUi.isIosOrIpad;
    final showLocalDesktopErrorBanner = !isMobileContainer &&
        state.hostIsLocal &&
        !state.isDshConnected &&
        !isHostTransientConnecting &&
        (GrassBagAppleNativeUi.isMacOs ||
            state.connectionPhase == ConnectionPhase.error);
    final showNoModelOnboarding = !showLocalContainerBanner &&
        !showRemoteStatusBanner &&
        !showLocalDesktopErrorBanner &&
        state.isDshConnected &&
        state.connectionPhase == ConnectionPhase.connected &&
        !state.hydratingDomains &&
        !state.hasAvailableModels;
    final hasAnyBanner = showLocalContainerBanner ||
        showRemoteStatusBanner ||
        showLocalDesktopErrorBanner ||
        showNoModelOnboarding;

    final fallbackProgress =
        (keyboardOpen ? 1.0 : keyboardProgress).clamp(0.0, 1.0);
    final listenable = keyboardProgressListenable;
    final mediaSize = MediaQuery.sizeOf(context);
    final mediaViewPad = MediaQuery.viewPaddingOf(context);
    final highContrast = MediaQuery.maybeHighContrastOf(context) ?? false;
    final effectiveTier = _resolveEffectiveTier(context, state.glassTier);
    final isSolid = effectiveTier == GrassBagGlassTier.solid;

    final effectiveAvailH = availableHeight ??
        (mediaSize.height - mediaViewPad.vertical - 224.0);
    final compactStage = effectiveAvailH < 500.0;
    final ultraCompactStage = effectiveAvailH < 370.0;
    final narrowScreen = mediaSize.width < 378.0;

    final emblemSize = ultraCompactStage ? 54.0 : (compactStage ? 62.0 : 70.0);
    final heroTitleSize = ultraCompactStage ? 22.0 : (compactStage ? 24.5 : 27.5);
    final afterEmblemGap = ultraCompactStage ? 12.0 : (compactStage ? 15.0 : 17.0);
    final heroToCapsulesGap = ultraCompactStage ? 17.0 : (compactStage ? 21.0 : 24.0);

    final eyebrowAccent = state.isTemporaryChat ? t.dusk : t.primary;
    final eyebrowColor = highContrast
        ? t.text2
        : (state.isTemporaryChat
            ? t.dusk.withValues(alpha: t.isDark ? 0.92 : 0.88)
            : t.text.withValues(alpha: t.isDark ? 0.60 : 0.54));
    final headlineColor = highContrast
        ? t.text
        : (t.isDark
            ? const Color(0xFFF5F9FF)
            : Color.lerp(t.text, const Color(0xFF0A1420), 0.45)!);

    // 1. Sculptural Crystal Liquid Glass Mascot Emblem (continuous Apple squircle)
    final mascotEmblem = RepaintBoundary(
      child: _CrystalMascotEmblem(
        size: emblemSize,
        tier: effectiveTier,
        isSolid: isSolid,
        highContrast: highContrast,
        isTemporaryChat: state.isTemporaryChat,
      ),
    );

    // 2. Crisp Apple Display Greeting + Tight-Tracked Headline
    final greetingBlock = RepaintBoundary(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          Row(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              Container(
                width: 5.5,
                height: 5.5,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: eyebrowAccent.withValues(alpha: t.isDark ? 0.90 : 0.85),
                ),
              ),
              const SizedBox(width: 6.5),
              Text(
                state.isTemporaryChat ? '不进聊天列表' : _timeGreeting(),
                textAlign: TextAlign.center,
                style: TextStyle(
                  fontSize: 13.0,
                  fontWeight: FontWeight.w500,
                  letterSpacing: 0.7,
                  height: 1.3,
                  color: eyebrowColor,
                ),
              ),
            ],
          ),
          SizedBox(height: ultraCompactStage ? 5.0 : 7.0),
          Text(
            state.isTemporaryChat ? '临时聊天' : '今天想做点什么？',
            textAlign: TextAlign.center,
            style: TextStyle(
              fontSize: heroTitleSize,
              fontWeight: FontWeight.w600,
              letterSpacing: -0.65,
              height: 1.2,
              color: headlineColor,
            ),
          ),
          if (state.isTemporaryChat)
            Padding(
              padding: const EdgeInsets.only(top: 8.0),
              child: Text(
                '退出时清理聊天、附件和临时工作区。\n原件不删，工作区外的修改不撤回。',
                textAlign: TextAlign.center,
                style: TextStyle(
                  fontSize: 12.2,
                  height: 1.44,
                  letterSpacing: 0.05,
                  color: highContrast
                      ? t.dusk
                      : t.dusk.withValues(alpha: t.isDark ? 0.88 : 0.84),
                  fontWeight: FontWeight.w400,
                ),
              ),
            ),
        ],
      ),
    );

    // 3. Actionable status / onboarding banners (preserved cleanly when needed)
    Widget buildOptionalBanners() {
      if (showRemoteStatusBanner) {
        return Padding(
          padding: const EdgeInsets.only(top: 18),
          child: _RemoteEmptyStatusBanner(
            hostName: state.hostName,
            needsAuth: state.hostNeedsAuth ||
                state.connectionPhase == ConnectionPhase.needsAuth,
            isTls: state.hostLastErrorCode == 'tls_cert',
            tier: state.glassTier,
            onPrimaryTap: () {
              final activeHost = ref.read(appProvider).activeHost;
              if (state.hostNeedsAuth ||
                  state.connectionPhase == ConnectionPhase.needsAuth) {
                showRemoteHostAuthSheet(context, ref, activeHost);
              } else if (state.hostLastErrorCode == 'tls_cert') {
                ctrl.setHostAllowBadCertificates(state.hostId, true);
              } else {
                ctrl.probeAndRefreshHost(state.hostId);
              }
            },
            onSecondaryTap: () {
              final isNeedsAuth = state.hostNeedsAuth ||
                  state.connectionPhase == ConnectionPhase.needsAuth;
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
        );
      }
      if (showLocalDesktopErrorBanner) {
        final localNeedsAuth = GrassBagAppleNativeUi.isMacOs &&
            (state.hostNeedsAuth ||
                state.connectionPhase == ConnectionPhase.needsAuth);
        return Padding(
          padding: const EdgeInsets.only(top: 18),
          child: GrassBagCard(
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
                            ? '未连接远程电脑'
                            : (localNeedsAuth
                                ? '本机 $kernelShortName 待授权'
                                : (GrassBagAppleNativeUi.isMacOs
                                    ? '未检测到本机 $kernelShortName'
                                    : '未连接本机 $kernelShortName')),
                        style: TextStyle(
                          fontSize: 13.5,
                          fontWeight: FontWeight.w600,
                          color: t.text,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        isIosOrIpad
                            ? '扫码或粘贴连接链接即可接入'
                            : (localNeedsAuth
                                ? '完成一次授权后即可自动连接'
                                : '请启动 $kernelShortName，或切换其他主机'),
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 11.5,
                          height: 1.35,
                          color: t.text3,
                        ),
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
          ),
        );
      }
      if (showNoModelOnboarding) {
        return Padding(
          padding: const EdgeInsets.only(top: 18),
          child: GrassBagCard(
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
                            '未配置模型',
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
                                ? '已配置渠道，但尚未启用模型'
                                : '登录 DeepSeek 或添加 API Key 后开始对话',
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 11.5,
                              height: 1.35,
                              color: t.text3,
                            ),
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
        );
      }
      return const SizedBox.shrink();
    }

    // ─── 4. Lightweight Centered Dual Floating Liquid Glass Capsules ─────────
    // Row 1: Primary Workspace Crystal Pill (content-hugging)
    // Row 2: Unified Segmented Liquid Glass Control Capsule (Preset · Permission · Temporary Chat)
    final workspaceConnecting = !state.isTemporaryChat &&
        (isLocalTransientBooting ||
            isHostTransientConnecting ||
            state.hydratingDomains);
    final workspaceLabel = state.isTemporaryChat
        ? '退出临时聊天'
        : (state.activeWorkspace.isEmpty
            ? (workspaceConnecting
                ? (state.hostIsLocal ? '连接本机…' : '连接 ${state.hostName}…')
                : '选择工作区')
            : (state.hostIsLocal
                ? state.activeWorkspace
                : '${state.activeWorkspace} · ${state.hostName}'));

    final workspaceCapsule = _WorkspaceCrystalCapsule(
      key: const ValueKey('empty-workspace-anchor'),
      label: workspaceLabel,
      tier: effectiveTier,
      highContrast: highContrast,
      isTemporaryChat: state.isTemporaryChat,
      isConnecting: workspaceConnecting && state.activeWorkspace.isNotEmpty,
      tooltip: state.isTemporaryChat ? '退出临时聊天并清理临时内容' : '切换当前工作区',
      onTap: state.isTemporaryChat
          ? () => ctrl.exitTemporaryChat()
          : () => (state.activeWorkspace.isEmpty &&
                  (isHostTransientConnecting || state.hydratingDomains))
              ? showHostQuickSheet(context, ref)
              : showWorkspaceSheet(context, ref),
    );

    final segmentTextScale = MediaQuery.textScalerOf(context).scale(13.0) / 13.0;
    final segmentItems = <Widget>[
      _GlassSegmentAction(
        key: const ValueKey('empty-chat-preset'),
        icon: CupertinoIcons.compass,
        label: state.activePreset.name,
        tooltip: '切换角色预设',
        showChevron: true,
        compact: narrowScreen,
        highContrast: highContrast,
        onTap: () => showPresetSheet(context, ref),
      ),
      Consumer(
        builder: (context, ref, _) {
          final permission = ref.watch(
            appProvider.select(
              (s) => (
                label: s.composerPermissionLabel,
                risky: s.composerPermission.risky,
              ),
            ),
          );
          final hideLeftDivider = permission.risky;
          final hideRightDivider = permission.risky || state.isTemporaryChat;
          return Row(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              _CapsuleOpticalDivider(
                color: t.sep,
                highContrast: highContrast,
                hidden: hideLeftDivider,
              ),
              _GlassSegmentAction(
                key: const ValueKey('empty-chat-permission'),
                icon: permission.risky
                    ? CupertinoIcons.exclamationmark_shield_fill
                    : CupertinoIcons.shield,
                label: permission.label,
                tooltip: '调整操作权限',
                showChevron: true,
                warnTone: permission.risky,
                compact: narrowScreen,
                highContrast: highContrast,
                onTap: () => showPermissionSheet(context, ref),
              ),
              _CapsuleOpticalDivider(
                color: t.sep,
                highContrast: highContrast,
                hidden: hideRightDivider,
              ),
            ],
          );
        },
      ),
      _GlassSegmentAction(
        key: const ValueKey('empty-temp-chat-toggle'),
        icon: state.isTemporaryChat
            ? CupertinoIcons.eye_slash_fill
            : CupertinoIcons.eye_slash,
        label: '临时聊天',
        tooltip: state.isTemporaryChat ? '关闭临时聊天' : '开启临时聊天（不写入历史）',
        showChevron: false,
        activeTone: state.isTemporaryChat,
        compact: narrowScreen,
        highContrast: highContrast,
        onTap: () => ctrl.toggleTemporaryChatMode(),
      ),
    ];

    final segmentedControlCapsule = _SegmentedControlGlassCapsule(
      tier: effectiveTier,
      highContrast: highContrast,
      wrapMode: segmentTextScale > 1.3,
      children: segmentItems,
    );

    final dualGlassDock = RepaintBoundary(
      key: const ValueKey('empty-quiet-context-dock'),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          workspaceCapsule,
          SizedBox(height: ultraCompactStage ? 9.0 : 12.0),
          segmentedControlCapsule,
        ],
      ),
    );

    final heroMeasuredContent = _MeasureBoxHeight(
      onHeightChanged: onHeroHeightChanged,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (showLocalContainerBanner) ...[
            AndroidRuntimeDrawerScope.backdrop(
              child: _LocalRuntimeBanner(
                rt: rt,
                progressPct: state.runtimeProgressPct,
                progressMsg: state.runtimeProgressMsg,
                step: step,
                fallbackError: state.hostLastError,
                tier: state.glassTier,
                kernelShortName: kernelShortName,
                onOpenDiagnostics: onOpenDiagnostics,
              ),
            ),
            const SizedBox(height: 18),
          ],
          mascotEmblem,
          SizedBox(height: afterEmblemGap),
          greetingBlock,
          buildOptionalBanners(),
        ],
      ),
    );

    return LayoutBuilder(
      builder: (context, constraints) {
        final double? fullStageHeight;
        final bool wrapInScrollView;
        if (availableHeight != null) {
          fullStageHeight =
              keyboardOpen ? null : availableHeight!.clamp(240.0, 960.0);
          wrapInScrollView = false;
        } else if (constraints.hasBoundedHeight &&
            constraints.maxHeight.isFinite &&
            constraints.maxHeight >= 340.0) {
          fullStageHeight = keyboardOpen ? null : constraints.maxHeight;
          wrapInScrollView = true;
        } else {
          fullStageHeight = null;
          wrapInScrollView = false;
        }

        final deckSentinel = _MeasureBoxHeight(
          onHeightChanged: onDeckHeightChanged,
          child: const SizedBox.shrink(),
        );

        Widget buildStageBody() {
          if (fullStageHeight == null) {
            return Center(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 520),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    _KbProgressBuilder(
                      listenable: listenable,
                      fallback: fallbackProgress,
                      child: heroMeasuredContent,
                      builder: (_, p, child) => Transform.scale(
                        scale: 1.0 - 0.08 * p,
                        alignment: Alignment.center,
                        child: child,
                      ),
                    ),
                    SizedBox(height: ultraCompactStage ? 14.0 : 20.0),
                    dualGlassDock,
                    deckSentinel,
                  ],
                ),
              ),
            );
          }

          // Full-stage optical equilibrium measured synchronously on Frame 0:
          // anchors the complete [Crystal Emblem + Display Title + Dual Liquid Glass Capsules]
          // centerpiece right at the golden visual horizon — serene, magnetic, zero dead void,
          // and comfortably above the bottom Toast/Composer zone!
          final topRatio = hasAnyBanner ? 0.22 : 0.42;
          final stageContent = Center(
            child: ConstrainedBox(
              constraints: BoxConstraints(
                maxWidth: 520,
                minHeight: fullStageHeight,
              ),
              child: _EmptyGalleryLayout(
                minHeight: fullStageHeight,
                topRatio: topRatio,
                heroToDockGap: heroToCapsulesGap,
                kbProgress: fallbackProgress,
                kbProgressListenable: listenable,
                atmosphere: (!isSolid && !highContrast)
                    ? IgnorePointer(
                        child: RepaintBoundary(
                          child: _EmptyOpticalAtmosphere(
                            isDark: t.isDark,
                            accent: state.isTemporaryChat ? t.dusk : t.primaryHi,
                            secondaryAccent:
                                state.isTemporaryChat ? t.dusk : t.glowBottomLeft,
                            heroFocalY: hasAnyBanner ? 0.26 : 0.34,
                          ),
                        ),
                      )
                    : const SizedBox.shrink(),
                hero: _KbProgressBuilder(
                  listenable: listenable,
                  fallback: fallbackProgress,
                  child: heroMeasuredContent,
                  builder: (_, p, child) => Transform.scale(
                    scale: 1.0 - 0.09 * p,
                    alignment: Alignment.topCenter,
                    child: child,
                  ),
                ),
                dock: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    dualGlassDock,
                    deckSentinel,
                  ],
                ),
              ),
            ),
          );

          if (!wrapInScrollView) return stageContent;
          return SingleChildScrollView(
            physics: const ClampingScrollPhysics(),
            child: stageContent,
          );
        }

        return buildStageBody();
      },
    );
  }
}

/// Single-pass synchronous golden-horizon layout for the welcome stage:
/// composes [hero] + [heroToDockGap] + [dock] as ONE poised focal centerpiece
/// with balanced top/bottom breathing room and 120Hz monotonic IME upward glide.
class _EmptyGalleryLayout extends MultiChildRenderObjectWidget {
  _EmptyGalleryLayout({
    required this.minHeight,
    required this.topRatio,
    required this.heroToDockGap,
    required this.kbProgress,
    required this.kbProgressListenable,
    required Widget atmosphere,
    required Widget hero,
    required Widget dock,
  }) : super(children: [atmosphere, hero, dock]);

  final double minHeight;
  final double topRatio;
  final double heroToDockGap;
  final double kbProgress;
  final ValueListenable<double>? kbProgressListenable;

  @override
  RenderObject createRenderObject(BuildContext context) =>
      _RenderEmptyGalleryLayout(
        minHeight: minHeight,
        topRatio: topRatio,
        heroToDockGap: heroToDockGap,
        kbProgress: kbProgress,
        kbProgressListenable: kbProgressListenable,
      );

  @override
  void updateRenderObject(
    BuildContext context,
    covariant _RenderEmptyGalleryLayout renderObject,
  ) {
    renderObject
      ..minHeight = minHeight
      ..topRatio = topRatio
      ..heroToDockGap = heroToDockGap
      ..kbProgress = kbProgress
      ..kbProgressListenable = kbProgressListenable;
  }
}

class _EmptyGalleryParentData extends ContainerBoxParentData<RenderBox> {}

class _RenderEmptyGalleryLayout extends RenderBox
    with
        ContainerRenderObjectMixin<RenderBox, _EmptyGalleryParentData>,
        RenderBoxContainerDefaultsMixin<RenderBox, _EmptyGalleryParentData> {
  _RenderEmptyGalleryLayout({
    required double minHeight,
    required double topRatio,
    required double heroToDockGap,
    required double kbProgress,
    required ValueListenable<double>? kbProgressListenable,
  })  : _minHeight = minHeight,
        _topRatio = topRatio,
        _heroToDockGap = heroToDockGap,
        _kbProgress = kbProgress.clamp(0.0, 1.0),
        _kbProgressListenable = kbProgressListenable;

  double _minHeight;
  set minHeight(double v) {
    if ((_minHeight - v).abs() <= 0.1) return;
    _minHeight = v;
    markNeedsLayout();
  }

  double _topRatio;
  set topRatio(double v) {
    if ((_topRatio - v).abs() <= 0.001) return;
    _topRatio = v;
    markNeedsLayout();
  }

  double _heroToDockGap;
  set heroToDockGap(double v) {
    if ((_heroToDockGap - v).abs() <= 0.1) return;
    _heroToDockGap = v;
    markNeedsLayout();
  }

  double _kbProgress;
  set kbProgress(double v) {
    final clamped = v.clamp(0.0, 1.0);
    if ((_kbProgress - clamped).abs() <= 0.0005) return;
    _kbProgress = clamped;
    if (_kbProgressListenable == null) {
      markNeedsLayout();
    }
  }

  ValueListenable<double>? _kbProgressListenable;
  set kbProgressListenable(ValueListenable<double>? next) {
    if (identical(_kbProgressListenable, next)) return;
    _kbProgressListenable?.removeListener(_onKbTick);
    _kbProgressListenable = next;
    if (attached) {
      _kbProgressListenable?.addListener(_onKbTick);
    }
    markNeedsLayout();
  }

  void _onKbTick() {
    markNeedsLayout();
  }

  @override
  void attach(PipelineOwner owner) {
    super.attach(owner);
    _kbProgressListenable?.addListener(_onKbTick);
  }

  @override
  void detach() {
    _kbProgressListenable?.removeListener(_onKbTick);
    super.detach();
  }

  @override
  void setupParentData(RenderBox child) {
    if (child.parentData is! _EmptyGalleryParentData) {
      child.parentData = _EmptyGalleryParentData();
    }
  }

  @override
  void performLayout() {
    final atmosphere = firstChild;
    final hero = atmosphere != null ? childAfter(atmosphere) : null;
    final dock = hero != null ? childAfter(hero) : null;
    if (atmosphere == null || hero == null || dock == null) {
      size = constraints.smallest;
      return;
    }

    final maxW = constraints.maxWidth;
    final childConstraints = BoxConstraints(
      minWidth: 0.0,
      maxWidth: maxW,
      minHeight: 0.0,
      maxHeight: double.infinity,
    );
    hero.layout(childConstraints, parentUsesSize: true);
    dock.layout(childConstraints, parentUsesSize: true);

    final heroH = hero.size.height;
    final dockH = dock.size.height;
    final contentH = heroH + _heroToDockGap + dockH;
    final freeSpace = math.max(0.0, _minHeight - contentH);

    final restHeroY = freeSpace * _topRatio;
    final restDockY = restHeroY + heroH + _heroToDockGap;
    final totalH = math.max(_minHeight, restDockY + dockH);

    final p = (_kbProgressListenable?.value ?? _kbProgress).clamp(0.0, 1.0);
    final openGap = math.max(14.0, _heroToDockGap * 0.68);
    final openDockY = heroH * 0.91 + openGap;
    final heroY = restHeroY * (1.0 - p);
    final dockY = restDockY + (openDockY - restDockY) * p;

    atmosphere.layout(
      BoxConstraints.tight(Size(maxW, totalH)),
      parentUsesSize: false,
    );

    (atmosphere.parentData! as _EmptyGalleryParentData).offset = Offset.zero;
    (hero.parentData! as _EmptyGalleryParentData).offset = Offset(
      (maxW - hero.size.width) * 0.5,
      heroY,
    );
    (dock.parentData! as _EmptyGalleryParentData).offset = Offset(
      (maxW - dock.size.width) * 0.5,
      dockY,
    );

    size = constraints.constrain(Size(maxW, totalH));
  }

  @override
  void paint(PaintingContext context, Offset offset) {
    defaultPaint(context, offset);
  }

  @override
  bool hitTestChildren(BoxHitTestResult result, {required Offset position}) {
    return defaultHitTestChildren(result, position: position);
  }
}

/// Delicate optical zenith light field cradling the crystal mascot & dual capsules.
/// Always fades to same-hue alpha 0 well inside stage edges (zero seams, zero grey rings).
class _EmptyOpticalAtmosphere extends StatelessWidget {
  const _EmptyOpticalAtmosphere({
    required this.isDark,
    required this.accent,
    required this.secondaryAccent,
    required this.heroFocalY,
  });

  final bool isDark;
  final Color accent;
  final Color secondaryAccent;
  final double heroFocalY;

  @override
  Widget build(BuildContext context) {
    return CustomPaint(
      isComplex: true,
      willChange: false,
      painter: _OpticalAtmospherePainter(
        isDark: isDark,
        accent: accent,
        secondaryAccent: secondaryAccent,
        heroFocalY: heroFocalY,
      ),
    );
  }
}

class _OpticalAtmospherePainter extends CustomPainter {
  const _OpticalAtmospherePainter({
    required this.isDark,
    required this.accent,
    required this.secondaryAccent,
    required this.heroFocalY,
  });

  final bool isDark;
  final Color accent;
  final Color secondaryAccent;
  final double heroFocalY;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty) return;
    final cx = size.width * 0.5;
    final cy = size.height * heroFocalY;
    final edgeLimit = math.min(cx, math.max(cy, 120.0));
    final primaryRadius =
        math.min(size.width * 0.64, edgeLimit * 1.24).clamp(115.0, 250.0);

    // 1. Primary zenith porcelain skylight / midnight nebula bloom
    final primaryCenter = Offset(cx, cy + 6.0);
    final primaryRect =
        Rect.fromCircle(center: primaryCenter, radius: primaryRadius);
    final primaryTint = isDark
        ? Color.lerp(accent, const Color(0xFFDCEBFF), 0.42)!
        : Colors.white;
    canvas.drawCircle(
      primaryCenter,
      primaryRadius,
      Paint()
        ..shader = RadialGradient(
          colors: isDark
              ? [
                  primaryTint.withValues(alpha: 0.115),
                  primaryTint.withValues(alpha: 0.042),
                  primaryTint.withValues(alpha: 0.0),
                ]
              : [
                  primaryTint.withValues(alpha: 0.78),
                  primaryTint.withValues(alpha: 0.34),
                  primaryTint.withValues(alpha: 0.0),
                ],
          stops: const [0.0, 0.46, 1.0],
        ).createShader(primaryRect),
    );

    // 2. Subtle off-axis sky-tint pool
    final accentCenter = Offset(cx + size.width * 0.13, cy - 8.0);
    final accentRadius =
        math.min(primaryRadius * 0.84, edgeLimit * 1.04).clamp(95.0, 195.0);
    final accentRect =
        Rect.fromCircle(center: accentCenter, radius: accentRadius);
    canvas.drawCircle(
      accentCenter,
      accentRadius,
      Paint()
        ..shader = RadialGradient(
          colors: [
            accent.withValues(alpha: isDark ? 0.072 : 0.078),
            accent.withValues(alpha: isDark ? 0.022 : 0.024),
            accent.withValues(alpha: 0.0),
          ],
          stops: const [0.0, 0.50, 1.0],
        ).createShader(accentRect),
    );

    // 3. Soft lower-left counter-balance mist cradling the dual glass capsules
    final balanceCenter = Offset(cx - size.width * 0.14, cy + size.height * 0.20);
    final balanceRadius =
        math.min(primaryRadius * 0.80, cx * 0.94).clamp(88.0, 185.0);
    final balanceRect =
        Rect.fromCircle(center: balanceCenter, radius: balanceRadius);
    final balanceTint = isDark
        ? Color.lerp(secondaryAccent, const Color(0xFFDCEBFF), 0.34)!
        : Color.lerp(secondaryAccent, Colors.white, 0.32)!;
    canvas.drawCircle(
      balanceCenter,
      balanceRadius,
      Paint()
        ..shader = RadialGradient(
          colors: [
            balanceTint.withValues(alpha: isDark ? 0.052 : 0.068),
            balanceTint.withValues(alpha: 0.0),
          ],
          stops: const [0.0, 1.0],
        ).createShader(balanceRect),
    );
  }

  @override
  bool shouldRepaint(covariant _OpticalAtmospherePainter oldDelegate) =>
      oldDelegate.isDark != isDark ||
      oldDelegate.accent != accent ||
      oldDelegate.secondaryAccent != secondaryAccent ||
      (oldDelegate.heroFocalY - heroFocalY).abs() > 0.005;
}

/// Sculptural Crystal Liquid Glass Squircle housing [GrassBagMascot]:
/// blends the grounded Apple-jewel presence of a continuous superellipse crystal tile
/// with an understated dual-layer ambient halo and serene ~4.8s sinusoidal breath.
class _CrystalMascotEmblem extends StatefulWidget {
  const _CrystalMascotEmblem({
    required this.size,
    required this.tier,
    required this.isSolid,
    required this.highContrast,
    required this.isTemporaryChat,
  });

  final double size;
  final GrassBagGlassTier tier;
  final bool isSolid;
  final bool highContrast;
  final bool isTemporaryChat;

  @override
  State<_CrystalMascotEmblem> createState() => _CrystalMascotEmblemState();
}

class _CrystalMascotEmblemState extends State<_CrystalMascotEmblem>
    with TickerProviderStateMixin {
  late final SingleSpringController _spring;
  AnimationController? _breathCtrl;
  bool _started = false;
  bool _routeCurrent = true;
  bool _animationsEnabled = true;

  @override
  void initState() {
    super.initState();
    _spring = SingleSpringController(
      vsync: this,
      spring: GlassSpring.bouncy(duration: const Duration(milliseconds: 540)),
      initialValue: 0.0,
    );
    GrassBagGlassConfig.thermalReliefLevelNotifier
        .addListener(_onThermalReliefChanged);
  }

  void _onThermalReliefChanged() {
    if (!mounted) return;
    _syncBreathController();
  }

  void _syncBreathController() {
    final thermalPaused = GrassBagGlassConfig.thermalReliefLevel >= 2;
    final canBreathe = !widget.isSolid &&
        !widget.highContrast &&
        !thermalPaused &&
        _routeCurrent &&
        _animationsEnabled &&
        WidgetsBinding.instance is WidgetsFlutterBinding;
    if (!canBreathe) {
      _breathCtrl?.stop();
      _breathCtrl?.dispose();
      _breathCtrl = null;
      return;
    }
    _breathCtrl ??= AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 4800),
    );
    if (!_breathCtrl!.isAnimating) {
      _breathCtrl!.repeat();
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final reduceMotion = GrassBagMotion.reduceMotion(context);
    if (!_started) {
      _started = true;
      if (reduceMotion) {
        _spring.setValue(1.0);
      } else {
        _spring.animateTo(1.0);
      }
    }
    final nextCurrent = ModalRoute.of(context)?.isCurrent ?? true;
    final nextEnabled = !reduceMotion && TickerMode.valuesOf(context).enabled;
    if (nextCurrent != _routeCurrent ||
        nextEnabled != _animationsEnabled ||
        _breathCtrl == null) {
      _routeCurrent = nextCurrent;
      _animationsEnabled = nextEnabled;
      _syncBreathController();
    }
  }

  @override
  void didUpdateWidget(covariant _CrystalMascotEmblem oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.isSolid != widget.isSolid ||
        oldWidget.highContrast != widget.highContrast) {
      _syncBreathController();
    }
  }

  @override
  void dispose() {
    GrassBagGlassConfig.thermalReliefLevelNotifier
        .removeListener(_onThermalReliefChanged);
    _breathCtrl?.dispose();
    _spring.dispose();
    super.dispose();
  }

  void _bounceMascot() {
    GrassBagHaptics.selection();
    if (GrassBagMotion.reduceMotion(context)) return;
    _spring.setValue(0.88);
    _spring.animateTo(1.0, fromVelocity: 3.0);
  }

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final isFrosted = widget.tier == GrassBagGlassTier.frosted;
    final haloAccent = widget.isTemporaryChat ? t.dusk : t.primaryHi;
    final outerHaloSize = widget.size * 2.15;
    final innerHaloSize = widget.size * 1.38;
    final squircleRadius = (widget.size * 0.31).clamp(16.0, 23.0);
    final mascotInnerSize = (widget.size * 0.65).clamp(34.0, 48.0);

    final Color crystalFill;
    if (widget.highContrast || widget.isSolid) {
      crystalFill = widget.isTemporaryChat
          ? Color.alphaBlend(
              t.dusk.withValues(alpha: t.isDark ? 0.20 : 0.10),
              t.cardSolid,
            )
          : t.cardSolid;
    } else if (widget.isTemporaryChat) {
      crystalFill = t.dusk.withValues(
        alpha: t.isDark
            ? (isFrosted ? 0.24 : 0.17)
            : (isFrosted ? 0.16 : 0.11),
      );
    } else if (t.isDark) {
      crystalFill = Colors.white.withValues(alpha: isFrosted ? 0.135 : 0.084);
    } else {
      crystalFill = Colors.white.withValues(alpha: isFrosted ? 0.92 : 0.84);
    }

    final crystalCard = GrassBagGlassTierScope(
      tier: widget.tier,
      child: GrassBagFresnelGlassSurface(
        width: widget.size,
        height: widget.size,
        borderRadius: squircleRadius,
        elevated: false,
        paintTopSheen: false,
        tintColor: crystalFill,
        alignment: Alignment.center,
        clipBehavior: Clip.antiAlias,
        child: Transform.translate(
          offset: const Offset(0, -0.5),
          child: GrassBagMascot(
            size: mascotInnerSize,
            withShadow: true,
          ),
        ),
      ),
    );

    Widget buildEmblem(double breathWave) {
      final haloScale = 0.96 + 0.07 * breathWave;
      final haloOpacityFactor = 0.86 + 0.14 * breathWave;
      final floatDy = (0.5 - breathWave) * 2.0;

      return SizedBox(
        width: widget.size + 16,
        height: widget.size + 8,
        child: Stack(
          clipBehavior: Clip.none,
          alignment: Alignment.center,
          children: [
            if (!widget.isSolid && !widget.highContrast) ...[
              OverflowBox(
                maxWidth: outerHaloSize,
                maxHeight: outerHaloSize,
                child: Transform.scale(
                  scale: haloScale,
                  child: Container(
                    width: outerHaloSize,
                    height: outerHaloSize,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      gradient: RadialGradient(
                        colors: [
                          (t.isDark ? haloAccent : Colors.white).withValues(
                            alpha: (t.isDark ? 0.15 : 0.72) * haloOpacityFactor,
                          ),
                          (t.isDark ? haloAccent : Colors.white).withValues(
                            alpha: (t.isDark ? 0.048 : 0.28) * haloOpacityFactor,
                          ),
                          (t.isDark ? haloAccent : Colors.white)
                              .withValues(alpha: 0.0),
                        ],
                        stops: const [0.0, 0.48, 1.0],
                      ),
                    ),
                  ),
                ),
              ),
              OverflowBox(
                maxWidth: innerHaloSize,
                maxHeight: innerHaloSize,
                child: Transform.scale(
                  scale: 0.98 + 0.04 * breathWave,
                  child: Container(
                    width: innerHaloSize,
                    height: innerHaloSize,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      gradient: RadialGradient(
                        colors: [
                          haloAccent.withValues(
                            alpha: (t.isDark ? 0.18 : 0.11) * haloOpacityFactor,
                          ),
                          haloAccent.withValues(alpha: 0.0),
                        ],
                        stops: const [0.0, 1.0],
                      ),
                    ),
                  ),
                ),
              ),
            ],
            Transform.translate(
              offset: Offset(0, floatDy),
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: _bounceMascot,
                child: ListenableBuilder(
                  listenable: _spring,
                  child: crystalCard,
                  builder: (_, child) {
                    final v = _spring.value;
                    final clamped = v.clamp(0.0, 1.0);
                    return GrassBagControlledOpacity(
                      opacity: clamped >= 0.995 ? 1.0 : clamped,
                      child: Transform.translate(
                        offset: Offset(0, (1.0 - v) * 8.0),
                        child: Transform.scale(
                          scale: (0.88 + 0.12 * v).clamp(0.82, 1.10),
                          child: child,
                        ),
                      ),
                    );
                  },
                ),
              ),
            ),
            if (widget.isTemporaryChat)
              Positioned(
                right: 3,
                bottom: 0,
                child: Container(
                  width: 22,
                  height: 22,
                  decoration: BoxDecoration(
                    color: t.dusk,
                    shape: BoxShape.circle,
                    border: Border.all(color: t.bgTop, width: 2.0),
                  ),
                  alignment: Alignment.center,
                  child: const Icon(
                    CupertinoIcons.eye_slash_fill,
                    size: 11.0,
                    color: Colors.white,
                  ),
                ),
              ),
          ],
        ),
      );
    }

    final ctrl = _breathCtrl;
    if (ctrl == null) {
      return buildEmblem(0.5);
    }
    return AnimatedBuilder(
      animation: ctrl,
      builder: (_, __) {
        final wave = 0.5 + 0.5 * math.sin(ctrl.value * math.pi * 2.0);
        return buildEmblem(wave);
      },
    );
  }
}

/// Primary floating Workspace Crystal Capsule (content-hugging StadiumBorder pill).
/// Crisp, balanced, effortless to tap — matches the top host pill & bottom composer DNA.
class _WorkspaceCrystalCapsule extends StatelessWidget {
  const _WorkspaceCrystalCapsule({
    super.key,
    required this.label,
    required this.tier,
    required this.highContrast,
    required this.isTemporaryChat,
    required this.isConnecting,
    required this.tooltip,
    required this.onTap,
  });

  final String label;
  final GrassBagGlassTier tier;
  final bool highContrast;
  final bool isTemporaryChat;
  final bool isConnecting;
  final String tooltip;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final isSolid = tier == GrassBagGlassTier.solid;
    final isFrosted = tier == GrassBagGlassTier.frosted;

    final Color fill;
    if (highContrast || isSolid) {
      fill = isTemporaryChat
          ? Color.alphaBlend(
              t.dusk.withValues(alpha: t.isDark ? 0.22 : 0.12),
              t.cardSolid,
            )
          : t.cardSolid;
    } else if (isTemporaryChat) {
      fill = t.dusk.withValues(
        alpha: t.isDark
            ? (isFrosted ? 0.25 : 0.18)
            : (isFrosted ? 0.17 : 0.11),
      );
    } else if (t.isDark) {
      fill = Colors.white.withValues(alpha: isFrosted ? 0.135 : 0.082);
    } else {
      fill = Colors.white.withValues(alpha: isFrosted ? 0.90 : 0.80);
    }

    final Color fg = isTemporaryChat
        ? (t.isDark ? Colors.white.withValues(alpha: 0.96) : t.dusk)
        : (highContrast
            ? t.text
            : (t.isDark ? const Color(0xFFF3F8FF) : t.text));
    final Color iconColor = isTemporaryChat
        ? (t.isDark ? Colors.white.withValues(alpha: 0.94) : t.dusk)
        : t.primary;
    final Color chevronColor = isTemporaryChat
        ? (t.isDark
            ? Colors.white.withValues(alpha: 0.78)
            : t.dusk.withValues(alpha: 0.78))
        : (highContrast
            ? t.text2
            : t.text.withValues(alpha: t.isDark ? 0.50 : 0.45));

    final scaleFactor = MediaQuery.textScalerOf(context).scale(14.0) / 14.0;
    final innerRow = Row(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.center,
      children: [
        if (isTemporaryChat) ...[
          Icon(CupertinoIcons.eye_slash_fill, size: 14.5, color: iconColor),
          const SizedBox(width: 7.0),
        ] else if (isConnecting) ...[
          GrassBagStatusDot(color: t.primary, pulsing: true, size: 7.0),
          const SizedBox(width: 7.5),
        ] else ...[
          Icon(CupertinoIcons.folder_fill, size: 14.8, color: iconColor),
          const SizedBox(width: 7.5),
        ],
        ConstrainedBox(
          constraints: BoxConstraints(
            maxWidth: (210.0 * scaleFactor).clamp(210.0, 290.0),
          ),
          child: Text(
            label,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: 13.8,
              fontWeight: FontWeight.w600,
              letterSpacing: -0.15,
              height: 1.2,
              color: fg,
            ),
          ),
        ),
        const SizedBox(width: 6.0),
        Icon(
          isTemporaryChat ? CupertinoIcons.xmark : CupertinoIcons.chevron_down,
          size: isTemporaryChat ? 11.5 : 10.5,
          color: chevronColor,
        ),
      ],
    );

    final surface = GrassBagGlassTierScope(
      tier: tier,
      child: GrassBagFresnelGlassSurface(
        isPill: true,
        elevated: false,
        paintTopSheen: false,
        padding: const EdgeInsets.symmetric(horizontal: 15.5, vertical: 9.0),
        tintColor: fill,
        clipBehavior: Clip.antiAlias,
        child: innerRow,
      ),
    );

    return Semantics(
      button: true,
      label: tooltip,
      child: Tooltip(
        message: tooltip,
        child: GrassBagSpringTap(
          onTap: onTap,
          pressedScale: 0.96,
          borderRadius: 999.0,
          enablePointerGlow: false,
          haptic: true,
          minHitHeight: 44,
          child: surface,
        ),
      ),
    );
  }
}

/// Unified Segmented Liquid Glass Control Capsule (`角色预设 · 操作权限 · 临时聊天`).
/// Uses slightly softer glass optical density than the primary Workspace capsule above
/// so the dual-capsule cluster reads with effortless Apple two-tier hierarchy.
class _SegmentedControlGlassCapsule extends StatelessWidget {
  const _SegmentedControlGlassCapsule({
    required this.tier,
    required this.highContrast,
    required this.wrapMode,
    required this.children,
  });

  final GrassBagGlassTier tier;
  final bool highContrast;
  final bool wrapMode;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final isSolid = tier == GrassBagGlassTier.solid;
    final isFrosted = tier == GrassBagGlassTier.frosted;

    final Color fill;
    if (highContrast || isSolid) {
      fill = t.cardSolid;
    } else if (t.isDark) {
      fill = Colors.white.withValues(alpha: isFrosted ? 0.112 : 0.062);
    } else {
      fill = Colors.white.withValues(alpha: isFrosted ? 0.84 : 0.70);
    }

    if (wrapMode) {
      return GrassBagGlassTierScope(
        tier: tier,
        child: GrassBagFresnelGlassSurface(
          borderRadius: 22.0,
          elevated: false,
          paintTopSheen: false,
          padding: const EdgeInsets.symmetric(horizontal: 8.0, vertical: 6.0),
          tintColor: fill,
          clipBehavior: Clip.antiAlias,
          child: Wrap(
            alignment: WrapAlignment.center,
            crossAxisAlignment: WrapCrossAlignment.center,
            spacing: 2.0,
            runSpacing: 4.0,
            children: children,
          ),
        ),
      );
    }

    return FittedBox(
      fit: BoxFit.scaleDown,
      alignment: Alignment.center,
      child: GrassBagGlassTierScope(
        tier: tier,
        child: GrassBagFresnelGlassSurface(
          isPill: true,
          elevated: false,
          paintTopSheen: false,
          padding: const EdgeInsets.symmetric(horizontal: 5.0, vertical: 4.0),
          tintColor: fill,
          clipBehavior: Clip.antiAlias,
          child: Row(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.center,
            children: children,
          ),
        ),
      ),
    );
  }
}

/// Concentric interactive segment inside [_SegmentedControlGlassCapsule].
/// Calm, crisp, effortless at rest; blooms into a concentric semantic pill when
/// Temporary Chat is enabled or Permission is elevated.
class _GlassSegmentAction extends StatelessWidget {
  const _GlassSegmentAction({
    super.key,
    required this.icon,
    required this.label,
    required this.tooltip,
    required this.onTap,
    this.showChevron = true,
    this.warnTone = false,
    this.activeTone = false,
    this.compact = false,
    this.highContrast = false,
  });

  final IconData icon;
  final String label;
  final String tooltip;
  final VoidCallback onTap;
  final bool showChevron;
  final bool warnTone;
  final bool activeTone;
  final bool compact;
  final bool highContrast;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final isLit = activeTone || warnTone;
    final Color fgColor;
    final Color iconColor;
    if (warnTone) {
      fgColor = t.warn;
      iconColor = t.warn;
    } else if (activeTone) {
      fgColor = t.isDark ? Colors.white.withValues(alpha: 0.96) : t.dusk;
      iconColor = t.isDark ? Colors.white.withValues(alpha: 0.96) : t.dusk;
    } else if (highContrast) {
      fgColor = t.text;
      iconColor = t.text;
    } else {
      fgColor = t.isDark
          ? Colors.white.withValues(alpha: 0.84)
          : t.text.withValues(alpha: 0.84);
      iconColor = t.isDark
          ? Colors.white.withValues(alpha: 0.68)
          : Color.lerp(t.text, t.primary, 0.25)!.withValues(alpha: 0.78);
    }

    final Color bgColor;
    final BorderSide side;
    if (activeTone) {
      bgColor = t.dusk.withValues(alpha: t.isDark ? 0.34 : 0.15);
      side = highContrast
          ? BorderSide(color: t.dusk, width: 1.0)
          : BorderSide(
              color: t.dusk.withValues(alpha: t.isDark ? 0.44 : 0.24),
              width: 0.5,
            );
    } else if (warnTone) {
      bgColor = t.warnSoft;
      side = highContrast
          ? BorderSide(color: t.warn, width: 1.0)
          : BorderSide(
              color: t.warn.withValues(alpha: t.isDark ? 0.36 : 0.26),
              width: 0.5,
            );
    } else {
      bgColor = Colors.transparent;
      side = BorderSide.none;
    }

    final chevronColor = isLit
        ? fgColor.withValues(alpha: 0.78)
        : (highContrast
            ? t.text2
            : t.text.withValues(alpha: t.isDark ? 0.40 : 0.36));

    return Semantics(
      button: true,
      selected: activeTone,
      label: '$label，$tooltip',
      child: Tooltip(
        message: tooltip,
        child: GrassBagSpringTap(
          onTap: onTap,
          pressedScale: 0.95,
          borderRadius: 999.0,
          enablePointerGlow: false,
          haptic: true,
          minHitHeight: 40,
          child: AnimatedContainer(
            duration: GrassBagMotion.duration(
              context,
              const Duration(milliseconds: 190),
            ),
            curve: Curves.easeOutCubic,
            padding: EdgeInsets.symmetric(
              horizontal: compact ? 8.5 : 11.5,
              vertical: 7.5,
            ),
            decoration: ShapeDecoration(
              color: bgColor,
              shape: StadiumBorder(side: side),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.center,
              children: [
                Icon(icon, size: compact ? 13.5 : 14.2, color: iconColor),
                SizedBox(width: compact ? 4.5 : 5.5),
                ConstrainedBox(
                  constraints: BoxConstraints(
                    maxWidth: (120.0 *
                            (MediaQuery.textScalerOf(context).scale(13.0) / 13.0))
                        .clamp(120.0, 220.0),
                  ),
                  child: Text(
                    label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: compact ? 12.4 : 13.0,
                      fontWeight: isLit ? FontWeight.w600 : FontWeight.w500,
                      letterSpacing: -0.1,
                      height: 1.2,
                      color: fgColor,
                    ),
                  ),
                ),
                if (showChevron) ...[
                  const SizedBox(width: 3.5),
                  Icon(
                    CupertinoIcons.chevron_down,
                    size: 9.5,
                    color: chevronColor,
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// Delicate 0.5px hairline divider separating segments inside the unified glass capsule.
/// Smoothly fades out when adjacent to an illuminated inner pill (matching native iOS
/// `CupertinoSlidingSegmentedControl` optics).
class _CapsuleOpticalDivider extends StatelessWidget {
  const _CapsuleOpticalDivider({
    required this.color,
    this.highContrast = false,
    this.hidden = false,
  });

  final Color color;
  final bool highContrast;
  final bool hidden;

  @override
  Widget build(BuildContext context) {
    return AnimatedContainer(
      duration: GrassBagMotion.duration(
        context,
        const Duration(milliseconds: 160),
      ),
      width: highContrast ? 0.9 : 0.5,
      height: 14.0,
      margin: const EdgeInsets.symmetric(horizontal: 2.0),
      color: hidden
          ? color.withValues(alpha: 0.0)
          : color.withValues(alpha: highContrast ? 0.85 : 0.52),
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
  final Widget Function(BuildContext context, double progress, Widget? child)
      builder;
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
  void updateRenderObject(
    BuildContext context,
    _RenderMeasureBoxHeight renderObject,
  ) {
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
        ? '「$hostName」需要授权'
        : (isTls ? '「$hostName」证书未受信任' : '「$hostName」未连接');
    final sub = needsAuth
        ? '粘贴链接或网页登录后自动保持连接'
        : (isTls ? '信任自签名证书后可继续连接' : '请重试，或查看连接引导');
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
                      style: TextStyle(
                        fontSize: 13.5,
                        fontWeight: FontWeight.w600,
                        color: t.text,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      sub,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 11.5,
                        height: 1.35,
                        color: t.text3,
                      ),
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

class _LocalRuntimeBanner extends StatelessWidget {
  const _LocalRuntimeBanner({
    required this.rt,
    required this.progressPct,
    required this.progressMsg,
    required this.step,
    this.fallbackError,
    required this.tier,
    required this.kernelShortName,
    this.onOpenDiagnostics,
  });

  final NativeRuntimeStatus rt;
  final int progressPct;
  final String progressMsg;
  final AndroidRuntimeStep step;
  final String? fallbackError;
  final GrassBagGlassTier tier;
  final String kernelShortName;
  final VoidCallback? onOpenDiagnostics;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final hasProgress = progressPct > 0 && progressPct < 100;
    final deploying = step.deployingNow;
    final hasErr = step.failure || (!deploying && rt.engineState == 'error');
    final onlineSetup = !rt.hasBundledRuntimePayloads;
    final progressTitle =
        step == AndroidRuntimeStep.pausable ? '正在下载' : '正在部署';
    final progressLabel = hasProgress ? ' ($progressPct%)' : '';

    final String title;
    final String subtitle;
    if (deploying) {
      title = step.updatingCore
          ? '正在更新本机 $kernelShortName'
          : '$progressTitle本机运行环境$progressLabel';
      subtitle = progressMsg.isNotEmpty
          ? progressMsg
          : (step.updatingCore ? '正在准备新版核心…' : '正在准备本机运行环境…');
    } else if (!rt.initialized) {
      if (onlineSetup) {
        title = '本机运行环境';
        final note = rt.cachedRuntimePendingVerification
            ? '校验失败可能重新下载'
            : (rt.isMeteredNetwork ? '按流量计费' : '支持断点续传');
        final isIosLocal = GrassBagNativeBridge.instance.isIosNative;
        final isIosLightweight =
            isIosLocal && rt.executorMode == 'nodemobile-only';
        final runtimeEnvLabel = isIosLightweight
            ? 'NodeMobile 24 · 轻量模式'
            : (isIosLocal
                ? 'Alpine 3.21 · NodeMobile 24'
                : 'Ubuntu 24.04 · Node 24');
        subtitle =
            '${rt.runtimeDownloadSummary} · $note\n$runtimeEnvLabel · ${rt.bootstrapCoreLabel}';
      } else {
        title = '本机环境待部署';
        subtitle = '已内置运行环境，无需下载';
      }
    } else if (hasErr) {
      final error = rt.engineError?.trim().isNotEmpty == true
          ? rt.engineError!.trim()
          : fallbackError?.trim();
      title = rt.engineRunning ? '本机引擎连接中断' : '本机引擎启动异常';
      subtitle = error?.isNotEmpty == true ? error! : '请重试或查看日志';
    } else {
      title = '本机引擎未启动';
      subtitle = '启动后即可使用本机工作区';
    }
    final scaler = MediaQuery.textScalerOf(context);
    final targetHeight = AndroidRuntimeAction.height(context);
    final action = AndroidRuntimeAction(step: step, tier: tier);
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
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                        color: t.primary,
                      ),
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
            final summary =
                deploying ? '$progressTitle$progressLabel' : '本机 $kernelShortName';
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
                              constraints: BoxConstraints(
                                minHeight: targetHeight,
                              ),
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
                        if (rt.initialized && !deploying)
                          Text(title, style: heading),
                        detail,
                      ],
                    ),
                  ),
                ],
                if (hasProgress) ...[
                  const SizedBox(height: 10),
                  GrassBagProgressBar(
                    value: (progressPct / 100.0).clamp(0.0, 1.0),
                    height: 5,
                  ),
                ],
              ],
            );
          },
        ),
      ),
    );
  }
}
