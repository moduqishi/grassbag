import 'dart:async';

import 'package:flutter/cupertino.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';

import '../services/native_bridge.dart';

/// Runtime coordinator for GrassBag's dual-track UI architecture:
/// - **Apple devices (`iOS`, `iPadOS`, `macOS`)**: Real OS-native `UIKit` & `AppKit` controls
///   (`UISwitch`/`NSSwitch`, `UISlider`/`NSSlider`, `UISegmentedControl`/`NSSegmentedControl`,
///   `UIMenu`/`NSMenu`, `UIAlertController`/`NSAlert`, and iOS 26 `UIGlassEffect` / macOS 26
///   `NSGlassEffectView` floating backdrops).
/// - **Android & Web**: GrassBag's custom replicated Kyant0 / `liquid_glass_widgets` GPU shader
///   Liquid Glass component suite.
abstract final class GrassBagAppleNativeUi {
  /// User-toggleable preference (default `true` on iOS, iPadOS, and macOS).
  static final ValueNotifier<bool> enabled = ValueNotifier<bool>(true);

  /// Live fullscreen state of the macOS `NSWindow`, used to collapse the `78pt`
  /// traffic-light left titlebar inset automatically in Full Screen mode.
  static final ValueNotifier<bool> macWindowFullScreen = ValueNotifier<bool>(false);

  static bool _macWindowListenersInitialized = false;

  /// Active native `UIGlassEffect` / `NSGlassEffectView` PlatformView count cap
  /// so persistent top-level bars get authentic OS WindowServer glass without splitting
  /// the Flutter compositor into dozens of `IOSurface` slices.
  static int activeNativeGlassBackdrops = 0;
  static const int maxConcurrentNativeGlassBackdrops = 6;

  static bool get isMacOs => !kIsWeb && defaultTargetPlatform == TargetPlatform.macOS;
  static bool get isIosOrIpad => !kIsWeb && defaultTargetPlatform == TargetPlatform.iOS;
  static bool get isApplePlatform => isMacOs || isIosOrIpad;

  static bool isIpad(BuildContext context) {
    if (!isIosOrIpad) return false;
    return MediaQuery.sizeOf(context).shortestSide >= 600.0;
  }

  /// Detects headless `flutter test` bindings (`TestWidgetsFlutterBinding`, etc.) so
  /// all existing widget & geometry tests exercise the deterministic Dart widget tree.
  static bool get isTestBinding {
    try {
      final name = WidgetsBinding.instance.runtimeType.toString();
      return name.contains('Test');
    } catch (_) {
      return true;
    }
  }

  /// True when live Apple `UIKit` / `AppKit` native components should be rendered.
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

  /// Width reserved at top-left on macOS for native Close / Minimize / Zoom traffic lights.
  static double macTrafficLightsInset() {
    if (!isMacOs || macWindowFullScreen.value) return 0.0;
    return 78.0;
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
    this.height = 32.0,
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

/// Real OS-native `UISwitch` (iOS/iPadOS) / `NSSwitch` (macOS) control.
class GrassBagAppleNativeSwitch extends StatefulWidget {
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
  State<GrassBagAppleNativeSwitch> createState() => _GrassBagAppleNativeSwitchState();
}

class _GrassBagAppleNativeSwitchState extends State<GrassBagAppleNativeSwitch> {
  MethodChannel? _channel;
  bool _ready = false;

  Map<String, dynamic> _params() => <String, dynamic>{
        'value': widget.value,
        'enabled': widget.onChanged != null,
        'isDark': widget.isDark,
        if (widget.activeColor != null) 'activeArgb': widget.activeColor!.toARGB32(),
      };

  @override
  void didUpdateWidget(covariant GrassBagAppleNativeSwitch oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.value != widget.value ||
        (oldWidget.onChanged == null) != (widget.onChanged == null) ||
        oldWidget.isDark != widget.isDark ||
        oldWidget.activeColor != widget.activeColor) {
      _channel?.invokeMethod<void>('update', _params());
    }
  }

  void _onCreated(int viewId) {
    final ch = MethodChannel('dev.grassbag/native_switch_$viewId');
    ch.setMethodCallHandler((call) async {
      if (call.method == 'changed' && mounted) {
        final map = call.arguments;
        if (map is Map && map['value'] is bool) {
          widget.onChanged?.call(map['value'] as bool);
        }
      }
    });
    _channel = ch;
    if (mounted && !_ready) {
      setState(() => _ready = true);
    }
  }

  @override
  void dispose() {
    _channel?.setMethodCallHandler(null);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final isMac = GrassBagAppleNativeUi.isMacOs;
    final width = isMac ? 46.0 : 56.0;
    final height = isMac ? 26.0 : 32.0;
    final creationParams = _params();

    final Widget platformView = isMac
        ? AppKitView(
            viewType: 'dev.grassbag/native_switch',
            creationParams: creationParams,
            creationParamsCodec: const StandardMessageCodec(),
            onPlatformViewCreated: _onCreated,
          )
        : UiKitView(
            viewType: 'dev.grassbag/native_switch',
            creationParams: creationParams,
            creationParamsCodec: const StandardMessageCodec(),
            gestureRecognizers: const <Factory<OneSequenceGestureRecognizer>>{},
            onPlatformViewCreated: _onCreated,
          );

    return SizedBox(
      width: width,
      height: height,
      child: Stack(
        fit: StackFit.expand,
        children: [
          if (!_ready && widget.fallback != null)
            IgnorePointer(child: Center(child: widget.fallback)),
          platformView,
        ],
      ),
    );
  }
}

/// Real OS-native `UISlider` (iOS/iPadOS) / `NSSlider` (macOS) control.
class GrassBagAppleNativeSlider extends StatefulWidget {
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
  State<GrassBagAppleNativeSlider> createState() => _GrassBagAppleNativeSliderState();
}

class _GrassBagAppleNativeSliderState extends State<GrassBagAppleNativeSlider> {
  MethodChannel? _channel;
  bool _ready = false;

