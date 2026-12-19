import 'dart:convert';

import 'scripting_parser.dart';

/// Classification of a resolved virtual module inside a Scripting Mini-App package.
enum ScriptingModuleKind {
  /// Executable TypeScript / JavaScript / TSX / JSX module.
  code,

  /// JSON data module (imported as a parsed JS object/value).
  json,

  /// Raw UTF-8 text asset (`.txt`, `.md`, `.csv`, `.css`, `.html`, `.xml`, etc.).
  text,

  /// SVG vector asset (`.svg`, usable as raw SVG markup or image path).
  svg,

  /// Raster image asset (`.png`, `.jpg`, `.jpeg`, `.webp`, `.gif`, `.ico`, `.bmp`).
  image,

  /// Other binary asset (audio, font, PDF, `.bin`, etc.).
  binary,
}

/// Detailed resolution metadata returned by [resolveScriptingModuleDetail].
class ScriptingResolvedModule {
  const ScriptingResolvedModule({
    required this.path,
    required this.kind,
    this.mimeType,
    this.resolvedVia = 'relative',
  });

  /// Normalized package-relative path present in the package's `files` map.
  final String path;

  /// Semantic asset/module kind so the runtime can import it as code, JSON,
  /// raw text, SVG, or a materialized sandbox file path.
  final ScriptingModuleKind kind;

  /// Best-effort MIME type for non-code resources (or `null` for code modules).
  final String? mimeType;

  /// Resolution strategy that matched:
  /// `relative` | `tsconfig_paths` | `tsconfig_baseUrl` | `at_alias` | `direct` | `node_modules`.
  final String resolvedVia;

  bool get isCode => kind == ScriptingModuleKind.code;
  bool get isAsset => kind != ScriptingModuleKind.code;

  @override
  String toString() =>
      'ScriptingResolvedModule(path: $path, kind: ${kind.name}, mimeType: $mimeType, resolvedVia: $resolvedVia)';
}

