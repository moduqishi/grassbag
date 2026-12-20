import 'dart:math' as math;

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../theme/grassbag_glass.dart';
import '../theme/grassbag_ios27_primitives.dart';
import '../theme/grassbag_theme.dart';
import '../ui/common/preview_webview_pane.dart';
import 'gb_rich_components.dart';
import 'mini_app_floating_capsule.dart';
import 'mini_app_theme.dart';
import 'ui_backend.dart';

/// Strict Apple iOS Human Interface Guidelines (HIG) Light & Dark system color palette.
///
/// Every color value matches official UIKit `UIColor` / SwiftUI `Color` dynamic definitions
/// across Light and Dark appearances for 1:1 visual parity with iOS Scripting apps.
abstract final class ScriptingHigPalette {
  // System chromatic colors
  static Color blue({required bool isDark}) =>
      isDark ? const Color(0xFF0A84FF) : const Color(0xFF007AFF);
  static Color brown({required bool isDark}) =>
      isDark ? const Color(0xFFAC8E68) : const Color(0xFFA2845E);
  static Color cyan({required bool isDark}) =>
      isDark ? const Color(0xFF64D2FF) : const Color(0xFF32ADE6);
  static Color green({required bool isDark}) =>
      isDark ? const Color(0xFF30D158) : const Color(0xFF34C759);
  static Color indigo({required bool isDark}) =>
      isDark ? const Color(0xFF5E5CE6) : const Color(0xFF5856D6);
  static Color mint({required bool isDark}) =>
      isDark ? const Color(0xFF63E6E2) : const Color(0xFF00C7BE);
  static Color orange({required bool isDark}) =>
      isDark ? const Color(0xFFFF9F0A) : const Color(0xFFFF9500);
  static Color pink({required bool isDark}) =>
      isDark ? const Color(0xFFFF375F) : const Color(0xFFFF2D55);
  static Color purple({required bool isDark}) =>
      isDark ? const Color(0xFFBF5AF2) : const Color(0xFFAF52DE);
  static Color red({required bool isDark}) =>
      isDark ? const Color(0xFFFF453A) : const Color(0xFFFF3B30);
  static Color teal({required bool isDark}) =>
      isDark ? const Color(0xFF40C8E0) : const Color(0xFF30B0C7);
  static Color yellow({required bool isDark}) =>
      isDark ? const Color(0xFFFFD60A) : const Color(0xFFFFCC00);

  // System grays
  static Color gray({required bool isDark}) => const Color(0xFF8E8E93);
  static Color gray2({required bool isDark}) =>
      isDark ? const Color(0xFF636366) : const Color(0xFFAEAEB2);
  static Color gray3({required bool isDark}) =>
      isDark ? const Color(0xFF48484A) : const Color(0xFFC7C7CC);
  static Color gray4({required bool isDark}) =>
      isDark ? const Color(0xFF3A3A3C) : const Color(0xFFD1D1D6);
  static Color gray5({required bool isDark}) =>
      isDark ? const Color(0xFF2C2C2E) : const Color(0xFFE5E5EA);
  static Color gray6({required bool isDark}) =>
      isDark ? const Color(0xFF1C1C1E) : const Color(0xFFF2F2F7);

  // Semantic label hierarchy
  static Color label({required bool isDark}) =>
      isDark ? const Color(0xFFFFFFFF) : const Color(0xFF000000);
  static Color secondaryLabel({required bool isDark}) =>
      isDark ? const Color(0x99EBEBF5) : const Color(0x993C3C43);
  static Color tertiaryLabel({required bool isDark}) =>
      isDark ? const Color(0x4DEBEBF5) : const Color(0x4D3C3C43);
  static Color quaternaryLabel({required bool isDark}) =>
      isDark ? const Color(0x2EEBEBF5) : const Color(0x2E3C3C43);
  static Color placeholderText({required bool isDark}) =>
      tertiaryLabel(isDark: isDark);
  static Color link({required bool isDark}) => blue(isDark: isDark);

  // System backgrounds
  static Color systemBackground({required bool isDark}) =>
      isDark ? const Color(0xFF000000) : const Color(0xFFFFFFFF);
  static Color secondarySystemBackground({required bool isDark}) =>
      isDark ? const Color(0xFF1C1C1E) : const Color(0xFFF2F2F7);
  static Color tertiarySystemBackground({required bool isDark}) =>
      isDark ? const Color(0xFF2C2C2E) : const Color(0xFFFFFFFF);

  // Grouped backgrounds
  static Color systemGroupedBackground({required bool isDark}) =>
      isDark ? const Color(0xFF000000) : const Color(0xFFF2F2F7);
  static Color secondarySystemGroupedBackground({required bool isDark}) =>
      isDark ? const Color(0xFF1C1C1E) : const Color(0xFFFFFFFF);
  static Color tertiarySystemGroupedBackground({required bool isDark}) =>
      isDark ? const Color(0xFF2C2C2E) : const Color(0xFFF2F2F7);

  // Separators
  static Color separator({required bool isDark}) =>
      isDark ? const Color(0x99545458) : const Color(0x4A3C3C43);
  static Color opaqueSeparator({required bool isDark}) =>
      isDark ? const Color(0xFF38383A) : const Color(0xFFC6C6C8);

  // System fills
  static Color systemFill({required bool isDark}) =>
      isDark ? const Color(0x5C787880) : const Color(0x33787880);
  static Color secondarySystemFill({required bool isDark}) =>
      isDark ? const Color(0x52787880) : const Color(0x29787880);
  static Color tertiarySystemFill({required bool isDark}) =>
      isDark ? const Color(0x3D767680) : const Color(0x1F767680);
  static Color quaternarySystemFill({required bool isDark}) =>
      isDark ? const Color(0x2E767680) : const Color(0x14747480);

  /// Resolves an Apple HIG / SwiftUI / UIKit semantic color name into its exact
  /// Light or Dark [Color]. Returns `null` if [rawName] is not a named HIG color.
  static Color? resolve(String rawName, {required bool isDark}) {
    final exact = rawName.trim().toLowerCase();
    if (exact.isEmpty) return null;
    switch (exact) {
      case 'label' || 'primary':
        return label(isDark: isDark);
      case 'secondarylabel' || 'secondary':
        return secondaryLabel(isDark: isDark);
      case 'tertiarylabel' || 'tertiary' || 'muted':
        return tertiaryLabel(isDark: isDark);
      case 'quaternarylabel' || 'quaternary':
        return quaternaryLabel(isDark: isDark);
      case 'placeholdertext':
        return placeholderText(isDark: isDark);
      case 'link':
        return link(isDark: isDark);
      case 'systembackground' || 'background':
        return systemBackground(isDark: isDark);
      case 'secondarysystembackground':
        return secondarySystemBackground(isDark: isDark);
      case 'tertiarysystembackground':
        return tertiarySystemBackground(isDark: isDark);
      case 'systemgroupedbackground' || 'groupedbackground':
        return systemGroupedBackground(isDark: isDark);
      case 'secondarysystemgroupedbackground':
        return secondarySystemGroupedBackground(isDark: isDark);
      case 'tertiarysystemgroupedbackground':
        return tertiarySystemGroupedBackground(isDark: isDark);
      case 'separator':
        return separator(isDark: isDark);
      case 'opaqueseparator':
        return opaqueSeparator(isDark: isDark);
      case 'systemfill' || 'fill':
        return systemFill(isDark: isDark);
      case 'secondarysystemfill':
        return secondarySystemFill(isDark: isDark);
      case 'tertiarysystemfill':
        return tertiarySystemFill(isDark: isDark);
      case 'quaternarysystemfill':
        return quaternarySystemFill(isDark: isDark);
    }
    final base = exact.startsWith('system') ? exact.substring(6) : exact;
    return switch (base) {
      'blue' => blue(isDark: isDark),
      'brown' => brown(isDark: isDark),
      'cyan' => cyan(isDark: isDark),
      'green' || 'ok' || 'good' || 'success' => green(isDark: isDark),
      'indigo' => indigo(isDark: isDark),
      'mint' => mint(isDark: isDark),
      'orange' || 'warn' || 'warning' => orange(isDark: isDark),
      'pink' || 'rose' => pink(isDark: isDark),
      'purple' => purple(isDark: isDark),
      'red' || 'bad' || 'error' || 'danger' || 'destructive' => red(isDark: isDark),
      'teal' => teal(isDark: isDark),
      'yellow' => yellow(isDark: isDark),
      'gray' || 'grey' => gray(isDark: isDark),
      'gray2' || 'grey2' => gray2(isDark: isDark),
      'gray3' || 'grey3' => gray3(isDark: isDark),
      'gray4' || 'grey4' => gray4(isDark: isDark),
      'gray5' || 'grey5' => gray5(isDark: isDark),
      'gray6' || 'grey6' => gray6(isDark: isDark),
      'white' => Colors.white,
      'black' => Colors.black,
      'clear' || 'transparent' => Colors.transparent,
      _ => null,
    };
  }
}

