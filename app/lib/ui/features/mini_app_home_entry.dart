import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../services/native_bridge.dart';
import '../../state/app_state.dart';
import '../../theme/grassbag_glass.dart';
import '../../ui_adapter/ui_adapter.dart';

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
  bool _readHomeAgain = false;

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
    if (_readingHome) {
      _readHomeAgain = true;
      return;
    }
    _readingHome = true;
    try {
      // Do not retain chat contents or history in the route builder.
      final host = ref.read(appProvider).activeHostId;
      final wasTemporary = ref.read(appProvider).isTemporaryChat;
      final ticket = await native.takeMiniAppHome();
      if (ticket == null || !context.mounted) return;
      bool scoped() {
        if (!context.mounted || wasTemporary) return false;
        final now = ref.read(appProvider);
        final lifecycle = WidgetsBinding.instance.lifecycleState;
        return !now.isTemporaryChat &&
            host == now.activeHostId &&
            (lifecycle == null || lifecycle == AppLifecycleState.resumed);
      }

      void warn(String message) {
        if (context.mounted) {
          ref
              .read(appProvider.notifier)
              .showToast(message, tone: ToastTone.warn);
        }
      }

      if (!scoped()) {
        warn('请在普通会话中重新打开桌面快捷方式');
        return;
      }
      final registry = GbMiniAppRegistry.instance;
      await registry.ensureLoaded();
      final pkg = await MiniAppHome.resolve(registry.customApps, ticket);
      final permissions = GbMiniAppPermissionManager.instance;
      if (pkg != null) await permissions.ensureLoaded();
      if (!context.mounted || !scoped()) return;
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
        builder: (_) => _InstalledMiniAppHome(pkg: pkg, hostId: host),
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
      if (context.mounted) {
        ref
            .read(appProvider.notifier)
            .showToast('暂时无法打开，请稍后从桌面重试', tone: ToastTone.warn);
      }
    } finally {
      _readingHome = false;
      if (_readHomeAgain && context.mounted) {
        _readHomeAgain = false;
        unawaited(consume(context, ref));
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
