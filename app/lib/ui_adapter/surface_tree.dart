import 'dart:ui' show Brightness, Color;

import 'mini_app_theme.dart';

/// The render boundary. No Flutter/Swift types, credentials, interpreter
/// objects, executable strings, or presentation callbacks in the wire map.
/// This is independent of the public mini-app *authoring* schema.
const gbSurfaceVersion = 1;

final RegExp _hexRgbRe = RegExp(r'^#[0-9A-Fa-f]{6}$');

/// Lightweight, immutable, wire-safe theme metadata carried optionally on
/// [GbSurfaceTree] for Apple SwiftUI Native Surface passthrough.
///
/// All fields default to `null`. When omitted (or all `null`), [GbSurfaceTree]
/// omits the `'theme'` key completely from serialized wire/JSON maps to ensure
/// 100% zero-breaking compatibility with legacy Apple SwiftUI runners.
final class GbSurfaceThemeMeta {
  const GbSurfaceThemeMeta({
    this.themePreset,
    this.accentHex,
    this.surfaceStyle,
    this.colorScheme,
    this.highContrast,
    this.reduceMotion,
  });

  /// Preset identifier (e.g. `'liquidGlass'`, `'solidNative'`).
  final String? themePreset;

  /// Canonical `#RRGGBB` primary accent color.
  final String? accentHex;

  /// Surface material treatment (e.g. `'liquidGlass'`, `'frosted'`, `'solid'`, `'outlined'`).
  final String? surfaceStyle;

  /// Color scheme hint (`'light'`, `'dark'`, or `'system'`).
  final String? colorScheme;

  /// Optional accessibility high-contrast hint.
  final bool? highContrast;

  /// Optional accessibility reduce-motion hint.
  final bool? reduceMotion;

  /// Presets that current Apple SwiftUI Native Surface can render faithfully.
  static const Set<MiniAppThemePreset> nativeSupportedPresets = {
    MiniAppThemePreset.liquidGlass,
    MiniAppThemePreset.solidNative,
  };

  /// Surface styles supported by current Apple SwiftUI Native Surface materials.
  static const Set<MiniAppSurfaceStyle> nativeSupportedSurfaceStyles = {
    MiniAppSurfaceStyle.liquidGlass,
    MiniAppSurfaceStyle.frosted,
    MiniAppSurfaceStyle.solid,
  };

  /// Bounds for native-compatible radius scaling (encompasses `solidNative` 0.9
  /// and `liquidGlass` 1.0 while falling back on extreme custom scales).
  static const double kMinNativeRadiusScale = 0.85;
  static const double kMaxNativeRadiusScale = 1.15;

  /// Bounds for native-compatible typography scaling.
  static const double kMinNativeTypographyScale = 0.95;
  static const double kMaxNativeTypographyScale = 1.05;

  bool get isEmpty =>
      themePreset == null &&
      accentHex == null &&
      surfaceStyle == null &&
      colorScheme == null &&
      highContrast == null &&
      reduceMotion == null;

  /// Formats [color] into canonical uppercase `#RRGGBB`.
  static String toHexRgb(Color color) {
    final r = (color.r * 255).round().clamp(0, 255);
    final g = (color.g * 255).round().clamp(0, 255);
    final b = (color.b * 255).round().clamp(0, 255);
    final rr = r.toRadixString(16).padLeft(2, '0').toUpperCase();
    final gg = g.toRadixString(16).padLeft(2, '0').toUpperCase();
    final bb = b.toRadixString(16).padLeft(2, '0').toUpperCase();
    return '#$rr$gg$bb';
  }

  /// Parses a hex/CSS/named accent string into canonical `#RRGGBB`, or `null`.
  static String? normalizeAccentHex(String? raw, {bool isDark = false}) {
    final parsed = MiniAppThemeColorUtils.parseColor(raw, isDark: isDark);
    return parsed == null ? null : toHexRgb(parsed);
  }

  static MiniAppBackgroundType _defaultBackgroundTypeFor(
    MiniAppThemePreset preset,
  ) =>
      switch (preset) {
        MiniAppThemePreset.solidNative => MiniAppBackgroundType.solid,
        _ => MiniAppBackgroundType.ambientGradient,
      };

