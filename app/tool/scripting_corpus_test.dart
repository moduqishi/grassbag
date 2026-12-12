import 'dart:async';
import 'dart:convert';
import 'dart:isolate';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/ui_adapter/mini_app_registry.dart';
import 'package:grassbag/ui_adapter/mini_app_capabilities.dart';
import 'package:grassbag/ui_adapter/scripting_runtime.dart';
import 'package:grassbag/ui_adapter/scripting_package_importer.dart';
import 'package:grassbag/ui_adapter/scripting_parser.dart';

// Optional offline compatibility measurement. Never evaluate third-party JS,
// instantiate a mini-app or copy its contents into source control.
void main() {
  final dir = Platform.environment['GB_SCRIPTING_CORPUS'];
  test('static structure and parsing only (not runtime compatibility)', () async {
    final report = <String, dynamic>{};
    // Only enumerate the host's binding names. No third-party file is ever
    // passed to this runtime or to a live capability.
    final bridge = MiniAppHostBridge(package: createBlankScriptingTemplate(), persistKv: false);
    final engine = ScriptingEngine(
        files: const {}, entryFile: 'index.tsx', hostBindingsBuilder: bridge.buildBindings);
    final registered = engine.registeredExportNames;
    engine.dispose();
    bridge.dispose();
    for (final name in ['scripting-app-development', 'scripts', 'community']) {
      final folder = Directory('$dir/$name');
      if (!folder.existsSync()) continue;
      final rows = <Map<String, dynamic>>[];
      for (final file in folder.listSync(recursive: true, followLinks: false).whereType<File>()) {
        if (!RegExp(r'\.(?:[tj]sx?|[mc]js)$').hasMatch(file.path) || file.path.endsWith('.d.ts')) {
          continue;
        }
        final relative = file.path.substring(folder.path.length + 1);
        final result = <String, dynamic>{'file': relative};
        rows.add(result);
        result.addAll(await _row(file.path, false));
      }
      rows.sort((a, b) => (a['file'] as String).compareTo(b['file'] as String));
      report[name] = rows;
      final names =
          rows.expand((r) => (r['scripting'] as List? ?? const []).cast<String>()).toSet();
      stdout.writeln(
          '$name: ${names.intersection(registered).length}/${names.length} static named imports bound; missing: ${names.difference(registered).join(", ")}');
      stdout.writeln('$name: ${rows.where((r) => r["ok"] == true).length}/${rows.length} syntax');
    }
    final archives = Directory('$dir/archives');
    if (archives.existsSync()) {
      final rows = <Map<String, dynamic>>[];
      for (final file in archives
          .listSync(followLinks: false)
          .whereType<File>()
          .where((e) => e.path.endsWith('.scripting'))) {
        final result = <String, dynamic>{'file': file.uri.pathSegments.last};
        rows.add(result);
        result.addAll(await _row(file.path, true));
      }
      rows.sort((a, b) => (a['file'] as String).compareTo(b['file'] as String));
      report['archives'] = rows;
      stdout.writeln(
          'archives: ${rows.where((r) => r["ok"] == true).length}/${rows.length} import; ${rows.where((r) => r["ok"] == true && r["warnings"] == 0).length} w/o warnings');
    }
    expect(report, isNotEmpty);
    final output = Platform.environment['GB_SCRIPTING_REPORT'];
    if (output != null) File(output).writeAsStringSync(jsonEncode(report));
  }, skip: dir == null, timeout: const Timeout(Duration(minutes: 3)));
}

void _read((String, bool, SendPort) request) {
  final file = File(request.$1);
  final result = <String, dynamic>{};
  if (request.$2) {
    try {
      final package = ScriptingPackageImporter.importFromArchiveBytes(file.readAsBytesSync(),
          fileName: 'sample.scripting');
      result.addAll({
        'ok': package.ok,
        'warnings': package.warnings.length,
        'packages': package.allPackages.length,
        'errors': package.errors.length,
        'widget': package.package?.entryFile == package.package?.widgetFile && package.ok,
        'extension': ScriptingPackageImporter.isExtensionOnly(package.package?.entryFile ?? '')
      });
    } catch (e) {
      result.addAll({'ok': false, 'kind': e.runtimeType.toString()});
    }
  } else {
    try {
      final ast = ScriptingParser.parse(file.readAsStringSync());
      final deps = ast.body.whereType<ScImportDecl>();
      result['ok'] = true;
      result['scripting'] = deps
          .where((i) => i.source == 'scripting')
          .expand((i) => i.named.map((n) => n.imported))
          .toSet()
          .toList()
        ..sort();
      result['modules'] = deps
          .where((i) => i.source != 'scripting' && !i.source.startsWith('.'))
          .map((i) => i.source)
          .toSet()
          .toList()
        ..sort();
    } on ScriptingSyntaxError catch (e) {
      result.addAll({
        'ok': false,
        'line': e.line,
        'column': e.column,
        'kind': e.message
            .split('\n')
            .first
            .replaceAll(RegExp("'[^']*'"), "'…'")
            .replaceAll(RegExp(r'[A-Za-z0-9_]{10,}'), '…')
      });
    } catch (e) {
      result.addAll({'ok': false, 'kind': e.runtimeType.toString()});
    }
  }
  Isolate.exit(request.$3, result);
}

Future<Map<String, dynamic>> _row(String path, bool isArchive) async {
  final port = ReceivePort();
  final isolate = await Isolate.spawn(_read, (path, isArchive, port.sendPort));
  try {
    return await port.first.timeout(Duration(seconds: isArchive ? 4 : 2)) as Map<String, dynamic>;
  } on TimeoutException {
    return {'ok': false, 'kind': 'timeout'};
  } finally {
    isolate.kill(priority: Isolate.immediate);
    port.close();
  }
}
