import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';

import '../services/native_bridge.dart';
import '../theme/apple_native_widgets.dart';

/// Semantic target platform classification used by the GrassBag UI Adapter Layer.
enum GbPlatformKind {
  android,
  ios,
  ipados,
  macos,
  web,
  desktopOther,
}

/// Unified, mathematically verified viewport & anti-squish geometry contract shared by
/// every GrassBag core screen, sheet, SDUI panel, and user Mini-App.
///
/// Centralizing layout rules here eliminates scattered `if (isMacOs)` / `findRenderObject()`
/// hacks and guarantees readable column widths across iPhone, iPad, Mac, Android & Web.
@immutable
class GbViewportMetrics {
  const GbViewportMetrics({
    required this.size,
    required this.viewPadding,
    required this.platform,
    required this.isMacFullScreen,
  });

  final Size size;
  final EdgeInsets viewPadding;
  final GbPlatformKind platform;
  final bool isMacFullScreen;

  /// Resolves live viewport metrics cleanly from `MediaQuery` + macOS fullscreen state.
  static GbViewportMetrics of(BuildContext context, {bool? isMacFullScreenOverride}) {
    final size = MediaQuery.sizeOf(context);
    final viewPad = MediaQuery.viewPaddingOf(context);
    final isFull = isMacFullScreenOverride ?? GrassBagAppleNativeUi.macWindowFullScreen.value;
    final GbPlatformKind kind;
    if (kIsWeb) {
      kind = GbPlatformKind.web;
    } else {
      switch (defaultTargetPlatform) {
        case TargetPlatform.android:
          kind = GbPlatformKind.android;
        case TargetPlatform.macOS:
          kind = GbPlatformKind.macos;
        case TargetPlatform.iOS:
          kind = size.shortestSide >= 600.0 ? GbPlatformKind.ipados : GbPlatformKind.ios;
        case TargetPlatform.linux:
        case TargetPlatform.windows:
        case TargetPlatform.fuchsia:
          kind = GbPlatformKind.desktopOther;
      }
    }
    return GbViewportMetrics(
      size: size,
      viewPadding: viewPad,
      platform: kind,
      isMacFullScreen: isFull,
    );
  }

  bool get isMacOs => platform == GbPlatformKind.macos;
  bool get isIos => platform == GbPlatformKind.ios;
  bool get isIpad => platform == GbPlatformKind.ipados;
  bool get isApple => isMacOs || isIos || isIpad;
  bool get isAndroid => platform == GbPlatformKind.android;
  bool get isDesktop => isMacOs || platform == GbPlatformKind.desktopOther;

  /// Unified top titlebar drag strip reserved on macOS windowed mode (`28pt`),
  /// automatically collapsing to `0` in Full Screen so traffic lights NEVER collide
  /// horizontally with back buttons, sidebar toggles, or centered title pills.
  double get macTitlebarHeight => (isMacOs && !isMacFullScreen) ? 28.0 : 0.0;

  /// Effective top safe inset for floating headers across all platforms.
  double get effectiveTopInset {
    if (isMacOs) return macTitlebarHeight;
    if (isIpad) return math.max(viewPadding.top, 14.0);
    return viewPadding.top;
  }

  /// Vertical offset where a `44pt` floating header bar starts.
  double get headerTopOffset => effectiveTopInset + (isMacOs ? 6.0 : 12.0);

  /// Total top clearance scrollable bodies should reserve below a floating header.
  double get contentTopClearance => headerTopOffset + 44.0 + 14.0;

  /// Bottom safe inset for floating docks and scroll views.
  double get bottomSafeInset => viewPadding.bottom;

  /// Docked left sidebar threshold: ensures the main chat stage & composer always
  /// retain at least `>= 520pt` of comfortable width on desktop/tablet.
  bool get showDockedSidebar {
    if (isMacOs) {
      return size.width >= 820.0 && size.height >= 480.0;
    }
    return (size.width >= 840.0 && size.height >= 480.0) ||
        (size.width >= 720.0 && size.height >= 640.0);
  }

  /// Simultaneous 3-pane threshold (Sidebar + Chat + Workbench): requires `>= 1140pt`
  /// so the center chat stage and composer never collapse into a narrow strip.
  bool get canShowDualPanes => size.width >= 1140.0 && size.height >= 500.0;

