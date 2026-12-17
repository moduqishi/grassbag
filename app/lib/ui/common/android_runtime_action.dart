import 'package:flutter/cupertino.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../services/native_bridge.dart';
import '../../state/app_state.dart';
import '../../theme/grassbag_glass.dart';
import '../../theme/grassbag_theme.dart';
import 'grassbag_sheets.dart';

/// The phone's runtime comes before transport and history status. A disconnected
/// socket alone can't tell us whether there's an engine to connect to.
enum AndroidRuntimeStep {
  checking,
  deploying,
  pausable('暂停'),
  upgrading('取消更新'),
  switchingCore,
  download('下载部署'),
  resume('继续下载'),
  verifyCache('校验部署'),
  unpack('一键部署'),
  starting,
  start('启动'),
  retry('重试启动'),
  connecting,
  reconnect('重试连接');

  const AndroidRuntimeStep([this.action]);
  final String? action;
  bool get updatingCore => this == upgrading || this == switchingCore;
  bool get deployingNow => this == deploying || this == pausable || updatingCore;
  bool get transient => this == checking || this == starting || this == connecting;
  bool get failure => this == retry || this == reconnect;

  /// Null means a different host/platform, or already connected. No new
  /// listeners on logs or message contents are needed for this selector.
  static AndroidRuntimeStep? read(GrassBagAppState s) {
    if (!GrassBagNativeBridge.instance.supportsMobileContainer || !s.activeHost.isLocal) {
      return null;
    }
    final rt = s.nativeRuntimeStatus;
    if (s.runtimeDshUpdating) return s.runtimeProgressCanCancel ? upgrading : switchingCore;
    if (rt.bootstrapActive || (s.runtimeProgressPct > 0 && s.runtimeProgressPct < 100)) {
      return s.runtimeProgressCanCancel ? pausable : deploying;
    }
    if (s.isDshConnected) return null;
    if (!s.nativeStatusHydrated) return checking;
    if (!rt.initialized) {
      if (rt.hasBundledRuntimePayloads) return unpack;
      if (rt.cachedRuntimePendingVerification) return verifyCache;
      return rt.hasPartialDownload ? resume : download;
    }
    final phase = s.connectionPhase;
    final pending = phase == ConnectionPhase.connecting ||
        phase == ConnectionPhase.reconnecting ||
        phase == ConnectionPhase.bootstrapping;
    if (rt.engineState == 'starting') return starting;
    if (!rt.engineRunning) {
      // A manual restart sets loadingSessions before Android's first 'starting'
      // event. Don't offer a second restart based on its previous error.
      if (pending && (s.loadingSessions || rt.engineState != 'error')) {
        return starting;
      }
      return rt.engineState == 'error' || phase == ConnectionPhase.error ? retry : start;
    }
    if (phase == ConnectionPhase.connected) return null;
    return pending ? connecting : reconnect;
  }
}

/// The phone drawer owns local recovery while it covers the chat. Suppress
/// only the covered banner (including its ticker), not the chat, focus or
/// layout. The inherited bit changes once per open/close, never per slide frame.
class AndroidRuntimeDrawerScope extends InheritedWidget {
  const AndroidRuntimeDrawerScope({super.key, required this.open, required super.child});
  final bool open;

  @override
  bool updateShouldNotify(AndroidRuntimeDrawerScope oldWidget) => oldWidget.open != open;

  static Widget backdrop({required Widget child}) => Builder(builder: (context) {
        final open =
            context.dependOnInheritedWidgetOfExactType<AndroidRuntimeDrawerScope>()?.open ?? false;
        return TickerMode(
          enabled: !open,
          child: Visibility(
            visible: !open,
            maintainSize: true,
            maintainState: true,
            maintainAnimation: true,
            child: child,
          ),
        );
      });
}

