import 'dart:convert';

import 'mini_app_theme.dart';

/// Current schema version of the GrassBag UI Adapter & Mini-App declarative protocol.
///
/// Backward-compatible with v1/v2 packages without explicit `theme` declarations.
const int kGbUiProtocolVersion = 3;

/// Execution runtime mode of a GrassBag Mini-App package.
enum GbMiniAppRuntimeKind {
  /// Pure declarative `GbUiProtocol` JSON pages & state expressions.
  declarative,

  /// iOS Scripting-compatible TSX / JSX / TS / JS reactive component & API runtime.
  scripting,
}

/// Declarative action descriptor executed by the UI Adapter / Mini-App runtime.
class GbUiAction {
  const GbUiAction({
    required this.type,
    this.target,
    this.value,
    this.payload,
    this.confirmTitle,
    this.confirmMessage,
    this.destructive = false,
    this.steps = const [],
  });

  /// Action kind:
  /// - Local state: `set_state`, `toggle_state`, `increment`, `append_item`, `remove_item`, `reset_state`
  /// - Navigation & UI: `navigate`, `pop`, `toast`, `copy`, `open_url`
  /// - DSH & Host bridge: `dsh_prompt`, `sdui_action`, `open_host_settings`
  /// - Composite: `batch`
  final String type;
  final String? target;
  final Object? value;
  final Map<String, dynamic>? payload;
  final String? confirmTitle;
  final String? confirmMessage;
  final bool destructive;
  final List<GbUiAction> steps;

  static GbUiAction? tryParse(Object? raw) {
    if (raw is GbUiAction) return raw;
    if (raw is String && raw.trim().isNotEmpty) {
      return GbUiAction(type: 'sdui_action', target: raw.trim());
    }
    if (raw is! Map) return null;
    final map = Map<String, dynamic>.from(raw);
    final rawType = map['type']?.toString().trim();
    final fallbackId = map['id']?.toString().trim();
    final type = (rawType != null && rawType.isNotEmpty)
        ? rawType
        : ((fallbackId != null && fallbackId.isNotEmpty) ? 'sdui_action' : '');
    if (type.isEmpty) return null;
    final rawSteps = map['steps'];
    final parsedSteps = <GbUiAction>[
      if (rawSteps is List)
        for (final step in rawSteps)
          if (tryParse(step) != null) tryParse(step)!,
    ];
    final rawPayload = map['payload'];
    return GbUiAction(
      type: type,
      target: map['target']?.toString() ??
          map['key']?.toString() ??
          map['page']?.toString() ??
          map['actionId']?.toString() ??
          fallbackId,
      value: map['value'] ?? map['text'] ?? map['prompt'] ?? map['url'] ?? map['message'] ?? map['by'],
      payload: rawPayload is Map ? Map<String, dynamic>.from(rawPayload) : null,
      confirmTitle: map['confirmTitle']?.toString(),
      confirmMessage: map['confirmText']?.toString() ?? map['confirmMessage']?.toString(),
      destructive: map['destructive'] == true || map['style']?.toString() == 'danger',
      steps: parsedSteps,
    );
  }

  Map<String, dynamic> toJson() => <String, dynamic>{
        'type': type,
        if (target != null) 'target': target,
        if (value != null) 'value': value,
        if (payload != null) 'payload': payload,
        if (confirmTitle != null) 'confirmTitle': confirmTitle,
        if (confirmMessage != null) 'confirmMessage': confirmMessage,
        if (destructive) 'destructive': true,
        if (steps.isNotEmpty) 'steps': [for (final s in steps) s.toJson()],
      };
}

/// Single page inside a declarative GrassBag Mini-App package.
class GbMiniAppPageSpec {
  const GbMiniAppPageSpec({
    required this.id,
    required this.title,
    this.subtitle,
    required this.body,
  });

  final String id;
  final String title;
  final String? subtitle;
  final Map<String, dynamic> body;

  factory GbMiniAppPageSpec.fromJson(String id, Map<String, dynamic> json) {
    final rawBody = json['body'];
    return GbMiniAppPageSpec(
      id: id,
      title: json['title']?.toString().trim().isNotEmpty == true
          ? json['title'].toString().trim()
          : id,
      subtitle: json['subtitle']?.toString().trim(),
      body: rawBody is Map ? Map<String, dynamic>.from(rawBody) : const {'type': 'column', 'children': []},
    );
  }

  Map<String, dynamic> toJson() => <String, dynamic>{
        'title': title,
        if (subtitle != null && subtitle!.isNotEmpty) 'subtitle': subtitle,
        'body': body,
      };
}