  /// Determines whether a Mini-App theme configuration and/or resolved theme can
  /// be rendered faithfully by the current Apple Native SwiftUI Surface.
  ///
  /// Returns `false` (triggering whole-page Flutter Impeller fallback) when the
  /// theme uses custom/editorial/minimal presets, custom palette overrides,
  /// non-default canvas backgrounds, non-system font families, unsupported
  /// surface styles (such as `outlined`), or extreme radius/typography scaling.
  static bool canRenderNatively(
    MiniAppThemeConfig? config, {
    MiniAppThemeData? resolvedTheme,
  }) {
    if (config == null && resolvedTheme == null) return true;

    if (config != null) {
      if (!nativeSupportedPresets.contains(config.preset)) return false;

      if (config.surfaceStyle != null &&
          !nativeSupportedSurfaceStyles.contains(config.surfaceStyle)) {
        return false;
      }

      if (config.lightPalette != null && !config.lightPalette!.isEmpty) {
        return false;
      }
      if (config.darkPalette != null && !config.darkPalette!.isEmpty) {
        return false;
      }

      final bg = config.background;
      if (bg != null) {
        if (bg.imageAsset != null && bg.imageAsset!.trim().isNotEmpty) {
          return false;
        }
        if (bg.light != null && !bg.light!.isEmpty) return false;
        if (bg.dark != null && !bg.dark!.isEmpty) return false;
        if (bg.type != _defaultBackgroundTypeFor(config.preset)) return false;
      }

      if (config.fontFamily != null &&
          config.fontFamily != MiniAppFontFamily.system) {
        return false;
      }

      if (config.radiusScale != null) {
        final r = config.radiusScale!;
        if (!r.isFinite ||
            r < kMinNativeRadiusScale ||
            r > kMaxNativeRadiusScale) {
          return false;
        }
      }

      if (config.typographyScale != null) {
        final t = config.typographyScale!;
        if (!t.isFinite ||
            t < kMinNativeTypographyScale ||
            t > kMaxNativeTypographyScale) {
          return false;
        }
      }
    }

    if (resolvedTheme != null) {
      if (!nativeSupportedPresets.contains(resolvedTheme.preset)) return false;

      if (!nativeSupportedSurfaceStyles.contains(resolvedTheme.surfaceStyle) ||
          !nativeSupportedSurfaceStyles
              .contains(resolvedTheme.requestedSurfaceStyle)) {
        return false;
      }

      if (resolvedTheme.fontFamily != MiniAppFontFamily.system) return false;

      final bgAsset = resolvedTheme.surface.backgroundImageAsset;
      if (bgAsset != null && bgAsset.trim().isNotEmpty) return false;

      if (resolvedTheme.surface.backgroundType !=
          _defaultBackgroundTypeFor(resolvedTheme.preset)) {
        return false;
      }

      final r = resolvedTheme.radiusScale;
      if (!r.isFinite ||
          r < kMinNativeRadiusScale ||
          r > kMaxNativeRadiusScale) {
        return false;
      }

      final t = resolvedTheme.typographyScale;
      if (!t.isFinite ||
          t < kMinNativeTypographyScale ||
          t > kMaxNativeTypographyScale) {
        return false;
      }
    }

    return true;
  }

  /// Extracts wire-safe metadata from a resolved [MiniAppThemeData].
  factory GbSurfaceThemeMeta.fromMiniAppTheme(MiniAppThemeData theme) {
    return GbSurfaceThemeMeta(
      themePreset: theme.preset.name,
      accentHex: toHexRgb(theme.colors.primary),
      surfaceStyle: theme.surfaceStyle.name,
      colorScheme: theme.isDark ? 'dark' : 'light',
      highContrast: theme.highContrast,
      reduceMotion: theme.reduceMotion,
    );
  }

  /// Extracts wire-safe metadata from a declarative [MiniAppThemeConfig].
  factory GbSurfaceThemeMeta.fromMiniAppThemeConfig(MiniAppThemeConfig config) {
    final safe = config.sanitized();
    final isDark = safe.colorScheme == MiniAppColorSchemePreference.dark;
    final resolved = MiniAppThemeResolver.resolve(
      config: safe,
      hostBrightness: isDark ? Brightness.dark : Brightness.light,
    );
    return GbSurfaceThemeMeta(
      themePreset: safe.preset.name,
      accentHex: toHexRgb(resolved.colors.primary),
      surfaceStyle: (safe.surfaceStyle ?? resolved.surfaceStyle).name,
      colorScheme: safe.colorScheme.name,
    );
  }

  /// Resolves optional passthrough metadata from [config] and/or [resolvedTheme].
  /// Returns `null` when both inputs are absent so legacy wire output stays identical.
  static GbSurfaceThemeMeta? resolve({
    MiniAppThemeConfig? config,
    MiniAppThemeData? resolvedTheme,
  }) {
    if (resolvedTheme != null) {
      return GbSurfaceThemeMeta.fromMiniAppTheme(resolvedTheme);
    }
    if (config != null) {
      return GbSurfaceThemeMeta.fromMiniAppThemeConfig(config);
    }
    return null;
  }