/// Shared by the chat and the open drawer. No deployment from a status read,
/// a stale drawer, or an approval belonging to an earlier conversation.
class AndroidRuntimeAction extends ConsumerStatefulWidget {
  const AndroidRuntimeAction({super.key, required this.step, required this.tier});
  final AndroidRuntimeStep step;
  final GrassBagGlassTier tier;

  static double height(BuildContext context) =>
      (MediaQuery.textScalerOf(context).scale(13.5) * 1.5 + 8)
          .clamp(48.0, double.infinity)
          .toDouble();

  @override
  ConsumerState<AndroidRuntimeAction> createState() => _AndroidRuntimeActionState();
}

class _AndroidRuntimeActionState extends ConsumerState<AndroidRuntimeAction> {
  bool _checking = false;

  Future<void> _activate() async {
    if (!mounted || !TickerMode.valuesOf(context).enabled) return;
    final step = widget.step;
    final now = ref.read(appProvider);
    if (AndroidRuntimeStep.read(now) != step) return;
    final ctrl = ref.read(appProvider.notifier);
    switch (step) {
      case AndroidRuntimeStep.pausable:
      case AndroidRuntimeStep.upgrading:
        return ctrl.cancelLocalRuntimeBootstrap();
      case AndroidRuntimeStep.start:
      case AndroidRuntimeStep.retry:
        return ctrl.restartLocalEngine();
      case AndroidRuntimeStep.reconnect:
        return ctrl.probeAndRefreshHost(now.activeHostId);
      case AndroidRuntimeStep.download:
      case AndroidRuntimeStep.resume:
      case AndroidRuntimeStep.verifyCache:
      case AndroidRuntimeStep.unpack:
        // Pause must stay available while the deployment future is pending.
        if (_checking) return;
        return _requestSetup(step);
      default:
        return;
    }
  }

  Future<void> _requestSetup(AndroidRuntimeStep step) async {
    // Retain only identity, never a chat snapshot, across the consent dialog.
    (String, String?, int, bool) origin() {
      final s = ref.read(appProvider);
      return (s.activeHostId, s.activeSessionId, s.sessionRenderGen, s.isTemporaryChat);
    }

    final initial = origin();
    var refreshNeeded = false;
    bool stillCurrent(NativeRuntimeStatus fresh) {
      if (!mounted ||
          origin() != initial ||
          !TickerMode.valuesOf(context).enabled ||
          AndroidRuntimeStep.read(ref.read(appProvider)) != step) {
        return false;
      }
      // In particular, a button for a bundled payload must not start a download.
      refreshNeeded = fresh.initialized ||
          fresh.bootstrapActive ||
          fresh.hasBundledRuntimePayloads != (step == AndroidRuntimeStep.unpack) ||
          fresh.cachedRuntimePendingVerification != (step == AndroidRuntimeStep.verifyCache);
      return !refreshNeeded;
    }

    _checking = true;
    try {
      await triggerLocalRuntimeBootstrapWithGuard(context, ref, stillApplicable: stillCurrent);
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
    final label = widget.step.action;
    if (label == null) {
      return GrassBagActivityIndicator(radius: 9, color: GrassBagTokens.of(context).primary);
    }
    final height = AndroidRuntimeAction.height(context);
    return Semantics(
      button: true,
      enabled: true,
      label: label,
      onTap: _activate,
      excludeSemantics: true,
      child: widget.step == AndroidRuntimeStep.pausable || widget.step == AndroidRuntimeStep.upgrading
          ? GrassBagSecondaryGlassButton(
              label: label,
              height: height,
              padding: const EdgeInsets.symmetric(horizontal: 14),
              tier: widget.tier,
              insideGlass: true,
              onTap: _activate,
            )
          : GrassBagPrimaryGlassButton(
              label: label,
              height: height,
              padding: const EdgeInsets.symmetric(horizontal: 12),
              tier: widget.tier,
              insideGlass: true,
              onTap: _activate,
            ),
    );
  }
}
