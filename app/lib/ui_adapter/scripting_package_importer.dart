import 'dart:convert';
import 'dart:typed_data';
import 'dart:ui' show Locale;

import '../ui/common/archive_preview_utils.dart';
import 'mini_app_io.dart';
import 'mini_app_permissions.dart';
import 'mini_app_theme.dart';
import 'scripting_modules.dart';
import 'scripting_parser.dart';
import 'ui_protocol.dart';

/// Parsed `remoteResource` metadata from an official iOS Scripting `script.json`.
class ScriptingRemoteResource {
  const ScriptingRemoteResource({
    required this.url,
    this.autoUpdateInterval,
    this.hash,
    this.extra = const <String, dynamic>{},
  });

  final String url;
  final num? autoUpdateInterval;
  final String? hash;
  final Map<String, dynamic> extra;

  static ScriptingRemoteResource? tryParse(Object? raw) {
    if (raw is! Map) return null;
    final map = Map<String, dynamic>.from(raw);
    final url = map['url']?.toString().trim() ?? '';
    if (url.isEmpty) return null;
    final rawInterval = map['autoUpdateInterval'];
    final num? interval = rawInterval is num
        ? rawInterval
        : (rawInterval is String ? num.tryParse(rawInterval.trim()) : null);
    final hash = map['hash']?.toString().trim();
    final extra = Map<String, dynamic>.from(map)
      ..remove('url')
      ..remove('autoUpdateInterval')
      ..remove('hash');
    return ScriptingRemoteResource(
      url: url,
      autoUpdateInterval: interval,
      hash: (hash != null && hash.isNotEmpty) ? hash : null,
      extra: extra,
    );
  }

  Map<String, dynamic> toJson() => <String, dynamic>{
        ...extra,
        'url': url,
        if (autoUpdateInterval != null) 'autoUpdateInterval': autoUpdateInterval,
        if (hash != null) 'hash': hash,
      };
}

/// Parsed author / contributor entry from `script.json`.
class ScriptingContributor {
  const ScriptingContributor({
    required this.name,
    this.email,
    this.homepage,
  });

  final String name;
  final String? email;
  final String? homepage;

  static ScriptingContributor? tryParse(Object? raw) {
    if (raw is String) {
      final n = raw.trim();
      return n.isEmpty ? null : ScriptingContributor(name: n);
    }
    if (raw is! Map) return null;
    final name = raw['name']?.toString().trim() ?? '';
    if (name.isEmpty) return null;
    final email = raw['email']?.toString().trim();
    final homepage = raw['homepage']?.toString().trim();
    return ScriptingContributor(
      name: name,
      email: (email != null && email.isNotEmpty) ? email : null,
      homepage: (homepage != null && homepage.isNotEmpty) ? homepage : null,
    );
  }

  Map<String, dynamic> toJson() => <String, dynamic>{
        'name': name,
        if (email != null) 'email': email,
        if (homepage != null) 'homepage': homepage,
      };
}

/// Structured official iOS Scripting `script.json` metadata retained across
/// import, runtime inspection, and `.scripting` re-export.
class ScriptingManifestMetadata {
  const ScriptingManifestMetadata({
    this.rawColor,
    required this.accentBucket,
    this.remoteResource,
    this.contributors = const <ScriptingContributor>[],
    this.runInBackground = false,
    this.intentInputTypes = const <String>[],
    this.localizedNames = const <String, String>{},
    this.localizedDescriptions = const <String, String>{},
    this.author,
  });

  /// Exact author-specified color string (`#RRGGBB`, `rgb(...)`, or SwiftUI color name).
  final String? rawColor;

  /// Backward-compatible 5-bucket accent (`indigo` | `emerald` | `amber` | `rose` | `teal`).
  final String accentBucket;

  final ScriptingRemoteResource? remoteResource;
  final List<ScriptingContributor> contributors;
  final bool runInBackground;
  final List<String> intentInputTypes;
  final Map<String, String> localizedNames;
  final Map<String, String> localizedDescriptions;
  final ScriptingContributor? author;
}

/// Parsed L10n dictionary bundle extracted from `l10n.json`, `strings/*.json`,
/// `locales/*.json`, and `*.lproj/Localizable.strings`, ready for runtime
/// `L10n` global injection.
class ScriptingL10nBundle {
  const ScriptingL10nBundle({
    this.locales = const <String, Map<String, String>>{},
    this.resolvedLocale,
    this.strings = const <String, String>{},
  });

  /// All parsed locale tables keyed by locale tag (e.g. `en`, `zh-Hans`, `ja-JP`).
  final Map<String, Map<String, String>> locales;

  /// Best-matched locale tag for the requested device [Locale].
  final String? resolvedLocale;

  /// Flattened active string table for [resolvedLocale] with `base`/`en` fallback.
  final Map<String, String> strings;

  bool get isEmpty => locales.isEmpty && strings.isEmpty;
  bool get isNotEmpty => !isEmpty;

  /// Looks up [key] in [strings] and optionally interpolates `{name}`, `{{name}}`,
  /// or positional `%@` placeholders.
  String? translate(String key, {Map<String, Object?>? args, List<Object?>? positionalArgs}) {
    var value = strings[key];
    if (value == null) return null;
    if (args != null && args.isNotEmpty) {
      for (final entry in args.entries) {
        final replacement = entry.value?.toString() ?? '';
        value = value!
            .replaceAll('{{${entry.key}}}', replacement)
            .replaceAll('{${entry.key}}', replacement);
      }
    }
    if (positionalArgs != null && positionalArgs.isNotEmpty) {
      for (final arg in positionalArgs) {
        value = value!.replaceFirst('%@', arg?.toString() ?? '');
      }
    }
    return value;
  }

  Map<String, dynamic> toJson() => <String, dynamic>{
        if (resolvedLocale != null) 'resolvedLocale': resolvedLocale,
        'availableLocales': locales.keys.toList(growable: false),
        'strings': strings,
      };
}

/// Result of materializing binary/resource assets from a [GbMiniAppPackage]
/// into the Mini-App's sandboxed `Script.directory`.
class ScriptingAssetMaterializationResult {
  const ScriptingAssetMaterializationResult({
    required this.rootDirectory,
    required this.writtenPaths,
    required this.rejectedPaths,
    required this.totalBytesWritten,
  });

  /// Sandbox root directory (`Script.directory`).
  final String rootDirectory;

  /// Map of package-relative path -> absolute materialized path inside [rootDirectory].
  final Map<String, String> writtenPaths;

  /// Map of rejected/unsafe relative paths -> rejection reason.
  final Map<String, String> rejectedPaths;

  /// Total decoded bytes written to the sandbox.
  final int totalBytesWritten;
}

/// Result of importing a `.scripting` archive, `.zip` bundle, `.tsx`/`.ts`/`.js` script,
/// `scripting://` URL, or GrassBag declarative JSON Mini-App.
///
/// For multi-script `.scripting` / `.zip` collections or `scripting://import_scripts?urls=[...]`,
/// [packages] holds every imported script (with [package] pointing to the first one).
class ScriptingImportResult {
  const ScriptingImportResult({
    required this.ok,
    this.package,
    this.packages = const [],
    this.errors = const [],
    this.warnings = const [],
    this.sourceFormat = 'unknown',
  });

  final bool ok;
  final GbMiniAppPackage? package;
  final List<GbMiniAppPackage> packages;
  final List<String> errors;
  final List<String> warnings;
  final String sourceFormat; // scripting_archive | scripting_tsx | grassbag_json | scripting_url

  List<GbMiniAppPackage> get allPackages =>
      packages.isNotEmpty ? packages : (package != null ? [package!] : const []);
}

/// Universal Mini-App & iOS `.scripting` Package Importer / Exporter.
///
/// Supports:
/// - Real iOS Scripting `.scripting` / `.zip` archives — both single-script AND multi-script
///   exported bundles (`script.json`, `index.tsx`, `widget.tsx`, `live_activity.tsx`, `intent.tsx`,
///   nested modules, AND binary image/audio/font assets!)
/// - Standalone `.tsx` / `.ts` / `.jsx` / `.js` scripts (including fenced markdown blocks from AI replies)
/// - `scripting://` & `https://scripting.fun/import_scripts?urls=[...]` (single & multi-URL) & GitHub blob links
/// - GrassBag declarative `GbUiProtocol v1/v2` JSON packages
/// - Exporting any Scripting Mini-App (with binary assets preserved!) back into a valid `.scripting` ZIP archive
abstract final class ScriptingPackageImporter {
  static const _codeExtensions = <String>{'.tsx', '.ts', '.jsx', '.js', '.mjs', '.cjs'};
  static const _textExtensions = <String>{
    '.tsx',
    '.ts',
    '.jsx',
    '.js',
    '.mjs',
    '.cjs',
    '.json',
    '.md',
    '.txt',
    '.css',
    '.svg',
    '.html',
    '.xml',
    '.yaml',
    '.yml',
    '.csv',
    '.tsv',
    '.sql',
    '.strings',
    '.ini',
    '.conf',
    '.log',
  };
  static const _materializableAssetExtensions = <String>{
    '.png',
    '.jpg',
    '.jpeg',
    '.webp',
    '.gif',
    '.ico',
    '.bmp',
    '.svg',
    '.pdf',
    '.mp3',
    '.wav',
    '.m4a',
    '.ogg',
    '.ttf',
    '.otf',
    '.woff',
    '.woff2',
    '.bin',
  };
  static const _binaryAssetMimes = <String, String>{
    '.png': 'image/png',
    '.jpg': 'image/jpeg',
    '.jpeg': 'image/jpeg',
    '.webp': 'image/webp',
    '.gif': 'image/gif',
    '.ico': 'image/x-icon',
    '.bmp': 'image/bmp',
    '.pdf': 'application/pdf',
    '.mp3': 'audio/mpeg',
    '.wav': 'audio/wav',
    '.m4a': 'audio/mp4',
    '.ogg': 'audio/ogg',
    '.ttf': 'font/ttf',
    '.otf': 'font/otf',
    '.woff': 'font/woff',
    '.woff2': 'font/woff2',
    '.bin': 'application/octet-stream',
  };


  static String _stripBom(String raw) =>
      raw.startsWith('\uFEFF') ? raw.substring(1) : raw;

  static bool _looksLikeHtmlPage(String raw) {
    final s = _stripBom(raw).trimLeft().toLowerCase();
    return s.startsWith('<!doctype html') ||
        s.startsWith('<html') ||
        s.startsWith('<!--') && s.contains('<html');
  }

  static String _normalizeHostLiteral(String rawHost) {
    var h = rawHost.trim().toLowerCase();
    if (h.startsWith('[') && h.endsWith(']') && h.length >= 2) {
      h = h.substring(1, h.length - 1);
    }
    final pct = h.indexOf('%');
    if (pct >= 0) h = h.substring(0, pct);
    while (h.endsWith('.')) {
      h = h.substring(0, h.length - 1);
    }
    return h;
  }

