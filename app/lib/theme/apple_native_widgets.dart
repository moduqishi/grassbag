import 'dart:async';
import 'dart:collection';
import 'dart:ui' as ui;

import 'package:flutter/cupertino.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../services/native_bridge.dart';
import '../ui_adapter/flutter_impeller_backend.dart';

/// Runtime coordinator: negotiate bounded Apple page and document hosts via
/// GbPageRoot. Impeller remains the renderer for unsupported surfaces and the
/// cross-platform shell. System menus and pickers use separate OS bridges.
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

  /// No per-control platform views or per-bubble backdrops. The page/document
  /// hosts negotiate separately and never instantiate a view per leaf.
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

/// Apple SF Symbol optical scale matching SwiftUI `Image.Scale` / UIKit `UIImage.SymbolScale`.
enum SfSymbolScale {
  small,
  medium,
  large;

  static SfSymbolScale parse(String? raw) {
    switch ((raw ?? '').trim().toLowerCase()) {
      case 'small':
        return SfSymbolScale.small;
      case 'large':
        return SfSymbolScale.large;
      default:
        return SfSymbolScale.medium;
    }
  }

  /// Visual size multiplier applied to fallback vector glyphs on Android / Web.
  double get sizeMultiplier => switch (this) {
        SfSymbolScale.small => 0.78,
        SfSymbolScale.medium => 1.0,
        SfSymbolScale.large => 1.26,
      };
}

/// Apple SF Symbol rendering mode matching SwiftUI `SymbolRenderingMode`.
enum SfSymbolRenderingMode {
  monochrome,
  hierarchical,
  palette,
  multicolor;

  static SfSymbolRenderingMode parse(String? raw) {
    switch ((raw ?? '').trim().toLowerCase()) {
      case 'hierarchical':
        return SfSymbolRenderingMode.hierarchical;
      case 'palette':
        return SfSymbolRenderingMode.palette;
      case 'multicolor':
        return SfSymbolRenderingMode.multicolor;
      default:
        return SfSymbolRenderingMode.monochrome;
    }
  }
}