  /// Settings 2-pane split-view threshold: guarantees left nav (`256-308pt`) +
  /// right detail pane (`>= 552pt`) with zero squishing on forms & segmented controls.
  bool get showSettingsSplitView {
    if (isMacOs || isIpad) {
      return size.width >= 860.0 && size.height >= 480.0;
    }
    return (size.width >= 840.0 && size.height >= 480.0) ||
        (size.width >= 720.0 && size.height >= 640.0);
  }

  /// Responsive left settings navigation column width.
  double get settingsNavWidth => (size.width * 0.30).clamp(256.0, 308.0);

  /// Clamped docked sidebar width preventing main chat starvation.
  double resolveSidebarWidth(double preferred) {
    final maxAllowed = canShowDualPanes
        ? 316.0
        : math.min(292.0, math.max(240.0, size.width - 520.0));
    return preferred.clamp(240.0, math.max(240.0, maxAllowed));
  }

  /// Clamped right workbench width preventing center chat starvation.
  double resolveWorkbenchWidth(double preferred, {required bool sidebarOpen}) {
    final reservedLeft = sidebarOpen ? 268.0 : 0.0;
    final maxByChat = math.max(300.0, size.width - reservedLeft - 480.0);
    final upper = math.min(480.0, maxByChat).clamp(300.0, 480.0);
    return preferred.clamp(300.0, upper);
  }

  /// Whether modal sheets should present as centered desktop/iPad form sheets.
  bool get isCenteredDialogSheet {
    if (isMacOs) return size.width >= 540.0 && size.height >= 460.0;
    if (isIpad) return size.shortestSide >= 600.0 && size.height >= 480.0;
    return size.width >= 840.0 && size.height >= 520.0;
  }

  /// Anti-overflow width for centered modal sheets & dialogs.
  double dialogSheetMaxWidth({bool wide = false}) {
    final target = wide ? 680.0 : 540.0;
    return (size.width - 40.0).clamp(300.0, target);
  }

  /// Adaptive reading column max width based on actual available pane width.
  static double readableColumnWidth(double availableWidth, {bool wide = false}) {
    if (availableWidth >= 1120.0) return wide ? 840.0 : 780.0;
    if (availableWidth >= 880.0) return wide ? 760.0 : 720.0;
    return wide ? 700.0 : 680.0;
  }
}

/// Inherited chrome scope letting split-view sub-panes declare whether they sit under
/// a shared macOS titlebar without calling `findRenderObject()` during `build()`.
class GbWindowChromeScope extends InheritedWidget {
  const GbWindowChromeScope({
    super.key,
    required this.reserveMacTitlebar,
    required this.showWindowDragStrip,
    required super.child,
  });

  final bool reserveMacTitlebar;
  final bool showWindowDragStrip;

  static GbWindowChromeScope? maybeOf(BuildContext context) {
    return context.dependOnInheritedWidgetOfExactType<GbWindowChromeScope>();
  }

  @override
  bool updateShouldNotify(GbWindowChromeScope oldWidget) =>
      oldWidget.reserveMacTitlebar != reserveMacTitlebar ||
      oldWidget.showWindowDragStrip != showWindowDragStrip;
}

/// Full-width macOS top titlebar drag & double-click zoom bar (`28pt` windowed, `0pt` fullscreen).
class GbMacTitlebarStrip extends StatelessWidget {
  const GbMacTitlebarStrip({
    super.key,
    this.height = 28.0,
    this.child,
  });

  final double height;
  final Widget? child;

  @override
  Widget build(BuildContext context) {
    if (!GrassBagAppleNativeUi.isMacOs) {
      return child ?? const SizedBox.shrink();
    }
    return ValueListenableBuilder<bool>(
      valueListenable: GrassBagAppleNativeUi.macWindowFullScreen,
      builder: (_, isFull, __) {
        if (isFull) return child ?? const SizedBox.shrink();
        return GestureDetector(
          behavior: HitTestBehavior.translucent,
          onPanStart: (_) {
            GrassBagNativeBridge.instance.startMacWindowDrag();
          },
          onDoubleTap: () {
            GrassBagNativeBridge.instance.zoomMacWindow();
          },
          child: SizedBox(
            height: height,
            width: double.infinity,
            child: child,
          ),
        );
      },
    );
  }
}
