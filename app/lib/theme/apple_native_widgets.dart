import 'dart:async';

import 'package:flutter/cupertino.dart';
import 'package:flutter/foundation.dart';

import '../services/native_bridge.dart';
import '../ui_adapter/flutter_impeller_backend.dart';

/// Runtime coordinator for GrassBag's decoupled UI Adapter Layer & Apple OS bridges:
/// - **UI Adapter Layer (all platforms)**: Pure-Flutter Impeller GPU rendering (`FlutterImpellerUiBackend`)
///   eliminates broken inline `AppKitView` / `UiKitView` PlatformViews so scrolling, clipping,
///   sheets, and Liquid Glass surfaces never glitch or squish on macOS, iOS, or iPadOS.
/// - **Apple OS Non-Embedded Bridges**: Keeps genuine OS-level modals, menus, file pickers,
///   Keychain, Vision QR, PDFKit, Bonjour/mDNS, `PlatformMenuBar`, and window drag/zoom.
/// - **Android & Web**: GrassBag's custom Kyant0 / `liquid_glass_widgets` GPU shader Liquid Glass suite.
abstract final class GrassBagAppleNativeUi {
  /// User-toggleable preference (default `true` on iOS, iPadOS, and macOS).
  /// When `true` on Apple devices, the UI Adapter renders Apple HIG Impeller controls +
  /// OS-native menus/alerts; when `false`, it switches to Kyant Liquid Glass controls.
  static final ValueNotifier<bool> enabled = ValueNotifier<bool>(true);

  /// Live fullscreen state of the macOS `NSWindow`, used to collapse the top titlebar
  /// strip (`28pt`) and traffic-light inset automatically in Full Screen mode.
  static final ValueNotifier<bool> macWindowFullScreen = ValueNotifier<bool>(false);

  static bool _macWindowListenersInitialized = false;

  /// Legacy counter kept at 0 — inline native glass `PlatformView` backdrops are retired
  /// in favor of Impeller Metal surfaces via the UI Adapter Layer.
  static int activeNativeGlassBackdrops = 0;
  static const int maxConcurrentNativeGlassBackdrops = 0;

  /// Architectural invariant: GrassBag NEVER mounts inline `AppKitView` / `UiKitView`
  /// controls inside scrollable or floating Flutter widget trees.
  static bool get shouldUseInlinePlatformViews => false;

  static bool get isMacOs => !kIsWeb && defaultTargetPlatform == TargetPlatform.macOS;
  static bool get isIosOrIpad => !kIsWeb && defaultTargetPlatform == TargetPlatform.iOS;
  static bool get isApplePlatform => isMacOs || isIosOrIpad;

  static bool isIpad(BuildContext context) {
    if (!isIosOrIpad) return false;
    return MediaQuery.sizeOf(context).shortestSide >= 600.0;
  }

  /// Detects headless `flutter test` bindings (`TestWidgetsFlutterBinding`, etc.) so
  /// OS-native modal dialogs/menus stay deterministic in headless widget tests.
  static bool get isTestBinding {
    try {
      final name = WidgetsBinding.instance.runtimeType.toString();
      return name.contains('Test');
    } catch (_) {
      return true;
    }
  }

  /// True when non-embedded Apple OS modals (`NSMenu`/`UIMenu`, `NSAlert`/`UIAlertController`)
  /// should be invoked via the platform method channel.
  static bool shouldUseNativeControls([BuildContext? context]) {
    if (!isApplePlatform || isTestBinding || !enabled.value) return false;
    if (context != null) {
      final route = ModalRoute.of(context);
      if (route != null && !route.isCurrent) {
        return false;
      }
    }
    return true;
  }

  /// Semantic alias clarifying that live OS bridges are reserved for non-embedded modals/menus.
  static bool shouldUseNativeModals([BuildContext? context]) =>
      shouldUseNativeControls(context);

  /// True when the UI Adapter Layer should render pure-Flutter Impeller Apple HIG
  /// switches, sliders, and segmented controls (safe in both production and widget tests).
  static bool shouldUseAppleHigControls([BuildContext? context]) {
    return isApplePlatform && enabled.value;
  }

  /// Horizontal width occupied by macOS Close / Minimize / Zoom traffic lights.
  /// Prefer [macTitlebarHeight] (`28pt` dedicated top bar) in headers to keep rows symmetric.
  static double macTrafficLightsInset() {
    if (!isMacOs || macWindowFullScreen.value) return 0.0;
    return 78.0;
  }

  /// Unified vertical height reserved at the top of macOS windows for the native titlebar
  /// traffic lights & window drag strip (`28pt` windowed, `0pt` fullscreen).
  static double macTitlebarHeight() {
    if (!isMacOs || macWindowFullScreen.value) return 0.0;
    return 28.0;
  }