const Map<String, IconData> _kSfSymbolMap = <String, IconData>{
  '1.circle': CupertinoIcons.number_circle_fill,
  '2.circle': CupertinoIcons.number_circle_fill,
  'add': CupertinoIcons.plus_circle_fill,
  'ai': CupertinoIcons.sparkles,
  'airplane': CupertinoIcons.airplane,
  'airpods': CupertinoIcons.headphones,
  'airpodsmax': CupertinoIcons.headphones,
  'airpodspro': CupertinoIcons.headphones,
  'alarm': CupertinoIcons.alarm,
  'alarm.fill': CupertinoIcons.alarm_fill,
  'alt': CupertinoIcons.alt,
  'analytics': CupertinoIcons.chart_bar_alt_fill,
  'ant': CupertinoIcons.ant,
  'ant.circle': CupertinoIcons.ant_circle,
  'ant.circle.fill': CupertinoIcons.ant_circle_fill,
  'ant.fill': CupertinoIcons.ant_fill,
  'antenna.radiowaves.left.and.right': CupertinoIcons.antenna_radiowaves_left_right,
  'antenna.radiowaves.left.right': CupertinoIcons.antenna_radiowaves_left_right,
  'app': CupertinoIcons.app,
  'app.badge': CupertinoIcons.app_badge,
  'app.badge.fill': CupertinoIcons.app_badge_fill,
  'app.fill': CupertinoIcons.app_fill,
  'applewatch': CupertinoIcons.clock_fill,
  'apps': CupertinoIcons.square_grid_2x2_fill,
  'aqi.medium': CupertinoIcons.wind,
  'archivebox': CupertinoIcons.archivebox,
  'archivebox.fill': CupertinoIcons.archivebox_fill,
  'arrow.3.trianglepath': CupertinoIcons.arrow_3_trianglepath,
  'arrow.branch': CupertinoIcons.arrow_branch,
  'arrow.clockwise': CupertinoIcons.arrow_clockwise,
  'arrow.clockwise.circle': CupertinoIcons.arrow_clockwise_circle,
  'arrow.clockwise.circle.fill': CupertinoIcons.arrow_clockwise_circle_fill,
  'arrow.counterclockwise': CupertinoIcons.arrow_counterclockwise,
  'arrow.counterclockwise.circle': CupertinoIcons.arrow_counterclockwise_circle,
  'arrow.counterclockwise.circle.fill': CupertinoIcons.arrow_counterclockwise_circle_fill,
  'arrow.down': CupertinoIcons.arrow_down,
  'arrow.down.circle': CupertinoIcons.arrow_down_circle,
  'arrow.down.circle.fill': CupertinoIcons.arrow_down_circle_fill,
  'arrow.down.doc': CupertinoIcons.arrow_down_doc,
  'arrow.down.doc.fill': CupertinoIcons.arrow_down_doc_fill,
  'arrow.down.left': CupertinoIcons.arrow_down_left,
  'arrow.down.left.circle': CupertinoIcons.arrow_down_left_circle,
  'arrow.down.left.circle.fill': CupertinoIcons.arrow_down_left_circle_fill,
  'arrow.down.left.square': CupertinoIcons.arrow_down_left_square,
  'arrow.down.left.square.fill': CupertinoIcons.arrow_down_left_square_fill,
  'arrow.down.right': CupertinoIcons.arrow_down_right,
  'arrow.down.right.arrow.up.left': CupertinoIcons.arrow_down_right_arrow_up_left,
  'arrow.down.right.circle': CupertinoIcons.arrow_down_right_circle,
  'arrow.down.right.circle.fill': CupertinoIcons.arrow_down_right_circle_fill,
  'arrow.down.right.square': CupertinoIcons.arrow_down_right_square,
  'arrow.down.right.square.fill': CupertinoIcons.arrow_down_right_square_fill,
  'arrow.down.square': CupertinoIcons.arrow_down_square,
  'arrow.down.square.fill': CupertinoIcons.arrow_down_square_fill,
  'arrow.down.to.line': CupertinoIcons.arrow_down_to_line,
  'arrow.down.to.line.alt': CupertinoIcons.arrow_down_to_line_alt,
  'arrow.left': CupertinoIcons.arrow_left,
  'arrow.left.circle': CupertinoIcons.arrow_left_circle,
  'arrow.left.circle.fill': CupertinoIcons.arrow_left_circle_fill,
  'arrow.left.right': CupertinoIcons.arrow_left_right,
  'arrow.left.right.circle': CupertinoIcons.arrow_left_right_circle,
  'arrow.left.right.circle.fill': CupertinoIcons.arrow_left_right_circle_fill,
  'arrow.left.right.square': CupertinoIcons.arrow_left_right_square,
  'arrow.left.right.square.fill': CupertinoIcons.arrow_left_right_square_fill,
  'arrow.left.square': CupertinoIcons.arrow_left_square,
  'arrow.left.square.fill': CupertinoIcons.arrow_left_square_fill,
  'arrow.left.to.line': CupertinoIcons.arrow_left_to_line,
  'arrow.left.to.line.alt': CupertinoIcons.arrow_left_to_line_alt,
  'arrow.merge': CupertinoIcons.arrow_merge,
  'arrow.right': CupertinoIcons.arrow_right,
  'arrow.right.arrow.left': CupertinoIcons.arrow_right_arrow_left,
  'arrow.right.arrow.left.circle': CupertinoIcons.arrow_right_arrow_left_circle,
  'arrow.right.arrow.left.circle.fill': CupertinoIcons.arrow_right_arrow_left_circle_fill,
  'arrow.right.arrow.left.square': CupertinoIcons.arrow_right_arrow_left_square,
  'arrow.right.arrow.left.square.fill': CupertinoIcons.arrow_right_arrow_left_square_fill,
  'arrow.right.circle': CupertinoIcons.arrow_right_circle,
  'arrow.right.circle.fill': CupertinoIcons.arrow_right_circle_fill,
  'arrow.right.square': CupertinoIcons.arrow_right_square,
  'arrow.right.square.fill': CupertinoIcons.arrow_right_square_fill,
  'arrow.right.to.line': CupertinoIcons.arrow_right_to_line,
  'arrow.right.to.line.alt': CupertinoIcons.arrow_right_to_line_alt,
  'arrow.swap': CupertinoIcons.arrow_swap,
  'arrow.triangle.2.circlepath': CupertinoIcons.arrow_2_circlepath,
  'arrow.triangle.2.circlepath.circle': CupertinoIcons.arrow_2_circlepath_circle,
  'arrow.triangle.2.circlepath.circle.fill': CupertinoIcons.arrow_2_circlepath_circle_fill,
  'arrow.triangle.2.squarepath': CupertinoIcons.arrow_2_squarepath,
  'arrow.triangle.branch': CupertinoIcons.arrow_branch,
  'arrow.triangle.merge': CupertinoIcons.arrow_merge,
  'arrow.triangle.pull': CupertinoIcons.arrow_branch,
  'arrow.triangle.swap': CupertinoIcons.arrow_swap,
  'arrow.turn.down.left': CupertinoIcons.arrow_turn_down_left,
  'arrow.turn.down.right': CupertinoIcons.arrow_turn_down_right,
  'arrow.turn.left.down': CupertinoIcons.arrow_turn_left_down,
  'arrow.turn.left.up': CupertinoIcons.arrow_turn_left_up,
  'arrow.turn.right.down': CupertinoIcons.arrow_turn_right_down,
  'arrow.turn.right.up': CupertinoIcons.arrow_turn_right_up,
  'arrow.turn.up.left': CupertinoIcons.arrow_turn_up_left,
  'arrow.turn.up.right': CupertinoIcons.arrow_turn_up_right,
  'arrow.up': CupertinoIcons.arrow_up,
  'arrow.up.arrow.down': CupertinoIcons.arrow_up_arrow_down,
  'arrow.up.arrow.down.circle': CupertinoIcons.arrow_up_arrow_down_circle,
  'arrow.up.arrow.down.circle.fill': CupertinoIcons.arrow_up_arrow_down_circle_fill,
  'arrow.up.arrow.down.square': CupertinoIcons.arrow_up_arrow_down_square,
  'arrow.up.arrow.down.square.fill': CupertinoIcons.arrow_up_arrow_down_square_fill,
  'arrow.up.bin': CupertinoIcons.arrow_up_bin,
  'arrow.up.bin.fill': CupertinoIcons.arrow_up_bin_fill,
  'arrow.up.circle': CupertinoIcons.arrow_up_circle,
  'arrow.up.circle.fill': CupertinoIcons.arrow_up_circle_fill,
  'arrow.up.doc': CupertinoIcons.arrow_up_doc,
  'arrow.up.doc.fill': CupertinoIcons.arrow_up_doc_fill,
  'arrow.up.down': CupertinoIcons.arrow_up_down,
  'arrow.up.down.circle': CupertinoIcons.arrow_up_down_circle,
  'arrow.up.down.circle.fill': CupertinoIcons.arrow_up_down_circle_fill,
  'arrow.up.down.square': CupertinoIcons.arrow_up_down_square,
  'arrow.up.down.square.fill': CupertinoIcons.arrow_up_down_square_fill,
  'arrow.up.forward.app': CupertinoIcons.arrow_up_right_square,
  'arrow.up.left': CupertinoIcons.arrow_up_left,
  'arrow.up.left.and.arrow.down.right': CupertinoIcons.arrow_up_left_arrow_down_right,
  'arrow.up.left.arrow.down.right': CupertinoIcons.arrow_up_left_arrow_down_right,
  'arrow.up.left.circle': CupertinoIcons.arrow_up_left_circle,
  'arrow.up.left.circle.fill': CupertinoIcons.arrow_up_left_circle_fill,
  'arrow.up.left.square': CupertinoIcons.arrow_up_left_square,
  'arrow.up.left.square.fill': CupertinoIcons.arrow_up_left_square_fill,
  'arrow.up.right': CupertinoIcons.arrow_up_right,
  'arrow.up.right.circle': CupertinoIcons.arrow_up_right_circle,
  'arrow.up.right.circle.fill': CupertinoIcons.arrow_up_right_circle_fill,
  'arrow.up.right.diamond': CupertinoIcons.arrow_up_right_diamond,
  'arrow.up.right.diamond.fill': CupertinoIcons.arrow_up_right_diamond_fill,
  'arrow.up.right.square': CupertinoIcons.arrow_up_right_square,
  'arrow.up.right.square.fill': CupertinoIcons.arrow_up_right_square_fill,
  'arrow.up.square': CupertinoIcons.arrow_up_square,
  'arrow.up.square.fill': CupertinoIcons.arrow_up_square_fill,
  'arrow.up.to.line': CupertinoIcons.arrow_up_to_line,
  'arrow.up.to.line.alt': CupertinoIcons.arrow_up_to_line_alt,
  'arrow.uturn.backward': CupertinoIcons.arrow_counterclockwise,
  'arrow.uturn.down': CupertinoIcons.arrow_uturn_down,
  'arrow.uturn.down.circle': CupertinoIcons.arrow_uturn_down_circle,
  'arrow.uturn.down.circle.fill': CupertinoIcons.arrow_uturn_down_circle_fill,
  'arrow.uturn.down.square': CupertinoIcons.arrow_uturn_down_square,
  'arrow.uturn.down.square.fill': CupertinoIcons.arrow_uturn_down_square_fill,
  'arrow.uturn.left': CupertinoIcons.arrow_uturn_left,
  'arrow.uturn.left.circle': CupertinoIcons.arrow_uturn_left_circle,
  'arrow.uturn.left.circle.fill': CupertinoIcons.arrow_uturn_left_circle_fill,
  'arrow.uturn.left.square': CupertinoIcons.arrow_uturn_left_square,
  'arrow.uturn.left.square.fill': CupertinoIcons.arrow_uturn_left_square_fill,
  'arrow.uturn.right': CupertinoIcons.arrow_uturn_right,
  'arrow.uturn.right.circle': CupertinoIcons.arrow_uturn_right_circle,
  'arrow.uturn.right.circle.fill': CupertinoIcons.arrow_uturn_right_circle_fill,
  'arrow.uturn.right.square': CupertinoIcons.arrow_uturn_right_square,
  'arrow.uturn.right.square.fill': CupertinoIcons.arrow_uturn_right_square_fill,
  'arrow.uturn.up': CupertinoIcons.arrow_uturn_up,
  'arrow.uturn.up.circle': CupertinoIcons.arrow_uturn_up_circle,
  'arrow.uturn.up.circle.fill': CupertinoIcons.arrow_uturn_up_circle_fill,
  'arrow.uturn.up.square': CupertinoIcons.arrow_uturn_up_square,
  'arrow.uturn.up.square.fill': CupertinoIcons.arrow_uturn_up_square_fill,
  'arrowshape.turn.up.left': CupertinoIcons.arrowshape_turn_up_left,
  'arrowshape.turn.up.left.2': CupertinoIcons.arrowshape_turn_up_left_2,
  'arrowshape.turn.up.left.2.fill': CupertinoIcons.arrowshape_turn_up_left_2_fill,
  'arrowshape.turn.up.left.circle': CupertinoIcons.arrowshape_turn_up_left_circle,
  'arrowshape.turn.up.left.circle.fill': CupertinoIcons.arrowshape_turn_up_left_circle_fill,
  'arrowshape.turn.up.left.fill': CupertinoIcons.arrowshape_turn_up_left_fill,
  'arrowshape.turn.up.right': CupertinoIcons.arrowshape_turn_up_right,
  'arrowshape.turn.up.right.circle': CupertinoIcons.arrowshape_turn_up_right_circle,
  'arrowshape.turn.up.right.circle.fill': CupertinoIcons.arrowshape_turn_up_right_circle_fill,
  'arrowshape.turn.up.right.fill': CupertinoIcons.arrowshape_turn_up_right_fill,
  'arrowtriangle.down': CupertinoIcons.arrowtriangle_down,
  'arrowtriangle.down.circle': CupertinoIcons.arrowtriangle_down_circle,
  'arrowtriangle.down.circle.fill': CupertinoIcons.arrowtriangle_down_circle_fill,
  'arrowtriangle.down.fill': CupertinoIcons.arrowtriangle_down_fill,
  'arrowtriangle.down.square': CupertinoIcons.arrowtriangle_down_square,
  'arrowtriangle.down.square.fill': CupertinoIcons.arrowtriangle_down_square_fill,
  'arrowtriangle.left': CupertinoIcons.arrowtriangle_left,
  'arrowtriangle.left.circle': CupertinoIcons.arrowtriangle_left_circle,
  'arrowtriangle.left.circle.fill': CupertinoIcons.arrowtriangle_left_circle_fill,
  'arrowtriangle.left.fill': CupertinoIcons.arrowtriangle_left_fill,
  'arrowtriangle.left.square': CupertinoIcons.arrowtriangle_left_square,
  'arrowtriangle.left.square.fill': CupertinoIcons.arrowtriangle_left_square_fill,
  'arrowtriangle.right': CupertinoIcons.arrowtriangle_right,
  'arrowtriangle.right.circle': CupertinoIcons.arrowtriangle_right_circle,
  'arrowtriangle.right.circle.fill': CupertinoIcons.arrowtriangle_right_circle_fill,
  'arrowtriangle.right.fill': CupertinoIcons.arrowtriangle_right_fill,
  'arrowtriangle.right.square': CupertinoIcons.arrowtriangle_right_square,
  'arrowtriangle.right.square.fill': CupertinoIcons.arrowtriangle_right_square_fill,
  'arrowtriangle.up': CupertinoIcons.arrowtriangle_up,
  'arrowtriangle.up.circle': CupertinoIcons.arrowtriangle_up_circle,
  'arrowtriangle.up.circle.fill': CupertinoIcons.arrowtriangle_up_circle_fill,
  'arrowtriangle.up.fill': CupertinoIcons.arrowtriangle_up_fill,
  'arrowtriangle.up.square': CupertinoIcons.arrowtriangle_up_square,
  'arrowtriangle.up.square.fill': CupertinoIcons.arrowtriangle_up_square_fill,
  'asterisk.circle': CupertinoIcons.asterisk_circle,
  'asterisk.circle.fill': CupertinoIcons.asterisk_circle_fill,
  'at': CupertinoIcons.at,
  'at.badge.minus': CupertinoIcons.at_badge_minus,
  'at.badge.plus': CupertinoIcons.at_badge_plus,
  'at.circle': CupertinoIcons.at_circle,
  'at.circle.fill': CupertinoIcons.at_circle_fill,
  'audio': CupertinoIcons.speaker_2_fill,
  'backward': CupertinoIcons.backward,
  'backward.end': CupertinoIcons.backward_end,
  'backward.end.alt': CupertinoIcons.backward_end_alt,
  'backward.end.alt.fill': CupertinoIcons.backward_end_alt_fill,
  'backward.end.fill': CupertinoIcons.backward_end_fill,
  'backward.fill': CupertinoIcons.backward_fill,
  'badge.plus.radiowaves.right': CupertinoIcons.badge_plus_radiowaves_right,
  'bag': CupertinoIcons.bag,
  'bag.badge.minus': CupertinoIcons.bag_badge_minus,
  'bag.badge.plus': CupertinoIcons.bag_badge_plus,
  'bag.fill': CupertinoIcons.bag_fill,
  'bag.fill.badge.minus': CupertinoIcons.bag_fill_badge_minus,
  'bag.fill.badge.plus': CupertinoIcons.bag_fill_badge_plus,
  'bandage': CupertinoIcons.bandage,
  'bandage.fill': CupertinoIcons.bandage_fill,
  'banknote': CupertinoIcons.money_dollar_circle_fill,
  'banknote.fill': CupertinoIcons.money_dollar_circle_fill,
  'barcode': CupertinoIcons.barcode,
  'barcode.viewfinder': CupertinoIcons.barcode_viewfinder,
  'bars': CupertinoIcons.bars,
  'battery': CupertinoIcons.battery_full,
  'battery.0': CupertinoIcons.battery_0,
  'battery.100': CupertinoIcons.battery_100,
  'battery.100percent': CupertinoIcons.battery_100,
  'battery.25': CupertinoIcons.battery_25,
  'battery.25percent': CupertinoIcons.battery_25,
  'battery.50': CupertinoIcons.battery_75_percent,
  'battery.50percent': CupertinoIcons.battery_75_percent,
  'battery.75': CupertinoIcons.battery_75_percent,
  'battery.75percent': CupertinoIcons.battery_75_percent,
  'bed.double': CupertinoIcons.bed_double,
  'bed.double.fill': CupertinoIcons.bed_double_fill,
  'bell': CupertinoIcons.bell_fill,
  'bell.badge': CupertinoIcons.bell_fill,
  'bell.badge.fill': CupertinoIcons.bell_fill,
  'bell.circle': CupertinoIcons.bell_circle,
  'bell.circle.fill': CupertinoIcons.bell_circle_fill,
  'bell.fill': CupertinoIcons.bell_fill,
  'bell.slash': CupertinoIcons.bell_slash,
  'bell.slash.fill': CupertinoIcons.bell_slash_fill,
  'bin.xmark': CupertinoIcons.bin_xmark,
  'bin.xmark.fill': CupertinoIcons.bin_xmark_fill,
  'bitcoin': CupertinoIcons.bitcoin,
  'bitcoin.circle': CupertinoIcons.bitcoin_circle,
  'bitcoin.circle.fill': CupertinoIcons.bitcoin_circle_fill,
  'bold': CupertinoIcons.bold,
  'bold.italic.underline': CupertinoIcons.bold_italic_underline,
  'bold.underline': CupertinoIcons.bold_underline,
  'bolt': CupertinoIcons.bolt_fill,
  'bolt.badge.a': CupertinoIcons.bolt_badge_a,
  'bolt.badge.a.fill': CupertinoIcons.bolt_badge_a_fill,
  'bolt.circle': CupertinoIcons.bolt_circle,
  'bolt.circle.fill': CupertinoIcons.bolt_circle_fill,
  'bolt.fill': CupertinoIcons.bolt_fill,
  'bolt.horizontal': CupertinoIcons.bolt_horizontal,
  'bolt.horizontal.circle': CupertinoIcons.bolt_horizontal_circle,
  'bolt.horizontal.circle.fill': CupertinoIcons.bolt_horizontal_circle_fill,
  'bolt.horizontal.fill': CupertinoIcons.bolt_horizontal_fill,
  'bolt.slash': CupertinoIcons.bolt_slash,
  'bolt.slash.fill': CupertinoIcons.bolt_slash_fill,
  'book': CupertinoIcons.book,
  'book.circle': CupertinoIcons.book_circle,
  'book.circle.fill': CupertinoIcons.book_circle_fill,
  'book.fill': CupertinoIcons.book_fill,
  'bookmark': CupertinoIcons.bookmark,
  'bookmark.fill': CupertinoIcons.bookmark_fill,
  'books.vertical': CupertinoIcons.book_fill,
  'books.vertical.fill': CupertinoIcons.book_fill,
  'brain': CupertinoIcons.lightbulb_fill,
  'brain.head.profile': CupertinoIcons.lightbulb_fill,
  'briefcase': CupertinoIcons.briefcase,
  'briefcase.fill': CupertinoIcons.briefcase_fill,
  'bubble.left': CupertinoIcons.chat_bubble,
  'bubble.left.and.bubble.right': CupertinoIcons.chat_bubble_2,
  'bubble.left.and.bubble.right.fill': CupertinoIcons.chat_bubble_2_fill,
  'bubble.left.bubble.right': CupertinoIcons.bubble_left_bubble_right,
  'bubble.left.bubble.right.fill': CupertinoIcons.bubble_left_bubble_right_fill,
  'bubble.left.fill': CupertinoIcons.chat_bubble_fill,
  'bubble.middle.bottom': CupertinoIcons.bubble_middle_bottom,
  'bubble.middle.bottom.fill': CupertinoIcons.bubble_middle_bottom_fill,
  'bubble.middle.top': CupertinoIcons.bubble_middle_top,
  'bubble.middle.top.fill': CupertinoIcons.bubble_middle_top_fill,
  'bubble.right': CupertinoIcons.bubble_right,
  'bubble.right.fill': CupertinoIcons.bubble_right_fill,
  'building.2.crop.circle': CupertinoIcons.building_2_fill,
  'building.2.fill': CupertinoIcons.building_2_fill,
  'burn': CupertinoIcons.burn,
  'burst': CupertinoIcons.burst,
  'burst.fill': CupertinoIcons.burst_fill,
  'calendar': CupertinoIcons.calendar,
  'calendar.badge.clock': CupertinoIcons.calendar_badge_plus,
  'calendar.badge.minus': CupertinoIcons.calendar_badge_minus,
  'calendar.badge.plus': CupertinoIcons.calendar_badge_plus,
  'calendar.circle': CupertinoIcons.calendar_circle,
  'calendar.circle.fill': CupertinoIcons.calendar_circle_fill,
  'calendar.today': CupertinoIcons.calendar_today,
  'camera': CupertinoIcons.camera,
  'camera.circle': CupertinoIcons.camera_circle,
  'camera.circle.fill': CupertinoIcons.camera_circle_fill,
  'camera.fill': CupertinoIcons.camera_fill,
  'camera.on.rectangle': CupertinoIcons.camera_on_rectangle,
  'camera.on.rectangle.fill': CupertinoIcons.camera_on_rectangle_fill,
  'camera.rotate': CupertinoIcons.camera_rotate,
  'camera.rotate.fill': CupertinoIcons.camera_rotate_fill,
  'camera.viewfinder': CupertinoIcons.camera_viewfinder,
  'capslock': CupertinoIcons.capslock,
  'capslock.fill': CupertinoIcons.capslock_fill,
  'capsule': CupertinoIcons.capsule,
  'capsule.fill': CupertinoIcons.capsule_fill,
  'captions.bubble': CupertinoIcons.captions_bubble,
  'captions.bubble.fill': CupertinoIcons.captions_bubble_fill,
  'car': CupertinoIcons.car_detailed,
  'car.fill': CupertinoIcons.car_detailed,
  'cart': CupertinoIcons.cart,
  'cart.badge.minus': CupertinoIcons.cart_badge_minus,
  'cart.badge.plus': CupertinoIcons.cart_badge_plus,
  'cart.fill': CupertinoIcons.cart_fill,
  'cart.fill.badge.minus': CupertinoIcons.cart_fill_badge_minus,
  'cart.fill.badge.plus': CupertinoIcons.cart_fill_badge_plus,
  'chart': CupertinoIcons.chart_bar_alt_fill,
  'chart.bar': CupertinoIcons.chart_bar,
  'chart.bar.alt.fill': CupertinoIcons.chart_bar_alt_fill,
  'chart.bar.circle': CupertinoIcons.chart_bar_circle,
  'chart.bar.circle.fill': CupertinoIcons.chart_bar_circle_fill,
  'chart.bar.fill': CupertinoIcons.chart_bar_alt_fill,
  'chart.bar.square': CupertinoIcons.chart_bar_square,
  'chart.bar.square.fill': CupertinoIcons.chart_bar_square_fill,
  'chart.line.uptrend.xyaxis': CupertinoIcons.graph_square_fill,
  'chart.pie': CupertinoIcons.chart_pie,
  'chart.pie.fill': CupertinoIcons.chart_pie_fill,
  'chart.xyaxis.line': CupertinoIcons.graph_square,
  'chat': CupertinoIcons.chat_bubble_2_fill,
  'chat.bubble': CupertinoIcons.chat_bubble,
  'chat.bubble.2': CupertinoIcons.chat_bubble_2,
  'chat.bubble.2.fill': CupertinoIcons.chat_bubble_2_fill,
  'chat.bubble.fill': CupertinoIcons.chat_bubble_fill,
  'chat.bubble.text': CupertinoIcons.chat_bubble_text,
  'chat.bubble.text.fill': CupertinoIcons.chat_bubble_text_fill,
  'check': CupertinoIcons.checkmark_circle_fill,
  'checklist': CupertinoIcons.list_bullet,
  'checkmark': CupertinoIcons.checkmark,
  'checkmark.alt': CupertinoIcons.checkmark_alt,
  'checkmark.alt.circle': CupertinoIcons.checkmark_alt_circle,
  'checkmark.alt.circle.fill': CupertinoIcons.checkmark_alt_circle_fill,
  'checkmark.circle': CupertinoIcons.checkmark_circle,
  'checkmark.circle.fill': CupertinoIcons.checkmark_circle_fill,
  'checkmark.rectangle': CupertinoIcons.checkmark_rectangle,
  'checkmark.rectangle.fill': CupertinoIcons.checkmark_rectangle_fill,
  'checkmark.seal': CupertinoIcons.checkmark_seal,
  'checkmark.seal.fill': CupertinoIcons.checkmark_seal_fill,
  'checkmark.shield': CupertinoIcons.checkmark_shield,
  'checkmark.shield.fill': CupertinoIcons.checkmark_shield_fill,
  'checkmark.square': CupertinoIcons.checkmark_square,
  'checkmark.square.fill': CupertinoIcons.checkmark_square_fill,
  'chevron.back': CupertinoIcons.chevron_back,
  'chevron.compact.down': CupertinoIcons.chevron_compact_down,
  'chevron.compact.left': CupertinoIcons.chevron_compact_left,
  'chevron.compact.right': CupertinoIcons.chevron_compact_right,
  'chevron.compact.up': CupertinoIcons.chevron_compact_up,
  'chevron.down': CupertinoIcons.chevron_down,
  'chevron.down.circle': CupertinoIcons.chevron_down_circle,
  'chevron.down.circle.fill': CupertinoIcons.chevron_down_circle_fill,
  'chevron.down.square': CupertinoIcons.chevron_down_square,
  'chevron.down.square.fill': CupertinoIcons.chevron_down_square_fill,
  'chevron.forward': CupertinoIcons.chevron_forward,
  'chevron.left': CupertinoIcons.chevron_left,
  'chevron.left.2': CupertinoIcons.chevron_left_2,
  'chevron.left.circle': CupertinoIcons.chevron_left_circle,
  'chevron.left.circle.fill': CupertinoIcons.chevron_left_circle_fill,
  'chevron.left.forwardslash.chevron.right': CupertinoIcons.chevron_left_slash_chevron_right,
  'chevron.left.square': CupertinoIcons.chevron_left_square,
  'chevron.left.square.fill': CupertinoIcons.chevron_left_square_fill,
  'chevron.right': CupertinoIcons.chevron_right,
  'chevron.right.2': CupertinoIcons.chevron_right_2,
  'chevron.right.circle': CupertinoIcons.chevron_right_circle,
  'chevron.right.circle.fill': CupertinoIcons.chevron_right_circle_fill,
  'chevron.right.square': CupertinoIcons.chevron_right_square,
  'chevron.right.square.fill': CupertinoIcons.chevron_right_square_fill,
  'chevron.up': CupertinoIcons.chevron_up,
  'chevron.up.chevron.down': CupertinoIcons.chevron_up_chevron_down,
  'chevron.up.circle': CupertinoIcons.chevron_up_circle,
  'chevron.up.circle.fill': CupertinoIcons.chevron_up_circle_fill,
  'chevron.up.square': CupertinoIcons.chevron_up_square,
  'chevron.up.square.fill': CupertinoIcons.chevron_up_square_fill,
  'circle': CupertinoIcons.circle,
  'circle.bottomthird.split': CupertinoIcons.circle_bottomthird_split,
  'circle.fill': CupertinoIcons.circle_fill,
  'circle.filled': CupertinoIcons.circle_filled,
  'circle.grid.3x3': CupertinoIcons.circle_grid_3x3,
  'circle.grid.3x3.fill': CupertinoIcons.circle_grid_3x3_fill,
  'circle.grid.hex': CupertinoIcons.circle_grid_hex,
  'circle.grid.hex.fill': CupertinoIcons.circle_grid_hex_fill,
  'circle.lefthalf.fill': CupertinoIcons.circle_lefthalf_fill,
  'circle.righthalf.fill': CupertinoIcons.circle_righthalf_fill,
  'clear.fill': CupertinoIcons.clear_fill,
  'clock': CupertinoIcons.clock_fill,
  'clock.arrow.circlepath': CupertinoIcons.clock_fill,
  'clock.badge.exclamationmark': CupertinoIcons.clock_fill,
  'clock.fill': CupertinoIcons.clock_fill,
  'close': CupertinoIcons.xmark_circle_fill,
  'cloud': CupertinoIcons.cloud,
  'cloud.bolt': CupertinoIcons.cloud_bolt,
  'cloud.bolt.fill': CupertinoIcons.cloud_bolt_fill,
  'cloud.bolt.rain': CupertinoIcons.cloud_bolt_rain,
  'cloud.bolt.rain.fill': CupertinoIcons.cloud_bolt_rain_fill,
  'cloud.download': CupertinoIcons.cloud_download,
  'cloud.download.fill': CupertinoIcons.cloud_download_fill,
  'cloud.drizzle': CupertinoIcons.cloud_drizzle,
  'cloud.drizzle.fill': CupertinoIcons.cloud_drizzle_fill,
  'cloud.fill': CupertinoIcons.cloud_fill,
  'cloud.fog': CupertinoIcons.cloud_fog,
  'cloud.fog.fill': CupertinoIcons.cloud_fog_fill,
  'cloud.hail': CupertinoIcons.cloud_hail,
  'cloud.hail.fill': CupertinoIcons.cloud_hail_fill,
  'cloud.heavyrain': CupertinoIcons.cloud_heavyrain,
  'cloud.heavyrain.fill': CupertinoIcons.cloud_heavyrain_fill,
  'cloud.moon': CupertinoIcons.cloud_moon,
  'cloud.moon.bolt': CupertinoIcons.cloud_moon_bolt,
  'cloud.moon.bolt.fill': CupertinoIcons.cloud_moon_bolt_fill,
  'cloud.moon.fill': CupertinoIcons.cloud_moon_fill,
  'cloud.moon.rain': CupertinoIcons.cloud_moon_rain,
  'cloud.moon.rain.fill': CupertinoIcons.cloud_moon_rain_fill,
  'cloud.rain': CupertinoIcons.cloud_rain,
  'cloud.rain.fill': CupertinoIcons.cloud_rain_fill,
  'cloud.sleet': CupertinoIcons.cloud_sleet,
  'cloud.sleet.fill': CupertinoIcons.cloud_sleet_fill,
  'cloud.snow': CupertinoIcons.cloud_snow,
  'cloud.snow.fill': CupertinoIcons.cloud_snow_fill,
  'cloud.sun': CupertinoIcons.cloud_sun,
  'cloud.sun.bolt': CupertinoIcons.cloud_sun_bolt,
  'cloud.sun.bolt.fill': CupertinoIcons.cloud_sun_bolt_fill,
  'cloud.sun.fill': CupertinoIcons.cloud_sun_fill,
  'cloud.sun.rain': CupertinoIcons.cloud_sun_rain,
  'cloud.sun.rain.fill': CupertinoIcons.cloud_sun_rain_fill,
  'cloud.upload': CupertinoIcons.cloud_upload,
  'cloud.upload.fill': CupertinoIcons.cloud_upload_fill,
  'code': CupertinoIcons.chevron_left_slash_chevron_right,
  'color': CupertinoIcons.paintbrush_fill,
  'color.filter': CupertinoIcons.color_filter,
  'color.filter.fill': CupertinoIcons.color_filter_fill,
  'command': CupertinoIcons.command,
  'compass': CupertinoIcons.compass,
  'compass.fill': CupertinoIcons.compass_fill,
  'computer': CupertinoIcons.desktopcomputer,
  'contacts': CupertinoIcons.person_2_fill,
  'control': CupertinoIcons.control,
  'copy': CupertinoIcons.doc_on_doc,
  'cpu': CupertinoIcons.hammer_fill,
  'cpu.fill': CupertinoIcons.hammer_fill,
  'creditcard': CupertinoIcons.creditcard,
  'creditcard.fill': CupertinoIcons.creditcard_fill,
  'crop': CupertinoIcons.crop,
  'crop.rotate': CupertinoIcons.crop_rotate,
  'cross.case': CupertinoIcons.bandage_fill,
  'cross.case.fill': CupertinoIcons.bandage_fill,
  'crown': CupertinoIcons.rosette,
  'crown.fill': CupertinoIcons.rosette,
  'cube': CupertinoIcons.cube,
  'cube.box': CupertinoIcons.cube_box,
  'cube.box.fill': CupertinoIcons.cube_box_fill,
  'cube.fill': CupertinoIcons.cube_fill,
  'cursor.rays': CupertinoIcons.cursor_rays,
  'dashboard': CupertinoIcons.gauge,
  'decrease.indent': CupertinoIcons.decrease_indent,
  'decrease.quotelevel': CupertinoIcons.decrease_quotelevel,
  'delete': CupertinoIcons.trash,
  'delete.left': CupertinoIcons.delete_left,
  'delete.left.fill': CupertinoIcons.delete_left_fill,
  'delete.right': CupertinoIcons.delete_right,
  'delete.right.fill': CupertinoIcons.delete_right_fill,
  'desktop': CupertinoIcons.desktopcomputer,
  'desktopcomputer': CupertinoIcons.desktopcomputer,
  'device.desktop': CupertinoIcons.device_desktop,
  'device.iphone': CupertinoIcons.device_phone_portrait,
  'device.laptop': CupertinoIcons.device_laptop,
  'device.phone.landscape': CupertinoIcons.device_phone_landscape,
  'device.phone.portrait': CupertinoIcons.device_phone_portrait,
  'dial': CupertinoIcons.dial,
  'dial.fill': CupertinoIcons.dial_fill,
  'divide': CupertinoIcons.divide,
  'divide.circle': CupertinoIcons.divide_circle,
  'divide.circle.fill': CupertinoIcons.divide_circle_fill,
  'divide.square': CupertinoIcons.divide_square,
  'divide.square.fill': CupertinoIcons.divide_square_fill,
  'doc': CupertinoIcons.doc_text_fill,
  'doc.append': CupertinoIcons.doc_append,
  'doc.badge.arrow.up': CupertinoIcons.doc_text_fill,
  'doc.badge.gearshape': CupertinoIcons.doc_text_fill,
  'doc.badge.plus': CupertinoIcons.doc_text_fill,
  'doc.chart': CupertinoIcons.doc_chart,
  'doc.chart.fill': CupertinoIcons.doc_chart_fill,
  'doc.checkmark': CupertinoIcons.doc_checkmark,
  'doc.checkmark.fill': CupertinoIcons.doc_checkmark_fill,
  'doc.circle': CupertinoIcons.doc_circle,
  'doc.circle.fill': CupertinoIcons.doc_circle_fill,
  'doc.fill': CupertinoIcons.doc_fill,
  'doc.on.clipboard': CupertinoIcons.doc_on_clipboard,
  'doc.on.clipboard.fill': CupertinoIcons.doc_on_clipboard_fill,
  'doc.on.doc': CupertinoIcons.doc_on_doc,
  'doc.on.doc.fill': CupertinoIcons.doc_on_doc_fill,
  'doc.person': CupertinoIcons.doc_person,
  'doc.person.fill': CupertinoIcons.doc_person_fill,
  'doc.plaintext': CupertinoIcons.doc_plaintext,
  'doc.richtext': CupertinoIcons.doc_richtext,
  'doc.text': CupertinoIcons.doc_text,
  'doc.text.fill': CupertinoIcons.doc_text_fill,
  'doc.text.magnifyingglass': CupertinoIcons.doc_text_search,
  'doc.text.search': CupertinoIcons.doc_text_search,
  'doc.text.viewfinder': CupertinoIcons.doc_text_viewfinder,
  'dollarsign': CupertinoIcons.money_dollar,
  'dollarsign.circle': CupertinoIcons.money_dollar_circle,
  'dollarsign.circle.fill': CupertinoIcons.money_dollar_circle_fill,
  'dot.radiowaves.left.right': CupertinoIcons.dot_radiowaves_left_right,
  'dot.radiowaves.right': CupertinoIcons.dot_radiowaves_right,
  'dot.square': CupertinoIcons.dot_square,
  'dot.square.fill': CupertinoIcons.dot_square_fill,
  'download': CupertinoIcons.arrow_down_circle_fill,
  'download.circle': CupertinoIcons.download_circle,
  'download.circle.fill': CupertinoIcons.download_circle_fill,
  'dpad': CupertinoIcons.gamecontroller_fill,
  'dpad.fill': CupertinoIcons.gamecontroller_fill,
  'drop': CupertinoIcons.drop,
  'drop.fill': CupertinoIcons.drop_fill,
  'drop.triangle': CupertinoIcons.drop_triangle,
  'drop.triangle.fill': CupertinoIcons.drop_triangle_fill,
  'ear': CupertinoIcons.ear,
  'edit': CupertinoIcons.pencil,
  'eject': CupertinoIcons.eject,
  'eject.fill': CupertinoIcons.eject_fill,
  'ellipses.bubble': CupertinoIcons.ellipses_bubble,
  'ellipses.bubble.fill': CupertinoIcons.ellipses_bubble_fill,
  'ellipsis': CupertinoIcons.ellipsis_circle,
  'ellipsis.circle': CupertinoIcons.ellipsis_circle,
  'ellipsis.circle.fill': CupertinoIcons.ellipsis_circle_fill,
  'ellipsis.message': CupertinoIcons.chat_bubble_text,
  'ellipsis.message.fill': CupertinoIcons.chat_bubble_text_fill,
  'ellipsis.vertical': CupertinoIcons.ellipsis_vertical,
  'ellipsis.vertical.circle': CupertinoIcons.ellipsis_vertical_circle,
  'ellipsis.vertical.circle.fill': CupertinoIcons.ellipsis_vertical_circle_fill,
  'envelope': CupertinoIcons.envelope,
  'envelope.badge': CupertinoIcons.envelope_badge,
  'envelope.badge.fill': CupertinoIcons.envelope_badge_fill,
  'envelope.circle': CupertinoIcons.envelope_circle,
  'envelope.circle.fill': CupertinoIcons.envelope_circle_fill,
  'envelope.fill': CupertinoIcons.envelope_fill,
  'envelope.open': CupertinoIcons.envelope_open,
  'envelope.open.fill': CupertinoIcons.envelope_open_fill,
  'equal': CupertinoIcons.equal,
  'equal.circle': CupertinoIcons.equal_circle,
  'equal.circle.fill': CupertinoIcons.equal_circle_fill,
  'equal.square': CupertinoIcons.equal_square,
  'equal.square.fill': CupertinoIcons.equal_square_fill,
  'eraser': CupertinoIcons.clear_fill,
  'eraser.fill': CupertinoIcons.clear_fill,
  'escape': CupertinoIcons.escape,
  'eurosign': CupertinoIcons.money_euro,
  'eurosign.circle': CupertinoIcons.money_euro_circle,
  'eurosign.circle.fill': CupertinoIcons.money_euro_circle_fill,
  'exclamationmark': CupertinoIcons.exclamationmark,
  'exclamationmark.bubble': CupertinoIcons.exclamationmark_bubble,
  'exclamationmark.bubble.fill': CupertinoIcons.exclamationmark_bubble_fill,
  'exclamationmark.circle': CupertinoIcons.exclamationmark_circle,
  'exclamationmark.circle.fill': CupertinoIcons.exclamationmark_circle_fill,
  'exclamationmark.octagon': CupertinoIcons.exclamationmark_octagon,
  'exclamationmark.octagon.fill': CupertinoIcons.exclamationmark_octagon_fill,
  'exclamationmark.shield': CupertinoIcons.exclamationmark_shield,
  'exclamationmark.shield.fill': CupertinoIcons.exclamationmark_shield_fill,
  'exclamationmark.square': CupertinoIcons.exclamationmark_square,
  'exclamationmark.square.fill': CupertinoIcons.exclamationmark_square_fill,
  'exclamationmark.triangle': CupertinoIcons.exclamationmark_triangle,
  'exclamationmark.triangle.fill': CupertinoIcons.exclamationmark_triangle_fill,
  'externaldrive': CupertinoIcons.tray_2_fill,
  'externaldrive.fill': CupertinoIcons.tray_2_fill,
  'eye': CupertinoIcons.eye,
  'eye.fill': CupertinoIcons.eye_fill,
  'eye.slash': CupertinoIcons.eye_slash,
  'eye.slash.fill': CupertinoIcons.eye_slash_fill,
  'eyedropper': CupertinoIcons.eyedropper,
  'eyedropper.full': CupertinoIcons.eyedropper_full,
  'eyedropper.halffull': CupertinoIcons.eyedropper_halffull,
  'eyeglasses': CupertinoIcons.eyeglasses,
  'f.cursive': CupertinoIcons.f_cursive,
  'f.cursive.circle': CupertinoIcons.f_cursive_circle,
  'f.cursive.circle.fill': CupertinoIcons.f_cursive_circle_fill,
  'figure.outdoor.cycle': CupertinoIcons.person_fill,
  'figure.run': CupertinoIcons.person_fill,
  'figure.walk': CupertinoIcons.person_fill,
  'files': CupertinoIcons.folder_fill,
  'film': CupertinoIcons.film,
  'film.fill': CupertinoIcons.film_fill,
  'film.stack': CupertinoIcons.film_fill,
  'flag': CupertinoIcons.flag,
  'flag.circle': CupertinoIcons.flag_circle,
  'flag.circle.fill': CupertinoIcons.flag_circle_fill,
  'flag.fill': CupertinoIcons.flag_fill,
  'flag.slash': CupertinoIcons.flag_slash,
  'flag.slash.fill': CupertinoIcons.flag_slash_fill,
  'flame': CupertinoIcons.flame,
  'flame.fill': CupertinoIcons.flame_fill,
  'flash': CupertinoIcons.bolt_fill,
  'floppy.disk': CupertinoIcons.floppy_disk,
  'flowchart': CupertinoIcons.flowchart,
  'flowchart.fill': CupertinoIcons.flowchart_fill,
  'folder': CupertinoIcons.folder_fill,
  'folder.badge.minus': CupertinoIcons.folder_badge_minus,
  'folder.badge.person.crop': CupertinoIcons.folder_badge_person_crop,
  'folder.badge.plus': CupertinoIcons.folder_badge_plus,
  'folder.circle': CupertinoIcons.folder_circle,
  'folder.circle.fill': CupertinoIcons.folder_circle_fill,
  'folder.fill': CupertinoIcons.folder_fill,
  'folder.fill.badge.minus': CupertinoIcons.folder_fill_badge_minus,
  'folder.fill.badge.person.crop': CupertinoIcons.folder_fill_badge_person_crop,
  'folder.fill.badge.plus': CupertinoIcons.folder_fill_badge_plus,
  'forward.end': CupertinoIcons.forward_end,
  'forward.end.alt': CupertinoIcons.forward_end_alt,
  'forward.end.alt.fill': CupertinoIcons.forward_end_alt_fill,
  'forward.end.fill': CupertinoIcons.forward_end_fill,
  'forward.fill': CupertinoIcons.forward_fill,
  'function': CupertinoIcons.function,
  'fx': CupertinoIcons.fx,
  'gamecontroller': CupertinoIcons.gamecontroller,
  'gamecontroller.alt.fill': CupertinoIcons.gamecontroller_alt_fill,
  'gamecontroller.fill': CupertinoIcons.gamecontroller_fill,
  'gauge': CupertinoIcons.gauge,
  'gauge.badge.minus': CupertinoIcons.gauge_badge_minus,
  'gauge.badge.plus': CupertinoIcons.gauge_badge_plus,
  'gauge.high': CupertinoIcons.gauge,
  'gauge.medium': CupertinoIcons.gauge,
  'gauge.with.dots.needle.67percent': CupertinoIcons.gauge,
  'gear': CupertinoIcons.gear_solid,
  'gear.alt': CupertinoIcons.gear_alt,
  'gear.alt.fill': CupertinoIcons.gear_alt_fill,
  'gearshape': CupertinoIcons.gear_solid,
  'gearshape.2': CupertinoIcons.gear_alt_fill,
  'gearshape.2.fill': CupertinoIcons.gear_alt_fill,
  'gearshape.fill': CupertinoIcons.gear_solid,
  'gift': CupertinoIcons.gift,
  'gift.alt': CupertinoIcons.gift_alt,
  'gift.alt.fill': CupertinoIcons.gift_alt_fill,
  'gift.fill': CupertinoIcons.gift_fill,
  'git.branch': CupertinoIcons.arrow_branch,
  'globe': CupertinoIcons.globe,
  'globe.americas': CupertinoIcons.globe,
  'globe.asia.australia': CupertinoIcons.globe,
  'globe.europe.africa': CupertinoIcons.globe,
  'gobackward': CupertinoIcons.gobackward,
  'gobackward.10': CupertinoIcons.gobackward_10,
  'gobackward.15': CupertinoIcons.gobackward_15,
  'gobackward.30': CupertinoIcons.gobackward_30,
  'gobackward.45': CupertinoIcons.gobackward_45,
  'gobackward.60': CupertinoIcons.gobackward_60,
  'gobackward.75': CupertinoIcons.gobackward_75,
  'gobackward.90': CupertinoIcons.gobackward_90,
  'gobackward.minus': CupertinoIcons.gobackward_minus,
  'goforward': CupertinoIcons.goforward,
  'goforward.10': CupertinoIcons.goforward_10,
  'goforward.15': CupertinoIcons.goforward_15,
  'goforward.30': CupertinoIcons.goforward_30,
  'goforward.45': CupertinoIcons.goforward_45,
  'goforward.60': CupertinoIcons.goforward_60,
  'goforward.75': CupertinoIcons.goforward_75,
  'goforward.90': CupertinoIcons.goforward_90,
  'goforward.plus': CupertinoIcons.goforward_plus,
  'graph.circle': CupertinoIcons.graph_circle,
  'graph.circle.fill': CupertinoIcons.graph_circle_fill,
  'graph.square': CupertinoIcons.graph_square,
  'graph.square.fill': CupertinoIcons.graph_square_fill,
  'greaterthan': CupertinoIcons.greaterthan,
  'greaterthan.circle': CupertinoIcons.greaterthan_circle,
  'greaterthan.circle.fill': CupertinoIcons.greaterthan_circle_fill,
  'greaterthan.square': CupertinoIcons.greaterthan_square,
  'greaterthan.square.fill': CupertinoIcons.greaterthan_square_fill,
  'grid': CupertinoIcons.square_grid_2x2_fill,
  'grid.circle': CupertinoIcons.grid_circle,
  'grid.circle.fill': CupertinoIcons.grid_circle_fill,
  'guitars': CupertinoIcons.guitars,
  'hammer': CupertinoIcons.hammer,
  'hammer.fill': CupertinoIcons.hammer_fill,
  'hand.draw': CupertinoIcons.hand_draw,
  'hand.draw.fill': CupertinoIcons.hand_draw_fill,
  'hand.point.left': CupertinoIcons.hand_point_left,
  'hand.point.left.fill': CupertinoIcons.hand_point_left_fill,
  'hand.point.right': CupertinoIcons.hand_point_right,
  'hand.point.right.fill': CupertinoIcons.hand_point_right_fill,
  'hand.raised': CupertinoIcons.hand_raised,
  'hand.raised.fill': CupertinoIcons.hand_raised_fill,
  'hand.raised.slash': CupertinoIcons.hand_raised_slash,
  'hand.raised.slash.fill': CupertinoIcons.hand_raised_slash_fill,
  'hand.tap': CupertinoIcons.hand_point_right_fill,
  'hand.tap.fill': CupertinoIcons.hand_point_right_fill,
  'hand.thumbsdown': CupertinoIcons.hand_thumbsdown,
  'hand.thumbsdown.fill': CupertinoIcons.hand_thumbsdown_fill,
  'hand.thumbsup': CupertinoIcons.hand_thumbsup,
  'hand.thumbsup.fill': CupertinoIcons.hand_thumbsup_fill,
  'hare': CupertinoIcons.hare,
  'hare.fill': CupertinoIcons.hare_fill,
  'headphones': CupertinoIcons.headphones,
  'heart': CupertinoIcons.heart,
  'heart.circle': CupertinoIcons.heart_circle,
  'heart.circle.fill': CupertinoIcons.heart_circle_fill,
  'heart.fill': CupertinoIcons.heart_fill,
  'heart.slash': CupertinoIcons.heart_slash,
  'heart.slash.circle': CupertinoIcons.heart_slash_circle,
  'heart.slash.circle.fill': CupertinoIcons.heart_slash_circle_fill,
  'heart.slash.fill': CupertinoIcons.heart_slash_fill,
  'heart.text.square': CupertinoIcons.heart_circle_fill,
  'heart.text.square.fill': CupertinoIcons.heart_circle_fill,
  'helm': CupertinoIcons.helm,
  'hexagon': CupertinoIcons.hexagon,
  'hexagon.fill': CupertinoIcons.hexagon_fill,
  'hifispeaker': CupertinoIcons.hifispeaker,
  'hifispeaker.fill': CupertinoIcons.hifispeaker_fill,
  'home': CupertinoIcons.house_fill,
  'homepod': CupertinoIcons.hifispeaker_fill,
  'host': CupertinoIcons.desktopcomputer,
  'hourglass': CupertinoIcons.hourglass,
  'hourglass.bottomhalf.fill': CupertinoIcons.hourglass_bottomhalf_fill,
  'hourglass.tophalf.fill': CupertinoIcons.hourglass_tophalf_fill,
  'house': CupertinoIcons.house,
  'house.alt': CupertinoIcons.house_alt,
  'house.alt.fill': CupertinoIcons.house_alt_fill,
  'house.fill': CupertinoIcons.house_fill,
  'humidity': CupertinoIcons.drop_fill,
  'humidity.fill': CupertinoIcons.drop_fill,
  'hurricane': CupertinoIcons.hurricane,
  'icloud': CupertinoIcons.cloud_fill,
  'import': CupertinoIcons.arrow_down_circle_fill,
  'inbox': CupertinoIcons.tray_full_fill,
  'increase.indent': CupertinoIcons.increase_indent,
  'increase.quotelevel': CupertinoIcons.increase_quotelevel,
  'infinite': CupertinoIcons.infinite,
  'info': CupertinoIcons.info_circle_fill,
  'info.circle': CupertinoIcons.info_circle,
  'info.circle.fill': CupertinoIcons.info_circle_fill,
  'ipad': CupertinoIcons.device_laptop,
  'iphone': CupertinoIcons.device_phone_portrait,
  'italic': CupertinoIcons.italic,
  'key': CupertinoIcons.lock_rotation,
  'key.fill': CupertinoIcons.lock_rotation,
  'keyboard': CupertinoIcons.keyboard,
  'keyboard.chevron.compact.down': CupertinoIcons.keyboard_chevron_compact_down,
  'laptopcomputer': CupertinoIcons.device_laptop,
  'largecircle.fill.circle': CupertinoIcons.largecircle_fill_circle,
  'lasso': CupertinoIcons.lasso,
  'layers': CupertinoIcons.layers,
  'layers.alt': CupertinoIcons.layers_alt,
  'layers.alt.fill': CupertinoIcons.layers_alt_fill,
  'layers.fill': CupertinoIcons.layers_fill,
  'leaf.arrow.circlepath': CupertinoIcons.leaf_arrow_circlepath,
  'lessthan': CupertinoIcons.lessthan,
  'lessthan.circle': CupertinoIcons.lessthan_circle,
  'lessthan.circle.fill': CupertinoIcons.lessthan_circle_fill,
  'lessthan.square': CupertinoIcons.lessthan_square,
  'lessthan.square.fill': CupertinoIcons.lessthan_square_fill,
  'light.max': CupertinoIcons.light_max,
  'light.min': CupertinoIcons.light_min,
  'lightbulb': CupertinoIcons.lightbulb,
  'lightbulb.fill': CupertinoIcons.lightbulb_fill,
  'lightbulb.slash': CupertinoIcons.lightbulb_slash,
  'lightbulb.slash.fill': CupertinoIcons.lightbulb_slash_fill,
  'line.3.horizontal': CupertinoIcons.line_horizontal_3,
  'line.3.horizontal.decrease': CupertinoIcons.line_horizontal_3_decrease,
  'line.3.horizontal.decrease.circle': CupertinoIcons.line_horizontal_3_decrease_circle,
  'line.3.horizontal.decrease.circle.fill': CupertinoIcons.line_horizontal_3_decrease_circle_fill,
  'link': CupertinoIcons.link,
  'link.circle': CupertinoIcons.link_circle,
  'link.circle.fill': CupertinoIcons.link_circle_fill,
  'list': CupertinoIcons.list_bullet,
  'list.bullet': CupertinoIcons.list_bullet,
  'list.bullet.below.rectangle': CupertinoIcons.list_bullet_below_rectangle,
  'list.bullet.indent': CupertinoIcons.list_bullet_indent,
  'list.bullet.rectangle': CupertinoIcons.list_bullet_below_rectangle,
  'list.bullet.rectangle.portrait': CupertinoIcons.list_bullet_below_rectangle,
  'list.dash': CupertinoIcons.list_dash,
  'list.number': CupertinoIcons.list_number,
  'list.number.rtl': CupertinoIcons.list_number_rtl,
  'list.star': CupertinoIcons.star_fill,
  'location': CupertinoIcons.location,
  'location.circle': CupertinoIcons.location_circle,
  'location.circle.fill': CupertinoIcons.location_circle_fill,
  'location.fill': CupertinoIcons.location_fill,
  'location.north': CupertinoIcons.location_north,
  'location.north.fill': CupertinoIcons.location_north_fill,
  'location.north.line': CupertinoIcons.location_north_line,
  'location.north.line.fill': CupertinoIcons.location_north_line_fill,
  'location.slash': CupertinoIcons.location_slash,
  'location.slash.fill': CupertinoIcons.location_slash_fill,
  'lock': CupertinoIcons.lock_fill,
  'lock.circle': CupertinoIcons.lock_circle,
  'lock.circle.fill': CupertinoIcons.lock_circle_fill,
  'lock.fill': CupertinoIcons.lock_fill,
  'lock.open': CupertinoIcons.lock_open,
  'lock.open.fill': CupertinoIcons.lock_open_fill,
  'lock.rotation': CupertinoIcons.lock_rotation,
  'lock.rotation.open': CupertinoIcons.lock_rotation_open,
  'lock.shield': CupertinoIcons.lock_shield,
  'lock.shield.fill': CupertinoIcons.lock_shield_fill,
  'lock.slash': CupertinoIcons.lock_slash,
  'lock.slash.fill': CupertinoIcons.lock_slash_fill,
  'mac': CupertinoIcons.desktopcomputer,
  'macbook': CupertinoIcons.device_laptop,
  'macwindow': CupertinoIcons.macwindow,
  'magnet': CupertinoIcons.bolt_fill,
  'magnifyingglass': CupertinoIcons.search,
  'magnifyingglass.circle': CupertinoIcons.search_circle,
  'magnifyingglass.circle.fill': CupertinoIcons.search_circle_fill,
  'mail': CupertinoIcons.envelope_fill,
  'map': CupertinoIcons.map,
  'map.fill': CupertinoIcons.map_fill,
  'map.pin': CupertinoIcons.map_pin,
  'map.pin.ellipse': CupertinoIcons.map_pin_ellipse,
  'map.pin.slash': CupertinoIcons.map_pin_slash,
  'mappin': CupertinoIcons.placemark_fill,
  'mappin.and.ellipse': CupertinoIcons.placemark_fill,
  'mappin.circle.fill': CupertinoIcons.placemark_fill,
  'memories': CupertinoIcons.memories,
  'memories.badge.minus': CupertinoIcons.memories_badge_minus,
  'memories.badge.plus': CupertinoIcons.memories_badge_plus,
  'memorychip': CupertinoIcons.hammer_fill,
  'message': CupertinoIcons.chat_bubble_fill,
  'message.fill': CupertinoIcons.chat_bubble_fill,
  'meter': CupertinoIcons.gauge,
  'metronome': CupertinoIcons.metronome,
  'mic': CupertinoIcons.mic,
  'mic.circle': CupertinoIcons.mic_circle,
  'mic.circle.fill': CupertinoIcons.mic_circle_fill,
  'mic.fill': CupertinoIcons.mic_fill,
  'mic.slash': CupertinoIcons.mic_slash,
  'mic.slash.fill': CupertinoIcons.mic_slash_fill,
  'microphone': CupertinoIcons.mic_fill,
  'miniapp': CupertinoIcons.cube_box_fill,
  'minus': CupertinoIcons.minus,
  'minus.circle': CupertinoIcons.minus_circle,
  'minus.circle.fill': CupertinoIcons.minus_circle_fill,
  'minus.rectangle': CupertinoIcons.minus_rectangle,
  'minus.rectangle.fill': CupertinoIcons.minus_rectangle_fill,
  'minus.slash.plus': CupertinoIcons.minus_slash_plus,
  'minus.square': CupertinoIcons.minus_square,
  'minus.square.fill': CupertinoIcons.minus_square_fill,
  'money.dollar': CupertinoIcons.money_dollar,
  'money.dollar.circle': CupertinoIcons.money_dollar_circle,
  'money.dollar.circle.fill': CupertinoIcons.money_dollar_circle_fill,
  'money.euro': CupertinoIcons.money_euro,
  'money.euro.circle': CupertinoIcons.money_euro_circle,
  'money.euro.circle.fill': CupertinoIcons.money_euro_circle_fill,
  'money.pound': CupertinoIcons.money_pound,
  'money.pound.circle': CupertinoIcons.money_pound_circle,
  'money.pound.circle.fill': CupertinoIcons.money_pound_circle_fill,
  'money.rubl': CupertinoIcons.money_rubl,
  'money.rubl.circle': CupertinoIcons.money_rubl_circle,
  'money.rubl.circle.fill': CupertinoIcons.money_rubl_circle_fill,
  'money.yen': CupertinoIcons.money_yen,
  'money.yen.circle': CupertinoIcons.money_yen_circle,
  'money.yen.circle.fill': CupertinoIcons.money_yen_circle_fill,
  'moon': CupertinoIcons.moon,
  'moon.circle': CupertinoIcons.moon_circle,
  'moon.circle.fill': CupertinoIcons.moon_circle_fill,
  'moon.fill': CupertinoIcons.moon_fill,
  'moon.stars': CupertinoIcons.moon_stars,
  'moon.stars.fill': CupertinoIcons.moon_stars_fill,
  'moon.zzz': CupertinoIcons.moon_zzz,
  'moon.zzz.fill': CupertinoIcons.moon_zzz_fill,
  'move': CupertinoIcons.move,
  'multiply': CupertinoIcons.multiply,
  'multiply.circle': CupertinoIcons.multiply_circle,
  'multiply.circle.fill': CupertinoIcons.multiply_circle_fill,
  'multiply.square': CupertinoIcons.multiply_square,
  'multiply.square.fill': CupertinoIcons.multiply_square_fill,
  'music.albums': CupertinoIcons.music_albums,
  'music.albums.fill': CupertinoIcons.music_albums_fill,
  'music.house': CupertinoIcons.music_house,
  'music.house.fill': CupertinoIcons.music_house_fill,
  'music.mic': CupertinoIcons.music_mic,
  'music.note': CupertinoIcons.music_note,
  'music.note.2': CupertinoIcons.music_note_2,
  'music.note.list': CupertinoIcons.music_note_list,
  'network': CupertinoIcons.globe,
  'nosign': CupertinoIcons.nosign,
  'note': CupertinoIcons.doc_text_fill,
  'notes': CupertinoIcons.doc_text_fill,
  'notification': CupertinoIcons.bell_fill,
  'notify': CupertinoIcons.bell_fill,
  'number': CupertinoIcons.number,
  'number.circle': CupertinoIcons.number_circle,
  'number.circle.fill': CupertinoIcons.number_circle_fill,
  'number.square': CupertinoIcons.number_square,
  'number.square.fill': CupertinoIcons.number_square_fill,
  'option': CupertinoIcons.option,
  'paintbrush': CupertinoIcons.paintbrush,
  'paintbrush.fill': CupertinoIcons.paintbrush_fill,
  'paintpalette': CupertinoIcons.paintbrush_fill,
  'paintpalette.fill': CupertinoIcons.paintbrush_fill,
  'pano': CupertinoIcons.pano,
  'pano.fill': CupertinoIcons.pano_fill,
  'paperclip': CupertinoIcons.paperclip,
  'paperplane': CupertinoIcons.paperplane,
  'paperplane.fill': CupertinoIcons.paperplane_fill,
  'paragraph': CupertinoIcons.paragraph,
  'pause': CupertinoIcons.pause_fill,
  'pause.circle': CupertinoIcons.pause_circle,
  'pause.circle.fill': CupertinoIcons.pause_circle_fill,
  'pause.fill': CupertinoIcons.pause_fill,
  'pause.rectangle': CupertinoIcons.pause_rectangle,
  'pause.rectangle.fill': CupertinoIcons.pause_rectangle_fill,
  'paw': CupertinoIcons.paw,
  'pencil': CupertinoIcons.pencil,
  'pencil.circle': CupertinoIcons.pencil_circle,
  'pencil.circle.fill': CupertinoIcons.pencil_circle_fill,
  'pencil.ellipsis.rectangle': CupertinoIcons.pencil_ellipsis_rectangle,
  'pencil.slash': CupertinoIcons.pencil_slash,
  'percent': CupertinoIcons.percent,
  'person': CupertinoIcons.person,
  'person.2': CupertinoIcons.person_2,
  'person.2.alt': CupertinoIcons.person_2_alt,
  'person.2.fill': CupertinoIcons.person_2_fill,
  'person.2.square.stack': CupertinoIcons.person_2_square_stack,
  'person.2.square.stack.fill': CupertinoIcons.person_2_square_stack_fill,
  'person.3': CupertinoIcons.person_3,
  'person.3.fill': CupertinoIcons.person_3_fill,
  'person.alt': CupertinoIcons.person_alt,
  'person.alt.circle': CupertinoIcons.person_alt_circle,
  'person.alt.circle.fill': CupertinoIcons.person_alt_circle_fill,
  'person.badge.minus': CupertinoIcons.person_badge_minus,
  'person.badge.minus.fill': CupertinoIcons.person_badge_minus_fill,
  'person.badge.plus': CupertinoIcons.person_badge_plus,
  'person.badge.plus.fill': CupertinoIcons.person_badge_plus_fill,
  'person.circle': CupertinoIcons.person_crop_circle,
  'person.circle.fill': CupertinoIcons.person_crop_circle_fill,
  'person.crop.circle': CupertinoIcons.person_crop_circle,
  'person.crop.circle.badge.checkmark': CupertinoIcons.person_crop_circle_badge_checkmark,
  'person.crop.circle.badge.exclam': CupertinoIcons.person_crop_circle_badge_exclam,
  'person.crop.circle.badge.minus': CupertinoIcons.person_crop_circle_badge_minus,
  'person.crop.circle.badge.plus': CupertinoIcons.person_crop_circle_badge_plus,
  'person.crop.circle.badge.xmark': CupertinoIcons.person_crop_circle_badge_xmark,
  'person.crop.circle.fill': CupertinoIcons.person_crop_circle_fill,
  'person.crop.circle.fill.badge.checkmark': CupertinoIcons.person_crop_circle_fill_badge_checkmark,
  'person.crop.circle.fill.badge.exclam': CupertinoIcons.person_crop_circle_fill_badge_exclam,
  'person.crop.circle.fill.badge.minus': CupertinoIcons.person_crop_circle_fill_badge_minus,
  'person.crop.circle.fill.badge.plus': CupertinoIcons.person_crop_circle_fill_badge_plus,
  'person.crop.circle.fill.badge.xmark': CupertinoIcons.person_crop_circle_fill_badge_xmark,
  'person.crop.rectangle': CupertinoIcons.person_crop_rectangle,
  'person.crop.rectangle.fill': CupertinoIcons.person_crop_rectangle_fill,
  'person.crop.square': CupertinoIcons.person_crop_square,
  'person.crop.square.fill': CupertinoIcons.person_crop_square_fill,
  'person.fill': CupertinoIcons.person_fill,
  'personalhotspot': CupertinoIcons.antenna_radiowaves_left_right,
  'perspective': CupertinoIcons.perspective,
  'phone': CupertinoIcons.phone_fill,
  'phone.arrow.down.left': CupertinoIcons.phone_arrow_down_left,
  'phone.arrow.right': CupertinoIcons.phone_arrow_right,
  'phone.arrow.up.right': CupertinoIcons.phone_arrow_up_right,
  'phone.badge.plus': CupertinoIcons.phone_badge_plus,
  'phone.circle': CupertinoIcons.phone_circle,
  'phone.circle.fill': CupertinoIcons.phone_circle_fill,
  'phone.down': CupertinoIcons.phone_down,
  'phone.down.circle': CupertinoIcons.phone_down_circle,
  'phone.down.circle.fill': CupertinoIcons.phone_down_circle_fill,
  'phone.down.fill': CupertinoIcons.phone_down_fill,
  'phone.fill': CupertinoIcons.phone_fill,
  'phone.fill.arrow.down.left': CupertinoIcons.phone_fill_arrow_down_left,
  'phone.fill.arrow.right': CupertinoIcons.phone_fill_arrow_right,
  'phone.fill.arrow.up.right': CupertinoIcons.phone_fill_arrow_up_right,
  'phone.fill.badge.plus': CupertinoIcons.phone_fill_badge_plus,
  'photo': CupertinoIcons.photo,
  'photo.fill': CupertinoIcons.photo_fill,
  'photo.fill.on.rectangle.fill': CupertinoIcons.photo_fill_on_rectangle_fill,
  'photo.on.rectangle': CupertinoIcons.photo_on_rectangle,
  'piano': CupertinoIcons.piano,
  'pills': CupertinoIcons.bandage_fill,
  'pills.fill': CupertinoIcons.bandage_fill,
  'pin': CupertinoIcons.pin,
  'pin.fill': CupertinoIcons.pin_fill,
  'pin.slash': CupertinoIcons.pin_slash,
  'pin.slash.fill': CupertinoIcons.pin_slash_fill,
  'pip': CupertinoIcons.rectangle_on_rectangle,
  'pip.enter': CupertinoIcons.rectangle_on_rectangle,
  'pip.exit': CupertinoIcons.rectangle_on_rectangle,
  'placemark': CupertinoIcons.placemark,
  'placemark.fill': CupertinoIcons.placemark_fill,
  'platter.filled.top.iphone': CupertinoIcons.device_phone_portrait,
  'play': CupertinoIcons.play_fill,
  'play.circle': CupertinoIcons.play_circle,
  'play.circle.fill': CupertinoIcons.play_circle_fill,
  'play.fill': CupertinoIcons.play_fill,
  'play.rectangle': CupertinoIcons.play_rectangle,
  'play.rectangle.fill': CupertinoIcons.play_rectangle_fill,
  'play.tv': CupertinoIcons.tv_fill,
  'play.tv.fill': CupertinoIcons.tv_fill,
  'playpause': CupertinoIcons.playpause,
  'playpause.fill': CupertinoIcons.playpause_fill,
  'plus': CupertinoIcons.plus,
  'plus.app': CupertinoIcons.plus_app,
  'plus.app.fill': CupertinoIcons.plus_app_fill,
  'plus.bubble': CupertinoIcons.plus_bubble,
  'plus.bubble.fill': CupertinoIcons.plus_bubble_fill,
  'plus.circle': CupertinoIcons.plus_circle,
  'plus.circle.fill': CupertinoIcons.plus_circle_fill,
  'plus.rectangle': CupertinoIcons.plus_rectangle,
  'plus.rectangle.fill': CupertinoIcons.plus_rectangle_fill,
  'plus.rectangle.fill.on.rectangle.fill': CupertinoIcons.plus_rectangle_fill_on_rectangle_fill,
  'plus.rectangle.on.rectangle': CupertinoIcons.plus_rectangle_on_rectangle,
  'plus.slash.minus': CupertinoIcons.plus_slash_minus,
  'plus.square': CupertinoIcons.plus_square,
  'plus.square.fill': CupertinoIcons.plus_square_fill,
  'plus.square.fill.on.square.fill': CupertinoIcons.plus_square_fill_on_square_fill,
  'plus.square.on.square': CupertinoIcons.plus_square_on_square,
  'plusminus': CupertinoIcons.plusminus,
  'plusminus.circle': CupertinoIcons.plusminus_circle,
  'plusminus.circle.fill': CupertinoIcons.plusminus_circle_fill,
  'point.3.connected.trianglepath.dotted': CupertinoIcons.arrow_branch,
  'point.topleft.down.to.point.bottomright.curvepath': CupertinoIcons.arrow_branch,
  'point.topleft.filled.down.to.point.bottomright.curvepath': CupertinoIcons.arrow_branch,
  'power': CupertinoIcons.power,
  'printer': CupertinoIcons.printer,
  'printer.fill': CupertinoIcons.printer_fill,
  'projective': CupertinoIcons.projective,
  'purchased': CupertinoIcons.purchased,
  'purchased.circle': CupertinoIcons.purchased_circle,
  'purchased.circle.fill': CupertinoIcons.purchased_circle_fill,
  'qr': CupertinoIcons.qrcode,
  'qrcode': CupertinoIcons.qrcode,
  'qrcode.viewfinder': CupertinoIcons.qrcode_viewfinder,
  'question': CupertinoIcons.question,
  'question.circle': CupertinoIcons.question_circle,
  'question.circle.fill': CupertinoIcons.question_circle_fill,
  'question.diamond': CupertinoIcons.question_diamond,
  'question.diamond.fill': CupertinoIcons.question_diamond_fill,
  'question.square': CupertinoIcons.question_square,
  'question.square.fill': CupertinoIcons.question_square_fill,
  'quote.bubble': CupertinoIcons.quote_bubble,
  'quote.bubble.fill': CupertinoIcons.quote_bubble_fill,
  'radiowaves.left': CupertinoIcons.radiowaves_left,
  'radiowaves.right': CupertinoIcons.radiowaves_right,
  'rays': CupertinoIcons.rays,
  'recordingtape': CupertinoIcons.recordingtape,
  'rectangle': CupertinoIcons.rectangle,
  'rectangle.3.offgrid': CupertinoIcons.rectangle_3_offgrid,
  'rectangle.3.offgrid.fill': CupertinoIcons.rectangle_3_offgrid_fill,
  'rectangle.arrow.up.right.arrow.down.left': CupertinoIcons.rectangle_arrow_up_right_arrow_down_left,
  'rectangle.arrow.up.right.arrow.down.left.slash': CupertinoIcons.rectangle_arrow_up_right_arrow_down_left_slash,
  'rectangle.badge.checkmark': CupertinoIcons.rectangle_badge_checkmark,
  'rectangle.badge.xmark': CupertinoIcons.rectangle_badge_xmark,
  'rectangle.bottomthird.inset.filled': CupertinoIcons.rectangle_on_rectangle,
  'rectangle.compress.vertical': CupertinoIcons.rectangle_compress_vertical,
  'rectangle.dock': CupertinoIcons.rectangle_dock,
  'rectangle.expand.vertical': CupertinoIcons.rectangle_expand_vertical,
  'rectangle.fill': CupertinoIcons.rectangle_fill,
  'rectangle.fill.badge.checkmark': CupertinoIcons.rectangle_fill_badge_checkmark,
  'rectangle.fill.badge.xmark': CupertinoIcons.rectangle_fill_badge_xmark,
  'rectangle.fill.on.rectangle.angled.fill': CupertinoIcons.rectangle_fill_on_rectangle_angled_fill,
  'rectangle.fill.on.rectangle.fill': CupertinoIcons.rectangle_fill_on_rectangle_fill,
  'rectangle.grid.1x2': CupertinoIcons.rectangle_grid_1x2,
  'rectangle.grid.1x2.fill': CupertinoIcons.rectangle_grid_1x2_fill,
  'rectangle.grid.2x2': CupertinoIcons.rectangle_grid_2x2,
  'rectangle.grid.2x2.fill': CupertinoIcons.rectangle_grid_2x2_fill,
  'rectangle.grid.3x2': CupertinoIcons.rectangle_grid_3x2,
  'rectangle.grid.3x2.fill': CupertinoIcons.rectangle_grid_3x2_fill,
  'rectangle.on.rectangle': CupertinoIcons.rectangle_on_rectangle,
  'rectangle.on.rectangle.angled': CupertinoIcons.rectangle_on_rectangle_angled,
  'rectangle.paperclip': CupertinoIcons.rectangle_paperclip,
  'rectangle.portrait.and.arrow.right': CupertinoIcons.square_arrow_right,
  'rectangle.split.3x1': CupertinoIcons.rectangle_split_3x1,
  'rectangle.split.3x1.fill': CupertinoIcons.rectangle_split_3x1_fill,
  'rectangle.split.3x3': CupertinoIcons.rectangle_split_3x3,
  'rectangle.split.3x3.fill': CupertinoIcons.rectangle_split_3x3_fill,
  'rectangle.stack': CupertinoIcons.rectangle_stack,
  'rectangle.stack.badge.minus': CupertinoIcons.rectangle_stack_badge_minus,
  'rectangle.stack.badge.person.crop': CupertinoIcons.rectangle_stack_badge_person_crop,
  'rectangle.stack.badge.plus': CupertinoIcons.rectangle_stack_badge_plus,
  'rectangle.stack.fill': CupertinoIcons.rectangle_stack_fill,
  'rectangle.stack.fill.badge.minus': CupertinoIcons.rectangle_stack_fill_badge_minus,
  'rectangle.stack.fill.badge.person.crop': CupertinoIcons.rectangle_stack_fill_badge_person_crop,
  'rectangle.stack.fill.badge.plus': CupertinoIcons.rectangle_stack_fill_badge_plus,
  'rectangle.stack.person.crop': CupertinoIcons.rectangle_stack_person_crop,
  'rectangle.stack.person.crop.fill': CupertinoIcons.rectangle_stack_person_crop_fill,
  'refresh': CupertinoIcons.refresh,
  'refresh.thin': CupertinoIcons.refresh_thin,
  'repeat': CupertinoIcons.repeat,
  'repeat.1': CupertinoIcons.repeat_1,
  'resize': CupertinoIcons.resize,
  'resize.h': CupertinoIcons.resize_h,
  'resize.v': CupertinoIcons.resize_v,
  'return': CupertinoIcons.return_icon,
  'rhombus': CupertinoIcons.rhombus,
  'rhombus.fill': CupertinoIcons.rhombus_fill,
  'rocket': CupertinoIcons.rocket,
  'rocket.fill': CupertinoIcons.rocket_fill,
  'rosette': CupertinoIcons.rosette,
  'rotate.left': CupertinoIcons.rotate_left,
  'rotate.left.fill': CupertinoIcons.rotate_left_fill,
  'rotate.right': CupertinoIcons.rotate_right,
  'rotate.right.fill': CupertinoIcons.rotate_right_fill,
  'run': CupertinoIcons.play_fill,
  'safari': CupertinoIcons.compass,
  'safari.fill': CupertinoIcons.compass_fill,
  'schedule': CupertinoIcons.clock_fill,
  'scissors': CupertinoIcons.scissors,
  'scissors.alt': CupertinoIcons.scissors_alt,
  'scope': CupertinoIcons.scope,
  'scribble': CupertinoIcons.scribble,
  'scribble.variable': CupertinoIcons.signature,
  'search': CupertinoIcons.search,
  'search.circle': CupertinoIcons.search_circle,
  'search.circle.fill': CupertinoIcons.search_circle_fill,
  'security': CupertinoIcons.checkmark_shield_fill,
  'selection.pin.in.out': CupertinoIcons.selection_pin_in_out,
  'send': CupertinoIcons.paperplane_fill,
  'server.rack': CupertinoIcons.square_stack_3d_up_fill,
  'settings': CupertinoIcons.gear_solid,
  'share': CupertinoIcons.share,
  'shield': CupertinoIcons.shield_fill,
  'shield.fill': CupertinoIcons.shield_fill,
  'shield.lefthalf.fill': CupertinoIcons.shield_lefthalf_fill,
  'shield.slash': CupertinoIcons.shield_slash,
  'shield.slash.fill': CupertinoIcons.shield_slash_fill,
  'shift': CupertinoIcons.shift,
  'shift.fill': CupertinoIcons.shift_fill,
  'shippingbox': CupertinoIcons.cube_box_fill,
  'shippingbox.fill': CupertinoIcons.cube_box_fill,
  'sidebar.left': CupertinoIcons.sidebar_left,
  'sidebar.right': CupertinoIcons.sidebar_right,
  'signature': CupertinoIcons.signature,
  'skew': CupertinoIcons.skew,
  'slash.circle': CupertinoIcons.slash_circle,
  'slash.circle.fill': CupertinoIcons.slash_circle_fill,
  'slider.horizontal.3': CupertinoIcons.slider_horizontal_3,
  'slider.horizontal.below.rectangle': CupertinoIcons.slider_horizontal_below_rectangle,
  'sliders': CupertinoIcons.slider_horizontal_3,
  'slowmo': CupertinoIcons.slowmo,
  'smallcircle.circle': CupertinoIcons.smallcircle_circle,
  'smallcircle.circle.fill': CupertinoIcons.smallcircle_circle_fill,
  'smallcircle.filled.circle': CupertinoIcons.smallcircle_fill_circle,
  'smallcircle.filled.circle.fill': CupertinoIcons.smallcircle_fill_circle_fill,
  'smartphone': CupertinoIcons.device_phone_portrait,
  'smiley': CupertinoIcons.smiley,
  'smiley.fill': CupertinoIcons.smiley_fill,
  'smoke': CupertinoIcons.smoke,
  'smoke.fill': CupertinoIcons.smoke_fill,
  'snow': CupertinoIcons.snow,
  'sort.down': CupertinoIcons.sort_down,
  'sort.down.circle': CupertinoIcons.sort_down_circle,
  'sort.down.circle.fill': CupertinoIcons.sort_down_circle_fill,
  'sort.up': CupertinoIcons.sort_up,
  'sort.up.circle': CupertinoIcons.sort_up_circle,
  'sort.up.circle.fill': CupertinoIcons.sort_up_circle_fill,
  'sparkles': CupertinoIcons.sparkles,
  'sparkles.rectangle.stack': CupertinoIcons.rectangle_stack_fill,
  'sparkles.rectangle.stack.fill': CupertinoIcons.rectangle_stack_fill,
  'sparkles.tv': CupertinoIcons.tv_fill,
  'speaker': CupertinoIcons.speaker_fill,
  'speaker.fill': CupertinoIcons.speaker_fill,
  'speaker.slash': CupertinoIcons.speaker_slash,
  'speaker.slash.fill': CupertinoIcons.speaker_slash_fill,
  'speaker.slash.fill.rtl': CupertinoIcons.speaker_slash_fill_rtl,
  'speaker.slash.rtl': CupertinoIcons.speaker_slash_rtl,
  'speaker.wave.1': CupertinoIcons.speaker_1,
  'speaker.wave.1.fill': CupertinoIcons.speaker_1_fill,
  'speaker.wave.2': CupertinoIcons.speaker_2,
  'speaker.wave.2.fill': CupertinoIcons.speaker_2_fill,
  'speaker.wave.3': CupertinoIcons.speaker_3,
  'speaker.wave.3.fill': CupertinoIcons.speaker_3_fill,
  'speaker.zzz': CupertinoIcons.speaker_zzz,
  'speaker.zzz.fill': CupertinoIcons.speaker_zzz_fill,
  'speaker.zzz.fill.rtl': CupertinoIcons.speaker_zzz_fill_rtl,
  'speaker.zzz.rtl': CupertinoIcons.speaker_zzz_rtl,
  'speedometer': CupertinoIcons.speedometer,
  'sportscourt': CupertinoIcons.sportscourt,
  'sportscourt.fill': CupertinoIcons.sportscourt_fill,
  'square': CupertinoIcons.square,
  'square.and.arrow.down': CupertinoIcons.arrow_down_doc,
  'square.and.arrow.up': CupertinoIcons.share,
  'square.and.pencil': CupertinoIcons.square_pencil,
  'square.arrow.down': CupertinoIcons.square_arrow_down,
  'square.arrow.down.fill': CupertinoIcons.square_arrow_down_fill,
  'square.arrow.down.on.square': CupertinoIcons.square_arrow_down_on_square,
  'square.arrow.down.on.square.fill': CupertinoIcons.square_arrow_down_on_square_fill,
  'square.arrow.left': CupertinoIcons.square_arrow_left,
  'square.arrow.left.fill': CupertinoIcons.square_arrow_left_fill,
  'square.arrow.right': CupertinoIcons.square_arrow_right,
  'square.arrow.right.fill': CupertinoIcons.square_arrow_right_fill,
  'square.arrow.up': CupertinoIcons.square_arrow_up,
  'square.arrow.up.fill': CupertinoIcons.square_arrow_up_fill,
  'square.arrow.up.on.square': CupertinoIcons.square_arrow_up_on_square,
  'square.arrow.up.on.square.fill': CupertinoIcons.square_arrow_up_on_square_fill,
  'square.favorites': CupertinoIcons.square_favorites,
  'square.favorites.alt': CupertinoIcons.square_favorites_alt,
  'square.favorites.alt.fill': CupertinoIcons.square_favorites_alt_fill,
  'square.favorites.fill': CupertinoIcons.square_favorites_fill,
  'square.fill': CupertinoIcons.square_fill,
  'square.fill.line.vertical.square': CupertinoIcons.square_fill_line_vertical_square,
  'square.fill.line.vertical.square.fill': CupertinoIcons.square_fill_line_vertical_square_fill,
  'square.fill.on.circle.fill': CupertinoIcons.square_fill_on_circle_fill,
  'square.fill.on.square.fill': CupertinoIcons.square_fill_on_square_fill,
  'square.grid.2x2': CupertinoIcons.square_grid_2x2,
  'square.grid.2x2.fill': CupertinoIcons.square_grid_2x2_fill,
  'square.grid.3x2': CupertinoIcons.square_grid_3x2,
  'square.grid.3x2.fill': CupertinoIcons.square_grid_3x2_fill,
  'square.grid.3x3.fill': CupertinoIcons.square_grid_3x2_fill,
  'square.grid.4x3.fill': CupertinoIcons.square_grid_4x3_fill,
  'square.lefthalf.fill': CupertinoIcons.square_lefthalf_fill,
  'square.line.vertical.square': CupertinoIcons.square_line_vertical_square,
  'square.line.vertical.square.fill': CupertinoIcons.square_line_vertical_square_fill,
  'square.list': CupertinoIcons.square_list,
  'square.list.fill': CupertinoIcons.square_list_fill,
  'square.on.circle': CupertinoIcons.square_on_circle,
  'square.on.square': CupertinoIcons.square_on_square,
  'square.pencil': CupertinoIcons.square_pencil,
  'square.pencil.fill': CupertinoIcons.square_pencil_fill,
  'square.righthalf.fill': CupertinoIcons.square_righthalf_fill,
  'square.split.1x2': CupertinoIcons.square_split_1x2,
  'square.split.1x2.fill': CupertinoIcons.square_split_1x2_fill,
  'square.split.2x1': CupertinoIcons.square_split_2x1,
  'square.split.2x1.fill': CupertinoIcons.square_split_2x1_fill,
  'square.split.2x2': CupertinoIcons.square_split_2x2,
  'square.split.2x2.fill': CupertinoIcons.square_split_2x2_fill,
  'square.stack': CupertinoIcons.square_stack,
  'square.stack.3d.down.dottedline': CupertinoIcons.square_stack_3d_down_dottedline,
  'square.stack.3d.down.right': CupertinoIcons.square_stack_3d_down_right,
  'square.stack.3d.down.right.fill': CupertinoIcons.square_stack_3d_down_right_fill,
  'square.stack.3d.up': CupertinoIcons.square_stack_3d_up,
  'square.stack.3d.up.fill': CupertinoIcons.square_stack_3d_up_fill,
  'square.stack.3d.up.slash': CupertinoIcons.square_stack_3d_up_slash,
  'square.stack.3d.up.slash.fill': CupertinoIcons.square_stack_3d_up_slash_fill,
  'square.stack.fill': CupertinoIcons.square_stack_fill,
  'squares.below.rectangle': CupertinoIcons.squares_below_rectangle,
  'star': CupertinoIcons.star,
  'star.circle': CupertinoIcons.star_circle,
  'star.circle.fill': CupertinoIcons.star_circle_fill,
  'star.fill': CupertinoIcons.star_fill,
  'star.lefthalf.fill': CupertinoIcons.star_lefthalf_fill,
  'star.slash': CupertinoIcons.star_slash,
  'star.slash.fill': CupertinoIcons.star_slash_fill,
  'staroflife': CupertinoIcons.staroflife,
  'staroflife.fill': CupertinoIcons.staroflife_fill,
  'stats': CupertinoIcons.chart_bar_alt_fill,
  'sterlingsign': CupertinoIcons.money_pound,
  'sterlingsign.circle': CupertinoIcons.money_pound_circle,
  'sterlingsign.circle.fill': CupertinoIcons.money_pound_circle_fill,
  'stethoscope': CupertinoIcons.waveform_path_ecg,
  'stethoscope.circle': CupertinoIcons.waveform_path_ecg,
  'stop': CupertinoIcons.stop_fill,
  'stop.circle': CupertinoIcons.stop_circle,
  'stop.circle.fill': CupertinoIcons.stop_circle_fill,
  'stop.fill': CupertinoIcons.stop_fill,
  'stopwatch': CupertinoIcons.stopwatch,
  'stopwatch.fill': CupertinoIcons.stopwatch_fill,
  'strikethrough': CupertinoIcons.strikethrough,
  'suit.club': CupertinoIcons.suit_club,
  'suit.club.fill': CupertinoIcons.suit_club_fill,
  'suit.diamond': CupertinoIcons.suit_diamond,
  'suit.diamond.fill': CupertinoIcons.suit_diamond_fill,
  'suit.heart': CupertinoIcons.suit_heart,
  'suit.heart.fill': CupertinoIcons.suit_heart_fill,
  'suit.spade': CupertinoIcons.suit_spade,
  'suit.spade.fill': CupertinoIcons.suit_spade_fill,
  'sum': CupertinoIcons.sum,
  'sun': CupertinoIcons.sun_max_fill,
  'sun.dust': CupertinoIcons.sun_dust,
  'sun.dust.fill': CupertinoIcons.sun_dust_fill,
  'sun.haze': CupertinoIcons.sun_haze,
  'sun.haze.fill': CupertinoIcons.sun_haze_fill,
  'sun.horizon': CupertinoIcons.sunrise,
  'sun.horizon.fill': CupertinoIcons.sunrise_fill,
  'sun.max': CupertinoIcons.sun_max,
  'sun.max.fill': CupertinoIcons.sun_max_fill,
  'sun.min': CupertinoIcons.sun_min,
  'sun.min.fill': CupertinoIcons.sun_min_fill,
  'sunrise': CupertinoIcons.sunrise,
  'sunrise.fill': CupertinoIcons.sunrise_fill,
  'sunset': CupertinoIcons.sunset,
  'sunset.fill': CupertinoIcons.sunset_fill,
  'sync': CupertinoIcons.arrow_2_circlepath,
  't.bubble': CupertinoIcons.t_bubble,
  't.bubble.fill': CupertinoIcons.t_bubble_fill,
  'table': CupertinoIcons.table,
  'table.badge.more': CupertinoIcons.table_badge_more,
  'table.badge.more.fill': CupertinoIcons.table_badge_more_fill,
  'table.fill': CupertinoIcons.table_fill,
  'tag': CupertinoIcons.tag,
  'tag.circle': CupertinoIcons.tag_circle,
  'tag.circle.fill': CupertinoIcons.tag_circle_fill,
  'tag.fill': CupertinoIcons.tag_fill,
  'tasks': CupertinoIcons.checkmark_circle_fill,
  'terminal': CupertinoIcons.chevron_left_slash_chevron_right,
  'terminal.fill': CupertinoIcons.chevron_left_slash_chevron_right,
  'text.aligncenter': CupertinoIcons.text_aligncenter,
  'text.alignleft': CupertinoIcons.text_alignleft,
  'text.alignright': CupertinoIcons.text_alignright,
  'text.append': CupertinoIcons.text_append,
  'text.badge.checkmark': CupertinoIcons.text_badge_checkmark,
  'text.badge.minus': CupertinoIcons.text_badge_minus,
  'text.badge.plus': CupertinoIcons.text_badge_plus,
  'text.badge.star': CupertinoIcons.text_badge_star,
  'text.badge.xmark': CupertinoIcons.text_badge_xmark,
  'text.bubble': CupertinoIcons.text_bubble,
  'text.bubble.fill': CupertinoIcons.text_bubble_fill,
  'text.cursor': CupertinoIcons.text_cursor,
  'text.insert': CupertinoIcons.text_insert,
  'text.justify': CupertinoIcons.text_justify,
  'text.justifyleft': CupertinoIcons.text_justifyleft,
  'text.justifyright': CupertinoIcons.text_justifyright,
  'text.quote': CupertinoIcons.text_quote,
  'textbox': CupertinoIcons.textbox,
  'textformat': CupertinoIcons.textformat,
  'textformat.123': CupertinoIcons.textformat_123,
  'textformat.abc': CupertinoIcons.textformat_abc,
  'textformat.abc.dottedunderline': CupertinoIcons.textformat_abc_dottedunderline,
  'textformat.alt': CupertinoIcons.textformat_alt,
  'textformat.size': CupertinoIcons.textformat_size,
  'textformat.subscript': CupertinoIcons.textformat_subscript,
  'textformat.superscript': CupertinoIcons.textformat_superscript,
  'theatermasks': CupertinoIcons.sparkles,
  'theatermasks.fill': CupertinoIcons.sparkles,
  'thermometer': CupertinoIcons.thermometer,
  'thermometer.medium': CupertinoIcons.thermometer,
  'thermometer.snowflake': CupertinoIcons.thermometer_snowflake,
  'thermometer.sun': CupertinoIcons.thermometer_sun,
  'ticket': CupertinoIcons.ticket,
  'ticket.fill': CupertinoIcons.ticket_fill,
  'tickets': CupertinoIcons.tickets,
  'tickets.fill': CupertinoIcons.tickets_fill,
  'timelapse': CupertinoIcons.timelapse,
  'timer': CupertinoIcons.timer_fill,
  'timer.fill': CupertinoIcons.timer_fill,
  'today': CupertinoIcons.today,
  'today.fill': CupertinoIcons.today_fill,
  'todo': CupertinoIcons.checkmark_circle_fill,
  'tool': CupertinoIcons.wrench_fill,
  'tools': CupertinoIcons.wrench_fill,
  'tornado': CupertinoIcons.tornado,
  'tortoise': CupertinoIcons.tortoise,
  'tortoise.fill': CupertinoIcons.tortoise_fill,
  'tram.fill': CupertinoIcons.tram_fill,
  'trash': CupertinoIcons.trash,
  'trash.circle': CupertinoIcons.trash_circle,
  'trash.circle.fill': CupertinoIcons.trash_circle_fill,
  'trash.fill': CupertinoIcons.trash_fill,
  'trash.slash': CupertinoIcons.trash_slash,
  'trash.slash.fill': CupertinoIcons.trash_slash_fill,
  'tray': CupertinoIcons.tray,
  'tray.2': CupertinoIcons.tray_2,
  'tray.2.fill': CupertinoIcons.tray_2_fill,
  'tray.arrow.down': CupertinoIcons.tray_arrow_down,
  'tray.arrow.down.fill': CupertinoIcons.tray_arrow_down_fill,
  'tray.arrow.up': CupertinoIcons.tray_arrow_up,
  'tray.arrow.up.fill': CupertinoIcons.tray_arrow_up_fill,
  'tray.fill': CupertinoIcons.tray_fill,
  'tray.full': CupertinoIcons.tray_full,
  'tray.full.fill': CupertinoIcons.tray_full_fill,
  'tree': CupertinoIcons.tree,
  'triangle': CupertinoIcons.triangle,
  'triangle.fill': CupertinoIcons.triangle_fill,
  'triangle.lefthalf.fill': CupertinoIcons.triangle_lefthalf_fill,
  'triangle.righthalf.fill': CupertinoIcons.triangle_righthalf_fill,
  'trophy': CupertinoIcons.rosette,
  'trophy.fill': CupertinoIcons.rosette,
  'tropicalstorm': CupertinoIcons.tropicalstorm,
  'tuningfork': CupertinoIcons.tuningfork,
  'tv': CupertinoIcons.tv,
  'tv.circle': CupertinoIcons.tv_circle,
  'tv.circle.fill': CupertinoIcons.tv_circle_fill,
  'tv.fill': CupertinoIcons.tv_fill,
  'tv.music.note': CupertinoIcons.tv_music_note,
  'tv.music.note.fill': CupertinoIcons.tv_music_note_fill,
  'uiwindow.split.2x1': CupertinoIcons.uiwindow_split_2x1,
  'umbrella': CupertinoIcons.umbrella,
  'umbrella.fill': CupertinoIcons.umbrella_fill,
  'underline': CupertinoIcons.underline,
  'upload.circle': CupertinoIcons.upload_circle,
  'upload.circle.fill': CupertinoIcons.upload_circle_fill,
  'video': CupertinoIcons.videocam,
  'video.circle': CupertinoIcons.videocam_circle,
  'video.circle.fill': CupertinoIcons.videocam_circle_fill,
  'video.fill': CupertinoIcons.videocam_fill,
  'videocam': CupertinoIcons.videocam,
  'videocam.circle': CupertinoIcons.videocam_circle,
  'videocam.circle.fill': CupertinoIcons.videocam_circle_fill,
  'videocam.fill': CupertinoIcons.videocam_fill,
  'view.2d': CupertinoIcons.view_2d,
  'view.3d': CupertinoIcons.view_3d,
  'viewfinder': CupertinoIcons.viewfinder,
  'viewfinder.circle': CupertinoIcons.viewfinder_circle,
  'viewfinder.circle.fill': CupertinoIcons.viewfinder_circle_fill,
  'visionpro': CupertinoIcons.eyeglasses,
  'wand.and.stars': CupertinoIcons.wand_stars,
  'wand.and.stars.inverse': CupertinoIcons.wand_stars_inverse,
  'wand.rays': CupertinoIcons.wand_rays,
  'wand.rays.inverse': CupertinoIcons.wand_rays_inverse,
  'wand.stars': CupertinoIcons.wand_stars,
  'wand.stars.inverse': CupertinoIcons.wand_stars_inverse,
  'warning': CupertinoIcons.exclamationmark_triangle_fill,
  'waveform': CupertinoIcons.waveform,
  'waveform.circle': CupertinoIcons.waveform_circle,
  'waveform.circle.fill': CupertinoIcons.waveform_circle_fill,
  'waveform.path': CupertinoIcons.waveform_path,
  'waveform.path.badge.minus': CupertinoIcons.waveform_path_badge_minus,
  'waveform.path.badge.plus': CupertinoIcons.waveform_path_badge_plus,
  'waveform.path.ecg': CupertinoIcons.waveform_path_ecg,
  'web': CupertinoIcons.globe,
  'wifi': CupertinoIcons.wifi,
  'wifi.exclamationmark': CupertinoIcons.wifi_exclamationmark,
  'wifi.router': CupertinoIcons.wifi,
  'wifi.slash': CupertinoIcons.wifi_slash,
  'wind': CupertinoIcons.wind,
  'wind.snow': CupertinoIcons.snow,
  'wrench': CupertinoIcons.wrench,
  'wrench.and.screwdriver': CupertinoIcons.wrench_fill,
  'wrench.and.screwdriver.fill': CupertinoIcons.wrench_fill,
  'wrench.fill': CupertinoIcons.wrench_fill,
  'xmark': CupertinoIcons.xmark,
  'xmark.circle': CupertinoIcons.xmark_circle,
  'xmark.circle.fill': CupertinoIcons.xmark_circle_fill,
  'xmark.octagon': CupertinoIcons.xmark_octagon,
  'xmark.octagon.fill': CupertinoIcons.xmark_octagon_fill,
  'xmark.rectangle': CupertinoIcons.xmark_rectangle,
  'xmark.rectangle.fill': CupertinoIcons.xmark_rectangle_fill,
  'xmark.seal': CupertinoIcons.xmark_seal,
  'xmark.seal.fill': CupertinoIcons.xmark_seal_fill,
  'xmark.shield': CupertinoIcons.xmark_shield,
  'xmark.shield.fill': CupertinoIcons.xmark_shield_fill,
  'xmark.square': CupertinoIcons.xmark_square,
  'xmark.square.fill': CupertinoIcons.xmark_square_fill,
  'yensign': CupertinoIcons.money_yen,
  'yensign.circle': CupertinoIcons.money_yen_circle,
  'yensign.circle.fill': CupertinoIcons.money_yen_circle_fill,
  'zap': CupertinoIcons.bolt_fill,
  'zoom.in': CupertinoIcons.zoom_in,
  'zoom.out': CupertinoIcons.zoom_out,
  'zzz': CupertinoIcons.zzz,
};


