import 'package:flutter/widgets.dart';

/// References to Apple's two visual treatments, not OS or shader versions.
enum AndroidGlassProfile { ios26, ios27 }

/// Android-specific appearance preferences, independent of the shared lens
/// strength. Values are percentages quantized to 1% for persistence.
@immutable
class AndroidGlassTuning {
  const AndroidGlassTuning._({
    this.profile = AndroidGlassProfile.ios27,
    this.classicTinted = false,
    this.tint = 0.5,
    this.diffusion = 0.5,
    this.highlights = 0.5,
  });

  static const defaults = AndroidGlassTuning._();
  final AndroidGlassProfile profile;
  final bool classicTinted;
  final double tint;
  final double diffusion;
  final double highlights;

  // Keep the two tint controls independent across style changes. This user
  // preference is distinct from the component's Regular/Clear material role.
  double get effectiveTint =>
      profile == AndroidGlassProfile.ios26 ? (classicTinted ? 1.0 : 0.0) : tint;

  static double _read(Object? raw, double fallback) {
    if (raw is! num || !raw.isFinite) return fallback;
    return (raw.clamp(0.0, 1.0) * 100).round() / 100;
  }

  AndroidGlassTuning copyWith({
    AndroidGlassProfile? profile,
    bool? classicTinted,
    double? tint,
    double? diffusion,
    double? highlights,
  }) =>
      AndroidGlassTuning._(
        profile: profile ?? this.profile,
        classicTinted: classicTinted ?? this.classicTinted,
        tint: _read(tint, this.tint),
        diffusion: _read(diffusion, this.diffusion),
        highlights: _read(highlights, this.highlights),
      );

  /// A partial import should never erase an unrelated local adjustment.
  AndroidGlassTuning merge(Object? raw) {
    if (raw is! Map) return this;
    return AndroidGlassTuning._(
      profile: AndroidGlassProfile.values.firstWhere(
        (p) => p.name == raw['profile'],
        orElse: () => profile,
      ),
      classicTinted: raw['classicTinted'] is bool ? raw['classicTinted'] as bool : classicTinted,
      tint: _read(raw['tint'], tint),
      diffusion: _read(raw['diffusion'], diffusion),
      highlights: _read(raw['highlights'], highlights),
    );
  }

  Map<String, Object> toJson() => {
        'profile': profile.name,
        'classicTinted': classicTinted,
        'tint': tint,
        'diffusion': diffusion,
        'highlights': highlights,
      };

  @override
  bool operator ==(Object other) =>
      other is AndroidGlassTuning &&
      other.profile == profile &&
      other.classicTinted == classicTinted &&
      other.tint == tint &&
      other.diffusion == diffusion &&
      other.highlights == highlights;

  @override
  int get hashCode => Object.hash(profile, classicTinted, tint, diffusion, highlights);
}

/// Only Kyant render endpoints subscribe; tuning does not invalidate themes,
/// the app shell, the Apple platform views or the web implementation.
class AndroidGlassTuningScope extends InheritedWidget {
  const AndroidGlassTuningScope({
    super.key,
    required this.value,
    required super.child,
  });

  final AndroidGlassTuning value;

  static AndroidGlassTuning of(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<AndroidGlassTuningScope>()?.value ??
      AndroidGlassTuning.defaults;

  @override
  bool updateShouldNotify(AndroidGlassTuningScope oldWidget) => value != oldWidget.value;
}
