import 'scripting_package_importer.dart';
import 'ui_protocol.dart';

/// Parse exactly one URL-scheme launch. A URL never supplies code, identity,
/// execution privileges, a download target or typed JSON parameters.
final class ScriptingRunLink {
  ScriptingRunLink._(this.name, Map<String, String> values)
      : parameters = Map.unmodifiable(values);

  final String name;
  final Map<String, String> parameters;

  static final _path = RegExp(r'^scripting://run/([^/?#\\]+)(?:\?([^#]*))?$',
      caseSensitive: false);
  static final _hidden = RegExp(
      r'[\x00-\x1F\x7F-\x9F\u200B-\u200F\u2028-\u202E\u2066-\u2069\uFEFF]');
  static final _invalidPercent = RegExp(r'%(?![0-9A-Fa-f]{2})');

  static bool recognizes(String raw) =>
      RegExp(r'^scripting://run(?:[/?#:]|$)', caseSensitive: false)
          .hasMatch(raw);

  static bool validName(String name) =>
      name.trim() == name &&
      name.isNotEmpty &&
      name.length <= 128 &&
      name != '.' &&
      name != '..' &&
      !name.contains('/') &&
      !name.contains(r'\') &&
      !_hidden.hasMatch(name);

  static bool canPreview(GbMiniAppPackage pkg) =>
      pkg.isScripting &&
      validName(pkg.name) &&
      pkg.entryFile != pkg.widgetFile &&
      !ScriptingPackageImporter.isExtensionOnly(pkg.entryFile) &&
      (pkg.files[pkg.entryFile]?.trim().isNotEmpty ?? false);

  static ScriptingRunLink? parse(String raw) {
    if (raw.length > 4096 ||
        _invalidPercent.hasMatch(raw) ||
        _hidden.hasMatch(raw)) {
      return null;
    }
    // Android may deliver an encoded URI; clipboard text may contain a
    // mixture of literal CJK characters and percent-encoded UTF-8 bytes.
    final encoded = raw.replaceAllMapped(
        RegExp(r'[^\x00-\x7f]+'), (match) => Uri.encodeComponent(match[0]!));
    final match = _path.firstMatch(encoded);
    if (match == null) return null;
    try {
      final name = Uri.decodeComponent(match[1]!);
      if (!validName(name)) return null;
      final query = match[2] ?? '';
      final values = <String, String>{};
      if (query.isNotEmpty) {
        for (final pair in query.split('&')) {
          final index = pair.indexOf('=');
          final key = Uri.decodeQueryComponent(
              index < 0 ? pair : pair.substring(0, index));
          final value = index < 0
              ? ''
              : Uri.decodeQueryComponent(pair.substring(index + 1));
          if (key.trim() != key ||
              key.isEmpty ||
              key.length > 64 ||
              value.length > 512 ||
              _hidden.hasMatch(key) ||
              _hidden.hasMatch(value) ||
              values.length >= 16 ||
              values.containsKey(key)) {
            return null;
          }
          values[key] = value;
        }
      }
      return ScriptingRunLink._(name, values);
    } on FormatException {
      return null;
    } on ArgumentError {
      return null;
    }
  }

  static String forName(String name) =>
      'scripting://run/${Uri.encodeComponent(name)}';
}