  static void ensureMacWindowTracking() {
    if (!isMacOs || isTestBinding || _macWindowListenersInitialized) return;
    _macWindowListenersInitialized = true;
    unawaited(
      GrassBagNativeBridge.instance.getMacWindowStatus().then((status) {
        if (status != null) {
          macWindowFullScreen.value = status.isFullScreen;
        }
      }),
    );
    GrassBagNativeBridge.instance.events.listen((ev) {
      if (ev.type == 'window.fullscreen') {
        macWindowFullScreen.value = ev.data['isFullScreen'] == true;
      }
    });
  }

  /// Maps common `CupertinoIcons` used in GrassBag menus and dialogs to Apple SF Symbols
  /// so native `UIMenu`, `NSMenu`, and `NSAlert` render authentic vector glyphs.
  static String? cupertinoIconToSfSymbol(IconData? icon) {
    if (icon == null) return null;
    if (icon == CupertinoIcons.doc_on_doc || icon == CupertinoIcons.doc_on_clipboard) {
      return 'doc.on.doc';
    }
    if (icon == CupertinoIcons.trash || icon == CupertinoIcons.delete) {
      return 'trash';
    }
    if (icon == CupertinoIcons.pencil || icon == CupertinoIcons.create) {
      return 'pencil';
    }
    if (icon == CupertinoIcons.refresh || icon == CupertinoIcons.arrow_clockwise) {
      return 'arrow.clockwise';
    }
    if (icon == CupertinoIcons.arrow_counterclockwise) {
      return 'arrow.counterclockwise';
    }
    if (icon == CupertinoIcons.pin || icon == CupertinoIcons.pin_fill) {
      return 'pin';
    }
    if (icon == CupertinoIcons.pin_slash) {
      return 'pin.slash';
    }
    if (icon == CupertinoIcons.archivebox || icon == CupertinoIcons.archivebox_fill) {
      return 'archivebox';
    }
    if (icon == CupertinoIcons.share || icon == CupertinoIcons.square_arrow_up) {
      return 'square.and.arrow.up';
    }
    if (icon == CupertinoIcons.square_arrow_down || icon == CupertinoIcons.arrow_down_to_line) {
      return 'square.and.arrow.down';
    }
    if (icon == CupertinoIcons.folder || icon == CupertinoIcons.folder_fill) {
      return 'folder';
    }
    if (icon == CupertinoIcons.folder_badge_plus) {
      return 'folder.badge.plus';
    }
    if (icon == CupertinoIcons.doc_text || icon == CupertinoIcons.doc) {
      return 'doc.text';
    }
    if (icon == CupertinoIcons.photo || icon == CupertinoIcons.photo_on_rectangle) {
      return 'photo';
    }
    if (icon == CupertinoIcons.camera) {
      return 'camera';
    }
    if (icon == CupertinoIcons.mic || icon == CupertinoIcons.mic_fill) {
      return 'mic';
    }
    if (icon == CupertinoIcons.speaker_2 || icon == CupertinoIcons.speaker_2_fill) {
      return 'speaker.wave.2';
    }
    if (icon == CupertinoIcons.stop_circle || icon == CupertinoIcons.stop_fill) {
      return 'stop.circle';
    }
    if (icon == CupertinoIcons.settings || icon == CupertinoIcons.gear) {
      return 'gearshape';
    }
    if (icon == CupertinoIcons.globe) {
      return 'globe';
    }
    if (icon == CupertinoIcons.sparkles) {
      return 'sparkles';
    }
    if (icon == CupertinoIcons.plus || icon == CupertinoIcons.add) {
      return 'plus';
    }
    if (icon == CupertinoIcons.plus_bubble || icon == CupertinoIcons.chat_bubble_2) {
      return 'plus.bubble';
    }
    if (icon == CupertinoIcons.checkmark || icon == CupertinoIcons.check_mark) {
      return 'checkmark';
    }
    if (icon == CupertinoIcons.checkmark_shield || icon == CupertinoIcons.shield_lefthalf_fill) {
      return 'checkmark.shield';
    }
    if (icon == CupertinoIcons.exclamationmark_shield_fill ||
        icon == CupertinoIcons.exclamationmark_triangle) {
      return 'exclamationmark.triangle';
    }
    if (icon == CupertinoIcons.arrow_branch) {
      return 'arrow.triangle.branch';
    }
    if (icon == CupertinoIcons.arrowshape_turn_up_left) {
      return 'arrowshape.turn.up.left';
    }
    if (icon == CupertinoIcons.search) {
      return 'magnifyingglass';
    }
    if (icon == CupertinoIcons.chevron_left_slash_chevron_right) {
      return 'chevron.left.forwardslash.chevron.right';
    }
    if (icon == CupertinoIcons.desktopcomputer) {
      return 'desktopcomputer';
    }
    if (icon == CupertinoIcons.qrcode_viewfinder || icon == CupertinoIcons.qrcode) {
      return 'qrcode.viewfinder';
    }
    if (icon == CupertinoIcons.sidebar_left) {
      return 'sidebar.left';
    }
    if (icon == CupertinoIcons.sidebar_right) {
      return 'sidebar.right';
    }
    return null;
  }