/// Complete portable native Mini-App / custom native app package powered by GrassBag's UI Adapter.
///
/// Supports BOTH:
/// - `declarative` (`GbUiProtocol v1/v2` JSON pages)
/// - `scripting` (full iOS Scripting-compatible TSX/JSX/TS/JS multi-file packages & `.scripting` archives)
class GbMiniAppPackage {
  const GbMiniAppPackage({
    this.schemaVersion = kGbUiProtocolVersion,
    required this.id,
    required this.name,
    this.subtitle = '',
    this.icon = 'sparkles',
    this.accent = 'teal',
    this.theme,
    this.version = '1.0.0',
    this.author = 'GrassBag',
    this.builtIn = false,
    this.runtimeKind = GbMiniAppRuntimeKind.declarative,
    required this.initialPage,
    this.initialState = const <String, dynamic>{},
    required this.pages,
    this.entryFile = 'index.tsx',
    this.widgetFile,
    this.files = const <String, String>{},
    this.permissions = const <String>[],
    this.scriptingMeta = const <String, dynamic>{},
    this.updatedAtMs = 0,
  });

  final int schemaVersion;
  final String id;
  final String name;
  final String subtitle;
  final String icon;
  final String accent;

  /// Optional declarative theme configuration (defaults via [effectiveTheme] to
  /// [MiniAppThemeConfig.liquidGlassDefault] with [accent] as fallback).
  final MiniAppThemeConfig? theme;

  final String version;
  final String author;
  final bool builtIn;
  final GbMiniAppRuntimeKind runtimeKind;
  final String initialPage;
  final Map<String, dynamic> initialState;
  final Map<String, GbMiniAppPageSpec> pages;

  /// Primary TSX/TS/JSX/JS entrypoint for `scripting` packages (default `'index.tsx'`).
  final String entryFile;

  /// Optional widget entrypoint (e.g. `'widget.tsx'`) for Scripting Widget Preview mode.
  final String? widgetFile;

  /// Multi-file source tree (`relativePath -> utf8Source`) imported from `.scripting` / `.zip` or authored in Studio.
  final Map<String, String> files;

  /// Declared & auto-detected capability permissions (e.g. `['storage', 'network', 'ai', 'phone_control']`).
  final List<String> permissions;

  /// Original iOS Scripting `script.json` metadata fields (`color`, `localizedNames`, `intentInputTypes`, etc.).
  final Map<String, dynamic> scriptingMeta;
  final int updatedAtMs;

  bool get isScripting => runtimeKind == GbMiniAppRuntimeKind.scripting;
  bool get importedCopy => id.startsWith('gb-import-');
  bool get requiresSkillConsent => importedCopy || scriptingMeta['_gbAiReview'] == true;

  /// Effective declarative theme configuration for this Mini-App.
  ///
  /// Defaults to [MiniAppThemeConfig.liquidGlassDefault] when [theme] is absent,
  /// while always preserving legacy [accent] as fallback when no explicit
  /// `theme.accentColor` is set.
  MiniAppThemeConfig get effectiveTheme =>
      (theme ?? MiniAppThemeConfig.liquidGlassDefault)
          .sanitized()
          .withFallbackAccent(accent);

  String get entrySource =>
      files[entryFile] ??
      files['index.tsx'] ??
      files['index.ts'] ??
      files['index.jsx'] ??
      files['index.js'] ??
      (files.isNotEmpty ? files.values.first : '');

  GbMiniAppPageSpec? pageById(String pageId) => pages[pageId] ?? pages[initialPage] ?? pages.values.firstOrNull;

  GbMiniAppPackage copyWith({
    String? id,
    String? name,
    String? subtitle,
    String? icon,
    String? accent,
    MiniAppThemeConfig? theme,
    bool clearTheme = false,
    String? version,
    String? author,
    bool? builtIn,
    GbMiniAppRuntimeKind? runtimeKind,
    String? initialPage,
    Map<String, dynamic>? initialState,
    Map<String, GbMiniAppPageSpec>? pages,
    String? entryFile,
    String? widgetFile,
    Map<String, String>? files,
    List<String>? permissions,
    Map<String, dynamic>? scriptingMeta,
    int? updatedAtMs,
  }) {
    return GbMiniAppPackage(
      schemaVersion: schemaVersion,
      id: id ?? this.id,
      name: name ?? this.name,
      subtitle: subtitle ?? this.subtitle,
      icon: icon ?? this.icon,
      accent: accent ?? this.accent,
      theme: clearTheme ? null : (theme ?? this.theme),
      version: version ?? this.version,
      author: author ?? this.author,
      builtIn: builtIn ?? this.builtIn,
      runtimeKind: runtimeKind ?? this.runtimeKind,
      initialPage: initialPage ?? this.initialPage,
      initialState: initialState ?? this.initialState,
      pages: pages ?? this.pages,
      entryFile: entryFile ?? this.entryFile,
      widgetFile: widgetFile ?? this.widgetFile,
      files: files ?? this.files,
      permissions: permissions ?? this.permissions,
      scriptingMeta: scriptingMeta ?? this.scriptingMeta,
      updatedAtMs: updatedAtMs ?? this.updatedAtMs,
    );
  }