  /// Parses a serialized wire map back into [GbSurfaceThemeMeta], or `null` if empty/invalid.
  static GbSurfaceThemeMeta? fromMap(Object? raw) {
    if (raw is! Map) return null;
    final preset = raw['preset'] is String ? raw['preset'] as String : null;
    final accent =
        raw['accentHex'] is String ? raw['accentHex'] as String : null;
    final surface =
        raw['surfaceStyle'] is String ? raw['surfaceStyle'] as String : null;
    final scheme =
        raw['colorScheme'] is String ? raw['colorScheme'] as String : null;
    final hc = raw['highContrast'] is bool ? raw['highContrast'] as bool : null;
    final rm = raw['reduceMotion'] is bool ? raw['reduceMotion'] as bool : null;
    final meta = GbSurfaceThemeMeta(
      themePreset: preset,
      accentHex: accent,
      surfaceStyle: surface,
      colorScheme: scheme,
      highContrast: hc,
      reduceMotion: rm,
    );
    return meta.isEmpty ? null : meta;
  }

  /// Deterministic, compact wire map skipping all `null` fields.
  Map<String, Object> toMap() => {
        if (themePreset != null) 'preset': themePreset!,
        if (accentHex != null) 'accentHex': accentHex!.toUpperCase(),
        if (surfaceStyle != null) 'surfaceStyle': surfaceStyle!,
        if (colorScheme != null) 'colorScheme': colorScheme!,
        if (highContrast != null) 'highContrast': highContrast!,
        if (reduceMotion != null) 'reduceMotion': reduceMotion!,
      };

  Map<String, Object> toJson() => toMap();

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is GbSurfaceThemeMeta &&
          themePreset == other.themePreset &&
          accentHex?.toUpperCase() == other.accentHex?.toUpperCase() &&
          surfaceStyle == other.surfaceStyle &&
          colorScheme == other.colorScheme &&
          highContrast == other.highContrast &&
          reduceMotion == other.reduceMotion;

  @override
  int get hashCode => Object.hash(
        themePreset,
        accentHex?.toUpperCase(),
        surfaceStyle,
        colorScheme,
        highContrast,
        reduceMotion,
      );
}

enum GbElement {
  page,
  column,
  row,
  section,
  grid,
  hero,
  metric,
  text,
  label,
  symbol,
  button,
  toggle,
  slider,
  stepper,
  field,
  secureField,
  search,
  progress,
  spacer,
  divider,
  item,
  picker,
  code
}

enum GbInput { press, change, submit, refresh }

typedef GbHandler = void Function(Object? value);

/// Stable within a page; changing the control kind creates a new identity.
extension type const GbNodeId(String value) {}

final class GbElementNode {
  GbElementNode({
    required this.id,
    required this.kind,
    Map<String, Object> props = const {},
    List<GbElementNode> children = const [],
    Map<GbInput, GbHandler> handlers = const {},
  })  : props = Map.unmodifiable(props),
        children = List.unmodifiable(children),
        handlers = Map.unmodifiable(handlers);

  final GbNodeId id;
  final GbElement kind;
  final Map<String, Object> props;
  final List<GbElementNode> children;
  final Map<GbInput, GbHandler> handlers;

  bool accepts(GbInput event, Object? value) {
    if (props['disabled'] == true || !handlers.containsKey(event)) return false;
    if (event == GbInput.refresh) {
      return kind == GbElement.page && value == null;
    }
    if (event == GbInput.press) {
      return (kind == GbElement.button ||
              kind == GbElement.item ||
              (kind == GbElement.page && props['nativeBack'] == true)) &&
          value == null;
    }
    if (event == GbInput.submit &&
        kind != GbElement.field &&
        kind != GbElement.secureField &&
        kind != GbElement.search) {
      return false;
    }
    switch (kind) {
      case GbElement.toggle:
        return value is bool;
      case GbElement.field || GbElement.secureField || GbElement.search:
        return value is String && value.length <= 32768;
      case GbElement.picker:
        return value is int &&
            value >= 0 &&
            value < (props['options'] as List).length;
      case GbElement.stepper || GbElement.slider:
        if (value is! num || !value.isFinite) return false;
        final min = props['min'] as num;
        final max = props['max'] as num;
        final step = props['step'] as num?;
        if (value < min || value > max) return false;
        if (step == null) return true;
        final n = (value - min) / step;
        return n.isFinite && (n - n.roundToDouble()).abs() < 1e-6;
      default:
        return false;
    }
  }

  Map<String, Object> toWire() => {
        'id': id.value,
        'kind': kind.name,
        'props': props,
        'events': [for (final e in handlers.keys) e.name],
        'children': [for (final node in children) node.toWire()],
      };
}