/// Resolves the active [GbUiRenderBackend] for any widget or Mini-App subtree.
abstract final class GrassBagUiAdapter {
  static GbUiRenderBackend of(BuildContext context) {
    return GrassBagUiAdapterScope.maybeOf(context) ?? FlutterImpellerUiBackend.instance;
  }

  /// Total number of exact SF Symbol mappings built into the cross-platform fallback table.
  static int get sfSymbolMapCount => _kSfSymbolMap.length;

  /// Resolves SwiftUI `imageScale` (`small` / `medium` / `large`) to a visual point size.
  static double resolveImageScale(String? rawScale, {double baseSize = 20.0}) {
    return switch ((rawScale ?? '').trim().toLowerCase()) {
      'small' => baseSize * 0.78,
      'large' => baseSize * 1.26,
      _ => baseSize,
    };
  }

  /// Resolves the effective color for fallback vector SF Symbols according to
  /// SwiftUI `symbolRenderingMode` (`monochrome`, `hierarchical`, `palette`, `multicolor`).
  static Color? resolveSymbolFallbackColor({
    required String name,
    String? renderingMode,
    Color? primaryColor,
    List<Color>? paletteColors,
    bool isDark = false,
  }) {
    final mode = (renderingMode ?? 'monochrome').trim().toLowerCase();
    final primary = primaryColor ??
        (paletteColors != null && paletteColors.isNotEmpty
            ? paletteColors.first
            : null);
    switch (mode) {
      case 'palette':
        if (paletteColors != null && paletteColors.isNotEmpty) {
          return paletteColors.first;
        }
        return primary;
      case 'hierarchical':
        return primary?.withValues(alpha: (primary.a * 0.88).clamp(0.0, 1.0));
      case 'multicolor':
        return _resolveMulticolorAccent(name, isDark: isDark) ?? primary;
      default:
        return primary;
    }
  }