  /// Pure-Dart (IO + Web compatible) check matching `isMiniAppLoopbackOrLinkLocalHost`:
  /// rejects `localhost`, `*.localhost`, IPv4 loopback/unspecified/link-local
  /// (`127.0.0.0/8`, `0.0.0.0/8`, `169.254.0.0/16`), IPv6 loopback/unspecified/link-local
  /// (`::1`, `::`, `fe80::/10`), and IPv4-mapped IPv6 forms.
  static bool _isLoopbackOrLinkLocalHost(String rawHost) {
    final h = _normalizeHostLiteral(rawHost);
    if (h.isEmpty) return false;
    if (h == 'localhost' || h.endsWith('.localhost')) return true;

    try {
      final v4 = Uri.parseIPv4Address(h);
      if (v4.length == 4) {
        return v4[0] == 127 || v4[0] == 0 || (v4[0] == 169 && v4[1] == 254);
      }
    } on FormatException {
      // Not a dotted-quad IPv4 literal.
    }

    if (h.contains(':')) {
      try {
        final v6 = Uri.parseIPv6Address(h);
        if (v6.length == 16) {
          if (v6.every((b) => b == 0)) return true; // ::
          if (v6.sublist(0, 15).every((b) => b == 0) && v6[15] == 1) return true; // ::1
          if (v6[0] == 0xfe && (v6[1] & 0xc0) == 0x80) return true; // fe80::/10
          final isV4Mapped = v6.sublist(0, 10).every((b) => b == 0) &&
              v6[10] == 0xff &&
              v6[11] == 0xff;
          if (isV4Mapped) {
            return v6[12] == 127 || v6[12] == 0 || (v6[12] == 169 && v6[13] == 254);
          }
        }
      } on FormatException {
        // Not a valid IPv6 literal.
      }
    }
    return false;
  }

