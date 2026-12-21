import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/cupertino.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../services/native_bridge.dart';
import '../../state/app_state.dart';
import '../../theme/grassbag_glass.dart';
import '../../theme/grassbag_theme.dart';
import '../../ui_adapter/ui_adapter.dart';
import '../common/grassbag_sheets.dart';
import '../common/remote_host_connect_card.dart';
import '../settings/dsh_settings_sheets.dart';
import '../settings/settings_page.dart';
import '../web/deepseek_signin_page.dart';
import '../web/official_web_page.dart';
import 'launch_splash_overlay.dart';

/// Filters raw local filesystem paths from native iOS/iPadOS runtime diagnostics
/// so readable download/network/storage error classifications can be surfaced
/// safely without leaking private sandbox paths.
@visibleForTesting
String? sanitizeIosRuntimeErrorMessage(String raw) {
  final trimmed = raw.trim();
  if (trimmed.isEmpty) return null;
  final lower = trimmed.toLowerCase();
  if (trimmed.startsWith('/') ||
      lower.contains('file://') ||
      lower.contains('/private/') ||
      lower.contains('/var/') ||
      lower.contains('/users/') ||
      lower.contains('/library/') ||
      lower.contains('/containers/') ||
      lower.contains('/system/') ||
      lower.contains('/tmp/') ||
      RegExp(r'[A-Za-z]:\\').hasMatch(trimmed)) {
    return null;
  }
  return trimmed;
}

/// Luxury 3-step Liquid Glass first-launch & replayable onboarding flow:
/// - Page 0: Kinetic GrassBag logo welcome + 3 staggered frosted value cards
/// - Page 1: Interactive mode chooser — Local Offline Container vs Remote PC/Server (embeds redesigned `RemoteHostConnectCard`)
/// - Page 2: Final readiness hub — Live engine status, 1-tap DeepSeek / API Key model setup, optional Android Accessibility, and grand entry CTA
class OnboardingPage extends ConsumerStatefulWidget {
  const OnboardingPage({
    super.key,
    this.isFirstLaunch = false,
    this.onFinished,
  });

  /// True when displayed automatically on the very first app launch via [GrassBagAppGate].
  final bool isFirstLaunch;

  /// Optional completion callback used when hosted inline by [GrassBagAppGate] instead of a pushed route.
  final VoidCallback? onFinished;

  @override
  ConsumerState<OnboardingPage> createState() => _OnboardingPageState();
}

// Local engine health is independent of whichever computer the app is talking to.
enum _LocalStep {
  checking,
  blocked,
  missing,
  deploying,
  starting,
  stopped,
  failed,
  ready,
}