  static Color? _resolveMulticolorAccent(String rawName, {required bool isDark}) {
    final key = rawName.trim().toLowerCase().replaceAll('-', '.').replaceAll('_', '.');
    if (key.isEmpty) return null;
    if (key.startsWith('heart') || key.startsWith('trash') || key.startsWith('xmark.circle') || key.startsWith('mic')) {
      return ScriptingHigPalette.red(isDark: isDark);
    }
    if (key.startsWith('star') || key.startsWith('sun') || key.startsWith('bolt') || key.startsWith('exclamationmark.triangle') || key.startsWith('sparkles') || key.startsWith('trophy') || key.startsWith('crown')) {
      return ScriptingHigPalette.yellow(isDark: isDark);
    }
    if (key.startsWith('flame')) {
      return ScriptingHigPalette.orange(isDark: isDark);
    }
    if (key.startsWith('checkmark') || key.startsWith('plus.circle') || key.startsWith('leaf') || key.startsWith('message') || key.startsWith('phone') || key.startsWith('battery.100') || key.startsWith('map')) {
      return ScriptingHigPalette.green(isDark: isDark);
    }
    if (key.startsWith('cloud.sun') || key.startsWith('snowflake') || key.startsWith('wind')) {
      return ScriptingHigPalette.cyan(isDark: isDark);
    }
    if (key.startsWith('folder') || key.startsWith('info.circle') || key.startsWith('wifi') || key.startsWith('drop') || key.startsWith('envelope') || key.startsWith('location') || key.startsWith('globe')) {
      return ScriptingHigPalette.blue(isDark: isDark);
    }
    if (key.startsWith('bell.badge') || key.startsWith('calendar') || key.startsWith('battery.25')) {
      return ScriptingHigPalette.red(isDark: isDark);
    }
    if (key.startsWith('gift')) {
      return ScriptingHigPalette.pink(isDark: isDark);
    }
    return null;
  }

