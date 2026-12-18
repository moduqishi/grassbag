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

/// Resolves the active [GbUiRenderBackend] for any widget or Mini-App subtree.
abstract final class GrassBagUiAdapter {
  static GbUiRenderBackend of(BuildContext context) {
    return GrassBagUiAdapterScope.maybeOf(context) ?? FlutterImpellerUiBackend.instance;
  }

  /// Resolves a semantic icon name or iOS SF Symbol name string (used in Scripting TSX,
  /// `script.json`, and Mini-App / SDUI JSON schemas) to a crisp Cupertino / SF-aligned [IconData].
  static IconData resolveIcon(String? name, {IconData fallback = CupertinoIcons.sparkles}) {
    final raw = (name ?? '').trim().toLowerCase();
    if (raw.isEmpty) return fallback;
    final key = raw.replaceAll('-', '.').replaceAll('_', '.');
    final direct = switch (key) {
      'sparkles' || 'ai' || 'wand.and.stars' || 'wand.and.stars.inverse' => CupertinoIcons.sparkles,
      'bolt' || 'bolt.fill' || 'zap' || 'flash' => CupertinoIcons.bolt_fill,
      'clock' || 'clock.fill' || 'timer' || 'schedule' => CupertinoIcons.clock_fill,
      'check' ||
      'checkmark' ||
      'checkmark.circle' ||
      'checkmark.circle.fill' ||
      'todo' ||
      'tasks' =>
        CupertinoIcons.checkmark_circle_fill,
      'circle' => CupertinoIcons.circle,
      'list' || 'list.bullet' || 'list.dash' || 'checklist' => CupertinoIcons.list_bullet,
      'folder' || 'folder.fill' || 'files' || 'doc.on.doc.fill' => CupertinoIcons.folder_fill,
      'doc' || 'doc.text' || 'doc.text.fill' || 'note' || 'notes' => CupertinoIcons.doc_text_fill,
      'terminal' ||
      'terminal.fill' ||
      'code' ||
      'chevron.left.forwardslash.chevron.right' =>
        CupertinoIcons.chevron_left_slash_chevron_right,
      'chart' ||
      'chart.bar' ||
      'chart.bar.fill' ||
      'chart.line.uptrend.xyaxis' ||
      'stats' ||
      'analytics' =>
        CupertinoIcons.chart_bar_alt_fill,
      'gauge' || 'gauge.medium' || 'gauge.high' || 'dashboard' || 'meter' => CupertinoIcons.gauge,
      'desktop' || 'desktopcomputer' || 'mac' || 'macbook' || 'computer' || 'host' =>
        CupertinoIcons.desktopcomputer,
      'iphone' || 'phone' || 'device.iphone' || 'smartphone' => CupertinoIcons.device_phone_portrait,
      'ipad' => CupertinoIcons.device_laptop,
      'globe' || 'globe.asia.australia' || 'web' || 'safari' || 'network' => CupertinoIcons.globe,
      'link' || 'link.circle' || 'link.circle.fill' => CupertinoIcons.link,
      'gear' || 'gearshape' || 'gearshape.fill' || 'settings' => CupertinoIcons.gear_solid,
      'search' || 'magnifyingglass' => CupertinoIcons.search,
      'plus' || 'plus.circle' || 'plus.circle.fill' || 'add' => CupertinoIcons.plus_circle_fill,
      'minus' || 'minus.circle' || 'minus.circle.fill' => CupertinoIcons.minus_circle_fill,
      'xmark' || 'xmark.circle' || 'xmark.circle.fill' || 'close' => CupertinoIcons.xmark_circle_fill,
      'play' || 'play.fill' || 'play.circle' || 'play.circle.fill' || 'run' => CupertinoIcons.play_fill,
      'pause' || 'pause.fill' || 'pause.circle' => CupertinoIcons.pause_fill,
      'stop' || 'stop.fill' || 'stop.circle' => CupertinoIcons.stop_fill,
      'refresh' || 'arrow.clockwise' || 'arrow.triangle.2.circlepath' || 'sync' => CupertinoIcons.refresh,
      'shield' || 'shield.fill' || 'checkmark.shield' || 'checkmark.shield.fill' || 'security' =>
        CupertinoIcons.checkmark_shield_fill,
      'lock' || 'lock.fill' || 'lock.shield' => CupertinoIcons.lock_fill,
      'key' || 'key.fill' => CupertinoIcons.lock_rotation,
      'bell' || 'bell.fill' || 'bell.badge' || 'notify' || 'notification' => CupertinoIcons.bell_fill,
      'heart' || 'heart.fill' => CupertinoIcons.heart_fill,
      'star' || 'star.fill' => CupertinoIcons.star_fill,
      'bookmark' || 'bookmark.fill' => CupertinoIcons.bookmark_fill,
      'flame' || 'flame.fill' => CupertinoIcons.flame_fill,
      'wrench' || 'wrench.fill' || 'wrench.and.screwdriver' || 'wrench.and.screwdriver.fill' || 'tool' || 'tools' =>
        CupertinoIcons.wrench_fill,
      'cube' || 'cube.fill' || 'cube.box' || 'cube.box.fill' || 'app' || 'miniapp' || 'shippingbox' =>
        CupertinoIcons.cube_box_fill,
      'grid' || 'square.grid.2x2' || 'square.grid.2x2.fill' || 'apps' =>
        CupertinoIcons.square_grid_2x2_fill,
      'chat' || 'message' || 'message.fill' || 'bubble.left.and.bubble.right' =>
        CupertinoIcons.chat_bubble_2_fill,
      'arrow.up.right' || 'paperplane' || 'paperplane.fill' || 'send' => CupertinoIcons.paperplane_fill,
      'trash' || 'trash.fill' || 'delete' => CupertinoIcons.trash,
      'copy' || 'doc.on.doc' || 'doc.on.clipboard' => CupertinoIcons.doc_on_doc,
      'square.and.arrow.up' || 'share' => CupertinoIcons.share,
      'square.and.arrow.down' || 'arrow.down.circle' || 'download' || 'import' =>
        CupertinoIcons.arrow_down_circle_fill,
      'pencil' || 'square.and.pencil' || 'edit' => CupertinoIcons.pencil,
      'camera' || 'camera.fill' => CupertinoIcons.camera_fill,
      'photo' || 'photo.fill' || 'photo.on.rectangle' => CupertinoIcons.photo_fill,
      'mic' || 'mic.fill' || 'microphone' => CupertinoIcons.mic_fill,
      'speaker' || 'speaker.wave.2' || 'speaker.wave.2.fill' || 'waveform' || 'audio' =>
        CupertinoIcons.speaker_2_fill,
      'calendar' || 'calendar.badge.clock' => CupertinoIcons.calendar,
      'location' || 'location.fill' || 'map' || 'map.fill' || 'mappin' => CupertinoIcons.location_fill,
      'person' || 'person.fill' || 'person.circle' || 'person.circle.fill' =>
        CupertinoIcons.person_fill,
      'person.2' || 'person.2.fill' || 'contacts' => CupertinoIcons.person_2_fill,
      'qrcode' || 'qrcode.viewfinder' || 'qr' => CupertinoIcons.qrcode,
      'wifi' => CupertinoIcons.wifi,
      'battery' || 'battery.100' || 'battery.75' || 'battery.50' => CupertinoIcons.battery_full,
      'cpu' || 'memorychip' || 'hammer' || 'hammer.fill' => CupertinoIcons.hammer_fill,
      'cloud' || 'cloud.fill' || 'icloud' => CupertinoIcons.cloud_fill,
      'sun' || 'sun.max' || 'sun.max.fill' => CupertinoIcons.sun_max_fill,
      'moon' || 'moon.fill' || 'moon.stars' || 'moon.stars.fill' => CupertinoIcons.moon_stars_fill,
      'paintbrush' || 'paintbrush.fill' || 'paintpalette' || 'color' => CupertinoIcons.paintbrush_fill,
      'slider.horizontal.3' || 'sliders' => CupertinoIcons.slider_horizontal_3,
      'chevron.right' => CupertinoIcons.chevron_right,
      'chevron.left' => CupertinoIcons.chevron_left,
      'chevron.down' => CupertinoIcons.chevron_down,
      'chevron.up' => CupertinoIcons.chevron_up,
      'info' || 'info.circle' || 'info.circle.fill' => CupertinoIcons.info_circle_fill,
      'exclamationmark.triangle' || 'exclamationmark.triangle.fill' || 'warning' =>
        CupertinoIcons.exclamationmark_triangle_fill,
      'eye' || 'eye.fill' => CupertinoIcons.eye_fill,
      'eye.slash' || 'eye.slash.fill' => CupertinoIcons.eye_slash_fill,
      'tray' || 'tray.full' || 'tray.full.fill' || 'inbox' => CupertinoIcons.tray_full_fill,
      'tag' || 'tag.fill' => CupertinoIcons.tag_fill,
      'house' || 'house.fill' || 'home' => CupertinoIcons.house_fill,
      'music.note' || 'headphones' => CupertinoIcons.music_note_2,
      'book' || 'book.fill' || 'books.vertical' => CupertinoIcons.book_fill,
      'cart' || 'cart.fill' || 'bag' || 'bag.fill' => CupertinoIcons.bag_fill,
      'creditcard' || 'creditcard.fill' => CupertinoIcons.creditcard_fill,
      'compass' || 'safari.fill' => CupertinoIcons.compass_fill,
      // Real-world SF Symbols audited across production Scripting apps
      'play.tv' || 'play.tv.fill' || 'sparkles.tv' || 'tv' || 'tv.fill' => CupertinoIcons.tv_fill,
      'film' || 'film.fill' || 'film.stack' => CupertinoIcons.film_fill,
      'server.rack' || 'rectangle.stack' || 'square.stack' || 'square.stack.3d.up.fill' =>
        CupertinoIcons.square_stack_3d_up_fill,
      'captions.bubble' || 'captions.bubble.fill' => CupertinoIcons.captions_bubble_fill,
      'speaker.slash' || 'speaker.slash.fill' => CupertinoIcons.speaker_slash_fill,
      'gobackward.10' || 'gobackward.15' => CupertinoIcons.gobackward_10,
      'goforward.10' || 'goforward.15' => CupertinoIcons.goforward_10,
      'pip.enter' || 'pip' || 'rectangle.bottomthird.inset.filled' => CupertinoIcons.rectangle_on_rectangle,
      'dpad' || 'dpad.fill' => CupertinoIcons.gamecontroller_fill,
      'line.3.horizontal.decrease' || 'line.3.horizontal.decrease.circle' => CupertinoIcons.line_horizontal_3_decrease,
      'mappin.and.ellipse' || 'mappin.circle.fill' => CupertinoIcons.placemark_fill,
      'location.slash' || 'location.slash.fill' => CupertinoIcons.location_slash_fill,
      'stethoscope' || 'stethoscope.circle' => CupertinoIcons.waveform_path_ecg,
      'battery.75percent' || 'battery.50percent' || 'battery.25percent' || 'battery.100percent' =>
        CupertinoIcons.battery_75_percent,
      'figure.walk' || 'figure.run' || 'figure.outdoor.cycle' => CupertinoIcons.person_fill,
      'car' || 'car.fill' => CupertinoIcons.car_detailed,
      'hand.tap' || 'hand.tap.fill' => CupertinoIcons.hand_point_right_fill,
      'hand.thumbsup' || 'hand.thumbsup.fill' => CupertinoIcons.hand_thumbsup_fill,
      'moon.zzz' || 'moon.zzz.fill' => CupertinoIcons.moon_zzz_fill,
      'archivebox' || 'archivebox.fill' => CupertinoIcons.archivebox_fill,
      'arrow.uturn.backward' || 'arrow.counterclockwise' => CupertinoIcons.arrow_counterclockwise,
      'arrow.up' => CupertinoIcons.arrow_up,
      'arrow.down' => CupertinoIcons.arrow_down,
      'arrow.up.left' => CupertinoIcons.arrow_up_left,
      'arrow.down.left' => CupertinoIcons.arrow_down_left,
      'arrow.down.right' => CupertinoIcons.arrow_down_right,
      'arrow.up.arrow.down' => CupertinoIcons.arrow_up_arrow_down,
      'arrow.up.circle.fill' => CupertinoIcons.arrow_up_circle_fill,
      'arrow.right.circle' => CupertinoIcons.arrow_right_circle_fill,
      'arrow.up.forward.app' || 'arrow.up.right.square' => CupertinoIcons.arrow_up_right_square,
      'arrow.up.left.and.arrow.down.right' => CupertinoIcons.arrow_up_left_arrow_down_right,
      'bolt.horizontal.circle' || 'bolt.horizontal.circle.fill' => CupertinoIcons.bolt_horizontal_circle_fill,
      'ellipsis' || 'ellipsis.circle' || 'ellipsis.circle.fill' => CupertinoIcons.ellipsis_circle,
      'textformat.size' || 'textformat.abc' => CupertinoIcons.textformat_size,
      'heart.slash' || 'heart.slash.fill' => CupertinoIcons.heart_slash_fill,
      'star.slash' || 'star.slash.fill' => CupertinoIcons.star_slash_fill,
      'antenna.radiowaves.left.and.right' || 'personalhotspot' => CupertinoIcons.antenna_radiowaves_left_right,
      'building.2' || 'building.2.crop.circle' => CupertinoIcons.building_2_fill,
      'checkmark.seal' || 'checkmark.seal.fill' => CupertinoIcons.checkmark_seal_fill,
      'clock.arrow.circlepath' || 'clock.badge.exclamationmark' => CupertinoIcons.clock_fill,
      'cloud.sun' || 'cloud.sun.fill' => CupertinoIcons.cloud_sun_fill,
      'doc.badge.arrow.up' || 'doc.badge.gearshape' || 'doc.badge.plus' => CupertinoIcons.doc_text_fill,
      'doc.text.magnifyingglass' => CupertinoIcons.doc_text_search,
      'eraser' || 'eraser.fill' => CupertinoIcons.clear_fill,
      'exclamationmark.bubble' => CupertinoIcons.exclamationmark_bubble_fill,
      'exclamationmark.shield.fill' => CupertinoIcons.exclamationmark_shield_fill,
      'externaldrive' || 'externaldrive.fill' => CupertinoIcons.tray_2_fill,
      'gearshape.2' => CupertinoIcons.gear_alt_fill,
      'hourglass' => CupertinoIcons.hourglass,
      'list.bullet.indent' || 'list.bullet.rectangle' || 'list.bullet.rectangle.portrait' =>
        CupertinoIcons.list_bullet_below_rectangle,
      'list.star' => CupertinoIcons.star_fill,
      'magnet' => CupertinoIcons.bolt_fill,
      'number' => CupertinoIcons.number,
      '1.circle' => CupertinoIcons.number_circle_fill,
      '2.circle' => CupertinoIcons.number_circle_fill,
      'platter.filled.top.iphone' => CupertinoIcons.device_phone_portrait,
      'point.3.connected.trianglepath.dotted' ||
      'point.topleft.down.to.point.bottomright.curvepath' ||
      'point.topleft.filled.down.to.point.bottomright.curvepath' =>
        CupertinoIcons.arrow_branch,
      'power' => CupertinoIcons.power,
      'rectangle.portrait.and.arrow.right' => CupertinoIcons.square_arrow_right,
      'scope' => CupertinoIcons.scope,
      'scribble.variable' || 'signature' => CupertinoIcons.signature,
      'smallcircle.filled.circle' => CupertinoIcons.smallcircle_fill_circle,
      'speedometer' => CupertinoIcons.speedometer,
      'square.grid.3x3.fill' => CupertinoIcons.square_grid_3x2_fill,
      'stop.circle.fill' => CupertinoIcons.stop_circle_fill,
      'theatermasks' || 'theatermasks.fill' => CupertinoIcons.sparkles,
      'trophy' || 'trophy.fill' => CupertinoIcons.rosette,
      _ => null,
    };
    if (direct != null) return direct;
    // Fuzzy prefix fallback for unseen SF Symbols (e.g. `arrow.up.circle.fill`, `doc.badge.plus`)
    if (key.contains('tv') || key.contains('film') || key.contains('video')) return CupertinoIcons.film_fill;
    if (key.contains('play')) return CupertinoIcons.play_fill;
    if (key.contains('pause')) return CupertinoIcons.pause_fill;
    if (key.contains('stop')) return CupertinoIcons.stop_fill;
    if (key.contains('search') || key.contains('magnifying')) return CupertinoIcons.search;
    if (key.contains('heart')) return CupertinoIcons.heart_fill;
    if (key.contains('star')) return CupertinoIcons.star_fill;
    if (key.contains('arrow.up') || key.contains('send')) return CupertinoIcons.arrow_up_circle_fill;
    if (key.contains('arrow.down')) return CupertinoIcons.arrow_down_circle_fill;
    if (key.contains('check')) return CupertinoIcons.checkmark_circle_fill;
    if (key.contains('trash')) return CupertinoIcons.trash;
    if (key.contains('plus')) return CupertinoIcons.plus_circle_fill;
    if (key.contains('chart') || key.contains('graph')) return CupertinoIcons.chart_bar_alt_fill;
    if (key.contains('doc') || key.contains('text')) return CupertinoIcons.doc_text_fill;
    if (key.contains('folder')) return CupertinoIcons.folder_fill;
    if (key.contains('bell')) return CupertinoIcons.bell_fill;
    if (key.contains('person')) return CupertinoIcons.person_fill;
    if (key.contains('gear')) return CupertinoIcons.gear_solid;
    if (key.contains('photo') || key.contains('image')) return CupertinoIcons.photo_fill;
    if (key.contains('camera')) return CupertinoIcons.camera_fill;
    if (key.contains('mic')) return CupertinoIcons.mic_fill;
    if (key.contains('speaker') || key.contains('audio')) return CupertinoIcons.speaker_2_fill;
    if (key.contains('lock') || key.contains('shield')) return CupertinoIcons.lock_shield_fill;
    if (key.contains('calendar')) return CupertinoIcons.calendar;
    if (key.contains('clock') || key.contains('timer')) return CupertinoIcons.clock_fill;
    if (key.contains('globe') || key.contains('network')) return CupertinoIcons.globe;
    if (key.contains('terminal') || key.contains('code')) return CupertinoIcons.chevron_left_slash_chevron_right;
    return fallback;
  }

