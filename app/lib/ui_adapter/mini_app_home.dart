import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';

import 'mini_app_capabilities.dart';
import 'mini_app_permissions.dart';
import 'scripting_run_link.dart';
import 'ui_protocol.dart';

/// A shortcut identifies a reviewed, local revision, not a project name.
/// No code, prompt, host, parameters or grant is recoverable from the ticket.
abstract final class MiniAppHome {
  static final _key = RegExp(r'^gbm-[0-9a-f]{32}-[0-9a-f]{32}$');

  static String _digest(String text) => MiniAppCrypto.sha256(utf8.encode(text))
      .take(16)
      .map((b) => b.toRadixString(16).padLeft(2, '0'))
      .join();

  static String prefix(String appId) => 'gbm-${_digest(appId)}-';

  static bool eligible(GbMiniAppPackage pkg) =>
      !pkg.builtIn &&
      !pkg.importedCopy &&
      pkg.updatedAtMs > 0 &&
      pkg.id.isNotEmpty &&
      pkg.id.length <= 128 &&
      !pkg.id.startsWith('__') &&
      ScriptingRunLink.canPreview(pkg) &&
      pkg.permissions.every((p) => p == 'storage') &&
      GbMiniAppPermissionManager.detectPermissions(pkg)
          .every((p) => p == GbMiniAppPermission.storage);

  static String _ticket(GbMiniAppPackage p) {
    final paths = p.files.keys.toList()..sort();
    final revision = jsonEncode([
      p.updatedAtMs,
      p.name,
      p.entryFile,
      p.permissions,
      for (final path in paths) [path, p.files[path]]
    ]);
    return prefix(p.id) + _digest(revision);
  }

  // Hash only on explicit pin or on launch of one matching project. Never
  // rehash a workspace on every rebuild or on every incoming chat token.
  static Future<String> ticket(GbMiniAppPackage pkg) {
    if (pkg.files.values.fold<int>(0, (n, source) => n + source.length) >
        32768) {
      return compute(_ticket, pkg);
    }
    return Future.value(_ticket(pkg));
  }

  static Future<GbMiniAppPackage?> resolve(
      Iterable<GbMiniAppPackage> installed, String key) async {
    if (!_key.hasMatch(key)) return null;
    final matches =
        installed.where((p) => key.startsWith(prefix(p.id))).take(2).toList();
    if (matches.length != 1 || !eligible(matches.single)) return null;
    return await ticket(matches.single) == key ? matches.single : null;
  }
}

/// One fullscreen runner per window. Observe rather than pop routes to inspect
/// them; a shortcut must never dismiss a permission prompt or an unsaved editor.
class MiniAppHomeObserver extends NavigatorObserver {
  static final _byWindow = Expando<MiniAppHomeObserver>();
  static MiniAppHomeObserver? forWindow(NavigatorState nav) => _byWindow[nav];
  final _running = <Object>{};
  bool get busy => _running.isNotEmpty;
  void enter(Object owner) => _running.add(owner);
  void leave(Object owner) => _running.remove(owner);
  Route<dynamic>? top;

  @override
  void didChangeTop(Route<dynamic> topRoute, Route<dynamic>? previousTopRoute) {
    final window = navigator;
    if (window != null) _byWindow[window] = this;
    top = topRoute;
  }
}