  static const List<String> _kVariantSuffixes = <String>[
    '.fill',
    '.circle.fill',
    '.circle',
    '.square.fill',
    '.square',
    '.rectangle.fill',
    '.rectangle',
    '.slash.fill',
    '.slash',
    '.inset.filled',
    '.inverse',
    '.variable',
    '.rtl',
    '.portrait',
    '.landscape',
  ];

  /// Resolves a semantic icon name or iOS SF Symbol name string (used in Scripting TSX,
  /// `script.json`, and Mini-App / SDUI JSON schemas) to a crisp Cupertino / SF-aligned [IconData].
  ///
  /// Uses a 1,400+ exact SF Symbol table first, then intelligent `.fill` / `.circle` / `.square` /
  /// `.badge.*` / segment variant fallback before falling back to semantic keyword matching.
  static IconData resolveIcon(String? name, {IconData fallback = CupertinoIcons.sparkles}) {
    final raw = (name ?? '').trim().toLowerCase();
    if (raw.isEmpty) return fallback;
    final key = raw.replaceAll('-', '.').replaceAll('_', '.');

    // 1. Exact SF Symbol match (1,400+ entries)
    final direct = _kSfSymbolMap[key];
    if (direct != null) return direct;

    // 2. Toggle `.fill` variant (e.g. `foo.bar` <-> `foo.bar.fill`)
    if (key.endsWith('.fill')) {
      final withoutFill = key.substring(0, key.length - 5);
      final hit = _kSfSymbolMap[withoutFill];
      if (hit != null) return hit;
    } else {
      final hit = _kSfSymbolMap['$key.fill'];
      if (hit != null) return hit;
    }

    // 3. Strip common SF Symbol shape/state suffixes (`.circle`, `.square`, `.rectangle`, `.slash`, etc.)
    for (final suffix in _kVariantSuffixes) {
      if (key.endsWith(suffix) && key.length > suffix.length + 1) {
        final stem = key.substring(0, key.length - suffix.length);
        final hit = _kSfSymbolMap[stem] ?? _kSfSymbolMap['$stem.fill'];
        if (hit != null) return hit;
      }
    }

    // 4. Strip `.badge.*` / `.and.*` / `.with.*` modifiers and progressive right-to-left segments
    final parts = key.split('.');
    if (parts.length >= 2) {
      for (var i = parts.length - 1; i >= 1; i--) {
        final candidate = parts.sublist(0, i).join('.');
        final hit = _kSfSymbolMap[candidate] ?? _kSfSymbolMap['$candidate.fill'];
        if (hit != null) return hit;
      }
    }

    // 5. Semantic keyword fallback for unseen SF Symbols 5/6/7 names
    if (key.contains('tv') || key.contains('film') || key.contains('video')) return CupertinoIcons.film_fill;
    if (key.contains('play')) return CupertinoIcons.play_fill;
    if (key.contains('pause')) return CupertinoIcons.pause_fill;
    if (key.contains('stop')) return CupertinoIcons.stop_fill;
    if (key.contains('search') || key.contains('magnifying')) return CupertinoIcons.search;
    if (key.contains('heart')) return CupertinoIcons.heart_fill;
    if (key.contains('star')) return CupertinoIcons.star_fill;
    if (key.contains('arrow.up') || key.contains('send')) return CupertinoIcons.arrow_up_circle_fill;
    if (key.contains('arrow.down')) return CupertinoIcons.arrow_down_circle_fill;
    if (key.contains('arrow.left')) return CupertinoIcons.arrow_left;
    if (key.contains('arrow.right')) return CupertinoIcons.arrow_right;
    if (key.contains('chevron')) return CupertinoIcons.chevron_right;
    if (key.contains('check')) return CupertinoIcons.checkmark_circle_fill;
    if (key.contains('xmark')) return CupertinoIcons.xmark_circle_fill;
    if (key.contains('trash')) return CupertinoIcons.trash;
    if (key.contains('plus')) return CupertinoIcons.plus_circle_fill;
    if (key.contains('minus')) return CupertinoIcons.minus_circle_fill;
    if (key.contains('chart') || key.contains('graph')) return CupertinoIcons.chart_bar_alt_fill;
    if (key.contains('doc') || key.contains('text')) return CupertinoIcons.doc_text_fill;
    if (key.contains('folder')) return CupertinoIcons.folder_fill;
    if (key.contains('bell')) return CupertinoIcons.bell_fill;
    if (key.contains('person') || key.contains('figure')) return CupertinoIcons.person_fill;
    if (key.contains('gear')) return CupertinoIcons.gear_solid;
    if (key.contains('photo') || key.contains('image')) return CupertinoIcons.photo_fill;
    if (key.contains('camera')) return CupertinoIcons.camera_fill;
    if (key.contains('mic')) return CupertinoIcons.mic_fill;
    if (key.contains('speaker') || key.contains('audio') || key.contains('waveform')) return CupertinoIcons.speaker_2_fill;
    if (key.contains('lock') || key.contains('shield') || key.contains('key')) return CupertinoIcons.lock_shield_fill;
    if (key.contains('calendar')) return CupertinoIcons.calendar;
    if (key.contains('clock') || key.contains('timer') || key.contains('alarm')) return CupertinoIcons.clock_fill;
    if (key.contains('globe') || key.contains('network')) return CupertinoIcons.globe;
    if (key.contains('wifi') || key.contains('antenna')) return CupertinoIcons.wifi;
    if (key.contains('cloud')) return CupertinoIcons.cloud_fill;
    if (key.contains('sun')) return CupertinoIcons.sun_max_fill;
    if (key.contains('moon')) return CupertinoIcons.moon_fill;
    if (key.contains('bolt') || key.contains('battery')) return CupertinoIcons.bolt_fill;
    if (key.contains('flame')) return CupertinoIcons.flame_fill;
    if (key.contains('mail') || key.contains('envelope')) return CupertinoIcons.envelope_fill;
    if (key.contains('message') || key.contains('bubble')) return CupertinoIcons.chat_bubble_2_fill;
    if (key.contains('phone')) return CupertinoIcons.phone_fill;
    if (key.contains('cart') || key.contains('bag')) return CupertinoIcons.bag_fill;
    if (key.contains('creditcard') || key.contains('dollar') || key.contains('banknote')) return CupertinoIcons.creditcard_fill;
    if (key.contains('house') || key.contains('home') || key.contains('building')) return CupertinoIcons.house_fill;
    if (key.contains('book')) return CupertinoIcons.book_fill;
    if (key.contains('map') || key.contains('location') || key.contains('mappin')) return CupertinoIcons.location_fill;
    if (key.contains('eye')) return CupertinoIcons.eye_fill;
    if (key.contains('tag')) return CupertinoIcons.tag_fill;
    if (key.contains('pin')) return CupertinoIcons.pin_fill;
    if (key.contains('flag')) return CupertinoIcons.flag_fill;
    if (key.contains('bookmark')) return CupertinoIcons.bookmark_fill;
    if (key.contains('link')) return CupertinoIcons.link;
    if (key.contains('pencil') || key.contains('paintbrush')) return CupertinoIcons.pencil;
    if (key.contains('wrench') || key.contains('hammer')) return CupertinoIcons.wrench_fill;
    if (key.contains('terminal') || key.contains('code')) return CupertinoIcons.chevron_left_slash_chevron_right;
    if (key.contains('music') || key.contains('headphone')) return CupertinoIcons.music_note_2;
    if (key.contains('gamecontroller')) return CupertinoIcons.gamecontroller_fill;
    if (key.contains('gift')) return CupertinoIcons.gift_fill;
    if (key.contains('car') || key.contains('tram') || key.contains('airplane')) return CupertinoIcons.car_detailed;
    if (key.contains('hand')) return CupertinoIcons.hand_raised_fill;
    if (key.contains('slider')) return CupertinoIcons.slider_horizontal_3;
    if (key.contains('list')) return CupertinoIcons.list_bullet;
    if (key.contains('grid')) return CupertinoIcons.square_grid_2x2_fill;
    if (key.contains('cube') || key.contains('box')) return CupertinoIcons.cube_box_fill;
    if (key.contains('tray') || key.contains('archive')) return CupertinoIcons.archivebox_fill;
    return fallback;
  }

