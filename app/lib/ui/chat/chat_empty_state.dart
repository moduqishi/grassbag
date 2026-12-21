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

/// Apple Design Award Craft New Chat Welcome Screen (V4):
/// - Luminous multi-stop optical sky vault atmosphere (porcelain skylight in Light Mode,
///   velvety midnight ocean glow in Dark Mode, adapting cleanly across all 6 accents and
///   degrading smoothly in Solid / High Contrast tiers)
/// - `76×76` multi-layer optical glass relief mascot emblem with concentric precision
///   micro-orbit ring, brand-tinted environmental levitation shadow, internal 135° sapphire
///   specular meniscus sheen, and serene 4.6s breath (respecting Reduce Motion & thermal relief)
/// - Apple Keynote editorial typography: wide-tracked dot-free eyebrow (`letterSpacing: 2.0`)
///   paired with a refined `25.5px w500` tight-tracked headline (pearl-to-silver vertical
///   micro-sheen ShaderMask in Dark Mode, warm deep obsidian-slate in Light Mode)
/// - Two-tier floating Liquid Glass capsule hierarchy:
///   1. `40px` Primary Hero Workspace Capsule (concentric `22×22` tinted icon medallion,
///      `0.6px` top crown specular highlight, soft brand-tinted ambient lift)
///   2. `38px` Secondary Precision Micro-Control Capsule (half a visual step airier, `10×0.5px`
///      hairline micro-ticks that fade next to active concentric liquid inner capsules)
/// - Zero AI suggestion cards, zero bulky settings forms, untouched `composer_bar.dart`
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
  /// Enables exact Frame-0 golden-horizon centering with zero jump or Toast overlap.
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

    // Compact architectural vertical rhythm:
    // 76px Relief Emblem -> 18px -> Wide-Tracked Eyebrow -> 6px -> Keynote Headline -> 26px -> 40px Hero Capsule -> 12px -> 38px Control Capsule
    final emblemSize = ultraCompactStage ? 58.0 : (compactStage ? 66.0 : 76.0);
    final heroTitleSize = ultraCompactStage ? 21.5 : (compactStage ? 23.5 : 25.5);
    final afterEmblemGap = ultraCompactStage ? 12.0 : (compactStage ? 15.0 : 18.0);
    final heroToCapsulesGap = ultraCompactStage ? 18.0 : (compactStage ? 22.0 : 26.0);

    final eyebrowColor = highContrast
        ? t.text2
        : (state.isTemporaryChat
            ? t.dusk.withValues(alpha: t.isDark ? 0.90 : 0.84)
            : t.text.withValues(alpha: t.isDark ? 0.52 : 0.48));
    final lightHeadlineInk = highContrast
        ? t.text
        : Color.lerp(t.text, const Color(0xFF0E1B2A), 0.42)!;

    // 1. Artisan Multi-Layer Optical Glass Relief Mascot Emblem (`76×76`)
    final mascotEmblem = RepaintBoundary(
      child: _OpticalReliefMascotEmblem(
        size: emblemSize,
        tier: effectiveTier,
        isSolid: isSolid,
        highContrast: highContrast,
        isTemporaryChat: state.isTemporaryChat,
      ),
    );

    // 2. Apple Keynote Editorial Typography (zero blue dot, wide-tracked eyebrow, pearl-silver dark headline)
    final headlineText = Text(
      state.isTemporaryChat ? '临时聊天' : '今天想做点什么？',
      textAlign: TextAlign.center,
      style: TextStyle(
        fontSize: heroTitleSize,
        fontWeight: FontWeight.w500,
        letterSpacing: -0.55,
        height: 1.22,
        color: t.isDark
            ? (highContrast ? t.text : Colors.white)
            : lightHeadlineInk,
      ),
    );

    final Widget renderedHeadline = (t.isDark && !highContrast)
        ? ShaderMask(
            blendMode: BlendMode.srcIn,
            shaderCallback: (bounds) => LinearGradient(
              begin: Alignment.topCenter,
              end: Alignment.bottomCenter,
              colors: state.isTemporaryChat
                  ? [
                      Colors.white,
                      Color.lerp(Colors.white, t.dusk, 0.24)!,
                    ]
                  : const [
                      Color(0xFFFFFFFF),
                      Color(0xFFEAF2FC),
                      Color(0xFFC2D1E3),
                    ],
              stops: state.isTemporaryChat
                  ? const [0.0, 1.0]
                  : const [0.0, 0.52, 1.0],
            ).createShader(bounds),
            child: headlineText,
          )
        : headlineText;

    final greetingBlock = RepaintBoundary(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          Text(
            state.isTemporaryChat ? '不进聊天列表' : _timeGreeting(),
            textAlign: TextAlign.center,
            style: TextStyle(
              fontSize: 12.5,
              fontWeight:
                  state.isTemporaryChat ? FontWeight.w500 : FontWeight.w400,
              letterSpacing: state.isTemporaryChat ? 1.4 : 2.0,
              height: 1.3,
              color: eyebrowColor,
            ),
          ),
          SizedBox(height: ultraCompactStage ? 4.5 : 6.0),
          renderedHeadline,
          if (state.isTemporaryChat)
            Padding(
              padding: const EdgeInsets.only(top: 8.0),
              child: Text(
                '退出时清理聊天、附件和临时工作区。\n原件不删，工作区外的修改不撤回。',
                textAlign: TextAlign.center,
                style: TextStyle(
                  fontSize: 12.0,
                  height: 1.44,
                  letterSpacing: 0.08,
                  color: highContrast
                      ? t.dusk
                      : t.dusk.withValues(alpha: t.isDark ? 0.84 : 0.78),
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

    // ─── 4. Two-Tier Sculpted Liquid Glass Capsules ─────────────────────────
    // Tier 1 (Primary Visual Hero · 40px): Workspace Capsule with concentric 22×22 icon medallion
    // Tier 2 (Secondary Precision Bar · 38px): Airier Segmented Micro-Control Capsule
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

    final workspaceHeroCapsule = _WorkspaceHeroCapsule(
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
      _MicroControlSegment(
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
          final hideLeftTick = permission.risky;
          final hideRightTick = permission.risky || state.isTemporaryChat;
          return Row(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              _HairlineMicroTick(
                color: t.sep,
                highContrast: highContrast,
                hidden: hideLeftTick,
              ),
              _MicroControlSegment(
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
              _HairlineMicroTick(
                color: t.sep,
                highContrast: highContrast,
                hidden: hideRightTick,
              ),
            ],
          );
        },
      ),
      _MicroControlSegment(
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

    final secondaryControlCapsule = _SecondaryControlCapsule(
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
          workspaceHeroCapsule,
          SizedBox(height: ultraCompactStage ? 9.0 : 12.0),
          secondaryControlCapsule,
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

          // Frame-0 golden-horizon composition: keeps the optical relief emblem,
          // Keynote headline, and dual floating capsules poised at the visual focal center
          // with >100px clean air above the composer & Toast band.
          final topRatio = hasAnyBanner ? 0.22 : 0.41;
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

/// Multi-stop optical sky dome atmosphere behind the hero emblem & dual glass capsules:
/// - Light Mode: glacier-sky atmospheric veil cradling a pure porcelain skylight bloom
/// - Dark Mode: velvety midnight ocean volumetric glow with a cool silver-cyan heart
/// Every radial stop fades to same-hue alpha 0 well inside stage edges (zero banding or seams).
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
      painter: _OpticalSkyDomePainter(
        isDark: isDark,
        accent: accent,
        secondaryAccent: secondaryAccent,
        heroFocalY: heroFocalY,
      ),
    );
  }
}

class _OpticalSkyDomePainter extends CustomPainter {
  const _OpticalSkyDomePainter({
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
    final maxSafeR = math.min(cx * 1.18, math.max(cy * 1.12, 165.0));

    if (isDark) {
      // 1. Wide velvety midnight-ocean atmospheric dome
      final domeR = math.min(size.width * 0.80, maxSafeR * 1.38).clamp(160.0, 305.0);
      final domeCenter = Offset(cx, cy + 12.0);
      final domeTint = Color.lerp(accent, const Color(0xFF4CA8FF), 0.30)!;
      canvas.drawCircle(
        domeCenter,
        domeR,
        Paint()
          ..shader = RadialGradient(
            colors: [
              domeTint.withValues(alpha: 0.21),
              domeTint.withValues(alpha: 0.105),
              domeTint.withValues(alpha: 0.042),
              domeTint.withValues(alpha: 0.010),
              domeTint.withValues(alpha: 0.0),
            ],
            stops: const [0.0, 0.28, 0.56, 0.80, 1.0],
          ).createShader(Rect.fromCircle(center: domeCenter, radius: domeR)),
      );

      // 2. Luminous cool silver-cyan heart directly behind the obsidian relief emblem
      final heartR = math.min(domeR * 0.52, 140.0);
      final heartCenter = Offset(cx, cy - 4.0);
      final heartTint = Color.lerp(accent, const Color(0xFFE4F2FF), 0.54)!;
      canvas.drawCircle(
        heartCenter,
        heartR,
        Paint()
          ..shader = RadialGradient(
            colors: [
              heartTint.withValues(alpha: 0.145),
              heartTint.withValues(alpha: 0.048),
              heartTint.withValues(alpha: 0.0),
            ],
            stops: const [0.0, 0.48, 1.0],
          ).createShader(Rect.fromCircle(center: heartCenter, radius: heartR)),
      );

      // 3. Soft lower-left counter-drift supporting the dual glass capsules
      final driftR = math.min(domeR * 0.72, cx * 0.96).clamp(100.0, 200.0);
      final driftCenter = Offset(cx - size.width * 0.10, cy + size.height * 0.21);
      final driftTint = Color.lerp(secondaryAccent, const Color(0xFF7CA6FF), 0.32)!;
      canvas.drawCircle(
        driftCenter,
        driftR,
        Paint()
          ..shader = RadialGradient(
            colors: [
              driftTint.withValues(alpha: 0.072),
              driftTint.withValues(alpha: 0.022),
              driftTint.withValues(alpha: 0.0),
            ],
            stops: const [0.0, 0.52, 1.0],
          ).createShader(Rect.fromCircle(center: driftCenter, radius: driftR)),
      );
    } else {
      // 1. Ethereal brand-sky atmospheric halo (creates genuine luminous contrast around white glass!)
      final skyR = math.min(size.width * 0.76, maxSafeR * 1.28).clamp(145.0, 275.0);
      final skyCenter = Offset(cx, cy + 16.0);
      final skyTint = Color.lerp(accent, const Color(0xFF7CC0FF), 0.34)!;
      canvas.drawCircle(
        skyCenter,
        skyR,
        Paint()
          ..shader = RadialGradient(
            colors: [
              skyTint.withValues(alpha: 0.115),
              skyTint.withValues(alpha: 0.056),
              skyTint.withValues(alpha: 0.018),
              skyTint.withValues(alpha: 0.0),
            ],
            stops: const [0.0, 0.36, 0.70, 1.0],
          ).createShader(Rect.fromCircle(center: skyCenter, radius: skyR)),
      );

      // 2. Pure porcelain zenith skylight centered behind the 76px crystal relief jewel
      final zenithR = math.min(skyR * 0.62, 165.0);
      final zenithCenter = Offset(cx, cy - 8.0);
      canvas.drawCircle(
        zenithCenter,
        zenithR,
        Paint()
          ..shader = RadialGradient(
            colors: [
              Colors.white.withValues(alpha: 0.88),
              Colors.white.withValues(alpha: 0.46),
              Colors.white.withValues(alpha: 0.12),
              Colors.white.withValues(alpha: 0.0),
            ],
            stops: const [0.0, 0.38, 0.72, 1.0],
          ).createShader(Rect.fromCircle(center: zenithCenter, radius: zenithR)),
      );

      // 3. Soft warm-pearl / secondary accent lower drift cradling the floating capsules
      final mistR = math.min(skyR * 0.74, cx * 0.96).clamp(100.0, 195.0);
      final mistCenter = Offset(cx + size.width * 0.08, cy + size.height * 0.22);
      final mistTint = Color.lerp(secondaryAccent, const Color(0xFFAAD2FF), 0.35)!;
      canvas.drawCircle(
        mistCenter,
        mistR,
        Paint()
          ..shader = RadialGradient(
            colors: [
              mistTint.withValues(alpha: 0.075),
              mistTint.withValues(alpha: 0.022),
              mistTint.withValues(alpha: 0.0),
            ],
            stops: const [0.0, 0.54, 1.0],
          ).createShader(Rect.fromCircle(center: mistCenter, radius: mistR)),
      );
    }
  }

  @override
  bool shouldRepaint(covariant _OpticalSkyDomePainter oldDelegate) =>
      oldDelegate.isDark != isDark ||
      oldDelegate.accent != accent ||
      oldDelegate.secondaryAccent != secondaryAccent ||
      (oldDelegate.heroFocalY - heroFocalY).abs() > 0.005;
}

/// Artisan `76×76` Multi-Layer Optical Glass Relief Mascot Emblem:
/// - Outer precision concentric optical micro-orbit rings (`0.75px` 135°-lit squircle + faint horizon)
/// - Brand-tinted environmental levitation shadow (zero muddy black drop shadow!)
/// - `GrassBagFresnelGlassSurface` continuous Apple superellipse with internal 135° sapphire
///   specular meniscus sheen and subtle caustic bottom depth
/// - Gentle `4.6s` sinusoidal breath (strictly respecting Reduce Motion & thermal relief)
class _OpticalReliefMascotEmblem extends StatefulWidget {
  const _OpticalReliefMascotEmblem({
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
  State<_OpticalReliefMascotEmblem> createState() =>
      _OpticalReliefMascotEmblemState();
}

class _OpticalReliefMascotEmblemState extends State<_OpticalReliefMascotEmblem>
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
      duration: const Duration(milliseconds: 4600),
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
  void didUpdateWidget(covariant _OpticalReliefMascotEmblem oldWidget) {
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
    final brandAccent = widget.isTemporaryChat ? t.dusk : t.primary;
    final squircleRadius = (widget.size * 0.31).clamp(17.5, 24.0);
    final mascotInnerSize = (widget.size * 0.62).clamp(35.0, 48.0);
    final orbitCanvasSize = widget.size + 42.0;

    final Color crystalFill;
    if (widget.highContrast || widget.isSolid) {
      crystalFill = widget.isTemporaryChat
          ? Color.alphaBlend(
              t.dusk.withValues(alpha: t.isDark ? 0.22 : 0.11),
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
      crystalFill = Colors.white.withValues(alpha: isFrosted ? 0.145 : 0.095);
    } else {
      crystalFill = Colors.white.withValues(alpha: isFrosted ? 0.94 : 0.88);
    }

    final crystalJewel = CustomPaint(
      // Exterior-only brand-tinted environmental levitation shadow (100% masked outside the
      // translucent glass shape so ZERO dark shadow ever bleeds through the crystal interior!)
      painter: (widget.isSolid || widget.highContrast)
          ? null
          : _ExteriorOnlyGlassShadowPainter(
              borderRadius: squircleRadius,
              isPill: false,
              isDark: t.isDark,
              accent: t.isDark ? haloAccent : brandAccent,
              elevation: 1.0,
            ),
      child: GrassBagGlassTierScope(
        tier: widget.tier,
        child: GrassBagFresnelGlassSurface(
          width: widget.size,
          height: widget.size,
          borderRadius: squircleRadius,
          elevated: false,
          paintTopSheen: false,
          tintColor: crystalFill,
          clipBehavior: Clip.antiAlias,
          child: Stack(
            fit: StackFit.expand,
            alignment: Alignment.center,
            children: [
              // Internal 135° sapphire specular meniscus sheen + subtle caustic bounce (zero double rim!)
              if (!widget.isSolid && !widget.highContrast)
                IgnorePointer(
                  child: CustomPaint(
                    painter: _CrystalReliefSheenPainter(
                      isDark: t.isDark,
                      accent: brandAccent,
                    ),
                  ),
                ),
              Center(
                child: Transform.translate(
                  offset: const Offset(0, -0.5),
                  child: GrassBagMascot(
                    size: mascotInnerSize,
                    withShadow: true,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );

    Widget buildEmblem(double breathWave) {
      final orbitScale = 0.985 + 0.03 * breathWave;
      final orbitOpacity = 0.88 + 0.12 * breathWave;
      final floatDy = (0.5 - breathWave) * 1.8;

      return SizedBox(
        width: widget.size + 24,
        height: widget.size + 14,
        child: Stack(
          clipBehavior: Clip.none,
          alignment: Alignment.center,
          children: [
            // Concentric precision optical micro-orbit rings (Flighty / Apple Watch ceremony)
            if (!widget.isSolid && !widget.highContrast)
              OverflowBox(
                maxWidth: orbitCanvasSize,
                maxHeight: orbitCanvasSize,
                child: Transform.scale(
                  scale: orbitScale,
                  child: SizedBox(
                    width: orbitCanvasSize,
                    height: orbitCanvasSize,
                    child: CustomPaint(
                      painter: _ConcentricOrbitRingsPainter(
                        isDark: t.isDark,
                        accent: haloAccent,
                        innerSize: widget.size,
                        innerRadius: squircleRadius,
                        opacityFactor: orbitOpacity,
                      ),
                    ),
                  ),
                ),
              ),
            Transform.translate(
              offset: Offset(0, floatDy),
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: _bounceMascot,
                child: ListenableBuilder(
                  listenable: _spring,
                  child: crystalJewel,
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
                right: 7,
                bottom: 2,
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

/// Paints an exterior-only brand-tinted environmental levitation shadow behind a
/// translucent Liquid Glass surface using `PathOperation.difference` so ZERO shadow
/// ever bleeds through the translucent glass interior!
class _ExteriorOnlyGlassShadowPainter extends CustomPainter {
  const _ExteriorOnlyGlassShadowPainter({
    required this.borderRadius,
    required this.isPill,
    required this.isDark,
    required this.accent,
    this.elevation = 1.0,
  });

  final double borderRadius;
  final bool isPill;
  final bool isDark;
  final Color accent;
  final double elevation;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty) return;
    final rect = Offset.zero & size;
    final ShapeBorder shape = isPill
        ? const StadiumBorder()
        : RoundedSuperellipseBorder(
            borderRadius: BorderRadius.circular(borderRadius),
          );
    final innerPath = shape.getOuterPath(rect);
    final bleed = 48.0 * elevation;
    final outerBounds = Path()..addRect(rect.inflate(bleed));
    final exteriorOnly = Path.combine(
      PathOperation.difference,
      outerBounds,
      innerPath,
    );

    canvas.save();
    canvas.clipPath(exteriorOnly);

    if (isDark) {
      // Soft backlit brand ambient halo + deep velvet floor lift
      final haloPath = shape.getOuterPath(rect.shift(Offset(0, 2.5 * elevation)));
      canvas.drawPath(
        haloPath,
        Paint()
          ..color = accent.withValues(alpha: 0.22 * elevation)
          ..maskFilter = MaskFilter.blur(BlurStyle.normal, 18.0 * elevation),
      );
      final floorPath = shape.getOuterPath(rect.shift(Offset(0, 9.0 * elevation)));
      canvas.drawPath(
        floorPath,
        Paint()
          ..color = const Color(0xFF01060E).withValues(alpha: 0.44 * elevation)
          ..maskFilter = MaskFilter.blur(BlurStyle.normal, 14.0 * elevation),
      );
    } else {
      // Luminous brand-tinted porcelain ambient lift (zero muddy grey!)
      final wideTint = Color.lerp(accent, const Color(0xFF1A4670), 0.32)!;
      final widePath = shape.getOuterPath(rect.shift(Offset(0, 8.5 * elevation)));
      canvas.drawPath(
        widePath,
        Paint()
          ..color = wideTint.withValues(alpha: 0.14 * elevation)
          ..maskFilter = MaskFilter.blur(BlurStyle.normal, 16.0 * elevation),
      );
      final contactPath = shape.getOuterPath(rect.shift(Offset(0, 3.0 * elevation)));
      canvas.drawPath(
        contactPath,
        Paint()
          ..color = wideTint.withValues(alpha: 0.08 * elevation)
          ..maskFilter = MaskFilter.blur(BlurStyle.normal, 5.5 * elevation),
      );
    }

    canvas.restore();
  }

  @override
  bool shouldRepaint(covariant _ExteriorOnlyGlassShadowPainter oldDelegate) =>
      oldDelegate.borderRadius != borderRadius ||
      oldDelegate.isPill != isPill ||
      oldDelegate.isDark != isDark ||
      oldDelegate.accent != accent ||
      oldDelegate.elevation != elevation;
}

/// Paints ONE pure, harmonious concentric `0.75px` Apple superellipse optical micro-orbit
/// ring (`+18px` outside the 76×76 relief emblem) lit softly from 135° top-left —
/// zero competing circles, exact parallel concentric geometry!
class _ConcentricOrbitRingsPainter extends CustomPainter {
  const _ConcentricOrbitRingsPainter({
    required this.isDark,
    required this.accent,
    required this.innerSize,
    required this.innerRadius,
    required this.opacityFactor,
  });

  final bool isDark;
  final Color accent;
  final double innerSize;
  final double innerRadius;
  final double opacityFactor;

  @override
  void paint(Canvas canvas, Size size) {
    final center = size.center(Offset.zero);

    // Pure concentric Apple RoundedSuperellipse halo (+18px -> exact 9px parallel clearance!)
    final ringSize = innerSize + 18.0;
    final ringRect =
        Rect.fromCenter(center: center, width: ringSize, height: ringSize);
    final ringShape = RoundedSuperellipseBorder(
      borderRadius: BorderRadius.circular(innerRadius + 9.0),
    );
    final ringPath = ringShape.getOuterPath(ringRect);

    final hiColor = isDark
        ? Color.lerp(Colors.white, accent, 0.22)!
        : Colors.white;
    final midColor = isDark
        ? Color.lerp(accent, const Color(0xFF9AC8FF), 0.30)!
        : Color.lerp(accent, const Color(0xFF2D6CA2), 0.25)!;

    canvas.drawPath(
      ringPath,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 0.75
        ..shader = LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: isDark
              ? [
                  hiColor.withValues(alpha: 0.34 * opacityFactor),
                  midColor.withValues(alpha: 0.16 * opacityFactor),
                  midColor.withValues(alpha: 0.055 * opacityFactor),
                  hiColor.withValues(alpha: 0.14 * opacityFactor),
                ]
              : [
                  hiColor.withValues(alpha: 0.88 * opacityFactor),
                  midColor.withValues(alpha: 0.24 * opacityFactor),
                  midColor.withValues(alpha: 0.08 * opacityFactor),
                  hiColor.withValues(alpha: 0.48 * opacityFactor),
                ],
          stops: const [0.0, 0.38, 0.72, 1.0],
        ).createShader(ringRect),
    );
  }

  @override
  bool shouldRepaint(covariant _ConcentricOrbitRingsPainter oldDelegate) =>
      oldDelegate.isDark != isDark ||
      oldDelegate.accent != accent ||
      oldDelegate.innerSize != innerSize ||
      (oldDelegate.opacityFactor - opacityFactor).abs() > 0.005;
}

/// Paints internal sapphire-crystal transmission depth + 135° top-left optical meniscus sheen
/// inside the 76×76 relief glass mascot tile (zero redundant inner rim stroke!).
class _CrystalReliefSheenPainter extends CustomPainter {
  const _CrystalReliefSheenPainter({
    required this.isDark,
    required this.accent,
  });

  final bool isDark;
  final Color accent;

  @override
  void paint(Canvas canvas, Size size) {
    final rect = Offset.zero & size;

    // 1. Silky 135° internal optical transmission & faint bottom caustic bounce
    canvas.drawRect(
      rect,
      Paint()
        ..shader = LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: isDark
              ? [
                  Colors.white.withValues(alpha: 0.11),
                  Colors.white.withValues(alpha: 0.015),
                  accent.withValues(alpha: 0.04),
                  accent.withValues(alpha: 0.11),
                ]
              : [
                  Colors.white.withValues(alpha: 0.65),
                  Colors.white.withValues(alpha: 0.10),
                  accent.withValues(alpha: 0.03),
                  accent.withValues(alpha: 0.08),
                ],
          stops: const [0.0, 0.36, 0.72, 1.0],
        ).createShader(rect),
    );

    // 2. Soft top-left elliptical optical meniscus highlight (real curved sapphire crystal)
    final glossCenter = Offset(size.width * 0.26, size.height * 0.14);
    final glossR = size.width * 0.54;
    canvas.drawCircle(
      glossCenter,
      glossR,
      Paint()
        ..shader = RadialGradient(
          colors: [
            Colors.white.withValues(alpha: isDark ? 0.14 : 0.56),
            Colors.white.withValues(alpha: isDark ? 0.035 : 0.16),
            Colors.white.withValues(alpha: 0.0),
          ],
          stops: const [0.0, 0.45, 1.0],
        ).createShader(Rect.fromCircle(center: glossCenter, radius: glossR)),
    );
  }

  @override
  bool shouldRepaint(covariant _CrystalReliefSheenPainter oldDelegate) =>
      oldDelegate.isDark != isDark || oldDelegate.accent != accent;
}

/// Paints an ultra-crisp `0.6px` top-edge specular crown highlight on the primary `40px`
/// Workspace Hero Capsule so it visually leads the lighter `38px` micro-control bar below.
class _PillTopCrownPainter extends CustomPainter {
  const _PillTopCrownPainter({
    required this.isDark,
    required this.tint,
  });

  final bool isDark;
  final Color tint;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.width < 24 || size.height < 12) return;
    final r = size.height * 0.5;
    final startX = r * 0.85;
    final endX = size.width - r * 0.85;
    if (endX <= startX) return;
    final rect = Rect.fromLTWH(startX, 0.0, endX - startX, 1.2);
    canvas.drawLine(
      Offset(startX, 0.55),
      Offset(endX, 0.55),
      Paint()
        ..strokeWidth = 0.6
        ..strokeCap = StrokeCap.round
        ..shader = LinearGradient(
          colors: [
            Colors.white.withValues(alpha: 0.0),
            Color.lerp(Colors.white, tint, isDark ? 0.14 : 0.0)!
                .withValues(alpha: isDark ? 0.36 : 0.95),
            Color.lerp(Colors.white, tint, isDark ? 0.10 : 0.0)!
                .withValues(alpha: isDark ? 0.22 : 0.72),
            Colors.white.withValues(alpha: 0.0),
          ],
          stops: const [0.0, 0.28, 0.72, 1.0],
        ).createShader(rect),
    );
  }

  @override
  bool shouldRepaint(covariant _PillTopCrownPainter oldDelegate) =>
      oldDelegate.isDark != isDark || oldDelegate.tint != tint;
}

/// Tier-1 Primary Hero Workspace Capsule (`height: 40px`, concentric `22×22` icon medallion,
/// `0.6px` top-edge specular crown highlight, and subtle brand-tinted ambient levitation shadow).
class _WorkspaceHeroCapsule extends StatelessWidget {
  const _WorkspaceHeroCapsule({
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
    final accent = isTemporaryChat ? t.dusk : t.primary;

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
            ? (isFrosted ? 0.26 : 0.19)
            : (isFrosted ? 0.17 : 0.12),
      );
    } else if (t.isDark) {
      fill = Colors.white.withValues(alpha: isFrosted ? 0.145 : 0.095);
    } else {
      fill = Colors.white.withValues(alpha: isFrosted ? 0.93 : 0.86);
    }

    final Color fg = isTemporaryChat
        ? (t.isDark ? Colors.white.withValues(alpha: 0.96) : t.dusk)
        : (highContrast
            ? t.text
            : (t.isDark ? const Color(0xFFF5F9FF) : const Color(0xFF101D2B)));
    final Color badgeBg = isTemporaryChat
        ? t.dusk
        : accent.withValues(alpha: t.isDark ? 0.22 : 0.12);
    final Color iconColor = isTemporaryChat
        ? Colors.white
        : (t.isDark ? Color.lerp(t.primaryHi, Colors.white, 0.18)! : t.primary);
    final Color chevronColor = isTemporaryChat
        ? (t.isDark
            ? Colors.white.withValues(alpha: 0.78)
            : t.dusk.withValues(alpha: 0.78))
        : (highContrast
            ? t.text2
            : t.text.withValues(alpha: t.isDark ? 0.46 : 0.40));

    final scaleFactor = MediaQuery.textScalerOf(context).scale(14.0) / 14.0;
    final innerRow = Row(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.center,
      children: [
        // Concentric 22×22 soft frosted circular medallion inside 40px pill (9px exact inset!)
        Container(
          width: 22.0,
          height: 22.0,
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            color: badgeBg,
          ),
          alignment: Alignment.center,
          child: isTemporaryChat
              ? Icon(CupertinoIcons.eye_slash_fill, size: 12.0, color: iconColor)
              : (isConnecting
                  ? GrassBagStatusDot(color: t.primary, pulsing: true, size: 6.5)
                  : Icon(CupertinoIcons.folder, size: 12.5, color: iconColor)),
        ),
        const SizedBox(width: 8.5),
        ConstrainedBox(
          constraints: BoxConstraints(
            maxWidth: (210.0 * scaleFactor).clamp(210.0, 290.0),
          ),
          child: Text(
            label,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: 14.0,
              fontWeight: FontWeight.w500,
              letterSpacing: -0.15,
              height: 1.2,
              color: fg,
            ),
          ),
        ),
        const SizedBox(width: 7.0),
        Icon(
          isTemporaryChat ? CupertinoIcons.xmark : CupertinoIcons.chevron_down,
          size: isTemporaryChat ? 11.0 : 10.0,
          color: chevronColor,
        ),
      ],
    );

    final surface = CustomPaint(
      // Exterior-only brand-tinted ambient lift shadow (zero shadow bleed inside the pill!)
      painter: (isSolid || highContrast)
          ? null
          : _ExteriorOnlyGlassShadowPainter(
              borderRadius: 999.0,
              isPill: true,
              isDark: t.isDark,
              accent: accent,
              elevation: 0.72,
            ),
      child: GrassBagGlassTierScope(
        tier: tier,
        child: GrassBagFresnelGlassSurface(
          height: scaleFactor > 1.2 ? null : 40.0,
          isPill: true,
          elevated: false,
          paintTopSheen: false,
          tintColor: fill,
          clipBehavior: Clip.antiAlias,
          child: CustomPaint(
            foregroundPainter: (!isSolid && !highContrast)
                ? _PillTopCrownPainter(isDark: t.isDark, tint: accent)
                : null,
            child: Padding(
              padding: EdgeInsets.only(
                left: 9.0,
                right: 13.5,
                top: scaleFactor > 1.2 ? 8.0 : 0.0,
                bottom: scaleFactor > 1.2 ? 8.0 : 0.0,
              ),
              child: innerRow,
            ),
          ),
        ),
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

/// Tier-2 Secondary Precision Micro-Control Capsule (`height: 38px`):
/// deliberately half a visual step airier and lighter than the `40px` Workspace Hero
/// Capsule above so the two-capsule stack exhibits clear Apple primary/secondary hierarchy.
class _SecondaryControlCapsule extends StatelessWidget {
  const _SecondaryControlCapsule({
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
      fill = Colors.white.withValues(alpha: isFrosted ? 0.095 : 0.048);
    } else {
      fill = Colors.white.withValues(alpha: isFrosted ? 0.78 : 0.56);
    }

    if (wrapMode) {
      return GrassBagGlassTierScope(
        tier: tier,
        child: GrassBagFresnelGlassSurface(
          borderRadius: 20.0,
          elevated: false,
          paintTopSheen: false,
          padding: const EdgeInsets.symmetric(horizontal: 8.0, vertical: 5.0),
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
          height: 38.0,
          isPill: true,
          elevated: false,
          paintTopSheen: false,
          padding: const EdgeInsets.symmetric(horizontal: 4.0, vertical: 3.5),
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

/// Precision segment inside [_SecondaryControlCapsule]:
/// uniform `13.5px` icons, exact vertical centering, calm secondary weight at rest,
/// and a concentric inset liquid-tinted capsule when activated (e.g. Temporary Chat / risky permission).
class _MicroControlSegment extends StatelessWidget {
  const _MicroControlSegment({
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
          ? Colors.white.withValues(alpha: 0.78)
          : t.text.withValues(alpha: 0.76);
      iconColor = t.isDark
          ? Colors.white.withValues(alpha: 0.62)
          : Color.lerp(t.text, t.primary, 0.22)!.withValues(alpha: 0.70);
    }

    final Color bgColor;
    final BorderSide side;
    if (activeTone) {
      bgColor = t.dusk.withValues(alpha: t.isDark ? 0.34 : 0.16);
      side = highContrast
          ? BorderSide(color: t.dusk, width: 1.0)
          : BorderSide(
              color: t.isDark
                  ? Colors.white.withValues(alpha: 0.18)
                  : t.dusk.withValues(alpha: 0.24),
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
        ? fgColor.withValues(alpha: 0.76)
        : (highContrast
            ? t.text2
            : t.text.withValues(alpha: t.isDark ? 0.36 : 0.32));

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
          minHitHeight: 38,
          child: AnimatedContainer(
            duration: GrassBagMotion.duration(
              context,
              const Duration(milliseconds: 190),
            ),
            curve: Curves.easeOutCubic,
            padding: EdgeInsets.symmetric(
              horizontal: compact ? 8.5 : 11.0,
              vertical: 6.0,
            ),
            decoration: ShapeDecoration(
              color: bgColor,
              shape: StadiumBorder(side: side),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.center,
              children: [
                Icon(icon, size: 13.5, color: iconColor),
                SizedBox(width: compact ? 4.5 : 5.0),
                ConstrainedBox(
                  constraints: BoxConstraints(
                    maxWidth: (118.0 *
                            (MediaQuery.textScalerOf(context).scale(13.0) / 13.0))
                        .clamp(118.0, 220.0),
                  ),
                  child: Text(
                    label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: compact ? 12.2 : 12.6,
                      fontWeight: isLit ? FontWeight.w600 : FontWeight.w500,
                      letterSpacing: -0.08,
                      height: 1.2,
                      color: fgColor,
                    ),
                  ),
                ),
                if (showChevron) ...[
                  const SizedBox(width: 3.5),
                  Icon(
                    CupertinoIcons.chevron_down,
                    size: 9.0,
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

/// Ultra-delicate `10px × 0.5px` hairline micro-tick separating segments inside the
/// secondary precision bar; fades smoothly to transparent next to lit inner capsules.
class _HairlineMicroTick extends StatelessWidget {
  const _HairlineMicroTick({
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
      width: highContrast ? 0.85 : 0.5,
      height: 10.0,
      margin: const EdgeInsets.symmetric(horizontal: 1.5),
      color: hidden
          ? color.withValues(alpha: 0.0)
          : color.withValues(alpha: highContrast ? 0.82 : 0.40),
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
