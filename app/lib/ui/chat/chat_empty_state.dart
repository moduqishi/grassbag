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

/// Quiet Zen Gallery New Chat Welcome Screen (Concept E · GrassBag Native Palette):
/// - Oblique top-left → center museum skylight light field in pure GrassBag native tones
///   (cool porcelain-white & glacier-accent mist in Light Mode, cool moonlight silver &
///   midnight-accent glow in Dark Mode — zero beige/sepia, adaptive across all 6 accents,
///   3 glass tiers, and High Contrast)
/// - Frameless floating `GrassBagMascot` (`56px`) poised in the skylight intersection with
///   a whisper-soft theme-harmonized aura and serene `4.8s` sinusoidal levitation breath
/// - Editorial Songti/Mincho museum typography (`静候此刻，想从哪里开始？`, `w400`, wide tracking,
///   pearl-to-cool-silver ShaderMask sheen in Dark Mode) anchored by a centered `24×0.8px`
///   both-ends fading optical hairline rule
/// - Weightless two-row artisan control cluster:
///   1. Single sleek `36px` Liquid Glass workspace micro-capsule (`GrassBagFresnelGlassSurface`
///      with 135° `0.55px` specular top crown and `>= 44px` comfortable transparent hit target)
///   2. Borderless weightless mist micro-label row (`标准模式 · 工作区内修改 · 临时聊天`) with
///      soft `3px` dots at rest and translucent tinted glass micro-pills smoothly materializing
///      on activated / non-default / risky states
/// - Zero AI suggestion cards, zero extra boxes, untouched `composer_bar.dart`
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

  /// Bundled SIL OFL 1.1 subset of Noto Serif SC Regular
  /// (`assets/fonts/NotoSerifSC-EditorialRegular.ttf`), strictly reserved for static
  /// editorial welcome headlines so Android / ColorOS / iOS / iPadOS / macOS / Web
  /// render identical Simplified Chinese Songti glyphs without depending on macOS-only
  /// system fonts (`Songti SC`).
  ///
  /// Never apply this subset family to dynamic/arbitrary user copy, or missing glyphs
  /// would fall back to system sans-serif and produce mixed-style text.
  static const String editorialSerifFontFamily = 'GrassBagEditorialSerif';
  static const String editorialSerifAssetPath =
      'assets/fonts/NotoSerifSC-EditorialRegular.ttf';
  static const String normalEditorialHeadline = '静候此刻，想从哪里开始？';
  static const String temporaryEditorialHeadline = '片刻私语，阅后无痕';
  static const List<String> editorialHeadlineVariants = <String>[
    normalEditorialHeadline,
    temporaryEditorialHeadline,
  ];

  /// Strict Simplified-Chinese-first editorial Songti fallback chain:
  /// - Resolves the bundled [editorialSerifFontFamily] asset first on every platform
  ///   (including Android / ColorOS devices without system Songti / NotoSerifCJK).
  /// - Deliberately excludes Japanese (`Hiragino Mincho ProN`), Traditional (`Songti TC`,
  ///   `LiSongPro`), and generic Latin `'Georgia'` / `'serif'` aliases so a Simplified
  ///   Chinese headline can never mix serif and sans-serif glyphs (e.g. `语` / `阅` / `开`).
  /// - Always paired with `locale: const Locale('zh', 'Hans')` so multi-region CJK
  ///   collections resolve Simplified Chinese glyph shapes consistently.
  static const List<String> editorialSerifFallback = <String>[
    editorialSerifFontFamily,
    'Songti SC',
    'STSong',
    'Noto Serif CJK SC',
    'Source Han Serif SC',
    'SimSun',
    'PingFang SC',
    'Noto Sans CJK SC',
  ];

  static const Locale _simplifiedChineseLocale = Locale('zh', 'Hans');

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

    // Quiet Zen Gallery vertical rhythm:
    // Normal: 56px Frameless Mascot -> 23px -> 22.5px Songti Poetic Headline -> 13px -> 26x0.9px Hairline -> 26px (+4px hit inset = 30px visual) -> 36px Glass Capsule -> 13px -> Weightless Mist Row
    // Temporary: 56px Frameless Mascot (dusk badge) -> 23px -> 22.5px Songti Headline -> 13px -> 26x0.9px Hairline -> 12px -> Quiet Cleanup Notice -> 22px (+6px hit inset = 28px visual) -> Weightless Mist Row (omits middle capsule)
    final mascotSize = ultraCompactStage ? 46.0 : (compactStage ? 52.0 : 56.0);
    final heroTitleSize = ultraCompactStage ? 19.5 : (compactStage ? 21.0 : 22.5);
    final afterMascotGap = ultraCompactStage ? 14.0 : (compactStage ? 19.0 : 23.0);
    final headlineToHairlineGap = ultraCompactStage ? 10.0 : 13.0;
    final heroToControlsGap = state.isTemporaryChat
        ? (ultraCompactStage ? 14.0 : (compactStage ? 18.0 : 22.0))
        : (ultraCompactStage ? 16.0 : (compactStage ? 22.0 : 26.0));

    final lightHeadlineInk = highContrast
        ? t.text
        : Color.lerp(t.text, const Color(0xFF0E1B2A), 0.25)!;
    final hairlineAccent = state.isTemporaryChat ? t.dusk : t.primary;

    // 1. Frameless Floating Brand Mascot (zero box, zero orbit ring)
    final floatingMascot = RepaintBoundary(
      child: _FramelessFloatingMascot(
        size: mascotSize,
        isSolid: isSolid,
        highContrast: highContrast,
        isTemporaryChat: state.isTemporaryChat,
      ),
    );

    // 2. Editorial Poetic Songti Typography + Centered 24×0.8px Fading Hairline Rule
    final headlineLabel = state.isTemporaryChat
        ? temporaryEditorialHeadline
        : normalEditorialHeadline;
    final headlineText = Text(
      headlineLabel,
      key: const ValueKey('empty-hero-headline'),
      locale: _simplifiedChineseLocale,
      textAlign: TextAlign.center,
      style: TextStyle(
        fontFamily: editorialSerifFontFamily,
        fontFamilyFallback: editorialSerifFallback,
        locale: _simplifiedChineseLocale,
        fontSize: heroTitleSize,
        fontWeight: FontWeight.w400,
        letterSpacing: narrowScreen ? 1.2 : 1.65,
        height: 1.32,
        color: t.isDark
            ? (highContrast ? t.text : Colors.white)
            : (state.isTemporaryChat
                ? Color.lerp(lightHeadlineInk, t.dusk, 0.34)!
                : lightHeadlineInk),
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
                      const Color(0xFFFAF7FF),
                      Color.lerp(Colors.white, t.dusk, 0.26)!,
                    ]
                  : const [
                      Color(0xFFFFFFFF),
                      Color(0xFFEDF4FC),
                      Color(0xFFC8D7E8),
                    ],
              stops: state.isTemporaryChat
                  ? const [0.0, 1.0]
                  : const [0.0, 0.56, 1.0],
            ).createShader(bounds),
            child: headlineText,
          )
        : headlineText;

    final editorialHeader = RepaintBoundary(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16.0),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.center,
          children: [
            renderedHeadline,
            SizedBox(height: headlineToHairlineGap),
            _ZenHairlineRule(
              color: highContrast
                  ? t.text2
                  : Color.lerp(t.text, hairlineAccent, t.isDark ? 0.28 : 0.30)!,
              peakAlpha: highContrast ? 0.56 : (t.isDark ? 0.36 : 0.30),
            ),
            if (state.isTemporaryChat)
              Padding(
                padding: EdgeInsets.only(top: ultraCompactStage ? 9.0 : 12.0),
                child: Text(
                  '退出时清理聊天、附件和临时工作区。\n原件不删，工作区外的修改不撤回。',
                  locale: _simplifiedChineseLocale,
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    locale: _simplifiedChineseLocale,
                    fontSize: 12.0,
                    height: 1.44,
                    letterSpacing: 0.12,
                    color: highContrast
                        ? t.dusk
                        : t.dusk.withValues(alpha: t.isDark ? 0.86 : 0.80),
                    fontWeight: FontWeight.w400,
                  ),
                ),
              ),
          ],
        ),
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

    // ─── 4. Weightless Artisan Control Cluster ───────────────────────────────
    // Row 1 (normal mode only): Single sleek 36px Liquid Glass Workspace Micro-Capsule (44px hit target).
    // Omitted in temporary chat mode (temporary chat runs in an isolated workspace and cannot switch workspaces;
    // users exit cleanly via the highlighted「临时聊天」mist chip below or top-bar controls).
    // Row 2: Borderless weightless mist micro-label row (标准模式 · 工作区内修改 · 临时聊天)
    final workspaceConnecting = !state.isTemporaryChat &&
        (isLocalTransientBooting ||
            isHostTransientConnecting ||
            state.hydratingDomains);
    final workspaceLabel = state.activeWorkspace.isEmpty
        ? (workspaceConnecting
            ? (state.hostIsLocal ? '连接本机…' : '连接 ${state.hostName}…')
            : '选择工作区')
        : (state.hostIsLocal
            ? state.activeWorkspace
            : '${state.activeWorkspace} · ${state.hostName}');

    final workspaceMicroCapsule = _WorkspaceZenCapsule(
      key: const ValueKey('empty-workspace-anchor'),
      label: workspaceLabel,
      tier: effectiveTier,
      highContrast: highContrast,
      isConnecting: workspaceConnecting && state.activeWorkspace.isNotEmpty,
      tooltip: '切换当前工作区',
      onTap: () => (state.activeWorkspace.isEmpty &&
              (isHostTransientConnecting || state.hydratingDomains))
          ? showHostQuickSheet(context, ref)
          : showWorkspaceSheet(context, ref),
    );

    final mistTextScale = MediaQuery.textScalerOf(context).scale(12.5) / 12.5;
    final isNonDefaultPreset =
        state.activePreset.id.isNotEmpty && state.activePreset.id != 'standard';
    final mistItems = <Widget>[
      _ZenMistMicroAction(
        key: const ValueKey('empty-chat-preset'),
        icon: CupertinoIcons.compass,
        label: state.activePreset.name,
        tooltip: '切换角色预设',
        accentTone: isNonDefaultPreset,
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
          final hideLeftDot = isNonDefaultPreset || permission.risky;
          final hideRightDot = permission.risky || state.isTemporaryChat;
          return Row(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              _ZenMistDot(
                color: t.text,
                highContrast: highContrast,
                hidden: hideLeftDot,
              ),
              _ZenMistMicroAction(
                key: const ValueKey('empty-chat-permission'),
                icon: permission.risky
                    ? CupertinoIcons.exclamationmark_shield_fill
                    : CupertinoIcons.shield,
                label: permission.label,
                tooltip: '调整操作权限',
                warnTone: permission.risky,
                compact: narrowScreen,
                highContrast: highContrast,
                onTap: () => showPermissionSheet(context, ref),
              ),
              _ZenMistDot(
                color: t.text,
                highContrast: highContrast,
                hidden: hideRightDot,
              ),
            ],
          );
        },
      ),
      _ZenMistMicroAction(
        key: const ValueKey('empty-temp-chat-toggle'),
        icon: state.isTemporaryChat
            ? CupertinoIcons.eye_slash_fill
            : CupertinoIcons.eye_slash,
        label: '临时聊天',
        tooltip: state.isTemporaryChat ? '关闭临时聊天' : '开启临时聊天（不写入历史）',
        tempActiveTone: state.isTemporaryChat,
        compact: narrowScreen,
        highContrast: highContrast,
        onTap: () => ctrl.toggleTemporaryChatMode(),
      ),
    ];

    final weightlessMistRow = _ZenMistControlRow(
      wrapMode: mistTextScale > 1.3,
      children: mistItems,
    );

    final quietControlsCluster = RepaintBoundary(
      key: const ValueKey('empty-quiet-context-dock'),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          if (!state.isTemporaryChat) ...[
            workspaceMicroCapsule,
            SizedBox(height: ultraCompactStage ? 4.0 : 6.0),
          ],
          weightlessMistRow,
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
          floatingMascot,
          SizedBox(height: afterMascotGap),
          editorialHeader,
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
                    SizedBox(height: ultraCompactStage ? 12.0 : 18.0),
                    quietControlsCluster,
                    deckSentinel,
                  ],
                ),
              ),
            );
          }

          // Frame-0 golden-horizon composition: keeps the frameless mascot, Songti poem,
          // hairline signature, and weightless controls poised at the museum focal horizon
          // with generous clean air above the composer & host-switch Toast band.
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
                heroToDockGap: heroToControlsGap,
                kbProgress: fallbackProgress,
                kbProgressListenable: listenable,
                atmosphere: (!isSolid && !highContrast)
                    ? IgnorePointer(
                        child: RepaintBoundary(
                          child: _EmptyZenSkylightAtmosphere(
                            isDark: t.isDark,
                            accent: state.isTemporaryChat ? t.dusk : t.primaryHi,
                            secondaryAccent:
                                state.isTemporaryChat ? t.dusk : t.glowBottomLeft,
                            heroFocalY: hasAnyBanner ? 0.26 : 0.35,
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
                    quietControlsCluster,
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
    final openGap = math.max(12.0, _heroToDockGap * 0.68);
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

/// Oblique museum skylight atmosphere in authentic GrassBag native tones:
/// - Light Mode: crisp cool-white oblique top-left → center skylight beam + whisper-cool
///   current accent mist (~5% alpha) — zero beige/yellow, seamless over GrassBag's canvas
/// - Dark Mode: serene cool moonlight silver oblique beam + restrained accent wash (~8% alpha)
///   floating gently over GrassBag's deep midnight-slate canvas
/// All stops interpolate smoothly to same-hue alpha 0 well inside stage edges (zero banding).
class _EmptyZenSkylightAtmosphere extends StatelessWidget {
  const _EmptyZenSkylightAtmosphere({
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
      painter: _ZenSkylightPainter(
        isDark: isDark,
        accent: accent,
        secondaryAccent: secondaryAccent,
        heroFocalY: heroFocalY,
      ),
    );
  }
}

class _ZenSkylightPainter extends CustomPainter {
  const _ZenSkylightPainter({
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

    // Strict geometric safety bounds so EVERY radial glow reaches exact alpha 0.0
    // well BEFORE touching top/left/right/bottom stage edges -> ZERO clip seams!
    final safeHalfW = cx * 0.96;
    final safeTop = math.max(cy, 120.0);

    // 1. Oblique top-left -> center gallery skylight shaft (rotated -22 deg,
    // constrained strictly inside stage bounds so zero horizontal edge clip can occur)
    final beamCenterX = cx - size.width * 0.05;
    final beamCenterY = cy + 28.0;
    final beamScaleX = 0.68;
    final beamScaleY = 1.18;
    // Bound radius so rotated ellipse stays strictly inside [0, width] and [4, height]
    final maxRByTop = (beamCenterY - 6.0) / (beamScaleY * 0.94 + beamScaleX * 0.38);
    final maxRByLeft = (beamCenterX - 4.0) / (beamScaleX * 0.94 + beamScaleY * 0.38);
    final beamRadius = math
        .min(math.min(maxRByTop, maxRByLeft), math.min(size.width * 0.56, 235.0))
        .clamp(110.0, 235.0);

    canvas.save();
    canvas.translate(beamCenterX, beamCenterY);
    canvas.rotate(-22.0 * math.pi / 180.0);
    canvas.scale(beamScaleX, beamScaleY);
    final beamRect = Rect.fromCircle(center: Offset.zero, radius: beamRadius);
    if (isDark) {
      final moonCore = Color.lerp(const Color(0xFFE6F2FF), accent, 0.24)!;
      final moonVeil = Color.lerp(accent, const Color(0xFF84B8EC), 0.32)!;
      canvas.drawCircle(
        Offset.zero,
        beamRadius,
        Paint()
          ..shader = RadialGradient(
            colors: [
              moonCore.withValues(alpha: 0.088),
              moonCore.withValues(alpha: 0.048),
              moonVeil.withValues(alpha: 0.020),
              moonVeil.withValues(alpha: 0.006),
              moonVeil.withValues(alpha: 0.0),
            ],
            stops: const [0.0, 0.30, 0.58, 0.82, 1.0],
          ).createShader(beamRect),
      );
    } else {
      // Pure luminous cool skylight white (ZERO blue donut ring!)
      canvas.drawCircle(
        Offset.zero,
        beamRadius,
        Paint()
          ..shader = RadialGradient(
            colors: [
              Colors.white.withValues(alpha: 0.54),
              Colors.white.withValues(alpha: 0.28),
              Colors.white.withValues(alpha: 0.10),
              Colors.white.withValues(alpha: 0.025),
              Colors.white.withValues(alpha: 0.0),
            ],
            stops: const [0.0, 0.30, 0.58, 0.82, 1.0],
          ).createShader(beamRect),
      );
    }
    canvas.restore();

    // 2. Soft centered skylight wash pool directly behind the frameless mascot
    final poolCenter = Offset(cx, cy - 4.0);
    final poolRadius = math
        .min(math.min(safeHalfW * 0.92, safeTop * 0.88), 162.0)
        .clamp(96.0, 162.0);
    final poolRect = Rect.fromCircle(center: poolCenter, radius: poolRadius);
    if (isDark) {
      final haloTint = Color.lerp(accent, const Color(0xFFDCEEFF), 0.45)!;
      canvas.drawCircle(
        poolCenter,
        poolRadius,
        Paint()
          ..shader = RadialGradient(
            colors: [
              haloTint.withValues(alpha: 0.085),
              haloTint.withValues(alpha: 0.032),
              haloTint.withValues(alpha: 0.008),
              haloTint.withValues(alpha: 0.0),
            ],
            stops: const [0.0, 0.42, 0.74, 1.0],
          ).createShader(poolRect),
      );
    } else {
      canvas.drawCircle(
        poolCenter,
        poolRadius,
        Paint()
          ..shader = RadialGradient(
            colors: [
              Colors.white.withValues(alpha: 0.58),
              Colors.white.withValues(alpha: 0.24),
              Colors.white.withValues(alpha: 0.06),
              Colors.white.withValues(alpha: 0.0),
            ],
            stops: const [0.0, 0.38, 0.72, 1.0],
          ).createShader(poolRect),
      );
    }

    // 3. Whisper-soft theme-accent air mist subtly cradling the workspace glass capsule
    final driftCenter = Offset(cx + size.width * 0.06, cy + size.height * 0.20);
    final driftRadius = math
        .min(safeHalfW * 0.88, 168.0)
        .clamp(92.0, 168.0);
    final driftTint = Color.lerp(
      secondaryAccent,
      isDark ? const Color(0xFF7CA8E8) : accent,
      0.38,
    )!;
    canvas.drawCircle(
      driftCenter,
      driftRadius,
      Paint()
        ..shader = RadialGradient(
          colors: [
            driftTint.withValues(alpha: isDark ? 0.044 : 0.046),
            driftTint.withValues(alpha: isDark ? 0.014 : 0.015),
            driftTint.withValues(alpha: 0.0),
          ],
          stops: const [0.0, 0.54, 1.0],
        ).createShader(Rect.fromCircle(center: driftCenter, radius: driftRadius)),
    );
  }

  @override
  bool shouldRepaint(covariant _ZenSkylightPainter oldDelegate) =>
      oldDelegate.isDark != isDark ||
      oldDelegate.accent != accent ||
      oldDelegate.secondaryAccent != secondaryAccent ||
      (oldDelegate.heroFocalY - heroFocalY).abs() > 0.005;
}

/// Frameless floating `GrassBagMascot` (`54~58px`):
/// - Completely free of boxes, squircle trays, or outer orbit rings
/// - Backed only by a whisper-soft theme-harmonized radial aura glow
/// - Gentle `4.8s` sinusoidal levitation breath (strictly respecting Reduce Motion,
///   Solid/High Contrast, thermal relief, and test determinism) + playful tap spring
class _FramelessFloatingMascot extends StatefulWidget {
  const _FramelessFloatingMascot({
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
  State<_FramelessFloatingMascot> createState() =>
      _FramelessFloatingMascotState();
}

class _FramelessFloatingMascotState extends State<_FramelessFloatingMascot>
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
      spring: GlassSpring.bouncy(duration: const Duration(milliseconds: 520)),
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
  void didUpdateWidget(covariant _FramelessFloatingMascot oldWidget) {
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
    final auraAccent = widget.isTemporaryChat
        ? t.dusk
        : (t.isDark ? t.primaryHi : t.primary);
    final auraDiameter = widget.size * 2.15;

    final mascotCore = GrassBagMascot(
      size: widget.size,
      withShadow: true,
    );

    Widget buildFloating(double breathWave) {
      final floatDy = (0.5 - breathWave) * 3.0;
      final auraScale = 0.96 + 0.06 * breathWave;
      final auraAlphaFactor = 0.86 + 0.14 * breathWave;

      return SizedBox(
        width: widget.size + 20,
        height: widget.size + 10,
        child: Stack(
          clipBehavior: Clip.none,
          alignment: Alignment.center,
          children: [
            if (!widget.isSolid && !widget.highContrast)
              OverflowBox(
                maxWidth: auraDiameter,
                maxHeight: auraDiameter,
                child: Transform.scale(
                  scale: auraScale,
                  child: SizedBox(
                    width: auraDiameter,
                    height: auraDiameter,
                    child: CustomPaint(
                      painter: _MascotAuraPainter(
                        isDark: t.isDark,
                        accent: auraAccent,
                        opacityFactor: auraAlphaFactor,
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
                  child: mascotCore,
                  builder: (_, child) {
                    final v = _spring.value;
                    final clamped = v.clamp(0.0, 1.0);
                    return GrassBagControlledOpacity(
                      opacity: clamped >= 0.995 ? 1.0 : clamped,
                      child: Transform.translate(
                        offset: Offset(0, (1.0 - v) * 7.0),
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
                bottom: 3,
                child: Container(
                  width: 18,
                  height: 18,
                  decoration: BoxDecoration(
                    color: t.dusk,
                    shape: BoxShape.circle,
                    border: Border.all(
                      color: t.isDark
                          ? t.bgTop
                          : Colors.white.withValues(alpha: 0.92),
                      width: 1.6,
                    ),
                  ),
                  alignment: Alignment.center,
                  child: const Icon(
                    CupertinoIcons.eye_slash_fill,
                    size: 9.5,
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
      return buildFloating(0.5);
    }
    return AnimatedBuilder(
      animation: ctrl,
      builder: (_, __) {
        final wave = 0.5 + 0.5 * math.sin(ctrl.value * math.pi * 2.0);
        return buildFloating(wave);
      },
    );
  }
}

/// Whisper-soft theme-harmonized radial aura behind the frameless mascot.
class _MascotAuraPainter extends CustomPainter {
  const _MascotAuraPainter({
    required this.isDark,
    required this.accent,
    required this.opacityFactor,
  });

  final bool isDark;
  final Color accent;
  final double opacityFactor;

  @override
  void paint(Canvas canvas, Size size) {
    final center = size.center(Offset.zero);
    final r = size.width * 0.5;
    final coreColor = isDark
        ? Color.lerp(accent, const Color(0xFFD6ECFF), 0.30)!
        : Color.lerp(accent, const Color(0xFF7CC0F0), 0.32)!;
    canvas.drawCircle(
      center,
      r,
      Paint()
        ..shader = RadialGradient(
          colors: [
            coreColor.withValues(
              alpha: (isDark ? 0.165 : 0.085) * opacityFactor,
            ),
            coreColor.withValues(
              alpha: (isDark ? 0.062 : 0.032) * opacityFactor,
            ),
            coreColor.withValues(alpha: 0.0),
          ],
          stops: const [0.0, 0.48, 1.0],
        ).createShader(Rect.fromCircle(center: center, radius: r)),
    );
  }

  @override
  bool shouldRepaint(covariant _MascotAuraPainter oldDelegate) =>
      oldDelegate.isDark != isDark ||
      oldDelegate.accent != accent ||
      (oldDelegate.opacityFactor - opacityFactor).abs() > 0.005;
}

/// Centered `24px × 0.8px` both-ends fading optical hairline breathing stroke —
/// the signature Quiet Zen Gallery negative-space mark beneath the Songti headline.
class _ZenHairlineRule extends StatelessWidget {
  const _ZenHairlineRule({
    required this.color,
    required this.peakAlpha,
  });

  final Color color;
  final double peakAlpha;

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      width: 26.0,
      height: 2.0,
      child: CustomPaint(
        painter: _ZenHairlineRulePainter(
          color: color,
          peakAlpha: peakAlpha,
        ),
      ),
    );
  }
}

class _ZenHairlineRulePainter extends CustomPainter {
  const _ZenHairlineRulePainter({
    required this.color,
    required this.peakAlpha,
  });

  final Color color;
  final double peakAlpha;

  @override
  void paint(Canvas canvas, Size size) {
    final y = size.height * 0.5;
    final rect = Rect.fromLTWH(0, 0, size.width, size.height);
    canvas.drawLine(
      Offset(0, y),
      Offset(size.width, y),
      Paint()
        ..strokeWidth = 0.9
        ..strokeCap = StrokeCap.round
        ..shader = LinearGradient(
          colors: [
            color.withValues(alpha: 0.0),
            color.withValues(alpha: peakAlpha * 0.55),
            color.withValues(alpha: peakAlpha),
            color.withValues(alpha: peakAlpha * 0.55),
            color.withValues(alpha: 0.0),
          ],
          stops: const [0.0, 0.24, 0.5, 0.76, 1.0],
        ).createShader(rect),
    );
  }

  @override
  bool shouldRepaint(covariant _ZenHairlineRulePainter oldDelegate) =>
      oldDelegate.color != color ||
      (oldDelegate.peakAlpha - peakAlpha).abs() > 0.005;
}

/// Paints an exterior-only cool ambient shadow strictly outside a translucent
/// Liquid Glass capsule using `PathOperation.difference` so ZERO shadow ever
/// muddies the glass interior.
class _ExteriorOnlyGlassShadowPainter extends CustomPainter {
  const _ExteriorOnlyGlassShadowPainter({
    required this.borderRadius,
    required this.isPill,
    required this.isDark,
    required this.accent,
    this.elevation = 0.5,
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
    final bleed = 40.0 * elevation;
    final outerBounds = Path()..addRect(rect.inflate(bleed));
    final exteriorOnly = Path.combine(
      PathOperation.difference,
      outerBounds,
      innerPath,
    );

    canvas.save();
    canvas.clipPath(exteriorOnly);

    if (isDark) {
      final haloPath = shape.getOuterPath(rect.shift(Offset(0, 2.0 * elevation)));
      canvas.drawPath(
        haloPath,
        Paint()
          ..color = accent.withValues(alpha: 0.16 * elevation)
          ..maskFilter = MaskFilter.blur(BlurStyle.normal, 15.0 * elevation),
      );
      final floorPath = shape.getOuterPath(rect.shift(Offset(0, 7.0 * elevation)));
      canvas.drawPath(
        floorPath,
        Paint()
          ..color = const Color(0xFF020710).withValues(alpha: 0.36 * elevation)
          ..maskFilter = MaskFilter.blur(BlurStyle.normal, 12.0 * elevation),
      );
    } else {
      final coolTint = Color.lerp(accent, const Color(0xFF1A4064), 0.30)!;
      final widePath = shape.getOuterPath(rect.shift(Offset(0, 6.5 * elevation)));
      canvas.drawPath(
        widePath,
        Paint()
          ..color = coolTint.withValues(alpha: 0.11 * elevation)
          ..maskFilter = MaskFilter.blur(BlurStyle.normal, 13.0 * elevation),
      );
      final contactPath = shape.getOuterPath(rect.shift(Offset(0, 2.2 * elevation)));
      canvas.drawPath(
        contactPath,
        Paint()
          ..color = coolTint.withValues(alpha: 0.065 * elevation)
          ..maskFilter = MaskFilter.blur(BlurStyle.normal, 4.5 * elevation),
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

/// Paints a crisp 135°-lit `0.55px` specular top-edge highlight on the sleek
/// `36px` Workspace Micro-Capsule.
class _ZenCapsuleCrownPainter extends CustomPainter {
  const _ZenCapsuleCrownPainter({
    required this.isDark,
    required this.tint,
  });

  final bool isDark;
  final Color tint;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.width < 24 || size.height < 12) return;
    final r = size.height * 0.5;
    final startX = r * 0.80;
    final endX = size.width - r * 0.80;
    if (endX <= startX) return;
    final rect = Rect.fromLTWH(startX, 0.0, endX - startX, 1.2);
    canvas.drawLine(
      Offset(startX, 0.5),
      Offset(endX, 0.5),
      Paint()
        ..strokeWidth = 0.55
        ..strokeCap = StrokeCap.round
        ..shader = LinearGradient(
          colors: [
            Colors.white.withValues(alpha: 0.0),
            Color.lerp(Colors.white, tint, isDark ? 0.12 : 0.0)!
                .withValues(alpha: isDark ? 0.34 : 0.92),
            Color.lerp(Colors.white, tint, isDark ? 0.08 : 0.0)!
                .withValues(alpha: isDark ? 0.16 : 0.60),
            Colors.white.withValues(alpha: 0.0),
          ],
          stops: const [0.0, 0.24, 0.72, 1.0],
        ).createShader(rect),
    );
  }

  @override
  bool shouldRepaint(covariant _ZenCapsuleCrownPainter oldDelegate) =>
      oldDelegate.isDark != isDark || oldDelegate.tint != tint;
}

/// Sleek `36px` Quiet Zen Liquid Glass Workspace Micro-Capsule (`empty-workspace-anchor`):
/// - Content-hugging with `14px` horizontal padding, `13px` linear folder icon, `13.5px w500`
///   workspace label, and lightweight `11px` chevron
/// - Genuine `GrassBagFresnelGlassSurface` (neutral achromatic glass fill across liquid/frosted,
///   clean `cardSolid` in solid/highContrast) with 135° `0.55px` specular crown highlight
/// - Wrapped in `>= 44px` transparent tap target so it feels airy visually yet effortless to tap
class _WorkspaceZenCapsule extends StatelessWidget {
  const _WorkspaceZenCapsule({
    super.key,
    required this.label,
    required this.tier,
    required this.highContrast,
    required this.isConnecting,
    required this.tooltip,
    required this.onTap,
  });

  final String label;
  final GrassBagGlassTier tier;
  final bool highContrast;
  final bool isConnecting;
  final String tooltip;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final isSolid = tier == GrassBagGlassTier.solid;
    final isFrosted = tier == GrassBagGlassTier.frosted;
    final accent = t.primary;

    final Color fill;
    if (highContrast || isSolid) {
      fill = t.cardSolid;
    } else if (t.isDark) {
      fill = Colors.white.withValues(alpha: isFrosted ? 0.13 : 0.075);
    } else {
      fill = Colors.white.withValues(alpha: isFrosted ? 0.92 : 0.78);
    }

    final Color fg = highContrast
        ? t.text
        : (t.isDark
            ? const Color(0xFFEAF2FC)
            : Color.lerp(t.text, const Color(0xFF142434), 0.22)!);
    final Color iconColor = highContrast
        ? t.text
        : (t.isDark
            ? Color.lerp(t.primaryHi, Colors.white, 0.34)!.withValues(alpha: 0.84)
            : Color.lerp(t.primary, t.text2, 0.35)!.withValues(alpha: 0.82));
    final Color chevronColor = highContrast
        ? t.text2
        : t.text.withValues(alpha: t.isDark ? 0.44 : 0.38);

    final scaleFactor = MediaQuery.textScalerOf(context).scale(13.5) / 13.5;
    final innerRow = Row(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.center,
      children: [
        if (isConnecting)
          GrassBagStatusDot(color: t.primary, pulsing: true, size: 6.5)
        else
          Icon(CupertinoIcons.folder, size: 13.0, color: iconColor),
        const SizedBox(width: 7.0),
        Flexible(
          child: ConstrainedBox(
            constraints: BoxConstraints(
              maxWidth: (210.0 * scaleFactor).clamp(210.0, 290.0),
            ),
            child: Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 13.5,
                fontWeight: FontWeight.w500,
                letterSpacing: 0.1,
                height: 1.2,
                color: fg,
              ),
            ),
          ),
        ),
        const SizedBox(width: 6.0),
        Icon(
          CupertinoIcons.chevron_down,
          size: 11.0,
          color: chevronColor,
        ),
      ],
    );

    final surface = CustomPaint(
      painter: (isSolid || highContrast)
          ? null
          : _ExteriorOnlyGlassShadowPainter(
              borderRadius: 999.0,
              isPill: true,
              isDark: t.isDark,
              accent: accent,
              elevation: 0.48,
            ),
      child: GrassBagGlassTierScope(
        tier: tier,
        child: GrassBagFresnelGlassSurface(
          height: scaleFactor > 1.2 ? null : 36.0,
          isPill: true,
          elevated: false,
          paintTopSheen: false,
          tintColor: fill,
          clipBehavior: Clip.antiAlias,
          child: CustomPaint(
            foregroundPainter: (!isSolid && !highContrast)
                ? _ZenCapsuleCrownPainter(isDark: t.isDark, tint: accent)
                : null,
            child: Padding(
              padding: EdgeInsets.symmetric(
                horizontal: 14.0,
                vertical: scaleFactor > 1.2 ? 7.5 : 0.0,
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

/// Borderless weightless mist row housing Preset · Permission · Temporary Chat.
/// Zero outer pill or container box at rest; gracefully wraps at extreme 2× text scales.
class _ZenMistControlRow extends StatelessWidget {
  const _ZenMistControlRow({
    required this.wrapMode,
    required this.children,
  });

  final bool wrapMode;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    if (wrapMode) {
      return Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12.0),
        child: Wrap(
          alignment: WrapAlignment.center,
          crossAxisAlignment: WrapCrossAlignment.center,
          spacing: 2.0,
          runSpacing: 2.0,
          children: children,
        ),
      );
    }

    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 12.0),
      child: FittedBox(
        fit: BoxFit.scaleDown,
        alignment: Alignment.center,
        child: Row(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.center,
          children: children,
        ),
      ),
    );
  }
}

/// Weightless mist micro-action item (`标准模式` / `工作区内修改` / `临时聊天`):
/// - At rest: completely borderless and transparent, showing refined `13px` linear icon +
///   `12.5px` clear calm ink (~68–72% contrast) with `>= 38px` comfortable tap zone
/// - Activated (Temporary Chat ON, non-default Preset, or risky Permission): smoothly
///   materializes a whisper-translucent tinted glass micro-capsule with `0.55px` hairline rim
class _ZenMistMicroAction extends StatelessWidget {
  const _ZenMistMicroAction({
    super.key,
    required this.icon,
    required this.label,
    required this.tooltip,
    required this.onTap,
    this.tempActiveTone = false,
    this.accentTone = false,
    this.warnTone = false,
    this.compact = false,
    this.highContrast = false,
  });

  final IconData icon;
  final String label;
  final String tooltip;
  final VoidCallback onTap;
  final bool tempActiveTone;
  final bool accentTone;
  final bool warnTone;
  final bool compact;
  final bool highContrast;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final isLit = tempActiveTone || accentTone || warnTone;

    final Color fgColor;
    final Color iconColor;
    final Color bgColor;
    final BorderSide side;

    if (warnTone) {
      fgColor = t.warn;
      iconColor = t.warn;
      bgColor = t.warnSoft;
      side = highContrast
          ? BorderSide(color: t.warn, width: 1.0)
          : BorderSide(
              color: t.warn.withValues(alpha: t.isDark ? 0.36 : 0.28),
              width: 0.55,
            );
    } else if (tempActiveTone) {
      fgColor = t.isDark
          ? Color.lerp(Colors.white, t.dusk, 0.22)!
          : t.dusk;
      iconColor = fgColor;
      bgColor = t.dusk.withValues(alpha: t.isDark ? 0.24 : 0.12);
      side = highContrast
          ? BorderSide(color: t.dusk, width: 1.0)
          : BorderSide(
              color: t.dusk.withValues(alpha: t.isDark ? 0.44 : 0.30),
              width: 0.55,
            );
    } else if (accentTone) {
      fgColor = t.isDark
          ? Color.lerp(Colors.white, t.primaryHi, 0.30)!
          : t.primary;
      iconColor = fgColor;
      bgColor = t.primary.withValues(alpha: t.isDark ? 0.20 : 0.10);
      side = highContrast
          ? BorderSide(color: t.primary, width: 1.0)
          : BorderSide(
              color: t.primary.withValues(alpha: t.isDark ? 0.38 : 0.26),
              width: 0.55,
            );
    } else if (highContrast) {
      fgColor = t.text;
      iconColor = t.text;
      bgColor = Colors.transparent;
      side = BorderSide.none;
    } else {
      fgColor = t.isDark
          ? const Color(0xFFEAF2FC).withValues(alpha: 0.72)
          : t.text.withValues(alpha: 0.68);
      iconColor = t.isDark
          ? const Color(0xFFEAF2FC).withValues(alpha: 0.62)
          : Color.lerp(t.text, t.primary, 0.16)!.withValues(alpha: 0.64);
      bgColor = Colors.transparent;
      side = BorderSide.none;
    }

    return Semantics(
      button: true,
      selected: tempActiveTone || accentTone,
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
              horizontal: isLit
                  ? (compact ? 9.5 : 11.0)
                  : (compact ? 7.5 : 9.5),
              vertical: 5.5,
            ),
            decoration: ShapeDecoration(
              color: bgColor,
              shape: StadiumBorder(side: side),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.center,
              children: [
                Icon(icon, size: 13.0, color: iconColor),
                SizedBox(width: compact ? 4.0 : 4.8),
                ConstrainedBox(
                  constraints: BoxConstraints(
                    maxWidth: (118.0 *
                            (MediaQuery.textScalerOf(context).scale(12.5) / 12.5))
                        .clamp(118.0, 220.0),
                  ),
                  child: Text(
                    label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: compact ? 12.0 : 12.5,
                      fontWeight: isLit ? FontWeight.w500 : FontWeight.w400,
                      letterSpacing: 0.15,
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

/// Soft `3px` circular mist dot separating weightless items; smoothly fades away
/// next to a lit micro-capsule so active states stay clean and uncluttered.
class _ZenMistDot extends StatelessWidget {
  const _ZenMistDot({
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
      width: 3.0,
      height: 3.0,
      margin: const EdgeInsets.symmetric(horizontal: 2.5),
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        color: hidden
            ? color.withValues(alpha: 0.0)
            : color.withValues(alpha: highContrast ? 0.54 : 0.24),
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