  /// Resolves SwiftUI / Scripting color strings (`blue`, `secondary`, `systemRed`, `#RRGGBB`,
  /// `rgba(...)`) or `{ light, dark }` maps cleanly to a theme-adaptive Flutter [Color].
  ///
  /// When [strictHig] is `true`, semantic UIKit surfaces/labels return exact [ScriptingHigPalette]
  /// iOS HIG colors; otherwise theme-adaptive [GrassBagTokens] surfaces are used while all
  /// system chromatic colors (`teal`, `blue`, `green`, etc.) and `gray`..`gray6` always use
  /// strict [ScriptingHigPalette] values.
  static Color? resolveColor(
    Object? raw,
    GrassBagTokens t, {
    bool strictHig = false,
  }) {
    if (raw == null) return null;
    if (raw is Color) return raw;
    if (raw is Map) {
      if (raw.containsKey('dark') || raw.containsKey('light')) {
        final pick = t.isDark ? (raw['dark'] ?? raw['light']) : (raw['light'] ?? raw['dark']);
        return resolveColor(pick, t, strictHig: strictHig);
      }
      if (raw.containsKey('color') || raw.containsKey('style')) {
        final base = resolveColor(raw['color'] ?? raw['style'], t, strictHig: strictHig);
        if (base != null && raw['opacity'] is num) {
          return base.withValues(alpha: (raw['opacity'] as num).toDouble().clamp(0.0, 1.0));
        }
        return base;
      }
      return null;
    }
    final s = raw.toString().trim();
    if (s.isEmpty) return null;
    final exact = s.toLowerCase();
    if (strictHig) {
      final higDirect = ScriptingHigPalette.resolve(exact, isDark: t.isDark);
      if (higDirect != null) return higDirect;
    }
    // Exact semantic UIKit / SwiftUI colors FIRST (before stripping `system` prefix)
    switch (exact) {
      case 'primary' || 'label':
        return t.text;
      case 'secondary' || 'secondarylabel':
        return t.text2;
      case 'tertiary' || 'tertiarylabel' || 'muted':
        return t.text3;
      case 'quaternary' || 'quaternarylabel' || 'placeholdertext':
        return t.text3.withValues(alpha: 0.62);
      case 'accent' || 'accentcolor' || 'tint':
        return t.primary;
      case 'background' || 'systembackground':
        return t.bgSolid;
      case 'secondarysystembackground' || 'card' || 'surface':
        return t.cardSolid;
      case 'tertiarysystembackground':
        return ScriptingHigPalette.tertiarySystemBackground(isDark: t.isDark);
      case 'systemgroupedbackground' || 'groupedbackground':
        return t.bgGrouped;
      case 'secondarysystemgroupedbackground':
        return t.cardSolid;
      case 'tertiarysystemgroupedbackground':
        return ScriptingHigPalette.tertiarySystemGroupedBackground(isDark: t.isDark);
      case 'fill' || 'systemfill':
        return t.fill1;
      case 'secondarysystemfill':
        return t.fill2;
      case 'tertiarysystemfill':
        return t.fill1.withValues(alpha: 0.72);
      case 'quaternarysystemfill':
        return t.fill1.withValues(alpha: 0.45);
      case 'separator':
        return t.sep;
      case 'opaqueseparator':
        return t.sepStrong;
    }
    // All Apple HIG chromatic colors, system grays (gray..gray6), link, white/black/clear
    final higColor = ScriptingHigPalette.resolve(exact, isDark: t.isDark);
    if (higColor != null) return higColor;
    if (s.startsWith('#')) {
      return GbColorPickerControl.parseHex(s, fallback: t.primary);
    }
    final rgbaMatch = RegExp(
      r'^rgba?\(\s*([0-9.]+)\s*,\s*([0-9.]+)\s*,\s*([0-9.]+)(?:\s*,\s*([0-9.]+))?\s*\)$',
      caseSensitive: false,
    ).firstMatch(s);
    if (rgbaMatch != null) {
      final r = (double.tryParse(rgbaMatch.group(1)!)?.round() ?? 0).clamp(0, 255);
      final g = (double.tryParse(rgbaMatch.group(2)!)?.round() ?? 0).clamp(0, 255);
      final b = (double.tryParse(rgbaMatch.group(3)!)?.round() ?? 0).clamp(0, 255);
      final a = double.tryParse(rgbaMatch.group(4) ?? '1.0')?.clamp(0.0, 1.0) ?? 1.0;
      return Color.fromRGBO(r, g, b, a);
    }
    return null;
  }
}

/// Primary production [GbUiRenderBackend] rendering 100% pure-Flutter Impeller GPU
/// components across Android, iOS, iPadOS, macOS, and Web — ZERO inline `AppKitView`
/// or `UiKitView` PlatformViews so scrolling, clipping, sheets, and Liquid Glass
/// backdrop sampling stay 100% crisp and glitch-free!
class FlutterImpellerUiBackend extends GbUiRenderBackend {
  const FlutterImpellerUiBackend._();

  static const FlutterImpellerUiBackend instance = FlutterImpellerUiBackend._();

  @override
  String get backendId => 'flutter_impeller_v1';

  @override
  bool get usesInlinePlatformViews => false;

  static Color toneColor(GrassBagTokens t, GbSemanticTone tone) => switch (tone) {
        GbSemanticTone.accent => t.primary,
        GbSemanticTone.ok => t.ok,
        GbSemanticTone.warn => t.warn,
        GbSemanticTone.error => t.err,
        GbSemanticTone.muted => t.text3,
        GbSemanticTone.neutral => t.text,
      };

  static Color _styleToneColor(GrassBagIos27Style style, GbSemanticTone tone) =>
      switch (tone) {
        GbSemanticTone.accent => style.primary,
        GbSemanticTone.ok => style.ok,
        GbSemanticTone.warn => style.warn,
        GbSemanticTone.error => style.error,
        GbSemanticTone.muted => style.textMuted,
        GbSemanticTone.neutral => style.text,
      };

  static Color _styleToneSoftColor(
    GrassBagIos27Style style,
    GbSemanticTone tone,
  ) =>
      switch (tone) {
        GbSemanticTone.accent => style.primarySoft,
        GbSemanticTone.ok => style.okSoft,
        GbSemanticTone.warn => style.warnSoft,
        GbSemanticTone.error => style.errorSoft,
        GbSemanticTone.muted || GbSemanticTone.neutral =>
          style.surfaceSecondary,
      };

  @override
  Widget buildSwitch(
    BuildContext context, {
    required bool value,
    required ValueChanged<bool>? onChanged,
    required GrassBagGlassTier tier,
    Color? activeColor,
  }) {
    final style = GrassBagIos27Style.of(context);
    final floatingTier = style.highContrast || style.reduceTransparency || tier == GrassBagGlassTier.solid
        ? GrassBagGlassTier.solid
        : (style.miniTheme?.floatingGlassTier ?? tier);
    if (onChanged != null &&
        floatingTier != GrassBagGlassTier.solid &&
        !GrassBagAppleNativeUi.shouldUseAppleHigControls(context)) {
      return GrassBagGlassSwitch(
        value: value,
        onChanged: onChanged,
        activeColor: activeColor,
        tier: floatingTier,
      );
    }
    final resolvedActive = activeColor ??
        (style.miniTheme != null
            ? style.primary
            : (style.isDark
                ? const Color(0xFF30D158)
                : const Color(0xFF34C759)));
    final resolvedInactive =
        style.isDark ? const Color(0x4DEBEBF5) : const Color(0x363C3C43);
    return GbAppleHigSwitch(
      value: value,
      onChanged: onChanged,
      activeColor: resolvedActive,
      inactiveColor: resolvedInactive,
      compactDesktop: GrassBagAppleNativeUi.isMacOs,
    );
  }