  /// Resolves SwiftUI / Scripting color strings (`blue`, `secondary`, `systemRed`, `#RRGGBB`,
  /// `rgba(...)`) or `{ light, dark }` maps cleanly to a theme-adaptive Flutter [Color].
  static Color? resolveColor(Object? raw, GrassBagTokens t) {
    if (raw == null) return null;
    if (raw is Color) return raw;
    if (raw is Map) {
      if (raw.containsKey('dark') || raw.containsKey('light')) {
        final pick = t.isDark ? (raw['dark'] ?? raw['light']) : (raw['light'] ?? raw['dark']);
        return resolveColor(pick, t);
      }
      if (raw.containsKey('color') || raw.containsKey('style')) {
        final base = resolveColor(raw['color'] ?? raw['style'], t);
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
    // Exact semantic UIKit / SwiftUI colors FIRST (before stripping `system` prefix, which
    // previously broke `secondarySystemBackground`, `systemGray2`, `systemGroupedBackground`, etc.)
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
        return t.isDark ? const Color(0xFF2C2C2E) : const Color(0xFFFFFFFF);
      case 'systemgroupedbackground' || 'groupedbackground':
        return t.bgGrouped;
      case 'secondarysystemgroupedbackground':
        return t.cardSolid;
      case 'tertiarysystemgroupedbackground':
        return t.isDark ? const Color(0xFF2C2C2E) : const Color(0xFFF2F2F7);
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
      case 'systemgray2':
        return t.isDark ? const Color(0xFF636366) : const Color(0xFFAEAEB2);
      case 'systemgray3':
        return t.isDark ? const Color(0xFF48484A) : const Color(0xFFC7C7CC);
      case 'systemgray4':
        return t.isDark ? const Color(0xFF3A3A3C) : const Color(0xFFD1D1D6);
      case 'systemgray5':
        return t.isDark ? const Color(0xFF2C2C2E) : const Color(0xFFE5E5EA);
      case 'systemgray6':
        return t.isDark ? const Color(0xFF1C1C1E) : const Color(0xFFF2F2F7);
      case 'link':
        return t.isDark ? const Color(0xFF0A84FF) : const Color(0xFF007AFF);
    }
    final base = exact.startsWith('system') ? exact.substring(6) : exact;
    switch (base) {
      case 'ok' || 'good' || 'success' || 'green':
        return t.isDark ? const Color(0xFF30D158) : const Color(0xFF34C759);
      case 'warn' || 'warning' || 'orange':
        return t.isDark ? const Color(0xFFFF9F0A) : const Color(0xFFFF9500);
      case 'bad' || 'error' || 'danger' || 'destructive' || 'red':
        return t.isDark ? const Color(0xFFFF453A) : const Color(0xFFFF3B30);
      case 'blue':
        return t.isDark ? const Color(0xFF0A84FF) : const Color(0xFF007AFF);
      case 'indigo':
        return t.isDark ? const Color(0xFF5E5CE6) : const Color(0xFF5856D6);
      case 'purple':
        return t.isDark ? const Color(0xFFBF5AF2) : const Color(0xFFAF52DE);
      case 'pink' || 'rose':
        return t.isDark ? const Color(0xFFFF375F) : const Color(0xFFFF2D55);
      case 'teal':
        return t.isDark ? const Color(0xFF40CBE0) : const Color(0xFF14B8A6);
      case 'mint':
        return t.isDark ? const Color(0xFF63E6E2) : const Color(0xFF00C7BE);
      case 'cyan':
        return t.isDark ? const Color(0xFF64D2FF) : const Color(0xFF32ADE6);
      case 'yellow':
        return t.isDark ? const Color(0xFFFFD60A) : const Color(0xFFFFCC00);
      case 'brown':
        return t.isDark ? const Color(0xFFAC8E68) : const Color(0xFFA2845E);
      case 'gray' || 'grey':
        return const Color(0xFF8E8E93);
      case 'white':
        return Colors.white;
      case 'black':
        return Colors.black;
      case 'clear' || 'transparent':
        return Colors.transparent;
    }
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
    final enabled = widget.onChanged != null;
    final trackW = widget.compactDesktop ? 40.0 : 51.0;
    final trackH = widget.compactDesktop ? 22.0 : 31.0;
    const pad = 2.0;
    final baseThumbH = trackH - pad * 2;
    final thumbW = _pressed ? baseThumbH + (widget.compactDesktop ? 4.0 : 6.0) : baseThumbH;
    final bg = Color.lerp(
      widget.value ? widget.activeColor : widget.inactiveColor,
      Colors.white,
      _hovered && enabled ? 0.06 : 0.0,
    )!;
    final effectiveBg = enabled ? bg : bg.withValues(alpha: bg.a * 0.48);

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
              duration: const Duration(milliseconds: 190),
              curve: Curves.easeOutCubic,
              width: trackW,
              height: trackH,
              padding: EdgeInsets.all(pad),
              decoration: ShapeDecoration(
                color: effectiveBg,
                shape: const StadiumBorder(),
              ),
              child: AnimatedAlign(
                duration: const Duration(milliseconds: 210),
                curve: Curves.easeOutBack,
                alignment: widget.value ? Alignment.centerRight : Alignment.centerLeft,
                child: AnimatedContainer(
                  duration: const Duration(milliseconds: 130),
                  curve: Curves.easeOutCubic,
                  width: thumbW,
                  height: baseThumbH,
                  decoration: ShapeDecoration(
                    color: enabled ? Colors.white : Colors.white.withValues(alpha: 0.78),
                    shape: const StadiumBorder(),
                    shadows: const [
                      BoxShadow(
                        color: Color(0x14000000),
                        blurRadius: 1.5,
                        offset: Offset(0, 0.5),
                      ),
                      BoxShadow(
                        color: Color(0x28000000),
                        blurRadius: 7,
                        offset: Offset(0, 3),
                      ),
                    ],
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
    final t = GrassBagTokens.of(context);
    final norm = ((widget.value.clamp(widget.min, _safeMax) - widget.min) /
            (_safeMax - widget.min))
        .clamp(0.0, 1.0);
    final height = widget.compactDesktop ? 30.0 : 38.0;
    final trackH = widget.compactDesktop ? 4.0 : 4.5;
    final thumbD = widget.compactDesktop
        ? (_dragging ? 20.0 : (_hovered ? 18.5 : 17.5))
        : (_dragging ? 29.0 : 26.5);
    final thumbR = widget.compactDesktop ? 10.0 : 14.0;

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
                            color: widget.inactiveColor,
                            shape: const StadiumBorder(),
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
                            shape: const StadiumBorder(),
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
                                color: t.isDark
                                    ? Colors.white.withValues(alpha: 0.24)
                                    : Colors.black.withValues(alpha: 0.16),
                                shape: BoxShape.circle,
                              ),
                            ),
                          ),
                      // Tactile circular thumb
                      Positioned(
                        left: thumbCenterX - thumbD * 0.5,
                        child: AnimatedContainer(
                          duration: const Duration(milliseconds: 120),
                          curve: Curves.easeOutCubic,
                          width: thumbD,
                          height: thumbD,
                          decoration: ShapeDecoration(
                            color: Colors.white,
                            shape: CircleBorder(
                              side: BorderSide(
                                color: t.isDark
                                    ? Colors.white.withValues(alpha: 0.18)
                                    : Colors.black.withValues(alpha: 0.08),
                                width: 0.5,
                              ),
                            ),
                            shadows: [
                              const BoxShadow(
                                color: Color(0x14000000),
                                blurRadius: 1.5,
                                offset: Offset(0, 0.5),
                              ),
                              BoxShadow(
                                color: Colors.black.withValues(alpha: _dragging ? 0.28 : 0.20),
                                blurRadius: _dragging ? 10 : 7,
                                offset: const Offset(0, 2.5),
                              ),
                            ],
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
    final bg = style.miniTheme != null
        ? style.surfaceSecondary
        : (style.isDark ? const Color(0x30787880) : const Color(0x16767680));
    final thumbBg = style.miniTheme != null
        ? style.surfaceSolid
        : (style.isDark ? const Color(0xFF343E4E) : Colors.white);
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
    final thumbSide = BorderSide(
      color: style.border,
      width: style.borderWidth,
    );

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
                  side: isOutlined
                      ? BorderSide(color: style.border, width: style.borderWidth)
                      : BorderSide.none,
                )
              : StadiumBorder(
                  side: isOutlined
                      ? BorderSide(color: style.border, width: style.borderWidth)
                      : BorderSide.none,
                );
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
                              duration: const Duration(milliseconds: 180),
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
                side: isOutlined
                    ? BorderSide(color: style.border, width: style.borderWidth)
                    : BorderSide.none,
              )
            : const StadiumBorder();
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
                          duration: const Duration(milliseconds: 160),
                          opacity:
                              (i == safeIdx || i + 1 == safeIdx) ? 0.0 : 1.0,
                          child: Container(
                            width: 0.6,
                            height: resolvedH * 0.44,
                            color: style.borderStrong.withValues(alpha: 0.55),
                          ),
                        ),
                    ],
                  ],
                ),
              // Sliding active pill thumb (clean hairline border, zero dirty drop shadows)
              AnimatedAlign(
                duration: const Duration(milliseconds: 210),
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
