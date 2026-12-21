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

/// Apple-inspired serene New Chat welcome canvas (Deference · Clarity · Optical Depth):
/// - 70%+ open gallery whitespace layered with an understated multi-stop optical atmosphere
/// - Frameless floating [GrassBagMascot] silhouette at the 38%–42% golden optical anchor
///   with a whisper-soft dual-layer ambient halo and gentle sinusoidal breathing
/// - Restrained Apple typography (tracked-out micro greeting without noisy dots + light-medium title)
/// - Zero suggestion cards, zero mis-tap tiles, zero floating tip tickers, zero central form boxes
/// - Quiet frameless context micro-bar docked cleanly just above the bottom composer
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

  /// Kept for caller compatibility; suggestion cards are intentionally removed.
  final ValueChanged<String> onSuggestionTap;

  /// Kept for caller compatibility; suggestion cards are intentionally removed.
  final ValueChanged<String>? onPrefillSuggestion;
  final VoidCallback? onOpenModelSettings;
  final VoidCallback? onOpenHostSettings;
  final VoidCallback? onOpenDiagnostics;
  final bool keyboardOpen;

  /// Smooth continuous keyboard-elevation progress `0.0` (closed) → `1.0` (open).
  /// Used when [keyboardProgressListenable] is not supplied (e.g., standalone / tests).
  final double keyboardProgress;

  /// Optional 120Hz spring-driven progress listenable so IME choreography updates
  /// pure GPU transforms & opacities with zero full-widget rebuilds or layout jitter.
  final ValueListenable<double>? keyboardProgressListenable;

  /// Optional visible stage height between top floating chrome and bottom composer.
  /// Lets the welcome canvas span the gallery cleanly so the hero anchors at ~39%
  /// optical center and the quiet context micro-bar sits just above the composer.
  final double? availableHeight;

  /// Reports resting hero section height to the parent stage for monotonic IME glide.
  final ValueChanged<double>? onHeroHeightChanged;

  /// Kept for caller compatibility (reports 0 when no deck exists).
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
    final compactStage = effectiveAvailH < 520.0;
    final ultraCompactStage = effectiveAvailH < 400.0;

    final mascotSize = ultraCompactStage ? 48.0 : (compactStage ? 54.0 : 60.0);
    final heroTitleSize = ultraCompactStage ? 21.5 : (compactStage ? 23.0 : 25.0);
    final afterMascotGap = ultraCompactStage ? 11.0 : (compactStage ? 14.0 : 17.0);

    final greetingColor = highContrast
        ? t.text2
        : (state.isTemporaryChat
            ? t.dusk.withValues(alpha: t.isDark ? 0.88 : 0.84)
            : t.text.withValues(alpha: t.isDark ? 0.50 : 0.48));
    final headlineColor = highContrast
        ? t.text
        : (t.isDark
            ? t.text.withValues(alpha: 0.95)
            : Color.lerp(t.text, const Color(0xFF101822), 0.30)!);

    // Frameless floating mascot with whisper-soft dual-layer optical halo
    final mascotHero = RepaintBoundary(
      child: _AmbientMascotEmblem(
        size: mascotSize,
        isSolid: isSolid,
        highContrast: highContrast,
        isTemporaryChat: state.isTemporaryChat,
      ),
    );

    // Restrained Apple typography block (zero status dot, refined weight & tracking)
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
              letterSpacing: state.isTemporaryChat ? 0.9 : 1.5,
              height: 1.3,
              color: greetingColor,
            ),
          ),
          SizedBox(height: ultraCompactStage ? 5.0 : 7.0),
          Text(
            state.isTemporaryChat ? '临时聊天' : '今天想做点什么？',
            textAlign: TextAlign.center,
            style: TextStyle(
              fontSize: heroTitleSize,
              fontWeight: FontWeight.w400,
              letterSpacing: -0.45,
              height: 1.24,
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
                  fontSize: 12.0,
                  height: 1.42,
                  letterSpacing: 0.05,
                  color: highContrast
                      ? t.dusk
                      : t.dusk.withValues(alpha: t.isDark ? 0.86 : 0.82),
                  fontWeight: FontWeight.w400,
                ),
              ),
            ),
        ],
      ),
    );

    // Actionable status / onboarding banners (preserved cleanly when needed)
    Widget buildOptionalBanners() {
      if (showRemoteStatusBanner) {
        return Padding(
          padding: const EdgeInsets.only(top: 20),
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
          padding: const EdgeInsets.only(top: 20),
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
          padding: const EdgeInsets.only(top: 20),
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

    // Quiet Dock Above Composer — frameless horizontal optical micro-row:
    // [ Workspace micro-capsule ]  |  标准模式  |  工作区内修改  |  临时聊天
    final workspaceLabel = state.isTemporaryChat
        ? '退出临时聊天'
        : (state.activeWorkspace.isEmpty
            ? ((isLocalTransientBooting ||
                    isHostTransientConnecting ||
                    state.hydratingDomains)
                ? (state.hostIsLocal
                    ? '连接本机…'
                    : '连接 ${state.hostName}…')
                : '选择工作区')
            : (state.hostIsLocal
                ? state.activeWorkspace
                : '${state.activeWorkspace} · ${state.hostName}'));

    final workspaceAnchor = _WorkspaceMicroCapsule(
      key: const ValueKey('empty-workspace-anchor'),
      label: workspaceLabel,
      tier: effectiveTier,
      highContrast: highContrast,
      isTemporaryChat: state.isTemporaryChat,
      isConnecting: !state.isTemporaryChat &&
          (isLocalTransientBooting ||
              (isHostTransientConnecting && state.activeWorkspace.isNotEmpty)),
      tooltip: state.isTemporaryChat ? '退出临时聊天并清理临时内容' : '切换当前工作区',
      onTap: state.isTemporaryChat
          ? () => ctrl.exitTemporaryChat()
          : () => (state.activeWorkspace.isEmpty &&
                  (isHostTransientConnecting || state.hydratingDomains))
              ? showHostQuickSheet(context, ref)
              : showWorkspaceSheet(context, ref),
    );

    final dockTextScale = MediaQuery.textScalerOf(context).scale(12.0) / 12.0;
    final dockItems = <Widget>[
      workspaceAnchor,
      _QuietTick(
        color: t.sep,
        highContrast: highContrast,
        margin: const EdgeInsets.only(left: 7.0, right: 3.0),
      ),
      _QuietContextTrigger(
        key: const ValueKey('empty-chat-preset'),
        label: state.activePreset.name,
        tooltip: '切换对话模式',
        highContrast: highContrast,
        onTap: () => showPresetSheet(context, ref),
      ),
      _QuietTick(color: t.sep, highContrast: highContrast),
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
          return _QuietContextTrigger(
            key: const ValueKey('empty-chat-permission'),
            icon: permission.risky
                ? CupertinoIcons.exclamationmark_shield_fill
                : null,
            label: permission.label,
            tooltip: '调整操作权限',
            warnTone: permission.risky,
            highContrast: highContrast,
            onTap: () => showPermissionSheet(context, ref),
          );
        },
      ),
      _QuietTick(color: t.sep, highContrast: highContrast),
      _QuietContextTrigger(
        key: const ValueKey('empty-temp-chat-toggle'),
        icon: state.isTemporaryChat ? CupertinoIcons.eye_slash_fill : null,
        label: '临时聊天',
        tooltip: state.isTemporaryChat ? '关闭临时聊天' : '开启临时聊天（不写入历史）',
        activeTone: state.isTemporaryChat,
        highContrast: highContrast,
        onTap: () => ctrl.toggleTemporaryChatMode(),
      ),
    ];

    final quietContextDock = RepaintBoundary(
      key: const ValueKey('empty-quiet-context-dock'),
      child: Center(
        child: dockTextScale > 1.25
            ? Wrap(
                alignment: WrapAlignment.center,
                crossAxisAlignment: WrapCrossAlignment.center,
                spacing: 1.0,
                runSpacing: 6.0,
                children: dockItems,
              )
            : SizedBox(
                height: 40.0,
                child: FittedBox(
                  fit: BoxFit.scaleDown,
                  alignment: Alignment.center,
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.center,
                    children: dockItems,
                  ),
                ),
              ),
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
            const SizedBox(height: 20),
          ],
          mascotHero,
          SizedBox(height: afterMascotGap),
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
          // Inside GrassBagShell's _KeyboardAwareEmptyStage (parent is already scrollable).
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

        // Report empty deck height (0) to keep parent telemetry consistent.
        final deckSentinel = _MeasureBoxHeight(
          onHeightChanged: onDeckHeightChanged,
          child: const SizedBox.shrink(),
        );

        Widget buildStageBody() {
          if (fullStageHeight == null) {
            // Compact / keyboard-open / unbounded scroll layout: natural airy rhythm.
            return Center(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 560),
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
                    SizedBox(height: ultraCompactStage ? 20.0 : 28.0),
                    quietContextDock,
                    deckSentinel,
                  ],
                ),
              ),
            );
          }

          // Full-stage Apple gallery composition measured synchronously from real child heights:
          // - Exact Hero + Dock layout on Frame 0 (zero estimated-height guesswork, zero 2× font clip!)
          // - Top ratio 0.24 puts the mascot+title optical center right at ~38%–40% of the full screen
          // - Quiet Context Micro-Bar anchors cleanly ~12–16px above the bottom composer
          final topRatio = hasAnyBanner ? 0.18 : 0.24;
          final stageContent = Center(
            child: ConstrainedBox(
              constraints: BoxConstraints(
                maxWidth: 560,
                minHeight: fullStageHeight,
              ),
              child: _EmptyGalleryLayout(
                minHeight: fullStageHeight,
                topRatio: topRatio,
                minGap: 24.0,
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
                            heroFocalY: (hasAnyBanner ? 0.24 : 0.29),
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
                    quietContextDock,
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

/// Single-pass synchronous Apple gallery stage layout:
/// measures exact [hero] and [dock] heights on Frame 0 so [hero] sits at the golden
/// optical anchor (`freeSpace * topRatio`), [dock] anchors cleanly just above the composer,
/// 2× accessibility text never pushes the dock off-screen unexpectedly, and 120Hz IME
/// choreography smoothly glides both layers via pure offset interpolation!
class _EmptyGalleryLayout extends MultiChildRenderObjectWidget {
  _EmptyGalleryLayout({
    required this.minHeight,
    required this.topRatio,
    required this.minGap,
    required this.kbProgress,
    required this.kbProgressListenable,
    required Widget atmosphere,
    required Widget hero,
    required Widget dock,
  }) : super(children: [atmosphere, hero, dock]);

  final double minHeight;
  final double topRatio;
  final double minGap;
  final double kbProgress;
  final ValueListenable<double>? kbProgressListenable;

  @override
  RenderObject createRenderObject(BuildContext context) =>
      _RenderEmptyGalleryLayout(
        minHeight: minHeight,
        topRatio: topRatio,
        minGap: minGap,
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
      ..minGap = minGap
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
    required double minGap,
    required double kbProgress,
    required ValueListenable<double>? kbProgressListenable,
  })  : _minHeight = minHeight,
        _topRatio = topRatio,
        _minGap = minGap,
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

  double _minGap;
  set minGap(double v) {
    if ((_minGap - v).abs() <= 0.1) return;
    _minGap = v;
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
    final freeSpace = math.max(0.0, _minHeight - heroH - dockH - _minGap);
    final restHeroY = freeSpace * _topRatio;
    final restDockY = math.max(restHeroY + heroH + _minGap, _minHeight - dockH);
    final totalH = math.max(_minHeight, restDockY + dockH);

    final p = (_kbProgressListenable?.value ?? _kbProgress).clamp(0.0, 1.0);
    final openDockY = heroH + 20.0;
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

/// Whisper-delicate optical light field behind the welcome hero.
/// Purely radial gradients that fade to alpha 0 well before canvas edges so
/// they merge seamlessly into [GrassBagCanvasBackground] with zero hard seams.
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
    // Keep every radial field comfortably contained inside the stage so it reaches
    // exact alpha=0.0 before any edge (zero rectangular seam!), and ALWAYS fade to
    // `sameColor.withValues(alpha: 0.0)` (never `Colors.transparent` / black-0) to
    // prevent muddy grey sRGB gradient rings on light porcelain canvases!
    final edgeLimit = math.min(cx, math.max(cy, 120.0));
    final primaryRadius = math.min(size.width * 0.62, edgeLimit * 1.18).clamp(110.0, 240.0);

    // 1. Primary zenith porcelain skylight / midnight cool-silver atmospheric bloom
    final primaryCenter = Offset(cx, cy + 4.0);
    final primaryRect =
        Rect.fromCircle(center: primaryCenter, radius: primaryRadius);
    final primaryTint = isDark
        ? Color.lerp(accent, const Color(0xFFDCEBFF), 0.44)!
        : Colors.white;
    canvas.drawCircle(
      primaryCenter,
      primaryRadius,
      Paint()
        ..shader = RadialGradient(
          colors: isDark
              ? [
                  primaryTint.withValues(alpha: 0.095),
                  primaryTint.withValues(alpha: 0.032),
                  primaryTint.withValues(alpha: 0.0),
                ]
              : [
                  primaryTint.withValues(alpha: 0.72),
                  primaryTint.withValues(alpha: 0.30),
                  primaryTint.withValues(alpha: 0.0),
                ],
          stops: const [0.0, 0.46, 1.0],
        ).createShader(primaryRect),
    );

    // 2. Subtle off-axis sky-tint pool (adds sculptural depth without muddying whitespace)
    final accentCenter = Offset(cx + size.width * 0.14, cy - 12.0);
    final accentRadius = math.min(primaryRadius * 0.82, edgeLimit * 1.02).clamp(90.0, 190.0);
    final accentRect =
        Rect.fromCircle(center: accentCenter, radius: accentRadius);
    canvas.drawCircle(
      accentCenter,
      accentRadius,
      Paint()
        ..shader = RadialGradient(
          colors: [
            accent.withValues(alpha: isDark ? 0.062 : 0.068),
            accent.withValues(alpha: isDark ? 0.018 : 0.020),
            accent.withValues(alpha: 0.0),
          ],
          stops: const [0.0, 0.50, 1.0],
        ).createShader(accentRect),
    );

    // 3. Soft counter-balance pearl mist on the opposite lower-left side
    final balanceCenter = Offset(cx - size.width * 0.16, cy + 36.0);
    final balanceRadius = math.min(primaryRadius * 0.76, cx * 0.92).clamp(85.0, 175.0);
    final balanceRect =
        Rect.fromCircle(center: balanceCenter, radius: balanceRadius);
    final balanceTint = isDark
        ? Color.lerp(secondaryAccent, const Color(0xFFDCEBFF), 0.36)!
        : Color.lerp(secondaryAccent, Colors.white, 0.35)!;
    canvas.drawCircle(
      balanceCenter,
      balanceRadius,
      Paint()
        ..shader = RadialGradient(
          colors: [
            balanceTint.withValues(alpha: isDark ? 0.042 : 0.058),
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

/// Frameless floating [GrassBagMascot] paired with a delicate dual-layer ambient halo
/// and a serene ~4.8s sinusoidal breath (strictly respecting reduceMotion, thermal relief,
/// and deterministic test bindings so `pumpAndSettle` always completes immediately).
class _AmbientMascotEmblem extends StatefulWidget {
  const _AmbientMascotEmblem({
    required this.size,
    required this.isSolid,
    required this.highContrast,
    required this.isTemporaryChat,
  });

  final double size;
  final bool isSolid;
  final bool highContrast;
  final bool isTemporaryChat;

  @override
  State<_AmbientMascotEmblem> createState() => _AmbientMascotEmblemState();
}

class _AmbientMascotEmblemState extends State<_AmbientMascotEmblem>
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
    // Only spin the infinite 4.8s breath ticker on real app bindings when animations
    // are enabled and surfaces are not solid/high-contrast — keeps `pumpAndSettle()` instant!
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
  void didUpdateWidget(covariant _AmbientMascotEmblem oldWidget) {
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
    final haloAccent = widget.isTemporaryChat ? t.dusk : t.primaryHi;
    final outerHaloSize = widget.size * 2.45;
    final innerHaloSize = widget.size * 1.48;

    Widget buildMascotAndHalo(double breathWave) {
      // breathWave in [0.0, 1.0]: smooth sine oscillation
      final haloScale = 0.96 + 0.08 * breathWave;
      final haloOpacityFactor = 0.86 + 0.14 * breathWave;
      final floatDy = (0.5 - breathWave) * 2.6;

      return SizedBox(
        width: widget.size + 28,
        height: widget.size + 12,
        child: Stack(
          clipBehavior: Clip.none,
          alignment: Alignment.center,
          children: [
            // Dual-layer whisper ambient halo (completely omitted in solid / high-contrast;
            // fades to same-hue alpha=0.0 to avoid dark-grey premultiplication rings in Light Mode!)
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
                            alpha: (t.isDark ? 0.14 : 0.76) * haloOpacityFactor,
                          ),
                          (t.isDark ? haloAccent : Colors.white).withValues(
                            alpha: (t.isDark ? 0.045 : 0.30) * haloOpacityFactor,
                          ),
                          (t.isDark ? haloAccent : Colors.white)
                              .withValues(alpha: 0.0),
                        ],
                        stops: const [0.0, 0.50, 1.0],
                      ),
                    ),
                  ),
                ),
              ),
              OverflowBox(
                maxWidth: innerHaloSize,
                maxHeight: innerHaloSize,
                child: Transform.scale(
                  scale: 0.98 + 0.05 * breathWave,
                  child: Container(
                    width: innerHaloSize,
                    height: innerHaloSize,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      gradient: RadialGradient(
                        colors: [
                          haloAccent.withValues(
                            alpha: (t.isDark ? 0.17 : 0.10) * haloOpacityFactor,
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
            // Frameless GrassBag silhouette mascot (zero box!)
            Transform.translate(
              offset: Offset(0, floatDy),
              child: GestureDetector(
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
                        offset: Offset(0, (1.0 - v) * 9.0),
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
                right: 10,
                bottom: 2,
                child: Container(
                  width: 19,
                  height: 19,
                  decoration: BoxDecoration(
                    color: t.dusk,
                    shape: BoxShape.circle,
                    border: Border.all(color: t.bgTop, width: 1.8),
                  ),
                  alignment: Alignment.center,
                  child: const Icon(
                    CupertinoIcons.eye_slash_fill,
                    size: 10.0,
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
      return buildMascotAndHalo(0.5);
    }
    return AnimatedBuilder(
      animation: ctrl,
      builder: (_, __) {
        final wave = 0.5 + 0.5 * math.sin(ctrl.value * math.pi * 2.0);
        return buildMascotAndHalo(wave);
      },
    );
  }
}

/// Refined Apple-precision workspace micro-capsule acting as the primary left anchor
/// of the quiet context micro-bar above the composer.
class _WorkspaceMicroCapsule extends StatelessWidget {
  const _WorkspaceMicroCapsule({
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
      fill = t.cardSolid;
    } else if (isTemporaryChat) {
      fill = t.dusk.withValues(
        alpha: t.isDark
            ? (isFrosted ? 0.20 : 0.14)
            : (isFrosted ? 0.14 : 0.09),
      );
    } else if (t.isDark) {
      fill = Colors.white.withValues(alpha: isFrosted ? 0.12 : 0.078);
    } else {
      fill = Colors.white.withValues(alpha: isFrosted ? 0.84 : 0.72);
    }

    final Color fg = isTemporaryChat
        ? t.dusk
        : (highContrast
            ? t.text
            : t.text.withValues(alpha: t.isDark ? 0.86 : 0.84));
    final Color iconColor = isTemporaryChat
        ? t.dusk
        : (highContrast
            ? t.primary
            : t.primary.withValues(alpha: t.isDark ? 0.90 : 0.86));
    final Color chevronColor = isTemporaryChat
        ? t.dusk.withValues(alpha: 0.72)
        : (highContrast ? t.text2 : t.text3.withValues(alpha: 0.65));

    final innerRow = Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (isTemporaryChat) ...[
          Icon(CupertinoIcons.eye_slash, size: 12.5, color: iconColor),
          const SizedBox(width: 4.5),
        ] else if (isConnecting) ...[
          GrassBagStatusDot(color: t.primary, pulsing: true, size: 6.0),
          const SizedBox(width: 5.5),
        ] else ...[
          Icon(CupertinoIcons.folder, size: 12.8, color: iconColor),
          const SizedBox(width: 5.0),
        ],
        ConstrainedBox(
          constraints: BoxConstraints(
            maxWidth: isTemporaryChat
                ? 220.0
                : (112.0 * (MediaQuery.textScalerOf(context).scale(12.0) / 12.0))
                    .clamp(112.0, 200.0),
          ),
          child: Text(
            label,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: 12.0,
              fontWeight: FontWeight.w500,
              letterSpacing: -0.1,
              height: 1.2,
              color: fg,
            ),
          ),
        ),
        const SizedBox(width: 3.5),
        Icon(
          isTemporaryChat ? CupertinoIcons.xmark : CupertinoIcons.chevron_down,
          size: isTemporaryChat ? 10.5 : 9.5,
          color: chevronColor,
        ),
      ],
    );

    final Widget surface;
    if (highContrast) {
      surface = Container(
        padding: const EdgeInsets.symmetric(horizontal: 10.0, vertical: 5.5),
        decoration: ShapeDecoration(
          color: fill,
          shape: StadiumBorder(
            side: BorderSide(color: t.sepStrong, width: 1.0),
          ),
        ),
        child: innerRow,
      );
    } else {
      surface = GrassBagGlassTierScope(
        tier: tier,
        child: GrassBagFresnelGlassSurface(
          isPill: true,
          elevated: false,
          paintTopSheen: false,
          padding: const EdgeInsets.symmetric(horizontal: 10.0, vertical: 5.5),
          tintColor: fill,
          clipBehavior: Clip.antiAlias,
          child: innerRow,
        ),
      );
    }

    return Semantics(
      button: true,
      label: tooltip,
      child: Tooltip(
        message: tooltip,
        child: GrassBagSpringTap(
          onTap: onTap,
          pressedScale: 0.95,
          enablePointerGlow: false,
          haptic: true,
          minHitHeight: 40,
          child: surface,
        ),
      ),
    );
  }
}

/// Borderless quiet context trigger sitting beside the workspace micro-capsule.
/// Inactive state stays whisper-quiet with zero box clutter; active temporary chat
/// or risky permission elevates gracefully into a soft semantic micro-pill.
class _QuietContextTrigger extends StatelessWidget {
  const _QuietContextTrigger({
    super.key,
    required this.label,
    required this.tooltip,
    required this.onTap,
    this.icon,
    this.warnTone = false,
    this.activeTone = false,
    this.highContrast = false,
  });

  final IconData? icon;
  final String label;
  final String tooltip;
  final VoidCallback onTap;
  final bool warnTone;
  final bool activeTone;
  final bool highContrast;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final Color fgColor;
    if (warnTone) {
      fgColor = t.warn;
    } else if (activeTone) {
      fgColor = t.dusk;
    } else if (highContrast) {
      fgColor = t.text;
    } else {
      fgColor = t.text.withValues(alpha: t.isDark ? 0.62 : 0.62);
    }

    final Color bgColor;
    final BorderSide side;
    if (activeTone) {
      bgColor = t.dusk.withValues(alpha: t.isDark ? 0.22 : 0.13);
      side = highContrast
          ? BorderSide(color: t.dusk, width: 1.0)
          : BorderSide(
              color: t.dusk.withValues(alpha: t.isDark ? 0.34 : 0.24),
              width: 0.5,
            );
    } else if (warnTone) {
      bgColor = t.warnSoft;
      side = highContrast
          ? BorderSide(color: t.warn, width: 1.0)
          : BorderSide(
              color: t.warn.withValues(alpha: t.isDark ? 0.34 : 0.24),
              width: 0.5,
            );
    } else {
      bgColor = Colors.transparent;
      side = BorderSide.none;
    }

    final bool hasPill = activeTone || warnTone;
    return Semantics(
      button: true,
      selected: activeTone,
      label: tooltip,
      child: Tooltip(
        message: tooltip,
        child: GrassBagSpringTap(
          onTap: onTap,
          pressedScale: 0.94,
          enablePointerGlow: false,
          haptic: true,
          minHitHeight: 40,
          child: AnimatedContainer(
            duration: GrassBagMotion.duration(
              context,
              const Duration(milliseconds: 180),
            ),
            curve: Curves.easeOutCubic,
            padding: EdgeInsets.symmetric(
              horizontal: hasPill ? 8.5 : 5.5,
              vertical: 5.0,
            ),
            decoration: ShapeDecoration(
              color: bgColor,
              shape: StadiumBorder(side: side),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (icon != null) ...[
                  Icon(icon, size: 11.8, color: fgColor),
                  const SizedBox(width: 4.0),
                ],
                ConstrainedBox(
                  constraints: BoxConstraints(
                    maxWidth: (116.0 *
                            (MediaQuery.textScalerOf(context).scale(12.0) / 12.0))
                        .clamp(116.0, 220.0),
                  ),
                  child: Text(
                    label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 11.8,
                      fontWeight: (activeTone || warnTone)
                          ? FontWeight.w500
                          : FontWeight.w400,
                      letterSpacing: -0.05,
                      height: 1.2,
                      color: fgColor,
                    ),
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

/// Hairline 0.5px vertical micro-tick separating items on the quiet context bar.
class _QuietTick extends StatelessWidget {
  const _QuietTick({
    required this.color,
    this.highContrast = false,
    this.margin = const EdgeInsets.symmetric(horizontal: 4.0),
  });

  final Color color;
  final bool highContrast;
  final EdgeInsetsGeometry margin;

  @override
  Widget build(BuildContext context) {
    return Container(
      width: highContrast ? 0.85 : 0.5,
      height: 10.5,
      margin: margin,
      color: color.withValues(alpha: highContrast ? 0.85 : 0.68),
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