/// Bounded LRU memory-cached [ImageProvider] that renders authentic Apple SF Symbols
/// (6,000+ glyphs) via the `dev.grassbag/native` `sfSymbol.render` platform channel on
/// iOS, iPadOS, and macOS, with automatic request deduplication and negative caching.
class NativeSfSymbolImageProvider
    extends ImageProvider<NativeSfSymbolImageProvider> {
  NativeSfSymbolImageProvider({
    required this.name,
    this.pointSize = 20.0,
    this.weight = FontWeight.w400,
    this.scale = SfSymbolScale.medium,
    this.renderingMode = SfSymbolRenderingMode.monochrome,
    List<Color> colors = const <Color>[],
    this.variableValue,
    this.devicePixelRatio = 2.0,
  }) : colors = List<Color>.unmodifiable(colors);

  static const MethodChannel _channel = MethodChannel('dev.grassbag/native');

  /// Maximum cached entries (including negative misses) in the process-wide LRU cache.
  static int maxCacheEntries = 384;

  /// Maximum total PNG bytes retained in the process-wide LRU cache (12 MiB).
  static int maxCacheBytes = 12 * 1024 * 1024;

  static final LinkedHashMap<String, Uint8List?> _lruCache =
      LinkedHashMap<String, Uint8List?>();
  static int _cachedBytes = 0;
  static final Map<String, Future<Uint8List?>> _inFlight =
      <String, Future<Uint8List?>>{};

  /// Test hook to stub native `sfSymbol.render` without a live iOS/macOS runner.
  @visibleForTesting
  static Future<Uint8List?> Function(Map<String, Object?> args)?
      debugNativeRendererOverride;

  /// Test hook to force Apple native SF Symbol rendering on or off in unit tests.
  @visibleForTesting
  static bool? debugForceNativeSupported;

  static bool get isNativeSupported {
    final forced = debugForceNativeSupported;
    if (forced != null) return forced;
    return GrassBagAppleNativeUi.isApplePlatform &&
        !GrassBagAppleNativeUi.isTestBinding;
  }

  static int get cacheLength => _lruCache.length;
  static int get cachedByteSize => _cachedBytes;

  static bool isCached(String key) => _lruCache.containsKey(key);

  static void clearCache() {
    _lruCache.clear();
    _cachedBytes = 0;
    _inFlight.clear();
  }

  final String name;
  final double pointSize;
  final FontWeight weight;
  final SfSymbolScale scale;
  final SfSymbolRenderingMode renderingMode;
  final List<Color> colors;
  final double? variableValue;
  final double devicePixelRatio;

  static String weightName(FontWeight weight) {
    if (weight.value <= FontWeight.w100.value) return 'ultraLight';
    if (weight.value <= FontWeight.w200.value) return 'thin';
    if (weight.value <= FontWeight.w300.value) return 'light';
    if (weight.value <= FontWeight.w400.value) return 'regular';
    if (weight.value <= FontWeight.w500.value) return 'medium';
    if (weight.value <= FontWeight.w600.value) return 'semibold';
    if (weight.value <= FontWeight.w700.value) return 'bold';
    if (weight.value <= FontWeight.w800.value) return 'heavy';
    return 'black';
  }

  static String colorToArgbHex(Color color) {
    final argb = color.toARGB32();
    return '#${argb.toRadixString(16).padLeft(8, '0').toUpperCase()}';
  }

  String get cacheKey {
    final safeName = name.trim();
    final safePt = pointSize.clamp(6.0, 256.0).toStringAsFixed(1);
    final safeDpr = devicePixelRatio.clamp(1.0, 4.0).toStringAsFixed(2);
    final varStr = variableValue == null
        ? ''
        : variableValue!.clamp(0.0, 1.0).toStringAsFixed(3);
    final colorKey = colors.map(colorToArgbHex).join(',');
    return '$safeName|$safePt|${weightName(weight)}|${scale.name}|${renderingMode.name}|$colorKey|$varStr|$safeDpr';
  }

  Map<String, Object?> toChannelArgs() {
    return <String, Object?>{
      'name': name.trim(),
      'pointSize': pointSize.clamp(6.0, 256.0),
      'weight': weightName(weight),
      'scale': scale.name,
      'renderingMode': renderingMode.name,
      if (colors.isNotEmpty)
        'colors': colors.map(colorToArgbHex).toList(growable: false),
      if (variableValue != null)
        'variableValue': variableValue!.clamp(0.0, 1.0),
      'devicePixelRatio': devicePixelRatio.clamp(1.0, 4.0),
    };
  }

  static void _putCache(String key, Uint8List? bytes) {
    final existing = _lruCache.remove(key);
    if (existing != null) {
      _cachedBytes -= existing.length;
    }
    _lruCache[key] = bytes;
    if (bytes != null) {
      _cachedBytes += bytes.length;
    }
    while (_lruCache.length > maxCacheEntries || _cachedBytes > maxCacheBytes) {
      if (_lruCache.isEmpty) break;
      final oldestKey = _lruCache.keys.first;
      final removed = _lruCache.remove(oldestKey);
      if (removed != null) {
        _cachedBytes -= removed.length;
      }
      if (_cachedBytes < 0) _cachedBytes = 0;
    }
  }

  /// Fetches (or returns cached) high-DPI PNG bytes for this SF Symbol.
  /// Returns `null` if the platform does not support native SF Symbols or the
  /// symbol name does not exist on the OS.
  Future<Uint8List?> fetchPngBytes() async {
    final trimmed = name.trim();
    if (trimmed.isEmpty || !isNativeSupported) return null;
    final key = cacheKey;
    if (_lruCache.containsKey(key)) {
      final hit = _lruCache.remove(key);
      _lruCache[key] = hit;
      return hit;
    }
    final pending = _inFlight[key];
    if (pending != null) return pending;

    final args = toChannelArgs();
    final future = () async {
      try {
        final override = debugNativeRendererOverride;
        final Uint8List? bytes;
        if (override != null) {
          bytes = await override(args);
        } else {
          bytes = await _channel.invokeMethod<Uint8List>(
            'sfSymbol.render',
            args,
          );
        }
        final normalized = (bytes != null && bytes.isNotEmpty) ? bytes : null;
        _putCache(key, normalized);
        return normalized;
      } catch (_) {
        // Transient channel failure: do not permanently poison negative cache.
        return null;
      } finally {
        _inFlight.remove(key);
      }
    }();
    _inFlight[key] = future;
    return future;
  }

  @override
  Future<NativeSfSymbolImageProvider> obtainKey(
    ImageConfiguration configuration,
  ) {
    return SynchronousFuture<NativeSfSymbolImageProvider>(this);
  }

  @override
  ImageStreamCompleter loadImage(
    NativeSfSymbolImageProvider key,
    ImageDecoderCallback decode,
  ) {
    return MultiFrameImageStreamCompleter(
      codec: _loadAsync(key, decode),
      scale: key.devicePixelRatio.clamp(1.0, 4.0),
      debugLabel: 'NativeSfSymbol(${key.name})',
      informationCollector: () => <DiagnosticsNode>[
        DiagnosticsProperty<String>('symbol', key.name),
        DiagnosticsProperty<double>('pointSize', key.pointSize),
        DiagnosticsProperty<SfSymbolRenderingMode>(
          'renderingMode',
          key.renderingMode,
        ),
      ],
    );
  }

  Future<ui.Codec> _loadAsync(
    NativeSfSymbolImageProvider key,
    ImageDecoderCallback decode,
  ) async {
    final bytes = await key.fetchPngBytes();
    if (bytes == null || bytes.isEmpty) {
      throw StateError('SF Symbol "${key.name}" is unavailable on this platform');
    }
    final buffer = await ui.ImmutableBuffer.fromUint8List(bytes);
    return decode(buffer);
  }

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    return other is NativeSfSymbolImageProvider && other.cacheKey == cacheKey;
  }

  @override
  int get hashCode => cacheKey.hashCode;
}

