import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui show ImageFilter, TileMode;

import 'package:flutter/cupertino.dart';
import 'package:flutter/foundation.dart'
    show ValueListenable, defaultTargetPlatform, kIsWeb, visibleForTesting;
import 'package:flutter/gestures.dart'
    show
        GestureDisposition,
        HorizontalDragGestureRecognizer,
        LongPressGestureRecognizer,
        PointerScrollEvent;
import 'package:flutter/material.dart';
import 'package:flutter/physics.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:gbridge_client/gbridge_client.dart'
    show ActionCardStep, NormalizedTurn, NoticeStep, ReasoningStep, ToolStep;
import 'package:liquid_glass_widgets/liquid_glass_widgets.dart';

import '../../services/native_bridge.dart';
import '../../state/app_state.dart';
import '../../theme/grassbag_glass.dart';
import '../../theme/grassbag_ios27_primitives.dart';
import '../../theme/grassbag_theme.dart';
import '../../ui_adapter/ui_adapter.dart';
import '../chat/chat_empty_state.dart';
import '../chat/chat_message_viewport.dart';
import '../chat/composer_bar.dart';
import '../chat/thinking_process_timeline.dart'
    show ThinkingViewportAction, ThinkingViewportNotification;
import '../chat/turn_process_widget.dart';
import '../chat/turn_outline_surface.dart';
import '../command/command_palette_shortcut.dart';
import '../common/android_runtime_action.dart';
import '../common/grassbag_page_transitions.dart';
import '../common/grassbag_sheets.dart';
import '../common/pending_inbox_sheet.dart';
import '../detail/session_detail_page.dart';
import '../drawer/sessions_drawer.dart';
import '../features/all_features_page.dart';
import '../features/jobs_page.dart';
import '../features/mini_app_home_entry.dart';
import '../features/mini_app_review.dart';
import '../features/mini_app_studio_ide.dart';
import '../features/plugins_center_page.dart';
import '../features/schedules_page.dart';
import '../features/sdui_extensions_page.dart';
import '../features/subagents_page.dart';
import '../settings/app_update_sheet.dart';
import '../settings/settings_page.dart';
import '../web/remote_web_login_page.dart';
import '../terminal/terminal_page.dart';
import '../web/official_web_page.dart';

/// Adaptive Phone & Tablet main shell strictly honoring every locked GrassBag UX rule:
/// - Genuine iOS 26 Liquid Glass floating chrome via `GlassPage`, `GlassBackdropGroup`,
///   `GlassButton`, `GlassScrollEdgeEffect`, and `GlassPageRoute`
/// - Silky smart auto-scroll on send & streaming + floating Liquid Glass scroll-to-bottom droplet
/// - Frame-accurate IME keyboard coordination (`resizeToAvoidBottomInset: false` + live `viewInsets`)
/// - Spring-physics interactive phone slide-over drawer with parallax depth + edge swipe
/// - Tablet (>= 840dp && height >= 480dp):
///   * Left sidebar open by default with smooth slide-width transition & its own collapse button
///   * Center floating title pill HIDDEN while left sidebar is open (restored smoothly when collapsed)
///   * Right workbench HIDDEN by default, toggled via top-right button (zero duplicate buttons)
class GrassBagShell extends ConsumerStatefulWidget {
  const GrassBagShell({
    super.key,
    this.isSplashCovered = false,
  });

  /// Injectable clock for deterministic widget testing of long-reply completion haptics.
  @visibleForTesting
  static DateTime Function() debugStreamClock = DateTime.now;

  final bool isSplashCovered;

  @override
  ConsumerState<GrassBagShell> createState() => _GrassBagShellState();
}

class _GrassBagShellState extends ConsumerState<GrassBagShell>
    with TickerProviderStateMixin, WidgetsBindingObserver {
  static const double _phoneDrawerWidth = 304.0;
  static const double _phoneDrawerFocusThreshold = 0.06;
  static const Duration _longReplyHapticThreshold = Duration(seconds: 2);
  DateTime? _streamStartedAt;
  String? _streamStartedSessionKey;

  final _composerCtrl = GrassBagComposerTextController();
  final _composerFocus = FocusNode();
  final _scrollCtrl = _ImeLockStepScrollController();
  final _chatStageKey = GlobalKey(debugLabel: 'grassbag-chat-stage');
  final _titlePillKey = GlobalKey(debugLabel: 'grassbag-title-pill');
  final _plusOpenNotifier = ValueNotifier<bool>(false);
  final _suggestionsOpenNotifier = ValueNotifier<bool>(false);
  final _editingContextNotifier = ValueNotifier<EditingMessageContext?>(null);
  final _drawerBackHandler = ValueNotifier<bool Function()?>(null);
  final _showScrollToBottomNotifier = ValueNotifier<bool>(false);
  final _hasNewBelowNotifier = ValueNotifier<bool>(false);
  final _prependedOlderCountNotifier = ValueNotifier<int>(0);
  final _olderHistoryNeedsRetry = ValueNotifier<bool>(false);
  bool _olderHistoryQueued = false;
  bool _olderHistoryArmed = true;
  ChatSessionScope? _olderHistoryRequestScope;
  final _composerHeightNotifier = ValueNotifier<double>(108.0);
  static const Duration _inChatSearchDebounceDelay = Duration(milliseconds: 120);
  static const Duration _inChatSearchStreamThrottleDelay = Duration(milliseconds: 250);

  final _inChatSearchCtrl = TextEditingController();
  final _inChatSearchFocus = FocusNode();
  final _shellShortcutFocus = FocusNode(debugLabel: 'grassbag-shell-shortcuts');
  final _inChatSearchMatchesNotifier = ValueNotifier<List<InChatSearchHit>>(const []);
  final _inChatSearchCache = GrassBagInChatSearchCache();
  bool _inChatSearchOpen = false;
  String _inChatSearchQuery = '';
  int _inChatSearchCursor = 0;
  int _activeOccurrenceInTurn = 0;
  final Map<String, GlobalKey> _turnItemKeys = <String, GlobalKey>{};
  String? _highlightedTurnId;
  Timer? _highlightClearTimer;
  Timer? _inChatSearchDebounceTimer;
  Timer? _inChatSearchThrottleTimer;
  DateTime? _lastInChatSearchScanAt;
  bool _jobsRouteOpen = false;
  DateTime? _lastBackPressedAt;
  bool _androidComposerHadSoftKeyboard = false;

  late final AnimationController _drawerCtrl;
  final ValueNotifier<bool> _phoneDrawerMountedNotifier = ValueNotifier<bool>(false);
  bool _phoneDrawerTargetsOpen = false;
  Timer? _phoneDrawerPrewarmTimer;
  ({ChatSessionScope scope, bool waitedForDrawer})? _pendingComposerFocus;
  bool _composerFocusFrameQueued = false;
  final ValueNotifier<double> _topBannerStackHeight = ValueNotifier<double>(0.0);
  final ValueNotifier<double> _topScrollEdgeProgress = ValueNotifier<double>(0.0);
  final ValueNotifier<double> _bottomScrollEdgeProgress = ValueNotifier<double>(0.0);
  final ValueNotifier<bool> _drawerOpenForBackNotifier = ValueNotifier<bool>(false);
  late final Listenable _backScopeListenable;
  Timer? _streamSettleTimer;
  Timer? _smoothExpandChaseTimer;
  Timer? _historicalDisclosureTimer;
  Timer? _historicalEnsureVisibleTimer;
  Timer? _collapseSettleTimer;
  bool _streamStickWindowActive = false;
  int _activeTypingCount = 0;
  Ticker? _streamChaseTicker;
  Duration? _lastChaseElapsed;

  bool _userScrolledAway = false;
  bool _userDraggingList = false;
  bool _selectionAutoScrolling = false;
  String _chatSelectedPlainText = '';
  final ValueNotifier<bool> _hasActiveChatSelectionNotifier = ValueNotifier<bool>(false);
  final ValueNotifier<int> _visibleTurnIndexNotifier = ValueNotifier<int>(-1);
  int _lastVisibleTurnMeasureMs = 0;
  bool _isProgrammaticScroll = false;
  bool _drawerEdgeDragDismissed = false;
  int _programmaticScrollGen = 0;
  double _lastMaxScrollExtent = 0.0;
  double _lastListTopPad = 0.0;
  double _upwardScrollAccum = 0.0;
  String? _lastAnchoredSessionKey;
  final Set<String> _animatedTurnIds = <String>{};

  void _syncDrawerBackState() {
    final open = _phoneDrawerTargetsOpen || _drawerCtrl.value > 0.05;
    if (_drawerOpenForBackNotifier.value != open) {
      _drawerOpenForBackNotifier.value = open;
    }
    _queueComposerFocusFrame();
  }

  void _requestComposerFocus() {
    _pendingComposerFocus = (
      scope: ref.read(appProvider).chatScope,
      waitedForDrawer: _drawerCtrl.value > _phoneDrawerFocusThreshold,
    );
    _queueComposerFocusFrame();
  }

  void _queueComposerFocusFrame() {
    if (_pendingComposerFocus == null || _composerFocusFrameQueued ||
        _drawerCtrl.value > _phoneDrawerFocusThreshold) {
      return;
    }
    _composerFocusFrameQueued = true;
    final binding = WidgetsBinding.instance;
    binding.addPostFrameCallback((_) {
      _composerFocusFrameQueued = false;
      if (!mounted || _drawerCtrl.value > _phoneDrawerFocusThreshold) return;
      final request = _pendingComposerFocus;
      _pendingComposerFocus = null;
      if (request == null || request.scope != ref.read(appProvider).chatScope ||
          (request.waitedForDrawer && ModalRoute.isCurrentOf(context) != true)) {
        return;
      }
      // At the spring tick that crosses the threshold, the chat FocusScope
      // still blocks focus. Ask only after that frame has rebuilt the scope.
      _composerFocus.requestFocus();
    });
    binding.ensureVisualUpdate();
  }

  void _beginPhoneDrawerDrag() {
    // A new gesture takes over; the earlier dismissal must not bring up the IME.
    _pendingComposerFocus = null;
    _drawerCtrl.stop();
  }

  late final GrassBagController _reviewController;
  bool _canEditChatProject() => mounted && !widget.isSplashCovered && !_reviewingMiniApp &&
      _drawerCtrl.value <= 0.05 && ModalRoute.of(context)?.isCurrent == true &&
      WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed;

  bool _openChatProject(GbMiniAppPackage package) {
    if (!_canEditChatProject() || !identical(_reviewController.chatProject, package)) return false;
    _openImportedMiniApp(package, fromChat: true);
    return true;
  }

  // Use the same project row for restricted builds, never a surprise route
  // while the answer is streaming. A tap opens the existing source review.
  final _chatReview = ValueNotifier<_PendingProjectReview?>(null);

  Future<bool> _reviewChatChange(MiniAppBuildReview proposal) async {
    if (!_canEditChatProject()) return false;
    return _reviewDeviceAction(() async {
      final ticket = Completer<bool>();
      void finish(bool result) {
        if (!ticket.isCompleted) ticket.complete(result);
      }
      final sub = ref.listenManual(appProvider.select((s) => (
        s.activeHostId, s.activeSessionId, s.isTemporaryChat, s.connectionPhase,
        s.activePermissionId, s.isStreaming, s.turns.lastOrNull?.turnId,
      )), (_, next) => finish(false));
      final timeout = Timer(const Duration(seconds: 116), () => finish(false));
      var inspecting = false;
      try {
        _chatReview.value = (
          package: proposal.candidate,
          decline: () => finish(false),
          inspect: () async {
            if (!mounted || inspecting || ticket.isCompleted || ModalRoute.of(context)?.isCurrent != true) return;
            inspecting = true;
            try {
              finish(await reviewMiniAppBuild(context, ref, proposal, chatDeadline: ticket.future));
            } finally {
              finish(false);
            }
          },
        );
        return await ticket.future;
      } finally {
        timeout.cancel();
        sub.close();
        if (mounted) _chatReview.value = null;
      }
    });
  }

  Future<bool> _confirmProject(MiniAppBuildReview proposal) =>
      _reviewDeviceAction(() => reviewMiniAppBuild(context, ref, proposal));

  Future<bool> _confirmSkill(GbMiniAppSkillSpec skill, Map<String, dynamic> args) =>
      _reviewDeviceAction(() => reviewMiniAppSkillCall(context, ref, skill, args));

  Future<bool> _reviewDeviceAction(Future<bool> Function() present) async {
    if (!mounted || widget.isSplashCovered || _reviewingMiniApp) return false;
    _reviewingMiniApp = true;
    try {
      return await present();
    } finally {
      _reviewingMiniApp = false;
      if (mounted) unawaited(_reviewPendingMiniApps());
    }
  }

  @override
  void initState() {
    super.initState();
    _reviewController = ref.read(appProvider.notifier);
    _reviewController.onMiniAppHomeWake = _onHomeWake;
    _reviewController.canEditChatProject = _canEditChatProject;
    _reviewController.openChatProject = _openChatProject;
    _reviewController.reviewChatMiniAppBuild = _reviewChatChange;
    _reviewController.reviewMiniAppBuild = _confirmProject;
    _reviewController.reviewMiniAppSkill = _confirmSkill;
    WidgetsBinding.instance.addObserver(this);
    _drawerCtrl = AnimationController(
      vsync: this,
      value: 0.0,
      lowerBound: 0.0,
      upperBound: 1.06,
    );
    _drawerCtrl.addListener(_syncDrawerBackState);
    _scrollCtrl.onLargeStreamGrowth = _handleLargeStreamGrowth;
    _backScopeListenable = Listenable.merge([
      _drawerOpenForBackNotifier,
      _plusOpenNotifier,
      _suggestionsOpenNotifier,
      _editingContextNotifier,
      _composerFocus,
      FocusManager.instance,
    ]);
    _composerFocus.addListener(_onComposerFocusChanged);
    final initialDraft = ref.read(appProvider.notifier).getComposerDraftForActiveHost();
    if (initialDraft.isNotEmpty) {
      _composerCtrl.setTextHydratingTokens(initialDraft);
    }
    final initialStreamSnap = ref.read(appProvider);
    if (initialStreamSnap.isStreaming) {
      _streamStartedAt = GrassBagShell.debugStreamClock();
      _streamStartedSessionKey =
          '${initialStreamSnap.activeHostId}::${initialStreamSnap.activeSessionId}';
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final initialSnap = ref.read(appProvider);
      if (initialSnap.activeSessionId != null && initialSnap.turns.isNotEmpty) {
        _lastAnchoredSessionKey =
            '${initialSnap.activeHostId}::${initialSnap.activeSessionId}';
        final initialCtrl = ref.read(appProvider.notifier);
        final branchIdx = initialCtrl.consumePendingBranchAnchorTurnIndex();
        if (branchIdx != null) {
          initialCtrl.consumePendingSearchHighlightQuery();
          final clamped = branchIdx.clamp(0, initialSnap.turns.length - 1);
          _jumpToTurnById(initialSnap.turns[clamped].turnId, highlight: false);
        } else {
          final pendingSearch = initialCtrl.consumePendingSearchHighlightQuery();
          if (pendingSearch != null) {
            _openInChatSearchWithQuery(pendingSearch);
          } else {
            final savedAnchor = initialCtrl.savedScrollAnchorFor(
              initialSnap.activeHostId,
              initialSnap.activeSessionId!,
            );
            if (savedAnchor != null) {
              _userScrolledAway = true;
              _scrollCtrl.allowImeAnchor = false;
              _disarmStreamBottomPin();
              _restoreSavedScrollAnchor(savedAnchor);
            } else {
              _performScrollToBottom(animated: false);
            }
          }
        }
      }
      if (!widget.isSplashCovered) {
        ref.read(appProvider.notifier).markLaunchSplashCompleted();
        _schedulePhoneDrawerPrewarm();
        _drainPostSplashPendingEntries();
      }
    });
  }

  void _drainPostSplashPendingEntries() {
    if (!mounted || widget.isSplashCovered) return;
    final pendingUri = ref.read(appProvider.notifier).consumePendingPairDeepLink();
    if (pendingUri != null && pendingUri.isNotEmpty) {
      _dismissKeyboardAndPopovers();
      showPairComputerSheet(
        context,
        initialInput: pendingUri,
        confirmBeforeConnect: true,
        onOpenHostSettings: () => _openSettings(initialSection: SettingsSection.hosts),
      );
    }
    unawaited(_reviewPendingMiniApps());
    _onHomeWake();
    final pendingApp = ref.read(appProvider.notifier).consumePendingLaunchMiniAppWithMode();
    if (pendingApp != null) _openQueuedMiniApp(pendingApp);
  }

  late final _homeEntry = MiniAppHomeEntry(
    splashCovered: () => widget.isSplashCovered,
    reviewing: () => _reviewingMiniApp,
    beforeOpen: _dismissKeyboardAndPopovers,
  );

  void _onHomeWake() {
    if (mounted) unawaited(_homeEntry.consume(context, ref));
  }

  bool _reviewingMiniApp = false;
  Future<void> _reviewPendingMiniApps() async {
    if (!mounted || widget.isSplashCovered || _reviewingMiniApp) return;
    _reviewingMiniApp = true;
    try {
      while (mounted && !widget.isSplashCovered) {
        final item = ref.read(appProvider.notifier).takeIncomingMiniApp();
        if (item == null) break;
        await reviewIncomingMiniApp(context, ref, incoming: item);
      }
    } finally {
      _reviewingMiniApp = false;
    }
  }

  void _openQueuedMiniApp(MiniAppLaunchTicket ticket) {
    final launch = ticket.chatLaunch;
    if (!mounted) {
      launch?.finish(MiniAppLaunchDecision.unavailable);
      return;
    }
    if (launch == null) {
      _openImportedMiniApp(ticket.package, openInStudioIde: ticket.openInStudioIde);
      return;
    }
    if (!launch.pending) return;
    final state = ref.read(appProvider);
    if (launch.scope != state.chatScope ||
        launch.stillCurrent?.call() == false) {
      launch.finish(MiniAppLaunchDecision.chatChanged);
      return;
    }
    if (!_canEditChatProject()) {
      launch.finish(MiniAppLaunchDecision.unavailable);
      return;
    }
    if (!identical(GbMiniAppRegistry.instance.findById(ticket.package.id), ticket.package)) {
      _reviewController.showToast('小程序已更新或删除，请从工坊重新打开', tone: ToastTone.warn);
      launch.finish(MiniAppLaunchDecision.revisionChanged);
      return;
    }
    _openImportedMiniApp(ticket.package, openInStudioIde: ticket.openInStudioIde, fromChat: true);
    launch.finish(MiniAppLaunchDecision.requested);
  }

  void _openImportedMiniApp(GbMiniAppPackage pkg, {bool openInStudioIde = false, bool fromChat = false}) {
    if (!mounted) return;
    _dismissKeyboardAndPopovers();
    if (openInStudioIde) {
      Navigator.of(context).push(
        GrassBagAdaptivePageRoute<void>(
          builder: (_) => MiniAppStudioIdePage(
            initialPackage: pkg,
            onOpenHostSettings: () => _openSettings(initialSection: SettingsSection.hosts),
          ),
        ),
      );
      return;
    }
    Navigator.of(context).push(
      GrassBagAdaptivePageRoute<void>(
        builder: (_) => GbMiniAppHostRunner(
          package: pkg,
          fromChat: fromChat,
          onOpenHostSettings: () => _openSettings(initialSection: SettingsSection.hosts),
          onEditSchema: () => _openImportedMiniApp(pkg, openInStudioIde: true),
          onAiTune: (ctxPrompt) async {
            if (!mounted) return;
            final hasError = ctxPrompt.contains('出现以下问题');
            final prompt = GbMiniAppAiSkill.buildMainChatPrompt(
              userInstruction: hasError ? ctxPrompt : '',
              package: pkg,
              preferScripting: pkg.isScripting,
            );
            final accepted = await ref.read(appProvider.notifier).handOffMiniAppToMainChat(
                  prompt: prompt,
                  package: pkg,
                  autoSend: false,
                );
            if (mounted && accepted) Navigator.of(context).popUntil((r) => r.isFirst);
          },
        ),
      ),
    );
  }

  void _schedulePhoneDrawerPrewarm() {
    if (_phoneDrawerMountedNotifier.value || _phoneDrawerPrewarmTimer != null) return;
    // Defer offstage sidebar pre-warm until AFTER splash exit + initial frames settle,
    // and flip only the drawer ValueNotifier so `_GrassBagShellState` never rebuilds the whole shell!
    _phoneDrawerPrewarmTimer = Timer(const Duration(milliseconds: 650), () {
      _phoneDrawerPrewarmTimer = null;
      if (mounted && !_phoneDrawerMountedNotifier.value && !widget.isSplashCovered) {
        _phoneDrawerMountedNotifier.value = true;
      }
    });
  }

  @override
  void didUpdateWidget(covariant GrassBagShell oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.isSplashCovered && !widget.isSplashCovered) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        _drainPostSplashPendingEntries();
      });
      _schedulePhoneDrawerPrewarm();
    }
  }

  bool get _hasSoftKeyboardInset =>
      (View.maybeOf(context)?.viewInsets.bottom ?? 0) > 0;

  void _rememberAndroidComposerIme() {
    if (!_androidComposerHadSoftKeyboard &&
        !kIsWeb &&
        defaultTargetPlatform == TargetPlatform.android &&
        _composerFocus.hasFocus &&
        _hasSoftKeyboardInset) {
      _androidComposerHadSoftKeyboard = true;
    }
  }

  @override
  void didChangeMetrics() => _rememberAndroidComposerIme();

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.detached) {
      _androidComposerHadSoftKeyboard = false;
    }
    if (state == AppLifecycleState.inactive ||
        state == AppLifecycleState.paused ||
        state == AppLifecycleState.hidden) {
      // Flush composer text immediately before persisting host contexts so rapid backgrounding
      // within the 400ms typing debounce window NEVER loses an unsent draft (and when editing an
      // earlier turn, preserve the user's stashed draft instead of overwriting it with turn text!).
      final draftToFlush =
          _editingContextNotifier.value?.stashedDraft ?? _composerCtrl.serializedText;
      ref.read(appProvider.notifier).setComposerDraftForActiveHost(draftToFlush);
      if (state == AppLifecycleState.inactive) {
        // Reinforce Android FGS + CPU/Wi-Fi keepalive while Activity is STILL foreground-eligible!
        ref.read(appProvider.notifier).handleAppInactivating();
      } else {
        ref.read(appProvider.notifier).handleAppPaused();
      }
    } else if (state == AppLifecycleState.resumed) {
      ref.read(appProvider.notifier).handleAppResumed();
      _onHomeWake();
    } else if (state == AppLifecycleState.detached) {
      ref.read(appProvider.notifier).handleAppDetached();
    }
  }

  @override
  void dispose() {
    if (_reviewController.onMiniAppHomeWake == _onHomeWake) {
      _reviewController.onMiniAppHomeWake = null;
    }
    if (_reviewController.canEditChatProject == _canEditChatProject) {
      _reviewController.canEditChatProject = null;
    }
    if (_reviewController.openChatProject == _openChatProject) {
      _reviewController.openChatProject = null;
    }
    _chatReview.value?.decline();
    _chatReview.dispose();
    if (_reviewController.reviewChatMiniAppBuild == _reviewChatChange) {
      _reviewController.reviewChatMiniAppBuild = null;
    }
    if (_reviewController.reviewMiniAppBuild == _confirmProject) {
      _reviewController.reviewMiniAppBuild = null;
    }
    if (_reviewController.reviewMiniAppSkill == _confirmSkill) {
      _reviewController.reviewMiniAppSkill = null;
    }
    WidgetsBinding.instance.removeObserver(this);
    _phoneDrawerPrewarmTimer?.cancel();
    _highlightClearTimer?.cancel();
    _highlightClearTimer = null;
    _inChatSearchDebounceTimer?.cancel();
    _inChatSearchDebounceTimer = null;
    _inChatSearchThrottleTimer?.cancel();
    _inChatSearchThrottleTimer = null;
    _inChatSearchCache.reset();
    _inChatSearchMatchesNotifier.dispose();
    _inChatSearchCtrl.dispose();
    _inChatSearchFocus.dispose();
    _shellShortcutFocus.dispose();
    _streamSettleTimer?.cancel();
    _clearThinkingViewportTimers();
    _streamChaseTicker?.dispose();
    _streamChaseTicker = null;
    _scrollCtrl.onLargeStreamGrowth = null;
    _composerFocus.removeListener(_onComposerFocusChanged);
    _drawerCtrl.removeListener(_syncDrawerBackState);
    _composerFocus.dispose();
    _composerCtrl.dispose();
    _scrollCtrl.dispose();
    _plusOpenNotifier.dispose();
    _suggestionsOpenNotifier.dispose();
    _editingContextNotifier.dispose();
    _drawerBackHandler.dispose();
    _showScrollToBottomNotifier.dispose();
    _hasNewBelowNotifier.dispose();
    _prependedOlderCountNotifier.dispose();
    _olderHistoryNeedsRetry.dispose();
    _composerHeightNotifier.dispose();
    _topBannerStackHeight.dispose();
    _topScrollEdgeProgress.dispose();
    _bottomScrollEdgeProgress.dispose();
    _drawerOpenForBackNotifier.dispose();
    _hasActiveChatSelectionNotifier.dispose();
    _visibleTurnIndexNotifier.dispose();
    _phoneDrawerMountedNotifier.dispose();
    _drawerCtrl.dispose();
    super.dispose();
  }

  /// Synchronizes bottom pinning on [_scrollCtrl].
  /// Stays active while streaming, while `_AssistantBody` is still finishing its typewriter
  /// catch-up, or during the brief post-completion settle (covering `_ReplyActionStripReveal`),
  /// and ALWAYS yields instantaneously to user drags/flings/selection auto-scroll.
  void _syncStickToBottomLock() {
    final active = !_userScrolledAway &&
        !_userDraggingList &&
        !_selectionAutoScrolling &&
        (_streamStickWindowActive ||
            _activeTypingCount > 0 ||
            (mounted && ref.read(appProvider).isStreaming));
    _scrollCtrl.stickToBottom = active;
    _scrollCtrl.allowImeAnchor = !_userScrolledAway && !_userDraggingList && !_selectionAutoScrolling;
    if (!active) {
      _stopStreamChase();
    }
  }

  void _handleTypingActiveChanged(bool active) {
    final prev = _activeTypingCount;
    if (active) {
      _activeTypingCount = prev + 1;
      if (mounted && !_userScrolledAway) {
        _syncStickToBottomLock();
        _ensureStreamChaseRunning();
      }
    } else {
      _activeTypingCount = math.max(0, prev - 1);
      if (mounted) {
        if (prev > 0 && _activeTypingCount == 0 && !_userScrolledAway) {
          // Keep auto-follow armed across the 220ms `_ReplyActionStripReveal` so the final lines
          // and action bar never get clipped behind the composer dock!
          _armStreamBottomPin(settleWindowMs: 360);
          _ensureStreamChaseRunning();
        } else {
          _syncStickToBottomLock();
        }
      }
    }
  }

  /// Arms bottom pinning while live tokens stream or during a brief post-send / post-typewriter settle.
  void _armStreamBottomPin({int settleWindowMs = 360, int extensionsLeft = 6}) {
    if (_userScrolledAway) return;
    _streamStickWindowActive = true;
    _streamSettleTimer?.cancel();
    _streamSettleTimer = Timer(Duration(milliseconds: settleWindowMs), () {
      if (!mounted) {
        _streamStickWindowActive = false;
        return;
      }
      // Never cut off an active post-reply catch-up chase mid-flight (e.g. final paragraph,
      // code block, or 220ms `_ReplyActionStripReveal` still landing) — finish settling cleanly
      // to `maxScrollExtent` so the bottom of the reply is never stranded with a residual gap!
      if (!_userScrolledAway &&
          !_userDraggingList &&
          !_selectionAutoScrolling &&
          !_isProgrammaticScroll &&
          !_scrollCtrl.isUserDrivenScroll &&
          _scrollCtrl.hasClients &&
          _scrollCtrl.positions.length == 1) {
        final pos = _scrollCtrl.position;
        final gap = pos.maxScrollExtent - pos.pixels;
        if (gap > 1.0) {
          if (extensionsLeft > 0) {
            _ensureStreamChaseRunning();
            _armStreamBottomPin(
              settleWindowMs: 180,
              extensionsLeft: extensionsLeft - 1,
            );
            return;
          }
          _scrollCtrl.chaseTo(pos.maxScrollExtent);
        }
      }
      _streamStickWindowActive = false;
      _syncStickToBottomLock();
    });
    _syncStickToBottomLock();
  }

  void _clearThinkingViewportTimers() {
    _smoothExpandChaseTimer?.cancel();
    _smoothExpandChaseTimer = null;
    _historicalDisclosureTimer?.cancel();
    _historicalDisclosureTimer = null;
    _historicalEnsureVisibleTimer?.cancel();
    _historicalEnsureVisibleTimer = null;
    _collapseSettleTimer?.cancel();
    _collapseSettleTimer = null;
    _scrollCtrl.preferSmoothChase = false;
    _scrollCtrl.suppressIdleBottomSnap = false;
  }

  void _armSmoothExpandChase({int durationMs = 360}) {
    _scrollCtrl.preferSmoothChase = true;
    _smoothExpandChaseTimer?.cancel();
    _smoothExpandChaseTimer = Timer(Duration(milliseconds: durationMs), () {
      _smoothExpandChaseTimer = null;
      _scrollCtrl.preferSmoothChase = false;
    });
  }

  void _armHistoricalDisclosureGuard({int durationMs = 420}) {
    _scrollCtrl.suppressIdleBottomSnap = true;
    _historicalDisclosureTimer?.cancel();
    _historicalDisclosureTimer = Timer(Duration(milliseconds: durationMs), () {
      _historicalDisclosureTimer = null;
      _scrollCtrl.suppressIdleBottomSnap = false;
    });
  }

  void _disarmStreamBottomPin() {
    _streamSettleTimer?.cancel();
    _streamSettleTimer = null;
    _smoothExpandChaseTimer?.cancel();
    _smoothExpandChaseTimer = null;
    _scrollCtrl.preferSmoothChase = false;
    _streamStickWindowActive = false;
    _scrollCtrl.stickToBottom = false;
    _stopStreamChase();
  }

  void _stopStreamChase() {
    if (_streamChaseTicker != null && _streamChaseTicker!.isActive) {
      _streamChaseTicker!.stop();
    }
    _lastChaseElapsed = null;
  }

  void _ensureStreamChaseRunning() {
    if (!mounted ||
        _userScrolledAway ||
        _userDraggingList ||
        _selectionAutoScrolling ||
        _isProgrammaticScroll ||
        !_scrollCtrl.stickToBottom ||
        _scrollCtrl.isUserDrivenScroll ||
        !_scrollCtrl.hasClients ||
        _scrollCtrl.positions.length != 1) {
      return;
    }
    final pos = _scrollCtrl.position;
    final gap = pos.maxScrollExtent - pos.pixels;
    if (gap <= 0.6) return;
    if (GrassBagMotion.reduceMotion(context) ||
        GrassBagGlassConfig.thermalReliefLevel >= 2) {
      _scrollCtrl.chaseTo(pos.maxScrollExtent);
      return;
    }
    _streamChaseTicker ??= createTicker(_onStreamChaseTick);
    if (!_streamChaseTicker!.isActive) {
      _lastChaseElapsed = null;
      _streamChaseTicker!.start();
    }
  }

  void _onStreamChaseTick(Duration elapsed) {
    if (!mounted ||
        _userScrolledAway ||
        _userDraggingList ||
        _selectionAutoScrolling ||
        _isProgrammaticScroll ||
        !_scrollCtrl.stickToBottom ||
        _scrollCtrl.isUserDrivenScroll ||
        !_scrollCtrl.hasClients ||
        _scrollCtrl.positions.length != 1) {
      _stopStreamChase();
      return;
    }
    final prev = _lastChaseElapsed;
    _lastChaseElapsed = elapsed;
    final dt = prev == null
        ? 0.016
        : ((elapsed - prev).inMicroseconds / 1000000.0).clamp(0.004, 0.05);
    final pos = _scrollCtrl.position;
    final maxExt = pos.maxScrollExtent;
    final gap = maxExt - pos.pixels;
    // The first IME frame may be smaller than the navigation-bar inset:
    // layout has no tail delta yet, even though the keyboard is rising. End
    // only a still-active post-reply chase, not live typing or history reading.
    final finishBeforeLift = _composerFocus.hasFocus &&
        _scrollCtrl.allowImeAnchor &&
        !ref.read(appProvider).isStreaming &&
        (View.maybeOf(context)?.viewInsets.bottom ?? 0) > 0;
    if (GrassBagGlassConfig.thermalReliefLevel >= 2 || finishBeforeLift) {
      if (gap > 0.01) {
        _scrollCtrl.chaseTo(maxExt);
      }
      _stopStreamChase();
      return;
    }
    if (gap <= 0.6) {
      if (gap > 0.01) {
        _scrollCtrl.chaseTo(maxExt);
      }
      _stopStreamChase();
      return;
    }
    // Critically smooth exponential chase against LIVE `maxScrollExtent` (never a frozen target!):
    // glides cleanly over large cards, code blocks, expanding thinking blocks, and rapid bursts!
    final rate = _scrollCtrl.preferSmoothChase ? 13.5 : 16.5;
    final factor = 1.0 - math.exp(-rate * dt);
    final step = math.max(gap * factor, 0.6);
    _scrollCtrl.chaseTo(math.min(maxExt, pos.pixels + step));
  }

  /// Called when a single frame adds a large block (>64px, e.g. code block, table, image, or card)
  /// or when catching up from a gap while pinned at bottom: wakes the continuous live-target chase!
  void _handleLargeStreamGrowth() {
    if (!mounted ||
        _userScrolledAway ||
        _userDraggingList ||
        _selectionAutoScrolling ||
        _isProgrammaticScroll) {
      return;
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _ensureStreamChaseRunning();
    });
  }

  bool _isTablet(BuildContext context) {
    return GbViewportMetrics.of(context).showDockedSidebar;
  }

  void _onComposerFocusChanged() {
    if (!_composerFocus.hasFocus) {
      _androidComposerHadSoftKeyboard = false;
    } else {
      _rememberAndroidComposerIme();
      if (_plusOpenNotifier.value) {
        _plusOpenNotifier.value = false;
      }
      // If the user is visually at/near the bottom of the conversation when tapping the
      // composer, ensure IME keyboard avoidance is armed even if a slight earlier brush or
      // post-reply layout slack left `_userScrolledAway` set or a residual gap below bottom.
      // Never imperatively scroll here so Desktop focus (`viewInsets == 0`) stays 100% still!
      if (!_userDraggingList &&
          _scrollCtrl.hasClients &&
          _scrollCtrl.positions.length == 1) {
        final pos = _scrollCtrl.position;
        final distFromBottom =
            (pos.maxScrollExtent - pos.pixels).clamp(0.0, double.infinity);
        if (pos.maxScrollExtent <= 12.0 || distFromBottom <= 180.0) {
          _scrollCtrl.allowImeAnchor = true;
          if (_userScrolledAway && distFromBottom <= 72.0) {
            _userScrolledAway = false;
          }
        }
      }
    }
  }

  void _animateDrawerTo(double target, {double velocity = 0.0, bool haptic = false}) {
    final clamped = target.clamp(0.0, 1.0);
    if (haptic) {
      GrassBagHaptics.selection();
    }
    if (clamped > 0.5) {
      _pendingComposerFocus = null;
      if (_composerFocus.hasFocus) _composerFocus.unfocus();
    } else if (clamped < 0.5) {
      // Release focus from any hidden offstage TextField inside the drawer (e.g. search box)
      // so keystrokes never route into an invisible drawer input after closing.
      final primary = FocusManager.instance.primaryFocus;
      if (primary != null && primary != _composerFocus) {
        primary.unfocus();
      }
    }
    // System Back may arrive before the opening spring paints even one
    // frame. Claim the drawer now, and release it after the closing edge.
    _phoneDrawerTargetsOpen = clamped > 0.5;
    _syncDrawerBackState();
    const drawerTolerance = Tolerance(distance: 0.002, velocity: 0.02);
    final clampedVelocity = velocity.clamp(-7.5, 7.5);
    if ((mounted && GrassBagMotion.reduceMotion(context)) ||
        ((_drawerCtrl.value - clamped).abs() <= drawerTolerance.distance &&
            clampedVelocity.abs() <= drawerTolerance.velocity) ||
        (clamped == 0.0 && _drawerCtrl.value <= 0.0 && clampedVelocity <= 0.0)) {
      _drawerCtrl.value = clamped;
      return;
    }
    // Exact UiUi SheetPresentationController critically damped spring (`dampingRatio = 1.0`,
    // `0.34s` smooth open / brisk `0.28s` close) with `snapToEnd: true` so the closing tail
    // NEVER stops inside `(0.001, 0.005)` and leaves an invisible full-screen scrim trapping taps!
    final spring = UiUiSpring.fromResponse(
      clamped > 0.5 ? 0.34 : 0.28,
      1.0,
    ).toSpringDescription();
    final sim = SpringSimulation(
      spring,
      _drawerCtrl.value,
      clamped,
      clampedVelocity,
      snapToEnd: true,
      tolerance: drawerTolerance,
    );
    if (clamped < _drawerCtrl.value) {
      _drawerCtrl.animateBackWith(sim);
    } else {
      _drawerCtrl.animateWith(sim);
    }
  }

  void _closePopoversKeepKeyboard() {
    if (_plusOpenNotifier.value) _plusOpenNotifier.value = false;
    if (_suggestionsOpenNotifier.value) _suggestionsOpenNotifier.value = false;
  }

  void _dismissKeyboardAndPopovers() {
    if (_plusOpenNotifier.value) _plusOpenNotifier.value = false;
    if (_suggestionsOpenNotifier.value) _suggestionsOpenNotifier.value = false;
    if (_composerFocus.hasFocus) _composerFocus.unfocus();
    final primary = FocusManager.instance.primaryFocus;
    if (primary != null && primary != _shellShortcutFocus && primary.hasFocus) {
      primary.unfocus();
    }
    // Keep non-editable shell focus inside CallbackShortcuts so Cmd/Ctrl+N/F/B/L/Esc
    // remain active after tapping the chat canvas or closing drawers/sheets!
    if (mounted && _shellShortcutFocus.canRequestFocus && !_shellShortcutFocus.hasFocus) {
      _shellShortcutFocus.requestFocus();
    }
  }

  /// Soft outside tap on the chat canvas: if `/` or `@` suggestion picker is open,
  /// dismiss ONLY the popover first while keeping IME focus so the user can keep typing!
  void _handleCanvasTap() {
    if (_suggestionsOpenNotifier.value) {
      _suggestionsOpenNotifier.value = false;
      return;
    }
    _dismissKeyboardAndPopovers();
  }

  void _openPhoneDrawer() {
    if (!_phoneDrawerMountedNotifier.value) {
      _phoneDrawerPrewarmTimer?.cancel();
      _phoneDrawerMountedNotifier.value = true;
    }
    SessionsSidebar.dismissOpenRowSwipe(snap: true);
    _dismissKeyboardAndPopovers();
    _animateDrawerTo(1.0);
  }

  void _closePhoneDrawer() {
    SessionsSidebar.dismissOpenRowSwipe();
    _animateDrawerTo(0.0);
  }

  void _scheduleScrollToBottom({
    bool animated = true,
    bool settle = false,
    int durationMs = 220,
  }) {
    final gen = _programmaticScrollGen;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || gen != _programmaticScrollGen || _userScrolledAway || _userDraggingList) return;
      _performScrollToBottom(animated: animated, durationMs: durationMs);
    });
  }

  void _performScrollToBottom({required bool animated, int durationMs = 220}) {
    if (!mounted) return;
    final gen = ++_programmaticScrollGen;
    void finishPinIfAtBottom() {
      if (!mounted || _userScrolledAway) return;
      _syncStickToBottomLock();
      if (ref.read(appProvider).isStreaming) {
        _armStreamBottomPin(settleWindowMs: 260);
      }
    }

    bool isLastTurnMounted() {
      final turns = ref.read(appProvider).turns;
      if (turns.isEmpty) return true;
      final last = turns.last;
      final ctx = (_turnItemKeys[last.stableKey] ?? _turnItemKeys[last.turnId])?.currentContext;
      return ctx != null && ctx.mounted;
    }

    void reanchorInitial(int remaining, {int settledPasses = 0}) {
      if (remaining <= 0) {
        finishPinIfAtBottom();
        return;
      }
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted ||
            _userScrolledAway ||
            _userDraggingList ||
            _programmaticScrollGen != gen) {
          if (_programmaticScrollGen == gen) _isProgrammaticScroll = false;
          return;
        }
        if (!_scrollCtrl.hasClients || _scrollCtrl.positions.length != 1) {
          reanchorInitial(remaining - 1, settledPasses: 0);
          return;
        }
        final nextTarget = _scrollCtrl.position.maxScrollExtent;
        final gapNow = (nextTarget - _scrollCtrl.position.pixels).abs();
        if (gapNow > 1.0) {
          _isProgrammaticScroll = true;
          try {
            _scrollCtrl.jumpTo(nextTarget);
          } finally {
            if (_programmaticScrollGen == gen) _isProgrammaticScroll = false;
          }
          reanchorInitial(remaining - 1, settledPasses: 0);
          return;
        }
        if (!isLastTurnMounted() && nextTarget > 0.0) {
          reanchorInitial(remaining - 1, settledPasses: 0);
          return;
        }
        if (settledPasses < 1) {
          reanchorInitial(remaining - 1, settledPasses: settledPasses + 1);
          return;
        }
        finishPinIfAtBottom();
      });
    }

    if (!_scrollCtrl.hasClients || _scrollCtrl.positions.length != 1) {
      if (!animated) {
        reanchorInitial(18);
      }
      return;
    }
    final pos = _scrollCtrl.position;
    final target = pos.maxScrollExtent;
    final gap = (target - pos.pixels).abs();
    if (animated && gap < 1.5) {
      if (mounted && !_userScrolledAway) {
        finishPinIfAtBottom();
      }
      return;
    }

    if (animated && gap > 12.0 && !GrassBagMotion.reduceMotion(context)) {
      _isProgrammaticScroll = true;
      _scrollCtrl
          .animateTo(
            target,
            duration: Duration(milliseconds: durationMs),
            curve: Curves.easeOutCubic,
          )
          .whenComplete(() {
            if (_programmaticScrollGen == gen) {
              _isProgrammaticScroll = false;
              finishPinIfAtBottom();
            }
          });
    } else {
      if (gap >= 0.5) {
        _isProgrammaticScroll = true;
        try {
          _scrollCtrl.jumpTo(target);
        } finally {
          if (_programmaticScrollGen == gen) {
            _isProgrammaticScroll = false;
          }
        }
      }
      if (!animated) {
        // Multi-pass convergence across lazy SliverList layouts so 30-50 turn conversations
        // always land cleanly at the true bottom instead of stopping at an early height estimate!
        finishPinIfAtBottom();
        reanchorInitial(18);
      } else {
        finishPinIfAtBottom();
      }
    }
  }

  bool _canReadOlderHistory(GrassBagAppState state) =>
      state.activeSessionId != null &&
      !state.loadingSession && !state.loadingOlderTurns && state.hasMoreTurns &&
      state.turnsNextCursor?.isNotEmpty == true && state.isDshConnected;

  double _olderPrefetchDistance(ScrollMetrics metrics) =>
      math.min(240.0, metrics.viewportDimension * 0.32);

  void _scheduleOlderHistory(ScrollMetrics metrics) {
    if (_isProgrammaticScroll || _selectionAutoScrolling ||
        _hasActiveChatSelectionNotifier.value || _inChatSearchOpen) {
      return;
    }
    if (!_olderHistoryArmed || _olderHistoryQueued || _olderHistoryNeedsRetry.value ||
        metrics.extentBefore > _olderPrefetchDistance(metrics)) {
      return;
    }
    final state = ref.read(appProvider);
    if (!_canReadOlderHistory(state) || _olderHistoryRequestScope == state.chatScope) return;
    _olderHistoryArmed = false;
    _olderHistoryQueued = true;
    final scope = state.chatScope;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _olderHistoryQueued = false;
      if (ref.read(appProvider).chatScope != scope || !_scrollCtrl.hasClients ||
          _scrollCtrl.positions.length != 1 || _isProgrammaticScroll ||
          _selectionAutoScrolling || _inChatSearchOpen) {
        return;
      }
      final live = _scrollCtrl.position;
      if (live.extentBefore <= _olderPrefetchDistance(live)) {
        unawaited(_handleLoadOlderTurns());
      }
    });
  }

  void _resetOlderHistoryTrigger() {
    _olderHistoryArmed = true;
    _olderHistoryNeedsRetry.value = false;
    _scrollCtrl.clearPendingHistoryShift();
  }

  Future<void> _handleLoadOlderTurns() async {
    final startState = ref.read(appProvider);
    final scope = startState.chatScope;
    if (!_canReadOlderHistory(startState) || _olderHistoryRequestScope == scope ||
        startState.turns.isEmpty) {
      return;
    }
    _olderHistoryRequestScope = scope;
    final firstKey = startState.turns.first.stableKey;
    final cursor = startState.turnsNextCursor;
    final prevPrepended = _prependedOlderCountNotifier.value;
    _olderHistoryNeedsRetry.value = false;
    _userScrolledAway = true;
    _scrollCtrl.allowImeAnchor = false;
    _disarmStreamBottomPin();
    try {
      await ref.read(appProvider.notifier).loadOlderTurns();
      if (!mounted || ref.read(appProvider).chatScope != scope) return;
      final after = ref.read(appProvider);
      // Calculate the number of prepended rows from the old first row, not
      // total length: new live messages may append while the page is in flight.
      final added = after.turns.indexWhere((turn) => turn.stableKey == firstKey);
      if (added > 0) {
        if (prevPrepended == 0) {
          // The top inset moves to the negative sliver on the first prepend.
          // Consume its exact delta in layout, not in an after-paint jump.
          _scrollCtrl.queueHistoryShift(_lastListTopPad);
        }
        _prependedOlderCountNotifier.value = prevPrepended + added;
      } else if (after.hasMoreTurns && after.turnsNextCursor == cursor) {
        _olderHistoryNeedsRetry.value = true;
      }
    } finally {
      if (_olderHistoryRequestScope == scope) _olderHistoryRequestScope = null;
    }
  }

  void _prefillComposer(String text, {bool haptic = false}) {
    if (haptic) {
      GrassBagHaptics.selection();
    }
    final existing = _composerCtrl.serializedText.trim();
    final incoming = text.trim();
    if (existing.isNotEmpty && existing != incoming) {
      showGrassBagSheet(
        context,
        title: '输入框已有草稿',
        subtitle: '避免覆盖你正在编辑的内容',
        preferredHeight: 200,
        bodyBuilder: (sheetCtx) => Row(
          children: [
            Expanded(
              child: GrassBagSecondaryGlassButton(
                label: '追加到末尾',
                height: 40,
                tier: ref.read(appProvider).glassTier,
                insideGlass: true,
                onTap: () {
                  Navigator.of(sheetCtx).pop();
                  final merged = '${_composerCtrl.serializedText}\n$text';
                  _composerCtrl.setTextHydratingTokens(merged);
                  _composerFocus.requestFocus();
                },
              ),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: GrassBagPrimaryGlassButton(
                label: '替换草稿',
                height: 40,
                tier: ref.read(appProvider).glassTier,
                insideGlass: true,
                onTap: () {
                  Navigator.of(sheetCtx).pop();
                  _editingContextNotifier.value = null;
                  _composerCtrl.setTextHydratingTokens(text);
                  _composerFocus.requestFocus();
                },
              ),
            ),
          ],
        ),
      );
      return;
    }
    _editingContextNotifier.value = null;
    _composerCtrl.setTextHydratingTokens(text);
    _composerFocus.requestFocus();
  }

  /// Zero-clipboard direct excerpt quotation: docks a sleek removable Quote Reply Card
  /// inside the composer without polluting the text field with raw `> ...` markers!
  void _quoteIntoComposer(String rawExcerpt) {
    _quoteRichIntoComposer(rawExcerpt);
  }

  void _quoteRichIntoComposer(
    String rawExcerpt, {
    String? sourceLabel,
    String? turnId,
  }) {
    final trimmed = rawExcerpt.trim();
    if (trimmed.isEmpty) return;
    ref.read(appProvider.notifier).insertComposerQuote(
          trimmed,
          sourceLabel: sourceLabel,
          turnId: turnId,
          showFeedbackToast: false,
        );
  }

  void _clearHighlightedTurn({bool notify = true}) {
    _highlightClearTimer?.cancel();
    _highlightClearTimer = null;
    if (_highlightedTurnId == null && _activeOccurrenceInTurn == 0) return;
    if (notify && mounted) {
      setState(() {
        _highlightedTurnId = null;
        _activeOccurrenceInTurn = 0;
      });
    } else {
      _highlightedTurnId = null;
      _activeOccurrenceInTurn = 0;
    }
  }

  void _openJobsPage() {
    if (!mounted || widget.isSplashCovered || _jobsRouteOpen) return;
    _dismissKeyboardAndPopovers();
    if (_drawerCtrl.value > 0.01) {
      _animateDrawerTo(0.0);
    }
    _jobsRouteOpen = true;
    try {
      unawaited(
        Navigator.of(context)
            .push(
              GrassBagAdaptivePageRoute<void>(builder: (_) => const JobsPage()),
            )
            .whenComplete(() {
              _jobsRouteOpen = false;
            }),
      );
    } catch (_) {
      _jobsRouteOpen = false;
      rethrow;
    }
  }

  List<InChatSearchHit> _commitInChatSearchQuery(
    String rawQuery, {
    bool jumpToLatest = false,
    bool preserveHighlighted = false,
  }) {
    if (rawQuery.trim().isEmpty) {
      _inChatSearchCache.reset();
      if (_inChatSearchMatchesNotifier.value.isNotEmpty) {
        _inChatSearchMatchesNotifier.value = const [];
      }
      if (_inChatSearchQuery.isNotEmpty ||
          _inChatSearchCursor != 0 ||
          _highlightedTurnId != null ||
          _activeOccurrenceInTurn != 0) {
        setState(() {
          _inChatSearchQuery = '';
          _inChatSearchCursor = 0;
          _activeOccurrenceInTurn = 0;
          _highlightedTurnId = null;
        });
      }
      return const [];
    }

    final turns = ref.read(appProvider).turns;
    final matches = _inChatSearchCache.compute(turns, rawQuery);
    _lastInChatSearchScanAt = DateTime.now();
    if (!GrassBagInChatSearchCache.hitsEqual(_inChatSearchMatchesNotifier.value, matches)) {
      _inChatSearchMatchesNotifier.value = matches;
    }

    var nextCursor = _inChatSearchCursor;
    if (matches.isEmpty) {
      nextCursor = 0;
    } else if (jumpToLatest) {
      nextCursor = matches.length - 1;
    } else if (preserveHighlighted && _highlightedTurnId != null) {
      final keptIdx = matches.indexWhere(
        (m) => m.turnId == _highlightedTurnId && m.occInTurn == _activeOccurrenceInTurn,
      );
      nextCursor = keptIdx >= 0 ? keptIdx : nextCursor.clamp(0, matches.length - 1);
    } else {
      nextCursor = nextCursor.clamp(0, matches.length - 1);
    }

    final shouldClearHighlight = matches.isEmpty &&
        (_highlightedTurnId != null || _activeOccurrenceInTurn != 0);
    if (_inChatSearchQuery != rawQuery ||
        _inChatSearchCursor != nextCursor ||
        shouldClearHighlight) {
      setState(() {
        _inChatSearchQuery = rawQuery;
        _inChatSearchCursor = nextCursor;
        if (matches.isEmpty) {
          _highlightedTurnId = null;
          _activeOccurrenceInTurn = 0;
        }
      });
    }

    if (jumpToLatest && matches.isNotEmpty) {
      final latest = matches[nextCursor];
      _jumpToTurnById(
        latest.turnId,
        relativeTurnOffset: latest.relOffset,
        occurrenceInTurn: latest.occInTurn,
      );
    }
    return matches;
  }

  void _onInChatSearchChanged(String rawQuery) {
    _inChatSearchDebounceTimer?.cancel();
    _inChatSearchDebounceTimer = null;
    _inChatSearchThrottleTimer?.cancel();
    _inChatSearchThrottleTimer = null;

    if (rawQuery.trim().isEmpty) {
      _commitInChatSearchQuery('');
      return;
    }

    _inChatSearchDebounceTimer = Timer(_inChatSearchDebounceDelay, () {
      _inChatSearchDebounceTimer = null;
      if (!mounted || !_inChatSearchOpen) return;
      _commitInChatSearchQuery(_inChatSearchCtrl.text, jumpToLatest: true);
    });
  }

  void _scheduleInChatSearchRefreshForTurnsChange() {
    if (!_inChatSearchOpen) return;
    if (_inChatSearchDebounceTimer?.isActive ?? false) return;
    final liveQuery = _inChatSearchQuery;
    if (liveQuery.trim().isEmpty) return;
    if (_inChatSearchThrottleTimer?.isActive ?? false) return;

    final isStreaming = ref.read(appProvider).isStreaming;
    final now = DateTime.now();
    final elapsed = _lastInChatSearchScanAt == null
        ? _inChatSearchStreamThrottleDelay
        : now.difference(_lastInChatSearchScanAt!);

    if (!isStreaming && elapsed >= _inChatSearchStreamThrottleDelay) {
      _commitInChatSearchQuery(liveQuery, preserveHighlighted: true);
      return;
    }

    final wait = isStreaming
        ? _inChatSearchStreamThrottleDelay
        : (_inChatSearchStreamThrottleDelay - elapsed);
    _inChatSearchThrottleTimer = Timer(
      wait > Duration.zero ? wait : _inChatSearchStreamThrottleDelay,
      () {
        _inChatSearchThrottleTimer = null;
        if (!mounted || !_inChatSearchOpen) return;
        if (_inChatSearchDebounceTimer?.isActive ?? false) return;
        if (_inChatSearchQuery.trim().isEmpty) return;
        _commitInChatSearchQuery(_inChatSearchQuery, preserveHighlighted: true);
      },
    );
  }

  Future<void> _handleInChatSearchLoadOlderTurns() async {
    await _handleLoadOlderTurns();
    if (!mounted || !_inChatSearchOpen) return;
    final rawInput = _inChatSearchCtrl.text;
    if (rawInput.trim().isEmpty) return;
    _inChatSearchDebounceTimer?.cancel();
    _inChatSearchDebounceTimer = null;
    _inChatSearchThrottleTimer?.cancel();
    _inChatSearchThrottleTimer = null;
    final prevId = _highlightedTurnId;
    final prevOcc = _activeOccurrenceInTurn;
    final matches = _commitInChatSearchQuery(rawInput);
    final keptIdx = prevId != null
        ? matches.indexWhere(
            (m) => m.turnId == prevId && m.occInTurn == prevOcc,
          )
        : -1;
    if (keptIdx >= 0) {
      if (_inChatSearchCursor != keptIdx) {
        setState(() => _inChatSearchCursor = keptIdx);
      }
    } else {
      if (_inChatSearchCursor != 0) {
        setState(() => _inChatSearchCursor = 0);
      }
      if (matches.isNotEmpty) {
        final first = matches.first;
        _jumpToTurnById(
          first.turnId,
          relativeTurnOffset: first.relOffset,
          occurrenceInTurn: first.occInTurn,
        );
      }
    }
  }

  void _openInChatSearch() {
    if (ref.read(appProvider).isEmptyChat) return;
    _dismissKeyboardAndPopovers();
    setState(() {
      _inChatSearchOpen = true;
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _inChatSearchFocus.requestFocus();
    });
  }

  void _openInChatSearchWithQuery(String rawQuery) {
    final query = rawQuery.trim();
    if (query.isEmpty || ref.read(appProvider).isEmptyChat) return;
    _inChatSearchDebounceTimer?.cancel();
    _inChatSearchDebounceTimer = null;
    _inChatSearchThrottleTimer?.cancel();
    _inChatSearchThrottleTimer = null;
    _inChatSearchCtrl.value = TextEditingValue(
      text: query,
      selection: TextSelection.collapsed(offset: query.length),
    );
    if (!_inChatSearchOpen) {
      setState(() {
        _inChatSearchOpen = true;
      });
    }
    final matches = _commitInChatSearchQuery(query, jumpToLatest: true);
    if (matches.isEmpty) {
      _scheduleScrollToBottom(animated: false, settle: false);
    }
  }

  void _restoreSavedScrollAnchor(SessionScrollAnchor anchor, {int retry = 1}) {
    if (!mounted) return;
    if (!_scrollCtrl.hasClients || _scrollCtrl.positions.length != 1) {
      if (retry > 0) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted && !_userDraggingList) {
            _restoreSavedScrollAnchor(anchor, retry: retry - 1);
          }
        });
      }
      return;
    }
    final pos = _scrollCtrl.position;
    final target = anchor.pixels.clamp(pos.minScrollExtent, pos.maxScrollExtent);
    _isProgrammaticScroll = true;
    try {
      _scrollCtrl.jumpTo(target);
    } finally {
      _isProgrammaticScroll = false;
    }
    final remainingFromBottom = (pos.maxScrollExtent - pos.pixels).clamp(0.0, double.infinity);
    if (remainingFromBottom <= 48.0 && retry == 0) {
      _userScrolledAway = false;
      _scrollCtrl.allowImeAnchor = true;
    } else {
      _userScrolledAway = true;
      _scrollCtrl.allowImeAnchor = false;
    }
    _refreshScrollToBottomVisibility();
    if (retry > 0 && (pos.pixels - anchor.pixels).abs() > 8.0) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && !_userDraggingList && _userScrolledAway) {
          _restoreSavedScrollAnchor(anchor, retry: retry - 1);
        }
      });
    }
  }

  void _closeInChatSearch() {
    _inChatSearchDebounceTimer?.cancel();
    _inChatSearchDebounceTimer = null;
    _inChatSearchThrottleTimer?.cancel();
    _inChatSearchThrottleTimer = null;
    _inChatSearchCache.reset();
    if (_inChatSearchMatchesNotifier.value.isNotEmpty) {
      _inChatSearchMatchesNotifier.value = const [];
    }
    _highlightClearTimer?.cancel();
    _highlightClearTimer = null;
    if (!_inChatSearchOpen) {
      _clearHighlightedTurn();
      return;
    }
    _inChatSearchFocus.unfocus();
    setState(() {
      _inChatSearchOpen = false;
      _inChatSearchQuery = '';
      _inChatSearchCursor = 0;
      _activeOccurrenceInTurn = 0;
      _highlightedTurnId = null;
    });
    _inChatSearchCtrl.clear();
  }

  /// Auto-expands a collapsed process block & step when an in-chat search match occurs strictly
  /// inside folded thinking/tool steps so the matched text is revealed immediately on jump!
  void _revealMatchedStepIfNeeded(NormalizedTurn turn, String rawQuery) {
    final q = rawQuery.trim().toLowerCase();
    if (q.isEmpty) return;
    final userHit = (turn.userMessage?.text.toLowerCase() ?? '').contains(q);
    final answerHit = turn.assistantText.toLowerCase().contains(q);
    if (userHit || answerHit) return;
    final ctrl = ref.read(appProvider.notifier);
    final snap = ref.read(appProvider);
    for (final step in turn.steps) {
      if (step is ReasoningStep &&
          step.role != 'prose' &&
          step.text.toLowerCase().contains(q)) {
        if (!snap.expandedStepIds.contains(step.id)) {
          ctrl.toggleStepExpanded(step.id);
        }
      }
      if (step is ToolStep &&
          (step.name.toLowerCase().contains(q) ||
              step.title.toLowerCase().contains(q) ||
              step.summary.toLowerCase().contains(q))) {
        if (!snap.expandedStepIds.contains(step.callId)) {
          ctrl.toggleStepExpanded(step.callId);
        }
      }
    }
  }

  double _computeReadableTurnTopGlobalY() {
    double stageTopGlobal = 0.0;
    final stageRo = _chatStageKey.currentContext?.findRenderObject();
    if (stageRo is RenderBox && stageRo.hasSize && stageRo.attached) {
      stageTopGlobal = stageRo.localToGlobal(Offset.zero).dy;
    }
    // Match the list's actual safe area, responsive header and live banners.
    return stageTopGlobal + _lastListTopPad + 8.0;
  }

  void _scrollMountedTurnContext(
    BuildContext turnCtx, {
    double? relativeTurnOffset,
    bool correcting = false,
  }) {
    final screenH = MediaQuery.sizeOf(context).height;
    final readableTopY = _computeReadableTurnTopGlobalY();
    if (_scrollCtrl.hasClients && _scrollCtrl.positions.length == 1) {
      final ro = turnCtx.findRenderObject();
      if (ro is RenderBox && ro.hasSize && ro.attached) {
        final pos = _scrollCtrl.position;
        final boxTopGlobal = ro.localToGlobal(Offset.zero).dy;
        final double targetPixels;
        if (relativeTurnOffset != null && ro.size.height > screenH * 0.45) {
          final desiredGlobalY = math.max(screenH * 0.28, readableTopY + 16.0);
          final hitGlobalY = boxTopGlobal + ro.size.height * relativeTurnOffset.clamp(0.0, 1.0);
          targetPixels =
              (pos.pixels + (hitGlobalY - desiredGlobalY)).clamp(pos.minScrollExtent, pos.maxScrollExtent);
        } else {
          // Align the turn's TOP edge directly below floating Liquid Glass header + active banners
          // + scroll-edge mist (never use `Scrollable.ensureVisible(alignment: ...)` which offsets
          // by `(viewportH - turnH) * alignment` and pushes tall messages above the top bar!).
          targetPixels =
              (pos.pixels + (boxTopGlobal - readableTopY)).clamp(pos.minScrollExtent, pos.maxScrollExtent);
        }
        if ((targetPixels - pos.pixels).abs() > 2.0) {
          final gen = _programmaticScrollGen;
          final sessionGen = ref.read(appProvider).sessionRenderGen;
          void finish() {
            if (!mounted || gen != _programmaticScrollGen) return;
            _isProgrammaticScroll = false;
            _refreshScrollToBottomVisibility();
            if (correcting) return;
            // The sliver may have moved while a previous turn, banner or
            // attachment completed layout. Re-measure once after the animation.
            WidgetsBinding.instance.addPostFrameCallback((_) {
              if (!mounted || !turnCtx.mounted || gen != _programmaticScrollGen ||
                  _userDraggingList || !_userScrolledAway || _selectionAutoScrolling ||
                  ref.read(appProvider).sessionRenderGen != sessionGen) {
                return;
              }
              _scrollMountedTurnContext(
                turnCtx,
                relativeTurnOffset: relativeTurnOffset,
                correcting: true,
              );
            });
            WidgetsBinding.instance.ensureVisualUpdate();
          }

          _isProgrammaticScroll = true;
          if (correcting || GrassBagMotion.reduceMotion(context)) {
            _scrollCtrl.jumpTo(targetPixels);
            finish();
          } else {
            unawaited(
              _scrollCtrl.animateTo(
                targetPixels,
                duration: GrassBagMotion.duration(context, const Duration(milliseconds: 240)),
                curve: Curves.easeOutCubic,
              ).whenComplete(finish),
            );
          }
        }
        _refreshScrollToBottomVisibility();
        return;
      }
    }
    final targetAlign = screenH > 0
        ? math.max(0.16, ((readableTopY) / screenH).clamp(0.16, 0.36))
        : 0.16;
    unawaited(
      Scrollable.ensureVisible(
        turnCtx,
        duration: GrassBagMotion.duration(context, const Duration(milliseconds: 240)),
        curve: Curves.easeOutCubic,
        alignment: targetAlign,
      ),
    );
  }

  void _jumpToTurnById(
    String turnId, {
    double? relativeTurnOffset,
    int occurrenceInTurn = 0,
    bool highlight = true,
  }) {
    final turns = ref.read(appProvider).turns;
    final idx = turns.indexWhere((t) => t.turnId == turnId || t.stableKey == turnId);
    if (idx < 0) return;
    // A turn can be promoted from a client ID while its sliver remains
    // mounted. Resolve the current ID, and retire any previous scroll chase.
    turnId = turns[idx].turnId;
    final gen = ++_programmaticScrollGen;
    _isProgrammaticScroll = false;
    _scrollCtrl.clearPendingImeAnchor();
    _scrollCtrl.cancelMomentumAndHold();
    _visibleTurnIndexNotifier.value = idx;
    if (_inChatSearchOpen && _inChatSearchQuery.trim().isNotEmpty) {
      _revealMatchedStepIfNeeded(turns[idx], _inChatSearchQuery);
    }
    _userScrolledAway = true;
    _scrollCtrl.allowImeAnchor = false;
    _disarmStreamBottomPin();
    if (highlight) {
      setState(() {
        _highlightedTurnId = turnId;
        _activeOccurrenceInTurn = occurrenceInTurn;
      });
      _highlightClearTimer?.cancel();
      // Keep search matches continuously highlighted while the in-chat search bar stays open!
      if (!_inChatSearchOpen) {
        _highlightClearTimer = Timer(const Duration(milliseconds: 2200), () {
          if (mounted && _highlightedTurnId == turnId) {
            setState(() => _highlightedTurnId = null);
          }
        });
      }
    }
    final targetStableKey = turns[idx].stableKey;
    final existingCtx = (_turnItemKeys[targetStableKey] ?? _turnItemKeys[turnId])?.currentContext;
    if (existingCtx != null && existingCtx.mounted) {
      _scrollMountedTurnContext(existingCtx, relativeTurnOffset: relativeTurnOffset);
      return;
    }
    if (!_scrollCtrl.hasClients || _scrollCtrl.positions.length != 1) return;
    final pos = _scrollCtrl.position;
    final ratio = turns.length <= 1 ? 1.0 : (idx / (turns.length - 1)).clamp(0.0, 1.0);
    final initialEst = pos.minScrollExtent + (pos.maxScrollExtent - pos.minScrollExtent) * ratio;

    void converge(int remainingPasses, double targetOffset, {required bool animateFirst}) {
      if (!mounted ||
          gen != _programmaticScrollGen ||
          !_scrollCtrl.hasClients ||
          _scrollCtrl.positions.length != 1) {
        return;
      }
      final livePos = _scrollCtrl.position;
      final clamped = targetOffset.clamp(livePos.minScrollExtent, livePos.maxScrollExtent);
      void afterMove() {
        if (gen != _programmaticScrollGen) return;
        _isProgrammaticScroll = false;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!mounted ||
              gen != _programmaticScrollGen ||
              !_scrollCtrl.hasClients ||
              _scrollCtrl.positions.length != 1) {
            return;
          }
          final mountedCtx =
              (_turnItemKeys[targetStableKey] ?? _turnItemKeys[turnId])?.currentContext;
          if (mountedCtx != null && mountedCtx.mounted) {
            _scrollMountedTurnContext(mountedCtx, relativeTurnOffset: relativeTurnOffset);
            return;
          }
          if (remainingPasses <= 0) return;
          final curTurns = ref.read(appProvider).turns;
          int? nearestIdx;
          int bestDist = 1 << 30;
          for (var i = 0; i < curTurns.length; i++) {
            final t = curTurns[i];
            final ctx = (_turnItemKeys[t.stableKey] ?? _turnItemKeys[t.turnId])?.currentContext;
            if (ctx != null && ctx.mounted) {
              final d = (i - idx).abs();
              if (d < bestDist) {
                bestDist = d;
                nearestIdx = i;
              }
            }
          }
          if (nearestIdx == null) return;
          final curPos = _scrollCtrl.position;
          final stepDir = idx > nearestIdx ? 1.0 : -1.0;
          final stride =
              (curPos.viewportDimension * 0.90 * math.min(bestDist, 6)).clamp(220.0, 3600.0);
          final nextOffset = (curPos.pixels + stepDir * stride)
              .clamp(curPos.minScrollExtent, curPos.maxScrollExtent);
          if ((nextOffset - curPos.pixels).abs() < 4.0) return;
          converge(remainingPasses - 1, nextOffset, animateFirst: false);
        });
      }

      _isProgrammaticScroll = true;
      if (animateFirst && !GrassBagMotion.reduceMotion(context)) {
        unawaited(
          _scrollCtrl
              .animateTo(
                clamped,
                duration: const Duration(milliseconds: 240),
                curve: Curves.easeOutCubic,
              )
              .whenComplete(afterMove),
        );
      } else {
        try {
          _scrollCtrl.jumpTo(clamped);
        } finally {
          afterMove();
        }
      }
    }

    converge(16, initialEst, animateFirst: true);
  }

  void _stepInChatSearchMatch(int delta) {
    final rawInput = _inChatSearchCtrl.text;
    if (rawInput.trim().isEmpty) return;
    final pendingRefresh = (_inChatSearchDebounceTimer?.isActive ?? false) ||
        (_inChatSearchThrottleTimer?.isActive ?? false) ||
        _inChatSearchQuery != rawInput ||
        _inChatSearchCache.cachedNormalizedQuery != rawInput.trim().toLowerCase();
    final matches = pendingRefresh
        ? (() {
            _inChatSearchDebounceTimer?.cancel();
            _inChatSearchDebounceTimer = null;
            _inChatSearchThrottleTimer?.cancel();
            _inChatSearchThrottleTimer = null;
            return _commitInChatSearchQuery(rawInput, preserveHighlighted: true);
          })()
        : _inChatSearchMatchesNotifier.value;
    if (matches.isEmpty) return;
    final next = (_inChatSearchCursor + delta) % matches.length;
    final normalized = next < 0 ? next + matches.length : next;
    final hit = matches[normalized];
    setState(() => _inChatSearchCursor = normalized);
    _jumpToTurnById(
      hit.turnId,
      relativeTurnOffset: hit.relOffset,
      occurrenceInTurn: hit.occInTurn,
    );
  }

  String? _findCurrentlyVisibleTurnId(List<NormalizedTurn> turns) {
    final screenH = MediaQuery.sizeOf(context).height;
    final targetY = screenH * 0.30;
    String? bestId;
    var bestDist = double.infinity;
    for (final t in turns) {
      final ctx = (_turnItemKeys[t.stableKey] ?? _turnItemKeys[t.turnId])?.currentContext;
      if (ctx == null || !ctx.mounted) continue;
      final box = ctx.findRenderObject();
      if (box is! RenderBox || !box.hasSize || !box.attached) continue;
      final top = box.localToGlobal(Offset.zero).dy;
      final bottom = top + box.size.height;
      if (bottom < 0 || top > screenH) continue;
      final dist = (top - targetY).abs();
      if (dist < bestDist) {
        bestDist = dist;
        bestId = t.turnId;
      }
    }
    return bestId;
  }

  void _stepToAdjacentTurn(int delta) {
    final turns = ref.read(appProvider).turns;
    if (turns.isEmpty) return;
    final screenH = MediaQuery.sizeOf(context).height;
    final readableTopY = _computeReadableTurnTopGlobalY();
    final probeY = readableTopY + 42.0;

    int? currentIdx;
    double? currentTopY;
    double bestDist = double.infinity;
    for (var i = 0; i < turns.length; i++) {
      final t = turns[i];
      final ro = (_turnItemKeys[t.stableKey] ?? _turnItemKeys[t.turnId])
          ?.currentContext
          ?.findRenderObject();
      if (ro is RenderBox && ro.hasSize && ro.attached) {
        final top = ro.localToGlobal(Offset.zero).dy;
        final bot = top + ro.size.height;
        if (bot >= 0 && top <= screenH) {
          if (probeY >= top && probeY <= bot) {
            currentIdx = i;
            currentTopY = top;
            break;
          }
          final dist = (top - probeY).abs();
          if (dist < bestDist) {
            bestDist = dist;
            currentIdx = i;
            currentTopY = top;
          }
        }
      }
    }

    int fallbackIdx = turns.length - 1;
    if (currentIdx == null && _scrollCtrl.hasClients && _scrollCtrl.positions.length == 1) {
      final pos = _scrollCtrl.position;
      final span = pos.maxScrollExtent - pos.minScrollExtent;
      final frac = span > 1.0 ? ((pos.pixels - pos.minScrollExtent) / span).clamp(0.0, 1.0) : 1.0;
      fallbackIdx = (frac * (turns.length - 1)).round().clamp(0, turns.length - 1);
    }
    final resolvedIdx = currentIdx ?? fallbackIdx;

    if (delta < 0) {
      if (currentTopY != null && currentTopY < readableTopY - 12.0) {
        GrassBagHaptics.selection();
        _jumpToTurnById(turns[resolvedIdx].turnId);
        return;
      }
      var prevIdx = resolvedIdx - 1;
      while (prevIdx > 0 && turns[prevIdx].userMessage == null) {
        prevIdx--;
      }
      prevIdx = prevIdx.clamp(0, turns.length - 1);
      GrassBagHaptics.selection();
      _jumpToTurnById(turns[prevIdx].turnId);
    } else if (delta > 0) {
      var nextIdx = resolvedIdx + 1;
      while (nextIdx < turns.length && turns[nextIdx].userMessage == null) {
        nextIdx++;
      }
      if (nextIdx < turns.length) {
        GrassBagHaptics.selection();
        _jumpToTurnById(turns[nextIdx].turnId);
      } else {
        GrassBagHaptics.selection();
        _jumpBackToBottom();
      }
    }
  }

  void _showTurnOutlineSheet() {
    final initialSnap = ref.read(appProvider);
    final hasAnyUserTurn = initialSnap.turns.any((t) => t.userMessage != null);
    if (!hasAnyUserTurn) {
      ref.read(appProvider.notifier).showToast('当前对话暂无可跳转的提问记录', tone: ToastTone.info);
      return;
    }
    final visibleTurnId = _findCurrentlyVisibleTurnId(initialSnap.turns);
    final identities = <String, int>{};
    bool currentScope(GrassBagAppState s) =>
        s.activeHostId == initialSnap.activeHostId &&
        s.sessionRenderGen == initialSnap.sessionRenderGen &&
        s.isTemporaryChat == initialSnap.isTemporaryChat;
    showGrassBagSheet(
      context,
      title: '提问大纲',
      subtitle: initialSnap.hasMoreTurns
          ? '当前已加载 ${initialSnap.turns.length} 轮 · 轻点快速定位'
          : '共 ${initialSnap.turns.length} 轮对话 · 轻点快速定位',
      icon: CupertinoIcons.list_number,
      expandable: true,
      scrollableBody: false,
      preferredHeight: math.min(500.0, 150.0 + initialSnap.turns.length * 58.0),
      bodyBuilder: (sheetCtx) => Consumer(
        builder: (sheetCtx, ref, _) {
          final slice = ref.watch(
            appProvider.select(
              (s) => (
                current: currentScope(s),
                turns: s.turns,
                hasMoreTurns: s.hasMoreTurns,
                loadingOlderTurns: s.loadingOlderTurns,
                glassTier: s.glassTier,
              ),
            ),
          );
          final t = GrassBagTokens.of(sheetCtx);
          if (!slice.current) {
            WidgetsBinding.instance.addPostFrameCallback((_) {
              if (sheetCtx.mounted && ModalRoute.isCurrentOf(sheetCtx) == true) {
                Navigator.of(sheetCtx).pop();
              }
            });
            return const SizedBox.shrink();
          }
          void loadEarlier() {
            if (!mounted || !sheetCtx.mounted) return;
            final s = ref.read(appProvider);
            if (currentScope(s) && s.hasMoreTurns && !s.loadingOlderTurns) {
              unawaited(_handleLoadOlderTurns());
            }
          }
          void jump(String id) {
            if (!mounted || !sheetCtx.mounted || ModalRoute.isCurrentOf(sheetCtx) == false) return;
            final s = ref.read(appProvider);
            if (!currentScope(s) || !s.turns.any((t) => t.turnId == id)) return;
            Navigator.of(sheetCtx).pop();
            _jumpToTurnById(id);
          }
          final entries = <GbOutlineEntry>[];
          for (var i = 0; i < slice.turns.length; i++) {
            final turn = slice.turns[i];
            final u = turn.userMessage;
            if (u == null) continue;
            final rawText = u.text.trim();
            final label = rawText.isNotEmpty
                ? rawText
                : (u.attachments.isNotEmpty
                    ? '[图片/附件 · ${u.attachments.length} 项]'
                    : '[提问]');
            entries.add((index: i, turn: turn, prompt: label));
          }
          return gbTurnOutline(
            context: sheetCtx,
            identities: identities,
            entries: entries,
            current: visibleTurnId,
            hasMore: slice.hasMoreTurns,
            loading: slice.loadingOlderTurns,
            onMore: loadEarlier,
            onJump: jump,
            fallback: (_) => Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (slice.hasMoreTurns) ...[
                Padding(
                  padding: const EdgeInsets.only(bottom: 8),
                  child: GrassBagSecondaryGlassButton(
                    label: slice.loadingOlderTurns ? '正在加载更早记录…' : '加载更早提问记录',
                    icon: CupertinoIcons.arrow_up_circle,
                    height: 36,
                    tier: slice.glassTier,
                    insideGlass: true,
                    enabled: !slice.loadingOlderTurns,
                    onTap: loadEarlier,
                  ),
                ),
              ],
              Expanded(
                child: ListView.separated(
                  physics: const BouncingScrollPhysics(parent: AlwaysScrollableScrollPhysics()),
                  itemCount: entries.length,
                  separatorBuilder: (_, __) => Divider(height: 0.5, color: t.sep),
                  itemBuilder: (_, i) {
                    final item = entries[i];
                    final hasErr = item.turn.status == 'error';
                    final isLive = item.turn.isStreaming;
                    final isCurrent = visibleTurnId != null && item.turn.turnId == visibleTurnId;
                    return GrassBagSpringTap(
                      onTap: () => jump(item.turn.turnId),
                      pressedScale: 0.98,
                      child: Padding(
                        padding: const EdgeInsets.symmetric(vertical: 10, horizontal: 4),
                        child: Row(
                          children: [
                            Container(
                              width: 24,
                              height: 24,
                              alignment: Alignment.center,
                              decoration: ShapeDecoration(
                                color: hasErr
                                    ? t.errSoft
                                    : (isCurrent ? t.primary : t.primarySoft),
                                shape: RoundedSuperellipseBorder(
                                  borderRadius: BorderRadius.circular(8),
                                ),
                              ),
                              child: Text(
                                '${i + 1}',
                                style: TextStyle(
                                  fontSize: 11.5,
                                  fontWeight: FontWeight.w700,
                                  fontFeatures: const [FontFeature.tabularFigures()],
                                  color: hasErr
                                      ? t.err
                                      : (isCurrent ? t.onPrimary : t.primary),
                                ),
                              ),
                            ),
                            const SizedBox(width: 10),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Text(
                                    item.prompt.replaceAll('\n', ' '),
                                    maxLines: 2,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontSize: 13.5,
                                      height: 1.32,
                                      fontWeight: isCurrent ? FontWeight.w600 : FontWeight.w400,
                                      color: t.text,
                                    ),
                                  ),
                                  () {
                                    final (:summary, :modCount) = gbTurnDigest(item.turn);
                                    if (summary.isEmpty && modCount == 0) {
                                      return const SizedBox.shrink();
                                    }
                                    return Padding(
                                      padding: const EdgeInsets.only(top: 3),
                                      child: Row(
                                        children: [
                                          if (modCount > 0) ...[
                                            Container(
                                              padding: const EdgeInsets.symmetric(
                                                horizontal: 5.5,
                                                vertical: 1,
                                              ),
                                              decoration: ShapeDecoration(
                                                color: t.okSoft,
                                                shape: RoundedSuperellipseBorder(
                                                  borderRadius: BorderRadius.circular(5.5),
                                                ),
                                              ),
                                              child: Text(
                                                '改动 $modCount',
                                                style: TextStyle(
                                                  fontSize: 10,
                                                  fontWeight: FontWeight.w600,
                                                  color: t.ok,
                                                ),
                                              ),
                                            ),
                                            if (summary.isNotEmpty) const SizedBox(width: 6),
                                          ],
                                          if (summary.isNotEmpty)
                                            Expanded(
                                              child: Text(
                                                summary,
                                                maxLines: 1,
                                                overflow: TextOverflow.ellipsis,
                                                style: TextStyle(
                                                  fontSize: 11.5,
                                                  color: t.text3,
                                                ),
                                              ),
                                            ),
                                        ],
                                      ),
                                    );
                                  }(),
                                ],
                              ),
                            ),
                            if (isCurrent) ...[
                              const SizedBox(width: 6),
                              GrassBagFresnelGlassSurface(
                                isPill: true,
                                innerWell: true,
                                tintColor: t.primarySoft,
                                padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2.5),
                                child: Text(
                                  '当前',
                                  style: TextStyle(
                                    fontSize: 10.5,
                                    fontWeight: FontWeight.w600,
                                    color: t.primary,
                                  ),
                                ),
                              ),
                            ],
                            if (isLive) ...[
                              const SizedBox(width: 8),
                              GrassBagStatusDot(color: t.primary, pulsing: true, size: 7),
                            ] else if (hasErr) ...[
                              const SizedBox(width: 8),
                              Icon(CupertinoIcons.exclamationmark_circle_fill,
                                  size: 14, color: t.err),
                            ],
                          ],
                        ),
                      ),
                    );
                  },
                ),
              ),
            ],
            ),
          );
        },
      ),
    );
  }

  void _startEditingTurn(NormalizedTurn turn) {
    final txt = turn.userMessage?.text ?? '';
    final attCount = turn.userMessage?.attachments.length ?? 0;
    if (txt.trim().isEmpty && attCount == 0) return;
    HapticFeedback.selectionClick();
    final snap = ref.read(appProvider);
    final turns = snap.turns;
    final idx = turns.indexWhere(
      (item) => item.turnId == turn.turnId || item.stableKey == turn.stableKey,
    );
    final forkBeforeTurnId = idx > 0 ? turns[idx - 1].turnId : null;
    final existingEdit = _editingContextNotifier.value;
    final stashedDraft =
        existingEdit != null ? existingEdit.stashedDraft : _composerCtrl.serializedText;
    final stashedAtts = existingEdit != null
        ? existingEdit.stashedAttachments
        : List<ComposerAttachment>.of(snap.pendingAttachments);
    Future<List<ComposerAttachment>>? hydrationFuture;
    if (attCount > 0) {
      hydrationFuture = ref.read(appProvider.notifier).reconstructTurnAttachments(turn);
    }
    _composerCtrl.setTextHydratingTokens(
      txt,
      knownReferences: turn.userMessage?.references ?? const [],
    );
    _editingContextNotifier.value = EditingMessageContext(
      turnId: turn.turnId,
      originalText: txt,
      stashedDraft: stashedDraft,
      turnIndex: idx,
      forkBeforeTurnId: forkBeforeTurnId,
      isFirstTurn: idx == 0,
      originalAttachmentCount: attCount,
      stashedAttachments: stashedAtts,
      references: turn.userMessage?.references ?? const [],
      pendingAttachmentsHydration: hydrationFuture,
    );
    if (hydrationFuture != null) {
      unawaited(
        hydrationFuture.then((rehydrated) {
          if (!mounted) return;
          if (_editingContextNotifier.value?.turnId == turn.turnId) {
            ref.read(appProvider.notifier).setPendingAttachments(rehydrated);
          }
        }),
      );
    } else if (snap.pendingAttachments.isNotEmpty) {
      ref.read(appProvider.notifier).setPendingAttachments(const []);
    }
    if (_plusOpenNotifier.value) _plusOpenNotifier.value = false;
    _composerFocus.requestFocus();
  }

  void _cancelEditingTurn() {
    final editCtx = _editingContextNotifier.value;
    if (editCtx == null) return;
    HapticFeedback.selectionClick();
    _editingContextNotifier.value = null;
    if (editCtx.stashedAttachments.isNotEmpty || ref.read(appProvider).pendingAttachments.isNotEmpty) {
      ref.read(appProvider.notifier).setPendingAttachments(editCtx.stashedAttachments);
    }
    final restore = editCtx.stashedDraft;
    _composerCtrl.setTextHydratingTokens(
      restore,
      knownReferences: editCtx.references,
    );
    ref.read(appProvider.notifier).setComposerDraftForActiveHost(restore);
  }

  void _updateScrollEdgeProgress(ScrollMetrics metrics) {
    final topDist = (metrics.pixels - metrics.minScrollExtent).clamp(0.0, double.infinity);
    final botDist = (metrics.maxScrollExtent - metrics.pixels).clamp(0.0, double.infinity);
    final nextTop = (topDist / 28.0).clamp(0.0, 1.0);
    final nextBot = (botDist / 28.0).clamp(0.0, 1.0);
    if ((_topScrollEdgeProgress.value - nextTop).abs() > 0.025 ||
        (nextTop == 0.0 && _topScrollEdgeProgress.value != 0.0) ||
        (nextTop == 1.0 && _topScrollEdgeProgress.value != 1.0)) {
      _topScrollEdgeProgress.value = nextTop;
    }
    if ((_bottomScrollEdgeProgress.value - nextBot).abs() > 0.025 ||
        (nextBot == 0.0 && _bottomScrollEdgeProgress.value != 0.0) ||
        (nextBot == 1.0 && _bottomScrollEdgeProgress.value != 1.0)) {
      _bottomScrollEdgeProgress.value = nextBot;
    }
  }

  bool _handleScrollNotification(ScrollNotification notification) {
    if (notification.depth != 0 || notification.metrics.axis != Axis.vertical) return false;
    _updateScrollEdgeProgress(notification.metrics);
    final metrics = notification.metrics;
    if (metrics.extentBefore > _olderPrefetchDistance(metrics) + 96.0 ||
        (notification is ScrollStartNotification && notification.dragDetails != null)) {
      _olderHistoryArmed = true;
    }
    final hasUserActivity = _userDraggingList || _scrollCtrl.isUserDrivenScroll ||
        (notification is ScrollUpdateNotification && notification.dragDetails != null) ||
        (notification is OverscrollNotification && notification.dragDetails != null);
    if (hasUserActivity &&
        ((notification is ScrollUpdateNotification && (notification.scrollDelta ?? 0.0) < -0.5) ||
            (notification is OverscrollNotification && notification.overscroll < -0.5))) {
      _scheduleOlderHistory(metrics);
    }
    final maxExtent = notification.metrics.maxScrollExtent;
    final pixels = notification.metrics.pixels;
    final distFromBottom = (maxExtent - pixels).clamp(0.0, double.infinity);

    // Absolute user ownership: ANY upward touch drag, mouse wheel up, or upward fling
    // IMMEDIATELY detaches stick-to-bottom — even by 1px near the bottom — and NEVER
    // snaps the user back down when they lift their finger!
    if (notification is ScrollStartNotification) {
      if (!_isProgrammaticScroll) {
        _upwardScrollAccum = 0.0;
      }
      if (notification.dragDetails != null) {
        ++_programmaticScrollGen;
        _isProgrammaticScroll = false;
        _userDraggingList = true;
        _smoothExpandChaseTimer?.cancel();
        _smoothExpandChaseTimer = null;
        _historicalEnsureVisibleTimer?.cancel();
        _historicalEnsureVisibleTimer = null;
        _collapseSettleTimer?.cancel();
        _collapseSettleTimer = null;
        _scrollCtrl.preferSmoothChase = false;
        _scrollCtrl.clearPendingImeAnchor();
        _syncStickToBottomLock();
        if (_suggestionsOpenNotifier.value) {
          _suggestionsOpenNotifier.value = false;
        }
      }
    } else if (notification is UserScrollNotification) {
      if (notification.direction == ScrollDirection.forward) {
        _isProgrammaticScroll = false;
        _userScrolledAway = true;
        _scrollCtrl.clearPendingImeAnchor();
        _disarmStreamBottomPin();
      } else if (notification.direction == ScrollDirection.reverse && distFromBottom <= 24.0) {
        _userScrolledAway = false;
        _upwardScrollAccum = 0.0;
        _syncStickToBottomLock();
      }
    } else if (notification is ScrollUpdateNotification) {
      final delta = notification.scrollDelta ?? 0.0;
      if (!_isProgrammaticScroll) {
        if (delta < 0) {
          _upwardScrollAccum += -delta;
        } else if (delta > 0) {
          _upwardScrollAccum = 0.0;
        }
      }
      if (notification.dragDetails != null) {
        _userDraggingList = true;
        _scrollCtrl.clearPendingImeAnchor();
        if (_suggestionsOpenNotifier.value) {
          _suggestionsOpenNotifier.value = false;
        }
      }
      if (notification.dragDetails != null && (delta < -0.5 || _upwardScrollAccum >= 1.5)) {
        // User actively dragged upward -> yield control immediately!
        _isProgrammaticScroll = false;
        _userScrolledAway = true;
        _disarmStreamBottomPin();
      } else if (!_isProgrammaticScroll &&
          (delta < -0.5 || _upwardScrollAccum >= 2.0) &&
          maxExtent >= _lastMaxScrollExtent - 1.0 &&
          pixels <= maxExtent - 6.0) {
        // Ballistic upward fling / wheel scroll -> yield control immediately!
        // Requiring `pixels <= maxExtent - 6.0` prevents iOS/macOS bottom overscroll
        // rubber-band bounce-back from falsely detaching auto-follow!
        _userScrolledAway = true;
        _scrollCtrl.clearPendingImeAnchor();
        _disarmStreamBottomPin();
      } else if (!_isProgrammaticScroll && delta > 0.5 && distFromBottom <= 24.0) {
        // User explicitly scrolled DOWN back to the bottom dock -> re-pin seamlessly!
        _userScrolledAway = false;
        _upwardScrollAccum = 0.0;
        _syncStickToBottomLock();
      }
    } else if (notification is ScrollEndNotification) {
      _userDraggingList = false;
      if (!_isProgrammaticScroll) {
        _upwardScrollAccum = 0.0;
      }
      // Re-sync lockstep ONLY if already pinned (NEVER override an intentional upward scroll!).
      _syncStickToBottomLock();
    }

    if (distFromBottom <= 16.0 && _hasNewBelowNotifier.value) {
      _hasNewBelowNotifier.value = false;
    }

    _syncStickToBottomLock();
    _lastMaxScrollExtent = maxExtent;

    final isPinned = !_userScrolledAway && _scrollCtrl.stickToBottom;
    final activelyChasing = _streamChaseTicker?.isActive == true;
    final hasLiveOrNewBelow = _hasNewBelowNotifier.value || ref.read(appProvider).isStreaming;
    final showThreshold = (hasLiveOrNewBelow && _userScrolledAway) ? 56.0 : 120.0;
    final shouldShowBtn = distFromBottom > showThreshold &&
        !_isProgrammaticScroll &&
        (!isPinned || (!activelyChasing && distFromBottom > 120.0));
    if (shouldShowBtn != _showScrollToBottomNotifier.value) {
      _showScrollToBottomNotifier.value = shouldShowBtn;
    }
    _updateVisibleTurnIndex(
      notification.metrics,
      force: notification is ScrollEndNotification,
    );
    return false;
  }

  void _updateVisibleTurnIndex(ScrollMetrics metrics, {bool force = false}) {
    final turns = ref.read(appProvider).turns;
    if (turns.length < 6) {
      if (_visibleTurnIndexNotifier.value != -1) {
        _visibleTurnIndexNotifier.value = -1;
      }
      return;
    }
    // O(1) fast path while pinned to bottom during streaming/auto-follow: skip iterating
    // every turn GlobalKey and invoking `localToGlobal` matrix allocations!
    if (!force && !_userScrolledAway && _scrollCtrl.stickToBottom) {
      final last = turns.length - 1;
      if (_visibleTurnIndexNotifier.value != last) {
        _visibleTurnIndexNotifier.value = last;
      }
      return;
    }
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    if (!force && nowMs - _lastVisibleTurnMeasureMs < 160) return;
    _lastVisibleTurnMeasureMs = nowMs;

    if (metrics.maxScrollExtent <= metrics.minScrollExtent + 1.0) {
      final last = turns.length - 1;
      if (_visibleTurnIndexNotifier.value != last) {
        _visibleTurnIndexNotifier.value = last;
      }
      return;
    }

    int? mountedHit;
    final probeY = _lastListTopPad + 160.0;
    double bestDist = double.infinity;
    for (var i = 0; i < turns.length; i++) {
      final t = turns[i];
      final ro = (_turnItemKeys[t.stableKey] ?? _turnItemKeys[t.turnId])
          ?.currentContext
          ?.findRenderObject();
      if (ro is RenderBox && ro.hasSize && ro.attached) {
        final topY = ro.localToGlobal(Offset.zero).dy;
        final botY = topY + ro.size.height;
        if (probeY >= topY && probeY <= botY) {
          mountedHit = i;
          break;
        }
        final dist = (probeY - topY).abs();
        if (dist < bestDist) {
          bestDist = dist;
          mountedHit = i;
        }
      }
    }
    final frac = ((metrics.pixels - metrics.minScrollExtent) /
            (metrics.maxScrollExtent - metrics.minScrollExtent))
        .clamp(0.0, 1.0);
    final resolved = mountedHit ?? (frac * (turns.length - 1)).round().clamp(0, turns.length - 1);
    if (_visibleTurnIndexNotifier.value != resolved) {
      _visibleTurnIndexNotifier.value = resolved;
    }
  }

  /// Coordinates scroll ownership when a thinking/process disclosure expands or collapses:
  /// - Live streaming expansion (`followLiveTail`): smoothly glides to the live streaming tail
  ///   and keeps auto-follow pinned (while yielding instantaneously to any upward user drag).
  /// - Historical/completed expansion (`ensureExpandedVisible`): suppresses idle bottom-snap and
  ///   only nudges the viewport gently if the newly expanded block is clipped behind the composer.
  /// - Long collapse (`anchorAfterCollapse`): smoothly anchors the header into the safe reading
  ///   zone under `_isProgrammaticScroll` so upward compensation never trips `_userScrolledAway`.
  bool _handleThinkingViewportNotification(ThinkingViewportNotification notification) {
    notification.handled = true;
    if (!mounted) return true;

    switch (notification.action) {
      case ThinkingViewportAction.followLiveTail:
        _historicalDisclosureTimer?.cancel();
        _historicalDisclosureTimer = null;
        _historicalEnsureVisibleTimer?.cancel();
        _historicalEnsureVisibleTimer = null;
        _collapseSettleTimer?.cancel();
        _collapseSettleTimer = null;
        _scrollCtrl.suppressIdleBottomSnap = false;
        _scrollCtrl.cancelMomentumAndHold();
        final expandGen = ++_programmaticScrollGen;
        _isProgrammaticScroll = false;
        _userScrolledAway = false;
        _upwardScrollAccum = 0.0;
        if (_showScrollToBottomNotifier.value) {
          _showScrollToBottomNotifier.value = false;
        }
        if (_hasNewBelowNotifier.value) {
          _hasNewBelowNotifier.value = false;
        }
        _armSmoothExpandChase(durationMs: 380);
        _armStreamBottomPin(settleWindowMs: 560);
        _ensureStreamChaseRunning();
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!mounted ||
              _userScrolledAway ||
              _userDraggingList ||
              expandGen != _programmaticScrollGen) {
            return;
          }
          _syncStickToBottomLock();
          _ensureStreamChaseRunning();
        });
        return true;

      case ThinkingViewportAction.ensureExpandedVisible:
        _armHistoricalDisclosureGuard(durationMs: 420);
        final anchorKey = notification.anchorKey;
        if (anchorKey == null) return true;
        final gen = ++_programmaticScrollGen;
        void nudgeIntoViewIfClipped() {
          if (!mounted ||
              gen != _programmaticScrollGen ||
              _userDraggingList ||
              !_scrollCtrl.hasClients ||
              _scrollCtrl.positions.length != 1) {
            return;
          }
          final ro = anchorKey.currentContext?.findRenderObject();
          final stageRo = _chatStageKey.currentContext?.findRenderObject();
          if (ro is! RenderBox ||
              !ro.hasSize ||
              !ro.attached ||
              stageRo is! RenderBox ||
              !stageRo.hasSize ||
              !stageRo.attached) {
            return;
          }
          final stageTop = stageRo.localToGlobal(Offset.zero).dy;
          final stageBottom = stageTop + stageRo.size.height;
          final readingTop = stageTop + _lastListTopPad + 8.0;
          final bottomReserved = _composerHeightNotifier.value +
              MediaQuery.viewPaddingOf(context).bottom +
              28.0;
          final readingBottom = math.max(readingTop + 120.0, stageBottom - bottomReserved);
          final itemTop = ro.localToGlobal(Offset.zero).dy;
          final itemBottom = itemTop + ro.size.height;
          if (itemBottom <= readingBottom) return;
          final maxShiftWithoutHidingHeader = math.max(0.0, itemTop - readingTop);
          final neededShift = itemBottom - readingBottom;
          final shift = math.min(neededShift, maxShiftWithoutHidingHeader);
          if (shift <= 4.0) return;
          final pos = _scrollCtrl.position;
          if (!pos.hasPixels || !pos.hasContentDimensions) return;
          final target = (pos.pixels + shift).clamp(pos.minScrollExtent, pos.maxScrollExtent);
          if ((target - pos.pixels).abs() <= 4.0) return;
          if (GrassBagMotion.reduceMotion(context)) {
            _isProgrammaticScroll = true;
            try {
              _scrollCtrl.jumpTo(target);
            } finally {
              if (_programmaticScrollGen == gen) _isProgrammaticScroll = false;
            }
          } else {
            _isProgrammaticScroll = true;
            unawaited(
              _scrollCtrl
                  .animateTo(
                    target,
                    duration: const Duration(milliseconds: 220),
                    curve: Curves.easeOutCubic,
                  )
                  .whenComplete(() {
                    if (_programmaticScrollGen == gen) {
                      _isProgrammaticScroll = false;
                    }
                  }),
            );
          }
        }

        if (GrassBagMotion.reduceMotion(context)) {
          WidgetsBinding.instance.addPostFrameCallback((_) => nudgeIntoViewIfClipped());
        } else {
          _historicalEnsureVisibleTimer?.cancel();
          _historicalEnsureVisibleTimer = Timer(const Duration(milliseconds: 250), () {
            _historicalEnsureVisibleTimer = null;
            if (!mounted || gen != _programmaticScrollGen) return;
            nudgeIntoViewIfClipped();
          });
        }
        return true;

      case ThinkingViewportAction.anchorAfterCollapse:
        _historicalEnsureVisibleTimer?.cancel();
        _historicalEnsureVisibleTimer = null;
        _collapseSettleTimer?.cancel();
        _collapseSettleTimer = null;
        final anchorKey = notification.anchorKey;
        if (anchorKey == null ||
            !_scrollCtrl.hasClients ||
            _scrollCtrl.positions.length != 1) {
          return true;
        }
        final headerRo = anchorKey.currentContext?.findRenderObject();
        final stageRo = _chatStageKey.currentContext?.findRenderObject();
        if (headerRo is! RenderBox ||
            !headerRo.hasSize ||
            !headerRo.attached ||
            stageRo is! RenderBox ||
            !stageRo.hasSize ||
            !stageRo.attached) {
          return true;
        }
        final stageTop = stageRo.localToGlobal(Offset.zero).dy;
        final desiredGlobalY = stageTop + _lastListTopPad + 12.0;
        final preHeaderTopGlobal = headerRo.localToGlobal(Offset.zero).dy;
        if (preHeaderTopGlobal >= desiredGlobalY - 4.0) {
          return true;
        }
        final pos = _scrollCtrl.position;
        if (!pos.hasPixels || !pos.hasContentDimensions) return true;
        final wasPinnedStreaming = notification.isStreamingTurn && !_userScrolledAway;
        final reduceMotion = GrassBagMotion.reduceMotion(context);
        final dur = GrassBagMotion.duration(context, GrassBagMotion.disclosureDuration);
        final delta = preHeaderTopGlobal - desiredGlobalY;
        final target = (pos.pixels + delta).clamp(pos.minScrollExtent, pos.maxScrollExtent);
        final gen = ++_programmaticScrollGen;

        void finishCollapseAnchor() {
          if (_programmaticScrollGen == gen) {
            _isProgrammaticScroll = false;
            if (wasPinnedStreaming && !_userDraggingList) {
              _userScrolledAway = false;
              _syncStickToBottomLock();
            }
          }
        }

        void verifyPostSettle() {
          if (!mounted ||
              gen != _programmaticScrollGen ||
              _userDraggingList ||
              !_scrollCtrl.hasClients ||
              _scrollCtrl.positions.length != 1) {
            finishCollapseAnchor();
            return;
          }
          final postRo = anchorKey.currentContext?.findRenderObject();
          if (postRo is! RenderBox || !postRo.hasSize || !postRo.attached) {
            finishCollapseAnchor();
            return;
          }
          final livePos = _scrollCtrl.position;
          if (!livePos.hasPixels || !livePos.hasContentDimensions) {
            finishCollapseAnchor();
            return;
          }
          final postTop = postRo.localToGlobal(Offset.zero).dy;
          if (postTop < stageTop + 8.0 || postTop < desiredGlobalY - 24.0) {
            final fixTarget = (livePos.pixels + (postTop - desiredGlobalY))
                .clamp(livePos.minScrollExtent, livePos.maxScrollExtent);
            if ((fixTarget - livePos.pixels).abs() > 4.0) {
              if (reduceMotion) {
                _isProgrammaticScroll = true;
                try {
                  _scrollCtrl.jumpTo(fixTarget);
                } finally {
                  finishCollapseAnchor();
                }
              } else {
                _isProgrammaticScroll = true;
                unawaited(
                  _scrollCtrl
                      .animateTo(
                        fixTarget,
                        duration: const Duration(milliseconds: 120),
                        curve: Curves.easeOutCubic,
                      )
                      .whenComplete(finishCollapseAnchor),
                );
              }
              return;
            }
          }
          finishCollapseAnchor();
        }

        if ((target - pos.pixels).abs() <= 2.0) {
          WidgetsBinding.instance.addPostFrameCallback((_) => verifyPostSettle());
          return true;
        }
        if (reduceMotion || dur == Duration.zero) {
          _isProgrammaticScroll = true;
          try {
            _scrollCtrl.jumpTo(target);
          } finally {
            if (_programmaticScrollGen == gen) _isProgrammaticScroll = false;
          }
          WidgetsBinding.instance.addPostFrameCallback((_) => verifyPostSettle());
        } else {
          _isProgrammaticScroll = true;
          unawaited(
            _scrollCtrl
                .animateTo(
                  target,
                  duration: dur,
                  curve: Curves.easeOutCubic,
                )
                .whenComplete(() {
                  if (!mounted || gen != _programmaticScrollGen) return;
                  _collapseSettleTimer?.cancel();
                  _collapseSettleTimer = Timer(const Duration(milliseconds: 70), () {
                    _collapseSettleTimer = null;
                    verifyPostSettle();
                  });
                }),
          );
        }
        return true;
    }
  }

  /// Keeps floating scroll-to-bottom pill accurate & wakes continuous chase whenever
  /// content height grows during streaming/typewriter catch-up or action-strip reveal.
  bool _handleScrollMetricsNotification(ScrollMetricsNotification notification) {
    if (notification.depth != 0 || notification.metrics.axis != Axis.vertical) return false;
    _updateScrollEdgeProgress(notification.metrics);
    final maxExtent = notification.metrics.maxScrollExtent;
    final pixels = notification.metrics.pixels;
    final distFromBottom = (maxExtent - pixels).clamp(0.0, double.infinity);
    _lastMaxScrollExtent = maxExtent;

    if (!_userScrolledAway &&
        !_userDraggingList &&
        !_selectionAutoScrolling &&
        !_isProgrammaticScroll &&
        _scrollCtrl.stickToBottom &&
        distFromBottom > 1.5) {
      _ensureStreamChaseRunning();
    }

    final isPinned = !_userScrolledAway && _scrollCtrl.stickToBottom;
    final activelyChasing = _streamChaseTicker?.isActive == true;
    final hasLiveOrNewBelow = _hasNewBelowNotifier.value || ref.read(appProvider).isStreaming;
    final showThreshold = (hasLiveOrNewBelow && _userScrolledAway) ? 56.0 : 120.0;
    final shouldShowBtn = distFromBottom > showThreshold &&
        !_isProgrammaticScroll &&
        (!isPinned || (!activelyChasing && distFromBottom > 120.0));
    if (shouldShowBtn != _showScrollToBottomNotifier.value) {
      _showScrollToBottomNotifier.value = shouldShowBtn;
    }
    _updateVisibleTurnIndex(notification.metrics);
    return false;
  }

  void _jumpBackToBottom() {
    _scrollCtrl.cancelMomentumAndHold();
    _userScrolledAway = false;
    _upwardScrollAccum = 0.0;
    final snap = ref.read(appProvider);
    if (snap.activeSessionId != null) {
      ref.read(appProvider.notifier).clearSessionScrollAnchor(
            snap.activeHostId,
            snap.activeSessionId!,
          );
    }
    if (_showScrollToBottomNotifier.value) {
      _showScrollToBottomNotifier.value = false;
    }
    if (_hasNewBelowNotifier.value) {
      _hasNewBelowNotifier.value = false;
    }
    _armStreamBottomPin(settleWindowMs: 280);
    _performScrollToBottom(animated: true, durationMs: 240);
  }

  void _refreshScrollToBottomVisibility() {
    if (!mounted || !_scrollCtrl.hasClients || _scrollCtrl.positions.length != 1) return;
    final pos = _scrollCtrl.position;
    final distFromBottom = (pos.maxScrollExtent - pos.pixels).clamp(0.0, double.infinity);
    final isPinned = !_userScrolledAway && _scrollCtrl.stickToBottom;
    final activelyChasing = _streamChaseTicker?.isActive == true;
    final hasLiveOrNewBelow = _hasNewBelowNotifier.value || ref.read(appProvider).isStreaming;
    final showThreshold = (hasLiveOrNewBelow && _userScrolledAway) ? 56.0 : 120.0;
    final shouldShowBtn = distFromBottom > showThreshold &&
        !_isProgrammaticScroll &&
        (!isPinned || (!activelyChasing && distFromBottom > 120.0));
    if (shouldShowBtn != _showScrollToBottomNotifier.value) {
      _showScrollToBottomNotifier.value = shouldShowBtn;
    }
  }

  void _onEmptySuggestionTap(String prompt) {
    final s = ref.read(appProvider);
    // Double-tap guard: ignore second tap once the first prompt has already transitioned off empty state.
    if (!s.isEmptyChat || s.isStreaming) return;
    final ctrl = ref.read(appProvider.notifier);
    final kernelName = s.kernel.descriptor.effectiveShortName;
    if (GrassBagNativeBridge.instance.supportsMobileContainer &&
        s.activeHost.isLocal &&
        !s.isDshConnected &&
        !s.nativeRuntimeStatus.engineRunning) {
      _prefillComposer(prompt);
      if (!s.nativeStatusHydrated ||
          s.nativeRuntimeStatus.engineState == 'starting' ||
          (s.runtimeProgressPct > 0 && s.runtimeProgressPct < 100)) {
        ctrl.showToast('本机 $kernelName 引擎正在启动中，已为你填入输入框…', tone: ToastTone.info);
        return;
      }
      if (!s.nativeRuntimeStatus.initialized) {
        if (s.nativeRuntimeStatus.hasBundledRuntimePayloads) {
          ctrl.showToast('正在一键部署本机运行环境，已为你填入输入框…', tone: ToastTone.info);
        }
        unawaited(
          triggerLocalRuntimeBootstrapWithGuard(
            context,
            ref,
            requireConfirmForRemote: true,
          ),
        );
      } else {
        ctrl.showToast('正在启动本机 $kernelName 引擎，已为你填入输入框…', tone: ToastTone.info);
        ctrl.restartLocalEngine();
      }
      return;
    }
    if (!s.activeHost.isLocal &&
        (s.activeHost.needsAuth || s.connectionPhase == ConnectionPhase.needsAuth)) {
      _prefillComposer(prompt);
      ctrl.showToast('已为你填入输入框，完成主机登录验证后即可发送', tone: ToastTone.info);
      return;
    }
    if (s.connectionPhase == ConnectionPhase.connecting ||
        s.connectionPhase == ConnectionPhase.reconnecting ||
        s.connectionPhase == ConnectionPhase.bootstrapping) {
      _prefillComposer(prompt);
      ctrl.showToast('正在连接主机，已为你填入输入框，连接就绪后直接发送即可', tone: ToastTone.info);
      return;
    }
    if (!s.isDshConnected) {
      _prefillComposer(prompt);
      ctrl.showToast('已为你填入输入框，连接主机后即可发送', tone: ToastTone.info);
      return;
    }
    if (s.hydratingDomains) {
      _prefillComposer(prompt);
      ctrl.showToast('正在同步模型与工作区列表，已为你填入输入框', tone: ToastTone.info);
      return;
    }
    if (s.isDshConnected &&
        s.connectionPhase == ConnectionPhase.connected &&
        !s.hasAvailableModels &&
        !s.hydratingDomains) {
      // Preserve the tapped suggestion in the composer so the user can edit it and sees what's needed.
      _prefillComposer(prompt);
      final accountName = s.kernel.descriptor.effectiveAccountDisplayName;
      ctrl.showToast('已为你填入输入框，请先登录 $accountName 或添加 API Key 模型渠道', tone: ToastTone.info);
      return;
    }
    // Always prefill the composer uniformly so the user can review prompt, active workspace,
    // and target host before deciding to send.
    _prefillComposer(prompt);
  }

  void _openTerminal() {
    _composerFocus.unfocus();
    Navigator.of(context).push(GrassBagAdaptivePageRoute<void>(builder: (_) => const TerminalPage()));
  }

  void _openWebUi() {
    _composerFocus.unfocus();
    Navigator.of(context).push(GrassBagAdaptivePageRoute<void>(builder: (_) => const OfficialWebPage()));
  }

  void _openSettings({
    SettingsSection? initialSection,
    String? hostDetailId,
  }) {
    _composerFocus.unfocus();
    Navigator.of(context).push(
      GrassBagAdaptivePageRoute<void>(
        builder: (_) => SettingsPage(
          initialSection: initialSection,
          initialHostDetailId: hostDetailId,
          onOpenWebUi: _openWebUi,
        ),
      ),
    );
  }

  void _openSessionDetail() => _openSessionDetailAtTab();

  void _openSessionDetailAtTab([int? initialTab]) {
    _dismissKeyboardAndPopovers();
    final effectiveTab = initialTab ?? ref.read(appProvider).requestedWorkbenchTab ?? 0;
    if (_isTablet(context)) {
      final ctrl = ref.read(appProvider.notifier);
      final canDualPane = MediaQuery.sizeOf(context).width >= 1080;
      if (!canDualPane && ref.read(appProvider).tabletSidebarOpen) {
        ctrl.setTabletSidebarOpen(false);
      }
      if (initialTab != null) {
        ctrl.requestOpenWorkbenchTab(initialTab, ensureTabletOpen: true);
      } else {
        ctrl.setTabletWorkbenchOpen(true);
      }
      return;
    }
    Navigator.of(context).push(
      GrassBagAdaptivePageRoute<void>(
        builder: (_) => SessionDetailContent(
          isTabletPane: false,
          initialTab: effectiveTab,
          onOpenTerminal: _openTerminal,
          onOpenWebUi: _openWebUi,
          onJumpToTurn: _jumpToTurnById,
          onOpenHostDetail: (id) {
            Navigator.of(context).pushReplacement(
              GrassBagAdaptivePageRoute<void>(
                builder: (_) => SettingsPage(
                  initialSection: SettingsSection.hosts,
                  initialHostDetailId: id,
                  onOpenWebUi: _openWebUi,
                ),
              ),
            );
          },
        ),
      ),
    );
  }

  void _openCommandPalette() {
    _dismissKeyboardAndPopovers();
    final ctrl = CommandPaletteControllerScope.maybeOf(context) ??
        CommandPaletteController.instance;
    ctrl.open();
  }

  LiquidGlassSettings? _topChromeGlassOverride(
    BuildContext context,
    GrassBagTokens t,
    GrassBagGlassTier tier,
  ) {
    final eff = resolveEffectiveGlassTier(context, tier);
    if (eff == GrassBagGlassTier.solid ||
        GrassBagGlassConfig.useKyantLiquidEngine ||
        GrassBagGlassConfig.supportsNativeShaderBackdrop) {
      return null;
    }
    final base = GrassBagGlassConfig.navBarSettings(
      t,
      eff,
      opticalStrength: resolveAmbientGlassOpticalStrength(context),
    );
    return base.copyWith(
      glassColor: t.isDark
          ? Color.lerp(t.cardSolid, const Color(0xFF101929), 0.25)!
              .withValues(alpha: 0.44)
          : Colors.white.withValues(alpha: 0.62),
      blur: 1.85,
      frost: 12.0,
      frostOpacity: t.isDark ? 0.66 : 0.62,
      shadow: const [],
    );
  }

  void _openAllFeatures() {
    _dismissKeyboardAndPopovers();
    Navigator.of(context).push(
      GrassBagAdaptivePageRoute<void>(
        builder: (featCtx) => AllFeaturesPage(
          onOpenTerminal: () {
            Navigator.of(featCtx).pop();
            _openTerminal();
          },
          onOpenSessionDetail: () {
            Navigator.of(featCtx).pop();
            _openSessionDetail();
          },
          onOpenHosts: () {
            Navigator.of(featCtx).pop();
            _openSettings(initialSection: SettingsSection.hosts);
          },
          onOpenPlugins: () => Navigator.of(featCtx).pushReplacement(
            GrassBagAdaptivePageRoute<void>(builder: (_) => const PluginsCenterPage()),
          ),
          onOpenPhoneControl: () {
            Navigator.of(featCtx).pop();
            _openSettings(initialSection: SettingsSection.phone);
          },
          onOpenWebUi: () {
            Navigator.of(featCtx).pop();
            _openWebUi();
          },
          onOpenSubagents: () => Navigator.of(featCtx).pushReplacement(
            GrassBagAdaptivePageRoute<void>(builder: (_) => const SubagentsPage()),
          ),
          onOpenSchedules: () => Navigator.of(featCtx).pushReplacement(
            GrassBagAdaptivePageRoute<void>(builder: (_) => const SchedulesPage()),
          ),
          onOpenJobs: () {
            if (_jobsRouteOpen) {
              Navigator.of(featCtx).pop();
              return;
            }
            _jobsRouteOpen = true;
            try {
              unawaited(
                Navigator.of(featCtx)
                    .pushReplacement(
                      GrassBagAdaptivePageRoute<void>(builder: (_) => const JobsPage()),
                    )
                    .whenComplete(() {
                      _jobsRouteOpen = false;
                    }),
              );
            } catch (_) {
              _jobsRouteOpen = false;
              rethrow;
            }
          },
          onOpenSdui: () => Navigator.of(featCtx).pushReplacement(
            GrassBagAdaptivePageRoute<void>(builder: (_) => const SduiExtensionsPage()),
          ),
        ),
      ),
    );
  }

  void _requestStartNewChat({
    String? workspace,
    bool enablePlanMode = false,
  }) {
    final snap = ref.read(appProvider);
    final ctrl = ref.read(appProvider.notifier);
    if (snap.isTemporaryChat && !snap.isEmptyChat) {
      unawaited(() async {
        final ok = await showGrassBagConfirmDialog(
          context,
          title: '退出并新建对话？',
          message: '退出时清理聊天、附件和临时工作区。原件不删，工作区外的修改不撤回。',
          confirmLabel: '退出并新建',
          isDestructive: true,
        );
        if (ok != true || !mounted) return;
        ctrl.startNewChat(workspace: workspace);
        if (enablePlanMode) {
          unawaited(ctrl.setPlanMode(true));
        }
      }());
      return;
    }
    ctrl.startNewChat(workspace: workspace);
    if (enablePlanMode) {
      unawaited(ctrl.setPlanMode(true));
    }
  }

  GrassBagLongPressMenuSpec? _buildDrawerLongPressMenu(BuildContext context) {
    final appState = ref.read(appProvider);
    final ctrl = ref.read(appProvider.notifier);
    final t = GrassBagTokens.of(context);
    final candidates = appState.sessions
        .where((s) => !s.archived && s.id != appState.activeSessionId)
        .toList(growable: false)
      ..sort((a, b) {
        final aUrgent = (a.pendingApproval ? 2 : 0) + (a.running ? 1 : 0);
        final bUrgent = (b.pendingApproval ? 2 : 0) + (b.running ? 1 : 0);
        if (aUrgent != bUrgent) return bUrgent - aUrgent;
        return (b.updatedAt ?? 0).compareTo(a.updatedAt ?? 0);
      });
    final topSessions = candidates.take(5).toList(growable: false);
    final isTab = _isTablet(context);
    final canDualPane = MediaQuery.sizeOf(context).width >= 1080;
    return GrassBagLongPressMenuSpec(
      headerTitle: '快捷切换对话',
      menuWidth: 248.0,
      preferAbove: false,
      items: [
        for (final s in topSessions)
          GrassBagContextMenuItem(
            label: s.title,
            icon: s.pendingApproval
                ? CupertinoIcons.exclamationmark_shield_fill
                : (s.running ? CupertinoIcons.bolt_fill : CupertinoIcons.chat_bubble_2),
            accentColor: s.pendingApproval ? t.warn : (s.running ? t.primary : null),
            badge: s.pendingApproval ? '待确认' : (s.running ? '生成中' : null),
            onTap: () {
              _dismissKeyboardAndPopovers();
              ctrl.selectSession(s.id);
            },
          ),
        GrassBagContextMenuItem(
          label: '打开全部会话列表',
          icon: CupertinoIcons.sidebar_left,
          dividerBefore: topSessions.isNotEmpty,
          onTap: () {
            _dismissKeyboardAndPopovers();
            if (isTab) {
              if (!canDualPane && appState.tabletWorkbenchOpen) {
                ctrl.setTabletWorkbenchOpen(false);
              }
              ctrl.setTabletSidebarOpen(true);
            } else {
              _openPhoneDrawer();
            }
          },
        ),
      ],
    );
  }

  GrassBagLongPressMenuSpec _buildWorkbenchLongPressMenu(BuildContext context) {
    final appState = ref.read(appProvider);
    final diffCnt = appState.workspaceDiffs.length;
    final subCnt =
        appState.subagents.where((a) => a.status.toLowerCase() == 'running').length;
    return GrassBagLongPressMenuSpec(
      headerTitle: '工作台直达',
      menuWidth: 224.0,
      preferAbove: false,
      items: [
        GrassBagContextMenuItem(
          label: '工作区文件',
          icon: CupertinoIcons.folder,
          onTap: () => _openSessionDetailAtTab(0),
        ),
        GrassBagContextMenuItem(
          label: 'Git 改动',
          icon: CupertinoIcons.arrow_branch,
          badge: diffCnt > 0 ? '$diffCnt' : null,
          onTap: () => _openSessionDetailAtTab(1),
        ),
        GrassBagContextMenuItem(
          label: '终端与后台任务',
          icon: CupertinoIcons.chevron_left_slash_chevron_right,
          onTap: () => _openSessionDetailAtTab(2),
        ),
        GrassBagContextMenuItem(
          label: '目标与待办进度',
          icon: CupertinoIcons.checkmark_circle,
          onTap: () => _openSessionDetailAtTab(3),
        ),
        GrassBagContextMenuItem(
          label: '轨迹与生成速度',
          icon: CupertinoIcons.speedometer,
          onTap: () => _openSessionDetailAtTab(4),
        ),
        GrassBagContextMenuItem(
          label: '子代理',
          icon: CupertinoIcons.person_2,
          badge: subCnt > 0 ? '$subCnt 运行' : null,
          onTap: () => _openSessionDetailAtTab(5),
        ),
      ],
    );
  }

  GrassBagLongPressMenuSpec _buildNewChatLongPressMenu(BuildContext context) {
    final appState = ref.read(appProvider);
    final ctrl = ref.read(appProvider.notifier);
    final t = GrassBagTokens.of(context);
    final wsName = appState.activeWorkspaceDisplayName;
    final activeWsId = appState.activeWorkspace;

    final otherWorkspaces = appState.isTemporaryChat
        ? const <WorkspaceItem>[]
        : appState.workspaces
            .where((w) =>
                w.id != activeWsId &&
                w.name != activeWsId &&
                w.path != activeWsId &&
                w.name.trim().isNotEmpty)
            .take(3)
            .toList(growable: false);

    return GrassBagLongPressMenuSpec(
      headerTitle: '新建对话',
      headerSubtitle: appState.isTemporaryChat
          ? '临时聊天中'
          : (wsName.isNotEmpty ? '当前工作区 · $wsName' : null),
      menuWidth: 244.0,
      preferAbove: false,
      items: [
        GrassBagContextMenuItem(
          label: '空白新对话',
          icon: CupertinoIcons.square_pencil,
          accentColor: t.primary,
          onTap: () {
            _dismissKeyboardAndPopovers();
            _requestStartNewChat();
          },
        ),
        GrassBagContextMenuItem(
          label: '计划模式新对话',
          icon: CupertinoIcons.list_bullet_indent,
          accentColor: t.dusk,
          onTap: () {
            _dismissKeyboardAndPopovers();
            _requestStartNewChat(enablePlanMode: true);
          },
        ),
        GrassBagContextMenuItem(
          label: appState.isTemporaryChat ? '新建临时聊天' : '临时聊天',
          icon: CupertinoIcons.eye_slash_fill,
          accentColor: t.dusk,
          onTap: () {
            _dismissKeyboardAndPopovers();
            if (appState.isTemporaryChat && !appState.isEmptyChat) {
              ctrl.exitTemporaryChat(silent: true);
            }
            ctrl.startTemporaryChat();
          },
        ),
        if (!appState.isEmptyChat && !appState.isTemporaryChat)
          GrassBagContextMenuItem(
            label: '创建分支对话 (Fork)',
            icon: CupertinoIcons.arrow_branch,
            onTap: () {
              _dismissKeyboardAndPopovers();
              unawaited(ctrl.forkActiveSession());
            },
          ),
        for (var i = 0; i < otherWorkspaces.length; i++)
          GrassBagContextMenuItem(
            label: '在「${otherWorkspaces[i].name}」新建',
            icon: CupertinoIcons.folder,
            dividerBefore: i == 0,
            onTap: () {
              _dismissKeyboardAndPopovers();
              final w = otherWorkspaces[i];
              _requestStartNewChat(workspace: w.id.isNotEmpty ? w.id : w.name);
            },
          ),
        if (appState.isTemporaryChat)
          GrassBagContextMenuItem(
            label: '退出临时聊天',
            icon: CupertinoIcons.trash,
            destructive: true,
            dividerBefore: true,
            onTap: () {
              _dismissKeyboardAndPopovers();
              ctrl.exitTemporaryChat();
            },
          ),
      ],
    );
  }

  GrassBagLongPressMenuSpec? _buildTitlePillLongPressMenu(BuildContext context) {
    final appState = ref.read(appProvider);
    final ctrl = ref.read(appProvider.notifier);
    final t = GrassBagTokens.of(context);
    final host = appState.activeHost;

    // Empty chat -> instant iOS Liquid Glass Host Switcher!
    if (appState.isEmptyChat) {
      final hosts = appState.hosts;
      return GrassBagLongPressMenuSpec(
        headerTitle: '切换运行主机',
        headerSubtitle: host.isLocal
            ? (GrassBagNativeBridge.instance.isMacOsNative
                ? '当前：本机 Mac 环境'
                : '当前：本机运行环境')
            : '当前：${host.address}',
        menuWidth: 248.0,
        preferAbove: false,
        items: [
          for (final h in hosts.take(6))
            GrassBagContextMenuItem(
              label: h.name,
              icon: (h.isLocal && !GrassBagNativeBridge.instance.isMacOsNative)
                  ? CupertinoIcons.device_phone_portrait
                  : CupertinoIcons.desktopcomputer,
              selected: h.id == appState.activeHostId,
              accentColor: h.id == appState.activeHostId
                  ? t.primary
                  : (h.online ? t.ok : null),
              badge: h.id == appState.activeHostId
                  ? null
                  : (h.online ? '在线' : null),
              onTap: () {
                if (h.id != appState.activeHostId) {
                  unawaited(ctrl.switchHost(h.id));
                }
              },
            ),
          GrassBagContextMenuItem(
            label: '管理与添加主机…',
            icon: CupertinoIcons.slider_horizontal_3,
            dividerBefore: hosts.isNotEmpty,
            onTap: () => _openSettings(initialSection: SettingsSection.hosts),
          ),
        ],
      );
    }

    final active = appState.activeSession;
    final activeTitle = active?.title ?? '新对话';
    final isTab = _isTablet(context);
    final canDualPane = MediaQuery.sizeOf(context).width >= 1080;
    final wbOpen =
        appState.tabletWorkbenchOpen && (canDualPane || !appState.tabletSidebarOpen);
    final multiHost = !host.isLocal || appState.hosts.length > 1;

    return GrassBagLongPressMenuSpec(
      headerTitle: appState.isTemporaryChat ? '临时聊天' : activeTitle,
      headerSubtitle: appState.isTemporaryChat
          ? '不进 App 历史。主机或服务可能留存。'
          : (appState.activeWorkspaceDisplayName.isNotEmpty
              ? '${appState.activeWorkspaceDisplayName} · ${host.name}'
              : host.name),
      menuWidth: 256.0,
      preferAbove: false,
      quickActions: [
        GrassBagContextMenuQuickAction(
          label: '搜索',
          icon: CupertinoIcons.search,
          onTap: _openInChatSearch,
        ),
        GrassBagContextMenuQuickAction(
          label: '大纲',
          icon: CupertinoIcons.list_number,
          onTap: _showTurnOutlineSheet,
        ),
        if (!appState.isTemporaryChat)
          GrassBagContextMenuQuickAction(
            label: '分支',
            icon: CupertinoIcons.arrow_branch,
            onTap: () => unawaited(ctrl.forkActiveSession()),
          ),
        GrassBagContextMenuQuickAction(
          label: '终端',
          icon: CupertinoIcons.chevron_left_slash_chevron_right,
          onTap: _openTerminal,
        ),
      ],
      items: [
        if (isTab)
          GrassBagContextMenuItem(
            label: wbOpen ? '收起右侧工作台' : '展开右侧工作台',
            icon: CupertinoIcons.sidebar_right,
            selected: wbOpen,
            onTap: () {
              final nextOpen = !wbOpen;
              if (nextOpen && !canDualPane && ref.read(appProvider).tabletSidebarOpen) {
                ctrl.setTabletSidebarOpen(false);
              }
              ctrl.setTabletWorkbenchOpen(nextOpen);
            },
          )
        else
          GrassBagContextMenuItem(
            label: '对话详情与工作台',
            icon: CupertinoIcons.sidebar_right,
            onTap: _openSessionDetail,
          ),
        if (!appState.isTemporaryChat && active != null)
          GrassBagContextMenuItem(
            label: '重命名对话',
            icon: CupertinoIcons.pencil,
            onTap: () => showRenameSessionSheet(context, ref, active),
          ),
        if (appState.expandedStepIds.isNotEmpty ||
            appState.expandedTurnProcessIds.isNotEmpty ||
            !appState.autoFoldSteps)
          GrassBagContextMenuItem(
            label: '收起全部思考与过程',
            icon: CupertinoIcons.chevron_compact_up,
            onTap: () {
              ctrl.collapseAllTurnProcesses();
              ctrl.showToast('已收起全部思考与过程', tone: ToastTone.ok);
            },
          ),
        if (!appState.isTemporaryChat) ...[
          GrassBagContextMenuItem(
            label: '导出为 Markdown',
            icon: CupertinoIcons.share,
            dividerBefore: true,
            onTap: () => ctrl.exportActiveSession(),
          ),
          if (!host.directMode)
            GrassBagContextMenuItem(
              label: '导出完整会话 ZIP',
              icon: CupertinoIcons.archivebox,
              onTap: () => unawaited(ctrl.exportActiveSessionZip()),
            ),
        ],
        if (multiHost)
          GrassBagContextMenuItem(
            label: '切换主机 · ${host.name}',
            icon: CupertinoIcons.desktopcomputer,
            dividerBefore: true,
            onTap: () => showHostQuickSheet(
              context,
              ref,
              onOpenHostSettings: () => _openSettings(
                initialSection: SettingsSection.hosts,
              ),
            ),
          ),
        if (appState.isTemporaryChat)
          GrassBagContextMenuItem(
            label: '退出临时聊天',
            icon: CupertinoIcons.trash,
            destructive: true,
            dividerBefore: true,
            onTap: () {
              _dismissKeyboardAndPopovers();
              ctrl.exitTemporaryChat();
            },
          ),
      ],
    );
  }

  void _openSessionTitleAction() {
    final spec = _buildTitlePillLongPressMenu(context);
    if (spec == null) {
      _openSessionDetail();
      return;
    }
    final tier = ref.read(appProvider).glassTier;
    final media = MediaQuery.of(context);
    Rect? targetRect;
    var anchor = Offset(media.size.width * 0.5, media.viewPadding.top + 64);
    final pillRender = _titlePillKey.currentContext?.findRenderObject();
    if (pillRender is RenderBox && pillRender.hasSize && pillRender.attached) {
      final topLeft = pillRender.localToGlobal(Offset.zero);
      targetRect = topLeft & pillRender.size;
      anchor = Offset(
        topLeft.dx + pillRender.size.width * 0.5,
        topLeft.dy + pillRender.size.height + 8.0,
      );
    }
    unawaited(
      showGrassBagGlassContextMenu(
        context,
        tier: tier,
        targetRect: targetRect,
        globalAnchor: anchor,
        headerTitle: spec.headerTitle,
        headerSubtitle: spec.headerSubtitle,
        quickActions: spec.quickActions,
        menuWidth: spec.menuWidth,
        preferAbove: spec.preferAbove,
        items: spec.items,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    // Already on a fresh New Chat stage -> gently focus composer without erasing user's draft.
    // Wait until a closing phone drawer settles so IME never races the slide-out spring!
    ref.listen<int>(appProvider.select((s) => s.focusComposerSignal), (prev, next) {
      if (prev != null && next != prev) {
        if (_plusOpenNotifier.value) _plusOpenNotifier.value = false;
        _requestComposerFocus();
      }
    });

    void resetScrollAnchoring() {
      _resetOlderHistoryTrigger();
      _activeTypingCount = 0;
      _disarmStreamBottomPin();
      _clearHighlightedTurn();
      _lastMaxScrollExtent = 0.0;
      _upwardScrollAccum = 0.0;
      _animatedTurnIds.clear();
      _turnItemKeys.clear();
      _userScrolledAway = false;
      _userDraggingList = false;
      _clearThinkingViewportTimers();
      _scrollCtrl.allowImeAnchor = true;
      _scrollCtrl.clearPendingImeAnchor();
      if (_showScrollToBottomNotifier.value) {
        _showScrollToBottomNotifier.value = false;
      }
      if (_hasNewBelowNotifier.value) {
        _hasNewBelowNotifier.value = false;
      }
      if (_prependedOlderCountNotifier.value != 0) {
        _prependedOlderCountNotifier.value = 0;
      }
      if (_topScrollEdgeProgress.value != 0.0) {
        _topScrollEdgeProgress.value = 0.0;
      }
      if (_bottomScrollEdgeProgress.value != 0.0) {
        _bottomScrollEdgeProgress.value = 0.0;
      }
    }

    // Clear stale floating scroll-to-bottom pills & reset session scroll state on session switch
    // so returning to any conversation always lands cleanly at the latest message at the bottom!
    ref.listen<(String, String?)>(
      appProvider.select((s) => (s.activeHostId, s.activeSessionId)),
      (prev, next) {
        if (prev != null && (prev.$1 != next.$1 || prev.$2 != next.$2)) {
          _resetOlderHistoryTrigger();
          final isPendingPromotion = prev.$1 == next.$1 &&
              ((prev.$2 == null && next.$2 != null && next.$2!.startsWith('pending-session-')) ||
                  (prev.$2 != null &&
                      prev.$2!.startsWith('pending-session-') &&
                      next.$2 != null &&
                      !next.$2!.startsWith('pending-session-')));
          if (isPendingPromotion) {
            if (_streamStartedAt != null) {
              _streamStartedSessionKey = '${next.$1}::${next.$2}';
            }
          } else {
            if (prev.$2 != null && prev.$2!.isNotEmpty) {
              final ctrl = ref.read(appProvider.notifier);
              if (_userScrolledAway &&
                  _scrollCtrl.hasClients &&
                  _scrollCtrl.positions.length == 1) {
                final pos = _scrollCtrl.position;
                final distFromBottom =
                    (pos.maxScrollExtent - pos.pixels).clamp(0.0, double.infinity);
                if (distFromBottom > 48.0) {
                  ctrl.saveSessionScrollAnchor(
                    prev.$1,
                    prev.$2!,
                    pixels: pos.pixels,
                    turnId: _findCurrentlyVisibleTurnId(ref.read(appProvider).turns),
                  );
                } else {
                  ctrl.clearSessionScrollAnchor(prev.$1, prev.$2!);
                }
              } else {
                ctrl.clearSessionScrollAnchor(prev.$1, prev.$2!);
              }
            }
            _streamStartedAt = null;
            _streamStartedSessionKey = null;
            _lastAnchoredSessionKey = null;
            _activeTypingCount = 0;
            _clearThinkingViewportTimers();
            _disarmStreamBottomPin();
            _closeInChatSearch();
          }
          if (!isPendingPromotion && _editingContextNotifier.value != null) {
            _editingContextNotifier.value = null;
          }
          if (_showScrollToBottomNotifier.value) {
            _showScrollToBottomNotifier.value = false;
          }
          if (_hasNewBelowNotifier.value) {
            _hasNewBelowNotifier.value = false;
          }
          if (_prependedOlderCountNotifier.value != 0) {
            _prependedOlderCountNotifier.value = 0;
          }
        }
      },
    );

    // React to New Chat trigger -> reset scroll state & focus composer on desktop!
    // ChatComposerDock is the single owner of `_composerCtrl` draft sync (never clear saved drafts here!).
    ref.listen<int>(appProvider.select((s) => s.newChatSignal), (prev, next) {
      if (prev != null && next != prev) {
        _lastAnchoredSessionKey = null;
        resetScrollAnchoring();
        _closeInChatSearch();
        if (_plusOpenNotifier.value) _plusOpenNotifier.value = false;
        if (_editingContextNotifier.value != null) _editingContextNotifier.value = null;
        final isDesktop = kIsWeb ||
            defaultTargetPlatform == TargetPlatform.macOS ||
            defaultTargetPlatform == TargetPlatform.windows ||
            defaultTargetPlatform == TargetPlatform.linux;
        if (isDesktop) {
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (mounted) _composerFocus.requestFocus();
          });
        }
      }
    });

    // Reset turn anchor maps & prepended offset whenever sessionRenderGen bumps
    // (including severe memory-pressure history trimming).
    ref.listen<int>(appProvider.select((s) => s.sessionRenderGen), (prev, next) {
      if (prev != null && next != prev) {
        _resetOlderHistoryTrigger();
        _turnItemKeys.clear();
        _animatedTurnIds.clear();
        if (_prependedOlderCountNotifier.value != 0) {
          _prependedOlderCountNotifier.value = 0;
        }
      }
    });

    // React to active host switch -> purge cross-host turn/image caches & reset scroll state!
    ref.listen<String>(appProvider.select((s) => s.activeHostId), (prev, next) {
      if (prev != null && prev != next) {
        _lastAnchoredSessionKey = null;
        resetScrollAnchoring();
        _closeInChatSearch();
        clearTurnProcessCaches();
        if (_plusOpenNotifier.value) _plusOpenNotifier.value = false;
        if (_editingContextNotifier.value != null) _editingContextNotifier.value = null;
      }
    });

    ref.listen<int>(appProvider.select((s) => s.openJobsSignal), (prev, next) {
      if (prev != null && next != prev) {
        _openJobsPage();
      }
    });

    // Refresh active in-chat search hits via incremental cache + 250ms streaming throttle
    // without ever watching `s.turns` in `build()`!
    ref.listen<List<NormalizedTurn>>(appProvider.select((s) => s.turns), (prev, next) {
      if (!identical(prev, next)) {
        _scheduleInChatSearchRefreshForTurnsChange();
      }
    });

    // Landing priority on entering/returning to any conversation:
    //   branchAnchor > pendingSearchHighlightQuery > savedScrollAnchor > bottom
    ref.listen<int>(appProvider.select((s) => s.sessionJumpSignal), (prev, next) {
      if (prev != null && next != prev) {
        final s = ref.read(appProvider);
        final ctrl = ref.read(appProvider.notifier);
        final key = s.activeSessionId == null ? null : '${s.activeHostId}::${s.activeSessionId}';
        final isNewSessionOpen = key != _lastAnchoredSessionKey;
        final hasExplicitPendingJump = s.pendingBranchAnchorTurnIndex != null ||
            (s.pendingSearchHighlightQuery?.trim().isNotEmpty ?? false);
        if (!isNewSessionOpen && !hasExplicitPendingJump && (_userScrolledAway || _userDraggingList)) {
          // User already began manually scrolling while authoritative turns hydrated in background.
          return;
        }
        if (isNewSessionOpen) {
          resetScrollAnchoring();
          _lastAnchoredSessionKey = key;
        }
        // Priority 1: branchAnchor
        final branchAnchorIdx = s.turns.isNotEmpty
            ? ctrl.consumePendingBranchAnchorTurnIndex()
            : null;
        if (branchAnchorIdx != null && s.turns.isNotEmpty) {
          ctrl.consumePendingSearchHighlightQuery();
          final clampedIdx = branchAnchorIdx.clamp(0, s.turns.length - 1);
          final targetTurnId = s.turns[clampedIdx].turnId;
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (!mounted) return;
            _jumpToTurnById(targetTurnId, highlight: false);
          });
          return;
        }
        // Priority 2: pendingSearchHighlightQuery
        final pendingSearch = s.turns.isNotEmpty
            ? ctrl.consumePendingSearchHighlightQuery()
            : null;
        if (pendingSearch != null && s.turns.isNotEmpty) {
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (!mounted) return;
            _openInChatSearchWithQuery(pendingSearch);
          });
          return;
        }
        // Priority 3: savedScrollAnchor (only when returning to a session scrolled away from bottom)
        final savedAnchor =
            (isNewSessionOpen && s.activeSessionId != null && s.turns.isNotEmpty)
                ? ctrl.savedScrollAnchorFor(s.activeHostId, s.activeSessionId!)
                : null;
        if (savedAnchor != null) {
          _userScrolledAway = true;
          _scrollCtrl.allowImeAnchor = false;
          _disarmStreamBottomPin();
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (!mounted) return;
            _restoreSavedScrollAnchor(savedAnchor);
          });
          return;
        }
        // Priority 4: bottom
        _scheduleScrollToBottom(animated: false, settle: false);
      }
    });

    // React to every newly sent prompt -> halt any upward fling inertia, glide ONCE smoothly
    // to the newly inserted turn, and hand off seamlessly to 0-frame lockstep bottom pinning!
    ref.listen<int>(appProvider.select((s) => s.scrollSignal), (prev, next) {
      if (prev != null && next != prev) {
        _scrollCtrl.cancelMomentumAndHold();
        _userScrolledAway = false;
        _upwardScrollAccum = 0.0;
        final snap = ref.read(appProvider);
        if (snap.activeSessionId != null) {
          ref.read(appProvider.notifier).clearSessionScrollAnchor(
                snap.activeHostId,
                snap.activeSessionId!,
              );
        }
        if (_showScrollToBottomNotifier.value) {
          _showScrollToBottomNotifier.value = false;
        }
        if (_hasNewBelowNotifier.value) {
          _hasNewBelowNotifier.value = false;
        }
        _armStreamBottomPin(settleWindowMs: 260);
        // Defer one frame so `maxScrollExtent` reflects the newly mounted turn, then glide cleanly!
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!mounted || _userScrolledAway) return;
          _performScrollToBottom(animated: true, durationMs: 220);
        });
      }
    });

    // React to live streaming chunks -> keep 0-frame lockstep pin active if at bottom,
    // or gently surface `_hasNewBelowNotifier` ("有新回复") when the user scrolled up to read!
    ref.listen<int>(appProvider.select((s) => s.streamTick), (prev, next) {
      if (prev != null && next != prev && ref.read(appProvider).turns.isNotEmpty) {
        if (!_userScrolledAway) {
          _syncStickToBottomLock();
        } else {
          if (!_hasNewBelowNotifier.value) {
            _hasNewBelowNotifier.value = true;
          }
          _refreshScrollToBottomVisibility();
        }
      }
    });

    // When streaming starts/completes -> enable bottom pinning while live, and keep a 360ms
    // settle window after completion (extended further while typewriter catch-up finishes)
    // so final lines & `_ReplyActionStripReveal` never get clipped behind the composer!
    ref.listen<bool>(appProvider.select((s) => s.isStreaming), (prev, next) {
      if (next == true) {
        if (prev != true) {
          final snap = ref.read(appProvider);
          _streamStartedAt = GrassBagShell.debugStreamClock();
          _streamStartedSessionKey = '${snap.activeHostId}::${snap.activeSessionId}';
        }
        if (!_userScrolledAway) {
          _armStreamBottomPin(settleWindowMs: 360);
        } else {
          _refreshScrollToBottomVisibility();
        }
      } else if (prev == true && next == false) {
        final snap = ref.read(appProvider);
        final curSessionKey = '${snap.activeHostId}::${snap.activeSessionId}';
        final startedAt = _streamStartedAt;
        final startedKey = _streamStartedSessionKey;
        _streamStartedAt = null;
        _streamStartedSessionKey = null;
        if (startedAt != null &&
            startedKey == curSessionKey &&
            snap.turns.isNotEmpty &&
            GrassBagShell.debugStreamClock().difference(startedAt) >
                _longReplyHapticThreshold) {
          GrassBagHaptics.confirm();
        }
        if (_inChatSearchOpen &&
            _inChatSearchQuery.trim().isNotEmpty &&
            !(_inChatSearchDebounceTimer?.isActive ?? false) &&
            (_inChatSearchThrottleTimer?.isActive ?? false)) {
          _inChatSearchThrottleTimer?.cancel();
          _inChatSearchThrottleTimer = null;
          _commitInChatSearchQuery(_inChatSearchQuery, preserveHighlighted: true);
        }
        if (!_userScrolledAway) {
          _armStreamBottomPin(settleWindowMs: 420);
          _handleLargeStreamGrowth();
        } else {
          if (!_hasNewBelowNotifier.value) {
            _hasNewBelowNotifier.value = true;
          }
          _refreshScrollToBottomVisibility();
        }
      }
    });

    // Open the unified "连接电脑" pairing sheet whenever a `grassbag://pair?...` deep link
    // arrives from the system camera or chat app, showing target computer details BEFORE connecting!
    ref.listen<String?>(appProvider.select((s) => s.pendingPairDeepLinkUri), (prev, next) {
      if (next != null && next.isNotEmpty && next != prev) {
        final uri = ref.read(appProvider.notifier).consumePendingPairDeepLink();
        if (uri != null && uri.isNotEmpty) {
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (!mounted) return;
            _dismissKeyboardAndPopovers();
            showPairComputerSheet(
              context,
              initialInput: uri,
              confirmBeforeConnect: true,
              onOpenHostSettings: () => _openSettings(initialSection: SettingsSection.hosts),
            );
          });
        }
      }
    });

    ref.listen<int>(appProvider.select((s) => s.pendingMiniAppImports.length), (prev, next) {
      if (next > 0 && !_reviewingMiniApp) {
        WidgetsBinding.instance.addPostFrameCallback((_) => unawaited(_reviewPendingMiniApps()));
        WidgetsBinding.instance.scheduleFrame();
      }
    });

    ref.listen<GbMiniAppPackage?>(appProvider.select((s) => s.pendingLaunchMiniApp), (prev, next) {
      if (next != null && next != prev) {
        final pending = ref.read(appProvider.notifier).consumePendingLaunchMiniAppWithMode();
        if (pending != null) {
          WidgetsBinding.instance.addPostFrameCallback((_) => _openQueuedMiniApp(pending));
        }
      }
    });

    // ULTRA-NARROW SHELL SELECTOR: GrassBagShell NEVER watches `s.turns` or `s.isStreaming`!
    // During an entire 2,000-token stream, GrassBagShell, Top Liquid Glass chrome,
    // ChatComposerDock, Sidebar, and collapsed Workbench experience ZERO rebuilds!
    final shellSlice = ref.watch(
      appProvider.select(
        (s) {
          final host = s.activeHost;
          final sess = s.activeSession;
          return (
            isEmptyChat: s.isEmptyChat,
            isTemporaryChat: s.isTemporaryChat,
            activeSessionId: s.activeSessionId,
            activeSessionTitle: s.isTemporaryChat
                ? '临时聊天'
                : (sess?.title ?? s.activeChildTitle ?? '新对话'),
            activeWorkspaceName: s.isTemporaryChat
                ? '临时工作区'
                : s.activeWorkspaceDisplayName,
            hasActiveSession: sess != null || s.activeSessionId != null,
            parentSessionId: s.parentSessionId,
            parentSessionTitle: s.parentSessionTitle,
            parentStackLen: s.parentSessionStack.length,
            rootSessionTitle:
                s.parentSessionStack.isNotEmpty ? s.parentSessionStack.first.title : null,
            hostId: host.id,
            hostName: host.name,
            hostAddress: host.address,
            hostIsLocal: host.isLocal,
            hostBridged: host.bridged,
            hostDirectMode: host.directMode,
            hostOnline: host.online,
            hostAllowBadCerts: host.allowBadCertificates,
            hostLastError: host.lastError,
            hostLastErrorCode: host.lastErrorCode,
            hostInstalling: host.installing,
            hostsCount: s.hosts.length,
            kernelShortName: s.kernel.descriptor.effectiveShortName,
            connectionPhase: s.connectionPhase,
            glassTier: GrassBagGlassConfig.applyThermalRelief(
              s.glassTier,
              levelOverride: s.effectiveThermalReliefLevel,
            ),
            tabletSidebarOpen: s.tabletSidebarOpen,
            tabletSidebarWidth: s.tabletSidebarWidth,
            tabletWorkbenchOpen: s.tabletWorkbenchOpen,
            tabletWorkbenchWidth: s.tabletWorkbenchWidth,
            nativeInitialized: s.nativeRuntimeStatus.initialized,
            nativeHasBundledPayloads: s.nativeRuntimeStatus.hasBundledRuntimePayloads,
            nativeDownloadSummary: s.nativeRuntimeStatus.runtimeDownloadSummary,
            nativeStatusHydrated: s.nativeStatusHydrated,
            nativeEngineState: s.nativeRuntimeStatus.engineState,
            localStep: AndroidRuntimeStep.read(s),
            runtimeProgressPct: s.runtimeProgressPct,
            runtimeProgressMsg: s.runtimeProgressMsg,
            showAppUpdateBanner: !GrassBagAppleNativeUi.isIosOrIpad && s.showAppUpdateBanner,
            appUpdateVersionName: s.appUpdateInfo?.versionName ?? '',
            phoneLiveActive: s.activeHost.isLocal && s.phoneLiveActive,
            emergencyStopped: s.activeHost.isLocal && s.emergencyStopped,
            hasActiveTakeover: s.pendingApprovalCommand != null ||
                s.activeQuestion != null ||
                s.activeCordisRequest != null,
          );
        },
      ),
    );
    final ctrl = ref.read(appProvider.notifier);
    final t = GrassBagTokens.of(context);
    final metrics = GbViewportMetrics.of(context);
    final isTab = metrics.showDockedSidebar;
    // CRITICAL 120FPS OPTIMIZATION: Never subscribe GrassBagShell to viewInsets OR paddingOf!
    // `viewPaddingOf` stays constant while the soft keyboard animates, preventing full-screen
    // rebuilds AND eliminating the 14-32px downward dip on gesture-nav phones!
    final screenSize = metrics.size;
    final screenH = screenSize.height;
    final viewPad = metrics.viewPadding;
    final topPad = metrics.effectiveTopInset;
    final headerTop = metrics.headerTopOffset;
    final botPad = viewPad.bottom;
    final leftSafePad = viewPad.left;
    final rightSafePad = viewPad.right;
    final baseComposerBottom = botPad > 0 ? botPad + 8.0 : 14.0;
    final immersiveChrome = !shellSlice.isEmptyChat &&
        _usesAndroidImmersiveChat(context, shellSlice.glassTier);

    // On tablet & macOS with left sidebar expanded: hide center title pill ONLY on empty New Chat;
    // on active conversations, show the clean floating conversation title pill so desktop
    // chats stay clearly anchored like Claude Desktop & Cursor!
    // Dual-pane (Sidebar + Chat + Workbench) requires `>= 1140pt` via `GbViewportMetrics` so the
    // center chat stage and composer NEVER squish into a narrow strip!
    final canDualPane = metrics.canShowDualPanes;
    final preferredSidebarWidth = (canDualPane &&
            (shellSlice.tabletSidebarWidth - 280.0).abs() < 0.5)
        ? 292.0
        : shellSlice.tabletSidebarWidth;
    final effectiveSidebarWidth = metrics.resolveSidebarWidth(preferredSidebarWidth);
    final effectiveWorkbenchWidth = metrics.resolveWorkbenchWidth(
      shellSlice.tabletWorkbenchWidth,
      sidebarOpen: shellSlice.tabletSidebarOpen,
    );
    final effectiveTabWorkbenchOpen =
        shellSlice.tabletWorkbenchOpen && (canDualPane || !shellSlice.tabletSidebarOpen);
    if (isTab && !canDualPane && shellSlice.tabletSidebarOpen && shellSlice.tabletWorkbenchOpen) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && ref.read(appProvider).tabletWorkbenchOpen) {
          ref.read(appProvider.notifier).setTabletWorkbenchOpen(false);
        }
      });
    }
    final hideCenterTitle = isTab && shellSlice.tabletSidebarOpen && shellSlice.isEmptyChat;
    // On Tablet/Pad, the top-left `sidebar.left` button (+ New Chat when collapsed) is
    // permanently anchored at screen top-left above the split Row so it NEVER jumps when
    // toggling the sidebar; on Phone, `showTopLeftBtn` remains inside `chatStage`.
    final showTopLeftBtn = !isTab;
    final showTopRightBtn = !isTab || !effectiveTabWorkbenchOpen;
    final chatLeftSafePad = (isTab && shellSlice.tabletSidebarOpen) ? 0.0 : leftSafePad;

    final remoteUsable = shellSlice.hostOnline && (shellSlice.hostBridged || shellSlice.hostDirectMode);
    final isHostTransientConnecting = shellSlice.connectionPhase == ConnectionPhase.connecting ||
        shellSlice.connectionPhase == ConnectionPhase.reconnecting ||
        shellSlice.connectionPhase == ConnectionPhase.bootstrapping;
    // Empty chat renders `_RemoteEmptyStatusBanner` inline inside `ChatEmptyState` — avoid duplicate banners!
    final showRemoteBasicBanner = !shellSlice.isEmptyChat &&
        !shellSlice.hostIsLocal &&
        !remoteUsable &&
        !isHostTransientConnecting;
    final showLocalDesktopErrorBanner = !shellSlice.isEmptyChat &&
        !GrassBagNativeBridge.instance.supportsMobileContainer &&
        shellSlice.hostIsLocal &&
        shellSlice.connectionPhase == ConnectionPhase.error;
    // Empty chat already renders `_LocalRuntimeBanner` inside `ChatEmptyState` — avoid duplicate banners!
    final localStep = shellSlice.localStep;
    final showLocalAndroidBanner = !shellSlice.isEmptyChat &&
        localStep != null &&
        localStep != AndroidRuntimeStep.checking &&
        localStep != AndroidRuntimeStep.connecting;
    final hostHealthy = shellSlice.hostIsLocal
        ? (GrassBagNativeBridge.instance.supportsMobileContainer
            ? (shellSlice.nativeEngineState == 'running' &&
                shellSlice.connectionPhase == ConnectionPhase.connected)
            : shellSlice.connectionPhase == ConnectionPhase.connected)
        : (remoteUsable && shellSlice.connectionPhase == ConnectionPhase.connected);
    final hostHasErr = shellSlice.connectionPhase == ConnectionPhase.error ||
        (shellSlice.hostIsLocal &&
            GrassBagNativeBridge.instance.supportsMobileContainer &&
            shellSlice.nativeEngineState == 'error');
    final hostNeedsAuth = shellSlice.connectionPhase == ConnectionPhase.needsAuth ||
        shellSlice.hostLastErrorCode == 'needs_auth' ||
        shellSlice.hostLastErrorCode == 'html_proxy';
    final hostIsConnecting = isHostTransientConnecting ||
        (shellSlice.hostIsLocal &&
            GrassBagNativeBridge.instance.supportsMobileContainer &&
            (!shellSlice.nativeStatusHydrated ||
                shellSlice.nativeEngineState == 'starting' ||
                (shellSlice.runtimeProgressPct > 0 && shellSlice.runtimeProgressPct < 100)));
    final hostDotColor = hostHealthy
        ? t.ok
        : (hostHasErr
            ? t.err
            : ((hostNeedsAuth || hostIsConnecting) ? t.primary : t.text3));
    // Show the low-priority floating app-update pill ONLY on the Empty Chat home stage so it
    // never clutters or overlaps user bubbles inside an active conversation (Settings badge &
    // sidebar still surface available updates cleanly).
    final showAppUpdatePill = shellSlice.isEmptyChat &&
        shellSlice.showAppUpdateBanner &&
        shellSlice.appUpdateVersionName.isNotEmpty &&
        !shellSlice.phoneLiveActive &&
        !showRemoteBasicBanner &&
        !showLocalAndroidBanner &&
        !showLocalDesktopErrorBanner;
    final baseListTopPad = headerTop + 72.0;
    final currentBannerH = _topBannerStackHeight.value;
    _lastListTopPad = baseListTopPad + (currentBannerH > 0.5 ? currentBannerH + 12.0 : 0.0);

    final chatStage = Stack(
      key: _chatStageKey,
      children: [
        // Isolated Chat Canvas wrapped in its own RepaintBoundary + dismiss-keyboard GestureDetector
        // so scrolling the chat list paints in ONE isolated GPU layer beneath floating Liquid Glass chrome!
        Positioned.fill(
          child: RepaintBoundary(
            child: GestureDetector(
              behavior: HitTestBehavior.translucent,
              onTap: _handleCanvasTap,
              child: GrassBagChatSearchScope(
                query: _inChatSearchOpen ? _inChatSearchQuery : '',
                activeTurnId: _highlightedTurnId,
                activeOccurrenceInTurn: _activeOccurrenceInTurn,
                child: NotificationListener<ThinkingViewportNotification>(
                  onNotification: _handleThinkingViewportNotification,
                  child: _ChatCanvasArea(
              scrollCtrl: _scrollCtrl,
              baseListTopPad: baseListTopPad,
              topBannerHeightNotifier: _topBannerStackHeight,
              onEffectiveTopPadChanged: (nextTopPad) {
                final delta = nextTopPad - _lastListTopPad;
                _lastListTopPad = nextTopPad;
                if (delta > 0.5) {
                  _lastMaxScrollExtent += delta;
                }
              },
              onUserUpwardWheel: () {
                if (_scrollCtrl.hasClients && _scrollCtrl.positions.length == 1) {
                  _scheduleOlderHistory(_scrollCtrl.position);
                }
                ++_programmaticScrollGen;
                _isProgrammaticScroll = false;
                if (!_userScrolledAway) {
                  _userScrolledAway = true;
                  _scrollCtrl.clearPendingImeAnchor();
                  _disarmStreamBottomPin();
                }
              },
              onSelectionChanged: (plainText) {
                _chatSelectedPlainText = plainText;
                final hasSel = plainText.isNotEmpty;
                if (_hasActiveChatSelectionNotifier.value != hasSel) {
                  _hasActiveChatSelectionNotifier.value = hasSel;
                }
              },
              hasActiveSelectionNotifier: _hasActiveChatSelectionNotifier,
              getSelectedPlainText: () => _chatSelectedPlainText,
              onSelectionAutoScrollActiveChanged: (active) {
                _selectionAutoScrolling = active;
                _syncStickToBottomLock();
              },
              onSelectionAutoScrollStep: (deltaPx) {
                if (deltaPx < -0.5) {
                  _userScrolledAway = true;
                  _disarmStreamBottomPin();
                }
              },
              screenH: screenH,
              topPad: topPad,
              baseComposerBottom: baseComposerBottom,
              composerHeightNotifier: _composerHeightNotifier,
              prependedOlderCountNotifier: _prependedOlderCountNotifier,
              olderHistoryNeedsRetry: _olderHistoryNeedsRetry,
              hideCenterTitle: hideCenterTitle,
              animatedTurnIds: _animatedTurnIds,
              onScrollNotification: _handleScrollNotification,
              onScrollMetricsNotification: _handleScrollMetricsNotification,
              onEmptyScrollMetrics: _updateScrollEdgeProgress,
              onLoadOlderTurns: _handleLoadOlderTurns,
              onEmptySuggestionTap: _onEmptySuggestionTap,
              onOpenModelSettings: () => _openSettings(initialSection: SettingsSection.model),
              onOpenHostSettings: () => _openSettings(
                initialSection: SettingsSection.hosts,
                hostDetailId: shellSlice.hostId,
              ),
              onOpenDiagnostics: () => _openSettings(initialSection: SettingsSection.diagnostics),
              onOpenTerminal: _openTerminal,
              onPrefillPrompt: _prefillComposer,
              onQuoteExcerpt: _quoteIntoComposer,
              onQuoteRichExcerpt: _quoteRichIntoComposer,
              onEditTurn: _startEditingTurn,
              onScrollTurnToTop: (turnId) => _jumpToTurnById(turnId, highlight: false),
              onTypingActiveChanged: _handleTypingActiveChanged,
              editingContextListenable: _editingContextNotifier,
              turnItemKeys: _turnItemKeys,
              highlightedTurnId: _highlightedTurnId,
              isSplashCovered: widget.isSplashCovered,
            ),
                ),
              ),
            ),
          ),
        ),

        // Left-edge swipe gesture zone on Phone placed BELOW floating Liquid Glass chrome:
        // uses a narrow `24dp` Apple HIG bezel capture strip so tapping/panning chat prose,
        // code blocks, and process headers at `x >= 24dp` is never stolen!
        if (!isTab && !GrassBagAppleNativeUi.isMacOs && !shellSlice.hasActiveTakeover)
          ValueListenableBuilder<double>(
            valueListenable: _composerHeightNotifier,
            builder: (_, compH, edgeChild) => Positioned(
              top: topPad + 72,
              bottom: baseComposerBottom + compH + 16.0,
              left: 0,
              width: 26,
              child: edgeChild!,
            ),
            child: RawGestureDetector(
              behavior: HitTestBehavior.translucent,
              gestures: <Type, GestureRecognizerFactory>{
                _RightOnlyHorizontalDragGestureRecognizer:
                    GestureRecognizerFactoryWithHandlers<
                        _RightOnlyHorizontalDragGestureRecognizer>(
                  () => _RightOnlyHorizontalDragGestureRecognizer(),
                  (_RightOnlyHorizontalDragGestureRecognizer instance) {
                    var crossedOpenThreshold = false;
                    instance
                      ..onStart = (_) {
                        crossedOpenThreshold = false;
                        if (!_phoneDrawerMountedNotifier.value) {
                          _phoneDrawerPrewarmTimer?.cancel();
                          _phoneDrawerMountedNotifier.value = true;
                        }
                        _beginPhoneDrawerDrag();
                        _drawerEdgeDragDismissed = false;
                      }
                      ..onUpdate = (d) {
                        final drawerW = math.min(
                          _phoneDrawerWidth,
                          math.max(220.0, screenSize.width - 48.0),
                        );
                        final rawDelta = d.delta.dx / drawerW;
                        final cur = _drawerCtrl.value;
                        final next = (cur >= 1.0 && rawDelta > 0)
                            ? (cur + rawDelta * 0.18).clamp(0.0, 1.05)
                            : (cur + rawDelta).clamp(0.0, 1.05);
                        if (!_drawerEdgeDragDismissed && d.delta.dx > 0 && next > 0.16) {
                          _drawerEdgeDragDismissed = true;
                          _dismissKeyboardAndPopovers();
                        }
                        final pastOpen = next > 0.35;
                        if (pastOpen && !crossedOpenThreshold) {
                          crossedOpenThreshold = true;
                          GrassBagHaptics.selection();
                        } else if (!pastOpen && crossedOpenThreshold) {
                          crossedOpenThreshold = false;
                        }
                        _drawerCtrl.value = next;
                      }
                      ..onEnd = (d) {
                        _drawerEdgeDragDismissed = false;
                        final drawerW = math.min(
                          _phoneDrawerWidth,
                          math.max(220.0, screenSize.width - 48.0),
                        );
                        final v = d.velocity.pixelsPerSecond.dx / drawerW;
                        final open = v > 0.55 || (_drawerCtrl.value > 0.35 && v > -0.4);
                        _animateDrawerTo(
                          open ? 1.0 : 0.0,
                          velocity: v,
                          haptic: open && !crossedOpenThreshold,
                        );
                      }
                      ..onCancel = () {
                        _drawerEdgeDragDismissed = false;
                        _animateDrawerTo(_drawerCtrl.value > 0.5 ? 1.0 : 0.0);
                      };
                  },
                ),
              },
            ),
          ),

          // Floating Liquid Glass Chrome Layer wrapped in ONE GlassBackdropGroup
          Positioned.fill(
            child: GlassBackdropGroup(
              child: Stack(
                children: [
                  // Apple HIG `.scrollEdgeEffectStyle(.soft)` top edge dissolve coupled to scroll
                  // progress: whisper-light at rest / empty chat, smoothly deepening when content
                  // scrolls beneath the floating Liquid Glass header & active status banners!
                  Positioned(
                    top: 0,
                    left: 0,
                    right: 0,
                    // Apple UIScrollEdgeEffect.Style.soft + UiUi ScrollEdgeEffectView:
                    // - On Android phone, keep exact GrassBagCanvasStatusDissolve under OS glyphs
                    //   and softly layer scroll-coupled feathering ONLY when content scrolls under
                    //   the floating header (0.0 at rest / Home Layout E pure gallery!).
                    // - On tablet/iOS/macOS, route cleanly through GrassBagScrollEdgeMist(.soft).
                    child: ValueListenableBuilder<double>(
                      valueListenable: _topBannerStackHeight,
                      builder: (_, bannerH, __) {
                        final mist = GrassBagScrollEdgeMist(
                          tier: shellSlice.glassTier,
                          topPad: topPad,
                          extraHeight: bannerH > 0.5 ? bannerH + 10.0 : 0.0,
                          scrollProgress: 0.0,
                          scrollProgressListenable: _topScrollEdgeProgress,
                          protectStatusBar: immersiveChrome,
                        );
                        if (immersiveChrome && !isTab && topPad > 0.0) {
                          return Stack(
                            children: [
                              GrassBagCanvasStatusDissolve(statusInset: topPad),
                              ValueListenableBuilder<double>(
                                valueListenable: _topScrollEdgeProgress,
                                builder: (_, p, __) => p <= 0.001
                                    ? const SizedBox.shrink()
                                    : mist,
                              ),
                            ],
                          );
                        }
                        return mist;
                      },
                    ),
                  ),
                  // Smooth bottom progressive edge feather behind the composer coupled to
                  // scroll depth, live composer height, AND soft keyboard insets!
                  Positioned(
                    bottom: 0,
                    left: 0,
                    right: 0,
                    child: _KeyboardAwareBottomScrim(
                      tier: shellSlice.glassTier,
                      baseComposerBottom: baseComposerBottom,
                      composerHeightNotifier: _composerHeightNotifier,
                      scrollProgressListenable: _bottomScrollEdgeProgress,
                      protectSystemEdgeOnly: immersiveChrome,
                    ),
                  ),
                  // Transparent outside-tap barrier positioned BELOW floating top chrome & Phone-Control
                  // "急停" banner so tapping header buttons or emergency stop ALWAYS works on 1st tap,
                  // while tapping the chat canvas dismisses '+' deck or '/'/'@'/Steer-Queue cleanly!
                  ValueListenableBuilder<bool>(
                    valueListenable: _plusOpenNotifier,
                    builder: (_, isPlusOpen, __) {
                      return ValueListenableBuilder<bool>(
                        valueListenable: _suggestionsOpenNotifier,
                        builder: (_, isSuggOpen, __) {
                          if (!isPlusOpen && !isSuggOpen) return const SizedBox.shrink();
                          return Positioned.fill(
                            child: GestureDetector(
                              // Translucent + onTap-only so vertical chat drags pass straight through
                              // to the CustomScrollView (which also dismisses popovers via ScrollStartNotification)
                              // instead of stealing the first scroll gesture!
                              behavior: HitTestBehavior.translucent,
                              onTap: () {
                                if (isPlusOpen) _plusOpenNotifier.value = false;
                                if (isSuggOpen) _suggestionsOpenNotifier.value = false;
                              },
                              child: const SizedBox.expand(),
                            ),
                          );
                        },
                      );
                    },
                  ),
                  if (GrassBagAppleNativeUi.isMacOs)
                    const Positioned(
                      top: 0,
                      left: 0,
                      right: 0,
                      child: GbMacTitlebarStrip(height: 28),
                    ),
                  // Symmetrical Floating Liquid Glass Top Chrome
                  // Batched into ONE AdaptiveLiquidGlassLayer (useOwnLayer: false -> 1 GPU pass!)
                  // with ZERO FadeTransition wrappers so GlassBackdropGroup sharing stays 100% active!
                  ValueListenableBuilder<bool>(
                    valueListenable: GrassBagAppleNativeUi.macWindowFullScreen,
                    builder: (_, isMacFull, __) {
                      final barMetrics = GbViewportMetrics.of(
                        context,
                        isMacFullScreenOverride: isMacFull,
                      );
                      return Positioned(
                    top: barMetrics.headerTopOffset,
                    left: 12 + chatLeftSafePad,
                    right: 12 + rightSafePad,
                    child: SizedBox(
                      height: 44,
                      child: GrassBagGlassBarLayer(
                        tier: shellSlice.glassTier,
                        settingsOverride: _topChromeGlassOverride(
                          context,
                          t,
                          shellSlice.glassTier,
                        ),
                        child: LayoutBuilder(
                          builder: (_, barBox) {
                            // Exact Apple iOS NavigationBar symmetric Stack geometry:
                            // Left & right chrome buttons sit pinned at 0..leftChromeW and
                            // rightChromeW..end, while the center title slot uses symmetric
                            // `left: sideClearance, right: sideClearance` so the title pill's
                            // horizontal midpoint is mathematically locked to `barWidth / 2.0`
                            // across EVERY phone, split-screen, tablet, and desktop state!
                            final showPhoneWorkbenchBtn = !isTab &&
                                !shellSlice.isEmptyChat &&
                                barBox.maxWidth >= 280.0;
                            final leftChromeW = isTab
                                ? (shellSlice.tabletSidebarOpen ? 0.0 : 106.0)
                                : (showTopLeftBtn ? 52.0 : 0.0);
                            final rightChromeW = showTopRightBtn
                                ? (isTab
                                    ? 52.0
                                    : (showPhoneWorkbenchBtn ? 104.0 : 52.0))
                                : 0.0;
                            final sideClearance = math.max(leftChromeW, rightChromeW);
                            // Do not squeeze a title, live status and disclosure
                            // onto the same line between the symmetric controls.
                            final showStackedHeader = !shellSlice.isEmptyChat &&
                                (barBox.maxWidth - 2 * sideClearance < 150 ||
                                    shellSlice.activeWorkspaceName.isNotEmpty ||
                                    !shellSlice.hostIsLocal ||
                                    shellSlice.hostsCount > 1);
                            final showHostInSub =
                                !shellSlice.hostIsLocal || shellSlice.hostsCount > 1;
                            return Stack(
                              alignment: Alignment.center,
                              children: [
                                if (!hideCenterTitle)
                                  Positioned(
                                    top: 0,
                                    bottom: 0,
                                    left: sideClearance,
                                    right: sideClearance,
                                    child: Center(
                                      child: Builder(
                                        builder: (pillCtx) {
                                          final clampedTitleScaler =
                                              MediaQuery.textScalerOf(pillCtx)
                                                  .clamp(maxScaleFactor: 1.15);
                                          final pillContent = AnimatedSize(
                                            duration: widget.isSplashCovered
                                                ? const Duration(milliseconds: 1)
                                                : GrassBagMotion.duration(
                                                    context,
                                                    const Duration(milliseconds: 220),
                                                    reduced: const Duration(milliseconds: 1),
                                                  ),
                                            curve: Curves.easeOutCubic,
                                            alignment: Alignment.center,
                                            child: AnimatedSwitcher(
                                              duration: widget.isSplashCovered
                                                  ? Duration.zero
                                                  : GrassBagMotion.duration(
                                                      context,
                                                      const Duration(milliseconds: 200),
                                                    ),
                                              switchInCurve:
                                                  GrassBagMotion.nonOverlappingInCurve,
                                              switchOutCurve:
                                                  GrassBagMotion.nonOverlappingOutCurve,
                                              child: showStackedHeader
                                                  ? Column(
                                                      key: ValueKey(
                                                        'stacked:${shellSlice.hostId}',
                                                      ),
                                                      mainAxisSize: MainAxisSize.min,
                                                      mainAxisAlignment: MainAxisAlignment.center,
                                                      crossAxisAlignment: CrossAxisAlignment.center,
                                                      children: [
                                                        Row(
                                                          mainAxisSize: MainAxisSize.min,
                                                          children: [
                                                            _HeaderStatusHaloDot(
                                                              size: 6.5,
                                                              color: shellSlice.isTemporaryChat
                                                                  ? t.dusk
                                                                  : hostDotColor,
                                                              pulsing: !hostHealthy &&
                                                                  !hostHasErr &&
                                                                  hostIsConnecting,
                                                              showHalo: hostHealthy ||
                                                                  shellSlice.isTemporaryChat,
                                                            ),
                                                            const SizedBox(width: 6.0),
                                                            if (shellSlice.isTemporaryChat) ...[
                                                              Icon(
                                                                CupertinoIcons.eye_slash_fill,
                                                                size: 13.0,
                                                                color: t.dusk,
                                                              ),
                                                              const SizedBox(width: 4),
                                                            ],
                                                            Flexible(
                                                              child: _AlphaFadeOverflowText(
                                                                shellSlice.activeSessionTitle,
                                                                textAlign: TextAlign.center,
                                                                textScaler: clampedTitleScaler,
                                                                style: TextStyle(
                                                                  fontSize: 13.5,
                                                                  fontWeight: FontWeight.w600,
                                                                  height: 1.12,
                                                                  letterSpacing: -0.25,
                                                                  color: t.text,
                                                                ),
                                                              ),
                                                            ),
                                                            if (shellSlice.hasActiveSession) ...[
                                                              const SizedBox(width: 4),
                                                              Icon(
                                                                CupertinoIcons.chevron_down,
                                                                size: 10.5,
                                                                color: t.text2,
                                                              ),
                                                            ],
                                                          ],
                                                        ),
                                                        const SizedBox(height: 1.5),
                                                        Row(
                                                          mainAxisSize: MainAxisSize.min,
                                                          children: [
                                                            Flexible(
                                                              child: _HeaderLiveSubtitle(
                                                                workspaceName:
                                                                    shellSlice.activeWorkspaceName,
                                                                fallbackHostName:
                                                                    shellSlice.hostName,
                                                                showHostName: showHostInSub,
                                                                hostIsLocal: shellSlice.hostIsLocal,
                                                                textScaler: clampedTitleScaler,
                                                              ),
                                                            ),
                                                          ],
                                                        ),
                                                      ],
                                                    )
                                                  : Row(
                                                      key: ValueKey(
                                                        shellSlice.isEmptyChat
                                                            ? 'host:${shellSlice.hostId}'
                                                            : 'session:${shellSlice.hostId}',
                                                      ),
                                                      mainAxisSize: MainAxisSize.min,
                                                      children: [
                                                        _HeaderStatusHaloDot(
                                                          size: 6.8,
                                                          color: shellSlice.isTemporaryChat
                                                              ? t.dusk
                                                              : hostDotColor,
                                                          pulsing: !hostHealthy &&
                                                              !hostHasErr &&
                                                              hostIsConnecting,
                                                          showHalo: hostHealthy ||
                                                              shellSlice.isTemporaryChat,
                                                        ),
                                                        const SizedBox(width: 6.0),
                                                        if (shellSlice.isTemporaryChat) ...[
                                                          Icon(
                                                            CupertinoIcons.eye_slash_fill,
                                                            size: 13.5,
                                                            color: t.dusk,
                                                          ),
                                                          const SizedBox(width: 4.5),
                                                        ],
                                                        Flexible(
                                                          child: _AlphaFadeOverflowText(
                                                            shellSlice.isEmptyChat
                                                                ? (shellSlice.isTemporaryChat
                                                                    ? '临时聊天 · ${shellSlice.hostName}'
                                                                    : shellSlice.hostName)
                                                                : shellSlice.activeSessionTitle,
                                                            textAlign: TextAlign.center,
                                                            textScaler: clampedTitleScaler,
                                                            style: TextStyle(
                                                              fontSize: 14.5,
                                                              fontWeight: FontWeight.w600,
                                                              letterSpacing: -0.25,
                                                              color: t.text,
                                                            ),
                                                          ),
                                                        ),
                                                        if (shellSlice.isEmptyChat &&
                                                            !shellSlice.isTemporaryChat &&
                                                            hostHealthy &&
                                                            barBox.maxWidth >= 320.0) ...[
                                                          const SizedBox(width: 6.0),
                                                          _HeaderHostModeBadge(
                                                            label: !shellSlice.hostIsLocal
                                                                ? (shellSlice.hostBridged
                                                                    ? '增强'
                                                                    : '直连')
                                                                : '本机',
                                                            accent: !shellSlice.hostIsLocal
                                                                ? t.ok
                                                                : t.primary,
                                                            textScaler: clampedTitleScaler,
                                                          ),
                                                        ],
                                                        if (!shellSlice.isEmptyChat)
                                                          _HeaderLiveStatusChip(
                                                            textScaler: clampedTitleScaler,
                                                          ),
                                                        if (shellSlice.isEmptyChat ||
                                                            shellSlice.hasActiveSession) ...[
                                                          const SizedBox(width: 4.5),
                                                          Icon(
                                                            CupertinoIcons.chevron_down,
                                                            size: 11.0,
                                                            color: t.text2.withValues(alpha: 0.85),
                                                          ),
                                                        ],
                                                      ],
                                                    ),
                                            ),
                                          );
                                          final pillButton = Tooltip(
                                            message: shellSlice.isEmptyChat
                                                ? '点击管理主机 · 长按快速切换'
                                                : '对话操作菜单（搜索 / 大纲 / 重命名 / 导出）',
                                            child: _TopFloatingGlassLens(
                                              tier: shellSlice.glassTier,
                                              isPill: true,
                                              child: GrassBagGlassPillButton(
                                                key: _titlePillKey,
                                                tier: shellSlice.glassTier,
                                                height: 44,
                                                useOwnLayer: false,
                                                padding: EdgeInsets.symmetric(
                                                  horizontal: barBox.maxWidth < 350 ? 10 : 14,
                                                ),
                                                onTap: shellSlice.isEmptyChat
                                                    ? () {
                                                        _dismissKeyboardAndPopovers();
                                                        showHostQuickSheet(
                                                          context,
                                                          ref,
                                                          onOpenHostSettings: () => _openSettings(
                                                            initialSection: SettingsSection.hosts,
                                                          ),
                                                        );
                                                      }
                                                    : () {
                                                        _dismissKeyboardAndPopovers();
                                                        _openSessionTitleAction();
                                                      },
                                                child: pillContent,
                                              ),
                                            ),
                                          );
                                          return GrassBagGlassLongPressTrigger(
                                            tier: shellSlice.glassTier,
                                            anticipationBorderRadius: 22.0,
                                            onWillOpen: _closePopoversKeepKeyboard,
                                            menuBuilder: _buildTitlePillLongPressMenu,
                                            liftedBuilder: (_) => GrassBagGlassPillButton(
                                              tier: shellSlice.glassTier,
                                              height: 44,
                                              useOwnLayer: true,
                                              padding: const EdgeInsets.symmetric(horizontal: 14),
                                              onTap: () {},
                                              child: pillContent,
                                            ),
                                            child: pillButton,
                                          );
                                        },
                                      ),
                                    ),
                                  ),
                                if (showTopLeftBtn)
                                  Positioned(
                                    top: 0,
                                    bottom: 0,
                                    left: 0,
                                    child: Row(
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        SizedBox(
                                          width: 44,
                                          height: 44,
                                          child: Stack(
                                            clipBehavior: Clip.none,
                                            children: [
                                              GrassBagGlassLongPressTrigger(
                                                tier: shellSlice.glassTier,
                                                isCircle: true,
                                                onWillOpen: _closePopoversKeepKeyboard,
                                                menuBuilder: _buildDrawerLongPressMenu,
                                                liftedBuilder: (_) => GrassBagGlassCircleButton(
                                                  icon: (isTab || GrassBagAppleNativeUi.isMacOs)
                                                      ? CupertinoIcons.sidebar_left
                                                      : CupertinoIcons.line_horizontal_3,
                                                  iconSize: 20.5,
                                                  useOwnLayer: true,
                                                  tier: shellSlice.glassTier,
                                                  onTap: () {},
                                                ),
                                                child: _TopFloatingGlassLens(
                                                  tier: shellSlice.glassTier,
                                                  isCircle: true,
                                                  child: GrassBagGlassCircleButton(
                                                    key: ValueKey('top-left-$isTab'),
                                                    icon: (isTab || GrassBagAppleNativeUi.isMacOs)
                                                        ? CupertinoIcons.sidebar_left
                                                        : CupertinoIcons.line_horizontal_3,
                                                    iconSize: 20.5,
                                                    useOwnLayer: false,
                                                    tooltip: isTab ? '展开侧边栏' : '打开侧边栏',
                                                    tier: shellSlice.glassTier,
                                                    onTap: () {
                                                      _dismissKeyboardAndPopovers();
                                                      if (isTab) {
                                                        if (!canDualPane &&
                                                            shellSlice.tabletWorkbenchOpen) {
                                                          ctrl.setTabletWorkbenchOpen(false);
                                                        }
                                                        ctrl.setTabletSidebarOpen(true);
                                                      } else if (_phoneDrawerTargetsOpen ||
                                                          _drawerCtrl.value > 0.5) {
                                                        _closePhoneDrawer();
                                                      } else {
                                                        _openPhoneDrawer();
                                                      }
                                                    },
                                                  ),
                                                ),
                                              ),
                                              const Positioned(
                                                top: -1,
                                                right: -1,
                                                child: IgnorePointer(
                                                  child: _DrawerButtonStatusBadge(),
                                                ),
                                              ),
                                            ],
                                          ),
                                        ),
                                        if (isTab && !shellSlice.tabletSidebarOpen) ...[
                                          const SizedBox(width: 10),
                                          SizedBox(
                                            width: 44,
                                            height: 44,
                                            child: GrassBagGlassLongPressTrigger(
                                              tier: shellSlice.glassTier,
                                              isCircle: true,
                                              onWillOpen: _closePopoversKeepKeyboard,
                                              menuBuilder: _buildNewChatLongPressMenu,
                                              liftedBuilder: (_) => GrassBagGlassCircleButton(
                                                icon: CupertinoIcons.square_pencil,
                                                iconSize: 19.5,
                                                useOwnLayer: true,
                                                tier: shellSlice.glassTier,
                                                onTap: () {},
                                              ),
                                              child: GrassBagGlassCircleButton(
                                                key: const ValueKey('top-left-tab-new-chat'),
                                                icon: CupertinoIcons.square_pencil,
                                                iconSize: 19.5,
                                                useOwnLayer: false,
                                                tooltip: '新对话 · 长按更多方式',
                                                tier: shellSlice.glassTier,
                                                onTap: () {
                                                  _dismissKeyboardAndPopovers();
                                                  _requestStartNewChat();
                                                },
                                              ),
                                            ),
                                          ),
                                        ],
                                      ],
                                    ),
                                  ),
                                if (showTopRightBtn)
                                  Positioned(
                                    top: 0,
                                    bottom: 0,
                                    right: 0,
                                    child: Row(
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        if (showPhoneWorkbenchBtn) ...[
                                          SizedBox(
                                            width: 44,
                                            height: 44,
                                            child: Stack(
                                              clipBehavior: Clip.none,
                                              children: [
                                                GrassBagGlassLongPressTrigger(
                                                  tier: shellSlice.glassTier,
                                                  isCircle: true,
                                                  onWillOpen: _closePopoversKeepKeyboard,
                                                  menuBuilder: _buildWorkbenchLongPressMenu,
                                                  liftedBuilder: (_) => GrassBagGlassCircleButton(
                                                    icon: CupertinoIcons.sidebar_right,
                                                    iconSize: 19.5,
                                                    useOwnLayer: true,
                                                    tier: shellSlice.glassTier,
                                                    onTap: () {},
                                                  ),
                                                  child: _TopFloatingGlassLens(
                                                    tier: shellSlice.glassTier,
                                                    isCircle: true,
                                                    child: GrassBagGlassCircleButton(
                                                      key: const ValueKey('top-right-workbench-phone'),
                                                      icon: CupertinoIcons.sidebar_right,
                                                      iconSize: 19.5,
                                                      useOwnLayer: false,
                                                      tooltip: '工作台与文件改动 · 长按直达分栏',
                                                      tier: shellSlice.glassTier,
                                                      onTap: _openSessionDetail,
                                                    ),
                                                  ),
                                                ),
                                                const Positioned(
                                                  top: -1,
                                                  right: -1,
                                                  child: IgnorePointer(
                                                    child: _WorkbenchButtonStatusBadge(),
                                                  ),
                                                ),
                                              ],
                                            ),
                                          ),
                                          const SizedBox(width: 8),
                                        ],
                                        SizedBox(
                                          width: 44,
                                          height: 44,
                                          child: GrassBagGlassLongPressTrigger(
                                            tier: shellSlice.glassTier,
                                            isCircle: true,
                                            enabled: true,
                                            onWillOpen: _closePopoversKeepKeyboard,
                                            menuBuilder: isTab
                                                ? _buildWorkbenchLongPressMenu
                                                : _buildNewChatLongPressMenu,
                                            liftedBuilder: (_) => GrassBagGlassCircleButton(
                                              icon: isTab
                                                  ? CupertinoIcons.sidebar_right
                                                  : CupertinoIcons.square_pencil,
                                              iconSize: 20.0,
                                              useOwnLayer: true,
                                              tier: shellSlice.glassTier,
                                              onTap: () {},
                                            ),
                                            child: _TopFloatingGlassLens(
                                              tier: shellSlice.glassTier,
                                              isCircle: true,
                                              child: GrassBagGlassCircleButton(
                                                key: ValueKey('top-right-$isTab'),
                                                icon: isTab
                                                    ? CupertinoIcons.sidebar_right
                                                    : CupertinoIcons.square_pencil,
                                                iconSize: 20.0,
                                                useOwnLayer: false,
                                                tooltip: isTab ? '展开工作台' : '新对话 · 长按更多方式',
                                                tier: shellSlice.glassTier,
                                                onTap: () {
                                                  _dismissKeyboardAndPopovers();
                                                  if (isTab) {
                                                    if (!canDualPane && shellSlice.tabletSidebarOpen) {
                                                      ctrl.setTabletSidebarOpen(false);
                                                    }
                                                    ctrl.setTabletWorkbenchOpen(true);
                                                  } else {
                                                    _requestStartNewChat();
                                                  }
                                                },
                                              ),
                                            ),
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                              ],
                            );
                          },
                        ),
                      ),
                    ),
                  );
                    },
                  ),

                // Unified measured top banner stack: guarantees zero banner-on-banner overlap
                // across any font scale and feeds exact real pixel height to the top feather
                // scrim, chat ListView top padding, and composer max-height clearance!
                Positioned(
                  top: headerTop + 52.0,
                  left: 12 + leftSafePad,
                  right: 12 + rightSafePad,
                  child: _ReportedHeightBox(
                    onHeightChanged: (h) {
                      if (mounted && (_topBannerStackHeight.value - h).abs() > 0.5) {
                        _topBannerStackHeight.value = h;
                      }
                    },
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        GrassBagSmoothDisclosure(
                          expanded: shellSlice.emergencyStopped,
                          fade: false,
                          useMaterialize: true,
                          materializeTier: shellSlice.glassTier,
                          child: Padding(
                            padding: const EdgeInsets.only(bottom: 8),
                            child: Center(
                              child: ConstrainedBox(
                                constraints: const BoxConstraints(maxWidth: 520),
                                child: GrassBagGlass(
                                  tier: shellSlice.glassTier,
                                  borderRadius: 999,
                                  elevated: true,
                                  interactiveGlow: false,
                                  padding: const EdgeInsets.fromLTRB(12, 5.5, 6, 5.5),
                                  child: Row(
                                    children: [
                                      Icon(
                                        CupertinoIcons.hand_raised_fill,
                                        size: 14,
                                        color: t.warn,
                                      ),
                                      const SizedBox(width: 7),
                                      Expanded(
                                        child: Text(
                                          '已急停手机操控 · 发送新消息将自动恢复',
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: TextStyle(
                                            fontSize: 12.0,
                                            fontWeight: FontWeight.w500,
                                            color: t.text2,
                                          ),
                                        ),
                                      ),
                                      const SizedBox(width: 8),
                                      GrassBagSpringTap(
                                        key: const ValueKey('reset-emergency-stop-btn'),
                                        pressedScale: 0.94,
                                        haptic: true,
                                        enablePointerGlow: false,
                                        onTap: () {
                                          unawaited(ctrl.resetEmergencyStop());
                                          ctrl.showToast('已恢复手机操控能力', tone: ToastTone.ok);
                                        },
                                        child: GrassBagFresnelGlassSurface(
                                          isPill: true,
                                          innerWell: true,
                                          interactive: true,
                                          tintColor: t.primary.withValues(
                                            alpha: t.isDark ? 0.24 : 0.14,
                                          ),
                                          padding: const EdgeInsets.symmetric(
                                            horizontal: 10,
                                            vertical: 4.5,
                                          ),
                                          child: Text(
                                            '立即恢复',
                                            style: TextStyle(
                                              fontSize: 11.5,
                                              fontWeight: FontWeight.w600,
                                              color: t.primary,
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
                        GrassBagSmoothDisclosure(
                          expanded: shellSlice.isTemporaryChat && !shellSlice.isEmptyChat,
                          fade: false,
                          useMaterialize: true,
                          materializeTier: shellSlice.glassTier,
                          child: Padding(
                            padding: const EdgeInsets.only(bottom: 8),
                            child: Center(
                              child: ConstrainedBox(
                                constraints: const BoxConstraints(maxWidth: 520),
                                child: GrassBagGlass(
                                  tier: shellSlice.glassTier,
                                  borderRadius: 999,
                                  elevated: true,
                                  interactiveGlow: false,
                                  padding: const EdgeInsets.fromLTRB(12, 5.5, 6, 5.5),
                                  child: Row(
                                    children: [
                                      Icon(
                                        CupertinoIcons.eye_slash_fill,
                                        size: 14,
                                        color: t.dusk,
                                      ),
                                      const SizedBox(width: 7),
                                      Expanded(
                                        child: Text(
                                          '临时聊天',
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: TextStyle(
                                            fontSize: 12.0,
                                            fontWeight: FontWeight.w500,
                                            color: t.text2,
                                          ),
                                        ),
                                      ),
                                      const SizedBox(width: 8),
                                      GrassBagSpringTap(
                                        key: const ValueKey('exit-temp-chat-btn'),
                                        pressedScale: 0.94,
                                        haptic: true,
                                        enablePointerGlow: false,
                                        onTap: () {
                                          _dismissKeyboardAndPopovers();
                                          ctrl.exitTemporaryChat();
                                        },
                                        child: GrassBagFresnelGlassSurface(
                                          isPill: true,
                                          innerWell: true,
                                          interactive: true,
                                          tintColor: t.dusk.withValues(
                                            alpha: t.isDark ? 0.22 : 0.14,
                                          ),
                                          padding: const EdgeInsets.symmetric(
                                            horizontal: 10,
                                            vertical: 4.5,
                                          ),
                                          child: Text(
                                            '退出并清理',
                                            style: TextStyle(
                                              fontSize: 11.5,
                                              fontWeight: FontWeight.w600,
                                              color: t.dusk,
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
                        GrassBagSmoothDisclosure(
                          expanded: _inChatSearchOpen && !shellSlice.isEmptyChat,
                          fade: false,
                          useMaterialize: true,
                          materializeTier: shellSlice.glassTier,
                          child: Padding(
                            padding: const EdgeInsets.only(bottom: 8),
                            child: Center(
                              child: ConstrainedBox(
                                constraints: const BoxConstraints(maxWidth: 520),
                                child: _InChatSearchBar(
                                  controller: _inChatSearchCtrl,
                                  focusNode: _inChatSearchFocus,
                                  query: _inChatSearchQuery,
                                  cursor: _inChatSearchCursor,
                                  tier: shellSlice.glassTier,
                                  matchesListenable: _inChatSearchMatchesNotifier,
                                  onChanged: _onInChatSearchChanged,
                                  onStep: _stepInChatSearchMatch,
                                  onClose: _closeInChatSearch,
                                  onLoadOlderTurns: _handleInChatSearchLoadOlderTurns,
                                ),
                              ),
                            ),
                          ),
                        ),
                        if (showAppUpdatePill)
                          Padding(
                            padding: const EdgeInsets.only(bottom: 8),
                            child: Center(
                            child: ConstrainedBox(
                              constraints: const BoxConstraints(maxWidth: 440),
                              child: GrassBagGlass(
                                tier: shellSlice.glassTier,
                                borderRadius: 999,
                                elevated: true,
                                interactiveGlow: false,
                                padding: const EdgeInsets.fromLTRB(12, 3, 4, 3),
                                child: Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    Flexible(
                                      child: GestureDetector(
                                        behavior: HitTestBehavior.opaque,
                                        onTap: () => unawaited(showAppUpdateSheet(context, ref)),
                                        child: Padding(
                                          padding: const EdgeInsets.symmetric(vertical: 5),
                                          child: Row(
                                            mainAxisSize: MainAxisSize.min,
                                            children: [
                                              Icon(
                                                CupertinoIcons.arrow_down_circle_fill,
                                                size: 16,
                                                color: t.primary,
                                              ),
                                              const SizedBox(width: 7),
                                              Flexible(
                                                child: Text(
                                                  '发现 GrassBag v${shellSlice.appUpdateVersionName} · 点击更新',
                                                  maxLines: 1,
                                                  overflow: TextOverflow.ellipsis,
                                                  style: TextStyle(
                                                    fontSize: 12.5,
                                                    fontWeight: FontWeight.w600,
                                                    color: t.text,
                                                  ),
                                                ),
                                              ),
                                            ],
                                          ),
                                        ),
                                      ),
                                    ),
                                    const SizedBox(width: 2),
                                    Tooltip(
                                      message: '暂不提示更新',
                                      excludeFromSemantics: true,
                                      child: Semantics(
                                        button: true,
                                        label: '暂不提示更新',
                                        child: GrassBagSpringTap(
                                          pressedScale: 0.86,
                                          enablePointerGlow: false,
                                          haptic: true,
                                          onTap: ctrl.dismissAppUpdateBanner,
                                          child: SizedBox(
                                            width: 34,
                                            height: 34,
                                            child: Center(
                                              child: Icon(
                                                CupertinoIcons.xmark,
                                                size: 13.5,
                                                color: t.text3,
                                              ),
                                            ),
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

                        // Android Local Container & DSH Boot Banner (physical-phone first-run & error recovery!)
                        if (showLocalAndroidBanner)
                          AndroidRuntimeDrawerScope.backdrop(
                            child: Padding(
                            padding: const EdgeInsets.only(bottom: 8),
                            child: Center(
                            child: ConstrainedBox(
                              constraints: const BoxConstraints(maxWidth: 680),
                              child: GrassBagGlass(
                                tier: shellSlice.glassTier,
                                borderRadius: 22,
                                elevated: true,
                                interactiveGlow: false,
                                padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                                child: () {
                            final isBooting = localStep == AndroidRuntimeStep.starting;
                            final isExtracting = localStep.deployingNow;
                            final isRemoteThin = !shellSlice.nativeHasBundledPayloads;
                            final isErr = localStep.failure;
                            final isStopped = localStep == AndroidRuntimeStep.start;
                            final pct = shellSlice.runtimeProgressPct;
                            final progress = pct > 0 && pct < 100 ? ' ($pct%)' : '';
                            final kernelName = shellSlice.kernelShortName;
                            final title = switch (localStep) {
                              AndroidRuntimeStep.pausable => '正在下载本机环境$progress',
                              AndroidRuntimeStep.deploying => '正在部署本机容器$progress',
                              AndroidRuntimeStep.upgrading || AndroidRuntimeStep.switchingCore => '正在更新本机 $kernelName',
                              AndroidRuntimeStep.starting => '正在启动本机 $kernelName 核心…',
                              AndroidRuntimeStep.reconnect => '本机引擎已启动，连接中断',
                              AndroidRuntimeStep.retry => '本机 $kernelName 引擎启动异常',
                              AndroidRuntimeStep.start => '本机 $kernelName 引擎已停止',
                              AndroidRuntimeStep.verifyCache => '本机运行环境已缓存',
                              AndroidRuntimeStep.resume => '本机运行环境待续传',
                              _ => isRemoteThin ? '本机运行环境尚未下载' : '本机 Linux 容器尚未初始化',
                            };
                            final sub = isExtracting
                                ? (shellSlice.runtimeProgressMsg.isNotEmpty
                                    ? shellSlice.runtimeProgressMsg
                                    : localStep.updatingCore
                                        ? '正在准备新版核心…'
                                        : (isRemoteThin
                                        ? '支持断点续传，部署后离线可用'
                                        : '首次解压完成后即可离线使用'))
                                : isBooting
                                    ? '通常需要数秒'
                                    : isErr
                                        ? '请重试或查看日志'
                                        : isStopped
                                            ? '点击启动后即可使用本机工作区'
                                            : (isRemoteThin
                                                ? (localStep == AndroidRuntimeStep.verifyCache
                                                    ? '校验失败可能重新下载'
                                                    : '${shellSlice.nativeDownloadSummary} · 支持断点续传')
                                                : '点击部署内置运行环境');
                            return Row(
                              children: [
                                GestureDetector(
                                  onTap: () => _openSettings(
                                    initialSection: isErr
                                        ? SettingsSection.diagnostics
                                        : SettingsSection.hosts,
                                    hostDetailId: isErr ? null : 'local',
                                  ),
                                  child: GrassBagSquircleIcon(
                                    icon: isErr
                                        ? CupertinoIcons.exclamationmark_triangle_fill
                                        : (isRemoteThin && !shellSlice.nativeInitialized
                                            ? CupertinoIcons.cloud_download_fill
                                            : CupertinoIcons.cube_box_fill),
                                    color: isErr ? t.err : t.primary,
                                    size: 36,
                                    iconSize: 17,
                                  ),
                                ),
                                const SizedBox(width: 10),
                                Expanded(
                                  child: GestureDetector(
                                    onTap: () => _openSettings(
                                      initialSection: isErr
                                          ? SettingsSection.diagnostics
                                          : SettingsSection.hosts,
                                      hostDetailId: isErr ? null : 'local',
                                    ),
                                    child: Column(
                                      crossAxisAlignment: CrossAxisAlignment.start,
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        Text(
                                          title,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: TextStyle(
                                            fontSize: 13,
                                            fontWeight: FontWeight.w600,
                                            color: isErr ? t.err : t.text,
                                          ),
                                        ),
                                        Text(
                                          sub,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: TextStyle(fontSize: 11.5, color: t.text2),
                                        ),
                                        if (isErr)
                                          Padding(
                                            padding: const EdgeInsets.only(top: 2),
                                            child: Row(
                                              mainAxisSize: MainAxisSize.min,
                                              children: [
                                                Text(
                                                  '查看日志',
                                                  style: TextStyle(
                                                    fontSize: 11,
                                                    fontWeight: FontWeight.w600,
                                                    color: t.primary,
                                                  ),
                                                ),
                                                const SizedBox(width: 2),
                                                Icon(
                                                  CupertinoIcons.chevron_right,
                                                  size: 10.5,
                                                  color: t.primary,
                                                ),
                                              ],
                                            ),
                                          ),
                                      ],
                                    ),
                                  ),
                                ),
                                const SizedBox(width: 8),
                                AndroidRuntimeAction(step: localStep, tier: shellSlice.glassTier),
                              ],
                            );
                          }(),
                        ),
                      ),
                    ),
                    ),
                    ),

                if (showLocalDesktopErrorBanner)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 8),
                    child: Center(
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 680),
                      child: GrassBagGlass(
                        tier: shellSlice.glassTier,
                        borderRadius: 22,
                        elevated: true,
                        interactiveGlow: false,
                        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                        child: Row(
                          children: [
                            Expanded(
                              child: GestureDetector(
                                behavior: HitTestBehavior.opaque,
                                onTap: () => _openSettings(
                                  initialSection: SettingsSection.hosts,
                                  hostDetailId: shellSlice.hostId,
                                ),
                                child: Row(
                                  children: [
                                    GrassBagSquircleIcon(
                                      icon: CupertinoIcons.wifi_exclamationmark,
                                      color: t.warn,
                                      size: 36,
                                      iconSize: 17,
                                    ),
                                    const SizedBox(width: 10),
                                    Expanded(
                                      child: Column(
                                        crossAxisAlignment: CrossAxisAlignment.start,
                                        mainAxisSize: MainAxisSize.min,
                                        children: [
                                          Text(
                                            '本机 ${shellSlice.kernelShortName} 服务暂未连通',
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: TextStyle(
                                              fontSize: 13,
                                              fontWeight: FontWeight.w600,
                                              color: t.text,
                                            ),
                                          ),
                                          Text(
                                            '确认本机服务运行后点击重试，或点此前往主机设置切换设备',
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: TextStyle(fontSize: 11.5, color: t.text2),
                                          ),
                                        ],
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                            const SizedBox(width: 8),
                            GrassBagPrimaryGlassButton(
                              label: '重试',
                              height: 36,
                              padding: const EdgeInsets.symmetric(horizontal: 14),
                              tier: shellSlice.glassTier,
                              insideGlass: true,
                              onTap: () => ctrl.probeAndRefreshHost(shellSlice.hostId),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                  ),

                // Actionable Remote Host Issue Banner (ONLY shown when auth/TLS/network blocks connection;
                // never shown when connected via zero-plugin Vanilla Direct Mode!)
                if (showRemoteBasicBanner)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 8),
                    child: Center(
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 680),
                      child: GrassBagGlass(
                        tier: shellSlice.glassTier,
                        borderRadius: 22,
                        elevated: true,
                        interactiveGlow: false,
                        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                        child: LayoutBuilder(builder: (ctx, box) {
                            final errCode = shellSlice.hostLastErrorCode ?? '';
                            final isHtmlProxy = errCode == 'html_proxy';
                            final isAuth = errCode == 'needs_auth' ||
                                isHtmlProxy ||
                                shellSlice.connectionPhase == ConnectionPhase.needsAuth;
                            final isTls = errCode == 'tls_cert';
                            final canWebLogin = !kIsWeb &&
                                (defaultTargetPlatform == TargetPlatform.android ||
                                    defaultTargetPlatform == TargetPlatform.iOS ||
                                    defaultTargetPlatform == TargetPlatform.macOS);
                            final compact = box.maxWidth < 470 || MediaQuery.textScalerOf(ctx).scale(13) > 16;
                            final title = isAuth
                                ? '${shellSlice.hostName} · 需要授权'
                                : (isTls
                                    ? '${shellSlice.hostName} · 证书未受信任'
                                    : '${shellSlice.hostName} · 未连接');
                            final subtitle = isHtmlProxy
                                ? '通过网页登录完成认证'
                                : (isAuth
                                    ? '粘贴链接或令牌完成授权'
                                    : (isTls
                                        ? '核对证书后再决定是否信任'
                                        : '查看诊断或连接引导'));
                            final btnLabel = isHtmlProxy && canWebLogin
                                ? '网页登录'
                                : (isAuth ? '去授权' : (isTls ? '信任证书' : '去修复'));
                            final status = isAuth ? '需要授权' : (isTls ? '证书未受信任' : '连接未就绪');
                            return Row(
                              children: [
                                if (!compact) ...[
                                GestureDetector(
                                  onTap: () => isAuth
                                      ? showRemoteHostAuthSheet(
                                          context,
                                          ref,
                                          ref.read(appProvider).activeHost,
                                        )
                                      : _openSettings(
                                          initialSection: SettingsSection.hosts,
                                          hostDetailId: shellSlice.hostId,
                                        ),
                                  child: GrassBagSquircleIcon(
                                    icon: isAuth
                                        ? CupertinoIcons.lock_shield_fill
                                        : CupertinoIcons.exclamationmark_triangle_fill,
                                    color: isAuth ? t.primary : (isTls ? t.warn : t.err),
                                    size: 36,
                                    iconSize: 17,
                                  ),
                                ),
                                const SizedBox(width: 10),
                                ],
                                Expanded(
                                  child: GestureDetector(
                                    onTap: () => isAuth
                                        ? showRemoteHostAuthSheet(
                                            context,
                                            ref,
                                            ref.read(appProvider).activeHost,
                                          )
                                        : _openSettings(
                                            initialSection: SettingsSection.hosts,
                                            hostDetailId: shellSlice.hostId,
                                          ),
                                    child: Column(
                                      crossAxisAlignment: CrossAxisAlignment.start,
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        Text(
                                          compact ? status : title,
                                          maxLines: compact ? 2 : 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: TextStyle(
                                            fontSize: 13,
                                            fontWeight: FontWeight.w600,
                                            letterSpacing: -0.15,
                                            color: t.text,
                                          ),
                                        ),
                                        Text(
                                          compact ? shellSlice.hostName : subtitle,
                                          semanticsLabel: compact ? '${shellSlice.hostName}。$subtitle' : null,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: TextStyle(fontSize: 11.5, color: t.text2),
                                        ),
                                      ],
                                    ),
                                  ),
                                ),
                                const SizedBox(width: 8),
                                if (!isAuth && !isTls) ...[
                                  GrassBagSecondaryGlassButton(
                                    label: '重试',
                                    height: 44,
                                    padding: const EdgeInsets.symmetric(horizontal: 11),
                                    tier: shellSlice.glassTier,
                                    insideGlass: true,
                                    onTap: () => ctrl.probeAndRefreshHost(shellSlice.hostId),
                                  ),
                                  const SizedBox(width: 6),
                                ],
                                GrassBagPrimaryGlassButton(
                                  label: btnLabel,
                                  height: 44,
                                  padding: const EdgeInsets.symmetric(horizontal: 13),
                                  tier: shellSlice.glassTier,
                                  insideGlass: true,
                                  onTap: () async {
                                    if (isHtmlProxy && canWebLogin) {
                                      final cookie = await Navigator.of(context).push<String>(
                                        GrassBagAdaptivePageRoute<String>(
                                          builder: (_) => RemoteWebLoginPage(
                                            hostName: shellSlice.hostName,
                                            baseAddress: shellSlice.hostAddress,
                                            allowBadCertificates: shellSlice.hostAllowBadCerts,
                                          ),
                                        ),
                                      );
                                      if (cookie != null && cookie.trim().isNotEmpty) {
                                        await ctrl.updateHostCookie(
                                          shellSlice.hostId,
                                          cookie,
                                          switchAndConnect: true,
                                        );
                                      }
                                    } else if (isAuth) {
                                      showRemoteHostAuthSheet(
                                        context,
                                        ref,
                                        ref.read(appProvider).activeHost,
                                      );
                                    } else if (isTls) {
                                      await ctrl.setHostAllowBadCertificates(shellSlice.hostId, true);
                                    } else {
                                      _openSettings(
                                        initialSection: SettingsSection.hosts,
                                        hostDetailId: shellSlice.hostId,
                                      );
                                    }
                                  },
                                ),
                              ],
                            );
                          }),
                        ),
                      ),
                    ),
                    ),

                // Multi-level subagent back-stack breadcrumb: 1-tap pop 1 level or jump to root chat!
                GrassBagSmoothDisclosure(
                  expanded: shellSlice.parentSessionId != null,
                  fade: false,
                  useMaterialize: true,
                  materializeTier: shellSlice.glassTier,
                  child: Padding(
                    padding: const EdgeInsets.only(bottom: 8),
                    child: Center(
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Flexible(
                            child: GrassBagGlassPillButton(
                              tier: shellSlice.glassTier,
                              height: 36,
                              padding: const EdgeInsets.symmetric(horizontal: 13),
                              onTap: ctrl.returnToParentSession,
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Icon(CupertinoIcons.chevron_left, size: 13, color: t.primary),
                                  const SizedBox(width: 4),
                                  Flexible(
                                    child: ConstrainedBox(
                                      constraints: const BoxConstraints(maxWidth: 220),
                                      child: Text(
                                        shellSlice.parentStackLen > 1
                                            ? '返回上一级「${shellSlice.parentSessionTitle ?? '父对话'}」'
                                            : '返回主对话「${shellSlice.parentSessionTitle ?? '主对话'}」',
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: TextStyle(
                                          fontSize: 12.5,
                                          fontWeight: FontWeight.w600,
                                          color: t.primary,
                                        ),
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ),
                          if (shellSlice.parentStackLen > 1) ...[
                            const SizedBox(width: 6),
                            GrassBagGlassPillButton(
                              tier: shellSlice.glassTier,
                              height: 36,
                              padding: const EdgeInsets.symmetric(horizontal: 11),
                              onTap: () => ctrl.returnToParentSession(toStackIndex: 0),
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Icon(CupertinoIcons.arrow_uturn_left, size: 12.5, color: t.dusk),
                                  const SizedBox(width: 4),
                                  Text(
                                    '回根对话',
                                    style: TextStyle(
                                      fontSize: 12,
                                      fontWeight: FontWeight.w600,
                                      color: t.dusk,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ],
                        ],
                      ),
                    ),
                  ),
                ),

                // Calm 1-tap recovery pill when WebSocket is reconnecting after network switch/sleep!
                _ReconnectingRecoveryBannerPill(tier: shellSlice.glassTier),

                // Compact background-session approval alert pill (isolated ConsumerWidget!)
                _BackgroundApprovalBannerPill(tier: shellSlice.glassTier),

                // Consolidated Pending Inbox pill when failed jobs / background questions /
                // multi-session pending items need attention!
                _PendingInboxBannerPill(
                  tier: shellSlice.glassTier,
                  onOpenInbox: () => unawaited(
                    showPendingInboxSheet(
                      context,
                      ref,
                      backgroundOnly: true,
                      onOpenJobs: _openJobsPage,
                      onOpenHosts: () => _openSettings(
                        initialSection: SettingsSection.hosts,
                        hostDetailId: shellSlice.hostId,
                      ),
                    ),
                  ),
                ),

                _ChatMiniAppProject(tier: shellSlice.glassTier, review: _chatReview),

                // In-App Live Phone-Control Floating Pill stacked cleanly inside the same
                // measured Column so it NEVER overlaps another top status banner at any font scale!
                _LivePhoneControlOverlayPill(
                  onOpenPhoneControl: () => _openSettings(initialSection: SettingsSection.phone),
                ),
                      ],
                    ),
                  ),
                ),

                // Subtle right-edge Turn Scrubber rail for fast navigation across long (>=6 turns) conversations!
                Positioned(
                  right: (GrassBagAppleNativeUi.isMacOs || metrics.isIpad) ? 8 : 0,
                  top: topPad + 124,
                  bottom: baseComposerBottom + 96,
                  child: _ChatTurnScrubberRail(
                    visibleTurnIndexListenable: _visibleTurnIndexNotifier,
                    onJumpToTurn: (turnId) => _jumpToTurnById(turnId),
                    onOpenTurnOutline: _showTurnOutlineSheet,
                  ),
                ),

                // Android split-screen / desktop drag-and-drop luminous drop-zone overlay
                const _SplitScreenDragDropOverlay(),

                // Isolated 120fps IME-Synced Floating Composer Anchor (pure GPU Transform.translate:
                // ZERO layout passes and ZERO top-bar/ListView rebuilds as keyboard slides up/down!)
                Positioned(
                  left: 12 + leftSafePad,
                  right: 12 + rightSafePad,
                  bottom: baseComposerBottom,
                  child: _KeyboardBottomInsetLift(
                    baseBottom: baseComposerBottom,
                    topClearance: topPad + 66.0,
                    topBannerHeightNotifier: _topBannerStackHeight,
                    child: ChatComposerDock(
                      controller: _composerCtrl,
                      immersiveBackdrop: immersiveChrome,
                      focusNode: _composerFocus,
                      onOpenTerminal: _openTerminal,
                      onOpenModelSettings: () =>
                          _openSettings(initialSection: SettingsSection.model),
                      onOpenHostSettings: () => _openSettings(
                        initialSection: SettingsSection.hosts,
                        hostDetailId: shellSlice.hostId,
                      ),
                      plusOpenNotifier: _plusOpenNotifier,
                      suggestionsOpenNotifier: _suggestionsOpenNotifier,
                      editingContextNotifier: _editingContextNotifier,
                      showScrollToBottomListenable: _showScrollToBottomNotifier,
                      hasNewBelowListenable: _hasNewBelowNotifier,
                      composerHeightNotifier: _composerHeightNotifier,
                      onScrollToBottom: _jumpBackToBottom,
                      onJumpPreviousTurn: () => _stepToAdjacentTurn(-1),
                      onOpenTurnOutline: _showTurnOutlineSheet,
                      onJumpToTurn: (turnId) => _jumpToTurnById(turnId),
                      // Scroll-to-bottom on send is driven deterministically by `scrollSignal`
                      // right when the optimistic bubble mounts, so post-network `onMessageSent`
                      // never yanks a user who deliberately scrolled up while waiting.
                    ),
                  ),
                ),
              ],
            ),
            ),
          ),
        ],
    );

    if (isTab && (_drawerCtrl.value > 0.0 || _phoneDrawerTargetsOpen)) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && (_drawerCtrl.value > 0.0 || _phoneDrawerTargetsOpen)) {
          _phoneDrawerTargetsOpen = false;
          _drawerCtrl.value = 0.0;
          _syncDrawerBackState();
        }
      });
    }

    final mainBody = isTab
        ? Stack(
            children: [
              Row(
                children: [
                  // Smoothly animated full-height flush Tablet/Desktop Left Sidebar
                  _AnimatedTabletPane(
                    open: shellSlice.tabletSidebarOpen,
                    width: effectiveSidebarWidth,
                    alignment: Alignment.centerRight,
                    child: RepaintBoundary(
                      child: SessionsSidebar(
                        isTabletDocked: true,
                        dockedWidth: effectiveSidebarWidth,
                        reserveLeadingToggleSpace: true,
                        backHandlerNotifier: _drawerBackHandler,
                        onOpenTerminal: _openTerminal,
                        onOpenFeatures: _openAllFeatures,
                        onOpenSettings: () => _openSettings(),
                        onOpenHostsSettings: () =>
                            _openSettings(initialSection: SettingsSection.hosts),
                      ),
                    ),
                  ),
                  if (shellSlice.tabletSidebarOpen)
                    MouseRegion(
                      cursor: SystemMouseCursors.resizeColumn,
                      child: GestureDetector(
                        behavior: HitTestBehavior.opaque,
                        onDoubleTap: () => ctrl.setTabletSidebarWidth(292.0),
                        onHorizontalDragUpdate: (d) {
                          final curW = ref.read(appProvider).tabletSidebarWidth;
                          ctrl.setTabletSidebarWidth(curW + d.delta.dx);
                        },
                        child: const SizedBox(width: 4),
                      ),
                    ),
                  Expanded(child: chatStage),
                  if (effectiveTabWorkbenchOpen)
                    MouseRegion(
                      cursor: SystemMouseCursors.resizeColumn,
                      child: GestureDetector(
                        behavior: HitTestBehavior.opaque,
                        onHorizontalDragUpdate: (d) {
                          final curW = ref.read(appProvider).tabletWorkbenchWidth;
                          ctrl.setTabletWorkbenchWidth(curW - d.delta.dx);
                        },
                        child: SizedBox(
                          width: 6,
                          child: Stack(
                            alignment: Alignment.center,
                            children: [
                              Positioned(
                                top: 0,
                                bottom: 0,
                                child: Container(width: 0.5, color: t.sep),
                              ),
                              Container(
                                width: 3.0,
                                height: 36,
                                decoration: ShapeDecoration(
                                  color: t.text3.withValues(alpha: 0.26),
                                  shape: const StadiumBorder(),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  // Smoothly animated docked Tablet Right Workbench (kept alive so file tree/diff scroll persists!)
                  _AnimatedTabletPane(
                    open: effectiveTabWorkbenchOpen,
                    snapClose: false,
                    width: effectiveWorkbenchWidth,
                    alignment: Alignment.centerLeft,
                    keepAlive: true,
                    child: RepaintBoundary(
                      child: SessionDetailContent(
                        isTabletPane: true,
                        paneWidth: effectiveWorkbenchWidth,
                        onClose: () => ctrl.setTabletWorkbenchOpen(false),
                        onOpenTerminal: _openTerminal,
                        onOpenWebUi: _openWebUi,
                        onJumpToTurn: _jumpToTurnById,
                        onOpenHostDetail: (id) => _openSettings(
                          initialSection: SettingsSection.hosts,
                          hostDetailId: id,
                        ),
                      ),
                    ),
                  ),
                ],
              ),
              // Apple iPadOS HIG Permanently Anchored Top-Left `sidebar.left` Toggle:
              // stays locked to the exact same `(12 + leftSafePad, headerTopOffset)` coordinates
              // whether the sidebar is expanded or collapsed, mirroring top-right `sidebar.right`
              // 100% symmetrically in size (44x44), Liquid Glass material, stroke, and baseline!
              ValueListenableBuilder<bool>(
                valueListenable: GrassBagAppleNativeUi.macWindowFullScreen,
                builder: (_, isMacFull, __) {
                  final barMetrics = GbViewportMetrics.of(
                    context,
                    isMacFullScreenOverride: isMacFull,
                  );
                  return Positioned(
                    top: barMetrics.headerTopOffset,
                    left: 12 + leftSafePad,
                    child: SizedBox(
                      height: 44,
                      child: GlassBackdropGroup(
                        child: GrassBagGlassBarLayer(
                          tier: shellSlice.glassTier,
                          settingsOverride: _topChromeGlassOverride(
                            context,
                            t,
                            shellSlice.glassTier,
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              SizedBox(
                                width: 44,
                                height: 44,
                                child: Stack(
                                  clipBehavior: Clip.none,
                                  children: [
                                    GrassBagGlassLongPressTrigger(
                                      tier: shellSlice.glassTier,
                                      isCircle: true,
                                      onWillOpen: _closePopoversKeepKeyboard,
                                      menuBuilder: _buildDrawerLongPressMenu,
                                      liftedBuilder: (_) => GrassBagGlassCircleButton(
                                        icon: CupertinoIcons.sidebar_left,
                                        iconSize: 20.0,
                                        useOwnLayer: true,
                                        tier: shellSlice.glassTier,
                                        onTap: () {},
                                      ),
                                      child: _TopFloatingGlassLens(
                                        tier: shellSlice.glassTier,
                                        isCircle: true,
                                        child: GrassBagGlassCircleButton(
                                          key: const ValueKey('top-left-true'),
                                          icon: CupertinoIcons.sidebar_left,
                                          iconSize: 20.0,
                                          useOwnLayer: false,
                                          tooltip: shellSlice.tabletSidebarOpen
                                              ? '收起侧边栏 (⌘\\)'
                                              : '展开侧边栏 (⌘\\)',
                                          tier: shellSlice.glassTier,
                                          onTap: () {
                                            _dismissKeyboardAndPopovers();
                                            final nextOpen = !shellSlice.tabletSidebarOpen;
                                            if (nextOpen &&
                                                !canDualPane &&
                                                shellSlice.tabletWorkbenchOpen) {
                                              ctrl.setTabletWorkbenchOpen(false);
                                            }
                                            ctrl.setTabletSidebarOpen(nextOpen);
                                          },
                                        ),
                                      ),
                                    ),
                                    if (!shellSlice.tabletSidebarOpen)
                                      const Positioned(
                                        top: -1,
                                        right: -1,
                                        child: IgnorePointer(
                                          child: _DrawerButtonStatusBadge(),
                                        ),
                                      ),
                                  ],
                                ),
                              ),
                              if (!shellSlice.tabletSidebarOpen) ...[
                                const SizedBox(width: 10),
                                SizedBox(
                                  width: 44,
                                  height: 44,
                                  child: GrassBagGlassLongPressTrigger(
                                    tier: shellSlice.glassTier,
                                    isCircle: true,
                                    onWillOpen: _closePopoversKeepKeyboard,
                                    menuBuilder: _buildNewChatLongPressMenu,
                                    liftedBuilder: (_) => GrassBagGlassCircleButton(
                                      icon: CupertinoIcons.square_pencil,
                                      iconSize: 19.5,
                                      useOwnLayer: true,
                                      tier: shellSlice.glassTier,
                                      onTap: () {},
                                    ),
                                    child: _TopFloatingGlassLens(
                                      tier: shellSlice.glassTier,
                                      isCircle: true,
                                      child: GrassBagGlassCircleButton(
                                        key: const ValueKey('top-left-tab-new-chat'),
                                        icon: CupertinoIcons.square_pencil,
                                        iconSize: 19.5,
                                        useOwnLayer: false,
                                        tooltip: '新对话 · 长按更多方式',
                                        tier: shellSlice.glassTier,
                                        onTap: () {
                                          _dismissKeyboardAndPopovers();
                                          _requestStartNewChat();
                                        },
                                      ),
                                    ),
                                  ),
                                ),
                              ],
                            ],
                          ),
                        ),
                      ),
                    ),
                  );
                },
              ),
            ],
          )
        : Builder(
            builder: (context) {
              final effectiveDrawerW = math.min(_phoneDrawerWidth, math.max(220.0, screenSize.width - 48.0));
              // Lazily mount the floating phone drawer AFTER Frame 0 (or on first swipe/tap)
              // via a scoped ValueListenableBuilder so prewarm NEVER rebuilds the entire shell!
              final cachedDrawer = ValueListenableBuilder<bool>(
                valueListenable: _phoneDrawerMountedNotifier,
                builder: (context, drawerMounted, _) {
                  if (!drawerMounted) return const SizedBox.shrink();
                  return RepaintBoundary(
                    child: GestureDetector(
                      onHorizontalDragStart: (_) => _beginPhoneDrawerDrag(),
                      onHorizontalDragUpdate: (d) {
                        final rawDelta = d.delta.dx / effectiveDrawerW;
                        final cur = _drawerCtrl.value;
                        _drawerCtrl.value = (cur >= 1.0 && rawDelta > 0)
                            ? (cur + rawDelta * 0.18).clamp(0.0, 1.05)
                            : (cur + rawDelta).clamp(0.0, 1.05);
                      },
                      onHorizontalDragEnd: (d) {
                        final vel = d.velocity.pixelsPerSecond.dx / effectiveDrawerW;
                        if (vel > 0.5) {
                          _animateDrawerTo(1.0, velocity: vel);
                        } else if (vel < -0.5 || _drawerCtrl.value < 0.65) {
                          _animateDrawerTo(0.0, velocity: vel, haptic: true);
                        } else {
                          _animateDrawerTo(1.0, velocity: vel);
                        }
                      },
                      onHorizontalDragCancel: () =>
                          _animateDrawerTo(_drawerCtrl.value > 0.5 ? 1.0 : 0.0),
                      child: SessionsSidebar(
                        isTabletDocked: false,
                        onCloseDrawer: _closePhoneDrawer,
                        backHandlerNotifier: _drawerBackHandler,
                        onOpenTerminal: _openTerminal,
                        onOpenFeatures: _openAllFeatures,
                        onOpenSettings: () => _openSettings(),
                        onOpenHostsSettings: () =>
                            _openSettings(initialSection: SettingsSection.hosts),
                      ),
                    ),
                  );
                },
              );

              return AnimatedBuilder(
                animation: _drawerCtrl,
                child: RepaintBoundary(child: chatStage),
                builder: (context, stageChild) {
                  final rawV = _drawerCtrl.value;
                  final v = rawV.clamp(0.0, 1.0);
                  final overshootPx = ((rawV - 1.0).clamp(0.0, 0.06)) * effectiveDrawerW * 0.45;
                  final drawerActive = v > 0.001;
                  final reduceMotion = GrassBagMotion.reduceMotion(context);
                  final parallaxX = reduceMotion ? 0.0 : (14.0 * v + overshootPx * 0.25);
                  final stageScale = reduceMotion ? 1.0 : (1.0 - 0.024 * v);

                  // Apply compositor-only GPU spatial depth Transform OUTSIDE `RepaintBoundary(child: chatStage)`
                  // so the chat stage recedes gently in 3D depth while keeping 100% cached VRAM layers
                  // (ZERO full-screen glass re-rasterization, ZERO ListView/TextField remounts!).
                  return Stack(
                    children: [
                      Transform(
                        alignment: Alignment.centerRight,
                        transform: Matrix4.identity()
                          ..translateByDouble(parallaxX, 0.0, 0.0, 1.0)
                          ..scaleByDouble(stageScale, stageScale, 1.0, 1.0),
                        child: ExcludeSemantics(
                          excluding: v > _phoneDrawerFocusThreshold,
                          child: FocusScope(
                            canRequestFocus: v <= _phoneDrawerFocusThreshold,
                            child: IgnorePointer(
                              ignoring: v > _phoneDrawerFocusThreshold,
                              child: AndroidRuntimeDrawerScope(
                                open: v > _phoneDrawerFocusThreshold,
                                child: stageChild!,
                              ),
                            ),
                          ),
                        ),
                      ),

                      if (drawerActive)
                        // Interactive Backdrop Scrim tracking linear drawer progress (zero double-easing!).
                        // Release hit-testing in lockstep with `stageChild` once a closing drawer
                        // crosses `_phoneDrawerFocusThreshold` so the main UI responds immediately!
                        Positioned.fill(
                          child: IgnorePointer(
                            ignoring: !_phoneDrawerTargetsOpen && v <= _phoneDrawerFocusThreshold,
                            child: GestureDetector(
                              key: const ValueKey('phone-drawer-scrim'),
                              onTap: _closePhoneDrawer,
                              onHorizontalDragStart: (_) => _beginPhoneDrawerDrag(),
                              onHorizontalDragUpdate: (d) {
                                final rawDelta = d.delta.dx / effectiveDrawerW;
                                final cur = _drawerCtrl.value;
                                _drawerCtrl.value = (cur >= 1.0 && rawDelta > 0)
                                    ? (cur + rawDelta * 0.18).clamp(0.0, 1.05)
                                    : (cur + rawDelta).clamp(0.0, 1.05);
                              },
                              onHorizontalDragEnd: (d) {
                                final vel = d.velocity.pixelsPerSecond.dx / effectiveDrawerW;
                                if (vel > 0.5) {
                                  _animateDrawerTo(1.0, velocity: vel);
                                } else if (vel < -0.5 || _drawerCtrl.value < 0.65) {
                                  _animateDrawerTo(0.0, velocity: vel, haptic: true);
                                } else {
                                  _animateDrawerTo(1.0, velocity: vel);
                                }
                              },
                              onHorizontalDragCancel: () =>
                                  _animateDrawerTo(_drawerCtrl.value > 0.5 ? 1.0 : 0.0),
                              child: ColoredBox(
                                color: Colors.black.withValues(alpha: (t.isDark ? 0.18 : 0.12) * v),
                              ),
                            ),
                          ),
                        ),

                      // Keep phone drawer warm via Offstage + TickerMode so Frame 1 of swipe-open
                      // has ZERO cold-mount hitch while painting ZERO shaders & running ZERO tickers
                      // whenever closed!
                      Positioned(
                        top: 0,
                        bottom: 0,
                        left: 0,
                        width: effectiveDrawerW,
                        child: Offstage(
                          offstage: !drawerActive,
                          child: TickerMode(
                            enabled: drawerActive,
                            child: Transform.translate(
                              offset: Offset(
                                -effectiveDrawerW * (1.0 - v) + (reduceMotion ? 0.0 : overshootPx),
                                0,
                              ),
                              child: cachedDrawer,
                            ),
                          ),
                        ),
                      ),
                    ],
                  );
                },
              );
            },
          );

    final shellTree = ListenableBuilder(
      listenable: _backScopeListenable,
      builder: (context, child) {
        final drawerVisible =
            isTab ? shellSlice.tabletSidebarOpen : _drawerOpenForBackNotifier.value;
        // Only treat composer focus or an active EditableText as focused — passive taps on
        // read-only SelectionArea bubbles must NEVER silently swallow Android Back!
        final primaryFocusCtx = FocusManager.instance.primaryFocus?.context;
        final isEditableFocused = primaryFocusCtx != null &&
            (primaryFocusCtx.widget is EditableText ||
                primaryFocusCtx.findAncestorWidgetOfExactType<EditableText>() != null);
        final anyFocused = _composerFocus.hasFocus || isEditableFocused;
        final hasParentSession = ref.read(appProvider).parentSessionId != null;
        final hasOpenOverlay = (!isTab && _drawerOpenForBackNotifier.value) ||
            _inChatSearchOpen ||
            _plusOpenNotifier.value ||
            _suggestionsOpenNotifier.value ||
            _editingContextNotifier.value != null ||
            (isTab && effectiveTabWorkbenchOpen) ||
            hasParentSession ||
            anyFocused;
        final guardAndroidRootExit =
            !kIsWeb && defaultTargetPlatform == TargetPlatform.android;
        return PopScope(
          canPop: !widget.isSplashCovered && !hasOpenOverlay && !guardAndroidRootExit,
          onPopInvokedWithResult: (didPop, _) {
            if (didPop || widget.isSplashCovered) return;
            // Read live ownership, not the last PopScope build: Back can
            // interrupt an opening drawer before that rebuild.
            if (!isTab && _drawerOpenForBackNotifier.value) {
              final handledInsideDrawer = _drawerCtrl.value > 0.05 &&
                  (_drawerBackHandler.value?.call() ?? false);
              if (handledInsideDrawer) return;
              _closePhoneDrawer();
              return;
            }
            if (_inChatSearchOpen) {
              _closeInChatSearch();
              return;
            }
            if (_plusOpenNotifier.value) {
              _plusOpenNotifier.value = false;
              return;
            }
            if (_suggestionsOpenNotifier.value) {
              _suggestionsOpenNotifier.value = false;
              return;
            }
            if (anyFocused) {
              // Android's IME handles its own Back, but can leave the composer
              // focused. Do not make the next Back dismiss that hidden focus
              // a second time. Keep focus-only Back for other fields, visible
              // keyboards, and composer focus that never opened the soft IME.
              final dismissedByAndroid = guardAndroidRootExit &&
                  _composerFocus.hasFocus &&
                  _androidComposerHadSoftKeyboard &&
                  !_hasSoftKeyboardInset;
              _dismissKeyboardAndPopovers();
              if (!dismissedByAndroid) return;
              // Back after typing is the first navigation Back, never an
              // earlier root-exit confirmation from before the keyboard.
              _lastBackPressedAt = null;
            }
            if (_editingContextNotifier.value != null) {
              final editCtx = _editingContextNotifier.value!;
              final curSerialized = _composerCtrl.serializedText.trim();
              final origClean = GrassBagController.splitLeadingMarkdownQuote(editCtx.originalText)
                  .body
                  .trim();
              if (curSerialized.isNotEmpty &&
                  curSerialized != editCtx.originalText.trim() &&
                  curSerialized != origClean) {
                unawaited(() async {
                  final ok = await showGrassBagConfirmDialog(
                    context,
                    title: '放弃对消息的修改？',
                    message: '你已修改了这条历史消息的内容，退出编辑将恢复原有草稿。',
                    confirmLabel: '放弃修改',
                    isDestructive: true,
                  );
                  if (ok && mounted) _cancelEditingTurn();
                }());
              } else {
                _cancelEditingTurn();
              }
              return;
            }
            if (isTab && effectiveTabWorkbenchOpen) {
              ctrl.setTabletWorkbenchOpen(false);
              return;
            }
            if (isTab && drawerVisible) {
              final handledInsideDrawer = _drawerBackHandler.value?.call() ?? false;
              if (handledInsideDrawer) return;
            }
            if (ref.read(appProvider).parentSessionId != null) {
              ctrl.returnToParentSession();
              return;
            }
            if (guardAndroidRootExit) {
              final now = DateTime.now();
              if (_lastBackPressedAt == null ||
                  now.difference(_lastBackPressedAt!) > const Duration(seconds: 2)) {
                _lastBackPressedAt = now;
                ctrl.showToast('再按一次返回退出 GrassBag', tone: ToastTone.info);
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
          child: child!,
        );
      },
      child: CallbackShortcuts(
      bindings: <ShortcutActivator, VoidCallback>{
        const SingleActivator(LogicalKeyboardKey.keyN, meta: true): () {
          if (_inChatSearchOpen) _closeInChatSearch();
          if (!isTab && (_phoneDrawerTargetsOpen || _drawerCtrl.value > 0.05)) _closePhoneDrawer();
          _requestStartNewChat();
        },
        if (!GrassBagAppleNativeUi.isApplePlatform)
          const SingleActivator(LogicalKeyboardKey.keyN, control: true): () {
            if (_inChatSearchOpen) _closeInChatSearch();
            if (!isTab && (_phoneDrawerTargetsOpen || _drawerCtrl.value > 0.05)) _closePhoneDrawer();
            _requestStartNewChat();
          },
        const SingleActivator(LogicalKeyboardKey.keyN, meta: true, shift: true): () {
          if (_inChatSearchOpen) _closeInChatSearch();
          if (!isTab && (_phoneDrawerTargetsOpen || _drawerCtrl.value > 0.05)) _closePhoneDrawer();
          ctrl.toggleTemporaryChatMode();
        },
        if (!GrassBagAppleNativeUi.isApplePlatform)
          const SingleActivator(LogicalKeyboardKey.keyN, control: true, shift: true): () {
            if (_inChatSearchOpen) _closeInChatSearch();
            if (!isTab && (_phoneDrawerTargetsOpen || _drawerCtrl.value > 0.05)) _closePhoneDrawer();
            ctrl.toggleTemporaryChatMode();
          },
        const SingleActivator(LogicalKeyboardKey.keyF, meta: true): _openInChatSearch,
        if (!GrassBagAppleNativeUi.isApplePlatform)
          const SingleActivator(LogicalKeyboardKey.keyF, control: true): _openInChatSearch,
        const SingleActivator(LogicalKeyboardKey.keyB, meta: true): () {
          if (isTab) {
            ctrl.setTabletSidebarOpen(!shellSlice.tabletSidebarOpen);
          } else if (_phoneDrawerTargetsOpen || _drawerCtrl.value > 0.5) {
            _closePhoneDrawer();
          } else {
            _openPhoneDrawer();
          }
        },
        const SingleActivator(LogicalKeyboardKey.backslash, meta: true): () {
          if (isTab) {
            ctrl.setTabletSidebarOpen(!shellSlice.tabletSidebarOpen);
          }
        },
        if (!GrassBagAppleNativeUi.isApplePlatform)
          const SingleActivator(LogicalKeyboardKey.backslash, control: true): () {
            if (isTab) {
              ctrl.setTabletSidebarOpen(!shellSlice.tabletSidebarOpen);
            }
          },
        const SingleActivator(LogicalKeyboardKey.keyK, meta: true): _openCommandPalette,
        if (!GrassBagAppleNativeUi.isApplePlatform)
          const SingleActivator(LogicalKeyboardKey.keyK, control: true): _openCommandPalette,
        if (!GrassBagAppleNativeUi.isApplePlatform)
          const SingleActivator(LogicalKeyboardKey.keyB, control: true): () {
            if (isTab) {
              ctrl.setTabletSidebarOpen(!shellSlice.tabletSidebarOpen);
            } else if (_phoneDrawerTargetsOpen || _drawerCtrl.value > 0.5) {
              _closePhoneDrawer();
            } else {
              _openPhoneDrawer();
            }
          },
        const SingleActivator(LogicalKeyboardKey.keyB, meta: true, alt: true): () {
          if (isTab) {
            ctrl.setTabletWorkbenchOpen(!shellSlice.tabletWorkbenchOpen);
          }
        },
        const SingleActivator(LogicalKeyboardKey.keyJ, meta: true): _openTerminal,
        const SingleActivator(LogicalKeyboardKey.keyO, meta: true, shift: true):
            _showTurnOutlineSheet,
        const SingleActivator(LogicalKeyboardKey.period, meta: true): () {
          final cur = ref.read(appProvider);
          if (cur.isStreaming && !cur.isStopping) {
            ctrl.cancelStreaming();
          }
        },
        const SingleActivator(LogicalKeyboardKey.comma, meta: true): () => _openSettings(),
        if (!GrassBagAppleNativeUi.isApplePlatform)
          const SingleActivator(LogicalKeyboardKey.comma, control: true): () => _openSettings(),
        const SingleActivator(LogicalKeyboardKey.keyL, meta: true): () {
          if (!isTab && (_phoneDrawerTargetsOpen || _drawerCtrl.value > 0.05)) {
            _closePhoneDrawer();
            WidgetsBinding.instance.addPostFrameCallback((_) {
              if (mounted) _composerFocus.requestFocus();
            });
          } else {
            _composerFocus.requestFocus();
          }
        },
        if (!GrassBagAppleNativeUi.isApplePlatform)
          const SingleActivator(LogicalKeyboardKey.keyL, control: true): () {
            if (!isTab && (_phoneDrawerTargetsOpen || _drawerCtrl.value > 0.05)) {
              _closePhoneDrawer();
              WidgetsBinding.instance.addPostFrameCallback((_) {
                if (mounted) _composerFocus.requestFocus();
              });
            } else {
              _composerFocus.requestFocus();
            }
          },
        const SingleActivator(LogicalKeyboardKey.keyM, meta: true, shift: true): () {
          _dismissKeyboardAndPopovers();
          showModelSheet(
            context,
            ref,
            onOpenModelSettings: () => _openSettings(initialSection: SettingsSection.model),
          );
        },
        if (!GrassBagAppleNativeUi.isApplePlatform)
          const SingleActivator(LogicalKeyboardKey.keyM, control: true, shift: true): () {
            _dismissKeyboardAndPopovers();
            showModelSheet(
              context,
              ref,
              onOpenModelSettings: () => _openSettings(initialSection: SettingsSection.model),
            );
          },
        const SingleActivator(LogicalKeyboardKey.arrowUp, alt: true): () {
          final primaryCtx = FocusManager.instance.primaryFocus?.context;
          final activeEditable = primaryCtx?.findAncestorStateOfType<EditableTextState>();
          final activeComposing = activeEditable?.currentTextEditingValue.composing ??
              (_composerFocus.hasFocus ? _composerCtrl.value.composing : TextRange.empty);
          if (activeComposing.isValid && !activeComposing.isCollapsed) return;
          _stepToAdjacentTurn(-1);
        },
        const SingleActivator(LogicalKeyboardKey.arrowDown, alt: true): () {
          final primaryCtx = FocusManager.instance.primaryFocus?.context;
          final activeEditable = primaryCtx?.findAncestorStateOfType<EditableTextState>();
          final activeComposing = activeEditable?.currentTextEditingValue.composing ??
              (_composerFocus.hasFocus ? _composerCtrl.value.composing : TextRange.empty);
          if (activeComposing.isValid && !activeComposing.isCollapsed) return;
          _stepToAdjacentTurn(1);
        },
        const SingleActivator(LogicalKeyboardKey.escape): () {
          // CRITICAL CJK IME guard: let Escape dismiss Pinyin/Kana candidate popups in ANY
          // focused text field (composer, drawer search, or in-chat search) before app actions!
          final primaryCtx = FocusManager.instance.primaryFocus?.context;
          final activeEditable = primaryCtx?.findAncestorStateOfType<EditableTextState>();
          final activeComposing = activeEditable?.currentTextEditingValue.composing ??
              (_composerFocus.hasFocus ? _composerCtrl.value.composing : TextRange.empty);
          if (activeComposing.isValid && !activeComposing.isCollapsed) {
            return;
          }
          if (_inChatSearchOpen) {
            _closeInChatSearch();
            return;
          }
          final drawerVisible = isTab
              ? shellSlice.tabletSidebarOpen
              : (_phoneDrawerTargetsOpen || _drawerCtrl.value > 0.05);
          if (!isTab && _drawerCtrl.value > 0.05 && _drawerBackHandler.value?.call() == true) {
            return;
          }
          if (!isTab && drawerVisible) {
            _closePhoneDrawer();
          } else if (_suggestionsOpenNotifier.value) {
            _suggestionsOpenNotifier.value = false;
          } else if (_plusOpenNotifier.value) {
            _plusOpenNotifier.value = false;
          } else if (_editingContextNotifier.value != null) {
            _cancelEditingTurn();
          } else if (isTab && effectiveTabWorkbenchOpen) {
            ctrl.setTabletWorkbenchOpen(false);
          } else if (isTab && drawerVisible && _drawerBackHandler.value?.call() == true) {
            return;
          } else {
            final cur = ref.read(appProvider);
            final hasTakeover = cur.pendingApprovalCommand != null ||
                cur.activeQuestion != null ||
                cur.activeCordisRequest != null;
            if (cur.isStreaming && !cur.isStopping && !hasTakeover) {
              // Flush latest composer text immediately so Stop restoring queued messages
              // merges cleanly with typing done within the 400ms debounce window!
              final draftToFlush =
          _editingContextNotifier.value?.stashedDraft ?? _composerCtrl.serializedText;
              ctrl.setComposerDraftForActiveHost(draftToFlush);
              ctrl.cancelStreaming();
            }
          }
        },
      },
      child: Focus(
        focusNode: _shellShortcutFocus,
        autofocus: true,
        canRequestFocus: true,
        child: GrassBagGlassPage(
        child: Scaffold(
          backgroundColor: Colors.transparent,
          resizeToAvoidBottomInset: false,
          body: _ImeMotionCoordinator(
            protectMessages: !shellSlice.isEmptyChat,
            child: Stack(
              children: [
                mainBody,
                // Bottom-Centered Liquid Glass Toast isolated from GrassBagShell viewInsets rebuilds!
                _KeyboardAwareToastSlot(
                  baseComposerBottom: baseComposerBottom,
                  plusOpenNotifier: _plusOpenNotifier,
                  suggestionsOpenNotifier: _suggestionsOpenNotifier,
                  composerHeightNotifier: _composerHeightNotifier,
                  drawerOpenNotifier: _drawerOpenForBackNotifier,
                ),
              ],
            ),
          ),
        ),
      ),
      ),
      ),
    );

    if (!GrassBagAppleNativeUi.isMacOs || GrassBagAppleNativeUi.isTestBinding) {
      return shellTree;
    }

    return PlatformMenuBar(
      menus: <PlatformMenuItem>[
        PlatformMenu(
          label: 'GrassBag',
          menus: <PlatformMenuItem>[
            if (PlatformProvidedMenuItem.hasMenu(PlatformProvidedMenuItemType.about))
              const PlatformProvidedMenuItem(type: PlatformProvidedMenuItemType.about),
            PlatformMenuItemGroup(
              members: <PlatformMenuItem>[
                PlatformMenuItem(
                  label: '设置…',
                  shortcut: const SingleActivator(LogicalKeyboardKey.comma, meta: true),
                  onSelected: () => _openSettings(),
                ),
              ],
            ),
            if (PlatformProvidedMenuItem.hasMenu(PlatformProvidedMenuItemType.servicesSubmenu))
              const PlatformMenuItemGroup(
                members: <PlatformMenuItem>[
                  PlatformProvidedMenuItem(type: PlatformProvidedMenuItemType.servicesSubmenu),
                ],
              ),
            PlatformMenuItemGroup(
              members: <PlatformMenuItem>[
                if (PlatformProvidedMenuItem.hasMenu(PlatformProvidedMenuItemType.hide))
                  const PlatformProvidedMenuItem(type: PlatformProvidedMenuItemType.hide),
                if (PlatformProvidedMenuItem.hasMenu(
                  PlatformProvidedMenuItemType.hideOtherApplications,
                ))
                  const PlatformProvidedMenuItem(
                    type: PlatformProvidedMenuItemType.hideOtherApplications,
                  ),
                if (PlatformProvidedMenuItem.hasMenu(
                  PlatformProvidedMenuItemType.showAllApplications,
                ))
                  const PlatformProvidedMenuItem(
                    type: PlatformProvidedMenuItemType.showAllApplications,
                  ),
              ],
            ),
            if (PlatformProvidedMenuItem.hasMenu(PlatformProvidedMenuItemType.quit))
              const PlatformMenuItemGroup(
                members: <PlatformMenuItem>[
                  PlatformProvidedMenuItem(type: PlatformProvidedMenuItemType.quit),
                ],
              ),
          ],
        ),
        PlatformMenu(
          label: '文件',
          menus: <PlatformMenuItem>[
            PlatformMenuItemGroup(
              members: <PlatformMenuItem>[
                PlatformMenuItem(
                  label: '新建对话',
                  shortcut: const SingleActivator(LogicalKeyboardKey.keyN, meta: true),
                  onSelected: _requestStartNewChat,
                ),
                PlatformMenuItem(
                  label: shellSlice.isTemporaryChat ? '退出临时聊天' : '新建临时聊天',
                  shortcut: const SingleActivator(
                    LogicalKeyboardKey.keyN,
                    meta: true,
                    shift: true,
                  ),
                  onSelected: ctrl.toggleTemporaryChatMode,
                ),
              ],
            ),
            PlatformMenuItemGroup(
              members: <PlatformMenuItem>[
                PlatformMenuItem(
                  label: '添加附件文件…',
                  shortcut: const SingleActivator(LogicalKeyboardKey.keyU, meta: true),
                  onSelected: () => ctrl.pickComposerAttachment(source: 'file'),
                ),
              ],
            ),
          ],
        ),
        PlatformMenu(
          label: '视图',
          menus: <PlatformMenuItem>[
            PlatformMenuItemGroup(
              members: <PlatformMenuItem>[
                PlatformMenuItem(
                  label: shellSlice.tabletSidebarOpen ? '收起侧边栏' : '显示侧边栏',
                  shortcut: const SingleActivator(LogicalKeyboardKey.keyB, meta: true),
                  onSelected: () {
                    if (isTab) {
                      ctrl.setTabletSidebarOpen(!shellSlice.tabletSidebarOpen);
                    } else if (_phoneDrawerTargetsOpen || _drawerCtrl.value > 0.5) {
                      _closePhoneDrawer();
                    } else {
                      _openPhoneDrawer();
                    }
                  },
                ),
                if (isTab)
                  PlatformMenuItem(
                    label: shellSlice.tabletWorkbenchOpen ? '收起右侧工作台' : '显示右侧工作台',
                    shortcut: const SingleActivator(
                      LogicalKeyboardKey.keyB,
                      meta: true,
                      alt: true,
                    ),
                    onSelected: () =>
                        ctrl.setTabletWorkbenchOpen(!shellSlice.tabletWorkbenchOpen),
                  ),
              ],
            ),
            PlatformMenuItemGroup(
              members: <PlatformMenuItem>[
                PlatformMenuItem(
                  label: '对话内查找…',
                  shortcut: const SingleActivator(LogicalKeyboardKey.keyF, meta: true),
                  onSelected: _openInChatSearch,
                ),
                PlatformMenuItem(
                  label: '打开终端',
                  shortcut: const SingleActivator(LogicalKeyboardKey.keyJ, meta: true),
                  onSelected: _openTerminal,
                ),
                PlatformMenuItem(
                  label: '对话大纲',
                  shortcut: const SingleActivator(
                    LogicalKeyboardKey.keyO,
                    meta: true,
                    shift: true,
                  ),
                  onSelected: _showTurnOutlineSheet,
                ),
              ],
            ),
            if (PlatformProvidedMenuItem.hasMenu(PlatformProvidedMenuItemType.toggleFullScreen))
              const PlatformMenuItemGroup(
                members: <PlatformMenuItem>[
                  PlatformProvidedMenuItem(type: PlatformProvidedMenuItemType.toggleFullScreen),
                ],
              ),
          ],
        ),
        PlatformMenu(
          label: '对话',
          menus: <PlatformMenuItem>[
            PlatformMenuItemGroup(
              members: <PlatformMenuItem>[
                PlatformMenuItem(
                  label: '切换模型…',
                  shortcut: const SingleActivator(
                    LogicalKeyboardKey.keyM,
                    meta: true,
                    shift: true,
                  ),
                  onSelected: () {
                    _dismissKeyboardAndPopovers();
                    showModelSheet(
                      context,
                      ref,
                      onOpenModelSettings: () =>
                          _openSettings(initialSection: SettingsSection.model),
                    );
                  },
                ),
                PlatformMenuItem(
                  label: '切换或管理主机…',
                  shortcut: const SingleActivator(
                    LogicalKeyboardKey.keyH,
                    meta: true,
                    shift: true,
                  ),
                  onSelected: () => _openSettings(initialSection: SettingsSection.hosts),
                ),
              ],
            ),
            PlatformMenuItemGroup(
              members: <PlatformMenuItem>[
                PlatformMenuItem(
                  label: '停止生成',
                  shortcut: const SingleActivator(LogicalKeyboardKey.period, meta: true),
                  onSelected: ref.read(appProvider).isStreaming ? ctrl.cancelStreaming : null,
                ),
              ],
            ),
          ],
        ),
        PlatformMenu(
          label: '窗口',
          menus: <PlatformMenuItem>[
            if (PlatformProvidedMenuItem.hasMenu(PlatformProvidedMenuItemType.minimizeWindow))
              const PlatformProvidedMenuItem(type: PlatformProvidedMenuItemType.minimizeWindow),
            if (PlatformProvidedMenuItem.hasMenu(PlatformProvidedMenuItemType.zoomWindow))
              const PlatformProvidedMenuItem(type: PlatformProvidedMenuItemType.zoomWindow),
            if (PlatformProvidedMenuItem.hasMenu(
              PlatformProvidedMenuItemType.arrangeWindowsInFront,
            ))
              const PlatformMenuItemGroup(
                members: <PlatformMenuItem>[
                  PlatformProvidedMenuItem(
                    type: PlatformProvidedMenuItemType.arrangeWindowsInFront,
                  ),
                ],
              ),
          ],
        ),
      ],
      child: shellTree,
    );
  }
}

/// Custom [ScrollController] whose [ScrollPosition] consumes queued IME tail-growth deltas
/// synchronously inside `applyContentDimensions` — BEFORE the frame paints — completely
/// eliminating the 1-frame sawtooth vibration between rising Composer and chat bubbles!
class _ImeLockStepScrollController extends ScrollController {
  bool allowImeAnchor = true;

  /// When true, incremental streaming content growth locks 0-frame smoothly inside
  /// `correctForNewDimensions` without any lagging ticker tug or rubber-band bounce.
  bool stickToBottom = false;

  /// When true (briefly after expanding live thinking), routes streaming height growth
  /// through the smooth live-target ease-out chase instead of snapping synchronously.
  bool preferSmoothChase = false;

  /// When true (briefly after expanding a historical/completed thinking block or tool),
  /// suppresses idle bottom-snap so historical expansions never yank the viewport down.
  bool suppressIdleBottomSnap = false;

  /// Fired if a single frame grows by >180px while [stickToBottom] is true so the
  /// shell can perform one smooth glide instead of an abrupt jump.
  VoidCallback? onLargeStreamGrowth;
  double _pendingHistoryShift = 0;

  void queueHistoryShift(double delta) => _pendingHistoryShift = delta;
  void clearPendingHistoryShift() => _pendingHistoryShift = 0;

  void queueImeAnchorDelta(double delta, {bool keyboardAtRest = false}) {
    if (delta.abs() <= 0.05) return;
    if (!hasClients || positions.length != 1) return;
    final pos = position;
    if (pos is _ImeLockStepScrollPosition) {
      pos.queueImeAnchorDelta(delta, keyboardAtRest: keyboardAtRest);
    }
  }

  void notifyImeAtRest() {
    if (!hasClients) return;
    for (final pos in positions) {
      if (pos is _ImeLockStepScrollPosition) {
        pos.notifyImeAtRest();
      }
    }
  }

  void clearPendingImeAnchor() {
    if (!hasClients) return;
    for (final pos in positions) {
      if (pos is _ImeLockStepScrollPosition) {
        pos.clearPendingImeAnchor();
      }
    }
  }

  bool get isUserDrivenScroll {
    if (!hasClients || positions.length != 1) return false;
    final pos = position;
    return pos is _ImeLockStepScrollPosition && pos.isUserDrivenActivity;
  }

  /// Immediately stops residual upward ballistic fling momentum when the user sends a message
  /// or taps Scroll-to-Bottom, so auto-follow re-engages without waiting for fling decay.
  void cancelMomentumAndHold() {
    if (!hasClients || positions.length != 1) return;
    final pos = position;
    if (pos is _ImeLockStepScrollPosition) {
      pos.cancelMomentumAndHold();
    }
  }

  /// Advances scroll offset smoothly during 60/120Hz stream auto-follow without tearing down
  /// ScrollActivity or blasting 360 Start/Update/End notifications per second via `jumpTo`.
  void chaseTo(double targetPixels) {
    if (!hasClients || positions.length != 1) return;
    final pos = position;
    if (pos is _ImeLockStepScrollPosition) {
      pos.chaseTo(targetPixels);
    } else {
      jumpTo(targetPixels);
    }
  }

  @override
  ScrollPosition createScrollPosition(
    ScrollPhysics physics,
    ScrollContext context,
    ScrollPosition? oldPosition,
  ) {
    return _ImeLockStepScrollPosition(
      controller: this,
      physics: physics,
      context: context,
      initialPixels: initialScrollOffset,
      keepScrollOffset: keepScrollOffset,
      oldPosition: oldPosition,
      debugLabel: debugLabel,
    );
  }
}

class _ImeLockStepScrollPosition extends ScrollPositionWithSingleContext {
  _ImeLockStepScrollPosition({
    required this.controller,
    required super.physics,
    required super.context,
    super.initialPixels,
    super.keepScrollOffset,
    super.oldPosition,
    super.debugLabel,
  });

  final _ImeLockStepScrollController controller;
  double _pendingImeAnchorDelta = 0.0;
  bool _imeAnchorLatched = false;
  bool _imeClosingToRest = false;

  void queueImeAnchorDelta(double delta, {bool keyboardAtRest = false}) {
    // On short conversations where `maxScrollExtent` is already 0, never accumulate stale
    // negative closing deltas that would cancel out the next keyboard-open cycle!
    if (delta < 0 && hasContentDimensions && maxScrollExtent <= minScrollExtent + 0.1) {
      _pendingImeAnchorDelta = 0.0;
      if (keyboardAtRest) {
        _imeAnchorLatched = false;
        _imeClosingToRest = false;
      }
      return;
    }
    if (_pendingImeAnchorDelta != 0.0 && (_pendingImeAnchorDelta > 0) != (delta > 0)) {
      _pendingImeAnchorDelta = delta;
    } else {
      _pendingImeAnchorDelta += delta;
    }
    if (keyboardAtRest) {
      _imeClosingToRest = true;
    } else if (delta > 0.05) {
      _imeClosingToRest = false;
    }
  }

  void notifyImeAtRest() {
    _imeAnchorLatched = false;
    _imeClosingToRest = false;
    if (_pendingImeAnchorDelta < 0 &&
        hasContentDimensions &&
        maxScrollExtent <= minScrollExtent + 0.1) {
      _pendingImeAnchorDelta = 0.0;
    }
  }

  void clearPendingImeAnchor() {
    _pendingImeAnchorDelta = 0.0;
    _imeAnchorLatched = false;
    _imeClosingToRest = false;
  }

  bool get isUserDrivenActivity =>
      activity is DragScrollActivity || activity is BallisticScrollActivity;

  void cancelMomentumAndHold() {
    if (activity is BallisticScrollActivity) {
      goIdle();
    }
  }

  void chaseTo(double targetPixels) {
    if (!hasPixels ||
        !hasContentDimensions ||
        isUserDrivenActivity ||
        activity is DrivenScrollActivity) {
      return;
    }
    final clamped = targetPixels.clamp(minScrollExtent, maxScrollExtent);
    if ((clamped - pixels).abs() <= 0.01) return;
    forcePixels(clamped);
  }

  @override
  double applyBoundaryConditions(double value) => super.applyBoundaryConditions(value);

  @override
  bool correctForNewDimensions(
    ScrollMetrics oldPosition,
    ScrollMetrics newPosition,
  ) {
    // Always use live `this.pixels` (NOT `oldPosition.pixels`!): `ScrollPosition._lastMetrics`
    // is not updated by `forcePixels()` (`chaseTo`), so `oldPosition.pixels` can lag behind
    // live scroll progress after streaming auto-follow and falsely fail bottom-anchor checks!
    final currentPixels = hasPixels ? pixels : oldPosition.pixels;
    final historyShift = controller._pendingHistoryShift;
    if (historyShift > 0 && hasPixels) {
      controller.clearPendingHistoryShift();
      final target = (currentPixels - historyShift)
          .clamp(newPosition.minScrollExtent, newPosition.maxScrollExtent);
      if ((target - currentPixels).abs() > 0.05) {
        correctPixels(target);
        return false;
      }
    }

    if (_pendingImeAnchorDelta.abs() > 0.05) {
      // Some windows both resize and report a residual inset in the same
      // frame. The tail accounts only for the latter. Consume the viewport
      // change here as well, exactly once, before returning from layout.
      final viewportDelta = oldPosition.hasViewportDimension && newPosition.hasViewportDimension
          ? oldPosition.viewportDimension - newPosition.viewportDimension
          : 0.0;
      final delta = _pendingImeAnchorDelta + viewportDelta;
      final closingToRest = _imeClosingToRest;
      _pendingImeAnchorDelta = 0.0;
      _imeClosingToRest = false;
      if (!isUserDrivenActivity &&
          oldPosition.hasContentDimensions &&
          oldPosition.hasPixels) {
        final prevMax = oldPosition.maxScrollExtent;
        final distFromPrevBottom =
            (prevMax - currentPixels).clamp(0.0, double.infinity);
        // Visually at/near the bottom:
        // - Always avoid covering the bottom reply when already tight at bottom (`<= 72px`)
        //   or on short chats (`prevMax <= 12px`), even if a slight earlier brush toggled
        //   `_userScrolledAway` or Android reopened an already-focused field.
        // - When `allowImeAnchor` is armed (normal at-bottom / post-reply state), cover the
        //   full bottom-dock clearance band (`<= 180px`, exceeding the 120px "scroll to bottom"
        //   button threshold) and latch across the entire IME flight so mid-rise frames never drop!
        final nearBottomStrict = prevMax <= 12.0 || distFromPrevBottom <= 72.0;
        final nearBottomAnchored =
            controller.allowImeAnchor && distFromPrevBottom <= 180.0;
        // The user may tap while the final Markdown block is still growing,
        // before the streaming chase catches up. In that case the previous
        // bottom remains owned by the app, not a user reading older turns.
        final followingLiveTail = controller.allowImeAnchor &&
            controller.stickToBottom && activity is IdleScrollActivity;
        final wasBottomAnchored =
            _imeAnchorLatched || nearBottomStrict || nearBottomAnchored || followingLiveTail;
        if (wasBottomAnchored) {
          if (delta > 0.05 && newPosition.maxScrollExtent > prevMax + 0.1) {
            _imeAnchorLatched = true;
            final growth = newPosition.maxScrollExtent - prevMax;
            final pinned = followingLiveTail ||
                (controller.allowImeAnchor &&
                    distFromPrevBottom <= 1.5 &&
                    activity is IdleScrollActivity);
            final nextPixels = pinned
                ? newPosition.maxScrollExtent
                : (currentPixels + math.min(delta, growth)).clamp(
                    newPosition.minScrollExtent,
                    newPosition.maxScrollExtent,
                  );
            if (controller.stickToBottom &&
                activity is! DrivenScrollActivity &&
                (newPosition.maxScrollExtent - nextPixels) > 1.5) {
              controller.onLargeStreamGrowth?.call();
            }
            if ((nextPixels - pixels).abs() > 0.1) {
              correctPixels(nextPixels);
              // Returning `false` tells `RenderViewport.performLayout()` to re-run
              // layout immediately at `nextPixels` on this exact frame (zero 1-frame lag!).
              return false;
            }
          } else if (delta < -0.05 && newPosition.maxScrollExtent < prevMax - 0.1) {
            final shrink = prevMax - newPosition.maxScrollExtent;
            final shift = math.min(-delta, shrink);
            final nextPixels = (currentPixels - shift).clamp(
              newPosition.minScrollExtent,
              newPosition.maxScrollExtent,
            );
            if (closingToRest) {
              _imeAnchorLatched = false;
            }
            if ((nextPixels - pixels).abs() > 0.1) {
              correctPixels(nextPixels);
              return false;
            }
          } else if (closingToRest) {
            _imeAnchorLatched = false;
          }
        } else if (closingToRest) {
          _imeAnchorLatched = false;
        }
      } else if (closingToRest) {
        _imeAnchorLatched = false;
      }
    }
    // A final markdown/image layout may finish long after the stream settle
    // timer. When the previous frame was genuinely pinned, follow that change
    // even if the field already has focus and the keyboard has not reopened yet.
    // No ticker, repeated frame callbacks or threshold-based history jumps.
    if (!controller.stickToBottom &&
        !controller.suppressIdleBottomSnap &&
        controller.allowImeAnchor &&
        activity is IdleScrollActivity &&
        oldPosition.hasContentDimensions &&
        newPosition.hasContentDimensions &&
        (oldPosition.maxScrollExtent - currentPixels).abs() <= 1.5 &&
        newPosition.maxScrollExtent > oldPosition.maxScrollExtent + 0.1 &&
        (newPosition.maxScrollExtent - pixels).abs() > 0.1) {
      correctPixels(newPosition.maxScrollExtent);
      return false;
    }
    // Also keep bottom messages clear when the viewport itself shrinks vertically (e.g.
    // split-screen, foldables, mobile Web virtual keyboard, or non-edge-to-edge adjustResize).
    if (!isUserDrivenActivity &&
        oldPosition.hasContentDimensions &&
        oldPosition.hasPixels &&
        oldPosition.hasViewportDimension &&
        newPosition.hasViewportDimension) {
      final viewportShrink =
          oldPosition.viewportDimension - newPosition.viewportDimension;
      final prevMax = oldPosition.maxScrollExtent;
      if (viewportShrink > 0.5 && newPosition.maxScrollExtent > prevMax + 0.1) {
        final distFromPrevBottom =
            (prevMax - currentPixels).clamp(0.0, double.infinity);
        final nearBottomStrict = prevMax <= 12.0 || distFromPrevBottom <= 72.0;
        final nearBottomAnchored =
            controller.allowImeAnchor && distFromPrevBottom <= 180.0;
        if (_imeAnchorLatched || nearBottomStrict || nearBottomAnchored) {
          final growth = newPosition.maxScrollExtent - prevMax;
          final shift = math.min(viewportShrink, growth);
          final nextPixels = (currentPixels + shift).clamp(
            newPosition.minScrollExtent,
            newPosition.maxScrollExtent,
          );
          if ((nextPixels - pixels).abs() > 0.1) {
            correctPixels(nextPixels);
            return false;
          }
        }
      }
    }
    // Prevent SliverList lazy-estimate shrink from stranding `pixels` past `maxScrollExtent`
    // when idle (NEVER force a 2nd RenderViewport.performLayout() mid-drag/fling on Android!).
    if (newPosition.hasContentDimensions &&
        hasPixels &&
        pixels > newPosition.maxScrollExtent + 0.5 &&
        !isUserDrivenActivity) {
      correctPixels(newPosition.maxScrollExtent);
      return false;
    }
    // Streaming bottom follow: 0-frame lockstep for normal line wraps (`<=64px` when already
    // close to bottom), handing off larger bursts (`>64px`) OR mid-chase gaps to the continuous
    // live-target vsync chase ticker so auto-follow NEVER deadlocks or jumps abruptly!
    if (controller.stickToBottom &&
        !isUserDrivenActivity &&
        activity is! DrivenScrollActivity &&
        oldPosition.hasContentDimensions &&
        oldPosition.hasPixels) {
      final prevMax = oldPosition.maxScrollExtent;
      final nextMax = newPosition.maxScrollExtent;
      final growth = nextMax - prevMax;
      final distFromPrevBottom =
          (prevMax - currentPixels).clamp(0.0, double.infinity);
      if (growth > 0.1) {
        final tightAtBottom = prevMax <= 12.0 || distFromPrevBottom <= 48.0;
        if (tightAtBottom && growth <= 64.0 && !controller.preferSmoothChase) {
          if ((nextMax - pixels).abs() > 0.1) {
            correctPixels(nextMax);
            return false;
          }
        } else {
          controller.onLargeStreamGrowth?.call();
        }
      } else if (growth < -0.1) {
        // Keep bottom-pinned scroll smoothly anchored when `_TurnProcessBlock` auto-folds
        // on the first assistant token so visible prose lines never bounce vertically!
        final tightAtBottom = distFromPrevBottom <= 32.0;
        if (tightAtBottom && growth >= -96.0) {
          if ((nextMax - pixels).abs() > 0.1) {
            correctPixels(nextMax);
            return false;
          }
        }
      }
    }
    return super.correctForNewDimensions(oldPosition, newPosition);
  }
}

/// Immutable handle of 120Hz IME spring listenables shared via [_ImeMotionScope]
/// (`updateShouldNotify => false` so zero shell/chat widgets rebuild on keyboard ticks!).
class _ImeMotionData {
  _ImeMotionData({
    required this.insetNotifier,
    required this.physicalInsetNotifier,
    required this.openProgressNotifier,
    required this.knownKeyboardHeightNotifier,
  });

  /// Smooth logical-pixel keyboard inset: locks 1:1 to continuous OS animations and
  /// glides via critically-damped iOS 26 spring whenever Android OEM IMEs jump or resize!
  final ValueListenable<double> insetNotifier;

  /// Region physically covered by the OS. A snap-close can expose pixels
  /// immediately even while the composer is still animating to its rest spot.
  final ValueListenable<double> physicalInsetNotifier;

  /// Independent 0.0 (closed) → 1.0 (open) critically-damped choreography spring driving
  /// the Empty Stage monotonic hero glide & staggered 4-card cascade with zero twitching.
  final ValueListenable<double> openProgressNotifier;

  /// Remembered full open keyboard height (default 300px) so Empty Stage centering stays
  /// rock-steady even if OEM suggestion bars nudge inset height mid-session.
  final ValueListenable<double> knownKeyboardHeightNotifier;
}

class _ImeMotionScope extends InheritedWidget {
  const _ImeMotionScope({
    required this.data,
    required super.child,
  });

  final _ImeMotionData data;

  static _ImeMotionData? of(BuildContext context) {
    return context.getInheritedWidgetOfExactType<_ImeMotionScope>()?.data;
  }

  @override
  bool updateShouldNotify(covariant _ImeMotionScope oldWidget) => false;
}

/// Single isolated subscriber to `MediaQuery.viewInsetsOf(context).bottom` for the main
/// stage. Translates noisy/snap Android IME transitions into silky 120Hz critically-damped
/// springs while locking 1:1 onto native OS frame-by-frame IME animations with zero gap!
class _ImeMotionCoordinator extends StatefulWidget {
  const _ImeMotionCoordinator({required this.child, required this.protectMessages});

  final Widget child;
  final bool protectMessages;

  @override
  State<_ImeMotionCoordinator> createState() => _ImeMotionCoordinatorState();
}

class _ImeMotionCoordinatorState extends State<_ImeMotionCoordinator>
    with TickerProviderStateMixin {
  static final SpringDescription _insetSpring = SpringDescription.withDampingRatio(
    mass: 1.0,
    stiffness: 380.0,
    ratio: 1.0,
  );
  static final SpringDescription _choreographySpring = SpringDescription.withDampingRatio(
    mass: 1.0,
    stiffness: 260.0,
    ratio: 1.0,
  );

  late final AnimationController _insetCtrl;
  late final AnimationController _openCtrl;
  final ValueNotifier<double> _insetNotifier = ValueNotifier<double>(0.0);
  final ValueNotifier<double> _physicalInsetNotifier = ValueNotifier<double>(0.0);
  final ValueNotifier<double> _openProgressNotifier = ValueNotifier<double>(0.0);
  final ValueNotifier<double> _knownKbHeightNotifier = ValueNotifier<double>(300.0);
  late final _ImeMotionData _data;

  final Stopwatch _imeClock = Stopwatch()..start();
  bool _initialized = false;
  double _lastRawKb = 0.0;
  double _lastRawDeltaSign = 0.0;
  int _lastRawChangeUs = 0;
  int _consecutiveStreamFrames = 0;
  double _openTarget = 0.0;
  Timer? _knownKbSettleTimer;

  @override
  void initState() {
    super.initState();
    _insetCtrl = AnimationController.unbounded(vsync: this, value: 0.0)
      ..addListener(() {
        final v = _insetCtrl.value.clamp(0.0, 2000.0);
        if ((v - _insetNotifier.value).abs() > 0.05) {
          _insetNotifier.value = v;
        }
      });
    _openCtrl = AnimationController.unbounded(vsync: this, value: 0.0)
      ..addListener(() {
        final v = _openCtrl.value.clamp(0.0, 1.0);
        if ((v - _openProgressNotifier.value).abs() > 0.0005) {
          _openProgressNotifier.value = v;
        }
      });
    _data = _ImeMotionData(
      insetNotifier: _insetNotifier,
      physicalInsetNotifier: _physicalInsetNotifier,
      openProgressNotifier: _openProgressNotifier,
      knownKeyboardHeightNotifier: _knownKbHeightNotifier,
    );
  }

  @override
  void dispose() {
    _knownKbSettleTimer?.cancel();
    _insetCtrl.dispose();
    _openCtrl.dispose();
    _insetNotifier.dispose();
    _physicalInsetNotifier.dispose();
    _openProgressNotifier.dispose();
    _knownKbHeightNotifier.dispose();
    super.dispose();
  }

  void _syncRawInset(double rawKb) {
    _physicalInsetNotifier.value = rawKb;
    if (!_initialized) {
      _initialized = true;
      _lastRawKb = rawKb;
      _insetCtrl.value = rawKb;
      _insetNotifier.value = rawKb;
      final initOpen = rawKb > 24.0 ? 1.0 : 0.0;
      _openTarget = initOpen;
      _openCtrl.value = initOpen;
      _openProgressNotifier.value = initOpen;
      if (rawKb >= 140.0) _knownKbHeightNotifier.value = rawKb;
      return;
    }

    final delta = rawKb - _lastRawKb;
    if (delta.abs() < 0.5) return;

    final nowUs = _imeClock.elapsedMicroseconds;
    final dtMs = (_lastRawChangeUs == 0 || nowUs < _lastRawChangeUs)
        ? 999.0
        : (nowUs - _lastRawChangeUs) / 1000.0;
    final sign = delta > 0 ? 1.0 : -1.0;
    final sameDir = _lastRawDeltaSign == sign;

    if (dtMs <= 64.0 && sameDir) {
      _consecutiveStreamFrames++;
    } else {
      _consecutiveStreamFrames = 0;
    }

    _lastRawKb = rawKb;
    _lastRawDeltaSign = sign;
    _lastRawChangeUs = nowUs;

    if (rawKb >= 140.0) {
      if (rawKb > _knownKbHeightNotifier.value + 2.0) {
        _knownKbSettleTimer?.cancel();
        _knownKbHeightNotifier.value = rawKb;
      } else if ((rawKb - _knownKbHeightNotifier.value).abs() > 4.0) {
        _knownKbSettleTimer?.cancel();
        _knownKbSettleTimer = Timer(const Duration(milliseconds: 140), () {
          if (mounted && _lastRawKb >= 140.0 && (_lastRawKb - _knownKbHeightNotifier.value).abs() > 4.0) {
            _knownKbHeightNotifier.value = _lastRawKb;
          }
        });
      }
    } else {
      _knownKbSettleTimer?.cancel();
    }

    // 1. Update smooth inset tracker:
    //    - On Android 11-17 (WindowInsetsAnimation) and iOS, the OS ALREADY interpolates
    //      `viewInsets.bottom` frame-by-frame at 60/90/120/144Hz (typically 8-60px per frame).
    //      Lock 1:1 immediately on EVERY native frame (including Frame 1 of closing!) so the
    //      floating composer bar is glued to the soft keyboard with ZERO air gap or lag!
    //    - Only synthesize a critically-damped spring when a legacy OEM IME jumps > 210px in a
    //      single instantaneous snap (e.g. 0 -> 320 or 320 -> 0 in 1 frame), and hand straight
    //      back to 1:1 tracking the instant continuous OS stream frames arrive.
    final reduceMotion = mounted && GrassBagMotion.reduceMotion(context);
    final isInstantSnap = _consecutiveStreamFrames == 0 && delta.abs() > 210.0;
    // A snap-open keyboard already occupies the reported space. A synthetic
    // chase would paint the last reply and the input behind it for many frames.
    // Empty-stage choreography and the unobstructed closing spring stay intact.
    if (reduceMotion || !isInstantSnap || (widget.protectMessages && delta > 0)) {
      if (_insetCtrl.isAnimating) {
        _insetCtrl.stop();
      }
      _insetCtrl.value = rawKb;
      _insetNotifier.value = rawKb;
    } else {
      final sim = SpringSimulation(
        _insetSpring,
        _insetNotifier.value,
        rawKb,
        _insetCtrl.velocity.clamp(-2800.0, 2800.0),
        snapToEnd: true,
        tolerance: const Tolerance(distance: 0.4, velocity: 1.0),
      );
      _insetCtrl.animateWith(sim);
    }

    // 2. Drive Empty-Stage openProgress:
    //    - During continuous OS 120Hz keyboard open/close flight, track `rawKb / knownKb`
    //      synchronously 1:1 so Empty Stage hero & composer move as one cohesive physical unit!
    //    - Use choreography spring only on single-frame instantaneous snaps.
    final refKbH = math.max(180.0, _knownKbHeightNotifier.value);
    final liveRatio = (rawKb <= 2.0) ? 0.0 : (rawKb / refKbH).clamp(0.0, 1.0);
    if (reduceMotion || !isInstantSnap) {
      if (_openCtrl.isAnimating) _openCtrl.stop();
      _openTarget = liveRatio > 0.5 ? 1.0 : 0.0;
      _openCtrl.value = liveRatio;
      _openProgressNotifier.value = liveRatio;
    } else {
      final nextOpenTarget = rawKb > 24.0
          ? 1.0
          : (rawKb <= 12.0 ? 0.0 : _openTarget);
      if ((nextOpenTarget - _openTarget).abs() > 0.01) {
        _openTarget = nextOpenTarget;
        final sim = SpringSimulation(
          _choreographySpring,
          _openProgressNotifier.value,
          nextOpenTarget,
          _openCtrl.velocity.clamp(-8.0, 8.0),
          snapToEnd: true,
          tolerance: const Tolerance(distance: 0.002, velocity: 0.01),
        );
        _openCtrl.animateWith(sim);
      }
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // Every subscriber to `_ImeMotionScope` is strictly a descendant of this coordinator,
    // so Flutter's BuildOwner permits marking those descendants dirty synchronously here
    // and rebuilds them in the exact same frame (zero 1-frame IME lag!).
    _syncRawInset(MediaQuery.viewInsetsOf(context).bottom);
  }

  @override
  Widget build(BuildContext context) {
    return _ImeMotionScope(
      data: _data,
      child: widget.child,
    );
  }
}

/// Tiny leaf widget that isolates smooth IME bottom lift for the floating composer dock
/// using pure GPU `Transform.translate` so keyboard open/close runs at silky 120fps with
/// ZERO layout passes and ZERO `RenderLiquidGlassLayer.layout()` (`toImageSync`) re-captures!
class _KeyboardBottomInsetLift extends StatelessWidget {
  const _KeyboardBottomInsetLift({
    required this.baseBottom,
    required this.topClearance,
    required this.topBannerHeightNotifier,
    required this.child,
  });

  final double baseBottom;
  final double topClearance;
  final ValueListenable<double> topBannerHeightNotifier;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final ime = _ImeMotionScope.of(context);
    final screenH = MediaQuery.sizeOf(context).height;

    Widget buildLift(double kbInset, double settledKbHeight, double bannerH) {
      final effectiveTopClearance = topClearance + (bannerH > 0.5 ? bannerH + 10.0 : 0.0);
      // Continuous max(...) avoids any 32px discontinuity snap when kbInset crosses 0 <-> 1px!
      final targetBottom = math.max(baseBottom, kbInset + 8.0);
      final lift = (targetBottom - baseBottom).clamp(0.0, double.infinity);
      // Subtract settled open keyboard height (not animated per-frame `kbInset`) when the keyboard
      // is open so `/` & `@` popovers NEVER fly behind the top bar while keeping `maxDockHeight`
      // steady across 120Hz IME flight frames (zero `toImageSync` glass rebakes!).
      final double maxDockHeight;
      if (screenH <= 160.0) {
        maxDockHeight = double.infinity;
      } else {
        final effectiveBottom = kbInset > 24.0
            ? math.max(baseBottom, math.max(settledKbHeight, kbInset) + 8.0)
            : baseBottom;
        maxDockHeight = (screenH - effectiveBottom - effectiveTopClearance).clamp(160.0, screenH);
      }
      // Always keep Transform.translate mounted (Offset.zero at rest is a zero-cost
      // identity transform) so child TextField NEVER remounts & drops IME connection!
      return Transform.translate(
        offset: Offset(0, -lift),
        child: Align(
          alignment: Alignment.bottomCenter,
          heightFactor: 1.0,
          child: ConstrainedBox(
            constraints: BoxConstraints(maxHeight: maxDockHeight),
            child: child,
          ),
        ),
      );
    }

    return ValueListenableBuilder<double>(
      valueListenable: topBannerHeightNotifier,
      builder: (_, bannerH, __) {
        if (ime == null) {
          final raw = MediaQuery.viewInsetsOf(context).bottom;
          return buildLift(raw, raw, bannerH);
        }
        return ListenableBuilder(
          listenable: Listenable.merge([ime.insetNotifier, ime.knownKeyboardHeightNotifier]),
          builder: (_, __) => buildLift(
            ime.insetNotifier.value,
            ime.knownKeyboardHeightNotifier.value,
            bannerH,
          ),
        );
      },
    );
  }
}

/// Isolated bottom scrim that tracks real live composer height AND lifts above the soft IME
/// via pure GPU `Transform.translate` in exact lock-step with [_KeyboardBottomInsetLift]!
class _KeyboardAwareBottomScrim extends StatelessWidget {
  const _KeyboardAwareBottomScrim({
    required this.tier,
    required this.baseComposerBottom,
    required this.composerHeightNotifier,
    this.scrollProgressListenable,
    this.protectSystemEdgeOnly = false,
  });

  final GrassBagGlassTier tier;
  final bool protectSystemEdgeOnly;
  final double baseComposerBottom;
  final ValueNotifier<double> composerHeightNotifier;
  final ValueListenable<double>? scrollProgressListenable;

  BoxDecoration _decorationFor(GrassBagTokens t, bool isSolid, double progress) {
    final p = progress.clamp(0.0, 1.0);
    // Apple HIG `.scrollEdgeEffectStyle(.soft)` bottom curtain:
    // Crystal-clear (zero muddy veil!) when already at the bottom / empty chat (`p == 0`),
    // smoothly deepening only as scrolled messages travel behind the floating composer (`p -> 1`).
    final restAlphas = isSolid
        ? (t.isDark ? const [0.20, 0.08, 0.0, 0.0] : const [0.16, 0.06, 0.0, 0.0])
        : const [0.0, 0.0, 0.0, 0.0];
    final scrolledAlphas = isSolid
        ? (t.isDark ? const [0.80, 0.50, 0.18, 0.0] : const [0.78, 0.48, 0.16, 0.0])
        : (t.isDark ? const [0.18, 0.06, 0.0, 0.0] : const [0.16, 0.05, 0.0, 0.0]);
    double a(int i) => restAlphas[i] + (scrolledAlphas[i] - restAlphas[i]) * p;
    return BoxDecoration(
      gradient: LinearGradient(
        begin: Alignment.bottomCenter,
        end: Alignment.topCenter,
        colors: [
          t.bgSolid.withValues(alpha: a(0)),
          t.bgSolid.withValues(alpha: a(1)),
          t.bgSolid.withValues(alpha: a(2)),
          t.bgSolid.withValues(alpha: a(3)),
        ],
        stops: const [0.0, 0.42, 0.76, 1.0],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final effectiveTier = resolveEffectiveGlassTier(context, tier);
    final ime = _ImeMotionScope.of(context);
    if (effectiveTier == GrassBagGlassTier.liquid && !kIsWeb) {
      // Apple UIScrollEdgeEffect.Style.soft bottom feather behind the floating composer:
      // 100% invisible (0.0 alpha) at rest / empty Home Layout E canvas; smoothly feathers
      // scrolled chat text passing behind the Regular Liquid Glass composer pill & OS bar.
      Widget edge(double kbInset, double progress, double composerH) {
        final p = progress.clamp(0.0, 1.0);
        if (p <= 0.001) return const SizedBox.shrink();
        final open = kbInset > 0.5;
        final tint = open ? Color.lerp(t.bgSolid, t.bgBottom, 0.26)! : t.bgBottom;
        final totalH = open
            ? (composerH + 34.0).clamp(58.0, 148.0)
            : (baseComposerBottom + composerH + 38.0).clamp(64.0, 188.0);
        final peak = protectSystemEdgeOnly
            ? (open ? 0.72 : 0.88)
            : (open ? 0.50 : 0.58);
        return Transform.translate(
          offset: Offset(0, -kbInset),
          child: IgnorePointer(
            child: SizedBox(
              height: totalH,
              width: double.infinity,
              child: DecoratedBox(
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    begin: Alignment.bottomCenter,
                    end: Alignment.topCenter,
                    colors: [
                      tint.withValues(alpha: peak * p),
                      tint.withValues(alpha: (peak * 0.56) * p),
                      tint.withValues(alpha: (peak * 0.22) * p),
                      tint.withValues(alpha: 0.0),
                    ],
                    stops: const [0.0, 0.34, 0.68, 1.0],
                  ),
                ),
              ),
            ),
          ),
        );
      }

      Widget atInset(double inset) {
        final scroll = scrollProgressListenable;
        return ValueListenableBuilder<double>(
          valueListenable: composerHeightNotifier,
          builder: (_, composerH, __) {
            return scroll == null
                ? edge(inset, 0.0, composerH)
                : ValueListenableBuilder<double>(
                    valueListenable: scroll,
                    builder: (_, p, __) => edge(inset, p, composerH),
                  );
          },
        );
      }

      return ime == null
          ? atInset(MediaQuery.viewInsetsOf(context).bottom)
          : ValueListenableBuilder<double>(
              valueListenable: ime.physicalInsetNotifier,
              builder: (_, inset, __) => atInset(inset),
            );
    }
    final isSolid = effectiveTier == GrassBagGlassTier.solid;

    Widget buildScrimBox(double restingH, double lift) {
      final scrollListenable = scrollProgressListenable;
      if (scrollListenable == null) {
        return Transform.translate(
          offset: Offset(0, -lift),
          child: IgnorePointer(
            child: SizedBox(
              height: restingH,
              child: DecoratedBox(decoration: _decorationFor(t, isSolid, 0.0)),
            ),
          ),
        );
      }
      return ValueListenableBuilder<double>(
        valueListenable: scrollListenable,
        builder: (_, p, __) => Transform.translate(
          offset: Offset(0, -lift),
          child: IgnorePointer(
            child: SizedBox(
              height: restingH,
              child: DecoratedBox(decoration: _decorationFor(t, isSolid, p)),
            ),
          ),
        ),
      );
    }

    Widget buildWithInset(double kbInset) {
      final targetBottom = math.max(baseComposerBottom, kbInset + 8.0);
      final lift = (targetBottom - baseComposerBottom).clamp(0.0, double.infinity);
      final maxScrimH = math.max(210.0, MediaQuery.sizeOf(context).height * 0.44);
      return ValueListenableBuilder<double>(
        valueListenable: composerHeightNotifier,
        builder: (_, compH, __) {
          final restingH = baseComposerBottom + math.min(compH + 22.0, maxScrimH);
          return buildScrimBox(restingH, lift);
        },
      );
    }

    if (ime == null) {
      return buildWithInset(MediaQuery.viewInsetsOf(context).bottom);
    }
    return ValueListenableBuilder<double>(
      valueListenable: ime.insetNotifier,
      builder: (_, kbInset, __) => buildWithInset(kbInset),
    );
  }
}

/// Zero-frame-lag trailing spacer inside chat `ListView.builder` tracking live composer
/// height + smooth IME inset. Queues upward deltas into [_ImeLockStepScrollController] so
/// `applyContentDimensions` updates scroll offset BEFORE painting the same frame!
class _KeyboardScrollTail extends StatefulWidget {
  const _KeyboardScrollTail({
    super.key,
    required this.baseComposerBottom,
    required this.composerHeightNotifier,
    required this.scrollCtrl,
  });

  final double baseComposerBottom;
  final ValueNotifier<double> composerHeightNotifier;
  final ScrollController scrollCtrl;

  @override
  State<_KeyboardScrollTail> createState() => _KeyboardScrollTailState();
}

class _KeyboardScrollTailState extends State<_KeyboardScrollTail> {
  double _lastBottomGap = 0.0;
  bool _initialized = false;

  void _syncGapDelta(double bottomGap, {required bool keyboardAtRest}) {
    if (!_initialized) {
      _initialized = true;
      _lastBottomGap = bottomGap;
      return;
    }
    final delta = bottomGap - _lastBottomGap;
    final ctrl = widget.scrollCtrl;
    if (delta.abs() > 0.1) {
      _lastBottomGap = bottomGap;
      if (ctrl is _ImeLockStepScrollController) {
        ctrl.queueImeAnchorDelta(delta, keyboardAtRest: keyboardAtRest);
      }
    } else if (keyboardAtRest && ctrl is _ImeLockStepScrollController) {
      ctrl.notifyImeAtRest();
    }
  }

  @override
  Widget build(BuildContext context) {
    final ime = _ImeMotionScope.of(context);

    Widget buildSpacer(double kbInset) {
      final bottomGap = math.max(widget.baseComposerBottom, kbInset + 8.0);
      final atRest = kbInset <= 0.5;
      return ValueListenableBuilder<double>(
        valueListenable: widget.composerHeightNotifier,
        builder: (_, compH, __) {
          final totalTail = bottomGap + compH;
          _syncGapDelta(totalTail, keyboardAtRest: atRest);
          return SizedBox(height: totalTail + 10.0);
        },
      );
    }

    if (ime == null) {
      return buildSpacer(MediaQuery.viewInsetsOf(context).bottom);
    }
    return ValueListenableBuilder<double>(
      valueListenable: ime.insetNotifier,
      builder: (_, kbInset, __) => buildSpacer(kbInset),
    );
  }
}

bool _usesAndroidImmersiveChat(BuildContext context, GrassBagGlassTier tier) =>
    !kIsWeb &&
    defaultTargetPlatform == TargetPlatform.android &&
    resolveEffectiveGlassTier(context, tier) == GrassBagGlassTier.liquid;

/// Isolated Chat Canvas Area watching ONLY `turns.length` (NEVER `s.turns`!).
/// Inside `ListView.builder`, each slot is a `_TurnListItem` watching ONLY `s.turns[index]`:
/// completed turns hold identical object references -> ZERO rebuilds during live streaming!
class _ChatCanvasArea extends ConsumerWidget {
  const _ChatCanvasArea({
    required this.scrollCtrl,
    required this.baseListTopPad,
    required this.topBannerHeightNotifier,
    required this.onEffectiveTopPadChanged,
    required this.onUserUpwardWheel,
    required this.onSelectionChanged,
    required this.hasActiveSelectionNotifier,
    required this.getSelectedPlainText,
    required this.onSelectionAutoScrollActiveChanged,
    required this.onSelectionAutoScrollStep,
    required this.screenH,
    required this.topPad,
    required this.baseComposerBottom,
    required this.composerHeightNotifier,
    required this.prependedOlderCountNotifier,
    required this.olderHistoryNeedsRetry,
    required this.hideCenterTitle,
    required this.animatedTurnIds,
    required this.onScrollNotification,
    required this.onScrollMetricsNotification,
    required this.onEmptyScrollMetrics,
    required this.onLoadOlderTurns,
    required this.onEmptySuggestionTap,
    required this.onOpenModelSettings,
    required this.onOpenHostSettings,
    required this.onOpenDiagnostics,
    required this.onOpenTerminal,
    required this.onPrefillPrompt,
    required this.onQuoteExcerpt,
    this.onQuoteRichExcerpt,
    required this.onEditTurn,
    this.onScrollTurnToTop,
    this.onTypingActiveChanged,
    this.editingContextListenable,
    required this.turnItemKeys,
    this.highlightedTurnId,
    this.isSplashCovered = false,
  });

  static const ValueKey<String> _centerSliverKey = ValueKey<String>('chat-center-sliver');

  final ScrollController scrollCtrl;
  final double baseListTopPad;
  final ValueListenable<double> topBannerHeightNotifier;
  final ValueChanged<double> onEffectiveTopPadChanged;
  final VoidCallback onUserUpwardWheel;
  final ValueChanged<String> onSelectionChanged;
  final ValueListenable<bool> hasActiveSelectionNotifier;
  final String Function() getSelectedPlainText;
  final ValueChanged<bool> onSelectionAutoScrollActiveChanged;
  final ValueChanged<double> onSelectionAutoScrollStep;
  final double screenH;
  final double topPad;
  final double baseComposerBottom;
  final ValueNotifier<double> composerHeightNotifier;
  final ValueNotifier<int> prependedOlderCountNotifier;
  final ValueListenable<bool> olderHistoryNeedsRetry;
  final bool hideCenterTitle;
  final Set<String> animatedTurnIds;
  final bool Function(ScrollNotification) onScrollNotification;
  final bool Function(ScrollMetricsNotification) onScrollMetricsNotification;
  final ValueChanged<ScrollMetrics> onEmptyScrollMetrics;
  final Future<void> Function() onLoadOlderTurns;
  final ValueChanged<String> onEmptySuggestionTap;
  final VoidCallback onOpenModelSettings;
  final VoidCallback onOpenHostSettings;
  final VoidCallback onOpenDiagnostics;
  final VoidCallback onOpenTerminal;
  final ValueChanged<String> onPrefillPrompt;
  final ValueChanged<String> onQuoteExcerpt;
  final void Function(String text, {String? sourceLabel, String? turnId})? onQuoteRichExcerpt;
  final ValueChanged<NormalizedTurn> onEditTurn;
  final ValueChanged<String>? onScrollTurnToTop;
  final ValueChanged<bool>? onTypingActiveChanged;
  final ValueListenable<EditingMessageContext?>? editingContextListenable;
  final Map<String, GlobalKey> turnItemKeys;
  final String? highlightedTurnId;
  final bool isSplashCovered;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final slice = ref.watch(
      appProvider.select(
        (s) => (
          turnsCount: s.turns.length,
          lastTurnKey: s.turns.isEmpty ? '' : s.turns.last.stableKey,
          temporary: s.isTemporaryChat,
          hasMoreTurns: s.hasMoreTurns,
          loadingOlderTurns: s.loadingOlderTurns,
          sessionLoadError: s.sessionLoadError,
          isEmptyChat: s.isEmptyChat,
          isDshConnected: s.isDshConnected,
          loadingSession: s.loadingSession,
          activeHostId: s.activeHostId,
          activeSessionId: s.activeSessionId,
          sessionRenderGen: s.sessionRenderGen,
          glassTier: s.glassTier,
        ),
      ),
    );
    final ctrl = ref.read(appProvider.notifier);
    final t = GrassBagTokens.of(context);

    // An ephemeral transport ID is not a selected history entry. After a
    // rejected first post it can remain valid while the composer restores
    // the private draft. Reuse the same temporary starter, never the ordinary
    // "resync history" card or its outgoing AnimatedSwitcher transition.
    final temporaryStarter = slice.temporary && slice.turnsCount == 0;
    final showLoading = !temporaryStarter && slice.loadingSession && slice.turnsCount == 0;
    final showError = !temporaryStarter && !showLoading &&
        slice.sessionLoadError != null && slice.turnsCount == 0;
    final showEmpty = temporaryStarter || (!showLoading && !showError && slice.isEmptyChat);
    final showEmptySelectedSession =
        !showLoading && !showError && !showEmpty && slice.turnsCount == 0 && slice.activeSessionId != null;
    final showActiveList = !showLoading && !showError && !showEmpty && !showEmptySelectedSession;

    Widget buildLoadOlderHeader() {
      return SelectionContainer.disabled(
        key: const ValueKey('load-older-header'),
        child: SizedBox(
          height: 36,
          child: Align(
            alignment: Alignment.topCenter,
            child: ValueListenableBuilder<bool>(
              valueListenable: olderHistoryNeedsRetry,
              builder: (context, retry, _) {
                if (slice.loadingOlderTurns) {
                  return Semantics(
                    label: '正在加载更早消息',
                    liveRegion: true,
                    child: GrassBagActivityIndicator(radius: 6.5, color: t.text3),
                  );
                }
                if (!retry) {
                  // Keep an action for accessibility without adding a visible manual pager.
                  return Semantics(
                    label: '加载更早消息',
                    button: true,
                    onTap: () => unawaited(onLoadOlderTurns()),
                    child: const SizedBox(width: 36, height: 36),
                  );
                }
                return GrassBagGlassPillButton(
                  tier: slice.glassTier,
                  height: 32,
                  padding: const EdgeInsets.symmetric(horizontal: 14),
                  onTap: () => unawaited(onLoadOlderTurns()),
                  child: Text('重试加载更早消息', style: TextStyle(fontSize: 12, color: t.primary)),
                );
              },
            ),
          ),
        ),
      );
    }

    Widget buildTurnItem(int index) {
      final turns = ref.read(appProvider).turns;
      final turn = index < turns.length ? turns[index] : null;
      final turnKey = turn?.stableKey ?? 'turn-idx-$index';
      final scopedKey = '${slice.activeHostId}:${slice.sessionRenderGen}:$turnKey';
      // Key GlobalKey by immutable `turn.stableKey` (not mutable `turn.turnId`) so optimistic
      // `client-turn-*` -> `turn-1` promotion NEVER tears down & remounts TurnView mid-stream!
      final anchorKey = turn != null
          ? turnItemKeys.putIfAbsent(
              turn.stableKey,
              () => GlobalKey(debugLabel: 'turn-${turn.stableKey}'),
            )
          : null;
      return GrassBagSelectionKeepAlive(
        key: ValueKey(scopedKey),
        keepAliveListenable: hasActiveSelectionNotifier,
        child: _TurnListItem(
          index: index,
          scopePrefix: '${slice.activeHostId}:${slice.sessionRenderGen}',
          activeSessionId: slice.activeSessionId,
          animatedTurnIds: animatedTurnIds,
          anchorKey: anchorKey,
          highlighted: turn != null && turn.turnId == highlightedTurnId,
          editingContextListenable: editingContextListenable,
          onOpenTerminal: onOpenTerminal,
          onPrefillPrompt: onPrefillPrompt,
          onQuoteExcerpt: onQuoteExcerpt,
          onQuoteRichExcerpt: onQuoteRichExcerpt,
          onEditTurn: onEditTurn,
          onScrollToTurnTop: turn != null && onScrollTurnToTop != null
              ? () => onScrollTurnToTop!(turnKey)
              : null,
          onTypingActiveChanged: onTypingActiveChanged,
          onOpenModelSettings: onOpenModelSettings,
          onOpenHostSettings: onOpenHostSettings,
        ),
      );
    }

    // Never place `CustomScrollView(controller: scrollCtrl)` inside `AnimatedSwitcher`!
    // Otherwise fast session switches (< 140ms) keep an outgoing ScrollPosition attached
    // while mounting the incoming one -> `StateError: Too many elements`!
    return ValueListenableBuilder<double>(
      valueListenable: topBannerHeightNotifier,
      builder: (context, bannerH, _) {
        final listTopPad = baseListTopPad + (bannerH > 0.5 ? bannerH + 12.0 : 0.0);
        onEffectiveTopPadChanged(listTopPad);
        final ime = _ImeMotionScope.of(context);
        final immersive = showActiveList &&
            slice.turnsCount > 0 &&
            _usesAndroidImmersiveChat(context, slice.glassTier);
        // Only paint extends beneath chrome. The still-full-size sliver,
        // anchored scroll position, protected hits and semantics do not move.
        return ChatMessageViewport(
          key: const ValueKey('chat-reading-window'),
          bounds: ChatViewportBounds(
            // Header starts 72 px above baseListTopPad and the banner stack
            // begins 52 px after it. Retain the same protected reading area.
            readingTop: baseListTopPad - 20.0 + math.max(0.0, bannerH - 4.0),
            restingComposerBottom: baseComposerBottom,
            composerHeight: composerHeightNotifier,
            keyboardInset: ime?.insetNotifier,
            physicalKeyboardInset: immersive ? ime?.physicalInsetNotifier : null,
            fallbackInset: ime == null ? MediaQuery.viewInsetsOf(context).bottom : 0,
            immersive: immersive,
          ),
          child: Stack(
      fit: StackFit.expand,
      children: [
        if (showActiveList)
          _ActiveChatStageReveal(
            sessionGen: slice.sessionRenderGen,
            skipInitialAnimation: true,
            child: Listener(
            onPointerSignal: (event) {
              // Ignore horizontal / diagonal trackpad scrolls over wide code blocks & tables!
              if (event is PointerScrollEvent &&
                  event.scrollDelta.dy < -2.0 &&
                  event.scrollDelta.dy.abs() > event.scrollDelta.dx.abs() * 1.15) {
                onUserUpwardWheel();
              }
            },
            child: NotificationListener<ScrollNotification>(
              key: const ValueKey('active-chat-stage'),
              onNotification: onScrollNotification,
            child: NotificationListener<ScrollMetricsNotification>(
              onNotification: onScrollMetricsNotification,
              child: ValueListenableBuilder<int>(
                valueListenable: prependedOlderCountNotifier,
                builder: (ctx, rawPrepended, _) {
                  final prepended = rawPrepended.clamp(0, slice.turnsCount);
                  final forwardCount = slice.turnsCount - prepended;
                  final liveTurns = ref.read(appProvider).turns;
                  final scopePrefix = '${slice.activeHostId}:${slice.sessionRenderGen}:';
                  if (turnItemKeys.length > liveTurns.length + 16 ||
                      animatedTurnIds.length > liveTurns.length + 32) {
                    final liveStableKeys = <String>{
                      for (final lt in liveTurns) lt.stableKey,
                    };
                    final liveScopedKeys = <String>{
                      for (final lt in liveTurns) '$scopePrefix${lt.stableKey}',
                    };
                    turnItemKeys.removeWhere((k, _) => !liveStableKeys.contains(k));
                    animatedTurnIds.removeWhere((k) => !liveScopedKeys.contains(k));
                  }
                  final olderIndexByKey = prepended > 0
                      ? <String, int>{
                          for (var i = 0; i < prepended && i < liveTurns.length; i++)
                            '$scopePrefix${liveTurns[i].stableKey}': (prepended - 1 - i),
                        }
                      : const <String, int>{};
                  final forwardHeaderSlot = (prepended == 0 && slice.hasMoreTurns) || prepended > 0;
                  final forwardOffset = forwardHeaderSlot ? 1 : 0;
                  final forwardIndexByKey = <String, int>{
                    for (var i = prepended; i < liveTurns.length; i++)
                      '$scopePrefix${liveTurns[i].stableKey}': forwardOffset + (i - prepended),
                  };

                  final chatHorizPad = MediaQuery.sizeOf(ctx).width < 420 ? 16.0 : 20.0;
                  final isDesktop = kIsWeb ||
                      defaultTargetPlatform == TargetPlatform.macOS ||
                      defaultTargetPlatform == TargetPlatform.windows ||
                      defaultTargetPlatform == TargetPlatform.linux;
                  // Single unified SelectionArea OUTSIDE CustomScrollView so Flutter mounts
                  // `_ScrollableSelectionHandler` + our edge-inset auto-scroller: dragging
                  // handles (or long-press-dragging) toward the floating header or composer
                  // smoothly auto-scrolls the conversation and selects beyond the viewport!
                  final viewRef = View.maybeOf(ctx);
                  return SelectionArea(
                    onSelectionChanged: (content) {
                      onSelectionChanged(content?.plainText ?? '');
                    },
                    contextMenuBuilder: buildGrassBagSelectableContextMenuWithQuote(
                      onQuoteSelectedText: (selected) {
                        if (onQuoteRichExcerpt != null) {
                          onQuoteRichExcerpt!(
                            selected,
                            sourceLabel: GrassBagSelectionOriginTracker.lastSourceLabel,
                            turnId: GrassBagSelectionOriginTracker.lastTurnId,
                          );
                        } else {
                          onQuoteExcerpt(selected);
                        }
                      },
                      getSelectedText: getSelectedPlainText,
                    ),
                    child: GrassBagSelectionAutoScrollScope(
                      scrollController: scrollCtrl,
                      topEdgeInset: listTopPad,
                      resolveBottomEdgeInset: () {
                        final kbInset = viewRef != null && viewRef.devicePixelRatio > 0
                            ? viewRef.viewInsets.bottom / viewRef.devicePixelRatio
                            : 0.0;
                        final bottomGap = math.max(baseComposerBottom, kbInset + 8.0);
                        return bottomGap + composerHeightNotifier.value;
                      },
                      onAutoScrollActiveChanged: onSelectionAutoScrollActiveChanged,
                      onAutoScrollStep: onSelectionAutoScrollStep,
                      child: CupertinoScrollbar(
                        controller: scrollCtrl,
                        child: CustomScrollView(
                    controller: scrollCtrl,
                    center: _centerSliverKey,
                    // 550dp (~0.65-0.8x screen) pre-warms incoming turns without mounting 3+
                    // screens of turns & 300+ SelectionArea paragraphs simultaneously!
                    cacheExtent: 550,
                    keyboardDismissBehavior: isDesktop
                        ? ScrollViewKeyboardDismissBehavior.manual
                        : ScrollViewKeyboardDismissBehavior.onDrag,
                    // Crisp platform-native scroll physics: ClampingScrollPhysics on Android/Desktop
                    // prevents floaty 200px overscroll past the bottom & short-chat drift; iOS/macOS
                    // keeps native BouncingScrollPhysics ONLY when content actually scrolls!
                    physics: (!kIsWeb &&
                            (defaultTargetPlatform == TargetPlatform.iOS ||
                                defaultTargetPlatform == TargetPlatform.macOS))
                        ? const BouncingScrollPhysics()
                        : const ClampingScrollPhysics(),
                    slivers: [
                      // Upward-growing negative sliver for turns prepended via `loadOlderTurns()`.
                      // Empty on initial loads (`minScrollExtent == 0.0`), and mathematically
                      // zero-jump (zero height-estimation drift!) whenever older turns prepend!
                      if (prepended > 0)
                        SliverPadding(
                          padding: EdgeInsets.fromLTRB(chatHorizPad, listTopPad, chatHorizPad, 0),
                          sliver: SliverList.builder(
                            addAutomaticKeepAlives: true,
                            addRepaintBoundaries: true,
                            itemCount: prepended + (slice.hasMoreTurns ? 1 : 0),
                            findChildIndexCallback: (Key key) {
                              if (key is! ValueKey<String>) return null;
                              if (key.value == 'load-older-header') {
                                return slice.hasMoreTurns ? prepended : null;
                              }
                              return olderIndexByKey[key.value];
                            },
                            itemBuilder: (_, revIdx) {
                              if (revIdx == prepended) {
                                return buildLoadOlderHeader();
                              }
                              final actualIdx = prepended - 1 - revIdx;
                              return buildTurnItem(actualIdx);
                            },
                          ),
                        ),
                      // Center forward sliver anchored at `pixels == 0.0`:
                      SliverPadding(
                        key: _centerSliverKey,
                        padding: EdgeInsets.fromLTRB(
                          chatHorizPad,
                          prepended == 0 ? listTopPad : 0,
                          chatHorizPad,
                          0,
                        ),
                        sliver: SliverList.builder(
                          addAutomaticKeepAlives: true,
                          addRepaintBoundaries: true,
                          itemCount: forwardOffset + forwardCount,
                          findChildIndexCallback: (Key key) {
                            if (key is! ValueKey<String>) return null;
                            final v = key.value;
                            if (v == 'load-older-header' || v == 'older-history-divider') {
                              return forwardHeaderSlot ? 0 : null;
                            }
                            return forwardIndexByKey[v];
                          },
                          itemBuilder: (_, rawIdx) {
                            if (forwardHeaderSlot && rawIdx == 0) {
                              if (prepended == 0) {
                                return buildLoadOlderHeader();
                              }
                              return const SizedBox(
                                key: ValueKey('older-history-divider'),
                                height: 36,
                              );
                            }
                            final relIdx = rawIdx - forwardOffset;
                            return buildTurnItem(prepended + relIdx);
                          },
                        ),
                      ),
                      // Always-mounted bottom tail sliver (never recycled by SliverList cacheExtent
                      // or distorted by lazy height estimation) so IME keyboard rise/close always
                      // updates `maxScrollExtent` and shifts bottom-anchored chat in 0-frame lockstep!
                      SliverToBoxAdapter(
                        child: _KeyboardScrollTail(
                          key: const ValueKey('chat-scroll-tail'),
                          scrollCtrl: scrollCtrl,
                          baseComposerBottom: baseComposerBottom,
                          composerHeightNotifier: composerHeightNotifier,
                        ),
                      ),
                    ],
                  ),
                  ),
                  ),
                  );
                },
              ),
            ),
            ),
          ),
          ),
        AnimatedSwitcher(
          duration: isSplashCovered
              ? Duration.zero
              : GrassBagMotion.duration(context, const Duration(milliseconds: 210)),
          reverseDuration: isSplashCovered
              ? Duration.zero
              : GrassBagMotion.duration(context, const Duration(milliseconds: 110)),
          switchInCurve: GrassBagMotion.nonOverlappingInCurve,
          switchOutCurve: GrassBagMotion.nonOverlappingOutCurve,
          layoutBuilder: (currentChild, previousChildren) => Stack(
            alignment: Alignment.topCenter,
            children: <Widget>[
              ...previousChildren,
              if (currentChild != null) currentChild,
            ],
          ),
          transitionBuilder: (child, anim) => IgnorePointer(
            ignoring: anim.status == AnimationStatus.reverse,
            child: GrassBagMaterializeScope(
              animation: anim,
              child: AnimatedBuilder(
                animation: anim,
                child: ScaleTransition(
                  scale: Tween<double>(begin: 0.985, end: 1.0).animate(anim),
                  child: child,
                ),
                builder: (_, scaledChild) => GrassBagControlledOpacity(
                  opacity: anim.value,
                  child: scaledChild,
                ),
              ),
            ),
          ),
          child: showLoading
              ? _ChatLoadingSkeleton(
                  key: const ValueKey('loading-chat-stage'),
                  topPad: listTopPad,
                  bottomPad: baseComposerBottom + composerHeightNotifier.value,
                )
              : showError
                  ? Builder(
                      key: const ValueKey('error-chat-stage'),
                      builder: (errCtx) => Center(
                        child: SingleChildScrollView(
                          padding: EdgeInsets.fromLTRB(
                            28,
                            listTopPad + 8,
                            28,
                            baseComposerBottom + 104 + MediaQuery.viewInsetsOf(errCtx).bottom,
                          ),
                          child: ConstrainedBox(
                            constraints: const BoxConstraints(maxWidth: 380),
                            child: GrassBagCard(
                              borderRadius: 24,
                              padding: const EdgeInsets.all(20),
                            child: Column(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                GrassBagSquircleIcon(
                                  icon: CupertinoIcons.exclamationmark_triangle_fill,
                                  color: t.err,
                                  size: 42,
                                  iconSize: 20,
                                ),
                                const SizedBox(height: 12),
                                Text(
                                  '加载对话历史失败',
                                  style: TextStyle(
                                    fontSize: 15.5,
                                    fontWeight: FontWeight.w600,
                                    color: t.text,
                                  ),
                                ),
                                const SizedBox(height: 6),
                                ConstrainedBox(
                                  constraints: const BoxConstraints(maxHeight: 160),
                                  child: SingleChildScrollView(
                                    child: SelectableText(
                                      slice.sessionLoadError!,
                                      contextMenuBuilder: buildGrassBagEditableContextMenu,
                                      textAlign: TextAlign.center,
                                      style: TextStyle(fontSize: 12.5, height: 1.45, color: t.text3),
                                    ),
                                  ),
                                ),
                                const SizedBox(height: 16),
                                GrassBagPrimaryGlassButton(
                                  label: '重新加载对话',
                                  icon: CupertinoIcons.arrow_clockwise,
                                  tier: slice.glassTier,
                                  insideGlass: true,
                                  onTap: ctrl.retryLoadActiveSession,
                                ),
                                const SizedBox(height: 8),
                                Row(
                                  children: [
                                    Expanded(
                                      child: GrassBagSecondaryGlassButton(
                                        label: '开始新对话',
                                        height: 36,
                                        tier: slice.glassTier,
                                        insideGlass: true,
                                        onTap: () => ctrl.startNewChat(),
                                      ),
                                    ),
                                    const SizedBox(width: 8),
                                    Expanded(
                                      child: GrassBagSecondaryGlassButton(
                                        label: '检查主机',
                                        height: 36,
                                        tier: slice.glassTier,
                                        insideGlass: true,
                                        onTap: onOpenHostSettings,
                                      ),
                                    ),
                                  ],
                                ),
                              ],
                            ),
                            ),
                          ),
                        ),
                      ),
                    )
                  : showEmpty
                      ? _KeyboardAwareEmptyStage(
                          key: const ValueKey('empty-chat-stage'),
                          screenH: screenH,
                          topPad: listTopPad,
                          baseComposerBottom: baseComposerBottom,
                          composerHeightNotifier: composerHeightNotifier,
                          hideCenterTitle: hideCenterTitle,
                          onScrollMetrics: onEmptyScrollMetrics,
                          onSuggestionTap: onEmptySuggestionTap,
                          onPrefillSuggestion: onEmptySuggestionTap,
                          onOpenModelSettings: onOpenModelSettings,
                          onOpenHostSettings: onOpenHostSettings,
                          onOpenDiagnostics: onOpenDiagnostics,
                        )
                      : showEmptySelectedSession
                          ? Builder(
                              key: const ValueKey('empty-selected-session-stage'),
                              builder: (emptyCtx) {
                                final kbBottom = MediaQuery.viewInsetsOf(emptyCtx).bottom;
                                return Center(
                                  child: SingleChildScrollView(
                                    physics: const BouncingScrollPhysics(),
                                    padding: EdgeInsets.fromLTRB(
                                      28,
                                      listTopPad + 8,
                                      28,
                                      baseComposerBottom + 104 + kbBottom,
                                    ),
                                    child: ConstrainedBox(
                                      constraints: const BoxConstraints(maxWidth: 360),
                                      child: GrassBagCard(
                                        borderRadius: 22,
                                        padding: const EdgeInsets.all(20),
                                        child: Column(
                                          mainAxisSize: MainAxisSize.min,
                                          children: [
                                            GrassBagSquircleIcon(
                                              icon: slice.isDshConnected
                                                  ? CupertinoIcons.chat_bubble_2_fill
                                                  : CupertinoIcons.wifi_slash,
                                              color: slice.isDshConnected ? t.primary : t.text3,
                                              size: 42,
                                              iconSize: 20,
                                            ),
                                            const SizedBox(height: 12),
                                            Text(
                                              slice.isDshConnected ? '该对话尚无消息记录' : '离线未缓存此对话',
                                              style: TextStyle(
                                                fontSize: 15,
                                                fontWeight: FontWeight.w600,
                                                color: t.text,
                                              ),
                                            ),
                                            const SizedBox(height: 6),
                                            Text(
                                              slice.isDshConnected
                                                  ? '直接发送消息即可继续此会话，或点击下方重新同步。'
                                                  : '重新连接主机后将自动加载完整对话历史。',
                                              textAlign: TextAlign.center,
                                              style: TextStyle(
                                                  fontSize: 12.5, height: 1.45, color: t.text3),
                                            ),
                                            const SizedBox(height: 14),
                                            GrassBagSecondaryGlassButton(
                                              label: slice.isDshConnected ? '重新同步' : '检查主机连接',
                                              icon: slice.isDshConnected
                                                  ? CupertinoIcons.refresh
                                                  : CupertinoIcons.wifi,
                                              height: 36,
                                              tier: slice.glassTier,
                                              insideGlass: true,
                                              onTap: slice.isDshConnected
                                                  ? ctrl.retryLoadActiveSession
                                                  : onOpenHostSettings,
                                            ),
                                          ],
                                        ),
                                      ),
                                    ),
                                  ),
                                );
                              },
                            )
                          : const SizedBox.shrink(key: ValueKey('stage-overlay-none')),
        ),
      ],
          ),
        );
      },
    );
  }
}

/// Per-index turn slot selecting ONLY `s.turns[index]`:
/// completed turns keep the exact same object identity -> ZERO rebuilds during live streaming!
class _TurnListItem extends ConsumerWidget {
  const _TurnListItem({
    required this.index,
    required this.scopePrefix,
    required this.activeSessionId,
    required this.animatedTurnIds,
    this.anchorKey,
    this.highlighted = false,
    this.editingContextListenable,
    required this.onOpenTerminal,
    required this.onPrefillPrompt,
    required this.onQuoteExcerpt,
    this.onQuoteRichExcerpt,
    required this.onEditTurn,
    this.onScrollToTurnTop,
    this.onTypingActiveChanged,
    required this.onOpenModelSettings,
    required this.onOpenHostSettings,
  });

  final int index;
  final String scopePrefix;
  final String? activeSessionId;
  final Set<String> animatedTurnIds;
  final GlobalKey? anchorKey;
  final bool highlighted;
  final ValueListenable<EditingMessageContext?>? editingContextListenable;
  final VoidCallback onOpenTerminal;
  final ValueChanged<String> onPrefillPrompt;
  final ValueChanged<String> onQuoteExcerpt;
  final void Function(String text, {String? sourceLabel, String? turnId})? onQuoteRichExcerpt;
  final ValueChanged<NormalizedTurn> onEditTurn;
  final VoidCallback? onScrollToTurnTop;
  final ValueChanged<bool>? onTypingActiveChanged;
  final VoidCallback onOpenModelSettings;
  final VoidCallback onOpenHostSettings;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final slice = ref.watch(
      appProvider.select(
        (s) => (
          turn: index < s.turns.length ? s.turns[index] : null,
          isLast: s.turns.isNotEmpty && index == s.turns.length - 1,
          chatFontSize: s.chatFontSize,
        ),
      ),
    );
    final turn = slice.turn;
    if (turn == null) return const SizedBox.shrink();
    final t = GrassBagTokens.of(context);
    // Scope by `(activeHostId, sessionRenderGen, turn.stableKey)` so optimistic
    // `pending-session-*` -> real server `sessionId` promotion keeps the exact TurnView
    // mounted (zero flicker!), while switching hosts or sessions ALWAYS remounts fresh!
    final scopedTurnKey = '$scopePrefix:${turn.stableKey}';
    final shouldAnimate = turn.isStreaming &&
        slice.isLast &&
        animatedTurnIds.add(scopedTurnKey);
    final rawTurnView = TurnView(
      key: ValueKey(scopedTurnKey),
      turn: turn,
      turnIndex: index,
      isLastTurn: slice.isLast,
      animateEntrance: shouldAnimate,
      onOpenTerminal: onOpenTerminal,
      onPrefillPrompt: onPrefillPrompt,
      onQuoteExcerpt: onQuoteExcerpt,
      onQuoteRichExcerpt: onQuoteRichExcerpt,
      onEditTurn: onEditTurn,
      onScrollToTurnTop: onScrollToTurnTop,
      onTypingActiveChanged: onTypingActiveChanged,
      onOpenModelSettings: onOpenModelSettings,
      onOpenHostSettings: onOpenHostSettings,
    );
    final Widget turnView = slice.chatFontSize == 14
        ? rawTurnView
        : MediaQuery(
            data: MediaQuery.of(context).copyWith(
              textScaler: TextScaler.linear(
                MediaQuery.textScalerOf(context).scale(1.0) * (slice.chatFontSize / 14.0),
              ),
            ),
            child: rawTurnView,
          );

    Widget wrapHighlight(bool isHighlighted) {
      return LayoutBuilder(
        builder: (_, paneBox) {
          final availW = paneBox.maxWidth.isFinite
              ? paneBox.maxWidth
              : MediaQuery.sizeOf(context).width;
          final turnMaxW = GbViewportMetrics.readableColumnWidth(availW, wide: true);
          return Center(
            child: ConstrainedBox(
              constraints: BoxConstraints(maxWidth: turnMaxW),
              child: _TurnHighlightBox(
                anchorKey: anchorKey,
                highlighted: isHighlighted,
                primaryColor: t.primary,
                isDark: t.isDark,
                child: turnView,
              ),
            ),
          );
        },
      );
    }

    if (editingContextListenable == null) {
      return wrapHighlight(highlighted);
    }
    return ValueListenableBuilder<EditingMessageContext?>(
      valueListenable: editingContextListenable!,
      builder: (_, editCtx, __) => wrapHighlight(
        highlighted || (editCtx != null && editCtx.turnId == turn.turnId),
      ),
    );
  }
}

/// Zero-overhead highlight wrapper for chat turns: renders a plain [Padding] on the 99.9%
/// unhighlighted path (zero [AnimatedContainer], [ShapeDecoration], or [RoundedSuperellipseBorder]
/// allocations during 36–120Hz streaming & scrolling!), and activates smooth fade transitions
/// only once a turn is highlighted for search or editing.
class _TurnHighlightBox extends StatefulWidget {
  const _TurnHighlightBox({
    required this.anchorKey,
    required this.highlighted,
    required this.primaryColor,
    required this.isDark,
    required this.child,
  });

  final GlobalKey? anchorKey;
  final bool highlighted;
  final Color primaryColor;
  final bool isDark;
  final Widget child;

  @override
  State<_TurnHighlightBox> createState() => _TurnHighlightBoxState();
}

class _TurnHighlightBoxState extends State<_TurnHighlightBox> {
  bool _everHighlighted = false;

  @override
  void initState() {
    super.initState();
    _everHighlighted = widget.highlighted;
  }

  @override
  void didUpdateWidget(covariant _TurnHighlightBox oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.highlighted && !_everHighlighted) {
      _everHighlighted = true;
    }
  }

  @override
  Widget build(BuildContext context) {
    if (!_everHighlighted && !widget.highlighted) {
      return Padding(
        key: widget.anchorKey,
        padding: const EdgeInsets.fromLTRB(6, 6, 6, 0),
        child: widget.child,
      );
    }
    return AnimatedContainer(
      key: widget.anchorKey,
      duration: GrassBagMotion.duration(context, const Duration(milliseconds: 220)),
      curve: Curves.easeOutCubic,
      padding: const EdgeInsets.fromLTRB(6, 6, 6, 0),
      decoration: ShapeDecoration(
        color: widget.highlighted
            ? widget.primaryColor.withValues(alpha: widget.isDark ? 0.14 : 0.08)
            : widget.primaryColor.withValues(alpha: 0.0),
        shape: RoundedSuperellipseBorder(
          borderRadius: BorderRadius.circular(20),
          side: BorderSide(
            color: widget.highlighted
                ? widget.primaryColor.withValues(alpha: widget.isDark ? 0.28 : 0.18)
                : widget.primaryColor.withValues(alpha: 0.0),
            width: 0.65,
          ),
        ),
      ),
      child: widget.child,
    );
  }
}

/// Isolated empty-state scroll canvas with mathematically monotonic GPU hero glide and
/// staggered suggestion-deck choreography. Because the hero's Y coordinate is computed directly
/// as `lerp(closedTop, openTop, openProgress)` instead of fighting `Center` against a
/// collapsing `Align(heightFactor)`, it NEVER reverses direction or jitters while the IME moves!
class _KeyboardAwareEmptyStage extends StatefulWidget {
  const _KeyboardAwareEmptyStage({
    super.key,
    required this.screenH,
    required this.topPad,
    required this.baseComposerBottom,
    required this.composerHeightNotifier,
    required this.hideCenterTitle,
    this.onScrollMetrics,
    required this.onSuggestionTap,
    this.onPrefillSuggestion,
    required this.onOpenModelSettings,
    required this.onOpenHostSettings,
    required this.onOpenDiagnostics,
  });

  final double screenH;
  final double topPad;
  final double baseComposerBottom;
  final ValueNotifier<double> composerHeightNotifier;
  final bool hideCenterTitle;
  final ValueChanged<ScrollMetrics>? onScrollMetrics;
  final ValueChanged<String> onSuggestionTap;
  final ValueChanged<String>? onPrefillSuggestion;
  final VoidCallback onOpenModelSettings;
  final VoidCallback onOpenHostSettings;
  final VoidCallback onOpenDiagnostics;

  @override
  State<_KeyboardAwareEmptyStage> createState() => _KeyboardAwareEmptyStageState();
}

class _KeyboardAwareEmptyStageState extends State<_KeyboardAwareEmptyStage> {
  final ScrollController _emptyScrollCtrl = ScrollController();
  double _heroHeight = 228.0;
  ValueListenable<double>? _openListen;
  bool _wasKeyboardOpening = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final nextOpen = _ImeMotionScope.of(context)?.openProgressNotifier;
    if (!identical(nextOpen, _openListen)) {
      _openListen?.removeListener(_onOpenProgressTick);
      _openListen = nextOpen;
      _openListen?.addListener(_onOpenProgressTick);
    }
  }

  void _onOpenProgressTick() {
    final p = _openListen?.value ?? 0.0;
    final opening = p > 0.05;
    if (opening && !_wasKeyboardOpening) {
      // If user scrolled down on a compact screen before opening IME, glide gently back
      // to top so the hero always frames cleanly above the rising keyboard!
      if (_emptyScrollCtrl.hasClients && _emptyScrollCtrl.offset > 2.0) {
        if (mounted && GrassBagMotion.reduceMotion(context)) {
          _emptyScrollCtrl.jumpTo(0.0);
        } else {
          unawaited(
            _emptyScrollCtrl.animateTo(
              0.0,
              duration: const Duration(milliseconds: 240),
              curve: Curves.easeOutCubic,
            ),
          );
        }
      }
    }
    _wasKeyboardOpening = opening;
  }

  @override
  void dispose() {
    _openListen?.removeListener(_onOpenProgressTick);
    _emptyScrollCtrl.dispose();
    super.dispose();
  }

  void _onHeroHeightChanged(double h) {
    if (!mounted || (h - _heroHeight).abs() <= 0.5) return;
    _heroHeight = h;
    // At rest (`openProgress == 0.0`), `_RenderEmptyStagePositioner` computes `closedTop`
    // synchronously from the laid-out child height on Frame 0 (zero post-frame bounce!);
    // only trigger a rebuild if the keyboard is actively open/animating!
    if ((_openListen?.value ?? 0.0) > 0.001) {
      setState(() {});
    }
  }

  @override
  Widget build(BuildContext context) {
    final ime = _ImeMotionScope.of(context);
    // Listen ONLY to composerHeight, openProgress, and settled knownKeyboardHeight
    // (NOT raw 120Hz insetNotifier!) so empty-state IME flight runs smoothly
    // with ZERO SingleChildScrollView padding/height relayouts per frame!
    final listenable = ime == null
        ? widget.composerHeightNotifier
        : Listenable.merge([
            widget.composerHeightNotifier,
            ime.openProgressNotifier,
            ime.knownKeyboardHeightNotifier,
          ]);

    return AnimatedBuilder(
      animation: listenable,
      builder: (context, _) {
        final compH = widget.composerHeightNotifier.value;
        final openProgress = (ime?.openProgressNotifier.value ??
                ((MediaQuery.viewInsetsOf(context).bottom - 12.0) / 140.0))
            .clamp(0.0, 1.0);
        final knownKbHeight = ime?.knownKeyboardHeightNotifier.value ?? 300.0;

        final closedBottomReserve = widget.baseComposerBottom + compH + 16.0;
        final openBottomReserve =
            math.max(widget.baseComposerBottom, knownKbHeight + 8.0) + compH + 16.0;

        final effectiveTopPad = widget.hideCenterTitle
            ? math.max(16.0, widget.topPad - 44.0)
            : widget.topPad;
        final screenH = widget.screenH;
        final closedVisibleH = (screenH - effectiveTopPad - closedBottomReserve)
            .clamp(120.0, math.max(120.0, screenH))
            .toDouble();
        final openVisibleH = (screenH - effectiveTopPad - openBottomReserve)
            .clamp(100.0, math.max(100.0, screenH))
            .toDouble();

        final isSettledOpen = openProgress >= 0.99;
        final scrollBottomPad = isSettledOpen ? openBottomReserve : closedBottomReserve;

        final emptyStateWidget = RepaintBoundary(
          child: ChatEmptyState(
            keyboardProgressListenable: ime?.openProgressNotifier,
            keyboardProgress: ime == null
                ? ((MediaQuery.viewInsetsOf(context).bottom - 12.0) / 140.0).clamp(0.0, 1.0)
                : 0.0,
            availableHeight: closedVisibleH,
            onHeroHeightChanged: _onHeroHeightChanged,
            onSuggestionTap: widget.onSuggestionTap,
            onPrefillSuggestion: widget.onPrefillSuggestion,
            onOpenModelSettings: widget.onOpenModelSettings,
            onOpenHostSettings: widget.onOpenHostSettings,
            onOpenDiagnostics: widget.onOpenDiagnostics,
          ),
        );

        return NotificationListener<ScrollNotification>(
          onNotification: (n) {
            if (n.depth == 0 && n.metrics.axis == Axis.vertical) {
              widget.onScrollMetrics?.call(n.metrics);
            }
            return false;
          },
          child: NotificationListener<ScrollMetricsNotification>(
            onNotification: (n) {
              if (n.depth == 0 && n.metrics.axis == Axis.vertical) {
                widget.onScrollMetrics?.call(n.metrics);
              }
              return false;
            },
            child: SingleChildScrollView(
              controller: _emptyScrollCtrl,
              keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
              physics: (!kIsWeb &&
                      (defaultTargetPlatform == TargetPlatform.iOS ||
                          defaultTargetPlatform == TargetPlatform.macOS))
                  ? const BouncingScrollPhysics()
                  : const ClampingScrollPhysics(),
              padding: EdgeInsets.fromLTRB(
                18,
                effectiveTopPad,
                18,
                scrollBottomPad,
              ),
              child: _EmptyStagePositioner(
                screenH: screenH,
                closedVisibleH: closedVisibleH,
                openVisibleH: openVisibleH,
                openProgress: openProgress,
                heroHeight: _heroHeight,
                child: emptyStateWidget,
              ),
            ),
          ),
        );
      },
    );
  }
}

/// Single-pass synchronous empty-stage positioner: computes exact `closedTop` from the laid-out
/// child height on Frame 0 (eliminating post-frame `setState` vertical jumps on startup!), while
/// preserving strictly monotonic `lerp(closedTop, openTop, openProgress)` during IME motion.
class _EmptyStagePositioner extends SingleChildRenderObjectWidget {
  const _EmptyStagePositioner({
    required this.screenH,
    required this.closedVisibleH,
    required this.openVisibleH,
    required this.openProgress,
    required this.heroHeight,
    super.child,
  });

  final double screenH;
  final double closedVisibleH;
  final double openVisibleH;
  final double openProgress;
  final double heroHeight;

  @override
  RenderObject createRenderObject(BuildContext context) => _RenderEmptyStagePositioner(
        screenH: screenH,
        closedVisibleH: closedVisibleH,
        openVisibleH: openVisibleH,
        openProgress: openProgress,
        heroHeight: heroHeight,
      );

  @override
  void updateRenderObject(
    BuildContext context,
    covariant _RenderEmptyStagePositioner renderObject,
  ) {
    renderObject
      ..screenH = screenH
      ..closedVisibleH = closedVisibleH
      ..openVisibleH = openVisibleH
      ..openProgress = openProgress
      ..heroHeight = heroHeight;
  }
}

class _RenderEmptyStagePositioner extends RenderShiftedBox {
  _RenderEmptyStagePositioner({
    required double screenH,
    required double closedVisibleH,
    required double openVisibleH,
    required double openProgress,
    required double heroHeight,
  })  : _screenH = screenH,
        _closedVisibleH = closedVisibleH,
        _openVisibleH = openVisibleH,
        _openProgress = openProgress,
        _heroHeight = heroHeight,
        super(null);

  double _screenH;
  set screenH(double v) {
    if ((_screenH - v).abs() <= 0.01) return;
    _screenH = v;
    markNeedsLayout();
  }

  double _closedVisibleH;
  set closedVisibleH(double v) {
    if ((_closedVisibleH - v).abs() <= 0.01) return;
    _closedVisibleH = v;
    markNeedsLayout();
  }

  double _openVisibleH;
  set openVisibleH(double v) {
    if ((_openVisibleH - v).abs() <= 0.01) return;
    _openVisibleH = v;
    markNeedsLayout();
  }

  double _openProgress;
  set openProgress(double v) {
    if ((_openProgress - v).abs() <= 0.0001) return;
    _openProgress = v;
    markNeedsLayout();
  }

  double _heroHeight;
  set heroHeight(double v) {
    if ((_heroHeight - v).abs() <= 0.01) return;
    _heroHeight = v;
    if (_openProgress > 0.0001) {
      markNeedsLayout();
    }
  }

  @override
  void performLayout() {
    final c = child;
    if (c == null) {
      size = constraints.smallest;
      return;
    }
    c.layout(
      BoxConstraints(
        minWidth: constraints.maxWidth,
        maxWidth: constraints.maxWidth,
        minHeight: 0.0,
        maxHeight: double.infinity,
      ),
      parentUsesSize: true,
    );
    final totalRestingH = c.size.height;
    final heroOpenVisualH = _heroHeight > 1.0 ? _heroHeight : math.min(totalRestingH, 228.0);
    final closedTop = math.max(4.0, (_closedVisibleH - totalRestingH) * 0.44);
    final openTop = math.max(4.0, (_openVisibleH - heroOpenVisualH) * 0.42);
    final heroY = closedTop + (openTop - closedTop) * _openProgress;

    final isSettledOpen = _openProgress >= 0.99;
    final settledContentH =
        isSettledOpen ? (openTop + heroOpenVisualH) : (closedTop + totalRestingH);
    final settledVisibleH = isSettledOpen ? _openVisibleH : _closedVisibleH;
    final stageH = _screenH > 0
        ? math.max(settledContentH, (settledVisibleH - 8.0).clamp(0.0, _screenH))
        : settledContentH;

    final childParentData = c.parentData! as BoxParentData;
    childParentData.offset = Offset(0.0, heroY);
    size = constraints.constrain(Size(constraints.maxWidth, stageH));
  }
}

/// Isolated bottom Toast anchor reacting cleanly to keyboard inset, '+' deck, and '/'/'@' popover!
class _KeyboardAwareToastSlot extends StatelessWidget {
  const _KeyboardAwareToastSlot({
    required this.baseComposerBottom,
    required this.plusOpenNotifier,
    required this.suggestionsOpenNotifier,
    required this.composerHeightNotifier,
    required this.drawerOpenNotifier,
  });

  final double baseComposerBottom;
  final ValueNotifier<bool> plusOpenNotifier;
  final ValueNotifier<bool> suggestionsOpenNotifier;
  final ValueNotifier<double> composerHeightNotifier;
  final ValueNotifier<bool> drawerOpenNotifier;

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: Listenable.merge([
        plusOpenNotifier,
        suggestionsOpenNotifier,
        composerHeightNotifier,
        drawerOpenNotifier,
      ]),
      builder: (_, __) {
        final screenH = MediaQuery.sizeOf(context).height;
        final topPad = MediaQuery.viewPaddingOf(context).top;
        final maxSafeBottom = math.max(24.0, screenH - topPad - 124.0);
        if (drawerOpenNotifier.value) {
          return const GrassBagToastOverlay(
            bottomOffset: 16.0,
            anchorTop: true,
          );
        }
        final extraLift = plusOpenNotifier.value
            ? 308.0
            : (suggestionsOpenNotifier.value ? 264.0 : 16.0);
        return GrassBagToastOverlay(
          bottomOffset: (baseComposerBottom + composerHeightNotifier.value + extraLift)
              .clamp(24.0, maxSafeBottom),
          includeKeyboardInset: true,
        );
      },
    );
  }
}

/// Smooth fade + micro-scale entrance for Active Chat outside `AnimatedSwitcher`
/// (preserving single `ScrollPosition` attachment while eliminating 1-frame hard pops!).
class _ActiveChatStageReveal extends StatefulWidget {
  const _ActiveChatStageReveal({
    required this.sessionGen,
    required this.child,
    this.skipInitialAnimation = false,
  });

  final int sessionGen;
  final Widget child;
  final bool skipInitialAnimation;

  @override
  State<_ActiveChatStageReveal> createState() => _ActiveChatStageRevealState();
}

class _ActiveChatStageRevealState extends State<_ActiveChatStageReveal>
    with SingleTickerProviderStateMixin {
  late final AnimationController _ctrl;
  late final CurvedAnimation _curve;
  bool _didInitialReveal = false;

  @override
  void initState() {
    super.initState();
    _ctrl = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 220),
      value: widget.skipInitialAnimation ? 1.0 : 0.0,
    );
    // Non-overlapping entry interval prevents outgoing empty-state hero from ghosting over
    // the incoming first user bubble during the Empty -> Active transition.
    _curve = CurvedAnimation(
      parent: _ctrl,
      curve: const Interval(0.24, 1.0, curve: Curves.easeOutCubic),
    );
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final reduceMotion = GrassBagMotion.reduceMotion(context);
    if (!_didInitialReveal) {
      _didInitialReveal = true;
      if (reduceMotion || widget.skipInitialAnimation) {
        _ctrl.value = 1.0;
      } else {
        _ctrl.forward(from: 0.0);
      }
    } else if (reduceMotion) {
      _ctrl.value = 1.0;
    }
  }

  @override
  void didUpdateWidget(covariant _ActiveChatStageReveal oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.sessionGen != widget.sessionGen) {
      if (mounted && GrassBagMotion.reduceMotion(context)) {
        _ctrl.value = 1.0;
      } else {
        _ctrl.forward(from: 0.0);
      }
    }
  }

  @override
  void dispose() {
    _curve.dispose();
    _ctrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final reduceMotion = GrassBagMotion.reduceMotion(context);
    return AnimatedBuilder(
      animation: _curve,
      child: widget.child,
      builder: (_, child) {
        final v = _curve.value;
        final settled = v >= 0.999;
        // Constant widget depth across v < 1.0 and v == 1.0 so CustomScrollView, SelectionArea,
        // ScrollPosition, and every TurnView NEVER unmount/remount at t = 210ms!
        return GrassBagControlledOpacity(
          opacity: settled ? 1.0 : v,
          child: Transform.scale(
            scale: (reduceMotion || settled) ? 1.0 : (0.988 + 0.012 * v),
            child: child,
          ),
        );
      },
    );
  }
}

/// Velocity-preserving spring width pane for Tablet left sidebar & right workbench.
/// - Driven by `SpringSimulation(GlassSpring.smooth(280ms))` so mid-flight toggle
///   reversals carry smooth momentum with zero curve discontinuity.
/// - When `keepAlive == false` (right Workbench), completely unmounts while collapsed
///   so hidden inspector panels hold ZERO provider subscriptions & ZERO rebuild cost!
/// - Zero full-height `Opacity` `saveLayer` during slide (pure `ClipRect` + `OverflowBox`).
class _AnimatedTabletPane extends StatefulWidget {
  const _AnimatedTabletPane({
    required this.open,
    required this.width,
    required this.alignment,
    required this.child,
    this.keepAlive = true,
    this.snapClose = false,
  });

  final bool open;
  final double width;
  final Alignment alignment;
  final Widget child;
  final bool keepAlive;
  final bool snapClose;

  @override
  State<_AnimatedTabletPane> createState() => _AnimatedTabletPaneState();
}

class _AnimatedTabletPaneState extends State<_AnimatedTabletPane>
    with SingleTickerProviderStateMixin {
  late final AnimationController _ctrl;

  @override
  void initState() {
    super.initState();
    _ctrl = AnimationController(
      vsync: this,
      value: widget.open ? 1.0 : 0.0,
      lowerBound: 0.0,
      upperBound: 1.0,
    );
  }

  @override
  void didUpdateWidget(covariant _AnimatedTabletPane oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.open != widget.open) {
      final target = widget.open ? 1.0 : 0.0;
      final reduceMotion = mounted && GrassBagMotion.reduceMotion(context);
      const paneTolerance = Tolerance(distance: 0.004, velocity: 0.015);
      final clampedVel = _ctrl.velocity.clamp(-6.0, 6.0);
      if (reduceMotion ||
          (widget.snapClose && !widget.open) ||
          ((_ctrl.value - target).abs() <= paneTolerance.distance &&
              clampedVel.abs() <= paneTolerance.velocity)) {
        _ctrl.value = target;
      } else {
        final spring = GrassBagMotion.smooth(duration: const Duration(milliseconds: 320));
        final sim = SpringSimulation(
          spring,
          _ctrl.value,
          target,
          clampedVel,
          snapToEnd: true,
          tolerance: paneTolerance,
        );
        if (target < _ctrl.value) {
          _ctrl.animateBackWith(sim);
        } else {
          _ctrl.animateWith(sim);
        }
      }
    }
  }

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: _ctrl,
      child: widget.child,
      builder: (context, content) {
        final v = _ctrl.value.clamp(0.0, 1.0);
        final hidden = v <= 0.005;
        if (hidden && !widget.open && !widget.keepAlive) {
          return const SizedBox.shrink();
        }
        return SizedBox(
          width: hidden ? 0.0 : widget.width * v,
          child: Offstage(
            offstage: hidden,
            child: TickerMode(
              enabled: !hidden,
              child: ClipRect(
                child: OverflowBox(
                  alignment: widget.alignment,
                  minWidth: widget.width,
                  maxWidth: widget.width,
                  child: IgnorePointer(
                    ignoring: !widget.open,
                    child: content,
                  ),
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}

/// Floating Apple iOS 26 Liquid Glass pill displayed inside GrassBag whenever a native
/// Android phone-control task is actively running or paused, keeping pause/resume & emergency
/// stop within 1 thumb tap even after returning to chat.
/// Isolated leaf subtitle for unified 2-line stacked header pill (workspace + optional host + live status).
class _HeaderLiveSubtitle extends ConsumerWidget {
  const _HeaderLiveSubtitle({
    this.workspaceName = '',
    required this.fallbackHostName,
    this.showHostName = true,
    required this.hostIsLocal,
    required this.textScaler,
  });

  final String workspaceName;
  final String fallbackHostName;
  final bool showHostName;
  final bool hostIsLocal;
  final TextScaler textScaler;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final slice = ref.watch(
      appProvider.select(
        (s) => (
          isStreaming: s.isStreaming,
          isStopping: s.isStopping,
          hasTakeover: s.pendingApprovalInteractionId != null ||
              s.activeQuestion != null ||
              s.activeCordisRequest != null,
          hasQuestion: s.activeQuestion != null,
          phase: s.connectionPhase,
        ),
      ),
    );
    final t = GrassBagTokens.of(context);
    final baseParts = <String>[
      if (workspaceName.trim().isNotEmpty) workspaceName.trim(),
      if (showHostName && fallbackHostName.trim().isNotEmpty) fallbackHostName.trim(),
    ];
    final baseLabel = baseParts.isNotEmpty ? baseParts.join(' · ') : fallbackHostName;
    final String? statusSuffix;
    final Color color;
    if (slice.phase == ConnectionPhase.reconnecting) {
      statusSuffix = '重连中…';
      color = t.warn;
    } else if (slice.hasTakeover) {
      statusSuffix = slice.hasQuestion ? '等待回答' : '等待确认';
      color = t.warn;
    } else if (slice.isStopping) {
      statusSuffix = '停止中…';
      color = t.text2;
    } else if (slice.isStreaming) {
      statusSuffix = '生成中…';
      color = t.primary;
    } else {
      statusSuffix = null;
      color = hostIsLocal ? t.text2 : t.primary;
    }
    final textStyle = TextStyle(
      fontSize: 11.0,
      fontWeight: FontWeight.w600,
      height: 1.1,
      color: color,
    );
    // Keep high-priority live status (等待确认 / 重连中… / 生成中…) strictly non-truncating on narrow phones
    // while gracefully ellipsizing only the workspace/host prefix!
    return AnimatedSwitcher(
      duration: GrassBagMotion.duration(context, const Duration(milliseconds: 200)),
      switchInCurve: GrassBagMotion.nonOverlappingInCurve,
      switchOutCurve: GrassBagMotion.nonOverlappingOutCurve,
      child: statusSuffix == null
          ? Text(
              baseLabel,
              key: ValueKey('$baseLabel|${color.toARGB32()}'),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              textAlign: TextAlign.center,
              textScaler: textScaler,
              style: textStyle,
            )
          : LayoutBuilder(
              key: ValueKey('$baseLabel|$statusSuffix|${color.toARGB32()}'),
              builder: (_, constraints) {
                // In split view even the separator can crowd out the live state.
                // Let the status take the whole line; retain the full accessible name.
                final label = statusSuffix!;
                final compact = constraints.maxWidth < textScaler.scale(11) * (label.length + 5);
                final status = Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  textScaler: textScaler,
                  style: textStyle,
                  semanticsLabel: compact && baseLabel.isNotEmpty ? '$baseLabel · $statusSuffix' : null,
                );
                if (compact || baseLabel.isEmpty) return status;
                return Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Flexible(
                      child: Text(
                        baseLabel,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        textScaler: textScaler,
                        style: textStyle,
                      ),
                    ),
                    Text(' · ', textScaler: textScaler, style: textStyle),
                    status,
                  ],
                );
              },
            ),
    );
  }
}

/// Isolated leaf micro-status tag for single-line header pill (default single local host).
/// Zero parent `GrassBagShell` rebuilds while streaming/reconnecting/awaiting approval!
class _HeaderLiveStatusChip extends ConsumerWidget {
  const _HeaderLiveStatusChip({required this.textScaler});

  final TextScaler textScaler;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final slice = ref.watch(
      appProvider.select(
        (s) => (
          isStreaming: s.isStreaming,
          isStopping: s.isStopping,
          hasTakeover: s.pendingApprovalInteractionId != null ||
              s.activeQuestion != null ||
              s.activeCordisRequest != null,
          hasQuestion: s.activeQuestion != null,
          phase: s.connectionPhase,
        ),
      ),
    );
    final t = GrassBagTokens.of(context);
    final String? label;
    final Color color;
    if (slice.phase == ConnectionPhase.reconnecting) {
      label = '重连中';
      color = t.warn;
    } else if (slice.hasTakeover) {
      label = slice.hasQuestion ? '待回答' : '待确认';
      color = t.warn;
    } else if (slice.isStopping) {
      label = '停止中';
      color = t.text3;
    } else if (slice.isStreaming) {
      label = '生成中';
      color = t.primary;
    } else {
      label = null;
      color = t.text3;
    }
    final dur = GrassBagMotion.duration(context, const Duration(milliseconds: 200));
    return GrassBagMotion.resize(
      context,
      duration: const Duration(milliseconds: 200),
      alignment: Alignment.centerLeft,
      child: AnimatedSwitcher(
        duration: dur,
        switchInCurve: GrassBagMotion.nonOverlappingInCurve,
        switchOutCurve: GrassBagMotion.nonOverlappingOutCurve,
        transitionBuilder: (child, anim) => FadeTransition(
          opacity: anim,
          child: ScaleTransition(
            scale: Tween<double>(begin: 0.82, end: 1.0).animate(anim),
            child: child,
          ),
        ),
        child: label == null
            ? const SizedBox.shrink(key: ValueKey('hdr-chip-empty'))
            : Padding(
                key: ValueKey('hdr-chip-$label'),
                padding: const EdgeInsets.only(left: 6),
                child: Container(
                  padding: const EdgeInsets.symmetric(horizontal: 6.5, vertical: 2.0),
                  decoration: ShapeDecoration(
                    color: color.withValues(alpha: t.isDark ? 0.18 : 0.11),
                    shape: StadiumBorder(
                      side: BorderSide(
                        color: color.withValues(alpha: t.isDark ? 0.36 : 0.24),
                        width: 0.5,
                      ),
                    ),
                  ),
                  child: Text(
                    label,
                    maxLines: 1,
                    textScaler: textScaler,
                    style: TextStyle(
                      fontSize: 10.2,
                      fontWeight: FontWeight.w600,
                      height: 1.15,
                      color: color,
                    ),
                  ),
                ),
              ),
      ),
    );
  }
}

/// Restrained host status dot for the floating top navigation capsule:
/// soft flat translucent outer ring cradling the crisp [GrassBagStatusDot] core.
class _HeaderStatusHaloDot extends StatelessWidget {
  const _HeaderStatusHaloDot({
    required this.color,
    this.size = 6.8,
    this.pulsing = false,
    this.showHalo = true,
  });

  final Color color;
  final double size;
  final bool pulsing;
  final bool showHalo;

  @override
  Widget build(BuildContext context) {
    final isDark = GrassBagTokens.of(context).isDark;
    final core = GrassBagStatusDot(
      size: size,
      color: color,
      pulsing: pulsing,
    );
    if (!showHalo) return core;
    final outerSize = size + 5.0;
    return Container(
      width: outerSize,
      height: outerSize,
      alignment: Alignment.center,
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        color: color.withValues(alpha: isDark ? 0.20 : 0.15),
      ),
      child: core,
    );
  }
}

/// Friendly frosted micro-badge for the top floating host capsule (aligned with R4-U6 / U2).
class _HeaderHostModeBadge extends StatelessWidget {
  const _HeaderHostModeBadge({
    required this.label,
    required this.accent,
    required this.textScaler,
  });

  final String label;
  final Color accent;
  final TextScaler textScaler;

  @override
  Widget build(BuildContext context) {
    final isDark = GrassBagTokens.of(context).isDark;
    final fg = isDark ? Color.lerp(accent, Colors.white, 0.22)! : accent;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6.5, vertical: 2.0),
      decoration: ShapeDecoration(
        color: accent.withValues(alpha: isDark ? 0.17 : 0.11),
        shape: StadiumBorder(
          side: BorderSide(
            color: accent.withValues(alpha: isDark ? 0.26 : 0.18),
            width: 0.5,
          ),
        ),
      ),
      child: Text(
        label,
        maxLines: 1,
        softWrap: false,
        textScaler: textScaler,
        style: TextStyle(
          fontSize: 9.8,
          fontWeight: FontWeight.w600,
          height: 1.15,
          letterSpacing: 0.1,
          color: fg,
        ),
      ),
    );
  }
}

/// Real BackdropFilter + delicate Fresnel glass rim wrapper for floating top nav
/// capsules & circle buttons so scrolled chat bubbles and code blocks softly refract
/// right behind the floating header with crisp WCAG legibility.
class _TopFloatingGlassLens extends StatelessWidget {
  const _TopFloatingGlassLens({
    required this.tier,
    required this.child,
    this.isPill = false,
    this.isCircle = false,
  });

  final GrassBagGlassTier tier;
  final Widget child;
  final bool isPill;
  final bool isCircle;

  @override
  Widget build(BuildContext context) {
    final effective = resolveEffectiveGlassTier(context, tier);
    if (effective == GrassBagGlassTier.solid ||
        GrassBagGlassConfig.useKyantLiquidEngine ||
        GrassBagGlassConfig.supportsNativeShaderBackdrop) {
      return child;
    }
    final isDark = GrassBagTokens.of(context).isDark;
    final Widget blurred = BackdropFilter(
      filter: ui.ImageFilter.blur(
        sigmaX: 14.0,
        sigmaY: 14.0,
        tileMode: ui.TileMode.clamp,
      ),
      child: CustomPaint(
        foregroundPainter: GrassBagFresnelRimPainter(
          isDark: isDark,
          isPill: isPill,
          isCircle: isCircle,
          frosted: true,
          paintTopSheen: false,
        ),
        child: child,
      ),
    );
    final Widget clipped = isCircle
        ? ClipOval(child: blurred)
        : ClipRRect(borderRadius: BorderRadius.circular(999), child: blurred);
    return DecoratedBox(
      decoration: ShapeDecoration(
        shape: isCircle ? const CircleBorder() : const StadiumBorder(),
        shadows: [
          BoxShadow(
            color: isDark ? const Color(0x18060B15) : const Color(0x0C0E2238),
            blurRadius: 12,
            spreadRadius: -3,
            offset: const Offset(0, 3),
          ),
        ],
      ),
      child: clipped,
    );
  }
}

/// Single-line title text with pure-Alpha `ShaderMask(BlendMode.dstIn)` trailing edge fade
/// whenever text exceeds available horizontal width (prevents harsh hard cuts inside glass pills!).
class _AlphaFadeOverflowText extends StatelessWidget {
  const _AlphaFadeOverflowText(
    this.text, {
    required this.style,
    required this.textScaler,
    this.textAlign = TextAlign.start,
  });

  final String text;
  final TextStyle style;
  final TextScaler textScaler;
  final TextAlign textAlign;

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (ctx, constraints) {
        final maxW = constraints.maxWidth;
        final textWidget = Text(
          text,
          maxLines: 1,
          softWrap: false,
          overflow: TextOverflow.clip,
          textAlign: textAlign,
          textScaler: textScaler,
          style: style,
        );
        if (!maxW.isFinite || maxW <= 24.0) return textWidget;
        final tp = TextPainter(
          text: TextSpan(text: text, style: style),
          maxLines: 1,
          textDirection: Directionality.of(ctx),
          textScaler: textScaler,
        )..layout();
        final textWidth = tp.width;
        tp.dispose();
        if (textWidth <= maxW + 0.5) return textWidget;
        final fadeStop = ((maxW - 18.0) / maxW).clamp(0.55, 0.94);
        return ShaderMask(
          blendMode: BlendMode.dstIn,
          shaderCallback: (rect) => LinearGradient(
            begin: Alignment.centerLeft,
            end: Alignment.centerRight,
            colors: const [Colors.white, Colors.white, Colors.transparent],
            stops: [0.0, fadeStop, 1.0],
          ).createShader(rect),
          child: textWidget,
        );
      },
    );
  }
}

class _LivePhoneControlOverlayPill extends ConsumerStatefulWidget {
  const _LivePhoneControlOverlayPill({this.onOpenPhoneControl});

  final VoidCallback? onOpenPhoneControl;

  @override
  ConsumerState<_LivePhoneControlOverlayPill> createState() =>
      _LivePhoneControlOverlayPillState();
}

class _LivePhoneControlOverlayPillState
    extends ConsumerState<_LivePhoneControlOverlayPill> {
  bool _supplementExpanded = false;
  final TextEditingController _supplementCtrl = TextEditingController();
  final FocusNode _supplementFocus = FocusNode();

  @override
  void dispose() {
    _supplementCtrl.dispose();
    _supplementFocus.dispose();
    super.dispose();
  }

  Future<void> _submitSupplement(GrassBagController ctrl) async {
    final raw = _supplementCtrl.text.trim();
    if (raw.isEmpty) return;
    final ok = await ctrl.handlePhoneSupplementInstruction(text: raw);
    if (!mounted) return;
    if (ok) {
      _supplementCtrl.clear();
      _supplementFocus.unfocus();
      setState(() => _supplementExpanded = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final slice = ref.watch(
      appProvider.select(
        (s) => (
          active: s.phoneLiveActive,
          paused: s.phoneLivePaused,
          supplementActive: s.phoneSupplementInputActive,
          handoffReason: s.phoneHandoffReason,
          action: s.phoneLiveAction,
          app: s.phoneLiveApp,
          steps: s.phoneLiveSteps,
          tier: s.glassTier,
        ),
      ),
    );
    final showLivePill = slice.active || slice.handoffReason.isNotEmpty;
    if (!showLivePill && _supplementExpanded) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _supplementExpanded) {
          setState(() => _supplementExpanded = false);
        }
      });
    }
    final t = GrassBagTokens.of(context);
    final style = GrassBagIos27Style.of(context);
    final ctrl = ref.read(appProvider.notifier);
    final hasHandoff = slice.handoffReason.isNotEmpty;
    final statusColor =
        (slice.paused || slice.supplementActive || hasHandoff) ? t.warn : t.primary;
    final title = hasHandoff
        ? '等待你手动完成操作'
        : (slice.supplementActive
            ? '正在胶囊中输入补充要求…'
            : (slice.paused
                ? '手机操控已暂停'
                : (slice.action.isNotEmpty ? slice.action : '正在操控手机…')));
    final subParts = <String>[
      if (hasHandoff) slice.handoffReason,
      if (!hasHandoff && slice.steps > 0) '第 ${slice.steps} 步',
      if (!hasHandoff && slice.app.isNotEmpty) slice.app,
    ];

    return GrassBagSmoothDisclosure(
      expanded: showLivePill,
      fade: false,
      useMaterialize: true,
      materializeTier: slice.tier,
      child: !showLivePill
          ? const SizedBox.shrink()
          : Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: Center(
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 440),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      GrassBagNeutralGlassCard(
                        borderRadius: hasHandoff ? 22 : 999,
                        padding: const EdgeInsets.fromLTRB(12, 6, 6, 6),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            GrassBagStatusDot(
                              size: 8.5,
                              color: statusColor,
                              pulsing: !slice.paused || hasHandoff || slice.supplementActive,
                            ),
                            const SizedBox(width: 8),
                            Flexible(
                              child: GrassBagSpringTap(
                                haptic: true,
                                enablePointerGlow: false,
                                enabled: widget.onOpenPhoneControl != null,
                                onTap: () => widget.onOpenPhoneControl?.call(),
                                child: Column(
                                  mainAxisSize: MainAxisSize.min,
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Text(
                                      title,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: style.textStyle(
                                        fontSize: 12.5,
                                        fontWeight: FontWeight.w600,
                                        color: style.text,
                                      ),
                                    ),
                                    if (subParts.isNotEmpty)
                                      Text(
                                        subParts.join(' · '),
                                        maxLines: hasHandoff ? 2 : 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: style.textStyle(
                                          fontSize: 11,
                                          fontFeatures: const [FontFeature.tabularFigures()],
                                          color: hasHandoff ? style.textSecondary : style.textMuted,
                                        ),
                                      ),
                                  ],
                                ),
                              ),
                            ),
                            const SizedBox(width: 8),
                            if (!hasHandoff) ...[
                              Tooltip(
                                message: '随时补充要求',
                                excludeFromSemantics: true,
                                child: GrassBagIos27ActionButton(
                                  label: '补充',
                                  icon: CupertinoIcons.keyboard,
                                  height: 32,
                                  padding: const EdgeInsets.symmetric(horizontal: 10),
                                  variant: _supplementExpanded
                                      ? GrassBagIos27ButtonStyle.ghost
                                      : GrassBagIos27ButtonStyle.secondary,
                                  onTap: () {
                                    setState(() => _supplementExpanded = !_supplementExpanded);
                                    if (_supplementExpanded) {
                                      WidgetsBinding.instance.addPostFrameCallback((_) {
                                        if (mounted) _supplementFocus.requestFocus();
                                      });
                                    } else {
                                      _supplementFocus.unfocus();
                                    }
                                  },
                                ),
                              ),
                              const SizedBox(width: 6),
                            ],
                            Tooltip(
                              message: hasHandoff
                                  ? '我已完成手动操作，继续执行'
                                  : (slice.paused ? '继续手机操控' : '暂停手机操控'),
                              excludeFromSemantics: true,
                              child: GrassBagIos27ActionButton(
                                label: hasHandoff
                                    ? '已完成，继续'
                                    : (slice.paused ? '继续' : '暂停'),
                                height: 32,
                                padding: const EdgeInsets.symmetric(horizontal: 10),
                                variant: hasHandoff
                                    ? GrassBagIos27ButtonStyle.primary
                                    : GrassBagIos27ButtonStyle.secondary,
                                onTap: () => unawaited(
                                  ctrl.setPhonePaused(hasHandoff ? false : !slice.paused),
                                ),
                              ),
                            ),
                            const SizedBox(width: 6),
                            Tooltip(
                              message: '立即紧急停止操控',
                              excludeFromSemantics: true,
                              child: GrassBagIos27ActionButton(
                                label: '急停',
                                height: 32,
                                padding: const EdgeInsets.symmetric(horizontal: 10),
                                variant: GrassBagIos27ButtonStyle.destructive,
                                onTap: ctrl.triggerEmergencyStop,
                              ),
                            ),
                          ],
                        ),
                      ),
                      if (_supplementExpanded) ...[
                        const SizedBox(height: 6),
                        GrassBagNeutralGlassCard(
                          borderRadius: 24,
                          padding: const EdgeInsets.fromLTRB(12, 4, 5, 4),
                          child: Row(
                            children: [
                              Container(
                                width: 7,
                                height: 7,
                                decoration: BoxDecoration(
                                  color: style.warn,
                                  shape: BoxShape.circle,
                                ),
                              ),
                              const SizedBox(width: 8),
                              Expanded(
                                child: CupertinoTextField(
                                  controller: _supplementCtrl,
                                  focusNode: _supplementFocus,
                                  placeholder: '随时补充要求或纠正下一步…',
                                  placeholderStyle: style.textStyle(
                                    fontSize: 12.5,
                                    color: style.textMuted,
                                  ),
                                  style: style.textStyle(fontSize: 13, color: style.text),
                                  decoration: null,
                                  padding: const EdgeInsets.symmetric(vertical: 7),
                                  textInputAction: TextInputAction.send,
                                  onSubmitted: (_) => unawaited(_submitSupplement(ctrl)),
                                ),
                              ),
                              const SizedBox(width: 6),
                              GrassBagIos27ActionButton(
                                label: '发送',
                                icon: CupertinoIcons.arrow_up,
                                height: 32,
                                padding: const EdgeInsets.symmetric(horizontal: 10),
                                variant: GrassBagIos27ButtonStyle.primary,
                                onTap: () => unawaited(_submitSupplement(ctrl)),
                              ),
                            ],
                          ),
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

/// Horizontal drag recognizer for the left screen edge that ONLY claims rightward drags
/// (`dx > 0`) BEFORE arena acceptance, yielding initial leftward drags cleanly to horizontally
/// scrollable code blocks / tables while STILL allowing smooth leftward drag-back once accepted!
class _RightOnlyHorizontalDragGestureRecognizer extends HorizontalDragGestureRecognizer {
  bool _accepted = false;

  @override
  void acceptGesture(int pointer) {
    _accepted = true;
    super.acceptGesture(pointer);
  }

  @override
  void rejectGesture(int pointer) {
    _accepted = false;
    super.rejectGesture(pointer);
  }

  @override
  void didStopTrackingLastPointer(int pointer) {
    _accepted = false;
    super.didStopTrackingLastPointer(pointer);
  }

  @override
  void handleEvent(PointerEvent event) {
    if (!_accepted && event is PointerMoveEvent && event.delta.dx < -1.5) {
      resolve(GestureDisposition.rejected);
      return;
    }
    super.handleEvent(event);
  }
}

/// Zero-overhead RenderProxyBox height reporter for the unified floating top banner stack
/// so the progressive feather scrim, chat ListView top inset, and composer clearance always
/// match exact measured banner height across any font scale or stacked banner combo.
class _ReportedHeightBox extends SingleChildRenderObjectWidget {
  const _ReportedHeightBox({
    required this.onHeightChanged,
    required super.child,
  });

  final ValueChanged<double> onHeightChanged;

  @override
  RenderObject createRenderObject(BuildContext context) =>
      _RenderReportedHeightBox(onHeightChanged);

  @override
  void updateRenderObject(BuildContext context, _RenderReportedHeightBox renderObject) {
    renderObject.onHeightChanged = onHeightChanged;
  }
}

class _RenderReportedHeightBox extends RenderProxyBox {
  _RenderReportedHeightBox(this.onHeightChanged);

  ValueChanged<double> onHeightChanged;
  double _lastHeight = -1.0;

  @override
  void performLayout() {
    super.performLayout();
    final h = size.height;
    if ((h - _lastHeight).abs() > 0.5) {
      _lastHeight = h;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        onHeightChanged(h);
      });
    }
  }
}

/// Isolated tiny top-left drawer button badge for background pending approvals, unread, or running chats.
class _DrawerButtonStatusBadge extends ConsumerWidget {
  const _DrawerButtonStatusBadge();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final counts = ref.watch(
      appProvider.select((s) {
        final curId = s.activeSessionId;
        var pending = 0;
        var unread = 0;
        var running = 0;
        for (final sess in s.sessions) {
          if (sess.archived || sess.id == curId) continue;
          if (sess.pendingApproval) pending++;
          if (sess.unread) unread++;
          if (sess.running) running++;
        }
        return (pending: pending, unread: unread, running: running);
      }),
    );
    final t = GrassBagTokens.of(context);
    final badgeCutoutBorder = t.isDark
        ? Color.lerp(t.cardSolid, t.bgTop, 0.45)!.withValues(alpha: 0.92)
        : Colors.white.withValues(alpha: 0.92);
    final Widget badgeChild;
    if (counts.pending == 0 && counts.unread == 0 && counts.running == 0) {
      badgeChild = const SizedBox.shrink(key: ValueKey('drawer-badge-none'));
    } else if (counts.pending > 0) {
      badgeChild = Container(
        key: ValueKey('drawer-badge-p-${counts.pending}'),
        constraints: const BoxConstraints(minWidth: 16, minHeight: 16),
        padding: const EdgeInsets.symmetric(horizontal: 4),
        decoration: ShapeDecoration(
          color: t.warn,
          shape: StadiumBorder(
            side: BorderSide(color: badgeCutoutBorder, width: 1.5),
          ),
        ),
        alignment: Alignment.center,
        child: Text(
          counts.pending > 9 ? '9+' : '${counts.pending}',
          style: const TextStyle(
            fontSize: 10.5,
            fontWeight: FontWeight.w700,
            color: Colors.white,
            height: 1.0,
          ),
        ),
      );
    } else {
      final dotColor = counts.unread > 0 ? t.primary : t.ok;
      badgeChild = Container(
        key: ValueKey('drawer-badge-dot-${dotColor.toARGB32()}'),
        width: 10,
        height: 10,
        decoration: BoxDecoration(
          color: dotColor,
          shape: BoxShape.circle,
          border: Border.all(color: badgeCutoutBorder, width: 1.5),
        ),
      );
    }
    return AnimatedSwitcher(
      duration: GrassBagMotion.duration(context, const Duration(milliseconds: 190)),
      switchInCurve: GrassBagMotion.nonOverlappingInCurve,
      switchOutCurve: GrassBagMotion.nonOverlappingOutCurve,
      transitionBuilder: (child, anim) => FadeTransition(
        opacity: anim,
        child: ScaleTransition(
          scale: Tween<double>(begin: 0.65, end: 1.0).animate(anim),
          child: child,
        ),
      ),
      child: badgeChild,
    );
  }
}

/// Compact dismissible top pill when a background session is blocked awaiting user approval.
class _ReconnectingRecoveryBannerPill extends ConsumerWidget {
  const _ReconnectingRecoveryBannerPill({required this.tier});

  final GrassBagGlassTier tier;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final slice = ref.watch(
      appProvider.select(
        (s) => (
          reconnecting: s.connectionPhase == ConnectionPhase.reconnecting,
          hostId: s.activeHostId,
          hostName: s.activeHost.name,
        ),
      ),
    );
    final t = GrassBagTokens.of(context);
    final ctrl = ref.read(appProvider.notifier);
    return GrassBagSmoothDisclosure(
      expanded: slice.reconnecting,
      fade: false,
      useMaterialize: true,
      materializeTier: tier,
      child: !slice.reconnecting
          ? const SizedBox.shrink()
          : Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 440),
          child: GrassBagGlass(
            key: const ValueKey('top-reconnecting-recovery-pill'),
            tier: tier,
            borderRadius: 24,
            elevated: true,
            interactiveGlow: false,
            padding: const EdgeInsets.fromLTRB(14, 0, 4, 0),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                GrassBagStatusDot(color: t.warn, pulsing: true, size: 7.5),
                const SizedBox(width: 7),
                Flexible(
                  child: Text(
                    '连接中断 · ${slice.hostName}',
                    semanticsLabel: '与${slice.hostName}的连接中断，正在重连',
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                      color: t.text,
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                GrassBagSpringTap(
                  key: const ValueKey('top-reconnecting-now-btn'),
                  minHitHeight: 48,
                  minHitWidth: 48,
                  pressedScale: 0.94,
                  enablePointerGlow: false,
                  haptic: true,
                  onTap: () => unawaited(ctrl.probeAndRefreshHost(slice.hostId)),
                  child: GrassBagFresnelGlassSurface(
                    isPill: true,
                    innerWell: true,
                    interactive: true,
                    tintColor: t.warnSoft,
                    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4.5),
                    child: Text(
                      '立即重连',
                      style: TextStyle(
                        fontSize: 11.5,
                        fontWeight: FontWeight.w600,
                        color: t.warn,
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
    );
  }
}

/// Compact dismissible top pill when a background session is blocked awaiting user approval.
class _BackgroundApprovalBannerPill extends ConsumerStatefulWidget {
  const _BackgroundApprovalBannerPill({required this.tier});

  final GrassBagGlassTier tier;

  @override
  ConsumerState<_BackgroundApprovalBannerPill> createState() =>
      _BackgroundApprovalBannerPillState();
}

class _BackgroundApprovalBannerPillState
    extends ConsumerState<_BackgroundApprovalBannerPill> {
  final Set<String> _dismissedIds = <String>{};

  @override
  Widget build(BuildContext context) {
    final ctrl = ref.read(appProvider.notifier);
    final bgSig = ref.watch(
      appProvider.select((s) {
        StringBuffer? buf;
        for (final sess in s.sessions) {
          if (!sess.archived && sess.pendingApproval && !ctrl.sessionInCurrentChat(sess.id)) {
            (buf ??= StringBuffer())
              ..write(sess.id)
              ..write('\u001F')
              ..write(sess.title)
              ..write('\u001E');
          }
        }
        return buf?.toString() ?? '';
      }),
    );
    final allBgPending = bgSig.isEmpty
        ? const <({String id, String title})>[]
        : () {
            final s = ref.read(appProvider);
            return [
              for (final sess in s.sessions)
                if (!sess.archived && sess.pendingApproval && !ctrl.sessionInCurrentChat(sess.id))
                  (id: sess.id, title: sess.title),
            ];
          }();
    final activePendingIds = {for (final x in allBgPending) x.id};
    _dismissedIds.removeWhere((id) => !activePendingIds.contains(id));
    final bgPending = allBgPending.where((x) => !_dismissedIds.contains(x.id)).firstOrNull;
    final t = GrassBagTokens.of(context);
    return GrassBagSmoothDisclosure(
      expanded: bgPending != null,
      fade: false,
      useMaterialize: true,
      materializeTier: widget.tier,
      child: bgPending == null
          ? const SizedBox.shrink()
          : Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: Center(
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Flexible(
                      child: GrassBagGlassPillButton(
                        tier: widget.tier,
                        height: 36,
                        padding: const EdgeInsets.symmetric(horizontal: 12),
                        onTap: () => ref.read(appProvider.notifier).selectSession(bgPending.id),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            GrassBagStatusDot(color: t.warn, pulsing: true, size: 7),
                            const SizedBox(width: 7),
                            Flexible(
                              child: ConstrainedBox(
                                constraints: const BoxConstraints(maxWidth: 210),
                                child: Text(
                                  '「${bgPending.title}」有新请求 · 前往处理',
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: 12,
                                    fontWeight: FontWeight.w600,
                                    color: t.warn,
                                  ),
                                ),
                              ),
                            ),
                            const SizedBox(width: 4),
                            Icon(CupertinoIcons.chevron_right, size: 11.5, color: t.warn),
                          ],
                        ),
                      ),
                    ),
                    const SizedBox(width: 6),
                    GrassBagGlassCircleButton(
                      tier: widget.tier,
                      size: 36,
                      iconSize: 13,
                      icon: CupertinoIcons.xmark,
                      iconColor: t.text2,
                      tooltip: '暂不提示',
                      onTap: () => setState(() => _dismissedIds.add(bgPending.id)),
                    ),
                  ],
                ),
              ),
            ),
    );
  }
}

typedef InChatSearchHit = ({String turnId, int occInTurn, double relOffset});

/// Incremental, content-fingerprinted cache for in-chat search hits.
///
/// Avoids rescanning unchanged historical turns during streaming or unrelated rebuilds:
/// - Unchanged turns hit an O(1) pointer/content-equality check and reuse cached per-turn hits.
/// - Only turns whose searchable text actually changed are scanned.
/// - Fully clears cached turn references on [reset] so old conversations are never retained.
@visibleForTesting
class GrassBagInChatSearchCache {
  GrassBagInChatSearchCache({
    List<InChatSearchHit> Function(NormalizedTurn turn, String normalizedQuery)? scanTurn,
  }) : _scanTurn = scanTurn ?? scanInChatSearchHitsForTurn;

  final List<InChatSearchHit> Function(NormalizedTurn turn, String normalizedQuery) _scanTurn;

  String _cachedNormalizedQuery = '';
  List<NormalizedTurn>? _lastTurnsRef;
  List<InChatSearchHit> _cachedHits = const [];
  final Map<String, ({NormalizedTurn turn, List<InChatSearchHit> hits})> _perTurnCache =
      <String, ({NormalizedTurn turn, List<InChatSearchHit> hits})>{};

  @visibleForTesting
  int debugTurnScanCount = 0;

  @visibleForTesting
  int debugComputeCallCount = 0;

  String get cachedNormalizedQuery => _cachedNormalizedQuery;
  List<InChatSearchHit> get cachedHits => _cachedHits;

  static List<InChatSearchHit> scanInChatSearchHitsForTurn(
    NormalizedTurn turn,
    String normalizedQuery,
  ) {
    if (normalizedQuery.isEmpty) return const [];
    final offsets = locateSearchOccurrencesInTurn(turn, normalizedQuery);
    if (offsets.isNotEmpty) {
      return <InChatSearchHit>[
        for (var k = 0; k < offsets.length; k++)
          (turnId: turn.turnId, occInTurn: k, relOffset: offsets[k]),
      ];
    }
    // Fallback check for notice / action-card steps not weighted in locateSearchOccurrencesInTurn
    final extraHit = turn.steps.any((step) {
      return switch (step) {
        NoticeStep s => s.text.toLowerCase().contains(normalizedQuery),
        ActionCardStep s =>
          (s.sdui['title']?.toString().toLowerCase().contains(normalizedQuery) ?? false) ||
              (s.sdui['text']?.toString().toLowerCase().contains(normalizedQuery) ?? false) ||
              (s.sdui['summary']?.toString().toLowerCase().contains(normalizedQuery) ?? false),
        _ => false,
      };
    });
    if (extraHit) {
      return <InChatSearchHit>[
        (turnId: turn.turnId, occInTurn: 0, relOffset: 0.4),
      ];
    }
    return const [];
  }

  static bool _searchableStepEquals(Object a, Object b) {
    if (identical(a, b)) return true;
    if (a.runtimeType != b.runtimeType) return false;
    return switch ((a, b)) {
      (ReasoningStep x, ReasoningStep y) => x.text == y.text,
      (ToolStep x, ToolStep y) =>
        x.name == y.name && x.title == y.title && x.summary == y.summary,
      (NoticeStep x, NoticeStep y) => x.text == y.text,
      (ActionCardStep x, ActionCardStep y) =>
        x.sdui['title'] == y.sdui['title'] &&
        x.sdui['text'] == y.sdui['text'] &&
        x.sdui['summary'] == y.sdui['summary'],
      _ => true,
    };
  }

  static bool _turnSearchableContentEquals(NormalizedTurn a, NormalizedTurn b) {
    if (identical(a, b)) return true;
    if (a.turnId != b.turnId ||
        a.userMessage?.text != b.userMessage?.text ||
        a.assistantText != b.assistantText ||
        a.errorMessage != b.errorMessage) {
      return false;
    }
    if (identical(a.steps, b.steps)) return true;
    if (a.steps.length != b.steps.length) return false;
    for (var i = 0; i < a.steps.length; i++) {
      if (!_searchableStepEquals(a.steps[i], b.steps[i])) return false;
    }
    return true;
  }

  static bool hitsEqual(List<InChatSearchHit> a, List<InChatSearchHit> b) {
    if (identical(a, b)) return true;
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  List<InChatSearchHit> compute(List<NormalizedTurn> turns, String rawQuery) {
    final q = rawQuery.trim().toLowerCase();
    if (q.isEmpty) {
      reset();
      return const [];
    }
    if (q == _cachedNormalizedQuery && identical(_lastTurnsRef, turns)) {
      return _cachedHits;
    }
    debugComputeCallCount++;
    if (q != _cachedNormalizedQuery) {
      _perTurnCache.clear();
      _cachedNormalizedQuery = q;
    }
    final nextCache = <String, ({NormalizedTurn turn, List<InChatSearchHit> hits})>{};
    final hits = <InChatSearchHit>[];
    for (final turn in turns) {
      final prev = _perTurnCache[turn.turnId];
      final List<InChatSearchHit> turnHits;
      if (prev != null && _turnSearchableContentEquals(prev.turn, turn)) {
        turnHits = prev.hits;
      } else {
        debugTurnScanCount++;
        turnHits = _scanTurn(turn, q);
      }
      nextCache[turn.turnId] = (turn: turn, hits: turnHits);
      if (turnHits.isNotEmpty) {
        hits.addAll(turnHits);
      }
    }
    _perTurnCache
      ..clear()
      ..addAll(nextCache);
    _lastTurnsRef = turns;
    if (!hitsEqual(_cachedHits, hits)) {
      _cachedHits = List<InChatSearchHit>.unmodifiable(hits);
    }
    return _cachedHits;
  }

  void reset() {
    _cachedNormalizedQuery = '';
    _lastTurnsRef = null;
    _cachedHits = const [];
    _perTurnCache.clear();
  }
}

@visibleForTesting
int debugInChatSearchComputeCountOf(State<GrassBagShell> state) =>
    (state as _GrassBagShellState)._inChatSearchCache.debugComputeCallCount;

@visibleForTesting
int debugInChatSearchTurnScanCountOf(State<GrassBagShell> state) =>
    (state as _GrassBagShellState)._inChatSearchCache.debugTurnScanCount;

@visibleForTesting
int debugActiveTypingCountOf(State<GrassBagShell> state) =>
    (state as _GrassBagShellState)._activeTypingCount;

@visibleForTesting
bool debugStickToBottomOf(State<GrassBagShell> state) =>
    (state as _GrassBagShellState)._scrollCtrl.stickToBottom;

@visibleForTesting
void debugSimulateTypingActiveChanged(State<GrassBagShell> state, bool active) =>
    (state as _GrassBagShellState)._handleTypingActiveChanged(active);

@visibleForTesting
String? debugHighlightedTurnIdOf(State<GrassBagShell> state) =>
    (state as _GrassBagShellState)._highlightedTurnId;

@visibleForTesting
bool debugHasActiveHighlightTimerOf(State<GrassBagShell> state) =>
    (state as _GrassBagShellState)._highlightClearTimer?.isActive ?? false;

@visibleForTesting
void debugJumpToTurnById(
  State<GrassBagShell> state,
  String turnId, {
  bool highlight = true,
}) =>
    (state as _GrassBagShellState)._jumpToTurnById(turnId, highlight: highlight);

@visibleForTesting
bool debugJobsRouteOpenOf(State<GrassBagShell> state) =>
    (state as _GrassBagShellState)._jobsRouteOpen;

/// Compact floating Liquid Glass In-Chat Search bar (`Cmd/Ctrl+F`, visible top search button, or header menu).
/// Explicitly displays loaded search scope and offers 1-tap "加载更早继续搜" when older turns exist.
class _InChatSearchBar extends ConsumerWidget {
  const _InChatSearchBar({
    required this.controller,
    required this.focusNode,
    required this.query,
    required this.cursor,
    required this.tier,
    required this.matchesListenable,
    required this.onChanged,
    required this.onStep,
    required this.onClose,
    this.onLoadOlderTurns,
  });

  final TextEditingController controller;
  final FocusNode focusNode;
  final String query;
  final int cursor;
  final GrassBagGlassTier tier;
  final ValueListenable<List<InChatSearchHit>> matchesListenable;
  final ValueChanged<String> onChanged;
  final ValueChanged<int> onStep;
  final VoidCallback onClose;
  final Future<void> Function()? onLoadOlderTurns;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final slice = ref.watch(
      appProvider.select(
        (s) => (
          turnsCount: s.turns.length,
          hasMoreTurns: s.hasMoreTurns,
          loadingOlderTurns: s.loadingOlderTurns,
        ),
      ),
    );
    final ctrl = ref.read(appProvider.notifier);
    final t = GrassBagTokens.of(context);
    final hasQuery = query.trim().isNotEmpty;
    final placeholder = slice.hasMoreTurns
        ? '在已加载的 ${slice.turnsCount} 轮中搜索…'
        : '搜索本对话全部 ${slice.turnsCount} 轮…';
    return ValueListenableBuilder<List<InChatSearchHit>>(
      valueListenable: matchesListenable,
      builder: (context, matches, _) {
        final countLabel = !hasQuery
            ? ''
            : (matches.isEmpty
                ? '0 / 0'
                : '${(cursor % matches.length) + 1} / ${matches.length}');
        return GrassBagGlass(
          tier: tier,
          borderRadius: 22,
          elevated: true,
          interactiveGlow: false,
          padding: const EdgeInsets.fromLTRB(12, 3, 4, 3),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Icon(CupertinoIcons.search, size: 15, color: t.text3),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Focus(
                      canRequestFocus: false,
                      skipTraversal: true,
                      onKeyEvent: (_, event) {
                        if (event is! KeyDownEvent && event is! KeyRepeatEvent) {
                          return KeyEventResult.ignored;
                        }
                        final composing = controller.value.composing;
                        if (composing.isValid && !composing.isCollapsed) {
                          return KeyEventResult.ignored;
                        }
                        if (event.logicalKey == LogicalKeyboardKey.arrowUp) {
                          if (matches.isNotEmpty) onStep(-1);
                          return KeyEventResult.handled;
                        }
                        if (event.logicalKey == LogicalKeyboardKey.arrowDown) {
                          if (matches.isNotEmpty) onStep(1);
                          return KeyEventResult.handled;
                        }
                        if (event is KeyDownEvent &&
                            (event.logicalKey == LogicalKeyboardKey.enter ||
                                event.logicalKey == LogicalKeyboardKey.numpadEnter) &&
                            HardwareKeyboard.instance.isShiftPressed) {
                          if (matches.isNotEmpty) onStep(-1);
                          return KeyEventResult.handled;
                        }
                        return KeyEventResult.ignored;
                      },
                      child: CupertinoTextField(
                        controller: controller,
                        focusNode: focusNode,
                        placeholder: placeholder,
                        placeholderStyle: TextStyle(fontSize: 13, color: t.text3),
                        style: TextStyle(fontSize: 13.5, color: t.text),
                        cursorColor: t.primary,
                        contextMenuBuilder: buildGrassBagEditableContextMenu,
                        decoration: const BoxDecoration(),
                        padding: const EdgeInsets.symmetric(vertical: 7),
                        textInputAction: TextInputAction.search,
                        onChanged: onChanged,
                        onSubmitted: (_) => onStep(1),
                      ),
                    ),
                  ),
                  AnimatedSize(
                    duration: GrassBagMotion.duration(
                      context,
                      const Duration(milliseconds: 160),
                      reduced: const Duration(milliseconds: 1),
                    ),
                    curve: Curves.easeOutCubic,
                    alignment: Alignment.centerRight,
                    child: hasQuery
                        ? Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              const SizedBox(width: 6),
                              Text(
                                countLabel,
                                style: TextStyle(
                                  fontSize: 11.5,
                                  fontWeight: FontWeight.w600,
                                  fontFeatures: const [FontFeature.tabularFigures()],
                                  color: matches.isEmpty ? t.err : t.text3,
                                ),
                              ),
                              const SizedBox(width: 4),
                              Tooltip(
                                message: '清空搜索词',
                                excludeFromSemantics: true,
                                child: Semantics(
                                  button: true,
                                  label: '清空搜索词',
                                  child: GrassBagSpringTap(
                                    haptic: true,
                                    enablePointerGlow: false,
                                    minHitWidth: 36,
                                    minHitHeight: 38,
                                    onTap: () {
                                      controller.clear();
                                      onChanged('');
                                      focusNode.requestFocus();
                                    },
                                    child: SizedBox(
                                      width: 34,
                                      height: 36,
                                      child: Center(
                                        child: Icon(
                                          CupertinoIcons.clear_circled_solid,
                                          size: 15,
                                          color: t.text3.withValues(alpha: 0.78),
                                        ),
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                              Container(
                                width: 0.6,
                                height: 16,
                                margin: const EdgeInsets.symmetric(horizontal: 5),
                                color: t.sep,
                              ),
                              Tooltip(
                                message: '上一条匹配（Shift+Enter）',
                                excludeFromSemantics: true,
                                child: Semantics(
                                  button: true,
                                  enabled: matches.isNotEmpty,
                                  label: '上一条匹配',
                                  child: GrassBagSpringTap(
                                    enabled: matches.isNotEmpty,
                                    haptic: true,
                                    enablePointerGlow: false,
                                    minHitWidth: 38,
                                    minHitHeight: 38,
                                    onTap: () => onStep(-1),
                                    child: SizedBox(
                                      width: 36,
                                      height: 36,
                                      child: Center(
                                        child: Icon(
                                          CupertinoIcons.chevron_up,
                                          size: 15,
                                          color: matches.isEmpty
                                              ? t.text3.withValues(alpha: 0.4)
                                              : t.text2,
                                        ),
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                              const SizedBox(width: 4),
                              Tooltip(
                                message: '下一条匹配（Enter）',
                                excludeFromSemantics: true,
                                child: Semantics(
                                  button: true,
                                  enabled: matches.isNotEmpty,
                                  label: '下一条匹配',
                                  child: GrassBagSpringTap(
                                    enabled: matches.isNotEmpty,
                                    haptic: true,
                                    enablePointerGlow: false,
                                    minHitWidth: 38,
                                    minHitHeight: 38,
                                    onTap: () => onStep(1),
                                    child: SizedBox(
                                      width: 36,
                                      height: 36,
                                      child: Center(
                                        child: Icon(
                                          CupertinoIcons.chevron_down,
                                          size: 15,
                                          color: matches.isEmpty
                                              ? t.text3.withValues(alpha: 0.4)
                                              : t.text2,
                                        ),
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                              const SizedBox(width: 4),
                            ],
                          )
                        : const SizedBox.shrink(),
                  ),
                  Tooltip(
                    message: '关闭搜索',
                    excludeFromSemantics: true,
                    child: Semantics(
                      button: true,
                      label: '关闭搜索',
                      child: GrassBagSpringTap(
                        haptic: true,
                        enablePointerGlow: false,
                        minHitWidth: 38,
                        minHitHeight: 38,
                        onTap: onClose,
                        child: SizedBox(
                          width: 36,
                          height: 36,
                          child: Center(
                            child: Icon(CupertinoIcons.xmark, size: 14.5, color: t.text2),
                          ),
                        ),
                      ),
                    ),
                  ),
                ],
              ),
              if (slice.hasMoreTurns) ...[
                Divider(height: 0.5, color: t.sep),
                Padding(
                  padding: const EdgeInsets.fromLTRB(2, 5, 4, 3),
                  child: Row(
                    children: [
                      Expanded(
                        child: Text(
                          '检索范围：已加载的 ${slice.turnsCount} 轮（不含更早记录）',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(fontSize: 11, color: t.text3),
                        ),
                      ),
                      const SizedBox(width: 8),
                      GrassBagSpringTap(
                        key: const ValueKey('inchat-search-load-older-btn'),
                        enabled: !slice.loadingOlderTurns,
                        pressedScale: 0.94,
                        enablePointerGlow: false,
                        haptic: true,
                        onTap: () async {
                          if (onLoadOlderTurns != null) {
                            await onLoadOlderTurns!();
                          } else {
                            await ctrl.loadOlderTurns();
                          }
                        },
                        child: GrassBagFresnelGlassSurface(
                          isPill: true,
                          innerWell: true,
                          interactive: true,
                          tintColor: t.primarySoft,
                          padding: const EdgeInsets.symmetric(horizontal: 8.5, vertical: 3.5),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              if (slice.loadingOlderTurns) ...[
                                GrassBagActivityIndicator(radius: 5.5, color: t.primary),
                                const SizedBox(width: 5),
                              ],
                              Text(
                                slice.loadingOlderTurns ? '加载中…' : '继续查找更早记录',
                                style: TextStyle(
                                  fontSize: 11,
                                  fontWeight: FontWeight.w600,
                                  color: t.primary,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ],
          ),
        );
      },
    );
  }
}

/// Compact floating pill surfacing the consolidated Pending Inbox whenever failed jobs,
/// pending interactions, or unconfirmed drafts need user action.
class _PendingInboxBannerPill extends ConsumerWidget {
  const _PendingInboxBannerPill({
    required this.tier,
    required this.onOpenInbox,
  });

  final GrassBagGlassTier tier;
  final VoidCallback onOpenInbox;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final ctrl = ref.read(appProvider.notifier);
    final slice = ref.watch(
      appProvider.select(
        (s) {
          var bgApprovalBannerCount = 0;
          for (final sess in s.sessions) {
            if (!sess.archived && sess.pendingApproval && !ctrl.sessionInCurrentChat(sess.id)) {
              bgApprovalBannerCount++;
            }
          }
          return (
            pendingInteractions: s.pendingInteractions.length,
            failedJobs: s.failedJobsCount,
            unsentCount: s.unsentOutboxCountForActiveHost,
            hasInlineUnsentStrip: s.offlineUnsentNotice != null && (!s.isDshConnected || s.isTemporaryChat),
            hasActiveTakeover: s.pendingApprovalCommand != null ||
                s.activeQuestion != null ||
                s.activeCordisRequest != null,
            activePendingCount: s.activePendingInteractionCount,
            bgApprovalBannerCount: bgApprovalBannerCount,
          );
        },
      ),
    );
    // Avoid duplicating when the ONLY pending item is already displayed inline in the composer
    // or directly surfaced by `_BackgroundApprovalBannerPill` right above us!
    final backgroundInteractions =
        (slice.pendingInteractions - (slice.hasActiveTakeover ? slice.activePendingCount : 0))
            .clamp(0, 999);
    final uncoveredBackgroundInteractions =
        (backgroundInteractions - slice.bgApprovalBannerCount).clamp(0, 999);
    final actionableOutsideComposer = uncoveredBackgroundInteractions +
        slice.failedJobs +
        (slice.hasInlineUnsentStrip ? 0 : slice.unsentCount);
    final showInboxPill = actionableOutsideComposer > 0;
    final t = GrassBagTokens.of(context);
    final parts = <String>[
      if (uncoveredBackgroundInteractions > 0) '其他对话 · $uncoveredBackgroundInteractions 项待处理',
      if (slice.failedJobs > 0) '${slice.failedJobs} 任务失败',
      if (!slice.hasInlineUnsentStrip && slice.unsentCount > 0) '${slice.unsentCount} 未发送',
    ];
    return GrassBagSmoothDisclosure(
      expanded: showInboxPill,
      fade: false,
      useMaterialize: true,
      materializeTier: tier,
      child: !showInboxPill
          ? const SizedBox.shrink()
          : Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 440),
          child: GrassBagSpringTap(
            key: const ValueKey('top-pending-inbox-pill'),
            onTap: onOpenInbox,
            pressedScale: 0.97,
            enablePointerGlow: false,
            haptic: true,
            child: GrassBagGlass(
              tier: tier,
              borderRadius: 999,
              elevated: true,
              interactiveGlow: false,
              padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 7),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(CupertinoIcons.tray_fill, size: 14, color: t.warn),
                  const SizedBox(width: 7),
                  Flexible(
                    child: Text(
                      parts.join(' / '),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                        fontFeatures: const [FontFeature.tabularFigures()],
                        color: t.text,
                      ),
                    ),
                  ),
                  const SizedBox(width: 4),
                  Icon(CupertinoIcons.chevron_right, size: 12, color: t.text3),
                ],
              ),
            ),
          ),
        ),
      ),
      ),
    );
  }
}

/// Refined Apple iOS 27 Liquid Glass skeleton while cold-loading a conversation's
/// turn history.
///
/// Adapts across all three glass tiers (`liquid` / `frosted` / `solid` +
/// `highContrast`): pure calm opaque surfaces with zero shimmer/shadow in
/// `solid` & `highContrast`, and crystal-clear neutral white glass swept by a
/// strictly horizontal luminous wave (zero `t.primary` dirty tint, zero
/// `BoxShadow`, zero diagonal tilt, zero harsh static border) in `liquid` &
/// `frosted`. Automatically pauses its ticker when `reduceMotion`, off-route,
/// `solid`, `highContrast`, or disabled [TickerMode] is active.
class _ChatLoadingSkeleton extends StatefulWidget {
  const _ChatLoadingSkeleton({
    super.key,
    required this.topPad,
    required this.bottomPad,
  });

  final double topPad;
  final double bottomPad;

  @override
  State<_ChatLoadingSkeleton> createState() => _ChatLoadingSkeletonState();
}

class _ChatLoadingSkeletonState extends State<_ChatLoadingSkeleton>
    with SingleTickerProviderStateMixin {
  late final AnimationController _ctrl = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 1650),
  );
  bool _running = false;

  void _syncAnim() {
    final ambientTier = resolveAmbientGlassTier(context);
    final highContrast = MediaQuery.maybeHighContrastOf(context) ?? false;
    final isSolid = highContrast || ambientTier == GrassBagGlassTier.solid;
    final shouldRun = !isSolid &&
        TickerMode.valuesOf(context).enabled &&
        (ModalRoute.of(context)?.isCurrent ?? true) &&
        !GrassBagMotion.reduceMotion(context) &&
        !MediaQuery.disableAnimationsOf(context);
    if (shouldRun && !_running) {
      _running = true;
      _ctrl.repeat();
    } else if (!shouldRun && _running) {
      _running = false;
      _ctrl.stop();
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _syncAnim();
  }

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  LinearGradient? _liquidGlassSweepGradient({
    required Color base,
    required Color edgeSheen,
    required Color peak,
    required double progress,
    required double phase,
    required bool animated,
  }) {
    if (!animated) return null;
    final local = (progress - phase) % 1.0;
    const sweepWindow = 0.72;
    if (local > sweepWindow) return null;
    final eased = Curves.easeInOutCubic.transform((local / sweepWindow).clamp(0.0, 1.0));
    final cx = -1.65 + eased * 3.30;
    const halfSpan = 0.82;
    // Strictly horizontal luminous sweep (y = 0.0) — zero diagonal tilt!
    return LinearGradient(
      begin: Alignment(cx - halfSpan, 0.0),
      end: Alignment(cx + halfSpan, 0.0),
      colors: [
        base,
        edgeSheen,
        peak,
        edgeSheen,
        base,
      ],
      stops: const [0.0, 0.30, 0.50, 0.70, 1.0],
    );
  }

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final isDark = t.isDark;
    final ambientTier = resolveAmbientGlassTier(context);
    final highContrast = MediaQuery.maybeHighContrastOf(context) ?? false;
    final isSolid = highContrast || ambientTier == GrassBagGlassTier.solid;
    final isFrosted = !isSolid && ambientTier == GrassBagGlassTier.frosted;
    final useFresnelRim = !isSolid;

    // Pure neutral clear white glass in liquid/frosted (zero t.primary dirty tint,
    // zero BoxShadow); calm opaque tonal fills in solid & highContrast tiers.
    final Color aiBase = isSolid
        ? Color.lerp(t.cardSolid, t.text, isDark ? 0.045 : 0.032)!
        : (isDark
            ? Colors.white.withValues(alpha: isFrosted ? 0.095 : 0.062)
            : Colors.white.withValues(alpha: isFrosted ? 0.72 : 0.52));
    final Color aiEdge = isDark
        ? Colors.white.withValues(alpha: isFrosted ? 0.160 : 0.115)
        : Colors.white.withValues(alpha: isFrosted ? 0.82 : 0.68);
    final Color aiPeak = isDark
        ? Colors.white.withValues(alpha: isFrosted ? 0.235 : 0.190)
        : Colors.white.withValues(alpha: isFrosted ? 0.94 : 0.84);

    final Color userBase = isSolid
        ? Color.lerp(t.cardSolid, t.text, isDark ? 0.090 : 0.060)!
        : (isDark
            ? Colors.white.withValues(alpha: isFrosted ? 0.135 : 0.090)
            : Colors.white.withValues(alpha: isFrosted ? 0.82 : 0.62));
    final Color userEdge = isDark
        ? Colors.white.withValues(alpha: isFrosted ? 0.205 : 0.150)
        : Colors.white.withValues(alpha: isFrosted ? 0.90 : 0.76);
    final Color userPeak = isDark
        ? Colors.white.withValues(alpha: isFrosted ? 0.285 : 0.230)
        : Colors.white.withValues(alpha: isFrosted ? 0.98 : 0.90);

    // Whisper-light 0.5px neutral contour in liquid/frosted (replaces harsh static
    // white wireframe); crisp semantic boundary in solid (0.65px) and highContrast (1.0px).
    final BorderSide skeletonSide = highContrast
        ? BorderSide(color: t.sepStrong, width: 1.0)
        : (isSolid
            ? BorderSide(color: t.sep, width: 0.65)
            : BorderSide(
                color: isDark
                    ? Colors.white.withValues(alpha: 0.055)
                    : const Color(0x0C0E1E32),
                width: 0.5,
              ));

    const userTailRadius = BorderRadius.only(
      topLeft: Radius.circular(20),
      topRight: Radius.circular(20),
      bottomLeft: Radius.circular(20),
      bottomRight: Radius.circular(7),
    );

    final staticFooter = ExcludeSemantics(
      child: Row(
        mainAxisAlignment: MainAxisAlignment.center,
        mainAxisSize: MainAxisSize.min,
        children: [
          GrassBagActivityIndicator(
            radius: 7.0,
            color: t.text2.withValues(alpha: isDark ? 0.80 : 0.70),
            animating: !isSolid,
          ),
          const SizedBox(width: 8),
          Text(
            '正在加载对话历史…',
            style: TextStyle(
              fontSize: 12.5,
              fontWeight: FontWeight.w500,
              color: t.text3.withValues(alpha: isDark ? 0.82 : 0.88),
            ),
          ),
        ],
      ),
    );

    return Semantics(
      label: '正在加载对话历史',
      liveRegion: true,
      child: Padding(
        padding: EdgeInsets.fromLTRB(22, widget.topPad + 16, 22, widget.bottomPad + 16),
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 660),
            child: RepaintBoundary(
              child: AnimatedBuilder(
                animation: _ctrl,
                child: staticFooter,
                builder: (_, footer) {
                  final p = _ctrl.value;
                  final isSweeping = _running && !isSolid;

                  Widget wrapFresnel({
                    required Widget child,
                    double borderRadius = 0,
                    BorderRadius? customBorderRadius,
                    bool isPill = false,
                  }) {
                    if (!useFresnelRim) return child;
                    return CustomPaint(
                      foregroundPainter: GrassBagFresnelRimPainter(
                        isDark: isDark,
                        borderRadius: borderRadius,
                        customBorderRadius: customBorderRadius,
                        isPill: isPill,
                        frosted: isFrosted,
                        paintTopSheen: false,
                        strokeWidth: 0.5,
                      ),
                      child: child,
                    );
                  }

                  Widget aiBar(double widthFactor, double height, double phase) {
                    final grad = _liquidGlassSweepGradient(
                      base: aiBase,
                      edgeSheen: aiEdge,
                      peak: aiPeak,
                      progress: p,
                      phase: phase,
                      animated: isSweeping,
                    );
                    return FractionallySizedBox(
                      widthFactor: widthFactor,
                      child: wrapFresnel(
                        isPill: true,
                        child: Container(
                          height: height,
                          decoration: ShapeDecoration(
                            color: grad == null ? aiBase : null,
                            gradient: grad,
                            shape: StadiumBorder(side: skeletonSide),
                          ),
                        ),
                      ),
                    );
                  }

                  Widget userBubble(double width, double height, double phase) {
                    final grad = _liquidGlassSweepGradient(
                      base: userBase,
                      edgeSheen: userEdge,
                      peak: userPeak,
                      progress: p,
                      phase: phase,
                      animated: isSweeping,
                    );
                    return Align(
                      alignment: Alignment.centerRight,
                      child: wrapFresnel(
                        customBorderRadius: userTailRadius,
                        child: Container(
                          width: width,
                          height: height,
                          decoration: ShapeDecoration(
                            color: grad == null ? userBase : null,
                            gradient: grad,
                            shape: RoundedSuperellipseBorder(
                              borderRadius: userTailRadius,
                              side: skeletonSide,
                            ),
                          ),
                        ),
                      ),
                    );
                  }

                  Widget aiHeader(double labelWidth, double phase) {
                    final iconGrad = _liquidGlassSweepGradient(
                      base: userBase,
                      edgeSheen: userEdge,
                      peak: userPeak,
                      progress: p,
                      phase: phase,
                      animated: isSweeping,
                    );
                    final labelGrad = _liquidGlassSweepGradient(
                      base: aiBase,
                      edgeSheen: aiEdge,
                      peak: aiPeak,
                      progress: p,
                      phase: phase + 0.02,
                      animated: isSweeping,
                    );
                    return Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        wrapFresnel(
                          borderRadius: 6.5,
                          child: Container(
                            width: 19,
                            height: 19,
                            alignment: Alignment.center,
                            decoration: ShapeDecoration(
                              color: iconGrad == null ? userBase : null,
                              gradient: iconGrad,
                              shape: RoundedSuperellipseBorder(
                                borderRadius: BorderRadius.circular(6.5),
                                side: skeletonSide,
                              ),
                            ),
                            child: Icon(
                              CupertinoIcons.sparkles,
                              size: 10,
                              color: highContrast
                                  ? t.text2
                                  : t.text2.withValues(alpha: isDark ? 0.72 : 0.64),
                            ),
                          ),
                        ),
                        const SizedBox(width: 8),
                        wrapFresnel(
                          isPill: true,
                          child: Container(
                            width: labelWidth,
                            height: 10.5,
                            decoration: ShapeDecoration(
                              color: labelGrad == null ? aiBase : null,
                              gradient: labelGrad,
                              shape: StadiumBorder(side: skeletonSide),
                            ),
                          ),
                        ),
                      ],
                    );
                  }

                  return Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      ExcludeSemantics(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            userBubble(204, 40, 0.00),
                            const SizedBox(height: 18),
                            Align(alignment: Alignment.centerLeft, child: aiHeader(96, 0.06)),
                            const SizedBox(height: 10),
                            Align(alignment: Alignment.centerLeft, child: aiBar(0.78, 12.5, 0.10)),
                            const SizedBox(height: 10),
                            Align(alignment: Alignment.centerLeft, child: aiBar(0.90, 12.5, 0.14)),
                            const SizedBox(height: 10),
                            Align(alignment: Alignment.centerLeft, child: aiBar(0.54, 12.5, 0.18)),
                            const SizedBox(height: 26),
                            userBubble(148, 36, 0.22),
                            const SizedBox(height: 18),
                            Align(alignment: Alignment.centerLeft, child: aiHeader(78, 0.26)),
                            const SizedBox(height: 10),
                            Align(alignment: Alignment.centerLeft, child: aiBar(0.84, 12.5, 0.30)),
                            const SizedBox(height: 10),
                            Align(alignment: Alignment.centerLeft, child: aiBar(0.60, 12.5, 0.34)),
                          ],
                        ),
                      ),
                      const SizedBox(height: 28),
                      Center(child: footer!),
                    ],
                  );
                },
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _WorkbenchButtonStatusBadge extends ConsumerWidget {
  const _WorkbenchButtonStatusBadge();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final status = ref.watch(
      appProvider.select(
        (s) => (
          hasSubagent: s.subagents.any((a) => a.status.toLowerCase() == 'running'),
          hasDiffs: s.workspaceDiffs.isNotEmpty,
        ),
      ),
    );
    if (!status.hasSubagent && !status.hasDiffs) return const SizedBox.shrink();
    final t = GrassBagTokens.of(context);
    final cutoutBorder = t.isDark
        ? Color.lerp(t.cardSolid, t.bgTop, 0.45)!.withValues(alpha: 0.92)
        : Colors.white.withValues(alpha: 0.92);
    return Container(
      width: 9.5,
      height: 9.5,
      decoration: BoxDecoration(
        color: status.hasSubagent ? t.primary : t.ok,
        shape: BoxShape.circle,
        border: Border.all(
          color: cutoutBorder,
          width: 1.5,
        ),
      ),
    );
  }
}

/// Subtle right-edge Turn Scrubber rail for conversations with >= 6 turns.
/// Isolated inside its own [ConsumerStatefulWidget] watching ONLY `turns.length`
/// so streaming tokens NEVER rebuild the scrubber!
class _ChatTurnScrubberRail extends ConsumerStatefulWidget {
  const _ChatTurnScrubberRail({
    required this.onJumpToTurn,
    this.visibleTurnIndexListenable,
    this.onOpenTurnOutline,
  });

  final ValueChanged<String> onJumpToTurn;
  final ValueListenable<int>? visibleTurnIndexListenable;
  final VoidCallback? onOpenTurnOutline;

  @override
  ConsumerState<_ChatTurnScrubberRail> createState() => _ChatTurnScrubberRailState();
}

class _ChatTurnScrubberRailState extends ConsumerState<_ChatTurnScrubberRail> {
  int? _scrubIndex;
  String _scrubPreview = '';
  bool _pressingRail = false;
  Timer? _pressSwellTimer;
  Offset _downPos = Offset.zero;

  @override
  void dispose() {
    _pressSwellTimer?.cancel();
    super.dispose();
  }

  void _handleScrubOffset(double dy, double height, int count) {
    if (count < 6 || height <= 16) return;
    final frac = (dy / height).clamp(0.0, 1.0);
    final idx = (frac * (count - 1)).round().clamp(0, count - 1);
    if (_scrubIndex == idx) return;
    final turns = ref.read(appProvider).turns;
    if (idx >= turns.length) return;
    final target = turns[idx];
    final prompt = (target.userMessage?.text ?? '').trim().replaceAll('\n', ' ');
    GrassBagHaptics.selection();
    setState(() {
      _scrubIndex = idx;
      _scrubPreview = prompt.isNotEmpty
          ? (prompt.length > 26 ? '${prompt.substring(0, 26)}…' : prompt)
          : '第 ${idx + 1} 轮';
    });
    widget.onJumpToTurn(target.turnId);
  }

  void _endScrub() {
    _pressSwellTimer?.cancel();
    if ((_scrubIndex != null || _pressingRail) && mounted) {
      setState(() {
        _scrubIndex = null;
        _pressingRail = false;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final slice = ref.watch(
      appProvider.select(
        (s) => (
          count: s.isEmptyChat ? 0 : s.turns.length,
          tier: s.glassTier,
        ),
      ),
    );
    if (slice.count < 6) return const SizedBox.shrink();
    final t = GrassBagTokens.of(context);
    final tickCount = math.min(slice.count, 18);
    final ime = _ImeMotionScope.of(context);

    Widget buildRailBody() {
      return RepaintBoundary(
        child: LayoutBuilder(
          builder: (ctx, box) {
            final h = box.maxHeight.isFinite ? box.maxHeight : 220.0;
            if (h < 100) return const SizedBox.shrink();
            Widget buildTicks(int visibleIdx) {
              final effectiveTurnIdx = _scrubIndex ??
                  (visibleIdx >= 0 ? visibleIdx.clamp(0, slice.count - 1) : slice.count - 1);
              final activeTick =
                  ((effectiveTurnIdx / math.max(1, slice.count - 1)) * (tickCount - 1)).round();
              final expandedVisual = _scrubIndex != null || _pressingRail;
              return SizedBox(
                width: 34,
                height: h,
                child: Align(
                  alignment: Alignment.centerRight,
                  child: Padding(
                    padding: const EdgeInsets.only(right: 5),
                    child: Column(
                      mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                      crossAxisAlignment: CrossAxisAlignment.end,
                      children: [
                        for (var i = 0; i < tickCount; i++)
                          AnimatedContainer(
                            duration: const Duration(milliseconds: 90),
                            width: i == activeTick
                                ? (expandedVisual ? 13.0 : 8.5)
                                : (expandedVisual ? 7.0 : 4.0),
                            height: i == activeTick ? 3.5 : 2.5,
                            decoration: BoxDecoration(
                              color: i == activeTick
                                  ? (expandedVisual
                                      ? t.primary
                                      : t.primary.withValues(alpha: 0.74))
                                  : t.text3.withValues(alpha: expandedVisual ? 0.48 : 0.24),
                              borderRadius: BorderRadius.circular(99),
                            ),
                          ),
                      ],
                    ),
                  ),
                ),
              );
            }

            return Row(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.center,
              children: [
                if (_scrubIndex != null)
                  Padding(
                    padding: const EdgeInsets.only(right: 6),
                    child: ConstrainedBox(
                      constraints: BoxConstraints(
                        maxWidth: (MediaQuery.sizeOf(context).width - 64).clamp(140.0, 320.0),
                      ),
                      child: GrassBagGlass(
                        tier: slice.tier,
                        borderRadius: 999,
                        height: 30,
                        elevated: true,
                        interactiveGlow: false,
                        padding: const EdgeInsets.symmetric(horizontal: 11),
                        alignment: Alignment.center,
                        child: Text(
                          '${_scrubIndex! + 1}/${slice.count} · $_scrubPreview',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 11.5,
                            fontWeight: FontWeight.w600,
                            color: t.text,
                          ),
                        ),
                      ),
                    ),
                  ),
                // Responsive 220ms hold-to-scrub with 34dp ergonomic touch zone + double-tap outline:
                // ordinary taps & immediate right-edge vertical scrolls pass straight through to chat!
                Listener(
                  behavior: HitTestBehavior.translucent,
                  onPointerDown: (e) {
                    _downPos = e.position;
                    _pressSwellTimer?.cancel();
                    _pressSwellTimer = Timer(const Duration(milliseconds: 95), () {
                      if (mounted && !_pressingRail) {
                        setState(() => _pressingRail = true);
                      }
                    });
                  },
                  onPointerMove: (e) {
                    if (_scrubIndex == null && (e.position - _downPos).distance > 12.0) {
                      _pressSwellTimer?.cancel();
                      if (_pressingRail && mounted) {
                        setState(() => _pressingRail = false);
                      }
                    }
                  },
                  onPointerUp: (_) {
                    _pressSwellTimer?.cancel();
                    if (_scrubIndex == null && _pressingRail && mounted) {
                      setState(() => _pressingRail = false);
                    }
                  },
                  onPointerCancel: (_) {
                    _pressSwellTimer?.cancel();
                    if (_scrubIndex == null && _pressingRail && mounted) {
                      setState(() => _pressingRail = false);
                    }
                  },
                  child: RawGestureDetector(
                    behavior: HitTestBehavior.translucent,
                    gestures: <Type, GestureRecognizerFactory>{
                      LongPressGestureRecognizer:
                          GestureRecognizerFactoryWithHandlers<LongPressGestureRecognizer>(
                        () => LongPressGestureRecognizer(
                          duration: const Duration(milliseconds: 220),
                          debugOwner: this,
                        ),
                        (instance) {
                          instance
                            ..onLongPressStart = (d) {
                              GrassBagHaptics.boundary();
                              _handleScrubOffset(d.localPosition.dy, h, slice.count);
                            }
                            ..onLongPressMoveUpdate = (d) {
                              _handleScrubOffset(d.localPosition.dy, h, slice.count);
                            }
                            ..onLongPressEnd = (_) {
                              _endScrub();
                            }
                            ..onLongPressCancel = _endScrub;
                        },
                      ),
                    },
                    child: GestureDetector(
                      behavior: HitTestBehavior.translucent,
                      onDoubleTap: widget.onOpenTurnOutline,
                      child: widget.visibleTurnIndexListenable != null
                          ? ValueListenableBuilder<int>(
                              valueListenable: widget.visibleTurnIndexListenable!,
                              builder: (_, visibleIdx, __) => buildTicks(visibleIdx),
                            )
                          : buildTicks(-1),
                    ),
                  ),
                ),
              ],
            );
          },
        ),
      );
    }

    Widget wrapImeFade(double kbBottom, Widget railChild) {
      final railOpacity = (1.0 - (kbBottom / 110.0)).clamp(0.0, 1.0);
      if (railOpacity <= 0.01) {
        return const SizedBox.shrink();
      }
      return IgnorePointer(
        ignoring: kbBottom > 48.0,
        child: GrassBagControlledOpacity(
          opacity: railOpacity,
          child: railChild,
        ),
      );
    }

    final railBody = buildRailBody();
    if (ime != null) {
      // Track `_ImeMotionScope` via ValueListenableBuilder(child: railBody) so 120Hz keyboard
      // animations fade the rail without ever rebuilding the 18 scrubber ticks!
      return ValueListenableBuilder<double>(
        valueListenable: ime.insetNotifier,
        child: railBody,
        builder: (_, kbBottom, cachedChild) => wrapImeFade(kbBottom, cachedChild!),
      );
    }
    return wrapImeFade(MediaQuery.viewInsetsOf(context).bottom, railBody);
  }
}

class _SplitScreenDragDropOverlay extends ConsumerWidget {
  const _SplitScreenDragDropOverlay();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final slice = ref.watch(
      appProvider.select(
        (s) => (
          active: s.isDragOverActive,
          tier: s.glassTier,
        ),
      ),
    );
    if (!slice.active) return const SizedBox.shrink();
    final t = GrassBagTokens.of(context);
    return Positioned.fill(
      child: IgnorePointer(
        child: ColoredBox(
          color: t.primary.withValues(alpha: t.isDark ? 0.12 : 0.08),
          child: Padding(
            padding: const EdgeInsets.all(20),
            child: DecoratedBox(
              decoration: ShapeDecoration(
                shape: RoundedSuperellipseBorder(
                  borderRadius: BorderRadius.circular(28),
                  side: BorderSide(
                    color: t.primary.withValues(alpha: 0.65),
                    width: 2.0,
                  ),
                ),
              ),
              child: Center(
                child: GrassBagGlass(
                  tier: slice.tier,
                  borderRadius: 24,
                  elevated: true,
                  useSheetSettings: true,
                  padding: const EdgeInsets.symmetric(horizontal: 22, vertical: 16),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(
                        CupertinoIcons.arrow_down_doc_fill,
                        size: 22,
                        color: t.primary,
                      ),
                      const SizedBox(width: 10),
                      Text(
                        '松手添加文件或图片到当前对话',
                        style: TextStyle(
                          fontSize: 14.5,
                          fontWeight: FontWeight.w600,
                          color: t.text,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

typedef _PendingProjectReview = ({GbMiniAppPackage package, VoidCallback inspect, VoidCallback decline});

/// Only the current ordinary conversation's proposal or installed revision is visible.
/// This lives inside the measured status stack, outside the IME animation path.
class _ChatMiniAppProject extends ConsumerWidget {
  const _ChatMiniAppProject({required this.tier, required this.review});
  final ValueNotifier<_PendingProjectReview?> review;
  final GrassBagGlassTier tier;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final controller = ref.read(appProvider.notifier);
    ref.watch(appProvider.select((s) => (s.activeHostId, s.activeSessionId, s.isTemporaryChat)));
    return ListenableBuilder(
      listenable: Listenable.merge([review, controller.chatProjectChanges, GbMiniAppRegistry.instance]),
      builder: (context, _) {
        final request = review.value;
        final project = request?.package ?? controller.chatProject;
        if (project == null) {
          if (!controller.chatProjectNeedsReview) return const SizedBox.shrink();
          return TextButton.icon(
            key: const ValueKey('chat-project-clear-stale'),
            icon: const Icon(CupertinoIcons.xmark_circle),
            onPressed: controller.unlinkChatProject,
            label: const Text('所选版本已变化，解除关联'),
          );
        }
        final t = GrassBagTokens.of(context);
        return Align(
          alignment: Alignment.topCenter,
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 560),
            child: Padding(
              padding: const EdgeInsets.only(bottom: 6),
              child: GrassBagGlass(
                tier: tier,
                borderRadius: 22,
                child: Row(children: [
                  Expanded(
                    child: TextButton(
                      key: ValueKey(request == null ? 'chat-project-open' : 'chat-project-review'),
                      onPressed: request?.inspect ?? () {
                        if (controller.chatProject != project) return;
                        controller.openChatProject?.call(project);
                      },
                      style: TextButton.styleFrom(
                        minimumSize: const Size(0, 48),
                        padding: const EdgeInsets.only(left: 14, right: 2),
                        foregroundColor: t.primary,
                      ),
                      child: Row(children: [
                        const Icon(CupertinoIcons.square_stack_3d_up_fill, size: 18),
                        const SizedBox(width: 9),
                        Expanded(
                          child: Text(project.name,
                              maxLines: 1, overflow: TextOverflow.ellipsis,
                              style: TextStyle(color: t.text, fontWeight: FontWeight.w600)),
                        ),
                        const SizedBox(width: 6),
                        Flexible(child: Text(request == null ? '打开小程序' : '审阅更改', maxLines: 1, overflow: TextOverflow.ellipsis)),
                      ]),
                    ),
                  ),
                  IconButton(
                    tooltip: request == null ? '解除小程序关联' : '拒绝此次更改',
                    icon: Icon(CupertinoIcons.xmark, size: 14, color: t.text2),
                    onPressed: request?.decline ?? controller.unlinkChatProject,
                  ),
                ]),
              ),
            ),
          ),
        );
      },
    );
  }
}