class _OnboardingPageState extends ConsumerState<OnboardingPage>
    with TickerProviderStateMixin, WidgetsBindingObserver {
  final PageController _pageCtrl = PageController();
  final FocusNode _modeKeyboardAnchor =
      FocusNode(debugLabel: 'Onboarding connection choices', skipTraversal: true);
  final ValueNotifier<double> _pageOffsetNotifier = ValueNotifier<double>(0.0);
  late final AnimationController _welcomeEntranceCtrl;

  int _currentPage = 0;
  int _selectedMode = 0; // 0: Local container, 1: Remote PC/Server
  bool _bootstrapping = false;
  bool _checkingLocal = false;
  bool _startingEngine = false;
  bool _finishing = false;
  bool _expandRemoteCardWhenConnected = false;
  bool _keepRemoteCardMounted = false;
  bool _pendingDeepLinkConfirm = false;
  int _deepLinkPairKeyGen = 0;
  DateTime? _lastBackPressedAt;
  // Preserved across PageView step transitions so navigating Step 2 <-> Step 3 never wipes user input!
  String _savedRemoteInput = '';
  String _savedRemoteToken = '';
  String _savedRemoteName = '';
  bool _savedRemoteAllowBadCerts = false;
  RemoteHostDiagnosis? _savedRemoteDiagnosis;

  bool get _isAndroidDevice =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.android;
  bool get _isIosDevice =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.iOS;
  bool get _isMobileContainerDevice => _isAndroidDevice || _isIosDevice;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _welcomeEntranceCtrl = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 920),
    );
    _pageCtrl.addListener(_onPageScroll);
    if (!_isMobileContainerDevice) {
      _selectedMode = 1;
    } else {
      _selectedMode = ref.read(appProvider).activeHost.isLocal ? 0 : 1;
      if (_isAndroidDevice) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) {
            unawaited(ref.read(appProvider.notifier).refreshPermissionsOnly());
          }
        });
      }
    }
    _keepRemoteCardMounted = !(!ref.read(appProvider).activeHost.isLocal &&
        ref.read(appProvider).activeHost.isConnectedUsable);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final pendingUri = ref.read(appProvider).pendingPairDeepLinkUri;
      if (pendingUri != null && pendingUri.trim().isNotEmpty) {
        _consumeOnboardingDeepLink(pendingUri);
      }
    });
  }

  void _consumeOnboardingDeepLink(String uri) {
    final clean = uri.trim();
    if (clean.isEmpty) return;
    ref.read(appProvider.notifier).consumePendingPairDeepLink();
    setState(() {
      _selectedMode = 1;
      _savedRemoteInput = clean;
      _savedRemoteToken = '';
      _savedRemoteDiagnosis = null;
      _pendingDeepLinkConfirm = true;
      _expandRemoteCardWhenConnected = true;
      _keepRemoteCardMounted = true;
      _deepLinkPairKeyGen++;
    });
    if (_currentPage != 1) {
      _goToPage(1);
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (GrassBagMotion.reduceMotion(context)) {
      if (_welcomeEntranceCtrl.value < 1.0) {
        _welcomeEntranceCtrl.value = 1.0;
      }
    } else if (_welcomeEntranceCtrl.status == AnimationStatus.dismissed) {
      _welcomeEntranceCtrl.forward();
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed && _isAndroidDevice && mounted) {
      unawaited(ref.read(appProvider.notifier).refreshPermissionsOnly());
    }
  }

  void _onPageScroll() {
    if (!_pageCtrl.hasClients) return;
    final next = _pageCtrl.page ?? _currentPage.toDouble();
    if ((next - _pageOffsetNotifier.value).abs() > 0.002) {
      _pageOffsetNotifier.value = next;
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _pageCtrl.removeListener(_onPageScroll);
    _pageCtrl.dispose();
    _modeKeyboardAnchor.dispose();
    _pageOffsetNotifier.dispose();
    _welcomeEntranceCtrl.dispose();
    super.dispose();
  }

  void _goToPage(int index, {bool haptic = false}) {
    final target = index.clamp(0, 2);
    if (haptic) GrassBagHaptics.selection();
    _releasePageInputFocus();
    if (GrassBagMotion.reduceMotion(context)) {
      _pageCtrl.jumpToPage(target);
      return;
    }
    _pageCtrl.animateToPage(
      target,
      duration: const Duration(milliseconds: 380),
      curve: Curves.easeOutCubic,
    );
  }

  void _releasePageInputFocus() {
    final focus = FocusManager.instance.primaryFocus;
    // Unfocusing the route scope can move Flutter's keyboard shortcuts
    // outside the navigator. Only dismiss actual editor/control focus.
    if (!_isIosDevice || focus is! FocusScopeNode) focus?.unfocus();
  }

  void _onPageChanged(int page) {
    _releasePageInputFocus();
    setState(() => _currentPage = page);
    if (!_isIosDevice || page != 1) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _currentPage != 1 || _modeKeyboardAnchor.hasFocus) return;
      final current = FocusManager.instance.primaryFocus;
      if (current == null || current is FocusScopeNode) {
        // Keep Tab inside the active route without selecting a mode, pressing
        // a button or opening the remote text editor's software keyboard.
        _modeKeyboardAnchor.requestFocus();
      }
    });
  }

  Widget _attachModeKeyboardAnchor(Widget child) => !_isIosDevice
      ? child
      : Focus(
          focusNode: _modeKeyboardAnchor,
          includeSemantics: false,
          child: child,
        );

  Future<void> _startLocalBootstrap() async {
    if (_bootstrapping) return;
    setState(() => _bootstrapping = true);
    try {
      await triggerLocalRuntimeBootstrapWithGuard(
        context,
        ref,
        stillApplicable: !_isIosDevice
            ? null
            : (status) => mounted &&
                _currentPage == 1 &&
                _selectedMode == 0 &&
                status.localSetupState == LocalRuntimeSetupState.available,
      );
    } finally {
      if (mounted) setState(() => _bootstrapping = false);
    }
  }

  Future<void> _recheckLocalSetup() async {
    if (_checkingLocal) return;
    setState(() => _checkingLocal = true);
    try {
      await ref.read(appProvider.notifier)
          .refreshNativeStatus(skipAutoConnect: true, forceFresh: true);
    } finally {
      if (mounted) setState(() => _checkingLocal = false);
    }
  }

  void _showRemoteMode() => setState(() => _selectedMode = 1);

  Future<void> _startInstalledEngine() async {
    if (_startingEngine || _bootstrapping) return;
    final now = ref.read(appProvider).nativeRuntimeStatus;
    if (!now.initialized || now.engineRunning || now.bootstrapActive ||
        now.localSetupState.isBlocked || now.engineState == 'starting') {
      return;
    }
    setState(() => _startingEngine = true);
    try {
      // Reuse the controller's guarded restart. No bootstrap or host switch here.
      await ref.read(appProvider.notifier).restartLocalEngine();
    } finally {
      if (mounted) setState(() => _startingEngine = false);
    }
  }

  _LocalStep _localStep(NativeRuntimeStatus rt, bool deploying) {
    if (_isIosDevice && rt.localSetupState.isBlocked) return _LocalStep.blocked;
    if (deploying) return _LocalStep.deploying;
    if (_startingEngine || rt.engineState == 'starting') return _LocalStep.starting;
    if (_isIosDevice && !rt.initialized &&
        rt.localSetupState != LocalRuntimeSetupState.available) {
      return _LocalStep.checking;
    }
    if (rt.engineState == 'error' ||
        (_isIosDevice && !rt.initialized && (rt.engineError?.isNotEmpty ?? false))) {
      return _LocalStep.failed;
    }
    if (!rt.initialized) return _LocalStep.missing;
    return rt.engineRunning ? _LocalStep.ready : _LocalStep.stopped;
  }

  Widget? _engineNotice(
    _LocalStep? step,
    NativeRuntimeStatus rt,
    ManagedHost activeHost,
    bool connected, {
    required bool checking,
  }) {
    final error = rt.engineError?.trim() ?? '';
    final minimum = rt.minimumLocalOsMajor;
    final (blockedTitle, blockedReason) = switch (rt.localSetupState) {
      LocalRuntimeSetupState.osUnsupported => (
        '系统版本不支持本机运行',
        minimum == null
            ? '请更新系统，或先连接远程电脑。'
            : '需要 iOS / iPadOS $minimum 或更高版本，可先连接远程电脑。',
      ),
      LocalRuntimeSetupState.hostUnavailable => (
        '当前安装包不支持本机运行',
        '安装包缺少本机运行组件，可先连接远程电脑。',
      ),
      LocalRuntimeSetupState.manifestMissing => (
        '安装包缺少校验信息',
        '请更换完整安装包，或先连接远程电脑。',
      ),
      _ => ('本机运行暂不可用', '可先连接远程电脑。'),
    };
    final notice = switch (step) {
      _LocalStep.blocked => GrassBagStatusBanner(
          tone: GrassBagBannerTone.warn,
          icon: CupertinoIcons.exclamationmark_triangle_fill,
          title: blockedTitle,
          message: blockedReason,
          padding: const EdgeInsets.all(11),
          borderRadius: 14,
        ),
      _LocalStep.checking => GrassBagStatusBanner(
          tone: GrassBagBannerTone.info,
          icon: CupertinoIcons.clock,
          title: checking ? '正在检查本机环境…' : '暂无法确认本机环境',
          message: '确认后可下载，也可直接连接远程电脑。',
          padding: const EdgeInsets.all(11),
          borderRadius: 14,
        ),
      _LocalStep.failed => GrassBagStatusBanner(
          tone: GrassBagBannerTone.error,
          icon: CupertinoIcons.exclamationmark_triangle_fill,
          title: rt.initialized ? '本机引擎启动失败' : '本机环境部署失败',
          message: (_isIosDevice
                  ? sanitizeIosRuntimeErrorMessage(error)
                  : (error.isNotEmpty ? error : null)) ??
              (rt.initialized
                  ? '重试启动即可，无需重新下载。'
                  : '请检查网络和存储空间后重试。'),
          padding: const EdgeInsets.all(11),
          borderRadius: 14,
        ),
      _LocalStep.stopped => const GrassBagStatusBanner(
          tone: GrassBagBannerTone.warn,
          icon: CupertinoIcons.pause_circle_fill,
          title: '本机引擎未启动',
          message: '点击下方按钮启动。',
          padding: EdgeInsets.all(11),
          borderRadius: 14,
        ),
      _LocalStep.starting => const GrassBagStatusBanner(
          tone: GrassBagBannerTone.info,
          icon: CupertinoIcons.clock,
          title: '正在启动本机引擎…',
          message: '启动完成后自动更新。',
          padding: EdgeInsets.all(11),
          borderRadius: 14,
        ),
      _LocalStep.ready => GrassBagStatusBanner(
          tone: GrassBagBannerTone.ok,
          icon: CupertinoIcons.checkmark_circle_fill,
          title: '本机引擎运行中',
          message: activeHost.isLocal
              ? (connected ? '可继续配置模型或开始对话。' : '引擎已启动，等待连接。')
              : '当前使用远程主机，不会自动切换。',
          padding: const EdgeInsets.all(11),
          borderRadius: 14,
        ),
      _LocalStep.missing || _LocalStep.deploying || null => null,
    };
    return notice == null ? null : Semantics(liveRegion: true, child: notice);
  }

  Future<void> _finishOnboarding() async {
    if (_finishing) return;
    setState(() => _finishing = true);
    try {
      final ctrl = ref.read(appProvider.notifier);
      ctrl.completeOnboarding();
      if (widget.onFinished != null) {
        widget.onFinished!();
      } else if (mounted && Navigator.of(context).canPop()) {
        Navigator.of(context).pop();
      }
    } finally {
      if (mounted) setState(() => _finishing = false);
    }
  }

  void _openWebUi() {
    Navigator.of(context).push(
      GrassBagPageRoute<void>(builder: (_) => const OfficialWebPage()),
    );
  }

  Future<void> _openModelSettings() async {
    final st = ref.read(appProvider);
    if (st.connectionPhase == ConnectionPhase.connected || st.providerCredentials.isNotEmpty) {
      showProviderCredentialsSheet(context, ref);
      return;
    }
    await Navigator.of(context).push(
      GrassBagPageRoute<void>(
        builder: (_) => SettingsPage(
          initialSection: SettingsSection.model,
          onOpenWebUi: _openWebUi,
        ),
      ),
    );
  }

  Future<void> _openPermissionsSettings() async {
    await Navigator.of(context).push(
      GrassBagPageRoute<void>(
        builder: (_) => SettingsPage(
          initialSection: SettingsSection.permissions,
          onOpenWebUi: _openWebUi,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final slice = ref.watch(
      appProvider.select(
        (s) => (
          glassTier: s.glassTier,
          activeHost: s.activeHost,
          hostsCount: s.hosts.length,
          nativeRuntimeStatus: s.nativeRuntimeStatus,
          nativeStatusHydrated: s.nativeStatusHydrated,
          runtimeProgressPct: s.runtimeProgressPct,
          runtimeProgressMsg: s.runtimeProgressMsg,
          runtimeProgressCanCancel: s.runtimeProgressCanCancel,
          connectionPhase: s.connectionPhase,
          routableCount: s.routableProviders.length,
          selectedModel: s.modelName,
          nativePermissions: s.nativePermissions,
        ),
      ),
    );

    final viewPad = MediaQuery.viewPaddingOf(context);
    final topPad = viewPad.top;
    final botPad = viewPad.bottom;
    final isWide = MediaQuery.sizeOf(context).width >= 760;

    final rt = slice.nativeRuntimeStatus;
    final isBootstrappingNow = _isMobileContainerDevice &&
        (_bootstrapping ||
            rt.bootstrapActive ||
            (slice.activeHost.isLocal && slice.connectionPhase == ConnectionPhase.bootstrapping) ||
            (slice.runtimeProgressPct > 0 && slice.runtimeProgressPct < 100));
    final localStep = _isMobileContainerDevice ? _localStep(rt, isBootstrappingNow) : null;
    final localReady = _isMobileContainerDevice
        ? localStep == _LocalStep.ready
        : (slice.activeHost.isLocal && slice.activeHost.isConnectedUsable);
    // Native process state and the selected host's live transport are
    // different facts. A cached online badge is not a connection.
    final connected = slice.connectionPhase == ConnectionPhase.connected &&
        slice.activeHost.isConnectedUsable;
    final remoteConnected = !slice.activeHost.isLocal && connected;
    final envReady = connected && (!slice.activeHost.isLocal || localReady);
    final modelReady = slice.routableCount > 0;

    ref.listen<String?>(
      appProvider.select((s) => s.pendingPairDeepLinkUri),
      (prev, next) {
        if (next != null && next.trim().isNotEmpty && next != prev && mounted) {
          _consumeOnboardingDeepLink(next);
        }
      },
    );

    final guardFirstLaunchAndroidBack =
        _currentPage == 0 && widget.isFirstLaunch && _isAndroidDevice;

    return PopScope(
      canPop: _currentPage == 0 && !guardFirstLaunchAndroidBack,
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) return;
        if (_currentPage > 0) {
          _goToPage(_currentPage - 1);
          return;
        }
        if (guardFirstLaunchAndroidBack) {
          if (isBootstrappingNow) {
            unawaited(() async {
              final ok = await showGrassBagConfirmDialog(
                context,
                title: '本机环境正在部署',
                message: '离开后会在后台继续，可在主界面查看进度。',
                confirmLabel: '后台继续',
              );
              if (ok && mounted) _finishOnboarding();
            }());
            return;
          }
          final now = DateTime.now();
          if (_lastBackPressedAt == null ||
              now.difference(_lastBackPressedAt!) > const Duration(seconds: 2)) {
            _lastBackPressedAt = now;
            ref.read(appProvider.notifier).showToast('再按一次返回退出 GrassBag', tone: ToastTone.info);
          } else {
            _lastBackPressedAt = null;
            final isLiveAndroidBinding = GrassBagNativeBridge.instance.isAndroidNative &&
                WidgetsBinding.instance is WidgetsFlutterBinding &&
                !WidgetsBinding.instance.runtimeType.toString().contains('Test');
            if (isLiveAndroidBinding) {
              unawaited(() async {
                final moved = await GrassBagNativeBridge.instance
                    .moveTaskToBack()
                    .timeout(const Duration(milliseconds: 800), onTimeout: () => false)
                    .catchError((_) => false);
                if (!moved) {
                  await SystemNavigator.pop();
                }
              }());
            } else {
              SystemNavigator.pop();
            }
          }
        }
      },
      child: Scaffold(
      backgroundColor: t.bgSolid,
      resizeToAvoidBottomInset: true,
      body: Stack(
        children: [
          // 1. Living Parallax Liquid Glass Ambient Mesh (pure-Canvas 120fps via CustomPainter.repaint,
          //    ZERO 120Hz AnimatedBuilder widget rebuilds!)
          Positioned.fill(
            child: RepaintBoundary(
              child: CustomPaint(
                painter: _OnboardingAmbientPainter(
                  pageOffset: _pageOffsetNotifier,
                  ambient: _welcomeEntranceCtrl,
                  isDark: t.isDark,
                  primary: t.primary,
                  primaryHi: t.primaryHi,
                  bg: t.bgSolid,
                ),
              ),
            ),
          ),

          // 2. Main 3-step PageView
          Positioned.fill(
            child: Column(
              children: [
                if (GrassBagAppleNativeUi.isMacOs)
                  const GbMacTitlebarStrip(height: 28),
                // Top Floating Glass Header (Back + Morphing 3-Pill Stepper + Skip/Close)
                Padding(
                  padding: EdgeInsets.fromLTRB(
                    16,
                    GrassBagAppleNativeUi.isMacOs ? 6.0 : topPad + 10,
                    16,
                    6,
                  ),
                  child: Center(
                    child: ConstrainedBox(
                      constraints: BoxConstraints(maxWidth: isWide ? 620 : double.infinity),
                      child: SizedBox(
                        height: 40,
                        child: GrassBagGlassBarLayer(
                          tier: slice.glassTier,
                          child: Stack(
                            alignment: Alignment.center,
                            children: [
                              // Left: Back button ONLY mounted on steps 1 & 2 (never leaves a ghost
                              // refractive SDF pill inside GrassBagGlassBarLayer on step 0!)
                              if (_currentPage > 0)
                                Align(
                                  alignment: Alignment.centerLeft,
                                  child: GrassBagGlassPillButton(
                                    tier: slice.glassTier,
                                    height: 36,
                                    useOwnLayer: false,
                                    padding: const EdgeInsets.symmetric(horizontal: 11),
                                    onTap: () => _goToPage(_currentPage - 1),
                                    child: Row(
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        Icon(CupertinoIcons.chevron_back,
                                            size: 14, color: t.text),
                                        const SizedBox(width: 2),
                                        Text(
                                          '上一步',
                                          style: TextStyle(
                                            fontSize: 12.5,
                                            fontWeight: FontWeight.w500,
                                            color: t.text,
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                                ),

                              // Center: Morphing 3-pill step indicator
                              ValueListenableBuilder<double>(
                                valueListenable: _pageOffsetNotifier,
                                builder: (_, offset, __) => _MorphingStepIndicator(
                                  pageOffset: offset,
                                  onTapStep: (idx) => _goToPage(idx, haptic: true),
                                ),
                              ),

                                // Right: Skip (first launch) or Close (replay)
                              Align(
                                alignment: Alignment.centerRight,
                                child: GrassBagGlassPillButton(
                                  tier: slice.glassTier,
                                  height: 36,
                                  useOwnLayer: false,
                                  padding: const EdgeInsets.symmetric(horizontal: 13),
                                  onTap: () async {
                                    if (widget.isFirstLaunch &&
                                        _currentPage < 2 &&
                                        isBootstrappingNow) {
                                      final ok = await showGrassBagConfirmDialog(
                                        context,
                                        title: '本机环境正在部署',
                                        message: '跳过后会在后台继续，可在主界面查看进度。',
                                        confirmLabel: '后台继续',
                                      );
                                      if (!ok || !mounted) return;
                                    }
                                    _finishOnboarding();
                                  },
                                  child: Text(
                                    _currentPage < 2
                                        ? (widget.isFirstLaunch ? '跳过' : '关闭')
                                        : '完成',
                                    textScaler: MediaQuery.textScalerOf(context)
                                        .clamp(maxScaleFactor: 1.2),
                                    style: TextStyle(
                                      fontSize: 12.5,
                                      fontWeight: FontWeight.w500,
                                      color: t.text2,
                                    ),
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
                ),

                // Swipeable 3-Page Body
                Expanded(
                  child: PageView(
                    controller: _pageCtrl,
                    physics: const BouncingScrollPhysics(),
                    onPageChanged: _onPageChanged,
                    children: [
                      _buildWelcomeStep(t, isWide, slice.glassTier),
                      _attachModeKeyboardAnchor(
                        _buildModeStep(
                          t,
                          isWide,
                          slice.glassTier,
                          rt,
                          slice.nativeStatusHydrated,
                          slice.runtimeProgressPct,
                          slice.runtimeProgressMsg,
                          slice.runtimeProgressCanCancel,
                          localReady,
                          localStep,
                          remoteConnected,
                          slice.activeHost,
                          slice.connectionPhase,
                        ),
                      ),
                      _buildReadyStep(
                        t,
                        isWide,
                        slice.glassTier,
                        envReady,
                        modelReady,
                        slice.activeHost,
                        slice.routableCount,
                        slice.selectedModel,
                        slice.nativePermissions,
                        localStep,
                      ),
                    ],
                  ),
                ),

                // Bottom Pinned Action Bar (isolated leaf listens to viewInsets so IME opening
                // NEVER rebuilds the full OnboardingPage & PageView!)
                Builder(
                  builder: (footerCtx) {
                    if (MediaQuery.viewInsetsOf(footerCtx).bottom > 80) {
                      return const SizedBox.shrink();
                    }
                    return _buildBottomFooter(
                      t,
                      isWide,
                      botPad,
                      slice.glassTier,
                      envReady: envReady,
                      activeHost: slice.activeHost,
                      modelReady: modelReady,
                    );
                  },
                ),
              ],
            ),
          ),

          // 3. Toast Feedback Overlay (drops near IME top when keyboard hides bottom footer)
          Builder(
            builder: (toastCtx) => GrassBagToastOverlay(
              bottomOffset: MediaQuery.viewInsetsOf(toastCtx).bottom > 80 ? 16.0 : 88.0,
            ),
          ),
        ],
      ),
      ),
    );
  }

  // ---------------------------------------------------------------------------
  // STEP 0 — Welcome Hero
  // ---------------------------------------------------------------------------
  Widget _buildWelcomeStep(
    GrassBagTokens t,
    bool isWide,
    GrassBagGlassTier tier,
  ) {
    final features = _isMobileContainerDevice
        ? [
            (
              icon: CupertinoIcons.cube_box_fill,
              color: t.primary,
              title: '本机运行环境',
              desc: _isIosDevice
                  ? '本地运行轻量引擎，无需电脑。'
                  : '本地运行容器引擎，离线可用。',
            ),
            (
              icon: CupertinoIcons.desktopcomputer,
              color: t.ok,
              title: '直连电脑与服务器',
              desc: '局域网自动发现，免装插件即可同步会话。',
            ),
            (
              icon: _isIosDevice
                  ? CupertinoIcons.chevron_left_slash_chevron_right
                  : CupertinoIcons.hand_draw_fill,
              color: t.warn,
              title: _isIosDevice ? '终端与文件共享' : '终端与手机操控',
              desc: _isIosDevice
                  ? '内置终端，与系统「文件」共享工作区。'
                  : '内置终端、文件对比与受控手机操作。',
            ),
          ]
        : [
            (
              icon: CupertinoIcons.desktopcomputer,
              color: t.primary,
              title: '直连电脑与服务器',
              desc: '局域网自动发现，或填入主机地址即可连接。',
            ),
            (
              icon: CupertinoIcons.sparkles,
              color: t.ok,
              title: '多渠道 AI 模型',
              desc: '支持 DeepSeek 登录、OpenAI、Anthropic 及自定义中转。',
            ),
            (
              icon: CupertinoIcons.chevron_left_slash_chevron_right,
              color: t.warn,
              title: '对话、终端与审批',
              desc: '实时查看工具调用与代码差异，高危操作需确认。',
            ),
          ];

    return LayoutBuilder(
      builder: (context, viewport) {
        final minContentHeight = math.max(0.0, viewport.maxHeight - 24.0);
        return SingleChildScrollView(
          physics: const BouncingScrollPhysics(parent: AlwaysScrollableScrollPhysics()),
          padding: const EdgeInsets.fromLTRB(20, 8, 20, 16),
          child: Center(
            child: ConstrainedBox(
              constraints: BoxConstraints(
                maxWidth: isWide ? 560 : double.infinity,
                minHeight: minContentHeight,
              ),
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  const SizedBox(height: 6),
                  // Apple-grade Squircle GrassBag Brand App Icon with subtle radial halo & glass rim
                  const Center(child: _OnboardingHeroAppIcon()),
                  const SizedBox(height: 16),
                  // Eyebrow glass capsule
                  Center(
                    child: GrassBagFresnelGlassSurface(
                      isPill: true,
                      innerWell: true,
                      tintColor: t.primarySoft,
                      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4.5),
                      child: Text(
                        'AI WORKSPACE',
                        style: TextStyle(
                          fontSize: 10.5,
                          fontWeight: FontWeight.w700,
                          letterSpacing: 1.15,
                          color: t.primary,
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(height: 10),
                  Text(
                    '欢迎使用 GrassBag',
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      fontSize: 28,
                      fontWeight: FontWeight.w800,
                      letterSpacing: -0.65,
                      height: 1.18,
                      color: t.text,
                    ),
                  ),
                  const SizedBox(height: 8),
                  Text(
                    _isMobileContainerDevice
                        ? '连主机、配模型，即可开始对话。'
                        : '连主机、验模型，即可开始对话。',
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      fontSize: 14.5,
                      height: 1.45,
                      color: t.text2,
                    ),
                  ),
                  const SizedBox(height: 24),
                  // 3 Staggered Frosted Value Cards
                  for (int i = 0; i < features.length; i++) ...[
                    _StaggeredEntrance(
                      controller: _welcomeEntranceCtrl,
                      start: 0.16 + i * 0.16,
                      end: (0.64 + i * 0.16).clamp(0.0, 1.0),
                      child: Padding(
                        padding: EdgeInsets.only(bottom: i == features.length - 1 ? 0 : 11),
                        child: GrassBagCard(
                          borderRadius: 20,
                          padding: const EdgeInsets.symmetric(horizontal: 15, vertical: 13.5),
                          child: Row(
                            children: [
                              GrassBagSquircleIcon(
                                icon: features[i].icon,
                                color: features[i].color,
                                size: 42,
                                iconSize: 20,
                              ),
                              const SizedBox(width: 13),
                              Expanded(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Text(
                                      features[i].title,
                                      style: TextStyle(
                                        fontSize: 14.5,
                                        fontWeight: FontWeight.w600,
                                        color: t.text,
                                      ),
                                    ),
                                    const SizedBox(height: 3),
                                    Text(
                                      features[i].desc,
                                      style: TextStyle(
                                        fontSize: 12.5,
                                        height: 1.42,
                                        color: t.text2,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ],
                  const SizedBox(height: 28),
                ],
              ),
            ),
          ),
        );
      },
    );
  }

  // ---------------------------------------------------------------------------
  // STEP 1 — Choose Mode (Local Container vs Remote PC/Server)
  // ---------------------------------------------------------------------------
  Widget _buildModeChoices({
    required Widget local,
    required Widget remote,
  }) => LayoutBuilder(
        builder: (context, constraints) {
          final titleScale = MediaQuery.textScalerOf(context).scale(14) / 14;
          // Use the panel's width, not the device class: an iPad window can
          // be as narrow as a phone, especially at accessibility text sizes.
          final stack = _isIosDevice &&
              constraints.maxWidth < math.max(290.0, 220.0 * titleScale);
          return stack
              ? Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [local, const SizedBox(height: 10), remote],
                )
              : Row(
                  children: [
                    Expanded(child: local),
                    const SizedBox(width: 10),
                    Expanded(child: remote),
                  ],
                );
        },
      );

  Widget _buildModeStep(
    GrassBagTokens t,
    bool isWide,
    GrassBagGlassTier tier,
    NativeRuntimeStatus rt,
    bool statusHydrated,
    int runtimeProgressPct,
    String runtimeProgressMsg,
    bool runtimeProgressCanCancel,
    bool localReady,
    _LocalStep? localStep,
    bool remoteConnected,
    ManagedHost activeHost,
    ConnectionPhase connectionPhase,
  ) {
    final progress = (runtimeProgressPct / 100.0).clamp(0.0, 1.0);
    final isBootstrappingNow = localStep == _LocalStep.deploying;
    final isRemoteThin = _isMobileContainerDevice && !rt.hasBundledRuntimePayloads;
    final cached = rt.cachedRuntimePendingVerification;
    final downloadAction = cached
        ? '校验并部署'
        : (rt.hasPartialDownload ? '继续下载' : '下载并部署');
    final estimate = rt.formattedDownloadSize;
    final downloadLabel = cached || estimate.isEmpty
        ? downloadAction
        : '$downloadAction（${rt.runtimeDownloadSummary}）';
    final localHasError = localStep == _LocalStep.failed;
    final localBlocked = localStep == _LocalStep.blocked;
    final localUnconfirmed = localStep == _LocalStep.checking;
    final checking = _checkingLocal || !statusHydrated;
    final liveConnection =
        connectionPhase == ConnectionPhase.connected && activeHost.isConnectedUsable;
    final showLocalReady = localReady &&
        (!_isIosDevice || (activeHost.isLocal && liveConnection));
    final notice = _engineNotice(
      localStep, rt, activeHost, liveConnection, checking: checking,
    );
    final isIosLightweight = _isIosDevice && rt.executorMode == 'nodemobile-only';
    final launcherDisplay = _isIosDevice
        ? (isIosLightweight ? 'NodeMobile 轻量运行架构' : 'iSH + NodeMobile 双层架构')
        : (rt.executorMode.startsWith('proot') ? '标准兼容内核' : '高速原生内核');
    final localInstalled = _isMobileContainerDevice && rt.initialized;
    final localStopped = localStep == _LocalStep.stopped;
    final localStarting = localStep == _LocalStep.starting;
    final desktopLocalConnected =
        !_isMobileContainerDevice && activeHost.isLocal && liveConnection;
    final kernel = ref.watch(appProvider.select((s) => s.kernel));
    final kernelShortName = kernel.kernelShortName;
    final mirrorCaption = Text(
      '下载源：${rt.runtimeMirrorDisplayLabel} · 切换镜像',
      style: TextStyle(fontSize: 11.5, color: t.text3),
    );
    final mobileLocalSubtitle = switch (localStep) {
      _LocalStep.blocked => '暂不可用',
      _LocalStep.checking => '待检查',
      _ => localInstalled
          ? (localReady ? '引擎运行中' : '已安装')
          : (isRemoteThin
              ? rt.runtimeDownloadSummary
              : (_isIosDevice
                  ? (isIosLightweight ? '内置本机引擎' : '内置 Alpine')
                  : '内置 Ubuntu')),
    };

    return SingleChildScrollView(
      keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
      physics: const BouncingScrollPhysics(parent: AlwaysScrollableScrollPhysics()),
      padding: const EdgeInsets.fromLTRB(18, 8, 18, 18),
      child: Center(
        child: ConstrainedBox(
          constraints: BoxConstraints(maxWidth: isWide ? 580 : double.infinity),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                '选择运行方式',
                textAlign: TextAlign.center,
                style: TextStyle(
                  fontSize: 23,
                  fontWeight: FontWeight.w700,
                  letterSpacing: -0.5,
                  color: t.text,
                ),
              ),
              const SizedBox(height: 6),
              Text(
                _isMobileContainerDevice
                    ? '可选本机运行，或直连远程主机。'
                    : '使用本机服务，或连接远程主机。',
                textAlign: TextAlign.center,
                style: TextStyle(fontSize: 13, height: 1.42, color: t.text2),
              ),
              const SizedBox(height: 16),

              _buildModeChoices(
                local: _ModeChoiceCard(
                  icon: _isMobileContainerDevice
                      ? CupertinoIcons.device_phone_portrait
                      : CupertinoIcons.device_laptop,
                  title: _isMobileContainerDevice
                      ? '本机独立运行'
                      : (GrassBagAppleNativeUi.isMacOs ? '本机 Mac 服务' : '连接本机服务'),
                  subtitle: _isMobileContainerDevice
                      ? mobileLocalSubtitle
                      : (GrassBagAppleNativeUi.isMacOs ? '${kernel.desktopCoreLabel} / 3080' : '127.0.0.1:3080'),
                  badge: showLocalReady
                      ? '已就绪'
                      : (_isMobileContainerDevice && !localInstalled &&
                              !localHasError && !localBlocked && !localUnconfirmed
                          ? '推荐' : null),
                  badgeOk: showLocalReady,
                  selected: _selectedMode == 0,
                  onTap: () => setState(() => _selectedMode = 0),
                ),
                remote: _ModeChoiceCard(
                  icon: CupertinoIcons.desktopcomputer,
                  title: '连接远程电脑',
                  subtitle: '电脑或服务器',
                  badge: remoteConnected ? '已接入' : '免装插件',
                  badgeOk: remoteConnected,
                  selected: _selectedMode == 1,
                  onTap: _showRemoteMode,
                ),
              ),
              const SizedBox(height: 14),

              AnimatedSize(
                duration: GrassBagMotion.duration(
                  context,
                  const Duration(milliseconds: 220),
                ),
                curve: Curves.easeOutCubic,
                alignment: Alignment.topCenter,
                child: AnimatedSwitcher(
                  duration: GrassBagMotion.duration(
                    context,
                    const Duration(milliseconds: 220),
                  ),
                  switchInCurve: Curves.easeOutCubic,
                  switchOutCurve: Curves.easeInCubic,
                  layoutBuilder: (currentChild, previousChildren) => Stack(
                    alignment: Alignment.topCenter,
                    children: [
                      for (final prev in previousChildren)
                        Positioned(top: 0, left: 0, right: 0, child: prev),
                      if (currentChild != null) currentChild,
                    ],
                  ),
                  child: (_selectedMode == 0)
                    ? KeyedSubtree(
                        key: const ValueKey('mode-local'),
                        child: GrassBagCard(
                          borderRadius: 24,
                          padding: const EdgeInsets.all(16),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              Row(
                                children: [
                                  GrassBagSquircleIcon(
                                    icon: localReady
                                        ? CupertinoIcons.checkmark_seal_fill
                                        : CupertinoIcons.cube_box_fill,
                                    color: localReady
                                        ? t.ok
                                        : (localHasError ? t.err : t.primary),
                                    size: 40,
                                    iconSize: 19,
                                  ),
                                  const SizedBox(width: 12),
                                  Expanded(
                                    child: Column(
                                      crossAxisAlignment: CrossAxisAlignment.start,
                                      children: [
                                        Text(
                                          _isMobileContainerDevice
                                              ? '本机运行环境'
                                              : '本机引擎',
                                          style: TextStyle(
                                            fontSize: 15,
                                            fontWeight: FontWeight.w600,
                                            color: t.text,
                                          ),
                                        ),
                                        const SizedBox(height: 2),
                                        Text(
                                          localBlocked || localUnconfirmed
                                              ? '先检查运行条件'
                                              : _isMobileContainerDevice
                                                  ? (_isIosDevice
                                                      ? rt.containerVersion
                                                      : '${rt.containerVersion} · $launcherDisplay')
                                                  : '自动连接本机 127.0.0.1:3080',
                                          style: TextStyle(fontSize: 11.5, color: t.text3),
                                        ),
                                      ],
                                    ),
                                  ),
                                ],
                              ),
                              if (!localBlocked && !localUnconfirmed) ...[
                                const SizedBox(height: 12),
                                Text(
                                  _isMobileContainerDevice
                                    ? (localInstalled
                                        ? '本地运行工作区与工具；云端模型需联网。'
                                        : isRemoteThin
                                            ? (cached
                                                ? '已缓存，校验失败将重新下载。'
                                                : '支持断点续传与完整性校验。')
                                            : '首次使用将解压内置运行环境，无需下载。')
                                    : '可连接本机 ${kernel.cliWebCommand}，或在右侧接入远程主机。',
                                  style: TextStyle(fontSize: 12.5, height: 1.5, color: t.text2),
                                ),
                              ],
                              if (isBootstrappingNow) ...[
                                const SizedBox(height: 14),
                                GrassBagProgressBar(
                                  value: progress > 0 ? progress : null,
                                  height: 7,
                                  color: t.primary,
                                  trackColor: t.fill1,
                                ),
                                const SizedBox(height: 7),
                                Row(
                                  children: [
                                    GrassBagActivityIndicator(radius: 7, color: t.primary),
                                    const SizedBox(width: 8),
                                    Expanded(
                                      child: Text(
                                        runtimeProgressMsg.isNotEmpty &&
                                                (!_isIosDevice || runtimeProgressPct > 0)
                                            ? '$runtimeProgressMsg（$runtimeProgressPct%）'
                                            : '正在初始化本机环境（$runtimeProgressPct%）…',
                                        style: TextStyle(fontSize: 12, color: t.text2),
                                      ),
                                    ),
                                  ],
                                ),
                              ],
                              if (notice != null) ...[
                                const SizedBox(height: 12),
                                notice,
                              ],
                              if (localBlocked || localUnconfirmed) ...[
                                const SizedBox(height: 14),
                                if (localUnconfirmed && !checking) ...[
                                  GrassBagSecondaryGlassButton(
                                    label: '重新检查本机环境',
                                    icon: CupertinoIcons.arrow_clockwise,
                                    height: 44,
                                    tier: tier,
                                    insideGlass: true,
                                    onTap: _recheckLocalSetup,
                                  ),
                                  const SizedBox(height: 8),
                                ],
                                CupertinoButton.filled(
                                  minimumSize: const Size(44, 44),
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 14, vertical: 10,
                                  ),
                                  borderRadius: BorderRadius.circular(18),
                                  onPressed: _showRemoteMode,
                                  child: const Text(
                                    '改用远程连接',
                                    textAlign: TextAlign.center,
                                    style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600),
                                  ),
                                ),
                              ] else if (localStopped || (localHasError && localInstalled)) ...[
                                const SizedBox(height: 14),
                                GrassBagPrimaryGlassButton(
                                  label: localHasError ? '重试启动本机引擎' : '启动本机引擎',
                                  icon: localHasError
                                      ? CupertinoIcons.arrow_clockwise
                                      : CupertinoIcons.play_fill,
                                  height: 48,
                                  tier: tier,
                                  insideGlass: true,
                                  onTap: _startInstalledEngine,
                                ),
                              ] else if (_isMobileContainerDevice && !localInstalled && !localStarting) ...[
                                const SizedBox(height: 14),
                                if (isBootstrappingNow && runtimeProgressCanCancel)
                                  Row(
                                    children: [
                                      Expanded(
                                        child: GrassBagPrimaryGlassButton(
                                          label: '正在下载环境（$runtimeProgressPct%）…',
                                          icon: CupertinoIcons.cloud_download_fill,
                                          height: 44,
                                          tier: tier,
                                          insideGlass: true,
                                          enabled: false,
                                          onTap: null,
                                        ),
                                      ),
                                      const SizedBox(width: 8),
                                      GrassBagSecondaryGlassButton(
                                        label: '暂停',
                                        icon: CupertinoIcons.pause_fill,
                                        height: 44,
                                        padding: const EdgeInsets.symmetric(horizontal: 14),
                                        tier: tier,
                                        insideGlass: true,
                                        onTap: () => unawaited(
                                          ref.read(appProvider.notifier).cancelLocalRuntimeBootstrap(),
                                        ),
                                      ),
                                    ],
                                  )
                                else if (localHasError && isRemoteThin && !isBootstrappingNow)
                                  Row(
                                    children: [
                                      Expanded(
                                        child: GrassBagPrimaryGlassButton(
                                          label: '重试部署',
                                          icon: CupertinoIcons.arrow_clockwise,
                                          height: 44,
                                          tier: tier,
                                          insideGlass: true,
                                          onTap: _startLocalBootstrap,
                                        ),
                                      ),
                                      const SizedBox(width: 8),
                                      GrassBagSecondaryGlassButton(
                                        label: '切换下载源',
                                        icon: CupertinoIcons.globe,
                                        height: 44,
                                        padding: const EdgeInsets.symmetric(horizontal: 14),
                                        tier: tier,
                                        insideGlass: true,
                                        onTap: () => showRuntimeMirrorSheet(context, ref),
                                      ),
                                    ],
                                  )
                                else
                                  GrassBagPrimaryGlassButton(
                                    label: isBootstrappingNow
                                        ? '正在部署本机环境…'
                                        : (localHasError
                                            ? '重试部署'
                                            : (isRemoteThin ? downloadLabel : '部署本机环境')),
                                    icon: isRemoteThin
                                        ? CupertinoIcons.cloud_download_fill
                                        : CupertinoIcons.rocket_fill,
                                    height: 44,
                                    tier: tier,
                                    insideGlass: true,
                                    enabled: !isBootstrappingNow,
                                    onTap: isBootstrappingNow ? null : _startLocalBootstrap,
                                  ),
                                if (isRemoteThin && !isBootstrappingNow) ...[
                                  const SizedBox(height: 8),
                                  Center(
                                    child: GrassBagSpringTap(
                                      onTap: () => showRuntimeMirrorSheet(context, ref),
                                      child: Padding(
                                        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                                        child: Row(
                                          mainAxisSize: MainAxisSize.min,
                                          children: [
                                            Icon(CupertinoIcons.globe, size: 12.5, color: t.text3),
                                            const SizedBox(width: 5),
                                            if (_isIosDevice)
                                              Flexible(child: mirrorCaption)
                                            else
                                              mirrorCaption,
                                          ],
                                        ),
                                      ),
                                    ),
                                  ),
                                ],
                              ] else if (!_isMobileContainerDevice) ...[
                                const SizedBox(height: 14),
                                if (desktopLocalConnected)
                                  GrassBagStatusBanner(
                                    tone: GrassBagBannerTone.ok,
                                    icon: CupertinoIcons.checkmark_circle_fill,
                                    title: '已连接本机引擎',
                                    message: '${activeHost.address} · ${activeHost.latency}',
                                    padding: const EdgeInsets.all(11),
                                    borderRadius: 14,
                                  )
                                else
                                  GrassBagPrimaryGlassButton(
                                    label: connectionPhase == ConnectionPhase.connecting &&
                                            activeHost.isLocal
                                        ? '正在探测并连接本机服务…'
                                        : (GrassBagAppleNativeUi.isMacOs
                                            ? '自动探测并连接本机 Mac $kernelShortName'
                                            : '连接本机 127.0.0.1:3080'),
                                    icon: CupertinoIcons.link,
                                    height: 44,
                                    tier: tier,
                                    insideGlass: true,
                                    enabled: !(connectionPhase == ConnectionPhase.connecting &&
                                        activeHost.isLocal),
                                    onTap: (connectionPhase == ConnectionPhase.connecting &&
                                            activeHost.isLocal)
                                        ? null
                                        : () => unawaited(
                                              GrassBagAppleNativeUi.isMacOs
                                                  ? ref
                                                      .read(appProvider.notifier)
                                                      .probeAndRefreshHost('local')
                                                  : ref
                                                      .read(appProvider.notifier)
                                                      .switchHost('local'),
                                            ),
                                  ),
                              ],
                            ],
                          ),
                        ),
                      )
                    : KeyedSubtree(
                        key: const ValueKey('mode-remote'),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            if (remoteConnected) ...[
                              GrassBagStatusBanner(
                                tone: GrassBagBannerTone.ok,
                                icon: CupertinoIcons.checkmark_circle_fill,
                                title: '已接入远程主机「${activeHost.name}」',
                                message: '${activeHost.address} · ${activeHost.latency}',
                                padding: const EdgeInsets.all(12),
                                borderRadius: 16,
                                action: GrassBagSecondaryGlassButton(
                                  label: _expandRemoteCardWhenConnected ? '收起主机列表' : '更换远程主机',
                                  icon: _expandRemoteCardWhenConnected
                                      ? CupertinoIcons.chevron_up
                                      : CupertinoIcons.arrow_2_squarepath,
                                  height: 32,
                                  tier: tier,
                                  insideGlass: true,
                                  onTap: () => setState(
                                    () => _expandRemoteCardWhenConnected =
                                        !_expandRemoteCardWhenConnected,
                                  ),
                                ),
                              ),
                              if (_expandRemoteCardWhenConnected) const SizedBox(height: 10),
                            ],
                            if (!remoteConnected ||
                                _expandRemoteCardWhenConnected ||
                                _keepRemoteCardMounted)
                              RemoteHostConnectCard(
                                key: ValueKey('onboarding-remote-card-$_deepLinkPairKeyGen'),
                                showHeader: false,
                                connectImmediately: true,
                                confirmBeforeConnect: _pendingDeepLinkConfirm,
                                initiallyShowGuide: false,
                                autoScanLan: !remoteConnected && !_pendingDeepLinkConfirm,
                                readyActionLabel: '继续配置模型',
                                initialInput: _savedRemoteInput.isEmpty ? null : _savedRemoteInput,
                                initialToken: _savedRemoteToken.isEmpty ? null : _savedRemoteToken,
                                initialName: _savedRemoteName.isEmpty ? null : _savedRemoteName,
                                initialAllowBadCerts: _savedRemoteAllowBadCerts,
                                initialDiagnosis: _savedRemoteDiagnosis,
                                onDraftChanged: ({
                                  required String address,
                                  required String token,
                                  required String name,
                                  required bool allowBadCerts,
                                }) {
                                  _savedRemoteInput = address;
                                  _savedRemoteToken = token;
                                  _savedRemoteName = name;
                                  _savedRemoteAllowBadCerts = allowBadCerts;
                                },
                                onDiagnosisChanged: (diag) {
                                  _savedRemoteDiagnosis = diag;
                                },
                                onConnectedHost: (_) {
                                  setState(() {
                                    _pendingDeepLinkConfirm = false;
                                    _expandRemoteCardWhenConnected = false;
                                    _keepRemoteCardMounted = false;
                                  });
                                  _goToPage(2);
                                },
                              ),
                          ],
                        ),
                      ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  // ---------------------------------------------------------------------------
  // STEP 2 — Ready & Quick Model / Permissions Setup
  // ---------------------------------------------------------------------------
  Widget _buildReadyStep(
    GrassBagTokens t,
    bool isWide,
    GrassBagGlassTier tier,
    bool envReady,
    bool modelReady,
    ManagedHost activeHost,
    int routableCount,
    String selectedModel,
    NativePermissionsStatus perms,
    _LocalStep? localStep,
  ) {
    final canStartEngine = activeHost.isLocal && localStep == _LocalStep.stopped;
    final allReady = envReady && modelReady;
    return SingleChildScrollView(
      physics: const BouncingScrollPhysics(parent: AlwaysScrollableScrollPhysics()),
      padding: const EdgeInsets.fromLTRB(18, 10, 18, 18),
      child: Center(
        child: ConstrainedBox(
          constraints: BoxConstraints(maxWidth: isWide ? 560 : double.infinity),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const SizedBox(height: 6),
              // Celebration Emblem
              Center(
                child: Builder(
                  builder: (context) {
                    final highContrast =
                        MediaQuery.maybeHighContrastOf(context) ?? false;
                    final ambientTier = resolveAmbientGlassTier(context);
                    final scopedTier = GrassBagGlassTierScope.maybeOf(context);
                    final effectiveTier = ambientTier == GrassBagGlassTier.solid
                        ? GrassBagGlassTier.solid
                        : (scopedTier != null
                            ? ambientTier
                            : GrassBagGlassConfig.applyThermalRelief(tier));
                    final isSolid = effectiveTier == GrassBagGlassTier.solid;
                    final isLiquid = effectiveTier == GrassBagGlassTier.liquid;
                    final isFrosted =
                        effectiveTier == GrassBagGlassTier.frosted;
                    final emblemAccent = allReady ? t.ok : t.primary;
                    final Color emblemFill;
                    if (isSolid || highContrast) {
                      emblemFill = allReady ? t.okSoft : t.primarySoft;
                    } else if (isLiquid) {
                      emblemFill =
                          emblemAccent.withValues(alpha: t.isDark ? 0.14 : 0.11);
                    } else {
                      emblemFill =
                          emblemAccent.withValues(alpha: t.isDark ? 0.19 : 0.14);
                    }
                    final emblemFg = t.isDark
                        ? Color.lerp(emblemAccent, Colors.white, 0.14)!
                        : emblemAccent;
                    final Border? emblemBorder = highContrast
                        ? Border.all(
                            color: emblemAccent.withValues(
                              alpha: t.isDark ? 0.72 : 0.60,
                            ),
                            width: 1.0,
                          )
                        : null;
                    final circle = Container(
                      width: 78,
                      height: 78,
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        color: emblemFill,
                        border: emblemBorder,
                      ),
                      child: Icon(
                        allReady
                            ? CupertinoIcons.checkmark_alt
                            : CupertinoIcons.sparkles,
                        size: 36,
                        color: emblemFg,
                      ),
                    );
                    if (isSolid || highContrast) return circle;
                    return CustomPaint(
                      key: const ValueKey('onboarding-ready-emblem-rim'),
                      foregroundPainter: GrassBagFresnelRimPainter(
                        isDark: t.isDark,
                        isCircle: true,
                        tinted: true,
                        accent: emblemAccent,
                        frosted: isFrosted,
                        paintTopSheen: isLiquid,
                        strokeWidth: isLiquid ? 0.65 : 0.55,
                      ),
                      child: circle,
                    );
                  },
                ),
              ),
              const SizedBox(height: 16),
              Text(
                allReady
                    ? '准备就绪'
                    : (envReady ? '接入 AI 模型' : '请先连接主机'),
                textAlign: TextAlign.center,
                style: TextStyle(
                  fontSize: 24,
                  fontWeight: FontWeight.w700,
                  letterSpacing: -0.5,
                  color: t.text,
                ),
              ),
              const SizedBox(height: 6),
              Text(
                allReady
                    ? '环境与模型已就绪，可以开始对话。'
                    : (envReady
                        ? '登录 DeepSeek 或添加 API Key，也可稍后配置。'
                        : '模型保存在主机中，连上主机后即可配置。'),
                textAlign: TextAlign.center,
                style: TextStyle(fontSize: 13, height: 1.45, color: t.text2),
              ),
              const SizedBox(height: 20),

              // Checklist Status Card
              GrassBagCard(
                borderRadius: 24,
                padding: const EdgeInsets.all(12),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    // 1. Runtime / Host Row
                    _ReadyStatusRow(
                      done: envReady,
                      icon: activeHost.isLocal
                          ? CupertinoIcons.device_phone_portrait
                          : CupertinoIcons.desktopcomputer,
                      title: envReady
                          ? '运行环境已就绪 · ${activeHost.name}'
                          : '运行环境未就绪',
                      subtitle: envReady
                          ? (activeHost.isLocal
                              ? (_isMobileContainerDevice
                                  ? '本机引擎已连接'
                                  : '本机引擎 (${activeHost.address})')
                              : '${activeHost.address} · ${activeHost.latency}')
                          : (_isMobileContainerDevice
                              ? '返回上一步部署本机环境或连接远程电脑'
                              : '返回上一步连接本机或远程主机'),
                      trailing: envReady
                          ? null
                          : GrassBagSpringTap(
                              onTap: () {
                                if (canStartEngine) {
                                  unawaited(_startInstalledEngine());
                                } else {
                                  _goToPage(1);
                                }
                              },
                              enablePointerGlow: false,
                              haptic: true,
                              child: GrassBagFresnelGlassSurface(
                                isPill: true,
                                innerWell: true,
                                interactive: true,
                                tintColor: t.primarySoft,
                                padding: const EdgeInsets.symmetric(
                                    horizontal: 11, vertical: 5.5),
                                child: Text(
                                  canStartEngine ? '启动引擎' : '去配置',
                                  style: TextStyle(
                                    fontSize: 12,
                                    fontWeight: FontWeight.w600,
                                    color: t.primary,
                                  ),
                                ),
                              ),
                            ),
                    ),
                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: 11),
                      child: Divider(height: 0.5, color: t.sep),
                    ),

                    // 2. Model Provider Row + 1-Tap Quick Actions (ONLY actionable once a host is connected!)
                    _ReadyStatusRow(
                      done: modelReady,
                      icon: CupertinoIcons.sparkles,
                      title: modelReady
                          ? 'AI 模型已就绪（$routableCount 个渠道）'
                          : (envReady ? '配置 AI 模型' : '连接主机后配置模型'),
                      subtitle: modelReady
                          ? (selectedModel.isNotEmpty
                              ? '默认模型：$selectedModel'
                              : '可随时在对话中切换模型')
                          : (envReady
                              ? '支持 DeepSeek 登录、OpenAI、Anthropic 及自定义中转'
                              : '请先连接主机，或直接进入首页'),
                    ),
                    if (!modelReady && !envReady) ...[
                      const SizedBox(height: 11),
                      GrassBagPrimaryGlassButton(
                        label: '先连接主机',
                        icon: CupertinoIcons.arrow_left_circle_fill,
                        height: 40,
                        padding: const EdgeInsets.symmetric(horizontal: 12),
                        tier: tier,
                        insideGlass: true,
                        onTap: () => _goToPage(1),
                      ),
                    ] else if (!modelReady && envReady) ...[
                      const SizedBox(height: 11),
                      LayoutBuilder(
                        builder: (context, constraints) {
                          final loginBtn = GrassBagPrimaryGlassButton(
                            label: '登录 DeepSeek',
                            icon: CupertinoIcons.person_crop_circle_badge_checkmark,
                            height: 38,
                            padding: const EdgeInsets.symmetric(horizontal: 10),
                            tier: tier,
                            insideGlass: true,
                            onTap: () => launchDeepSeekSignInFlow(context, ref),
                          );
                          final apiBtn = GrassBagSecondaryGlassButton(
                            label: 'API Key / 中转',
                            icon: CupertinoIcons.slider_horizontal_3,
                            height: 38,
                            padding: const EdgeInsets.symmetric(horizontal: 10),
                            tier: tier,
                            insideGlass: true,
                            accentForeground: true,
                            onTap: _openModelSettings,
                          );
                          if (constraints.maxWidth < 316) {
                            return Column(
                              crossAxisAlignment: CrossAxisAlignment.stretch,
                              children: [
                                loginBtn,
                                const SizedBox(height: 8),
                                apiBtn,
                              ],
                            );
                          }
                          return Row(
                            children: [
                              Expanded(child: loginBtn),
                              const SizedBox(width: 8),
                              Expanded(child: apiBtn),
                            ],
                          );
                        },
                      ),
                    ],

                    // 3. Inline Android System Permissions Setup (Accessibility, Overlay, Battery, Notifications, Storage)
                    if (_isAndroidDevice) ...[
                      Padding(
                        padding: const EdgeInsets.symmetric(vertical: 12),
                        child: Divider(height: 0.5, color: t.sep),
                      ),
                      Row(
                        children: [
                          Expanded(
                            child: Text(
                              '手机权限（可选）',
                              style: TextStyle(
                                fontSize: 12.5,
                                fontWeight: FontWeight.w600,
                                color: t.text2,
                              ),
                            ),
                          ),
                          Text(
                            '已授权 ${[
                              perms.accessibilityEnabled,
                              perms.overlayGranted,
                              perms.batteryOptIgnored,
                              perms.notificationsGranted,
                              perms.allFilesGranted,
                            ].where((e) => e).length}/5',
                            style: TextStyle(
                              fontSize: 11.5,
                              fontWeight: FontWeight.w600,
                              color: perms.accessibilityEnabled ? t.ok : t.text3,
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 10),
                      GrassBagSheetSection(
                        borderRadius: 12,
                        dividerIndent: 54,
                        children: [
                          _OnboardingPermissionTile(
                            done: perms.accessibilityEnabled,
                            warn: perms.accessibilityNeedsRetoggle,
                            icon: CupertinoIcons.hand_draw_fill,
                            title: perms.accessibilityEnabled
                                ? '无障碍服务'
                                : (perms.accessibilityNeedsRetoggle ? '无障碍服务需重开' : '无障碍服务'),
                            subtitle: perms.accessibilityEnabled
                                ? '支持读屏与跨应用操作'
                                : (perms.sdkInt >= 33
                                    ? '灰显时请先在「应用详情」允许受限设置'
                                    : '用于跨应用操作手机'),
                            actionLabel: perms.accessibilityEnabled ? '已开启' : '去开启',
                            secondaryLabel: (!perms.accessibilityEnabled && perms.sdkInt >= 33) ? '应用详情' : null,
                            onSecondaryTap: () => GrassBagNativeBridge.instance.openPermissionSettings('app_details'),
                            onTap: () => GrassBagNativeBridge.instance.openPermissionSettings('accessibility'),
                          ),
                          _OnboardingPermissionTile(
                            done: perms.overlayGranted,
                            icon: CupertinoIcons.layers_alt_fill,
                            title: '悬浮窗权限',
                            subtitle: '显示悬浮状态与确认弹窗',
                            actionLabel: perms.overlayGranted ? '已授权' : '去授权',
                            onTap: () => GrassBagNativeBridge.instance.openPermissionSettings('overlay'),
                          ),
                          _OnboardingPermissionTile(
                            done: perms.batteryOptIgnored,
                            icon: CupertinoIcons.battery_100,
                            title: '忽略电池优化',
                            subtitle: '防止切后台后服务断连',
                            actionLabel: perms.batteryOptIgnored ? '已豁免' : '去设置',
                            onTap: () => GrassBagNativeBridge.instance.openPermissionSettings('battery'),
                          ),
                          _OnboardingPermissionTile(
                            done: perms.notificationsGranted,
                            icon: CupertinoIcons.bell_fill,
                            title: '通知权限',
                            subtitle: '任务提醒与后台保活',
                            actionLabel: perms.notificationsGranted ? '已允许' : '去授权',
                            onTap: () => unawaited(
                              ref.read(appProvider.notifier).requestRuntimePermission('notifications'),
                            ),
                          ),
                          _OnboardingPermissionTile(
                            done: perms.allFilesGranted,
                            icon: CupertinoIcons.folder_fill,
                            title: '公共存储访问',
                            subtitle: '读写下载与文档目录',
                            actionLabel: perms.allFilesGranted ? '已允许' : '去开启',
                            onTap: () {
                              if (perms.sdkInt < 30) {
                                unawaited(ref.read(appProvider.notifier).requestRuntimePermission('storage'));
                              } else {
                                unawaited(GrassBagNativeBridge.instance.openPermissionSettings('storage'));
                              }
                            },
                          ),
                        ],
                      ),
                      const SizedBox(height: 6),
                      Align(
                        alignment: Alignment.centerRight,
                        child: GrassBagSpringTap(
                          onTap: _openPermissionsSettings,
                          child: Padding(
                            padding: const EdgeInsets.symmetric(vertical: 4, horizontal: 2),
                            child: Text(
                              '查看完整权限中心 ›',
                              style: TextStyle(
                                fontSize: 12,
                                fontWeight: FontWeight.w600,
                                color: t.primary,
                              ),
                            ),
                          ),
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildBottomFooter(
    GrassBagTokens t,
    bool isWide,
    double botPad,
    GrassBagGlassTier tier, {
    required bool envReady,
    required ManagedHost activeHost,
    required bool modelReady,
  }) {
    final bottomInset = botPad > 0 ? botPad + 12.0 : 18.0;
    return Padding(
      padding: EdgeInsets.fromLTRB(20, 8, 20, bottomInset),
      child: Center(
        child: ConstrainedBox(
          constraints: BoxConstraints(maxWidth: isWide ? 560 : double.infinity),
          child: SizedBox(
            width: double.infinity,
            child: switch (_currentPage) {
              0 => GrassBagPrimaryGlassButton(
                  label: '开始配置',
                  icon: CupertinoIcons.arrow_right_circle_fill,
                  height: 50,
                  tier: tier,
                  onTap: () => _goToPage(1),
                ),
              1 => envReady
                  ? GrassBagPrimaryGlassButton(
                      // Browsing a setup tab never switches the conversation.
                      label: (_selectedMode == 0) == activeHost.isLocal
                          ? '继续下一步'
                          : activeHost.isLocal
                              ? '继续使用本机'
                              : '继续使用远程主机 · ${activeHost.name}',
                      icon: CupertinoIcons.arrow_right_circle_fill,
                      height: 50,
                      tier: tier,
                      onTap: () => _goToPage(2),
                    )
                  : GrassBagSecondaryGlassButton(
                      label: '稍后配置',
                      icon: CupertinoIcons.arrow_right_circle,
                      height: 50,
                      tier: tier,
                      accentForeground: true,
                      onTap: () => _goToPage(2),
                    ),
              _ => modelReady
                  ? GrassBagPrimaryGlassButton(
                      label: _finishing ? '正在进入…' : '开始使用',
                      icon: CupertinoIcons.sparkles,
                      height: 50,
                      tier: tier,
                      enabled: !_finishing,
                      onTap: _finishing ? null : _finishOnboarding,
                    )
                  : GrassBagSecondaryGlassButton(
                      label: _finishing
                          ? '正在进入…'
                          : (envReady ? '稍后配置模型' : '先进入首页'),
                      icon: CupertinoIcons.arrow_right_circle,
                      height: 50,
                      tier: tier,
                      accentForeground: true,
                      enabled: !_finishing,
                      onTap: _finishing ? null : _finishOnboarding,
                    ),
            },
          ),
        ),
      ),
    );
  }
}

/// High-craft Apple-style squircle brand app icon for the Welcome hero:
/// soft radial ambient glow + iOS 27 3-tier liquid glass squircle tile +
/// crisp Fresnel specular rim + immediately visible vector GrassBag emblem.
class _OnboardingHeroAppIcon extends StatelessWidget {
  const _OnboardingHeroAppIcon();

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final isDark = t.isDark;
    final highContrast = MediaQuery.maybeHighContrastOf(context) ?? false;
    final ambientTier = resolveAmbientGlassTier(context);
    final isSolid = ambientTier == GrassBagGlassTier.solid;
    final isLiquid = ambientTier == GrassBagGlassTier.liquid;
    final isFrosted = ambientTier == GrassBagGlassTier.frosted;
    const double iconBox = 96;
    const double cornerRadius = 26;

    final Color tileColor;
    if (isSolid || highContrast) {
      tileColor = isDark
          ? Color.lerp(t.cardSolid, Colors.white, 0.045)!
          : Colors.white;
    } else if (isLiquid) {
      tileColor = isDark
          ? Color.lerp(t.cardSolid, Colors.white, 0.07)!
              .withValues(alpha: 0.72)
          : Colors.white.withValues(alpha: 0.84);
    } else {
      tileColor = isDark
          ? Color.lerp(t.cardSolid, Colors.white, 0.055)!
              .withValues(alpha: 0.88)
          : Colors.white.withValues(alpha: 0.93);
    }

    final innerTile = ClipRSuperellipse(
      borderRadius: BorderRadius.circular(cornerRadius),
      child: DecoratedBox(
        key: const ValueKey('onboarding-hero-tile-surface'),
        decoration: BoxDecoration(color: tileColor),
        child: Stack(
          alignment: Alignment.center,
          children: [
            // Subtle centered top glass specular dome strictly for liquid tier
            if (isLiquid && !highContrast)
              Positioned(
                top: -28,
                left: -18,
                right: -18,
                height: 58,
                child: IgnorePointer(
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      gradient: RadialGradient(
                        center: const Alignment(0.0, -0.75),
                        radius: 0.95,
                        colors: [
                          Colors.white.withValues(alpha: isDark ? 0.11 : 0.62),
                          Colors.white.withValues(alpha: 0.0),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            // Crisp vector GrassBag emblem rendered immediately (never blank at frame 0)
            const GrassBagAnimatedLogo(
              size: 78,
              autoPlay: false,
              ambientFloat: false,
            ),
          ],
        ),
      ),
    );

    return SizedBox(
      width: 148,
      height: 116,
      child: Stack(
        alignment: Alignment.center,
        children: [
          // Whisper-soft centered radial lift behind the squircle
          if (!isSolid && !highContrast)
            Positioned.fill(
              child: IgnorePointer(
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    gradient: RadialGradient(
                      colors: [
                        t.primaryHi.withValues(alpha: isDark ? 0.08 : 0.07),
                        t.primary.withValues(alpha: isDark ? 0.03 : 0.025),
                        t.primary.withValues(alpha: 0.0),
                      ],
                      stops: const [0.0, 0.52, 1.0],
                    ),
                  ),
                ),
              ),
            ),
          // 3-tier squircle shell: zero heavy shadow; 1px semantic rim only in High Contrast
          Container(
            width: iconBox,
            height: iconBox,
            decoration: ShapeDecoration(
              shape: RoundedSuperellipseBorder(
                borderRadius: BorderRadius.circular(cornerRadius),
                side: highContrast
                    ? BorderSide(color: t.sepStrong, width: 1.0)
                    : BorderSide.none,
              ),
            ),
            child: (isSolid || highContrast)
                ? innerTile
                : CustomPaint(
                    key: const ValueKey('onboarding-hero-tile-rim'),
                    foregroundPainter: GrassBagFresnelRimPainter(
                      isDark: isDark,
                      borderRadius: cornerRadius,
                      frosted: isFrosted,
                      paintTopSheen: isLiquid,
                      strokeWidth: isLiquid ? 0.65 : 0.55,
                    ),
                    child: innerTile,
                  ),
          ),
        ],
      ),
    );
  }
}

/// Morphing 3-pill indicator synced continuously with [PageController.page].
class _MorphingStepIndicator extends StatelessWidget {
  const _MorphingStepIndicator({
    required this.pageOffset,
    required this.onTapStep,
  });

  final double pageOffset;
  final ValueChanged<int> onTapStep;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    return SizedBox(
      height: 44,
      child: Stack(
        alignment: Alignment.center,
        children: [
          const Positioned(
            left: 0,
            right: 0,
            child: IgnorePointer(
              child: GrassBagFresnelGlassSurface(
                isPill: true,
                innerWell: true,
                height: 22,
                child: SizedBox.expand(),
              ),
            ),
          ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 9),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: List.generate(3, (i) {
                final dist = (pageOffset - i).abs().clamp(0.0, 1.0);
                final active = 1.0 - dist;
                final width = 7.0 + 21.0 * active;
                final color = Color.lerp(
                  t.sepStrong,
                  t.primary,
                  active,
                )!;
                return Semantics(
                  button: true,
                  selected: dist < 0.5,
                  label: '第 ${i + 1} 步',
                  child: GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onTap: () => onTapStep(i),
                    child: SizedBox(
                      height: 44,
                      child: Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 5),
                        child: Center(
                          child: Container(
                            width: width,
                            height: 6.5,
                            decoration: BoxDecoration(
                              color: color,
                              borderRadius: BorderRadius.circular(4),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                );
              }),
            ),
          ),
        ],
      ),
    );
  }
}

class _ModeChoiceCard extends StatelessWidget {
  const _ModeChoiceCard({
    required this.icon,
    required this.title,
    required this.subtitle,
    required this.selected,
    required this.onTap,
    this.badge,
    this.badgeOk = false,
  });

  final IconData icon;
  final String title;
  final String subtitle;
  final String? badge;
  final bool badgeOk;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final highContrast = MediaQuery.maybeHighContrastOf(context) ?? false;
    final ambientTier = resolveAmbientGlassTier(context);
    final isSolid = ambientTier == GrassBagGlassTier.solid;
    final isLiquid = ambientTier == GrassBagGlassTier.liquid;
    final isFrosted = ambientTier == GrassBagGlassTier.frosted;
    final useSolidSurface = isSolid || highContrast;

    final Color cardFill;
    if (useSolidSurface) {
      cardFill = selected ? t.primarySoft : t.cardSolid;
    } else if (selected) {
      cardFill = t.isDark
          ? Color.lerp(t.primary, Colors.white, isLiquid ? 0.14 : 0.08)!
              .withValues(alpha: isLiquid ? 0.15 : 0.21)
          : Color.lerp(Colors.white, t.primary, isLiquid ? 0.09 : 0.11)!
              .withValues(alpha: isLiquid ? 0.72 : 0.86);
    } else {
      cardFill = t.isDark
          ? (isLiquid
              ? Colors.white.withValues(alpha: 0.055)
              : Color.lerp(t.cardSolid, Colors.white, 0.05)!
                  .withValues(alpha: 0.78))
          : Colors.white.withValues(alpha: isLiquid ? 0.62 : 0.82);
    }

    final card = AnimatedContainer(
      duration: GrassBagMotion.duration(context, const Duration(milliseconds: 200)),
      curve: Curves.easeOutCubic,
      padding: const EdgeInsets.all(13),
      decoration: ShapeDecoration(
        color: cardFill,
        shape: RoundedSuperellipseBorder(
          borderRadius: BorderRadius.circular(20),
          side: highContrast
              ? BorderSide(
                  color: selected ? t.primary : t.sepStrong,
                  width: 1.0,
                )
              : BorderSide.none,
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              GrassBagSquircleIcon(
                icon: icon,
                color: selected ? t.primary : t.text2,
                size: 32,
                iconSize: 16,
                filled: selected,
              ),
              const Spacer(),
              if (badge != null)
                GrassBagFresnelGlassSurface(
                  isPill: true,
                  innerWell: true,
                  tintColor: badgeOk
                      ? t.okSoft
                      : (selected ? t.primarySoft : null),
                  padding: const EdgeInsets.symmetric(horizontal: 7.5, vertical: 2.5),
                  child: Text(
                    badge!,
                    style: TextStyle(
                      fontSize: 10,
                      fontWeight: FontWeight.w600,
                      color: badgeOk ? t.ok : (selected ? t.primary : t.text3),
                    ),
                  ),
                ),
            ],
          ),
          const SizedBox(height: 10),
          Text(
            title,
            style: TextStyle(
              fontSize: 14,
              fontWeight: FontWeight.w600,
              color: t.text,
            ),
          ),
          const SizedBox(height: 2),
          Text(
            subtitle,
            style: TextStyle(fontSize: 11.5, color: t.text3),
          ),
        ],
      ),
    );
    return GrassBagSpringTap(
      onTap: onTap,
      borderRadius: 20,
      enablePointerGlow: isSolid,
      haptic: true,
      child: useSolidSurface
          ? card
          : GrassBagInteractiveHighlight(
              borderRadius: 20,
              accent: selected ? t.primary : t.primaryHi,
              child: CustomPaint(
                foregroundPainter: GrassBagFresnelRimPainter(
                  isDark: t.isDark,
                  borderRadius: 20,
                  accent: selected ? t.primary : null,
                  tinted: selected,
                  frosted: isFrosted,
                  paintTopSheen: isLiquid && selected,
                  strokeWidth: selected
                      ? (isLiquid ? 0.75 : 0.65)
                      : (isLiquid ? 0.55 : 0.5),
                ),
                child: card,
              ),
            ),
    );
  }
}

class _ReadyStatusRow extends StatelessWidget {
  const _ReadyStatusRow({
    required this.done,
    required this.icon,
    required this.title,
    required this.subtitle,
    this.trailing,
  });

  final bool done;
  final IconData icon;
  final String title;
  final String subtitle;
  final Widget? trailing;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final badgeColor = done ? t.ok : t.primary;
    return Row(
      crossAxisAlignment: CrossAxisAlignment.center,
      children: [
        GrassBagSquircleIcon(
          icon: done ? CupertinoIcons.checkmark_alt : icon,
          color: badgeColor,
          size: 36,
          iconSize: 17,
        ),
        const SizedBox(width: 11),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                title,
                style: TextStyle(
                  fontSize: 14,
                  fontWeight: FontWeight.w600,
                  color: t.text,
                ),
              ),
              const SizedBox(height: 2),
              Text(
                subtitle,
                style: TextStyle(fontSize: 11.5, height: 1.38, color: t.text3),
              ),
            ],
          ),
        ),
        if (trailing != null) ...[
          const SizedBox(width: 8),
          trailing!,
        ],
      ],
    );
  }
}

class _StaggeredEntrance extends StatelessWidget {
  const _StaggeredEntrance({
    required this.controller,
    required this.start,
    required this.end,
    required this.child,
  });

  final AnimationController controller;
  final double start;
  final double end;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    if (GrassBagMotion.reduceMotion(context)) return child;
    final interval = Interval(start, end, curve: Curves.easeOutCubic);
    return AnimatedBuilder(
      animation: controller,
      child: child,
      builder: (context, child) {
        final v = interval.transform(controller.value);
        if (v >= 0.999) return child!;
        return FadeTransition(
          opacity: AlwaysStoppedAnimation<double>(v),
          child: Transform.translate(
            offset: Offset(0, (1.0 - v) * 18.0),
            child: child,
          ),
        );
      },
    );
  }
}

/// Pure-Canvas ambient Liquid Glass mesh that drifts smoothly with PageView scroll + slow breath.
/// Repaints directly via `super(repaint: ...)` with zero 120Hz widget rebuilds or throttle stutter!
class _OnboardingAmbientPainter extends CustomPainter {
  _OnboardingAmbientPainter({
    required this.pageOffset,
    required this.ambient,
    required this.isDark,
    required this.primary,
    required this.primaryHi,
    required this.bg,
  }) : super(repaint: Listenable.merge([ambient, pageOffset]));

  final ValueListenable<double> pageOffset;
  final Animation<double> ambient;
  final bool isDark;
  final Color primary;
  final Color primaryHi;
  final Color bg;

  @override
  void paint(Canvas canvas, Size size) {
    final rect = Offset.zero & size;
    final p = (pageOffset.value / 2.0).clamp(0.0, 1.0);
    final ambientPhase = ambient.value * math.pi * 2.0;
    final driftX = math.sin(ambientPhase) * 18.0;
    final driftY = math.cos(ambientPhase * 0.8) * 14.0;

    // Pure neutral base + soft centered radial dome (zero 45° diagonal wash)
    canvas.drawRect(rect, Paint()..color = bg);
    final baseBloom = RadialGradient(
      center: Alignment((p - 0.5) * 0.16, -0.38),
      radius: 1.05,
      colors: [
        Color.lerp(bg, primary, isDark ? 0.045 : 0.055)!,
        bg,
      ],
    );
    canvas.drawRect(rect, Paint()..shader = baseBloom.createShader(rect));

    // Orb 1: Soft upper primary halo drifting gently across steps
    _drawOrb(
      canvas,
      Offset(
        size.width * (0.36 + p * 0.28) + driftX,
        size.height * (0.14 + math.sin(p * math.pi) * 0.08) + driftY,
      ),
      size.shortestSide * 0.72,
      primary.withValues(alpha: isDark ? 0.12 : 0.11),
    );

    // Orb 2: Restrained lower counter halo for balanced vertical depth
    _drawOrb(
      canvas,
      Offset(
        size.width * (0.64 - p * 0.28) - driftX * 0.8,
        size.height * (0.82 - p * 0.10) - driftY,
      ),
      size.shortestSide * 0.64,
      primaryHi.withValues(alpha: isDark ? 0.08 : 0.085),
    );

    // Orb 3: Neutral frost bloom for airy clarity (never muddies dark mode)
    _drawOrb(
      canvas,
      Offset(
        size.width * (0.50 + math.sin(p * math.pi) * 0.14),
        size.height * 0.46 + driftY * 0.5,
      ),
      size.shortestSide * 0.56,
      Colors.white.withValues(alpha: isDark ? 0.025 : 0.16),
    );
  }

  void _drawOrb(Canvas canvas, Offset center, double radius, Color color) {
    final shader = RadialGradient(
      colors: [color, color.withValues(alpha: 0.0)],
      stops: const [0.0, 1.0],
    ).createShader(Rect.fromCircle(center: center, radius: radius));
    canvas.drawCircle(center, radius, Paint()..shader = shader);
  }

  @override
  bool shouldRepaint(covariant _OnboardingAmbientPainter oldDelegate) =>
      oldDelegate.pageOffset != pageOffset ||
      oldDelegate.ambient != ambient ||
      oldDelegate.isDark != isDark ||
      oldDelegate.primary != primary ||
      oldDelegate.primaryHi != primaryHi ||
      oldDelegate.bg != bg;
}

class _OnboardingPermissionTile extends StatelessWidget {
  const _OnboardingPermissionTile({
    required this.done,
    this.warn = false,
    required this.icon,
    required this.title,
    required this.subtitle,
    required this.actionLabel,
    this.secondaryLabel,
    this.onSecondaryTap,
    required this.onTap,
  });

  final bool done;
  final bool warn;
  final IconData icon;
  final String title;
  final String subtitle;
  final String actionLabel;
  final String? secondaryLabel;
  final VoidCallback? onSecondaryTap;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final accent = done ? t.ok : (warn ? t.err : t.primary);
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10.5),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          GrassBagSpringTap(
            onTap: onTap,
            pressedScale: 0.98,
            haptic: true,
            child: Row(
              children: [
                GrassBagSquircleIcon(
                  icon: done ? CupertinoIcons.checkmark_alt : icon,
                  color: accent,
                  size: 32,
                  iconSize: 15,
                  filled: done,
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        title,
                        style: TextStyle(
                          fontSize: 13,
                          fontWeight: FontWeight.w600,
                          color: t.text,
                        ),
                      ),
                      const SizedBox(height: 1.5),
                      Text(
                        subtitle,
                        style: TextStyle(
                          fontSize: 11,
                          height: 1.32,
                          color: t.text3,
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 8),
                GrassBagFresnelGlassSurface(
                  isPill: true,
                  innerWell: true,
                  interactive: !done,
                  tintColor: done ? t.okSoft : (warn ? t.errSoft : t.primarySoft),
                  padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                  child: Text(
                    actionLabel,
                    style: TextStyle(
                      fontSize: 11.5,
                      fontWeight: FontWeight.w600,
                      color: accent,
                    ),
                  ),
                ),
              ],
            ),
          ),
          if (secondaryLabel != null && onSecondaryTap != null) ...[
            const SizedBox(height: 8),
            Align(
              alignment: Alignment.centerRight,
              child: GrassBagSpringTap(
                onTap: onSecondaryTap!,
                enablePointerGlow: false,
                haptic: true,
                child: GrassBagFresnelGlassSurface(
                  isPill: true,
                  innerWell: true,
                  interactive: true,
                  padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4.5),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(CupertinoIcons.info_circle, size: 12, color: t.text2),
                      const SizedBox(width: 4),
                      Text(
                        '打开$secondaryLabel以解除受限设置',
                        style: TextStyle(
                          fontSize: 11,
                          fontWeight: FontWeight.w500,
                          color: t.text2,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }
}
