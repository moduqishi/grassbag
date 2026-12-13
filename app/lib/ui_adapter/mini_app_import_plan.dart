import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart' show StringCharacters;

import 'scripting_run_link.dart';
import 'ui_protocol.dart';

/// A single, read-only naming decision for the entire review. A name is the
/// lookup key for scripting://run, never proof of identity or update rights.
final class MiniAppImportPlan {
  MiniAppImportPlan._(this._catalog, this.items);

  final List<GbMiniAppPackage> _catalog;
  final List<MiniAppImportItem> items;

  factory MiniAppImportPlan(List<GbMiniAppPackage> catalog, List<GbMiniAppPackage> incoming) {
    final existing = <String, List<GbMiniAppPackage>>{};
    for (final p in catalog) {
      (existing[p.name] ??= []).add(p);
    }
    // Reserve original names throughout a collection, even when some items
    // are unchecked. A later selection must not rename an already-reviewed item.
    final reserved = {...existing.keys, for (final p in incoming) p.name};
    final seen = {...existing.keys};
    final items = <MiniAppImportItem>[];
    for (final p in incoming) {
      final valid = ScriptingRunLink.validName(p.name);
      final available = valid && seen.add(p.name);
      final localName = available ? p.name : _allocate(valid ? p.name : '小程序', reserved);
      final matches = existing[p.name];
      items.add(MiniAppImportItem._(
          p, localName, matches?.length ?? 0, matches?.length == 1 ? matches!.single : null));
    }
    return MiniAppImportPlan._(List.unmodifiable(catalog), List.unmodifiable(items));
  }

  /// Re-check after any earlier writes drain. The registry replaces package
  /// instances on edits; a deleted/reinstalled project isn't the same revision.
  bool matches(List<GbMiniAppPackage> current) => listEquals(current, _catalog);

  static String _allocate(String base, Set<String> reserved) {
    for (var index = 1;; index++) {
      final suffix = index == 1 ? '（导入）' : '（导入 $index）';
      final prefix = StringBuffer();
      for (final cluster in base.characters) {
        if (prefix.length + cluster.length + suffix.length > 128) break;
        prefix.write(cluster);
      }
      final name = '${prefix.isEmpty ? '小程序' : prefix}$suffix';
      if (reserved.add(name)) return name;
    }
  }
}

final class MiniAppImportItem {
  MiniAppImportItem._(this.source, this.localName, this.sameNameCount, this.previous);
  final GbMiniAppPackage source;
  final String localName;
  final int sameNameCount;
  final GbMiniAppPackage? previous;

  bool get renamed => source.name != localName;
  bool get canCompareFiles => previous?.isScripting == true && source.isScripting;

  /// Only compare installed source files, not runtime storage, grants or chat.
  late final List<String> differences =
      canCompareFiles ? _differences(previous!.files, source.files) : const [];

  static List<String> _differences(Map<String, String> old, Map<String, String> next) {
    final paths = {...old.keys, ...next.keys}.where((path) => old[path] != next[path]).toList()
      ..sort();
    return List.unmodifiable(paths);
  }
}
