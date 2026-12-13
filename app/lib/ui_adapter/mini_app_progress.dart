import 'dart:async';

import '../services/native_bridge.dart';
import 'mini_app_home.dart';
import 'mini_app_permissions.dart';
import 'ui_protocol.dart';

/// Explicit app-authored display data, not a generic Storage selector. This
/// never interprets widget.tsx or accepts URLs, text, IDs, dates or actions.
typedef MiniAppProgress = ({int value, int goal});

abstract final class MiniAppProgressCard {
  static const field = 'grassbag.widget';
  static final _title = RegExp(r'^[\p{L}\p{N} _·()（）-]{1,24}$', unicode: true);

  static bool supports(GbMiniAppPackage pkg) =>
      pkg.name.trim().isNotEmpty &&
      pkg.name == pkg.name.trim() &&
      _title.hasMatch(pkg.name) &&
      pkg.files.values.any((text) => text.contains(field)) &&
      MiniAppHome.eligible(pkg);

  static bool granted(String id) =>
      GbMiniAppPermissionManager.instance.grantState(id, GbMiniAppPermission.storage) ==
      GbPermissionGrant.granted;

  static MiniAppProgress? parse(Object? raw) {
    if (raw is! Map || raw.length != 2) return null;
    final value = raw['value'];
    final goal = raw['goal'];
    if (value is! num ||
        goal is! num ||
        !goal.isFinite ||
        !value.isFinite ||
        goal < 1 ||
        goal > 999 ||
        value < 0 ||
        value > goal ||
        value != value.toInt() ||
        goal != goal.toInt()) {
      return null;
    }
    return (value: value.toInt(), goal: goal.toInt());
  }
}

/// A foreground runner owns this narrow sink. No sink is installed in trial
/// previews, imported scripts, background skills, embedded or temporary runs.
class MiniAppProgressPublisher {
  MiniAppProgressPublisher(this.pkg, this.inScope);
  final GbMiniAppPackage pkg;
  final bool Function() inScope;
  Future<String>? _ticket;
  int _generation = 0;
  bool _sent = false;
  MiniAppProgress? _last;

  Future<void> saved(MiniAppProgress? next) async {
    final current = ++_generation;
    bool allowed() => current == _generation && inScope() && MiniAppProgressCard.granted(pkg.id);
    if ((_sent && _last == next) || !allowed()) return;
    final native = GrassBagNativeBridge.instance;
    final key = await (_ticket ??= MiniAppHome.ticket(pkg));
    if (!allowed() || !await native.progressActive(key) || !allowed()) return;
    final ok = next == null
        ? await native.retireMiniAppProgress(MiniAppHome.prefix(pkg.id))
        : await native.updateMiniAppProgress(key, next.value, next.goal);
    if (ok && allowed()) {
      _last = next;
      _sent = true;
    }
  }
}