  @override
  Widget buildSlider(
    BuildContext context, {
    required double value,
    required double min,
    required double max,
    required ValueChanged<double>? onChanged,
    ValueChanged<double>? onChangeEnd,
    int? divisions,
    Color? activeColor,
    required GrassBagGlassTier tier,
  }) {
    final style = GrassBagIos27Style.of(context);
    final safeMin = min.isFinite ? min : 0.0;
    final safeMax = (max.isFinite && max > safeMin) ? max : safeMin + 1.0;
    final safeValue = value.isFinite ? value.clamp(safeMin, safeMax).toDouble() : safeMin;
    final floatingTier = style.highContrast || style.reduceTransparency || tier == GrassBagGlassTier.solid
        ? GrassBagGlassTier.solid
        : (style.miniTheme?.floatingGlassTier ?? tier);
    if (onChanged != null &&
        floatingTier != GrassBagGlassTier.solid &&
        !GrassBagAppleNativeUi.shouldUseAppleHigControls(context)) {
      return GrassBagGlassSlider(
        value: safeValue,
        min: safeMin,
        max: safeMax,
        divisions: divisions,
        onChanged: onChanged,
        onChangeEnd: onChangeEnd,
        activeColor: activeColor,
        tier: floatingTier,
      );
    }
    final rawActive = activeColor ?? style.primary;
    final resolvedActive = (style.isDark && rawActive.computeLuminance() > 0.65)
        ? Color.lerp(rawActive, style.surfaceSolid, 0.30)!
        : rawActive;
    final resolvedInactive = style.miniTheme != null
        ? style.surfaceSecondary
        : (style.isDark ? const Color(0x38FFFFFF) : const Color(0x200F172A));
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

  @override
  Widget buildSegmentedControl(
    BuildContext context, {
    required List<String> labels,
    required int selectedIndex,
    required ValueChanged<int> onSelected,
    required GrassBagGlassTier tier,
    double height = 38.0,
  }) {
    final style = GrassBagIos27Style.of(context);
    final floatingTier = style.highContrast || style.reduceTransparency || tier == GrassBagGlassTier.solid
        ? GrassBagGlassTier.solid
        : (style.miniTheme?.floatingGlassTier ?? tier);
    if (GrassBagAppleNativeUi.shouldUseAppleHigControls(context)) {
      return GbMiniAppAvoidanceRegion(
        weight: 3.2,
        label: 'segmented_control',
        child: GbAppleHigSegmentedControl(
          labels: labels,
          selectedIndex: selectedIndex,
          onSelected: onSelected,
          height: height,
          compactDesktop: GrassBagAppleNativeUi.isMacOs,
        ),
      );
    }
    return GbMiniAppAvoidanceRegion(
      weight: 3.2,
      label: 'segmented_control',
      child: GrassBagSegmentedControl(
        labels: labels,
        selectedIndex: selectedIndex,
        onSelected: onSelected,
        tier: floatingTier,
        height: (height - 4.0).clamp(32.0, 40.0),
      ),
    );
  }

  @override
  Widget buildButton(
    BuildContext context, {
    required String label,
    required VoidCallback? onTap,
    required GrassBagGlassTier tier,
    GbButtonVariant variant = GbButtonVariant.secondary,
    IconData? icon,
    double height = 40.0,
    bool loading = false,
    bool expanded = false,
    bool insideGlass = true,
  }) {
    final buttonVariant = switch (variant) {
      GbButtonVariant.primary => GrassBagIos27ButtonStyle.primary,
      GbButtonVariant.danger => GrassBagIos27ButtonStyle.destructive,
      GbButtonVariant.ghost => GrassBagIos27ButtonStyle.ghost,
      GbButtonVariant.secondary => GrassBagIos27ButtonStyle.secondary,
    };
    return GrassBagIos27ActionButton(
      label: label,
      icon: icon,
      height: height,
      variant: buttonVariant,
      loading: loading,
      expanded: expanded,
      enabled: onTap != null,
      onTap: loading ? null : onTap,
    );
  }

  @override
  Widget buildTextField(
    BuildContext context, {
    required TextEditingController controller,
    String? placeholder,
    String? label,
    int maxLines = 1,
    bool obscureText = false,
    ValueChanged<String>? onChanged,
    ValueChanged<String>? onSubmitted,
  }) {
    final style = GrassBagIos27Style.of(context);
    final field = GrassBagTextField(
      controller: controller,
      placeholder: placeholder,
      maxLines: maxLines,
      obscureText: obscureText,
      onChanged: onChanged,
      onSubmitted: onSubmitted,
      insideGlass: true,
    );
    if (label == null || label.trim().isEmpty) return field;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        Padding(
          padding: const EdgeInsets.only(left: 2, bottom: 6),
          child: Text(
            label.trim(),
            style: style.textStyle(
              fontSize: 12.5,
              fontWeight: FontWeight.w600,
              color: style.textSecondary,
            ),
          ),
        ),
        field,
      ],
    );
  }

  @override
  Widget buildChipGroup(
    BuildContext context, {
    required List<String> options,
    required String selected,
    required ValueChanged<String> onSelected,
  }) {
    final style = GrassBagIos27Style.of(context);
    final radius = style.controlRadius();
    final isCapsule = radius >= 900.0;
    final floatingTier = style.highContrast || style.reduceTransparency
        ? GrassBagGlassTier.solid
        : (style.miniTheme?.floatingGlassTier ?? style.glassTier);
    final useGlassChips = floatingTier != GrassBagGlassTier.solid;
    return Wrap(
      spacing: 8,
      runSpacing: 8,
      children: [
        for (final opt in options)
          () {
            final isSel = opt == selected;
            final fg = isSel ? style.onPrimary : style.textSecondary;
            if (useGlassChips) {
              return Semantics(
                button: true,
                selected: isSel,
                label: opt,
                child: GrassBagGlassPillButton(
                  tier: floatingTier,
                  height: 32.0,
                  borderRadius: isCapsule ? 999.0 : radius,
                  clearGlass: false,
                  prominent: isSel,
                  tintColor: isSel ? style.primary : null,
                  padding: const EdgeInsets.symmetric(horizontal: 12),
                  onTap: () => onSelected(opt),
                  child: Text(
                    opt,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: style.textStyle(
                      fontSize: 12.2,
                      fontWeight: isSel ? FontWeight.w600 : FontWeight.w500,
                      letterSpacing: -0.1,
                      color: fg,
                    ),
                  ),
                ),
              );
            }
            final bg = isSel
                ? style.primary
                : (style.surfaceStyle == MiniAppSurfaceStyle.outlined
                    ? style.surfaceSolid
                    : (style.surfaceStyle == MiniAppSurfaceStyle.solid
                        ? style.surfaceSecondary
                        : (style.isDark
                            ? Colors.white.withValues(alpha: 0.08)
                            : Colors.white.withValues(alpha: 0.72))));
            final side = isSel
                ? BorderSide.none
                : BorderSide(color: style.border, width: style.borderWidth);
            final ShapeBorder shape = isCapsule
                ? StadiumBorder(side: side)
                : RoundedSuperellipseBorder(
                    borderRadius: BorderRadius.circular(radius),
                    side: side,
                  );
            return Semantics(
              button: true,
              selected: isSel,
              label: opt,
              child: GrassBagSpringTap(
                onTap: () {
                  GrassBagHaptics.selection();
                  onSelected(opt);
                },
                pressedScale: 0.97,
                borderRadius: isCapsule ? 999.0 : radius,
                child: AnimatedContainer(
                  duration: GrassBagMotion.duration(
                    context,
                    const Duration(milliseconds: 160),
                  ),
                  curve: Curves.easeOutCubic,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 6.5,
                  ),
                  decoration: ShapeDecoration(color: bg, shape: shape),
                  child: Text(
                    opt,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: style.textStyle(
                      fontSize: 12.2,
                      fontWeight: isSel ? FontWeight.w600 : FontWeight.w500,
                      letterSpacing: -0.1,
                      color: fg,
                    ),
                  ),
                ),
              ),
            );
          }(),
      ],
    );
  }

  @override
  Widget buildCard(
    BuildContext context, {
    required Widget child,
    double borderRadius = 20.0,
    EdgeInsetsGeometry padding = const EdgeInsets.all(14),
    bool elevated = false,
  }) {
    final style = GrassBagIos27Style.of(context);
    final resolvedPadding = (padding == const EdgeInsets.all(14) &&
            style.miniTheme != null &&
            style.miniTheme!.density != MiniAppDensity.regular)
        ? EdgeInsets.all(style.miniTheme!.spacing.cardPadding)
        : padding;
    return GrassBagNeutralGlassCard(
      borderRadius: style.scaleRadius(borderRadius),
      padding: resolvedPadding,
      child: child,
    );
  }

  @override
  Widget buildBadge(
    BuildContext context, {
    required String label,
    GbSemanticTone tone = GbSemanticTone.neutral,
  }) {
    final style = GrassBagIos27Style.of(context);
    final rawColor = _styleToneColor(style, tone);
    final isNeutral =
        tone == GbSemanticTone.neutral || tone == GbSemanticTone.muted;
    final Color bg;
    final Color borderCol;
    if (style.surfaceStyle == MiniAppSurfaceStyle.outlined) {
      bg = style.surfaceSolid;
      borderCol = isNeutral
          ? style.border
          : rawColor.withValues(alpha: style.isDark ? 0.42 : 0.34);
    } else if (style.surfaceStyle == MiniAppSurfaceStyle.solid) {
      bg = isNeutral
          ? style.surfaceSecondary
          : Color.alphaBlend(
              rawColor.withValues(alpha: style.isDark ? 0.20 : 0.12),
              style.surfaceSolid,
            );
      borderCol = isNeutral
          ? style.border
          : rawColor.withValues(
              alpha: style.highContrast ? 0.55 : (style.isDark ? 0.30 : 0.22),
            );
    } else {
      bg = isNeutral
          ? (style.isDark
              ? Colors.white.withValues(alpha: 0.10)
              : const Color(0x0E122436))
          : rawColor.withValues(alpha: style.isDark ? 0.18 : 0.11);
      borderCol = isNeutral
          ? style.border
          : rawColor.withValues(alpha: style.isDark ? 0.28 : 0.18);
    }

    final effectiveSurface = Color.alphaBlend(bg, style.surfaceSolid);
    final fg = MiniAppThemeColorUtils.ensureContrast(
      isNeutral
          ? (tone == GbSemanticTone.muted ? style.textMuted : style.textSecondary)
          : (style.isDark ? Color.lerp(rawColor, Colors.white, 0.20)! : rawColor),
      effectiveSurface,
      minRatio: style.highContrast
          ? MiniAppThemeColorUtils.kWcagAaaContrast
          : MiniAppThemeColorUtils.kWcagAaContrast,
    );
    final badgeRadius = style.preset == MiniAppThemePreset.minimalFlat
        ? style.scaleRadius(8.0)
        : 999.0;
    final ShapeBorder shape = badgeRadius >= 900.0
        ? StadiumBorder(
            side: BorderSide(color: borderCol, width: style.borderWidth),
          )
        : RoundedSuperellipseBorder(
            borderRadius: BorderRadius.circular(badgeRadius),
            side: BorderSide(color: borderCol, width: style.borderWidth),
          );

    return Align(
      alignment: Alignment.centerLeft,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 9.5, vertical: 4),
        decoration: ShapeDecoration(color: bg, shape: shape),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (!isNeutral) ...[
              Container(
                width: 5.5,
                height: 5.5,
                decoration: BoxDecoration(color: fg, shape: BoxShape.circle),
              ),
              const SizedBox(width: 5.5),
            ],
            Flexible(
              child: Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: style.textStyle(
                  fontSize: 11.8,
                  fontWeight: FontWeight.w600,
                  letterSpacing: -0.05,
                  color: fg,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  @override
  Widget buildProgress(
    BuildContext context, {
    required double ratio,
    String? label,
    GbSemanticTone tone = GbSemanticTone.accent,
  }) {
    final style = GrassBagIos27Style.of(context);
    final clamped = ratio.isFinite ? ratio.clamp(0.0, 1.0).toDouble() : 0.0;
    final barColor = tone == GbSemanticTone.neutral
        ? style.primary
        : _styleToneColor(style, tone);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        if (label != null && label.isNotEmpty) ...[
          Row(
            children: [
              Expanded(
                child: Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: style.textStyle(
                    fontSize: 12.5,
                    color: style.textSecondary,
                  ),
                ),
              ),
              const SizedBox(width: 8),
              Text(
                '${(clamped * 100).round()}%',
                style: style.textStyle(
                  fontSize: 12.0,
                  fontWeight: FontWeight.w600,
                  fontFeatures: const [FontFeature.tabularFigures()],
                  color: barColor,
                ),
              ),
            ],
          ),
          const SizedBox(height: 7),
        ],
        GrassBagProgressBar(
          value: clamped,
          height: 6.5,
          trackColor: style.surfaceSecondary,
          color: barColor,
        ),
      ],
    );
  }

  @override
  Widget buildAlert(
    BuildContext context, {
    String? title,
    required String message,
    GbSemanticTone tone = GbSemanticTone.warn,
  }) {
    final style = GrassBagIos27Style.of(context);
    final accent = switch (tone) {
      GbSemanticTone.ok => style.ok,
      GbSemanticTone.error => style.error,
      GbSemanticTone.warn => style.warn,
      GbSemanticTone.accent ||
      GbSemanticTone.neutral ||
      GbSemanticTone.muted =>
        style.primary,
    };
    final softBg = switch (tone) {
      GbSemanticTone.ok => style.okSoft,
      GbSemanticTone.error => style.errorSoft,
      GbSemanticTone.warn => style.warnSoft,
      GbSemanticTone.accent ||
      GbSemanticTone.neutral ||
      GbSemanticTone.muted =>
        style.primarySoft,
    };
    final icon = switch (tone) {
      GbSemanticTone.ok => CupertinoIcons.checkmark_circle_fill,
      GbSemanticTone.error => CupertinoIcons.exclamationmark_triangle_fill,
      GbSemanticTone.accent ||
      GbSemanticTone.neutral ||
      GbSemanticTone.muted =>
        CupertinoIcons.info_circle_fill,
      GbSemanticTone.warn => CupertinoIcons.exclamationmark_circle_fill,
    };

    final bg = style.surfaceStyle == MiniAppSurfaceStyle.outlined
        ? style.surfaceSolid
        : (style.surfaceStyle == MiniAppSurfaceStyle.solid
            ? Color.alphaBlend(
                accent.withValues(alpha: style.isDark ? 0.15 : 0.08),
                style.surfaceSolid,
              )
            : softBg);
    final borderCol = accent.withValues(
      alpha: style.highContrast
          ? 0.62
          : (style.surfaceStyle == MiniAppSurfaceStyle.outlined
              ? 0.36
              : (style.isDark ? 0.28 : 0.18)),
    );

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 11),
      decoration: ShapeDecoration(
        color: bg,
        shape: RoundedSuperellipseBorder(
          borderRadius: BorderRadius.circular(style.scaleRadius(16.0)),
          side: BorderSide(color: borderCol, width: style.borderWidth),
        ),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          GrassBagFrostedIconBadge(
            icon: icon,
            accent: accent,
            size: 30.0,
            iconSize: 15.0,
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                if (title != null && title.isNotEmpty)
                  Text(
                    title,
                    style: style.textStyle(
                      fontSize: 13.5,
                      fontWeight: FontWeight.w600,
                      letterSpacing: -0.15,
                      color: style.text,
                    ),
                  ),
                if (message.isNotEmpty) ...[
                  if (title != null && title.isNotEmpty)
                    const SizedBox(height: 2.5),
                  Text(
                    message,
                    style: style.textStyle(
                      fontSize: 12.2,
                      height: style.bodyLineHeight,
                      color: (title != null && title.isNotEmpty)
                          ? style.textSecondary
                          : style.text,
                    ),
                  ),
                ],
              ],
            ),
          ),
        ],
      ),
    );
  }

  @override
  Widget buildMetric(
    BuildContext context, {
    required String label,
    required String value,
    String? delta,
    GbSemanticTone tone = GbSemanticTone.neutral,
  }) {
    final style = GrassBagIos27Style.of(context);
    final rawTone = _styleToneColor(style, tone);
    final isNeutral =
        tone == GbSemanticTone.neutral || tone == GbSemanticTone.muted;
    final valueColor = isNeutral
        ? style.text
        : MiniAppThemeColorUtils.ensureContrast(
            style.isDark ? Color.lerp(rawTone, Colors.white, 0.16)! : rawTone,
            style.surfaceSolid,
            minRatio: MiniAppThemeColorUtils.kWcagAaContrast,
          );
    final deltaSoft = _styleToneSoftColor(style, tone);

    return GrassBagNeutralGlassCard(
      borderRadius: style.scaleRadius(18.0),
      padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              if (!isNeutral) ...[
                Container(
                  width: 6,
                  height: 6,
                  decoration: BoxDecoration(
                    color: valueColor,
                    shape: BoxShape.circle,
                  ),
                ),
                const SizedBox(width: 6),
              ],
              Expanded(
                child: Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: style.textStyle(
                    fontSize: 11.8,
                    fontWeight: FontWeight.w500,
                    color: style.textMuted,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 6),
          Text(
            value,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: style.textStyle(
              fontSize: 18.5,
              fontWeight: FontWeight.w700,
              letterSpacing: -0.35,
              fontFeatures: const [FontFeature.tabularFigures()],
              color: valueColor,
            ),
          ),
          if (delta != null && delta.isNotEmpty) ...[
            const SizedBox(height: 5),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 6.5, vertical: 2),
              decoration: ShapeDecoration(
                color: isNeutral ? style.surfaceSecondary : deltaSoft,
                shape: const StadiumBorder(),
              ),
              child: Text(
                delta,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: style.textStyle(
                  fontSize: 11.0,
                  fontWeight: FontWeight.w600,
                  fontFeatures: const [FontFeature.tabularFigures()],
                  color: isNeutral ? style.textSecondary : valueColor,
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }

  @override
  Widget buildListTile(
    BuildContext context, {
    Widget? leading,
    required String title,
    String? subtitle,
    Widget? trailing,
    bool showChevron = false,
    VoidCallback? onTap,
  }) {
    final style = GrassBagIos27Style.of(context);
    return GrassBagListTile(
      leading: leading,
      title: Text(
        title,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: style.textStyle(
          fontSize: 14.8,
          fontWeight: FontWeight.w500,
          color: style.text,
        ),
      ),
      subtitle: (subtitle != null && subtitle.isNotEmpty)
          ? Text(
              subtitle,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: style.textStyle(
                fontSize: 12.2,
                color: style.textMuted,
              ),
            )
          : null,
      trailing: trailing,
      showChevron: showChevron,
      onTap: onTap,
    );
  }

  @override
  Widget buildEmptyState(
    BuildContext context, {
    required IconData icon,
    required String title,
    String? subtitle,
    String? actionLabel,
    VoidCallback? onAction,
    required GrassBagGlassTier tier,
  }) {
    final style = GrassBagIos27Style.of(context);
    return GrassBagFramelessEmptyState(
      icon: icon,
      title: title,
      subtitle: subtitle,
      actionLabel: actionLabel,
      onAction: onAction,
      primaryAction: true,
      tier: style.miniTheme?.glassTier ?? tier,
    );
  }

  @override
  Widget buildStepper(
    BuildContext context, {
    required num value,
    num min = 0,
    num max = 100,
    num step = 1,
    String? label,
    String unit = '',
    required ValueChanged<num>? onChanged,
  }) {
    return GbAppleHigStepper(
      value: value,
      min: min,
      max: max,
      step: step,
      label: label,
      unit: unit,
      onChanged: onChanged,
    );
  }

  @override
  Widget buildGauge(
    BuildContext context, {
    required double value,
    double min = 0.0,
    double max = 100.0,
    String? label,
    String? currentValueLabel,
    String? minLabel,
    String? maxLabel,
    Color? color,
    double size = 76.0,
    bool linear = false,
  }) {
    return GbCircularGauge(
      value: value,
      min: min,
      max: max,
      label: label,
      currentValueLabel: currentValueLabel,
      minLabel: minLabel,
      maxLabel: maxLabel,
      color: color,
      size: size,
      linear: linear,
    );
  }

  @override
  Widget buildPicker(
    BuildContext context, {
    String? title,
    required List<GbPickerOption> options,
    required String selectedValue,
    required ValueChanged<String>? onChanged,
    String style = 'menu',
    required GrassBagGlassTier tier,
  }) {
    if (style == 'segmented' && options.isNotEmpty) {
      final idx = options.indexWhere((o) => o.value == selectedValue);
      return buildSegmentedControl(
        context,
        labels: [for (final o in options) o.label],
        selectedIndex: idx >= 0 ? idx : 0,
        tier: tier,
        onSelected: (nextIdx) => onChanged?.call(options[nextIdx].value),
      );
    }
    return GbPickerControl(
      title: title,
      options: options,
      selectedValue: selectedValue,
      onChanged: onChanged,
      style: style,
      tier: tier,
    );
  }

  @override
  Widget buildDatePicker(
    BuildContext context, {
    String? title,
    required DateTime value,
    required ValueChanged<DateTime>? onChanged,
    String mode = 'date',
    required GrassBagGlassTier tier,
  }) {
    return GbDatePickerControl(
      title: title,
      value: value,
      onChanged: onChanged,
      mode: mode,
      tier: tier,
    );
  }

  @override
  Widget buildColorPicker(
    BuildContext context, {
    String? title,
    required String hexColor,
    required ValueChanged<String>? onChanged,
  }) {
    return GbColorPickerControl(
      title: title,
      hexColor: hexColor,
      onChanged: onChanged,
    );
  }

  @override
  Widget buildDisclosure(
    BuildContext context, {
    required String title,
    String? subtitle,
    IconData? icon,
    bool initiallyExpanded = false,
    required Widget child,
  }) {
    return GbDisclosureGroup(
      title: title,
      subtitle: subtitle,
      icon: icon,
      initiallyExpanded: initiallyExpanded,
      child: child,
    );
  }

  @override
  Widget buildSearchBar(
    BuildContext context, {
    required String value,
    String placeholder = '搜索…',
    required ValueChanged<String> onChanged,
    ValueChanged<String>? onSubmitted,
  }) {
    return GbSearchBar(
      value: value,
      placeholder: placeholder,
      onChanged: onChanged,
      onSubmitted: onSubmitted,
    );
  }

  @override
  Widget buildSparkline(
    BuildContext context, {
    required List<double> values,
    Color? color,
    double height = 48.0,
    bool filled = true,
  }) {
    return GbSparklineChart(
      values: values,
      color: color,
      height: height,
      filled: filled,
    );
  }

  @override
  Widget buildChart(
    BuildContext context, {
    required List<GbChartDatum> data,
    String kind = 'bar',
    String? title,
    double height = 170.0,
    Color? accent,
    double? ruleValue,
    String? ruleLabel,
  }) {
    return GbMiniChartView(
      data: data,
      kind: kind,
      title: title,
      height: height,
      accent: accent,
      ruleValue: ruleValue,
      ruleLabel: ruleLabel,
    );
  }

  @override
  Widget buildTimeline(
    BuildContext context, {
    required List<GbTimelineEntry> entries,
  }) {
    return GbTimelineView(entries: entries);
  }

  @override
  Widget buildAvatar(
    BuildContext context, {
    String label = 'GB',
    String? imageUrl,
    double size = 40.0,
    Color? color,
    bool online = false,
  }) {
    return GbAvatarBadge(
      label: label,
      imageUrl: imageUrl,
      size: size,
      color: color,
      online: online,
    );
  }

  @override
  Widget buildQrCode(
    BuildContext context, {
    required String data,
    double size = 168.0,
    Color? foregroundColor,
    Color? backgroundColor,
    String? caption,
  }) {
    return GbQrCodeView(
      data: data,
      size: size,
      foregroundColor: foregroundColor ?? const Color(0xFF0F172A),
      backgroundColor: backgroundColor ?? Colors.white,
      caption: caption,
    );
  }

  @override
  Widget buildCodeBlock(
    BuildContext context, {
    required String code,
    String language = '',
    VoidCallback? onCopied,
  }) {
    return GbCodeBlockView(
      code: code,
      language: language,
      onCopied: onCopied,
    );
  }

  @override
  Widget buildShape(
    BuildContext context, {
    required String kind,
    double? width,
    double? height,
    double cornerRadius = 12.0,
    Color? fillColor,
    Color? strokeColor,
    double strokeWidth = 0.0,
    Widget? child,
  }) {
    return GbVectorShape(
      kind: kind,
      width: width,
      height: height,
      cornerRadius: cornerRadius,
      fillColor: fillColor,
      strokeColor: strokeColor,
      strokeWidth: strokeWidth,
      child: child,
    );
  }

  @override
  Widget buildTtsBar(
    BuildContext context, {
    required String text,
    String title = '语音朗读',
  }) {
    return GbTtsAudioBar(text: text, title: title);
  }

  @override
  Widget buildWebView(
    BuildContext context, {
    required String htmlOrUrl,
    double height = 280.0,
    bool isUrl = false,
  }) {
    final t = GrassBagTokens.of(context);
    return ClipRRect(
      borderRadius: BorderRadius.circular(16),
      child: SizedBox(
        height: height.clamp(120.0, 640.0),
        child: HtmlWebPreviewPane(
          html: isUrl ? '' : htmlOrUrl,
          url: isUrl ? htmlOrUrl : null,
          isDark: t.isDark,
        ),
      ),
    );
  }

  @override
  Widget buildMermaid(
    BuildContext context, {
    required String source,
    double height = 240.0,
  }) {
    return ClipRRect(
      borderRadius: BorderRadius.circular(16),
      child: SizedBox(
        height: height.clamp(120.0, 520.0),
        child: MermaidDiagramPreviewPane(source: source, interactive: true),
      ),
    );
  }

  @override
  Widget buildSvg(
    BuildContext context, {
    required String svgMarkup,
    double height = 180.0,
  }) {
    final t = GrassBagTokens.of(context);
    return ClipRRect(
      borderRadius: BorderRadius.circular(16),
      child: SizedBox(
        height: height.clamp(80.0, 480.0),
        child: SvgVectorPreviewPane(svgMarkup: svgMarkup, isDark: t.isDark),
      ),
    );
  }

  @override
  Widget buildCanvas(
    BuildContext context, {
    required List<Map<String, dynamic>> commands,
    double? width,
    double height = 180.0,
    Color? backgroundColor,
    double cornerRadius = 16.0,
  }) {
    return GbCanvasView(
      commands: commands,
      width: width,
      height: height,
      backgroundColor: backgroundColor,
      cornerRadius: cornerRadius,
    );
  }

  @override
  Widget buildDataTable(
    BuildContext context, {
    required List<GbTableColumn> columns,
    required List<Map<String, Object?>> rows,
    bool sortable = true,
    bool striped = true,
    String emptyText = '暂无数据',
    void Function(Map<String, Object?> row, int index)? onRowTap,
  }) {
    return GbDataTableView(
      columns: columns,
      rows: rows,
      sortable: sortable,
      striped: striped,
      emptyText: emptyText,
      onRowTap: onRowTap,
    );
  }

  @override
  Widget buildLiveActivity(
    BuildContext context, {
    required String title,
    String? subtitle,
    String? leadingText,
    String? trailingText,
    String? badge,
    double? progress,
    Color? accent,
    IconData icon = CupertinoIcons.sparkles,
    bool compact = false,
  }) {
    return GbLiveActivityCard(
      title: title,
      subtitle: subtitle,
      leadingText: leadingText,
      trailingText: trailingText,
      badge: badge,
      progress: progress,
      accent: accent,
      icon: icon.codePoint == 0 ? CupertinoIcons.sparkles : icon,
      compact: compact,
    );
  }

  @override
  Widget buildGradient(
    BuildContext context, {
    required List<Color> colors,
    String kind = 'linear',
    AlignmentGeometry begin = Alignment.topLeft,
    AlignmentGeometry end = Alignment.bottomRight,
    double? width,
    double? height,
    double cornerRadius = 14.0,
    Widget? child,
  }) {
    return GbGradientBox(
      colors: colors,
      kind: kind,
      begin: begin,
      end: end,
      width: width,
      height: height,
      cornerRadius: cornerRadius,
      child: child,
    );
  }

  @override
  Widget buildTimerText(
    BuildContext context, {
    required DateTime targetDate,
    String mode = 'countdown',
    TextStyle? style,
    VoidCallback? onComplete,
  }) {
    return GbCountdownTimerText(
      targetDate: targetDate,
      mode: mode,
      style: style,
      onComplete: onComplete,
    );
  }

  @override
  Widget buildRatingStars(
    BuildContext context, {
    required int value,
    int max = 5,
    double size = 24.0,
    Color? color,
    ValueChanged<int>? onChanged,
  }) {
    return GbRatingStars(
      value: value,
      max: max,
      size: size,
      color: color,
      onChanged: onChanged,
    );
  }
}

// ---------------------------------------------------------------------------
// Pure-Flutter Impeller Apple HIG Controls (ZERO PlatformView bugs!)
// ---------------------------------------------------------------------------

/// Crisp, scroll-safe, clip-safe Apple HIG capsule toggle switch rendered purely on
/// Flutter Impeller (macOS `42×24`, iOS/iPadOS `52×30`) with spring thumb physics,
/// press elongation, hover pointer feedback, and zero `AppKitView` / `UiKitView` glitches.
class GbAppleHigSwitch extends StatefulWidget {
  const GbAppleHigSwitch({
    super.key,
    required this.value,
    required this.onChanged,
    required this.activeColor,
    required this.inactiveColor,
    this.compactDesktop = false,
  });

  final bool value;
  final ValueChanged<bool>? onChanged;
  final Color activeColor;
  final Color inactiveColor;
  final bool compactDesktop;

  @override
  State<GbAppleHigSwitch> createState() => _GbAppleHigSwitchState();
}

class _GbAppleHigSwitchState extends State<GbAppleHigSwitch> {
  bool _pressed = false;
  bool _hovered = false;
  double _dragDx = 0.0;

  void _toggle() {
    final cb = widget.onChanged;
    if (cb == null) return;
    HapticFeedback.lightImpact();
    cb(!widget.value);
  }

  @override
  Widget build(BuildContext context) {
    final style = GrassBagIos27Style.of(context);
    final isDark = style.isDark;
    final highContrast = style.highContrast;
    final reduceTransparency = style.reduceTransparency;
    final reduceMotion =
        style.reduceMotion || MediaQuery.disableAnimationsOf(context);
    final enabled = widget.onChanged != null;
    final trackW = widget.compactDesktop ? 40.0 : 51.0;
    final trackH = widget.compactDesktop ? 22.0 : 31.0;
    const pad = 2.0;
    final baseThumbH = trackH - pad * 2;
    final thumbW = _pressed ? baseThumbH + (widget.compactDesktop ? 4.0 : 6.0) : baseThumbH;
    final baseTrackColor = widget.value ? widget.activeColor : widget.inactiveColor;
    final opaqueTrackFallback = widget.value
        ? baseTrackColor.withValues(alpha: 1.0)
        : (isDark
            ? Color.lerp(style.surfaceSolid, Colors.white, highContrast ? 0.22 : 0.14)!
            : Color.lerp(Colors.white, Colors.black, highContrast ? 0.28 : 0.18)!);
    final resolvedTrackColor = (highContrast || reduceTransparency) && baseTrackColor.a < 0.99
        ? opaqueTrackFallback
        : baseTrackColor;
    final bg = Color.lerp(
      resolvedTrackColor,
      Colors.white,
      _hovered && enabled ? 0.06 : 0.0,
    )!;
    final effectiveBg = enabled ? bg : bg.withValues(alpha: bg.a * 0.48);
    final trackSide = highContrast
        ? BorderSide(
            color: widget.value
                ? (isDark
                    ? Colors.white.withValues(alpha: 0.72)
                    : Colors.black.withValues(alpha: 0.55))
                : style.borderStrong,
            width: 1.0,
          )
        : reduceTransparency
            ? BorderSide(
                color: style.borderStrong.withValues(alpha: isDark ? 0.55 : 0.45),
                width: 0.75,
              )
            : BorderSide(
                color: isDark
                    ? Colors.white.withValues(alpha: widget.value ? 0.14 : 0.10)
                    : Colors.black.withValues(alpha: widget.value ? 0.06 : 0.08),
                width: 0.5,
              );
    final thumbSide = highContrast
        ? BorderSide(
            color: isDark
                ? Colors.white.withValues(alpha: 0.90)
                : Colors.black.withValues(alpha: 0.60),
            width: 1.0,
          )
        : reduceTransparency
            ? BorderSide(
                color: isDark
                    ? Colors.white.withValues(alpha: 0.24)
                    : Colors.black.withValues(alpha: 0.16),
                width: 0.6,
              )
            : BorderSide(
                color: isDark
                    ? Colors.white.withValues(alpha: 0.20)
                    : Colors.black.withValues(alpha: 0.06),
                width: 0.5,
              );
    final thumbShadows = (isDark || highContrast)
        ? null
        : const [
            BoxShadow(
              color: Color(0x0E000000),
              blurRadius: 2.0,
              offset: Offset(0, 1.0),
            ),
          ];
    final trackDuration =
        reduceMotion ? Duration.zero : const Duration(milliseconds: 190);
    final alignDuration =
        reduceMotion ? Duration.zero : const Duration(milliseconds: 210);
    final thumbDuration =
        reduceMotion ? Duration.zero : const Duration(milliseconds: 130);

    return Semantics(
      toggled: widget.value,
      enabled: enabled,
      child: MouseRegion(
        cursor: enabled ? SystemMouseCursors.click : SystemMouseCursors.basic,
        onEnter: (_) => setState(() => _hovered = true),
        onExit: (_) => setState(() => _hovered = false),
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTapDown: enabled ? (_) => setState(() => _pressed = true) : null,
          onTapUp: enabled
              ? (_) {
                  setState(() => _pressed = false);
                  _toggle();
                }
              : null,
          onTapCancel: () => setState(() => _pressed = false),
          onHorizontalDragStart: enabled
              ? (_) {
                  _dragDx = 0.0;
                  setState(() => _pressed = true);
                }
              : null,
          onHorizontalDragUpdate: enabled
              ? (d) {
                  _dragDx += d.delta.dx;
                }
              : null,
          onHorizontalDragEnd: enabled
              ? (d) {
                  setState(() => _pressed = false);
                  final vx = d.primaryVelocity ?? 0.0;
                  bool? next;
                  if (_dragDx >= 10.0 || vx > 240.0) {
                    next = true;
                  } else if (_dragDx <= -10.0 || vx < -240.0) {
                    next = false;
                  }
                  _dragDx = 0.0;
                  if (next != null && next != widget.value) {
                    HapticFeedback.lightImpact();
                    widget.onChanged?.call(next);
                  }
                }
              : null,
          onHorizontalDragCancel: () {
            _dragDx = 0.0;
            if (mounted) setState(() => _pressed = false);
          },
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 4, horizontal: 2),
            child: AnimatedContainer(
              duration: trackDuration,
              curve: Curves.easeOutCubic,
              width: trackW,
              height: trackH,
              padding: EdgeInsets.all(pad),
              decoration: ShapeDecoration(
                color: effectiveBg,
                shape: StadiumBorder(side: trackSide),
              ),
              child: AnimatedAlign(
                duration: alignDuration,
                curve: reduceMotion ? Curves.linear : Curves.easeOutBack,
                alignment: widget.value ? Alignment.centerRight : Alignment.centerLeft,
                child: AnimatedContainer(
                  duration: thumbDuration,
                  curve: Curves.easeOutCubic,
                  width: thumbW,
                  height: baseThumbH,
                  decoration: ShapeDecoration(
                    color: enabled ? Colors.white : Colors.white.withValues(alpha: 0.78),
                    shape: StadiumBorder(side: thumbSide),
                    shadows: thumbShadows,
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

/// Crisp, scroll-safe pure-Flutter Apple HIG slider replacing embedded `NSSlider` / `UISlider`.
class GbAppleHigSlider extends StatefulWidget {
  const GbAppleHigSlider({
    super.key,
    required this.value,
    required this.min,
    required this.max,
    required this.activeColor,
    required this.inactiveColor,
    required this.onChanged,
    this.onChangeEnd,
    this.divisions,
    this.compactDesktop = false,
  });

  final double value;
  final double min;
  final double max;
  final Color activeColor;
  final Color inactiveColor;
  final ValueChanged<double>? onChanged;
  final ValueChanged<double>? onChangeEnd;
  final int? divisions;
  final bool compactDesktop;

  @override
  State<GbAppleHigSlider> createState() => _GbAppleHigSliderState();
}

class _GbAppleHigSliderState extends State<GbAppleHigSlider> {
  bool _dragging = false;
  bool _hovered = false;
  int? _lastStep;

  double get _safeMax => widget.max > widget.min ? widget.max : widget.min + 1.0;

  double _resolveFromDx(double dx, double width, bool isRtl) {
    final thumbR = widget.compactDesktop ? 9.5 : 12.0;
    final usable = math.max(1.0, width - thumbR * 2);
    final raw = ((dx - thumbR) / usable).clamp(0.0, 1.0);
    final norm = isRtl ? 1.0 - raw : raw;
    var next = widget.min + norm * (_safeMax - widget.min);
    final div = widget.divisions;
    if (div != null && div > 0) {
      final step = (_safeMax - widget.min) / div;
      final stepIdx = ((next - widget.min) / step).round().clamp(0, div);
      if (_lastStep != null && _lastStep != stepIdx) {
        HapticFeedback.selectionClick();
      }
      _lastStep = stepIdx;
      next = widget.min + stepIdx * step;
    }
    return next.clamp(widget.min, _safeMax);
  }

  @override
  Widget build(BuildContext context) {
    final enabled = widget.onChanged != null;
    final style = GrassBagIos27Style.of(context);
    final isDark = style.isDark;
    final highContrast = style.highContrast;
    final reduceTransparency = style.reduceTransparency;
    final reduceMotion =
        style.reduceMotion || MediaQuery.disableAnimationsOf(context);
    final norm = ((widget.value.clamp(widget.min, _safeMax) - widget.min) /
            (_safeMax - widget.min))
        .clamp(0.0, 1.0);
    final height = widget.compactDesktop ? 30.0 : 38.0;
    final trackH = widget.compactDesktop ? 4.0 : 4.5;
    final thumbD = widget.compactDesktop
        ? (_dragging ? 20.0 : (_hovered ? 18.5 : 17.5))
        : (_dragging ? 29.0 : 26.5);
    final thumbR = widget.compactDesktop ? 10.0 : 14.0;
    final effectiveInactive = (highContrast || reduceTransparency) &&
            widget.inactiveColor.a < 0.99
        ? (isDark
            ? Color.lerp(style.surfaceSolid, Colors.white, highContrast ? 0.22 : 0.14)!
            : Color.lerp(Colors.white, Colors.black, highContrast ? 0.24 : 0.15)!)
        : widget.inactiveColor;
    final trackSide = highContrast
        ? BorderSide(color: style.borderStrong, width: 1.0)
        : reduceTransparency
            ? BorderSide(
                color: style.borderStrong.withValues(alpha: isDark ? 0.50 : 0.40),
                width: 0.6,
              )
            : BorderSide.none;
    final activeTrackSide = highContrast
        ? BorderSide(
            color: isDark
                ? Colors.white.withValues(alpha: 0.55)
                : Colors.black.withValues(alpha: 0.40),
            width: 0.75,
          )
        : BorderSide.none;
    final thumbSide = highContrast
        ? BorderSide(
            color: isDark
                ? Colors.white.withValues(alpha: 0.92)
                : Colors.black.withValues(alpha: 0.65),
            width: 1.0,
          )
        : reduceTransparency
            ? BorderSide(
                color: isDark
                    ? Colors.white.withValues(alpha: 0.26)
                    : Colors.black.withValues(alpha: 0.18),
                width: 0.6,
              )
            : BorderSide(
                color: isDark
                    ? Colors.white.withValues(alpha: 0.18)
                    : Colors.black.withValues(alpha: 0.08),
                width: 0.5,
              );
    final thumbShadows = (isDark || highContrast)
        ? null
        : [
            BoxShadow(
              color: Colors.black.withValues(alpha: _dragging ? 0.10 : 0.06),
              blurRadius: _dragging ? 3.5 : 2.0,
              offset: const Offset(0, 1.0),
            ),
          ];
    final thumbDuration =
        reduceMotion ? Duration.zero : const Duration(milliseconds: 120);

    return Semantics(
      slider: true,
      enabled: enabled,
      value: '${(norm * 100).round()}%',
      child: SizedBox(
        height: height,
        child: LayoutBuilder(
          builder: (ctx, box) {
            final width = box.maxWidth.isFinite ? box.maxWidth : 220.0;
            final isRtl = Directionality.of(ctx) == TextDirection.rtl;
            final usable = math.max(1.0, width - thumbR * 2);
            final thumbCenterX = thumbR + (isRtl ? (1.0 - norm) : norm) * usable;
            final activeW = math.max(0.0, thumbCenterX);

            return MouseRegion(
              cursor: enabled ? SystemMouseCursors.click : SystemMouseCursors.basic,
              onEnter: (_) => setState(() => _hovered = true),
              onExit: (_) => setState(() => _hovered = false),
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTapDown: enabled
                    ? (d) {
                        final v = _resolveFromDx(d.localPosition.dx, width, isRtl);
                        HapticFeedback.selectionClick();
                        widget.onChanged?.call(v);
                        widget.onChangeEnd?.call(v);
                      }
                    : null,
                onHorizontalDragStart: enabled
                    ? (d) {
                        setState(() => _dragging = true);
                        final v = _resolveFromDx(d.localPosition.dx, width, isRtl);
                        widget.onChanged?.call(v);
                      }
                    : null,
                onHorizontalDragUpdate: enabled
                    ? (d) {
                        final v = _resolveFromDx(d.localPosition.dx, width, isRtl);
                        widget.onChanged?.call(v);
                      }
                    : null,
                onHorizontalDragEnd: enabled
                    ? (_) {
                        setState(() => _dragging = false);
                        _lastStep = null;
                        widget.onChangeEnd?.call(widget.value.clamp(widget.min, _safeMax));
                      }
                    : null,
                onHorizontalDragCancel: () {
                  _lastStep = null;
                  if (mounted) setState(() => _dragging = false);
                },
                child: () {
                  final trackStack = Stack(
                    alignment: Alignment.centerLeft,
                    clipBehavior: Clip.none,
                    children: [
                      // Inactive background track
                      Positioned(
                        left: thumbR * 0.4,
                        right: thumbR * 0.4,
                        child: Container(
                          height: trackH,
                          decoration: ShapeDecoration(
                            color: effectiveInactive,
                            shape: StadiumBorder(side: trackSide),
                          ),
                        ),
                      ),
                      // Active filled track
                      Positioned(
                        left: isRtl ? null : thumbR * 0.4,
                        right: isRtl ? thumbR * 0.4 : null,
                        width: math.max(trackH, (isRtl ? (width - activeW) : activeW) - thumbR * 0.4),
                        child: Container(
                          height: trackH,
                          decoration: ShapeDecoration(
                            color: widget.activeColor,
                            shape: StadiumBorder(side: activeTrackSide),
                          ),
                        ),
                      ),
                      // Optional discrete tick markers
                      if (widget.divisions != null &&
                          widget.divisions! > 1 &&
                          widget.divisions! <= 12)
                        for (var i = 1; i < widget.divisions!; i++)
                          Positioned(
                            left: thumbR + (i / widget.divisions!) * usable - 1.5,
                            child: Container(
                              width: 3,
                              height: 3,
                              decoration: BoxDecoration(
                                color: isDark
                                    ? Colors.white.withValues(alpha: highContrast ? 0.56 : 0.24)
                                    : Colors.black.withValues(alpha: highContrast ? 0.44 : 0.16),
                                shape: BoxShape.circle,
                              ),
                            ),
                          ),
                      // Tactile circular thumb
                      Positioned(
                        left: thumbCenterX - thumbD * 0.5,
                        child: AnimatedContainer(
                          duration: thumbDuration,
                          curve: Curves.easeOutCubic,
                          width: thumbD,
                          height: thumbD,
                          decoration: ShapeDecoration(
                            color: Colors.white,
                            shape: CircleBorder(side: thumbSide),
                            shadows: thumbShadows,
                          ),
                        ),
                      ),
                    ],
                  );
                  return enabled
                      ? trackStack
                      : Opacity(opacity: 0.45, child: trackStack);
                }(),
              ),
            );
          },
        ),
      ),
    );
  }
}

/// Anti-squish pure-Flutter Apple HIG Segmented Control:
/// - Smoothly animates a floating pill thumb across segments when all labels fit comfortably.
/// - Automatically switches to a horizontal scrollable pill strip whenever the container
///   is too narrow for all labels (preventing squished / clipped Chinese labels on macOS & iOS!).
class GbAppleHigSegmentedControl extends StatelessWidget {
  const GbAppleHigSegmentedControl({
    super.key,
    required this.labels,
    required this.selectedIndex,
    required this.onSelected,
    this.height = 38.0,
    this.compactDesktop = false,
  });

  final List<String> labels;
  final int selectedIndex;
  final ValueChanged<int> onSelected;
  final double height;
  final bool compactDesktop;

  @override
  Widget build(BuildContext context) {
    if (labels.isEmpty) return const SizedBox.shrink();
    final style = GrassBagIos27Style.of(context);
    final safeIdx = selectedIndex.clamp(0, labels.length - 1);
    final resolvedH =
        compactDesktop ? height.clamp(30.0, 38.0) : height.clamp(34.0, 44.0);
    final isOutlined = style.surfaceStyle == MiniAppSurfaceStyle.outlined;
    final reduceMotion =
        style.reduceMotion || MediaQuery.disableAnimationsOf(context);
    final useSolid = style.highContrast ||
        style.reduceTransparency ||
        style.glassTier == GrassBagGlassTier.solid ||
        style.surfaceStyle == MiniAppSurfaceStyle.solid ||
        isOutlined;
    final isFrosted = !useSolid && style.glassTier == GrassBagGlassTier.frosted;
    final Color bg;
    if (useSolid) {
      bg = style.isDark
          ? Color.lerp(
              style.surfaceSolid,
              Colors.black,
              style.highContrast ? 0.42 : 0.28,
            )!
          : Color.lerp(
              style.surfaceSolid,
              Colors.black,
              style.highContrast ? 0.14 : 0.08,
            )!;
    } else if (style.miniTheme != null) {
      bg = style.surfaceSecondary;
    } else if (style.isDark) {
      bg = Colors.white.withValues(alpha: isFrosted ? 0.11 : 0.08);
    } else {
      bg = Colors.black.withValues(alpha: isFrosted ? 0.08 : 0.06);
    }
    final Color thumbBg;
    if (useSolid) {
      thumbBg = style.isDark
          ? Color.lerp(
              style.surfaceSolid,
              Colors.white,
              style.highContrast ? 0.16 : 0.10,
            )!
          : style.surfaceSolid;
    } else if (style.miniTheme != null) {
      thumbBg = style.surfaceSolid;
    } else if (style.isDark) {
      thumbBg = Colors.white.withValues(alpha: isFrosted ? 0.24 : 0.19);
    } else {
      thumbBg = Colors.white.withValues(alpha: isFrosted ? 0.94 : 0.88);
    }
    final fontSize = resolvedH <= 34 ? 12.2 : 13.0;
    final selectedStyle = style.textStyle(
      fontSize: fontSize,
      fontWeight: FontWeight.w600,
      letterSpacing: -0.15,
      fontFeatures: const [FontFeature.tabularFigures()],
      color: style.text,
    );
    final unselectedStyle = style.textStyle(
      fontSize: fontSize,
      fontWeight: FontWeight.w500,
      letterSpacing: -0.1,
      fontFeatures: const [FontFeature.tabularFigures()],
      color: style.textSecondary,
    );
    final useRoundedRect = resolvedH < 36.0 ||
        isOutlined ||
        style.preset == MiniAppThemePreset.editorial;
    final outerRadius = style.scaleRadius(9.5);
    final thumbRadius = style.scaleRadius(7.5);
    final outerSide = style.highContrast
        ? BorderSide(color: style.borderStrong, width: 1.0)
        : useSolid
            ? BorderSide(
                color: isOutlined
                    ? style.border
                    : style.borderStrong
                        .withValues(alpha: style.isDark ? 0.65 : 0.55),
                width: isOutlined ? style.borderWidth : 1.0,
              )
            : BorderSide(
                color: style.isDark
                    ? Colors.white.withValues(alpha: 0.08)
                    : Colors.black.withValues(alpha: 0.06),
                width: 0.5,
              );
    final thumbSide = style.highContrast
        ? BorderSide(
            color: style.isDark
                ? Colors.white.withValues(alpha: 0.78)
                : style.borderStrong,
            width: 1.0,
          )
        : useSolid
            ? BorderSide(
                color: style.borderStrong
                    .withValues(alpha: style.isDark ? 0.58 : 0.48),
                width: isOutlined ? style.borderWidth : 1.0,
              )
            : BorderSide(
                color: style.isDark
                    ? Colors.white.withValues(alpha: 0.22)
                    : Colors.black.withValues(alpha: 0.07),
                width: 0.5,
              );
    final scrollThumbDuration =
        reduceMotion ? Duration.zero : const Duration(milliseconds: 180);
    final dividerDuration =
        reduceMotion ? Duration.zero : const Duration(milliseconds: 160);
    final thumbDuration =
        reduceMotion ? Duration.zero : const Duration(milliseconds: 210);

    return LayoutBuilder(
      builder: (ctx, box) {
        final maxW = box.maxWidth.isFinite ? box.maxWidth : 360.0;
        // Estimate minimum comfortable width per label so multi-character Chinese tabs never crush!
        double longestLabelEst = 0.0;
        for (final lbl in labels) {
          var units = 0.0;
          for (final cu in lbl.codeUnits) {
            units += cu > 0xFF ? 1.0 : 0.56;
          }
          final w = units * fontSize + 22.0;
          if (w > longestLabelEst) longestLabelEst = w;
        }
        final equalSlotW = (maxW - 6.0) / labels.length;
        final needsScroll =
            labels.length >= 6 || equalSlotW < math.max(54.0, longestLabelEst);

        if (needsScroll) {
          final ShapeBorder scrollOuterShape = useRoundedRect
              ? RoundedSuperellipseBorder(
                  borderRadius: BorderRadius.circular(outerRadius),
                  side: outerSide,
                )
              : StadiumBorder(side: outerSide);
          final ShapeBorder scrollThumbShape = useRoundedRect
              ? RoundedSuperellipseBorder(
                  borderRadius: BorderRadius.circular(thumbRadius),
                  side: thumbSide,
                )
              : StadiumBorder(side: thumbSide);

          return Container(
            height: resolvedH,
            decoration: ShapeDecoration(
              color: bg,
              shape: scrollOuterShape,
            ),
            child: ClipRRect(
              borderRadius: BorderRadius.circular(useRoundedRect ? outerRadius : 999),
              child: GrassBagEdgeFadeMask(
                fadeEnd: true,
                child: SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  physics: const BouncingScrollPhysics(),
                  padding: const EdgeInsets.all(2.5),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      for (var i = 0; i < labels.length; i++)
                        MouseRegion(
                          cursor: SystemMouseCursors.click,
                          child: GestureDetector(
                            behavior: HitTestBehavior.opaque,
                            onTap: () {
                              if (i != safeIdx) {
                                HapticFeedback.selectionClick();
                                onSelected(i);
                              }
                            },
                            child: AnimatedContainer(
                              duration: scrollThumbDuration,
                              curve: Curves.easeOutCubic,
                              alignment: Alignment.center,
                              padding: const EdgeInsets.symmetric(horizontal: 13),
                              decoration: ShapeDecoration(
                                color: i == safeIdx ? thumbBg : Colors.transparent,
                                shape: i == safeIdx
                                    ? scrollThumbShape
                                    : const StadiumBorder(),
                              ),
                              child: Text(
                                labels[i],
                                maxLines: 1,
                                softWrap: false,
                                style: i == safeIdx ? selectedStyle : unselectedStyle,
                              ),
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
              ),
            ),
          );
        }

        final alignX = labels.length <= 1
            ? 0.0
            : (-1.0 + (2.0 * safeIdx) / (labels.length - 1));
        final ShapeBorder outerShape = useRoundedRect
            ? RoundedSuperellipseBorder(
                borderRadius: BorderRadius.circular(outerRadius),
                side: outerSide,
              )
            : StadiumBorder(side: outerSide);
        final ShapeBorder thumbShape = useRoundedRect
            ? RoundedSuperellipseBorder(
                borderRadius: BorderRadius.circular(thumbRadius),
                side: thumbSide,
              )
            : StadiumBorder(side: thumbSide);
        return Container(
          height: resolvedH,
          padding: const EdgeInsets.all(2.5),
          decoration: ShapeDecoration(
            color: bg,
            shape: outerShape,
          ),
          child: Stack(
            children: [
              // Apple iOS subtle vertical inter-segment dividers (auto-hidden next to active thumb!)
              if (labels.length >= 3)
                Row(
                  children: [
                    for (var i = 0; i < labels.length; i++) ...[
                      const Expanded(child: SizedBox.shrink()),
                      if (i < labels.length - 1)
                        AnimatedOpacity(
                          duration: dividerDuration,
                          opacity:
                              (i == safeIdx || i + 1 == safeIdx) ? 0.0 : 1.0,
                          child: Container(
                            width: 0.6,
                            height: resolvedH * 0.44,
                            color: style.borderStrong.withValues(
                              alpha: style.highContrast ? 0.80 : 0.50,
                            ),
                          ),
                        ),
                    ],
                  ],
                ),
              // Sliding active pill thumb (clean hairline border, zero dirty drop shadows)
              AnimatedAlign(
                duration: thumbDuration,
                curve: Curves.easeOutCubic,
                alignment: Alignment(alignX, 0.0),
                child: FractionallySizedBox(
                  widthFactor: 1.0 / labels.length,
                  heightFactor: 1.0,
                  child: DecoratedBox(
                    decoration: ShapeDecoration(
                      color: thumbBg,
                      shape: thumbShape,
                    ),
                  ),
                ),
              ),
              // Foreground interactive segment labels
              Row(
                children: [
                  for (var i = 0; i < labels.length; i++)
                    Expanded(
                      child: MouseRegion(
                        cursor: SystemMouseCursors.click,
                        child: GestureDetector(
                          behavior: HitTestBehavior.opaque,
                          onTap: () {
                            if (i != safeIdx) {
                              HapticFeedback.selectionClick();
                              onSelected(i);
                            }
                          },
                          child: Center(
                            child: Padding(
                              padding:
                                  const EdgeInsets.symmetric(horizontal: 6),
                              child: Text(
                                labels[i],
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                textAlign: TextAlign.center,
                                style: i == safeIdx
                                    ? selectedStyle
                                    : unselectedStyle,
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                ],
              ),
            ],
          ),
        );
      },
    );
  }
}