/// Reject the entire scene on incompatibility. Never silently omit just
/// a permission prompt, a control, or an unrecognized script modifier.
final class GbSurfaceTree {
  GbSurfaceTree(this.root, {GbSurfaceThemeMeta? theme})
      : theme = (theme == null || theme.isEmpty) ? null : theme {
    if (this.theme != null) {
      final t = this.theme!;
      bool validToken(String? s) =>
          s == null || (s.isNotEmpty && s.length <= 64);
      if (!validToken(t.themePreset) ||
          !validToken(t.surfaceStyle) ||
          !validToken(t.colorScheme)) {
        throw const FormatException('invalid theme metadata');
      }
      if (t.accentHex != null && !_hexRgbRe.hasMatch(t.accentHex!)) {
        throw const FormatException('invalid theme accentHex');
      }
      if (t.colorScheme != null &&
          t.colorScheme != 'light' &&
          t.colorScheme != 'dark' &&
          t.colorScheme != 'system') {
        throw const FormatException('invalid theme colorScheme');
      }
    }
    var units = 0;
    void visit(GbElementNode node, int depth, bool enabled) {
      final key = node.id.value;
      if (key.isEmpty ||
          key.length > 768 ||
          nodes.containsKey(node.id) ||
          nodes.length >= 512 ||
          depth > 32) {
        throw const FormatException('invalid identity or oversized tree');
      }
      enabled = enabled && node.props['disabled'] != true;
      if (enabled && node.handlers.isNotEmpty) _enabled.add(node.id);
      nodes[node.id] = node;
      units += key.length;
      for (final p in node.props.entries) {
        final v = p.value;
        if (v is String) {
          units += v.length;
        } else if (v is List<String>) {
          for (final s in v) {
            units += s.length;
          }
        } else if (v is! bool && (v is! num || !v.isFinite)) {
          throw const FormatException('invalid value');
        }
      }
      if (units > 131072) throw const FormatException('scene too large');
      for (final child in node.children) {
        visit(child, depth + 1, enabled);
      }
    }

    visit(root, 0, true);
  }

  final GbElementNode root;
  final GbSurfaceThemeMeta? theme;
  final nodes = <GbNodeId, GbElementNode>{};
  final _enabled = <GbNodeId>{};

  String? get themePreset => theme?.themePreset;
  String? get accentHex => theme?.accentHex;
  String? get surfaceStyle => theme?.surfaceStyle;
  String? get colorScheme => theme?.colorScheme;
  bool? get highContrast => theme?.highContrast;
  bool? get reduceMotion => theme?.reduceMotion;

  /// Serializes the root node wire map, appending the optional `'theme'` block
  /// ONLY when [theme] is non-null and non-empty (zero extra keys for legacy callers).
  Map<String, Object> toWire() {
    final map = root.toWire();
    final themeMap = theme?.toMap();
    if (themeMap != null && themeMap.isNotEmpty) {
      map['theme'] = themeMap;
    }
    return map;
  }

  Map<String, Object> toMap() => toWire();

  Map<String, Object> toJson() => toWire();

  bool dispatch(GbNodeId id, GbInput event, Object? value) {
    final node = nodes[id];
    if (node == null || !_enabled.contains(id) || !node.accepts(event, value)) {
      return false;
    }
    node.handlers[event]!(value);
    return true;
  }
}

/// Isolated per mounted host. Samples from a replaced page, disabled action,
/// duplicate packets and old buttons must not reach the new closure table.
final class GbSurfaceSession {
  GbSurfaceSession(this.token);
  final int token;
  int _revision = 0;
  int _sequence = 0;
  GbSurfaceTree? _current;
  bool _closed = false;
  int get revision => _revision;
  int get acknowledged => _sequence;

  void update(GbSurfaceTree tree, {bool changed = true}) {
    if (_closed) return;
    _current = tree;
    if (changed) _revision++;
  }

  void close() {
    _closed = true;
    _current = null;
  }

  bool receive(Object? wire) {
    final tree = _current;
    if (_closed ||
        tree == null ||
        wire is! Map ||
        wire['version'] != gbSurfaceVersion ||
        wire['token'] != token ||
        wire['revision'] != _revision ||
        wire['id'] is! String) {
      return false;
    }
    final seq = wire['seq'];
    if (seq is! int || seq <= _sequence) return false;
    final input =
        GbInput.values.where((e) => e.name == wire['event']).firstOrNull;
    if (input == null) return false;
    final id = GbNodeId(wire['id'] as String);
    final val = wire['value'];
    if (!tree.dispatch(id, input, val)) return false;
    _sequence = seq;
    return true;
  }
}