  Map<String, dynamic> _params() => <String, dynamic>{
        'value': widget.value,
        'min': widget.min,
        'max': widget.max,
        if (widget.divisions != null) 'divisions': widget.divisions,
        'enabled': widget.onChanged != null,
        'isDark': widget.isDark,
        if (widget.activeColor != null) 'activeArgb': widget.activeColor!.toARGB32(),
      };

  @override
  void didUpdateWidget(covariant GrassBagAppleNativeSlider oldWidget) {
    super.didUpdateWidget(oldWidget);
    if ((oldWidget.value - widget.value).abs() > 0.0001 ||
        oldWidget.min != widget.min ||
        oldWidget.max != widget.max ||
        oldWidget.divisions != widget.divisions ||
        (oldWidget.onChanged == null) != (widget.onChanged == null) ||
        oldWidget.isDark != widget.isDark ||
        oldWidget.activeColor != widget.activeColor) {
      _channel?.invokeMethod<void>('update', _params());
    }
  }

  void _onCreated(int viewId) {
    final ch = MethodChannel('dev.grassbag/native_slider_$viewId');
    ch.setMethodCallHandler((call) async {
      if (!mounted) return;
      final map = call.arguments;
      final numVal = map is Map ? map['value'] : null;
      if (numVal is! num) return;
      if (call.method == 'changed') {
        widget.onChanged?.call(numVal.toDouble());
      } else if (call.method == 'changeEnd') {
        widget.onChangeEnd?.call(numVal.toDouble());
      }
    });
    _channel = ch;
    if (mounted && !_ready) {
      setState(() => _ready = true);
    }
  }

  @override
  void dispose() {
    _channel?.setMethodCallHandler(null);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final isMac = GrassBagAppleNativeUi.isMacOs;
    final creationParams = _params();
    final Widget platformView = isMac
        ? AppKitView(
            viewType: 'dev.grassbag/native_slider',
            creationParams: creationParams,
            creationParamsCodec: const StandardMessageCodec(),
            onPlatformViewCreated: _onCreated,
          )
        : UiKitView(
            viewType: 'dev.grassbag/native_slider',
            creationParams: creationParams,
            creationParamsCodec: const StandardMessageCodec(),
            gestureRecognizers: <Factory<OneSequenceGestureRecognizer>>{
              Factory<HorizontalDragGestureRecognizer>(HorizontalDragGestureRecognizer.new),
            },
            onPlatformViewCreated: _onCreated,
          );

    return SizedBox(
      height: isMac ? 32.0 : 40.0,
      child: Stack(
        fit: StackFit.expand,
        children: [
          if (!_ready && widget.fallback != null)
            IgnorePointer(child: widget.fallback),
          platformView,
        ],
      ),
    );
  }
}

/// Real OS-native `UISegmentedControl` (iOS/iPadOS) / `NSSegmentedControl` (macOS).
class GrassBagAppleNativeSegmentedControl extends StatefulWidget {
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
  State<GrassBagAppleNativeSegmentedControl> createState() =>
      _GrassBagAppleNativeSegmentedControlState();
}

class _GrassBagAppleNativeSegmentedControlState
    extends State<GrassBagAppleNativeSegmentedControl> {
  MethodChannel? _channel;
  bool _ready = false;

  Map<String, dynamic> _params() => <String, dynamic>{
        'labels': widget.labels,
        'selectedIndex': widget.selectedIndex,
        'isDark': widget.isDark,
        'height': widget.height,
      };

  @override
  void didUpdateWidget(covariant GrassBagAppleNativeSegmentedControl oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!listEquals(oldWidget.labels, widget.labels) ||
        oldWidget.selectedIndex != widget.selectedIndex ||
        oldWidget.isDark != widget.isDark) {
      _channel?.invokeMethod<void>('update', _params());
    }
  }

