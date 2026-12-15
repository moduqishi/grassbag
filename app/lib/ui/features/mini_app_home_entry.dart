import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../services/native_bridge.dart';
import '../../state/app_state.dart';
import '../../theme/grassbag_glass.dart';
import '../../ui_adapter/ui_adapter.dart';

typedef _HomeWakeScope = ({String host, bool temporary, int generation});

/// Serializes launcher wakes without blocking the navigator for the lifetime
/// of a project. A rejected wake is consumed, never revived on a later resume.
final class MiniAppHomeEntry {
  MiniAppHomeEntry(
      {required this.splashCovered,
      required this.reviewing,
      required this.beforeOpen});
  final bool Function() splashCovered;
  final bool Function() reviewing;
  final VoidCallback beforeOpen;
  Route<void>? _homeRoute;
  String? _homeTicket;
  bool _readingHome = false;
  _HomeWakeScope? _queuedWakeScope;

  // Cold start may fill the saved conversation ID without changing the
  // interaction context. Capture the host and navigation generation, never
  // the conversation itself. User navigation and privacy changes retire it.
  static _HomeWakeScope _scopeOf(GrassBagAppState state) => (
        host: state.activeHostId,
        temporary: state.isTemporaryChat,
        generation: state.sessionRenderGen,
      );

  Future<void> consume(BuildContext context, WidgetRef ref) async {
    final native = GrassBagNativeBridge.instance;
    final lifecycle = WidgetsBinding.instance.lifecycleState;
    // Once onboarding is complete the shell prewarms behind the splash.
    // Resolve the private slot there, without waiting for a DSH connection.
    if (!context.mounted ||
        !native.isAndroidNative ||
        (splashCovered() && !ref.read(appProvider).onboardingCompleted) ||
        (lifecycle != null && lifecycle != AppLifecycleState.resumed)) {
      return;
    }
    final scope = _scopeOf(ref.read(appProvider));
    if (_readingHome) {
      // The native inbox has one latest-tap slot, with no identity on a wake.
      // Do not let a later resume attach an older queued tap to a new context.
      _queuedWakeScope ??= scope;
      return;
    }
    await _takeInScope(context, ref, scope);
  }

  Future<void> _takeInScope(
    BuildContext context,
    WidgetRef ref,
    _HomeWakeScope scope,
  ) async {
    _readingHome = true;
    void warn(String message) {
      if (context.mounted) {
        ref.read(appProvider.notifier).showToast(message, tone: ToastTone.warn);
      }
    }

    bool refuseStaleWake() {
      if (!context.mounted) return true;
      final current = _scopeOf(ref.read(appProvider));
      if (scope.temporary || current.temporary) {
        warn('请在普通会话中重新打开桌面快捷方式');
        return true;
      }
      final lifecycle = WidgetsBinding.instance.lifecycleState;
      if (current != scope ||
          (lifecycle != null && lifecycle != AppLifecycleState.resumed)) {
        warn('界面已切换，请从桌面重新打开小程序');
        return true;
      }
      return false;
    }

    try {
      final ticket = await GrassBagNativeBridge.instance.takeMiniAppHome();
      if (ticket == null || refuseStaleWake()) return;
      final registry = GbMiniAppRegistry.instance;
      await registry.ensureLoaded();
      final pkg = await MiniAppHome.resolve(registry.customApps, ticket);
      final permissions = GbMiniAppPermissionManager.instance;
      if (pkg != null) await permissions.ensureLoaded();
      if (!context.mounted || refuseStaleWake()) return;
      if (pkg == null || !identical(registry.findById(pkg.id), pkg)) {
        warn('桌面入口已失效，请在工坊重新添加');
        return;
      }
      if (!permissions.isEffectiveGranted(
          pkg.id, GbMiniAppPermission.storage)) {
        warn('此小程序的本机存储权限已关闭，请在工坊检查');
        return;
      }
      final nav = Navigator.of(context);
      final window = MiniAppHomeObserver.forWindow(nav);
      if (_homeRoute?.isActive == true && ticket == _homeTicket) return;
      if (reviewing() ||
          _homeRoute?.isActive == true ||
          window == null ||
          window.busy ||
          window.top is! PageRoute) {
        warn('请先关闭当前小程序或弹窗，再从桌面打开');
        return;
      }
      beforeOpen();
      final route = GrassBagPageRoute<void>(
        settings: const RouteSettings(name: '/miniapp/home'),
        builder: (_) => _InstalledMiniAppHome(pkg: pkg, hostId: scope.host),
      );
      _homeRoute = route;
      _homeTicket = ticket;
      unawaited(nav.push(route).whenComplete(() {
        if (identical(route, _homeRoute)) {
          _homeRoute = null;
          _homeTicket = null;
        }
      }));
    } catch (_) {
      warn('暂时无法打开，请稍后从桌面重试');
    } finally {
      _readingHome = false;
      final queuedScope = _queuedWakeScope;
      _queuedWakeScope = null;
      if (queuedScope != null && context.mounted) {
        unawaited(_takeInScope(context, ref, queuedScope));
      }
    }
  }
}

/// Remains bound to the exact installed revision and foreground host. Removing
/// this route must never also dismiss another dialog or navigate to a chat.
class _InstalledMiniAppHome extends ConsumerWidget {
  const _InstalledMiniAppHome({required this.pkg, required this.hostId});
  final GbMiniAppPackage pkg;
  final String hostId;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final scope = ref
        .watch(appProvider.select((s) => (s.activeHostId, s.isTemporaryChat)));
    final registry = GbMiniAppRegistry.instance;
    return ListenableBuilder(
      listenable: registry,
      builder: (context, _) {
        if (scope.$1 != hostId ||
            scope.$2 ||
            !identical(registry.findById(pkg.id), pkg)) {
          final route = ModalRoute.of(context);
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (route != null && route.isActive) {
              route.navigator?.removeRoute(route);
            }
          });
          return const SizedBox.shrink();
        }
        return GbMiniAppHostRunner(
          key: const ValueKey('miniapp-home-runner'),
          package: pkg,
          homeShortcut: true,
        );
      },
    );
  }
}