  static GbMiniAppPackage fromJson(Map<String, dynamic> raw, {bool builtInOverride = false}) {
    final id = raw['id']?.toString().trim() ?? '';
    final name = raw['name']?.toString().trim() ?? '';
    final rawPages = raw['pages'];
    final pages = <String, GbMiniAppPageSpec>{};
    if (rawPages is Map) {
      for (final entry in rawPages.entries) {
        final key = entry.key.toString().trim();
        if (key.isEmpty || entry.value is! Map) continue;
        pages[key] = GbMiniAppPageSpec.fromJson(
          key,
          Map<String, dynamic>.from(entry.value as Map),
        );
      }
    } else if (raw['body'] is Map) {
      // Single-page shorthand support for ultra-concise AI-generated Mini-Apps!
      pages['home'] = GbMiniAppPageSpec(
        id: 'home',
        title: name.isNotEmpty ? name : '首页',
        subtitle: raw['subtitle']?.toString().trim(),
        body: Map<String, dynamic>.from(raw['body'] as Map),
      );
    }
    final rawFiles = raw['files'];
    final files = <String, String>{};
    if (rawFiles is Map) {
      for (final e in rawFiles.entries) {
        final k = e.key.toString().trim();
        if (k.isNotEmpty && e.value != null) {
          files[k] = e.value.toString();
        }
      }
    }
    if (files.isEmpty && raw['source'] is String && (raw['source'] as String).trim().isNotEmpty) {
      final entry = raw['entryFile']?.toString().trim().isNotEmpty == true
          ? raw['entryFile'].toString().trim()
          : 'index.tsx';
      files[entry] = raw['source'] as String;
    }
    final rawKind = raw['runtimeKind']?.toString().trim().toLowerCase() ?? '';
    final isScripting = rawKind == 'scripting' ||
        rawKind == 'tsx' ||
        (files.isNotEmpty && pages.isEmpty);
    final rawPerms = raw['permissions'];
    final permissions = <String>[
      if (rawPerms is List)
        for (final p in rawPerms)
          if (p.toString().trim().isNotEmpty) p.toString().trim(),
    ];
    final rawMeta = raw['scriptingMeta'];
    final scriptingMeta =
        rawMeta is Map ? Map<String, dynamic>.from(rawMeta) : const <String, dynamic>{};
    final accent = raw['accent']?.toString().trim().isNotEmpty == true
        ? raw['accent'].toString().trim()
        : 'teal';
    final parsedTheme = MiniAppThemeConfig.tryParse(
      raw['theme'] ?? scriptingMeta['theme'],
    );
    final initialPageRaw = raw['initialPage']?.toString().trim() ?? '';
    final initialPage = pages.containsKey(initialPageRaw)
        ? initialPageRaw
        : (pages.isNotEmpty ? pages.keys.first : 'home');
    final rawInitState = raw['initialState'];
    final entryFile = raw['entryFile']?.toString().trim().isNotEmpty == true
        ? raw['entryFile'].toString().trim()
        : (files.containsKey('index.tsx')
            ? 'index.tsx'
            : (files.isNotEmpty ? files.keys.first : 'index.tsx'));
    return GbMiniAppPackage(
      schemaVersion: (raw['schemaVersion'] as num?)?.toInt() ?? kGbUiProtocolVersion,
      id: id,
      name: name.isNotEmpty ? name : id,
      subtitle: raw['subtitle']?.toString().trim() ?? '',
      icon: raw['icon']?.toString().trim().isNotEmpty == true
          ? raw['icon'].toString().trim()
          : 'sparkles',
      accent: accent,
      theme: parsedTheme,
      version: raw['version']?.toString().trim().isNotEmpty == true
          ? raw['version'].toString().trim()
          : '1.0.0',
      author: raw['author']?.toString().trim().isNotEmpty == true
          ? raw['author'].toString().trim()
          : 'Custom',
      builtIn: builtInOverride || raw['builtIn'] == true,
      runtimeKind: isScripting ? GbMiniAppRuntimeKind.scripting : GbMiniAppRuntimeKind.declarative,
      initialPage: initialPage,
      initialState: rawInitState is Map
          ? Map<String, dynamic>.from(rawInitState)
          : const <String, dynamic>{},
      pages: pages,
      entryFile: entryFile,
      widgetFile: raw['widgetFile']?.toString().trim().isNotEmpty == true
          ? raw['widgetFile'].toString().trim()
          : null,
      files: files,
      permissions: permissions,
      scriptingMeta: scriptingMeta,
      updatedAtMs: (raw['updatedAtMs'] as num?)?.toInt() ?? 0,
    );
  }