  /// Resolves the screen-space `Rect` of a `BuildContext` for anchoring iPadOS
  /// `UIPopoverPresentationController` / `UIActivityViewController` and native menus.
  static Rect? globalRectOf(BuildContext? context) {
    if (context == null) return null;
    try {
      final ro = context.findRenderObject();
      if (ro is RenderBox && ro.hasSize) {
        final origin = ro.localToGlobal(Offset.zero);
        return origin & ro.size;
      }
    } catch (_) {}
    return null;
  }
}

/// Transparent macOS titlebar drag region: supports native window dragging
/// (`NSWindow.performDrag`) and double-click to zoom/maximize (`NSWindow.performZoom`).
class GrassBagMacWindowDragArea extends StatelessWidget {
  const GrassBagMacWindowDragArea({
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
  }
}

/// Backward-compatible wrapper delegating to the UI Adapter Layer's pure-Flutter Impeller
/// [GbAppleHigSwitch] (ZERO inline `AppKitView` / `UiKitView` PlatformViews).
class GrassBagAppleNativeSwitch extends StatelessWidget {
  const GrassBagAppleNativeSwitch({
    super.key,
    required this.value,
    required this.onChanged,
    required this.isDark,
    this.activeColor,
    this.fallback,
  });

  final bool value;
  final ValueChanged<bool>? onChanged;
  final bool isDark;
  final Color? activeColor;
  final Widget? fallback;

  @override
  Widget build(BuildContext context) {
    final resolvedActive = activeColor ??
        (isDark ? const Color(0xFF30D158) : const Color(0xFF34C759));
    final resolvedInactive =
        isDark ? const Color(0x4DEBEBF5) : const Color(0x363C3C43);
    return GbAppleHigSwitch(
      value: value,
      onChanged: onChanged,
      activeColor: resolvedActive,
      inactiveColor: resolvedInactive,
      compactDesktop: GrassBagAppleNativeUi.isMacOs,
    );
  }
}

/// Backward-compatible wrapper delegating to the UI Adapter Layer's pure-Flutter Impeller
/// [GbAppleHigSlider] (ZERO inline `AppKitView` / `UiKitView` PlatformViews).
class GrassBagAppleNativeSlider extends StatelessWidget {
  const GrassBagAppleNativeSlider({
    super.key,
    required this.value,
    required this.min,
    required this.max,
    required this.onChanged,
    required this.isDark,
    this.onChangeEnd,
    this.divisions,
    this.activeColor,
    this.fallback,
  });

  final double value;
  final double min;
  final double max;
  final ValueChanged<double>? onChanged;
  final ValueChanged<double>? onChangeEnd;
  final int? divisions;
  final bool isDark;
  final Color? activeColor;
  final Widget? fallback;

  @override
  Widget build(BuildContext context) {
    final resolvedActive = activeColor ??
        (isDark ? const Color(0xFF38BDF8) : const Color(0xFF0A84FF));
    final resolvedInactive =
        isDark ? const Color(0x38FFFFFF) : const Color(0x200F172A);
    return GbAppleHigSlider(
      value: value,
      min: min,
      max: max,
      divisions: divisions,
      activeColor: resolvedActive,
      inactiveColor: resolvedInactive,
      onChanged: onChanged,
      onChangeEnd: onChangeEnd,
      compactDesktop: GrassBagAppleNativeUi.isMacOs,
    );
  }
}

/// Backward-compatible wrapper delegating to the UI Adapter Layer's pure-Flutter Impeller
/// [GbAppleHigSegmentedControl] (ZERO inline `AppKitView` / `UiKitView` PlatformViews).
class GrassBagAppleNativeSegmentedControl extends StatelessWidget {
  const GrassBagAppleNativeSegmentedControl({
    super.key,
    required this.labels,
    required this.selectedIndex,
    required this.onSelected,
    required this.isDark,
    this.height = 36.0,
    this.fallback,
  });

  final List<String> labels;
  final int selectedIndex;
  final ValueChanged<int> onSelected;
  final bool isDark;
  final double height;
  final Widget? fallback;

  @override
  Widget build(BuildContext context) {
    return GbAppleHigSegmentedControl(
      labels: labels,
      selectedIndex: selectedIndex,
      onSelected: onSelected,
      height: height,
      compactDesktop: GrassBagAppleNativeUi.isMacOs,
    );
  }
}

/// Retired inline PlatformView glass wrapper — passes child through cleanly so Impeller
/// Metal glass layers remain unfragmented across iOS, iPadOS, and macOS.
class GrassBagAppleNativeGlassBackdrop extends StatelessWidget {
  const GrassBagAppleNativeGlassBackdrop({
    super.key,
    required this.borderRadius,
    required this.elevated,
    required this.isDark,
    required this.child,
    this.tintColor,
    this.interactive = false,
    this.padding,
  });

  final double borderRadius;
  final bool elevated;
  final bool isDark;
  final Widget child;
  final Color? tintColor;
  final bool interactive;
  final EdgeInsetsGeometry? padding;

  @override
  Widget build(BuildContext context) {
    return padding != null ? Padding(padding: padding!, child: child) : child;
  }
}