  /// Remote imports never crawl an arbitrary page or use credentials. The
  /// source hosts are shown for confirmation before the first request.
  static bool acceptsDownload(String raw) {
    if (raw.length > 8192) return false;
    final uri = Uri.tryParse(raw);
    return uri != null &&
        uri.scheme == 'https' &&
        uri.host.isNotEmpty &&
        uri.userInfo.isEmpty &&
        !raw.contains(r'\') &&
        !_isLoopbackOrLinkLocalHost(uri.host);
  }

  static ({String downloadUrl, String? subdirFilter, String? fallbackZipUrl}) _resolveRemoteTarget(
    String raw,
  ) {
    final trimmed = raw.trim();

    // 1. GitHub `blob` or `raw` single-file URL -> raw.githubusercontent.com
    final ghBlob = RegExp(
      r'^https?://github\.com/([^/]+)/([^/]+)/(?:blob|raw)/([^/]+)/(.+)$',
      caseSensitive: false,
    ).firstMatch(trimmed);
    if (ghBlob != null) {
      return (
        downloadUrl:
            'https://raw.githubusercontent.com/${ghBlob.group(1)}/${ghBlob.group(2)}/${ghBlob.group(3)}/${ghBlob.group(4)}',
        subdirFilter: null,
        fallbackZipUrl: null,
      );
    }

    // 2. GitHub `tree/<ref>` or `tree/<ref>/<subdir>` -> codeload ZIP + optional subdir filter
    final ghTree = RegExp(
      r'^https?://github\.com/([^/]+)/([^/]+)/tree/([^/?#]+)(?:/([^?#]+))?/?(?:[?#].*)?$',
      caseSensitive: false,
    ).firstMatch(trimmed);
    if (ghTree != null) {
      final owner = ghTree.group(1)!;
      final repo = ghTree.group(2)!.replaceAll(RegExp(r'\.git$'), '');
      final ref = ghTree.group(3)!;
      final subdir = ghTree.group(4)?.replaceAll(RegExp(r'^/+|/+$'), '');
      return (
        downloadUrl: 'https://codeload.github.com/$owner/$repo/zip/$ref',
        subdirFilter: (subdir != null && subdir.isNotEmpty) ? subdir : null,
        fallbackZipUrl: 'https://github.com/$owner/$repo/archive/refs/heads/$ref.zip',
      );
    }

    // 3. GitHub bare repository URL `https://github.com/<owner>/<repo>` -> ZIP archive
    final ghRepo = RegExp(
      r'^https?://github\.com/([^/]+)/([^/?#]+?)(?:\.git)?/?(?:[?#].*)?$',
      caseSensitive: false,
    ).firstMatch(trimmed);
    if (ghRepo != null) {
      final owner = ghRepo.group(1)!;
      final repo = ghRepo.group(2)!;
      return (
        downloadUrl: 'https://codeload.github.com/$owner/$repo/zip/HEAD',
        subdirFilter: null,
        fallbackZipUrl: 'https://codeload.github.com/$owner/$repo/zip/main',
      );
    }

    return (downloadUrl: trimmed, subdirFilter: null, fallbackZipUrl: null);
  }

  static const Locale _kDefaultImportLocale =
      Locale.fromSubtags(languageCode: 'zh', scriptCode: 'Hans', countryCode: 'CN');

  /// Unpacks a real `.scripting` or `.zip` archive (single OR multi-script bundle) into
  /// one or more reviewable [GbMiniAppPackage] instances (not a runtime guarantee).
  static ScriptingImportResult importFromArchiveBytes(
    Uint8List bytes, {
    String? fileName,
    String? subdirFilter,
    Locale? locale,
    String? localeTag,
  }) {
    if (bytes.isEmpty) {
      return const ScriptingImportResult(
        ok: false,
        errors: ['导入文件为空'],
        sourceFormat: 'scripting_archive',
      );
    }

    if (bytes.length > 16 * 1024 * 1024) return _failure('文件过大，上限 16 MiB');
    try {
      if (bytes.length < 2 || bytes[0] != 0x50 || bytes[1] != 0x4b) {
        if (bytes.length > 2 * 1024 * 1024 || bytes.contains(0)) {
          return _failure('不支持的文件格式，请选择未加密的 ZIP 或 UTF-8 源码');
        }
        return importFromText(
          utf8.decode(bytes),
          suggestedName: fileName,
          locale: locale,
          localeTag: localeTag,
        );
      }
      final rawFiles = readCheckedScriptZip(bytes, crc32: _crc32);
      return _importCheckedFiles(
        rawFiles,
        fileName: fileName,
        subdirFilter: subdirFilter,
        locale: locale,
        localeTag: localeTag,
      );
    } on FormatException catch (e) {
      return _failure(e.message);
    } catch (_) {
      return _failure('压缩包结构不完整或数据异常');
    }
  }

  static ScriptingImportResult _failure(String detail) =>
      ScriptingImportResult(ok: false, errors: [detail], sourceFormat: 'scripting_archive');

  static ScriptingImportResult _importCheckedFiles(
    Map<String, Uint8List> rawFiles, {
    String? fileName,
    String? subdirFilter,
    Locale? locale,
    String? localeTag,
    bool nested = false,
  }) {
    final realFiles = rawFiles.keys.where((path) {
      final segments = path.split('/');
      return !segments.contains('__MACOSX') &&
          !segments.contains('.git') &&
          !segments.last.startsWith('._') &&
          segments.last != '.DS_Store';
    }).toList(growable: false);

    if (realFiles.isEmpty) {
      return const ScriptingImportResult(
        ok: false,
        errors: ['压缩包内未找到可用脚本文件'],
        sourceFormat: 'scripting_archive',
      );
    }

    // Detect single top-level wrapper folder (standard iOS Scripting exports `<Name>/script.json` + `<Name>/index.tsx`,
    // and GitHub repo zips export `<repo>-main/<ScriptA>/script.json`, `<repo>-main/<ScriptB>/script.json`).
    String stripPrefix = '';
    final topFolders = <String>{};
    var allNested = true;
    for (final e in realFiles) {
      final slash = e.indexOf('/');
      if (slash <= 0) {
        allNested = false;
        break;
      }
      topFolders.add(e.substring(0, slash));
    }
    if (allNested && topFolders.length == 1) {
      stripPrefix = '${topFolders.first}/';
    }

    // Check whether this archive contains MULTIPLE independent scripts (each with its own `script.json`),
    // e.g. iOS Scripting multi-script export or a GitHub collection repository ZIP!
    var normalizedEntries = <({String relPath, String origPath})>[
      for (final e in realFiles)
        (
          relPath: stripPrefix.isNotEmpty && e.startsWith(stripPrefix)
              ? e.substring(stripPrefix.length)
              : e,
          origPath: e,
        ),
    ].where((e) => e.relPath.isNotEmpty).toList(growable: false);

    if (subdirFilter != null && subdirFilter.trim().isNotEmpty) {
      final normSub = subdirFilter.trim().replaceAll(RegExp(r'^/+|/+$'), '');
      final subPrefix = '$normSub/';
      final filtered = normalizedEntries
          .where((e) => e.relPath.startsWith(subPrefix))
          .map((e) => (relPath: e.relPath.substring(subPrefix.length), origPath: e.origPath))
          .where((e) => e.relPath.isNotEmpty)
          .toList(growable: false);
      if (filtered.isEmpty) return _failure('指定的目录不存在，未导入其他项目');
      normalizedEntries = filtered;
    }

    final manifestDirs = <String>{};
    for (final item in normalizedEntries) {
      final parts = item.relPath.split('/');
      if (parts.length >= 2 && parts.last.toLowerCase() == 'script.json') {
        manifestDirs.add(parts.sublist(0, parts.length - 1).join('/'));
      }
    }
    if (manifestDirs.length > 64) return _failure('合集最多支持 64 个项目，请分批导入');
    final hasRootManifest = normalizedEntries.any((e) => e.relPath.toLowerCase() == 'script.json');
    final hasRootEntry = normalizedEntries.any(
      (e) => !e.relPath.contains('/') && isScriptModule(e.relPath),
    );

    // A community repository may contain exported .scripting files instead
    // of source directories. Decode one collection level only, with one shared
    // expansion budget. Never execute an entry while inspecting a collection.
    final bundles =
        normalizedEntries.where((e) => e.relPath.toLowerCase().endsWith('.scripting')).toList();
    if (!hasRootManifest && !hasRootEntry && bundles.isNotEmpty) {
      if (nested || bundles.length > 64 || manifestDirs.isNotEmpty) {
        return _failure('请将嵌套或混合合集拆成单层，每批不超过 64 个应用');
      }
      final packages = <GbMiniAppPackage>[];
      final notes = <String>[];
      var budget = 32 * 1024 * 1024 - rawFiles.values.fold<int>(0, (sum, e) => sum + e.length);
      for (final item in bundles) {
        final inner =
            readCheckedScriptZip(rawFiles[item.origPath]!, crc32: _crc32, maxTotal: budget);
        budget -= inner.values.fold<int>(0, (sum, e) => sum + e.length);
        final sub = _importCheckedFiles(
          inner,
          fileName: item.relPath,
          locale: locale,
          localeTag: localeTag,
          nested: true,
        );
        notes.addAll([...sub.errors, ...sub.warnings].map((e) => '[${item.relPath}] $e'));
        if (sub.ok) packages.addAll(sub.allPackages);
        if (packages.length > 64) return _failure('合集超过 64 个应用，请分批导入');
      }
      if (packages.isEmpty) return _failure(notes.firstOrNull ?? '合集没有可用入口');
      return ScriptingImportResult(
          ok: true,
          package: packages.first,
          packages: packages,
          warnings: notes,
          sourceFormat: 'scripting_archive');
    }
    if (!hasRootManifest && !hasRootEntry && manifestDirs.length >= 2) {
      final importedPkgs = <GbMiniAppPackage>[];
      final allErrors = <String>[];
      final allWarnings = <String>[];
      final sortedDirs = manifestDirs.toList()..sort();
      if (sortedDirs.any((dir) => sortedDirs.any((other) => dir.startsWith('$other/')))) {
        return _failure('合集中的脚本目录相互嵌套，请分别导入');
      }
      for (final dir in sortedDirs) {
        final dirPrefix = '$dir/';
        final subset = normalizedEntries
            .where((e) => e.relPath.startsWith(dirPrefix))
            .map((e) => (relPath: e.relPath.substring(dirPrefix.length), origPath: e.origPath))
            .where((e) => e.relPath.isNotEmpty)
            .toList(growable: false);
        final subRes = _buildSingleScriptFromEntries(
          rawFiles: rawFiles,
          entries: subset,
          fallbackName: _cleanBaseName(dir.split('/').last),
          locale: locale,
          localeTag: localeTag,
        );
        allWarnings.addAll(subRes.warnings.map((e) => '[$dir] $e'));
        if (subRes.ok && subRes.package != null) {
          importedPkgs.add(subRes.package!);
        } else {
          allErrors.addAll(subRes.errors.map((err) => '[$dir] $err'));
        }
      }
      if (importedPkgs.isNotEmpty) {
        return ScriptingImportResult(
          ok: true,
          package: importedPkgs.first,
          packages: importedPkgs,
          warnings: [...allWarnings, ...allErrors],
          sourceFormat: 'scripting_archive',
        );
      }
      return ScriptingImportResult(
        ok: false,
        errors: allErrors.isNotEmpty ? allErrors : const ['批量导入压缩包中的脚本均解析失败'],
        warnings: allWarnings,
        sourceFormat: 'scripting_archive',
      );
    }

    // Also handle single nested subdirectory containing `script.json` (e.g. `dist/my-script/script.json`)
    if (!hasRootManifest && !hasRootEntry && manifestDirs.length == 1) {
      final dir = manifestDirs.first;
      final dirPrefix = '$dir/';
      final subset = normalizedEntries
          .where((e) => e.relPath.startsWith(dirPrefix))
          .map((e) => (relPath: e.relPath.substring(dirPrefix.length), origPath: e.origPath))
          .where((e) => e.relPath.isNotEmpty)
          .toList(growable: false);
      return _buildSingleScriptFromEntries(
        rawFiles: rawFiles,
        entries: subset,
        fallbackName: _cleanBaseName(dir.split('/').last),
        locale: locale,
        localeTag: localeTag,
      );
    }

    return _buildSingleScriptFromEntries(
      rawFiles: rawFiles,
      entries: normalizedEntries,
      fallbackName: _cleanBaseName(
        stripPrefix.isNotEmpty
            ? stripPrefix.replaceAll('/', '')
            : (fileName ?? 'Imported Script'),
      ),
      locale: locale,
      localeTag: localeTag,
    );
  }

  static String _decodeUtf16Bytes(Uint8List bytes, {required bool littleEndian}) {
    final codeUnits = <int>[];
    for (var i = 2; i + 1 < bytes.length; i += 2) {
      final unit = littleEndian
          ? (bytes[i] | (bytes[i + 1] << 8))
          : ((bytes[i] << 8) | bytes[i + 1]);
      codeUnits.add(unit);
    }
    return String.fromCharCodes(codeUnits);
  }

  static bool _containsBinaryControlBytes(Uint8List bytes) {
    for (final b in bytes) {
      if (b == 0x00 ||
          (b < 0x09) ||
          b == 0x0B ||
          b == 0x0C ||
          (b >= 0x0E && b <= 0x1F)) {
        return true;
      }
    }
    return false;
  }

  static ScriptingImportResult _buildSingleScriptFromEntries({
    required Map<String, Uint8List> rawFiles,
    required List<({String relPath, String origPath})> entries,
    required String fallbackName,
    Locale? locale,
    String? localeTag,
  }) {
    final extractedFiles = <String, String>{};
    final warnings = <String>[];

    for (final entry in entries) {
      final relPath = entry.relPath;
      final lower = relPath.toLowerCase();
      final ext = _extensionOf(lower);
      final raw = rawFiles[entry.origPath]!;
      if (_textExtensions.contains(ext)) {
        final isStrictUtf8 = _codeExtensions.contains(ext) || lower == 'script.json';
        try {
          extractedFiles[relPath] = _stripBom(utf8.decode(raw));
        } on FormatException {
          if (isStrictUtf8) {
            return _failure('$relPath: 需要 UTF-8 编码，请转换后重试');
          }
          // Tolerant decoding for non-code text/resource files (UTF-16 BOM, Latin1/GBK, or binary fallback).
          if (raw.length >= 2 && raw[0] == 0xFF && raw[1] == 0xFE) {
            extractedFiles[relPath] = _stripBom(_decodeUtf16Bytes(raw, littleEndian: true));
            warnings.add('$relPath: 检测到 UTF-16LE 编码，已自动转换导入');
          } else if (raw.length >= 2 && raw[0] == 0xFE && raw[1] == 0xFF) {
            extractedFiles[relPath] = _stripBom(_decodeUtf16Bytes(raw, littleEndian: false));
            warnings.add('$relPath: 检测到 UTF-16BE 编码，已自动转换导入');
          } else if (_containsBinaryControlBytes(raw)) {
            final mime = _binaryAssetMimes[ext] ?? 'application/octet-stream';
            extractedFiles[relPath] = 'data:$mime;base64,${base64Encode(raw)}';
            warnings.add('$relPath: 非 UTF-8 文本且包含二进制字节，已按二进制资源安全保留');
          } else {
            extractedFiles[relPath] = _stripBom(latin1.decode(raw));
            warnings.add('$relPath: 非 UTF-8 文本编码，已宽容解码导入');
          }
        }
      } else {
        // Keep unknown assets opaque for a lossless export, never evaluate them.
        final mime = _binaryAssetMimes[ext] ?? 'application/octet-stream';
        extractedFiles[relPath] = 'data:$mime;base64,${base64Encode(raw)}';
      }
    }

    if (extractedFiles.keys
            .any((p) => RegExp(r'\.(?:enc|protected|sjs)$').hasMatch(p.toLowerCase())) &&
        !extractedFiles.keys.any(isScriptModule)) {
      return _failure('加密或受保护的脚本需要原作者提供明文源码');
    }

    // Check if it's a GrassBag JSON package zipped up
    if (extractedFiles.length == 1 && extractedFiles.keys.first.toLowerCase().endsWith('.json')) {
      final singleJson = extractedFiles.values.first;
      return importFromText(singleJson, suggestedName: fallbackName);
    }

    // Parse script.json metadata if present (official iOS Scripting manifest!)
    Map<String, dynamic> scriptMeta = const <String, dynamic>{};
    final scriptJsonKey = extractedFiles.keys
        .where((k) => k.toLowerCase() == 'script.json')
        .firstOrNull;
    if (scriptJsonKey != null) {
      try {
        final decoded = jsonDecode(extractedFiles[scriptJsonKey]!);
        if (decoded is! Map) return _failure('script.json: 应为 JSON 对象');
        scriptMeta = Map<String, dynamic>.from(decoded);
      } on FormatException catch (e) {
        return _failure('script.json: 格式错误，位置 ${(e.offset ?? 0) + 1}，请修复后重试');
      }
    }

    // Locate entry file & optional widget.tsx
    final entryFile = _pickEntryFile(extractedFiles, manifest: scriptMeta);
    if (entryFile == null) {
      return _failure('未找到可用入口：请检查 script.json 的 entry 或添加非空 index.tsx / widget.tsx');
    }
    final widgetFile = _pickWidgetFile(extractedFiles);
    if (entryFile == widgetFile) warnings.add('仅有组件入口，使用 $entryFile 预览；不会安装系统桌面小组件。');
    if (isExtensionOnly(entryFile)) warnings.add('$entryFile 是系统扩展，仅导入源码，不会注册或运行系统扩展。');

    // Validate entry file strictly; collect non-fatal warnings for auxiliary files so real
    // exported `.scripting` bundles with helper/.d.ts/intent files import cleanly!
    final validation = _validateCodeFilesSplit(extractedFiles, entryFile);
    warnings.addAll(validation.warnings);
    if (validation.fatalErrors.isNotEmpty) {
      return ScriptingImportResult(
        ok: false,
        errors: validation.fatalErrors,
        warnings: warnings,
        sourceFormat: 'scripting_archive',
      );
    }

    final pkg = _buildScriptingPackage(
      files: extractedFiles,
      entryFile: entryFile,
      widgetFile: widgetFile,
      scriptMeta: scriptMeta,
      fallbackName: fallbackName,
      locale: locale,
      localeTag: localeTag,
    );

    return ScriptingImportResult(
      ok: true,
      package: pkg,
      packages: [pkg],
      warnings: warnings,
      sourceFormat: 'scripting_archive',
    );
  }

  /// Smart auto-detecting text importer:
  /// 1. GrassBag JSON (`GbUiProtocol v1/v2`)
  /// 2. Scripting TSX / TS / JSX / JS source (including ```tsx / ```scripting code fences)
  /// 3. `script.json` + inline code bundle
  static ScriptingImportResult importFromText(
    String rawInput, {
    String? suggestedName,
    Locale? locale,
    String? localeTag,
  }) {
    if (rawInput.length > 16 * 1024 * 1024 || utf8.encode(rawInput).length > 16 * 1024 * 1024) {
      return _failure('文本包上限 16 MiB');
    }
    final cleaned = _stripMarkdownCodeFences(_stripBom(rawInput).trim());
    if (cleaned.isEmpty) {
      return const ScriptingImportResult(
        ok: false,
        errors: ['输入内容为空'],
      );
    }

    if (_looksLikeHtmlPage(cleaned)) {
      return const ScriptingImportResult(
        ok: false,
        errors: ['检测到输入内容是网页 HTML（如未转换的页面链接或 404 页），请粘贴脚本源码、.scripting 包直链或 GitHub 仓库/文件链接'],
        sourceFormat: 'scripting_tsx',
      );
    }

    // 1. Try GrassBag JSON or serialized GbMiniAppPackage first if it starts with '{'
    if (cleaned.startsWith('{')) {
      final jsonRes = GbMiniAppValidationResult.parseAndValidateJson(cleaned);
      if (jsonRes.ok && jsonRes.package != null) {
        final pkg = jsonRes.package!;
        if (pkg.isScripting) {
          final review = _validateCodeFilesSplit(pkg.files, pkg.entryFile);
          final syntaxErrors = review.fatalErrors;
          if (syntaxErrors.isNotEmpty) {
            return ScriptingImportResult(
              ok: false,
              errors: syntaxErrors,
              sourceFormat: 'scripting_tsx',
            );
          }
          final detectedPerms =
              GbMiniAppPermissionManager.detectPermissions(pkg).map((p) => p.id).toList();
          return ScriptingImportResult(
            ok: true,
            package: pkg.copyWith(permissions: detectedPerms),
            warnings: review.warnings,
            sourceFormat: 'scripting_tsx',
          );
        }
        return ScriptingImportResult(
          ok: true,
          package: pkg,
          sourceFormat: 'grassbag_json',
        );
      }

      // Check if it is a multi-file bundle JSON `{ scriptJson: {...}, files: { "index.tsx": "..." } }`
      try {
        final decoded = jsonDecode(cleaned);
        if (decoded is Map && decoded['files'] is Map) {
          final files = (decoded['files'] as Map)
              .map((k, v) => MapEntry(k.toString(), v?.toString() ?? ''));
          final meta = decoded['scriptJson'] is Map
              ? Map<String, dynamic>.from(decoded['scriptJson'] as Map)
              : Map<String, dynamic>.from(decoded);
          if (meta['theme'] == null && decoded['theme'] is Map) {
            meta['theme'] = decoded['theme'];
          }
          final entry = _pickEntryFile(files, manifest: meta);
          if (entry == null) return _failure('请指定非空、有效的源码入口');
          {
            final review = _validateCodeFilesSplit(files, entry);
            final errs = review.fatalErrors;
            if (errs.isNotEmpty) {
              return ScriptingImportResult(
                ok: false,
                errors: errs,
                sourceFormat: 'scripting_tsx',
              );
            }
            return ScriptingImportResult(
              ok: true,
              warnings: review.warnings,
              package: _buildScriptingPackage(
                files: files,
                entryFile: entry,
                widgetFile: _pickWidgetFile(files),
                scriptMeta: meta,
                fallbackName: suggestedName ?? 'Scripting 小程序',
                locale: locale,
                localeTag: localeTag,
              ),
              sourceFormat: 'scripting_tsx',
            );
          }
        }
        return _failure(jsonRes.errors.firstOrNull ?? 'JSON 不包含小程序定义或 files');
      } on FormatException {
        if ((suggestedName ?? '').toLowerCase().endsWith('.json')) return _failure('JSON 格式不正确');
      }
    }

    // 2. Parse as Scripting TSX / TS / JSX / JS source code
    if (utf8.encode(cleaned).length > 2 * 1024 * 1024) return _failure('单个源码文件上限 2 MiB');
    final List<String> warnings;
    try {
      final ast = ScriptingParser.parse(cleaned);
      warnings = [
        for (final i in scriptingDependencyIssues(ast, 'index.tsx', {'index.tsx': cleaned}))
          'index.tsx:${i.line}:${i.column} ${i.message}'
      ];
    } on ScriptingSyntaxError catch (e) {
      return ScriptingImportResult(
        ok: false,
        errors: ['index.tsx:${e.line}:${e.column} ${e.message}'],
        sourceFormat: 'scripting_tsx',
      );
    } catch (e) {
      return ScriptingImportResult(
        ok: false,
        errors: ['脚本解析异常：$e'],
        sourceFormat: 'scripting_tsx',
      );
    }

    final meta = _extractHeaderMetaComments(cleaned);
    final inferredName = meta['name']?.toString().trim().isNotEmpty == true
        ? meta['name'].toString().trim()
        : (_inferComponentName(cleaned) ?? _cleanBaseName(suggestedName ?? 'Scripting 小程序'));
    final files = <String, String>{'index.tsx': cleaned};

    final pkg = _buildScriptingPackage(
      files: files,
      entryFile: 'index.tsx',
      scriptMeta: meta,
      fallbackName: inferredName,
      locale: locale,
      localeTag: localeTag,
    );

    return ScriptingImportResult(
      ok: true,
      package: pkg,
      warnings: warnings,
      sourceFormat: 'scripting_tsx',
    );
  }

  /// Imports one or more scripts / `.scripting` packages from a `scripting://`,
  /// `https://scripting.fun/import_scripts?urls=[...]`, GitHub raw/blob URL, or direct `.scripting`/`.zip`/`.tsx` URL!
  static Future<ScriptingImportResult> importFromUrl(
    String rawUrl, {
    Locale? locale,
    String? localeTag,
  }) async {
    final trimmed = rawUrl.trim();
    final downloadUrls = extractDownloadUrlsFromScriptingLink(trimmed);
    if (downloadUrls.isEmpty || downloadUrls.length > 8 || !downloadUrls.every(acceptsDownload)) {
      return const ScriptingImportResult(
        ok: false,
        errors: ['请选择 1 到 8 个 HTTPS 源码或脚本包直链'],
        sourceFormat: 'scripting_url',
      );
    }

    final collected = <GbMiniAppPackage>[];
    final errors = <String>[];
    final warnings = <String>[];

    var totalBytes = 0;
    final queue = List<String>.of(downloadUrls);
    final visited = <String>{};

    while (queue.isNotEmpty) {
      final rawTarget = queue.removeAt(0);
      final resolved = _resolveRemoteTarget(rawTarget);
      final targetUrl = resolved.downloadUrl;
      if (!visited.add('$targetUrl#${resolved.subdirFilter ?? ""}')) continue;

      if (!acceptsDownload(targetUrl)) return _failure('无效的下载地址');
      final host = Uri.parse(targetUrl).host;
      try {
        var resp = await miniAppHttpFetch(targetUrl, scriptImport: true);
        if (!resp.ok &&
            resolved.fallbackZipUrl != null &&
            Uri.parse(resolved.fallbackZipUrl!).host == host) {
          resp = await miniAppHttpFetch(resolved.fallbackZipUrl!, scriptImport: true);
        }
        if (!resp.ok) {
          errors.add('下载脚本失败（HTTP ${resp.status}）：$host，请使用最终下载直链');
          continue;
        }
        final uri = Uri.tryParse(targetUrl);
        final nameHint = resolved.subdirFilter != null && resolved.subdirFilter!.isNotEmpty
            ? resolved.subdirFilter!.split('/').last
            : (uri != null && uri.pathSegments.isNotEmpty
                ? Uri.decodeComponent(uri.pathSegments.last)
                : 'remote.scripting');
        final bytes = resp.bodyBytes;
        final isZip = bytes.length >= 4 &&
            bytes[0] == 0x50 &&
            bytes[1] == 0x4B &&
            (bytes[2] == 0x03 || bytes[2] == 0x05 || bytes[2] == 0x07);

        totalBytes += bytes.length;
        if (totalBytes > 16 * 1024 * 1024) return _failure('本次下载总计超过 16 MiB，请分批导入');
        if (!isZip && _looksLikeHtmlPage(resp.bodyText)) {
          errors.add('$host 返回网页，请粘贴脚本或压缩包的 HTTPS 直链');
          continue;
        }

        final subRes = isZip
            ? importFromArchiveBytes(
                bytes,
                fileName: nameHint,
                subdirFilter: resolved.subdirFilter,
                locale: locale,
                localeTag: localeTag,
              )
            : importFromArchiveBytes(
                bytes,
                fileName: nameHint,
                locale: locale,
                localeTag: localeTag,
              );
        warnings.addAll(subRes.warnings);
        if (subRes.ok) {
          collected.addAll(subRes.allPackages);
          if (collected.length > 64) return _failure('一次最多导入 64 个项目');
        } else {
          errors.addAll(subRes.errors);
        }
      } catch (_) {
        errors.add('获取 $host 失败，请检查连接、文件大小或使用最终下载直链');
      }
    }

    if (collected.isEmpty) {
      return ScriptingImportResult(
        ok: false,
        errors: errors.isNotEmpty ? errors : const ['未能从链接导入有效脚本'],
        warnings: warnings,
        sourceFormat: 'scripting_url',
      );
    }
    return ScriptingImportResult(
      ok: true,
      package: collected.first,
      packages: collected,
      warnings: [...warnings, ...errors],
      sourceFormat: 'scripting_url',
    );
  }

  /// Normalizes GitHub `blob` / `raw` / `tree` / repo URLs into direct download URLs.
  static String normalizeRemoteDownloadUrl(String raw) => _resolveRemoteTarget(raw).downloadUrl;

  /// Extracts target download URLs from `scripting://import_scripts?urls=...`,
  /// `https://scripting.fun/import_scripts?urls=...`, or direct `.scripting`/`.tsx`/`.json` URLs.
  static List<String> extractDownloadUrlsFromScriptingLink(String raw) {
    final trimmed = raw.trim();
    final uri = Uri.tryParse(trimmed);
    if (uri == null) return const [];

    // A run link can legitimately contain arguments named url or script.
    // Never treat a launch, editor or unknown action as a remote import.
    if (uri.scheme == 'scripting' &&
        !const {'import_scripts', 'import'}.contains(uri.authority.toLowerCase())) {
      return const [];
    }
    if (uri.scheme == 'scripting' ||
        (const {'scripting.fun', 'www.scripting.fun'}.contains(uri.host.toLowerCase()) &&
            (uri.path.contains('import_scripts') || uri.path.contains('import')))) {
      final rawUrls = uri.queryParameters['urls'] ??
          uri.queryParameters['url'] ??
          uri.queryParameters['script'];
      if (rawUrls != null && rawUrls.trim().isNotEmpty) {
        var decoded = rawUrls.trim();
        if (decoded.startsWith('%5B') || decoded.startsWith('%5b') || decoded.startsWith('http%3A') || decoded.startsWith('https%3A')) {
          try {
            decoded = Uri.decodeComponent(decoded).trim();
          } catch (_) {}
        }
        if (decoded.startsWith('[')) {
          try {
            final parsed = jsonDecode(decoded);
            if (parsed is List) {
              return parsed
                  .map((e) => e.toString().trim())
                  .where((u) => u.startsWith('http://') || u.startsWith('https://'))
                  .toList(growable: false);
            }
          } catch (_) {}
        }
        if (decoded.startsWith('http://') || decoded.startsWith('https://')) {
          return <String>[decoded];
        }
      }
    }

    if (uri.scheme == 'http' || uri.scheme == 'https') {
      return <String>[trimmed];
    }
    return const [];
  }

  /// Builds an official iOS Scripting compatible `script.json` manifest map.
  static Map<String, dynamic> buildScriptJson(GbMiniAppPackage pkg) {
    final base = Map<String, dynamic>.from(pkg.scriptingMeta);
    base.remove('_gbAiReview');
    base.remove('_gbL10n');
    base['name'] = pkg.name;
    if (pkg.isScripting) base['entry'] = pkg.entryFile;
    base['description'] = pkg.subtitle;
    base['version'] = pkg.version;
    base['icon'] = pkg.icon;
    final origColor = pkg.scriptingMeta['color']?.toString().trim();
    if (origColor != null &&
        origColor.isNotEmpty &&
        _normalizeAccent(origColor) == pkg.accent) {
      base['color'] = origColor;
    } else {
      base['color'] = pkg.accent;
    }
    final existingAuthor = base['author'];
    if (existingAuthor is Map) {
      final authorMap = Map<String, dynamic>.from(existingAuthor);
      authorMap['name'] = pkg.author;
      base['author'] = authorMap;
    } else {
      base['author'] = <String, dynamic>{'name': pkg.author};
    }
    if (pkg.permissions.isNotEmpty) {
      base['permissions'] = pkg.permissions;
    }
    if (pkg.theme != null) {
      base['theme'] = pkg.theme!.toJson();
    } else {
      base.remove('theme');
    }
    return base;
  }

  /// Parses full structured metadata (`rawColor`, `remoteResource`, `contributors`,
  /// `runInBackground`, `intentInputTypes`, `localizedNames`, `localizedDescriptions`)
  /// from an official `script.json` map.
  static ScriptingManifestMetadata parseManifestMetadata(Map<String, dynamic> scriptMeta) {
    final rawColor = scriptMeta['color']?.toString().trim();
    final remoteResource = ScriptingRemoteResource.tryParse(scriptMeta['remoteResource']);
    final contributors = <ScriptingContributor>[];
    final rawContributors = scriptMeta['contributors'];
    if (rawContributors is List) {
      for (final item in rawContributors) {
        final parsed = ScriptingContributor.tryParse(item);
        if (parsed != null) contributors.add(parsed);
      }
    }
    final intentInputTypes = <String>[];
    final rawIntents = scriptMeta['intentInputTypes'];
    if (rawIntents is List) {
      for (final item in rawIntents) {
        final s = item?.toString().trim() ?? '';
        if (s.isNotEmpty) intentInputTypes.add(s);
      }
    }
    final localizedNames = <String, String>{};
    if (scriptMeta['localizedNames'] is Map) {
      for (final e in (scriptMeta['localizedNames'] as Map).entries) {
        final k = e.key.toString().trim();
        final v = e.value?.toString().trim() ?? '';
        if (k.isNotEmpty && v.isNotEmpty) localizedNames[k] = v;
      }
    }
    final localizedDescriptions = <String, String>{};
    if (scriptMeta['localizedDescriptions'] is Map) {
      for (final e in (scriptMeta['localizedDescriptions'] as Map).entries) {
        final k = e.key.toString().trim();
        final v = e.value?.toString().trim() ?? '';
        if (k.isNotEmpty && v.isNotEmpty) localizedDescriptions[k] = v;
      }
    }
    final rawBg = scriptMeta['runInBackground'];
    final runInBackground = rawBg == true ||
        (rawBg is String && rawBg.trim().toLowerCase() == 'true');
    return ScriptingManifestMetadata(
      rawColor: (rawColor != null && rawColor.isNotEmpty) ? rawColor : null,
      accentBucket: legacyAccentBucket(rawColor),
      remoteResource: remoteResource,
      contributors: List<ScriptingContributor>.unmodifiable(contributors),
      runInBackground: runInBackground,
      intentInputTypes: List<String>.unmodifiable(intentInputTypes),
      localizedNames: Map<String, String>.unmodifiable(localizedNames),
      localizedDescriptions: Map<String, String>.unmodifiable(localizedDescriptions),
      author: ScriptingContributor.tryParse(scriptMeta['author']),
    );
  }

  /// Convenience wrapper around [parseManifestMetadata] for an imported [GbMiniAppPackage].
  static ScriptingManifestMetadata parsePackageMetadata(GbMiniAppPackage pkg) =>
      parseManifestMetadata(pkg.scriptingMeta);

  /// Exports a Scripting Mini-App as a valid pure-Dart uncompressed `.scripting` ZIP archive
  /// containing `<id>/script.json` + all source files AND raw binary assets — directly importable
  /// back into GrassBag or official iOS Scripting!
  static Uint8List exportAsScriptingZipBytes(GbMiniAppPackage pkg) {
    if (!pkg.files.keys.every(isSafeScriptingPath)) throw const FormatException('导出包含非法路径');
    final rawFolder = pkg.id.replaceAll(RegExp(r'[^a-zA-Z0-9._-]'), '_');
    final folder = isSafeScriptingPath(rawFolder) ? rawFolder : 'Script';
    final entries = <String, Uint8List>{};
    final scriptJsonStr =
        const JsonEncoder.withIndent('  ').convert(buildScriptJson(pkg));
    entries['$folder/script.json'] = Uint8List.fromList(utf8.encode(scriptJsonStr));
    final files = pkg.files.isNotEmpty
        ? pkg.files
        : <String, String>{'index.tsx': pkg.toPrettyJson()};
    for (final e in files.entries) {
      if (e.key.toLowerCase() == 'script.json') continue;
      final val = e.value;
      if (val.startsWith('data:') && val.contains(';base64,')) {
        try {
          final b64 = val.substring(val.indexOf(';base64,') + 8);
          entries['$folder/${e.key}'] = base64Decode(b64);
          continue;
        } catch (_) {}
      }
      entries['$folder/${e.key}'] = Uint8List.fromList(utf8.encode(val));
    }
    return _buildStoredZip(entries);
  }

  /// Resolves [relativePath] inside [rootDirectory] with strict zero-traversal
  /// validation. Returns `null` if [relativePath] is empty, absolute, contains
  /// `..`/`.`/backslashes/colons/control chars, or escapes [rootDirectory].
  static String? resolveSafeAssetTargetPath(String rootDirectory, String relativePath) {
    final cleanRoot = rootDirectory.replaceAll('\\', '/').trim();
    if (cleanRoot.isEmpty || cleanRoot.contains('\u0000')) return null;
    var normRoot = cleanRoot;
    while (normRoot.length > 1 && normRoot.endsWith('/')) {
      if (normRoot.length == 3 && normRoot[1] == ':') break;
      normRoot = normRoot.substring(0, normRoot.length - 1);
    }
    final cleanRel = relativePath.trim();
    if (!isSafeScriptingPath(cleanRel)) return null;
    final candidate = '$normRoot/$cleanRel';
    // Verify lexical normalization does not alter or escape the root prefix.
    final segs = cleanRel.split('/');
    for (final seg in segs) {
      if (seg.isEmpty || seg == '.' || seg == '..') return null;
    }
    if (candidate == normRoot || !candidate.startsWith('$normRoot/')) return null;
    return candidate;
  }

  static bool _shouldMaterializeEntry(String relPath, String value, {required bool includeTextFiles}) {
    if (includeTextFiles) return true;
    if (value.startsWith('data:') && value.contains(';base64,')) return true;
    final ext = _extensionOf(relPath.toLowerCase());
    return _materializableAssetExtensions.contains(ext);
  }

  /// Materializes binary & media/font assets (or all files when [includeTextFiles]
  /// is `true`) from [pkg] into the Mini-App's sandboxed `Script.directory` via
  /// [MiniAppFileSandbox], strictly rejecting any path-traversal attempts.
  ///
  /// Does not mutate [pkg.files], so [exportAsScriptingZipBytes] stays lossless.
  static Future<ScriptingAssetMaterializationResult> materializePackageAssetsToDirectory(
    GbMiniAppPackage pkg, {
    MiniAppFileSandbox? sandbox,
    bool includeTextFiles = false,
    bool overwriteExisting = true,
    int maxTotalBytes = 32 * 1024 * 1024,
  }) async {
    final effectiveSandbox = sandbox ?? MiniAppFileSandbox(pkg.id);
    final rootDir = effectiveSandbox.rootPath;
    final written = <String, String>{};
    final rejected = <String, String>{};
    var totalBytes = 0;

    for (final entry in pkg.files.entries) {
      final relPath = entry.key;
      final val = entry.value;
      final targetPath = resolveSafeAssetTargetPath(rootDir, relPath);
      if (targetPath == null) {
        rejected[relPath] = '非法或越界资源路径，已拦截';
        continue;
      }
      if (!_shouldMaterializeEntry(relPath, val, includeTextFiles: includeTextFiles)) {
        continue;
      }

      final Uint8List decodedBytes;
      if (val.startsWith('data:') && val.contains(';base64,')) {
        try {
          final b64 = val.substring(val.indexOf(';base64,') + 8);
          decodedBytes = base64Decode(b64);
        } catch (_) {
          rejected[relPath] = 'Base64 资源编码损坏，跳过写入';
          continue;
        }
      } else {
        decodedBytes = Uint8List.fromList(utf8.encode(val));
      }

      if (totalBytes + decodedBytes.length > maxTotalBytes) {
        rejected[relPath] = '超出沙盒资源提取体积上限';
        continue;
      }

      if (!overwriteExisting && await effectiveSandbox.exists(targetPath)) {
        written[relPath] = targetPath;
        continue;
      }

      try {
        await effectiveSandbox.writeAsBytes(targetPath, decodedBytes);
        totalBytes += decodedBytes.length;
        written[relPath] = targetPath;
      } catch (e) {
        rejected[relPath] = '沙盒写入被拦截：$e';
      }
    }

    return ScriptingAssetMaterializationResult(
      rootDirectory: rootDir,
      writtenPaths: Map<String, String>.unmodifiable(written),
      rejectedPaths: Map<String, String>.unmodifiable(rejected),
      totalBytesWritten: totalBytes,
    );
  }

  static GbMiniAppPackage _buildScriptingPackage({
    required Map<String, String> files,
    required String entryFile,
    String? widgetFile,
    required Map<String, dynamic> scriptMeta,
    required String fallbackName,
    Locale? locale,
    String? localeTag,
  }) {
    final effectiveLocale =
        (locale == null && (localeTag == null || localeTag.trim().isEmpty))
            ? _kDefaultImportLocale
            : locale;
    final name = _resolveLocalizedField(
          scriptMeta['localizedNames'],
          scriptMeta['name']?.toString(),
          locale: effectiveLocale,
          localeTag: localeTag,
        ) ??
        fallbackName;
    final subtitle = _resolveLocalizedField(
          scriptMeta['localizedDescriptions'],
          scriptMeta['description']?.toString(),
          locale: effectiveLocale,
          localeTag: localeTag,
        ) ??
        'Scripting TSX 原生小程序';
    final rawIcon = scriptMeta['icon']?.toString().trim() ?? 'sparkles';
    final rawColorStr = scriptMeta['color']?.toString().trim();
    final rawAccent = _normalizeAccent(rawColorStr);
    final version = scriptMeta['version']?.toString().trim().isNotEmpty == true
        ? scriptMeta['version'].toString().trim()
        : '1.0.0';
    final rawAuthor = scriptMeta['author'];
    final author = rawAuthor is Map
        ? (rawAuthor['name']?.toString().trim().isNotEmpty == true
            ? rawAuthor['name'].toString().trim()
            : 'Scripting 社区')
        : (rawAuthor?.toString().trim().isNotEmpty == true
            ? rawAuthor.toString().trim()
            : '我');

    final slug = _slugifyId(scriptMeta['id']?.toString() ?? name);
    final declaredPerms = <String>[];
    if (scriptMeta['permissions'] is List) {
      for (final p in scriptMeta['permissions'] as List) {
        final s = p?.toString().trim() ?? '';
        if (s.isNotEmpty) declaredPerms.add(s);
      }
    }

    // Clone and preserve rich script.json metadata cleanly.
    final normalizedMeta = Map<String, dynamic>.from(scriptMeta);
    final parsedMeta = parseManifestMetadata(normalizedMeta);
    if (parsedMeta.rawColor != null) {
      normalizedMeta['color'] = parsedMeta.rawColor;
    }
    if (parsedMeta.remoteResource != null) {
      normalizedMeta['remoteResource'] = parsedMeta.remoteResource!.toJson();
    }
    if (parsedMeta.contributors.isNotEmpty) {
      normalizedMeta['contributors'] =
          parsedMeta.contributors.map((c) => c.toJson()).toList(growable: false);
    }
    if (normalizedMeta.containsKey('runInBackground')) {
      normalizedMeta['runInBackground'] = parsedMeta.runInBackground;
    }
    if (parsedMeta.intentInputTypes.isNotEmpty) {
      normalizedMeta['intentInputTypes'] = parsedMeta.intentInputTypes;
    }

    // Extract package L10n dictionaries (l10n.json, strings/*.json, locales/*.json, *.lproj/Localizable.strings).
    final l10nBundle = extractL10nBundle(
      files,
      locale: effectiveLocale,
      localeTag: localeTag,
    );
    if (l10nBundle.isNotEmpty) {
      normalizedMeta['_gbL10n'] = l10nBundle.toJson();
    }

    // Ensure script.json is included in files map for Studio IDE multi-file editing
    final enrichedFiles = Map<String, String>.from(files);
    final parsedTheme = MiniAppThemeConfig.tryParse(scriptMeta['theme']);
    final draftPkg = GbMiniAppPackage(
      id: slug,
      name: name,
      subtitle: subtitle,
      icon: rawIcon.isNotEmpty ? rawIcon : 'sparkles',
      accent: rawAccent,
      theme: parsedTheme,
      version: version,
      author: author,
      initialPage: 'home',
      pages: const <String, GbMiniAppPageSpec>{},
      runtimeKind: GbMiniAppRuntimeKind.scripting,
      entryFile: entryFile,
      widgetFile: widgetFile,
      files: enrichedFiles,
      permissions: declaredPerms,
      scriptingMeta: normalizedMeta,
      updatedAtMs: DateTime.now().millisecondsSinceEpoch,
    );

    final detected = GbMiniAppPermissionManager.detectPermissions(draftPkg)
        .map((p) => p.id)
        .toList(growable: false);
    final finalPkg = draftPkg.copyWith(permissions: detected);
    if (!enrichedFiles.keys.any((k) => k.toLowerCase() == 'script.json')) {
      enrichedFiles['script.json'] =
          const JsonEncoder.withIndent('  ').convert(buildScriptJson(finalPkg));
    }
    return finalPkg.copyWith(files: enrichedFiles);
  }

  static String _normalizeLocaleKey(String raw) =>
      raw.trim().replaceAll('_', '-').toLowerCase();

  static ({String lang, String? script, String? country})? _parseLocaleParts({
    Locale? locale,
    String? localeTag,
  }) {
    if (localeTag != null && localeTag.trim().isNotEmpty) {
      final parts = _normalizeLocaleKey(localeTag)
          .split('-')
          .where((p) => p.isNotEmpty)
          .toList();
      if (parts.isEmpty) return null;
      final lang = parts.first;
      String? script;
      String? country;
      for (final seg in parts.skip(1)) {
        if (seg.length == 4 && script == null) {
          script = seg;
        } else if ((seg.length == 2 || seg.length == 3) && country == null) {
          country = seg;
        }
      }
      return (lang: lang, script: script, country: country);
    }
    if (locale != null && locale.languageCode.trim().isNotEmpty) {
      final lang = locale.languageCode.trim().toLowerCase();
      final script = locale.scriptCode?.trim().toLowerCase();
      final country = locale.countryCode?.trim().toLowerCase();
      return (
        lang: lang,
        script: (script != null && script.isNotEmpty) ? script : null,
        country: (country != null && country.isNotEmpty) ? country : null,
      );
    }
    return null;
  }

  static List<String> _buildLocaleCandidateOrder({
    Locale? locale,
    String? localeTag,
  }) {
    final candidates = <String>[];
    void addUnique(String? tag) {
      if (tag == null || tag.isEmpty) return;
      final norm = _normalizeLocaleKey(tag);
      if (norm.isNotEmpty && !candidates.contains(norm)) {
        candidates.add(norm);
      }
    }

    final parsed = _parseLocaleParts(locale: locale, localeTag: localeTag);
    if (parsed != null) {
      final lang = parsed.lang;
      final script = parsed.script;
      final country = parsed.country;
      if (script != null && country != null) {
        addUnique('$lang-$script-$country');
      }
      if (country != null) {
        addUnique('$lang-$country');
      }
      if (script != null) {
        addUnique('$lang-$script');
      }
      // Common Chinese script <-> region equivalences (e.g. zh-CN <-> zh-Hans, zh-TW/HK <-> zh-Hant).
      if (lang == 'zh') {
        if (script == 'hans' || country == 'cn' || country == 'sg') {
          addUnique('zh-hans');
          addUnique('zh-cn');
        } else if (script == 'hant' ||
            country == 'tw' ||
            country == 'hk' ||
            country == 'mo') {
          addUnique('zh-hant');
          addUnique('zh-tw');
          addUnique('zh-hk');
        }
      }
      addUnique(lang);
    }
    addUnique('en');
    addUnique('en-us');
    return candidates;
  }

  /// Dynamically resolves a localized field map (`localizedNames`, `localizedDescriptions`)
  /// using the caller's [locale] / [localeTag]:
  /// exact language+script/region match -> language match -> `en` -> first available key -> [fallback].
  static String? resolveLocalizedField(
    Object? localized,
    String? fallback, {
    Locale? locale,
    String? localeTag,
  }) =>
      _resolveLocalizedField(
        localized,
        fallback,
        locale: locale,
        localeTag: localeTag,
      );

  static String? _resolveLocalizedField(
    Object? localized,
    String? fallback, {
    Locale? locale,
    String? localeTag,
  }) {
    if (localized is Map && localized.isNotEmpty) {
      final normalizedMap = <String, String>{};
      String? firstAvailable;
      for (final entry in localized.entries) {
        final val = entry.value?.toString().trim() ?? '';
        if (val.isEmpty) continue;
        firstAvailable ??= val;
        final normKey = _normalizeLocaleKey(entry.key.toString());
        if (normKey.isNotEmpty && !normalizedMap.containsKey(normKey)) {
          normalizedMap[normKey] = val;
        }
      }

      final candidates =
          _buildLocaleCandidateOrder(locale: locale, localeTag: localeTag);
      for (final cand in candidates) {
        final hit = normalizedMap[cand];
        if (hit != null && hit.isNotEmpty) return hit;
      }

      // Secondary prefix match on requested language (e.g. `fr` matching `fr-ca`).
      final parsed = _parseLocaleParts(locale: locale, localeTag: localeTag);
      if (parsed != null) {
        final langPrefix = '${parsed.lang}-';
        for (final entry in normalizedMap.entries) {
          if (entry.key.startsWith(langPrefix)) return entry.value;
        }
      }
      // English prefix fallback (`en-*`)
      for (final entry in normalizedMap.entries) {
        if (entry.key.startsWith('en-')) return entry.value;
      }
      if (firstAvailable != null) return firstAvailable;
    }
    final f = fallback?.trim();
    return (f != null && f.isNotEmpty) ? f : null;
  }

  /// Parses an Apple `*.lproj/Localizable.strings` file into a key-value map.
  ///
  /// Supports `/* ... */` and `// ...` comments, quoted/unquoted keys, and
  /// standard escapes (`\n`, `\r`, `\t`, `\"`, `\\`, `\uXXXX`, `\UXXXX`).
  static Map<String, String> parseLocalizableStrings(String content) {
    final result = <String, String>{};
    final s = _stripBom(content);
    var i = 0;

    void skipWhitespaceAndComments() {
      while (i < s.length) {
        final ch = s[i];
        if (ch == ' ' || ch == '\t' || ch == '\r' || ch == '\n') {
          i++;
          continue;
        }
        if (ch == '/' && i + 1 < s.length) {
          if (s[i + 1] == '/') {
            i += 2;
            while (i < s.length && s[i] != '\n') {
              i++;
            }
            continue;
          }
          if (s[i + 1] == '*') {
            i += 2;
            while (i + 1 < s.length && !(s[i] == '*' && s[i + 1] == '/')) {
              i++;
            }
            i = (i + 1 < s.length) ? i + 2 : s.length;
            continue;
          }
        }
        break;
      }
    }

    String? readQuotedString() {
      if (i >= s.length || s[i] != '"') return null;
      i++; // consume opening quote
      final buf = StringBuffer();
      while (i < s.length) {
        final ch = s[i++];
        if (ch == '"') return buf.toString();
        if (ch == r'\' && i < s.length) {
          final esc = s[i++];
          switch (esc) {
            case 'n':
              buf.write('\n');
            case 'r':
              buf.write('\r');
            case 't':
              buf.write('\t');
            case '"':
              buf.write('"');
            case r'\':
              buf.write(r'\');
            case 'u' || 'U':
              if (i + 4 <= s.length) {
                final hex = s.substring(i, i + 4);
                final code = int.tryParse(hex, radix: 16);
                if (code != null) {
                  buf.writeCharCode(code);
                  i += 4;
                } else {
                  buf.write(esc);
                }
              } else {
                buf.write(esc);
              }
            default:
              buf.write(esc);
          }
        } else {
          buf.write(ch);
        }
      }
      return null;
    }

    String? readToken() {
      if (i >= s.length) return null;
      if (s[i] == '"') return readQuotedString();
      final start = i;
      while (i < s.length &&
          s[i] != '=' &&
          s[i] != ';' &&
          s[i] != ' ' &&
          s[i] != '\t' &&
          s[i] != '\r' &&
          s[i] != '\n') {
        i++;
      }
      return i > start ? s.substring(start, i) : null;
    }

    while (i < s.length) {
      skipWhitespaceAndComments();
      if (i >= s.length) break;
      final key = readToken();
      if (key == null || key.isEmpty) {
        i++;
        continue;
      }
      skipWhitespaceAndComments();
      if (i >= s.length || s[i] != '=') {
        while (i < s.length && s[i] != ';') {
          i++;
        }
        if (i < s.length) i++;
        continue;
      }
      i++; // consume '='
      skipWhitespaceAndComments();
      final value = readToken();
      skipWhitespaceAndComments();
      if (i < s.length && s[i] == ';') i++;
      if (value != null) {
        result[key] = value;
      }
    }
    return result;
  }

  static bool _looksLikeLocaleTagKey(String raw) {
    final norm = _normalizeLocaleKey(raw);
    if (norm == 'base' || norm == 'default') return true;
    return RegExp(r'^[a-z]{2,3}(?:-[a-z0-9]{2,8}){0,2}$').hasMatch(norm);
  }

  static void _flattenJsonStrings(
    Map<dynamic, dynamic> source,
    Map<String, String> target, {
    String prefix = '',
  }) {
    for (final entry in source.entries) {
      final seg = entry.key.toString().trim();
      if (seg.isEmpty) continue;
      final fullKey = prefix.isEmpty ? seg : '$prefix.$seg';
      final val = entry.value;
      if (val is Map) {
        _flattenJsonStrings(val, target, prefix: fullKey);
      } else if (val != null) {
        target[fullKey] = val.toString();
      }
    }
  }

  /// Extracts L10n dictionaries from `l10n.json`, `strings/*.json`, `locales/*.json`,
  /// and `*.lproj/Localizable.strings`, returning a [ScriptingL10nBundle] ready
  /// for runtime `L10n` global injection.
  static ScriptingL10nBundle extractL10nBundle(
    Map<String, String> files, {
    Locale? locale,
    String? localeTag,
  }) {
    final tables = <String, Map<String, String>>{};
    Map<String, String> bucketFor(String loc) {
      final clean = loc.trim();
      final key = clean.isEmpty ? 'default' : clean;
      return tables.putIfAbsent(key, () => <String, String>{});
    }

    for (final entry in files.entries) {
      final path = entry.key;
      final lower = path.toLowerCase();
      final raw = entry.value;

      // 1. Root `l10n.json`
      if (lower == 'l10n.json') {
        try {
          final decoded = jsonDecode(raw);
          if (decoded is Map && decoded.isNotEmpty) {
            final mapValues = decoded.values.whereType<Map>().toList();
            final topAllMaps = mapValues.length == decoded.length;
            final topKeysLookLocale =
                decoded.keys.every((k) => _looksLikeLocaleTagKey(k.toString()));
            if (topAllMaps && topKeysLookLocale) {
              // Locale-keyed: { "en": { "hello": "Hello" }, "zh-Hans": { "hello": "你好" } }
              for (final e in decoded.entries) {
                _flattenJsonStrings(
                  e.value as Map,
                  bucketFor(e.key.toString()),
                );
              }
            } else if (topAllMaps &&
                mapValues.every((m) =>
                    m.isNotEmpty &&
                    m.keys.every((k) => _looksLikeLocaleTagKey(k.toString())) &&
                    m.values.every((v) => v is! Map))) {
              // Key-first: { "hello": { "en": "Hello", "zh": "你好" } }
              for (final e in decoded.entries) {
                final strKey = e.key.toString().trim();
                if (strKey.isEmpty) continue;
                for (final locEntry in (e.value as Map).entries) {
                  if (locEntry.value != null) {
                    bucketFor(locEntry.key.toString())[strKey] =
                        locEntry.value.toString();
                  }
                }
              }
            } else {
              _flattenJsonStrings(decoded, bucketFor('default'));
            }
          }
        } catch (_) {}
        continue;
      }

      // 2. `strings/<locale>.json`, `locales/<locale>.json`, or `locales/<locale>/<ns>.json`
      final jsonDirMatch = RegExp(
        r'^(?:strings|locales)/([^/]+)(?:/([^/]+))?\.json$',
        caseSensitive: false,
      ).firstMatch(path);
      if (jsonDirMatch != null) {
        final loc = jsonDirMatch.group(1)!;
        final ns = jsonDirMatch.group(2);
        try {
          final decoded = jsonDecode(raw);
          if (decoded is Map) {
            final prefix = (ns != null &&
                    ns.isNotEmpty &&
                    ns.toLowerCase() != 'translation' &&
                    ns.toLowerCase() != 'common' &&
                    ns.toLowerCase() != 'index')
                ? ns
                : '';
            _flattenJsonStrings(decoded, bucketFor(loc), prefix: prefix);
          }
        } catch (_) {}
        continue;
      }

      // 3. `*.lproj/Localizable.strings` (at root or under a subdirectory like `Resources/`)
      final lprojMatch = RegExp(
        r'(?:^|/)([^/]+)\.lproj/localizable\.strings$',
        caseSensitive: false,
      ).firstMatch(path);
      if (lprojMatch != null) {
        final loc = lprojMatch.group(1)!;
        final parsed = parseLocalizableStrings(raw);
        if (parsed.isNotEmpty) {
          bucketFor(loc).addAll(parsed);
        }
      }
    }

    if (tables.isEmpty) {
      return const ScriptingL10nBundle();
    }

    // Build normalized lookup index -> original locale key.
    final normToOriginal = <String, String>{};
    for (final key in tables.keys) {
      final norm = _normalizeLocaleKey(key);
      normToOriginal.putIfAbsent(norm, () => key);
    }

    String? pickLocaleKey() {
      final candidates =
          _buildLocaleCandidateOrder(locale: locale, localeTag: localeTag);
      for (final cand in candidates) {
        final hit = normToOriginal[cand];
        if (hit != null) return hit;
      }
      final parsed = _parseLocaleParts(locale: locale, localeTag: localeTag);
      if (parsed != null) {
        final prefix = '${parsed.lang}-';
        for (final entry in normToOriginal.entries) {
          if (entry.key.startsWith(prefix)) return entry.value;
        }
      }
      for (final fallbackKey in const ['en', 'en-us', 'base', 'default']) {
        final hit = normToOriginal[fallbackKey];
        if (hit != null) return hit;
      }
      return tables.keys.first;
    }

    final resolvedKey = pickLocaleKey();
    final mergedStrings = <String, String>{};
    // Seed fallback base (`default` -> `base` -> `en` -> `en-us`) so missing keys degrade cleanly.
    for (final seedKey in const ['default', 'base', 'en', 'en-us']) {
      final orig = normToOriginal[seedKey];
      if (orig != null && orig != resolvedKey) {
        mergedStrings.addAll(tables[orig]!);
      }
    }
    if (resolvedKey != null) {
      mergedStrings.addAll(tables[resolvedKey]!);
    }

    final frozenLocales = <String, Map<String, String>>{
      for (final e in tables.entries) e.key: Map<String, String>.unmodifiable(e.value),
    };
    return ScriptingL10nBundle(
      locales: Map<String, Map<String, String>>.unmodifiable(frozenLocales),
      resolvedLocale: resolvedKey,
      strings: Map<String, String>.unmodifiable(mergedStrings),
    );
  }

  static const Set<String> _kPreservedSwiftUiColorNames = <String>{
    'systemblue',
    'systemgreen',
    'systemindigo',
    'systemorange',
    'systempink',
    'systempurple',
    'systemred',
    'systemteal',
    'systemyellow',
    'systemcyan',
    'systemmint',
    'systembrown',
    'systemgray',
    'systemgray2',
    'systemgray3',
    'systemgray4',
    'systemgray5',
    'systemgray6',
    'blue',
    'purple',
    'pink',
    'yellow',
    'cyan',
    'mint',
    'brown',
    'gray',
    'grey',
    'violet',
    'coral',
    'magenta',
    'crimson',
    'terracotta',
    'accentcolor',
    'primary',
    'secondary',
    'label',
    'secondarylabel',
    'white',
    'black',
  };

  /// Maps any color string (hex, CSS rgb/rgba, SwiftUI name, or GrassBag accent)
  /// into one of the 5 legacy GrassBag accent buckets for backward compatibility.
  static String legacyAccentBucket(String? raw) {
    final s = (raw ?? '').trim().toLowerCase();
    if (s.isEmpty) return 'indigo';
    if (s.contains('purple') || s.contains('indigo') || s.contains('violet')) return 'indigo';
    if (s.contains('green') || s.contains('mint') || s.contains('emerald')) return 'emerald';
    if (s.contains('orange') || s.contains('yellow') || s.contains('amber') || s.contains('brown')) {
      return 'amber';
    }
    if (s.contains('red') ||
        s.contains('pink') ||
        s.contains('rose') ||
        s.contains('coral') ||
        s.contains('crimson') ||
        s.contains('magenta')) {
      return 'rose';
    }
    if (s.contains('teal') || s.contains('cyan') || s.contains('blue')) return 'teal';
    final parsed = MiniAppThemeColorUtils.parseColor(raw);
    if (parsed != null) {
      final r = (parsed.r * 255).round();
      final g = (parsed.g * 255).round();
      final b = (parsed.b * 255).round();
      if (g >= r && g >= b && g - r >= 24) return 'emerald';
      if (r >= g && r >= b) {
        return (g >= 120 && r - b >= 40) ? 'amber' : 'rose';
      }
      if (b >= r && b >= g) {
        return (g >= 110 && g > r) ? 'teal' : 'indigo';
      }
    }
    return 'indigo';
  }

  static String _normalizeAccent(String? raw) {
    final trimmed = (raw ?? '').trim();
    if (trimmed.isEmpty) return 'indigo';
    final lower = trimmed.toLowerCase();

    // 1. Preserve exact CSS hex colors (#RGB, #RGBA, #RRGGBB, #RRGGBBAA) & 0xAARRGGBB.
    if (RegExp(r'^#(?:[0-9a-fA-F]{3}|[0-9a-fA-F]{4}|[0-9a-fA-F]{6}|[0-9a-fA-F]{8})$')
            .hasMatch(trimmed) ||
        RegExp(r'^0[xX][0-9a-fA-F]{8}$').hasMatch(trimmed)) {
      return trimmed;
    }

    // 2. Preserve exact CSS rgb(...) / rgba(...) colors.
    if (RegExp(
      r'^rgba?\(\s*\d+(?:\.\d+)?\s*,\s*\d+(?:\.\d+)?\s*,\s*\d+(?:\.\d+)?(?:\s*,\s*\d+(?:\.\d+)?)?\s*\)$',
      caseSensitive: false,
    ).hasMatch(trimmed)) {
      return trimmed;
    }

    // 3. Keep legacy 5-bucket canonical names & existing simple aliases backward-compatible.
    switch (lower) {
      case 'indigo' || 'emerald' || 'amber' || 'rose' || 'teal':
        return lower;
      case 'green':
        return 'emerald';
      case 'orange':
        return 'amber';
      case 'red':
        return 'rose';
    }

    // 4. Preserve exact SwiftUI / iOS semantic color names (e.g. systemBlue, systemPink, mint, coral).
    if (_kPreservedSwiftUiColorNames.contains(lower)) {
      return trimmed;
    }

    return legacyAccentBucket(trimmed);
  }

  static String _slugifyId(String raw) {
    final ascii = raw
        .toLowerCase()
        .replaceAll(RegExp(r'[^a-z0-9]+'), '-')
        .replaceAll(RegExp(r'^-+|-+$'), '');
    if (ascii.isNotEmpty && ascii.length >= 2) {
      return 'sc-$ascii';
    }
    final ts = DateTime.now().millisecondsSinceEpoch % 100000;
    return 'sc-app-$ts';
  }

  static const _extensionStems = {
    'intent',
    'app_intents',
    'live_activity',
    'control_widget',
    'keyboard',
    'share_extension',
    'home_screen_default_ui',
    'notification',
    'alarm_live_activity',
    'browser',
    'translation_ui_provider',
    'spotlight',
    'assistant_tool',
    'control_widget_toggle',
    'control_widget_button',
  };

  static bool isExtensionOnly(String entry) {
    final name = entry.toLowerCase().split('/').last;
    return name.endsWith('.user.js') || _extensionStems.contains(name.split('.').first);
  }

  static String? _pickEntryFile(Map<String, String> files,
      {required Map<String, dynamic> manifest}) {
    final declared = manifest['entry'] ?? manifest['entryFile'];
    if (declared != null) {
      if (declared is! String) return null;
      final name = declared.trim().replaceFirst(RegExp(r'^\./'), '');
      if (name.isNotEmpty) {
        return isSafeScriptingPath(name) &&
                isScriptModule(name) &&
                files[name]?.trim().isNotEmpty == true
            ? name
            : null;
      }
    }
    final candidates =
        files.keys.where((k) => isScriptModule(k) && files[k]!.trim().isNotEmpty).toList()..sort();
    for (final stem in ['index', 'main', 'app', 'widget', ..._extensionStems]) {
      for (final ext in ['tsx', 'ts', 'jsx', 'js', 'mjs', 'cjs']) {
        for (final k in candidates) {
          if (k.toLowerCase() == '$stem.$ext') return k;
        }
      }
    }
    // A single-file project can have a custom name. Never guess a helper if
    // the author supplied an empty placeholder or multiple potential entries.
    if (candidates.length == 1 && isExtensionOnly(candidates.single)) return candidates.single;
    if (files.keys.any((k) => k.toLowerCase() == 'index.tsx')) return null;
    return candidates.length == 1 ? candidates.single : null;
  }

  static String? _pickWidgetFile(Map<String, String> files) {
    for (final k in files.keys) {
      final lower = k.toLowerCase();
      if (lower == 'widget.tsx' || lower == 'widget.ts' || lower == 'widget.jsx') {
        return k;
      }
    }
    return null;
  }

  static ({List<String> fatalErrors, List<String> warnings}) _validateCodeFilesSplit(
    Map<String, String> files,
    String entryFile,
  ) {
    final fatal = <String>[];
    final warnings = <String>[];
    if (files.length > 1024 ||
        !files.keys.every(isSafeScriptingPath) ||
        files.keys.map((p) => p.toLowerCase()).toSet().length != files.length ||
        !isScriptModule(entryFile)) {
      return (fatalErrors: ['文件过多、路径重复或入口非法，请检查包内文件'], warnings: warnings);
    }
    final entrySrc = files[entryFile];
    if (entrySrc == null || entrySrc.trim().isEmpty) {
      fatal.add('入口文件 $entryFile 为空');
      return (fatalErrors: fatal, warnings: warnings);
    }
    for (final entry in files.entries) {
      final lower = entry.key.toLowerCase();
      // Ambient TypeScript declaration files (`*.d.ts`) contain type-only syntax and no runtime code.
      if (lower.endsWith('.d.ts')) continue;
      final ext = _extensionOf(lower);
      if (!_codeExtensions.contains(ext)) continue;
      try {
        if (utf8.encode(entry.value).length > 2 * 1024 * 1024) {
          fatal.add('${entry.key} 超过单文件 2 MiB 上限');
          continue;
        }
        final ast = ScriptingParser.parse(entry.value);
        for (final issue in scriptingDependencyIssues(ast, entry.key, files)) {
          warnings.add('${entry.key}:${issue.line}:${issue.column} ${issue.message}');
        }
      } on ScriptingSyntaxError catch (e) {
        if (entry.key == entryFile) {
          fatal.add('${entry.key}:${e.line}:${e.column} ${e.message}');
        } else {
          warnings.add('${entry.key}:${e.line}:${e.column} ${e.message}；依赖此模块的功能可能不可用');
        }
      } catch (e) {
        if (entry.key == entryFile) {
          fatal.add('${entry.key}: $e');
        } else {
          warnings.add('辅助文件 ${entry.key} 校验提示: $e');
        }
      }
    }
    return (fatalErrors: fatal, warnings: warnings);
  }

  static String _stripMarkdownCodeFences(String raw) {
    final fenceRe = RegExp(
      r'```(?:tsx|typescript|ts|jsx|javascript|js|scripting|grassbag-miniapp|json)?\s*\n([\s\S]*?)```',
      multiLine: true,
    );
    final match = fenceRe.firstMatch(raw);
    if (match != null) {
      return match.group(1)?.trim() ?? raw;
    }
    return raw;
  }

  static Map<String, dynamic> _extractHeaderMetaComments(String code) {
    final meta = <String, dynamic>{};
    final lines = code.split('\n').take(25);
    for (final line in lines) {
      final m = RegExp(r'@(\w+)\s+(.+)$').firstMatch(line.trim());
      if (m == null) continue;
      final key = m.group(1)!.toLowerCase();
      final val = m.group(2)!.replaceFirst(RegExp(r'\s*\*/$'), '').trim();
      if (val.isEmpty) continue;
      switch (key) {
        case 'name' || 'title':
          meta['name'] = val;
        case 'description' || 'desc' || 'subtitle':
          meta['description'] = val;
        case 'icon':
          meta['icon'] = val;
        case 'color' || 'accent':
          meta['color'] = val;
        case 'author':
          meta['author'] = val;
        case 'version':
          meta['version'] = val;
        case 'id':
          meta['id'] = val;
      }
    }
    return meta;
  }

  static String? _inferComponentName(String code) {
    final fnMatch = RegExp(r'function\s+([A-Z][A-Za-z0-9_]*)\s*\(').firstMatch(code);
    if (fnMatch != null) return fnMatch.group(1);
    final constMatch = RegExp(r'const\s+([A-Z][A-Za-z0-9_]*)\s*=').firstMatch(code);
    if (constMatch != null) return constMatch.group(1);
    return null;
  }

  static String _extensionOf(String path) {
    final dot = path.lastIndexOf('.');
    return dot >= 0 ? path.substring(dot) : '';
  }

  static String _cleanBaseName(String raw) {
    final last = raw.replaceAll('\\', '/').split('/').last;
    final stripped = last.replaceFirst(
      RegExp(r'\.(scripting|zip|tsx|ts|jsx|js|json)$', caseSensitive: false),
      '',
    );
    return stripped.trim().isNotEmpty ? stripped.trim() : 'Scripting 小程序';
  }

  /// Minimal pure-Dart PKZIP (STORE method 0) archive writer with standard IEEE 802.3 CRC-32.
  static Uint8List buildStoredZip(Map<String, Uint8List> files) => _buildStoredZip(files);

  static Uint8List _buildStoredZip(Map<String, Uint8List> files) {
    final out = BytesBuilder(copy: false);
    final centralDir = BytesBuilder(copy: false);
    var entryCount = 0;

    for (final entry in files.entries) {
      final nameBytes = Uint8List.fromList(utf8.encode(entry.key));
      final data = entry.value;
      final crc = _crc32(data);
      final localOffset = out.length;

      // Local File Header (30 bytes + name)
      final lfh = ByteData(30)
        ..setUint32(0, 0x04034b50, Endian.little) // signature
        ..setUint16(4, 20, Endian.little) // version needed
        ..setUint16(6, 0x0800, Endian.little) // UTF-8 flag
        ..setUint16(8, 0, Endian.little) // compression = STORE
        ..setUint16(10, 0, Endian.little) // mod time
        ..setUint16(12, 0, Endian.little) // mod date
        ..setUint32(14, crc, Endian.little)
        ..setUint32(18, data.length, Endian.little)
        ..setUint32(22, data.length, Endian.little)
        ..setUint16(26, nameBytes.length, Endian.little)
        ..setUint16(28, 0, Endian.little);
      out
        ..add(lfh.buffer.asUint8List())
        ..add(nameBytes)
        ..add(data);

      // Central Directory Header (46 bytes + name)
      final cdh = ByteData(46)
        ..setUint32(0, 0x02014b50, Endian.little)
        ..setUint16(4, 20, Endian.little)
        ..setUint16(6, 20, Endian.little)
        ..setUint16(8, 0x0800, Endian.little)
        ..setUint16(10, 0, Endian.little)
        ..setUint16(12, 0, Endian.little)
        ..setUint16(14, 0, Endian.little)
        ..setUint32(16, crc, Endian.little)
        ..setUint32(20, data.length, Endian.little)
        ..setUint32(24, data.length, Endian.little)
        ..setUint16(28, nameBytes.length, Endian.little)
        ..setUint16(30, 0, Endian.little)
        ..setUint16(32, 0, Endian.little)
        ..setUint16(34, 0, Endian.little)
        ..setUint16(36, 0, Endian.little)
        ..setUint32(38, 0, Endian.little)
        ..setUint32(42, localOffset, Endian.little);
      centralDir
        ..add(cdh.buffer.asUint8List())
        ..add(nameBytes);
      entryCount++;
    }

    final cdOffset = out.length;
    final cdBytes = centralDir.takeBytes();
    out.add(cdBytes);

    // End of Central Directory Record (22 bytes)
    final eocd = ByteData(22)
      ..setUint32(0, 0x06054b50, Endian.little)
      ..setUint16(4, 0, Endian.little)
      ..setUint16(6, 0, Endian.little)
      ..setUint16(8, entryCount, Endian.little)
      ..setUint16(10, entryCount, Endian.little)
      ..setUint32(12, cdBytes.length, Endian.little)
      ..setUint32(16, cdOffset, Endian.little)
      ..setUint16(20, 0, Endian.little);
    out.add(eocd.buffer.asUint8List());
    return out.takeBytes();
  }

  static final Uint32List _crcTable = () {
    final table = Uint32List(256);
    for (var n = 0; n < 256; n++) {
      var c = n;
      for (var k = 0; k < 8; k++) {
        c = (c & 1) != 0 ? (0xedb88320 ^ (c >>> 1)) : (c >>> 1);
      }
      table[n] = c & 0xFFFFFFFF;
    }
    return table;
  }();

  static int _crc32(Uint8List bytes) {
    var crc = 0xFFFFFFFF;
    for (final b in bytes) {
      crc = _crcTable[(crc ^ b) & 0xFF] ^ (crc >>> 8);
    }
    return (crc ^ 0xFFFFFFFF) & 0xFFFFFFFF;
  }
}
