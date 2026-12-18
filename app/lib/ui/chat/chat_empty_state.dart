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
    this.availableHeight,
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

  /// Optional visible stage height between top floating chrome/banners and bottom composer.
  /// Enables adaptive vertical compaction on small phones (390×844 / 390×667) or tall drafts
  /// so welcome hero, 2×2 suggestion cards, and tip pill never clip or collide.
  final double? availableHeight;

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
          localStep: AndroidRuntimeStep.read(s),
          runtimeProgressPct: s.runtimeProgressPct,
          runtimeProgressMsg: s.runtimeProgressMsg,
          isTemporaryChat: s.isTemporaryChat,
        ),
      ),
    );
    final ctrl = ref.read(appProvider.notifier);
    final t = GrassBagTokens.of(context);
    final tip = kEmptyTips[state.tipIndex % kEmptyTips.length];
    final rt = state.nativeRuntimeStatus;
    final isAndroidNative = GrassBagNativeBridge.instance.isAndroidNative;
    final isMobileContainer = GrassBagNativeBridge.instance.supportsMobileContainer;
    final isHostTransientConnecting = state.connectionPhase == ConnectionPhase.connecting ||
        state.connectionPhase == ConnectionPhase.reconnecting ||
        state.connectionPhase == ConnectionPhase.bootstrapping;
    // Keep starter cards steady while the phone is simply waking up.
    final step = state.localStep;
    final isLocalTransientBooting = step == AndroidRuntimeStep.starting ||
        step == AndroidRuntimeStep.connecting;
    final showLocalContainerBanner = step != null && !step.transient;
    final showRemoteStatusBanner = !state.hostIsLocal &&
        !state.isDshConnected &&
        !isHostTransientConnecting;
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

    final isDesktopHost = state.isActiveHostDesktop;
    final suggestions = state.isTemporaryChat
        ? [
            (
              CupertinoIcons.eye_slash_fill,
              '临时草拟文案',
              '润色沟通与邮件',
              t.dusk,
              '帮我润色或起草一封邮件，并列出沟通要点',
              true,
            ),
            (
              CupertinoIcons.chevron_left_slash_chevron_right,
              '快速验证代码',
              '在隔离沙箱试跑片段',
              t.primary,
              '写一段脚本验证算法逻辑并输出结果',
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
              '快速比较几个想法',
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
    final mediaSize = MediaQuery.sizeOf(context);
    final mediaViewPad = MediaQuery.viewPaddingOf(context);
    final effectiveAvailH = availableHeight ??
        (mediaSize.height - mediaViewPad.vertical - 224.0);
    final compactStage = effectiveAvailH < 540.0;
    final ultraCompactStage = effectiveAvailH < 430.0;
    // Keep a proud, iconic Apple Liquid Glass brand anchor (58–62dp) even on 390×844;
    // recover vertical room by harmonizing the workspace/mode controls & frameless tip.
    final mascotBoxSize = ultraCompactStage ? 52.0 : (compactStage ? 58.0 : 62.0);
    final mascotGlyphSize = ultraCompactStage ? 38.0 : (compactStage ? 42.0 : 45.0);
    final heroTitleSize = ultraCompactStage ? 21.5 : (compactStage ? 23.0 : 24.5);
    final afterMascotGap = ultraCompactStage ? 6.5 : (compactStage ? 8.5 : 10.5);
    final afterGreetingGap = ultraCompactStage ? 8.5 : (compactStage ? 10.5 : 13.0);
    final setupGap = ultraCompactStage ? 6.5 : (compactStage ? 7.5 : 9.0);
    final deckTopGap = ultraCompactStage ? 10.0 : (compactStage ? 12.0 : 15.0);
    final gridRowGap = ultraCompactStage ? 8.0 : 9.0;
    final tipTopGap = ultraCompactStage ? 8.0 : (compactStage ? 9.5 : 12.0);

    Widget buildHeroHeader() {
      final accentColor = state.isTemporaryChat ? t.dusk : t.primary;
      final statusDotColor = state.isTemporaryChat
          ? t.dusk
          : (state.hostIsLocal ? t.primary : t.ok);
      final mascot = RepaintBoundary(
        child: SizedBox(
          width: mascotBoxSize + 18,
          height: mascotBoxSize + 6,
          child: Stack(
            clipBehavior: Clip.none,
            alignment: Alignment.center,
            children: [
              // Soft icy-blue ambient radial halo floating behind the crystal brand badge
              Container(
                width: mascotBoxSize + 24,
                height: mascotBoxSize + 24,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  gradient: RadialGradient(
                    colors: [
                      accentColor.withValues(alpha: t.isDark ? 0.24 : 0.16),
                      accentColor.withValues(alpha: t.isDark ? 0.08 : 0.05),
                      accentColor.withValues(alpha: 0.0),
                    ],
                    stops: const [0.0, 0.56, 1.0],
                  ),
                ),
              ),
              // Flagship 58-62dp continuous superellipse Apple Liquid Glass emblem
              _EmptyOpticalGlassPlatter(
                width: mascotBoxSize,
                height: mascotBoxSize,
                borderRadius: mascotBoxSize * 0.34,
                accentGlow: accentColor,
                elevated: true,
                alignment: Alignment.center,
                child: _FloatingMascot(size: mascotGlyphSize),
              ),
              if (state.isTemporaryChat)
                Positioned(
                  right: 6,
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
                  width: 9.5,
                  height: 9.5,
                  alignment: Alignment.center,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    color: statusDotColor.withValues(alpha: t.isDark ? 0.22 : 0.16),
                  ),
                  child: Container(
                    width: 5.0,
                    height: 5.0,
                    decoration: BoxDecoration(
                      color: statusDotColor,
                      shape: BoxShape.circle,
                    ),
                  ),
                ),
                const SizedBox(width: 5.5),
                Text(
                  state.isTemporaryChat ? '不进聊天列表' : _timeGreeting(),
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    fontSize: 12.2,
                    fontWeight: state.isTemporaryChat ? FontWeight.w600 : FontWeight.w500,
                    letterSpacing: 0.25,
                    color: state.isTemporaryChat ? t.dusk : t.text2,
                  ),
                ),
              ],
            ),
            SizedBox(height: ultraCompactStage ? 3.5 : 4.5),
            Text(
              state.isTemporaryChat ? '临时聊天' : '今天想做点什么？',
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: heroTitleSize,
                fontWeight: FontWeight.w600,
                letterSpacing: -0.55,
                height: 1.2,
                color: t.text,
              ),
            ),
            if (state.isTemporaryChat)
              Padding(
                padding: const EdgeInsets.only(top: 4.5),
                child: Text(
                  '退出时清理聊天、附件和临时工作区。\n原件不删，工作区外的修改不撤回。',
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    fontSize: 12.0,
                    height: 1.32,
                    color: t.dusk,
                    fontWeight: FontWeight.w500,
                  ),
                ),
              ),
            SizedBox(height: afterGreetingGap),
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
              SizedBox(height: afterMascotGap),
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
        GrassBagSpringTap(
          pressedScale: 0.965,
          borderRadius: 999,
          enablePointerGlow: false,
          haptic: true,
          onTap: state.isTemporaryChat
              ? () => ctrl.exitTemporaryChat()
              : () => (state.activeWorkspace.isEmpty &&
                      (isHostTransientConnecting || state.hydratingDomains))
                  ? showHostQuickSheet(context, ref)
                  : showWorkspaceSheet(context, ref),
          child: _EmptyOpticalGlassPlatter(
            isPill: true,
            height: compactStage ? 34 : 36,
            elevated: true,
            accentGlow: state.isTemporaryChat ? t.dusk : t.primary,
            padding: EdgeInsets.symmetric(horizontal: compactStage ? 13.5 : 15),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (state.isTemporaryChat) ...[
                  Icon(CupertinoIcons.eye_slash_fill, size: 14.0, color: t.dusk),
                  const SizedBox(width: 6.5),
                ] else if (isLocalTransientBooting ||
                    (isHostTransientConnecting && state.activeWorkspace.isNotEmpty)) ...[
                  GrassBagStatusDot(color: t.primary, pulsing: true, size: 7),
                  const SizedBox(width: 6.5),
                ] else ...[
                  Icon(CupertinoIcons.folder_fill, size: 14.0, color: t.primary),
                  const SizedBox(width: 6.5),
                ],
                Flexible(
                  child: Text(
                    state.isTemporaryChat
                        ? '退出临时聊天'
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
                      fontSize: 12.8,
                      fontWeight: FontWeight.w500,
                      letterSpacing: -0.15,
                      color: state.isTemporaryChat ? t.dusk : t.text,
                    ),
                  ),
                ),
                const SizedBox(width: 4.5),
                Icon(
                  state.isTemporaryChat ? CupertinoIcons.xmark_circle_fill : CupertinoIcons.chevron_down,
                  size: state.isTemporaryChat ? 13.0 : 11.0,
                  color: state.isTemporaryChat ? t.dusk.withValues(alpha: 0.8) : t.text3,
                ),
              ],
            ),
          ),
        ),
        SizedBox(height: setupGap),

        // Unified single-line optical crystal segmented ribbon (Preset · Permission · Temporary Chat)
        FittedBox(
          fit: BoxFit.scaleDown,
          child: _EmptyOpticalGlassPlatter(
            isPill: true,
            elevated: false,
            subtleFill: true,
            padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                _SetupItem(
                  icon: CupertinoIcons.compass,
                  label: state.activePreset.name,
                  onTap: () => showPresetSheet(context, ref),
                ),
                _EmptyRibbonDivider(color: t.sep),
                Consumer(builder: (context, ref, _) {
                  final permission = ref.watch(appProvider.select(
                    (s) => (label: s.composerPermissionLabel, risky: s.composerPermission.risky),
                  ));
                  return _SetupItem(
                    key: const ValueKey('empty-chat-permission'),
                    icon: permission.risky
                        ? CupertinoIcons.exclamationmark_shield_fill
                        : CupertinoIcons.shield,
                    label: permission.label,
                    warnTone: permission.risky,
                    onTap: () => showPermissionSheet(context, ref),
                  );
                }),
                _EmptyRibbonDivider(color: t.sep),
                _SetupItem(
                  key: const ValueKey('empty-temp-chat-toggle'),
                  icon: state.isTemporaryChat
                      ? CupertinoIcons.eye_slash_fill
                      : CupertinoIcons.eye_slash,
                  label: '临时聊天',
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
                    AndroidRuntimeDrawerScope.backdrop(
                      child: _LocalRuntimeBanner(
                        rt: rt,
                        progressPct: state.runtimeProgressPct,
                        progressMsg: state.runtimeProgressMsg,
                        step: step,
                        fallbackError: state.hostLastError,
                        tier: state.glassTier,
                        onOpenDiagnostics: onOpenDiagnostics,
                      ),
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
                                    ? '未连接远程电脑'
                                    : (localNeedsAuth
                                        ? '本机 DSH 待授权'
                                        : (GrassBagAppleNativeUi.isMacOs
                                            ? '未检测到本机 DSH'
                                            : '未连接本机 DSH')),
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
                                        : '请启动 DSH，或切换其他主机'),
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
              // Whisper-light frameless rotating tip line (keeps the 4 optical glass cards
              // as the clear focal hero with serene open breathing room above the composer).
              final tipRowContent = RepaintBoundary(
                child: Padding(
                  padding: EdgeInsets.only(top: tipTopGap),
                  child: Center(
                    child: Tooltip(
                      message: '轻点切换使用提示',
                      child: GrassBagSpringTap(
                        onTap: ctrl.nextEmptyTip,
                        pressedScale: 0.97,
                        enablePointerGlow: false,
                        haptic: true,
                        child: Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(
                                CupertinoIcons.sparkles,
                                size: 11.5,
                                color: t.primary.withValues(alpha: t.isDark ? 0.72 : 0.68),
                              ),
                              const SizedBox(width: 5.5),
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
                                        fontSize: 11.0,
                                        height: 1.25,
                                        letterSpacing: -0.05,
                                        color: t.text3.withValues(alpha: t.isDark ? 0.76 : 0.78),
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                              const SizedBox(width: 4.5),
                              Icon(
                                CupertinoIcons.arrow_2_circlepath,
                                size: 10.0,
                                color: t.text3.withValues(alpha: 0.50),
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
                                  padding: const EdgeInsets.only(bottom: 7.5),
                                  child: _SuggestionTile(
                                    icon: suggestions[i].$1,
                                    title: suggestions[i].$2,
                                    subtitle: suggestions[i].$3,
                                    accent: suggestions[i].$4,
                                    compact: compactStage,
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
                                      compact: compactStage,
                                      onTap: () => handleStarterTap(0),
                                    ),
                                  ),
                                  const SizedBox(width: 9),
                                  Expanded(
                                    child: _SuggestionTile(
                                      icon: suggestions[1].$1,
                                      title: suggestions[1].$2,
                                      subtitle: suggestions[1].$3,
                                      accent: suggestions[1].$4,
                                      compact: compactStage,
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
                                      compact: compactStage,
                                      onTap: () => handleStarterTap(2),
                                    ),
                                  ),
                                  const SizedBox(width: 9),
                                  Expanded(
                                    child: _SuggestionTile(
                                      icon: suggestions[3].$1,
                                      title: suggestions[3].$2,
                                      subtitle: suggestions[3].$3,
                                      accent: suggestions[3].$4,
                                      compact: compactStage,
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
                                SizedBox(height: deckTopGap),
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
                                      SizedBox(height: gridRowGap),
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

class _LocalRuntimeBanner extends StatelessWidget {
  const _LocalRuntimeBanner({
    required this.rt,
    required this.progressPct,
    required this.progressMsg,
    required this.step,
    this.fallbackError,
    required this.tier,
    this.onOpenDiagnostics,
  });

  final NativeRuntimeStatus rt;
  final int progressPct;
  final String progressMsg;
  final AndroidRuntimeStep step;
  final String? fallbackError;
  final GrassBagGlassTier tier;
  final VoidCallback? onOpenDiagnostics;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final hasProgress = progressPct > 0 && progressPct < 100;
    final deploying = step.deployingNow;
    final hasErr = step.failure || (!deploying && rt.engineState == 'error');
    final onlineSetup = !rt.hasBundledRuntimePayloads;
    final progressTitle = step == AndroidRuntimeStep.pausable ? '正在下载' : '正在部署';
    final progressLabel = hasProgress ? ' ($progressPct%)' : '';

    final String title;
    final String subtitle;
    if (deploying) {
      title = step.updatingCore ? '正在更新本机 DSH' : '$progressTitle本机运行环境$progressLabel';
      subtitle = progressMsg.isNotEmpty ? progressMsg :
          (step.updatingCore ? '正在准备新版核心…' : '正在准备本机运行环境…');
    } else if (!rt.initialized) {
      if (onlineSetup) {
        title = '本机运行环境';
        final note = rt.cachedRuntimePendingVerification
            ? '校验失败可能重新下载'
            : (rt.isMeteredNetwork ? '按流量计费' : '支持断点续传');
        subtitle = '${rt.runtimeDownloadSummary} · $note\nUbuntu 24.04 · Node 24 · ${rt.bootstrapCoreLabel}';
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
    this.compact = false,
  });

  final IconData icon;
  final String title;
  final String subtitle;
  final Color accent;
  final VoidCallback onTap;
  final bool compact;

  @override
  State<_SuggestionTile> createState() => _SuggestionTileState();
}

class _SuggestionTileState extends State<_SuggestionTile> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final badgeSize = widget.compact ? 28.0 : 30.0;
    final iconSize = widget.compact ? 14.0 : 15.0;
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
        pressedScale: 0.965,
        enablePointerGlow: false,
        haptic: true,
        child: AnimatedScale(
          scale: _hovered && !GrassBagMotion.reduceMotion(context) ? 1.012 : 1.0,
          duration: GrassBagMotion.duration(context, const Duration(milliseconds: 140)),
          curve: Curves.easeOutCubic,
          child: _EmptyOpticalGlassPlatter(
            borderRadius: 19.5,
            elevated: true,
            accentGlow: widget.accent,
            hovered: _hovered,
            padding: EdgeInsets.fromLTRB(
              12.0,
              widget.compact ? 10.0 : 11.5,
              11.5,
              widget.compact ? 10.0 : 11.5,
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Row(
                  crossAxisAlignment: CrossAxisAlignment.center,
                  children: [
                    // Translucent jewel-tinted glass icon platter with top-left specular gleam
                    Container(
                      width: badgeSize,
                      height: badgeSize,
                      alignment: Alignment.center,
                      decoration: ShapeDecoration(
                        gradient: LinearGradient(
                          begin: Alignment.topLeft,
                          end: Alignment.bottomRight,
                          colors: [
                            Color.lerp(widget.accent, Colors.white, t.isDark ? 0.18 : 0.28)!
                                .withValues(alpha: t.isDark ? 0.30 : 0.20),
                            widget.accent.withValues(alpha: t.isDark ? 0.12 : 0.08),
                          ],
                        ),
                        shape: RoundedSuperellipseBorder(
                          borderRadius: BorderRadius.circular(9.5),
                          side: BorderSide(
                            color: Color.lerp(widget.accent, Colors.white, t.isDark ? 0.25 : 0.45)!
                                .withValues(alpha: t.isDark ? 0.36 : 0.30),
                            width: 0.55,
                          ),
                        ),
                      ),
                      child: Icon(widget.icon, size: iconSize, color: widget.accent),
                    ),
                    const SizedBox(width: 8.5),
                    Expanded(
                      child: Text(
                        widget.title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 13.2,
                          fontWeight: FontWeight.w600,
                          letterSpacing: -0.2,
                          color: t.text,
                        ),
                      ),
                    ),
                    const SizedBox(width: 4),
                    Icon(
                      CupertinoIcons.arrow_up_right,
                      size: 11.5,
                      color: _hovered
                          ? widget.accent
                          : t.text3.withValues(alpha: t.isDark ? 0.58 : 0.46),
                    ),
                  ],
                ),
                SizedBox(height: widget.compact ? 5.5 : 6.5),
                Text(
                  widget.subtitle,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 11.4,
                    height: 1.28,
                    color: t.text2.withValues(alpha: t.isDark ? 0.88 : 0.80),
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

class _EmptyRibbonDivider extends StatelessWidget {
  const _EmptyRibbonDivider({required this.color});

  final Color color;

  @override
  Widget build(BuildContext context) {
    return Container(
      width: 0.55,
      height: 14,
      margin: const EdgeInsets.symmetric(horizontal: 4),
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [
            color.withValues(alpha: 0.0),
            color.withValues(alpha: 0.72),
            color.withValues(alpha: 0.0),
          ],
        ),
      ),
    );
  }
}

/// True optical Apple iOS 26/27 Liquid Glass platter for empty-state emblem, capsules, and
/// suggestion cards: luminous multi-stop crystal translucency + 135° directional specular rim
/// + top-edge meniscus catchlight + whisper-cool ambient lift (zero gray wireframe or muddy shadow).
class _EmptyOpticalGlassPlatter extends StatelessWidget {
  const _EmptyOpticalGlassPlatter({
    required this.child,
    this.borderRadius = 20.0,
    this.isPill = false,
    this.elevated = false,
    this.subtleFill = false,
    this.hovered = false,
    this.accentGlow,
    this.width,
    this.height,
    this.padding,
    this.alignment,
  });

  final Widget child;
  final double borderRadius;
  final bool isPill;
  final bool elevated;
  final bool subtleFill;
  final bool hovered;
  final Color? accentGlow;
  final double? width;
  final double? height;
  final EdgeInsetsGeometry? padding;
  final AlignmentGeometry? alignment;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final isDark = t.isDark;
    final ShapeBorder shape = isPill
        ? const StadiumBorder()
        : RoundedSuperellipseBorder(borderRadius: BorderRadius.circular(borderRadius));

    final Gradient fillGradient = isDark
        ? LinearGradient(
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
            colors: subtleFill
                ? [
                    Color.lerp(t.cardSolid, Colors.white, 0.08)!.withValues(alpha: 0.52),
                    t.cardSolid.withValues(alpha: 0.36),
                    Color.lerp(t.cardSolid, t.primary, 0.06)!.withValues(alpha: 0.44),
                  ]
                : [
                    Color.lerp(t.cardSolid, Colors.white, hovered ? 0.14 : 0.11)!
                        .withValues(alpha: 0.66),
                    Color.lerp(t.cardSolid, Colors.white, 0.02)!.withValues(alpha: 0.44),
                    Color.lerp(t.cardSolid, accentGlow ?? t.primary, hovered ? 0.12 : 0.08)!
                        .withValues(alpha: 0.58),
                  ],
            stops: const [0.0, 0.48, 1.0],
          )
        : LinearGradient(
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
            colors: subtleFill
                ? [
                    Colors.white.withValues(alpha: 0.78),
                    const Color(0xFFF3F8FE).withValues(alpha: 0.56),
                    const Color(0xFFEAF3FC).withValues(alpha: 0.68),
                  ]
                : [
                    Colors.white.withValues(alpha: hovered ? 0.90 : 0.86),
                    const Color(0xFFF6FAFF).withValues(alpha: 0.64),
                    Color.lerp(const Color(0xFFEDF5FE), accentGlow ?? t.primary, 0.03)!
                        .withValues(alpha: 0.76),
                  ],
            stops: const [0.0, 0.46, 1.0],
          );

    final List<BoxShadow>? shadows = elevated
        ? [
            BoxShadow(
              color: isDark
                  ? (accentGlow ?? t.primary).withValues(alpha: 0.08)
                  : const Color(0x0E154872),
              blurRadius: 16,
              offset: const Offset(0, 5),
            ),
          ]
        : null;

    Widget content = Container(
      width: width,
      height: height,
      padding: padding,
      alignment: alignment,
      child: child,
    );

    if (accentGlow != null) {
      content = DecoratedBox(
        decoration: ShapeDecoration(
          gradient: RadialGradient(
            center: const Alignment(-0.78, -0.78),
            radius: 1.05,
            colors: [
              accentGlow!.withValues(alpha: isDark ? (hovered ? 0.16 : 0.11) : 0.055),
              accentGlow!.withValues(alpha: 0.0),
            ],
          ),
          shape: shape,
        ),
        child: content,
      );
    }

    return DecoratedBox(
      decoration: ShapeDecoration(
        gradient: fillGradient,
        shape: shape,
        shadows: shadows,
      ),
      child: CustomPaint(
        foregroundPainter: _EmptyOpticalSpecularRimPainter(
          isDark: isDark,
          borderRadius: borderRadius,
          isPill: isPill,
          accent: accentGlow ?? t.primaryHi,
          subtle: subtleFill,
        ),
        child: content,
      ),
    );
  }
}

class _EmptyOpticalSpecularRimPainter extends CustomPainter {
  const _EmptyOpticalSpecularRimPainter({
    required this.isDark,
    required this.borderRadius,
    required this.isPill,
    required this.accent,
    this.subtle = false,
  });

  final bool isDark;
  final double borderRadius;
  final bool isPill;
  final Color accent;
  final bool subtle;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.width <= 1.0 || size.height <= 1.0) return;
    final rect = Offset.zero & size;
    final side = (size.width + size.height) * 0.5;
    final diagRect = Rect.fromCenter(center: rect.center, width: side, height: side);
    final shape = isPill
        ? const StadiumBorder()
        : RoundedSuperellipseBorder(borderRadius: BorderRadius.circular(borderRadius));

    // 1. Top-edge curved liquid meniscus catchlight (soft specular sheen across top 22%)
    final clipPath = shape.getOuterPath(rect);
    canvas.save();
    canvas.clipPath(clipPath);
    final sheenH = math.min(size.height * 0.30, 18.0);
    final sheenRect = Rect.fromLTWH(0, 0, size.width, sheenH);
    canvas.drawRect(
      sheenRect,
      Paint()
        ..shader = LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [
            Colors.white.withValues(alpha: isDark ? (subtle ? 0.09 : 0.13) : (subtle ? 0.42 : 0.58)),
            Colors.white.withValues(alpha: isDark ? 0.02 : 0.12),
            Colors.transparent,
          ],
          stops: const [0.0, 0.42, 1.0],
        ).createShader(sheenRect),
    );
    canvas.restore();

    // 2. Light-mode ultra-clean cool refractive outer edge (zero gray dirt!)
    if (!isDark) {
      final outerPath = shape.getOuterPath(rect.deflate(0.3));
      canvas.drawPath(
        outerPath,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = 0.6
          ..shader = LinearGradient(
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
            colors: [
              const Color(0xFF174972).withValues(alpha: subtle ? 0.09 : 0.12),
              const Color(0xFF174972).withValues(alpha: subtle ? 0.05 : 0.08),
            ],
          ).createShader(diagRect),
      );
    }

    // 3. True 135° directional Fresnel specular highlight stroke
    final inset = isDark ? 0.45 : 0.85;
    final rimPath = shape.getOuterPath(rect.deflate(inset));
    final coolIce = Color.lerp(Colors.white, accent, isDark ? 0.24 : 0.08)!;
    final colors = isDark
        ? [
            coolIce.withValues(alpha: subtle ? 0.24 : 0.34),
            coolIce.withValues(alpha: subtle ? 0.10 : 0.15),
            Colors.white.withValues(alpha: 0.02),
            Colors.white.withValues(alpha: 0.025),
            coolIce.withValues(alpha: subtle ? 0.08 : 0.13),
          ]
        : [
            Colors.white.withValues(alpha: subtle ? 0.84 : 0.96),
            const Color(0xFFEAF5FF).withValues(alpha: subtle ? 0.56 : 0.72),
            Colors.white.withValues(alpha: 0.14),
            Colors.white.withValues(alpha: 0.26),
            const Color(0xFFE2F1FF).withValues(alpha: subtle ? 0.42 : 0.56),
          ];
    canvas.drawPath(
      rimPath,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = isDark ? 0.85 : 1.0
        ..shader = LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: colors,
          stops: const [0.0, 0.24, 0.50, 0.78, 1.0],
        ).createShader(diagRect),
    );
  }

  @override
  bool shouldRepaint(covariant _EmptyOpticalSpecularRimPainter oldDelegate) =>
      oldDelegate.isDark != isDark ||
      oldDelegate.borderRadius != borderRadius ||
      oldDelegate.isPill != isPill ||
      oldDelegate.accent != accent ||
      oldDelegate.subtle != subtle;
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