  void _onCreated(int viewId) {
    final ch = MethodChannel('dev.grassbag/native_segmented_$viewId');
    ch.setMethodCallHandler((call) async {
      if (call.method == 'selected' && mounted) {
        final map = call.arguments;
        final idx = map is Map ? map['index'] : null;
        if (idx is num) {
          widget.onSelected(idx.toInt());
        }
      }
    });
    _channel = ch;
    if (mounted && !_ready) {
      setState(() => _ready = true);
    }
  }

  @override
  void dispose() {
    _channel?.setMethodCallHandler(null);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final isMac = GrassBagAppleNativeUi.isMacOs;
    final creationParams = _params();
    final Widget platformView = isMac
        ? AppKitView(
            viewType: 'dev.grassbag/native_segmented',
            creationParams: creationParams,
            creationParamsCodec: const StandardMessageCodec(),
            onPlatformViewCreated: _onCreated,
          )
        : UiKitView(
            viewType: 'dev.grassbag/native_segmented',
            creationParams: creationParams,
            creationParamsCodec: const StandardMessageCodec(),
            gestureRecognizers: <Factory<OneSequenceGestureRecognizer>>{
              Factory<HorizontalDragGestureRecognizer>(HorizontalDragGestureRecognizer.new),
              Factory<TapGestureRecognizer>(TapGestureRecognizer.new),
            },
            onPlatformViewCreated: _onCreated,
          );

    return SizedBox(
      height: isMac ? widget.height.clamp(28.0, 36.0) : widget.height.clamp(32.0, 42.0),
      child: Stack(
        fit: StackFit.expand,
        children: [
          if (!_ready && widget.fallback != null)
            IgnorePointer(child: widget.fallback),
          platformView,
        ],
      ),
    );
  }
}

/// Real OS-native `UIGlassEffect` (iOS/iPadOS 26+) / `NSGlassEffectView` (macOS 26+)
/// backdrop surface for persistent top-level floating chrome bars.
class GrassBagAppleNativeGlassBackdrop extends StatefulWidget {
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
  State<GrassBagAppleNativeGlassBackdrop> createState() =>
      _GrassBagAppleNativeGlassBackdropState();
}

class _GrassBagAppleNativeGlassBackdropState
    extends State<GrassBagAppleNativeGlassBackdrop> {
  MethodChannel? _channel;
  bool _acquiredSlot = false;

  @override
  void initState() {
    super.initState();
    if (GrassBagAppleNativeUi.activeNativeGlassBackdrops <
        GrassBagAppleNativeUi.maxConcurrentNativeGlassBackdrops) {
      GrassBagAppleNativeUi.activeNativeGlassBackdrops++;
      _acquiredSlot = true;
    }
  }

  Map<String, dynamic> _params() => <String, dynamic>{
        'borderRadius': widget.borderRadius,
        'elevated': widget.elevated,
        'isDark': widget.isDark,
        'interactive': widget.interactive,
        if (widget.tintColor != null) 'tintArgb': widget.tintColor!.toARGB32(),
      };

  @override
  void didUpdateWidget(covariant GrassBagAppleNativeGlassBackdrop oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!_acquiredSlot) return;
    if (oldWidget.borderRadius != widget.borderRadius ||
        oldWidget.elevated != widget.elevated ||
        oldWidget.isDark != widget.isDark ||
        oldWidget.interactive != widget.interactive ||
        oldWidget.tintColor != widget.tintColor) {
      _channel?.invokeMethod<void>('update', _params());
    }
  }

  void _onCreated(int viewId) {
    _channel = MethodChannel('dev.grassbag/native_glass_$viewId');
  }

  @override
  void dispose() {
    if (_acquiredSlot) {
      GrassBagAppleNativeUi.activeNativeGlassBackdrops =
          (GrassBagAppleNativeUi.activeNativeGlassBackdrops - 1).clamp(0, 999);
      _acquiredSlot = false;
    }
    _channel = null;
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (!_acquiredSlot) return widget.child;
    final isMac = GrassBagAppleNativeUi.isMacOs;
    final creationParams = _params();
    final Widget backdrop = isMac
        ? AppKitView(
            viewType: 'dev.grassbag/native_glass',
            hitTestBehavior: PlatformViewHitTestBehavior.transparent,
            creationParams: creationParams,
            creationParamsCodec: const StandardMessageCodec(),
            onPlatformViewCreated: _onCreated,
          )
        : UiKitView(
            viewType: 'dev.grassbag/native_glass',
            hitTestBehavior: PlatformViewHitTestBehavior.transparent,
            creationParams: creationParams,
            creationParamsCodec: const StandardMessageCodec(),
            onPlatformViewCreated: _onCreated,
          );

    final Widget content = widget.padding != null
        ? Padding(padding: widget.padding!, child: widget.child)
        : widget.child;

    return Stack(
      fit: StackFit.passthrough,
      children: [
        Positioned.fill(child: IgnorePointer(child: backdrop)),
        content,
      ],
    );
  }
}