const Map<String, String> _kResourceMimeTypes = <String, String>{
  '.json': 'application/json',
  '.txt': 'text/plain',
  '.md': 'text/markdown',
  '.csv': 'text/csv',
  '.tsv': 'text/tab-separated-values',
  '.css': 'text/css',
  '.html': 'text/html',
  '.xml': 'application/xml',
  '.yaml': 'application/yaml',
  '.yml': 'application/yaml',
  '.sql': 'application/sql',
  '.strings': 'text/plain',
  '.svg': 'image/svg+xml',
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

const Set<String> _kImageExtensions = <String>{
  '.png',
  '.jpg',
  '.jpeg',
  '.webp',
  '.gif',
  '.ico',
  '.bmp',
};

const Set<String> _kTextResourceExtensions = <String>{
  '.txt',
  '.md',
  '.csv',
  '.tsv',
  '.css',
  '.html',
  '.xml',
  '.yaml',
  '.yml',
  '.sql',
  '.strings',
  '.ini',
  '.conf',
  '.log',
};

String _moduleExtensionOf(String path) {
  final lower = path.toLowerCase();
  final slash = lower.lastIndexOf('/');
  final dot = lower.lastIndexOf('.');
  if (dot <= slash || dot < 0) return '';
  return lower.substring(dot);
}

/// Classifies a package-relative [path] into its [ScriptingModuleKind].
ScriptingModuleKind classifyScriptingModuleKind(String path) {
  if (isScriptModule(path)) return ScriptingModuleKind.code;
  final ext = _moduleExtensionOf(path);
  if (ext == '.json') return ScriptingModuleKind.json;
  if (ext == '.svg') return ScriptingModuleKind.svg;
  if (_kImageExtensions.contains(ext)) return ScriptingModuleKind.image;
  if (_kTextResourceExtensions.contains(ext)) return ScriptingModuleKind.text;
  return ScriptingModuleKind.binary;
}

/// Returns the MIME type for a resource [path], or `null` for executable code modules.
String? scriptingModuleMimeType(String path) {
  if (isScriptModule(path)) return null;
  final ext = _moduleExtensionOf(path);
  return _kResourceMimeTypes[ext] ?? 'application/octet-stream';
}

/// The interpreter, importer and studio must resolve exactly the same virtual
/// files. No filesystem, package manager or network lookup is allowed here.
bool isSafeScriptingPath(String path) =>
    path.isNotEmpty &&
    path.length <= 1024 &&
    !RegExp(r'[:\\\x00-\x1f\x7f\u202a-\u202e\u2066-\u2069]').hasMatch(path) &&
    path.split('/').every((p) => p.isNotEmpty && p != '.' && p != '..');

bool isScriptModule(String path) {
  final key = path.toLowerCase();
  return !key.endsWith('.d.ts') && RegExp(r'\.(?:[jt]sx?|[mc]js)$').hasMatch(key);
}

/// Strips JSONC `//` line comments, `/* ... */` block comments, and trailing
/// commas while leaving string literals (such as `"@/*": ["./src/*"]`) intact.
String _stripJsoncCommentsAndTrailingCommas(String raw) {
  final withoutComments = StringBuffer();
  var inString = false;
  var escaped = false;
  var i = 0;
  while (i < raw.length) {
    final ch = raw[i];
    if (inString) {
      withoutComments.write(ch);
      if (escaped) {
        escaped = false;
      } else if (ch == r'\') {
        escaped = true;
      } else if (ch == '"') {
        inString = false;
      }
      i++;
      continue;
    }
    if (ch == '"') {
      inString = true;
      withoutComments.write(ch);
      i++;
      continue;
    }
    if (ch == '/' && i + 1 < raw.length) {
      final next = raw[i + 1];
      if (next == '/') {
        i += 2;
        while (i < raw.length && raw[i] != '\n') {
          i++;
        }
        continue;
      }
      if (next == '*') {
        i += 2;
        while (i + 1 < raw.length && !(raw[i] == '*' && raw[i + 1] == '/')) {
          i++;
        }
        i = (i + 1 < raw.length) ? i + 2 : raw.length;
        continue;
      }
    }
    withoutComments.write(ch);
    i++;
  }

  final s = withoutComments.toString();
  final out = StringBuffer();
  inString = false;
  escaped = false;
  for (var idx = 0; idx < s.length; idx++) {
    final ch = s[idx];
    if (inString) {
      out.write(ch);
      if (escaped) {
        escaped = false;
      } else if (ch == r'\') {
        escaped = true;
      } else if (ch == '"') {
        inString = false;
      }
      continue;
    }
    if (ch == '"') {
      inString = true;
      out.write(ch);
      continue;
    }
    if (ch == ',') {
      var lookahead = idx + 1;
      while (lookahead < s.length &&
          (s[lookahead] == ' ' ||
              s[lookahead] == '\t' ||
              s[lookahead] == '\n' ||
              s[lookahead] == '\r')) {
        lookahead++;
      }
      if (lookahead < s.length && (s[lookahead] == '}' || s[lookahead] == ']')) {
        continue;
      }
    }
    out.write(ch);
  }
  return out.toString();
}

Map<String, dynamic>? _tryParseJsonObject(String? raw, {bool allowJsonc = false}) {
  if (raw == null || raw.trim().isEmpty) return null;
  try {
    final cleaned = allowJsonc ? _stripJsoncCommentsAndTrailingCommas(raw) : raw;
    final decoded = jsonDecode(cleaned);
    if (decoded is Map) return Map<String, dynamic>.from(decoded);
  } catch (_) {}
  return null;
}

String? _normalizeVirtualPath(String rawPath, {List<String> baseParts = const []}) {
  if (rawPath.startsWith('/') || rawPath.contains(r'\') || rawPath.contains(':')) {
    return null;
  }
  final parts = List<String>.of(baseParts);
  for (final part in rawPath.split('/')) {
    if (part.isEmpty || part == '.') continue;
    if (part == '..') {
      if (parts.isEmpty) return null;
      parts.removeLast();
    } else {
      parts.add(part);
    }
  }
  final joined = parts.join('/');
  if (joined.isNotEmpty && !isSafeScriptingPath(joined)) return null;
  return joined;
}

String? _probeFileCandidate(String normalizedPath, Map<String, String> files) {
  if (normalizedPath.isNotEmpty && !isSafeScriptingPath(normalizedPath)) return null;
  if (normalizedPath.isNotEmpty && files.containsKey(normalizedPath)) {
    return normalizedPath;
  }
  // TS sources often use the .js/.jsx/.mjs/.cjs name that tsc would emit.
  // Prefer an exact JS match if present, then try the TypeScript counterpart.
  if (normalizedPath.endsWith('.js') ||
      normalizedPath.endsWith('.jsx') ||
      normalizedPath.endsWith('.mjs') ||
      normalizedPath.endsWith('.cjs')) {
    final base = normalizedPath.substring(0, normalizedPath.lastIndexOf('.'));
    for (final extension in const ['ts', 'tsx']) {
      if (files.containsKey('$base.$extension')) return '$base.$extension';
    }
  }
  const extensions = ['tsx', 'ts', 'jsx', 'js', 'mjs', 'cjs', 'json'];
  for (final base in [
    if (normalizedPath.isNotEmpty) normalizedPath,
    normalizedPath.isEmpty ? 'index' : '$normalizedPath/index',
  ]) {
    for (final extension in extensions) {
      if (files.containsKey('$base.$extension')) return '$base.$extension';
    }
  }
  return null;
}

ScriptingResolvedModule _makeResolved(String path, String resolvedVia) =>
    ScriptingResolvedModule(
      path: path,
      kind: classifyScriptingModuleKind(path),
      mimeType: scriptingModuleMimeType(path),
      resolvedVia: resolvedVia,
    );

/// Resolves a `package.json` `exports` entry (string, condition map, or fallback array).
String? _resolvePackageExportTarget(
  Object? target,
  String pkgDir,
  Map<String, String> files,
) {
  if (target is String) {
    final clean = target.trim();
    if (clean.isEmpty) return null;
    final normalized = _normalizeVirtualPath(clean, baseParts: pkgDir.split('/'));
    if (normalized == null) return null;
    // Prevent package.json exports from escaping the package directory.
    if (normalized != pkgDir && !normalized.startsWith('$pkgDir/')) return null;
    return _probeFileCandidate(normalized, files);
  }
  if (target is List) {
    for (final item in target) {
      final hit = _resolvePackageExportTarget(item, pkgDir, files);
      if (hit != null) return hit;
    }
    return null;
  }
  if (target is Map) {
    const conditionOrder = ['import', 'module', 'browser', 'default', 'require'];
    for (final cond in conditionOrder) {
      if (target.containsKey(cond)) {
        final hit = _resolvePackageExportTarget(target[cond], pkgDir, files);
        if (hit != null) return hit;
      }
    }
    for (final entry in target.entries) {
      final key = entry.key.toString();
      if (key.startsWith('.')) continue;
      final hit = _resolvePackageExportTarget(entry.value, pkgDir, files);
      if (hit != null) return hit;
    }
  }
  return null;
}

String? _resolveFromPackageJson(
  String pkgDir,
  String subpath,
  Map<String, String> files,
) {
  final pkgJsonPath = '$pkgDir/package.json';
  final pkgJson = _tryParseJsonObject(files[pkgJsonPath]);
  if (pkgJson != null) {
    final exportsField = pkgJson['exports'];
    if (exportsField != null) {
      final exportKey = subpath.isEmpty ? '.' : './$subpath';
      if (exportsField is String || exportsField is List) {
        if (subpath.isEmpty) {
          final hit = _resolvePackageExportTarget(exportsField, pkgDir, files);
          if (hit != null) return hit;
        }
      } else if (exportsField is Map) {
        final hasSubpathKeys =
            exportsField.keys.any((k) => k.toString().startsWith('.'));
        if (!hasSubpathKeys) {
          if (subpath.isEmpty) {
            final hit = _resolvePackageExportTarget(exportsField, pkgDir, files);
            if (hit != null) return hit;
          }
        } else {
          if (exportsField.containsKey(exportKey)) {
            final hit =
                _resolvePackageExportTarget(exportsField[exportKey], pkgDir, files);
            if (hit != null) return hit;
          }
          // Wildcard subpath patterns like `"./*": "./dist/*.js"`
          final wildcardMatches = <({int prefixLen, String pattern, Object? target, String captured})>[];
          for (final entry in exportsField.entries) {
            final pat = entry.key.toString();
            final star = pat.indexOf('*');
            if (star < 0 || pat.indexOf('*', star + 1) >= 0) continue;
            final prefix = pat.substring(0, star);
            final suffix = pat.substring(star + 1);
            if (exportKey.startsWith(prefix) &&
                exportKey.endsWith(suffix) &&
                exportKey.length >= prefix.length + suffix.length) {
              final captured = exportKey.substring(
                prefix.length,
                exportKey.length - suffix.length,
              );
              wildcardMatches.add((
                prefixLen: prefix.length,
                pattern: pat,
                target: entry.value,
                captured: captured,
              ));
            }
          }
          wildcardMatches.sort((a, b) => b.prefixLen.compareTo(a.prefixLen));
          for (final m in wildcardMatches) {
            final substituted = _substituteExportWildcard(m.target, m.captured);
            final hit = _resolvePackageExportTarget(substituted, pkgDir, files);
            if (hit != null) return hit;
          }
        }
      }
    }

    if (subpath.isEmpty) {
      for (final field in const ['module', 'browser', 'main']) {
        final rawEntry = pkgJson[field];
        if (rawEntry is String && rawEntry.trim().isNotEmpty) {
          final normalized =
              _normalizeVirtualPath(rawEntry.trim(), baseParts: pkgDir.split('/'));
          if (normalized != null &&
              (normalized == pkgDir || normalized.startsWith('$pkgDir/'))) {
            final hit = _probeFileCandidate(normalized, files);
            if (hit != null) return hit;
          }
        }
      }
    }
  }

  final fallbackRel = subpath.isEmpty ? pkgDir : '$pkgDir/$subpath';
  final normalized = _normalizeVirtualPath(fallbackRel);
  if (normalized == null) return null;
  if (normalized != pkgDir && !normalized.startsWith('$pkgDir/')) return null;
  return _probeFileCandidate(normalized, files);
}

Object? _substituteExportWildcard(Object? target, String captured) {
  if (target is String) return target.replaceAll('*', captured);
  if (target is List) {
    return [for (final item in target) _substituteExportWildcard(item, captured)];
  }
  if (target is Map) {
    return {
      for (final e in target.entries)
        e.key: _substituteExportWildcard(e.value, captured),
    };
  }
  return target;
}

ScriptingResolvedModule? _resolveViaTsconfig(
  String specifier,
  Map<String, String> files,
) {
  String? configRaw;
  for (final candidate in const ['tsconfig.json', 'jsconfig.json']) {
    for (final key in files.keys) {
      if (key.toLowerCase() == candidate) {
        configRaw = files[key];
        break;
      }
    }
    if (configRaw != null) break;
  }
  final config = _tryParseJsonObject(configRaw, allowJsonc: true);
  if (config == null) return null;
  final compilerOptions = config['compilerOptions'];
  if (compilerOptions is! Map) return null;

  final rawBaseUrl = compilerOptions['baseUrl']?.toString().trim();
  List<String> baseParts = const [];
  var hasExplicitBaseUrl = false;
  if (rawBaseUrl != null && rawBaseUrl.isNotEmpty) {
    hasExplicitBaseUrl = true;
    final normBase = _normalizeVirtualPath(rawBaseUrl);
    if (normBase == null) return null;
    if (normBase.isNotEmpty) {
      baseParts = normBase.split('/');
    }
  }

  final rawPaths = compilerOptions['paths'];
  if (rawPaths is Map) {
    // 1. Exact key match first
    if (rawPaths.containsKey(specifier)) {
      final targets = _asStringList(rawPaths[specifier]);
      for (final target in targets) {
        final normalized = _normalizeVirtualPath(target, baseParts: baseParts);
        if (normalized == null) continue;
        final hit = _probeFileCandidate(normalized, files);
        if (hit != null) return _makeResolved(hit, 'tsconfig_paths');
      }
    }

    // 2. Wildcard pattern match (`prefix*suffix`), ordered by longest prefix
    final matches = <({int prefixLen, String captured, List<String> targets})>[];
    for (final entry in rawPaths.entries) {
      final pattern = entry.key.toString().trim();
      final star = pattern.indexOf('*');
      if (star < 0 || pattern.indexOf('*', star + 1) >= 0) continue;
      final prefix = pattern.substring(0, star);
      final suffix = pattern.substring(star + 1);
      if (specifier.startsWith(prefix) &&
          specifier.endsWith(suffix) &&
          specifier.length >= prefix.length + suffix.length) {
        final captured = specifier.substring(
          prefix.length,
          specifier.length - suffix.length,
        );
        matches.add((
          prefixLen: prefix.length,
          captured: captured,
          targets: _asStringList(entry.value),
        ));
      }
    }
    matches.sort((a, b) => b.prefixLen.compareTo(a.prefixLen));
    for (final m in matches) {
      for (final target in m.targets) {
        final replaced = target.replaceAll('*', m.captured);
        final normalized = _normalizeVirtualPath(replaced, baseParts: baseParts);
        if (normalized == null) continue;
        final hit = _probeFileCandidate(normalized, files);
        if (hit != null) return _makeResolved(hit, 'tsconfig_paths');
      }
    }
  }

  if (hasExplicitBaseUrl) {
    final normalized = _normalizeVirtualPath(specifier, baseParts: baseParts);
    if (normalized != null) {
      final hit = _probeFileCandidate(normalized, files);
      if (hit != null) return _makeResolved(hit, 'tsconfig_baseUrl');
    }
  }
  return null;
}

List<String> _asStringList(Object? raw) {
  if (raw is String && raw.trim().isNotEmpty) return [raw.trim()];
  if (raw is List) {
    return [
      for (final item in raw)
        if (item != null && item.toString().trim().isNotEmpty)
          item.toString().trim(),
    ];
  }
  return const [];
}

ScriptingResolvedModule? _resolveViaNodeModules(
  String specifier,
  String from,
  Map<String, String> files,
) {
  final segments = specifier.split('/').where((s) => s.isNotEmpty).toList();
  if (segments.isEmpty) return null;
  final String pkgName;
  final String subpath;
  if (segments.first.startsWith('@')) {
    if (segments.length < 2) return null;
    pkgName = '${segments[0]}/${segments[1]}';
    subpath = segments.length > 2 ? segments.sublist(2).join('/') : '';
  } else {
    pkgName = segments.first;
    subpath = segments.length > 1 ? segments.sublist(1).join('/') : '';
  }
  if (!isSafeScriptingPath(pkgName)) return null;
  if (subpath.isNotEmpty && !isSafeScriptingPath(subpath)) return null;

  final fromParts = from.split('/');
  if (fromParts.isNotEmpty) fromParts.removeLast();

  for (var depth = fromParts.length; depth >= 0; depth--) {
    final prefix = depth == 0 ? '' : '${fromParts.sublist(0, depth).join('/')}/';
    final pkgDir = '${prefix}node_modules/$pkgName';
    if (!isSafeScriptingPath(pkgDir)) continue;
    final hasAnyInPkg = files.keys.any((k) => k.startsWith('$pkgDir/'));
    if (!hasAnyInPkg) continue;
    final hit = _resolveFromPackageJson(pkgDir, subpath, files);
    if (hit != null) return _makeResolved(hit, 'node_modules');
  }
  return null;
}

/// Resolves [specifier] imported from [from] against the virtual [files] map,
/// returning detailed [ScriptingResolvedModule] metadata (path, module/resource
/// kind, MIME type, and resolution strategy).
///
/// Supports:
/// - Relative paths (`./`, `../`), TypeScript `.js` -> `.ts`/`.tsx` remapping,
///   directory `index.*` and directory-local `package.json`
/// - `tsconfig.json` / `jsconfig.json` `compilerOptions.paths` & `baseUrl`
/// - Built-in `@/*` alias convention (`src/*` then `*`)
/// - Package-local `node_modules/<pkg>` `package.json` (`exports` / `module` / `browser` / `main`)
/// - Non-code resource modules (`.json`, `.txt`, `.svg`, `.png`, `.jpg`, `.webp`, etc.)
ScriptingResolvedModule? resolveScriptingModuleDetail(
  String specifier,
  String from,
  Map<String, String> files,
) {
  final name = specifier.trim();
  if (name.isEmpty ||
      name.startsWith('/') ||
      name.contains(r'\') ||
      name.contains(':')) {
    return null;
  }

  // 1. Relative specifier (`./...` or `../...`)
  if (name.startsWith('./') || name.startsWith('../') || name == '.' || name == '..') {
    final fromParts = from.split('/');
    if (fromParts.isNotEmpty) fromParts.removeLast();
    final normalized = _normalizeVirtualPath(name, baseParts: fromParts);
    if (normalized == null) return null;
    final hit = _probeFileCandidate(normalized, files);
    if (hit != null) return _makeResolved(hit, 'relative');
    if (normalized.isNotEmpty && files.containsKey('$normalized/package.json')) {
      final pkgHit = _resolveFromPackageJson(normalized, '', files);
      if (pkgHit != null) return _makeResolved(pkgHit, 'relative');
    }
    return null;
  }

  // 2. tsconfig.json / jsconfig.json `paths` & `baseUrl`
  final tsHit = _resolveViaTsconfig(name, files);
  if (tsHit != null) return tsHit;

  // 3. Default `@/` alias convention (`@/foo` -> `src/foo` then `foo`)
  if (name.startsWith('@/')) {
    final rest = name.substring(2);
    if (rest.isNotEmpty) {
      for (final prefix in const ['src/', '']) {
        final normalized = _normalizeVirtualPath('$prefix$rest');
        if (normalized == null) continue;
        final hit = _probeFileCandidate(normalized, files);
        if (hit != null) return _makeResolved(hit, 'at_alias');
      }
    }
  }

  // 4. Direct root-relative path inside package
  final directNorm = _normalizeVirtualPath(name);
  if (directNorm != null) {
    final directHit = _probeFileCandidate(directNorm, files);
    if (directHit != null) return _makeResolved(directHit, 'direct');
  }

  // 5. Package-local `node_modules/<pkg>` (`package.json` exports / module / main)
  final nmHit = _resolveViaNodeModules(name, from, files);
  if (nmHit != null) return nmHit;

  return null;
}

String? resolveScriptingModule(String specifier, String from, Map<String, String> files) =>
    resolveScriptingModuleDetail(specifier, from, files)?.path;

bool isScriptingBuiltin(String spec) =>
    spec == 'scripting' ||
    spec.startsWith('scripting/') ||
    spec == 'react' ||
    spec.startsWith('react/') ||
    spec == 'grassbag' ||
    spec == '@grassbag/scripting';

/// Authoritative static symbol catalog for built-in hooks, context/boundary/memo
/// runtime primitives, constructors and namespace constants exported by `"scripting"`.
const Set<String> kScriptingBuiltinRuntimeSymbols = <String>{
  // React / Scripting Hooks & Context / Theme / Boundary / Performance primitives
  'useState',
  'useEffect',
  'useLayoutEffect',
  'useMemo',
  'useCallback',
  'useRef',
  'useReducer',
  'createContext',
  'useContext',
  'useObservable',
  'Observable',
  'useColorScheme',
  'useTheme',
  'useReducedMotion',
  'ThemeProvider',
  'ErrorBoundary',
  'memo',
  'forwardRef',
  'Fragment',
  'useDismiss',
  'useWindowDimensions',
  'useNavigation',
  'useKeyboardVisible',
  'useEffectEvent',
  'useSelector',
  'useCancelToken',
  'useAgentResponse',
  'useId',
  'useTransition',
  'useDeferredValue',
  'useImperativeHandle',
  'useSyncExternalStore',
  // Cancellation, Streams & Web-compatible constructors
  'CancelToken',
  'CancelError',
  'AbortEvent',
  'AbortController',
  'AbortSignal',
  'Headers',
  'Map',
  'gradient',
  'React',
  'ReadableStream',
  'ReadableStreamDefaultController',
  'ReadableStreamDefaultReader',
  'WritableStream',
  'WritableStreamDefaultController',
  'WritableStreamDefaultWriter',
  'TransformStream',
  'TransformStreamDefaultController',
  // Modifiers, Animation, Gestures & Style enums
  'ViewModifiers',
  'modifiers',
  'RotateGesture',
  'ChartGesture',
  'ChartPlotProxy',
  'ChartPlotStyle',
  'GestureInfo',
  'AppEventListenerManager',
  'AppIntentProtocol',
  'AlarmLiveActivity',
  'CanvasGradient',
  'CanvasPattern',
  'CanvasRenderingContext',
  'TextMetrics',
  'IntentValue',
  'IntentTextValue',
  'IntentAttributedTextValue',
  'IntentJsonValue',
  'IntentURLValue',
  'IntentFileValue',
  'IntentFileURLValue',
  'IntentImageValue',
  'IntentViewValue',
  'IntentRequestConfirmationValue',
  'IntentSnippetIntentValue',
  'withAnimation',
  'Animation',
  'Transition',
  'ButtonStyle',
  'PickerStyle',
  'ListStyle',
  'DatePickerStyle',
  'DatePickerComponents',
  'ControlGroupStyle',
  'Visibility',
  'NavigationSplitViewVisibility',
  'NavigationSplitViewColumn',
  'ChartMarkStackingMethod',
  'PIPStatus',
  'Font',
  'Point',
  'MapCoordinate',
  'MapRegion',
};

/// Authoritative static symbol catalog for JSX UI primitive tag names exported
/// by `"scripting"`. Shared between static analysis and [ScriptingEngine].
const Set<String> kScriptingBuiltinUiTagNames = <String>{
  'Navigation',
  'NavigationStack',
  'NavigationSplitView',
  'NavigationView',
  'NavigationLink',
  'NavigationDestination',
  'Toolbar',
  'ToolbarItem',
  'ToolbarItemGroup',
  'ToolbarSpacer',
  'DefaultToolbarItem',
  'VStack',
  'HStack',
  'ZStack',
  'LazyVStack',
  'LazyHStack',
  'LazyVGrid',
  'LazyHGrid',
  'FlowLayout',
  'Grid',
  'GridRow',
  'GeometryReader',
  'ScrollViewReader',
  'EnvironmentValuesReader',
  'NamespaceReader',
  'GlassEffectContainer',
  'ArrangementView',
  'AccessoryWidgetBackground',
  'ExternalDisplayContent',
  'ScrollView',
  'List',
  'Form',
  'Section',
  'Group',
  'GroupBox',
  'ControlGroup',
  'DisclosureGroup',
  'LabeledContent',
  'TabView',
  'Tab',
  'TabSection',
  'Text',
  'TimerText',
  'DateLabel',
  'DateRangeLabel',
  'DateIntervalLabel',
  'TimerIntervalLabel',
  'Label',
  'Image',
  'AsyncImage',
  'SVG',
  'QRImage',
  'LivePhotoView',
  'LiveTextView',
  'Color',
  'LinearGradient',
  'RadialGradient',
  'AngularGradient',
  'Button',
  'EditButton',
  'Link',
  'ShareLink',
  'Toggle',
  'TextField',
  'SecureField',
  'TextEditor',
  'Editor',
  'Slider',
  'Stepper',
  'Picker',
  'SegmentedControl',
  'DatePicker',
  'ColorPicker',
  'ProgressView',
  'Gauge',
  'Spacer',
  'Divider',
  'Menu',
  'ContentUnavailableView',
  'DirectoryBrowserView',
  'Markdown',
  'WebView',
  'VideoPlaybackView',
  'VideoPlaybackPlayer',
  'AVPlayerView',
  'VideoPlayer',
  'VideoPreviewView',
  'CaptureVideoPreviewView',
  'VideoRecorderPreviewView',
  'SampleBufferView',
  'AirPlayRoutePicker',
  'AudioUnitView',
  'RealityView',
  'Chart',
  'BarChart',
  'BarStackChart',
  'Bar1DChart',
  'BarGanttChart',
  'LineChart',
  'LineCategoryChart',
  'LinePlot',
  'AreaChart',
  'AreaStackChart',
  'AreaPlot',
  'RangeAreaChart',
  'PieChart',
  'DonutChart',
  'PointChart',
  'PointCategoryChart',
  'Point1DChart',
  'RuleChart',
  'RuleLineForLabelChart',
  'RuleLineForValueChart',
  'RectChart',
  'RectAreaChart',
  'HeatMapChart',
  'BarMark',
  'LineMark',
  'AreaMark',
  'SectorMark',
  'PointMark',
  'RuleMark',
  'ChartOverlay',
  'AnimatedImage',
  'AnimatedGif',
  'AnimatedFrames',
  'MultiPicker',
  'MultiColumnsPicker',
  'ControlWidgetButton',
  'ControlWidgetToggle',
  'Canvas',
  'TimelineCanvas',
  'Table',
  'Shape',
  'PathShape',
  'CustomShape',
  'Rectangle',
  'RoundedRectangle',
  'UnevenRoundedRectangle',
  'ConcentricRectangle',
  'Circle',
  'Capsule',
  'Ellipse',
  'ForEach',
  'ReorderableForEach',
  'EmptyView',
  'Marker',
  'Annotation',
  'MapCircle',
  'MapPolyline',
  'MapPolygon',
  'MapReader',
  'MapCompass',
  'MapScaleView',
  'MapPitchToggle',
  'MapUserLocationButton',
  'LookAroundPreview',
  'LiveActivityUI',
  'LiveActivityUIExpandedLeading',
  'LiveActivityUIExpandedTrailing',
  'LiveActivityUIExpandedCenter',
  'LiveActivityUIExpandedBottom',
  'LiveActivityUICompactLeading',
  'LiveActivityUICompactTrailing',
  'LiveActivityUIMinimal',
  'WidgetPreview',
  'RatingStars',
  // GrassBag flagship extended UI components
  'HeroCard',
  'MetricCard',
  'MetricGrid',
  'Badge',
  'AlertBanner',
  'Sparkline',
  'Timeline',
  'Avatar',
  'QrCode',
  'CodeBlock',
  'Mermaid',
  'SvgView',
  'TtsBar',
  'SearchBar',
  'Chips',
  'KvList',
  'Card',
};

/// Combined authoritative static symbol set exported by the built-in `"scripting"` module.
final Set<String> kScriptingBuiltinExports = Set<String>.unmodifiable(<String>{
  ...kScriptingBuiltinRuntimeSymbols,
  ...kScriptingBuiltinUiTagNames,
});

/// Returns true when [symbol] is part of the authoritative `"scripting"` built-in export table.
bool isScriptingBuiltinExport(String symbol) => kScriptingBuiltinExports.contains(symbol);

typedef ScriptDependencyIssue = ({int line, int column, String message, bool missing});

/// Walk parsed value imports / barrel re-exports; type-only clauses and
/// commented-out imports are not runtime dependencies. Dynamic import remains
/// a runtime concern, and a resolved symbol is not proof of platform parity.
Iterable<ScriptDependencyIssue> scriptingDependencyIssues(
  ScProgram program,
  String path,
  Map<String, String> files,
) sync* {
  const nodeAliases = {
    'process',
    'path',
    'url',
    'crypto',
    'events',
    'buffer',
    'util',
    'fs',
    'fs/promises',
    'os',
    'querystring',
    'assert',
    'stream',
    'string_decoder',
    'http',
    'https',
    'zlib',
    'vm',
    'module',
    'net',
    'tls',
    'timers',
    'timers/promises'
  };
  final src = files[path] ?? '';
  var cursor = 0, line = 1, column = 1;
  for (final statement in program.body) {
    final dep = switch (statement) {
      ScImportDecl(:final source, :final offset) => (source, offset),
      ScExportNamedDecl(:final source, :final offset) => (source, offset),
      ScExportAllDecl(:final source, :final offset) => (source, offset),
      _ => null,
    };
    if (dep == null || dep.$1 == null) continue;
    final name = dep.$1!.trim();
    if (isScriptingBuiltin(name)) continue;
    final node = name.startsWith('node:') ? name.substring(5) : name;
    String message;
    final missing = !nodeAliases.contains(node);
    if (!missing) {
      if (!{'net', 'tls', 'vm', 'module'}.contains(node)) continue;
      message = '“$name” 仅提供兼容占位，不能保证系统功能可用。';
    } else {
      if (resolveScriptingModule(name, path, files) != null) continue;
      final safe = name.startsWith('https:') || name.startsWith('http:') ? '远程模块' : name;
      final reason = name.startsWith('.') ? '无法解析相对模块' : '找不到依赖';
      message = '$reason “$safe”。请将模块加入包内并使用相对路径，不会自动下载。';
    }
    while (cursor < dep.$2 && cursor < src.length) {
      if (src.codeUnitAt(cursor++) == 10) {
        line++;
        column = 1;
      } else {
        column++;
      }
    }
    yield (line: line, column: column, message: message, missing: missing);
  }
}