  Map<String, dynamic> toJson() => <String, dynamic>{
        'schemaVersion': schemaVersion,
        'id': id,
        'name': name,
        'subtitle': subtitle,
        'icon': icon,
        'accent': accent,
        if (theme != null) 'theme': theme!.toJson(),
        'version': version,
        'author': author,
        'runtimeKind': runtimeKind.name,
        if (isScripting) 'entryFile': entryFile,
        if (widgetFile != null && widgetFile!.isNotEmpty) 'widgetFile': widgetFile,
        if (files.isNotEmpty) 'files': files,
        if (permissions.isNotEmpty) 'permissions': permissions,
        if (scriptingMeta.isNotEmpty) 'scriptingMeta': scriptingMeta,
        'initialPage': initialPage,
        if (initialState.isNotEmpty) 'initialState': initialState,
        if (pages.isNotEmpty)
          'pages': {
            for (final e in pages.entries) e.key: e.value.toJson(),
          },
        if (updatedAtMs > 0) 'updatedAtMs': updatedAtMs,
      };

  String toPrettyJson() => const JsonEncoder.withIndent('  ').convert(toJson());
}

/// Validation result for user-authored or AI-generated Mini-App JSON packages.
class GbMiniAppValidationResult {
  const GbMiniAppValidationResult({
    required this.ok,
    this.package,
    this.errors = const [],
  });

  final bool ok;
  final GbMiniAppPackage? package;
  final List<String> errors;

  static GbMiniAppValidationResult parseAndValidateJson(String rawJson) {
    final trimmed = rawJson.trim();
    if (trimmed.isEmpty) {
      return const GbMiniAppValidationResult(ok: false, errors: ['JSON 内容不能为空']);
    }
    // Automatically strip ```json ... ``` or ```grassbag-miniapp ... ``` fences when pasted from AI!
    final cleaned = _stripCodeFences(trimmed);
    Object? decoded;
    try {
      decoded = jsonDecode(cleaned);
    } catch (e) {
      return GbMiniAppValidationResult(ok: false, errors: ['JSON 语法错误：$e']);
    }
    if (decoded is! Map) {
      return const GbMiniAppValidationResult(ok: false, errors: ['根节点必须是 JSON 对象']);
    }
    final map = Map<String, dynamic>.from(decoded);
    final errors = <String>[];
    final id = map['id']?.toString().trim() ?? '';
    final name = map['name']?.toString().trim() ?? '';
    if (id.isEmpty) {
      errors.add('缺少必填字段 "id"（英文标识符，如 "pomodoro-timer"）');
    } else if (!RegExp(r'^[a-zA-Z0-9][a-zA-Z0-9._-]{1,63}$').hasMatch(id)) {
      errors.add('"id" 仅允许字母、数字、点、横杠或下划线（长度 2-64）');
    }
    if (name.isEmpty) {
      errors.add('缺少必填字段 "name"（小程序显示名称）');
    }
    final pkg = GbMiniAppPackage.fromJson(map);
    if (!pkg.isScripting && pkg.pages.isEmpty) {
      errors.add('至少需要定义一个页面（"pages" 对象或单页 "body" 节点），或提供 Scripting 源码（"files" / "source"）');
    }
    if (pkg.isScripting && pkg.entrySource.trim().isEmpty) {
      errors.add('Scripting 小程序必须包含非空入口源码（如 files["index.tsx"]）');
    }
    if (errors.isNotEmpty) {
      return GbMiniAppValidationResult(ok: false, errors: errors);
    }
    return GbMiniAppValidationResult(ok: true, package: pkg);
  }

  static String _stripCodeFences(String raw) {
    final m = RegExp(r'^```[a-zA-Z0-9_-]*\s*\n([\s\S]*?)\n```\s*$').firstMatch(raw);
    return m != null ? m.group(1)!.trim() : raw;
  }
}
