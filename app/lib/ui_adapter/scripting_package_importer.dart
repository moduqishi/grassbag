import 'dart:convert';
import 'dart:typed_data';

import '../ui/common/archive_preview_utils.dart';
import 'mini_app_io.dart';
import 'mini_app_permissions.dart';
import 'scripting_parser.dart';
import 'ui_protocol.dart';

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
    '.sql',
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
  static const int _maxBinaryAssetBytes = 2 * 1024 * 1024;

  static String _stripBom(String raw) =>
      raw.startsWith('\uFEFF') ? raw.substring(1) : raw;

  static bool _looksLikeHtmlPage(String raw) {
    final s = _stripBom(raw).trimLeft().toLowerCase();
    return s.startsWith('<!doctype html') ||
        s.startsWith('<html') ||
        s.startsWith('<!--') && s.contains('<html');
  }

  static List<String> _extractEmbeddedScriptLinksFromHtml(String html) {
    final out = <String>[];
    final seen = <String>{};
    void addCandidate(String raw) {
      final clean = raw.replaceAll('&amp;', '&').trim();
      if (clean.isEmpty) return;
      for (final u in extractDownloadUrlsFromScriptingLink(clean)) {
        if (seen.add(u)) out.add(u);
      }
    }

    for (final m in RegExp(
      r'''(?:scripting://import_scripts[^\s"'<>]+|https?://(?:www\.)?scripting\.fun/import_scripts[^\s"'<>]+)''',
      caseSensitive: false,
    ).allMatches(html)) {
      addCandidate(m.group(0)!);
    }
    for (final m in RegExp(
      r'''https?://[^\s"'<>]+\.(?:scripting|zip)(?:\?[^\s"'<>]*)?''',
      caseSensitive: false,
    ).allMatches(html)) {
      final u = m.group(0)!.replaceAll('&amp;', '&').trim();
      if (seen.add(u)) out.add(u);
    }
    return out;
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

  /// Unpacks a real `.scripting` or `.zip` archive (single OR multi-script bundle) into
  /// one or more runnable [GbMiniAppPackage] instances.
  static ScriptingImportResult importFromArchiveBytes(
    Uint8List bytes, {
    String? fileName,
    String? subdirFilter,
  }) {
    if (bytes.isEmpty) {
      return const ScriptingImportResult(
        ok: false,
        errors: ['导入文件为空'],
        sourceFormat: 'scripting_archive',
      );
    }

    final listing = parseArchiveBytes(bytes, filename: fileName);
    if (!listing.isSupported || listing.entries.isEmpty) {
      // Maybe the user picked a plain text `.tsx` / `.json` file with a `.scripting` extension?
      final maybeText = _stripBom(utf8.decode(bytes, allowMalformed: true)).trim();
      if (maybeText.isNotEmpty && !maybeText.contains('\x00') && !_looksLikeHtmlPage(maybeText)) {
        return importFromText(maybeText, suggestedName: fileName);
      }
      return ScriptingImportResult(
        ok: false,
        errors: [listing.unsupportedReason ?? '无法解析压缩包结构，请确认是有效的 .scripting 或 .zip 包'],
        sourceFormat: 'scripting_archive',
      );
    }

    // Filter out macOS metadata entries (__MACOSX, .DS_Store) & hidden VCS dirs (.git)
    final realFiles = listing.entries
        .where((e) =>
            !e.isDir &&
            !e.path.startsWith('__MACOSX/') &&
            !e.path.contains('/__MACOSX/') &&
            !e.path.startsWith('.git/') &&
            !e.path.contains('/.git/') &&
            !e.name.startsWith('._') &&
            e.name != '.DS_Store')
        .toList(growable: false);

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
      final slash = e.path.indexOf('/');
      if (slash <= 0) {
        allNested = false;
        break;
      }
      topFolders.add(e.path.substring(0, slash));
    }
    if (allNested && topFolders.length == 1) {
      stripPrefix = '${topFolders.first}/';
    }

    // Check whether this archive contains MULTIPLE independent scripts (each with its own `script.json`),
    // e.g. iOS Scripting multi-script export or a GitHub collection repository ZIP!
    var normalizedEntries = <({String relPath, String origPath})>[
      for (final e in realFiles)
        (
          relPath: stripPrefix.isNotEmpty && e.path.startsWith(stripPrefix)
              ? e.path.substring(stripPrefix.length)
              : e.path,
          origPath: e.path,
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
      if (filtered.isNotEmpty) {
        normalizedEntries = filtered;
      }
    }

    final manifestDirs = <String>{};
    for (final item in normalizedEntries) {
      final parts = item.relPath.split('/');
      if (parts.length >= 2 && parts.last.toLowerCase() == 'script.json') {
        manifestDirs.add(parts.sublist(0, parts.length - 1).join('/'));
      }
    }
    final hasRootManifest = normalizedEntries.any((e) => e.relPath.toLowerCase() == 'script.json');
    final hasRootEntry = normalizedEntries.any(
      (e) => !e.relPath.contains('/') && _codeExtensions.contains(_extensionOf(e.relPath.toLowerCase())),
    );

    if (!hasRootManifest && !hasRootEntry && manifestDirs.length >= 2) {
      final importedPkgs = <GbMiniAppPackage>[];
      final allErrors = <String>[];
      final allWarnings = <String>[];
      final sortedDirs = manifestDirs.toList()..sort();
      for (final dir in sortedDirs) {
        final dirPrefix = '$dir/';
        final subset = normalizedEntries
            .where((e) => e.relPath.startsWith(dirPrefix))
            .map((e) => (relPath: e.relPath.substring(dirPrefix.length), origPath: e.origPath))
            .where((e) => e.relPath.isNotEmpty)
            .toList(growable: false);
        final subRes = _buildSingleScriptFromEntries(
          bytes: bytes,
          entries: subset,
          fileName: fileName,
          fallbackName: _cleanBaseName(dir.split('/').last),
        );
        allWarnings.addAll(subRes.warnings);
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
        bytes: bytes,
        entries: subset,
        fileName: fileName,
        fallbackName: _cleanBaseName(dir.split('/').last),
      );
    }

    return _buildSingleScriptFromEntries(
      bytes: bytes,
      entries: normalizedEntries,
      fileName: fileName,
      fallbackName: _cleanBaseName(
        stripPrefix.isNotEmpty
            ? stripPrefix.replaceAll('/', '')
            : (fileName ?? 'Imported Script'),
      ),
    );
  }

  static ScriptingImportResult _buildSingleScriptFromEntries({
    required Uint8List bytes,
    required List<({String relPath, String origPath})> entries,
    required String? fileName,
    required String fallbackName,
  }) {
    final extractedFiles = <String, String>{};
    final warnings = <String>[];

    for (final entry in entries) {
      final relPath = entry.relPath;
      final lower = relPath.toLowerCase();
      final ext = _extensionOf(lower);
      final isText = _textExtensions.contains(ext);
      final binaryMime = _binaryAssetMimes[ext];
      if (!isText && binaryMime == null) {
        continue;
      }
      final raw = extractArchiveEntryBytes(bytes, entry.origPath, filename: fileName);
      if (raw == null) {
        warnings.add('跳过无法解压的文件: $relPath');
        continue;
      }
      if (isText) {
        extractedFiles[relPath] = _stripBom(utf8.decode(raw, allowMalformed: true));
      } else if (binaryMime != null) {
        if (raw.length > _maxBinaryAssetBytes) {
          warnings.add('跳过超过 2 MB 的二进制资源: $relPath');
          continue;
        }
        extractedFiles[relPath] = 'data:$binaryMime;base64,${base64Encode(raw)}';
      }
    }

    if (extractedFiles.isEmpty) {
      final hasEncrypted = entries.any((e) {
        final l = e.relPath.toLowerCase();
        return l.endsWith('.enc') ||
            l.endsWith('.protected') ||
            l.contains('protected') ||
            l.endsWith('.sjs');
      });
      return ScriptingImportResult(
        ok: false,
        errors: [
          hasEncrypted
              ? '该 .scripting 包为 iOS Scripting 加密/受保护脚本，未包含可读的 .tsx/.ts/.js 源码，暂无法跨平台解包运行'
              : '压缩包中未包含 .tsx / .ts / .js / .json 脚本源码',
        ],
        sourceFormat: 'scripting_archive',
      );
    }

    // Check if it's a GrassBag JSON package zipped up
    if (extractedFiles.length == 1 && extractedFiles.keys.first.toLowerCase().endsWith('.json')) {
      final singleJson = extractedFiles.values.first;
      final jsonCheck = GbMiniAppValidationResult.parseAndValidateJson(singleJson);
      if (jsonCheck.ok && jsonCheck.package != null) {
        return ScriptingImportResult(
          ok: true,
          package: jsonCheck.package,
          packages: [jsonCheck.package!],
          sourceFormat: 'grassbag_json',
        );
      }
    }

    // Parse script.json metadata if present (official iOS Scripting manifest!)
    Map<String, dynamic> scriptMeta = const <String, dynamic>{};
    final scriptJsonKey = extractedFiles.keys
        .where((k) => k.toLowerCase() == 'script.json')
        .firstOrNull;
    if (scriptJsonKey != null) {
      try {
        final decoded = jsonDecode(extractedFiles[scriptJsonKey]!);
        if (decoded is Map) {
          scriptMeta = Map<String, dynamic>.from(decoded);
        }
      } catch (e) {
        warnings.add('script.json 解析失败，将使用默认元信息: $e');
      }
    }

    // Locate entry file & optional widget.tsx
    final entryFile = _pickEntryFile(extractedFiles);
    if (entryFile == null) {
      return const ScriptingImportResult(
        ok: false,
        errors: ['压缩包中未找到入口脚本（如 index.tsx / index.ts / index.js）'],
        sourceFormat: 'scripting_archive',
      );
    }
    final widgetFile = _pickWidgetFile(extractedFiles);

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
  }) {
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
          final syntaxErrors = _validateCodeFiles(pkg.files, pkg.entryFile);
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
          final entry = _pickEntryFile(files);
          if (entry != null) {
            final errs = _validateCodeFiles(files, entry);
            if (errs.isNotEmpty) {
              return ScriptingImportResult(
                ok: false,
                errors: errs,
                sourceFormat: 'scripting_tsx',
              );
            }
            return ScriptingImportResult(
              ok: true,
              package: _buildScriptingPackage(
                files: files,
                entryFile: entry,
                widgetFile: _pickWidgetFile(files),
                scriptMeta: meta,
                fallbackName: suggestedName ?? 'Scripting 小程序',
              ),
              sourceFormat: 'scripting_tsx',
            );
          }
        }
      } catch (_) {}
    }

    // 2. Parse as Scripting TSX / TS / JSX / JS source code
    try {
      ScriptingParser.parse(cleaned);
    } on ScriptingSyntaxError catch (e) {
      return ScriptingImportResult(
        ok: false,
        errors: ['脚本语法解析失败：${e.toString()}'],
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
    );

    return ScriptingImportResult(
      ok: true,
      package: pkg,
      sourceFormat: 'scripting_tsx',
    );
  }

  /// Imports one or more scripts / `.scripting` packages from a `scripting://`,
  /// `https://scripting.fun/import_scripts?urls=[...]`, GitHub raw/blob URL, or direct `.scripting`/`.zip`/`.tsx` URL!
  static Future<ScriptingImportResult> importFromUrl(String rawUrl) async {
    final trimmed = rawUrl.trim();
    final downloadUrls = extractDownloadUrlsFromScriptingLink(trimmed);
    if (downloadUrls.isEmpty) {
      return const ScriptingImportResult(
        ok: false,
        errors: ['未检测到有效的 http(s) 或 scripting:// 导入链接'],
        sourceFormat: 'scripting_url',
      );
    }

    final collected = <GbMiniAppPackage>[];
    final errors = <String>[];
    final warnings = <String>[];

    final queue = List<String>.of(downloadUrls);
    final visited = <String>{};

    while (queue.isNotEmpty) {
      final rawTarget = queue.removeAt(0);
      final resolved = _resolveRemoteTarget(rawTarget);
      final targetUrl = resolved.downloadUrl;
      if (!visited.add('$targetUrl#${resolved.subdirFilter ?? ""}')) continue;

      try {
        var resp = await miniAppHttpFetch(targetUrl);
        if (!resp.ok && resolved.fallbackZipUrl != null) {
          resp = await miniAppHttpFetch(resolved.fallbackZipUrl!);
        }
        if (!resp.ok) {
          errors.add('下载脚本失败（HTTP ${resp.status}）：$targetUrl');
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

        if (!isZip && _looksLikeHtmlPage(resp.bodyText)) {
          final embedded = _extractEmbeddedScriptLinksFromHtml(resp.bodyText);
          if (embedded.isNotEmpty) {
            for (final link in embedded) {
              if (!visited.contains('$link#')) queue.add(link);
            }
            continue;
          }
          errors.add('链接返回的是网页 HTML 而非脚本包或源码：$targetUrl');
          continue;
        }

        final subRes = isZip
            ? importFromArchiveBytes(
                bytes,
                fileName: nameHint,
                subdirFilter: resolved.subdirFilter,
              )
            : importFromText(resp.bodyText, suggestedName: nameHint);
        warnings.addAll(subRes.warnings);
        if (subRes.ok) {
          collected.addAll(subRes.allPackages);
        } else {
          errors.addAll(subRes.errors);
        }
      } catch (e) {
        errors.add('网络导入失败（$targetUrl）：$e');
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

    if (uri.scheme == 'scripting' ||
        (uri.host.toLowerCase().contains('scripting.fun') &&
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
    base['name'] = pkg.name;
    base['description'] = pkg.subtitle;
    base['version'] = pkg.version;
    base['icon'] = pkg.icon;
    base['color'] = pkg.accent;
    base['author'] = <String, dynamic>{'name': pkg.author};
    if (pkg.permissions.isNotEmpty) {
      base['permissions'] = pkg.permissions;
    }
    return base;
  }

  /// Exports a Scripting Mini-App as a valid pure-Dart uncompressed `.scripting` ZIP archive
  /// containing `<id>/script.json` + all source files AND raw binary assets — directly importable
  /// back into GrassBag or official iOS Scripting!
  static Uint8List exportAsScriptingZipBytes(GbMiniAppPackage pkg) {
    final folder = pkg.id.replaceAll(RegExp(r'[^a-zA-Z0-9._-]'), '_');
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

  static GbMiniAppPackage _buildScriptingPackage({
    required Map<String, String> files,
    required String entryFile,
    String? widgetFile,
    required Map<String, dynamic> scriptMeta,
    required String fallbackName,
  }) {
    final name = _resolveLocalizedField(
          scriptMeta['localizedNames'],
          scriptMeta['name']?.toString(),
        ) ??
        fallbackName;
    final subtitle = _resolveLocalizedField(
          scriptMeta['localizedDescriptions'],
          scriptMeta['description']?.toString(),
        ) ??
        'Scripting TSX 原生小程序';
    final rawIcon = scriptMeta['icon']?.toString().trim() ?? 'sparkles';
    final rawAccent = _normalizeAccent(scriptMeta['color']?.toString());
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

    // Ensure script.json is included in files map for Studio IDE multi-file editing
    final enrichedFiles = Map<String, String>.from(files);
    final draftPkg = GbMiniAppPackage(
      id: slug,
      name: name,
      subtitle: subtitle,
      icon: rawIcon.isNotEmpty ? rawIcon : 'sparkles',
      accent: rawAccent,
      version: version,
      author: author,
      initialPage: 'home',
      pages: const <String, GbMiniAppPageSpec>{},
      runtimeKind: GbMiniAppRuntimeKind.scripting,
      entryFile: entryFile,
      widgetFile: widgetFile,
      files: enrichedFiles,
      permissions: declaredPerms,
      scriptingMeta: scriptMeta,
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

  static String? _resolveLocalizedField(Object? localized, String? fallback) {
    if (localized is Map) {
      for (final k in const ['zh', 'zh-Hans', 'zh-CN', 'zh_CN', 'en']) {
        final v = localized[k]?.toString().trim();
        if (v != null && v.isNotEmpty) return v;
      }
      for (final v in localized.values) {
        final s = v?.toString().trim();
        if (s != null && s.isNotEmpty) return s;
      }
    }
    final f = fallback?.trim();
    return (f != null && f.isNotEmpty) ? f : null;
  }

  static String _normalizeAccent(String? raw) {
    final s = (raw ?? '').trim().toLowerCase();
    if (s.isEmpty) return 'indigo';
    if (s.contains('purple') || s.contains('indigo') || s.contains('violet')) return 'indigo';
    if (s.contains('green') || s.contains('mint') || s.contains('emerald')) return 'emerald';
    if (s.contains('orange') || s.contains('yellow') || s.contains('amber')) return 'amber';
    if (s.contains('red') || s.contains('pink') || s.contains('rose')) return 'rose';
    if (s.contains('teal') || s.contains('cyan') || s.contains('blue')) return 'teal';
    return 'indigo';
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

  static String? _pickEntryFile(Map<String, String> files) {
    const preferred = <String>[
      'index.tsx',
      'index.ts',
      'index.jsx',
      'index.js',
      'main.tsx',
      'main.ts',
      'app.tsx',
      'App.tsx',
      'widget.tsx',
    ];
    for (final p in preferred) {
      for (final k in files.keys) {
        if (k.toLowerCase() == p.toLowerCase()) return k;
      }
    }
    for (final k in files.keys) {
      if (_codeExtensions.contains(_extensionOf(k.toLowerCase()))) return k;
    }
    return null;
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

  static List<String> _validateCodeFiles(Map<String, String> files, String entryFile) {
    return _validateCodeFilesSplit(files, entryFile).fatalErrors;
  }

  static ({List<String> fatalErrors, List<String> warnings}) _validateCodeFilesSplit(
    Map<String, String> files,
    String entryFile,
  ) {
    final fatal = <String>[];
    final warnings = <String>[];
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
        ScriptingParser.parse(entry.value);
      } on ScriptingSyntaxError catch (e) {
        if (entry.key == entryFile) {
          fatal.add('${entry.key}: $e');
        } else {
          warnings.add('辅助文件 ${entry.key} 存在高级 TS 语法提示（不影响主入口运行）: $e');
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