/// Renders an Apple SF Symbol at 1:1 fidelity:
/// - On iOS, iPadOS, and macOS: renders the authentic OS SF Symbol (6,000+ glyphs)
///   via [NativeSfSymbolImageProvider] with LRU caching, seamlessly displaying the
///   mapped vector icon while loading or if the symbol is absent on older OS builds.
/// - On Android and Web: renders the expanded high-precision SF Symbol fallback
///   mapping with `imageScale` sizing and `symbolRenderingMode` color strategy.
class SfSymbolWidget extends StatelessWidget {
  const SfSymbolWidget(
    this.name, {
    super.key,
    this.size = 20.0,
    this.color,
    this.paletteColors,
    this.weight = FontWeight.w400,
    this.scale = SfSymbolScale.medium,
    this.renderingMode = SfSymbolRenderingMode.monochrome,
    this.variableValue,
    this.fallback = CupertinoIcons.sparkles,
    this.semanticLabel,
  });

  final String name;
  final double size;
  final Color? color;
  final List<Color>? paletteColors;
  final FontWeight weight;
  final SfSymbolScale scale;
  final SfSymbolRenderingMode renderingMode;
  final double? variableValue;
  final IconData fallback;
  final String? semanticLabel;

  Widget _buildFallbackIcon(BuildContext context, List<Color> resolvedColors) {
    final effectiveSize = size * scale.sizeMultiplier;
    final resolvedColor = GrassBagUiAdapter.resolveSymbolFallbackColor(
      name: name,
      renderingMode: renderingMode.name,
      primaryColor: resolvedColors.isNotEmpty ? resolvedColors.first : color,
      paletteColors: resolvedColors,
      isDark: CupertinoTheme.brightnessOf(context) == Brightness.dark,
    );
    return Icon(
      GrassBagUiAdapter.resolveIcon(name, fallback: fallback),
      size: effectiveSize,
      color: resolvedColor,
      semanticLabel: semanticLabel,
    );
  }

  @override
  Widget build(BuildContext context) {
    final defaultColor = color ??
        IconTheme.of(context).color ??
        ScriptingHigPalette.label(
          isDark: CupertinoTheme.brightnessOf(context) == Brightness.dark,
        );
    final resolvedColors = (paletteColors != null && paletteColors!.isNotEmpty)
        ? paletteColors!
        : <Color>[defaultColor];

    if (!NativeSfSymbolImageProvider.isNativeSupported || name.trim().isEmpty) {
      return _buildFallbackIcon(context, resolvedColors);
    }

    final dpr = MediaQuery.maybeDevicePixelRatioOf(context) ?? 2.0;
    final provider = NativeSfSymbolImageProvider(
      name: name,
      pointSize: size,
      weight: weight,
      scale: scale,
      renderingMode: renderingMode,
      colors: resolvedColors,
      variableValue: variableValue,
      devicePixelRatio: dpr,
    );
    final boxExtent = size * scale.sizeMultiplier;

    return SizedBox(
      width: boxExtent,
      height: boxExtent,
      child: Center(
        child: Image(
          image: provider,
          fit: BoxFit.contain,
          gaplessPlayback: true,
          filterQuality: FilterQuality.high,
          semanticLabel: semanticLabel,
          frameBuilder: (ctx, child, frame, wasSynchronouslyLoaded) {
            if (wasSynchronouslyLoaded || frame != null) {
              return child;
            }
            return _buildFallbackIcon(ctx, resolvedColors);
          },
          errorBuilder: (ctx, _, __) =>
              _buildFallbackIcon(ctx, resolvedColors),
        ),
      ),
    );
  }
}
